/* SPDX-License-Identifier: Apache-2.0 */
/* RV64 Zbc + RVV 1.0 128-bit VPU Assembly Kernels for ELF 1 (`w15_v58_smoke_vpu_zbc.elf`)
 * Strictly LP64 with ZERO RV64D FP64 instructions (`FP64_INSNS == 0`)!
 * Uses exact RVV 1.0 & Zbc `.word` encodings verified against `mcu_vpu_128.sv` & `mcu_ex_stage.sv`. */

.section .text
.global e1_zbc_clmul
.global e1_zbc_clmulh
.global e1_zbc_clmulr
.global e1_vpu_probe_vs_off
.global e1_vpu_probe_vs_dirty
.global e1_vpu_probe_fp64_trap
.global e1_vpu_int8_gemv_relu
.global e1_vpu_int16_fir
.global e1_vpu_fp32_sm_dot
.global e1_vpu_vwmacc_test

/* uint64_t e1_zbc_clmul(uint64_t a0, uint64_t a1) -> (0x05<<25)|(11<<20)|(10<<15)|(1<<12)|(10<<7)|0x33 */
.align 2
e1_zbc_clmul:
    .word 0x0AB51533
    ret

/* uint64_t e1_zbc_clmulh(uint64_t a0, uint64_t a1) -> funct3=3 */
.align 2
e1_zbc_clmulh:
    .word 0x0AB53533
    ret

/* uint64_t e1_zbc_clmulr(uint64_t a0, uint64_t a1) -> funct3=2 */
.align 2
e1_zbc_clmulr:
    .word 0x0AB52533
    ret

/* void e1_vpu_probe_vs_off(void): clears mstatus.VS & FS, executes vsetivli -> MUST trap mcause=2! */
.align 2
e1_vpu_probe_vs_off:
    li   t0, 0x6600           /* (3<<13) | (3<<9) */
    csrc mstatus, t0
    /* vsetivli t1, 4, e32, m1 -> (3<<30)|(0x10<<20)|(4<<15)|(7<<12)|(6<<7)|0x57 = 0xC1027357 */
    .word 0xC1027357
    /* Restore VS=Initial, FS=Initial */
    li   t0, 0x2200           /* (1<<13) | (1<<9) */
    csrs mstatus, t0
    ret

/* uint64_t e1_vpu_probe_vs_dirty(const uint32_t *a0, uint64_t *a1_out4) */
.align 2
e1_vpu_probe_vs_dirty:
    li   t0, 0x6600
    csrc mstatus, t0
    li   t0, 0x2200           /* VS=01 (Initial), FS=01 (Initial) */
    csrs mstatus, t0
    csrr t1, sstatus
    sd   t1, 0(a1)            /* out[0]: VS=01, SD=0 */
    .word 0xC1027357          /* vsetivli t1, 4, e32, m1 */
    .word 0x5E01B0D7          /* vmv.v.i v1, 3 */
    .word 0x5E02B157          /* vmv.v.i v2, 5 */
    .word 0x021101D7          /* vadd.vv v3, v1, v2 */
    csrr t1, sstatus
    sd   t1, 8(a1)            /* out[1]: VS=11, SD=1 */
    li   t0, 0x6600
    csrc mstatus, t0
    li   t0, 0x2400           /* VS=10 (Clean), FS=01 (Initial) */
    csrs mstatus, t0
    csrr t1, sstatus
    sd   t1, 16(a1)           /* out[2]: VS=10, SD=0 */
    .word 0x02056207          /* vle32.v v4, (a0) */
    csrr t1, sstatus
    sd   t1, 24(a1)           /* out[3]: VS=11, SD=1 */
    mv   a0, t1
    ret

/* uint64_t e1_vpu_probe_fp64_trap(uint64_t a0_sentinel):
 * Sets e64, loads sentinel into v3, attempts vfadd.vv v3, v1, v2 (MUST trap mcause=2!),
 * reads v3[0] back into a0 to prove destination VRF untouched! */
.align 2
e1_vpu_probe_fp64_trap:
    /* vsetivli t1, 2, e64, m1 -> (3<<30)|(0x18<<20)|(2<<15)|(7<<12)|(6<<7)|0x57 = 0xC1817357 */
    .word 0xC1817357
    /* vmv.v.x v3, a0 -> f6=0x17, vm=1, vs2=0, rs1=10(a0), f3=4, vd=3 => 0x5E0541D7 */
    .word 0x5E0541D7
    /* vfadd.vv v3, v1, v2 -> f6=0x00, vm=1, vs2=1, vs1=2, f3=1, vd=3 => 0x021111D7 */
    .word 0x021111D7
    /* vmv.x.s a0, v3 -> f6=0x10, vm=1, vs2=3, vs1=0, f3=2, rd=10 => 0x42302557 */
    .word 0x42302557
    ret

/* void e1_vpu_int8_gemv_relu(const int8_t *a0_x, const int8_t *a1_w, int8_t *a2_y, int8_t *a3_relu) */
.align 2
e1_vpu_int8_gemv_relu:
    /* vsetivli zero, 16, e8, m1 -> (3<<30)|(0x00<<20)|(16<<15)|(7<<12)|(0<<7)|0x57 = 0xC0087057 */
    .word 0xC0087057
    /* vle8.v v1, (a0) -> (1<<25)|(10<<15)|(0<<12)|(1<<7)|0x07 = 0x02050087 */
    .word 0x02050087
    addi a0, a0, 16
    /* vle8.v v2, (a0) -> 0x02050107 */
    .word 0x02050107
    /* vmv.v.i v7, 0 -> 0x5E0033D7 */
    .word 0x5E0033D7

    mv   t2, a2               /* save y base for ReLU pass */
    li   t0, 64
1:
    /* vle8.v v3, (a1) -> (1<<25)|(11<<15)|(0<<12)|(3<<7)|0x07 = 0x02058187 */
    .word 0x02058187
    addi a1, a1, 16
    /* vle8.v v4, (a1) -> 0x02058207 */
    .word 0x02058207
    addi a1, a1, 16
    /* vmul.vv v5, v3, v1 -> f6=0x25, vm=1, vs2=3, vs1=1, f3=2, vd=5 => 0x9630A2D7 */
    .word 0x9630A2D7
    /* vmacc.vv v5, v4, v2 -> f6=0x2D, vm=1, vs2=2, vs1=4, f3=2, vd=5 => 0xB62222D7 */
    .word 0xB62222D7
    /* vredsum.vs v6, v5, v7 -> f6=0x00, vm=1, vs2=5, vs1=7, f3=2, vd=6 => 0x0253A357 */
    .word 0x0253A357
    /* vmv.x.s t1, v6 -> f6=0x10, vm=1, vs2=6, vs1=0, f3=2, rd=6 => 0x42602357 */
    .word 0x42602357
    sb   t1, 0(a2)
    addi a2, a2, 1
    addi t0, t0, -1
    bnez t0, 1b

    /* Vectorized ReLU: 4 vectors of 16x int8 */
    mv   a2, t2
    li   t0, 4
2:
    /* vle8.v v3, (a2) -> (1<<25)|(12<<15)|(0<<12)|(3<<7)|0x07 = 0x02060187 */
    .word 0x02060187
    /* vmax.vx v3, v3, zero -> f6=0x07, vm=1, vs2=3, rs1=0, f3=4, vd=3 => 0x1E3041D7 */
    .word 0x1E3041D7
    /* vse8.v v3, (a3) -> (1<<25)|(13<<15)|(0<<12)|(3<<7)|0x27 = 0x020681A7 */
    .word 0x020681A7
    addi a2, a2, 16
    addi a3, a3, 16
    addi t0, t0, -1
    bnez t0, 2b
    ret

/* void e1_vpu_int16_fir(const int16_t *a0_h, const int16_t *a1_sig, int16_t *a2_y) */
.align 2
e1_vpu_int16_fir:
    /* vsetivli zero, 8, e16, m1 -> (3<<30)|(0x08<<20)|(8<<15)|(7<<12)|(0<<7)|0x57 = 0xC0847057 */
    .word 0xC0847057
    /* vle16.v v1, (a0) -> (1<<25)|(10<<15)|(5<<12)|(1<<7)|0x07 = 0x02055087 */
    .word 0x02055087
    addi a0, a0, 16
    /* vle16.v v2, (a0) -> 0x02055107 */
    .word 0x02055107
    /* vmv.v.i v7, 0 -> 0x5E0033D7 */
    .word 0x5E0033D7

    li   t0, 64
1:
    /* vle16.v v3, (a1) -> (1<<25)|(11<<15)|(5<<12)|(3<<7)|0x07 = 0x0205D187 */
    .word 0x0205D187
    addi t4, a1, 16
    /* vle16.v v4, (t4=x29) -> (1<<25)|(29<<15)|(5<<12)|(4<<7)|0x07 = 0x020ED207 */
    .word 0x020ED207
    /* vmul.vv v5, v3, v1 -> 0x9630A2D7 */
    .word 0x9630A2D7
    /* vmacc.vv v5, v4, v2 -> 0xB62222D7 */
    .word 0xB62222D7
    /* vredsum.vs v6, v5, v7 -> 0x0253A357 */
    .word 0x0253A357
    /* vmv.x.s t1, v6 -> 0x42602357 */
    .word 0x42602357
    sh   t1, 0(a2)
    addi a1, a1, 2
    addi a2, a2, 2
    addi t0, t0, -1
    bnez t0, 1b
    ret

/* uint32_t e1_vpu_fp32_sm_dot(const float *a0_x, const float *a1_a, float *a2_p, float *a3_scr) */
.align 2
e1_vpu_fp32_sm_dot:
    /* vsetivli zero, 4, e32, m1 -> (3<<30)|(0x10<<20)|(4<<15)|(7<<12)|(0<<7)|0x57 = 0xC1027057 */
    .word 0xC1027057
    li   t1, 0x3F000000       /* 0.5f */
    fmv.w.x f1, t1
    li   t1, 0x3F800000       /* 1.0f */
    fmv.w.x f2, t1
    fmv.w.x f3, zero          /* 0.0f */

    /* Pass 1: vector max across 16 vectors of 4 FP32 */
    mv   t2, a0
    /* vle32.v v10, (a0) -> (1<<25)|(10<<15)|(6<<12)|(10<<7)|0x07 = 0x02056507 */
    .word 0x02056507
    addi a0, a0, 16
    li   t0, 15
1:
    /* vle32.v v11, (a0) -> 0x02056587 */
    .word 0x02056587
    /* vfmax.vv v10, v10, v11 -> f6=0x06, vm=1, vs2=10, vs1=11, f3=1, vd=10 => 0x1AA59557 */
    .word 0x1AA59557
    addi a0, a0, 16
    addi t0, t0, -1
    bnez t0, 1b

    /* Horizontal fold v10 into f4 = max_x */
    /* vse32.v v10, (a3=x13) -> (1<<25)|(13<<15)|(6<<12)|(10<<7)|0x27 = 0x0206E527 */
    .word 0x0206E527
    flw  f4, 0(a3)
    flw  f5, 4(a3);  fmax.s f4, f4, f5
    flw  f5, 8(a3);  fmax.s f4, f4, f5
    flw  f5, 12(a3); fmax.s f4, f4, f5

    /* Pass 2 & 3 fused */
    mv   a0, t2
    li   t1, 0x3F800000       /* 1.0f */
    /* vmv.v.i v15, 0 -> 0x5E0037D7 */
    .word 0x5E0037D7
    li   t0, 16
2:
    /* vle32.v v1, (a0) -> 0x02056087 */
    .word 0x02056087
    /* vle32.v v2, (a1) -> (1<<25)|(11<<15)|(6<<12)|(2<<7)|0x07 = 0x0205E107 */
    .word 0x0205E107
    /* vfsub.vf v3, v1, f4 -> f6=0x02, vm=1, vs2=1, fs1=4, f3=5, vd=3 => 0x0A1251D7 */
    .word 0x0A1251D7
    /* vmv.v.x v4, t1(x6) -> f6=0x17, vm=1, vs2=0, rs1=6, f3=4, vd=4 => 0x5E034257 */
    .word 0x5E034257
    /* vfmacc.vf v4, f1, v3 -> f6=0x2C, vm=1, vs2=3, fs1=1, f3=5, vd=4 => 0xB230D257 */
    .word 0xB230D257
    /* vmv.v.x v5, t1(x6) -> 0x5E0342D7 */
    .word 0x5E0342D7
    /* vfmacc.vv v5, v3, v4 -> f6=0x2C, vm=1, vs2=4, vs1=3, f3=1, vd=5 => 0xB24192D7 */
    .word 0xB24192D7
    /* vfmax.vf v5, v5, f3 -> f6=0x06, vm=1, vs2=5, fs1=3, f3=5, vd=5 => 0x1A51D2D7 */
    .word 0x1A51D2D7
    /* vse32.v v5, (a2=x12) -> (1<<25)|(12<<15)|(6<<12)|(5<<7)|0x27 = 0x020662A7 */
    .word 0x020662A7
    /* vfmacc.vv v15, v2, v5 -> f6=0x2C, vm=1, vs2=5, vs1=2, f3=1, vd=15 => 0xB25117D7 */
    .word 0xB25117D7
    addi a0, a0, 16
    addi a1, a1, 16
    addi a2, a2, 16
    addi t0, t0, -1
    bnez t0, 2b

    /* Horizontal fold v15 into scalar FP32 dot product */
    /* vse32.v v15, (a3=x13) -> (1<<25)|(13<<15)|(6<<12)|(15<<7)|0x27 = 0x0206E7A7 */
    .word 0x0206E7A7
    flw  f6, 0(a3)
    flw  f7, 4(a3);  fadd.s f6, f6, f7
    flw  f8, 8(a3)
    flw  f9, 12(a3); fadd.s f8, f8, f9
    fadd.s f6, f6, f8
    fmv.x.w a0, f6
    ret

/* void e1_vpu_vwmacc_test(a0=x8, a1=w8, a2=out16, a3=h4, a4=s4, a5=out32) */
.align 2
e1_vpu_vwmacc_test:
    /* 1) INT8->INT16: init v3 = {100..} (e16, m1), load 8x int8 (e8, mf2), vwmacc.vv v3, v1, v2 */
    .word 0xC0847057          /* vsetivli zero, 8, e16, m1 */
    li   t1, 100
    /* vmv.v.x v3, t1(x6) -> 0x5E0341D7 */
    .word 0x5E0341D7
    /* vsetivli zero, 8, e8, mf2 -> (3<<30)|(0x07<<20)|(8<<15)|(7<<12)|(0<<7)|0x57 = 0xC0747057 */
    .word 0xC0747057
    /* vle8.v v1, (a0=x10) -> 0x02050087 */
    .word 0x02050087
    /* vle8.v v2, (a1=x11) -> 0x02058107 */
    .word 0x02058107
    /* vwmacc.vv v3, v1, v2 -> f6=0x3D, vm=1, vs2=2, vs1=1, f3=2, vd=3 => 0xF620A1D7 */
    .word 0xF620A1D7
    .word 0xC0847057          /* vsetivli zero, 8, e16, m1 */
    /* vse16.v v3, (a2=x12) -> (1<<25)|(12<<15)|(5<<12)|(3<<7)|0x27 = 0x020651A7 */
    .word 0x020651A7

    /* 2) INT16->INT32: init v4 = {-50000..} (e32, m1), load 4x int16 (e16, mf2), vwmacc.vv v4, v1, v2 */
    .word 0xC1027057          /* vsetivli zero, 4, e32, m1 */
    li   t1, -50000
    /* vmv.v.x v4, t1(x6) -> 0x5E034257 */
    .word 0x5E034257
    /* vsetivli zero, 4, e16, mf2 -> (3<<30)|(0x0F<<20)|(4<<15)|(7<<12)|(0<<7)|0x57 = 0xC0F27057 */
    .word 0xC0F27057
    /* vle16.v v1, (a3=x13) -> (1<<25)|(13<<15)|(5<<12)|(1<<7)|0x07 = 0x0206D087 */
    .word 0x0206D087
    /* vle16.v v2, (a4=x14) -> (1<<25)|(14<<15)|(5<<12)|(2<<7)|0x07 = 0x02075107 */
    .word 0x02075107
    /* vwmacc.vv v4, v1, v2 -> f6=0x3D, vm=1, vs2=2, vs1=1, f3=2, vd=4 => 0xF620A257 */
    .word 0xF620A257
    .word 0xC1027057          /* vsetivli zero, 4, e32, m1 */
    /* vse32.v v4, (a5=x15) -> (1<<25)|(15<<15)|(6<<12)|(4<<7)|0x27 = 0x0207E227 */
    .word 0x0207E227
    ret
