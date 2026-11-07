// ============================================================================
// tb_core_vec.cpp -- CASE=vec.integrated and CASE=rvv.lane_resize_boundary,
// supporting I-082 integration evidence and I-059 lane-quota evidence respectively.
//
// The DUT is the integrated p0 out-of-order core with the vector engine wired
// in: the OP-V decode in the front end, the dispatch system-insert route, the
// ROB-head resolution, the I-051..I-058 units (descriptor, configuration, VRF,
// integer ALU, memory packetizer, restart controller, chaining network), the
// vector CSRs on the core's CSR path, mstatus.VS dirtying, and the runtime lane
// broker (`mosaic_lane_broker`).
//
// What this case claims, and what it uses as the oracle for each claim:
//
//   * THE ARCHITECTURAL RESULT is computed by the HOST element by element from
//     the same input arrays the program loads, and compared against the bytes
//     the vector store wrote to memory. The host never runs the DUT's arithmetic;
//     it is an independent model of `vadd.vv` over 32-bit lanes.
//   * THE VECTOR PATH WAS ACTUALLY TAKEN is required positively, not assumed:
//     the core exports the vector engine's own counters (macros allocated,
//     element completions the chaining network accepted, macros retired) and the
//     case requires each to have moved. A "vector" configuration that executed
//     no vector instruction is the silent failure this guards against.
//   * THE PRECISE FAULT AND RESTART. A unit-stride load whose third element
//     falls outside RAM raises a load access fault at element 2. The handler
//     records mcause/mepc/mtval and `vstart`, repoints the base register at a
//     mapped buffer, and returns to the *same* PC. The re-execution begins at
//     `vstart`, so the first two elements keep the values the first attempt
//     loaded and the last two come from the second attempt -- the committed
//     prefix and the restart point, both observed in the final vector register.
//   * mstatus.VS follows the privileged spec's state machine: Off at reset, so
//     the first vector instruction traps with an illegal instruction; Initial
//     once software writes it; Dirty after a vector instruction that modifies
//     vector state executes.
//   * THE ON/OFF COMPARISON. The same computation is run scalar-only, and the
//     two results are required to be identical. The cycle counts are reported
//     honestly, including if the vector path is slower.
//
// Everything is a program: this driver hand-encodes RV64I + V (the corpus audit
// forbids V in tests/programs) and drives the core's instruction and data ports.
//
// Phases, each a fresh reset and a fresh program:
//
//   1. vs-off    VS=Off: a vsetvli traps illegal; software then enables VS and
//                the same instruction commits, leaving VS Dirty
//   2. arith     load, load, vadd.vv, store -- result against the host model
//   3. restart   a load that faults at element 2, a handler that repoints the
//                base and returns, and the restarted load completing
//   4. scalar    the scalar-equivalent computation for the comparison
//   5. lane-8    one workload of eight elements at quota 8 (e16, m1)
//   6. lane-two-4 two independent four-element descriptor chains -- two
//                register-file regions standing in for two workloads,
//                interleaved by the program -- at quota 4
//   7. lane-resize a resize attempted *inside* a macro: it must land only at
//                the vector instruction boundary, both sides must be correct,
//                the old quota's state must be acknowledged, and vl/vlenb must
//                not move. The lane counts in every phase state that the quota
//                changes how many lanes work on the elements, never which
//                elements exist.
//
// Controls: tools/run_vec_integrated_controls.py injects exactly one defect per
// build for the first four phases, and tools/run_lane_resize_controls.py does
// the same for the lane quota. Each requires the mutant binary to differ from
// the shipping one and to exit 1 with the named check. See
// results/reports/I-059-vector-integration.md and
// results/reports/I-059-lane-broker.md.
//
// `--seed` is accepted and unused: every vector here is directed.
// ============================================================================

#include <verilated.h>

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <map>
#include <string>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "mask_prefix_ref.h"
#include "mem_ref.h"
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic_ref::DataMem;

namespace {

constexpr int      kResetCycles   = 4;
constexpr uint64_t kProgramCycles = 400000;
constexpr uint64_t kStallCycles   = 40000;
constexpr unsigned kPhysicalVecSlots = MOSAIC_CFG_VEC_UNITS * MOSAIC_CFG_VEC_LANES;
constexpr unsigned kReducedQuota = kPhysicalVecSlots > 1 ? kPhysicalVecSlots / 2 : 1;

// The data block, the observation slots and the arrays the vector program
// reads and writes. All inside RAM (0x80000000..0x80200000).
constexpr uint64_t kDataBase  = 0x80020000ull;
constexpr uint64_t kSlotBase  = 0x80021000ull;
constexpr int      kDataSize  = 2048;

// The tail of RAM: elements 0 and 1 of a 32-bit unit-stride load at this base
// are inside RAM, element 2 is not.
constexpr uint64_t kRamEdge   = 0x801FFFF8ull;

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

std::string Dec(uint64_t v) { return std::to_string(v); }
std::string U64(uint64_t value) { return mosaic::Hex(value); }

// ------------------------------------------------------------------- asm
class ProgImage {
 public:
  void Put(uint64_t addr, uint32_t word) { words_[addr] = word; }
  uint32_t Word(uint64_t addr) const {
    auto it = words_.find(addr);
    return (it == words_.end()) ? 0x0000006fu : it->second;   // jal x0, 0
  }

 private:
  std::map<uint64_t, uint32_t> words_;
};

class Asm {
 public:
  explicit Asm(uint64_t base) : base_(base) {}

  uint64_t pc() const { return base_ + 4ull * words_.size(); }
  const std::vector<uint32_t>& words() const { return words_; }
  size_t Here() const { return words_.size(); }
  uint64_t AddrOf(size_t index) const { return base_ + 4ull * index; }

  static uint32_t R(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3,
                    uint32_t rd, uint32_t op) {
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t I(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd,
                    uint32_t op) {
    return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | (rs1 << 15) |
           (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t S(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3,
                    uint32_t op) {
    const uint32_t u = static_cast<uint32_t>(imm);
    return (((u >> 5) & 0x7Fu) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
           ((u & 0x1Fu) << 7) | op;
  }
  static uint32_t U(uint32_t imm20, uint32_t rd, uint32_t op) {
    return (imm20 << 12) | (rd << 7) | op;
  }
  static uint32_t B(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3,
                    uint32_t op) {
    const uint32_t u = static_cast<uint32_t>(imm);
    return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | (rs2 << 20) |
           (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xFu) << 8) |
           (((u >> 11) & 1u) << 7) | op;
  }

  static void CheckDisp(const char* what, int32_t imm) {
    if ((imm < -2048) || (imm > 2047)) {
      Fail("vec-case assembler", std::string(what) + " displacement " +
           std::to_string(imm) + " does not fit the signed 12-bit immediate");
    }
  }

  void Addi(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 0, rd, 0x13)); }
  void Ori(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 6, rd, 0x13)); }
  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x00, rs2, rs1, 0, rd, 0x33)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void Lui(uint32_t rd, uint32_t imm20) { Emit(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm) {
    CheckDisp("ld", imm);
    Emit(I(imm, rs1, 3, rd, 0x03));
  }
  void Lw(uint32_t rd, uint32_t rs1, int32_t imm) {
    CheckDisp("lw", imm);
    Emit(I(imm, rs1, 2, rd, 0x03));
  }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm) {
    CheckDisp("sd", imm);
    Emit(S(imm, rs2, rs1, 3, 0x23));
  }
  void Sw(uint32_t rs2, uint32_t rs1, int32_t imm) {
    CheckDisp("sw", imm);
    Emit(S(imm, rs2, rs1, 2, 0x23));
  }
  void Fld(uint32_t fd, uint32_t rs1, int32_t imm) {
    CheckDisp("fld", imm);
    Emit(I(imm, rs1, 3, fd, 0x07));
  }
  void Fsd(uint32_t fs2, uint32_t rs1, int32_t imm) {
    CheckDisp("fsd", imm);
    Emit(S(imm, fs2, rs1, 3, 0x27));
  }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t offset) {
    Emit(B(offset, rs2, rs1, 1, 0x63));
  }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) { Emit(I(csr, rs1, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) { Emit(I(csr, rs1, 2, rd, 0x73)); }
  void Csrr(uint32_t rd, uint32_t csr) { Csrrs(rd, csr, 0); }
  void Mret() { Emit(0x30200073u); }
  void JalSelf() { Emit(0x0000006fu); }
  void JalX0(uint32_t rd, int32_t offset) {
    // J-type immediate, encoding bits [20:1] of the offset.
    const uint32_t u = static_cast<uint32_t>(offset);
    Emit((((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
         (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6f);
  }

  // Load an absolute 64-bit address PC-relative.
  void LaAbs(uint32_t rd, uint64_t target) {
    const int64_t delta = static_cast<int64_t>(target) - static_cast<int64_t>(pc());
    const uint32_t lo = static_cast<uint32_t>(delta) & 0xFFFu;
    const uint32_t hi = static_cast<uint32_t>((delta + 0x800) >> 12) & 0xFFFFFu;
    Emit(U(hi, rd, 0x17));
    Emit(I(static_cast<int32_t>(lo) - ((lo & 0x800u) ? 0x1000 : 0), rd, 0, rd, 0x13));
  }

  // ------------------------------------------------------------- V encodings
  // vsetvli rd, rs1, vtypei. vtypei is the 11-bit argument at insn[30:20];
  // bit31 is 0 for the vsetvli form.
  void Vsetvli(uint32_t rd, uint32_t rs1, uint32_t vtypei) {
    Emit(((vtypei & 0x7FFu) << 20) | (rs1 << 15) | (7u << 12) | (rd << 7) | 0x57);
  }
  // vle32.v vd, (rs1)  -- unit-stride, width 32, unmasked (vm=1).
  void Vle32(uint32_t vd, uint32_t rs1) {
    Emit((1u << 25) | (rs1 << 15) | (6u << 12) | (vd << 7) | 0x07);
  }
  // vse32.v vs3, (rs1).
  void Vse32(uint32_t vs3, uint32_t rs1) {
    Emit((1u << 25) | (rs1 << 15) | (6u << 12) | (vs3 << 7) | 0x27);
  }
  // vle16.v / vse16.v -- funct3 101 selects EEW = 16, which is what lets an
  // e16,m1 configuration hold VLMAX = 128/16 = 8 elements, the eight-lane
  // workload the lane-quota case needs.
  void Vle16(uint32_t vd, uint32_t rs1) {
    Emit((1u << 25) | (rs1 << 15) | (5u << 12) | (vd << 7) | 0x07);
  }
  void Vse16(uint32_t vs3, uint32_t rs1) {
    Emit((1u << 25) | (rs1 << 15) | (5u << 12) | (vs3 << 7) | 0x27);
  }
  // vadd.vv vd, vs2, vs1  -- OPIVV, funct6 000000, vm=1.
  void VaddVv(uint32_t vd, uint32_t vs2, uint32_t vs1) {
    Emit((1u << 25) | (vs2 << 20) | (vs1 << 15) | (0u << 12) | (vd << 7) | 0x57);
  }
  // vfadd.vv vd, vs2, vs1 -- OPFVV, funct6 000000, funct3 001, vm=1. The
  // funct3 is the *class* selector (OPFVV/OPFVF) and carries no rounding mode;
  // the vector FP instructions use the dynamic `frm`.
  void VfaddVv(uint32_t vd, uint32_t vs2, uint32_t vs1) {
    Emit((1u << 25) | (vs2 << 20) | (vs1 << 15) | (1u << 12) | (vd << 7) | 0x57);
  }

  // ------------------------------------------------- FP namespace moves
  // fmv.w.x fd, rs1 (FMV.W.X): the scalar preload path -- a value the program
  // built in an integer register becomes a boxed single in f[fd]. fmv.x.w is
  // its read-back. Both are FP instructions (FS must be non-Off).
  void FmvWX(uint32_t fd, uint32_t rs1) {
    Emit(R(0x78, 0, rs1, 0, fd, 0x53));
  }
  void FmvXW(uint32_t rd, uint32_t fs1) {
    Emit(R(0x70, 0, fs1, 0, rd, 0x53));
  }

  // ------------------------------------------------- the full OPFVV/OPFVF space
  // One emitter for every vector-FP encoding the decode arm knows: `f6` is the
  // funct6, `f3` the class (1 = OPFVV .vv, 5 = OPFVF .vf), `vm` the mask bit,
  // and `vs1` whatever the encoding puts in the rs1 field -- a vector register
  // number, an FP scalar's register number, or an operation selector.
  void VfOp(uint32_t vd, uint32_t vs2, uint32_t vs1, uint32_t f6, uint32_t f3,
            bool vm) {
    Emit(((f6 & 0x3Fu) << 26) | ((vm ? 1u : 0u) << 25) | (vs2 << 20) |
         (vs1 << 15) | (f3 << 12) | (vd << 7) | 0x57);
  }
  // vfadd.vf vd, vs2, rs1 -- the scalar is f[rs1].
  void VfaddVf(uint32_t vd, uint32_t vs2, uint32_t rs1, bool vm) {
    VfOp(vd, vs2, rs1, 0x00u, 5u, vm);
  }
  // vfmacc.vv / vfmacc.vf -- the accumulate form, old destination is the addend.
  void VfmaccVv(uint32_t vd, uint32_t vs2, uint32_t vs1, bool vm) {
    VfOp(vd, vs2, vs1, 0x2Cu, 1u, vm);
  }
  void VfmaccVf(uint32_t vd, uint32_t vs2, uint32_t rs1, bool vm) {
    VfOp(vd, vs2, rs1, 0x2Cu, 5u, vm);
  }
  // vfwadd.wv / vfwsub.wv -- the .w forms: vs2 is already the wide operand.
  void VfwaddWv(uint32_t vd, uint32_t vs2, uint32_t vs1, bool vm) {
    VfOp(vd, vs2, vs1, 0x34u, 1u, vm);
  }
  void VfwsubWv(uint32_t vd, uint32_t vs2, uint32_t vs1, bool vm) {
    VfOp(vd, vs2, vs1, 0x36u, 1u, vm);
  }
  // vfwadd.vf -- the widening add with the narrow scalar f[rs1].
  void VfwaddVf(uint32_t vd, uint32_t vs2, uint32_t rs1, bool vm) {
    VfOp(vd, vs2, rs1, 0x30u, 5u, vm);
  }
  // The conversion group selector (OPFVV only): vfncvt.rod.f.f.w is 0x15.
  void VfncvtRod(uint32_t vd, uint32_t vs2, bool vm) {
    VfOp(vd, vs2, 0x15u, 0x12u, 1u, vm);
  }
  // vfmerge.vfm vd, vs2, rs1, v0.t (OPFVF, vm=0 -- the masked form is the only
  // merge form) and vfmv.v.f vd, rs1 (OPFVF, vm=1, vs2=v0). Both take the FP
  // scalar f[rs1]; they share funct6 0x17, and every other field pattern of
  // it is reserved.
  void VfmergeVfm(uint32_t vd, uint32_t vs2, uint32_t rs1, bool vm) {
    VfOp(vd, vs2, rs1, 0x17u, 5u, vm);
  }
  void VfmvVf(uint32_t vd, uint32_t rs1) {
    VfOp(vd, 0u, rs1, 0x17u, 5u, true);
  }
  // vfmv.f.s rd, vs2 (OPFVV, vm=1, rs1=0) and vfmv.s.f vd, rs1 (OPFVF, vm=1,
  // vs2=0). One register in, one f register (or one element) out.
  void VfmvFs(uint32_t rd, uint32_t vs2) {
    VfOp(rd, vs2, 0u, 0x10u, 1u, true);
  }
  void VfmvSf(uint32_t vd, uint32_t rs1) {
    VfOp(vd, 0u, rs1, 0x10u, 5u, true);
  }
  // vfsqrt.v vd, vs2 (OPFVV, selector 0x00 in the rs1 field) and vfclass.v
  // (selector 0x10). The OPFVF encodings of funct6 0x13 are reserved.
  void VfsqrtV(uint32_t vd, uint32_t vs2, bool vm) {
    VfOp(vd, vs2, 0x00u, 0x13u, 1u, vm);
  }
  void VfclassV(uint32_t vd, uint32_t vs2, bool vm) {
    VfOp(vd, vs2, 0x10u, 0x13u, 1u, vm);
  }
  // ------------------------------------------------------------- Zvbb (I-093)
  // vandn.vv (OPIVV funct6 000001) and the two rotates (vror/vrol, funct6
  // 010100/010101 on OPIVV, and vror.vi on OPIVI).
  void VandnVv(uint32_t vd, uint32_t vs2, uint32_t vs1) {
    Emit((1u << 25) | (0x01u << 26) | (vs2 << 20) | (vs1 << 15) | (0u << 12) |
         (vd << 7) | 0x57);
  }
  void VrorVv(uint32_t vd, uint32_t vs2, uint32_t vs1) {
    Emit((1u << 25) | (0x14u << 26) | (vs2 << 20) | (vs1 << 15) | (0u << 12) |
         (vd << 7) | 0x57);
  }
  void VrolVv(uint32_t vd, uint32_t vs2, uint32_t vs1) {
    Emit((1u << 25) | (0x15u << 26) | (vs2 << 20) | (vs1 << 15) | (0u << 12) |
         (vd << 7) | 0x57);
  }
  // vwsll.vv (OPIVV funct6 110101): the destination is a 2*SEW group.
  void VwsllVv(uint32_t vd, uint32_t vs2, uint32_t vs1) {
    Emit((1u << 25) | (0x35u << 26) | (vs2 << 20) | (vs1 << 15) | (0u << 12) |
         (vd << 7) | 0x57);
  }
  // The OPMVV funct6 010010 group: the rs1 field is the operation selector,
  // not a register. `sel` names the operation (8 vbrev8, 9 vrev8, 0xA vbrev,
  // 0xC vclz, 0xD vctz, 0xE vcpop); any other value is reserved and must be
  // refused.
  void VbitmanSel(uint32_t vd, uint32_t vs2, uint32_t sel) {
    Emit((1u << 25) | (0x12u << 26) | (vs2 << 20) | (sel << 15) | (2u << 12) |
         (vd << 7) | 0x57);
  }
  void VbitmanV(uint32_t vd, uint32_t vs2, uint32_t sel) {
    VbitmanSel(vd, vs2, sel);
  }
  // vle8.v / vse8.v -- EEW = 8, the width a mask register is transferred at.
  void Vle8(uint32_t vd, uint32_t rs1) {
    Emit((1u << 25) | (rs1 << 15) | (0u << 12) | (vd << 7) | 0x07);
  }
  void Vse8(uint32_t vs3, uint32_t rs1) {
    Emit((1u << 25) | (rs1 << 15) | (0u << 12) | (vs3 << 7) | 0x27);
  }
  // vle64.v / vse64.v -- EEW = 64 (funct3 111), the widening load direction.
  void Vle64(uint32_t vd, uint32_t rs1) {
    Emit((1u << 25) | (rs1 << 15) | (7u << 12) | (vd << 7) | 0x07);
  }
  void Vse64(uint32_t vs3, uint32_t rs1) {
    Emit((1u << 25) | (rs1 << 15) | (7u << 12) | (vs3 << 7) | 0x27);
  }
  // The three mask-prefix ops: OPMVV, funct6 010100, funct3 010. `rs1_op`
  // names the operation in the rs1 field (1 = vmsbf, 2 = vmsof, 3 = vmsif);
  // the field is not a GPR operand. `masked` selects the v0.t form (vm = 0).
  void VmaskPrefix(uint32_t vd, uint32_t vs2, uint32_t rs1_op, bool masked) {
    Emit((0x14u << 26) | ((masked ? 0u : 1u) << 25) | (vs2 << 20) |
         (rs1_op << 15) | (2u << 12) | (vd << 7) | 0x57);
  }
  // Mask-register logical: OPMVV, funct6 011xxx, always unmasked (vm = 1).
  void VmaskLog(uint32_t vd, uint32_t vs2, uint32_t vs1, uint32_t funct6) {
    Emit((funct6 << 26) | (1u << 25) | (vs2 << 20) | (vs1 << 15) |
         (2u << 12) | (vd << 7) | 0x57);
  }

  // The exit protocol: `sd 1, 0(tohost)`, then spin.
  void Exit() {
    Addi(5, 0, 1);
    LaAbs(6, MOSAIC_TOHOST);
    Sd(5, 6, 0);
    JalSelf();
  }

  // Overwrite an already-emitted word (the entry jump to main).
  void Patch(size_t index, uint32_t word) { words_[index] = word; }

 private:
  void Emit(uint32_t w) { words_.push_back(w); }
  uint64_t base_;
  std::vector<uint32_t> words_;
};

// ---------------------------------------------------------------- geometry
struct Geometry {
  uint32_t xlen = 0;
  uint32_t retire_width = 0;
  uint32_t rob_entries = 0;
  uint64_t reset_vector = 0;
};

Geometry ReadGeometry(Vmosaic_core_tb* dut) {
  Geometry g;
  g.xlen = dut->o_geom_xlen_o;
  g.retire_width = dut->o_geom_retire_width_o;
  g.rob_entries = dut->o_geom_rob_entries_o;
  g.reset_vector = dut->o_geom_reset_vector_o;
  return g;
}

// ------------------------------------------------------------------ imem
class Imem {
 public:
  struct Request {
    uint64_t addr = 0;
    uint32_t id = 0;
    uint32_t epoch = 0;
  };
  explicit Imem(const ProgImage* img) : img_(img) {}
  bool HasResponse() const { return !ready_.empty(); }
  const Request& Response() const { return ready_.front(); }
  uint32_t ResponseWord() const { return img_->Word(ready_.front().addr); }
  void Accept(uint64_t addr, uint32_t id, uint32_t epoch) {
    inflight_.push_back(Entry{Request{addr, id, epoch}, 1});
  }
  void PopResponse() { ready_.pop_front(); }
  void Advance() {
    for (size_t i = 0; i < inflight_.size();) {
      if (--inflight_[i].left == 0) {
        ready_.push_back(inflight_[i].req);
        inflight_.erase(inflight_.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }

 private:
  struct Entry {
    Request req;
    int left = 0;
  };
  const ProgImage* img_;
  std::deque<Entry> inflight_;
  std::deque<Request> ready_;
};

// ----------------------------------------------------------------- harness
struct RunResult {
  uint64_t cycles = 0;
  uint64_t commits = 0;
  uint64_t vec_macro = 0;
  uint64_t vec_elem = 0;
  uint64_t vec_trap = 0;
  uint64_t vec_retire = 0;
  uint64_t vec_fault = 0;
  uint64_t vec_vtype = 0;
  uint64_t vec_vl = 0;
  uint64_t vec_vstart = 0;
  uint64_t vec_vcsr = 0;
  uint64_t vec_vlenb = 0;
  uint64_t vec_vlmax = 0;
  uint64_t vec_vill = 0;
  uint64_t vec_dbg0 = 0;
  uint64_t vec_dbg1 = 0;
  uint64_t vec_dbg2 = 0;
  uint64_t vec_lsu_req = 0;
  uint64_t vec_alu_elems = 0;
  uint64_t vec_chain_accept = 0;
  uint64_t vec_chain_refuse = 0;
  uint64_t vec_desc_alloc = 0;
  uint64_t vec_desc_release = 0;
  uint64_t vec_vrf_rd = 0;
  uint64_t vec_vrf_wr = 0;
  uint64_t vec_vrf_bad = 0;
  uint64_t vec_vrf_rows = 0;
  uint64_t vec_vrf_banks = 0;
  // The lane broker's evidence (I-059): the committed share, its generation,
  // the resize/acknowledgement counts, the per-lane element counts (lane 0 in
  // the least significant byte), and the two direct statements of the boundary
  // and acknowledgement rules.
  uint64_t lane_quota = 0;
  uint64_t lane_gen = 0;
  uint64_t lane_publish_ctr = 0;
  uint64_t lane_ack_req_ctr = 0;
  uint64_t lane_ack_ctr = 0;
  uint64_t lane_req_mid_macro_ctr = 0;
  uint64_t lane_pub_mid_macro_ctr = 0;
  uint64_t lane_abort_ctr = 0;
  uint32_t lane_elem[8] = {0, 0, 0, 0, 0, 0, 0, 0};
  uint64_t mstatus = 0;
  uint64_t mtvec = 0;
  uint64_t mepc = 0;
  uint64_t mcause = 0;
  uint64_t mtval = 0;
  std::vector<uint64_t> traps;
  std::vector<uint64_t> trap_tvals;
  mosaic::MemoryModel mem;

  uint64_t Slot(int index) {
    uint64_t value = 0;
    mem.Read(kSlotBase + 8ull * static_cast<uint64_t>(index), 8, &value);
    return value;
  }
  uint64_t Data64(uint64_t off) {
    uint64_t value = 0;
    mem.Read(kDataBase + off, 8, &value);
    return value;
  }
  uint32_t Data32(uint64_t off) {
    uint32_t value = 0;
    uint64_t v = 0;
    mem.Read(kDataBase + off, 4, &v);
    value = static_cast<uint32_t>(v);
    return value;
  }
  uint32_t Data16(uint64_t off) {
    uint64_t v = 0;
    mem.Read(kDataBase + off, 2, &v);
    return static_cast<uint32_t>(v & 0xFFFFull);
  }
  uint32_t At32(uint64_t addr) {
    uint64_t v = 0;
    mem.Read(addr, 4, &v);
    return static_cast<uint32_t>(v);
  }
  uint32_t At16(uint64_t addr) {
    uint64_t v = 0;
    mem.Read(addr, 2, &v);
    return static_cast<uint32_t>(v & 0xFFFFull);
  }
};

class Harness {
 public:
  Harness(Vmosaic_core_tb* dut, mosaic::Reporter* reporter, uint64_t max_cycles,
          const ProgImage* img, mosaic::MemoryModel* mem)
      : dut_(dut), max_cycles_(max_cycles), imem_(img), dmem_(mem) {
    (void)reporter;
  }

  void Phase(const std::string& name) { phase_ = name; }

  uint64_t Cycle(bool rst) {
    if (cycles_ >= max_cycles_) {
      Fail(phase_ + " at cycle " + Dec(cycles_),
           "max-cycles (" + Dec(max_cycles_) + ") exhausted");
    }
    mtime_ = kMtimeBase + cycles_;
    dut_->rst = rst ? 1 : 0;
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = mtime_;
    dut_->imem_req_ready_i = 1;
    dut_->imem_rsp_valid_i = imem_.HasResponse() ? 1 : 0;
    if (imem_.HasResponse()) {
      const Imem::Request& r = imem_.Response();
      dut_->imem_rsp_rdata_i = imem_.ResponseWord();
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = r.id;
      dut_->imem_rsp_epoch_i = r.epoch;
      dut_->imem_rsp_len_i = 4;
    } else {
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i = 0;
    }
    dut_->dmem_req_ready_i = 1;
    if (dmem_.HasResponse()) {
      const DataMem::Rsp& r = dmem_.CurrentResponse();
      dut_->dmem_rsp_valid_i = 1;
      dut_->dmem_rsp_rdata_i = r.rdata;
      dut_->dmem_rsp_fault_i = r.fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_valid_i = 0;
      dut_->dmem_rsp_rdata_i = 0;
      dut_->dmem_rsp_fault_i = 0;
    }
    for (unsigned c = 0; c < dut_->o_geom_clusters_o; ++c)
      dut_->arb_req_valid_i[c] = 0;
    dut_->arb_head_valid_i = 0;
    dut_->arb_head_retire_i = 0;
    dut_->lane_quota_req_i = resize_req_ ? 1 : 0;
    dut_->lane_quota_val_i = static_cast<uint8_t>(resize_val_ & 0xFu);
    dut_->eval();

    if (!rst) Observe();

    if (bus_reset_.MayAccept(rst, (dut_->imem_req_valid_o != 0) &&
                                      (dut_->imem_req_ready_i != 0))) {
      imem_.Accept(dut_->imem_req_addr_o, dut_->imem_req_id_o, dut_->imem_req_epoch_o);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->imem_rsp_valid_i != 0) &&
        (dut_->imem_rsp_ready_o != 0)) {
      imem_.PopResponse();
    }
    imem_.Advance();

    if (bus_reset_.MayAccept(rst, (dut_->dmem_req_valid_o != 0) &&
                                      (dut_->dmem_req_ready_i != 0))) {
      DataMem::Request r;
      r.we = dut_->dmem_req_we_o != 0;
      r.addr = dut_->dmem_req_addr_o;
      r.size = dut_->dmem_req_size_o;
      r.wstrb = dut_->dmem_req_wstrb_o;
      r.wdata = dut_->dmem_req_wdata_o;
      dmem_.Accept(r, cycles_);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->dmem_rsp_valid_i != 0) &&
        (dut_->dmem_rsp_ready_o != 0)) {
      dmem_.PopResponse();
    }
    dmem_.Advance();

    dut_->clk = 0;
    dut_->eval();
    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    return ++cycles_;
  }

  void Reset(int cycles) {
    for (int i = 0; i < cycles; i++) Cycle(true);
  }

  uint64_t cycles() const { return cycles_; }
  const std::vector<uint64_t>& trap_pcs() const { return trap_pcs_; }
  const std::vector<uint64_t>& trap_tvals() const { return trap_tvals_; }

  void Observe() {
    if (dut_->o_commit_o != retires_) {
      // The retire counter is the core's own count of retired instructions; a
      // disagreement is a core bug, not a vector one, so it is reported.
      Fail(phase_ + " at cycle " + Dec(cycles_),
           "the retire counter equals the retirement events published: counter=" +
               Dec(dut_->o_commit_o) + " events=" + Dec(retires_));
    }
    if (dut_->o_trap_valid_o != 0) {
      trap_pcs_.push_back(dut_->o_trap_epc_o);
      trap_tvals_.push_back(dut_->o_trap_tval_o);
      if (dut_->o_trap_is_irq_o != 0) {
        Fail(phase_ + " at cycle " + Dec(cycles_),
             "an interrupt was taken; the case drives none");
      }
    }
    const uint32_t mask =
        (g_.retire_width >= 32) ? 0xFFFFFFFFu : ((1u << g_.retire_width) - 1u);
    const uint32_t got_mask = static_cast<uint32_t>(dut_->ev_valid_o) & mask;
    for (uint32_t lane = 0; lane < g_.retire_width && lane < 32; lane++) {
      if ((got_mask & (1u << lane)) == 0) continue;
      if (mosaic::PackedField(dut_->ev_trap_o, lane, 1) != 0) continue;
      retires_++;
    }
    ProgressCheck();
  }


  void SetGeometry(const Geometry& g) {
    g_ = g;
    g_.retire_width = (g_.retire_width == 0) ? 1 : g_.retire_width;
  }

  // The lane-quota request presented to the core on the next Cycle. A held
  // request is idempotent, so the driver may simply keep it asserted until the
  // broker commits it.
  void SetResize(bool req, uint32_t val) {
    resize_req_ = req;
    resize_val_ = val;
  }

 private:
  static constexpr uint64_t kMtimeBase = 0x100000000ull;
  Vmosaic_core_tb* dut_;
  uint64_t max_cycles_;
  Imem imem_;
  DataMem dmem_;
  mosaic::BusResetGate bus_reset_;
  Geometry g_;
  std::string phase_ = "init";
  uint64_t cycles_ = 0;
  uint64_t retires_ = 0;
  uint64_t mtime_ = 0;
  uint64_t last_progress_ = 0;
  std::vector<uint64_t> trap_pcs_;
  std::vector<uint64_t> trap_tvals_;

  void ProgressCheck() {
    const bool progressed = (dut_->o_commit_o != last_commit_) ||
                            (dut_->o_trap_valid_o != 0) ||
                            (dut_->o_dbg_alloc_ctr_o != last_alloc_);
    last_commit_ = dut_->o_commit_o;
    last_alloc_ = dut_->o_dbg_alloc_ctr_o;
    if (progressed) {
      last_progress_ = cycles_;
      return;
    }
    if (cycles_ - last_progress_ > kStallCycles) {
      Fail(phase_ + " at cycle " + Dec(cycles_), "stalled");
    }
  }
  uint32_t last_commit_ = 0;
  uint32_t last_alloc_ = 0;
  bool resize_req_ = false;
  uint32_t resize_val_ = 0;
};

// ------------------------------------------------------------------ program
struct Scenario {
  ProgImage image;
  std::vector<uint8_t> data = std::vector<uint8_t>(kDataSize, 0);
  std::map<uint64_t, uint8_t> extra;

  void Put64(uint64_t off, uint64_t value) {
    if (off + 8 > static_cast<uint64_t>(kDataSize)) {
      Fail("scenario data", "word at offset " + Dec(off) + " leaves the block");
    }
    for (unsigned i = 0; i < 8; i++) {
      data[off + i] = static_cast<uint8_t>((value >> (8 * i)) & 0xFFu);
    }
  }
  void Put32(uint64_t off, uint32_t value) {
    if (off + 4 > static_cast<uint64_t>(kDataSize)) {
      Fail("scenario data", "word at offset " + Dec(off) + " leaves the block");
    }
    for (unsigned i = 0; i < 4; i++) {
      data[off + i] = static_cast<uint8_t>((value >> (8 * i)) & 0xFFu);
    }
  }
  void Put16(uint64_t off, uint16_t value) {
    if (off + 2 > static_cast<uint64_t>(kDataSize)) {
      Fail("scenario data", "halfword at offset " + Dec(off) + " leaves the block");
    }
    for (unsigned i = 0; i < 2; i++) {
      data[off + i] = static_cast<uint8_t>((value >> (8 * i)) & 0xFFu);
    }
  }
  // A word outside the 2 KiB block (the tail of RAM), written into RAM directly.
  void PutAbs64(uint64_t addr, uint64_t value) {
    for (unsigned i = 0; i < 8; i++) {
      extra[addr + i] = static_cast<uint8_t>((value >> (8 * i)) & 0xFFu);
    }
  }
  void PutAbs32(uint64_t addr, uint32_t value) {
    for (unsigned i = 0; i < 4; i++) {
      extra[addr + i] = static_cast<uint8_t>((value >> (8 * i)) & 0xFFu);
    }
  }
};

void FillRun(Vmosaic_core_tb* dut, Harness* harness, mosaic::MemoryModel* mem,
             RunResult* out);

RunResult Execute(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                  const Geometry& g, const std::string& name,
                  const Scenario& sc) {
  mosaic::MemoryModel mem;
  for (int i = 0; i < kDataSize; i++) {
    if (sc.data[i] == 0) continue;
    mem.Write(kDataBase + static_cast<uint64_t>(i), 1, sc.data[i]);
  }
  for (const auto& kv : sc.extra) {
    mem.Write(kv.first, 1, kv.second);
  }
  const ProgImage& image = sc.image;

  Harness harness(dut, reporter, kProgramCycles, &image, &mem);
  harness.SetGeometry(g);
  harness.Phase(name);
  dut->clk = 0;
  dut->rst = 1;
  dut->eval();
  harness.Reset(kResetCycles);
  while (!mem.finished() && harness.cycles() < kProgramCycles) {
    harness.Cycle(false);
  }
  for (int i = 0; i < 8; i++) harness.Cycle(false);
  if (!mem.finished()) {
    Fail(name, "the program never reached the exit protocol");
  }

  RunResult out;
  FillRun(dut, &harness, &mem, &out);
  return out;
}

// Collect every observable the case checks, in one place so a phase that drives
// the lane-quota port and a phase that does not report identically.
void FillRun(Vmosaic_core_tb* dut, Harness* harness, mosaic::MemoryModel* mem,
             RunResult* out) {
  out->cycles = harness->cycles();
  out->commits = dut->o_commit_o;
  out->vec_macro = dut->o_vec_macro_ctr_o;
  out->vec_elem = dut->o_vec_elem_ctr_o;
  out->vec_trap = dut->o_vec_trap_ctr_o;
  out->vec_retire = dut->o_vec_retire_ctr_o;
  out->vec_fault = dut->o_vec_fault_ctr_o;
  out->vec_vtype = dut->o_vec_vtype_o;
  out->vec_vl = dut->o_vec_vl_o;
  out->vec_vstart = dut->o_vec_vstart_o;
  out->vec_vcsr = dut->o_vec_vcsr_o;
  out->vec_vlenb = dut->o_vec_vlenb_o;
  out->vec_vlmax = dut->o_vec_vlmax_o;
  out->vec_vill = dut->o_vec_vill_o;
  out->vec_dbg0 = dut->o_vec_dbg0_o;
  out->vec_dbg1 = dut->o_vec_dbg1_o;
  out->vec_dbg2 = dut->o_vec_dbg2_o;
  out->vec_lsu_req = dut->o_vec_lsu_req_ctr_o;
  out->vec_alu_elems = dut->o_vec_alu_elems_o;
  out->vec_chain_accept = dut->o_vec_chain_accept_ctr_o;
  out->vec_chain_refuse = dut->o_vec_chain_refuse_ctr_o;
  out->vec_desc_alloc = dut->o_vec_desc_alloc_ctr_o;
  out->vec_desc_release = dut->o_vec_desc_release_ctr_o;
  out->vec_vrf_rd = dut->o_vec_vrf_rd_ctr_o;
  out->vec_vrf_wr = dut->o_vec_vrf_wr_ctr_o;
  out->vec_vrf_bad = dut->o_vec_vrf_bad_ctr_o;
  out->vec_vrf_rows = dut->o_vec_vrf_rows_o;
  out->vec_vrf_banks = dut->o_vec_vrf_banks_o;
  out->lane_quota = dut->o_lane_quota_o;
  out->lane_gen = dut->o_lane_gen_o;
  out->lane_publish_ctr = dut->o_lane_publish_ctr_o;
  out->lane_ack_req_ctr = dut->o_lane_ack_req_ctr_o;
  out->lane_ack_ctr = dut->o_lane_ack_ctr_o;
  out->lane_req_mid_macro_ctr = dut->o_lane_req_mid_macro_ctr_o;
  out->lane_pub_mid_macro_ctr = dut->o_lane_pub_mid_macro_ctr_o;
  out->lane_abort_ctr = dut->o_lane_abort_ctr_o;
  for (int lane = 0; lane < 8; lane++) {
    out->lane_elem[lane] = static_cast<uint32_t>(dut->o_lane_elem_ctr_o[lane]);
  }
  out->mstatus = dut->o_csr_mstatus_o;
  out->mtvec = dut->o_csr_mtvec_o;
  out->mepc = dut->o_csr_mepc_o;
  out->mcause = dut->o_csr_mcause_o;
  out->mtval = dut->o_csr_mtval_o;
  out->traps = harness->trap_pcs();
  out->trap_tvals = harness->trap_tvals();
  out->mem = *mem;
}

// One committed quota change, with whether a vector macro was live at the
// moment it was committed. The shipping rule is that every change lands with
// `macro_live == false`; a change with a macro live is the mid-macro fail mode.
struct QuotaChange {
  uint64_t cycle = 0;
  uint32_t from = 0;
  uint32_t to = 0;
  bool macro_live = false;
  // The architectural configuration sampled in the cycle the change was
  // committed: the resize must not move either.
  uint64_t vl = 0;
  uint64_t vlenb = 0;
};

struct ResizeRun {
  RunResult run;
  std::vector<QuotaChange> changes;
};

// Run a program while driving the runtime lane-quota port. Two stimulus shapes:
//
//   * `boundary_mode == false`: present `start_quota` from the first cycle, so
//     the machine is already at that share before the first vector macro. Used
//     for the "two workloads at 4 lanes" configuration.
//   * `boundary_mode == true`: request 4 the first time a *unit* macro is live
//     (a change attempted inside a macro), and 8 again while a later macro is
//     live. Every committed change is recorded with whether a macro was live
//     when it landed, which is the boundary observation the case asserts on.
ResizeRun ExecuteResize(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                        const Geometry& g, const std::string& name,
                        const Scenario& sc, uint32_t start_quota,
                        bool boundary_mode) {
  mosaic::MemoryModel mem;
  for (int i = 0; i < kDataSize; i++) {
    if (sc.data[i] == 0) continue;
    mem.Write(kDataBase + static_cast<uint64_t>(i), 1, sc.data[i]);
  }
  for (const auto& kv : sc.extra) {
    mem.Write(kv.first, 1, kv.second);
  }
  const ProgImage& image = sc.image;

  Harness harness(dut, reporter, kProgramCycles, &image, &mem);
  harness.SetGeometry(g);
  harness.Phase(name);
  dut->clk = 0;
  dut->rst = 1;
  dut->eval();
  harness.Reset(kResetCycles);

  ResizeRun out;
  bool req = false;
  uint32_t val = start_quota;
  bool reqed1 = false;
  bool reqed2 = false;
  bool prev_live = false;
  uint32_t last_q = static_cast<uint32_t>(dut->o_lane_quota_o);
  uint32_t last_desc = static_cast<uint32_t>(dut->o_vec_desc_alloc_ctr_o);

  while (!mem.finished() && harness.cycles() < kProgramCycles) {
    if (!boundary_mode) {
      req = true;
      val = start_quota;
    } else if (!reqed1) {
      // The first unit macro is live: this is a resize attempted *inside* a
      // macro, which must land only at the boundary after it drains.
      if (prev_live && (last_desc >= 1)) {
        req = true;
        val = kReducedQuota;
        reqed1 = true;
      }
    } else if (!reqed2) {
      if ((last_q == kReducedQuota) && prev_live && (last_desc >= 2)) {
        val = kPhysicalVecSlots;
        reqed2 = true;
      }
    }
    harness.SetResize(req, val);
    harness.Cycle(false);

    const uint32_t q = static_cast<uint32_t>(dut->o_lane_quota_o);
    if (q != last_q) {
      QuotaChange change;
      change.cycle = harness.cycles();
      change.from = last_q;
      change.to = q;
      // `prev_live` is the macro-live state observed at the end of the cycle
      // before the change was committed -- the cycle the request that caused it
      // was presented.
      change.macro_live = prev_live;
      change.vl = dut->o_vec_vl_o;
      change.vlenb = dut->o_vec_vlenb_o;
      out.changes.push_back(change);
      last_q = q;
    }
    prev_live = (dut->o_lane_macro_live_o != 0);
    last_desc = static_cast<uint32_t>(dut->o_vec_desc_alloc_ctr_o);
  }
  for (int i = 0; i < 8; i++) harness.Cycle(false);
  if (!mem.finished()) {
    Fail(name, "the program never reached the exit protocol");
  }
  FillRun(dut, &harness, &mem, &out.run);
  return out;
}

void Check(mosaic::Reporter* reporter, bool ok, const std::string& what) {
  reporter->Check(ok, what);
}

// The 32-bit data pattern of the arrays. The host model of `vadd.vv` over
// 32-bit lanes is C's uint32_t addition.
constexpr uint32_t kA[4] = {0x00000001u, 0x7FFFFFFFu, 0xFFFFFFFFu, 0x12345678u};
constexpr uint32_t kB[4] = {0x00000002u, 0x00000001u, 0x00000003u, 0x0FEDCBA9u};
constexpr uint32_t kC2Prefix[2] = {0xAAAAAAAAu, 0xBBBBBBBBu};
constexpr uint32_t kC2Tail[2]   = {0xCCCCCCCCu, 0xDDDDDDDDu};

uint32_t Vadd32(uint32_t a, uint32_t b) { return a + b; }

// ============================================================================
// Phase 1: mstatus.VS = Off traps, then software enables vector state.
// ============================================================================
void PhaseVsOff(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                const Geometry& g, const std::string& name) {
  Asm asm_(g.reset_vector);
  Scenario sc;

  // The handler first, so its address is known before the main code is emitted.
  const uint32_t csr_mstatus = 0x300, csr_mtvec = 0x305, csr_mcause = 0x342,
                 csr_mepc = 0x341, csr_mtval = 0x343;

  // word 0: jal x0, main
  asm_.JalX0(0, 0);   // patched below
  const size_t handler_at = asm_.Here();
  asm_.Csrr(5, csr_mcause);
  asm_.LaAbs(6, kSlotBase);
  asm_.Sd(5, 6, 0);
  asm_.Csrr(5, csr_mepc);
  asm_.Sd(5, 6, 8);
  asm_.Csrr(5, csr_mtval);
  asm_.Sd(5, 6, 16);
  asm_.Csrr(5, csr_mepc);
  asm_.Addi(5, 5, 4);
  asm_.Csrrw(0, csr_mepc, 5);   // skip the faulting instruction
  asm_.Mret();

  const size_t main_at = asm_.Here();
  // Install the handler.
  asm_.LaAbs(5, asm_.AddrOf(handler_at));
  asm_.Csrrw(0, csr_mtvec, 5);
  // VS is Off at reset: a vsetvli must trap with an illegal instruction.
  asm_.Vsetvli(7, 0, 0x10);   // e32, m1
  // Software enables vector state (VS = Initial, 1 << 9).
  asm_.Csrr(5, csr_mstatus);
  asm_.Ori(5, 5, 0x200);
  asm_.Csrrw(0, csr_mstatus, 5);
  // The same instruction now commits; rd (x7) receives vl.
  asm_.Vsetvli(7, 0, 0x10);
  asm_.LaAbs(6, kSlotBase);
  asm_.Sd(7, 6, 24);           // vl
  asm_.Csrr(5, 0xC21);         // vtype
  asm_.Sd(5, 6, 32);
  asm_.Csrr(5, 0xC22);         // vlenb
  asm_.Sd(5, 6, 40);
  asm_.Csrr(5, csr_mstatus);
  asm_.Sd(5, 6, 48);
  asm_.Exit();

  // Patch the entry jump to main.
  const int32_t delta = static_cast<int32_t>(asm_.AddrOf(main_at) -
                                             asm_.AddrOf(0));
  std::vector<uint32_t> words = asm_.words();
  const uint32_t u = static_cast<uint32_t>(delta);
  words[0] = (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
             (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | 0x6f;
  for (size_t i = 0; i < words.size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, words[i]);
  }

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.size() == 1, name + ": exactly one trap is taken");
  Check(reporter, run.mcause == 2,
        name + ": the VS=Off vector instruction traps illegal, mcause=" +
            Dec(run.mcause));
  Check(reporter, run.vec_trap == 1,
        name + ": the vector engine counted exactly one trap, got " +
            Dec(run.vec_trap));
  Check(reporter, run.vec_retire == 1,
        name + ": exactly one vector macro retired (the enabled vsetvli), got " +
            Dec(run.vec_retire));
  Check(reporter, run.vec_elem == 0,
        name + ": no element was executed by a vset, got " + Dec(run.vec_elem));
  Check(reporter, run.Slot(3) == 4,
        name + ": vl after vsetvli e32,m1 is VLMAX=4, got " + Dec(run.Slot(3)));
  Check(reporter, (run.Slot(4) & 0xFFull) == 0x10,
        name + ": vtype low byte is the committed argument, got " + Dec(run.Slot(4)));
  Check(reporter, run.Slot(5) == 16,
        name + ": vlenb is 16, got " + Dec(run.Slot(5)));
  Check(reporter, ((run.Slot(6) >> 9) & 3ull) == 3ull,
        name + ": mstatus.VS is Dirty after the vector instruction, got " +
            Dec((run.Slot(6) >> 9) & 3ull));
  Check(reporter, run.vec_vlenb == 16,
        name + ": the core's vlenb read-back is 16, got " + Dec(run.vec_vlenb));
}

// ============================================================================
// Phase 2: load, load, vadd.vv, store -- the architectural result against the
// host model, and positive evidence the vector path executed.
// ============================================================================
RunResult PhaseArith(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                     const Geometry& g, const std::string& name) {
  Asm asm_(g.reset_vector);
  Scenario sc;
  const uint64_t a_addr = kDataBase + 0;
  const uint64_t b_addr = kDataBase + 16;
  const uint64_t c_addr = kDataBase + 32;
  for (int i = 0; i < 4; i++) {
    sc.Put32(static_cast<uint64_t>(i) * 4, kA[i]);
    sc.Put32(16 + static_cast<uint64_t>(i) * 4, kB[i]);
  }

  const uint32_t csr_mstatus = 0x300;
  asm_.LaAbs(10, a_addr);
  asm_.LaAbs(11, b_addr);
  asm_.LaAbs(12, c_addr);
  asm_.Csrr(5, csr_mstatus);
  asm_.Ori(5, 5, 0x200);
  asm_.Csrrw(0, csr_mstatus, 5);
  asm_.Vsetvli(7, 0, 0x10);    // e32, m1 -> vl = 4
  asm_.Vle32(0, 10);           // v0 = A
  asm_.Vle32(1, 11);           // v1 = B
  asm_.VaddVv(2, 0, 1);        // v2 = v0 + v1
  asm_.Vse32(2, 12);           // C = v2
  asm_.LaAbs(6, kSlotBase);
  asm_.Sd(7, 6, 0);            // vl
  asm_.Csrr(5, 0xC20);
  asm_.Sd(5, 6, 8);            // vl CSR
  asm_.Csrr(5, csr_mstatus);
  asm_.Sd(5, 6, 16);           // mstatus
  asm_.Exit();
  for (size_t i = 0; i < asm_.words().size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, asm_.words()[i]);
  }

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.empty(), name + ": no trap is taken");
  for (int i = 0; i < 4; i++) {
    const uint32_t got = run.Data32(32 + static_cast<uint64_t>(i) * 4);
    const uint32_t want = Vadd32(kA[i], kB[i]);
    Check(reporter, got == want,
          name + ": C[" + std::to_string(i) + "] = A+B, expected " +
              Dec(want) + " got " + Dec(got));
  }
  Check(reporter, run.Slot(0) == 4,
        name + ": vsetvli returned VLMAX=4, got " + Dec(run.Slot(0)));
  Check(reporter, run.Slot(1) == 4,
        name + ": the vl CSR reads 4, got " + Dec(run.Slot(1)));
  Check(reporter, ((run.Slot(2) >> 9) & 3ull) == 3ull,
        name + ": mstatus.VS is Dirty, got " + Dec((run.Slot(16) >> 9) & 3ull));
  // The vector path was actually taken.
  Check(reporter, run.vec_retire == 5,
        name + ": five vector macros retired, got " + Dec(run.vec_retire));
  Check(reporter, run.vec_elem == 16,
        name + ": sixteen element completions were accepted, got " +
            Dec(run.vec_elem));
  Check(reporter, run.vec_chain_refuse == 0,
        name + ": the chaining network refused no element packet, got " +
            Dec(run.vec_chain_refuse));
  Check(reporter, run.vec_desc_alloc == 4,
        name + ": four vector descriptors were allocated (load, load, add, "
               "store), got " + Dec(run.vec_desc_alloc));
  Check(reporter, run.vec_desc_release == 4,
        name + ": every allocated descriptor was released, got " +
            Dec(run.vec_desc_release));
  Check(reporter, run.vec_vrf_bad == 0,
        name + ": the VRF refused no read, got " + Dec(run.vec_vrf_bad));
  Check(reporter, run.vec_alu_elems == 4,
        name + ": the ALU wrote four elements, got " + Dec(run.vec_alu_elems));
  return run;
}

// ============================================================================
// Phase 2b: a legal narrow vector load. RVV 1.0 selects a memory
// instruction's EEW from its encoding, so `vle8.v` under vtype.SEW = 32
// (EMUL = 1/4) is legal; the delivered core refused EEW != SEW. The load must
// transfer bytes, and the store of the same narrow width must round-trip them.
// A widening EEW that RVV forbids (here SEW=8, LMUL=8, vle64 -> EMUL = 64 > 8)
// must still trap.
// ============================================================================
void PhaseNarrowLoad(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                     const Geometry& g, const std::string& name) {
  const uint32_t csr_mstatus = 0x300, csr_mtvec = 0x305, csr_mepc = 0x341,
                 csr_mcause = 0x342;

  // ---- the legal narrow load/store ----------------------------------------
  {
    Asm asm_(g.reset_vector);
    Scenario sc;
    const uint64_t a_addr = kDataBase + 0;
    const uint64_t b_addr = kDataBase + 16;
    const uint64_t zero_addr = kDataBase + 32;   // 16 bytes of zeros in the block
    // Four distinct bytes at A, plus a second nonzero word at A+4. Under the
    // narrow EEW=8 read, only one byte per element is transferred (vl=4 -> four
    // bytes); if the load had used vtype.SEW=32 it would have read the word at
    // A+4 as a second element. The store below is EEW=32, so the discriminator
    // is that v0's second 32-bit word stays zero.
    sc.data[0] = 0x11;
    sc.data[1] = 0x22;
    sc.data[2] = 0x33;
    sc.data[3] = 0x44;
    sc.data[4] = 0x55;
    sc.data[5] = 0x66;
    sc.data[6] = 0x77;
    sc.data[7] = 0x88;

    // A trap handler that records mcause and exits, so a wrongly-refused
    // narrow load fails a named check instead of running off the program.
    asm_.JalX0(0, 0);                 // patched to main below
    const size_t handler_at = asm_.Here();
    asm_.Csrr(5, csr_mcause);
    asm_.LaAbs(6, kSlotBase);
    asm_.Sd(5, 6, 32);                // 32: mcause of an unexpected trap
    asm_.Exit();

    const size_t main_at = asm_.Here();
    asm_.LaAbs(5, asm_.AddrOf(handler_at));
    asm_.Csrrw(0, csr_mtvec, 5);
    asm_.LaAbs(10, a_addr);
    asm_.LaAbs(11, b_addr);
    asm_.LaAbs(12, zero_addr);
    asm_.Csrr(5, csr_mstatus);
    asm_.Ori(5, 5, 0x200);       // VS = Initial
    asm_.Csrrw(0, csr_mstatus, 5);
    asm_.Vsetvli(7, 0, 0x10);    // e32, m1 -> vl = 4
    asm_.Vle32(0, 12);           // clear v0 to 16 defined zero bytes, so the
                                 // remaining words below are not stale state
    asm_.Vle8(0, 10);            // v0 = four bytes, EEW=8 < SEW=32
    asm_.Vse32(0, 11);           // store v0 at EEW=32, so the element layout
                                 // of the narrow load is observable
    asm_.LaAbs(6, kSlotBase);
    asm_.Sd(7, 6, 0);            // vl
    asm_.Csrr(5, 0xC20);         // vl CSR
    asm_.Sd(5, 6, 8);
    asm_.Csrr(5, 0x009);         // vstart
    asm_.Sd(5, 6, 16);
    asm_.Exit();
    {
      const int32_t delta = static_cast<int32_t>(asm_.AddrOf(main_at) - asm_.AddrOf(0));
      std::vector<uint32_t> words = asm_.words();
      const uint32_t u = static_cast<uint32_t>(delta);
      words[0] = (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
                 (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | 0x6f;
      for (size_t i = 0; i < words.size(); i++) {
        sc.image.Put(g.reset_vector + 4ull * i, words[i]);
      }
    }

    RunResult run = Execute(dut, reporter, g, name + "-legal", sc);
    Check(reporter, run.traps.empty(),
          name + ": a legal narrow vle8.v under SEW=32 takes no trap");
    Check(reporter, run.Slot(0) == 4,
          name + ": vsetvli e32,m1 returned VLMAX=4, got " + Dec(run.Slot(0)));
    Check(reporter, run.Slot(1) == 4,
          name + ": the vl CSR reads 4, got " + Dec(run.Slot(1)));
    Check(reporter, run.Slot(2) == 0,
          name + ": the narrow load left vstart at 0, got " + Dec(run.Slot(2)));
    Check(reporter, run.vec_retire == 4,
          name + ": four vector macros retired (vsetvli, vle32, vle8, vse32), got " +
              Dec(run.vec_retire));
    Check(reporter, run.vec_trap == 0,
          name + ": the vector engine counted no trap, got " + Dec(run.vec_trap));
    for (int i = 0; i < 4; i++) {
      uint64_t got = 0, want = 0;
      run.mem.Read(b_addr + static_cast<uint64_t>(i), 1, &got);
      run.mem.Read(a_addr + static_cast<uint64_t>(i), 1, &want);
      Check(reporter, got == want,
            name + ": narrow round-trip byte " + std::to_string(i) +
                " = " + mosaic::Hex(want, 2) + ", expected " + mosaic::Hex(want, 2) +
                " (got " + mosaic::Hex(got, 2) + ")");
    }
    // The bytes are exactly the source pattern (the load is not a no-op).
    uint64_t b0 = 0;
    run.mem.Read(b_addr, 1, &b0);
    Check(reporter, b0 == 0x11,
          name + ": the narrow load transferred the first source byte (0x11), got " +
              mosaic::Hex(b0, 2));
    // EEW=8 with vl=4 transfers exactly four bytes. The EEW=32 store of the
    // same register must therefore leave its second, third and fourth 32-bit
    // words zero; if the load had used SEW=32 it would have read A+4 as a second
    // element and the second word would be 0x88776655.
    for (int w = 1; w < 4; w++) {
      uint32_t word = 0;
      uint64_t v = 0;
      run.mem.Read(b_addr + static_cast<uint64_t>(w) * 4, 4, &v);
      word = static_cast<uint32_t>(v);
      Check(reporter, word == 0,
            name + ": the narrow load wrote only its four EEW=8 elements; B word " +
                std::to_string(w) + " = " + mosaic::Hex(word, 8) + ", expected 0");
    }
  }

  // ---- an EEW RVV 1.0 forbids must still trap -----------------------------
  {
    Asm asm_(g.reset_vector);
    Scenario sc;
    // word 0: jal x0, main (patched below); handler records mcause and skips
    // the faulting instruction.
    asm_.JalX0(0, 0);
    const size_t handler_at = asm_.Here();
    asm_.Csrr(5, csr_mcause);
    asm_.LaAbs(6, kSlotBase);
    asm_.Sd(5, 6, 0);
    asm_.Csrr(5, csr_mepc);
    asm_.Sd(5, 6, 8);
    asm_.Addi(5, 5, 4);
    asm_.Csrrw(0, csr_mepc, 5);
    asm_.Mret();

    const size_t main_at = asm_.Here();
    asm_.LaAbs(5, asm_.AddrOf(handler_at));
    asm_.Csrrw(0, csr_mtvec, 5);
    asm_.Csrr(5, csr_mstatus);
    asm_.Ori(5, 5, 0x200);
    asm_.Csrrw(0, csr_mstatus, 5);
    asm_.LaAbs(10, kDataBase + 0);
    asm_.Vsetvli(7, 0, 0x03);    // e8, m8 -> vl = 128
    asm_.Vle64(0, 10);           // EMUL = (64/8)*8 = 64 > 8: reserved
    asm_.LaAbs(6, kSlotBase);
    asm_.Sd(7, 6, 16);           // vl, if the vsetvli committed
    asm_.Exit();

    const int32_t delta = static_cast<int32_t>(asm_.AddrOf(main_at) - asm_.AddrOf(0));
    std::vector<uint32_t> words = asm_.words();
    const uint32_t u = static_cast<uint32_t>(delta);
    words[0] = (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
               (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | 0x6f;
    for (size_t i = 0; i < words.size(); i++) {
      sc.image.Put(g.reset_vector + 4ull * i, words[i]);
    }

    RunResult run = Execute(dut, reporter, g, name + "-illegal", sc);
    Check(reporter, run.traps.size() == 1,
          name + ": an EEW RVV 1.0 forbids traps exactly once, got " +
              Dec(static_cast<uint64_t>(run.traps.size())));
    Check(reporter, run.mcause == 2,
          name + ": the forbidden EEW is an illegal instruction, mcause=" +
              Dec(run.mcause));
    Check(reporter, run.Slot(0) == 2,
          name + ": the handler recorded mcause = 2, got " + Dec(run.Slot(0)));
    Check(reporter, run.vec_trap == 1,
          name + ": the vector engine counted exactly one trap, got " +
              Dec(run.vec_trap));
    Check(reporter, run.vec_elem == 0,
          name + ": the forbidden load executed no element, got " +
              Dec(run.vec_elem));
  }
}

// ============================================================================
// Phase 3: a load that faults at element 2, a precise trap, and a restart from
// `vstart` that keeps the committed prefix.
// ============================================================================
void PhaseRestart(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                  const Geometry& g, const std::string& name) {
  Asm asm_(g.reset_vector);
  Scenario sc;
  const uint64_t restart_buf = kDataBase + 64;
  const uint64_t c2_addr = kDataBase + 96;
  const uint32_t csr_mstatus = 0x300, csr_mtvec = 0x305, csr_mcause = 0x342,
                 csr_mepc = 0x341, csr_mtval = 0x343;

  // The tail of RAM holds the first two elements; the buffer the handler
  // repoints to holds all four.
  sc.PutAbs32(kRamEdge + 0, kC2Prefix[0]);
  sc.PutAbs32(kRamEdge + 4, kC2Prefix[1]);
  for (int i = 0; i < 4; i++) {
    const uint32_t v = (i < 2) ? kC2Prefix[i] : kC2Tail[i - 2];
    sc.Put32(64 + static_cast<uint64_t>(i) * 4, v);
  }

  asm_.JalX0(0, 0);   // patched below
  const size_t handler_at = asm_.Here();
  asm_.Csrr(5, csr_mcause);
  asm_.LaAbs(6, kSlotBase);
  asm_.Sd(5, 6, 0);
  asm_.Csrr(5, csr_mepc);
  asm_.Sd(5, 6, 8);
  asm_.Csrr(5, csr_mtval);
  asm_.Sd(5, 6, 16);
  asm_.Csrr(5, 0x008);          // vstart
  asm_.Sd(5, 6, 24);
  asm_.Add(10, 15, 0);          // a0 = a5 (the mapped buffer)
  asm_.Mret();                  // mepc unchanged: re-execute the load

  const size_t main_at = asm_.Here();
  asm_.LaAbs(5, asm_.AddrOf(handler_at));
  asm_.Csrrw(0, csr_mtvec, 5);
  asm_.Csrr(5, csr_mstatus);
  asm_.Ori(5, 5, 0x200);
  asm_.Csrrw(0, csr_mstatus, 5);
  asm_.Vsetvli(7, 0, 0x10);     // e32, m1 -> vl = 4
  asm_.LaAbs(10, kRamEdge);     // elements 0,1 in RAM; element 2 out of it
  asm_.LaAbs(15, restart_buf);  // the handler repoints the base here
  asm_.LaAbs(12, c2_addr);
  const size_t load_at = asm_.Here();
  asm_.Vle32(3, 10);            // faults at element 2; vstart = 2
  asm_.Vse32(3, 12);
  asm_.LaAbs(6, kSlotBase);
  asm_.Csrr(5, 0x008);
  asm_.Sd(5, 6, 32);            // vstart after the successful restart
  asm_.Sd(7, 6, 40);            // vl
  asm_.Exit();

  const int32_t delta = static_cast<int32_t>(asm_.AddrOf(main_at) - asm_.AddrOf(0));
  std::vector<uint32_t> words = asm_.words();
  const uint32_t u = static_cast<uint32_t>(delta);
  words[0] = (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
             (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | 0x6f;
  for (size_t i = 0; i < words.size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, words[i]);
  }

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.size() == 1, name + ": exactly one trap is taken");
  Check(reporter, run.mcause == 5,
        name + ": the faulting element raises a load access fault (5), got " +
            Dec(run.mcause));
  Check(reporter, run.Slot(3) == 2,
        name + ": vstart at the trap is the faulting element 2, got " +
            Dec(run.Slot(3)));
  Check(reporter, run.Slot(1) == g.reset_vector + 4ull * load_at,
        name + ": mepc names the faulting load, got " + Dec(run.Slot(1)));
  Check(reporter, run.Slot(2) == 0x80200000ull,
        name + ": mtval is the faulting element's address, got " +
            Dec(run.Slot(2)));
  Check(reporter, run.vec_fault == 1,
        name + ": the engine counted one vector fault, got " + Dec(run.vec_fault));
  Check(reporter, run.vec_elem == 8,
        name + ": the phase accepted eight element packets (two from the "
               "cancelled attempt's committed prefix, two from the restart, four "
               "from the store), got " + Dec(run.vec_elem));
  // The committed prefix survived and the restart completed from vstart.
  for (int i = 0; i < 4; i++) {
    const uint32_t got = run.Data32(96 + static_cast<uint64_t>(i) * 4);
    const uint32_t want = (i < 2) ? kC2Prefix[i] : kC2Tail[i - 2];
    Check(reporter, got == want,
          name + ": restarted v3[" + std::to_string(i) + "] expected " +
              Dec(want) + " got " + Dec(got));
  }
  Check(reporter, run.Slot(4) == 0,
        name + ": vstart is reset to 0 by the completed restart, got " +
            Dec(run.Slot(4)));
  Check(reporter, run.Slot(5) == 4,
        name + ": vl is still 4 after the restart, got " + Dec(run.Slot(5)));
  Check(reporter, run.vec_retire == 3,
        name + ": the vset, the restarted load and the store retired, got " + Dec(run.vec_retire));
}

// ============================================================================
// Phase 4: the scalar-equivalent computation, for the on/off comparison.
// ============================================================================
RunResult PhaseScalar(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                      const Geometry& g, const std::string& name) {
  Asm asm_(g.reset_vector);
  Scenario sc;
  for (int i = 0; i < 4; i++) {
    sc.Put32(static_cast<uint64_t>(i) * 4, kA[i]);
    sc.Put32(16 + static_cast<uint64_t>(i) * 4, kB[i]);
  }
  const uint64_t a_addr = kDataBase + 0;
  const uint64_t b_addr = kDataBase + 16;
  const uint64_t c_addr = kDataBase + 128;
  asm_.LaAbs(10, a_addr);
  asm_.LaAbs(11, b_addr);
  asm_.LaAbs(12, c_addr);
  for (int i = 0; i < 4; i++) {
    asm_.Lw(28, 10, i * 4);
    asm_.Lw(29, 11, i * 4);
    asm_.Add(28, 28, 29);
    asm_.Sw(28, 12, i * 4);
  }
  asm_.Exit();
  for (size_t i = 0; i < asm_.words().size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, asm_.words()[i]);
  }
  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.empty(), name + ": no trap is taken");
  for (int i = 0; i < 4; i++) {
    const uint32_t got = run.Data32(128 + static_cast<uint64_t>(i) * 4);
    const uint32_t want = Vadd32(kA[i], kB[i]);
    Check(reporter, got == want,
          name + ": C[" + std::to_string(i) + "] = A+B, expected " +
              Dec(want) + " got " + Dec(got));
  }
  Check(reporter, run.vec_retire == 0,
        name + ": the scalar program retires no vector macro, got " +
            Dec(run.vec_retire));
  return run;
}

// ============================================================================
// Phases 5-7: the runtime lane quota (I-059).
//
// The quota changes *how many lanes work on the elements*, never which elements
// exist. The three phases below state that from both sides:
//
//   5. lane-8     one workload of eight elements at quota 8 -- the one workload
//                 across eight lanes
//   6. lane-two-4 two independent four-element descriptor chains (two register
//                 regions standing in for two workloads, interleaved by the
//                 program) at quota 4
//   7. lane-resize a resize is *attempted inside a macro*; it must land only at
//                 the boundary, both sides must compute correctly, the old
//                 quota's state must be acknowledged, and `vl`/`vlenb` must not
//                 move
//
// The host model is C's `uint16_t` addition, computed from the same arrays the
// program loads; the DUT's arithmetic is never consulted.
// ============================================================================
constexpr uint16_t kA16[8] = {0x0001u, 0x7FFFu, 0xFFFFu, 0x1234u,
                              0x0020u, 0x0100u, 0x00FFu, 0xABCDu};
constexpr uint16_t kB16[8] = {0x0002u, 0x0001u, 0x0003u, 0x0001u,
                              0x0004u, 0x0010u, 0x0001u, 0x0002u};

uint16_t Sum16(uint16_t a, uint16_t b) {
  return static_cast<uint16_t>(static_cast<uint32_t>(a) + static_cast<uint32_t>(b));
}

// Phase 5: eight architectural elements at the configured full physical share.
RunResult PhaseLaneFull(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                        const Geometry& g, const std::string& name) {
  Asm a(g.reset_vector);
  Scenario sc;
  for (int i = 0; i < 8; i++) {
    sc.Put16(static_cast<uint64_t>(i) * 2, kA16[i]);
    sc.Put16(32 + static_cast<uint64_t>(i) * 2, kB16[i]);
  }
  a.Csrr(5, 0x300);
  a.Ori(5, 5, 0x200);
  a.Csrrw(0, 0x300, 5);
  a.Vsetvli(7, 0, 0x08);          // e16, m1, AVL=x0 -> VLMAX = 8
  a.LaAbs(10, kDataBase + 0);
  a.LaAbs(11, kDataBase + 32);
  a.LaAbs(12, kDataBase + 64);
  a.Vle16(0, 10);
  a.Vle16(1, 11);
  a.VaddVv(2, 0, 1);
  a.Vse16(2, 12);
  a.LaAbs(6, kSlotBase);
  a.Csrr(5, 0xC20);
  a.Sd(5, 6, 0);                  // vl
  a.Csrr(5, 0xC22);
  a.Sd(5, 6, 8);                  // vlenb
  a.Exit();
  for (size_t i = 0; i < a.words().size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, a.words()[i]);
  }

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.empty(), name + ": no trap is taken");
  Check(reporter, run.Slot(0) == 8,
        name + ": vl after vsetvli e16,m1 is VLMAX=8, got " + Dec(run.Slot(0)));
  Check(reporter, run.Slot(1) == 16,
        name + ": vlenb is 16, got " + Dec(run.Slot(1)));
  for (int i = 0; i < 8; i++) {
    const uint32_t got = run.Data16(64 + static_cast<uint64_t>(i) * 2);
    const uint32_t want = Sum16(kA16[i], kB16[i]);
    Check(reporter, got == want,
          name + ": C8[" + std::to_string(i) + "] = A+B, expected " +
              Dec(want) + " got " + Dec(got));
  }
  uint32_t sum = 0;
  for (int l = 0; l < 8; l++) {
    sum += run.lane_elem[l];
  }
  Check(reporter, sum == 32,
        name + ": 32 element completions were attributed to lanes, got " +
            Dec(sum));
  return run;
}

// Phase 6: two independent four-element chains at a legal reduced share. Register
// regions (v0..v3 and v8..v11) stand in for two workloads, and the two
// descriptor chains are interleaved by the program at macro granularity.
ResizeRun PhaseLaneReduced(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                        const Geometry& g, const std::string& name) {
  Asm a(g.reset_vector);
  Scenario sc;
  for (int i = 0; i < 8; i++) {
    sc.Put16(static_cast<uint64_t>(i) * 2, kA16[i]);
    sc.Put16(32 + static_cast<uint64_t>(i) * 2, kB16[i]);
  }
  a.Csrr(5, 0x300);
  a.Ori(5, 5, 0x200);
  a.Csrrw(0, 0x300, 5);
  a.Addi(5, 0, 4);
  a.Vsetvli(7, 5, 0x08);          // AVL=4 -> vl=4
  a.LaAbs(10, kDataBase + 0);     // A[0..3]
  a.LaAbs(13, kDataBase + 8);     // A[4..7]
  a.LaAbs(11, kDataBase + 32);    // B[0..3]
  a.LaAbs(14, kDataBase + 40);    // B[4..7]
  a.LaAbs(12, kDataBase + 96);    // C4a
  a.LaAbs(15, kDataBase + 112);   // C4b
  // Two chains, interleaved: P is A0+B0 -> C4a, Q is A4+B4 -> C4b.
  a.Vle16(0, 10);
  a.Vle16(8, 13);
  a.Vle16(1, 11);
  a.Vle16(9, 14);
  a.VaddVv(2, 0, 1);
  a.VaddVv(10, 8, 9);
  a.Vse16(2, 12);
  a.Vse16(10, 15);
  a.LaAbs(6, kSlotBase);
  a.Csrr(5, 0xC20);
  a.Sd(5, 6, 0);                  // vl
  a.Csrr(5, 0xC22);
  a.Sd(5, 6, 8);                  // vlenb
  a.Exit();
  for (size_t i = 0; i < a.words().size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, a.words()[i]);
  }

  ResizeRun rr = ExecuteResize(dut, reporter, g, name, sc, kReducedQuota, false);
  RunResult run = rr.run;
  Check(reporter, run.traps.empty(), name + ": no trap is taken");
  Check(reporter, run.Slot(0) == 4,
        name + ": vl after vsetvli with AVL=4 is 4, got " + Dec(run.Slot(0)));
  Check(reporter, run.Slot(1) == 16,
        name + ": vlenb is 16, got " + Dec(run.Slot(1)));
  for (int i = 0; i < 4; i++) {
    const uint32_t got_a = run.Data16(96 + static_cast<uint64_t>(i) * 2);
    const uint32_t want_a = Sum16(kA16[i], kB16[i]);
    Check(reporter, got_a == want_a,
          name + ": C4a[" + std::to_string(i) + "] = A+B, expected " +
              Dec(want_a) + " got " + Dec(got_a));
    const uint32_t got_b = run.Data16(112 + static_cast<uint64_t>(i) * 2);
    const uint32_t want_b = Sum16(kA16[4 + i], kB16[4 + i]);
    Check(reporter, got_b == want_b,
          name + ": C4b[" + std::to_string(i) + "] = A+B, expected " +
              Dec(want_b) + " got " + Dec(got_b));
  }
  Check(reporter, run.lane_quota == kReducedQuota,
        name + ": requested reduced quota commits, got " + Dec(run.lane_quota));
  Check(reporter,
        (run.lane_publish_ctr == uint64_t(kPhysicalVecSlots > 1)) &&
            (run.lane_ack_req_ctr == uint64_t(kPhysicalVecSlots > 1)) &&
            (run.lane_ack_ctr == uint64_t(kPhysicalVecSlots > 1)) && (run.lane_abort_ctr == 0),
        name + ": every resize was acknowledged (publish=" +
            Dec(run.lane_publish_ctr) + " ack_req=" + Dec(run.lane_ack_req_ctr) +
            " ack=" + Dec(run.lane_ack_ctr) + " abort=" + Dec(run.lane_abort_ctr) +
            ")");
  uint32_t sum = 0;
  bool high_unused = true;
  for (unsigned l = 0; l < 8; l++) {
    sum += run.lane_elem[l];
    if (l >= kReducedQuota && run.lane_elem[l] != 0) high_unused = false;
  }
  Check(reporter, sum == 32,
        name + ": 32 element completions were attributed to lanes, got " +
            Dec(sum));
  Check(reporter, high_unused,
        name + ": inactive physical slots publish no producer packets");
  return rr;
}

// Phase 7: a resize attempted inside a macro. It must land only at the vector
// instruction boundary, after the macro drains; both sides must be correct; the
// old quota's state must be acknowledged; and `vl`/`vlenb` must not move.
ResizeRun PhaseLaneBoundary(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                            const Geometry& g, const std::string& name) {
  Asm a(g.reset_vector);
  Scenario sc;
  for (int i = 0; i < 8; i++) {
    sc.Put16(static_cast<uint64_t>(i) * 2, kA16[i]);
    sc.Put16(32 + static_cast<uint64_t>(i) * 2, kB16[i]);
  }
  a.Csrr(5, 0x300);
  a.Ori(5, 5, 0x200);
  a.Csrrw(0, 0x300, 5);
  a.Vsetvli(7, 0, 0x08);          // e16, m1, AVL=x0 -> vl=8
  a.LaAbs(10, kDataBase + 0);
  a.LaAbs(11, kDataBase + 32);
  a.LaAbs(12, kDataBase + 64);    // C1
  a.LaAbs(16, kDataBase + 128);   // C2
  // Workload 1, then workload 2 (the same computation, so C1 == C2 == host).
  a.Vle16(0, 10);
  a.Vle16(1, 11);
  a.VaddVv(2, 0, 1);
  a.Vse16(2, 12);
  a.Vle16(4, 10);
  a.Vle16(5, 11);
  a.VaddVv(6, 4, 5);
  a.Vse16(6, 16);
  a.LaAbs(6, kSlotBase);
  a.Csrr(5, 0xC20);
  a.Sd(5, 6, 0);                  // vl
  a.Csrr(5, 0xC22);
  a.Sd(5, 6, 8);                  // vlenb
  a.Exit();
  for (size_t i = 0; i < a.words().size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, a.words()[i]);
  }

  ResizeRun rr = ExecuteResize(dut, reporter, g, name, sc, kPhysicalVecSlots,
                              kPhysicalVecSlots > 1);
  RunResult run = rr.run;
  Check(reporter, run.traps.empty(), name + ": no trap is taken");

  if constexpr (kPhysicalVecSlots > 1) {
    bool at_boundary = true;
    std::string offending;
    for (const QuotaChange& c : rr.changes) {
      if (c.macro_live) {
        at_boundary = false;
        offending = " (cycle " + Dec(c.cycle) + ": " + Dec(c.from) + "->" +
                    Dec(c.to) + " with a macro live)";
      }
    }
    Check(reporter, at_boundary,
          name + ": every quota change lands at a macro boundary" + offending);

    bool config_stable = true;
    std::string config_detail;
    for (const QuotaChange& c : rr.changes) {
      if ((c.vl != 8) || (c.vlenb != 16)) {
        config_stable = false;
        config_detail = " (cycle " + Dec(c.cycle) + ": vl=" + Dec(c.vl) +
                        " vlenb=" + Dec(c.vlenb) + ")";
      }
    }
    Check(reporter, config_stable,
          name + ": vl and vlenb are unchanged across every change" + config_detail);
  }

  // A singleton has no smaller legal physical share; its program still runs.
  const uint64_t expected_changes = kPhysicalVecSlots > 1 ? 2 : 0;
  Check(reporter, rr.changes.size() == expected_changes,
        name + ": every legal requested quota transition committed, got " +
            Dec(static_cast<uint64_t>(rr.changes.size())));

  // 3. The old quota's state was acknowledged for every change, and at least
  //    one request was accepted while a macro was live -- the mid-macro
  //    attempt this phase exists to make.
  Check(reporter,
        (run.lane_publish_ctr == expected_changes) &&
            (run.lane_ack_req_ctr == expected_changes) &&
            (run.lane_ack_ctr == expected_changes) && (run.lane_abort_ctr == 0) &&
            (run.lane_pub_mid_macro_ctr == 0) &&
            (kPhysicalVecSlots > 1 ? run.lane_req_mid_macro_ctr >= 1
                                 : run.lane_req_mid_macro_ctr == 0),
        name + ": every resize was acknowledged (publish=" +
            Dec(run.lane_publish_ctr) + " ack_req=" + Dec(run.lane_ack_req_ctr) +
            " ack=" + Dec(run.lane_ack_ctr) + " abort=" + Dec(run.lane_abort_ctr) +
            " mid_macro_publish=" + Dec(run.lane_pub_mid_macro_ctr) +
            " mid_macro_request=" + Dec(run.lane_req_mid_macro_ctr) + ")");

  // 4. Both sides of every change computed correctly.
  for (int i = 0; i < 8; i++) {
    const uint32_t want = Sum16(kA16[i], kB16[i]);
    const uint32_t got1 = run.Data16(64 + static_cast<uint64_t>(i) * 2);
    Check(reporter, got1 == want,
          name + ": C1[" + std::to_string(i) + "] = A+B, expected " +
              Dec(want) + " got " + Dec(got1));
    const uint32_t got2 = run.Data16(128 + static_cast<uint64_t>(i) * 2);
    Check(reporter, got2 == want,
          name + ": C2[" + std::to_string(i) + "] = A+B, expected " +
              Dec(want) + " got " + Dec(got2));
  }

  // 5. The visible vector length did not move with the quota.
  Check(reporter, run.Slot(0) == 8,
        name + ": vl is unchanged across the resize, got " + Dec(run.Slot(0)));
  Check(reporter, run.Slot(1) == 16,
        name + ": vlenb is 16, got " + Dec(run.Slot(1)));
  Check(reporter, run.lane_quota == kPhysicalVecSlots,
        name + ": final requested full share commits, got " + Dec(run.lane_quota));
  return rr;
}

// ============================================================================
// CASE=vec.mask_prefix_at_core (task I-054).
//
// The unit-level evidence for the mask families is delivered; the core's ALU
// capability word is what decides whether the machine dispatches them. This
// case drives the operations through fetch, decode, rename, issue and the
// vector engine -- it never pokes the ALU -- and reads the results back as
// architectural state: the destination mask register is stored to memory with
// `vse8.v` and compared against the shared host model in
// sim/unit/mask_prefix_ref.h, the same model `rvv.integer_mask_permute`,
// `rvv.mask_prefix_semantics`, `rvv.mask_prefix_masked` and
// `rvv.mask_prefix_vstart` use.
//
// Phases, each a fresh reset and a fresh program:
//
//   1. plain    vmsbf/vmsif/vmsof (unmasked) over eight source patterns, the
//               result against the shared model
//   2. masked   the v0.t forms, including the 45 cells where a masked-off set
//               bit precedes an active one -- the cells the unit-level masked
//               evidence calls interesting
//   3. masklog  the eight mask-register logical ops, so the MASKLOG family's
//               advertisement is proven at the core level too
//   4. vstart   a non-zero vstart makes the mask-prefix instruction an illegal
//               instruction: mcause = 2, the trap is not an element fault, the
//               destination is untouched, and vstart is not modified (the
//               architectural rule: "vstart is not modified by vector
//               instructions that raise illegal-instruction exceptions")
// ============================================================================

// The CSRs a vector trap can report through.
constexpr uint32_t kCsrMstatus = 0x300, kCsrMtvec = 0x305, kCsrMepc = 0x341,
                   kCsrMcause = 0x342, kCsrMtval = 0x343, kCsrVstart = 0x008;

// Emit a trap handler: record mcause/mepc/mtval/vstart into four slots, then
// return to mepc + 4. Every phase installs one, so an unexpected trap is
// recorded and the phase names it rather than wandering off.
void EmitTrapHandler(Asm* a, uint64_t slot_base) {
  a->Csrr(5, kCsrMcause);
  a->LaAbs(6, slot_base);
  a->Sd(5, 6, 0);
  a->Csrr(5, kCsrMepc);
  a->Sd(5, 6, 8);
  a->Csrr(5, kCsrMtval);
  a->Sd(5, 6, 16);
  a->Csrr(5, kCsrVstart);
  a->Sd(5, 6, 24);
  a->Csrr(5, kCsrMepc);
  a->Addi(5, 5, 4);
  a->Csrrw(0, kCsrMepc, 5);
  // Software's own rule after an illegal vector instruction: clear vstart so
  // the resumed code is not restarted from the value that made the instruction
  // illegal. The value the core left is recorded above, before this write.
  a->Csrrw(0, kCsrVstart, 0);
  a->Mret();
}

// Patch the word-0 entry jump of an `Asm` to `main_at`, and copy the words
// into the scenario image.
void PlaceProgram(Asm* a, Scenario* sc, const Geometry& g, size_t main_at) {
  const int64_t delta = static_cast<int64_t>(a->AddrOf(main_at) - a->AddrOf(0));
  std::vector<uint32_t> words = a->words();
  const uint32_t u = static_cast<uint32_t>(delta);
  words[0] = (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
             (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | 0x6f;
  for (size_t i = 0; i < words.size(); i++) {
    sc->image.Put(g.reset_vector + 4ull * i, words[i]);
  }
}

// Enable vector state and set e8/m1 (VLMAX = 16), then install the handler.
void VecPrologue(Asm* a, size_t handler_at) {
  a->LaAbs(5, a->AddrOf(handler_at));
  a->Csrrw(0, kCsrMtvec, 5);
  a->Csrr(5, kCsrMstatus);
  a->Ori(5, 5, 0x200);            // mstatus.VS = Initial
  a->Csrrw(0, kCsrMstatus, 5);
  a->Vsetvli(7, 0, 0x00);         // vtypei e8/m1 -> vl = VLMAX = 16
}

// The eight unmasked source patterns: a first set bit at 0, 1, 7, 8 and 15,
// the all-zero boundary, and two dense patterns.
constexpr uint64_t kPfxSrc[8] = {0x0001ull, 0x0002ull, 0x0080ull, 0x0100ull,
                                 0x8000ull, 0x0000ull, 0xAAAAull, 0x00FFull};

// Phase 1: unmasked vmsbf/vmsif/vmsof over the eight patterns.
RunResult PhaseMaskPrefixPlain(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                               const Geometry& g, const std::string& name) {
  Asm asm_(g.reset_vector);
  Scenario sc;
  const int kPatterns = 8;
  const uint64_t src_base = kDataBase + 0;
  const uint64_t out_base = kDataBase + 256;
  for (int p = 0; p < kPatterns; ++p) {
    sc.Put16(static_cast<uint64_t>(16 * p), static_cast<uint16_t>(kPfxSrc[p]));
  }

  asm_.JalX0(0, 0);
  const size_t handler_at = asm_.Here();
  EmitTrapHandler(&asm_, kSlotBase);
  const size_t main_at = asm_.Here();
  VecPrologue(&asm_, handler_at);
  asm_.LaAbs(6, kSlotBase);
  asm_.Sd(7, 6, 32);              // vl
  for (int p = 0; p < kPatterns; ++p) {
    asm_.LaAbs(10, src_base + 16ull * static_cast<uint64_t>(p));
    asm_.Vle8(16, 10);            // v16 = the source mask
    for (int op = 0; op < 3; ++op) {
      const uint32_t rs1 = (op == 0) ? 1u : (op == 1) ? 3u : 2u;
      asm_.VmaskPrefix(8, 16, rs1, false);
      asm_.LaAbs(11, out_base + 16ull * static_cast<uint64_t>(p * 3 + op));
      asm_.Vse8(8, 11);           // store the destination mask register
    }
  }
  asm_.Exit();
  PlaceProgram(&asm_, &sc, g, main_at);

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.empty(), name + ": no trap is taken");
  Check(reporter, run.Slot(4) == 16,
        name + ": vl after vsetvli e8/m1 is VLMAX=16, got " + Dec(run.Slot(4)));
  int cells = 0;
  for (int p = 0; p < kPatterns; ++p) {
    for (int op = 0; op < 3; ++op) {
      const uint32_t want = static_cast<uint32_t>(
          mosaic_maskpfx::ExpectedBits(op, kPfxSrc[p], 16));
      const uint32_t got = run.At16(out_base + 16ull * static_cast<uint64_t>(p * 3 + op));
      Check(reporter, got == want,
            name + ": " + std::string(op == 0 ? "vmsbf" : op == 1 ? "vmsif" : "vmsof") +
                " pattern" + std::to_string(p) + " mask=" + Dec(want) + " got " + Dec(got));
      ++cells;
    }
  }
  // Positive evidence the vector path was taken, not assumed.
  Check(reporter, run.vec_retire == 57,
        name + ": 57 vector macros retired (vset + 8 loads + 24 ops + 24 stores), got " +
            Dec(run.vec_retire));
  Check(reporter, run.vec_desc_alloc == 56 && run.vec_desc_release == 56,
        name + ": every vector descriptor was allocated and released (the vset "
               "does not allocate one), got alloc=" +
            Dec(run.vec_desc_alloc) + " release=" + Dec(run.vec_desc_release));
  Check(reporter, run.vec_alu_elems == 16,
        name + ": the last mask-prefix op wrote 16 elements, got " +
            Dec(run.vec_alu_elems));
  Check(reporter, run.vec_vrf_bad == 0,
        name + ": the VRF refused no read, got " + Dec(run.vec_vrf_bad));
  Check(reporter, cells == 24, name + ": 24 plain cells ran, got " + Dec(cells));
  return run;
}

// Phase 2: the masked (v0.t) forms. The 45 masked-off-before-active cells are
// the unit-level masked case's interesting cells: the source has a set bit at
// element 0, which the mask turns off, and the first ACTIVE set bit is k. A
// search over all elements would find 0; the rule finds k.
RunResult PhaseMaskPrefixMasked(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                                const Geometry& g, const std::string& name) {
  Asm asm_(g.reset_vector);
  Scenario sc;
  const uint64_t src_base = kDataBase + 0;       // 45 x 16 bytes
  const uint64_t out_base = kDataBase + 768;     // 45 x 16 bytes
  const uint64_t mask_addr = kDataBase + 1536;   // one 16-byte v0 operand
  const uint64_t seed_addr = kDataBase + 1552;   // one 16-byte destination seed
  const uint64_t kSeed = 0x5555ull;
  const uint64_t kMask = 0xFFFEull;              // element 0 masked off
  sc.Put16(mask_addr - kDataBase, static_cast<uint16_t>(kMask));
  sc.Put16(seed_addr - kDataBase, static_cast<uint16_t>(kSeed));

  int cell = 0;
  for (int op = 0; op < 3; ++op) {
    for (int k = 1; k < 16; ++k) {
      const uint64_t src = 1ull | (1ull << k);   // set at 0 (off) and at k (on)
      sc.Put16(static_cast<uint64_t>(16 * cell), static_cast<uint16_t>(src));
      ++cell;
    }
  }

  asm_.JalX0(0, 0);
  const size_t handler_at = asm_.Here();
  EmitTrapHandler(&asm_, kSlotBase);
  const size_t main_at = asm_.Here();
  VecPrologue(&asm_, handler_at);

  cell = 0;
  for (int op = 0; op < 3; ++op) {
    const uint32_t rs1 = (op == 0) ? 1u : (op == 1) ? 3u : 2u;
    for (int k = 1; k < 16; ++k) {
      asm_.LaAbs(10, src_base + 16ull * static_cast<uint64_t>(cell));
      asm_.Vle8(16, 10);                       // v16 = source
      asm_.LaAbs(11, mask_addr);
      asm_.Vle8(0, 11);                        // v0 = the mask operand
      asm_.LaAbs(12, seed_addr);
      asm_.Vle8(8, 12);                        // v8 = the destination seed
      asm_.VmaskPrefix(8, 16, rs1, true);      // vmsbf.m v8, v16, v0.t
      asm_.LaAbs(13, out_base + 16ull * static_cast<uint64_t>(cell));
      asm_.Vse8(8, 13);
      ++cell;
    }
  }
  asm_.Exit();
  PlaceProgram(&asm_, &sc, g, main_at);

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.empty(), name + ": no trap is taken");
  cell = 0;
  int masked_before = 0;
  for (int op = 0; op < 3; ++op) {
    for (int k = 1; k < 16; ++k) {
      const uint64_t src = 1ull | (1ull << k);
      const uint32_t want = static_cast<uint32_t>(mosaic_maskpfx::MaskedExpectedBits(
          op, src, kMask, kSeed, 16, 0, 0));
      const uint32_t got =
          run.At16(out_base + 16ull * static_cast<uint64_t>(cell));
      Check(reporter, got == want,
            name + ": masked-off-before-active k=" + std::to_string(k) + " " +
                std::string(op == 0 ? "vmsbf" : op == 1 ? "vmsif" : "vmsof") +
                " mask=" + Dec(want) + " got " + Dec(got));
      ++cell;
      ++masked_before;
    }
  }
  Check(reporter, masked_before == 45,
        name + ": 45 masked-off-before-active cells ran, got " + Dec(masked_before));
  Check(reporter, run.vec_retire == 1 + 45 * 5,
        name + ": 226 vector macros retired (vset + 45 x (source load + mask load "
               "+ seed load + op + store)), got " +
            Dec(run.vec_retire));
  Check(reporter, run.vec_desc_release == run.vec_desc_alloc,
        name + ": every vector descriptor was released, got alloc=" +
            Dec(run.vec_desc_alloc) + " release=" + Dec(run.vec_desc_release));
  Check(reporter, run.vec_alu_elems == 15,
        name + ": the last masked op wrote 15 elements (element 0 is masked "
               "off), got " +
            Dec(run.vec_alu_elems));
  Check(reporter, run.vec_vrf_bad == 0,
        name + ": the VRF refused no read, got " + Dec(run.vec_vrf_bad));
  return run;
}

// Phase 3: the eight mask-register logical ops, over two source-mask pairs.
RunResult PhaseMaskLog(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                       const Geometry& g, const std::string& name) {
  Asm asm_(g.reset_vector);
  Scenario sc;
  const uint64_t a_base = kDataBase + 0;
  const uint64_t b_base = kDataBase + 64;
  const uint64_t out_base = kDataBase + 128;
  // funct6 per ALU op: 0 vmand, 1 vmnand, 2 vmor, 3 vmnor, 4 vmxor, 5 vmxnor,
  // 6 vmandn, 7 vmorn.
  const uint32_t kFunct6[8] = {0x19u, 0x1du, 0x1au, 0x1eu,
                               0x1bu, 0x1fu, 0x18u, 0x1cu};
  const uint64_t kMaskA[2] = {0xAAAAull, 0x8001ull};
  const uint64_t kMaskB[2] = {0x00FFull, 0xFFFFull};
  for (int p = 0; p < 2; ++p) {
    sc.Put16(static_cast<uint64_t>(16 * p), static_cast<uint16_t>(kMaskA[p]));
    sc.Put16(64 + static_cast<uint64_t>(16 * p), static_cast<uint16_t>(kMaskB[p]));
  }

  asm_.JalX0(0, 0);
  const size_t handler_at = asm_.Here();
  EmitTrapHandler(&asm_, kSlotBase);
  const size_t main_at = asm_.Here();
  VecPrologue(&asm_, handler_at);
  for (int p = 0; p < 2; ++p) {
    asm_.LaAbs(10, a_base + 16ull * static_cast<uint64_t>(p));
    asm_.Vle8(16, 10);            // v16 = vs2
    asm_.LaAbs(11, b_base + 16ull * static_cast<uint64_t>(p));
    asm_.Vle8(24, 11);            // v24 = vs1
    for (int op = 0; op < 8; ++op) {
      asm_.VmaskLog(8, 16, 24, kFunct6[op]);
      asm_.LaAbs(12, out_base + 16ull * static_cast<uint64_t>(p * 8 + op));
      asm_.Vse8(8, 12);
    }
  }
  asm_.Exit();
  PlaceProgram(&asm_, &sc, g, main_at);

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.empty(), name + ": no trap is taken");
  int cells = 0;
  for (int p = 0; p < 2; ++p) {
    for (int op = 0; op < 8; ++op) {
      const uint32_t want = static_cast<uint32_t>(
          mosaic_maskpfx::MaskLogExpectedBits(op, kMaskA[p], kMaskB[p], 16));
      const uint32_t got = run.At16(out_base + 16ull * static_cast<uint64_t>(p * 8 + op));
      Check(reporter, got == want,
            name + ": masklog op" + std::to_string(op) + " pair" + std::to_string(p) +
                " mask=" + Dec(want) + " got " + Dec(got));
      ++cells;
    }
  }
  Check(reporter, cells == 16, name + ": 16 masklog cells ran, got " + Dec(cells));
  Check(reporter, run.vec_retire == 1 + 2 * (2 + 8 + 8),
        name + ": 37 vector macros retired, got " + Dec(run.vec_retire));
  Check(reporter, run.vec_alu_elems == 16,
        name + ": the last masklog op wrote 16 elements, got " + Dec(run.vec_alu_elems));
  Check(reporter, run.vec_vrf_bad == 0,
        name + ": the VRF refused no read, got " + Dec(run.vec_vrf_bad));
  return run;
}

// Phase 4: the vstart illegal routing. With a non-zero vstart the mask-prefix
// instruction is refused as an illegal instruction (the unit rule
// `rvv.mask_prefix_vstart` states); at the core level the refusal must route to
// an illegal-instruction trap -- mcause = 2, the PC of the instruction, no
// element fault -- and, because the architectural rule is that vstart is not
// modified by a vector instruction that raises an illegal-instruction
// exception, the vstart the handler reads is the value software wrote.
RunResult PhaseMaskPrefixVstart(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                                const Geometry& g, const std::string& name) {
  Asm asm_(g.reset_vector);
  Scenario sc;
  const uint64_t src_addr = kDataBase + 0;
  const uint64_t seed_addr = kDataBase + 16;
  const uint64_t out_addr = kDataBase + 32;
  const uint64_t kSeed = 0x5A5Aull;
  const uint64_t kSrc = 0x8001ull;
  sc.Put16(src_addr - kDataBase, static_cast<uint16_t>(kSrc));
  sc.Put16(seed_addr - kDataBase, static_cast<uint16_t>(kSeed));

  asm_.JalX0(0, 0);
  const size_t handler_at = asm_.Here();
  EmitTrapHandler(&asm_, kSlotBase);
  const size_t main_at = asm_.Here();
  VecPrologue(&asm_, handler_at);
  asm_.LaAbs(10, src_addr);
  asm_.Vle8(16, 10);                 // v16 = source
  asm_.LaAbs(11, seed_addr);
  asm_.Vle8(8, 11);                  // v8 = destination seed
  asm_.Addi(5, 0, 2);
  asm_.Csrrw(0, kCsrVstart, 5);      // vstart = 2 (after the load that clears it)
  const uint64_t prefix_pc = asm_.AddrOf(asm_.Here());
  asm_.VmaskPrefix(8, 16, 1, false); // vmsbf.m v8, v16 -- illegal at vstart=2
  asm_.LaAbs(12, out_addr);
  asm_.Vse8(8, 12);                  // store the destination (must be unchanged)
  asm_.Exit();
  PlaceProgram(&asm_, &sc, g, main_at);

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.size() == 1,
        name + ": exactly one trap is taken, got " +
            Dec(static_cast<uint64_t>(run.traps.size())));
  Check(reporter, run.Slot(0) == 2,
        name + ": the refusal is an illegal instruction (mcause=2), got " +
            Dec(run.Slot(0)));
  Check(reporter, run.Slot(1) == prefix_pc,
        name + ": the trap reports the instruction's own PC " + Dec(prefix_pc) +
            ", got " + Dec(run.Slot(1)));
  Check(reporter, run.Slot(2) == 0,
        name + ": mtval is 0 (no element address), got " + Dec(run.Slot(2)));
  Check(reporter, run.Slot(3) == 2,
        name + ": vstart is not modified by the illegal-instruction exception, got " +
            Dec(run.Slot(3)));
  Check(reporter, run.At16(out_addr) == static_cast<uint32_t>(kSeed),
        name + ": the refused instruction left the destination unchanged, expected " +
            Dec(kSeed) + " got " + Dec(run.At16(out_addr)));
  Check(reporter, run.vec_trap == 1,
        name + ": the vector engine counted exactly one trap, got " + Dec(run.vec_trap));
  Check(reporter, run.vec_fault == 0,
        name + ": no element fault was reported, got " + Dec(run.vec_fault));
  Check(reporter, run.vec_retire == 4,
        name + ": four vector macros retired (vset + 2 loads + the store; the "
               "refused op did not), got " +
            Dec(run.vec_retire));
  return run;
}

// ============================================================================
// Vector FP at the core (CASE=rvv.fp_core).
//
// This is the case the advertisement was missing: it issues a real OPFVV
// instruction through fetch, decode, dispatch, the vector engine, the wired
// `mosaic_vec_fp` unit and the VRF, and checks the bytes the vector store wrote
// against a host model of IEEE single-precision addition. `rvv.fp_flags_reduction`
// proves the *unit*; this proves the *core* can reach it, which is what makes
// `Zve64d` a true claim.
//
// The host model of `vfadd.vv` over 32-bit lanes is C's own `float` addition
// (IEEE-754 binary32, correctly rounded), so no epsilon is used anywhere: the
// comparison is on the bit pattern.
// ============================================================================
uint32_t Fadd32(uint32_t abits, uint32_t bbits) {
  float a = 0, b = 0, r = 0;
  std::memcpy(&a, &abits, 4);
  std::memcpy(&b, &bbits, 4);
  r = a + b;
  uint32_t rb = 0;
  std::memcpy(&rb, &r, 4);
  return rb;
}

bool IsNaN32(uint32_t bits) {
  return ((bits & 0x7F800000u) == 0x7F800000u) && ((bits & 0x007FFFFFu) != 0);
}

// The two programs below share one shape: enable VS+FS, vsetvli e32/m1, load
// the two operand arrays with vle32.v, vfadd.vv, store with vse32.v, read
// fflags and fcsr into the observation slots, exit.
constexpr uint32_t kFpA[4] = {0x3F800000u, 0x40000000u, 0x40400000u, 0x40800000u};
constexpr uint32_t kFpB[4] = {0x41200000u, 0x41A00000u, 0x41F00000u, 0x42200000u};
// inf + -inf -> default NaN and NV; 1 + 2 = 3; max + max -> inf, OF and NX; a
// quiet NaN propagates without raising NV.
constexpr uint32_t kFpFa[4] = {0x7F800000u, 0x3F800000u, 0x7F7FFFFFu, 0x7FC00000u};
constexpr uint32_t kFpFb[4] = {0xFF800000u, 0x40000000u, 0x7F7FFFFFu, 0x3F800000u};

void EmitFpProgram(Asm* asm_, const Geometry& g, uint64_t a_addr,
                   uint64_t b_addr, uint64_t c_addr) {
  const uint32_t csr_mstatus = 0x300;
  const uint32_t csr_mtvec = 0x305, csr_mepc = 0x341, csr_mcause = 0x342;
  (void)g;
  // word 0: jal x0, main -- patched by the builder below.
  asm_->JalX0(0, 0);
  // The handler records mcause/mepc and skips the faulting instruction, so a
  // refused vector FP macro becomes a check failure ("no trap is taken") rather
  // than a derailed program that never reaches the exit protocol.
  const size_t handler_at = asm_->Here();
  asm_->Csrr(5, csr_mcause);
  asm_->LaAbs(6, kSlotBase);
  asm_->Sd(5, 6, 64);
  asm_->Csrr(5, csr_mepc);
  asm_->Sd(5, 6, 72);
  asm_->Addi(5, 5, 4);
  asm_->Csrrw(0, csr_mepc, 5);
  asm_->Mret();

  const size_t main_at = asm_->Here();
  asm_->LaAbs(5, asm_->AddrOf(handler_at));
  asm_->Csrrw(0, csr_mtvec, 5);
  asm_->LaAbs(10, a_addr);
  asm_->LaAbs(11, b_addr);
  asm_->LaAbs(12, c_addr);
  // VS = Initial (1 << 9) and FS = Initial (1 << 13): vector state is enabled
  // and FP state is not Off.
  asm_->Csrr(5, csr_mstatus);
  asm_->Lui(29, 2);
  asm_->Or(5, 5, 29);
  asm_->Ori(5, 5, 0x200);
  asm_->Csrrw(0, csr_mstatus, 5);
  asm_->Vsetvli(7, 0, 0x10);    // e32, m1 -> vl = 4
  asm_->Vle32(0, 10);           // v0 = A
  asm_->Vle32(1, 11);           // v1 = B
  asm_->VfaddVv(2, 0, 1);       // v2 = v0 + v1  (OPFVV, SEW=32)
  asm_->Vse32(2, 12);           // C = v2
  asm_->LaAbs(6, kSlotBase);
  asm_->Sd(7, 6, 0);            // vl
  asm_->Csrr(5, 0x001);         // fflags
  asm_->Sd(5, 6, 8);
  asm_->Csrr(5, 0x003);         // fcsr
  asm_->Sd(5, 6, 16);
  asm_->Csrr(5, csr_mstatus);
  asm_->Sd(5, 6, 24);
  asm_->Exit();

  // Patch word 0 to jump over the handler to main.
  const int32_t entry = static_cast<int32_t>(asm_->AddrOf(main_at) -
                                             asm_->AddrOf(0));
  const uint32_t u = static_cast<uint32_t>(entry);
  asm_->Patch(0, (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
                    (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) |
                    0x6f);
}

// The patched image: entry jump to main, the handler, then the program.
std::vector<uint32_t> BuildFpProgram(const Geometry& g, uint64_t a_addr,
                                     uint64_t b_addr, uint64_t c_addr) {
  Asm asm_(g.reset_vector);
  EmitFpProgram(&asm_, g, a_addr, b_addr, c_addr);
  return asm_.words();
}

RunResult PhaseFpArith(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                       const Geometry& g, const std::string& name) {
  Scenario sc;
  const uint64_t a_addr = kDataBase + 0;
  const uint64_t b_addr = kDataBase + 16;
  const uint64_t c_addr = kDataBase + 32;
  for (int i = 0; i < 4; i++) {
    sc.Put32(static_cast<uint64_t>(i) * 4, kFpA[i]);
    sc.Put32(16 + static_cast<uint64_t>(i) * 4, kFpB[i]);
  }
  const std::vector<uint32_t> words = BuildFpProgram(g, a_addr, b_addr, c_addr);
  for (size_t i = 0; i < words.size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, words[i]);
  }

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.empty(),
        name + ": no trap is taken (a refused vector FP instruction would trap "
               "illegal here, got mcause=" + Dec(run.mcause) + ")");
  for (int i = 0; i < 4; i++) {
    const uint32_t got = run.Data32(32 + static_cast<uint64_t>(i) * 4);
    const uint32_t want = Fadd32(kFpA[i], kFpB[i]);
    Check(reporter, got == want,
          name + ": C[" + std::to_string(i) + "] = A+B (single), expected 0x" +
              std::to_string(want) + " got 0x" + std::to_string(got));
  }
  Check(reporter, run.Slot(0) == 4,
        name + ": vsetvli returned VLMAX=4, got " + Dec(run.Slot(0)));
  // No operation in this program raises an FP flag.
  Check(reporter, (run.Slot(1) & 0x1Full) == 0,
        name + ": fflags is clear for exact additions, got " + Dec(run.Slot(1)));
  Check(reporter, ((run.Slot(3) >> 9) & 3ull) == 3ull,
        name + ": mstatus.VS is Dirty after the vector FP macro, got " +
            Dec((run.Slot(3) >> 9) & 3ull));
  // The vector path was actually taken, and it included the FP macro.
  Check(reporter, run.vec_retire == 5,
        name + ": five vector macros retired (vset, 2 loads, vfadd, store), got " +
            Dec(run.vec_retire));
  Check(reporter, run.vec_elem == 16,
        name + ": sixteen element completions were accepted, got " +
            Dec(run.vec_elem));
  Check(reporter, run.vec_chain_refuse == 0,
        name + ": the chaining network refused no element packet, got " +
            Dec(run.vec_chain_refuse));
  Check(reporter, run.vec_desc_alloc == 4,
        name + ": four descriptors were allocated (load, load, vfadd, store), "
               "got " + Dec(run.vec_desc_alloc));
  Check(reporter, run.vec_desc_release == 4,
        name + ": every allocated descriptor was released, got " +
            Dec(run.vec_desc_release));
  Check(reporter, run.vec_vrf_bad == 0,
        name + ": the VRF refused no read, got " + Dec(run.vec_vrf_bad));
  return run;
}

// Round-to-odd f64 -> f32, from the definition: the 29 dropped mantissa bits
// leave a sticky bit that is OR-ed into the retained LSB, so an exact halfway
// result rounds to odd rather than to even. The phase keeps its vector inside
// f32 normals, so no subnormal or overflow exponent edge is exercised here.
uint32_t Rod64to32(uint64_t d) {
  const uint32_t sign = static_cast<uint32_t>(d >> 63);
  const uint32_t e64 = static_cast<uint32_t>((d >> 52) & 0x7FF);
  const uint64_t m64 = d & (0xFFFFFFFFFFFFFull);
  if (e64 == 0x7FF) {
    if (m64 == 0) return (sign << 31) | 0x7F800000u;      // +-inf
    return (sign << 31) | 0x7FC00000u;                    // canonical qNaN
  }
  const uint32_t e32 = e64 - 1023u + 127u;
  const uint32_t mant =
      static_cast<uint32_t>(m64 >> 29) |
      ((m64 & ((1ull << 29) - 1)) != 0 ? 1u : 0u);
  return (sign << 31) | (e32 << 23) | mant;
}

// The fused multiply-add on bit patterns, through the host's fused operation.
uint32_t Fma32(uint32_t abits, uint32_t bbits, uint32_t cbits) {
  float a, b, c;
  std::memcpy(&a, &abits, 4);
  std::memcpy(&b, &bbits, 4);
  std::memcpy(&c, &cbits, 4);
  const float r = std::fmaf(a, b, c);
  uint32_t rbits;
  std::memcpy(&rbits, &r, 4);
  return rbits;
}

// The widening .w forms: the wide operand plus/minus the exactly-promoted
// narrow one -- a single double operation, so the host is bit-exact.
uint64_t WideAdd64(uint64_t w, uint32_t n) {
  double wd, nd;
  std::memcpy(&wd, &w, 8);
  const float nf = [n] { float f; std::memcpy(&f, &n, 4); return f; }();
  nd = wd + static_cast<double>(nf);
  uint64_t r;
  std::memcpy(&r, &nd, 8);
  return r;
}
uint64_t WideSub64(uint64_t w, uint32_t n) {
  double wd, nd;
  std::memcpy(&wd, &w, 8);
  const float nf = [n] { float f; std::memcpy(&f, &n, 4); return f; }();
  nd = wd - static_cast<double>(nf);
  uint64_t r;
  std::memcpy(&r, &nd, 8);
  return r;
}

RunResult PhaseFpFlags(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                       const Geometry& g, const std::string& name) {
  Scenario sc;
  const uint64_t a_addr = kDataBase + 0;
  const uint64_t b_addr = kDataBase + 16;
  const uint64_t c_addr = kDataBase + 32;
  for (int i = 0; i < 4; i++) {
    sc.Put32(static_cast<uint64_t>(i) * 4, kFpFa[i]);
    sc.Put32(16 + static_cast<uint64_t>(i) * 4, kFpFb[i]);
  }
  const std::vector<uint32_t> words = BuildFpProgram(g, a_addr, b_addr, c_addr);
  for (size_t i = 0; i < words.size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, words[i]);
  }

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.empty(),
        name + ": no trap is taken, got mcause=" + Dec(run.mcause));
  // inf + -inf produces the canonical NaN and raises NV.
  const uint32_t c0 = run.Data32(32);
  Check(reporter, IsNaN32(c0),
        name + ": inf + -inf is a NaN, got 0x" + std::to_string(c0));
  Check(reporter, run.Data32(36) == 0x40400000u,
        name + ": 1 + 2 = 3.0, got 0x" + std::to_string(run.Data32(36)));
  Check(reporter, run.Data32(40) == 0x7F800000u,
        name + ": max + max overflows to +inf, got 0x" +
            std::to_string(run.Data32(40)));
  Check(reporter, IsNaN32(run.Data32(44)),
        name + ": a quiet NaN propagates, got 0x" +
            std::to_string(run.Data32(44)));
  // NV (inf + -inf), OF and NX (max + max): {NV,DZ,OF,UF,NX} = 10101b = 0x15.
  Check(reporter, (run.Slot(1) & 0x1Full) == 0x15u,
        name + ": fflags = NV|OF|NX from the vector FP elements, got 0x" +
            std::to_string(run.Slot(1) & 0x1Full));
  Check(reporter, run.vec_retire == 5,
        name + ": five vector macros retired, got " + Dec(run.vec_retire));
  return run;
}

// ============================================================================
// The full vector-FP family space at the core (rvv.fp_core phases 3..6).
//
// What these phases claim beyond phases 1/2, and the oracle for each:
//   * the OPFVF scalar operand is f[rs1], read through the FP rename map --
//     the fixture *preloads the f register* (lw + fmv.w.x) and the result
//     changes when a different f register is named, which an x-preload cannot
//     show;
//   * the fused and widening families execute with old-destination RAW (the
//     accumulate forms read vd), bit-exact against the host's fused operation;
//   * the narrowing round-to-odd conversion binds to family 6 op 7 and its
//     result follows the round-to-odd definition, not RNE;
//   * vfmv.s.f / vfmv.f.s are legal for every LMUL and every register number
//     including v31 (a single-register rule, not an EMUL group), and the
//     source of vfmv.f.s is the single element vs2[0] of the one register --
//     vs2 = 31 included. vfmv.f.s ignores vstart and VL; vfmv.s.f follows
//     the element walk, so with vstart > 0 it writes nothing. vfmv.f.s
//     writes f[rd] -- f0 included, which is a real register -- with the F
//     extension's NaN box;
//   * reserved encodings inside the decode arms trap illegal exactly once
//     with no VRF or memory side effect;
//   * a vector FP macro with FS = Off traps illegal, and the older `csrw
//     mstatus` that enables FS in the handler retires first, so the very same
//     macro commits when re-executed (the activation order).
// ============================================================================

constexpr uint32_t kFvA[8] = {0x3F800000u, 0x40000000u, 0x40400000u, 0x40800000u,
                              0x40A00000u, 0x40C00000u, 0x40E00000u, 0x41000000u};
constexpr uint32_t kFvB[8] = {0x3FC00000u, 0x3F800000u, 0xBF800000u, 0x40000000u,
                              0x40400000u, 0xBF000000u, 0x3F000000u, 0x3E800000u};

// --- phase 3: .vf forms, merge/splat, and the scalar-move boundaries --------
RunResult PhaseFpVfScalar(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                          const Geometry& g, const std::string& name) {
  Scenario sc;
  const uint32_t csr_mstatus = 0x300, csr_mtvec = 0x305, csr_mepc = 0x341,
                 csr_mcause = 0x342, csr_vstart = 0x008;
  // Data map (offsets from kDataBase):
  //   0   A[0..7]   (kFvA)         32  B[0..7]   (kFvB)
  //   64  1.5f                     68  -2.5f
  //   72  seed[0..7]               104 mask byte 0x5A
  //   112 C (vfadd.vf)  144 D (merge)  176 E (vfmv.v.f)  208 F (v28 no-write)
  //   224 G (v30:v31 m2 group)     256 H (v30, the vstart=0 move)
  for (int i = 0; i < 8; i++) {
    sc.Put32(static_cast<uint64_t>(i) * 4, kFvA[i]);
    sc.Put32(32 + static_cast<uint64_t>(i) * 4, kFvB[i]);
    sc.Put32(72 + static_cast<uint64_t>(i) * 4, 0x7FC00000u + static_cast<uint32_t>(i));
  }
  sc.Put32(64, 0x3FC00000u);          // 1.5f
  sc.Put32(68, 0xC0200000u);          // -2.5f
  sc.Put64(104, 0x5Aull);             // the merge mask, one byte

  Asm asm_(g.reset_vector);
  asm_.JalX0(0, 0);
  const size_t handler_at = asm_.Here();
  asm_.Csrr(5, csr_mcause);
  asm_.LaAbs(6, kSlotBase);
  asm_.Sd(5, 6, 64);
  asm_.Csrr(5, csr_mepc);
  asm_.Sd(5, 6, 72);
  asm_.Addi(5, 5, 4);
  asm_.Csrrw(0, csr_mepc, 5);
  asm_.Mret();
  const size_t main_at = asm_.Here();
  asm_.LaAbs(5, asm_.AddrOf(handler_at));
  asm_.Csrrw(0, csr_mtvec, 5);
  asm_.LaAbs(10, kDataBase);
  // VS = Initial and FS = Initial.
  asm_.Csrr(5, csr_mstatus);
  asm_.Lui(29, 2);
  asm_.Or(5, 5, 29);
  asm_.Ori(5, 5, 0x200);
  asm_.Csrrw(0, csr_mstatus, 5);
  // f10 = 1.5f, f11 = -2.5f: preloaded into the FP namespace through the
  // F extension's own move, never through the vector unit.
  asm_.Lw(9, 10, 64);
  asm_.FmvWX(10, 9);
  asm_.Lw(9, 10, 68);
  asm_.FmvWX(11, 9);
  asm_.Addi(20, 0, 7);                // x20 = 7 for vfmv.v.f
  // e32/m2: vl = 8, register groups of two.
  asm_.Vsetvli(7, 0, 0x11);
  asm_.Addi(12, 10, 0);               // A
  asm_.Addi(13, 10, 32);              // B
  asm_.Addi(14, 10, 72);              // seed
  asm_.Vle32(6, 14);                  // v6:v7 = seed (the merge's vs2)
  asm_.Vle32(8, 12);                  // v8:v9  = A
  asm_.Vle32(30, 14);                 // v30:v31 = seed (the move's target)
  asm_.Addi(15, 10, 104);
  asm_.Vle8(0, 15);                   // v0's byte 0 = the mask 0x5A
  // .vf: v4:v5 = A + f10 -- the scalar must come from f10, not x10.
  asm_.VfaddVf(4, 8, 10, true);
  // merge (masked, v0.t): v12 = v6 where v0 says vs2, f11 where it says scalar.
  asm_.VfmergeVfm(12, 6, 11, false);
  // splat: v14 = f11's bits in every element. The scalar comes from the FP
  // register (x20 holds a decoy 7 in the same field, never read).
  asm_.VfmvVf(14, 11);
  // vfmv.s.f at LMUL=2 with vd = v31 -- the single-register boundary: v31 is
  // not a legal LMUL=2 *group* base, yet the move writes element 0 of the one
  // register, legal at every LMUL and every register number.
  asm_.VfmvSf(31, 10);
  // vfmv.f.s ignores vstart (and VL): read element 0 out with vstart = 2 set.
  asm_.Addi(5, 0, 2);
  asm_.Csrrw(0, csr_vstart, 5);
  // vfmv.f.s reads v31[0] back through the f namespace, into f12 and into f0
  // (f0 is a real register).
  asm_.VfmvFs(12, 31);
  asm_.VfmvFs(0, 31);
  asm_.Addi(5, 0, 0);
  asm_.Csrrw(0, csr_vstart, 5);
  // The aligned group store publishes both halves: v30 (untouched seed) and
  // v31 (element 0 replaced, elements 1..3 still the seed).
  asm_.Addi(16, 10, 224);
  asm_.Vse32(30, 16);
  // Now e32/m1: the vstart rule. v28 carries its own seed; with vstart = 2
  // the move's only destination element (0) is below vstart, so NOTHING is
  // written and the whole seeded register survives. v30 then proves the
  // positive direction: with vstart = 0 the move places f10's bits in
  // element 0.
  asm_.Vsetvli(7, 0, 0x10);
  asm_.Addi(16, 10, 72);
  asm_.Vle32(30, 16);
  asm_.Addi(16, 10, 88);
  asm_.Vle32(28, 16);
  asm_.Addi(5, 0, 2);
  asm_.Csrrw(0, csr_vstart, 5);
  asm_.VfmvSf(28, 10);                // vstart = 2: no element is written
  asm_.Addi(5, 0, 0);
  asm_.Csrrw(0, csr_vstart, 5);
  asm_.VfmvSf(30, 10);                // vstart = 0: element 0 = f10's bits
  // Store the vector results and the two scalar read-backs.
  asm_.Vsetvli(7, 0, 0x11);          // publish the complete e32/m2 results
  asm_.Addi(16, 10, 112);
  asm_.Vse32(4, 16);                  // C = A + f10
  asm_.Addi(16, 10, 144);
  asm_.Vse32(12, 16);                 // D = merge
  asm_.Addi(16, 10, 176);
  asm_.Vse32(14, 16);                 // E = splat
  asm_.Vsetvli(7, 0, 0x10);          // the remaining observations are single registers
  asm_.Addi(16, 10, 208);
  asm_.Vse32(28, 16);                 // F = v28 (the vstart=2 no-write proof)
  asm_.Addi(16, 10, 256);
  asm_.Vse32(30, 16);                 // G = v30 (the vstart=0 positive move)
  asm_.LaAbs(6, kSlotBase);
  asm_.Fsd(12, 6, 0);                 // full f12, including NaN boxing
  asm_.Fsd(0, 6, 8);                  // full f0, which is not discarded
  asm_.Csrr(5, 0x001);
  asm_.Sd(5, 6, 16);                  // fflags
  asm_.Csrr(5, csr_mstatus);
  asm_.Sd(5, 6, 24);
  asm_.Exit();
  const int32_t entry = static_cast<int32_t>(asm_.AddrOf(main_at) - asm_.AddrOf(0));
  const uint32_t u = static_cast<uint32_t>(entry);
  asm_.Patch(0, (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
                    (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | 0x6f);
  for (size_t i = 0; i < asm_.words().size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, asm_.words()[i]);
  }

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.empty(),
        name + ": no trap is taken, got mcause=" + Dec(run.mcause) +
            " mepc=" + Dec(run.Slot(1)));
  // .vf with the preloaded f scalar.
  for (int i = 0; i < 8; i++) {
    const uint32_t got = run.Data32(112 + static_cast<uint64_t>(i) * 4);
    const uint32_t want = Fadd32(kFvA[i], 0x3FC00000u);
    Check(reporter, got == want,
          name + ": C[" + Dec(i) + "] = A + f10 (vf), expected 0x" +
              std::to_string(want) + " got 0x" + std::to_string(got));
  }
  // merge: mask 0x5A selects the scalar when v0[i] = 1 and vs2 otherwise.
  for (int i = 0; i < 8; i++) {
    const uint32_t want = (((0x5Au >> i) & 1u) != 0)
                              ? 0xC0200000u
                              : (0x7FC00000u + static_cast<uint32_t>(i));
    Check(reporter, run.Data32(144 + static_cast<uint64_t>(i) * 4) == want,
          name + ": D[" + Dec(i) + "] = vfmerge with v0.t, expected 0x" +
              std::to_string(want) + " got 0x" +
              std::to_string(run.Data32(144 + static_cast<uint64_t>(i) * 4)));
  }
  // splat: every element is f11's bits (-2.5f). An x-register splat would
  // deliver the integer 7 instead -- the consumer-visible f[rs1] direction.
  for (int i = 0; i < 8; i++) {
    Check(reporter, run.Data32(176 + static_cast<uint64_t>(i) * 4) == 0xC0200000u,
          name + ": E[" + Dec(i) + "] = vfmv.v.f of f11, got 0x" +
              std::to_string(run.Data32(176 + static_cast<uint64_t>(i) * 4)));
  }
  // vfmv.s.f at LMUL=2 on v31: element 0 holds f10's bits, elements 1..3 of
  // v31 still read the seeded pattern, and v30 is untouched -- exactly one
  // register, one element, legal where an LMUL-sized group could not be.
  Check(reporter, run.Data32(240) == 0x3FC00000u,
        name + ": vfmv.s.f wrote f10's bits to v31[0] (group store half at 240), got 0x" +
            std::to_string(run.Data32(240)));
  for (int i = 1; i < 4; i++) {
    Check(reporter, run.Data32(240 + static_cast<uint64_t>(i) * 4) ==
                        (0x7FC00004u + static_cast<uint32_t>(i)),
          name + ": vfmv.s.f left v31[" + Dec(i) + "] seeded at LMUL=2");
  }
  for (int i = 0; i < 4; i++) {
    Check(reporter, run.Data32(224 + static_cast<uint64_t>(i) * 4) ==
                        (0x7FC00000u + static_cast<uint32_t>(i)),
          name + ": vfmv.s.f did not touch v30[" + Dec(i) + "]");
  }
  // The vstart = 2 move: its only destination element (0) sits below vstart,
  // so NOTHING was written -- every seeded element of v28 survives exactly.
  for (int i = 0; i < 4; i++) {
    Check(reporter, run.Data32(208 + static_cast<uint64_t>(i) * 4) ==
                        (0x7FC00004u + static_cast<uint32_t>(i)),
          name + ": vfmv.s.f with vstart = 2 wrote nothing -- v28[" + Dec(i) +
              "] kept its seed, got 0x" +
              std::to_string(run.Data32(208 + static_cast<uint64_t>(i) * 4)));
  }
  // The vstart = 0 move on v30: element 0 = f10's bits, the rest still seed.
  Check(reporter, run.Data32(256) == 0x3FC00000u,
        name + ": vfmv.s.f with vstart = 0 wrote element 0, got 0x" +
            std::to_string(run.Data32(256)));
  // vfmv.f.s: the extracted element, NaN-boxed -- and the same value through
  // f0, which is a real register.
  Check(reporter, run.Slot(0) == 0xFFFF'FFFF'3FC0'0000ull,
        name + ": vfmv.f.s NaN-boxes into f12, got " + U64(run.Slot(0)));
  Check(reporter, run.Slot(1) == 0xFFFF'FFFF'3FC0'0000ull,
        name + ": vfmv.f.s into f0 is real (no discard), got " + U64(run.Slot(1)));
  Check(reporter, (run.Slot(2) & 0x1Full) == 0,
        name + ": the moves and merges raise no flag, got 0x" +
            std::to_string(run.Slot(2) & 0x1Full));
  Check(reporter, ((run.Slot(3) >> 9) & 3ull) == 3ull,
        name + ": mstatus.VS is Dirty");
  Check(reporter, ((run.Slot(3) >> 13) & 3ull) == 3ull,
        name + ": mstatus.FS is Dirty after the vector FP macros");
  Check(reporter, run.vec_trap == 0,
        name + ": the engine counted no trap, got " + Dec(run.vec_trap));
  return run;
}

// FP slide-1 uses f0, not x0; raw vector NaNs never become numerical operands.
void PhaseFpSlidesCore(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                       const Geometry& g, const std::string& name) {
  for (const bool wide : {false, true}) {
    const int n = wide ? 4 : 8;
    const int bytes = wide ? 8 : 4;
    const uint64_t mask = wide ? UINT64_MAX : UINT64_C(0xFFFFFFFF);
    const uint64_t scalar = wide ? UINT64_C(0x7FF423456789ABCD)
                                 : UINT64_C(0xFFFFFFFF7FAABCDE);
    const uint64_t source[8] = {
        wide ? UINT64_C(0x7FF4123456789ABC) : UINT64_C(0x7FA12345),
        wide ? UINT64_C(0x8000000000000000) : UINT64_C(0x80000000),
        1, wide ? UINT64_C(0xFFF0000000000000) : UINT64_C(0xFF800000),
        0, UINT64_C(0x7FC98765), UINT64_C(0x40490FDB), UINT64_C(0xBF800000)};
    Scenario sc;
    for (int i = 0; i < n; ++i) {
      if (wide) {
        sc.Put64(static_cast<uint64_t>(i * bytes), source[i]);
        sc.Put64(32 + static_cast<uint64_t>(i * bytes), UINT64_C(0xDEADBEEFDEADBEEF));
      } else {
        sc.Put32(static_cast<uint64_t>(i * bytes), static_cast<uint32_t>(source[i]));
        sc.Put32(32 + static_cast<uint64_t>(i * bytes), 0xDEADBEEF);
      }
    }
    sc.Put64(64, scalar);
    sc.Put64(72, 0);
    sc.Put64(80, 0xA5);
    Asm a(g.reset_vector);
    a.JalX0(0, 0);
    const size_t handler = a.Here();
    a.Csrr(5, 0x342);
    a.LaAbs(6, kSlotBase);
    a.Sd(5, 6, 64);
    a.Csrr(5, 0x341);
    a.Addi(5, 5, 4);
    a.Csrrw(0, 0x341, 5);
    a.Mret();
    const size_t main = a.Here();
    a.LaAbs(5, a.AddrOf(handler));
    a.Csrrw(0, 0x305, 5);
    a.Csrr(5, 0x300);
    a.Lui(29, 2);
    a.Or(5, 5, 29);
    a.Ori(5, 5, 0x200);
    a.Csrrw(0, 0x300, 5);
    a.LaAbs(10, kDataBase);
    const uint32_t vtype = wide ? 0x19 : 0x11;  // e32/e64, m2, tu, mu
    for (int cell = 0; cell < 8; ++cell) {
      a.Addi(11, 0, n);
      a.Vsetvli(7, 11, vtype);
      a.Addi(12, 10, 0);
      if (wide) a.Vle64(8, 12); else a.Vle32(8, 12);
      a.Addi(12, 10, 32);
      if (wide) a.Vle64(16, 12); else a.Vle32(16, 12);
      a.Addi(12, 10, 80);
      a.Vle8(0, 12);
      a.Fld(0, 10, cell == 5 ? 72 : 64);
      if (cell == 6 || cell == 7) {
        a.Addi(11, 0, cell == 6 ? n - 1 : 0);
        a.Vsetvli(7, 11, vtype | 0x40);  // ta, but vstart>=vl is no-op
      }
      const int start = cell == 2 ? 1 : (cell == 6 ? n - 1 : 0);
      a.Addi(5, 0, start);
      a.Csrrw(0, 0x008, 5);
      const bool down = cell == 1 || cell == 3 || cell == 4 || cell == 7;
      const bool inplace = cell == 4;
      a.VfOp(inplace ? 8 : 16, 8, 0, down ? 0x0F : 0x0E, 5, cell != 3);
      a.Addi(11, 0, n);
      a.Vsetvli(7, 11, vtype);
      a.Addi(12, 10, 96 + cell * 32);
      if (wide) a.Vse64(inplace ? 8 : 16, 12); else a.Vse32(inplace ? 8 : 16, 12);
    }
    a.LaAbs(6, kSlotBase);
    a.Fsd(0, 6, 0);
    a.Csrr(5, 0x001);
    a.Sd(5, 6, 8);
    // FS-Off must refuse a slide before any vector write. The older status
    // write retires first; the trap handler skips exactly that instruction.
    a.Addi(5, 0, 0x200);
    a.Csrrw(0, 0x300, 5);
    a.VfOp(16, 8, 0, 0x0E, 5, true);
    a.Addi(11, 0, n);
    a.Vsetvli(7, 11, vtype);
    a.Addi(12, 10, 352);
    if (wide) a.Vse64(16, 12); else a.Vse32(16, 12);
    a.Exit();
    const uint32_t delta = static_cast<uint32_t>(a.AddrOf(main) - a.AddrOf(0));
    a.Patch(0, (((delta >> 20) & 1u) << 31) | (((delta >> 1) & 0x3FFu) << 21) |
                   (((delta >> 11) & 1u) << 20) | (((delta >> 12) & 0xFFu) << 12) | 0x6f);
    for (size_t i = 0; i < a.words().size(); ++i)
      sc.image.Put(g.reset_vector + 4ull * i, a.words()[i]);
    const std::string tag = name + (wide ? " sew64" : " sew32");
    RunResult run = Execute(dut, reporter, g, tag, sc);
    for (int cell = 0; cell < 8; ++cell) {
      const bool down = cell == 1 || cell == 3 || cell == 4 || cell == 7;
      for (int i = 0; i < n; ++i) {
        uint64_t want = cell == 4 ? source[i] : UINT64_C(0xDEADBEEFDEADBEEF);
        const bool active = cell != 6 && cell != 7 && !(cell == 2 && i == 0) &&
                            !(cell == 3 && ((0xA5 >> i) & 1) == 0);
        if (active) {
          if (down ? i == n - 1 : i == 0)
            want = cell == 5 ? (wide ? 0 : UINT64_C(0x7FC00000)) : scalar;
          else want = source[down ? i + 1 : i - 1];
        }
        const uint64_t offset = 96 + static_cast<uint64_t>(cell * 32 + i * bytes);
        uint64_t got = run.Data32(offset);
        if (wide) got |= static_cast<uint64_t>(run.Data32(offset + 4)) << 32;
        Check(reporter, got == (want & mask),
              tag + " cell" + Dec(cell) + " element" + Dec(i) + ": expected " +
                  U64(want & mask) + " got " + U64(got));
      }
    }
    Check(reporter, run.traps.size() == 1 && run.Slot(8) == 2,
          tag + ": exactly the FS-Off slide traps illegal");
    Check(reporter, run.Slot(0) == scalar, tag + ": f0 raw payload is preserved");
    Check(reporter, run.Slot(1) == 0, tag + ": raw slides preserve fflags");
    for (int i = 0; i < n; ++i) {
      const uint64_t offset = 352 + static_cast<uint64_t>(i * bytes);
      uint64_t got = run.Data32(offset);
      if (wide) got |= static_cast<uint64_t>(run.Data32(offset + 4)) << 32;
      Check(reporter, got == (UINT64_C(0xDEADBEEFDEADBEEF) & mask),
            tag + ": FS-Off slide leaves destination element" + Dec(i) + " unchanged");
    }
  }
}

// --- phase 4: FMA (both forms, old-destination RAW), widening .w/.vf, ROD ----
RunResult PhaseFpWideFma(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                         const Geometry& g, const std::string& name) {
  Scenario sc;
  const uint32_t csr_mstatus = 0x300, csr_mtvec = 0x305, csr_mepc = 0x341,
                 csr_mcause = 0x342;
  //   0   P[0..3] (FMA vs1)       16  Q[0..3] (FMA vs2)   32  R[0..3] (old vd)
  //   48  f10 block: 1.5f         52  0.5f
  //   56  W[0..1] wide (f64)      72  N[0..1] narrow f32
  //   80  D64[0..1] f64 ROD sources (element 0 a ROD/RNE tie, element 1 a
  //       quarter that ROD rounds up and RNE does not)
  //   96  C  (fma.vv)  112 D (fma.vf)  128 Wa (vfwadd.wv)  144 Wb (vfwsub.wv)
  //   160 Wc (vfwadd.vf)           176 Ro (rod)
  const uint32_t p[4] = {0x40000000u, 0x40400000u, 0xBF800000u, 0x3F800000u};   // 2 3 -1 1
  const uint32_t q[4] = {0x40800000u, 0x3FA00000u, 0x40000000u, 0x40C00000u};   // 4 1.25 2 6
  const uint32_t r[4] = {0x3F000000u, 0x40200000u, 0xBFC00000u, 0x3E800000u};   // .5 2.5 -1.5 .25
  for (int i = 0; i < 4; i++) {
    sc.Put32(static_cast<uint64_t>(i) * 4, p[i]);
    sc.Put32(16 + static_cast<uint64_t>(i) * 4, q[i]);
    sc.Put32(32 + static_cast<uint64_t>(i) * 4, r[i]);
  }
  sc.Put32(48, 0x3FC00000u);          // f10 = 1.5f
  sc.Put32(52, 0x3F000000u);          // f11 = 0.5f
  const uint64_t w[2] = {0x4004000000000000ull, 0xC004000000000000ull};  // 2.5 -2.5
  const uint32_t nv[2] = {0x40400000u, 0x40800000u};                      // 3 4
  sc.Put64(56, w[0]);
  sc.Put64(64, w[1]);
  sc.Put32(72, nv[0]);
  sc.Put32(76, nv[1]);
  // ROD sources: element 0 = 1.0 + 2^-24 (exact halfway: ROD -> 1+2^-23, RNE
  // would keep 1.0), element 1 = 1.0 + 2^-25 (a quarter: ROD -> 1+2^-23, RNE
  // keeps 1.0).
  const uint64_t rod_src[2] = {0x3FF0000000000000ull + (1ull << 27),
                               0x3FF0000000000000ull + (1ull << 26)};
  sc.Put64(80, rod_src[0]);
  sc.Put64(88, rod_src[1]);

  Asm asm_(g.reset_vector);
  asm_.JalX0(0, 0);
  const size_t handler_at = asm_.Here();
  asm_.Csrr(5, csr_mcause);
  asm_.LaAbs(6, kSlotBase);
  asm_.Sd(5, 6, 64);
  asm_.Csrr(5, csr_mepc);
  asm_.Addi(5, 5, 4);
  asm_.Csrrw(0, csr_mepc, 5);
  asm_.Mret();
  const size_t main_at = asm_.Here();
  asm_.LaAbs(5, asm_.AddrOf(handler_at));
  asm_.Csrrw(0, csr_mtvec, 5);
  asm_.LaAbs(10, kDataBase);
  asm_.Csrr(5, csr_mstatus);
  asm_.Lui(29, 2);
  asm_.Or(5, 5, 29);
  asm_.Ori(5, 5, 0x200);
  asm_.Csrrw(0, csr_mstatus, 5);
  asm_.Lw(9, 10, 48);
  asm_.FmvWX(10, 9);
  asm_.Lw(9, 10, 52);
  asm_.FmvWX(11, 9);
  asm_.Vsetvli(7, 0, 0x10);           // e32/m1: vl = 4
  asm_.Addi(12, 10, 0);
  asm_.Addi(13, 10, 16);
  asm_.Addi(14, 10, 32);
  asm_.Vle32(2, 12);                  // v2 = P (vs1)
  asm_.Vle32(3, 13);                  // v3 = Q (vs2)
  asm_.Vle32(4, 14);                  // v4 = R
  // vfmacc.vv v5, v2, v3 with the old destination seeded to 2*R: the seed is
  // an exact self add of v4, so the accumulate form's third source is a known
  // value distinct from every other operand -- old-destination RAW, in family
  // 11's exact-overlap sense.
  asm_.VfaddVv(5, 4, 4);              // v5 = R + R
  asm_.VfmaccVv(5, 2, 3, true);       // v5 = v5 + v2*v3
  asm_.VfaddVv(6, 4, 4);
  asm_.VfmaccVf(6, 3, 10, true);      // v6 = v6 + f10*v3
  // widening: the wide operand comes from an e64/m1 load (legal there:
  // EEW == SEW); the narrow section runs at vl = 2 so every operand and both
  // wide destination elements are defined.
  asm_.Vsetvli(7, 0, 0x18);           // e64/m1: vl = 2
  asm_.Addi(15, 10, 56);
  asm_.Vle64(8, 15);                  // v8 = W (wide)
  asm_.Addi(5, 0, 2);
  asm_.Vsetvli(7, 5, 0x10);           // e32/m1, vl = 2
  asm_.Addi(15, 10, 72);
  asm_.Vle32(16, 15);                 // narrow source disjoint from wide v8:v9
  asm_.VfwaddWv(10, 8, 16, true);     // v10:v11 = W + N
  asm_.VfwsubWv(12, 8, 16, true);     // v12:v13 = W - N
  asm_.VfwaddVf(14, 16, 10, true);    // v14:v15 = N + f10 promoted to double
  // narrowing round-to-odd: the f64 sources land in v2 (e64/m1), the convert
  // runs at e32 with vl = 2 -- the source group is v2:v3, and only its first
  // two elements carry the phase's values.
  asm_.Vsetvli(7, 0, 0x18);
  asm_.Addi(15, 10, 80);
  asm_.Vle64(2, 15);                  // v2 = the two f64 ROD sources
  asm_.Addi(5, 0, 2);
  asm_.Vsetvli(7, 5, 0x10);           // e32/m1, vl = 2
  asm_.VfncvtRod(4, 2, true);         // v4 = ROD(v2) (source group v2:v3)
  // store everything: the wide results from e64/m1 (their two 64-bit
  // elements are one register's worth), the rest at e32.
  asm_.Vsetvli(7, 0, 0x18);           // e64/m1
  asm_.Addi(16, 10, 128);
  asm_.Vse64(10, 16);
  asm_.Addi(16, 10, 144);
  asm_.Vse64(12, 16);
  asm_.Addi(16, 10, 160);
  asm_.Vse64(14, 16);
  asm_.Addi(5, 0, 2);
  asm_.Vsetvli(7, 5, 0x10);           // e32/m1, vl = 2
  asm_.Addi(16, 10, 176);
  asm_.Vse32(4, 16);
  asm_.Vsetvli(7, 0, 0x10);           // e32/m1, vl = 4, for the FMA results
  asm_.Addi(16, 10, 96);
  asm_.Vse32(5, 16);
  asm_.Addi(16, 10, 112);
  asm_.Vse32(6, 16);
  asm_.LaAbs(6, kSlotBase);
  asm_.Csrr(5, 0x001);
  asm_.Sd(5, 6, 16);
  asm_.Exit();
  const int32_t entry = static_cast<int32_t>(asm_.AddrOf(main_at) - asm_.AddrOf(0));
  const uint32_t u = static_cast<uint32_t>(entry);
  asm_.Patch(0, (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
                    (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | 0x6f);
  for (size_t i = 0; i < asm_.words().size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, asm_.words()[i]);
  }

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.empty(),
        name + ": no trap is taken, got mcause=" + Dec(run.mcause));
  for (int i = 0; i < 4; i++) {
    // The self-add seeds the old destination exactly (r + r would not), so
    // the FMA's third source is 2*r.
    const uint32_t seed = Fadd32(r[i], r[i]);
    const uint32_t want = Fma32(p[i], q[i], seed);
    Check(reporter, run.Data32(96 + static_cast<uint64_t>(i) * 4) == want,
          name + ": vfmacc.vv[" + Dec(i) + "] with old-destination RAW");
    const uint32_t wantvf = Fma32(0x3FC00000u, q[i], seed);
    Check(reporter, run.Data32(112 + static_cast<uint64_t>(i) * 4) == wantvf,
          name + ": vfmacc.vf[" + Dec(i) + "] with the f10 scalar and RAW");
  }
  for (int i = 0; i < 2; i++) {
    Check(reporter, run.Data64(128 + static_cast<uint64_t>(i) * 8) ==
                        WideAdd64(w[i], nv[i]),
          name + ": vfwadd.wv[" + Dec(i) + "] = wide + narrow");
    Check(reporter, run.Data64(144 + static_cast<uint64_t>(i) * 8) ==
                        WideSub64(w[i], nv[i]),
          name + ": vfwsub.wv[" + Dec(i) + "] = wide - narrow");
    Check(reporter, run.Data64(160 + static_cast<uint64_t>(i) * 8) ==
                        (i == 0 ? 0x4012000000000000ull : 0x4016000000000000ull),
          name + ": vfwadd.vf[" + Dec(i) + "] = 3.0/4.0 + 1.5 promoted to double");
    Check(reporter, run.Data32(176 + static_cast<uint64_t>(i) * 4) ==
                        Rod64to32(rod_src[i]),
          name + ": vfncvt.rod[" + Dec(i) + "] follows round-to-odd, got 0x" +
              std::to_string(run.Data32(176 + static_cast<uint64_t>(i) * 4)) +
              " want 0x" + std::to_string(Rod64to32(rod_src[i])));
  }
  Check(reporter, run.vec_trap == 0,
        name + ": the engine counted no trap, got " + Dec(run.vec_trap));
  return run;
}

// --- phase 5: every reserved and over-wide FP-space encoding refuses the
// --- same precise way: exactly one illegal-instruction trap at the
// --- instruction's own PC, counted by the engine, with no destination
// --- element written. The full standard core does not stop on an undecoded
// --- OP-V word -- reserved encodings decode as a refused vector macro.
RunResult PhaseFpIllegalVec(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                            const Geometry& g, const std::string& name) {
  struct Cell { const char* tag; bool seed; };
  const std::vector<Cell> cells = {
      {"sqrt-selector", false},   // 0x13 with a reserved selector (0x01)
      {"vfmv-vf-vs2", true},      // vfmv.v.f's OPFVV neighbour (f3=001)
      {"move-vm0", false},        // a scalar move with vm = 0
      {"fmvfs-rs1", false},       // vfmv.f.s with rs1 != 0
      {"fmvsf-vs2", true},        // vfmv.s.f with vs2 != 0
      {"merge-opfvv", false},     // the merge group's OPFVV encoding
      {"conv-opfvf", false},      // the conversion group's OPFVF encoding
      {"vfmv-vf-nz-vs2", true},   // vfmv.v.f with vs2 != 0 (f3=101, vm=1)
      {"merge-v0-masked", true},  // vfmerge.vfm v0, v0.t: mask-dst overlap
      {"widefma-e64", true},      // vfwmacc.vv at SEW=64: 2*SEW leaves ELEN
  };
  for (size_t c = 0; c < cells.size(); c++) {
    Asm tmp(g.reset_vector);
    switch (c) {
      case 0: tmp.VfOp(31, 2, 0x01, 0x13, 1, true); break;
      case 1: tmp.VfOp(31, 3, 10, 0x17, 1, true); break;   // OPFVV 0x17
      case 2: tmp.VfOp(31, 2, 0, 0x10, 1, false); break;   // vfmv.f.s vm=0
      case 3: tmp.VfOp(31, 2, 5, 0x10, 1, true); break;    // vfmv.f.s rs1!=0
      case 4: tmp.VfOp(31, 5, 10, 0x10, 5, true); break;   // vfmv.s.f vs2!=0
      case 5: tmp.VfOp(31, 2, 10, 0x17, 1, false); break;  // 0x17 in OPFVV
      case 6: tmp.VfOp(31, 2, 0x02, 0x12, 5, true); break; // conv in OPFVF
      case 7: tmp.VfOp(31, 3, 10, 0x17, 5, true); break;   // splat vs2!=0
      case 8: tmp.VfmergeVfm(0, 2, 11, false); break;      // masked vd = v0
      default: tmp.VfOp(4, 2, 3, 0x3C, 1, true); break;    // widen at e64
    }
    const uint32_t bad = tmp.words()[0];
    Scenario sc;
    // The seed a confused macro would disturb (and the store-back region the
    // seeded cells observe at +32).
    for (int i = 0; i < 8; i++) {
      sc.Put32(static_cast<uint64_t>(i) * 4, 0xA0000000u + static_cast<uint32_t>(i));
    }
    Asm asm_(g.reset_vector);
    asm_.JalX0(0, 0);
    const size_t handler_at = asm_.Here();
    asm_.Csrr(5, 0x342);
    asm_.LaAbs(6, kSlotBase);
    asm_.Sd(5, 6, 64);
    asm_.Csrr(5, 0x341);
    asm_.Sd(5, 6, 72);
    asm_.Addi(5, 5, 4);
    asm_.Csrrw(0, 0x341, 5);
    asm_.Mret();
    const size_t main_at = asm_.Here();
    asm_.LaAbs(5, asm_.AddrOf(handler_at));
    asm_.Csrrw(0, 0x305, 5);
    asm_.LaAbs(10, kDataBase);
    asm_.Csrr(5, 0x300);
    asm_.Lui(29, 2);
    asm_.Or(5, 5, 29);
    asm_.Ori(5, 5, 0x200);
    asm_.Csrrw(0, 0x300, 5);
    asm_.Vsetvli(7, 0, 0x11);         // e32/m2: vl = 8
    asm_.Addi(14, 10, 0);
    asm_.Vle32(30, 14);               // seed the destination group v30:v31
    if (c == 9) {
      asm_.Vsetvli(7, 0, 0x18);       // e64/m1 for the over-wide widen cell
    }
    asm_.Addi(0, 0, 0);
    asm_.Patch(asm_.Here() - 1, bad);   // traps; the handler skips it
    asm_.Vsetvli(7, 0, 0x11);         // back to e32/m2 for the check store
    asm_.Addi(16, 10, 32);
    asm_.Vse32(30, 16);               // publish the seeded group
    asm_.LaAbs(6, kSlotBase);
    asm_.Exit();
    const int32_t entry = static_cast<int32_t>(asm_.AddrOf(main_at) - asm_.AddrOf(0));
    const uint32_t uu = static_cast<uint32_t>(entry);
    asm_.Patch(0, (((uu >> 20) & 1u) << 31) | (((uu >> 1) & 0x3FFu) << 21) |
                      (((uu >> 11) & 1u) << 20) | (((uu >> 12) & 0xFFu) << 12) | 0x6f);
    for (size_t i = 0; i < asm_.words().size(); i++) {
      sc.image.Put(g.reset_vector + 4ull * i, asm_.words()[i]);
    }
    RunResult run;
    bool stopped = false;
    try {
      run = Execute(dut, reporter, g,
                    name + std::string(" (") + cells[c].tag + ")", sc);
    } catch (const Failure&) {
      stopped = true;
    }
    if (stopped) {
      Check(reporter, false,
            name + std::string(" (") + cells[c].tag +
                "): the encoding stopped the front end -- the full standard "
                "core must take a precise illegal-instruction trap instead");
      continue;
    }
    Check(reporter, run.traps.size() == 1,
          name + std::string(" (") + cells[c].tag + "): exactly one trap, got " +
              Dec(static_cast<uint64_t>(run.traps.size())));
    Check(reporter, run.mcause == 2,
          name + std::string(" (") + cells[c].tag +
              "): the reserved form is an illegal instruction, mcause=" +
              Dec(run.mcause));
    Check(reporter, run.vec_trap == 1,
          name + std::string(" (") + cells[c].tag +
              "): the vector engine counted the refused macro, got " +
              Dec(run.vec_trap));
    Check(reporter, run.vec_fault == 0,
          name + std::string(" (") + cells[c].tag +
              "): no element fault was reported, got " + Dec(run.vec_fault));
    if (cells[c].seed) {
      for (int i = 0; i < 8; i++) {
        Check(reporter, run.Data32(static_cast<uint64_t>(i) * 4) ==
                            (0xA0000000u + static_cast<uint32_t>(i)),
              name + std::string(" (") + cells[c].tag + "): the refused macro "
                     "wrote no destination element -- seed " + Dec(i) +
                     " survived");
      }
    }
  }
  return RunResult{};
}

// --- phase 6: FS = Off traps a vector FP macro; the handler's older `csrw
// --- mstatus` (FS <- Initial) retires first, so the same macro commits.
RunResult PhaseFpFsOffVec(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                          const Geometry& g, const std::string& name) {
  Scenario sc;
  const uint32_t csr_mstatus = 0x300, csr_mtvec = 0x305, csr_mepc = 0x341,
                 csr_mcause = 0x342;
  const uint64_t a_addr = kDataBase + 0;
  const uint64_t b_addr = kDataBase + 16;
  const uint64_t c_addr = kDataBase + 32;
  for (int i = 0; i < 4; i++) {
    sc.Put32(static_cast<uint64_t>(i) * 4, kFpA[i]);
    sc.Put32(16 + static_cast<uint64_t>(i) * 4, kFpB[i]);
  }

  Asm asm_(g.reset_vector);
  asm_.JalX0(0, 0);
  const size_t handler_at = asm_.Here();
  // The handler records the trap, enables FS (an *older* instruction in the
  // restart ordering: it retires before the retried macro), and returns.
  asm_.Csrr(5, csr_mcause);
  asm_.LaAbs(6, kSlotBase);
  asm_.Sd(5, 6, 64);
  asm_.Csrr(5, csr_mepc);
  asm_.Sd(5, 6, 72);
  asm_.Csrr(5, csr_mstatus);
  asm_.Lui(29, 2);
  asm_.Or(5, 5, 29);                  // FS = Initial; preserve trap privilege state
  asm_.Csrrw(0, csr_mstatus, 5);
  asm_.Mret();
  const size_t main_at = asm_.Here();
  asm_.LaAbs(5, asm_.AddrOf(handler_at));
  asm_.Csrrw(0, csr_mtvec, 5);
  asm_.LaAbs(10, a_addr);
  asm_.LaAbs(11, b_addr);
  asm_.LaAbs(12, c_addr);
  // VS = Initial only: FP state stays Off at reset.
  asm_.Csrr(5, csr_mstatus);
  asm_.Ori(5, 5, 0x200);
  asm_.Csrrw(0, csr_mstatus, 5);
  asm_.Vsetvli(7, 0, 0x10);           // e32/m1 -- vset needs VS, not FS
  asm_.Vle32(0, 10);
  asm_.Vle32(1, 11);
  asm_.VfaddVv(2, 0, 1);              // traps once (FS Off), commits on retry
  // After activation: preload f10 with A[0]'s bits through the FP namespace,
  // then vfmv.s.f moves that scalar into element 0 of v31.
  asm_.Lw(9, 10, 0);
  asm_.FmvWX(10, 9);
  asm_.VfmvSf(31, 10);                // v31[0] = f10's bits
  asm_.Vse32(2, 12);
  asm_.Addi(13, 12, 16);
  asm_.Vse32(31, 13);
  asm_.LaAbs(6, kSlotBase);
  asm_.Csrr(5, 0x001);
  asm_.Sd(5, 6, 0);
  asm_.Csrr(5, csr_mstatus);
  asm_.Sd(5, 6, 8);
  asm_.Exit();
  const int32_t entry = static_cast<int32_t>(asm_.AddrOf(main_at) - asm_.AddrOf(0));
  const uint32_t u = static_cast<uint32_t>(entry);
  asm_.Patch(0, (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
                    (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | 0x6f);
  for (size_t i = 0; i < asm_.words().size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, asm_.words()[i]);
  }

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.size() == 1,
        name + ": exactly one trap is taken, got " +
            Dec(static_cast<uint64_t>(run.traps.size())));
  Check(reporter, run.mcause == 2,
        name + ": the FS=Off vector FP macro traps illegal, mcause=" +
            Dec(run.mcause));
  Check(reporter, run.vec_trap == 1,
        name + ": the vector engine counted exactly one trap, got " +
            Dec(run.vec_trap));
  // After the activation the same computation commits.
  for (int i = 0; i < 4; i++) {
    const uint32_t got = run.Data32(32 + static_cast<uint64_t>(i) * 4);
    const uint32_t want = Fadd32(kFpA[i], kFpB[i]);
    Check(reporter, got == want,
          name + ": C[" + Dec(i) + "] commits after the handler's csrw mstatus");
  }
  Check(reporter, run.Data32(48) == 0x3F800000u,
        name + ": vfmv.s.f moved f10's bits (A[0]) into v31[0] after "
                "activation, got 0x" + std::to_string(run.Data32(48)));
  Check(reporter, ((run.Slot(1) >> 9) & 3ull) == 3ull,
        name + ": mstatus.VS is Dirty");
  Check(reporter, ((run.Slot(1) >> 13) & 3ull) == 3ull,
        name + ": the vector FP macro dirtied mstatus.FS");
  return run;
}

// ============================================================================
// Zvbb at the core (CASE=rvv.zvbb_core).
//
// The vector bit-manipulation instructions (riscv-opcodes `rv_zvbb`), issued
// through fetch, decode, dispatch, the vector engine and the integer ALU lane.
// Every result is compared bit-exactly against a host model of the operation
// over 32-bit elements; the reserved-id direction and the 2*SEW > ELEN
// direction are required to trap illegal.
// ============================================================================
uint32_t Ror32(uint32_t x, uint32_t n) {
  n &= 31;
  return n ? ((x >> n) | (x << (32 - n))) : x;
}
uint32_t Rol32(uint32_t x, uint32_t n) {
  n &= 31;
  return n ? ((x << n) | (x >> (32 - n))) : x;
}
uint32_t Brev32(uint32_t x) {
  uint32_t r = 0;
  for (int i = 0; i < 32; i++) r = (r << 1) | ((x >> i) & 1u);
  return r;
}
uint32_t Brev8x4(uint32_t x) {
  uint32_t r = 0;
  for (int b = 0; b < 4; b++) {
    uint32_t byte = (x >> (8 * b)) & 0xFFu;
    uint32_t rb = 0;
    for (int i = 0; i < 8; i++) rb = (rb << 1) | ((byte >> i) & 1u);
    r |= rb << (8 * b);
  }
  return r;
}
uint32_t Rev8x4(uint32_t x) {
  return ((x & 0xFFu) << 24) | ((x & 0xFF00u) << 8) |
         ((x >> 8) & 0xFF00u) | ((x >> 24) & 0xFFu);
}
uint32_t Clz32(uint32_t x) {
  uint32_t c = 0;
  for (int i = 31; i >= 0; i--) {
    if ((x >> i) & 1u) break;
    c++;
  }
  return c;
}
uint32_t Ctz32(uint32_t x) {
  uint32_t c = 0;
  for (int i = 0; i < 32; i++) {
    if ((x >> i) & 1u) break;
    c++;
  }
  return c;
}
uint32_t Pop32(uint32_t x) {
  uint32_t c = 0;
  for (int i = 0; i < 32; i++) c += ((x >> i) & 1u);
  return c;
}

constexpr uint32_t kZvA[4] = {0xF0F0F0F0u, 0x00000001u, 0x80000000u, 0x12345678u};
constexpr uint32_t kZvB[4] = {0x0F0F0F0Fu, 0x00000003u, 0x00000025u, 0x00000024u};

// The program: enable VS, vsetvli e32/m1, load A and B, run every newly
// decoded Zvbb operation, store each result register, exit.
std::vector<uint32_t> BuildZvbbArithProgram(const Geometry& g, uint64_t a_addr,
                                            uint64_t b_addr, uint64_t c_addr) {
  Asm asm_(g.reset_vector);
  const uint32_t csr_mstatus = 0x300, csr_mtvec = 0x305, csr_mepc = 0x341,
                 csr_mcause = 0x342;
  asm_.JalX0(0, 0);
  const size_t handler_at = asm_.Here();
  asm_.Csrr(5, csr_mcause);
  asm_.LaAbs(6, kSlotBase);
  asm_.Sd(5, 6, 64);
  asm_.Csrr(5, csr_mepc);
  asm_.Sd(5, 6, 72);
  asm_.Addi(5, 5, 4);
  asm_.Csrrw(0, csr_mepc, 5);
  asm_.Mret();
  const size_t main_at = asm_.Here();
  asm_.LaAbs(5, asm_.AddrOf(handler_at));
  asm_.Csrrw(0, csr_mtvec, 5);
  asm_.LaAbs(10, a_addr);
  asm_.LaAbs(11, b_addr);
  asm_.LaAbs(12, c_addr);
  asm_.Csrr(5, csr_mstatus);
  asm_.Ori(5, 5, 0x200);
  asm_.Csrrw(0, csr_mstatus, 5);
  asm_.Vsetvli(7, 0, 0x10);      // e32, m1 -> vl = 4
  asm_.Vle32(0, 10);
  asm_.Vle32(1, 11);
  asm_.VandnVv(2, 0, 1);
  asm_.VrorVv(3, 0, 1);
  asm_.VrolVv(4, 0, 1);
  asm_.VbitmanV(5, 0, 0x0Au);    // vbrev
  asm_.VbitmanV(6, 0, 0x08u);    // vbrev8
  asm_.VbitmanV(7, 0, 0x09u);    // vrev8
  asm_.VwsllVv(8, 0, 1);         // widening: v8:v9 hold four 64-bit results
  asm_.VbitmanV(10, 0, 0x0Cu);   // vclz
  asm_.VbitmanV(11, 0, 0x0Du);   // vctz
  asm_.VbitmanV(12, 0, 0x0Eu);   // vcpop
  for (int r = 2; r <= 12; r++) {
    // v8's group spans v8:v9, so both are stored (each vse32 reads one
    // register's four 32-bit words of the wide group).
    asm_.Vse32(static_cast<uint32_t>(r), 12);
    asm_.Addi(12, 12, 16);
  }
  asm_.Exit();
  const int32_t entry = static_cast<int32_t>(asm_.AddrOf(main_at) - asm_.AddrOf(0));
  const uint32_t u = static_cast<uint32_t>(entry);
  asm_.Patch(0, (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
                    (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | 0x6f);
  return asm_.words();
}

RunResult PhaseZvbbArith(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                         const Geometry& g, const std::string& name) {
  Scenario sc;
  const uint64_t a_addr = kDataBase + 0;
  const uint64_t b_addr = kDataBase + 16;
  const uint64_t c_addr = kDataBase + 32;
  for (int i = 0; i < 4; i++) {
    sc.Put32(static_cast<uint64_t>(i) * 4, kZvA[i]);
    sc.Put32(16 + static_cast<uint64_t>(i) * 4, kZvB[i]);
  }
  const std::vector<uint32_t> words = BuildZvbbArithProgram(g, a_addr, b_addr, c_addr);
  for (size_t i = 0; i < words.size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, words[i]);
  }

  RunResult run = Execute(dut, reporter, g, name, sc);
  Check(reporter, run.traps.empty(),
        name + ": no trap is taken, got mcause=" + Dec(run.mcause));
  // Region k holds one destination register: 4 words at c_addr + 16*k.
  const auto word = [&](int region, int i) {
    return run.Data32(32 + static_cast<uint64_t>(region) * 16 +
                      static_cast<uint64_t>(i) * 4);
  };
  for (int i = 0; i < 4; i++) {
    Check(reporter, word(0, i) == (kZvA[i] & ~kZvB[i]),
          name + ": vandn[" + std::to_string(i) + "] expected 0x" +
              std::to_string(kZvA[i] & ~kZvB[i]) + " got 0x" +
              std::to_string(word(0, i)));
    Check(reporter, word(1, i) == Ror32(kZvA[i], kZvB[i]),
          name + ": vror[" + std::to_string(i) + "] expected 0x" +
              std::to_string(Ror32(kZvA[i], kZvB[i])) + " got 0x" +
              std::to_string(word(1, i)));
    Check(reporter, word(2, i) == Rol32(kZvA[i], kZvB[i]),
          name + ": vrol[" + std::to_string(i) + "] expected 0x" +
              std::to_string(Rol32(kZvA[i], kZvB[i])) + " got 0x" +
              std::to_string(word(2, i)));
    Check(reporter, word(3, i) == Brev32(kZvA[i]),
          name + ": vbrev[" + std::to_string(i) + "] expected 0x" +
              std::to_string(Brev32(kZvA[i])) + " got 0x" +
              std::to_string(word(3, i)));
    Check(reporter, word(4, i) == Brev8x4(kZvA[i]),
          name + ": vbrev8[" + std::to_string(i) + "] expected 0x" +
              std::to_string(Brev8x4(kZvA[i])) + " got 0x" +
              std::to_string(word(4, i)));
    Check(reporter, word(5, i) == Rev8x4(kZvA[i]),
          name + ": vrev8[" + std::to_string(i) + "] expected 0x" +
              std::to_string(Rev8x4(kZvA[i])) + " got 0x" +
              std::to_string(word(5, i)));
    Check(reporter, word(8, i) == Clz32(kZvA[i]),
          name + ": vclz[" + std::to_string(i) + "] expected " +
              std::to_string(Clz32(kZvA[i])) + " got " +
              std::to_string(word(8, i)));
    Check(reporter, word(9, i) == Ctz32(kZvA[i]),
          name + ": vctz[" + std::to_string(i) + "] expected " +
              std::to_string(Ctz32(kZvA[i])) + " got " +
              std::to_string(word(9, i)));
    Check(reporter, word(10, i) == Pop32(kZvA[i]),
          name + ": vcpop[" + std::to_string(i) + "] expected " +
              std::to_string(Pop32(kZvA[i])) + " got " +
              std::to_string(word(10, i)));
  }
  // vwsll: regions 6 and 7 hold the two-register widening destination, whose
  // four 64-bit elements are laid out little-endian as {lo, hi} word pairs.
  for (int e = 0; e < 4; e++) {
    const int region = 6 + e / 2;
    const int pair = e % 2;
    const uint64_t got = static_cast<uint64_t>(word(region, 2 * pair)) |
                         (static_cast<uint64_t>(word(region, 2 * pair + 1)) << 32);
    const uint64_t shifted = static_cast<uint64_t>(kZvA[e]) << (kZvB[e] & 63u);
    Check(reporter, got == shifted,
          name + ": vwsll[" + std::to_string(e) + "] expected 0x" +
              std::to_string(shifted) + " got 0x" + std::to_string(got));
  }
  Check(reporter, run.vec_retire == 24,
        name + ": twenty-four vector macros retired (vset, 2 loads, 10 ops and "
               "11 stores), got " + Dec(run.vec_retire));
  return run;
}

RunResult PhaseZvbbReserved(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                            const Geometry& g, const std::string& name) {
  // Every reserved Zvbb encoding refuses the same precise way now: a word
  // whose field pattern is undecoded decodes as a refused vector macro and
  // traps illegal at the ROB head, and the encodings that *decode* but whose
  // effective width the descriptor and the unit refuse trap the same way: a
  // 2*SEW element wider than ELEN (SEW=64) and a widening destination whose
  // 2*LMUL leaves the register-group range (LMUL=8). Both must trap illegal in
  // the vector engine, never execute.
  const struct {
    const char* tag;
    uint32_t vtypei;
  } kRefused[] = {
      // LMUL=8 first: a mistaken acceptance here completes (it does not hang),
      // so the case fails a named check rather than the stall watchdog -- which
      // is what makes the legality control observable as a check.
      {"lmul8", 0x13},   // e32, m8: 2*LMUL = 16 > 8
      {"sew64", 0x18},   // e64, m1: 2*SEW = 128 > ELEN
  };
  for (const auto& cell : kRefused) {
    Scenario sc;
    Asm asm_(g.reset_vector);
    const uint32_t csr_mstatus = 0x300, csr_mtvec = 0x305, csr_mepc = 0x341,
                   csr_mcause = 0x342;
    asm_.JalX0(0, 0);
    const size_t handler_at = asm_.Here();
    asm_.Csrr(5, csr_mcause);
    asm_.LaAbs(6, kSlotBase);
    asm_.Sd(5, 6, 64);
    asm_.Csrr(5, csr_mepc);
    asm_.Sd(5, 6, 72);
    asm_.Addi(5, 5, 4);
    asm_.Csrrw(0, csr_mepc, 5);
    asm_.Mret();
    const size_t main_at = asm_.Here();
    asm_.LaAbs(5, asm_.AddrOf(handler_at));
    asm_.Csrrw(0, csr_mtvec, 5);
    asm_.Csrr(5, csr_mstatus);
    asm_.Ori(5, 5, 0x200);
    asm_.Csrrw(0, csr_mstatus, 5);
    asm_.Vsetvli(7, 0, cell.vtypei);
    asm_.VwsllVv(2, 0, 1);             // refused by width; must trap illegal
    asm_.Exit();
    const int32_t entry = static_cast<int32_t>(asm_.AddrOf(main_at) - asm_.AddrOf(0));
    const uint32_t u = static_cast<uint32_t>(entry);
    asm_.Patch(0, (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
                      (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | 0x6f);
    for (size_t i = 0; i < asm_.words().size(); i++) {
      sc.image.Put(g.reset_vector + 4ull * i, asm_.words()[i]);
    }
    RunResult run;
    bool stopped = false;
    std::string why;
    try {
      run = Execute(dut, reporter, g, name + "-" + cell.tag, sc);
    } catch (const Failure& f) {
      // The refused encoding must *trap*; a mutant that lets it execute can
      // leave the engine unable to complete, and the watchdog stops the
      // machine. That is a defect of the same direction, so it is reported as
      // this cell's named check rather than as a contract violation.
      stopped = true;
      why = f.what;
    }
    Check(reporter, !stopped,
          name + " (" + cell.tag + "): the refused widening shift does not stop "
                 "the machine" + (stopped ? (": " + why) : std::string()));
    if (stopped) continue;
    Check(reporter, run.traps.size() == 1,
          name + " (" + cell.tag + "): the refused widening shift traps exactly "
                 "once, got " + Dec(static_cast<uint64_t>(run.traps.size())));
    Check(reporter, run.mcause == 2,
          name + " (" + cell.tag + "): the refused widening shift traps illegal, "
                 "mcause=" + Dec(run.mcause));
    Check(reporter, run.vec_trap == 1,
          name + " (" + cell.tag + "): the vector engine counted the refused "
                 "macro, got " + Dec(run.vec_trap));
  }
  return RunResult{};
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_core_tb dut;

  std::string detail;
  bool passed = true;
  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();
    const Geometry geometry = ReadGeometry(&dut);
    if (geometry.reset_vector != MOSAIC_RESET_VECTOR) {
      Fail("geometry", "the reset vector is not the profile's: " +
                           Dec(geometry.reset_vector));
    }
    if (geometry.xlen != 64) Fail("geometry", "the profile is not 64-bit");

    if (options.case_id == "vec.mask_prefix_at_core") {
      RunResult plain = PhaseMaskPrefixPlain(&dut, &reporter, geometry, "prefix-plain");
      RunResult masked = PhaseMaskPrefixMasked(&dut, &reporter, geometry, "prefix-masked");
      RunResult masklog = PhaseMaskLog(&dut, &reporter, geometry, "masklog");
      RunResult vstart = PhaseMaskPrefixVstart(&dut, &reporter, geometry, "vstart");
      detail = "checks=" + Dec(static_cast<uint64_t>(reporter.checks())) +
               " phases=4 seed=" + Dec(options.seed) +
               " plain_cycles=" + Dec(plain.cycles) +
               " masked_cycles=" + Dec(masked.cycles) +
               " masklog_cycles=" + Dec(masklog.cycles) +
               " vstart_cycles=" + Dec(vstart.cycles) +
               " plain_retire=" + Dec(plain.vec_retire) +
               " masked_retire=" + Dec(masked.vec_retire) +
               " masklog_retire=" + Dec(masklog.vec_retire);
    } else if (options.case_id == "rvv.fp_core") {
      RunResult arith = PhaseFpArith(&dut, &reporter, geometry, "fp-arith");
      RunResult flags = PhaseFpFlags(&dut, &reporter, geometry, "fp-flags");
      RunResult vf = PhaseFpVfScalar(&dut, &reporter, geometry, "fp-vf-moves");
      RunResult wide = PhaseFpWideFma(&dut, &reporter, geometry, "fp-wide-fma");
      PhaseFpIllegalVec(&dut, &reporter, geometry, "fp-reserved");
      PhaseFpSlidesCore(&dut, &reporter, geometry, "fp-slide-core");
      RunResult fsoff = PhaseFpFsOffVec(&dut, &reporter, geometry, "fp-fs-off");
      detail = "checks=" + Dec(static_cast<uint64_t>(reporter.checks())) +
               " phases=7 seed=" + Dec(options.seed) +
               " arith_cycles=" + Dec(arith.cycles) +
               " flags_cycles=" + Dec(flags.cycles) +
               " vf_cycles=" + Dec(vf.cycles) +
               " wide_cycles=" + Dec(wide.cycles) +
               " fsoff_cycles=" + Dec(fsoff.cycles) +
               " arith_retire=" + Dec(arith.vec_retire) +
               " arith_flags=" + Dec(arith.Slot(1) & 0x1Full) +
               " flags_fflags=" + Dec(flags.Slot(1) & 0x1Full);
    } else if (options.case_id == "rvv.zvbb_core") {
      RunResult arith = PhaseZvbbArith(&dut, &reporter, geometry, "zvbb-arith");
      PhaseZvbbReserved(&dut, &reporter, geometry, "zvbb-reserved");
      detail = "checks=" + Dec(static_cast<uint64_t>(reporter.checks())) +
               " phases=2 seed=" + Dec(options.seed) +
               " arith_cycles=" + Dec(arith.cycles) +
               " arith_retire=" + Dec(arith.vec_retire);
    } else {
    PhaseVsOff(&dut, &reporter, geometry, "vs-off");
    RunResult vec = PhaseArith(&dut, &reporter, geometry, "arith");
    PhaseNarrowLoad(&dut, &reporter, geometry, "narrow-load");
    PhaseRestart(&dut, &reporter, geometry, "restart");
    RunResult scalar = PhaseScalar(&dut, &reporter, geometry, "scalar");
    // The on/off comparison: the same computation run both ways must produce
    // identical bytes, and the cycle counts are reported honestly -- including
    // when the vector path is slower, which the barrier and the per-macro
    // overhead make it for four elements.
    for (int i = 0; i < 4; i++) {
      const uint64_t off = static_cast<uint64_t>(i) * 4;
      Check(&reporter, vec.Data32(32 + off) == scalar.Data32(128 + off),
            std::string("on/off: C[") + std::to_string(i) +
                "] is identical vector vs scalar");
    }

    // Full/reduced physical shares change concurrency, never architectural
    // elements. Both independent workloads must reproduce the same bytes.
    RunResult lane_full = PhaseLaneFull(&dut, &reporter, geometry, "lane-full");
    ResizeRun lane_reduced = PhaseLaneReduced(&dut, &reporter, geometry, "lane-reduced");
    ResizeRun lane_resize = PhaseLaneBoundary(&dut, &reporter, geometry, "lane-resize");
    for (int i = 0; i < 4; i++) {
      Check(&reporter,
            lane_full.Data16(64 + static_cast<uint64_t>(i) * 2) ==
                lane_reduced.run.Data16(96 + static_cast<uint64_t>(i) * 2),
            std::string("lane equivalence: C[") + std::to_string(i) +
                "] of the full-share run equals the first reduced-share workload");
      Check(&reporter,
            lane_full.Data16(64 + static_cast<uint64_t>(4 + i) * 2) ==
                lane_reduced.run.Data16(112 + static_cast<uint64_t>(i) * 2),
            std::string("lane equivalence: C[") + std::to_string(4 + i) +
                "] of the full-share run equals the second reduced-share workload");
    }

    uint64_t full_sum = 0;
    uint64_t reduced_sum = 0;
    uint64_t inactive_sum = 0;
    for (int l = 0; l < 8; l++) {
      full_sum += lane_full.lane_elem[l];
      reduced_sum += lane_reduced.run.lane_elem[l];
      if (unsigned(l) >= kReducedQuota) inactive_sum += lane_reduced.run.lane_elem[l];
    }

    detail = "checks=" + Dec(static_cast<uint64_t>(reporter.checks())) +
             " phases=8 seed=" + Dec(options.seed) +
             " vec_cycles=" + Dec(vec.cycles) +
             " scalar_cycles=" + Dec(scalar.cycles) +
             " full_quota=" + Dec(lane_full.lane_quota) +
             " full_elems=" + Dec(full_sum) +
             " reduced_quota=" + Dec(lane_reduced.run.lane_quota) +
             " reduced_elems=" + Dec(reduced_sum) +
             " inactive_elems=" + Dec(inactive_sum) +
             " resize_quota=" + Dec(lane_resize.run.lane_quota) +
             " resizes=" + Dec(lane_resize.run.lane_publish_ctr) +
             " acks=" + Dec(lane_resize.run.lane_ack_ctr);
    }
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "every vector-integration claim holds on this machine",
                      "contract violated");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  passed = passed && (reporter.failures() == 0);
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
