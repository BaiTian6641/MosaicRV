/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for Tang Console 138K v4 Hardware SPI Flash XIP (`0x2050_0040`)
 * + 16 KiB Stage-0 On-Chip BRAM (`0x8000_0000..0x8000_0FFF` Stage-0 ROM,
 *   `0x8000_1000..0x8000_3EFF` Firmware .data/.bss/Boot+ISR stack,
 *   `0x8000_3F00..0x8000_3FFF` Stage-0 Handoff Struct)
 * + 1 GiB Physical DDR3 SDRAM (Native Arrays + 1.5 MiB FreeRTOS Heap + wasm3) */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
    FLASH_XIP  (rx) : ORIGIN = 0x20600040, LENGTH = 2048K
    BRAM_RAM   (rw) : ORIGIN = 0x80001000, LENGTH = 12032
    DDR_NATIVE (rw) : ORIGIN = 0x40020000, LENGTH = 120K
    DDR_HEAP   (rw) : ORIGIN = 0x40200000, LENGTH = 1536K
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
        *(.data .data.*)
        *(.sdata .sdata.*)
        . = ALIGN(8);
        __data_end = .;
    } > BRAM_RAM AT > FLASH_XIP

    __data_lma = LOADADDR(.data);

    /* Native CoreMark 1.0 & Dhrystone 2.2 working arrays placed in real DDR3 (L0 -> L2 -> DDR3!) */
    .ddr_native (NOLOAD) : {
        . = ALIGN(16);
        __ddr_native_start = .;
        *cm_*.o(.bss .bss.* .sbss .sbss.* COMMON)
        *dhry_*.o(.bss .bss.* .sbss .sbss.* COMMON)
        *(.ddr_native .ddr_native.*)
        . = ALIGN(16);
        __ddr_native_end = .;
    } > DDR_NATIVE

    .bss (NOLOAD) : {
        . = ALIGN(8);
        __bss_start = .;
        *(.bss .bss.*)
        *(.sbss .sbss.*)
        *(COMMON)
        . = ALIGN(16);
        __bss_end = .;
    } > BRAM_RAM

    .ddr_heap (NOLOAD) : {
        . = ALIGN(16);
        *(.ddr_heap .ddr_heap.*)
    } > DDR_HEAP

    /* Top of BRAM_RAM (`0x8000_3EF0`) used for 1-cycle uncached boot & FreeRTOS IRQ stack! */
    __stack_top = ORIGIN(BRAM_RAM) + LENGTH(BRAM_RAM) - 16;
    __freertos_irq_stack_top = __stack_top;
}
