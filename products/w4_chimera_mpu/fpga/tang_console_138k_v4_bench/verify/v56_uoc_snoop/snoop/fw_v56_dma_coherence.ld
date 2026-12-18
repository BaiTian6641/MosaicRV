/* SPDX-License-Identifier: Apache-2.0 */
/* W1.5 v5.6 External Write-DMA Coherence firmware:
 *   - FLASH_XIP (0x2000_0000): .text + .rodata (executed in place from SPI Flash CS0#)
 *   - BRAM_RAM  (0x8000_0400): .data + .bss + M-mode stack
 *   - On-chip 64 KiB Main SRAM (SLV0) stays free for page tables (0x4000_0000),
 *     mailbox / ack lines (0x4000_4000) and the 4 KiB DMA buffer (0x4000_8000). */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
    FLASH_XIP (rx) : ORIGIN = 0x20000000, LENGTH = 64K
    BRAM_RAM  (rw) : ORIGIN = 0x80000400, LENGTH = 15K
}

SECTIONS
{
    .text.init : { KEEP(*(.text.init)) } > FLASH_XIP
    .text      : { *(.text .text.*) } > FLASH_XIP
    .rodata    : {
        . = ALIGN(8);
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
        . = ALIGN(8);
    } > FLASH_XIP

    .data : ALIGN(8) {
        __data_start = .;
        *(.data .data.*)
        *(.sdata .sdata.*)
        . = ALIGN(8);
        __data_end = .;
    } > BRAM_RAM AT > FLASH_XIP
    __data_lma = LOADADDR(.data);

    .bss (NOLOAD) : {
        . = ALIGN(8);
        __bss_start = .;
        *(.bss .bss.*)
        *(.sbss .sbss.*)
        *(COMMON)
        . = ALIGN(16);
        __bss_end = .;
    } > BRAM_RAM

    __stack_top = ORIGIN(BRAM_RAM) + LENGTH(BRAM_RAM) - 16;
}
