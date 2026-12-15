/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for W1.5 v5.5 End-to-End MCU SoC Directed + Cache Sweep Suite:
 *   - FLASH_XIP (`0x2000_0000`, External SPI Flash CS0#): .text + .rodata + Thumb-2/Wasm payloads
 *   - BRAM_RAM  (`0x8000_0400`, Stage-0 16 KiB BRAM):     .data + .bss + M-mode stack
 *   - Entire 64 KiB On-Chip Main SRAM (`0x4000_0000..0x4000_FFFF`) & 16 MiB QSPI PSRAM
 *     (`0x3000_0000..0x30FF_FFFF`) stay 100% free for Sv39 page tables, Thumb-2 RAM,
 *     96 KiB split Wasm linear memory, and cache working-set sweeps! */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
    FLASH_XIP (rx) : ORIGIN = 0x20000000, LENGTH = 256K
    BRAM_RAM  (rw) : ORIGIN = 0x80000400, LENGTH = 15K
}

SECTIONS
{
    . = ORIGIN(FLASH_XIP);

    .text.init : {
        KEEP(*(.text.init))
    } > FLASH_XIP

    .text : {
        *(.text .text.*)
    } > FLASH_XIP

    .rodata : {
        . = ALIGN(8);
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
        . = ALIGN(8);
    } > FLASH_XIP

    /* Page-aligned Flash payloads for direct Sv39 VA->PA XIP mapping! */
    .xip_thumb2_page ALIGN(4096) : {
        __xip_thumb2_pa = .;
        KEEP(*(.xip_thumb2_page))
        . = ALIGN(4096);
    } > FLASH_XIP

    .xip_wasm_page ALIGN(4096) : {
        __xip_wasm_pa = .;
        KEEP(*(.xip_wasm_page))
        . = ALIGN(4096);
    } > FLASH_XIP

    .xip_s_code_page ALIGN(4096) : {
        __xip_s_code_pa = .;
        KEEP(*(.xip_s_code_page))
        . = ALIGN(4096);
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
