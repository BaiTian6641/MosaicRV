// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// W4 Chimera-Omni v2.7 (4bf5fec2) Large-Application & Nested-JIT Benchmark TB
// Links directly against certified Vw4_chimera_mpu_top (HARD_SRAM=0 and 1).
//
// Modes:
//   1. --elf <path> --label <name> [--exp-sig <hex>] [--max-cycles N]
//      Runs Native RV64 ELF with 1-cycle backing RAM; reports Cold & Warm
//      mcycle/minstret, exact golden digest, and optional phase telemetry.
//   2. --flat-bin <path> --isa <aarch64|x86_64> --label <name>
//      [--exp-sig <hex>] [--max-cycles N] [--single-pass] [--nouoc]
//      [--dump-markers] [--dump-coh]
//      Runs flat bare-metal AArch64 (aarch64_omni_v2) or x86-64 (x86_64_omni_v2,
//      live Ztso=1) in U-mode with 1 MiB Sv48 guest mapping [0x00000..0x100000),
//      capturing Pass 0 (Cold) and Pass 1 (Warm) cycles, retired uops, IPC,
//      UOC hits/misses/fills, cvm_uoc_coh_inv_c, 16-PPN exact filter peak,
//      512b Folded PPN Bloom popcount peak, 8-entry cvm_sitlb evictions,
//      cross-page stream exits, live Ztso status, and exact store-commit
//      phase/epoch markers (for Suite 2 Nested-JIT 32-epoch SMC profiling).
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <memory>
#include <string>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "Vw4_chimera_mpu_top___024root.h"

#include "aarch64_omni_v2_hw.h"
#include "x86_64_omni_v2_hw.h"

double sc_time_stamp() { return 0.0; }

namespace {

// Native ELF protocol addresses (tests/benchmarks/port/bench_mmap.h)
constexpr uint64_t kElfSigPa          = 0x80000400ULL;
constexpr uint64_t kElfTohostPa       = 0x80001000ULL;
constexpr uint64_t kElfTrapMcausePa   = 0x800010C0ULL;
constexpr uint64_t kElfTrapMepcPa     = 0x800010C8ULL;
constexpr uint64_t kElfTrapMtvalPa    = 0x800010D0ULL;
constexpr uint64_t kElfTelemCyclesPa  = 0x800010D8ULL;
constexpr uint64_t kElfTelemInstretPa = 0x800010E0ULL;
constexpr uint64_t kElfExtTelemPa     = 0x80001100ULL;

// Chimera guest physical & Sv48 virtual memory map (inside 16 MiB FastRam)
constexpr uint64_t kResetPa      = 0x80000000ULL;
constexpr uint64_t kTrapMPa      = 0x80002000ULL;
constexpr uint64_t kSLaunchPa    = 0x80020000ULL;
constexpr uint64_t kTrapSPa      = 0x80024000ULL;
constexpr uint64_t kRegDumpPa    = 0x80030000ULL;  // Pass 0 @ +0x000, Pass 1 @ +0x200
constexpr uint64_t kPassStatePa  = 0x80030600ULL;
constexpr uint64_t kTohostPa     = 0x80030800ULL;

// Contiguous 1 MiB guest VA [0x00000000..0x00100000) -> PA [0x80040000..0x80140000)
// 256 x 4 KiB pages, all in a single L0 page table (vpn1 == 0, vpn0 == 0..255).
// PPN range: 0x80040..0x8013F -> ppn[8:0] = 64..319 (all 256 pages have unique Bloom bits!)
constexpr uint64_t kGuestBaseVa  = 0x00000000ULL;
constexpr uint64_t kGuestBasePa  = 0x80040000ULL;
constexpr uint64_t kGuestMapSize = 0x00100000ULL;  // 1 MiB
// Pristine backup copy in PA [0x80140000..0x80240000) for M-mode coherent warm-pass reset
constexpr uint64_t kBackupBasePa = 0x80140000ULL;

// Sv48 page tables in PA [0x80280000..0x802A0000)
constexpr uint64_t kPtL3         = 0x80280000ULL;
constexpr uint64_t kPtL2         = 0x80284000ULL;
constexpr uint64_t kPtL1Host     = 0x80288000ULL;
constexpr uint64_t kPtL0Host     = 0x8028C000ULL;
constexpr uint64_t kPtL1Guest    = 0x80290000ULL;
constexpr uint64_t kPtL0Guest    = 0x80294000ULL;

// Flat binary layout within [0x00000000..0x00100000)
// Dedicated non-code 4 KiB page [0xFC000..0xFD000) for guest signature output
// so exit-write stores never share page 0x0000 with kFlatExitVa (0x0F00).
constexpr uint64_t kFlatSigOutVa     = 0x000FC000ULL;
constexpr uint64_t kFlatMarkerLoVa   = 0x00000880ULL;
constexpr uint64_t kFlatMarkerHiVa   = 0x00000E00ULL;
constexpr uint64_t kFlatExitVa       = 0x00000F00ULL;
constexpr uint64_t kFlatCodeVa       = 0x00001000ULL;
constexpr uint64_t kFlatStackVa      = 0x000F8000ULL;  // 32 KiB stack below 0xF8000, well clear of code/data/sig

constexpr uint64_t kPteV = 1ULL << 0;
constexpr uint64_t kPteR = 1ULL << 1;
constexpr uint64_t kPteW = 1ULL << 2;
constexpr uint64_t kPteX = 1ULL << 3;
constexpr uint64_t kPteU = 1ULL << 4;
constexpr uint64_t kPteA = 1ULL << 6;
constexpr uint64_t kPteD = 1ULL << 7;

constexpr uint16_t CSR_SSTATUS        = 0x100;
constexpr uint16_t CSR_STVEC          = 0x105;
constexpr uint16_t CSR_SENVCFG        = 0x10A;
constexpr uint16_t CSR_SEPC           = 0x141;
constexpr uint16_t CSR_SATP           = 0x180;
constexpr uint16_t CSR_MSTATUS        = 0x300;
constexpr uint16_t CSR_MEDELEG        = 0x302;
constexpr uint16_t CSR_MTVEC          = 0x305;
constexpr uint16_t CSR_MCOUNTEREN     = 0x306;
constexpr uint16_t CSR_MENVCFG        = 0x30A;
constexpr uint16_t CSR_MSCRATCH       = 0x340;
constexpr uint16_t CSR_MEPC           = 0x341;
constexpr uint16_t CSR_MCAUSE         = 0x342;
constexpr uint16_t CSR_MTVAL          = 0x343;
constexpr uint16_t CSR_PMPCFG0        = 0x3A0;
constexpr uint16_t CSR_PMPADDR0       = 0x3B0;
constexpr uint16_t CSR_SCFG_CHIMERA   = 0x5C0;
constexpr uint16_t CSR_SAUX6          = 0x5C1;
constexpr uint16_t CSR_SLINMEM_BASE   = 0x5C2;
constexpr uint16_t CSR_SLINMEM_LIMIT  = 0x5C3;
constexpr uint16_t CSR_SSYS_INTERCEPT = 0x5C4;
constexpr uint16_t CSR_MCFG_ZTSO      = 0x7C1;
constexpr uint16_t CSR_MCFG_MMU       = 0x7C2;
constexpr uint16_t CSR_ML2UOC_CFG     = 0x7C4;
constexpr uint16_t CSR_ML2UOC_BASE    = 0x7C5;
constexpr uint16_t CSR_ML2UOC_MASK    = 0x7C6;
constexpr uint16_t CSR_ML2UOC_MAC_ERR = 0xFC0;

// Hardware-secured L2-UOC DRAM carve-out: 1 MiB = 8192 x 128B paired-line entries
constexpr uint64_t kL2UocBasePa       = 0x81000000ULL;
constexpr uint64_t kL2UocSizeBytes    = 0x00100000ULL;
constexpr uint64_t kL2UocSizeMask     = kL2UocSizeBytes - 1ULL;

constexpr uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return ((pa >> 12) << 10) | flags;
}

class FastRam16M {
 public:
  static constexpr uint64_t kBase = 0x80000000ULL;
  static constexpr size_t   kSize = 0x01000000ULL;  // 16 MiB

  FastRam16M() : mem_(kSize, 0) {}

  uint64_t Read64(uint64_t addr) const {
    const uint64_t a = addr & ~7ULL;
    if (a < kBase || (a - kBase + 8) > kSize) return 0ULL;
    uint64_t v = 0;
    std::memcpy(&v, mem_.data() + (a - kBase), 8);
    return v;
  }

  uint32_t Read32(uint64_t addr) const {
    if (addr < kBase || (addr - kBase + 4) > kSize) return 0u;
    uint32_t v = 0;
    std::memcpy(&v, mem_.data() + (addr - kBase), 4);
    return v;
  }

  void Write64(uint64_t addr, uint64_t val, uint8_t strb = 0xFFu) {
    const uint64_t a = addr & ~7ULL;
    if (a < kBase || (a - kBase + 8) > kSize) return;
    uint8_t* p = mem_.data() + (a - kBase);
    if (strb == 0xFFu) {
      std::memcpy(p, &val, 8);
      return;
    }
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) {
        p[b] = static_cast<uint8_t>((val >> (8 * b)) & 0xFFULL);
      }
    }
  }

  void Write32(uint64_t addr, uint32_t val) {
    if (addr < kBase || (addr - kBase + 4) > kSize) return;
    std::memcpy(mem_.data() + (addr - kBase), &val, 4);
  }

  void WriteBytes(uint64_t addr, const void* src, size_t len) {
    if (len == 0 || addr < kBase || (addr - kBase + len) > kSize) return;
    std::memcpy(mem_.data() + (addr - kBase), src, len);
  }

 private:
  std::vector<uint8_t> mem_;
};

class RvAsm {
 public:
  RvAsm(FastRam16M* ram, uint64_t base_pa) : ram_(ram), pc_(base_pa) {}
  uint64_t pc() const { return pc_; }
  void W(uint32_t insn) { ram_->Write32(pc_, insn); pc_ += 4; }
  static uint32_t R(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t I(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t S(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
    const uint32_t u = static_cast<uint32_t>(imm) & 0xFFFu;
    return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1Fu) << 7) | op;
  }
  static uint32_t B(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t f3) {
    const uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | (rs2 << 20) |
           (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
  }
  static uint32_t U(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
  }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)    { W(R(0x00, rs2, rs1, 6, rd, 0x33)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)   { W(I(imm, rs1, 0, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)   { W(I(static_cast<int32_t>(sh & 63u), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)   { W(I(static_cast<int32_t>(sh & 63u), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20)               { W(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)     { W(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)    { W(S(imm, rs2, rs1, 3, 0x23)); }
  void Beq(uint32_t rs1, uint32_t rs2, int32_t off)   { W(B(off, rs2, rs1, 0)); }
  void Bne(uint32_t rs1, uint32_t rs2, int32_t off)   { W(B(off, rs2, rs1, 1)); }
  void Bgeu(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 7)); }
  void Bltu(uint32_t rs1, uint32_t rs2, int32_t off)  { W(B(off, rs2, rs1, 6)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs)  { W(I(static_cast<int32_t>(csr), rs, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs)  { W(I(static_cast<int32_t>(csr), rs, 2, rd, 0x73)); }
  void Csrrc(uint32_t rd, uint32_t csr, uint32_t rs)  { W(I(static_cast<int32_t>(csr), rs, 3, rd, 0x73)); }
  void Mret()       { W(0x30200073u); }
  void Sret()       { W(0x10200073u); }
  void Wfi()        { W(0x10500073u); }
  void Fence()      { W(0x0FF0000Fu); }
  void CboFlush(uint32_t rs1) { W(I(0x002, rs1, 2, 0, 0x0F)); }
  void SfenceVma()  { W(0x12000073u); }

  void Li32(uint32_t rd, uint32_t val) {
    const uint32_t hi = (val + 0x800u) >> 12;
    const int32_t lo = static_cast<int32_t>(val - (hi << 12));
    if (hi != 0u) {
      Lui(rd, hi);
      if (lo != 0) Addi(rd, rd, lo);
    } else {
      Addi(rd, 0, lo);
    }
    if ((val & 0x80000000u) != 0u) {
      Slli(rd, rd, 32);
      Srli(rd, rd, 32);
    }
  }
  void Li64(uint32_t rd, uint64_t val, uint32_t tmp) {
    const uint32_t hi = static_cast<uint32_t>(val >> 32);
    const uint32_t lo = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
    if (hi == 0u) { Li32(rd, lo); return; }
    Li32(rd, hi); Slli(rd, rd, 32);
    if (lo != 0u) { Li32(tmp, lo); Or(rd, rd, tmp); }
  }
 private:
  FastRam16M* ram_;
  uint64_t pc_;
};

void ResetDut(Vw4_chimera_mpu_top* dut) {
  auto RawTick = [&]() {
    dut->clk_i = 0; dut->eval();
    dut->clk_i = 1; dut->eval();
  };
  dut->clk_i = 0;
  dut->rst_ni = 0;
  dut->eval();
  dut->cache_en_i = 1;
  dut->fab_dyn_i = 0;
  dut->fab_sched_mode_i = 0;
  dut->fe_bpu_en_i = 1;
  dut->fe_fast_fetch_en_i = 1;
  dut->ztso_force_en_i = 0;
  dut->imem_req_ready_i = 0;
  dut->imem_rsp_valid_i = 0;
  dut->imem_rsp_rdata_i = 0;
  dut->imem_rsp_fault_i = 0;
  dut->imem_rsp_id_i = 0;
  dut->imem_rsp_epoch_i = 0;
  dut->imem_rsp_len_i = 4;
  dut->dmem_req_ready_i = 0;
  dut->dmem_rsp_valid_i = 0;
  dut->dmem_rsp_rdata_i = 0;
  dut->dmem_rsp_fault_i = 0;
  dut->snoop_inv_valid_i = 0;
  dut->snoop_inv_all_i = 0;
  dut->snoop_inv_pa_i = 0;
  dut->irq_msip_i = 0;
  dut->irq_mtip_i = 0;
  dut->irq_meip_i = 0;
  dut->irq_seip_i = 0;
  dut->mtime_i = 0;
  dut->pg16k_en_i = 0;
  dut->chimera_inj_en_i = 0;
  dut->chimera_inj_valid_i = 0;
  dut->chimera_cfg_valid_i = 0;
  dut->chimera_xcmd_valid_i = 0;
  dut->entropy_seed_i = 0xA55Au;
  dut->l2uoc_mem_req_ready_i = 1;
  dut->l2uoc_mem_rsp_valid_i = 0;
  dut->l2uoc_mem_rsp_err_i = 0;
  for (int i = 0; i < 16; ++i) dut->l2uoc_mem_rsp_rdata_i[i] = 0u;
  for (int i = 0; i < 6; ++i) RawTick();
  dut->rst_ni = 1;
  for (int i = 0; i < 16 && dut->rst_sync_o != 0; ++i) RawTick();
}

static inline uint32_t Popcount16(uint16_t v) {
  return static_cast<uint32_t>(__builtin_popcount(static_cast<unsigned>(v)));
}

static inline uint32_t PopcountBloom512(const VlWide<16>& w) {
  uint32_t c = 0;
  for (int i = 0; i < 16; ++i) {
    c += static_cast<uint32_t>(__builtin_popcount(w[i]));
  }
  return c;
}

// ============================================================================
// Mode 1: Native RV64 ELF Runner (`--elf`)
// ============================================================================
int RunElfBench(const std::string& elf_path, const std::string& label,
                bool has_exp_sig, uint64_t exp_sig, uint64_t max_cycles) {
  std::ifstream f(elf_path, std::ios::binary);
  if (!f) {
    std::fprintf(stderr, "ERROR: Cannot open ELF %s\n", elf_path.c_str());
    return 1;
  }
  std::vector<uint8_t> buf((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
  if (buf.size() < 64u || buf[0] != 0x7Fu || buf[1] != 'E' || buf[2] != 'L' || buf[3] != 'F') {
    std::fprintf(stderr, "ERROR: Invalid ELF %s\n", elf_path.c_str());
    return 1;
  }
  auto Rd16 = [&](size_t o) { return static_cast<uint16_t>(buf[o] | (uint16_t(buf[o + 1]) << 8)); };
  auto Rd32 = [&](size_t o) {
    return uint32_t(buf[o]) | (uint32_t(buf[o + 1]) << 8) |
           (uint32_t(buf[o + 2]) << 16) | (uint32_t(buf[o + 3]) << 24);
  };
  auto Rd64 = [&](size_t o) { return uint64_t(Rd32(o)) | (uint64_t(Rd32(o + 4)) << 32); };

  const uint64_t phoff = Rd64(32);
  const uint16_t phentsize = Rd16(54);
  const uint16_t phnum = Rd16(56);

  FastRam16M ram;
  for (uint16_t i = 0; i < phnum; ++i) {
    const size_t o = static_cast<size_t>(phoff + uint64_t(i) * phentsize);
    if (Rd32(o) != 1u) continue;
    const uint64_t p_off = Rd64(o + 8);
    const uint64_t p_pa  = Rd64(o + 24);
    const uint64_t p_fsz = Rd64(o + 32);
    if (p_fsz > 0ULL && p_off + p_fsz <= buf.size()) {
      ram.WriteBytes(p_pa, buf.data() + p_off, static_cast<size_t>(p_fsz));
    }
  }

  auto t0 = std::chrono::steady_clock::now();
  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vw4_chimera_mpu_top>(ctx.get());
  ResetDut(dut.get());

  struct ImBeat { uint64_t rdata; uint8_t id; uint8_t ep; uint8_t len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  int drain = 0;
  bool halted = false;
  uint64_t total_cyc = 0;

  for (uint64_t cyc = 0; cyc < max_cycles; ++cyc) {
    dut->clk_i = 0;
    dut->imem_req_ready_i = (im_q.size() < 4u) ? 1 : 0;
    dut->dmem_req_ready_i = (dm_q.size() < 4u) ? 1 : 0;
    if (!im_q.empty() && im_q.front().rdy <= cyc) {
      dut->imem_rsp_valid_i = 1;
      dut->imem_rsp_rdata_i = im_q.front().rdata;
      dut->imem_rsp_id_i    = im_q.front().id;
      dut->imem_rsp_epoch_i = im_q.front().ep;
      dut->imem_rsp_len_i   = im_q.front().len;
    } else {
      dut->imem_rsp_valid_i = 0;
    }
    if (!dm_q.empty() && dm_q.front().rdy <= cyc) {
      dut->dmem_rsp_valid_i = 1;
      dut->dmem_rsp_rdata_i = dm_q.front().rdata;
    } else {
      dut->dmem_rsp_valid_i = 0;
    }
    dut->eval();

    const bool im_req = dut->imem_req_valid_o && dut->imem_req_ready_i;
    const uint64_t im_a = dut->imem_req_addr_o;
    const uint8_t im_sz = dut->imem_req_size_o;
    const uint8_t im_id = dut->imem_req_id_o;
    const uint8_t im_ep = dut->imem_req_epoch_o;
    const bool im_rsp = dut->imem_rsp_valid_i && dut->imem_rsp_ready_o;

    const bool dm_req = dut->dmem_req_valid_o && dut->dmem_req_ready_i;
    const bool dm_we  = dut->dmem_req_we_o != 0;
    const uint64_t dm_a = dut->dmem_req_addr_o;
    const uint64_t dm_w = dut->dmem_req_wdata_o;
    const uint8_t dm_s  = dut->dmem_req_wstrb_o;
    const bool dm_rsp = dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o;

    dut->clk_i = 1;
    dut->eval();

    if (im_rsp) im_q.pop_front();
    if (im_req) {
      ImBeat b{};
      if (im_sz >= 3u) {
        b.rdata = ram.Read64(im_a & ~7ULL);
        b.len = 4;
      } else {
        const uint32_t w = ram.Read32(im_a);
        b.rdata = w;
        b.len = ((w & 3u) == 3u) ? 4 : 2;
      }
      b.id = im_id; b.ep = im_ep; b.rdy = cyc + 1ULL;
      im_q.push_back(b);
    }
    if (dm_rsp) dm_q.pop_front();
    if (dm_req) {
      DmBeat b{};
      if (dm_we) {
        ram.Write64(dm_a, dm_w, dm_s);
        b.rdata = 0;
      } else {
        b.rdata = ram.Read64(dm_a & ~7ULL);
      }
      b.rdy = cyc + 1ULL;
      dm_q.push_back(b);
    }

    if (ram.Read64(kElfTohostPa) != 0ULL && ++drain >= 16) {
      halted = true;
      total_cyc = cyc + 1ULL;
      break;
    }
  }

  auto t1 = std::chrono::steady_clock::now();
  const double wall_sec = std::chrono::duration<double>(t1 - t0).count();
  const uint64_t tohost = ram.Read64(kElfTohostPa);
  const uint64_t sig0 = ram.Read64(kElfSigPa + 0);
  const uint64_t sig1 = ram.Read64(kElfSigPa + 8);
  const uint64_t sig2 = ram.Read64(kElfSigPa + 16);
  const uint64_t sig3 = ram.Read64(kElfSigPa + 24);
  const uint64_t cold_cyc = ram.Read64(kElfTelemCyclesPa);
  const uint64_t cold_ins = ram.Read64(kElfTelemInstretPa);
  const uint64_t warm_cyc = ram.Read64(kElfExtTelemPa + 0);
  const uint64_t warm_ins = ram.Read64(kElfExtTelemPa + 8);
  const uint64_t ext_cnt  = ram.Read64(kElfExtTelemPa + 16);
  const uint64_t mcause = ram.Read64(kElfTrapMcausePa);
  const uint64_t mepc   = ram.Read64(kElfTrapMepcPa);
  const uint64_t mtval  = ram.Read64(kElfTrapMtvalPa);

  const bool sig_ok = halted && (tohost == 1ULL) && (!has_exp_sig || sig1 == exp_sig);
  const double cold_ipc = (cold_cyc > 0) ? (double(cold_ins) / double(cold_cyc)) : 0.0;
  const double warm_ipc = (warm_cyc > 0) ? (double(warm_ins) / double(warm_cyc)) : 0.0;

  std::printf(
      "{\"mode\":\"native_rv64\",\"label\":\"%s\",\"halted\":%s,\"tohost\":%llu,"
      "\"sig\":\"0x%016llx\",\"sig_warm\":\"0x%016llx\",\"sig_ok\":%s,"
      "\"cold\":{\"cycles\":%llu,\"instret\":%llu,\"ipc\":%.4f},"
      "\"warm\":{\"cycles\":%llu,\"instret\":%llu,\"ipc\":%.4f},"
      "\"total_cycles\":%llu,\"sig0\":\"0x%016llx\",\"sig3\":\"0x%016llx\","
      "\"mcause\":%llu,\"mepc\":\"0x%llx\",\"mtval\":\"0x%llx\",\"wall_sec\":%.2f",
      label.c_str(), halted ? "true" : "false",
      static_cast<unsigned long long>(tohost),
      static_cast<unsigned long long>(sig1),
      static_cast<unsigned long long>(sig2),
      sig_ok ? "true" : "false",
      static_cast<unsigned long long>(cold_cyc),
      static_cast<unsigned long long>(cold_ins),
      cold_ipc,
      static_cast<unsigned long long>(warm_cyc),
      static_cast<unsigned long long>(warm_ins),
      warm_ipc,
      static_cast<unsigned long long>(total_cyc),
      static_cast<unsigned long long>(sig0),
      static_cast<unsigned long long>(sig3),
      static_cast<unsigned long long>(mcause),
      static_cast<unsigned long long>(mepc),
      static_cast<unsigned long long>(mtval),
      wall_sec);
  if (ext_cnt > 0 && ext_cnt <= 64) {
    std::printf(",\"ext_words\":[");
    for (uint64_t i = 0; i < ext_cnt; ++i) {
      if (i) std::printf(",");
      std::printf("%llu", static_cast<unsigned long long>(ram.Read64(kElfExtTelemPa + 24 + 8 * i)));
    }
    std::printf("]");
  }
  std::printf("}\n");
  std::fflush(stdout);
  return sig_ok ? 0 : 1;
}

// ============================================================================
// Shared Chimera Guest Runtime (2-Pass: Pass 0 = Cold-Start, Pass 1 = Warm UOC)
// ============================================================================
struct GenericLut { uint16_t idx; uint64_t sw0, sw1, sw2; };
struct GenericCam { uint16_t idx; uint64_t mask, pat, ctrl, desc, imm; };
struct GenericTpl { uint16_t idx; uint64_t word; };

struct GenericPackCfg {
  std::string name;
  uint8_t mode_key = 0;
  uint32_t omni_cfg = 0;
  uint64_t sw0 = 0, sw1 = 0, sw2 = 0, sw3 = 0;
  uint64_t lut_ctrl = 0;
  std::vector<GenericLut> luts;
  std::vector<GenericCam> cams;
  std::vector<uint64_t> pvm;
  std::vector<GenericTpl> tpls;
};

struct MarkerEvent {
  uint64_t va = 0;
  uint64_t guest_cyc = 0;
  uint64_t retired_uops = 0;
  uint64_t uc_hits = 0;
  uint64_t uc_misses = 0;
  uint64_t uc_fills = 0;
  uint64_t coh_inv = 0;
};

struct CohInvEvent {
  uint64_t guest_cyc = 0;
  uint64_t wr_pa = 0;
  uint64_t wr_va = 0;
  uint32_t ppn_exact = 0;
  uint32_t bloom_bits = 0;
  uint64_t uc_hits = 0;
  uint64_t uc_misses = 0;
  uint64_t uc_fills = 0;
};

struct PassMetrics {
  uint64_t guest_cycles = 0;
  uint64_t retired_uops = 0;
  uint64_t uc_hits = 0;
  uint64_t uc_misses = 0;
  uint64_t uc_fills = 0;
  uint64_t emit_uops = 0;
  uint64_t guest_ops = 0;
  uint64_t coh_inv = 0;
  uint32_t ppn_exact_peak = 0;
  uint32_t ppn_bloom_peak = 0;
  uint64_t sitlb_evictions = 0;
  uint64_t stream_exits = 0;
  uint32_t ztso_en_seen = 0;
  uint64_t l2_hits = 0;
  uint64_t l2_misses = 0;
  uint64_t l2_spills = 0;
  uint64_t l2_mac_err = 0;
  uint64_t l2_csr_mac_err = 0;
  uint64_t l2_tampers = 0;
  uint64_t peep_mov = 0;
  uint64_t peep_mem = 0;
  uint64_t peep_shx = 0;
  uint64_t peep_sp = 0;
  uint64_t trap_cause = 0;
  uint64_t trap_epc = 0;
  uint64_t trap_tval = 0;
  uint64_t sig = 0;
  std::vector<MarkerEvent> markers;
  std::vector<CohInvEvent> coh_events;
};

struct ChimeraGuestSpec {
  std::string label;
  GenericPackCfg pack;
  uint64_t entry_va = kFlatCodeVa;
  bool enable_aux6 = true;
  bool enable_ztso = false;
  bool uoc_dis = false;
  bool cache_en = true;
  bool l2_uoc_en = false;
  uint64_t l2_uoc_bytes = kL2UocSizeBytes;
  uint64_t l2_uoc_lat = 14ULL;
  uint64_t l2_uoc_tamper_stride = 0ULL;
  uint64_t pbmt_nc_va = 0ULL;
  bool dump_markers = false;
  bool dump_coh = false;
  bool has_exp_sig = false;
  uint64_t exp_sig = 0;
  std::array<uint64_t, 32> init_x{};
  uint64_t copy_offset_in_guest = 0;
  uint64_t copy_size_bytes = kGuestMapSize;
  uint64_t sig_mem_va = kFlatSigOutVa;
  uint64_t max_cycles = 50000000ULL;
  uint64_t num_passes = 2ULL;
};

void Map4K(FastRam16M* ram, bool host, uint64_t va, uint64_t pa, uint64_t flags) {
  const uint64_t vpn3 = (va >> 39) & 0x1FFULL;
  const uint64_t vpn2 = (va >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  const uint64_t l1_pa = host ? kPtL1Host : kPtL1Guest;
  const uint64_t l0_pa = host ? kPtL0Host : (kPtL0Guest + vpn1 * 0x1000ULL);
  ram->Write64(kPtL3 + vpn3 * 8ULL, MakePte(kPtL2, kPteV));
  ram->Write64(kPtL2 + vpn2 * 8ULL, MakePte(l1_pa, kPteV));
  ram->Write64(l1_pa + vpn1 * 8ULL, MakePte(l0_pa, kPteV));
  ram->Write64(l0_pa + vpn0 * 8ULL, MakePte(pa & ~0xFFFULL, flags));
}

void Install2PassRuntime(FastRam16M* ram, const ChimeraGuestSpec& spec) {
  const uint64_t kHostLeaf = kPteV | kPteR | kPteW | kPteX | kPteA | kPteD;
  const uint64_t kGuestAll = kPteV | kPteR | kPteW | kPteX | kPteU | kPteA | kPteD;

  Map4K(ram, true, kSLaunchPa, kSLaunchPa, kHostLeaf);
  Map4K(ram, true, kTrapSPa,   kTrapSPa,   kHostLeaf);
  Map4K(ram, true, kRegDumpPa, kRegDumpPa, kHostLeaf);

  // Map full 1 MiB guest VA [0x00000000..0x00100000) -> PA [0x80040000..0x80140000)
  for (uint64_t off = 0; off < kGuestMapSize; off += 0x1000ULL) {
    uint64_t pflags = kGuestAll;
    if (spec.pbmt_nc_va != 0ULL && ((kGuestBaseVa + off) == (spec.pbmt_nc_va & ~0xFFFULL))) {
      pflags |= (1ULL << 61);  // Svpbmt NC (Non-Cacheable in L1I/L1D; still UOC-cacheable!)
    }
    Map4K(ram, false, kGuestBaseVa + off, kGuestBasePa + off, pflags);
  }

  const uint64_t src_pa = kBackupBasePa + spec.copy_offset_in_guest;
  const uint64_t dst_pa = kGuestBasePa  + spec.copy_offset_in_guest;
  const uint64_t end_pa = dst_pa + ((spec.copy_size_bytes + 7ULL) & ~7ULL);
  ram->Write64(kPassStatePa + 0x00, 0ULL);
  ram->Write64(kPassStatePa + 0x08, spec.num_passes);
  ram->Write64(kPassStatePa + 0x10, src_pa);
  ram->Write64(kPassStatePa + 0x18, dst_pa);
  ram->Write64(kPassStatePa + 0x20, end_pa);
  ram->Write64(kPassStatePa + 0x28, kGuestBasePa + spec.sig_mem_va);

  // M-Mode Trap Handler
  {
    RvAsm mt(ram, kTrapMPa);
    mt.Csrrw(28, CSR_MSCRATCH, 28);
    for (uint32_t r = 1; r <= 31; ++r) {
      if (r != 28) mt.Sd(r, 28, static_cast<int32_t>(8 * r));
    }
    mt.Csrrw(5, CSR_MSCRATCH, 28);
    mt.Sd(5, 28, 8 * 28);
    mt.Csrrs(6, CSR_MCAUSE, 0);
    mt.Sd(6, 28, 0x100);
    mt.Csrrs(7, CSR_MTVAL, 0);
    mt.Sd(7, 28, 0x108);
    mt.Csrrs(8, CSR_MEPC, 0);
    mt.Sd(8, 28, 0x110);
    mt.Li32(9, static_cast<uint32_t>(kPassStatePa));
    mt.Ld(11, 9, 0x28);   // sig_pa
    mt.Ld(12, 11, 0);
    mt.Sd(12, 28, 0x118);
    mt.Csrrs(12, CSR_ML2UOC_MAC_ERR, 0);
    mt.Sd(12, 28, 0x120);

    // Disable Chimera while in M/S launcher
    mt.Csrrw(0, CSR_SCFG_CHIMERA, 0);

    mt.Addi(13, 0, 8);
    mt.Beq(6, 13, 12);
    mt.Addi(13, 0, 22);
    const uint64_t br_bad_cause_pc = mt.pc();
    mt.Bne(6, 13, 0);

    mt.Ld(14, 9, 0x00);
    mt.Addi(14, 14, 1);
    mt.Sd(14, 9, 0x00);
    mt.Ld(15, 9, 0x08);
    const uint64_t br_done_passes_pc = mt.pc();
    mt.Bgeu(14, 15, 0);

    mt.Addi(28, 28, 0x200);
    mt.Csrrw(0, CSR_MSCRATCH, 28);

    // Coherently restore ONLY modified words (skips untouched .text so UOC stays warm!)
    mt.Ld(16, 9, 0x10);
    mt.Ld(17, 9, 0x18);
    mt.Ld(18, 9, 0x20);
    const uint64_t br_skip_copy_pc = mt.pc();
    mt.Bgeu(17, 18, 0);
    const uint64_t copy_loop_pc = mt.pc();
    mt.Ld(19, 16, 0);
    mt.Ld(20, 17, 0);
    mt.Beq(19, 20, 8);
    mt.Sd(19, 17, 0);
    mt.Addi(16, 16, 8);
    mt.Addi(17, 17, 8);
    mt.Bltu(17, 18, static_cast<int32_t>(copy_loop_pc - mt.pc()));
    const uint64_t after_copy_pc = mt.pc();
    ram->Write32(br_skip_copy_pc, RvAsm::B(static_cast<int32_t>(after_copy_pc - br_skip_copy_pc), 18, 17, 7));

    mt.Sd(0, 11, 0);
    mt.Fence();

    mt.Li32(10, (3u << 9) | (3u << 13) | (1u << 11));
    mt.Csrrw(0, CSR_MSTATUS, 10);
    mt.Li32(10, static_cast<uint32_t>(kSLaunchPa));
    mt.Csrrw(0, CSR_MEPC, 10);
    mt.Mret();

    const uint64_t halt_label_pc = mt.pc();
    ram->Write32(br_bad_cause_pc, RvAsm::B(static_cast<int32_t>(halt_label_pc - br_bad_cause_pc), 13, 6, 1));
    ram->Write32(br_done_passes_pc, RvAsm::B(static_cast<int32_t>(halt_label_pc - br_done_passes_pc), 15, 14, 7));

    // Flush kRegDumpPa AND kGuestBasePa+kFlatSigOutVa (sig + extra guest words) to backing RAM
    mt.Li32(13, static_cast<uint32_t>(kRegDumpPa));
    for (int i = 0; i < 20; ++i) {
      mt.CboFlush(13);
      mt.Addi(13, 13, 64);
    }
    mt.Li32(13, static_cast<uint32_t>(kGuestBasePa + kFlatSigOutVa));
    for (int i = 0; i < 8; ++i) {
      mt.CboFlush(13);
      mt.Addi(13, 13, 64);
    }
    mt.Fence();
    mt.Addi(10, 0, 1);
    mt.Li32(11, static_cast<uint32_t>(kTohostPa));
    mt.Sd(10, 11, 0);
    mt.CboFlush(11);
    mt.Fence();
    mt.Wfi();
  }

  // S-Mode Launcher (`kSLaunchPa`)
  {
    RvAsm s(ram, kSLaunchPa);
    s.Csrrw(0, CSR_SLINMEM_BASE, 0);
    s.Csrrw(0, CSR_SLINMEM_LIMIT, 0);
    s.Li32(10, 0x3u);
    s.Csrrw(0, CSR_SSYS_INTERCEPT, 10);
    s.Csrrw(0, CSR_SAUX6, 0);
    const uint32_t scfg = (static_cast<uint32_t>(spec.pack.mode_key) << 3) |
                          (spec.uoc_dis ? (1u << 11) : 0x0u) |
                          (spec.enable_aux6 ? 0x2u : 0x0u);
    s.Li32(10, scfg);
    s.Csrrw(0, CSR_SCFG_CHIMERA, 10);
    s.Li64(10, spec.entry_va, 11);
    s.Csrrw(0, CSR_SEPC, 10);
    s.Li32(10, 1u << 8);
    s.Csrrc(0, CSR_SSTATUS, 10);
    for (int r = 0; r < 32; ++r) {
      ram->Write64(kSLaunchPa + 0x800ULL + 8ULL * r, spec.init_x[r]);
    }
    s.Li32(28, static_cast<uint32_t>(kSLaunchPa + 0x800ULL));
    for (uint32_t r = 1; r <= 31; ++r) {
      if (r != 28) s.Ld(r, 28, static_cast<int32_t>(8 * r));
    }
    s.Ld(28, 28, 8 * 28);
    s.Sret();
  }

  // M-Mode Reset Vector (`kResetPa`)
  {
    RvAsm m(ram, kResetPa);
    m.Li32(10, static_cast<uint32_t>(kTrapMPa));
    m.Csrrw(0, CSR_MTVEC, 10);
    m.Li32(10, static_cast<uint32_t>(kRegDumpPa));
    m.Csrrw(0, CSR_MSCRATCH, 10);
    m.Li32(10, static_cast<uint32_t>(kTrapSPa));
    m.Csrrw(0, CSR_STVEC, 10);
    m.Csrrw(0, CSR_MEDELEG, 0);
    m.Addi(10, 0, 7);
    m.Csrrw(0, CSR_MCOUNTEREN, 10);
    m.Addi(10, 0, -1);
    m.Csrrw(0, CSR_PMPADDR0, 10);
    m.Addi(10, 0, 0x1F);
    m.Csrrw(0, CSR_PMPCFG0, 10);
    m.Li32(10, (3u << 9) | (3u << 13) | (1u << 11));
    m.Csrrw(0, CSR_MSTATUS, 10);
    m.Addi(10, 0, spec.enable_ztso ? 1 : 0);
    m.Csrrw(0, CSR_MCFG_ZTSO, 10);
    m.Csrrw(0, CSR_MCFG_MMU, 0);
    if (spec.l2_uoc_en) {
      // Configure & lock hardware-secured L2-UOC DRAM carve-out in M-mode before entering S/U!
      m.Li64(10, kL2UocBasePa, 11);
      m.Csrrw(0, CSR_ML2UOC_BASE, 10);
      m.Li64(10, spec.l2_uoc_bytes - 1ULL, 11);
      m.Csrrw(0, CSR_ML2UOC_MASK, 10);
      m.Addi(10, 0, 3);  // en=1, lock=1
      m.Csrrw(0, CSR_ML2UOC_CFG, 10);
    }
    m.Csrrw(0, CSR_SENVCFG, 0);
    if (spec.pbmt_nc_va != 0ULL) {
      m.Li64(10, 1ULL << 62, 11);  // MENVCFG.PBMTE = 1
      m.Csrrw(0, CSR_MENVCFG, 10);
    } else {
      m.Csrrw(0, CSR_MENVCFG, 0);
    }
    m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12), 11);
    m.Csrrw(0, CSR_SATP, 10);
    m.SfenceVma();
    m.Li32(10, static_cast<uint32_t>(kSLaunchPa));
    m.Csrrw(0, CSR_MEPC, 10);
    m.Mret();
  }
}

bool LoadGenericPack(Vw4_chimera_mpu_top* dut, const GenericPackCfg& pack, uint32_t* hash_out) {
  auto RawTick = [&]() {
    dut->clk_i = 0; dut->eval();
    dut->clk_i = 1; dut->eval();
  };
  auto PulseCfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    dut->chimera_cfg_valid_i   = 1;
    dut->chimera_cfg_op_i      = op;
    dut->chimera_cfg_idx_i     = idx;
    dut->chimera_cfg_subword_i = sw;
    dut->chimera_cfg_data_i    = data;
    RawTick();
    dut->chimera_cfg_valid_i   = 0;
  };
  auto PulseXcmd = [&](uint8_t op, uint64_t arg = 0) {
    dut->chimera_xcmd_valid_i = 1;
    dut->chimera_xcmd_op_i    = op;
    dut->chimera_xcmd_arg_i   = arg;
    RawTick();
    dut->chimera_xcmd_valid_i = 0;
  };

  const auto* rp = dut->rootp;
  const uint32_t rej_pre =
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__reject_ctr_q;

  PulseXcmd(1, 0);  // STAGE
  PulseCfg(3, 0, 0, pack.sw0);
  PulseCfg(3, 0, 1, pack.sw1);
  PulseCfg(3, 0, 2, pack.sw2);
  PulseCfg(3, 0, 3, pack.sw3);
  PulseCfg(6, 0, 0, static_cast<uint64_t>(pack.omni_cfg));
  PulseCfg(5, 0, 0, pack.lut_ctrl);
  for (const auto& e : pack.luts) {
    PulseCfg(4, e.idx, 0, e.sw0);
    PulseCfg(4, e.idx, 1, e.sw1);
    PulseCfg(4, e.idx, 2, e.sw2);
  }
  for (const auto& c : pack.cams) {
    const uint16_t cam_idx = static_cast<uint16_t>(c.idx << 5);
    PulseCfg(0, cam_idx, 0, c.mask);
    PulseCfg(0, cam_idx, 1, c.pat);
    PulseCfg(0, cam_idx, 2, c.ctrl);
    PulseCfg(0, cam_idx, 3, c.desc);
    PulseCfg(0, cam_idx, 4, c.imm);
  }
  for (size_t i = 0; i < pack.pvm.size(); ++i) {
    const uint16_t pidx = static_cast<uint16_t>(i & 0x3FFu);
    const uint8_t  psw  = static_cast<uint8_t>((i >> 10) & 0x1u);
    PulseCfg(1, pidx, psw, pack.pvm[i]);
  }
  for (const auto& t : pack.tpls) {
    PulseCfg(2, t.idx, 0, t.word);
  }

  PulseXcmd(2, 0);  // VALIDATE
  PulseXcmd(3, 0);  // ACTIVATE
  for (int i = 0; i < 6; ++i) RawTick();
  PulseXcmd(4, 0);  // ENTER
  for (int i = 0; i < 4; ++i) RawTick();

  const uint32_t rej_post =
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__reject_ctr_q;
  const uint8_t st =
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__pack_state_q;
  const uint8_t av =
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__active_valid_q;
  const uint8_t en =
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__chimera_entered_q;
  *hash_out =
      rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__active_pack_hash_q;
  return (av != 0) && (en != 0) && (st == 3u) && (rej_post == rej_pre);
}

int Execute2PassChimera(FastRam16M* ram, const ChimeraGuestSpec& spec, const std::string& sha256) {
  Install2PassRuntime(ram, spec);
  auto t0 = std::chrono::steady_clock::now();
  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vw4_chimera_mpu_top>(ctx.get());
  ResetDut(dut.get());
  dut->cache_en_i = spec.cache_en ? 1 : 0;

  uint32_t pack_hash = 0;
  if (!LoadGenericPack(dut.get(), spec.pack, &pack_hash)) {
    std::fprintf(stderr, "ERROR: Pack %s failed to load/activate!\n", spec.pack.name.c_str());
    return 1;
  }

  struct ImBeat { uint64_t rdata; uint8_t id; uint8_t ep; uint8_t len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; };
  struct L2Beat { std::array<uint32_t, 16> data{}; bool err = false; uint64_t rdy = 0; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  std::deque<L2Beat> l2_q;
  std::vector<uint8_t> l2_dram(spec.l2_uoc_en ? static_cast<size_t>(spec.l2_uoc_bytes) : 64u, 0u);
  uint64_t l2_rd_beat0_cnt = 0;
  uint64_t l2_tamper_total = 0;

  std::array<PassMetrics, 2> pm{};
  int cur_u_pass = -1;
  bool in_u_mode = false;
  uint32_t commit_enter = 0;
  uint32_t gop_enter = 0;
  uint32_t sitlb_ev_enter = 0;
  uint32_t l2_hit_enter = 0, l2_miss_enter = 0, l2_spill_enter = 0, l2_mac_enter = 0;
  uint64_t l2_tamp_enter = 0;
  uint32_t peep_mov_enter = 0, peep_mem_enter = 0, peep_shx_enter = 0, peep_sp_enter = 0;
  int drain = 0;
  bool halted = false;

  struct TraceRec { uint64_t cyc, pc0; uint8_t mask, tcode; uint16_t cls; };
  std::array<TraceRec, 32> tr_ring{};
  size_t tr_wr = 0;

  const auto* rp = dut->rootp;

  for (uint64_t cyc = 0; cyc < spec.max_cycles; ++cyc) {
    dut->clk_i = 0;
    dut->imem_req_ready_i = (im_q.size() < 4u) ? 1 : 0;
    dut->dmem_req_ready_i = (dm_q.size() < 4u) ? 1 : 0;
    if (!im_q.empty() && im_q.front().rdy <= cyc) {
      dut->imem_rsp_valid_i = 1;
      dut->imem_rsp_rdata_i = im_q.front().rdata;
      dut->imem_rsp_id_i    = im_q.front().id;
      dut->imem_rsp_epoch_i = im_q.front().ep;
      dut->imem_rsp_len_i   = im_q.front().len;
    } else {
      dut->imem_rsp_valid_i = 0;
    }
    if (!dm_q.empty() && dm_q.front().rdy <= cyc) {
      dut->dmem_rsp_valid_i = 1;
      dut->dmem_rsp_rdata_i = dm_q.front().rdata;
    } else {
      dut->dmem_rsp_valid_i = 0;
    }
    dut->l2uoc_mem_req_ready_i = (l2_q.size() < 4u) ? 1 : 0;
    if (!l2_q.empty() && l2_q.front().rdy <= cyc) {
      dut->l2uoc_mem_rsp_valid_i = 1;
      dut->l2uoc_mem_rsp_err_i   = l2_q.front().err ? 1 : 0;
      for (int wi = 0; wi < 16; ++wi) dut->l2uoc_mem_rsp_rdata_i[wi] = l2_q.front().data[wi];
    } else {
      dut->l2uoc_mem_rsp_valid_i = 0;
      dut->l2uoc_mem_rsp_err_i   = 0;
    }
    dut->eval();

    const bool l2_req = dut->l2uoc_mem_req_valid_o && dut->l2uoc_mem_req_ready_i;
    const bool l2_we  = dut->l2uoc_mem_req_we_o != 0;
    const uint64_t l2_a = dut->l2uoc_mem_req_addr_o;
    const uint8_t  l2_src = dut->l2uoc_mem_req_src_id_o;
    std::array<uint32_t, 16> l2_wdata{};
    if (l2_req && l2_we) {
      for (int wi = 0; wi < 16; ++wi) l2_wdata[wi] = dut->l2uoc_mem_req_wdata_o[wi];
    }
    const bool l2_rsp = dut->l2uoc_mem_rsp_valid_i && dut->l2uoc_mem_rsp_ready_o;

    const bool im_req = dut->imem_req_valid_o && dut->imem_req_ready_i;
    const uint64_t im_a = dut->imem_req_addr_o;
    const uint8_t im_sz = dut->imem_req_size_o;
    const uint8_t im_id = dut->imem_req_id_o;
    const uint8_t im_ep = dut->imem_req_epoch_o;
    const bool im_rsp = dut->imem_rsp_valid_i && dut->imem_rsp_ready_o;

    const bool dm_req = dut->dmem_req_valid_o && dut->dmem_req_ready_i;
    const bool dm_we  = dut->dmem_req_we_o != 0;
    const uint64_t dm_a = dut->dmem_req_addr_o;
    const uint64_t dm_w = dut->dmem_req_wdata_o;
    const uint8_t dm_s  = dut->dmem_req_wstrb_o;
    const bool dm_rsp = dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o;

    // Sample combinational pre-edge signals while clk_i == 0
    const bool br_emit_rdy =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_br_emit_ready_w != 0u;
    const bool uc_hit_pulse =
        (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__guest_uc_hit_fire_c != 0u) ||
        ((rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__s2_hit_good_c != 0u) && br_emit_rdy);
    const bool uc_fill_pulse =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__af_commit_q != 0u;
    const bool uc_probe_miss =
        (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_uoc_probing_q != 0u) &&
        (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__uoc_hit_o == 0u) &&
        (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_uoc_lk_hold_c == 0u) &&
        (rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_redir_valid_c == 0u);
    const uint8_t eff_emit_mask = br_emit_rdy
        ? rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_eff_emit_valid_c
        : 0u;
    const bool coh_inv_pulse =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_uoc_coh_inv_c != 0u;
    const bool coh_wr_v =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__coh_wr_valid_q != 0u;
    const uint64_t coh_wr_pa =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__coh_wr_addr_q;
    const bool stream_exit_pulse =
        rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_stream_exit_redir_q != 0u;
    const uint32_t pre_ppn_exact =
        Popcount16(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_uoc_ppn_v_q);
    const uint32_t pre_bloom_bits =
        PopcountBloom512(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_uoc_ppn_bloom_q);

    dut->clk_i = 1;
    dut->eval();

    if (dut->priv_mode_o == 0u) {
      if (!in_u_mode) {
        in_u_mode = true;
        if (cur_u_pass < 1) ++cur_u_pass;
        commit_enter = dut->commit_ctr_o;
        gop_enter = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_emit__DOT__guest_op_ctr_q;
        sitlb_ev_enter = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_sitlb_evict_ctr_q;
        l2_hit_enter   = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_l2_uoc__DOT__l2_hit_ctr_w;
        l2_miss_enter  = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_l2_uoc__DOT__l2_miss_ctr_w;
        l2_spill_enter = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_l2_uoc__DOT__l2_spill_wr_ctr_w;
        l2_mac_enter   = rp->w4_chimera_mpu_top__DOT__u_core__DOT__cvm_l2uoc_mac_err_ctr_w;
        l2_tamp_enter  = l2_tamper_total;
        peep_mov_enter = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_peephole__DOT__peep_tot_mov_w;
        peep_mem_enter = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_peephole__DOT__peep_tot_mem_w;
        peep_shx_enter = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_peephole__DOT__peep_tot_shx_w;
        peep_sp_enter  = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_peephole__DOT__peep_tot_sp_w;
      }
      auto& p = pm[cur_u_pass];
      ++p.guest_cycles;
      if (uc_hit_pulse)      ++p.uc_hits;
      if (uc_probe_miss)     ++p.uc_misses;
      if (uc_fill_pulse)     ++p.uc_fills;
      if (stream_exit_pulse) ++p.stream_exits;
      if (rp->w4_chimera_mpu_top__DOT__u_core__DOT__u_csr__DOT__ztso_en_q) p.ztso_en_seen = 1u;

      p.sitlb_evictions = uint64_t(uint32_t(
          rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_sitlb_evict_ctr_q - sitlb_ev_enter));

      const uint32_t post_ppn_exact =
          Popcount16(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_uoc_ppn_v_q);
      const uint32_t post_bloom_bits =
          PopcountBloom512(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_uoc_ppn_bloom_q);
      if (post_ppn_exact > p.ppn_exact_peak)  p.ppn_exact_peak = post_ppn_exact;
      if (post_bloom_bits > p.ppn_bloom_peak) p.ppn_bloom_peak = post_bloom_bits;
      if (pre_ppn_exact > p.ppn_exact_peak)   p.ppn_exact_peak = pre_ppn_exact;
      if (pre_bloom_bits > p.ppn_bloom_peak)  p.ppn_bloom_peak = pre_bloom_bits;

      if (coh_inv_pulse) {
        ++p.coh_inv;
        if (spec.dump_coh && p.coh_events.size() < 256u) {
          const uint64_t wva = (coh_wr_pa >= kGuestBasePa && coh_wr_pa < kGuestBasePa + kGuestMapSize)
                                   ? (coh_wr_pa - kGuestBasePa)
                                   : 0xFFFFFFFFFFFFFFFFULL;
          p.coh_events.push_back({p.guest_cycles, coh_wr_pa, wva, pre_ppn_exact, pre_bloom_bits,
                                  p.uc_hits, p.uc_misses, p.uc_fills});
        }
      }

      if (spec.dump_markers && coh_wr_v &&
          coh_wr_pa >= (kGuestBasePa + kFlatMarkerLoVa) &&
          coh_wr_pa <  (kGuestBasePa + kFlatMarkerHiVa)) {
        const uint64_t mva = coh_wr_pa - kGuestBasePa;
        const uint64_t cur_ret = uint64_t(uint32_t(dut->commit_ctr_o - commit_enter));
        p.markers.push_back({mva, p.guest_cycles, cur_ret, p.uc_hits, p.uc_misses, p.uc_fills, p.coh_inv});
      }

      for (int l = 0; l < 4; ++l) {
        if ((eff_emit_mask >> l) & 1u) ++p.emit_uops;
      }
      if (eff_emit_mask != 0u ||
          rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_eff_trap_valid_c != 0u) {
        uint64_t pc0 = uint64_t(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_emit_pc_w[0]) |
                       (uint64_t(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_emit_pc_w[1]) << 32);
        tr_ring[tr_wr & 31u] = {
            cyc, pc0, eff_emit_mask,
            rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_emit__DOT__trap_code_c,
            rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__cvm_emit_class_w};
        ++tr_wr;
      }
    } else if (in_u_mode) {
      in_u_mode = false;
      auto& p = pm[cur_u_pass];
      const uint32_t c_exit = dut->commit_ctr_o;
      const uint32_t g_exit = rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_emit__DOT__guest_op_ctr_q;
      p.retired_uops = uint64_t(uint32_t(c_exit - commit_enter));
      p.guest_ops    = uint64_t(uint32_t(g_exit - gop_enter));
      p.l2_hits      = uint64_t(uint32_t(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_l2_uoc__DOT__l2_hit_ctr_w - l2_hit_enter));
      p.l2_misses    = uint64_t(uint32_t(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_l2_uoc__DOT__l2_miss_ctr_w - l2_miss_enter));
      p.l2_spills    = uint64_t(uint32_t(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_l2_uoc__DOT__l2_spill_wr_ctr_w - l2_spill_enter));
      p.l2_mac_err   = uint64_t(uint32_t(rp->w4_chimera_mpu_top__DOT__u_core__DOT__cvm_l2uoc_mac_err_ctr_w - l2_mac_enter));
      p.l2_tampers   = l2_tamper_total - l2_tamp_enter;
      p.peep_mov     = uint64_t(uint32_t(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_peephole__DOT__peep_tot_mov_w - peep_mov_enter));
      p.peep_mem     = uint64_t(uint32_t(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_peephole__DOT__peep_tot_mem_w - peep_mem_enter));
      p.peep_shx     = uint64_t(uint32_t(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_peephole__DOT__peep_tot_shx_w - peep_shx_enter));
      p.peep_sp      = uint64_t(uint32_t(rp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_chimera_legacy_fe__DOT__u_cvm_fe__DOT__g_peephole__DOT__peep_tot_sp_w - peep_sp_enter));
    }

    if (im_rsp) im_q.pop_front();
    if (im_req) {
      ImBeat b{};
      if (im_sz >= 3u) {
        b.rdata = ram->Read64(im_a & ~7ULL);
        b.len = 4;
      } else {
        const uint32_t w = ram->Read32(im_a);
        b.rdata = w;
        b.len = ((w & 3u) == 3u) ? 4 : 2;
      }
      b.id = im_id; b.ep = im_ep; b.rdy = cyc + 1ULL;
      im_q.push_back(b);
    }
    if (dm_rsp) dm_q.pop_front();
    if (dm_req) {
      DmBeat b{};
      if (dm_we) {
        ram->Write64(dm_a, dm_w, dm_s);
        b.rdata = 0;
      } else {
        b.rdata = ram->Read64(dm_a & ~7ULL);
      }
      b.rdy = cyc + 1ULL;
      dm_q.push_back(b);
    }
    if (l2_rsp) l2_q.pop_front();
    if (l2_req) {
      const bool in_range = spec.l2_uoc_en && (l2_src == 0xEu) &&
                            (l2_a >= kL2UocBasePa) &&
                            ((l2_a - kL2UocBasePa) + 64ULL <= spec.l2_uoc_bytes) &&
                            ((l2_a & 63ULL) == 0ULL);
      if (l2_we) {
        if (in_range) {
          const size_t off = static_cast<size_t>(l2_a - kL2UocBasePa);
          std::memcpy(l2_dram.data() + off, l2_wdata.data(), 64u);
        }
      } else {
        L2Beat b{};
        b.rdy = cyc + spec.l2_uoc_lat;
        if (in_range) {
          const size_t off = static_cast<size_t>(l2_a - kL2UocBasePa);
          std::memcpy(b.data.data(), l2_dram.data() + off, 64u);
          b.err = false;
          // Live tamper attack injector: flip 1 bit in Beat 0 every N L2 reads!
          if (spec.l2_uoc_tamper_stride > 0ULL && ((off & 64u) == 0u)) {
            ++l2_rd_beat0_cnt;
            if ((l2_rd_beat0_cnt % spec.l2_uoc_tamper_stride) == 0ULL) {
              b.data[0] ^= 0x00000001u;
              ++l2_tamper_total;
            }
          }
        } else {
          b.err = true;
        }
        l2_q.push_back(b);
      }
    }

    if (ram->Read64(kTohostPa) != 0ULL && ++drain >= 16) {
      halted = true;
      break;
    }
  }

  auto t1 = std::chrono::steady_clock::now();
  const double wall_sec = std::chrono::duration<double>(t1 - t0).count();

  for (int pass = 0; pass < 2; ++pass) {
    const uint64_t base = kRegDumpPa + uint64_t(pass) * 0x200ULL;
    pm[pass].trap_cause = ram->Read64(base + 0x100ULL);
    pm[pass].trap_tval  = ram->Read64(base + 0x108ULL);
    pm[pass].trap_epc   = ram->Read64(base + 0x110ULL);
    pm[pass].sig        = ram->Read64(base + 0x118ULL);
    pm[pass].l2_csr_mac_err = ram->Read64(base + 0x120ULL);
  }

  const bool ok0 = halted && (pm[0].trap_cause == 8ULL || pm[0].trap_cause == 22ULL) &&
                   (!spec.has_exp_sig || pm[0].sig == spec.exp_sig);
  const bool ok1 = (spec.num_passes < 2ULL)
                       ? ok0
                       : (halted && (pm[1].trap_cause == 8ULL || pm[1].trap_cause == 22ULL) &&
                          (pm[1].sig == pm[0].sig) && (!spec.has_exp_sig || pm[1].sig == spec.exp_sig));

  auto PrintPass = [&](const char* key, const PassMetrics& p) {
    const uint64_t tot = p.uc_hits + p.uc_misses;
    const double hit_pct = (tot > 0) ? (100.0 * double(p.uc_hits) / double(tot)) : 0.0;
    const double ipc = (p.guest_cycles > 0) ? (double(p.retired_uops) / double(p.guest_cycles)) : 0.0;
    std::printf(
        "\"%s\":{\"sig\":\"0x%016llx\",\"cycles\":%llu,\"retired_uops\":%llu,\"emit_uops\":%llu,"
        "\"ipc\":%.4f,\"uoc_hits\":%llu,\"uoc_misses\":%llu,\"uoc_fills\":%llu,\"uoc_hit_pct\":%.2f,"
        "\"coh_inv\":%llu,\"ppn_exact_peak\":%u,\"ppn_bloom_peak\":%u,"
        "\"sitlb_evictions\":%llu,\"stream_exits\":%llu,\"ztso_en\":%u,"
        "\"l2_hits\":%llu,\"l2_misses\":%llu,\"l2_spills\":%llu,\"l2_mac_err\":%llu,"
        "\"l2_csr_mac_err\":%llu,\"l2_tampers\":%llu,"
        "\"peep_mov\":%llu,\"peep_mem\":%llu,\"peep_shx\":%llu,\"peep_sp\":%llu,"
        "\"trap_cause\":%llu,\"trap_epc\":\"0x%llx\",\"trap_tval\":\"0x%llx\"",
        key,
        static_cast<unsigned long long>(p.sig),
        static_cast<unsigned long long>(p.guest_cycles),
        static_cast<unsigned long long>(p.retired_uops),
        static_cast<unsigned long long>(p.emit_uops),
        ipc,
        static_cast<unsigned long long>(p.uc_hits),
        static_cast<unsigned long long>(p.uc_misses),
        static_cast<unsigned long long>(p.uc_fills),
        hit_pct,
        static_cast<unsigned long long>(p.coh_inv),
        p.ppn_exact_peak,
        p.ppn_bloom_peak,
        static_cast<unsigned long long>(p.sitlb_evictions),
        static_cast<unsigned long long>(p.stream_exits),
        p.ztso_en_seen,
        static_cast<unsigned long long>(p.l2_hits),
        static_cast<unsigned long long>(p.l2_misses),
        static_cast<unsigned long long>(p.l2_spills),
        static_cast<unsigned long long>(p.l2_mac_err),
        static_cast<unsigned long long>(p.l2_csr_mac_err),
        static_cast<unsigned long long>(p.l2_tampers),
        static_cast<unsigned long long>(p.peep_mov),
        static_cast<unsigned long long>(p.peep_mem),
        static_cast<unsigned long long>(p.peep_shx),
        static_cast<unsigned long long>(p.peep_sp),
        static_cast<unsigned long long>(p.trap_cause),
        static_cast<unsigned long long>(p.trap_epc),
        static_cast<unsigned long long>(p.trap_tval));
    if (spec.dump_markers) {
      std::printf(",\"markers\":[");
      for (size_t i = 0; i < p.markers.size(); ++i) {
        const auto& m = p.markers[i];
        if (i) std::printf(",");
        std::printf("{\"va\":\"0x%llx\",\"cyc\":%llu,\"ret\":%llu,\"hits\":%llu,\"miss\":%llu,\"fills\":%llu,\"coh\":%llu}",
                    (unsigned long long)m.va, (unsigned long long)m.guest_cyc,
                    (unsigned long long)m.retired_uops, (unsigned long long)m.uc_hits,
                    (unsigned long long)m.uc_misses, (unsigned long long)m.uc_fills,
                    (unsigned long long)m.coh_inv);
      }
      std::printf("]");
    }
    if (spec.dump_coh) {
      std::printf(",\"coh_events\":[");
      for (size_t i = 0; i < p.coh_events.size(); ++i) {
        const auto& e = p.coh_events[i];
        if (i) std::printf(",");
        std::printf("{\"cyc\":%llu,\"wr_va\":\"0x%llx\",\"ppn\":%u,\"bloom\":%u,\"hits\":%llu,\"miss\":%llu,\"fills\":%llu}",
                    (unsigned long long)e.guest_cyc, (unsigned long long)e.wr_va,
                    e.ppn_exact, e.bloom_bits,
                    (unsigned long long)e.uc_hits, (unsigned long long)e.uc_misses,
                    (unsigned long long)e.uc_fills);
      }
      std::printf("]");
    }
    std::printf("}");
  };

  std::printf("{\"mode\":\"chimera_hw\",\"label\":\"%s\",\"pack\":\"%s\",\"pack_hash\":\"0x%08x\","
              "\"sha256\":\"%s\",\"halted\":%s,\"ok\":%s,",
              spec.label.c_str(), spec.pack.name.c_str(), pack_hash,
              sha256.c_str(), halted ? "true" : "false", (ok0 && ok1) ? "true" : "false");
  PrintPass("cold", pm[0]);
  std::printf(",");
  PrintPass("warm", pm[1]);
  std::printf(",\"wall_sec\":%.2f}\n", wall_sec);
  std::fflush(stdout);

  if (!ok0 || !ok1) {
    std::fprintf(stderr, "DIAG [%s]: halted=%d p0(cause=%llu epc=0x%llx tval=0x%llx sig=0x%016llx w0=0x%llx w1=0x%llx) p1(cause=%llu epc=0x%llx sig=0x%016llx)\n",
                 spec.label.c_str(), halted ? 1 : 0,
                 (unsigned long long)pm[0].trap_cause, (unsigned long long)pm[0].trap_epc,
                 (unsigned long long)pm[0].trap_tval, (unsigned long long)pm[0].sig,
                 (unsigned long long)ram->Read64(kGuestBasePa + 0x808ULL),
                 (unsigned long long)ram->Read64(kGuestBasePa + 0x810ULL),
                 (unsigned long long)pm[1].trap_cause, (unsigned long long)pm[1].trap_epc,
                 (unsigned long long)pm[1].sig);
    const size_t n = std::min<size_t>(tr_wr, 32u);
    for (size_t i = 0; i < n; ++i) {
      const auto& t = tr_ring[(tr_wr - n + i) & 31u];
      std::fprintf(stderr, "  tr cyc=%llu pc0=0x%llx mask=0x%x cls=0x%03x tcode=%u\n",
                   (unsigned long long)t.cyc, (unsigned long long)t.pc0, t.mask, t.cls, t.tcode);
    }
  }
  return (ok0 && ok1) ? 0 : 1;
}

#define LOAD_HW_HEADER_PACK(Ns, PackName) \
  ([&]() { \
    GenericPackCfg p; \
    p.name     = (PackName); \
    p.mode_key = Ns::kModeVal; \
    p.omni_cfg = Ns::kOmniCfgWord; \
    p.sw0      = Ns::kManifestSw0; \
    p.sw1      = Ns::kManifestSw1; \
    p.sw2      = Ns::kManifestSw2; \
    p.sw3      = Ns::kManifestSw3; \
    p.lut_ctrl = Ns::kLutCtrlWord; \
    for (const auto& e : Ns::GetLutEntries()) p.luts.push_back({e.idx, e.sw0, e.sw1, e.sw2}); \
    for (const auto& c : Ns::GetCamEntries()) p.cams.push_back({c.idx, c.mask, c.pat, c.ctrl, c.desc, c.imm}); \
    p.pvm = Ns::GetParseVmProg(); \
    for (const auto& t : Ns::GetTplEntries()) p.tpls.push_back({t.idx, t.word}); \
    return p; \
  }())

int RunFlatBinHw(const std::string& bin_path, const std::string& isa,
                 const std::string& label, const std::string& sha256,
                 bool has_exp_sig, uint64_t exp_sig,
                 uint64_t max_cycles, uint64_t num_passes,
                 bool uoc_dis, bool cache_en, uint64_t pbmt_nc_va,
                 bool dump_markers, bool dump_coh,
                 uint64_t copy_off, uint64_t copy_len,
                 bool l2_uoc_en, uint64_t l2_uoc_bytes, uint64_t l2_uoc_lat, uint64_t l2_uoc_tamper_stride,
                 bool no_peephole, bool no_sp_fold) {
  std::ifstream f(bin_path, std::ios::binary);
  if (!f) {
    std::fprintf(stderr, "ERROR: Cannot open binary %s\n", bin_path.c_str());
    return 1;
  }
  std::vector<uint8_t> img((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
  if (img.empty() || kFlatCodeVa + img.size() > 0xE0000ULL) {
    std::fprintf(stderr, "ERROR: Invalid binary size %zu\n", img.size());
    return 1;
  }

  FastRam16M ram;
  ram.WriteBytes(kGuestBasePa + kFlatCodeVa, img.data(), img.size());
  ram.WriteBytes(kBackupBasePa + kFlatCodeVa, img.data(), img.size());

  ChimeraGuestSpec spec;
  spec.label = label;
  spec.max_cycles = max_cycles;
  spec.num_passes = num_passes;
  spec.entry_va = kFlatCodeVa;
  spec.enable_aux6 = true;
  spec.uoc_dis = uoc_dis;
  spec.cache_en = cache_en;
  spec.l2_uoc_en = l2_uoc_en;
  spec.l2_uoc_bytes = l2_uoc_bytes;
  spec.l2_uoc_lat = l2_uoc_lat;
  spec.l2_uoc_tamper_stride = l2_uoc_tamper_stride;
  spec.pbmt_nc_va = pbmt_nc_va;
  spec.dump_markers = dump_markers;
  spec.dump_coh = dump_coh;
  spec.has_exp_sig = has_exp_sig;
  spec.exp_sig = exp_sig;
  spec.copy_offset_in_guest = copy_off;
  spec.copy_size_bytes = copy_len;
  spec.sig_mem_va = kFlatSigOutVa;

  if (isa == "aarch64") {
    spec.pack = LOAD_HW_HEADER_PACK(chimera_v2_hw_aarch64_omni_v2, "aarch64_omni_v2");
    if (!no_sp_fold) spec.pack.omni_cfg |= (24u << 16);
    if (no_peephole) spec.pack.omni_cfg |= (1u << 22);
    const uint32_t svc0 = 0xD4000001u;
    ram.Write32(kGuestBasePa + kFlatExitVa, svc0);
    ram.Write32(kBackupBasePa + kFlatExitVa, svc0);
    spec.init_x[1]  = kFlatSigOutVa;   // guest x0 = out_ptr (dedicated page 0xFC000)
    spec.init_x[24] = kFlatStackVa;    // guest SP = 0xF8000
    spec.init_x[31] = kFlatExitVa;     // guest x30 (LR) = 0x0F00
  } else if (isa == "x86_64") {
    spec.pack = LOAD_HW_HEADER_PACK(chimera_v2_hw_x86_64_omni_v2, "x86_64_omni_v2");
    if (!no_sp_fold) spec.pack.omni_cfg |= (12u << 16);
    if (no_peephole) spec.pack.omni_cfg |= (1u << 22);
    spec.enable_ztso = true;
    const uint8_t sysc[2] = {0x0Fu, 0x05u};
    ram.WriteBytes(kGuestBasePa + kFlatExitVa, sysc, 2);
    ram.WriteBytes(kBackupBasePa + kFlatExitVa, sysc, 2);
    const uint64_t rsp_init = kFlatStackVa - 8ULL;
    ram.Write64(kGuestBasePa + rsp_init, kFlatExitVa);
    ram.Write64(kBackupBasePa + rsp_init, kFlatExitVa);
    spec.init_x[15] = kFlatSigOutVa;   // RDI -> x15 (dedicated page 0xFC000)
    spec.init_x[12] = rsp_init;        // RSP -> x12
  } else {
    std::fprintf(stderr, "ERROR: Unknown --isa %s\n", isa.c_str());
    return 1;
  }

  return Execute2PassChimera(&ram, spec, sha256);
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string elf_path, flat_bin, isa, label = "bench", sha256 = "";
  bool has_exp_sig = false;
  uint64_t exp_sig = 0;
  bool uoc_dis = false;
  bool cache_en = true;
  uint64_t pbmt_nc_va = 0ULL;
  bool dump_markers = false;
  bool dump_coh = false;
  uint64_t max_cycles = 100000000ULL;
  uint64_t num_passes = 2ULL;
  uint64_t copy_off = 0x00000ULL;
  uint64_t copy_len = 0x40000ULL;
  bool l2_uoc_en = false;
  uint64_t l2_uoc_bytes = kL2UocSizeBytes;
  uint64_t l2_uoc_lat = 14ULL;
  uint64_t l2_uoc_tamper_stride = 0ULL;
  bool no_peephole = false;
  bool no_sp_fold = false;

  for (int i = 1; i < argc; ++i) {
    const std::string a = argv[i];
    if (a == "--elf" && i + 1 < argc) elf_path = argv[++i];
    else if (a == "--flat-bin" && i + 1 < argc) flat_bin = argv[++i];
    else if (a == "--isa" && i + 1 < argc) isa = argv[++i];
    else if (a == "--label" && i + 1 < argc) label = argv[++i];
    else if (a == "--sha256" && i + 1 < argc) sha256 = argv[++i];
    else if (a == "--exp-sig" && i + 1 < argc) { has_exp_sig = true; exp_sig = std::strtoull(argv[++i], nullptr, 0); }
    else if (a == "--max-cycles" && i + 1 < argc) max_cycles = std::strtoull(argv[++i], nullptr, 0);
    else if (a == "--copy-off" && i + 1 < argc) copy_off = std::strtoull(argv[++i], nullptr, 0);
    else if (a == "--copy-len" && i + 1 < argc) copy_len = std::strtoull(argv[++i], nullptr, 0);
    else if (a == "--jit-pbmt-nc" && i + 1 < argc) pbmt_nc_va = std::strtoull(argv[++i], nullptr, 0);
    else if (a == "--l2-uoc-en") l2_uoc_en = true;
    else if (a == "--l2-uoc-mb" && i + 1 < argc) {
      const uint64_t mb = std::strtoull(argv[++i], nullptr, 0);
      if (mb >= 1ULL && mb <= 64ULL && ((mb & (mb - 1ULL)) == 0ULL)) l2_uoc_bytes = mb << 20;
    }
    else if (a == "--l2-uoc-lat" && i + 1 < argc) l2_uoc_lat = std::strtoull(argv[++i], nullptr, 0);
    else if (a == "--l2-uoc-tamper-stride" && i + 1 < argc) l2_uoc_tamper_stride = std::strtoull(argv[++i], nullptr, 0);
    else if (a == "--no-peephole") no_peephole = true;
    else if (a == "--no-sp-fold") no_sp_fold = true;
    else if (a == "--nocache") cache_en = false;
    else if (a == "--single-pass") num_passes = 1ULL;
    else if (a == "--nouoc") uoc_dis = true;
    else if (a == "--dump-markers") dump_markers = true;
    else if (a == "--dump-coh") dump_coh = true;
  }

  if (!elf_path.empty()) return RunElfBench(elf_path, label, has_exp_sig, exp_sig, max_cycles);
  if (!flat_bin.empty()) return RunFlatBinHw(flat_bin, isa, label, sha256, has_exp_sig, exp_sig, max_cycles, num_passes, uoc_dis, cache_en, pbmt_nc_va, dump_markers, dump_coh, copy_off, copy_len, l2_uoc_en, l2_uoc_bytes, l2_uoc_lat, l2_uoc_tamper_stride, no_peephole, no_sp_fold);
  std::fprintf(stderr, "Usage: sim_largeapp [--elf <path> | --flat-bin <path> --isa <aarch64|x86_64>]\n");
  return 1;
}
