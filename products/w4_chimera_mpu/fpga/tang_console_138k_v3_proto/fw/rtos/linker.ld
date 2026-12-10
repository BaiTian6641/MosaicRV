/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for Tang Console 138K RV64IMA + Chimera-Nano Preemptive RTOS */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
    BRAM (rwx) : ORIGIN = 0x80000000, LENGTH = 128K
}

SECTIONS
{
    . = ORIGIN(BRAM);

    .text.init : {
        KEEP(*(.text.init))
    } > BRAM

    .text : {
        *(.text .text.*)
    } > BRAM

    .rodata : {
        . = ALIGN(8);
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    } > BRAM

    .data : {
        . = ALIGN(8);
        *(.data .data.*)
        *(.sdata .sdata.*)
    } > BRAM

    .bss (NOLOAD) : {
        . = ALIGN(8);
        __bss_start = .;
        *(.bss .bss.*)
        *(.sbss .sbss.*)
        *(COMMON)
        . = ALIGN(8);
        __bss_end = .;
    } > BRAM

    /* Reserve 4 KiB top-of-BRAM for boot/IRQ stack; task stacks are static in .bss */
    __stack_top = ORIGIN(BRAM) + LENGTH(BRAM) - 16;
}
