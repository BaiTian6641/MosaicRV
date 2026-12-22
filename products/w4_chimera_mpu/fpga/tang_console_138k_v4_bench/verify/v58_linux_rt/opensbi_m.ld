/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for OpenSBI-style M-mode Firmware in Flash XIP (`0x2000_0000`, 64 KiB)
 * with stack/.data/.bss in Stage-0 BRAM (`0x8000_0400`, 15 KiB). */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
    FLASH_SBI (rx)  : ORIGIN = 0x20000000, LENGTH = 64K
    RAM_SBI   (rwx) : ORIGIN = 0x401F0000, LENGTH = 32K
    BRAM_SBI  (rw)  : ORIGIN = 0x80000400, LENGTH = 15K
}

SECTIONS
{
    . = ORIGIN(FLASH_SBI);

    .text.init : { KEEP(*(.text.init)) } > FLASH_SBI
    .text      : { *(.text .text.*) }    > FLASH_SBI
    .rodata    : ALIGN(8) {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
        . = ALIGN(8);
    } > FLASH_SBI

    .ramtext : ALIGN(8) {
        __ramtext_start = .;
        *(.ramtext .ramtext.*)
        . = ALIGN(8);
        __ramtext_end = .;
    } > RAM_SBI AT > FLASH_SBI
    __ramtext_lma = LOADADDR(.ramtext);

    .data : ALIGN(8) {
        __data_start = .;
        *(.data .data.*)
        *(.sdata .sdata.*)
        . = ALIGN(8);
        __data_end = .;
    } > BRAM_SBI AT > FLASH_SBI
    __data_lma = LOADADDR(.data);

    .bss (NOLOAD) : {
        . = ALIGN(8);
        __bss_start = .;
        *(.bss .bss.*)
        *(.sbss .sbss.*)
        *(COMMON)
        . = ALIGN(16);
        __bss_end = .;
    } > BRAM_SBI

    __sbi_stack_top = ORIGIN(RAM_SBI) + LENGTH(RAM_SBI) - 16;
}
