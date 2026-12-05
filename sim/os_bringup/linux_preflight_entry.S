/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * sim/os_bringup/linux_preflight_entry.S
 * S-Mode C Micro-Kernel Entry, Full 32-GPR Preemptive Trapframe Vector,
 * Secondary Hart HSM Entry, and U-Mode Tasks A & B (CoW + Preempt + Syscalls)
 * ============================================================================ */

.equ KERNEL_H0_STACK_TOP,  0x8002E000
.equ KERNEL_H1_STACK_TOP,  0x8002F800
.equ USER_COW_VA,          0x41774000
.equ COW_PARENT_MAGIC,     0xC0DE00000000AA01
.equ COW_CHILD_MAGIC,      0xC0DE0000A1110001
.equ SYS_WRITE_NUM,        64
.equ SYS_EXIT_NUM,         93

.section .text.entry, "ax"
.globl _preflight_start
_preflight_start:
    /* a0 = hartid (0), a1 = dtb_pa */
    li    sp, KERNEL_H0_STACK_TOP
    csrw  sscratch, zero

    /* Clear .bss */
    la    t0, _bss_start
    la    t1, _bss_end
1:
    bgeu  t0, t1, 2f
    sd    zero, 0(t0)
    addi  t0, t0, 8
    j     1b
2:
    la    t0, s_preflight_trap_entry
    csrw  stvec, t0

    /* Call C main: preflight_main(hartid, dtb_pa) */
    call  preflight_main
3:
    wfi
    j     3b

.p2align 2
.globl _preflight_secondary
_preflight_secondary:
    /* a0 = hartid (1), a1 = shared Sv48 satp from SBI_EXT_HSM opaque */
    csrw  satp, a1
    sfence.vma zero, zero

    li    sp, KERNEL_H1_STACK_TOP
    csrw  sscratch, zero
    la    t0, s_preflight_trap_entry
    csrw  stvec, t0

    call  preflight_secondary_main
4:
    wfi
    j     4b

/* ============================================================================
 * Full 32-GPR Trap Vector Supporting S-Mode IRQs, U-Mode CoW Page Faults,
 * U-Mode Syscalls, and Preemptive U-Mode <-> U-Mode Context Switching!
 *
 * struct trapframe {
 *   uint64_t regs[32];  // 0..248 (regs[2] = saved sp)
 *   uint64_t sepc;      // 256
 *   uint64_t sstatus;   // 264
 *   uint64_t scause;    // 272
 *   uint64_t stval;     // 280
 * }; // 288 bytes
 * ============================================================================ */
.p2align 2
.globl s_preflight_trap_entry
s_preflight_trap_entry:
    /* Swap sp <-> sscratch. If from U-mode, sscratch held kernel stack top. */
    csrrw sp, sscratch, sp
    bnez  sp, trap_have_kstack
    csrrw sp, sscratch, sp
trap_have_kstack:
    addi  sp, sp, -288

    sd    x1,    8(sp)
    sd    x3,   24(sp)
    sd    x4,   32(sp)
    sd    x5,   40(sp)
    sd    x6,   48(sp)
    sd    x7,   56(sp)
    sd    x8,   64(sp)
    sd    x9,   72(sp)
    sd    x10,  80(sp)
    sd    x11,  88(sp)
    sd    x12,  96(sp)
    sd    x13, 104(sp)
    sd    x14, 112(sp)
    sd    x15, 120(sp)
    sd    x16, 128(sp)
    sd    x17, 136(sp)
    sd    x18, 144(sp)
    sd    x19, 152(sp)
    sd    x20, 160(sp)
    sd    x21, 168(sp)
    sd    x22, 176(sp)
    sd    x23, 184(sp)
    sd    x24, 192(sp)
    sd    x25, 200(sp)
    sd    x26, 208(sp)
    sd    x27, 216(sp)
    sd    x28, 224(sp)
    sd    x29, 232(sp)
    sd    x30, 240(sp)
    sd    x31, 248(sp)

    csrr  t0, sstatus
    andi  t1, t0, 0x100             /* SPP bit 8: 1 = from S-mode, 0 = from U-mode */
    bnez  t1, trap_from_smode
    csrr  t2, sscratch              /* original U-mode sp */
    csrw  sscratch, zero
    sd    t2, 16(sp)
    j     trap_save_csrs
trap_from_smode:
    addi  t2, sp, 288
    sd    t2, 16(sp)

trap_save_csrs:
    csrr  t1, sepc
    sd    t1, 256(sp)
    sd    t0, 264(sp)               /* sstatus */
    csrr  t1, scause
    sd    t1, 272(sp)
    csrr  t1, stval
    sd    t1, 280(sp)

    /* Call C dispatcher: trapframe_t *preflight_trap_handler(trapframe_t *tf) */
    mv    a0, sp
    call  preflight_trap_handler

/* Entry point to launch or resume ANY trapframe_t* passed in a0! */
.globl s_preflight_trap_return
s_preflight_trap_return:
    mv    sp, a0

    ld    t0, 256(sp)               /* sepc */
    csrw  sepc, t0
    ld    t0, 264(sp)               /* sstatus */
    csrw  sstatus, t0

    andi  t1, t0, 0x100             /* Returning to S-mode or U-mode? */
    bnez  t1, ret_to_smode
    li    t2, KERNEL_H0_STACK_TOP   /* Returning to U-mode: load sscratch with H0 kernel stack */
    csrw  sscratch, t2
    j     ret_restore_gprs
ret_to_smode:
    csrw  sscratch, zero

ret_restore_gprs:
    ld    x1,    8(sp)
    ld    x3,   24(sp)
    ld    x4,   32(sp)
    ld    x5,   40(sp)
    ld    x6,   48(sp)
    ld    x7,   56(sp)
    ld    x8,   64(sp)
    ld    x9,   72(sp)
    ld    x10,  80(sp)
    ld    x11,  88(sp)
    ld    x12,  96(sp)
    ld    x13, 104(sp)
    ld    x14, 112(sp)
    ld    x15, 120(sp)
    ld    x16, 128(sp)
    ld    x17, 136(sp)
    ld    x18, 144(sp)
    ld    x19, 152(sp)
    ld    x20, 160(sp)
    ld    x21, 168(sp)
    ld    x22, 176(sp)
    ld    x23, 184(sp)
    ld    x24, 192(sp)
    ld    x25, 200(sp)
    ld    x26, 208(sp)
    ld    x27, 216(sp)
    ld    x28, 224(sp)
    ld    x29, 232(sp)
    ld    x30, 240(sp)
    ld    x31, 248(sp)
    ld    sp,   16(sp)              /* Restore final sp (user or kernel) last! */
    sret

/* void preflight_run_userspace(trapframe_t *user_tf, trapframe_t *k_resume_tf)
 * Saves C callee-saved context in k_resume_tf so returning k_resume_tf from
 * preflight_trap_handler unwinds cleanly back into preflight_main()! */
.p2align 2
.globl preflight_run_userspace
preflight_run_userspace:
    sd    ra,    8(a1)
    sd    sp,   16(a1)
    sd    gp,   24(a1)
    sd    tp,   32(a1)
    sd    s0,   64(a1)
    sd    s1,   72(a1)
    sd    s2,  144(a1)
    sd    s3,  152(a1)
    sd    s4,  160(a1)
    sd    s5,  168(a1)
    sd    s6,  176(a1)
    sd    s7,  184(a1)
    sd    s8,  192(a1)
    sd    s9,  200(a1)
    sd    s10, 208(a1)
    sd    s11, 216(a1)
    la    t0, preflight_userspace_done
    sd    t0,  256(a1)              /* sepc = preflight_userspace_done */
    csrr  t1, sstatus
    ori   t1, t1, 0x120             /* SPP=1 (S-mode), SPIE=1 */
    sd    t1,  264(a1)
    j     s_preflight_trap_return

preflight_userspace_done:
    ret

/* ============================================================================
 * U-Mode Task A (mapped at VA 0x4177_0000, PA 0x8003_0000):
 *   1. Reads read-only CoW page (VA 0x4177_4000) == COW_PARENT_MAGIC.
 *   2. Writes COW_CHILD_MAGIC to VA 0x4177_4000 -> LIVE Store Page Fault (scause=15)!
 *   3. Re-reads VA 0x4177_4000 after CoW copy & verifies COW_CHILD_MAGIC.
 *   4. Executes busy work loop long enough for Sstc stimecmp timer preemption
 *      into Task B, then resumes and verifies callee-saved registers & stack!
 *   5. Invokes SYS_EXIT ecall (scause=8).
 * ============================================================================ */
.section .user_tasks.a, "ax"
.globl _user_task_a
_user_task_a:
    li    s0, 0x1111222233334444
    li    s1, 0x5555666677778888
    addi  sp, sp, -16
    xor   t0, s0, s1
    sd    t0, 0(sp)

    /* Read read-only CoW page (must succeed with COW_PARENT_MAGIC) */
    li    t1, USER_COW_VA
    ld    t2, 0(t1)
    li    t3, COW_PARENT_MAGIC
    bne   t2, t3, task_a_fail

    /* Trigger genuine CoW Store Page Fault (scause = 15, stval = 0x4177_4000)! */
    li    t4, COW_CHILD_MAGIC
    sd    t4, 0(t1)

    /* Verify private CoW copy now holds COW_CHILD_MAGIC */
    ld    t5, 0(t1)
    bne   t5, t4, task_a_fail

    /* Preemptible work loop (~1500+ cycles >> Sstc timer quantum of 150 ticks!) */
    li    s2, 0
    li    s3, 400
task_a_work:
    addi  s2, s2, 1
    blt   s2, s3, task_a_work

    /* Verify full register & stack integrity after preemptive round-trip through Task B! */
    li    t0, 0x1111222233334444
    bne   s0, t0, task_a_fail
    li    t1, 0x5555666677778888
    bne   s1, t1, task_a_fail
    xor   t2, t0, t1
    ld    t3, 0(sp)
    bne   t2, t3, task_a_fail

    li    a0, 0xA001
    mv    a1, s2                    /* 400 */
    li    a7, SYS_EXIT_NUM
    ecall
task_a_hang:
    j     task_a_hang

task_a_fail:
    li    a0, 0xFA1A
    li    a1, 0
    li    a7, SYS_EXIT_NUM
    ecall
    j     task_a_hang

/* ============================================================================
 * U-Mode Task B (mapped at VA 0x4177_0400, PA 0x8003_0400):
 *   Scheduled preemptively by Sstc timer IRQ interrupting Task A!
 *   Exercises distinct GPRs + private stack + SYS_WRITE ecall + SYS_EXIT ecall.
 * ============================================================================ */
.section .user_tasks.b, "ax"
.globl _user_task_b
_user_task_b:
    li    s0, 0xBBBB0001
    li    s1, 0xBBBB0002
    addi  sp, sp, -16
    add   t0, s0, s1
    sd    t0, 0(sp)

    /* Invoke SYS_WRITE ecall (scause=8), kernel returns back into Task B */
    li    a0, 0xB001
    li    a1, 0x5A5AB002
    li    a7, SYS_WRITE_NUM
    ecall

    /* Verify Task B registers & stack survived syscall return */
    li    t0, 0xBBBB0001
    bne   s0, t0, task_b_fail
    li    t1, 0xBBBB0002
    bne   s1, t1, task_b_fail
    add   t2, t0, t1
    ld    t3, 0(sp)
    bne   t2, t3, task_b_fail

    /* Invoke SYS_EXIT ecall (scause=8) -> scheduler switches back to Task A! */
    li    a0, 0xB002
    li    a1, 0x5A5AB002
    li    a7, SYS_EXIT_NUM
    ecall
task_b_hang:
    j     task_b_hang

task_b_fail:
    li    a0, 0xFA1B
    li    a1, 0
    li    a7, SYS_EXIT_NUM
    ecall
    j     task_b_hang
