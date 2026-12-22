// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w26_core_cfg_hash.cpp
// Wave 26 Track 2B (P1-VER-01) ELAB_CFG_HASH Completeness Verification:
//   Compiled against live `Vw4_chimera_mpu_top` elaborated with
//   `-DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD -DW4_ENFORCE_CFG_HASH`
//   and `-GEXPECTED_CFG_HASH=64'h5bb15599ff778996`.
//   1. Proves `geom_sku_match_o == 1` (`SKU_GEOM_MATCH && CFG_HASH_MATCH`),
//      `product_id_o == 0x57344D50`, `product_sku_o == kSkuEnumVal`, and every
//      exposed geometry output matches `w4_sku_expected`.
//   2. Proves the canonical `w4_sku_expected` header exposes the 4 newly
//      hashed parameters (`kSyncPredSram`, `kEnableTileL0`, `kBtbEntries`,
//      `kRasEntries`) and that `kHwCfgHash64 == 0x5bb15599ff778996ULL`
//      strictly replaces legacy pre-P1-VER-01 hash `0x75b80555d788dd1fULL`.
// ============================================================================

#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <memory>

#include "Vw4_chimera_mpu_top.h"
#include "w4_sku_expected.h"

double sc_time_stamp() { return 0.0; }

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto dut = std::make_unique<Vw4_chimera_mpu_top>();
  dut->clk_i  = 0;
  dut->rst_ni = 0;
  dut->eval();

  int pass = 0, fail = 0;
  auto chk = [&](bool cond, const char* msg) {
    if (cond) {
      ++pass;
      std::printf("  [PASS] %s\n", msg);
    } else {
      ++fail;
      std::fprintf(stderr, "  [FAIL] %s\n", msg);
    }
  };

  std::printf("=== P1-VER-01 ELAB_CFG_HASH Completeness Check (%s) ===\n",
              w4_sku_expected::kSkuName);
  std::printf("  Manifest kHwCfgHash64  = 0x%016llx\n",
              static_cast<unsigned long long>(w4_sku_expected::kHwCfgHash64));
  std::printf("  sync_pred=%u tile_l0=%u btb=%u ras=%u\n",
              w4_sku_expected::kSyncPredSram,
              w4_sku_expected::kEnableTileL0,
              w4_sku_expected::kBtbEntries,
              w4_sku_expected::kRasEntries);

  chk(dut->product_id_o == 0x57344D50U, "product_id_o == 0x57344D50 ('W4MP')");
  chk(dut->product_sku_o == w4_sku_expected::kSkuEnumVal, "product_sku_o matches SKU enum");
  chk(dut->geom_sku_match_o == 1U, "geom_sku_match_o == 1 (SKU_GEOM_MATCH && CFG_HASH_MATCH)");
  chk(dut->geom_decode_w_o == w4_sku_expected::kDecodeWidth &&
      dut->geom_rename_w_o == w4_sku_expected::kRenameWidth &&
      dut->geom_retire_w_o == w4_sku_expected::kRetireWidth &&
      dut->geom_rob_n_o    == w4_sku_expected::kRobEntries &&
      dut->geom_prf_n_o    == w4_sku_expected::kPrfEntries &&
      dut->geom_lq_n_o     == w4_sku_expected::kLqEntries &&
      dut->geom_sq_n_o     == w4_sku_expected::kSqEntries &&
      dut->geom_lsu_n_o    == w4_sku_expected::kLsuUnits &&
      dut->geom_fpu_n_o    == w4_sku_expected::kFpuUnits &&
      dut->geom_vpu_lanes_o == w4_sku_expected::kVpuLanes,
      "All RTL geometry ports match gen_product_manifest w4_sku_expected");
  chk(w4_sku_expected::kHwCfgHash64 == 0x5bb15599ff778996ULL,
      "gen_product_manifest kHwCfgHash64 == 0x5bb15599ff778996 (locked via -DW4_ENFORCE_CFG_HASH)");
  chk(w4_sku_expected::kHwCfgHash64 != 0x75b80555d788dd1fULL,
      "New ELAB_CFG_HASH strictly replaces legacy pre-P1-VER-01 hash 0x75b80555d788dd1f");
  chk(w4_sku_expected::kSyncPredSram == 1U && w4_sku_expected::kEnableTileL0 == 1U &&
      w4_sku_expected::kBtbEntries == 128U && w4_sku_expected::kRasEntries == 16U,
      "W4_STD_PROD exports expected SYNC_PRED_SRAM=1, ENABLE_TILE_L0=1, BTB=128, RAS=16");

  std::printf("tb_w26_core_cfg_hash: %d PASS, %d FAIL\n", pass, fail);
  return (fail == 0) ? 0 : 1;
}
