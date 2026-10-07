.option norvc
.text
.globl _start
_start:
  li x1, 1
  li x2, -1
  li x4, 5
  slli x5, x1, 63
  li x7, 63
  la x20, begin_signature
  rol x8, x1, x0
  sd x8, 0(x20)
  rol x8, x1, x1
  sd x8, 8(x20)
  rol x8, x1, x2
  sd x8, 16(x20)
  rol x8, x1, x4
  sd x8, 24(x20)
  rol x8, x1, x5
  sd x8, 32(x20)
  rolw x8, x1, x7
  sd x8, 40(x20)
  rorw x8, x1, x7
  sd x8, 48(x20)
  roriw x8, x1, 1
  sd x8, 56(x20)
  clz x8, x0
  sd x8, 64(x20)
  ctz x8, x0
  sd x8, 72(x20)
  cpop x8, x2
  sd x8, 80(x20)
  sext.b x8, x2
  sd x8, 88(x20)
  sext.h x8, x2
  sd x8, 96(x20)
  orc.b x8, x1
  sd x8, 104(x20)
  clzw x8, x5
  sd x8, 112(x20)
  ctzw x8, x5
  sd x8, 120(x20)
  cpopw x8, x2
  sd x8, 128(x20)
  zext.h x8, x2
  sd x8, 136(x20)
  sh1add.uw x8, x2, x1
  sd x8, 144(x20)
  sh2add.uw x8, x2, x1
  sd x8, 152(x20)
  sh3add.uw x8, x2, x1
  sd x8, 160(x20)
  la x30, tohost
  sd x1, 0(x30)
1:jal x0, 1b
.data
.balign 8
.globl begin_signature
begin_signature:
  .zero 168
.globl end_signature
end_signature:
