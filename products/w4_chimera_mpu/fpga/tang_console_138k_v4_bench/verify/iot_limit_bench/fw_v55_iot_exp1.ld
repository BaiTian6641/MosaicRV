/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for W1.5 v5.5 Experiment 1 Dynamic IoT Scripting Benchmarks
 * (MicroPython 1.30.0-preview, JerryScript, QuickJS - Bare M-mode).
 *
 * XIP Flash : 0x2000_0000 .. 0x207F_FFFF (8 MiB XIP window)
 * DDR3 Sim  : 0x4000_0000 .. 0x40FF_FFFF (16 MiB DDR_SIM_WORDS=2097152)
 *   0x4001_0000 .. 0x403F_FFFF : .data, .bss (static buffers + MicroPython/Jerry heaps)
 *   0x4040_0000 .. 0x40BF_FFFF : Dynamic Heap Arena (QuickJS backing arena)
 *   0x40C0_0000 .. 0x40DF_0000 : M-mode Stack (~2 MiB)
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
    XIP  (rx)  : ORIGIN = 0x20000000, LENGTH = 8M
    DDR  (rwx) : ORIGIN = 0x40010000, LENGTH = 4032K
}

SECTIONS
{
    .text : {
        __text_start = .;
        *(.text.init)
        *(.text .text.*)
        . = ALIGN(8);
        __text_end = .;
    } > XIP

    .rodata : {
        __rodata_start = .;
        *(.rodata .rodata.* .srodata .srodata.*)
        . = ALIGN(8);
        __rodata_end = .;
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

    __stack_top = 0x40DF0000;
}
