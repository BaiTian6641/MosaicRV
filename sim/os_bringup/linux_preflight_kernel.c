// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/os_bringup/linux_preflight_kernel.c -- Real C Supervisor Micro-Kernel
// for OpenSBI v2.0 + Linux 6.x Architectural Pre-Flight on MosaicRV w4_cluster_top
//
// Compiled with riscv64-elf-gcc (-march=rv64imac_zicsr_zifencei_zicbom_zacas_sstc).
// Runs LIVE on w4_cluster_top in BOTH 4 KiB Sv48 (mcfg_mmu=0) AND 16 KiB Sv48
// (mcfg_mmu=1) page modes, proving every Linux 6.x boot prerequisite:
//   Stage 0 (0x01): Full FDT v17 binary validation (cpus, riscv,isa, Sv48, MMIO)
//   Stage 1 (0x02): All 7 OpenSBI v2.0 extensions (BASE, TIME, IPI, RFENCE, HSM, SRST, DBCN)
//   Stage 2 (0x04): Dynamic 4 KiB OR 16 KiB 4-level Sv48 page tables + satp + sfence.vma
//   Stage 3 (0x08): SMP HSM hart_start + IPI + lr.d/sc.d spinlock + amoadd.d +
//                   Zacas amocas.d + SBI_EXT_RFENCE cross-hart sfence.vma TLB shootdown
//                   + HSM hart_stop & STOPPED verification
//   Stage 4 (0x10): S-mode Timer via SBI_EXT_TIME AND direct hardware Sstc stimecmp
//   Stage 5 (0x20): Genuine C dynamic VirtIO-MMIO v2 multi-sector READ+WRITE+CRC32
//   Stage 6 (0x40): U-mode CoW store page fault (scause=15) + Sstc timer preemptive
//                   context switch between User Task A & Task B + ecall syscalls (scause=8)
//   Stage 7 (0x80): Clean shutdown via OpenSBI v2.0 SBI_EXT_SRST (0x53525354)
// ============================================================================

#include <stddef.h>
#include <stdint.h>

// ============================================================================
// Hardware Memory Map (matches products/w4_chimera_mpu/cluster/w4_cluster_top.sv)
// ============================================================================
#define UART_BASE          0x10000000ULL
#define VIRTIO_BASE        0x10001000ULL
#define CLUSTER_CSR_BASE   0x10020000ULL

#define SBI_BOOT_CFG_PG16K 0x80004000ULL
#define SBI_CFG_4K_MAGIC   0x00004B04ULL

// Page table physical slots (each 16 KiB aligned, valid in BOTH 4 KiB & 16 KiB Sv48)
#define PT_L3_PA           0x80040000ULL
#define PT_L2_PA           0x80044000ULL
#define PT_L1_MMIO_PA      0x80048000ULL
#define PT_L1_USER_PA      0x8004C000ULL
#define PT_L1_RAM_PA       0x80050000ULL
#define PT_L0_USER_PA      0x80054000ULL
#define PT_L0_RAM_PA       0x80080000ULL

// User code, CoW pages, and user stacks (16 KiB aligned)
#define USER_CODE_PA       0x80030000ULL
#define USER_COW_PARENT_PA 0x80034000ULL
#define USER_COW_CHILD_PA  0x80038000ULL
#define USER_STACK_PA      0x8003C000ULL

#define USER_CODE_VA       0x41770000ULL
#define USER_TASK_A_VA     0x41770000ULL
#define USER_TASK_B_VA     0x41770400ULL
#define USER_COW_VA        0x41774000ULL
#define USER_STACK_VA      0x41778000ULL
#define USER_TASK_A_SP     0x41779F00ULL
#define USER_TASK_B_SP     0x4177BF00ULL

// RFENCE cross-hart TLB shootdown pages
#define PA_RFENCE_A        0x80090000ULL
#define PA_RFENCE_B        0x80094000ULL
#define VA_RFENCE_TEST     0x80098000ULL
#define RFENCE_MAGIC_A     0xAAAA111122223333ULL
#define RFENCE_MAGIC_B     0xBBBB444455556666ULL

// VirtIO-MMIO DMA page (PBMT_NC, strictly ZERO at reset!)
#define VIRTIO_DMA_PAGE_PA 0x800A0000ULL
#define VIRTIO_DESC_PA     0x800A0100ULL
#define VIRTIO_AVAIL_PA    0x800A0200ULL
#define VIRTIO_USED_PA     0x800A0300ULL
#define VIRTIO_HDR_PA      0x800A0400ULL
#define VIRTIO_STAT_PA     0x800A0500ULL
#define VIRTIO_WBUF_PA     0x800A0800ULL
#define VIRTIO_RBUF0_PA    0x800A1000ULL
#define VIRTIO_RBUF12_PA   0x800A1400ULL

#define L2_EVICT_SCRATCH   0x80100000ULL
#define DTB_PAGE_PA        0x80180000ULL

// PTE flags (Sv48 + Svpbmt)
#define PTE_V       (1ULL << 0)
#define PTE_R       (1ULL << 1)
#define PTE_W       (1ULL << 2)
#define PTE_X       (1ULL << 3)
#define PTE_U       (1ULL << 4)
#define PTE_A       (1ULL << 6)
#define PTE_D       (1ULL << 7)
#define PTE_PBMT_NC (1ULL << 61)

#define PTE_KRO     (PTE_V | PTE_R | PTE_A)
#define PTE_KRX     (PTE_V | PTE_R | PTE_X | PTE_A)
#define PTE_KRW     (PTE_V | PTE_R | PTE_W | PTE_A | PTE_D)
#define PTE_URX     (PTE_V | PTE_R | PTE_X | PTE_U | PTE_A)
#define PTE_URO     (PTE_V | PTE_R | PTE_U | PTE_A)
#define PTE_URW     (PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D)

// OpenSBI v2.0 Extension IDs
#define SBI_EXT_BASE    0x00000010UL
#define SBI_EXT_TIME    0x54494D45UL
#define SBI_EXT_IPI     0x00735049UL
#define SBI_EXT_RFENCE  0x52464E43UL
#define SBI_EXT_HSM     0x0048534DUL
#define SBI_EXT_SRST    0x53525354UL
#define SBI_EXT_DBCN    0x4442434EUL

#define COW_PARENT_MAGIC 0xC0DE00000000AA01ULL
#define COW_CHILD_MAGIC  0xC0DE0000A1110001ULL

#define PF4K_DONE_HI     0x5046344B00000000ULL  // "PF4K"
#define PF16_DONE_HI     0x5046313600000000ULL  // "PF16"

typedef struct {
  uint64_t regs[32];
  uint64_t sepc;
  uint64_t sstatus;
  uint64_t scause;
  uint64_t stval;
} trapframe_t;

typedef struct {
  long error;
  long value;
} sbiret_t;

extern void _preflight_secondary(void);
extern void preflight_run_userspace(trapframe_t *user_tf, trapframe_t *k_resume_tf);

// ============================================================================
// Low-Level CSR, Fence, CBO, and Atomic Helpers
// ============================================================================
static inline void fence_rw(void) {
  __asm__ volatile("fence rw, rw" ::: "memory");
}

static inline void sfence_vma_all(void) {
  __asm__ volatile("sfence.vma zero, zero" ::: "memory");
}

static inline void cbo_flush_line(uint64_t addr) {
  __asm__ volatile("cbo.flush 0(%0)" :: "r"(addr & ~63ULL) : "memory");
}

static void flush_range(uint64_t base, size_t len) {
  for (uint64_t a = base & ~63ULL; a < base + len; a += 64ULL) {
    cbo_flush_line(a);
  }
  fence_rw();
}

static inline uint64_t rdtime(void) {
  uint64_t t;
  __asm__ volatile("csrr %0, time" : "=r"(t));
  return t;
}

static inline void write_stimecmp(uint64_t val) {
  __asm__ volatile("csrw 0x14D, %0" :: "r"(val) : "memory");
}

static inline void write_satp(uint64_t val) {
  __asm__ volatile("csrw satp, %0" :: "r"(val) : "memory");
}

static inline uint64_t read_satp(void) {
  uint64_t v;
  __asm__ volatile("csrr %0, satp" : "=r"(v));
  return v;
}

static inline void enable_s_irqs(void) {
  __asm__ volatile("csrw sie, %0" :: "r"(0x222ULL));
  __asm__ volatile("csrsi sstatus, 2");
}

static inline void wfi_wait(void) {
  __asm__ volatile("wfi" ::: "memory");
}

static inline uint64_t amo_load(volatile uint64_t *p) {
  uint64_t v = *p;
  __asm__ volatile("fence r, rw" ::: "memory");
  return v;
}

static inline void amo_store(volatile uint64_t *p, uint64_t val) {
  __asm__ volatile("amoswap.d.aqrl zero, %1, (%0)" :: "r"(p), "r"(val) : "memory");
}

static inline uint64_t amo_add(volatile uint64_t *p, uint64_t delta) {
  uint64_t old;
  __asm__ volatile("amoadd.d.aqrl %0, %2, (%1)" : "=r"(old) : "r"(p), "r"(delta) : "memory");
  return old;
}

// Zacas amocas.d.aqrl atomic compare-and-swap increment
static void zacas_inc(volatile uint64_t *p) {
  uint64_t old = amo_load(p);
  for (;;) {
    uint64_t expected = old;
    uint64_t desired = old + 1ULL;
    __asm__ volatile("amocas.d.aqrl %0, %2, (%1)"
                     : "+r"(expected)
                     : "r"(p), "r"(desired)
                     : "memory");
    if (expected == old) return;
    old = expected;
  }
}

// LR.D / SC.D spinlock (real Linux arch_spin_lock style)
static void lrsc_spin_lock(volatile uint64_t *lock) {
  uint64_t tmp, status;
  do {
    __asm__ volatile(
        "1:\n"
        "  lr.d.aq %0, (%2)\n"
        "  bnez    %0, 1b\n"
        "  li      %1, 1\n"
        "  sc.d.rl %1, %1, (%2)\n"
        "  bnez    %1, 1b\n"
        : "=&r"(tmp), "=&r"(status)
        : "r"(lock)
        : "memory");
  } while (0);
}

static void lrsc_spin_unlock(volatile uint64_t *lock) {
  amo_store(lock, 0ULL);
}

// ============================================================================
// OpenSBI v2.0 ECALL Interface
// ============================================================================
static sbiret_t sbi_ecall(unsigned long ext, unsigned long fid,
                          unsigned long a0, unsigned long a1,
                          unsigned long a2, unsigned long a3,
                          unsigned long a4) {
  register unsigned long r_a0 __asm__("a0") = a0;
  register unsigned long r_a1 __asm__("a1") = a1;
  register unsigned long r_a2 __asm__("a2") = a2;
  register unsigned long r_a3 __asm__("a3") = a3;
  register unsigned long r_a4 __asm__("a4") = a4;
  register unsigned long r_a6 __asm__("a6") = fid;
  register unsigned long r_a7 __asm__("a7") = ext;
  __asm__ volatile("ecall"
                   : "+r"(r_a0), "+r"(r_a1)
                   : "r"(r_a2), "r"(r_a3), "r"(r_a4), "r"(r_a6), "r"(r_a7)
                   : "memory");
  sbiret_t ret = {(long)r_a0, (long)r_a1};
  return ret;
}

static void sbi_putc(char ch) {
  sbi_ecall(SBI_EXT_DBCN, 2, (unsigned long)(uint8_t)ch, 0, 0, 0, 0);
}

static void sbi_puts(const char *s) {
  while (*s) sbi_putc(*s++);
}

static void uart_puts(const char *s) {
  volatile uint32_t *lsr = (volatile uint32_t *)(UART_BASE + 0x14ULL);
  volatile uint32_t *thr = (volatile uint32_t *)(UART_BASE + 0x00ULL);
  while (*s) {
    while (((*lsr) & 0x20U) == 0U) {}
    *thr = (uint32_t)(uint8_t)(*s++);
    fence_rw();
  }
}

static void pf_fail(uint64_t code) {
  volatile uint64_t *mb0 = (volatile uint64_t *)(CLUSTER_CSR_BASE + 0x60ULL);
  *mb0 = 0xFA11000000000000ULL | (code & 0xFFFFFFFFULL);
  fence_rw();
  for (;;) wfi_wait();
}

// ============================================================================
// Freestanding String / Memory / Endian Helpers
// ============================================================================
static void my_memset(void *dst, uint8_t val, size_t n) {
  uint8_t *p = (uint8_t *)dst;
  for (size_t i = 0; i < n; ++i) p[i] = val;
}

static void my_memcpy(void *dst, const void *src, size_t n) {
  if ((((uintptr_t)dst | (uintptr_t)src | n) & 7U) == 0U) {
    uint64_t *d64 = (uint64_t *)dst;
    const uint64_t *s64 = (const uint64_t *)src;
    for (size_t i = 0; i < (n >> 3); ++i) d64[i] = s64[i];
    return;
  }
  uint8_t *d = (uint8_t *)dst;
  const uint8_t *s = (const uint8_t *)src;
  for (size_t i = 0; i < n; ++i) d[i] = s[i];
}

static int my_strcmp(const char *a, const char *b) {
  while (*a && (*a == *b)) { ++a; ++b; }
  return (int)(uint8_t)*a - (int)(uint8_t)*b;
}

static int my_starts_with(const char *s, const char *prefix) {
  while (*prefix) {
    if (*s++ != *prefix++) return 0;
  }
  return 1;
}

static int my_contains(const char *hay, const char *needle) {
  if (!*needle) return 1;
  for (; *hay; ++hay) {
    const char *h = hay;
    const char *n = needle;
    while (*h && *n && (*h == *n)) { ++h; ++n; }
    if (!*n) return 1;
  }
  return 0;
}

static uint32_t be32(const uint8_t *p) {
  return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
         ((uint32_t)p[2] << 8)  | (uint32_t)p[3];
}

// ============================================================================
// Global Kernel State (in .bss @ 0x8002_8000)
// ============================================================================
static uint64_t g_pg16k = 1;
static uint64_t g_stage_mask = 0;
static uint64_t g_shared_satp = 0;

// SMP synchronization & atomic stress counters (cache-line isolated to avoid LR/SC false sharing!)
#define CACHELINE_ALIGNED __attribute__((aligned(64)))
static volatile uint64_t g_h1_online       CACHELINE_ALIGNED = 0;
static volatile uint64_t g_h1_ipi_seen     CACHELINE_ALIGNED = 0;
static volatile uint64_t g_smp_go          CACHELINE_ALIGNED = 0;
static volatile uint64_t g_spin_lock       CACHELINE_ALIGNED = 0;
static volatile uint64_t g_spin_counter    CACHELINE_ALIGNED = 0;
static volatile uint64_t g_amoadd_counter  CACHELINE_ALIGNED = 0;
static volatile uint64_t g_amocas_counter  CACHELINE_ALIGNED = 0;
static volatile uint64_t g_smp_done_count  CACHELINE_ALIGNED = 0;
static volatile uint64_t g_rfence_step     CACHELINE_ALIGNED = 0;
static volatile uint64_t g_h1_rfence_after CACHELINE_ALIGNED = 0;

// Timer & U-mode multitasking / CoW state
static volatile uint64_t g_stimer_count      = 0;
static volatile uint64_t g_cow_faults        = 0;
static volatile uint64_t g_preempt_switches  = 0;
static volatile uint64_t g_in_userspace      = 0;
static volatile uint64_t g_cur_task          = 0;  // 0 = Task A, 1 = Task B
static volatile uint64_t g_task_b_started    = 0;
static volatile uint64_t g_task_b_sys_write  = 0;
static volatile uint64_t g_task_b_exit       = 0;
static volatile uint64_t g_task_a_exit       = 0;
static volatile uint64_t g_task_a_iters      = 0;

static trapframe_t g_task_a_tf;
static trapframe_t g_task_b_tf;
static trapframe_t g_kernel_resume_tf;

// ============================================================================
// Stage 0: Comprehensive FDT v17 Binary Parser & Validator
// ============================================================================
static void validate_fdt(uint64_t dtb_pa) {
  const uint8_t *base = (const uint8_t *)dtb_pa;
  if (be32(base + 0) != 0xD00DFEEDU) pf_fail(0x101);
  if (be32(base + 20) < 17U)         pf_fail(0x102);

  uint32_t off_struct  = be32(base + 8);
  uint32_t off_strings = be32(base + 12);
  const uint8_t *p     = base + off_struct;
  const char *strs     = (const char *)(base + off_strings);

  uint32_t cpus = 0;
  uint32_t sv48_ok = 0;
  uint32_t isa_ok = 0;
  uint32_t pg16k_cap = 0;
  uint32_t found_mask = 0;  // bits: 0=mem, 1=clint, 2=plic, 3=uart, 4=virtio, 5=aplic, 6=imsic_m, 7=imsic_s

  for (;;) {
    uint32_t tok = be32(p);
    p += 4;
    if (tok == 1U) {  // FDT_BEGIN_NODE
      const char *name = (const char *)p;
      if (my_starts_with(name, "cpu@"))              cpus++;
      if (my_strcmp(name, "memory@80000000") == 0)   found_mask |= (1U << 0);
      if (my_strcmp(name, "clint@2000000") == 0)     found_mask |= (1U << 1);
      if (my_strcmp(name, "plic@c000000") == 0)      found_mask |= (1U << 2);
      if (my_strcmp(name, "serial@10000000") == 0)   found_mask |= (1U << 3);
      if (my_strcmp(name, "virtio_mmio@10001000") == 0) found_mask |= (1U << 4);
      if (my_strcmp(name, "aplic@10010000") == 0)    found_mask |= (1U << 5);
      if (my_strcmp(name, "imsics@24000000") == 0)   found_mask |= (1U << 6);
      if (my_strcmp(name, "imsics@25000000") == 0)   found_mask |= (1U << 7);
      while (*p) ++p;
      ++p;
      p = (const uint8_t *)(((uintptr_t)p + 3U) & ~(uintptr_t)3U);
    } else if (tok == 2U || tok == 4U) {
      continue;
    } else if (tok == 3U) {  // FDT_PROP
      uint32_t plen    = be32(p);
      uint32_t nameoff = be32(p + 4);
      p += 8;
      const char *pname = strs + nameoff;
      const char *pval  = (const char *)p;
      if (my_strcmp(pname, "mmu-type") == 0 && my_strcmp(pval, "riscv,sv48") == 0) {
        sv48_ok++;
      }
      if (my_strcmp(pname, "riscv,isa") == 0) {
        if (my_contains(pval, "rv64imafdcv") &&
            my_contains(pval, "sstc") &&
            my_contains(pval, "svpbmt") &&
            my_contains(pval, "zacas") &&
            my_contains(pval, "zicbom") &&
            my_contains(pval, "smaia") &&
            my_contains(pval, "ssaia")) {
          isa_ok++;
        }
      }
      if (my_strcmp(pname, "mosaic,pg16k-capable") == 0) {
        pg16k_cap = 1;
      }
      p += (plen + 3U) & ~3U;
    } else if (tok == 9U) {  // FDT_END
      break;
    } else {
      pf_fail(0x103);
    }
  }

  if (cpus != 2U)            pf_fail(0x104);
  if (sv48_ok != 2U)         pf_fail(0x105);
  if (isa_ok != 2U)          pf_fail(0x106);
  if (!pg16k_cap)            pf_fail(0x107);
  if (found_mask != 0xFFU)   pf_fail(0x108);
}

// ============================================================================
// Stage 2: Dual-Granule Sv48 Page Tables (4 KiB AND 16 KiB!)
// ============================================================================
static inline uint64_t make_pte(uint64_t pa, uint64_t flags) {
  return ((pa >> 12) << 10) | flags;
}

static void map_ram_16k_block(uint64_t va_start, uint64_t pa_start, uint64_t flags) {
  if (g_pg16k) {
    uint64_t *l0 = (uint64_t *)PT_L0_RAM_PA;
    uint64_t idx = (va_start - 0x80000000ULL) >> 14;
    l0[idx] = make_pte(pa_start, flags);
    cbo_flush_line((uint64_t)&l0[idx]);
  } else {
    uint64_t *l0 = (uint64_t *)PT_L0_RAM_PA;
    uint64_t base_idx = (va_start - 0x80000000ULL) >> 12;
    for (uint64_t k = 0; k < 4ULL; ++k) {
      l0[base_idx + k] = make_pte(pa_start + (k << 12), flags);
    }
    flush_range((uint64_t)&l0[base_idx], 32);
  }
}

static void map_user_16k_block(uint64_t va_start, uint64_t pa_start, uint64_t flags) {
  if (g_pg16k) {
    uint64_t *l0 = (uint64_t *)PT_L0_USER_PA;
    uint64_t idx = (va_start - 0x40000000ULL) >> 14;  // 1500, 1501, 1502!
    l0[idx] = make_pte(pa_start, flags);
    cbo_flush_line((uint64_t)&l0[idx]);
  } else {
    uint64_t *l0 = (uint64_t *)PT_L0_USER_PA;
    // VPN2=1 (0x4000_0000), VPN1=11 (0x4160_0000..0x417F_FFFF), base=0x4160_0000
    uint64_t base_idx = (va_start - 0x41600000ULL) >> 12;  // 368, 372, 376
    for (uint64_t k = 0; k < 4ULL; ++k) {
      l0[base_idx + k] = make_pte(pa_start + (k << 12), flags);
    }
    flush_range((uint64_t)&l0[base_idx], 32);
  }
}

static void build_and_enable_sv48(void) {
  // Page table RAM is zero-initialized at reset; write active PTEs & flush exact lines!
  uint64_t *l3 = (uint64_t *)PT_L3_PA;
  uint64_t *l2 = (uint64_t *)PT_L2_PA;
  l3[0] = make_pte(PT_L2_PA, PTE_V);
  cbo_flush_line((uint64_t)&l3[0]);

  if (g_pg16k) {
    // 16 KiB Sv48-PG16K: 14b offset, 11b VPN2/VPN1/VPN0 (2048 entries/table)
    uint64_t *l1 = (uint64_t *)PT_L1_MMIO_PA;
    l2[0]  = make_pte(PT_L1_MMIO_PA, PTE_V);
    l1[8]  = make_pte(UART_BASE, PTE_KRW);         // 32 MiB leaf superpage for MMIO
    l1[32] = make_pte(PT_L0_USER_PA, PTE_V);       // 0x4000_0000 User
    l1[64] = make_pte(PT_L0_RAM_PA, PTE_V);        // 0x8000_0000 RAM
    cbo_flush_line((uint64_t)&l2[0]);
    cbo_flush_line((uint64_t)&l1[8]);
    cbo_flush_line((uint64_t)&l1[32]);
    cbo_flush_line((uint64_t)&l1[64]);
  } else {
    // Standard 4 KiB Sv48: 12b offset, 9b VPN3/VPN2/VPN1/VPN0 (512 entries/table)
    uint64_t *l1_0    = (uint64_t *)PT_L1_MMIO_PA;
    uint64_t *l1_user = (uint64_t *)PT_L1_USER_PA;
    uint64_t *l1_ram  = (uint64_t *)PT_L1_RAM_PA;

    l2[0] = make_pte(PT_L1_MMIO_PA, PTE_V);        // 0x0000_0000..0x3FFF_FFFF
    l2[1] = make_pte(PT_L1_USER_PA, PTE_V);        // 0x4000_0000..0x7FFF_FFFF
    l2[2] = make_pte(PT_L1_RAM_PA, PTE_V);         // 0x8000_0000..0xBFFF_FFFF

    l1_0[128]   = make_pte(UART_BASE, PTE_KRW);    // 2 MiB leaf superpage @ 0x1000_0000
    l1_user[11] = make_pte(PT_L0_USER_PA, PTE_V);  // 0x4160_0000..0x417F_FFFF
    l1_ram[0]   = make_pte(PT_L0_RAM_PA, PTE_V);   // 0x8000_0000..0x801F_FFFF

    cbo_flush_line((uint64_t)&l2[0]);
    cbo_flush_line((uint64_t)&l1_0[128]);
    cbo_flush_line((uint64_t)&l1_user[11]);
    cbo_flush_line((uint64_t)&l1_ram[0]);
  }

  // Kernel .text/.rodata (32 KiB: 0x8002_0000..0x8002_7FFF, R|X)
  map_ram_16k_block(0x80020000ULL, 0x80020000ULL, PTE_KRX);
  map_ram_16k_block(0x80024000ULL, 0x80024000ULL, PTE_KRX);

  // Kernel .data/.bss/stacks (32 KiB: 0x8002_8000..0x8002_FFFF, R|W)
  map_ram_16k_block(0x80028000ULL, 0x80028000ULL, PTE_KRW);
  map_ram_16k_block(0x8002C000ULL, 0x8002C000ULL, PTE_KRW);

  // S-mode direct access to user/CoW physical pages (0x8003_0000..0x8003_FFFF)
  for (uint64_t a = 0x80030000ULL; a < 0x80040000ULL; a += 0x4000ULL) {
    map_ram_16k_block(a, a, PTE_KRW);
  }

  // S-mode identity map of page table region (0x8004_0000..0x8008_FFFF)
  for (uint64_t a = 0x80040000ULL; a < 0x80090000ULL; a += 0x4000ULL) {
    map_ram_16k_block(a, a, PTE_KRW);
  }

  // RFENCE test physical pages + remappable VA_RFENCE_TEST (initially -> PA_RFENCE_A)
  map_ram_16k_block(PA_RFENCE_A, PA_RFENCE_A, PTE_KRW);
  map_ram_16k_block(PA_RFENCE_B, PA_RFENCE_B, PTE_KRW);
  map_ram_16k_block(VA_RFENCE_TEST, PA_RFENCE_A, PTE_KRW);

  // VirtIO-MMIO DMA page (0x800A_0000, PBMT_NC!)
  map_ram_16k_block(VIRTIO_DMA_PAGE_PA, VIRTIO_DMA_PAGE_PA, PTE_KRW | PTE_PBMT_NC);

  // Clean L2-set eviction scratch window (64 KiB @ 0x8010_0000, PBMT_NC)
  for (uint64_t a = L2_EVICT_SCRATCH; a < L2_EVICT_SCRATCH + 0x10000ULL; a += 0x4000ULL) {
    map_ram_16k_block(a, a, PTE_KRO | PTE_PBMT_NC);
  }

  // Live DTB page (0x8018_0000, R|A)
  map_ram_16k_block(DTB_PAGE_PA, DTB_PAGE_PA, PTE_KRO);

  // Non-identity U-mode mappings (VA 0x4177_0000..0x4177_BFFF):
  //   0x4177_0000 -> PA 0x8003_0000 (User Task A & B code, U|R|X W^X!)
  //   0x4177_4000 -> PA 0x8003_4000 (CoW shared page, U|R ONLY -- NO W!)
  //   0x4177_8000 -> PA 0x8003_C000 (User stacks, U|R|W)
  map_user_16k_block(USER_CODE_VA, USER_CODE_PA, PTE_URX);
  map_user_16k_block(USER_COW_VA, USER_COW_PARENT_PA, PTE_URO);
  map_user_16k_block(USER_STACK_VA, USER_STACK_PA, PTE_URW);
  fence_rw();

  // Pre-seed RFENCE A/B pages before enabling MMU
  *(volatile uint64_t *)PA_RFENCE_A = RFENCE_MAGIC_A;
  *(volatile uint64_t *)PA_RFENCE_B = RFENCE_MAGIC_B;
  cbo_flush_line(PA_RFENCE_A);
  cbo_flush_line(PA_RFENCE_B);
  fence_rw();

  g_shared_satp = (9ULL << 60) | (PT_L3_PA >> 12);
  write_satp(g_shared_satp);
  sfence_vma_all();

  if ((read_satp() >> 60) != 9ULL) pf_fail(0x201);
  if (be32((const uint8_t *)DTB_PAGE_PA) != 0xD00DFEEDU) pf_fail(0x202);
  if (*(volatile uint64_t *)VA_RFENCE_TEST != RFENCE_MAGIC_A) pf_fail(0x203);
}

// ============================================================================
// Stage 5: C Dynamic VirtIO-MMIO v2 Multi-Sector READ + WRITE + CRC32 Driver
// ============================================================================
static const uint32_t kCrcNibbleLut[16] = {
  0x00000000U, 0x1DB71064U, 0x3B6E20C8U, 0x26D930ACU,
  0x76DC4190U, 0x6B6B51F4U, 0x4DB26158U, 0x5005713CU,
  0xEDB88320U, 0xF00F9344U, 0xD6D6A3E8U, 0xCB61B38CU,
  0x9B64C2B0U, 0x86D3D2D4U, 0xA00AE278U, 0xBDBDF21CU
};

static uint32_t crc32_ieee(const uint8_t *buf, size_t len) {
  uint32_t crc = 0xFFFFFFFFU;
  // Read 64-bit words when aligned so PBMT_NC DMA buffers take 8x fewer bus reads!
  if ((((uintptr_t)buf | len) & 7U) == 0U) {
    const volatile uint64_t *p64 = (const volatile uint64_t *)buf;
    for (size_t q = 0; q < (len >> 3); ++q) {
      uint64_t w = p64[q];
      for (int k = 0; k < 8; ++k) {
        uint8_t b = (uint8_t)(w & 0xFFU);
        crc = (crc >> 4) ^ kCrcNibbleLut[(crc ^ b) & 0xFU];
        crc = (crc >> 4) ^ kCrcNibbleLut[(crc ^ (b >> 4)) & 0xFU];
        w >>= 8;
      }
    }
    return crc ^ 0xFFFFFFFFU;
  }
  for (size_t i = 0; i < len; ++i) {
    uint8_t b = buf[i];
    crc = (crc >> 4) ^ kCrcNibbleLut[(crc ^ b) & 0xFU];
    crc = (crc >> 4) ^ kCrcNibbleLut[(crc ^ (b >> 4)) & 0xFU];
  }
  return crc ^ 0xFFFFFFFFU;
}

static void l2_evict_line(uint64_t target_pa) {
  uint64_t base = L2_EVICT_SCRATCH | (target_pa & 0x1FC0ULL);
  volatile uint64_t sink = 0;
  for (uint64_t k = 0; k < 8ULL; ++k) {
    sink ^= *(volatile uint64_t *)(base + (k << 13));
  }
  (void)sink;
  fence_rw();
}

typedef struct __attribute__((packed)) {
  uint64_t addr;
  uint32_t len;
  uint16_t flags;
  uint16_t next;
} vring_desc_t;

typedef struct __attribute__((packed)) {
  uint16_t flags;
  uint16_t idx;
  uint16_t ring[16];
} vring_avail_t;

typedef struct __attribute__((packed)) {
  uint32_t id;
  uint32_t len;
} vring_used_elem_t;

typedef struct __attribute__((packed)) {
  uint16_t flags;
  uint16_t idx;
  vring_used_elem_t ring[16];
} vring_used_t;

typedef struct __attribute__((packed)) {
  uint32_t type;
  uint32_t reserved;
  uint64_t sector;
} virtio_blk_hdr_t;

static void virtio_submit_chain_c(uint16_t head, uint32_t req_type, uint64_t sector,
                                  uint64_t data_pa, uint32_t data_len, uint16_t slot) {
  volatile uint32_t *vio = (volatile uint32_t *)VIRTIO_BASE;
  volatile virtio_blk_hdr_t *hdr = (volatile virtio_blk_hdr_t *)(VIRTIO_HDR_PA + ((uint64_t)slot << 6));
  volatile uint8_t *stat         = (volatile uint8_t *)(VIRTIO_STAT_PA + ((uint64_t)slot << 6));
  volatile vring_desc_t *desc    = (volatile vring_desc_t *)VIRTIO_DESC_PA;
  volatile vring_avail_t *avail  = (volatile vring_avail_t *)VIRTIO_AVAIL_PA;
  volatile vring_used_t *used    = (volatile vring_used_t *)VIRTIO_USED_PA;

  hdr->type     = req_type;
  hdr->reserved = 0U;
  hdr->sector   = sector;
  *stat         = 0xFFU;

  desc[head + 0].addr  = (uint64_t)hdr;
  desc[head + 0].len   = 16U;
  desc[head + 0].flags = 1U;  // VRING_DESC_F_NEXT
  desc[head + 0].next  = (uint16_t)(head + 1U);

  desc[head + 1].addr  = data_pa;
  desc[head + 1].len   = data_len;
  desc[head + 1].flags = (req_type == 0U) ? 3U : 1U;  // NEXT | [WRITE if READ]
  desc[head + 1].next  = (uint16_t)(head + 2U);

  desc[head + 2].addr  = (uint64_t)stat;
  desc[head + 2].len   = 1U;
  desc[head + 2].flags = 2U;  // VRING_DESC_F_WRITE
  desc[head + 2].next  = 0U;

  avail->flags      = 0U;
  avail->ring[slot] = head;
  fence_rw();
  avail->idx        = (uint16_t)(slot + 1U);
  fence_rw();

  vio[0x050 / 4] = 0U;  // QueueNotify = 0
  fence_rw();

  uint32_t timeout = 4096U;
  while (((vio[0x060 / 4]) & 1U) == 0U) {
    if (--timeout == 0U) pf_fail(0x501);
  }
  vio[0x064 / 4] = 1U;  // InterruptACK
  fence_rw();

  l2_evict_line(VIRTIO_USED_PA);
  l2_evict_line((uint64_t)stat);

  if (used->idx != (uint16_t)(slot + 1U)) pf_fail(0x502);
  if (used->ring[slot].id != (uint32_t)head) pf_fail(0x503);
  uint32_t exp_len = (req_type == 0U) ? (data_len + 1U) : 1U;
  if (used->ring[slot].len != exp_len) pf_fail(0x504);
  if (*stat != 0U) pf_fail(0x505);
}

static void run_virtio_dynamic_c(uint32_t *out_s0_crc, uint32_t *out_rt_crc) {
  volatile uint32_t *vio = (volatile uint32_t *)VIRTIO_BASE;
  if (vio[0x000 / 4] != 0x74726976U) pf_fail(0x510);
  if (vio[0x004 / 4] != 2U)          pf_fail(0x511);
  if (vio[0x008 / 4] != 2U)          pf_fail(0x512);
  if (vio[0x00C / 4] != 0x4D535256U) pf_fail(0x513);

  vio[0x070 / 4] = 0U; fence_rw();
  vio[0x070 / 4] = 3U; fence_rw();
  vio[0x014 / 4] = 1U; fence_rw();
  if ((vio[0x010 / 4] & 1U) == 0U) pf_fail(0x514);
  vio[0x024 / 4] = 1U;
  vio[0x020 / 4] = 1U;
  vio[0x070 / 4] = 0x0BU;

  vio[0x030 / 4] = 0U; fence_rw();
  if (vio[0x034 / 4] < 16U) pf_fail(0x515);
  vio[0x038 / 4] = 16U;
  vio[0x080 / 4] = (uint32_t)VIRTIO_DESC_PA;  vio[0x084 / 4] = 0U;
  vio[0x090 / 4] = (uint32_t)VIRTIO_AVAIL_PA; vio[0x094 / 4] = 0U;
  vio[0x0A0 / 4] = (uint32_t)VIRTIO_USED_PA;  vio[0x0A4 / 4] = 0U;
  vio[0x044 / 4] = 1U;
  vio[0x070 / 4] = 0x0FU;
  fence_rw();

  // Chain 0: READ Sector 0 (512B)
  virtio_submit_chain_c(0, 0, 0, VIRTIO_RBUF0_PA, 512U, 0);
  if (*(volatile uint64_t *)VIRTIO_RBUF0_PA != 0x304B4C425652534DULL) pf_fail(0x516);
  *out_s0_crc = crc32_ieee((const uint8_t *)VIRTIO_RBUF0_PA, 512);

  // Synthesize deterministic 2-sector (1024B) write payload using 64-bit stores
  // (8x fewer uncacheable PBMT_NC AXI4 AW bursts than byte-by-byte stores!)
  volatile uint64_t *w64 = (volatile uint64_t *)VIRTIO_WBUF_PA;
  w64[0]  = 0x314345535652534DULL;  // "MSRVSEC1"
  w64[64] = 0x324345535652534DULL;  // "MSRVSEC2"
  for (size_t q = 1; q < 64; ++q) {
    uint64_t v1 = 0, v2 = 0;
    for (size_t b = 0; b < 8; ++b) {
      size_t idx = (q << 3) + b;
      v1 |= ((uint64_t)(((idx * 37U) ^ 0x5AU) & 0xFFU)) << (b << 3);
      v2 |= ((uint64_t)(((idx * 25U) ^ 0xC3U) & 0xFFU)) << (b << 3);
    }
    w64[q]      = v1;
    w64[64 + q] = v2;
  }
  fence_rw();
  uint32_t w_crc = crc32_ieee((const uint8_t *)VIRTIO_WBUF_PA, 1024);

  // Chain 1 & 2: WRITE Sector 1 & Sector 2
  virtio_submit_chain_c(3, 1, 1, VIRTIO_WBUF_PA, 512U, 1);
  virtio_submit_chain_c(6, 1, 2, VIRTIO_WBUF_PA + 512ULL, 512U, 2);

  // Chain 3: Multi-sector READ Sectors 1+2 (1024B)
  virtio_submit_chain_c(9, 0, 1, VIRTIO_RBUF12_PA, 1024U, 3);
  uint32_t r_crc = crc32_ieee((const uint8_t *)VIRTIO_RBUF12_PA, 1024);
  if (r_crc != w_crc) pf_fail(0xC321);
  *out_rt_crc = r_crc;
}

// ============================================================================
// Trap Handler (S-Mode IRQs + CoW Store Page Fault + U-Mode Preemptive Scheduler)
// ============================================================================
trapframe_t *preflight_trap_handler(trapframe_t *tf) {
  uint64_t scause = tf->scause;

  // Interrupts (MSB == 1)
  if ((int64_t)scause < 0) {
    uint64_t code = scause & 0x3FULL;
    if (code == 1ULL) {
      // Supervisor Software Interrupt (SSIP) on Hart 1
      __asm__ volatile("csrc sip, %0" :: "r"(2ULL));
      amo_store(&g_h1_ipi_seen, 1ULL);
      return tf;
    }
    if (code == 5ULL) {
      // Supervisor Timer Interrupt (STIP via hardware Sstc stimecmp)
      write_stimecmp(~0ULL);  // Immediately disarm hardware STIP!
      g_stimer_count++;

      // Preemptive U-mode context switch: Task A -> Task B!
      if (g_in_userspace && g_cur_task == 0ULL && g_task_b_started == 0ULL) {
        g_task_a_tf = *tf;
        g_cur_task = 1ULL;
        g_task_b_started = 1ULL;
        g_preempt_switches++;
        return &g_task_b_tf;
      }
      return tf;
    }
    pf_fail(0x900 | code);
  }

  // Synchronous exceptions
  if (scause == 15ULL && tf->stval == USER_COW_VA) {
    // Genuine Copy-on-Write (CoW) Store Page Fault!
    my_memcpy((void *)USER_COW_CHILD_PA, (const void *)USER_COW_PARENT_PA,
              g_pg16k ? 0x4000U : 0x1000U);
    cbo_flush_line(USER_COW_CHILD_PA);

    // Upgrade VA 0x4177_4000 -> PA 0x8003_8000 with U|R|W and invalidate TLB!
    map_user_16k_block(USER_COW_VA, USER_COW_CHILD_PA, PTE_URW);
    fence_rw();
    sfence_vma_all();

    g_cow_faults++;
    // Schedule hardware Sstc stimecmp to preempt Task A ~150 cycles from now!
    write_stimecmp(rdtime() + 150ULL);
    return tf;  // Resume exact faulting store instruction!
  }

  if (scause == 8ULL) {
    // U-Mode ECALL Syscall
    uint64_t num = tf->regs[17];  // a7
    uint64_t a0  = tf->regs[10];
    uint64_t a1  = tf->regs[11];

    if (num == 64ULL) {  // SYS_WRITE
      g_task_b_sys_write = a1;
      tf->sepc += 4ULL;
      return tf;
    }
    if (num == 93ULL) {  // SYS_EXIT
      if (g_cur_task == 1ULL) {
        // Task B exited -> preemptive scheduler switches back to Task A!
        g_task_b_exit = a0;
        g_cur_task = 0ULL;
        g_preempt_switches++;
        return &g_task_a_tf;
      } else {
        // Task A exited -> both U-mode tasks complete; return to C kernel!
        g_task_a_exit  = a0;
        g_task_a_iters = a1;
        g_in_userspace = 0ULL;
        write_stimecmp(~0ULL);
        return &g_kernel_resume_tf;
      }
    }
    pf_fail(0x980);
  }

  pf_fail(0x9FF);
  return tf;
}

// ============================================================================
// Secondary Hart (Hart 1) C Entry: IPI + Atomics (LR/SC, AMOADD, Zacas) + RFENCE + HSM Stop
// ============================================================================
void preflight_secondary_main(uint64_t hartid) {
  (void)hartid;
  enable_s_irqs();
  amo_store(&g_h1_online, 1ULL);

  // Wait for S-mode IPI from Hart 0
  while (amo_load(&g_h1_ipi_seen) == 0ULL) {
    wfi_wait();
  }

  // Wait for Hart 0 go signal, then execute concurrent SMP atomic stress!
  while (amo_load(&g_smp_go) == 0ULL) {}

  for (int i = 0; i < 32; ++i) {
    lrsc_spin_lock(&g_spin_lock);
    uint64_t v = amo_load(&g_spin_counter);
    amo_store(&g_spin_counter, v + 1ULL);
    lrsc_spin_unlock(&g_spin_lock);
  }
  for (int i = 0; i < 32; ++i) {
    amo_add(&g_amoadd_counter, 1ULL);
  }
  for (int i = 0; i < 32; ++i) {
    zacas_inc(&g_amocas_counter);
  }
  amo_add(&g_smp_done_count, 1ULL);

  // Genuine Cross-Hart RFENCE TLB Shootdown Test:
  // 1. Prime Hart 1's DTLB with VA_RFENCE_TEST -> PA_RFENCE_A (RFENCE_MAGIC_A)
  uint64_t before = *(volatile uint64_t *)VA_RFENCE_TEST;
  if (before != RFENCE_MAGIC_A) pf_fail(0x311);
  amo_store(&g_rfence_step, 1ULL);

  // 2. Wait for Hart 0 to remap PTE -> PA_RFENCE_B and execute SBI_EXT_RFENCE!
  while (amo_load(&g_rfence_step) < 2ULL) {}

  // 3. Re-read VA_RFENCE_TEST WITHOUT local sfence.vma -- MUST see RFENCE_MAGIC_B!
  uint64_t after = *(volatile uint64_t *)VA_RFENCE_TEST;
  amo_store(&g_h1_rfence_after, after);
  amo_store(&g_rfence_step, 3ULL);

  // 4. Cleanly stop Hart 1 via OpenSBI v2.0 SBI_EXT_HSM hart_stop (FID 1)!
  sbi_ecall(SBI_EXT_HSM, 1, 0, 0, 0, 0, 0);
  for (;;) wfi_wait();
}

// ============================================================================
// Hart 0 Main C Supervisor Preflight Orchestrator
// ============================================================================
void preflight_main(uint64_t hartid, uint64_t dtb_pa) {
  (void)hartid;

  // Read boot granule selector in Bare mode before activating MMU
  uint64_t cfg = *(volatile uint64_t *)SBI_BOOT_CFG_PG16K;
  g_pg16k = (cfg == SBI_CFG_4K_MAGIC) ? 0ULL : 1ULL;

  // ---- Stage 0 (0x01): Full Live FDT v17 Validation ----
  validate_fdt(dtb_pa);
  g_stage_mask |= 0x01ULL;

  // ---- Stage 1 (0x02): All 7 OpenSBI v2.0 Extensions Probe + DBCN ----
  sbiret_t r = sbi_ecall(SBI_EXT_BASE, 0, 0, 0, 0, 0, 0);
  if (r.error != 0 || r.value != 0x02000000L) pf_fail(0x110);
  r = sbi_ecall(SBI_EXT_BASE, 1, 0, 0, 0, 0, 0);
  if (r.error != 0 || r.value != 0x4D535256L) pf_fail(0x111);
  r = sbi_ecall(SBI_EXT_BASE, 4, 0, 0, 0, 0, 0);  // mvendorid
  if (r.error != 0) pf_fail(0x112);
  r = sbi_ecall(SBI_EXT_BASE, 5, 0, 0, 0, 0, 0);  // marchid
  if (r.error != 0) pf_fail(0x113);
  r = sbi_ecall(SBI_EXT_BASE, 6, 0, 0, 0, 0, 0);  // mimpid
  if (r.error != 0) pf_fail(0x114);

  const unsigned long exts[7] = {
    SBI_EXT_BASE, SBI_EXT_TIME, SBI_EXT_IPI, SBI_EXT_RFENCE,
    SBI_EXT_HSM, SBI_EXT_SRST, SBI_EXT_DBCN
  };
  for (int i = 0; i < 7; ++i) {
    r = sbi_ecall(SBI_EXT_BASE, 3, exts[i], 0, 0, 0, 0);
    if (r.error != 0 || r.value != 1L) pf_fail(0x120 + (uint64_t)i);
  }
  // Negative probe for unknown extension must return 0
  r = sbi_ecall(SBI_EXT_BASE, 3, 0xDEADBEEFUL, 0, 0, 0, 0);
  if (r.error != 0 || r.value != 0L) pf_fail(0x12F);

  if (g_pg16k) {
    sbi_puts("[PF ] OpenSBI v2.0 + Linux 6.x C Preflight (Sv48 16KB PG16K)\n");
  } else {
    sbi_puts("[PF ] OpenSBI v2.0 + Linux 6.x C Preflight (Sv48 4KB standard)\n");
  }
  g_stage_mask |= 0x02ULL;

  // ---- Stage 2 (0x04): Build & Activate Dual-Granule Sv48 MMU ----
  build_and_enable_sv48();
  enable_s_irqs();
  g_stage_mask |= 0x04ULL;
  uart_puts(g_pg16k ? "[PF ] MMU Sv48-16KB active (L0_idx=1500)\n"
                    : "[PF ] MMU Sv48-4KB active (9b VPNs, 12b offset)\n");

  // ---- Stage 3 (0x08): SMP HSM + IPI + LR/SC + AMOADD + Zacas + RFENCE + HSM Stop ----
  r = sbi_ecall(SBI_EXT_HSM, 2, 1, 0, 0, 0, 0);  // hart_get_status(1) == STOPPED(1)
  if (r.error != 0 || r.value != 1L) pf_fail(0x301);

  r = sbi_ecall(SBI_EXT_HSM, 0, 1, (unsigned long)_preflight_secondary,
                (unsigned long)g_shared_satp, 0, 0);
  if (r.error != 0) pf_fail(0x302);

  r = sbi_ecall(SBI_EXT_HSM, 2, 1, 0, 0, 0, 0);  // STARTED(0)
  if (r.error != 0 || r.value != 0L) pf_fail(0x303);

  while (amo_load(&g_h1_online) == 0ULL) {}

  // Send SBI_EXT_IPI to Hart 1
  r = sbi_ecall(SBI_EXT_IPI, 0, 2UL, 0UL, 0, 0, 0);
  if (r.error != 0) pf_fail(0x304);
  while (amo_load(&g_h1_ipi_seen) == 0ULL) {}

  // Release Hart 1 for concurrent SMP atomic contention!
  amo_store(&g_smp_go, 1ULL);
  for (int i = 0; i < 32; ++i) {
    lrsc_spin_lock(&g_spin_lock);
    uint64_t v = amo_load(&g_spin_counter);
    amo_store(&g_spin_counter, v + 1ULL);
    lrsc_spin_unlock(&g_spin_lock);
  }
  for (int i = 0; i < 32; ++i) {
    amo_add(&g_amoadd_counter, 1ULL);
  }
  for (int i = 0; i < 32; ++i) {
    zacas_inc(&g_amocas_counter);
  }
  amo_add(&g_smp_done_count, 1ULL);
  while (amo_load(&g_smp_done_count) != 2ULL) {}

  if (amo_load(&g_spin_counter) != 64ULL)   pf_fail(0x305);
  if (amo_load(&g_amoadd_counter) != 64ULL) pf_fail(0x306);
  if (amo_load(&g_amocas_counter) != 64ULL) pf_fail(0x307);

  // Genuine cross-hart SBI_EXT_RFENCE (remote_sfence_vma) TLB shootdown!
  while (amo_load(&g_rfence_step) < 1ULL) {}
  map_ram_16k_block(VA_RFENCE_TEST, PA_RFENCE_B, PTE_KRW);
  fence_rw();
  // Remote sfence.vma on Hart 1 (mask=0x2) + self sfence.vma
  r = sbi_ecall(SBI_EXT_RFENCE, 1, 3UL, 0UL, VA_RFENCE_TEST, 0x4000UL, 0);
  if (r.error != 0) pf_fail(0x308);
  amo_store(&g_rfence_step, 2ULL);

  while (amo_load(&g_rfence_step) < 3ULL) {}
  if (amo_load(&g_h1_rfence_after) != RFENCE_MAGIC_B) pf_fail(0x309);
  if (*(volatile uint64_t *)VA_RFENCE_TEST != RFENCE_MAGIC_B) pf_fail(0x30A);

  // Verify Hart 1 cleanly transitioned to HSM STOPPED (1) via hart_stop!
  for (uint32_t spins = 0; spins < 8192U; ++spins) {
    r = sbi_ecall(SBI_EXT_HSM, 2, 1, 0, 0, 0, 0);
    if (r.error == 0 && r.value == 1L) break;
    if (spins == 8191U) pf_fail(0x30B);
  }

  g_stage_mask |= 0x08ULL;
  uart_puts("[PF ] SMP HSM+IPI+LRSC+Zacas+RFENCE+HSM_STOP OK\n");

  // ---- Stage 4 (0x10): Timer via SBI_EXT_TIME AND Direct Hardware Sstc stimecmp ----
  r = sbi_ecall(SBI_EXT_TIME, 0, rdtime() + 180ULL, 0, 0, 0, 0);
  if (r.error != 0) pf_fail(0x401);
  while (g_stimer_count < 1ULL) wfi_wait();

  // Direct S-mode Sstc stimecmp write (zero M-mode trap!)
  write_stimecmp(rdtime() + 180ULL);
  while (g_stimer_count < 2ULL) wfi_wait();
  g_stage_mask |= 0x10ULL;
  uart_puts("[PF ] TIMER SBI_TIME + direct Sstc stimecmp OK\n");

  // ---- Stage 5 (0x20): C Dynamic VirtIO-MMIO v2 Multi-Sector READ+WRITE+CRC32 ----
  uint32_t s0_crc = 0, rt_crc = 0;
  run_virtio_dynamic_c(&s0_crc, &rt_crc);
  g_stage_mask |= 0x20ULL;
  uart_puts("[PF ] VIRTIO-BLK C dynamic DMA RD+WR+CRC32 OK\n");

  // ---- Stage 6 (0x40): U-Mode CoW Page Fault + Preemptive 2-Task Context Switch ----
  *(volatile uint64_t *)USER_COW_PARENT_PA = COW_PARENT_MAGIC;
  *(volatile uint64_t *)USER_COW_CHILD_PA  = 0ULL;
  cbo_flush_line(USER_COW_PARENT_PA);
  cbo_flush_line(USER_COW_CHILD_PA);
  fence_rw();

  my_memset(&g_task_a_tf, 0, sizeof(g_task_a_tf));
  my_memset(&g_task_b_tf, 0, sizeof(g_task_b_tf));
  g_task_a_tf.regs[2] = USER_TASK_A_SP;
  g_task_a_tf.sepc    = USER_TASK_A_VA;
  g_task_a_tf.sstatus = 0x20ULL;  // SPP=0 (U-mode), SPIE=1 (irqs enabled in U-mode!)

  g_task_b_tf.regs[2] = USER_TASK_B_SP;
  g_task_b_tf.sepc    = USER_TASK_B_VA;
  g_task_b_tf.sstatus = 0x20ULL;

  g_cur_task     = 0ULL;
  g_in_userspace = 1ULL;
  preflight_run_userspace(&g_task_a_tf, &g_kernel_resume_tf);

  if (g_cow_faults != 1ULL)                pf_fail(0x601);
  if (g_preempt_switches != 2ULL)          pf_fail(0x602);
  if (g_task_b_sys_write != 0x5A5AB002ULL) pf_fail(0x603);
  if (g_task_b_exit != 0xB002ULL)          pf_fail(0x604);
  if (g_task_a_exit != 0xA001ULL)          pf_fail(0x605);
  if (g_task_a_iters != 400ULL)            pf_fail(0x606);
  if (*(volatile uint64_t *)USER_COW_PARENT_PA != COW_PARENT_MAGIC) pf_fail(0x607);
  if (*(volatile uint64_t *)USER_COW_CHILD_PA  != COW_CHILD_MAGIC)  pf_fail(0x608);

  g_stage_mask |= 0x40ULL;
  uart_puts("[PF ] U-MODE CoW(scause=15)+PREEMPT(A<->B)+ECALL OK\n");

  // ---- Stage 7 (0x80): Publish Telemetry & Clean Shutdown via SBI_EXT_SRST ----
  g_stage_mask |= 0x80ULL;
  uart_puts("[PF ] PREFLIGHT COMPLETE -> SBI_EXT_SRST SHUTDOWN\n");

  volatile uint64_t *mb0 = (volatile uint64_t *)(CLUSTER_CSR_BASE + 0x60ULL);
  volatile uint64_t *mb1 = (volatile uint64_t *)(CLUSTER_CSR_BASE + 0x68ULL);
  volatile uint64_t *mb3 = (volatile uint64_t *)(CLUSTER_CSR_BASE + 0x78ULL);

  uint32_t hi_meta = (uint32_t)(((g_cow_faults & 0xFFU) << 24) |
                                ((g_preempt_switches & 0xFFU) << 16) |
                                ((g_stimer_count & 0xFFU) << 8) |
                                (g_pg16k & 0xFFU));
  *mb1 = ((uint64_t)hi_meta << 32) | (uint64_t)s0_crc;
  *mb3 = (uint64_t)rt_crc;
  *mb0 = (g_pg16k ? PF16_DONE_HI : PF4K_DONE_HI) | g_stage_mask;
  fence_rw();

  // OpenSBI v2.0 SBI_EXT_SRST: system_reset(SHUTDOWN=0, NO_REASON=0)
  sbi_ecall(SBI_EXT_SRST, 0, 0, 0, 0, 0, 0);
  for (;;) wfi_wait();
}
