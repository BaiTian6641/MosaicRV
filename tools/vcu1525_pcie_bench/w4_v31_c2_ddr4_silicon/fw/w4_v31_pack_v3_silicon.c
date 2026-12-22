/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * w4_v31_pack_v3_silicon.c -- Bare-Metal Real-Silicon Verification Suite for
 * W4 Chimera-Omni v3.1 (All 14 Certified Pack v3 Packs + Real 16 KiB Millicode
 * ROM FP80 FSIN/FPATAN 0-ULP + Back-to-Back I08 46a84965 Fix + SMC32 JIT).
 *
 * Designed for direct execution on Xilinx VCU1525 (xcvu9p_0) + 4 GiB C2 DDR4!
 * Outputs live structured telemetry over 16550A UART (0x1000_0000, shift=2)
 * AND writes a machine-readable result digest table at 0x8010_0000.
 * ============================================================================ */

#include <stdint.h>
#include <stddef.h>

#include "millicode_abi.h"
#include "millicode_v31_rom.h"
#include "packs_v3_bundle.h"

extern void write_tohost_and_halt(uint64_t code);

/* Guest trampoline context matching w4_silicon_start.S exact offsets */
typedef struct {
    uint64_t guest_pc;      /* +0x00 */
    uint64_t scfg_chimera;  /* +0x08 */
    uint64_t use_ext_e;     /* +0x10 */
    uint64_t cyc_start;     /* +0x18 */
    uint64_t cyc_end;       /* +0x20 */
    uint64_t ins_start;     /* +0x28 */
    uint64_t ins_end;       /* +0x30 */
    uint64_t stat_start;    /* +0x38 */
    uint64_t stat_end;      /* +0x40 */
    uint64_t mcause;        /* +0x48 */
    uint64_t mepc;          /* +0x50 */
    uint64_t mtval;         /* +0x58 */
    uint64_t seed_e[8];     /* +0x60..+0x98 */
    uint64_t dump_e[8];     /* +0xA0..+0xD8 */
    uint64_t gpr[32];       /* +0xE0..+0x1D8 */
} guest_ctx_t;

extern void run_guest_umode_asm(guest_ctx_t *ctx);

/* Scratch memory map in C2 DDR4 (strictly disjoint from ELF @ 0x8000_0000..0x800F_FFFF) */
#define RES_TABLE_PA     0x80100000ULL
#define FP_DATA_PA       0x80224000ULL
#define GUEST_CODE_PA    0x80240000ULL
#define UEXIT_HDL_PA     0x80244000ULL
#define TRAMP_PA         0x80245000ULL
#define SMT_T1_CODE_PA   0x80248000ULL
#define GUEST_DATA_PA    0x80250000ULL
#define NATIVE_STACK_PA  0x80278000ULL
#define MILLI_ROM_PA     0x80280000ULL
#define X87_RES_PA       0x80290000ULL

/* CSR helpers */
#define CSR_WRITE(csr_num, val) do { \
    uint64_t _v = (uint64_t)(val); \
    __asm__ volatile("csrw " #csr_num ", %0" :: "r"(_v) : "memory"); \
} while (0)

#define CSR_READ(csr_num) ({ \
    uint64_t _r; \
    __asm__ volatile("csrr %0, " #csr_num : "=r"(_r)); \
    _r; \
})

static inline void fence_rw(void) { __asm__ volatile("fence rw, rw" ::: "memory"); }
static inline void fence_i(void)  { __asm__ volatile("fence.i" ::: "memory"); }
static inline void cbo_flush_line(uint64_t pa) {
    register uint64_t a0 __asm__("a0") = pa;
    __asm__ volatile(".word 0x0025200F" :: "r"(a0) : "memory");
}
static void flush_range(uint64_t base, uint32_t bytes) {
    fence_rw();
    for (uint64_t p = base & ~63ULL; p < base + bytes; p += 64ULL) cbo_flush_line(p);
    fence_rw();
}

/* UART 16550A (0x1000_0000, reg-shift=2) */
static inline void uart_putc(char c) {
    volatile uint32_t *thr = (volatile uint32_t *)0x10000000ULL;
    volatile uint32_t *lsr = (volatile uint32_t *)0x10000014ULL;
    while (((*lsr) & 0x20U) == 0U) { }
    *thr = (uint32_t)(uint8_t)c;
}
static void uart_puts(const char *s) { while (*s) uart_putc(*s++); }
static void uart_puthex64(uint64_t v) {
    static const char h[] = "0123456789abcdef";
    uart_puts("0x");
    for (int i = 60; i >= 0; i -= 4) uart_putc(h[(v >> i) & 0xFU]);
}
static void uart_putu64(uint64_t v) {
    char buf[24];
    int n = 0;
    if (v == 0) { uart_putc('0'); return; }
    while (v > 0) { buf[n++] = (char)('0' + (v % 10ULL)); v /= 10ULL; }
    while (n > 0) uart_putc(buf[--n]);
}

/* Zero-stdlib memcpy/memset */
static void mem_zero(void *dst, size_t n) {
    uint8_t *p = (uint8_t *)dst;
    for (size_t i = 0; i < n; ++i) p[i] = 0;
}
static void mem_copy(void *dst, const void *src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    for (size_t i = 0; i < n; ++i) d[i] = s[i];
}
static inline void wr64(uint64_t pa, uint64_t v) { *(volatile uint64_t *)pa = v; }
static inline uint64_t rd64(uint64_t pa)         { return *(volatile uint64_t *)pa; }
static inline void wr32(uint64_t pa, uint32_t v) { *(volatile uint32_t *)pa = v; }
static inline void wr16(uint64_t pa, uint16_t v) { *(volatile uint16_t *)pa = v; }
static inline uint16_t rd16(uint64_t pa)         { return *(volatile uint16_t *)pa; }

/* Pack v3 CSR Loader (identical to tb_w4_v31_pack_v3_bench.cpp) */
static const pack_v3_header_t *load_pack_v3(uint32_t pack_id) {
    const pack_v3_bundle_entry_t *ent = NULL;
    for (uint32_t i = 0; i < PACK_V3_COUNT; ++i) {
        if (kPackV3Bundle[i].pack_id == pack_id) { ent = &kPackV3Bundle[i]; break; }
    }
    if (!ent || !PackV3VerifyBlob(ent->data, ent->size_bytes)) return NULL;
    const pack_v3_header_t *h = (const pack_v3_header_t *)ent->data;
    /* Disable SMT bit 6 while loading tables */
    CSR_WRITE(0x5C8, ((uint64_t)h->v31_cfg) & ~(1ULL << 6));
    const pack_v3_cmd_t *cmds = (const pack_v3_cmd_t *)(ent->data + PACK_V3_HEADER_SIZE_U32);
    for (uint32_t i = 0; i < h->cmd_count; ++i) {
        CSR_WRITE(0x5C9, cmds[i].data0);
        CSR_WRITE(0x5CA, cmds[i].cmd);
        if ((cmds[i].cmd & 0xFULL) == 7ULL) {
            __asm__ volatile("nop; nop" ::: "memory");
        }
    }
    const pack_v3_hook_t *hooks = (const pack_v3_hook_t *)(
        ent->data + PACK_V3_HEADER_SIZE_U32 + (size_t)h->cmd_count * 16U);
    for (uint32_t i = 0; i < h->hook_count; ++i) {
        CSR_WRITE(0x7CA, hooks[i].target_pc);
        CSR_WRITE(0x7C8, hooks[i].mask_match);
        CSR_WRITE(0x7C9, hooks[i].ctrl);
    }
    CSR_WRITE(0x5C8, (uint64_t)h->v31_cfg);
    fence_rw();
    return h;
}

static void reset_chimera_state(void) {
    CSR_WRITE(0x5C0, 0ULL);
    CSR_WRITE(0x5C8, 0ULL);
    fence_rw();
    fence_i();
}

/* Result tracking */
typedef struct {
    uint64_t pass;
    uint64_t digest;
    uint64_t cold_cyc;
    uint64_t warm_cyc;
    uint64_t ins;
    uint64_t extra;
} test_rec_t;

static uint32_t g_pass = 0;
static uint32_t g_fail = 0;
static uint32_t g_rec_idx = 0;

static void record_test(const char *name, int ok, uint64_t digest,
                        uint64_t cold_cyc, uint64_t warm_cyc, uint64_t ins, uint64_t extra) {
    volatile test_rec_t *tbl = (volatile test_rec_t *)(RES_TABLE_PA + 64ULL);
    if (g_rec_idx < 32U) {
        tbl[g_rec_idx].pass     = ok ? 1ULL : 0ULL;
        tbl[g_rec_idx].digest   = digest;
        tbl[g_rec_idx].cold_cyc = cold_cyc;
        tbl[g_rec_idx].warm_cyc = warm_cyc;
        tbl[g_rec_idx].ins      = ins;
        tbl[g_rec_idx].extra    = extra;
        g_rec_idx++;
    }
    if (ok) g_pass++; else g_fail++;
    uart_puts(ok ? "[PASS] " : "[FAIL] ");
    uart_puts(name);
    uart_puts(" dig="); uart_puthex64(digest);
    uart_puts(" cyc="); uart_putu64(cold_cyc);
    if (warm_cyc) { uart_puts("/"); uart_putu64(warm_cyc); }
    uart_puts(" ins="); uart_putu64(ins);
    if (extra) { uart_puts(" ext="); uart_putu64(extra); }
    uart_puts("\n");
}

/* Guest ISA encoding helpers */
#define A64_ADD_R(d,n,m)   (0x8B000000U | ((m)<<16) | ((n)<<5) | (d))
#define A64_ADD_I(d,n,i)   (0x91000000U | (((i)&0xFFFU)<<10) | ((n)<<5) | (d))
#define A64_MUL(d,n,m)     (0x9B007C00U | ((m)<<16) | ((n)<<5) | (d))
#define A64_CMP_I(n,i)     (0xF100001FU | (((i)&0xFFFU)<<10) | ((n)<<5))
#define A64_STP_0(t1,t2,n) (0xA9000000U | ((t2)<<10) | ((n)<<5) | (t1))
#define A64_LDP_0(t1,t2,n) (0xA9400000U | ((t2)<<10) | ((n)<<5) | (t1))
#define A64_STR_W(t,n,i4)  (0xB9000000U | (((i4)&0xFFFU)<<10) | ((n)<<5) | (t))
#define A64_LDR_W(t,n,i4)  (0xB9400000U | (((i4)&0xFFFU)<<10) | ((n)<<5) | (t))
#define A64_LDR_X_S3(t,n,m)(0xF8607800U | ((m)<<16) | ((n)<<5) | (t))
#define A64_BL(b)          (0x94000000U | (((uint32_t)((int32_t)(b) >> 2)) & 0x03FFFFFFU))
#define A64_BCOND(c,b)     (0x54000000U | ((((uint32_t)((int32_t)(b) >> 2)) & 0x7FFFFU) << 5) | ((c)&0xFU))
#define A64_RET(n)         (0xD65F0000U | ((n)<<5))
#define A64_ISB()          (0xD5033FDFU)
#define A64_SVC()          (0xD4000001U)

#define X64_MODRM(m,r,rm)  ((uint8_t)((((m)&3U)<<6) | (((r)&7U)<<3) | ((rm)&7U)))
#define X64_SIB(s,i,b)     ((uint8_t)((((s)&3U)<<6) | (((i)&7U)<<3) | ((b)&7U)))

#define T16_MOVS_I(d,i8)   ((uint16_t)(0x2000U | ((d)<<8) | ((i8)&0xFFU)))
#define T16_CMP_I(n,i8)    ((uint16_t)(0x2800U | ((n)<<8) | ((i8)&0xFFU)))
#define T16_ADDS_I(d,i8)   ((uint16_t)(0x3000U | ((d)<<8) | ((i8)&0xFFU)))
#define T16_ADDS_R(d,n,m)  ((uint16_t)(0x1800U | ((m)<<6) | ((n)<<3) | (d)))
#define T16_EORS(d,m)      ((uint16_t)(0x4040U | ((m)<<3) | (d)))
#define T16_MULS(d,m)      ((uint16_t)(0x4340U | ((m)<<3) | (d)))
#define T16_LDR_RR(t,n,m)  ((uint16_t)(0x5800U | ((m)<<6) | ((n)<<3) | (t)))
#define T16_STR_SP(t,i8)   ((uint16_t)(0x9000U | ((t)<<8) | ((i8)&0xFFU)))
#define T16_LDR_SP(t,i8)   ((uint16_t)(0x9800U | ((t)<<8) | ((i8)&0xFFU)))
#define T16_BNE(hw)        ((uint16_t)(0xD100U | (uint8_t)(int8_t)(hw)))
#define T16_MOV_SP_R7()    ((uint16_t)0x46BDU)
#define T16_SVC()          ((uint16_t)0xDF00U)

#define LA_ADD_D(d,j,k)    (0x00108000U | ((k)<<10) | ((j)<<5) | (d))
#define LA_MUL_D(d,j,k)    (0x001D8000U | ((k)<<10) | ((j)<<5) | (d))
#define LA_ADDI_D(d,j,i)   (0x02C00000U | (((uint32_t)(i)&0xFFFU)<<10) | ((j)<<5) | (d))
#define LA_LD_D(d,j,i)     (0x28C00000U | (((uint32_t)(i)&0xFFFU)<<10) | ((j)<<5) | (d))
#define LA_ST_D(d,j,i)     (0x29C00000U | (((uint32_t)(i)&0xFFFU)<<10) | ((j)<<5) | (d))
#define LA_LDX_D(d,j,k)    (0x380C0000U | ((k)<<10) | ((j)<<5) | (d))
#define LA_BNE(j,d,b)      (0x5C000000U | ((((uint32_t)((int32_t)(b)>>2))&0xFFFFU)<<10) | ((j)<<5) | (d))
#define LA_SYSCALL()       (0x002B0000U)

#define MIPS_DADDIU(rt,rs,i) ((0x19U<<26) | ((rs)<<21) | ((rt)<<16) | (uint16_t)(int16_t)(i))
#define MIPS_DADDU(rd,rs,rt) (((rs)<<21) | ((rt)<<16) | ((rd)<<11) | 0x2DU)
#define MIPS_LD(rt,rs,i)     ((0x37U<<26) | ((rs)<<21) | ((rt)<<16) | (uint16_t)(int16_t)(i))
#define MIPS_SD(rt,rs,i)     ((0x3FU<<26) | ((rs)<<21) | ((rt)<<16) | (uint16_t)(int16_t)(i))
#define MIPS_BNE(rs,rt,w)    ((0x05U<<26) | ((rs)<<21) | ((rt)<<16) | (uint16_t)(int16_t)(w))
#define MIPS_SYSCALL()       (0x0000000CU)

#define LUA_ABC(op,a,b,c)  (((op)&0x7FU) | (((a)&0xFFU)<<7) | (((b)&0xFFU)<<16) | ((uint32_t)(uint8_t)(int8_t)(c)<<24))
#define LUA_ABX(op,a,sbx)  (((op)&0x7FU) | (((a)&0xFFU)<<7) | ((uint32_t)(uint16_t)(int16_t)(sbx)<<16))
#define G4_U32(b0,b1,b2,b3) ((uint32_t)(b0) | ((uint32_t)(b1)<<8) | ((uint32_t)(b2)<<16) | ((uint32_t)(b3)<<24))

/* RV64 machine word encoders for dynamic trampolines & RV32/CustomExt/SMT streams */
static inline uint32_t rv_r(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return (f7<<25) | (rs2<<20) | (rs1<<15) | (f3<<12) | (rd<<7) | op;
}
static inline uint32_t rv_i(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return (((uint32_t)imm & 0xFFFU)<<20) | (rs1<<15) | (f3<<12) | (rd<<7) | op;
}
static inline uint32_t rv_s(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
    uint32_t u = (uint32_t)imm & 0xFFFU;
    return ((u>>5)<<25) | (rs2<<20) | (rs1<<15) | (f3<<12) | ((u&0x1FU)<<7) | op;
}
static inline uint32_t rv_b(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t f3) {
    uint32_t u = (uint32_t)off;
    return (((u>>12)&1U)<<31) | (((u>>5)&0x3FU)<<25) | (rs2<<20) | (rs1<<15) |
           (f3<<12) | (((u>>1)&0xFU)<<8) | (((u>>11)&1U)<<7) | 0x63U;
}
static inline uint32_t rv_u(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFU)<<12) | (rd<<7) | op;
}
static void emit_li32(uint64_t *pc, uint32_t rd, uint32_t val) {
    uint32_t hi = (val + 0x800U) >> 12;
    int32_t lo = (int32_t)(val - (hi << 12));
    if (hi) { wr32(*pc, rv_u(hi, rd, 0x37)); *pc += 4; if (lo) { wr32(*pc, rv_i(lo, rd, 0, rd, 0x13)); *pc += 4; } }
    else    { wr32(*pc, rv_i(lo, 0, 0, rd, 0x13)); *pc += 4; }
    if (val & 0x80000000U) {
        wr32(*pc, rv_i(32, rd, 1, rd, 0x13)); *pc += 4;
        wr32(*pc, rv_i(32, rd, 5, rd, 0x13)); *pc += 4;
    }
}

/* ============================================================================
 * [0] Verify CRC-32C + 1-bit tamper rejection of all 14 Pack v3 blobs
 * ============================================================================ */
static void test_pack_crc32c(void) {
    static uint8_t tmp[4096];
    uint32_t ok_cnt = 0;
    for (uint32_t i = 0; i < PACK_V3_COUNT; ++i) {
        const pack_v3_bundle_entry_t *e = &kPackV3Bundle[i];
        int valid = PackV3VerifyBlob(e->data, e->size_bytes);
        int tamper_ok = 0;
        if (e->size_bytes > 0U && e->size_bytes <= sizeof(tmp)) {
            mem_copy(tmp, e->data, e->size_bytes);
            tmp[e->size_bytes - 1U] ^= 0x01U;
            tamper_ok = (PackV3VerifyBlob(tmp, e->size_bytes) == 0);
        }
        if (valid && tamper_ok) ok_cnt++;
    }
    record_test("00_crc32c_14packs", (ok_cnt == 14U), ok_cnt, 0, 0, 0, PACK_V3_COUNT);
}

/* ============================================================================
 * [1] aarch64_v3: CSA AGU + Atomic 2-uop STP/LDP + L1-UOC + 32-Epoch SMC JIT
 * ============================================================================ */
static void test_aarch64(void) {
    /* 1A: Kernel Cold + Warm */
    for (uint64_t i = 0; i < 64; ++i) wr64(GUEST_DATA_PA + i * 8ULL, 100ULL + i * 7ULL);
    uint64_t pc = GUEST_CODE_PA;
    uint64_t loop_pc = pc;
    wr32(pc, A64_LDR_X_S3(4, 6, 2)); pc += 4;
    wr32(pc, A64_ADD_R(0, 0, 4));    pc += 4;
    wr32(pc, A64_MUL(5, 2, 4));      pc += 4;
    wr32(pc, A64_ADD_R(1, 1, 5));    pc += 4;
    wr32(pc, A64_ADD_I(2, 2, 1));    pc += 4;
    wr32(pc, A64_CMP_I(2, 64));      pc += 4;
    wr32(pc, A64_BCOND(1, (int32_t)(loop_pc - pc))); pc += 4;
    wr32(pc, A64_STP_0(0, 1, 7));    pc += 4;
    wr32(pc, A64_LDP_0(4, 5, 7));    pc += 4;
    wr32(pc, A64_SVC());             pc += 4;
    fence_rw(); fence_i();

    const pack_v3_header_t *h = load_pack_v3(PACK_V3_ID_AARCH64_V3);
    guest_ctx_t c0, c1;
    mem_zero(&c0, sizeof(c0));
    c0.guest_pc = GUEST_CODE_PA; c0.scfg_chimera = h->scfg_chimera; c0.use_ext_e = 1;
    c0.seed_e[3] = 64; c0.seed_e[6] = GUEST_DATA_PA; c0.seed_e[7] = GUEST_DATA_PA + 512ULL;
    run_guest_umode_asm(&c0);

    mem_zero(&c1, sizeof(c1));
    c1.guest_pc = GUEST_CODE_PA; c1.scfg_chimera = h->scfg_chimera; c1.use_ext_e = 1;
    c1.seed_e[3] = 64; c1.seed_e[6] = GUEST_DATA_PA; c1.seed_e[7] = GUEST_DATA_PA + 512ULL;
    run_guest_umode_asm(&c1);
    reset_chimera_state();

    uint64_t exp0 = 0, exp1 = 0;
    for (uint64_t i = 0; i < 64; ++i) { uint64_t v = 100ULL + i * 7ULL; exp0 += v; exp1 += i * v; }
    uint64_t warm_uoc = (((c1.stat_end >> 48) - (c1.stat_start >> 48)) & 0xFFFFULL);
    int ok = (c0.mcause == 8 && c1.mcause == 8 &&
              c0.dump_e[0] == exp0 && c0.dump_e[1] == exp1 &&
              c0.dump_e[4] == exp0 && c0.dump_e[5] == exp1 &&
              c1.dump_e[0] == exp0 && c1.dump_e[1] == exp1 && warm_uoc > 0);
    record_test("01a_aarch64_v3_csa_ldp", ok, c0.dump_e[0] ^ c0.dump_e[1],
                c0.cyc_end - c0.cyc_start, c1.cyc_end - c1.cyc_start,
                c0.ins_end - c0.ins_start, warm_uoc);

    /* 1B: 32-Epoch SMC JIT */
    uint64_t jit_fn = GUEST_CODE_PA + 0x200ULL;
    wr32(jit_fn + 0, A64_ADD_I(0, 0, 1));
    wr32(jit_fn + 4, A64_RET(14));
    uint64_t exp_sum = 0;
    for (uint32_t k = 0; k < 32U; ++k) {
        uint32_t imm = k + 3U;
        wr32(GUEST_DATA_PA + k * 4ULL, A64_ADD_I(0, 0, imm));
        exp_sum += imm;
    }
    pc = GUEST_CODE_PA;
    loop_pc = pc;
    wr32(pc, A64_LDR_W(2, 6, 0)); pc += 4;
    wr32(pc, A64_STR_W(2, 7, 0)); pc += 4;
    wr32(pc, A64_ISB());          pc += 4;
    wr32(pc, A64_BL((int32_t)(jit_fn - pc))); pc += 4;
    wr32(pc, A64_ADD_I(6, 6, 4)); pc += 4;
    wr32(pc, A64_ADD_I(1, 1, 1)); pc += 4;
    wr32(pc, A64_CMP_I(1, 32));   pc += 4;
    wr32(pc, A64_BCOND(1, (int32_t)(loop_pc - pc))); pc += 4;
    wr32(pc, A64_SVC());          pc += 4;
    fence_rw(); fence_i();

    h = load_pack_v3(PACK_V3_ID_AARCH64_V3);
    mem_zero(&c0, sizeof(c0));
    c0.guest_pc = GUEST_CODE_PA; c0.scfg_chimera = h->scfg_chimera; c0.use_ext_e = 1;
    c0.seed_e[6] = GUEST_DATA_PA; c0.seed_e[7] = jit_fn;
    run_guest_umode_asm(&c0);
    reset_chimera_state();
    record_test("01b_aarch64_v3_smc32", (c0.mcause == 8 && c0.dump_e[0] == exp_sum),
                c0.dump_e[0], c0.cyc_end - c0.cyc_start, 0, c0.ins_end - c0.ins_start, 32);
}

/* ============================================================================
 * [2] x86_64_v3: CF+SPAZO + SIB CSA AGU + 64B Straddle + 0x66 + SMC32 JIT
 * ============================================================================ */
static void test_x86_64(void) {
    /* 2A: Kernel Cold + Warm */
    wr64(GUEST_DATA_PA + 56ULL, 0x5566778899AABBCCULL);
    uint8_t *code = (uint8_t *)GUEST_CODE_PA;
    size_t n = 0;
    code[n++] = 0x01; code[n++] = X64_MODRM(3, 2, 0);
    code[n++] = 0xFF; code[n++] = X64_MODRM(3, 0, 1);
    code[n++] = 0x11; code[n++] = X64_MODRM(3, 2, 0);
    code[n++] = 0xF9;
    code[n++] = 0x75; code[n++] = 5;
    code[n++] = 0x83; code[n++] = X64_MODRM(3, 0, 0); code[n++] = 99;
    code[n++] = 0x11; code[n++] = X64_MODRM(3, 1, 0);
    code[n++] = 0x8B; code[n++] = X64_MODRM(1, 2, 4); code[n++] = X64_SIB(3, 3, 4); code[n++] = 16;
    while ((n & 63U) != 61U) code[n++] = 0x90;
    code[n++] = 0x81; code[n++] = X64_MODRM(3, 0, 0); code[n++] = 0x20; code[n++] = 0x01; code[n++] = 0x00;
    code[n++] = 0x66; code[n++] = 0x05; code[n++] = 0x10; code[n++] = 0x00;
    size_t loop_off = n;
    code[n++] = 0x83; code[n++] = X64_MODRM(3, 0, 1); code[n++] = 3;
    code[n++] = 0xFF; code[n++] = X64_MODRM(3, 1, 7);
    int8_t rel = (int8_t)((int)loop_off - (int)n);
    code[n++] = 0x75; code[n++] = (uint8_t)rel;
    code[n++] = 0x0F; code[n++] = 0x05;
    fence_rw(); fence_i();

    const pack_v3_header_t *h = load_pack_v3(PACK_V3_ID_X86_64_V3);
    guest_ctx_t c0, c1;
    mem_zero(&c0, sizeof(c0));
    c0.guest_pc = GUEST_CODE_PA; c0.scfg_chimera = h->scfg_chimera; c0.use_ext_e = 1;
    c0.seed_e[0] = ~0ULL; c0.seed_e[1] = 0; c0.seed_e[2] = 1; c0.seed_e[3] = 5;
    c0.seed_e[4] = GUEST_DATA_PA; c0.seed_e[7] = 32;
    run_guest_umode_asm(&c0);

    mem_zero(&c1, sizeof(c1));
    c1.guest_pc = GUEST_CODE_PA; c1.scfg_chimera = h->scfg_chimera; c1.use_ext_e = 1;
    c1.seed_e[0] = ~0ULL; c1.seed_e[1] = 0; c1.seed_e[2] = 1; c1.seed_e[3] = 5;
    c1.seed_e[4] = GUEST_DATA_PA; c1.seed_e[7] = 32;
    run_guest_umode_asm(&c1);
    reset_chimera_state();

    uint64_t warm_uoc = (((c1.stat_end >> 48) - (c1.stat_start >> 48)) & 0xFFFFULL);
    int ok = (c0.mcause == 8 && c1.mcause == 8 &&
              c0.dump_e[0] == 0x134ULL && c0.dump_e[1] == 97ULL &&
              c0.dump_e[2] == 0x5566778899AABBCCULL &&
              c1.dump_e[0] == 0x134ULL && c1.dump_e[1] == 97ULL && warm_uoc > 0);
    record_test("02a_x86_64_v3_cf_sib", ok, c0.dump_e[0] ^ c0.dump_e[1] ^ c0.dump_e[2],
                c0.cyc_end - c0.cyc_start, c1.cyc_end - c1.cyc_start,
                c0.ins_end - c0.ins_start, warm_uoc);

    /* 2B: 32-Epoch Var-Len SMC JIT */
    uint64_t jit_fn = GUEST_CODE_PA + 0x200ULL;
    uint8_t *jf = (uint8_t *)jit_fn;
    jf[0] = 0x83; jf[1] = X64_MODRM(3, 0, 0); jf[2] = 1; jf[3] = 0x90; jf[4] = 0xC3;
    uint64_t exp_sum = 0;
    for (uint32_t k = 0; k < 32U; ++k) {
        uint8_t imm = (uint8_t)(k + 5U);
        uint32_t w = ((k & 1U) == 0U) ? G4_U32(0x83, X64_MODRM(3, 0, 0), imm, 0x90)
                                      : G4_U32(0x04, 0x00, 0x00, imm);
        wr64(GUEST_DATA_PA + k * 8ULL, w);
        exp_sum += imm;
    }
    n = 0;
    loop_off = n;
    code[n++] = 0x8A; code[n++] = X64_MODRM(1, 2, 6); code[n++] = 0;
    code[n++] = 0x89; code[n++] = X64_MODRM(0, 2, 7); code[n++] = 0;
    code[n++] = 0x0F; code[n++] = 0xAE;
    int16_t call_rel = (int16_t)(jit_fn - (GUEST_CODE_PA + n));
    code[n++] = 0xE8; code[n++] = 0x00;
    code[n++] = (uint8_t)(call_rel & 0xFF); code[n++] = (uint8_t)((call_rel >> 8) & 0xFF);
    code[n++] = 0x83; code[n++] = X64_MODRM(3, 0, 6); code[n++] = 8;
    code[n++] = 0xFF; code[n++] = X64_MODRM(3, 1, 1);
    int8_t back_rel = (int8_t)((int)loop_off - (int)n);
    code[n++] = 0x75; code[n++] = (uint8_t)back_rel;
    code[n++] = 0x0F; code[n++] = 0x05;
    fence_rw(); fence_i();

    h = load_pack_v3(PACK_V3_ID_X86_64_V3);
    mem_zero(&c0, sizeof(c0));
    c0.guest_pc = GUEST_CODE_PA; c0.scfg_chimera = h->scfg_chimera; c0.use_ext_e = 1;
    c0.seed_e[1] = 32; c0.seed_e[6] = GUEST_DATA_PA; c0.seed_e[7] = jit_fn;
    run_guest_umode_asm(&c0);
    reset_chimera_state();
    record_test("02b_x86_64_v3_smc32", (c0.mcause == 8 && c0.dump_e[0] == exp_sum),
                c0.dump_e[0], c0.cyc_end - c0.cyc_start, 0, c0.ins_end - c0.ins_start, 32);
}

/* ============================================================================
 * [3] thumb2_v3: FIXED16 + SP-rel + CSA AGU + L1-UOC
 * ============================================================================ */
static void test_thumb2(void) {
    for (uint32_t i = 0; i < 32U; ++i) wr32(GUEST_DATA_PA + i * 4ULL, 10U + i * 3U);
    uint64_t pc = GUEST_CODE_PA;
    wr16(pc, T16_MOV_SP_R7()); pc += 2;
    uint64_t loop_pc = pc;
    wr16(pc, T16_LDR_RR(2, 5, 1)); pc += 2;
    wr16(pc, T16_ADDS_R(0, 0, 2)); pc += 2;
    wr16(pc, T16_STR_SP(0, 0));    pc += 2;
    wr16(pc, T16_LDR_SP(3, 0));    pc += 2;
    wr16(pc, T16_EORS(3, 2));      pc += 2;
    wr16(pc, T16_ADDS_I(1, 4));    pc += 2;
    wr16(pc, T16_CMP_I(1, 128));   pc += 2;
    wr16(pc, T16_BNE((int8_t)(((int64_t)loop_pc - (int64_t)pc) / 2))); pc += 2;
    wr16(pc, T16_MOVS_I(4, 7));    pc += 2;
    wr16(pc, T16_MULS(4, 3));      pc += 2;
    wr16(pc, T16_SVC());           pc += 2;
    fence_rw(); fence_i();

    const pack_v3_header_t *h = load_pack_v3(PACK_V3_ID_THUMB2_V3);
    guest_ctx_t c0, c1;
    mem_zero(&c0, sizeof(c0));
    c0.guest_pc = GUEST_CODE_PA; c0.scfg_chimera = h->scfg_chimera; c0.use_ext_e = 1;
    c0.seed_e[5] = GUEST_DATA_PA; c0.seed_e[6] = 128; c0.seed_e[7] = GUEST_DATA_PA + 256ULL;
    run_guest_umode_asm(&c0);
    mem_zero(&c1, sizeof(c1));
    c1.guest_pc = GUEST_CODE_PA; c1.scfg_chimera = h->scfg_chimera; c1.use_ext_e = 1;
    c1.seed_e[5] = GUEST_DATA_PA; c1.seed_e[6] = 128; c1.seed_e[7] = GUEST_DATA_PA + 256ULL;
    run_guest_umode_asm(&c1);
    reset_chimera_state();

    uint64_t exp0 = 0, exp3 = 0;
    for (uint32_t i = 0; i < 32U; ++i) { uint64_t v = 10U + i * 3U; exp0 += v; exp3 = exp0 ^ v; }
    uint64_t exp4 = exp3 * 7ULL;
    uint64_t warm_uoc = (((c1.stat_end >> 48) - (c1.stat_start >> 48)) & 0xFFFFULL);
    int ok = (c0.mcause == 8 && c1.mcause == 8 && c0.dump_e[0] == exp0 &&
              c0.dump_e[3] == exp3 && c0.dump_e[4] == exp4 && c1.dump_e[4] == exp4 && warm_uoc > 0);
    record_test("03_thumb2_v3_f16", ok, c0.dump_e[0] ^ c0.dump_e[4],
                c0.cyc_end - c0.cyc_start, c1.cyc_end - c1.cyc_start,
                c0.ins_end - c0.ins_start, warm_uoc);
}

/* ============================================================================
 * [4] wasm2_v3: Stack-RAT + Back-to-Back I08 (NO NOPs -> Proves 46a84965 Fix!)
 *               + Negative I08 OOB Containment (mcause == 5!)
 * ============================================================================ */
static void test_wasm2(void) {
    uint8_t *code = (uint8_t *)GUEST_CODE_PA;
    size_t n = 0;
    size_t loop_off = n;
    code[n++] = 0x20; code[n++] = 10;
    code[n++] = 0x20; code[n++] = 12;
    code[n++] = 0x41; code[n++] = 3;
    code[n++] = 0x6C;
    code[n++] = 0x6A;
    code[n++] = 0x21; code[n++] = 10;
    code[n++] = 0x20; code[n++] = 12;
    code[n++] = 0x41; code[n++] = 1;
    code[n++] = 0x6B;
    code[n++] = 0x21; code[n++] = 12;
    code[n++] = 0x20; code[n++] = 12;
    int8_t rel = (int8_t)((int)loop_off - (int)n);
    code[n++] = 0x0D; code[n++] = (uint8_t)rel;
    /* BACK-TO-BACK I08 WITHOUT NOPs: directly proves 46a84965 33-bit imm_agu fix on real silicon! */
    code[n++] = 0x41; code[n++] = 0;
    code[n++] = 0x20; code[n++] = 10;
    code[n++] = 0x36; code[n++] = 0x02; code[n++] = 16;
    code[n++] = 0x28; code[n++] = 0x02; code[n++] = 16;
    code[n++] = 0x21; code[n++] = 11;
    code[n++] = 0x00;
    wr32(GUEST_DATA_PA + 16ULL, 0U);
    fence_rw(); fence_i();

    const pack_v3_header_t *h = load_pack_v3(PACK_V3_ID_WASM2_V3);
    CSR_WRITE(0x5C2, GUEST_DATA_PA);
    CSR_WRITE(0x5C3, 4096ULL);
    guest_ctx_t c0, c1;
    mem_zero(&c0, sizeof(c0));
    c0.guest_pc = GUEST_CODE_PA; c0.scfg_chimera = h->scfg_chimera;
    c0.gpr[12] = 16;
    run_guest_umode_asm(&c0);

    /* Reset SRAT, zero I08 slot, run warm pass */
    CSR_WRITE(0x5C9, 0ULL);
    CSR_WRITE(0x5CA, 11ULL);
    wr32(GUEST_DATA_PA + 16ULL, 0U);
    fence_rw();
    mem_zero(&c1, sizeof(c1));
    c1.guest_pc = GUEST_CODE_PA; c1.scfg_chimera = h->scfg_chimera;
    c1.gpr[12] = 16;
    run_guest_umode_asm(&c1);
    reset_chimera_state();

    int ok_pos = (c0.mcause == 8 && c1.mcause == 8 &&
                  c0.gpr[10] == 408ULL && c0.gpr[11] == 408ULL &&
                  c1.gpr[10] == 408ULL && c1.gpr[11] == 408ULL);
    record_test("04a_wasm2_b2b_i08_fix", ok_pos, c0.gpr[11],
                c0.cyc_end - c0.cyc_start, c1.cyc_end - c1.cyc_start,
                c0.ins_end - c0.ins_start, 0);

    /* Negative I08 OOB containment: addr=64 + off=16 = 80 >= limit=64 -> mcause == 5! */
    code[0] = 0x41; code[1] = 64; code[2] = 0x28; code[3] = 0x02; code[4] = 16; code[5] = 0x00;
    fence_rw(); fence_i();
    h = load_pack_v3(PACK_V3_ID_WASM2_V3);
    CSR_WRITE(0x5C2, GUEST_DATA_PA);
    CSR_WRITE(0x5C3, 64ULL);
    mem_zero(&c0, sizeof(c0));
    c0.guest_pc = GUEST_CODE_PA; c0.scfg_chimera = h->scfg_chimera;
    run_guest_umode_asm(&c0);
    reset_chimera_state();
    record_test("04b_wasm2_i08_oob_mc5", (c0.mcause == 5ULL), c0.mcause,
                c0.cyc_end - c0.cyc_start, 0, c0.ins_end - c0.ins_start, 0);
}

/* ============================================================================
 * [5] x86_32_wow64_x87_v1: addr32 + FP80 + MMX 0xFFFF + 16 KiB Millicode ROM!
 * ============================================================================ */
static void test_x86_32_wow64_x87_millicode(void) {
    /* Copy real certified 16 KiB Millicode ROM into DDR4 @ MILLI_ROM_PA */
    mem_copy((void *)MILLI_ROM_PA, kMillicodeV31Rom, MILLICODE_V31_ROM_SIZE_BYTES);
    fence_rw(); fence_i();

    /* Live on-core self-CRC32C check via MILLI_ID_VERIFY_CRC32C */
    register uint64_t a0_r __asm__("a0") = MILLI_ROM_PA;
    register uint64_t a1_r __asm__("a1") = 0;
    uint64_t crc_entry = MILLI_ROM_PA + MILLICODE_JUMP_TABLE_OFF + 4ULL * MILLI_ID_VERIFY_CRC32C;
    __asm__ volatile("jalr ra, %2, 0" : "+r"(a0_r), "+r"(a1_r) : "r"(crc_entry)
                     : "ra", "t0", "t1", "t2", "t3", "t4", "t5", "t6", "a2", "a3", "a4", "a5", "a6", "a7", "memory");
    uint64_t rom_crc_ok  = a0_r;
    uint64_t rom_crc_val = a1_r & 0xFFFFFFFFULL;

    /* FP80 test constants */
    wr64(FP_DATA_PA + 0,   0xE000000000000000ULL); wr64(FP_DATA_PA + 8,   0x4000ULL);
    wr64(FP_DATA_PA + 16,  0xA000000000000000ULL); wr64(FP_DATA_PA + 24,  0x3FFFULL);
    wr64(FP_DATA_PA + 32,  0xC000000000000000ULL); wr64(FP_DATA_PA + 40,  0x4000ULL);
    wr64(FP_DATA_PA + 48,  0xE000000000000000ULL); wr64(FP_DATA_PA + 56,  0x4001ULL);
    wr64(FP_DATA_PA + 64,  0x9000000000000000ULL); wr64(FP_DATA_PA + 72,  0x4002ULL);
    wr64(FP_DATA_PA + 80,  0xC000000000000000ULL); wr64(FP_DATA_PA + 88,  0x3FFFULL);
    wr64(FP_DATA_PA + 96,  0x8000000000000000ULL); wr64(FP_DATA_PA + 104, 0x4001ULL);
    wr64(FP_DATA_PA + 112, 0xCAFEBABE12345678ULL);
    wr64(FP_DATA_PA + 120, 0x860A91C16B9B2C23ULL); wr64(FP_DATA_PA + 128, 0x3FFEULL); /* pi/6 */
    wr64(FP_DATA_PA + 136, 0x8000000000000000ULL); wr64(FP_DATA_PA + 144, 0x3FFFULL); /* 1.0  */
    wr64(GUEST_DATA_PA + 16ULL, 0x1122334455667788ULL);
    wr64(GUEST_DATA_PA + 24ULL, 0ULL);

    /* U-mode trampolines for FSIN & FPATAN -> real 16 KiB Millicode ROM -> CHIMERA.RET */
    uint64_t tramp_fsin   = TRAMP_PA + 0x00ULL;
    uint64_t tramp_fpatan = TRAMP_PA + 0x40ULL;
    uint64_t fsin_out     = X87_RES_PA + 0x80ULL;
    uint64_t fpatan_out   = X87_RES_PA + 0xC0ULL;
    mem_zero((void *)X87_RES_PA, 256);

    uint64_t tp = tramp_fsin;
    emit_li32(&tp, 12, (uint32_t)fsin_out);
    emit_li32(&tp, 30, (uint32_t)(MILLI_ROM_PA + MILLICODE_JUMP_TABLE_OFF + 4U * MILLI_ID_FSIN));
    wr32(tp, rv_i(0, 30, 0, 1, 0x67)); tp += 4;
    wr32(tp, rv_r(0x01, 0, 0, 0, 0, 0x0B)); tp += 4; /* CHIMERA.RET */

    tp = tramp_fpatan;
    emit_li32(&tp, 14, (uint32_t)fpatan_out);
    emit_li32(&tp, 30, (uint32_t)(MILLI_ROM_PA + MILLICODE_JUMP_TABLE_OFF + 4U * MILLI_ID_FPATAN));
    wr32(tp, rv_i(0, 30, 0, 1, 0x67)); tp += 4;
    wr32(tp, rv_r(0x01, 0, 0, 0, 0, 0x0B)); tp += 4; /* CHIMERA.RET */

    uint8_t *code = (uint8_t *)GUEST_CODE_PA;
    size_t n = 0;
    #define PG4(a,b,c,d) do { code[n++]=(a); code[n++]=(b); code[n++]=(c); code[n++]=(d); } while(0)
    #define PG2(a,b)     do { code[n++]=(a); code[n++]=(b); } while(0)
    PG4(0x5D, 38, 5, 0);
    PG4(0x67, 0x8B, (6U << 4) | 7U, 16);
    PG4(0x67, 0x89, (6U << 4) | 7U, 24);
    PG4(0x50, 10, 0, 0);   PG4(0x50, 11, 0, 8);   PG4(0x52, 0, 10, 11);
    PG4(0x50, 10, 0, 16);  PG4(0x50, 11, 0, 24);  PG4(0x52, 1, 10, 11);
    PG4(0x53, 2, 0, 1);
    PG4(0x50, 10, 0, 32);  PG4(0x50, 11, 0, 40);  PG4(0x52, 0, 10, 11);
    PG4(0x50, 10, 0, 48);  PG4(0x50, 11, 0, 56);  PG4(0x52, 1, 10, 11);
    PG4(0x54, 3, 0, 1);
    PG4(0x50, 10, 0, 0);   PG4(0x50, 11, 0, 8);   PG4(0x52, 4, 10, 11);
    PG4(0x50, 10, 0, 16);  PG4(0x50, 11, 0, 24);  PG4(0x52, 5, 10, 11);
    PG4(0x53, 4, 4, 5);    PG4(0x55, 4, 0, 1);
    PG4(0x50, 10, 0, 64);  PG4(0x50, 11, 0, 72);  PG4(0x52, 5, 10, 11); PG4(0x56, 5, 5, 0);
    PG4(0x50, 10, 0, 80);  PG4(0x50, 11, 0, 88);  PG4(0x52, 6, 10, 11);
    PG4(0x50, 10, 0, 96);  PG4(0x50, 11, 0, 104); PG4(0x52, 0, 10, 11);
    PG4(0x57, 6, 6, 0);
    PG4(0x58, 15, 6, 0);
    PG4(0x50, 10, 0, 112); PG4(0x5C, 7, 10, 0);
    PG4(0x51, 0, 7,  0);
    PG4(0x51, 0, 15, 8);
    PG4(0x5B, 0, 4,  16);
    PG4(0x5B, 0, 7,  18);
    PG4(0x50, 10, 0, 120); PG4(0x50, 11, 0, 128); PG2(0xD9, 0xFE); /* x87 FSIN */
    PG4(0x50, 10, 0, 136); PG4(0x50, 11, 0, 144);
    PG4(0x50, 12, 0, 136); PG4(0x50, 13, 0, 144); PG2(0xD9, 0xF3); /* x87 FPATAN */
    PG4(0x51, 0, 2, 24);
    PG2(0x0F, 0x05);
    #undef PG4
    #undef PG2
    fence_rw(); fence_i();

    const pack_v3_header_t *h = load_pack_v3(PACK_V3_ID_X86_32_WOW64_X87_V1);
    guest_ctx_t c0;
    mem_zero(&c0, sizeof(c0));
    c0.guest_pc = GUEST_CODE_PA; c0.scfg_chimera = h->scfg_chimera;
    c0.gpr[2]  = 0x0000000022223330ULL;
    c0.gpr[5]  = NATIVE_STACK_PA;
    c0.gpr[6]  = 0xDEADBEEF00000000ULL | GUEST_DATA_PA;
    c0.gpr[8]  = FP_DATA_PA;
    c0.gpr[20] = tramp_fsin;
    c0.gpr[21] = tramp_fpatan;
    c0.gpr[25] = X87_RES_PA;
    run_guest_umode_asm(&c0);
    reset_chimera_state();

    uint64_t fsin_m  = rd64(fsin_out + 0);
    uint64_t fsin_se = rd64(fsin_out + 8);
    uint64_t fpat_m  = rd64(fpatan_out + 0);
    uint64_t fpat_se = rd64(fpatan_out + 8);
    uint64_t fsin_ulp = (fsin_m >= 0x8000000000000000ULL) ? (fsin_m - 0x8000000000000000ULL) : (0x8000000000000000ULL - fsin_m);
    uint64_t fpat_ulp = (fpat_m >= 0xC90FDAA22168C235ULL) ? (fpat_m - 0xC90FDAA22168C235ULL) : (0xC90FDAA22168C235ULL - fpat_m);

    int ok = (c0.mcause == 8 && rom_crc_ok == 0 && rom_crc_val == MILLICODE_V31_ROM_CRC32C &&
              rd64(X87_RES_PA + 0) == 0x1122334455667788ULL &&
              rd64(GUEST_DATA_PA + 24ULL) == 0x1122334455667788ULL &&
              rd64(X87_RES_PA + 8) == 24ULL &&
              rd16(X87_RES_PA + 16) == 0x4003U &&
              rd16(X87_RES_PA + 18) == 0xFFFFU &&
              rd64(X87_RES_PA + 24) == 0x0000000022223330ULL &&
              fsin_se == 0x3FFEULL && fsin_ulp == 0ULL &&
              fpat_se == 0x3FFEULL && fpat_ulp == 0ULL);
    record_test("05_wow64_fp80_milli0ulp", ok, fsin_m ^ fpat_m ^ rd64(X87_RES_PA + 0),
                c0.cyc_end - c0.cyc_start, 0, c0.ins_end - c0.ins_start, fsin_ulp | (fpat_ulp << 8));
}

/* ============================================================================
 * [6..9] Ecosystem Packs: loongarch64_v1, mips64el_v1, rv32gc_compat, smt
 * ============================================================================ */
static void test_ecosystem_packs(void) {
    /* [6] loongarch64_v1 */
    for (uint64_t i = 0; i < 32; ++i) wr64(GUEST_DATA_PA + i * 8ULL, 10ULL + i * 5ULL);
    uint64_t pc = GUEST_CODE_PA, loop_pc = pc;
    wr32(pc, LA_LDX_D(13, 14, 11)); pc += 4;
    wr32(pc, LA_ADD_D(10, 10, 13)); pc += 4;
    wr32(pc, LA_ADDI_D(11, 11, 8)); pc += 4;
    wr32(pc, LA_BNE(11, 12, (int32_t)(loop_pc - pc))); pc += 4;
    wr32(pc, LA_ADDI_D(13, 0, 3));  pc += 4;
    wr32(pc, LA_MUL_D(11, 10, 13)); pc += 4;
    wr32(pc, LA_ST_D(11, 15, 0));   pc += 4;
    wr32(pc, LA_LD_D(12, 15, 0));   pc += 4;
    wr32(pc, LA_SYSCALL());         pc += 4;
    fence_rw(); fence_i();
    const pack_v3_header_t *h = load_pack_v3(PACK_V3_ID_LOONGARCH64_V1);
    guest_ctx_t c;
    mem_zero(&c, sizeof(c));
    c.guest_pc = GUEST_CODE_PA; c.scfg_chimera = h->scfg_chimera;
    c.gpr[12] = 256; c.gpr[14] = GUEST_DATA_PA; c.gpr[15] = GUEST_DATA_PA + 512ULL;
    run_guest_umode_asm(&c);
    reset_chimera_state();
    uint64_t exp_la = 0; for (uint64_t i = 0; i < 32; ++i) exp_la += 10ULL + i * 5ULL;
    uint64_t uoc_la = ((c.stat_end >> 48) - (c.stat_start >> 48)) & 0xFFFFULL;
    record_test("06_loongarch64_v1", (c.mcause == 8 && c.gpr[10] == exp_la && c.gpr[12] == exp_la * 3ULL && uoc_la > 0),
                c.gpr[12], c.cyc_end - c.cyc_start, 0, c.ins_end - c.ins_start, uoc_la);

    /* [7] mips64el_v1 (defer_ctrl delay slot) */
    pc = GUEST_CODE_PA;
    wr32(pc, MIPS_BNE(11, 0, 3));       pc += 4;
    wr32(pc, MIPS_DADDIU(12, 12, 100)); pc += 4;
    wr32(pc, MIPS_DADDIU(13, 13, 999)); pc += 4;
    wr32(pc, MIPS_DADDIU(10, 10, 7));   pc += 4;
    wr32(pc, MIPS_DADDU(15, 15, 10));   pc += 4;
    wr32(pc, MIPS_DADDIU(11, 11, -1));  pc += 4;
    wr32(pc, MIPS_BNE(11, 0, -3));      pc += 4;
    wr32(pc, MIPS_DADDIU(12, 12, 1));   pc += 4;
    wr32(pc, MIPS_SD(15, 14, 0));       pc += 4;
    wr32(pc, MIPS_LD(16, 14, 0));       pc += 4;
    wr32(pc, MIPS_SYSCALL());           pc += 4;
    fence_rw(); fence_i();
    h = load_pack_v3(PACK_V3_ID_MIPS64EL_V1);
    mem_zero(&c, sizeof(c));
    c.guest_pc = GUEST_CODE_PA; c.scfg_chimera = h->scfg_chimera;
    c.gpr[11] = 8; c.gpr[14] = GUEST_DATA_PA;
    run_guest_umode_asm(&c);
    reset_chimera_state();
    record_test("07_mips64el_v1_dslot", (c.mcause == 8 && c.gpr[10] == 56ULL && c.gpr[12] == 108ULL && c.gpr[13] == 0ULL && c.gpr[16] == 252ULL),
                (c.gpr[12] << 16) | c.gpr[16], c.cyc_end - c.cyc_start, 0, c.ins_end - c.ins_start, c.gpr[12]);

    /* [8] rv32gc_compat */
    pc = GUEST_CODE_PA;
    wr32(pc, rv_r(0x00, 11, 10, 0, 10, 0x33)); pc += 4;
    wr32(pc, rv_s(0, 10, 14, 2, 0x23));        pc += 4;
    wr32(pc, rv_i(0, 14, 2, 15, 0x03));        pc += 4;
    loop_pc = pc;
    wr32(pc, rv_i(5, 13, 0, 13, 0x13));        pc += 4;
    wr32(pc, rv_i(-1, 12, 0, 12, 0x13));       pc += 4;
    wr32(pc, rv_b((int32_t)(loop_pc - pc), 0, 12, 1)); pc += 4;
    wr32(pc, rv_r(0x01, 13, 13, 0, 16, 0x33)); pc += 4;
    wr32(pc, 0x00000073U);                     pc += 4;
    fence_rw(); fence_i();
    h = load_pack_v3(PACK_V3_ID_RV32GC_COMPAT);
    mem_zero(&c, sizeof(c));
    c.guest_pc = GUEST_CODE_PA; c.scfg_chimera = h->scfg_chimera;
    c.gpr[10] = 0x7FFFFFFFULL; c.gpr[11] = 1; c.gpr[12] = 16; c.gpr[14] = GUEST_DATA_PA;
    run_guest_umode_asm(&c);
    reset_chimera_state();
    uint64_t uoc_rv32 = ((c.stat_end >> 48) - (c.stat_start >> 48)) & 0xFFFFULL;
    record_test("08_rv32gc_compat", (c.mcause == 8 && c.gpr[10] == 0xFFFFFFFF80000000ULL && c.gpr[15] == 0xFFFFFFFF80000000ULL && c.gpr[16] == 6400ULL && uoc_rv32 > 0),
                c.gpr[10] ^ c.gpr[16], c.cyc_end - c.cyc_start, 0, c.ins_end - c.ins_start, uoc_rv32);

    /* [9] rva23_smt_coexec (Track A + Track B concurrent 4+4 SMT) */
    pc = SMT_T1_CODE_PA;
    for (int i = 0; i < 16; ++i) {
        wr32(pc, rv_i(5, 20, 0, 20, 0x13));  pc += 4;
        wr32(pc, rv_r(0x00, 20, 21, 0, 21, 0x33)); pc += 4;
    }
    flush_range(SMT_T1_CODE_PA, 192U);
    fence_i();
    h = load_pack_v3(PACK_V3_ID_RVA23_SMT_COEXEC);
    CSR_WRITE(0x5C0, h->scfg_chimera);
    fence_rw();
    uint64_t smt_x10, smt_x11, smt_x20, smt_x21;
    uint64_t s_cyc0, s_cyc1, s_ins0, s_ins1;
    uint64_t smt_cmd = 10ULL | (1ULL << 4) | (32ULL << 8);
    __asm__ volatile(
        "li x10, 0\n\t"
        "li x11, 0\n\t"
        "li x20, 0\n\t"
        "li x21, 0\n\t"
        "csrr %[c0], mcycle\n\t"
        "csrr %[i0], minstret\n\t"
        "csrw 0x5C9, %[t1pc]\n\t"
        "csrw 0x5CA, %[cmd]\n\t"
        ".rept 16\n\t"
        "addi x10, x10, 3\n\t"
        "add  x11, x11, x10\n\t"
        ".endr\n\t"
        ".rept 96\n\t"
        "nop\n\t"
        ".endr\n\t"
        "li t0, 1\n\t"
        "csrw 0x5C8, t0\n\t"
        "csrr %[c1], mcycle\n\t"
        "csrr %[i1], minstret\n\t"
        "mv %[r10], x10\n\t"
        "mv %[r11], x11\n\t"
        "mv %[r20], x20\n\t"
        "mv %[r21], x21\n\t"
        : [c0]"=&r"(s_cyc0), [c1]"=&r"(s_cyc1), [i0]"=&r"(s_ins0), [i1]"=&r"(s_ins1),
          [r10]"=&r"(smt_x10), [r11]"=&r"(smt_x11), [r20]"=&r"(smt_x20), [r21]"=&r"(smt_x21)
        : [t1pc]"r"(SMT_T1_CODE_PA), [cmd]"r"(smt_cmd)
        : "x10", "x11", "x20", "x21", "t0", "memory"
    );
    reset_chimera_state();
    record_test("09_rva23_smt_coexec", (smt_x10 == 48ULL && smt_x11 == 408ULL && smt_x20 == 80ULL && smt_x21 == 680ULL),
                (smt_x11 << 16) | smt_x21, s_cyc1 - s_cyc0, 0, s_ins1 - s_ins0, 0);
}

/* ============================================================================
 * [10..13] Stack/RegVM Bytecodes + TAG_GUARD_EQ -> 4-cycle CHIMERA.UEXIT
 * ============================================================================ */
static void run_stack_bc(const char *name, uint32_t pack_id, uint8_t mode_key,
                         const uint8_t *bc, size_t bc_len, uint64_t uexit_off, uint64_t exp_sum) {
    mem_copy((void *)GUEST_CODE_PA, bc, bc_len);
    /* U-mode 4-cycle CHIMERA.UEXIT handler */
    uint64_t uh = UEXIT_HDL_PA;
    wr32(uh, rv_i(0x801, 0, 2, 11, 0x73)); uh += 4; /* csrr x11, 0x801 */
    wr32(uh, rv_i(0x802, 0, 2, 12, 0x73)); uh += 4; /* csrr x12, 0x802 */
    wr32(uh, 0x00000073U);                 uh += 4; /* ecall */
    fence_rw(); fence_i();

    const pack_v3_header_t *h = load_pack_v3(pack_id);
    CSR_WRITE(0x5C2, GUEST_DATA_PA);
    CSR_WRITE(0x5C3, 4096ULL);
    CSR_WRITE(0x800, UEXIT_HDL_PA);
    guest_ctx_t c;
    mem_zero(&c, sizeof(c));
    c.guest_pc = GUEST_CODE_PA; c.scfg_chimera = h->scfg_chimera;
    c.gpr[14] = 0x103ULL;
    run_guest_umode_asm(&c);
    reset_chimera_state();

    uint64_t exp_info = (0x11ULL << 16) | ((uint64_t)mode_key << 8) | 1ULL;
    uint64_t got_info = c.gpr[12] & 0xFFFFFFULL;
    int ok = (c.mcause == 8 && c.gpr[10] == exp_sum && c.gpr[13] == 1ULL &&
              c.gpr[11] == GUEST_CODE_PA + uexit_off && got_info == exp_info);
    record_test(name, ok, (c.gpr[10] << 24) | got_info,
                c.cyc_end - c.cyc_start, 0, c.ins_end - c.ins_start, got_info);
}

static void test_bytecodes(void) {
    static const uint8_t jvm_bc[] = {
        0x10,19, 0x10,23, 0x60, 0x10,3, 0x68, 0x10,6, 0x64, 0x36,15,
        0x10,0, 0x15,15, 0x4F,16, 0x2E,16, 0x36,10,
        0xC0,0x03,0x00,0x07, 0x10,1, 0x36,13,
        0x15,14, 0x10,1, 0x60, 0x36,14,
        0xC0,0x03,0x00,0x07, 0xB1
    };
    run_stack_bc("10_jvm_v3_uexit", PACK_V3_ID_JVM_V3, 49, jvm_bc, sizeof(jvm_bc), sizeof(jvm_bc) - 5, 120ULL);

    static const uint8_t py_bc[] = {
        0x64,17, 0x64,13, 0x7A,0, 0x64,5, 0x7A,5, 0x64,10, 0x7A,10, 0x7D,15,
        0x64,0, 0x7C,15, 0x3C,16, 0x19,16, 0x7D,10,
        0xF0,0x03,0x00,0x07, 0x64,1, 0x7D,13,
        0x7C,14, 0x64,1, 0x7A,0, 0x7D,14,
        0xF0,0x03,0x00,0x07, 0x53,0
    };
    run_stack_bc("11_cpython313_v3_uexit", PACK_V3_ID_CPYTHON313_V3, 50, py_bc, sizeof(py_bc), sizeof(py_bc) - 6, 140ULL);

    static const uint8_t qjs_bc[] = {
        0xB5,25, 0xB5,15, 0x9F, 0xB5,4, 0x9B, 0xB5,5, 0xA0, 0x3A,15,
        0xB5,0, 0x39,15, 0x43,16, 0x42,16, 0x3A,10,
        0xF1,0x03,0x00,0x07, 0xB5,1, 0x3A,13,
        0x39,14, 0xB5,1, 0x9F, 0x3A,14,
        0xF1,0x03,0x00,0x07, 0x28
    };
    run_stack_bc("12_quickjs_v3_uexit", PACK_V3_ID_QUICKJS_V3, 51, qjs_bc, sizeof(qjs_bc), sizeof(qjs_bc) - 5, 155ULL);

    /* [13] lua54_v3 RegVM */
    uint64_t pc = GUEST_CODE_PA, loop_pc = pc;
    wr32(pc, LUA_ABC(0x22, 0, 0, 1));  pc += 4;
    wr32(pc, LUA_ABC(0x16, 1, 1, -1)); pc += 4;
    wr32(pc, LUA_ABC(0x3E, 1, 0, (int8_t)(((int64_t)loop_pc - (int64_t)pc) / 4))); pc += 4;
    wr32(pc, LUA_ABC(0x24, 0, 0, 2));  pc += 4;
    wr32(pc, LUA_ABC(0x12, 0, 4, 16)); pc += 4;
    wr32(pc, LUA_ABC(0x0E, 3, 4, 16)); pc += 4;
    wr32(pc, G4_U32(0x52, 0x03, 0x00, 0x07)); pc += 4;
    wr32(pc, LUA_ABX(0x01, 5, 1));     pc += 4;
    wr32(pc, G4_U32(0x53, 0, 0, 0));   pc += 4;
    uint64_t uexit_pc = pc;
    wr32(pc, G4_U32(0x52, 0x03, 0x00, 0x07)); pc += 4;
    wr32(pc, LUA_ABC(0x46, 0, 0, 0));  pc += 4;
    uint64_t uh = UEXIT_HDL_PA;
    wr32(uh, rv_i(0x801, 0, 2, 11, 0x73)); uh += 4;
    wr32(uh, rv_i(0x802, 0, 2, 12, 0x73)); uh += 4;
    wr32(uh, 0x00000073U);                 uh += 4;
    fence_rw(); fence_i();

    const pack_v3_header_t *h = load_pack_v3(PACK_V3_ID_LUA54_V3);
    CSR_WRITE(0x5C2, GUEST_DATA_PA);
    CSR_WRITE(0x5C3, 4096ULL);
    CSR_WRITE(0x800, UEXIT_HDL_PA);
    guest_ctx_t c;
    mem_zero(&c, sizeof(c));
    c.guest_pc = GUEST_CODE_PA; c.scfg_chimera = h->scfg_chimera; c.use_ext_e = 1;
    c.seed_e[1] = 24; c.seed_e[2] = 3;
    c.gpr[14] = 0x103ULL;
    run_guest_umode_asm(&c);
    reset_chimera_state();

    uint64_t exp_info = (0x11ULL << 16) | (52ULL << 8) | 1ULL;
    uint64_t got_info = c.gpr[12] & 0xFFFFFFULL;
    uint64_t uoc_lua  = ((c.stat_end >> 48) - (c.stat_start >> 48)) & 0xFFFFULL;
    int ok = (c.mcause == 8 && c.dump_e[3] == 900ULL && c.dump_e[5] == 1ULL &&
              c.gpr[11] == uexit_pc && got_info == exp_info && uoc_lua > 0);
    record_test("13_lua54_v3_uexit", ok, (c.dump_e[3] << 24) | got_info,
                c.cyc_end - c.cyc_start, 0, c.ins_end - c.ins_start, uoc_lua);
}

/* ============================================================================
 * [14] rv64_custom_ext (RUN LAST due to sticky M-mode Hook CAM lock bit!)
 * ============================================================================ */
static void test_rv64_custom_ext(void) {
    uint64_t pc = GUEST_CODE_PA;
    wr32(pc, rv_i(17, 0, 0, 10, 0x13));        pc += 4;
    wr32(pc, rv_i(25, 0, 0, 11, 0x13));        pc += 4;
    wr32(pc, rv_r(0x00, 11, 10, 7, 12, 0x7B)); pc += 4; /* CUST.MAC4 -> 118 */
    wr32(pc, rv_r(0x00, 11, 12, 6, 13, 0x7B)); pc += 4; /* CUST.MIX  -> 177 */
    wr32(pc, rv_r(0x00, 13, 12, 0, 14, 0x33)); pc += 4; /* ADD -> 295 */
    wr32(pc, 0x00000073U);                     pc += 4;
    fence_rw(); fence_i();

    const pack_v3_header_t *h = load_pack_v3(PACK_V3_ID_RV64_CUSTOM_EXT);
    /* Post-lock overwrite attempt MUST be ignored */
    CSR_WRITE(0x7C9, (1ULL << 19));
    guest_ctx_t c;
    mem_zero(&c, sizeof(c));
    c.guest_pc = GUEST_CODE_PA; c.scfg_chimera = h->scfg_chimera;
    run_guest_umode_asm(&c);
    uint64_t mhook_ctrl = CSR_READ(0x7C9);
    reset_chimera_state();

    uint64_t hk_hits = ((c.stat_end >> 32) - (c.stat_start >> 32)) & 0xFFFFULL;
    int locked = ((mhook_ctrl & (1ULL << 20)) != 0ULL);
    int ok = (c.mcause == 8 && locked && hk_hits >= 2 &&
              c.gpr[12] == 118ULL && c.gpr[13] == 177ULL && c.gpr[14] == 295ULL);
    record_test("14_rv64_custom_ext", ok, c.gpr[14],
                c.cyc_end - c.cyc_start, 0, c.ins_end - c.ins_start, hk_hits);
}

int main(void) {
    uart_puts("=== W4 CHIMERA-OMNI v3.1 REAL-SILICON 14-PACK + MILLICODE SUITE ===\n");
    test_pack_crc32c();
    test_aarch64();
    test_x86_64();
    test_thumb2();
    test_wasm2();
    test_x86_32_wow64_x87_millicode();
    test_ecosystem_packs();
    test_bytecodes();
    test_rv64_custom_ext();

    volatile uint64_t *hdr = (volatile uint64_t *)RES_TABLE_PA;
    hdr[0] = 0x5734503353494C31ULL; /* "W4P3SIL1" */
    hdr[1] = g_pass;
    hdr[2] = g_fail;
    hdr[3] = g_rec_idx;
    flush_range(RES_TABLE_PA, 2048U);

    uart_puts("SUMMARY: PASS="); uart_putu64(g_pass);
    uart_puts(" FAIL="); uart_putu64(g_fail);
    uart_puts(" TOTAL="); uart_putu64(g_rec_idx);
    uart_puts("\n");

    write_tohost_and_halt((g_fail == 0U) ? 1ULL : (0x100ULL | g_fail));
    return 0;
}
