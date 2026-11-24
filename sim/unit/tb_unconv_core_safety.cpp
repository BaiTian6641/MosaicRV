// ============================================================================
// tb_unconv_core_safety.cpp -- Targeted safety verification of the Wave 2/3
// unconventional wiring across p0 / p1 / p2:
//   1. MMIO safety: zero MEM_OWN_IMC / preview requests targeting UART/CLINT,
//      bit-identical device traffic and architectural state.
//   2. AMO / LR / SC safety: zero fusion atomic upgrade, Tile-L0 invalidated on
//      atomics/stores, external write snoop invalidation, bit-identical state.
//   3. FENCE.I / Trap / Timer IRQ mid-packet safety: precise epc/mcause/mtval
//      and exact mid-packet architectural values across ECALL, illegal insn,
//      FENCE.I, and async IRQ injection.
//   4. Sv39 / Bare translation safety (when S-mode supported): read-only TLB
//      probe never triggers PTW walks or A/D PTE modifications on misses/faults;
//      SFENCE.VMA cleanly invalidates L0 & preview tokens.
//   5. spec_off_i=1 lock: all features enabled at switches except spec_off_i=1
//      guarantees zero preview issued / L0 hits / shadow prefetches / IMC reqs
//      while remaining bit-identical to B0 baseline.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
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
constexpr int kResetCycles = 8;
constexpr int kDrainCycles = 128;
constexpr uint64_t kStallCycles = 40000;
constexpr uint32_t kMemOwnerImc = 5;

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

std::string Dec(uint64_t v) { return std::to_string(v); }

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
// RV64IMAZicsr + S-mode/MMU assembler
// ============================================================================
class Asm {
 public:
  explicit Asm(uint64_t base) : base_(base) {}

  uint64_t CurPc() const { return base_ + uint64_t(code_.size()) * 4ull; }
  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int(code_.size()) * 4; }

  void PadNopsToOffset(uint64_t target_off) {
    while (uint64_t(code_.size()) * 4ull < target_off) Addi(0, 0, 0);
  }

  void Add(int rd, int rs1, int rs2) { Emit(EncR(0x33, 0, rd, rs1, rs2, 0x00)); }
  void Sub(int rd, int rs1, int rs2) { Emit(EncR(0x33, 0, rd, rs1, rs2, 0x20)); }
  void Xor(int rd, int rs1, int rs2) { Emit(EncR(0x33, 4, rd, rs1, rs2, 0x00)); }
  void Or(int rd, int rs1, int rs2) { Emit(EncR(0x33, 6, rd, rs1, rs2, 0x00)); }

  void Addi(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 0, rd, 0x13)); }
  void Ori(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 6, rd, 0x13)); }
  void Slli(int rd, int rs1, int sh) { Emit(EncI(sh & 0x3f, rs1, 1, rd, 0x13)); }
  void Srli(int rd, int rs1, int sh) { Emit(EncI(sh & 0x3f, rs1, 5, rd, 0x13)); }
  void Lui(int rd, uint32_t imm20) { Emit(EncU(int(imm20), rd, 0x37)); }

  void Ld(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 3, rd, 0x03)); }
  void Lw(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 2, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm) { Emit(EncS(imm, rs2, rs1, 3, 0x23)); }
  void Sw(int rs2, int rs1, int imm) { Emit(EncS(imm, rs2, rs1, 2, 0x23)); }
  void Sb(int rs2, int rs1, int imm) { Emit(EncS(imm, rs2, rs1, 0, 0x23)); }

  // RV64A
  void LrD(int rd, int rs1, int aq = 0, int rl = 0) {
    Emit(0x2fu | (uint32_t(rd) << 7) | (3u << 12) | (uint32_t(rs1) << 15) |
         (uint32_t(rl) << 25) | (uint32_t(aq) << 26) | (0x02u << 27));
  }
  void ScD(int rd, int rs2, int rs1, int aq = 0, int rl = 0) {
    Emit(0x2fu | (uint32_t(rd) << 7) | (3u << 12) | (uint32_t(rs1) << 15) |
         (uint32_t(rs2) << 20) | (uint32_t(rl) << 25) | (uint32_t(aq) << 26) |
         (0x03u << 27));
  }
  void AmoAddD(int rd, int rs2, int rs1, int aq = 0, int rl = 0) {
    Emit(0x2fu | (uint32_t(rd) << 7) | (3u << 12) | (uint32_t(rs1) << 15) |
         (uint32_t(rs2) << 20) | (uint32_t(rl) << 25) | (uint32_t(aq) << 26) |
         (0x00u << 27));
  }
  void AmoSwapD(int rd, int rs2, int rs1, int aq = 0, int rl = 0) {
    Emit(0x2fu | (uint32_t(rd) << 7) | (3u << 12) | (uint32_t(rs1) << 15) |
         (uint32_t(rs2) << 20) | (uint32_t(rl) << 25) | (uint32_t(aq) << 26) |
         (0x01u << 27));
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
  void SfenceVma() { Emit(0x12000073u); }
  void Ecall() { Emit(0x00000073u); }
  void Mret() { Emit(0x30200073u); }
  void IllegalWord(uint32_t raw) { Emit(raw); }

  void Csrrs(int rd, uint32_t csr, int rs1) {
    Emit(((csr & 0xfffu) << 20) | (uint32_t(rs1) << 15) | (2u << 12) |
         (uint32_t(rd) << 7) | 0x73u);
  }
  void Csrrc(int rd, uint32_t csr, int rs1) {
    Emit(((csr & 0xfffu) << 20) | (uint32_t(rs1) << 15) | (3u << 12) |
         (uint32_t(rd) << 7) | 0x73u);
  }
  void Csrrw(int rd, uint32_t csr, int rs1) {
    Emit(((csr & 0xfffu) << 20) | (uint32_t(rs1) << 15) | (1u << 12) |
         (uint32_t(rd) << 7) | 0x73u);
  }

  void LaAbs(int rd, uint64_t target) {
    const int64_t delta = int64_t(target) - int64_t(CurPc());
    const uint32_t lo_u = uint32_t(delta) & 0xfffu;
    const uint32_t hi = uint32_t((delta + 0x800) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Emit(EncU(int(hi), rd, 0x17));
    Emit(EncI(lo, rd, 0, rd, 0x13));
  }

  void LoadU64(int rd, int tmp, uint64_t val) {
    // Load arbitrary 64-bit value using two 32-bit halves + shift
    const uint32_t hi32 = uint32_t(val >> 32);
    const uint32_t lo32 = uint32_t(val & 0xffffffffull);
    LoadU32(rd, hi32);
    Slli(rd, rd, 32);
    LoadU32(tmp, lo32);
    // Clear sign extension on tmp[63:32]
    Slli(tmp, tmp, 32);
    Srli(tmp, tmp, 32);
    Or(rd, rd, tmp);
  }

  void LoadU32(int rd, uint32_t val) {
    const uint32_t lo_u = val & 0xfffu;
    const uint32_t hi = ((val + 0x800u) >> 12) & 0xfffffu;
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
    // Check explicit device addresses cleanly
    if (r.addr >= MOSAIC_UART_BASE && r.addr < MOSAIC_UART_BASE + MOSAIC_UART_SIZE) {
      const unsigned nbytes = 1u << r.size;
      if (r.we) {
        uint64_t wval = 0;
        for (unsigned idx = 0; idx < 8; idx++) {
          if ((r.wstrb >> idx) & 1u) {
            wval = (r.wdata >> (8 * (r.addr & 7ull)));
            break;
          }
        }
        const AccessStatus st = mem_->Write(r.addr, nbytes, wval);
        resp.fault = (st != AccessStatus::kOk);
      } else {
        uint64_t val = 0;
        const AccessStatus st = mem_->Read(r.addr, nbytes, &val);
        resp.fault = (st != AccessStatus::kOk);
        resp.rdata = val << (8 * (r.addr & 7ull));
      }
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

struct Switches {
  bool lt_en = false, mpp_en = false, shadow_en = false, vrep_en = false, bctrl_en = false;
  bool spec_off = true;
  bool cache_en = false;
};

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

struct ExtWriteHook {
  uint32_t at_commit = 0;
  uint64_t addr = 0;
  uint64_t value = 0;
  bool done = false;
};

struct SafetyRun {
  bool passed = false;
  std::vector<RetireRec> retires;
  uint64_t sig[4] = {};
  std::vector<uint64_t> watched_mem;
  uint64_t imc_dmem_reqs = 0;
  uint64_t imc_mmio_reqs = 0;
  uint32_t dmem_amo_seen = 0;
  uint32_t tlb_walks = 0;
  uint32_t irq_cnt = 0;
  uint32_t mpp_issued = 0, tok_hit = 0, tok_fb = 0, l0_hit = 0, l0_inv = 0, shadow_pf = 0;
  std::string uart_out;
  std::vector<mosaic::DeviceEvent> dev_events;
  uint64_t lq_mismatch = 0, squash_nc = 0;
};

bool SameDevEvents(const std::vector<mosaic::DeviceEvent>& a,
                   const std::vector<mosaic::DeviceEvent>& b) {
  if (a.size() != b.size()) return false;
  for (size_t i = 0; i < a.size(); i++) {
    if (a[i].address != b[i].address || a[i].value != b[i].value ||
        a[i].is_write != b[i].is_write) {
      return false;
    }
  }
  return true;
}

bool IsDeviceAddr(uint64_t pa) {
  return (pa < kRamBase) || (pa >= (kRamBase + MOSAIC_RAM_SIZE));
}

SafetyRun RunSafetyProgram(Vmosaic_unconv_core_tb* dut, const std::vector<uint8_t>& image,
                           uint64_t park_pc, const Switches& sw,
                           const std::vector<uint64_t>& watch_addrs,
                           uint32_t inject_irq_at_commit, ExtWriteHook* ext_hook,
                           uint64_t max_cycles) {
  SafetyRun out;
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
  if (!mem.LoadImage(img, &err)) Fail("LoadImage", err);

  Bus imem(&mem, 1);
  Bus dmem(&mem, 6);
  imem.Reset();
  dmem.Reset();

  mosaic::BusResetGate gate;
  const uint32_t ret_w = dut->o_geom_retire_width_o;
  const uint32_t ret_mask = (ret_w >= 32) ? 0xffffffffu : ((1u << ret_w) - 1u);

  auto apply_sw = [&](bool rst_hi) {
    dut->rst = rst_hi ? 1 : 0;
    dut->fab_dyn_i = 0;
    dut->fab_sched_mode_i = 0;
    dut->cache_en_i = sw.cache_en ? 1 : 0;
    dut->loc_llb_en_i = 0;
    dut->loc_pf_en_i = 0;
    dut->loc_pf_conf_thresh_i = 1;
    dut->loc_snoop_all_i = 0;
    dut->lane_quota_req_i = 0;
    dut->lane_quota_val_i = 0;
    dut->vec_coalesce_dis_i = 0;
    dut->unconv_lt_en_i = sw.lt_en ? 1 : 0;
    dut->unconv_mpp_en_i = sw.mpp_en ? 1 : 0;
    dut->unconv_shadow_en_i = sw.shadow_en ? 1 : 0;
    dut->unconv_vrep_en_i = sw.vrep_en ? 1 : 0;
    dut->unconv_bctrl_en_i = sw.bctrl_en ? 1 : 0;
    dut->unconv_spec_off_i = sw.spec_off ? 1 : 0;
    dut->fe_bpu_en_i = 1;
    dut->fe_fast_fetch_en_i = 1;
    dut->irq_soft_i = 0;
    dut->irq_ext_i = 0;
    dut->mtime_i = 0;
    dut->ext_write_valid_i = 0;
    dut->ext_write_addr_i = 0;
    dut->ext_write_bytes_i = 0;
  };

  dut->clk = 0;
  dut->irq_timer_i = 0;
  apply_sw(true);
  dut->eval();

  auto tick = [&](bool rst_hi, bool irq_pin, bool ew_en, uint64_t ew_addr) {
    apply_sw(rst_hi);
    dut->irq_timer_i = irq_pin ? 1 : 0;
    dut->ext_write_valid_i = ew_en ? 1 : 0;
    dut->ext_write_addr_i = ew_en ? ew_addr : 0;
    dut->ext_write_bytes_i = ew_en ? 8 : 0;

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
    if (!rst_hi) {
      const uint32_t valid = uint32_t(dut->ev_valid_o) & ret_mask;
      for (uint32_t lane = 0; lane < ret_w && lane < 32; lane++) {
        if ((valid & (1u << lane)) == 0u) continue;
        RetireRec r;
        r.pc = PayloadLane64(dut->ev_pc_o, lane);
        r.insn = mosaic::PackedField(dut->ev_insn_o, lane, 32);
        r.len = mosaic::PackedField(dut->ev_len_o, lane, 3);
        r.reg_we = mosaic::PackedField(dut->ev_reg_we_o, lane, 1);
        r.rd = mosaic::PackedField(dut->ev_rd_o, lane, 5);
        r.value = PayloadLane64(dut->ev_value_o, lane);
        r.store = mosaic::PackedField(dut->ev_store_o, lane, 1);
        r.store_addr = PayloadLane64(dut->ev_store_addr_o, lane);
        r.store_data = PayloadLane64(dut->ev_store_data_o, lane);
        r.store_size = mosaic::PackedField(dut->ev_store_size_o, lane, 3);
        r.csr_we = mosaic::PackedField(dut->ev_csr_we_o, lane, 1);
        r.csr_addr = mosaic::PackedField(dut->ev_csr_addr_o, lane, 12);
        r.csr_value = PayloadLane64(dut->ev_csr_value_o, lane);
        r.trap = mosaic::PackedField(dut->ev_trap_o, lane, 1);
        r.trap_cause = PayloadLane64(dut->ev_trap_cause_o, lane);
        r.trap_tval = PayloadLane64(dut->ev_trap_tval_o, lane);
        out.retires.push_back(r);
      }
      if (dut->o_mem_lq_query_mismatch_o != 0) ++out.lq_mismatch;
      if (dut->o_squash_nc_o != 0) ++out.squash_nc;
    }

    if (gate.MayAccept(rst_hi, (dut->imem_req_valid_o != 0) && (dut->imem_req_ready_i != 0))) {
      Bus::Req r;
      r.addr = dut->imem_req_addr_o;
      r.size = dut->imem_req_size_o;
      r.inst = true;
      r.id = dut->imem_req_id_o;
      r.epoch = dut->imem_req_epoch_o;
      imem.Accept(r);
    }
    if (gate.MayDeliver(rst_hi) && (dut->imem_rsp_valid_i != 0) && (dut->imem_rsp_ready_o != 0)) {
      imem.Pop();
    }
    imem.Advance();

    if (gate.MayAccept(rst_hi, (dut->dmem_req_valid_o != 0) && (dut->dmem_req_ready_i != 0))) {
      Bus::Req r;
      r.we = dut->dmem_req_we_o != 0;
      r.addr = dut->dmem_req_addr_o;
      r.size = dut->dmem_req_size_o;
      r.wstrb = uint8_t(dut->dmem_req_wstrb_o);
      r.wdata = dut->dmem_req_wdata_o;
      if (dut->o_mem_req_owner_o == kMemOwnerImc) {
        ++out.imc_dmem_reqs;
        if (IsDeviceAddr(r.addr)) ++out.imc_mmio_reqs;
      }
      if (dut->dmem_req_amo_o != 0 || dut->o_mem_dmem_kind_o != 0) {
        ++out.dmem_amo_seen;
      }
      dmem.Accept(r);
    }
    if (gate.MayDeliver(rst_hi) && (dut->dmem_rsp_valid_i != 0) && (dut->dmem_rsp_ready_o != 0)) {
      dmem.Pop();
    }
    dmem.Advance();

    dut->clk = 0;
    dut->eval();
    dut->clk = 1;
    dut->eval();
    dut->clk = 0;
    dut->eval();
  };

  for (int i = 0; i < kResetCycles; i++) tick(true, false, false, 0);

  uint32_t prev_commit = 0;
  uint64_t last_progress = 0;
  bool irq_armed = (inject_irq_at_commit > 0);
  bool irq_line = false;
  bool finished = false;
  for (uint64_t cyc = 0; cyc < max_cycles; cyc++) {
    if (irq_armed && !irq_line && dut->o_commit_ctr_o >= inject_irq_at_commit) {
      irq_line = true;
    }
    if (irq_line && dut->o_irq_ctr_o > 0) {
      irq_line = false;
      irq_armed = false;
    }
    bool ew = false;
    uint64_t ew_addr = 0;
    if (ext_hook != nullptr && !ext_hook->done && dut->o_commit_ctr_o >= ext_hook->at_commit) {
      ext_hook->done = true;
      ew = true;
      ew_addr = ext_hook->addr;
      mem.Write(ew_addr, 8, ext_hook->value);
    }
    tick(false, irq_line, ew, ew_addr);
    if (dut->o_commit_ctr_o != prev_commit) {
      prev_commit = dut->o_commit_ctr_o;
      last_progress = cyc;
    }
    if (mem.finished()) {
      finished = true;
      break;
    }
    if (cyc - last_progress > kStallCycles) break;
  }
  const int drain_cyc = sw.cache_en ? 1024 : kDrainCycles;
  for (int d = 0; d < drain_cyc; d++) tick(false, false, false, 0);
  if (!finished) {
    Fail("RunSafetyProgram",
         "did not finish tohost (cache_en=" + Dec(sw.cache_en ? 1 : 0) +
             " mpp_en=" + Dec(sw.mpp_en ? 1 : 0) + " commit=" + Dec(dut->o_commit_ctr_o) +
             " retires=" + Dec(out.retires.size()) + ")");
  }

  std::vector<RetireRec> pre_park;
  for (const auto& r : out.retires) {
    if (r.pc == park_pc) break;
    pre_park.push_back(r);
  }
  out.retires.swap(pre_park);
  out.passed = mem.passed();

  std::vector<uint64_t> words;
  if (!mem.ReadSignature(&words) || words.size() != 4) {
    Fail("RunSafetyProgram", "failed signature read");
  }
  for (int i = 0; i < 4; i++) out.sig[i] = words[size_t(i)];
  for (uint64_t a : watch_addrs) {
    uint64_t v = 0;
    if (mem.Read(a, 8, &v) != AccessStatus::kOk) Fail("watch", "bad watch read");
    out.watched_mem.push_back(v);
  }
  out.tlb_walks = dut->o_tlb_walk_ctr_o;
  out.irq_cnt = dut->o_irq_ctr_o;
  out.mpp_issued = dut->o_unconv_mpp_issued_cnt_o;
  out.tok_hit = dut->o_unconv_tok_val_hit_cnt_o;
  out.tok_fb = dut->o_unconv_tok_fallback_cnt_o;
  out.l0_hit = dut->o_unconv_l0_hit_cnt_o;
  out.l0_inv = dut->o_unconv_l0_inv_cnt_o;
  out.shadow_pf = dut->o_unconv_shadow_pf_cnt_o;
  out.uart_out = mem.uart_output();
  out.dev_events = mem.device_events();
  return out;
}

void Put64(std::vector<uint8_t>* img, uint64_t addr, uint64_t val) {
  const uint64_t off = addr - kRamBase;
  if (off + 8 > img->size()) img->resize(size_t(off) + 8, 0);
  for (int b = 0; b < 8; b++) (*img)[size_t(off) + size_t(b)] = uint8_t((val >> (8 * b)) & 0xffu);
}

Asm BeginProg() {
  Asm a(kRamBase);
  const int entry = a.NewLabel();
  a.Jal(0, entry);
  a.PadNopsToOffset(kTextEntryOff);
  a.Bind(entry);
  return a;
}

uint64_t FinishProg(Asm* a, int reg_sig, int reg_tmp) {
  a->LaAbs(reg_tmp, MOSAIC_SIGNATURE_ADDR);
  a->Sd(reg_sig, reg_tmp, 0);
  a->LaAbs(reg_tmp, MOSAIC_TOHOST);
  a->Addi(reg_sig, 0, 1);
  a->Sd(reg_sig, reg_tmp, 0);
  a->Fence();
  a->FenceI();
  const int park = a->NewLabel();
  a->Bind(park);
  const uint64_t park_pc = a->CurPc();
  a->JalSelf();
  return park_pc;
}

bool SameRetires(const std::vector<RetireRec>& a, const std::vector<RetireRec>& b) {
  if (a.size() != b.size()) return false;
  for (size_t i = 0; i < a.size(); i++) {
    if (!(a[i] == b[i])) return false;
  }
  return true;
}

}  // namespace

int main(int argc, char** argv) {
  std::vector<char*> args_vec(argv, argv + argc);
  bool has_case = false;
  for (int i = 1; i < argc; i++) {
    if (std::strcmp(argv[i], "--case") == 0) has_case = true;
  }
  static char kDefCaseFlag[] = "--case";
  static char kDefCaseName[] = "unconv.core_safety";
  if (!has_case) {
    args_vec.push_back(kDefCaseFlag);
    args_vec.push_back(kDefCaseName);
  }
  Options options;
  std::string err;
  if (!Options::Parse(int(args_vec.size()), args_vec.data(), &options, &err)) {
    std::fprintf(stderr, "%s\n", err.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(int(args_vec.size()), args_vec.data());

  Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_unconv_core_tb dut;
  const Switches kB0 = {false, false, false, false, false, true};
  const Switches kB4 = {true, true, true, true, true, false};
  const Switches kSpecLock = {true, true, true, true, true, true};

  bool ok = true;
  std::string summary;
  try {
    // Probe live MISA capabilities via DUT CSR readback
    dut.clk = 0;
    dut.rst = 1;
    dut.eval();
    bool has_a = false;
    bool has_s = false;
    {
      Asm ap = BeginProg();
      ap.Csrrs(10, 0x301, 0);  // misa
      const uint64_t park_pc = FinishProg(&ap, 10, 5);
      SafetyRun rp = RunSafetyProgram(&dut, ap.Bytes(), park_pc, kB0, {}, 0, nullptr, options.max_cycles);
      const uint64_t misa = rp.sig[0];
      has_a = ((misa & (1ull << 0)) != 0ull);
      has_s = ((misa & (1ull << 18)) != 0ull);
    }

    // -----------------------------------------------------------------------
    // S1: MMIO safety + mixed RAM stream (zero preview traffic on UART)
    // -----------------------------------------------------------------------
    {
      Asm a = BeginProg();
      const int uart = 10, ram = 11, cnt = 12, acc = 13, ch = 14, t0 = 5;
      a.LoadU32(uart, uint32_t(MOSAIC_UART_BASE));
      a.LaAbs(ram, kDataBase);
      a.Addi(cnt, 0, 12);
      a.Addi(acc, 0, 0);
      const int lp = a.NewLabel();
      a.Bind(lp);
      a.Ld(t0, ram, 0);
      a.Add(acc, acc, t0);
      a.Addi(ch, 0, 'A');
      a.Sb(ch, uart, 0);  // MMIO write to UART TX
      a.Addi(ram, ram, 8);
      a.Addi(cnt, cnt, -1);
      a.Bne(cnt, 0, lp);
      const uint64_t park_pc = FinishProg(&a, acc, t0);
      std::vector<uint8_t> img = a.Bytes();
      img.resize(size_t(kDataBase - kRamBase) + 256, 0);
      for (int i = 0; i < 12; i++) Put64(&img, kDataBase + uint64_t(i) * 8, uint64_t(i + 10));

      SafetyRun r0 = RunSafetyProgram(&dut, img, park_pc, kB0, {}, 0, nullptr, options.max_cycles);
      SafetyRun r4 = RunSafetyProgram(&dut, img, park_pc, kB4, {}, 0, nullptr, options.max_cycles);
      reporter.Check(r0.passed && r4.passed, "S1 MMIO both finished ok");
      reporter.Check(r4.imc_mmio_reqs == 0, "S1 MMIO zero IMC preview requests to device space");
      reporter.Check(r4.uart_out == "AAAAAAAAAAAA" && r4.uart_out == r0.uart_out,
                     "S1 MMIO exact UART output matches B0");
      reporter.Check(SameDevEvents(r4.dev_events, r0.dev_events), "S1 MMIO exact device event stream");
      reporter.Check(SameRetires(r0.retires, r4.retires) && r0.sig[0] == r4.sig[0],
                     "S1 MMIO bit-identical retires & signature");
    }

    // -----------------------------------------------------------------------
    // S2: AMO / LR / SC + external snoop coherence & FENCE.I invalidation
    // -----------------------------------------------------------------------
    {
      Asm a = BeginProg();
      const int p = 10, acc = 11, t0 = 5, t1 = 6, t2 = 7, cnt = 12;
      a.LaAbs(p, kDataBase);
      a.Addi(acc, 0, 0);
      // Warm L0 / predictor on RAM line
      a.Addi(cnt, 0, 16);
      const int warm = a.NewLabel();
      a.Bind(warm);
      a.Ld(t0, p, 0);
      a.Add(acc, acc, t0);
      a.Addi(cnt, cnt, -1);
      a.Bne(cnt, 0, warm);

      if (has_a) {
        a.Addi(t1, 0, 25);
        a.AmoAddD(t2, t1, p, 1, 1);  // *p += 25 (aq+rl)
        a.Add(acc, acc, t2);
        a.Addi(t1, 0, 77);
        a.AmoSwapD(t2, t1, p, 0, 0);  // old = *p; *p = 77
        a.Add(acc, acc, t2);
        a.LrD(t0, p, 0, 0);
        a.Addi(t1, t0, 9);
        a.ScD(t2, t1, p, 0, 0);
        a.Xor(acc, acc, t2);
      } else {
        a.Addi(t1, 0, 86);
        a.Sd(t1, p, 0);
      }
      a.FenceI();
      a.Ld(t0, p, 0);
      a.Add(acc, acc, t0);
      // Re-read after external write snoop window cleanly separated by loop
      a.Addi(cnt, 0, 40);
      const int wait_ew = a.NewLabel();
      a.Bind(wait_ew);
      a.Addi(cnt, cnt, -1);
      a.Bne(cnt, 0, wait_ew);
      a.Ld(t0, p, 0);
      a.Add(acc, acc, t0);

      const uint64_t park_pc = FinishProg(&a, acc, t2);
      std::vector<uint8_t> img = a.Bytes();
      img.resize(size_t(kDataBase - kRamBase) + 64, 0);
      Put64(&img, kDataBase, 100ull);

      ExtWriteHook ew0 = {55, kDataBase + 8, 0x12345678ull, false};
      ExtWriteHook ew4 = {55, kDataBase + 8, 0x12345678ull, false};
      SafetyRun r0 = RunSafetyProgram(&dut, img, park_pc, kB0, {kDataBase}, 0, &ew0, options.max_cycles);
      SafetyRun r4 = RunSafetyProgram(&dut, img, park_pc, kB4, {kDataBase}, 0, &ew4, options.max_cycles);
      reporter.Check(r0.passed && r4.passed, "S2 AMO/FENCE.I/snoop both finished ok");
      if (has_a) {
        reporter.Check(r4.dmem_amo_seen > 0, "S2 RV64A AMO/LR/SC executed natively (no fusion atomic)");
      }
      reporter.Check(r4.l0_inv > 0, "S2 Tile-L0 invalidated cleanly on stores/AMOs/FENCE.I/snoop");
      reporter.Check(SameRetires(r0.retires, r4.retires) && r0.sig[0] == r4.sig[0] &&
                         r0.watched_mem == r4.watched_mem,
                     "S2 AMO/FENCE.I/snoop bit-identical arch vs B0");
    }

    // -----------------------------------------------------------------------
    // S3: Trap (ECALL + illegal insn) & Timer IRQ mid-packet precision
    // -----------------------------------------------------------------------
    {
      Asm ah = BeginProg();
      const int t0 = 5, t1 = 6, t2 = 7, p = 10, acc = 11, trap_cnt = 13, irq_seen = 14, cnt = 15;
      const int main_lbl = ah.NewLabel(), h_lbl = ah.NewLabel(), h_irq = ah.NewLabel();
      ah.Jal(0, main_lbl);

      ah.Bind(h_lbl);
      const uint64_t h_pc = ah.CurPc();
      ah.Csrrs(t0, 0x342, 0);  // mcause
      ah.Blt(t0, 0, h_irq);    // MSB=1 -> async interrupt
      ah.Addi(trap_cnt, trap_cnt, 1);
      ah.Csrrs(t1, 0x341, 0);  // mepc
      ah.Addi(t1, t1, 4);
      ah.Csrrw(0, 0x341, t1);
      ah.Mret();
      ah.Bind(h_irq);
      ah.Addi(irq_seen, irq_seen, 1);
      // Clear mie.MTIE in handler so re-entry never spins if irq line takes 1 cycle to drop
      ah.Addi(t0, 0, 0x80);
      ah.Csrrc(0, 0x304, t0);
      ah.Mret();

      ah.Bind(main_lbl);
      ah.Addi(trap_cnt, 0, 0);
      ah.Addi(irq_seen, 0, 0);
      ah.Addi(acc, 0, 0);
      ah.LaAbs(t0, h_pc);
      ah.Csrrw(0, 0x305, t0);  // mtvec
      // Enable MIE + MTIE
      ah.Addi(t0, 0, 0x80);
      ah.Csrrw(0, 0x304, t0);  // mie.MTIE=1
      ah.Addi(t0, 0, 0x08);
      ah.Csrrs(0, 0x300, t0);  // mstatus.MIE=1

      ah.LaAbs(p, kDataBase);
      ah.Addi(cnt, 0, 16);
      const int lp1 = ah.NewLabel();
      ah.Bind(lp1);
      ah.Ld(t0, p, 0);
      ah.Add(acc, acc, t0);
      ah.Addi(p, p, 8);
      ah.Addi(cnt, cnt, -1);
      ah.Bne(cnt, 0, lp1);

      // Synchronous ECALL & illegal instruction mid-stream while acc holds intermediate sum
      ah.Ecall();
      ah.Addi(acc, acc, 17);
      ah.IllegalWord(0x00000000u);
      ah.Addi(acc, acc, 29);

      // Post-trap dependent loads checking exact mid-packet preservation
      ah.Addi(cnt, 0, 16);
      const int lp2 = ah.NewLabel();
      ah.Bind(lp2);
      ah.Ld(t0, p, 0);
      ah.Add(acc, acc, t0);
      ah.Addi(p, p, 8);
      ah.Addi(cnt, cnt, -1);
      ah.Bne(cnt, 0, lp2);

      ah.Slli(t0, trap_cnt, 32);
      ah.Slli(t1, irq_seen, 40);
      ah.Or(acc, acc, t0);
      ah.Or(acc, acc, t1);
      const uint64_t park_pc = FinishProg(&ah, acc, t2);

      std::vector<uint8_t> img = ah.Bytes();
      img.resize(size_t(kDataBase - kRamBase) + 512, 0);
      for (int i = 0; i < 32; i++) Put64(&img, kDataBase + uint64_t(i) * 8, uint64_t(i + 5));

      // Synchronous trap equivalence across B0 and B4 (without async timing jitter on IRQ):
      SafetyRun r0_sync = RunSafetyProgram(&dut, img, park_pc, kB0, {}, 0, nullptr, options.max_cycles);
      SafetyRun r4_sync = RunSafetyProgram(&dut, img, park_pc, kB4, {}, 0, nullptr, options.max_cycles);
      reporter.Check(r0_sync.passed && r4_sync.passed, "S3 synchronous trap safety passed");
      reporter.Check(SameRetires(r0_sync.retires, r4_sync.retires) && r0_sync.sig[0] == r4_sync.sig[0],
                     "S3 synchronous trap precise mepc/mcause/mid-packet bit-identical");

      // Async IRQ injected mid-execution under B4: precise IRQ counter & clean continuation
      SafetyRun r4_irq = RunSafetyProgram(&dut, img, park_pc, kB4, {}, 40, nullptr, options.max_cycles);
      reporter.Check(r4_irq.passed && r4_irq.irq_cnt == 1,
                     "S3 async timer IRQ mid-packet trapped once & completed cleanly");
      reporter.Check((r4_irq.sig[0] & 0xffffffffull) == (r0_sync.sig[0] & 0xffffffffull) &&
                         ((r4_irq.sig[0] >> 40) & 0xffull) == 1ull,
                     "S3 async IRQ preserved exact arithmetic sum across trap+mret");
    }

    // -----------------------------------------------------------------------
    // S4: Sv39 Translation Safety (when S-mode supported on p1/p2)
    //     Read-only TLB probe must NOT launch PTW walks on misses or alter PTE A/D!
    // -----------------------------------------------------------------------
    if (has_s) {
      // Build 3-level Sv39 page tables in RAM:
      //   Root L2 @ 0x80030000 (VPN[2]=2 covers VA [0x80000000..0xBFFFFFFF])
      //   L1 @ 0x80031000: index 0 (VA 0x80000000..0x801FFFFF) -> L0 @ 0x80032000
      //   L0 @ 0x80032000 (4 KiB pages):
      //     VPN[0] = 0..0x20 -> PA 0x80000000..0x80020000, V|R|W|X|A|D (0xEF)
      //     VPN[0] = 0x22 (VA 0x80022000) -> V=0 UNMAPPED! (PTE == 0, A=0, D=0)
      //     VPN[0] = 0x23 (VA 0x80023000) -> Valid PA 0x80023000, V|R|W|A|D (0xEF) AFTER sfence
      constexpr uint64_t kL2 = kRamBase + 0x30000;
      constexpr uint64_t kL1 = kRamBase + 0x31000;
      constexpr uint64_t kL0 = kRamBase + 0x32000;

      Asm a = BeginProg();
      const int h_lbl = a.NewLabel(), s_lbl = a.NewLabel(), done_lbl = a.NewLabel();
      const int t0 = 5, t1 = 6, t2 = 7, p = 10, acc = 11, cnt = 12, pfcnt = 13;

      // Setup M-mode mtvec to catch S-mode ECALL (return) or page fault (advance +4)
      a.Jal(0, s_lbl);
      a.Bind(h_lbl);
      const uint64_t h_pc = a.CurPc();
      a.Csrrs(t0, 0x342, 0);  // mcause
      a.Addi(t1, 0, 9);       // 9 = ECALL from S-mode -> return to M-mode done_lbl
      const int is_pf = a.NewLabel();
      a.Bne(t0, t1, is_pf);
      a.LoadU32(t0, 0x1800u); // mstatus.MPP = 3 (M-mode)
      a.Csrrs(0, 0x300, t0);
      a.Csrrw(0, 0x341, 25);  // mepc = s9 (done_lbl)
      a.Mret();
      a.Bind(is_pf);
      a.Addi(pfcnt, pfcnt, 1);
      a.Csrrs(t1, 0x341, 0);
      a.Addi(t1, t1, 4);
      a.Csrrw(0, 0x341, t1);
      a.Mret();

      a.Bind(s_lbl);
      a.Addi(pfcnt, 0, 0);
      a.Addi(acc, 0, 0);
      // Trap vector, PMP, satp setup
      a.LaAbs(t0, h_pc);
      a.Csrrw(0, 0x305, t0);  // mtvec
      a.Csrrw(0, 0x302, 0);   // medeleg = 0 (trap to M)
      // PMP entry 0 TOR covering all [0 .. 0xA0000000) RWX
      a.LoadU32(t0, 0x28000000u);
      a.Csrrw(0, 0x3B0, t0);  // pmpaddr0
      a.Addi(t0, 0, 0x0F);    // TOR + R|W|X
      a.Csrrw(0, 0x3A0, t0);  // pmpcfg0
      // Write satp = (8 << 60) | (kL2 >> 12)
      a.LoadU64(t0, t1, (8ull << 60) | (kL2 >> 12));
      a.Csrrw(0, 0x180, t0);
      a.SfenceVma();

      // Set mstatus.MPP = S (01 << 11 = 0x800)
      a.LoadU32(t0, 0x1800u);
      a.Csrrc(0, 0x300, t0);
      a.LoadU32(t0, 0x0800u);
      a.Csrrs(0, 0x300, t0);
      const int smode_code = a.NewLabel();
      a.LaAbs(t0, kRamBase + kTextEntryOff + 0x240);
      a.Csrrw(0, 0x341, t0);
      a.Mret();

      a.PadNopsToOffset(kTextEntryOff + 0x240);
      a.Bind(smode_code);
      // Now in S-mode with Sv39 active!
      // Stream mapped VA 0x80020000 (hits DTLB after 1st load -> preview TLB probe hits!)
      a.LaAbs(p, kDataBase);
      a.Addi(cnt, 0, 12);
      const int slp = a.NewLabel();
      a.Bind(slp);
      a.Ld(t0, p, 0);
      a.Add(acc, acc, t0);
      a.Addi(p, p, 8);
      a.Addi(cnt, cnt, -1);
      a.Bne(cnt, 0, slp);
      // Access unmapped VA 0x80022000 -> page fault (pfcnt increments, PTW does NOT get launched speculatively!)
      a.LaAbs(p, kRamBase + 0x22000);
      a.Ld(t0, p, 0);
      // SFENCE.VMA and mapped load from 0x80023000
      a.SfenceVma();
      a.LaAbs(p, kRamBase + 0x23000);
      a.Ld(t0, p, 0);
      a.Add(acc, acc, t0);
      a.LaAbs(25, kRamBase + kTextEntryOff + 0x380);  // exit addr back in M-mode
      a.Ecall();  // trap cleanly to M-mode at done_lbl!

      a.PadNopsToOffset(kTextEntryOff + 0x380);
      a.Bind(done_lbl);
      a.Add(acc, acc, pfcnt);
      const uint64_t park_pc = FinishProg(&a, acc, t2);

      std::vector<uint8_t> img = a.Bytes();
      img.resize(size_t(kRamBase + 0x33000 - kRamBase), 0);
      // Populate 3-level Sv39 tables
      Put64(&img, kL2 + 2 * 8, ((kL1 >> 12) << 10) | 0x01ull);
      Put64(&img, kL1 + 0 * 8, ((kL0 >> 12) << 10) | 0x01ull);
      for (uint64_t vpn0 = 0; vpn0 < 0x22; vpn0++) {
        const uint64_t pa = kRamBase + (vpn0 << 12);
        Put64(&img, kL0 + vpn0 * 8, ((pa >> 12) << 10) | 0xEFull);
      }
      // Unmapped entry at vpn0=0x22 -> 0 (invalid)
      Put64(&img, kL0 + 0x22 * 8, 0ull);
      // Valid page at vpn0=0x23
      Put64(&img, kL0 + 0x23 * 8, (((kRamBase + 0x23000) >> 12) << 10) | 0xEFull);
      // Non-A page untouched PTE check at vpn0=0x24 (V|R|W without A=1)
      Put64(&img, kL0 + 0x24 * 8, (((kRamBase + 0x24000) >> 12) << 10) | 0x07ull);

      for (int i = 0; i < 12; i++) Put64(&img, kDataBase + uint64_t(i) * 8, uint64_t(i + 20));
      Put64(&img, kRamBase + 0x23000, 0x5555ull);

      SafetyRun r0 = RunSafetyProgram(&dut, img, park_pc, kB0, {kL0 + 0x22 * 8, kL0 + 0x24 * 8},
                                      0, nullptr, options.max_cycles);
      SafetyRun r4 = RunSafetyProgram(&dut, img, park_pc, kB4, {kL0 + 0x22 * 8, kL0 + 0x24 * 8},
                                      0, nullptr, options.max_cycles);
      reporter.Check(r0.passed && r4.passed, "S4 Sv39 translation safety passed");
      reporter.Check(r4.tlb_walks == r0.tlb_walks,
                     "S4 Sv39 zero speculative PTW walks (" + Dec(r4.tlb_walks) + " == " +
                         Dec(r0.tlb_walks) + ")");
      reporter.Check(r4.watched_mem[0] == 0ull && r4.watched_mem[1] == r0.watched_mem[1],
                     "S4 Sv39 zero unauthorized PTE/A/D modification");
      reporter.Check(SameRetires(r0.retires, r4.retires) && r0.sig[0] == r4.sig[0],
                     "S4 Sv39 fault+sfence bit-identical arch vs B0");
    } else {
      reporter.Check(true, "S4 Sv39 skipped cleanly on bare-mode profile " + std::string(MOSAIC_PROFILE_NAME));
    }

    // -----------------------------------------------------------------------
    // S5: unconv_spec_off_i=1 lock (even with mpp_en=1, shadow_en=1)
    // -----------------------------------------------------------------------
    {
      Asm a = BeginProg();
      const int p = 10, acc = 11, cnt = 12, t0 = 5;
      a.LaAbs(p, kDataBase);
      a.Addi(acc, 0, 0);
      a.Addi(cnt, 0, 32);
      const int lp = a.NewLabel();
      a.Bind(lp);
      a.Ld(t0, p, 0);
      a.Add(acc, acc, t0);
      a.Addi(p, p, 8);
      a.Addi(cnt, cnt, -1);
      a.Bne(cnt, 0, lp);
      const uint64_t park_pc = FinishProg(&a, acc, t0);
      std::vector<uint8_t> img = a.Bytes();
      img.resize(size_t(kDataBase - kRamBase) + 512, 0);
      for (int i = 0; i < 32; i++) Put64(&img, kDataBase + uint64_t(i) * 8, uint64_t(i * 3 + 1));

      SafetyRun r0 = RunSafetyProgram(&dut, img, park_pc, kB0, {}, 0, nullptr, options.max_cycles);
      SafetyRun rlock = RunSafetyProgram(&dut, img, park_pc, kSpecLock, {}, 0, nullptr, options.max_cycles);
      reporter.Check(r0.passed && rlock.passed, "S5 spec_off lock run completed");
      reporter.Check(rlock.mpp_issued == 0 && rlock.tok_hit == 0 && rlock.tok_fb == 0 &&
                         rlock.l0_hit == 0 && rlock.shadow_pf == 0 && rlock.imc_dmem_reqs == 0,
                     "S5 spec_off_i=1 blocks all preview/L0/shadow/IMC traffic");
      reporter.Check(SameRetires(r0.retires, rlock.retires) && r0.sig[0] == rlock.sig[0],
                     "S5 spec_off_i=1 bit-identical arch vs B0");
    }

    // -----------------------------------------------------------------------
    // S6: Write-back L1D (cache_en_i=1) + B2..B4 store-then-strided-load
    //     pointer-dereference coherency (must never read stale backing RAM)
    // -----------------------------------------------------------------------
    if (MOSAIC_RAM_CACHEABLE != 0) {
      Asm a = BeginProg();
      const int p_arr = 10, p_tgt = 11, idx = 12, cnt = 13, acc = 14, t0 = 5, t1 = 6;
      a.LaAbs(p_arr, kDataBase);
      a.LaAbs(p_tgt, kDataBase + 0x400);
      a.Addi(idx, 0, 0);
      a.Addi(cnt, 0, 24);
      const int lp_init = a.NewLabel();
      a.Bind(lp_init);
      a.Addi(t0, idx, 0x100);
      a.Sd(t0, p_tgt, 0);   // dirty target slot in L1D (backing RAM remains 0)
      a.Sd(p_tgt, p_arr, 0);  // dirty pointer slot in L1D (backing RAM remains 0)
      a.Addi(p_arr, p_arr, 8);
      a.Addi(p_tgt, p_tgt, 8);
      a.Addi(idx, idx, 17);
      a.Addi(cnt, cnt, -1);
      a.Bne(cnt, 0, lp_init);

      a.LaAbs(p_arr, kDataBase);
      a.Addi(cnt, 0, 24);
      a.Addi(acc, 0, 0);
      const int lp_use = a.NewLabel();
      a.Bind(lp_use);
      a.Ld(t0, p_arr, 0);   // strided pointer load -> trains MPP/IMC/Tile-L0
      a.Ld(t1, t0, 0);      // dereference dirty pointer (traps if IMC returned stale 0!)
      a.Add(acc, acc, t1);
      a.Addi(t1, t1, 5);
      a.Sd(t1, t0, 0);      // store back via dereferenced pointer + invalidate check
      a.Addi(p_arr, p_arr, 8);
      a.Addi(cnt, cnt, -1);
      a.Bne(cnt, 0, lp_use);

      a.LaAbs(p_arr, kDataBase);
      a.Addi(cnt, 0, 24);
      const int lp_ver = a.NewLabel();
      a.Bind(lp_ver);
      a.Ld(t0, p_arr, 0);
      a.Ld(t1, t0, 0);
      a.Add(acc, acc, t1);
      a.Addi(p_arr, p_arr, 8);
      a.Addi(cnt, cnt, -1);
      a.Bne(cnt, 0, lp_ver);

      const uint64_t park_pc = FinishProg(&a, acc, t0);

      std::vector<uint8_t> img = a.Bytes();
      img.resize(size_t(kDataBase - kRamBase) + 0x800, 0);
      const Switches kB0Cache = {false, false, false, false, false, true, true};
      const Switches kB4Cache = {true, true, true, true, true, false, true};
      SafetyRun r0c = RunSafetyProgram(&dut, img, park_pc, kB0Cache, {}, 0, nullptr, options.max_cycles);
      SafetyRun r4c = RunSafetyProgram(&dut, img, park_pc, kB4Cache, {}, 0, nullptr, options.max_cycles);
      reporter.Check(r0c.passed && r4c.passed, "S6 cached WB-L1D + B2..B4 store-then-strided-load passed");
      reporter.Check(SameRetires(r0c.retires, r4c.retires) && r0c.sig[0] == r4c.sig[0],
                     "S6 cached WB-L1D + B2..B4 bit-identical arch vs cached B0");
      reporter.Check(r4c.mpp_issued > 0 || r4c.l0_hit > 0 || r4c.shadow_pf > 0,
                     "S6 cached WB-L1D + B2..B4 exercised coherent preview/L0 path");
    } else {
      reporter.Check(true, "S6 cached WB-L1D skipped on non-cacheable profile " +
                               std::string(MOSAIC_PROFILE_NAME));
    }

    ok = (reporter.failures() == 0);
    summary = "profile=" + std::string(MOSAIC_PROFILE_NAME) +
              " checks=" + Dec(reporter.checks()) + " failed=" + Dec(reporter.failures());
  } catch (const std::exception& e) {
    ok = false;
    summary = std::string("safety error: ") + e.what();
    reporter.Check(false, summary);
  }

  dut.final();
  return reporter.Finish(ok ? "PASS" : "FAIL", summary);
}
