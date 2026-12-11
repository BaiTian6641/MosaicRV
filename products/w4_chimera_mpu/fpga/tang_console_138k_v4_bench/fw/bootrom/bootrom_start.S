/* SPDX-License-Identifier: Apache-2.0 */
/* Tang Console 138K v4 Stage-0 On-Chip BootROM Startup (`0x8000_0000`) */

.section .text.init
.global _stage0_start
.extern stage0_main

_stage0_start:
    csrw mie, zero
    li   t0, 0x1800
    csrw mstatus, t0
    la   sp, __s0_stack_top

    la   t0, __s0_bss_start
    la   t1, __s0_bss_end
1:
    bgeu t0, t1, 2f
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    1b
2:
    call stage0_main
3:
    wfi
    j    3b
