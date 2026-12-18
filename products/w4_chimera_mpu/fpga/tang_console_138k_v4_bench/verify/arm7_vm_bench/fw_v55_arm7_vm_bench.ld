/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for W1.5 v5.5 ARMv7-M / Thumb-2 Software Interpreter VM Benchmark
 *
 * Memory Map (4 MiB Simulated DDR3 + 64 KiB L2 + 16 KiB L1D + 2 KiB L0 + XIP Flash):
 *   0x2000_0000 .. 0x200F_FFFF : External SPI Flash XIP (1 MiB: .text, .rodata)
 *   0x4000_0000 .. 0x402F_FFFF : DDR3 (.data, .bss, 64 KiB guest RAM arena)
 *   0x4030_0000 .. 0x4033_EFFF : S-mode stack (252 KiB, top = 0x4033F000)
 *   0x4034_0000 .. 0x4037_EFFF : M-mode stack (252 KiB, top = 0x4037F000)
 *   0x4038_0000 .. 0x403F_FFFF : Sv39 Page Table Pool (512 KiB = 128 x 4 KiB pages)
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
    XIP (rx)  : ORIGIN = 0x20000000, LENGTH = 1024K
    DDR (rwx) : ORIGIN = 0x40000000, LENGTH = 3072K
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

    __smode_stack_top = 0x4033F000;
    __stack_top       = 0x4037F000;
}
