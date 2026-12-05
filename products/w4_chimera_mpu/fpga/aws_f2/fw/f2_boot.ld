/* SPDX-License-Identifier: Apache-2.0 */
/* Linker script for MosaicRV AWS EC2 F2 CL bare-metal RV64 boot self-test */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY {
  HBM_DDR (rwx) : ORIGIN = 0x80000000, LENGTH = 0x00100000
}

SECTIONS {
  . = ORIGIN(HBM_DDR);
  .text : {
    *(.text.start)
    *(.text*)
  } > HBM_DDR

  .rodata : ALIGN(8) {
    *(.rodata*)
  } > HBM_DDR

  .data : ALIGN(8) {
    *(.data*)
  } > HBM_DDR

  .bss : ALIGN(8) {
    *(.bss*)
    *(COMMON)
  } > HBM_DDR
}
