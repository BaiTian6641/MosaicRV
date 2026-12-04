# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# sim/os_bringup/sbi_stub.S -- OpenSBI-Compatible M-Mode Firmware Stub
#
# Linked at 0x8000_0000 (16 KiB page).
# Responsibilities:
#   1. Per-hart M-mode initialization:
#        - Install mtvec = sbi_trap_vector and per-hart mscratch trap frame.
#        - Configure PMP entry 0 (NAPOT full 56-bit PA R/W/X).
#        - Configure medeleg (U-mode ecall=8 + page faults=12,13,15; S-mode
#          ecall=9 stays in M-mode for SBI) and mideleg (SSIP|STIP|SEIP=0x222).
#        - Configure menvcfg (PBMTE=1, CBIE=3, CBCFE=1, CBZE=1, STCE=0 so
#          M-mode ACLINT timer injects mip.STIP cleanly) and mcounteren (0x7).
#        - Enable hardware 16 KiB page granule via CSR mcfg_mmu (0x7C2 = 1).
#        - Transition to S-mode via mret (Hart 0 -> kernel_entry with a1=DTB;
#          Secondary harts -> HSM mailbox start_addr with a1=opaque).
#   2. Full SBI v2.0 Trap & ECALL Dispatcher:
#        - SBI_EXT_BASE (0x10)       : spec_version, impl_id, impl_version, probe
#        - SBI_EXT_TIME (0x54494D45) : set_timer via ACLINT mtimecmp[hart]
#        - SBI_EXT_IPI  (0x735049)   : send_ipi via ACLINT msip[target]
#        - SBI_EXT_HSM  (0x48534D)   : hart_start & hart_get_status via mailbox+MSIP
#        - SBI_EXT_DBCN (0x4442434E) : console_write_byte & console_write via UART16550A
#        - M-mode MTIP (cause 7)     : disarm ACLINT mtimecmp, inject mip.STIP
#        - M-mode MSIP (cause 3)     : clear ACLINT msip, inject mip.SSIP
# ============================================================================

.equ ACLINT_MSIP_BASE,     0x02000000
.equ ACLINT_MTIMECMP_BASE, 0x02004000
.equ UART_BASE,            0x10000000
.equ CLUSTER_CSR_BASE,     0x10020000

.equ SBI_FRAME_BASE,       0x80004400
.equ SBI_HSM_MBX_BASE,     0x80004600
.equ KERNEL_ENTRY_ADDR,    0x80020000

.equ SBI_EXT_BASE,         0x00000010
.equ SBI_EXT_TIME,         0x54494D45
.equ SBI_EXT_IPI,          0x00735049
.equ SBI_EXT_HSM,          0x0048534D
.equ SBI_EXT_DBCN,         0x4442434E

.equ SBI_SPEC_VERSION,     0x02000000
.equ SBI_IMPL_ID,          0x4D535256
.equ SBI_IMPL_VERSION,     0x00020022
.equ SBI_ERR_NOT_SUPP,     -2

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

    # Configure menvcfg: PBMTE(62)=1, CBZE(7)=1, CBCFE(6)=1, CBIE(5:4)=11, STCE(63)=0
    li    t0, 0x40000000000000F0
    csrw  menvcfg, t0

    # Allow S/U-mode access to cycle, time (rdtime), instret
    li    t0, 0x00000007
    csrw  mcounteren, t0

    # Enable hardware 16 KiB page granule (PG16K) via MosaicRV CSR mcfg_mmu (0x7C2)
    li    t0, 1
    csrw  CSR_MCFG_MMU, t0
    csrr  t1, CSR_MCFG_MMU
    bne   t0, t1, sbi_fatal_pg16k

    # Ensure ACLINT mtimecmp[hart] starts disarmed (-1)
    li    t0, ACLINT_MTIMECMP_BASE
    slli  t1, a0, 3
    add   t0, t0, t1
    li    t2, -1
    sd    t2, 0(t0)

    # Enable M-mode software interrupt (MSIE, bit 3) so ACLINT MSIP traps into SBI
    li    t0, 8
    csrw  mie, t0

    # Dispatch Hart 0 vs Secondary Harts (HSM wakeup)
    bnez  a0, sbi_secondary_mret

    # Hart 0: record STARTED state in HSM mailbox[0]
    li    t0, SBI_HSM_MBX_BASE
    li    t1, 1
    sd    t1, 16(t0)

    # Enter S-mode kernel at KERNEL_ENTRY_ADDR with a0=0, a1=DTB_PA
    li    t0, KERNEL_ENTRY_ADDR
    csrw  mepc, t0
    li    t0, 0x00000800            # mstatus.MPP = S (01), MPIE = 0, MIE = 0
    csrw  mstatus, t0
    mret

sbi_secondary_mret:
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
    li    t0, SBI_EXT_HSM
    beq   a7, t0, sbi_ecall_hsm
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

sbi_base_probe:
    sd    zero, 56(sp)
    li    t1, 1
    li    t0, SBI_EXT_BASE
    beq   a0, t0, sbi_probe_yes
    li    t0, SBI_EXT_TIME
    beq   a0, t0, sbi_probe_yes
    li    t0, SBI_EXT_IPI
    beq   a0, t0, sbi_probe_yes
    li    t0, SBI_EXT_HSM
    beq   a0, t0, sbi_probe_yes
    li    t0, SBI_EXT_DBCN
    beq   a0, t0, sbi_probe_yes
    li    t1, 0
sbi_probe_yes:
    sd    t1, 64(sp)
    j     sbi_trap_exit

# --- SBI_EXT_TIME (0x54494D45): FID 0 = set_timer(a0 = stime_value) ---
sbi_ecall_time:
    bnez  a6, sbi_ret_not_supp
    # Clear pending mip.STIP (bit 5 = 0x20)
    li    t0, 0x20
    csrc  mip, t0
    # Write ACLINT mtimecmp[mhartid] = a0
    csrr  t1, mhartid
    slli  t1, t1, 3
    li    t2, ACLINT_MTIMECMP_BASE
    add   t2, t2, t1
    sd    a0, 0(t2)
    ld    t3, 0(t2)                 # readback fence
    # If stime_value == -1, disable MTIE; else enable mie.MTIE (bit 7 = 0x80)
    li    t0, -1
    beq   a0, t0, sbi_time_disarm
    li    t0, 0x80
    csrs  mie, t0
    j     sbi_time_done
sbi_time_disarm:
    li    t0, 0x80
    csrc  mie, t0
sbi_time_done:
    sd    zero, 56(sp)
    sd    zero, 64(sp)
    j     sbi_trap_exit

# --- SBI_EXT_IPI (0x735049): FID 0 = send_ipi(a0 = hart_mask, a1 = mask_base) ---
sbi_ecall_ipi:
    bnez  a6, sbi_ret_not_supp
    li    t0, ACLINT_MSIP_BASE
    li    t1, 0                     # bit index
    li    t4, 1
sbi_ipi_loop:
    beqz  a0, sbi_ipi_done
    andi  t2, a0, 1
    beqz  t2, sbi_ipi_next
    add   t3, a1, t1                # target hartid = base + bit
    slli  t3, t3, 2                 # byte offset = hartid * 4
    add   t5, t0, t3
    sw    t4, 0(t5)                 # ACLINT msip[target] = 1
sbi_ipi_next:
    srli  a0, a0, 1
    addi  t1, t1, 1
    j     sbi_ipi_loop
sbi_ipi_done:
    sd    zero, 56(sp)
    sd    zero, 64(sp)
    j     sbi_trap_exit

# --- SBI_EXT_HSM (0x48534D): FID 0 = hart_start(hartid, start_addr, opaque) ---
sbi_ecall_hsm:
    beqz  a6, sbi_hsm_start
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
    li    t2, 1
    sd    t2, 16(t0)
    fence rw, rw
    # Wake target hart from BootROM WFI via ACLINT msip[a0] = 1
    li    t3, ACLINT_MSIP_BASE
    slli  t4, a0, 2
    add   t3, t3, t4
    sw    t2, 0(t3)
    sd    zero, 56(sp)
    sd    zero, 64(sp)
    j     sbi_trap_exit

sbi_hsm_status:
    li    t0, SBI_HSM_MBX_BASE
    slli  t1, a0, 5
    add   t0, t0, t1
    ld    t2, 16(t0)                # 1 = started internally -> SBI HSM STARTED=0, STOPPED=1
    li    t3, 1
    sub   t3, t3, t2                # convert internal(1->0 STARTED, 0->1 STOPPED)
    sd    zero, 56(sp)
    sd    t3, 64(sp)
    j     sbi_trap_exit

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

# --- M-Mode Interrupt Forwarding (MTIP -> mip.STIP, MSIP -> mip.SSIP) ---
sbi_handle_irq:
    andi  t1, t0, 0x3F
    li    t2, 7                     # MTIP
    beq   t1, t2, sbi_irq_mtip
    li    t2, 3                     # MSIP
    beq   t1, t2, sbi_irq_msip
    j     sbi_unexpected_trap

sbi_irq_mtip:
    # Disarm ACLINT mtimecmp[hart] = -1, disable mie.MTIE, inject mip.STIP
    csrr  t1, mhartid
    slli  t1, t1, 3
    li    t2, ACLINT_MTIMECMP_BASE
    add   t2, t2, t1
    li    t3, -1
    sd    t3, 0(t2)
    ld    t3, 0(t2)                 # readback fence so irq_mtip drops before mret
    li    t3, 0x80
    csrc  mie, t3                   # clear mie.MTIE
    li    t3, 0x20
    csrs  mip, t3                   # set mip.STIP (bit 5) -> S-mode timer IRQ!
    j     sbi_trap_exit

sbi_irq_msip:
    # Clear ACLINT msip[hart] = 0, readback fence, inject mip.SSIP
    csrr  t1, mhartid
    slli  t1, t1, 2
    li    t2, ACLINT_MSIP_BASE
    add   t2, t2, t1
    sw    zero, 0(t2)
    lwu   t3, 0(t2)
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
