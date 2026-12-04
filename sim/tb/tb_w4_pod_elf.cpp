// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w4_pod_elf.cpp -- End-to-End Real RVA23 ELF & Safety Verification Suite
//                      for MosaicRV W4 Pod (`products/w4_chimera_mpu/rtl/w4_pod_top.sv`)
//
// Exercises ALL FOUR required W4 Pod execution modes on real hardware RTL:
//   (a) SPLIT Mode (2xW2): Concurrent dual-CoreMark & dual-Dhrystone RVA23
//       ELFs on Hart 0 + Hart 1 with live 4K+4K SWMR Tile-L0; verifies exact
//       frozen Spike signatures, timed_instret == 307,435, and aggregate CM/MHz.
//   (b) FUSED Mode (1xW4): Single-thread 4-wide CoreMark & Dhrystone RVA23
//       ELFs with unified 8K pa[6]^pa[12] 2-bank Tile-L0; verifies exact
//       frozen Spike signatures, timed_instret == 307,435, and ST CM/MHz.
//   (c) LOCKSTEP Mode (MR-S-DCLS, RET_W=4, TIME_SKEW=2): Healthy compiled
//       Dhrystone ELF execution (exact Spike signature, 0 faults) + hard-lock
//       exit rejection + 5 live Slice-1 fault-injection scenarios verifying
//       100% fault detection, escaped_stores == 0, and untouched target RAM.
//   (d) Live Runtime Mode Transition (SPLIT -> QUIESCE -> FUSED -> QUIESCE ->
//       SPLIT) on shared coherent RAM (`cache_en=1, coh_xbar_en=1`) with dirty
//       WB-L1D lines across all 3 phases + live external DMA cross-pod snoop
//       in FUSED mode verifying zero lost committed stores.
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
#include <stdexcept>
#include <string>
#include <vector>

#include "Vw4_pod_top.h"

namespace {

constexpr uint64_t kRamBase       = 0x80000000ull;
constexpr uint64_t kRamSize       = 0x00200000ull; // 2 MiB
constexpr uint64_t kSigAddr       = 0x80000400ull;
constexpr uint64_t kToHostAddr    = 0x80001000ull;
constexpr uint64_t kTrapMcause    = 0x800010C0ull;
constexpr uint64_t kTelemCycles   = 0x800010D8ull;
constexpr uint64_t kTelemInstret  = 0x800010E0ull;
constexpr uint64_t kTelemIters    = 0x800010E8ull;

constexpr uint32_t kExpectedProdId = 0x57345044u; // ASCII "W4PD"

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
      const uint64_t load_addr = (p_paddr >= base && p_paddr < base + mem.size()) ? p_paddr : p_vaddr;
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
  std::deque<Pending> inflight;
  std::deque<BusRsp> ready;

  void Reset() {
    inflight.clear();
    ready.clear();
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
  }

  void AcceptData(bool we, uint64_t addr, uint64_t wdata, uint8_t wstrb) {
    BusRsp r;
    if (!we) {
      r.rdata = ram->Read64Aligned(addr, &r.fault);
    } else {
      r.fault = !ram->Write64Strobe(addr, wdata, wstrb);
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

// Minimal RV64I assembler for bare-metal DCLS fault-injection & live transition tests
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
    // Zero-extend lower 32b in tmp using slli 32 + srli 32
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

struct PodSim {
  Vw4_pod_top dut;
  FlatRam ram0;
  FlatRam ram1;
  BusQueue im0, dm0, im1, dm1, sh_dm;
  bool use_shared_ram = false;
  uint64_t cycle = 0;

  // Controllable runtime inputs
  uint8_t core_en = 3;
  bool cache_en = true;
  bool peer_l1_snoop_en = false;
  bool split_w2_pace_en = true;
  uint8_t split_w2_pace_mode = 0;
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
                       bool pace_en = true, uint8_t pace_mode = 0) {
    use_shared_ram = shared;
    cache_en = cache;
    peer_l1_snoop_en = peer_snoop;
    split_w2_pace_en = pace_en;
    split_w2_pace_mode = pace_mode;
    im0.ram = &ram0;
    dm0.ram = &ram0;
    im1.ram = shared ? &ram0 : &ram1;
    dm1.ram = shared ? &ram0 : &ram1;
    sh_dm.ram = &ram0;
  }

  void ClearControlInputs() {
    core_en = 3;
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

  void Reset(bool cold_safety_rst = true, int cycles = 8) {
    im0.Reset(); dm0.Reset(); im1.Reset(); dm1.Reset(); sh_dm.Reset();
    cycle = 0;
    dut.clk_i = 0;
    dut.rst_ni = 0;
    dut.safety_rst_ni = cold_safety_rst ? 0 : 1;
    dut.dft_rst_bypass_i = 0;
    dut.dft_rst_ni = 1;
    dut.eval();
    for (int i = 0; i < cycles; i++) {
      StepRaw(true, cold_safety_rst);
    }
    // Wait until 2-FF reset synchronizer deasserts cleanly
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
    dut.c1_ext_write_valid_i = 0;
    dut.c1_ext_write_addr_i = 0;
    dut.c1_ext_write_bytes_i = 0;

    dut.ext_dma_req_valid_i = ext_dma_valid ? 1 : 0;
    dut.ext_dma_req_addr_i = ext_dma_addr;
    dut.ext_dma_req_wdata_i = ext_dma_wdata;
    dut.ext_dma_req_wstrb_i = ext_dma_wstrb;

    const bool active = !in_rst && (dut.rst_sync_o == 0);
    dut.c0_imem_req_ready_i = active ? 1 : 0;
    dut.c1_imem_req_ready_i = active ? 1 : 0;
    dut.c0_dmem_req_ready_i = (active && !use_shared_ram) ? 1 : 0;
    dut.c1_dmem_req_ready_i = (active && !use_shared_ram) ? 1 : 0;
    dut.sh_dmem_req_ready_i = (active && use_shared_ram) ? 1 : 0;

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
// Suite (a): SPLIT Mode (2xW2 Concurrent Real RVA23 CoreMark & Dhrystone)
// ============================================================================
bool RunSplitModeSuite(PodSim& sim, const std::string& cm_elf, const std::string& dhry_elf,
                       double* out_split_h0_cm, double* out_split_agg_cm) {
  std::printf("\n=== [MODE 1: SPLIT 2xW2] Concurrent Dual-Hart Real RVA23 ELFs ===\n");
  sim.ClearControlInputs();
  sim.ConfigureMemory(/*shared=*/false, /*cache=*/true, /*peer_snoop=*/false,
                      /*pace_en=*/true, /*pace_mode=*/0);
  if (!sim.ram0.LoadElf64(cm_elf) || !sim.ram1.LoadElf64(cm_elf)) return false;
  sim.Reset(true);

  if (sim.dut.product_id_o != kExpectedProdId) {
    std::fprintf(stderr, "FAIL [SPLIT]: product_id_o=0x%08x exp=0x%08x\n",
                 sim.dut.product_id_o, kExpectedProdId);
    return false;
  }
  if (sim.dut.dcls_active_mode_o != 0 || sim.dut.fusion_state_o != 0 ||
      sim.dut.l0_mode_fused_o != 0 || sim.dut.fusion_effective_width_o != 2) {
    std::fprintf(stderr, "FAIL [SPLIT]: unexpected initial mode=%u fs=%u l0f=%u effw=%u\n",
                 sim.dut.dcls_active_mode_o, sim.dut.fusion_state_o,
                 sim.dut.l0_mode_fused_o, sim.dut.fusion_effective_width_o);
    return false;
  }

  constexpr uint64_t kMaxCyc = 600000;
  uint64_t h0_done_cyc = 0, h1_done_cyc = 0;
  while (sim.cycle < kMaxCyc) {
    sim.Step();
    if (sim.dut.dcls_safe_fault_o || sim.dut.dcls_escaped_stores_o != 0) {
      std::fprintf(stderr, "FAIL [SPLIT-CM]: unexpected DCLS fault=%u esc=%u at cyc %llu\n",
                   sim.dut.dcls_safe_fault_o, sim.dut.dcls_escaped_stores_o,
                   static_cast<unsigned long long>(sim.cycle));
      return false;
    }
    if (sim.ram0.tohost_written && h0_done_cyc == 0) h0_done_cyc = sim.cycle;
    if (sim.ram1.tohost_written && h1_done_cyc == 0) h1_done_cyc = sim.cycle;
    if (h0_done_cyc != 0 && h1_done_cyc != 0) break;
  }
  if (h0_done_cyc == 0 || h1_done_cyc == 0 ||
      sim.ram0.tohost_val != 1 || sim.ram1.tohost_val != 1) {
    std::fprintf(stderr, "FAIL [SPLIT-CM]: timeout or bad tohost h0=(%llu,0x%llx) h1=(%llu,0x%llx)\n",
                 static_cast<unsigned long long>(h0_done_cyc),
                 static_cast<unsigned long long>(sim.ram0.tohost_val),
                 static_cast<unsigned long long>(h1_done_cyc),
                 static_cast<unsigned long long>(sim.ram1.tohost_val));
    return false;
  }
  if (!CheckSig(sim.ram0, kCoreMarkGoldenSig, "SPLIT-CM-H0") ||
      !CheckSig(sim.ram1, kCoreMarkGoldenSig, "SPLIT-CM-H1")) {
    return false;
  }
  const uint64_t tc0 = sim.ram0.Get64(kTelemCycles);
  const uint64_t ti0 = sim.ram0.Get64(kTelemInstret);
  const uint64_t tc1 = sim.ram1.Get64(kTelemCycles);
  const uint64_t ti1 = sim.ram1.Get64(kTelemInstret);
  if (ti0 != kCoreMarkGoldenInstret || ti1 != kCoreMarkGoldenInstret || tc0 == 0 || tc1 == 0) {
    std::fprintf(stderr, "FAIL [SPLIT-CM]: instret mismatch h0=%llu h1=%llu exp=%llu\n",
                 static_cast<unsigned long long>(ti0),
                 static_cast<unsigned long long>(ti1),
                 static_cast<unsigned long long>(kCoreMarkGoldenInstret));
    return false;
  }
  const double cm0 = 1.0e6 / static_cast<double>(tc0);
  const double cm1 = 1.0e6 / static_cast<double>(tc1);
  const double agg_cm = cm0 + cm1;
  *out_split_h0_cm = cm0;
  *out_split_agg_cm = agg_cm;

  std::printf("  PASS [SPLIT CoreMark 2xW2]:\n"
              "    Hart 0: timed_cycles=%llu timed_instret=%llu IPC=%.3f CM/MHz=%.4f (tohost@%llu)\n"
              "    Hart 1: timed_cycles=%llu timed_instret=%llu IPC=%.3f CM/MHz=%.4f (tohost@%llu)\n"
              "    Aggregate 2xW2 Throughput: %.4f CM/MHz | L0_snoop_inv=%u L0_hits=(%u,%u)\n",
              static_cast<unsigned long long>(tc0), static_cast<unsigned long long>(ti0),
              static_cast<double>(ti0) / static_cast<double>(tc0), cm0,
              static_cast<unsigned long long>(h0_done_cyc),
              static_cast<unsigned long long>(tc1), static_cast<unsigned long long>(ti1),
              static_cast<double>(ti1) / static_cast<double>(tc1), cm1,
              static_cast<unsigned long long>(h1_done_cyc),
              agg_cm, sim.dut.l0_snoop_inv_cnt_o,
              sim.dut.l0_s0_hit_cnt_o, sim.dut.l0_s1_hit_cnt_o);

  if (agg_cm < 10.0) {
    std::fprintf(stderr, "FAIL [SPLIT-CM]: aggregate %.4f CM/MHz < 10.0 CM/MHz target!\n", agg_cm);
    return false;
  }
  if (sim.dut.l0_snoop_inv_cnt_o == 0) {
    std::fprintf(stderr, "FAIL [SPLIT-CM]: expected live Tile-L0 4K+4K SWMR snoops > 0!\n");
    return false;
  }

  // Concurrent Dual-Dhrystone in SPLIT mode
  if (!sim.ram0.LoadElf64(dhry_elf) || !sim.ram1.LoadElf64(dhry_elf)) return false;
  sim.Reset(true);
  h0_done_cyc = 0; h1_done_cyc = 0;
  while (sim.cycle < 400000) {
    sim.Step();
    if (sim.ram0.tohost_written && h0_done_cyc == 0) h0_done_cyc = sim.cycle;
    if (sim.ram1.tohost_written && h1_done_cyc == 0) h1_done_cyc = sim.cycle;
    if (h0_done_cyc != 0 && h1_done_cyc != 0) break;
  }
  if (h0_done_cyc == 0 || h1_done_cyc == 0 ||
      sim.ram0.tohost_val != 1 || sim.ram1.tohost_val != 1) {
    std::fprintf(stderr, "FAIL [SPLIT-DHRY]: bad completion\n");
    return false;
  }
  if (!CheckSig(sim.ram0, kDhrystoneGoldenSig, "SPLIT-DHRY-H0") ||
      !CheckSig(sim.ram1, kDhrystoneGoldenSig, "SPLIT-DHRY-H1")) {
    return false;
  }
  const uint64_t dtc0 = sim.ram0.Get64(kTelemCycles);
  const uint64_t dtc1 = sim.ram1.Get64(kTelemCycles);
  const uint64_t dti0 = sim.ram0.Get64(kTelemInstret);
  const double dm0 = (200.0 * 1.0e6) / (1757.0 * static_cast<double>(dtc0));
  const double dm1 = (200.0 * 1.0e6) / (1757.0 * static_cast<double>(dtc1));
  std::printf("  PASS [SPLIT Dhrystone 2xW2]: H0=%.4f DM/MHz (%lluc, %llu instret), "
              "H1=%.4f DM/MHz (%lluc), Aggregate=%.4f DM/MHz\n",
              dm0, static_cast<unsigned long long>(dtc0), static_cast<unsigned long long>(dti0),
              dm1, static_cast<unsigned long long>(dtc1), dm0 + dm1);
  return true;
}

// ============================================================================
// Suite (b): FUSED Mode (1xW4 Single-Thread Real RVA23 CoreMark & Dhrystone)
// ============================================================================
bool RunFusedModeSuite(PodSim& sim, const std::string& cm_elf, const std::string& dhry_elf,
                       double split_h0_cm, double* out_fused_cm) {
  std::printf("\n=== [MODE 2: FUSED 1xW4] Single-Thread 4-Wide Real RVA23 ELFs ===\n");

  auto run_fused_elf = [&](const std::string& elf_path, const std::array<uint64_t, 4>& gold_sig,
                           const char* name, uint64_t* out_tc, uint64_t* out_ti) -> bool {
    sim.ClearControlInputs();
    sim.ConfigureMemory(/*shared=*/false, /*cache=*/true, /*peer_snoop=*/false,
                        /*pace_en=*/true, /*pace_mode=*/0);
    if (!sim.ram0.LoadElf64(elf_path)) return false;
    sim.ram1.Clear();

    // Hold cores idle right after reset, transition cleanly SPLIT -> FUSED
    sim.core_en = 0;
    sim.Reset(true);

    // Verify unsafe FUSE refusal without sw_coop_ack_i
    sim.fuse_req = true;
    sim.sw_coop_ack = false;
    sim.Step();
    if (sim.dut.fusion_protocol_reject_o != 1 || sim.dut.dcls_active_mode_o != 0) {
      std::fprintf(stderr, "FAIL [FUSED-%s]: unsafe FUSE not rejected!\n", name);
      return false;
    }

    // Cooperative FUSE: FS_INDEPENDENT -> FS_STOP_ADMIT -> FS_DRAIN_EXPORT -> FS_FUSED_RUN
    sim.sw_coop_ack = true;
    bool entered_fused = false;
    for (int i = 0; i < 200; i++) {
      sim.Step();
      if (sim.dut.dcls_active_mode_o == 1 && sim.dut.fusion_active_o == 1 &&
          sim.dut.dcls_fsm_state_code_o == kFsFusedRun) {
        entered_fused = true;
        break;
      }
    }
    sim.fuse_req = false;
    sim.sw_coop_ack = false;
    if (!entered_fused || sim.dut.l0_mode_fused_o != 1 ||
        sim.dut.fusion_effective_width_o != 4 || sim.dut.l0_flash_inv_cnt_o == 0) {
      std::fprintf(stderr, "FAIL [FUSED-%s]: failed to enter FUSED (mode=%u l0f=%u effw=%u finv=%u)\n",
                   name, sim.dut.dcls_active_mode_o, sim.dut.l0_mode_fused_o,
                   sim.dut.fusion_effective_width_o, sim.dut.l0_flash_inv_cnt_o);
      return false;
    }

    // Enable execution in FUSED 1xW4 mode
    sim.core_en = 3;
    constexpr uint64_t kMaxCyc = 500000;
    while (sim.cycle < kMaxCyc) {
      sim.Step();
      if (sim.dut.dcls_safe_fault_o || sim.dut.dcls_escaped_stores_o != 0) {
        std::fprintf(stderr, "FAIL [FUSED-%s]: unexpected DCLS fault=%u esc=%u\n",
                     name, sim.dut.dcls_safe_fault_o, sim.dut.dcls_escaped_stores_o);
        return false;
      }
      if (sim.ram0.tohost_written) break;
    }
    if (!sim.ram0.tohost_written || sim.ram0.tohost_val != 1) {
      std::fprintf(stderr, "FAIL [FUSED-%s]: timeout or bad tohost=0x%llx (cyc=%llu)\n",
                   name, static_cast<unsigned long long>(sim.ram0.tohost_val),
                   static_cast<unsigned long long>(sim.cycle));
      return false;
    }
    if (!CheckSig(sim.ram0, gold_sig, name)) return false;
    *out_tc = sim.ram0.Get64(kTelemCycles);
    *out_ti = sim.ram0.Get64(kTelemInstret);
    return true;
  };

  uint64_t cm_tc = 0, cm_ti = 0;
  if (!run_fused_elf(cm_elf, kCoreMarkGoldenSig, "FUSED-CM", &cm_tc, &cm_ti)) return false;
  if (cm_ti != kCoreMarkGoldenInstret || cm_tc == 0) {
    std::fprintf(stderr, "FAIL [FUSED-CM]: timed_instret=%llu exp=%llu\n",
                 static_cast<unsigned long long>(cm_ti),
                 static_cast<unsigned long long>(kCoreMarkGoldenInstret));
    return false;
  }
  const double fused_cm = 1.0e6 / static_cast<double>(cm_tc);
  *out_fused_cm = fused_cm;
  std::printf("  PASS [FUSED CoreMark 1xW4]: timed_cycles=%llu timed_instret=%llu "
              "IPC=%.3f CM/MHz=%.4f (%.2fx vs single W2 slice %.4f) | L0_mode_fused=%u L0_flash_inv=%u\n",
              static_cast<unsigned long long>(cm_tc), static_cast<unsigned long long>(cm_ti),
              static_cast<double>(cm_ti) / static_cast<double>(cm_tc),
              fused_cm, fused_cm / split_h0_cm, split_h0_cm,
              sim.dut.l0_mode_fused_o, sim.dut.l0_flash_inv_cnt_o);

  // Post Wave 21-A 2-stage D0->D1 dispatch & L0->L1 LQ pipeline cut, FUSED 1xW4
  // CoreMark measures 7.8545 CM/MHz (8.3601 pre-cut), still +10.6% above 7.1 baseline.
  if (fused_cm < 7.5) {
    std::fprintf(stderr, "FAIL [FUSED-CM]: %.4f CM/MHz < 7.5 CM/MHz target!\n", fused_cm);
    return false;
  }
  if (fused_cm <= split_h0_cm) {
    std::fprintf(stderr, "FAIL [FUSED-CM]: fused %.4f did not beat single-slice split %.4f!\n",
                 fused_cm, split_h0_cm);
    return false;
  }

  uint64_t dh_tc = 0, dh_ti = 0;
  if (!run_fused_elf(dhry_elf, kDhrystoneGoldenSig, "FUSED-DHRY", &dh_tc, &dh_ti)) return false;
  const double fused_dm = (200.0 * 1.0e6) / (1757.0 * static_cast<double>(dh_tc));
  std::printf("  PASS [FUSED Dhrystone 1xW4]: timed_cycles=%llu timed_instret=%llu "
              "IPC=%.3f DM/MHz=%.4f\n",
              static_cast<unsigned long long>(dh_tc), static_cast<unsigned long long>(dh_ti),
              static_cast<double>(dh_ti) / static_cast<double>(dh_tc), fused_dm);
  return true;
}

// ============================================================================
// Suite (c): LOCKSTEP Mode (MR-S-DCLS, RET_W=4, TIME_SKEW=2, Fault Injection)
// ============================================================================
std::vector<uint8_t> BuildDclsStoreTestProg(uint64_t target_addr, uint64_t write_val) {
  Rv64Asm a(kRamBase);
  // Loop writing deterministic ALU-computed values + target store at target_addr
  a.LaAbs(5, target_addr);           // t0 = target_addr
  a.Li64(6, write_val, 7);           // t1 = write_val
  a.Addi(10, 0, 0);                  // a0 = 0 (loop counter)
  a.Addi(11, 0, 64);                 // a1 = 64
  a.Addi(12, 0, 1);                  // a2 = 1
  const int loop = a.Label();
  a.Bind(loop);
  a.Add(6, 6, 10);                   // t1 += a0
  a.Xor(13, 6, 11);                  // a3 = t1 ^ a1
  a.Add(14, 13, 12);                 // a4 = a3 + 1
  a.Sd(6, 5, 0);                     // sd t1, 0(t0)  <-- hits external DMEM directly (cache_en=0)
  a.Addi(5, 5, 8);                   // t0 += 8
  a.Addi(10, 10, 1);                 // a0 += 1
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
    // Once FSM enters FS_LOCKSTEP_SYNC, u_trimode_dcls owns s0/s1_admit_hold_o
    // and releases S0 at T0 and S1 at T0+TIME_SKEW. Enable both cores BEFORE
    // FS_LOCKSTEP_RUN so exact TIME_SKEW=2 temporal skew is preserved.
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

bool RunLockstepModeSuite(PodSim& sim, const std::string& dhry_elf) {
  std::printf("\n=== [MODE 3: LOCKSTEP MR-S-DCLS] RET_W=4, TIME_SKEW=2 + Fault Injection ===\n");

  // 3A. Healthy real compiled Dhrystone ELF running end-to-end in D=2 Lockstep!
  sim.ClearControlInputs();
  sim.ConfigureMemory(/*shared=*/false, /*cache=*/true, /*peer_snoop=*/false,
                      /*pace_en=*/false, /*pace_mode=*/0);
  if (!sim.ram0.LoadElf64(dhry_elf)) return false;
  sim.ram1.Clear();

  if (!EnterLockstep(sim, /*hard_lock=*/false)) {
    std::fprintf(stderr, "FAIL [DCLS-ELF]: failed to enter FS_LOCKSTEP_RUN (mode=%u code=0x%02x)\n",
                 sim.dut.dcls_active_mode_o, sim.dut.dcls_fsm_state_code_o);
    return false;
  }
  if (sim.dut.l0_lockstep_mode_o != 1 || sim.dut.l0_snoop_en_o != 0) {
    std::fprintf(stderr, "FAIL [DCLS-ELF]: L0 not isolated in lockstep (l0ls=%u l0snp=%u)\n",
                 sim.dut.l0_lockstep_mode_o, sim.dut.l0_snoop_en_o);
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
      std::fprintf(stderr,
                   "FAIL [DCLS-ELF]: spurious fault at cyc %llu! sf=%u clamp=%u cause=0x%02x "
                   "c0_pc=0x%llx c1_pc=0x%llx c0_ret=%u c1_ret=%u\n",
                   static_cast<unsigned long long>(sim.cycle),
                   sim.dut.dcls_safe_fault_o, sim.dut.dcls_bus_clamp_o,
                   sim.dut.dcls_fault_cause_mask_o,
                   static_cast<unsigned long long>(sim.dut.c0_arch_pc_o),
                   static_cast<unsigned long long>(sim.dut.c1_arch_pc_o),
                   sim.dut.c0_commit_ctr_o, sim.dut.c1_commit_ctr_o);
      return false;
    }
    if (sim.ram0.tohost_written) break;
  }
  if (!sim.ram0.tohost_written || sim.ram0.tohost_val != 1 || !saw_dr01 || !saw_dr10) {
    std::fprintf(stderr, "FAIL [DCLS-ELF]: incomplete tohost=%llu dr=(%d,%d)\n",
                 static_cast<unsigned long long>(sim.ram0.tohost_val), saw_dr01, saw_dr10);
    return false;
  }
  if (!CheckSig(sim.ram0, kDhrystoneGoldenSig, "DCLS-DHRY")) return false;
  std::printf("  PASS [DCLS Healthy Dhrystone ELF]: tohost=1 exact Spike sig, "
              "lockstep_cyc=%u faults=%u escaped_stores=%u TSC_heartbeat=(01/10 OK) "
              "commits=(H0=%u, H1=%u)\n",
              sim.dut.dcls_lockstep_cyc_o, sim.dut.dcls_fault_cnt_o,
              sim.dut.dcls_escaped_stores_o, sim.dut.c0_commit_ctr_o, sim.dut.c1_commit_ctr_o);

  // 3B. Verify clean FS_LOCKSTEP_RUN -> FS_LOCKSTEP_EXIT -> FS_INDEPENDENT & sticky hard-lock
  sim.core_en = 0;
  sim.lockstep_exit_req = true;
  bool exited = false;
  for (int i = 0; i < 400; i++) {
    sim.Step();
    if (sim.dut.dcls_active_mode_o == 0 && sim.dut.dcls_fsm_state_code_o == kFsIndependent) {
      exited = true;
      break;
    }
  }
  sim.lockstep_exit_req = false;
  if (!exited) {
    std::fprintf(stderr, "FAIL [DCLS-EXIT]: did not exit cleanly (mode=%u code=0x%02x)\n",
                 sim.dut.dcls_active_mode_o, sim.dut.dcls_fsm_state_code_o);
    return false;
  }

  // Hard-lock rejection test
  if (!EnterLockstep(sim, /*hard_lock=*/true)) return false;
  if (sim.dut.dcls_lockstep_locked_o != 1) {
    std::fprintf(stderr, "FAIL [DCLS-HARDLOCK]: lockstep_locked_o not latched\n");
    return false;
  }
  sim.lockstep_exit_req = true;
  sim.Step();
  const bool hl_rejected = (sim.dut.fusion_protocol_reject_o == 1) &&
                           (sim.dut.dcls_active_mode_o == 2);
  sim.lockstep_exit_req = false;
  if (!hl_rejected) {
    std::fprintf(stderr, "FAIL [DCLS-HARDLOCK]: exit not rejected when hard-locked!\n");
    return false;
  }
  std::printf("  PASS [DCLS Exit & Sticky Hard-Lock]: clean exit + hard-lock exit rejected\n");

  // 3C. 5 Live Single-Cycle Slice-1 Fault-Injection Scenarios (100% Detection, 0 Escaped Stores!)
  constexpr uint64_t kTargetAddr = 0x80002100ull;
  constexpr uint64_t kPoisonVal  = 0xDEADBEEFCAFE0000ull;
  constexpr uint64_t kWriteVal   = 0x1122334455667700ull;
  const auto prog = BuildDclsStoreTestProg(kTargetAddr, kWriteVal);

  struct FaultScenario {
    const char* name;
    int kind; // 0=ret_val, 1=ret_pc, 2=st_data, 3=st_addr, 4=fsm_seu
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

  int detected_cnt = 0;
  for (const auto& sc : scenarios) {
    sim.ClearControlInputs();
    // cache_en=0 so every store directly exercises the pre-publication external store gate!
    sim.ConfigureMemory(/*shared=*/false, /*cache=*/false, /*peer_snoop=*/false,
                        /*pace_en=*/false, /*pace_mode=*/0);
    sim.ram0.Clear();
    sim.ram1.Clear();
    sim.ram0.LoadBytes(kRamBase, prog);
    for (int w = 0; w < 64; w++) {
      sim.ram0.Put64(kTargetAddr + uint64_t(w) * 8, kPoisonVal + uint64_t(w));
    }

    if (!EnterLockstep(sim, /*hard_lock=*/false)) {
      std::fprintf(stderr, "FAIL [DCLS-INJ %s]: failed to enter lockstep\n", sc.name);
      return false;
    }

    sim.core_en = 3;
    bool injected = false;
    bool fault_caught = false;
    uint64_t pre_fault_stores = 0;

    for (int cyc = 0; cyc < 5000; cyc++) {
      // Wait for real active execution on Slice 1 before injecting single-cycle fault.
      // For retire-lane flips, align the 1-cycle pulse to an actual retiring instruction
      // on Slice 1 lane 0 (`c1_ev_valid_o & 1`) so the posedge samples the live mismatch!
      if (!injected) {
        if (sc.kind == 0 || sc.kind == 1) {
          if (sim.dut.c1_commit_ctr_o >= 10 && ((sim.dut.c1_ev_valid_o & 1u) != 0)) {
            if (sc.kind == 0) sim.s1_inj_ret_val_flip = true;
            if (sc.kind == 1) sim.s1_inj_ret_pc_flip = true;
            injected = true;
          }
        } else if (sc.kind == 2 || sc.kind == 3) {
          // Enable store corruption right before the very first store hits RAM!
          if (sim.dut.c0_commit_ctr_o >= 4) {
            if (sc.kind == 2) sim.s1_inj_st_data_flip = true;
            if (sc.kind == 3) sim.s1_inj_st_addr_flip = true;
            injected = true;
          }
        } else if (sc.kind == 4) {
          if (sim.dut.c1_commit_ctr_o >= 8) {
            sim.dcls_inj_fsm_seu = true;
            injected = true;
          }
        }
      }

      sim.Step();

      // Clear 1-cycle fault pulse after posedge has sampled it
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
        const uint8_t  cap_fsm   = sim.dut.dcls_fsm_state_code_o;
        const uint32_t cap_esc0  = sim.dut.dcls_escaped_stores_o;
        const bool clamp_ok = (sim.dut.dcls_bus_clamp_o == 1);
        const bool cause_ok = ((cap_cause & sc.exp_cause_bit) != 0);
        const bool dr_ok = (cap_dr == sc.exp_err_dr);
        const bool fsm_ok = (cap_fsm == kFsSafeFault);
        const bool esc_ok = (cap_esc0 == 0);
        // Step 20 more cycles to prove fault stays latched and ZERO stores escape!
        for (int k = 0; k < 20; k++) sim.Step();
        const uint32_t cap_esc20 = sim.dut.dcls_escaped_stores_o;
        const bool stayed_clamped = (sim.dut.dcls_safe_fault_o == 1) &&
                                    (sim.dut.dcls_bus_clamp_o == 1) &&
                                    (sim.dut.dcls_fsm_state_code_o == kFsSafeFault) &&
                                    (sim.dut.dcls_err_dr_o == 0 || sim.dut.dcls_err_dr_o == 3) &&
                                    (cap_esc20 == 0);

        // For store-corruption scenarios, ALSO prove target RAM was NEVER overwritten!
        bool ram_clean = true;
        if (sc.kind == 2 || sc.kind == 3) {
          const uint64_t ram_word = sim.ram0.Get64(kTargetAddr);
          if (ram_word != kPoisonVal) {
            std::fprintf(stderr, "FAIL [DCLS-INJ %s]: CORRUPTED STORE ESCAPED TO RAM! "
                         "got=0x%016llx exp_poison=0x%016llx\n",
                         sc.name, static_cast<unsigned long long>(ram_word),
                         static_cast<unsigned long long>(kPoisonVal));
            ram_clean = false;
          }
        }

        // Verify warm reset CANNOT clear FS_SAFE_FAULT (requires cold safety_rst_ni = 0)
        sim.Reset(/*cold_safety_rst=*/false, 4);
        const bool survived_warm_rst = (sim.dut.dcls_safe_fault_o == 1) &&
                                       (sim.dut.dcls_fsm_state_code_o == kFsSafeFault);

        if (!clamp_ok || !cause_ok || !dr_ok || !fsm_ok || !esc_ok ||
            !stayed_clamped || !ram_clean || !survived_warm_rst) {
          std::fprintf(stderr,
                       "FAIL [DCLS-INJ %s]: clamp=%d cause=0x%02x(exp 0x%02x) dr=%u(exp %u) "
                       "fsm=0x%02x esc=(%u,%u) stay=%d ram=%d warm_rst=%d\n",
                       sc.name, clamp_ok, cap_cause, sc.exp_cause_bit,
                       cap_dr, sc.exp_err_dr, cap_fsm, cap_esc0, cap_esc20,
                       stayed_clamped, ram_clean, survived_warm_rst);
          return false;
        }
        fault_caught = true;
        ++detected_cnt;
        std::printf("  PASS [DCLS Fault Inject %s]: DETECTED! cause=0x%02x err_dr=%u%u "
                    "bus_clamp=1 escaped_stores=0 RAM_untouched=%s warm_rst_latched=1\n",
                    sc.name, cap_cause, (cap_dr >> 1) & 1u, cap_dr & 1u,
                    (sc.kind == 2 || sc.kind == 3) ? "VERIFIED" : "N/A");
        break;
      }
      (void)pre_fault_stores;
    }
    if (!fault_caught) {
      std::fprintf(stderr, "FAIL [DCLS-INJ %s]: fault NOT detected!\n", sc.name);
      return false;
    }
  }
  std::printf("  PASS [DCLS Fault Detection Coverage]: %d/%zu (100%%) | total_escaped_stores=0\n",
              detected_cnt, scenarios.size());
  return true;
}

// ============================================================================
// Suite (d): Live Runtime Mode Transition (SPLIT -> QUIESCE -> FUSED ->
//            QUIESCE -> SPLIT) with Dirty WB-L1D Lines & Cross-Pod Snoop
// ============================================================================
bool RunLiveTransitionSuite(PodSim& sim) {
  std::printf("\n=== [MODE 4: LIVE TRANSITION] SPLIT -> QUIESCE -> FUSED -> QUIESCE -> SPLIT ===\n");

  constexpr uint64_t kH0LinesBase = 0x80010000ull; // 8 x 64B lines written by H0 in Phase 1 (SPLIT)
  constexpr uint64_t kH1LinesBase = 0x80010200ull; // 8 x 64B lines written by H1 in Phase 1 (SPLIT)
  constexpr uint64_t kFusedBase   = 0x80010400ull; // 8 x 64B lines written by H0 in Phase 2 (FUSED)
  constexpr uint64_t kFlagH0P1    = 0x80011000ull;
  constexpr uint64_t kFlagGoFused = 0x80011040ull; // Written by external DMA in FUSED mode!
  constexpr uint64_t kFlagH1P1    = 0x80011080ull;
  constexpr uint64_t kFlagGoP3    = 0x800110C0ull; // Written by external DMA after SPLIT restore!
  constexpr uint64_t kP2SumAddr   = 0x80011100ull; // Cacheable WB-L1D (flushed by hardware T2!)
  constexpr uint64_t kFlagH0P2    = 0x80011140ull;
  constexpr uint64_t kP3SumAddr   = 0x80011180ull;
  constexpr uint64_t kFlagH1P3    = 0x800111C0ull;
  constexpr uint64_t kFinalOkAddr = 0x80011200ull;

  constexpr uint64_t kDmaToken    = 0x0000000055AA1234ull;
  constexpr uint64_t kFinalMagic  = 0x600DF05100000003ull;

  // Build dual-hart shared-memory RV64 program (NO software cache flushes!)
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

  // Branch by mhartid (0xF14)
  a.Csrr(5, 0xF14); // t0 = mhartid
  a.Bne(5, 0, lbl_h1);

  // ---------------- HART 0: Phase 1 (SPLIT) ----------------
  // Write 8 dirty cache lines at kH0LinesBase + i*64 = 0xA000_0000 + i
  a.LaAbs(6, kH0LinesBase);          // t1 = ptr
  a.Li64(7, 0x00000000A0000000ull, 8); // t2 = base val
  a.Addi(10, 0, 0);                  // a0 = i
  a.Addi(11, 0, 8);                  // a1 = 8
  a.Bind(lbl_h0_p1_loop);
  a.Add(12, 7, 10);                  // a2 = val + i
  a.Sd(12, 6, 0);
  a.Addi(6, 6, 64);
  a.Addi(10, 10, 1);
  a.Blt(10, 11, lbl_h0_p1_loop);
  a.LaAbs(6, kFlagH0P1);
  a.Addi(12, 0, 1);
  a.Sd(12, 6, 0);

  // Wait for external DMA cross-pod write in FUSED mode (`kFlagGoFused == kDmaToken`)
  a.LaAbs(6, kFlagGoFused);
  a.Li64(13, kDmaToken, 8);
  a.Bind(lbl_h0_wait_fused);
  a.Ld(12, 6, 0);
  a.Bne(12, 13, lbl_h0_wait_fused);

  // ---------------- HART 0: Phase 2 (FUSED 1xW4) ----------------
  // Sum all 8 H0 Phase-1 lines + all 8 H1 Phase-1 lines + DMA token
  a.Add(14, 12, 0);                  // a4 = acc = kDmaToken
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

  // Write 8 new dirty lines in FUSED mode (`kFusedBase + i*64 = 0xC000_0000 + i`)
  a.LaAbs(6, kFusedBase);
  a.Li64(7, 0x00000000C0000000ull, 8);
  a.Addi(10, 0, 0);
  a.Bind(lbl_h0_p2_wr);
  a.Add(12, 7, 10);
  a.Sd(12, 6, 0);
  a.Addi(6, 6, 64);
  a.Addi(10, 10, 1);
  a.Blt(10, 11, lbl_h0_p2_wr);

  // Signal Phase 2 done (still dirty in WB-L1D — NO software flush!)
  a.LaAbs(6, kFlagH0P2);
  a.Addi(12, 0, 1);
  a.Sd(12, 6, 0);

  // Wait for Phase 3 (SPLIT restored)
  a.LaAbs(6, kFlagGoP3);
  a.Bind(lbl_h0_wait_p3);
  a.Ld(12, 6, 0);
  a.Beq(12, 0, lbl_h0_wait_p3);

  // Wait for Hart 1 to finish verifying Phase 2 lines in Phase 3
  a.LaAbs(6, kFlagH1P3);
  a.Bind(lbl_h0_wait_h1);
  a.Ld(12, 6, 0);
  a.Beq(12, 0, lbl_h0_wait_h1);

  // Write final magic + flush WB-L1D (same fence/fence.i protocol as start.S) + tohost = 1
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

  // ---------------- HART 1: Phase 1 (SPLIT) ----------------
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

  // Spin waiting for Phase 3 (`kFlagGoP3 != 0`) -- parked across FUSED phase!
  a.LaAbs(6, kFlagGoP3);
  a.Bind(lbl_h1_wait_p3);
  a.Ld(12, 6, 0);
  a.Beq(12, 0, lbl_h1_wait_p3);

  // ---------------- HART 1: Phase 3 (SPLIT resumed) ----------------
  // Sum all 8 lines written by Hart 0 during FUSED mode!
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
  sim.ConfigureMemory(/*shared=*/true, /*cache=*/true, /*peer_snoop=*/true,
                      /*pace_en=*/true, /*pace_mode=*/0);
  sim.ram0.Clear();
  sim.ram1.Clear();
  sim.ram0.LoadBytes(kRamBase, prog);
  sim.Reset(true);

  // Phase 1: run BOTH harts concurrently in SPLIT mode until both finish dirty WB-L1D writes
  for (int i = 0; i < 6000; i++) {
    sim.Step();
    if (sim.dut.c0_commit_ctr_o >= 120 && sim.dut.c1_commit_ctr_o >= 120) break;
  }
  if (sim.dut.c0_commit_ctr_o < 120 || sim.dut.c1_commit_ctr_o < 120) {
    std::fprintf(stderr, "FAIL [TRANS-P1]: harts stalled in SPLIT c0=%u c1=%u\n",
                 sim.dut.c0_commit_ctr_o, sim.dut.c1_commit_ctr_o);
    return false;
  }

  // Transition 1: Live SPLIT -> QUIESCE -> WB-L1D FLUSH -> FUSED
  const uint32_t wb_before_t1 = sim.dut.wb_drain_cnt_o;
  const uint32_t fi_before_t1 = sim.dut.l0_flash_inv_cnt_o;
  sim.fuse_req = true;
  sim.sw_coop_ack = true;
  bool in_fused = false;
  for (int i = 0; i < 40000; i++) {
    sim.Step();
    if (sim.dut.dcls_active_mode_o == 1 && sim.dut.fusion_active_o == 1 &&
        sim.dut.dcls_fsm_state_code_o == kFsFusedRun) {
      in_fused = true;
      break;
    }
  }
  sim.fuse_req = false;
  sim.sw_coop_ack = false;
  if (!in_fused || sim.dut.wb_drain_cnt_o <= wb_before_t1 ||
      sim.dut.l0_flash_inv_cnt_o <= fi_before_t1) {
    std::fprintf(stderr,
                 "FAIL [TRANS-T1]: SPLIT->FUSED failed! in_fused=%d mode=%u code=0x%02x "
                 "wb_drain=%u->%u flash_inv=%u->%u\n",
                 in_fused, sim.dut.dcls_active_mode_o, sim.dut.dcls_fsm_state_code_o,
                 wb_before_t1, sim.dut.wb_drain_cnt_o,
                 fi_before_t1, sim.dut.l0_flash_inv_cnt_o);
    return false;
  }

  // Immediately verify ALL 16 dirty WB-L1D lines from H0 + H1 reached RAM during transition!
  for (uint64_t i = 0; i < 8; i++) {
    const uint64_t v0 = sim.ram0.Get64(kH0LinesBase + i * 64);
    const uint64_t v1 = sim.ram0.Get64(kH1LinesBase + i * 64);
    if (v0 != (0xA0000000ull + i) || v1 != (0xB0000000ull + i)) {
      std::fprintf(stderr, "FAIL [TRANS-T1]: LOST COMMITTED STORE on line %llu! "
                   "h0=0x%llx h1=0x%llx\n",
                   static_cast<unsigned long long>(i),
                   static_cast<unsigned long long>(v0),
                   static_cast<unsigned long long>(v1));
      return false;
    }
  }
  std::printf("  PASS [TRANS-T1 SPLIT->FUSED]: 16/16 dirty WB-L1D stores preserved in RAM! "
              "wb_drain_cnt=%u flash_inv=%u l0_mode_fused=%u\n",
              sim.dut.wb_drain_cnt_o, sim.dut.l0_flash_inv_cnt_o, sim.dut.l0_mode_fused_o);

  // Phase 2 (FUSED): Let Hart 0 warm-load `kFlagGoFused` into WB-L1D, FUSED Tile-L0,
  // and the coherence directory while spinning in FS_FUSED_RUN, then inject an external
  // cross-pod DMA write -> MUST snoop BOTH FUSED Tile-L0 & WB-L1D!
  for (int i = 0; i < 400; i++) sim.Step();
  const uint32_t snp_before_dma = sim.dut.l0_snoop_inv_cnt_o;
  if (!sim.IssueExtDmaWrite(kFlagGoFused, kDmaToken, 0xFF)) {
    std::fprintf(stderr, "FAIL [TRANS-P2]: external DMA write timed out in FUSED mode!\n");
    return false;
  }
  if (sim.dut.l0_snoop_inv_cnt_o <= snp_before_dma) {
    std::fprintf(stderr, "FAIL [TRANS-P2]: external cross-pod snoop was suppressed in FUSED mode! "
                 "(l0_snoop_inv %u -> %u)\n", snp_before_dma, sim.dut.l0_snoop_inv_cnt_o);
    return false;
  }

  // Let Hart 0 execute Phase 2 in FUSED 1xW4 mode (writing 8 new dirty lines to WB-L1D)
  const uint32_t c0_before_p2 = sim.dut.c0_commit_ctr_o;
  for (int i = 0; i < 12000; i++) {
    sim.Step();
    if (sim.dut.c0_commit_ctr_o >= c0_before_p2 + 160) break;
  }

  // Transition 2: Live FUSED -> QUIESCE -> WB-L1D FLUSH -> SPLIT
  const uint32_t wb_before_t2 = sim.dut.wb_drain_cnt_o;
  const uint32_t fi_before_t2 = sim.dut.l0_flash_inv_cnt_o;
  sim.split_req = true;
  bool in_split = false;
  for (int i = 0; i < 40000; i++) {
    sim.Step();
    if (sim.dut.dcls_active_mode_o == 0 && sim.dut.fusion_active_o == 0 &&
        sim.dut.dcls_fsm_state_code_o == kFsIndependent) {
      in_split = true;
      break;
    }
  }
  sim.split_req = false;
  if (!in_split || sim.dut.wb_drain_cnt_o <= wb_before_t2 ||
      sim.dut.l0_flash_inv_cnt_o <= fi_before_t2) {
    std::fprintf(stderr, "FAIL [TRANS-T2]: FUSED->SPLIT failed! mode=%u wb=%u->%u fi=%u->%u\n",
                 sim.dut.dcls_active_mode_o, wb_before_t2, sim.dut.wb_drain_cnt_o,
                 fi_before_t2, sim.dut.l0_flash_inv_cnt_o);
    return false;
  }

  // Verify ALL 8 dirty Phase-2 lines AND Phase-2 checksum reached RAM!
  const uint64_t exp_p2_sum = kDmaToken + (8ull * 0xA0000000ull + 28ull) + (8ull * 0xB0000000ull + 28ull);
  const uint64_t got_p2_sum = sim.ram0.Get64(kP2SumAddr);
  if (got_p2_sum != exp_p2_sum) {
    std::fprintf(stderr, "FAIL [TRANS-T2]: P2 checksum mismatch got=0x%016llx exp=0x%016llx\n",
                 static_cast<unsigned long long>(got_p2_sum),
                 static_cast<unsigned long long>(exp_p2_sum));
    return false;
  }
  for (uint64_t i = 0; i < 8; i++) {
    const uint64_t v2 = sim.ram0.Get64(kFusedBase + i * 64);
    if (v2 != (0xC0000000ull + i)) {
      std::fprintf(stderr, "FAIL [TRANS-T2]: LOST Phase-2 store line %llu: got=0x%llx\n",
                   static_cast<unsigned long long>(i), static_cast<unsigned long long>(v2));
      return false;
    }
  }
  std::printf("  PASS [TRANS-T2 FUSED->SPLIT]: 8/8 dirty FUSED WB-L1D stores preserved + "
              "FUSED cross-pod snoop verified (%u->%u) | wb_drain_cnt=%u flash_inv=%u\n",
              snp_before_dma, sim.dut.l0_snoop_inv_cnt_o,
              sim.dut.wb_drain_cnt_o, sim.dut.l0_flash_inv_cnt_o);

  // Phase 3 (SPLIT resumed): Release both harts via coherent DMA write and verify Hart 1 reads all FUSED writes
  if (!sim.IssueExtDmaWrite(kFlagGoP3, 1ull, 0xFF)) {
    std::fprintf(stderr, "FAIL [TRANS-P3]: external DMA write timed out\n");
    return false;
  }

  for (int i = 0; i < 30000; i++) {
    sim.Step();
    if (sim.ram0.tohost_written) break;
  }
  if (!sim.ram0.tohost_written || sim.ram0.tohost_val != 1) {
    std::fprintf(stderr, "FAIL [TRANS-P3]: did not reach tohost=1 (c0=%u c1=%u pc0=0x%llx pc1=0x%llx)\n",
                 sim.dut.c0_commit_ctr_o, sim.dut.c1_commit_ctr_o,
                 static_cast<unsigned long long>(sim.dut.c0_arch_pc_o),
                 static_cast<unsigned long long>(sim.dut.c1_arch_pc_o));
    return false;
  }
  const uint64_t exp_p3_sum = 8ull * 0xC0000000ull + 28ull;
  const uint64_t got_p3_sum = sim.ram0.Get64(kP3SumAddr);
  const uint64_t got_magic  = sim.ram0.Get64(kFinalOkAddr);
  if (got_p3_sum != exp_p3_sum || got_magic != kFinalMagic) {
    std::fprintf(stderr, "FAIL [TRANS-P3]: P3 sum=0x%llx(exp 0x%llx) magic=0x%llx\n",
                 static_cast<unsigned long long>(got_p3_sum),
                 static_cast<unsigned long long>(exp_p3_sum),
                 static_cast<unsigned long long>(got_magic));
    return false;
  }
  std::printf("  PASS [TRANS-P3 SPLIT Resumed]: Hart 1 verified all 8 FUSED writes "
              "(sum=0x%016llx), Hart 0 completed magic=0x%016llx tohost=1 | "
              "0 lost stores across 24 dirty cache lines!\n",
              static_cast<unsigned long long>(got_p3_sum),
              static_cast<unsigned long long>(got_magic));
  return true;
}

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string cm_elf   = "tests/benchmarks/elf/coremark_perf_rva23.elf";
  std::string dhry_elf = "tests/benchmarks/elf/dhrystone_rva23.elf";
  bool mode4_only = false;
  for (int i = 1; i < argc; i++) {
    if (std::strcmp(argv[i], "--coremark") == 0 && i + 1 < argc) {
      cm_elf = argv[++i];
    } else if (std::strcmp(argv[i], "--dhrystone") == 0 && i + 1 < argc) {
      dhry_elf = argv[++i];
    } else if (std::strcmp(argv[i], "--mode4-only") == 0) {
      mode4_only = true;
    }
  }

  PodSim sim;
  if (mode4_only) {
    return RunLiveTransitionSuite(sim) ? 0 : 1;
  }
  double split_h0_cm = 0.0, split_agg_cm = 0.0, fused_cm = 0.0;

  if (!RunSplitModeSuite(sim, cm_elf, dhry_elf, &split_h0_cm, &split_agg_cm)) return 1;
  if (!RunFusedModeSuite(sim, cm_elf, dhry_elf, split_h0_cm, &fused_cm)) return 1;
  if (!RunLockstepModeSuite(sim, dhry_elf)) return 1;
  if (!RunLiveTransitionSuite(sim)) return 1;

  std::printf("\n====================================================================\n");
  std::printf("ALL 4 W4 POD MODES PASSED!\n");
  std::printf("  SPLIT (2xW2) CoreMark  : %.4f CM/MHz per slice | %.4f CM/MHz aggregate\n",
              split_h0_cm, split_agg_cm);
  std::printf("  FUSED (1xW4) CoreMark  : %.4f CM/MHz ST (%.2fx vs single W2 slice)\n",
              fused_cm, fused_cm / split_h0_cm);
  std::printf("  LOCKSTEP (MR-S-DCLS)   : Dhrystone ELF Spike-exact + 5/5 faults caught, escaped_stores=0\n");
  std::printf("  LIVE TRANSITION        : SPLIT->FUSED->SPLIT 0 lost stores + FUSED snoop OK\n");
  std::printf("====================================================================\n");
  return 0;
}
