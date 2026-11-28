// ============================================================================
// tb_wave10d4.cpp -- CASE=core.wave10d4_fe_fusion
//
// End-to-end verification of Wave 10D-4 on mosaic_core (FORCE_WAVE10D4=1):
//   Phase 1 (LBUF_STALE): 1R1W Row-Packet Loop Buffer coherency across
//           self-modifying code + FENCE.I and external DMA write
//           (ext_write_valid_i). Kills MOSAIC_FE_MUTANT_LBUF_STALE.
//   Phase 2 (FTQ_NO_RECOVER): Execute-time branch recovery squashes stale
//           wrong-path FTQ prefetch entries before they issue to imem.
//           Kills MOSAIC_FE_MUTANT_FTQ_NO_RECOVER.
//   Phase 3 (FUS2_CMPBR_PC0): Fused cmp+br (addi+bne and c.addi+c.bnez)
//           computes taken target relative to pc1 (not pc0).
//           Kills MOSAIC_FUS2_MUTANT_CMPBR_PC0.
//   Phase 4 (FUS2_INSTRET_ONE): Exact architectural minstret accounting across
//           all 5 2-to-1 fusion patterns (lui+addi, auipc+addi, auipc+ld,
//           sh2add+ld, addi+bne). Kills MOSAIC_FUS2_MUTANT_INSTRET_ONE.
//   Phase 5 (FUS2_NO_DEFUSE_TRAP): Trap-time de-fusion replay on faulting
//           fused auipc+ld and sh2add+ld delivers precise mepc==pc1, mcause==5,
//           and intermediate address in rd. Kills MOSAIC_FUS2_MUTANT_NO_DEFUSE_TRAP.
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

#include "Vmosaic_wave10d4_tb.h"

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
constexpr uint64_t kFaultPa  = kRamBase + 0x10000000ull;  // Unmapped PA -> Load Access Fault
constexpr int kResetCycles = 8;
constexpr int kDrainCycles = 64;
constexpr uint64_t kStallCycles = 40000;
constexpr uint64_t kMaxRunCycles = 250000;

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

class ByteAsm {
 public:
  explicit ByteAsm(uint64_t base) : base_(base) {}

  uint64_t CurPc() const { return base_ + uint64_t(bytes_.size()); }
  size_t ByteLen() const { return bytes_.size(); }

  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int64_t(bytes_.size()); }
  uint64_t LabelPc(int lbl) const { return base_ + uint64_t(labels_.at(lbl)); }

  void PadNopsToOffset(uint64_t target_off) {
    if (bytes_.size() > target_off) {
      Fail("ByteAsm", "code already passed target offset " + std::to_string(target_off));
    }
    const bool zero_gap = (bytes_.size() <= 0x1008u && target_off >= kEntryOff);
    if (!zero_gap && ((target_off - bytes_.size()) & 2ull) != 0ull) {
      CNop();
    }
    while (bytes_.size() < target_off) {
      if (zero_gap) {
        Emit32(0u);
      } else {
        Addi(0, 0, 0);
      }
    }
  }

  void Align8() {
    while ((bytes_.size() & 7u) != 0u) {
      if ((bytes_.size() & 3u) != 0u) CNop();
      else Addi(0, 0, 0);
    }
  }

  // RV64I + Zba + Zicsr encoders
  void Lui(int rd, uint32_t imm20) { Emit32(EncU(imm20, rd, 0x37)); }
  void Auipc(int rd, uint32_t imm20) { Emit32(EncU(imm20, rd, 0x17)); }
  void Addi(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 0, rd, 0x13)); }
  void Add(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x00)); }
  void Sub(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x20)); }
  void Sh2Add(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 4, rd, rs1, rs2, 0x10)); }

  void Ld(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 3, rd, 0x03)); }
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
  void Csrr(int rd, int csr) { Emit32(EncI(csr, 0, 2, rd, 0x73)); }
  void Csrw(int csr, int rs1) { Emit32(EncI(csr, rs1, 1, 0, 0x73)); }
  void Mret() { Emit32(0x30200073u); }

  // RVC encoders
  void CNop() { CAddi(0, 0); }
  void CAddi(int rd, int imm) {
    const uint32_t u = uint32_t(imm) & 0x3fu;
    Emit16(uint16_t((((u >> 5) & 1u) << 12) | (uint32_t(rd) << 7) |
                    ((u & 0x1fu) << 2) | 0x1u));
  }
  void CBnez(int rs1, int lbl) {
    cbfix_.push_back({bytes_.size(), lbl, rs1, 7});
    Emit16(0);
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
    Addi(5, 0, 1);
    LaAbs(6, MOSAIC_TOHOST);
    Sd(5, 6, 0);
    JalSelf();
  }

  static uint32_t EncAddiWord(int rd, int rs1, int imm) {
    return EncI(imm, rs1, 0, rd, 0x13);
  }

  std::vector<uint8_t> Bytes() const {
    std::vector<uint8_t> out = bytes_;
    auto patch32 = [&](size_t off, uint32_t w) {
      for (int i = 0; i < 4; i++) out[off + size_t(i)] = uint8_t((w >> (8 * i)) & 0xffu);
    };
    auto patch16 = [&](size_t off, uint16_t h) {
      out[off] = uint8_t(h & 0xffu);
      out[off + 1] = uint8_t((h >> 8) & 0xffu);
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
    for (const auto& f : cbfix_) {
      if (f.rs1 < 8 || f.rs1 > 15) Fail("ByteAsm", "C.BNEZ requires x8..x15");
      const int disp = int(labels_.at(f.lbl) - int64_t(f.off));
      const uint32_t u = uint32_t(disp) & 0x1ffu;
      const uint32_t rs1p = uint32_t(f.rs1 - 8);
      const uint32_t v = (((u >> 8) & 1u) << 12) | (((u >> 3) & 0x3u) << 10) |
                         ((rs1p & 0x7u) << 7) | (((u >> 6) & 0x3u) << 5) |
                         (((u >> 1) & 0x3u) << 3) | (((u >> 5) & 1u) << 2);
      patch16(f.off, uint16_t((uint32_t(f.f3) << 13) | v | 0x1u));
    }
    return out;
  }

 private:
  struct BFix { size_t off; int lbl, rs1, rs2, f3; };
  struct JFix { size_t off; int lbl, rd; };
  struct LFix { size_t off; int lbl, rd; };
  struct CBFix { size_t off; int lbl, rs1, f3; };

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
  void Emit16(uint16_t h) {
    bytes_.push_back(uint8_t(h & 0xffu));
    bytes_.push_back(uint8_t((h >> 8) & 0xffu));
  }

  uint64_t base_;
  std::vector<uint8_t> bytes_;
  std::map<int, int64_t> labels_;
  std::vector<BFix> bfix_;
  std::vector<JFix> jfix_;
  std::vector<LFix> lfix_;
  std::vector<CBFix> cbfix_;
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
  int imem_lat = 2;
  int dmem_lat = 6;
  bool cache_en = false;
  uint64_t init_data_addr = 0;
  uint64_t init_data_val = 0;
  // Optional DMA hook
  bool dma_en = false;
  uint64_t dma_poll_addr = 0;
  uint64_t dma_patch_addr = 0;
  uint32_t dma_patch_word = 0;
  uint64_t dma_ack_addr = 0;
  // Optional FTQ wrong-path canary monitor
  bool ftq_watch_en = false;
  uint64_t ftq_right_pc = 0;
  uint64_t ftq_wrong_lo = 0;
  uint64_t ftq_wrong_hi = 0;
};

struct RunResult {
  bool finished = false;
  uint64_t cycles = 0;
  uint32_t commits = 0;
  uint32_t squash_nc = 0;
  uint32_t squash_under = 0;
  uint32_t br_mispred = 0;
  bool dma_fired = false;
  bool saw_right_fetch = false;
  uint32_t stale_ftq_fetches = 0;
  uint64_t reg_x11 = 0;
  uint64_t data[10] = {};
};

RunResult RunProgram(const std::vector<uint8_t>& image, const RunCfg& cfg) {
  RunResult res;
  MemoryModel mem;
  mosaic::Image img;
  mosaic::Segment seg;
  seg.vaddr = kRamBase;
  seg.memsz = std::max<size_t>(image.size(), 0x8000u);
  seg.filesz = image.size();
  seg.flags = 7;
  seg.data = image;
  img.segments.push_back(seg);
  img.entry = kRamBase;
  std::string err;
  if (!mem.LoadImage(img, &err)) Fail("LoadImage", err);
  if (cfg.init_data_addr != 0) {
    mem.Write(cfg.init_data_addr, 8, cfg.init_data_val);
  }

  Bus imem(&mem, cfg.imem_lat);
  Bus dmem(&mem, cfg.dmem_lat);
  imem.Reset();
  dmem.Reset();

  Vmosaic_wave10d4_tb dut;
  mosaic::BusResetGate gate;
  uint64_t mtime = 0;
  int dma_ack_delay = -1;

  auto apply_inputs = [&](bool rst_hi, bool ew, uint64_t ew_addr, uint8_t ew_bytes) {
    dut.rst = rst_hi ? 1 : 0;
    dut.fab_dyn_i = 0;
    dut.fab_sched_mode_i = 0;
    dut.cache_en_i = cfg.cache_en ? 1 : 0;
    dut.loc_llb_en_i = 0;
    dut.loc_pf_en_i = 0;
    dut.loc_pf_conf_thresh_i = 0;
    dut.loc_snoop_all_i = 0;
    dut.lane_quota_req_i = 0;
    dut.lane_quota_val_i = 0;
    dut.vec_coalesce_dis_i = 0;
    dut.unconv_lt_en_i = 1;
    dut.unconv_mpp_en_i = 1;
    dut.unconv_shadow_en_i = 0;
    dut.unconv_vrep_en_i = 0;
    dut.unconv_bctrl_en_i = 0;
    dut.unconv_spec_off_i = 0;
    dut.fe_bpu_en_i = 1;
    dut.fe_fast_fetch_en_i = 1;
    dut.irq_soft_i = 0;
    dut.irq_timer_i = 0;
    dut.irq_ext_i = 0;
    dut.mtime_i = mtime++;
    dut.ext_write_valid_i = ew ? 1 : 0;
    dut.ext_write_addr_i = ew_addr;
    dut.ext_write_bytes_i = ew_bytes;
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

  auto tick = [&](bool rst_hi, bool ew, uint64_t ew_addr, uint8_t ew_bytes) {
    apply_inputs(rst_hi, ew, ew_addr, ew_bytes);
    dut.eval();
    if (!rst_hi) {
      if (dut.o_squash_nc_o != 0) ++res.squash_nc;
      if (dut.o_squash_under_o != 0) ++res.squash_under;
      for (int lane = 0; lane < 2; ++lane) {
        if (((dut.ev_valid_o >> lane) & 1u) && ((dut.ev_reg_we_o >> lane) & 1u)) {
          const uint32_t rd = (dut.ev_rd_o >> (lane * 5)) & 0x1fu;
          if (rd == 11u) {
            const uint32_t lo = dut.ev_value_o[lane * 2];
            const uint32_t hi = dut.ev_value_o[lane * 2 + 1];
            res.reg_x11 = (uint64_t(hi) << 32) | uint64_t(lo);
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
      if (cfg.ftq_watch_en) {
        if ((r.addr & ~63ull) == (cfg.ftq_right_pc & ~63ull)) {
          res.saw_right_fetch = true;
        } else if (res.saw_right_fetch &&
                   r.addr >= cfg.ftq_wrong_lo && r.addr < cfg.ftq_wrong_hi) {
          ++res.stale_ftq_fetches;
        }
      }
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

  for (int i = 0; i < kResetCycles; ++i) tick(true, false, 0, 0);

  uint32_t prev_commit = 0;
  uint64_t last_progress = 0;
  uint64_t tohost_val = 0;
  auto check_ev_tohost = [&]() {
    for (int lane = 0; lane < 2; ++lane) {
      if (((dut.ev_valid_o >> lane) & 1u) && ((dut.ev_store_o >> lane) & 1u)) {
        const uint64_t saddr = (uint64_t(dut.ev_store_addr_o[lane * 2 + 1]) << 32) |
                               uint64_t(dut.ev_store_addr_o[lane * 2]);
        if (saddr == MOSAIC_TOHOST) {
          tohost_val = (uint64_t(dut.ev_store_data_o[lane * 2 + 1]) << 32) |
                       uint64_t(dut.ev_store_data_o[lane * 2]);
        }
      }
    }
  };

  for (uint64_t cyc = 0; cyc < kMaxRunCycles; ++cyc) {
    bool ew = false;
    uint64_t ew_addr = 0;
    uint8_t ew_bytes = 0;
    if (cfg.dma_en) {
      if (!res.dma_fired) {
        uint64_t ready_flag = 0;
        if (mem.Read(cfg.dma_poll_addr, 8, &ready_flag) == AccessStatus::kOk &&
            ready_flag == 1ull) {
          res.dma_fired = true;
          mem.Write(cfg.dma_patch_addr, 4, cfg.dma_patch_word);
          ew = true;
          ew_addr = cfg.dma_patch_addr;
          ew_bytes = 4;
          dma_ack_delay = 4;
        }
      } else if (dma_ack_delay > 0) {
        --dma_ack_delay;
        if (dma_ack_delay == 0) {
          mem.Write(cfg.dma_ack_addr, 8, 1ull);
        }
      }
    }

    tick(false, ew, ew_addr, ew_bytes);
    check_ev_tohost();
    if (dut.o_commit_ctr_o != prev_commit) {
      prev_commit = dut.o_commit_ctr_o;
      last_progress = cyc;
    }
    if (tohost_val == 0) {
      mem.Read(MOSAIC_TOHOST, 8, &tohost_val);
    }
    if (tohost_val != 0) {
      res.finished = true;
      res.cycles = cyc + 1;
      break;
    }
    if (cyc - last_progress > kStallCycles) break;
  }

  for (int d = 0; d < kDrainCycles; ++d) tick(false, false, 0, 0);

  res.commits = dut.o_commit_ctr_o;
  res.br_mispred = dut.o_fe_br_mispred_ctr_o;
  for (int i = 0; i < 10; ++i) {
    mem.Read(kDataBase + uint64_t(i) * 8ull, 8, &res.data[i]);
  }
  dut.final();
  if (tohost_val != MOSAIC_TEST_PASS_CODE) res.finished = false;
  return res;
}

// Phase 1: Loop Buffer coherency (FENCE.I + ext_write_valid_i DMA)
// Kills MOSAIC_FE_MUTANT_LBUF_STALE.
std::vector<uint8_t> BuildLoopBufCoherencyProg(RunCfg* cfg) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int fn_loop = a.NewLabel();
  const int loop_hdr = a.NewLabel();
  const int patch_lbl = a.NewLabel();
  const int dma_wait = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  // Pass 1: run tight loop 16x with `addi a1, a1, 1` -> locks & replays uc_loop_buf
  a.Addi(11, 0, 0);    // a1 = 0
  a.Jal(1, fn_loop);
  a.LaAbs(6, kDataBase);
  a.Sd(11, 6, 0);      // data[0] = 16

  // Self-modify loop body via store + fence.i to `addi a1, a1, 5`
  a.LaLabel(7, patch_lbl);
  const uint32_t insn_add5 = ByteAsm::EncAddiWord(11, 11, 5);
  // Load 32-bit constant insn_add5 via lui + addi
  const uint32_t lo5_u = insn_add5 & 0xfffu;
  const uint32_t hi5 = ((insn_add5 + 0x800u) >> 12) & 0xfffffu;
  const int lo5 = int(lo5_u) - ((lo5_u & 0x800u) ? 0x1000 : 0);
  a.Lui(8, hi5);
  a.Addi(8, 8, lo5);
  a.Sw(8, 7, 0);
  a.Fence();
  a.FenceI();

  // Pass 2: re-enter same loop PC -> must observe patched `addi a1, a1, 5`
  a.Addi(11, 0, 0);
  a.Jal(1, fn_loop);
  a.LaAbs(6, kDataBase);
  a.Sd(11, 6, 8);      // data[1] = 80

  // Trigger external DMA write (ext_write_valid_i) patching loop body to `addi a1, a1, 7`
  a.LaAbs(9, kDataBase + 0x100);  // poll_addr
  a.Addi(5, 0, 1);
  a.Sd(5, 9, 0);
  a.LaAbs(12, kDataBase + 0x108); // ack_addr
  a.Bind(dma_wait);
  a.Ld(13, 12, 0);
  a.Beq(13, 0, dma_wait);

  // Pass 3: re-enter same loop PC without fence.i -> ext_write_valid_i must have flushed lbuf
  a.Addi(11, 0, 0);
  a.Jal(1, fn_loop);
  a.LaAbs(6, kDataBase);
  a.Sd(11, 6, 16);     // data[2] = 112
  a.EmitExit();

  // Tight loop function on its own 64B-aligned line
  a.PadNopsToOffset(0x1800);
  a.Bind(fn_loop);
  a.Addi(10, 0, 16);   // a0 = 16 iterations
  a.Bind(loop_hdr);
  a.Bind(patch_lbl);
  a.Addi(11, 11, 1);   // patched to +5 (fence.i) then +7 (DMA)
  a.Addi(10, 10, -1);
  a.Bne(10, 0, loop_hdr);
  a.Jalr(0, 1, 0);

  cfg->dma_en = true;
  cfg->dma_poll_addr = kDataBase + 0x100;
  cfg->dma_ack_addr = kDataBase + 0x108;
  cfg->dma_patch_addr = a.LabelPc(patch_lbl);
  cfg->dma_patch_word = ByteAsm::EncAddiWord(11, 11, 7);
  return a.Bytes();
}

// Phase 2: FTQ squash on execute-time branch recovery
// Kills MOSAIC_FE_MUTANT_FTQ_NO_RECOVER.
std::vector<uint8_t> BuildFtqRecoveryProg(RunCfg* cfg) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int right_path = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(0x4000);
  a.Bind(entry);

  // Cold branch at end of 0x4000 line depends on slow dmem load (latency=16).
  // BPU predicts NOT-TAKEN -> frontend falls through into 0x4040..0x4200 and
  // queues wrong-path lines into FTQ while waiting for load to resolve.
  // Actually load returns 0 -> branch is TAKEN to right_path (0x5000).
  a.LaAbs(6, kDataBase + 0x80);
  a.Ld(10, 6, 0);           // loads 0 after 16 cycles
  a.Addi(11, 0, 0);
  a.Beq(10, 0, right_path); // mispredicted NOT-TAKEN!

  // Wrong-path padding across 0x4040..0x43ff (never architecturally executed)
  a.PadNopsToOffset(0x4400);

  // Right-path at 0x5000: straight-line instructions inside 0x5000..0x507f so
  // fe_lbuf hits and ftq_resync_c stays 0, letting any un-squashed FTQ entries
  // immediately leak onto imem_req_addr_o!
  a.PadNopsToOffset(0x5000);
  a.Bind(right_path);
  for (int i = 0; i < 24; ++i) {
    a.Addi(11, 11, 1);
  }
  a.LaAbs(6, kDataBase);
  a.Sd(11, 6, 0);           // data[0] = 24
  a.EmitExit();

  cfg->imem_lat = 6;
  cfg->dmem_lat = 10;
  cfg->cache_en = true;
  cfg->init_data_addr = kDataBase + 0x80;
  cfg->init_data_val = 0;
  cfg->ftq_watch_en = true;
  cfg->ftq_right_pc = kRamBase + 0x5000;
  cfg->ftq_wrong_lo = kRamBase + 0x4040;
  cfg->ftq_wrong_hi = kRamBase + 0x4400;
  return a.Bytes();
}

// Phase 3 & 4: Fused cmp+br pc1 target + exact minstret across all 5 fusion patterns
// Kills MOSAIC_FUS2_MUTANT_CMPBR_PC0 and MOSAIC_FUS2_MUTANT_INSTRET_ONE.
std::vector<uint8_t> BuildFusionTargetAndInstretProg(uint64_t* expected_instret_delta) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int ok_32 = a.NewLabel();
  const int ok_rvc = a.NewLabel();
  const int skip_instret = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  // ---- Sub-test A: 32-bit fused addi + bne target must use pc1, not pc0 ----
  // pc0: addi a0, a0, -1  (4B)
  // pc1: bne  a0, x0, ok_32 (imm = +8 -> pc1+8 = ok_32; pc0+8 = fail sentinel!)
  a.Addi(10, 0, 2);    // a0 = 2
  a.Addi(17, 0, 0);    // a7 = fail poison counter
  a.Addi(16, 0, 0);    // a6 = ok counter
  a.Addi(10, 10, -1);  // pc0: a0 = 1
  a.Bne(10, 0, ok_32); // pc1: taken to ok_32
  a.Addi(17, 17, 100); // pc0+8 == pc1+4: FAIL SENTINEL if pc0 used!
  a.Bind(ok_32);
  a.Addi(16, 16, 1);

  // ---- Sub-test B: RVC fused c.addi + c.bnez target must use pc1, not pc0 ----
  a.Addi(8, 0, 2);     // s0 (x8) = 2
  a.CAddi(8, -1);      // pc0 (2B): s0 = 1
  a.CBnez(8, ok_rvc);  // pc1 (2B): taken to ok_rvc (pc1+4; pc0+4 lands on c.addi!)
  a.CAddi(17, 20);     // pc0+4 == pc1+2: FAIL SENTINEL if pc0 used!
  a.Bind(ok_rvc);
  a.CAddi(16, 1);
  a.Align8();

  // ---- Sub-test C: Exact minstret across all 5 fusion patterns ----
  // Prepare base/index registers and valid RAM word at kDataBase + 0x40
  a.LaAbs(6, kDataBase + 0x40);
  a.Addi(5, 0, 0x2a);
  a.Sd(5, 6, 0);
  a.Addi(12, 0, 4);        // a2 = index = 4 (sh2add -> +16)
  a.LaAbs(13, kDataBase + 0x30); // a3 = kDataBase + 0x30 -> a3 + (4<<2) = kDataBase + 0x40
  a.Addi(14, 0, 1);        // a4 = 1 (decremented to 0 -> bne not taken)
  a.Fence();

  // Bracketed instruction block: count EVERY architectural instruction executed!
  // Note: csrr s2, minstret reads minstret BEFORE retiring itself (+1),
  // so (s3 - s2) == 1 + body_insns.
  int body_insns = 0;
  a.Csrr(18, 0xB02);       // s2 = minstret_before
  // Pattern 1: lui + addi
  a.Lui(15, 0x12345);
  a.Addi(15, 15, 0x67);
  body_insns += 2;
  // Pattern 2: auipc + addi
  a.Auipc(19, 0);
  a.Addi(19, 19, 16);
  body_insns += 2;
  // Pattern 3: auipc + ld (reads known word from kDataBase + 0x40)
  {
    const int64_t delta = int64_t(kDataBase + 0x40) - int64_t(a.CurPc());
    const uint32_t lo_u = uint32_t(delta) & 0xfffu;
    const uint32_t hi = uint32_t((delta + 0x800) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    a.Auipc(20, hi);
    a.Ld(20, 20, lo);
    body_insns += 2;
  }
  // Pattern 4: sh2add + ld (loads kDataBase + 0x30 + (4<<2) = kDataBase + 0x40)
  a.Sh2Add(21, 12, 13);
  a.Ld(21, 21, 0);
  body_insns += 2;
  // Pattern 5: addi + bne (fused cmp+br, not taken since a4: 1->0)
  a.Addi(14, 14, -1);
  a.Bne(14, 0, skip_instret);
  body_insns += 2;
  a.Bind(skip_instret);
  a.Csrr(22, 0xB02);       // s6 = minstret_after

  a.Sub(23, 22, 18);       // s7 = s6 - s2 (expected = 1 + 10 = 11)

  a.LaAbs(6, kDataBase);
  a.Sd(17, 6, 0);          // data[0] = fail sentinel (must be 0)
  a.Sd(16, 6, 8);          // data[1] = ok counter (must be 2)
  a.Sd(23, 6, 16);         // data[2] = minstret delta (must be 11)
  a.Sd(15, 6, 24);         // data[3] = lui+addi result (0x12345067)
  a.Sd(20, 6, 32);         // data[4] = auipc+ld result (0x2a)
  a.Sd(21, 6, 40);         // data[5] = sh2add+ld result (0x2a)
  a.EmitExit();

  *expected_instret_delta = uint64_t(1 + body_insns);
  return a.Bytes();
}

// Phase 5: Trap-Time De-Fusion Replay on faulting fused auipc+ld and sh2add+ld
// Kills MOSAIC_FUS2_MUTANT_NO_DEFUSE_TRAP.
struct DefuseExpect {
  uint64_t pc1_auipc_ld = 0;
  uint64_t mid_auipc = 0;
  uint64_t pc1_sh2add_ld = 0;
  uint64_t mid_sh2add = 0;
};

std::vector<uint8_t> BuildDefuseTrapProg(DefuseExpect* exp) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int trap_vec = a.NewLabel();
  const int fault1_pc0 = a.NewLabel();
  const int fault1_pc1 = a.NewLabel();
  const int after_fault1 = a.NewLabel();
  const int fault2_pc0 = a.NewLabel();
  const int fault2_pc1 = a.NewLabel();
  const int after_fault2 = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  // Install M-mode trap handler at trap_vec; use s1 (x9) as log write pointer
  a.LaLabel(5, trap_vec);
  a.Csrw(0x305, 5);        // mtvec = trap_vec
  a.LaAbs(9, kDataBase);   // s1 = log base (data[0..7])

  // ---- Fault 1: fused auipc a5, 0x10000; ld a5, 0(a5) ----
  // Pre-load a5 with sentinel 0x555 so we prove auipc updated a5 before ld trapped!
  a.LaLabel(10, after_fault1); // a0 = resume PC for trap handler
  a.Addi(15, 0, 0x555);
  a.Align8();
  a.Bind(fault1_pc0);
  a.Auipc(15, 0x10000);    // a5 = pc0 + 0x1000_0000 (unmapped, 8B-aligned)
  a.Bind(fault1_pc1);
  a.Ld(15, 15, 0);         // MUST trap with mepc == fault1_pc1, mcause == 5, a5 == pc0 + 0x10000000!
  a.Bind(after_fault1);

  // ---- Fault 2: fused sh2add a5, a1, a2; ld a5, 0(a5) ----
  a.LaLabel(10, after_fault2);
  a.Lui(11, 0x04000);      // a1 = 0x0400_0000 -> a1<<2 = 0x1000_0000
  a.LaAbs(12, kRamBase);   // a2 = 0x8000_0000 -> a2 + (a1<<2) = 0x9000_0000
  a.Addi(15, 0, 0x777);    // sentinel
  a.Align8();
  a.Bind(fault2_pc0);
  a.Sh2Add(15, 11, 12);    // a5 = kFaultPa (0x9000_0000)
  a.Bind(fault2_pc1);
  a.Ld(15, 15, 0);         // MUST trap with mepc == fault2_pc1, mcause == 5, a5 == kFaultPa!
  a.Bind(after_fault2);

  a.EmitExit();

  // Trap handler: log {mepc, mcause, a5} to *s1, advance s1 += 24, mepc = a0, mret
  a.Align8();
  a.Bind(trap_vec);
  a.Csrr(28, 0x341);       // t3 = mepc
  a.Csrr(29, 0x342);       // t4 = mcause
  a.Sd(28, 9, 0);
  a.Sd(29, 9, 8);
  a.Sd(15, 9, 16);         // a5 at trap entry!
  a.Addi(9, 9, 24);
  a.Csrw(0x341, 10);       // mepc = a0 (resume after faulting pair)
  a.Mret();

  exp->pc1_auipc_ld = a.LabelPc(fault1_pc1);
  exp->mid_auipc = a.LabelPc(fault1_pc0) + 0x10000000ull;
  exp->pc1_sh2add_ld = a.LabelPc(fault2_pc1);
  exp->mid_sh2add = kFaultPa;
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
    // ---- Phase 1: Loop Buffer Coherency (kills MOSAIC_FE_MUTANT_LBUF_STALE)
    RunCfg p1_cfg;
    const auto p1_img = BuildLoopBufCoherencyProg(&p1_cfg);
    const RunResult p1 = RunProgram(p1_img, p1_cfg);
    const bool p1_ok = p1.finished && p1.dma_fired &&
                       p1.data[0] == 16 && p1.data[1] == 80 && p1.data[2] == 112 &&
                       p1.squash_nc == 0 && p1.squash_under == 0;
    reporter.Check(p1_ok,
                   "wave10d4-lbuf-coherency: pass1=" + std::to_string(p1.data[0]) + "/16" +
                   " fencei=" + std::to_string(p1.data[1]) + "/80" +
                   " dma=" + std::to_string(p1.data[2]) + "/112");

    // ---- Phase 2: FTQ Execute-Time Recovery (kills MOSAIC_FE_MUTANT_FTQ_NO_RECOVER)
    RunCfg p2_cfg;
    const auto p2_img = BuildFtqRecoveryProg(&p2_cfg);
    const RunResult p2 = RunProgram(p2_img, p2_cfg);
    const bool p2_ok = p2.finished && p2.reg_x11 == 24 &&
                       p2.saw_right_fetch && p2.br_mispred > 0 &&
                       p2.stale_ftq_fetches == 0 &&
                       p2.squash_nc == 0 && p2.squash_under == 0;
    reporter.Check(p2_ok,
                   "wave10d4-ftq-recover: fin=" + std::to_string(p2.finished) +
                   " right=" + std::to_string(p2.saw_right_fetch) +
                   " x11=" + std::to_string(p2.reg_x11) + "/24" +
                   " mispred=" + std::to_string(p2.br_mispred) +
                   " stale_ftq=" + std::to_string(p2.stale_ftq_fetches));

    // ---- Phase 3 & 4: cmp+br pc1 target + exact minstret
    // Kills MOSAIC_FUS2_MUTANT_CMPBR_PC0 & MOSAIC_FUS2_MUTANT_INSTRET_ONE
    uint64_t exp_instret = 0;
    const auto p34_img = BuildFusionTargetAndInstretProg(&exp_instret);
    const RunResult p34 = RunProgram(p34_img, RunCfg{});
    const bool p3_ok = p34.finished && p34.data[0] == 0 && p34.data[1] == 2 &&
                       p34.data[3] == 0x12345067ull && p34.data[4] == 0x2a &&
                       p34.data[5] == 0x2a &&
                       p34.squash_nc == 0 && p34.squash_under == 0;
    reporter.Check(p3_ok,
                   "wave10d4-fus2-cmpbr-pc1: poison=" + std::to_string(p34.data[0]) + "/0" +
                   " ok=" + std::to_string(p34.data[1]) + "/2" +
                   " lui=" + mosaic::Hex(p34.data[3]) +
                   " ld=" + std::to_string(p34.data[4]) + "/" + std::to_string(p34.data[5]));

    const bool p4_ok = p34.finished && (p34.data[2] == exp_instret);
    reporter.Check(p4_ok,
                   "wave10d4-fus2-instret: got=" + std::to_string(p34.data[2]) +
                   " exp=" + std::to_string(exp_instret));

    // ---- Phase 5: Trap-Time De-Fusion Replay (kills MOSAIC_FUS2_MUTANT_NO_DEFUSE_TRAP)
    DefuseExpect exp5;
    const auto p5_img = BuildDefuseTrapProg(&exp5);
    const RunResult p5 = RunProgram(p5_img, RunCfg{});
    const bool f1_ok = (p5.data[0] == exp5.pc1_auipc_ld) &&
                       (p5.data[1] == 5ull) &&
                       (p5.data[2] == exp5.mid_auipc);
    const bool f2_ok = (p5.data[3] == exp5.pc1_sh2add_ld) &&
                       (p5.data[4] == 5ull) &&
                       (p5.data[5] == exp5.mid_sh2add);
    const bool p5_ok = p5.finished && f1_ok && f2_ok &&
                       p5.squash_nc == 0 && p5.squash_under == 0;
    reporter.Check(p5_ok,
                   "wave10d4-fus2-defuse-trap: auipc_ld=(mepc=" + mosaic::Hex(p5.data[0]) +
                   "/" + mosaic::Hex(exp5.pc1_auipc_ld) +
                   ",cause=" + std::to_string(p5.data[1]) +
                   ",a5=" + mosaic::Hex(p5.data[2]) + "/" + mosaic::Hex(exp5.mid_auipc) + ")" +
                   " sh2add_ld=(mepc=" + mosaic::Hex(p5.data[3]) +
                   "/" + mosaic::Hex(exp5.pc1_sh2add_ld) +
                   ",cause=" + std::to_string(p5.data[4]) +
                   ",a5=" + mosaic::Hex(p5.data[5]) + "/" + mosaic::Hex(exp5.mid_sh2add) + ")");

    all_ok = p1_ok && p2_ok && p3_ok && p4_ok && p5_ok && (reporter.failures() == 0);
    summary = "lbuf=16/80/112 ftq_stale=" + std::to_string(p2.stale_ftq_fetches) +
              " cmpbr_ok=" + std::to_string(p34.data[1]) +
              " instret=" + std::to_string(p34.data[2]) + "/" + std::to_string(exp_instret) +
              " defuse=" + std::string((f1_ok && f2_ok) ? "PASS" : "FAIL");
  } catch (const std::exception& e) {
    reporter.Mismatch("exception", "pass", e.what());
    summary = e.what();
    all_ok = false;
  }

  return reporter.Finish(all_ok ? "PASS" : "FAIL", summary);
}
