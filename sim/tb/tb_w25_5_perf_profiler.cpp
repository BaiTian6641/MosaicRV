// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w25_5_perf_profiler.cpp -- Wave 25.5 Track 1 Cycle-Accurate
// Top-Down Microarchitecture Analysis (TMA) L1/L2 Performance Profiler
// across Monolithic W4 (`W4_STD_PROD`), `W4 Pod`, `W8 Pod`, and
// `W4/W8 Pod + MoXOR-L2` Cluster (`w4_cluster_top`).
//
// Compile-time targets:
//   - default / `-DPROF_TARGET_W4_POD` : `Vw4_pod_top` (W4 Pod & Monolithic W4)
//   - `-DPROF_TARGET_W8_POD`           : `Vw8_pod_top` (W8 Pod)
//   - `-DPROF_TARGET_CLUSTER`          : `Vw4_cluster_top` (W4/W8 Pod + MoXOR-L2)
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
#include <sstream>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <vector>

#if defined(PROF_TARGET_CLUSTER)
#include "Vw4_cluster_top.h"
#elif defined(PROF_TARGET_W8_POD)
#include "Vw8_pod_top.h"
#else
#include "Vw4_pod_top.h"
#endif

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint64_t kRamBase      = 0x80000000ull;
constexpr uint64_t kRamSize      = 0x00200000ull; // 2 MiB
constexpr uint64_t kSigAddr      = 0x80000400ull;
constexpr uint64_t kToHostAddr   = 0x80001000ull;
constexpr uint64_t kTelemCycles  = 0x800010D8ull;
constexpr uint64_t kTelemInstret = 0x800010E0ull;

constexpr uint8_t kFsFusedRun = 0x1Eu;

constexpr std::array<uint64_t, 4> kCoreMarkGoldenSig = {
    0x434f524500000000ull,
    0xe9f5e7141fd78e3aull,
    0x0000e71400000001ull,
    0x434f52454d41524bull,
};
constexpr std::array<uint64_t, 4> kDhrystoneGoldenSig = {
    0x4448525900170000ull,
    0x6b705f33111484ffull,
    0x000000c800000017ull,
    0x4448525953544f4eull,
};
constexpr std::array<uint64_t, 4> kFpVecGoldenSig = {
    0x4650564300050000ull,
    0x79706656cbb33240ull,
    0x000000050000001full,
    0x46505645434f4b31ull,
};
constexpr std::array<uint64_t, 4> kGeneralStressGoldenSig = {
    0x4753545200060000ull,
    0x9fc449154f6db2e6ull,
    0x000000060000003full,
    0x47454e5354524553ull,
};

template <typename T>
uint32_t ReadFlatWord32(const T& port, int idx) {
  if constexpr (std::is_integral_v<T>) {
    return static_cast<uint32_t>(
        (static_cast<uint64_t>(port) >> (32 * idx)) & 0xFFFFFFFFull);
  } else {
    return static_cast<uint32_t>(port[idx]);
  }
}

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

  uint64_t Get64(uint64_t addr) const {
    bool f = false;
    return Read64Aligned(addr, &f);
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
        buf[4] != 2u || buf[5] != 1u) {
      return false;
    }
    auto rd16 = [&](size_t o) -> uint16_t {
      return static_cast<uint16_t>(buf[o]) |
             (static_cast<uint16_t>(buf[o + 1]) << 8);
    };
    auto rd32 = [&](size_t o) -> uint32_t {
      return static_cast<uint32_t>(rd16(o)) |
             (static_cast<uint32_t>(rd16(o + 2)) << 16);
    };
    auto rd64 = [&](size_t o) -> uint64_t {
      return static_cast<uint64_t>(rd32(o)) |
             (static_cast<uint64_t>(rd32(o + 4)) << 32);
    };

    const uint64_t e_phoff = rd64(32);
    const uint16_t e_phentsize = rd16(54);
    const uint16_t e_phnum = rd16(56);

    Clear();
    for (uint16_t i = 0; i < e_phnum; i++) {
      const size_t ph = static_cast<size_t>(e_phoff + uint64_t(i) * e_phentsize);
      if (ph + 56 > buf.size()) return false;
      if (rd32(ph + 0) != 1u) continue;
      const uint64_t p_offset = rd64(ph + 8);
      const uint64_t p_vaddr  = rd64(ph + 16);
      const uint64_t p_paddr  = rd64(ph + 24);
      const uint64_t p_filesz = rd64(ph + 32);
      const uint64_t p_memsz  = rd64(ph + 40);
      const uint64_t load_addr =
          (p_paddr >= base && p_paddr < base + mem.size()) ? p_paddr : p_vaddr;
      if (!InRange(load_addr, p_memsz)) return false;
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

struct BenchElfSpec {
  std::string name;
  std::string elf_path;
  std::array<uint64_t, 4> golden_sig{};
  std::string unit_name;
};

double ComputeBenchScore(const BenchElfSpec& spec, uint64_t timed_cycles) {
  if (timed_cycles == 0) return 0.0;
  if (spec.name.find("coremark") != std::string::npos) {
    return 1.0e6 / static_cast<double>(timed_cycles);
  }
  if (spec.name.find("dhrystone") != std::string::npos) {
    return (200.0 * 1.0e6) / (1757.0 * static_cast<double>(timed_cycles));
  }
  if (spec.name.find("fp_vec") != std::string::npos) {
    return (5.0 * 1.0e6) / static_cast<double>(timed_cycles);
  }
  return (6.0 * 1.0e6) / static_cast<double>(timed_cycles);
}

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
  sig[3] = 0x494c50344d564543ULL;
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
  if (std::system(gcc_cmd.c_str()) != 0) return false;

  const std::string spike_cmd =
      "/Users/flare/mosaic-ref/install/bin/spike "
      "--isa=rv64gc_zicntr_zba_zbb_zbs_zicond_zcb "
      "--pc=0x80000000 -m0x80000000:0x200000 "
      "\"+signature=" + sig_path + "\" +signature-granularity=8 \"" + elf_path + "\"";
  if (std::system(spike_cmd.c_str()) != 0) return false;

  std::ifstream sifs(sig_path);
  if (!sifs.is_open()) return false;
  std::array<uint64_t, 4> gold{};
  for (size_t i = 0; i < 4; ++i) {
    std::string line;
    if (!std::getline(sifs, line)) return false;
    gold[i] = std::strtoull(line.c_str(), nullptr, 16);
  }
  if (gold[0] != 0x494c503400060000ull || gold[3] != 0x494c50344d564543ull) return false;

  out_spec->name = "ilp4_matvec_rva23";
  out_spec->elf_path = elf_path;
  out_spec->golden_sig = gold;
  out_spec->unit_name = "Iter/MHz";
  return true;
}

struct TmaProfileRecord {
  std::string target_label;
  std::string bench_name;
  std::string config_id;
  uint32_t eff_width = 0;
  bool is_fused = false;
  bool donor_en = false;
  bool pod_l0_en = false;
  int dmem_latency = 1;

  uint64_t timed_cycles = 0;
  uint64_t timed_instret = 0;
  double ipc = 0.0;
  double score_per_mhz = 0.0;

  // Core TMA counters [0..27]
  std::array<uint64_t, 28> c0_tma{};
  // Pod TMA counters [0..7]
  std::array<uint64_t, 8> pod_tma{};

  // Derived L1 TMA percentages (exact slot conservation = 100.0%)
  double l1_retiring_pct = 0.0;
  double l1_bad_spec_pct = 0.0;
  double l1_fe_bound_pct = 0.0;
  double l1_be_bound_pct = 0.0;

  // Pod / Donor / L0 / L2 boundary telemetry
  uint32_t c0_local_issue = 0;
  uint32_t c0_local_exec  = 0;
  uint32_t c0_local_wb    = 0;
  uint32_t c1_donor_issue = 0;
  uint32_t c1_donor_exec  = 0;
  uint32_t c1_donor_wb    = 0;
  double   donor_exec_share_pct = 0.0;
  uint32_t l0_b0_hits     = 0;
  uint32_t l0_b1_hits     = 0;
  uint64_t ext_dmem_reads = 0;
  uint64_t ext_dmem_writes = 0;

  // Cluster MoXOR-L2 counters (0 on non-cluster targets)
  uint32_t l2_hits           = 0;
  uint32_t l2_misses         = 0;
  uint32_t l2_probes         = 0;
  uint32_t l2_comp_16b       = 0;
  uint32_t l2_comp_32b       = 0;
  uint32_t l2_bank_conflicts = 0;
  uint32_t l2_tl_a_stalls    = 0;
  uint64_t axi_ar_bursts     = 0;
  uint64_t axi_aw_bursts     = 0;
};

bool FinalizeAndValidateTma(TmaProfileRecord* r) {
  const uint64_t active_cyc  = r->c0_tma[0];
  const uint64_t total_slots = r->c0_tma[2];
  const uint64_t alloc_slots = r->c0_tma[3];
  const uint64_t ret_uops    = r->c0_tma[4];
  const uint64_t flush_slots = r->c0_tma[5];
  const uint64_t fe_slots    = r->c0_tma[6];
  const uint64_t be_slots    = r->c0_tma[7];

  if (active_cyc == 0 || total_slots == 0) {
    std::fprintf(stderr, "FAIL [%s/%s]: TMA counters zero (ENABLE_TMA_PMU!=1?)\n",
                 r->bench_name.c_str(), r->config_id.c_str());
    return false;
  }
  const uint64_t sum_hw = alloc_slots + flush_slots + fe_slots + be_slots;
  if (sum_hw != total_slots || total_slots != uint64_t(r->eff_width) * active_cyc) {
    std::fprintf(stderr,
                 "FAIL [%s/%s]: L1 slot conservation violated! sum=%llu total=%llu eff_w=%u act=%llu\n",
                 r->bench_name.c_str(), r->config_id.c_str(),
                 static_cast<unsigned long long>(sum_hw),
                 static_cast<unsigned long long>(total_slots),
                 r->eff_width,
                 static_cast<unsigned long long>(active_cyc));
    return false;
  }

  const uint64_t retiring_slots = std::min(ret_uops, alloc_slots + flush_slots);
  const uint64_t bad_spec_slots = (alloc_slots + flush_slots) - retiring_slots;
  const double inv_tot = 100.0 / static_cast<double>(total_slots);
  r->l1_retiring_pct = static_cast<double>(retiring_slots) * inv_tot;
  r->l1_bad_spec_pct = static_cast<double>(bad_spec_slots) * inv_tot;
  r->l1_fe_bound_pct = static_cast<double>(fe_slots) * inv_tot;
  r->l1_be_bound_pct = static_cast<double>(be_slots) * inv_tot;
  return true;
}

void PrintTmaSummary(const TmaProfileRecord& r) {
  std::printf(
      "  [%-24s | %-22s] cyc=%7llu inst=%7llu IPC=%5.3f (%7.3f) | "
      "L1: Ret=%5.1f%% BadSpec=%5.1f%% (locSq=%llu dnrSq=%llu dnrFl=%llu) "
      "FE=%5.1f%% BE=%5.1f%% | "
      "L2_Core(ROB=%llu/%llu DQf=%llu IQ=%llu/%llu TMA20=%llu MD=%llu) "
      "L2_Mem(LQ=%llu SQ=%llu L1Dm=%llu L1DmCyc=%llu MSHRf=%llu RDQf=%llu maxBt=%llu) | "
      "Dnr=%5.1f%% L0=%u/%u",
      r.config_id.c_str(), r.bench_name.c_str(),
      static_cast<unsigned long long>(r.timed_cycles),
      static_cast<unsigned long long>(r.timed_instret),
      r.ipc, r.score_per_mhz,
      r.l1_retiring_pct, r.l1_bad_spec_pct,
      static_cast<unsigned long long>(r.c0_tma[10]),
      static_cast<unsigned long long>(r.c0_tma[11]),
      static_cast<unsigned long long>(r.c0_tma[9]),
      r.l1_fe_bound_pct, r.l1_be_bound_pct,
      static_cast<unsigned long long>(r.c0_tma[15]),
      static_cast<unsigned long long>(r.c0_tma[16]),
      static_cast<unsigned long long>(r.c0_tma[17]),
      static_cast<unsigned long long>(r.c0_tma[18]),
      static_cast<unsigned long long>(r.c0_tma[19]),
      static_cast<unsigned long long>(r.c0_tma[20]),
      static_cast<unsigned long long>(r.c0_tma[21]),
      static_cast<unsigned long long>(r.c0_tma[23]),
      static_cast<unsigned long long>(r.c0_tma[24]),
      static_cast<unsigned long long>(r.c0_tma[25]),
      static_cast<unsigned long long>(r.c0_tma[26]),
      static_cast<unsigned long long>(r.c0_tma[27]),
      static_cast<unsigned long long>(r.pod_tma[0]),
      static_cast<unsigned long long>(r.pod_tma[7]),
      r.donor_exec_share_pct, r.l0_b0_hits, r.l0_b1_hits);
  if (r.l2_hits + r.l2_misses > 0) {
    std::printf(" | MoXOR-L2(hit=%u miss=%u bconf=%u tlaStl=%u axiAR=%llu)",
                r.l2_hits, r.l2_misses, r.l2_bank_conflicts, r.l2_tl_a_stalls,
                static_cast<unsigned long long>(r.axi_ar_bursts));
  }
  std::printf("\n");
}

bool WriteJsonReport(const std::string& path,
                     const std::string& target_label,
                     const std::vector<TmaProfileRecord>& recs) {
  std::ofstream ofs(path);
  if (!ofs.is_open()) return false;
  ofs << "{\n  \"target\": \"" << target_label << "\",\n  \"runs\": [\n";
  for (size_t i = 0; i < recs.size(); ++i) {
    const auto& r = recs[i];
    ofs << "    {\n"
        << "      \"target\": \"" << r.target_label << "\",\n"
        << "      \"bench\": \"" << r.bench_name << "\",\n"
        << "      \"config\": \"" << r.config_id << "\",\n"
        << "      \"eff_width\": " << r.eff_width << ",\n"
        << "      \"is_fused\": " << (r.is_fused ? "true" : "false") << ",\n"
        << "      \"donor_en\": " << (r.donor_en ? "true" : "false") << ",\n"
        << "      \"pod_l0_en\": " << (r.pod_l0_en ? "true" : "false") << ",\n"
        << "      \"dmem_latency\": " << r.dmem_latency << ",\n"
        << "      \"timed_cycles\": " << r.timed_cycles << ",\n"
        << "      \"timed_instret\": " << r.timed_instret << ",\n"
        << "      \"ipc\": " << r.ipc << ",\n"
        << "      \"score_per_mhz\": " << r.score_per_mhz << ",\n"
        << "      \"l1_tma_pct\": {\n"
        << "        \"retiring\": " << r.l1_retiring_pct << ",\n"
        << "        \"bad_speculation\": " << r.l1_bad_spec_pct << ",\n"
        << "        \"frontend_bound\": " << r.l1_fe_bound_pct << ",\n"
        << "        \"backend_bound\": " << r.l1_be_bound_pct << "\n"
        << "      },\n"
        << "      \"c0_tma\": {\n"
        << "        \"active_cycles\": " << r.c0_tma[0] << ",\n"
        << "        \"total_slots\": " << r.c0_tma[2] << ",\n"
        << "        \"alloc_slots\": " << r.c0_tma[3] << ",\n"
        << "        \"retire_uops\": " << r.c0_tma[4] << ",\n"
        << "        \"flush_slots\": " << r.c0_tma[5] << ",\n"
        << "        \"fe_bound_slots\": " << r.c0_tma[6] << ",\n"
        << "        \"be_bound_slots\": " << r.c0_tma[7] << ",\n"
        << "        \"local_flush_cyc\": " << r.c0_tma[8] << ",\n"
        << "        \"donor_flush_cyc\": " << r.c0_tma[9] << ",\n"
        << "        \"local_squashed_uops\": " << r.c0_tma[10] << ",\n"
        << "        \"donor_squashed_uops\": " << r.c0_tma[11] << ",\n"
        << "        \"fe_empty_cyc\": " << r.c0_tma[12] << ",\n"
        << "        \"fe_icache_miss_cyc\": " << r.c0_tma[13] << ",\n"
        << "        \"fe_bpu_bubble_cyc\": " << r.c0_tma[14] << ",\n"
        << "        \"rob_full_core_cyc\": " << r.c0_tma[15] << ",\n"
        << "        \"rob_full_mem_cyc\": " << r.c0_tma[16] << ",\n"
        << "        \"disp_q_full_cyc\": " << r.c0_tma[17] << ",\n"
        << "        \"local_iq_full_cyc\": " << r.c0_tma[18] << ",\n"
        << "        \"donor_iq_full_cyc\": " << r.c0_tma[19] << ",\n"
        << "        \"prf_or_dep_stall_cyc\": " << r.c0_tma[20] << ",\n"
        << "        \"muldiv_fp_busy_cyc\": " << r.c0_tma[21] << ",\n"
        << "        \"xslice_wakeup_events\": " << r.c0_tma[22] << ",\n"
        << "        \"lq_full_cyc\": " << r.c0_tma[23] << ",\n"
        << "        \"sq_full_cyc\": " << r.c0_tma[24] << ",\n"
        << "        \"l1d_miss_cnt\": " << r.c0_tma[25] << ",\n"
        << "        \"l1d_miss_inflight_cyc\": " << r.c0_tma[26] << ",\n"
        << "        \"mshr_full_cyc\": " << r.c0_tma[27] << "\n"
        << "      },\n"
        << "      \"pod_tma\": {\n"
        << "        \"l0a_rdq_full_cyc\": " << r.pod_tma[0] << ",\n"
        << "        \"tile_l0_hit_cnt\": " << r.pod_tma[1] << ",\n"
        << "        \"tile_l0_miss_cnt\": " << r.pod_tma[2] << ",\n"
        << "        \"tile_l0_bubble_cyc\": " << r.pod_tma[3] << ",\n"
        << "        \"donor_credit_stall_cyc\": " << r.pod_tma[4] << ",\n"
        << "        \"cross_slice_wu_cyc\": " << r.pod_tma[5] << ",\n"
        << "        \"donor_br_redir_cnt\": " << r.pod_tma[6] << ",\n"
        << "        \"l0a_max_inflight_beats\": " << r.pod_tma[7] << "\n"
        << "      },\n"
        << "      \"backend_split\": {\n"
        << "        \"c0_local_issue\": " << r.c0_local_issue << ",\n"
        << "        \"c0_local_exec\": " << r.c0_local_exec << ",\n"
        << "        \"c0_local_wb\": " << r.c0_local_wb << ",\n"
        << "        \"c1_donor_issue\": " << r.c1_donor_issue << ",\n"
        << "        \"c1_donor_exec\": " << r.c1_donor_exec << ",\n"
        << "        \"c1_donor_wb\": " << r.c1_donor_wb << ",\n"
        << "        \"donor_exec_share_pct\": " << r.donor_exec_share_pct << ",\n"
        << "        \"l0_b0_hits\": " << r.l0_b0_hits << ",\n"
        << "        \"l0_b1_hits\": " << r.l0_b1_hits << ",\n"
        << "        \"ext_dmem_reads\": " << r.ext_dmem_reads << ",\n"
        << "        \"ext_dmem_writes\": " << r.ext_dmem_writes << "\n"
        << "      },\n"
        << "      \"moxor_l2\": {\n"
        << "        \"hits\": " << r.l2_hits << ",\n"
        << "        \"misses\": " << r.l2_misses << ",\n"
        << "        \"probes\": " << r.l2_probes << ",\n"
        << "        \"comp_16b\": " << r.l2_comp_16b << ",\n"
        << "        \"comp_32b\": " << r.l2_comp_32b << ",\n"
        << "        \"bank_conflicts\": " << r.l2_bank_conflicts << ",\n"
        << "        \"tl_a_stalls\": " << r.l2_tl_a_stalls << ",\n"
        << "        \"axi_ar_bursts\": " << r.axi_ar_bursts << ",\n"
        << "        \"axi_aw_bursts\": " << r.axi_aw_bursts << "\n"
        << "      }\n"
        << "    }" << (i + 1 < recs.size() ? "," : "") << "\n";
  }
  ofs << "  ]\n}\n";
  return true;
}

#if !defined(PROF_TARGET_CLUSTER)

// ============================================================================
// Direct Pod / Monolithic W4 Harness (`Vw4_pod_top` or `Vw8_pod_top`)
// ============================================================================
#if defined(PROF_TARGET_W8_POD)
using PodDut = Vw8_pod_top;
constexpr const char* kDefaultTargetLabel = "W8_POD";
#else
using PodDut = Vw4_pod_top;
constexpr const char* kDefaultTargetLabel = "W4_POD";
#endif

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

struct PodProfSim {
  PodDut dut;
  FlatRam ram0;
  FlatRam ram1;
  BusQueue im0, dm0, im1, dm1, sh_dm;
  uint64_t cycle = 0;

  uint8_t core_en = 1;
  bool cache_en = true;
  bool fused_donor_exec_en = true;
  bool pod_l0_en = true;
  bool fuse_req = false;
  bool split_req = false;
  bool sw_coop_ack = false;

  PodProfSim() {
    im0.ram = &ram0; dm0.ram = &ram0;
    im1.ram = &ram1; dm1.ram = &ram1;
    sh_dm.ram = &ram0;
  }

  void Reset(int dmem_latency) {
    im0.Reset(); dm0.Reset(); im1.Reset(); dm1.Reset(); sh_dm.Reset();
    dm0.latency = dmem_latency;
    dm1.latency = dmem_latency;
    sh_dm.latency = dmem_latency;
    cycle = 0;
    dut.clk_i = 0;
    dut.rst_ni = 0;
    dut.safety_rst_ni = 0;
    dut.dft_rst_bypass_i = 0;
    dut.dft_rst_ni = 1;
    dut.eval();
    for (int i = 0; i < 8; i++) StepRaw(true);
    for (int i = 0; i < 4; i++) StepRaw(false);
  }

  void Step() { StepRaw(false); }

  void StepRaw(bool in_rst) {
    dut.rst_ni = in_rst ? 0 : 1;
    dut.safety_rst_ni = in_rst ? 0 : 1;
    dut.dft_rst_bypass_i = 0;
    dut.dft_rst_ni = 1;

    dut.core_en_i = core_en;
    dut.cache_en_i = cache_en ? 1 : 0;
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

    dut.c0_ext_write_valid_i = 0;
    dut.c0_ext_write_addr_i = 0;
    dut.c0_ext_write_bytes_i = 0;
    dut.c0_snoop_inv_all_i = 0;
    dut.c1_ext_write_valid_i = 0;
    dut.c1_ext_write_addr_i = 0;
    dut.c1_ext_write_bytes_i = 0;
    dut.c1_snoop_inv_all_i = 0;
    dut.ext_dma_req_valid_i = 0;
    dut.ext_dma_req_addr_i = 0;
    dut.ext_dma_req_wdata_i = 0;
    dut.ext_dma_req_wstrb_i = 0;

    const bool active = !in_rst && (dut.rst_sync_o == 0);
    dut.c0_imem_req_ready_i = active ? 1 : 0;
    dut.c1_imem_req_ready_i = active ? 1 : 0;
    dut.c0_dmem_req_ready_i = active ? 1 : 0;
    dut.c1_dmem_req_ready_i = active ? 1 : 0;
    dut.sh_dmem_req_ready_i = 0;

    auto drive_im = [&](const BusQueue& q, CData& v, QData& rd, CData& f,
                        auto& id, auto& ep, CData& len) {
      using IdT = std::remove_reference_t<decltype(id)>;
      using EpT = std::remove_reference_t<decltype(ep)>;
      if (active && q.HasRsp()) {
        const auto& r = q.Front();
        v = 1; rd = r.rdata; f = r.fault ? 1 : 0;
        id = static_cast<IdT>(r.id); ep = static_cast<EpT>(r.epoch);
        len = static_cast<CData>(r.len);
      } else {
        v = 0; rd = 0; f = 0; id = 0; ep = 0; len = 4;
      }
    };
    auto drive_dm = [&](const BusQueue& q, CData& v, QData& rd, CData& f) {
      if (active && q.HasRsp()) {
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
    drive_dm(dm0, dut.c0_dmem_rsp_valid_i, dut.c0_dmem_rsp_rdata_i, dut.c0_dmem_rsp_fault_i);
    drive_dm(dm1, dut.c1_dmem_rsp_valid_i, dut.c1_dmem_rsp_rdata_i, dut.c1_dmem_rsp_fault_i);
    dut.sh_dmem_rsp_valid_i = 0;
    dut.sh_dmem_rsp_rdata_i = 0;
    dut.sh_dmem_rsp_fault_i = 0;

    dut.eval();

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
    }

    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
    if (!in_rst) ++cycle;
  }
};

bool RunPodProfilePoint(PodProfSim& sim,
                        const std::string& target_label,
                        const BenchElfSpec& spec,
                        const std::string& config_id,
                        bool fused_mode,
                        bool donor_en,
                        bool l0_en,
                        int dmem_latency,
                        TmaProfileRecord* out) {
  sim.cache_en = true;
  sim.fused_donor_exec_en = donor_en;
  sim.pod_l0_en = l0_en;
  sim.fuse_req = false;
  sim.split_req = false;
  sim.sw_coop_ack = false;

  if (!sim.ram0.LoadElf64(spec.elf_path)) return false;
  sim.ram1.Clear();

  if (fused_mode) {
    sim.core_en = 0;
    sim.Reset(dmem_latency);
    sim.fuse_req = true;
    sim.sw_coop_ack = true;
    bool entered = false;
    for (int i = 0; i < 600; i++) {
      sim.Step();
      if (sim.dut.dcls_active_mode_o == 1 &&
          sim.dut.dcls_fsm_state_code_o == kFsFusedRun) {
        entered = true;
        break;
      }
    }
    if (!entered) {
      std::fprintf(stderr, "FAIL [%s/%s]: failed to enter FS_FUSED_RUN\n",
                   spec.name.c_str(), config_id.c_str());
      return false;
    }
    sim.fuse_req = false;
    sim.sw_coop_ack = false;
    sim.core_en = 3;
    // Settle DNR_IDLE -> DNR_ACTIVE (2 cycles) so 100% of profiled active cycles run at eff_width!
    for (int i = 0; i < 4; i++) sim.Step();
  } else {
    sim.core_en = 1;
    sim.Reset(dmem_latency);
  }

  std::array<uint32_t, 28> base_c0{};
  std::array<uint32_t, 8>  base_pod{};
  for (int i = 0; i < 28; i++) base_c0[i] = ReadFlatWord32(sim.dut.c0_tma_pmu_flat_o, i);
  for (int i = 0; i < 8;  i++) base_pod[i] = ReadFlatWord32(sim.dut.pod_tma_pmu_flat_o, i);

  const uint32_t base_c0_iss = sim.dut.c0_local_issue_cnt_o;
  const uint32_t base_c0_exe = sim.dut.c0_local_exec_cnt_o;
  const uint32_t base_c0_wb  = sim.dut.c0_local_wb_cnt_o;
  const uint32_t base_c1_iss = sim.dut.c1_donor_issue_cnt_o;
  const uint32_t base_c1_exe = sim.dut.c1_donor_exec_cnt_o;
  const uint32_t base_c1_wb  = sim.dut.c1_donor_wb_cnt_o;
  const uint32_t base_b0_hit = sim.dut.l0_bank0_hits_o;
  const uint32_t base_b1_hit = sim.dut.l0_bank1_hits_o;
  const uint64_t base_dm_rds = sim.dm0.rd_txns + sim.dm1.rd_txns;
  const uint64_t base_dm_wrs = sim.dm0.wr_txns + sim.dm1.wr_txns;

  constexpr uint64_t kMaxCyc = 1500000;
  while (sim.cycle < kMaxCyc && !sim.ram0.tohost_written) {
    sim.Step();
  }
  if (!sim.ram0.tohost_written || sim.ram0.tohost_val != 1) {
    std::fprintf(stderr, "FAIL [%s/%s]: timeout/tohost=0x%llx pc=0x%llx commits=%u\n",
                 spec.name.c_str(), config_id.c_str(),
                 static_cast<unsigned long long>(sim.ram0.tohost_val),
                 static_cast<unsigned long long>(sim.dut.c0_arch_pc_o),
                 sim.dut.c0_commit_ctr_o);
    return false;
  }
  const std::string tag = spec.name + ":" + config_id;
  if (!CheckSig(sim.ram0, spec.golden_sig, tag.c_str())) return false;

  const uint64_t tc0 = sim.ram0.Get64(kTelemCycles);
  const uint64_t ti0 = sim.ram0.Get64(kTelemInstret);
  if (tc0 == 0 || ti0 == 0) return false;

  TmaProfileRecord r;
  r.target_label  = target_label;
  r.bench_name    = spec.name;
  r.config_id     = config_id;
  r.is_fused      = fused_mode;
  r.donor_en      = donor_en;
  r.pod_l0_en     = l0_en;
  r.dmem_latency  = dmem_latency;
  r.timed_cycles  = tc0;
  r.timed_instret = ti0;
  r.ipc           = static_cast<double>(ti0) / static_cast<double>(tc0);
  r.score_per_mhz = ComputeBenchScore(spec, tc0);

  r.c0_tma[1]  = ReadFlatWord32(sim.dut.c0_tma_pmu_flat_o, 1);
  r.eff_width  = r.c0_tma[1] ? static_cast<uint32_t>(r.c0_tma[1])
                             : static_cast<uint32_t>(sim.dut.fusion_effective_width_o);
  for (int i = 0; i < 28; i++) {
    if (i == 1) continue;
    r.c0_tma[i] = static_cast<uint32_t>(ReadFlatWord32(sim.dut.c0_tma_pmu_flat_o, i) - base_c0[i]);
  }
  for (int i = 0; i < 7; i++) {
    r.pod_tma[i] = static_cast<uint32_t>(ReadFlatWord32(sim.dut.pod_tma_pmu_flat_o, i) - base_pod[i]);
  }
  r.pod_tma[7] = ReadFlatWord32(sim.dut.pod_tma_pmu_flat_o, 7);

  r.c0_local_issue = sim.dut.c0_local_issue_cnt_o - base_c0_iss;
  r.c0_local_exec  = sim.dut.c0_local_exec_cnt_o  - base_c0_exe;
  r.c0_local_wb    = sim.dut.c0_local_wb_cnt_o    - base_c0_wb;
  r.c1_donor_issue = sim.dut.c1_donor_issue_cnt_o - base_c1_iss;
  r.c1_donor_exec  = sim.dut.c1_donor_exec_cnt_o  - base_c1_exe;
  r.c1_donor_wb    = sim.dut.c1_donor_wb_cnt_o    - base_c1_wb;
  const double tot = static_cast<double>(r.c0_local_exec) + static_cast<double>(r.c1_donor_exec);
  r.donor_exec_share_pct = (tot > 0.0) ? (100.0 * static_cast<double>(r.c1_donor_exec) / tot) : 0.0;
  r.l0_b0_hits     = sim.dut.l0_bank0_hits_o - base_b0_hit;
  r.l0_b1_hits     = sim.dut.l0_bank1_hits_o - base_b1_hit;
  r.ext_dmem_reads = (sim.dm0.rd_txns + sim.dm1.rd_txns) - base_dm_rds;
  r.ext_dmem_writes = (sim.dm0.wr_txns + sim.dm1.wr_txns) - base_dm_wrs;

  if (!FinalizeAndValidateTma(&r)) return false;
  PrintTmaSummary(r);
  *out = r;
  return true;
}

#else // defined(PROF_TARGET_CLUSTER)

// ============================================================================
// Cluster + MoXOR-L2 Harness (`Vw4_cluster_top`, 64-bit 8-beat AXI4 DRAM)
// ============================================================================
constexpr const char* kDefaultTargetLabel = "CLUSTER_MOXOR_L2";

struct Axi4DramModel {
  FlatRam ram;
  int dram_latency = 24;
  bool     rd_active = false;
  int      rd_wait   = 0;
  uint8_t  rd_id     = 0;
  uint64_t rd_addr   = 0;
  uint8_t  rd_len    = 0;
  uint8_t  rd_burst  = 1;
  uint8_t  rd_beat   = 0;

  bool     wr_aw_got = false;
  bool     wr_b_pend = false;
  int      wr_wait   = 0;
  uint8_t  wr_id     = 0;
  uint64_t wr_addr   = 0;
  uint8_t  wr_burst  = 1;
  uint8_t  wr_beat   = 0;

  uint64_t ar_total_cnt = 0;
  uint64_t aw_total_cnt = 0;

  void ResetState(int lat) {
    dram_latency = std::max(1, lat);
    rd_active = wr_aw_got = wr_b_pend = false;
    rd_wait = wr_wait = 0;
    rd_beat = wr_beat = 0;
    ar_total_cnt = aw_total_cnt = 0;
  }

  static uint64_t BeatAddr(uint64_t base_addr, uint8_t burst, uint8_t beat) {
    if (burst == 2u) {
      const uint64_t line = base_addr & ~63ull;
      const uint64_t word = ((base_addr >> 3) + beat) & 7ull;
      return line | (word << 3);
    }
    return (base_addr & ~7ull) + static_cast<uint64_t>(beat) * 8ull;
  }

  void DriveComb(Vw4_cluster_top& dut) {
    const bool r_ready_now = rd_active && (rd_wait <= 0);
    dut.m_axi_arready_i = rd_active ? 0 : 1;
    dut.m_axi_rvalid_i  = r_ready_now ? 1 : 0;
    dut.m_axi_rid_i     = rd_id;
    bool fault = false;
    dut.m_axi_rdata_i   = r_ready_now
                          ? ram.Read64Aligned(BeatAddr(rd_addr, rd_burst, rd_beat), &fault)
                          : 0ull;
    dut.m_axi_rresp_i   = fault ? 2 : 0;
    dut.m_axi_rlast_i   = (r_ready_now && (rd_beat == rd_len)) ? 1 : 0;

    dut.m_axi_awready_i = (!wr_aw_got && !wr_b_pend) ? 1 : 0;
    dut.m_axi_wready_i  = (wr_aw_got && !wr_b_pend) ? 1 : 0;
    dut.m_axi_bvalid_i  = (wr_b_pend && wr_wait <= 0) ? 1 : 0;
    dut.m_axi_bid_i     = wr_id;
    dut.m_axi_bresp_i   = 0;
  }

  void StepPosedge(const Vw4_cluster_top& dut) {
    if (!rd_active && dut.m_axi_arvalid_o && dut.m_axi_arready_i) {
      rd_active = true;
      rd_wait   = dram_latency - 1;
      rd_id     = dut.m_axi_arid_o;
      rd_addr   = dut.m_axi_araddr_o;
      rd_len    = dut.m_axi_arlen_o;
      rd_burst  = dut.m_axi_arburst_o;
      rd_beat   = 0;
      ++ar_total_cnt;
    } else if (rd_active) {
      if (rd_wait > 0) {
        --rd_wait;
      } else if (dut.m_axi_rvalid_i && dut.m_axi_rready_o) {
        if (rd_beat == rd_len) {
          rd_active = false;
        } else {
          ++rd_beat;
        }
      }
    }

    if (!wr_aw_got && !wr_b_pend && dut.m_axi_awvalid_o && dut.m_axi_awready_i) {
      wr_aw_got = true;
      wr_id     = dut.m_axi_awid_o;
      wr_addr   = dut.m_axi_awaddr_o;
      wr_burst  = dut.m_axi_awburst_o;
      wr_beat   = 0;
      ++aw_total_cnt;
    }
    if (wr_aw_got && !wr_b_pend && dut.m_axi_wvalid_o && dut.m_axi_wready_i) {
      ram.Write64Strobe(BeatAddr(wr_addr, wr_burst, wr_beat),
                        dut.m_axi_wdata_o, dut.m_axi_wstrb_o);
      if (dut.m_axi_wlast_o) {
        wr_aw_got = false;
        wr_b_pend = true;
        wr_wait   = 1;
      } else {
        ++wr_beat;
      }
    } else if (wr_b_pend) {
      if (wr_wait > 0) {
        --wr_wait;
      } else if (dut.m_axi_bvalid_i && dut.m_axi_bready_o) {
        wr_b_pend = false;
      }
    }
  }
};

struct ClusterProfSim {
  Vw4_cluster_top dut;
  Axi4DramModel dram;
  uint64_t cycle = 0;

  uint8_t pod_core_en = 1;
  bool pod_fuse_req = false;
  bool pod_split_req = false;
  bool pod_l0_en = true;
  bool pod_donor_en = true;

  bool ext_snoop_valid = false;
  bool ext_snoop_all   = false;
  uint64_t ext_snoop_pa = 0;

  void Reset(int dram_latency) {
    dram.ResetState(dram_latency);
    cycle = 0;
    ext_snoop_valid = false;
    ext_snoop_all   = false;
    ext_snoop_pa    = 0;
    dut.clk_i = 0;
    dut.rst_ni = 0;
    dut.safety_rst_n_i = 0;
    dut.scan_en_i = 0;
    dut.test_mode_i = 0;
    dut.dft_rst_bypass_i = 0;
    dut.cache_en_i = 1;
    dut.fab_dyn_i = 0;
    dut.fab_sched_mode_i = 0;
    dut.fe_bpu_en_i = 1;
    dut.fe_fast_fetch_en_i = 1;
    dut.ztso_force_en_i = 0;
    dut.pg16k_en_i = 0;
    dut.ras_mode_i = 0;
    dut.xver_skew_sel_i = 0;
    dut.xver_audit_check_i = 0;
    dut.xver_audit_reset_i = 0;
    dut.xver_audit_group_b_i = 0;
    dut.xver_scrub_ack_i = 0;
    dut.xver_inj_core_mask_i = 0;
    dut.xver_inj_data_xor_i = 0;
    dut.sentinel_en_i = 1;
    dut.sentinel_wdg_limit_i = 0xFFFu;
    dut.sentinel_inj_en_i = 0;
    dut.sentinel_inj_sel_i = 0;
    dut.sentinel_inj_dr_seu_i = 0;
    dut.rtc_tick_i = 1;
    dut.rtc_clk_i = 0;
    dut.rtc_rst_n_i = 1;
    dut.ext_irq_src_i = 0;
    dut.ext_irq_edge_i = 0;
    dut.imsic_csr_req_valid_i = 0;
    dut.imsic_csr_req_op_i = 0;
    dut.imsic_csr_req_hart_i = 0;
    dut.imsic_csr_req_file_i = 0;
    dut.imsic_csr_req_iselect_i = 0;
    dut.imsic_csr_req_wdata_i = 0;
    dut.imsic_topei_claim_valid_i = 0;
    dut.imsic_topei_claim_hart_i = 0;
    dut.imsic_topei_claim_file_i = 0;
    dut.imsic_vgein_flat_i = 0;
    dut.jtag_tck_i = 0;
    dut.jtag_trst_n_i = 0;
    dut.jtag_tms_i = 1;
    dut.jtag_tdi_i = 0;
    dut.uart_tx_ready_i = 1;
    dut.uart_rx_valid_i = 0;
    dut.uart_rx_data_i = 0;
    dut.virtio_dma_req_ready_i = 1;
    dut.virtio_dma_rsp_valid_i = 0;
    dut.virtio_dma_rsp_rdata_i = 0;
    dut.virtio_dma_rsp_err_i = 0;
    dut.virtio_desc_ready_i = 1;
    dut.virtio_used_valid_i = 0;
    dut.virtio_used_queue_i = 0;
    dut.virtio_used_id_i = 0;
    dut.virtio_used_len_i = 0;
    dut.ext_snoop_inv_valid_i = 0;
    dut.ext_snoop_inv_all_i = 0;
    dut.ext_snoop_inv_pa_i = 0;
    for (int i = 0; i < 8; i++) StepRaw(true);
    for (int i = 0; i < 4; i++) StepRaw(false);
  }

  void Step() { StepRaw(false); }

  void StepRaw(bool in_rst) {
    dut.rst_ni = in_rst ? 0 : 1;
    dut.safety_rst_n_i = in_rst ? 0 : 1;
    dut.pod_core_en_i = pod_core_en;
    dut.pod_fuse_req_i = pod_fuse_req ? 1 : 0;
    dut.pod_split_req_i = pod_split_req ? 1 : 0;
    dut.pod_l0_en_i = pod_l0_en ? 1 : 0;
    dut.pod_donor_exec_en_i = pod_donor_en ? 1 : 0;
    dut.ext_snoop_inv_valid_i = ext_snoop_valid ? 1 : 0;
    dut.ext_snoop_inv_all_i   = ext_snoop_all   ? 1 : 0;
    dut.ext_snoop_inv_pa_i    = ext_snoop_pa;
    dram.DriveComb(dut);
    dut.eval();
    if (!in_rst) {
      dram.StepPosedge(dut);
    }
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dram.DriveComb(dut);
    dut.eval();
    if (!in_rst) ++cycle;
  }

  void FlushDirtyL2LineToDram(uint64_t line_pa) {
    ext_snoop_pa    = line_pa & ~63ull;
    ext_snoop_valid = true;
    Step();
    ext_snoop_valid = false;
    ext_snoop_pa    = 0;
    for (int i = 0; i < 400; i++) {
      Step();
      if (dut.ext_snoop_busy_o == 0 && !dram.wr_aw_got && !dram.wr_b_pend) break;
    }
    for (int i = 0; i < 8; i++) Step();
  }
};

bool RunClusterProfilePoint(ClusterProfSim& sim,
                            const std::string& target_label,
                            const BenchElfSpec& spec,
                            const std::string& config_id,
                            bool fused_mode,
                            bool donor_en,
                            bool l0_en,
                            int dram_latency,
                            TmaProfileRecord* out) {
  sim.pod_donor_en = donor_en;
  sim.pod_l0_en = l0_en;
  sim.pod_fuse_req = false;
  sim.pod_split_req = false;

  if (!sim.dram.ram.LoadElf64(spec.elf_path)) return false;

  if (fused_mode) {
    sim.pod_core_en = 0;
    sim.Reset(dram_latency);
    sim.pod_fuse_req = true;
    bool entered = false;
    for (int i = 0; i < 600; i++) {
      sim.Step();
      if (sim.dut.pod0_fusion_active_o != 0) {
        entered = true;
        break;
      }
    }
    if (!entered) {
      std::fprintf(stderr, "FAIL [%s/%s]: cluster pod0 did not enter FUSED mode\n",
                   spec.name.c_str(), config_id.c_str());
      return false;
    }
    sim.pod_fuse_req = false;
    sim.pod_core_en = 3;
    for (int i = 0; i < 4; i++) sim.Step();
  } else {
    sim.pod_core_en = 0;
    sim.Reset(dram_latency);
    // Allow 1024-entry SYNC_PRED_SRAM BPU hardware scrub to finish before enabling Core 0
    for (int i = 0; i < 300; i++) sim.Step();
    sim.pod_core_en = 1;
    for (int i = 0; i < 4; i++) sim.Step();
  }

  std::array<uint32_t, 28> base_c0{};
  std::array<uint32_t, 8>  base_pod{};
  for (int i = 0; i < 28; i++) base_c0[i] = ReadFlatWord32(sim.dut.pod0_c0_tma_pmu_flat_o, i);
  for (int i = 0; i < 8;  i++) base_pod[i] = ReadFlatWord32(sim.dut.pod0_pod_tma_pmu_flat_o, i);

  const uint32_t base_c0_iss = sim.dut.pod0_c0_local_issue_cnt_o;
  const uint32_t base_c0_exe = sim.dut.pod0_c0_local_exec_cnt_o;
  const uint32_t base_c0_wb  = sim.dut.pod0_c0_local_wb_cnt_o;
  const uint32_t base_c1_iss = sim.dut.pod0_c1_donor_issue_cnt_o;
  const uint32_t base_c1_exe = sim.dut.pod0_c1_donor_exec_cnt_o;
  const uint32_t base_c1_wb  = sim.dut.pod0_c1_donor_wb_cnt_o;
  const uint32_t base_b0_hit = sim.dut.pod0_l0_bank0_hits_o;
  const uint32_t base_b1_hit = sim.dut.pod0_l0_bank1_hits_o;

  const uint32_t base_l2_hit  = sim.dut.l2_total_hits_o;
  const uint32_t base_l2_miss = sim.dut.l2_total_misses_o;
  const uint32_t base_l2_prb  = sim.dut.l2_total_probes_o;
  const uint32_t base_l2_c16  = sim.dut.l2_total_comp_16b_o;
  const uint32_t base_l2_c32  = sim.dut.l2_total_comp_32b_o;
  const uint32_t base_l2_bcnf = sim.dut.l2_total_bank_conflicts_o;
  const uint32_t base_l2_stls = sim.dut.l2_total_tl_a_stalls_o;
  const uint64_t base_ar      = sim.dram.ar_total_cnt;
  const uint64_t base_aw      = sim.dram.aw_total_cnt;

  auto read_c0_pc = [&]() -> uint64_t {
    return (static_cast<uint64_t>(ReadFlatWord32(sim.dut.core_arch_pc_flat_o, 1)) << 32) |
           static_cast<uint64_t>(ReadFlatWord32(sim.dut.core_arch_pc_flat_o, 0));
  };
  auto read_c0_commits = [&]() -> uint32_t {
    return ReadFlatWord32(sim.dut.core_commit_ctr_flat_o, 0);
  };

  auto is_self_jump_pc = [&](uint64_t pc) -> bool {
    if (pc < kRamBase || (pc - kRamBase) + 4ull > sim.dram.ram.mem.size()) return false;
    const size_t off = static_cast<size_t>(pc - kRamBase);
    const uint16_t hw = static_cast<uint16_t>(sim.dram.ram.mem[off]) |
                        (static_cast<uint16_t>(sim.dram.ram.mem[off + 1]) << 8);
    if (hw == 0xa001u) return true; // c.j 0 (_bench_park)
    const uint32_t w = static_cast<uint32_t>(hw) |
                       (static_cast<uint32_t>(sim.dram.ram.mem[off + 2]) << 16) |
                       (static_cast<uint32_t>(sim.dram.ram.mem[off + 3]) << 24);
    return (w == 0x0000006fu); // j 0 (_bench_park)
  };

  constexpr uint64_t kMaxCyc = 3500000;
  uint32_t last_commits = read_c0_commits();
  uint32_t park_hits    = 0;
  bool     parked_in_l2 = false;

  while (sim.cycle < kMaxCyc && !sim.dram.ram.tohost_written) {
    sim.Step();
    const uint32_t cur_commits = read_c0_commits();
    if (cur_commits != last_commits) {
      const uint64_t cur_pc = read_c0_pc();
      if (is_self_jump_pc(cur_pc)) {
        park_hits += (cur_commits - last_commits);
        if (park_hits >= 16u) {
          parked_in_l2 = true;
          break;
        }
      }
      last_commits = cur_commits;
    }
  }

  // Snapshot all TMA, Pod, MoXOR-L2, and AXI4 telemetry BEFORE post-run snoop drain!
  std::array<uint32_t, 28> end_c0{};
  std::array<uint32_t, 8>  end_pod{};
  for (int i = 0; i < 28; i++) end_c0[i] = ReadFlatWord32(sim.dut.pod0_c0_tma_pmu_flat_o, i);
  for (int i = 0; i < 8;  i++) end_pod[i] = ReadFlatWord32(sim.dut.pod0_pod_tma_pmu_flat_o, i);
  const uint32_t end_c0_iss  = sim.dut.pod0_c0_local_issue_cnt_o;
  const uint32_t end_c0_exe  = sim.dut.pod0_c0_local_exec_cnt_o;
  const uint32_t end_c0_wb   = sim.dut.pod0_c0_local_wb_cnt_o;
  const uint32_t end_c1_iss  = sim.dut.pod0_c1_donor_issue_cnt_o;
  const uint32_t end_c1_exe  = sim.dut.pod0_c1_donor_exec_cnt_o;
  const uint32_t end_c1_wb   = sim.dut.pod0_c1_donor_wb_cnt_o;
  const uint32_t end_b0_hit  = sim.dut.pod0_l0_bank0_hits_o;
  const uint32_t end_b1_hit  = sim.dut.pod0_l0_bank1_hits_o;
  const uint32_t end_l2_hit  = sim.dut.l2_total_hits_o;
  const uint32_t end_l2_miss = sim.dut.l2_total_misses_o;
  const uint32_t end_l2_prb  = sim.dut.l2_total_probes_o;
  const uint32_t end_l2_c16  = sim.dut.l2_total_comp_16b_o;
  const uint32_t end_l2_c32  = sim.dut.l2_total_comp_32b_o;
  const uint32_t end_l2_bcnf = sim.dut.l2_total_bank_conflicts_o;
  const uint32_t end_l2_stls = sim.dut.l2_total_tl_a_stalls_o;
  const uint64_t end_ar      = sim.dram.ar_total_cnt;
  const uint64_t end_aw      = sim.dram.aw_total_cnt;

  if (parked_in_l2 && !sim.dram.ram.tohost_written) {
    // Write-back 256 KiB MoXOR-L2 retains dirty result lines (`tohost`, `telem`, `sig`)
    // across Core 0's `fence.i`; drain those 3 cache lines coherently to AXI4 DRAM now.
    sim.FlushDirtyL2LineToDram(kToHostAddr);
    sim.FlushDirtyL2LineToDram(kTelemCycles);
    sim.FlushDirtyL2LineToDram(kSigAddr);
  }

  if (!sim.dram.ram.tohost_written || sim.dram.ram.tohost_val != 1) {
    std::fprintf(stderr, "FAIL [CLUSTER %s/%s]: timeout/tohost=0x%llx pc=0x%llx commits=%u\n",
                 spec.name.c_str(), config_id.c_str(),
                 static_cast<unsigned long long>(sim.dram.ram.tohost_val),
                 static_cast<unsigned long long>(read_c0_pc()),
                 read_c0_commits());
    return false;
  }
  const std::string tag = spec.name + ":" + config_id + ":CLUSTER";
  if (!CheckSig(sim.dram.ram, spec.golden_sig, tag.c_str())) return false;

  const uint64_t tc0 = sim.dram.ram.Get64(kTelemCycles);
  const uint64_t ti0 = sim.dram.ram.Get64(kTelemInstret);
  if (tc0 == 0 || ti0 == 0) return false;

  TmaProfileRecord r;
  r.target_label  = target_label;
  r.bench_name    = spec.name;
  r.config_id     = config_id;
  r.is_fused      = fused_mode;
  r.donor_en      = donor_en;
  r.pod_l0_en     = l0_en;
  r.dmem_latency  = dram_latency;
  r.timed_cycles  = tc0;
  r.timed_instret = ti0;
  r.ipc           = static_cast<double>(ti0) / static_cast<double>(tc0);
  r.score_per_mhz = ComputeBenchScore(spec, tc0);

  r.c0_tma[1] = end_c0[1];
  r.eff_width = static_cast<uint32_t>(r.c0_tma[1]);
  for (int i = 0; i < 28; i++) {
    if (i == 1) continue;
    r.c0_tma[i] = static_cast<uint32_t>(end_c0[i] - base_c0[i]);
  }
  for (int i = 0; i < 7; i++) {
    r.pod_tma[i] = static_cast<uint32_t>(end_pod[i] - base_pod[i]);
  }
  r.pod_tma[7] = end_pod[7];

  r.c0_local_issue = end_c0_iss - base_c0_iss;
  r.c0_local_exec  = end_c0_exe - base_c0_exe;
  r.c0_local_wb    = end_c0_wb  - base_c0_wb;
  r.c1_donor_issue = end_c1_iss - base_c1_iss;
  r.c1_donor_exec  = end_c1_exe - base_c1_exe;
  r.c1_donor_wb    = end_c1_wb  - base_c1_wb;
  const double tot = static_cast<double>(r.c0_local_exec) + static_cast<double>(r.c1_donor_exec);
  r.donor_exec_share_pct = (tot > 0.0) ? (100.0 * static_cast<double>(r.c1_donor_exec) / tot) : 0.0;
  r.l0_b0_hits     = end_b0_hit - base_b0_hit;
  r.l0_b1_hits     = end_b1_hit - base_b1_hit;

  r.l2_hits           = end_l2_hit  - base_l2_hit;
  r.l2_misses         = end_l2_miss - base_l2_miss;
  r.l2_probes         = end_l2_prb  - base_l2_prb;
  r.l2_comp_16b       = end_l2_c16  - base_l2_c16;
  r.l2_comp_32b       = end_l2_c32  - base_l2_c32;
  r.l2_bank_conflicts = end_l2_bcnf - base_l2_bcnf;
  r.l2_tl_a_stalls    = end_l2_stls - base_l2_stls;
  r.axi_ar_bursts     = end_ar      - base_ar;
  r.axi_aw_bursts     = end_aw      - base_aw;

  if (!FinalizeAndValidateTma(&r)) return false;
  PrintTmaSummary(r);
  *out = r;
  return true;
}

#endif // PROF_TARGET_CLUSTER

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string target_label = kDefaultTargetLabel;
  std::string work_dir     = "build/w255_prof_tmp";
  std::string json_out;
  std::string only_bench;
  bool monolithic_mode     = false;
  bool fused_only          = false;
  bool include_l0_ablation = false;
  bool skip_rvv            = false;
  int  dmem_latency        = 18;

  for (int i = 1; i < argc; i++) {
    if (std::strcmp(argv[i], "--label") == 0 && i + 1 < argc) {
      target_label = argv[++i];
    } else if (std::strcmp(argv[i], "--work-dir") == 0 && i + 1 < argc) {
      work_dir = argv[++i];
    } else if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) {
      json_out = argv[++i];
    } else if (std::strcmp(argv[i], "--bench") == 0 && i + 1 < argc) {
      only_bench = argv[++i];
    } else if (std::strcmp(argv[i], "--monolithic") == 0) {
      monolithic_mode = true;
    } else if (std::strcmp(argv[i], "--fused-only") == 0) {
      fused_only = true;
    } else if (std::strcmp(argv[i], "--l0-ablation") == 0) {
      include_l0_ablation = true;
    } else if (std::strcmp(argv[i], "--skip-rvv") == 0) {
      skip_rvv = true;
    } else if (std::strcmp(argv[i], "--dmem-latency") == 0 && i + 1 < argc) {
      dmem_latency = std::max(1, std::atoi(argv[++i]));
    }
  }

  std::vector<BenchElfSpec> benches = {
      {"coremark_perf_rva23", "tests/benchmarks/elf/coremark_perf_rva23.elf",
       kCoreMarkGoldenSig, "CM/MHz"},
      {"dhrystone_rva23", "tests/benchmarks/elf/dhrystone_rva23.elf",
       kDhrystoneGoldenSig, "DM/MHz"},
  };
  BenchElfSpec ilp4_spec;
  if (!BuildAndVerifyIlp4MatvecRva23(work_dir, &ilp4_spec)) {
    std::fprintf(stderr, "FAIL: could not build/verify ilp4_matvec_rva23.elf\n");
    return 1;
  }
  benches.push_back(ilp4_spec);

  if (!skip_rvv) {
    benches.push_back({"fp_vec_bench_rv64gcv",
                       "tests/benchmarks/elf/fp_vec_bench_rv64gcv.elf",
                       kFpVecGoldenSig, "Iter/MHz"});
    benches.push_back({"general_stress_rv64gcv",
                       "tests/benchmarks/elf/general_stress_rv64gcv.elf",
                       kGeneralStressGoldenSig, "Iter/MHz"});
  }

  std::printf("\n=== [Wave 25.5 Top-Down TMA Profiler: %s (dmem_latency=%d)] ===\n",
              target_label.c_str(), dmem_latency);

  std::vector<TmaProfileRecord> results;

#if !defined(PROF_TARGET_CLUSTER)
  PodProfSim sim;
  for (const auto& b : benches) {
    if (!only_bench.empty() && b.name.find(only_bench) == std::string::npos) continue;
    if (monolithic_mode) {
      TmaProfileRecord r;
      if (!RunPodProfilePoint(sim, target_label, b, "monolithic_single_core",
                              /*fused_mode=*/false, /*donor_en=*/false,
                              /*l0_en=*/false, dmem_latency, &r)) {
        return 1;
      }
      results.push_back(r);
      continue;
    }
    if (!fused_only) {
      TmaProfileRecord r_1xw;
      if (!RunPodProfilePoint(sim, target_label, b, "1_split_1xW_base",
                              /*fused_mode=*/false, /*donor_en=*/true,
                              /*l0_en=*/true, dmem_latency, &r_1xw)) {
        return 1;
      }
      results.push_back(r_1xw);
    }
    TmaProfileRecord r_fused;
    if (!RunPodProfilePoint(sim, target_label, b, "4_fused_1x2W_donor_on",
                            /*fused_mode=*/true, /*donor_en=*/true,
                            /*l0_en=*/true, dmem_latency, &r_fused)) {
      return 1;
    }
    results.push_back(r_fused);

    if (include_l0_ablation) {
      TmaProfileRecord r_nol0;
      if (!RunPodProfilePoint(sim, target_label, b, "5_fused_1x2W_l0_off",
                              /*fused_mode=*/true, /*donor_en=*/true,
                              /*l0_en=*/false, dmem_latency, &r_nol0)) {
        return 1;
      }
      results.push_back(r_nol0);
    }
  }
#else
  ClusterProfSim sim;
  for (const auto& b : benches) {
    if (!only_bench.empty() && b.name.find(only_bench) == std::string::npos) continue;
    if (!fused_only) {
      TmaProfileRecord r_1xw;
      if (!RunClusterProfilePoint(sim, target_label, b, "1_cluster_split_1xW_base",
                                  /*fused_mode=*/false, /*donor_en=*/true,
                                  /*l0_en=*/true, dmem_latency, &r_1xw)) {
        return 1;
      }
      results.push_back(r_1xw);
    }
    TmaProfileRecord r_fused;
    if (!RunClusterProfilePoint(sim, target_label, b, "4_cluster_fused_1x2W_l0_on",
                                /*fused_mode=*/true, /*donor_en=*/true,
                                /*l0_en=*/true, dmem_latency, &r_fused)) {
      return 1;
    }
    results.push_back(r_fused);

    if (include_l0_ablation) {
      TmaProfileRecord r_nol0;
      if (!RunClusterProfilePoint(sim, target_label, b, "5_cluster_fused_1x2W_l0_off",
                                  /*fused_mode=*/true, /*donor_en=*/true,
                                  /*l0_en=*/false, dmem_latency, &r_nol0)) {
        return 1;
      }
      results.push_back(r_nol0);
    }
  }
#endif

  if (!json_out.empty() && !WriteJsonReport(json_out, target_label, results)) {
    std::fprintf(stderr, "FAIL: could not write JSON report %s\n", json_out.c_str());
    return 1;
  }

  std::printf("PASS: Wave 25.5 Top-Down TMA Profiler (%s) verified %zu Spike-exact runs (100%% slot conservation)!\n",
              target_label.c_str(), results.size());
  return 0;
}
