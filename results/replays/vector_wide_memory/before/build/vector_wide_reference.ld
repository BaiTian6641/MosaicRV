OUTPUT_ARCH(riscv)
ENTRY(_start)
PHDRS {
  text PT_LOAD FLAGS(5);
  data PT_LOAD FLAGS(6);
}
SECTIONS {
  . = 0x80000000;
  .text : { *(.text*) } :text
  . = 0x80002000;
  .data : { *(.data*) } :data
  /DISCARD/ : { *(.riscv.attributes) *(.comment) }
}
