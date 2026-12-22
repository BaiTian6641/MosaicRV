/* SPDX-License-Identifier: Apache-2.0 */
/* Boot trampoline at 0x8000_0000 -> upstream OpenSBI fw_dynamic @ 0x8004_0000
 * -> S-mode verification payload @ 0x8020_0000 calling real SBI calls!
 */
.section .text.tramp, "ax"
.globl _start
_start:
    li      a0, 0
    la      a1, _dtb_start
    la      a2, _fw_dyn_info
    la      t0, _opensbi_start
    jr      t0

.balign 64
_fw_dyn_info:
    .dword 0x4942534f          /* magic = "OSBI" */
    .dword 2                   /* version = 2 */
    .dword 0x0000000080200000  /* next_addr = S-mode payload */
    .dword 1                   /* next_mode = PRV_S */
    .dword 0                   /* options */
    .dword 0                   /* boot_hart */

.section .text.smode, "ax"
.globl _smode_entry
_smode_entry:
    /* We are now in Supervisor Mode (PRV_S), booted by real upstream OpenSBI!
     * a0 = hartid, a1 = dtb_pa.
     * Step 1: Query SBI Base Extension: sbi_get_spec_version (eid=0x10, fid=0) */
    li      a7, 0x10
    li      a6, 0
    ecall
    mv      s0, a1             /* s0 = sbi_spec_version */

    /* Step 2: Query SBI Base Extension: sbi_get_impl_id (eid=0x10, fid=1) */
    li      a7, 0x10
    li      a6, 1
    ecall
    mv      s1, a1             /* s1 = impl_id (1 = OpenSBI) */

    /* Step 3: Query SBI Base Extension: sbi_get_impl_version (eid=0x10, fid=2) */
    li      a7, 0x10
    li      a6, 2
    ecall
    mv      s2, a1             /* s2 = impl_version */

    /* Step 4: Print S-mode confirmation string via SBI DBCN (eid=0x4442434E, fid=2 write_byte)
     * with fallback to legacy console putchar (eid=1) if DBCN fails. */
    la      s3, _smode_msg
1:
    lbu     a0, 0(s3)
    beqz    a0, 2f
    li      a7, 0x4442434E     /* SBI_EXT_DBCN */
    li      a6, 2              /* SBI_EXT_DBCN_CONSOLE_WRITE_BYTE */
    ecall
    bnez    a0, 10f
    addi    s3, s3, 1
    j       1b
10:
    lbu     a0, 0(s3)
    li      a7, 1              /* SBI_EXT_0_1_CONSOLE_PUTCHAR */
    li      a6, 0
    ecall
    addi    s3, s3, 1
    j       1b
2:
    /* Store SBI spec/impl signature at 0x8000_0400 and 0x8000_0408 */
    li      t0, 0x80000400
    slli    t0, t0, 32
    srli    t0, t0, 32
    sd      s0, 0(t0)          /* sig0 = sbi_spec_version */
    slli    t1, s1, 32
    or      t1, t1, s2
    sd      t1, 8(t0)          /* sig1 = (impl_id << 32) | impl_version */
    fence   rw, rw
    mv      a0, t0
    .word   0x0025200F         /* cbo.flush (a0) */

    /* Write tohost = 1 at 0x8000_1000 & flush */
    li      t0, 0x80001000
    slli    t0, t0, 32
    srli    t0, t0, 32
    li      t1, 1
    sd      t1, 0(t0)
    fence   rw, rw
    mv      a0, t0
    .word   0x0025200F         /* cbo.flush (a0) */
    fence   rw, rw
3:
    wfi
    j       3b

.balign 8
_smode_msg:
    .asciz "W4_V31_OPENSBI_SMODE_HANDOFF_OK\n"
