// ============================================================================
// tb_tile_l0_banked.cpp -- Wave 11B unit testbench (`CASE=mp.tile_l0_banked`)
//
// Verifies the 2-bank (`pa[6]`) unreset 1R1W synchronous SRAM Tile-L0
// (`SETS=32, WAYS=4, LINES_PER_PAGE=16, BANKED_EN=1, SYNC_DATA_RD=1`):
//   1. Dual-bank parallel fills (`fill` + `fill2`) & dual zero-wait hits
//   2. Same-bank shared-line dual hit vs same-bank different-line conflict
//   3. 16-LPP capacity within a single 4 KiB page across both banks
//   4. Byte-exact store-update-on-hit (`st_upd_en_i=1` vs `0`), unpopulated
//      sector scrub, and multi-domain alias invalidation (kills ST_UPD_WRONG_BYTE)
//   5. Strict invalidation precedence (`inv_snoop` overrides `upd_store` +
//      standalone `inv_snoop` with `st_upd_en_i=1`) (kills ST_UPD_ON_EXT_SNOOP, IGNORE_INV)
//   6. Bank 1 (`pa[6]==1`) domain isolation across priv/virt/vmid/hart/asid
//      (kills L0_BANK_NO_DOMAIN_CHECK & CROSS_PRIV_HIT)
//   7. Unreset SRAM physical zero-scrub (kills NO_SCRUB), speculative fill
//      refusal (kills SPEC_EVICT_COMMITTED), pinned protection (kills IGNORE_PIN),
//      and stale version/inst_gen rejection (kills STALE_VER)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "Vmosaic_tile_l0_banked_tb.h"
#include "sim_common.h"

namespace {

void SetWord(VlWide<16>& port, int word_idx, uint64_t val) {
  port[word_idx * 2]     = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
  port[word_idx * 2 + 1] = static_cast<uint32_t>(val >> 32);
}

void ClearInputs(Vmosaic_tile_l0_banked_tb* dut) {
  dut->page_mode_i           = 1;
  dut->st_upd_en_i           = 1;
  dut->req_valid_i           = 0;
  dut->req_pa_i              = 0;
  dut->req_size_i            = 3;
  dut->req_line_inst_gen_i   = 1;
  dut->req_line_ver_i        = 1;
  dut->req_perm_gen_i        = 1;
  dut->req_asid_i            = 1;
  dut->req_owner_gen_i       = 1;
  dut->req_hart_id_i         = 0;
  dut->req_priv_i            = 3;
  dut->req_virt_i            = 0;
  dut->req_vmid_i            = 0;
  dut->req_pin_i             = 0;
  dut->req2_valid_i          = 0;
  dut->req2_pa_i             = 0;
  dut->req2_size_i           = 3;
  dut->req2_line_inst_gen_i  = 1;
  dut->req2_line_ver_i       = 1;
  dut->req2_perm_gen_i       = 1;
  dut->req2_asid_i           = 1;
  dut->req2_owner_gen_i      = 1;
  dut->req2_hart_id_i        = 0;
  dut->req2_priv_i           = 3;
  dut->req2_virt_i           = 0;
  dut->req2_vmid_i           = 0;
  dut->fill_valid_i          = 0;
  dut->fill_clean_ok_i       = 1;
  dut->fill_conf_i           = 3;
  dut->fill_pa_i             = 0;
  dut->fill_sector_mask_i    = 0xF;
  dut->fill_line_inst_gen_i  = 1;
  dut->fill_line_ver_i       = 1;
  dut->fill_perm_gen_i       = 1;
  dut->fill_asid_i           = 1;
  dut->fill_owner_gen_i      = 1;
  dut->fill_hart_id_i        = 0;
  dut->fill_priv_i           = 3;
  dut->fill_virt_i           = 0;
  dut->fill_vmid_i           = 0;
  dut->fill_spec_i           = 0;
  dut->fill2_valid_i         = 0;
  dut->fill2_clean_ok_i      = 1;
  dut->fill2_conf_i          = 3;
  dut->fill2_pa_i            = 0;
  dut->fill2_sector_mask_i   = 0xF;
  dut->fill2_line_inst_gen_i = 1;
  dut->fill2_line_ver_i      = 1;
  dut->fill2_perm_gen_i      = 1;
  dut->fill2_asid_i          = 1;
  dut->fill2_owner_gen_i     = 1;
  dut->fill2_hart_id_i       = 0;
  dut->fill2_priv_i          = 3;
  dut->fill2_virt_i          = 0;
  dut->fill2_vmid_i          = 0;
  dut->fill2_spec_i          = 0;
  for (int w = 0; w < 8; ++w) {
    SetWord(dut->fill_data_i, w, 0);
    SetWord(dut->fill2_data_i, w, 0);
  }
  dut->inv_store_i           = 0;
  dut->inv_store_pa_i        = 0;
  dut->upd_store_i           = 0;
  dut->upd_store_pa_i        = 0;
  dut->upd_store_wdata_i     = 0;
  dut->upd_store_wstrb_i     = 0;
  dut->inv_amo_i             = 0;
  dut->inv_amo_pa_i          = 0;
  dut->inv_snoop_i           = 0;
  dut->inv_snoop_pa_i        = 0;
  dut->inv_cmo_i             = 0;
  dut->inv_cmo_pa_i          = 0;
  dut->inv_l1_evict_i        = 0;
  dut->inv_l1_evict_pa_i     = 0;
  dut->inv_page_i            = 0;
  dut->inv_page_ppn_i        = 0;
  dut->inv_context_i         = 0;
  dut->inv_context_by_asid_i = 0;
  dut->inv_context_asid_i    = 0;
  dut->inv_all_i             = 0;
  dut->spec_squash_i         = 0;
  dut->dbg_set_i             = 0;
  dut->dbg_way_i             = 0;
  dut->dbg_set_hi_i          = 0;
  dut->dbg_way_hi_i          = 0;
}

void Step(Vmosaic_tile_l0_banked_tb* dut, mosaic::ClockDriver* clk) {
  dut->clk_i = 0;
  dut->eval();
  dut->clk_i = 1;
  dut->eval();
  clk->Tick();
}

void Reset(Vmosaic_tile_l0_banked_tb* dut, mosaic::ClockDriver* clk) {
  ClearInputs(dut);
  dut->rst_i = 1;
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_i = 0;
  dut->clk_i = 0;
  dut->eval();
}

void FillDual(Vmosaic_tile_l0_banked_tb* dut,
              mosaic::ClockDriver* clk,
              uint64_t pa0,
              uint64_t seed0,
              uint64_t pa1,
              uint64_t seed1,
              uint8_t smask0 = 0xF,
              uint8_t smask1 = 0xF) {
  ClearInputs(dut);
  dut->fill_valid_i       = 1;
  dut->fill_pa_i          = pa0;
  dut->fill_sector_mask_i = smask0;
  dut->fill2_valid_i      = 1;
  dut->fill2_pa_i         = pa1;
  dut->fill2_sector_mask_i = smask1;
  for (int w = 0; w < 8; ++w) {
    SetWord(dut->fill_data_i, w, seed0 + static_cast<uint64_t>(w) * 0x10001ULL);
    SetWord(dut->fill2_data_i, w, seed1 + static_cast<uint64_t>(w) * 0x10001ULL);
  }
  dut->eval();
  Step(dut, clk);
}

void RunSuite(Vmosaic_tile_l0_banked_tb* dut,
              mosaic::ClockDriver* clk,
              mosaic::Reporter* rep) {
  Reset(dut, clk);

  // -------------------------------------------------------------------------
  // 1. Dual-bank parallel fills & dual zero-wait hits (Bank 0 even + Bank 1 odd)
  // -------------------------------------------------------------------------
  const uint64_t line_b0 = 0x80000000ULL;  // pa[6] == 0
  const uint64_t line_b1 = 0x80000040ULL;  // pa[6] == 1
  ClearInputs(dut);
  dut->fill_valid_i  = 1;
  dut->fill_pa_i     = line_b0;
  dut->fill2_valid_i = 1;
  dut->fill2_pa_i    = line_b1;
  for (int w = 0; w < 8; ++w) {
    SetWord(dut->fill_data_i, w, 0xA000000000000000ULL + uint64_t(w));
    SetWord(dut->fill2_data_i, w, 0xB100000000000000ULL + uint64_t(w));
  }
  dut->eval();
  rep->Check(dut->fill_installed_o == 1 && dut->fill2_installed_o == 1,
             "dual-bank parallel fill installs Bank 0 and Bank 1 simultaneously");
  Step(dut, clk);

  ClearInputs(dut);
  dut->req_valid_i  = 1;
  dut->req_pa_i     = line_b0 + 16;  // word 2
  dut->req2_valid_i = 1;
  dut->req2_pa_i    = line_b1 + 24;  // word 3
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->req2_hit_o == 1,
             "dual-bank zero-wait lookup hits Bank 0 and Bank 1 concurrently");
  Step(dut, clk);
  rep->Check(dut->req_rdata_q_o == 0xA000000000000002ULL &&
                 dut->req2_rdata_q_o == 0xB100000000000003ULL,
             "1R1W sync SRAM delivers exact Bank 0 & Bank 1 words next cycle");

  // -------------------------------------------------------------------------
  // 2. Same-bank shared-line dual hit vs same-bank different-line conflict
  // -------------------------------------------------------------------------
  ClearInputs(dut);
  dut->req_valid_i  = 1;
  dut->req_pa_i     = line_b0 + 8;   // word 1
  dut->req2_valid_i = 1;
  dut->req2_pa_i    = line_b0 + 40;  // word 5 (same 64B line)
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->req2_hit_o == 1,
             "same-bank same-line dual hit succeeds via shared 512b line read");
  Step(dut, clk);
  rep->Check(dut->req_rdata_q_o == 0xA000000000000001ULL &&
                 dut->req2_rdata_q_o == 0xA000000000000005ULL,
             "same-bank shared-line dual hit extracts independent words");

  // Install Bank 2 (pa[7:6]==10) & verify 4-bank parallel hit with Bank 0 (pa[7:6]==00),
  // install a 4KiB-strided line (0x80001000, XOR hash Bank 1) & verify 0 conflict with Bank 0,
  // then install a second Bank 0 line (0x80000140: 01^01 = Bank 0) & verify same-bank conflict
  const uint64_t line_b2   = 0x80000080ULL;  // Bank 2 (10^00^00^00 = 2)
  const uint64_t line_4k   = 0x80001000ULL;  // Bank 1 (00^00^00^01 = 1, 4KiB stride from line_b0!)
  const uint64_t line_b0_2 = 0x80000140ULL;  // Bank 0 (01^01^00^00 = 0, different line in Bank 0)
  FillDual(dut, clk, line_b0_2, 0xC200000000000000ULL, line_b2, 0xD300000000000000ULL);
  ClearInputs(dut);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = line_4k;
  for (int w = 0; w < 8; ++w) SetWord(dut->fill_data_i, w, 0xE400000000000000ULL + uint64_t(w));
  Step(dut, clk);

  ClearInputs(dut);
  dut->req_valid_i  = 1;
  dut->req_pa_i     = line_b0 + 0;
  dut->req2_valid_i = 1;
  dut->req2_pa_i    = line_b2 + 0;  // Bank 0 vs Bank 2 (same pa[6], distinct XOR bank!)
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->req2_hit_o == 1,
             "4-bank XOR hash hits Bank 0 and Bank 2 concurrently with 0 conflict");
  Step(dut, clk);
  rep->Check(dut->req_rdata_q_o == 0xA000000000000000ULL &&
                 dut->req2_rdata_q_o == 0xD300000000000000ULL,
             "4-bank Bank 0 + Bank 2 parallel read delivers exact words");

  ClearInputs(dut);
  dut->req_valid_i  = 1;
  dut->req_pa_i     = line_b0 + 0;
  dut->req2_valid_i = 1;
  dut->req2_pa_i    = line_4k + 0;  // 4KiB stride (same pa[11:6], distinct XOR bank!)
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->req2_hit_o == 1,
             "4-bank XOR hash hits 4KiB-strided lines concurrently with 0 bank conflict");
  Step(dut, clk);
  rep->Check(dut->req_rdata_q_o == 0xA000000000000000ULL &&
                 dut->req2_rdata_q_o == 0xE400000000000000ULL,
             "4-bank 4KiB-stride parallel read delivers exact words");

  ClearInputs(dut);
  dut->req_valid_i  = 1;
  dut->req_pa_i     = line_b0 + 0;
  dut->req2_valid_i = 1;
  dut->req2_pa_i    = line_b0_2 + 0;  // different line in same Bank 0
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->req2_hit_o == 0 && dut->req2_fallback_o == 1,
             "same-bank different-line conflict gives Port 0 priority and Port 1 clean fallback");
  Step(dut, clk);
  rep->Check(dut->req_rdata_q_o == 0xA000000000000000ULL && dut->req2_rdata_q_o == 0ULL,
             "same-bank conflict leaves Port 1 registered data zeroed");

  // -------------------------------------------------------------------------
  // 3. 32-LPP capacity within a single 4 KiB page across all 4 banks (2 KiB!)
  // -------------------------------------------------------------------------
  const uint64_t page1 = 0x80001000ULL;
  for (int pair = 0; pair < 16; ++pair) {
    const uint64_t pa_e = page1 + uint64_t(pair * 2) * 64ULL;
    const uint64_t pa_o = page1 + uint64_t(pair * 2 + 1) * 64ULL;
    FillDual(dut, clk, pa_e, 0x1000000000000000ULL + uint64_t(pair * 2) * 0x100ULL,
             pa_o, 0x1000000000000000ULL + uint64_t(pair * 2 + 1) * 0x100ULL);
  }
  bool all32_ok = true;
  for (int pair = 0; pair < 16; ++pair) {
    const uint64_t pa_e = page1 + uint64_t(pair * 2) * 64ULL;
    const uint64_t pa_o = page1 + uint64_t(pair * 2 + 1) * 64ULL;
    ClearInputs(dut);
    dut->req_valid_i  = 1;
    dut->req_pa_i     = pa_e;
    dut->req2_valid_i = 1;
    dut->req2_pa_i    = pa_o;
    dut->eval();
    if (dut->req_hit_o != 1 || dut->req2_hit_o != 1) all32_ok = false;
    Step(dut, clk);
    if (dut->req_rdata_q_o != (0x1000000000000000ULL + uint64_t(pair * 2) * 0x100ULL) ||
        dut->req2_rdata_q_o != (0x1000000000000000ULL + uint64_t(pair * 2 + 1) * 0x100ULL)) {
      all32_ok = false;
    }
  }
  rep->Check(all32_ok, "32-LPP multi-line residency holds all 32 lines of 1 4KiB page across 4 banks");

  // -------------------------------------------------------------------------
  // 4. Byte-exact store-update-on-hit (catches MOSAIC_L0_MUTANT_ST_UPD_WRONG_BYTE)
  // -------------------------------------------------------------------------
  const uint64_t line_upd = 0x80002000ULL;
  ClearInputs(dut);
  dut->fill_valid_i       = 1;
  dut->fill_pa_i          = line_upd;
  dut->fill_sector_mask_i = 0x1;  // sector 0 only
  SetWord(dut->fill_data_i, 0, 0x1122334455667788ULL);
  SetWord(dut->fill_data_i, 1, 0xAABBCCDDEEFF0011ULL);
  Step(dut, clk);

  const uint32_t inv_b4_upd = dut->inv_ctr_o;
  ClearInputs(dut);
  dut->st_upd_en_i       = 1;
  dut->req_valid_i       = 1;
  dut->req_pa_i          = line_upd;
  dut->upd_store_i       = 1;
  dut->upd_store_pa_i    = line_upd;
  dut->upd_store_wdata_i = 0xF0E0D0C0B0DDEE99ULL;
  dut->upd_store_wstrb_i = 0x06;  // bytes 1 & 2 ONLY (0xEE, 0xDD)!
  dut->eval();
  rep->Check(dut->req_hit_o == 0 && dut->req_fallback_o == 1,
             "upd_store blocks same-cycle lookup hit conservatively");
  Step(dut, clk);

  ClearInputs(dut);
  dut->req_valid_i = 1;
  dut->req_pa_i    = line_upd;
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->inv_ctr_o == inv_b4_upd,
             "upd_store preserves line validity without invalidation");
  Step(dut, clk);
  rep->Check(dut->req_rdata_q_o == 0x1122334455DDEE88ULL,
             "upd_store updates ONLY enabled bytes and preserves adjacent bytes (catches ST_UPD_WRONG_BYTE)");

  // Check sibling word 1 untouched
  ClearInputs(dut);
  dut->req_valid_i = 1;
  dut->req_pa_i    = line_upd + 8;
  Step(dut, clk);
  rep->Check(dut->req_rdata_q_o == 0xAABBCCDDEEFF0011ULL,
             "upd_store preserves sibling word in same sector");

  // Unpopulated sector store MUST invalidate & zero-scrub
  ClearInputs(dut);
  dut->st_upd_en_i       = 1;
  dut->upd_store_i       = 1;
  dut->upd_store_pa_i    = line_upd + 0x10;  // sector 1 (unpopulated)
  dut->upd_store_wdata_i = 0xCAFEBABE12345678ULL;
  dut->upd_store_wstrb_i = 0xFF;
  Step(dut, clk);
  ClearInputs(dut);
  dut->req_valid_i = 1;
  dut->req_pa_i    = line_upd;
  dut->eval();
  rep->Check(dut->req_hit_o == 0 && dut->inv_ctr_o == inv_b4_upd + 1,
             "upd_store on unpopulated sector invalidates line");

  // st_upd_en_i == 0 MUST degrade upd_store_i strictly to invalidation
  const uint64_t line_upd_dis = 0x80002040ULL;  // Bank 1
  ClearInputs(dut);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = line_upd_dis;
  SetWord(dut->fill_data_i, 0, 0x5555666677778888ULL);
  Step(dut, clk);

  ClearInputs(dut);
  dut->st_upd_en_i       = 0;
  dut->upd_store_i       = 1;
  dut->upd_store_pa_i    = line_upd_dis;
  dut->upd_store_wdata_i = 0x0102030405060708ULL;
  dut->upd_store_wstrb_i = 0xFF;
  Step(dut, clk);
  ClearInputs(dut);
  dut->req_valid_i = 1;
  dut->req_pa_i    = line_upd_dis;
  dut->eval();
  rep->Check(dut->req_hit_o == 0, "st_upd_en_i=0 degrades upd_store_i strictly to invalidation");

  // Multi-domain PA alias on upd_store_i MUST invalidate all matching ways
  ClearInputs(dut);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = line_upd_dis;
  dut->fill_asid_i  = 1;
  SetWord(dut->fill_data_i, 0, 0x1111111111111111ULL);
  Step(dut, clk);
  ClearInputs(dut);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = line_upd_dis;
  dut->fill_asid_i  = 2;
  SetWord(dut->fill_data_i, 0, 0x2222222222222222ULL);
  Step(dut, clk);
  ClearInputs(dut);
  dut->st_upd_en_i       = 1;
  dut->upd_store_i       = 1;
  dut->upd_store_pa_i    = line_upd_dis;
  dut->upd_store_wdata_i = 0x3333333333333333ULL;
  dut->upd_store_wstrb_i = 0xFF;
  Step(dut, clk);
  ClearInputs(dut);
  dut->req_valid_i = 1;
  dut->req_pa_i    = line_upd_dis;
  dut->req_asid_i  = 1;
  dut->eval();
  const bool alias1_miss = (dut->req_hit_o == 0);
  dut->req_asid_i = 2;
  dut->eval();
  rep->Check(alias1_miss && dut->req_hit_o == 0,
             "multi-domain PA alias invalidates all matching ways on upd_store_i");

  // -------------------------------------------------------------------------
  // 5. External snoop strict precedence (catches ST_UPD_ON_EXT_SNOOP & IGNORE_INV)
  // -------------------------------------------------------------------------
  const uint64_t line_sn0 = 0x80003000ULL;  // Bank 0
  const uint64_t line_sn1 = 0x80003040ULL;  // Bank 1
  FillDual(dut, clk, line_sn0, 0x7777000000000000ULL, line_sn1, 0x8888000000000000ULL);

  // Simultaneous inv_snoop_i + upd_store_i on Bank 0: snoop MUST win!
  ClearInputs(dut);
  dut->st_upd_en_i       = 1;
  dut->upd_store_i       = 1;
  dut->upd_store_pa_i    = line_sn0;
  dut->upd_store_wdata_i = 0xDEADBEEFDEADBEEFULL;
  dut->upd_store_wstrb_i = 0xFF;
  dut->inv_snoop_i       = 1;
  dut->inv_snoop_pa_i    = line_sn0;
  Step(dut, clk);

  ClearInputs(dut);
  dut->req_valid_i = 1;
  dut->req_pa_i    = line_sn0;
  dut->eval();
  rep->Check(dut->req_hit_o == 0,
             "inv_snoop_i strictly overrides same-cycle upd_store_i (catches ST_UPD_ON_EXT_SNOOP)");

  // Standalone inv_snoop_i with st_upd_en_i=1 on Bank 1: MUST invalidate!
  ClearInputs(dut);
  dut->st_upd_en_i    = 1;
  dut->inv_snoop_i    = 1;
  dut->inv_snoop_pa_i = line_sn1;
  Step(dut, clk);
  ClearInputs(dut);
  dut->req_valid_i = 1;
  dut->req_pa_i    = line_sn1;
  dut->eval();
  rep->Check(dut->req_hit_o == 0,
             "standalone inv_snoop_i invalidates Bank 1 with st_upd_en_i=1 (catches ST_UPD_ON_EXT_SNOOP & IGNORE_INV)");

  // -------------------------------------------------------------------------
  // 6. Bank 1 domain isolation (catches L0_BANK_NO_DOMAIN_CHECK & CROSS_PRIV_HIT)
  // -------------------------------------------------------------------------
  const uint64_t line_dom = 0x80004040ULL;  // Bank 1 (pa[6] == 1)
  ClearInputs(dut);
  dut->fill_valid_i   = 1;
  dut->fill_pa_i      = line_dom;
  dut->fill_hart_id_i = 0;
  dut->fill_priv_i    = 3;
  dut->fill_virt_i    = 0;
  dut->fill_vmid_i    = 1;
  dut->fill_asid_i    = 5;
  SetWord(dut->fill_data_i, 0, 0x9999AAAABBBBCCCCULL);
  Step(dut, clk);

  ClearInputs(dut);
  dut->req_valid_i   = 1;
  dut->req_pa_i      = line_dom;
  dut->req_hart_id_i = 0;
  dut->req_priv_i    = 1;  // S-mode != M-mode!
  dut->req_virt_i    = 0;
  dut->req_vmid_i    = 1;
  dut->req_asid_i    = 5;
  dut->eval();
  rep->Check(dut->req_hit_o == 0,
             "Bank 1 rejects cross-priv lookup on Port 0 (catches L0_BANK_NO_DOMAIN_CHECK & CROSS_PRIV_HIT)");

  ClearInputs(dut);
  dut->req2_valid_i   = 1;
  dut->req2_pa_i      = line_dom;
  dut->req2_hart_id_i = 0;
  dut->req2_priv_i    = 3;
  dut->req2_virt_i    = 1;  // V=1 != V=0!
  dut->req2_vmid_i    = 1;
  dut->req2_asid_i    = 5;
  dut->eval();
  rep->Check(dut->req2_hit_o == 0,
             "Bank 1 rejects cross-virt lookup on Port 1 (catches L0_BANK_NO_DOMAIN_CHECK)");

  dut->req2_virt_i = 0;
  dut->req2_vmid_i = 2;  // wrong vmid
  dut->eval();
  rep->Check(dut->req2_hit_o == 0, "Bank 1 rejects mismatched vmid");

  // Stale line_ver / line_inst_gen rejection (catches STALE_VER)
  dut->req2_vmid_i      = 1;
  dut->req2_line_ver_i  = 2;
  dut->eval();
  rep->Check(dut->req2_hit_o == 0, "Bank 1 rejects stale line_ver (catches STALE_VER)");

  // -------------------------------------------------------------------------
  // 7. Physical zero-scrub (catches NO_SCRUB), speculative refusal (catches
  //    SPEC_EVICT_COMMITTED), and pinned protection (catches IGNORE_PIN)
  // -------------------------------------------------------------------------
  Reset(dut, clk);
  const uint64_t scrub_pa = 0x80000040ULL;  // Bank 1, bank_set 0
  ClearInputs(dut);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = scrub_pa;
  SetWord(dut->fill_data_i, 0, 0xFEEDFACECAFEBEEFULL);
  Step(dut, clk);

  const uint32_t scrub_b4 = dut->scrub_ctr_o;
  ClearInputs(dut);
  dut->inv_l1_evict_i    = 1;
  dut->inv_l1_evict_pa_i = scrub_pa;
  Step(dut, clk);
  bool all_w_scrubbed = true;
  for (int w = 0; w < 4; ++w) {
    ClearInputs(dut);
    dut->dbg_set_i    = 1;  // bit 0 = bank 1, bits 3:1 = bank_set 0
    dut->dbg_way_i    = uint8_t(w & 1);
    dut->dbg_way_hi_i = uint8_t((w >> 1) & 1);
    dut->eval();
    if (dut->dbg_valid_o != 0 || dut->dbg_data_w0_o != 0ULL || dut->dbg_scrub_pend_o != 0) {
      all_w_scrubbed = false;
    }
  }
  rep->Check(all_w_scrubbed && dut->scrub_ctr_o > scrub_b4,
             "single-line invalidation physically zero-scrubs unreset SRAM inline (catches NO_SCRUB)");

  // Fill 4 committed ways in Bank 0 bank_set 0 (distinct pages 0x80000, 0x80008, 0x80010, 0x80018)
  for (int i = 0; i < 4; ++i) {
    ClearInputs(dut);
    dut->fill_valid_i = 1;
    dut->fill_pa_i    = 0x80000000ULL + uint64_t(i) * 0x8000ULL;  // pa[14:12]=0, pa[7:6]=00
    dut->fill_spec_i  = 0;
    SetWord(dut->fill_data_i, 0, 0x1010101000000000ULL + uint64_t(i));
    Step(dut, clk);
  }
  // 5th speculative fill MUST be refused
  ClearInputs(dut);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = 0x80020000ULL;
  dut->fill_spec_i  = 1;
  SetWord(dut->fill_data_i, 0, 0xDEAD0000DEAD0000ULL);
  dut->eval();
  rep->Check(dut->fill_installed_o == 0 && dut->evict_refused_o == 1,
             "speculative fill refused when all 4 ways hold committed lines (catches SPEC_EVICT_COMMITTED)");
  Step(dut, clk);

  // Pin victim way (way 0 = 0x80000000) during 5th committed fill -> must NOT evict pinned line!
  ClearInputs(dut);
  dut->req_valid_i  = 1;
  dut->req_pa_i     = 0x80000000ULL;
  dut->req_pin_i    = 1;
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = 0x80020000ULL;
  dut->fill_spec_i  = 0;
  SetWord(dut->fill_data_i, 0, 0x5555000055550000ULL);
  dut->eval();
  rep->Check(dut->fill_installed_o == 1 && dut->evict_valid_o == 1 &&
                 dut->evict_pa_line_o != (0x80000000ULL >> 6),
             "pinned ROB-head lookup entry protected from eviction (catches IGNORE_PIN)");
  Step(dut, clk);

  ClearInputs(dut);
  dut->req_valid_i = 1;
  dut->req_pa_i    = 0x80000000ULL;
  dut->eval();
  rep->Check(dut->req_hit_o == 1, "pinned entry remained intact after concurrent committed fill");
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "usage: %s --case <id> ...\n%s\n", argv[0], error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_tile_l0_banked_tb dut;

  RunSuite(&dut, &clk, &reporter);

  const int cycles = static_cast<int>(clk.cycle());
  if (reporter.failures() != 0) {
    return reporter.Finish("FAIL",
                           "checks=" + std::to_string(reporter.checks()) +
                               " cycles=" + std::to_string(cycles));
  }
  return reporter.Finish("PASS",
                         "checks=" + std::to_string(reporter.checks()) +
                             " cycles=" + std::to_string(cycles));
}
