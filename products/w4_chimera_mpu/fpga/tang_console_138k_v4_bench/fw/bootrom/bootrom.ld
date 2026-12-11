/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for 16 KiB Stage-0 On-Chip BootROM (`0x8000_0000..0x8000_3FFF`).
 * Stage-0 code+rodata+bss occupy strictly the lower 4 KiB (`0x8000_0000..0x8000_0FFF`),
 * leaving `0x8000_1000..0x8000_3EFF` (11.75 KiB) for XIP firmware `.data`/`.bss`/stack
 * and `0x8000_3F00..0x8000_3FFF` (256 B) for the Stage-0 -> XIP handoff struct. */
OUTPUT_ARCH(riscv)
ENTRY(_stage0_start)

MEMORY
{
    BOOTROM (rwx) : ORIGIN = 0x80000000, LENGTH = 4K
}

SECTIONS
{
    . = ORIGIN(BOOTROM);

    .text.init : {
        KEEP(*(.text.init))
    } > BOOTROM

    .text : {
        *(.text .text.*)
    } > BOOTROM

    .rodata : {
        . = ALIGN(8);
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    } > BOOTROM

    .data : {
        . = ALIGN(8);
        *(.data .data.*)
        *(.sdata .sdata.*)
    } > BOOTROM

    .bss (NOLOAD) : {
        . = ALIGN(8);
        __s0_bss_start = .;
        *(.bss .bss.*)
        *(.sbss .sbss.*)
        *(COMMON)
        . = ALIGN(8);
        __s0_bss_end = .;
    } > BOOTROM

    /* Temporary Stage-0 boot stack at top of 16 KiB BRAM (below 0x8000_3F00 handoff) */
    __s0_stack_top = 0x80003EF0;
}
