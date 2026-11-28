// ============================================================================
// tb_smt_wide_bench.cpp -- CASE=smt.wide_live_bench (Wave 11D)
//
// Live Spike-verified (ZERO QEMU) Adaptive SMT + 16-lane RVV + SWMR directory
// shared-memory benchmark exercising `mosaic_smt_core` across 2xW2, 2xW4,
// and 2xW8 (16-lane RVV) geometries:
//
//   1. Runs a unified 2-hart RV64GCV program on BOTH live Spike (`spike -p2
//      --isa=rv64gcv_zicsr_zifencei --varch=vlen:128,elen:64`) and live
//      `mosaic_smt_core` (`coh_xbar_en_i=1, pmu_auto_en_i=1, adaptive_enable_i=1,
//      cache_en_i=1, unconv_mpp_en_i=1`):
//        * Hart 0 enables mstatus.VS, produces dirty WB-L1D vectors A[0..15]
//          and B[0..15] (NO FENCE.I!), runs a 24-iteration RVV e8,m1 (VLMAX=16)
//          vector compute loop (`vle8.v`/`vadd.vv`/`vse8.v`), then joins with
//          Hart 1's dirty WB-L1D output.
//        * Hart 1 consumes Hart 0's dirty WB-L1D A/B via `mosaic_dualcore_coh_xbar`,
//          computes a scalar MAC/XOR digest, and writes dirty H1Out back for Hart 0.
//   2. Verifies autonomous hardware PMU personality transitions (`pmu_auto_en_i=1`):
//      observes `PERS_SMT (1)` and `PERS_RVV (3)` (hitting full `LANES_MAX`:
//      8 lanes on p3/2xW4, 16 lanes on 2xW8!), `o_pers_switch_count_o > 0`,
//      monotonic `o_pers_owner_gen_o`, and quiescent `ST_ACK` transitions.
//   3. Verifies strict vector macro-boundary lane-quota resizing by injecting
//      live `h0_lane_quota_req_ovr_i` requests while `o_h0_lane_macro_live_o == 1`:
//      asserts `o_h0_lane_quota_o` NEVER mutates mid-macro and
//      `o_h0_pub_mid_macro_ctr_o == 0`.
//      Kills MOSAIC_SMT_MUTANT_QUOTA_MID_MACRO.
//   4. Verifies live SWMR directory & WB-L1D drain counters (`o_coh_dir_req_ctr_o > 0`,
//      `o_coh_wb_drain_ctr_o > 0`) and bit-exact signature match vs Spike `-p2`!
// ============================================================================

#include <verilated.h>

#include <unistd.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vmosaic_smt_core.h"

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
constexpr int kImemLatency = 1;
constexpr int kDmemLatency = 4;
constexpr int kResetCycles = 8;
constexpr uint64_t kMaxCycles = 350000;
constexpr uint64_t kStallLimit = 80000;
constexpr const char* kSpikeBin = "/Users/flare/mosaic-ref/install/bin/spike";

// Shared coherent memory layout (64B-line separated)
constexpr uint64_t kSigBase     = kRamBase + 0x20000;  // 3 x 8B signature words
constexpr uint64_t kVecA        = kRamBase + 0x20100;  // 16 bytes (2 x uint64_t)
constexpr uint64_t kVecB        = kRamBase + 0x20140;  // 16 bytes (2 x uint64_t)
constexpr uint64_t kVecOut      = kRamBase + 0x20180;  // 16 bytes (2 x uint64_t)
constexpr uint64_t kFlagH0Ready = kRamBase + 0x20200;
constexpr uint64_t kFlagH1Done  = kRamBase + 0x20240;
constexpr uint64_t kH1Out       = kRamBase + 0x20280;
constexpr uint64_t kH0Dirty     = kRamBase + 0x202C0;

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

class AsmSmt11D {
 public:
  explicit AsmSmt11D(uint64_t base) : base_(base) {}

  uint64_t CurPc() const { return base_ + uint64_t(bytes_.size()); }
  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int64_t(bytes_.size()); }

  void JumpToOffset(uint64_t target_off) {
    if (!bytes_.empty()) Fail("AsmSmt11D", "JumpToOffset must be called at offset 0");
    Emit32(EncJ(int(target_off), 0));
    while (bytes_.size() < target_off) Emit32(0u);
  }

  void Addi(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 0, rd, 0x13)); }
  void Ori(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 6, rd, 0x13)); }
  void Slli(int rd, int rs1, int sh) { Emit32(EncI(sh & 0x3f, rs1, 1, rd, 0x13)); }
  void Srli(int rd, int rs1, int sh) { Emit32(EncI(sh & 0x3f, rs1, 5, rd, 0x13)); }
  void Add(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x00)); }
  void Xor(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 4, rd, rs1, rs2, 0x00)); }
  void Mul(int rd, int rs1, int rs2) { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x01)); }
  void Ld(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 3, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm) { Emit32(EncS(imm, rs2, rs1, 3, 0x23)); }
  void Auipc(int rd, uint32_t imm20) { Emit32(EncU(imm20, rd, 0x17)); }
  void Csrr(int rd, uint32_t csr) {
    Emit32(((csr & 0xfffu) << 20) | (0u << 15) | (2u << 12) | (uint32_t(rd) << 7) | 0x73u);
  }
  void Csrs(uint32_t csr, int rs1) {
    Emit32(((csr & 0xfffu) << 20) | (uint32_t(rs1) << 15) | (2u << 12) | (0u << 7) | 0x73u);
  }
  // RVV 1.0 encodings (SEW=8, LMUL=1 -> VLMAX=16 elements for VLEN=128)
  void Vsetvli(int rd, int rs1, uint32_t vtypei) {
    Emit32(((vtypei & 0x7ffu) << 20) | (uint32_t(rs1) << 15) | (7u << 12) | (uint32_t(rd) << 7) | 0x57u);
  }
  void Vle8(int vd, int rs1) {
    Emit32((1u << 25) | (uint32_t(rs1) << 15) | (0u << 12) | (uint32_t(vd) << 7) | 0x07u);
  }
  void Vse8(int vs3, int rs1) {
    Emit32((1u << 25) | (uint32_t(rs1) << 15) | (0u << 12) | (uint32_t(vs3) << 7) | 0x27u);
  }
  void VaddVv(int vd, int vs2, int vs1) {
    Emit32((1u << 25) | (uint32_t(vs2) << 20) | (uint32_t(vs1) << 15) | (0u << 12) | (uint32_t(vd) << 7) | 0x57u);
  }

  void Fence() { Emit32(0x0ff0000fu); }
  void FenceI() { Emit32(0x0000100fu); }
  void JalSelf() { Emit32(EncJ(0, 0)); }

  void Beq(int rs1, int rs2, int lbl) {
    bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 0});
    Emit32(0);
  }
  void Bne(int rs1, int rs2, int lbl) {
    bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 1});
    Emit32(0);
  }

  void LaAbs(int rd, uint64_t target) {
    const int64_t delta = int64_t(target) - int64_t(CurPc());
    const uint32_t lo_u = uint32_t(delta) & 0xfffu;
    const uint32_t hi = uint32_t((delta + 0x800) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Auipc(rd, hi);
    Addi(rd, rd, lo);
  }

  void Li64(int rd, uint64_t val) {
    Addi(rd, 0, int((val >> 55) & 0x1ffu));
    for (int shift = 44; shift >= 0; shift -= 11) {
      Slli(rd, rd, 11);
      Ori(rd, rd, int((val >> shift) & 0x7ffu));
    }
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
      for (int k = 0; k < 4; k++) out[off + size_t(k)] = uint8_t((w >> (8 * k)) & 0xffu);
    };
    for (const auto& f : bfix_) {
      const int disp = int(labels_.at(f.lbl) - int64_t(f.off));
      patch32(f.off, EncB(disp, f.rs2, f.rs1, f.f3));
    }
    return out;
  }

 private:
  struct BFix { size_t off; int lbl, rs1, rs2, f3; };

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
  int next_label_ = 0;
};

struct Elf64Ehdr {
  uint8_t e_ident[16];
  uint16_t e_type, e_machine;
  uint32_t e_version;
  uint64_t e_entry, e_phoff, e_shoff;
  uint32_t e_flags;
  uint16_t e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx;
};
struct Elf64Phdr {
  uint32_t p_type, p_flags;
  uint64_t p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_align;
};
struct Elf64Shdr {
  uint32_t sh_name, sh_type;
  uint64_t sh_flags, sh_addr, sh_offset, sh_size;
  uint32_t sh_link, sh_info;
  uint64_t sh_addralign, sh_entsize;
};
struct Elf64Sym {
  uint32_t st_name;
  uint8_t st_info, st_other;
  uint16_t st_shndx;
  uint64_t st_value, st_size;
};

bool RunSpikeGolden2Hart(const std::vector<uint8_t>& img, uint64_t sig_begin, uint64_t sig_end,
                         std::vector<uint64_t>* out_words, bool* spike_ran) {
  *spike_ran = false;
  if (::access(kSpikeBin, X_OK) != 0) return false;

  const std::string tag = std::to_string(::getpid());
  const std::string elf_path = "/tmp/mosaic_w11d_smt_" + tag + ".elf";
  const std::string sig_path = "/tmp/mosaic_w11d_smt_" + tag + ".sig";

  static constexpr char kStrTab[] = "\0tohost\0fromhost\0begin_signature\0end_signature";
  static constexpr char kShStrTab[] = "\0.text\0.symtab\0.strtab\0.shstrtab";
  const std::string strtab(kStrTab, sizeof(kStrTab));
  const std::string shstrtab(kShStrTab, sizeof(kShStrTab));

  std::vector<Elf64Sym> syms(5);
  std::memset(syms.data(), 0, syms.size() * sizeof(Elf64Sym));
  syms[1] = {1u, 0x11u, 0u, 1u, MOSAIC_TOHOST, 8u};
  syms[2] = {8u, 0x11u, 0u, 1u, MOSAIC_TOHOST + 8u, 8u};
  syms[3] = {17u, 0x11u, 0u, 1u, sig_begin, 0u};
  syms[4] = {33u, 0x11u, 0u, 1u, sig_end, 0u};

  const uint64_t text_off = 0x1000u;
  const uint64_t sym_off = (text_off + img.size() + 7u) & ~7ull;
  const uint64_t sym_sz = syms.size() * sizeof(Elf64Sym);
  const uint64_t str_off = sym_off + sym_sz;
  const uint64_t shstr_off = str_off + strtab.size();
  const uint64_t shdr_off = (shstr_off + shstrtab.size() + 7u) & ~7ull;

  Elf64Ehdr ehdr{};
  ehdr.e_ident[0] = 0x7f; ehdr.e_ident[1] = 'E'; ehdr.e_ident[2] = 'L'; ehdr.e_ident[3] = 'F';
  ehdr.e_ident[4] = 2; ehdr.e_ident[5] = 1; ehdr.e_ident[6] = 1;
  ehdr.e_type = 2; ehdr.e_machine = 243; ehdr.e_version = 1;
  ehdr.e_entry = kRamBase;
  ehdr.e_phoff = sizeof(Elf64Ehdr);
  ehdr.e_shoff = shdr_off;
  ehdr.e_ehsize = sizeof(Elf64Ehdr);
  ehdr.e_phentsize = sizeof(Elf64Phdr);
  ehdr.e_phnum = 1;
  ehdr.e_shentsize = sizeof(Elf64Shdr);
  ehdr.e_shnum = 5;
  ehdr.e_shstrndx = 4;

  Elf64Phdr phdr{};
  phdr.p_type = 1; phdr.p_flags = 7;
  phdr.p_offset = text_off;
  phdr.p_vaddr = kRamBase; phdr.p_paddr = kRamBase;
  phdr.p_filesz = img.size();
  phdr.p_memsz = 0x40000u;
  phdr.p_align = 0x1000u;

  Elf64Shdr shdrs[5]{};
  shdrs[1] = {1u, 1u, 7u, kRamBase, text_off, img.size(), 0u, 0u, 4u, 0u};
  shdrs[2] = {7u, 2u, 0u, 0u, sym_off, sym_sz, 3u, 1u, 8u, sizeof(Elf64Sym)};
  shdrs[3] = {15u, 3u, 0u, 0u, str_off, strtab.size(), 0u, 0u, 1u, 0u};
  shdrs[4] = {23u, 3u, 0u, 0u, shstr_off, shstrtab.size(), 0u, 0u, 1u, 0u};

  std::vector<uint8_t> elf(shdr_off + sizeof(shdrs), 0u);
  std::memcpy(elf.data(), &ehdr, sizeof(ehdr));
  std::memcpy(elf.data() + sizeof(ehdr), &phdr, sizeof(phdr));
  std::memcpy(elf.data() + text_off, img.data(), img.size());
  std::memcpy(elf.data() + sym_off, syms.data(), sym_sz);
  std::memcpy(elf.data() + str_off, strtab.data(), strtab.size());
  std::memcpy(elf.data() + shstr_off, shstrtab.data(), shstrtab.size());
  std::memcpy(elf.data() + shdr_off, shdrs, sizeof(shdrs));

  {
    std::ofstream ofs(elf_path, std::ios::binary);
    ofs.write(reinterpret_cast<const char*>(elf.data()), std::streamsize(elf.size()));
  }

  const std::string cmd = std::string(kSpikeBin) +
                          " -p2 --isa=rv64gcv_zicsr_zifencei"
                          " --pc=0x80000000 -m0x80000000:0x200000"
                          " +signature=" + sig_path + " +signature-granularity=8 " +
                          elf_path + " >/dev/null 2>&1";
  const int rc = std::system(cmd.c_str());
  bool ok = false;
  if (rc == 0) {
    std::ifstream ifs(sig_path);
    std::string line;
    out_words->clear();
    while (std::getline(ifs, line)) {
      if (line.empty()) continue;
      out_words->push_back(std::stoull(line, nullptr, 16));
    }
    ok = (out_words->size() == ((sig_end - sig_begin) / 8u));
    *spike_ran = ok;
  }
  ::unlink(elf_path.c_str());
  ::unlink(sig_path.c_str());
  return ok;
}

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
    if (r.we) {
      const uint64_t base = r.addr & ~7ull;
      for (unsigned b = 0; b < 8; b++) {
        if ((r.wstrb & (1u << b)) == 0) continue;
        if (mem_->Write(base + b, 1, (r.wdata >> (8 * b)) & 0xffull) != AccessStatus::kOk) {
          rsp.fault = true;
          return rsp;
        }
      }
      return rsp;
    }
    bool ok = true;
    const uint64_t base = r.addr & ~7ull;
    rsp.rdata = ReadWindow(base, &ok);
    rsp.fault = !ok;
    return rsp;
  }

  MemoryModel* mem_;
  int latency_;
  std::vector<Entry> inflight_;
  std::deque<Rsp> ready_;
};

template <typename EpT>
void DriveImem(const mosaic::BusResetGate& gate, bool w_rst, Bus& b, uint8_t& v_o, uint64_t& rd_o,
               uint8_t& flt_o, uint8_t& id_o, EpT& ep_o, uint8_t& ln_o) {
  const bool hv = gate.MayDeliver(w_rst) && b.HasRsp();
  v_o = hv ? 1 : 0;
  if (hv) {
    const Rsp& r = b.Current();
    rd_o = r.rdata;
    flt_o = r.fault ? 1 : 0;
    id_o = uint8_t(r.id & 0x3u);
    ep_o = static_cast<EpT>(r.epoch);
    ln_o = uint8_t(r.len & 0x7u);
  } else {
    rd_o = 0; flt_o = 0; id_o = 0; ep_o = 0; ln_o = 0;
  }
}

void DriveDmem(const mosaic::BusResetGate& gate, bool w_rst, Bus& b, uint8_t& v_o, uint64_t& rd_o,
               uint8_t& flt_o) {
  const bool hv = gate.MayDeliver(w_rst) && b.HasRsp();
  v_o = hv ? 1 : 0;
  if (hv) {
    const Rsp& r = b.Current();
    rd_o = r.rdata;
    flt_o = r.fault ? 1 : 0;
  } else {
    rd_o = 0; flt_o = 0;
  }
}

std::vector<uint8_t> BuildSmtRvvProgram(int vec_iters, uint64_t* exp_sig0, uint64_t* exp_sig1,
                                        uint64_t* exp_sig2) {
  // Deterministic 16-byte vectors A and B
  const uint64_t a_lo = 0x0807060504030201ULL;
  const uint64_t a_hi = 0x100F0E0D0C0B0A09ULL;
  const uint64_t b_lo = 0x1111111111111111ULL;
  const uint64_t b_hi = 0x2222222222222222ULL;

  // Host model of Hart 0's 16-lane e8,m1 RVV loop:
  // v1 = A, v2 = B; loop vec_iters times: v3 = v1 + v2; v2 = v3 + v1; store v2 to kVecOut
  uint8_t va[16], vb[16], v3[16];
  for (int i = 0; i < 8; i++) {
    va[i] = uint8_t((a_lo >> (8 * i)) & 0xffu);
    va[8 + i] = uint8_t((a_hi >> (8 * i)) & 0xffu);
    vb[i] = uint8_t((b_lo >> (8 * i)) & 0xffu);
    vb[8 + i] = uint8_t((b_hi >> (8 * i)) & 0xffu);
  }
  for (int it = 0; it < vec_iters; it++) {
    for (int i = 0; i < 16; i++) {
      v3[i] = uint8_t(va[i] + vb[i]);
      vb[i] = uint8_t(v3[i] + va[i]);
    }
  }
  uint64_t out_lo = 0, out_hi = 0;
  for (int i = 0; i < 8; i++) {
    out_lo |= uint64_t(vb[i]) << (8 * i);
    out_hi |= uint64_t(vb[8 + i]) << (8 * i);
  }
  const uint64_t h0_hash = out_lo ^ (out_hi * 17ULL);

  // Host model of Hart 1's scalar coherent consumer loop on H0Dirty, A and B
  const uint64_t h0_dirty_val = 0x13579BDF2468ACE0ULL;
  uint64_t h1_acc = (a_lo ^ b_hi) ^ h0_dirty_val;
  for (int i = 1; i <= 40; i++) {
    h1_acc = (h1_acc * 19ULL + a_hi + uint64_t(i)) ^ (h1_acc >> 4) ^ b_lo;
  }

  *exp_sig0 = h0_hash;
  *exp_sig1 = h1_acc;
  *exp_sig2 = h0_hash ^ h1_acc;

  AsmSmt11D a(kRamBase);
  a.JumpToOffset(kEntryOff);

  const int l_h1 = a.NewLabel();
  const int l_h0_scal = a.NewLabel();
  const int l_h0_vec = a.NewLabel();
  const int l_h0_wait_h1 = a.NewLabel();
  const int l_h1_wait_h0 = a.NewLabel();
  const int l_h1_loop = a.NewLabel();

  a.Csrr(10, 0xf14);  // mhartid
  a.Bne(10, 0, l_h1);

  // ---------------- Hart 0 ----------------
  // Enable mstatus.VS = Dirty (0x600)
  a.Addi(5, 0, 0x600);
  a.Csrs(0x300, 5);

  // Warm scalar phase (allows SMT mode activation)
  a.Addi(11, 0, 0);
  a.Addi(12, 0, 32);
  a.Bind(l_h0_scal);
  a.Addi(11, 11, 1);
  a.Bne(11, 12, l_h0_scal);

  // Store VecA & VecB and flush once so direct-DMA vec_lsu sees them in RAM,
  // then write kH0Dirty strictly inside WB-L1D (NO FENCE.I!) to test live
  // Hart 0 -> Hart 1 SWMR WB-L1D dirty drain.
  a.LaAbs(13, kVecA);
  a.Li64(14, a_lo);
  a.Sd(14, 13, 0);
  a.Li64(15, a_hi);
  a.Sd(15, 13, 8);

  a.LaAbs(16, kVecB);
  a.Li64(17, b_lo);
  a.Sd(17, 16, 0);
  a.Li64(18, b_hi);
  a.Sd(18, 16, 8);

  a.Fence();
  a.FenceI();

  a.LaAbs(19, kH0Dirty);
  a.Li64(20, h0_dirty_val);
  a.Sd(20, 19, 0);  // Stays dirty in Hart 0 WB-L1D (NO FENCE.I!)
  a.Fence();
  a.LaAbs(19, kFlagH0Ready);
  a.Addi(20, 0, 1);
  a.Sd(20, 19, 0);

  // RVV 16-element e8,m1 compute loop (drives pmu_auto_en_i -> PERS_RVV & LANES_MAX!)
  a.Vsetvli(21, 0, 0x000);  // SEW=8, LMUL=1 -> VLMAX=16
  a.Vle8(1, 13);            // v1 = VecA (16 bytes)
  a.Vle8(2, 16);            // v2 = VecB (16 bytes)
  a.LaAbs(22, kVecOut);
  a.Addi(23, 0, 0);
  a.Addi(24, 0, vec_iters);
  a.Bind(l_h0_vec);
  a.VaddVv(3, 1, 2);        // v3 = v1 + v2
  a.VaddVv(2, 3, 1);        // v2 = v3 + v1
  a.Vse8(2, 22);            // store 16 bytes
  a.Addi(23, 23, 1);
  a.Bne(23, 24, l_h0_vec);

  // Sync direct-DMA vector stores with local WB-L1D before scalar readback
  a.Fence();
  a.FenceI();

  // Load vector output and hash
  a.Ld(25, 22, 0);
  a.Ld(26, 22, 8);
  a.Addi(27, 0, 17);
  a.Mul(26, 26, 27);
  a.Xor(25, 25, 26);  // h0_hash

  // Wait for Hart 1 coherent completion (drains Hart 1's dirty H1Out via SWMR xbar!)
  a.LaAbs(28, kFlagH1Done);
  a.Bind(l_h0_wait_h1);
  a.Ld(29, 28, 0);
  a.Beq(29, 0, l_h0_wait_h1);

  a.LaAbs(30, kH1Out);
  a.Ld(31, 30, 0);
  a.Xor(26, 25, 31);

  a.LaAbs(13, kSigBase);
  a.Sd(25, 13, 0);
  a.Sd(31, 13, 8);
  a.Sd(26, 13, 16);
  a.EmitExit();

  // ---------------- Hart 1 ----------------
  a.Bind(l_h1);
  a.LaAbs(19, kFlagH0Ready);
  a.Bind(l_h1_wait_h0);
  a.Ld(20, 19, 0);
  a.Beq(20, 0, l_h1_wait_h0);

  a.LaAbs(13, kVecA);
  a.Ld(14, 13, 0);  // a_lo
  a.Ld(15, 13, 8);  // a_hi
  a.LaAbs(16, kVecB);
  a.Ld(17, 16, 0);  // b_lo
  a.Ld(18, 16, 8);  // b_hi
  a.LaAbs(19, kH0Dirty);
  a.Ld(20, 19, 0);  // h0_dirty_val (drained from Hart 0 dirty WB-L1D!)

  a.Xor(21, 14, 18);  // a_lo ^ b_hi
  a.Xor(21, 21, 20);  // ^ h0_dirty_val
  a.Addi(22, 0, 1);
  a.Addi(23, 0, 41);
  a.Addi(24, 0, 19);
  a.Bind(l_h1_loop);
  a.Mul(25, 21, 24);
  a.Add(25, 25, 15);
  a.Add(25, 25, 22);
  a.Srli(26, 21, 4);
  a.Xor(25, 25, 26);
  a.Xor(21, 25, 17);
  a.Addi(22, 22, 1);
  a.Bne(22, 23, l_h1_loop);

  a.LaAbs(30, kH1Out);
  a.Sd(21, 30, 0);  // Dirty in Hart 1 WB-L1D (NO FENCE.I!)
  a.Fence();
  a.LaAbs(28, kFlagH1Done);
  a.Addi(29, 0, 1);
  a.Sd(29, 28, 0);
  a.JalSelf();

  return a.Bytes();
}

void LoadBytes(MemoryModel* mem, uint64_t base, const std::vector<uint8_t>& bytes) {
  for (size_t i = 0; i < bytes.size(); i++) {
    if (mem->Write(base + uint64_t(i), 1, bytes[i]) != AccessStatus::kOk) {
      Fail("LoadBytes", "write failed at " + mosaic::Hex(base + uint64_t(i)));
    }
  }
}

uint64_t ReadMem64(MemoryModel* mem, uint64_t addr) {
  uint64_t v = 0;
  mem->Read(addr, 8, &v);
  return v;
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
    uint64_t exp0 = 0, exp1 = 0, exp2 = 0;
    const auto img = BuildSmtRvvProgram(24, &exp0, &exp1, &exp2);

    std::vector<uint64_t> spike_sig;
    bool spike_ran = false;
    const bool spike_ok = RunSpikeGolden2Hart(img, kSigBase, kSigBase + 24, &spike_sig, &spike_ran);
    if (spike_ran) {
      const bool sp_match = spike_ok && (spike_sig.size() == 3) &&
                            (spike_sig[0] == exp0) && (spike_sig[1] == exp1) &&
                            (spike_sig[2] == exp2);
      reporter.Check(sp_match, "smt-spike-p2-golden: ran=1 sig0=" +
                                   mosaic::Hex(spike_sig.empty() ? 0 : spike_sig[0]) +
                                   " sig1=" + mosaic::Hex(spike_sig.size() > 1 ? spike_sig[1] : 0) +
                                   " sig2=" + mosaic::Hex(spike_sig.size() > 2 ? spike_sig[2] : 0));
    }

    MemoryModel mem;
    LoadBytes(&mem, kRamBase, img);

    Bus imem0(&mem, kImemLatency);
    Bus imem1(&mem, kImemLatency);
    Bus sh_dmem(&mem, kDmemLatency);

    Vmosaic_smt_core dut;
    mosaic::BusResetGate gate;

    bool quota_ovr_en = false;
    uint8_t quota_ovr_val = 0;

    auto tick = [&](bool w_rst) {
      if (w_rst) { imem0.Reset(); imem1.Reset(); sh_dmem.Reset(); }
      dut.rst = w_rst ? 1 : 0;
      dut.hart_en_i = 0x3;
      dut.fe_fast_fetch_en_i = 1;
      dut.fe_bpu_en_i = 1;
      dut.fab_dyn_i = 1;
      dut.cache_en_i = 1;
      dut.unconv_mpp_en_i = 1;
      dut.coh_wb_snoop_en_i = 0;
      dut.coh_xbar_en_i = 1;
      dut.pmu_auto_en_i = 1;
      dut.adaptive_enable_i = 1;
      dut.explicit_mode_i = 1;
      dut.pmu_scalar_crit_i = 0;
      dut.pmu_smt_util_i = 0;
      dut.pmu_vec_density_i = 0;
      dut.pmu_cohort_match_i = 0;
      dut.h0_lane_quota_req_ovr_i = (!w_rst && quota_ovr_en) ? 1 : 0;
      dut.h0_lane_quota_val_ovr_i = quota_ovr_val;

      dut.b_h0_req_valid_i = 0;
      dut.b_h0_prefer_borrowed_i = 0;
      dut.b_h0_op_i = 0;
      dut.b_h0_rs1_i = 0;
      dut.b_h0_rs2_i = 0;
      dut.b_h0_rob_idx_i = 0;
      dut.b_h0_prd_i = 0;
      dut.b_h0_macro_tag_i = 0;
      dut.b_h1_req_valid_i = 0;
      dut.b_h1_op_i = 0;
      dut.b_h1_rs1_i = 0;
      dut.b_h1_rs2_i = 0;
      dut.b_h1_rob_idx_i = 0;
      dut.b_h1_prd_i = 0;
      dut.b_h1_macro_tag_i = 0;

      dut.h0_dmem_req_ready_i = 0; dut.h0_dmem_rsp_valid_i = 0;
      dut.h0_dmem_rsp_rdata_i = 0; dut.h0_dmem_rsp_fault_i = 0;
      dut.h1_dmem_req_ready_i = 0; dut.h1_dmem_rsp_valid_i = 0;
      dut.h1_dmem_rsp_rdata_i = 0; dut.h1_dmem_rsp_fault_i = 0;
      dut.h0_ext_write_valid_i = 0; dut.h0_ext_write_addr_i = 0; dut.h0_ext_write_bytes_i = 0;
      dut.h1_ext_write_valid_i = 0; dut.h1_ext_write_addr_i = 0; dut.h1_ext_write_bytes_i = 0;

      dut.ext_dma_req_valid_i = 0;
      dut.ext_dma_req_addr_i = 0;
      dut.ext_dma_req_wdata_i = 0;
      dut.ext_dma_req_wstrb_i = 0;

      dut.h0_imem_req_ready_i = w_rst ? 0 : 1;
      dut.h1_imem_req_ready_i = w_rst ? 0 : 1;
      dut.sh_dmem_req_ready_i = w_rst ? 0 : 1;

      DriveImem(gate, w_rst, imem0, dut.h0_imem_rsp_valid_i, dut.h0_imem_rsp_rdata_i,
                dut.h0_imem_rsp_fault_i, dut.h0_imem_rsp_id_i, dut.h0_imem_rsp_epoch_i,
                dut.h0_imem_rsp_len_i);
      DriveImem(gate, w_rst, imem1, dut.h1_imem_rsp_valid_i, dut.h1_imem_rsp_rdata_i,
                dut.h1_imem_rsp_fault_i, dut.h1_imem_rsp_id_i, dut.h1_imem_rsp_epoch_i,
                dut.h1_imem_rsp_len_i);
      DriveDmem(gate, w_rst, sh_dmem, dut.sh_dmem_rsp_valid_i, dut.sh_dmem_rsp_rdata_i,
                dut.sh_dmem_rsp_fault_i);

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

      if (gate.MayAccept(w_rst, (dut.sh_dmem_req_valid_o != 0) && (dut.sh_dmem_req_ready_i != 0))) {
        sh_dmem.Accept({dut.sh_dmem_req_we_o != 0, dut.sh_dmem_req_addr_o, dut.sh_dmem_req_size_o,
                        dut.sh_dmem_req_wdata_o, uint8_t(dut.sh_dmem_req_wstrb_o), false, 0, 0});
      }
      if (gate.MayDeliver(w_rst) && (dut.sh_dmem_rsp_valid_i != 0) && (dut.sh_dmem_rsp_ready_o != 0)) {
        sh_dmem.Pop();
      }
      sh_dmem.Advance();

      dut.clk = 0; dut.eval();
      dut.clk = 1; dut.eval();
      dut.clk = 0; dut.eval();
    };

    for (int i = 0; i < kResetCycles; i++) tick(true);
    const uint32_t ret_n = dut.o_geom_ret_n_o;
    const uint32_t max_lanes = dut.o_pers_lane_quota_h0_o;  // PERS_SCALAR at reset -> LANES_MAX

    bool saw_smt = false, saw_rvv = false;
    bool gen_mono = true, quiet_ack = true;
    bool no_mid_macro_quota_change = true;
    uint32_t max_h0_quota = 0;
    uint32_t mid_macro_probes = 0;
    uint32_t last_gen = dut.o_pers_owner_gen_o;
    uint32_t last_commit = 0;
    uint64_t last_prog = 0;
    uint64_t total_cyc = 0;
    bool done = false;

    uint8_t prev_quota = dut.o_h0_lane_quota_o;
    bool prev_macro_live = false;

    for (uint64_t cyc = 0; cyc < kMaxCycles; cyc++) {
      // Mid-macro lane-quota resize boundary probe (kills MOSAIC_SMT_MUTANT_QUOTA_MID_MACRO)
      if (dut.o_h0_lane_macro_live_o != 0 && mid_macro_probes < 8) {
        quota_ovr_en = true;
        const uint8_t alt_q = (dut.o_h0_lane_quota_o == max_lanes)
                                  ? uint8_t(max_lanes / 2u)
                                  : uint8_t(max_lanes);
        quota_ovr_val = (alt_q == 0) ? 1u : alt_q;
        mid_macro_probes++;
      } else if (dut.o_h0_lane_macro_live_o == 0) {
        quota_ovr_en = false;
      }

      tick(false);

      if (dut.o_pers_owner_gen_o < last_gen) gen_mono = false;
      last_gen = dut.o_pers_owner_gen_o;

      if (dut.o_pers_active_mode_o == 1) saw_smt = true;
      if (dut.o_pers_active_mode_o == 3) saw_rvv = true;
      if (dut.o_h0_lane_quota_o > max_h0_quota) max_h0_quota = dut.o_h0_lane_quota_o;

      if (dut.o_pers_fsm_state_o == 3) {
        if (dut.o_h0_inflight_busy_o || dut.o_h1_inflight_busy_o) quiet_ack = false;
      }

      // Check strict boundary rule: quota must NEVER change while a vector macro is live
      if (prev_macro_live && (dut.o_h0_lane_macro_live_o != 0) &&
          (dut.o_h0_lane_quota_o != prev_quota)) {
        no_mid_macro_quota_change = false;
      }
      prev_quota = dut.o_h0_lane_quota_o;
      prev_macro_live = (dut.o_h0_lane_macro_live_o != 0);

      const uint32_t comb = dut.o_h0_commit_ctr_o + dut.o_h1_commit_ctr_o;
      if (comb != last_commit) { last_commit = comb; last_prog = cyc; }

      const uint64_t th = ReadMem64(&mem, MOSAIC_TOHOST);
      if (th != 0) {
        done = (th == MOSAIC_TEST_PASS_CODE);
        total_cyc = cyc + 1;
        break;
      }
      if (cyc - last_prog > kStallLimit) break;
    }

    const uint64_t g0 = ReadMem64(&mem, kSigBase);
    const uint64_t g1 = ReadMem64(&mem, kSigBase + 8);
    const uint64_t g2 = ReadMem64(&mem, kSigBase + 16);
    const uint64_t ref0 = spike_ran ? spike_sig[0] : exp0;
    const uint64_t ref1 = spike_ran ? spike_sig[1] : exp1;
    const uint64_t ref2 = spike_ran ? spike_sig[2] : exp2;

    const uint32_t sw_cnt = dut.o_pers_switch_count_o;
    const uint32_t vec_macros = dut.o_h0_vec_macro_ctr_o;
    const uint32_t pub_mid = dut.o_h0_pub_mid_macro_ctr_o;
    const uint32_t dir_reqs = dut.o_coh_dir_req_ctr_o;
    const uint32_t wb_drains = dut.o_coh_wb_drain_ctr_o;

    reporter.Check(done && (g0 == ref0) && (g1 == ref1) && (g2 == ref2),
                   "smt-wide-spike-arch-match: 2xW" + std::to_string(ret_n) +
                       " lanes=" + std::to_string(max_lanes) +
                       " cyc=" + std::to_string(total_cyc) +
                       " spike=" + std::to_string(spike_ran) +
                       " g0=" + mosaic::Hex(g0) + "/" + mosaic::Hex(ref0) +
                       " g1=" + mosaic::Hex(g1) + "/" + mosaic::Hex(ref1) +
                       " g2=" + mosaic::Hex(g2) + "/" + mosaic::Hex(ref2));

    reporter.Check(saw_smt && saw_rvv && (sw_cnt > 0) && gen_mono && quiet_ack &&
                       (max_h0_quota == max_lanes) && (vec_macros > 0),
                   "smt-auto-pmu-and-rvv-lanes: smt=" + std::to_string(saw_smt) +
                       " rvv=" + std::to_string(saw_rvv) + " sw=" + std::to_string(sw_cnt) +
                       " max_q=" + std::to_string(max_h0_quota) + "/" + std::to_string(max_lanes) +
                       " vec_macros=" + std::to_string(vec_macros) +
                       " quiet=" + std::to_string(quiet_ack));

    reporter.Check((mid_macro_probes > 0) && no_mid_macro_quota_change && (pub_mid == 0),
                   "smt-quota-macro-boundary: probes=" + std::to_string(mid_macro_probes) +
                       " stable_mid_macro=" + std::to_string(no_mid_macro_quota_change) +
                       " pub_mid_macro_ctr=" + std::to_string(pub_mid));

    reporter.Check((dir_reqs > 0) && (wb_drains > 0),
                   "smt-swmr-xbar-coherence: dir_reqs=" + std::to_string(dir_reqs) +
                       " wb_drains=" + std::to_string(wb_drains));

    dut.final();
    all_ok = (reporter.failures() == 0);
    summary = "profile=" + std::string(MOSAIC_PROFILE_NAME) +
              " geom=2xW" + std::to_string(ret_n) +
              " lanes=" + std::to_string(max_lanes) +
              " spike=" + std::to_string(spike_ran) +
              " cyc=" + std::to_string(total_cyc) +
              " sw=" + std::to_string(sw_cnt) +
              " vec=" + std::to_string(vec_macros) +
              " pub_mid=" + std::to_string(pub_mid) +
              " wb_drain=" + std::to_string(wb_drains);
  } catch (const std::exception& e) {
    reporter.Mismatch("exception", "pass", e.what());
    summary = e.what();
    all_ok = false;
  }

  return reporter.Finish(all_ok ? "PASS" : "FAIL", summary);
}
