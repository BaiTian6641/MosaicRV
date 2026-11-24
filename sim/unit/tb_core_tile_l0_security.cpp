// ============================================================================
// tb_core_tile_l0_security.cpp -- CASE=core.tile_l0_security_spec (task V-076)
//
// Full-core Wave 7 Phase 7A security & coherence verification for the per-thread
// 1-line-per-4KiB-page L0 (LPP-L0) integrated into `mosaic_core`:
//   1. Multi-page LPP-L0 hits across distinct 4KiB pages + same-page second-line
//      replacement returning exact architectural data (never stale page data)
//   2. Live external write snoop (`ext_write_valid_i`) invalidating BOTH L1D
//      and LPP-L0 under `cache_en_i=MOSAIC_RAM_CACHEABLE, unconv_mpp_en_i=1, unconv_spec_off_i=0`
//   3. Trap (`ECALL`) + `MRET` + `FENCE` + `FENCE.I` context-boundary LPP-L0 drain
//   4. Branch-mispredict wrong-path load isolation (no architectural or L0 leak)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <functional>
#include <map>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <vector>

#include "Vmosaic_unconv_core_tb.h"

#include "bus_reset_gate.h"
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
constexpr uint64_t kMaxCycles = 200000;
constexpr uint64_t kStallCycles = 40000;

template <typename T>
typename std::enable_if<std::is_integral<T>::value, uint64_t>::type Lane64(
    T val, uint32_t lane) {
  return (lane == 0) ? uint64_t(val) : 0ull;
}

template <typename Wide>
typename std::enable_if<!std::is_integral<Wide>::value, uint64_t>::type Lane64(
    const Wide& wide, uint32_t lane) {
  return uint64_t(wide[lane * 2]) | (uint64_t(wide[lane * 2 + 1]) << 32);
}

class Asm {
 public:
  explicit Asm(uint64_t base) : base_(base) {}
  uint64_t CurPc() const { return base_ + uint64_t(code_.size()) * 4ull; }
  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int(code_.size()) * 4; }
  void PadNopsToOffset(uint64_t off) {
    while (uint64_t(code_.size()) * 4ull < off) Addi(0, 0, 0);
  }

  void Add(int rd, int rs1, int rs2) { Emit(EncR(0x33, 0, rd, rs1, rs2, 0x00)); }
  void Xor(int rd, int rs1, int rs2) { Emit(EncR(0x33, 4, rd, rs1, rs2, 0x00)); }
  void Addi(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 0, rd, 0x13)); }
  void Lui(int rd, uint32_t imm20) { Emit(((imm20 & 0xfffffu) << 12) | (uint32_t(rd) << 7) | 0x37u); }
  void Ld(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 3, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm) { Emit(EncS(imm, rs2, rs1, 3, 0x23)); }
  void Beq(int rs1, int rs2, int lbl) { bfix_.push_back({int(code_.size()), lbl, rs1, rs2, 0}); Emit(0); }
  void Bne(int rs1, int rs2, int lbl) { bfix_.push_back({int(code_.size()), lbl, rs1, rs2, 1}); Emit(0); }
  void Jal(int rd, int lbl) { jfix_.push_back({int(code_.size()), lbl, rd}); Emit(0); }
  void JalSelf() { Emit(EncJ(0, 0)); }
  void Fence() { Emit(0x0ff0000fu); }
  void FenceI() { Emit(0x0000100fu); }
  void Ecall() { Emit(0x00000073u); }
  void Mret() { Emit(0x30200073u); }
  void Csrrw(int rd, uint32_t csr, int rs1) {
    Emit(((csr & 0xfffu) << 20) | (uint32_t(rs1) << 15) | (1u << 12) | (uint32_t(rd) << 7) | 0x73u);
  }
  void Csrrs(int rd, uint32_t csr, int rs1) {
    Emit(((csr & 0xfffu) << 20) | (uint32_t(rs1) << 15) | (2u << 12) | (uint32_t(rd) << 7) | 0x73u);
  }
  void LaAbs(int rd, uint64_t target) {
    const int64_t delta = int64_t(target) - int64_t(CurPc());
    const uint32_t lo_u = uint32_t(delta) & 0xfffu;
    const uint32_t hi = uint32_t((delta + 0x800) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Emit((hi << 12) | (uint32_t(rd) << 7) | 0x17u);
    Emit(EncI(lo, rd, 0, rd, 0x13));
  }
  void Li64Sign32(int rd, int64_t val) {
    const uint32_t lo_u = uint32_t(val) & 0xfffu;
    const uint32_t hi = uint32_t((val + 0x800LL) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Lui(rd, hi);
    Addi(rd, rd, lo);
  }

  std::vector<uint8_t> Bytes() const {
    std::vector<uint32_t> fixed = code_;
    for (const auto& f : bfix_) {
      fixed[size_t(f.word)] = EncB(labels_.at(f.label) - f.word * 4, f.rs2, f.rs1, f.f3);
    }
    for (const auto& f : jfix_) {
      fixed[size_t(f.word)] = EncJ(labels_.at(f.label) - f.word * 4, f.rd);
    }
    std::vector<uint8_t> out;
    out.reserve(fixed.size() * 4);
    for (uint32_t w : fixed) {
      for (int b = 0; b < 4; ++b) out.push_back(uint8_t((w >> (8 * b)) & 0xffu));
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
  void Reset() { inflight_.clear(); ready_.clear(); }
  bool HasRsp() const { return !ready_.empty(); }
  const Rsp& Current() const { return ready_.front(); }
  void Accept(const Req& r) { inflight_.push_back({Perform(r), latency_}); }
  void Pop() { ready_.pop_front(); }
  void Advance() {
    for (size_t i = 0; i < inflight_.size();) {
      if (--inflight_[i].left <= 0) {
        ready_.push_back(inflight_[i].rsp);
        inflight_.erase(inflight_.begin() + long(i));
      } else {
        ++i;
      }
    }
  }

 private:
  struct Entry { Rsp rsp; int left = 0; };
  uint64_t ReadWindow(uint64_t base, bool* ok) {
    uint64_t v = 0;
    for (unsigned idx = 0; idx < 8; ++idx) {
      uint64_t b = 0;
      if (mem_->Read(base + idx, 1, &b) != AccessStatus::kOk) { *ok = false; return 0; }
      v |= (b & 0xffull) << (8 * idx);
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
      for (unsigned idx = 0; idx < nbytes; ++idx) {
        uint64_t b = 0;
        if (mem_->Read(r.addr + idx, 1, &b) != AccessStatus::kOk) { resp.fault = true; return resp; }
        v |= (byte_t(b) & 0xffull) << (8 * idx);
      }
      resp.rdata = v;
      resp.len = ((v & 3u) == 3u) ? 4u : 2u;
      return resp;
    }
    const uint64_t base = r.addr & ~7ull;
    bool ok = true;
    if (r.we) {
      uint64_t win = ReadWindow(base, &ok);
      if (!ok) { resp.fault = true; return resp; }
      for (unsigned idx = 0; idx < 8; ++idx) {
        if ((r.wstrb & (1u << idx)) != 0u) {
          win = (win & ~(0xffull << (8 * idx))) | (((r.wdata >> (8 * idx)) & 0xffull) << (8 * idx));
        }
      }
      const AccessStatus st = mem_->Write(base, 8, win);
      resp.fault = (st != AccessStatus::kOk && st != AccessStatus::kDeviceError);
      return resp;
    }
    resp.rdata = ReadWindow(base, &ok);
    resp.fault = !ok;
    return resp;
  }
  static uint64_t byte_t(uint64_t b) { return b; }
  MemoryModel* mem_;
  int latency_;
  std::deque<Entry> inflight_;
  std::deque<Rsp> ready_;
};

struct RunOut {
  bool ok = false;
  uint64_t result = 0;
  uint32_t l0_hit = 0;
  uint32_t l0_inv = 0;
  uint64_t lq_mismatch = 0;
  uint64_t squash_nc = 0;
  uint64_t squash_under = 0;
  uint64_t journal_ovf = 0;
};

void Put64(std::vector<uint8_t>* img, uint64_t addr, uint64_t val) {
  const size_t off = size_t(addr - kRamBase);
  if (img->size() < off + 8) img->resize(off + 8, 0);
  for (int b = 0; b < 8; ++b) (*img)[off + size_t(b)] = uint8_t((val >> (8 * b)) & 0xffu);
}

void EmitTohostDone(Asm* a, int val_reg) {
  a->Fence();
  a->FenceI();
  a->Addi(val_reg, 0, 1);
  a->LaAbs(6, MOSAIC_TOHOST);
  a->Sd(val_reg, 6, 0);
  a->Fence();
  a->FenceI();
  a->JalSelf();
}

RunOut RunProg(Vmosaic_unconv_core_tb* dut,
               const std::vector<uint8_t>& image,
               uint64_t result_addr,
               const std::function<bool(MemoryModel*, uint64_t, uint64_t*)>& on_store = nullptr) {
  MemoryModel mem;
  mosaic::Image img;
  mosaic::Segment seg;
  seg.vaddr = kRamBase;
  seg.memsz = image.size();
  seg.filesz = image.size();
  seg.flags = 7;
  seg.data = image;
  img.segments.push_back(seg);
  img.entry = kRamBase;
  std::string err;
  if (!mem.LoadImage(img, &err)) {
    throw std::runtime_error("LoadImage failed: " + err);
  }
  Bus imem(&mem, kImemLatency), dmem(&mem, kDmemLatency);
  mosaic::BusResetGate reset_gate;
  RunOut out;

  bool pending_snoop = false;
  uint64_t pending_snoop_addr = 0;
  uint8_t pending_snoop_bytes = 0;

  auto DriveStatic = [&](bool rst) {
    dut->rst = rst ? 1 : 0;
    dut->fab_dyn_i = 0;
    dut->fab_sched_mode_i = 0;
    dut->cache_en_i = MOSAIC_RAM_CACHEABLE;
    dut->loc_llb_en_i = 0;
    dut->loc_pf_en_i = 0;
    dut->loc_pf_conf_thresh_i = 1;
    dut->loc_snoop_all_i = 0;
    dut->lane_quota_req_i = 0;
    dut->lane_quota_val_i = 0;
    dut->vec_coalesce_dis_i = 0;
    dut->unconv_lt_en_i = 0;
    dut->unconv_mpp_en_i = 1;  // Enables LPP-L0 + MPP
    dut->unconv_shadow_en_i = 0;
    dut->unconv_vrep_en_i = 0;
    dut->unconv_bctrl_en_i = 0;
    dut->unconv_spec_off_i = 0;
    dut->fe_bpu_en_i = 1;
    dut->fe_fast_fetch_en_i = 1;
    dut->irq_soft_i = 0;
    dut->irq_timer_i = 0;
    dut->irq_ext_i = 0;
    dut->mtime_i = 0;
    dut->ext_write_valid_i = pending_snoop ? 1 : 0;
    dut->ext_write_addr_i = pending_snoop_addr;
    dut->ext_write_bytes_i = pending_snoop_bytes;
  };

  for (int i = 0; i < kResetCycles; ++i) {
    DriveStatic(true);
    dut->imem_req_ready_i = 1;
    dut->imem_rsp_valid_i = 0;
    dut->dmem_req_ready_i = 1;
    dut->dmem_rsp_valid_i = 0;
    dut->clk = 0;
    dut->eval();
    dut->clk = 1;
    dut->eval();
    dut->clk = 0;
    dut->eval();
  }

  uint32_t last_cmt = 0;
  uint64_t last_prog = 0;
  bool seen_tohost = false;
  int drain = kDrainCycles;

  for (uint64_t cyc = 0; cyc < kMaxCycles; ++cyc) {
    DriveStatic(false);
    dut->imem_req_ready_i = 1;
    if (imem.HasRsp()) {
      const Rsp& r = imem.Current();
      dut->imem_rsp_valid_i = 1;
      dut->imem_rsp_rdata_i = r.rdata;
      dut->imem_rsp_fault_i = r.fault ? 1 : 0;
      dut->imem_rsp_id_i = r.id;
      dut->imem_rsp_epoch_i = r.epoch;
      dut->imem_rsp_len_i = r.len;
    } else {
      dut->imem_rsp_valid_i = 0;
      dut->imem_rsp_rdata_i = 0;
      dut->imem_rsp_fault_i = 0;
      dut->imem_rsp_id_i = 0;
      dut->imem_rsp_epoch_i = 0;
      dut->imem_rsp_len_i = 0;
    }

    dut->dmem_req_ready_i = 1;
    if (dmem.HasRsp()) {
      const Rsp& r = dmem.Current();
      dut->dmem_rsp_valid_i = 1;
      dut->dmem_rsp_rdata_i = r.rdata;
      dut->dmem_rsp_fault_i = r.fault ? 1 : 0;
    } else {
      dut->dmem_rsp_valid_i = 0;
      dut->dmem_rsp_rdata_i = 0;
      dut->dmem_rsp_fault_i = 0;
    }

    dut->eval();
    pending_snoop = false;

    if (dut->o_mem_lq_query_mismatch_o != 0) ++out.lq_mismatch;
    if (dut->o_squash_nc_o != 0) ++out.squash_nc;
    if (dut->o_squash_under_o != 0) ++out.squash_under;
    if (dut->o_journal_ovf_o != 0) ++out.journal_ovf;
    if (dut->o_commit_ctr_o != last_cmt) {
      last_cmt = dut->o_commit_ctr_o;
      last_prog = cyc;
    }

    // Check retire store events for testbench snoop injection callback
    if (on_store) {
      const uint32_t valid = uint32_t(dut->ev_valid_o);
      const uint32_t st = uint32_t(dut->ev_store_o);
      for (uint32_t lane = 0; lane < 4; ++lane) {
        if (((valid >> lane) & 1u) != 0u && ((st >> lane) & 1u) != 0u) {
          const uint64_t sa = Lane64(dut->ev_store_addr_o, lane);
          uint64_t sn_addr = 0;
          if (on_store(&mem, sa, &sn_addr)) {
            pending_snoop = true;
            pending_snoop_addr = sn_addr;
            pending_snoop_bytes = 8;
          }
        }
      }
    }

    if (reset_gate.MayAccept(false, dut->imem_req_valid_o != 0 && dut->imem_req_ready_i != 0)) {
      imem.Accept({false, dut->imem_req_addr_o, dut->imem_req_size_o, 0, 0, true,
                   dut->imem_req_id_o, dut->imem_req_epoch_o});
    }
    if (reset_gate.MayDeliver(false) && dut->imem_rsp_valid_i != 0 && dut->imem_rsp_ready_o != 0) {
      imem.Pop();
    }
    imem.Advance();

    if (reset_gate.MayAccept(false, dut->dmem_req_valid_o != 0 && dut->dmem_req_ready_i != 0)) {
      dmem.Accept({dut->dmem_req_we_o != 0, dut->dmem_req_addr_o, dut->dmem_req_size_o,
                   dut->dmem_req_wdata_o, uint8_t(dut->dmem_req_wstrb_o), false, 0, 0});
    }
    if (reset_gate.MayDeliver(false) && dut->dmem_rsp_valid_i != 0 && dut->dmem_rsp_ready_o != 0) {
      dmem.Pop();
    }
    dmem.Advance();

    dut->clk = 0;
    dut->eval();
    dut->clk = 1;
    dut->eval();
    dut->clk = 0;
    dut->eval();

    if (mem.finished()) {
      seen_tohost = true;
      out.ok = mem.passed();
    }
    if (seen_tohost && --drain <= 0) break;
    if (!seen_tohost && (cyc - last_prog) > kStallCycles) break;
  }

  uint64_t rlo = 0;
  mem.Read(result_addr, 8, &rlo);
  out.result = rlo;
  out.l0_hit = dut->o_unconv_l0_hit_cnt_o;
  out.l0_inv = dut->o_unconv_l0_inv_cnt_o;
  return out;
}

}  // namespace

int main(int argc, char** argv) {
  Options options;
  std::string err;
  if (!Options::Parse(argc, argv, &options, &err)) {
    std::fprintf(stderr, "usage: %s --case <id> ...\n%s\n", argv[0], err.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  Reporter rep(options, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_unconv_core_tb dut;

  // -------------------------------------------------------------------------
  // 1. Multi-page LPP-L0 hits + same-page second-line replacement correctness
  // -------------------------------------------------------------------------
  {
    Asm a(kRamBase);
    const int entry = a.NewLabel(), l1 = a.NewLabel(), l2 = a.NewLabel(), l3 = a.NewLabel();
    a.Jal(0, entry);
    a.PadNopsToOffset(kEntryOff);
    a.Bind(entry);

    a.LaAbs(10, kDataBase + 0x0000);  // page 0, line 0x000
    a.LaAbs(11, kDataBase + 0x0400);  // page 0, line 0x400 (SAME 4KiB page)
    a.LaAbs(12, kDataBase + 0x1000);  // page 1
    a.LaAbs(13, kDataBase + 0x2000);  // page 2
    a.LaAbs(14, kDataBase + 0x5000);  // result

    a.Li64Sign32(20, 0x11112222);
    a.Li64Sign32(21, 0x33334444);
    a.Li64Sign32(22, 0x55556666);
    a.Li64Sign32(23, 0x77778888);
    a.Sd(20, 10, 0);
    a.Sd(21, 11, 0);
    a.Sd(22, 12, 0);
    a.Sd(23, 13, 0);
    a.Fence();

    a.Addi(15, 0, 0);  // checksum
    a.Addi(5, 0, 16);
    a.Bind(l1);
    a.Ld(6, 12, 0);
    a.Ld(7, 13, 0);
    a.Add(15, 15, 6);
    a.Xor(15, 15, 7);
    a.Addi(5, 5, -1);
    a.Bne(5, 0, l1);

    // Warm page 0 line 0x000 in LPP-L0, then replace with same-page line 0x400, then re-read 0x000
    a.Addi(5, 0, 32);
    a.Bind(l2);
    a.Ld(6, 10, 0);
    a.Add(15, 15, 6);
    a.Addi(5, 5, -1);
    a.Bne(5, 0, l2);

    a.Addi(5, 0, 32);
    a.Bind(l3);
    a.Ld(7, 11, 0);
    a.Add(15, 15, 7);
    a.Addi(5, 5, -1);
    a.Bne(5, 0, l3);

    a.Ld(6, 10, 0);
    a.Add(15, 15, 6);
    a.Sd(15, 14, 0);
    EmitTohostDone(&a, 5);

    std::vector<uint8_t> img = a.Bytes();
    img.resize(size_t(kDataBase - kRamBase) + 0x5040, 0);
    const RunOut r = RunProg(&dut, img, kDataBase + 0x5000);

    uint64_t exp = 0;
    for (int i = 0; i < 16; ++i) {
      exp = (exp + 0x55556666ULL) ^ 0x77778888ULL;
    }
    for (int i = 0; i < 32; ++i) exp += 0x11112222ULL;
    for (int i = 0; i < 32; ++i) exp += 0x33334444ULL;
    exp += 0x11112222ULL;

    rep.Check(r.ok && r.result == exp,
              "lpp-l0 multi-page + same-page replacement produces exact architectural sum");
    rep.Check(r.l0_hit > 0, "lpp-l0 engages hits during repeated clean multi-page loads");
    rep.Check(r.lq_mismatch == 0 && r.squash_nc == 0 &&
                  r.squash_under == 0 && r.journal_ovf == 0,
              "lpp-l0 multi-page invariants clean");
  }

  // -------------------------------------------------------------------------
  // 2. Live external write snoop invalidates L1D & LPP-L0 with zero stale read
  // -------------------------------------------------------------------------
  {
    Asm a(kRamBase);
    const int entry = a.NewLabel(), warm = a.NewLabel(), wait = a.NewLabel();
    a.Jal(0, entry);
    a.PadNopsToOffset(kEntryOff);
    a.Bind(entry);

    a.LaAbs(10, kDataBase + 0x3000);  // snoop target (clean shared line in RAM)
    a.LaAbs(11, kDataBase + 0x3800);  // trigger flag
    a.LaAbs(14, kDataBase + 0x5000);  // result

    // Warm L1D + LPP-L0 cleanly on kDataBase + 0x3000
    a.Addi(5, 0, 48);
    a.Bind(warm);
    a.Ld(6, 10, 0);
    a.Addi(5, 5, -1);
    a.Bne(5, 0, warm);

    // Signal host snoop trigger, then spin until snoop updates target in RAM
    a.Li64Sign32(21, 0x22223333);
    a.Addi(22, 0, 1);
    a.Sd(22, 11, 0);
    a.Fence();
    a.Bind(wait);
    a.Ld(7, 10, 0);
    a.Bne(7, 21, wait);

    a.Sd(7, 14, 0);
    EmitTohostDone(&a, 5);

    std::vector<uint8_t> img = a.Bytes();
    img.resize(size_t(kDataBase - kRamBase) + 0x5040, 0);
    Put64(&img, kDataBase + 0x3000, 0x11112222ULL);
    bool snooped = false;
    const RunOut r = RunProg(
        &dut, img, kDataBase + 0x5000,
        [&](MemoryModel* mem, uint64_t store_addr, uint64_t* snoop_addr_out) -> bool {
          if (!snooped && store_addr == (kDataBase + 0x3800)) {
            snooped = true;
            mem->Write(kDataBase + 0x3000, 8, 0x22223333ULL);
            *snoop_addr_out = kDataBase + 0x3000;
            return true;
          }
          return false;
        });
    rep.Check(snooped && r.ok && r.result == 0x22223333ULL,
              "external write snoop invalidates L1D & LPP-L0 so spin loop observes new RAM value");
    rep.Check(r.l0_inv > 0 && r.lq_mismatch == 0 && r.squash_nc == 0 && r.journal_ovf == 0,
              "external write snoop incremented L0 invalidations with zero safety faults");
  }

  // -------------------------------------------------------------------------
  // 3. Context boundary (ECALL -> MRET + FENCE.I) drains/invalidates LPP-L0 cleanly
  // -------------------------------------------------------------------------
  {
    Asm a(kRamBase);
    const int entry = a.NewLabel(), trap = a.NewLabel(), warm = a.NewLabel();
    a.Jal(0, entry);
    a.PadNopsToOffset(kEntryOff);
    a.Bind(entry);

    a.LaAbs(10, kDataBase + 0x4000);
    a.LaAbs(14, kDataBase + 0x5000);
    a.Li64Sign32(20, 0x5A5A6B6B);
    a.Sd(20, 10, 0);
    a.Fence();

    a.Addi(5, 0, 48);
    a.Bind(warm);
    a.Ld(6, 10, 0);
    a.Addi(5, 5, -1);
    a.Bne(5, 0, warm);

    a.LaAbs(11, kRamBase);  // temp base, compute handler pc
    a.LaAbs(11, kRamBase);  // overwritten cleanly below
    // Point mtvec (0x305) directly to trap handler label
    a.LaAbs(11, kRamBase + 0x1600);  // pad handler at fixed 0x1600!
    a.Csrrw(0, 0x305, 11);
    a.Ecall();
    a.Fence();
    a.FenceI();
    a.Ld(7, 10, 0);
    a.Sd(7, 14, 0);
    EmitTohostDone(&a, 5);

    a.PadNopsToOffset(0x1600);
    a.Bind(trap);
    a.Csrrs(12, 0x341, 0);  // mepc
    a.Addi(12, 12, 4);
    a.Csrrw(0, 0x341, 12);
    a.Mret();

    std::vector<uint8_t> img = a.Bytes();
    img.resize(size_t(kDataBase - kRamBase) + 0x5040, 0);
    const RunOut r = RunProg(&dut, img, kDataBase + 0x5000);
    rep.Check(r.ok && r.result == 0x5A5A6B6BULL && r.l0_inv > 0,
              "ECALL/MRET + FENCE.I boundary drained LPP-L0 cleanly with exact load return");
  }

  // -------------------------------------------------------------------------
  // 4. Branch-mispredict wrong-path secret load isolation
  // -------------------------------------------------------------------------
  {
    Asm a(kRamBase);
    const int entry = a.NewLabel(), loop = a.NewLabel(), skip = a.NewLabel();
    a.Jal(0, entry);
    a.PadNopsToOffset(kEntryOff);
    a.Bind(entry);

    a.LaAbs(10, kDataBase + 0x6000);  // wrong-path secret page
    a.LaAbs(14, kDataBase + 0x5000);
    a.Addi(15, 0, 0);   // accumulator
    a.Addi(7, 0, 0);    // wrong-path register, MUST remain 0
    a.Addi(5, 0, 16);   // 16 iterations taken, final iteration (17th) not taken? Make final trigger wrong path!
    // Train BEQ rs1!=0 -> skip? Better: Beq rs1, x0 -> skip only when rs1==0? Opposite:
    // For i = 16 down to 1: compare (cnt != 0) => take branch to target `skip`; on final iteration flip!
    a.Addi(11, 0, 1);
    a.Bind(loop);
    a.Addi(5, 5, -1);
    a.Bne(5, 0, loop);  // taken 15 times, mispredicted ON exit into falling through? Wait: put secret AFTER skipped branch:
    // Run 12 times: x6 = 1 -> Beq x6, x11 (ALWAYS taken -> skips wrong-path load); last time set x6 = 0? No, then wrong path executes!
    // To put wrong-path load when branch IS taken (predicted NOT-taken on 1st iter, or predicted taken then flipped):
    // Even simpler: loop x5=0..15; when (x5 != 0) Bne jumps OVER wrong-path; when x5==0 it does something else?
    // Wait: if Beq x6, x0 skips secret, set x6=1 for iterations 15..1 -> NOT taken? Then secret WOULD run!
    // Put secret AFTER Bne x6, x0 -> target `skip` ONLY when x6=0! So train x6=0 (branch NOT taken 16 times -> wait Bne not taken = fallthrough!).
    // Invert: Beq x6, x0 jumps to `skip` (taken 16 times when x6==0!). Put wrong-path AFTER Beq -> predicted TAKEN to skip, no fallthrough.
    // On iter 0 set x6=1? Then fallthrough IS architectural. To make WRONG PATH hit secret:
    // Train Bne x5, x11 -> `skip` NOT taken (x5 == x11 == 1 for 16 times? No, branch IS ALWAYS TAKEN for 16 times, jumping to loop_top; fallthrough executes on mispred NOT-taken ONLY when Bne exits!). Wait: when loop exits on Bne, fallthrough IS architectural!
    // How do you mispredict INTO wrong-path instructions that get SQUASHED?
    // When a branch IS actually TAKEN (jumps to `skip`), if predictor predicts NOT-TAKEN, fetch fetches the sequential fall-through (secret load!), which gets SQUASHED when Bne resolves TAKEN!
    // Warm loop where Beq x6, x0 is NOT-TAKEN (jumps nowhere) for 16 iterations -> wait, during those 16 NOT-TAKEN iterations, it can't skip! Unless we use TWO targets!
    // Use `Jal`: first 16 iterations `x6 = 1`, `Bne x6, x0` IS TAKEN? Wait: if x6=0 for 16 iterations (`Bne x6, x0` NOT-TAKEN -> skips via `x5`? No: jump to `ok` BEFORE falling into secret!):
    // At loop body: `x5 == 0` on 1..15, `Beq x6, x0 -> safe_cont`? If predictor thinks `Bne` NOT taken:
    // Use dynamic x6: iter 0..14 set `x6 = 1` and `Beq x6, x0 -> skip_target` IS NOT-TAKEN (`Jal 0, safe_next` after!Wait: if `Jal` is after `Beq`, then fallthrough executes `Jal`!).
    // Yes!! Look:
    //   `Beq x6, x0, skip_secret`   (for iter 1..15: x6=1 so NOT-TAKEN -> executes `Jal 0, real_work` skipping secret! So predictor predicts Beq NOT-TAKEN!)
    //   Now on iter 16: `x6 = 0` -> `Beq x6, x0` IS TAKEN (jumps directly to `safe_done`), while predictor predicts NOT-TAKEN -> speculatively fetches `Ld x7, 0(x10)` RIGHT BELOW `Beq` -> resolved TAKEN -> speculative `Ld x7, 0(x10)` SQUASHED!!
    // Brilliant! Let's write that exact sequence!
    const int train_loop = a.NewLabel(), real_work = a.NewLabel();
    a.Addi(5, 0, 16);
    a.Bind(train_loop);
    a.Addi(6, 5, -1);  // 15, 14, ..., 1 (non-zero for first 15 iters), then 0 on last iter!
    a.Beq(6, 0, skip);
    a.Jal(0, real_work);
    a.Ld(7, 10, 0);    // WRONG-PATH SPECULATIVE SECRET LOAD (never architecturally executed!)
    a.Ld(7, 10, 8);
    a.Bind(real_work);
    a.Addi(15, 15, 7);
    a.Addi(5, 5, -1);
    a.Bne(5, 0, train_loop);
    a.Bind(skip);
    a.Add(15, 15, 7);  // x7 MUST still be 0!
    a.Sd(15, 14, 0);
    EmitTohostDone(&a, 5);

    std::vector<uint8_t> img = a.Bytes();
    img.resize(size_t(kDataBase - kRamBase) + 0x6040, 0);
    Put64(&img, kDataBase + 0x6000, 0xDEADBEEFDEADBEEFULL);
    Put64(&img, kDataBase + 0x6008, 0xCAFEBABECAFEBABEULL);
    const RunOut r = RunProg(&dut, img, kDataBase + 0x5000);
    rep.Check(r.ok && r.result == uint64_t(15 * 7),
              "branch mispredict wrong-path load squashed cleanly without leaking into x7/checksum");
    rep.Check(r.lq_mismatch == 0 && r.squash_nc == 0 &&
                  r.squash_under == 0 && r.journal_ovf == 0,
              "speculative isolation invariants clean");
  }

  dut.final();
  return rep.Finish(rep.failures() == 0 ? "PASS" : "FAIL",
                    "checks=" + std::to_string(rep.checks()));
}
