/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for Lake Wingra W1.5 v5.8 VCU1525 C2 DDR4 Bare-Metal ELFs
 * Loaded via JTAG-AXI at C2 DDR4 offset 0x0000_0000 -> CPU PA 0x4000_0000.
 * Stage-0 BootROM (`0x8000_0000`) jumps directly to `0x4000_0000`. */

OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY {
    DDR4 (rwx) : ORIGIN = 0x40000000, LENGTH = 2M
}

SECTIONS {
    .text : ALIGN(16) {
        KEEP(*(.text.init))
        *(.ramtext*)
        *(.text*)
    } > DDR4

    .rodata : ALIGN(16) {
        *(.rodata*)
        *(.srodata*)
    } > DDR4

    .data : ALIGN(16) {
        __data_start = .;
        *(.data*)
        *(.sdata*)
        . = ALIGN(16);
        __data_end = .;
    } > DDR4

    .bss (NOLOAD) : ALIGN(16) {
        __bss_start = .;
        *(.bss*)
        *(.sbss*)
        *(COMMON)
        . = ALIGN(16);
        __bss_end = .;
    } > DDR4

    . = ALIGN(4096);
    __heap_start = .;
    __stack_top  = ORIGIN(DDR4) + LENGTH(DDR4) - 0x1000;

    /DISCARD/ : {
        *(.comment*)
        *(.eh_frame*)
        *(.riscv.attributes*)
    }
}
