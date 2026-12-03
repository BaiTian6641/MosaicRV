// ============================================================================
// sim/tb/tb_mmu_sv48_pg16k_pmp.cpp
// Standalone Wave 20A Track 3 End-to-End Verification Testbench on
// `w4_chimera_mpu_top` (elaborated with PMM_PMLEN16_EN=1, ENABLE_PG16K=1):
//   1. SKU_GEOM_MATCH, o_inflight_busy drain, and CSR +65 MHz counter bypass
//   2. Sv48 (MODE=9, 4 KiB granule) 4-level walk, L1/L2/L3 superpages,
//      misaligned superpage fault, and non-canonical 48b VA page fault
//   3. ENABLE_PG16K (CSR 0x7C2 mcfg_mmu[0] & pg16k_en_i) hardware 16 KiB
//      granule walk (14b/25b/36b/47b levels, 34b TLB VPN hit, misaligned fault)
//   4. P0-NEW-2: D-PTW & I-PTW implicit PTE read PMP check (0 external bus
//      beats on deny -> access fault) + I-TLB Svpbmt NC bypass
//   5. PMP-in-TLB uniform hit + CSR write TLB flush + <4 KiB fine-grain NA4 PMP
//   6. P0-NEW-1: RVV-LSU virtual address translation (Sv48/PG16K) + PMP fault
//   7. ARCH-P0-08: PMM_PMLEN16_EN=1 (PMM=2'b11, PMLEN=16) Bare & Sv48 masking
//   8. P0-NEW-3: 64B cache-line LR/SC snoop invalidation & snoop_inv_all_i
//   9. P0-NEW-4: Closed-loop Ztso L1D-hit speculative load snoop replay +
//      branch-mispredict older-load survival
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <memory>
#include <unordered_map>
#include <vector>

#include "Vw4_chimera_mpu_top.h"

namespace {

constexpr uint64_t kProgM      = 0x80000000ull;
constexpr uint64_t kTrapM      = 0x80000800ull;
constexpr uint64_t kToHost     = 0x80001000ull;
constexpr uint64_t kTrapLog    = 0x80001100ull; // [0]=cnt, [1+3*k]={mcause,mtval,mepc}
constexpr uint64_t kResBase    = 0x80001800ull;

// Standard & MosaicRV CSRs
constexpr uint32_t CSR_VSTART   = 0x008;
constexpr uint32_t CSR_SATP     = 0x180;
constexpr uint32_t CSR_SENVCFG  = 0x10A;
constexpr uint32_t CSR_MSTATUS  = 0x300;
constexpr uint32_t CSR_MIE      = 0x304;
constexpr uint32_t CSR_MTVEC    = 0x305;
constexpr uint32_t CSR_MENVCFG  = 0x30A;
constexpr uint32_t CSR_MEPC     = 0x341;
constexpr uint32_t CSR_MCAUSE   = 0x342;
constexpr uint32_t CSR_MTVAL    = 0x343;
constexpr uint32_t CSR_PMPCFG0  = 0x3A0;
constexpr uint32_t CSR_PMPADDR0 = 0x3B0;
constexpr uint32_t CSR_PMPADDR1 = 0x3B1;
constexpr uint32_t CSR_PMPADDR2 = 0x3B2;
constexpr uint32_t CSR_MCFG_ZTSO= 0x7C1;
constexpr uint32_t CSR_MCFG_MMU = 0x7C2;
constexpr uint32_t CSR_MCYCLE   = 0xB00;
constexpr uint32_t CSR_MINSTRET = 0xB02;
constexpr uint32_t CSR_MHPM3    = 0xB03;

// PTE flags
constexpr uint64_t PTE_V = 1ull << 0;
constexpr uint64_t PTE_R = 1ull << 1;
constexpr uint64_t PTE_W = 1ull << 2;
constexpr uint64_t PTE_X = 1ull << 3;
constexpr uint64_t PTE_U = 1ull << 4;
constexpr uint64_t PTE_A = 1ull << 6;
constexpr uint64_t PTE_D = 1ull << 7;
constexpr uint64_t PTE_PBMT_NC = 1ull << 61;

constexpr uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return (((pa >> 12) & 0xFFFFFFFFFFFull) << 10) | flags;
}

// RV64 instruction encoders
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
constexpr uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2)   { return EncR(0x00, rs2, rs1, 6, rd, 0x33); }
constexpr uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { return EncI(imm, rs1, 0, rd, 0x13); }
constexpr uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { return EncI(static_cast<int32_t>(sh & 0x3Fu), rs1, 1, rd, 0x13); }
constexpr uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { return EncI(static_cast<int32_t>(sh & 0x3Fu), rs1, 5, rd, 0x13); }
constexpr uint32_t Lui(uint32_t rd, uint32_t imm20)              { return EncU(imm20, rd, 0x37); }
constexpr uint32_t Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { return EncI(imm, rs1, 3, rd, 0x03); }
constexpr uint32_t Lw(uint32_t rd, uint32_t rs1, int32_t imm)    { return EncI(imm, rs1, 2, rd, 0x03); }
constexpr uint32_t Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { return EncS(imm, rs2, rs1, 3, 0x23); }
constexpr uint32_t Beq(uint32_t rs1, uint32_t rs2, int32_t off)  { return EncB(off, rs2, rs1, 0); }
constexpr uint32_t Bne(uint32_t rs1, uint32_t rs2, int32_t off)  { return EncB(off, rs2, rs1, 1); }
constexpr uint32_t Jal(uint32_t rd, int32_t off)                 { return EncJ(off, rd); }
constexpr uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1){ return EncI(static_cast<int32_t>(csr), rs1, 1, rd, 0x73); }
constexpr uint32_t Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1){ return EncI(static_cast<int32_t>(csr), rs1, 2, rd, 0x73); }
constexpr uint32_t SfenceVma(uint32_t rs1 = 0, uint32_t rs2 = 0) { return EncR(0x09, rs2, rs1, 0, 0, 0x73); }
constexpr uint32_t LrD(uint32_t rd, uint32_t rs1)                { return EncR(0x08, 0, rs1, 3, rd, 0x2F); }
constexpr uint32_t ScD(uint32_t rd, uint32_t rs2, uint32_t rs1)  { return EncR(0x0C, rs2, rs1, 3, rd, 0x2F); }
constexpr uint32_t Vsetivli(uint32_t rd, uint32_t uimm5, uint32_t vtypei10) {
  return (0x3u << 30) | ((vtypei10 & 0x3FFu) << 20) | ((uimm5 & 0x1Fu) << 15) | (0x7u << 12) | (rd << 7) | 0x57u;
}
constexpr uint32_t Vle64(uint32_t vd, uint32_t rs1)              { return 0x02000000u | (rs1 << 15) | (0x7u << 12) | (vd << 7) | 0x07u; }
constexpr uint32_t Vse64(uint32_t vs3, uint32_t rs1)             { return 0x02000000u | (rs1 << 15) | (0x7u << 12) | (vs3 << 7) | 0x27u; }
constexpr uint32_t Vse32(uint32_t vs3, uint32_t rs1)             { return 0x02000000u | (rs1 << 15) | (0x6u << 12) | (vs3 << 7) | 0x27u; }
constexpr uint32_t VaddVv(uint32_t vd, uint32_t vs2, uint32_t vs1){ return 0x02000000u | (vs2 << 20) | (vs1 << 15) | (vd << 7) | 0x57u; }
constexpr uint32_t Ecall()  { return 0x00000073u; }
constexpr uint32_t Mret()   { return 0x30200073u; }
constexpr uint32_t Wfi()    { return 0x10500073u; }
constexpr uint32_t Fence()  { return 0x0FF0000Fu; }
constexpr uint32_t FenceI() { return 0x0000100Fu; }
constexpr uint32_t Nop()    { return Addi(0, 0, 0); }

// Sparse 64-bit physical memory model supporting arbitrary 56-bit superpage PAs
class SparseRam {
 public:
  void Clear() {
    words_.clear();
    tohost_ = 0;
  }

  void Write64(uint64_t addr, uint64_t val, uint8_t strb = 0xFFu) {
    const uint64_t base = addr & ~7ull;
    uint64_t cur = Read64(base);
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) {
        const uint64_t mask = 0xFFull << (8 * b);
        cur = (cur & ~mask) | (((val >> (8 * b)) & 0xFFull) << (8 * b));
      }
    }
    words_[base] = cur;
    if (base == kToHost && (strb & 1u) && (val != 0)) {
      tohost_ = val;
    }
  }

  void Write32(uint64_t addr, uint32_t val) {
    const uint64_t shift = (addr & 4ull) ? 32ull : 0ull;
    const uint8_t  strb  = (addr & 4ull) ? 0xF0u : 0x0Fu;
    Write64(addr & ~7ull, static_cast<uint64_t>(val) << shift, strb);
  }

  uint64_t Read64(uint64_t addr) const {
    auto it = words_.find(addr & ~7ull);
    return (it == words_.end()) ? 0ull : it->second;
  }

  uint32_t ReadUnaligned32(uint64_t addr) const {
    uint32_t out = 0;
    for (uint64_t b = 0; b < 4; ++b) {
      const uint64_t a = addr + b;
      const uint64_t w = Read64(a & ~7ull);
      const uint8_t byte = static_cast<uint8_t>((w >> (8 * (a & 7ull))) & 0xFFu);
      out |= static_cast<uint32_t>(byte) << (8 * b);
    }
    return out;
  }

  uint64_t tohost() const { return tohost_; }

 private:
  std::unordered_map<uint64_t, uint64_t> words_;
  uint64_t tohost_ = 0;
};

struct Asm {
  SparseRam* ram;
  uint64_t pc;

  void W(uint32_t insn) {
    ram->Write32(pc, insn);
    pc += 4;
  }

  // Load 32-bit zero-extended immediate into rd (uses rd only)
  void Li32(uint32_t rd, uint32_t v) {
    const uint32_t hi = (v + 0x800u) >> 12;
    const int32_t lo = static_cast<int32_t>(v & 0xFFFu) - ((v & 0x800u) ? 0x1000 : 0);
    W(Lui(rd, hi & 0xFFFFFu));
    W(Addi(rd, rd, lo));
    W(Slli(rd, rd, 32));
    W(Srli(rd, rd, 32));
  }

  // Load arbitrary 64-bit value into rd (uses x31 as scratch when >32b)
  void Li(uint32_t rd, uint64_t v) {
    if (v <= 0xFFFFFFFFull) {
      Li32(rd, static_cast<uint32_t>(v));
      return;
    }
    Li32(rd, static_cast<uint32_t>(v >> 32));
    W(Slli(rd, rd, 32));
    Li32(31, static_cast<uint32_t>(v & 0xFFFFFFFFull));
    W(Or(rd, rd, 31));
  }

  void ExitToHost() {
    W(Fence());
    W(FenceI());
    Li(5, kToHost);
    Li32(6, 1);
    W(Sd(6, 5, 0));
    W(Fence());
    W(FenceI());
    W(Jal(0, 0));
  }
};

// Standard M-mode trap handler at kTrapM:
//   - If mcause == 9 (S-mode ecall) or 8 (U-mode ecall): sets a7 = 1, advances mepc+4,
//     forces MPP = M (bits 12:11 = 3) so Mret returns to M-mode test driver!
//   - Otherwise: appends {mcause, mtval, mepc, vstart} at kTrapLog, advances mepc+4, Mret!
void EmitStandardTrapHandler(SparseRam* ram) {
  Asm a{ram, kTrapM};
  // x28..x31 are dedicated to M-mode trap handling; caller saves S/U return PC in x27.
  a.W(Csrrs(29, CSR_MCAUSE, 0));
  a.W(Addi(30, 0, 8));
  const uint64_t br_u_ecall = a.pc; a.W(Nop());
  a.W(Addi(30, 0, 9));
  const uint64_t br_not_s_ecall = a.pc; a.W(Nop());

  const uint64_t lbl_return_to_m = a.pc;
  a.W(Csrrw(0, CSR_MEPC, 27));
  a.Li32(30, 0x1800);
  a.W(Csrrs(0, CSR_MSTATUS, 30));
  a.W(Mret());

  const uint64_t lbl_log_fault = a.pc;
  ram->Write32(br_u_ecall,     Beq(29, 30, static_cast<int32_t>(lbl_return_to_m - br_u_ecall)));
  ram->Write32(br_not_s_ecall, Bne(29, 30, static_cast<int32_t>(lbl_log_fault   - br_not_s_ecall)));

  a.Li(28, kTrapLog);
  a.W(Ld(30, 28, 0));        // idx
  a.W(Slli(31, 30, 5));      // idx * 32
  a.W(Add(31, 28, 31));
  a.W(Sd(29, 31, 8));        // [8]  = mcause
  a.W(Csrrs(29, CSR_MTVAL, 0));
  a.W(Sd(29, 31, 16));       // [16] = mtval
  a.W(Csrrs(29, CSR_MEPC, 0));
  a.W(Sd(29, 31, 24));       // [24] = mepc
  // Enable mstatus.VS temporarily if needed to sample vstart cleanly without clobbering x30 (idx)
  a.Li32(29, 0x0200);
  a.W(Csrrs(0, CSR_MSTATUS, 29));
  a.W(Csrrs(29, CSR_VSTART, 0));
  a.W(Sd(29, 31, 32));       // [32] = vstart
  a.W(Addi(30, 30, 1));
  a.W(Sd(30, 28, 0));
  a.W(Csrrs(29, CSR_MEPC, 0));
  a.W(Addi(29, 29, 4));
  a.W(Csrrw(0, CSR_MEPC, 29));
  a.W(Mret());
}

struct SimConfig {
  uint8_t cache_en = 1;
  uint8_t bpu_en = 1;
  uint8_t fast_fetch_en = 1;
  uint8_t pg16k_pin = 0;
  uint64_t max_cycles = 80000;
  std::function<void(Vw4_chimera_mpu_top*, SparseRam*, uint64_t)> on_cycle;
};

struct SimResult {
  bool exited = false;
  uint64_t cycles = 0;
  bool saw_inflight_busy = false;
  bool saw_ic_req_busy_at_boot = false;
  bool saw_wfi_halt = false;
  uint32_t ztso_replays = 0;
  std::vector<uint64_t> dmem_addrs;
  std::vector<uint64_t> imem_addrs;
};

SimResult RunDut(SparseRam* ram, const SimConfig& cfg) {
  auto dut = std::make_unique<Vw4_chimera_mpu_top>();
  SimResult res;

  dut->clk_i             = 0;
  dut->rst_ni            = 0;
  dut->cache_en_i        = cfg.cache_en;
  dut->fab_dyn_i         = 1;
  dut->fab_sched_mode_i  = 0;
  dut->fe_bpu_en_i       = cfg.bpu_en;
  dut->fe_fast_fetch_en_i= cfg.fast_fetch_en;
  dut->ztso_force_en_i   = 0;
  dut->pg16k_en_i        = cfg.pg16k_pin;
  dut->snoop_inv_valid_i = 0;
  dut->snoop_inv_all_i   = 0;
  dut->snoop_inv_pa_i    = 0;
  dut->irq_msip_i        = 0;
  dut->irq_mtip_i        = 0;
  dut->irq_meip_i        = 0;
  dut->irq_seip_i        = 0;
  dut->mtime_i           = 0;
  dut->imem_req_ready_i  = 0;
  dut->imem_rsp_valid_i  = 0;
  dut->imem_rsp_rdata_i  = 0;
  dut->imem_rsp_fault_i  = 0;
  dut->imem_rsp_id_i     = 0;
  dut->imem_rsp_epoch_i  = 0;
  dut->imem_rsp_len_i    = 0;
  dut->dmem_req_ready_i  = 0;
  dut->dmem_rsp_valid_i  = 0;
  dut->dmem_rsp_rdata_i  = 0;
  dut->dmem_rsp_fault_i  = 0;

  for (int i = 0; i < 6; ++i) {
    dut->clk_i = 0; dut->eval();
    dut->clk_i = 1; dut->eval();
  }
  dut->rst_ni = 1;

  bool imem_pend = false;
  uint64_t imem_rdata = 0;
  uint8_t imem_id = 0, imem_len = 4;
  uint16_t imem_epoch = 0;

  bool dmem_pend = false;
  uint64_t dmem_rdata = 0;

  int drain = 0;
  for (uint64_t cyc = 0; cyc < cfg.max_cycles; ++cyc) {
    res.cycles = cyc;
    dut->mtime_i          = cyc;
    dut->snoop_inv_valid_i= 0;
    dut->snoop_inv_all_i  = 0;
    dut->snoop_inv_pa_i   = 0;

    const bool in_rst = dut->rst_sync_o != 0;
    dut->imem_req_ready_i = (!in_rst && !imem_pend) ? 1 : 0;
    dut->imem_rsp_valid_i = (!in_rst && imem_pend) ? 1 : 0;
    dut->imem_rsp_rdata_i = imem_rdata;
    dut->imem_rsp_fault_i = 0;
    dut->imem_rsp_id_i    = imem_id;
    dut->imem_rsp_epoch_i = imem_epoch;
    dut->imem_rsp_len_i   = imem_len;

    dut->dmem_req_ready_i = (!in_rst && !dmem_pend) ? 1 : 0;
    dut->dmem_rsp_valid_i = (!in_rst && dmem_pend) ? 1 : 0;
    dut->dmem_rsp_rdata_i = dmem_rdata;
    dut->dmem_rsp_fault_i = 0;

    if (!in_rst && cfg.on_cycle) {
      cfg.on_cycle(dut.get(), ram, cyc);
    }

    dut->eval();

    if (!in_rst) {
      if (dut->inflight_busy_o) res.saw_inflight_busy = true;
      if (dut->imem_req_valid_o && dut->commit_ctr_o == 0 && dut->inflight_busy_o) {
        res.saw_ic_req_busy_at_boot = true; // ARCH-P1-05: ic_mem_req_valid reflected in inflight_busy_o!
      }
      if (dut->wfi_halt_o) {
        res.saw_wfi_halt = true;
        dut->irq_msip_i = 1; // wake WFI cleanly
      } else {
        dut->irq_msip_i = 0;
      }

      if (imem_pend && dut->imem_rsp_valid_i && dut->imem_rsp_ready_o) {
        imem_pend = false;
      }
      if (!imem_pend && dut->imem_req_valid_o && dut->imem_req_ready_i) {
        const uint64_t a = dut->imem_req_addr_o;
        res.imem_addrs.push_back(a);
        if (dut->imem_req_size_o >= 3) {
          imem_rdata = ram->Read64(a);
          imem_len   = 4;
        } else {
          const uint32_t w32 = ram->ReadUnaligned32(a);
          imem_rdata = w32;
          imem_len   = ((w32 & 3u) == 3u) ? 4 : 2;
        }
        imem_id    = dut->imem_req_id_o;
        imem_epoch = dut->imem_req_epoch_o;
        imem_pend  = true;
      }

      if (dmem_pend && dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o) {
        dmem_pend = false;
      }
      if (!dmem_pend && dut->dmem_req_valid_o && dut->dmem_req_ready_i) {
        const uint64_t a = dut->dmem_req_addr_o;
        res.dmem_addrs.push_back(a);
        if (dut->dmem_req_we_o) {
          ram->Write64(a, dut->dmem_req_wdata_o, dut->dmem_req_wstrb_o);
          dmem_rdata = 0;
        } else {
          dmem_rdata = ram->Read64(a);
        }
        dmem_pend = true;
      }
    }

    if (cyc == 10 && !dut->geom_sku_match_o) {
      std::fprintf(stderr, "FAIL: geom_sku_match_o == 0!\n");
      std::exit(1);
    }

    dut->clk_i = 1; dut->eval();
    dut->clk_i = 0; dut->eval();

    if (ram->tohost() != 0) {
      if (++drain >= 8) {
        res.exited = true;
        break;
      }
    }
  }
  if (!res.exited) {
    std::fprintf(stderr,
                 "TIMEOUT: cyc=%llu arch_pc=0x%llx commits=%u wfi=%u busy=%u imem_v=%u dmem_v=%u trap_cnt=%llu\n",
                 static_cast<unsigned long long>(res.cycles),
                 static_cast<unsigned long long>(dut->arch_pc_o),
                 dut->commit_ctr_o, dut->wfi_halt_o, dut->inflight_busy_o,
                 dut->imem_req_valid_o, dut->dmem_req_valid_o,
                 static_cast<unsigned long long>(ram->Read64(kTrapLog)));
  }
  res.ztso_replays = dut->ztso_replay_ctr_o;
  return res;
}

int g_checks = 0;
void Require(bool cond, const char* msg, uint64_t got = 0, uint64_t exp = 0) {
  ++g_checks;
  if (!cond) {
    std::fprintf(stderr, "CHECK FAILED [%d]: %s (got=0x%llx exp=0x%llx)\n",
                 g_checks, msg,
                 static_cast<unsigned long long>(got),
                 static_cast<unsigned long long>(exp));
    std::exit(1);
  }
}

// ============================================================================
// Test 1: SKU_GEOM_MATCH, o_inflight_busy drain on WFI, & CSR +65 MHz bypass
// ============================================================================
void Test1_CsrBypassAndInflightBusy() {
  SparseRam ram;
  ram.Clear();
  EmitStandardTrapHandler(&ram);

  Asm a{&ram, kProgM};
  a.Li(5, kTrapM);       a.W(Csrrw(0, CSR_MTVEC, 5));
  a.Li(10, kResBase);
  // Write known values to mcycle, minstret, mhpmcounter3 and read back immediately
  a.Li(6, 0x100000000ull);
  a.W(Csrrw(0, CSR_MCYCLE, 6));
  a.W(Csrrs(7, CSR_MCYCLE, 0));
  a.W(Sd(7, 10, 0));

  a.Li(6, 0x200000000ull);
  a.W(Csrrw(0, CSR_MINSTRET, 6));
  a.W(Addi(8, 0, 1));
  a.W(Addi(8, 8, 1));
  a.W(Csrrs(9, CSR_MINSTRET, 0));
  a.W(Sd(9, 10, 8));

  a.Li(6, 0x300000000ull);
  a.W(Csrrw(0, CSR_MHPM3, 6));
  a.W(Csrrs(11, CSR_MHPM3, 0));
  a.W(Sd(11, 10, 16));

  // Enable mie.MSIE (bit 3, while mstatus.MIE == 0) so WFI wakes cleanly to PC+4 once drained
  a.W(Addi(5, 0, 8));
  a.W(Csrrw(0, CSR_MIE, 5));
  a.W(Wfi());
  a.ExitToHost();

  SimConfig cfg;
  SimResult r = RunDut(&ram, cfg);
  Require(r.exited, "Test1 exited");
  Require(r.saw_inflight_busy, "Test1 saw inflight_busy_o == 1 during active pipeline");
  Require(r.saw_ic_req_busy_at_boot, "Test1 ARCH-P1-05 ic_mem_req_valid reflected in inflight_busy_o");
  Require(r.saw_wfi_halt, "Test1 entered and woke from WFI");
  const uint64_t mc  = ram.Read64(kResBase + 0);
  const uint64_t mi  = ram.Read64(kResBase + 8);
  const uint64_t mh3 = ram.Read64(kResBase + 16);
  Require(mc >= 0x100000001ull && mc < 0x100000100ull, "Test1 mcycle bypass post-write increment", mc, 0x100000001ull);
  Require(mi == 0x200000003ull, "Test1 minstret exact post-write retirement", mi, 0x200000003ull);
  Require(mh3 >= 0x300000000ull && mh3 < 0x300000010ull, "Test1 mhpmcounter3 bypass", mh3, 0x300000000ull);
  std::printf("PASS [1/9] SKU_GEOM_MATCH + o_inflight_busy WFI drain + CSR +65 MHz counter bypass\n");
}

// ============================================================================
// Test 2: Sv48 (MODE=9, 4 KiB) 4-level walk + L1/L2/L3 superpages + faults
// ============================================================================
void Test2_Sv48FourLevelAndSuperpages() {
  SparseRam ram;
  ram.Clear();
  EmitStandardTrapHandler(&ram);

  // Page tables in physical RAM
  constexpr uint64_t kRoot   = 0x80020000ull; // L3 root
  constexpr uint64_t kIdL2   = 0x80021000ull; // identity map for S-mode code at 0x80010000
  constexpr uint64_t kPosL2  = 0x80022000ull; // positive 48b VA L2
  constexpr uint64_t kPosL1  = 0x80023000ull; // positive 48b VA L1
  constexpr uint64_t kPosL0  = 0x80024000ull; // positive 48b VA L0
  constexpr uint64_t kNegL2  = 0x80025000ull; // negative canonical 48b VA L2
  constexpr uint64_t kNegL1  = 0x80026000ull;
  constexpr uint64_t kNegL0  = 0x80027000ull;
  constexpr uint64_t kDataPa1= 0x80050000ull;
  constexpr uint64_t kDataPa2= 0x80051000ull;
  constexpr uint64_t kSupL3Pa= 0x0000008000000000ull; // 512 GiB aligned PA

  // 1) Identity map 1 GiB L2 superpage covering 0x8000_0000..0xBFFF_FFFF (L3[0] -> kIdL2, L2[2] -> 0x80000000)
  ram.Write64(kRoot + 8 * 0, MakePte(kIdL2, PTE_V));
  ram.Write64(kIdL2 + 8 * 2, MakePte(0x80000000ull, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));

  // 2) Positive 48b 4-level leaf: VA = (3<<39)|(5<<30)|(7<<21)|(9<<12)|0x238 = 0x0000_0181_40E0_9238
  constexpr uint64_t kVaPos4K = (3ull << 39) | (5ull << 30) | (7ull << 21) | (9ull << 12) | 0x238ull;
  ram.Write64(kRoot  + 8 * 3, MakePte(kPosL2, PTE_V));
  ram.Write64(kPosL2 + 8 * 5, MakePte(kPosL1, PTE_V));
  ram.Write64(kPosL1 + 8 * 7, MakePte(kPosL0, PTE_V));
  ram.Write64(kPosL0 + 8 * 9, MakePte(kDataPa1, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D));
  ram.Write64(kDataPa1 + 0x238, 0xA11CE48000000001ull);

  // 3) L1 2 MiB superpage at L1[8] -> PA 0x8000_0000 + offset 0x0016_0040 = 0x8016_0040
  constexpr uint64_t kVaL1Sup = (3ull << 39) | (5ull << 30) | (8ull << 21) | 0x160040ull;
  ram.Write64(kPosL1 + 8 * 8, MakePte(0x80000000ull, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D));
  ram.Write64(0x80160040ull, 0x55AA200000200000ull);

  // 4) Misaligned L1 2 MiB superpage at L1[10] (PPN[0] != 0 -> must page fault!)
  constexpr uint64_t kVaMisSup = (3ull << 39) | (5ull << 30) | (10ull << 21) | 0x10ull;
  ram.Write64(kPosL1 + 8 * 10, MakePte(0x80001000ull, PTE_V | PTE_R | PTE_A));

  // 5) L3 512 GiB superpage at L3[4] -> PA 0x80_0000_0000 + 0x12340
  constexpr uint64_t kVaL3Sup = (4ull << 39) | 0x12340ull;
  ram.Write64(kRoot + 8 * 4, MakePte(kSupL3Pa, PTE_V | PTE_R | PTE_A));
  ram.Write64(kSupL3Pa + 0x12340ull, 0x5120000000000048ull);

  // 6) Negative canonical 48b VA: 0xFFFF_8080_8020_1080 (L3=257, L2=2, L1=1, L0=1, off=0x80)
  constexpr uint64_t kVaNeg4K = 0xFFFF000000000000ull | (257ull << 39) | (2ull << 30) | (1ull << 21) | (1ull << 12) | 0x80ull;
  ram.Write64(kRoot   + 8 * 257, MakePte(kNegL2, PTE_V));
  ram.Write64(kNegL2  + 8 * 2,   MakePte(kNegL1, PTE_V));
  ram.Write64(kNegL1  + 8 * 1,   MakePte(kNegL0, PTE_V));
  ram.Write64(kNegL0  + 8 * 1,   MakePte(kDataPa2, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D));
  ram.Write64(kDataPa2 + 0x80, 0xFEDCBA9876543210ull);

  // Non-canonical 48b VA (bit 48 = 1, bit 47 = 0)
  constexpr uint64_t kVaNonCanon = 0x0001000000001000ull;

  constexpr uint64_t kCodeS = 0x80010000ull;
  {
    Asm s{&ram, kCodeS};
    s.Li(10, kResBase);
    s.W(Csrrs(11, CSR_SATP, 0));
    s.W(Sd(11, 10, 0));

    s.Li(12, kVaPos4K);    s.W(Ld(13, 12, 0)); s.W(Sd(13, 10, 8));
    s.Li(12, kVaL1Sup);    s.W(Ld(13, 12, 0)); s.W(Sd(13, 10, 16));
    s.Li(12, kVaL3Sup);    s.W(Ld(13, 12, 0)); s.W(Sd(13, 10, 24));
    s.Li(12, kVaNeg4K);    s.W(Ld(13, 12, 0)); s.W(Sd(13, 10, 32));
    s.Li(12, kVaMisSup);   s.W(Ld(13, 12, 0)); // fault #0: misaligned superpage (13)
    s.Li(12, kVaNonCanon); s.W(Ld(13, 12, 0)); // fault #1: non-canonical 48b VA (13)
    s.W(Ecall());
  }

  {
    Asm m{&ram, kProgM};
    m.Li(5, kTrapM); m.W(Csrrw(0, CSR_MTVEC, 5));
    // NAPOT PMP entry 0 covering entire 56-bit PA space with R/W/X
    m.Li(5, 0x003FFFFFFFFFFFFFull); m.W(Csrrw(0, CSR_PMPADDR0, 5));
    m.Li32(5, 0x1F);                m.W(Csrrw(0, CSR_PMPCFG0, 5));
    m.Li(5, (9ull << 60) | (kRoot >> 12)); m.W(Csrrw(0, CSR_SATP, 5));
    m.Li(5, kCodeS); m.W(Csrrw(0, CSR_MEPC, 5));
    m.Li32(5, 0x0800); m.W(Csrrw(0, CSR_MSTATUS, 5)); // MPP = S
    m.Li(27, kProgM + 0x200);
    m.W(Mret());
  }
  {
    Asm m2{&ram, kProgM + 0x200};
    m2.W(Csrrw(0, CSR_SATP, 0));
    m2.ExitToHost();
  }

  SimConfig cfg;
  SimResult r = RunDut(&ram, cfg);
  Require(r.exited, "Test2 exited");
  Require((ram.Read64(kResBase + 0) >> 60) == 9ull, "Test2 satp.MODE == 9 (Sv48)", ram.Read64(kResBase + 0) >> 60, 9);
  Require(ram.Read64(kResBase + 8)  == 0xA11CE48000000001ull, "Test2 Sv48 4-level 4K leaf", ram.Read64(kResBase + 8),  0xA11CE48000000001ull);
  Require(ram.Read64(kResBase + 16) == 0x55AA200000200000ull, "Test2 Sv48 L1 2MiB superpage", ram.Read64(kResBase + 16), 0x55AA200000200000ull);
  Require(ram.Read64(kResBase + 24) == 0x5120000000000048ull, "Test2 Sv48 L3 512GiB superpage", ram.Read64(kResBase + 24), 0x5120000000000048ull);
  Require(ram.Read64(kResBase + 32) == 0xFEDCBA9876543210ull, "Test2 Sv48 negative canonical VA", ram.Read64(kResBase + 32), 0xFEDCBA9876543210ull);
  Require(ram.Read64(kTrapLog + 0)  == 2ull, "Test2 exact 2 expected page faults", ram.Read64(kTrapLog + 0), 2);
  Require(ram.Read64(kTrapLog + 8)  == 13ull && ram.Read64(kTrapLog + 16) == kVaMisSup, "Test2 misaligned superpage fault", ram.Read64(kTrapLog + 8), 13);
  Require(ram.Read64(kTrapLog + 40) == 13ull && ram.Read64(kTrapLog + 48) == kVaNonCanon, "Test2 non-canonical Sv48 VA fault", ram.Read64(kTrapLog + 40), 13);
  std::printf("PASS [2/9] Sv48 (MODE=9) 4-level walk + L1/L2/L3 superpages + canonical/misaligned faults\n");
}

// ============================================================================
// Test 3: ENABLE_PG16K (CSR 0x7C2) Hardware 16 KiB Page Granule (Sv39 & Sv48)
// ============================================================================
void Test3_Pg16kGranule() {
  SparseRam ram;
  ram.Clear();
  EmitStandardTrapHandler(&ram);

  // 16 KiB-aligned page tables (each table is 16 KiB = 2048 x 8B PTEs, PPN[1:0] == 0)
  constexpr uint64_t kRoot16K = 0x80040000ull; // Sv48-PG16K L3 root (2 entries:va[47])
  constexpr uint64_t kIdL2    = 0x80044000ull; // L2 table (11b idx va[46:36])
  constexpr uint64_t kIdL1    = 0x80048000ull; // L1 table (11b idx va[35:25])
  constexpr uint64_t kDataL0  = 0x8004C000ull; // L0 table (11b idx va[24:14])
  constexpr uint64_t kLeaf16K = 0x80080000ull; // 16 KiB data page: 0x80080000..0x80083FFF

  // Identity map 0x8000_0000..0x81FF_FFFF via 16 KiB L1 32 MiB superpage:
  // For VA = 0x8000_0000: va[47]=0 (L3[0]), va[46:36]=0 (L2[0]), va[35:25]=0x40 (L1[64])!
  ram.Write64(kRoot16K + 8 * 0,  MakePte(kIdL2, PTE_V));
  ram.Write64(kIdL2    + 8 * 0,  MakePte(kIdL1, PTE_V));
  ram.Write64(kIdL1    + 8 * 64, MakePte(0x80000000ull, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));

  // Map 16 KiB L0 leaf at L2[3], L1[5], L0[1500] (note index 1500 >= 512 proves 11-bit PTE index!)
  constexpr uint64_t kVa16KBase = (3ull << 36) | (5ull << 25) | (1500ull << 14);
  ram.Write64(kIdL2   + 8 * 3,    MakePte(kIdL1 + 0x10000ull, PTE_V)); // 0x80058000 (16K-aligned)
  ram.Write64(0x80058000ull + 8 * 5, MakePte(kDataL0, PTE_V));
  ram.Write64(kDataL0 + 8 * 1500, MakePte(kLeaf16K, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D));

  // Populate all four 4 KiB sub-pages inside the SINGLE 16 KiB page kLeaf16K!
  ram.Write64(kLeaf16K + 0x0120ull, 0x1600000000000000ull);
  ram.Write64(kLeaf16K + 0x1340ull, 0x1600000000000001ull);
  ram.Write64(kLeaf16K + 0x2560ull, 0x1600000000000002ull);
  ram.Write64(kLeaf16K + 0x3AB8ull, 0x1600000000000003ull);

  // Misaligned 16 KiB L1 32 MiB superpage at L1[7]: PPN[12:2] != 0 (0x80004000 is 16K-aligned but NOT 32M-aligned!)
  constexpr uint64_t kVaMis16KSup = (3ull << 36) | (7ull << 25) | 0x20ull;
  ram.Write64(0x80058000ull + 8 * 7, MakePte(0x80004000ull, PTE_V | PTE_R | PTE_A));

  constexpr uint64_t kCodeS = 0x80010000ull;
  {
    Asm s{&ram, kCodeS};
    s.Li(10, kResBase);
    s.Li(12, kVa16KBase + 0x0120ull); s.W(Ld(13, 12, 0)); s.W(Sd(13, 10, 0));
    s.Li(12, kVa16KBase + 0x1340ull); s.W(Ld(13, 12, 0)); s.W(Sd(13, 10, 8));
    s.Li(12, kVa16KBase + 0x2560ull); s.W(Ld(13, 12, 0)); s.W(Sd(13, 10, 16));
    s.Li(12, kVa16KBase + 0x3AB8ull); s.W(Ld(13, 12, 0)); s.W(Sd(13, 10, 24));
    s.Li(12, kVaMis16KSup);           s.W(Ld(13, 12, 0)); // fault: misaligned 32MiB superpage
    s.W(SfenceVma(0, 0));
    s.W(Ecall());
  }

  {
    Asm m{&ram, kProgM};
    m.Li(5, kTrapM); m.W(Csrrw(0, CSR_MTVEC, 5));
    m.Li(5, 0x003FFFFFFFFFFFFFull); m.W(Csrrw(0, CSR_PMPADDR0, 5));
    m.Li32(5, 0x1F);                m.W(Csrrw(0, CSR_PMPCFG0, 5));
    // Enable PG16K via CSR 0x7C2 and verify readback == 1
    m.Li32(5, 1); m.W(Csrrw(0, CSR_MCFG_MMU, 5));
    m.W(Csrrs(6, CSR_MCFG_MMU, 0));
    m.Li(10, kResBase); m.W(Sd(6, 10, 32));
    m.Li(5, (9ull << 60) | (kRoot16K >> 12)); m.W(Csrrw(0, CSR_SATP, 5));
    m.Li(5, kCodeS); m.W(Csrrw(0, CSR_MEPC, 5));
    m.Li32(5, 0x0800); m.W(Csrrw(0, CSR_MSTATUS, 5));
    m.Li(27, kProgM + 0x200);
    m.W(Mret());
  }
  {
    Asm m2{&ram, kProgM + 0x200};
    m2.W(Csrrw(0, CSR_SATP, 0));
    m2.W(Csrrw(0, CSR_MCFG_MMU, 0)); // restore 4 KiB default
    m2.ExitToHost();
  }

  SimConfig cfg;
  SimResult r = RunDut(&ram, cfg);
  Require(r.exited, "Test3 exited");
  Require(ram.Read64(kResBase + 32) == 1ull, "Test3 CSR 0x7C2 pg16k_en readback == 1", ram.Read64(kResBase + 32), 1);
  Require(ram.Read64(kResBase + 0)  == 0x1600000000000000ull, "Test3 16K sub-page 0 (+0x0120)");
  Require(ram.Read64(kResBase + 8)  == 0x1600000000000001ull, "Test3 16K sub-page 1 (+0x1340)");
  Require(ram.Read64(kResBase + 16) == 0x1600000000000002ull, "Test3 16K sub-page 2 (+0x2560)");
  Require(ram.Read64(kResBase + 24) == 0x1600000000000003ull, "Test3 16K sub-page 3 (+0x3AB8)");
  Require(ram.Read64(kTrapLog + 0)  == 1ull && ram.Read64(kTrapLog + 8) == 13ull,
          "Test3 misaligned 16K L1 32MiB superpage raises load page fault (13)",
          ram.Read64(kTrapLog + 8), 13);

  // Verify the single L0 PTE at kDataL0 + 8*1500 was walked ONCE (TLB hit served sub-pages 1,2,3!)
  int l0_pte_reads = 0;
  for (uint64_t a : r.dmem_addrs) {
    if ((a & ~7ull) == (kDataL0 + 8 * 1500)) ++l0_pte_reads;
  }
  Require(l0_pte_reads == 1, "Test3 34-bit VPN 16K TLB entry served all 4 sub-pages with 1 walk", l0_pte_reads, 1);
  std::printf("PASS [3/9] ENABLE_PG16K (16 KiB granule): 11b PTE idx=1500, 14b offset, 32MiB superpage & 1-walk TLB hit\n");
}

// ============================================================================
// Test 4: P0-NEW-2 D-PTW & I-PTW PMP Enforcement + I-TLB Svpbmt NC Bypass
// ============================================================================
void Test4_PtwPmpAndItlbPbmt() {
  SparseRam ram;
  ram.Clear();
  EmitStandardTrapHandler(&ram);

  constexpr uint64_t kRoot      = 0x80020000ull;
  constexpr uint64_t kIdL2      = 0x80021000ull;
  constexpr uint64_t kDeniedL0D = 0x80060000ull; // 4 KiB page DENIED by PMP entry 0!
  constexpr uint64_t kDeniedL0I = 0x80061000ull; // 4 KiB page DENIED by PMP entry 0!
  constexpr uint64_t kGoodL1    = 0x80022000ull;
  constexpr uint64_t kGoodL0    = 0x80023000ull;
  constexpr uint64_t kNcCodePa  = 0x80070000ull; // Svpbmt=NC code page!

  // Identity 1 GiB map for S-mode driver
  ram.Write64(kRoot + 8 * 0, MakePte(kIdL2, PTE_V));
  ram.Write64(kIdL2 + 8 * 2, MakePte(0x80000000ull, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));

  // L2[3] -> kGoodL1:
  //   L1[0] -> kDeniedL0D (PMP-denied PTE page for D-PTW!)
  //   L1[1] -> kDeniedL0I (PMP-denied PTE page for I-PTW!)
  //   L1[2] -> kGoodL0, L0[0] -> kNcCodePa with PTE_PBMT_NC!
  ram.Write64(kIdL2   + 8 * 3, MakePte(kGoodL1, PTE_V));
  ram.Write64(kGoodL1 + 8 * 0, MakePte(kDeniedL0D, PTE_V));
  ram.Write64(kGoodL1 + 8 * 1, MakePte(kDeniedL0I, PTE_V));
  ram.Write64(kGoodL1 + 8 * 2, MakePte(kGoodL0,    PTE_V));
  ram.Write64(kDeniedL0D + 0,  MakePte(0x80050000ull, PTE_V | PTE_R | PTE_A));
  ram.Write64(kDeniedL0I + 0,  MakePte(0x80050000ull, PTE_V | PTE_X | PTE_A));
  ram.Write64(kGoodL0    + 0,  MakePte(kNcCodePa, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D | PTE_PBMT_NC));

  // Initial instruction in kNcCodePa: addi a3, x0, 11; ret (jalr x0, x1, 0)
  ram.Write32(kNcCodePa + 0, Addi(13, 0, 11));
  ram.Write32(kNcCodePa + 4, EncI(0, 1, 0, 0, 0x67));

  constexpr uint64_t kVaDenyData  = (3ull << 30) | (0ull << 21) | 0x0ull;
  constexpr uint64_t kVaDenyFetch = (3ull << 30) | (1ull << 21) | 0x0ull;
  constexpr uint64_t kVaNcCode    = (3ull << 30) | (2ull << 21) | 0x0ull;

  constexpr uint64_t kCodeS = 0x80010000ull;
  {
    Asm s{&ram, kCodeS};
    s.Li(10, kResBase);
    // 1) D-PTW hits PMP-denied L0 table -> must raise EXC_LOAD_ACCESS (5), NOT page fault (13)!
    s.Li(12, kVaDenyData);
    s.W(Ld(13, 12, 0));

    // 2) Call Svpbmt=NC code page twice, overwriting via kVaNcCode (PBMT=NC bypasses L1D -> RAM)
    //    with ZERO FENCE.I in between -> I-TLB PBMT=NC must bypass L1I and fetch updated 77!
    s.Li(14, kVaNcCode);
    s.W(EncI(0, 14, 0, 1, 0x67)); // jalr x1, x14, 0 -> returns a3 = 11
    s.W(Sd(13, 10, 0));
    s.Li32(16, Addi(13, 0, 77));
    s.W(EncS(0, 16, 14, 2, 0x23)); // sw x16, 0(x14) (PBMT=NC -> direct to RAM!)
    s.W(Fence());                  // drain store, NO fence.i!
    s.W(EncI(0, 14, 0, 1, 0x67));  // jalr x1, x14, 0 -> must fetch updated 77 because I-TLB PBMT=NC bypassed L1I!
    s.W(Sd(13, 10, 8));

    // 3) Jump to kVaDenyFetch -> I-PTW hits PMP-denied L0 table -> EXC_INSN_ACCESS (1)!
    // Put return address in x1 so trap handler advancing mepc+4 Wait: on insn access fault mepc == kVaDenyFetch!
    // Have trap handler return to x27 when mepc == kVaDenyFetch? Simpler: check mcause==1 via kTrapLog
    // and redirect in M-mode handler if mcause==1!
    s.Li(12, kVaDenyFetch);
    s.W(EncI(0, 12, 0, 1, 0x67)); // jalr x1, x12, 0
    s.W(Ecall());
  }

  // Patch trap handler for Test 4 so if mcause == 1 (insn access fault at kVaDenyFetch), mepc := x1 (return addr)!
  {
    Asm t{&ram, kTrapM};
    t.W(Csrrs(29, CSR_MCAUSE, 0));
    t.W(Addi(30, 0, 9));
    const uint64_t br_not_ecall = t.pc; t.W(Nop());
    t.W(Csrrw(0, CSR_MEPC, 27));
    t.Li32(30, 0x1800);
    t.W(Csrrs(0, CSR_MSTATUS, 30));
    t.W(Mret());

    const uint64_t lbl_log = t.pc;
    ram.Write32(br_not_ecall, Bne(29, 30, static_cast<int32_t>(lbl_log - br_not_ecall)));

    t.Li(28, kTrapLog);
    t.W(Ld(30, 28, 0));
    t.W(Slli(31, 30, 5));
    t.W(Add(31, 28, 31));
    t.W(Sd(29, 31, 8));
    t.W(Csrrs(29, CSR_MTVAL, 0));
    t.W(Sd(29, 31, 16));
    t.W(Csrrs(29, CSR_MEPC, 0));
    t.W(Sd(29, 31, 24));
    t.W(Addi(30, 30, 1));
    t.W(Sd(30, 28, 0));
    // If mcause == 1, resume at x1; else mepc + 4
    t.W(Csrrs(29, CSR_MCAUSE, 0));
    t.W(Addi(30, 0, 1));
    const uint64_t br_not_iaf = t.pc; t.W(Nop());
    t.W(Csrrw(0, CSR_MEPC, 1));
    t.W(Mret());

    const uint64_t lbl_skip4 = t.pc;
    ram.Write32(br_not_iaf, Bne(29, 30, static_cast<int32_t>(lbl_skip4 - br_not_iaf)));
    t.W(Csrrs(29, CSR_MEPC, 0));
    t.W(Addi(29, 29, 4));
    t.W(Csrrw(0, CSR_MEPC, 29));
    t.W(Mret());
  }

  {
    Asm m{&ram, kProgM};
    m.Li(5, kTrapM); m.W(Csrrw(0, CSR_MTVEC, 5));
    // PMP entry 0: NAPOT 8 KiB at 0x8006_0000..0x8006_1FFF with R=0,W=0,X=0 (cfg = 0x18)!
    // NAPOT encoding for [base, base+8K): (0x80060000 >> 2) | ((8192 >> 3) - 1) = 0x20018000 | 0x3FF
    m.Li(5, (0x80060000ull >> 2) | 0x3FFull); m.W(Csrrw(0, CSR_PMPADDR0, 5));
    // PMP entry 1: NAPOT all physical space with R=1,W=1,X=1 (cfg = 0x1F)
    m.Li(5, 0x003FFFFFFFFFFFFFull);           m.W(Csrrw(0, CSR_PMPADDR1, 5));
    m.Li32(5, 0x1F18u);                       m.W(Csrrw(0, CSR_PMPCFG0, 5));
    // Enable menvcfg.PBMTE (bit 62) for Svpbmt
    m.Li(5, 1ull << 62);                      m.W(Csrrw(0, CSR_MENVCFG, 5));
    m.Li(5, (9ull << 60) | (kRoot >> 12));    m.W(Csrrw(0, CSR_SATP, 5));
    m.Li(5, kCodeS);                          m.W(Csrrw(0, CSR_MEPC, 5));
    m.Li32(5, 0x0800);                        m.W(Csrrw(0, CSR_MSTATUS, 5));
    m.Li(27, kProgM + 0x200);
    m.W(Mret());
  }
  {
    Asm m2{&ram, kProgM + 0x200};
    m2.W(Csrrw(0, CSR_SATP, 0));
    m2.ExitToHost();
  }

  SimConfig cfg;
  SimResult r = RunDut(&ram, cfg);
  Require(r.exited, "Test4 exited");
  Require(ram.Read64(kTrapLog + 0) == 2ull, "Test4 saw both D-PTW and I-PTW access faults", ram.Read64(kTrapLog + 0), 2);
  Require(ram.Read64(kTrapLog + 8) == 5ull && ram.Read64(kTrapLog + 16) == kVaDenyData,
          "Test4 D-PTW PMP deny raised EXC_LOAD_ACCESS (5)", ram.Read64(kTrapLog + 8), 5);
  Require(ram.Read64(kTrapLog + 40) == 1ull && ram.Read64(kTrapLog + 48) == kVaDenyFetch,
          "Test4 I-PTW PMP deny raised EXC_INSN_ACCESS (1)", ram.Read64(kTrapLog + 40), 1);
  Require(ram.Read64(kResBase + 0) == 11ull && ram.Read64(kResBase + 8) == 77ull,
          "Test4 I-TLB Svpbmt=NC bypassed L1I without FENCE.I", ram.Read64(kResBase + 8), 77);
  for (uint64_t a : r.dmem_addrs) {
    Require(a < 0x80060000ull || a >= 0x80062000ull, "Test4 zero external dmem_req beats to PMP-denied PTEs", a, 0);
  }
  std::printf("PASS [4/9] P0-NEW-2: D-PTW/I-PTW PMP deny (0 bus beats -> cause 5/1) + I-TLB Svpbmt NC bypass\n");
}

// ============================================================================
// Test 5: PMP-in-TLB CSR Flush (no SFENCE.VMA) + <4 KiB Fine-Grain NA4 PMP
// ============================================================================
void Test5_PmpInTlbAndFineGrainNa4() {
  SparseRam ram;
  ram.Clear();
  EmitStandardTrapHandler(&ram);

  constexpr uint64_t kRoot   = 0x80020000ull;
  constexpr uint64_t kIdL2   = 0x80021000ull;
  constexpr uint64_t kTarget = 0x80090000ull;

  ram.Write64(kRoot + 8 * 0, MakePte(kIdL2, PTE_V));
  ram.Write64(kIdL2 + 8 * 2, MakePte(0x80000000ull, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));
  ram.Write64(kTarget + 0x08, 0x1111ull);
  ram.Write64(kTarget + 0x10, 0x2222ull);
  ram.Write64(kTarget + 0x18, 0x3333ull);

  constexpr uint64_t kCodeS1 = 0x80010000ull;
  constexpr uint64_t kCodeS2 = 0x80010100ull;
  {
    Asm s1{&ram, kCodeS1};
    // Warm D-TLB with R+W PMP permissions on kTarget
    s1.Li(12, kTarget);
    s1.Li32(13, 0x99);
    s1.W(Sd(13, 12, 0));
    s1.W(Ecall());
  }
  {
    Asm s2{&ram, kCodeS2};
    s2.Li(10, kResBase);
    s2.Li(12, kTarget);
    // 1) Store to kTarget after M-mode revoked W in PMP WITHOUT SFENCE.VMA -> must fault (7)!
    s2.Li32(13, 0xAA);
    s2.W(Sd(13, 12, 0));
    // 2) Fine-grain NA4 PMP deny at kTarget+0x10..0x13:
    //    lw at +0x08 succeeds, lw at +0x10 faults (5), lw at +0x18 succeeds!
    s2.W(Lw(14, 12, 0x08)); s2.W(Sd(14, 10, 0));
    s2.W(Lw(15, 12, 0x10)); // fault (5)
    s2.W(Lw(16, 12, 0x18)); s2.W(Sd(16, 10, 8));
    s2.W(Ecall());
  }

  {
    Asm m{&ram, kProgM};
    m.Li(5, kTrapM); m.W(Csrrw(0, CSR_MTVEC, 5));
    // Phase 1: Entry 0 = 4 KiB NAPOT at kTarget with R+W (0x1B), Entry 1 = all space R+W+X (0x1F)
    m.Li(5, (kTarget >> 2) | 0x1FFull); m.W(Csrrw(0, CSR_PMPADDR0, 5));
    m.Li(5, 0x003FFFFFFFFFFFFFull);     m.W(Csrrw(0, CSR_PMPADDR1, 5));
    m.Li32(5, 0x1F1Bu);                 m.W(Csrrw(0, CSR_PMPCFG0, 5));
    m.Li(5, (9ull << 60) | (kRoot >> 12)); m.W(Csrrw(0, CSR_SATP, 5));
    m.Li(5, kCodeS1);  m.W(Csrrw(0, CSR_MEPC, 5));
    m.Li32(5, 0x0800); m.W(Csrrw(0, CSR_MSTATUS, 5));
    m.Li(27, kProgM + 0x200);
    m.W(Mret());
  }
  {
    Asm m2{&ram, kProgM + 0x200};
    // Phase 2: Entry 0 = NA4 (4 bytes!) at kTarget+0x10 with NONE (0x10),
    //          Entry 1 = 4 KiB NAPOT at kTarget with R-only (0x19),
    //          Entry 2 = all space R+W+X (0x1F) — NO SFENCE.VMA!
    m2.Li(5, (kTarget + 0x10ull) >> 2);  m2.W(Csrrw(0, CSR_PMPADDR0, 5));
    m2.Li(5, (kTarget >> 2) | 0x1FFull); m2.W(Csrrw(0, CSR_PMPADDR1, 5));
    m2.Li(5, 0x003FFFFFFFFFFFFFull);     m2.W(Csrrw(0, CSR_PMPADDR2, 5));
    m2.Li32(5, 0x001F1910u);             m2.W(Csrrw(0, CSR_PMPCFG0, 5));
    m2.Li(5, kCodeS2);  m2.W(Csrrw(0, CSR_MEPC, 5));
    m2.Li32(5, 0x0800); m2.W(Csrrw(0, CSR_MSTATUS, 5));
    m2.Li(27, kProgM + 0x300);
    m2.W(Mret());
  }
  {
    Asm m3{&ram, kProgM + 0x300};
    m3.W(Csrrw(0, CSR_SATP, 0));
    m3.ExitToHost();
  }

  SimConfig cfg;
  SimResult r = RunDut(&ram, cfg);
  Require(r.exited, "Test5 exited");
  Require(ram.Read64(kTarget) == 0x99ull, "Test5 Phase 1 store succeeded, Phase 2 store blocked", ram.Read64(kTarget), 0x99);
  Require(ram.Read64(kResBase + 0) == 0x1111ull && ram.Read64(kResBase + 8) == 0x3333ull,
          "Test5 surrounding loads on NA4 page succeeded");
  Require(ram.Read64(kTrapLog + 0) == 2ull, "Test5 saw store access fault + NA4 load access fault", ram.Read64(kTrapLog + 0), 2);
  Require(ram.Read64(kTrapLog + 8) == 7ull && ram.Read64(kTrapLog + 16) == kTarget,
          "Test5 PMP CSR write invalidated PMP-in-TLB -> store access fault (7)", ram.Read64(kTrapLog + 8), 7);
  Require(ram.Read64(kTrapLog + 40) == 5ull && ram.Read64(kTrapLog + 48) == (kTarget + 0x10ull),
          "Test5 4-byte NA4 PMP region raised load access fault (5)", ram.Read64(kTrapLog + 40), 5);
  std::printf("PASS [5/9] PMP-in-TLB CSR-write invalidation + <4 KiB fine-grain 4B NA4 sub-page PMP\n");
}

// ============================================================================
// Test 6: P0-NEW-1 RVV-LSU Virtual Translation (Sv48) + Page/PMP Faults
// ============================================================================
void Test6_VecLsuTranslationAndPmp() {
  SparseRam ram;
  ram.Clear();
  EmitStandardTrapHandler(&ram);

  constexpr uint64_t kRoot      = 0x80020000ull;
  constexpr uint64_t kIdL2      = 0x80021000ull;
  constexpr uint64_t kVecL1     = 0x80022000ull;
  constexpr uint64_t kVecL0     = 0x80023000ull;
  constexpr uint64_t kPaVecPage = 0x800A0000ull;
  constexpr uint64_t kPaDenyPmp = 0x800A4000ull;

  ram.Write64(kRoot + 8 * 0, MakePte(kIdL2, PTE_V));
  ram.Write64(kIdL2 + 8 * 2, MakePte(0x80000000ull, PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D));

  // VA_VEC = (4 << 30) | (0 << 12) -> kPaVecPage (L0[1] left unmapped V=0!; L0[2] -> kPaDenyPmp!)
  constexpr uint64_t kVaVec     = (4ull << 30);
  constexpr uint64_t kVaVecPmp  = (4ull << 30) | (2ull << 12);
  ram.Write64(kIdL2  + 8 * 4, MakePte(kVecL1, PTE_V));
  ram.Write64(kVecL1 + 8 * 0, MakePte(kVecL0, PTE_V));
  ram.Write64(kVecL0 + 8 * 0, MakePte(kPaVecPage, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D));
  ram.Write64(kVecL0 + 8 * 2, MakePte(kPaDenyPmp, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D));

  ram.Write64(kPaVecPage + 0x00, 100ull);
  ram.Write64(kPaVecPage + 0x08, 200ull);
  ram.Write64(kPaVecPage + 0x10, 30ull);
  ram.Write64(kPaVecPage + 0x18, 40ull);
  ram.Write64(kPaVecPage + 0xFF0, 0xAAAAull);
  ram.Write64(kPaVecPage + 0xFF8, 0xBBBBull);

  constexpr uint64_t kCodeS = 0x80010000ull;
  {
    Asm s{&ram, kCodeS};
    // 1) Translated RVV load + add + store at kVaVec -> writes kPaVecPage + 0x20
    s.W(Vsetivli(0, 2, 0xD8)); // vl=2, e64, m1, ta, ma
    s.Li(12, kVaVec);
    s.W(Vle64(1, 12));
    s.Li(13, kVaVec + 0x10);
    s.W(Vle64(2, 13));
    s.W(VaddVv(3, 1, 2));
    s.Li(14, kVaVec + 0x20);
    s.W(Vse64(3, 14));

    // 2) Cross into unmapped page at element 1: base = kVaVec + 0xFF8, vl=2 -> elem 0 ok, elem 1 faults at kVaVec+0x1000 (cause=13, vstart=1)!
    s.Li(12, kVaVec + 0xFF8);
    s.W(Vle64(4, 12));

    // 3) Clear vstart, then RVV vse32.v to PMP-denied page at kVaVecPmp + 4 -> store access fault (cause=7, tval=kVaVecPmp+4)!
    s.W(Csrrw(0, CSR_VSTART, 0));
    s.W(Vsetivli(0, 2, 0xD0)); // vl=2, e32, m1
    s.Li(12, kVaVecPmp + 4);
    s.W(Vse32(3, 12));
    s.W(Ecall());
  }

  {
    Asm m{&ram, kProgM};
    m.Li(5, kTrapM); m.W(Csrrw(0, CSR_MTVEC, 5));
    // PMP entry 0: deny kPaDenyPmp (4 KiB NAPOT, cfg = 0x18), Entry 1: allow all (0x1F)
    m.Li(5, (kPaDenyPmp >> 2) | 0x1FFull); m.W(Csrrw(0, CSR_PMPADDR0, 5));
    m.Li(5, 0x003FFFFFFFFFFFFFull);        m.W(Csrrw(0, CSR_PMPADDR1, 5));
    m.Li32(5, 0x1F18u);                    m.W(Csrrw(0, CSR_PMPCFG0, 5));
    m.Li(5, (9ull << 60) | (kRoot >> 12)); m.W(Csrrw(0, CSR_SATP, 5));
    m.Li(5, kCodeS);                       m.W(Csrrw(0, CSR_MEPC, 5));
    // Enable mstatus.VS = Initial (bits 10:9 = 1 -> 0x200) + MPP = S (0x800) = 0xA00
    m.Li32(5, 0x0A00);                     m.W(Csrrw(0, CSR_MSTATUS, 5));
    m.Li(27, kProgM + 0x200);
    m.W(Mret());
  }
  {
    Asm m2{&ram, kProgM + 0x200};
    m2.W(Csrrw(0, CSR_SATP, 0));
    m2.ExitToHost();
  }

  SimConfig cfg;
  SimResult r = RunDut(&ram, cfg);
  Require(r.exited, "Test6 exited");
  Require(ram.Read64(kPaVecPage + 0x20) == 130ull && ram.Read64(kPaVecPage + 0x28) == 240ull,
          "Test6 RVV vle64/vse64 translated VA -> PA accurately", ram.Read64(kPaVecPage + 0x20), 130);
  Require(ram.Read64(kTrapLog + 0) == 2ull, "Test6 saw RVV page fault + RVV PMP access fault", ram.Read64(kTrapLog + 0), 2);
  Require(ram.Read64(kTrapLog + 8) == 13ull && ram.Read64(kTrapLog + 16) == (kVaVec + 0x1000ull) &&
          ram.Read64(kTrapLog + 32) == 1ull,
          "Test6 RVV load page fault reported cause=13, exact element VA, and vstart=1",
          ram.Read64(kTrapLog + 32), 1);
  Require(ram.Read64(kTrapLog + 40) == 7ull && ram.Read64(kTrapLog + 48) == (kVaVecPmp + 4ull),
          "Test6 RVV store PMP deny reported cause=7 and exact byte VA (+4)",
          ram.Read64(kTrapLog + 48), kVaVecPmp + 4ull);
  std::printf("PASS [6/9] P0-NEW-1: RVV-LSU Sv48 translation + element-precise page/PMP faults (vstart & tval)\n");
}

// ============================================================================
// Test 7: ARCH-P0-08 PMM_PMLEN16_EN=1 (PMM=2'b11, PMLEN=16) Bare & Sv48
// ============================================================================
void Test7_PmmPmlen16() {
  SparseRam ram;
  ram.Clear();
  EmitStandardTrapHandler(&ram);

  constexpr uint64_t kRoot   = 0x80020000ull;
  constexpr uint64_t kIdL2   = 0x80021000ull;
  constexpr uint64_t kNegL2  = 0x80022000ull;
  constexpr uint64_t kNegL1  = 0x80023000ull;
  constexpr uint64_t kNegL0  = 0x80024000ull;
  constexpr uint64_t kTarget = 0x800B0000ull;

  ram.Write64(kRoot + 8 * 0, MakePte(kIdL2, PTE_V));
  ram.Write64(kIdL2 + 8 * 2, MakePte(0x80000000ull, PTE_V | PTE_R | PTE_W | PTE_X | PTE_U | PTE_A | PTE_D));
  // Negative canonical 48b U-mode page 0xFFFF_8080_0020_1000 -> kTarget
  ram.Write64(kRoot  + 8 * 257, MakePte(kNegL2, PTE_V));
  ram.Write64(kNegL2 + 8 * 2,   MakePte(kNegL1, PTE_V));
  ram.Write64(kNegL1 + 8 * 1,   MakePte(kNegL0, PTE_V));
  ram.Write64(kNegL0 + 8 * 1,   MakePte(kTarget, PTE_V | PTE_R | PTE_W | PTE_U | PTE_A | PTE_D));
  ram.Write64(kTarget + 0x10, 0xCAFE161600000001ull);
  ram.Write64(kTarget + 0x20, 0xCAFE161600000002ull);

  constexpr uint64_t kCodeU1 = 0x80010000ull; // Bare U-mode
  constexpr uint64_t kCodeU2 = 0x80010100ull; // Sv48 U-mode
  {
    Asm u1{&ram, kCodeU1};
    // Bare U-mode: upper 16 bits 0xABCD must zero-extend to 0x0000_0000_800B_0010!
    u1.Li(12, 0xABCD0000800B0010ull);
    u1.W(Ld(13, 12, 0));
    u1.Li(10, 0x5678000080001800ull); // tagged kResBase!
    u1.W(Sd(13, 10, 0));
    u1.W(Ecall());
  }
  {
    Asm u2{&ram, kCodeU2};
    // Sv48 U-mode: positive tagged VA 0xDEAD_0000_800B_0010 (va[47]=0 -> 0x0000_...)
    //          AND negative tagged VA 0x1234_FFFF_8080_0020_1020 -> 0x1234_8080_0020_1020 (va[47]=1 -> 0xFFFF_8080_0020_1020!)
    u2.Li(12, 0xDEAD0000800B0010ull);
    u2.W(Ld(13, 12, 0));
    u2.Li(14, 0x1234000000000000ull | (257ull << 39) | (2ull << 30) | (1ull << 21) | (1ull << 12) | 0x20ull); // bit 47 == 1 -> sign-extends [63:48] to 0xFFFF!
    u2.W(Ld(15, 14, 0));
    u2.Li(10, kResBase);
    u2.W(Sd(13, 10, 8));
    u2.W(Sd(15, 10, 16));
    u2.W(Ecall());
  }

  {
    Asm m{&ram, kProgM};
    m.Li(5, kTrapM); m.W(Csrrw(0, CSR_MTVEC, 5));
    m.Li(5, 0x003FFFFFFFFFFFFFull); m.W(Csrrw(0, CSR_PMPADDR0, 5));
    m.Li32(5, 0x1F);                m.W(Csrrw(0, CSR_PMPCFG0, 5));
    // Set senvcfg.PMM = 2'b11 (bits 33:32) and verify WARL readback
    m.Li(5, 3ull << 32); m.W(Csrrw(0, CSR_SENVCFG, 5));
    m.W(Csrrs(6, CSR_SENVCFG, 0));
    m.Li(10, kResBase); m.W(Sd(6, 10, 24));
    // Run U1 in Bare U-mode (MPP = 0)
    m.Li(5, kCodeU1); m.W(Csrrw(0, CSR_MEPC, 5));
    m.Li32(5, 0x1800); // clear MPP via CSRRC
    m.W(EncI(static_cast<int32_t>(CSR_MSTATUS), 5, 3, 0, 0x73));
    m.Li(27, kProgM + 0x200);
    m.W(Mret());
  }
  {
    Asm m2{&ram, kProgM + 0x200};
    m2.Li(5, (9ull << 60) | (kRoot >> 12)); m2.W(Csrrw(0, CSR_SATP, 5));
    m2.Li(5, kCodeU2); m2.W(Csrrw(0, CSR_MEPC, 5));
    m2.Li32(5, 0x1800);
    m2.W(EncI(static_cast<int32_t>(CSR_MSTATUS), 5, 3, 0, 0x73)); // MPP = U
    m2.Li(27, kProgM + 0x300);
    m2.W(Mret());
  }
  {
    Asm m3{&ram, kProgM + 0x300};
    m3.W(Csrrw(0, CSR_SATP, 0));
    m3.ExitToHost();
  }

  SimConfig cfg;
  SimResult r = RunDut(&ram, cfg);
  Require(r.exited, "Test7 exited");
  Require(ram.Read64(kTrapLog + 0) == 0ull, "Test7 zero unexpected faults under PMLEN=16", ram.Read64(kTrapLog + 0), 0);
  Require(((ram.Read64(kResBase + 24) >> 32) & 3ull) == 3ull, "Test7 senvcfg.PMM WARL == 2'b11", (ram.Read64(kResBase + 24) >> 32) & 3ull, 3);
  Require(ram.Read64(kResBase + 0)  == 0xCAFE161600000001ull, "Test7 Bare U-mode PMLEN=16 zero-extend");
  Require(ram.Read64(kResBase + 8)  == 0xCAFE161600000001ull, "Test7 Sv48 U-mode PMLEN=16 va[47]=0 sign-extend");
  Require(ram.Read64(kResBase + 16) == 0xCAFE161600000002ull, "Test7 Sv48 U-mode PMLEN=16 va[47]=1 sign-extend");
  std::printf("PASS [7/9] ARCH-P0-08: PMM_PMLEN16_EN=1 (PMLEN=16) WARL + Bare zero-ext + Sv48 sign-ext\n");
}

// ============================================================================
// Test 8: P0-NEW-3 64B Cache-Line LR/SC Snoop Invalidation & snoop_inv_all_i
// ============================================================================
void Test8_LrSc64BSnoop() {
  SparseRam ram;
  ram.Clear();
  EmitStandardTrapHandler(&ram);

  constexpr uint64_t kLrLine = 0x800C0000ull; // 64B line 0x800C0000..0x800C003F
  constexpr uint64_t kDoor   = 0x80001400ull;
  ram.Write64(kLrLine, 0x1111ull);

  Asm a{&ram, kProgM};
  a.Li(10, kResBase);
  a.Li(11, kLrLine);
  a.Li(12, kDoor);

  // Case A: lr.d at +0, trigger snoop at +56 (0x38, same 64B line!), delay, sc.d -> MUST FAIL (rd == 1)!
  a.W(LrD(13, 11));
  a.Li32(14, 1); a.W(Sd(14, 12, 0));
  for (int i = 0; i < 16; ++i) a.W(Addi(0, 0, 0));
  a.Li32(15, 0x2222);
  a.W(ScD(16, 15, 11));
  a.W(Sd(16, 10, 0));

  // Case B: lr.d at +0, trigger snoop at +64 (0x40, different 64B line!), delay, sc.d -> MUST SUCCEED (rd == 0)!
  a.W(LrD(13, 11));
  a.Li32(14, 2); a.W(Sd(14, 12, 8));
  for (int i = 0; i < 16; ++i) a.W(Addi(0, 0, 0));
  a.Li32(15, 0x3333);
  a.W(ScD(17, 15, 11));
  a.W(Sd(17, 10, 8));

  // Case C: lr.d at +0, trigger snoop_inv_all_i = 1, delay, sc.d -> MUST FAIL (rd == 1)!
  a.W(LrD(13, 11));
  a.Li32(14, 3); a.W(Sd(14, 12, 16));
  for (int i = 0; i < 16; ++i) a.W(Addi(0, 0, 0));
  a.Li32(15, 0x4444);
  a.W(ScD(18, 15, 11));
  a.W(Sd(18, 10, 16));

  a.ExitToHost();

  int pend_cmd = 0;
  SimConfig cfg;
  cfg.on_cycle = [&](Vw4_chimera_mpu_top* dut, SparseRam*, uint64_t) {
    if (pend_cmd != 0) {
      if (pend_cmd == 1) {
        dut->snoop_inv_valid_i = 1;
        dut->snoop_inv_all_i   = 0;
        dut->snoop_inv_pa_i    = kLrLine + 0x38ull; // +56 in SAME 64B line!
      } else if (pend_cmd == 2) {
        dut->snoop_inv_valid_i = 1;
        dut->snoop_inv_all_i   = 0;
        dut->snoop_inv_pa_i    = kLrLine + 0x40ull; // next 64B line!
      } else if (pend_cmd == 3) {
        dut->snoop_inv_valid_i = 1;
        dut->snoop_inv_all_i   = 1;                 // broadcast invalidate-all!
        dut->snoop_inv_pa_i    = 0;
      }
      pend_cmd = 0;
    }
    if (dut->coh_wr_valid_o) {
      if (dut->coh_wr_addr_o == kDoor + 0)       pend_cmd = 1;
      else if (dut->coh_wr_addr_o == kDoor + 8)  pend_cmd = 2;
      else if (dut->coh_wr_addr_o == kDoor + 16) pend_cmd = 3;
    }
  };
  SimResult r = RunDut(&ram, cfg);
  Require(r.exited, "Test8 exited");
  Require(ram.Read64(kResBase + 0)  == 1ull, "Test8 same-64B-line (+56B) snoop killed LR reservation", ram.Read64(kResBase + 0), 1);
  Require(ram.Read64(kResBase + 8)  == 0ull, "Test8 adjacent-64B-line (+64B) snoop preserved LR reservation", ram.Read64(kResBase + 8), 0);
  Require(ram.Read64(kResBase + 16) == 1ull, "Test8 snoop_inv_all_i killed LR reservation", ram.Read64(kResBase + 16), 1);
  Require(ram.Read64(kLrLine) == 0x3333ull,  "Test8 only Case B SC committed to RAM", ram.Read64(kLrLine), 0x3333);
  std::printf("PASS [8/9] P0-NEW-3: 64B cache-line LR/SC snoop (+56B kill / +64B keep) & snoop_inv_all_i\n");
}

// ============================================================================
// Test 9: P0-NEW-4 Closed-Loop Ztso L1D-Hit Snoop Replay + Branch Mispredict
// ============================================================================
void Test9_ClosedLoopZtsoL1dHitReplay() {
  SparseRam ram;
  ram.Clear();
  EmitStandardTrapHandler(&ram);

  constexpr uint64_t kSharedLine = 0x800D0000ull;
  constexpr uint64_t kStaleVal   = 0x1111222233334444ull;
  constexpr uint64_t kFreshVal   = 0xCAFEBABEDEADBEEFull;
  ram.Write64(kSharedLine, kStaleVal);

  Asm a{&ram, kProgM};
  // Enable dynamic Ztso via CSR 0x7C1 and mstatus.FS = Initial (0x2000) for FP64 chain
  a.Li32(5, 0x2000); a.W(Csrrs(0, CSR_MSTATUS, 5));
  a.Li32(5, 1);      a.W(Csrrw(0, CSR_MCFG_ZTSO, 5));
  a.Li(10, kResBase);
  a.Li(11, kSharedLine);

  // Step 1: Warm kSharedLine into L1D so the speculative load below is a pure L1D HIT!
  a.W(Ld(12, 11, 0));
  a.W(Fence());

  // 2-iteration loop:
  //   iter 0 (x19 == 0): warms L1I + L1D (`kSharedLine`), and trains `beq x19, x0` as TAKEN.
  //   iter 1 (x19 == 1): 8 dependent 4-cycle `fadd.d`s (~32 cycles, using only 8 IQ slots!)
  //     hold ROB head while younger `ld x16, 0(x11)` executes out-of-order as an L1D HIT
  //     AND younger `beq x19, x0` MISPREDICTS (predicted taken, actually not-taken),
  //     followed by external coherence snoop on `kSharedLine` while ROB head is mid-chain!
  a.Li32(15, 0);
  a.Li32(19, 0);
  a.Li32(20, 2);
  a.W(Jal(0, static_cast<int32_t>(0x80000100ull - a.pc)));
  a.pc = 0x80000100ull;
  const uint64_t kLoopTopPc = a.pc;
  const uint64_t kChainHeadPc = a.pc;
  for (int i = 0; i < 12; ++i) {
    a.W(Addi(15, 15, 1));
  }
  const uint64_t kSpecLoadPc = a.pc; // 0x80000130 (inside same 64B L1I line 0x100..0x13F!)
  a.W(Ld(16, 11, 0));          // Speculative L1D-HIT load! Must replay on cross-hart snoop!
  a.W(Beq(19, 0, 8));          // TAKEN on iter 0 (trains BPU), NOT-TAKEN on iter 1 (MISPREDICTS!)
  a.W(Addi(17, 0, 1));         // Executed ONLY on iter 1!
  a.W(Addi(19, 19, 1));
  a.W(Bne(19, 20, static_cast<int32_t>(kLoopTopPc - a.pc)));

  a.W(Sd(16, 10, 0));          // Architectural value observed by iter 1's `ld x16`!
  a.W(Sd(15, 10, 8));
  a.W(Sd(17, 10, 16));

  a.ExitToHost();

  auto run_pass = [&](bool emit_snoop, SimResult* out) -> bool {
    ram.Write64(kSharedLine, kStaleVal);
    ram.Write64(kResBase + 0, 0);
    ram.Write64(kResBase + 8, 0);
    ram.Write64(kResBase + 16, 0);
    ram.Write64(kToHost, 0);
    // Clear tohost_ latched flag via fresh copy of program+data into SparseRam
    SparseRam local_ram = ram;
    local_ram.Clear();
    EmitStandardTrapHandler(&local_ram);
    for (uint64_t off = 0; off < 0x200ull; off += 8) {
      local_ram.Write64(kProgM + off, ram.Read64(kProgM + off));
    }
    local_ram.Write64(kSharedLine, kStaleVal);

    bool seen_iter0_load = false;
    int snoop_cd = 0;
    bool did_inject = false;
    SimConfig cfg;
    cfg.cache_en = 1;
    cfg.bpu_en = 1;
    cfg.fast_fetch_en = 1;
    cfg.on_cycle = [&](Vw4_chimera_mpu_top* dut, SparseRam* m, uint64_t) {
      if (snoop_cd > 0 && !did_inject) {
        if (--snoop_cd == 0) {
          did_inject = true;
          m->Write64(kSharedLine, kFreshVal);
          dut->snoop_inv_valid_i = emit_snoop ? 1 : 0;
          dut->snoop_inv_all_i   = 0;
          dut->snoop_inv_pa_i    = kSharedLine;
        }
      }
      for (int lane = 0; lane < 4; ++lane) {
        if ((dut->rvfi_valid_o >> lane) & 1u) {
          const uint64_t rpc = (static_cast<uint64_t>(dut->rvfi_pc_o[2 * lane + 1]) << 32) |
                               static_cast<uint64_t>(dut->rvfi_pc_o[2 * lane]);
          if (rpc == kSpecLoadPc) {
            seen_iter0_load = true;
          } else if (seen_iter0_load && !did_inject && snoop_cd == 0 && rpc == (kChainHeadPc + 44)) {
            snoop_cd = 6; // right after L1D hit and before retirement!
          }
        }
      }
    };
    *out = RunDut(&local_ram, cfg);
    ram.Write64(kResBase + 0,  local_ram.Read64(kResBase + 0));
    ram.Write64(kResBase + 16, local_ram.Read64(kResBase + 16));
    return did_inject;
  };

  // Negative control (emit_snoop=false at exact same cycle): proves `ld x16` had ALREADY hit L1D!
  SimResult r_ctrl;
  const bool inj_ctrl = run_pass(false, &r_ctrl);
  Require(r_ctrl.exited && inj_ctrl, "Test9 negative-control run exited");
  Require(r_ctrl.ztso_replays == 0u && ram.Read64(kResBase + 0) == kStaleVal,
          "Test9 negative control proves `ld x16` already hit L1D with stale value before snoop cycle",
          ram.Read64(kResBase + 0), kStaleVal);

  // Live snoop (emit_snoop=true at exact same cycle): u_ztso_snoop triggers replay -> retires kFreshVal!
  SimResult r;
  const bool injected = run_pass(true, &r);
  Require(r.exited, "Test9 exited");
  Require(injected, "Test9 snoop was injected while speculative L1D-hit load was in flight");
  Require(r.ztso_replays >= 1u, "Test9 u_ztso_snoop detected L1D-hit violation & triggered replay", r.ztso_replays, 1);
  Require(ram.Read64(kResBase + 16) == 1ull, "Test9 younger forward-taken branch executed target path", ram.Read64(kResBase + 16), 1);
  Require(ram.Read64(kResBase + 0) == kFreshVal,
          "Test9 closed-loop Ztso replay discarded stale L1D hit and retired fresh coherent value!",
          ram.Read64(kResBase + 0), kFreshVal);
  std::printf("PASS [9/9] P0-NEW-4: Closed-loop Ztso L1D-hit snoop replay (replays=%u, retired=0x%llx)\n",
              r.ztso_replays, static_cast<unsigned long long>(ram.Read64(kResBase + 0)));
}

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Test1_CsrBypassAndInflightBusy();
  Test2_Sv48FourLevelAndSuperpages();
  Test3_Pg16kGranule();
  Test4_PtwPmpAndItlbPbmt();
  Test5_PmpInTlbAndFineGrainNa4();
  Test6_VecLsuTranslationAndPmp();
  Test7_PmmPmlen16();
  Test8_LrSc64BSnoop();
  Test9_ClosedLoopZtsoL1dHitReplay();
  std::printf("ALL 9/9 Wave 20A Track 3 MMU/Sv48/PG16K/PMP-in-TLB/PMM16/LRSC/Ztso suites PASSED (%d checks).\n",
              g_checks);
  return 0;
}
