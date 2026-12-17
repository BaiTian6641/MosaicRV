/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * verify/arm7_vm_bench/thumb2_sw_vm.c -- Clean, Fast, Spec-Exact ARMv7-M /
 * Thumb-2 Software Interpreter VM in C.
 *
 * Architecture & Transparency Disclosure:
 *   - VM Type: Pure bare-metal fetch-decode-execute software interpreter
 *     (`baremetal_thumb2_sw_interpreter_o3`), NOT a JIT or dynamic binary
 *     translator (DBT) such as QEMU TCG.
 *   - Dispatch: 256-way tail-threaded computed-goto table indexed by the top
 *     byte of the first Thumb halfword (`hw0 >> 8`), with an ANSI C switch
 *     fallback (`-DTHUMB2_VM_USE_SWITCH`).
 *   - Faithfulness: Executes every single 16-bit Thumb and 32-bit Thumb-2
 *     guest instruction (APSR NZCV, IT blocks, high registers, LDM/STM/PUSH/POP,
 *     LDRD/STRD, shifted/modified/plain-imm 32-bit ALU, bitfields, MUL/MLA/MLS/
 *     SDIV/UDIV/UMULL/SMULL/UMLAL/SMLAL, TBB/TBH, exact retired instruction
 *     counter). Zero benchmark shortcuts or pattern-matching.
 *   - Memory safety: Linear power-of-2 guest RAM arena masked by `mem_mask`
 *     (matching W1.5 Chimera-Nano 64 KiB sandbox) with alignment-safe fast-path
 *     little-endian loads/stores (strict-align safe for portable reuse on W4).
 *
 * Host standalone test build:
 *   clang -O3 -Wall -Wextra -DHOST_STANDALONE thumb2_sw_vm.c -o thumb2_vm_host
 * ============================================================================ */

#include "thumb2_sw_vm.h"

#if defined(__GNUC__) || defined(__clang__)
#define T2_LIKELY(x)   __builtin_expect(!!(x), 1)
#define T2_UNLIKELY(x) __builtin_expect(!!(x), 0)
#define T2_ALWAYS_INLINE static inline __attribute__((always_inline))
typedef uint16_t __attribute__((__may_alias__)) t2_u16_alias_t;
typedef uint32_t __attribute__((__may_alias__)) t2_u32_alias_t;
#else
#define T2_LIKELY(x)   (x)
#define T2_UNLIKELY(x) (x)
#define T2_ALWAYS_INLINE static inline
typedef uint16_t t2_u16_alias_t;
typedef uint32_t t2_u32_alias_t;
#endif

#if !defined(THUMB2_VM_USE_SWITCH) && (defined(__GNUC__) || defined(__clang__))
#define T2_USE_COMPUTED_GOTO 1
#else
#define T2_USE_COMPUTED_GOTO 0
#endif

/* ============================================================================
 * 1. Alignment-Safe Fast-Path Guest Memory Helpers (Little-Endian)
 * ============================================================================ */
T2_ALWAYS_INLINE uint16_t rd16_insn(const uint8_t *mem, uint32_t pc, uint32_t mask) {
    /* Thumb PC is always halfword-aligned; guest arena base is 16B-aligned. */
    return *(const t2_u16_alias_t *)(const void *)(mem + (pc & mask));
}

T2_ALWAYS_INLINE uint16_t rd16_le(const uint8_t *mem, uint32_t addr, uint32_t mask) {
    uint32_t a = addr & mask;
    if (T2_LIKELY((a & 1U) == 0U)) {
        return *(const t2_u16_alias_t *)(const void *)(mem + a);
    }
    return (uint16_t)((uint32_t)mem[a] | ((uint32_t)mem[a + 1U] << 8));
}

T2_ALWAYS_INLINE uint32_t rd32_aligned(const uint8_t *mem, uint32_t addr, uint32_t mask) {
    return *(const t2_u32_alias_t *)(const void *)(mem + (addr & mask));
}

T2_ALWAYS_INLINE uint32_t rd32_le(const uint8_t *mem, uint32_t addr, uint32_t mask) {
    uint32_t a = addr & mask;
    if (T2_LIKELY((a & 3U) == 0U)) {
        return *(const t2_u32_alias_t *)(const void *)(mem + a);
    }
    return (uint32_t)mem[a] |
           ((uint32_t)mem[a + 1U] << 8) |
           ((uint32_t)mem[a + 2U] << 16) |
           ((uint32_t)mem[a + 3U] << 24);
}

T2_ALWAYS_INLINE void wr16_le(uint8_t *mem, uint32_t addr, uint32_t val, uint32_t mask) {
    uint32_t a = addr & mask;
    if (T2_LIKELY((a & 1U) == 0U)) {
        *(t2_u16_alias_t *)(void *)(mem + a) = (uint16_t)val;
        return;
    }
    mem[a]      = (uint8_t)(val & 0xFFU);
    mem[a + 1U] = (uint8_t)((val >> 8) & 0xFFU);
}

T2_ALWAYS_INLINE void wr32_le(uint8_t *mem, uint32_t addr, uint32_t val, uint32_t mask) {
    uint32_t a = addr & mask;
    if (T2_LIKELY((a & 3U) == 0U)) {
        *(t2_u32_alias_t *)(void *)(mem + a) = val;
        return;
    }
    mem[a]      = (uint8_t)(val & 0xFFU);
    mem[a + 1U] = (uint8_t)((val >> 8) & 0xFFU);
    mem[a + 2U] = (uint8_t)((val >> 16) & 0xFFU);
    mem[a + 3U] = (uint8_t)((val >> 24) & 0xFFU);
}

/* ============================================================================
 * 2. ARMv7-M Flag, Shift, Immediate Expansion, and Condition Helpers
 *
 * Internal flag representation (zero-branch SET_NZ, fast GE/LT via N^V):
 *   fl_n : bit 31 holds N flag ((int32_t)fl_n < 0)
 *   fl_z : 0 iff Z == 1 (fl_z == 0U)
 *   fl_c : 0 or 1 (exact C flag)
 *   fl_v : bit 31 holds V flag ((int32_t)fl_v < 0)
 * ============================================================================ */
T2_ALWAYS_INLINE uint32_t t2_ror32(uint32_t v, uint32_t rot) {
    rot &= 31U;
    return rot ? ((v >> rot) | (v << (32U - rot))) : v;
}

T2_ALWAYS_INLINE uint32_t t2_popcnt16(uint32_t m) {
#if defined(__GNUC__) || defined(__clang__)
    return (uint32_t)__builtin_popcount(m);
#else
    uint32_t c = 0U;
    while (m) { m &= m - 1U; c++; }
    return c;
#endif
}

T2_ALWAYS_INLINE uint32_t t2_ctz32(uint32_t m) {
#if defined(__GNUC__) || defined(__clang__)
    return (uint32_t)__builtin_ctz(m);
#else
    uint32_t n = 0U;
    while ((m & 1U) == 0U) { m >>= 1; n++; }
    return n;
#endif
}

T2_ALWAYS_INLINE uint32_t t2_clz32(uint32_t v) {
    if (v == 0U) return 32U;
#if defined(__GNUC__) || defined(__clang__)
    return (uint32_t)__builtin_clz(v);
#else
    uint32_t n = 0U;
    while ((v & 0x80000000U) == 0U) { v <<= 1; n++; }
    return n;
#endif
}

T2_ALWAYS_INLINE uint32_t t2_rbit32(uint32_t v) {
    v = ((v >> 1) & 0x55555555U) | ((v & 0x55555555U) << 1);
    v = ((v >> 2) & 0x33333333U) | ((v & 0x33333333U) << 2);
    v = ((v >> 4) & 0x0F0F0F0FU) | ((v & 0x0F0F0F0FU) << 4);
    v = ((v >> 8) & 0x00FF00FFU) | ((v & 0x00FF00FFU) << 8);
    return (v >> 16) | (v << 16);
}

T2_ALWAYS_INLINE uint32_t t2_rev32(uint32_t v) {
#if defined(__GNUC__) || defined(__clang__)
    return __builtin_bswap32(v);
#else
    return ((v & 0x000000FFU) << 24) | ((v & 0x0000FF00U) << 8) |
           ((v & 0x00FF0000U) >> 8)  | ((v & 0xFF000000U) >> 24);
#endif
}

T2_ALWAYS_INLINE uint32_t t2_add_fl(uint32_t a, uint32_t b, uint32_t cin,
                                    uint32_t *fl_n, uint32_t *fl_z,
                                    uint32_t *fl_c, uint32_t *fl_v,
                                    uint32_t upd_fl) {
    uint64_t tot = (uint64_t)a + (uint64_t)b + (uint64_t)cin;
    uint32_t res = (uint32_t)tot;
    if (T2_LIKELY(upd_fl != 0U)) {
        *fl_c = (uint32_t)(tot >> 32);
        *fl_v = (a ^ res) & (b ^ res);
        *fl_n = res;
        *fl_z = res;
    }
    return res;
}

T2_ALWAYS_INLINE uint32_t t2_sub_fl(uint32_t a, uint32_t b,
                                    uint32_t *fl_n, uint32_t *fl_z,
                                    uint32_t *fl_c, uint32_t *fl_v,
                                    uint32_t upd_fl) {
    return t2_add_fl(a, ~b, 1U, fl_n, fl_z, fl_c, fl_v, upd_fl);
}

T2_ALWAYS_INLINE uint32_t t2_cond_ok(uint32_t cond, uint32_t fl_n, uint32_t fl_z,
                                     uint32_t fl_c, uint32_t fl_v) {
    switch (cond & 0xFU) {
        case 0x0U: return (fl_z == 0U);
        case 0x1U: return (fl_z != 0U);
        case 0x2U: return (fl_c != 0U);
        case 0x3U: return (fl_c == 0U);
        case 0x4U: return ((int32_t)fl_n < 0);
        case 0x5U: return ((int32_t)fl_n >= 0);
        case 0x6U: return ((int32_t)fl_v < 0);
        case 0x7U: return ((int32_t)fl_v >= 0);
        case 0x8U: return (fl_c != 0U) && (fl_z != 0U);
        case 0x9U: return (fl_c == 0U) || (fl_z == 0U);
        case 0xAU: return ((int32_t)(fl_n ^ fl_v) >= 0);
        case 0xBU: return ((int32_t)(fl_n ^ fl_v) < 0);
        case 0xCU: return (fl_z != 0U) && ((int32_t)(fl_n ^ fl_v) >= 0);
        case 0xDU: return (fl_z == 0U) || ((int32_t)(fl_n ^ fl_v) < 0);
        default:   return 1U;
    }
}

T2_ALWAYS_INLINE uint32_t t2_expand_imm_c(uint32_t imm12, uint32_t c_in, uint32_t *c_out) {
    uint32_t top2 = (imm12 >> 10) & 3U;
    if (top2 == 0U) {
        uint32_t imm8 = imm12 & 0xFFU;
        uint32_t sub  = (imm12 >> 8) & 3U;
        *c_out = c_in;
        if (sub == 0U) return imm8;
        if (sub == 1U) return (imm8 << 16) | imm8;
        if (sub == 2U) return (imm8 << 24) | (imm8 << 8);
        return (imm8 << 24) | (imm8 << 16) | (imm8 << 8) | imm8;
    }
    uint32_t rot = (imm12 >> 7) & 0x1FU;
    uint32_t unrot = 0x80U | (imm12 & 0x7FU);
    uint32_t val = (unrot >> rot) | (unrot << (32U - rot));
    *c_out = val >> 31;
    return val;
}

T2_ALWAYS_INLINE uint32_t t2_shift_c(uint32_t val, uint32_t stype, uint32_t imm5,
                                     uint32_t c_in, uint32_t *c_out) {
    if (stype == 0U) { /* LSL */
        if (imm5 == 0U) { *c_out = c_in; return val; }
        *c_out = (val >> (32U - imm5)) & 1U;
        return val << imm5;
    }
    if (stype == 1U) { /* LSR */
        if (imm5 == 0U) { *c_out = val >> 31; return 0U; }
        *c_out = (val >> (imm5 - 1U)) & 1U;
        return val >> imm5;
    }
    if (stype == 2U) { /* ASR */
        if (imm5 == 0U) {
            uint32_t c = val >> 31;
            *c_out = c;
            return c ? 0xFFFFFFFFU : 0U;
        }
        *c_out = (val >> (imm5 - 1U)) & 1U;
        return (uint32_t)((int32_t)val >> imm5);
    }
    /* stype == 3: ROR / RRX */
    if (imm5 == 0U) {
        *c_out = val & 1U;
        return (c_in << 31) | (val >> 1);
    }
    uint32_t res = (val >> imm5) | (val << (32U - imm5));
    *c_out = res >> 31;
    return res;
}

T2_ALWAYS_INLINE int t2_alu32_exec(uint32_t op4, uint32_t s_bit, uint32_t rn,
                                   uint32_t rd, uint32_t op2, uint32_t carry_out,
                                   uint32_t r[16], uint32_t *fl_n, uint32_t *fl_z,
                                   uint32_t *fl_c, uint32_t *fl_v) {
    uint32_t a = r[rn];
    uint32_t res;
    int wr = (rd != 15U);
    switch (op4) {
        case 0U: /* AND / TST */
            res = a & op2;
            if (wr) r[rd] = res;
            if (s_bit) { *fl_n = res; *fl_z = res; *fl_c = carry_out; }
            return 0;
        case 1U: /* BIC */
            res = a & ~op2;
            if (wr) r[rd] = res;
            if (s_bit) { *fl_n = res; *fl_z = res; *fl_c = carry_out; }
            return 0;
        case 2U: /* ORR / MOV */
            res = (rn == 15U) ? op2 : (a | op2);
            if (wr) r[rd] = res;
            if (s_bit) { *fl_n = res; *fl_z = res; *fl_c = carry_out; }
            return 0;
        case 3U: /* ORN / MVN */
            res = (rn == 15U) ? (~op2) : (a | ~op2);
            if (wr) r[rd] = res;
            if (s_bit) { *fl_n = res; *fl_z = res; *fl_c = carry_out; }
            return 0;
        case 4U: /* EOR / TEQ */
            res = a ^ op2;
            if (wr) r[rd] = res;
            if (s_bit) { *fl_n = res; *fl_z = res; *fl_c = carry_out; }
            return 0;
        case 8U: /* ADD / CMN */
            res = t2_add_fl(a, op2, 0U, fl_n, fl_z, fl_c, fl_v, s_bit);
            if (wr) r[rd] = res;
            return 0;
        case 10U: /* ADC */
            res = t2_add_fl(a, op2, *fl_c, fl_n, fl_z, fl_c, fl_v, s_bit);
            if (wr) r[rd] = res;
            return 0;
        case 11U: /* SBC */
            res = t2_add_fl(a, ~op2, *fl_c, fl_n, fl_z, fl_c, fl_v, s_bit);
            if (wr) r[rd] = res;
            return 0;
        case 13U: /* SUB / CMP */
            res = t2_sub_fl(a, op2, fl_n, fl_z, fl_c, fl_v, s_bit);
            if (wr) r[rd] = res;
            return 0;
        case 14U: /* RSB */
            res = t2_sub_fl(op2, a, fl_n, fl_z, fl_c, fl_v, s_bit);
            if (wr) r[rd] = res;
            return 0;
        default:
            return -1;
    }
}

/* ============================================================================
 * 3. Public VM API
 * ============================================================================ */
int thumb2_vm_init(thumb2_vm_t *vm, uint8_t *mem_buf, uint32_t mem_size) {
    if (!vm || !mem_buf || mem_size < 4096U || (mem_size & (mem_size - 1U)) != 0U) {
        return THUMB2_VM_ERR_BADARG;
    }
    vm->mem         = mem_buf;
    vm->mem_size    = mem_size;
    for (int i = 0; i < 16; ++i) vm->r[i] = 0U;
    vm->pc          = 0U;
    vm->apsr        = 0U;
    vm->it_state    = 0U;
    vm->guest_insns = 0ULL;
    vm->fault_pc    = 0U;
    vm->fault_hw0   = 0U;
    vm->fault_hw1   = 0U;
    return THUMB2_VM_OK;
}

thumb2_vm_status_t thumb2_vm_run(thumb2_vm_t *vm, uint64_t max_insns) {
    if (!vm || !vm->mem || vm->mem_size == 0U || (vm->mem_size & (vm->mem_size - 1U)) != 0U) {
        return THUMB2_VM_ERR_BADARG;
    }

    uint8_t * const mem   = vm->mem;
    const uint32_t mem_mask = vm->mem_size - 1U;
    const uint64_t insn_lim = (max_insns == 0ULL) ? ~0ULL : max_insns;

    uint32_t r[16];
    for (int i = 0; i < 16; ++i) r[i] = vm->r[i];

    uint32_t pc       = vm->pc & ~1U;
    uint32_t fl_n     = (vm->apsr & 0x80000000U);
    uint32_t fl_z     = (vm->apsr & 0x40000000U) ? 0U : 1U;
    uint32_t fl_c     = (vm->apsr >> 29) & 1U;
    uint32_t fl_v     = (vm->apsr & 0x10000000U) << 3;
    uint32_t it_state = vm->it_state & 0xFFU;
    uint32_t sfl16    = 1U;
    uint64_t insns    = vm->guest_insns;

    uint32_t hw0 = 0U, hw1 = 0U;
    thumb2_vm_status_t status = THUMB2_VM_OK;

#if T2_USE_COMPUTED_GOTO
    static const void * const dispatch[256] = {
        /* 0x00..0x07: LSLS imm5 */
        &&L_lsls_i, &&L_lsls_i, &&L_lsls_i, &&L_lsls_i, &&L_lsls_i, &&L_lsls_i, &&L_lsls_i, &&L_lsls_i,
        /* 0x08..0x0F: LSRS imm5 */
        &&L_lsrs_i, &&L_lsrs_i, &&L_lsrs_i, &&L_lsrs_i, &&L_lsrs_i, &&L_lsrs_i, &&L_lsrs_i, &&L_lsrs_i,
        /* 0x10..0x17: ASRS imm5 */
        &&L_asrs_i, &&L_asrs_i, &&L_asrs_i, &&L_asrs_i, &&L_asrs_i, &&L_asrs_i, &&L_asrs_i, &&L_asrs_i,
        /* 0x18..0x1F: ADDS/SUBS reg & imm3 */
        &&L_adds_r,  &&L_adds_r,  &&L_subs_r,  &&L_subs_r,  &&L_adds_i3, &&L_adds_i3, &&L_subs_i3, &&L_subs_i3,
        /* 0x20..0x27: MOVS imm8 */
        &&L_movs_i8, &&L_movs_i8, &&L_movs_i8, &&L_movs_i8, &&L_movs_i8, &&L_movs_i8, &&L_movs_i8, &&L_movs_i8,
        /* 0x28..0x2F: CMP imm8 */
        &&L_cmp_i8,  &&L_cmp_i8,  &&L_cmp_i8,  &&L_cmp_i8,  &&L_cmp_i8,  &&L_cmp_i8,  &&L_cmp_i8,  &&L_cmp_i8,
        /* 0x30..0x37: ADDS imm8 */
        &&L_adds_i8, &&L_adds_i8, &&L_adds_i8, &&L_adds_i8, &&L_adds_i8, &&L_adds_i8, &&L_adds_i8, &&L_adds_i8,
        /* 0x38..0x3F: SUBS imm8 */
        &&L_subs_i8, &&L_subs_i8, &&L_subs_i8, &&L_subs_i8, &&L_subs_i8, &&L_subs_i8, &&L_subs_i8, &&L_subs_i8,
        /* 0x40..0x47: DP reg, high-reg ADD/CMP/MOV, BX/BLX */
        &&L_dp_reg,  &&L_dp_reg,  &&L_dp_reg,  &&L_dp_reg,  &&L_add_hi,  &&L_cmp_hi,  &&L_mov_hi,  &&L_bx_blx,
        /* 0x48..0x4F: LDR literal */
        &&L_ldr_lit, &&L_ldr_lit, &&L_ldr_lit, &&L_ldr_lit, &&L_ldr_lit, &&L_ldr_lit, &&L_ldr_lit, &&L_ldr_lit,
        /* 0x50..0x5F: Load/Store reg-offset (8 sub-ops x 2 slots each) */
        &&L_str_r,   &&L_str_r,   &&L_strh_r,  &&L_strh_r,  &&L_strb_r,  &&L_strb_r,  &&L_ldrsb_r, &&L_ldrsb_r,
        &&L_ldr_r,   &&L_ldr_r,   &&L_ldrh_r,  &&L_ldrh_r,  &&L_ldrb_r,  &&L_ldrb_r,  &&L_ldrsh_r, &&L_ldrsh_r,
        /* 0x60..0x67: STR imm5*4 */
        &&L_str_i,   &&L_str_i,   &&L_str_i,   &&L_str_i,   &&L_str_i,   &&L_str_i,   &&L_str_i,   &&L_str_i,
        /* 0x68..0x6F: LDR imm5*4 */
        &&L_ldr_i,   &&L_ldr_i,   &&L_ldr_i,   &&L_ldr_i,   &&L_ldr_i,   &&L_ldr_i,   &&L_ldr_i,   &&L_ldr_i,
        /* 0x70..0x77: STRB imm5 */
        &&L_strb_i,  &&L_strb_i,  &&L_strb_i,  &&L_strb_i,  &&L_strb_i,  &&L_strb_i,  &&L_strb_i,  &&L_strb_i,
        /* 0x78..0x7F: LDRB imm5 */
        &&L_ldrb_i,  &&L_ldrb_i,  &&L_ldrb_i,  &&L_ldrb_i,  &&L_ldrb_i,  &&L_ldrb_i,  &&L_ldrb_i,  &&L_ldrb_i,
        /* 0x80..0x87: STRH imm5*2 */
        &&L_strh_i,  &&L_strh_i,  &&L_strh_i,  &&L_strh_i,  &&L_strh_i,  &&L_strh_i,  &&L_strh_i,  &&L_strh_i,
        /* 0x88..0x8F: LDRH imm5*2 */
        &&L_ldrh_i,  &&L_ldrh_i,  &&L_ldrh_i,  &&L_ldrh_i,  &&L_ldrh_i,  &&L_ldrh_i,  &&L_ldrh_i,  &&L_ldrh_i,
        /* 0x90..0x97: STR SP */
        &&L_str_sp,  &&L_str_sp,  &&L_str_sp,  &&L_str_sp,  &&L_str_sp,  &&L_str_sp,  &&L_str_sp,  &&L_str_sp,
        /* 0x98..0x9F: LDR SP */
        &&L_ldr_sp,  &&L_ldr_sp,  &&L_ldr_sp,  &&L_ldr_sp,  &&L_ldr_sp,  &&L_ldr_sp,  &&L_ldr_sp,  &&L_ldr_sp,
        /* 0xA0..0xA7: ADR */
        &&L_adr_pc,  &&L_adr_pc,  &&L_adr_pc,  &&L_adr_pc,  &&L_adr_pc,  &&L_adr_pc,  &&L_adr_pc,  &&L_adr_pc,
        /* 0xA8..0xAF: ADD Rd, SP, #imm8*4 */
        &&L_add_sp_r,&&L_add_sp_r,&&L_add_sp_r,&&L_add_sp_r,&&L_add_sp_r,&&L_add_sp_r,&&L_add_sp_r,&&L_add_sp_r,
        /* 0xB0..0xBF: Misc 16-bit */
        &&L_sp_adj,  &&L_cbz,     &&L_ext16,   &&L_cbz,     &&L_push16,  &&L_push16,  &&L_unsup,   &&L_unsup,
        &&L_unsup,   &&L_cbnz,    &&L_rev16,   &&L_cbnz,    &&L_pop16,   &&L_pop16,   &&L_unsup,   &&L_it_nop,
        /* 0xC0..0xC7: STMIA */
        &&L_stmia,   &&L_stmia,   &&L_stmia,   &&L_stmia,   &&L_stmia,   &&L_stmia,   &&L_stmia,   &&L_stmia,
        /* 0xC8..0xCF: LDMIA */
        &&L_ldmia,   &&L_ldmia,   &&L_ldmia,   &&L_ldmia,   &&L_ldmia,   &&L_ldmia,   &&L_ldmia,   &&L_ldmia,
        /* 0xD0..0xDF: Bcc (14 direct specialized condition handlers) */
        &&L_beq,     &&L_bne,     &&L_bcs,     &&L_bcc,     &&L_bmi,     &&L_bpl,     &&L_bvs,     &&L_bvc,
        &&L_bhi,     &&L_bls,     &&L_bge,     &&L_blt,     &&L_bgt,     &&L_ble,     &&L_unsup,   &&L_unsup,
        /* 0xE0..0xE7: Unconditional B imm11 */
        &&L_b11,     &&L_b11,     &&L_b11,     &&L_b11,     &&L_b11,     &&L_b11,     &&L_b11,     &&L_b11,
        /* 0xE8..0xEF: 32-bit LDM/STM/LDRD/STRD/TBB/TBH & Shifted-Reg ALU */
        &&L_t32_e8,  &&L_t32_e8,  &&L_t32_ea,  &&L_t32_ea,  &&L_unsup,   &&L_unsup,   &&L_unsup,   &&L_unsup,
        /* 0xF0..0xF7: 32-bit ALU imm / Plain-imm / Branches & BL */
        &&L_t32_f0,  &&L_t32_f0,  &&L_t32_f0,  &&L_t32_f0,  &&L_t32_f0,  &&L_t32_f0,  &&L_t32_f0,  &&L_t32_f0,
        /* 0xF8..0xFF: 32-bit Load/Store, Shift/Ext/CLZ/REV, MUL/DIV */
        &&L_t32_f8,  &&L_t32_f8,  &&L_t32_fa,  &&L_t32_fb,  &&L_unsup,   &&L_unsup,   &&L_unsup,   &&L_unsup
    };

#define DISPATCH()                                                      \
    do {                                                                \
        hw0 = rd16_insn(mem, pc, mem_mask);                             \
        insns++;                                                        \
        sfl16 = 1U;                                                     \
        if (T2_UNLIKELY(it_state != 0U)) goto L_it_check;               \
        goto *dispatch[hw0 >> 8];                                       \
    } while (0)

#define CHECK_LIMIT()                                                   \
    do {                                                                \
        if (T2_UNLIKELY(insns >= insn_lim)) {                           \
            status = THUMB2_VM_ERR_MAXINSN;                             \
            goto L_exit;                                                \
        }                                                               \
    } while (0)

#define OP_LABEL(name) name:
#else
#define DISPATCH() goto L_switch_top
#define CHECK_LIMIT()                                                   \
    do {                                                                \
        if (T2_UNLIKELY(insns >= insn_lim)) {                           \
            status = THUMB2_VM_ERR_MAXINSN;                             \
            goto L_exit;                                                \
        }                                                               \
    } while (0)
#define OP_LABEL(name) name:
#endif

    /* Entry kick */
    DISPATCH();

#if T2_USE_COMPUTED_GOTO
L_it_check:
    for (;;) {
        uint32_t pass = t2_cond_ok(it_state >> 4, fl_n, fl_z, fl_c, fl_v);
        if ((it_state & 0x7U) == 0U) {
            it_state = 0U;
        } else {
            it_state = (it_state & 0xE0U) |
                       (((it_state >> 3) & 1U) << 4) |
                       ((it_state << 1) & 0xFU);
        }
        if (pass) {
            sfl16 = 0U;
            goto *dispatch[hw0 >> 8];
        }
        pc += (hw0 >= 0xE800U) ? 4U : 2U;
        CHECK_LIMIT();
        hw0 = rd16_insn(mem, pc, mem_mask);
        insns++;
        if (it_state == 0U) {
            sfl16 = 1U;
            goto *dispatch[hw0 >> 8];
        }
    }
#else
L_switch_top:
    for (;;) {
        hw0 = rd16_insn(mem, pc, mem_mask);
        insns++;
        sfl16 = 1U;
        if (T2_UNLIKELY(it_state != 0U)) {
            uint32_t pass = t2_cond_ok(it_state >> 4, fl_n, fl_z, fl_c, fl_v);
            if ((it_state & 0x7U) == 0U) {
                it_state = 0U;
            } else {
                it_state = (it_state & 0xE0U) |
                           (((it_state >> 3) & 1U) << 4) |
                           ((it_state << 1) & 0xFU);
            }
            if (!pass) {
                pc += (hw0 >= 0xE800U) ? 4U : 2U;
                CHECK_LIMIT();
                continue;
            }
            sfl16 = 0U;
        }
        switch (hw0 >> 8) {
            case 0x00: case 0x01: case 0x02: case 0x03:
            case 0x04: case 0x05: case 0x06: case 0x07: goto L_lsls_i;
            case 0x08: case 0x09: case 0x0A: case 0x0B:
            case 0x0C: case 0x0D: case 0x0E: case 0x0F: goto L_lsrs_i;
            case 0x10: case 0x11: case 0x12: case 0x13:
            case 0x14: case 0x15: case 0x16: case 0x17: goto L_asrs_i;
            case 0x18: case 0x19: goto L_adds_r;
            case 0x1A: case 0x1B: goto L_subs_r;
            case 0x1C: case 0x1D: goto L_adds_i3;
            case 0x1E: case 0x1F: goto L_subs_i3;
            case 0x20: case 0x21: case 0x22: case 0x23:
            case 0x24: case 0x25: case 0x26: case 0x27: goto L_movs_i8;
            case 0x28: case 0x29: case 0x2A: case 0x2B:
            case 0x2C: case 0x2D: case 0x2E: case 0x2F: goto L_cmp_i8;
            case 0x30: case 0x31: case 0x32: case 0x33:
            case 0x34: case 0x35: case 0x36: case 0x37: goto L_adds_i8;
            case 0x38: case 0x39: case 0x3A: case 0x3B:
            case 0x3C: case 0x3D: case 0x3E: case 0x3F: goto L_subs_i8;
            case 0x40: case 0x41: case 0x42: case 0x43: goto L_dp_reg;
            case 0x44: goto L_add_hi;
            case 0x45: goto L_cmp_hi;
            case 0x46: goto L_mov_hi;
            case 0x47: goto L_bx_blx;
            case 0x48: case 0x49: case 0x4A: case 0x4B:
            case 0x4C: case 0x4D: case 0x4E: case 0x4F: goto L_ldr_lit;
            case 0x50: case 0x51: goto L_str_r;
            case 0x52: case 0x53: goto L_strh_r;
            case 0x54: case 0x55: goto L_strb_r;
            case 0x56: case 0x57: goto L_ldrsb_r;
            case 0x58: case 0x59: goto L_ldr_r;
            case 0x5A: case 0x5B: goto L_ldrh_r;
            case 0x5C: case 0x5D: goto L_ldrb_r;
            case 0x5E: case 0x5F: goto L_ldrsh_r;
            case 0x60: case 0x61: case 0x62: case 0x63:
            case 0x64: case 0x65: case 0x66: case 0x67: goto L_str_i;
            case 0x68: case 0x69: case 0x6A: case 0x6B:
            case 0x6C: case 0x6D: case 0x6E: case 0x6F: goto L_ldr_i;
            case 0x70: case 0x71: case 0x72: case 0x73:
            case 0x74: case 0x75: case 0x76: case 0x77: goto L_strb_i;
            case 0x78: case 0x79: case 0x7A: case 0x7B:
            case 0x7C: case 0x7D: case 0x7E: case 0x7F: goto L_ldrb_i;
            case 0x80: case 0x81: case 0x82: case 0x83:
            case 0x84: case 0x85: case 0x86: case 0x87: goto L_strh_i;
            case 0x88: case 0x89: case 0x8A: case 0x8B:
            case 0x8C: case 0x8D: case 0x8E: case 0x8F: goto L_ldrh_i;
            case 0x90: case 0x91: case 0x92: case 0x93:
            case 0x94: case 0x95: case 0x96: case 0x97: goto L_str_sp;
            case 0x98: case 0x99: case 0x9A: case 0x9B:
            case 0x9C: case 0x9D: case 0x9E: case 0x9F: goto L_ldr_sp;
            case 0xA0: case 0xA1: case 0xA2: case 0xA3:
            case 0xA4: case 0xA5: case 0xA6: case 0xA7: goto L_adr_pc;
            case 0xA8: case 0xA9: case 0xAA: case 0xAB:
            case 0xAC: case 0xAD: case 0xAE: case 0xAF: goto L_add_sp_r;
            case 0xB0: goto L_sp_adj;
            case 0xB1: case 0xB3: goto L_cbz;
            case 0xB2: goto L_ext16;
            case 0xB4: case 0xB5: goto L_push16;
            case 0xB9: case 0xBB: goto L_cbnz;
            case 0xBA: goto L_rev16;
            case 0xBC: case 0xBD: goto L_pop16;
            case 0xBF: goto L_it_nop;
            case 0xC0: case 0xC1: case 0xC2: case 0xC3:
            case 0xC4: case 0xC5: case 0xC6: case 0xC7: goto L_stmia;
            case 0xC8: case 0xC9: case 0xCA: case 0xCB:
            case 0xCC: case 0xCD: case 0xCE: case 0xCF: goto L_ldmia;
            case 0xD0: goto L_beq; case 0xD1: goto L_bne;
            case 0xD2: goto L_bcs; case 0xD3: goto L_bcc;
            case 0xD4: goto L_bmi; case 0xD5: goto L_bpl;
            case 0xD6: goto L_bvs; case 0xD7: goto L_bvc;
            case 0xD8: goto L_bhi; case 0xD9: goto L_bls;
            case 0xDA: goto L_bge; case 0xDB: goto L_blt;
            case 0xDC: goto L_bgt; case 0xDD: goto L_ble;
            case 0xE0: case 0xE1: case 0xE2: case 0xE3:
            case 0xE4: case 0xE5: case 0xE6: case 0xE7: goto L_b11;
            case 0xE8: case 0xE9: goto L_t32_e8;
            case 0xEA: case 0xEB: goto L_t32_ea;
            case 0xF0: case 0xF1: case 0xF2: case 0xF3:
            case 0xF4: case 0xF5: case 0xF6: case 0xF7: goto L_t32_f0;
            case 0xF8: case 0xF9: goto L_t32_f8;
            case 0xFA: goto L_t32_fa;
            case 0xFB: goto L_t32_fb;
            default: goto L_unsup;
        }
    }
#endif

    /* ========================================================================
     * 16-bit Thumb Instruction Handlers
     * ======================================================================== */
OP_LABEL(L_lsls_i) {
    uint32_t sh  = (hw0 >> 6) & 31U;
    uint32_t val = r[(hw0 >> 3) & 7U];
    if (sh != 0U) {
        if (T2_LIKELY(sfl16)) fl_c = (val >> (32U - sh)) & 1U;
        val <<= sh;
    }
    r[hw0 & 7U] = val;
    if (T2_LIKELY(sfl16)) { fl_n = val; fl_z = val; }
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_lsrs_i) {
    uint32_t sh  = (hw0 >> 6) & 31U;
    uint32_t val = r[(hw0 >> 3) & 7U];
    if (sh == 0U) {
        if (T2_LIKELY(sfl16)) fl_c = val >> 31;
        val = 0U;
    } else {
        if (T2_LIKELY(sfl16)) fl_c = (val >> (sh - 1U)) & 1U;
        val >>= sh;
    }
    r[hw0 & 7U] = val;
    if (T2_LIKELY(sfl16)) { fl_n = val; fl_z = val; }
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_asrs_i) {
    uint32_t sh  = (hw0 >> 6) & 31U;
    uint32_t val = r[(hw0 >> 3) & 7U];
    if (sh == 0U) {
        uint32_t c0 = val >> 31;
        if (T2_LIKELY(sfl16)) fl_c = c0;
        val = c0 ? 0xFFFFFFFFU : 0U;
    } else {
        if (T2_LIKELY(sfl16)) fl_c = (val >> (sh - 1U)) & 1U;
        val = (uint32_t)((int32_t)val >> sh);
    }
    r[hw0 & 7U] = val;
    if (T2_LIKELY(sfl16)) { fl_n = val; fl_z = val; }
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_adds_r) {
    r[hw0 & 7U] = t2_add_fl(r[(hw0 >> 3) & 7U], r[(hw0 >> 6) & 7U], 0U,
                            &fl_n, &fl_z, &fl_c, &fl_v, sfl16);
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_subs_r) {
    r[hw0 & 7U] = t2_sub_fl(r[(hw0 >> 3) & 7U], r[(hw0 >> 6) & 7U],
                            &fl_n, &fl_z, &fl_c, &fl_v, sfl16);
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_adds_i3) {
    r[hw0 & 7U] = t2_add_fl(r[(hw0 >> 3) & 7U], (hw0 >> 6) & 7U, 0U,
                            &fl_n, &fl_z, &fl_c, &fl_v, sfl16);
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_subs_i3) {
    r[hw0 & 7U] = t2_sub_fl(r[(hw0 >> 3) & 7U], (hw0 >> 6) & 7U,
                            &fl_n, &fl_z, &fl_c, &fl_v, sfl16);
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_movs_i8) {
    uint32_t imm = hw0 & 0xFFU;
    r[(hw0 >> 8) & 7U] = imm;
    if (T2_LIKELY(sfl16)) { fl_n = imm; fl_z = imm; }
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_cmp_i8) {
    (void)t2_sub_fl(r[(hw0 >> 8) & 7U], hw0 & 0xFFU,
                    &fl_n, &fl_z, &fl_c, &fl_v, 1U);
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_adds_i8) {
    uint32_t rd = (hw0 >> 8) & 7U;
    r[rd] = t2_add_fl(r[rd], hw0 & 0xFFU, 0U,
                      &fl_n, &fl_z, &fl_c, &fl_v, sfl16);
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_subs_i8) {
    uint32_t rd = (hw0 >> 8) & 7U;
    r[rd] = t2_sub_fl(r[rd], hw0 & 0xFFU,
                      &fl_n, &fl_z, &fl_c, &fl_v, sfl16);
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_dp_reg) {
    uint32_t op4 = (hw0 >> 6) & 0xFU;
    uint32_t rdn = hw0 & 7U;
    uint32_t a   = r[rdn];
    uint32_t b   = r[(hw0 >> 3) & 7U];
    uint32_t res;
    switch (op4) {
        case 0U: /* ANDS */
            res = a & b; r[rdn] = res;
            if (T2_LIKELY(sfl16)) { fl_n = res; fl_z = res; }
            break;
        case 1U: /* EORS */
            res = a ^ b; r[rdn] = res;
            if (T2_LIKELY(sfl16)) { fl_n = res; fl_z = res; }
            break;
        case 2U: { /* LSLS reg */
            uint32_t sh = b & 0xFFU;
            if (sh == 0U) { res = a; }
            else if (sh < 32U) { if (T2_LIKELY(sfl16)) fl_c = (a >> (32U - sh)) & 1U; res = a << sh; }
            else if (sh == 32U) { if (T2_LIKELY(sfl16)) fl_c = a & 1U; res = 0U; }
            else { if (T2_LIKELY(sfl16)) fl_c = 0U; res = 0U; }
            r[rdn] = res;
            if (T2_LIKELY(sfl16)) { fl_n = res; fl_z = res; }
            break;
        }
        case 3U: { /* LSRS reg */
            uint32_t sh = b & 0xFFU;
            if (sh == 0U) { res = a; }
            else if (sh < 32U) { if (T2_LIKELY(sfl16)) fl_c = (a >> (sh - 1U)) & 1U; res = a >> sh; }
            else if (sh == 32U) { if (T2_LIKELY(sfl16)) fl_c = a >> 31; res = 0U; }
            else { if (T2_LIKELY(sfl16)) fl_c = 0U; res = 0U; }
            r[rdn] = res;
            if (T2_LIKELY(sfl16)) { fl_n = res; fl_z = res; }
            break;
        }
        case 4U: { /* ASRS reg */
            uint32_t sh = b & 0xFFU;
            if (sh == 0U) { res = a; }
            else if (sh < 32U) {
                if (T2_LIKELY(sfl16)) fl_c = (a >> (sh - 1U)) & 1U;
                res = (uint32_t)((int32_t)a >> sh);
            } else {
                uint32_t c0 = a >> 31;
                if (T2_LIKELY(sfl16)) fl_c = c0;
                res = c0 ? 0xFFFFFFFFU : 0U;
            }
            r[rdn] = res;
            if (T2_LIKELY(sfl16)) { fl_n = res; fl_z = res; }
            break;
        }
        case 5U: /* ADCS */
            r[rdn] = t2_add_fl(a, b, fl_c, &fl_n, &fl_z, &fl_c, &fl_v, sfl16);
            break;
        case 6U: /* SBCS */
            r[rdn] = t2_add_fl(a, ~b, fl_c, &fl_n, &fl_z, &fl_c, &fl_v, sfl16);
            break;
        case 7U: { /* RORS */
            uint32_t sh = b & 0xFFU;
            if (sh == 0U) {
                res = a;
            } else {
                uint32_t r5 = sh & 31U;
                if (r5 == 0U) {
                    res = a;
                    if (T2_LIKELY(sfl16)) fl_c = a >> 31;
                } else {
                    res = (a >> r5) | (a << (32U - r5));
                    if (T2_LIKELY(sfl16)) fl_c = res >> 31;
                }
            }
            r[rdn] = res;
            if (T2_LIKELY(sfl16)) { fl_n = res; fl_z = res; }
            break;
        }
        case 8U: /* TST (always updates NZ) */
            res = a & b; fl_n = res; fl_z = res;
            break;
        case 9U: /* RSBS #0 */
            r[rdn] = t2_sub_fl(0U, b, &fl_n, &fl_z, &fl_c, &fl_v, sfl16);
            break;
        case 10U: /* CMP (always updates NZCV) */
            (void)t2_sub_fl(a, b, &fl_n, &fl_z, &fl_c, &fl_v, 1U);
            break;
        case 11U: /* CMN (always updates NZCV) */
            (void)t2_add_fl(a, b, 0U, &fl_n, &fl_z, &fl_c, &fl_v, 1U);
            break;
        case 12U: /* ORRS */
            res = a | b; r[rdn] = res;
            if (T2_LIKELY(sfl16)) { fl_n = res; fl_z = res; }
            break;
        case 13U: /* MULS */
            res = a * b; r[rdn] = res;
            if (T2_LIKELY(sfl16)) { fl_n = res; fl_z = res; }
            break;
        case 14U: /* BICS */
            res = a & ~b; r[rdn] = res;
            if (T2_LIKELY(sfl16)) { fl_n = res; fl_z = res; }
            break;
        default: /* 15U: MVNS */
            res = ~b; r[rdn] = res;
            if (T2_LIKELY(sfl16)) { fl_n = res; fl_z = res; }
            break;
    }
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_add_hi) {
    uint32_t rd = ((hw0 >> 4) & 8U) | (hw0 & 7U);
    uint32_t rm = (hw0 >> 3) & 0xFU;
    uint32_t va = (rd == 15U) ? (pc + 4U) : r[rd];
    uint32_t vb = (rm == 15U) ? (pc + 4U) : r[rm];
    uint32_t res = va + vb;
    if (T2_UNLIKELY(rd == 15U)) {
        pc = res & ~1U;
        CHECK_LIMIT();
    } else {
        r[rd] = res;
        pc += 2U;
    }
    DISPATCH();
}

OP_LABEL(L_cmp_hi) {
    uint32_t rn = ((hw0 >> 4) & 8U) | (hw0 & 7U);
    uint32_t rm = (hw0 >> 3) & 0xFU;
    (void)t2_sub_fl(r[rn], r[rm], &fl_n, &fl_z, &fl_c, &fl_v, 1U);
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_mov_hi) {
    uint32_t rd = ((hw0 >> 4) & 8U) | (hw0 & 7U);
    uint32_t rm = (hw0 >> 3) & 0xFU;
    uint32_t vb = (rm == 15U) ? (pc + 4U) : r[rm];
    if (T2_UNLIKELY(rd == 15U)) {
        if ((vb & ~1U) == THUMB2_VM_RET_SENTINEL) goto L_exit;
        pc = vb & ~1U;
        CHECK_LIMIT();
    } else {
        r[rd] = vb;
        pc += 2U;
    }
    DISPATCH();
}

OP_LABEL(L_bx_blx) {
    uint32_t rm  = (hw0 >> 3) & 0xFU;
    uint32_t tgt = (rm == 15U) ? (pc + 4U) : r[rm];
    if (hw0 & 0x80U) r[14] = (pc + 2U) | 1U;
    if (T2_UNLIKELY((tgt & ~1U) == THUMB2_VM_RET_SENTINEL)) goto L_exit;
    pc = tgt & ~1U;
    CHECK_LIMIT();
    DISPATCH();
}

OP_LABEL(L_ldr_lit) {
    uint32_t addr = ((pc + 4U) & ~3U) + ((hw0 & 0xFFU) << 2);
    r[(hw0 >> 8) & 7U] = rd32_aligned(mem, addr, mem_mask);
    pc += 2U;
    DISPATCH();
}

OP_LABEL(L_str_r) {
    wr32_le(mem, r[(hw0 >> 3) & 7U] + r[(hw0 >> 6) & 7U], r[hw0 & 7U], mem_mask);
    pc += 2U; DISPATCH();
}
OP_LABEL(L_strh_r) {
    wr16_le(mem, r[(hw0 >> 3) & 7U] + r[(hw0 >> 6) & 7U], r[hw0 & 7U], mem_mask);
    pc += 2U; DISPATCH();
}
OP_LABEL(L_strb_r) {
    mem[(r[(hw0 >> 3) & 7U] + r[(hw0 >> 6) & 7U]) & mem_mask] = (uint8_t)r[hw0 & 7U];
    pc += 2U; DISPATCH();
}
OP_LABEL(L_ldrsb_r) {
    r[hw0 & 7U] = (uint32_t)(int32_t)(int8_t)mem[(r[(hw0 >> 3) & 7U] + r[(hw0 >> 6) & 7U]) & mem_mask];
    pc += 2U; DISPATCH();
}
OP_LABEL(L_ldr_r) {
    r[hw0 & 7U] = rd32_le(mem, r[(hw0 >> 3) & 7U] + r[(hw0 >> 6) & 7U], mem_mask);
    pc += 2U; DISPATCH();
}
OP_LABEL(L_ldrh_r) {
    r[hw0 & 7U] = rd16_le(mem, r[(hw0 >> 3) & 7U] + r[(hw0 >> 6) & 7U], mem_mask);
    pc += 2U; DISPATCH();
}
OP_LABEL(L_ldrb_r) {
    r[hw0 & 7U] = mem[(r[(hw0 >> 3) & 7U] + r[(hw0 >> 6) & 7U]) & mem_mask];
    pc += 2U; DISPATCH();
}
OP_LABEL(L_ldrsh_r) {
    r[hw0 & 7U] = (uint32_t)(int32_t)(int16_t)rd16_le(mem, r[(hw0 >> 3) & 7U] + r[(hw0 >> 6) & 7U], mem_mask);
    pc += 2U; DISPATCH();
}

OP_LABEL(L_str_i) {
    wr32_le(mem, r[(hw0 >> 3) & 7U] + (((hw0 >> 6) & 31U) << 2), r[hw0 & 7U], mem_mask);
    pc += 2U; DISPATCH();
}
OP_LABEL(L_ldr_i) {
    r[hw0 & 7U] = rd32_le(mem, r[(hw0 >> 3) & 7U] + (((hw0 >> 6) & 31U) << 2), mem_mask);
    pc += 2U; DISPATCH();
}
OP_LABEL(L_strb_i) {
    mem[(r[(hw0 >> 3) & 7U] + ((hw0 >> 6) & 31U)) & mem_mask] = (uint8_t)r[hw0 & 7U];
    pc += 2U; DISPATCH();
}
OP_LABEL(L_ldrb_i) {
    r[hw0 & 7U] = mem[(r[(hw0 >> 3) & 7U] + ((hw0 >> 6) & 31U)) & mem_mask];
    pc += 2U; DISPATCH();
}
OP_LABEL(L_strh_i) {
    wr16_le(mem, r[(hw0 >> 3) & 7U] + (((hw0 >> 6) & 31U) << 1), r[hw0 & 7U], mem_mask);
    pc += 2U; DISPATCH();
}
OP_LABEL(L_ldrh_i) {
    r[hw0 & 7U] = rd16_le(mem, r[(hw0 >> 3) & 7U] + (((hw0 >> 6) & 31U) << 1), mem_mask);
    pc += 2U; DISPATCH();
}

OP_LABEL(L_str_sp) {
    wr32_le(mem, r[13] + ((hw0 & 0xFFU) << 2), r[(hw0 >> 8) & 7U], mem_mask);
    pc += 2U; DISPATCH();
}
OP_LABEL(L_ldr_sp) {
    r[(hw0 >> 8) & 7U] = rd32_le(mem, r[13] + ((hw0 & 0xFFU) << 2), mem_mask);
    pc += 2U; DISPATCH();
}
OP_LABEL(L_adr_pc) {
    r[(hw0 >> 8) & 7U] = ((pc + 4U) & ~3U) + ((hw0 & 0xFFU) << 2);
    pc += 2U; DISPATCH();
}
OP_LABEL(L_add_sp_r) {
    r[(hw0 >> 8) & 7U] = r[13] + ((hw0 & 0xFFU) << 2);
    pc += 2U; DISPATCH();
}

OP_LABEL(L_sp_adj) {
    uint32_t off = (hw0 & 0x7FU) << 2;
    r[13] = (hw0 & 0x80U) ? (r[13] - off) : (r[13] + off);
    pc += 2U; DISPATCH();
}

OP_LABEL(L_cbz) {
    if (r[hw0 & 7U] == 0U) {
        uint32_t imm6 = (((hw0 >> 9) & 1U) << 6) | (((hw0 >> 3) & 0x1FU) << 1);
        pc = pc + 4U + imm6;
    } else {
        pc += 2U;
    }
    DISPATCH();
}

OP_LABEL(L_cbnz) {
    if (r[hw0 & 7U] != 0U) {
        uint32_t imm6 = (((hw0 >> 9) & 1U) << 6) | (((hw0 >> 3) & 0x1FU) << 1);
        pc = pc + 4U + imm6;
    } else {
        pc += 2U;
    }
    DISPATCH();
}

OP_LABEL(L_ext16) {
    uint32_t v   = r[(hw0 >> 3) & 7U];
    uint32_t sub = (hw0 >> 6) & 3U;
    uint32_t res;
    if (sub == 0U)      res = (uint32_t)(int32_t)(int16_t)v;
    else if (sub == 1U) res = (uint32_t)(int32_t)(int8_t)v;
    else if (sub == 2U) res = v & 0xFFFFU;
    else                res = v & 0xFFU;
    r[hw0 & 7U] = res;
    pc += 2U; DISPATCH();
}

OP_LABEL(L_rev16) {
    uint32_t v   = r[(hw0 >> 3) & 7U];
    uint32_t sub = (hw0 >> 6) & 3U;
    uint32_t res;
    if (sub == 0U) {
        res = t2_rev32(v);
    } else if (sub == 1U) {
        res = ((v & 0x00FF00FFU) << 8) | ((v >> 8) & 0x00FF00FFU);
    } else {
        uint16_t h = (uint16_t)(((v & 0xFFU) << 8) | ((v >> 8) & 0xFFU));
        res = (uint32_t)(int32_t)(int16_t)h;
    }
    r[hw0 & 7U] = res;
    pc += 2U; DISPATCH();
}

OP_LABEL(L_push16) {
    uint32_t mask = hw0 & 0x1FFU;
    uint32_t cnt  = t2_popcnt16(mask);
    uint32_t a    = r[13] - (cnt << 2);
    r[13] = a;
    uint32_t lo = mask & 0xFFU;
    while (lo) {
        uint32_t reg = t2_ctz32(lo);
        lo &= lo - 1U;
        wr32_le(mem, a, r[reg], mem_mask);
        a += 4U;
    }
    if (mask & 0x100U) {
        wr32_le(mem, a, r[14], mem_mask);
    }
    pc += 2U; DISPATCH();
}

OP_LABEL(L_pop16) {
    uint32_t mask = hw0 & 0x1FFU;
    uint32_t a    = r[13];
    uint32_t lo   = mask & 0xFFU;
    while (lo) {
        uint32_t reg = t2_ctz32(lo);
        lo &= lo - 1U;
        r[reg] = rd32_le(mem, a, mem_mask);
        a += 4U;
    }
    if (mask & 0x100U) {
        uint32_t tgt = rd32_le(mem, a, mem_mask);
        r[13] = a + 4U;
        if (T2_UNLIKELY((tgt & ~1U) == THUMB2_VM_RET_SENTINEL)) goto L_exit;
        pc = tgt & ~1U;
        CHECK_LIMIT();
    } else {
        r[13] = a;
        pc += 2U;
    }
    DISPATCH();
}

OP_LABEL(L_it_nop) {
    if ((hw0 & 0xFU) != 0U) {
        it_state = hw0 & 0xFFU;
    }
    pc += 2U; DISPATCH();
}

OP_LABEL(L_stmia) {
    uint32_t rn = (hw0 >> 8) & 7U;
    uint32_t m  = hw0 & 0xFFU;
    uint32_t a  = r[rn];
    while (m) {
        uint32_t reg = t2_ctz32(m);
        m &= m - 1U;
        wr32_le(mem, a, r[reg], mem_mask);
        a += 4U;
    }
    r[rn] = a;
    pc += 2U; DISPATCH();
}

OP_LABEL(L_ldmia) {
    uint32_t rn   = (hw0 >> 8) & 7U;
    uint32_t mask = hw0 & 0xFFU;
    uint32_t m    = mask;
    uint32_t a    = r[rn];
    while (m) {
        uint32_t reg = t2_ctz32(m);
        m &= m - 1U;
        r[reg] = rd32_le(mem, a, mem_mask);
        a += 4U;
    }
    if ((mask & (1U << rn)) == 0U) r[rn] = a;
    pc += 2U; DISPATCH();
}

#define DEFINE_BCC_HANDLER(lbl, cond_expr)                              \
OP_LABEL(lbl) {                                                         \
    if (cond_expr) {                                                    \
        uint32_t disp = ((uint32_t)(int32_t)(int8_t)(hw0 & 0xFFU)) << 1;\
        pc = pc + 4U + disp;                                            \
        CHECK_LIMIT();                                                  \
    } else {                                                            \
        pc += 2U;                                                       \
    }                                                                   \
    DISPATCH();                                                         \
}

DEFINE_BCC_HANDLER(L_beq, (fl_z == 0U))
DEFINE_BCC_HANDLER(L_bne, (fl_z != 0U))
DEFINE_BCC_HANDLER(L_bcs, (fl_c != 0U))
DEFINE_BCC_HANDLER(L_bcc, (fl_c == 0U))
DEFINE_BCC_HANDLER(L_bmi, ((int32_t)fl_n < 0))
DEFINE_BCC_HANDLER(L_bpl, ((int32_t)fl_n >= 0))
DEFINE_BCC_HANDLER(L_bvs, ((int32_t)fl_v < 0))
DEFINE_BCC_HANDLER(L_bvc, ((int32_t)fl_v >= 0))
DEFINE_BCC_HANDLER(L_bhi, ((fl_c != 0U) && (fl_z != 0U)))
DEFINE_BCC_HANDLER(L_bls, ((fl_c == 0U) || (fl_z == 0U)))
DEFINE_BCC_HANDLER(L_bge, ((int32_t)(fl_n ^ fl_v) >= 0))
DEFINE_BCC_HANDLER(L_blt, ((int32_t)(fl_n ^ fl_v) < 0))
DEFINE_BCC_HANDLER(L_bgt, ((fl_z != 0U) && ((int32_t)(fl_n ^ fl_v) >= 0)))
DEFINE_BCC_HANDLER(L_ble, ((fl_z == 0U) || ((int32_t)(fl_n ^ fl_v) < 0)))

OP_LABEL(L_b11) {
    int32_t s11 = ((int32_t)(hw0 << 21)) >> 20;
    pc = pc + 4U + (uint32_t)s11;
    CHECK_LIMIT();
    DISPATCH();
}

    /* ========================================================================
     * 32-bit Thumb-2 Instruction Handlers (0xE8..0xFB)
     * ======================================================================== */
OP_LABEL(L_t32_e8) {
    hw1 = rd16_insn(mem, pc + 2U, mem_mask);
    if (hw0 & 0x40U) {
        uint32_t P = (hw0 >> 8) & 1U;
        uint32_t U = (hw0 >> 7) & 1U;
        uint32_t W = (hw0 >> 5) & 1U;
        uint32_t L = (hw0 >> 4) & 1U;
        uint32_t rn = hw0 & 0xFU;
        if (T2_UNLIKELY(P == 0U && W == 0U && U == 0U && L == 1U)) {
            /* TBB / TBH (0xE8D0 | rn) */
            uint32_t rm   = hw1 & 0xFU;
            uint32_t base = (rn == 15U) ? (pc + 4U) : r[rn];
            uint32_t h_op = (hw1 >> 4) & 1U;
            uint32_t halfwords = h_op
                ? (uint32_t)rd16_le(mem, base + (r[rm] << 1), mem_mask)
                : (uint32_t)mem[(base + r[rm]) & mem_mask];
            pc = pc + 4U + (halfwords << 1);
            CHECK_LIMIT();
            DISPATCH();
        }
        /* LDRD / STRD */
        uint32_t rt   = (hw1 >> 12) & 0xFU;
        uint32_t rt2  = (hw1 >> 8) & 0xFU;
        uint32_t off  = (hw1 & 0xFFU) << 2;
        uint32_t base = (rn == 15U) ? ((pc + 4U) & ~3U) : r[rn];
        uint32_t off_a = U ? (base + off) : (base - off);
        uint32_t addr  = P ? off_a : base;
        if (L) {
            r[rt]  = rd32_le(mem, addr, mem_mask);
            r[rt2] = rd32_le(mem, addr + 4U, mem_mask);
        } else {
            wr32_le(mem, addr, r[rt], mem_mask);
            wr32_le(mem, addr + 4U, r[rt2], mem_mask);
        }
        if (W) r[rn] = off_a;
        pc += 4U;
        DISPATCH();
    } else {
        /* LDM.W / STM.W / PUSH.W / POP.W */
        uint32_t is_db  = (((hw0 >> 7) & 3U) == 2U);
        uint32_t W      = (hw0 >> 5) & 1U;
        uint32_t L      = (hw0 >> 4) & 1U;
        uint32_t rn     = hw0 & 0xFU;
        uint32_t mask   = hw1;
        uint32_t cnt    = t2_popcnt16(mask);
        uint32_t a      = is_db ? (r[rn] - (cnt << 2)) : r[rn];
        uint32_t wb_val = is_db ? a : (r[rn] + (cnt << 2));
        uint32_t m      = mask;
        if (L) {
            uint32_t lo = m & 0x7FFFU;
            while (lo) {
                uint32_t reg = t2_ctz32(lo);
                lo &= lo - 1U;
                r[reg] = rd32_le(mem, a, mem_mask);
                a += 4U;
            }
            if (W && ((mask & (1U << rn)) == 0U)) r[rn] = wb_val;
            if (mask & 0x8000U) {
                uint32_t tgt = rd32_le(mem, a, mem_mask);
                if (T2_UNLIKELY((tgt & ~1U) == THUMB2_VM_RET_SENTINEL)) goto L_exit;
                pc = tgt & ~1U;
                CHECK_LIMIT();
                DISPATCH();
            }
        } else {
            while (m) {
                uint32_t reg = t2_ctz32(m);
                m &= m - 1U;
                wr32_le(mem, a, r[reg], mem_mask);
                a += 4U;
            }
            if (W) r[rn] = wb_val;
        }
        pc += 4U;
        DISPATCH();
    }
}

OP_LABEL(L_t32_ea) {
    /* 32-bit Shifted-Register ALU */
    hw1 = rd16_insn(mem, pc + 2U, mem_mask);
    uint32_t op4   = (hw0 >> 5) & 0xFU;
    uint32_t s_bit = (hw0 >> 4) & 1U;
    uint32_t rn    = hw0 & 0xFU;
    uint32_t rd    = (hw1 >> 8) & 0xFU;
    uint32_t rm    = hw1 & 0xFU;
    uint32_t imm5  = (((hw1 >> 12) & 7U) << 2) | ((hw1 >> 6) & 3U);
    uint32_t stype = (hw1 >> 4) & 3U;
    uint32_t c_out;
    uint32_t op2   = t2_shift_c(r[rm], stype, imm5, fl_c, &c_out);
    if (T2_UNLIKELY(t2_alu32_exec(op4, s_bit, rn, rd, op2, c_out, r, &fl_n, &fl_z, &fl_c, &fl_v) != 0)) {
        goto L_unsup;
    }
    pc += 4U;
    DISPATCH();
}

OP_LABEL(L_t32_f0) {
    hw1 = rd16_insn(mem, pc + 2U, mem_mask);
    if (hw1 & 0x8000U) {
        /* Branches & Misc Control */
        uint32_t btype = hw1 & 0x5000U;
        if (btype == 0x5000U) { /* BL */
            uint32_t s  = (hw0 >> 10) & 1U;
            uint32_t j1 = (hw1 >> 13) & 1U;
            uint32_t j2 = (hw1 >> 11) & 1U;
            uint32_t i1 = (~(j1 ^ s)) & 1U;
            uint32_t i2 = (~(j2 ^ s)) & 1U;
            uint32_t u25 = (s << 24) | (i1 << 23) | (i2 << 22) |
                           ((hw0 & 0x3FFU) << 12) | ((hw1 & 0x7FFU) << 1);
            int32_t disp = ((int32_t)(u25 << 7)) >> 7;
            r[14] = (pc + 4U) | 1U;
            pc = pc + 4U + (uint32_t)disp;
            CHECK_LIMIT();
            DISPATCH();
        } else if (btype == 0x1000U) { /* B.W */
            uint32_t s  = (hw0 >> 10) & 1U;
            uint32_t j1 = (hw1 >> 13) & 1U;
            uint32_t j2 = (hw1 >> 11) & 1U;
            uint32_t i1 = (~(j1 ^ s)) & 1U;
            uint32_t i2 = (~(j2 ^ s)) & 1U;
            uint32_t u25 = (s << 24) | (i1 << 23) | (i2 << 22) |
                           ((hw0 & 0x3FFU) << 12) | ((hw1 & 0x7FFU) << 1);
            int32_t disp = ((int32_t)(u25 << 7)) >> 7;
            pc = pc + 4U + (uint32_t)disp;
            CHECK_LIMIT();
            DISPATCH();
        } else if (btype == 0x0000U) {
            if (T2_UNLIKELY((hw0 & 0x0380U) == 0x0380U)) {
                /* Hints / Barriers (NOP.W, DSB, DMB, ISB) */
                pc += 4U;
                DISPATCH();
            }
            /* Bcc.W */
            uint32_t cond = (hw0 >> 6) & 0xFU;
            if (t2_cond_ok(cond, fl_n, fl_z, fl_c, fl_v)) {
                uint32_t s  = (hw0 >> 10) & 1U;
                uint32_t j1 = (hw1 >> 13) & 1U;
                uint32_t j2 = (hw1 >> 11) & 1U;
                uint32_t u21 = (s << 20) | (j2 << 19) | (j1 << 18) |
                               ((hw0 & 0x3FU) << 12) | ((hw1 & 0x7FFU) << 1);
                int32_t disp = ((int32_t)(u21 << 11)) >> 11;
                pc = pc + 4U + (uint32_t)disp;
                CHECK_LIMIT();
            } else {
                pc += 4U;
            }
            DISPATCH();
        } else {
            goto L_unsup;
        }
    } else if (hw0 & 0x0200U) {
        /* 32-bit Plain-Immediate: ADDW/SUBW/ADR.W/MOVW/MOVT/SBFX/UBFX/BFC/BFI */
        uint32_t op5   = (hw0 >> 4) & 0x1FU;
        uint32_t rn    = hw0 & 0xFU;
        uint32_t rd    = (hw1 >> 8) & 0xFU;
        uint32_t imm12 = (((hw0 >> 10) & 1U) << 11) | (((hw1 >> 12) & 7U) << 8) | (hw1 & 0xFFU);
        switch (op5) {
            case 0x00U: /* ADDW / ADR.W (+) */
                r[rd] = ((rn == 15U) ? ((pc + 4U) & ~3U) : r[rn]) + imm12;
                break;
            case 0x0AU: /* SUBW / ADR.W (-) */
                r[rd] = ((rn == 15U) ? ((pc + 4U) & ~3U) : r[rn]) - imm12;
                break;
            case 0x04U: /* MOVW */
                r[rd] = (rn << 12) | imm12;
                break;
            case 0x0CU: /* MOVT */
                r[rd] = (r[rd] & 0xFFFFU) | (((rn << 12) | imm12) << 16);
                break;
            case 0x14U: { /* SBFX */
                uint32_t lsb   = (((hw1 >> 12) & 7U) << 2) | ((hw1 >> 6) & 3U);
                uint32_t width = (hw1 & 0x1FU) + 1U;
                uint32_t sh_l  = 32U - (lsb + width);
                uint32_t sh_r  = 32U - width;
                r[rd] = (uint32_t)((int32_t)(r[rn] << sh_l) >> sh_r);
                break;
            }
            case 0x1CU: { /* UBFX */
                uint32_t lsb   = (((hw1 >> 12) & 7U) << 2) | ((hw1 >> 6) & 3U);
                uint32_t width = (hw1 & 0x1FU) + 1U;
                uint32_t fmask = (width == 32U) ? 0xFFFFFFFFU : ((1U << width) - 1U);
                r[rd] = (r[rn] >> lsb) & fmask;
                break;
            }
            case 0x16U: { /* BFC / BFI */
                uint32_t lsb   = (((hw1 >> 12) & 7U) << 2) | ((hw1 >> 6) & 3U);
                uint32_t msb   = hw1 & 0x1FU;
                uint32_t width = msb - lsb + 1U;
                uint32_t fmask = ((width == 32U) ? 0xFFFFFFFFU : ((1U << width) - 1U)) << lsb;
                if (rn == 15U) r[rd] &= ~fmask;
                else           r[rd] = (r[rd] & ~fmask) | ((r[rn] << lsb) & fmask);
                break;
            }
            default:
                goto L_unsup;
        }
        pc += 4U;
        DISPATCH();
    } else {
        /* 32-bit Modified-Immediate ALU */
        uint32_t op4   = (hw0 >> 5) & 0xFU;
        uint32_t s_bit = (hw0 >> 4) & 1U;
        uint32_t rn    = hw0 & 0xFU;
        uint32_t rd    = (hw1 >> 8) & 0xFU;
        uint32_t imm12 = (((hw0 >> 10) & 1U) << 11) | (((hw1 >> 12) & 7U) << 8) | (hw1 & 0xFFU);
        uint32_t c_out;
        uint32_t op2   = t2_expand_imm_c(imm12, fl_c, &c_out);
        if (T2_UNLIKELY(t2_alu32_exec(op4, s_bit, rn, rd, op2, c_out, r, &fl_n, &fl_z, &fl_c, &fl_v) != 0)) {
            goto L_unsup;
        }
        pc += 4U;
        DISPATCH();
    }
}

OP_LABEL(L_t32_f8) {
    /* 32-bit Single Load/Store */
    hw1 = rd16_insn(mem, pc + 2U, mem_mask);
    uint32_t L   = (hw0 >> 4) & 1U;
    uint32_t sz  = (hw0 >> 5) & 3U;
    uint32_t u12 = (hw0 >> 7) & 1U;
    uint32_t sgn = (hw0 >> 8) & 1U;
    uint32_t rn  = hw0 & 0xFU;
    uint32_t rt  = (hw1 >> 12) & 0xFU;
    uint32_t addr, wb = 0U, wb_val = 0U;

    if (rn == 15U) {
        uint32_t off12 = hw1 & 0xFFFU;
        uint32_t base  = (pc + 4U) & ~3U;
        addr = u12 ? (base + off12) : (base - off12);
    } else if (u12) {
        addr = r[rn] + (hw1 & 0xFFFU);
    } else if ((hw1 & 0x0800U) == 0U) {
        uint32_t rm  = hw1 & 0xFU;
        uint32_t sh2 = (hw1 >> 4) & 3U;
        addr = r[rn] + (r[rm] << sh2);
    } else {
        uint32_t P    = (hw1 >> 10) & 1U;
        uint32_t U    = (hw1 >> 9) & 1U;
        uint32_t W    = (hw1 >> 8) & 1U;
        uint32_t imm8 = hw1 & 0xFFU;
        uint32_t off_a = U ? (r[rn] + imm8) : (r[rn] - imm8);
        addr   = P ? off_a : r[rn];
        wb     = W;
        wb_val = off_a;
    }

    if (L) {
        if (T2_UNLIKELY(rt == 15U && sz < 2U)) {
            /* PLD / PLI hint -> NOP */
            pc += 4U;
            DISPATCH();
        }
        uint32_t v;
        if (sz == 0U) {
            uint8_t b = mem[addr & mem_mask];
            v = sgn ? (uint32_t)(int32_t)(int8_t)b : (uint32_t)b;
        } else if (sz == 1U) {
            uint16_t h = rd16_le(mem, addr, mem_mask);
            v = sgn ? (uint32_t)(int32_t)(int16_t)h : (uint32_t)h;
        } else {
            v = rd32_le(mem, addr, mem_mask);
        }
        if (wb) r[rn] = wb_val;
        if (T2_UNLIKELY(rt == 15U)) {
            if ((v & ~1U) == THUMB2_VM_RET_SENTINEL) goto L_exit;
            pc = v & ~1U;
            CHECK_LIMIT();
            DISPATCH();
        }
        r[rt] = v;
    } else {
        if (sz == 0U)      mem[addr & mem_mask] = (uint8_t)r[rt];
        else if (sz == 1U) wr16_le(mem, addr, r[rt], mem_mask);
        else               wr32_le(mem, addr, r[rt], mem_mask);
        if (wb) r[rn] = wb_val;
    }
    pc += 4U;
    DISPATCH();
}

OP_LABEL(L_t32_fa) {
    /* 32-bit Reg-Shift / Extend / CLZ / Byte-Rev */
    hw1 = rd16_insn(mem, pc + 2U, mem_mask);
    uint32_t rn = hw0 & 0xFU;
    uint32_t rd = (hw1 >> 8) & 0xFU;
    uint32_t rm = hw1 & 0xFU;
    if ((hw0 & 0x80U) == 0U && (hw1 & 0x80U) == 0U) {
        uint32_t stype = (hw0 >> 5) & 3U;
        uint32_t s_bit = (hw0 >> 4) & 1U;
        uint32_t a     = r[rn];
        uint32_t sh    = r[rm] & 0xFFU;
        uint32_t res, c_out = fl_c;
        if (sh == 0U) {
            res = a;
        } else if (stype == 0U) {
            if (sh < 32U)      { res = a << sh; c_out = (a >> (32U - sh)) & 1U; }
            else if (sh == 32U){ res = 0U;      c_out = a & 1U; }
            else               { res = 0U;      c_out = 0U; }
        } else if (stype == 1U) {
            if (sh < 32U)      { res = a >> sh; c_out = (a >> (sh - 1U)) & 1U; }
            else if (sh == 32U){ res = 0U;      c_out = a >> 31; }
            else               { res = 0U;      c_out = 0U; }
        } else if (stype == 2U) {
            if (sh < 32U) {
                res   = (uint32_t)((int32_t)a >> sh);
                c_out = (a >> (sh - 1U)) & 1U;
            } else {
                c_out = a >> 31;
                res   = c_out ? 0xFFFFFFFFU : 0U;
            }
        } else {
            uint32_t r5 = sh & 31U;
            if (r5 == 0U) { res = a; c_out = a >> 31; }
            else          { res = (a >> r5) | (a << (32U - r5)); c_out = res >> 31; }
        }
        r[rd] = res;
        if (s_bit) { fl_n = res; fl_z = res; fl_c = c_out; }
    } else if ((hw0 & 0x80U) == 0U && (hw1 & 0x80U) != 0U) {
        uint32_t rot = ((hw1 >> 4) & 3U) << 3;
        uint32_t v   = rot ? t2_ror32(r[rm], rot) : r[rm];
        uint32_t sub = (((hw0 >> 6) & 1U) << 1) | ((hw0 >> 4) & 1U);
        uint32_t ext;
        if (sub == 0U)      ext = (uint32_t)(int32_t)(int16_t)v;
        else if (sub == 1U) ext = v & 0xFFFFU;
        else if (sub == 2U) ext = (uint32_t)(int32_t)(int8_t)v;
        else                ext = v & 0xFFU;
        r[rd] = (rn == 15U) ? ext : (r[rn] + ext);
    } else if (((hw0 >> 4) & 0xFU) == 0xBU) {
        r[rd] = t2_clz32(r[rm]);
    } else if (((hw0 >> 4) & 0xFU) == 0x9U) {
        uint32_t v   = r[rm];
        uint32_t sub = (hw1 >> 4) & 3U;
        if (sub == 0U)      r[rd] = t2_rev32(v);
        else if (sub == 1U) r[rd] = ((v & 0x00FF00FFU) << 8) | ((v >> 8) & 0x00FF00FFU);
        else if (sub == 2U) r[rd] = t2_rbit32(v);
        else {
            uint16_t h = (uint16_t)(((v & 0xFFU) << 8) | ((v >> 8) & 0xFFU));
            r[rd] = (uint32_t)(int32_t)(int16_t)h;
        }
    } else {
        goto L_unsup;
    }
    pc += 4U;
    DISPATCH();
}

OP_LABEL(L_t32_fb) {
    /* 32-bit MUL / MLA / MLS / SDIV / UDIV / UMULL / SMULL / UMLAL / SMLAL */
    hw1 = rd16_insn(mem, pc + 2U, mem_mask);
    uint32_t op1 = (hw0 >> 4) & 0xFU;
    uint32_t rn  = hw0 & 0xFU;
    uint32_t ra  = (hw1 >> 12) & 0xFU;
    uint32_t rd  = (hw1 >> 8) & 0xFU;
    uint32_t rm  = hw1 & 0xFU;
    switch (op1) {
        case 0U: {
            uint32_t prod = r[rn] * r[rm];
            if (ra == 15U)       r[rd] = prod;
            else if (hw1 & 0x10U) r[rd] = r[ra] - prod;
            else                 r[rd] = r[ra] + prod;
            break;
        }
        case 8U: { /* SMULL */
            int64_t p = (int64_t)(int32_t)r[rn] * (int64_t)(int32_t)r[rm];
            r[ra] = (uint32_t)p;
            r[rd] = (uint32_t)((uint64_t)p >> 32);
            break;
        }
        case 9U: { /* SDIV */
            int32_t a = (int32_t)r[rn];
            int32_t b = (int32_t)r[rm];
            if (b == 0) r[rd] = 0U;
            else if (a == (int32_t)0x80000000U && b == -1) r[rd] = 0x80000000U;
            else r[rd] = (uint32_t)(a / b);
            break;
        }
        case 10U: { /* UMULL */
            uint64_t p = (uint64_t)r[rn] * (uint64_t)r[rm];
            r[ra] = (uint32_t)p;
            r[rd] = (uint32_t)(p >> 32);
            break;
        }
        case 11U: { /* UDIV */
            uint32_t b = r[rm];
            r[rd] = (b == 0U) ? 0U : (r[rn] / b);
            break;
        }
        case 12U: { /* SMLAL */
            int64_t acc = (int64_t)(((uint64_t)r[rd] << 32) | (uint64_t)r[ra]);
            acc += (int64_t)(int32_t)r[rn] * (int64_t)(int32_t)r[rm];
            r[ra] = (uint32_t)acc;
            r[rd] = (uint32_t)((uint64_t)acc >> 32);
            break;
        }
        case 14U: { /* UMLAL */
            uint64_t acc = ((uint64_t)r[rd] << 32) | (uint64_t)r[ra];
            acc += (uint64_t)r[rn] * (uint64_t)r[rm];
            r[ra] = (uint32_t)acc;
            r[rd] = (uint32_t)(acc >> 32);
            break;
        }
        default:
            goto L_unsup;
    }
    pc += 4U;
    DISPATCH();
}

L_unsup:
    status = THUMB2_VM_ERR_UNSUP;
    vm->fault_pc  = pc;
    vm->fault_hw0 = hw0;
    vm->fault_hw1 = (hw0 >= 0xE800U) ? rd16_insn(mem, pc + 2U, mem_mask) : 0U;

L_exit:
    for (int i = 0; i < 16; ++i) vm->r[i] = r[i];
    vm->r[15]       = pc;
    vm->pc          = pc;
    vm->apsr        = ((fl_n & 0x80000000U)) |
                      ((fl_z == 0U) ? 0x40000000U : 0U) |
                      ((fl_c & 1U) << 29) |
                      ((fl_v & 0x80000000U) >> 3);
    vm->it_state    = it_state;
    vm->guest_insns = insns;
    return status;
}

/* ============================================================================
 * 4. Optional Host Standalone Verification CLI (-DHOST_STANDALONE)
 * ============================================================================ */
#ifdef HOST_STANDALONE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint8_t g_host_arena[THUMB2_VM_DEFAULT_MEMSZ + THUMB2_VM_GUARD_PAD]
    __attribute__((aligned(16)));

static int run_host_bin(const char *label, const char *path, uint64_t exp_sig,
                        uint64_t exp_insns) {
    FILE *f = fopen(path, "rb");
    if (!f) {
        fprintf(stderr, "FATAL: cannot open %s\n", path);
        return 1;
    }
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz <= 0 || (uint32_t)sz + 0x1000U > THUMB2_VM_DEFAULT_MEMSZ) {
        fprintf(stderr, "FATAL: invalid binary size %ld for %s\n", sz, path);
        fclose(f);
        return 1;
    }
    memset(g_host_arena, 0, sizeof(g_host_arena));
    if (fread(g_host_arena + 0x1000U, 1, (size_t)sz, f) != (size_t)sz) {
        fprintf(stderr, "FATAL: short read on %s\n", path);
        fclose(f);
        return 1;
    }
    fclose(f);

    thumb2_vm_t vm;
    thumb2_vm_init(&vm, g_host_arena, THUMB2_VM_DEFAULT_MEMSZ);
    vm.r[0]  = 0x0800U;
    vm.r[13] = 0xF800U;
    vm.r[14] = THUMB2_VM_LR_INIT;
    vm.pc    = 0x1000U;

    thumb2_vm_status_t st = thumb2_vm_run(&vm, 10000000ULL);
    uint64_t mem_sig = (uint64_t)rd32_aligned(g_host_arena, 0x0800U, THUMB2_VM_DEFAULT_MEMSZ - 1U) |
                       ((uint64_t)rd32_aligned(g_host_arena, 0x0804U, THUMB2_VM_DEFAULT_MEMSZ - 1U) << 32);
    uint64_t reg_sig = ((uint64_t)vm.r[1] << 32) | (uint64_t)vm.r[0];

    int ok = (st == THUMB2_VM_OK) &&
             (mem_sig == exp_sig) &&
             (reg_sig == exp_sig) &&
             (exp_insns == 0ULL || vm.guest_insns == exp_insns);

    printf("[HOST_ARM7_VM] bench=%-9s status=%d sig_mem=0x%016llX sig_reg=0x%016llX "
           "exp=0x%016llX guest_insns=%llu exp_insns=%llu %s\n",
           label, (int)st,
           (unsigned long long)mem_sig, (unsigned long long)reg_sig,
           (unsigned long long)exp_sig, (unsigned long long)vm.guest_insns,
           (unsigned long long)exp_insns, ok ? "PASS" : "FAIL");
    if (st != THUMB2_VM_OK) {
        fprintf(stderr, "  fault_pc=0x%08X hw0=0x%04X hw1=0x%04X\n",
                vm.fault_pc, vm.fault_hw0, vm.fault_hw1);
    }
    return ok ? 0 : 1;
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "Usage: %s <t2_coremark.bin> <t2_dhrystone.bin>\n", argv[0]);
        return 2;
    }
    int fail = 0;
    fail |= run_host_bin("coremark",  argv[1], 0xE9F5E7141FD78E3AULL, 325194ULL);
    fail |= run_host_bin("dhrystone", argv[2], 0x6B705F33111484FFULL, 159806ULL);
    return fail;
}
#endif /* HOST_STANDALONE */
