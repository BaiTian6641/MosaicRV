/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for W1.5 v5.5 Chimera-Nano JS/TS & Python 4-Engine Benchmark
 * in BOTH Bare (satp.MODE=0) and Sv39 (satp.MODE=8) on frozen 3c8a630a RTL. */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
    XIP  (rx)  : ORIGIN = 0x20000000, LENGTH = 512K
    DDR  (rwx) : ORIGIN = 0x40100000, LENGTH = 768K
}

SECTIONS
{
    .text : {
        *(.text.init)
        *(.text .text.*)
        . = ALIGN(8);
    } > XIP

    .rodata : {
        *(.rodata .rodata.* .srodata .srodata.*)
        . = ALIGN(8);
    } > XIP

    __data_lma = LOADADDR(.data);
    .data : {
        __data_start = .;
        *(.data .data.* .sdata .sdata.*)
        . = ALIGN(8);
        __data_end = .;
    } > DDR AT > XIP

    .bss (NOLOAD) : {
        . = ALIGN(8);
        __bss_start = .;
        *(.bss .bss.* .sbss .sbss.* COMMON)
        . = ALIGN(8);
        __bss_end = .;
    } > DDR

    __smode_stack_top = 0x401CF000;
    __stack_top       = 0x401DF000;
}
