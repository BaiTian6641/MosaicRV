// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w27_273a_w8pod_l2_shootout.cpp
//
// Wave 27 Phase 27.3 Track 27.3A:
//   1. Apples-to-Apples Shared-L2 Dual-Task Shootout:
//        - 2x Standalone W4 (`W4_STD_PROD`, I64/D64, TRUE_DONOR_POD_EN=0)
//        - W8 Pod SPLIT (2 harts concurrent, `W8_POD_F2`, I32/D32 + Pod L0)
//        - W8 Pod FUSED (1-hart baseline + phase-switch validation)
//        - WCB Sensitivity (`W27_CORE_WCB_EN=1` on both 2x W4 and W8 Pod SPLIT)
//      All placed behind the EXACT SAME real synthesizable RTL shared L2
//      (`Vmosaic_l2_coh_dir`: 256 KiB = 4 banks x 256 sets x 4 ways x 64B,
//       bijective XOR bank hash, MoXOR + ECC) + single shared 64-bit 8-beat
//      outer AXI4 DRAM channel (`--dram-latency 18|40`).
//   2. Controlled Minimal Remote-ALU Steer A/B (`W27_POD_REMOTE_ALU_EN=0 vs 1`)
//      with exact mcycle-edge timed-window remote-work telemetry.
//
// Compile-time target macros:
//   - `-DSHOOT_TARGET_W8_POD`  : `Vw8_pod_top` (`W8_POD_F2`)
//   - `-DSHOOT_TARGET_W4_DUAL` : `Vw4_pod_top` (`W4_STD_PROD`, 2x standalone W4)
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
#include <iomanip>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#include "Vmosaic_l2_coh_dir.h"
#include "mosaic_timed_window.hpp"

#if defined(SHOOT_TARGET_W8_POD)
#include "Vw8_pod_top.h"
#include "Vw8_pod_top___024root.h"
using CoreDut = Vw8_pod_top;
#define POD_SYM(dut, s) (dut).rootp->w8_pod_top__DOT__u_pod_core__DOT__i_pod__DOT__##s
#define TARGET_NAME "W8_POD"
#else
#include "Vw4_pod_top.h"
#include "Vw4_pod_top___024root.h"
using CoreDut = Vw4_pod_top;
#define POD_SYM(dut, s) (dut).rootp->w4_pod_top__DOT__i_pod__DOT__##s
#define TARGET_NAME "W4_DUAL"
#endif

#define C0_SYM(dut, s) POD_SYM(dut, u_c0__DOT__##s)
#define C1_SYM(dut, s) POD_SYM(dut, u_c1__DOT__##s)

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint64_t kRamBase      = 0x80000000ull;
constexpr uint64_t kRamSize      = 0x00200000ull; // 2 MiB per hart
constexpr uint64_t kHart1Offset  = 0x00401000ull; // +4 MiB + 4 KiB page-aligned (distinct PPNs, rotated bank)
constexpr uint64_t kSigAddr      = 0x80000400ull;
constexpr uint64_t kToHostAddr   = 0x80001000ull;
constexpr uint64_t kTelemCycles  = 0x800010D8ull;
constexpr uint64_t kTelemInstret = 0x800010E0ull;
constexpr uint8_t  kFsFusedRun   = 0x1Eu;

// TileLink 1.8.1 opcodes matching mosaic_l2_bank.sv
constexpr uint8_t kTlOpAPutFull    = 0;
constexpr uint8_t kTlOpAPutPartial = 1;
constexpr uint8_t kTlOpAGet        = 4;
constexpr uint8_t kTlOpCProbeAck   = 4;
constexpr uint8_t kTlOpCRelData    = 7;
constexpr uint8_t kTlOpDAccessAck  = 0;
constexpr uint8_t kTlOpDAccessData = 1;
constexpr uint8_t kTlOpDRelAck     = 6;

constexpr std::array<uint64_t, 4> kCoreMarkGoldenSig = {
    0x434f524500000000ull, 0xe9f5e7141fd78e3aull,
    0x0000e71400000001ull, 0x434f52454d41524bull,
};
constexpr std::array<uint64_t, 4> kDhrystoneGoldenSig = {
    0x4448525900170000ull, 0x6b705f33111484ffull,
    0x000000c800000017ull, 0x4448525953544f4eull,
};
constexpr std::array<uint64_t, 4> kFpVecGoldenSig = {
    0x4650564300050000ull, 0x79706656cbb33240ull,
    0x000000050000001full, 0x46505645434f4b31ull,
};
constexpr std::array<uint64_t, 4> kGeneralStressGoldenSig = {
    0x4753545200060000ull, 0x9fc449154f6db2e6ull,
    0x000000060000003full, 0x47454e5354524553ull,
};

// ============================================================================
// Bit-slice helpers for Verilator VlWide<N>
// ============================================================================
template <std::size_t N>
inline uint64_t GetWideBits(const VlWide<N>& w, unsigned bit_off, unsigned width) {
  uint64_t res = 0;
  unsigned done = 0;
  while (done < width) {
    const unsigned pos = bit_off + done;
    const unsigned wi  = pos >> 5;
    const unsigned bo  = pos & 31u;
    const unsigned take = std::min(width - done, 32u - bo);
    const uint64_t mask = (take == 32u) ? 0xFFFFFFFFull : ((1ull << take) - 1ull);
    const uint64_t chunk = (static_cast<uint64_t>(w[wi]) >> bo) & mask;
    res |= (chunk << done);
    done += take;
  }
  return res;
}

template <std::size_t N>
inline void SetWideBits(VlWide<N>& w, unsigned bit_off, unsigned width, uint64_t val) {
  unsigned done = 0;
  while (done < width) {
    const unsigned pos = bit_off + done;
    const unsigned wi  = pos >> 5;
    const unsigned bo  = pos & 31u;
    const unsigned take = std::min(width - done, 32u - bo);
    const uint32_t mask = (take == 32u) ? 0xFFFFFFFFu : ((1u << take) - 1u);
    const uint32_t chunk = static_cast<uint32_t>((val >> done) & mask);
    w[wi] = (w[wi] & ~(mask << bo)) | (chunk << bo);
    done += take;
  }
}

// Bijective XOR bank hash matching mosaic_l2_coh_dir.sv (NUM_BANKS=4)
inline unsigned XorBankHash4(uint64_t pa) {
  const unsigned b0 = ((pa >> 6) ^ (pa >> 12) ^ (pa >> 18)) & 1u;
  const unsigned b1 = ((pa >> 7) ^ (pa >> 13) ^ (pa >> 19)) & 1u;
  return b0 | (b1 << 1);
}

// ============================================================================
// Benchmark ELF management & ILP4 auto-builder (Spike-verified)
// ============================================================================
struct BenchSpec {
  std::string name;
  std::string elf_path;
  std::array<uint64_t, 4> golden_sig{};
};

bool BuildIlp4(const std::string& work_dir, BenchSpec* out) {
  const std::string c_path   = work_dir + "/ilp4_matvec_rva23.c";
  const std::string elf_path = work_dir + "/ilp4_matvec_rva23.elf";
  const std::string sig_path = work_dir + "/ilp4_matvec_rva23.spike.sig";
  static const char* kSrc = R"C(// SPDX-License-Identifier: Apache-2.0
#include "bench_mmap.h"
#include <stdint.h>

volatile unsigned long mosaic_bench_status = 0;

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
      const int sb = (i & 3) * 16;
      int64_t c_ev = g_conflict_lut[0][sb] + g_conflict_lut[1][sb] +
                     g_conflict_lut[2][sb] + g_conflict_lut[3][sb] +
                     g_conflict_lut[4][sb];
      int64_t c_od = g_conflict_lut[0][sb + 8] + g_conflict_lut[1][sb + 8] +
                     g_conflict_lut[2][sb + 8] + g_conflict_lut[3][sb + 8] +
                     g_conflict_lut[4][sb + 8];
      int64_t s = (a0 + a1) + (a2 + a3) + (c_ev ^ c_od);
      g_out[i] = s;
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
  for (int i = 0; i < 32; ++i) h = bench_fnv1a_update(h, (uint64_t)g_out[i]);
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
  sig[3] = 0x494c50344d564543ULL;
  return 0;
}
)C";

  std::ifstream chk_elf(elf_path), chk_sig(sig_path);
  if (!chk_elf.good() || !chk_sig.good()) {
    std::ofstream ofs(c_path);
    if (!ofs.is_open()) return false;
    ofs << kSrc;
    ofs.close();
    const std::string gcc_cmd =
        "/opt/homebrew/bin/riscv64-elf-gcc -O2 "
        "-march=rv64imac_zicsr_zifencei_zba_zbb_zbs_zicond_zcb -mabi=lp64 "
        "-mcmodel=medany -mno-relax -ffreestanding -fno-builtin -nostdlib "
        "-Wl,--gc-sections -Wl,--build-id=none "
        "-Itests/benchmarks/port -Ttests/benchmarks/port/bench.ld "
        "tests/benchmarks/port/start.S \"" + c_path + "\" -o \"" + elf_path + "\"";
    if (std::system(gcc_cmd.c_str()) != 0) return false;
    const std::string spike_cmd =
        "/Users/flare/mosaic-ref/install/bin/spike "
        "--isa=rv64gc_zicntr_zba_zbb_zbs_zicond_zcb "
        "--pc=0x80000000 -m0x80000000:0x200000 "
        "\"+signature=" + sig_path + "\" +signature-granularity=8 \"" + elf_path + "\"";
    if (std::system(spike_cmd.c_str()) != 0) return false;
  }
  std::ifstream sifs(sig_path);
  if (!sifs.is_open()) return false;
  std::array<uint64_t, 4> gold{};
  for (size_t i = 0; i < 4; ++i) {
    std::string line;
    if (!std::getline(sifs, line)) return false;
    gold[i] = std::strtoull(line.c_str(), nullptr, 16);
  }
  out->name       = "ilp4_matvec_rva23";
  out->elf_path   = elf_path;
  out->golden_sig = gold;
  return true;
}

bool ResolveBench(const std::string& token, const std::string& work_dir, BenchSpec* out) {
  if (token == "coremark" || token == "coremark_perf_rva23") {
    out->name = "coremark_perf_rva23";
    out->elf_path = "tests/benchmarks/elf/coremark_perf_rva23.elf";
    out->golden_sig = kCoreMarkGoldenSig;
    return true;
  }
  if (token == "dhrystone" || token == "dhrystone_rva23") {
    out->name = "dhrystone_rva23";
    out->elf_path = "tests/benchmarks/elf/dhrystone_rva23.elf";
    out->golden_sig = kDhrystoneGoldenSig;
    return true;
  }
  if (token == "ilp4" || token == "ilp4_matvec_rva23") {
    return BuildIlp4(work_dir, out);
  }
  if (token == "fp_vec" || token == "fp_vec_bench_rv64gcv") {
    out->name = "fp_vec_bench_rv64gcv";
    out->elf_path = "tests/benchmarks/elf/fp_vec_bench_rv64gcv.elf";
    out->golden_sig = kFpVecGoldenSig;
    return true;
  }
  if (token == "general_stress" || token == "general_stress_rv64gcv") {
    out->name = "general_stress_rv64gcv";
    out->elf_path = "tests/benchmarks/elf/general_stress_rv64gcv.elf";
    out->golden_sig = kGeneralStressGoldenSig;
    return true;
  }
  std::fprintf(stderr, "Unknown benchmark token: %s\n", token.c_str());
  return false;
}

// ============================================================================
// FlatRam (1 region per hart, either standalone or backing SharedOuterDram)
// ============================================================================
struct FlatRam {
  uint64_t base = kRamBase;
  std::vector<uint8_t> mem;
  bool tohost_written = false;
  uint64_t tohost_val = 0;
  uint64_t tohost_cycle = 0;

  explicit FlatRam(uint64_t b = kRamBase, uint64_t sz = kRamSize)
      : base(b), mem(sz, 0) {}

  void Clear() {
    std::fill(mem.begin(), mem.end(), 0);
    tohost_written = false;
    tohost_val = 0;
    tohost_cycle = 0;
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
    for (int i = 0; i < 8; ++i) v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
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
    for (unsigned i = 0; i < nbytes; ++i) v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
    return v;
  }

  bool Write64Strobe(uint64_t addr, uint64_t data, uint8_t strb, uint64_t cur_cyc) {
    const uint64_t aligned = addr & ~7ull;
    if (!InRange(aligned, 8)) return false;
    const size_t off = static_cast<size_t>(aligned - base);
    for (int i = 0; i < 8; ++i) {
      if ((strb >> i) & 1u) mem[off + i] = static_cast<uint8_t>((data >> (8 * i)) & 0xFFu);
    }
    const uint64_t local_addr = aligned - base + kRamBase;
    if (local_addr == kToHostAddr && (strb & 0x01u) && (data != 0) && !tohost_written) {
      tohost_written = true;
      tohost_val = data;
      tohost_cycle = cur_cyc;
    }
    return true;
  }

  uint64_t Get64Local(uint64_t local_addr) const {
    bool f = false;
    return Read64Aligned(base + (local_addr - kRamBase), &f);
  }

  bool LoadElf64(const std::string& path) {
    std::ifstream ifs(path, std::ios::binary | std::ios::ate);
    if (!ifs.is_open()) {
      std::fprintf(stderr, "FAIL [ELF]: cannot open %s\n", path.c_str());
      return false;
    }
    const std::streamsize fsize = ifs.tellg();
    if (fsize < 64) return false;
    std::vector<uint8_t> buf(static_cast<size_t>(fsize));
    ifs.seekg(0, std::ios::beg);
    if (!ifs.read(reinterpret_cast<char*>(buf.data()), fsize)) return false;
    if (buf[0] != 0x7Fu || buf[1] != 'E' || buf[2] != 'L' || buf[3] != 'F' ||
        buf[4] != 2u || buf[5] != 1u) return false;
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
    for (uint16_t i = 0; i < e_phnum; ++i) {
      const size_t ph = static_cast<size_t>(e_phoff + uint64_t(i) * e_phentsize);
      if (ph + 56 > buf.size()) return false;
      if (rd32(ph) != 1u) continue;
      const uint64_t p_offset = rd64(ph + 8);
      const uint64_t p_vaddr  = rd64(ph + 16);
      const uint64_t p_paddr  = rd64(ph + 24);
      const uint64_t p_filesz = rd64(ph + 32);
      const uint64_t p_memsz  = rd64(ph + 40);
      const uint64_t local_addr =
          (p_paddr >= kRamBase && p_paddr < kRamBase + mem.size()) ? p_paddr : p_vaddr;
      if (local_addr < kRamBase || (local_addr - kRamBase) + p_memsz > mem.size()) return false;
      const size_t dst_off = static_cast<size_t>(local_addr - kRamBase);
      if (p_filesz > 0) {
        if (p_offset + p_filesz > buf.size()) return false;
        std::memcpy(mem.data() + dst_off, buf.data() + p_offset, static_cast<size_t>(p_filesz));
      }
    }
    return true;
  }
};

// ============================================================================
// Private-RAM BusQueue (bit-exact replica of Astra / Wave 26 / Track 27.2B)
// ============================================================================
struct PrivBusRsp {
  uint64_t rdata = 0;
  bool fault = false;
  uint32_t id = 0;
  uint32_t epoch = 0;
  uint32_t len = 4;
};

struct PrivBusQueue {
  struct Pending { PrivBusRsp rsp; int left = 0; };
  FlatRam* ram = nullptr;
  int latency = 1;
  uint64_t rd_txns = 0;
  uint64_t wr_txns = 0;
  std::deque<Pending> inflight;
  std::deque<PrivBusRsp> ready;

  void Reset(int lat) {
    inflight.clear(); ready.clear();
    latency = lat; rd_txns = 0; wr_txns = 0;
  }
  bool HasRsp() const { return !ready.empty(); }
  const PrivBusRsp& Front() const { return ready.front(); }
  void Pop() { ready.pop_front(); }

  void AcceptInst(uint64_t addr, unsigned size, uint32_t id, uint32_t epoch) {
    PrivBusRsp r;
    r.id = id; r.epoch = epoch;
    r.rdata = ram->ReadSized(addr, size, &r.fault);
    r.len = ((r.rdata & 3u) == 3u) ? 4u : 2u;
    inflight.push_back({r, latency});
    ++rd_txns;
  }
  void AcceptData(bool we, uint64_t addr, uint64_t wdata, uint8_t wstrb, uint64_t cyc) {
    PrivBusRsp r;
    if (!we) {
      r.rdata = ram->Read64Aligned(addr, &r.fault);
      ++rd_txns;
    } else {
      r.fault = !ram->Write64Strobe(addr, wdata, wstrb, cyc);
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

// ============================================================================
// Real RTL Shared MoXOR-L2 (Vmosaic_l2_coh_dir, 256 KiB, 4 banks x 256s x 4w)
// + Single Shared 64-bit 8-Beat Outer AXI4 DRAM Controller
// ============================================================================
struct SharedL2Subsys {
  static constexpr unsigned kNumBanks   = 4;
  static constexpr unsigned kNumMasters = 2;

  Vmosaic_l2_coh_dir l2;
  FlatRam* rams[2] = {nullptr, nullptr};
  uint64_t hart_off[2] = {0ull, kHart1Offset};
  int dram_latency = 18;

  // Single shared 64-bit outer AXI4 DRAM read & write channels (shared across all 4 L2 banks!)
  bool     rd_active = false;
  unsigned rd_bank   = 0;
  unsigned rd_rr     = 0;
  int      rd_wait   = 0;
  uint64_t rd_addr   = 0;
  uint8_t  rd_len    = 7;
  uint8_t  rd_burst  = 2;
  uint8_t  rd_beat   = 0;

  bool     wr_aw_got = false;
  bool     wr_b_pend = false;
  unsigned wr_bank   = 0;
  unsigned wr_rr     = 0;
  int      wr_wait   = 0;
  uint64_t wr_addr   = 0;
  uint8_t  wr_burst  = 1;
  uint8_t  wr_beat   = 0;

  // Shared L2 / DRAM telemetry
  uint64_t dram_rd_bursts        = 0;
  uint64_t dram_wr_bursts        = 0;
  uint64_t dram_rd_busy_cyc      = 0;
  uint64_t dram_wr_busy_cyc      = 0;
  uint64_t dram_rd_queue_wait    = 0;
  uint64_t dram_wr_queue_wait    = 0;
  uint64_t l2_bank_conflict_cyc  = 0;
  uint64_t l2_tl_a_stall_cyc[2]  = {0, 0};

  // Per-hart L1->L2 non-blocking line-burst adapter
  struct L2Txn {
    uint64_t seq = 0;
    uint8_t  tl_src = 0;
    uint8_t  opcode = 0;   // kTlOpAGet, kTlOpAPutFull, kTlOpAPutPartial, kTlOpCRelData
    bool     is_c_chan = false;
    bool     is_imem = false;
    uint64_t line_pa = 0;
    uint64_t req_pa = 0;
    uint8_t  wstrb = 0xFF;
    uint64_t wdata = 0;
    std::array<uint64_t, 8> line_data{};
    bool     sent = false;
    bool     done = false;
    bool     fault = false;
    uint64_t issue_cyc = 0;
    uint64_t done_cyc = 0;
    uint64_t wait_wr_seq = 0; // RAW/WAW hazard barrier on same line_pa
    uint8_t  beat_mask = 0;
    uint8_t  attached_beats = 0;
  };

  struct CoreBeatEntry {
    bool     is_imem = false;
    bool     is_write = false;
    uint64_t addr = 0;
    unsigned size = 3;
    uint32_t id = 0;
    uint32_t epoch = 0;
    bool     immediate = false;
    uint64_t ready_cyc = 0;
    bool     fault = false;
    uint64_t rdata = 0;
    uint64_t txn_seq = 0;
    uint64_t accept_cyc = 0;
  };

  struct DirtyWbBuf {
    bool     active = false;
    uint64_t line_pa = 0;
    uint8_t  beat_mask = 0;
    uint64_t last_upd_cyc = 0;
    std::array<uint64_t, 8> words{};
  };

  struct ProbeReply {
    uint8_t  src = 0;
    uint8_t  size = 6;
    uint64_t addr = 0;
  };

  struct HartPort {
    std::deque<CoreBeatEntry> im_fifo;
    std::deque<CoreBeatEntry> dm_fifo;
    std::deque<L2Txn>         txns;
    std::deque<ProbeReply>    probe_q;
    DirtyWbBuf                wb_buf;
    uint64_t                  next_seq = 1;
    uint16_t                  used_src_mask = 0;
    uint64_t                  open_im_burst_seq = 0;
    uint64_t                  open_dm_burst_seq = 0;

    // Per-hart L1->L2 traffic & latency stats
    uint64_t im_line_fetches = 0;
    uint64_t dm_line_fetches = 0;
    uint64_t dm_dirty_wbs    = 0;
    uint64_t dm_uncached_ops = 0;
    uint64_t dm_line_lat_sum = 0;
    uint64_t dm_line_lat_cnt = 0;
    std::vector<uint32_t> dm_line_lats;

    void Reset() {
      im_fifo.clear(); dm_fifo.clear(); txns.clear(); probe_q.clear();
      wb_buf = DirtyWbBuf{};
      next_seq = 1; used_src_mask = 0;
      open_im_burst_seq = 0; open_dm_burst_seq = 0;
      im_line_fetches = dm_line_fetches = dm_dirty_wbs = dm_uncached_ops = 0;
      dm_line_lat_sum = dm_line_lat_cnt = 0;
      dm_line_lats.clear();
    }

    int AllocSrc() {
      for (int s = 0; s < 16; ++s) {
        if (!((used_src_mask >> s) & 1u)) {
          used_src_mask |= static_cast<uint16_t>(1u << s);
          return s;
        }
      }
      return -1;
    }
    void FreeSrc(uint8_t s) {
      used_src_mask &= static_cast<uint16_t>(~(1u << (s & 15u)));
    }

    L2Txn* FindTxn(uint64_t seq) {
      for (auto& t : txns) if (t.seq == seq) return &t;
      return nullptr;
    }

    uint64_t LatestWriteSeq(uint64_t line_pa) const {
      uint64_t best = 0;
      for (const auto& t : txns) {
        if (!t.done && t.line_pa == line_pa &&
            (t.opcode == kTlOpAPutFull || t.opcode == kTlOpAPutPartial || t.opcode == kTlOpCRelData)) {
          best = std::max(best, t.seq);
        }
      }
      return best;
    }

    bool IsTxnDone(uint64_t seq) const {
      if (seq == 0) return true;
      for (const auto& t : txns) if (t.seq == seq) return t.done;
      return true;
    }

    void FlushWbBuf(uint64_t cur_cyc) {
      if (!wb_buf.active) return;
      for (unsigned w = 0; w < 8; ++w) {
        if ((wb_buf.beat_mask >> w) & 1u) {
          L2Txn t;
          t.seq       = next_seq++;
          t.opcode    = kTlOpAPutFull;
          t.is_c_chan = false;
          t.line_pa   = wb_buf.line_pa;
          t.req_pa    = wb_buf.line_pa + static_cast<uint64_t>(w) * 8ull;
          t.wstrb     = 0xFFu;
          t.wdata     = wb_buf.words[w];
          t.issue_cyc = cur_cyc;
          t.wait_wr_seq = LatestWriteSeq(t.line_pa);
          txns.push_back(t);
          ++dm_uncached_ops;
        }
      }
      wb_buf = DirtyWbBuf{};
    }

    void GarbageCollectTxns() {
      // Remove completed txns no longer referenced by any FIFO entry or active burst
      while (!txns.empty() && txns.front().done) {
        const uint64_t s = txns.front().seq;
        if (s == open_im_burst_seq || s == open_dm_burst_seq) break;
        bool ref = false;
        for (const auto& e : im_fifo) if (!e.immediate && e.txn_seq == s) { ref = true; break; }
        if (!ref) {
          for (const auto& e : dm_fifo) if (!e.immediate && e.txn_seq == s) { ref = true; break; }
        }
        if (ref) break;
        txns.pop_front();
      }
    }
  };

  HartPort hp[2];

  // Translate L2 PA back to owning FlatRam
  uint64_t DramRead64(uint64_t pa, bool* fault) const {
    for (int h = 0; h < 2; ++h) {
      if (rams[h] && rams[h]->InRange(pa, 8)) return rams[h]->Read64Aligned(pa, fault);
    }
    if (fault) *fault = true;
    return 0;
  }

  bool DramWrite64(uint64_t pa, uint64_t data, uint8_t strb, uint64_t cyc) {
    for (int h = 0; h < 2; ++h) {
      if (rams[h] && rams[h]->InRange(pa, 8)) return rams[h]->Write64Strobe(pa, data, strb, cyc);
    }
    return false;
  }

  static uint64_t AxiBeatAddr(uint64_t base_addr, uint8_t burst, uint8_t beat) {
    if (burst == 2u) {
      const uint64_t line = base_addr & ~63ull;
      const uint64_t word = ((base_addr >> 3) + beat) & 7ull;
      return line | (word << 3);
    }
    return (base_addr & ~7ull) + static_cast<uint64_t>(beat) * 8ull;
  }

  void Reset(int lat, bool pod_fused) {
    dram_latency = std::max(1, lat);
    rd_active = wr_aw_got = wr_b_pend = false;
    rd_bank = rd_rr = wr_bank = wr_rr = 0;
    rd_wait = wr_wait = 0;
    rd_beat = wr_beat = 0;
    dram_rd_bursts = dram_wr_bursts = 0;
    dram_rd_busy_cyc = dram_wr_busy_cyc = 0;
    dram_rd_queue_wait = dram_wr_queue_wait = 0;
    l2_bank_conflict_cyc = 0;
    l2_tl_a_stall_cyc[0] = l2_tl_a_stall_cyc[1] = 0;
    hp[0].Reset();
    hp[1].Reset();

    l2.clk_i = 0;
    l2.rst_i = 1;
    l2.test_en_i = 0;
    l2.ras_mode_i = 0;
    l2.strict_dom_iso_i = 1;
    l2.const_lat_en_i = 1;
    l2.opt_local_tpl_en_i = 0;
    l2.pod_fused_en_i = pod_fused ? 1 : 0;
    l2.pod_home_master_i = 0;
    l2.pod_mode_rebind_i = 0;
    l2.pod_rebind_owner_i = 0;
    l2.pod_rebind_old_mask_i = 3;
    l2.cmo_req_valid_i = 0;
    l2.cmo_req_all_i = 0;
    l2.cmo_req_op_i = 0;
    l2.cmo_req_pa_i = 0;
    for (int i = 0; i < 3; ++i) l2.bypass_line_i[i] = 0;
    l2.tpl64_wr_valid_i = 0; l2.tpl64_wr_dom_i = 0; l2.tpl64_wr_idx_i = 0; l2.tpl64_wr_data_i = 0;
    l2.tpl512_wr_valid_i = 0; l2.tpl512_wr_dom_i = 0; l2.tpl512_wr_idx_i = 0;
    for (int i = 0; i < 16; ++i) l2.tpl512_wr_data_i[i] = 0;
    l2.dom_flush_valid_i = 0; l2.dom_flush_id_i = 0;
    l2.barrier_req_valid_i = 0; l2.barrier_req_kind_i = 0; l2.barrier_req_ppn_i = 0;
    l2.barrier_req_pg16k_i = 0; l2.barrier_req_exec_i = 0;
    l2.ztso_snoop_busy_i = 0;
    l2.tl_a_valid_i = 0; l2.tl_a_opcode_i = 0; l2.tl_a_dirty_wb_i = 0; l2.tl_a_deny_dirty_wb_i = 0;
    l2.tl_a_param_i = 0; l2.tl_a_size_i = 0; l2.tl_a_source_i = 0; l2.tl_a_mask_i = 0;
    l2.tl_a_dom_i = 0; l2.tl_a_pg16k_i = 0; l2.tl_a_cas_i = 0;
    for (int i = 0; i < 3; ++i) l2.tl_a_addr_i[i] = 0;
    for (int i = 0; i < 4; ++i) { l2.tl_a_data_i[i] = 0; l2.tl_a_cas_cmp_i[i] = 0; }
    l2.tl_b_ready_i = 3;
    l2.tl_c_valid_i = 0; l2.tl_c_opcode_i = 0; l2.tl_c_param_i = 0; l2.tl_c_size_i = 0;
    l2.tl_c_source_i = 0; l2.tl_c_dom_i = 0;
    for (int i = 0; i < 3; ++i) l2.tl_c_addr_i[i] = 0;
    for (int i = 0; i < 32; ++i) l2.tl_c_line_i[i] = 0;
    l2.tl_d_ready_i = 3;
    l2.tl_e_valid_i = 0; l2.tl_e_sink_i = 0;
    l2.axi_arready_i = 0; l2.axi_rvalid_i = 0; l2.axi_rresp_i = 0; l2.axi_rlast_i = 0;
    for (int i = 0; i < 8; ++i) l2.axi_rdata_i[i] = 0;
    l2.axi_awready_i = 0; l2.axi_wready_i = 0; l2.axi_bvalid_i = 0; l2.axi_bresp_i = 0;
    l2.bank_par_inj_err_i = 0;

    l2.eval();
    for (int i = 0; i < 8; ++i) {
      l2.clk_i = 1; l2.eval();
      l2.clk_i = 0; l2.eval();
    }
    l2.rst_i = 0;
    l2.eval();
  }

  // Extract sized word from a 64B cache line
  static uint64_t ReadSizedFromLine(const std::array<uint64_t, 8>& line, uint64_t addr, unsigned size_log2) {
    const unsigned nbytes = 1u << std::min(size_log2, 3u);
    const unsigned byte_in_line = static_cast<unsigned>(addr & 63u);
    uint64_t v = 0;
    for (unsigned i = 0; i < nbytes; ++i) {
      const unsigned pos = (byte_in_line + i) & 63u;
      const uint8_t b = static_cast<uint8_t>((line[pos >> 3] >> ((pos & 7u) * 8u)) & 0xFFu);
      v |= static_cast<uint64_t>(b) << (8u * i);
    }
    return v;
  }

  bool ImemHasRsp(int h, uint64_t cur_cyc, uint64_t* rdata, bool* fault,
                  uint32_t* id, uint32_t* epoch, uint32_t* len) {
    auto& q = hp[h].im_fifo;
    if (q.empty()) return false;
    auto& e = q.front();
    if (e.immediate) {
      if (cur_cyc < e.ready_cyc) return false;
      *rdata = e.rdata; *fault = e.fault; *id = e.id; *epoch = e.epoch;
      *len = ((e.rdata & 3u) == 3u) ? 4u : 2u;
      return true;
    }
    L2Txn* t = hp[h].FindTxn(e.txn_seq);
    if (!t || !t->done) return false;
    *fault = t->fault;
    *rdata = t->fault ? 0ull : ReadSizedFromLine(t->line_data, e.addr, e.size);
    *id = e.id; *epoch = e.epoch;
    *len = ((*rdata & 3u) == 3u) ? 4u : 2u;
    return true;
  }

  void ImemPop(int h) {
    if (!hp[h].im_fifo.empty()) hp[h].im_fifo.pop_front();
  }

  bool DmemHasRsp(int h, uint64_t cur_cyc, uint64_t* rdata, bool* fault) {
    auto& q = hp[h].dm_fifo;
    if (q.empty()) return false;
    auto& e = q.front();
    if (e.immediate) {
      if (cur_cyc < e.ready_cyc) return false;
      *rdata = e.rdata; *fault = e.fault;
      return true;
    }
    L2Txn* t = hp[h].FindTxn(e.txn_seq);
    if (!t || !t->done) return false;
    *fault = t->fault;
    if (!e.is_write) {
      const unsigned widx = static_cast<unsigned>((e.addr >> 3) & 7u);
      *rdata = t->fault ? 0ull : t->line_data[widx];
    } else {
      *rdata = 0ull;
    }
    return true;
  }

  void DmemPop(int h) {
    if (!hp[h].dm_fifo.empty()) hp[h].dm_fifo.pop_front();
  }

  void AcceptImem(int h, uint64_t addr, unsigned size, uint32_t id, uint32_t epoch, uint64_t cur_cyc) {
    auto& p = hp[h];
    CoreBeatEntry e;
    e.is_imem = true; e.is_write = false; e.addr = addr; e.size = size;
    e.id = id; e.epoch = epoch; e.accept_cyc = cur_cyc;

    const uint64_t l2_pa = addr + hart_off[h];
    if (!rams[h] || !rams[h]->InRange(l2_pa, 1u << std::min(size, 3u))) {
      e.immediate = true; e.ready_cyc = cur_cyc + 1; e.fault = true; e.rdata = 0;
      p.im_fifo.push_back(e);
      return;
    }
    const uint64_t line_pa = l2_pa & ~63ull;
    const unsigned widx    = static_cast<unsigned>((l2_pa >> 3) & 7u);

    // Flush any pending dirty WB to the same line (e.g., SMC / fence.i)
    if (p.wb_buf.active && p.wb_buf.line_pa == line_pa) p.FlushWbBuf(cur_cyc);

    // Try attaching to current IMEM 64B line-refill burst
    L2Txn* open_t = (p.open_im_burst_seq != 0) ? p.FindTxn(p.open_im_burst_seq) : nullptr;
    if (open_t && open_t->line_pa == line_pa && open_t->attached_beats < 8 &&
        !((open_t->beat_mask >> widx) & 1u) && p.LatestWriteSeq(line_pa) <= open_t->seq) {
      open_t->beat_mask |= static_cast<uint8_t>(1u << widx);
      ++open_t->attached_beats;
      e.txn_seq = open_t->seq;
      if (open_t->attached_beats >= 8) p.open_im_burst_seq = 0;
      p.im_fifo.push_back(e);
      return;
    }

    // Issue new 64B line fetch to real RTL mosaic_l2_coh_dir
    L2Txn t;
    t.seq            = p.next_seq++;
    t.opcode         = kTlOpAGet;
    t.is_c_chan      = false;
    t.is_imem        = true;
    t.line_pa        = line_pa;
    t.req_pa         = line_pa;
    t.issue_cyc      = cur_cyc;
    t.wait_wr_seq    = p.LatestWriteSeq(line_pa);
    t.beat_mask      = static_cast<uint8_t>(1u << widx);
    t.attached_beats = 1;
    p.txns.push_back(t);
    p.open_im_burst_seq = t.seq;
    ++p.im_line_fetches;
    e.txn_seq = t.seq;
    p.im_fifo.push_back(e);
  }

  void AcceptDmem(int h, bool we, bool dirty_wb, uint64_t addr, uint64_t wdata,
                  uint8_t wstrb, uint64_t cur_cyc) {
    auto& p = hp[h];
    CoreBeatEntry e;
    e.is_imem = false; e.is_write = we; e.addr = addr; e.size = 3; e.accept_cyc = cur_cyc;

    const uint64_t l2_pa = (addr & ~7ull) + hart_off[h];
    if (!rams[h] || !rams[h]->InRange(l2_pa, 8)) {
      // Out-of-range speculative access (e.g., Boot-ROM NULL pointer on wrong path):
      // return fault cleanly without polluting L2 tags!
      e.immediate = true; e.ready_cyc = cur_cyc + static_cast<uint64_t>(dram_latency);
      e.fault = true; e.rdata = 0;
      p.dm_fifo.push_back(e);
      return;
    }

    const uint64_t line_pa = l2_pa & ~63ull;
    const unsigned widx    = static_cast<unsigned>((l2_pa >> 3) & 7u);

    if (!we) {
      if (p.wb_buf.active && p.wb_buf.line_pa == line_pa) p.FlushWbBuf(cur_cyc);

      L2Txn* open_t = (p.open_dm_burst_seq != 0) ? p.FindTxn(p.open_dm_burst_seq) : nullptr;
      if (open_t && open_t->line_pa == line_pa && open_t->attached_beats < 8 &&
          !((open_t->beat_mask >> widx) & 1u) && p.LatestWriteSeq(line_pa) <= open_t->seq) {
        open_t->beat_mask |= static_cast<uint8_t>(1u << widx);
        ++open_t->attached_beats;
        e.txn_seq = open_t->seq;
        if (open_t->attached_beats >= 8) p.open_dm_burst_seq = 0;
        p.dm_fifo.push_back(e);
        return;
      }

      L2Txn t;
      t.seq            = p.next_seq++;
      t.opcode         = kTlOpAGet;
      t.is_c_chan      = false;
      t.is_imem        = false;
      t.line_pa        = line_pa;
      t.req_pa         = line_pa;
      t.issue_cyc      = cur_cyc;
      t.wait_wr_seq    = p.LatestWriteSeq(line_pa);
      t.beat_mask      = static_cast<uint8_t>(1u << widx);
      t.attached_beats = 1;
      p.txns.push_back(t);
      p.open_dm_burst_seq = t.seq;
      ++p.dm_line_fetches;
      e.txn_seq = t.seq;
      p.dm_fifo.push_back(e);
      return;
    }

    // Write request: break any open read bursts on this line
    if (p.open_dm_burst_seq != 0) {
      L2Txn* ot = p.FindTxn(p.open_dm_burst_seq);
      if (ot && ot->line_pa == line_pa) p.open_dm_burst_seq = 0;
    }
    if (p.open_im_burst_seq != 0) {
      L2Txn* ot = p.FindTxn(p.open_im_burst_seq);
      if (ot && ot->line_pa == line_pa) p.open_im_burst_seq = 0;
    }

    if (dirty_wb && wstrb == 0xFFu) {
      if (p.wb_buf.active && (p.wb_buf.line_pa != line_pa || ((p.wb_buf.beat_mask >> widx) & 1u))) {
        p.FlushWbBuf(cur_cyc);
      }
      p.wb_buf.active       = true;
      p.wb_buf.line_pa      = line_pa;
      p.wb_buf.words[widx]  = wdata;
      p.wb_buf.beat_mask   |= static_cast<uint8_t>(1u << widx);
      p.wb_buf.last_upd_cyc = cur_cyc;

      if (p.wb_buf.beat_mask == 0xFFu) {
        // Full 64B dirty cache-line eviction -> atomic 512-bit OP_C_RELEASE_DATA into RTL L2!
        L2Txn t;
        t.seq         = p.next_seq++;
        t.opcode      = kTlOpCRelData;
        t.is_c_chan   = true;
        t.line_pa     = line_pa;
        t.req_pa      = line_pa;
        t.line_data   = p.wb_buf.words;
        t.issue_cyc   = cur_cyc;
        t.wait_wr_seq = p.LatestWriteSeq(line_pa);
        p.txns.push_back(t);
        p.wb_buf = DirtyWbBuf{};
        ++p.dm_dirty_wbs;
        e.txn_seq = t.seq;
        p.dm_fifo.push_back(e);
      } else {
        // Beats 0..6 buffered cleanly; beat 7 holds until L2 ReleaseAck!
        e.immediate = true; e.ready_cyc = cur_cyc + 1; e.fault = false; e.rdata = 0;
        p.dm_fifo.push_back(e);
      }
      return;
    }

    // Non-burst / uncached / partial-strobe write -> TL-A PutFull / PutPartial
    if (p.wb_buf.active && p.wb_buf.line_pa == line_pa) p.FlushWbBuf(cur_cyc);
    L2Txn t;
    t.seq         = p.next_seq++;
    t.opcode      = (wstrb == 0xFFu) ? kTlOpAPutFull : kTlOpAPutPartial;
    t.is_c_chan   = false;
    t.line_pa     = line_pa;
    t.req_pa      = l2_pa;
    t.wstrb       = wstrb;
    t.wdata       = wdata;
    t.issue_cyc   = cur_cyc;
    t.wait_wr_seq = p.LatestWriteSeq(line_pa);
    p.txns.push_back(t);
    ++p.dm_uncached_ops;
    e.txn_seq = t.seq;
    p.dm_fifo.push_back(e);
  }

  // Pick next ready TL-A / TL-C transaction for hart h (avoiding same-bank conflicts
  // with already-inflight txns from the same hart and obeying RAW/WAW barriers).
  L2Txn* PickNextA(int h) {
    auto& p = hp[h];
    uint8_t busy_banks = 0;
    for (const auto& t : p.txns) {
      if (t.sent && !t.done && !t.is_c_chan) {
        busy_banks |= static_cast<uint8_t>(1u << XorBankHash4(t.line_pa));
      }
    }
    for (auto& t : p.txns) {
      if (t.is_c_chan || t.sent || t.done) continue;
      if (!p.IsTxnDone(t.wait_wr_seq)) continue;
      const unsigned bk = XorBankHash4(t.line_pa);
      if ((busy_banks >> bk) & 1u) continue;
      // Ensure no older unsent write to same line_pa
      bool older_same_line_wr = false;
      for (const auto& o : p.txns) {
        if (o.seq >= t.seq) break;
        if (!o.done && o.line_pa == t.line_pa &&
            (o.opcode == kTlOpAPutFull || o.opcode == kTlOpAPutPartial || o.opcode == kTlOpCRelData)) {
          older_same_line_wr = true;
          break;
        }
      }
      if (older_same_line_wr) continue;
      return &t;
    }
    return nullptr;
  }

  L2Txn* PickNextC(int h) {
    auto& p = hp[h];
    // At most 1 in-flight ReleaseData per hart (matches single ReleaseAck tracking cleanly)
    for (const auto& t : p.txns) {
      if (t.is_c_chan && t.sent && !t.done) return nullptr;
    }
    for (auto& t : p.txns) {
      if (!t.is_c_chan || t.sent || t.done) continue;
      if (!p.IsTxnDone(t.wait_wr_seq)) continue;
      return &t;
    }
    return nullptr;
  }

  // Combinational drive of L2 inputs (TL-A/C/B/D/E + Shared Outer AXI4 DRAM)
  void DriveL2Inputs(uint64_t cur_cyc, L2Txn* cand_a[2], L2Txn* cand_c[2], bool sending_probe[2]) {
    // Auto-flush stale partial dirty WB buffer after 8 idle cycles
    for (int h = 0; h < 2; ++h) {
      if (hp[h].wb_buf.active && (cur_cyc > hp[h].wb_buf.last_upd_cyc + 8)) {
        hp[h].FlushWbBuf(cur_cyc);
      }
    }

    // 1. TileLink Channel A & Channel C from both harts
    CData a_val = 0, a_op = 0, a_par = 0, a_sz = 0, a_src = 0, a_dom = 0;
    SData a_msk = 0;
    for (int i = 0; i < 3; ++i) l2.tl_a_addr_i[i] = 0;
    for (int i = 0; i < 4; ++i) l2.tl_a_data_i[i] = 0;

    CData c_val = 0, c_op = 0, c_par = 0, c_sz = 0, c_src = 0, c_dom = 0;
    for (int i = 0; i < 3; ++i) l2.tl_c_addr_i[i] = 0;
    for (int i = 0; i < 32; ++i) l2.tl_c_line_i[i] = 0;

    for (int h = 0; h < 2; ++h) {
      cand_a[h] = PickNextA(h);
      if (cand_a[h]) {
        if (cand_a[h]->tl_src == 0) {
          int s = hp[h].AllocSrc();
          if (s >= 0) cand_a[h]->tl_src = static_cast<uint8_t>(s + 1); // store src+1 (0=unassigned)
          else cand_a[h] = nullptr;
        }
      }
      if (cand_a[h]) {
        const uint8_t src = static_cast<uint8_t>(cand_a[h]->tl_src - 1);
        const uint8_t sz  = (cand_a[h]->opcode == kTlOpAGet) ? 6u : 3u;
        a_val |= static_cast<CData>(1u << h);
        a_op  |= static_cast<CData>((cand_a[h]->opcode & 7u) << (3 * h));
        a_sz  |= static_cast<CData>((sz & 7u) << (3 * h));
        a_src |= static_cast<CData>((src & 15u) << (4 * h));
        a_msk |= static_cast<SData>(static_cast<uint16_t>(cand_a[h]->wstrb) << (8 * h));
        a_dom |= static_cast<CData>((static_cast<unsigned>(h) & 3u) << (2 * h));
        SetWideBits(l2.tl_a_addr_i, 48u * h, 48u, cand_a[h]->req_pa);
        SetWideBits(l2.tl_a_data_i, 64u * h, 64u, cand_a[h]->wdata);
      }

      sending_probe[h] = false;
      cand_c[h] = nullptr;
      if (!hp[h].probe_q.empty()) {
        sending_probe[h] = true;
        const auto& pr = hp[h].probe_q.front();
        c_val |= static_cast<CData>(1u << h);
        c_op  |= static_cast<CData>((kTlOpCProbeAck & 7u) << (3 * h));
        c_sz  |= static_cast<CData>((pr.size & 7u) << (3 * h));
        c_src |= static_cast<CData>((pr.src & 15u) << (4 * h));
        c_dom |= static_cast<CData>((static_cast<unsigned>(h) & 3u) << (2 * h));
        SetWideBits(l2.tl_c_addr_i, 48u * h, 48u, pr.addr);
      } else {
        cand_c[h] = PickNextC(h);
        if (cand_c[h]) {
          if (cand_c[h]->tl_src == 0) {
            int s = hp[h].AllocSrc();
            if (s >= 0) cand_c[h]->tl_src = static_cast<uint8_t>(s + 1);
            else cand_c[h] = nullptr;
          }
        }
        if (cand_c[h]) {
          const uint8_t src = static_cast<uint8_t>(cand_c[h]->tl_src - 1);
          c_val |= static_cast<CData>(1u << h);
          c_op  |= static_cast<CData>((kTlOpCRelData & 7u) << (3 * h));
          c_sz  |= static_cast<CData>(6u << (3 * h));
          c_src |= static_cast<CData>((src & 15u) << (4 * h));
          c_dom |= static_cast<CData>((static_cast<unsigned>(h) & 3u) << (2 * h));
          SetWideBits(l2.tl_c_addr_i, 48u * h, 48u, cand_c[h]->line_pa);
          for (unsigned w = 0; w < 8; ++w) {
            SetWideBits(l2.tl_c_line_i, 512u * h + 64u * w, 64u, cand_c[h]->line_data[w]);
          }
        }
      }
    }

    l2.tl_a_valid_i = a_val;
    l2.tl_a_opcode_i = a_op;
    l2.tl_a_param_i = a_par;
    l2.tl_a_size_i = a_sz;
    l2.tl_a_source_i = a_src;
    l2.tl_a_mask_i = a_msk;
    l2.tl_a_dom_i = a_dom;
    l2.tl_a_dirty_wb_i = 0;
    l2.tl_a_deny_dirty_wb_i = 0;
    l2.tl_a_pg16k_i = 0;
    l2.tl_a_cas_i = 0;

    l2.tl_c_valid_i = c_val;
    l2.tl_c_opcode_i = c_op;
    l2.tl_c_param_i = c_par;
    l2.tl_c_size_i = c_sz;
    l2.tl_c_source_i = c_src;
    l2.tl_c_dom_i = c_dom;
    l2.tl_b_ready_i = 3;
    l2.tl_d_ready_i = 3;
    l2.tl_e_valid_i = 0;

    // 2. Single Shared Outer AXI4 DRAM Channel driving all 4 L2 banks
    // First eval L2 so axi_arvalid_o / axi_awvalid_o / axi_wvalid_o are up to date
    l2.eval();

    CData ar_rdy = 0;
    if (!rd_active) {
      for (unsigned off = 0; off < kNumBanks; ++off) {
        const unsigned b = (rd_rr + off) & 3u;
        if ((l2.axi_arvalid_o >> b) & 1u) {
          ar_rdy = static_cast<CData>(1u << b);
          break;
        }
      }
    }
    l2.axi_arready_i = ar_rdy;

    CData r_val = 0, r_resp = 0, r_last = 0;
    for (int i = 0; i < 8; ++i) l2.axi_rdata_i[i] = 0;
    if (rd_active && rd_wait <= 0) {
      bool fault = false;
      const uint64_t beat_pa = AxiBeatAddr(rd_addr, rd_burst, rd_beat);
      const uint64_t rword = DramRead64(beat_pa, &fault);
      r_val = static_cast<CData>(1u << rd_bank);
      if (fault) r_resp = static_cast<CData>(2u << (2 * rd_bank));
      if (rd_beat == rd_len) r_last = static_cast<CData>(1u << rd_bank);
      SetWideBits(l2.axi_rdata_i, 64u * rd_bank, 64u, rword);
    }
    l2.axi_rvalid_i = r_val;
    l2.axi_rresp_i  = r_resp;
    l2.axi_rlast_i  = r_last;

    CData aw_rdy = 0, w_rdy = 0, b_val = 0;
    if (!wr_aw_got && !wr_b_pend) {
      for (unsigned off = 0; off < kNumBanks; ++off) {
        const unsigned b = (wr_rr + off) & 3u;
        if ((l2.axi_awvalid_o >> b) & 1u) {
          aw_rdy = static_cast<CData>(1u << b);
          break;
        }
      }
    } else if (wr_aw_got && !wr_b_pend) {
      w_rdy = static_cast<CData>(1u << wr_bank);
    } else if (wr_b_pend && wr_wait <= 0) {
      b_val = static_cast<CData>(1u << wr_bank);
    }
    l2.axi_awready_i = aw_rdy;
    l2.axi_wready_i  = w_rdy;
    l2.axi_bvalid_i  = b_val;
    l2.axi_bresp_i   = 0;

    l2.eval();
  }

  void StepClock(uint64_t cur_cyc) {
    L2Txn* cand_a[2] = {nullptr, nullptr};
    L2Txn* cand_c[2] = {nullptr, nullptr};
    bool sending_probe[2] = {false, false};
    DriveL2Inputs(cur_cyc, cand_a, cand_c, sending_probe);

    // Observe handshakes BEFORE posedge
    if ((l2.tl_a_valid_i & 3u) == 3u) {
      const uint64_t pa0 = GetWideBits(l2.tl_a_addr_i, 0, 48);
      const uint64_t pa1 = GetWideBits(l2.tl_a_addr_i, 48, 48);
      if (XorBankHash4(pa0) == XorBankHash4(pa1)) ++l2_bank_conflict_cyc;
    }
    for (int h = 0; h < 2; ++h) {
      const bool a_v = (l2.tl_a_valid_i >> h) & 1u;
      const bool a_r = (l2.tl_a_ready_o >> h) & 1u;
      if (a_v && !a_r) ++l2_tl_a_stall_cyc[h];
      if (a_v && a_r && cand_a[h]) {
        cand_a[h]->sent = true;
      }

      const bool c_v = (l2.tl_c_valid_i >> h) & 1u;
      const bool c_r = (l2.tl_c_ready_o >> h) & 1u;
      if (c_v && c_r) {
        if (sending_probe[h]) {
          hp[h].probe_q.pop_front();
        } else if (cand_c[h]) {
          cand_c[h]->sent = true;
        }
      }

      if (((l2.tl_b_valid_o >> h) & 1u) && ((l2.tl_b_ready_i >> h) & 1u)) {
        ProbeReply pr;
        pr.src  = static_cast<uint8_t>((l2.tl_b_source_o >> (4 * h)) & 15u);
        pr.size = static_cast<uint8_t>((l2.tl_b_size_o >> (3 * h)) & 7u);
        pr.addr = GetWideBits(l2.tl_b_addr_o, 48u * h, 48u);
        hp[h].probe_q.push_back(pr);
      }

      if (((l2.tl_d_valid_o >> h) & 1u) && ((l2.tl_d_ready_i >> h) & 1u)) {
        const uint8_t dop  = static_cast<uint8_t>((l2.tl_d_opcode_o >> (3 * h)) & 7u);
        const uint8_t dsrc = static_cast<uint8_t>((l2.tl_d_source_o >> (4 * h)) & 15u);
        const bool    err  = (((l2.tl_d_denied_o >> h) & 1u) != 0) ||
                             (((l2.tl_d_corrupt_o >> h) & 1u) != 0);
        for (auto& t : hp[h].txns) {
          if (t.sent && !t.done && (t.tl_src == static_cast<uint8_t>(dsrc + 1))) {
            const bool is_rel_match = (dop == kTlOpDRelAck) && t.is_c_chan;
            const bool is_a_match   = (dop != kTlOpDRelAck) && !t.is_c_chan;
            if (is_rel_match || is_a_match) {
              t.done     = true;
              t.fault    = err;
              t.done_cyc = cur_cyc;
              if (dop == kTlOpDAccessData) {
                for (unsigned w = 0; w < 8; ++w) {
                  t.line_data[w] = GetWideBits(l2.tl_d_line_o, 512u * h + 64u * w, 64u);
                }
                if (!t.is_imem) {
                  const uint64_t lat = (cur_cyc >= t.issue_cyc) ? (cur_cyc - t.issue_cyc) : 0;
                  hp[h].dm_line_lat_sum += lat;
                  ++hp[h].dm_line_lat_cnt;
                  hp[h].dm_line_lats.push_back(static_cast<uint32_t>(lat));
                }
              }
              hp[h].FreeSrc(dsrc);
              break;
            }
          }
        }
      }
    }

    // Shared Outer AXI4 DRAM state update
    if (rd_active) {
      ++dram_rd_busy_cyc;
      // Count waiting banks on AR while another bank owns the single DRAM read channel
      const unsigned ar_wait_mask = l2.axi_arvalid_o & ~(1u << rd_bank);
      if (ar_wait_mask != 0) ++dram_rd_queue_wait;
      if (rd_wait > 0) {
        --rd_wait;
      } else if (((l2.axi_rvalid_i >> rd_bank) & 1u) && ((l2.axi_rready_o >> rd_bank) & 1u)) {
        if (rd_beat == rd_len) {
          rd_active = false;
        } else {
          ++rd_beat;
        }
      }
    } else {
      for (unsigned b = 0; b < kNumBanks; ++b) {
        if (((l2.axi_arvalid_o >> b) & 1u) && ((l2.axi_arready_i >> b) & 1u)) {
          rd_active = true;
          rd_bank   = b;
          rd_rr     = (b + 1u) & 3u;
          rd_wait   = dram_latency - 1;
          rd_addr   = GetWideBits(l2.axi_araddr_o, 48u * b, 48u);
          rd_len    = static_cast<uint8_t>((l2.axi_arlen_o >> (8 * b)) & 0xFFu);
          rd_burst  = static_cast<uint8_t>((l2.axi_arburst_o >> (2 * b)) & 3u);
          rd_beat   = 0;
          ++dram_rd_bursts;
          break;
        }
      }
    }

    if (wr_aw_got || wr_b_pend) {
      ++dram_wr_busy_cyc;
      const unsigned aw_wait_mask = l2.axi_awvalid_o & ~(1u << wr_bank);
      if (aw_wait_mask != 0) ++dram_wr_queue_wait;
    }
    if (!wr_aw_got && !wr_b_pend) {
      for (unsigned b = 0; b < kNumBanks; ++b) {
        if (((l2.axi_awvalid_o >> b) & 1u) && ((l2.axi_awready_i >> b) & 1u)) {
          wr_aw_got = true;
          wr_bank   = b;
          wr_rr     = (b + 1u) & 3u;
          wr_addr   = GetWideBits(l2.axi_awaddr_o, 48u * b, 48u);
          wr_burst  = static_cast<uint8_t>((l2.axi_awburst_o >> (2 * b)) & 3u);
          wr_beat   = 0;
          ++dram_wr_bursts;
          break;
        }
      }
    }
    if (wr_aw_got && !wr_b_pend) {
      if (((l2.axi_wvalid_o >> wr_bank) & 1u) && ((l2.axi_wready_i >> wr_bank) & 1u)) {
        const uint64_t beat_pa = AxiBeatAddr(wr_addr, wr_burst, wr_beat);
        const uint64_t wword   = GetWideBits(l2.axi_wdata_o, 64u * wr_bank, 64u);
        const uint8_t  wstrb   = static_cast<uint8_t>((l2.axi_wstrb_o >> (8 * wr_bank)) & 0xFFu);
        DramWrite64(beat_pa, wword, wstrb, cur_cyc);
        if ((l2.axi_wlast_o >> wr_bank) & 1u) {
          wr_aw_got = false;
          wr_b_pend = true;
          wr_wait   = 1;
        } else {
          ++wr_beat;
        }
      }
    } else if (wr_b_pend) {
      if (wr_wait > 0) {
        --wr_wait;
      } else if (((l2.axi_bvalid_i >> wr_bank) & 1u) && ((l2.axi_bready_o >> wr_bank) & 1u)) {
        wr_b_pend = false;
      }
    }

    // Clock L2 RTL
    l2.clk_i = 1; l2.eval();
    l2.clk_i = 0; l2.eval();

    hp[0].GarbageCollectTxns();
    hp[1].GarbageCollectTxns();
  }
};

// ============================================================================
// Remote-ALU Telemetry Snapshot (exact mcycle-edge timed window!)
// ============================================================================
struct RemoteAluSnap {
  uint64_t rem_ins_cnt       = 0;
  uint64_t rem_borrow_cnt    = 0;
  uint64_t rem_retired_cnt   = 0;
  uint64_t rem_squashed_cnt  = 0;
  uint64_t rem_cons_wait_cnt = 0;
  uint64_t rem_cons_wait_cyc = 0;
  uint64_t loc_iq_stall_cyc  = 0;
  uint64_t serial_phase_cyc  = 0;
  uint64_t c0_local_exec     = 0;
  uint64_t c1_donor_exec     = 0;
  uint64_t l0_b0_hits        = 0;
  uint64_t l0_b1_hits        = 0;

  RemoteAluSnap Delta(const RemoteAluSnap& s) const {
    RemoteAluSnap d;
    d.rem_ins_cnt       = rem_ins_cnt       - s.rem_ins_cnt;
    d.rem_borrow_cnt    = rem_borrow_cnt    - s.rem_borrow_cnt;
    d.rem_retired_cnt   = rem_retired_cnt   - s.rem_retired_cnt;
    d.rem_squashed_cnt  = rem_squashed_cnt  - s.rem_squashed_cnt;
    d.rem_cons_wait_cnt = rem_cons_wait_cnt - s.rem_cons_wait_cnt;
    d.rem_cons_wait_cyc = rem_cons_wait_cyc - s.rem_cons_wait_cyc;
    d.loc_iq_stall_cyc  = loc_iq_stall_cyc  - s.loc_iq_stall_cyc;
    d.serial_phase_cyc  = serial_phase_cyc  - s.serial_phase_cyc;
    d.c0_local_exec     = c0_local_exec     - s.c0_local_exec;
    d.c1_donor_exec     = c1_donor_exec     - s.c1_donor_exec;
    d.l0_b0_hits        = l0_b0_hits        - s.l0_b0_hits;
    d.l0_b1_hits        = l0_b1_hits        - s.l0_b1_hits;
    return d;
  }
};

struct LatStats {
  uint64_t count = 0;
  double   mean  = 0.0;
  uint32_t p50   = 0;
  uint32_t p90   = 0;
  uint32_t p99   = 0;
  uint32_t pmax  = 0;
};

LatStats ComputeLatStats(const std::vector<uint32_t>& samples) {
  LatStats st;
  if (samples.empty()) return st;
  std::vector<uint32_t> s = samples;
  st.count = s.size();
  uint64_t sum = 0;
  for (uint32_t v : s) sum += v;
  st.mean = static_cast<double>(sum) / static_cast<double>(s.size());
  std::sort(s.begin(), s.end());
  auto pct = [&](double p) -> uint32_t {
    size_t idx = static_cast<size_t>(p * static_cast<double>(s.size() - 1));
    return s[std::min(idx, s.size() - 1)];
  };
  st.p50  = pct(0.50);
  st.p90  = pct(0.90);
  st.p99  = pct(0.99);
  st.pmax = s.back();
  return st;
}

struct HartEdge {
  uint64_t mcycle = 0;
  uint64_t wall_cycle = 0;
  RemoteAluSnap rem;
  size_t dm_lat_idx = 0;
};

// ============================================================================
// Unified Shootout Simulator (`CoreDut` + `SharedL2Subsys` or Private RAM)
// ============================================================================
struct ShootoutSim {
  CoreDut        dut;
  FlatRam        ram0{kRamBase, kRamSize};
  FlatRam        ram1{kRamBase + kHart1Offset, kRamSize};
  SharedL2Subsys l2sys;
  PrivBusQueue   im0, dm0, im1, dm1;
  bool           use_shared_l2 = true;
  int            dram_latency = 18;
  uint64_t       cycle = 0;

  uint8_t core_en = 3;
  bool    fused_donor_exec_en = true;
  bool    pod_l0_en = true;
  bool    fuse_req = false;
  bool    split_req = false;
  bool    sw_coop_ack = false;

  ShootoutSim() {
    l2sys.rams[0] = &ram0;
    l2sys.rams[1] = &ram1;
    im0.ram = &ram0; dm0.ram = &ram0;
    im1.ram = &ram1; dm1.ram = &ram1;
  }

  void Reset(bool shared_l2, int lat, bool pod_fused) {
    use_shared_l2 = shared_l2;
    dram_latency  = lat;
    cycle         = 0;
    // In private mode, FlatRam bases match 0x80000000 for both harts
    ram0.base = kRamBase;
    ram1.base = shared_l2 ? (kRamBase + kHart1Offset) : kRamBase;
    if (shared_l2) {
      l2sys.Reset(lat, pod_fused);
    } else {
      im0.Reset(1); dm0.Reset(lat);
      im1.Reset(1); dm1.Reset(lat);
    }

    dut.clk_i = 0; dut.rst_ni = 0; dut.safety_rst_ni = 0;
    dut.dft_rst_bypass_i = 0; dut.dft_rst_ni = 1;
    dut.eval();
    for (int i = 0; i < 8; ++i) StepRaw(true);
    for (int i = 0; i < 4; ++i) StepRaw(false);
  }

  void Step() { StepRaw(false); }

  void StepRaw(bool in_rst) {
    dut.rst_ni = in_rst ? 0 : 1;
    dut.safety_rst_ni = in_rst ? 0 : 1;
    dut.dft_rst_bypass_i = 0;
    dut.dft_rst_ni = 1;

    dut.core_en_i = core_en;
    dut.cache_en_i = 1;
    dut.fab_dyn_i = 1;
    dut.fe_bpu_en_i = 1;
    dut.fe_fast_fetch_en_i = 1;
    dut.coh_xbar_en_i = 0;
    dut.peer_l1_snoop_en_i = 0;
    dut.split_w2_pace_en_i = 0;
    dut.split_w2_pace_mode_i = 0;
    dut.fused_donor_exec_en_i = fused_donor_exec_en ? 1 : 0;
    dut.pod_l0_en_i = pod_l0_en ? 1 : 0;

    dut.fuse_req_i = fuse_req ? 1 : 0;
    dut.split_req_i = split_req ? 1 : 0;
    dut.sw_coop_ack_i = sw_coop_ack ? 1 : 0;
    dut.pending_obligations_i = 0;
    dut.asid_override_en_i = 1;
    dut.c0_asid_override_i = 0;
    dut.c1_asid_override_i = 0;
    dut.fault_or_irq_i = 0;
    dut.lockstep_req_i = 0;
    dut.lockstep_exit_req_i = 0;
    dut.lockstep_hard_lock_i = 0;
    dut.dcls_sync_state_done_i = 1;
    dut.dcls_ecc_dbe_i = 0;
    dut.dcls_selftest_en_i = 0;
    dut.dcls_inj_err_i = 0;
    dut.dcls_inj_field_sel_i = 0;
    dut.dcls_inj_fsm_seu_i = 0;
    dut.s1_inj_ret_val_flip_i = 0;
    dut.s1_inj_ret_pc_flip_i = 0;
    dut.s1_inj_st_data_flip_i = 0;
    dut.s1_inj_st_addr_flip_i = 0;

    dut.pod_irq_vec_i = 0;
    dut.pod_mtime_i = cycle;
    dut.c0_ext_write_valid_i = 0; dut.c0_ext_write_addr_i = 0;
    dut.c0_ext_write_bytes_i = 0; dut.c0_snoop_inv_all_i = 0;
    dut.c1_ext_write_valid_i = 0; dut.c1_ext_write_addr_i = 0;
    dut.c1_ext_write_bytes_i = 0; dut.c1_snoop_inv_all_i = 0;
    dut.ext_dma_req_valid_i = 0; dut.ext_dma_req_addr_i = 0;
    dut.ext_dma_req_wdata_i = 0; dut.ext_dma_req_wstrb_i = 0;
    dut.c0_chimera_cfg_valid_i = 0; dut.c0_chimera_xcmd_valid_i = 0;
    dut.c1_chimera_cfg_valid_i = 0; dut.c1_chimera_xcmd_valid_i = 0;

    const bool active = !in_rst && (dut.rst_sync_o == 0);
    dut.sh_dmem_req_ready_i = 0;
    dut.sh_dmem_rsp_valid_i = 0;
    dut.sh_dmem_rsp_rdata_i = 0;
    dut.sh_dmem_rsp_fault_i = 0;

    if (use_shared_l2) {
      dut.c0_imem_req_ready_i = (active && l2sys.hp[0].im_fifo.size() < 64) ? 1 : 0;
      dut.c1_imem_req_ready_i = (active && l2sys.hp[1].im_fifo.size() < 64) ? 1 : 0;
      dut.c0_dmem_req_ready_i = (active && l2sys.hp[0].dm_fifo.size() < 64) ? 1 : 0;
      dut.c1_dmem_req_ready_i = (active && l2sys.hp[1].dm_fifo.size() < 64) ? 1 : 0;

      uint64_t rd = 0; bool flt = false; uint32_t id = 0, ep = 0, len = 4;
      if (active && l2sys.ImemHasRsp(0, cycle, &rd, &flt, &id, &ep, &len)) {
        dut.c0_imem_rsp_valid_i = 1; dut.c0_imem_rsp_rdata_i = rd; dut.c0_imem_rsp_fault_i = flt ? 1 : 0;
        dut.c0_imem_rsp_id_i = id; dut.c0_imem_rsp_epoch_i = ep; dut.c0_imem_rsp_len_i = len;
      } else {
        dut.c0_imem_rsp_valid_i = 0; dut.c0_imem_rsp_rdata_i = 0; dut.c0_imem_rsp_fault_i = 0;
        dut.c0_imem_rsp_id_i = 0; dut.c0_imem_rsp_epoch_i = 0; dut.c0_imem_rsp_len_i = 4;
      }
      if (active && l2sys.ImemHasRsp(1, cycle, &rd, &flt, &id, &ep, &len)) {
        dut.c1_imem_rsp_valid_i = 1; dut.c1_imem_rsp_rdata_i = rd; dut.c1_imem_rsp_fault_i = flt ? 1 : 0;
        dut.c1_imem_rsp_id_i = id; dut.c1_imem_rsp_epoch_i = ep; dut.c1_imem_rsp_len_i = len;
      } else {
        dut.c1_imem_rsp_valid_i = 0; dut.c1_imem_rsp_rdata_i = 0; dut.c1_imem_rsp_fault_i = 0;
        dut.c1_imem_rsp_id_i = 0; dut.c1_imem_rsp_epoch_i = 0; dut.c1_imem_rsp_len_i = 4;
      }
      if (active && l2sys.DmemHasRsp(0, cycle, &rd, &flt)) {
        dut.c0_dmem_rsp_valid_i = 1; dut.c0_dmem_rsp_rdata_i = rd; dut.c0_dmem_rsp_fault_i = flt ? 1 : 0;
      } else {
        dut.c0_dmem_rsp_valid_i = 0; dut.c0_dmem_rsp_rdata_i = 0; dut.c0_dmem_rsp_fault_i = 0;
      }
      if (active && l2sys.DmemHasRsp(1, cycle, &rd, &flt)) {
        dut.c1_dmem_rsp_valid_i = 1; dut.c1_dmem_rsp_rdata_i = rd; dut.c1_dmem_rsp_fault_i = flt ? 1 : 0;
      } else {
        dut.c1_dmem_rsp_valid_i = 0; dut.c1_dmem_rsp_rdata_i = 0; dut.c1_dmem_rsp_fault_i = 0;
      }

      dut.eval();
      if (active) {
        if (dut.c0_imem_req_valid_o && dut.c0_imem_req_ready_i)
          l2sys.AcceptImem(0, dut.c0_imem_req_addr_o, dut.c0_imem_req_size_o,
                           dut.c0_imem_req_id_o, dut.c0_imem_req_epoch_o, cycle);
        if (dut.c0_imem_rsp_valid_i && dut.c0_imem_rsp_ready_o) l2sys.ImemPop(0);

        if (dut.c1_imem_req_valid_o && dut.c1_imem_req_ready_i)
          l2sys.AcceptImem(1, dut.c1_imem_req_addr_o, dut.c1_imem_req_size_o,
                           dut.c1_imem_req_id_o, dut.c1_imem_req_epoch_o, cycle);
        if (dut.c1_imem_rsp_valid_i && dut.c1_imem_rsp_ready_o) l2sys.ImemPop(1);

        if (dut.c0_dmem_req_valid_o && dut.c0_dmem_req_ready_i)
          l2sys.AcceptDmem(0, dut.c0_dmem_req_we_o != 0, dut.c0_dmem_req_dirty_wb_o != 0,
                           dut.c0_dmem_req_addr_o, dut.c0_dmem_req_wdata_o,
                           static_cast<uint8_t>(dut.c0_dmem_req_wstrb_o), cycle);
        if (dut.c0_dmem_rsp_valid_i && dut.c0_dmem_rsp_ready_o) l2sys.DmemPop(0);

        if (dut.c1_dmem_req_valid_o && dut.c1_dmem_req_ready_i)
          l2sys.AcceptDmem(1, dut.c1_dmem_req_we_o != 0, dut.c1_dmem_req_dirty_wb_o != 0,
                           dut.c1_dmem_req_addr_o, dut.c1_dmem_req_wdata_o,
                           static_cast<uint8_t>(dut.c1_dmem_req_wstrb_o), cycle);
        if (dut.c1_dmem_rsp_valid_i && dut.c1_dmem_rsp_ready_o) l2sys.DmemPop(1);

        l2sys.StepClock(cycle);
      }
    } else {
      dut.c0_imem_req_ready_i = active ? 1 : 0;
      dut.c1_imem_req_ready_i = active ? 1 : 0;
      dut.c0_dmem_req_ready_i = active ? 1 : 0;
      dut.c1_dmem_req_ready_i = active ? 1 : 0;

      auto drive_im = [&](const PrivBusQueue& q, CData& v, QData& rd, CData& f,
                          auto& id, auto& ep, CData& len) {
        if (active && q.HasRsp()) {
          const auto& r = q.Front();
          v = 1; rd = r.rdata; f = r.fault ? 1 : 0;
          id = r.id; ep = r.epoch; len = static_cast<CData>(r.len);
        } else {
          v = 0; rd = 0; f = 0; id = 0; ep = 0; len = 4;
        }
      };
      auto drive_dm = [&](const PrivBusQueue& q, CData& v, QData& rd, CData& f) {
        if (active && q.HasRsp()) {
          const auto& r = q.Front();
          v = 1; rd = r.rdata; f = r.fault ? 1 : 0;
        } else {
          v = 0; rd = 0; f = 0;
        }
      };
      drive_im(im0, dut.c0_imem_rsp_valid_i, dut.c0_imem_rsp_rdata_i, dut.c0_imem_rsp_fault_i,
               dut.c0_imem_rsp_id_i, dut.c0_imem_rsp_epoch_i, dut.c0_imem_rsp_len_i);
      drive_im(im1, dut.c1_imem_rsp_valid_i, dut.c1_imem_rsp_rdata_i, dut.c1_imem_rsp_fault_i,
               dut.c1_imem_rsp_id_i, dut.c1_imem_rsp_epoch_i, dut.c1_imem_rsp_len_i);
      drive_dm(dm0, dut.c0_dmem_rsp_valid_i, dut.c0_dmem_rsp_rdata_i, dut.c0_dmem_rsp_fault_i);
      drive_dm(dm1, dut.c1_dmem_rsp_valid_i, dut.c1_dmem_rsp_rdata_i, dut.c1_dmem_rsp_fault_i);

      dut.eval();
      if (active) {
        if (dut.c0_imem_req_valid_o && dut.c0_imem_req_ready_i)
          im0.AcceptInst(dut.c0_imem_req_addr_o, dut.c0_imem_req_size_o,
                         dut.c0_imem_req_id_o, dut.c0_imem_req_epoch_o);
        if (dut.c0_imem_rsp_valid_i && dut.c0_imem_rsp_ready_o) im0.Pop();
        im0.Advance();

        if (dut.c1_imem_req_valid_o && dut.c1_imem_req_ready_i)
          im1.AcceptInst(dut.c1_imem_req_addr_o, dut.c1_imem_req_size_o,
                         dut.c1_imem_req_id_o, dut.c1_imem_req_epoch_o);
        if (dut.c1_imem_rsp_valid_i && dut.c1_imem_rsp_ready_o) im1.Pop();
        im1.Advance();

        if (dut.c0_dmem_req_valid_o && dut.c0_dmem_req_ready_i)
          dm0.AcceptData(dut.c0_dmem_req_we_o != 0, dut.c0_dmem_req_addr_o,
                         dut.c0_dmem_req_wdata_o, static_cast<uint8_t>(dut.c0_dmem_req_wstrb_o), cycle);
        if (dut.c0_dmem_rsp_valid_i && dut.c0_dmem_rsp_ready_o) dm0.Pop();
        dm0.Advance();

        if (dut.c1_dmem_req_valid_o && dut.c1_dmem_req_ready_i)
          dm1.AcceptData(dut.c1_dmem_req_we_o != 0, dut.c1_dmem_req_addr_o,
                         dut.c1_dmem_req_wdata_o, static_cast<uint8_t>(dut.c1_dmem_req_wstrb_o), cycle);
        if (dut.c1_dmem_rsp_valid_i && dut.c1_dmem_rsp_ready_o) dm1.Pop();
        dm1.Advance();
      }
    }

    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
    if (!in_rst) ++cycle;
  }

  RemoteAluSnap CaptureRemoteSnap() const {
    RemoteAluSnap r;
#if defined(SHOOT_TARGET_W8_POD)
    r.rem_ins_cnt       = C0_SYM(dut, g_pod_donor_clu_top__DOT__pod_rem_ins_cnt_q);
    r.rem_borrow_cnt    = C0_SYM(dut, g_pod_donor_clu_top__DOT__pod_rem_borrow_cnt_q);
    r.rem_retired_cnt   = C0_SYM(dut, g_pod_donor_clu_top__DOT__pod_rem_retired_cnt_q);
    r.rem_squashed_cnt  = C0_SYM(dut, g_pod_donor_clu_top__DOT__pod_rem_squashed_cnt_q);
    r.rem_cons_wait_cnt = C0_SYM(dut, g_pod_donor_clu_top__DOT__pod_rem_cons_wait_cnt_q);
    r.rem_cons_wait_cyc = C0_SYM(dut, g_pod_donor_clu_top__DOT__pod_rem_cons_wait_cyc_q);
    r.loc_iq_stall_cyc  = C0_SYM(dut, g_pod_donor_clu_top__DOT__pod_loc_iq_stall_cyc_q);
    r.serial_phase_cyc  = C0_SYM(dut, g_pod_donor_clu_top__DOT__pod_serial_phase_cyc_q);
#endif
    r.c0_local_exec     = dut.c0_local_exec_cnt_o;
    r.c1_donor_exec     = dut.c1_donor_exec_cnt_o;
    r.l0_b0_hits        = dut.l0_bank0_hits_o;
    r.l0_b1_hits        = dut.l0_bank1_hits_o;
    return r;
  }
};

bool CheckSig(const FlatRam& ram, const std::array<uint64_t, 4>& gold, const char* tag) {
  bool ok = true;
  for (int i = 0; i < 4; ++i) {
    const uint64_t got = ram.Get64Local(kSigAddr + static_cast<uint64_t>(i) * 8ull);
    if (got != gold[i]) {
      std::fprintf(stderr, "SIG MISMATCH [%s] word[%d]: got=0x%016llx exp=0x%016llx\n",
                   tag, i, static_cast<unsigned long long>(got),
                   static_cast<unsigned long long>(gold[i]));
      ok = false;
    }
  }
  return ok;
}

bool MatchUniqueEdgePair(const std::vector<HartEdge>& edges, uint64_t expected_cycles,
                         size_t* i0, size_t* i1) {
  int hits = 0;
  for (size_t a = 0; a < edges.size(); ++a) {
    for (size_t b = a + 1; b < edges.size(); ++b) {
      if (edges[b].mcycle >= edges[a].mcycle &&
          (edges[b].mcycle - edges[a].mcycle) == expected_cycles) {
        *i0 = a; *i1 = b;
        ++hits;
      }
    }
  }
  return hits == 1;
}

std::string JsonEscape(const std::string& s) {
  std::string out;
  for (char c : s) {
    if (c == '"' || c == '\\') out.push_back('\\');
    out.push_back(c);
  }
  return out;
}

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string label      = TARGET_NAME;
  std::string mode       = "split2"; // split2, split1, fused
  std::string mem_model  = "shared_l2"; // shared_l2, private
  std::string bench0_tok = "coremark";
  std::string bench1_tok = "coremark";
  std::string work_dir   = "build/w27_273a_shootout/work";
  std::string json_out;
  int  dram_latency = 18;
  bool donor_en     = true;
#if defined(SHOOT_TARGET_W8_POD)
  bool pod_l0_en    = true;
#else
  bool pod_l0_en    = false;
#endif
  uint64_t max_cyc  = 3500000;

  for (int i = 1; i < argc; ++i) {
    const std::string a = argv[i];
    auto need = [&](const char* f) -> std::string {
      if (i + 1 >= argc) { std::fprintf(stderr, "Missing value for %s\n", f); std::exit(2); }
      return argv[++i];
    };
    if (a == "--label") label = need("--label");
    else if (a == "--mode") mode = need("--mode");
    else if (a == "--mem") mem_model = need("--mem");
    else if (a == "--bench0") bench0_tok = need("--bench0");
    else if (a == "--bench1") bench1_tok = need("--bench1");
    else if (a == "--work-dir") work_dir = need("--work-dir");
    else if (a == "--json-out") json_out = need("--json-out");
    else if (a == "--dram-latency") dram_latency = std::atoi(need("--dram-latency").c_str());
    else if (a == "--donor-en") donor_en = (std::atoi(need("--donor-en").c_str()) != 0);
    else if (a == "--pod-l0-en") pod_l0_en = (std::atoi(need("--pod-l0-en").c_str()) != 0);
    else if (a == "--max-cyc") max_cyc = std::strtoull(need("--max-cyc").c_str(), nullptr, 10);
    else {
      std::fprintf(stderr, "Unknown arg: %s\n", a.c_str());
      return 2;
    }
  }

  const bool dual_hart = (mode == "split2");
  const bool fused     = (mode == "fused");
  const bool shared_l2 = (mem_model == "shared_l2");

  BenchSpec b0, b1;
  if (!ResolveBench(bench0_tok, work_dir, &b0)) return 1;
  if (dual_hart && !ResolveBench(bench1_tok, work_dir, &b1)) return 1;

  ShootoutSim sim;
  sim.fused_donor_exec_en = fused ? donor_en : false;
  sim.pod_l0_en           = pod_l0_en;
  sim.fuse_req            = false;
  sim.split_req           = false;
  sim.sw_coop_ack         = false;

  if (!sim.ram0.LoadElf64(b0.elf_path)) return 1;
  if (dual_hart) {
    if (!sim.ram1.LoadElf64(b1.elf_path)) return 1;
  } else {
    sim.ram1.Clear();
  }

  uint64_t fuse_enter_cyc = 0;
  if (fused) {
    sim.core_en = 0;
    sim.Reset(shared_l2, dram_latency, true);
    sim.fuse_req = true;
    sim.sw_coop_ack = true;
    bool entered = false;
    const uint64_t t0 = sim.cycle;
    for (int i = 0; i < 600; ++i) {
      sim.Step();
      if (sim.dut.dcls_active_mode_o == 1 &&
          sim.dut.dcls_fsm_state_code_o == kFsFusedRun) {
        entered = true;
        fuse_enter_cyc = sim.cycle - t0;
        break;
      }
    }
    if (!entered) {
      std::fprintf(stderr, "FAIL [%s]: did not enter FS_FUSED_RUN\n", label.c_str());
      return 1;
    }
    sim.fuse_req = false;
    sim.sw_coop_ack = false;
    sim.core_en = 3;
    for (int i = 0; i < 4; ++i) sim.Step();
  } else {
    sim.core_en = dual_hart ? 3 : 1;
    sim.Reset(shared_l2, dram_latency, false);
  }

  const uint64_t start_wall_cyc = sim.cycle;
  const uint32_t base_l2_hits   = shared_l2 ? sim.l2sys.l2.total_hits_o : 0;
  const uint32_t base_l2_misses = shared_l2 ? sim.l2sys.l2.total_misses_o : 0;
  const uint32_t base_l2_probes = shared_l2 ? sim.l2sys.l2.total_probes_o : 0;
  const uint32_t base_l2_zero   = shared_l2 ? sim.l2sys.l2.total_zero_hits_o : 0;
  const uint32_t base_l2_c16    = shared_l2 ? sim.l2sys.l2.total_comp_16b_o : 0;
  const uint32_t base_l2_c32    = shared_l2 ? sim.l2sys.l2.total_comp_32b_o : 0;
  const uint32_t base_l2_fl     = shared_l2 ? sim.l2sys.l2.total_fastlane_hits_o : 0;

  mosaic::TimedWindowProbe probe0;
  std::vector<HartEdge> h0_edges, h1_edges;

  auto both_done = [&]() -> bool {
    return sim.ram0.tohost_written && (!dual_hart || sim.ram1.tohost_written);
  };

  while ((sim.cycle - start_wall_cyc) < max_cyc && !both_done()) {
    // Observe mcycle CSR read writeback edges BEFORE posedge clock
    if (C0_SYM(sim.dut, sys_wb_valid) && C0_SYM(sim.dut, sys_csr_reads_q) &&
        C0_SYM(sim.dut, sys_csr_addr_q) == 0xb00u) {
      const uint64_t mc = C0_SYM(sim.dut, u_csr__DOT__mcycle_q);
      probe0.ObserveMcycleRead(true, sim.cycle, mc,
                               sim.dut.c0_tma_pmu_flat_o,
                               sim.dut.c0_tma_diag_pmu_flat_o,
                               sim.dut.pod_tma_pmu_flat_o);
      HartEdge he;
      he.mcycle     = mc;
      he.wall_cycle = sim.cycle - start_wall_cyc;
      he.rem        = sim.CaptureRemoteSnap();
      he.dm_lat_idx = sim.l2sys.hp[0].dm_line_lats.size();
      h0_edges.push_back(he);
    }
    if (dual_hart && C1_SYM(sim.dut, sys_wb_valid) && C1_SYM(sim.dut, sys_csr_reads_q) &&
        C1_SYM(sim.dut, sys_csr_addr_q) == 0xb00u) {
      HartEdge he;
      he.mcycle     = C1_SYM(sim.dut, u_csr__DOT__mcycle_q);
      he.wall_cycle = sim.cycle - start_wall_cyc;
      he.dm_lat_idx = sim.l2sys.hp[1].dm_line_lats.size();
      h1_edges.push_back(he);
    }
    sim.Step();
  }

  // Drain a few cycles so any trailing L2/DRAM writes settle cleanly
  for (int i = 0; i < 64; ++i) sim.Step();

  const bool h0_tohost_ok = sim.ram0.tohost_written && (sim.ram0.tohost_val == 1);
  const bool h1_tohost_ok = !dual_hart || (sim.ram1.tohost_written && (sim.ram1.tohost_val == 1));
  if (!h0_tohost_ok || !h1_tohost_ok) {
    std::fprintf(stderr,
                 "FAIL [%s]: timeout/tohost h0=%d(0x%llx,pc=0x%llx,cmt=%u) h1=%d(0x%llx,pc=0x%llx,cmt=%u) cyc=%llu\n",
                 label.c_str(),
                 sim.ram0.tohost_written ? 1 : 0, static_cast<unsigned long long>(sim.ram0.tohost_val),
                 static_cast<unsigned long long>(sim.dut.c0_arch_pc_o), sim.dut.c0_commit_ctr_o,
                 sim.ram1.tohost_written ? 1 : 0, static_cast<unsigned long long>(sim.ram1.tohost_val),
                 static_cast<unsigned long long>(sim.dut.c1_arch_pc_o), sim.dut.c1_commit_ctr_o,
                 static_cast<unsigned long long>(sim.cycle - start_wall_cyc));
    if (!h0_tohost_ok) {
      std::fprintf(stderr, "  H0 sig: %016llx %016llx %016llx %016llx\n",
                   static_cast<unsigned long long>(sim.ram0.Get64Local(kSigAddr + 0)),
                   static_cast<unsigned long long>(sim.ram0.Get64Local(kSigAddr + 8)),
                   static_cast<unsigned long long>(sim.ram0.Get64Local(kSigAddr + 16)),
                   static_cast<unsigned long long>(sim.ram0.Get64Local(kSigAddr + 24)));
      const uint64_t clen = std::min<uint64_t>(sim.ram0.Get64Local(0x800010F0ull), 1024ull);
      if (clen > 0) {
        std::string cbuf;
        for (uint64_t k = 0; k < clen; ++k) {
          const uint64_t w = sim.ram0.Get64Local(0x80001100ull + (k & ~7ull));
          cbuf.push_back(static_cast<char>((w >> ((k & 7ull) * 8ull)) & 0xFFu));
        }
        std::fprintf(stderr, "  H0 console (%llu B):\n%s\n", static_cast<unsigned long long>(clen), cbuf.c_str());
      }
    }
    return 1;
  }

  const bool h0_sig_ok = CheckSig(sim.ram0, b0.golden_sig, (label + ":H0:" + b0.name).c_str());
  const bool h1_sig_ok = !dual_hart || CheckSig(sim.ram1, b1.golden_sig, (label + ":H1:" + b1.name).c_str());
  if (!h0_sig_ok || !h1_sig_ok) return 1;

  const uint64_t h0_tc = sim.ram0.Get64Local(kTelemCycles);
  const uint64_t h0_ti = sim.ram0.Get64Local(kTelemInstret);
  const uint64_t h0_tot = sim.ram0.tohost_cycle - start_wall_cyc;
  const uint64_t h1_tc = dual_hart ? sim.ram1.Get64Local(kTelemCycles) : 0;
  const uint64_t h1_ti = dual_hart ? sim.ram1.Get64Local(kTelemInstret) : 0;
  const uint64_t h1_tot = dual_hart ? (sim.ram1.tohost_cycle - start_wall_cyc) : 0;

  mosaic::TimedWindowResult win0;
  std::string win0_err;
  const bool win0_ok = probe0.ExtractUniqueWindow(h0_tc, &win0, &win0_err);

  size_t e0a = 0, e0b = 0, e1a = 0, e1b = 0;
  const bool h0_edge_ok = MatchUniqueEdgePair(h0_edges, h0_tc, &e0a, &e0b);
  const bool h1_edge_ok = !dual_hart || MatchUniqueEdgePair(h1_edges, h1_tc, &e1a, &e1b);

  RemoteAluSnap rem_delta{};
  uint64_t h0_ws = 0, h0_we = 0, h1_ws = 0, h1_we = 0;
  LatStats h0_l2lat{}, h1_l2lat{};
  if (h0_edge_ok) {
    h0_ws = h0_edges[e0a].wall_cycle;
    h0_we = h0_edges[e0b].wall_cycle;
    rem_delta = h0_edges[e0b].rem.Delta(h0_edges[e0a].rem);
    if (shared_l2 && h0_edges[e0b].dm_lat_idx > h0_edges[e0a].dm_lat_idx) {
      std::vector<uint32_t> sl(sim.l2sys.hp[0].dm_line_lats.begin() + h0_edges[e0a].dm_lat_idx,
                               sim.l2sys.hp[0].dm_line_lats.begin() + h0_edges[e0b].dm_lat_idx);
      h0_l2lat = ComputeLatStats(sl);
    }
  }
  if (dual_hart && h1_edge_ok) {
    h1_ws = h1_edges[e1a].wall_cycle;
    h1_we = h1_edges[e1b].wall_cycle;
    if (shared_l2 && h1_edges[e1b].dm_lat_idx > h1_edges[e1a].dm_lat_idx) {
      std::vector<uint32_t> sl(sim.l2sys.hp[1].dm_line_lats.begin() + h1_edges[e1a].dm_lat_idx,
                               sim.l2sys.hp[1].dm_line_lats.begin() + h1_edges[e1b].dm_lat_idx);
      h1_l2lat = ComputeLatStats(sl);
    }
  }

  const uint64_t overlap_lo = std::max(h0_ws, h1_ws);
  const uint64_t overlap_hi = std::min(h0_we, h1_we);
  const uint64_t overlap_cyc = (dual_hart && overlap_hi > overlap_lo) ? (overlap_hi - overlap_lo) : 0;

  const uint64_t l2_hits   = shared_l2 ? (sim.l2sys.l2.total_hits_o - base_l2_hits) : 0;
  const uint64_t l2_misses = shared_l2 ? (sim.l2sys.l2.total_misses_o - base_l2_misses) : 0;
  const uint64_t l2_probes = shared_l2 ? (sim.l2sys.l2.total_probes_o - base_l2_probes) : 0;
  const uint64_t l2_zero   = shared_l2 ? (sim.l2sys.l2.total_zero_hits_o - base_l2_zero) : 0;
  const uint64_t l2_c16    = shared_l2 ? (sim.l2sys.l2.total_comp_16b_o - base_l2_c16) : 0;
  const uint64_t l2_c32    = shared_l2 ? (sim.l2sys.l2.total_comp_32b_o - base_l2_c32) : 0;
  const uint64_t l2_fl     = shared_l2 ? (sim.l2sys.l2.total_fastlane_hits_o - base_l2_fl) : 0;
  const double   l2_hr     = (l2_hits + l2_misses > 0)
                             ? (100.0 * static_cast<double>(l2_hits) / static_cast<double>(l2_hits + l2_misses))
                             : 0.0;

  const uint64_t makespan_tot = dual_hart ? std::max(h0_tot, h1_tot) : h0_tot;
  const uint64_t makespan_tc  = dual_hart ? std::max(h0_tc, h1_tc) : h0_tc;

  std::printf("PASS [%s] mode=%s mem=%s lat=%d | H0(%s): tc=%llu tot=%llu ipc=%.4f | ",
              label.c_str(), mode.c_str(), mem_model.c_str(), dram_latency,
              b0.name.c_str(), static_cast<unsigned long long>(h0_tc),
              static_cast<unsigned long long>(h0_tot),
              h0_tc ? (static_cast<double>(h0_ti) / static_cast<double>(h0_tc)) : 0.0);
  if (dual_hart) {
    std::printf("H1(%s): tc=%llu tot=%llu ipc=%.4f | makespan=%llu ",
                b1.name.c_str(), static_cast<unsigned long long>(h1_tc),
                static_cast<unsigned long long>(h1_tot),
                h1_tc ? (static_cast<double>(h1_ti) / static_cast<double>(h1_tc)) : 0.0,
                static_cast<unsigned long long>(makespan_tot));
  }
  if (shared_l2) {
    std::printf("| L2 hit=%llu miss=%llu (%.2f%%) bconf=%llu dram_rd=%llu dram_wr=%llu\n",
                static_cast<unsigned long long>(l2_hits), static_cast<unsigned long long>(l2_misses),
                l2_hr, static_cast<unsigned long long>(sim.l2sys.l2_bank_conflict_cyc),
                static_cast<unsigned long long>(sim.l2sys.dram_rd_bursts),
                static_cast<unsigned long long>(sim.l2sys.dram_wr_bursts));
  } else {
    std::printf("| rem_ins=%llu bor=%llu ret=%llu sq=%llu cw_cyc=%llu loc_st=%llu ser=%llu\n",
                static_cast<unsigned long long>(rem_delta.rem_ins_cnt),
                static_cast<unsigned long long>(rem_delta.rem_borrow_cnt),
                static_cast<unsigned long long>(rem_delta.rem_retired_cnt),
                static_cast<unsigned long long>(rem_delta.rem_squashed_cnt),
                static_cast<unsigned long long>(rem_delta.rem_cons_wait_cyc),
                static_cast<unsigned long long>(rem_delta.loc_iq_stall_cyc),
                static_cast<unsigned long long>(rem_delta.serial_phase_cyc));
  }

  if (!json_out.empty()) {
    std::ofstream ofs(json_out);
    if (!ofs.is_open()) {
      std::fprintf(stderr, "FAIL: cannot write %s\n", json_out.c_str());
      return 1;
    }
    ofs << std::fixed << std::setprecision(6);
    ofs << "{\n"
        << "  \"label\": \"" << JsonEscape(label) << "\",\n"
        << "  \"target\": \"" << TARGET_NAME << "\",\n"
        << "  \"mode\": \"" << JsonEscape(mode) << "\",\n"
        << "  \"mem_model\": \"" << JsonEscape(mem_model) << "\",\n"
        << "  \"dram_latency\": " << dram_latency << ",\n"
        << "  \"dual_hart\": " << (dual_hart ? "true" : "false") << ",\n"
        << "  \"fused\": " << (fused ? "true" : "false") << ",\n"
        << "  \"donor_en\": " << (donor_en ? "true" : "false") << ",\n"
        << "  \"pod_l0_en\": " << (pod_l0_en ? "true" : "false") << ",\n"
        << "  \"fuse_enter_cycles\": " << fuse_enter_cyc << ",\n"
        << "  \"makespan_total_cycles\": " << makespan_tot << ",\n"
        << "  \"makespan_timed_cycles\": " << makespan_tc << ",\n"
        << "  \"overlap_timed_cycles\": " << overlap_cyc << ",\n"
        << "  \"h0\": {\n"
        << "    \"bench\": \"" << JsonEscape(b0.name) << "\",\n"
        << "    \"tohost_ok\": " << (h0_tohost_ok ? "true" : "false") << ",\n"
        << "    \"sig_ok\": " << (h0_sig_ok ? "true" : "false") << ",\n"
        << "    \"win_ok\": " << (win0_ok ? "true" : "false") << ",\n"
        << "    \"timed_cycles\": " << h0_tc << ",\n"
        << "    \"timed_instret\": " << h0_ti << ",\n"
        << "    \"total_cycles\": " << h0_tot << ",\n"
        << "    \"win_start_cycle\": " << h0_ws << ",\n"
        << "    \"win_end_cycle\": " << h0_we << ",\n"
        << "    \"ipc\": " << (h0_tc ? (static_cast<double>(h0_ti) / static_cast<double>(h0_tc)) : 0.0) << ",\n"
        << "    \"imem_line_fetches\": " << sim.l2sys.hp[0].im_line_fetches << ",\n"
        << "    \"dmem_line_fetches\": " << sim.l2sys.hp[0].dm_line_fetches << ",\n"
        << "    \"dmem_dirty_wbs\": " << sim.l2sys.hp[0].dm_dirty_wbs << ",\n"
        << "    \"dmem_uncached_ops\": " << sim.l2sys.hp[0].dm_uncached_ops << ",\n"
        << "    \"dmem_line_lat\": {"
        << "\"count\": " << h0_l2lat.count << ", \"mean\": " << h0_l2lat.mean
        << ", \"p50\": " << h0_l2lat.p50 << ", \"p90\": " << h0_l2lat.p90
        << ", \"p99\": " << h0_l2lat.p99 << ", \"max\": " << h0_l2lat.pmax << "},\n"
        << "    \"tma_eff_width\": " << (win0_ok ? win0.core.eff_width() : 0) << ",\n"
        << "    \"tma_alloc_slots\": " << (win0_ok ? win0.core.alloc_slots() : 0) << ",\n"
        << "    \"tma_fe_bound_slots\": " << (win0_ok ? win0.core.fe_bound_slots() : 0) << ",\n"
        << "    \"tma_be_bound_slots\": " << (win0_ok ? win0.core.be_bound_slots() : 0) << ",\n"
        << "    \"tma_flush_slots\": " << (win0_ok ? win0.core.flush_slots() : 0) << ",\n"
        << "    \"tma_l1d_miss_cnt\": " << (win0_ok ? win0.core.l1d_miss_cnt() : 0) << ",\n"
        << "    \"diag_phys_sq_full\": " << (win0_ok ? win0.diag.phys_sq_full_cyc() : 0) << ",\n"
        << "    \"diag_phys_stf_full\": " << (win0_ok ? win0.diag.phys_st_fifo_full_cyc() : 0) << ",\n"
        << "    \"diag_phys_rob_full\": " << (win0_ok ? win0.diag.phys_rob_full_cyc() : 0) << ",\n"
        << "    \"diag_br_rec_fire\": " << (win0_ok ? win0.diag.br_rec_fire_cnt() : 0) << "\n"
        << "  },\n";

    ofs << "  \"h1\": {\n"
        << "    \"active\": " << (dual_hart ? "true" : "false") << ",\n"
        << "    \"bench\": \"" << (dual_hart ? JsonEscape(b1.name) : "") << "\",\n"
        << "    \"tohost_ok\": " << (h1_tohost_ok ? "true" : "false") << ",\n"
        << "    \"sig_ok\": " << (h1_sig_ok ? "true" : "false") << ",\n"
        << "    \"win_ok\": " << (h1_edge_ok ? "true" : "false") << ",\n"
        << "    \"timed_cycles\": " << h1_tc << ",\n"
        << "    \"timed_instret\": " << h1_ti << ",\n"
        << "    \"total_cycles\": " << h1_tot << ",\n"
        << "    \"win_start_cycle\": " << h1_ws << ",\n"
        << "    \"win_end_cycle\": " << h1_we << ",\n"
        << "    \"ipc\": " << (h1_tc ? (static_cast<double>(h1_ti) / static_cast<double>(h1_tc)) : 0.0) << ",\n"
        << "    \"imem_line_fetches\": " << sim.l2sys.hp[1].im_line_fetches << ",\n"
        << "    \"dmem_line_fetches\": " << sim.l2sys.hp[1].dm_line_fetches << ",\n"
        << "    \"dmem_dirty_wbs\": " << sim.l2sys.hp[1].dm_dirty_wbs << ",\n"
        << "    \"dmem_uncached_ops\": " << sim.l2sys.hp[1].dm_uncached_ops << ",\n"
        << "    \"dmem_line_lat\": {"
        << "\"count\": " << h1_l2lat.count << ", \"mean\": " << h1_l2lat.mean
        << ", \"p50\": " << h1_l2lat.p50 << ", \"p90\": " << h1_l2lat.p90
        << ", \"p99\": " << h1_l2lat.p99 << ", \"max\": " << h1_l2lat.pmax << "}\n"
        << "  },\n";

    ofs << "  \"remote_alu_telemetry\": {\n"
        << "    \"rem_ins_cnt\": " << rem_delta.rem_ins_cnt << ",\n"
        << "    \"rem_borrow_cnt\": " << rem_delta.rem_borrow_cnt << ",\n"
        << "    \"rem_retired_cnt\": " << rem_delta.rem_retired_cnt << ",\n"
        << "    \"rem_squashed_cnt\": " << rem_delta.rem_squashed_cnt << ",\n"
        << "    \"rem_cons_wait_cnt\": " << rem_delta.rem_cons_wait_cnt << ",\n"
        << "    \"rem_cons_wait_cyc\": " << rem_delta.rem_cons_wait_cyc << ",\n"
        << "    \"loc_iq_stall_cyc\": " << rem_delta.loc_iq_stall_cyc << ",\n"
        << "    \"serial_phase_cyc\": " << rem_delta.serial_phase_cyc << ",\n"
        << "    \"c0_local_exec\": " << rem_delta.c0_local_exec << ",\n"
        << "    \"c1_donor_exec\": " << rem_delta.c1_donor_exec << ",\n"
        << "    \"l0_b0_hits\": " << rem_delta.l0_b0_hits << ",\n"
        << "    \"l0_b1_hits\": " << rem_delta.l0_b1_hits << "\n"
        << "  },\n";

    ofs << "  \"shared_l2\": {\n"
        << "    \"capacity_kib\": 256,\n"
        << "    \"banks\": 4,\n"
        << "    \"sets_per_bank\": 256,\n"
        << "    \"ways\": 4,\n"
        << "    \"line_bytes\": 64,\n"
        << "    \"rtl_module\": \"mosaic_l2_coh_dir\",\n"
        << "    \"hits\": " << l2_hits << ",\n"
        << "    \"misses\": " << l2_misses << ",\n"
        << "    \"hit_rate_pct\": " << l2_hr << ",\n"
        << "    \"probes\": " << l2_probes << ",\n"
        << "    \"zero_hits\": " << l2_zero << ",\n"
        << "    \"comp_16b\": " << l2_c16 << ",\n"
        << "    \"comp_32b\": " << l2_c32 << ",\n"
        << "    \"fastlane_hits\": " << l2_fl << ",\n"
        << "    \"bank_conflict_cyc\": " << sim.l2sys.l2_bank_conflict_cyc << ",\n"
        << "    \"tl_a_stall_cyc_h0\": " << sim.l2sys.l2_tl_a_stall_cyc[0] << ",\n"
        << "    \"tl_a_stall_cyc_h1\": " << sim.l2sys.l2_tl_a_stall_cyc[1] << ",\n"
        << "    \"dram_rd_bursts\": " << sim.l2sys.dram_rd_bursts << ",\n"
        << "    \"dram_wr_bursts\": " << sim.l2sys.dram_wr_bursts << ",\n"
        << "    \"dram_rd_busy_cyc\": " << sim.l2sys.dram_rd_busy_cyc << ",\n"
        << "    \"dram_wr_busy_cyc\": " << sim.l2sys.dram_wr_busy_cyc << ",\n"
        << "    \"dram_rd_queue_wait_cyc\": " << sim.l2sys.dram_rd_queue_wait << ",\n"
        << "    \"dram_wr_queue_wait_cyc\": " << sim.l2sys.dram_wr_queue_wait << "\n"
        << "  }\n"
        << "}\n";
  }

  return (win0_ok && h0_edge_ok && h1_edge_ok) ? 0 : 1;
}
