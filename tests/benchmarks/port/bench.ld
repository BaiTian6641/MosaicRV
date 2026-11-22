/* SPDX-License-Identifier: Apache-2.0
 * Bare-metal linker script for MosaicRV benchmarks (Spike + Verilator).
 *
 * Memory map (config/memory/p0.json & p3.json):
 *   0x80000000..0x80000400  .text.init   reset entry, trap handler, exit
 *   0x80000400..0x80000420  .signature   4 x 8B frozen signature area
 *   0x80001000..0x80001010  tohost/fromhost (unmapped NOLOAD window)
 *   0x800010C0..0x800010F0  trap & timing telemetry slots
 *   0x800010F0..0x800010F8  8B RAM console byte length
 *   0x80001100..0x80005000  RAM console character ring/buffer (16128 B)
 *   0x80005000..0x80200000  .text, .rodata, .data, .bss, .stack (within 2 MiB)
 */

OUTPUT_FORMAT("elf64-littleriscv")
OUTPUT_ARCH(riscv)
ENTRY(_start)

__ram_base       = 0x80000000;
__ram_end        = 0x80200000;
__signature_base = 0x80000400;
__tohost_base    = 0x80001000;
__fromhost_base  = 0x80001008;
__progtext_base  = 0x80005000;

/* Plain absolute symbols for Spike HTIF and MosaicRV test protocol. */
tohost   = 0x80001000;
fromhost = 0x80001008;

PHDRS
{
    boot_code   PT_LOAD FLAGS(5);
    signature   PT_LOAD FLAGS(6);
    work_code   PT_LOAD FLAGS(5);
    work_rodata PT_LOAD FLAGS(4);
    work_data   PT_LOAD FLAGS(6);
}

SECTIONS
{
    . = __ram_base;

    .text.init : ALIGN(8)
    {
        KEEP(*(.text.init))
        KEEP(*(.text.boot))
    } :boot_code
    __init_end = .;

    . = __signature_base;
    .signature __signature_base (NOLOAD) : ALIGN(8)
    {
        __signature_start = .;
        begin_signature = .;
        KEEP(*(.signature))
        . = . + 32;
        __signature_end = .;
        end_signature = .;
    } :signature

    . = __progtext_base;
    .text : ALIGN(8)
    {
        *(.text .text.*)
    } :work_code

    . = ALIGN(16);
    .rodata : ALIGN(16)
    {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    } :work_rodata

    . = ALIGN(16);
    .data : ALIGN(16)
    {
        *(.data .data.*)
        *(.sdata .sdata.*)
        *(.got .got.plt)
    } :work_data

    . = ALIGN(8);
    __global_pointer$ = . + 0x800;

    .bss (NOLOAD) : ALIGN(8)
    {
        __bss_start = .;
        *(.sbss .sbss.*)
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(8);
        __bss_end = .;
    } :work_data

    .stack (NOLOAD) : ALIGN(16)
    {
        __stack_bottom = .;
        . = . + 0x8000;
        . = ALIGN(16);
        __stack_top = .;
    } :work_data

    __image_end = .;

    /DISCARD/ :
    {
        *(.comment)
        *(.note .note.*)
        *(.eh_frame .eh_frame_hdr)
        *(.riscv.attributes.unlinked)
    }
}

ASSERT(__init_end <= __signature_base,
       ".text.init overflows into frozen .signature region at 0x80000400")
ASSERT(__signature_end <= __tohost_base,
       ".signature overflows into tohost/fromhost window at 0x80001000")
ASSERT(__image_end <= __ram_end,
       "benchmark image overflows 2 MiB RAM ending at 0x80200000")
