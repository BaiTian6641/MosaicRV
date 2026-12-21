/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for PIC freestanding W4 Chimera-Omni v3.1 ThunkLibs binary.
 * Zero writable .data/.bss/.got sections -- pure RO/RX image! */
OUTPUT_ARCH(riscv)
ENTRY(_thunk_header)

SECTIONS
{
    . = 0x00000000;

    .thunk.hdr : {
        KEEP(*(.thunk.hdr))
    }

    . = 0x00000040;
    .thunk.jtab : {
        KEEP(*(.thunk.jtab))
    }

    . = 0x00000060;
    .thunk.dispatch : {
        KEEP(*(.thunk.dispatch))
    }

    .text : ALIGN(8) {
        *(.text.thunk.ops)
        *(.text .text.*)
    }

    .rodata : ALIGN(8) {
        *(.rodata .rodata.* .srodata .srodata.*)
    }

    /DISCARD/ : {
        *(.comment)
        *(.eh_frame*)
        *(.note*)
        *(.riscv.attributes)
    }
}
