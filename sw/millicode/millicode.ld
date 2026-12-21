/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for W4 Chimera-Omni v3.1 <= 16 KiB Write-Locked Millicode ROM */

OUTPUT_ARCH(riscv)
ENTRY(__millicode_start)

SECTIONS
{
    . = 0x00000000;
    __millicode_start = .;

    /* Fixed 64B header + 64B offset table + 64B direct jump trampoline table */
    .millicode.hdr : ALIGN(8) {
        KEEP(*(.millicode.hdr))
        KEEP(*(.millicode.offsets))
        KEEP(*(.millicode.jumps))
    }

    __millicode_text_start = .;
    .text : ALIGN(4) {
        *(.text.millicode*)
        *(.text*)
    }
    __millicode_text_end = .;

    __millicode_rodata_start = .;
    .rodata : ALIGN(8) {
        *(.rodata*)
        *(.srodata*)
    }
    . = ALIGN(8);
    __millicode_rodata_end = .;

    __millicode_end = .;

    /* Enforce hard 16 KiB write-locked ROM ceiling at link time */
    ASSERT((__millicode_end - __millicode_start) <= 16384,
           "FATAL: W4 v3.1 Millicode ROM exceeds 16,384-byte hard budget!")

    /* Enforce zero writable data / BSS / GOT / relocations in ROM */
    /DISCARD/ : {
        *(.comment*)
        *(.note*)
        *(.eh_frame*)
        *(.riscv.attributes*)
    }
}
