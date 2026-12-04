# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# sim/os_bringup/bootrom.S -- MosaicRV Multi-Core Cluster BootROM
#
# Placed in the 4 KiB BootROM window (0x0000_0000 for w4_cluster_top default
# RESET_PC=0, or relocatable to 0x0000_1000 via build_os_image.py).
#
# Boot Protocol:
#   - All harts execute from reset PC in M-mode.
#   - Hart 0 sets a0 = mhartid (0), a1 = DTB physical address (0x8018_0000),
#     and jumps directly to the M-mode OpenSBI-compatible firmware at
#     0x8000_0000.
#   - Secondary harts (mhartid > 0) enable mie.MSIE with mstatus.MIE = 0 and
#     park in WFI polling ACLINT msip[mhartid] (0x0200_0000 + 4 * mhartid).
#     When woken by Hart 0 via SBI_EXT_HSM (which writes ACLINT msip[h] = 1),
#     the secondary hart clears msip[h], loads a1 = DTB physical address, and
#     jumps to M-mode firmware (0x8000_0000) to enter its HSM start vector.
# ============================================================================

.equ ACLINT_MSIP_BASE, 0x02000000
.equ DTB_PHYS_ADDR,    0x80180000
.equ SBI_ENTRY_ADDR,   0x80000000

.section .text.bootrom
.globl _bootrom_start
_bootrom_start:
    csrr  a0, mhartid
    bnez  a0, bootrom_secondary_park

    # Hart 0: pass DTB physical address in a1 and hand off to M-mode SBI stub
    li    a1, DTB_PHYS_ADDR
    li    t0, SBI_ENTRY_ADDR
    jr    t0

bootrom_secondary_park:
    # Secondary harts: park in WFI until ACLINT MSIP[hartid] is asserted
    li    t0, 8                     # mie.MSIE (bit 3)
    csrw  mie, t0
    csrw  mstatus, zero             # MIE = 0 so WFI resumes sequentially
    li    t1, ACLINT_MSIP_BASE
    slli  t2, a0, 2                 # offset = hartid * 4
    add   t1, t1, t2                # t1 = &ACLINT.msip[hartid]

bootrom_wfi_loop:
    wfi
    lwu   t3, 0(t1)
    beqz  t3, bootrom_wfi_loop

    # Acknowledge wakeup MSIP, flush MMIO with readback, and enter SBI stub
    sw    zero, 0(t1)
    lwu   t3, 0(t1)
    csrw  mie, zero
    li    a1, DTB_PHYS_ADDR
    li    t0, SBI_ENTRY_ADDR
    jr    t0
