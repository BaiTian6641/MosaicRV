/* SPDX-License-Identifier: Apache-2.0 */
/* Minimal 16-byte Stage-0 BootROM trampoline at 0x8000_0000 -> jumps to External XIP Flash 0x2000_0000 */
.section .text.init
.global _boot_tramp
_boot_tramp:
    li   t0, 0x20000000
    jr   t0
