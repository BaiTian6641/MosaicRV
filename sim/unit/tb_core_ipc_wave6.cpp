// ============================================================================
// tb_core_ipc_wave6.cpp -- CASE=core.ipc_wave6_spec
//
// End-to-end verification of Wave 6 Single-Core IPC Polish across p1 and p3:
//   1. Dual-WB same-bank hazard serialization & multi-producer data integrity
//      across Cluster + MUL + LSU completions (catches
//      MOSAIC_WB_MUTANT_DUAL_BANK_CLOBBER).
//   2. Indirect-branch (jalr) correlated predictor (iBTB) accuracy on alternating
//      targets driven by GHR history (catches MOSAIC_PRED_MUTANT_NO_IBTB).
//   3. Early store allocation with in-flight rs2 data (st_pend tracking),
//      partial branch-misprediction survival, and load-back correctness
//      (catches MOSAIC_CORE_MUTANT_EARLY_STORE_DROP_FILL).
//   4. Self-modifying code + FENCE.I invalidation across the 16-entry 64B
//      fetch line buffer under cached execution (catches
//      MOSAIC_FE_MUTANT_IBUF_STALE).
//   5. Dual-issue / dual-WB / dual-retire + 3-cycle load-to-use throughput
//      speedup (B0 & B4) vs unoptimized frontend.
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <map>
#include <stdexcept>
#include <string>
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
constexpr uint64_t kEntryOff = 0x1200;
constexpr uint64_t kPatchOff = 0x2000;
constexpr uint64_t kDataBase = kRamBase + 0x20000;
constexpr int kImemLatency = 2;
constexpr int kDmemLatency = 4;
constexpr int kResetCycles = 8;
constexpr int kDrainCycles = 96;
constexpr uint64_t kStallCycles = 40000;
constexpr uint64_t kMaxRunCycles = 250000;

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

class ByteAsm {
 public:
  explicit ByteAsm(uint64_t base) : base_(base) {}

  uint64_t CurPc() const { return base_ + uint64_t(bytes_.size()); }

  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int64_t(bytes_.size()); }

  void PadNopsToOffset(uint64_t target_off) {
    if (bytes_.size() > target_off) {
      Fail("ByteAsm", "code already passed target offset " + std::to_string(target_off));
    }
    const bool zero_gap = (bytes_.size() <= 0x1008u && target_off >= kEntryOff);
    while (bytes_.size() < target_off) {
      if (zero_gap) {
        Emit32(0u);
      } else {
        Addi(0, 0, 0);
      }
    }
  }

  void Lui(int rd, uint32_t imm20) { Emit32(EncU(imm20, rd, 0x37)); }
  void Auipc(int rd, uint32_t imm20) { Emit32(EncU(imm20, rd, 0x17)); }
  void Addi(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 0, rd, 0x13)); }
  void Xori(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 4, rd, 0x13)); }
  void Ori(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 6, rd, 0x13)); }
  void Andi(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 7, rd, 0x13)); }
  void Slli(int rd, int rs1, int sh) { Emit32(EncI(sh & 0x3f, rs1, 1, rd, 0x13)); }
  void Srli(int rd, int rs1, int sh) { Emit32(EncI(sh & 0x3f, rs1, 5, rd, 0x13)); }

  void Add(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x00)); }
  void Sub(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x20)); }
  void Xor(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 4, rd, rs1, rs2, 0x00)); }
  void Or(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 6, rd, rs1, rs2, 0x00)); }
  void And(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 7, rd, rs1, rs2, 0x00)); }
  void Mul(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x01)); }
  void Div(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 4, rd, rs1, rs2, 0x01)); }
  void Rem(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 6, rd, rs1, rs2, 0x01)); }

  void Ld(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 3, rd, 0x03)); }
  void Lw(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 2, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm) { Emit32(EncS(imm, rs2, rs1, 3, 0x23)); }
  void Sw(int rs2, int rs1, int imm) { Emit32(EncS(imm, rs2, rs1, 2, 0x23)); }

  void Beq(int rs1, int rs2, int lbl) {
    bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 0});
    Emit32(0);
  }
  void Bne(int rs1, int rs2, int lbl) {
    bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 1});
    Emit32(0);
  }
  void Jal(int rd, int lbl) {
    jfix_.push_back({bytes_.size(), lbl, rd});
    Emit32(0);
  }
  void Jalr(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 0, rd, 0x67)); }
  void JalSelf() { Emit32(EncJ(0, 0)); }

  void Fence() { Emit32(0x0ff0000fu); }
  void FenceI() { Emit32(0x0000100fu); }
  void RdCycle(int rd) { Emit32(EncI(0xc00, 0, 2, rd, 0x73)); }

  void Li32(int rd, uint32_t val) {
    const uint32_t lo_u = val & 0xfffu;
    const uint32_t hi = ((val + 0x800u) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    if (hi != 0u) {
      Lui(rd, hi);
      if (lo != 0) Addi(rd, rd, lo);
    } else {
      Addi(rd, 0, lo);
    }
  }

  void LaAbs(int rd, uint64_t target) {
    const int64_t delta = int64_t(target) - int64_t(CurPc());
    const uint32_t lo_u = uint32_t(delta) & 0xfffu;
    const uint32_t hi = uint32_t((delta + 0x800) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Auipc(rd, hi);
    Addi(rd, rd, lo);
  }

  void LaLabel(int rd, int lbl) {
    lfix_.push_back({bytes_.size(), lbl, rd});
    Emit32(0);
    Emit32(0);
  }

  void EmitExit() {
    Fence();
    FenceI();
    Addi(5, 0, 1);
    LaAbs(6, MOSAIC_TOHOST);
    Sd(5, 6, 0);
    Fence();
    FenceI();
    JalSelf();
  }

  static uint32_t EncIWord(int imm, int rs1, int f3, int rd, int op) {
    return EncI(imm, rs1, f3, rd, op);
  }

  std::vector<uint8_t> Bytes() const {
    std::vector<uint8_t> out = bytes_;
    auto patch32 = [&](size_t off, uint32_t w) {
      for (int i = 0; i < 4; i++) out[off + size_t(i)] = uint8_t((w >> (8 * i)) & 0xffu);
    };
    for (const auto& f : bfix_) {
      const int disp = int(labels_.at(f.lbl) - int64_t(f.off));
      patch32(f.off, EncB(disp, f.rs2, f.rs1, f.f3));
    }
    for (const auto& f : jfix_) {
      const int disp = int(labels_.at(f.lbl) - int64_t(f.off));
      patch32(f.off, EncJ(disp, f.rd));
    }
    for (const auto& f : lfix_) {
      const int64_t delta = labels_.at(f.lbl) - int64_t(f.off);
      const uint32_t lo_u = uint32_t(delta) & 0xfffu;
      const uint32_t hi = uint32_t((delta + 0x800) >> 12) & 0xfffffu;
      const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
      patch32(f.off, EncU(hi, f.rd, 0x17));
      patch32(f.off + 4, EncI(lo, f.rd, 0, f.rd, 0x13));
    }
    return out;
  }

 private:
  struct BFix { size_t off; int lbl, rs1, rs2, f3; };
  struct JFix { size_t off; int lbl, rd; };
  struct LFix { size_t off; int lbl, rd; };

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
  static uint32_t EncU(uint32_t imm, int rd, int op) {
    return ((imm & 0xfffffu) << 12) | (uint32_t(rd) << 7) | uint32_t(op);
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

  void Emit32(uint32_t w) {
    for (int i = 0; i < 4; i++) bytes_.push_back(uint8_t((w >> (8 * i)) & 0xffu));
  }

  uint64_t base_;
  std::vector<uint8_t> bytes_;
  std::map<int, int64_t> labels_;
  std::vector<BFix> bfix_;
  std::vector<JFix> jfix_;
  std::vector<LFix> lfix_;
  int next_label_ = 0;
};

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

  Bus(MemoryModel* mem, int latency) : mem_(mem), latency_(latency) {}
  void Reset() {
    inflight_.clear();
    ready_.clear();
  }
  bool HasRsp() const { return !ready_.empty(); }
  const Rsp& Current() const { return ready_.front(); }
  void Accept(const Req& r) { inflight_.push_back({Perform(r), latency_}); }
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
      const uint64_t base = r.addr & ~7ull;
      const unsigned shift = unsigned((r.addr & 7ull) * 8ull);
      uint64_t window = 0;
      bool ok = true;
      for (unsigned idx = 0; idx < 8; idx++) {
        uint64_t byte = 0;
        if (mem_->Read(base + idx, 1, &byte) != AccessStatus::kOk) {
          ok = false;
          break;
        }
        window |= (byte & 0xffull) << (8 * idx);
      }
      if (!ok) {
        resp.fault = true;
        return resp;
      }
      const uint64_t low = (window >> shift) & 0xffffffffull;
      resp.rdata = (r.size == 3u) ? window : low;
      resp.len = ((low & 3u) == 3u) ? 4u : 2u;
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
        if ((r.wstrb >> idx) & 1u) {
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
};

struct RunResult {
  bool finished = false;
  uint64_t cycles = 0;
  uint32_t commits = 0;
  uint32_t br_total = 0;
  uint32_t br_mispred = 0;
  uint32_t fbuf_hit = 0;
  uint32_t fbuf_miss = 0;
  uint32_t squash_nc = 0;
  uint32_t squash_under = 0;
  uint64_t data0 = 0;
  uint64_t data1 = 0;
  uint64_t data2 = 0;
  uint64_t watch = 0;
  std::map<uint64_t, uint32_t> misp_by_pc;
};

RunResult RunProgram(const std::vector<uint8_t>& image, bool fe_bpu_en,
                     bool fe_fast_en, bool cache_en, bool b4_en = false) {
  RunResult res;
  MemoryModel mem;
  mosaic::Image img;
  mosaic::Segment seg;
  seg.vaddr = kRamBase;
  seg.memsz = std::max<size_t>(image.size(), 0x40000u);
  seg.filesz = image.size();
  seg.flags = 7;
  seg.data = image;
  img.segments.push_back(seg);
  img.entry = kRamBase;
  std::string err;
  if (!mem.LoadImage(img, &err)) Fail("LoadImage", err);

  Bus imem(&mem, kImemLatency);
  Bus dmem(&mem, kDmemLatency);
  imem.Reset();
  dmem.Reset();

  Vmosaic_unconv_core_tb dut;
  mosaic::BusResetGate gate;
  uint64_t mtime = 0;

  auto apply_inputs = [&](bool rst_hi) {
    dut.rst = rst_hi ? 1 : 0;
    dut.fab_dyn_i = b4_en ? 1 : 0;
    dut.fab_sched_mode_i = 0;
    dut.cache_en_i = cache_en ? 1 : 0;
    dut.loc_llb_en_i = 0;
    dut.loc_pf_en_i = 0;
    dut.loc_pf_conf_thresh_i = 1;
    dut.loc_snoop_all_i = 0;
    dut.lane_quota_req_i = 0;
    dut.lane_quota_val_i = 0;
    dut.vec_coalesce_dis_i = 0;
    dut.unconv_lt_en_i = b4_en ? 1 : 0;
    dut.unconv_mpp_en_i = b4_en ? 1 : 0;
    dut.unconv_shadow_en_i = b4_en ? 1 : 0;
    dut.unconv_vrep_en_i = b4_en ? 1 : 0;
    dut.unconv_bctrl_en_i = b4_en ? 1 : 0;
    dut.unconv_spec_off_i = b4_en ? 0 : 1;
    dut.fe_bpu_en_i = fe_bpu_en ? 1 : 0;
    dut.fe_fast_fetch_en_i = fe_fast_en ? 1 : 0;
    dut.irq_soft_i = 0;
    dut.irq_timer_i = 0;
    dut.irq_ext_i = 0;
    dut.mtime_i = mtime++;
    dut.ext_write_valid_i = 0;
    dut.ext_write_addr_i = 0;
    dut.ext_write_bytes_i = 0;
    dut.imem_req_ready_i = rst_hi ? 0 : 1;
    dut.dmem_req_ready_i = rst_hi ? 0 : 1;

    const bool i_valid = gate.MayDeliver(rst_hi) && imem.HasRsp();
    dut.imem_rsp_valid_i = i_valid ? 1 : 0;
    if (i_valid) {
      const Rsp& ir = imem.Current();
      dut.imem_rsp_rdata_i = ir.rdata;
      dut.imem_rsp_fault_i = ir.fault ? 1 : 0;
      dut.imem_rsp_id_i = uint8_t(ir.id & 0x3u);
      dut.imem_rsp_epoch_i = uint8_t(ir.epoch & 0x7fu);
      dut.imem_rsp_len_i = uint8_t(ir.len & 0x7u);
    } else {
      dut.imem_rsp_rdata_i = 0;
      dut.imem_rsp_fault_i = 0;
      dut.imem_rsp_id_i = 0;
      dut.imem_rsp_epoch_i = 0;
      dut.imem_rsp_len_i = 0;
    }

    const bool d_valid = gate.MayDeliver(rst_hi) && dmem.HasRsp();
    dut.dmem_rsp_valid_i = d_valid ? 1 : 0;
    if (d_valid) {
      const Rsp& dr = dmem.Current();
      dut.dmem_rsp_rdata_i = dr.rdata;
      dut.dmem_rsp_fault_i = dr.fault ? 1 : 0;
    } else {
      dut.dmem_rsp_rdata_i = 0;
      dut.dmem_rsp_fault_i = 0;
    }
  };

  auto tick = [&](bool rst_hi) {
    apply_inputs(rst_hi);
    dut.eval();
    if (!rst_hi) {
      if (dut.o_squash_nc_o != 0) ++res.squash_nc;
      if (dut.o_squash_under_o != 0) ++res.squash_under;
    }
    if (gate.MayAccept(rst_hi, (dut.imem_req_valid_o != 0) && (dut.imem_req_ready_i != 0))) {
      Bus::Req r;
      r.addr = dut.imem_req_addr_o;
      r.size = dut.imem_req_size_o;
      r.inst = true;
      r.id = dut.imem_req_id_o;
      r.epoch = dut.imem_req_epoch_o;
      imem.Accept(r);
    }
    if (gate.MayDeliver(rst_hi) && (dut.imem_rsp_valid_i != 0) && (dut.imem_rsp_ready_o != 0)) {
      imem.Pop();
    }
    imem.Advance();

    if (gate.MayAccept(rst_hi, (dut.dmem_req_valid_o != 0) && (dut.dmem_req_ready_i != 0))) {
      Bus::Req r;
      r.we = dut.dmem_req_we_o != 0;
      r.addr = dut.dmem_req_addr_o;
      r.size = dut.dmem_req_size_o;
      r.wstrb = uint8_t(dut.dmem_req_wstrb_o);
      r.wdata = dut.dmem_req_wdata_o;
      dmem.Accept(r);
    }
    if (gate.MayDeliver(rst_hi) && (dut.dmem_rsp_valid_i != 0) && (dut.dmem_rsp_ready_o != 0)) {
      dmem.Pop();
    }
    dmem.Advance();

    const uint32_t misp_before = dut.o_fe_br_mispred_ctr_o;
    const uint64_t lane0_pc = mosaic::PackedField(dut.ev_pc_o, 0, 64);
    dut.clk = 0;
    dut.eval();
    dut.clk = 1;
    dut.eval();
    if (!rst_hi && (dut.o_fe_br_mispred_ctr_o > misp_before)) {
      res.misp_by_pc[lane0_pc] += (dut.o_fe_br_mispred_ctr_o - misp_before);
    }
    dut.clk = 0;
    dut.eval();
  };

  for (int i = 0; i < kResetCycles; i++) tick(true);

  uint32_t prev_commit = 0;
  uint64_t last_progress = 0;
  uint64_t tohost_val = 0;

  for (uint64_t cyc = 0; cyc < kMaxRunCycles; cyc++) {
    tick(false);
    if (dut.o_commit_ctr_o != prev_commit) {
      prev_commit = dut.o_commit_ctr_o;
      last_progress = cyc;
    }
    if (mem.Read(MOSAIC_TOHOST, 8, &tohost_val) == AccessStatus::kOk && tohost_val != 0) {
      res.finished = true;
      res.cycles = cyc + 1;
      break;
    }
    if (cyc - last_progress > kStallCycles) break;
  }

  for (int d = 0; d < kDrainCycles; d++) tick(false);

  res.commits = dut.o_commit_ctr_o;
  res.br_total = dut.o_fe_br_total_ctr_o;
  res.br_mispred = dut.o_fe_br_mispred_ctr_o;
  res.fbuf_hit = dut.o_fe_fbuf_hit_ctr_o;
  res.fbuf_miss = dut.o_fe_fbuf_miss_ctr_o;
  mem.Read(kDataBase + 0x00, 8, &res.data0);
  mem.Read(kDataBase + 0x08, 8, &res.data1);
  mem.Read(kDataBase + 0x10, 8, &res.data2);
  mem.Read(kDataBase + 0x40, 8, &res.watch);

  dut.final();
  if (tohost_val != MOSAIC_TEST_PASS_CODE) res.finished = false;
  return res;
}

// 1. Same-bank dual-WB completion hazard stress across Cluster + MUL + LSU.
// Catches MOSAIC_WB_MUTANT_DUAL_BANK_CLOBBER.
std::vector<uint8_t> BuildSameBankDualWbProgram(uint64_t* expected_hash) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int loop = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.LaAbs(29, kDataBase);  // x29 = data base
  for (int i = 0; i < 4; i++) {
    a.Addi(5, 0, 100 + i * 17);
    a.Sd(5, 29, 0x100 + i * 8);
  }
  a.Fence();

  // Seed x10..x25 with distinct constants and x28 (hash) = 0, x30 = loop count 24.
  std::array<uint64_t, 16> regs{};
  for (int r = 0; r < 16; r++) {
    regs[size_t(r)] = uint64_t(10 + r * 3);
    a.Addi(10 + r, 0, int(regs[size_t(r)]));
  }
  a.Addi(5, 0, 3);
  a.Addi(6, 0, 7);
  a.Addi(28, 0, 0);
  a.Addi(30, 0, 24);
  a.Bind(loop);

  // Interleave 4 MULs, 4 cached LDs, and 8 single-cycle ALUs writing 16
  // independent physical registers every iteration so completions overlap on
  // the same PRF bank across producers.
  for (int i = 0; i < 4; i++) {
    a.Mul(10 + i, 10 + i, (i & 1) ? 6 : 5);
  }
  for (int i = 0; i < 4; i++) {
    a.Ld(14 + i, 29, 0x100 + i * 8);
  }
  for (int i = 0; i < 8; i++) {
    a.Addi(18 + i, 18 + i, 11 + i);
  }
  // Second staggered wave colliding with MUL/LD completions.
  for (int i = 0; i < 4; i++) {
    a.Add(14 + i, 14 + i, 18 + i);
    a.Xor(18 + i, 18 + i, 22 + i);
  }
  for (int i = 0; i < 4; i++) {
    a.Addi(22 + i, 22 + i, 19 + i);
  }

  // Fold all 16 registers x10..x25 into hash x28 (`h = h * 3 + reg`).
  for (int r = 0; r < 16; r++) {
    a.Slli(7, 28, 1);
    a.Add(28, 28, 7);
    a.Add(28, 28, 10 + r);
  }
  a.Addi(30, 30, -1);
  a.Bne(30, 0, loop);

  a.Sd(28, 29, 0x00);
  a.Sd(10, 29, 0x08);
  a.Sd(14, 29, 0x10);
  a.EmitExit();

  uint64_t hash = 0;
  for (int iter = 0; iter < 24; iter++) {
    for (int i = 0; i < 4; i++) regs[size_t(i)] *= (i & 1) ? 7ull : 3ull;
    for (int i = 0; i < 4; i++) regs[size_t(4 + i)] = uint64_t(100 + i * 17);
    for (int i = 0; i < 8; i++) regs[size_t(8 + i)] += uint64_t(11 + i);
    for (int i = 0; i < 4; i++) {
      regs[size_t(4 + i)] += regs[size_t(8 + i)];
      regs[size_t(8 + i)] ^= regs[size_t(12 + i)];
    }
    for (int i = 0; i < 4; i++) regs[size_t(12 + i)] += uint64_t(19 + i);
    for (int r = 0; r < 16; r++) hash = hash * 3ull + regs[size_t(r)];
  }
  *expected_hash = hash;
  return a.Bytes();
}

// 2. Indirect branch (jalr) loop with GHR-correlated alternating targets.
// Catches MOSAIC_PRED_MUTANT_NO_IBTB.
std::vector<uint8_t> BuildIndirectIbtbProgram(uint64_t* expected_sum,
                                              uint64_t* expected_links) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int loop = a.NewLabel();
  const int is_even = a.NewLabel();
  const int do_call = a.NewLabel();
  const int fn_even = a.NewLabel();
  const int fn_odd = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.Addi(10, 0, 0);   // sum
  a.Addi(11, 0, 0);   // link sum
  a.Addi(5, 0, 64);   // 64 iterations
  a.LaLabel(8, fn_even);
  a.LaLabel(9, fn_odd);

  a.Bind(loop);
  a.Andi(7, 5, 1);
  a.Beq(7, 0, is_even);
  a.Add(6, 9, 0);
  a.Jal(0, do_call);

  a.Bind(is_even);
  a.Add(6, 8, 0);

  a.Bind(do_call);
  a.Jalr(1, 6, 0);    // Single indirect-call PC alternating targets by GHR!
  const uint64_t link_pc = a.CurPc();
  a.Add(11, 11, 1);
  a.Addi(5, 5, -1);
  a.Bne(5, 0, loop);

  a.LaAbs(18, kDataBase);
  a.Sd(10, 18, 0x00);
  a.Sd(11, 18, 0x08);
  a.EmitExit();

  a.PadNopsToOffset(kEntryOff + 0x100);
  a.Bind(fn_even);
  a.Addi(10, 10, 3);
  a.Jalr(0, 1, 0);

  a.PadNopsToOffset(kEntryOff + 0x140);
  a.Bind(fn_odd);
  a.Addi(10, 10, 7);
  a.Jalr(0, 1, 0);

  *expected_sum = 32ull * 3ull + 32ull * 7ull;
  *expected_links = 64ull * link_pc;
  return a.Bytes();
}

// 3. Early store allocation with in-flight rs2 + partial mispred survival.
// Catches MOSAIC_CORE_MUTANT_EARLY_STORE_DROP_FILL.
std::vector<uint8_t> BuildEarlyStoreProgram(uint64_t* expected_val) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int train = a.NewLabel();
  const int wrong_path = a.NewLabel();
  const int after_br = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.LaAbs(18, kDataBase);
  a.Sd(0, 18, 0x40);  // watchpoint = 0
  a.Li32(12, 123456789u);
  a.Li32(13, 17u);

  // Train branch predictor so backward/forward branch is predicted taken.
  a.Addi(5, 0, 16);
  a.Bind(train);
  a.Addi(5, 5, -1);
  a.Bne(5, 0, train);

  // Issue 4 dependent DIV -> SD pairs so rs2 is guaranteed not ready in dispatch.
  uint64_t qsum = 0;
  for (int i = 0; i < 4; i++) {
    a.Addi(12, 12, i * 19);
    a.Div(7, 12, 13);              // multi-cycle producer
    a.Sd(7, 18, 0x200 + i * 8);    // early SQ allocation with rs2 in flight
    qsum += (123456789ull + uint64_t(i * (i + 1) / 2 * 19)) / 17ull;
  }

  // Also test partial mispredict while an older early store sits in st_pend.
  a.Li32(12, 987654321u);
  a.Div(7, 12, 13);
  a.Sd(7, 18, 0x220);             // older early store -> must survive squash
  a.Bne(5, 0, wrong_path);        // x5==0 (not taken), mispredicted if BPU predicts taken
  a.Jal(0, after_br);

  a.Bind(wrong_path);
  a.Addi(19, 0, 99);
  a.Sd(19, 18, 0x40);             // must be squashed
  a.JalSelf();

  a.Bind(after_br);
  a.Fence();
  a.Addi(14, 0, 0);
  for (int i = 0; i < 5; i++) {
    a.Ld(15, 18, 0x200 + i * 8);
    a.Add(14, 14, 15);
  }
  a.Sd(14, 18, 0x00);
  a.EmitExit();

  *expected_val = qsum + (987654321ull / 17ull);
  return a.Bytes();
}

// 4. Self-modifying code + FENCE.I across 16-entry fe_lbuf under cache_en=1.
// Catches MOSAIC_FE_MUTANT_IBUF_STALE.
std::vector<uint8_t> BuildFenceI16EntryFbufProgram() {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int patch = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.LaAbs(18, kDataBase);
  a.LaAbs(12, kRamBase + kPatchOff);

  // Execute patch twice so its 64B line is hot in both I-cache and fe_lbuf.
  a.Jalr(1, 12, 0);
  a.Add(19, 10, 0);
  a.Jalr(1, 12, 0);
  a.Add(19, 19, 10);  // x19 = 22

  // Overwrite patch with `addi x10, x0, 77` + fence; fence.i.
  a.Li32(5, ByteAsm::EncIWord(77, 0, 0, 10, 0x13));
  a.Sw(5, 12, 0);
  a.Fence();
  a.FenceI();

  a.Jalr(1, 12, 0);
  a.Sd(10, 18, 0x00);  // expected 77
  a.Sd(19, 18, 0x08);  // expected 22
  a.EmitExit();

  a.PadNopsToOffset(kPatchOff);
  a.Bind(patch);
  a.Addi(10, 0, 11);
  a.Jalr(0, 1, 0);

  (void)patch;
  return a.Bytes();
}

// 5. Dual-issue + dual-WB + 3-cycle load-to-use throughput kernel.
std::vector<uint8_t> BuildDualThroughputProgram(uint64_t* expected_sum) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int loop = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.LaAbs(18, kDataBase);
  for (int i = 0; i < 4; i++) {
    a.Addi(5, 0, 13 + i * 5);
    a.Sd(5, 18, 0x100 + i * 8);
  }
  a.Fence();

  a.Addi(10, 0, 0);
  a.Addi(11, 0, 1);
  a.Addi(12, 0, 2);
  a.Addi(13, 0, 3);
  a.Addi(5, 0, 64);
  a.RdCycle(20);

  a.Bind(loop);
  a.Ld(14, 18, 0x100);
  a.Ld(15, 18, 0x108);
  a.Add(10, 10, 14);
  a.Add(11, 11, 15);
  a.Addi(12, 12, 5);
  a.Xor(13, 13, 12);
  a.Addi(5, 5, -1);
  a.Bne(5, 0, loop);

  a.RdCycle(21);
  a.Sub(21, 21, 20);
  a.Add(10, 10, 11);
  a.Add(10, 10, 12);
  a.Add(10, 10, 13);
  a.Sd(10, 18, 0x00);
  a.Sd(21, 18, 0x08);
  a.EmitExit();

  uint64_t r10 = 0, r11 = 1, r12 = 2, r13 = 3;
  for (int iter = 0; iter < 64; iter++) {
    r10 += 13ull;
    r11 += 18ull;
    r12 += 5ull;
    r13 ^= r12;
  }
  *expected_sum = r10 + r11 + r12 + r13;
  return a.Bytes();
}

}  // namespace

int main(int argc, char** argv) {
  Options options;
  std::string err;
  if (!Options::Parse(argc, argv, &options, &err)) {
    std::fprintf(stderr, "%s\n", err.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
  Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());

  bool all_ok = true;
  std::string summary;

  try {
    // Test 1: Same-bank dual-WB protection
    uint64_t exp_hash = 0;
    const auto wb_img = BuildSameBankDualWbProgram(&exp_hash);
    const RunResult wb_run = RunProgram(wb_img, true, true, true);
    const bool wb_ok = wb_run.finished && (wb_run.data0 == exp_hash) &&
                       (wb_run.squash_nc == 0) && (wb_run.squash_under == 0);
    reporter.Check(wb_ok, "wave6-same-bank-dual-wb: hash=" + mosaic::Hex(wb_run.data0) +
                              "/" + mosaic::Hex(exp_hash));

    // Test 2: iBTB indirect branch correlation
    uint64_t exp_ibtb_sum = 0, exp_ibtb_links = 0;
    const auto ibtb_img = BuildIndirectIbtbProgram(&exp_ibtb_sum, &exp_ibtb_links);
    const RunResult ibtb_run = RunProgram(ibtb_img, true, true, true);
    const bool ibtb_ok = ibtb_run.finished && (ibtb_run.data0 == exp_ibtb_sum) &&
                         (ibtb_run.data1 == exp_ibtb_links) &&
                         (ibtb_run.br_mispred <= 24u) &&
                         (ibtb_run.squash_nc == 0) && (ibtb_run.squash_under == 0);
    std::string misp_hist;
    for (const auto& kv : ibtb_run.misp_by_pc) {
      if (!misp_hist.empty()) misp_hist += ",";
      misp_hist += mosaic::Hex(kv.first) + ":" + std::to_string(kv.second);
    }
    reporter.Check(ibtb_ok, "wave6-ibtb-accuracy: mispred=" +
                                std::to_string(ibtb_run.br_mispred) + "/" +
                                std::to_string(ibtb_run.br_total) + " [" + misp_hist +
                                "] sum=" + std::to_string(ibtb_run.data0) + "/" +
                                std::to_string(exp_ibtb_sum));

    // Test 3: Early store allocation + partial mispredict survival
    uint64_t exp_st_val = 0;
    const auto st_img = BuildEarlyStoreProgram(&exp_st_val);
    const RunResult st_run = RunProgram(st_img, true, true, true);
    const bool st_ok = st_run.finished && (st_run.data0 == exp_st_val) &&
                       (st_run.watch == 0) && (st_run.squash_nc == 0) &&
                       (st_run.squash_under == 0);
    reporter.Check(st_ok, "wave6-early-store: data0=" + std::to_string(st_run.data0) +
                              "/" + std::to_string(exp_st_val) + " watch=" +
                              std::to_string(st_run.watch));

    // Test 4: Self-modifying code + FENCE.I invalidating fe_lbuf
    const auto fi_img = BuildFenceI16EntryFbufProgram();
    const RunResult fi_run = RunProgram(fi_img, true, true, true);
    const bool fi_ok = fi_run.finished && (fi_run.data0 == 77ull) &&
                       (fi_run.data1 == 22ull);
    reporter.Check(fi_ok, "wave6-fencei-lbuf-coherency: post=" +
                              std::to_string(fi_run.data0) + "/77 pre=" +
                              std::to_string(fi_run.data1) + "/22");

    // Test 5: Dual-issue/WB/retire + 3-cycle LSU throughput vs baseline off
    uint64_t exp_tp_sum = 0;
    const auto tp_img = BuildDualThroughputProgram(&exp_tp_sum);
    const RunResult tp_off = RunProgram(tp_img, false, false, true, false);
    const RunResult tp_b0 = RunProgram(tp_img, true, true, true, false);
    const RunResult tp_b4 = RunProgram(tp_img, true, true, true, true);
    const double lp_ipc_b0 = (tp_b0.data1 > 0)
                                 ? 512.0 / double(tp_b0.data1)
                                 : 0.0;
    const double lp_ipc_b4 = (tp_b4.data1 > 0)
                                 ? 512.0 / double(tp_b4.data1)
                                 : 0.0;
    const bool tp_ok = tp_off.finished && tp_b0.finished && tp_b4.finished &&
                       (tp_off.data0 == exp_tp_sum) && (tp_b0.data0 == exp_tp_sum) &&
                       (tp_b4.data0 == exp_tp_sum) &&
                       (tp_b0.data1 > 0u) && (tp_b4.data1 > 0u) &&
                       (tp_b0.data1 * 2ull < tp_off.data1) &&
                       (tp_b4.data1 * 2ull < tp_off.data1) &&
                       (tp_b0.fbuf_hit > 0u) && (lp_ipc_b0 >= 1.20) &&
                       (tp_b0.squash_nc == 0) && (tp_b4.squash_nc == 0);
    reporter.Check(tp_ok, "wave6-throughput: lp_off=" + std::to_string(tp_off.data1) +
                              " lp_b0=" + std::to_string(tp_b0.data1) +
                              "(ipc=" + std::to_string(lp_ipc_b0) + ") lp_b4=" +
                              std::to_string(tp_b4.data1) +
                              "(ipc=" + std::to_string(lp_ipc_b4) + ") fbuf_hit=" +
                              std::to_string(tp_b0.fbuf_hit));

    all_ok = wb_ok && ibtb_ok && st_ok && fi_ok && tp_ok && (reporter.failures() == 0);
    summary = "profile=" + std::string(MOSAIC_PROFILE_NAME) +
              " ibtb_mispred=" + std::to_string(ibtb_run.br_mispred) +
              " cyc=" + std::to_string(tp_b0.cycles) + "/" + std::to_string(tp_off.cycles) +
              " b4_cyc=" + std::to_string(tp_b4.cycles);
  } catch (const std::exception& e) {
    reporter.Mismatch("exception", "pass", e.what());
    summary = e.what();
    all_ok = false;
  }

  return reporter.Finish(all_ok ? "PASS" : "FAIL", summary);
}
