/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for Lake Wingra v5.8 Suite B Full-SoC HyperPIO Co-Simulation Firmware:
 *   - FLASH_XIP (`0x2000_0000`, External SPI Flash CS0#): .text + .rodata + PIO + eBPF CP32
 *   - BRAM_RAM  (`0x8000_0400`, Stage-0 16 KiB BRAM):     .data + .bss + M-mode stack
 *   - On-Chip Main SRAM (`0x4000_0000..0x4000_FFFF`):     eBPF linear mem, LCD DMA FB, VPU buffers
 */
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

    .data : ALIGN(8) {
        __data_start = .;
        *(.ramtext .ramtext.*)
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
