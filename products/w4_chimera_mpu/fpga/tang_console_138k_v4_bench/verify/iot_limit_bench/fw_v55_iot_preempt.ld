/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for W1.5 v5.5 Experiment 2: Mixed-Criticality Preemption Proof
 * (Background Unmodified MicroPython 48 KiB GC Heap + Foreground Chimera-Nano HW
 *  inside CLINT mtime Timer ISR on Frozen 3c8a630a).
 *
 * ZERO-OVERLAP MEMORY MAP (16 MiB DDR3: 0x4000_0000 .. 0x40FF_FFFF):
 *   0x2000_0000 .. 0x207F_FFFF : SPI Flash XIP (.text, .rodata)
 *   0x4003_FF00 .. 0x4003_FFFF : Chimera I08 Pre-Arena Guard Canary (256 B)
 *   0x4004_0000 .. 0x4004_FFFF : Chimera I08 64 KiB Linear Memory Sandbox
 *   0x4005_0000 .. 0x4005_00FF : Chimera I08 Post-Arena Guard Canary (256 B)
 *   0x4006_0000 .. 0x4006_7FFF : Chimera Guest Bytecode Region (32 KiB)
 *   0x4008_0000 .. 0x400B_FFFF : Chimera Control-Flow Side Table (256 KiB)
 *   0x4010_0000 .. 0x4037_FFFF : MicroPython + Harness .data / .bss / 48 KiB GC Heap (2.5 MiB)
 *   0x4038_0000 .. 0x403F_F000 : M-mode Stack (508 KiB, shared cleanly by BG + nested IRQ frame)
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
    XIP  (rx)  : ORIGIN = 0x20000000, LENGTH = 8M
    DDR  (rwx) : ORIGIN = 0x40100000, LENGTH = 2560K
}

SECTIONS
{
    .text : {
        __text_start = .;
        *(.text.init)
        *(.text .text.*)
        . = ALIGN(8);
        __text_end = .;
    } > XIP

    .rodata : {
        __rodata_start = .;
        *(.rodata .rodata.* .srodata .srodata.*)
        . = ALIGN(8);
        __rodata_end = .;
    } > XIP

    __data_lma = LOADADDR(.data);
    .data : {
        __data_start = .;
        *(.data .data.* .sdata .sdata.*)
        . = ALIGN(8);
        __data_end = .;
    } > DDR AT > XIP

    .bss (NOLOAD) : {
        . = ALIGN(8);
        __bss_start = .;
        *(.bss .bss.* .sbss .sbss.* COMMON)
        . = ALIGN(8);
        __bss_end = .;
    } > DDR

    __stack_top = 0x403FF000;
}
