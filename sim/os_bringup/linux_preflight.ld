/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for MosaicRV OpenSBI v2.0 + Linux 6.x C Preflight Micro-Kernel */
/* Aligned to 16 KiB boundaries so identical sections map cleanly in BOTH 4 KiB and 16 KiB Sv48! */

OUTPUT_ARCH("riscv")
ENTRY(_preflight_start)

SECTIONS {
    /* Kernel .text and .rodata: 0x8002_0000 .. 0x8002_7FFF (32 KiB, R|X) */
    . = 0x80020000;
    .text : {
        *(.text.entry)
        *(.text .text.*)
    }
    .rodata : ALIGN(16) {
        *(.rodata .rodata.* .srodata .srodata.*)
    }
    _kernel_text_end = .;
    ASSERT(_kernel_text_end <= 0x80028000, "Kernel .text/.rodata exceeded 32 KiB!")

    /* Kernel .data and .bss: 0x8002_8000 .. 0x8002_CFFF (stacks live at 0x8002_E000 / 0x8002_F800) */
    . = 0x80028000;
    _data_start = .;
    .data : {
        *(.data .data.* .sdata .sdata.*)
    }
    _data_end = .;
    .bss (NOLOAD) : ALIGN(16) {
        _bss_start = .;
        *(.bss .bss.* .sbss .sbss.* COMMON)
        . = ALIGN(16);
        _bss_end = .;
    }
    ASSERT(_bss_end <= 0x8002D000, "Kernel .data/.bss collided with stacks!")

    /* U-mode User Tasks A & B: VMA 0x4177_0000, LMA 0x8003_0000 (16 KiB, U|R|X) */
    .user_tasks 0x41770000 : AT(0x80030000) {
        *(.user_tasks.a)
        . = 0x400;
        *(.user_tasks.b)
    }
    ASSERT(SIZEOF(.user_tasks) <= 0x4000, "User tasks exceeded 16 KiB!")

    /DISCARD/ : {
        *(.comment)
        *(.eh_frame*)
        *(.riscv.attributes)
        *(.note.*)
    }
}
