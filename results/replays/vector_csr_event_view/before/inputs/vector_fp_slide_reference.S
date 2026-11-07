.option norvc
.section .text,"ax",@progbits
.globl _start
_start:
  li t0, 0x2200
  csrs mstatus, t0
  la a0, source
  la a1, seed
  la a2, results
  la a3, scalar
  la a4, mask
  fld f0, 0(a3)
  vsetivli zero, 8, e32, m2, tu, mu
  vle32.v v8, (a0)
  vle32.v v16, (a1)
  vfslide1up.vf v16, v8, f0
  vse32.v v16, (a2)
  addi a2, a2, 32
  vle32.v v16, (a1)
  vfslide1down.vf v16, v8, f0
  vse32.v v16, (a2)
  addi a2, a2, 32
  vle32.v v16, (a1)
  li t0, 1
  csrw vstart, t0
  vfslide1up.vf v16, v8, f0
  vse32.v v16, (a2)
  addi a2, a2, 32
  vle32.v v16, (a1)
  vle8.v v0, (a4)
  vfslide1down.vf v16, v8, f0, v0.t
  vse32.v v16, (a2)
  addi a2, a2, 32
  vfslide1down.vf v8, v8, f0
  vse32.v v8, (a2)
  addi a2, a2, 32
  vle32.v v8, (a0)
  vle32.v v16, (a1)
  fld f0, 8(a3)
  vfslide1up.vf v16, v8, f0
  vse32.v v16, (a2)
  addi a2, a2, 32
  vle32.v v16, (a1)
  vsetivli zero, 7, e32, m2, ta, mu
  li t0, 7
  csrw vstart, t0
  vfslide1up.vf v16, v8, f0
  vsetivli zero, 8, e32, m2, tu, mu
  vse32.v v16, (a2)
  addi a2, a2, 32
  vle32.v v16, (a1)
  vsetivli zero, 0, e32, m2, ta, mu
  vfslide1down.vf v16, v8, f0
  vsetivli zero, 8, e32, m2, tu, mu
  vse32.v v16, (a2)
  addi a2, a2, 32

  fld f0, 16(a3)
  vsetivli zero, 4, e64, m2, tu, mu
  vle64.v v8, (a0)
  vle64.v v16, (a1)
  vfslide1up.vf v16, v8, f0
  vse64.v v16, (a2)
  addi a2, a2, 32
  vfslide1down.vf v8, v8, f0
  vse64.v v8, (a2)
  addi a2, a2, 32
  csrr t0, fflags
  sd t0, 0(a2)
  fsd f0, 8(a2)
  li t0, 0x80001000
  li t1, 1
  sd t1, 0(t0)
1: j 1b

.section .data,"aw",@progbits
.balign 16
source:
  .word 0x7fa12345, 0x80000000, 0x00000001, 0xff800000
  .word 0x00000000, 0x7fc98765, 0x40490fdb, 0xbf800000
seed:
  .rept 8
  .word 0xdeadbeef
  .endr
scalar:
  .dword 0xffffffff7faabcde, 0x0000000000000000, 0x7ff423456789abcd
mask:
  .dword 0x00000000000000a5
  .space 160
results:
  .space 336
