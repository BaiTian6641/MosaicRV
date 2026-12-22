// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w27_272b_drain_wcb.cpp
// Wave 27 Phase 27.2 Track 27.2B Adversarial Core-Level Verification TB
//
// Tests `w4_chimera_mpu_top` (canonical W4_STD_PROD with W27_CONFLICT_ST_ARB_EN
// and W27_CORE_WCB_EN enabled) across DMEM latencies {18, 40, 80} cycles on:
//   T1: Byte/Half/Word/Dword STLF, same-word overwrite coalescing, partial-byte
//       overlap hazard urgent drain, dual-load WCB snoops, & >4-line capacity eviction
//   T2: 8B-crossing misaligned stores & 8B-crossing misaligned loads with live WCB
//   T3: AMO (amoadd.d / amoswap.w), LR/SC own-store reservation clear & clean pair,
//       fence, fence.i (live self-modifying code!), and Zalasr sd.rl / ld.aq
//   T4: MMIO / device bypass (UART 0x0010_0000): exact-once non-coalesced writes &
//       strict WCB drain before device write reaches bus
//   T5: Sv39 Virtual Memory + PBMT != 0 (NC=01, IO=10) non-coalescing & non-forwarding
//       interleaved with PBMT=00 cacheable WCB stores
//   T6: Same-cycle external snoop (`snoop_inv_valid_i`) & broadcast snoop-all
//       (`snoop_inv_all_i`) collision against dirty live WCB entries + zero-glitch busy
//   T7: Dynamic Ztso (`ztso_force_en_i` 0 -> 1 -> 0) mid-burst drain & snoop replay
// ============================================================================

#include <verilated.h>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <iostream>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "Vw4_chimera_mpu_top___024root.h"

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint64_t kProgM       = 0x80000000ULL;
constexpr uint64_t kTrapM       = 0x80004000ULL;
constexpr uint64_t kToHost      = 0x80005000ULL;
constexpr uint64_t kResBase     = 0x80005800ULL;
constexpr uint64_t kDataBase    = 0x80010000ULL;
constexpr uint64_t kSmcCodePa   = 0x80002000ULL;
constexpr uint64_t kUartBasePa  = 0x00100000ULL; // MOSAIC_UART_BASE (is_device_addr == 1)

// Sv39 page table & mapped pages (all inside 2 MiB PMA RAM 0x8000_0000..0x8020_0000)
constexpr uint64_t kPtL2Pa      = 0x80080000ULL;
constexpr uint64_t kPtL1Pa      = 0x80081000ULL;
constexpr uint64_t kPtL0Pa      = 0x80082000ULL;
constexpr uint64_t kSCodePa     = 0x80020000ULL;
constexpr uint64_t kPgPmaPa     = 0x80030000ULL;
constexpr uint64_t kPgNcPa      = 0x80031000ULL;
constexpr uint64_t kPgIoPa      = 0x80032000ULL;

constexpr uint32_t CSR_STVEC    = 0x105;
constexpr uint32_t CSR_SATP     = 0x180;
constexpr uint32_t CSR_MSTATUS  = 0x300;
constexpr uint32_t CSR_MTVEC    = 0x305;
constexpr uint32_t CSR_MENVCFG  = 0x30A;
constexpr uint32_t CSR_MEPC     = 0x341;
constexpr uint32_t CSR_MCAUSE   = 0x342;
constexpr uint32_t CSR_PMPCFG0  = 0x3A0;
constexpr uint32_t CSR_PMPADDR0 = 0x3B0;

constexpr uint64_t PTE_V        = 1ULL << 0;
constexpr uint64_t PTE_R        = 1ULL << 1;
constexpr uint64_t PTE_W        = 1ULL << 2;
constexpr uint64_t PTE_X        = 1ULL << 3;
constexpr uint64_t PTE_A        = 1ULL << 6;
constexpr uint64_t PTE_D        = 1ULL << 7;
constexpr uint64_t PTE_PBMT_NC  = 1ULL << 61;
constexpr uint64_t PTE_PBMT_IO  = 2ULL << 61;

constexpr uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return (((pa >> 12) & 0xFFFFFFFFFFFULL) << 10) | flags;
}

// RV64 encoders
constexpr uint32_t EncR(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
constexpr uint32_t EncI(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return (static_cast<uint32_t>(imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
constexpr uint32_t EncS(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
  const uint32_t u = static_cast<uint32_t>(imm) & 0xFFFu;
  return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1Fu) << 7) | op;
}
constexpr uint32_t EncB(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t f3) {
  const uint32_t u = static_cast<uint32_t>(off);
  return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | (rs2 << 20) |
         (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
}
constexpr uint32_t EncU(uint32_t imm20, uint32_t rd, uint32_t op) {
  return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
}
constexpr uint32_t EncJ(int32_t off, uint32_t rd) {
  const uint32_t u = static_cast<uint32_t>(off);
  return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) | (((u >> 11) & 1u) << 20) |
         (((u >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6Fu;
}

constexpr uint32_t Add(uint32_t rd, uint32_t rs1, uint32_t rs2)  { return EncR(0x00, rs2, rs1, 0, rd, 0x33); }
constexpr uint32_t Xor(uint32_t rd, uint32_t rs1, uint32_t rs2)  { return EncR(0x00, rs2, rs1, 4, rd, 0x33); }
constexpr uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2)   { return EncR(0x00, rs2, rs1, 6, rd, 0x33); }
constexpr uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { return EncI(imm, rs1, 0, rd, 0x13); }
constexpr uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { return EncI(static_cast<int32_t>(sh & 0x3Fu), rs1, 1, rd, 0x13); }
constexpr uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { return EncI(static_cast<int32_t>(sh & 0x3Fu), rs1, 5, rd, 0x13); }
constexpr uint32_t Lui(uint32_t rd, uint32_t imm20)              { return EncU(imm20, rd, 0x37); }
constexpr uint32_t Lb(uint32_t rd, uint32_t rs1, int32_t imm)    { return EncI(imm, rs1, 0, rd, 0x03); }
constexpr uint32_t Lh(uint32_t rd, uint32_t rs1, int32_t imm)    { return EncI(imm, rs1, 1, rd, 0x03); }
constexpr uint32_t Lw(uint32_t rd, uint32_t rs1, int32_t imm)    { return EncI(imm, rs1, 2, rd, 0x03); }
constexpr uint32_t Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { return EncI(imm, rs1, 3, rd, 0x03); }
constexpr uint32_t Lbu(uint32_t rd, uint32_t rs1, int32_t imm)   { return EncI(imm, rs1, 4, rd, 0x03); }
constexpr uint32_t Lhu(uint32_t rd, uint32_t rs1, int32_t imm)   { return EncI(imm, rs1, 5, rd, 0x03); }
constexpr uint32_t Lwu(uint32_t rd, uint32_t rs1, int32_t imm)   { return EncI(imm, rs1, 6, rd, 0x03); }
constexpr uint32_t Sb(uint32_t rs2, uint32_t rs1, int32_t imm)   { return EncS(imm, rs2, rs1, 0, 0x23); }
constexpr uint32_t Sh(uint32_t rs2, uint32_t rs1, int32_t imm)   { return EncS(imm, rs2, rs1, 1, 0x23); }
constexpr uint32_t Sw(uint32_t rs2, uint32_t rs1, int32_t imm)   { return EncS(imm, rs2, rs1, 2, 0x23); }
constexpr uint32_t Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { return EncS(imm, rs2, rs1, 3, 0x23); }
constexpr uint32_t Beq(uint32_t rs1, uint32_t rs2, int32_t off)  { return EncB(off, rs2, rs1, 0); }
constexpr uint32_t Bne(uint32_t rs1, uint32_t rs2, int32_t off)  { return EncB(off, rs2, rs1, 1); }
constexpr uint32_t Jal(uint32_t rd, int32_t off)                 { return EncJ(off, rd); }
constexpr uint32_t Jalr(uint32_t rd, uint32_t rs1, int32_t imm)  { return EncI(imm, rs1, 0, rd, 0x67); }
constexpr uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1){ return EncI(static_cast<int32_t>(csr), rs1, 1, rd, 0x73); }
constexpr uint32_t Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1){ return EncI(static_cast<int32_t>(csr), rs1, 2, rd, 0x73); }
constexpr uint32_t Ecall()                                       { return 0x00000073u; }
constexpr uint32_t Mret()                                        { return 0x30200073u; }
constexpr uint32_t Fence()                                       { return 0x0FF0000Fu; }
constexpr uint32_t FenceI()                                      { return 0x0000100Fu; }
constexpr uint32_t SfenceVma()                                   { return EncR(0x09, 0, 0, 0, 0, 0x73); }
constexpr uint32_t CboFlush(uint32_t rs1)                        { return EncI(0x002, rs1, 2, 0, 0x0F); }
constexpr uint32_t Nop()                                         { return Addi(0, 0, 0); }

// Atomics & Zalasr
constexpr uint32_t AmoAddD(uint32_t rd, uint32_t rs2, uint32_t rs1, bool aq = true, bool rl = true) {
  return EncR((0x00u << 2) | (aq ? 2u : 0u) | (rl ? 1u : 0u), rs2, rs1, 3, rd, 0x2F);
}
constexpr uint32_t AmoSwapW(uint32_t rd, uint32_t rs2, uint32_t rs1, bool aq = true, bool rl = true) {
  return EncR((0x01u << 2) | (aq ? 2u : 0u) | (rl ? 1u : 0u), rs2, rs1, 2, rd, 0x2F);
}
constexpr uint32_t LrD(uint32_t rd, uint32_t rs1, bool aq = false, bool rl = false) {
  return EncR((0x02u << 2) | (aq ? 2u : 0u) | (rl ? 1u : 0u), 0, rs1, 3, rd, 0x2F);
}
constexpr uint32_t ScD(uint32_t rd, uint32_t rs2, uint32_t rs1, bool aq = false, bool rl = false) {
  return EncR((0x03u << 2) | (aq ? 2u : 0u) | (rl ? 1u : 0u), rs2, rs1, 3, rd, 0x2F);
}
// Zalasr: ld.aq (funct5=00110, aq=1, rl=0, funct3=011), sd.rl (funct5=00111, aq=0, rl=1, funct3=011)
constexpr uint32_t LdAq(uint32_t rd, uint32_t rs1) {
  return EncR((0x06u << 2) | 2u, 0, rs1, 3, rd, 0x2F);
}
constexpr uint32_t SdRl(uint32_t rs2, uint32_t rs1) {
  return EncR((0x07u << 2) | 1u, rs2, rs1, 3, 0, 0x2F);
}

struct BusWriteRec {
  uint64_t cycle = 0;
  uint64_t addr  = 0;
  uint64_t wdata = 0;
  uint8_t  wstrb = 0;
  bool     wcb_empty = true;
};

class AdvMem {
 public:
  void Clear() {
    mem_.clear();
    dev_writes_.clear();
    nc_writes_.clear();
    io_writes_.clear();
    tohost_ = 0;
  }

  static bool IsDevPa(uint64_t addr) {
    return (addr >= kUartBasePa && addr < kUartBasePa + 0x1000ULL);
  }

  void Write64(uint64_t addr, uint64_t val, uint8_t strb = 0xFFu, bool from_cpu = false,
               uint64_t cyc = 0, bool wcb_empty = true) {
    const uint64_t base = addr & ~7ULL;
    uint64_t cur = mem_.count(base) ? mem_[base] : 0ULL;
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) {
        const uint64_t m = 0xFFULL << (8 * b);
        cur = (cur & ~m) | (((val >> (8 * b)) & 0xFFULL) << (8 * b));
      }
    }
    mem_[base] = cur;
    if (from_cpu) {
      if (IsDevPa(base)) dev_writes_.push_back({cyc, base, val, strb, wcb_empty});
      if (base >= kPgNcPa && base < kPgNcPa + 0x1000ULL) nc_writes_.push_back({cyc, base, val, strb, wcb_empty});
      if (base >= kPgIoPa && base < kPgIoPa + 0x1000ULL) io_writes_.push_back({cyc, base, val, strb, wcb_empty});
    }
    if (base == kToHost && (strb & 1u) && (val != 0)) tohost_ = val;
  }

  void Write32(uint64_t addr, uint32_t val) {
    const uint64_t sh = (addr & 4ULL) ? 32ULL : 0ULL;
    const uint8_t st  = (addr & 4ULL) ? 0xF0u : 0x0Fu;
    Write64(addr & ~7ULL, static_cast<uint64_t>(val) << sh, st, false);
  }

  uint64_t Read64(uint64_t addr) const {
    const uint64_t base = addr & ~7ULL;
    auto it = mem_.find(base);
    return (it == mem_.end()) ? 0ULL : it->second;
  }

  uint64_t tohost() const { return tohost_; }
  const std::vector<BusWriteRec>& dev_writes() const { return dev_writes_; }
  const std::vector<BusWriteRec>& nc_writes()  const { return nc_writes_; }
  const std::vector<BusWriteRec>& io_writes()  const { return io_writes_; }

 private:
  std::unordered_map<uint64_t, uint64_t> mem_;
  std::vector<BusWriteRec> dev_writes_;
  std::vector<BusWriteRec> nc_writes_;
  std::vector<BusWriteRec> io_writes_;
  uint64_t tohost_ = 0;
};

struct Asm {
  AdvMem* ram;
  uint64_t pc;

  void W(uint32_t insn) { ram->Write32(pc, insn); pc += 4; }
  void Li32(uint32_t rd, uint32_t v) {
    const uint32_t hi = (v + 0x800u) >> 12;
    const int32_t lo  = static_cast<int32_t>(v & 0xFFFu) - ((v & 0x800u) ? 0x1000 : 0);
    W(Lui(rd, hi & 0xFFFFFu));
    W(Addi(rd, rd, lo));
    W(Slli(rd, rd, 32));
    W(Srli(rd, rd, 32));
  }
  void Li(uint32_t rd, uint64_t v) {
    if (v <= 0xFFFFFFFFULL) { Li32(rd, static_cast<uint32_t>(v)); return; }
    Li32(rd, static_cast<uint32_t>(v >> 32));
    W(Slli(rd, rd, 32));
    Li32(31, static_cast<uint32_t>(v & 0xFFFFFFFFULL));
    W(Or(rd, rd, 31));
  }
  void Exit(uint32_t code = 1) {
    W(Fence());
    Li(5, kResBase);
    Li32(6, 16);
    const uint64_t l1 = pc;
    W(CboFlush(5));
    W(Addi(5, 5, 64));
    W(Addi(6, 6, -1));
    W(Bne(6, 0, static_cast<int32_t>(l1 - pc)));
    Li(5, kDataBase);
    Li32(6, 16);
    const uint64_t l2 = pc;
    W(CboFlush(5));
    W(Addi(5, 5, 64));
    W(Addi(6, 6, -1));
    W(Bne(6, 0, static_cast<int32_t>(l2 - pc)));
    W(Fence());
    W(FenceI());
    Li(5, kToHost);
    Li32(6, code);
    W(Sd(6, 5, 0));
    W(CboFlush(5));
    W(Fence());
    W(Jal(0, 0));
  }
};

struct PendingBus {
  uint64_t rdata = 0;
  uint32_t id = 0;
  uint32_t epoch = 0;
  uint32_t len = 4;
  int left = 1;
};

struct RunTelemetry {
  bool ok = false;
  uint64_t cycles = 0;
  uint64_t wcb_enq_fires = 0;
  uint64_t wcb_fwd0_fires = 0;
  uint64_t wcb_fwd1_fires = 0;
  uint64_t wcb_partial_haz = 0;
  uint64_t wcb_beat_fires = 0;
  uint64_t snoop_all_pulses = 0;
  uint64_t ext_snoop_pulses = 0;
  uint64_t snoop_busy_glitches = 0;
  uint64_t ztso_nonempty_viol = 0;
  uint32_t ztso_replays = 0;
};

struct SnoopScript {
  bool enable_ext_snoop = false;
  bool enable_snoop_all = false;
  bool enable_ztso_toggle = false;
  uint64_t ext_target_pa = kDataBase;
};

class CoreAdvSim {
 public:
  CoreAdvSim() : dut_(std::make_unique<Vw4_chimera_mpu_top>()) {}

  RunTelemetry Run(AdvMem* mem, int dmem_lat, const SnoopScript& sc, uint64_t max_cyc = 150000) {
    im_q_.clear(); im_r_.clear();
    dm_q_.clear(); dm_r_.clear();
    RunTelemetry t;

    dut_->clk_i                 = 0;
    dut_->rst_ni                = 0;
    dut_->cache_en_i            = 1;
    dut_->fab_dyn_i             = 1;
    dut_->fab_sched_mode_i      = 0;
    dut_->fe_bpu_en_i           = 1;
    dut_->fe_fast_fetch_en_i    = 1;
    dut_->ztso_force_en_i       = 0;
    dut_->imem_req_ready_i      = 1;
    dut_->imem_rsp_valid_i      = 0;
    dut_->imem_rsp_rdata_i      = 0;
    dut_->imem_rsp_fault_i      = 0;
    dut_->imem_rsp_id_i         = 0;
    dut_->imem_rsp_epoch_i      = 0;
    dut_->imem_rsp_len_i        = 4;
    dut_->dmem_req_ready_i      = 1;
    dut_->dmem_rsp_valid_i      = 0;
    dut_->dmem_rsp_rdata_i      = 0;
    dut_->dmem_rsp_fault_i      = 0;
    dut_->snoop_inv_valid_i     = 0;
    dut_->snoop_inv_all_i       = 0;
    dut_->snoop_inv_pa_i        = 0;
    dut_->irq_msip_i            = 0;
    dut_->irq_mtip_i            = 0;
    dut_->irq_meip_i            = 0;
    dut_->irq_seip_i            = 0;
    dut_->mtime_i               = 0;
    dut_->pg16k_en_i            = 0;
    dut_->chimera_inj_en_i      = 0;
    dut_->chimera_inj_valid_i   = 0;
    dut_->chimera_inj_count_i   = 0;
    dut_->entropy_seed_i        = 0x5A3Cu;
    dut_->chimera_cfg_valid_i   = 0;
    dut_->chimera_cfg_op_i      = 0;
    dut_->chimera_cfg_idx_i     = 0;
    dut_->chimera_cfg_subword_i = 0;
    dut_->chimera_cfg_data_i    = 0;
    dut_->chimera_xcmd_valid_i  = 0;
    dut_->chimera_xcmd_op_i     = 0;
    dut_->chimera_xcmd_arg_i    = 0;

    for (int i = 0; i < 6; ++i) Tick();
    dut_->rst_ni = 1;
    for (int i = 0; i < 4; ++i) Tick();

    auto* r = dut_->rootp;
    bool prev_snoop_all_sent = false;
    uint64_t ztso_on_cyc = 0;

    for (uint64_t cyc = 0; cyc < max_cyc && mem->tohost() == 0; ++cyc) {
      dut_->mtime_i = cyc;
      dut_->imem_req_ready_i = 1;
      dut_->dmem_req_ready_i = 1;

      dut_->imem_rsp_valid_i = !im_r_.empty() ? 1 : 0;
      if (!im_r_.empty()) {
        dut_->imem_rsp_rdata_i = im_r_.front().rdata;
        dut_->imem_rsp_fault_i = 0;
        dut_->imem_rsp_id_i    = im_r_.front().id;
        dut_->imem_rsp_epoch_i = im_r_.front().epoch;
        dut_->imem_rsp_len_i   = im_r_.front().len;
      }
      dut_->dmem_rsp_valid_i = !dm_r_.empty() ? 1 : 0;
      if (!dm_r_.empty()) {
        dut_->dmem_rsp_rdata_i = dm_r_.front().rdata;
        dut_->dmem_rsp_fault_i = 0;
      }

      // Adversarial snoop / Ztso injection
      dut_->snoop_inv_valid_i = 0;
      dut_->snoop_inv_all_i   = 0;
      dut_->snoop_inv_pa_i    = 0;

      const bool wcb_nonempty =
          (r->w4_chimera_mpu_top__DOT__u_core__DOT__g_core_wcb__DOT__u_core_wcb__DOT__valid_q != 0);
      const bool wcb_dc_inf   = (r->w4_chimera_mpu_top__DOT__u_core__DOT__wcb_dc_inflight_q != 0);

      if (sc.enable_ext_snoop && !dut_->ztso_snoop_busy_o && wcb_nonempty &&
          ((cyc % 29ULL) == 0ULL)) {
        dut_->snoop_inv_valid_i = 1;
        dut_->snoop_inv_pa_i    = sc.ext_target_pa + (((cyc / 29ULL) & 3ULL) * 64ULL);
        ++t.ext_snoop_pulses;
      }
      if (sc.enable_snoop_all && !dut_->ztso_snoop_busy_o && (wcb_nonempty || wcb_dc_inf) &&
          ((cyc % 97ULL) == 0ULL)) {
        dut_->snoop_inv_valid_i = 1;
        dut_->snoop_inv_all_i   = 1;
        ++t.snoop_all_pulses;
      }
      if (sc.enable_ztso_toggle) {
        const bool want_ztso = ((cyc >= 120 && cyc < 520) || (cyc >= 700 && cyc < 1100));
        dut_->ztso_force_en_i = want_ztso ? 1 : 0;
        if (want_ztso) {
          ++ztso_on_cyc;
          // Also inject periodic snoop_inv_valid to exercise live Ztso replay engine!
          if ((cyc % 31ULL) == 0ULL) {
            dut_->snoop_inv_valid_i = 1;
            dut_->snoop_inv_pa_i    = kDataBase + (((cyc / 31ULL) & 3ULL) * 64ULL);
          }
        } else {
          ztso_on_cyc = 0;
        }
      }

      dut_->clk_i = 0;
      dut_->eval();

      // Observe WCB internal telemetry
      if (r->w4_chimera_mpu_top__DOT__u_core__DOT__wcb_enq_fire_c)     ++t.wcb_enq_fires;
      if (r->w4_chimera_mpu_top__DOT__u_core__DOT__wcb_fwd0_fire_c)    ++t.wcb_fwd0_fires;
      if (r->w4_chimera_mpu_top__DOT__u_core__DOT__wcb_fwd1_fire_c)    ++t.wcb_fwd1_fires;
      if (r->w4_chimera_mpu_top__DOT__u_core__DOT__wcb_ld0_partial_haz_c ||
          r->w4_chimera_mpu_top__DOT__u_core__DOT__wcb_ld1_partial_haz_c) ++t.wcb_partial_haz;
      if (r->w4_chimera_mpu_top__DOT__u_core__DOT__wcb_drain_beat_ready_c) ++t.wcb_beat_fires;

      // Verify zero-glitch snoop busy right after snoop_inv_all pulse on dirty WCB
      if (prev_snoop_all_sent && !dut_->ztso_snoop_busy_o) {
        ++t.snoop_busy_glitches;
      }
      prev_snoop_all_sent = (dut_->snoop_inv_valid_i != 0) && (dut_->snoop_inv_all_i != 0) &&
                            (wcb_nonempty || wcb_dc_inf);

      // Under Ztso=1, after WCB finishes draining (>100 cyc), WCB MUST stay empty (no new enqueues!)
      if (sc.enable_ztso_toggle && dut_->ztso_en_o && ztso_on_cyc > 150 &&
          r->w4_chimera_mpu_top__DOT__u_core__DOT__wcb_enq_fire_c) {
        ++t.ztso_nonempty_viol;
      }

      // Service imem / dmem
      if (dut_->imem_req_valid_o && dut_->imem_req_ready_i) {
        const uint64_t a = dut_->imem_req_addr_o;
        const uint64_t w = mem->Read64(a);
        const uint64_t d = w >> ((a & 7ULL) * 8ULL);
        uint32_t len = ((d & 3u) == 3u) ? 4u : 2u;
        im_q_.push_back({d, dut_->imem_req_id_o, dut_->imem_req_epoch_o, len, 1});
      }
      if (dut_->imem_rsp_valid_i && dut_->imem_rsp_ready_o) im_r_.pop_front();
      Advance(im_q_, im_r_);

      if (dut_->dmem_req_valid_o && dut_->dmem_req_ready_i) {
        const bool we = (dut_->dmem_req_we_o != 0);
        const uint64_t a = dut_->dmem_req_addr_o;
        const bool wcb_empty_now =
            (r->w4_chimera_mpu_top__DOT__u_core__DOT__g_core_wcb__DOT__u_core_wcb__DOT__valid_q == 0) &&
            (r->w4_chimera_mpu_top__DOT__u_core__DOT__wcb_dc_inflight_q == 0);
        uint64_t rd = 0;
        if (we) {
          mem->Write64(a, dut_->dmem_req_wdata_o, static_cast<uint8_t>(dut_->dmem_req_wstrb_o),
                       true, cyc, wcb_empty_now);
        } else {
          rd = mem->Read64(a);
        }
        dm_q_.push_back({rd, 0, 0, 8, dmem_lat});
      }
      if (dut_->dmem_rsp_valid_i && dut_->dmem_rsp_ready_o) dm_r_.pop_front();
      Advance(dm_q_, dm_r_);

      dut_->clk_i = 1; dut_->eval();
      dut_->clk_i = 0; dut_->eval();
      t.cycles = cyc + 1;
    }

    t.ok = (mem->tohost() == 1ULL);
    t.ztso_replays = dut_->ztso_replay_ctr_o;
    return t;
  }

 private:
  void Tick() {
    dut_->clk_i = 0; dut_->eval();
    dut_->clk_i = 1; dut_->eval();
    dut_->clk_i = 0; dut_->eval();
  }
  static void Advance(std::deque<PendingBus>& q, std::deque<PendingBus>& r) {
    for (size_t i = 0; i < q.size();) {
      if (--q[i].left <= 0) { r.push_back(q[i]); q.erase(q.begin() + static_cast<long>(i)); }
      else ++i;
    }
  }
  std::unique_ptr<Vw4_chimera_mpu_top> dut_;
  std::deque<PendingBus> im_q_, im_r_, dm_q_, dm_r_;
};

// Emit Sv39 identity mapping helper for T5
void MapSv39(AdvMem* ram, uint64_t va, uint64_t pa, uint64_t flags) {
  const uint64_t vpn2 = (va >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  ram->Write64(kPtL2Pa + vpn2 * 8ULL, MakePte(kPtL1Pa, PTE_V));
  ram->Write64(kPtL1Pa + vpn1 * 8ULL, MakePte(kPtL0Pa, PTE_V));
  ram->Write64(kPtL0Pa + vpn0 * 8ULL, MakePte(pa, flags));
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  CoreAdvSim sim;
  AdvMem mem;
  int pass = 0, fail = 0;
  auto check = [&](bool cond, const std::string& msg) {
    if (cond) { ++pass; std::cout << "[PASS] " << msg << "\n"; }
    else      { ++fail; std::cerr << "[FAIL] " << msg << "\n"; }
  };

  const std::array<int, 3> kLats = {18, 40, 80};

  for (int lat : kLats) {
    const std::string tag = "[lat=" + std::to_string(lat) + "] ";

    // ========================================================================
    // T1: Byte/Half/Word/Dword STLF, partial-hazard drain, overwrite coalescing,
    //     dual-load snoops, & 5-line capacity eviction
    // ========================================================================
    {
      mem.Clear();
      // Pre-seed 64B line 0 with known sentinel bytes
      mem.Write64(kDataBase + 0,  0x0706050403020100ULL);
      mem.Write64(kDataBase + 8,  0x0F0E0D0C0B0A0908ULL);
      mem.Write64(kDataBase + 16, 0x1716151413121110ULL);
      mem.Write64(kDataBase + 24, 0x1F1E1D1C1B1A1918ULL);

      Asm a{&mem, kProgM};
      a.Li(10, kDataBase);
      a.Li(11, kResBase);

      // 1a. Sub-word writes coalesced to word 0 -> full & sub-word STLF
      a.Li(12, 0xAAULL); a.W(Sb(12, 10, 0));
      a.Li(12, 0xBBULL); a.W(Sb(12, 10, 1));
      a.Li(12, 0xDDCCULL); a.W(Sh(12, 10, 2));
      a.Li(12, 0x44332211ULL); a.W(Sw(12, 10, 4));
      // Push past SQ into WCB via dummy ALU chain so stores retire into WCB
      for (int i = 0; i < 8; ++i) a.W(Addi(1, 1, 1));
      // Full-word load (full WCB STLF!) + signed/unsigned sub-word loads (dual-issue!)
      a.W(Ld(20, 10, 0));    // expect 0x44332211_DDCCBBAA
      a.W(Lb(21, 10, 0));    // expect 0xFFFFFFFFFFFFFFAA (sign-extended)
      a.W(Lbu(22, 10, 1));   // expect 0x00000000000000BB
      a.W(Lh(23, 10, 2));    // expect 0xFFFFFFFFFFFFDDCC
      a.W(Lw(24, 10, 4));    // expect 0x0000000044332211

      // 1b. Partial-overlap hazard on word 1: write bytes 1 and 5 ONLY, then ld all 8B!
      a.Li(12, 0xEEULL); a.W(Sb(12, 10, 9));   // byte 1 of word 1
      a.Li(12, 0xFFULL); a.W(Sb(12, 10, 13));  // byte 5 of word 1
      for (int i = 0; i < 8; ++i) a.W(Addi(1, 1, 1));
      a.W(Ld(25, 10, 8));    // expect 0x0F0EFF0C0B0AEE08 (merged old + new!)

      // 1c. Same-word overwrite chain: sd -> sh -> sb -> ld
      a.Li(12, 0x1122334455667788ULL); a.W(Sd(12, 10, 16));
      a.Li(12, 0xCAFEULL);             a.W(Sh(12, 10, 18));
      a.Li(12, 0x99ULL);               a.W(Sb(12, 10, 19));
      for (int i = 0; i < 8; ++i) a.W(Addi(1, 1, 1));
      a.W(Ld(26, 10, 16));   // expect 0x1122334499FE7788

      // 1d. 6-line streaming burst (> 4-entry WCB capacity!) -> verify FIFO evict + readback
      for (int ln = 0; ln < 6; ++ln) {
        a.Li(12, 0xA000000000000001ULL + static_cast<uint64_t>(ln) * 0x1111111111111111ULL);
        a.W(Sd(12, 10, 64 * (ln + 1) + 0));
        a.W(Sd(12, 10, 64 * (ln + 1) + 8));
      }
      a.Li(27, 0);
      for (int ln = 0; ln < 6; ++ln) {
        a.W(Ld(13, 10, 64 * (ln + 1) + 0));
        a.W(Xor(27, 27, 13));
        a.W(Ld(13, 10, 64 * (ln + 1) + 8));
        a.W(Xor(27, 27, 13));
      }
      // Wait: each line wrote identical val to +0 and +8, so XOR pairs cancel -> add line+0 instead!
      a.Li(27, 0);
      for (int ln = 0; ln < 6; ++ln) {
        a.W(Ld(13, 10, 64 * (ln + 1) + 0));
        a.W(Add(27, 27, 13));
      }

      a.W(Sd(20, 11, 0));
      a.W(Sd(21, 11, 8));
      a.W(Sd(22, 11, 16));
      a.W(Sd(23, 11, 24));
      a.W(Sd(24, 11, 32));
      a.W(Sd(25, 11, 40));
      a.W(Sd(26, 11, 48));
      a.W(Sd(27, 11, 56));
      a.Exit(1);

      uint64_t exp_sum = 0;
      for (int ln = 0; ln < 6; ++ln)
        exp_sum += 0xA000000000000001ULL + static_cast<uint64_t>(ln) * 0x1111111111111111ULL;

      auto tel = sim.Run(&mem, lat, {});
      check(tel.ok &&
            mem.Read64(kResBase + 0)  == 0x44332211DDCCBBAAULL &&
            mem.Read64(kResBase + 8)  == 0xFFFFFFFFFFFFFFAAULL &&
            mem.Read64(kResBase + 16) == 0x00000000000000BBULL &&
            mem.Read64(kResBase + 24) == 0xFFFFFFFFFFFFDDCCULL &&
            mem.Read64(kResBase + 32) == 0x0000000044332211ULL &&
            mem.Read64(kResBase + 40) == 0x0F0EFF0C0B0AEE08ULL &&
            mem.Read64(kResBase + 48) == 0x1122334499FE7788ULL &&
            mem.Read64(kResBase + 56) == exp_sum,
            tag + "T1 byte/half/word/dword STLF, partial-hazard drain, overwrite coalesce, 6-line evict"
            " (enq=" + std::to_string(tel.wcb_enq_fires) +
            " fwd0=" + std::to_string(tel.wcb_fwd0_fires) +
            " fwd1=" + std::to_string(tel.wcb_fwd1_fires) +
            " phaz=" + std::to_string(tel.wcb_partial_haz) + ")");
    }

    // ========================================================================
    // T2: 8B-crossing misaligned stores & misaligned loads against live WCB
    // ========================================================================
    {
      mem.Clear();
      mem.Write64(kDataBase + 0, 0x0706050403020100ULL);
      mem.Write64(kDataBase + 8, 0x0F0E0D0C0B0A0908ULL);

      Asm a{&mem, kProgM};
      a.Li(10, kDataBase);
      a.Li(11, kResBase);

      // Buffer normal aligned stores in WCB, then issue 8B-crossing sw at +6 (bytes 6,7,8,9)
      a.Li(12, 0x1020304050607080ULL); a.W(Sd(12, 10, 0));
      a.Li(12, 0xA1A2A3A4A5A6A7A8ULL); a.W(Sd(12, 10, 8));
      a.Li(12, 0xDEADBEEFULL);         a.W(Sw(12, 10, 6)); // crosses 8B boundary!
      // Immediately read back both words AND an 8B-crossing ld at +5
      a.W(Ld(20, 10, 0));  // expect 0xBEEF304050607080
      a.W(Ld(21, 10, 8));  // expect 0xA1A2A3A4A5A6DEAD
      a.W(Ld(22, 10, 5));  // bytes [5..12]: 30, EF, BE, AD, DE, A6, A5, A4 -> 0xA4A5A6DEADBEEF30

      // Now buffer fresh WCB writes to +16 and +24, then IMMEDIATELY do 8B-crossing ld at +21!
      a.Li(12, 0x1122334455667788ULL); a.W(Sd(12, 10, 16));
      a.Li(12, 0x99AABBCCDDEEFF00ULL); a.W(Sd(12, 10, 24));
      for (int i = 0; i < 6; ++i) a.W(Addi(1, 1, 1));
      a.W(Ld(23, 10, 21)); // bytes [21..28]: 33,22,11,00,FF,EE,DD,CC -> 0xCCDDEEFF00112233

      a.W(Sd(20, 11, 0));
      a.W(Sd(21, 11, 8));
      a.W(Sd(22, 11, 16));
      a.W(Sd(23, 11, 24));
      a.Exit(1);

      auto tel = sim.Run(&mem, lat, {});
      check(tel.ok &&
            mem.Read64(kResBase + 0)  == 0xBEEF304050607080ULL &&
            mem.Read64(kResBase + 8)  == 0xA1A2A3A4A5A6DEADULL &&
            mem.Read64(kResBase + 16) == 0xA4A5A6DEADBEEF30ULL &&
            mem.Read64(kResBase + 24) == 0xCCDDEEFF00112233ULL,
            tag + "T2 8B-crossing misaligned stores & loads with live WCB");
    }

    // ========================================================================
    // T3: AMO, LR/SC own-store clear & clean pair, fence, fence.i (SMC), Zalasr
    // ========================================================================
    {
      mem.Clear();
      // Place stub function at kSmcCodePa: addi a0, x0, 0x11; jalr x0, ra, 0
      mem.Write32(kSmcCodePa + 0, Addi(10, 0, 0x11));
      mem.Write32(kSmcCodePa + 4, Jalr(0, 1, 0));

      Asm a{&mem, kProgM};
      a.Li(15, kDataBase);
      a.Li(16, kResBase);

      // 3a. Store to X (enters WCB) -> immediate amoadd.d + amoswap.w on X
      a.Li(12, 100); a.W(Sd(12, 15, 0));
      a.Li(13, 23);  a.W(AmoAddD(20, 13, 15));    // old=100, new=123
      a.Li(13, 777); a.W(AmoSwapW(21, 13, 15));   // old=123, new=777
      a.W(Ld(22, 15, 0));                         // expect 777

      // 3b. LR -> own normal store (into WCB!) to same granule -> SC MUST FAIL (rd != 0)
      a.Li(12, 0x5555ULL); a.W(Sd(12, 15, 64));
      a.W(Addi(17, 15, 64));
      a.W(LrD(23, 17));                           // res set on +64, old=0x5555
      a.Li(12, 0x6666ULL); a.W(Sd(12, 17, 0));    // own write via WCB MUST break reservation!
      a.Li(12, 0x7777ULL); a.W(ScD(24, 12, 17));  // expect sc_status != 0 (FAIL!), mem stays 0x6666
      a.W(Ld(25, 17, 0));                         // expect 0x6666

      // 3c. Clean LR -> SC pair after WCB drain -> SC MUST SUCCEED (rd == 0)
      a.W(LrD(26, 17));
      a.Li(12, 0x8888ULL); a.W(ScD(27, 12, 17));  // expect 0 (OK!)
      a.W(Ld(28, 17, 0));                         // expect 0x8888

      // 3d. Zalasr sd.rl / ld.aq around WCB buffered write
      a.W(Addi(18, 15, 128));
      a.Li(12, 0xBEEFCAFEULL); a.W(Sd(12, 18, 8));   // enters WCB
      a.Li(12, 1);             a.W(SdRl(12, 18));    // strict release MUST drain WCB first
      a.W(LdAq(29, 18));                             // acquire load == 1
      a.W(Ld(30, 18, 8));                            // expect 0xBEEFCAFE

      // 3e. Self-modifying code: patch kSmcCodePa to `addi a0, x0, 0x42` (enters WCB!), fence.i, call!
      a.Li(19, kSmcCodePa);
      a.Li32(12, Addi(10, 0, 0x42));
      a.W(Sw(12, 19, 0));
      a.W(FenceI());
      a.W(Jalr(1, 19, 0));  // returns a0 (x10) == 0x42!

      a.W(Sd(20, 16, 0));
      a.W(Sd(21, 16, 8));
      a.W(Sd(22, 16, 16));
      a.W(Sd(24, 16, 24));
      a.W(Sd(25, 16, 32));
      a.W(Sd(27, 16, 40));
      a.W(Sd(28, 16, 48));
      a.W(Sd(29, 16, 56));
      a.W(Sd(30, 16, 64));
      a.W(Sd(10, 16, 72));
      a.Exit(1);

      auto tel = sim.Run(&mem, lat, {});
      check(tel.ok &&
            mem.Read64(kResBase + 0)  == 100ULL &&
            mem.Read64(kResBase + 8)  == 123ULL &&
            mem.Read64(kResBase + 16) == 777ULL &&
            mem.Read64(kResBase + 24) != 0ULL &&
            mem.Read64(kResBase + 32) == 0x6666ULL &&
            mem.Read64(kResBase + 40) == 0ULL &&
            mem.Read64(kResBase + 48) == 0x8888ULL &&
            mem.Read64(kResBase + 56) == 1ULL &&
            mem.Read64(kResBase + 64) == 0xBEEFCAFEULL &&
            mem.Read64(kResBase + 72) == 0x42ULL,
            tag + "T3 AMO, LR/SC own-write clear & clean pair, Zalasr sd.rl/ld.aq, fence.i SMC");
    }

    // ========================================================================
    // T4: MMIO / device bypass exact-once & WCB-empty ordering
    // ========================================================================
    {
      mem.Clear();
      Asm a{&mem, kProgM};
      a.Li(10, kDataBase);
      a.Li(11, kUartBasePa);
      // Interleave 4 normal RAM stores with 4 back-to-back MMIO writes to SAME UART addr!
      for (int i = 0; i < 4; ++i) {
        a.Li(12, 0x100ULL + static_cast<uint64_t>(i));
        a.W(Sd(12, 10, i * 8));
        a.Li(13, 0x41ULL + static_cast<uint64_t>(i));
        a.W(Sw(13, 11, 0)); // SAME MMIO address -> MUST NOT coalesce!
      }
      a.Exit(1);

      auto tel = sim.Run(&mem, lat, {});
      bool dev_exact = (mem.dev_writes().size() == 4);
      bool all_wcb_empty = true;
      for (size_t i = 0; i < mem.dev_writes().size(); ++i) {
        if ((mem.dev_writes()[i].wdata & 0xFFFFFFFFULL) != (0x41ULL + i)) dev_exact = false;
        if (!mem.dev_writes()[i].wcb_empty) all_wcb_empty = false;
      }
      check(tel.ok && dev_exact && all_wcb_empty,
            tag + "T4 MMIO exact-once non-coalesced (writes=" +
            std::to_string(mem.dev_writes().size()) + "/4, wcb_empty_before_mmio=" +
            std::to_string(all_wcb_empty ? 1 : 0) + ")");
    }

    // ========================================================================
    // T5: Sv39 VM + PBMT != 0 (NC=01, IO=10) non-coalescing vs PBMT=00 WCB
    // ========================================================================
    {
      mem.Clear();
      // Identity map S-mode code + 3 data pages with PBMT = 00 (PMA), 01 (NC), 10 (IO)
      const uint64_t rw = PTE_V | PTE_R | PTE_W | PTE_A | PTE_D;
      MapSv39(&mem, kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A);
      MapSv39(&mem, kPgPmaPa, kPgPmaPa, rw);
      MapSv39(&mem, kPgNcPa,  kPgNcPa,  rw | PTE_PBMT_NC);
      MapSv39(&mem, kPgIoPa,  kPgIoPa,  rw | PTE_PBMT_IO);

      // M-mode trap handler returns from S-ecall (cause 9) to x27
      {
        Asm t{&mem, kTrapM};
        t.W(Csrrw(0, CSR_MEPC, 27));
        t.Li32(30, 0x1800);
        t.W(Csrrs(0, CSR_MSTATUS, 30));
        t.W(Mret());
      }

      // S-mode payload at kSCodePa
      {
        Asm s{&mem, kSCodePa};
        s.Li(10, kPgPmaPa);
        s.Li(11, kPgNcPa);
        s.Li(12, kPgIoPa);
        // 3 back-to-back writes to SAME NC address & 3 to SAME IO address, interleaved with PMA WCB stores
        for (int i = 0; i < 3; ++i) {
          s.Li(13, 0xAA00ULL + static_cast<uint64_t>(i)); s.W(Sd(13, 10, i * 8));
          s.Li(14, 0xBB00ULL + static_cast<uint64_t>(i)); s.W(Sd(14, 11, 0)); // PBMT=NC -> bypass!
          s.Li(15, 0xCC00ULL + static_cast<uint64_t>(i)); s.W(Sd(15, 12, 0)); // PBMT=IO -> bypass!
        }
        s.W(Ld(20, 10, 16)); // expect 0xAA02
        s.W(Ld(21, 11, 0));  // expect 0xBB02
        s.W(Ld(22, 12, 0));  // expect 0xCC02
        s.W(Ecall());
      }

      // M-mode entry: configure PMP, menvcfg.PBMTE (bit 62), satp=Sv39, MRET to S-mode
      {
        Asm a{&mem, kProgM};
        a.Li(10, kTrapM); a.W(Csrrw(0, CSR_MTVEC, 10));
        a.Li(10, 0x003FFFFFFFFFFFFFULL); a.W(Csrrw(0, CSR_PMPADDR0, 10));
        a.Li32(10, 0x1Fu); a.W(Csrrw(0, CSR_PMPCFG0, 10));
        a.Li(10, 1ULL << 62); a.W(Csrrw(0, CSR_MENVCFG, 10)); // PBMTE=1
        a.Li(10, (8ULL << 60) | (kPtL2Pa >> 12));
        a.W(Csrrw(0, CSR_SATP, 10));
        a.W(SfenceVma());
        // Prepare return address x27 after S-mode ecall
        a.Li(27, kProgM + 0x100);
        // Set mstatus.MPP = S (01 << 11 = 0x800)
        a.Li32(10, 0x800); a.W(Csrrw(0, CSR_MSTATUS, 10));
        a.Li(10, kSCodePa); a.W(Csrrw(0, CSR_MEPC, 10));
        a.W(Mret());

        a.pc = kProgM + 0x100;
        a.W(Csrrw(0, CSR_SATP, 0));
        a.W(SfenceVma());
        a.Li(16, kResBase);
        a.W(Sd(20, 16, 0));
        a.W(Sd(21, 16, 8));
        a.W(Sd(22, 16, 16));
        a.Exit(1);
      }

      auto tel = sim.Run(&mem, lat, {});
      bool nc_ok = (mem.nc_writes().size() == 3);
      bool io_ok = (mem.io_writes().size() == 3);
      for (size_t i = 0; i < mem.nc_writes().size(); ++i)
        if (!mem.nc_writes()[i].wcb_empty || mem.nc_writes()[i].wdata != (0xBB00ULL + i)) nc_ok = false;
      for (size_t i = 0; i < mem.io_writes().size(); ++i)
        if (!mem.io_writes()[i].wcb_empty || mem.io_writes()[i].wdata != (0xCC00ULL + i)) io_ok = false;

      check(tel.ok && nc_ok && io_ok &&
            mem.Read64(kResBase + 0)  == 0xAA02ULL &&
            mem.Read64(kResBase + 8)  == 0xBB02ULL &&
            mem.Read64(kResBase + 16) == 0xCC02ULL,
            tag + "T5 Sv39 PBMT NC/IO non-coalesced & ordered (nc=" +
            std::to_string(mem.nc_writes().size()) + "/3 io=" +
            std::to_string(mem.io_writes().size()) + "/3)");
    }

    // ========================================================================
    // T6: Same-cycle external snoop & broadcast snoop-all hitting dirty WCB
    // ========================================================================
    {
      mem.Clear();
      Asm a{&mem, kProgM};
      a.Li(10, kDataBase);
      a.Li(11, kResBase);
      // Stream 32 stores across 4 cache lines x 8 passes = 256 stores while snoops fire!
      a.Li32(12, 8); // outer rounds
      a.Li(14, 0x10000001ULL);
      const uint64_t l_out = a.pc;
      a.Li32(13, 32); // 32 words (4 x 64B lines)
      a.W(Addi(15, 10, 0));
      const uint64_t l_in = a.pc;
      a.W(Sd(14, 15, 0));
      a.W(Addi(14, 14, 7));
      a.W(Addi(15, 15, 8));
      a.W(Addi(13, 13, -1));
      a.W(Bne(13, 0, static_cast<int32_t>(l_in - a.pc)));
      a.W(Addi(12, 12, -1));
      a.W(Bne(12, 0, static_cast<int32_t>(l_out - a.pc)));
      // Checksum all 32 words back
      a.Li(20, 0);
      a.Li32(13, 32);
      a.W(Addi(15, 10, 0));
      const uint64_t l_chk = a.pc;
      a.W(Ld(16, 15, 0));
      a.W(Add(20, 20, 16));
      a.W(Addi(15, 15, 8));
      a.W(Addi(13, 13, -1));
      a.W(Bne(13, 0, static_cast<int32_t>(l_chk - a.pc)));
      a.W(Sd(20, 11, 0));
      a.Exit(1);

      uint64_t exp_sum = 0;
      uint64_t v = 0x10000001ULL + 7ULL * 32ULL * 7ULL; // final (8th) round values
      for (int i = 0; i < 32; ++i) { exp_sum += v; v += 7ULL; }

      SnoopScript sc;
      sc.enable_ext_snoop = true;
      sc.enable_snoop_all = true;
      sc.ext_target_pa    = kDataBase;
      auto tel = sim.Run(&mem, lat, sc);
      check(tel.ok &&
            mem.Read64(kResBase + 0) == exp_sum &&
            tel.snoop_busy_glitches == 0 &&
            (tel.ext_snoop_pulses + tel.snoop_all_pulses) > 0,
            tag + "T6 same-cycle ext_snoop + snoop_all collision on live WCB "
            "(ext=" + std::to_string(tel.ext_snoop_pulses) +
            " all=" + std::to_string(tel.snoop_all_pulses) +
            " glitches=" + std::to_string(tel.snoop_busy_glitches) + ")");
    }

    // ========================================================================
    // T7: Dynamic Ztso (0 -> 1 -> 0) drain & live Ztso replay
    // ========================================================================
    {
      mem.Clear();
      Asm a{&mem, kProgM};
      a.Li(10, kDataBase);
      a.Li(11, kResBase);
      a.Li(20, 0);
      a.Li32(12, 64);
      a.Li(14, 0x20000001ULL);
      const uint64_t l_loop = a.pc;
      a.W(Sd(14, 10, 0));
      a.W(Sd(14, 10, 64));
      a.W(Ld(16, 10, 0));
      a.W(Ld(17, 10, 64));
      a.W(Add(20, 20, 16));
      a.W(Add(20, 20, 17));
      a.W(Addi(14, 14, 3));
      a.W(Addi(12, 12, -1));
      a.W(Bne(12, 0, static_cast<int32_t>(l_loop - a.pc)));
      a.W(Sd(20, 11, 0));
      a.Exit(1);

      uint64_t exp_sum = 0;
      uint64_t v = 0x20000001ULL;
      for (int i = 0; i < 64; ++i) { exp_sum += 2ULL * v; v += 3ULL; }

      SnoopScript sc;
      sc.enable_ztso_toggle = true;
      auto tel = sim.Run(&mem, lat, sc);
      check(tel.ok &&
            mem.Read64(kResBase + 0) == exp_sum &&
            tel.ztso_nonempty_viol == 0,
            tag + "T7 dynamic Ztso 0->1->0 drain & replay "
            "(ztso_viol=" + std::to_string(tel.ztso_nonempty_viol) +
            " replays=" + std::to_string(tel.ztso_replays) + ")");
    }
  }

  std::cout << "\n=== W27.2B ADVERSARIAL DRAIN/WCB TB SUMMARY: "
            << pass << " PASS, " << fail << " FAIL ===\n";
  return (fail == 0) ? 0 : 1;
}
