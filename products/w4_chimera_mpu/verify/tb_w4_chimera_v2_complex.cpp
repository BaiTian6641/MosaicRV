// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w4_chimera_v2_complex.cpp -- Live RV64-Host + Chimera v2 Complex E2E TB
// (`w4_chimera_v2_complex_top`, Wave 16A-2).
//
// Runs real RV64 machine code on canonical 4-wide `W4-Chimera-MPU` (`u_w4_core`)
// communicating via 64-bit MMIO (`0x0200_0800`) with live `mosaic_chimera_v2_fe`:
//   1. Verifies native RVA23 boot (`mode_key==0`: native_bypass==1, ztso==0)
//   2. Host RV64 firmware dynamically stages/validates/activates/enters
//      `dbt_tso_assist_v1` pack (R01: zero hardcoded opcodes in RTL!)
//   3. Verifies dynamic per-pack Ztso coupling (`fe_ztso_en==1 && core_ztso_en==1`)
//   4. Dispatches DBT `add_f` (`wr_aux6=1`) twice -> verifies warm Chimera-DuC hit
//   5. Host RV64 executes real `sd` store to guest code page `0x8002_0000` ->
//      verifies coherent SMC snoop (`coh_wr -> coh_inv`) increments `duc_inv_ctr`
//   6. Dispatches DBT 32-bit wrap-around OOB store (`0xFFFFFFF8 + 16`) ->
//      verifies hardware 66-bit Bounds Guard traps (`code=24`, `oob_trap_ctr>=1`)
//   7. Leaves Chimera & returns to `mode_key==0` -> verifies `ztso_en==0` restored!
// ============================================================================

#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <vector>

#include "Vw4_chimera_v2_complex_top.h"
#include "tb_w4_common.h"
#include "os_packs_data.h"

namespace {

constexpr uint64_t kMmioBase     = 0x0000000002000800ULL;
constexpr uint64_t kGuestCodePa  = 0x0000000080020000ULL;
constexpr uint64_t kDataTblBase  = 0x0000000080018000ULL;
constexpr uint64_t kOutBase      = 0x0000000080019000ULL;

void BuildComplexTestImage(w4_tb::FlatRam* ram) {
  ram->Reset();

  std::vector<uint64_t> tbl;
  auto AddConst = [&](uint64_t v) -> int32_t {
    const int32_t idx = static_cast<int32_t>(tbl.size());
    tbl.push_back(v);
    return idx;
  };

  os_packs_data::LutEntry lut_addf{}, lut_st64{};
  bool found_addf = false, found_st64 = false;
  for (const auto& e : os_packs_data::dbt_pack::GetLutEntries()) {
    if (e.idx == 0x10) { lut_addf = e; found_addf = true; }
    if (e.idx == 0x26) { lut_st64 = e; found_st64 = true; }
  }
  if (!found_addf || !found_st64) {
    std::fprintf(stderr, "INTERNAL ERROR: missing dbt LUT entries\n");
    std::exit(1);
  }
  const uint8_t tid_addf = static_cast<uint8_t>(lut_addf.sw2 & 0xFFu);
  const uint8_t tid_st64 = static_cast<uint8_t>(lut_st64.sw2 & 0xFFu);
  uint64_t tpl_addf_w = 0, tpl_st64_w = 0;
  for (const auto& t : os_packs_data::dbt_pack::GetTplEntries()) {
    if (t.idx == tid_addf) tpl_addf_w = t.word;
    if (t.idx == tid_st64) tpl_st64_w = t.word;
  }

  // 8-byte DBT instructions:
  //   1. dbt_add_f (opc=0x10, rd=8, rs1=9, rs2=10, imm=0)
  const uint64_t insn_add_f = 0x10ULL | (8ULL << 8) | (9ULL << 16) | (10ULL << 24);
  //   2. dbt_tso_st64 (opc=0x26, rd=0, rs1=0, rs2=8, off=16)
  const uint64_t insn_st64  = 0x26ULL | (8ULL << 24) | (16ULL << 32);

  const int32_t c_sw0       = AddConst(os_packs_data::dbt_pack::kManifestSw0);
  const int32_t c_sw1       = AddConst(os_packs_data::dbt_pack::kManifestSw1);
  const int32_t c_sw2       = AddConst(os_packs_data::dbt_pack::kManifestSw2);
  const int32_t c_sw3       = AddConst(os_packs_data::dbt_pack::kManifestSw3);
  const int32_t c_lut_ctrl  = AddConst(os_packs_data::dbt_pack::kLutCtrlWord);
  const int32_t c_addf_sw0  = AddConst(lut_addf.sw0);
  const int32_t c_addf_sw1  = AddConst(lut_addf.sw1);
  const int32_t c_addf_sw2  = AddConst(lut_addf.sw2);
  const int32_t c_st64_sw0  = AddConst(lut_st64.sw0);
  const int32_t c_st64_sw1  = AddConst(lut_st64.sw1);
  const int32_t c_st64_sw2  = AddConst(lut_st64.sw2);
  const int32_t c_pvm0      = AddConst(os_packs_data::dbt_pack::GetParseVmProg()[0]);
  const int32_t c_tpl_addf  = AddConst(tpl_addf_w);
  const int32_t c_tpl_st64  = AddConst(tpl_st64_w);
  const int32_t c_guest_pc  = AddConst(kGuestCodePa);
  const int32_t c_insn_addf = AddConst(insn_add_f);
  const int32_t c_insn_st64 = AddConst(insn_st64);
  const int32_t c_oob_addr  = AddConst(0x00000000FFFFFFF8ULL);
  const uint64_t fetch_go_w = 8ULL | (1ULL << 5) | (1ULL << 6) | ((kGuestCodePa >> 12) << 7);
  const int32_t c_fetch_go  = AddConst(fetch_go_w);
  const int32_t c_sbx_base  = AddConst(0x0000000080030000ULL);
  const int32_t c_smc_val   = AddConst(0xCAFEBABE12345678ULL);

  for (size_t i = 0; i < tbl.size(); ++i) {
    ram->PutWord64(kDataTblBase + 8ULL * i, tbl[i]);
  }

  w4_tb::MiniAsm a(w4_tb::kRamBase);
  auto EmitDelay = [&](int n) { for (int i = 0; i < n; ++i) a.Nop(); };
  auto LdTbl     = [&](uint32_t rd, int32_t slot) { a.Ld(rd, w4_tb::S1, slot * 8); };
  auto MmioWr    = [&](int32_t off, uint32_t rs2) { a.Sd(rs2, w4_tb::S0, off); };
  auto MmioRd    = [&](uint32_t rd, int32_t off)  { a.Ld(rd, w4_tb::S0, off); };
  auto EmitCfg   = [&](uint8_t op, uint16_t idx, uint8_t sw, int32_t data_slot) {
    const uint32_t ctrl = (op & 7u) | ((idx & 0x3FFu) << 3) | ((sw & 7u) << 13);
    a.Li32(w4_tb::T1, ctrl);
    MmioWr(0x10, w4_tb::T1);
    LdTbl(w4_tb::T2, data_slot);
    MmioWr(0x18, w4_tb::T2);
  };

  // S0 = MMIO base, S1 = constant table, A0 = output frame
  a.Li32(w4_tb::S0, static_cast<uint32_t>(kMmioBase));
  a.Li32(w4_tb::S1, static_cast<uint32_t>(kDataTblBase));
  a.Li32(w4_tb::A0, static_cast<uint32_t>(kOutBase));

  // 1. Sample initial native RVA23 STATUS (mode_key==0 -> native_bypass=1, ztso=0)
  MmioRd(w4_tb::T0, 0x08);
  a.Sd(w4_tb::T0, w4_tb::A0, 0x00);

  // 2. Host RV64 loads `dbt_tso_assist_v1` pack via MMIO (STAGE->CFG->VALIDATE->ACTIVATE->ENTER)
  a.Addi(w4_tb::T0, w4_tb::X0, os_packs_data::dbt_pack::kModeVal);
  MmioWr(0x20, w4_tb::T0);

  a.Addi(w4_tb::T0, w4_tb::X0, 1);  // XCMD_STAGE
  MmioWr(0x00, w4_tb::T0);
  EmitCfg(3, 0, 0, c_sw0);
  EmitCfg(3, 0, 1, c_sw1);
  EmitCfg(3, 0, 2, c_sw2);
  EmitCfg(3, 0, 3, c_sw3);
  EmitCfg(5, 0, 0, c_lut_ctrl);
  EmitCfg(4, lut_addf.idx, 0, c_addf_sw0);
  EmitCfg(4, lut_addf.idx, 1, c_addf_sw1);
  EmitCfg(4, lut_addf.idx, 2, c_addf_sw2);
  EmitCfg(4, lut_st64.idx, 0, c_st64_sw0);
  EmitCfg(4, lut_st64.idx, 1, c_st64_sw1);
  EmitCfg(4, lut_st64.idx, 2, c_st64_sw2);
  EmitCfg(1, 0, 0, c_pvm0);
  EmitCfg(2, tid_addf, 0, c_tpl_addf);
  EmitCfg(2, tid_st64, 0, c_tpl_st64);

  a.Addi(w4_tb::T0, w4_tb::X0, 2);  // XCMD_VALIDATE
  MmioWr(0x00, w4_tb::T0);
  a.Addi(w4_tb::T0, w4_tb::X0, 3);  // XCMD_ACTIVATE
  MmioWr(0x00, w4_tb::T0);
  EmitDelay(12);
  a.Addi(w4_tb::T0, w4_tb::X0, 4);  // XCMD_ENTER
  MmioWr(0x00, w4_tb::T0);
  EmitDelay(4);

  // Configure 64-byte sandbox at 0x8003_0000
  LdTbl(w4_tb::T0, c_sbx_base);
  MmioWr(0x28, w4_tb::T0);
  a.Addi(w4_tb::T0, w4_tb::X0, 64);
  MmioWr(0x30, w4_tb::T0);

  // Sample active pack hash + STATUS (verify fe_ztso_en==1 && core_ztso_en==1!)
  MmioRd(w4_tb::T0, 0x00);
  a.Sd(w4_tb::T0, w4_tb::A0, 0x08);
  MmioRd(w4_tb::T0, 0x08);
  a.Sd(w4_tb::T0, w4_tb::A0, 0x10);

  // 3. Dispatch `dbt_add_f` TWICE at guest_pc = kGuestCodePa (cold refill -> warm DuC hit!)
  LdTbl(w4_tb::T0, c_guest_pc);
  MmioWr(0x38, w4_tb::T0);
  LdTbl(w4_tb::T0, c_insn_addf);
  MmioWr(0x40, w4_tb::T0);
  MmioWr(0x48, w4_tb::X0);
  MmioWr(0x50, w4_tb::X0);
  LdTbl(w4_tb::T0, c_fetch_go);
  MmioWr(0x58, w4_tb::T0);  // cold dispatch #1
  a.Fence();
  EmitDelay(48);
  MmioRd(w4_tb::T0, 0x60);
  a.Sd(w4_tb::T0, w4_tb::A0, 0x18);

  LdTbl(w4_tb::T0, c_fetch_go);
  MmioWr(0x58, w4_tb::T0);  // warm dispatch #2 -> Chimera-DuC HIT!
  a.Fence();
  EmitDelay(48);
  MmioRd(w4_tb::T0, 0x70);
  a.Sd(w4_tb::T0, w4_tb::A0, 0x20);

  // 4. Coherent SMC test: host RV64 writes directly to guest code page kGuestCodePa!
  LdTbl(w4_tb::A1, c_guest_pc);
  LdTbl(w4_tb::A2, c_smc_val);
  a.Sd(w4_tb::A2, w4_tb::A1, 0);
  a.Fence();
  EmitDelay(24);
  MmioRd(w4_tb::T0, 0x70);
  a.Sd(w4_tb::T0, w4_tb::A0, 0x28);

  // 5. Intentional 32-bit wrap-around OOB guest store (`0xFFFFFFF8 + 16` -> 66-bit OOB trap!)
  LdTbl(w4_tb::T0, c_guest_pc);
  a.Addi(w4_tb::T0, w4_tb::T0, 8);
  MmioWr(0x38, w4_tb::T0);
  LdTbl(w4_tb::T0, c_insn_st64);
  MmioWr(0x40, w4_tb::T0);
  LdTbl(w4_tb::T0, c_oob_addr);
  MmioWr(0x50, w4_tb::T0);
  LdTbl(w4_tb::T0, c_fetch_go);
  MmioWr(0x58, w4_tb::T0);
  a.Fence();
  EmitDelay(48);
  MmioRd(w4_tb::T0, 0x08);
  a.Sd(w4_tb::T0, w4_tb::A0, 0x30);
  MmioRd(w4_tb::T0, 0x78);
  a.Sd(w4_tb::T0, w4_tb::A0, 0x38);

  // 6. Leave Chimera and return to mode_key == 0 Native RVA23 (ztso_en drops back to 0!)
  a.Addi(w4_tb::T0, w4_tb::X0, 5);  // XCMD_LEAVE
  MmioWr(0x00, w4_tb::T0);
  a.Addi(w4_tb::T0, w4_tb::X0, 0x100);  // mode_key=0 + flush=1
  MmioWr(0x20, w4_tb::T0);
  EmitDelay(6);
  MmioRd(w4_tb::T0, 0x08);
  a.Sd(w4_tb::T0, w4_tb::A0, 0x40);

  // Signal tohost = 1
  a.Fence();
  a.FenceI();
  a.Li32(w4_tb::A3, static_cast<uint32_t>(w4_tb::kToHost));
  a.Addi(w4_tb::A4, w4_tb::X0, 1);
  a.Sd(w4_tb::A4, w4_tb::A3, 0);
  a.Fence();
  a.FenceI();
  a.JalSelf();

  a.LoadIntoRam(ram);
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  w4_tb::FlatRam ram;
  BuildComplexTestImage(&ram);

  auto dut = std::make_unique<Vw4_chimera_v2_complex_top>();
  dut->clk_i = 0;
  dut->rst_ni = 0;
  dut->cache_en_i = 0;
  dut->fab_dyn_i = 0;
  dut->fab_sched_mode_i = 0;
  dut->fe_bpu_en_i = 1;
  dut->fe_fast_fetch_en_i = 1;
  dut->ztso_force_en_i = 0;
  dut->imem_req_ready_i = 1;
  dut->imem_rsp_valid_i = 0;
  dut->imem_rsp_rdata_i = 0;
  dut->imem_rsp_fault_i = 0;
  dut->imem_rsp_id_i = 0;
  dut->imem_rsp_epoch_i = 0;
  dut->imem_rsp_len_i = 4;
  dut->dmem_req_ready_i = 1;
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

  bool im_pend = false;
  uint64_t im_rdata = 0;
  uint8_t im_id = 0, im_ep = 0, im_len = 4;

  bool dm_pend = false;
  uint64_t dm_rdata = 0;
  bool dm_fault = false;

  uint64_t cyc = 0;
  bool done = false;
  for (; cyc < 50000; ++cyc) {
    dut->rst_ni = (cyc >= 6) ? 1 : 0;
    dut->cache_en_i = 0;
    dut->fe_bpu_en_i = 1;
    dut->fe_fast_fetch_en_i = 1;
    dut->mtime_i = cyc;
    dut->imem_req_ready_i = !im_pend;
    dut->imem_rsp_valid_i = im_pend ? 1 : 0;
    dut->imem_rsp_rdata_i = im_rdata;
    dut->imem_rsp_fault_i = 0;
    dut->imem_rsp_id_i    = im_id;
    dut->imem_rsp_epoch_i = im_ep;
    dut->imem_rsp_len_i   = im_len;

    dut->dmem_req_ready_i = !dm_pend;
    dut->dmem_rsp_valid_i = dm_pend ? 1 : 0;
    dut->dmem_rsp_rdata_i = dm_rdata;
    dut->dmem_rsp_fault_i = dm_fault ? 1 : 0;

    dut->clk_i = 0; dut->eval();

    const bool im_rsp_fire = im_pend && dut->imem_rsp_ready_o;
    const bool im_req_fire = (!im_pend) && dut->imem_req_valid_o;
    const uint64_t im_addr = dut->imem_req_addr_o;
    const uint8_t  im_req_id = dut->imem_req_id_o;
    const uint8_t  im_req_ep = dut->imem_req_epoch_o;

    const bool dm_rsp_fire = dm_pend && dut->dmem_rsp_ready_o;
    const bool dm_req_fire = (!dm_pend) && dut->dmem_req_valid_o;
    const bool dm_we       = dut->dmem_req_we_o;
    const uint64_t dm_addr = dut->dmem_req_addr_o;
    const uint8_t  dm_strb = dut->dmem_req_wstrb_o;
    const uint64_t dm_wdat = dut->dmem_req_wdata_o;

    dut->clk_i = 1; dut->eval();

    if (cyc >= 6) {
      if (dut->trap_valid_o) {
        std::fprintf(stderr, "FAIL [complex]: UNEXPECTED HOST TRAP cyc=%llu cause=0x%llx epc=0x%llx\n",
                     static_cast<unsigned long long>(cyc),
                     static_cast<unsigned long long>(dut->trap_cause_o),
                     static_cast<unsigned long long>(dut->trap_epc_o));
        return 1;
      }
      if (im_rsp_fire) im_pend = false;
      if (im_req_fire) {
        bool f0 = false, f1 = false;
        uint64_t word = ram.Read64Aligned(im_addr & ~7ULL, &f0);
        uint64_t shifted = word >> ((im_addr & 7ULL) * 8ULL);
        if ((im_addr & 7ULL) == 6ULL && ((shifted & 3ULL) == 3ULL)) {
          uint64_t hi = ram.Read64Aligned((im_addr & ~7ULL) + 8ULL, &f1);
          shifted = (shifted & 0xFFFFULL) | ((hi & 0xFFFFULL) << 16);
        }
        im_rdata = shifted;
        im_len   = ((shifted & 3ULL) == 3ULL) ? 4 : 2;
        im_id    = im_req_id;
        im_ep    = im_req_ep;
        im_pend  = true;
      }
      if (dm_rsp_fire) dm_pend = false;
      if (dm_req_fire) {
        const uint64_t aligned = dm_addr & ~7ULL;
        bool f = false;
        const uint64_t oldv = ram.Read64Aligned(aligned, &f);
        if (dm_we) {
          const bool okw = ram.Write64Strobe(aligned, dm_wdat, dm_strb);
          dm_rdata = oldv;
          dm_fault = !okw;
        } else {
          dm_rdata = oldv >> ((dm_addr & 7ULL) * 8ULL);
          dm_fault = f;
        }
        dm_pend = true;
      }
      if (ram.tohost_written() && ram.tohost_val() == 1ULL) {
        done = true;
        break;
      }
    }
  }

  if (!done) {
    std::fprintf(stderr, "FAIL [complex]: timeout at cyc=%llu commits=%u\n",
                 static_cast<unsigned long long>(cyc), dut->commit_ctr_o);
    return 1;
  }

  const uint64_t st_init   = ram.GetWord64(kOutBase + 0x00);
  const uint64_t pack_hash = ram.GetWord64(kOutBase + 0x08);
  const uint64_t st_enter  = ram.GetWord64(kOutBase + 0x10);
  const uint64_t meta0     = ram.GetWord64(kOutBase + 0x18);
  const uint64_t duc_pre   = ram.GetWord64(kOutBase + 0x20);
  const uint64_t duc_post  = ram.GetWord64(kOutBase + 0x28);
  const uint64_t st_oob    = ram.GetWord64(kOutBase + 0x30);
  const uint64_t ctr_ops   = ram.GetWord64(kOutBase + 0x38);
  const uint64_t st_ret    = ram.GetWord64(kOutBase + 0x40);

  bool ok = true;
  auto chk = [&](const char* name, bool cond, uint64_t got) {
    if (!cond) {
      std::fprintf(stderr, "FAIL [complex/%s]: raw=0x%016llx\n",
                   name, static_cast<unsigned long long>(got));
      ok = false;
    }
  };
  chk("geom_sku_match", dut->geom_sku_match_o == 1, dut->geom_sku_match_o);
  chk("st_init_native", (((st_init >> 42) & 1ULL) == 1ULL) && (((st_init >> 8) & 3ULL) == 0ULL), st_init);
  ok &= w4_tb::CheckEq64("active_pack_hash", pack_hash, os_packs_data::dbt_pack::kPackHash);
  chk("st_enter_ztso", (((st_enter >> 7) & 7ULL) == 7ULL), st_enter);
  chk("meta0_addf",
      (((meta0 >> 36) & 1ULL) == 1ULL) && (((meta0 >> 32) & 1ULL) == 1ULL) &&
      (((meta0 >> 12) & 0x3FULL) == 8ULL) && (((meta0 >> 6) & 0x3FULL) == 9ULL) &&
      ((meta0 & 0x3FULL) == 10ULL),
      meta0);
  const uint32_t hit_pre  = static_cast<uint32_t>(duc_pre & 0xFFFFFFFFULL);
  const uint32_t inv_pre  = static_cast<uint32_t>(duc_pre >> 32);
  const uint32_t inv_post = static_cast<uint32_t>(duc_post >> 32);
  chk("duc_hit_and_smc", (hit_pre >= 1u) && (inv_post > inv_pre), duc_post);
  const uint32_t oob_ctr  = static_cast<uint32_t>(ctr_ops >> 32);
  const uint32_t emit_ctr = static_cast<uint32_t>(ctr_ops & 0xFFFFFFFFULL);
  chk("st_oob_trap",
      (((st_oob >> 10) & 1ULL) == 1ULL) && (((st_oob >> 24) & 0xFFULL) == 24ULL) && (oob_ctr >= 1u),
      st_oob);
  chk("st_ret_native", (((st_ret >> 42) & 1ULL) == 1ULL) && (((st_ret >> 8) & 3ULL) == 0ULL), st_ret);

  std::printf(
      "%s [w4_chimera_v2_complex_top]: cycles=%llu commits=%u hash=0x%08llx "
      "ztso_couple=%llu->%llu->%llu duc_hits=%u smc_inv=%u->%u emit_uops=%u oob_traps=%u\n",
      ok ? "PASS" : "FAIL",
      static_cast<unsigned long long>(cyc), dut->commit_ctr_o,
      static_cast<unsigned long long>(pack_hash),
      static_cast<unsigned long long>((st_init >> 8) & 3ULL),
      static_cast<unsigned long long>((st_enter >> 8) & 3ULL),
      static_cast<unsigned long long>((st_ret >> 8) & 3ULL),
      hit_pre, inv_pre, inv_post, emit_ctr, oob_ctr);
  return ok ? 0 : 1;
}
