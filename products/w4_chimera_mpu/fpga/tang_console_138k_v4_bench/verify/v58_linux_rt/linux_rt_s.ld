/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for Canonical High-Half Sv39 S-Mode Linux-RT (`PREEMPT_RT`) Kernel
 * Linked at `VA = 0xFFFF_FFFF_8000_0000` (mapped via a real 2 MiB Sv39 megapage to
 * `PA = 0x4000_0000` in 4 MiB Main RAM). */
OUTPUT_ARCH(riscv)
ENTRY(_s_entry)

MEMORY
{
    KERN_HI (rwx) : ORIGIN = 0xFFFFFFFF80000000, LENGTH = 256K
}

SECTIONS
{
    . = ORIGIN(KERN_HI);

    .text.entry : { KEEP(*(.text.entry)) } > KERN_HI
    .text       : { *(.text .text.*) }     > KERN_HI
    .rodata     : ALIGN(8) {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
        . = ALIGN(8);
    } > KERN_HI

    .data : ALIGN(8) {
        *(.data .data.*)
        *(.sdata .sdata.*)
        . = ALIGN(8);
    } > KERN_HI

    .bss (NOLOAD) : {
        . = ALIGN(8);
        __kern_bss_start = .;
        *(.bss .bss.*)
        *(.sbss .sbss.*)
        *(COMMON)
        . = ALIGN(16);
        __kern_bss_end = .;
    } > KERN_HI

    . = ALIGN(4096);
    __kern_stack_bottom = .;
    . += 16384;
    __kern_stack_top = .;
}
