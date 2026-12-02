// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w4_smt.cpp -- Live 2-Thread Adaptive SMT Product Verification TB
// (`W4-Chimera-MPU-SMT`, `SKU=W4_SMT`, `SMT_THREADS=2`, Wave 16A-3).
//
// Runs real concurrent RV64 machine code on canonical `w4_chimera_mpu_smt_top`
// (`mosaic_smt_core` wrapping two live full-RVA23S64 + H + RVV 1.0 thread
// contexts `u_h0`, `u_h1` under `mosaic_personality_ctrl` and `mosaic_hart_borrow`):
//   1. Verifies elaborated SKU identity & geometry lock:
//        `product_id_o == 0x57344D50`, `product_sku_o == SKU_SMT (2)`,
//        `smt_threads_o == 2`, `geom_sku_match_o == 1`.
//   2. Boots BOTH harts from the unified SMP/SMT reset vector (`0x8000_0000`),
//      proving `mhartid` isolation (`0` vs `1`) and clean dual-thread divergence:
//      - Hart 0 (OS/Hypervisor thread): arithmetic loop + dynamic `mcfg_ztso`
//        toggle (`0->1->0`) + `Zacas amocas.d` on `kH0Scratch` -> frame `0x80004000`
//      - Hart 1 (Container/Worker thread): arithmetic loop + `RV64M mul` +
//        `Zacas amocas.d` on `kH1Scratch` -> frame `0x80004100`
//   3. Exercises live dynamic personality switching (`SCALAR -> SMT -> BORROW -> SMT`,
//      `pers_switch_count_o >= 3`) mid-execution without reset or cross-hart corruption.
//   4. Synchronizes via shared-memory rendezvous (`h1_done` flag), writes `tohost = 1`,
//      and cross-checks every golden word from both harts + 0 traps.
// ============================================================================

#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>

#include "Vw4_chimera_mpu_smt_top.h"
#include "tb_w4_common.h"

namespace {

constexpr uint64_t kH0Entry    = w4_tb::kRamBase + 0x0100ULL;
constexpr uint64_t kH1Entry    = w4_tb::kRamBase + 0x0400ULL;
constexpr uint64_t kH0Frame    = w4_tb::kRamBase + 0x4000ULL;
constexpr uint64_t kH0DoneFlag = w4_tb::kRamBase + 0x4080ULL;
constexpr uint64_t kH0Scratch  = w4_tb::kRamBase + 0x40C0ULL;
constexpr uint64_t kH1Frame    = w4_tb::kRamBase + 0x4100ULL;
constexpr uint64_t kH1DoneFlag = w4_tb::kRamBase + 0x4180ULL;
constexpr uint64_t kH1Scratch  = w4_tb::kRamBase + 0x41C0ULL;

constexpr uint32_t kCrMhartid  = 0xF14u;

constexpr uint64_t kH0CasInit  = 0x1122334455667788ULL;
constexpr uint64_t kH0CasSwap  = 0x8877665544332211ULL;
constexpr uint64_t kH1CasInit  = 0xCAFEBABE00001111ULL;
constexpr uint64_t kH1CasSwap  = 0xDEADBEEF22223333ULL;

void BuildSmtProgram(w4_tb::FlatRam* ram) {
  ram->Reset();
  ram->PutWord64(kH0Scratch, kH0CasInit);
  ram->PutWord64(kH1Scratch, kH1CasInit);

  // Unified SMP/SMT boot trampoline at 0x8000_0000: branch on `mhartid`!
  {
    w4_tb::MiniAsm b(w4_tb::kRamBase);
    // +0x00: csrr t0, mhartid
    b.Csrrs(w4_tb::T0, kCrMhartid, w4_tb::X0);
    // +0x04: bne t0, x0, +24 (-> +0x1C, skipping 4-insn Li32 + 1-insn jalr)
    b.Bne(w4_tb::T0, w4_tb::X0, 24);
    // +0x08..+0x18: Hart 0 jump (Li32=16B + jalr=4B -> ends at +0x1C)
    b.Li32(w4_tb::T1, static_cast<uint32_t>(kH0Entry));
    b.Emit(w4_tb::MiniAsm::I(0, w4_tb::T1, 0, w4_tb::X0, 0x67));
    // +0x1C..+0x2C: Hart 1 jump
    b.Li32(w4_tb::T1, static_cast<uint32_t>(kH1Entry));
    b.Emit(w4_tb::MiniAsm::I(0, w4_tb::T1, 0, w4_tb::X0, 0x67));
    b.LoadIntoRam(ram, false);
  }

  // --- Hart 0 (OS / Hypervisor Thread @ 0x8000_0100) ---
  {
    w4_tb::MiniAsm h0(kH0Entry);
    h0.Li32(w4_tb::S1, static_cast<uint32_t>(kH0Frame));
    // Store mhartid (expected 0)
    h0.Sd(w4_tb::T0, w4_tb::S1, 0x00);

    // Compute sum_{i=1..40} (i * 7 + 3) = 7*(40*41/2) + 40*3 = 5740 + 120 = 5860
    h0.Addi(w4_tb::A0, w4_tb::X0, 1);    // i = 1
    h0.Addi(w4_tb::A1, w4_tb::X0, 41);   // limit = 41
    h0.Addi(w4_tb::A2, w4_tb::X0, 0);    // acc = 0
    h0.Addi(w4_tb::A3, w4_tb::X0, 7);    // mul factor = 7
    const uint64_t loop_pc = h0.CurPc();
    h0.Mul(w4_tb::T1, w4_tb::A0, w4_tb::A3);
    h0.Addi(w4_tb::T1, w4_tb::T1, 3);
    h0.Add(w4_tb::A2, w4_tb::A2, w4_tb::T1);
    h0.Addi(w4_tb::A0, w4_tb::A0, 1);
    h0.Bne(w4_tb::A0, w4_tb::A1, static_cast<int32_t>(loop_pc - h0.CurPc()));
    h0.Sd(w4_tb::A2, w4_tb::S1, 0x08);

    // Dynamic Ztso CSR toggle on Hart 0 (`0 -> 1 -> 0`)
    h0.Addi(w4_tb::T1, w4_tb::X0, 1);
    h0.Csrrw(w4_tb::X0, w4_tb::kCrMcfgZtso, w4_tb::T1);
    h0.Csrrs(w4_tb::T2, w4_tb::kCrMcfgZtso, w4_tb::X0);
    h0.Sd(w4_tb::T2, w4_tb::S1, 0x10);
    h0.Csrrw(w4_tb::X0, w4_tb::kCrMcfgZtso, w4_tb::X0);
    h0.Csrrs(w4_tb::T2, w4_tb::kCrMcfgZtso, w4_tb::X0);
    h0.Sd(w4_tb::T2, w4_tb::S1, 0x18);

    // Zacas amocas.d on Hart 0 scratch
    h0.Li32(w4_tb::A0, static_cast<uint32_t>(kH0Scratch));
    h0.Li64(w4_tb::A1, kH0CasInit, w4_tb::T6);
    h0.Li64(w4_tb::A2, kH0CasSwap, w4_tb::T6);
    h0.Amocas(w4_tb::F3_D, 1, 1, w4_tb::A1, w4_tb::A2, w4_tb::A0);
    h0.Sd(w4_tb::A1, w4_tb::S1, 0x20);

    // Mark Hart 0 done and rendezvous with Hart 1
    h0.Fence();
    h0.Li32(w4_tb::T3, static_cast<uint32_t>(kH0DoneFlag));
    h0.Addi(w4_tb::T4, w4_tb::X0, 1);
    h0.Sd(w4_tb::T4, w4_tb::T3, 0);
    h0.Fence();

    // Spin until Hart 1 writes kH1DoneFlag == 1
    h0.Li32(w4_tb::T3, static_cast<uint32_t>(kH1DoneFlag));
    const uint64_t wait_pc = h0.CurPc();
    h0.Ld(w4_tb::T4, w4_tb::T3, 0);
    h0.Beq(w4_tb::T4, w4_tb::X0, static_cast<int32_t>(wait_pc - h0.CurPc()));

    // Signal tohost = 1
    h0.Fence();
    h0.FenceI();
    h0.Li32(w4_tb::T0, static_cast<uint32_t>(w4_tb::kToHost));
    h0.Addi(w4_tb::T1, w4_tb::X0, 1);
    h0.Sd(w4_tb::T1, w4_tb::T0, 0);
    h0.Fence();
    h0.FenceI();
    h0.JalSelf();
    h0.LoadIntoRam(ram, false);
  }

  // --- Hart 1 (Container / Worker Thread @ 0x8000_0400) ---
  {
    w4_tb::MiniAsm h1(kH1Entry);
    h1.Li32(w4_tb::S1, static_cast<uint32_t>(kH1Frame));
    // Store mhartid (expected 1)
    h1.Sd(w4_tb::T0, w4_tb::S1, 0x00);

    // Compute sum_{i=1..48} (i * 11 + 5) = 11*(48*49/2) + 48*5 = 12936 + 240 = 13176
    h1.Addi(w4_tb::A0, w4_tb::X0, 1);    // i = 1
    h1.Addi(w4_tb::A1, w4_tb::X0, 49);   // limit = 49
    h1.Addi(w4_tb::A2, w4_tb::X0, 0);    // acc = 0
    h1.Addi(w4_tb::A3, w4_tb::X0, 11);   // mul factor = 11
    const uint64_t loop_pc = h1.CurPc();
    h1.Mul(w4_tb::T1, w4_tb::A0, w4_tb::A3);
    h1.Addi(w4_tb::T1, w4_tb::T1, 5);
    h1.Add(w4_tb::A2, w4_tb::A2, w4_tb::T1);
    h1.Addi(w4_tb::A0, w4_tb::A0, 1);
    h1.Bne(w4_tb::A0, w4_tb::A1, static_cast<int32_t>(loop_pc - h1.CurPc()));
    h1.Sd(w4_tb::A2, w4_tb::S1, 0x08);

    // Zba + Zbb bitmanip verification on Hart 1: (13176 << 2) + 0x55 = 52789
    h1.Addi(w4_tb::T2, w4_tb::X0, 0x55);
    h1.Sh2add(w4_tb::T3, w4_tb::A2, w4_tb::T2);
    h1.Sd(w4_tb::T3, w4_tb::S1, 0x10);

    // Zacas amocas.d on Hart 1 disjoint scratch
    h1.Li32(w4_tb::A0, static_cast<uint32_t>(kH1Scratch));
    h1.Li64(w4_tb::A1, kH1CasInit, w4_tb::T6);
    h1.Li64(w4_tb::A2, kH1CasSwap, w4_tb::T6);
    h1.Amocas(w4_tb::F3_D, 1, 1, w4_tb::A1, w4_tb::A2, w4_tb::A0);
    h1.Sd(w4_tb::A1, w4_tb::S1, 0x18);

    // Mark Hart 1 done and park cleanly
    h1.Fence();
    h1.Li32(w4_tb::T3, static_cast<uint32_t>(kH1DoneFlag));
    h1.Addi(w4_tb::T4, w4_tb::X0, 1);
    h1.Sd(w4_tb::T4, w4_tb::T3, 0);
    h1.Fence();
    h1.JalSelf();
    h1.LoadIntoRam(ram, false);
  }
}

struct HartMemPort {
  bool im_pend = false;
  uint64_t im_rdata = 0;
  uint8_t im_id = 0, im_ep = 0, im_len = 4;

  bool dm_pend = false;
  uint64_t dm_rdata = 0;
  bool dm_fault = false;
};

void HandleImem(w4_tb::FlatRam& ram, HartMemPort* p,
                bool req_fire, uint64_t addr, uint8_t id, uint8_t ep,
                bool rsp_fire) {
  if (rsp_fire) p->im_pend = false;
  if (req_fire) {
    bool f0 = false, f1 = false;
    uint64_t word = ram.Read64Aligned(addr & ~7ULL, &f0);
    uint64_t shifted = word >> ((addr & 7ULL) * 8ULL);
    if ((addr & 7ULL) == 6ULL && ((shifted & 3ULL) == 3ULL)) {
      uint64_t hi = ram.Read64Aligned((addr & ~7ULL) + 8ULL, &f1);
      shifted = (shifted & 0xFFFFULL) | ((hi & 0xFFFFULL) << 16);
    }
    p->im_rdata = shifted;
    p->im_len   = ((shifted & 3ULL) == 3ULL) ? 4 : 2;
    p->im_id    = id;
    p->im_ep    = ep;
    p->im_pend  = true;
  }
}

void HandleDmem(w4_tb::FlatRam& ram, HartMemPort* p,
                bool req_fire, bool we, uint64_t addr, uint8_t strb, uint64_t wdat,
                bool rsp_fire) {
  if (rsp_fire) p->dm_pend = false;
  if (req_fire) {
    const uint64_t aligned = addr & ~7ULL;
    bool f = false;
    const uint64_t oldv = ram.Read64Aligned(aligned, &f);
    if (we) {
      const bool okw = ram.Write64Strobe(aligned, wdat, strb);
      p->dm_rdata = oldv;
      p->dm_fault = !okw;
    } else {
      p->dm_rdata = oldv >> ((addr & 7ULL) * 8ULL);
      p->dm_fault = f;
    }
    p->dm_pend = true;
  }
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  w4_tb::FlatRam ram;
  BuildSmtProgram(&ram);

  auto dut = std::make_unique<Vw4_chimera_mpu_smt_top>();
  dut->clk_i = 0;
  dut->rst_ni = 0;
  dut->hart_en_i = 0b11;
  dut->cache_en_i = 0;
  dut->fab_dyn_i = 0;
  dut->fe_bpu_en_i = 1;
  dut->fe_fast_fetch_en_i = 1;
  dut->adaptive_enable_i = 0;
  dut->explicit_mode_i = 1;  // PERS_SMT
  dut->eval();

  bool ok = true;
  if (dut->product_id_o != 0x57344D50u || dut->product_sku_o != 2u ||
      dut->smt_threads_o != 2u || dut->geom_sku_match_o != 1u) {
    std::fprintf(stderr,
                 "FAIL [w4_smt/geom]: id=0x%08x sku=%u threads=%u match=%u\n",
                 dut->product_id_o, dut->product_sku_o,
                 dut->smt_threads_o, dut->geom_sku_match_o);
    return 1;
  }

  HartMemPort p0, p1;
  uint64_t cyc = 0;
  bool done = false;
  bool saw_smt_mode = false;
  bool saw_borrow_mode = false;
  bool saw_concurrent_commits = false;
  uint32_t prev_h0_c = 0, prev_h1_c = 0;

  for (; cyc < 100000; ++cyc) {
    dut->rst_ni = (cyc >= 6) ? 1 : 0;
    dut->hart_en_i = 0b11;
    dut->cache_en_i = 0;
    dut->fe_bpu_en_i = 1;
    dut->fe_fast_fetch_en_i = 1;
    dut->adaptive_enable_i = 0;
    // Exercise dynamic personality switch mid-flight: SCALAR(reset)->SMT->BORROW->SMT!
    if (cyc >= 260 && cyc < 360) {
      dut->explicit_mode_i = 2;  // PERS_BORROW
    } else {
      dut->explicit_mode_i = 1;  // PERS_SMT
    }

    dut->h0_imem_req_ready_i = !p0.im_pend;
    dut->h0_imem_rsp_valid_i = p0.im_pend ? 1 : 0;
    dut->h0_imem_rsp_rdata_i = p0.im_rdata;
    dut->h0_imem_rsp_fault_i = 0;
    dut->h0_imem_rsp_id_i    = p0.im_id;
    dut->h0_imem_rsp_epoch_i = p0.im_ep;
    dut->h0_imem_rsp_len_i   = p0.im_len;

    dut->h0_dmem_req_ready_i = !p0.dm_pend;
    dut->h0_dmem_rsp_valid_i = p0.dm_pend ? 1 : 0;
    dut->h0_dmem_rsp_rdata_i = p0.dm_rdata;
    dut->h0_dmem_rsp_fault_i = p0.dm_fault ? 1 : 0;

    dut->h1_imem_req_ready_i = !p1.im_pend;
    dut->h1_imem_rsp_valid_i = p1.im_pend ? 1 : 0;
    dut->h1_imem_rsp_rdata_i = p1.im_rdata;
    dut->h1_imem_rsp_fault_i = 0;
    dut->h1_imem_rsp_id_i    = p1.im_id;
    dut->h1_imem_rsp_epoch_i = p1.im_ep;
    dut->h1_imem_rsp_len_i   = p1.im_len;

    dut->h1_dmem_req_ready_i = !p1.dm_pend;
    dut->h1_dmem_rsp_valid_i = p1.dm_pend ? 1 : 0;
    dut->h1_dmem_rsp_rdata_i = p1.dm_rdata;
    dut->h1_dmem_rsp_fault_i = p1.dm_fault ? 1 : 0;

    dut->clk_i = 0; dut->eval();

    const bool h0_irsp = p0.im_pend && dut->h0_imem_rsp_ready_o;
    const bool h0_ireq = (!p0.im_pend) && dut->h0_imem_req_valid_o;
    const uint64_t h0_iaddr = dut->h0_imem_req_addr_o;
    const uint8_t  h0_iid   = dut->h0_imem_req_id_o;
    const uint8_t  h0_iep   = dut->h0_imem_req_epoch_o;

    const bool h0_drsp = p0.dm_pend && dut->h0_dmem_rsp_ready_o;
    const bool h0_dreq = (!p0.dm_pend) && dut->h0_dmem_req_valid_o;
    const bool h0_dwe  = dut->h0_dmem_req_we_o;
    const uint64_t h0_daddr = dut->h0_dmem_req_addr_o;
    const uint8_t  h0_dstrb = dut->h0_dmem_req_wstrb_o;
    const uint64_t h0_dwdat = dut->h0_dmem_req_wdata_o;

    const bool h1_irsp = p1.im_pend && dut->h1_imem_rsp_ready_o;
    const bool h1_ireq = (!p1.im_pend) && dut->h1_imem_req_valid_o;
    const uint64_t h1_iaddr = dut->h1_imem_req_addr_o;
    const uint8_t  h1_iid   = dut->h1_imem_req_id_o;
    const uint8_t  h1_iep   = dut->h1_imem_req_epoch_o;

    const bool h1_drsp = p1.dm_pend && dut->h1_dmem_rsp_ready_o;
    const bool h1_dreq = (!p1.dm_pend) && dut->h1_dmem_req_valid_o;
    const bool h1_dwe  = dut->h1_dmem_req_we_o;
    const uint64_t h1_daddr = dut->h1_dmem_req_addr_o;
    const uint8_t  h1_dstrb = dut->h1_dmem_req_wstrb_o;
    const uint64_t h1_dwdat = dut->h1_dmem_req_wdata_o;

    dut->clk_i = 1; dut->eval();

    if (cyc >= 6) {
      if (dut->h0_trap_valid_o || dut->h1_trap_valid_o) {
        std::fprintf(stderr,
                     "FAIL [w4_smt]: UNEXPECTED TRAP cyc=%llu h0_trap=%u(pc=0x%llx) h1_trap=%u(pc=0x%llx)\n",
                     static_cast<unsigned long long>(cyc),
                     dut->h0_trap_valid_o, static_cast<unsigned long long>(dut->h0_arch_pc_o),
                     dut->h1_trap_valid_o, static_cast<unsigned long long>(dut->h1_arch_pc_o));
        return 1;
      }
      if (dut->pers_active_mode_o == 1u) saw_smt_mode = true;
      if (dut->pers_active_mode_o == 2u) saw_borrow_mode = true;
      if ((dut->h0_commit_ctr_o > prev_h0_c) && (dut->h1_commit_ctr_o > prev_h1_c)) {
        saw_concurrent_commits = true;
      }
      prev_h0_c = dut->h0_commit_ctr_o;
      prev_h1_c = dut->h1_commit_ctr_o;

      HandleImem(ram, &p0, h0_ireq, h0_iaddr, h0_iid, h0_iep, h0_irsp);
      HandleDmem(ram, &p0, h0_dreq, h0_dwe, h0_daddr, h0_dstrb, h0_dwdat, h0_drsp);
      HandleImem(ram, &p1, h1_ireq, h1_iaddr, h1_iid, h1_iep, h1_irsp);
      HandleDmem(ram, &p1, h1_dreq, h1_dwe, h1_daddr, h1_dstrb, h1_dwdat, h1_drsp);

      // Wait until both tohost==1 AND dynamic SMT->BORROW->SMT sequence has completed!
      if (ram.tohost_written() && ram.tohost_val() == 1ULL && cyc >= 420) {
        done = true;
        break;
      }
    }
  }

  if (!done) {
    std::fprintf(stderr,
                 "FAIL [w4_smt]: timeout at cyc=%llu h0_c=%u(pc=0x%llx) h1_c=%u(pc=0x%llx) mode=%u sw=%u\n",
                 static_cast<unsigned long long>(cyc),
                 dut->h0_commit_ctr_o, static_cast<unsigned long long>(dut->h0_arch_pc_o),
                 dut->h1_commit_ctr_o, static_cast<unsigned long long>(dut->h1_arch_pc_o),
                 dut->pers_active_mode_o, dut->pers_switch_count_o);
    return 1;
  }

  ok &= w4_tb::CheckEq64("h0_mhartid",   ram.GetWord64(kH0Frame + 0x00), 0ULL);
  ok &= w4_tb::CheckEq64("h0_sum",       ram.GetWord64(kH0Frame + 0x08), 5860ULL);
  ok &= w4_tb::CheckEq64("h0_ztso_on",   ram.GetWord64(kH0Frame + 0x10), 1ULL);
  ok &= w4_tb::CheckEq64("h0_ztso_off",  ram.GetWord64(kH0Frame + 0x18), 0ULL);
  ok &= w4_tb::CheckEq64("h0_amocas_rd", ram.GetWord64(kH0Frame + 0x20), kH0CasInit);
  ok &= w4_tb::CheckEq64("h0_amocas_wr", ram.GetWord64(kH0Scratch),      kH0CasSwap);

  ok &= w4_tb::CheckEq64("h1_mhartid",   ram.GetWord64(kH1Frame + 0x00), 1ULL);
  ok &= w4_tb::CheckEq64("h1_sum",       ram.GetWord64(kH1Frame + 0x08), 13176ULL);
  ok &= w4_tb::CheckEq64("h1_sh2add",    ram.GetWord64(kH1Frame + 0x10), 52789ULL);
  ok &= w4_tb::CheckEq64("h1_amocas_rd", ram.GetWord64(kH1Frame + 0x18), kH1CasInit);
  ok &= w4_tb::CheckEq64("h1_amocas_wr", ram.GetWord64(kH1Scratch),      kH1CasSwap);

  if (!saw_smt_mode || !saw_borrow_mode || dut->pers_switch_count_o < 3u) {
    std::fprintf(stderr, "FAIL [w4_smt/pers]: smt=%d borrow=%d switches=%u\n",
                 saw_smt_mode ? 1 : 0, saw_borrow_mode ? 1 : 0, dut->pers_switch_count_o);
    ok = false;
  }
  if (!saw_concurrent_commits) {
    std::fprintf(stderr, "FAIL [w4_smt]: did not observe same-cycle concurrent H0+H1 commits\n");
    ok = false;
  }

  std::printf(
      "%s [w4_chimera_mpu_smt_top]: SKU=%s threads=%u cycles=%llu h0_commits=%u h1_commits=%u "
      "agg_commits=%u pers_switches=%u concurrent_h0_h1=1 traps=0\n",
      ok ? "PASS" : "FAIL",
      w4_sku_expected::kSkuName, dut->smt_threads_o,
      static_cast<unsigned long long>(cyc),
      dut->h0_commit_ctr_o, dut->h1_commit_ctr_o,
      dut->h0_commit_ctr_o + dut->h1_commit_ctr_o,
      dut->pers_switch_count_o);
  return ok ? 0 : 1;
}
