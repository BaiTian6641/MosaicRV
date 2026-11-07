.option norvc
.equ .Lpc_80002000,0x80002000
.section .text.boot,"ax",@progbits
.globl _start
_start:
  j .Lpc_80002000
.section .progtext,"ax",@progbits
  nop
