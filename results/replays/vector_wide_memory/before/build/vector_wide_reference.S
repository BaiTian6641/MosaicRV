.option norvc
.section .text,"ax",@progbits
.globl _start
_start:
  li t0, 0x200
  csrs mstatus, t0
  li a0, 0x80002000
  li a1, 0x80002020
  li a2, 0x80002100
  li t1, -128
  vsetivli zero, 8, e16, m1, tu, mu
  vle16.v v4, (a1)

  vle32.v v8, (a0)
  vwaddu.wv v24, v8, v4
  vse32.v v24, (a2)
  addi a2, a2, 32
  vle32.v v8, (a0)
  vwadd.wv v24, v8, v4
  vse32.v v24, (a2)
  addi a2, a2, 32
  vle32.v v8, (a0)
  vwsubu.wv v24, v8, v4
  vse32.v v24, (a2)
  addi a2, a2, 32
  vle32.v v8, (a0)
  vwsub.wv v24, v8, v4
  vse32.v v24, (a2)
  addi a2, a2, 32

  vle32.v v8, (a0)
  vwaddu.wx v24, v8, t1
  vse32.v v24, (a2)
  addi a2, a2, 32
  vle32.v v8, (a0)
  vwadd.wx v24, v8, t1
  vse32.v v24, (a2)
  addi a2, a2, 32
  vle32.v v8, (a0)
  vwsubu.wx v24, v8, t1
  vse32.v v24, (a2)
  addi a2, a2, 32
  vle32.v v8, (a0)
  vwsub.wx v8, v8, t1
  vse32.v v8, (a2)
  addi a2, a2, 32

  # Legal high-part overlap of the narrow source with the wide destination.
  vle32.v v16, (a0)
  vle16.v v9, (a1)
  vwadd.wv v8, v16, v9
  vse32.v v8, (a2)

  li t0, 0x80001000
  li t1, 1
  sd t1, 0(t0)
1: j 1b

.section .data,"aw",@progbits
.balign 16
wide:
  .word 0x12345678, 0xffff0100, 0x80000000, 0xffffffff
  .word 0x00010000, 0x76543210, 0x0000ffff, 0x7fffffff
narrow:
  .half 0x0001, 0x8000, 0xffff, 0x7fff, 0x0100, 0x0080, 0x0000, 0x8001
  .space 208
results:
  .space 288
