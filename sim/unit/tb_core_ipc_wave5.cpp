// ============================================================================
// tb_core_ipc_wave5.cpp -- CASE=core.ipc_wave5_spec (task V-076)
//
// End-to-end Wave 5 IPC & Zkt DIEL verification on `mosaic_unconv_core_tb`
// across `p1` and `p3`:
//   1. TAGE-Lite correlated branch prediction + GHR recovery across
//      mispredictions (catches MOSAIC_PRED_MUTANT_STALE_GHR).
//   2. DIEL 4-cycle radix-16 fast MUL speedup vs fe_fast_fetch_en_i=0 AND
//      exact operand-independent latency across zero, sparse, and dense
//      64-bit operands (catches MOSAIC_FAST_MUL_MUTANT_EARLYOUT).
//   3. Dual-cluster ALU throughput under fast_disp_en_i / dual-wide dispatch
//      (catches MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER).
//   4. Zero-bubble L1D/LSU/WB load-use + streaming speedup with bit-exact
//      architectural parity vs baseline (fe_fast_fetch_en_i=0, fab_dyn_i=0).
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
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
constexpr uint64_t kDataBase = kRamBase + 0x20000;
constexpr int kImemLatency = 1;
constexpr int kDmemLatency = 6;
constexpr int kResetCycles = 8;
constexpr int kDrainCycles = 64;
constexpr uint64_t kStallCycles = 50000;
constexpr uint64_t kMaxRunCycles = 300000;

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

class Asm32 {
 public:
  explicit Asm32(uint64_t base) : base_(base) {}

  uint64_t CurPc() const { return base_ + uint64_t(bytes_.size()); }
  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int64_t(bytes_.size()); }

  void PadNopsToOffset(uint64_t target_off) {
    if (bytes_.size() > target_off) {
      Fail("Asm32", "code already passed target offset " + std::to_string(target_off));
    }
    const bool zero_gap = (bytes_.size() <= 0x1008u && target_off >= kEntryOff);
    while (bytes_.size() < target_off) {
      Emit32(zero_gap ? 0u : EncI(0, 0, 0, 0, 0x13));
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
  void Slt(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 2, rd, rs1, rs2, 0x00)); }
  void Mul(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x01)); }
  void Mulhu(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 3, rd, rs1, rs2, 0x01)); }

  void Ld(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 3, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm) { Emit32(EncS(imm, rs2, rs1, 3, 0x23)); }
  void CsrrMcycle(int rd) { Emit32(EncI(0xB00, 0, 2, rd, 0x73)); }

  void Beq(int rs1, int rs2, int lbl) {
    bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 0});
    Emit32(0);
  }
  void Bne(int rs1, int rs2, int lbl) {
    bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 1});
    Emit32(0);
  }
  void Bltu(int rs1, int rs2, int lbl) {
    bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 6});
    Emit32(0);
  }
  void Jal(int rd, int lbl) {
    jfix_.push_back({bytes_.size(), lbl, rd});
    Emit32(0);
  }
  void JalSelf() { Emit32(EncJ(0, 0)); }

  void LaAbs(int rd, uint64_t target) {
    const int64_t delta = int64_t(target) - int64_t(CurPc());
    const uint32_t lo_u = uint32_t(delta) & 0xfffu;
    const uint32_t hi = uint32_t((delta + 0x800) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Auipc(rd, hi);
    Addi(rd, rd, lo);
  }

  void Fence() { Emit32(0x0ff0000fu); }
  void FenceI() { Emit32(0x0000100fu); }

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

  std::vector<uint8_t> Bytes() const {
    std::vector<uint8_t> out = bytes_;
    auto patch32 = [&](size_t off, uint32_t w) {
      for (int k = 0; k < 4; k++) out[off + size_t(k)] = uint8_t((w >> (8 * k)) & 0xffu);
    };
    for (const auto& f : bfix_) {
      const int disp = int(labels_.at(f.lbl) - int64_t(f.off));
      patch32(f.off, EncB(disp, f.rs2, f.rs1, f.f3));
    }
    for (const auto& f : jfix_) {
      const int disp = int(labels_.at(f.lbl) - int64_t(f.off));
      patch32(f.off, EncJ(disp, f.rd));
    }
    return out;
  }

 private:
  struct BFix { size_t off; int lbl, rs1, rs2, f3; };
  struct JFix { size_t off; int lbl, rd; };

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
    for (int k = 0; k < 4; k++) bytes_.push_back(uint8_t((w >> (8 * k)) & 0xffu));
  }

  uint64_t base_;
  std::vector<uint8_t> bytes_;
  std::map<int, int64_t> labels_;
  std::vector<BFix> bfix_;
  std::vector<JFix> jfix_;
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
      uint64_t b = 0;
      if (mem_->Read(base + idx, 1, &b) != AccessStatus::kOk) {
        *ok = false;
        return 0;
      }
      v |= (b & 0xffull) << (8 * idx);
    }
    return v;
  }

  Rsp Perform(const Req& r) {
    Rsp rsp;
    rsp.id = r.id;
    rsp.epoch = r.epoch;
    if (r.inst) {
      const unsigned nbytes = 1u << r.size;
      uint64_t v = 0;
      for (unsigned idx = 0; idx < nbytes; idx++) {
        uint64_t b = 0;
        if (mem_->Read(r.addr + idx, 1, &b) != AccessStatus::kOk) {
          rsp.fault = true;
          return rsp;
        }
        v |= (b & 0xffull) << (8 * idx);
      }
      rsp.rdata = v;
      rsp.len = ((v & 3u) == 3u) ? 4u : 2u;
      return rsp;
    }
    const uint64_t beat_base = r.addr & ~7ull;
    bool ok = true;
    if (!r.we) {
      rsp.rdata = ReadWindow(beat_base, &ok);
      rsp.fault = !ok;
      return rsp;
    }
    uint64_t win = ReadWindow(beat_base, &ok);
    if (!ok) {
      rsp.fault = true;
      return rsp;
    }
    for (unsigned b = 0; b < 8; b++) {
      if ((r.wstrb & (1u << b)) == 0) continue;
      win = (win & ~(0xffull << (8 * b))) | (((r.wdata >> (8 * b)) & 0xffull) << (8 * b));
    }
    const AccessStatus st = mem_->Write(beat_base, 8, win);
    rsp.fault = (st != AccessStatus::kOk && st != AccessStatus::kDeviceError);
    return rsp;
  }

  MemoryModel* mem_;
  int latency_;
  std::deque<Entry> inflight_;
  std::deque<Rsp> ready_;
};

struct RunRes {
  bool finished = false;
  uint64_t cycles = 0;
  uint32_t br_total = 0;
  uint32_t br_mispred = 0;
  uint64_t data0 = 0;
  uint64_t data1 = 0;
  uint64_t data2 = 0;
};

RunRes RunCore(const std::vector<uint8_t>& image, bool fe_bpu_en, bool fe_fast_en,
               bool fab_dyn, bool cache_en,
               const std::vector<std::pair<uint64_t, uint64_t>>& init_words = {}) {
  RunRes res;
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
  for (const auto& kv : init_words) {
    if (mem.Write(kv.first, 8, kv.second) != AccessStatus::kOk) {
      Fail("InitMem", mosaic::Hex(kv.first));
    }
  }

  Bus imem(&mem, kImemLatency);
  Bus dmem(&mem, kDmemLatency);
  imem.Reset();
  dmem.Reset();

  Vmosaic_unconv_core_tb dut;
  mosaic::BusResetGate gate;
  uint64_t mtime = 0;

  auto tick = [&](bool w_rst) {
    dut.rst = w_rst ? 1 : 0;
    dut.fab_dyn_i = fab_dyn ? 1 : 0;
    dut.fab_sched_mode_i = 0;
    dut.cache_en_i = cache_en ? 1 : 0;
    dut.loc_llb_en_i = 0;
    dut.loc_pf_en_i = 0;
    dut.loc_pf_conf_thresh_i = 0;
    dut.loc_snoop_all_i = 0;
    dut.lane_quota_req_i = 0;
    dut.lane_quota_val_i = 0;
    dut.vec_coalesce_dis_i = 0;
    dut.unconv_lt_en_i = 0;
    dut.unconv_mpp_en_i = 0;
    dut.unconv_shadow_en_i = 0;
    dut.unconv_vrep_en_i = 0;
    dut.unconv_bctrl_en_i = 0;
    dut.unconv_spec_off_i = 1;
    dut.fe_bpu_en_i = fe_bpu_en ? 1 : 0;
    dut.fe_fast_fetch_en_i = fe_fast_en ? 1 : 0;
    dut.irq_soft_i = 0;
    dut.irq_timer_i = 0;
    dut.irq_ext_i = 0;
    dut.mtime_i = mtime++;
    dut.ext_write_valid_i = 0;
    dut.ext_write_addr_i = 0;
    dut.ext_write_bytes_i = 0;
    dut.imem_req_ready_i = w_rst ? 0 : 1;
    dut.dmem_req_ready_i = w_rst ? 0 : 1;

    const bool iv = gate.MayDeliver(w_rst) && imem.HasRsp();
    dut.imem_rsp_valid_i = iv ? 1 : 0;
    if (iv) {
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

    const bool dv = gate.MayDeliver(w_rst) && dmem.HasRsp();
    dut.dmem_rsp_valid_i = dv ? 1 : 0;
    if (dv) {
      const Rsp& dr = dmem.Current();
      dut.dmem_rsp_rdata_i = dr.rdata;
      dut.dmem_rsp_fault_i = dr.fault ? 1 : 0;
    } else {
      dut.dmem_rsp_rdata_i = 0;
      dut.dmem_rsp_fault_i = 0;
    }

    dut.eval();
    if (gate.MayAccept(w_rst, (dut.imem_req_valid_o != 0) && (dut.imem_req_ready_i != 0))) {
      Bus::Req r;
      r.addr = dut.imem_req_addr_o;
      r.size = dut.imem_req_size_o;
      r.inst = true;
      r.id = dut.imem_req_id_o;
      r.epoch = dut.imem_req_epoch_o;
      imem.Accept(r);
    }
    if (gate.MayDeliver(w_rst) && (dut.imem_rsp_valid_i != 0) && (dut.imem_rsp_ready_o != 0)) {
      imem.Pop();
    }
    imem.Advance();

    if (gate.MayAccept(w_rst, (dut.dmem_req_valid_o != 0) && (dut.dmem_req_ready_i != 0))) {
      Bus::Req r;
      r.we = dut.dmem_req_we_o != 0;
      r.addr = dut.dmem_req_addr_o;
      r.size = dut.dmem_req_size_o;
      r.wstrb = uint8_t(dut.dmem_req_wstrb_o);
      r.wdata = dut.dmem_req_wdata_o;
      dmem.Accept(r);
    }
    if (gate.MayDeliver(w_rst) && (dut.dmem_rsp_valid_i != 0) && (dut.dmem_rsp_ready_o != 0)) {
      dmem.Pop();
    }
    dmem.Advance();

    dut.clk = 0;
    dut.eval();
    dut.clk = 1;
    dut.eval();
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
      res.finished = (tohost_val == MOSAIC_TEST_PASS_CODE);
      res.cycles = cyc + 1;
      break;
    }
    if (cyc - last_progress > kStallCycles) break;
  }
  for (int d = 0; d < kDrainCycles; d++) tick(false);

  res.br_total = dut.o_fe_br_total_ctr_o;
  res.br_mispred = dut.o_fe_br_mispred_ctr_o;
  mem.Read(kDataBase + 0x00, 8, &res.data0);
  mem.Read(kDataBase + 0x08, 8, &res.data1);
  mem.Read(kDataBase + 0x10, 8, &res.data2);
  dut.final();
  return res;
}

// 1. TAGE-Lite period-4 correlated branch pattern + periodic mispredict GHR recovery test
std::vector<uint8_t> BuildTageGhrProgram(uint64_t* exp_sum, uint64_t* exp_corr) {
  Asm32 a(kRamBase);
  const int entry = a.NewLabel();
  const int loop = a.NewLabel();
  const int br1_skip = a.NewLabel();
  const int br2_skip = a.NewLabel();
  const int br3_skip = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.Addi(5, 0, 0);     // x5 = iter (0..95)
  a.Addi(6, 0, 96);    // x6 = limit
  a.Addi(10, 0, 0);    // x10 = sum
  a.Addi(11, 0, 0);    // x11 = corr
  a.Addi(12, 0, 1);    // x12 = const 1
  a.Addi(13, 0, 2);    // x13 = const 2
  a.Addi(14, 0, 3);    // x14 = const 3

  a.Bind(loop);
  // Pattern period 4 on phase = i & 3: {T, T, N, N, ...}
  a.Andi(7, 5, 3);
  a.Bltu(7, 13, br1_skip);  // taken for phase 0,1; not-taken for 2,3
  a.Addi(10, 10, 5);
  a.Bind(br1_skip);

  // Negatively correlated second branch: same condition inverted!
  a.Bne(7, 12, br2_skip);   // fires when phase != 1
  a.Addi(11, 11, 7);
  a.Bind(br2_skip);

  // Alternating perturbation on bit 4 (period 32 -> forces occasional mispred + GHR recover)
  a.Andi(15, 5, 16);
  a.Beq(15, 0, br3_skip);
  a.Addi(11, 11, 3);
  a.Bind(br3_skip);

  a.Addi(5, 5, 1);
  a.Bltu(5, 6, loop);

  a.LaAbs(16, kDataBase);
  a.Sd(10, 16, 0x00);
  a.Sd(11, 16, 0x08);
  a.EmitExit();

  uint64_t s = 0, c = 0;
  for (uint64_t i = 0; i < 96; i++) {
    const uint64_t ph = i & 3ull;
    if (!(ph < 2ull)) s += 5;
    if (!(ph != 1ull)) c += 7;
    if (!((i & 16ull) == 0ull)) c += 3;
  }
  *exp_sum = s;
  *exp_corr = c;
  return a.Bytes();
}

// 2. Zkt DIEL 4-cycle radix-16 MUL kernel timed directly with mcycle (bit-identical binary)
std::vector<uint8_t> BuildMulTimingProgram(
    uint64_t op_a, uint64_t op_b, uint64_t* exp_lo,
    std::vector<std::pair<uint64_t, uint64_t>>* init_words) {
  const uint64_t kMulArgs = kDataBase + 0x200;
  *init_words = {{kMulArgs, op_a}, {kMulArgs + 8, op_b}};

  Asm32 a(kRamBase);
  const int entry = a.NewLabel();
  const int pass_loop = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.LaAbs(16, kMulArgs);
  a.Ld(10, 16, 0);
  a.Ld(11, 16, 8);
  a.Addi(5, 0, 2);  // pass 0 warms I-cache, pass 1 times mcycle delta

  a.Bind(pass_loop);
  a.Add(12, 10, 0);
  a.Add(13, 11, 0);
  a.CsrrMcycle(28);
  for (int m = 0; m < 16; m++) {
    a.Mul(14, 12, 13);
    a.Xor(12, 14, 10);
    a.Mulhu(15, 12, 13);
    a.Xor(13, 15, 11);
  }
  a.CsrrMcycle(29);
  a.Sub(27, 29, 28);
  a.Addi(5, 5, -1);
  a.Bne(5, 0, pass_loop);

  a.Xor(14, 14, 15);
  a.LaAbs(16, kDataBase);
  a.Sd(14, 16, 0x00);
  a.Sd(27, 16, 0x08);
  a.EmitExit();

  uint64_t x12 = op_a;
  uint64_t x13 = op_b;
  uint64_t x14 = 0;
  uint64_t x15 = 0;
  for (int m = 0; m < 16; m++) {
    x14 = x12 * x13;
    x12 = x14 ^ op_a;
    const __uint128_t p = __uint128_t(x12) * __uint128_t(x13);
    x15 = uint64_t(p >> 64);
    x13 = x15 ^ op_b;
  }
  *exp_lo = x14 ^ x15;
  return a.Bytes();
}

// 3. Dual-cluster ALU throughput kernel (catches MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER)
std::vector<uint8_t> BuildDualClusterAluProgram(uint64_t* exp_xor) {
  Asm32 a(kRamBase);
  const int entry = a.NewLabel();
  const int warm_loop = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.Addi(20, 0, 1);
  a.Addi(21, 0, 3);
  a.Addi(5, 0, 2);  // pass 0 warms L1I, pass 1 times steady state

  a.Bind(warm_loop);
  a.Addi(7, 0, 1);
  a.Addi(8, 0, 2);
  a.Addi(9, 0, 3);
  a.Addi(10, 0, 4);
  a.Addi(11, 0, 5);
  a.Addi(12, 0, 6);
  a.Addi(13, 0, 7);
  a.Addi(14, 0, 8);
  a.Addi(6, 0, 16);  // inner iterations
  const int inner = a.NewLabel();
  a.CsrrMcycle(28);
  a.Bind(inner);
  for (int k = 0; k < 2; k++) {
    a.Add(7, 7, 20);
    a.Add(8, 8, 21);
    a.Xor(9, 9, 20);
    a.Sub(10, 10, 21);
    a.Add(11, 11, 20);
    a.Add(12, 12, 21);
    a.Xor(13, 13, 20);
    a.Sub(14, 14, 21);
  }
  a.Addi(6, 6, -1);
  a.Bne(6, 0, inner);
  a.CsrrMcycle(29);
  a.Sub(27, 29, 28);
  a.Addi(5, 5, -1);
  a.Bne(5, 0, warm_loop);

  a.Xor(7, 7, 8);
  a.Xor(7, 7, 9);
  a.Xor(7, 7, 10);
  a.Xor(7, 7, 11);
  a.Xor(7, 7, 12);
  a.Xor(7, 7, 13);
  a.Xor(7, 7, 14);
  a.LaAbs(16, kDataBase);
  a.Sd(7, 16, 0x00);
  a.Sd(27, 16, 0x08);
  a.EmitExit();

  uint64_t r[8] = {1, 2, 3, 4, 5, 6, 7, 8};
  for (int it = 0; it < 16; it++) {
    for (int k = 0; k < 2; k++) {
      r[0] += 1;
      r[1] += 3;
      r[2] ^= 1;
      r[3] -= 3;
      r[4] += 1;
      r[5] += 3;
      r[6] ^= 1;
      r[7] -= 3;
    }
  }
  uint64_t x = 0;
  for (int i = 0; i < 8; i++) x ^= r[i];
  *exp_xor = x;
  return a.Bytes();
}

// 4. L1D zero-bubble load-use + store kernel (verifies latency bypass & architectural match)
std::vector<uint8_t> BuildL1dLoadUseProgram(uint64_t* exp_sum,
                                            std::vector<std::pair<uint64_t, uint64_t>>* init_words) {
  Asm32 a(kRamBase);
  const int entry = a.NewLabel();
  const int outer = a.NewLabel();
  const int inner = a.NewLabel();

  const uint64_t kArrBase = kDataBase + 0x100;
  init_words->clear();
  uint64_t expect = 0;
  for (uint64_t i = 0; i < 16; i++) {
    const uint64_t val = (i + 1ull) * 0x101ull;
    init_words->push_back({kArrBase + i * 8ull, val});
    expect += (val ^ 0x55ull);
  }
  *exp_sum = expect;

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.Addi(5, 0, 2);  // pass 0 warms L1I + L1D; pass 1 times hits
  a.Bind(outer);
  a.LaAbs(16, kArrBase);
  a.Addi(6, 0, 16);
  a.Addi(10, 0, 0);
  a.CsrrMcycle(28);
  a.Bind(inner);
  a.Ld(11, 16, 0);
  a.Xori(11, 11, 0x55);
  a.Add(10, 10, 11);
  a.Addi(16, 16, 8);
  a.Addi(6, 6, -1);
  a.Bne(6, 0, inner);
  a.CsrrMcycle(29);
  a.Sub(27, 29, 28);
  a.Addi(5, 5, -1);
  a.Bne(5, 0, outer);

  a.LaAbs(17, kDataBase);
  a.Sd(10, 17, 0x00);
  a.Sd(27, 17, 0x08);
  a.EmitExit();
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
    // 1. TAGE-Lite correlated branch accuracy + GHR recovery
    uint64_t exp_sum = 0, exp_corr = 0;
    const auto tage_img = BuildTageGhrProgram(&exp_sum, &exp_corr);
    const RunRes tage_off = RunCore(tage_img, false, false, false, true);
    const RunRes tage_on = RunCore(tage_img, true, true, true, true);
    const bool br_arch_ok = tage_off.finished && tage_on.finished &&
                            tage_off.data0 == exp_sum && tage_on.data0 == exp_sum &&
                            tage_off.data1 == exp_corr && tage_on.data1 == exp_corr;
    reporter.Check(br_arch_ok, "tage-ghr-arch-parity: sum=" + std::to_string(tage_on.data0) +
                                   "/" + std::to_string(exp_sum) +
                                   " corr=" + std::to_string(tage_on.data1) +
                                   "/" + std::to_string(exp_corr));

    // With TAGE+GHR recovery on 96 iterations x 3 branches, mispredicts stay tightly bounded
    const bool br_pred_ok = (tage_on.br_total >= 250) && (tage_on.br_mispred <= 55) &&
                            (tage_on.cycles < tage_off.cycles);
    reporter.Check(br_pred_ok, "tage-ghr-accuracy-and-recovery: total=" +
                                   std::to_string(tage_on.br_total) +
                                   " mispred=" + std::to_string(tage_on.br_mispred) +
                                   " cyc=" + std::to_string(tage_on.cycles) + "/" +
                                   std::to_string(tage_off.cycles));

    // 2. DIEL 4-cycle radix-16 MUL speedup + operand-independent timing
    uint64_t exp_z = 0, exp_s = 0, exp_d = 0;
    std::vector<std::pair<uint64_t, uint64_t>> mul_z_mem, mul_s_mem, mul_d_mem;
    const auto mul_zero_img = BuildMulTimingProgram(0ull, 0ull, &exp_z, &mul_z_mem);
    const auto mul_sparse_img =
        BuildMulTimingProgram(0x0001000100010001ull, 0x0002000400080010ull, &exp_s, &mul_s_mem);
    const auto mul_dense_img =
        BuildMulTimingProgram(0xffffffffffffffffull, 0xdeadbeefcafebabeull, &exp_d, &mul_d_mem);

    const RunRes mul_slow = RunCore(mul_dense_img, true, false, false, true, mul_d_mem);
    const RunRes mul_zero = RunCore(mul_zero_img, true, true, true, true, mul_z_mem);
    const RunRes mul_sparse = RunCore(mul_sparse_img, true, true, true, true, mul_s_mem);
    const RunRes mul_dense = RunCore(mul_dense_img, true, true, true, true, mul_d_mem);

    const bool mul_arch_ok = mul_slow.finished && mul_zero.finished &&
                             mul_sparse.finished && mul_dense.finished &&
                             mul_slow.data0 == exp_d && mul_dense.data0 == exp_d &&
                             mul_zero.data0 == exp_z && mul_sparse.data0 == exp_s;
    reporter.Check(mul_arch_ok, "radix16-mul-arch-parity: dense=" + mosaic::Hex(mul_dense.data0) +
                                    " exp=" + mosaic::Hex(exp_d));

    const bool mul_speed_ok = (mul_dense.data1 * 4ull < mul_slow.data1) && (mul_dense.data1 < 350ull);
    reporter.Check(mul_speed_ok, "radix16-mul-speedup: fast_cyc=" +
                                     std::to_string(mul_dense.data1) +
                                     " slow_cyc=" + std::to_string(mul_slow.data1));

    const bool mul_diel_ok = (mul_zero.data1 == mul_dense.data1) &&
                             (mul_sparse.data1 == mul_dense.data1);
    reporter.Check(mul_diel_ok, "radix16-mul-diel-const-latency: zero=" +
                                    std::to_string(mul_zero.data1) + " sparse=" +
                                    std::to_string(mul_sparse.data1) + " dense=" +
                                    std::to_string(mul_dense.data1));

    // 3. Dual-cluster ALU throughput (fab_dyn=0, fast_fetch=1 hits fast_disp_en_i steering)
    uint64_t exp_alu = 0;
    const auto alu_img = BuildDualClusterAluProgram(&exp_alu);
    const RunRes alu_leg = RunCore(alu_img, true, false, false, true);
    const RunRes alu_fast = RunCore(alu_img, true, true, false, true);
    const bool alu_ok = alu_leg.finished && alu_fast.finished &&
                        alu_leg.data0 == exp_alu && alu_fast.data0 == exp_alu &&
                        (alu_fast.data1 <= 340ull) && (alu_fast.data1 < alu_leg.data1);
    reporter.Check(alu_ok, "dual-cluster-alu-throughput: fast_cyc=" +
                               std::to_string(alu_fast.data1) + " leg_cyc=" +
                               std::to_string(alu_leg.data1) + " xor=" +
                               mosaic::Hex(alu_fast.data0));

    // 4. L1D/LSU/WB zero-bubble speedup + architectural parity
    uint64_t exp_ld = 0;
    std::vector<std::pair<uint64_t, uint64_t>> init_words;
    const auto ld_img = BuildL1dLoadUseProgram(&exp_ld, &init_words);
    const RunRes ld_leg = RunCore(ld_img, true, false, false, true, init_words);
    const RunRes ld_fast = RunCore(ld_img, true, true, true, true, init_words);
    const bool ld_ok = ld_leg.finished && ld_fast.finished &&
                       ld_leg.data0 == exp_ld && ld_fast.data0 == exp_ld &&
                       (ld_fast.data1 * 2ull < ld_leg.data1);
    reporter.Check(ld_ok, "l1d-lsu-wb-zero-bubble: fast_cyc=" +
                              std::to_string(ld_fast.data1) + " leg_cyc=" +
                              std::to_string(ld_leg.data1) + " sum=" +
                              std::to_string(ld_fast.data0) + "/" + std::to_string(exp_ld));

    all_ok = br_arch_ok && br_pred_ok && mul_arch_ok && mul_speed_ok &&
             mul_diel_ok && alu_ok && ld_ok && (reporter.failures() == 0);
    summary = "profile=" + std::string(MOSAIC_PROFILE_NAME) +
              " br_misp=" + std::to_string(tage_on.br_mispred) + "/" +
              std::to_string(tage_on.br_total) +
              " mul_cyc=" + std::to_string(mul_dense.data1) + "/" +
              std::to_string(mul_slow.data1) +
              " alu_cyc=" + std::to_string(alu_fast.data1) +
              " l1d_cyc=" + std::to_string(ld_fast.data1) + "/" +
              std::to_string(ld_leg.data1);
  } catch (const std::exception& e) {
    reporter.Mismatch("exception", "pass", e.what());
    summary = e.what();
    all_ok = false;
  }

  return reporter.Finish(all_ok ? "PASS" : "FAIL", summary);
}
