// ============================================================================
// tb_unconv_ablation.cpp -- Equal-resource ablation across Wave 2/3
// unconventional subsystems on real RV64 execution (p0 / p1 / p2 / p3).
//
// Modes evaluated on the exact same elaborated core & memory geometry:
//   B0: Baseline (all unconventional switches off, spec_off_i=1)
//   B1: +LT / Tile-RC / Dataflow Fusion (unconv_lt_en_i=1, spec_off_i=1)
//   B2: +MPP / IMC / Preview Token / Tile-L0 (+unconv_mpp_en_i=1, spec_off_i=0)
//   B3: +Shadow DVR (+unconv_shadow_en_i=1)
//   B4: +VRep / Bottleneck Ctrl (+unconv_vrep_en_i=1, +unconv_bctrl_en_i=1)
//
// Workloads (6 real compiled RV64 programs in MemoryModel; NO QEMU):
//   1. stride_stream             Regular strided memory load accumulation
//   2. indirect_gather           A[B[i]] indirect load chain (allowlist loop)
//   3. dep_scalar_chain          Dependent scalar ALU/MUL chain + stack reuse
//   4. indep_ilp_mix             Multi-chain independent ILP compute + loads
//   5. adverse_random_chase      Unpredictable LFSR pointer chase + branches
//   6. vec_uniform_and_nonuniform RVV uniform+nonuniform (when vlenb>0), else scalar
//
// Optional flag:
//   --ablation-json <path>       Write machine-readable JSON report ONLY if asked.
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <iomanip>
#include <map>
#include <sstream>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <vector>

#include "Vmosaic_unconv_core_tb.h"

#include "bus_reset_gate.h"
#include "elf_loader.h"
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic::AccessStatus;
using mosaic::MemoryModel;
using mosaic::Options;
using mosaic::Reporter;

namespace {

constexpr uint64_t kRamBase = MOSAIC_RAM_BASE;
constexpr uint64_t kTextEntryOff = 0x1200;
constexpr uint64_t kDataBase = kRamBase + 0x20000;
constexpr uint64_t kDmemLatency = 8;
constexpr uint64_t kImemLatency = 1;
constexpr int kResetCycles = 8;
constexpr int kDrainCycles = 128;
constexpr uint64_t kStallCycles = 40000;

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

std::string Dec(uint64_t v) { return std::to_string(v); }
std::string Hex64(uint64_t v) { return mosaic::Hex(v); }

// Helper to extract a 64-bit lane from either QData (retire_width==1) or VlWide
template <typename T>
typename std::enable_if<std::is_integral<T>::value, uint64_t>::type PayloadLane64(
    T val, uint32_t lane) {
  return (lane == 0) ? uint64_t(val) : 0ull;
}

template <typename Wide>
typename std::enable_if<!std::is_integral<Wide>::value, uint64_t>::type PayloadLane64(
    const Wide& wide, uint32_t lane) {
  return uint64_t(wide[lane * 2]) | (uint64_t(wide[lane * 2 + 1]) << 32);
}

// ============================================================================
// Self-contained RV64IM + Zicsr + V assembler
// ============================================================================
class Asm {
 public:
  explicit Asm(uint64_t base) : base_(base) {}

  uint64_t CurPc() const { return base_ + uint64_t(code_.size()) * 4ull; }

  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int(code_.size()) * 4; }

  void PadNopsToOffset(uint64_t target_off) {
    while (uint64_t(code_.size()) * 4ull < target_off) {
      Addi(0, 0, 0);
    }
  }

  void Add(int rd, int rs1, int rs2) { Emit(EncR(0x33, 0, rd, rs1, rs2, 0x00)); }
  void Sub(int rd, int rs1, int rs2) { Emit(EncR(0x33, 0, rd, rs1, rs2, 0x20)); }
  void Xor(int rd, int rs1, int rs2) { Emit(EncR(0x33, 4, rd, rs1, rs2, 0x00)); }
  void Or(int rd, int rs1, int rs2) { Emit(EncR(0x33, 6, rd, rs1, rs2, 0x00)); }
  void And(int rd, int rs1, int rs2) { Emit(EncR(0x33, 7, rd, rs1, rs2, 0x00)); }
  void Mul(int rd, int rs1, int rs2) { Emit(EncR(0x33, 0, rd, rs1, rs2, 0x01)); }

  void Addi(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 0, rd, 0x13)); }
  void Xori(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 4, rd, 0x13)); }
  void Ori(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 6, rd, 0x13)); }
  void Andi(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 7, rd, 0x13)); }
  void Slli(int rd, int rs1, int sh) { Emit(EncI(sh & 0x3f, rs1, 1, rd, 0x13)); }
  void Srli(int rd, int rs1, int sh) { Emit(EncI(sh & 0x3f, rs1, 5, rd, 0x13)); }

  void Ld(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 3, rd, 0x03)); }
  void Lw(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 2, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm) { Emit(EncS(imm, rs2, rs1, 3, 0x23)); }
  void Sw(int rs2, int rs1, int imm) { Emit(EncS(imm, rs2, rs1, 2, 0x23)); }

  void Beq(int rs1, int rs2, int lbl) {
    bfix_.push_back({int(code_.size()), lbl, rs1, rs2, 0});
    Emit(0);
  }
  void Bne(int rs1, int rs2, int lbl) {
    bfix_.push_back({int(code_.size()), lbl, rs1, rs2, 1});
    Emit(0);
  }
  void Blt(int rs1, int rs2, int lbl) {
    bfix_.push_back({int(code_.size()), lbl, rs1, rs2, 4});
    Emit(0);
  }

  void Jal(int rd, int lbl) {
    jfix_.push_back({int(code_.size()), lbl, rd});
    Emit(0);
  }
  void JalSelf() { Emit(EncJ(0, 0)); }

  void Fence() { Emit(0x0ff0000fu); }
  void FenceI() { Emit(0x0000100fu); }

  void Csrrs(int rd, uint32_t csr, int rs1) {
    Emit(((csr & 0xfffu) << 20) | (uint32_t(rs1) << 15) | (2u << 12) |
         (uint32_t(rd) << 7) | 0x73u);
  }
  void Csrrw(int rd, uint32_t csr, int rs1) {
    Emit(((csr & 0xfffu) << 20) | (uint32_t(rs1) << 15) | (1u << 12) |
         (uint32_t(rd) << 7) | 0x73u);
  }

  // RVV encodings
  void Vsetvli(int rd, int rs1, uint32_t vtypei) {
    Emit(((vtypei & 0x7ffu) << 20) | (uint32_t(rs1) << 15) | (7u << 12) |
         (uint32_t(rd) << 7) | 0x57u);
  }
  void Vle16(int vd, int rs1) {
    Emit((1u << 25) | (uint32_t(rs1) << 15) | (5u << 12) | (uint32_t(vd) << 7) | 0x07u);
  }
  void Vse16(int vs3, int rs1) {
    Emit((1u << 25) | (uint32_t(rs1) << 15) | (5u << 12) | (uint32_t(vs3) << 7) | 0x27u);
  }
  void VaddVv(int vd, int vs2, int vs1) {
    Emit((0u << 26) | (1u << 25) | (uint32_t(vs2) << 20) | (uint32_t(vs1) << 15) |
         (0u << 12) | (uint32_t(vd) << 7) | 0x57u);
  }
  void VsubVv(int vd, int vs2, int vs1) {
    Emit((2u << 26) | (1u << 25) | (uint32_t(vs2) << 20) | (uint32_t(vs1) << 15) |
         (0u << 12) | (uint32_t(vd) << 7) | 0x57u);
  }
  void VxorVv(int vd, int vs2, int vs1) {
    Emit((11u << 26) | (1u << 25) | (uint32_t(vs2) << 20) | (uint32_t(vs1) << 15) |
         (0u << 12) | (uint32_t(vd) << 7) | 0x57u);
  }
  void VaddVx(int vd, int vs2, int rs1) {
    Emit((0u << 26) | (1u << 25) | (uint32_t(vs2) << 20) | (uint32_t(rs1) << 15) |
         (4u << 12) | (uint32_t(vd) << 7) | 0x57u);
  }

  void LaAbs(int rd, uint64_t target) {
    const int64_t delta = int64_t(target) - int64_t(CurPc());
    const uint32_t lo_u = uint32_t(delta) & 0xfffu;
    const uint32_t hi = uint32_t((delta + 0x800) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Emit(EncU(int(hi), rd, 0x17));         // auipc
    Emit(EncI(lo, rd, 0, rd, 0x13));       // addi
  }

  std::vector<uint8_t> Bytes() const {
    std::vector<uint32_t> fixed = code_;
    for (const auto& f : bfix_) {
      const int off = labels_.at(f.label) - f.word * 4;
      fixed[size_t(f.word)] = EncB(off, f.rs2, f.rs1, f.f3);
    }
    for (const auto& f : jfix_) {
      const int off = labels_.at(f.label) - f.word * 4;
      fixed[size_t(f.word)] = EncJ(off, f.rd);
    }
    std::vector<uint8_t> out;
    out.reserve(fixed.size() * 4);
    for (uint32_t w : fixed) {
      for (int b = 0; b < 4; b++) out.push_back(uint8_t((w >> (8 * b)) & 0xffu));
    }
    return out;
  }

 private:
  struct BFix { int word, label, rs1, rs2, f3; };
  struct JFix { int word, label, rd; };

  static uint32_t EncR(int op, int f3, int rd, int rs1, int rs2, int f7) {
    return (uint32_t(f7) << 25) | (uint32_t(rs2) << 20) | (uint32_t(rs1) << 15) |
           (uint32_t(f3) << 12) | (uint32_t(rd) << 7) | uint32_t(op);
  }
  static uint32_t EncI(int imm, int rs1, int f3, int rd, int op) {
    return (uint32_t(imm & 0xfff) << 20) | (uint32_t(rs1) << 15) |
           (uint32_t(f3) << 12) | (uint32_t(rd) << 7) | uint32_t(op);
  }
  static uint32_t EncS(int imm, int rs2, int rs1, int f3, int op) {
    return (uint32_t((imm >> 5) & 0x7f) << 25) | (uint32_t(rs2) << 20) |
           (uint32_t(rs1) << 15) | (uint32_t(f3) << 12) |
           (uint32_t(imm & 0x1f) << 7) | uint32_t(op);
  }
  static uint32_t EncU(int imm, int rd, int op) {
    return (uint32_t(imm & 0xfffff) << 12) | (uint32_t(rd) << 7) | uint32_t(op);
  }
  static uint32_t EncB(int imm, int rs2, int rs1, int f3) {
    return (uint32_t((imm >> 12) & 1) << 31) | (uint32_t((imm >> 5) & 0x3f) << 25) |
           (uint32_t(rs2) << 20) | (uint32_t(rs1) << 15) | (uint32_t(f3) << 12) |
           (uint32_t((imm >> 1) & 0xf) << 8) | (uint32_t((imm >> 11) & 1) << 7) | 0x63u;
  }
  static uint32_t EncJ(int imm, int rd) {
    return (uint32_t((imm >> 20) & 1) << 31) | (uint32_t((imm >> 1) & 0x3ff) << 21) |
           (uint32_t((imm >> 11) & 1) << 20) | (uint32_t((imm >> 12) & 0xff) << 12) |
           (uint32_t(rd) << 7) | 0x6fu;
  }

  void Emit(uint32_t w) { code_.push_back(w); }

  uint64_t base_;
  std::map<int, int> labels_;
  std::vector<BFix> bfix_;
  std::vector<JFix> jfix_;
  std::vector<uint32_t> code_;
  int next_label_ = 0;
};

// ============================================================================
// Memory Port Model with fixed latency & id/epoch tracking
// ============================================================================
struct Rsp {
  uint64_t rdata = 0;
  bool fault = false;
  uint32_t id = 0;
  uint32_t epoch = 0;
  uint32_t len = 4;
};

class Bus {
 public:
  struct Req {
    bool we = false;
    uint64_t addr = 0;
    unsigned size = 0;
    uint64_t wdata = 0;
    uint8_t wstrb = 0;
    bool inst = false;
    uint32_t id = 0;
    uint32_t epoch = 0;
  };

  Bus(MemoryModel* mem, int latency) : mem_(mem), latency_(latency < 0 ? 0 : latency) {}

  void Reset() {
    inflight_.clear();
    ready_.clear();
    accepted_ = 0;
  }
  bool HasRsp() const { return !ready_.empty(); }
  const Rsp& Current() const { return ready_.front(); }
  uint64_t accepted() const { return accepted_; }

  void Accept(const Req& r) {
    ++accepted_;
    inflight_.push_back({Perform(r), latency_});
  }
  void Pop() { ready_.pop_front(); }
  void Advance() {
    for (size_t idx = 0; idx < inflight_.size();) {
      if (--inflight_[idx].left <= 0) {
        ready_.push_back(inflight_[idx].rsp);
        inflight_.erase(inflight_.begin() + long(idx));
      } else {
        ++idx;
      }
    }
  }

 private:
  struct Entry { Rsp rsp; int left = 0; };

  uint64_t ReadWindow(uint64_t base, bool* ok) {
    uint64_t v = 0;
    for (unsigned idx = 0; idx < 8; idx++) {
      uint64_t byte = 0;
      if (mem_->Read(base + idx, 1, &byte) != AccessStatus::kOk) {
        *ok = false;
        return 0;
      }
      v |= (byte & 0xffull) << (8 * idx);
    }
    return v;
  }

  Rsp Perform(const Req& r) {
    Rsp resp;
    resp.id = r.id;
    resp.epoch = r.epoch;
    if (r.inst) {
      const unsigned nbytes = 1u << r.size;
      uint64_t v = 0;
      for (unsigned idx = 0; idx < nbytes; idx++) {
        uint64_t byte = 0;
        if (mem_->Read(r.addr + idx, 1, &byte) != AccessStatus::kOk) {
          resp.fault = true;
          return resp;
        }
        v |= (byte & 0xffull) << (8 * idx);
      }
      resp.rdata = v;
      resp.len = ((v & 3u) == 3u) ? 4u : 2u;
      return resp;
    }
    const uint64_t base = r.addr & ~7ull;
    bool ok = true;
    if (r.we) {
      uint64_t window = ReadWindow(base, &ok);
      if (!ok) {
        resp.fault = true;
        return resp;
      }
      for (unsigned idx = 0; idx < 8; idx++) {
        if (((r.wstrb >> idx) & 1u) != 0u) {
          window = (window & ~(0xffull << (8 * idx))) |
                   (((r.wdata >> (8 * idx)) & 0xffull) << (8 * idx));
        }
      }
      const AccessStatus st = mem_->Write(base, 8, window);
      resp.fault = (st != AccessStatus::kOk && st != AccessStatus::kDeviceError);
    } else {
      resp.rdata = ReadWindow(base, &ok);
      if (!ok) resp.fault = true;
    }
    return resp;
  }

  MemoryModel* mem_;
  int latency_;
  std::deque<Entry> inflight_;
  std::deque<Rsp> ready_;
  uint64_t accepted_ = 0;
};

// ============================================================================
// Configurations B0..B4 (Equal Resources)
// ============================================================================
struct ModeCfg {
  const char* name;
  bool lt_en;
  bool mpp_en;
  bool shadow_en;
  bool vrep_en;
  bool bctrl_en;
  bool spec_off;
};

const ModeCfg kModes[5] = {
    {"B0_baseline", false, false, false, false, false, true},
    {"B1_lt_rc_fus", true, false, false, false, false, true},
    {"B2_mpp_imc_l0", true, true, false, false, false, false},
    {"B3_shadow_dvr", true, true, true, false, false, false},
    {"B4_vrep_bctrl", true, true, true, true, true, false},
};

struct Resources {
  uint32_t rob_entries = 0, iq_entries = 0, prf_entries = 0, prf_banks = 0;
  uint32_t clusters = 0, retire_width = 0;
  uint64_t vec_vlenb = 0;
  bool operator==(const Resources& o) const {
    return rob_entries == o.rob_entries && iq_entries == o.iq_entries &&
           prf_entries == o.prf_entries && prf_banks == o.prf_banks &&
           clusters == o.clusters && retire_width == o.retire_width &&
           vec_vlenb == o.vec_vlenb;
  }
};

Resources ReadResources(Vmosaic_unconv_core_tb* dut) {
  Resources r;
  r.rob_entries = dut->o_geom_rob_entries_o;
  r.iq_entries = dut->o_geom_iq_entries_o;
  r.prf_entries = dut->o_geom_prf_entries_o;
  r.prf_banks = dut->o_geom_prf_banks_o;
  r.clusters = dut->o_geom_clusters_o;
  r.retire_width = dut->o_geom_retire_width_o;
  r.vec_vlenb = dut->o_vec_vlenb_o;
  return r;
}

// ============================================================================
// Workloads
// ============================================================================
struct Workload {
  const char* name = "";
  std::vector<uint8_t> image;
  uint64_t park_pc = 0;
  uint64_t result_addr = 0;
  uint32_t result_len = 0;
  bool uses_vec = false;
};

void Put64(std::vector<uint8_t>* img, uint64_t addr, uint64_t val) {
  const uint64_t off = addr - kRamBase;
  if (off + 8 > img->size()) img->resize(size_t(off) + 8, 0);
  for (int b = 0; b < 8; b++) (*img)[size_t(off) + size_t(b)] = uint8_t((val >> (8 * b)) & 0xffu);
}

void Put16(std::vector<uint8_t>* img, uint64_t addr, uint16_t val) {
  const uint64_t off = addr - kRamBase;
  if (off + 2 > img->size()) img->resize(size_t(off) + 2, 0);
  (*img)[size_t(off)] = uint8_t(val & 0xffu);
  (*img)[size_t(off) + 1] = uint8_t((val >> 8) & 0xffu);
}

Asm BeginProg() {
  Asm a(kRamBase);
  const int entry = a.NewLabel();
  a.Jal(0, entry);
  a.PadNopsToOffset(kTextEntryOff);
  a.Bind(entry);
  return a;
}

void FinishProg(Asm* a, int reg_sig, int reg_tmp, Workload* w) {
  a->LaAbs(reg_tmp, MOSAIC_SIGNATURE_ADDR);
  a->Sd(reg_sig, reg_tmp, 0);
  a->LaAbs(reg_tmp, MOSAIC_TOHOST);
  a->Addi(reg_sig, 0, 1);
  a->Sd(reg_sig, reg_tmp, 0);
  a->Fence();
  a->FenceI();
  const int park = a->NewLabel();
  a->Bind(park);
  w->park_pc = a->CurPc();
  a->JalSelf();
}

// W1: stride_stream -- regular strided stream across cache lines
Workload BuildStrideStream() {
  Workload w;
  w.name = "stride_stream";
  Asm a = BeginProg();
  const int p = 10, endp = 11, acc0 = 12, acc1 = 13, t0 = 5, t1 = 6;
  const int n = 48;
  a.LaAbs(p, kDataBase);
  a.LaAbs(endp, kDataBase + uint64_t(n) * 16ull);
  a.Addi(acc0, 0, 0);
  a.Addi(acc1, 0, 0);
  const int loop = a.NewLabel();
  a.Bind(loop);
  a.Ld(t0, p, 0);
  a.Add(acc0, acc0, t0);
  a.Ld(t1, p, 8);
  a.Add(acc1, acc1, t1);
  a.Addi(p, p, 16);
  a.Blt(p, endp, loop);
  a.Add(acc0, acc0, acc1);
  a.LaAbs(t0, kDataBase + 0x2000);
  a.Sd(acc0, t0, 0);
  FinishProg(&a, acc0, t1, &w);
  w.result_addr = kDataBase + 0x2000;
  w.result_len = 8;
  w.image = a.Bytes();
  w.image.resize(size_t(kDataBase - kRamBase) + 0x2040, 0);
  for (int idx = 0; idx < n; idx++) {
    Put64(&w.image, kDataBase + uint64_t(idx) * 16ull, uint64_t(idx * 7 + 3));
    Put64(&w.image, kDataBase + uint64_t(idx) * 16ull + 8ull, uint64_t(idx * 11 + 5));
  }
  return w;
}

// W2: indirect_gather -- A[B[i]] allowlisted loop (loads, shifts, adds, backward branch)
Workload BuildIndirectGather() {
  Workload w;
  w.name = "indirect_gather";
  Asm a = BeginProg();
  const int bptr = 10, abase = 11, cnt = 12, acc = 13, idxr = 5, off = 6, eptr = 7, val = 28;
  const int outer = 14, obound = 15;
  const int n = 40;
  a.Addi(outer, 0, 0);
  a.Addi(obound, 0, 2);
  a.Addi(acc, 0, 0);
  const int oloop = a.NewLabel();
  a.Bind(oloop);
  a.LaAbs(bptr, kDataBase);
  a.LaAbs(abase, kDataBase + 0x1000);
  a.Addi(cnt, 0, n);
  const int iloop = a.NewLabel();
  a.Bind(iloop);
  a.Ld(idxr, bptr, 0);
  a.Slli(off, idxr, 6);
  a.Add(eptr, abase, off);
  a.Ld(val, eptr, 0);
  a.Add(acc, acc, val);
  a.Addi(bptr, bptr, 8);
  a.Addi(cnt, cnt, -1);
  a.Bne(cnt, 0, iloop);
  a.Addi(outer, outer, 1);
  a.Blt(outer, obound, oloop);
  a.LaAbs(eptr, kDataBase + 0x4000);
  a.Sd(acc, eptr, 0);
  FinishProg(&a, acc, val, &w);
  w.result_addr = kDataBase + 0x4000;
  w.result_len = 8;
  w.image = a.Bytes();
  w.image.resize(size_t(kDataBase - kRamBase) + 0x4040, 0);
  for (int i = 0; i < n; i++) {
    const int perm = (i * 17 + 5) % 64;
    Put64(&w.image, kDataBase + uint64_t(i) * 8ull, uint64_t(perm));
  }
  for (int j = 0; j < 64; j++) {
    Put64(&w.image, kDataBase + 0x1000 + uint64_t(j) * 64ull, uint64_t(j * 13 + 19));
  }
  return w;
}

// W3: dep_scalar_chain -- dependent ALU/MUL chain with stack operand reuse
Workload BuildDepScalarChain() {
  Workload w;
  w.name = "dep_scalar_chain";
  Asm a = BeginProg();
  const int sp = 2, acc = 10, c3 = 11, c7 = 12, cnt = 13, t0 = 5, t1 = 6;
  a.LaAbs(sp, kDataBase);
  a.Addi(acc, 0, 5);
  a.Addi(c3, 0, 3);
  a.Addi(c7, 0, 7);
  a.Sd(c3, sp, 0);
  a.Sd(c7, sp, 8);
  a.Fence();
  a.Addi(cnt, 0, 48);
  const int loop = a.NewLabel();
  a.Bind(loop);
  a.Ld(t0, sp, 0);
  a.Ld(t1, sp, 8);
  a.Add(acc, acc, t0);
  a.Xor(acc, acc, t1);
  a.Mul(acc, acc, c3);
  a.Sub(acc, acc, c7);
  a.Addi(acc, acc, 11);
  a.Addi(cnt, cnt, -1);
  a.Bne(cnt, 0, loop);
  a.Sd(acc, sp, 16);
  FinishProg(&a, acc, t0, &w);
  w.result_addr = kDataBase + 16;
  w.result_len = 8;
  w.image = a.Bytes();
  w.image.resize(size_t(kDataBase - kRamBase) + 64, 0);
  return w;
}

// W4: indep_ilp_mix -- multiple independent chains + independent loads
Workload BuildIndepIlpMix() {
  Workload w;
  w.name = "indep_ilp_mix";
  Asm a = BeginProg();
  const int p = 9, cnt = 8, a0 = 10, a1 = 11, a2 = 12, a3 = 13, a4 = 14, a5 = 15, t0 = 5, t1 = 6;
  a.LaAbs(p, kDataBase);
  a.Addi(a0, 0, 1);
  a.Addi(a1, 0, 2);
  a.Addi(a2, 0, 3);
  a.Addi(a3, 0, 4);
  a.Addi(a4, 0, 5);
  a.Addi(a5, 0, 6);
  a.Addi(cnt, 0, 32);
  const int loop = a.NewLabel();
  a.Bind(loop);
  a.Ld(t0, p, 0);
  a.Ld(t1, p, 8);
  a.Addi(a0, a0, 3);
  a.Addi(a1, a1, 5);
  a.Addi(a2, a2, 7);
  a.Addi(a3, a3, 9);
  a.Add(a4, a4, t0);
  a.Xor(a5, a5, t1);
  a.Addi(p, p, 16);
  a.Addi(cnt, cnt, -1);
  a.Bne(cnt, 0, loop);
  a.Add(a0, a0, a1);
  a.Add(a2, a2, a3);
  a.Add(a4, a4, a5);
  a.Add(a0, a0, a2);
  a.Add(a0, a0, a4);
  a.LaAbs(t0, kDataBase + 0x1000);
  a.Sd(a0, t0, 0);
  FinishProg(&a, a0, t1, &w);
  w.result_addr = kDataBase + 0x1000;
  w.result_len = 8;
  w.image = a.Bytes();
  w.image.resize(size_t(kDataBase - kRamBase) + 0x1040, 0);
  for (int i = 0; i < 64; i++) {
    Put64(&w.image, kDataBase + uint64_t(i) * 8ull, uint64_t(i * 13 + 7));
  }
  return w;
}

// W5: adverse_random_chase -- scrambled pointer chase with data-dependent branches
Workload BuildAdverseRandomChase() {
  Workload w;
  w.name = "adverse_random_chase";
  Asm a = BeginProg();
  const int base = 10, idx = 11, cnt = 12, acc = 13, off = 5, ptr = 6, bit0 = 7, salt = 28;
  const int nodes = 64;
  a.LaAbs(base, kDataBase);
  a.Addi(idx, 0, 1);
  a.Addi(acc, 0, 0);
  a.Addi(salt, 0, 0x1d);
  a.Addi(cnt, 0, 36);
  const int loop = a.NewLabel();
  const int odd_br = a.NewLabel();
  const int join = a.NewLabel();
  a.Bind(loop);
  a.Slli(off, idx, 6);  // scattered 64B cache lines
  a.Add(ptr, base, off);
  a.Ld(idx, ptr, 0);
  a.Ld(bit0, ptr, 8);
  a.Andi(off, bit0, 1);
  a.Bne(off, 0, odd_br);
  a.Add(acc, acc, bit0);
  a.Jal(0, join);
  a.Bind(odd_br);
  a.Xor(acc, acc, bit0);
  a.Add(acc, acc, salt);
  a.Bind(join);
  a.Addi(cnt, cnt, -1);
  a.Bne(cnt, 0, loop);
  a.LaAbs(ptr, kDataBase + 0x2000);
  a.Sd(acc, ptr, 0);
  FinishProg(&a, acc, off, &w);
  w.result_addr = kDataBase + 0x2000;
  w.result_len = 8;
  w.image = a.Bytes();
  w.image.resize(size_t(kDataBase - kRamBase) + 0x2040, 0);
  uint32_t lfsr = 0x5A3u;
  for (int i = 0; i < nodes; i++) {
    lfsr = (lfsr >> 1) ^ ((lfsr & 1u) ? 0xB4u : 0u);
    const uint64_t nxt = uint64_t((i * 29 + int(lfsr)) % nodes);
    const uint64_t payload = (uint64_t(lfsr) << 4) | uint64_t((i ^ int(lfsr)) & 7);
    Put64(&w.image, kDataBase + uint64_t(i) * 64ull, nxt);
    Put64(&w.image, kDataBase + uint64_t(i) * 64ull + 8ull, payload);
  }
  return w;
}

// W6: vec_uniform_and_nonuniform -- RVV when vlenb>0, scalar fallback on vlenb==0
Workload BuildVecUniformAndNonuniform(bool has_rvv) {
  Workload w;
  w.name = "vec_uniform_and_nonuniform";
  w.uses_vec = has_rvv;
  Asm a = BeginProg();
  const int a0 = 10, a1 = 11, a2 = 12, a3 = 13, a4 = 14, t0 = 5, t1 = 6;
  if (has_rvv) {
    a.LaAbs(a0, kDataBase + 0);    // uniform A
    a.LaAbs(a1, kDataBase + 16);   // uniform B
    a.LaAbs(a2, kDataBase + 32);   // out uniform
    a.LaAbs(a3, kDataBase + 48);   // non-uniform C
    a.LaAbs(a4, kDataBase + 64);   // out non-uniform
    a.Csrrs(t0, 0x300, 0);         // read mstatus
    a.Ori(t0, t0, 0x200);          // mstatus.VS = Initial
    a.Csrrw(0, 0x300, t0);
    a.Vsetvli(t1, 0, 0x08);        // e16, m1 -> vl = 8
    // Phase 1: uniform vectors (vadd.vv + vxor.vv + vadd.vx)
    a.Addi(t0, 0, 7);
    a.Vle16(0, a0);
    a.Vle16(1, a1);
    a.VaddVv(2, 0, 1);
    a.VxorVv(3, 2, 0);
    a.VaddVx(4, 3, t0);
    a.Vse16(4, a2);
    // Phase 2: non-uniform vectors (vadd.vv + vsub.vv)
    a.Vle16(5, a3);
    a.VaddVv(6, 5, 4);
    a.VsubVv(7, 6, 1);
    a.Vse16(7, a4);
    FinishProg(&a, t1, t0, &w);
    w.result_addr = kDataBase + 32;
    w.result_len = 48;
    w.image = a.Bytes();
    w.image.resize(size_t(kDataBase - kRamBase) + 128, 0);
    for (int i = 0; i < 8; i++) {
      Put16(&w.image, kDataBase + 0 + uint64_t(i) * 2, 0x0015u);
      Put16(&w.image, kDataBase + 16 + uint64_t(i) * 2, 0x0023u);
      Put16(&w.image, kDataBase + 48 + uint64_t(i) * 2, uint16_t(i * 19 + 3));
    }
  } else {
    // Scalar fallback for profiles built without RVV (e.g., p0/p1)
    a.LaAbs(a0, kDataBase);
    a.LaAbs(a1, kDataBase + 64);
    a.LaAbs(a2, kDataBase + 128);
    a.Addi(t0, 0, 8);
    a.Addi(a3, 0, 0);
    const int lp = a.NewLabel();
    a.Bind(lp);
    a.Ld(t1, a0, 0);
    a.Ld(a4, a1, 0);
    a.Add(t1, t1, a4);
    a.Add(a3, a3, t1);
    a.Sd(t1, a2, 0);
    a.Addi(a0, a0, 8);
    a.Addi(a1, a1, 8);
    a.Addi(a2, a2, 8);
    a.Addi(t0, t0, -1);
    a.Bne(t0, 0, lp);
    FinishProg(&a, a3, t0, &w);
    w.result_addr = kDataBase + 128;
    w.result_len = 64;
    w.image = a.Bytes();
    w.image.resize(size_t(kDataBase - kRamBase) + 256, 0);
    for (int i = 0; i < 8; i++) {
      Put64(&w.image, kDataBase + uint64_t(i) * 8, 0x15ull);
      Put64(&w.image, kDataBase + 64 + uint64_t(i) * 8, uint64_t(i * 9 + 3));
    }
  }
  return w;
}

// ============================================================================
// Execution & comparison records
// ============================================================================
struct RetireRec {
  uint64_t pc = 0, insn = 0, len = 0, reg_we = 0, rd = 0, value = 0;
  uint64_t store = 0, store_addr = 0, store_data = 0, store_size = 0;
  uint64_t csr_we = 0, csr_addr = 0, csr_value = 0;
  uint64_t trap = 0, trap_cause = 0, trap_tval = 0;

  bool operator==(const RetireRec& o) const {
    return pc == o.pc && insn == o.insn && len == o.len && reg_we == o.reg_we &&
           rd == o.rd && value == o.value && store == o.store &&
           store_addr == o.store_addr && store_data == o.store_data &&
           store_size == o.store_size && csr_we == o.csr_we &&
           csr_addr == o.csr_addr && csr_value == o.csr_value &&
           trap == o.trap && trap_cause == o.trap_cause && trap_tval == o.trap_tval;
  }
};

struct UnconvStats {
  uint32_t lt_l = 0, lt_t = 0, rc_hit = 0, rc_miss = 0, fusion_pkt = 0;
  uint32_t mpp_issued = 0, mpp_drop = 0, tok_hit = 0, tok_fb = 0;
  uint32_t l0_hit = 0, l0_inv = 0, shadow_pf = 0, vrep_comp = 0, bctrl_mode = 0;
  uint32_t bctrl_nonzero_samples = 0;
};

struct RunRec {
  bool finished = false;
  bool passed = false;
  uint64_t cycles = 0;
  uint64_t pre_park_retires = 0;
  uint64_t imem_beats = 0;
  uint64_t dmem_beats = 0;
  Resources res;
  std::vector<RetireRec> retires;
  uint64_t arch_regs[32] = {};
  uint64_t sig[4] = {};
  std::vector<uint8_t> result;
  uint64_t lq_mismatch = 0, squash_nc = 0, squash_under = 0, journal_ovf = 0;
  UnconvStats uc;
};

class Runner {
 public:
  explicit Runner(Vmosaic_unconv_core_tb* dut) : dut_(dut) {}

  RunRec Run(const Workload& w, const ModeCfg& mode, uint64_t max_cycles, bool fe_opt = false) {
    RunRec rec;
    MemoryModel mem;
    mosaic::Image img;
    mosaic::Segment seg;
    seg.vaddr = kRamBase;
    seg.memsz = w.image.size();
    seg.filesz = w.image.size();
    seg.flags = 7;
    seg.data = w.image;
    img.segments.push_back(seg);
    img.entry = kRamBase;
    std::string detail;
    if (!mem.LoadImage(img, &detail)) Fail("LoadImage", detail);

    Bus imem(&mem, kImemLatency);
    Bus dmem(&mem, kDmemLatency);
    imem.Reset();
    dmem.Reset();

    cycles_ = 0;
    retires_.clear();
    last_commit_ = 0;
    last_progress_ = 0;
    bctrl_nonzero_samples_ = 0;
    lq_mismatch_ = squash_nc_ = squash_under_ = journal_ovf_ = 0;

    dut_->clk = 0;
    dut_->rst = 1;
    ApplyStaticInputs(mode, fe_opt);
    dut_->eval();
    for (int i = 0; i < kResetCycles; i++) Cycle(&imem, &dmem, mode, fe_opt, true);

    bool finished = false;
    for (uint64_t cyc = 0; cyc < max_cycles; cyc++) {
      Cycle(&imem, &dmem, mode, fe_opt, false);
      if (mem.finished()) {
        finished = true;
        break;
      }
      if (cycles_ - last_progress_ > kStallCycles) break;
    }
    for (int d = 0; d < kDrainCycles; d++) Cycle(&imem, &dmem, mode, fe_opt, false);

    if (!finished) {
      Fail(std::string(mode.name) + "/" + w.name,
           "program failed to reach tohost within bound");
    }

    rec.finished = true;
    rec.passed = mem.passed();
    rec.cycles = cycles_;
    rec.imem_beats = imem.accepted();
    rec.dmem_beats = dmem.accepted();
    rec.res = ReadResources(dut_);
    rec.lq_mismatch = lq_mismatch_;
    rec.squash_nc = squash_nc_;
    rec.squash_under = squash_under_;
    rec.journal_ovf = journal_ovf_;

    for (const auto& r : retires_) {
      if (r.pc == w.park_pc) break;
      rec.retires.push_back(r);
      if (r.reg_we && r.rd > 0 && r.rd < 32) {
        rec.arch_regs[r.rd] = r.value;
      }
    }
    rec.pre_park_retires = rec.retires.size();

    std::vector<uint64_t> words;
    if (!mem.ReadSignature(&words) || words.size() != 4) {
      Fail(std::string(mode.name) + "/" + w.name, "failed reading 4-word signature");
    }
    for (int i = 0; i < 4; i++) rec.sig[i] = words[size_t(i)];

    for (uint32_t i = 0; i < w.result_len; i++) {
      uint64_t b = 0;
      if (mem.Read(w.result_addr + i, 1, &b) != AccessStatus::kOk) {
        Fail(std::string(mode.name) + "/" + w.name, "failed reading result byte");
      }
      rec.result.push_back(uint8_t(b & 0xffu));
    }

    rec.uc.lt_l = dut_->o_unconv_lt_l_cnt_o;
    rec.uc.lt_t = dut_->o_unconv_lt_t_cnt_o;
    rec.uc.rc_hit = dut_->o_unconv_rc_hit_cnt_o;
    rec.uc.rc_miss = dut_->o_unconv_rc_miss_cnt_o;
    rec.uc.fusion_pkt = dut_->o_unconv_fusion_pkt_cnt_o;
    rec.uc.mpp_issued = dut_->o_unconv_mpp_issued_cnt_o;
    rec.uc.mpp_drop = dut_->o_unconv_mpp_drop_cnt_o;
    rec.uc.tok_hit = dut_->o_unconv_tok_val_hit_cnt_o;
    rec.uc.tok_fb = dut_->o_unconv_tok_fallback_cnt_o;
    rec.uc.l0_hit = dut_->o_unconv_l0_hit_cnt_o;
    rec.uc.l0_inv = dut_->o_unconv_l0_inv_cnt_o;
    rec.uc.shadow_pf = dut_->o_unconv_shadow_pf_cnt_o;
    rec.uc.vrep_comp = dut_->o_unconv_vrep_comp_cnt_o;
    rec.uc.bctrl_mode = dut_->o_unconv_bctrl_mode_o;
    rec.uc.bctrl_nonzero_samples = bctrl_nonzero_samples_;
    return rec;
  }

 private:
  void ApplyStaticInputs(const ModeCfg& mode, bool fe_opt) {
    dut_->fab_dyn_i = 0;
    dut_->fab_sched_mode_i = 0;
    dut_->cache_en_i = 0;
    dut_->loc_llb_en_i = 0;
    dut_->loc_pf_en_i = 0;
    dut_->loc_pf_conf_thresh_i = 1;
    dut_->loc_snoop_all_i = 0;
    dut_->lane_quota_req_i = 0;
    dut_->lane_quota_val_i = 0;
    dut_->vec_coalesce_dis_i = 0;
    dut_->unconv_lt_en_i = mode.lt_en ? 1 : 0;
    dut_->unconv_mpp_en_i = mode.mpp_en ? 1 : 0;
    dut_->unconv_shadow_en_i = mode.shadow_en ? 1 : 0;
    dut_->unconv_vrep_en_i = mode.vrep_en ? 1 : 0;
    dut_->unconv_bctrl_en_i = mode.bctrl_en ? 1 : 0;
    dut_->unconv_spec_off_i = mode.spec_off ? 1 : 0;
    dut_->fe_bpu_en_i = fe_opt ? 1 : 0;
    dut_->fe_fast_fetch_en_i = fe_opt ? 1 : 0;
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = 0;
    dut_->ext_write_valid_i = 0;
    dut_->ext_write_addr_i = 0;
    dut_->ext_write_bytes_i = 0;
  }

  void Observe(const Resources& res) {
    const uint32_t mask = (res.retire_width >= 32)
                              ? 0xffffffffu
                              : ((1u << res.retire_width) - 1u);
    const uint32_t valid = uint32_t(dut_->ev_valid_o) & mask;
    for (uint32_t lane = 0; lane < res.retire_width && lane < 32; lane++) {
      if ((valid & (1u << lane)) == 0u) continue;
      RetireRec r;
      r.pc = PayloadLane64(dut_->ev_pc_o, lane);
      r.insn = mosaic::PackedField(dut_->ev_insn_o, lane, 32);
      r.len = mosaic::PackedField(dut_->ev_len_o, lane, 3);
      r.reg_we = mosaic::PackedField(dut_->ev_reg_we_o, lane, 1);
      r.rd = mosaic::PackedField(dut_->ev_rd_o, lane, 5);
      r.value = PayloadLane64(dut_->ev_value_o, lane);
      r.store = mosaic::PackedField(dut_->ev_store_o, lane, 1);
      r.store_addr = PayloadLane64(dut_->ev_store_addr_o, lane);
      r.store_data = PayloadLane64(dut_->ev_store_data_o, lane);
      r.store_size = mosaic::PackedField(dut_->ev_store_size_o, lane, 3);
      r.csr_we = mosaic::PackedField(dut_->ev_csr_we_o, lane, 1);
      r.csr_addr = mosaic::PackedField(dut_->ev_csr_addr_o, lane, 12);
      r.csr_value = PayloadLane64(dut_->ev_csr_value_o, lane);
      r.trap = mosaic::PackedField(dut_->ev_trap_o, lane, 1);
      r.trap_cause = PayloadLane64(dut_->ev_trap_cause_o, lane);
      r.trap_tval = PayloadLane64(dut_->ev_trap_tval_o, lane);
      retires_.push_back(r);
    }
    if (dut_->o_mem_lq_query_mismatch_o != 0) ++lq_mismatch_;
    if (dut_->o_squash_nc_o != 0) ++squash_nc_;
    if (dut_->o_squash_under_o != 0) ++squash_under_;
    if (dut_->o_journal_ovf_o != 0) ++journal_ovf_;
    if (dut_->o_unconv_bctrl_mode_o != 0) ++bctrl_nonzero_samples_;
    if (dut_->o_commit_ctr_o != last_commit_) {
      last_commit_ = dut_->o_commit_ctr_o;
      last_progress_ = cycles_;
    }
  }

  void Cycle(Bus* imem, Bus* dmem, const ModeCfg& mode, bool fe_opt, bool rst) {
    dut_->rst = rst ? 1 : 0;
    ApplyStaticInputs(mode, fe_opt);

    dut_->imem_req_ready_i = 1;
    if (imem->HasRsp()) {
      const Rsp& r = imem->Current();
      dut_->imem_rsp_valid_i = 1;
      dut_->imem_rsp_rdata_i = r.rdata;
      dut_->imem_rsp_fault_i = r.fault ? 1 : 0;
      dut_->imem_rsp_id_i = r.id;
      dut_->imem_rsp_epoch_i = r.epoch;
      dut_->imem_rsp_len_i = r.len;
    } else {
      dut_->imem_rsp_valid_i = 0;
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i = 0;
    }

    dut_->dmem_req_ready_i = 1;
    if (dmem->HasRsp()) {
      const Rsp& r = dmem->Current();
      dut_->dmem_rsp_valid_i = 1;
      dut_->dmem_rsp_rdata_i = r.rdata;
      dut_->dmem_rsp_fault_i = r.fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_valid_i = 0;
      dut_->dmem_rsp_rdata_i = 0;
      dut_->dmem_rsp_fault_i = 0;
    }

    dut_->eval();
    if (!rst) Observe(ReadResources(dut_));

    if (bus_reset_.MayAccept(rst, (dut_->imem_req_valid_o != 0) &&
                                      (dut_->imem_req_ready_i != 0))) {
      Bus::Req r;
      r.addr = dut_->imem_req_addr_o;
      r.size = dut_->imem_req_size_o;
      r.inst = true;
      r.id = dut_->imem_req_id_o;
      r.epoch = dut_->imem_req_epoch_o;
      imem->Accept(r);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->imem_rsp_valid_i != 0) &&
        (dut_->imem_rsp_ready_o != 0)) {
      imem->Pop();
    }
    imem->Advance();

    if (bus_reset_.MayAccept(rst, (dut_->dmem_req_valid_o != 0) &&
                                      (dut_->dmem_req_ready_i != 0))) {
      Bus::Req r;
      r.we = dut_->dmem_req_we_o != 0;
      r.addr = dut_->dmem_req_addr_o;
      r.size = dut_->dmem_req_size_o;
      r.wstrb = uint8_t(dut_->dmem_req_wstrb_o);
      r.wdata = dut_->dmem_req_wdata_o;
      dmem->Accept(r);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->dmem_rsp_valid_i != 0) &&
        (dut_->dmem_rsp_ready_o != 0)) {
      dmem->Pop();
    }
    dmem->Advance();

    dut_->clk = 0;
    dut_->eval();
    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;
  }

  Vmosaic_unconv_core_tb* dut_;
  mosaic::BusResetGate bus_reset_;
  uint64_t cycles_ = 0;
  uint32_t last_commit_ = 0;
  uint64_t last_progress_ = 0;
  uint32_t bctrl_nonzero_samples_ = 0;
  uint64_t lq_mismatch_ = 0, squash_nc_ = 0, squash_under_ = 0, journal_ovf_ = 0;
  std::vector<RetireRec> retires_;
};

std::string BuildJson(const std::vector<Workload>& workloads,
                      const std::vector<std::vector<RunRec>>& matrix,
                      const Resources& res, bool fe_opt) {
  std::ostringstream os;
  os << "{\n";
  os << "  \"profile\": \"" << MOSAIC_PROFILE_NAME << "\",\n";
  os << "  \"fe_opt\": " << (fe_opt ? 1 : 0) << ",\n";
  os << "  \"equal_resources\": {\"rob\": " << res.rob_entries
     << ", \"iq\": " << res.iq_entries << ", \"prf\": " << res.prf_entries
     << ", \"prf_banks\": " << res.prf_banks << ", \"clusters\": " << res.clusters
     << ", \"retire_width\": " << res.retire_width
     << ", \"vlenb\": " << res.vec_vlenb << "},\n";
  os << "  \"results\": [\n";
  bool first = true;
  for (size_t wi = 0; wi < workloads.size(); wi++) {
    const uint64_t b0_cyc = matrix[wi][0].cycles;
    for (int mi = 0; mi < 5; mi++) {
      const RunRec& rec = matrix[wi][size_t(mi)];
      const int64_t delta_cyc = int64_t(rec.cycles) - int64_t(b0_cyc);
      if (!first) os << ",\n";
      first = false;
      os << "    {\"workload\": \"" << workloads[wi].name << "\", "
         << "\"mode\": \"" << kModes[mi].name << "\", "
         << "\"cycles\": " << rec.cycles << ", "
         << "\"delta_cycles_vs_b0\": " << delta_cyc << ", "
         << "\"pre_park_retires\": " << rec.pre_park_retires << ", "
         << "\"imem_beats\": " << rec.imem_beats << ", "
         << "\"dmem_beats\": " << rec.dmem_beats << ", "
         << "\"sig0\": \"" << Hex64(rec.sig[0]) << "\", "
         << "\"lt_l\": " << rec.uc.lt_l << ", "
         << "\"lt_t\": " << rec.uc.lt_t << ", "
         << "\"rc_hit\": " << rec.uc.rc_hit << ", "
         << "\"rc_miss\": " << rec.uc.rc_miss << ", "
         << "\"fusion_pkt\": " << rec.uc.fusion_pkt << ", "
         << "\"mpp_issued\": " << rec.uc.mpp_issued << ", "
         << "\"mpp_drop\": " << rec.uc.mpp_drop << ", "
         << "\"tok_hit\": " << rec.uc.tok_hit << ", "
         << "\"tok_fb\": " << rec.uc.tok_fb << ", "
         << "\"l0_hit\": " << rec.uc.l0_hit << ", "
         << "\"l0_inv\": " << rec.uc.l0_inv << ", "
         << "\"shadow_pf\": " << rec.uc.shadow_pf << ", "
         << "\"vrep_comp\": " << rec.uc.vrep_comp << ", "
         << "\"bctrl_mode\": " << rec.uc.bctrl_mode << ", "
         << "\"bctrl_nonzero_samples\": " << rec.uc.bctrl_nonzero_samples << "}";
    }
  }
  os << "\n  ]\n}\n";
  return os.str();
}

}  // namespace

int main(int argc, char** argv) {
  std::string ablation_json_path;
  bool fe_opt = false;
  std::vector<char*> filtered_args;
  filtered_args.push_back(argv[0]);
  bool has_case = false;
  for (int i = 1; i < argc; i++) {
    if (std::strcmp(argv[i], "--ablation-json") == 0) {
      if (i + 1 >= argc) {
        std::fprintf(stderr, "missing argument for --ablation-json\n");
        return mosaic::kExitUsage;
      }
      ablation_json_path = argv[++i];
    } else if (std::strcmp(argv[i], "--fe-opt") == 0) {
      if (i + 1 >= argc ||
          (std::strcmp(argv[i + 1], "0") != 0 && std::strcmp(argv[i + 1], "1") != 0)) {
        std::fprintf(stderr, "--fe-opt expects 0 or 1\n");
        return mosaic::kExitUsage;
      }
      fe_opt = (std::strcmp(argv[++i], "1") == 0);
    } else {
      if (std::strcmp(argv[i], "--case") == 0) has_case = true;
      filtered_args.push_back(argv[i]);
    }
  }
  static char kDefCaseFlag[] = "--case";
  static char kDefCaseName[] = "unconv.ablation";
  if (!has_case) {
    filtered_args.push_back(kDefCaseFlag);
    filtered_args.push_back(kDefCaseName);
  }

  Options options;
  std::string err;
  if (!Options::Parse(int(filtered_args.size()), filtered_args.data(), &options, &err)) {
    std::fprintf(stderr, "%s\n", err.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(int(filtered_args.size()), filtered_args.data());

  Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_unconv_core_tb dut;

  bool all_ok = true;
  std::string summary;
  try {
    dut.clk = 0;
    dut.rst = 1;
    dut.eval();
    const Resources base_res = ReadResources(&dut);
    const bool has_rvv = (base_res.vec_vlenb > 0);

    std::vector<Workload> workloads = {
        BuildStrideStream(),
        BuildIndirectGather(),
        BuildDepScalarChain(),
        BuildIndepIlpMix(),
        BuildAdverseRandomChase(),
        BuildVecUniformAndNonuniform(has_rvv),
    };

    const size_t nw = workloads.size();
    std::vector<std::vector<RunRec>> matrix(nw, std::vector<RunRec>(5));
    Runner runner(&dut);

    // Track engagement totals across modes
    uint64_t b0_unconv_sum = 0;
    uint64_t b1_lt_sum = 0, b1_rc_sum = 0, b1_fus_sum = 0;
    uint64_t b2_mpp_sum = 0, b2_tok_sum = 0, b2_l0_sum = 0;
    uint64_t b3_shadow_sum = 0;
    uint64_t b4_vrep_sum = 0, b4_bctrl_nz = 0;

    for (size_t wi = 0; wi < nw; wi++) {
      for (int mi = 0; mi < 5; mi++) {
        const RunRec rec = runner.Run(workloads[wi], kModes[mi], options.max_cycles, fe_opt);
        matrix[wi][size_t(mi)] = rec;

        reporter.Check(rec.res == base_res,
                       std::string(workloads[wi].name) + " " + kModes[mi].name + " equal resources");
        reporter.Check(rec.passed,
                       std::string(workloads[wi].name) + " " + kModes[mi].name + " tohost==1");
        reporter.Check(rec.lq_mismatch == 0 && rec.squash_nc == 0 &&
                           rec.squash_under == 0 && rec.journal_ovf == 0,
                       std::string(workloads[wi].name) + " " + kModes[mi].name + " invariants");

        if (mi > 0) {
          const RunRec& b0 = matrix[wi][0];
          bool ret_eq = (rec.retires.size() == b0.retires.size());
          if (ret_eq) {
            for (size_t idx = 0; idx < rec.retires.size(); idx++) {
              if (!(rec.retires[idx] == b0.retires[idx])) {
                ret_eq = false;
                break;
              }
            }
          }
          bool reg_eq = true;
          for (int r = 0; r < 32; r++) {
            if (rec.arch_regs[r] != b0.arch_regs[r]) reg_eq = false;
          }
          const bool sig_eq = (rec.sig[0] == b0.sig[0]) && (rec.sig[1] == b0.sig[1]) &&
                              (rec.sig[2] == b0.sig[2]) && (rec.sig[3] == b0.sig[3]);
          const bool mem_eq = (rec.result == b0.result);
          reporter.Check(ret_eq && reg_eq && sig_eq && mem_eq,
                         std::string(workloads[wi].name) + " " + kModes[mi].name +
                             " bit-identical arch vs B0");
        }

        if (mi == 0) {
          b0_unconv_sum += uint64_t(rec.uc.lt_l) + rec.uc.lt_t + rec.uc.rc_hit +
                           rec.uc.rc_miss + rec.uc.fusion_pkt + rec.uc.mpp_issued +
                           rec.uc.mpp_drop + rec.uc.tok_hit + rec.uc.tok_fb +
                           rec.uc.l0_hit + rec.uc.l0_inv + rec.uc.shadow_pf +
                           rec.uc.vrep_comp + rec.uc.bctrl_mode;
        } else if (mi == 1) {
          b1_lt_sum += uint64_t(rec.uc.lt_l) + rec.uc.lt_t;
          b1_rc_sum += uint64_t(rec.uc.rc_hit) + rec.uc.rc_miss;
          b1_fus_sum += rec.uc.fusion_pkt;
        } else if (mi == 2) {
          b2_mpp_sum += rec.uc.mpp_issued;
          b2_tok_sum += uint64_t(rec.uc.tok_hit) + rec.uc.tok_fb;
          b2_l0_sum += rec.uc.l0_hit;
        } else if (mi == 3) {
          b3_shadow_sum += rec.uc.shadow_pf;
        } else if (mi == 4) {
          b4_vrep_sum += rec.uc.vrep_comp;
          b4_bctrl_nz += rec.uc.bctrl_nonzero_samples;
        }
      }
    }

    reporter.Check(b0_unconv_sum == 0, "B0 keeps all unconventional counters zero");
    reporter.Check(b1_lt_sum > 0 && b1_rc_sum > 0 && b1_fus_sum > 0,
                   "B1 engages LT classifier, Tile-RC, and Dataflow Fusion");
    reporter.Check(b2_mpp_sum > 0 && b2_tok_sum > 0 && b2_l0_sum > 0,
                   "B2 engages MPP, Preview Tokens, and Tile-L0 hits");
    reporter.Check(b3_shadow_sum > 0, "B3 engages Shadow DVR prefetches");
    if (has_rvv) {
      reporter.Check(b4_vrep_sum > 0, "B4 engages VecRep evaluations on RVV profile");
    }
    reporter.Check(b4_bctrl_nz > 0, "B4 engages Bottleneck Controller non-default mode");

    std::printf("\n%-26s %-14s %7s %7s %8s %7s %6s %6s %6s %6s %6s %5s\n",
                "Workload", "Mode", "Cycles", "dB0", "Retires", "LT(L/T)",
                "RC_H/M", "FusPkt", "MPP", "L0Hit", "ShPf", "BCtrl");
    for (size_t wi = 0; wi < nw; wi++) {
      const uint64_t b0_cyc = matrix[wi][0].cycles;
      for (int mi = 0; mi < 5; mi++) {
        const RunRec& rec = matrix[wi][size_t(mi)];
        const long long dcyc = static_cast<long long>(rec.cycles) - static_cast<long long>(b0_cyc);
        std::printf("%-26s %-14s %7llu %+7lld %8llu %3u/%-3u %3u/%-2u %6u %6u %6u %6u %5u\n",
                    workloads[wi].name, kModes[mi].name,
                    static_cast<unsigned long long>(rec.cycles), dcyc,
                    static_cast<unsigned long long>(rec.pre_park_retires),
                    rec.uc.lt_l, rec.uc.lt_t, rec.uc.rc_hit, rec.uc.rc_miss,
                    rec.uc.fusion_pkt, rec.uc.mpp_issued, rec.uc.l0_hit,
                    rec.uc.shadow_pf, rec.uc.bctrl_mode);
      }
    }

    const std::string json_text = BuildJson(workloads, matrix, base_res, fe_opt);
    std::printf("\n--- ABLATION_JSON_BEGIN ---\n%s--- ABLATION_JSON_END ---\n",
                json_text.c_str());

    if (!ablation_json_path.empty()) {
      std::ofstream out(ablation_json_path);
      if (!out.is_open()) {
        Fail("io", "failed writing --ablation-json to " + ablation_json_path);
      }
      out << json_text;
    }

    all_ok = (reporter.failures() == 0);
    summary = "profile=" + std::string(MOSAIC_PROFILE_NAME) +
              " workloads=" + Dec(nw) + " rvv=" + Dec(has_rvv ? 1 : 0) +
              " b1(lt=" + Dec(b1_lt_sum) + ",fus=" + Dec(b1_fus_sum) + ")" +
              " b2(mpp=" + Dec(b2_mpp_sum) + ",l0hit=" + Dec(b2_l0_sum) + ")" +
              " b3(shpf=" + Dec(b3_shadow_sum) + ")" +
              " b4(vrep=" + Dec(b4_vrep_sum) + ",bctrl_nz=" + Dec(b4_bctrl_nz) + ")";
  } catch (const std::exception& e) {
    all_ok = false;
    summary = std::string("ablation error: ") + e.what();
    reporter.Check(false, summary);
  }

  dut.final();
  return reporter.Finish(all_ok ? "PASS" : "FAIL", summary);
}
