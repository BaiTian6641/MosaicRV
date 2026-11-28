// ============================================================================
// tb_wave11c.cpp -- CASE=core.wave11c_chimera_fe (Wave 11C)
//
// End-to-end verification on `mosaic_wave11c_tb` (`mosaic_chimera_complex`
// with `FORCE_WAVE10D4=1`, RV64GCV + Chimera Programmable Frontend):
//   Phase 1 (POLICY_CSR_MMIO): M-mode CSR 0x7C0 and Chimera MMIO 0x0A0/0x0A8
//           policy gating (`o_fe_fus_ext_ctr` == 0 when disabled, > 0 enabled).
//           Kills MOSAIC_FE_MUTANT_POLICY_IGNORE.
//   Phase 2 (EXPANDED_FUSION): slli+add, c.slli+c.add, sh2add+sd (live rd0 WB),
//           addi+ld, addi+sd (live rd0 WB), andi+bltu rs3, bgeu x0, srli+blt rs3,
//           plus exact architectural `minstret` accounting.
//           Kills MOSAIC_FUS2_MUTANT_SLLI_ADD_SWAP & MOSAIC_FUS2_MUTANT_ST_DROP_RD0.
//   Phase 3 (FUSED_STORE_DEFUSE): Faulting fused `sh2add+sd` and `addi+sd`
//           trigger Trap-Time De-Fusion Replay delivering precise mepc==pc1,
//           mcause==7, exact mtval, and updated rd0.
//           Kills MOSAIC_FUS2_MUTANT_ST_NO_DEFUSE.
//   Phase 4 (MULTIBR_LBUF): Diamond inner loop with internal forward branch to
//           mid-row target (Row 1, Lane 1), branch mispredict recovery, and
//           CSR 0x7C0 + FENCE.I invalidation (`o_fe_lb_multibr_hit_ctr > 0`).
//           Kills MOSAIC_FE_MUTANT_LBUF_MULTIBR_BAD_LANE.
//   Phase 5 (CHIMERA_WB_COH_SNOOP): Core AMO (`amoswap.d`) to guest code page
//           invalidates & zero-scrubs Chimera CBC via `u_core.o_coh_wr_*`.
//           Kills MOSAIC_CHIMERA_MUTANT_NO_COH_WB_SNOOP.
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

#include "Vmosaic_wave11c_tb.h"

#include "bus_reset_gate.h"
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic::AccessStatus;
using mosaic::MemoryModel;
using mosaic::Options;
using mosaic::Reporter;

namespace {

constexpr uint64_t kRamBase    = MOSAIC_RAM_BASE;
constexpr uint64_t kEntryOff   = 0x1200;
constexpr uint64_t kMmioBase   = MOSAIC_CLINT_BASE;
constexpr uint64_t kGuestCode0 = kRamBase + 0x10000ULL;
constexpr uint64_t kDataBase   = kRamBase + 0x20000ULL;
constexpr uint64_t kSharedData = kRamBase + 0x30000ULL;
constexpr uint64_t kCfgTable   = kRamBase + 0x40000ULL;
constexpr uint64_t kResultBuf  = kRamBase + 0x50000ULL;
constexpr uint64_t kFaultPa    = kRamBase + 0x10000000ULL;

constexpr uint32_t kManifestMagic = 0x43484D33u;

enum CfgOp : uint8_t { CFG_CAM = 0, CFG_PARSE_PROG = 1, CFG_MICRO_PROG = 2, CFG_MANIFEST = 3 };
enum XcmdOp : uint8_t { XCMD_STAGE = 1, XCMD_VALIDATE = 2, XCMD_ACTIVATE = 3, XCMD_ENTER = 4 };
enum UopOp : uint8_t { UOP_STORE = 16, UOP_BRANCH_COND = 17, UOP_EXPANSION_DONE = 20 };
enum RegMux : uint8_t { REG_GUEST_SLOT = 0, REG_IMM = 3, REG_NEXT_PC = 5 };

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

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

class ByteAsm {
 public:
  explicit ByteAsm(uint64_t base) : base_(base) {}

  uint64_t CurPc() const { return base_ + uint64_t(bytes_.size()); }
  uint64_t InsnCount() const { return insn_cnt_; }
  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int64_t(bytes_.size()); }
  uint64_t LabelPc(int lbl) const { return base_ + uint64_t(labels_.at(lbl)); }

  void PadNopsToOffset(uint64_t target_off) {
    if (bytes_.size() > target_off) {
      Fail("ByteAsm", "code already passed target offset");
    }
    if (((target_off - bytes_.size()) & 2ULL) != 0ULL) CNop();
    while (bytes_.size() < target_off) Addi(0, 0, 0);
  }

  void Align8() {
    while ((bytes_.size() & 7u) != 0u) {
      if ((bytes_.size() & 3u) != 0u) CNop();
      else Addi(0, 0, 0);
    }
  }

  // RV64I + A + Zba + Zicsr
  void Lui(int rd, uint32_t imm20) { Emit32(EncU(imm20, rd, 0x37)); }
  void Auipc(int rd, uint32_t imm20) { Emit32(EncU(imm20, rd, 0x17)); }
  void Addi(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 0, rd, 0x13)); }
  void Andi(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 7, rd, 0x13)); }
  void Slli(int rd, int rs1, int sh) { Emit32(EncI(sh & 0x3f, rs1, 1, rd, 0x13)); }
  void Srli(int rd, int rs1, int sh) { Emit32(EncI(sh & 0x3f, rs1, 5, rd, 0x13)); }
  void Add(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x00)); }
  void Sub(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x20)); }
  void Sh2Add(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 4, rd, rs1, rs2, 0x10)); }
  void AmoSwapD(int rd, int rs2, int rs1) {
    const uint32_t w = (0x01u << 27) | (1u << 26) | (1u << 25) |
                       ((uint32_t(rs2) & 0x1fu) << 20) |
                       ((uint32_t(rs1) & 0x1fu) << 15) | (3u << 12) |
                       ((uint32_t(rd) & 0x1fu) << 7) | 0x2fu;
    Emit32(w);
  }

  void Ld(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 3, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm) { Emit32(EncS(imm, rs2, rs1, 3, 0x23)); }

  void Beq(int rs1, int rs2, int lbl) { bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 0}); Emit32(0); }
  void Bne(int rs1, int rs2, int lbl) { bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 1}); Emit32(0); }
  void Blt(int rs1, int rs2, int lbl) { bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 4}); Emit32(0); }
  void Bltu(int rs1, int rs2, int lbl) { bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 6}); Emit32(0); }
  void Bgeu(int rs1, int rs2, int lbl) { bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 7}); Emit32(0); }
  void Jal(int rd, int lbl) { jfix_.push_back({bytes_.size(), lbl, rd}); Emit32(0); }
  void JalSelf() { Emit32(EncJ(0, 0)); }

  void Fence() { Emit32(0x0ff0000fu); }
  void FenceI() { Emit32(0x0000100fu); }
  void Csrr(int rd, int csr) { Emit32(EncI(csr, 0, 2, rd, 0x73)); }
  void Csrw(int csr, int rs1) { Emit32(EncI(csr, rs1, 1, 0, 0x73)); }
  void Mret() { Emit32(0x30200073u); }

  // RVC encoders
  void CNop() { Emit16(0x0001u); }
  void CSlli(int rd, int shamt) {
    const uint32_t u = uint32_t(shamt) & 0x3fu;
    Emit16(uint16_t((((u >> 5) & 1u) << 12) | ((uint32_t(rd) & 0x1fu) << 7) |
                    ((u & 0x1fu) << 2) | 0x2u));
  }
  void CAdd(int rd, int rs2) {
    Emit16(uint16_t((0x9u << 12) | ((uint32_t(rd) & 0x1fu) << 7) |
                    ((uint32_t(rs2) & 0x1fu) << 2) | 0x2u));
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

  void Li32(int rd, uint64_t val) {
    const uint32_t lo_u = uint32_t(val) & 0xfffu;
    const uint32_t hi = uint32_t((val + 0x800ULL) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Lui(rd, hi);
    Addi(rd, rd, lo);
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
  static uint32_t EncR(uint32_t op, uint32_t f3, int rd, int rs1, int rs2, uint32_t f7) {
    return (f7 << 25) | ((uint32_t(rs2) & 0x1fu) << 20) | ((uint32_t(rs1) & 0x1fu) << 15) |
           (f3 << 12) | ((uint32_t(rd) & 0x1fu) << 7) | op;
  }
  static uint32_t EncI(int imm, int rs1, uint32_t f3, int rd, uint32_t op) {
    return ((uint32_t(imm) & 0xfffu) << 20) | ((uint32_t(rs1) & 0x1fu) << 15) |
           (f3 << 12) | ((uint32_t(rd) & 0x1fu) << 7) | op;
  }
  static uint32_t EncS(int imm, int rs2, int rs1, uint32_t f3, uint32_t op) {
    const uint32_t u = uint32_t(imm) & 0xfffu;
    return (((u >> 5) & 0x7fu) << 25) | ((uint32_t(rs2) & 0x1fu) << 20) |
           ((uint32_t(rs1) & 0x1fu) << 15) | (f3 << 12) | ((u & 0x1fu) << 7) | op;
  }
  static uint32_t EncB(int imm, int rs2, int rs1, uint32_t f3) {
    const uint32_t u = uint32_t(imm) & 0x1fffu;
    return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3fu) << 25) |
           ((uint32_t(rs2) & 0x1fu) << 20) | ((uint32_t(rs1) & 0x1fu) << 15) |
           (f3 << 12) | (((u >> 1) & 0xfu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
  }
  static uint32_t EncU(uint32_t imm20, int rd, uint32_t op) {
    return ((imm20 & 0xfffffu) << 12) | ((uint32_t(rd) & 0x1fu) << 7) | op;
  }
  static uint32_t EncJ(int imm, int rd) {
    const uint32_t u = uint32_t(imm) & 0x1fffffu;
    return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3ffu) << 21) |
           (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xffu) << 12) |
           ((uint32_t(rd) & 0x1fu) << 7) | 0x6fu;
  }

  void Emit32(uint32_t w) {
    for (int i = 0; i < 4; i++) bytes_.push_back(uint8_t((w >> (8 * i)) & 0xffu));
    insn_cnt_++;
  }
  void Emit16(uint16_t h) {
    bytes_.push_back(uint8_t(h & 0xffu));
    bytes_.push_back(uint8_t((h >> 8) & 0xffu));
    insn_cnt_++;
  }

  struct BFix { size_t off; int lbl; int rs1; int rs2; uint32_t f3; };
  struct JFix { size_t off; int lbl; int rd; };
  struct LFix { size_t off; int lbl; int rd; };

  uint64_t base_;
  uint64_t insn_cnt_ = 0;
  std::vector<uint8_t> bytes_;
  std::map<int, int64_t> labels_;
  std::vector<BFix> bfix_;
  std::vector<JFix> jfix_;
  std::vector<LFix> lfix_;
  int next_label_ = 1;
};

struct Req {
  bool we = false;
  bool amo = false;
  uint8_t amo_op = 0;
  uint64_t addr = 0;
  uint8_t size = 3;
  uint64_t wdata = 0;
  uint8_t wstrb = 0;
  bool fetch = false;
  uint32_t id = 0;
  uint32_t epoch = 0;
};

struct Rsp {
  uint64_t rdata = 0;
  bool fault = false;
  uint32_t id = 0;
  uint32_t epoch = 0;
  uint8_t len = 4;
  int rem = 0;
};

class Bus {
 public:
  Bus(MemoryModel* mem, int latency) : mem_(mem), lat_(latency) {}
  void Accept(const Req& r) {
    Rsp rsp;
    rsp.id = r.id;
    rsp.epoch = r.epoch;
    rsp.rem = lat_;
    const unsigned nbytes = 1u << (r.size & 3u);
    if (r.fetch) {
      uint64_t v = 0;
      const auto st = mem_->Read(r.addr, nbytes, &v);
      rsp.fault = (st != AccessStatus::kOk);
      rsp.rdata = rsp.fault ? 0ULL : v;
      rsp.len = ((v & 0x3ULL) != 0x3ULL) ? 2 : 4;
    } else if (r.amo) {
      uint64_t oldv = 0;
      const auto st_r = mem_->Read(r.addr, nbytes, &oldv);
      if (st_r != AccessStatus::kOk) {
        rsp.fault = true;
      } else {
        uint64_t newv = r.wdata;
        if (r.amo_op == 0) newv = oldv + r.wdata;
        const auto st_w = mem_->Write(r.addr, nbytes, newv);
        rsp.fault = (st_w != AccessStatus::kOk);
        rsp.rdata = oldv;
      }
    } else if (r.we) {
      if (r.size == 3 && r.wstrb != 0 && r.wstrb != 0xFFu) {
        uint64_t cur = 0;
        const auto st0 = mem_->Read(r.addr, 8, &cur);
        if (st0 != AccessStatus::kOk) {
          rsp.fault = true;
        } else {
          uint64_t merged = cur;
          for (int b = 0; b < 8; ++b) {
            if ((r.wstrb >> b) & 1u) {
              merged = (merged & ~(0xFFULL << (8 * b))) | (r.wdata & (0xFFULL << (8 * b)));
            }
          }
          rsp.fault = (mem_->Write(r.addr, 8, merged) != AccessStatus::kOk);
        }
      } else {
        rsp.fault = (mem_->Write(r.addr, nbytes, r.wdata) != AccessStatus::kOk);
      }
    } else {
      uint64_t v = 0;
      const auto st = mem_->Read(r.addr, nbytes, &v);
      rsp.fault = (st != AccessStatus::kOk);
      rsp.rdata = rsp.fault ? 0ULL : v;
    }
    q_.push_back(rsp);
  }
  bool HasRsp() const { return !q_.empty() && q_.front().rem <= 0; }
  const Rsp& Current() const { return q_.front(); }
  void Pop() { if (!q_.empty()) q_.pop_front(); }
  void Advance() { for (auto& r : q_) if (r.rem > 0) --r.rem; }

 private:
  MemoryModel* mem_;
  int lat_;
  std::deque<Rsp> q_;
};

void Put64(std::vector<uint8_t>* img, uint64_t addr, uint64_t val) {
  const size_t off = size_t(addr - kRamBase);
  if (img->size() < off + 8) img->resize(off + 8, 0);
  for (int i = 0; i < 8; ++i) (*img)[off + size_t(i)] = uint8_t((val >> (8 * i)) & 0xFFULL);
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

  // Build minimal Chimera CFG pack for Phase 5
  std::vector<CfgPair> cfgs;
  auto AddCfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    cfgs.push_back({PackCfgCtrl(op, idx, sw), data});
  };
  // Tpl 1 (uPC 0..1): 8B store guest[2] -> [guest[1] + 0]
  AddCfg(CFG_MICRO_PROG, 512 + 1, 0, PackTplDesc(true, 0));
  AddCfg(CFG_MICRO_PROG, 0, 0,
         PackUop(UOP_STORE, 0, 0, REG_GUEST_SLOT, 1, REG_GUEST_SLOT, 2, 3, false, 0));
  AddCfg(CFG_MICRO_PROG, 1, 0, PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));
  // Tpl 2 (uPC 10..11): self-park
  AddCfg(CFG_MICRO_PROG, 512 + 2, 0, PackTplDesc(true, 10));
  AddCfg(CFG_MICRO_PROG, 10, 0,
         PackUop(UOP_BRANCH_COND, REG_NEXT_PC, 0, 0, 0, REG_IMM, 0, 3, false, 0));
  AddCfg(CFG_MICRO_PROG, 11, 0, PackUop(UOP_EXPANSION_DONE, 0, 0, 0, 0, 0, 0, 3, false, 0));
  // CAM 0..1
  auto AddCam = [&](uint16_t ci, uint8_t pat, uint8_t tpl, bool has_f0) {
    AddCfg(CFG_CAM, uint16_t(ci << 5), 0, 0x000000FFULL);
    AddCfg(CFG_CAM, uint16_t(ci << 5), 1, uint64_t(pat));
    AddCfg(CFG_CAM, uint16_t(ci << 5), 2, PackCamCtrl(true, 0x01, 0xFF, 4, tpl));
    AddCfg(CFG_CAM, uint16_t(ci << 5), 3, has_f0 ? PackCamDesc(16, 16, false, 0) : 0ULL);
    AddCfg(CFG_CAM, uint16_t(ci << 5), 4, 0ULL);
  };
  AddCam(0, 0x11, 1, true);
  AddCam(1, 0x22, 2, false);
  AddCfg(CFG_MANIFEST, 0, 0, 0xC0DEC001ULL | (0xC0DEC001ULL << 32));
  AddCfg(CFG_MANIFEST, 0, 1, uint64_t(kManifestMagic) | (0x0FULL << 32));
  AddCfg(CFG_MANIFEST, 0, 2, 2ULL | (0ULL << 16) | (32ULL << 32) | (128ULL << 48));

  constexpr uint64_t kConstsOff = 0x1000;
  constexpr uint64_t kTrapBufOff = 0x200;  // inside kResultBuf

  ByteAsm a(kRamBase);
  const int entry = a.NewLabel();
  const int trap_handler = a.NewLabel();
  const int p2_taken1 = a.NewLabel(), p2_not_taken = a.NewLabel(), p2_taken2 = a.NewLabel();
  const int p4_loop = a.NewLabel(), p4_skip = a.NewLabel();
  const int cfg_loop = a.NewLabel(), w_cfg = a.NewLabel();
  const int w_vxc = a.NewLabel(), w_axc = a.NewLabel(), w_exc = a.NewLabel();
  const int wait_val = a.NewLabel(), wait_act = a.NewLabel(), wait_ent = a.NewLabel();
  const int w_cmt1 = a.NewLabel(), w_q1 = a.NewLabel();

  a.Jal(0, entry);
  a.PadNopsToOffset(kEntryOff);
  a.Bind(entry);

  // s0 (x8) = kMmioBase, s1 (x9) = kResultBuf, s2 (x18) = kDataBase, s3 (x19) = kConsts
  a.Li32(8, kMmioBase);
  a.LaAbs(9, kResultBuf);
  a.LaAbs(18, kDataBase);
  a.LaAbs(19, kCfgTable + kConstsOff);

  // Install M-mode trap handler in mtvec (CSR 0x305)
  a.LaLabel(5, trap_handler);
  a.Csrw(0x305, 5);

  // ==========================================================================
  // Phase 1: CSR 0x7C0 + Chimera MMIO 0x0A0/0x0A8 programmable policy gating
  // ==========================================================================
  a.Csrr(5, 0x7C0);
  a.Sd(5, 9, 0);          // res[0] = default CSR 0x7C0 (expected 0x1FFFF)

  // Disable all frontend fusion/LBUF rules via CSR 0x7C0 = 0
  a.Csrw(0x7C0, 0);
  a.FenceI();
  a.Csrr(5, 0x7C0);
  a.Sd(5, 9, 8);          // res[1] = CSR 0x7C0 after disable (expected 0)

  // Read FE_TELEM (MMIO +0x0A8) before disabled fusion pairs
  a.Ld(20, 8, 0x0A8);
  a.Fence();
  // Emit 4 slli+add pairs while policy == 0 -> must NOT fuse
  a.Addi(10, 0, 7);
  a.Addi(11, 0, 0x100);
  for (int k = 0; k < 4; ++k) {
    a.Align8();
    a.Slli(6, 10, 2);
    a.Add(6, 6, 11);
  }
  a.Fence();
  a.Ld(21, 8, 0x0A8);
  a.Sub(21, 21, 20);      // lower 32 bits = delta o_fe_fus_ext_ctr while disabled
  a.Sd(21, 9, 16);        // res[2] = disabled ext_fus delta (expected 0!)

  // Override policy ON via Chimera MMIO +0x0A0 = 0x1_0001_FFFF (bit32=ovr, [16:0]=all)
  a.Ld(5, 19, 40);        // const[5] = 0x1_0001_FFFF
  a.Sd(5, 8, 0x0A0);
  a.Fence();
  a.Ld(6, 8, 0x0A0);
  a.Sd(6, 9, 24);         // res[3] = MMIO 0x0A0 readback (expected 0x1_0001_FFFF)
  a.Csrr(7, 0x7C0);
  a.Sd(7, 9, 32);         // res[4] = CSR 0x7C0 observing MMIO override (expected 0x1FFFF)

  // Hand control back to CSR 0x7C0 = 0x1FFFF (clear MMIO override bit 32)
  a.Ld(5, 19, 48);        // const[6] = 0x0001_FFFF
  a.Sd(5, 8, 0x0A0);
  a.Csrw(0x7C0, 5);
  a.FenceI();

  // ==========================================================================
  // Phase 2: Expanded 2-to-1 Macro-Op Fusion + minstret exactness + rd0 WB
  // ==========================================================================
  a.Addi(10, 0, 7);       // a0 = 7
  a.Addi(11, 0, 0x100);   // a1 = 0x100
  a.Ld(12, 19, 56);       // a2 = 0x1122334455667788
  a.Ld(13, 19, 64);       // a3 = 0x99AABBCCDDEEFF01
  a.Addi(14, 0, 0x105);   // a4 = 0x105
  a.Addi(15, 0, 10);      // a5 = 10
  a.Addi(16, 0, 1);       // a6 = 1
  a.Addi(17, 0, 0x200);   // a7 = 0x200
  a.Addi(24, 0, 5);       // s8 (x24) = 5 (for c.slli+c.add)
  a.Addi(25, 0, 0x200);   // s9 (x25) = 0x200
  a.Addi(26, 0, 0);       // s10 (x26) = branch check accumulator

  a.Ld(20, 8, 0x0A8);     // FE_TELEM before Phase 2
  a.FenceI();             // serialize frontend fetch so Phase 2 pairs fetch AFTER snapshot!
  const uint64_t insn_before_p2 = a.InsnCount();
  a.Csrr(22, 0xB02);      // s6 = minstret before

  // Pattern 6a: slli + add (idx=a0=7, base=a1=0x100 -> 0x11C)
  a.Align8();
  a.Slli(6, 10, 2);
  a.Add(6, 6, 11);        // t1 (x6) = (7<<2) + 0x100 = 0x11C

  // Pattern 6b: c.slli + c.add (s8=5, s9=0x200 -> (5<<3)+0x200 = 0x228)
  a.Align8();
  a.CSlli(24, 3);
  a.CAdd(24, 25);         // s8 (x24) = 0x228

  // Pattern 7: sh2add + sd (idx=a0=7, base=s2=kDataBase -> eff_base=kDataBase+28, addr=+8=+36)
  // Actually use a0=8 -> 8<<2 = 32 (8B-aligned!)
  a.Addi(10, 0, 8);       // a0 = 8 -> (8<<2) = 32
  a.Align8();
  a.Sh2Add(7, 10, 18);    // t2 (x7) = kDataBase + 32
  a.Sd(12, 7, 8);         // *(kDataBase + 40) = a2; AND t2 MUST stay kDataBase + 32!

  // Pattern 8a: addi + ld (reads *(kDataBase + 40) via addi +16, ld +24)
  a.Align8();
  a.Addi(28, 18, 16);     // t3 (x28) = kDataBase + 16
  a.Ld(28, 28, 24);       // t3 = *(kDataBase + 40) == a2!

  // Pattern 8b: addi + sd (t4 = kDataBase + 48, *(kDataBase + 64) = a3, live rd0 t4!)
  a.Align8();
  a.Addi(29, 18, 48);     // t4 (x29) = kDataBase + 48
  a.Sd(13, 29, 16);       // *(kDataBase + 64) = a3; AND t4 MUST stay kDataBase + 48!

  // Pattern 5-ext A: andi + bltu rs3 (0x105 & 0xFF = 5 <u 10 -> TAKEN!)
  a.Align8();
  a.Andi(30, 14, 0xFF);   // t5 (x30) = 5
  a.Bltu(30, 15, p2_taken1);
  a.Addi(26, 26, 100);    // skipped (1 insn)
  a.Bind(p2_taken1);
  a.Addi(26, 26, 1);

  // Pattern 5-ext B: addi + bgeu x0 (0 >=u 1 is FALSE -> NOT TAKEN!)
  a.Align8();
  a.Addi(31, 16, 0);      // t6 (x31) = 1
  a.Bgeu(0, 31, p2_not_taken);
  a.Addi(26, 26, 2);      // executed
  a.Bind(p2_not_taken);

  // Pattern 5-ext C: srli + blt rs3 swapped (0x200 >> 4 = 32; 10 < 32 -> TAKEN!)
  a.Align8();
  a.Srli(31, 17, 4);      // t6 (x31) = 32
  a.Blt(15, 31, p2_taken2);
  a.Addi(26, 26, 200);    // skipped (1 insn)
  a.Bind(p2_taken2);
  a.Addi(26, 26, 4);      // s10 (x26) = 1 + 2 + 4 = 7!

  const uint64_t insn_after_p2 = a.InsnCount();
  a.Csrr(23, 0xB02);      // s7 = minstret after
  // Exact retired instructions between csrr(22) and csrr(23): total emitted - 2 skipped
  const uint64_t p2_expected_minstret = (insn_after_p2 - insn_before_p2) - 2ULL;

  a.Ld(21, 8, 0x0A8);     // FE_TELEM after Phase 2
  a.Sub(21, 21, 20);
  a.Sub(23, 23, 22);      // actual minstret delta

  // Store Phase 2 results
  a.Sd(6,  9, 40);        // res[5]  = slli+add (0x11C)
  a.Sd(24, 9, 48);        // res[6]  = c.slli+c.add (0x228)
  a.Sd(7,  9, 56);        // res[7]  = sh2add+sd live rd0 (kDataBase + 32)
  a.Sd(28, 9, 64);        // res[8]  = addi+ld value (0x1122334455667788)
  a.Sd(29, 9, 72);        // res[9]  = addi+sd live rd0 (kDataBase + 48)
  a.Ld(5, 18, 64);
  a.Sd(5,  9, 80);        // res[10] = *(kDataBase + 64) (0x99AABBCCDDEEFF01)
  a.Sd(30, 9, 88);        // res[11] = andi+bltu rd0 (5)
  a.Sd(26, 9, 96);        // res[12] = branch checks (7)
  a.Sd(23, 9, 104);       // res[13] = minstret delta (p2_expected_minstret)
  a.Sd(21, 9, 112);       // res[14] = ext_fus_ctr delta (>= 6)

  // ==========================================================================
  // Phase 3: Faulting Fused Stores (sh2add+sd & addi+sd) Trap-Time De-Fusion
  // ==========================================================================
  // Set trap buffer write pointer in mscratch (CSR 0x340) = kResultBuf + kTrapBufOff
  a.LaAbs(5, kResultBuf + kTrapBufOff);
  a.Csrw(0x340, 5);
  a.Ld(27, 19, 72);       // s11 (x27) = kFaultPa (unmapped -> Store Access Fault, mcause=7)
  a.Addi(10, 0, 8);       // a0 = 8 -> (8<<2) = 32

  // 3a: Faulting fused sh2add + sd
  a.Li32(7, 0xDEAD0001ULL);  // pre-poison t2 (x7)
  a.Align8();
  a.Sh2Add(7, 10, 27);       // pc0: t2 = kFaultPa + 32
  const uint64_t p3a_pc1 = a.CurPc();
  a.Sd(12, 7, 0);            // pc1: faults! Trap handler must see mepc==p3a_pc1, mcause==7, t2==kFaultPa+32

  // 3b: Faulting fused addi + sd
  a.Li32(29, 0xDEAD0002ULL); // pre-poison t4 (x29)
  a.Align8();
  a.Addi(29, 27, 64);        // pc0: t4 = kFaultPa + 64
  const uint64_t p3b_pc1 = a.CurPc();
  a.Sd(13, 29, 8);           // pc1: faults! Trap handler must see mepc==p3b_pc1, mcause==7, t4==kFaultPa+64

  // ==========================================================================
  // Phase 4: Multi-Branch Inner-Loop Buffer (diamond loop, mid-row skip target)
  // ==========================================================================
  a.Addi(20, 0, 31);      // cnt (x20) = 31..1
  a.Addi(21, 0, 0);       // acc (x21) = 0
  a.Align8();
  a.Bind(p4_loop);
  // Row 0: Lane 0 = andi, Lane 1 = beq (internal forward branch)
  a.Andi(5, 20, 8);
  a.Beq(5, 0, p4_skip);
  // Row 1: Lane 0 = then-body (+13), Lane 1 = p4_skip (+1) -> MID-ROW LANE 1!
  a.Addi(21, 21, 13);
  a.Bind(p4_skip);
  a.Addi(21, 21, 1);
  // Row 2: Lane 0 = cnt--, Lane 1 = bne backward loop-closing branch
  a.Addi(20, 20, -1);
  a.Bne(20, 0, p4_loop);

  a.Sd(21, 9, 120);       // res[15] = multi-branch loop acc (expected 239)
  a.Ld(5, 8, 0x0A8);      // FE_TELEM: upper 32 bits = o_fe_lb_multibr_hit_ctr
  a.Srli(5, 5, 32);
  a.Sd(5, 9, 128);        // res[16] = lb_multibr_hit_ctr (expected > 0)

  // Exercise CSR 0x7C0 + FENCE.I invalidation cleanly
  a.Csrr(5, 0x7C0);
  a.Csrw(0x7C0, 5);
  a.FenceI();

  // ==========================================================================
  // Phase 5: Chimera WB-L1D Coherence Snoop via Core AMO (`amoswap.d`)
  // ==========================================================================
  auto PollXcmd = [&](int lbl) {
    a.Bind(lbl);
    a.Ld(5, 8, 0x048);
    a.Andi(5, 5, 1);
    a.Bne(5, 0, lbl);
  };
  a.Addi(5, 0, XCMD_STAGE);
  a.Sd(5, 8, 0x048);
  PollXcmd(w_cfg);

  a.LaAbs(10, kCfgTable);
  a.Addi(11, 0, int(cfgs.size()));
  a.Bind(cfg_loop);
  a.Ld(5, 10, 0);
  a.Sd(5, 8, 0x030);
  a.Ld(6, 10, 8);
  a.Sd(6, 8, 0x038);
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

  // Run Chimera on kGuestCode0 to populate CBC with field0 == 0x1234
  a.LaAbs(12, kSharedData);
  a.Addi(5, 0, 1);
  a.Sd(5, 8, 0x090);
  a.Sd(12, 8, 0x098);     // guest[1] = kSharedData
  a.Addi(5, 0, 2);
  a.Sd(5, 8, 0x090);
  a.Ld(6, 19, 0);         // const[0] = 0xCAFE_F00D_1234_5678
  a.Sd(6, 8, 0x098);      // guest[2]
  a.Ld(6, 19, 8);         // const[1] = kGuestCode0 >> 12
  a.Sd(6, 8, 0x010);
  a.Ld(6, 19, 16);        // const[2] = kGuestCode0
  a.Sd(6, 8, 0x008);
  a.Ld(6, 19, 24);        // const[3] = ctrl_run
  a.Sd(6, 8, 0x000);

  a.Bind(w_cmt1);
  a.Ld(5, 8, 0x070);
  a.Srli(5, 5, 32);
  a.Beq(5, 0, w_cmt1);

  a.Ld(6, 19, 32);        // const[4] = ctrl_idle
  a.Sd(6, 8, 0x000);
  a.Bind(w_q1);
  a.Ld(5, 8, 0x060);
  a.Srli(5, 5, 16);
  a.Andi(5, 5, 1);
  a.Bne(5, 0, w_q1);

  // Read warm CBC field0 sum across ways 0 & 1 of set 0
  a.Addi(5, 0, 0);
  a.Sd(5, 8, 0x080);
  a.Ld(15, 8, 0x088);
  a.Addi(5, 0, 0x10);
  a.Sd(5, 8, 0x080);
  a.Ld(16, 8, 0x088);
  a.Add(15, 15, 16);
  a.Sd(15, 9, 136);       // res[17] = warm CBC field0 (expected 0x1234)

  // Core warms kGuestCode0 + 0x20 into WB-L1D, then executes a cached store hit (sd)
  // -> fires u_core.o_coh_wr_valid WITHOUT external bus write (`core_dmem_wr_v == 0`)!
  a.LaAbs(17, kGuestCode0 + 0x20);
  a.Ld(6, 17, 0);         // allocate cache line into Core WB-L1D
  a.Addi(5, 0, 0x55);
  a.Sd(5, 17, 0);         // WB-L1D store HIT -> fires o_coh_wr_valid, NO external bus write!
  a.Fence();
  for (int n = 0; n < 8; ++n) a.Addi(0, 0, 0);

  // Read CBC field0 sum after AMO snoop -> must be 0 (scrubbed via o_coh_wr_*!)
  a.Addi(5, 0, 0);
  a.Sd(5, 8, 0x080);
  a.Ld(15, 8, 0x088);
  a.Addi(5, 0, 0x10);
  a.Sd(5, 8, 0x080);
  a.Ld(16, 8, 0x088);
  a.Add(15, 15, 16);
  a.Sd(15, 9, 144);       // res[18] = scrubbed CBC field0 after AMO (expected 0!)

  a.EmitExit();

  // ==========================================================================
  // M-mode Trap Handler (records {mepc, mcause, mtval, t2(x7), t4(x29)} = 40B)
  // ==========================================================================
  a.Align8();
  a.Bind(trap_handler);
  a.Csrr(5, 0x340);       // x5 = trap_buf_ptr
  a.Csrr(6, 0x341);       // x6 = mepc
  a.Sd(6, 5, 0);
  a.Addi(6, 6, 4);
  a.Csrw(0x341, 6);       // mepc += 4
  a.Csrr(6, 0x342);       // mcause
  a.Sd(6, 5, 8);
  a.Csrr(6, 0x343);       // mtval
  a.Sd(6, 5, 16);
  a.Sd(7, 5, 24);         // live t2 (x7)
  a.Sd(29, 5, 32);        // live t4 (x29)
  a.Addi(5, 5, 40);
  a.Csrw(0x340, 5);
  a.Mret();

  // Build RAM image
  std::vector<uint8_t> img = a.Bytes();
  img.resize(size_t(kResultBuf - kRamBase) + 0x1000, 0);

  const uint8_t insn_store[4] = {0x11, 0x00, 0x34, 0x12};
  const uint8_t insn_park[4]  = {0x22, 0x00, 0x00, 0x00};
  PutBytes(&img, kGuestCode0, insn_store, 4);
  PutBytes(&img, kGuestCode0 + 4, insn_park, 4);
  Put64(&img, kSharedData, 0xAAAABBBB00000001ULL);

  for (size_t i = 0; i < cfgs.size(); ++i) {
    Put64(&img, kCfgTable + i * 16ULL, cfgs[i].ctrl);
    Put64(&img, kCfgTable + i * 16ULL + 8ULL, cfgs[i].data);
  }
  const uint64_t ctrl_run_lo  = 1ULL | (1ULL << 1) | (0x01ULL << 4) | (0x10ULL << 12) | (1ULL << 28);
  const uint64_t ctrl_idle_lo = 0ULL | (1ULL << 1) | (0x01ULL << 4) | (0x10ULL << 12) | (1ULL << 28);
  const uint64_t caddr = kCfgTable + kConstsOff;
  Put64(&img, caddr + 0,  0xCAFEF00D12345678ULL);
  Put64(&img, caddr + 8,  kGuestCode0 >> 12);
  Put64(&img, caddr + 16, kGuestCode0);
  Put64(&img, caddr + 24, ctrl_run_lo);
  Put64(&img, caddr + 32, ctrl_idle_lo);
  Put64(&img, caddr + 40, 0x10001FFFFULL);
  Put64(&img, caddr + 48, 0x0001FFFFULL);
  Put64(&img, caddr + 56, 0x1122334455667788ULL);
  Put64(&img, caddr + 64, 0x99AABBCCDDEEFF01ULL);
  Put64(&img, caddr + 72, kFaultPa);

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
  Vmosaic_wave11c_tb dut;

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

  constexpr uint64_t kMaxCycles = 250000;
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
      core_imem.Accept({false, false, 0, dut.imem_req_addr_o, dut.imem_req_size_o, 0, 0, true,
                        dut.imem_req_id_o, dut.imem_req_epoch_o});
    }
    if (gate_ci.MayDeliver(false) && dut.imem_rsp_valid_i != 0 && dut.imem_rsp_ready_o != 0) core_imem.Pop();
    core_imem.Advance();

    if (gate_chi.MayAccept(false, dut.ch_imem_req_valid_o != 0 && dut.ch_imem_req_ready_i != 0)) {
      ch_imem.Accept({false, false, 0, dut.ch_imem_req_addr_o, 3, 0, 0, true, 0, 0});
    }
    if (gate_chi.MayDeliver(false) && dut.ch_imem_rsp_valid_i != 0 && dut.ch_imem_rsp_ready_o != 0) ch_imem.Pop();
    ch_imem.Advance();

    if (gate_d.MayAccept(false, dut.dmem_req_valid_o != 0 && dut.dmem_req_ready_i != 0)) {
      uni_dmem.Accept({dut.dmem_req_we_o != 0, dut.dmem_req_amo_o != 0,
                       uint8_t(dut.dmem_req_amo_op_o), dut.dmem_req_addr_o,
                       dut.dmem_req_size_o, dut.dmem_req_wdata_o,
                       uint8_t(dut.dmem_req_wstrb_o), false, 0, 0});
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
  auto ReadTrap = [&](size_t slot, size_t word) -> uint64_t {
    uint64_t v = 0;
    mem.Read(kResultBuf + kTrapBufOff + slot * 40ULL + word * 8ULL, 8, &v);
    return v;
  };

  rep.Check(seen_tohost && mem.passed(), "wave11c: program finished cleanly via tohost");

  // Phase 1 checks
  const uint64_t p1_def = ReadRes(0), p1_dis = ReadRes(1), p1_dis_fus = ReadRes(2) & 0xFFFFFFFFULL;
  const uint64_t p1_mmio = ReadRes(3), p1_csr_ovr = ReadRes(4);
  rep.Check(p1_def == 0x1FFFFULL && p1_dis == 0ULL && p1_mmio == 0x10001FFFFULL && p1_csr_ovr == 0x1FFFFULL,
            "phase1: CSR 0x7C0 and Chimera MMIO 0x0A0 policy read/write/override exact (mmio=0x" +
            std::to_string(p1_mmio) + " csr_ovr=" + std::to_string(p1_csr_ovr) + ")");
  rep.Check(p1_dis_fus == 0ULL,
            "phase1: policy==0 suppresses extended 2-to-1 fusion (delta=" + std::to_string(p1_dis_fus) + ")");

  // Phase 2 checks
  const uint64_t p2_slli = ReadRes(5), p2_cslli = ReadRes(6), p2_shst_rd0 = ReadRes(7);
  const uint64_t p2_addild = ReadRes(8), p2_addist_rd0 = ReadRes(9), p2_addist_mem = ReadRes(10);
  const uint64_t p2_andi_rd0 = ReadRes(11), p2_br = ReadRes(12), p2_minstret = ReadRes(13);
  const uint64_t p2_fus_delta = ReadRes(14) & 0xFFFFFFFFULL;
  rep.Check(p2_slli == 0x11CULL && p2_cslli == 0x228ULL,
            "phase2: slli+add (0x11C) and c.slli+c.add (0x228) exact");
  rep.Check(p2_shst_rd0 == kDataBase + 32ULL && p2_addild == 0x1122334455667788ULL,
            "phase2: sh2add+sd live rd0 WB and addi+ld exact");
  rep.Check(p2_addist_rd0 == kDataBase + 48ULL && p2_addist_mem == 0x99AABBCCDDEEFF01ULL,
            "phase2: addi+sd live rd0 WB and store data exact");
  rep.Check(p2_andi_rd0 == 5ULL && p2_br == 7ULL,
            "phase2: extended zero-carry cmp+br (andi+bltu rs3, bgeu x0, srli+blt rs3) exact");
  rep.Check(p2_minstret == p2_expected_minstret,
            "phase2: minstret exact (" + std::to_string(p2_minstret) + " == " +
            std::to_string(p2_expected_minstret) + ")");
  rep.Check(p2_fus_delta >= 6ULL,
            "phase2: extended fusion counter fired (delta=" + std::to_string(p2_fus_delta) + ")");

  // Phase 3 checks
  const uint64_t t0_epc = ReadTrap(0, 0), t0_cause = ReadTrap(0, 1), t0_tval = ReadTrap(0, 2), t0_rd0 = ReadTrap(0, 3);
  const uint64_t t1_epc = ReadTrap(1, 0), t1_cause = ReadTrap(1, 1), t1_tval = ReadTrap(1, 2), t1_rd0 = ReadTrap(1, 4);
  rep.Check(t0_epc == p3a_pc1 && t0_cause == 7ULL && t0_tval == kFaultPa + 32ULL && t0_rd0 == kFaultPa + 32ULL,
            "phase3a: faulting fused sh2add+sd de-fused precisely (mepc==pc1, mcause==7, rd0 updated)");
  rep.Check(t1_epc == p3b_pc1 && t1_cause == 7ULL && t1_tval == kFaultPa + 72ULL && t1_rd0 == kFaultPa + 64ULL,
            "phase3b: faulting fused addi+sd de-fused precisely (mepc==pc1, mcause==7, rd0 updated)");

  // Phase 4 checks
  const uint64_t p4_acc = ReadRes(15), p4_mb_hits = ReadRes(16);
  rep.Check(p4_acc == 239ULL,
            "phase4: multi-branch diamond inner loop exact (acc=" + std::to_string(p4_acc) + ", exp=239)");
  rep.Check(p4_mb_hits > 0ULL && dut.o_fe_lb_multibr_hit_ctr_o > 0u,
            "phase4: multi-branch LBUF internal forward skip hit (hits=" + std::to_string(p4_mb_hits) + ")");

  // Phase 5 checks
  const uint64_t p5_warm = ReadRes(17), p5_after_amo = ReadRes(18);
  rep.Check(p5_warm == 0x1234ULL && p5_after_amo == 0ULL && dut.o_ch_cbc_scrub_ctr_o > 0u,
            "phase5: Core WB-L1D cached store hit to guest code page invalidated & scrubbed Chimera CBC via o_coh_wr_* (warm=" +
            std::to_string(p5_warm) + " after=" + std::to_string(p5_after_amo) +
            " ch_state=" + std::to_string(dut.o_ch_pack_state_o) +
            " ch_cmt=" + std::to_string(dut.o_ch_commit_ctr_o) +
            " core_cmt=" + std::to_string(dut.o_core_commit_ctr_o) + ")");

  dut.final();
  return rep.Finish(rep.failures() == 0 ? "PASS" : "FAIL",
                    "checks=" + std::to_string(rep.checks()) +
                    " ext_fus=" + std::to_string(dut.o_fe_fus_ext_ctr_o) +
                    " mb_lbuf=" + std::to_string(dut.o_fe_lb_multibr_hit_ctr_o) +
                    " cbc_scrub=" + std::to_string(dut.o_ch_cbc_scrub_ctr_o));
}
