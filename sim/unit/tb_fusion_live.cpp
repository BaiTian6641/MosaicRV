// ============================================================================
// tb_fusion_live.cpp -- CASE=fusion.dualcore_live (task I-075)
//
// End-to-end verification of `mosaic_fused_dualcore`:
//   1. Unsafe FUSE refusal when `!sw_coop_ack_i` or on ASID mismatch
//      (`o_fusion_protocol_reject_o == 1`, `o_fusion_state_o == 0`; catches
//      MOSAIC_FUSION_MUTANT_UNSAFE_MERGE).
//   2. Live cooperative dual-core execution across:
//      FS_INDEPENDENT -> FS_STOP_ADMIT -> FS_DRAIN_EXPORT -> FS_FUSED_RUN ->
//      FS_SPLIT_DRAIN -> FS_RESTORE -> FS_INDEPENDENT, plus fault/IRQ split
//      recovery with saved PCs intact, `reconfig_cost_cycles_o > 0`, and both
//      cores completing bit-exact RV64 programs while live `u_drob` tracks
//      global oldest-first retirements across segments 0 and 1.
//   3. Explicit cross-segment out-of-order completion/fault ordering check on
//      `u_drob` (`drob_ext_en_i = 1`), proving global sequence ordering and
//      all-segment flush mask on faulting head.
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

#include "Vmosaic_fused_dualcore.h"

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

class AsmFus {
 public:
  explicit AsmFus(uint64_t base) : base_(base) {}

  uint64_t CurPc() const { return base_ + uint64_t(bytes_.size()); }
  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int64_t(bytes_.size()); }

  void PadNopsToOffset(uint64_t target_off) {
    if (bytes_.size() > target_off) {
      Fail("AsmFus", "code already passed offset " + std::to_string(target_off));
    }
    const bool zero_gap = (bytes_.size() <= 0x1008u && target_off >= kEntryOff);
    while (bytes_.size() < target_off) {
      Emit32(zero_gap ? 0u : EncI(0, 0, 0, 0, 0x13));
    }
  }

  void Addi(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 0, rd, 0x13)); }
  void Add(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x00)); }
  void Xor(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 4, rd, rs1, rs2, 0x00)); }
  void Mul(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x01)); }
  void Ld(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 3, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm) { Emit32(EncS(imm, rs2, rs1, 3, 0x23)); }
  void Auipc(int rd, uint32_t imm20) { Emit32(EncU(imm20, rd, 0x17)); }

  void Bne(int rs1, int rs2, int lbl) {
    bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 1});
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

std::vector<uint8_t> BuildCoreProgram(uint64_t factor, int n_iters, uint64_t* exp_sum) {
  AsmFus a(kRamBase);
  const int entry = a.NewLabel();
  const int loop = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.Addi(10, 0, 11);
  a.Addi(11, 0, int(factor));
  a.Addi(12, 0, 0);
  a.Addi(5, 0, n_iters);
  a.LaAbs(16, kDataBase + 0x100);

  a.Bind(loop);
  a.Mul(13, 10, 11);
  a.Addi(10, 13, 5);
  a.Xor(12, 12, 10);
  a.Sd(12, 16, 0);
  a.Ld(14, 16, 0);
  a.Add(12, 12, 14);
  a.Addi(5, 5, -1);
  a.Bne(5, 0, loop);

  a.LaAbs(17, kDataBase);
  a.Sd(12, 17, 0);
  a.EmitExit();

  uint64_t x10 = 11;
  uint64_t x11 = factor;
  uint64_t x12 = 0;
  for (int it = 0; it < n_iters; it++) {
    x10 = (x10 * x11) + 5;
    x12 ^= x10;
    x12 += x12;
  }
  *exp_sum = x12;
  return a.Bytes();
}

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

struct FusInputs {
  bool fuse_req = false;
  bool split_req = false;
  bool sw_coop_ack = false;
  uint8_t pending_oblig = 0;
  bool donor_exec_en = true;
  bool asid_ovr_en = true;
  uint16_t c0_asid = 7;
  uint16_t c1_asid = 7;
  bool fault_or_irq = false;
  bool drob_ext_en = false;
  bool drob_alloc_valid = false;
  uint8_t drob_alloc_seg = 0;
  uint64_t drob_alloc_pc = 0;
  uint8_t drob_alloc_rd = 0;
  bool drob_comp_valid = false;
  uint8_t drob_comp_seq = 0;
  uint64_t drob_comp_val = 0;
  bool drob_comp_fault = false;
  uint8_t drob_comp_cause = 0;
};

void DriveImem(const mosaic::BusResetGate& gate, bool w_rst, Bus& b, uint8_t& v_o,
               uint64_t& rd_o, uint8_t& flt_o, uint8_t& id_o, uint8_t& ep_o, uint8_t& ln_o) {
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
}

void DriveDmem(const mosaic::BusResetGate& gate, bool w_rst, Bus& b, uint8_t& v_o,
               uint64_t& rd_o, uint8_t& flt_o) {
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
    const auto img0 = BuildCoreProgram(5ull, 64, &exp0);
    const auto img1 = BuildCoreProgram(9ull, 64, &exp1);

    MemoryModel mem0;
    MemoryModel mem1;
    LoadMem(&mem0, img0);
    LoadMem(&mem1, img1);
    Bus imem0(&mem0, kImemLatency), dmem0(&mem0, kDmemLatency);
    Bus imem1(&mem1, kImemLatency), dmem1(&mem1, kDmemLatency);

    Vmosaic_fused_dualcore dut;
    mosaic::BusResetGate gate;
    FusInputs fi;

    auto tick = [&](bool w_rst) {
      dut.rst = w_rst ? 1 : 0;
      dut.core_en_i = 0x3;
      dut.fe_fast_fetch_en_i = 1;
      dut.fe_bpu_en_i = 1;
      dut.fab_dyn_i = 1;
      dut.cache_en_i = 1;
      dut.fuse_req_i = fi.fuse_req ? 1 : 0;
      dut.split_req_i = fi.split_req ? 1 : 0;
      dut.sw_coop_ack_i = fi.sw_coop_ack ? 1 : 0;
      dut.pending_obligations_i = fi.pending_oblig;
      dut.fused_donor_exec_en_i = fi.donor_exec_en ? 1 : 0;
      dut.asid_override_en_i = fi.asid_ovr_en ? 1 : 0;
      dut.c0_asid_override_i = fi.c0_asid;
      dut.c1_asid_override_i = fi.c1_asid;
      dut.fault_or_irq_i = fi.fault_or_irq ? 1 : 0;

      dut.drob_ext_en_i = fi.drob_ext_en ? 1 : 0;
      dut.drob_alloc_valid_i = fi.drob_alloc_valid ? 1 : 0;
      dut.drob_alloc_seg_i = fi.drob_alloc_seg;
      dut.drob_alloc_pc_i = fi.drob_alloc_pc;
      dut.drob_alloc_rd_i = fi.drob_alloc_rd;
      dut.drob_comp_valid_i = fi.drob_comp_valid ? 1 : 0;
      dut.drob_comp_seq_i = fi.drob_comp_seq;
      dut.drob_comp_value_i = fi.drob_comp_val;
      dut.drob_comp_fault_i = fi.drob_comp_fault ? 1 : 0;
      dut.drob_comp_cause_i = fi.drob_comp_cause;
      dut.drob_inject_lost_token_i = 0;
      dut.drob_recover_token_i = 0;

      dut.c0_ext_write_valid_i = 0;
      dut.c0_ext_write_addr_i = 0;
      dut.c0_ext_write_bytes_i = 0;
      dut.c1_ext_write_valid_i = 0;
      dut.c1_ext_write_addr_i = 0;
      dut.c1_ext_write_bytes_i = 0;

      dut.c0_imem_req_ready_i = w_rst ? 0 : 1;
      dut.c0_dmem_req_ready_i = w_rst ? 0 : 1;
      dut.c1_imem_req_ready_i = w_rst ? 0 : 1;
      dut.c1_dmem_req_ready_i = w_rst ? 0 : 1;

      DriveImem(gate, w_rst, imem0, dut.c0_imem_rsp_valid_i, dut.c0_imem_rsp_rdata_i,
                dut.c0_imem_rsp_fault_i, dut.c0_imem_rsp_id_i, dut.c0_imem_rsp_epoch_i,
                dut.c0_imem_rsp_len_i);
      DriveImem(gate, w_rst, imem1, dut.c1_imem_rsp_valid_i, dut.c1_imem_rsp_rdata_i,
                dut.c1_imem_rsp_fault_i, dut.c1_imem_rsp_id_i, dut.c1_imem_rsp_epoch_i,
                dut.c1_imem_rsp_len_i);
      DriveDmem(gate, w_rst, dmem0, dut.c0_dmem_rsp_valid_i, dut.c0_dmem_rsp_rdata_i,
                dut.c0_dmem_rsp_fault_i);
      DriveDmem(gate, w_rst, dmem1, dut.c1_dmem_rsp_valid_i, dut.c1_dmem_rsp_rdata_i,
                dut.c1_dmem_rsp_fault_i);

      dut.eval();

      if (gate.MayAccept(w_rst, (dut.c0_imem_req_valid_o != 0) && (dut.c0_imem_req_ready_i != 0))) {
        imem0.Accept({false, dut.c0_imem_req_addr_o, dut.c0_imem_req_size_o, 0, 0, true,
                      dut.c0_imem_req_id_o, dut.c0_imem_req_epoch_o});
      }
      if (gate.MayDeliver(w_rst) && (dut.c0_imem_rsp_valid_i != 0) &&
          (dut.c0_imem_rsp_ready_o != 0)) {
        imem0.Pop();
      }
      imem0.Advance();

      if (gate.MayAccept(w_rst, (dut.c1_imem_req_valid_o != 0) && (dut.c1_imem_req_ready_i != 0))) {
        imem1.Accept({false, dut.c1_imem_req_addr_o, dut.c1_imem_req_size_o, 0, 0, true,
                      dut.c1_imem_req_id_o, dut.c1_imem_req_epoch_o});
      }
      if (gate.MayDeliver(w_rst) && (dut.c1_imem_rsp_valid_i != 0) &&
          (dut.c1_imem_rsp_ready_o != 0)) {
        imem1.Pop();
      }
      imem1.Advance();

      if (gate.MayAccept(w_rst, (dut.c0_dmem_req_valid_o != 0) && (dut.c0_dmem_req_ready_i != 0))) {
        dmem0.Accept({dut.c0_dmem_req_we_o != 0, dut.c0_dmem_req_addr_o, dut.c0_dmem_req_size_o,
                      dut.c0_dmem_req_wdata_o, uint8_t(dut.c0_dmem_req_wstrb_o), false, 0, 0});
      }
      if (gate.MayDeliver(w_rst) && (dut.c0_dmem_rsp_valid_i != 0) &&
          (dut.c0_dmem_rsp_ready_o != 0)) {
        dmem0.Pop();
      }
      dmem0.Advance();

      if (gate.MayAccept(w_rst, (dut.c1_dmem_req_valid_o != 0) && (dut.c1_dmem_req_ready_i != 0))) {
        dmem1.Accept({dut.c1_dmem_req_we_o != 0, dut.c1_dmem_req_addr_o, dut.c1_dmem_req_size_o,
                      dut.c1_dmem_req_wdata_o, uint8_t(dut.c1_dmem_req_wstrb_o), false, 0, 0});
      }
      if (gate.MayDeliver(w_rst) && (dut.c1_dmem_rsp_valid_i != 0) &&
          (dut.c1_dmem_rsp_ready_o != 0)) {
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

    // Phase 1a: Reject FUSE when sw_coop_ack_i == 0
    fi.fuse_req = true;
    fi.sw_coop_ack = false;
    fi.c0_asid = 7;
    fi.c1_asid = 7;
    tick(false);
    const bool reject_no_ack = (dut.o_fusion_protocol_reject_o != 0) && (dut.o_fusion_state_o == 0);
    fi.fuse_req = false;
    tick(false);

    // Phase 1b: Reject FUSE on ASID mismatch even when sw_coop_ack_i == 1
    fi.fuse_req = true;
    fi.sw_coop_ack = true;
    fi.c0_asid = 7;
    fi.c1_asid = 9;
    tick(false);
    const bool reject_asid = (dut.o_fusion_protocol_reject_o != 0) && (dut.o_fusion_state_o == 0);
    fi.fuse_req = false;
    fi.sw_coop_ack = false;
    fi.c1_asid = 7;
    tick(false);

    reporter.Check(reject_no_ack && reject_asid,
                   "unsafe-fuse-rejection: no_ack=" + std::to_string(reject_no_ack) +
                       " asid_mismatch=" + std::to_string(reject_asid));

    // Phase 2: Cooperative live FUSE -> FUSED_RUN -> SPLIT -> INDEP -> FUSE -> FAULT/IRQ -> INDEP
    bool saw_stop_admit = false, saw_drain_export = false, saw_fused = false;
    bool saw_split_drain = false, saw_restore = false, saw_irq_recover = false;
    bool fused_width_ok = true;
    uint32_t live_drob_seg0_rets = 0, live_drob_seg1_rets = 0;
    uint64_t saved_pc0_fused = 0, saved_pc1_fused = 0;

    bool req_fuse_sent = false, req_split_sent = false, req_refuse_sent = false;
    bool req_irq_sent = false, returned_after_split = false;

    uint32_t last_commit = 0;
    uint64_t last_prog = 0;
    uint64_t tohost0 = 0, tohost1 = 0;
    bool c0_done = false, c1_done = false;
    uint64_t total_cyc = 0;

    for (uint64_t cyc = 0; cyc < kMaxCycles; cyc++) {
      fi.fuse_req = false;
      fi.split_req = false;
      fi.fault_or_irq = false;

      if (cyc >= 20 && !req_fuse_sent && dut.o_fusion_state_o == 0) {
        fi.fuse_req = true;
        fi.sw_coop_ack = true;
        fi.pending_oblig = 2;
        req_fuse_sent = true;
      } else if (req_fuse_sent && !req_split_sent && dut.o_fusion_state_o == 3 &&
                 dut.o_fusion_retired_ops_o >= 8) {
        fi.split_req = true;
        req_split_sent = true;
      } else if (req_split_sent && returned_after_split && !req_refuse_sent &&
                 dut.o_fusion_state_o == 0) {
        fi.fuse_req = true;
        fi.sw_coop_ack = true;
        fi.pending_oblig = 1;
        req_refuse_sent = true;
      } else if (req_refuse_sent && !req_irq_sent && dut.o_fusion_state_o == 3) {
        fi.fault_or_irq = true;
        req_irq_sent = true;
      }

      tick(false);

      if (dut.o_fusion_state_o == 1) saw_stop_admit = true;
      if (dut.o_fusion_state_o == 2) saw_drain_export = true;
      if (dut.o_fusion_state_o == 3) {
        saw_fused = true;
        if (dut.o_fusion_effective_width_o != 4) fused_width_ok = false;
        saved_pc0_fused = dut.o_fusion_h0_saved_pc_o;
        saved_pc1_fused = dut.o_fusion_h1_saved_pc_o;
      }
      if (dut.o_fusion_state_o == 4) saw_split_drain = true;
      if (dut.o_fusion_state_o == 5) saw_restore = true;
      if (req_split_sent && dut.o_fusion_state_o == 0) returned_after_split = true;
      if (req_irq_sent && dut.o_fusion_state_o == 0) saw_irq_recover = true;

      if (dut.o_drob_retire_valid_o != 0) {
        if (dut.o_drob_retire_seg_o == 0) live_drob_seg0_rets++;
        if (dut.o_drob_retire_seg_o == 1) live_drob_seg1_rets++;
      }

      const uint32_t comb = dut.o_c0_commit_ctr_o + dut.o_c1_commit_ctr_o;
      if (comb != last_commit) {
        last_commit = comb;
        last_prog = cyc;
      }
      if (!c0_done && mem0.Read(MOSAIC_TOHOST, 8, &tohost0) == AccessStatus::kOk &&
          tohost0 != 0) {
        c0_done = (tohost0 == MOSAIC_TEST_PASS_CODE);
      }
      if (!c1_done && mem1.Read(MOSAIC_TOHOST, 8, &tohost1) == AccessStatus::kOk &&
          tohost1 != 0) {
        c1_done = (tohost1 == MOSAIC_TEST_PASS_CODE);
      }
      if (c0_done && c1_done && saw_irq_recover) {
        total_cyc = cyc + 1;
        break;
      }
      if (cyc - last_prog > kStallLimit) break;
    }

    uint64_t got0 = 0, got1 = 0;
    mem0.Read(kDataBase, 8, &got0);
    mem1.Read(kDataBase, 8, &got1);

    const uint32_t reconfig_cost = dut.o_fusion_reconfig_cost_cycles_o;
    const bool proto_ok = saw_stop_admit && saw_drain_export && saw_fused &&
                          saw_split_drain && saw_restore && saw_irq_recover &&
                          fused_width_ok && (saved_pc0_fused != 0) &&
                          (saved_pc1_fused != 0) && (reconfig_cost > 0);
    reporter.Check(proto_ok, "fusion-coop-and-irq-protocol: states=" +
                                 std::to_string(saw_stop_admit) + "/" +
                                 std::to_string(saw_drain_export) + "/" +
                                 std::to_string(saw_fused) + "/" +
                                 std::to_string(saw_split_drain) + "/" +
                                 std::to_string(saw_restore) + "/" +
                                 std::to_string(saw_irq_recover) +
                                 " reconfig_cyc=" +
                                 std::to_string(reconfig_cost));

    const bool arch_ok = c0_done && c1_done && (got0 == exp0) && (got1 == exp1) &&
                         (live_drob_seg0_rets > 0) && (live_drob_seg1_rets > 0);
    reporter.Check(arch_ok, "fusion-dualcore-live-arch-and-drob: got0=" + mosaic::Hex(got0) +
                                "/" + mosaic::Hex(exp0) + " got1=" + mosaic::Hex(got1) +
                                "/" + mosaic::Hex(exp1) + " drob_seg0=" +
                                std::to_string(live_drob_seg0_rets) + " drob_seg1=" +
                                std::to_string(live_drob_seg1_rets));

    // Phase 3: Explicit out-of-order cross-segment u_drob ordering & fault flush mask
    fi = FusInputs{};
    fi.drob_ext_en = true;
    for (int i = 0; i < kResetCycles; i++) tick(true);  // clean reset for Phase 3 u_drob

    fi.drob_alloc_valid = true;
    fi.drob_alloc_seg = 0;
    fi.drob_alloc_pc = 0x80002000ull;
    fi.drob_alloc_rd = 5;
    dut.drob_ext_en_i = 1;
    dut.drob_alloc_valid_i = 1;
    dut.eval();
    const uint8_t seq0 = dut.o_drob_alloc_seq_o;
    tick(false);

    fi.drob_alloc_seg = 1;
    fi.drob_alloc_pc = 0x80002004ull;
    fi.drob_alloc_rd = 6;
    dut.drob_alloc_seg_i = 1;
    dut.eval();
    const uint8_t seq1 = dut.o_drob_alloc_seq_o;
    tick(false);
    fi.drob_alloc_valid = false;

    // Complete younger seq1 BEFORE older seq0: must NOT retire seq1 early!
    fi.drob_comp_valid = true;
    fi.drob_comp_seq = seq1;
    fi.drob_comp_val = 0xCAFEu;
    fi.drob_comp_fault = false;
    tick(false);
    const bool blocked_younger = (dut.o_drob_retire_valid_o == 0);

    // Complete older seq0 -> retires seg 0 first, then seg 1 on next cycle
    fi.drob_comp_seq = seq0;
    fi.drob_comp_val = 0xBEEFu;
    tick(false);
    const bool first_is_seg0 = (dut.o_drob_retire_valid_o != 0) &&
                               (dut.o_drob_retire_seq_o == seq0) &&
                               (dut.o_drob_retire_seg_o == 0) &&
                               (dut.o_drob_retire_value_o == 0xBEEFu);
    fi.drob_comp_valid = false;
    tick(false);
    const bool second_is_seg1 = (dut.o_drob_retire_valid_o != 0) &&
                                (dut.o_drob_retire_seq_o == seq1) &&
                                (dut.o_drob_retire_seg_o == 1) &&
                                (dut.o_drob_retire_value_o == 0xCAFEu);
    tick(false);

    // Fault at older seq2 -> cross-segment flush mask 0xF
    fi.drob_alloc_valid = true;
    fi.drob_alloc_seg = 1;
    fi.drob_alloc_pc = 0x80003000ull;
    fi.drob_alloc_rd = 7;
    dut.drob_alloc_seg_i = 1;
    dut.eval();
    const uint8_t seq_flt = dut.o_drob_alloc_seq_o;
    tick(false);
    fi.drob_alloc_valid = false;

    fi.drob_comp_valid = true;
    fi.drob_comp_seq = seq_flt;
    fi.drob_comp_fault = true;
    fi.drob_comp_cause = 5;
    tick(false);
    const bool fault_flush_ok = (dut.o_drob_retire_valid_o != 0) &&
                                (dut.o_drob_retire_trap_o != 0) &&
                                (dut.o_drob_seg_flush_mask_o == 0xFu);
    fi.drob_comp_valid = false;
    tick(false);

    const bool drob_ok = blocked_younger && first_is_seg0 && second_is_seg1 && fault_flush_ok;
    reporter.Check(drob_ok, "drob-ooo-cross-segment-and-fault: blk=" +
                                std::to_string(blocked_younger) + " ord=" +
                                std::to_string(first_is_seg0) + "/" +
                                std::to_string(second_is_seg1) + " flt_mask=" +
                                std::to_string(fault_flush_ok));

    dut.final();
    all_ok = reject_no_ack && reject_asid && proto_ok && arch_ok && drob_ok &&
             (reporter.failures() == 0);
    summary = "profile=" + std::string(MOSAIC_PROFILE_NAME) +
              " cyc=" + std::to_string(total_cyc) +
              " reconfig=" + std::to_string(reconfig_cost) +
              " drob_seg0=" + std::to_string(live_drob_seg0_rets) +
              " drob_seg1=" + std::to_string(live_drob_seg1_rets);
  } catch (const std::exception& e) {
    reporter.Mismatch("exception", "pass", e.what());
    summary = e.what();
    all_ok = false;
  }

  return reporter.Finish(all_ok ? "PASS" : "FAIL", summary);
}
