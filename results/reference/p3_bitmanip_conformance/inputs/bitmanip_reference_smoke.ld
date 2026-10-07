OUTPUT_ARCH(riscv)
ENTRY(_start)
PHDRS { text PT_LOAD FLAGS(5); data PT_LOAD FLAGS(6); }
SECTIONS {
  .text 0x80000000 : { *(.text .text.*) } :text
  .data 0x80002000 : { *(.data .data.*) } :data
  tohost = 0x80001000;
  ASSERT(SIZEOF(.text) < 0x1000, "smoke text overlaps protocol")
}
