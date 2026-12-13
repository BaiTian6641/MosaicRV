// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w27_272b_profile.cpp -- Wave 27 Phase 27.2 Track 27.2B
// Exact mcycle-Edge Timed-Window Store-Drain Root-Cause Decomposition &
// 4-Way A/B Benchmark Harness (W4_STD_PROD Standalone Slice).
//
// Features:
//   * Runs the 5 canonical Spike-verified W4 workloads (CoreMark, Dhrystone,
//     ILP4, FP/Vec, general_stress) PLUS 2 dedicated W27 stress kernels
//     (w27_stream_write_burst & w27_ldst_mix_tail, compiled & Spike-verified).
//   * Supports configurable DMEM latencies (e.g. 18, 40, 80 cycles).
//   * Uses `sim/tb/mosaic_timed_window.hpp` for exact mcycle-edge windowing,
//     L1 Top-Down slot conservation, and orthogonal 24-counter diagnostic PMU.
//   * Decomposes EVERY stalled store-drain cycle into strictly mutually
//     exclusive orthogonal root causes (a)-(f) with 100% conservation:
//       (a) translation / TLB / PMP wait
//       (b) addr / data readiness wait
//       (c) waiting for ROB commit
//       (d) L1D bank conflict / R-W port contention / 1RW hit bubble
//       (e) L1D store-miss / MSHR wait / WBB / install / outer DMEM backpressure
//       (f) sq_drain_urgent_c / sq_drain_starve_q / lq_prio_over_sq_c arb
//   * Tracks committed-store spatial locality (same-64B-line & same-8B-word
//     coalescing potential over a 4-line WCB shadow model).
//   * Tracks per-load latency distribution (mean, p50, p90, p99, max) and
//     exact LQ ordering-violation replay counts inside the timed window.
// ============================================================================

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <sstream>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vw4_pod_top.h"
#include "Vw4_pod_top___024root.h"
#include "verilated.h"
#include "mosaic_timed_window.hpp"

#define POD_ROOT(s) sim.dut.rootp->w4_pod_top__DOT__i_pod__DOT__##s
#define C0_ROOT(s)  POD_ROOT(u_c0__DOT__##s)

namespace {

constexpr uint64_t kRamBase      = 0x80000000ULL;
constexpr uint64_t kRamSize      = 0x00200000ULL;
constexpr uint64_t kToHostAddr   = 0x80001000ULL;
constexpr uint64_t kSigAddr      = 0x80000400ULL;
constexpr uint64_t kTelemCycles  = 0x800010D8ULL;
constexpr uint64_t kTelemInstret = 0x800010E0ULL;

constexpr std::array<uint64_t, 4> kCoreMarkGoldenSig = {
    0x434f524500000000ULL, 0xe9f5e7141fd78e3aULL,
    0x0000e71400000001ULL, 0x434f52454d41524bULL,
};
constexpr std::array<uint64_t, 4> kDhrystoneGoldenSig = {
    0x4448525900170000ULL, 0x6b705f33111484ffULL,
    0x000000c800000017ULL, 0x4448525953544f4eULL,
};
constexpr std::array<uint64_t, 4> kFpVecGoldenSig = {
    0x4650564300050000ULL, 0x79706656cbb33240ULL,
    0x000000050000001fULL, 0x46505645434f4b31ULL,
};
constexpr std::array<uint64_t, 4> kGeneralStressGoldenSig = {
    0x4753545200060000ULL, 0x9fc449154f6db2e6ULL,
    0x000000060000003fULL, 0x47454e5354524553ULL,
};

struct FlatRam {
  uint64_t base = kRamBase;
  std::vector<uint8_t> mem;
  bool tohost_written = false;
  uint64_t tohost_val = 0;

  FlatRam() : mem(kRamSize, 0) {}

  void Clear() {
    std::fill(mem.begin(), mem.end(), 0);
    tohost_written = false;
    tohost_val = 0;
  }

  bool InRange(uint64_t addr, uint64_t len) const {
    return (addr >= base) && ((addr - base) + len <= mem.size());
  }

  uint64_t Get64(uint64_t addr) const {
    if (!InRange(addr, 8)) return 0;
    const size_t off = static_cast<size_t>(addr - base);
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
    return v;
  }

  uint64_t Read64Aligned(uint64_t addr, bool* fault) const {
    const uint64_t a = addr & ~7ULL;
    if (!InRange(a, 8)) { if (fault) *fault = true; return 0; }
    if (fault) *fault = false;
    return Get64(a);
  }

  uint64_t ReadSized(uint64_t addr, unsigned sz, bool* fault) const {
    const unsigned nb = 1u << std::min(sz, 3u);
    if (!InRange(addr, nb)) { if (fault) *fault = true; return 0; }
    if (fault) *fault = false;
    const size_t off = static_cast<size_t>(addr - base);
    uint64_t v = 0;
    for (unsigned i = 0; i < nb; ++i) v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
    return v;
  }

  bool Write64Strobe(uint64_t addr, uint64_t data, uint8_t strb) {
    const uint64_t a = addr & ~7ULL;
    if (!InRange(a, 8)) return false;
    const size_t off = static_cast<size_t>(a - base);
    for (int i = 0; i < 8; ++i) {
      if ((strb >> i) & 1u) mem[off + i] = static_cast<uint8_t>((data >> (8 * i)) & 0xFFu);
    }
    if (a == kToHostAddr && (strb & 1u) && (data != 0)) {
      tohost_written = true;
      tohost_val = data;
    }
    return true;
  }

  bool LoadElf(const std::string& path) {
    std::ifstream ifs(path, std::ios::binary);
    if (!ifs.is_open()) return false;
    std::vector<uint8_t> buf((std::istreambuf_iterator<char>(ifs)),
                             std::istreambuf_iterator<char>());
    if (buf.size() < 64) return false;
    auto rd16 = [&](size_t o) -> uint16_t { return uint16_t(buf[o]) | (uint16_t(buf[o + 1]) << 8); };
    auto rd32 = [&](size_t o) -> uint32_t {
      return uint32_t(buf[o]) | (uint32_t(buf[o + 1]) << 8) |
             (uint32_t(buf[o + 2]) << 16) | (uint32_t(buf[o + 3]) << 24);
    };
    auto rd64 = [&](size_t o) -> uint64_t {
      return uint64_t(rd32(o)) | (uint64_t(rd32(o + 4)) << 32);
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
      const uint64_t load_a   = (p_paddr >= base && p_paddr < base + mem.size()) ? p_paddr : p_vaddr;
      if (!InRange(load_a, p_memsz)) return false;
      if (p_filesz > 0) {
        if (p_offset + p_filesz > buf.size()) return false;
        std::memcpy(mem.data() + (load_a - base), buf.data() + p_offset, static_cast<size_t>(p_filesz));
      }
      if (p_memsz > p_filesz) {
        std::memset(mem.data() + (load_a - base) + p_filesz, 0, static_cast<size_t>(p_memsz - p_filesz));
      }
    }
    return true;
  }
};

struct BenchSpec {
  std::string name;
  std::string elf_path;
  std::array<uint64_t, 4> golden_sig{};
  bool is_canonical = true;
};

bool CompileAndSpikeBench(const std::string& work_dir,
                          const std::string& name,
                          const std::string& c_src,
                          bool is_canonical,
                          BenchSpec* out) {
  const std::string mk = "mkdir -p \"" + work_dir + "\"";
  if (std::system(mk.c_str()) != 0) return false;
  const std::string c_path   = work_dir + "/" + name + ".c";
  const std::string elf_path = work_dir + "/" + name + ".elf";
  const std::string sig_path = work_dir + "/" + name + ".spike.sig";
  bool need_build = true;
  {
    std::ifstream e_chk(elf_path), s_chk(sig_path);
    if (e_chk.good() && s_chk.good()) need_build = false;
  }
  if (need_build) {
    {
      std::ofstream ofs(c_path);
      if (!ofs.is_open()) return false;
      ofs << c_src;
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
  }
  std::ifstream sifs(sig_path);
  if (!sifs.is_open()) return false;
  std::array<uint64_t, 4> gold{};
  for (size_t i = 0; i < 4; ++i) {
    std::string line;
    if (!std::getline(sifs, line)) return false;
    gold[i] = std::strtoull(line.c_str(), nullptr, 16);
  }
  out->name         = name;
  out->elf_path     = elf_path;
  out->golden_sig   = gold;
  out->is_canonical = is_canonical;
  return true;
}

bool BuildIlp4(const std::string& work_dir, BenchSpec* out) {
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
  return CompileAndSpikeBench(work_dir, "ilp4_matvec_rva23", kSrc, true, out);
}

// Dedicated W27 streaming write-burst stress kernel:
//   Phase 1: 96 KiB streaming 64-bit stores (1,536 cache lines > 64 KiB L1D)
//   Phase 2: 32 KiB sub-word (32b + 8b) same-line write-combining burst
//   Phase 3: Same-word overwrite / hot-line store burst + checksum verification
bool BuildStreamWriteBurst(const std::string& work_dir, BenchSpec* out) {
  static const char* kSrc = R"C(// SPDX-License-Identifier: Apache-2.0
#include "bench_mmap.h"
#include <stdint.h>

volatile unsigned long mosaic_bench_status = 0;

static uint64_t g_stream[12288] __attribute__((aligned(64))); // 96 KiB (> 64 KiB L1D)
static uint8_t  g_bytes[16384]  __attribute__((aligned(64))); // 16 KiB sub-word coalescing
static uint64_t g_hot[32]       __attribute__((aligned(64))); // 4 hot cache lines

__attribute__((noinline)) static uint64_t kernel_stream_write_burst(void) {
  uint64_t v = 0x123456789abcdef0ULL;
  // Phase 1: Cold streaming 64B-line write burst (96 KiB, exceeds L1D capacity)
  for (int i = 0; i < 12288; i += 8) {
    g_stream[i + 0] = v + 0;
    g_stream[i + 1] = v + 1;
    g_stream[i + 2] = v + 2;
    g_stream[i + 3] = v + 3;
    g_stream[i + 4] = v + 4;
    g_stream[i + 5] = v + 5;
    g_stream[i + 6] = v + 6;
    g_stream[i + 7] = v + 7;
    v = (v ^ (v >> 13)) + 0x9e3779b97f4a7c15ULL;
  }
  // Phase 2: Byte & 32-bit word same-line coalescing burst (16 KiB)
  uint32_t* wptr = (uint32_t*)g_bytes;
  for (int i = 0; i < 4096; i += 4) {
    wptr[i + 0] = (uint32_t)(v + (uint64_t)i);
    wptr[i + 1] = (uint32_t)((v >> 16) + (uint64_t)i);
    wptr[i + 2] = (uint32_t)((v >> 32) ^ (uint64_t)i);
    wptr[i + 3] = (uint32_t)((v >> 48) + (uint64_t)i * 3u);
    v += 0x517cc1b727220a95ULL;
  }
  for (int i = 0; i < 4096; i += 8) {
    g_bytes[i + 0] = (uint8_t)(v & 0xffu);
    g_bytes[i + 1] = (uint8_t)((v >> 8) & 0xffu);
    g_bytes[i + 2] = (uint8_t)((v >> 16) & 0xffu);
    g_bytes[i + 3] = (uint8_t)((v >> 24) & 0xffu);
    g_bytes[i + 4] = (uint8_t)((v >> 32) & 0xffu);
    g_bytes[i + 5] = (uint8_t)((v >> 40) & 0xffu);
    g_bytes[i + 6] = (uint8_t)((v >> 48) & 0xffu);
    g_bytes[i + 7] = (uint8_t)((v >> 56) & 0xffu);
    v = (v * 0x2545f4914f6cdd1dULL) + 17ULL;
  }
  // Phase 3: Repeated same-word overwrites (hot-line coalescing stress)
  for (int r = 0; r < 256; ++r) {
    for (int k = 0; k < 8; ++k) {
      g_hot[k]      = v + (uint64_t)r + (uint64_t)k;
      g_hot[k + 8]  = v ^ (uint64_t)(r * 13 + k);
      g_hot[k + 16] = v + (uint64_t)(r * 29 + k);
      g_hot[k + 24] = v - (uint64_t)(r * 7 + k);
    }
    v ^= (v << 7) ^ (v >> 9);
  }
  // Verification hash across all three regions
  uint64_t h = 0xcbf29ce484222325ULL;
  for (int i = 0; i < 12288; i += 17) h = bench_fnv1a_update(h, g_stream[i]);
  for (int i = 0; i < 2048; i += 7)   h = bench_fnv1a_update(h, ((uint64_t*)g_bytes)[i]);
  for (int i = 0; i < 32; ++i)        h = bench_fnv1a_update(h, g_hot[i]);
  return h;
}

int main(void) {
  __asm__ volatile("fence" : : : "memory");
  const uint64_t c0 = bench_read_mcycle();
  const uint64_t i0 = bench_read_minstret();
  const uint64_t h  = kernel_stream_write_burst();
  const uint64_t c1 = bench_read_mcycle();
  const uint64_t i1 = bench_read_minstret();
  __asm__ volatile("fence" : : : "memory");

  *(volatile uint64_t*)BENCH_TELEM_CYCLES  = (c1 - c0);
  *(volatile uint64_t*)BENCH_TELEM_INSTRET = (i1 - i0);
  *(volatile uint64_t*)BENCH_TELEM_ITERS   = 1ULL;

  volatile uint64_t* sig = (volatile uint64_t*)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x5732375354524d31ULL;
  sig[1] = h;
  sig[2] = 0x0000000100003000ULL;
  sig[3] = 0x5743425354524553ULL;
  return 0;
}
)C";
  return CompileAndSpikeBench(work_dir, "w27_stream_write_burst", kSrc, false, out);
}

// Dedicated W27 load+store mix & tail-latency kernel:
//   Combines a latency-sensitive pointer-chase demand load chain with heavy
//   same-bank and cross-bank streaming stores + byte/half/word/dword STLF
//   (both full-cover and partial-overlap). Exposes any load p99 regression or
//   LQ replay regression from aggressive store drain preemption.
bool BuildLdStMixTail(const std::string& work_dir, BenchSpec* out) {
  static const char* kSrc = R"C(// SPDX-License-Identifier: Apache-2.0
#include "bench_mmap.h"
#include <stdint.h>

volatile unsigned long mosaic_bench_status = 0;

static uint32_t g_next[1024]   __attribute__((aligned(64)));
static uint64_t g_vals[1024]   __attribute__((aligned(64)));
static uint64_t g_dst[4096]    __attribute__((aligned(64))); // 32 KiB store target
static uint64_t g_stlf[64]     __attribute__((aligned(64))); // STLF & partial hazard buffer

__attribute__((noinline)) static void init_mix(void) {
  for (uint32_t i = 0; i < 1024; ++i) {
    g_next[i] = (i * 197u + 13u) & 1023u;
    g_vals[i] = 0x1000000000000000ULL + ((uint64_t)i * 0x9e3779b97f4a7c15ULL);
  }
  for (int i = 0; i < 64; ++i) g_stlf[i] = 0xaa55aa55aa55aa55ULL ^ (uint64_t)i;
}

__attribute__((noinline)) static uint64_t kernel_ldst_mix_tail(void) {
  uint32_t idx = 7u;
  uint64_t acc = 0xcbf29ce484222325ULL;
  uint8_t* b_stlf = (uint8_t*)g_stlf;

  for (int r = 0; r < 1024; ++r) {
    // 1. Latency-critical dependent pointer chase (Bank 0 & Bank 1 alternating)
    uint32_t n1 = g_next[idx];
    uint64_t v1 = g_vals[n1];
    uint32_t n2 = g_next[n1];
    uint64_t v2 = g_vals[n2];
    idx = n2;

    // 2. Concurrent store burst across both banks (triggers R-W bank conflict)
    int base = (r & 511) * 8;
    g_dst[base + 0] = v1 ^ (uint64_t)r;
    g_dst[base + 1] = v2 + (uint64_t)r;
    g_dst[base + 2] = (v1 + v2) ^ 0x5555555555555555ULL;
    g_dst[base + 3] = (v1 - v2) + 0x12345678ULL;
    g_dst[base + 4] = v1 ^ 0xdeadbeefcafebabeULL;
    g_dst[base + 5] = v2 ^ 0x0123456789abcdefULL;
    g_dst[base + 6] = acc ^ v1;
    g_dst[base + 7] = acc + v2;

    // 3. Same-word full STLF & partial-byte-overlap STLF stress
    int s = (r & 31) * 2;
    g_stlf[s] = v1;
    b_stlf[s * 8 + 1] = (uint8_t)(v2 & 0xffu);
    b_stlf[s * 8 + 5] = (uint8_t)((v2 >> 8) & 0xffu);
    uint64_t r_full = g_stlf[s];
    uint32_t r_lo   = ((uint32_t*)&g_stlf[s])[0];
    uint32_t r_hi   = ((uint32_t*)&g_stlf[s])[1];
    acc = bench_fnv1a_update(acc, r_full ^ ((uint64_t)r_hi << 32) ^ (uint64_t)r_lo);
  }

  for (int i = 0; i < 4096; i += 13) acc = bench_fnv1a_update(acc, g_dst[i]);
  for (int i = 0; i < 64; ++i)      acc = bench_fnv1a_update(acc, g_stlf[i]);
  return acc;
}

int main(void) {
  init_mix();
  __asm__ volatile("fence" : : : "memory");
  const uint64_t c0 = bench_read_mcycle();
  const uint64_t i0 = bench_read_minstret();
  const uint64_t h  = kernel_ldst_mix_tail();
  const uint64_t c1 = bench_read_mcycle();
  const uint64_t i1 = bench_read_minstret();
  __asm__ volatile("fence" : : : "memory");

  *(volatile uint64_t*)BENCH_TELEM_CYCLES  = (c1 - c0);
  *(volatile uint64_t*)BENCH_TELEM_INSTRET = (i1 - i0);
  *(volatile uint64_t*)BENCH_TELEM_ITERS   = 1024ULL;

  volatile uint64_t* sig = (volatile uint64_t*)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x5732374d49583031ULL;
  sig[1] = h;
  sig[2] = 0x0000040000000040ULL;
  sig[3] = 0x4c4453545441494cULL;
  return 0;
}
)C";
  return CompileAndSpikeBench(work_dir, "w27_ldst_mix_tail", kSrc, false, out);
}

struct BusRsp {
  uint64_t rdata = 0;
  bool fault = false;
  uint32_t id = 0;
  uint32_t epoch = 0;
  uint32_t len = 4;
};

struct BusQueue {
  struct Pending { BusRsp rsp; int left = 0; };
  FlatRam* ram = nullptr;
  int latency = 1;
  std::deque<Pending> inflight;
  std::deque<BusRsp> ready;

  void Reset() { inflight.clear(); ready.clear(); }
  bool HasRsp() const { return !ready.empty(); }
  const BusRsp& Front() const { return ready.front(); }
  void Pop() { ready.pop_front(); }

  void AcceptInst(uint64_t addr, unsigned sz, uint32_t id, uint32_t epoch) {
    BusRsp r;
    r.id = id; r.epoch = epoch;
    r.rdata = ram->ReadSized(addr, sz, &r.fault);
    r.len = ((r.rdata & 3u) == 3u) ? 4u : 2u;
    inflight.push_back({r, latency});
  }
  void AcceptData(bool we, uint64_t addr, uint64_t wdata, uint8_t wstrb) {
    BusRsp r;
    if (!we) r.rdata = ram->Read64Aligned(addr, &r.fault);
    else     r.fault = !ram->Write64Strobe(addr, wdata, wstrb);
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

struct W4WindowSim {
  Vw4_pod_top dut;
  FlatRam ram0, ram1;
  BusQueue im0, dm0, im1, dm1, sh_dm;
  uint64_t cycle = 0;

  W4WindowSim() {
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
    dut.clk_i = 0; dut.rst_ni = 0; dut.safety_rst_ni = 0;
    dut.dft_rst_bypass_i = 0; dut.dft_rst_ni = 1;
    dut.core_en_i = 1; dut.cache_en_i = 1; dut.fab_dyn_i = 1;
    dut.fe_bpu_en_i = 1; dut.fe_fast_fetch_en_i = 1;
    dut.coh_xbar_en_i = 0; dut.peer_l1_snoop_en_i = 0;
    dut.split_w2_pace_en_i = 0; dut.split_w2_pace_mode_i = 0;
    dut.fused_donor_exec_en_i = 0; dut.pod_l0_en_i = 0;
    dut.fuse_req_i = 0; dut.split_req_i = 0;
    dut.sw_coop_ack_i = 0; dut.pending_obligations_i = 0;
    dut.asid_override_en_i = 1; dut.c0_asid_override_i = 0; dut.c1_asid_override_i = 0;
    dut.fault_or_irq_i = 0;
    dut.lockstep_req_i = 0; dut.lockstep_exit_req_i = 0; dut.lockstep_hard_lock_i = 0;
    dut.dcls_sync_state_done_i = 1; dut.dcls_ecc_dbe_i = 0; dut.dcls_selftest_en_i = 0;
    dut.dcls_inj_err_i = 0; dut.dcls_inj_field_sel_i = 0; dut.dcls_inj_fsm_seu_i = 0;
    dut.s1_inj_ret_val_flip_i = 0; dut.s1_inj_ret_pc_flip_i = 0;
    dut.s1_inj_st_data_flip_i = 0; dut.s1_inj_st_addr_flip_i = 0;
    dut.pod_irq_vec_i = 0; dut.pod_mtime_i = 0;
    dut.c0_ext_write_valid_i = 0; dut.c0_ext_write_addr_i = 0;
    dut.c0_ext_write_bytes_i = 0; dut.c0_snoop_inv_all_i = 0;
    dut.c1_ext_write_valid_i = 0; dut.c1_ext_write_addr_i = 0;
    dut.c1_ext_write_bytes_i = 0; dut.c1_snoop_inv_all_i = 0;
    dut.ext_dma_req_valid_i = 0; dut.ext_dma_req_addr_i = 0;
    dut.ext_dma_req_wdata_i = 0; dut.ext_dma_req_wstrb_i = 0;
    dut.c0_chimera_cfg_valid_i = 0; dut.c0_chimera_xcmd_valid_i = 0;
    dut.c1_chimera_cfg_valid_i = 0; dut.c1_chimera_xcmd_valid_i = 0;
    dut.rst_ni = 1; dut.safety_rst_ni = 1; dut.clk_i = 0; dut.eval();
    dut.rst_ni = 0; dut.safety_rst_ni = 0; dut.eval();
    for (int i = 0; i < 8; ++i) Step(true);
    dut.rst_ni = 1; dut.safety_rst_ni = 1; dut.eval();
    for (int i = 0; i < 4; ++i) Step(false);
  }

  void Step(bool in_rst = false) {
    dut.rst_ni = in_rst ? 0 : 1;
    dut.safety_rst_ni = in_rst ? 0 : 1;
    dut.dft_rst_bypass_i = 0;
    dut.dft_rst_ni = 1;
    dut.core_en_i = 1;
    dut.cache_en_i = 1;
    dut.fab_dyn_i = 1;
    dut.fe_bpu_en_i = 1;
    dut.fe_fast_fetch_en_i = 1;
    dut.coh_xbar_en_i = 0;
    dut.peer_l1_snoop_en_i = 0;
    dut.split_w2_pace_en_i = 0;
    dut.split_w2_pace_mode_i = 0;
    dut.fused_donor_exec_en_i = 0;
    dut.pod_l0_en_i = 0;
    dut.fuse_req_i = 0;
    dut.split_req_i = 0;
    dut.sw_coop_ack_i = 0;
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
    dut.c0_chimera_cfg_valid_i = 0;
    dut.c0_chimera_xcmd_valid_i = 0;
    dut.c1_chimera_cfg_valid_i = 0;
    dut.c1_chimera_xcmd_valid_i = 0;
    const bool active = !in_rst && (dut.rst_sync_o == 0);
    dut.c0_imem_req_ready_i = active ? 1 : 0;
    dut.c0_dmem_req_ready_i = active ? 1 : 0;
    dut.c1_imem_req_ready_i = active ? 1 : 0;
    dut.c1_dmem_req_ready_i = active ? 1 : 0;
    dut.sh_dmem_req_ready_i = 0;

    dut.c0_imem_rsp_valid_i = (active && im0.HasRsp()) ? 1 : 0;
    if (active && im0.HasRsp()) {
      const auto& r = im0.Front();
      dut.c0_imem_rsp_rdata_i = r.rdata; dut.c0_imem_rsp_fault_i = r.fault;
      dut.c0_imem_rsp_id_i = r.id; dut.c0_imem_rsp_epoch_i = r.epoch; dut.c0_imem_rsp_len_i = r.len;
    } else {
      dut.c0_imem_rsp_rdata_i = 0; dut.c0_imem_rsp_fault_i = 0;
      dut.c0_imem_rsp_id_i = 0; dut.c0_imem_rsp_epoch_i = 0; dut.c0_imem_rsp_len_i = 4;
    }
    dut.c0_dmem_rsp_valid_i = (active && dm0.HasRsp()) ? 1 : 0;
    if (active && dm0.HasRsp()) {
      dut.c0_dmem_rsp_rdata_i = dm0.Front().rdata; dut.c0_dmem_rsp_fault_i = dm0.Front().fault;
    } else {
      dut.c0_dmem_rsp_rdata_i = 0; dut.c0_dmem_rsp_fault_i = 0;
    }
    dut.c1_imem_rsp_valid_i = 0;
    dut.c1_imem_rsp_rdata_i = 0; dut.c1_imem_rsp_fault_i = 0;
    dut.c1_imem_rsp_id_i = 0; dut.c1_imem_rsp_epoch_i = 0; dut.c1_imem_rsp_len_i = 4;
    dut.c1_dmem_rsp_valid_i = 0; dut.c1_dmem_rsp_rdata_i = 0; dut.c1_dmem_rsp_fault_i = 0;
    dut.sh_dmem_rsp_valid_i = 0; dut.sh_dmem_rsp_rdata_i = 0; dut.sh_dmem_rsp_fault_i = 0;

    dut.clk_i = 0;
    dut.eval();

    if (active) {
      if (dut.c0_imem_req_valid_o && dut.c0_imem_req_ready_i) {
        im0.AcceptInst(dut.c0_imem_req_addr_o, dut.c0_imem_req_size_o,
                       dut.c0_imem_req_id_o, dut.c0_imem_req_epoch_o);
      }
      if (dut.c0_imem_rsp_valid_i && dut.c0_imem_rsp_ready_o) im0.Pop();
      im0.Advance();
      if (dut.c0_dmem_req_valid_o && dut.c0_dmem_req_ready_i) {
        dm0.AcceptData(dut.c0_dmem_req_we_o != 0, dut.c0_dmem_req_addr_o,
                       dut.c0_dmem_req_wdata_o, static_cast<uint8_t>(dut.c0_dmem_req_wstrb_o));
      }
      if (dut.c0_dmem_rsp_valid_i && dut.c0_dmem_rsp_ready_o) dm0.Pop();
      dm0.Advance();
    }

    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
    if (!in_rst) ++cycle;
  }
};

// Exact orthogonal store-drain stall decomposition counters (all strictly monotonic
// so exact deltas are computed between start_edge_idx and end_edge_idx!).
struct DrainDecompSnap {
  uint64_t active_cyc = 0;
  uint64_t sq_nonempty_cyc = 0;
  uint64_t st_pop_cyc = 0;             // Store accepted for drain (sq_drain_valid && sq_drain_ready)
  uint64_t st_stall_total_cyc = 0;     // sq_count > 0 && !st_pop

  // Strictly mutually exclusive partition of st_stall_total_cyc:
  // (a) Translation / TLB / PMP wait
  uint64_t a_xlate_tlb_pmp = 0;
  // (b) Addr / data readiness wait
  uint64_t b_addr_data_wait = 0;
  // (c) Waiting for ROB commit (sq_auth_cnt == 0, materialized)
  uint64_t c_wait_rob_commit = 0;
  // (d) L1D bank conflict / R-W port contention / 1RW hit round-trip bubble
  uint64_t d_hit_1cyc_bubble = 0;      // sq_inflight ST_WAIT age==1 (L1D hit 2-cycle drain cadence)
  uint64_t d_st_req_s0s1_swb = 0;      // sq_inflight ST_REQ blocked by 1RW S1/SWB/vec contention
  uint64_t d_ser_or_pool_busy = 0;     // sq_drain_sel && !sq_drain_ready (serializer/PMP/pool)
  uint64_t d_st_done_wait = 0;         // sq_inflight ST_DONE waiting for rsp mux
  // (e) L1D store-miss / MSHR wait / WBB / install / outer DMEM backpressure
  uint64_t e_st_wait_miss_mshr = 0;    // sq_inflight ST_WAIT > 1 cyc (L1D miss / MSHR / DMEM)
  uint64_t e_st_req_mshr_wbb_inst = 0; // sq_inflight ST_REQ blocked by MSHR/WBB/install/bank-state
  // (f) sq_drain_urgent_c / sq_drain_starve_q / lq_prio_over_sq_c preemption
  uint64_t f_preempt_nb0_same_bank = 0; // lq_prio_over_sq due to nb_ld0 same-bank conflict
  uint64_t f_preempt_ep_ld0 = 0;        // lq_prio_over_sq due to non-NB load0 on EP
  uint64_t f_preempt_nb1_only = 0;      // lq_prio_over_sq ONLY due to secondary nb_ld1 same-bank
  uint64_t f_preempt_ld0_is_rob_head = 0; // subset of f_preempt_nb0/ep where lq_tx is ROB head

  // Subset decompositions restricted to phys_sq_full (sq_count==24 && !st_pop)
  uint64_t sqfull_a = 0, sqfull_b = 0, sqfull_c = 0, sqfull_d = 0, sqfull_e = 0, sqfull_f = 0;
  uint64_t sqfull_st_pop = 0;

  // Subset decompositions restricted to phys_st_fifo_full (st_fifo_cnt==24 && !st_pop)
  uint64_t stffull_d_hit_bubble = 0, stffull_d_other = 0, stffull_e_miss = 0, stffull_e_req = 0, stffull_f = 0;
  uint64_t stffull_st_pop = 0;

  // Arbitration / urgency diagnostics
  uint64_t urgent_stf18_cyc = 0;
  uint64_t urgent_starve8_cyc = 0;
  uint64_t st_fifo_occ_sum = 0;
  uint64_t sq_occ_sum = 0;

  // Store-stream spatial locality (for WCB coalescing analysis)
  uint64_t st_same_line_prev = 0;
  uint64_t st_same_word_prev = 0;
  uint64_t st_wcb4_line_hit = 0;
  uint64_t st_wcb4_word_hit = 0;
  uint64_t st_dmem_rd_beats = 0;
  uint64_t st_dmem_wr_beats = 0;

  // Load replay & latency tracking
  uint64_t lq_violation_events = 0;
  uint64_t rob_head_replay_cyc = 0;
  size_t   ld_lat_count_at_edge = 0;

  DrainDecompSnap operator-(const DrainDecompSnap& o) const {
    DrainDecompSnap d;
    d.active_cyc                = active_cyc - o.active_cyc;
    d.sq_nonempty_cyc           = sq_nonempty_cyc - o.sq_nonempty_cyc;
    d.st_pop_cyc                = st_pop_cyc - o.st_pop_cyc;
    d.st_stall_total_cyc        = st_stall_total_cyc - o.st_stall_total_cyc;
    d.a_xlate_tlb_pmp           = a_xlate_tlb_pmp - o.a_xlate_tlb_pmp;
    d.b_addr_data_wait          = b_addr_data_wait - o.b_addr_data_wait;
    d.c_wait_rob_commit         = c_wait_rob_commit - o.c_wait_rob_commit;
    d.d_hit_1cyc_bubble         = d_hit_1cyc_bubble - o.d_hit_1cyc_bubble;
    d.d_st_req_s0s1_swb         = d_st_req_s0s1_swb - o.d_st_req_s0s1_swb;
    d.d_ser_or_pool_busy        = d_ser_or_pool_busy - o.d_ser_or_pool_busy;
    d.d_st_done_wait            = d_st_done_wait - o.d_st_done_wait;
    d.e_st_wait_miss_mshr       = e_st_wait_miss_mshr - o.e_st_wait_miss_mshr;
    d.e_st_req_mshr_wbb_inst    = e_st_req_mshr_wbb_inst - o.e_st_req_mshr_wbb_inst;
    d.f_preempt_nb0_same_bank   = f_preempt_nb0_same_bank - o.f_preempt_nb0_same_bank;
    d.f_preempt_ep_ld0          = f_preempt_ep_ld0 - o.f_preempt_ep_ld0;
    d.f_preempt_nb1_only        = f_preempt_nb1_only - o.f_preempt_nb1_only;
    d.f_preempt_ld0_is_rob_head = f_preempt_ld0_is_rob_head - o.f_preempt_ld0_is_rob_head;
    d.sqfull_a                  = sqfull_a - o.sqfull_a;
    d.sqfull_b                  = sqfull_b - o.sqfull_b;
    d.sqfull_c                  = sqfull_c - o.sqfull_c;
    d.sqfull_d                  = sqfull_d - o.sqfull_d;
    d.sqfull_e                  = sqfull_e - o.sqfull_e;
    d.sqfull_f                  = sqfull_f - o.sqfull_f;
    d.sqfull_st_pop             = sqfull_st_pop - o.sqfull_st_pop;
    d.stffull_d_hit_bubble      = stffull_d_hit_bubble - o.stffull_d_hit_bubble;
    d.stffull_d_other           = stffull_d_other - o.stffull_d_other;
    d.stffull_e_miss            = stffull_e_miss - o.stffull_e_miss;
    d.stffull_e_req             = stffull_e_req - o.stffull_e_req;
    d.stffull_f                 = stffull_f - o.stffull_f;
    d.stffull_st_pop            = stffull_st_pop - o.stffull_st_pop;
    d.urgent_stf18_cyc          = urgent_stf18_cyc - o.urgent_stf18_cyc;
    d.urgent_starve8_cyc        = urgent_starve8_cyc - o.urgent_starve8_cyc;
    d.st_fifo_occ_sum           = st_fifo_occ_sum - o.st_fifo_occ_sum;
    d.sq_occ_sum                = sq_occ_sum - o.sq_occ_sum;
    d.st_same_line_prev         = st_same_line_prev - o.st_same_line_prev;
    d.st_same_word_prev         = st_same_word_prev - o.st_same_word_prev;
    d.st_wcb4_line_hit          = st_wcb4_line_hit - o.st_wcb4_line_hit;
    d.st_wcb4_word_hit          = st_wcb4_word_hit - o.st_wcb4_word_hit;
    d.st_dmem_rd_beats          = st_dmem_rd_beats - o.st_dmem_rd_beats;
    d.st_dmem_wr_beats          = st_dmem_wr_beats - o.st_dmem_wr_beats;
    d.lq_violation_events       = lq_violation_events - o.lq_violation_events;
    d.rob_head_replay_cyc       = rob_head_replay_cyc - o.rob_head_replay_cyc;
    d.ld_lat_count_at_edge      = ld_lat_count_at_edge - o.ld_lat_count_at_edge;
    return d;
  }

  uint64_t SumAll() const {
    return a_xlate_tlb_pmp + b_addr_data_wait + c_wait_rob_commit +
           d_hit_1cyc_bubble + d_st_req_s0s1_swb + d_ser_or_pool_busy + d_st_done_wait +
           e_st_wait_miss_mshr + e_st_req_mshr_wbb_inst +
           f_preempt_nb0_same_bank + f_preempt_ep_ld0 + f_preempt_nb1_only;
  }
};

struct LoadLatStats {
  uint64_t count = 0;
  double   mean  = 0.0;
  uint32_t p50   = 0;
  uint32_t p90   = 0;
  uint32_t p99   = 0;
  uint32_t pmax  = 0;
};

LoadLatStats ComputeLatStats(const std::vector<uint32_t>& samples, size_t lo, size_t hi) {
  LoadLatStats st;
  if (hi <= lo || hi > samples.size()) return st;
  std::vector<uint32_t> s(samples.begin() + static_cast<long>(lo),
                          samples.begin() + static_cast<long>(hi));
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

struct RunResult {
  std::string bench;
  bool is_canonical = true;
  int dmem_latency = 18;
  uint64_t timed_cycles = 0;
  uint64_t timed_instret = 0;
  bool tohost_ok = false;
  bool sig_ok = false;
  bool win_ok = false;
  mosaic::TimedWindowResult win;
  DrainDecompSnap decomp;
  LoadLatStats ld_lat;
};

// Extract uop_id_t (19b at MSB [224:206]) from 225-bit lsu_req_t VlWide<8>
inline uint32_t ExtractLsuReqId(const VlWide<8>& req) {
  // bits 206..224: word 6 holds bits 192..223, word 7 holds bit 224
  uint32_t lo = req[6] >> (206 - 192); // 18 bits: 206..223
  uint32_t hi = (req[7] & 1u) << 18;   // 1 bit: 224
  return (lo | hi) & 0x7FFFFu;
}
inline uint32_t ExtractRobIdxFromId(uint32_t id19) {
  // uop_id_t = {hart(1), rob_index(7), rob_gen(8), uop_index(3)}
  return (id19 >> 11) & 0x7Fu;
}
// Extract uop_id_t (19b at MSB [182:164]) from 183-bit alloc_desc_t VlWide<6>
inline uint32_t ExtractAllocDescId(const VlWide<6>& d) {
  // word 5 holds bits 160..182 -> shift right 4, mask 19 bits
  return (d[5] >> 4) & 0x7FFFFu;
}

std::vector<int> ParseInts(const std::string& s) {
  std::vector<int> out;
  std::stringstream ss(s);
  std::string tok;
  while (std::getline(ss, tok, ',')) {
    if (!tok.empty()) out.push_back(std::atoi(tok.c_str()));
  }
  return out;
}

std::vector<std::string> ParseStrs(const std::string& s) {
  std::vector<std::string> out;
  std::stringstream ss(s);
  std::string tok;
  while (std::getline(ss, tok, ',')) {
    if (!tok.empty()) out.push_back(tok);
  }
  return out;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string work_dir   = "build/w27_272b_prof_work";
  std::string json_out   = "build/w27_272b_profile.json";
  std::string label      = "baseline";
  std::string lat_str    = "18,40,80";
  std::string bench_str  = "all";
  bool        prep_only  = false;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--work-dir") == 0 && i + 1 < argc) work_dir = argv[++i];
    else if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) json_out = argv[++i];
    else if (std::strcmp(argv[i], "--label") == 0 && i + 1 < argc) label = argv[++i];
    else if (std::strcmp(argv[i], "--latencies") == 0 && i + 1 < argc) lat_str = argv[++i];
    else if (std::strcmp(argv[i], "--benches") == 0 && i + 1 < argc) bench_str = argv[++i];
    else if (std::strcmp(argv[i], "--prep-only") == 0) prep_only = true;
  }

  const auto latencies = ParseInts(lat_str);
  const auto bench_filter = ParseStrs(bench_str);
  auto bench_selected = [&](const std::string& name) -> bool {
    if (bench_str == "all") return true;
    for (const auto& f : bench_filter) {
      if (name.find(f) != std::string::npos) return true;
    }
    return false;
  };

  BenchSpec ilp4, stream_wb, ldst_mix;
  if (prep_only || bench_selected("ilp4_matvec_rva23")) {
    if (!BuildIlp4(work_dir, &ilp4)) {
      std::cerr << "[FAIL] Could not build/verify ILP4\n";
      return 1;
    }
  } else {
    ilp4.name = "ilp4_matvec_rva23";
  }
  if (prep_only || bench_selected("w27_stream_write_burst")) {
    if (!BuildStreamWriteBurst(work_dir, &stream_wb)) {
      std::cerr << "[FAIL] Could not build/verify w27_stream_write_burst\n";
      return 1;
    }
  } else {
    stream_wb.name = "w27_stream_write_burst";
  }
  if (prep_only || bench_selected("w27_ldst_mix_tail")) {
    if (!BuildLdStMixTail(work_dir, &ldst_mix)) {
      std::cerr << "[FAIL] Could not build/verify w27_ldst_mix_tail\n";
      return 1;
    }
  } else {
    ldst_mix.name = "w27_ldst_mix_tail";
  }
  if (prep_only) {
    std::cout << "[PREP OK] Custom ELFs ready in " << work_dir << "\n";
    return 0;
  }

  const std::vector<BenchSpec> all_benches = {
      {"coremark_perf_rva23",    "tests/benchmarks/elf/coremark_perf_rva23.elf",    kCoreMarkGoldenSig,      true},
      {"dhrystone_rva23",        "tests/benchmarks/elf/dhrystone_rva23.elf",        kDhrystoneGoldenSig,     true},
      ilp4,
      {"fp_vec_bench_rv64gcv",   "tests/benchmarks/elf/fp_vec_bench_rv64gcv.elf",   kFpVecGoldenSig,         true},
      {"general_stress_rv64gcv", "tests/benchmarks/elf/general_stress_rv64gcv.elf", kGeneralStressGoldenSig, true},
      stream_wb,
      ldst_mix,
  };

  W4WindowSim sim;
  std::vector<RunResult> results;
  int fail = 0;

  for (int lat : latencies) {
    for (const auto& b : all_benches) {
      if (!bench_selected(b.name)) continue;
      if (!sim.ram0.LoadElf(b.elf_path)) {
        std::cerr << "[FAIL] LoadElf: " << b.elf_path << "\n";
        return 1;
      }
      sim.ram1.Clear();
      sim.Reset(lat);

      mosaic::TimedWindowProbe probe;
      std::vector<DrainDecompSnap> d_edges;
      DrainDecompSnap dcur;

      // Per-load latency tracker keyed by 19-bit uop_id_t
      std::unordered_map<uint32_t, uint64_t> ld_alloc_cyc;
      std::vector<uint32_t> ld_lat_samples;
      ld_lat_samples.reserve(100000);

      // Track sq_inflight age and WCB-4 shadow locality model
      uint64_t sq_inflight_age = 0;
      uint64_t prev_st_line = ~0ULL;
      uint64_t prev_st_word = ~0ULL;
      std::deque<uint64_t> wcb4_lines;
      std::deque<uint64_t> wcb4_words;

      constexpr uint64_t kMaxCyc = 4000000ULL;
      while (sim.cycle < kMaxCyc && !sim.ram0.tohost_written) {
        const bool is_mcycle_rd =
            (C0_ROOT(sys_wb_valid) != 0) &&
            (C0_ROOT(sys_csr_reads_q) != 0) &&
            (C0_ROOT(sys_csr_addr_q) == 0xB00u);
        if (is_mcycle_rd) {
          dcur.ld_lat_count_at_edge = ld_lat_samples.size();
          probe.ObserveMcycleRead(true, sim.cycle, C0_ROOT(u_csr__DOT__mcycle_q),
                                  sim.dut.c0_tma_pmu_flat_o,
                                  sim.dut.c0_tma_diag_pmu_flat_o,
                                  sim.dut.pod_tma_pmu_flat_o);
          d_edges.push_back(dcur);
        }

        if (!sim.dut.c0_wfi_halt_o) {
          ++dcur.active_cyc;

          // DMEM read/write beat counts
          if (sim.dut.c0_dmem_req_valid_o && sim.dut.c0_dmem_req_ready_i) {
            if (sim.dut.c0_dmem_req_we_o) ++dcur.st_dmem_wr_beats;
            else                          ++dcur.st_dmem_rd_beats;
          }

          // Load allocation & completion latency tracking
          if (C0_ROOT(u_lq__DOT__p_alloc_desc_prep__DOT__al1_v) != 0) {
            uint32_t id = ExtractAllocDescId(C0_ROOT(u_lq__DOT__alloc_desc1_c));
            ld_alloc_cyc[id] = sim.cycle;
          }
          if (C0_ROOT(u_lq__DOT__p_alloc_desc_prep__DOT__al2_v) != 0) {
            uint32_t id = ExtractAllocDescId(C0_ROOT(u_lq__DOT__alloc_desc2_c));
            ld_alloc_cyc[id] = sim.cycle;
          }
          if (C0_ROOT(lq_result_valid) && C0_ROOT(lq_result_ready)) {
            uint32_t id = C0_ROOT(lq_result_id) & 0x7FFFFu;
            auto it = ld_alloc_cyc.find(id);
            if (it != ld_alloc_cyc.end()) {
              ld_lat_samples.push_back(static_cast<uint32_t>(sim.cycle - it->second));
              ld_alloc_cyc.erase(it);
            }
          }
          if (C0_ROOT(lq_result2_valid) && C0_ROOT(lq_result2_ready)) {
            uint32_t id = C0_ROOT(lq_result2_id) & 0x7FFFFu;
            auto it = ld_alloc_cyc.find(id);
            if (it != ld_alloc_cyc.end()) {
              ld_lat_samples.push_back(static_cast<uint32_t>(sim.cycle - it->second));
              ld_alloc_cyc.erase(it);
            }
          }
          if (C0_ROOT(u_lq__DOT__phys_violation_c) != 0) {
            dcur.lq_violation_events +=
                static_cast<uint64_t>(__builtin_popcount(C0_ROOT(u_lq__DOT__phys_violation_c)));
          }
          if (C0_ROOT(rob_head_replay_c) != 0) {
            ++dcur.rob_head_replay_cyc;
          }

          const uint32_t sq_cnt      = C0_ROOT(u_sq__DOT__g_st__DOT__count_q);
          const uint32_t sq_auth     = C0_ROOT(u_sq__DOT__g_st__DOT__auth_cnt_q);
          const uint32_t stf_cnt     = C0_ROOT(st_fifo_cnt_q);
          const bool     sq_inf      = (C0_ROOT(u_sq__DOT__g_st__DOT__drain_inflight_q) != 0);
          const bool     sq_dr_v     = (C0_ROOT(sq_drain_valid) != 0);
          const bool     sq_dr_r     = (C0_ROOT(sq_drain_ready) != 0);
          const bool     sq_dr_sel   = (C0_ROOT(sq_drain_sel_c) != 0);
          const uint32_t starve_q    = C0_ROOT(sq_drain_starve_q);
          const uint64_t sq_pa       = C0_ROOT(sq_drain_pa_c);
          const uint64_t ld0_pa      = C0_ROOT(uc_l0_pa_c);
          const uint64_t ld1_pa      = C0_ROOT(uc_l0_pa2_c);
          const bool     nb0_elig    = (C0_ROOT(nb_ld0_elig_c) != 0);
          const bool     nb1_elig    = (C0_ROOT(nb_ld1_elig_c) != 0);
          const bool     st_pop      = sq_dr_v && sq_dr_r;
          const bool     sq_full     = (sq_cnt == 24);
          const bool     stf_full    = (stf_cnt == 24);

          dcur.sq_occ_sum      += sq_cnt;
          dcur.st_fifo_occ_sum += stf_cnt;
          if (stf_cnt >= 18) ++dcur.urgent_stf18_cyc;
          if (starve_q >= 8) ++dcur.urgent_starve8_cyc;

          if (sq_inf) ++sq_inflight_age;
          else        sq_inflight_age = 0;

          if (sq_cnt > 0) {
            ++dcur.sq_nonempty_cyc;
            if (st_pop) {
              ++dcur.st_pop_cyc;
              if (sq_full)  ++dcur.sqfull_st_pop;
              if (stf_full) ++dcur.stffull_st_pop;

              // Spatial locality tracking on committed store drain stream
              const uint64_t line = sq_pa >> 6;
              const uint64_t word = sq_pa >> 3;
              if (line == prev_st_line) ++dcur.st_same_line_prev;
              if (word == prev_st_word) ++dcur.st_same_word_prev;
              prev_st_line = line;
              prev_st_word = word;

              if (std::find(wcb4_lines.begin(), wcb4_lines.end(), line) != wcb4_lines.end()) {
                ++dcur.st_wcb4_line_hit;
              } else {
                if (wcb4_lines.size() >= 4) wcb4_lines.pop_front();
                wcb4_lines.push_back(line);
              }
              if (std::find(wcb4_words.begin(), wcb4_words.end(), word) != wcb4_words.end()) {
                ++dcur.st_wcb4_word_hit;
              } else {
                if (wcb4_words.size() >= 32) wcb4_words.pop_front();
                wcb4_words.push_back(word);
              }
            } else {
              // Strictly mutually exclusive root-cause attribution of EVERY stalled cycle
              ++dcur.st_stall_total_cyc;
              char bucket = '?';

              if (sq_auth == 0) {
                const uint32_t head_p = C0_ROOT(u_sq__DOT__g_st__DOT__head_q);
                const uint32_t w0     = C0_ROOT(u_sq__DOT__g_st__DOT__ent_q)[head_p][0];
                const bool addr_v     = ((w0 >> 2) & 1u) != 0;
                const bool data_v     = ((w0 >> 1) & 1u) != 0;
                const bool head_st    = (C0_ROOT(rob_head_valid)[0] != 0) &&
                                        (C0_ROOT(desc_is_store)[0] != 0);
                const bool xlate_wait = (C0_ROOT(st0_pmp_wait_c) != 0) ||
                                        ((C0_ROOT(ptw_busy_q) != 0) && (C0_ROOT(ptw_owner_q) == 1)) ||
                                        (head_st && (C0_ROOT(xlate_active_c) != 0) && (C0_ROOT(sq_pay0_ready) != 0));
                if (xlate_wait) {
                  ++dcur.a_xlate_tlb_pmp;
                  bucket = 'a';
                } else if (!addr_v || !data_v || (head_st && (C0_ROOT(sq_pay0_ready) == 0))) {
                  ++dcur.b_addr_data_wait;
                  bucket = 'b';
                } else {
                  ++dcur.c_wait_rob_commit;
                  bucket = 'c';
                }
              } else if (sq_inf) {
                // Store drain currently in flight inside u_lsu -> u_dcache_path -> u_bank
                const uint32_t own_m = C0_ROOT(u_lsu__DOT__owner_q);
                uint32_t st_ep_state = 2; // default ST_WAIT
                const uint32_t ps[3] = {
                    C0_ROOT(u_lsu__DOT__g_pipe__BRA__0__KET____DOT__u_endpoint__DOT__state_q),
                    C0_ROOT(u_lsu__DOT__g_pipe__BRA__1__KET____DOT__u_endpoint__DOT__state_q),
                    C0_ROOT(u_lsu__DOT__g_pipe__BRA__2__KET____DOT__u_endpoint__DOT__state_q),
                };
                for (int p = 0; p < 3; ++p) {
                  if (((own_m >> p) & 1u) && (ps[p] != 0)) {
                    st_ep_state = ps[p];
                    break;
                  }
                }
                const uint64_t inf_pa = C0_ROOT(sq_inflight_pa_q);
                const int bank = static_cast<int>((inf_pa >> 6) & 1ULL);
                const bool b_s1_st_wr = bank
                    ? (C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__1__KET____DOT__u_bank__DOT__s1_st_hit_wr_c) != 0)
                    : (C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__0__KET____DOT__u_bank__DOT__s1_st_hit_wr_c) != 0);
                const bool b_swb = bank
                    ? (C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__1__KET____DOT__u_bank__DOT__swb_valid_q) != 0)
                    : (C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__0__KET____DOT__u_bank__DOT__swb_valid_q) != 0);
                const bool b_wbb_hit = bank
                    ? (C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__1__KET____DOT__u_bank__DOT__s0_wbb_hit_c) != 0)
                    : (C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__0__KET____DOT__u_bank__DOT__s0_wbb_hit_c) != 0);
                const bool b_inst = bank
                    ? (C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__1__KET____DOT__u_bank__DOT__inst_fire_c) != 0)
                    : (C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__0__KET____DOT__u_bank__DOT__inst_fire_c) != 0);
                const uint32_t b_state = bank
                    ? C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__1__KET____DOT__u_bank__DOT__state_q)
                    : C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__0__KET____DOT__u_bank__DOT__state_q);
                const bool b_has_st_mshr = bank
                    ? ((C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__1__KET____DOT__u_bank__DOT__e_valid)[0] &&
                        C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__1__KET____DOT__u_bank__DOT__e_has_store)[0]) ||
                       (C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__1__KET____DOT__u_bank__DOT__e_valid)[1] &&
                        C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__1__KET____DOT__u_bank__DOT__e_has_store)[1]))
                    : ((C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__0__KET____DOT__u_bank__DOT__e_valid)[0] &&
                        C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__0__KET____DOT__u_bank__DOT__e_has_store)[0]) ||
                       (C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__0__KET____DOT__u_bank__DOT__e_valid)[1] &&
                        C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__0__KET____DOT__u_bank__DOT__e_has_store)[1]));
                const bool b_s1_hit = bank
                    ? (C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__1__KET____DOT__u_bank__DOT__s1_valid_q) &&
                       C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__1__KET____DOT__u_bank__DOT__s1_we_q) &&
                       C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__1__KET____DOT__u_bank__DOT__s1_hit_c))
                    : (C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__0__KET____DOT__u_bank__DOT__s1_valid_q) &&
                       C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__0__KET____DOT__u_bank__DOT__s1_we_q) &&
                       C0_ROOT(u_dcache_path__DOT__g_dcache__DOT__u_cache__DOT__g_dual_bank__DOT__g_bank__BRA__0__KET____DOT__u_bank__DOT__s1_hit_c));

                if (st_ep_state == 1) { // ST_REQ: blocked entering L1D
                  if (b_s1_st_wr || b_swb) {
                    ++dcur.d_st_req_s0s1_swb;
                    bucket = 'd';
                    if (stf_full) ++dcur.stffull_d_other;
                  } else {
                    (void)b_wbb_hit; (void)b_inst; (void)b_state;
                    ++dcur.e_st_req_mshr_wbb_inst;
                    bucket = 'e';
                    if (stf_full) ++dcur.stffull_e_req;
                  }
                } else if (st_ep_state == 5) { // ST_DONE
                  ++dcur.d_st_done_wait;
                  bucket = 'd';
                  if (stf_full) ++dcur.stffull_d_other;
                } else { // ST_WAIT
                  if (sq_inflight_age == 1 && (b_s1_hit || !b_has_st_mshr)) {
                    ++dcur.d_hit_1cyc_bubble;
                    bucket = 'd';
                    if (stf_full) ++dcur.stffull_d_hit_bubble;
                  } else {
                    ++dcur.e_st_wait_miss_mshr;
                    bucket = 'e';
                    if (stf_full) ++dcur.stffull_e_miss;
                  }
                }
              } else if (sq_dr_v && !sq_dr_sel) {
                const bool same_b0 = nb0_elig && (((sq_pa >> 6) & 1ULL) == ((ld0_pa >> 6) & 1ULL));
                const bool ep_ld0  = !nb0_elig && (C0_ROOT(lq_tx_valid) != 0);
                const bool same_b1 = nb1_elig && (((sq_pa >> 6) & 1ULL) == ((ld1_pa >> 6) & 1ULL));
                const bool is_preempt = (same_b0 || ep_ld0 || same_b1) && (stf_cnt < 18) && (starve_q < 8);
                if (is_preempt) {
                  // Preempted by lq_prio_over_sq_c!
                  bucket = 'f';
                  if (stf_full) ++dcur.stffull_f;
                  if (same_b0) {
                    ++dcur.f_preempt_nb0_same_bank;
                  } else if (ep_ld0) {
                    ++dcur.f_preempt_ep_ld0;
                  } else {
                    ++dcur.f_preempt_nb1_only;
                  }
                  if (same_b0 || ep_ld0) {
                    uint32_t ld0_rob = ExtractRobIdxFromId(ExtractLsuReqId(C0_ROOT(lq_tx_req)));
                    if ((C0_ROOT(rob_head_valid)[0] != 0) &&
                        (ld0_rob == C0_ROOT(rob_head_index)[0])) {
                      ++dcur.f_preempt_ld0_is_rob_head;
                    }
                  }
                } else {
                  // WCB full / downstream backpressure or WCB strict-drain wait
                  ++dcur.e_st_req_mshr_wbb_inst;
                  bucket = 'e';
                  if (stf_full) ++dcur.stffull_e_req;
                }
              } else {
                // sq_drain_sel == 1 && !sq_drain_ready (serializer/PMP/pool busy)
                ++dcur.d_ser_or_pool_busy;
                bucket = 'd';
                if (stf_full) ++dcur.stffull_d_other;
              }

              if (sq_full) {
                switch (bucket) {
                  case 'a': ++dcur.sqfull_a; break;
                  case 'b': ++dcur.sqfull_b; break;
                  case 'c': ++dcur.sqfull_c; break;
                  case 'd': ++dcur.sqfull_d; break;
                  case 'e': ++dcur.sqfull_e; break;
                  case 'f': ++dcur.sqfull_f; break;
                  default: break;
                }
              }
            }
          }
        }
        sim.Step();
      }

      RunResult r;
      r.bench         = b.name;
      r.is_canonical  = b.is_canonical;
      r.dmem_latency  = lat;
      r.timed_cycles  = sim.ram0.Get64(kTelemCycles);
      r.timed_instret = sim.ram0.Get64(kTelemInstret);
      r.tohost_ok     = sim.ram0.tohost_written && (sim.ram0.tohost_val == 1ULL);
      r.sig_ok        = true;
      for (size_t i = 0; i < 4; ++i) {
        if (sim.ram0.Get64(kSigAddr + i * 8) != b.golden_sig[i]) r.sig_ok = false;
      }
      std::string werr;
      r.win_ok = probe.ExtractUniqueWindow(r.timed_cycles, &r.win, &werr, true);
      if (r.win_ok) {
        const auto& ds = d_edges[r.win.start_edge_idx];
        const auto& de = d_edges[r.win.end_edge_idx];
        r.decomp = de - ds;
        r.ld_lat = ComputeLatStats(ld_lat_samples, ds.ld_lat_count_at_edge, de.ld_lat_count_at_edge);
      }

      const bool cons_ok = (!r.win_ok) || (r.decomp.SumAll() == r.decomp.st_stall_total_cyc);
      if (!r.tohost_ok || !r.sig_ok || !r.win_ok || !cons_ok) {
        ++fail;
        std::cerr << "[FAIL] " << label << " " << b.name << " lat=" << lat
                  << " tohost=" << r.tohost_ok << " sig=" << r.sig_ok
                  << " win=" << r.win_ok << " (" << werr << ")"
                  << " cons=" << cons_ok << "\n";
      } else {
        const auto& d = r.win.diag;
        const auto& dc = r.decomp;
        std::printf(
            "[%s] %-23s lat=%2d | cyc=%7llu inst=%7llu | phys_sq=%6u phys_stf=%6u cmt_st=%6u "
            "| st_pop=%6llu st_stall=%6llu [a=%llu b=%llu c=%llu d_hit=%llu d_s0s1=%llu d_ser=%llu "
            "e_miss=%llu e_req=%llu f_nb0=%llu f_ep0=%llu f_nb1=%llu (head=%llu)] "
            "| loc(prevL=%llu wcb4L=%llu wcb4W=%llu) | ld(n=%llu avg=%.2f p99=%u max=%u viol=%llu)\n",
            label.c_str(), b.name.c_str(), lat,
            static_cast<unsigned long long>(r.timed_cycles),
            static_cast<unsigned long long>(r.timed_instret),
            d.phys_sq_full_cyc(), d.phys_st_fifo_full_cyc(), d.cmt_blk_store_drain_cyc(),
            static_cast<unsigned long long>(dc.st_pop_cyc),
            static_cast<unsigned long long>(dc.st_stall_total_cyc),
            static_cast<unsigned long long>(dc.a_xlate_tlb_pmp),
            static_cast<unsigned long long>(dc.b_addr_data_wait),
            static_cast<unsigned long long>(dc.c_wait_rob_commit),
            static_cast<unsigned long long>(dc.d_hit_1cyc_bubble),
            static_cast<unsigned long long>(dc.d_st_req_s0s1_swb),
            static_cast<unsigned long long>(dc.d_ser_or_pool_busy + dc.d_st_done_wait),
            static_cast<unsigned long long>(dc.e_st_wait_miss_mshr),
            static_cast<unsigned long long>(dc.e_st_req_mshr_wbb_inst),
            static_cast<unsigned long long>(dc.f_preempt_nb0_same_bank),
            static_cast<unsigned long long>(dc.f_preempt_ep_ld0),
            static_cast<unsigned long long>(dc.f_preempt_nb1_only),
            static_cast<unsigned long long>(dc.f_preempt_ld0_is_rob_head),
            static_cast<unsigned long long>(dc.st_same_line_prev),
            static_cast<unsigned long long>(dc.st_wcb4_line_hit),
            static_cast<unsigned long long>(dc.st_wcb4_word_hit),
            static_cast<unsigned long long>(r.ld_lat.count),
            r.ld_lat.mean, r.ld_lat.p99, r.ld_lat.pmax,
            static_cast<unsigned long long>(dc.lq_violation_events));
        std::fflush(stdout);
      }
      results.push_back(r);
    }
  }

  // Emit structured JSON
  {
    std::ofstream ofs(json_out);
    ofs << "{\n  \"label\": \"" << label << "\",\n  \"runs\": [\n";
    for (size_t i = 0; i < results.size(); ++i) {
      const auto& r = results[i];
      const auto& dc = r.decomp;
      ofs << "    {\n"
          << "      \"bench\": \"" << r.bench << "\",\n"
          << "      \"is_canonical\": " << (r.is_canonical ? "true" : "false") << ",\n"
          << "      \"dmem_latency\": " << r.dmem_latency << ",\n"
          << "      \"timed_cycles\": " << r.timed_cycles << ",\n"
          << "      \"timed_instret\": " << r.timed_instret << ",\n"
          << "      \"tohost_ok\": " << (r.tohost_ok ? "true" : "false") << ",\n"
          << "      \"sig_ok\": " << (r.sig_ok ? "true" : "false") << ",\n"
          << "      \"win_ok\": " << (r.win_ok ? "true" : "false") << ",\n";
      if (r.win_ok) {
        mosaic::TimedWindowProbe::WriteWindowJson(ofs, r.win, "      ", true);
        ofs << ",\n";
      }
      ofs << "      \"drain_decomp\": {\n"
          << "        \"active_cyc\": " << dc.active_cyc << ",\n"
          << "        \"sq_nonempty_cyc\": " << dc.sq_nonempty_cyc << ",\n"
          << "        \"st_pop_cyc\": " << dc.st_pop_cyc << ",\n"
          << "        \"st_stall_total_cyc\": " << dc.st_stall_total_cyc << ",\n"
          << "        \"a_xlate_tlb_pmp\": " << dc.a_xlate_tlb_pmp << ",\n"
          << "        \"b_addr_data_wait\": " << dc.b_addr_data_wait << ",\n"
          << "        \"c_wait_rob_commit\": " << dc.c_wait_rob_commit << ",\n"
          << "        \"d_hit_1cyc_bubble\": " << dc.d_hit_1cyc_bubble << ",\n"
          << "        \"d_st_req_s0s1_swb\": " << dc.d_st_req_s0s1_swb << ",\n"
          << "        \"d_ser_or_pool_busy\": " << dc.d_ser_or_pool_busy << ",\n"
          << "        \"d_st_done_wait\": " << dc.d_st_done_wait << ",\n"
          << "        \"e_st_wait_miss_mshr\": " << dc.e_st_wait_miss_mshr << ",\n"
          << "        \"e_st_req_mshr_wbb_inst\": " << dc.e_st_req_mshr_wbb_inst << ",\n"
          << "        \"f_preempt_nb0_same_bank\": " << dc.f_preempt_nb0_same_bank << ",\n"
          << "        \"f_preempt_ep_ld0\": " << dc.f_preempt_ep_ld0 << ",\n"
          << "        \"f_preempt_nb1_only\": " << dc.f_preempt_nb1_only << ",\n"
          << "        \"f_preempt_ld0_is_rob_head\": " << dc.f_preempt_ld0_is_rob_head << ",\n"
          << "        \"sqfull_a\": " << dc.sqfull_a << ",\n"
          << "        \"sqfull_b\": " << dc.sqfull_b << ",\n"
          << "        \"sqfull_c\": " << dc.sqfull_c << ",\n"
          << "        \"sqfull_d\": " << dc.sqfull_d << ",\n"
          << "        \"sqfull_e\": " << dc.sqfull_e << ",\n"
          << "        \"sqfull_f\": " << dc.sqfull_f << ",\n"
          << "        \"sqfull_st_pop\": " << dc.sqfull_st_pop << ",\n"
          << "        \"stffull_d_hit_bubble\": " << dc.stffull_d_hit_bubble << ",\n"
          << "        \"stffull_d_other\": " << dc.stffull_d_other << ",\n"
          << "        \"stffull_e_miss\": " << dc.stffull_e_miss << ",\n"
          << "        \"stffull_e_req\": " << dc.stffull_e_req << ",\n"
          << "        \"stffull_f\": " << dc.stffull_f << ",\n"
          << "        \"stffull_st_pop\": " << dc.stffull_st_pop << ",\n"
          << "        \"urgent_stf18_cyc\": " << dc.urgent_stf18_cyc << ",\n"
          << "        \"urgent_starve8_cyc\": " << dc.urgent_starve8_cyc << ",\n"
          << "        \"sq_occ_avg\": " << std::fixed << std::setprecision(3)
          << (dc.active_cyc ? (double(dc.sq_occ_sum) / double(dc.active_cyc)) : 0.0) << ",\n"
          << "        \"st_fifo_occ_avg\": "
          << (dc.active_cyc ? (double(dc.st_fifo_occ_sum) / double(dc.active_cyc)) : 0.0) << ",\n"
          << "        \"st_same_line_prev\": " << dc.st_same_line_prev << ",\n"
          << "        \"st_same_word_prev\": " << dc.st_same_word_prev << ",\n"
          << "        \"st_wcb4_line_hit\": " << dc.st_wcb4_line_hit << ",\n"
          << "        \"st_wcb4_word_hit\": " << dc.st_wcb4_word_hit << ",\n"
          << "        \"dmem_rd_beats\": " << dc.st_dmem_rd_beats << ",\n"
          << "        \"dmem_wr_beats\": " << dc.st_dmem_wr_beats << "\n"
          << "      },\n"
          << "      \"load_latency\": {\n"
          << "        \"count\": " << r.ld_lat.count << ",\n"
          << "        \"mean\": " << std::fixed << std::setprecision(3) << r.ld_lat.mean << ",\n"
          << "        \"p50\": " << r.ld_lat.p50 << ",\n"
          << "        \"p90\": " << r.ld_lat.p90 << ",\n"
          << "        \"p99\": " << r.ld_lat.p99 << ",\n"
          << "        \"max\": " << r.ld_lat.pmax << ",\n"
          << "        \"lq_violations\": " << dc.lq_violation_events << ",\n"
          << "        \"rob_head_replays\": " << dc.rob_head_replay_cyc << "\n"
          << "      }\n"
          << "    }" << (i + 1 < results.size() ? "," : "") << "\n";
    }
    ofs << "  ]\n}\n";
  }

  std::cout << "SUMMARY(" << label << "): " << (results.size() - static_cast<size_t>(fail))
            << "/" << results.size() << " PASS\n";
  return (fail == 0) ? 0 : 1;
}
