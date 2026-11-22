// ============================================================================
// tb_fp_vec_perf.cpp -- CASE=core.fp_vec_throughput
//
// End-to-end throughput & correctness verification on mosaic_core (through
// mosaic_unconv_core_tb) on profiles p2 & p3:
//   1. Sustained ~1.0 FP op/cycle on back-to-back independent FADD.D and
//      FMADD.D chains (verifying exact IEEE-754 double results and differential
//      marginal CPI ~ 1.0 between 32-op and 96-op bursts).
//   2. Parallel widening RVV execution (vwadd.vv, vwmul.vv families 1 and 3,
//      vd != vs1 && vd != vs2) comparing full-lane quota=8 vs serial quota=1,
//      verifying bit-exact widening int32_t results and significant speedup.
//   3. mosaic_vec_rep closed-form vector speedup (unconv_vrep_en_i=1 vs 0)
//      on uniform integer RVV sequences, verifying bit-exact equivalence,
//      o_unconv_vrep_comp_cnt_o > 0, and cycle reduction.
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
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
constexpr uint64_t kOutBase = kRamBase + 0x22000;
constexpr int kImemLatency = 1;
constexpr int kDmemLatency = 6;
constexpr int kResetCycles = 8;
constexpr int kDrainCycles = 96;
constexpr uint64_t kStallCycles = 40000;
constexpr uint64_t kMaxRunCycles = 250000;

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

uint64_t DblBits(double d) {
  uint64_t u = 0;
  std::memcpy(&u, &d, 8);
  return u;
}

class Asm {
 public:
  explicit Asm(uint64_t base) : base_(base) {}

  uint64_t CurPc() const { return base_ + uint64_t(words_.size()) * 4ull; }
  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int(words_.size()) * 4; }

  void PadNopsToOffset(uint64_t off) {
    const bool zero_gap = (words_.size() * 4ull <= 0x1008ull && off >= kEntryOff);
    while (uint64_t(words_.size()) * 4ull < off) Emit(zero_gap ? 0u : 0x00000013u);
  }

  // Scalar I
  void Lui(int rd, uint32_t imm20) { Emit(EncU(imm20, rd, 0x37)); }
  void Auipc(int rd, uint32_t imm20) { Emit(EncU(imm20, rd, 0x17)); }
  void Addi(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 0, rd, 0x13)); }
  void Add(int rd, int rs1, int rs2) { Emit(EncR(0x33, 0, rd, rs1, rs2, 0x00)); }
  void Bne(int rs1, int rs2, int lbl) { bfix_.push_back({int(words_.size()), lbl, rs1, rs2, 1}); Emit(0); }
  void Jal(int rd, int lbl) { jfix_.push_back({int(words_.size()), lbl, rd}); Emit(0); }
  void JalSelf() { Emit(EncJ(0, 0)); }
  void Csrrs(int rd, uint32_t csr, int rs1) {
    Emit(((csr & 0xfffu) << 20) | (uint32_t(rs1) << 15) | (2u << 12) | (uint32_t(rd) << 7) | 0x73u);
  }
  void Sd(int rs2, int rs1, int imm) { Emit(EncS(imm, rs2, rs1, 3, 0x23)); }

  // Enable mstatus.FS=Initial (0x2000) and mstatus.VS=Initial (0x0200)
  void EnableFpVec() {
    Lui(28, 2);           // 0x2000
    Addi(28, 28, 0x200);  // 0x2200
    Csrrs(0, 0x300, 28);
  }

  // Scalar F/D
  void Fld(int fd, int rs1, int imm) { Emit(EncI(imm, rs1, 3, fd, 0x07)); }
  void Fsd(int fs2, int rs1, int imm) { Emit(EncS(imm, fs2, rs1, 3, 0x27)); }
  void FaddD(int fd, int fs1, int fs2, int rm = 0) {
    Emit(EncR(0x53, rm, fd, fs1, fs2, 0x01));
  }
  void FmaddD(int fd, int fs1, int fs2, int fs3, int rm = 0) {
    Emit(0x43u | (uint32_t(fd) << 7) | (uint32_t(rm) << 12) | (uint32_t(fs1) << 15) |
         (uint32_t(fs2) << 20) | (1u << 25) | (uint32_t(fs3) << 27));
  }

  // Vector RVV 1.0
  void Vsetvli(int rd, int rs1, uint32_t vtypei) {
    Emit(((vtypei & 0x7ffu) << 20) | (uint32_t(rs1) << 15) | (7u << 12) |
         (uint32_t(rd) << 7) | 0x57u);
  }
  void Vle16(int vd, int rs1) { Emit((1u << 25) | (uint32_t(rs1) << 15) | (5u << 12) | (uint32_t(vd) << 7) | 0x07u); }
  void Vle32(int vd, int rs1) { Emit((1u << 25) | (uint32_t(rs1) << 15) | (6u << 12) | (uint32_t(vd) << 7) | 0x07u); }
  void Vse32(int vs3, int rs1) { Emit((1u << 25) | (uint32_t(rs1) << 15) | (6u << 12) | (uint32_t(vs3) << 7) | 0x27u); }

  void VaddVv(int vd, int vs2, int vs1) { EmitVec(0x00u, true, vs2, vs1, 0u, vd); }
  void VsubVv(int vd, int vs2, int vs1) { EmitVec(0x02u, true, vs2, vs1, 0u, vd); }
  void VandVv(int vd, int vs2, int vs1) { EmitVec(0x09u, true, vs2, vs1, 0u, vd); }
  void VorVv(int vd, int vs2, int vs1) { EmitVec(0x0au, true, vs2, vs1, 0u, vd); }
  void VxorVv(int vd, int vs2, int vs1) { EmitVec(0x0bu, true, vs2, vs1, 0u, vd); }
  void VwaddVv(int vd, int vs2, int vs1) { EmitVec(0x31u, true, vs2, vs1, 2u, vd); }
  void VwmulVv(int vd, int vs2, int vs1) { EmitVec(0x3bu, true, vs2, vs1, 2u, vd); }

  void LaAbs(int rd, uint64_t target) {
    const int64_t delta = int64_t(target) - int64_t(CurPc());
    const uint32_t lo_u = uint32_t(delta) & 0xfffu;
    const uint32_t hi = uint32_t((delta + 0x800) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Auipc(rd, hi);
    Addi(rd, rd, lo);
  }

  void EmitExit() {
    Addi(5, 0, 1);
    LaAbs(6, MOSAIC_TOHOST);
    Sd(5, 6, 0);
    JalSelf();
  }

  std::vector<uint8_t> Bytes() const {
    std::vector<uint32_t> fixed = words_;
    for (const auto& f : bfix_) {
      fixed[size_t(f.word)] = EncB(labels_.at(f.lbl) - f.word * 4, f.rs2, f.rs1, f.f3);
    }
    for (const auto& f : jfix_) {
      fixed[size_t(f.word)] = EncJ(labels_.at(f.lbl) - f.word * 4, f.rd);
    }
    std::vector<uint8_t> out;
    out.reserve(fixed.size() * 4);
    for (uint32_t w : fixed) {
      for (int i = 0; i < 4; i++) out.push_back(uint8_t((w >> (8 * i)) & 0xffu));
    }
    return out;
  }

 private:
  struct BFix { int word, lbl, rs1, rs2, f3; };
  struct JFix { int word, lbl, rd; };

  void EmitVec(uint32_t f6, bool vm, int vs2, int vs1, uint32_t f3, int vd) {
    Emit(((f6 & 0x3fu) << 26) | ((vm ? 1u : 0u) << 25) | (uint32_t(vs2) << 20) |
         (uint32_t(vs1) << 15) | ((f3 & 0x7u) << 12) | (uint32_t(vd) << 7) | 0x57u);
  }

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

  void Emit(uint32_t w) { words_.push_back(w); }

  uint64_t base_;
  std::vector<uint32_t> words_;
  std::map<int, int> labels_;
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
  void Reset() { inflight_.clear(); ready_.clear(); }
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
      bool ok = true;
      const uint64_t window = ReadWindow(base, &ok);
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

struct RunCfg {
  bool lane_quota_req = false;
  uint8_t lane_quota_val = 8;
  bool unconv_vrep_en = false;
  uint64_t win_lo = 0;
  uint64_t win_hi = 0;
};

struct RunOut {
  bool finished = false;
  uint64_t cycles = 0;
  uint32_t commits = 0;
  uint32_t win_commits = 0;
  uint64_t win_cycles = 0;
  uint32_t vec_macros = 0;
  uint32_t vec_elems = 0;
  uint32_t vrep_comp = 0;
  std::vector<uint8_t> out_bytes;
};

template <typename T>
typename std::enable_if<std::is_integral<T>::value, uint64_t>::type LanePc64(T val, uint32_t lane) {
  return (lane == 0) ? uint64_t(val) : 0ull;
}

template <typename Wide>
typename std::enable_if<!std::is_integral<Wide>::value, uint64_t>::type LanePc64(const Wide& w,
                                                                                 uint32_t lane) {
  return uint64_t(w[lane * 2]) | (uint64_t(w[lane * 2 + 1]) << 32);
}

RunOut RunProg(const std::vector<uint8_t>& image,
               const std::vector<uint8_t>& data_init,
               size_t out_bytes_len,
               const RunCfg& cfg) {
  RunOut res;
  MemoryModel mem;
  mosaic::Image img;
  mosaic::Segment seg;
  seg.vaddr = kRamBase;
  seg.memsz = std::max<size_t>(image.size(), 0x4000u);
  seg.filesz = image.size();
  seg.flags = 7;
  seg.data = image;
  img.segments.push_back(seg);
  img.entry = kRamBase;
  std::string err;
  if (!mem.LoadImage(img, &err)) Fail("LoadImage", err);

  for (size_t i = 0; i < data_init.size(); i++) {
    mem.Write(kDataBase + uint64_t(i), 1, data_init[i]);
  }
  for (size_t i = 0; i < out_bytes_len; i++) {
    mem.Write(kOutBase + uint64_t(i), 1, 0);
  }

  Bus imem(&mem, kImemLatency);
  Bus dmem(&mem, kDmemLatency);
  imem.Reset();
  dmem.Reset();

  Vmosaic_unconv_core_tb dut;
  mosaic::BusResetGate gate;
  uint64_t mtime = 0;
  uint64_t cyc_cur = 0;
  uint64_t win_first = 0, win_last = 0;
  bool win_seen = false;

  auto tick = [&](bool rst_hi) {
    dut.rst = rst_hi ? 1 : 0;
    dut.fab_dyn_i = 0;
    dut.fab_sched_mode_i = 0;
    dut.cache_en_i = 0;
    dut.loc_llb_en_i = 0;
    dut.loc_pf_en_i = 0;
    dut.loc_pf_conf_thresh_i = 0;
    dut.loc_snoop_all_i = 0;
    dut.lane_quota_req_i = cfg.lane_quota_req ? 1 : 0;
    dut.lane_quota_val_i = cfg.lane_quota_val;
    dut.vec_coalesce_dis_i = 0;
    dut.unconv_lt_en_i = 0;
    dut.unconv_mpp_en_i = 0;
    dut.unconv_shadow_en_i = 0;
    dut.unconv_vrep_en_i = cfg.unconv_vrep_en ? 1 : 0;
    dut.unconv_bctrl_en_i = 0;
    dut.unconv_spec_off_i = 1;
    dut.fe_bpu_en_i = 1;
    dut.fe_fast_fetch_en_i = 1;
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

    dut.eval();
    if (!rst_hi && cfg.win_hi > cfg.win_lo) {
      for (uint32_t lane = 0; lane < MOSAIC_CFG_RETIRE_WIDTH; lane++) {
        if ((dut.ev_valid_o >> lane) & 1u) {
          const uint64_t pc = LanePc64(dut.ev_pc_o, lane);
          if (pc >= cfg.win_lo && pc < cfg.win_hi) {
            ++res.win_commits;
            if (!win_seen) {
              win_seen = true;
              win_first = cyc_cur;
            }
            win_last = cyc_cur;
          }
        }
      }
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
    cyc_cur = cyc;
    tick(false);
    if (dut.o_commit_ctr_o != prev_commit) {
      prev_commit = dut.o_commit_ctr_o;
      last_progress = cyc;
    }
    if (mem.Read(MOSAIC_TOHOST, 8, &tohost_val) == AccessStatus::kOk && tohost_val != 0) {
      res.finished = true;
      res.cycles = cyc + 1;
      res.commits = dut.o_commit_ctr_o;
      break;
    }
    if (cyc - last_progress > kStallCycles) break;
  }

  for (int d = 0; d < kDrainCycles; d++) tick(false);

  if (res.commits == 0) res.commits = dut.o_commit_ctr_o;
  if (win_seen) res.win_cycles = win_last - win_first + 1;
  res.vec_macros = dut.o_vec_macro_ctr_o;
  res.vec_elems = dut.o_vec_elem_ctr_o;
  res.vrep_comp = dut.o_unconv_vrep_comp_cnt_o;
  res.out_bytes.resize(out_bytes_len, 0);
  for (size_t i = 0; i < out_bytes_len; i++) {
    uint64_t b = 0;
    mem.Read(kOutBase + uint64_t(i), 1, &b);
    res.out_bytes[i] = uint8_t(b & 0xffu);
  }
  dut.final();
  if (tohost_val != MOSAIC_TEST_PASS_CODE) res.finished = false;
  return res;
}

std::vector<uint8_t> BuildFpBurst(int ops_per_iter, bool use_fma, std::vector<uint8_t>* data_init,
                                  std::array<uint64_t, 8>* expected_out,
                                  uint64_t* win_lo, uint64_t* win_hi) {
  static constexpr double kIn[4] = {1.5, 2.25, 0.375, -1.125};
  static constexpr int kIters = 20;
  data_init->assign(64, 0);
  for (int i = 0; i < 4; i++) {
    uint64_t bits = DblBits(kIn[i]);
    std::memcpy(data_init->data() + i * 8, &bits, 8);
  }

  Asm a(kRamBase);
  const int entry = a.NewLabel();
  const int loop = a.NewLabel();
  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);
  a.EnableFpVec();

  a.LaAbs(10, kDataBase);
  a.LaAbs(11, kOutBase);
  a.Fld(1, 10, 0);   // f1 = 1.5
  a.Fld(2, 10, 8);   // f2 = 2.25
  a.Fld(3, 10, 16);  // f3 = 0.375
  a.Fld(4, 10, 24);  // f4 = -1.125
  std::array<double, 8> model{};
  for (int k = 0; k < 8; k++) {
    a.Fld(8 + k, 10, 0);
    model[size_t(k)] = kIn[0];
  }
  a.Addi(12, 0, kIters);

  // Align loop body to a single 64B fetch line (up to 12 ops + addi + bne = 56B)
  const uint64_t cur_off = a.CurPc() - kRamBase;
  const uint64_t aligned_off = (cur_off + 63ull) & ~63ull;
  a.PadNopsToOffset(aligned_off);
  *win_lo = a.CurPc();
  a.Bind(loop);

  for (int i = 0; i < ops_per_iter; i++) {
    const int d = 8 + i;  // f8..f19 distinct destination per op in body
    // Distinct PRF banks per operand (three consecutive allocated tags mod 4)
    const int s1 = 1 + (i & 3);
    const int s2 = 1 + ((i + 1) & 3);
    const int s3 = 1 + ((i + 2) & 3);
    if (use_fma) {
      a.FmaddD(d, s1, s2, s3);
      if (i < 8) model[size_t(i)] = kIn[s1 - 1] * kIn[s2 - 1] + kIn[s3 - 1];
    } else {
      a.FaddD(d, s1, s2);
      if (i < 8) model[size_t(i)] = kIn[s1 - 1] + kIn[s2 - 1];
    }
  }
  a.Addi(12, 12, -1);
  a.Bne(12, 0, loop);
  *win_hi = a.CurPc();

  for (int k = 0; k < 8; k++) {
    a.Fsd(8 + k, 11, k * 8);
    (*expected_out)[size_t(k)] = DblBits(model[size_t(k)]);
  }
  a.EmitExit();
  return a.Bytes();
}

std::vector<uint8_t> BuildWideningProgram(std::vector<uint8_t>* data_init,
                                          std::array<int32_t, 16>* expected_i32) {
  // Four 8-element int16 arrays at kDataBase + {0, 16, 32, 48}
  std::array<int16_t, 8> a0{}, b0{}, c0{}, d0{};
  for (int i = 0; i < 8; i++) {
    a0[size_t(i)] = int16_t(100 + i * 17);
    b0[size_t(i)] = int16_t(-50 + i * 9);
    c0[size_t(i)] = int16_t(20 + i * 5);
    d0[size_t(i)] = int16_t((i & 1) ? -(3 + i) : (7 + i));
  }
  data_init->assign(64, 0);
  std::memcpy(data_init->data() + 0, a0.data(), 16);
  std::memcpy(data_init->data() + 16, b0.data(), 16);
  std::memcpy(data_init->data() + 32, c0.data(), 16);
  std::memcpy(data_init->data() + 48, d0.data(), 16);

  for (int i = 0; i < 8; i++) {
    (*expected_i32)[size_t(i)] = int32_t(b0[size_t(i)]) + int32_t(a0[size_t(i)]);
    (*expected_i32)[size_t(8 + i)] = int32_t(d0[size_t(i)]) * int32_t(c0[size_t(i)]);
  }

  Asm a(kRamBase);
  const int entry = a.NewLabel();
  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);
  a.EnableFpVec();

  a.LaAbs(10, kDataBase);
  a.LaAbs(11, kOutBase);

  // e16, m1, ta, ma -> vl = 8 elements at VLEN=128
  a.Vsetvli(5, 0, 0xC8u);
  a.Vle16(1, 10);
  a.Addi(12, 10, 16);
  a.Vle16(2, 12);
  a.Addi(12, 10, 32);
  a.Vle16(6, 12);
  a.Addi(12, 10, 48);
  a.Vle16(7, 12);

  // Execute 12 independent parallel widening ops (vd != vs1 && vd != vs2)
  for (int r = 0; r < 6; r++) {
    a.VwaddVv(4, 2, 1);   // v4:v5 = se16(v2) + se16(v1)
    a.VwmulVv(8, 7, 6);   // v8:v9 = se16(v7) * se16(v6)
  }

  // Switch to e32, m2, ta, ma -> vl = 8 elements to store v4:v5 and v8:v9 (32B each)
  a.Vsetvli(5, 0, 0xD1u);
  a.Vse32(4, 11);
  a.Addi(11, 11, 32);
  a.Vse32(8, 11);
  a.EmitExit();
  return a.Bytes();
}

std::vector<uint8_t> BuildVrepProgram(std::vector<uint8_t>* data_init,
                                      std::array<uint32_t, 8>* expected_u32) {
  // Two uniform 4 x uint32_t inputs and two outputs at kOutBase
  data_init->assign(32, 0);
  const uint32_t u0 = 0x00001234u;
  const uint32_t u1 = 0x00000555u;
  for (int i = 0; i < 4; i++) {
    std::memcpy(data_init->data() + i * 4, &u0, 4);
    std::memcpy(data_init->data() + 16 + i * 4, &u1, 4);
  }
  const uint32_t v3 = u0 + u1;
  const uint32_t v4 = v3 ^ u0;
  const uint32_t v5 = v4 - u1;
  const uint32_t v6 = v5 & 0x0000ffffu;
  for (int i = 0; i < 4; i++) {
    (*expected_u32)[size_t(i)] = v5;
    (*expected_u32)[size_t(4 + i)] = v6;
  }

  Asm a(kRamBase);
  const int entry = a.NewLabel();
  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);
  a.EnableFpVec();

  a.LaAbs(10, kDataBase);
  a.LaAbs(11, kOutBase);

  // e32, m1, ta, ma -> vl = 4
  a.Vsetvli(5, 0, 0xD0u);
  a.Vle32(1, 10);
  a.Addi(12, 10, 16);
  a.Vle32(2, 12);
  a.VxorVv(7, 1, 1);  // zero v7
  a.VsubVv(7, 1, 2);  // extra uniform chain

  // 16 uniform LMUL=1 ops to amortize loop/setup
  for (int rep = 0; rep < 4; rep++) {
    a.VaddVv(3, 1, 2);
    a.VxorVv(4, 3, 1);
    a.VsubVv(5, 4, 2);
    a.VandVv(6, 5, 5);
  }
  a.Vse32(5, 11);
  a.Addi(11, 11, 16);
  a.Vse32(6, 11);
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
    RunCfg fast_cfg;
    fast_cfg.lane_quota_req = false;
    fast_cfg.lane_quota_val = 8;
    fast_cfg.unconv_vrep_en = false;

    // ---- 1. Back-to-back 1.0 FP/cycle FADD.D & FMADD.D (20 iters * (12 - 4) = 160 ops delta)
    std::vector<uint8_t> d4, d12;
    std::array<uint64_t, 8> exp_fadd4{}, exp_fadd12{};
    RunCfg fcfg4 = fast_cfg, fcfg12 = fast_cfg;
    const auto p_fadd4 = BuildFpBurst(4, false, &d4, &exp_fadd4, &fcfg4.win_lo, &fcfg4.win_hi);
    const auto p_fadd12 = BuildFpBurst(12, false, &d12, &exp_fadd12, &fcfg12.win_lo, &fcfg12.win_hi);
    const RunOut r_fadd4 = RunProg(p_fadd4, d4, 64, fcfg4);
    const RunOut r_fadd12 = RunProg(p_fadd12, d12, 64, fcfg12);
    bool fadd_bits_ok = r_fadd4.finished && r_fadd12.finished;
    for (int i = 0; i < 8 && fadd_bits_ok; i++) {
      uint64_t got4 = 0, got12 = 0;
      std::memcpy(&got4, r_fadd4.out_bytes.data() + i * 8, 8);
      std::memcpy(&got12, r_fadd12.out_bytes.data() + i * 8, 8);
      if (got4 != exp_fadd4[size_t(i)] || got12 != exp_fadd12[size_t(i)]) fadd_bits_ok = false;
    }
    const int64_t fadd_cmts = int64_t(r_fadd12.win_commits) - int64_t(r_fadd4.win_commits);
    const int64_t fadd_delta = int64_t(r_fadd12.win_cycles) - int64_t(r_fadd4.win_cycles);
    const bool fadd_rate_ok = fadd_bits_ok && (fadd_cmts == 160) &&
                              (fadd_delta >= 120) && (fadd_delta <= 185);
    reporter.Check(fadd_rate_ok, "fp-fadd-1op-per-cyc: delta(160ops)=" +
                                     std::to_string(fadd_delta) + " cycles cmt_delta=" +
                                     std::to_string(fadd_cmts) + " (bits_ok=" +
                                     std::to_string(fadd_bits_ok) + ")");

    std::vector<uint8_t> m4, m12;
    std::array<uint64_t, 8> exp_fma4{}, exp_fma12{};
    RunCfg mcfg4 = fast_cfg, mcfg12 = fast_cfg;
    const auto p_fma4 = BuildFpBurst(4, true, &m4, &exp_fma4, &mcfg4.win_lo, &mcfg4.win_hi);
    const auto p_fma12 = BuildFpBurst(12, true, &m12, &exp_fma12, &mcfg12.win_lo, &mcfg12.win_hi);
    const RunOut r_fma4 = RunProg(p_fma4, m4, 64, mcfg4);
    const RunOut r_fma12 = RunProg(p_fma12, m12, 64, mcfg12);
    bool fma_bits_ok = r_fma4.finished && r_fma12.finished;
    for (int i = 0; i < 8 && fma_bits_ok; i++) {
      uint64_t got4 = 0, got12 = 0;
      std::memcpy(&got4, r_fma4.out_bytes.data() + i * 8, 8);
      std::memcpy(&got12, r_fma12.out_bytes.data() + i * 8, 8);
      if (got4 != exp_fma4[size_t(i)] || got12 != exp_fma12[size_t(i)]) fma_bits_ok = false;
    }
    const int64_t fma_cmts = int64_t(r_fma12.win_commits) - int64_t(r_fma4.win_commits);
    const int64_t fma_delta = int64_t(r_fma12.win_cycles) - int64_t(r_fma4.win_cycles);
    const bool fma_rate_ok = fma_bits_ok && (fma_cmts == 160) &&
                             (fma_delta >= 120) && (fma_delta <= 185);
    reporter.Check(fma_rate_ok, "fp-fmadd-1op-per-cyc: delta(160ops)=" +
                                    std::to_string(fma_delta) + " cycles cmt_delta=" +
                                    std::to_string(fma_cmts) + " (bits_ok=" +
                                    std::to_string(fma_bits_ok) + ")");

    // ---- 2. Parallel widening RVV (vwadd.vv, vwmul.vv)
    std::vector<uint8_t> wdata;
    std::array<int32_t, 16> wexp{};
    const auto wp = BuildWideningProgram(&wdata, &wexp);
    RunCfg q1_cfg = fast_cfg;
    q1_cfg.lane_quota_req = true;
    q1_cfg.lane_quota_val = 1;
    RunCfg q8_cfg = fast_cfg;
    q8_cfg.lane_quota_req = true;
    q8_cfg.lane_quota_val = 8;
    const RunOut w_q1 = RunProg(wp, wdata, 64, q1_cfg);
    const RunOut w_q8 = RunProg(wp, wdata, 64, q8_cfg);
    bool wide_bits_ok = w_q1.finished && w_q8.finished && w_q8.vec_macros >= 12;
    for (int i = 0; i < 16 && wide_bits_ok; i++) {
      int32_t g1 = 0, g8 = 0;
      std::memcpy(&g1, w_q1.out_bytes.data() + i * 4, 4);
      std::memcpy(&g8, w_q8.out_bytes.data() + i * 4, 4);
      if (g1 != wexp[size_t(i)] || g8 != wexp[size_t(i)]) wide_bits_ok = false;
    }
    const bool wide_speed_ok = wide_bits_ok && (w_q8.cycles < w_q1.cycles);
    reporter.Check(wide_speed_ok, "rvv-parallel-widen: q8_cycles=" +
                                      std::to_string(w_q8.cycles) + " q1_cycles=" +
                                      std::to_string(w_q1.cycles) + " macros=" +
                                      std::to_string(w_q8.vec_macros));

    // ---- 3. mosaic_vec_rep closed-form speedup
    std::vector<uint8_t> vdata;
    std::array<uint32_t, 8> vexp{};
    const auto vp = BuildVrepProgram(&vdata, &vexp);
    RunCfg vrep_off_cfg = fast_cfg;
    vrep_off_cfg.unconv_vrep_en = false;
    RunCfg vrep_on_cfg = fast_cfg;
    vrep_on_cfg.unconv_vrep_en = true;
    const RunOut r_voff = RunProg(vp, vdata, 32, vrep_off_cfg);
    const RunOut r_von = RunProg(vp, vdata, 32, vrep_on_cfg);
    bool vrep_bits_ok = r_voff.finished && r_von.finished && (r_von.vrep_comp > 0);
    for (int i = 0; i < 8 && vrep_bits_ok; i++) {
      uint32_t g0 = 0, g1 = 0;
      std::memcpy(&g0, r_voff.out_bytes.data() + i * 4, 4);
      std::memcpy(&g1, r_von.out_bytes.data() + i * 4, 4);
      if (g0 != vexp[size_t(i)] || g1 != vexp[size_t(i)]) vrep_bits_ok = false;
    }
    const bool vrep_speed_ok = vrep_bits_ok && (r_von.cycles < r_voff.cycles);
    reporter.Check(vrep_speed_ok, "rvv-vrep-speedup: on_cycles=" +
                                      std::to_string(r_von.cycles) + " off_cycles=" +
                                      std::to_string(r_voff.cycles) + " comp=" +
                                      std::to_string(r_von.vrep_comp));

    all_ok = fadd_rate_ok && fma_rate_ok && wide_speed_ok && vrep_speed_ok &&
             (reporter.failures() == 0);
    summary = "fadd_delta=" + std::to_string(fadd_delta) +
              " fma_delta=" + std::to_string(fma_delta) +
              " wide_q8/q1=" + std::to_string(w_q8.cycles) + "/" + std::to_string(w_q1.cycles) +
              " vrep_on/off=" + std::to_string(r_von.cycles) + "/" + std::to_string(r_voff.cycles) +
              " vrep_comp=" + std::to_string(r_von.vrep_comp);
  } catch (const std::exception& e) {
    reporter.Mismatch("exception", "pass", e.what());
    summary = e.what();
    all_ok = false;
  }

  return reporter.Finish(all_ok ? "PASS" : "FAIL", summary);
}
