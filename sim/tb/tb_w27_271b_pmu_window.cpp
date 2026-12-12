// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w27_271b_pmu_window.cpp -- Wave 27 Track 27.1B [P1-PMU-01]
// Canonical 5-Workload Exact mcycle-Edge Timed-Window & Orthogonal TMA PMU
// Verification Harness (using reusable `sim/tb/mosaic_timed_window.hpp`).
//
// Targets canonical W4 (`w4_pod_top` with `TRUE_DONOR_POD_EN=0`, `BASE_WIDTH=4`,
// `ENABLE_TMA_PMU=1`, `VEC_ENABLE=1`, `ENABLE_CHIMERA_VM_FETCH=1`,
// `PMM_PMLEN16_EN=1`, `ENABLE_PG16K=1`, `ENABLE_W22_CSRS=1`,
// `ENABLE_AUX6_RENAME=1`, `SYNC_PRED_SRAM=1`, `dmem_latency=18`).
//
// Verifies across all 5 canonical W4 workloads:
//   1. Bit-exact cycle, instret, and 4-word Spike golden signature match vs c3fc7be5:
//        CoreMark       : 132,756 cyc / 307,435 instret
//        Dhrystone      :  46,411 cyc / 109,820 instret
//        ILP4           :  15,068 cyc /  46,706 instret
//        FP/Vec         :  23,320 cyc /  23,122 instret
//        general_stress : 268,129 cyc / 299,328 instret
//   2. Unique exact mcycle-edge timed-window extraction (`mosaic::TimedWindowProbe`).
//   3. Exact Top-Down L1 slot conservation (`alloc + flush + fe + be == 4 * cyc`).
//   4. Orthogonal diagnostic PMU invariants (`eff_blk <= phys_full`,
//      `phys_mshr_all <= phys_mshr_bank`, commit-head partition).
//   5. Bit-exact ground-truth cross-check of `phys_sq_full_cyc`,
//      `phys_st_fifo_full_cyc`, `phys_lq_full_cyc`, and `br_rec_fire_cnt`.
//   6. Explicit Astra confound closure:
//        - ILP4: legacy sq_full_cyc(145) == br_rec_fire(145), while
//          phys_sq_full_cyc == 0, phys_st_fifo_full_cyc == 0,
//          eff_blk_sq_cyc == 0, eff_blk_st_fifo_cyc == 0.
//        - general_stress: phys_sq_full_cyc == 89,176,
//          phys_st_fifo_full_cyc == 75,736.
// ============================================================================

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <iostream>
#include <string>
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
  uint64_t exp_cycles = 0;
  uint64_t exp_instret = 0;
};

bool BuildIlp4(const std::string& work_dir, BenchSpec* out) {
  const std::string mk = "mkdir -p \"" + work_dir + "\"";
  if (std::system(mk.c_str()) != 0) return false;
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
  out->name        = "ilp4_matvec_rva23";
  out->elf_path    = elf_path;
  out->golden_sig  = gold;
  out->exp_cycles  = 15068;
  out->exp_instret = 46706;
  return true;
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
    dut.clk_i = 0;
    dut.rst_ni = 0;
    dut.safety_rst_ni = 0;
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
    dut.pod_mtime_i = 0;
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
    dut.rst_ni = 1;
    dut.safety_rst_ni = 1;
    dut.clk_i = 0;
    dut.eval();
    dut.rst_ni = 0;
    dut.safety_rst_ni = 0;
    dut.eval();
    for (int i = 0; i < 8; ++i) Step(true);
    dut.rst_ni = 1;
    dut.safety_rst_ni = 1;
    dut.eval();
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
    dut.c1_imem_rsp_valid_i = (active && im1.HasRsp()) ? 1 : 0;
    if (active && im1.HasRsp()) {
      const auto& r = im1.Front();
      dut.c1_imem_rsp_rdata_i = r.rdata; dut.c1_imem_rsp_fault_i = r.fault;
      dut.c1_imem_rsp_id_i = r.id; dut.c1_imem_rsp_epoch_i = r.epoch; dut.c1_imem_rsp_len_i = r.len;
    } else {
      dut.c1_imem_rsp_rdata_i = 0; dut.c1_imem_rsp_fault_i = 0;
      dut.c1_imem_rsp_id_i = 0; dut.c1_imem_rsp_epoch_i = 0; dut.c1_imem_rsp_len_i = 4;
    }
    dut.c1_dmem_rsp_valid_i = (active && dm1.HasRsp()) ? 1 : 0;
    if (active && dm1.HasRsp()) {
      dut.c1_dmem_rsp_rdata_i = dm1.Front().rdata; dut.c1_dmem_rsp_fault_i = dm1.Front().fault;
    } else {
      dut.c1_dmem_rsp_rdata_i = 0; dut.c1_dmem_rsp_fault_i = 0;
    }
    dut.sh_dmem_rsp_valid_i = 0;
    dut.sh_dmem_rsp_rdata_i = 0;
    dut.sh_dmem_rsp_fault_i = 0;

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

struct GroundTruthSnap {
  uint32_t sq_full = 0;
  uint32_t st_fifo_full = 0;
  uint32_t lq_full = 0;
  uint32_t br_rec_fire = 0;
};

struct BenchRunOut {
  BenchSpec spec;
  uint64_t timed_cycles = 0;
  uint64_t timed_instret = 0;
  bool sig_ok = false;
  mosaic::TimedWindowResult win;
  GroundTruthSnap gt_delta;
};

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string work_dir = "build/w27_271b_pmu_tmp";
  std::string json_out = "build/w27_271b_pmu_window.json";
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--work-dir") == 0 && i + 1 < argc) work_dir = argv[++i];
    else if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) json_out = argv[++i];
  }

  BenchSpec ilp4;
  if (!BuildIlp4(work_dir, &ilp4)) {
    std::cerr << "[FAIL] Could not build/verify ILP4 benchmark\n";
    return 1;
  }

  const std::vector<BenchSpec> benches = {
      {"coremark_perf_rva23",   "tests/benchmarks/elf/coremark_perf_rva23.elf",   kCoreMarkGoldenSig,      132756, 307435},
      {"dhrystone_rva23",       "tests/benchmarks/elf/dhrystone_rva23.elf",       kDhrystoneGoldenSig,      46411, 109820},
      ilp4,
      {"fp_vec_bench_rv64gcv",  "tests/benchmarks/elf/fp_vec_bench_rv64gcv.elf",  kFpVecGoldenSig,          23320,  23122},
      {"general_stress_rv64gcv","tests/benchmarks/elf/general_stress_rv64gcv.elf",kGeneralStressGoldenSig, 268129, 299328},
  };

  W4WindowSim sim;
  std::vector<BenchRunOut> runs;
  int pass = 0, fail = 0;
  auto check = [&](bool cond, const std::string& msg) {
    if (cond) { ++pass; std::cout << "[PASS] " << msg << std::endl; }
    else      { ++fail; std::cerr << "[FAIL] " << msg << std::endl; }
  };

  for (const auto& b : benches) {
    if (!sim.ram0.LoadElf(b.elf_path)) {
      std::cerr << "[FAIL] LoadElf failed: " << b.elf_path << "\n";
      return 1;
    }
    sim.ram1.Clear();
    sim.Reset(/*dmem_latency=*/18);

    mosaic::TimedWindowProbe probe;
    std::vector<GroundTruthSnap> gt_edges;
    GroundTruthSnap gt_cur;

    constexpr uint64_t kMaxCyc = 1500000ULL;
    while (sim.cycle < kMaxCyc && !sim.ram0.tohost_written) {
      const bool is_mcycle_rd =
          (C0_ROOT(sys_wb_valid) != 0) &&
          (C0_ROOT(sys_csr_reads_q) != 0) &&
          (C0_ROOT(sys_csr_addr_q) == 0xB00u);
      if (is_mcycle_rd) {
        probe.ObserveMcycleRead(true, sim.cycle, C0_ROOT(u_csr__DOT__mcycle_q),
                                sim.dut.c0_tma_pmu_flat_o,
                                sim.dut.c0_tma_diag_pmu_flat_o,
                                sim.dut.pod_tma_pmu_flat_o);
        gt_edges.push_back(gt_cur);
      }
      if (!sim.dut.c0_wfi_halt_o) {
        if (C0_ROOT(u_sq__DOT__g_st__DOT__count_q) == 24) ++gt_cur.sq_full;
        if (C0_ROOT(st_fifo_cnt_q) == 24)                 ++gt_cur.st_fifo_full;
        if (C0_ROOT(u_lq__DOT__count_q) == 32)            ++gt_cur.lq_full;
        if (C0_ROOT(br_rec_fire_c) != 0)                  ++gt_cur.br_rec_fire;
      }
      sim.Step();
    }

    BenchRunOut out;
    out.spec          = b;
    out.timed_cycles  = sim.ram0.Get64(kTelemCycles);
    out.timed_instret = sim.ram0.Get64(kTelemInstret);
    out.sig_ok        = true;
    for (size_t i = 0; i < 4; ++i) {
      if (sim.ram0.Get64(kSigAddr + i * 8) != b.golden_sig[i]) out.sig_ok = false;
    }

    check(sim.ram0.tohost_written && sim.ram0.tohost_val == 1ULL && out.sig_ok,
          b.name + ": tohost==1 & 4-word Spike golden signature MATCH");
    check(out.timed_cycles == b.exp_cycles && out.timed_instret == b.exp_instret,
          b.name + ": exact baseline cycles=" + std::to_string(out.timed_cycles) +
          " (exp " + std::to_string(b.exp_cycles) + ") instret=" +
          std::to_string(out.timed_instret) + " (exp " + std::to_string(b.exp_instret) + ")");

    std::string werr;
    const bool wok = probe.ExtractUniqueWindow(out.timed_cycles, &out.win, &werr, true);
    check(wok, b.name + ": unique mcycle-edge window + slot conservation + orthogonal invariants" +
          (wok ? "" : (" [" + werr + "]")));

    if (wok) {
      const auto& gs = gt_edges[out.win.start_edge_idx];
      const auto& ge = gt_edges[out.win.end_edge_idx];
      out.gt_delta.sq_full      = ge.sq_full      - gs.sq_full;
      out.gt_delta.st_fifo_full = ge.st_fifo_full - gs.st_fifo_full;
      out.gt_delta.lq_full      = ge.lq_full      - gs.lq_full;
      out.gt_delta.br_rec_fire  = ge.br_rec_fire  - gs.br_rec_fire;

      const auto& d = out.win.diag;
      const auto& c = out.win.core;
      check(d.phys_sq_full_cyc() == out.gt_delta.sq_full &&
            d.phys_st_fifo_full_cyc() == out.gt_delta.st_fifo_full &&
            d.phys_lq_full_cyc() == out.gt_delta.lq_full &&
            d.br_rec_fire_cnt() == out.gt_delta.br_rec_fire,
            b.name + ": hardware diag PMU bit-exact vs Verilator ground truth "
            "(phys_sq=" + std::to_string(d.phys_sq_full_cyc()) +
            " phys_stf=" + std::to_string(d.phys_st_fifo_full_cyc()) +
            " phys_lq=" + std::to_string(d.phys_lq_full_cyc()) +
            " br_rec=" + std::to_string(d.br_rec_fire_cnt()) + ")");

      if (b.name == "ilp4_matvec_rva23") {
        check(c.sq_full_cyc() == 145 && d.br_rec_fire_cnt() == 145 &&
              d.phys_sq_full_cyc() == 0 && d.phys_st_fifo_full_cyc() == 0 &&
              d.eff_blk_sq_cyc() == 0 && d.eff_blk_st_fifo_cyc() == 0,
              "ILP4 confound separated: legacy_sq_full=145 == br_rec_fire=145, "
              "phys_sq=0, phys_stf=0, eff_blk_sq=0, eff_blk_stf=0");
      }
      if (b.name == "general_stress_rv64gcv") {
        check(d.phys_sq_full_cyc() == 89176 && d.phys_st_fifo_full_cyc() == 75736,
              "general_stress exact ground-truth match: phys_sq=89176, phys_stf=75736 "
              "(eff_blk_sq=" + std::to_string(d.eff_blk_sq_cyc()) +
              " eff_blk_stf=" + std::to_string(d.eff_blk_st_fifo_cyc()) +
              " phys_mshr_bank=" + std::to_string(d.phys_mshr_bank_full_cyc()) +
              " eff_blk_mshr=" + std::to_string(d.eff_blk_mshr_cyc()) + ")");
      }
      std::printf("  [%s] cyc=%llu inst=%llu | leg_sq=%u phys_sq=%u eff_sq=%u phys_stf=%u eff_stf=%u "
                  "| leg_mshr=%u phys_mshr_b=%u phys_mshr_all=%u eff_mshr=%u "
                  "| cmt_st=%u cmt_ld=%u cmt_oth=%u | redir(br=%u jalr=%u ret=%u jal=%u) btb_m=%u ras_o=%u ftq_e=%u\n",
                  b.name.c_str(),
                  static_cast<unsigned long long>(out.timed_cycles),
                  static_cast<unsigned long long>(out.timed_instret),
                  c.sq_full_cyc(), d.phys_sq_full_cyc(), d.eff_blk_sq_cyc(),
                  d.phys_st_fifo_full_cyc(), d.eff_blk_st_fifo_cyc(),
                  c.mshr_full_cyc(), d.phys_mshr_bank_full_cyc(), d.phys_mshr_all_full_cyc(),
                  d.eff_blk_mshr_cyc(),
                  d.cmt_blk_store_drain_cyc(), d.cmt_blk_load_miss_cyc(), d.cmt_blk_other_cyc(),
                  d.redir_cond_br_cnt(), d.redir_indir_jalr_cnt(), d.redir_ret_ras_cnt(),
                  d.redir_jal_call_cnt(), d.btb_miss_cnt(), d.ras_overflow_cnt(), d.ftq_empty_cyc());
    }
    runs.push_back(out);
  }

  // Write JSON evidence file
  {
    std::ofstream ofs(json_out);
    ofs << "{\n  \"target\": \"W4_STD_PROD_CANONICAL\",\n  \"dmem_latency\": 18,\n  \"runs\": [\n";
    for (size_t i = 0; i < runs.size(); ++i) {
      const auto& r = runs[i];
      ofs << "    {\n"
          << "      \"bench\": \"" << r.spec.name << "\",\n"
          << "      \"timed_cycles\": " << r.timed_cycles << ",\n"
          << "      \"timed_instret\": " << r.timed_instret << ",\n"
          << "      \"sig_ok\": " << (r.sig_ok ? "true" : "false") << ",\n";
      mosaic::TimedWindowProbe::WriteWindowJson(ofs, r.win, "      ", true);
      ofs << "    }" << (i + 1 < runs.size() ? "," : "") << "\n";
    }
    ofs << "  ]\n}\n";
  }

  std::cout << "SUMMARY(PMU_WINDOW): " << pass << "/" << (pass + fail) << " PASS\n";
  return (fail == 0) ? 0 : 1;
}
