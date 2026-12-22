// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 v3.0 — Verilator Unit & Randomized Equivalence Testbench for
// `archive/rtl_legacy_chimera/mosaic_chimera_peephole.sv` (`sim/tb/w4_v31/tb_w4_v30_peephole.cpp`)
// ============================================================================
// Exercises:
//   1. Lever L2A (Temp & Dead-GPR MOV forwarding/elision + live-reg refusal + dual-pair)
//   2. Lever L2B (ADDI+LD/ST folding + store-data hazard + s32 overflow + AMO/linmem refusal)
//   3. Lever L2C (SLLI {1,2,3} + ADD -> SH1ADD/SH2ADD/SH3ADD both operand orders + refusals)
//   4. Lever L3  (SP-Delta coalescing, PUSH+POP cancel, LDP/STP coalescing, sp_reg_id==0 off,
//                 s32 overflow refusal, precise-exception cross-macro refusal, SP-data refusal)
//   5. Composed Stage 1 (L2) + Stage 2 (L3) + live 32-bit telemetry counter checks
//   6. 10,000 randomized 4-uop bundles verified 100% bit-exact against an independent C++
//      architectural + precise-exception macro-rollback oracle!
// ============================================================================

#include <array>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <vector>

#include "Vmosaic_chimera_peephole.h"
#include "verilated.h"

namespace {

constexpr uint8_t UOP_ALU    = 0;
constexpr uint8_t UOP_BRANCH = 1;
constexpr uint8_t UOP_MULDIV = 2;
constexpr uint8_t UOP_LOAD   = 3;
constexpr uint8_t UOP_STORE  = 4;
constexpr uint8_t UOP_SYSTEM = 5;

constexpr uint8_t ALU_ADD    = 0;
constexpr uint8_t ALU_SUB    = 1;
constexpr uint8_t ALU_SLL    = 2;
constexpr uint8_t ALU_XOR    = 5;
constexpr uint8_t ALU_OR     = 8;
constexpr uint8_t ALU_AND    = 9;
constexpr uint8_t ALU_PASSB  = 15;
constexpr uint8_t ALU_SH1ADD = 18;
constexpr uint8_t ALU_SH2ADD = 19;
constexpr uint8_t ALU_SH3ADD = 20;
constexpr uint8_t ALU_ZERO   = 49;

struct Uop {
    bool     valid      = false;
    uint8_t  cls        = 0;
    uint8_t  dom        = 0;
    uint8_t  rd         = 0;
    uint8_t  rs1        = 0;
    uint8_t  rs2        = 0;
    uint8_t  rs3        = 0;
    uint8_t  op         = 0;
    uint8_t  msz        = 3;
    uint8_t  aux        = 0;
    bool     use_imm    = false;
    bool     is_amo     = false;
    bool     amo_aq     = false;
    bool     amo_rl     = false;
    bool     is_linmem  = false;
    bool     flag0      = false;
    bool     flag1      = false;
    bool     ztso       = false;
    bool     wr_aux6    = false;
    bool     rd_aux6    = false;
    bool     ext_alu    = false;
    bool     store_auth = false;
    bool     mcont_prev = false;
    bool     mcont_next = false;
    bool     no_irq     = false;
    uint8_t  pcoff      = 0;
    uint64_t imm        = 0;
};

using Bundle = std::array<Uop, 4>;

Uop make_alu(uint8_t op, uint8_t rd, uint8_t rs1, uint8_t rs2, bool uimm = false, int64_t imm = 0) {
    Uop u{};
    u.valid   = true;
    u.cls     = UOP_ALU;
    u.op      = op;
    u.rd      = rd;
    u.rs1     = rs1;
    u.rs2     = rs2;
    u.use_imm = uimm;
    u.imm     = static_cast<uint64_t>(imm);
    return u;
}

Uop make_ld(uint8_t rd, uint8_t base, int64_t off, uint8_t msz = 3) {
    Uop u{};
    u.valid   = true;
    u.cls     = UOP_LOAD;
    u.rd      = rd;
    u.rs1     = base;
    u.msz     = msz;
    u.use_imm = true;
    u.imm     = static_cast<uint64_t>(off);
    return u;
}

Uop make_st(uint8_t base, uint8_t src, int64_t off, uint8_t msz = 3) {
    Uop u{};
    u.valid      = true;
    u.cls        = UOP_STORE;
    u.rs1        = base;
    u.rs2        = src;
    u.msz        = msz;
    u.use_imm    = true;
    u.store_auth = true;
    u.imm        = static_cast<uint64_t>(off);
    return u;
}

// Exact bridge physical register mapping from rtl/core/chimera/mosaic_chimera_uop_bridge.sv:164-171
inline uint8_t map_reg6_to_rv5(uint8_t r6) {
    if ((r6 & 32U) == 0U) return static_cast<uint8_t>(r6 & 31U);
    return (r6 & 8U) ? static_cast<uint8_t>(16U + (r6 & 7U))
                     : static_cast<uint8_t>(24U + (r6 & 7U));
}

struct ExecState {
    std::array<uint64_t, 32> regs{};
    uint8_t aux6 = 0;
    bool faulted = false;
    struct MemOp {
        bool we;
        uint64_t addr;
        uint64_t wdata;
        uint8_t msz;
    };
    std::vector<MemOp> mem_ops;
    std::vector<uint64_t> evts;
};

uint64_t rd_reg(const ExecState& s, uint8_t r) {
    uint8_t r5 = map_reg6_to_rv5(r);
    return (r5 == 0U) ? 0ULL : s.regs[r5];
}

void wr_reg(ExecState& s, uint8_t r, uint64_t v) {
    uint8_t r5 = map_reg6_to_rv5(r);
    if (r5 != 0U) s.regs[r5] = v;
}

ExecState exec_bundle(const Bundle& b, const ExecState& init, bool fault_en, uint64_t fault_addr) {
    ExecState s = init;
    s.regs[0] = 0;
    s.faulted = false;
    s.mem_ops.clear();
    s.evts.clear();

    auto ck_regs = s.regs;
    uint8_t ck_aux6 = s.aux6;

    for (int k = 0; k < 4; ++k) {
        const Uop& u = b[k];
        if (!u.valid) continue;
        if (!u.mcont_prev) {
            ck_regs = s.regs;
            ck_aux6 = s.aux6;
        }
        uint64_t a = rd_reg(s, u.rs1);
        uint64_t bval = rd_reg(s, u.rs2);
        uint64_t c = rd_reg(s, u.rs3);

        if (u.dom == 0 && u.cls == UOP_ALU && !u.is_amo && !u.is_linmem) {
            uint64_t op_b = u.use_imm ? u.imm : bval;
            uint64_t res = 0;
            if (!u.ext_alu && u.aux == 0 && !u.flag0 && !u.flag1) {
                switch (u.op) {
                    case ALU_ADD:    res = a + op_b; break;
                    case ALU_SUB:    res = a - op_b; break;
                    case ALU_SLL:    res = a << (op_b & 63U); break;
                    case ALU_XOR:    res = a ^ op_b; break;
                    case ALU_OR:     res = a | op_b; break;
                    case ALU_AND:    res = a & op_b; break;
                    case ALU_PASSB:  res = op_b; break;
                    case ALU_SH1ADD: res = (a << 1) + op_b; break;
                    case ALU_SH2ADD: res = (a << 2) + op_b; break;
                    case ALU_SH3ADD: res = (a << 3) + op_b; break;
                    case ALU_ZERO:   res = 0; break;
                    default:         res = (a ^ u.op) + (op_b ^ 0x55AA33CC00FF1234ULL); break;
                }
            } else {
                res = (a ^ op_b ^ c) + 0x1111ULL;
            }
            if (u.rd_aux6) res ^= s.aux6;
            wr_reg(s, u.rd, res);
            if (u.wr_aux6) s.aux6 = (s.aux6 ^ (res & 0x3FU)) & 0x3FU;
        } else if (u.dom == 0 && (u.cls == UOP_LOAD || u.cls == UOP_STORE) &&
                   !u.is_amo && !u.ext_alu && !u.is_linmem && u.use_imm) {
            uint64_t ea = a + u.imm;
            if (fault_en && ea == fault_addr) {
                s.faulted = true;
                s.regs    = ck_regs;
                s.aux6    = ck_aux6;
                return s;
            }
            bool is_st = (u.cls == UOP_STORE);
            s.mem_ops.push_back({is_st, ea, is_st ? bval : 0ULL, u.msz});
            if (!is_st) {
                uint64_t ldv = (ea ^ 0xA5A5A5A55A5A5A5AULL);
                for (const auto& m : s.mem_ops) {
                    if (m.we && m.addr == ea) ldv = m.wdata;
                }
                wr_reg(s, u.rd, ldv);
            }
        } else {
            s.evts.push_back((a ^ bval ^ c ^ u.imm) ^ (static_cast<uint64_t>(u.cls) << 40));
            return s;
        }
    }
    return s;
}

class PeepholeBench {
public:
    Vmosaic_chimera_peephole dut;

    PeepholeBench() {
        dut.clk_i        = 0;
        dut.rst_n_i      = 0;
        dut.rf_valid_i   = 0;
        dut.sp_reg_id_i  = 0;
        dut.peep_en_i    = 1;
        dut.sp_fold_en_i = 1;
        dut.eval();
        tick();
        dut.rst_n_i = 1;
        tick();
    }

    void tick() {
        dut.clk_i = 1;
        dut.eval();
        dut.clk_i = 0;
        dut.eval();
    }

    Bundle run(const Bundle& in, uint8_t sp_reg_id = 0, bool peep_en = true,
               bool sp_fold_en = true, bool count_rf = false) {
        dut.sp_reg_id_i  = sp_reg_id;
        dut.peep_en_i    = peep_en ? 1 : 0;
        dut.sp_fold_en_i = sp_fold_en ? 1 : 0;
        dut.rf_valid_i   = count_rf ? 1 : 0;

        uint32_t valid = 0, cls = 0, dom = 0, rd = 0, rs1 = 0, rs2 = 0, rs3 = 0, op = 0;
        uint32_t msz = 0, aux = 0, uimm = 0, amo = 0, aq = 0, rl = 0, lm = 0;
        uint32_t f0 = 0, f1 = 0, ztso = 0, waux = 0, raux = 0, ext = 0, sa = 0;
        uint32_t mprev = 0, mnext = 0, noirq = 0, pcoff = 0;

        for (int k = 0; k < 4; ++k) {
            const Uop& u = in[k];
            if (u.valid) valid |= (1U << k);
            cls   |= (static_cast<uint32_t>(u.cls & 7U) << (k * 3));
            dom   |= (static_cast<uint32_t>(u.dom & 3U) << (k * 2));
            rd    |= (static_cast<uint32_t>(u.rd  & 63U) << (k * 6));
            rs1   |= (static_cast<uint32_t>(u.rs1 & 63U) << (k * 6));
            rs2   |= (static_cast<uint32_t>(u.rs2 & 63U) << (k * 6));
            rs3   |= (static_cast<uint32_t>(u.rs3 & 63U) << (k * 6));
            op    |= (static_cast<uint32_t>(u.op  & 63U) << (k * 6));
            msz   |= (static_cast<uint32_t>(u.msz & 7U) << (k * 3));
            aux   |= (static_cast<uint32_t>(u.aux & 7U) << (k * 3));
            if (u.use_imm)    uimm  |= (1U << k);
            if (u.is_amo)     amo   |= (1U << k);
            if (u.amo_aq)     aq    |= (1U << k);
            if (u.amo_rl)     rl    |= (1U << k);
            if (u.is_linmem)  lm    |= (1U << k);
            if (u.flag0)      f0    |= (1U << k);
            if (u.flag1)      f1    |= (1U << k);
            if (u.ztso)       ztso  |= (1U << k);
            if (u.wr_aux6)    waux  |= (1U << k);
            if (u.rd_aux6)    raux  |= (1U << k);
            if (u.ext_alu)    ext   |= (1U << k);
            if (u.store_auth) sa    |= (1U << k);
            if (u.mcont_prev) mprev |= (1U << k);
            if (u.mcont_next) mnext |= (1U << k);
            if (u.no_irq)     noirq |= (1U << k);
            pcoff |= (static_cast<uint32_t>(u.pcoff & 63U) << (k * 6));
            dut.in_uop_imm_i[k * 2 + 0] = static_cast<uint32_t>(u.imm & 0xFFFFFFFFULL);
            dut.in_uop_imm_i[k * 2 + 1] = static_cast<uint32_t>(u.imm >> 32);
        }

        dut.in_uop_valid_i      = valid;
        dut.in_uop_cls_i        = cls;
        dut.in_uop_dom_i        = dom;
        dut.in_uop_rd_i         = rd;
        dut.in_uop_rs1_i        = rs1;
        dut.in_uop_rs2_i        = rs2;
        dut.in_uop_rs3_i        = rs3;
        dut.in_uop_op_i         = op;
        dut.in_uop_msz_i        = msz;
        dut.in_uop_aux_i        = aux;
        dut.in_uop_use_imm_i    = uimm;
        dut.in_uop_is_amo_i     = amo;
        dut.in_uop_amo_aq_i     = aq;
        dut.in_uop_amo_rl_i     = rl;
        dut.in_uop_is_linmem_i  = lm;
        dut.in_uop_flag0_i      = f0;
        dut.in_uop_flag1_i      = f1;
        dut.in_uop_ztso_i       = ztso;
        dut.in_uop_wr_aux6_i    = waux;
        dut.in_uop_rd_aux6_i    = raux;
        dut.in_uop_ext_alu_i    = ext;
        dut.in_uop_store_auth_i = sa;
        dut.in_uop_mcont_prev_i = mprev;
        dut.in_uop_mcont_next_i = mnext;
        dut.in_uop_no_irq_i     = noirq;
        dut.in_uop_pcoff_i      = pcoff;
        dut.eval();

        Bundle out{};
        for (int k = 0; k < 4; ++k) {
            Uop& u = out[k];
            u.valid      = (dut.out_uop_valid_o >> k) & 1U;
            u.cls        = (dut.out_uop_cls_o >> (k * 3)) & 7U;
            u.dom        = (dut.out_uop_dom_o >> (k * 2)) & 3U;
            u.rd         = (dut.out_uop_rd_o >> (k * 6)) & 63U;
            u.rs1        = (dut.out_uop_rs1_o >> (k * 6)) & 63U;
            u.rs2        = (dut.out_uop_rs2_o >> (k * 6)) & 63U;
            u.rs3        = (dut.out_uop_rs3_o >> (k * 6)) & 63U;
            u.op         = (dut.out_uop_op_o >> (k * 6)) & 63U;
            u.msz        = (dut.out_uop_msz_o >> (k * 3)) & 7U;
            u.aux        = (dut.out_uop_aux_o >> (k * 3)) & 7U;
            u.use_imm    = (dut.out_uop_use_imm_o >> k) & 1U;
            u.is_amo     = (dut.out_uop_is_amo_o >> k) & 1U;
            u.amo_aq     = (dut.out_uop_amo_aq_o >> k) & 1U;
            u.amo_rl     = (dut.out_uop_amo_rl_o >> k) & 1U;
            u.is_linmem  = (dut.out_uop_is_linmem_o >> k) & 1U;
            u.flag0      = (dut.out_uop_flag0_o >> k) & 1U;
            u.flag1      = (dut.out_uop_flag1_o >> k) & 1U;
            u.ztso       = (dut.out_uop_ztso_o >> k) & 1U;
            u.wr_aux6    = (dut.out_uop_wr_aux6_o >> k) & 1U;
            u.rd_aux6    = (dut.out_uop_rd_aux6_o >> k) & 1U;
            u.ext_alu    = (dut.out_uop_ext_alu_o >> k) & 1U;
            u.store_auth = (dut.out_uop_store_auth_o >> k) & 1U;
            u.mcont_prev = (dut.out_uop_mcont_prev_o >> k) & 1U;
            u.mcont_next = (dut.out_uop_mcont_next_o >> k) & 1U;
            u.no_irq     = (dut.out_uop_no_irq_o >> k) & 1U;
            u.pcoff      = (dut.out_uop_pcoff_o >> (k * 6)) & 63U;
            u.imm        = static_cast<uint64_t>(dut.out_uop_imm_o[k * 2 + 0]) |
                           (static_cast<uint64_t>(dut.out_uop_imm_o[k * 2 + 1]) << 32);
        }

        if (count_rf) {
            tick();
            dut.rf_valid_i = 0;
        }
        return out;
    }
};

void assert_equiv(const Bundle& orig, const Bundle& opt, const ExecState& init,
                  bool fault_en = false, uint64_t fault_addr = 0) {
    ExecState s0 = exec_bundle(orig, init, fault_en, fault_addr);
    ExecState s1 = exec_bundle(opt, init, fault_en, fault_addr);
    assert(s0.faulted == s1.faulted);
    assert(s0.regs == s1.regs);
    assert(s0.aux6 == s1.aux6);
    assert(s0.mem_ops.size() == s1.mem_ops.size());
    for (size_t i = 0; i < s0.mem_ops.size(); ++i) {
        assert(s0.mem_ops[i].we == s1.mem_ops[i].we);
        assert(s0.mem_ops[i].addr == s1.mem_ops[i].addr);
        assert(s0.mem_ops[i].wdata == s1.mem_ops[i].wdata);
        assert(s0.mem_ops[i].msz == s1.mem_ops[i].msz);
    }
    assert(s0.evts == s1.evts);
}

int count_valid(const Bundle& b) {
    int c = 0;
    for (const auto& u : b) if (u.valid) c++;
    return c;
}

} // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    PeepholeBench tb;
    ExecState base_st{};
    for (int i = 1; i < 32; ++i) base_st.regs[i] = 0x10000ULL + i * 0x123ULL;

    // =========================================================================
    // Test 1: Lever L2A — Dead-Reg MOV Forwarding/Elision & Aliasing Safety
    // =========================================================================
    {
        // 1a: PASSB MOV -> ADD overwriting same physical reg (r32 == x24)
        Bundle b{};
        b[0] = make_alu(ALU_PASSB, 32, 0, 5, false, 0); // x24 = r5
        b[1] = make_alu(ALU_ADD, 32, 32, 7, false, 0);  // x24 = x24 + r7
        auto o = tb.run(b, 0, true, true, true);
        assert(count_valid(o) == 1 && tb.dut.opt_mov_elided_o == 1);
        assert(o[0].op == ALU_ADD && o[0].rd == 32 && o[0].rs1 == 5 && o[0].rs2 == 7);
        assert_equiv(b, o, base_st);
    }
    {
        // 1b: ADDI imm==0 MOV -> same-macro LD overwriting r33 (x25)
        Bundle b{};
        b[0] = make_alu(ALU_ADD, 33, 4, 0, true, 0); b[0].mcont_next = true;
        b[1] = make_ld(33, 33, 24);                  b[1].mcont_prev = true;
        auto o = tb.run(b, 0, true, true, true);
        assert(count_valid(o) == 1 && tb.dut.opt_mov_elided_o == 1);
        assert(o[0].cls == UOP_LOAD && o[0].rd == 33 && o[0].rs1 == 4 && o[0].imm == 24);
        assert_equiv(b, o, base_st);
        assert_equiv(b, o, base_st, true, base_st.regs[4] + 24);
    }
    {
        // 1c: Dual-pair simultaneous L2A elision (4 -> 2 uops, both overwritten!)
        Bundle b{};
        b[0] = make_alu(ALU_PASSB, 32, 0, 1, false, 0);
        b[1] = make_alu(ALU_ADD, 24, 32, 3, false, 0);  // r24 aliases r32 (x24)!
        b[2] = make_alu(ALU_ADD, 33, 4, 0, true, 0);
        b[3] = make_alu(ALU_SUB, 33, 6, 33, false, 0);
        auto o = tb.run(b, 0, true, true, true);
        assert(count_valid(o) == 2 && tb.dut.opt_mov_elided_o == 2);
        assert_equiv(b, o, base_st);
    }
    {
        // 1d: Dead arch GPR MOV overwritten by i+1
        Bundle b{};
        b[0] = make_alu(ALU_PASSB, 5, 0, 1, false, 0); // r5 = r1
        b[1] = make_alu(ALU_ADD, 5, 5, 3, false, 0);   // r5 = r5 + r3
        auto o = tb.run(b, 0, true, true, true);
        assert(count_valid(o) == 1 && tb.dut.opt_mov_elided_o == 1);
        assert_equiv(b, o, base_st);
    }
    {
        // 1e: P0-3 aliasing & live-at-exit refusal (r32 == x24 read by r24 or live at exit!)
        Bundle b{};
        b[0] = make_alu(ALU_PASSB, 32, 0, 1, false, 0);
        b[1] = make_alu(ALU_ADD, 2, 32, 3, false, 0);
        b[2] = make_alu(ALU_ADD, 4, 24, 5, false, 0); // r24 aliases r32!
        auto o = tb.run(b);
        assert(count_valid(o) == 3 && tb.dut.opt_mov_elided_o == 0);
        assert_equiv(b, o, base_st);

        // Live-at-exit r32 (no overwrite of x24) -> MUST NOT elide!
        Bundle b_exit{};
        b_exit[0] = make_alu(ALU_PASSB, 32, 0, 1, false, 0);
        b_exit[1] = make_alu(ALU_ADD, 2, 32, 3, false, 0);
        auto o_exit = tb.run(b_exit);
        assert(count_valid(o_exit) == 2 && tb.dut.opt_mov_elided_o == 0);
        assert_equiv(b_exit, o_exit, base_st);
    }
    std::printf("[PASS] Test 1: Lever L2A MOV forwarding/elision & P0-3 aliasing/live-exit refusals\n");

    // =========================================================================
    // Test 2: Lever L2B — ADDI + LD/ST Address Folding & Safety Refusals
    // =========================================================================
    {
        // 2a: Same-macro ADDI + LD fold overwriting target (r32 == x24)
        Bundle b{};
        b[0] = make_alu(ALU_ADD, 32, 1, 0, true, 16); b[0].mcont_next = true;
        b[1] = make_ld(32, 32, 8);                    b[1].mcont_prev = true;
        auto o = tb.run(b, 0, true, true, true);
        assert(count_valid(o) == 1 && tb.dut.opt_addi_mem_folded_o == 1);
        assert(o[0].cls == UOP_LOAD && o[0].rd == 32 && o[0].rs1 == 1 && static_cast<int64_t>(o[0].imm) == 24);
        assert_equiv(b, o, base_st);
        assert_equiv(b, o, base_st, true, base_st.regs[1] + 24);
    }
    {
        // 2b: Same-macro ADDI + LD followed by safe overwrite of r32 (r24)
        Bundle b{};
        b[0] = make_alu(ALU_ADD, 32, 1, 0, true, -32); b[0].mcont_next = true;
        b[1] = make_ld(3, 32, 16);                     b[1].mcont_prev = true;
        b[2] = make_alu(ALU_ADD, 24, 5, 0, true, 0);   // overwrites x24!
        auto o = tb.run(b, 0, true, true, true);
        assert(count_valid(o) == 2 && tb.dut.opt_addi_mem_folded_o == 1);
        assert(o[0].cls == UOP_LOAD && o[0].rs1 == 1 && o[0].rd == 3 &&
               static_cast<int64_t>(o[0].imm) == -16);
        assert_equiv(b, o, base_st);
        assert_equiv(b, o, base_st, true, base_st.regs[1] - 16);
    }
    {
        // 2c: P0-3 aliasing & store-data hazard & live-exit -> MUST REFUSE!
        Bundle b{};
        b[0] = make_alu(ALU_ADD, 32, 1, 0, true, 16); b[0].mcont_next = true;
        b[1] = make_st(32, 24, 8);                    b[1].mcont_prev = true; // rs2=24 aliases r32!
        auto o = tb.run(b);
        assert(count_valid(o) == 2 && tb.dut.opt_addi_mem_folded_o == 0);
        assert_equiv(b, o, base_st);

        // ADDI r32 + LD r3, [r32] + ADD r11, r24, 5 (r24 reads r32!) -> MUST REFUSE!
        Bundle b_al{};
        b_al[0] = make_alu(ALU_ADD, 32, 1, 0, true, 8);
        b_al[1] = make_ld(3, 32, 0);
        b_al[2] = make_alu(ALU_ADD, 11, 24, 0, true, 5);
        auto o_al = tb.run(b_al);
        assert(count_valid(o_al) == 3 && tb.dut.opt_addi_mem_folded_o == 0);
        assert_equiv(b_al, o_al, base_st);
    }
    {
        // 2d: Signed 32-bit immediate overflow -> MUST REFUSE!
        Bundle b{};
        b[0] = make_alu(ALU_ADD, 32, 1, 0, true, 0x7FFFFFF0LL); b[0].mcont_next = true;
        b[1] = make_ld(32, 32, 0x20LL);                         b[1].mcont_prev = true;
        auto o = tb.run(b);
        assert(count_valid(o) == 2 && tb.dut.opt_addi_mem_folded_o == 0);
        assert_equiv(b, o, base_st);
    }
    {
        // 2e: Linear-memory guard / AMO -> MUST REFUSE!
        Bundle b{};
        b[0] = make_alu(ALU_ADD, 32, 1, 0, true, 16); b[0].mcont_next = true;
        b[1] = make_ld(32, 32, 8);                    b[1].mcont_prev = true;
        b[1].is_linmem = true;
        auto o = tb.run(b);
        assert(count_valid(o) == 2 && tb.dut.opt_addi_mem_folded_o == 0);

        b[1].is_linmem = false;
        b[1].is_amo    = true;
        o = tb.run(b);
        assert(count_valid(o) == 2 && tb.dut.opt_addi_mem_folded_o == 0);
    }
    std::printf("[PASS] Test 2: Lever L2B ADDI+LD/ST folding & P0-3/overflow/store-data/linmem refusals\n");

    // =========================================================================
    // Test 3: Lever L2C — SLLI {1,2,3} + ADD -> Zba SH1ADD/SH2ADD/SH3ADD
    // =========================================================================
    for (int sh = 1; sh <= 3; ++sh) {
        const uint8_t exp_op = static_cast<uint8_t>(ALU_SH1ADD + (sh - 1));
        // Direct order: rs1 == r32, overwritten by r24 (aliases r32 == x24!)
        Bundle b1{};
        b1[0] = make_alu(ALU_SLL, 32, 4, 0, true, sh);
        b1[1] = make_alu(ALU_ADD, 24, 32, 6, false, 0);
        auto o1 = tb.run(b1, 0, true, true, true);
        assert(count_valid(o1) == 1 && tb.dut.opt_shxadd_folded_o == 1);
        assert(o1[0].op == exp_op && o1[0].rd == 24 && o1[0].rs1 == 4 && o1[0].rs2 == 6);
        assert_equiv(b1, o1, base_st);

        // Swapped order: rs2 == r5, overwritten by r5 -> shifted r4 in rs1, unshifted r6 in rs2!
        Bundle b2{};
        b2[0] = make_alu(ALU_SLL, 5, 4, 0, true, sh);
        b2[1] = make_alu(ALU_ADD, 5, 6, 5, false, 0);
        auto o2 = tb.run(b2, 0, true, true, true);
        assert(count_valid(o2) == 1 && tb.dut.opt_shxadd_folded_o == 1);
        assert(o2[0].op == exp_op && o2[0].rd == 5 && o2[0].rs1 == 4 && o2[0].rs2 == 6);
        assert_equiv(b2, o2, base_st);
    }
    {
        // Self-add refusal (r32 + r24 aliases x24 + x24!) & shamt==4 refusal
        Bundle b{};
        b[0] = make_alu(ALU_SLL, 32, 4, 0, true, 2);
        b[1] = make_alu(ALU_ADD, 24, 32, 24, false, 0);
        auto o = tb.run(b);
        assert(count_valid(o) == 2 && tb.dut.opt_shxadd_folded_o == 0);

        b[0].imm = 4;
        b[1].rs2 = 6;
        o = tb.run(b);
        assert(count_valid(o) == 2 && tb.dut.opt_shxadd_folded_o == 0);
    }
    std::printf("[PASS] Test 3: Lever L2C SLLI+ADD -> SH1ADD/SH2ADD/SH3ADD both orders & P0-3 refusals\n");

    // =========================================================================
    // Test 4: Lever L3 — Hardware SP-Delta Engine & P0-2/P0-3/Precise-Exc Refusals
    // =========================================================================
    const uint8_t SP = 2;
    {
        // 4a: sp_reg_id == 0 cleanly disables Lever L3 (R01==0!)
        Bundle b{};
        b[0] = make_alu(ALU_ADD, SP, SP, 0, true, -16);
        b[1] = make_alu(ALU_ADD, SP, SP, 0, true, +16);
        auto o_off = tb.run(b, /*sp_reg_id=*/0);
        assert(count_valid(o_off) == 2 && tb.dut.opt_sp_folded_o == 0);

        // With sp_reg_id == 2 -> full cancel to 0 uops!
        auto o_on = tb.run(b, SP, true, true, true);
        assert(count_valid(o_on) == 0 && tb.dut.opt_sp_folded_o == 2);
        assert_equiv(b, o_on, base_st);
    }
    {
        // 4b: PUSH + ADD + POP cancel across pure ALU -> only ADD remains (no_irq=1)
        Bundle b{};
        b[0] = make_alu(ALU_ADD, SP, SP, 0, true, -16);
        b[1] = make_alu(ALU_ADD, 5, 6, 7, false, 0);
        b[2] = make_alu(ALU_ADD, SP, SP, 0, true, +16);
        auto o = tb.run(b, SP, true, true, true);
        assert(count_valid(o) == 1 && tb.dut.opt_sp_folded_o == 2);
        assert(o[0].rd == 5 && o[0].no_irq);
        assert_equiv(b, o, base_st);
    }
    {
        // 4c: P0-2 CRITICAL SMC SAFETY REFUSAL — macro-ending PUSH STORE + ADD/SUB sp MUST NOT defer SP!
        Bundle b{};
        b[0] = make_alu(ALU_ADD, SP, SP, 0, true, -8);
        b[0].mcont_prev = false; b[0].mcont_next = true;
        b[1] = make_st(SP, 5, 0);
        b[1].mcont_prev = true;  b[1].mcont_next = false;
        b[2] = make_alu(ALU_ADD, SP, SP, 0, true, +8);
        auto o = tb.run(b, SP);
        assert(count_valid(o) == 3 && tb.dut.opt_sp_folded_o == 0);
        assert_equiv(b, o, base_st);

        b[2].imm = static_cast<uint64_t>(-16);
        o = tb.run(b, SP);
        assert(count_valid(o) == 3 && tb.dut.opt_sp_folded_o == 0);
        assert_equiv(b, o, base_st);

        // Positive single-macro LOAD + SP cancel (ADDI -8; LD [sp]; ADDI +8 all in 1 macro -> LD [sp-8]!)
        Bundle b_ld{};
        b_ld[0] = make_alu(ALU_ADD, SP, SP, 0, true, -8); b_ld[0].mcont_next = true;
        b_ld[1] = make_ld(5, SP, 0);                      b_ld[1].mcont_prev = true; b_ld[1].mcont_next = true;
        b_ld[2] = make_alu(ALU_ADD, SP, SP, 0, true, +8); b_ld[2].mcont_prev = true;
        auto o_ld = tb.run(b_ld, SP, true, true, true);
        assert(count_valid(o_ld) == 1 && tb.dut.opt_sp_folded_o == 2);
        assert(o_ld[0].cls == UOP_LOAD && static_cast<int64_t>(o_ld[0].imm) == -8);
        assert_equiv(b_ld, o_ld, base_st);
        assert_equiv(b_ld, o_ld, base_st, true, base_st.regs[SP] - 8);
    }
    {
        // 4d: Single-macro LDP stack coalescing (4 -> 3 uops)
        Bundle b{};
        b[0] = make_alu(ALU_ADD, SP, SP, 0, true, -16);
        b[0].mcont_prev = false; b[0].mcont_next = true;
        b[1] = make_ld(5, SP, 0);
        b[1].mcont_prev = true;  b[1].mcont_next = true;
        b[2] = make_ld(6, SP, 8);
        b[2].mcont_prev = true;  b[2].mcont_next = true;
        b[3] = make_alu(ALU_ADD, SP, SP, 0, true, -16);
        b[3].mcont_prev = true;  b[3].mcont_next = false;
        auto o = tb.run(b, SP, true, true, true);
        assert(count_valid(o) == 3 && tb.dut.opt_sp_folded_o == 1);
        assert(o[0].cls == UOP_LOAD && static_cast<int64_t>(o[0].imm) == -16);
        assert(o[1].cls == UOP_LOAD && static_cast<int64_t>(o[1].imm) == -8);
        assert(o[2].cls == UOP_ALU && o[2].rd == SP && static_cast<int64_t>(o[2].imm) == -32 && o[2].no_irq);
        assert_equiv(b, o, base_st);
        assert_equiv(b, o, base_st, true, base_st.regs[SP] - 16);
        assert_equiv(b, o, base_st, true, base_st.regs[SP] - 8);
    }
    {
        // 4e: CRITICAL PRECISE-EXCEPTION REFUSAL — cross-macro ST between ADDI sp -16 and +16!
        Bundle b{};
        b[0] = make_alu(ALU_ADD, SP, SP, 0, true, -16); // retired macro 0
        b[1] = make_st(SP, 5, 0);                       // macro 1 (can page-fault with SP==SP_init-16!)
        b[2] = make_alu(ALU_ADD, SP, SP, 0, true, +16); // macro 2
        auto o = tb.run(b, SP);
        assert(count_valid(o) == 3 && tb.dut.opt_sp_folded_o == 0);
        assert_equiv(b, o, base_st, true, base_st.regs[SP] - 16);
    }
    {
        // 4f: CRITICAL PRECISE-EXCEPTION REFUSAL — two separate PUSH macros!
        Bundle b{};
        b[0] = make_alu(ALU_ADD, SP, SP, 0, true, -8); b[0].mcont_next = true;
        b[1] = make_st(SP, 5, 0);                      b[1].mcont_prev = true;
        b[2] = make_alu(ALU_ADD, SP, SP, 0, true, -8); b[2].mcont_next = true;
        b[3] = make_st(SP, 6, 0);                      b[3].mcont_prev = true;
        auto o = tb.run(b, SP);
        assert(count_valid(o) == 4 && tb.dut.opt_sp_folded_o == 0);
        assert_equiv(b, o, base_st, true, base_st.regs[SP] - 16);
    }
    {
        // 4g: Signed 32-bit overflow refusal, SP-data store refusal & P0-3 SP aliasing (sp=24, r32 reads x24!)
        Bundle b_ovf{};
        b_ovf[0] = make_alu(ALU_ADD, SP, SP, 0, true, 0x7FFFFFF0LL);
        b_ovf[1] = make_alu(ALU_ADD, SP, SP, 0, true, 0x20LL);
        auto o_ovf = tb.run(b_ovf, SP);
        assert(count_valid(o_ovf) == 2 && tb.dut.opt_sp_folded_o == 0);

        Bundle b_spdata{};
        b_spdata[0] = make_alu(ALU_ADD, SP, SP, 0, true, -8); b_spdata[0].mcont_next = true;
        b_spdata[1] = make_st(SP, SP, 0);                     b_spdata[1].mcont_prev = true;
        b_spdata[2] = make_alu(ALU_ADD, SP, SP, 0, true, +8);
        auto o_spdata = tb.run(b_spdata, SP);
        assert(count_valid(o_spdata) == 3 && tb.dut.opt_sp_folded_o == 0);

        Bundle b_spalias{};
        b_spalias[0] = make_alu(ALU_ADD, 24, 24, 0, true, -8);
        b_spalias[1] = make_alu(ALU_ADD, 11, 32, 0, true, 0); // r32 aliases x24!
        b_spalias[2] = make_alu(ALU_ADD, 24, 24, 0, true, -16);
        auto o_spalias = tb.run(b_spalias, 24);
        assert(count_valid(o_spalias) == 3 && tb.dut.opt_sp_folded_o == 0);
        assert_equiv(b_spalias, o_spalias, base_st);
    }
    std::printf("[PASS] Test 4: Lever L3 SP-Delta (cancel, LDP, sp_reg_id==0, P0-2/P0-3/precise-exc/overflow refusals)\n");

    // =========================================================================
    // Test 5: Composed L2 + L3 & Live 32-Bit Telemetry Counters
    // =========================================================================
    {
        // Stage 1 folds ADDI r32, sp, 16 + LD r32, [r32+8] -> LD r32, [sp+24];
        // Stage 2 folds ADDI sp, -8 + LD r32, [sp+24] + ADDI sp, +8 -> LD r32, [sp+16]!
        Bundle b{};
        b[0] = make_alu(ALU_ADD, SP, SP, 0, true, -8); b[0].mcont_next = true;
        b[1] = make_alu(ALU_ADD, 32, SP, 0, true, 16); b[1].mcont_prev = true; b[1].mcont_next = true;
        b[2] = make_ld(32, 32, 8);                     b[2].mcont_prev = true; b[2].mcont_next = true;
        b[3] = make_alu(ALU_ADD, SP, SP, 0, true, +8); b[3].mcont_prev = true;
        auto o = tb.run(b, SP, true, true, true);
        assert(count_valid(o) == 1);
        assert(tb.dut.opt_addi_mem_folded_o == 1 && tb.dut.opt_sp_folded_o == 2);
        assert(o[0].cls == UOP_LOAD && o[0].rd == 32 && o[0].rs1 == SP && static_cast<int64_t>(o[0].imm) == 16);
        assert_equiv(b, o, base_st);
        assert_equiv(b, o, base_st, true, base_st.regs[SP] + 16);

        // Verify live running telemetry counters accumulated properly
        assert(tb.dut.o_mov_elided_o == 5);
        assert(tb.dut.o_addi_mem_folded_o == 3);
        assert(tb.dut.o_shxadd_folded_o == 6);
        assert(tb.dut.o_sp_folded_o == 9);
    }
    std::printf("[PASS] Test 5: Composed L2B+L3 (4 -> 1 uop) & live 32b telemetry counters\n");

    // =========================================================================
    // Test 6: 10,000 Randomized 4-Uop Bundles Equivalence + Aliasing + Precise-Exc Fuzz!
    // =========================================================================
    std::mt19937_64 rng(0xB430CAFEULL ^ 0x20261219ULL);
    const std::array<uint8_t, 11> reg_pool = {0, 1, 2, 3, 16, 24, 25, 32, 33, 40, 41};
    const std::array<uint8_t, 6> alu_pool = {ALU_ADD, ALU_SUB, ALU_SLL, ALU_XOR, ALU_PASSB, ALU_OR};
    const std::array<int64_t, 8> imm_pool = {0, 1, 2, 3, 8, -8, -16, 0x7FFFFFF0LL};
    const std::array<uint8_t, 5> sp_pool  = {0, 2, 12, 24, 32};

    uint64_t tot_mov = 0, tot_addim = 0, tot_shx = 0, tot_sp = 0;
    for (int iter = 0; iter < 10000; ++iter) {
        Bundle b{};
        int n = 1 + static_cast<int>(rng() % 4);
        uint8_t sp = sp_pool[rng() % sp_pool.size()];
        for (int k = 0; k < n; ++k) {
            int kind = static_cast<int>(rng() % 12);
            if (kind < 2 && sp != 0) {
                // Focused SP-delta ADDI generator (tests L3 coalescing, cancel, overflow & precise-exc)
                b[k] = make_alu(ALU_ADD, sp, sp, 0, true, imm_pool[rng() % imm_pool.size()]);
            } else if (kind < 3) {
                // Focused SLLI {1,2,3} into scratch temp (tests L2C)
                b[k] = make_alu(ALU_SLL, static_cast<uint8_t>(32 + (rng() % 3)),
                                reg_pool[rng() % reg_pool.size()], 0, true, 1 + static_cast<int64_t>(rng() % 3));
            } else if (kind < 8) {
                uint8_t op = alu_pool[rng() % alu_pool.size()];
                uint8_t rd = reg_pool[rng() % reg_pool.size()];
                uint8_t r1 = reg_pool[rng() % reg_pool.size()];
                uint8_t r2 = reg_pool[rng() % reg_pool.size()];
                bool uimm  = (rng() & 1U) != 0;
                int64_t im = imm_pool[rng() % imm_pool.size()];
                b[k] = make_alu(op, rd, r1, r2, uimm, im);
                b[k].wr_aux6 = (rng() % 8) == 0;
                b[k].rd_aux6 = (rng() % 8) == 0;
            } else if (kind < 10) {
                uint8_t base = ((rng() % 3) == 0 && sp != 0) ? sp : reg_pool[rng() % reg_pool.size()];
                b[k] = make_ld(reg_pool[rng() % reg_pool.size()], base,
                               imm_pool[rng() % imm_pool.size()]);
            } else {
                uint8_t base = ((rng() % 3) == 0 && sp != 0) ? sp : reg_pool[rng() % reg_pool.size()];
                b[k] = make_st(base, reg_pool[rng() % reg_pool.size()],
                               imm_pool[rng() % imm_pool.size()]);
            }
            b[k].pcoff = static_cast<uint8_t>((k * 4) & 63);
        }
        // Assign valid matched macro boundaries obeying I05 (no mid-macro UOP_STORE)
        for (int k = 0; k < n - 1; ++k) {
            bool link = (b[k].cls != UOP_STORE) && ((rng() % 2) == 0);
            b[k].mcont_next     = link;
            b[k + 1].mcont_prev = link;
        }

        auto o = tb.run(b, sp);
        tot_mov   += tb.dut.opt_mov_elided_o;
        tot_addim += tb.dut.opt_addi_mem_folded_o;
        tot_shx   += tb.dut.opt_shxadd_folded_o;
        tot_sp    += tb.dut.opt_sp_folded_o;

        // Verify no-fault equivalence
        ExecState st{};
        for (int r = 1; r < 32; ++r) st.regs[r] = rng();
        st.aux6 = static_cast<uint8_t>(rng() & 0x3FU);
        assert_equiv(b, o, st);

        // Verify precise-exception equivalence by injecting a fault on EVERY memory address accessed!
        ExecState ref = exec_bundle(b, st, false, 0);
        for (const auto& m : ref.mem_ops) {
            assert_equiv(b, o, st, /*fault_en=*/true, m.addr);
        }
    }
    std::printf("[PASS] Test 6: 10,000 randomized bundles + precise-exception fault injection 100%% equivalent!\n");
    std::printf("       Random folds hit: mov=%llu, addi_mem=%llu, shxadd=%llu, sp_delta=%llu\n",
                static_cast<unsigned long long>(tot_mov),
                static_cast<unsigned long long>(tot_addim),
                static_cast<unsigned long long>(tot_shx),
                static_cast<unsigned long long>(tot_sp));
    std::printf("ALL 6/6 W4 v3.0 PEEPHOLE/SP-DELTA VERILATOR TESTS PASSED!\n");
    return 0;
}
