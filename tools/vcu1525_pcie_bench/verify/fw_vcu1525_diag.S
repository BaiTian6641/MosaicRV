/* SPDX-License-Identifier: Apache-2.0 */
/* Minimal RV64IMAC bare-metal startup for VCU1525 W1.5 v5.6 Diagnostic Firmware */
.section .text.init
.global _start
_start:
    la   sp, __stack_top
    /* Clear BSS */
    la   t0, __bss_start
    la   t1, __bss_end
1:
    bgeu t0, t1, 2f
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    1b
2:
    call diag_main
3:
    wfi
    j    3b
