.option norvc
.section .text,"ax",@progbits
.globl _start
_start:
  csrw mstatus, zero
  li t0, 0x80000400
  li t1, 0x1122334455667788
  sd t1, 0(t0)
  li t0, 0x80001000
  li t1, 1
  sd t1, 0(t0)
park:
  j park
