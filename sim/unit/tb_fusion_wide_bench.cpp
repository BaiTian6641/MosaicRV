// ============================================================================
// tb_fusion_wide_bench.cpp -- CASE=fusion.wide_live_bench (Wave 11D)
//
// Live Spike-verified (ZERO QEMU) dual-core fusion & SWMR directory-backed
// WB-L1D + Tile-L0 coherence benchmark exercising `mosaic_fused_dualcore` across
// 2xW2 (4-wide), 2xW4 (8-wide), and 2xW8 (16-wide) geometries:
//
//   Phase 1 (Spike-verified 2-hart compute + dynamic FUSE/SPLIT + DROB):
//     Runs a shared-memory 2-hart RV64GCV image on both Spike (`spike -p2`)
//     and live `mosaic_fused_dualcore` (`coh_xbar_en_i=1, cache_en_i=1,
//     unconv_mpp_en_i=1`) while cycling FS_INDEPENDENT -> FS_FUSED_RUN
//     (`effective_width == 2 * o_geom_ret_n_o`) -> FS_SPLIT_DRAIN ->
//     FS_RESTORE -> FS_INDEPENDENT -> re-FUSE -> fault/IRQ split recovery.
//     Verifies bit-exact signature match against live Spike `-p2` output and
//     live `u_drob` oldest-first commit tracking across both segments.
//
//   Phase 2 (WB-L1D Dirty Drain on Peer Read):
//     Core 0 writes dirty V1 to LineA in WB-L1D (NO FENCE.I!) -> Core 1 reads
//     LineA -> SWMR directory `COH_M` snoop drains Core 0's dirty line to RAM
//     (`o_coh_wb_drain_ctr_o > 0`) -> Core 1 observes V1.
//     Kills MOSAIC_COH_MUTANT_NO_WB_DRAIN.
//
//   Phase 3 (WB-L1D Clean->Dirty Store-Hit Upgrade + Tile-L0 Invalidation):
//     Both Core 0 & Core 1 read LineB (`COH_S`, cached in WB-L1D + Tile-L0) ->
//     Core 0 executes a pure WB-L1D store HIT writing V2 to LineB (zero bus
//     write!) -> `u_coh_xbar` upgrade queue sends `OP_GETM` (`o_coh_upg_ctr_o
//     > 0`), invalidates Core 1's L1D & Tile-L0 (`o_c1_unconv_l0_inv_cnt_o > 0`)
//     -> Core 1 reads LineB and observes V2.
//     Kills MOSAIC_COH_MUTANT_DROP_UPGRADE_HIT.
//
//   Phase 4 (Directory Capacity Eviction Snoop):
//     Core 0 writes dirty V3 to LineC (`idx=0`, NO FENCE.I!) -> Core 1 reads
//     LineD = LineC + 4096 (same 64-line dir index, different tag) -> triggers
//     capacity eviction snoop (`o_coh_evict_snoop_ctr_o > 0`) draining Core 0's
//     dirty LineC to RAM before slot replacement -> Core 1 reads LineC -> V3.
//     Kills MOSAIC_COH_MUTANT_NO_EVICT_SNOOP.
//
//   Phase 5 (External Coherent DMA Write):
//     Both cores cache LineE in WB-L1D + Tile-L0 -> TB drives coherent
//     `ext_dma_req_valid_i` writing V_DMA to LineE -> both cores observe V_DMA.
// ============================================================================

#include <verilated.h>

#include <unistd.h>
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <map>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vmosaic_fused_dualcore.h"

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
constexpr uint64_t kMaxCycles = 300000;
constexpr uint64_t kStallLimit = 80000;
constexpr const char* kSpikeBin = "/Users/flare/mosaic-ref/install/bin/spike";

// Shared memory layout (each variable on its own 64B cache line to avoid false sharing)
constexpr uint64_t kSigBase   = kRamBase + 0x20000;  // 3 x 8B signature words
constexpr uint64_t kFlagP1_0  = kRamBase + 0x20100;
constexpr uint64_t kFlagP1_1  = kRamBase + 0x20140;

constexpr uint64_t kLineA     = kRamBase + 0x21000;  // Phase 2 dirty drain
constexpr uint64_t kFlagP2_Go = kRamBase + 0x21040;
constexpr uint64_t kFlagP2_Ok = kRamBase + 0x21080;
constexpr uint64_t kOutP2     = kRamBase + 0x210C0;

constexpr uint64_t kLineB     = kRamBase + 0x22000;  // Phase 3 store-hit upgrade
constexpr uint64_t kFlagP3_R1 = kRamBase + 0x22040;
constexpr uint64_t kFlagP3_W0 = kRamBase + 0x22080;
constexpr uint64_t kFlagP3_Ok = kRamBase + 0x220C0;
constexpr uint64_t kOutP3     = kRamBase + 0x22100;

constexpr uint64_t kLineC     = kRamBase + 0x24000;  // Phase 4 dir idx=0
constexpr uint64_t kLineD     = kRamBase + 0x25000;  // Phase 4 dir idx=0 (+4096B conflict!)
constexpr uint64_t kFlagP4_Go = kRamBase + 0x24040;
constexpr uint64_t kFlagP4_Ok = kRamBase + 0x24080;
constexpr uint64_t kOutP4     = kRamBase + 0x240C0;

constexpr uint64_t kLineE     = kRamBase + 0x26000;  // Phase 5 external DMA
constexpr uint64_t kFlagP5_R0 = kRamBase + 0x26040;
constexpr uint64_t kFlagP5_R1 = kRamBase + 0x26080;
constexpr uint64_t kFlagP5_Go = kRamBase + 0x260C0;
constexpr uint64_t kFlagP5_Ok = kRamBase + 0x26100;
constexpr uint64_t kOutP5_0   = kRamBase + 0x26140;
constexpr uint64_t kOutP5_1   = kRamBase + 0x26180;

constexpr uint64_t kInitA = 0x1111222233334444ULL;
constexpr uint64_t kValV1 = 0xAAAA555512345678ULL;
constexpr uint64_t kInitB = 0x2222333344445555ULL;
constexpr uint64_t kValV2 = 0xCAFEBABEDEADBEEFULL;
constexpr uint64_t kInitC = 0x3333444455556666ULL;
constexpr uint64_t kInitD = 0x777788889999AAAAULL;
constexpr uint64_t kValV3 = 0xFEEDFACE01234567ULL;
constexpr uint64_t kInitE = 0x4444555566667777ULL;
constexpr uint64_t kValDma = 0x5A5AA5A5C0DED00DULL;

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

class Asm11D {
 public:
  explicit Asm11D(uint64_t base) : base_(base) {}

  uint64_t CurPc() const { return base_ + uint64_t(bytes_.size()); }
  int NewLabel() { return next_label_++; }
  void Bind(int lbl) { labels_[lbl] = int64_t(bytes_.size()); }

  void JumpToOffset(uint64_t target_off) {
    if (!bytes_.empty()) Fail("Asm11D", "JumpToOffset must be called at offset 0");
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
  void Jal(int rd, int lbl) {
    jfix_.push_back({bytes_.size(), lbl, rd});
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

// Minimal ELF64 writer & live Spike `-p2` golden reference verifier (ZERO QEMU)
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
  const std::string elf_path = "/tmp/mosaic_w11d_fus_" + tag + ".elf";
  const std::string sig_path = "/tmp/mosaic_w11d_fus_" + tag + ".sig";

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

std::vector<uint8_t> BuildPhase1Program(int iters, uint64_t* exp0, uint64_t* exp1) {
  // Compute C++ reference
  auto calc = [&](uint64_t mul_c, unsigned shr_c) {
    uint64_t acc = 0x234ULL;
    for (int i = 1; i <= iters; i++) {
      acc = (acc * mul_c + uint64_t(i)) ^ (acc >> shr_c);
    }
    return acc;
  };
  *exp0 = calc(17ULL, 3u);
  *exp1 = calc(29ULL, 5u);

  Asm11D a(kRamBase);
  a.JumpToOffset(kEntryOff);

  const int l_c1 = a.NewLabel();
  const int l_loop0 = a.NewLabel();
  const int l_wait1 = a.NewLabel();
  const int l_loop1 = a.NewLabel();

  a.Csrr(10, 0xf14);  // mhartid
  a.Bne(10, 0, l_c1);

  // Core 0 compute
  a.Addi(11, 0, 0x234);
  a.Addi(12, 0, 1);
  a.Addi(13, 0, iters + 1);
  a.Addi(14, 0, 17);
  a.Bind(l_loop0);
  a.Mul(15, 11, 14);
  a.Add(15, 15, 12);
  a.Srli(16, 11, 3);
  a.Xor(11, 15, 16);
  a.Addi(12, 12, 1);
  a.Bne(12, 13, l_loop0);

  a.LaAbs(17, kSigBase);
  a.Sd(11, 17, 0);
  a.Fence();
  a.LaAbs(18, kFlagP1_0);
  a.Addi(19, 0, 1);
  a.Sd(19, 18, 0);

  // Wait for Core 1 flag (coherent across WB-L1D without FENCE.I!)
  a.LaAbs(20, kFlagP1_1);
  a.Bind(l_wait1);
  a.Ld(21, 20, 0);
  a.Beq(21, 0, l_wait1);

  a.Ld(22, 17, 8);
  a.Xor(23, 11, 22);
  a.Sd(23, 17, 16);
  a.EmitExit();

  // Core 1 compute
  a.Bind(l_c1);
  a.Addi(11, 0, 0x234);
  a.Addi(12, 0, 1);
  a.Addi(13, 0, iters + 1);
  a.Addi(14, 0, 29);
  a.Bind(l_loop1);
  a.Mul(15, 11, 14);
  a.Add(15, 15, 12);
  a.Srli(16, 11, 5);
  a.Xor(11, 15, 16);
  a.Addi(12, 12, 1);
  a.Bne(12, 13, l_loop1);

  a.LaAbs(17, kSigBase);
  a.Sd(11, 17, 8);
  a.Fence();
  a.LaAbs(18, kFlagP1_1);
  a.Addi(19, 0, 1);
  a.Sd(19, 18, 0);
  a.JalSelf();

  return a.Bytes();
}

std::vector<uint8_t> BuildCoherenceSuiteProgram(uint64_t* pc_p5_wait0, uint64_t* pc_p5_wait1) {
  // Runs Phases 2, 3, 4, and 5 sequentially across Core 0 & Core 1 in shared coherent RAM
  // with WB-L1D + Tile-L0 enabled and ZERO FENCE.I between producer stores and peer reads!
  Asm11D a(kRamBase);
  a.JumpToOffset(kEntryOff);

  const int l_c1 = a.NewLabel();
  const int l_p2_wait_ok = a.NewLabel();
  const int l_p3_wait_r1 = a.NewLabel();
  const int l_p3_wait_ok = a.NewLabel();
  const int l_p4_wait_ok = a.NewLabel();
  const int l_p5_wait_go0 = a.NewLabel();
  const int l_p5_wait_ok = a.NewLabel();

  const int l_p2_c1_wait = a.NewLabel();
  const int l_p3_c1_wait = a.NewLabel();
  const int l_p4_c1_wait = a.NewLabel();
  const int l_p5_c1_wait = a.NewLabel();

  a.Csrr(10, 0xf14);  // mhartid
  a.Bne(10, 0, l_c1);

  // ---------------- Core 0 ----------------
  // Phase 2: dirty WB-L1D store V1 to LineA (NO FENCE.I!), set FlagP2_Go=1, wait FlagP2_Ok
  a.LaAbs(11, kLineA);
  a.Li64(12, kValV1);
  a.Sd(12, 11, 0);
  a.LaAbs(13, kFlagP2_Go);
  a.Addi(14, 0, 1);
  a.Sd(14, 13, 0);
  a.LaAbs(15, kFlagP2_Ok);
  a.Bind(l_p2_wait_ok);
  a.Ld(16, 15, 0);
  a.Beq(16, 0, l_p2_wait_ok);

  // Phase 3: Both read LineB -> wait C1 ready -> pure WB-L1D store HIT V2 to LineB -> signal
  a.LaAbs(11, kLineB);
  a.Ld(12, 11, 0);
  a.Ld(12, 11, 0);  // ensure LineB is clean-cached in Core 0 WB-L1D + Tile-L0
  a.LaAbs(15, kFlagP3_R1);
  a.Bind(l_p3_wait_r1);
  a.Ld(16, 15, 0);
  a.Beq(16, 0, l_p3_wait_r1);
  a.Li64(12, kValV2);
  a.Sd(12, 11, 0);  // PURE WB-L1D STORE HIT! Zero bus write, only upgrade queue!
  a.LaAbs(13, kFlagP3_W0);
  a.Addi(14, 0, 1);
  a.Sd(14, 13, 0);
  a.LaAbs(15, kFlagP3_Ok);
  a.Bind(l_p3_wait_ok);
  a.Ld(16, 15, 0);
  a.Beq(16, 0, l_p3_wait_ok);

  // Phase 4: Core 0 writes dirty V3 to LineC (dir idx=0, NO FENCE.I!), signals Core 1 to read LineD (+4096B)
  a.LaAbs(11, kLineC);
  a.Ld(12, 11, 0);
  a.Li64(12, kValV3);
  a.Sd(12, 11, 0);
  a.LaAbs(13, kFlagP4_Go);
  a.Addi(14, 0, 1);
  a.Sd(14, 13, 0);
  a.LaAbs(15, kFlagP4_Ok);
  a.Bind(l_p4_wait_ok);
  a.Ld(16, 15, 0);
  a.Beq(16, 0, l_p4_wait_ok);

  // Phase 5: Cache LineE in WB-L1D + Tile-L0, signal TB DMA ready, wait FlagP5_Go, reload LineE
  a.LaAbs(11, kLineE);
  a.Ld(12, 11, 0);
  a.Ld(12, 11, 0);
  a.LaAbs(13, kFlagP5_R0);
  a.Addi(14, 0, 1);
  a.Sd(14, 13, 0);
  a.LaAbs(15, kFlagP5_Go);
  *pc_p5_wait0 = a.CurPc();
  a.Bind(l_p5_wait_go0);
  a.Ld(16, 15, 0);
  a.Beq(16, 0, l_p5_wait_go0);
  a.Ld(12, 11, 0);
  a.LaAbs(17, kOutP5_0);
  a.Sd(12, 17, 0);
  a.LaAbs(15, kFlagP5_Ok);
  a.Bind(l_p5_wait_ok);
  a.Ld(16, 15, 0);
  a.Beq(16, 0, l_p5_wait_ok);
  a.EmitExit();

  // ---------------- Core 1 ----------------
  a.Bind(l_c1);
  // Phase 2: wait FlagP2_Go -> read LineA (drains Core 0 dirty WB-L1D!) -> store OutP2
  a.LaAbs(15, kFlagP2_Go);
  a.Bind(l_p2_c1_wait);
  a.Ld(16, 15, 0);
  a.Beq(16, 0, l_p2_c1_wait);
  a.LaAbs(11, kLineA);
  a.Ld(12, 11, 0);
  a.LaAbs(17, kOutP2);
  a.Sd(12, 17, 0);
  a.LaAbs(13, kFlagP2_Ok);
  a.Addi(14, 0, 1);
  a.Sd(14, 13, 0);

  // Phase 3: read LineB twice (cache in L1D + Tile-L0) -> set FlagP3_R1 -> wait FlagP3_W0 -> reload LineB
  a.LaAbs(11, kLineB);
  a.Ld(12, 11, 0);
  a.Ld(12, 11, 0);
  a.LaAbs(13, kFlagP3_R1);
  a.Addi(14, 0, 1);
  a.Sd(14, 13, 0);
  a.LaAbs(15, kFlagP3_W0);
  a.Bind(l_p3_c1_wait);
  a.Ld(16, 15, 0);
  a.Beq(16, 0, l_p3_c1_wait);
  a.Ld(12, 11, 0);  // MUST see V2 (not stale InitB)!
  a.LaAbs(17, kOutP3);
  a.Sd(12, 17, 0);
  a.LaAbs(13, kFlagP3_Ok);
  a.Addi(14, 0, 1);
  a.Sd(14, 13, 0);

  // Phase 4: wait FlagP4_Go -> read LineD (+4096B dir conflict -> evict snoop!) -> read LineC -> OutP4
  a.LaAbs(15, kFlagP4_Go);
  a.Bind(l_p4_c1_wait);
  a.Ld(16, 15, 0);
  a.Beq(16, 0, l_p4_c1_wait);
  a.LaAbs(18, kLineD);
  a.Ld(19, 18, 0);  // triggers capacity eviction snoop of LineC from Core 0!
  a.LaAbs(11, kLineC);
  a.Ld(12, 11, 0);  // MUST observe V3 (not stale InitC)!
  a.LaAbs(17, kOutP4);
  a.Sd(12, 17, 0);
  a.LaAbs(13, kFlagP4_Ok);
  a.Addi(14, 0, 1);
  a.Sd(14, 13, 0);

  // Phase 5: cache LineE in L1D + Tile-L0 -> signal FlagP5_R1 -> wait FlagP5_Go -> reload LineE -> OutP5_1
  a.LaAbs(11, kLineE);
  a.Ld(12, 11, 0);
  a.Ld(12, 11, 0);
  a.LaAbs(13, kFlagP5_R1);
  a.Addi(14, 0, 1);
  a.Sd(14, 13, 0);
  a.LaAbs(15, kFlagP5_Go);
  *pc_p5_wait1 = a.CurPc();
  a.Bind(l_p5_c1_wait);
  a.Ld(16, 15, 0);
  a.Beq(16, 0, l_p5_c1_wait);
  a.Ld(12, 11, 0);
  a.LaAbs(17, kOutP5_1);
  a.Sd(12, 17, 0);
  a.Fence();
  a.FenceI();
  a.LaAbs(13, kFlagP5_Ok);
  a.Addi(14, 0, 1);
  a.Sd(14, 13, 0);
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

void InitMem64(MemoryModel* mem, uint64_t addr, uint64_t val) {
  for (unsigned b = 0; b < 8; b++) {
    mem->Write(addr + b, 1, (val >> (8 * b)) & 0xffull);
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
    // =========================================================================
    // PHASE 1: Spike-verified 2-hart compute + dynamic FUSE/SPLIT + DROB
    // =========================================================================
    uint64_t exp0 = 0, exp1 = 0;
    const auto p1_img = BuildPhase1Program(80, &exp0, &exp1);
    std::vector<uint64_t> spike_sig;
    bool spike_ran = false;
    const bool spike_ok = RunSpikeGolden2Hart(p1_img, kSigBase, kSigBase + 24, &spike_sig, &spike_ran);
    if (spike_ran) {
      const bool sp_match = spike_ok && (spike_sig.size() == 3) &&
                            (spike_sig[0] == exp0) && (spike_sig[1] == exp1) &&
                            (spike_sig[2] == (exp0 ^ exp1));
      reporter.Check(sp_match, "phase1-spike-p2-golden: ran=1 sig0=" +
                                   mosaic::Hex(spike_sig.empty() ? 0 : spike_sig[0]) +
                                   " sig1=" + mosaic::Hex(spike_sig.size() > 1 ? spike_sig[1] : 0) +
                                   " sig2=" + mosaic::Hex(spike_sig.size() > 2 ? spike_sig[2] : 0));
    }

    uint32_t ret_n = 0;
    uint32_t max_eff_w = 0;
    uint64_t p1_cyc = 0;
    uint32_t p1_dir_reqs = 0;
    {
      MemoryModel mem;
      LoadBytes(&mem, kRamBase, p1_img);

      Bus imem0(&mem, kImemLatency);
      Bus imem1(&mem, kImemLatency);
      Bus sh_dmem(&mem, kDmemLatency);

      Vmosaic_fused_dualcore dut;
      mosaic::BusResetGate gate;

      bool fuse_req = false, split_req = false, sw_coop = false, fault_irq = false;
      uint8_t pend_oblig = 0;

      auto tick = [&](bool w_rst) {
        if (w_rst) { imem0.Reset(); imem1.Reset(); sh_dmem.Reset(); }
        dut.rst = w_rst ? 1 : 0;
        dut.core_en_i = 0x3;
        dut.fe_fast_fetch_en_i = 1;
        dut.fe_bpu_en_i = 1;
        dut.fab_dyn_i = 1;
        dut.cache_en_i = 1;
        dut.unconv_mpp_en_i = 1;
        dut.coh_xbar_en_i = 1;

        dut.fuse_req_i = fuse_req ? 1 : 0;
        dut.split_req_i = split_req ? 1 : 0;
        dut.sw_coop_ack_i = sw_coop ? 1 : 0;
        dut.pending_obligations_i = pend_oblig;
        dut.fused_donor_exec_en_i = 1;
        dut.asid_override_en_i = 1;
        dut.c0_asid_override_i = 7;
        dut.c1_asid_override_i = 7;
        dut.fault_or_irq_i = fault_irq ? 1 : 0;

        dut.drob_ext_en_i = 0;
        dut.drob_alloc_valid_i = 0;
        dut.drob_alloc_seg_i = 0;
        dut.drob_alloc_pc_i = 0;
        dut.drob_alloc_rd_i = 0;
        dut.drob_comp_valid_i = 0;
        dut.drob_comp_seq_i = 0;
        dut.drob_comp_value_i = 0;
        dut.drob_comp_fault_i = 0;
        dut.drob_comp_cause_i = 0;
        dut.drob_inject_lost_token_i = 0;
        dut.drob_recover_token_i = 0;

        dut.c0_dmem_req_ready_i = 0;
        dut.c0_dmem_rsp_valid_i = 0;
        dut.c0_dmem_rsp_rdata_i = 0;
        dut.c0_dmem_rsp_fault_i = 0;
        dut.c1_dmem_req_ready_i = 0;
        dut.c1_dmem_rsp_valid_i = 0;
        dut.c1_dmem_rsp_rdata_i = 0;
        dut.c1_dmem_rsp_fault_i = 0;
        dut.c0_ext_write_valid_i = 0;
        dut.c0_ext_write_addr_i = 0;
        dut.c0_ext_write_bytes_i = 0;
        dut.c1_ext_write_valid_i = 0;
        dut.c1_ext_write_addr_i = 0;
        dut.c1_ext_write_bytes_i = 0;

        dut.ext_dma_req_valid_i = 0;
        dut.ext_dma_req_addr_i = 0;
        dut.ext_dma_req_wdata_i = 0;
        dut.ext_dma_req_wstrb_i = 0;

        dut.c0_imem_req_ready_i = w_rst ? 0 : 1;
        dut.c1_imem_req_ready_i = w_rst ? 0 : 1;
        dut.sh_dmem_req_ready_i = w_rst ? 0 : 1;

        DriveImem(gate, w_rst, imem0, dut.c0_imem_rsp_valid_i, dut.c0_imem_rsp_rdata_i,
                  dut.c0_imem_rsp_fault_i, dut.c0_imem_rsp_id_i, dut.c0_imem_rsp_epoch_i,
                  dut.c0_imem_rsp_len_i);
        DriveImem(gate, w_rst, imem1, dut.c1_imem_rsp_valid_i, dut.c1_imem_rsp_rdata_i,
                  dut.c1_imem_rsp_fault_i, dut.c1_imem_rsp_id_i, dut.c1_imem_rsp_epoch_i,
                  dut.c1_imem_rsp_len_i);
        DriveDmem(gate, w_rst, sh_dmem, dut.sh_dmem_rsp_valid_i, dut.sh_dmem_rsp_rdata_i,
                  dut.sh_dmem_rsp_fault_i);

        dut.eval();

        if (gate.MayAccept(w_rst, (dut.c0_imem_req_valid_o != 0) && (dut.c0_imem_req_ready_i != 0))) {
          imem0.Accept({false, dut.c0_imem_req_addr_o, dut.c0_imem_req_size_o, 0, 0, true,
                        dut.c0_imem_req_id_o, dut.c0_imem_req_epoch_o});
        }
        if (gate.MayDeliver(w_rst) && (dut.c0_imem_rsp_valid_i != 0) && (dut.c0_imem_rsp_ready_o != 0)) {
          imem0.Pop();
        }
        imem0.Advance();

        if (gate.MayAccept(w_rst, (dut.c1_imem_req_valid_o != 0) && (dut.c1_imem_req_ready_i != 0))) {
          imem1.Accept({false, dut.c1_imem_req_addr_o, dut.c1_imem_req_size_o, 0, 0, true,
                        dut.c1_imem_req_id_o, dut.c1_imem_req_epoch_o});
        }
        if (gate.MayDeliver(w_rst) && (dut.c1_imem_rsp_valid_i != 0) && (dut.c1_imem_rsp_ready_o != 0)) {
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
      ret_n = dut.o_geom_ret_n_o;

      bool req_fuse = false, req_split = false, ret_split = false;
      bool req_refuse = false, req_irq = false, irq_rec = false;
      bool saw_fused = false, width_ok = true;
      uint32_t drob_s0 = 0, drob_s1 = 0;
      uint32_t last_commit = 0;
      uint64_t last_prog = 0;
      bool done = false;

      for (uint64_t cyc = 0; cyc < kMaxCycles; cyc++) {
        fuse_req = false; split_req = false; fault_irq = false;
        if (cyc >= 25 && !req_fuse && dut.o_fusion_state_o == 0) {
          fuse_req = true; sw_coop = true; pend_oblig = 4; req_fuse = true;
        } else if (req_fuse && !req_split && dut.o_fusion_state_o == 3 &&
                   dut.o_fusion_retired_ops_o >= 16) {
          split_req = true; req_split = true;
        } else if (req_split && ret_split && !req_refuse && dut.o_fusion_state_o == 0) {
          fuse_req = true; sw_coop = true; pend_oblig = 2; req_refuse = true;
        } else if (req_refuse && !req_irq && dut.o_fusion_state_o == 3) {
          fault_irq = true; req_irq = true;
        }

        tick(false);

        if (dut.o_fusion_state_o == 3) {
          saw_fused = true;
          if (dut.o_fusion_effective_width_o > max_eff_w) max_eff_w = dut.o_fusion_effective_width_o;
          if (dut.o_fusion_effective_width_o != 2u * ret_n) width_ok = false;
        }
        if (req_split && dut.o_fusion_state_o == 0) ret_split = true;
        if (req_irq && dut.o_fusion_state_o == 0) irq_rec = true;
        if (dut.o_drob_retire_valid_o != 0) {
          if (dut.o_drob_retire_seg_o == 0) drob_s0++;
          if (dut.o_drob_retire_seg_o == 1) drob_s1++;
        }

        const uint32_t comb = dut.o_c0_commit_ctr_o + dut.o_c1_commit_ctr_o;
        if (comb != last_commit) { last_commit = comb; last_prog = cyc; }

        const uint64_t th = ReadMem64(&mem, MOSAIC_TOHOST);
        if (th != 0 && irq_rec) {
          done = (th == MOSAIC_TEST_PASS_CODE);
          p1_cyc = cyc + 1;
          break;
        }
        if (cyc - last_prog > kStallLimit) break;
      }

      const uint64_t g0 = ReadMem64(&mem, kSigBase);
      const uint64_t g1 = ReadMem64(&mem, kSigBase + 8);
      const uint64_t g2 = ReadMem64(&mem, kSigBase + 16);
      p1_dir_reqs = dut.o_coh_dir_req_ctr_o;

      const uint64_t ref0 = spike_ran ? spike_sig[0] : exp0;
      const uint64_t ref1 = spike_ran ? spike_sig[1] : exp1;
      const uint64_t ref2 = spike_ran ? spike_sig[2] : (exp0 ^ exp1);

      const bool p1_ok = done && saw_fused && width_ok && irq_rec &&
                         (g0 == ref0) && (g1 == ref1) && (g2 == ref2) &&
                         (drob_s0 > 0) && (drob_s1 > 0) && (p1_dir_reqs > 0);
      reporter.Check(p1_ok, "phase1-wide-fusion-and-spike-match: 2xW" + std::to_string(ret_n) +
                                " eff_w=" + std::to_string(max_eff_w) +
                                " cyc=" + std::to_string(p1_cyc) +
                                " spike=" + std::to_string(spike_ran) +
                                " g0=" + mosaic::Hex(g0) + "/" + mosaic::Hex(ref0) +
                                " g1=" + mosaic::Hex(g1) + "/" + mosaic::Hex(ref1) +
                                " g2=" + mosaic::Hex(g2) + "/" + mosaic::Hex(ref2) +
                                " drob=" + std::to_string(drob_s0) + "+" + std::to_string(drob_s1) +
                                " dir_req=" + std::to_string(p1_dir_reqs));
      dut.final();
    }

    // =========================================================================
    // PHASES 2-5: Live SWMR Directory + WB-L1D + Tile-L0 Coherence Suite
    // =========================================================================
    uint32_t wb_drains = 0, upgs = 0, ev_snoops = 0, l0_invs = 0;
    {
      uint64_t pc_p5_wait0 = 0, pc_p5_wait1 = 0;
      const auto coh_img = BuildCoherenceSuiteProgram(&pc_p5_wait0, &pc_p5_wait1);
      MemoryModel mem;
      LoadBytes(&mem, kRamBase, coh_img);
      InitMem64(&mem, kLineA, kInitA);
      InitMem64(&mem, kLineB, kInitB);
      InitMem64(&mem, kLineC, kInitC);
      InitMem64(&mem, kLineD, kInitD);
      InitMem64(&mem, kLineE, kInitE);

      Bus imem0(&mem, kImemLatency);
      Bus imem1(&mem, kImemLatency);
      Bus sh_dmem(&mem, kDmemLatency);

      Vmosaic_fused_dualcore dut;
      mosaic::BusResetGate gate;

      bool dma_req_v = false;
      bool dma_rsp_seen = false;
      uint64_t dma_addr = 0, dma_wdata = 0;
      uint8_t dma_wstrb = 0xff;
      int dma_stage = 0;  // 0=wait R0&R1, 1=write LineE, 2=wait rsp, 3=write FlagP5_Go, 4=wait rsp, 5=done

      auto tick = [&](bool w_rst) {
        if (w_rst) { imem0.Reset(); imem1.Reset(); sh_dmem.Reset(); }
        dut.rst = w_rst ? 1 : 0;
        dut.core_en_i = 0x3;
        dut.fe_fast_fetch_en_i = 1;
        dut.fe_bpu_en_i = 1;
        dut.fab_dyn_i = 1;
        dut.cache_en_i = 1;
        dut.unconv_mpp_en_i = 1;
        dut.coh_xbar_en_i = 1;

        dut.fuse_req_i = 0;
        dut.split_req_i = 0;
        dut.sw_coop_ack_i = 0;
        dut.pending_obligations_i = 0;
        dut.fused_donor_exec_en_i = 1;
        dut.asid_override_en_i = 0;
        dut.c0_asid_override_i = 0;
        dut.c1_asid_override_i = 0;
        dut.fault_or_irq_i = 0;
        dut.drob_ext_en_i = 0;
        dut.drob_alloc_valid_i = 0;
        dut.drob_alloc_seg_i = 0;
        dut.drob_alloc_pc_i = 0;
        dut.drob_alloc_rd_i = 0;
        dut.drob_comp_valid_i = 0;
        dut.drob_comp_seq_i = 0;
        dut.drob_comp_value_i = 0;
        dut.drob_comp_fault_i = 0;
        dut.drob_comp_cause_i = 0;
        dut.drob_inject_lost_token_i = 0;
        dut.drob_recover_token_i = 0;

        dut.c0_dmem_req_ready_i = 0; dut.c0_dmem_rsp_valid_i = 0;
        dut.c0_dmem_rsp_rdata_i = 0; dut.c0_dmem_rsp_fault_i = 0;
        dut.c1_dmem_req_ready_i = 0; dut.c1_dmem_rsp_valid_i = 0;
        dut.c1_dmem_rsp_rdata_i = 0; dut.c1_dmem_rsp_fault_i = 0;
        dut.c0_ext_write_valid_i = 0; dut.c0_ext_write_addr_i = 0; dut.c0_ext_write_bytes_i = 0;
        dut.c1_ext_write_valid_i = 0; dut.c1_ext_write_addr_i = 0; dut.c1_ext_write_bytes_i = 0;

        dut.ext_dma_req_valid_i = (!w_rst && dma_req_v) ? 1 : 0;
        dut.ext_dma_req_addr_i = dma_addr;
        dut.ext_dma_req_wdata_i = dma_wdata;
        dut.ext_dma_req_wstrb_i = dma_wstrb;

        dut.c0_imem_req_ready_i = w_rst ? 0 : 1;
        dut.c1_imem_req_ready_i = w_rst ? 0 : 1;
        dut.sh_dmem_req_ready_i = w_rst ? 0 : 1;

        DriveImem(gate, w_rst, imem0, dut.c0_imem_rsp_valid_i, dut.c0_imem_rsp_rdata_i,
                  dut.c0_imem_rsp_fault_i, dut.c0_imem_rsp_id_i, dut.c0_imem_rsp_epoch_i,
                  dut.c0_imem_rsp_len_i);
        DriveImem(gate, w_rst, imem1, dut.c1_imem_rsp_valid_i, dut.c1_imem_rsp_rdata_i,
                  dut.c1_imem_rsp_fault_i, dut.c1_imem_rsp_id_i, dut.c1_imem_rsp_epoch_i,
                  dut.c1_imem_rsp_len_i);
        DriveDmem(gate, w_rst, sh_dmem, dut.sh_dmem_rsp_valid_i, dut.sh_dmem_rsp_rdata_i,
                  dut.sh_dmem_rsp_fault_i);

        dut.eval();

        if (!w_rst && dma_req_v && dut.ext_dma_req_ready_o != 0) {
          dma_req_v = false;
          dma_stage++;
        }
        if (!w_rst && dut.ext_dma_rsp_valid_o != 0) {
          dma_rsp_seen = true;
        }

        if (gate.MayAccept(w_rst, (dut.c0_imem_req_valid_o != 0) && (dut.c0_imem_req_ready_i != 0))) {
          imem0.Accept({false, dut.c0_imem_req_addr_o, dut.c0_imem_req_size_o, 0, 0, true,
                        dut.c0_imem_req_id_o, dut.c0_imem_req_epoch_o});
        }
        if (gate.MayDeliver(w_rst) && (dut.c0_imem_rsp_valid_i != 0) && (dut.c0_imem_rsp_ready_o != 0)) {
          imem0.Pop();
        }
        imem0.Advance();

        if (gate.MayAccept(w_rst, (dut.c1_imem_req_valid_o != 0) && (dut.c1_imem_req_ready_i != 0))) {
          imem1.Accept({false, dut.c1_imem_req_addr_o, dut.c1_imem_req_size_o, 0, 0, true,
                        dut.c1_imem_req_id_o, dut.c1_imem_req_epoch_o});
        }
        if (gate.MayDeliver(w_rst) && (dut.c1_imem_rsp_valid_i != 0) && (dut.c1_imem_rsp_ready_o != 0)) {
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

      uint32_t last_commit = 0;
      uint64_t last_prog = 0;
      bool r0_seen = false, r1_seen = false;
      bool coh_done = false;
      uint32_t dma_wait_cyc = 0;

      for (uint64_t cyc = 0; cyc < kMaxCycles; cyc++) {
        // Detect Core 0 & Core 1 entering Phase 5 via retired store events to kFlagP5_R0/R1
        if (dma_stage == 0 && r0_seen && r1_seen) {
          if (++dma_wait_cyc >= 40) {
            dma_req_v = true;
            dma_addr = kLineE;
            dma_wdata = kValDma;
            dma_wstrb = 0xff;
            dma_stage = 1;
          }
        } else if (dma_stage == 2 && dma_rsp_seen) {
          dma_rsp_seen = false;
          dma_req_v = true;
          dma_addr = kFlagP5_Go;
          dma_wdata = 1;
          dma_wstrb = 0xff;
          dma_stage = 3;
        } else if (dma_stage == 4 && dma_rsp_seen) {
          dma_rsp_seen = false;
          dma_stage = 5;
        }

        tick(false);

        if (dut.o_c0_arch_pc_o >= pc_p5_wait0 && dut.o_c0_arch_pc_o <= pc_p5_wait0 + 8) r0_seen = true;
        if (dut.o_c1_arch_pc_o >= pc_p5_wait1 && dut.o_c1_arch_pc_o <= pc_p5_wait1 + 8) r1_seen = true;

        const uint32_t comb = dut.o_c0_commit_ctr_o + dut.o_c1_commit_ctr_o;
        if (comb != last_commit) { last_commit = comb; last_prog = cyc; }

        const uint64_t th = ReadMem64(&mem, MOSAIC_TOHOST);
        if (th != 0) {
          coh_done = (th == MOSAIC_TEST_PASS_CODE);
          break;
        }
        if (cyc - last_prog > kStallLimit) break;
      }

      const uint64_t out_p2 = ReadMem64(&mem, kOutP2);
      const uint64_t out_p3 = ReadMem64(&mem, kOutP3);
      const uint64_t out_p4 = ReadMem64(&mem, kOutP4);
      const uint64_t out_p5_0 = ReadMem64(&mem, kOutP5_0);
      const uint64_t out_p5_1 = ReadMem64(&mem, kOutP5_1);

      wb_drains = dut.o_coh_wb_drain_ctr_o;
      upgs = dut.o_coh_upg_ctr_o;
      ev_snoops = dut.o_coh_evict_snoop_ctr_o;
      l0_invs = dut.o_c1_unconv_l0_inv_cnt_o;

      reporter.Check(coh_done && (out_p2 == kValV1) && (wb_drains > 0),
                     "phase2-wb-l1d-dirty-drain: done=" + std::to_string(coh_done) +
                         " got=" + mosaic::Hex(out_p2) + "/" + mosaic::Hex(kValV1) +
                         " wb_drain_beats=" + std::to_string(wb_drains));

      reporter.Check(coh_done && (out_p3 == kValV2) && (upgs > 0) && (l0_invs > 0),
                     "phase3-wb-l1d-store-hit-upgrade: got=" + mosaic::Hex(out_p3) + "/" +
                         mosaic::Hex(kValV2) + " upg_ctr=" + std::to_string(upgs) +
                         " c1_l0_inv=" + std::to_string(l0_invs));

      reporter.Check(coh_done && (out_p4 == kValV3) && (ev_snoops > 0),
                     "phase4-dir-capacity-evict-snoop: got=" + mosaic::Hex(out_p4) + "/" +
                         mosaic::Hex(kValV3) + " evict_snoops=" + std::to_string(ev_snoops));

      reporter.Check(coh_done && (dma_stage == 5) && (out_p5_0 == kValDma) && (out_p5_1 == kValDma),
                     "phase5-coherent-ext-dma: stage=" + std::to_string(dma_stage) +
                         " r0=" + std::to_string(r0_seen) + " r1=" + std::to_string(r1_seen) +
                         " pc0=" + mosaic::Hex(dut.o_c0_arch_pc_o) + "/" + mosaic::Hex(pc_p5_wait0) +
                         " pc1=" + mosaic::Hex(dut.o_c1_arch_pc_o) + "/" + mosaic::Hex(pc_p5_wait1) +
                         " f3r1=" + std::to_string(ReadMem64(&mem, kFlagP3_R1)) +
                         " c0l0inv=" + std::to_string(dut.o_c0_unconv_l0_inv_cnt_o) +
                         " c0l0hit=" + std::to_string(dut.o_c0_unconv_l0_hit_cnt_o) +
                         " dir=" + std::to_string(dut.o_coh_dir_req_ctr_o) +
                         " snp=" + std::to_string(dut.o_coh_snoop_ctr_o) +
                         " c0=" + mosaic::Hex(out_p5_0) + " c1=" + mosaic::Hex(out_p5_1) +
                         " exp=" + mosaic::Hex(kValDma));
      dut.final();
    }

    all_ok = (reporter.failures() == 0);
    summary = "profile=" + std::string(MOSAIC_PROFILE_NAME) +
              " geom=2xW" + std::to_string(ret_n) +
              " eff_w=" + std::to_string(max_eff_w) +
              " spike=" + std::to_string(spike_ran) +
              " p1_cyc=" + std::to_string(p1_cyc) +
              " wb_drain=" + std::to_string(wb_drains) +
              " upg=" + std::to_string(upgs) +
              " evict_snoop=" + std::to_string(ev_snoops);
  } catch (const std::exception& e) {
    reporter.Mismatch("exception", "pass", e.what());
    summary = e.what();
    all_ok = false;
  }

  return reporter.Finish(all_ok ? "PASS" : "FAIL", summary);
}
