// ============================================================================
// tb_core_vec_half.cpp -- CASE=rvv.fp_half_core (work package I-082).
//
// The Zvfhmin half<->single conversions at the *core*, through fetch, decode,
// the descriptor's legality matrix, dispatch, the vector engine, the wired
// `mosaic_vec_fp` unit and the VRF, with the architectural fflags observed from
// fcsr. `rvv.fp_half_conversions` proves the unit in isolation; this case proves
// the core's conversion-group decode names the operations the unit's table
// actually has, which is what the raw-selector defect broke.
//
// What the case separates, and its independent oracle for each:
//
//   * vfwcvt.f.f.v f16 -> f32 at SEW=16 (e16) is bit-exact for every finite
//     value, including subnormals, and canonicalises a NaN to 0x7FC00000,
//     raising NV only for a signalling NaN. The expectation comes from an
//     independent `ldexp`-based half model in this file (not the RTL and not
//     the vector unit's own driver), cross-checked against the host's own
//     `_Float16`/`float` conversions.
//   * vfncvt.f.f.w f32 -> f16 at SEW=16 rounds under the *dynamic* frm: the
//     same program at frm=RNE and frm=RTZ is required to differ on a tie and on
//     the overflow midpoint, and to agree on exact values. Tininess is detected
//     after rounding, so the min-normal boundary value is not UF under RNE.
//   * a masked-off sNaN performs no operation: it raises no flag and leaves the
//     destination undisturbed, while an active sNaN raises NV and widens to the
//     canonical NaN.
//   * the SEW=16 arithmetic that the engine does not implement (vfadd.h, and
//     the widening/narrowing forms other than the two .f.f conversions) is
//     refused as an illegal instruction -- and so is vfncvt.rod.f.f.w (0x15),
//     which the decode binds to the unit's table but whose Zvfhmin legality is
//     SEW=32 only, so the engine refuses it at this width.
//
// The programs are hand-encoded RV64I + V (the corpus audit forbids V in
// tests/programs) and driven through the core's instruction and data ports.
// Negative controls live in tools/run_vec_half_core_controls.py.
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
#include "mem_ref.h"
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic_ref::DataMem;

namespace {

constexpr int      kResetCycles   = 4;
constexpr uint64_t kProgramCycles = 400000;
constexpr uint64_t kStallCycles   = 40000;

// The data block and the observation slots, both inside RAM.
constexpr uint64_t kDataBase  = 0x80020000ull;
constexpr uint64_t kSlotBase  = 0x80021000ull;
constexpr int      kDataSize  = 2048;

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

std::string Dec(uint64_t v) { return std::to_string(v); }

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

  // ------------------------------------------------- the conversion group
  // OPFVV funct6 010010 with funct3 001: the rs1 field names the operation
  // (rv_v's vfcvt/vfwcvt/vfncvt lines), so it is not a register operand.
  // `sel` is the 5-bit selector; the core remaps it to mosaic_vec_fp's dense
  // operation table (0..4 ordinary, 5/6 rtz). `masked` selects the v0.t form
  // (vm = 0). The conversion group carries no rounding-mode field -- the
  // dynamic frm applies, except for the two fixed-rtz selectors.
  void VconvVv(uint32_t vd, uint32_t vs2, uint32_t sel, bool masked) {
    Emit((0x12u << 26) | ((masked ? 0u : 1u) << 25) | (vs2 << 20) |
         ((sel & 0x1Fu) << 15) | (1u << 12) | (vd << 7) | 0x57);
  }
  // vfwcvt.f.f.v vd, vs2 (selector 0x0C) and vfncvt.f.f.w vd, vs2 (0x14).
  void VfwcvtFfVv(uint32_t vd, uint32_t vs2, bool masked) {
    VconvVv(vd, vs2, 0x0Cu, masked);
  }
  void VfncvtFfWv(uint32_t vd, uint32_t vs2, bool masked) {
    VconvVv(vd, vs2, 0x14u, masked);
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
  uint64_t trap_dbg0 = 0;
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
    for (uint32_t c = 0; c < dut_->o_geom_clusters_o; ++c)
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
  uint64_t dbg0_at_trap() const { return dbg0_at_trap_; }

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
      dbg0_at_trap_ = dut_->o_vec_dbg0_o;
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
  uint64_t dbg0_at_trap_ = 0;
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
  out->trap_dbg0 = harness->dbg0_at_trap();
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
void Check(mosaic::Reporter* reporter, bool ok, const std::string& what) {
  reporter->Check(ok, what);
}

// ============================================================================
// The independent Zvfhmin oracle.
//
// Deliberately not a transcription of the RTL's half unpack/round path: the
// widening direction builds the f32 value with `ldexp` and stores it exactly;
// the narrowing direction scales the exactly-representable f32 value by the
// destination quantum in double and rounds the scaled integer. Tininess is
// detected AFTER rounding, as the F extension requires. The model is
// cross-checked against the host's own `_Float16` unit below, so a defect
// copied out of the DUT cannot hide in it.
// ============================================================================
enum : uint32_t { kFlagNx = 1u, kFlagUf = 2u, kFlagOf = 4u, kFlagDz = 8u,
                  kFlagNv = 16u };

constexpr uint32_t kHalfQNan   = 0x7E00u;
constexpr uint32_t kHalfInf    = 0x7C00u;
constexpr uint32_t kHalfMaxFin = 0x7BFFu;

uint32_t F32Bits(float f) { uint32_t u = 0; std::memcpy(&u, &f, 4); return u; }
float F32From(uint32_t u) { float f = 0; std::memcpy(&f, &u, 4); return f; }

bool HalfIsSNaN(uint32_t h) {
  return ((h & 0x7C00u) == 0x7C00u) && ((h & 0x03FFu) != 0) &&
         ((h & 0x0200u) == 0);
}

// vfwcvt.f.f.v: exact widening; a NaN widens to the canonical single NaN and
// only a signalling one raises NV.
uint32_t HalfToF32Ref(uint32_t h, uint32_t* flags) {
  const uint32_t sign = (h >> 15) & 1u;
  const uint32_t exp = (h >> 10) & 0x1Fu;
  const uint32_t frac = h & 0x3FFu;
  *flags = 0;
  if (exp == 0x1Fu) {
    if (frac == 0) return (sign << 31) | 0x7F800000u;
    if (HalfIsSNaN(h)) *flags |= kFlagNv;
    return 0x7FC00000u;
  }
  if (exp == 0 && frac == 0) return sign << 31;
  const double a = (exp == 0) ? std::ldexp(static_cast<double>(frac), -24)
                              : std::ldexp(static_cast<double>(1024u + frac),
                                           static_cast<int>(exp) - 25);
  const float v = static_cast<float>(sign ? -a : a);   // every half is exact
  return F32Bits(v);
}

// vfncvt.f.f.w under rm in {0 RNE, 1 RTZ, 2 RDN, 3 RUP, 4 RMM}.
uint32_t F32ToHalfRef(uint32_t f, int rm, uint32_t* flags) {
  *flags = 0;
  const uint32_t sign = (f >> 31) & 1u;
  const uint32_t exp = (f >> 23) & 0xFFu;
  const uint32_t frac = f & 0x7FFFFFu;
  const uint32_t hsign = sign << 15;
  if (exp == 0xFFu) {
    if (frac == 0) return hsign | kHalfInf;
    if ((frac & 0x400000u) == 0) *flags |= kFlagNv;   // signalling NaN
    return kHalfQNan;
  }
  if (exp == 0 && frac == 0) return hsign;             // signed zero
  const double a = (exp == 0) ? std::ldexp(static_cast<double>(frac), -149)
                              : std::ldexp(static_cast<double>(0x800000u + frac),
                                           static_cast<int>(exp) - 150);
  int E = 0;
  std::frexp(a, &E);
  E -= 1;                                              // a in [2^E, 2^(E+1))
  const double q = (E >= -14) ? std::ldexp(1.0, E - 10) : std::ldexp(1.0, -24);
  const double t = a / q;                              // exact
  const double fl = std::floor(t);
  const double fr = t - fl;
  const bool frac_nonzero = (fr != 0.0);
  bool up;
  switch (rm) {
    case 1: up = false; break;                          // RTZ
    case 2: up = (sign == 1) && frac_nonzero; break;    // RDN
    case 3: up = (sign == 0) && frac_nonzero; break;    // RUP
    case 4: up = (fr >= 0.5); break;                    // RMM: ties away
    default: up = (fr > 0.5) ||
                  (fr == 0.5 && (static_cast<uint64_t>(fl) & 1u));  // RNE
             break;
  }
  const double n = up ? fl + 1.0 : fl;
  const bool inexact = (n != t);
  const double mag = std::ldexp(n, (E >= -14) ? (E - 10) : -24);
  const bool tiny = (mag < std::ldexp(1.0, -14));       // tininess AFTER rounding
  if (mag > 65504.0) {                                  // beyond the max half
    *flags |= kFlagOf | kFlagNx;
    if (rm == 1 || (rm == 3 && sign == 1) || (rm == 2 && sign == 0)) {
      return hsign | kHalfMaxFin;
    }
    return hsign | kHalfInf;
  }
  if (inexact) {
    *flags |= kFlagNx;
    if (tiny) *flags |= kFlagUf;
  }
  uint32_t magbits;
  if (E >= -14) {
    if (n >= 2048.0) magbits = static_cast<uint32_t>(E + 1 + 15) << 10;
    else magbits = (static_cast<uint32_t>(E + 15) << 10) |
                   (static_cast<uint32_t>(n) - 1024u);
  } else {
    magbits = (n >= 1024.0) ? 0x0400u : static_cast<uint32_t>(n);
  }
  return hsign | magbits;
}

#if defined(__FLT16_MAX__)
uint16_t HostF32ToHalfRne(uint32_t f) {
  const _Float16 h = static_cast<_Float16>(F32From(f));
  uint16_t u = 0;
  std::memcpy(&u, &h, 2);
  return u;
}
uint32_t HostHalfToF32(uint16_t h) {
  _Float16 x = 0;
  std::memcpy(&x, &h, 2);
  return F32Bits(static_cast<float>(x));
}
#endif

// The oracle is only usable if it is not just the host again: the whole point
// is that it is an independent statement of the ISA's rule. So it is checked
// against the host where the host is a second implementation of the same rule
// (all finite/infinite values, rounding to nearest-even), and it is left to
// stand alone for the NaN canonicalisation the host does not perform.
void CrossCheckOracle(mosaic::Reporter* rep) {
#if defined(__FLT16_MAX__)
  int wide_bad = 0;
  for (uint32_t h = 0; h < 0x10000u; ++h) {
    if (((h & 0x7C00u) == 0x7C00u) && ((h & 0x3FFu) != 0)) continue;  // NaN
    uint32_t fl = 0;
    const uint32_t ref = HalfToF32Ref(h, &fl);
    if ((ref != HostHalfToF32(static_cast<uint16_t>(h))) || (fl != 0)) wide_bad++;
  }
  Check(rep, wide_bad == 0,
        "oracle: the widening model matches the host on every finite half (got " +
            Dec(static_cast<uint64_t>(wide_bad)) + " differences)");

  int narrow_bad = 0;
  for (uint32_t h = 0; h < 0x10000u; ++h) {
    if (((h & 0x7C00u) == 0x7C00u) && ((h & 0x3FFu) != 0)) continue;  // NaN
    uint32_t fl = 0, hf = 0;
    const uint32_t f = HalfToF32Ref(h, &hf);
    const uint32_t ref = F32ToHalfRef(f, 0, &fl);
    if (ref != HostF32ToHalfRne(f)) narrow_bad++;
  }
  Check(rep, narrow_bad == 0,
        "oracle: the narrowing model matches the host under RNE (got " +
            Dec(static_cast<uint64_t>(narrow_bad)) + " differences)");
#else
  Check(rep, true,
        "oracle: this host has no _Float16, so the independent model stands alone");
#endif
}

// ============================================================================
// The core programs.
// ============================================================================
constexpr uint32_t kCsrFflags  = 0x001;
constexpr uint32_t kCsrFcsr    = 0x003;
constexpr uint32_t kCsrMstatus = 0x300;
constexpr uint32_t kCsrMtvec   = 0x305;
constexpr uint32_t kCsrMepc    = 0x341;
constexpr uint32_t kCsrMcause  = 0x342;
constexpr uint32_t kCsrMtval   = 0x343;
constexpr uint32_t kCsrVstart  = 0x008;

// Slots: 0 mcause, 1 mepc, 2 mtval, 3 vstart, 4 fflags, 5 fcsr, 6 mstatus,
// 7 vl, 8 a "reached" marker.
constexpr uint64_t kSrcOff  = 0;
constexpr uint64_t kMaskOff = 512;
constexpr uint64_t kSeedOff = 640;
constexpr uint64_t kDstOff  = 1024;

// vlmul's encoding is log2(LMUL): m1 -> 0, m2 -> 1.
constexpr uint32_t VlmulCode(uint32_t lmul) {
  return (lmul == 1) ? 0u : (lmul == 2) ? 1u : (lmul == 4) ? 2u : 3u;
}

constexpr uint32_t VtypeE16(uint32_t lmul) {
  return (1u << 3) | VlmulCode(lmul);
}

uint32_t FrmToFcsr(uint32_t frm) { return (frm & 7u) << 5; }

struct Prog {
  Asm a;
  Scenario sc;
  size_t handler_at = 0;
  size_t main_at = 0;
  explicit Prog(const Geometry& g) : a(g.reset_vector) {}

  // word 0 (patched entry jump), the trap handler that records the four trap
  // CSRs and skips the faulting instruction, then the prologue that enables
  // vector and FP state and installs the handler.
  void Begin() {
    a.JalX0(0, 0);
    handler_at = a.Here();
    a.Csrr(5, kCsrMcause);
    a.LaAbs(6, kSlotBase);
    a.Sd(5, 6, 0);
    a.Csrr(5, kCsrMepc);
    a.Sd(5, 6, 8);
    a.Csrr(5, kCsrMtval);
    a.Sd(5, 6, 16);
    a.Csrr(5, kCsrVstart);
    a.Sd(5, 6, 24);
    a.Csrr(5, kCsrMepc);
    a.Addi(5, 5, 4);
    a.Csrrw(0, kCsrMepc, 5);
    a.Csrrw(0, kCsrVstart, 0);
    a.Mret();
    main_at = a.Here();
    a.LaAbs(5, a.AddrOf(handler_at));
    a.Csrrw(0, kCsrMtvec, 5);
    a.Lui(5, 2);
    a.Ori(5, 5, 0x200);            // legal construction of FS/VS enable bits
    a.Csrrs(0, kCsrMstatus, 5);     // preserve MPP and unrelated status fields
  }

  void ReadArch() {
    a.LaAbs(6, kSlotBase);
    a.Sd(7, 6, 56);                 // slot 7 = the vset's vl
    a.Csrr(5, kCsrFflags);
    a.Sd(5, 6, 32);                 // slot 4
    a.Csrr(5, kCsrFcsr);
    a.Sd(5, 6, 40);                 // slot 5
    a.Csrr(5, kCsrMstatus);
    a.Sd(5, 6, 48);                 // slot 6
  }

  void Place(const Geometry& g) {
    std::vector<uint32_t> words = a.words();
    const int64_t delta = static_cast<int64_t>(a.AddrOf(main_at) - a.AddrOf(0));
    const uint32_t u = static_cast<uint32_t>(delta);
    words[0] = (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
               (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | 0x6f;
    for (size_t i = 0; i < words.size(); i++) {
      sc.image.Put(g.reset_vector + 4ull * i, words[i]);
    }
  }
};

// One vfwcvt.f.f.v program at e16,LMUL. `masked` selects the v0.t form with the
// mask byte and destination seed supplied by the caller.
RunResult RunWide(Vmosaic_core_tb* dut, mosaic::Reporter* rep, const Geometry& g,
                  const std::string& name, const std::vector<uint16_t>& src,
                  uint32_t lmul, bool masked, uint8_t mask_byte,
                  const std::vector<uint32_t>& seed) {
  Prog p(g);
  p.Begin();
  p.a.Vsetvli(7, 0, VtypeE16(lmul));
  const uint32_t vd = (lmul == 2) ? 4u : 2u;      // destination group 2*LMUL
  uint32_t vsrc = 0;
  p.a.LaAbs(10, kDataBase + kSrcOff);
  p.a.LaAbs(11, kDataBase + kDstOff);
  if (masked) {
    p.a.LaAbs(12, kDataBase + kMaskOff);
    p.a.Vle8(0, 12);                              // v0 = mask (EEW=8 <= SEW)
    // Seed the 2*LMUL destination group, one 16-bit chunk per LMUL registers.
    p.a.LaAbs(13, kDataBase + kSeedOff);
    p.a.Vle16(vd, 13);
    p.a.Addi(14, 13, static_cast<int32_t>(16 * lmul));
    p.a.Vle16(vd + lmul, 14);
    vsrc = 8;
    p.a.Vle16(vsrc, 10);                          // EMUL = LMUL: one chunk
  } else {
    p.a.Vle16(vsrc, 10);                          // EMUL = LMUL: one chunk
  }
  p.a.VfwcvtFfVv(vd, vsrc, masked);
  // The memory path carries EEW <= SEW only (a wider access would need a
  // multi-register destination group it does not form), so the two 2*LMUL
  // wide result registers are stored as two LMUL-sized 16-bit chunks: the VRF
  // bytes are the f32 elements either way.
  p.a.Vse16(vd, 11);
  p.a.Addi(14, 11, static_cast<int32_t>(16 * lmul));
  p.a.Vse16(vd + lmul, 14);
  p.ReadArch();
  p.a.Exit();
  p.Place(g);
  for (size_t i = 0; i < src.size(); i++) {
    p.sc.Put16(kSrcOff + 2ull * i, src[i]);
  }
  if (masked) {
    p.sc.Put16(kMaskOff, mask_byte);
    for (size_t i = 0; i < seed.size(); i++) {
      p.sc.Put32(kSeedOff + 4ull * i, seed[i]);
    }
  }
  return Execute(dut, rep, g, name, p.sc);
}

// One vfncvt.f.f.w program at e16,LMUL under the given dynamic frm.
RunResult RunNarrow(Vmosaic_core_tb* dut, mosaic::Reporter* rep,
                    const Geometry& g, const std::string& name,
                    const std::vector<uint32_t>& src, uint32_t lmul,
                    uint32_t frm) {
  Prog p(g);
  p.Begin();
  if (frm != 0) {
    p.a.Addi(5, 0, static_cast<int32_t>(FrmToFcsr(frm)));
    p.a.Csrrw(0, kCsrFcsr, 5);
  }
  p.a.Vsetvli(7, 0, VtypeE16(lmul));
  const uint32_t vsrc = 0;                        // source group 2*LMUL: v0..
  // The destination group must not start at v0 at LMUL=2: the descriptor's
  // overlap rule compares it against the (unused) vs3 slot, which the core ties
  // to v0, so a v0-based destination reads as an overlap. v4,v5 is clear of it.
  const uint32_t vd = (lmul == 2) ? 4u : 2u;
  p.a.LaAbs(10, kDataBase + kSrcOff);
  p.a.LaAbs(11, kDataBase + kDstOff);
  // The 2*LMUL source registers are moved as two LMUL-sized 16-bit chunks: the
  // memory path refuses EEW > SEW, and the VRF bytes are the f32 elements.
  p.a.Vle16(vsrc, 10);
  p.a.Addi(14, 10, static_cast<int32_t>(16 * lmul));
  p.a.Vle16(vsrc + lmul, 14);
  p.a.VfncvtFfWv(vd, vsrc, false);
  p.a.Vse16(vd, 11);                              // EMUL = LMUL: one chunk
  p.ReadArch();
  p.a.Exit();
  p.Place(g);
  for (size_t i = 0; i < src.size(); i++) {
    p.sc.Put32(kSrcOff + 4ull * i, src[i]);
  }
  return Execute(dut, rep, g, name, p.sc);
}

// One refusal program: an instruction the engine (or the decode) must refuse at
// SEW=16. The handler skips it, so the marker store proves execution continued.
RunResult RunRefusal(Vmosaic_core_tb* dut, mosaic::Reporter* rep,
                     const Geometry& g, const std::string& name, int kind) {
  Prog p(g);
  p.Begin();
  p.a.Vsetvli(7, 0, VtypeE16(1u));
  const uint64_t bad_pc = p.a.pc();
  if (kind == 0) {
    p.a.VfaddVv(2, 0, 1);             // vfadd.vv .h -- half arithmetic
  } else if (kind == 1) {
    p.a.VconvVv(2, 0, 0x08u, false);  // vfwcvt.xu.f.v at SEW=16
  } else {
    // 0x15 (round to odd) decodes since the full-family integration, but the
    // unit's own Zvfhmin legality exists for SEW = 32 only, so at SEW = 16 it
    // is refused by the engine -- an illegal instruction, never an execution.
    p.a.VconvVv(2, 0, 0x15u, false);  // vfncvt.rod.f.f.w at SEW=16
  }
  p.a.LaAbs(6, kSlotBase);
  p.a.Addi(5, 0, 0xAA);
  p.a.Sd(5, 6, 64);                   // slot 8 marker
  p.a.Exit();
  p.Place(g);
  RunResult r = Execute(dut, rep, g, name, p.sc);
  Check(rep, r.traps.size() == 1,
        name + ": exactly one trap is taken, got " +
            Dec(static_cast<uint64_t>(r.traps.size())) +
            " mepc=" + Dec(r.Slot(1)) + " dbg0=" + Dec(r.trap_dbg0));
  Check(rep, r.Slot(0) == 2,
        name + ": the refusal is an illegal instruction (mcause=2), got " +
            Dec(r.Slot(0)));
  Check(rep, r.Slot(1) == bad_pc,
        name + ": the trap reports the instruction's own PC " + Dec(bad_pc) +
            ", got " + Dec(r.Slot(1)));
  Check(rep, r.Slot(8) == 0xAA,
        name + ": execution continued past the refused instruction, marker=" +
            Dec(r.Slot(8)));
  if (kind == 2) {
    Check(rep, r.vec_trap == 1,
          name + ": the engine refused the round-to-odd narrowing at SEW=16 "
                 "itself (the decode binds it; the unit's Zvfhmin legality "
                 "refuses it), got " + Dec(r.vec_trap));
  }
  return r;
}

// ------------------------------------------------------ the phase bodies
constexpr int kLmulM1 = 1, kLmulM2 = 2;

// Named representative halves for the widening phases.
const std::vector<uint16_t> kWideM1 = {
    0x0000u,  // +0
    0x8000u,  // -0
    0x0001u,  // min subnormal
    0x03FFu,  // max subnormal
    0x0400u,  // min normal
    0x3C00u,  // 1.0
    0x7BFFu,  // max finite
    0x7E00u}; // qNaN (no NV)

const std::vector<uint16_t> kWideM2 = {
    0x0000u, 0x8000u, 0x0001u, 0x0002u, 0x03FFu, 0x0400u, 0x3C00u, 0xBC00u,
    0x7BFFu, 0x7C00u, 0xFC00u, 0x7E00u, 0x7D01u /* sNaN -> NV */, 0x0000u,
    0x3555u, 0x7BFFu};

// -------------------------------------------- the phase programs
RunResult PhaseWideM1(Vmosaic_core_tb* dut, mosaic::Reporter* rep,
                      const Geometry& g, const std::string& name) {
  RunResult r = RunWide(dut, rep, g, name, kWideM1, kLmulM1, false, 0, {});
  Check(rep, r.traps.empty(),
        name + ": no trap is taken (a refused .f.f would trap illegal, got "
               "mcause=" + Dec(r.mcause) + " mepc=" + Dec(r.Slot(1)) +
               " mtval=" + Dec(r.Slot(2)) + " vstart=" + Dec(r.Slot(3)) + ")");
  Check(rep, r.Slot(7) == 8,
        name + ": vsetvli e16,m1 returns VLMAX=8, got " + Dec(r.Slot(7)));
  uint32_t want_flags = 0;
  for (size_t i = 0; i < kWideM1.size(); i++) {
    uint32_t fl = 0;
    const uint32_t want = HalfToF32Ref(kWideM1[i], &fl);
    want_flags |= fl;
    const uint32_t got = r.Data32(kDstOff + 4ull * i);
    Check(rep, got == want,
          name + ": C[" + Dec(i) + "] = f16->f32 of 0x" +
              std::to_string(kWideM1[i]) + ", expected 0x" + std::to_string(want) +
              " got 0x" + std::to_string(got));
  }
  Check(rep, (r.Slot(4) & 0x1Fu) == want_flags,
        name + ": fflags = 0x" + std::to_string(want_flags) + ", got 0x" +
            std::to_string(r.Slot(4) & 0x1Fu));
  Check(rep, r.vec_retire == 5,
        name + ": five vector macros retired (vset, load, cvt, two stores), got " +
            Dec(r.vec_retire));
  Check(rep, r.vec_desc_alloc == 4 && r.vec_desc_release == 4,
        name + ": four descriptors (load, cvt, two stores) allocated and released, got " +
            Dec(r.vec_desc_alloc) + "/" + Dec(r.vec_desc_release));
  Check(rep, r.vec_vrf_bad == 0,
        name + ": the VRF refused no read, got " + Dec(r.vec_vrf_bad));
  Check(rep, r.vec_trap == 0,
        name + ": the engine counted no trap, got " + Dec(r.vec_trap));
  Check(rep, ((r.Slot(6) >> 9) & 3ull) == 3ull,
        name + ": mstatus.VS is Dirty after the vector FP macro, got " +
            Dec((r.Slot(6) >> 9) & 3ull));
  return r;
}

RunResult PhaseWideM2(Vmosaic_core_tb* dut, mosaic::Reporter* rep,
                      const Geometry& g, const std::string& name) {
  RunResult r = RunWide(dut, rep, g, name, kWideM2, kLmulM2, false, 0, {});
  Check(rep, r.traps.empty(), name + ": no trap is taken, got mcause=" + Dec(r.mcause));
  Check(rep, r.Slot(7) == 16,
        name + ": vsetvli e16,m2 returns VLMAX=16, got " + Dec(r.Slot(7)));
  uint32_t want_flags = 0;
  for (size_t i = 0; i < kWideM2.size(); i++) {
    uint32_t fl = 0;
    const uint32_t want = HalfToF32Ref(kWideM2[i], &fl);
    want_flags |= fl;
    const uint32_t got = r.Data32(kDstOff + 4ull * i);
    Check(rep, got == want,
          name + ": C[" + Dec(i) + "] (destination group v4..v7) expected 0x" +
              std::to_string(want) + " got 0x" + std::to_string(got));
  }
  Check(rep, want_flags == kFlagNv && (r.Slot(4) & 0x1Fu) == kFlagNv,
        name + ": the active sNaN raises NV and only NV, got 0x" +
            std::to_string(r.Slot(4) & 0x1Fu));
  Check(rep, r.vec_retire == 5,
        name + ": five vector macros retired (vset, load, cvt, two stores), got " +
            Dec(r.vec_retire));
  return r;
}

// The narrowing values. Index 3 is the tininess boundary: a nonzero value below
// 2^-14 that rounds up to the smallest normal under RNE (NX, no UF) but stays
// subnormal under RTZ (NX and UF). Index 5 is a tie and index 6 the overflow
// midpoint, so RNE and RTZ must differ there too.
std::vector<uint32_t> NarrowValues() {
  std::vector<uint32_t> v;
  v.push_back(0x00000000u);                       // +0
  v.push_back(0x80000000u);                       // -0
  v.push_back(0x00000001u);                       // min subnormal f32
  v.push_back(F32Bits(static_cast<float>(std::ldexp(2047.0, -25))));  // -> 2^-14
  v.push_back(0x38800000u);                       // 2^-14, min normal half
  v.push_back(0x3F803000u);                       // 1 + 3*2^-11: RNE tie
  v.push_back(0x477FF000u);                       // 65520: overflow midpoint
  v.push_back(0x7F800000u);                       // +inf
  return v;
}

void CheckNarrow(Vmosaic_core_tb* dut, mosaic::Reporter* rep, const Geometry& g,
                 const std::string& name, const std::vector<uint32_t>& src,
                 uint32_t lmul, uint32_t frm) {
  RunResult r = RunNarrow(dut, rep, g, name, src, lmul, frm);
  Check(rep, r.traps.empty(),
        name + ": no trap is taken (a refused .f.f would trap illegal, got "
               "mcause=" + Dec(r.mcause) + " mepc=" + Dec(r.Slot(1)) +
               " mtval=" + Dec(r.Slot(2)) + " dbg0=" + Dec(r.trap_dbg0) + ")");
  Check(rep, r.Slot(7) == (lmul == 2 ? 16u : 8u),
        name + ": vsetvli returns VLMAX=" + Dec(lmul == 2 ? 16u : 8u) + ", got " +
            Dec(r.Slot(7)));
  uint32_t want_flags = 0;
  for (size_t i = 0; i < src.size(); i++) {
    uint32_t fl = 0;
    const uint32_t want = F32ToHalfRef(src[i], static_cast<int>(frm), &fl);
    want_flags |= fl;
    const uint32_t got = r.Data16(kDstOff + 2ull * i);
    Check(rep, got == want,
          name + ": C[" + Dec(i) + "] = f32->f16 (rm=" + Dec(frm) + ") of 0x" +
              std::to_string(src[i]) + ", expected 0x" + std::to_string(want) +
              " got 0x" + std::to_string(got));
  }
  Check(rep, (r.Slot(4) & 0x1Fu) == want_flags,
        name + ": fflags (rm=" + Dec(frm) + ") expected 0x" +
            std::to_string(want_flags) + " got 0x" +
            std::to_string(r.Slot(4) & 0x1Fu));
  Check(rep, r.vec_retire == 5,
        name + ": five vector macros retired (vset, two loads, cvt, store), got " +
            Dec(r.vec_retire));
  Check(rep, r.vec_vrf_bad == 0,
        name + ": the VRF refused no read, got " + Dec(r.vec_vrf_bad));
}

void PhaseNarrowM2(Vmosaic_core_tb* dut, mosaic::Reporter* rep,
                   const Geometry& g, const std::string& name) {
  std::vector<uint32_t> src = NarrowValues();
  src.insert(src.end(), {
      0x7FC00000u,  // qNaN: canonical, no NV
      0x7F800001u,  // sNaN: NV
      0xFF800000u,  // -inf
      0x7F7FFFFFu, // max finite single: overflows to inf under RNE
      0xBF800000u,  // -1.0
      0x3C000000u,  // 2^-7, exact in half
      0x33000000u,  // 2^-25: half of the min half subnormal
      0x477FE000u});  // 65504, max finite half
  CheckNarrow(dut, rep, g, name, src, kLmulM2, 0);
}

void PhaseMasked(Vmosaic_core_tb* dut, mosaic::Reporter* rep, const Geometry& g,
                 const std::string& name) {
  // The source's element 1 is a signalling NaN, but its mask bit is clear, so
  // it must perform no operation: no NV, and the seeded destination element 1
  // is left exactly as it was. Elements 0 and 2..7 are 1.0.
  std::vector<uint16_t> src(8, 0x3C00u);
  src[1] = 0x7D01u;                          // sNaN, masked off
  std::vector<uint32_t> seed(8, 0xDEADBEEFu);
  RunResult r = RunWide(dut, rep, g, name, src, kLmulM1, true, 0xFDu, seed);
  Check(rep, r.traps.empty(), name + ": no trap is taken, got mcause=" + Dec(r.mcause));
  Check(rep, (r.Slot(4) & 0x1Fu) == 0,
        name + ": a masked-off sNaN raises no flag, got fflags 0x" +
            std::to_string(r.Slot(4) & 0x1Fu));
  Check(rep, r.Data32(kDstOff + 4) == 0xDEADBEEFu,
        name + ": the masked-off destination half is undisturbed, got 0x" +
            std::to_string(r.Data32(kDstOff + 4)));
  for (size_t i = 0; i < src.size(); i++) {
    if (i == 1) continue;
    Check(rep, r.Data32(kDstOff + 4ull * i) == 0x3F800000u,
          name + ": active element " + Dec(i) + " widened to 1.0f, got 0x" +
              std::to_string(r.Data32(kDstOff + 4ull * i)));
  }
  Check(rep, r.vec_retire == 8,
        name + ": eight vector macros retired (vset, mask load, two seed loads, "
               "source load, cvt, two stores), got " + Dec(r.vec_retire));
}

void PhaseActiveSnan(Vmosaic_core_tb* dut, mosaic::Reporter* rep,
                     const Geometry& g, const std::string& name) {
  std::vector<uint16_t> src(8, 0x3C00u);
  src[0] = 0x7D01u;                          // sNaN, active
  RunResult r = RunWide(dut, rep, g, name, src, kLmulM1, false, 0, {});
  Check(rep, r.traps.empty(), name + ": no trap is taken, got mcause=" + Dec(r.mcause));
  Check(rep, r.Data32(kDstOff) == 0x7FC00000u,
        name + ": an active sNaN widens to the canonical single NaN, got 0x" +
            std::to_string(r.Data32(kDstOff)));
  Check(rep, (r.Slot(4) & 0x1Fu) == kFlagNv,
        name + ": an active sNaN raises NV and only NV, got 0x" +
            std::to_string(r.Slot(4) & 0x1Fu));
  for (size_t i = 1; i < src.size(); i++) {
    Check(rep, r.Data32(kDstOff + 4ull * i) == 0x3F800000u,
          name + ": element " + Dec(i) + " widened to 1.0f, got 0x" +
              std::to_string(r.Data32(kDstOff + 4ull * i)));
  }
}

// 0x15 (vfncvt.rod.f.f.w) binds to the conversion mapping since the
// full-family integration, so the old "the decoder refuses it" stop is gone:
// at this case's SEW = 16 the *unit's* Zvfhmin legality refuses it, which the
// RunRefusal kind-2 cell now observes as exactly one illegal trap from the
// engine (with the vector engine's own trap counter up). The round-to-odd
// form's positive direction is SEW = 32 and lives in CASE=rvv.fp_core's
// fp-wide-fma phase.
void PhaseRefusals(Vmosaic_core_tb* dut, mosaic::Reporter* rep,
                   const Geometry& g) {
  RunRefusal(dut, rep, g, "refuse-vfadd", 0);
  RunRefusal(dut, rep, g, "refuse-wide-xu", 1);
  RunRefusal(dut, rep, g, "refuse-rod-sew16", 2);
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

    CrossCheckOracle(&reporter);

    RunResult wide1 = PhaseWideM1(&dut, &reporter, geometry, "wide-m1");
    RunResult wide2 = PhaseWideM2(&dut, &reporter, geometry, "wide-m2");
    CheckNarrow(&dut, &reporter, geometry, "narrow-rne", NarrowValues(), kLmulM1, 0);
    CheckNarrow(&dut, &reporter, geometry, "narrow-rtz", NarrowValues(), kLmulM1, 1);
    PhaseNarrowM2(&dut, &reporter, geometry, "narrow-m2");
    PhaseMasked(&dut, &reporter, geometry, "masked-snan");
    PhaseActiveSnan(&dut, &reporter, geometry, "active-snan");
    PhaseRefusals(&dut, &reporter, geometry);

    detail = "checks=" + Dec(static_cast<uint64_t>(reporter.checks())) +
             " seed=" + Dec(options.seed) +
             " wide1_cycles=" + Dec(wide1.cycles) +
             " wide2_cycles=" + Dec(wide2.cycles) +
             " wide1_flags=" + Dec(wide1.Slot(4) & 0x1Full) +
             " wide2_flags=" + Dec(wide2.Slot(4) & 0x1Full);
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "every fp_half_core claim holds on this machine",
                      "contract violated");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  passed = passed && (reporter.failures() == 0);
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
