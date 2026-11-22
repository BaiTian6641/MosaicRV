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
  dut->req_valid_i           = 0;
  dut->req_pa_i              = 0;
  dut->req_size_i            = 3;
  dut->req_line_inst_gen_i   = 1;
  dut->req_line_ver_i        = 1;
  dut->req_perm_gen_i        = 1;
  dut->req_asid_i            = 1;
  dut->req_owner_gen_i       = 1;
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
  for (int w = 0; w < 8; ++w) {
    SetFillWord(dut->fill_data_i, w, 0);
  }
  dut->inv_store_i           = 0;
  dut->inv_store_pa_i        = 0;
  dut->inv_amo_i             = 0;
  dut->inv_amo_pa_i          = 0;
  dut->inv_snoop_i           = 0;
  dut->inv_snoop_pa_i        = 0;
  dut->inv_cmo_i             = 0;
  dut->inv_cmo_pa_i          = 0;
  dut->inv_context_i         = 0;
  dut->inv_context_by_asid_i = 0;
  dut->inv_context_asid_i    = 0;
  dut->inv_all_i             = 0;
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
