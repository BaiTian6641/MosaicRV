# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# sim/os_bringup/kernel_16k_smp_stub.S -- S-Mode 16 KiB-Granule Sv48 SMP
# POSIX-Style Kernel + Genuine Software-Created Dynamic VirtIO-MMIO v2 DMA
#
# Linked at:
#   - Kernel .text / .rodata : 0x8002_0000 (16 KiB page, L0_RAM[8])
#   - Kernel .data / stacks  : 0x8002_5400 (inside 0x8002_4000, L0_RAM[9])
#   - User   .text / data    : PA 0x8003_0000 -> mapped at VA 0x4177_0000
#                              (L1[32], L0[1500] proving 11-bit PG16K indexing!)
#
# Live Hardware Bring-Up Stages Verified on MosaicRV `w4_cluster_top`:
#   Bit 0 (0x01): Live FDT v17 (.dtb) parse in RAM (0xd00dfeed, cpus=2, pg16k)
#   Bit 1 (0x02): Dynamic Sv48 16 KiB-granule (PG16K) page tables + satp + sfence.vma
#   Bit 2 (0x04): SMP Hart 1 wakeup via SBI_EXT_HSM + SBI_EXT_IPI + MoXOR-L2 AMO barrier
#   Bit 3 (0x08): S-mode timer interrupt via SBI_EXT_TIME/Sstc (scause=0x8000000000000005)
#   Bit 4 (0x10): Direct UART16550A console output through Sv48-PG16K virtual MMIO
#   Bit 5 (0x20): Genuine S-mode software-created VirtIO-MMIO v2 3-desc chains:
#                 READ Sector 0 + WRITE Sector 1 + WRITE Sector 2 +
#                 MULTI-SECTOR READ Sectors 1+2 (1024B) + SW IEEE CRC32 round-trip!
#   Bit 6 (0x40): U-mode sret @ non-identity 16 KiB VA + 4x4 KiB sub-pages + ecall (scause=8)
# ============================================================================

.equ UART_BASE,            0x10000000
.equ VIRTIO_BASE,          0x10001000
.equ CLUSTER_CSR_BASE,     0x10020000

.equ SBI_NEG_CFG_ADDR,     0x80004010

.equ KERNEL_TEXT_PA,       0x80020000
.equ KERNEL_DATA_PAGE_PA,  0x80024000
.equ USER_PAGE_PA,         0x80030000
.equ USER_PAGE_VA,         0x41770000
.equ USER_STACK_VA,        0x41773F00

# 16 KiB-aligned Sv48-PG16K page tables
.equ PT_L3_PA,             0x80040000
.equ PT_L2_PA,             0x80044000
.equ PT_L1_PA,             0x80048000
.equ PT_L0_USER_PA,        0x80054000
.equ PT_L0_RAM_PA,         0x80080000

# VirtIO-MMIO DMA page (mapped with Svpbmt PBMT_NC; strictly ZERO at reset!)
.equ VIRTIO_DMA_PAGE_PA,   0x800A0000
.equ VIRTIO_DESC_PA,       0x800A0100
.equ VIRTIO_AVAIL_PA,      0x800A0200
.equ VIRTIO_USED_PA,       0x800A0300
.equ VIRTIO_HDR_PA,        0x800A0400
.equ VIRTIO_STAT_PA,       0x800A0500
.equ VIRTIO_WBUF_PA,       0x800A0800
.equ VIRTIO_RBUF0_PA,      0x800A1000
.equ VIRTIO_RBUF12_PA,     0x800A1400

# Clean L2-set eviction scratch window (64 KiB = 4 x 16 KiB pages, PBMT_NC)
.equ L2_EVICT_SCRATCH_PA,  0x80100000

.equ DTB_PAGE_PA,          0x80180000

# Kernel shared telemetry & synchronization block (inside 0x8002_4000 page)
.equ KD_BASE,              0x80025400
.equ KD_DTB_CPUS,          0x80025400
.equ KD_DTB_PG16K,         0x80025408
.equ KD_STAGE_MASK,        0x80025410
.equ KD_HART1_ONLINE,      0x80025418
.equ KD_HART1_IPI,         0x80025420
.equ KD_SMP_BARRIER,       0x80025428
.equ KD_SMP_MSG_H0,        0x80025430
.equ KD_SMP_MSG_H1,        0x80025438
.equ KD_STIMER_SEEN,       0x80025440
.equ KD_STIMER_CAUSE,      0x80025448
.equ KD_VIRTIO_CRC32,      0x80025450
.equ KD_USER_SYSCALL,      0x80025458
.equ KD_USER_CAUSE,        0x80025460
.equ KD_USER_DIGEST,       0x80025468
.equ KD_SBI_SPEC_VER,      0x80025470
.equ KD_NEG_FLAGS,         0x80025478
.equ KD_TOHOST,            0x80025480
.equ KD_VIRTIO_RT_CRC32,   0x80025488
.equ KD_VIRTIO_W_CRC32,    0x80025490

.equ KD_H0_STACK_TOP,      0x80025800
.equ KD_H1_STACK_TOP,      0x80025B00

# SBI Extension IDs
.equ SBI_EXT_BASE,         0x00000010
.equ SBI_EXT_TIME,         0x54494D45
.equ SBI_EXT_IPI,          0x00735049
.equ SBI_EXT_RFENCE,       0x52464E43
.equ SBI_EXT_HSM,          0x0048534D
.equ SBI_EXT_SRST,         0x53525354
.equ SBI_EXT_DBCN,         0x4442434E

# PTE flag masks
.equ PTE_V,                0x001
.equ PTE_KRO,              0x043   # V|R|A
.equ PTE_KRX,              0x04B   # V|R|X|A
.equ PTE_KRW,              0x0C7   # V|R|W|A|D
.equ PTE_URWX,             0x0DF   # V|R|W|X|U|A|D

# Expected verification constants
.equ FDT_MAGIC,            0xD00DFEED
.equ SMP_MAGIC_H0,         0x534D5031364B4F4B  # "SMP16KOK"
.equ SMP_MAGIC_H1,         0x48415254314F4B21  # "HART1OK!"
.equ VIRTIO_SECT0_MAGIC,   0x304B4C425652534D  # "MSRVBLK0"
.equ VIRTIO_SECT1_MAGIC,   0x314345535652534D  # "MSRVSEC1"
.equ VIRTIO_SECT2_MAGIC,   0x324345535652534D  # "MSRVSEC2"
.equ USER_EXIT_TOKEN,      0x55AA164B
.equ USER_EXP_DIGEST,      0xFF553355FFDD1111
.equ SYS_EXIT_NUM,         93
.equ DONE_MAGIC_HI,        0x5732324F00000000  # "W22O"

.section .text.kernel
.globl _kernel_start
_kernel_start:
    # Hart 0 enters here in S-mode (Bare MMU) with a0=0, a1=DTB_PA
    li    sp, KD_H0_STACK_TOP
    csrw  sscratch, zero
    la    t0, s_trap_vector
    csrw  stvec, t0
    mv    s0, a1                    # s0 = DTB physical address
    li    s11, 0                    # s11 = live stage pass bitmask (bits 0..6)

    # Capture optional negative-control flags from boot config before MMU enable
    li    t0, SBI_NEG_CFG_ADDR
    ld    t1, 0(t0)
    li    t2, KD_NEG_FLAGS
    sd    t1, 0(t2)

    # ------------------------------------------------------------------------
    # Stage 0: Probe ALL 7 OpenSBI v2.0 Extensions & Print Early SBI Console
    # ------------------------------------------------------------------------
    li    a7, SBI_EXT_BASE
    li    a6, 0                     # sbi_get_spec_version
    ecall
    bnez  a0, kernel_fail
    li    t0, KD_SBI_SPEC_VER
    sd    a1, 0(t0)

    # Probe TIME, IPI, RFENCE, HSM, SRST, DBCN extensions
    li    a7, SBI_EXT_BASE
    li    a6, 3
    li    a0, SBI_EXT_TIME
    ecall
    beqz  a1, kernel_fail
    li    a7, SBI_EXT_BASE
    li    a6, 3
    li    a0, SBI_EXT_IPI
    ecall
    beqz  a1, kernel_fail
    li    a7, SBI_EXT_BASE
    li    a6, 3
    li    a0, SBI_EXT_RFENCE
    ecall
    beqz  a1, kernel_fail
    li    a7, SBI_EXT_BASE
    li    a6, 3
    li    a0, SBI_EXT_HSM
    ecall
    beqz  a1, kernel_fail
    li    a7, SBI_EXT_BASE
    li    a6, 3
    li    a0, SBI_EXT_SRST
    ecall
    beqz  a1, kernel_fail
    li    a7, SBI_EXT_BASE
    li    a6, 3
    li    a0, SBI_EXT_DBCN
    ecall
    beqz  a1, kernel_fail

    # Print SBI firmware banner over SBI_EXT_DBCN (console_write_byte)
    la    a0, str_sbi_banner
    call  sbi_puts

    # ------------------------------------------------------------------------
    # Stage 1 (Bit 0): Parse Live Flattened Device Tree (.dtb) at a1
    # ------------------------------------------------------------------------
    mv    a0, s0
    call  be32_load
    li    t0, FDT_MAGIC
    bne   a0, t0, kernel_fail

    addi  a0, s0, 8                 # off_dt_struct
    call  be32_load
    add   s1, s0, a0                # s1 = struct_ptr

    addi  a0, s0, 12                # off_dt_strings
    call  be32_load
    add   s2, s0, a0                # s2 = strings_base

    addi  a0, s0, 20                # version (>= 17)
    call  be32_load
    li    t0, 17
    blt   a0, t0, kernel_fail

    li    s3, 0                     # s3 = cpu_count
    li    s4, 0                     # s4 = pg16k_capable_found

dtb_walk_loop:
    mv    a0, s1
    call  be32_load
    addi  s1, s1, 4
    li    t0, 1                     # FDT_BEGIN_NODE
    beq   a0, t0, dtb_tok_begin
    li    t0, 2                     # FDT_END_NODE
    beq   a0, t0, dtb_walk_loop
    li    t0, 4                     # FDT_NOP
    beq   a0, t0, dtb_walk_loop
    li    t0, 3                     # FDT_PROP
    beq   a0, t0, dtb_tok_prop
    li    t0, 9                     # FDT_END
    beq   a0, t0, dtb_walk_done
    j     kernel_fail

dtb_tok_begin:
    lbu   t0, 0(s1)
    li    t1, 0x63                  # 'c'
    bne   t0, t1, dtb_skip_name
    lbu   t0, 1(s1)
    li    t1, 0x70                  # 'p'
    bne   t0, t1, dtb_skip_name
    lbu   t0, 2(s1)
    li    t1, 0x75                  # 'u'
    bne   t0, t1, dtb_skip_name
    lbu   t0, 3(s1)
    li    t1, 0x40                  # '@'
    bne   t0, t1, dtb_skip_name
    addi  s3, s3, 1

dtb_skip_name:
    lbu   t0, 0(s1)
    addi  s1, s1, 1
    bnez  t0, dtb_skip_name
    addi  s1, s1, 3
    andi  s1, s1, -4
    j     dtb_walk_loop

dtb_tok_prop:
    mv    a0, s1                    # prop len
    call  be32_load
    mv    s5, a0
    addi  a0, s1, 4                 # nameoff
    call  be32_load
    add   t2, s2, a0                # t2 = &strings[nameoff]
    addi  s1, s1, 8

    la    t3, str_prop_pg16k
dtb_cmp_pg16k:
    lbu   t0, 0(t3)
    beqz  t0, dtb_found_pg16k
    lbu   t1, 0(t2)
    bne   t0, t1, dtb_skip_propval
    addi  t2, t2, 1
    addi  t3, t3, 1
    j     dtb_cmp_pg16k

dtb_found_pg16k:
    li    s4, 1

dtb_skip_propval:
    add   s1, s1, s5
    addi  s1, s1, 3
    andi  s1, s1, -4
    j     dtb_walk_loop

dtb_walk_done:
    li    t0, KD_DTB_CPUS
    sd    s3, 0(t0)
    li    t0, KD_DTB_PG16K
    sd    s4, 0(t0)
    li    t0, 2
    bne   s3, t0, kernel_fail
    beqz  s4, kernel_fail
    ori   s11, s11, 0x01            # Stage 0 PASS: DTB verified!

    # ------------------------------------------------------------------------
    # Stage 2 (Bit 1): Build Sv48 16 KiB-Granule (PG16K) Page Tables & Enable MMU
    # ------------------------------------------------------------------------
    li    t0, PT_L3_PA
    li    t1, PT_L2_PA
    srli  t1, t1, 2
    ori   t1, t1, PTE_V
    sd    t1, 0(t0)

    li    t0, PT_L2_PA
    li    t1, PT_L1_PA
    srli  t1, t1, 2
    ori   t1, t1, PTE_V
    sd    t1, 0(t0)

    # L1[8]  (0x1000_0000..0x11FF_FFFF): 32 MiB Sv48-PG16K L1 leaf superpage (MMIO)
    li    t0, PT_L1_PA
    li    t1, UART_BASE
    srli  t1, t1, 2
    ori   t1, t1, PTE_KRW
    sd    t1, 64(t0)

    # L1[32] (0x4000_0000 User) -> PT_L0_USER
    li    t1, PT_L0_USER_PA
    srli  t1, t1, 2
    ori   t1, t1, PTE_V
    sd    t1, 256(t0)

    # L1[64] (0x8000_0000 RAM)  -> PT_L0_RAM
    li    t1, PT_L0_RAM_PA
    srli  t1, t1, 2
    ori   t1, t1, PTE_V
    sd    t1, 512(t0)

    # L0_USER[1500] (VA 0x4177_0000 -> PA 0x8003_0000, proves 11-bit PG16K index!)
    li    t0, PT_L0_USER_PA
    li    t2, 12000
    add   t0, t0, t2
    li    t1, USER_PAGE_PA
    srli  t1, t1, 2
    ori   t1, t1, PTE_URWX
    sd    t1, 0(t0)

    # L0_RAM entries (each 16 KiB = 0x4000)
    li    t0, PT_L0_RAM_PA
    li    t1, KERNEL_TEXT_PA
    srli  t1, t1, 2
    ori   t1, t1, PTE_KRX
    sd    t1, 64(t0)                # L0_RAM[8]  0x8002_0000

    li    t1, KERNEL_DATA_PAGE_PA
    srli  t1, t1, 2
    ori   t1, t1, PTE_KRW
    sd    t1, 72(t0)                # L0_RAM[9]  0x8002_4000

    li    t2, 0x2000000000000000    # PTE_PBMT_NC = (1 << 61)
    li    t1, VIRTIO_DMA_PAGE_PA
    srli  t1, t1, 2
    ori   t1, t1, PTE_KRW
    or    t1, t1, t2
    sd    t1, 320(t0)               # L0_RAM[40] 0x800A_0000 (VirtIO DMA, PBMT_NC)

    # L0_RAM[64..67] (0x8010_0000..0x8010_FFFF): 64 KiB clean L2-set eviction scratch (PBMT_NC)
    li    t1, 0x80100000
    srli  t1, t1, 2
    ori   t1, t1, PTE_KRO
    or    t1, t1, t2
    sd    t1, 512(t0)               # L0_RAM[64]
    li    t1, 0x80104000
    srli  t1, t1, 2
    ori   t1, t1, PTE_KRO
    or    t1, t1, t2
    sd    t1, 520(t0)               # L0_RAM[65]
    li    t1, 0x80108000
    srli  t1, t1, 2
    ori   t1, t1, PTE_KRO
    or    t1, t1, t2
    sd    t1, 528(t0)               # L0_RAM[66]
    li    t1, 0x8010C000
    srli  t1, t1, 2
    ori   t1, t1, PTE_KRO
    or    t1, t1, t2
    sd    t1, 536(t0)               # L0_RAM[67]

    # L0_RAM[96] (0x8018_0000 Live DTB page): R|A
    li    t1, DTB_PAGE_PA
    srli  t1, t1, 2
    ori   t1, t1, PTE_KRO
    sd    t1, 768(t0)

    # Flush all newly written page-table cache lines from WB-L1D -> MoXOR-L2 via Zicbom
    li    t0, PT_L3_PA
    cbo.flush 0(t0)
    li    t0, PT_L2_PA
    cbo.flush 0(t0)
    li    t0, PT_L1_PA
    addi  t1, t0, 64
    cbo.flush 0(t1)
    addi  t1, t0, 256
    cbo.flush 0(t1)
    addi  t1, t0, 512
    cbo.flush 0(t1)
    li    t0, PT_L0_USER_PA
    li    t1, 12000
    add   t1, t0, t1
    cbo.flush 0(t1)
    li    t0, PT_L0_RAM_PA
    addi  t1, t0, 64
    cbo.flush 0(t1)
    addi  t1, t0, 320
    cbo.flush 0(t1)
    addi  t1, t0, 512
    cbo.flush 0(t1)
    addi  t1, t0, 768
    cbo.flush 0(t1)

    fence rw, rw

    # Build satp = (MODE=9 [Sv48] << 60) | (PT_L3_PA >> 12) and activate!
    li    s6, PT_L3_PA
    srli  s6, s6, 12
    li    t0, 0x9000000000000000
    or    s6, s6, t0
    csrw  satp, s6
    sfence.vma zero, zero

    # Verify satp.MODE == 9 and re-read DTB magic via live Sv48-PG16K translation
    csrr  t0, satp
    srli  t0, t0, 60
    li    t1, 9
    bne   t0, t1, kernel_fail
    mv    a0, s0
    call  be32_load
    li    t0, FDT_MAGIC
    bne   a0, t0, kernel_fail
    ori   s11, s11, 0x02            # Stage 1 PASS: Sv48 16 KiB MMU active!

    # ------------------------------------------------------------------------
    # Stage 3 (Bit 2): S-Mode Trap Setup + SMP Hart 1 Bring-Up (HSM + IPI + L2)
    # ------------------------------------------------------------------------
    la    t0, s_trap_vector
    csrw  stvec, t0
    li    t0, 0x222
    csrw  sie, t0
    csrsi sstatus, 2

    li    t0, KD_SMP_MSG_H0
    li    t1, SMP_MAGIC_H0
    sd    t1, 0(t0)
    fence rw, rw

    # Wake Hart 1 via SBI_EXT_HSM hart_start(hartid=1, start_addr, opaque=satp)
    li    a7, SBI_EXT_HSM
    li    a6, 0
    li    a0, 1
    la    a1, kernel_secondary_entry
    mv    a2, s6
    ecall
    bnez  a0, kernel_fail

    li    t0, KD_HART1_ONLINE
wait_h1_online:
    ld    t1, 0(t0)
    beqz  t1, wait_h1_online

    # Send cross-core S-mode software IPI to Hart 1 via SBI_EXT_IPI
    li    a7, SBI_EXT_IPI
    li    a6, 0
    li    a0, 2
    li    a1, 0
    ecall
    bnez  a0, kernel_fail

    li    t0, KD_HART1_IPI
wait_h1_ipi:
    ld    t1, 0(t0)
    beqz  t1, wait_h1_ipi

    # Atomic SMP arrival barrier across MoXOR-L2
    li    t0, KD_SMP_BARRIER
    li    t1, 1
    amoadd.d.aqrl zero, t1, (t0)
    li    t2, 2
wait_smp_barrier:
    ld    t1, 0(t0)
    bne   t1, t2, wait_smp_barrier

    li    t0, KD_SMP_MSG_H1
    ld    t1, 0(t0)
    li    t2, SMP_MAGIC_H1
    bne   t1, t2, kernel_fail
    ori   s11, s11, 0x04            # Stage 2 PASS: SMP HSM + IPI + MoXOR-L2!

    # ------------------------------------------------------------------------
    # Stage 4 (Bit 3): S-Mode Timer Interrupt via SBI_EXT_TIME / Sstc
    # ------------------------------------------------------------------------
    csrr  t0, time
    addi  a0, t0, 256
    li    a7, SBI_EXT_TIME
    li    a6, 0
    ecall
    bnez  a0, kernel_fail

    li    t0, KD_STIMER_SEEN
wait_stimer_irq:
    ld    t1, 0(t0)
    bnez  t1, stimer_irq_arrived
    wfi
    j     wait_stimer_irq
stimer_irq_arrived:

    li    t0, KD_STIMER_CAUSE
    ld    t1, 0(t0)
    li    t2, 0x8000000000000005
    bne   t1, t2, kernel_fail
    ori   s11, s11, 0x08            # Stage 3 PASS: S-mode Timer IRQ!

    # ------------------------------------------------------------------------
    # Stage 5 (Bit 4): Direct UART16550A Boot Log via Sv48-PG16K Virtual MMIO
    # ------------------------------------------------------------------------
    la    a0, str_os_progress
    call  uart_puts
    ori   s11, s11, 0x10            # Stage 4 PASS: Direct UART16550A MMIO!

    # ------------------------------------------------------------------------
    # Stage 6 (Bit 5): Genuine S-Mode Dynamic VirtIO-MMIO v2 Multi-Sector
    # READ + WRITE + Round-Trip IEEE CRC32 (ZERO Host Descriptor Pre-Pop!)
    # ------------------------------------------------------------------------
    li    s7, VIRTIO_BASE
    lwu   t0, 0x000(s7)             # MagicValue == 0x74726976 ("virt")
    li    t1, 0x74726976
    bne   t0, t1, kernel_fail
    lwu   t0, 0x004(s7)             # Version == 2
    li    t1, 2
    bne   t0, t1, kernel_fail
    lwu   t0, 0x008(s7)             # DeviceID == 2 (blk)
    bne   t0, t1, kernel_fail
    lwu   t0, 0x00C(s7)             # VendorID == 0x4D535256 ("MSRV")
    li    t1, 0x4D535256
    bne   t0, t1, kernel_fail

    # VirtIO v2 initialization sequence
    sw    zero, 0x070(s7)           # Status = 0 (reset)
    fence rw, rw
    li    t0, 3                     # ACKNOWLEDGE | DRIVER
    sw    t0, 0x070(s7)
    fence rw, rw
    li    t0, 1
    sw    t0, 0x014(s7)             # DeviceFeaturesSel = 1
    fence rw, rw
    lwu   t1, 0x010(s7)             # VIRTIO_F_VERSION_1 (bit 0)
    andi  t1, t1, 1
    beqz  t1, kernel_fail
    sw    t0, 0x024(s7)             # DriverFeaturesSel = 1
    sw    t0, 0x020(s7)             # DriverFeatures[63:32] = 1
    li    t0, 0x0B                  # ACKNOWLEDGE | DRIVER | FEATURES_OK
    sw    t0, 0x070(s7)

    # Configure Split Virtqueue 0
    sw    zero, 0x030(s7)           # QueueSel = 0
    fence rw, rw
    lwu   t0, 0x034(s7)             # QueueNumMax >= 16
    li    t1, 16
    blt   t0, t1, kernel_fail
    sw    t1, 0x038(s7)             # QueueNum = 16

    li    t0, VIRTIO_DESC_PA
    sw    t0, 0x080(s7)
    sw    zero, 0x084(s7)
    li    t0, VIRTIO_AVAIL_PA
    sw    t0, 0x090(s7)
    sw    zero, 0x094(s7)
    li    t0, VIRTIO_USED_PA
    sw    t0, 0x0A0(s7)
    sw    zero, 0x0A4(s7)

    li    t0, 1
    sw    t0, 0x044(s7)             # QueueReady = 1
    li    t0, 0x0F                  # + DRIVER_OK
    sw    t0, 0x070(s7)
    fence rw, rw

    # ---- Chain 0 (desc 0..2): Dynamic READ Sector 0 (512B -> VIRTIO_RBUF0_PA) ----
    li    a0, 0                     # head_idx = 0
    li    a1, 0                     # req_type = VIRTIO_BLK_T_IN (READ)
    li    a2, 0                     # sector = 0
    li    a3, VIRTIO_RBUF0_PA       # data_pa
    li    a4, 512                   # data_len
    li    a5, 0                     # slot = 0
    call  virtio_submit_chain

    # Verify Sector 0 header magic ("MSRVBLK0") & compute IEEE CRC32
    li    t0, VIRTIO_RBUF0_PA
    ld    t1, 0(t0)
    li    t2, VIRTIO_SECT0_MAGIC
    bne   t1, t2, kernel_fail

    li    a0, VIRTIO_RBUF0_PA
    li    a1, 512
    call  crc32_ieee
    mv    s8, a0                    # s8 = Sector 0 CRC32
    li    t0, KD_VIRTIO_CRC32
    sd    s8, 0(t0)

    # ---- Synthesize 2-Sector (1024B) Deterministic Write Payload in VIRTIO_WBUF_PA ----
    # Sector 1 (+0..511):   "MSRVSEC1" + ((i * 37) ^ 0x5A) for i=8..511
    li    t0, VIRTIO_WBUF_PA
    li    t1, VIRTIO_SECT1_MAGIC
    sd    t1, 0(t0)
    li    t2, 8
    li    t3, 512
gen_sec1_loop:
    slli  t4, t2, 2                 # 4*i
    slli  t5, t2, 5                 # 32*i
    add   t4, t4, t5                # 36*i
    add   t4, t4, t2                # 37*i
    xori  t4, t4, 0x5A
    add   t5, t0, t2
    sb    t4, 0(t5)
    addi  t2, t2, 1
    blt   t2, t3, gen_sec1_loop

    # Sector 2 (+512..1023): "MSRVSEC2" + ((i * 25) ^ 0xC3) for i=8..511
    addi  t0, t0, 512
    li    t1, VIRTIO_SECT2_MAGIC
    sd    t1, 0(t0)
    li    t2, 8
gen_sec2_loop:
    slli  t4, t2, 3                 # 8*i
    slli  t5, t2, 4                 # 16*i
    add   t4, t4, t5                # 24*i
    add   t4, t4, t2                # 25*i
    xori  t4, t4, 0xC3
    add   t5, t0, t2
    sb    t4, 0(t5)
    addi  t2, t2, 1
    blt   t2, t3, gen_sec2_loop
    fence rw, rw

    # Compute expected 1024B write-payload CRC32 in software BEFORE DMA WRITE!
    li    a0, VIRTIO_WBUF_PA
    li    a1, 1024
    call  crc32_ieee
    mv    s10, a0                   # s10 = expected write CRC32
    li    t0, KD_VIRTIO_W_CRC32
    sd    s10, 0(t0)

    # ---- Chain 1 (desc 3..5): Dynamic WRITE Sector 1 (512B from VIRTIO_WBUF_PA+0) ----
    li    a0, 3                     # head_idx = 3
    li    a1, 1                     # req_type = VIRTIO_BLK_T_OUT (WRITE)
    li    a2, 1                     # sector = 1
    li    a3, VIRTIO_WBUF_PA        # data_pa
    li    a4, 512                   # data_len
    li    a5, 1                     # slot = 1
    call  virtio_submit_chain

    # ---- Chain 2 (desc 6..8): Dynamic WRITE Sector 2 (512B from VIRTIO_WBUF_PA+512) ----
    li    a0, 6                     # head_idx = 6
    li    a1, 1                     # req_type = VIRTIO_BLK_T_OUT (WRITE)
    li    a2, 2                     # sector = 2
    li    a3, VIRTIO_WBUF_PA
    addi  a3, a3, 512               # data_pa = WBUF + 512
    li    a4, 512                   # data_len
    li    a5, 2                     # slot = 2
    call  virtio_submit_chain

    # ---- Chain 3 (desc 9..11): Multi-Sector READ Sectors 1+2 (1024B -> VIRTIO_RBUF12_PA) ----
    li    a0, 9                     # head_idx = 9
    li    a1, 0                     # req_type = VIRTIO_BLK_T_IN (READ)
    li    a2, 1                     # start sector = 1 (reads Sectors 1 & 2!)
    li    a3, VIRTIO_RBUF12_PA      # data_pa
    li    a4, 1024                  # 2 sectors = 1024 bytes!
    li    a5, 3                     # slot = 3
    call  virtio_submit_chain

    # Verify read-back magics ("MSRVSEC1", "MSRVSEC2") & exact 1024B round-trip CRC32!
    li    t0, VIRTIO_RBUF12_PA
    ld    t1, 0(t0)
    li    t2, VIRTIO_SECT1_MAGIC
    bne   t1, t2, kernel_fail_crc
    ld    t1, 512(t0)
    li    t2, VIRTIO_SECT2_MAGIC
    bne   t1, t2, kernel_fail_crc

    li    a0, VIRTIO_RBUF12_PA
    li    a1, 1024
    call  crc32_ieee
    li    t0, KD_VIRTIO_RT_CRC32
    sd    a0, 0(t0)
    cbo.flush 0(t0)
    bne   a0, s10, kernel_fail_crc  # Negative control catches corrupted DMA byte here!

    # Publish round-trip CRC32 in Cluster CSR MAILBOX3 (+0x78)
    li    t0, CLUSTER_CSR_BASE
    sd    a0, 0x78(t0)

    ori   s11, s11, 0x20            # Stage 5 PASS: Dynamic multi-sector VirtIO READ/WRITE!

    la    a0, str_virtio_ok
    call  uart_puts

    # ------------------------------------------------------------------------
    # Stage 7 (Bit 6): Enter U-Mode via sret @ Non-Identity 16 KiB VA 0x4177_0000
    # ------------------------------------------------------------------------
    csrw  sscratch, sp
    li    t0, USER_PAGE_VA
    csrw  sepc, t0

    csrr  t0, sstatus
    li    t1, 0x102                 # clear SPP(8) and SIE(1)
    not   t1, t1
    and   t0, t0, t1
    ori   t0, t0, 0x20              # set SPIE(5)
    csrw  sstatus, t0

    li    sp, USER_STACK_VA
    sret

kernel_after_user_syscall:
    li    t0, KD_USER_SYSCALL
    ld    t1, 0(t0)
    li    t2, 1
    bne   t1, t2, kernel_fail
    li    t0, KD_USER_CAUSE
    ld    t1, 0(t0)
    li    t2, 8
    bne   t1, t2, kernel_fail
    li    t0, KD_USER_DIGEST
    ld    s9, 0(t0)
    li    t2, USER_EXP_DIGEST
    bne   s9, t2, kernel_fail
    ori   s11, s11, 0x40            # Stage 6 PASS: U-mode 16KB VA + ecall (scause=8)!

    la    a0, str_boot_complete
    call  uart_puts

    # ------------------------------------------------------------------------
    # Stage 8: Publish Verified Completion Signature + tohost=1 + SBI_EXT_SRST
    # ------------------------------------------------------------------------
    li    t0, KD_STAGE_MASK
    sd    s11, 0(t0)
    li    t0, KD_TOHOST
    li    t1, 1
    sd    t1, 0(t0)
    cbo.flush 0(t0)
    fence rw, rw

    li    t0, CLUSTER_CSR_BASE
    slli  t1, s9, 32                # upper 32b = user_digest[31:0]
    slli  t2, s8, 32
    srli  t2, t2, 32                # lower 32b = virtio_sector0_crc32[31:0]
    or    t1, t1, t2
    sd    t1, 0x68(t0)              # MAILBOX1 = {user_digest_lo32, virtio_crc32}

    li    t1, DONE_MAGIC_HI         # "W22O" << 32
    or    t1, t1, s11               # | 0x7F (all 7 stages PASS!)
    sd    t1, 0x60(t0)              # MAILBOX0 = 0x5732324F_0000007F
    fence rw, rw

    # Clean system shutdown via OpenSBI v2.0 SBI_EXT_SRST (type=0 SHUTDOWN, reason=0)
    li    a7, SBI_EXT_SRST
    li    a6, 0
    li    a0, 0
    li    a1, 0
    ecall

kernel_halt:
    wfi
    j     kernel_halt

kernel_fail_crc:
    li    t0, CLUSTER_CSR_BASE
    li    t1, 0xFA1100000000C321
    sd    t1, 0x60(t0)
    j     kernel_halt

kernel_fail_notify:
    li    t0, CLUSTER_CSR_BASE
    li    t1, 0xFA1100000000D001
    sd    t1, 0x60(t0)
    j     kernel_halt

kernel_fail:
    li    t0, CLUSTER_CSR_BASE
    li    t1, 0xFA11000000000000
    or    t1, t1, s11
    sd    t1, 0x60(t0)
    j     kernel_halt

# ============================================================================
# Secondary Hart (Hart 1) S-Mode SMP Entry (woken via SBI_EXT_HSM)
# ============================================================================
.p2align 2
kernel_secondary_entry:
    csrw  satp, a1
    sfence.vma zero, zero

    li    sp, KD_H1_STACK_TOP
    csrw  sscratch, zero
    la    t0, s_trap_vector
    csrw  stvec, t0
    li    t0, 0x222
    csrw  sie, t0
    csrsi sstatus, 2

    li    t0, KD_HART1_ONLINE
    li    t1, 1
    sd    t1, 0(t0)
    fence rw, rw

    li    t0, KD_HART1_IPI
h1_wait_ipi:
    ld    t1, 0(t0)
    bnez  t1, h1_ipi_arrived
    wfi
    j     h1_wait_ipi
h1_ipi_arrived:

    li    t0, KD_SMP_MSG_H0
    ld    t1, 0(t0)
    li    t2, SMP_MAGIC_H0
    bne   t1, t2, h1_halt

    li    t0, KD_SMP_MSG_H1
    li    t1, SMP_MAGIC_H1
    sd    t1, 0(t0)
    fence rw, rw
    li    t0, KD_SMP_BARRIER
    li    t1, 1
    amoadd.d.aqrl zero, t1, (t0)

h1_halt:
    wfi
    j     h1_halt

# ============================================================================
# S-Mode Unified Trap Vector (Timer IRQ=5, Software IPI=1, U-Mode ecall=8)
# ============================================================================
.p2align 2
s_trap_vector:
    csrrw sp, sscratch, sp
    bnez  sp, s_trap_stack_ready
    csrrw sp, sscratch, sp
s_trap_stack_ready:
    addi  sp, sp, -128
    sd    ra,   0(sp)
    sd    t0,   8(sp)
    sd    t1,  16(sp)
    sd    t2,  24(sp)
    sd    t3,  32(sp)
    sd    a0,  40(sp)
    sd    a1,  48(sp)
    sd    a6,  56(sp)
    sd    a7,  64(sp)

    csrr  t0, scause
    bltz  t0, s_trap_is_irq

    li    t1, 8
    bne   t0, t1, s_trap_unexpected

    li    t1, SYS_EXIT_NUM
    bne   a7, t1, s_trap_unexpected
    li    t1, USER_EXIT_TOKEN
    bne   a0, t1, s_trap_unexpected

    li    t1, KD_USER_CAUSE
    sd    t0, 0(t1)
    li    t1, KD_USER_DIGEST
    sd    a1, 0(t1)
    li    t1, KD_USER_SYSCALL
    li    t2, 1
    sd    t2, 0(t1)

    csrw  sscratch, zero
    la    t1, kernel_after_user_syscall
    csrw  sepc, t1
    csrr  t1, sstatus
    ori   t1, t1, 0x100
    csrw  sstatus, t1
    addi  sp, sp, 128
    sret

s_trap_is_irq:
    andi  t1, t0, 0x3F
    li    t2, 5
    beq   t1, t2, s_irq_timer
    li    t2, 1
    beq   t1, t2, s_irq_soft
    j     s_trap_unexpected

s_irq_timer:
    li    t1, KD_STIMER_CAUSE
    sd    t0, 0(t1)
    li    t1, KD_STIMER_SEEN
    li    t2, 1
    sd    t2, 0(t1)
    li    a7, SBI_EXT_TIME
    li    a6, 0
    li    a0, -1
    ecall
    j     s_trap_ret

s_irq_soft:
    li    t1, 2
    csrc  sip, t1
    li    t1, KD_HART1_IPI
    li    t2, 1
    sd    t2, 0(t1)
    j     s_trap_ret

s_trap_unexpected:
    li    t2, CLUSTER_CSR_BASE
    li    t3, 0xBAD5000000000000
    or    t3, t3, t0
    sd    t3, 0x60(t2)
    csrr  t3, sepc
    sd    t3, 0x68(t2)
s_trap_dead:
    wfi
    j     s_trap_dead

s_trap_ret:
    ld    ra,   0(sp)
    ld    t0,   8(sp)
    ld    t1,  16(sp)
    ld    t2,  24(sp)
    ld    t3,  32(sp)
    ld    a0,  40(sp)
    ld    a1,  48(sp)
    ld    a6,  56(sp)
    ld    a7,  64(sp)
    addi  sp, sp, 128
    sret

# ============================================================================
# Helper Subroutines
# ============================================================================

# l2_evict_line(a0 = target_pa in 0x800A_0000..0x800B_FFFF)
# Rotates all 4 MoXOR-L2 tag ways in the exact same bank+set using 8 distinct
# PBMT_NC scratch loads at 0x8010_0000 | (pa & 0x1FC0) | (k << 13), k=0..7.
l2_evict_line:
    li    t0, 0x1FC0
    and   t1, a0, t0
    li    t0, L2_EVICT_SCRATCH_PA
    or    t1, t1, t0
    li    t2, 0
    li    t3, 8
    li    t5, 0x2000
l2_evict_loop:
    ld    t4, 0(t1)
    add   t1, t1, t5
    addi  t2, t2, 1
    blt   t2, t3, l2_evict_loop
    fence rw, rw
    ret

# virtio_submit_chain(a0=head_idx, a1=req_type(0=RD,1=WR), a2=sector,
#                     a3=data_pa, a4=data_len, a5=slot_idx)
# Uses s7 = VIRTIO_BASE. Builds a live 3-descriptor VirtIO-blk v1.2 chain in
# guest RAM (PBMT_NC -> L2 write-through -> AXI4), rings QueueNotify, waits
# for IRQ, evicts used/status lines from L2, and verifies used ring + status==0.
virtio_submit_chain:
    addi  sp, sp, -48
    sd    ra,  0(sp)
    sd    s1,  8(sp)
    sd    s2, 16(sp)
    sd    s3, 24(sp)
    sd    s4, 32(sp)
    sd    s5, 40(sp)

    mv    s1, a0                    # s1 = head_idx
    mv    s2, a1                    # s2 = req_type (0=READ, 1=WRITE)
    mv    s3, a4                    # s3 = data_len
    mv    s4, a5                    # s4 = slot_idx

    # 1. Populate 16B virtio_blk_req_hdr at VIRTIO_HDR_PA + 64*slot
    li    t0, VIRTIO_HDR_PA
    slli  t1, s4, 6
    add   t0, t0, t1                # t0 = hdr_pa
    sw    s2, 0(t0)                 # type (0=IN, 1=OUT)
    sw    zero, 4(t0)               # reserved
    sd    a2, 8(t0)                 # sector

    # 2. Pre-poison status byte at VIRTIO_STAT_PA + 64*slot with 0xFF
    li    s5, VIRTIO_STAT_PA
    add   s5, s5, t1                # s5 = stat_pa
    li    t2, 0xFF
    sb    t2, 0(s5)

    # 3. Build 3-descriptor chain at VIRTIO_DESC_PA + 16*head_idx
    li    t2, VIRTIO_DESC_PA
    slli  t3, s1, 4
    add   t2, t2, t3                # t2 = &desc[head_idx]

    # desc[head+0]: header (16B, device-readable, NEXT -> head+1)
    sd    t0, 0(t2)
    li    t3, 16
    sw    t3, 8(t2)
    li    t3, 1                     # VRING_DESC_F_NEXT
    sh    t3, 12(t2)
    addi  t3, s1, 1
    sh    t3, 14(t2)

    # desc[head+1]: data buffer (data_len, NEXT | [WRITE if READ], next=head+2)
    sd    a3, 16(t2)
    sw    s3, 24(t2)
    li    t3, 3                     # NEXT | WRITE (for READ)
    beqz  s2, vq_flags_ready
    li    t3, 1                     # NEXT only (device-readable for WRITE)
vq_flags_ready:
    sh    t3, 28(t2)
    addi  t3, s1, 2
    sh    t3, 30(t2)

    # desc[head+2]: 1B status byte (device-writable, last in chain)
    sd    s5, 32(t2)
    li    t3, 1
    sw    t3, 40(t2)
    li    t3, 2                     # VRING_DESC_F_WRITE
    sh    t3, 44(t2)
    sh    zero, 46(t2)

    # 4. Write avail.ring[slot] = head_idx, fence, update avail.idx = slot + 1, fence
    li    t0, VIRTIO_AVAIL_PA
    sh    zero, 0(t0)               # avail.flags = 0
    slli  t1, s4, 1                 # slot * 2
    add   t2, t0, t1
    sh    s1, 4(t2)                 # avail.ring[slot] = head_idx
    fence rw, rw
    addi  t1, s4, 1                 # new_idx = slot + 1
    sh    t1, 2(t0)                 # avail.idx = slot + 1
    fence rw, rw

    # 5. Negative-control gate: skip QueueNotify if KD_NEG_FLAGS[0] == 1
    li    t0, KD_NEG_FLAGS
    ld    t1, 0(t0)
    andi  t1, t1, 1
    bnez  t1, vq_wait_irq_begin

    # Ring QueueNotify doorbell = 0
    sw    zero, 0x050(s7)
    fence rw, rw

vq_wait_irq_begin:
    # 6. Wait for Used Buffer Notification IRQ with bounded timeout (4096 polls)
    li    t2, 4096
vq_wait_irq:
    lwu   t0, 0x060(s7)
    andi  t0, t0, 1
    bnez  t0, vq_irq_got
    addi  t2, t2, -1
    bnez  t2, vq_wait_irq
    j     kernel_fail_notify

vq_irq_got:
    sw    t0, 0x064(s7)             # InterruptACK = 1
    fence rw, rw

    # 7. Evict used ring & status line from L2 so reads fetch live DMA bytes from AXI4!
    li    a0, VIRTIO_USED_PA
    call  l2_evict_line
    mv    a0, s5
    call  l2_evict_line

    # 8. Verify used.idx == slot + 1, used.ring[slot].id == head_idx, len, status==0
    li    t0, VIRTIO_USED_PA
    lhu   t1, 2(t0)                 # used.idx
    addi  t2, s4, 1
    bne   t1, t2, kernel_fail

    slli  t1, s4, 3                 # slot * 8
    add   t2, t0, t1
    lwu   t3, 4(t2)                 # used.ring[slot].id
    bne   t3, s1, kernel_fail
    lwu   t3, 8(t2)                 # used.ring[slot].len
    li    t4, 1                     # WRITE returns 1 (status byte)
    bnez  s2, vq_chk_len
    addi  t4, s3, 1                 # READ returns data_len + 1 (data + status byte)
vq_chk_len:
    bne   t3, t4, kernel_fail

    lbu   t3, 0(s5)                 # VIRTIO_BLK_S_OK == 0
    bnez  t3, kernel_fail

    ld    ra,  0(sp)
    ld    s1,  8(sp)
    ld    s2, 16(sp)
    ld    s3, 24(sp)
    ld    s4, 32(sp)
    ld    s5, 40(sp)
    addi  sp, sp, 48
    ret

# be32_load(a0 = byte_addr) -> a0 = zero-extended big-endian uint32
be32_load:
    lbu   t0, 0(a0)
    lbu   t1, 1(a0)
    lbu   t2, 2(a0)
    lbu   t3, 3(a0)
    slli  t0, t0, 24
    slli  t1, t1, 16
    slli  t2, t2, 8
    or    a0, t0, t1
    or    a0, a0, t2
    or    a0, a0, t3
    ret

# sbi_puts(a0 = NUL-terminated string ptr) via SBI_EXT_DBCN FID 2
sbi_puts:
    addi  sp, sp, -16
    sd    ra, 0(sp)
    sd    s1, 8(sp)
    mv    s1, a0
sbi_puts_loop:
    lbu   a0, 0(s1)
    beqz  a0, sbi_puts_done
    li    a7, SBI_EXT_DBCN
    li    a6, 2
    ecall
    addi  s1, s1, 1
    j     sbi_puts_loop
sbi_puts_done:
    ld    ra, 0(sp)
    ld    s1, 8(sp)
    addi  sp, sp, 16
    ret

# uart_puts(a0 = NUL-terminated string ptr) directly to UART16550A @ 0x1000_0000
uart_puts:
    li    t0, UART_BASE
uart_puts_loop:
    lbu   t1, 0(a0)
    beqz  t1, uart_puts_done
uart_puts_wait:
    lwu   t2, 0x14(t0)
    andi  t2, t2, 0x20
    beqz  t2, uart_puts_wait
    sw    t1, 0x00(t0)
    fence rw, rw
    addi  a0, a0, 1
    j     uart_puts_loop
uart_puts_done:
    ret

# crc32_ieee(a0 = buf_ptr, a1 = len_bytes) -> a0 = IEEE 802.3 CRC32 (nibble LUT)
crc32_ieee:
    li    t0, 0xFFFFFFFF
    la    t4, crc32_nibble_lut
crc32_byte_loop:
    beqz  a1, crc32_done
    lbu   t1, 0(a0)
    xor   t2, t0, t1
    andi  t2, t2, 0xF
    slli  t2, t2, 2
    add   t3, t4, t2
    lwu   t3, 0(t3)
    srli  t0, t0, 4
    xor   t0, t0, t3
    srli  t1, t1, 4
    xor   t2, t0, t1
    andi  t2, t2, 0xF
    slli  t2, t2, 2
    add   t3, t4, t2
    lwu   t3, 0(t3)
    srli  t0, t0, 4
    xor   t0, t0, t3
    addi  a0, a0, 1
    addi  a1, a1, -1
    j     crc32_byte_loop
crc32_done:
    li    t1, 0xFFFFFFFF
    xor   a0, t0, t1
    ret

# ============================================================================
# Read-Only Data: IEEE 802.3 CRC32 Nibble Table & Boot Log Strings
# ============================================================================
.p2align 2
crc32_nibble_lut:
    .word 0x00000000, 0x1DB71064, 0x3B6E20C8, 0x26D930AC
    .word 0x76DC4190, 0x6B6B51F4, 0x4DB26158, 0x5005713C
    .word 0xEDB88320, 0xF00F9344, 0xD6D6A3E8, 0xCB61B38C
    .word 0x9B64C2B0, 0x86D3D2D4, 0xA00AE278, 0xBDBDF21C

str_prop_pg16k:
    .asciz "mosaic,pg16k"

str_sbi_banner:
    .asciz "[SBI] MosaicRV OpenSBI-compat v2.0 (PG16K=1, Sv48, Sstc)\n"

str_os_progress:
    .asciz "[OS ] DTB OK (magic=0xd00dfeed, cpus=2, pg16k=1)\n[OS ] MMU Sv48-16KB active (L0_idx=1500, 14b offset)\n[OS ] SMP 2/2 harts online (HSM+IPI+MoXOR-L2 OK)\n[OS ] STIMER IRQ OK (scause=0x8000000000000005)\n"

str_virtio_ok:
    .asciz "[OS ] VIRTIO-BLK v2 dynamic DMA (RD s0 + WR s1/s2 + RD s1+s2 CRC32 OK)\n"

str_boot_complete:
    .asciz "[OS ] U-MODE SYSCALL OK (scause=8)\n[OS ] BOOT COMPLETE\n"

# ============================================================================
# U-Mode User Program (PA 0x8003_0000, mapped ONLY at VA 0x4177_0000!)
# ============================================================================
.section .text.user
.globl _user_start
_user_start:
    li    t0, USER_PAGE_VA
    li    t1, 0x0800
    add   t2, t0, t1
    ld    a1, 0(t2)

    li    t1, 0x1800
    add   t2, t0, t1
    ld    t3, 0(t2)
    xor   a1, a1, t3

    li    t1, 0x2800
    add   t2, t0, t1
    ld    t3, 0(t2)
    xor   a1, a1, t3

    li    t1, 0x3800
    add   t2, t0, t1
    ld    t3, 0(t2)
    xor   a1, a1, t3

    addi  sp, sp, -16
    sd    a1, 0(sp)
    ld    a1, 0(sp)

    li    a0, USER_EXIT_TOKEN
    li    a7, SYS_EXIT_NUM
    ecall

user_spin:
    j     user_spin
