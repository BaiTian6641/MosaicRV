OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY {
  RAM (rwx) : ORIGIN = 0x80000000, LENGTH = 0x00100000
}

SECTIONS {
  . = 0x80000000;
  .text.init : { *(.text.init) } > RAM

  . = 0x80001000;
  .tohost ALIGN(64) : {
    PROVIDE(__tohost_base = .);
    PROVIDE(tohost = .);
    QUAD(0);
    PROVIDE(fromhost = .);
    QUAD(0);
    . = ALIGN(64);
  } > RAM

  . = 0x80002000;
  .text ALIGN(16) : { *(.text .text.*) } > RAM
  .rodata ALIGN(16) : { *(.rodata .rodata.* .srodata .srodata.*) } > RAM
  .data ALIGN(16) : { *(.data .data.* .sdata .sdata.*) } > RAM
  .bss ALIGN(16) : {
    __bss_start = .;
    *(.bss .bss.* .sbss .sbss.* COMMON)
    __bss_end = .;
  } > RAM

  . = ALIGN(16);
  _stack_top = 0x800F0000;
}
