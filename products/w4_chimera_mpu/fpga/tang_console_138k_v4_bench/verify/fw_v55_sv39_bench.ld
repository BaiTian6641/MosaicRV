/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for W1.5 v5.5 Full 4096-UOC CoreMark 1.0 & Dhrystone 2.2
 * Re-Signoff in BOTH Bare (satp.MODE=0) and Sv39 (satp.MODE=8).
 *
 * Memory Map (4 MiB DDR3 + 64 KiB L2 + 16 KiB L1D + 2 KiB L0 + XIP Flash):
 *   * 0x2000_0000 .. 0x2007_FFFF : External SPI Flash XIP (.text, .rodata)
 *   * 0x4001_0000 .. 0x4001_FFFF : DDR_WASM_ARENA (64 KiB, Thumb-2 & Wasm arena)
 *   * 0x4006_0000 .. 0x4006_7FFF : DDR_MOD_CODE_BASE (32 KiB, Wasm function bodies)
 *   * 0x4008_0000 .. 0x400B_FFFF : DDR_MOD_CF_BASE (256 KiB, Wasm CF side table)
 *   * 0x4010_0000 .. 0x401B_FFFF : .data, .bss, .ddr_native (768 KiB)
 *   * 0x401C_0000 .. 0x401C_EFFF : S-mode stack (60 KiB, top = 0x401CF000)
 *   * 0x401D_0000 .. 0x401D_EFFF : M-mode stack (60 KiB, top = 0x401DF000)
 *   * 0x401E_0000 .. 0x401E_FFFF : Sv39 Page Tables (64 KiB pool)
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
    XIP  (rx)  : ORIGIN = 0x20000000, LENGTH = 512K
    DDR  (rwx) : ORIGIN = 0x40100000, LENGTH = 768K
}

SECTIONS
{
    .text : {
        *(.text.init)
        *(.text .text.*)
        . = ALIGN(8);
    } > XIP

    .rodata : {
        *(.rodata .rodata.* .srodata .srodata.*)
        . = ALIGN(8);
    } > XIP

    __data_lma = LOADADDR(.data);
    .data : {
        __data_start = .;
        *(.data .data.* .sdata .sdata.*)
        . = ALIGN(8);
        __data_end = .;
    } > DDR AT > XIP

    .ddr_native (NOLOAD) : {
        . = ALIGN(16);
        __ddr_native_start = .;
        *(.ddr_native .ddr_native.*)
        . = ALIGN(16);
        __ddr_native_end = .;
    } > DDR

    .bss (NOLOAD) : {
        . = ALIGN(8);
        __bss_start = .;
        *(.bss .bss.* .sbss .sbss.* COMMON)
        . = ALIGN(8);
        __bss_end = .;
    } > DDR

    __smode_stack_top = 0x401CF000;
    __stack_top       = 0x401DF000;
}
