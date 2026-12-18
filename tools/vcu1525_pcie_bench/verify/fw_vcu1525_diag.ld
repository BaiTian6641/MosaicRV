/* SPDX-License-Identifier: Apache-2.0 */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
    XIP (rx)  : ORIGIN = 0x20000000, LENGTH = 256K
    RAM (rwx) : ORIGIN = 0x40020000, LENGTH = 256K
}

SECTIONS
{
    .text : {
        *(.text.init)
        *(.text .text.*)
        *(.rodata .rodata.* .srodata .srodata.*)
        . = ALIGN(8);
    } > XIP

    .bss (NOLOAD) : {
        . = ALIGN(8);
        __bss_start = .;
        *(.bss .bss.* .sbss .sbss.* COMMON)
        . = ALIGN(8);
        __bss_end = .;
    } > RAM

    __stack_top = 0x4005F000;
}
