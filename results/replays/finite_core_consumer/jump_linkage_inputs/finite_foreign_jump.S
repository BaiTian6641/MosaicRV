.option norvc
.section .text.boot,"ax",@progbits
.globl _start
_start:
  j __progtext_start
.section .progtext,"ax",@progbits
  nop
