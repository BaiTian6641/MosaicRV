// ============================================================================
// tb_smt_live.cpp -- CASE=smt.adaptive_borrow_live (task I-071)
//
// End-to-end verification of `mosaic_smt_core` running real bare-metal RV64
// programs concurrently on Thread 0 (`u_h0`) and Thread 1 (`u_h1`) across
// adaptive personalities (SCALAR -> SMT -> BORROW -> SMT):
//   1. Solo T0 (PERS_SCALAR) & Solo T1 (PERS_SMT, hart_en=2'b10) baselines.
//   2. Concurrent Static 2-Way SMT execution with bit-exact architectural
//      results vs solo and higher aggregate SMT throughput.
//   3. Dynamic adaptive personality transitions (`SCALAR -> SMT -> BORROW ->
//      SMT`) via `mosaic_personality_ctrl` observing monotonic `owner_gen_o`,
//      `switch_count_o > 0`, quiescent DRAIN transitions before PUBLISH,
//      `borrow_issue_count_o > 0` in `PERS_BORROW`, strict home-hart writeback
//      isolation (`MOSAIC_BORROW_MUTANT_HOME_SWAP`), and clean completion of
//      both architectural threads.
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

#include "Vmosaic_smt_core.h"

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
constexpr uint64_t kMaxCycles = 250000;
constexpr uint64_t kStallLimit = 60000;

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

class AsmSmt {
 public:
  explicit AsmSmt(uint64_t base) : base_(base) {}

  uint64_t CurPc() const { return base_ + uint64_t(bytes_.size()); }
  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int64_t(bytes_.size()); }

  void PadNopsToOffset(uint64_t target_off) {
    if (bytes_.size() > target_off) {
      Fail("AsmSmt", "code already passed offset " + std::to_string(target_off));
    }
    const bool zero_gap = (bytes_.size() <= 0x1008u && target_off >= kEntryOff);
    while (bytes_.size() < target_off) {
      Emit32(zero_gap ? 0u : EncI(0, 0, 0, 0, 0x13));
    }
  }

  void Addi(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 0, rd, 0x13)); }
  void Xori(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 4, rd, 0x13)); }
  void Slli(int rd, int rs1, int sh) { Emit32(EncI(sh & 0x3f, rs1, 1, rd, 0x13)); }
  void Add(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x00)); }
  void Sub(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x20)); }
  void Xor(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 4, rd, rs1, rs2, 0x00)); }
  void Mul(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x01)); }
  void Ld(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 3, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm) { Emit32(EncS(imm, rs2, rs1, 3, 0x23)); }
  void Auipc(int rd, uint32_t imm20) { Emit32(EncU(imm20, rd, 0x17)); }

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

std::vector<uint8_t> BuildThreadProgram(uint64_t seed_mul, int n_iters, uint64_t* exp_hash) {
  AsmSmt a(kRamBase);
  const int entry = a.NewLabel();
  const int loop = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.Addi(10, 0, 17);
  a.Addi(11, 0, int(seed_mul));
  a.Addi(12, 0, 0);
  a.Addi(5, 0, n_iters);
  a.LaAbs(16, kDataBase + 0x100);

  a.Bind(loop);
  a.Mul(13, 10, 11);
  a.Addi(10, 13, 3);
  a.Xor(12, 12, 10);
  a.Sd(12, 16, 0);
  a.Ld(14, 16, 0);
  a.Add(12, 12, 14);
  a.Addi(5, 5, -1);
  a.Bne(5, 0, loop);

  a.LaAbs(17, kDataBase);
  a.Sd(12, 17, 0);
  a.EmitExit();

  uint64_t x10 = 17;
  uint64_t x11 = seed_mul;
  uint64_t x12 = 0;
  for (int it = 0; it < n_iters; it++) {
    const uint64_t x13 = x10 * x11;
    x10 = x13 + 3;
    x12 ^= x10;
    x12 += x12;
  }
  *exp_hash = x12;
  return a.Bytes();
}

struct SmtRunResult {
  bool h0_done = false;
  bool h1_done = false;
  uint64_t cycles = 0;
  uint64_t h0_cycles = 0;
  uint64_t h1_cycles = 0;
  uint32_t h0_commits = 0;
  uint32_t h1_commits = 0;
  uint64_t h0_data = 0;
  uint64_t h1_data = 0;
  uint32_t switch_cnt = 0;
  uint32_t owner_gen = 0;
  bool gen_monotonic = true;
  bool quiescent_publish_ok = true;
  bool saw_scalar = false;
  bool saw_smt = false;
  bool saw_borrow = false;
  uint32_t borrow_issue_cnt = 0;
  uint32_t h0_borrowed_wb_cnt = 0;
  uint32_t h1_borrow_wb_cnt = 0;
  bool borrow_data_ok = true;
};

void LoadMem(MemoryModel* mem, const std::vector<uint8_t>& image) {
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
  if (!mem->LoadImage(img, &err)) Fail("LoadMem", err);
}

SmtRunResult RunSmt(const std::vector<uint8_t>& img0, const std::vector<uint8_t>& img1,
                    uint8_t hart_en, bool adaptive_en, uint8_t explicit_mode,
                    bool test_phases_and_borrow) {
  SmtRunResult res;
  MemoryModel mem0;
  MemoryModel mem1;
  LoadMem(&mem0, img0);
  LoadMem(&mem1, img1);

  Bus imem0(&mem0, kImemLatency);
  Bus dmem0(&mem0, kDmemLatency);
  Bus imem1(&mem1, kImemLatency);
  Bus dmem1(&mem1, kDmemLatency);

  Vmosaic_smt_core dut;
  mosaic::BusResetGate gate;

  uint8_t cur_sc = 80;
  uint8_t cur_smt = 20;
  uint8_t cur_vec = 5;
  uint8_t cur_coh = 5;
  bool borrow_req = false;
  uint64_t borrow_a = 0x1111222233334444ull;
  uint64_t borrow_b = 0x0102030405060708ull;
  uint64_t expect_borrow_sum = borrow_a + borrow_b;

  auto tick = [&](bool w_rst) {
    dut.rst = w_rst ? 1 : 0;
    dut.hart_en_i = hart_en;
    dut.fe_fast_fetch_en_i = 1;
    dut.fe_bpu_en_i = 1;
    dut.fab_dyn_i = 1;
    dut.cache_en_i = 1;
    dut.adaptive_enable_i = adaptive_en ? 1 : 0;
    dut.explicit_mode_i = explicit_mode;
    dut.pmu_scalar_crit_i = cur_sc;
    dut.pmu_smt_util_i = cur_smt;
    dut.pmu_vec_density_i = cur_vec;
    dut.pmu_cohort_match_i = cur_coh;

    dut.b_h0_req_valid_i = borrow_req ? 1 : 0;
    dut.b_h0_prefer_borrowed_i = 1;
    dut.b_h0_op_i = 0;  // ADD
    dut.b_h0_rs1_i = borrow_a;
    dut.b_h0_rs2_i = borrow_b;
    dut.b_h0_rob_idx_i = 5;
    dut.b_h0_prd_i = 19;
    dut.b_h0_macro_tag_i = 0x5Au;

    dut.b_h1_req_valid_i = 0;
    dut.b_h1_op_i = 0;
    dut.b_h1_rs1_i = 0;
    dut.b_h1_rs2_i = 0;
    dut.b_h1_rob_idx_i = 0;
    dut.b_h1_prd_i = 0;
    dut.b_h1_macro_tag_i = 0;

    dut.h0_ext_write_valid_i = 0;
    dut.h0_ext_write_addr_i = 0;
    dut.h0_ext_write_bytes_i = 0;
    dut.h1_ext_write_valid_i = 0;
    dut.h1_ext_write_addr_i = 0;
    dut.h1_ext_write_bytes_i = 0;

    dut.h0_imem_req_ready_i = w_rst ? 0 : 1;
    dut.h0_dmem_req_ready_i = w_rst ? 0 : 1;
    dut.h1_imem_req_ready_i = w_rst ? 0 : 1;
    dut.h1_dmem_req_ready_i = w_rst ? 0 : 1;

    auto drive_imem = [&](Bus& b, uint8_t& v_o, uint64_t& rd_o, uint8_t& flt_o,
                          uint8_t& id_o, uint8_t& ep_o, uint8_t& ln_o) {
      const bool hv = gate.MayDeliver(w_rst) && b.HasRsp();
      v_o = hv ? 1 : 0;
      if (hv) {
        const Rsp& r = b.Current();
        rd_o = r.rdata;
        flt_o = r.fault ? 1 : 0;
        id_o = uint8_t(r.id & 0x3u);
        ep_o = uint8_t(r.epoch & 0x7fu);
        ln_o = uint8_t(r.len & 0x7u);
      } else {
        rd_o = 0;
        flt_o = 0;
        id_o = 0;
        ep_o = 0;
        ln_o = 0;
      }
    };
    drive_imem(imem0, dut.h0_imem_rsp_valid_i, dut.h0_imem_rsp_rdata_i, dut.h0_imem_rsp_fault_i,
               dut.h0_imem_rsp_id_i, dut.h0_imem_rsp_epoch_i, dut.h0_imem_rsp_len_i);
    drive_imem(imem1, dut.h1_imem_rsp_valid_i, dut.h1_imem_rsp_rdata_i, dut.h1_imem_rsp_fault_i,
               dut.h1_imem_rsp_id_i, dut.h1_imem_rsp_epoch_i, dut.h1_imem_rsp_len_i);

    auto drive_dmem = [&](Bus& b, uint8_t& v_o, uint64_t& rd_o, uint8_t& flt_o) {
      const bool hv = gate.MayDeliver(w_rst) && b.HasRsp();
      v_o = hv ? 1 : 0;
      if (hv) {
        const Rsp& r = b.Current();
        rd_o = r.rdata;
        flt_o = r.fault ? 1 : 0;
      } else {
        rd_o = 0;
        flt_o = 0;
      }
    };
    drive_dmem(dmem0, dut.h0_dmem_rsp_valid_i, dut.h0_dmem_rsp_rdata_i, dut.h0_dmem_rsp_fault_i);
    drive_dmem(dmem1, dut.h1_dmem_rsp_valid_i, dut.h1_dmem_rsp_rdata_i, dut.h1_dmem_rsp_fault_i);

    dut.eval();

    if (gate.MayAccept(w_rst, (dut.h0_imem_req_valid_o != 0) && (dut.h0_imem_req_ready_i != 0))) {
      imem0.Accept({false, dut.h0_imem_req_addr_o, dut.h0_imem_req_size_o, 0, 0, true,
                    dut.h0_imem_req_id_o, dut.h0_imem_req_epoch_o});
    }
    if (gate.MayDeliver(w_rst) && (dut.h0_imem_rsp_valid_i != 0) && (dut.h0_imem_rsp_ready_o != 0)) {
      imem0.Pop();
    }
    imem0.Advance();

    if (gate.MayAccept(w_rst, (dut.h1_imem_req_valid_o != 0) && (dut.h1_imem_req_ready_i != 0))) {
      imem1.Accept({false, dut.h1_imem_req_addr_o, dut.h1_imem_req_size_o, 0, 0, true,
                    dut.h1_imem_req_id_o, dut.h1_imem_req_epoch_o});
    }
    if (gate.MayDeliver(w_rst) && (dut.h1_imem_rsp_valid_i != 0) && (dut.h1_imem_rsp_ready_o != 0)) {
      imem1.Pop();
    }
    imem1.Advance();

    if (gate.MayAccept(w_rst, (dut.h0_dmem_req_valid_o != 0) && (dut.h0_dmem_req_ready_i != 0))) {
      dmem0.Accept({dut.h0_dmem_req_we_o != 0, dut.h0_dmem_req_addr_o, dut.h0_dmem_req_size_o,
                    dut.h0_dmem_req_wdata_o, uint8_t(dut.h0_dmem_req_wstrb_o), false, 0, 0});
    }
    if (gate.MayDeliver(w_rst) && (dut.h0_dmem_rsp_valid_i != 0) && (dut.h0_dmem_rsp_ready_o != 0)) {
      dmem0.Pop();
    }
    dmem0.Advance();

    if (gate.MayAccept(w_rst, (dut.h1_dmem_req_valid_o != 0) && (dut.h1_dmem_req_ready_i != 0))) {
      dmem1.Accept({dut.h1_dmem_req_we_o != 0, dut.h1_dmem_req_addr_o, dut.h1_dmem_req_size_o,
                    dut.h1_dmem_req_wdata_o, uint8_t(dut.h1_dmem_req_wstrb_o), false, 0, 0});
    }
    if (gate.MayDeliver(w_rst) && (dut.h1_dmem_rsp_valid_i != 0) && (dut.h1_dmem_rsp_ready_o != 0)) {
      dmem1.Pop();
    }
    dmem1.Advance();

    dut.clk = 0;
    dut.eval();
    dut.clk = 1;
    dut.eval();
    dut.clk = 0;
    dut.eval();
  };

  for (int i = 0; i < kResetCycles; i++) tick(true);

  uint32_t last_gen = dut.o_pers_owner_gen_o;
  uint32_t last_commit = 0;
  uint64_t last_prog = 0;
  uint64_t t0_tohost = 0, t1_tohost = 0;
  uint8_t borrow_pulses_sent = 0;

  for (uint64_t cyc = 0; cyc < kMaxCycles; cyc++) {
    if (test_phases_and_borrow) {
      if (cyc < 300) {
        // Window 1: PERS_SMT
        cur_sc = 20;
        cur_smt = 92;
      } else if (cyc < 650) {
        // Window 2: PERS_BORROW (score(BORROW)=(40>>1)+25=45 > score(SCALAR)=40)
        cur_sc = 40;
        cur_smt = 10;
      } else {
        // Window 3: Back to PERS_SMT so both threads finish cleanly
        cur_sc = 20;
        cur_smt = 95;
      }
      borrow_req = (dut.o_pers_active_mode_o == 2) && (dut.o_b_active_mode_o == 2) &&
                   (dut.o_b_fsm_state_o == 0) && !dut.o_h1_inflight_busy_o &&
                   (borrow_pulses_sent < 4);
      if (borrow_req && dut.o_b_h0_req_ready_o) borrow_pulses_sent++;
    }

    tick(false);

    if (dut.o_pers_owner_gen_o < last_gen) res.gen_monotonic = false;
    last_gen = dut.o_pers_owner_gen_o;

    if (dut.o_pers_active_mode_o == 0) res.saw_scalar = true;
    if (dut.o_pers_active_mode_o == 1) res.saw_smt = true;
    if (dut.o_pers_active_mode_o == 2) res.saw_borrow = true;
    if (dut.o_pers_fsm_state_o == 3) {  // ST_ACK right before PUBLISH
      if (dut.o_h0_inflight_busy_o || dut.o_h1_inflight_busy_o) {
        res.quiescent_publish_ok = false;
      }
    }

    if (dut.o_b_h0_wb_valid_o && dut.o_b_h0_wb_from_borrowed_o) {
      res.h0_borrowed_wb_cnt++;
      if (dut.o_b_h0_wb_data_o != expect_borrow_sum) res.borrow_data_ok = false;
    }
    if (dut.o_b_h1_wb_valid_o) {
      res.h1_borrow_wb_cnt++;
    }

    const uint32_t comb_c = dut.o_h0_commit_ctr_o + dut.o_h1_commit_ctr_o;
    if (comb_c != last_commit) {
      last_commit = comb_c;
      last_prog = cyc;
    }
    if (!res.h0_done && mem0.Read(MOSAIC_TOHOST, 8, &t0_tohost) == AccessStatus::kOk &&
        t0_tohost != 0) {
      res.h0_done = (t0_tohost == MOSAIC_TEST_PASS_CODE);
      res.h0_cycles = cyc + 1;
    }
    if (!res.h1_done && mem1.Read(MOSAIC_TOHOST, 8, &t1_tohost) == AccessStatus::kOk &&
        t1_tohost != 0) {
      res.h1_done = (t1_tohost == MOSAIC_TEST_PASS_CODE);
      res.h1_cycles = cyc + 1;
    }
    const bool want0 = (hart_en & 1u) != 0;
    const bool want1 = (hart_en & 2u) != 0;
    if ((!want0 || res.h0_done) && (!want1 || res.h1_done)) {
      res.cycles = cyc + 1;
      break;
    }
    if (cyc - last_prog > kStallLimit) break;
  }

  res.h0_commits = dut.o_h0_commit_ctr_o;
  res.h1_commits = dut.o_h1_commit_ctr_o;
  res.switch_cnt = dut.o_pers_switch_count_o;
  res.owner_gen = dut.o_pers_owner_gen_o;
  res.borrow_issue_cnt = dut.o_b_borrow_issue_count_o;
  mem0.Read(kDataBase, 8, &res.h0_data);
  mem1.Read(kDataBase, 8, &res.h1_data);
  dut.final();
  return res;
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
    uint64_t exp0 = 0, exp1 = 0;
    const auto img0 = BuildThreadProgram(7ull, 40, &exp0);
    const auto img1 = BuildThreadProgram(13ull, 40, &exp1);

    // 1. Solo T0 (PERS_SCALAR)
    const SmtRunResult solo0 = RunSmt(img0, img1, 0x1, false, 0, false);
    const bool solo0_ok = solo0.h0_done && solo0.h0_data == exp0 && solo0.h1_commits == 0;
    reporter.Check(solo0_ok, "solo-t0-scalar: done=" + std::to_string(solo0.h0_done) +
                                 " data=" + mosaic::Hex(solo0.h0_data) + "/" +
                                 mosaic::Hex(exp0) + " h1_commits=" +
                                 std::to_string(solo0.h1_commits));

    // 2. Solo T1 (PERS_SMT with hart_en=2'b10)
    const SmtRunResult solo1 = RunSmt(img0, img1, 0x2, false, 1, false);
    const bool solo1_ok = solo1.h1_done && solo1.h1_data == exp1 && solo1.h0_commits == 0;
    reporter.Check(solo1_ok, "solo-t1-smt-gated: done=" + std::to_string(solo1.h1_done) +
                                 " data=" + mosaic::Hex(solo1.h1_data) + "/" +
                                 mosaic::Hex(exp1) + " h0_commits=" +
                                 std::to_string(solo1.h0_commits));

    // 3. Static 2-Way SMT concurrent execution & aggregate IPC gain
    const SmtRunResult smt_static = RunSmt(img0, img1, 0x3, false, 1, false);
    const double solo0_ipc = solo0.h0_cycles ? double(solo0.h0_commits) / double(solo0.h0_cycles) : 0.0;
    const double agg_ipc = smt_static.cycles
                               ? double(smt_static.h0_commits + smt_static.h1_commits) /
                                     double(smt_static.cycles)
                               : 0.0;
    const bool smt_ok = smt_static.h0_done && smt_static.h1_done &&
                        smt_static.h0_data == exp0 && smt_static.h1_data == exp1 &&
                        (smt_static.cycles < solo0.h0_cycles + solo1.h1_cycles) &&
                        (agg_ipc > solo0_ipc);
    reporter.Check(smt_ok, "static-2way-smt-concurrent: cyc=" +
                               std::to_string(smt_static.cycles) + " solo_sum=" +
                               std::to_string(solo0.h0_cycles + solo1.h1_cycles) +
                               " agg_ipc=" + std::to_string(agg_ipc) + " solo0_ipc=" +
                               std::to_string(solo0_ipc));

    // 4. Adaptive personality switching (SCALAR -> SMT -> BORROW -> SMT) + home-hart borrow WB isolation
    uint64_t exp0_adap = 0, exp1_adap = 0;
    const auto img0_adap = BuildThreadProgram(7ull, 200, &exp0_adap);
    const auto img1_adap = BuildThreadProgram(13ull, 200, &exp1_adap);
    const SmtRunResult adap = RunSmt(img0_adap, img1_adap, 0x3, true, 0, true);
    const bool adap_ok = adap.h0_done && adap.h1_done &&
                         adap.h0_data == exp0_adap && adap.h1_data == exp1_adap &&
                         adap.saw_scalar && adap.saw_smt && adap.saw_borrow &&
                         (adap.switch_cnt >= 2) && (adap.owner_gen >= 3) &&
                         adap.gen_monotonic && adap.quiescent_publish_ok;
    reporter.Check(adap_ok, "adaptive-personality-transitions: modes=" +
                                std::to_string(adap.saw_scalar) + "/" +
                                std::to_string(adap.saw_smt) + "/" +
                                std::to_string(adap.saw_borrow) + " sw=" +
                                std::to_string(adap.switch_cnt) + " gen=" +
                                std::to_string(adap.owner_gen) + " quiet=" +
                                std::to_string(adap.quiescent_publish_ok));

    const bool borrow_ok = (adap.borrow_issue_cnt >= 1) && (adap.h0_borrowed_wb_cnt >= 1) &&
                           (adap.h1_borrow_wb_cnt == 0) && adap.borrow_data_ok;
    reporter.Check(borrow_ok, "borrow-home-wb-isolation: issues=" +
                                  std::to_string(adap.borrow_issue_cnt) + " h0_wb=" +
                                  std::to_string(adap.h0_borrowed_wb_cnt) + " h1_spurious=" +
                                  std::to_string(adap.h1_borrow_wb_cnt) + " data_ok=" +
                                  std::to_string(adap.borrow_data_ok));

    all_ok = solo0_ok && solo1_ok && smt_ok && adap_ok && borrow_ok &&
             (reporter.failures() == 0);
    summary = "profile=" + std::string(MOSAIC_PROFILE_NAME) +
              " solo_cyc=" + std::to_string(solo0.h0_cycles) + "+" +
              std::to_string(solo1.h1_cycles) +
              " smt_cyc=" + std::to_string(smt_static.cycles) +
              " adap_sw=" + std::to_string(adap.switch_cnt) +
              " borrow=" + std::to_string(adap.borrow_issue_cnt);
  } catch (const std::exception& e) {
    reporter.Mismatch("exception", "pass", e.what());
    summary = e.what();
    all_ok = false;
  }

  return reporter.Finish(all_ok ? "PASS" : "FAIL", summary);
}
