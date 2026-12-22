OUTPUT_ARCH(riscv)
ENTRY(_start)

SECTIONS
{
    . = 0x80000000;
    .text.tramp : { *(.text.tramp) }

    . = 0x80040000;
    .opensbi : {
        _opensbi_start = .;
        *(.opensbi_bin)
        _opensbi_end = .;
    }

    . = 0x80100000;
    .dtb : {
        _dtb_start = .;
        *(.dtb_bin)
        _dtb_end = .;
    }

    . = 0x80200000;
    .text.smode : { *(.text.smode) *(.rodata*) }
}
