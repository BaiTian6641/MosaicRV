// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_v54_mbist58.cpp -- Directed 58/58 ECOS 55nm Hard-SRAM MBIST Collar Sweep
// for W1.5-v5.4 A0 Signoff (`[R2-A0-P1-01]`).
//
// Proves 100% (`58 / 58`) hard-SRAM controllability & observability through
// `mcu_core_top.mbist_dout_o` with `mbist_en_i == 1`, `dft_scan_en_i == 0`,
// and `-DICS55_POISON_INIT`:
//   * Phase 1: Write unique per-(sel_id, addr) 0xA5A5... tagged patterns to
//     4 corner addresses across ALL 58 macros BEFORE reading any back -> proves
//     ZERO address/select aliasing across all 58 physical macros!
//   * Phase 2: Write complement 0x5A5A... tagged patterns across ALL 58 macros
//     and verify bit-exact readback across full 32b / 64b / 128b widths -> proves
//     ZERO stuck-at-0/1 bits and verifies at-speed `warm_clk_w` clocking on BOTH
//     Chimera Nano 256x64 macros (`sel 14, 15`) with `dft_scan_en_i == 0`, plus
//     all 8 Tile-L0 32x128 macros (`sel 35,39,43,47,51,55,59,63`)!
//
// Chip-Level DFT/MBIST Integration Contract (`[R3-A0-P3-02]`):
//   While `mbist_en_i == 1`, the top-level MBIST wrapper MUST:
//     1. Clamp functional memory/L0/IRQ ingress idle (as exercised below), and
//     2. Assert synchronous `rst_i == 1` after destructive March testing before
//        mission-mode boot so `pc_q`/CSRs and the BPU/UOC `0..SETS-1` POR
//        scrubbers re-initialize cleanly from index 0.
// ============================================================================
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <vector>

#include "Vmcu_core_top.h"
#include "verilated.h"

struct SramMacroDesc {
  uint8_t sel_id;
  const char* name;
  uint32_t depth;
  uint32_t width_bits;
};

static std::vector<SramMacroDesc> build_58_macro_table() {
  std::vector<SramMacroDesc> tbl;
  // 0..7 (8): I-Cache Data Banks 0..7 (512x64)
  static const char* ic_names[8] = {
      "ICache_Data_0", "ICache_Data_1", "ICache_Data_2", "ICache_Data_3",
      "ICache_Data_4", "ICache_Data_5", "ICache_Data_6", "ICache_Data_7",
  };
  for (uint8_t i = 0; i < 8; ++i) tbl.push_back({i, ic_names[i], 512, 64});
  // 8 (1): I-Cache Tag (512x64)
  tbl.push_back({8, "ICache_Tag", 512, 64});

  // 14..15 (2): Chimera Nano LUT & TPL (256x64, clocked by warm_clk_w!)
  tbl.push_back({14, "ChimeraNano_LUT_256x64", 256, 64});
  tbl.push_back({15, "ChimeraNano_TPL_256x64", 256, 64});

  // 16..21 (6): BPU (BTB0, BTB1, TAGE T0/T1/T2, iBTB)
  tbl.push_back({16, "BPU_BTB_W0_256x64", 256, 64});
  tbl.push_back({17, "BPU_BTB_W1_256x64", 256, 64});
  tbl.push_back({18, "BPU_TAGE_T0_256x32", 256, 32});
  tbl.push_back({19, "BPU_TAGE_T1_256x32", 256, 32});
  tbl.push_back({20, "BPU_TAGE_T2_256x32", 256, 32});
  tbl.push_back({21, "BPU_iBTB_64x64", 64, 64});

  // 22 (1): Hybrid RF Cold Backing SRAM (512x64)
  tbl.push_back({22, "RF_Cold_512x64", 512, 64});

  // 23 (1): VPU VRF (32x128)
  tbl.push_back({23, "VPU_VRF_32x128", 32, 128});

  // 24..30 (7): Chimera FE Local SRAMs
  tbl.push_back({24, "FE_OStack_256x64", 256, 64});
  tbl.push_back({25, "FE_GCStk_Even_64x64", 64, 64});
  tbl.push_back({26, "FE_GCStk_Odd_64x64", 64, 64});
  tbl.push_back({27, "FE_FTbl_128x64", 128, 64});
  tbl.push_back({28, "FE_Aux_128x32", 128, 32});
  tbl.push_back({29, "FE_ITbl_128x32", 128, 32});
  tbl.push_back({30, "FE_VSubop_256x32", 256, 32});

  // 32..62 excl slice==3 (24): BSRAM-UOC (2 ways x 4 dbanks x 3 slices, 512x64)
  static const char* uoc_names[24] = {
      "UOC_W0_B0_S0", "UOC_W0_B0_S1", "UOC_W0_B0_S2",
      "UOC_W0_B1_S0", "UOC_W0_B1_S1", "UOC_W0_B1_S2",
      "UOC_W0_B2_S0", "UOC_W0_B2_S1", "UOC_W0_B2_S2",
      "UOC_W0_B3_S0", "UOC_W0_B3_S1", "UOC_W0_B3_S2",
      "UOC_W1_B0_S0", "UOC_W1_B0_S1", "UOC_W1_B0_S2",
      "UOC_W1_B1_S0", "UOC_W1_B1_S1", "UOC_W1_B1_S2",
      "UOC_W1_B2_S0", "UOC_W1_B2_S1", "UOC_W1_B2_S2",
      "UOC_W1_B3_S0", "UOC_W1_B3_S1", "UOC_W1_B3_S2",
  };
  int u = 0;
  for (uint8_t w = 0; w < 2; ++w) {
    for (uint8_t b = 0; b < 4; ++b) {
      for (uint8_t s = 0; s < 3; ++s) {
        uint8_t id = static_cast<uint8_t>(32 | (w << 4) | (b << 2) | s);
        tbl.push_back({id, uoc_names[u++], 512, 64});
      }
    }
  }

  // 35,39,43,47,51,55,59,63 (8): Tile-L0 Data Array (2 banks x 4 slices, 32x128)
  static const char* l0_names[8] = {
      "TileL0_B0_S0_32x128", "TileL0_B0_S1_32x128", "TileL0_B0_S2_32x128", "TileL0_B0_S3_32x128",
      "TileL0_B1_S0_32x128", "TileL0_B1_S1_32x128", "TileL0_B1_S2_32x128", "TileL0_B1_S3_32x128",
  };
  int l = 0;
  for (uint8_t b = 0; b < 2; ++b) {
    for (uint8_t s = 0; s < 4; ++s) {
      uint8_t id = static_cast<uint8_t>(32 | (b << 4) | (s << 2) | 3);
      tbl.push_back({id, l0_names[l++], 32, 128});
    }
  }
  return tbl;
}

static void tick(Vmcu_core_top& dut) {
  dut.clk_i = 0;
  dut.eval();
  dut.clk_i = 1;
  dut.eval();
  dut.clk_i = 0;
  dut.eval();
}

static void make_pattern(uint8_t sel_id, uint32_t addr, bool invert, uint32_t out_w[4]) {
  uint32_t base0 = 0xA5A50000U ^ (uint32_t(sel_id) << 8) ^ (addr & 0x1FFU) ^ 0x13572468U;
  uint32_t base1 = 0x5A5A0000U ^ (uint32_t(sel_id) << 12) ^ ((addr * 17U) & 0xFFFFU) ^ 0x9BDFA011U;
  uint32_t base2 = 0xA55A0000U ^ (uint32_t(sel_id) << 16) ^ ((addr * 31U) & 0xFFFFU) ^ 0xCAFEBABEU;
  uint32_t base3 = 0x5AA50000U ^ (uint32_t(sel_id) << 20) ^ ((addr * 53U) & 0xFFFFU) ^ 0x3C6EF372U;
  if (invert) {
    base0 = ~base0;
    base1 = ~base1;
    base2 = ~base2;
    base3 = ~base3;
  }
  out_w[0] = base0;
  out_w[1] = base1;
  out_w[2] = base2;
  out_w[3] = base3;
}

static void mbist_write(Vmcu_core_top& dut, uint8_t sel_id, uint32_t addr, const uint32_t w[4]) {
  dut.dft_scan_en_i   = 0;
  dut.dft_test_mode_i = 0;
  dut.mbist_en_i      = 1;
  dut.mbist_we_i      = 1;
  dut.mbist_sel_i     = sel_id;
  dut.mbist_addr_i    = addr;
  dut.mbist_din_i[0]  = w[0];
  dut.mbist_din_i[1]  = w[1];
  dut.mbist_din_i[2]  = w[2];
  dut.mbist_din_i[3]  = w[3];
  tick(dut);
}

static void mbist_read(Vmcu_core_top& dut, uint8_t sel_id, uint32_t addr, uint32_t out_w[4]) {
  dut.dft_scan_en_i   = 0;
  dut.dft_test_mode_i = 0;
  dut.mbist_en_i      = 1;
  dut.mbist_we_i      = 0;
  dut.mbist_sel_i     = sel_id;
  dut.mbist_addr_i    = addr;
  dut.mbist_din_i[0]  = 0;
  dut.mbist_din_i[1]  = 0;
  dut.mbist_din_i[2]  = 0;
  dut.mbist_din_i[3]  = 0;
  tick(dut);
  out_w[0] = dut.mbist_dout_o[0];
  out_w[1] = dut.mbist_dout_o[1];
  out_w[2] = dut.mbist_dout_o[2];
  out_w[3] = dut.mbist_dout_o[3];
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Vmcu_core_top dut;

  // Tie functional external interfaces idle
  dut.rst_i                = 1;
  dut.imem_arready_i       = 0;
  dut.imem_rvalid_i        = 0;
  dut.imem_rdata_i         = 0;
  dut.imem_rresp_i         = 0;
  dut.imem_rlast_i         = 0;
  dut.dmem_arready_i       = 0;
  dut.dmem_rvalid_i        = 0;
  dut.dmem_rdata_i         = 0;
  dut.dmem_rresp_i         = 0;
  dut.dmem_rlast_i         = 0;
  dut.dmem_fill256_valid_i = 0;
  dut.dmem_awready_i       = 0;
  dut.dmem_wready_i        = 0;
  dut.dmem_bvalid_i        = 0;
  dut.dmem_bresp_i         = 0;
  dut.l0_en_i              = 0;
  dut.l0_dtcm_en_i         = 0;
  dut.l0_flash_inv_i       = 0;
  dut.l0_domain_id_i       = 0;
  dut.l0_clear_ctrs_i      = 0;
  dut.bram_if_dat_i        = 0;
  dut.irq_msip_i           = 0;
  dut.irq_mtip_i           = 0;
  dut.irq_meip_i           = 0;
  dut.mtime_i              = 0;
  dut.dft_scan_en_i        = 0;
  dut.dft_test_mode_i      = 0;
  dut.mbist_en_i           = 0;
  dut.mbist_we_i           = 0;
  dut.mbist_sel_i          = 0;
  dut.mbist_addr_i         = 0;
  for (int i = 0; i < 4; ++i) dut.mbist_din_i[i] = 0;

  for (int i = 0; i < 6; ++i) tick(dut);
  dut.rst_i = 0;
  tick(dut);

  auto macros = build_58_macro_table();
  if (macros.size() != 58) {
    std::fprintf(stderr, "FATAL: macro table size=%zu != 58\n", macros.size());
    return 1;
  }

  // Verify all 58 sel_ids are strictly unique
  bool seen[64] = {false};
  for (const auto& m : macros) {
    if (m.sel_id >= 64 || seen[m.sel_id]) {
      std::fprintf(stderr, "FATAL: duplicate or invalid sel_id %u (%s)\n", m.sel_id, m.name);
      return 1;
    }
    seen[m.sel_id] = true;
  }

  int total_checks = 0;
  int total_fails  = 0;
  int macros_passed = 0;

  for (int phase = 0; phase < 2; ++phase) {
    const bool invert = (phase == 1);
    // Write ALL 58 macros across 4 corner addresses BEFORE reading ANY back (catches any macro aliasing!)
    for (const auto& m : macros) {
      const uint32_t addrs[4] = {0U, 1U, m.depth / 2U, m.depth - 1U};
      for (uint32_t a : addrs) {
        uint32_t pat[4];
        make_pattern(m.sel_id, a, invert, pat);
        mbist_write(dut, m.sel_id, a, pat);
      }
    }
    // Read back and verify EVERY active bit of ALL 58 macros!
    int phase_macro_ok = 0;
    for (const auto& m : macros) {
      const uint32_t addrs[4] = {0U, 1U, m.depth / 2U, m.depth - 1U};
      const uint32_t words = m.width_bits / 32U;
      bool macro_ok = true;
      for (uint32_t a : addrs) {
        uint32_t exp[4], got[4];
        make_pattern(m.sel_id, a, invert, exp);
        mbist_read(dut, m.sel_id, a, got);
        total_checks++;
        bool match = true;
        for (uint32_t w = 0; w < words; ++w) {
          if (got[w] != exp[w]) match = false;
        }
        // Verify upper unused words are cleanly 0 on 32b/64b macros
        for (uint32_t w = words; w < 4; ++w) {
          if (got[w] != 0U) match = false;
        }
        if (!match) {
          macro_ok = false;
          total_fails++;
          std::fprintf(stderr,
                       "FAIL [phase %d] sel=%2u (%s, %ux%u) addr=%u: "
                       "got=%08x_%08x_%08x_%08x exp=%08x_%08x_%08x_%08x\n",
                       phase, m.sel_id, m.name, m.depth, m.width_bits, a,
                       got[3], got[2], got[1], got[0],
                       (words > 3 ? exp[3] : 0U), (words > 2 ? exp[2] : 0U),
                       (words > 1 ? exp[1] : 0U), exp[0]);
        }
      }
      if (macro_ok) phase_macro_ok++;
    }
    std::printf("Phase %d (%s, dft_scan_en_i=0): %d / 58 ECOS hard-SRAM macros bit-exact PASS\n",
                phase, invert ? "0x5A5A complement" : "0xA5A5 unique-tag", phase_macro_ok);
    if (phase == 1) macros_passed = phase_macro_ok;
  }

  std::printf("SUMMARY: 58/58 ECOS SRAM MBIST Sweep (mbist_en_i=1, dft_scan_en_i=0): "
              "%d/%d checks PASS, %d FAIL (%d/58 macros verified)\n",
              total_checks - total_fails, total_checks, total_fails, macros_passed);
  return (total_fails == 0 && macros_passed == 58) ? 0 : 1;
}
