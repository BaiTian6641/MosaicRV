// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w4_pod_elf.cpp -- End-to-End Real RVA23 ELF, 6-Transition Tri-Mode,
//                      D=2 MR-S-DCLS Safety & 5-Way Core-Fusion / Tile-L0
//                      Ablation Suite for MosaicRV Parameterized W4/W8 Pod
//                      (`w4_pod_top.sv` [BASE_WIDTH=2] & `w8_pod_top.sv` [BASE_WIDTH=4])
//
// Exercises ALL hardware deliverables on real compiled RVA23 ELFs:
//   (1) All 6 Directed Runtime Tri-Mode Transitions (`SPLIT <-> FUSED <-> LOCKSTEP`):
//       - T1: SPLIT -> FUSED     (dirty WB-L1D preservation + FUSED DMA cross-pod snoop)
//       - T2: FUSED -> SPLIT     (dirty FUSED WB-L1D + donor-ring exit drain)
//       - T3: SPLIT -> LOCKSTEP  (dirty SPLIT WB-L1D drain + TIME_SKEW=2 sync)
//       - T4: LOCKSTEP -> SPLIT  (clean unlocked DCLS exit + dirty WB-L1D drain)
//       - T5: FUSED -> LOCKSTEP  (direct auto-sequenced FUSED -> drain -> DCLS)
//       - T6: LOCKSTEP -> FUSED  (direct auto-sequenced unlocked DCLS -> FUSED)
//       Verifies 0 lost committed stores across all 6 transitions!
//   (2) MR-S-DCLS Lockstep Mode (`TIME_SKEW=2`):
//       - Healthy real compiled RVA23 Dhrystone ELF end-to-end vs Spike golden
//       - Sticky `lockstep_hard_lock_i` exit/fuse/split protocol rejection
//       - 5/5 live Slice-1 single-cycle fault-injection scenarios verifying
//         100% fault detection, `dcls_escaped_stores_o == 0`, untouched poison
//         RAM on store faults, and warm-reset fault persistence.
//   (3) Astra's 5-Way Core Fusion Ablation + Per-Backend Issue/Exec/WB Table
//       + Tile-L0 Ablation across 3 Real Compiled RVA23 ELFs (`CoreMark RVA23`,
//       `Dhrystone RVA23`, and `ILP4/MatVec RVA23` verified bit-exact vs Spike):
//       - Config 1: Unthrottled 1xW_base (`SPLIT, split_w2_pace_en=0, core_en=01`)
//       - Config 2: Unthrottled SPLIT 2xW_base (`SPLIT, split_w2_pace_en=0, core_en=11`)
//       - Config 3: FUSED 1x(2*W_base) Donor OFF (`fused_donor_exec_en_i=0` causal control)
//       - Config 4: FUSED 1x(2*W_base) Donor ON  (`fused_donor_exec_en_i=1`, asserts
//                   `c1_donor_exec_cnt_o > 0` when donor port active & causal speedup!)
//       - Config 5: Monolithic Native 2*W_base (`--monolithic-only` on `-GTRUE_DONOR_POD_EN=0`)
//       - Tile-L0 Ablation: `pod_l0_en_i=1` vs `pod_l0_en_i=0` (+ `--iso-l1d-only` hook).
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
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

#ifndef MOSAIC_POD_TB_W8
#include "Vw4_pod_top.h"
#endif

namespace {

#ifdef MOSAIC_POD_TB_W8
using PodDut = Vw8_pod_top;
constexpr uint32_t kBaseWidth      = 4u;
constexpr uint32_t kFusedWidth     = 8u;
constexpr uint32_t kExpectedProdId = 0x57385044u; // ASCII "W8PD"
constexpr const char* kPodName     = "W8_POD";
constexpr const char* kPodBanner   = "W8 Pod (BASE_WIDTH=4: 2xW4 <-> 1xW8 <-> D=2 DCLS)";
#else
using PodDut = Vw4_pod_top;
constexpr uint32_t kBaseWidth      = 2u;
constexpr uint32_t kFusedWidth     = 4u;
constexpr uint32_t kExpectedProdId = 0x57345044u; // ASCII "W4PD"
constexpr const char* kPodName     = "W4_POD";
constexpr const char* kPodBanner   = "W4 Pod (BASE_WIDTH=2: 2xW2 <-> 1xW4 <-> D=2 DCLS)";
#endif

constexpr uint64_t kRamBase      = 0x80000000ull;
constexpr uint64_t kRamSize      = 0x00200000ull; // 2 MiB
constexpr uint64_t kSigAddr      = 0x80000400ull;
constexpr uint64_t kToHostAddr   = 0x80001000ull;
constexpr uint64_t kTelemCycles  = 0x800010D8ull;
constexpr uint64_t kTelemInstret = 0x800010E0ull;

// Frozen Spike-golden benchmark signatures (tests/benchmarks/golden_spike.json)
constexpr std::array<uint64_t, 4> kCoreMarkGoldenSig = {
    0x434f524500000000ull,
    0xe9f5e7141fd78e3aull,
    0x0000e71400000001ull,
    0x434f52454d41524bull,
};
constexpr uint64_t kCoreMarkGoldenInstret = 307435ull;

constexpr std::array<uint64_t, 4> kDhrystoneGoldenSig = {
    0x4448525900170000ull,
    0x6b705f33111484ffull,
    0x000000c800000017ull,
    0x4448525953544f4eull,
};

constexpr uint8_t kFsIndependent  = 0x00u;
constexpr uint8_t kFsFusedRun     = 0x1Eu; // 7'b0011_110
constexpr uint8_t kFsLockstepSync = 0x33u; // 7'b0110_011
constexpr uint8_t kFsLockstepRun  = 0x38u; // 7'b0111_000
constexpr uint8_t kFsSafeFault    = 0x7Fu; // 7'b1111_111

struct FlatRam {
  uint64_t base = kRamBase;
  std::vector<uint8_t> mem;
  bool tohost_written = false;
  uint64_t tohost_val = 0;

  explicit FlatRam(uint64_t b = kRamBase, uint64_t sz = kRamSize)
      : base(b), mem(sz, 0) {}

  void Clear() {
    std::fill(mem.begin(), mem.end(), 0);
    tohost_written = false;
    tohost_val = 0;
  }

  bool InRange(uint64_t addr, uint64_t len) const {
    return (addr >= base) && ((addr - base) + len <= mem.size());
  }

  uint64_t Read64Aligned(uint64_t addr, bool* fault) const {
    const uint64_t aligned = addr & ~7ull;
    if (!InRange(aligned, 8)) {
      if (fault) *fault = true;
      return 0;
    }
    if (fault) *fault = false;
    const size_t off = static_cast<size_t>(aligned - base);
    uint64_t v = 0;
    for (int i = 0; i < 8; i++) {
      v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
    }
    return v;
  }

  uint64_t ReadSized(uint64_t addr, unsigned size_log2, bool* fault) const {
    const unsigned nbytes = 1u << std::min(size_log2, 3u);
    if (!InRange(addr, nbytes)) {
      if (fault) *fault = true;
      return 0;
    }
    if (fault) *fault = false;
    const size_t off = static_cast<size_t>(addr - base);
    uint64_t v = 0;
    for (unsigned i = 0; i < nbytes; i++) {
      v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
    }
    return v;
  }

  bool Write64Strobe(uint64_t addr, uint64_t data, uint8_t strb) {
    const uint64_t aligned = addr & ~7ull;
    if (!InRange(aligned, 8)) return false;
    const size_t off = static_cast<size_t>(aligned - base);
    for (int i = 0; i < 8; i++) {
      if ((strb >> i) & 1u) {
        mem[off + i] = static_cast<uint8_t>((data >> (8 * i)) & 0xFFu);
      }
    }
    if (aligned == kToHostAddr && (strb & 0x01u) && (data != 0)) {
      tohost_written = true;
      tohost_val = data;
    }
    return true;
  }

  void Put64(uint64_t addr, uint64_t v) {
    const size_t off = static_cast<size_t>(addr - base);
    for (int i = 0; i < 8; i++) {
      mem[off + i] = static_cast<uint8_t>((v >> (8 * i)) & 0xFFu);
    }
  }

  uint64_t Get64(uint64_t addr) const {
    bool f = false;
    return Read64Aligned(addr, &f);
  }

  void LoadBytes(uint64_t addr, const std::vector<uint8_t>& data) {
    if (!InRange(addr, data.size())) {
      throw std::runtime_error("FlatRam::LoadBytes out of range");
    }
    std::memcpy(mem.data() + (addr - base), data.data(), data.size());
  }

  bool LoadElf64(const std::string& path) {
    std::ifstream ifs(path, std::ios::binary | std::ios::ate);
    if (!ifs.is_open()) {
      std::fprintf(stderr, "FAIL [ELF]: cannot open %s\n", path.c_str());
      return false;
    }
    const std::streamsize fsize = ifs.tellg();
    if (fsize < 64) {
      std::fprintf(stderr, "FAIL [ELF]: file too small: %s\n", path.c_str());
      return false;
    }
    std::vector<uint8_t> buf(static_cast<size_t>(fsize));
    ifs.seekg(0, std::ios::beg);
    if (!ifs.read(reinterpret_cast<char*>(buf.data()), fsize)) return false;
    if (buf[0] != 0x7Fu || buf[1] != 'E' || buf[2] != 'L' || buf[3] != 'F' ||
        buf[4] != 2u || buf[5] != 1u) {
      std::fprintf(stderr, "FAIL [ELF]: invalid ELF64 header: %s\n", path.c_str());
      return false;
    }
    auto rd16 = [&](size_t o) -> uint16_t {
      return static_cast<uint16_t>(buf[o]) | (static_cast<uint16_t>(buf[o + 1]) << 8);
    };
    auto rd32 = [&](size_t o) -> uint32_t {
      return static_cast<uint32_t>(rd16(o)) | (static_cast<uint32_t>(rd16(o + 2)) << 16);
    };
    auto rd64 = [&](size_t o) -> uint64_t {
      return static_cast<uint64_t>(rd32(o)) | (static_cast<uint64_t>(rd32(o + 4)) << 32);
    };

    const uint64_t e_phoff = rd64(32);
    const uint16_t e_phentsize = rd16(54);
    const uint16_t e_phnum = rd16(56);

    Clear();
    for (uint16_t i = 0; i < e_phnum; i++) {
      const size_t ph = static_cast<size_t>(e_phoff + uint64_t(i) * e_phentsize);
      if (ph + 56 > buf.size()) return false;
      const uint32_t p_type = rd32(ph + 0);
      if (p_type != 1u) continue; // PT_LOAD
      const uint64_t p_offset = rd64(ph + 8);
      const uint64_t p_vaddr  = rd64(ph + 16);
      const uint64_t p_paddr  = rd64(ph + 24);
      const uint64_t p_filesz = rd64(ph + 32);
      const uint64_t p_memsz  = rd64(ph + 40);
      const uint64_t load_addr =
          (p_paddr >= base && p_paddr < base + mem.size()) ? p_paddr : p_vaddr;
      if (!InRange(load_addr, p_memsz)) {
        std::fprintf(stderr, "FAIL [ELF]: segment [0x%llx + 0x%llx] out of RAM\n",
                     static_cast<unsigned long long>(load_addr),
                     static_cast<unsigned long long>(p_memsz));
        return false;
      }
      if (p_filesz > 0) {
        if (p_offset + p_filesz > buf.size()) return false;
        std::memcpy(mem.data() + (load_addr - base), buf.data() + p_offset,
                    static_cast<size_t>(p_filesz));
      }
      if (p_memsz > p_filesz) {
        std::memset(mem.data() + (load_addr - base) + p_filesz, 0,
                    static_cast<size_t>(p_memsz - p_filesz));
      }
    }
    return true;
  }
};

struct BusRsp {
  uint64_t rdata = 0;
  bool fault = false;
  uint32_t id = 0;
  uint32_t epoch = 0;
  uint32_t len = 4;
};

struct BusQueue {
  struct Pending {
    BusRsp rsp;
    int left = 0;
  };
  FlatRam* ram = nullptr;
  int latency = 1;
  uint64_t rd_txns = 0;
  uint64_t wr_txns = 0;
  std::deque<Pending> inflight;
  std::deque<BusRsp> ready;

  void Reset() {
    inflight.clear();
    ready.clear();
    rd_txns = 0;
    wr_txns = 0;
  }

  bool HasRsp() const { return !ready.empty(); }
  const BusRsp& Front() const { return ready.front(); }
  void Pop() { ready.pop_front(); }

  void AcceptInst(uint64_t addr, unsigned size, uint32_t id, uint32_t epoch) {
    BusRsp r;
    r.id = id;
    r.epoch = epoch;
    r.rdata = ram->ReadSized(addr, size, &r.fault);
    r.len = ((r.rdata & 3u) == 3u) ? 4u : 2u;
    inflight.push_back({r, latency});
    ++rd_txns;
  }

  void AcceptData(bool we, uint64_t addr, uint64_t wdata, uint8_t wstrb) {
    BusRsp r;
    if (!we) {
      r.rdata = ram->Read64Aligned(addr, &r.fault);
      ++rd_txns;
    } else {
      r.fault = !ram->Write64Strobe(addr, wdata, wstrb);
      ++wr_txns;
    }
    inflight.push_back({r, latency});
  }

  void Advance() {
    for (size_t i = 0; i < inflight.size();) {
      if (--inflight[i].left <= 0) {
        ready.push_back(inflight[i].rsp);
        inflight.erase(inflight.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }
};

// Minimal RV64I assembler for bare-metal DCLS fault-injection & 6-way live transition tests
class Rv64Asm {
 public:
  explicit Rv64Asm(uint64_t base = kRamBase) : base_(base) {}
  uint64_t Pc() const { return base_ + bytes_.size(); }
  int Label() { return next_lbl_++; }
  void Bind(int l) { labels_[l] = static_cast<int64_t>(bytes_.size()); }

  void Addi(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 0, rd, 0x13)); }
  void Slli(int rd, int rs1, int sh)  { Emit32(EncI(sh & 0x3f, rs1, 1, rd, 0x13)); }
  void Add(int rd, int rs1, int rs2)  { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x00)); }
  void Xor(int rd, int rs1, int rs2)  { Emit32(EncR(0x33, 4, rd, rs1, rs2, 0x00)); }
  void Or(int rd, int rs1, int rs2)   { Emit32(EncR(0x33, 6, rd, rs1, rs2, 0x00)); }
  void Lui(int rd, uint32_t imm20)    { Emit32(EncU(imm20, rd, 0x37)); }
  void Auipc(int rd, uint32_t imm20)  { Emit32(EncU(imm20, rd, 0x17)); }
  void Ld(int rd, int rs1, int imm)   { Emit32(EncI(imm, rs1, 3, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm)  { Emit32(EncS(imm, rs2, rs1, 3, 0x23)); }
  void Csrr(int rd, uint32_t csr)     { Emit32(EncI(static_cast<int>(csr), 0, 2, rd, 0x73)); }
  void Fence()                        { Emit32(0x0ff0000fu); }
  void FenceI()                       { Emit32(0x0000100fu); }
  void JalSelf()                      { Emit32(EncJ(0, 0)); }

  void Beq(int rs1, int rs2, int lbl) { bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 0}); Emit32(0); }
  void Bne(int rs1, int rs2, int lbl) { bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 1}); Emit32(0); }
  void Blt(int rs1, int rs2, int lbl) { bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 4}); Emit32(0); }
  void Jal(int rd, int lbl)           { jfix_.push_back({bytes_.size(), lbl, rd}); Emit32(0); }

  void LaAbs(int rd, uint64_t target) {
    const int64_t d = static_cast<int64_t>(target) - static_cast<int64_t>(Pc());
    const uint32_t lo_u = static_cast<uint32_t>(d) & 0xfffu;
    const uint32_t hi = static_cast<uint32_t>((d + 0x800) >> 12) & 0xfffffu;
    const int lo = static_cast<int>(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Auipc(rd, hi);
    Addi(rd, rd, lo);
  }

  void Li32(int rd, uint32_t val) {
    const uint32_t lo_u = val & 0xfffu;
    const uint32_t hi = ((val + 0x800u) >> 12) & 0xfffffu;
    const int lo = static_cast<int>(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Lui(rd, hi);
    Addi(rd, rd, lo);
  }

  void Li64(int rd, uint64_t val, int tmp) {
    Li32(rd, static_cast<uint32_t>(val >> 32));
    Slli(rd, rd, 32);
    Li32(tmp, static_cast<uint32_t>(val & 0xFFFFFFFFull));
    Slli(tmp, tmp, 32);
    Emit32(EncI(32, tmp, 5, tmp, 0x13)); // srli tmp, tmp, 32
    Or(rd, rd, tmp);
  }

  std::vector<uint8_t> Build() const {
    std::vector<uint8_t> out = bytes_;
    auto patch = [&](size_t off, uint32_t w) {
      for (int k = 0; k < 4; k++) out[off + k] = static_cast<uint8_t>((w >> (8 * k)) & 0xFFu);
    };
    for (const auto& f : bfix_) {
      const int disp = static_cast<int>(labels_.at(f.lbl) - static_cast<int64_t>(f.off));
      patch(f.off, EncB(disp, f.rs2, f.rs1, f.f3));
    }
    for (const auto& f : jfix_) {
      const int disp = static_cast<int>(labels_.at(f.lbl) - static_cast<int64_t>(f.off));
      patch(f.off, EncJ(disp, f.rd));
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
    for (int k = 0; k < 4; k++) bytes_.push_back(static_cast<uint8_t>((w >> (8 * k)) & 0xFFu));
  }

  uint64_t base_;
  std::vector<uint8_t> bytes_;
  std::map<int, int64_t> labels_;
  std::vector<BFix> bfix_;
  std::vector<JFix> jfix_;
  int next_lbl_ = 0;
};

// Independent oracle for identical eight SQ stores with cache enabled/disabled.
struct DirtyOriginProbe {
  static constexpr uint64_t base = 0x80020000ull;
  static constexpr uint64_t data = 0x500ull;
  struct Beat {
    bool dirty, write, amo;
    uint8_t size, strobe;
    uint64_t addr, value;
    bool operator==(const Beat& o) const {
      return dirty == o.dirty && write == o.write && amo == o.amo &&
             size == o.size && strobe == o.strobe && addr == o.addr && value == o.value;
    }
  };
  bool expected_dirty = false, dma_phase = false, failed = false;
  int owner_port = 0, stalled_target = 0, dma_writes = 0;
  std::array<int, 8> writes{};
  std::array<bool, 3> stalled{};
  std::array<Beat, 3> held{};

  void Observe(int port, bool valid, bool ready, Beat beat) {
    if (stalled[port] && (!valid || !(held[port] == beat))) {
      if (!failed) std::fprintf(stderr, "origin hold port=%d old(valid=1 addr=%llx we=%d dirty=%d data=%llx) "
          "new(valid=%d addr=%llx we=%d dirty=%d data=%llx)\n", port,
          (unsigned long long)held[port].addr, held[port].write, held[port].dirty,
          (unsigned long long)held[port].value, valid, (unsigned long long)beat.addr, beat.write,
          beat.dirty, (unsigned long long)beat.value);
      failed = true;
    }
    stalled[port] = valid && !ready;
    if (stalled[port]) held[port] = beat;
    if (beat.dirty && (!valid || !beat.write || beat.amo || beat.size != 3 || beat.strobe != 0xff)) {
      if (!failed) std::fprintf(stderr, "origin format port=%d valid=%d we=%d amo=%d size=%u strb=%x\n",
                               port, valid, beat.write, beat.amo, beat.size, beat.strobe);
      failed = true;
    }
    if (!valid || !beat.write || beat.addr < base || beat.addr >= base + 64) return;
    if (!ready) { ++stalled_target; return; }
    const int word = static_cast<int>((beat.addr - base) / 8);
    if (port != owner_port || beat.addr != base + 8u * word || beat.strobe != 0xff ||
        beat.size != 3 || beat.value != data + word || beat.dirty != expected_dirty) {
      if (!failed) std::fprintf(stderr, "origin target port=%d want=%d addr=%llx data=%llx want=%llx "
                               "size=%u strb=%x dirty=%d want=%d\n", port, owner_port,
                               (unsigned long long)beat.addr, (unsigned long long)beat.value,
                               (unsigned long long)(data + word), beat.size, beat.strobe,
                               beat.dirty, expected_dirty);
      failed = true;
    }
    if (dma_phase) {
      ++dma_writes;
      if (word != 3) failed = true;
    } else {
      ++writes[word];
    }
  }
};

struct PodSim {
  PodDut dut;
  FlatRam ram0;
  FlatRam ram1;
  BusQueue im0, dm0, im1, dm1, sh_dm;
  bool use_shared_ram = false;
  DirtyOriginProbe* origin_probe = nullptr;
  uint64_t cycle = 0;

  // Controllable runtime inputs
  uint8_t core_en = 3;
  bool cache_en = true;
  bool peer_l1_snoop_en = false;
  bool split_w2_pace_en = false; // TRUE_DONOR_POD_EN=1 unthrottled by default!
  uint8_t split_w2_pace_mode = 0;
  bool fused_donor_exec_en = true;
  bool pod_l0_en = true;
  bool fuse_req = false;
  bool split_req = false;
  bool sw_coop_ack = false;
  uint8_t pending_oblig = 0;
  bool lockstep_req = false;
  bool lockstep_exit_req = false;
  bool lockstep_hard_lock = false;
  bool dcls_inj_fsm_seu = false;
  bool s1_inj_ret_val_flip = false;
  bool s1_inj_ret_pc_flip = false;
  bool s1_inj_st_data_flip = false;
  bool s1_inj_st_addr_flip = false;

  // Optional external coherent DMA write
  bool ext_dma_valid = false;
  uint64_t ext_dma_addr = 0;
  uint64_t ext_dma_wdata = 0;
  uint8_t ext_dma_wstrb = 0;
  bool ext_dma_accepted_pulse = false;
  bool ext_dma_rsp_pulse = false;
  bool ext_dma_rsp_fault = false;

  PodSim() {
    im0.ram = &ram0; dm0.ram = &ram0;
    im1.ram = &ram1; dm1.ram = &ram1;
    sh_dm.ram = &ram0;
  }

  void ConfigureMemory(bool shared, bool cache, bool peer_snoop,
                       bool pace_en = false, uint8_t pace_mode = 0,
                       int dmem_latency = 1) {
    use_shared_ram = shared;
    cache_en = cache;
    peer_l1_snoop_en = peer_snoop;
    split_w2_pace_en = pace_en;
    split_w2_pace_mode = pace_mode;
    dm0.latency = dmem_latency;
    dm1.latency = dmem_latency;
    sh_dm.latency = dmem_latency;
    im0.ram = &ram0;
    dm0.ram = &ram0;
    im1.ram = shared ? &ram0 : &ram1;
    dm1.ram = shared ? &ram0 : &ram1;
    sh_dm.ram = &ram0;
  }

  void ClearControlInputs() {
    core_en = 3;
    fused_donor_exec_en = true;
    pod_l0_en = true;
    fuse_req = false;
    split_req = false;
    sw_coop_ack = false;
    pending_oblig = 0;
    lockstep_req = false;
    lockstep_exit_req = false;
    lockstep_hard_lock = false;
    dcls_inj_fsm_seu = false;
    s1_inj_ret_val_flip = false;
    s1_inj_ret_pc_flip = false;
    s1_inj_st_data_flip = false;
    s1_inj_st_addr_flip = false;
    ext_dma_valid = false;
    ext_dma_addr = 0;
    ext_dma_wdata = 0;
    ext_dma_wstrb = 0;
  }

  void Reset(bool cold_safety_rst = true, int cycles_n = 8) {
    im0.Reset(); dm0.Reset(); im1.Reset(); dm1.Reset(); sh_dm.Reset();
    cycle = 0;
    dut.clk_i = 0;
    dut.rst_ni = 0;
    dut.safety_rst_ni = cold_safety_rst ? 0 : 1;
    dut.dft_rst_bypass_i = 0;
    dut.dft_rst_ni = 1;
    dut.eval();
    for (int i = 0; i < cycles_n; i++) {
      StepRaw(true, cold_safety_rst);
    }
    for (int i = 0; i < 4; i++) {
      StepRaw(false, false);
    }
  }

  void Step() { StepRaw(false, false); }

  bool IssueExtDmaWrite(uint64_t addr, uint64_t data, uint8_t strb = 0xFF, int max_cyc = 5000) {
    ext_dma_valid = true;
    ext_dma_addr = addr;
    ext_dma_wdata = data;
    ext_dma_wstrb = strb;
    bool accepted = false;
    for (int i = 0; i < max_cyc; i++) {
      Step();
      if (!accepted && ext_dma_accepted_pulse) {
        accepted = true;
        ext_dma_valid = false;
      }
      if (ext_dma_rsp_pulse) {
        ext_dma_valid = false;
        return !ext_dma_rsp_fault;
      }
    }
    ext_dma_valid = false;
    return false;
  }

 private:
  void StepRaw(bool in_rst, bool in_safety_rst) {
    dut.rst_ni = in_rst ? 0 : 1;
    dut.safety_rst_ni = in_safety_rst ? 0 : 1;
    dut.dft_rst_bypass_i = 0;
    dut.dft_rst_ni = 1;

    dut.core_en_i = core_en;
    dut.cache_en_i = cache_en ? 1 : 0;
    dut.fab_dyn_i = 1;
    dut.fe_bpu_en_i = 1;
    dut.fe_fast_fetch_en_i = 1;
    dut.coh_xbar_en_i = use_shared_ram ? 1 : 0;
    dut.peer_l1_snoop_en_i = peer_l1_snoop_en ? 1 : 0;
    dut.split_w2_pace_en_i = split_w2_pace_en ? 1 : 0;
    dut.split_w2_pace_mode_i = split_w2_pace_mode;
    dut.fused_donor_exec_en_i = fused_donor_exec_en ? 1 : 0;
    dut.pod_l0_en_i = pod_l0_en ? 1 : 0;

    dut.fuse_req_i = fuse_req ? 1 : 0;
    dut.split_req_i = split_req ? 1 : 0;
    dut.sw_coop_ack_i = sw_coop_ack ? 1 : 0;
    dut.pending_obligations_i = pending_oblig;
    dut.asid_override_en_i = 1;
    dut.c0_asid_override_i = 0;
    dut.c1_asid_override_i = 0;
    dut.fault_or_irq_i = 0;
    dut.lockstep_req_i = lockstep_req ? 1 : 0;
    dut.lockstep_exit_req_i = lockstep_exit_req ? 1 : 0;
    dut.lockstep_hard_lock_i = lockstep_hard_lock ? 1 : 0;
    dut.dcls_sync_state_done_i = 1;
    dut.dcls_ecc_dbe_i = 0;

    dut.dcls_selftest_en_i = 0;
    dut.dcls_inj_err_i = 0;
    dut.dcls_inj_field_sel_i = 0;
    dut.dcls_inj_fsm_seu_i = dcls_inj_fsm_seu ? 1 : 0;
    dut.s1_inj_ret_val_flip_i = s1_inj_ret_val_flip ? 1 : 0;
    dut.s1_inj_ret_pc_flip_i = s1_inj_ret_pc_flip ? 1 : 0;
    dut.s1_inj_st_data_flip_i = s1_inj_st_data_flip ? 1 : 0;
    dut.s1_inj_st_addr_flip_i = s1_inj_st_addr_flip ? 1 : 0;

    dut.pod_irq_vec_i = 0;
    dut.pod_mtime_i = cycle;

    dut.c0_ext_write_valid_i = 0;
    dut.c0_ext_write_addr_i = 0;
    dut.c0_ext_write_bytes_i = 0;
    dut.c0_snoop_inv_all_i = 0;
    dut.c1_ext_write_valid_i = 0;
    dut.c1_ext_write_addr_i = 0;
    dut.c1_ext_write_bytes_i = 0;
    dut.c1_snoop_inv_all_i = 0;

    dut.ext_dma_req_valid_i = ext_dma_valid ? 1 : 0;
    dut.ext_dma_req_addr_i = ext_dma_addr;
    dut.ext_dma_req_wdata_i = ext_dma_wdata;
    dut.ext_dma_req_wstrb_i = ext_dma_wstrb;

    const bool active = !in_rst && (dut.rst_sync_o == 0);
    dut.c0_imem_req_ready_i = active ? 1 : 0;
    dut.c1_imem_req_ready_i = active ? 1 : 0;
    dut.c0_dmem_req_ready_i = active && !use_shared_ram && (!origin_probe || cycle % 8 == 1);
    dut.c1_dmem_req_ready_i = active && !use_shared_ram && (!origin_probe || cycle % 8 == 4);
    dut.sh_dmem_req_ready_i = active && use_shared_ram && (!origin_probe || cycle % 8 == 6);

    auto drive_im = [&](const BusQueue& q, CData& v, QData& rd, CData& f,
                        CData& id, CData& ep, CData& len) {
      if (active && q.HasRsp()) {
        const auto& r = q.Front();
        v = 1; rd = r.rdata; f = r.fault ? 1 : 0;
        id = static_cast<CData>(r.id); ep = static_cast<CData>(r.epoch);
        len = static_cast<CData>(r.len);
      } else {
        v = 0; rd = 0; f = 0; id = 0; ep = 0; len = 4;
      }
    };
    auto drive_dm = [&](const BusQueue& q, bool en, CData& v, QData& rd, CData& f) {
      if (active && en && q.HasRsp()) {
        const auto& r = q.Front();
        v = 1; rd = r.rdata; f = r.fault ? 1 : 0;
      } else {
        v = 0; rd = 0; f = 0;
      }
    };

    drive_im(im0, dut.c0_imem_rsp_valid_i, dut.c0_imem_rsp_rdata_i,
             dut.c0_imem_rsp_fault_i, dut.c0_imem_rsp_id_i,
             dut.c0_imem_rsp_epoch_i, dut.c0_imem_rsp_len_i);
    drive_im(im1, dut.c1_imem_rsp_valid_i, dut.c1_imem_rsp_rdata_i,
             dut.c1_imem_rsp_fault_i, dut.c1_imem_rsp_id_i,
             dut.c1_imem_rsp_epoch_i, dut.c1_imem_rsp_len_i);
    drive_dm(dm0, !use_shared_ram, dut.c0_dmem_rsp_valid_i,
             dut.c0_dmem_rsp_rdata_i, dut.c0_dmem_rsp_fault_i);
    drive_dm(dm1, !use_shared_ram, dut.c1_dmem_rsp_valid_i,
             dut.c1_dmem_rsp_rdata_i, dut.c1_dmem_rsp_fault_i);
    drive_dm(sh_dm, use_shared_ram, dut.sh_dmem_rsp_valid_i,
             dut.sh_dmem_rsp_rdata_i, dut.sh_dmem_rsp_fault_i);

    dut.eval();

    ext_dma_accepted_pulse = active && ext_dma_valid && (dut.ext_dma_req_ready_o != 0);
    ext_dma_rsp_pulse      = active && (dut.ext_dma_rsp_valid_o != 0);
    ext_dma_rsp_fault      = (dut.ext_dma_rsp_fault_o != 0);

    if (active) {
      if (origin_probe) {
        origin_probe->Observe(0, dut.c0_dmem_req_valid_o, dut.c0_dmem_req_ready_i,
            {bool(dut.c0_dmem_req_dirty_wb_o), bool(dut.c0_dmem_req_we_o), bool(dut.c0_dmem_req_amo_o),
             dut.c0_dmem_req_size_o, dut.c0_dmem_req_wstrb_o, dut.c0_dmem_req_addr_o, dut.c0_dmem_req_wdata_o});
        origin_probe->Observe(1, dut.c1_dmem_req_valid_o, dut.c1_dmem_req_ready_i,
            {bool(dut.c1_dmem_req_dirty_wb_o), bool(dut.c1_dmem_req_we_o), bool(dut.c1_dmem_req_amo_o),
             dut.c1_dmem_req_size_o, dut.c1_dmem_req_wstrb_o, dut.c1_dmem_req_addr_o, dut.c1_dmem_req_wdata_o});
        origin_probe->Observe(2, dut.sh_dmem_req_valid_o, dut.sh_dmem_req_ready_i,
            {bool(dut.sh_dmem_req_dirty_wb_o), bool(dut.sh_dmem_req_we_o), bool(dut.sh_dmem_req_amo_o),
             dut.sh_dmem_req_size_o, dut.sh_dmem_req_wstrb_o, dut.sh_dmem_req_addr_o, dut.sh_dmem_req_wdata_o});
      }
      if (dut.c0_imem_req_valid_o && dut.c0_imem_req_ready_i) {
        im0.AcceptInst(dut.c0_imem_req_addr_o, dut.c0_imem_req_size_o,
                       dut.c0_imem_req_id_o, dut.c0_imem_req_epoch_o);
      }
      if (dut.c0_imem_rsp_valid_i && dut.c0_imem_rsp_ready_o) im0.Pop();
      im0.Advance();

      if (dut.c1_imem_req_valid_o && dut.c1_imem_req_ready_i) {
        im1.AcceptInst(dut.c1_imem_req_addr_o, dut.c1_imem_req_size_o,
                       dut.c1_imem_req_id_o, dut.c1_imem_req_epoch_o);
      }
      if (dut.c1_imem_rsp_valid_i && dut.c1_imem_rsp_ready_o) im1.Pop();
      im1.Advance();

      if (!use_shared_ram) {
        if (dut.c0_dmem_req_valid_o && dut.c0_dmem_req_ready_i) {
          dm0.AcceptData(dut.c0_dmem_req_we_o != 0, dut.c0_dmem_req_addr_o,
                         dut.c0_dmem_req_wdata_o, static_cast<uint8_t>(dut.c0_dmem_req_wstrb_o));
        }
        if (dut.c0_dmem_rsp_valid_i && dut.c0_dmem_rsp_ready_o) dm0.Pop();
        dm0.Advance();

        if (dut.c1_dmem_req_valid_o && dut.c1_dmem_req_ready_i) {
          dm1.AcceptData(dut.c1_dmem_req_we_o != 0, dut.c1_dmem_req_addr_o,
                         dut.c1_dmem_req_wdata_o, static_cast<uint8_t>(dut.c1_dmem_req_wstrb_o));
        }
        if (dut.c1_dmem_rsp_valid_i && dut.c1_dmem_rsp_ready_o) dm1.Pop();
        dm1.Advance();
      } else {
        if (dut.sh_dmem_req_valid_o && dut.sh_dmem_req_ready_i) {
          sh_dm.AcceptData(dut.sh_dmem_req_we_o != 0, dut.sh_dmem_req_addr_o,
                           dut.sh_dmem_req_wdata_o, static_cast<uint8_t>(dut.sh_dmem_req_wstrb_o));
        }
        if (dut.sh_dmem_rsp_valid_i && dut.sh_dmem_rsp_ready_o) sh_dm.Pop();
        sh_dm.Advance();
      }
    }

    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
    if (!in_rst) ++cycle;
  }
};

bool CheckSig(const FlatRam& ram, const std::array<uint64_t, 4>& gold, const char* tag) {
  bool ok = true;
  for (size_t i = 0; i < 4; i++) {
    const uint64_t got = ram.Get64(kSigAddr + i * 8);
    if (got != gold[i]) {
      std::fprintf(stderr, "  FAIL [%s] sig[%zu]: got=0x%016llx exp=0x%016llx\n",
                   tag, i, static_cast<unsigned long long>(got),
                   static_cast<unsigned long long>(gold[i]));
      ok = false;
    }
  }
  return ok;
}

// ============================================================================
// Real Compiled RVA23 ILP4 / Int64 MatVec Benchmark Builder + Spike Golden Check
// ============================================================================
struct BenchElfSpec {
  std::string name;
  std::string elf_path;
  std::array<uint64_t, 4> golden_sig{};
  uint64_t expected_instret = 0; // 0 = read from telemetry
  std::string unit_name;
};

bool BuildAndVerifyIlp4MatvecRva23(const std::string& work_dir, BenchElfSpec* out_spec) {
  const std::string mkdir_cmd = "mkdir -p \"" + work_dir + "\"";
  if (std::system(mkdir_cmd.c_str()) != 0) return false;

  const std::string c_path   = work_dir + "/ilp4_matvec_rva23.c";
  const std::string elf_path = work_dir + "/ilp4_matvec_rva23.elf";
  const std::string sig_path = work_dir + "/ilp4_matvec_rva23.spike.sig";

  {
    std::ofstream ofs(c_path);
    if (!ofs.is_open()) return false;
    ofs << R"C(// SPDX-License-Identifier: Apache-2.0
#include "bench_mmap.h"
#include <stdint.h>

volatile unsigned long mosaic_bench_status = 0;

// 32x32 int64 dense matrix + 5-way 4-KiB-strided conflict lookup table
// (5 x 4 KiB = 20 KiB hitting the SAME 4-way L1D sets pa[11:6] on both
// pa[6]==0 [word 0] and pa[6]==1 [word 8 = +64B], exercising unified 2-bank
// pa[6]^pa[12] Pod Tile-L0 conflict rescue + dual LSU + MUL + 4-way ALU ILP!)
static int64_t g_mat[32][32];
static int64_t g_vec[32];
static int64_t g_out[32];
static int64_t g_conflict_lut[5][512] __attribute__((aligned(4096)));

__attribute__((noinline)) static void init_data(void) {
  for (int i = 0; i < 32; ++i) {
    g_vec[i] = (int64_t)((i * 13 + 7) & 63) - 31;
    g_out[i] = 0;
    for (int j = 0; j < 32; ++j) {
      g_mat[i][j] = (int64_t)(((i * 17 + j * 29 + 5) & 127) - 63);
    }
  }
  for (int w = 0; w < 5; ++w) {
    for (int k = 0; k < 512; ++k) {
      g_conflict_lut[w][k] = (int64_t)(((w * 37 + k * 19 + 11) & 255) - 127);
    }
  }
}

__attribute__((noinline)) static uint64_t kernel_ilp4_matvec_and_mix(int rounds) {
  uint64_t m0 = 0x9e3779b97f4a7c15ULL;
  uint64_t m1 = 0xd1b54a32d192ed03ULL;
  uint64_t m2 = 0x94d049bb133111ebULL;
  uint64_t m3 = 0xbf58476d1ce4e5b9ULL;

  for (int r = 0; r < rounds; ++r) {
    for (int i = 0; i < 32; ++i) {
      int64_t a0 = 0, a1 = 0, a2 = 0, a3 = 0;
      const int64_t* row = g_mat[i];
      for (int j = 0; j < 32; j += 4) {
        a0 += row[j + 0] * g_vec[j + 0];
        a1 += row[j + 1] * g_vec[j + 1];
        a2 += row[j + 2] * g_vec[j + 2];
        a3 += row[j + 3] * g_vec[j + 3];
      }
      // 5-way 4-KiB-strided lookup across even (pa[6]==0) & odd (pa[6]==1) 64B lines
      const int sb = (i & 3) * 16;
      int64_t c_ev = g_conflict_lut[0][sb] + g_conflict_lut[1][sb] +
                     g_conflict_lut[2][sb] + g_conflict_lut[3][sb] +
                     g_conflict_lut[4][sb];
      int64_t c_od = g_conflict_lut[0][sb + 8] + g_conflict_lut[1][sb + 8] +
                     g_conflict_lut[2][sb + 8] + g_conflict_lut[3][sb + 8] +
                     g_conflict_lut[4][sb + 8];
      int64_t s = (a0 + a1) + (a2 + a3) + (c_ev ^ c_od);
      g_out[i] = s;
      // 4 independent SplitMix/ALU/MUL/Shift chains per row
      m0 = (m0 ^ (uint64_t)(a0 + c_ev)) * 0xbf58476d1ce4e5b9ULL + 0x11ULL;
      m1 = (m1 ^ (uint64_t)(a1 + c_od)) * 0x94d049bb133111ebULL + 0x23ULL;
      m2 = ((m2 + (uint64_t)a2) ^ (m2 >> 17)) * 0xd6e8feb86659fd93ULL;
      m3 = ((m3 + (uint64_t)a3) ^ (m3 << 13)) * 0xa0761d6478bd642fULL;
      m0 ^= (m0 >> 27);
      m1 ^= (m1 >> 31);
      m2 ^= (m2 >> 29);
      m3 ^= (m3 >> 23);
    }
    g_vec[r & 31] ^= (g_out[(r * 7) & 31] & 0x3f);
  }

  uint64_t h = 0xcbf29ce484222325ULL;
  for (int i = 0; i < 32; ++i) {
    h = bench_fnv1a_update(h, (uint64_t)g_out[i]);
  }
  h = bench_fnv1a_update(h, m0 ^ m1);
  h = bench_fnv1a_update(h, m2 ^ m3);
  return h;
}

int main(void) {
  init_data();
  __asm__ volatile("fence" : : : "memory");
  const uint64_t c0 = bench_read_mcycle();
  const uint64_t i0 = bench_read_minstret();
  const uint64_t h  = kernel_ilp4_matvec_and_mix(6);
  const uint64_t c1 = bench_read_mcycle();
  const uint64_t i1 = bench_read_minstret();
  __asm__ volatile("fence" : : : "memory");

  volatile uint64_t* telem_cyc  = (volatile uint64_t*)BENCH_TELEM_CYCLES;
  volatile uint64_t* telem_inst = (volatile uint64_t*)BENCH_TELEM_INSTRET;
  volatile uint64_t* telem_iter = (volatile uint64_t*)BENCH_TELEM_ITERS;
  *telem_cyc  = (c1 - c0);
  *telem_inst = (i1 - i0);
  *telem_iter = 6ULL;

  volatile uint64_t* sig = (volatile uint64_t*)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x494c503400060000ULL;
  sig[1] = h;
  sig[2] = 0x0000000600000030ULL;
  sig[3] = 0x494c50344d564543ULL; // "ILP4MVEC"
  return 0;
}
)C";
  }

  const std::string gcc_cmd =
      "/opt/homebrew/bin/riscv64-elf-gcc -O2 "
      "-march=rv64imac_zicsr_zifencei_zba_zbb_zbs_zicond_zcb -mabi=lp64 "
      "-mcmodel=medany -mno-relax -ffreestanding -fno-builtin -nostdlib "
      "-Wl,--gc-sections -Wl,--build-id=none "
      "-Itests/benchmarks/port -Ttests/benchmarks/port/bench.ld "
      "tests/benchmarks/port/start.S \"" + c_path + "\" -o \"" + elf_path + "\"";
  if (std::system(gcc_cmd.c_str()) != 0) {
    std::fprintf(stderr, "FAIL [ILP4-BUILD]: riscv64-elf-gcc failed\n");
    return false;
  }

  const std::string spike_cmd =
      "/Users/flare/mosaic-ref/install/bin/spike "
      "--isa=rv64gc_zicntr_zba_zbb_zbs_zicond_zcb "
      "--pc=0x80000000 -m0x80000000:0x200000 "
      "\"+signature=" + sig_path + "\" +signature-granularity=8 \"" + elf_path + "\"";
  if (std::system(spike_cmd.c_str()) != 0) {
    std::fprintf(stderr, "FAIL [ILP4-SPIKE]: Spike reference execution failed\n");
    return false;
  }

  std::ifstream sifs(sig_path);
  if (!sifs.is_open()) return false;
  std::array<uint64_t, 4> gold{};
  for (size_t i = 0; i < 4; ++i) {
    std::string line;
    if (!std::getline(sifs, line)) return false;
    gold[i] = std::strtoull(line.c_str(), nullptr, 16);
  }
  if (gold[0] != 0x494c503400060000ull || gold[3] != 0x494c50344d564543ull) {
    std::fprintf(stderr, "FAIL [ILP4-SPIKE]: unexpected Spike signature stamp\n");
    return false;
  }

  out_spec->name = "ilp4_matvec_rva23";
  out_spec->elf_path = elf_path;
  out_spec->golden_sig = gold;
  out_spec->expected_instret = 0;
  out_spec->unit_name = "Iter/MHz";
  std::printf("  [ELF+SPIKE] Compiled & Spike-verified '%s' sig1=0x%016llx\n",
              elf_path.c_str(), static_cast<unsigned long long>(gold[1]));
  return true;
}

// ============================================================================
// Suite 1: ALL 6 Directed Runtime Tri-Mode Transitions (`SPLIT <-> FUSED <-> LOCKSTEP`)
//          with Dirty WB-L1D Cache-Line Verification (`0` Lost Stores!)
// ============================================================================
struct TransitionRecord {
  std::string name;
  uint32_t hw_trans_cyc = 0;
  uint32_t dirty_lines_verified = 0;
  bool passed = false;
};

bool WaitMode(PodSim& sim, uint8_t exp_mode, uint8_t exp_fsm, int max_cyc = 50000) {
  for (int i = 0; i < max_cyc; ++i) {
    if (exp_mode == 2 && sim.dut.dcls_fsm_state_code_o == kFsLockstepSync) {
      sim.core_en = 3;
    }
    sim.Step();
    if (sim.dut.dcls_active_mode_o == exp_mode &&
        sim.dut.dcls_fsm_state_code_o == exp_fsm) {
      return true;
    }
  }
  return false;
}

bool RunAllSixTriModeTransitionsSuite(PodSim& sim, std::vector<TransitionRecord>* out_records) {
  std::printf("\n=== [SUITE 1: ALL 6 DIRECTED RUNTIME TRI-MODE TRANSITIONS (%s)] ===\n",
              kPodBanner);

  // Part A: Directed Shared-Memory Coherent Pipeline:
  //   Phase 1 (SPLIT) -> [T1: SPLIT->FUSED] -> Phase 2 (FUSED + ext DMA snoop)
  //                   -> [T2: FUSED->SPLIT] -> Phase 3 (SPLIT cross-hart verify)
  constexpr uint64_t kH0LinesBase = 0x80010000ull;
  constexpr uint64_t kH1LinesBase = 0x80010200ull;
  constexpr uint64_t kFusedBase   = 0x80010400ull;
  constexpr uint64_t kFlagH0P1    = 0x80011000ull;
  constexpr uint64_t kFlagGoFused = 0x80011040ull;
  constexpr uint64_t kFlagH1P1    = 0x80011080ull;
  constexpr uint64_t kFlagGoP3    = 0x800110C0ull;
  constexpr uint64_t kP2SumAddr   = 0x80011100ull;
  constexpr uint64_t kFlagH0P2    = 0x80011140ull;
  constexpr uint64_t kP3SumAddr   = 0x80011180ull;
  constexpr uint64_t kFlagH1P3    = 0x800111C0ull;
  constexpr uint64_t kFinalOkAddr = 0x80011200ull;

  constexpr uint64_t kDmaToken    = 0x0000000055AA1234ull;
  constexpr uint64_t kFinalMagic  = 0x600DF05100000003ull;

  {
    Rv64Asm a(kRamBase);
    const int lbl_h1 = a.Label();
    const int lbl_h0_p1_loop = a.Label();
    const int lbl_h0_wait_fused = a.Label();
    const int lbl_h0_sum0 = a.Label();
    const int lbl_h0_sum1 = a.Label();
    const int lbl_h0_p2_wr = a.Label();
    const int lbl_h0_wait_p3 = a.Label();
    const int lbl_h0_wait_h1 = a.Label();
    const int lbl_h1_p1_loop = a.Label();
    const int lbl_h1_wait_p3 = a.Label();
    const int lbl_h1_sum2 = a.Label();

    a.Csrr(5, 0xF14);
    a.Bne(5, 0, lbl_h1);

    // Hart 0 Phase 1 (SPLIT): 8 dirty WB-L1D cache lines
    a.LaAbs(6, kH0LinesBase);
    a.Li64(7, 0x00000000A0000000ull, 8);
    a.Addi(10, 0, 0);
    a.Addi(11, 0, 8);
    a.Bind(lbl_h0_p1_loop);
    a.Add(12, 7, 10);
    a.Sd(12, 6, 0);
    a.Addi(6, 6, 64);
    a.Addi(10, 10, 1);
    a.Blt(10, 11, lbl_h0_p1_loop);
    a.LaAbs(6, kFlagH0P1);
    a.Addi(12, 0, 1);
    a.Sd(12, 6, 0);

    a.LaAbs(6, kFlagGoFused);
    a.Li64(13, kDmaToken, 8);
    a.Bind(lbl_h0_wait_fused);
    a.Ld(12, 6, 0);
    a.Bne(12, 13, lbl_h0_wait_fused);

    // Hart 0 Phase 2 (FUSED): sum H0+H1 lines + write 8 dirty FUSED lines
    a.Add(14, 12, 0);
    a.LaAbs(6, kH0LinesBase);
    a.Addi(10, 0, 0);
    a.Bind(lbl_h0_sum0);
    a.Ld(12, 6, 0);
    a.Add(14, 14, 12);
    a.Addi(6, 6, 64);
    a.Addi(10, 10, 1);
    a.Blt(10, 11, lbl_h0_sum0);

    a.LaAbs(6, kH1LinesBase);
    a.Addi(10, 0, 0);
    a.Bind(lbl_h0_sum1);
    a.Ld(12, 6, 0);
    a.Add(14, 14, 12);
    a.Addi(6, 6, 64);
    a.Addi(10, 10, 1);
    a.Blt(10, 11, lbl_h0_sum1);

    a.LaAbs(6, kP2SumAddr);
    a.Sd(14, 6, 0);

    a.LaAbs(6, kFusedBase);
    a.Li64(7, 0x00000000C0000000ull, 8);
    a.Addi(10, 0, 0);
    a.Bind(lbl_h0_p2_wr);
    a.Add(12, 7, 10);
    a.Sd(12, 6, 0);
    a.Addi(6, 6, 64);
    a.Addi(10, 10, 1);
    a.Blt(10, 11, lbl_h0_p2_wr);

    a.LaAbs(6, kFlagH0P2);
    a.Addi(12, 0, 1);
    a.Sd(12, 6, 0);

    a.LaAbs(6, kFlagGoP3);
    a.Bind(lbl_h0_wait_p3);
    a.Ld(12, 6, 0);
    a.Beq(12, 0, lbl_h0_wait_p3);

    a.LaAbs(6, kFlagH1P3);
    a.Bind(lbl_h0_wait_h1);
    a.Ld(12, 6, 0);
    a.Beq(12, 0, lbl_h0_wait_h1);

    a.LaAbs(6, kFinalOkAddr);
    a.Li64(12, kFinalMagic, 8);
    a.Sd(12, 6, 0);
    a.Fence();
    a.FenceI();
    a.LaAbs(6, kToHostAddr);
    a.Addi(12, 0, 1);
    a.Sd(12, 6, 0);
    a.Fence();
    a.FenceI();
    a.JalSelf();

    // Hart 1 Phase 1 (SPLIT): 8 dirty WB-L1D cache lines
    a.Bind(lbl_h1);
    a.LaAbs(6, kH1LinesBase);
    a.Li64(7, 0x00000000B0000000ull, 8);
    a.Addi(10, 0, 0);
    a.Addi(11, 0, 8);
    a.Bind(lbl_h1_p1_loop);
    a.Add(12, 7, 10);
    a.Sd(12, 6, 0);
    a.Addi(6, 6, 64);
    a.Addi(10, 10, 1);
    a.Blt(10, 11, lbl_h1_p1_loop);
    a.LaAbs(6, kFlagH1P1);
    a.Addi(12, 0, 1);
    a.Sd(12, 6, 0);

    a.LaAbs(6, kFlagGoP3);
    a.Bind(lbl_h1_wait_p3);
    a.Ld(12, 6, 0);
    a.Beq(12, 0, lbl_h1_wait_p3);

    a.Addi(14, 0, 0);
    a.LaAbs(6, kFusedBase);
    a.Addi(10, 0, 0);
    a.Bind(lbl_h1_sum2);
    a.Ld(12, 6, 0);
    a.Add(14, 14, 12);
    a.Addi(6, 6, 64);
    a.Addi(10, 10, 1);
    a.Blt(10, 11, lbl_h1_sum2);

    a.LaAbs(6, kP3SumAddr);
    a.Sd(14, 6, 0);
    a.Fence();
    a.FenceI();
    a.LaAbs(6, kFlagH1P3);
    a.Addi(12, 0, 1);
    a.Sd(12, 6, 0);
    a.Fence();
    a.FenceI();
    a.JalSelf();

    const auto prog = a.Build();
    sim.ClearControlInputs();
    sim.ConfigureMemory(/*shared=*/true, /*cache=*/true, /*peer_snoop=*/true, /*pace_en=*/false);
    sim.ram0.Clear();
    sim.ram1.Clear();
    sim.ram0.LoadBytes(kRamBase, prog);
    sim.Reset(true);

    if (sim.dut.product_id_o != kExpectedProdId) {
      std::fprintf(stderr, "FAIL [PROD-ID]: got=0x%08x exp=0x%08x\n",
                   sim.dut.product_id_o, kExpectedProdId);
      return false;
    }

    for (int i = 0; i < 6000; i++) {
      sim.Step();
      if (sim.dut.c0_commit_ctr_o >= 120 && sim.dut.c1_commit_ctr_o >= 120) break;
    }
    if (sim.dut.c0_commit_ctr_o < 120 || sim.dut.c1_commit_ctr_o < 120) {
      std::fprintf(stderr, "FAIL [T1-PRE]: SPLIT harts stalled c0=%u c1=%u\n",
                   sim.dut.c0_commit_ctr_o, sim.dut.c1_commit_ctr_o);
      return false;
    }

    // --- T1: SPLIT -> FUSED ---
    const uint32_t wb_b1 = sim.dut.wb_drain_cnt_o;
    const uint32_t fi_b1 = sim.dut.l0_flash_inv_cnt_o;
    sim.fuse_req = true;
    sim.sw_coop_ack = true;
    const bool ok_t1 = WaitMode(sim, 1, kFsFusedRun);
    sim.fuse_req = false;
    sim.sw_coop_ack = false;
    if (!ok_t1 || sim.dut.fusion_effective_width_o != kFusedWidth ||
        sim.dut.wb_drain_cnt_o <= wb_b1 || sim.dut.l0_flash_inv_cnt_o <= fi_b1) {
      std::fprintf(stderr, "FAIL [T1 SPLIT->FUSED]: ok=%d effw=%u\n",
                   ok_t1 ? 1 : 0, sim.dut.fusion_effective_width_o);
      return false;
    }
    for (uint64_t i = 0; i < 8; i++) {
      if (sim.ram0.Get64(kH0LinesBase + i * 64) != (0xA0000000ull + i) ||
          sim.ram0.Get64(kH1LinesBase + i * 64) != (0xB0000000ull + i)) {
        std::fprintf(stderr, "FAIL [T1 SPLIT->FUSED]: lost dirty WB-L1D store on line %llu\n",
                     static_cast<unsigned long long>(i));
        return false;
      }
    }
    const uint32_t t1_cyc = sim.dut.last_transition_cyc_o;
    out_records->push_back({"SPLIT->FUSED", t1_cyc, 16, true});
    std::printf("  PASS [1/6 SPLIT -> FUSED]   : 16/16 dirty WB-L1D lines preserved, eff_w=%u, trans_cyc=%u\n",
                sim.dut.fusion_effective_width_o, t1_cyc);

    // Warm load + External DMA cross-pod snoop in FUSED mode
    for (int i = 0; i < 400; i++) sim.Step();
    const uint32_t snp_b = sim.dut.l0_snoop_inv_cnt_o;
    if (!sim.IssueExtDmaWrite(kFlagGoFused, kDmaToken, 0xFF) ||
        sim.dut.l0_snoop_inv_cnt_o <= snp_b) {
      std::fprintf(stderr, "FAIL [T1-DMA]: FUSED external DMA cross-pod snoop failed!\n");
      return false;
    }
    const uint32_t c0_b2 = sim.dut.c0_commit_ctr_o;
    for (int i = 0; i < 12000; i++) {
      sim.Step();
      if (sim.dut.c0_commit_ctr_o >= c0_b2 + 160) break;
    }

    // --- T2: FUSED -> SPLIT ---
    const uint32_t wb_b2 = sim.dut.wb_drain_cnt_o;
    sim.split_req = true;
    const bool ok_t2 = WaitMode(sim, 0, kFsIndependent);
    sim.split_req = false;
    if (!ok_t2 || sim.dut.fusion_effective_width_o != kBaseWidth ||
        sim.dut.wb_drain_cnt_o <= wb_b2) {
      std::fprintf(stderr, "FAIL [T2 FUSED->SPLIT]: ok=%d effw=%u\n",
                   ok_t2 ? 1 : 0, sim.dut.fusion_effective_width_o);
      return false;
    }
    const uint64_t exp_p2_sum =
        kDmaToken + (8ull * 0xA0000000ull + 28ull) + (8ull * 0xB0000000ull + 28ull);
    if (sim.ram0.Get64(kP2SumAddr) != exp_p2_sum) {
      std::fprintf(stderr, "FAIL [T2 FUSED->SPLIT]: P2 checksum mismatch\n");
      return false;
    }
    for (uint64_t i = 0; i < 8; i++) {
      if (sim.ram0.Get64(kFusedBase + i * 64) != (0xC0000000ull + i)) {
        std::fprintf(stderr, "FAIL [T2 FUSED->SPLIT]: lost FUSED store line %llu\n",
                     static_cast<unsigned long long>(i));
        return false;
      }
    }
    const uint32_t t2_cyc = sim.dut.last_transition_cyc_o;
    out_records->push_back({"FUSED->SPLIT", t2_cyc, 9, true});
    std::printf("  PASS [2/6 FUSED -> SPLIT]   : 9/9 dirty FUSED WB-L1D lines preserved, eff_w=%u, trans_cyc=%u\n",
                sim.dut.fusion_effective_width_o, t2_cyc);

    if (!sim.IssueExtDmaWrite(kFlagGoP3, 1ull, 0xFF)) return false;
    for (int i = 0; i < 30000; i++) {
      sim.Step();
      if (sim.ram0.tohost_written) break;
    }
    // H1 must see the data stored by fused H0, not just reach the flag.
    const uint64_t p3_sum = sim.ram0.Get64(kP3SumAddr);
    if (p3_sum != 8ull * 0xC0000000ull + 28ull) {
      std::fprintf(stderr, "FAIL [T2-RESUME]: H1 readback sum=0x%llx\n",
                   static_cast<unsigned long long>(p3_sum));
      return false;
    }
    std::printf("  PASS [T2-RESUME]: H1 readback sum=0x%llx\n",
                static_cast<unsigned long long>(p3_sum));
    if (!sim.ram0.tohost_written || sim.ram0.tohost_val != 1 ||
        sim.ram0.Get64(kFinalOkAddr) != kFinalMagic) {
      std::fprintf(stderr, "FAIL [T2-RESUME]: SPLIT resume failed\n");
      return false;
    }
  }

  // Part B: Remaining 4 Directed Transitions (`SPLIT->LOCKSTEP`, `LOCKSTEP->SPLIT`,
  //         `FUSED->LOCKSTEP`, `LOCKSTEP->FUSED`) on a lockstep-safe (mhartid-gated)
  //         dirty WB-L1D writer program!
  constexpr uint64_t kLsFlagAddr = 0x80020000ull; // 1 in lockstep so both slices execute identically
  constexpr uint64_t kEpochAddr  = 0x80020040ull; // epoch tag (0xD0000000, 0xE0000000, 0xF0000000, ...)
  constexpr uint64_t kBufH0Base  = 0x80021000ull; // 8 x 64B lines
  constexpr uint64_t kBufH1Base  = 0x80021400ull; // 8 x 64B lines

  {
    Rv64Asm a(kRamBase);
    const int lbl_no_hid = a.Label();
    const int lbl_outer  = a.Label();
    const int lbl_inner  = a.Label();

    a.LaAbs(5, kLsFlagAddr);
    a.Ld(6, 5, 0);
    a.Addi(7, 0, 0);
    a.Bne(6, 0, lbl_no_hid);
    a.Csrr(7, 0xF14);
    a.Slli(7, 7, 10); // hart1 -> +0x400 (`kBufH1Base`)
    a.Bind(lbl_no_hid);
    a.LaAbs(8, kBufH0Base);
    a.Add(8, 8, 7);   // x8 = slice buffer base

    a.Bind(lbl_outer);
    a.LaAbs(9, kEpochAddr);
    a.Ld(10, 9, 0);   // x10 = epoch magic
    a.Add(11, 8, 0);  // x11 = write ptr
    a.Addi(12, 0, 0); // i = 0
    a.Addi(13, 0, 8);
    a.Bind(lbl_inner);
    a.Add(14, 10, 12);
    a.Sd(14, 11, 0);  // dirty WB-L1D store!
    a.Addi(11, 11, 64);
    a.Addi(12, 12, 1);
    a.Blt(12, 13, lbl_inner);
    a.Jal(0, lbl_outer);

    const auto prog = a.Build();
    sim.ClearControlInputs();
    sim.ConfigureMemory(/*shared=*/true, /*cache=*/true, /*peer_snoop=*/true, /*pace_en=*/false);
    sim.ram0.Clear();
    sim.ram1.Clear();
    sim.ram0.LoadBytes(kRamBase, prog);
    sim.ram0.Put64(kLsFlagAddr, 0ull);
    sim.ram0.Put64(kEpochAddr, 0xD1000000ull);
    sim.Reset(true);

    // Run SPLIT so both H0 and H1 dirty 8 cache lines each
    for (int i = 0; i < 4000; ++i) {
      sim.Step();
      if (sim.dut.c0_commit_ctr_o >= 120 && sim.dut.c1_commit_ctr_o >= 120) break;
    }

    // --- T3: SPLIT -> LOCKSTEP ---
    const uint32_t wb_b3 = sim.dut.wb_drain_cnt_o;
    sim.lockstep_req = true;
    const bool ok_t3 = WaitMode(sim, 2, kFsLockstepRun);
    sim.lockstep_req = false;
    if (!ok_t3 || sim.dut.wb_drain_cnt_o <= wb_b3 || sim.dut.l0_lockstep_mode_o != 1) {
      std::fprintf(stderr, "FAIL [T3 SPLIT->LOCKSTEP]: ok=%d mode=%u code=0x%02x\n",
                   ok_t3 ? 1 : 0, sim.dut.dcls_active_mode_o, sim.dut.dcls_fsm_state_code_o);
      return false;
    }
    for (uint64_t i = 0; i < 8; ++i) {
      if (sim.ram0.Get64(kBufH0Base + i * 64) != (0xD1000000ull + i) ||
          sim.ram0.Get64(kBufH1Base + i * 64) != (0xD1000000ull + i)) {
        std::fprintf(stderr, "FAIL [T3 SPLIT->LOCKSTEP]: lost dirty SPLIT store line %llu\n",
                     static_cast<unsigned long long>(i));
        return false;
      }
    }
    const uint32_t t3_cyc = sim.dut.last_transition_cyc_o;
    out_records->push_back({"SPLIT->LOCKSTEP", t3_cyc, 16, true});
    std::printf("  PASS [3/6 SPLIT -> LOCKSTEP]: 16/16 dirty SPLIT WB-L1D lines preserved, trans_cyc=%u\n",
                t3_cyc);

    // At cycle 0 of FS_LOCKSTEP_RUN (both slices warm-reset, caches flash-invalidated),
    // stage kLsFlagAddr=1 and kEpochAddr=0xD2000000 in RAM so both slices execute identically!
    sim.ram0.Put64(kLsFlagAddr, 1ull);
    sim.ram0.Put64(kEpochAddr, 0xD2000000ull);

    // Execute in LOCKSTEP to dirty 8 lines with 0xD2000000 + i (0 faults, 0 escaped stores!)
    for (int i = 0; i < 4000; ++i) {
      sim.Step();
      if (sim.dut.c0_commit_ctr_o >= 120 && sim.dut.c1_commit_ctr_o >= 120) break;
    }
    if (sim.dut.dcls_fault_cnt_o != 0 || sim.dut.dcls_escaped_stores_o != 0) {
      std::fprintf(stderr, "FAIL [T3-RUN]: spurious lockstep fault=%u esc=%u\n",
                   sim.dut.dcls_fault_cnt_o, sim.dut.dcls_escaped_stores_o);
      return false;
    }

    // --- T4: LOCKSTEP -> SPLIT (`split_req=1` direct unlocked exit!) ---
    const uint32_t wb_b4 = sim.dut.wb_drain_cnt_o;
    sim.split_req = true;
    const bool ok_t4 = WaitMode(sim, 0, kFsIndependent);
    sim.split_req = false;
    if (!ok_t4 || sim.dut.wb_drain_cnt_o <= wb_b4 || sim.dut.dcls_active_mode_o != 0) {
      std::fprintf(stderr, "FAIL [T4 LOCKSTEP->SPLIT]: ok=%d mode=%u\n",
                   ok_t4 ? 1 : 0, sim.dut.dcls_active_mode_o);
      return false;
    }
    for (uint64_t i = 0; i < 8; ++i) {
      if (sim.ram0.Get64(kBufH0Base + i * 64) != (0xD2000000ull + i)) {
        std::fprintf(stderr, "FAIL [T4 LOCKSTEP->SPLIT]: lost dirty LOCKSTEP store line %llu\n",
                     static_cast<unsigned long long>(i));
        return false;
      }
    }
    const uint32_t t4_cyc = sim.dut.last_transition_cyc_o;
    out_records->push_back({"LOCKSTEP->SPLIT", t4_cyc, 8, true});
    std::printf("  PASS [4/6 LOCKSTEP -> SPLIT]: 8/8 dirty LOCKSTEP WB-L1D lines preserved, trans_cyc=%u\n",
                t4_cyc);

    // Enter FUSED, write 8 dirty FUSED lines (0xD3000000 + i), then test T5: FUSED -> LOCKSTEP directly!
    if (!sim.IssueExtDmaWrite(kEpochAddr, 0xD3000000ull, 0xFF)) return false;
    sim.fuse_req = true;
    sim.sw_coop_ack = true;
    if (!WaitMode(sim, 1, kFsFusedRun)) return false;
    sim.fuse_req = false;
    sim.sw_coop_ack = false;

    const uint32_t c0_bf5 = sim.dut.c0_commit_ctr_o;
    for (int i = 0; i < 4000; ++i) {
      sim.Step();
      if (sim.dut.c0_commit_ctr_o >= c0_bf5 + 120) break;
    }

    // --- T5: FUSED -> LOCKSTEP (`lockstep_req=1` directly from FS_FUSED_RUN!) ---
    const uint32_t wb_b5 = sim.dut.wb_drain_cnt_o;
    sim.lockstep_req = true;
    const bool ok_t5 = WaitMode(sim, 2, kFsLockstepRun);
    sim.lockstep_req = false;
    if (!ok_t5 || sim.dut.wb_drain_cnt_o <= wb_b5 || sim.dut.dcls_active_mode_o != 2) {
      std::fprintf(stderr,
                   "FAIL [T5 FUSED->LOCKSTEP]: ok=%d mode=%u code=0x%02x c0_busy=%u c1_busy=%u "
                   "wb_done=%u wb_cnt=%u->%u c0_rob=%u c1_rob=%u c0_snb=%u c1_snb=%u rej=%u\n",
                   ok_t5 ? 1 : 0, sim.dut.dcls_active_mode_o, sim.dut.dcls_fsm_state_code_o,
                   sim.dut.c0_inflight_busy_o, sim.dut.c1_inflight_busy_o,
                   sim.dut.wb_drain_done_o, wb_b5, sim.dut.wb_drain_cnt_o,
                   sim.dut.c0_rob_occupied_o, sim.dut.c1_rob_occupied_o,
                   sim.dut.c0_coh_snoop_busy_o, sim.dut.c1_coh_snoop_busy_o,
                   sim.dut.fusion_protocol_reject_o);
      return false;
    }
    for (uint64_t i = 0; i < 8; ++i) {
      if (sim.ram0.Get64(kBufH0Base + i * 64) != (0xD3000000ull + i)) {
        std::fprintf(stderr, "FAIL [T5 FUSED->LOCKSTEP]: lost dirty FUSED store line %llu\n",
                     static_cast<unsigned long long>(i));
        return false;
      }
    }
    const uint32_t t5_cyc = sim.dut.last_transition_cyc_o;
    out_records->push_back({"FUSED->LOCKSTEP", t5_cyc, 8, true});
    std::printf("  PASS [5/6 FUSED -> LOCKSTEP]: 8/8 dirty FUSED WB-L1D lines preserved, trans_cyc=%u\n",
                t5_cyc);

    // Let Lockstep run cleanly before T6 (`LOCKSTEP -> FUSED`)
    sim.ram0.Put64(kEpochAddr, 0xD4000000ull);
    for (int i = 0; i < 4000; ++i) {
      sim.Step();
      if (sim.dut.c0_commit_ctr_o >= 120 && sim.dut.c1_commit_ctr_o >= 120) break;
    }
    if (sim.dut.dcls_fault_cnt_o != 0 || sim.dut.dcls_escaped_stores_o != 0) {
      std::fprintf(stderr, "FAIL [T5-RUN]: spurious lockstep fault!\n");
      return false;
    }

    // --- T6: LOCKSTEP -> FUSED (`fuse_req=1, sw_coop_ack=1` directly from unlocked FS_LOCKSTEP_RUN!) ---
    const uint32_t wb_b6 = sim.dut.wb_drain_cnt_o;
    sim.fuse_req = true;
    sim.sw_coop_ack = true;
    const bool ok_t6 = WaitMode(sim, 1, kFsFusedRun);
    sim.fuse_req = false;
    sim.sw_coop_ack = false;
    if (!ok_t6 || sim.dut.wb_drain_cnt_o <= wb_b6 ||
        sim.dut.fusion_effective_width_o != kFusedWidth || sim.dut.l0_mode_fused_o != 1) {
      std::fprintf(stderr, "FAIL [T6 LOCKSTEP->FUSED]: ok=%d mode=%u effw=%u\n",
                   ok_t6 ? 1 : 0, sim.dut.dcls_active_mode_o, sim.dut.fusion_effective_width_o);
      return false;
    }
    for (uint64_t i = 0; i < 8; ++i) {
      if (sim.ram0.Get64(kBufH0Base + i * 64) != (0xD4000000ull + i)) {
        std::fprintf(stderr, "FAIL [T6 LOCKSTEP->FUSED]: lost dirty LOCKSTEP store line %llu\n",
                     static_cast<unsigned long long>(i));
        return false;
      }
    }
    const uint32_t c0_bf6 = sim.dut.c0_commit_ctr_o;
    for (int i = 0; i < 3000; ++i) {
      sim.Step();
      if (sim.dut.c0_commit_ctr_o >= c0_bf6 + 80) break;
    }
    if (sim.dut.c0_commit_ctr_o < c0_bf6 + 80) {
      std::fprintf(stderr, "FAIL [T6-RUN]: FUSED execution did not advance after LOCKSTEP->FUSED!\n");
      return false;
    }
    const uint32_t t6_cyc = sim.dut.last_transition_cyc_o;
    out_records->push_back({"LOCKSTEP->FUSED", t6_cyc, 8, true});
    std::printf("  PASS [6/6 LOCKSTEP -> FUSED]: 8/8 dirty LOCKSTEP WB-L1D lines preserved, eff_w=%u, trans_cyc=%u\n",
                sim.dut.fusion_effective_width_o, t6_cyc);
  }

  return true;
}

// ============================================================================
// Suite 2: LOCKSTEP Mode (MR-S-DCLS, TIME_SKEW=2, Real Dhrystone ELF + 5/5 Faults)
// ============================================================================
std::vector<uint8_t> BuildDclsStoreTestProg(uint64_t target_addr, uint64_t write_val) {
  Rv64Asm a(kRamBase);
  a.LaAbs(5, target_addr);
  a.Li64(6, write_val, 7);
  a.Addi(10, 0, 0);
  a.Addi(11, 0, 64);
  a.Addi(12, 0, 1);
  const int loop = a.Label();
  a.Bind(loop);
  a.Add(6, 6, 10);
  a.Xor(13, 6, 11);
  a.Add(14, 13, 12);
  a.Sd(6, 5, 0);
  a.Addi(5, 5, 8);
  a.Addi(10, 10, 1);
  a.Blt(10, 11, loop);
  a.LaAbs(15, kToHostAddr);
  a.Sd(12, 15, 0);
  a.JalSelf();
  return a.Build();
}

bool EnterLockstep(PodSim& sim, bool hard_lock = false) {
  sim.core_en = 0;
  sim.Reset(true);
  sim.lockstep_req = true;
  sim.lockstep_hard_lock = hard_lock;
  bool entered = false;
  for (int i = 0; i < 300; i++) {
    if (sim.dut.dcls_fsm_state_code_o == kFsLockstepSync) {
      sim.core_en = 3;
    }
    sim.Step();
    if (sim.dut.dcls_active_mode_o == 2 &&
        sim.dut.dcls_fsm_state_code_o == kFsLockstepRun) {
      entered = true;
      break;
    }
  }
  sim.lockstep_req = false;
  sim.lockstep_hard_lock = false;
  return entered;
}

bool RunDirtyOriginSuite(PodSim& sim) {
  Rv64Asm a(kRamBase);
  a.LaAbs(5, DirtyOriginProbe::base);
  for (int i = 0; i < 8; ++i) {
    a.Addi(6, 0, int(DirtyOriginProbe::data) + i);
    a.Sd(6, 5, i * 8);
  }
  a.Fence();
  // Keep the within-set offset constant. Sixteen 16-KiB conflicts evict the victim.
  for (int i = 1; i <= 16; ++i) {
    a.LaAbs(7, DirtyOriginProbe::base + 0x4000u * i);
    a.Ld(8, 7, 0);
  }
  a.JalSelf();
  const auto program = a.Build();
  const char* names[] = {"SPLIT-C0", "SPLIT-C1", "FUSED", "LOCKSTEP"};
  for (bool shared : {false, true}) for (bool cache : {false, true}) for (int mode = 0; mode < 4; ++mode) {
    DirtyOriginProbe probe;
    probe.expected_dirty = cache;
    probe.owner_port = shared ? 2 : int(mode == 1);
    sim.origin_probe = &probe;
    sim.ClearControlInputs();
    sim.ConfigureMemory(shared, cache, shared);
    sim.ram0.Clear();
    sim.ram1.Clear();
    sim.ram0.LoadBytes(kRamBase, program);
    sim.ram1.LoadBytes(kRamBase, program);
    if (mode == 3) {
      if (!EnterLockstep(sim)) return false;
    } else {
      sim.core_en = 0;
      sim.Reset();
      if (mode == 2) {
        sim.fuse_req = true;
        sim.sw_coop_ack = true;
        if (!WaitMode(sim, 1, kFsFusedRun)) return false;
        sim.fuse_req = false;
        sim.sw_coop_ack = false;
      }
      sim.core_en = mode == 2 ? 3 : (1 << mode);
    }
    for (int i = 0; i < 6000; ++i) sim.Step();
    bool ok = !probe.failed && probe.stalled_target > 0 && sim.dut.dcls_fault_cnt_o == 0 &&
              sim.dut.dcls_escaped_stores_o == 0;
    const auto& ram = shared || mode != 1 ? sim.ram0 : sim.ram1;
    for (int i = 0; i < 8; ++i) {
      ok &= probe.writes[i] == 1 && ram.Get64(probe.base + 8u*i) == probe.data + i;
    }
    if (shared) {
      // Same address, data, size and strobes as the fourth CPU word.
      probe.expected_dirty = false;
      probe.dma_phase = true;
      ok &= sim.IssueExtDmaWrite(probe.base + 24, probe.data + 3);
      ok &= !probe.failed && probe.dma_writes == 1;
    }
    sim.origin_probe = nullptr;
    std::printf("%s [dirty origin] %s shared=%u cache=%u writes=%d/%d/%d/%d/%d/%d/%d/%d "
                "stalled_target_cycles=%d dma=%d mismatch=%u dcls_fault=%u\n",
                ok ? "PASS" : "FAIL", names[mode], shared, cache, probe.writes[0], probe.writes[1],
                probe.writes[2], probe.writes[3], probe.writes[4], probe.writes[5], probe.writes[6],
                probe.writes[7], probe.stalled_target, probe.dma_writes, probe.failed, sim.dut.dcls_fault_cnt_o);
    if (!ok) return false;
  }
  return true;
}

bool RunLockstepModeSuite(PodSim& sim, const std::string& dhry_elf) {
  std::printf("\n=== [SUITE 2: LOCKSTEP MR-S-DCLS (%s, TIME_SKEW=2 + 5/5 Faults)] ===\n",
              kPodName);

  sim.ClearControlInputs();
  sim.ConfigureMemory(/*shared=*/false, /*cache=*/true, /*peer_snoop=*/false, /*pace_en=*/false);
  if (!sim.ram0.LoadElf64(dhry_elf)) return false;
  sim.ram1.Clear();

  if (!EnterLockstep(sim, /*hard_lock=*/false) ||
      sim.dut.l0_lockstep_mode_o != 1 || sim.dut.l0_snoop_en_o != 0) {
    std::fprintf(stderr, "FAIL [DCLS-ELF]: failed to enter FS_LOCKSTEP_RUN\n");
    return false;
  }

  sim.core_en = 3;
  bool saw_dr01 = false, saw_dr10 = false;
  while (sim.cycle < 400000) {
    sim.Step();
    if (sim.dut.dcls_err_dr_o == 1) saw_dr01 = true;
    if (sim.dut.dcls_err_dr_o == 2) saw_dr10 = true;
    if (sim.dut.dcls_safe_fault_o || sim.dut.dcls_bus_clamp_o ||
        sim.dut.dcls_fault_cnt_o != 0 || sim.dut.dcls_escaped_stores_o != 0) {
      std::fprintf(stderr, "FAIL [DCLS-ELF]: spurious fault at cyc %llu!\n",
                   static_cast<unsigned long long>(sim.cycle));
      return false;
    }
    if (sim.ram0.tohost_written) break;
  }
  if (!sim.ram0.tohost_written || sim.ram0.tohost_val != 1 || !saw_dr01 || !saw_dr10) {
    std::fprintf(stderr, "FAIL [DCLS-ELF]: incomplete tohost\n");
    return false;
  }
  if (!CheckSig(sim.ram0, kDhrystoneGoldenSig, "DCLS-DHRY")) return false;
  std::printf("  PASS [DCLS Healthy Dhrystone ELF]: exact Spike sig, lockstep_cyc=%u faults=0 escaped_stores=0\n",
              sim.dut.dcls_lockstep_cyc_o);

  // Sticky hard-lock rejection across ALL exit paths (lockstep_exit_req, split_req, fuse_req)
  if (!EnterLockstep(sim, /*hard_lock=*/true) || sim.dut.dcls_lockstep_locked_o != 1) {
    std::fprintf(stderr, "FAIL [DCLS-HARDLOCK]: lockstep_locked_o not latched\n");
    return false;
  }
  sim.lockstep_exit_req = true;
  sim.Step();
  const bool hl_rej_exit = (sim.dut.fusion_protocol_reject_o == 1) && (sim.dut.dcls_active_mode_o == 2);
  sim.lockstep_exit_req = false;

  sim.split_req = true;
  sim.Step();
  const bool hl_rej_split = (sim.dut.fusion_protocol_reject_o == 1) && (sim.dut.dcls_active_mode_o == 2);
  sim.split_req = false;

  sim.fuse_req = true;
  sim.sw_coop_ack = true;
  sim.Step();
  const bool hl_rej_fuse = (sim.dut.fusion_protocol_reject_o == 1) && (sim.dut.dcls_active_mode_o == 2);
  sim.fuse_req = false;
  sim.sw_coop_ack = false;

  if (!hl_rej_exit || !hl_rej_split || !hl_rej_fuse) {
    std::fprintf(stderr, "FAIL [DCLS-HARDLOCK]: exit/split/fuse not rejected (%d,%d,%d)\n",
                 hl_rej_exit ? 1 : 0, hl_rej_split ? 1 : 0, hl_rej_fuse ? 1 : 0);
    return false;
  }
  std::printf("  PASS [DCLS Sticky Hard-Lock]: exit/split/fuse requests all rejected while hard-locked\n");

  // 5 Live Single-Cycle Slice-1 Fault-Injection Scenarios (100% Detection, 0 Escaped Stores!)
  constexpr uint64_t kTargetAddr = 0x80002100ull;
  constexpr uint64_t kPoisonVal  = 0xDEADBEEFCAFE0000ull;
  constexpr uint64_t kWriteVal   = 0x1122334455667700ull;
  const auto prog = BuildDclsStoreTestProg(kTargetAddr, kWriteVal);

  struct FaultScenario {
    const char* name;
    int kind;
    uint8_t exp_cause_bit;
    uint8_t exp_err_dr;
  };
  const std::vector<FaultScenario> scenarios = {
      {"S1_ALU_RET_VAL_FLIP", 0, 0x02u, 0x00u},
      {"S1_RET_PC_FLIP",      1, 0x02u, 0x00u},
      {"S1_STORE_DATA_FLIP",  2, 0x04u, 0x00u},
      {"S1_STORE_ADDR_FLIP",  3, 0x04u, 0x00u},
      {"FSM_DUAL_RAIL_SEU",   4, 0x80u, 0x03u},
  };

  for (const auto& sc : scenarios) {
    sim.ClearControlInputs();
    sim.ConfigureMemory(/*shared=*/false, /*cache=*/false, /*peer_snoop=*/false, /*pace_en=*/false);
    sim.ram0.Clear();
    sim.ram1.Clear();
    sim.ram0.LoadBytes(kRamBase, prog);
    for (int w = 0; w < 64; w++) {
      sim.ram0.Put64(kTargetAddr + uint64_t(w) * 8, kPoisonVal + uint64_t(w));
    }
    if (!EnterLockstep(sim, /*hard_lock=*/false)) return false;

    sim.core_en = 3;
    bool injected = false;
    bool fault_caught = false;

    for (int cyc = 0; cyc < 5000; cyc++) {
      if (!injected) {
        if (sc.kind == 0 || sc.kind == 1) {
          if (sim.dut.c1_commit_ctr_o >= 8 && ((sim.dut.c1_ev_valid_o & 1u) != 0)) {
            if (sc.kind == 0) sim.s1_inj_ret_val_flip = true;
            if (sc.kind == 1) sim.s1_inj_ret_pc_flip = true;
            injected = true;
          }
        } else if (sc.kind == 2 || sc.kind == 3) {
          if (sc.kind == 2) sim.s1_inj_st_data_flip = true;
          if (sc.kind == 3) sim.s1_inj_st_addr_flip = true;
          injected = true;
        } else if (sc.kind == 4) {
          if (sim.dut.c1_commit_ctr_o >= 8) {
            sim.dcls_inj_fsm_seu = true;
            injected = true;
          }
        }
      }

      sim.Step();

      if (injected && (sc.kind == 0 || sc.kind == 1 || sc.kind == 4)) {
        sim.s1_inj_ret_val_flip = false;
        sim.s1_inj_ret_pc_flip = false;
        sim.dcls_inj_fsm_seu = false;
      }

      if (sim.dut.dcls_fsm_state_code_o == kFsSafeFault) {
        sim.s1_inj_st_data_flip = false;
        sim.s1_inj_st_addr_flip = false;
        const uint8_t  cap_cause = sim.dut.dcls_fault_cause_mask_o;
        const uint8_t  cap_dr    = sim.dut.dcls_err_dr_o;
        const uint32_t cap_esc0  = sim.dut.dcls_escaped_stores_o;
        const bool clamp_ok = (sim.dut.dcls_bus_clamp_o == 1);
        const bool cause_ok = ((cap_cause & sc.exp_cause_bit) != 0);
        const bool dr_ok    = (cap_dr == sc.exp_err_dr);
        for (int k = 0; k < 20; k++) sim.Step();
        const uint32_t cap_esc20 = sim.dut.dcls_escaped_stores_o;
        bool ram_clean = true;
        if (sc.kind == 2 || sc.kind == 3) {
          ram_clean = (sim.ram0.Get64(kTargetAddr) == kPoisonVal);
        }
        sim.Reset(/*cold_safety_rst=*/false, 4);
        const bool survived_warm_rst =
            (sim.dut.dcls_safe_fault_o == 1) && (sim.dut.dcls_fsm_state_code_o == kFsSafeFault);
        if (!clamp_ok || !cause_ok || !dr_ok || cap_esc0 != 0 || cap_esc20 != 0 ||
            !ram_clean || !survived_warm_rst) {
          std::fprintf(stderr, "FAIL [DCLS-INJ %s]: check failed!\n", sc.name);
          return false;
        }
        fault_caught = true;
        std::printf("  PASS [DCLS Fault %s]: cause=0x%02x bus_clamp=1 escaped_stores=0 RAM_untouched=%s\n",
                    sc.name, cap_cause, (sc.kind == 2 || sc.kind == 3) ? "VERIFIED" : "N/A");
        break;
      }
    }
    if (!fault_caught) {
      std::fprintf(stderr, "FAIL [DCLS-INJ %s]: fault NOT detected!\n", sc.name);
      return false;
    }
  }
  return true;
}

// ============================================================================
// Suite 3: Astra's 5-Way Core Fusion Ablation + Per-Backend Issue/Exec/WB Table
//          + Tile-L0 Ablation across Real Compiled RVA23 ELFs
// ============================================================================
struct AblationRunResult {
  std::string config_id;
  std::string bench_name;
  bool is_fused = false;
  bool dual_hart = false;
  bool donor_en = true;
  bool pod_l0_en = true;
  uint32_t eff_width = 0;
  uint64_t h0_timed_cycles = 0;
  uint64_t h0_timed_instret = 0;
  uint64_t h1_timed_cycles = 0;
  uint64_t h1_timed_instret = 0;
  double h0_ipc = 0.0;
  double agg_ipc = 0.0;
  double h0_score_per_mhz = 0.0;
  double agg_score_per_mhz = 0.0;
  uint32_t c0_local_issue = 0;
  uint32_t c0_local_exec = 0;
  uint32_t c0_local_wb = 0;
  uint32_t c1_donor_issue = 0;
  uint32_t c1_donor_exec = 0;
  uint32_t c1_donor_wb = 0;
  double donor_exec_share_pct = 0.0;
  uint32_t l0_b0_hits = 0;
  uint32_t l0_b1_hits = 0;
  uint32_t l0_s0_hits = 0;
  uint32_t l0_s1_hits = 0;
  uint64_t ext_dmem_reads = 0;
};

double ComputeBenchScore(const BenchElfSpec& spec, uint64_t timed_cycles) {
  if (timed_cycles == 0) return 0.0;
  if (spec.name.find("coremark") != std::string::npos) {
    return 1.0e6 / static_cast<double>(timed_cycles);
  }
  if (spec.name.find("dhrystone") != std::string::npos) {
    return (200.0 * 1.0e6) / (1757.0 * static_cast<double>(timed_cycles));
  }
  // ilp4_matvec_rva23: 6 outer rounds per run -> Rounds/MHz
  return (6.0 * 1.0e6) / static_cast<double>(timed_cycles);
}

bool ExecutePodAblationPoint(PodSim& sim,
                             const BenchElfSpec& spec,
                             const std::string& config_id,
                             bool fused_mode,
                             bool dual_hart,
                             bool donor_en,
                             bool l0_en,
                             int dmem_latency,
                             AblationRunResult* out) {
  sim.ClearControlInputs();
  sim.ConfigureMemory(/*shared=*/false, /*cache=*/true, /*peer_snoop=*/false,
                      /*pace_en=*/false, /*pace_mode=*/0, dmem_latency);
  sim.fused_donor_exec_en = donor_en;
  sim.pod_l0_en = l0_en;

  if (!sim.ram0.LoadElf64(spec.elf_path)) return false;
  if (dual_hart) {
    if (!sim.ram1.LoadElf64(spec.elf_path)) return false;
  } else {
    sim.ram1.Clear();
  }

  if (fused_mode) {
    sim.core_en = 0;
    sim.Reset(true);
    // Also verify unsafe FUSE refusal without sw_coop_ack on the very first run
    sim.fuse_req = true;
    sim.sw_coop_ack = false;
    sim.Step();
    if (sim.dut.fusion_protocol_reject_o != 1 || sim.dut.dcls_active_mode_o != 0) {
      std::fprintf(stderr, "FAIL [%s/%s]: unsafe FUSE not rejected!\n",
                   spec.name.c_str(), config_id.c_str());
      return false;
    }
    sim.sw_coop_ack = true;
    if (!WaitMode(sim, 1, kFsFusedRun, 500)) {
      std::fprintf(stderr, "FAIL [%s/%s]: did not enter FS_FUSED_RUN\n",
                   spec.name.c_str(), config_id.c_str());
      return false;
    }
    sim.fuse_req = false;
    sim.sw_coop_ack = false;
    sim.core_en = 3;
  } else {
    sim.core_en = dual_hart ? 3 : 1;
    sim.Reset(true);
  }

  const uint32_t base_c0_iss = sim.dut.c0_local_issue_cnt_o;
  const uint32_t base_c0_exe = sim.dut.c0_local_exec_cnt_o;
  const uint32_t base_c0_wb  = sim.dut.c0_local_wb_cnt_o;
  const uint32_t base_c1_iss = sim.dut.c1_donor_issue_cnt_o;
  const uint32_t base_c1_exe = sim.dut.c1_donor_exec_cnt_o;
  const uint32_t base_c1_wb  = sim.dut.c1_donor_wb_cnt_o;
  const uint32_t base_b0_hit = sim.dut.l0_bank0_hits_o;
  const uint32_t base_b1_hit = sim.dut.l0_bank1_hits_o;
  const uint32_t base_s0_hit = sim.dut.l0_s0_hit_cnt_o;
  const uint32_t base_s1_hit = sim.dut.l0_s1_hit_cnt_o;
  const uint64_t base_dm_rds = sim.dm0.rd_txns + sim.dm1.rd_txns;

  constexpr uint64_t kMaxCyc = 600000;
  uint64_t h0_done = 0, h1_done = 0;
  while (sim.cycle < kMaxCyc) {
    sim.Step();
    if (sim.dut.dcls_safe_fault_o || sim.dut.dcls_escaped_stores_o != 0) {
      std::fprintf(stderr, "FAIL [%s/%s]: unexpected DCLS fault!\n",
                   spec.name.c_str(), config_id.c_str());
      return false;
    }
    if (sim.ram0.tohost_written && h0_done == 0) h0_done = sim.cycle;
    if (dual_hart) {
      if (sim.ram1.tohost_written && h1_done == 0) h1_done = sim.cycle;
      if (h0_done != 0 && h1_done != 0) break;
    } else if (h0_done != 0) {
      break;
    }
  }

  if (h0_done == 0 || sim.ram0.tohost_val != 1 ||
      (dual_hart && (h1_done == 0 || sim.ram1.tohost_val != 1))) {
    std::fprintf(stderr,
                 "FAIL [%s/%s]: timeout/tohost h0=(%llu,0x%llx) h1=(%llu,0x%llx) pc0=0x%llx commits=%u\n",
                 spec.name.c_str(), config_id.c_str(),
                 static_cast<unsigned long long>(h0_done),
                 static_cast<unsigned long long>(sim.ram0.tohost_val),
                 static_cast<unsigned long long>(h1_done),
                 static_cast<unsigned long long>(sim.ram1.tohost_val),
                 static_cast<unsigned long long>(sim.dut.c0_arch_pc_o),
                 sim.dut.c0_commit_ctr_o);
    return false;
  }

  const std::string tag0 = spec.name + ":" + config_id + ":H0";
  if (!CheckSig(sim.ram0, spec.golden_sig, tag0.c_str())) return false;
  if (dual_hart) {
    const std::string tag1 = spec.name + ":" + config_id + ":H1";
    if (!CheckSig(sim.ram1, spec.golden_sig, tag1.c_str())) return false;
  }

  const uint64_t tc0 = sim.ram0.Get64(kTelemCycles);
  const uint64_t ti0 = sim.ram0.Get64(kTelemInstret);
  const uint64_t tc1 = dual_hart ? sim.ram1.Get64(kTelemCycles) : 0;
  const uint64_t ti1 = dual_hart ? sim.ram1.Get64(kTelemInstret) : 0;
  if (tc0 == 0 || ti0 == 0 || (spec.expected_instret != 0 && ti0 != spec.expected_instret)) {
    std::fprintf(stderr, "FAIL [%s/%s]: bad telemetry tc0=%llu ti0=%llu\n",
                 spec.name.c_str(), config_id.c_str(),
                 static_cast<unsigned long long>(tc0),
                 static_cast<unsigned long long>(ti0));
    return false;
  }

  AblationRunResult r;
  r.config_id         = config_id;
  r.bench_name        = spec.name;
  r.is_fused          = fused_mode;
  r.dual_hart         = dual_hart;
  r.donor_en          = donor_en;
  r.pod_l0_en         = l0_en;
  r.eff_width         = sim.dut.fusion_effective_width_o;
  r.h0_timed_cycles   = tc0;
  r.h0_timed_instret  = ti0;
  r.h1_timed_cycles   = tc1;
  r.h1_timed_instret  = ti1;
  r.h0_ipc            = static_cast<double>(ti0) / static_cast<double>(tc0);
  r.agg_ipc           = dual_hart
                        ? (r.h0_ipc + static_cast<double>(ti1) / static_cast<double>(tc1))
                        : r.h0_ipc;
  r.h0_score_per_mhz  = ComputeBenchScore(spec, tc0);
  r.agg_score_per_mhz = dual_hart
                        ? (r.h0_score_per_mhz + ComputeBenchScore(spec, tc1))
                        : r.h0_score_per_mhz;
  r.c0_local_issue    = sim.dut.c0_local_issue_cnt_o - base_c0_iss;
  r.c0_local_exec     = sim.dut.c0_local_exec_cnt_o  - base_c0_exe;
  r.c0_local_wb       = sim.dut.c0_local_wb_cnt_o    - base_c0_wb;
  r.c1_donor_issue    = sim.dut.c1_donor_issue_cnt_o - base_c1_iss;
  r.c1_donor_exec     = sim.dut.c1_donor_exec_cnt_o  - base_c1_exe;
  r.c1_donor_wb       = sim.dut.c1_donor_wb_cnt_o    - base_c1_wb;
  const double tot_ex = static_cast<double>(r.c0_local_exec) + static_cast<double>(r.c1_donor_exec);
  r.donor_exec_share_pct = (tot_ex > 0.0)
                           ? (100.0 * static_cast<double>(r.c1_donor_exec) / tot_ex)
                           : 0.0;
  r.l0_b0_hits        = sim.dut.l0_bank0_hits_o - base_b0_hit;
  r.l0_b1_hits        = sim.dut.l0_bank1_hits_o - base_b1_hit;
  r.l0_s0_hits        = sim.dut.l0_s0_hit_cnt_o - base_s0_hit;
  r.l0_s1_hits        = sim.dut.l0_s1_hit_cnt_o - base_s1_hit;
  r.ext_dmem_reads    = (sim.dm0.rd_txns + sim.dm1.rd_txns) - base_dm_rds;
  *out = r;
  return true;
}

bool RunAblationSuite(PodSim& sim,
                      const std::vector<BenchElfSpec>& benches,
                      bool monolithic_only,
                      bool iso_l1d_only,
                      int dmem_latency,
                      std::vector<AblationRunResult>* all_results) {
  std::printf("\n=== [SUITE 3: CORE FUSION & TILE-L0 ABLATION (%s)] ===\n", kPodBanner);

  for (const auto& b : benches) {
    if (monolithic_only) {
      // Config 5: Monolithic Native 2*W_base ceiling (`-GTRUE_DONOR_POD_EN=0`, single active hart)
      AblationRunResult mono;
      if (!ExecutePodAblationPoint(sim, b, "5_monolithic_native_2W",
                                   /*fused_mode=*/true, /*dual_hart=*/false,
                                   /*donor_en=*/false, /*l0_en=*/true, dmem_latency, &mono)) {
        return false;
      }
      all_results->push_back(mono);
      std::printf("  [MONOLITHIC %s] cyc=%llu IPC=%.3f score=%.4f %s\n",
                  b.name.c_str(),
                  static_cast<unsigned long long>(mono.h0_timed_cycles),
                  mono.h0_ipc, mono.h0_score_per_mhz, b.unit_name.c_str());
      continue;
    }

    if (iso_l1d_only) {
      // Iso-area larger-L1D (`pod_l0_en_i = 0`) comparison point
      AblationRunResult iso_split, iso_fused;
      if (!ExecutePodAblationPoint(sim, b, "l0_ablation_iso_l1d_split_no_l0",
                                   /*fused_mode=*/false, /*dual_hart=*/true,
                                   /*donor_en=*/true, /*l0_en=*/false, dmem_latency, &iso_split)) {
        return false;
      }
      if (!ExecutePodAblationPoint(sim, b, "l0_ablation_iso_l1d_fused_no_l0",
                                   /*fused_mode=*/true, /*dual_hart=*/false,
                                   /*donor_en=*/true, /*l0_en=*/false, dmem_latency, &iso_fused)) {
        return false;
      }
      all_results->push_back(iso_split);
      all_results->push_back(iso_fused);
      std::printf("  [ISO-L1D NO-L0 %s] SPLIT_agg=%.4f | FUSED_ST=%.4f %s (dmem_rds=%llu)\n",
                  b.name.c_str(), iso_split.agg_score_per_mhz, iso_fused.h0_score_per_mhz,
                  b.unit_name.c_str(), static_cast<unsigned long long>(iso_fused.ext_dmem_reads));
      continue;
    }

    AblationRunResult r_1xw, r_2xw, r_f_off, r_f_on, r_f_nol0, r_s_nol0;
    if (!ExecutePodAblationPoint(sim, b, "1_unthrottled_1xW_base",
                                 /*fused_mode=*/false, /*dual_hart=*/false,
                                 /*donor_en=*/true, /*l0_en=*/true, dmem_latency, &r_1xw)) {
      return false;
    }
    if (!ExecutePodAblationPoint(sim, b, "2_unthrottled_split_2xW_base",
                                 /*fused_mode=*/false, /*dual_hart=*/true,
                                 /*donor_en=*/true, /*l0_en=*/true, dmem_latency, &r_2xw)) {
      return false;
    }
    if (!ExecutePodAblationPoint(sim, b, "3_fused_1x2W_donor_off",
                                 /*fused_mode=*/true, /*dual_hart=*/false,
                                 /*donor_en=*/false, /*l0_en=*/true, dmem_latency, &r_f_off)) {
      return false;
    }
    if (!ExecutePodAblationPoint(sim, b, "4_fused_1x2W_donor_on",
                                 /*fused_mode=*/true, /*dual_hart=*/false,
                                 /*donor_en=*/true, /*l0_en=*/true, dmem_latency, &r_f_on)) {
      return false;
    }
    if (!ExecutePodAblationPoint(sim, b, "l0_ablation_fused_l0_off",
                                 /*fused_mode=*/true, /*dual_hart=*/false,
                                 /*donor_en=*/true, /*l0_en=*/false, dmem_latency, &r_f_nol0)) {
      return false;
    }
    if (!ExecutePodAblationPoint(sim, b, "l0_ablation_split_l0_off",
                                 /*fused_mode=*/false, /*dual_hart=*/true,
                                 /*donor_en=*/true, /*l0_en=*/false, dmem_latency, &r_s_nol0)) {
      return false;
    }

    std::printf("\n  --- Benchmark: %s (instret=%llu) ---\n",
                b.name.c_str(), static_cast<unsigned long long>(r_1xw.h0_timed_instret));
    std::printf("  %-28s | %8s | %6s | %9s | %9s | %9s | %7s | %11s\n",
                "Configuration", "Cycles", "IPC", b.unit_name.c_str(),
                "C0_Exec", "C1_Donor", "Donor%", "L0(B0/B1)");
    auto pr = [&](const AblationRunResult& x, bool show_agg) {
      std::printf("  %-28s | %8llu | %6.3f | %9.4f | %9u | %9u | %6.2f%% | %5u/%5u\n",
                  x.config_id.c_str(),
                  static_cast<unsigned long long>(x.h0_timed_cycles),
                  show_agg ? x.agg_ipc : x.h0_ipc,
                  show_agg ? x.agg_score_per_mhz : x.h0_score_per_mhz,
                  x.c0_local_exec, x.c1_donor_exec, x.donor_exec_share_pct,
                  x.l0_b0_hits, x.l0_b1_hits);
    };
    pr(r_1xw, false);
    pr(r_2xw, true);
    pr(r_f_off, false);
    pr(r_f_on, false);
    pr(r_f_nol0, false);
    pr(r_s_nol0, true);

    std::printf("  Per-Backend Counters (FUSED Donor ON): "
                "C0_Local(iss=%u, exec=%u, wb=%u) | C1_Donor(iss=%u, exec=%u, wb=%u, share=%.2f%%) | "
                "Speedup vs 1xW%u = %.3fx | vs Donor-OFF = %.3fx\n",
                r_f_on.c0_local_issue, r_f_on.c0_local_exec, r_f_on.c0_local_wb,
                r_f_on.c1_donor_issue, r_f_on.c1_donor_exec, r_f_on.c1_donor_wb,
                r_f_on.donor_exec_share_pct, kBaseWidth,
                r_f_on.h0_score_per_mhz / r_1xw.h0_score_per_mhz,
                r_f_on.h0_score_per_mhz / r_f_off.h0_score_per_mhz);

    // Unconditional Stage-2 causal assertions (`POD_DONOR_CAPABLE == 1`):
    if (r_f_off.c1_donor_exec != 0 || r_1xw.c1_donor_exec != 0) {
      std::fprintf(stderr, "FAIL [%s]: donor counter non-zero when donor disabled/SPLIT!\n",
                   b.name.c_str());
      return false;
    }
    if (r_f_on.c0_local_exec == 0 || r_f_on.c1_donor_exec == 0 ||
        r_f_on.c1_donor_issue == 0 || r_f_on.c1_donor_wb == 0) {
      std::fprintf(stderr,
                   "FAIL [%s]: FUSED Donor ON missing physical execution (c0_exec=%u c1_donor_iss=%u c1_donor_exec=%u c1_donor_wb=%u)!\n",
                   b.name.c_str(), r_f_on.c0_local_exec,
                   r_f_on.c1_donor_issue, r_f_on.c1_donor_exec, r_f_on.c1_donor_wb);
      return false;
    }
    // Wave 25.5 Fix 3: With all-lane Branch-Local pinning + Locality-First +
    // Producer-Affinity + Saturation-Overflow donor steering, BOTH W4 Pod
    // (`1xW2 -> 1xW4`) AND W8 Pod (`1xW4 -> 1xW8`) MUST strictly beat
    // unthrottled 1xW_base and FUSED Donor-OFF on ALL 3 RVA23 ELFs
    // (`CoreMark`, `Dhrystone`, `ILP4/MatVec`) with ZERO regression!
    const bool must_speedup = true;
    if (must_speedup && (r_f_on.h0_timed_cycles >= r_1xw.h0_timed_cycles)) {
      std::fprintf(stderr,
                   "FAIL [%s]: FUSED 1xW%u (%llu cyc) did not beat unthrottled 1xW%u (%llu cyc)!\n",
                   b.name.c_str(), kFusedWidth,
                   static_cast<unsigned long long>(r_f_on.h0_timed_cycles),
                   kBaseWidth,
                   static_cast<unsigned long long>(r_1xw.h0_timed_cycles));
      return false;
    }
    if (must_speedup && (r_f_on.h0_timed_cycles >= r_f_off.h0_timed_cycles)) {
      std::fprintf(stderr,
                   "FAIL [%s]: FUSED Donor-ON (%llu cyc) did not beat Donor-OFF (%llu cyc)!\n",
                   b.name.c_str(),
                   static_cast<unsigned long long>(r_f_on.h0_timed_cycles),
                   static_cast<unsigned long long>(r_f_off.h0_timed_cycles));
      return false;
    }

    all_results->push_back(r_1xw);
    all_results->push_back(r_2xw);
    all_results->push_back(r_f_off);
    all_results->push_back(r_f_on);
    all_results->push_back(r_f_nol0);
    all_results->push_back(r_s_nol0);
  }
  return true;
}

bool WriteJsonResults(const std::string& path,
                      const std::vector<TransitionRecord>& transitions,
                      const std::vector<AblationRunResult>& ablations) {
  std::ofstream ofs(path);
  if (!ofs.is_open()) {
    std::fprintf(stderr, "FAIL [JSON]: cannot write %s\n", path.c_str());
    return false;
  }
  ofs << "{\n"
      << "  \"pod_name\": \"" << kPodName << "\",\n"
      << "  \"base_width\": " << kBaseWidth << ",\n"
      << "  \"fused_width\": " << kFusedWidth << ",\n"
      << "  \"product_id_hex\": \"0x" << std::hex << kExpectedProdId << std::dec << "\",\n"
      << "  \"tri_mode_transitions\": [\n";
  for (size_t i = 0; i < transitions.size(); ++i) {
    const auto& t = transitions[i];
    ofs << "    {\"transition\": \"" << t.name
        << "\", \"hw_transition_cycles\": " << t.hw_trans_cyc
        << ", \"dirty_wb_l1d_lines_verified\": " << t.dirty_lines_verified
        << ", \"lost_stores\": 0, \"passed\": " << (t.passed ? "true" : "false") << "}"
        << (i + 1 < transitions.size() ? "," : "") << "\n";
  }
  ofs << "  ],\n  \"ablation_runs\": [\n";
  for (size_t i = 0; i < ablations.size(); ++i) {
    const auto& r = ablations[i];
    char buf[1024];
    std::snprintf(
        buf, sizeof(buf),
        "    {\"bench\": \"%s\", \"config\": \"%s\", \"eff_width\": %u, "
        "\"is_fused\": %s, \"dual_hart\": %s, \"donor_en\": %s, \"pod_l0_en\": %s, "
        "\"h0_cycles\": %llu, \"h0_instret\": %llu, \"h1_cycles\": %llu, "
        "\"h0_ipc\": %.4f, \"agg_ipc\": %.4f, \"h0_score_per_mhz\": %.4f, \"agg_score_per_mhz\": %.4f, "
        "\"c0_local_issue\": %u, \"c0_local_exec\": %u, \"c0_local_wb\": %u, "
        "\"c1_donor_issue\": %u, \"c1_donor_exec\": %u, \"c1_donor_wb\": %u, "
        "\"donor_exec_share_pct\": %.2f, \"l0_b0_hits\": %u, \"l0_b1_hits\": %u, "
        "\"ext_dmem_reads\": %llu}",
        r.bench_name.c_str(), r.config_id.c_str(), r.eff_width,
        r.is_fused ? "true" : "false", r.dual_hart ? "true" : "false",
        r.donor_en ? "true" : "false", r.pod_l0_en ? "true" : "false",
        static_cast<unsigned long long>(r.h0_timed_cycles),
        static_cast<unsigned long long>(r.h0_timed_instret),
        static_cast<unsigned long long>(r.h1_timed_cycles),
        r.h0_ipc, r.agg_ipc, r.h0_score_per_mhz, r.agg_score_per_mhz,
        r.c0_local_issue, r.c0_local_exec, r.c0_local_wb,
        r.c1_donor_issue, r.c1_donor_exec, r.c1_donor_wb,
        r.donor_exec_share_pct, r.l0_b0_hits, r.l0_b1_hits,
        static_cast<unsigned long long>(r.ext_dmem_reads));
    ofs << buf << (i + 1 < ablations.size() ? "," : "") << "\n";
  }
  ofs << "  ]\n}\n";
  return true;
}

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string cm_elf   = "tests/benchmarks/elf/coremark_perf_rva23.elf";
  std::string dhry_elf = "tests/benchmarks/elf/dhrystone_rva23.elf";
  std::string work_dir = "build/pod_bench_tmp";
  std::string json_out;
  bool transitions_only = false;
  bool dirty_origin_only = false;
  bool monolithic_only  = false;
  bool iso_l1d_only     = false;
  bool skip_ilp4        = false;
  int  dmem_latency     = 1;

  for (int i = 1; i < argc; i++) {
    if (std::strcmp(argv[i], "--coremark") == 0 && i + 1 < argc) {
      cm_elf = argv[++i];
    } else if (std::strcmp(argv[i], "--dhrystone") == 0 && i + 1 < argc) {
      dhry_elf = argv[++i];
    } else if (std::strcmp(argv[i], "--work-dir") == 0 && i + 1 < argc) {
      work_dir = argv[++i];
    } else if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) {
      json_out = argv[++i];
    } else if (std::strcmp(argv[i], "--mode4-only") == 0 ||
               std::strcmp(argv[i], "--transitions-only") == 0) {
      transitions_only = true;
    } else if (std::strcmp(argv[i], "--dirty-origin-only") == 0) {
      dirty_origin_only = true;
    } else if (std::strcmp(argv[i], "--monolithic-only") == 0) {
      monolithic_only = true;
    } else if (std::strcmp(argv[i], "--iso-l1d-only") == 0) {
      iso_l1d_only = true;
    } else if (std::strcmp(argv[i], "--skip-ilp4") == 0) {
      skip_ilp4 = true;
    } else if (std::strcmp(argv[i], "--dmem-latency") == 0 && i + 1 < argc) {
      dmem_latency = std::max(1, std::atoi(argv[++i]));
    }
  }

  std::vector<BenchElfSpec> benches = {
      {"coremark_perf_rva23", cm_elf, kCoreMarkGoldenSig, kCoreMarkGoldenInstret, "CM/MHz"},
      {"dhrystone_rva23", dhry_elf, kDhrystoneGoldenSig, 0, "DM/MHz"},
  };
  if (!skip_ilp4 && !transitions_only && !dirty_origin_only) {
    BenchElfSpec ilp4_spec;
    if (!BuildAndVerifyIlp4MatvecRva23(work_dir, &ilp4_spec)) return 1;
    benches.push_back(ilp4_spec);
  }

  PodSim sim;
  if (dirty_origin_only) return RunDirtyOriginSuite(sim) ? 0 : 1;
  std::vector<TransitionRecord> transitions;
  std::vector<AblationRunResult> ablations;

  if (transitions_only) {
    if (!RunAllSixTriModeTransitionsSuite(sim, &transitions)) return 1;
    if (!json_out.empty() && !WriteJsonResults(json_out, transitions, ablations)) return 1;
    return 0;
  }

  if (!monolithic_only && !iso_l1d_only) {
    if (!RunAllSixTriModeTransitionsSuite(sim, &transitions)) return 1;
    if (!RunLockstepModeSuite(sim, dhry_elf)) return 1;
  }

  if (!RunAblationSuite(sim, benches, monolithic_only, iso_l1d_only, dmem_latency, &ablations)) {
    return 1;
  }

  if (!json_out.empty() && !WriteJsonResults(json_out, transitions, ablations)) {
    return 1;
  }

  std::printf("\n====================================================================\n");
  std::printf("ALL %s VERIFICATION SUITES PASSED!\n", kPodName);
  if (!monolithic_only && !iso_l1d_only) {
    std::printf("  6/6 TRI-MODE TRANSITIONS : SPLIT<->FUSED<->LOCKSTEP (0 lost dirty WB-L1D stores)\n");
    std::printf("  MR-S-DCLS LOCKSTEP (D=2) : Dhrystone Spike-exact + 5/5 faults caught, escaped_stores=0\n");
  }
  std::printf("  RVA23 ELF ABLATIONS      : %zu configurations Spike-exact!\n", ablations.size());
  std::printf("====================================================================\n");
  return 0;
}
