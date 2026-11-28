// ============================================================================
// tb_tile_l0.cpp -- MP-04 + MP-06 unit testbench for `mosaic_tile_l0`.
//
// Verifies:
//   * Confidence-tiered clean-only install (clean_ok && conf >= 2 && !same_cycle_inv)
//   * Sector buffer granularity (4x16B sectors, 8x64b words per 64B line)
//   * Exact match on {valid, pa_line, sector_valid, line_inst_gen, line_ver,
//     perm_gen, asid, owner_gen}
//   * 2-way set-associative PLRU eviction & stale line_inst_gen protection
//   * Same-cycle invalidation precedence over BOTH lookup hit AND fill install
//     for all 6 sources: inv_store_i, inv_amo_i, inv_snoop_i, inv_cmo_i,
//     inv_context_i, inv_all_i
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "Vmosaic_tile_l0.h"
#include "sim_common.h"

namespace {

void SetFillWord(VlWide<16>& port, int word_idx, uint64_t val) {
  port[word_idx * 2]     = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
  port[word_idx * 2 + 1] = static_cast<uint32_t>(val >> 32);
}

void ClearInputs(Vmosaic_tile_l0* dut) {
  dut->page_mode_i           = 0;
  dut->req_valid_i           = 0;
  dut->req_pa_i              = 0;
  dut->req_size_i            = 3;
  dut->req_line_inst_gen_i   = 1;
  dut->req_line_ver_i        = 1;
  dut->req_perm_gen_i        = 1;
  dut->req_asid_i            = 1;
  dut->req_owner_gen_i       = 1;
  dut->req_hart_id_i         = 0;
  dut->req_priv_i            = 0;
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
  dut->req2_priv_i           = 0;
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
  dut->fill_priv_i           = 0;
  dut->fill_virt_i           = 0;
  dut->fill_vmid_i           = 0;
  dut->fill_spec_i           = 0;
  for (int w = 0; w < 8; ++w) {
    SetFillWord(dut->fill_data_i, w, 0);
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
}

void Step(Vmosaic_tile_l0* dut, mosaic::ClockDriver* clk) {
  dut->clk_i = 0;
  dut->eval();
  dut->clk_i = 1;
  dut->eval();
  clk->Tick();
}

void Reset(Vmosaic_tile_l0* dut, mosaic::ClockDriver* clk) {
  ClearInputs(dut);
  dut->rst_i = 1;
  for (int i = 0; i < 4; ++i) {
    Step(dut, clk);
  }
  dut->rst_i = 0;
  dut->clk_i = 0;
  dut->eval();
}

void PopulateLine(Vmosaic_tile_l0* dut,
                  mosaic::ClockDriver* clk,
                  uint64_t pa,
                  uint8_t sector_mask,
                  uint16_t inst_gen,
                  uint16_t line_ver,
                  uint64_t tag_seed) {
  ClearInputs(dut);
  dut->fill_valid_i         = 1;
  dut->fill_clean_ok_i      = 1;
  dut->fill_conf_i          = 3;
  dut->fill_pa_i            = pa;
  dut->fill_sector_mask_i   = sector_mask;
  dut->fill_line_inst_gen_i = inst_gen;
  dut->fill_line_ver_i      = line_ver;
  for (int w = 0; w < 8; ++w) {
    SetFillWord(dut->fill_data_i, w, tag_seed + static_cast<uint64_t>(w) * 0x10001ULL);
  }
  Step(dut, clk);
}

void RunTileL0Suite(Vmosaic_tile_l0* dut,
                    mosaic::ClockDriver* clk,
                    mosaic::Reporter* rep) {
  Reset(dut, clk);

  const uint64_t line0 = 0x80000000ULL;

  // 1. Clean-only & confidence >= 2 gating
  ClearInputs(dut);
  dut->fill_valid_i    = 1;
  dut->fill_clean_ok_i = 0;  // dirty/non-clean refused
  dut->fill_conf_i     = 3;
  dut->fill_pa_i       = line0;
  SetFillWord(dut->fill_data_i, 0, 0xAAAA000011112222ULL);
  dut->eval();
  rep->Check(dut->fill_rejected_o == 1 && dut->fill_installed_o == 0,
             "non-clean fill rejected");
  Step(dut, clk);

  ClearInputs(dut);
  dut->fill_valid_i    = 1;
  dut->fill_clean_ok_i = 1;
  dut->fill_conf_i     = 1;  // conf < 2 refused
  dut->fill_pa_i       = line0;
  dut->eval();
  rep->Check(dut->fill_rejected_o == 1 && dut->fill_installed_o == 0,
             "low-confidence (conf=1) fill rejected");
  Step(dut, clk);

  // Valid clean install of sectors 0 and 2 (mask = 0b0101)
  PopulateLine(dut, clk, line0, 0x5, /*inst_gen=*/1, /*line_ver=*/10, 0x1000000000000000ULL);

  // Hit sector 0 word 1 (offset 8)
  ClearInputs(dut);
  dut->req_valid_i         = 1;
  dut->req_pa_i            = line0 + 8;
  dut->req_size_i          = 3;
  dut->req_line_inst_gen_i = 1;
  dut->req_line_ver_i      = 10;
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->req_fallback_o == 0 &&
                 dut->req_data_o == 0x1000000000010001ULL,
             "sector 0 lookup hits with exact 64-bit word");

  // Hit sector 2 word 4 (offset 0x20, 4B)
  dut->req_pa_i   = line0 + 0x20;
  dut->req_size_i = 2;
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->req_data_o == 0x00040004ULL,
             "sector 2 32-bit lookup hits with exact word");

  // Miss sector 1 (offset 0x10)
  dut->req_pa_i   = line0 + 0x10;
  dut->req_size_i = 3;
  dut->eval();
  rep->Check(dut->req_hit_o == 0 && dut->req_fallback_o == 1,
             "uninstalled sector 1 misses to fallback");

  // Unaligned 8B crossing sector 0 -> sector 1 (offset 0x0C) must miss
  dut->req_pa_i   = line0 + 0x0C;
  dut->req_size_i = 3;
  dut->eval();
  rep->Check(dut->req_hit_o == 0 && dut->req_fallback_o == 1,
             "cross-sector access requiring uninstalled sector misses to fallback");

  // 2. Exact match checks: inst_gen, line_ver, perm_gen, asid, owner_gen
  dut->req_pa_i            = line0;
  dut->req_size_i          = 3;
  dut->req_line_inst_gen_i = 2;  // wrong inst_gen -> catches MOSAIC_L0_MUTANT_STALE_VER!
  dut->eval();
  rep->Check(dut->req_hit_o == 0 && dut->req_fallback_o == 1,
             "stale line_inst_gen misses");

  dut->req_line_inst_gen_i = 1;
  dut->req_line_ver_i      = 11;  // wrong line_ver -> catches MOSAIC_L0_MUTANT_STALE_VER!
  dut->eval();
  rep->Check(dut->req_hit_o == 0 && dut->req_fallback_o == 1,
             "stale line_ver misses");

  dut->req_line_ver_i = 10;
  dut->req_perm_gen_i = 2;
  dut->eval();
  rep->Check(dut->req_hit_o == 0 && dut->req_fallback_o == 1,
             "mismatched perm_gen misses");

  dut->req_perm_gen_i = 1;
  dut->req_asid_i     = 2;
  dut->eval();
  rep->Check(dut->req_hit_o == 0 && dut->req_fallback_o == 1,
             "mismatched asid misses");

  dut->req_asid_i      = 1;
  dut->req_owner_gen_i = 2;
  dut->eval();
  rep->Check(dut->req_hit_o == 0 && dut->req_fallback_o == 1,
             "mismatched owner_gen misses");

  // 3. 2-way set-associative eviction + reload with new line_inst_gen
  //    Set 0: line0 (0x80000000), line1 (0x80000400), line2 (0x80000800)
  const uint64_t line1 = 0x80000400ULL;
  const uint64_t line2 = 0x80000800ULL;
  PopulateLine(dut, clk, line1, 0xF, 1, 1, 0x2000000000000000ULL);
  // Touch line1 (hit) so PLRU points to line0 as victim
  ClearInputs(dut);
  dut->req_valid_i = 1;
  dut->req_pa_i    = line1;
  Step(dut, clk);
  // Install line2 -> must evict line0
  ClearInputs(dut);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = line2;
  dut->eval();
  rep->Check(dut->evict_valid_o == 1 && dut->evict_pa_line_o == (line0 >> 6),
             "3rd line in 2-way set 0 evicts PLRU victim line0");
  Step(dut, clk);

  // Re-install line0 with inst_gen=2 -> old inst_gen=1 query MUST miss!
  PopulateLine(dut, clk, line0, 0xF, /*inst_gen=*/2, /*line_ver=*/10, 0x3000000000000000ULL);
  ClearInputs(dut);
  dut->req_valid_i         = 1;
  dut->req_pa_i            = line0;
  dut->req_line_inst_gen_i = 1;  // old generation from before eviction!
  dut->req_line_ver_i      = 10;
  dut->eval();
  rep->Check(dut->req_hit_o == 0 && dut->req_fallback_o == 1,
             "re-installed line after eviction rejects stale line_inst_gen");

  // 4. Same-cycle invalidation precedence over BOTH lookup hit AND fill install
  //    across all 6 invalidation sources!
  struct InvSource {
    const char* name;
    void (*drive)(Vmosaic_tile_l0*, uint64_t pa);
  };
  const InvSource inv_sources[] = {
      {"inv_store_i", [](Vmosaic_tile_l0* d, uint64_t pa) {
         d->inv_store_i    = 1;
         d->inv_store_pa_i = pa;
       }},
      {"inv_amo_i", [](Vmosaic_tile_l0* d, uint64_t pa) {
         d->inv_amo_i    = 1;
         d->inv_amo_pa_i = pa;
       }},
      {"inv_snoop_i", [](Vmosaic_tile_l0* d, uint64_t pa) {
         d->inv_snoop_i    = 1;
         d->inv_snoop_pa_i = pa;
       }},
      {"inv_cmo_i", [](Vmosaic_tile_l0* d, uint64_t pa) {
         d->inv_cmo_i    = 1;
         d->inv_cmo_pa_i = pa;
       }},
      {"inv_context_i", [](Vmosaic_tile_l0* d, uint64_t /*pa*/) {
         d->inv_context_i = 1;
       }},
      {"inv_all_i", [](Vmosaic_tile_l0* d, uint64_t /*pa*/) {
         d->inv_all_i = 1;
       }},
  };

  for (const auto& src : inv_sources) {
    const uint64_t test_pa = 0x80001040ULL;  // set 1
    // (a) Warm line, then lookup + invalidate in SAME cycle
    PopulateLine(dut, clk, test_pa, 0xF, 5, 7, 0x4000000000000000ULL);
    ClearInputs(dut);
    dut->req_valid_i         = 1;
    dut->req_pa_i            = test_pa;
    dut->req_line_inst_gen_i = 5;
    dut->req_line_ver_i      = 7;
    src.drive(dut, test_pa);
    dut->eval();
    rep->Check(dut->req_hit_o == 0 && dut->req_fallback_o == 1,
               std::string(src.name) + " overrides same-cycle lookup hit");
    Step(dut, clk);

    // Entry must also remain invalidated on the next cycle
    ClearInputs(dut);
    dut->req_valid_i         = 1;
    dut->req_pa_i            = test_pa;
    dut->req_line_inst_gen_i = 5;
    dut->req_line_ver_i      = 7;
    dut->eval();
    rep->Check(dut->req_hit_o == 0 && dut->req_fallback_o == 1,
               std::string(src.name) + " invalidates entry for subsequent cycles");
    Step(dut, clk);

    // (b) Same-cycle fill + invalidate MUST reject install
    ClearInputs(dut);
    dut->fill_valid_i         = 1;
    dut->fill_clean_ok_i      = 1;
    dut->fill_conf_i          = 3;
    dut->fill_pa_i            = test_pa;
    dut->fill_line_inst_gen_i = 6;
    dut->fill_line_ver_i      = 7;
    SetFillWord(dut->fill_data_i, 0, 0x5555666677778888ULL);
    src.drive(dut, test_pa);
    dut->eval();
    rep->Check(dut->fill_installed_o == 0 && dut->fill_rejected_o == 1,
               std::string(src.name) + " overrides same-cycle fill install");
    Step(dut, clk);

    ClearInputs(dut);
    dut->req_valid_i         = 1;
    dut->req_pa_i            = test_pa;
    dut->req_line_inst_gen_i = 6;
    dut->req_line_ver_i      = 7;
    dut->eval();
    rep->Check(dut->req_hit_o == 0,
               std::string(src.name) + " prevented same-cycle fill from entering L0");
  }

  // -------------------------------------------------------------------------
  // 5. Wave 7 LPP-L0 (page_mode_i=1): Strict 1-line-per-4KiB-page + domain
  // -------------------------------------------------------------------------
  Reset(dut, clk);
  auto SetDomReq = [&](uint8_t hart, uint8_t priv, uint8_t virt, uint16_t vmid,
                       uint16_t asid, uint16_t perm, uint16_t owner) {
    dut->page_mode_i     = 1;
    dut->req_hart_id_i   = hart;
    dut->req_priv_i      = priv;
    dut->req_virt_i      = virt;
    dut->req_vmid_i      = vmid;
    dut->req_asid_i      = asid;
    dut->req_perm_gen_i  = perm;
    dut->req_owner_gen_i = owner;
  };
  auto SetDomFill = [&](uint8_t hart, uint8_t priv, uint8_t virt, uint16_t vmid,
                        uint16_t asid, uint16_t perm, uint16_t owner, uint8_t spec) {
    dut->page_mode_i      = 1;
    dut->fill_hart_id_i   = hart;
    dut->fill_priv_i      = priv;
    dut->fill_virt_i      = virt;
    dut->fill_vmid_i      = vmid;
    dut->fill_asid_i      = asid;
    dut->fill_perm_gen_i  = perm;
    dut->fill_owner_gen_i = owner;
    dut->fill_spec_i      = spec;
  };

  // Fill pa_p0a in page 0x80000 (LPP set 0), then fill another line in SAME 4KiB page
  const uint64_t pa_p0a = 0x80000000ULL;
  const uint64_t pa_p0b = 0x80000400ULL;
  const uint64_t pa_p16 = 0x80010000ULL;  // distinct page 0x80010, also LPP set 0
  ClearInputs(dut);
  SetDomFill(0, 3, 0, 1, 5, 1, 1, 0);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = pa_p0a;
  for (int w = 0; w < 8; ++w) SetFillWord(dut->fill_data_i, w, 0xA0A0000000000000ULL + uint64_t(w));
  Step(dut, clk);

  ClearInputs(dut);
  SetDomFill(0, 3, 0, 1, 5, 1, 1, 0);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = pa_p0b;  // SAME 4KiB page -> must replace pa_p0a in place
  for (int w = 0; w < 8; ++w) SetFillWord(dut->fill_data_i, w, 0xB0B0000000000000ULL + uint64_t(w));
  dut->eval();
  rep->Check(dut->fill_installed_o == 1 && dut->evict_valid_o == 1 &&
                 dut->evict_pa_line_o == (pa_p0a >> 6) &&
                 dut->evict_ppn_o == (pa_p0a >> 12),
             "lpp-l0: second line on same 4KiB page replaces first entry and exports eviction");
  Step(dut, clk);

  int set0_valid_cnt = 0;
  for (int w = 0; w < 2; ++w) {
    ClearInputs(dut);
    dut->dbg_set_i = 0;
    dut->dbg_way_i = static_cast<uint8_t>(w);
    dut->eval();
    if (dut->dbg_valid_o) set0_valid_cnt++;
  }
  rep->Check(set0_valid_cnt == 1,
             "lpp-l0: strictly at most 1 resident line for that 4KiB page in set 0");

  ClearInputs(dut);
  SetDomReq(0, 3, 0, 1, 5, 1, 1);
  dut->req_valid_i = 1;
  dut->req_pa_i    = pa_p0a;
  dut->eval();
  rep->Check(dut->req_hit_o == 0, "lpp-l0: displaced line on same page misses");
  dut->req_pa_i = pa_p0b;
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->req_data_o == 0xB0B0000000000000ULL,
             "lpp-l0: replacement line on same page hits with exact data");

  // Fill distinct page pa_p16 (set 0, way 1) -> coexists cleanly with pa_p0b
  ClearInputs(dut);
  SetDomFill(0, 3, 0, 1, 5, 1, 1, 0);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = pa_p16;
  for (int w = 0; w < 8; ++w) SetFillWord(dut->fill_data_i, w, 0xC0C0000000000000ULL + uint64_t(w));
  Step(dut, clk);
  ClearInputs(dut);
  SetDomReq(0, 3, 0, 1, 5, 1, 1);
  dut->req_valid_i = 1;
  dut->req_pa_i    = pa_p0b;
  dut->eval();
  const bool hit_p0b = (dut->req_hit_o == 1);
  dut->req_pa_i = pa_p16;
  dut->eval();
  rep->Check(hit_p0b && dut->req_hit_o == 1,
             "lpp-l0: distinct 4KiB pages mapping to set 0 coexist across 2 ways");

  // -------------------------------------------------------------------------
  // 6. Cross-priv / VMID / V / ASID / hart isolation (catches CROSS_PRIV_HIT)
  // -------------------------------------------------------------------------
  ClearInputs(dut);
  SetDomReq(1, 3, 0, 1, 5, 1, 1);  // wrong hart_id
  dut->req_valid_i = 1;
  dut->req_pa_i    = pa_p0b;
  dut->eval();
  rep->Check(dut->req_hit_o == 0, "isolation: mismatched hart_id misses");

  SetDomReq(0, 1, 0, 1, 5, 1, 1);  // wrong priv (S instead of M)
  dut->eval();
  rep->Check(dut->req_hit_o == 0, "isolation: mismatched priv misses (catches CROSS_PRIV_HIT)");

  SetDomReq(0, 3, 1, 1, 5, 1, 1);  // wrong virt V=1
  dut->eval();
  rep->Check(dut->req_hit_o == 0, "isolation: mismatched virt bit misses");

  SetDomReq(0, 3, 0, 2, 5, 1, 1);  // wrong vmid
  dut->eval();
  rep->Check(dut->req_hit_o == 0, "isolation: mismatched vmid misses");

  // Zero-scrubbing verification on inv_page_i & inv_l1_evict_i (catches NO_SCRUB)
  const uint32_t scrub_b4_page = dut->scrub_ctr_o;
  ClearInputs(dut);
  dut->page_mode_i    = 1;
  dut->inv_page_i     = 1;
  dut->inv_page_ppn_i = pa_p0b >> 12;
  Step(dut, clk);
  rep->Check(dut->scrub_ctr_o > scrub_b4_page,
             "zero-scrub: inv_page_i incremented scrub_ctr_o");
  bool page_scrubbed = true;
  for (int w = 0; w < 2; ++w) {
    ClearInputs(dut);
    dut->dbg_set_i = 0;
    dut->dbg_way_i = static_cast<uint8_t>(w);
    dut->eval();
    // Wait: pa_p16 is in one way and should remain untouched; the invalidated way must be valid=0 & data=0!
    if (!dut->dbg_valid_o && dut->dbg_data_w0_o != 0ULL) page_scrubbed = false;
  }
  rep->Check(page_scrubbed,
             "zero-scrub: inv_page_i zeroed data_mem_q of invalidated slot (catches NO_SCRUB)");

  // Now inv_l1_evict_i on pa_p16 and confirm ALL ways in set 0 are invalid & scrubbed to 0
  ClearInputs(dut);
  dut->page_mode_i       = 1;
  dut->inv_l1_evict_i    = 1;
  dut->inv_l1_evict_pa_i = pa_p16;
  Step(dut, clk);
  bool set0_all_scrubbed = true;
  for (int w = 0; w < 2; ++w) {
    ClearInputs(dut);
    dut->dbg_set_i = 0;
    dut->dbg_way_i = static_cast<uint8_t>(w);
    dut->eval();
    if (dut->dbg_valid_o != 0 || dut->dbg_data_w0_o != 0ULL) set0_all_scrubbed = false;
  }
  rep->Check(set0_all_scrubbed,
             "zero-scrub: inv_l1_evict_i cleared and zero-scrubbed all data words (catches NO_SCRUB)");

  // -------------------------------------------------------------------------
  // 7. Speculative fill refusal & spec_squash zero-scrub (catches SPEC_EVICT_COMMITTED)
  // -------------------------------------------------------------------------
  const uint64_t pa_s1_w0 = 0x80001000ULL;  // LPP set 1
  const uint64_t pa_s1_w1 = 0x80011000ULL;  // LPP set 1
  const uint64_t pa_s1_w2 = 0x80021000ULL;  // LPP set 1 (3rd page)
  ClearInputs(dut);
  SetDomFill(0, 3, 0, 0, 1, 1, 1, /*spec=*/0);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = pa_s1_w0;
  SetFillWord(dut->fill_data_i, 0, 0x1111222233334444ULL);
  Step(dut, clk);
  ClearInputs(dut);
  SetDomFill(0, 3, 0, 0, 1, 1, 1, /*spec=*/0);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = pa_s1_w1;
  SetFillWord(dut->fill_data_i, 0, 0x5555666677778888ULL);
  Step(dut, clk);

  const uint32_t ev_ref_b4 = dut->evict_refused_ctr_o;
  ClearInputs(dut);
  SetDomFill(0, 3, 0, 0, 1, 1, 1, /*spec=*/1);  // SPECULATIVE fill vs 2 COMMITTED ways
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = pa_s1_w2;
  SetFillWord(dut->fill_data_i, 0, 0x9999AAAABBBBCCCCULL);
  dut->eval();
  rep->Check(dut->fill_rejected_o == 1 && dut->fill_installed_o == 0 &&
                 dut->evict_refused_o == 1,
             "security: speculative fill refused when both ways hold committed lines (catches SPEC_EVICT_COMMITTED)");
  Step(dut, clk);
  rep->Check(dut->evict_refused_ctr_o > ev_ref_b4,
             "security: evict_refused_ctr_o incremented on refused speculative eviction");

  // Confirm BOTH committed lines remain resident and uncorrupted
  ClearInputs(dut);
  SetDomReq(0, 3, 0, 0, 1, 1, 1);
  dut->req_valid_i = 1;
  dut->req_pa_i    = pa_s1_w0;
  dut->eval();
  const bool c0_ok = (dut->req_hit_o == 1 && dut->req_data_o == 0x1111222233334444ULL);
  dut->req_pa_i = pa_s1_w1;
  dut->eval();
  rep->Check(c0_ok && dut->req_hit_o == 1 && dut->req_data_o == 0x5555666677778888ULL,
             "security: committed lines preserved after speculative eviction refusal");

  // Speculative install into empty set 3 + spec_squash_i zero-scrubs it
  const uint64_t pa_s3 = 0x80003000ULL;
  ClearInputs(dut);
  SetDomFill(0, 3, 0, 0, 1, 1, 1, /*spec=*/1);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = pa_s3;
  SetFillWord(dut->fill_data_i, 0, 0xFEEDFACECAFEBEEFULL);
  Step(dut, clk);
  ClearInputs(dut);
  dut->page_mode_i   = 1;
  dut->spec_squash_i = 1;
  Step(dut, clk);
  bool set3_scrubbed = true;
  for (int w = 0; w < 2; ++w) {
    ClearInputs(dut);
    dut->dbg_set_i = 3;
    dut->dbg_way_i = static_cast<uint8_t>(w);
    dut->eval();
    if (dut->dbg_valid_o != 0 || dut->dbg_spec_o != 0 || dut->dbg_data_w0_o != 0ULL) {
      set3_scrubbed = false;
    }
  }
  rep->Check(set3_scrubbed, "security: spec_squash_i zero-scrubbed speculative L0 entry");

  // -------------------------------------------------------------------------
  // 8. Pinned entry protection (catches MOSAIC_L0_MUTANT_IGNORE_PIN)
  // -------------------------------------------------------------------------
  const uint64_t pa_s2_w0 = 0x80002000ULL;  // LPP set 2
  const uint64_t pa_s2_w1 = 0x80012000ULL;  // LPP set 2
  const uint64_t pa_s2_w2 = 0x80022000ULL;  // LPP set 2 (3rd page)
  ClearInputs(dut);
  SetDomFill(0, 3, 0, 0, 1, 1, 1, 0);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = pa_s2_w0;
  SetFillWord(dut->fill_data_i, 0, 0x0101010101010101ULL);
  Step(dut, clk);
  ClearInputs(dut);
  SetDomFill(0, 3, 0, 0, 1, 1, 1, 0);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = pa_s2_w1;
  SetFillWord(dut->fill_data_i, 0, 0x0202020202020202ULL);
  Step(dut, clk);
  // Touch pa_s2_w1 so PLRU points to pa_s2_w0 (way 0) as victim
  ClearInputs(dut);
  SetDomReq(0, 3, 0, 0, 1, 1, 1);
  dut->req_valid_i = 1;
  dut->req_pa_i    = pa_s2_w1;
  Step(dut, clk);

  // Pin pa_s2_w0 while filling pa_s2_w2 -> MUST redirect eviction to pa_s2_w1!
  ClearInputs(dut);
  SetDomReq(0, 3, 0, 0, 1, 1, 1);
  dut->req_valid_i = 1;
  dut->req_pa_i    = pa_s2_w0;
  dut->req_pin_i   = 1;
  SetDomFill(0, 3, 0, 0, 1, 1, 1, 0);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = pa_s2_w2;
  SetFillWord(dut->fill_data_i, 0, 0x0303030303030303ULL);
  dut->eval();
  rep->Check(dut->fill_installed_o == 1 && dut->evict_valid_o == 1 &&
                 dut->evict_pa_line_o == (pa_s2_w1 >> 6),
             "security: pinned lookup entry protected from PLRU victim selection (catches IGNORE_PIN)");
  Step(dut, clk);

  ClearInputs(dut);
  SetDomReq(0, 3, 0, 0, 1, 1, 1);
  dut->req_valid_i = 1;
  dut->req_pa_i    = pa_s2_w0;
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->req_data_o == 0x0101010101010101ULL,
             "security: pinned entry pa_s2_w0 remained intact after concurrent fill");

  // 9. Clean committed-store in-place byte update on populated sectors vs unpopulated zero-scrub
  const uint64_t line9 = 0x80005000ULL;
  PopulateLine(dut, clk, line9, /*sector_mask=*/0x1, /*inst_gen=*/1, /*line_ver=*/1, 0x1122334455667788ULL);
  const uint32_t inv_before_upd = dut->inv_ctr_o;

  ClearInputs(dut);
  dut->req_valid_i       = 1;
  dut->req_pa_i          = line9;
  dut->req_size_i        = 3;
  dut->upd_store_i       = 1;
  dut->upd_store_pa_i    = line9;
  dut->upd_store_wdata_i = 0x00000000DEADBEEFULL;
  dut->upd_store_wstrb_i = 0x0F;
  dut->eval();
  rep->Check(dut->req_hit_o == 0 && dut->req_fallback_o == 1,
             "upd_store: same-cycle lookup misses conservatively during update");
  Step(dut, clk);

  ClearInputs(dut);
  dut->req_valid_i = 1;
  dut->req_pa_i    = line9;
  dut->req_size_i  = 3;
  dut->eval();
  const uint8_t hit_way9 = dut->req_hit_way_o;
  rep->Check(dut->req_hit_o == 1 && dut->req_data_o == 0x11223344DEADBEEFULL &&
                 dut->inv_ctr_o == inv_before_upd,
             "upd_store: populated sector updates bytes in-place without invalidation");

  // Unpopulated sector update must trigger full invalidation and zero-scrub
  ClearInputs(dut);
  dut->upd_store_i       = 1;
  dut->upd_store_pa_i    = line9 + 0x10;  // sector 1 (unpopulated)
  dut->upd_store_wdata_i = 0xCAFEBABE12345678ULL;
  dut->upd_store_wstrb_i = 0xFF;
  Step(dut, clk);

  ClearInputs(dut);
  dut->dbg_set_i = 0;
  dut->dbg_way_i = hit_way9;
  dut->eval();
  rep->Check(dut->dbg_valid_o == 0 && dut->dbg_data_w0_o == 0 &&
                 dut->inv_ctr_o == inv_before_upd + 1,
             "upd_store: unpopulated sector invalidates line and zero-scrubs word 0");

  // 10. Dual-read-port (2R1W) concurrent zero-wait hits, invalidation override & domain isolation
  Reset(dut, clk);
  const uint64_t line10a = 0x80006000ULL;
  const uint64_t line10b = 0x80006040ULL;
  ClearInputs(dut);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = line10a;
  for (int w = 0; w < 8; ++w) SetFillWord(dut->fill_data_i, w, 0x10A0000000000000ULL + uint64_t(w));
  Step(dut, clk);

  ClearInputs(dut);
  dut->fill_valid_i = 1;
  dut->fill_pa_i    = line10b;
  for (int w = 0; w < 8; ++w) SetFillWord(dut->fill_data_i, w, 0x20B0000000000000ULL + uint64_t(w));
  Step(dut, clk);

  // Concurrent hits on two different lines & words
  const uint32_t hits_before_10 = dut->hit_ctr_o;
  ClearInputs(dut);
  dut->req_valid_i  = 1;
  dut->req_pa_i     = line10a + 16;  // word 2
  dut->req_size_i   = 3;
  dut->req2_valid_i = 1;
  dut->req2_pa_i    = line10b + 24;  // word 3
  dut->req2_size_i  = 3;
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->req_data_o == 0x10A0000000000002ULL &&
                 dut->req2_hit_o == 1 && dut->req2_data_o == 0x20B0000000000003ULL,
             "2R1W: concurrent Port 0 & Port 1 hits return independent exact 64-bit words");
  Step(dut, clk);
  rep->Check(dut->hit_ctr_o == hits_before_10 + 2,
             "2R1W: concurrent dual hit increments hit_ctr_o by +2");

  // Port 1 same-line concurrent hit + Port 1 cross-domain rejection + store inv override
  ClearInputs(dut);
  dut->req_valid_i  = 1;
  dut->req_pa_i     = line10a + 8;
  dut->req2_valid_i = 1;
  dut->req2_pa_i    = line10a + 32;
  dut->req2_asid_i  = 99;  // mismatch!
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->req2_hit_o == 0 && dut->req2_fallback_o == 1,
             "2R1W: Port 1 cross-ASID lookup is rejected while Port 0 hits");

  ClearInputs(dut);
  dut->req_valid_i   = 1;
  dut->req_pa_i      = line10a + 8;
  dut->req2_valid_i  = 1;
  dut->req2_pa_i     = line10b + 8;
  dut->inv_store_i   = 1;
  dut->inv_store_pa_i = line10b;  // invalidates Port 1 line only
  dut->eval();
  rep->Check(dut->req_hit_o == 1 && dut->req2_hit_o == 0 && dut->req2_fallback_o == 1,
             "2R1W: inv_store_i overrides same-cycle Port 1 hit without blocking unrelated Port 0");
  Step(dut, clk);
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
  Vmosaic_tile_l0 dut;

  RunTileL0Suite(&dut, &clk, &reporter);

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
