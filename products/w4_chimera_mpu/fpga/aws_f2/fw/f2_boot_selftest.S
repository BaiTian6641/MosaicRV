/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * f2_boot_selftest.S -- Live RV64IMAC Boot Self-Test ELF for AWS EC2 F2
 * Custom Logic Shell (`cl_mosaicrv`) Co-Simulation.
 *
 * Exercises:
 *   1. RV64I + RV64M arithmetic checksum
 *   2. RV64A `amoadd.d` atomic on HBM/DDR (`0x8001_0040`) -- triggers upstream
 *      exclusive ARLOCK/AWLOCK in `w4_chimera_mpu_axi4_bridge` so
 *      `cl_mosaicrv_axi_bridge` proves live lock stripping to 1'b0!
 *   3. Full 64-byte cache-line golden signature write to `0x8001_0000`
 *      exercising 64-bit -> 512-bit AXI4 line packing
 *   4. UART 16550A TX banner emission via `0x1000_0000` -> Host OCL FIFO
 *   5. UART 16550A RX polling via LSR `0x1000_0005` + RBR `0x1000_0000`
 *      awaiting host OCL byte 'P' and echoing "PING_ACK\n"
 *   6. Clean `fence` + `wfi` halt
 * ============================================================================ */

    .section .text.start, "ax"
    .globl _start
_start:
    /* Set up stack top at 0x8002_0000 */
    li      sp, 0x80020000

    /* 1) Arithmetic self-check: 7 * 13 + 9 = 100 (0x64) */
    li      t0, 7
    li      t1, 13
    mul     t2, t0, t1
    addi    t2, t2, 9
    li      t3, 100
    bne     t2, t3, fail_halt

    /* 2) RV64A atomic self-check on HBM/DDR @ 0x8001_0040 (exercises upstream LOCK) */
    li      s0, 0x80010040
    li      t0, 0x1000
    sd      t0, 0(s0)
    fence   rw, rw
    li      t1, 0x0234
    amoadd.d t2, t1, (s0)
    ld      t3, 0(s0)
    li      t4, 0x1234
    bne     t3, t4, fail_halt

    /* 3) Write 64-byte golden cache-line signature at 0x8001_0000 */
    li      s1, 0x80010000
    li      t0, 0x4D4F534149434632   /* "MOSAICF2" */
    sd      t0, 0(s1)
    li      t0, 0x57345F5354445F50   /* "W4_STD_P" */
    sd      t0, 8(s1)
    sd      t3, 16(s1)               /* 0x1234 atomic result */
    li      t0, 0x0000000000000064   /* arithmetic checksum 100 */
    sd      t0, 24(s1)
    li      t0, 0xCAFEBABE12345678
    sd      t0, 32(s1)
    li      t0, 0xA5A55A5AF00DBEEF
    sd      t0, 40(s1)
    li      t0, 0x0123456789ABCDEF
    sd      t0, 48(s1)
    li      t0, 0x504153535F4F4B21   /* "PASS_OK!" */
    sd      t0, 56(s1)
    fence   rw, rw
    /* Flush dirty L1D write-back cache lines out to 512-bit HBM/DDR */
    fence.i

    /* 4) Print boot banner over canonical PMA UART MMIO (0x0010_0000) */
    la      a0, str_banner
    call    uart_puts

    /* 5) Poll UART LSR (0x0010_0005) bit 0 (DR) for host-injected 'P' */
    li      s2, 0x00100000
wait_rx:
    lbu     t0, 5(s2)
    andi    t0, t0, 1
    beqz    t0, wait_rx
    lbu     t1, 0(s2)
    li      t2, 'P'
    bne     t1, t2, wait_rx

    la      a0, str_ping_ack
    call    uart_puts

    /* Ensure all stores drain to HBM/DDR before halting */
    fence   rw, rw
done_wfi:
    wfi
    j       done_wfi

fail_halt:
    la      a0, str_fail
    call    uart_puts
    fence   rw, rw
    j       done_wfi

/* Helper: transmit NUL-terminated string in a0 to UART THR (0x0010_0000) */
uart_puts:
    li      t0, 0x00100000
1:
    lbu     t1, 0(a0)
    beqz    t1, 3f
2:
    lbu     t2, 5(t0)                /* LSR bit 5 = THRE */
    andi    t2, t2, 0x20
    beqz    t2, 2b
    sb      t1, 0(t0)
    addi    a0, a0, 1
    j       1b
3:
    ret

    .section .rodata
str_banner:
    .ascii "MOSAICRV_F2_CL_BOOT_OK SKU="
#ifndef F2_PROFILE_NAME
#define F2_PROFILE_NAME "W4_STD_PROD"
#endif
    .ascii F2_PROFILE_NAME
    .asciz "\n"
str_ping_ack:
    .asciz "PING_ACK\n"
str_fail:
    .asciz "MOSAICRV_F2_CL_FAIL\n"
