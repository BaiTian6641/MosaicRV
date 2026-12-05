# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# sim/os_bringup/sbi_stub.S -- OpenSBI v2.0-Compatible M-Mode Firmware
#
# Linked at 0x8000_0000 (16 KiB page).
# Responsibilities:
#   1. Per-hart M-mode initialization:
#        - Install mtvec = sbi_trap_vector and per-hart mscratch trap frame.
#        - Configure PMP entry 0 (NAPOT full 56-bit PA R/W/X).
#        - Configure medeleg (U-mode ecall=8 + page faults=12,13,15; S-mode
#          ecall=9 stays in M-mode for SBI) and mideleg (SSIP|STIP|SEIP=0x222).
#        - Configure menvcfg (STCE=1 [Sstc], PBMTE=1, CBIE=3, CBCFE=1, CBZE=1),
#          mcounteren=0x7, scounteren=0x7, and disarm stimecmp = -1.
#        - Select 4 KiB vs 16 KiB Sv48 page granule via CSR mcfg_mmu (0x7C2)
#          based on boot config word at 0x8000_4000 (0x4B04 -> 4 KiB, else 16 KiB).
#        - Transition to S-mode via mret (Hart 0 -> entry with a1=DTB;
#          Secondary harts -> HSM mailbox start_addr with a1=opaque).
#   2. Full OpenSBI v2.0 Trap & ECALL Dispatcher (ALL 7 Extensions):
#        - SBI_EXT_BASE   (0x00000010): spec_version(2.0), impl_id, impl_ver,
#                                       probe_extension, mvendorid/marchid/mimpid
#        - SBI_EXT_TIME   (0x54494D45): set_timer via hardware Sstc stimecmp (0x14D)
#        - SBI_EXT_IPI    (0x00735049): send_ipi via shared reason word + ACLINT msip
#        - SBI_EXT_RFENCE (0x52464E43): remote_fence_i, remote_sfence_vma,
#                                       remote_sfence_vma_asid (real MSIP + sfence.vma + ACK!)
#        - SBI_EXT_HSM    (0x0048534D): hart_start, hart_stop, hart_get_status
#        - SBI_EXT_SRST   (0x53525354): system_reset (clean shutdown record + MAILBOX2 + halt)
#        - SBI_EXT_DBCN   (0x4442434E): console_write & console_write_byte via UART16550A
# ============================================================================

.equ ACLINT_MSIP_BASE,     0x02000000
.equ ACLINT_MTIMECMP_BASE, 0x02004000
.equ UART_BASE,            0x10000000
.equ CLUSTER_CSR_BASE,     0x10020000

.equ SBI_BOOT_CFG_PG16K,   0x80004000
.equ SBI_BOOT_CFG_ENTRY,   0x80004008
.equ SBI_CFG_4K_MAGIC,     0x00004B04

.equ SBI_FRAME_BASE,       0x80004400
.equ SBI_HSM_MBX_BASE,     0x80005000
.equ SBI_IPI_REASON_BASE,  0x80005200
.equ SBI_RFENCE_MBX_BASE,  0x80005300
.equ SBI_SRST_REC_ADDR,    0x80005400

.equ KERNEL_ENTRY_ADDR,    0x80020000

.equ SBI_EXT_BASE,         0x00000010
.equ SBI_EXT_TIME,         0x54494D45
.equ SBI_EXT_IPI,          0x00735049
.equ SBI_EXT_RFENCE,       0x52464E43
.equ SBI_EXT_HSM,          0x0048534D
.equ SBI_EXT_SRST,         0x53525354
.equ SBI_EXT_DBCN,         0x4442434E

.equ SBI_SPEC_VERSION,     0x02000000
.equ SBI_IMPL_ID,          0x4D535256
.equ SBI_IMPL_VERSION,     0x00020024
.equ SBI_ERR_NOT_SUPP,     -2

.equ CSR_STIMECMP,         0x14D
.equ CSR_MCFG_MMU,         0x7C2

.section .text.sbi
.globl _sbi_start
_sbi_start:
    # Preserve incoming a0 (mhartid) and a1 (DTB PA)
    csrr  a0, mhartid

    # Set per-hart M-mode trap save frame in mscratch: SBI_FRAME_BASE + 256*hart
    li    t0, SBI_FRAME_BASE
    slli  t1, a0, 8
    add   t0, t0, t1
    csrw  mscratch, t0

    # Install M-mode trap handler (direct mode)
    la    t0, sbi_trap_vector
    csrw  mtvec, t0

    # Configure PMP entry 0: NAPOT covering full 56-bit PA space with R/W/X
    li    t0, 0x003FFFFFFFFFFFFF
    csrw  pmpaddr0, t0
    li    t0, 0x1F
    csrw  pmpcfg0, t0

    # Delegate U-mode ecall (8), inst/load/store page faults (12/13/15),
    # inst misalign (0), and breakpoint (3) to S-mode; keep S-mode ecall (9) in M-mode
    li    t0, 0x0000B109
    csrw  medeleg, t0

    # Delegate S-mode interrupts (SSIP=1, STIP=5, SEIP=9) to S-mode
    li    t0, 0x00000222
    csrw  mideleg, t0

    # Configure menvcfg: STCE(63)=1 [Sstc], PBMTE(62)=1, CBZE(7)=1, CBCFE(6)=1, CBIE(5:4)=11
    li    t0, 0xC0000000000000F0
    csrw  menvcfg, t0

    # Allow S/U-mode access to cycle, time (rdtime), instret
    li    t0, 0x00000007
    csrw  mcounteren, t0
    csrw  scounteren, t0

    # Disarm hardware Sstc stimecmp = -1 and ACLINT mtimecmp[hart] = -1
    li    t2, -1
    csrw  CSR_STIMECMP, t2
    li    t0, ACLINT_MTIMECMP_BASE
    slli  t1, a0, 3
    add   t0, t0, t1
    sd    t2, 0(t0)

    # Select 4 KiB (mcfg_mmu=0) vs 16 KiB PG16K (mcfg_mmu=1) granule from boot config
    li    t0, SBI_BOOT_CFG_PG16K
    ld    t1, 0(t0)
    li    t2, SBI_CFG_4K_MAGIC
    li    t0, 1                     # default: PG16K = 1 (16 KiB Sv48)
    bne   t1, t2, sbi_set_granule
    li    t0, 0                     # 0x4B04: PG16K = 0 (standard 4 KiB Sv48)
sbi_set_granule:
    csrw  CSR_MCFG_MMU, t0
    csrr  t1, CSR_MCFG_MMU
    bne   t0, t1, sbi_fatal_pg16k

    # Enable M-mode software interrupt (MSIE, bit 3) so ACLINT MSIP traps into SBI
    li    t0, 8
    csrw  mie, t0

    # Dispatch Hart 0 vs Secondary Harts (HSM wakeup)
    bnez  a0, sbi_secondary_mret

    # Hart 0: record STARTED state (1) in HSM mailbox[0]+16 atomically
    li    t0, SBI_HSM_MBX_BASE
    addi  t0, t0, 16
    li    t1, 1
    amoswap.d.aqrl zero, t1, (t0)

    # Load S-mode kernel entry from SBI_BOOT_CFG_ENTRY (or default KERNEL_ENTRY_ADDR)
    li    t0, SBI_BOOT_CFG_ENTRY
    ld    t1, 0(t0)
    bnez  t1, sbi_hart0_mret
    li    t1, KERNEL_ENTRY_ADDR
sbi_hart0_mret:
    csrw  mepc, t1
    li    t0, 0x00000800            # mstatus.MPP = S (01), MPIE = 0, MIE = 0
    csrw  mstatus, t0
    mret

sbi_secondary_mret:
    # Clear any pending boot/HSM reason bits for this hart before entering S-mode
    li    t0, SBI_IPI_REASON_BASE
    slli  t1, a0, 3
    add   t0, t0, t1
    amoswap.d.aqrl zero, zero, (t0)
    # Secondary hart: read HSM mailbox[hartid]: +0=start_addr, +8=opaque
    li    t0, SBI_HSM_MBX_BASE
    slli  t1, a0, 5                 # 32 bytes per hart
    add   t0, t0, t1
    ld    t2, 0(t0)                 # start_addr
    ld    a1, 8(t0)                 # opaque (passed to S-mode in a1)
    csrw  mepc, t2
    li    t0, 0x00000800            # mstatus.MPP = S (01), MPIE = 0
    csrw  mstatus, t0
    mret

sbi_fatal_pg16k:
    li    t0, CLUSTER_CSR_BASE
    li    t1, 0xDEAD0000000007C2
    sd    t1, 0x60(t0)
    wfi
    j     sbi_fatal_pg16k

# ============================================================================
# M-Mode SBI Trap & Interrupt Vector (aligned to 4 bytes)
# ============================================================================
.p2align 2
sbi_trap_vector:
    csrrw sp, mscratch, sp
    sd    t0,  0(sp)
    sd    t1,  8(sp)
    sd    t2, 16(sp)
    sd    t3, 24(sp)
    sd    t4, 32(sp)
    sd    t5, 40(sp)
    sd    t6, 48(sp)
    sd    a0, 56(sp)
    sd    a1, 64(sp)
    sd    a2, 72(sp)
    sd    a3, 80(sp)
    sd    a4, 88(sp)
    sd    a5, 96(sp)
    sd    a6, 104(sp)
    sd    a7, 112(sp)

    csrr  t0, mcause
    bltz  t0, sbi_handle_irq

    # Synchronous exception: check for S-mode ecall (cause == 9)
    li    t1, 9
    bne   t0, t1, sbi_unexpected_trap

    # Advance mepc past ecall instruction (+4)
    csrr  t0, mepc
    addi  t0, t0, 4
    csrw  mepc, t0

    # Dispatch SBI Extension ID in a7
    li    t0, SBI_EXT_BASE
    beq   a7, t0, sbi_ecall_base
    li    t0, SBI_EXT_TIME
    beq   a7, t0, sbi_ecall_time
    li    t0, SBI_EXT_IPI
    beq   a7, t0, sbi_ecall_ipi
    li    t0, SBI_EXT_RFENCE
    beq   a7, t0, sbi_ecall_rfence
    li    t0, SBI_EXT_HSM
    beq   a7, t0, sbi_ecall_hsm
    li    t0, SBI_EXT_SRST
    beq   a7, t0, sbi_ecall_srst
    li    t0, SBI_EXT_DBCN
    beq   a7, t0, sbi_ecall_dbcn

sbi_ret_not_supp:
    li    t0, SBI_ERR_NOT_SUPP
    sd    t0, 56(sp)                # return a0 = SBI_ERR_NOT_SUPPORTED
    sd    zero, 64(sp)              # return a1 = 0
    j     sbi_trap_exit

# --- SBI_EXT_BASE (0x10) ---
sbi_ecall_base:
    beqz  a6, sbi_base_spec_ver     # FID 0: get_spec_version
    li    t0, 1
    beq   a6, t0, sbi_base_impl_id  # FID 1: get_impl_id
    li    t0, 2
    beq   a6, t0, sbi_base_impl_ver # FID 2: get_impl_version
    li    t0, 3
    beq   a6, t0, sbi_base_probe    # FID 3: probe_extension
    li    t0, 4
    beq   a6, t0, sbi_base_mvendor  # FID 4: get_mvendorid
    li    t0, 5
    beq   a6, t0, sbi_base_marchid  # FID 5: get_marchid
    li    t0, 6
    beq   a6, t0, sbi_base_mimpid   # FID 6: get_mimpid
    j     sbi_ret_not_supp

sbi_base_spec_ver:
    sd    zero, 56(sp)
    li    t0, SBI_SPEC_VERSION
    sd    t0, 64(sp)
    j     sbi_trap_exit

sbi_base_impl_id:
    sd    zero, 56(sp)
    li    t0, SBI_IMPL_ID
    sd    t0, 64(sp)
    j     sbi_trap_exit

sbi_base_impl_ver:
    sd    zero, 56(sp)
    li    t0, SBI_IMPL_VERSION
    sd    t0, 64(sp)
    j     sbi_trap_exit

sbi_base_mvendor:
    sd    zero, 56(sp)
    csrr  t0, mvendorid
    sd    t0, 64(sp)
    j     sbi_trap_exit

sbi_base_marchid:
    sd    zero, 56(sp)
    csrr  t0, marchid
    sd    t0, 64(sp)
    j     sbi_trap_exit

sbi_base_mimpid:
    sd    zero, 56(sp)
    csrr  t0, mimpid
    sd    t0, 64(sp)
    j     sbi_trap_exit

sbi_base_probe:
    sd    zero, 56(sp)
    li    t1, 1
    li    t0, SBI_EXT_BASE
    beq   a0, t0, sbi_probe_yes
    li    t0, SBI_EXT_TIME
    beq   a0, t0, sbi_probe_yes
    li    t0, SBI_EXT_IPI
    beq   a0, t0, sbi_probe_yes
    li    t0, SBI_EXT_RFENCE
    beq   a0, t0, sbi_probe_yes
    li    t0, SBI_EXT_HSM
    beq   a0, t0, sbi_probe_yes
    li    t0, SBI_EXT_SRST
    beq   a0, t0, sbi_probe_yes
    li    t0, SBI_EXT_DBCN
    beq   a0, t0, sbi_probe_yes
    li    t1, 0
sbi_probe_yes:
    sd    t1, 64(sp)
    j     sbi_trap_exit

# --- SBI_EXT_TIME (0x54494D45): FID 0 = set_timer(a0 = stime_value) ---
# Hardware Sstc (menvcfg.STCE=1) drives STIP directly from CSR stimecmp (0x14D)!
sbi_ecall_time:
    bnez  a6, sbi_ret_not_supp
    csrw  CSR_STIMECMP, a0
    sd    zero, 56(sp)
    sd    zero, 64(sp)
    j     sbi_trap_exit

# --- SBI_EXT_IPI (0x735049): FID 0 = send_ipi(a0 = hart_mask, a1 = mask_base) ---
sbi_ecall_ipi:
    bnez  a6, sbi_ret_not_supp
    bgez  a1, sbi_ipi_begin
    li    a0, 3                     # mask_base == -1: broadcast to harts 0..1
    li    a1, 0
sbi_ipi_begin:
    li    t0, ACLINT_MSIP_BASE
    li    t1, 0                     # bit index
    li    t4, 1
    li    a4, SBI_IPI_REASON_BASE
sbi_ipi_loop:
    beqz  a0, sbi_ipi_done
    andi  t2, a0, 1
    beqz  t2, sbi_ipi_next
    add   t3, a1, t1                # target hartid = base + bit
    # Record S-mode IPI reason bit 0 atomically in L2 before raising ACLINT MSIP
    slli  t6, t3, 3
    add   t6, a4, t6
    amoor.d.aqrl zero, t4, (t6)
    slli  t5, t3, 2                 # byte offset = hartid * 4
    add   t5, t0, t5
    sw    t4, 0(t5)                 # ACLINT msip[target] = 1
sbi_ipi_next:
    srli  a0, a0, 1
    addi  t1, t1, 1
    j     sbi_ipi_loop
sbi_ipi_done:
    sd    zero, 56(sp)
    sd    zero, 64(sp)
    j     sbi_trap_exit

# --- SBI_EXT_RFENCE (0x52464E43): FID 0=FENCE.I, 1=SFENCE.VMA, 2=SFENCE.VMA_ASID ---
sbi_ecall_rfence:
    li    t0, 2
    bltu  t0, a6, sbi_ret_not_supp  # only FID 0, 1, 2 supported
    bgez  a1, sbi_rfence_begin
    li    a0, 3                     # mask_base == -1: broadcast to harts 0..1
    li    a1, 0
sbi_rfence_begin:
    # Populate RFENCE request mailbox & atomically clear ack_mask in L2
    li    t6, SBI_RFENCE_MBX_BASE
    sd    a6, 0(t6)                 # type (0/1/2)
    sd    a2, 8(t6)                 # start_addr
    sd    a3, 16(t6)                # size
    cbo.flush 0(t6)
    addi  a5, t6, 24                # a5 = &rfence.ack_mask
    amoswap.d.aqrl zero, zero, (a5)

    csrr  a2, mhartid               # a2 = self hartid
    li    a3, 0                     # a3 = expected_ack_mask
    li    t1, 0                     # bit index
    li    t0, ACLINT_MSIP_BASE
    li    a4, SBI_IPI_REASON_BASE
sbi_rfence_loop:
    beqz  a0, sbi_rfence_wait
    andi  t2, a0, 1
    beqz  t2, sbi_rfence_next
    add   t3, a1, t1                # target hartid
    beq   t3, a2, sbi_rfence_self

    # Skip remote harts that are not STARTED in HSM mailbox
    li    t4, SBI_HSM_MBX_BASE
    slli  t5, t3, 5
    add   t4, t4, t5
    addi  t4, t4, 16
    amoor.d.aqrl t5, zero, (t4)
    beqz  t5, sbi_rfence_next

    # Add (1 << target) to expected_ack_mask
    li    t4, 1
    sll   t4, t4, t3
    or    a3, a3, t4

    # Atomically set reason bit 1 (RFENCE) in SBI_IPI_REASON_BASE[target]
    slli  t5, t3, 3
    add   t5, a4, t5
    li    t4, 2
    amoor.d.aqrl zero, t4, (t5)

    # Ring ACLINT msip[target] = 1
    slli  t5, t3, 2
    add   t5, t0, t5
    li    t4, 1
    sw    t4, 0(t5)
    j     sbi_rfence_next

sbi_rfence_self:
    sfence.vma zero, zero
    fence.i

sbi_rfence_next:
    srli  a0, a0, 1
    addi  t1, t1, 1
    j     sbi_rfence_loop

sbi_rfence_wait:
    beqz  a3, sbi_rfence_done
sbi_rfence_poll:
    ld    t2, 0(a5)                 # coherent L1D/L2 read of ack_mask (invalidated by remote AMO!)
    fence r, rw
    and   t3, t2, a3
    bne   t3, a3, sbi_rfence_poll

sbi_rfence_done:
    sd    zero, 56(sp)
    sd    zero, 64(sp)
    j     sbi_trap_exit

# --- SBI_EXT_HSM (0x48534D): FID 0=hart_start, 1=hart_stop, 2=hart_get_status ---
sbi_ecall_hsm:
    beqz  a6, sbi_hsm_start
    li    t0, 1
    beq   a6, t0, sbi_hsm_stop
    li    t0, 2
    beq   a6, t0, sbi_hsm_status
    j     sbi_ret_not_supp

sbi_hsm_start:
    # Write HSM mailbox[a0]: +0=start_addr(a1), +8=opaque(a2), +16=1(STARTED)
    li    t0, SBI_HSM_MBX_BASE
    slli  t1, a0, 5
    add   t0, t0, t1
    sd    a1, 0(t0)
    sd    a2, 8(t0)
    cbo.flush 0(t0)
    addi  t5, t0, 16
    li    t2, 1
    amoswap.d.aqrl zero, t2, (t5)
    # Mark HSM-wake bit 2 in reason word
    li    t6, SBI_IPI_REASON_BASE
    slli  t1, a0, 3
    add   t6, t6, t1
    li    t4, 4
    amoor.d.aqrl zero, t4, (t6)
    fence rw, rw
    # Wake target hart from BootROM/HSM-stop WFI via ACLINT msip[a0] = 1
    li    t3, ACLINT_MSIP_BASE
    slli  t4, a0, 2
    add   t3, t3, t4
    sw    t2, 0(t3)
    sd    zero, 56(sp)
    sd    zero, 64(sp)
    j     sbi_trap_exit

sbi_hsm_stop:
    # Current hart transitions cleanly to STOPPED (0) and parks in M-mode WFI
    csrr  a0, mhartid
    li    t0, SBI_HSM_MBX_BASE
    slli  t1, a0, 5
    add   t0, t0, t1
    addi  t0, t0, 16
    amoswap.d.aqrl zero, zero, (t0) # state = 0 (STOPPED)
    fence rw, rw

    # Disable MMU and disarm timers for stopped hart
    csrw  satp, zero
    sfence.vma zero, zero
    li    t2, -1
    csrw  CSR_STIMECMP, t2

    # Restore mscratch = M-mode trap frame pointer (currently in sp)
    csrw  mscratch, sp

    # Park in WFI with mie.MSIE=1, mstatus.MIE=0 until a new hart_start MSIP arrives
    li    t0, 8
    csrw  mie, t0
    csrw  mstatus, zero
    li    t1, ACLINT_MSIP_BASE
    slli  t2, a0, 2
    add   t1, t1, t2
sbi_hsm_stop_wfi:
    wfi
    lwu   t3, 0(t1)
    beqz  t3, sbi_hsm_stop_wfi

    # Woken by a subsequent hart_start: clear MSIP & reason, jump to secondary mret
    sw    zero, 0(t1)
    lwu   t3, 0(t1)
    li    t4, SBI_IPI_REASON_BASE
    slli  t5, a0, 3
    add   t4, t4, t5
    amoswap.d.aqrl zero, zero, (t4)
    j     sbi_secondary_mret

sbi_hsm_status:
    li    t0, SBI_HSM_MBX_BASE
    slli  t1, a0, 5
    add   t0, t0, t1
    addi  t0, t0, 16
    amoor.d.aqrl t2, zero, (t0)     # live L2 read: 1=STARTED, 0=STOPPED
    li    t3, 1
    sub   t3, t3, t2                # SBI spec: 0=STARTED, 1=STOPPED
    sd    zero, 56(sp)
    sd    t3, 64(sp)
    j     sbi_trap_exit

# --- SBI_EXT_SRST (0x53525354): FID 0 = system_reset(a0 = type, a1 = reason) ---
sbi_ecall_srst:
    bnez  a6, sbi_ret_not_supp
    li    t0, 0x5352535400000000
    li    t1, 0xFFFF
    and   t2, a0, t1
    slli  t2, t2, 16
    and   t3, a1, t1
    or    t0, t0, t2
    or    t0, t0, t3

    # Record clean SRST signature in DRAM (flushed via CBO -> L2 write-through -> AXI4)
    li    t4, SBI_SRST_REC_ADDR
    sd    t0, 0(t4)
    cbo.flush 0(t4)
    fence rw, rw

    # Also publish in Cluster CSR MAILBOX2 (+0x70)
    li    t5, CLUSTER_CSR_BASE
    sd    t0, 0x70(t5)
    fence rw, rw

    # Disable interrupts and park cleanly
    csrw  mie, zero
    csrw  mstatus, zero
sbi_srst_halt:
    wfi
    j     sbi_srst_halt

# --- SBI_EXT_DBCN (0x4442434E): FID 2 = write_byte(a0), FID 0 = write(len, addr_lo, addr_hi) ---
sbi_ecall_dbcn:
    li    t0, 2
    beq   a6, t0, sbi_dbcn_putc
    beqz  a6, sbi_dbcn_write
    j     sbi_ret_not_supp

sbi_dbcn_putc:
    li    t0, UART_BASE
sbi_dbcn_wait_tx:
    lwu   t1, 0x14(t0)              # LSR
    andi  t1, t1, 0x20              # THRE (bit 5)
    beqz  t1, sbi_dbcn_wait_tx
    andi  t2, a0, 0xFF
    sw    t2, 0x00(t0)              # THR
    sd    zero, 56(sp)
    sd    zero, 64(sp)
    j     sbi_trap_exit

sbi_dbcn_write:
    # a0 = num_bytes, a1 = phys_addr_lo
    li    t0, UART_BASE
    mv    t3, a0                    # remaining count
    mv    t4, a1                    # current phys ptr
sbi_dbcn_wr_loop:
    beqz  t3, sbi_dbcn_wr_done
sbi_dbcn_wr_wait:
    lwu   t1, 0x14(t0)
    andi  t1, t1, 0x20
    beqz  t1, sbi_dbcn_wr_wait
    lbu   t2, 0(t4)
    sw    t2, 0x00(t0)
    addi  t4, t4, 1
    addi  t3, t3, -1
    j     sbi_dbcn_wr_loop
sbi_dbcn_wr_done:
    sd    zero, 56(sp)
    sd    a0, 64(sp)                # bytes written
    j     sbi_trap_exit

# --- M-Mode Interrupt Forwarding (MTIP -> STIP, MSIP -> RFENCE &/or SSIP) ---
sbi_handle_irq:
    andi  t1, t0, 0x3F
    li    t2, 7                     # MTIP
    beq   t1, t2, sbi_irq_mtip
    li    t2, 3                     # MSIP
    beq   t1, t2, sbi_irq_msip
    j     sbi_unexpected_trap

sbi_irq_mtip:
    csrr  t1, mhartid
    slli  t1, t1, 3
    li    t2, ACLINT_MTIMECMP_BASE
    add   t2, t2, t1
    li    t3, -1
    sd    t3, 0(t2)
    ld    t3, 0(t2)
    li    t3, 0x80
    csrc  mie, t3
    j     sbi_trap_exit

sbi_irq_msip:
    # Clear ACLINT msip[hart] = 0 with readback fence
    csrr  t1, mhartid
    slli  t2, t1, 2
    li    t3, ACLINT_MSIP_BASE
    add   t3, t3, t2
    sw    zero, 0(t3)
    lwu   t4, 0(t3)

    # Atomically read and clear per-hart IPI reason word in L2
    li    t3, SBI_IPI_REASON_BASE
    slli  t2, t1, 3
    add   t3, t3, t2
    amoswap.d.aqrl t4, zero, (t3)

    # Bit 1 = RFENCE shootdown: execute real sfence.vma + fence.i and ACK in L2!
    andi  t5, t4, 2
    beqz  t5, sbi_msip_check_ssip
    sfence.vma zero, zero
    fence.i
    fence rw, rw
    li    t5, 1
    sll   t5, t5, t1                # (1 << mhartid)
    li    t6, SBI_RFENCE_MBX_BASE
    addi  t6, t6, 24
    amoor.d.aqrl zero, t5, (t6)

sbi_msip_check_ssip:
    # Bit 0 = S-mode IPI (or reason==0 for legacy direct MSIP): inject mip.SSIP!
    beqz  t4, sbi_msip_inject_ssip
    andi  t5, t4, 1
    beqz  t5, sbi_trap_exit
sbi_msip_inject_ssip:
    li    t3, 0x02
    csrs  mip, t3                   # set mip.SSIP (bit 1) -> S-mode software IRQ!
    j     sbi_trap_exit

sbi_unexpected_trap:
    li    t2, CLUSTER_CSR_BASE
    li    t3, 0xDEAD000000000000
    or    t3, t3, t0
    sd    t3, 0x60(t2)              # MAILBOX0 = 0xDEAD... | mcause
    csrr  t4, mepc
    sd    t4, 0x68(t2)              # MAILBOX1 = mepc
sbi_dead_loop:
    wfi
    j     sbi_dead_loop

sbi_trap_exit:
    ld    t0,  0(sp)
    ld    t1,  8(sp)
    ld    t2, 16(sp)
    ld    t3, 24(sp)
    ld    t4, 32(sp)
    ld    t5, 40(sp)
    ld    t6, 48(sp)
    ld    a0, 56(sp)
    ld    a1, 64(sp)
    ld    a2, 72(sp)
    ld    a3, 80(sp)
    ld    a4, 88(sp)
    ld    a5, 96(sp)
    ld    a6, 104(sp)
    ld    a7, 112(sp)
    csrrw sp, mscratch, sp
    mret
