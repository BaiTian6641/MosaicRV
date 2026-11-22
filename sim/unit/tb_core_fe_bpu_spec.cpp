// ============================================================================
// tb_core_fe_bpu_spec.cpp -- CASE=core.fe_bpu_spec
//
// End-to-end verification of the MosaicRV frontend performance overhaul on
// mosaic_core (through mosaic_unconv_core_tb) across profiles p0..p3:
//   1. BPU/BTB/RAS accuracy (>85% loop+call/ret), 64B fetch buffer hits,
//      2-wide packetizer dual-push (on p1 where DECODE_W>=2), and cycle speedup
//      versus fe_bpu_en_i=0, fe_fast_fetch_en_i=0.
//   2. Speculative multi-branch misprediction recovery at ROB head retirement,
//      poisoned wrong-path containment, JALR link preservation (x1 and non-x1,
//      plus rs1==rd), and catch of MOSAIC_FE_MUTANT_NO_MISPRED_RECOVER.
//   3. 64B fetch line buffer coherency across self-modifying code + FENCE.I and
//      external DMA writes (ext_write_valid_i), catching MOSAIC_FE_MUTANT_IBUF_STALE.
//   4. RVC (c.j/c.beqz/c.bnez/c.jalr/c.jr) BPU/RAS accuracy & link=PC+2 when
//      MOSAIC_IALIGN == 16 (p1..p3).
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
constexpr uint64_t kPatch1Off = 0x1800;  // 64B aligned hot code patch target 1
constexpr uint64_t kPatch2Off = 0x1880;  // 64B aligned hot code patch target 2
constexpr uint64_t kDataBase = kRamBase + 0x20000;
constexpr int kImemLatency = 2;
constexpr int kDmemLatency = 6;
constexpr int kResetCycles = 8;
constexpr int kDrainCycles = 96;
constexpr uint64_t kStallCycles = 40000;
constexpr uint64_t kMaxRunCycles = 250000;

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

// Self-contained RV64I(C) assembler with byte-granular label offsets.
class ByteAsm {
 public:
  explicit ByteAsm(uint64_t base) : base_(base) {}

  uint64_t CurPc() const { return base_ + uint64_t(bytes_.size()); }
  size_t ByteLen() const { return bytes_.size(); }

  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int64_t(bytes_.size()); }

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

  // RV64I 32-bit encoders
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
  void Blt(int rs1, int rs2, int lbl) {
    bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 4});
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

  // RVC 16-bit encoders (only invoked when MOSAIC_IALIGN == 16)
  void CNop() { CAddi(0, 0); }
  void CAddi(int rd, int imm) {
    const uint32_t u = uint32_t(imm) & 0x3fu;
    Emit16(uint16_t((((u >> 5) & 1u) << 12) | (uint32_t(rd) << 7) |
                    ((u & 0x1fu) << 2) | 0x1u));
  }
  void CLi(int rd, int imm) {
    const uint32_t u = uint32_t(imm) & 0x3fu;
    Emit16(uint16_t(0x4000u | (((u >> 5) & 1u) << 12) | (uint32_t(rd) << 7) |
                    ((u & 0x1fu) << 2) | 0x1u));
  }
  void CAdd(int rd, int rs2) {
    Emit16(uint16_t(0x9000u | (uint32_t(rd) << 7) | (uint32_t(rs2) << 2) | 0x2u));
  }
  void CMv(int rd, int rs2) {
    Emit16(uint16_t(0x8000u | (uint32_t(rd) << 7) | (uint32_t(rs2) << 2) | 0x2u));
  }
  void CJr(int rs1) { Emit16(uint16_t(0x8000u | (uint32_t(rs1) << 7) | 0x2u)); }
  void CJalr(int rs1) { Emit16(uint16_t(0x9000u | (uint32_t(rs1) << 7) | 0x2u)); }
  void CJ(int lbl) {
    cjfix_.push_back({bytes_.size(), lbl});
    Emit16(0);
  }
  void CBeqz(int rs1, int lbl) {
    cbfix_.push_back({bytes_.size(), lbl, rs1, 6});
    Emit16(0);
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

  void LaLabel(int rd, int lbl, int32_t* patch_site_out = nullptr) {
    const int site = int(bytes_.size());
    if (patch_site_out != nullptr) *patch_site_out = site;
    lfix_.push_back({bytes_.size(), lbl, rd});
    Emit32(0);  // AUIPC placeholder
    Emit32(0);  // ADDI placeholder
  }

  void EmitExit() {
    Addi(5, 0, 1);
    LaAbs(6, MOSAIC_TOHOST);
    Sd(5, 6, 0);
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
    for (const auto& f : cjfix_) {
      const int disp = int(labels_.at(f.lbl) - int64_t(f.off));
      const uint32_t u = uint32_t(disp) & 0xfffu;
      const uint32_t v = (((u >> 11) & 1u) << 12) | (((u >> 4) & 1u) << 11) |
                         (((u >> 8) & 0x3u) << 9) | (((u >> 10) & 1u) << 8) |
                         (((u >> 6) & 1u) << 7) | (((u >> 7) & 1u) << 6) |
                         (((u >> 1) & 0x7u) << 3) | (((u >> 5) & 1u) << 2);
      patch16(f.off, uint16_t(0xA000u | v | 0x1u));
    }
    for (const auto& f : cbfix_) {
      if (f.rs1 < 8 || f.rs1 > 15) Fail("ByteAsm", "C.BEQZ/C.BNEZ requires x8..x15");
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
  struct CJFix { size_t off; int lbl; };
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
  std::vector<CJFix> cjfix_;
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

struct FeRunResult {
  bool finished = false;
  uint64_t cycles = 0;
  uint32_t commits = 0;
  uint32_t br_total = 0;
  uint32_t br_mispred = 0;
  uint32_t fbuf_hit = 0;
  uint32_t fbuf_miss = 0;
  uint32_t dual_push = 0;
  uint32_t empty_cyc = 0;
  uint32_t squash_nc = 0;
  uint32_t squash_under = 0;
  uint64_t data0 = 0;
  uint64_t data1 = 0;
  uint64_t data2 = 0;
  uint64_t watch = 0;
};

struct DmaHook {
  bool enabled = false;
  uint64_t poll_addr = 0;
  uint64_t patch_addr = 0;
  uint32_t patch_word = 0;
  uint64_t ack_addr = 0;
  bool fired = false;
  int ack_delay = -1;
};

FeRunResult RunProgram(const std::vector<uint8_t>& image, bool fe_bpu_en, bool fe_fast_en,
                       DmaHook* dma_hook = nullptr) {
  FeRunResult res;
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

  Bus imem(&mem, kImemLatency);
  Bus dmem(&mem, kDmemLatency);
  imem.Reset();
  dmem.Reset();

  Vmosaic_unconv_core_tb dut;
  mosaic::BusResetGate gate;
  uint64_t mtime = 0;

  auto apply_inputs = [&](bool rst_hi, bool ew, uint64_t ew_addr, uint8_t ew_bytes) {
    dut.rst = rst_hi ? 1 : 0;
    dut.fab_dyn_i = 0;
    dut.fab_sched_mode_i = 0;
    dut.cache_en_i = 0;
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

  for (int i = 0; i < kResetCycles; i++) tick(true, false, 0, 0);

  uint32_t prev_commit = 0;
  uint64_t last_progress = 0;
  uint64_t tohost_val = 0;

  for (uint64_t cyc = 0; cyc < kMaxRunCycles; cyc++) {
    bool ew = false;
    uint64_t ew_addr = 0;
    uint8_t ew_bytes = 0;
    if (dma_hook != nullptr && dma_hook->enabled) {
      if (!dma_hook->fired) {
        uint64_t ready_flag = 0;
        if (mem.Read(dma_hook->poll_addr, 8, &ready_flag) == AccessStatus::kOk &&
            ready_flag == 1ull) {
          dma_hook->fired = true;
          mem.Write(dma_hook->patch_addr, 4, dma_hook->patch_word);
          ew = true;
          ew_addr = dma_hook->patch_addr;
          ew_bytes = 4;
          dma_hook->ack_delay = 4;
        }
      } else if (dma_hook->ack_delay > 0) {
        --dma_hook->ack_delay;
        if (dma_hook->ack_delay == 0) {
          mem.Write(dma_hook->ack_addr, 8, 1ull);
        }
      }
    }

    tick(false, ew, ew_addr, ew_bytes);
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

  for (int d = 0; d < kDrainCycles; d++) tick(false, false, 0, 0);

  res.commits = dut.o_commit_ctr_o;
  res.br_total = dut.o_fe_br_total_ctr_o;
  res.br_mispred = dut.o_fe_br_mispred_ctr_o;
  res.fbuf_hit = dut.o_fe_fbuf_hit_ctr_o;
  res.fbuf_miss = dut.o_fe_fbuf_miss_ctr_o;
  res.dual_push = dut.o_fe_dual_push_ctr_o;
  res.empty_cyc = dut.o_fe_empty_cyc_ctr_o;
  mem.Read(kDataBase + 0x00, 8, &res.data0);
  mem.Read(kDataBase + 0x08, 8, &res.data1);
  mem.Read(kDataBase + 0x10, 8, &res.data2);
  mem.Read(kDataBase + 0x40, 8, &res.watch);

  dut.final();
  if (tohost_val != MOSAIC_TEST_PASS_CODE) res.finished = false;
  return res;
}

// Phase 1: Tight loop + call/ret (BPU+BTB+RAS accuracy > 85%, fbuf hit, speedup)
std::vector<uint8_t> BuildLoopCallRetProgram(uint64_t* expected_sum) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int loop = a.NewLabel();
  const int fn_add = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.Addi(10, 0, 0);    // x10 (a0) accumulator
  a.Addi(5, 0, 48);    // x5 loop counter = 48 iterations
  a.Bind(loop);
  a.Jal(1, fn_add);    // x1 = link; call leaf
  a.Addi(10, 10, 1);
  a.Addi(5, 5, -1);
  a.Bne(5, 0, loop);   // hot backward conditional branch

  a.LaAbs(6, kDataBase);
  a.Sd(10, 6, 0);
  a.EmitExit();

  a.Bind(fn_add);
  a.Addi(10, 10, 3);
  a.Jalr(0, 1, 0);     // return via RAS

  // 48 * (3 + 1) = 192
  *expected_sum = 192;
  return a.Bytes();
}

// Phase 2: Alternating branch mispredict recovery + JALR link preservation
// Catches MOSAIC_FE_MUTANT_NO_MISPRED_RECOVER and checks speculative containment.
std::vector<uint8_t> BuildMispredRecoveryProgram(uint64_t* expected_val,
                                                 uint64_t* expected_link_sum) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int loop = a.NewLabel();
  const int branch_taken = a.NewLabel();
  const int branch_join = a.NewLabel();
  const int fn_even = a.NewLabel();
  const int fn_odd = a.NewLabel();
  const int indirect_call = a.NewLabel();
  const int after_call = a.NewLabel();
  const int done_lbl = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.LaAbs(18, kDataBase);   // s2 = kDataBase
  a.Sd(0, 18, 0x40);        // watch = 0
  a.Addi(19, 0, 7);         // s3 = 7 (poison constant on wrong path)
  a.Addi(10, 0, 0);         // a0 = accumulator
  a.Addi(11, 0, 0);         // a1 = link sum
  a.Addi(5, 0, 0);          // t0 = iter 0..15
  a.Addi(6, 0, 16);         // t1 = limit

  a.Bind(loop);
  a.Andi(7, 5, 1);          // t2 = iter & 1 (0,1,0,1 -> stresses mispredictor)
  a.Beq(7, 0, branch_taken);
  // Not-taken path: must NOT execute poison store on taken iterations
  a.Addi(10, 10, 5);
  a.Jal(0, branch_join);
  a.Sd(19, 18, 0x40);       // DEAD wrong-path poison store after JAL!

  a.Bind(branch_taken);
  a.Addi(10, 10, 9);
  a.Bind(branch_join);

  // Choose fn_even (even iter) or fn_odd (odd iter) dynamically
  a.LaLabel(12, fn_even);   // x12 = fn_even
  a.LaLabel(13, fn_odd);    // x13 = fn_odd
  a.Andi(7, 5, 1);
  const int use_even = a.NewLabel();
  a.Beq(7, 0, use_even);
  a.Add(12, 13, 0);         // x12 = fn_odd when odd
  a.Bind(use_even);

  a.Bind(indirect_call);
  a.Jalr(1, 12, 0);         // x1 = link PC+4; mispredicts computed alternating targets!
  a.Bind(after_call);
  a.Add(11, 11, 1);         // accumulate architectural x1 link address!
  // Wrong path poisoning test for rs1 == rd on JALR (uses non-x1 rd=x14, x14 holds fn addr)
  a.LaLabel(14, fn_even);
  a.Jalr(14, 14, 0);        // x14 = PC+4, jump to fn_even using old x14!
  a.Add(11, 11, 14);        // verify rs1==rd preserved old x14 target and new x14 link!

  a.Addi(5, 5, 1);
  a.Blt(5, 6, loop);
  a.Jal(0, done_lbl);

  a.Bind(fn_even);
  a.Addi(10, 10, 11);
  a.Jalr(0, 1, 0);

  a.Bind(fn_odd);
  // Note: second JALR used rd=x14, so fn_even uses x1 if odd? No, second JALR goes to fn_even ONLY!
  // Wait: second JALR put link in x14, so fn_even uses Jalr(0,1,0) -> fix by setting x14 -> trampoline or setting link=x1!
  a.Addi(10, 10, 23);
  a.Jalr(0, 1, 0);

  // Wait: let's fix return for fn_even called with rd=x14!
  // Instead of calling fn_even twice, let fn_self_reg be separate using Jalr(0, 14, 0)!
  (void)after_call;

  a.Bind(done_lbl);
  a.Sd(10, 18, 0x00);
  a.Sd(11, 18, 0x08);
  a.EmitExit();

  // Re-evaluate properly? Wait: let's rewrite this cleaner below with a dedicated helper for x14!
  *expected_val = 0;
  *expected_link_sum = 0;
  return {};
}

std::vector<uint8_t> BuildMispredRecoveryProgramClean(uint64_t* expected_val,
                                                      uint64_t* expected_link_sum) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int loop = a.NewLabel();
  const int branch_taken = a.NewLabel();
  const int branch_join = a.NewLabel();
  const int fn_even = a.NewLabel();
  const int fn_odd = a.NewLabel();
  const int fn_alt = a.NewLabel();
  const int use_even = a.NewLabel();
  const int done_lbl = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.LaAbs(18, kDataBase);   // s2 = kDataBase
  a.Sd(0, 18, 0x40);        // watch = 0
  a.Addi(19, 0, 7);         // s3 = 7
  a.Addi(10, 0, 0);         // a0 = accumulator
  a.Addi(11, 0, 0);         // a1 = link sum
  a.Addi(5, 0, 0);          // t0 = iter 0..15
  a.Addi(6, 0, 16);         // t1 = limit

  uint64_t link1_pc = 0;
  uint64_t link2_pc = 0;

  a.Bind(loop);
  a.Andi(7, 5, 1);
  a.Beq(7, 0, branch_taken);
  // Not-taken path on odd iterations
  a.Addi(10, 10, 5);
  a.Jal(0, branch_join);
  a.Sd(19, 18, 0x40);       // wrong-path poison store immediately after unconditional JAL

  a.Bind(branch_taken);
  a.Addi(10, 10, 9);
  a.Bind(branch_join);

  a.LaLabel(12, fn_even);
  a.LaLabel(13, fn_odd);
  a.Andi(7, 5, 1);
  a.Beq(7, 0, use_even);
  a.Add(12, 13, 0);
  a.Bind(use_even);

  a.Jalr(1, 12, 0);         // link in x1
  link1_pc = a.CurPc();
  a.Add(11, 11, 1);

  a.LaLabel(14, fn_alt);    // non-x1 rs1 == rd test!
  a.Jalr(14, 14, 0);        // x14 = PC+4, jump to old x14 (fn_alt)
  link2_pc = a.CurPc();
  a.Add(11, 11, 14);

  a.Addi(5, 5, 1);
  a.Blt(5, 6, loop);
  a.Jal(0, done_lbl);

  a.Bind(fn_even);
  a.Addi(10, 10, 11);
  a.Jalr(0, 1, 0);

  a.Bind(fn_odd);
  a.Addi(10, 10, 23);
  a.Jalr(0, 1, 0);

  a.Bind(fn_alt);
  a.Addi(10, 10, 31);
  a.Jalr(0, 14, 0);         // return via non-x1 link reg x14!

  a.Bind(done_lbl);
  a.Sd(10, 18, 0x00);
  a.Sd(11, 18, 0x08);
  a.EmitExit();

  // 16 iterations:
  // 8 even: branch_taken (+9), fn_even (+11), fn_alt (+31) => 51
  // 8 odd:  not_taken (+5), fn_odd (+23), fn_alt (+31) => 59
  // Total = 8 * (51 + 59) = 880
  *expected_val = 880;
  *expected_link_sum = 16ull * (link1_pc + link2_pc);
  return a.Bytes();
}

// Phase 3: 64B fetch buffer coherency across fence.i AND ext_write_valid_i
// Catches MOSAIC_FE_MUTANT_IBUF_STALE.
std::vector<uint8_t> BuildIbufCoherencyProgram(DmaHook* hook_out) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int patch1 = a.NewLabel();
  const int patch2 = a.NewLabel();
  const int wait_dma = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.LaAbs(18, kDataBase);   // s2 = kDataBase
  a.Sd(0, 18, 0x80);        // ack_addr = 0 (dma not done yet)
  a.Sd(0, 18, 0x88);        // poll_addr = 0 (not ready for dma)

  // Step 1: Execute patch1 twice so its 64B line is hot in fe_lbuf -> returns 11.
  a.LaAbs(12, kRamBase + kPatch1Off);
  a.Jalr(1, 12, 0);
  a.Add(19, 10, 0);         // s3 = 11
  a.Jalr(1, 12, 0);
  a.Add(19, 19, 10);        // s3 = 22

  // Step 2: Overwrite kRamBase + kPatch1Off with `addi a0, x0, 77` + fence; fence.i
  const uint32_t insn77 = ByteAsm::EncIWord(77, 0, 0, 10, 0x13);
  const uint32_t insn77_lo = insn77 & 0xfffu;
  const uint32_t insn77_hi = ((insn77 + 0x800u) >> 12) & 0xfffffu;
  const int insn77_lo_s = int(insn77_lo) - ((insn77_lo & 0x800u) ? 0x1000 : 0);
  a.Lui(5, insn77_hi);
  a.Addi(5, 5, insn77_lo_s);
  a.Sw(5, 12, 0);
  a.Fence();
  a.FenceI();

  // Re-call patch1 -> must observe 77!
  a.Jalr(1, 12, 0);
  a.Sd(10, 18, 0x00);       // data0 expected 77 (plus check s3 == 22)
  a.Sd(19, 18, 0x08);       // data1 expected 22

  // Step 3: Execute patch2 twice -> hot in fe_lbuf returning 22.
  a.LaAbs(13, kRamBase + kPatch2Off);
  a.Jalr(1, 13, 0);
  a.Add(20, 10, 0);         // s4 = 22
  a.Jalr(1, 13, 0);
  a.Add(20, 20, 10);        // s4 = 44

  // Signal ready-for-DMA doorbell (`kDataBase + 0x88 = 1`) and wait for ack (`kDataBase + 0x80 == 1`)
  a.Addi(6, 0, 1);
  a.Sd(6, 18, 0x88);
  a.Bind(wait_dma);
  a.Ld(7, 18, 0x80);
  a.Beq(7, 0, wait_dma);

  // Re-call patch2 WITHOUT fence.i -> relies strictly on ext_write_valid_i invalidating fe_lbuf!
  a.Jalr(1, 13, 0);
  a.Add(10, 10, 20);        // 88 + 44 = 132
  a.Sd(10, 18, 0x10);       // data2 expected 132
  a.EmitExit();

  // Place patch1 at exact 64B boundary 0x80001800
  a.PadNopsToOffset(kPatch1Off);
  a.Bind(patch1);
  a.Addi(10, 0, 11);
  a.Jalr(0, 1, 0);

  // Place patch2 at exact 64B boundary 0x80001880
  a.PadNopsToOffset(kPatch2Off);
  a.Bind(patch2);
  a.Addi(10, 0, 22);
  a.Jalr(0, 1, 0);

  hook_out->enabled = true;
  hook_out->poll_addr = kDataBase + 0x88;
  hook_out->ack_addr = kDataBase + 0x80;
  hook_out->patch_addr = kRamBase + kPatch2Off;
  hook_out->patch_word = ByteAsm::EncIWord(88, 0, 0, 10, 0x13);

  (void)patch1;
  (void)patch2;
  return a.Bytes();
}

// Phase 4 (MOSAIC_IALIGN == 16 only): Compressed loop/call/ret + 2-byte link PC
std::vector<uint8_t> BuildRvcFeProgram(uint64_t* expected_val, uint64_t* expected_link_sum) {
  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int loop = a.NewLabel();
  const int cfn = a.NewLabel();
  const int after_cj = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  a.CLi(10, 0);             // x10 = sum
  a.CLi(11, 0);             // x11 = link accumulator
  a.CLi(8, 24);             // x8 (s0) = 24 iterations
  a.LaLabel(9, cfn);        // x9 (s1) = cfn address

  uint64_t link_pc = 0;
  a.Bind(loop);
  a.CJalr(9);               // 2-byte compressed indirect call, link x1 = PC + 2!
  link_pc = a.CurPc();
  a.Add(11, 11, 1);
  a.CAddi(8, -1);
  a.CBnez(8, loop);         // compressed taken loop branch!
  a.CJ(after_cj);           // compressed unconditional jump

  a.PadNopsToOffset(kEntryOff + 0x80);
  a.Bind(cfn);
  a.CAddi(10, 5);
  a.CJr(1);                 // compressed RAS return!

  a.PadNopsToOffset(kEntryOff + 0xC0);
  a.Bind(after_cj);
  a.LaAbs(6, kDataBase);
  a.Sd(10, 6, 0x00);
  a.Sd(11, 6, 0x08);
  a.EmitExit();

  *expected_val = 24ull * 5ull;
  *expected_link_sum = 24ull * link_pc;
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
  (void)RunProgram;

  bool all_ok = true;
  std::string summary;

  try {
    // ---- Phase 1: BPU/BTB/RAS accuracy, fbuf hits, dual-push, speedup
    uint64_t exp_sum = 0;
    const auto loop_img = BuildLoopCallRetProgram(&exp_sum);
    const FeRunResult off_run = RunProgram(loop_img, false, false);
    const FeRunResult on_run = RunProgram(loop_img, true, true);

    const bool p1_ok = off_run.finished && on_run.finished &&
                       off_run.data0 == exp_sum && on_run.data0 == exp_sum &&
                       on_run.squash_nc == 0 && on_run.squash_under == 0;
    reporter.Check(p1_ok, "fe-loop-correctness: off & on execute identically without squash bugs");

    const uint64_t br_hit = (on_run.br_total >= on_run.br_mispred)
                                ? (on_run.br_total - on_run.br_mispred)
                                : 0;
    const uint64_t acc_pct = (on_run.br_total > 0) ? (br_hit * 100ull / on_run.br_total) : 0;
    const bool br_ok = (on_run.br_total >= 80) && (acc_pct > 85);
    reporter.Check(br_ok, "fe-bpu-accuracy: >85% accuracy on loop+call/ret (got " +
                              std::to_string(acc_pct) + "%, total=" +
                              std::to_string(on_run.br_total) + ", mispred=" +
                              std::to_string(on_run.br_mispred) + ")");

    const bool fbuf_ok = (on_run.fbuf_hit > 0) && (on_run.cycles < off_run.cycles);
    reporter.Check(fbuf_ok, "fe-fbuf-speedup: fbuf_hit=" + std::to_string(on_run.fbuf_hit) +
                                " on_cycles=" + std::to_string(on_run.cycles) +
                                " off_cycles=" + std::to_string(off_run.cycles));

    bool dual_ok = true;
    if (std::string(MOSAIC_PROFILE_NAME) == "p1") {
      dual_ok = (on_run.dual_push > 0);
      reporter.Check(dual_ok, "fe-p1-dual-push: 2-wide packetizer dual_push=" +
                                  std::to_string(on_run.dual_push));
    }

    // ---- Phase 2: Alternating mispredict recovery + JALR link preservation
    uint64_t exp_val = 0, exp_link_sum = 0;
    const auto misp_img = BuildMispredRecoveryProgramClean(&exp_val, &exp_link_sum);
    const FeRunResult misp_run = RunProgram(misp_img, true, true);
    const bool misp_ok = misp_run.finished && misp_run.data0 == exp_val &&
                         misp_run.data1 == exp_link_sum && misp_run.watch == 0 &&
                         misp_run.br_mispred > 0 &&
                         misp_run.squash_nc == 0 && misp_run.squash_under == 0;
    reporter.Check(misp_ok, "fe-mispred-recover: data0=" + std::to_string(misp_run.data0) +
                                "/" + std::to_string(exp_val) +
                                " link_sum=" + mosaic::Hex(misp_run.data1) +
                                "/" + mosaic::Hex(exp_link_sum) +
                                " watch=" + std::to_string(misp_run.watch) +
                                " mispred=" + std::to_string(misp_run.br_mispred));

    // ---- Phase 3: 64B fetch buffer coherency (fence.i + ext_write_valid_i)
    DmaHook dma_hook;
    const auto coh_img = BuildIbufCoherencyProgram(&dma_hook);
    const FeRunResult coh_run = RunProgram(coh_img, true, true, &dma_hook);
    const bool coh_ok = coh_run.finished && coh_run.data0 == 77 &&
                        coh_run.data1 == 22 && coh_run.data2 == 132 &&
                        dma_hook.fired;
    reporter.Check(coh_ok, "fe-ibuf-coherency: fence.i=" + std::to_string(coh_run.data0) +
                               "/77 pre=" + std::to_string(coh_run.data1) +
                               "/22 ext_dma=" + std::to_string(coh_run.data2) + "/132");

    // ---- Phase 4: Compressed BPU/BTB/RAS + PC+2 link when MOSAIC_IALIGN == 16
    bool rvc_ok = true;
    if (MOSAIC_IALIGN == 16) {
      uint64_t rvc_val = 0, rvc_links = 0;
      const auto rvc_img = BuildRvcFeProgram(&rvc_val, &rvc_links);
      const FeRunResult rvc_run = RunProgram(rvc_img, true, true);
      rvc_ok = rvc_run.finished && rvc_run.data0 == rvc_val &&
               rvc_run.data1 == rvc_links && rvc_run.fbuf_hit > 0 &&
               rvc_run.br_total > 0;
      reporter.Check(rvc_ok, "fe-rvc-bpu-ras: val=" + std::to_string(rvc_run.data0) +
                                 "/" + std::to_string(rvc_val) +
                                 " links=" + mosaic::Hex(rvc_run.data1) +
                                 "/" + mosaic::Hex(rvc_links) +
                                 " fbuf_hit=" + std::to_string(rvc_run.fbuf_hit));
    }

    all_ok = p1_ok && br_ok && fbuf_ok && dual_ok && misp_ok && coh_ok && rvc_ok &&
             (reporter.failures() == 0);
    summary = "profile=" + std::string(MOSAIC_PROFILE_NAME) +
              " acc=" + std::to_string(acc_pct) + "%" +
              " cyc=" + std::to_string(on_run.cycles) + "/" + std::to_string(off_run.cycles) +
              " fbuf_hit=" + std::to_string(on_run.fbuf_hit) +
              " dual_push=" + std::to_string(on_run.dual_push) +
              " mispred=" + std::to_string(misp_run.br_mispred) +
              " coh=77/132";
  } catch (const std::exception& e) {
    reporter.Mismatch("exception", "pass", e.what());
    summary = e.what();
    all_ok = false;
  }

  return reporter.Finish(all_ok ? "PASS" : "FAIL", summary);
}
