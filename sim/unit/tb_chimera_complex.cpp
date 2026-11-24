// ============================================================================
// tb_chimera_complex.cpp -- CASE=chimera.core_complex (task V-076)
//
// End-to-end integration test for `mosaic_chimera_complex`:
//   * `mosaic_core` (RV64GCV, cache_en=1, fe_opt=1, b2=1 LPP-L0)
//   * `mosaic_chimera_top` programmed & driven BY the core over MMIO (MOSAIC_CLINT_BASE)
//   * Bidirectional registered coherence snoops:
//       1. Chimera store (`UOP_STORE`) -> invalidates Core L1D + LPP-L0
//          so Core observes Chimera's write (zero stale cache read)
//       2. Core store to guest code page -> invalidates Chimera CBC & IBUF
//          and zero-scrubs CBC field0 (`CBC_DBG_FIELD0 == 0`)
//       3. Cross-page guest insn (`phys_page_lo` + `phys_page_hi`) invalidated
//          & zero-scrubbed when Core stores to `phys_page_hi`
//       4. `XCMD_INVALIDATE` clears & zero-scrubs CBC entries
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vmosaic_chimera_complex.h"

#include "bus_reset_gate.h"
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic::AccessStatus;
using mosaic::MemoryModel;
using mosaic::Options;
using mosaic::Reporter;

namespace {

constexpr uint64_t kRamBase   = MOSAIC_RAM_BASE;
constexpr uint64_t kEntryOff  = 0x1200;
constexpr uint64_t kMmioBase  = MOSAIC_CLINT_BASE;

constexpr uint64_t kGuestCode0     = kRamBase + 0x10000ULL;
constexpr uint64_t kCrossPc        = kRamBase + 0x11FFEULL;
constexpr uint64_t kCrossPageHiVA  = kRamBase + 0x15080ULL;
constexpr uint64_t kSharedData     = kRamBase + 0x30000ULL;
constexpr uint64_t kCfgTable       = kRamBase + 0x40000ULL;
constexpr uint64_t kResultBuf      = kRamBase + 0x50000ULL;

constexpr uint32_t kManifestMagic = 0x43484D33u;

enum CfgOp : uint8_t { CFG_CAM = 0, CFG_PARSE_PROG = 1, CFG_MICRO_PROG = 2, CFG_MANIFEST = 3 };
enum XcmdOp : uint8_t { XCMD_STAGE = 1, XCMD_VALIDATE = 2, XCMD_ACTIVATE = 3, XCMD_ENTER = 4, XCMD_INVALIDATE = 6 };
enum UopOp : uint8_t { UOP_ADD = 1, UOP_STORE = 16, UOP_BRANCH_COND = 17, UOP_EXPANSION_DONE = 20 };
enum RegMux : uint8_t { REG_GUEST_SLOT = 0, REG_PARSED_FIELD = 2, REG_IMM = 3, REG_NEXT_PC = 5 };

inline uint16_t PackCamDesc(uint8_t off, uint8_t wid, bool sext, uint8_t tgt) {
  return static_cast<uint16_t>((off & 0x3Fu) | ((wid & 0x1Fu) << 6) |
                               ((sext ? 1u : 0u) << 11) | ((tgt & 0x3u) << 12) |
                               (((wid >> 5) & 0x1u) << 14) | (((off >> 6) & 0x1u) << 15));
}

inline uint64_t PackCamCtrl(bool valid, uint8_t mode_val, uint8_t mode_mask,
                            uint8_t insn_len, uint8_t tpl_id) {
  return (valid ? 1ULL : 0ULL) | (uint64_t(mode_val) << 1) |
         (uint64_t(mode_mask) << 9) | (uint64_t(insn_len & 0x1Fu) << 17) |
         (uint64_t(tpl_id & 0x3Fu) << 22);
}

inline uint64_t PackUop(uint8_t op, uint8_t dt, uint8_t di, uint8_t s1t, uint8_t s1i,
                        uint8_t s2t, uint8_t s2i, uint8_t sz, bool upd_aux, uint32_t imm32) {
  return uint64_t(op & 0x1Fu) | (uint64_t(dt & 7u) << 5) | (uint64_t(di & 31u) << 8) |
         (uint64_t(s1t & 7u) << 13) | (uint64_t(s1i & 31u) << 16) |
         (uint64_t(s2t & 7u) << 21) | (uint64_t(s2i & 31u) << 24) |
         (uint64_t(sz & 3u) << 29) | ((upd_aux ? 1ULL : 0ULL) << 31) |
         (uint64_t(imm32) << 32);
}

inline uint64_t PackTplDesc(bool valid, uint8_t start_pc) {
  return (valid ? 1ULL : 0ULL) | (uint64_t(start_pc) << 1);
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
  void Add(int rd, int rs1, int rs2) { Emit(EncR(0x00, rs2, rs1, 0, rd, 0x33)); }
  void Addi(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 0, rd, 0x13)); }
  void Andi(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 7, rd, 0x13)); }
  void Srli(int rd, int rs1, int sh) { Emit(EncI(sh & 0x3f, rs1, 5, rd, 0x13)); }
  void Slli(int rd, int rs1, int sh) { Emit(EncI(sh & 0x3f, rs1, 1, rd, 0x13)); }
  void Lui(int rd, uint32_t imm20) { Emit(((imm20 & 0xfffffu) << 12) | (uint32_t(rd) << 7) | 0x37u); }
  void Ld(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, 3, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm) { Emit(EncS(imm, rs2, rs1, 3, 0x23)); }
  void Beq(int rs1, int rs2, int lbl) { bfix_.push_back({int(code_.size()), lbl, rs1, rs2, 0}); Emit(0); }
  void Bne(int rs1, int rs2, int lbl) { bfix_.push_back({int(code_.size()), lbl, rs1, rs2, 1}); Emit(0); }
  void Bltu(int rs1, int rs2, int lbl) { bfix_.push_back({int(code_.size()), lbl, rs1, rs2, 6}); Emit(0); }
  void Jal(int rd, int lbl) { jfix_.push_back({int(code_.size()), lbl, rd}); Emit(0); }
  void JalSelf() { Emit(EncJ(0, 0)); }
  void Fence() { Emit(0x0ff0000fu); }
  void FenceI() { Emit(0x0000100fu); }
  void LaAbs(int rd, uint64_t target) {
    const int64_t delta = int64_t(target) - int64_t(CurPc());
    const uint32_t lo_u = uint32_t(delta) & 0xfffu;
    const uint32_t hi = uint32_t((delta + 0x800) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Emit((hi << 12) | (uint32_t(rd) << 7) | 0x17u);
    Emit(EncI(lo, rd, 0, rd, 0x13));
  }
  void Li32(int rd, uint64_t val) {
    const uint32_t lo_u = uint32_t(val) & 0xfffu;
    const uint32_t hi = uint32_t((val + 0x800ull) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Lui(rd, hi);
    Addi(rd, rd, lo);
  }
  std::vector<uint8_t> Bytes() const {
    std::vector<uint32_t> fixed = code_;
    for (const auto& f : bfix_) fixed[size_t(f.word)] = EncB(labels_.at(f.label) - f.word * 4, f.rs2, f.rs1, f.f3);
    for (const auto& f : jfix_) fixed[size_t(f.word)] = EncJ(labels_.at(f.label) - f.word * 4, f.rd);
    std::vector<uint8_t> out;
    out.reserve(fixed.size() * 4);
    for (uint32_t w : fixed) for (int b = 0; b < 4; ++b) out.push_back(uint8_t((w >> (8 * b)) & 0xffu));
    return out;
  }

 private:
  struct BFix { int word, label, rs1, rs2, f3; };
  struct JFix { int word, label, rd; };
  static uint32_t EncR(int f7, int rs2, int rs1, int f3, int rd, int op) {
    return (uint32_t(f7 & 0x7f) << 25) | (uint32_t(rs2) << 20) | (uint32_t(rs1) << 15) |
           (uint32_t(f3) << 12) | (uint32_t(rd) << 7) | uint32_t(op);
  }
  static uint32_t EncI(int imm, int rs1, int f3, int rd, int op) {
    return (uint32_t(imm & 0xfff) << 20) | (uint32_t(rs1) << 15) | (uint32_t(f3) << 12) |
           (uint32_t(rd) << 7) | uint32_t(op);
  }
  static uint32_t EncS(int imm, int rs2, int rs1, int f3, int op) {
    return (uint32_t((imm >> 5) & 0x7f) << 25) | (uint32_t(rs2) << 20) | (uint32_t(rs1) << 15) |
           (uint32_t(f3) << 12) | (uint32_t(imm & 0x1f) << 7) | uint32_t(op);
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
        v |= (b & 0xffull) << (8 * idx);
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
  MemoryModel* mem_;
  int latency_;
  std::deque<Entry> inflight_;
  std::deque<Rsp> ready_;
};

void Put64(std::vector<uint8_t>* img, uint64_t addr, uint64_t val) {
  const size_t off = size_t(addr - kRamBase);
  if (img->size() < off + 8) img->resize(off + 8, 0);
  for (int b = 0; b < 8; ++b) (*img)[off + size_t(b)] = uint8_t((val >> (8 * b)) & 0xffu);
}

void PutBytes(std::vector<uint8_t>* img, uint64_t addr, const uint8_t* p, size_t len) {
  const size_t off = size_t(addr - kRamBase);
  if (img->size() < off + len) img->resize(off + len, 0);
  for (size_t i = 0; i < len; ++i) (*img)[off + i] = p[i];
}

struct CfgPair { uint64_t ctrl; uint64_t data; };

uint64_t PackCfgCtrl(uint8_t op, uint16_t idx, uint8_t sw) {
  return uint64_t(op & 3u) | (uint64_t(idx & 0x3ffu) << 2) | (uint64_t(sw & 7u) << 12);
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

  // Build (cfg_ctrl, cfg_data) table for Chimera pack
  std::vector<CfgPair> cfgs;
  auto AddCfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    cfgs.push_back({PackCfgCtrl(op, idx, sw), data});
  };
  // Tpl 1 (uPC 0..1): 8B store guest[2] -> [guest[1] + 0]
  AddCfg(CFG_MICRO_PROG, 512 + 1, 0, PackTplDesc(true, 0));
  AddCfg(CFG_MICRO_PROG, 0, 0,
         PackUop(UOP_STORE, 0, 0, REG_GUEST_SLOT, 1, REG_GUEST_SLOT, 2, 3, false, 0));
  AddCfg(CFG_MICRO_PROG, 1, 0, PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));
  // Tpl 2 (uPC 10..11): NOP self-park
  AddCfg(CFG_MICRO_PROG, 512 + 2, 0, PackTplDesc(true, 10));
  AddCfg(CFG_MICRO_PROG, 10, 0,
         PackUop(UOP_BRANCH_COND, REG_NEXT_PC, 0, 0, 0, REG_IMM, 0, 3, false, 0));
  AddCfg(CFG_MICRO_PROG, 11, 0, PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));
  // Tpl 3 (uPC 20..22): Cross-page add idempotent guest[4] = field0 + 0x100, self-park
  AddCfg(CFG_MICRO_PROG, 512 + 3, 0, PackTplDesc(true, 20));
  AddCfg(CFG_MICRO_PROG, 20, 0,
         PackUop(UOP_ADD, REG_GUEST_SLOT, 4, REG_PARSED_FIELD, 0, REG_IMM, 0, 3, false, 0x100));
  AddCfg(CFG_MICRO_PROG, 21, 0,
         PackUop(UOP_BRANCH_COND, REG_NEXT_PC, 0, 0, 0, REG_IMM, 0, 3, false, 0));
  AddCfg(CFG_MICRO_PROG, 22, 0, PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));

  // CAM 0..2: byte0=0x11->tpl1, byte0=0x22->tpl2, byte0=0x33->tpl3 (all extract u16 @[31:16] -> field0)
  auto AddCam = [&](uint16_t ci, uint8_t pat, uint8_t tpl, bool has_f0) {
    AddCfg(CFG_CAM, uint16_t(ci << 5), 0, 0x000000FFULL);
    AddCfg(CFG_CAM, uint16_t(ci << 5), 1, uint64_t(pat));
    AddCfg(CFG_CAM, uint16_t(ci << 5), 2, PackCamCtrl(true, 0x01, 0xFF, 4, tpl));
    AddCfg(CFG_CAM, uint16_t(ci << 5), 3, has_f0 ? PackCamDesc(16, 16, false, 0) : 0ULL);
    AddCfg(CFG_CAM, uint16_t(ci << 5), 4, 0ULL);
  };
  AddCam(0, 0x11, 1, true);
  AddCam(1, 0x22, 2, false);
  AddCam(2, 0x33, 3, true);

  // Manifest (hash = 0xC0DEC001, caps = 0x0F)
  AddCfg(CFG_MANIFEST, 0, 0, 0xC0DEC001ULL | (0xC0DEC001ULL << 32));
  AddCfg(CFG_MANIFEST, 0, 1, uint64_t(kManifestMagic) | (0x0FULL << 32));
  AddCfg(CFG_MANIFEST, 0, 2,
         3ULL | (0ULL << 16) | (32ULL << 32) | (128ULL << 48));

  // Build constants block at kCfgTable + 0x1000 so RV64 loads all 64-bit args cleanly
  constexpr uint64_t kConstsOff = 0x1000;
  // Build bare-metal RV64 program driving Chimera via MMIO (MOSAIC_CLINT_BASE + 0x000..0xFFF)
  Asm a(kRamBase);
  const int entry = a.NewLabel();
  const int cfg_loop = a.NewLabel(), w_cfg = a.NewLabel();
  const int w_vxc = a.NewLabel(), w_axc = a.NewLabel(), w_exc = a.NewLabel();
  const int wait_val = a.NewLabel(), wait_act = a.NewLabel(), wait_ent = a.NewLabel();
  const int w_cmt1 = a.NewLabel(), w_q1 = a.NewLabel(), w_cmt2 = a.NewLabel(), w_q2 = a.NewLabel();
  const int w_cmt3 = a.NewLabel(), w_q3 = a.NewLabel(), w_inv_xc = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  // s0 (x8) = kMmioBase (0x00200000), s1 (x9) = kResultBuf, s2 (x18) = kConsts
  a.Li32(8, kMmioBase);
  a.LaAbs(9, kResultBuf);
  a.LaAbs(18, kCfgTable + kConstsOff);

  // Helper lambdas inside C++ emitter for MMIO polling:
  // Wait XCMD ready (x5 temp)
  auto PollXcmd = [&](int lbl) {
    a.Bind(lbl);
    a.Ld(5, 8, 0x048);
    a.Andi(5, 5, 1);
    a.Bne(5, 0, lbl);
  };

  // Step A: Stage pack (XCMD_STAGE=1)
  a.Addi(5, 0, XCMD_STAGE);
  a.Sd(5, 8, 0x048);
  PollXcmd(w_cfg);

  // Write CFG table (n = cfgs.size() entries, each {ctrl, data} = 16B)
  a.LaAbs(10, kCfgTable);
  a.Addi(11, 0, int(cfgs.size()));
  a.Bind(cfg_loop);
  a.Ld(5, 10, 0);
  a.Sd(5, 8, 0x030);  // CFG_CTRL
  a.Ld(6, 10, 8);
  a.Sd(6, 8, 0x038);  // CFG_DATA
  {
    const int wc = a.NewLabel();
    a.Bind(wc);
    a.Ld(5, 8, 0x038);
    a.Andi(5, 5, 1);
    a.Bne(5, 0, wc);
  }
  a.Addi(10, 10, 16);
  a.Addi(11, 11, -1);
  a.Bne(11, 0, cfg_loop);

  // Validate, Activate, Enter
  a.Addi(5, 0, XCMD_VALIDATE);
  a.Sd(5, 8, 0x048);
  PollXcmd(w_vxc);
  a.Bind(wait_val);
  a.Ld(5, 8, 0x060);
  a.Srli(5, 5, 3);
  a.Andi(5, 5, 7);
  a.Addi(6, 0, 2);
  a.Bne(5, 6, wait_val);

  a.Addi(5, 0, XCMD_ACTIVATE);
  a.Sd(5, 8, 0x048);
  PollXcmd(w_axc);
  a.Bind(wait_act);
  a.Ld(5, 8, 0x060);
  a.Andi(5, 5, 7);
  a.Addi(6, 0, 3);
  a.Bne(5, 6, wait_act);

  a.Addi(5, 0, XCMD_ENTER);
  a.Sd(5, 8, 0x048);
  PollXcmd(w_exc);
  a.Bind(wait_ent);
  a.Ld(5, 8, 0x060);
  a.Srli(5, 5, 14);
  a.Andi(5, 5, 1);
  a.Beq(5, 0, wait_ent);

  // Step B: Core loads kSharedData multiple times to warm Core L1D + LPP-L0 with OLD value
  a.LaAbs(12, kSharedData);
  for (int i = 0; i < 8; ++i) a.Ld(13, 12, 0);
  a.Sd(13, 9, 0);  // result[0] = old value

  // Program Chimera guest[1] = kSharedData, guest[2] = 0xCAFE_F00D_1234_5678, PC = kGuestCode0, PHYS_PAGE
  a.Addi(5, 0, 1);
  a.Sd(5, 8, 0x090);
  a.Sd(12, 8, 0x098);  // guest[1] = kSharedData
  a.Addi(5, 0, 2);
  a.Sd(5, 8, 0x090);
  a.Ld(6, 18, 0);      // const[0] = 0xCAFE_F00D_1234_5678
  a.Sd(6, 8, 0x098);
  a.Ld(6, 18, 8);      // const[1] = kGuestCode0 >> 12
  a.Sd(6, 8, 0x010);   // PHYS_PAGE
  a.Ld(6, 18, 16);     // const[2] = kGuestCode0
  a.Sd(6, 8, 0x008);   // PC_SET
  // Start Chimera (mode=1, perm=1, run=1 -> CTRL = 0x13)
  a.Ld(6, 18, 24);     // const[3] = ctrl_run
  a.Sd(6, 8, 0x000);

  // Wait until TELEM1.commit_ctr >= 1
  a.Bind(w_cmt1);
  a.Ld(5, 8, 0x070);
  a.Srli(5, 5, 32);
  a.Beq(5, 0, w_cmt1);

  // Pause run_en (ctrl_idle = const[4]), wait macro_inflight == 0
  a.Ld(6, 18, 32);
  a.Sd(6, 8, 0x000);
  a.Bind(w_q1);
  a.Ld(5, 8, 0x060);
  a.Srli(5, 5, 16);
  a.Andi(5, 5, 1);
  a.Bne(5, 0, w_q1);

  // Step C: Core loads kSharedData AGAIN -> must observe Chimera's new value via snoop invalidation!
  a.Fence();
  a.Ld(14, 12, 0);
  a.Sd(14, 9, 8);      // result[1] = new value

  // Record CBC DBG field0 before Core->Chimera snoop (kGuestCode0 -> set 0; check way 0 & 1)
  a.Addi(5, 0, 0);
  a.Sd(5, 8, 0x080);
  a.Ld(15, 8, 0x088);
  a.Addi(5, 0, 0x10);
  a.Sd(5, 8, 0x080);
  a.Ld(16, 8, 0x088);
  a.Add(15, 15, 16);
  a.Sd(15, 9, 16);     // result[2] = warm CBC field0 sum (expected 0x1234)

  // Step D: Core stores to kGuestCode0 + 0x20 -> registered Core->Chimera snoop invalidates IBUF & scrubs CBC!
  a.LaAbs(17, kGuestCode0 + 0x20);
  a.Addi(5, 0, 99);
  a.Sd(5, 17, 0);
  a.Fence();
  for (int n = 0; n < 6; ++n) a.Addi(0, 0, 0);

  a.Addi(5, 0, 0);
  a.Sd(5, 8, 0x080);
  a.Ld(15, 8, 0x088);
  a.Addi(5, 0, 0x10);
  a.Sd(5, 8, 0x080);
  a.Ld(16, 8, 0x088);
  a.Add(15, 15, 16);
  a.Sd(15, 9, 24);     // result[3] = scrubbed CBC field0 sum (expected 0!)
  a.Ld(5, 8, 0x060);
  a.Srli(5, 5, 18);
  a.Andi(5, 5, 0xf);
  a.Sd(5, 9, 32);      // result[4] = IBUF bvalid after core store (expected 0!)

  // Step E: Cross-page instruction at kCrossPc (phys_page_lo + explicit phys_page_hi)
  a.Ld(6, 18, 40);     // const[5] = phys_page_lo
  a.Sd(6, 8, 0x010);
  a.Ld(6, 18, 48);     // const[6] = phys_page_hi
  a.Sd(6, 8, 0x018);
  a.Ld(6, 18, 56);     // const[7] = kCrossPc
  a.Sd(6, 8, 0x008);
  a.Ld(5, 8, 0x070);
  a.Srli(7, 5, 32);
  a.Addi(7, 7, 1);     // target commit_ctr = cur + 1
  a.Ld(6, 18, 64);     // const[8] = ctrl_run_hi (phys_hi_val=1, run=1)
  a.Sd(6, 8, 0x000);

  a.Bind(w_cmt2);
  a.Ld(5, 8, 0x070);
  a.Srli(5, 5, 32);
  a.Bltu(5, 7, w_cmt2);

  a.Ld(6, 18, 72);     // const[9] = ctrl_idle_hi
  a.Sd(6, 8, 0x000);
  a.Bind(w_q2);
  a.Ld(5, 8, 0x060);
  a.Srli(5, 5, 16);
  a.Andi(5, 5, 1);
  a.Bne(5, 0, w_q2);

  // Read guest[4] (expected 0x5678 + 0x100 = 0x5778) and CBC DBG for set = (0xE ^ 0xF = 1)
  a.Addi(5, 0, 4);
  a.Sd(5, 8, 0x090);
  a.Ld(5, 8, 0x098);
  a.Sd(5, 9, 40);      // result[5] = guest[4] == 0x5778
  a.Addi(5, 0, 0x01);  // set=1, way=0
  a.Sd(5, 8, 0x080);
  a.Ld(15, 8, 0x088);
  a.Addi(5, 0, 0x11);  // set=1, way=1
  a.Sd(5, 8, 0x080);
  a.Ld(16, 8, 0x088);
  a.Add(15, 15, 16);
  a.Sd(15, 9, 48);     // result[6] = warm cross-page field0 sum (0x5678)

  // Core stores to kCrossPageHiVA (phys_page_hi!) -> MUST invalidate & scrub kCrossPc CBC entry!
  a.LaAbs(17, kCrossPageHiVA);
  a.Addi(5, 0, 77);
  a.Sd(5, 17, 0);
  a.Fence();
  for (int n = 0; n < 6; ++n) a.Addi(0, 0, 0);

  a.Addi(5, 0, 0x01);
  a.Sd(5, 8, 0x080);
  a.Ld(15, 8, 0x088);
  a.Addi(5, 0, 0x11);
  a.Sd(5, 8, 0x080);
  a.Ld(16, 8, 0x088);
  a.Add(15, 15, 16);
  a.Sd(15, 9, 56);     // result[7] = scrubbed cross-page field0 sum (expected 0!)

  // Step F: Re-warm CBC on kGuestCode0, then XCMD_INVALIDATE (op=6) must zero-scrub!
  a.Ld(6, 18, 8);
  a.Sd(6, 8, 0x010);   // PHYS_PAGE
  a.Ld(6, 18, 16);
  a.Sd(6, 8, 0x008);   // PC_SET = kGuestCode0
  a.Ld(5, 8, 0x070);
  a.Srli(7, 5, 32);
  a.Addi(7, 7, 1);     // target commit_ctr = cur + 1
  a.Ld(6, 18, 24);
  a.Sd(6, 8, 0x000);   // run=1
  a.Bind(w_cmt3);
  a.Ld(5, 8, 0x070);
  a.Srli(5, 5, 32);
  a.Bltu(5, 7, w_cmt3);
  a.Ld(6, 18, 32);
  a.Sd(6, 8, 0x000);   // run=0
  a.Bind(w_q3);
  a.Ld(5, 8, 0x060);
  a.Srli(5, 5, 16);
  a.Andi(5, 5, 1);
  a.Bne(5, 0, w_q3);

  a.Addi(5, 0, XCMD_INVALIDATE);
  a.Sd(5, 8, 0x048);
  PollXcmd(w_inv_xc);
  for (int n = 0; n < 4; ++n) a.Addi(0, 0, 0);

  a.Addi(5, 0, 0);
  a.Sd(5, 8, 0x080);
  a.Ld(15, 8, 0x088);
  a.Addi(5, 0, 0x10);
  a.Sd(5, 8, 0x080);
  a.Ld(16, 8, 0x088);
  a.Add(15, 15, 16);
  a.Sd(15, 9, 64);     // result[8] = field0 sum after XCMD_INVALIDATE (expected 0!)

  // Exit tohost=1
  a.Fence();
  a.FenceI();
  a.Addi(5, 0, 1);
  a.LaAbs(6, MOSAIC_TOHOST);
  a.Sd(5, 6, 0);
  a.Fence();
  a.FenceI();
  a.JalSelf();

  // Assemble RAM image
  std::vector<uint8_t> img = a.Bytes();
  img.resize(size_t(kResultBuf - kRamBase) + 0x1000, 0);

  // Write guest instructions into shared RAM
  const uint8_t insn_store[4] = {0x11, 0x00, 0x34, 0x12};
  const uint8_t insn_park[4]  = {0x22, 0x00, 0x00, 0x00};
  const uint8_t insn_cross[4] = {0x33, 0x00, 0x78, 0x56};
  PutBytes(&img, kGuestCode0, insn_store, 4);
  PutBytes(&img, kGuestCode0 + 4, insn_park, 4);
  PutBytes(&img, kCrossPc, insn_cross, 4);

  // Initial shared data
  Put64(&img, kSharedData, 0xAAAABBBB00000001ULL);

  // Write CFG table and 64b constants table
  for (size_t i = 0; i < cfgs.size(); ++i) {
    Put64(&img, kCfgTable + i * 16ULL, cfgs[i].ctrl);
    Put64(&img, kCfgTable + i * 16ULL + 8ULL, cfgs[i].data);
  }
  const uint64_t ctrl_run_lo  = 1ULL | (1ULL << 1) | (0x01ULL << 4) | (0x10ULL << 12) | (1ULL << 28);
  const uint64_t ctrl_idle_lo = 0ULL | (1ULL << 1) | (0x01ULL << 4) | (0x10ULL << 12) | (1ULL << 28);
  const uint64_t ctrl_run_hi  = ctrl_run_lo | (1ULL << 3);
  const uint64_t ctrl_idle_hi = ctrl_idle_lo | (1ULL << 3);
  const uint64_t caddr = kCfgTable + kConstsOff;
  Put64(&img, caddr + 0,  0xCAFEF00D12345678ULL);
  Put64(&img, caddr + 8,  kGuestCode0 >> 12);
  Put64(&img, caddr + 16, kGuestCode0);
  Put64(&img, caddr + 24, ctrl_run_lo);
  Put64(&img, caddr + 32, ctrl_idle_lo);
  Put64(&img, caddr + 40, kCrossPc >> 12);
  Put64(&img, caddr + 48, kCrossPageHiVA >> 12);
  Put64(&img, caddr + 56, kCrossPc);
  Put64(&img, caddr + 64, ctrl_run_hi);
  Put64(&img, caddr + 72, ctrl_idle_hi);

  // Simulate mosaic_chimera_complex
  MemoryModel mem;
  mosaic::Image mimg;
  mosaic::Segment seg;
  seg.vaddr = kRamBase;
  seg.memsz = img.size();
  seg.filesz = img.size();
  seg.flags = 7;
  seg.data = img;
  mimg.segments.push_back(seg);
  mimg.entry = kRamBase;
  err.clear();
  if (!mem.LoadImage(mimg, &err)) {
    std::fprintf(stderr, "LoadImage failed: %s\n", err.c_str());
    return 1;
  }

  Bus core_imem(&mem, 1), ch_imem(&mem, 1), uni_dmem(&mem, 4);
  mosaic::BusResetGate gate_ci, gate_chi, gate_d;
  Vmosaic_chimera_complex dut;

  auto DriveCtrl = [&](bool rst) {
    dut.rst = rst ? 1 : 0;
    dut.cache_en_i = 1;
    dut.fe_opt_en_i = 1;
    dut.unconv_b2_en_i = 1;
    dut.ext_write_valid_i = 0;
    dut.ext_write_addr_i = 0;
    dut.ext_write_bytes_i = 0;
    dut.ch_dbg_guest_idx_i = 0;
    dut.ch_dbg_guest_wr_en_i = 0;
    dut.ch_dbg_guest_wr_idx_i = 0;
    dut.ch_dbg_guest_wr_val_i = 0;
  };

  for (int i = 0; i < 8; ++i) {
    DriveCtrl(true);
    dut.imem_req_ready_i = 1; dut.imem_rsp_valid_i = 0;
    dut.ch_imem_req_ready_i = 1; dut.ch_imem_rsp_valid_i = 0;
    dut.dmem_req_ready_i = 1; dut.dmem_rsp_valid_i = 0;
    dut.clk = 0; dut.eval();
    dut.clk = 1; dut.eval();
    dut.clk = 0; dut.eval();
  }

  constexpr uint64_t kMaxCycles = 150000;
  bool seen_tohost = false;
  int drain = 32;
  for (uint64_t cyc = 0; cyc < kMaxCycles; ++cyc) {
    DriveCtrl(false);
    dut.imem_req_ready_i = 1;
    if (core_imem.HasRsp()) {
      const Rsp& r = core_imem.Current();
      dut.imem_rsp_valid_i = 1; dut.imem_rsp_rdata_i = r.rdata; dut.imem_rsp_fault_i = r.fault ? 1 : 0;
      dut.imem_rsp_id_i = r.id; dut.imem_rsp_epoch_i = r.epoch; dut.imem_rsp_len_i = r.len;
    } else {
      dut.imem_rsp_valid_i = 0; dut.imem_rsp_rdata_i = 0; dut.imem_rsp_fault_i = 0;
      dut.imem_rsp_id_i = 0; dut.imem_rsp_epoch_i = 0; dut.imem_rsp_len_i = 0;
    }

    dut.ch_imem_req_ready_i = 1;
    if (ch_imem.HasRsp()) {
      const Rsp& r = ch_imem.Current();
      dut.ch_imem_rsp_valid_i = 1; dut.ch_imem_rsp_rdata_i = r.rdata; dut.ch_imem_rsp_fault_i = r.fault ? 1 : 0;
    } else {
      dut.ch_imem_rsp_valid_i = 0; dut.ch_imem_rsp_rdata_i = 0; dut.ch_imem_rsp_fault_i = 0;
    }

    dut.dmem_req_ready_i = 1;
    if (uni_dmem.HasRsp()) {
      const Rsp& r = uni_dmem.Current();
      dut.dmem_rsp_valid_i = 1; dut.dmem_rsp_rdata_i = r.rdata; dut.dmem_rsp_fault_i = r.fault ? 1 : 0;
    } else {
      dut.dmem_rsp_valid_i = 0; dut.dmem_rsp_rdata_i = 0; dut.dmem_rsp_fault_i = 0;
    }

    dut.eval();

    if (gate_ci.MayAccept(false, dut.imem_req_valid_o != 0 && dut.imem_req_ready_i != 0)) {
      core_imem.Accept({false, dut.imem_req_addr_o, dut.imem_req_size_o, 0, 0, true,
                        dut.imem_req_id_o, dut.imem_req_epoch_o});
    }
    if (gate_ci.MayDeliver(false) && dut.imem_rsp_valid_i != 0 && dut.imem_rsp_ready_o != 0) core_imem.Pop();
    core_imem.Advance();

    if (gate_chi.MayAccept(false, dut.ch_imem_req_valid_o != 0 && dut.ch_imem_req_ready_i != 0)) {
      ch_imem.Accept({false, dut.ch_imem_req_addr_o, 3, 0, 0, true, 0, 0});
    }
    if (gate_chi.MayDeliver(false) && dut.ch_imem_rsp_valid_i != 0 && dut.ch_imem_rsp_ready_o != 0) ch_imem.Pop();
    ch_imem.Advance();

    if (gate_d.MayAccept(false, dut.dmem_req_valid_o != 0 && dut.dmem_req_ready_i != 0)) {
      uni_dmem.Accept({dut.dmem_req_we_o != 0, dut.dmem_req_addr_o, dut.dmem_req_size_o,
                       dut.dmem_req_wdata_o, uint8_t(dut.dmem_req_wstrb_o), false, 0, 0});
    }
    if (gate_d.MayDeliver(false) && dut.dmem_rsp_valid_i != 0 && dut.dmem_rsp_ready_o != 0) uni_dmem.Pop();
    uni_dmem.Advance();

    dut.clk = 0; dut.eval();
    dut.clk = 1; dut.eval();
    dut.clk = 0; dut.eval();

    if (mem.finished()) seen_tohost = true;
    if (seen_tohost && --drain <= 0) break;
  }

  auto ReadRes = [&](size_t idx) -> uint64_t {
    uint64_t v = 0;
    mem.Read(kResultBuf + idx * 8ULL, 8, &v);
    return v;
  };
  const uint64_t r0 = ReadRes(0), r1 = ReadRes(1), r2 = ReadRes(2), r3 = ReadRes(3);
  const uint64_t r4 = ReadRes(4), r5 = ReadRes(5), r6 = ReadRes(6), r7 = ReadRes(7), r8 = ReadRes(8);

  rep.Check(seen_tohost && mem.passed(),
            "complex: core program finished cleanly via MMIO + shared memory");
  rep.Check(r0 == 0xAAAABBBB00000001ULL,
            "complex: core warmed L1D + LPP-L0 with initial shared data");
  rep.Check(r1 == 0xCAFEF00D12345678ULL && dut.o_snoop_ch_to_core_ctr_o > 0,
            "complex: Chimera store snoop invalidated Core L1D/LPP-L0 (no stale RAM read)");
  rep.Check(r2 == 0x1234ULL && r3 == 0ULL && r4 == 0ULL &&
                dut.o_snoop_core_to_ch_ctr_o > 0 && dut.o_ch_cbc_scrub_ctr_o > 0,
            "complex: Core store to guest code page invalidated Chimera IBUF & scrubbed CBC field0==0");
  rep.Check(r5 == 0x5778ULL && r6 == 0x5678ULL && r7 == 0ULL,
            "complex: Cross-page guest insn invalidated & zero-scrubbed when Core stored to phys_page_hi");
  rep.Check(r8 == 0ULL && dut.o_ch_cbc_dbg_valid_o == 0 && dut.o_ch_cbc_dbg_field0_o == 0ULL,
            "complex: XCMD_INVALIDATE cleared & zero-scrubbed CBC cleanly");
  rep.Check(dut.o_core_commit_ctr_o > 0 && dut.o_ch_commit_ctr_o >= 3 && dut.o_mmio_txn_ctr_o > 0,
            "complex: both Core and Chimera committed transactions through unified complex");

  dut.final();
  return rep.Finish(rep.failures() == 0 ? "PASS" : "FAIL",
                    "checks=" + std::to_string(rep.checks()) +
                        " mmio=" + std::to_string(dut.o_mmio_txn_ctr_o) +
                        " c2ch=" + std::to_string(dut.o_snoop_core_to_ch_ctr_o) +
                        " ch2c=" + std::to_string(dut.o_snoop_ch_to_core_ctr_o));
}
