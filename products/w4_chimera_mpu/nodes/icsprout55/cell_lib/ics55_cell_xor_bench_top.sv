// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_cell_xor_bench_top.sv
// Simulation & Trace-Benchmark Top Harness instantiating:
//   - All 5 ICsprout55 9T primitives in dual mode (`USE_ICS55_CELLS=0` vs `1`)
//   - `mosaic_xor_fe_iq_comp` (full 32-slot, 4-wide compressed FE/IQ)
//   - `mosaic_rob_pc_comp` (full 128-entry, 8-page + 2-FB + 8-ckpt ROB PC)
// Driven live by `archive/sim_prototypes/tb_w24_ics55_cell_xor_bench.cpp` with real RV64 ELFs
// and `risc64_fixed32_v2` guest container traces.
// ============================================================================

`ifndef ICS55_CELL_XOR_BENCH_TOP_SV_
`define ICS55_CELL_XOR_BENCH_TOP_SV_

`default_nettype none

module ics55_cell_xor_bench_top (
    input  logic         clk_i,
    input  logic         rst_i,

    // --- 5 Cell-Lib Primitives Dual-Mode Verification Ports ---
    input  logic [63:0]  cell_a_i,
    input  logic [63:0]  cell_b_i,
    input  logic [63:0]  cell_c_i,
    input  logic [63:0]  cell_d_i,
    input  logic         cell_cin_i,
    input  logic [15:0]  cell_mask_i,
    input  logic [15:0]  cell_req_i,
    input  logic [89:0]  cell_tag_a_i,
    input  logic [89:0]  cell_tag_b_i,
    input  logic         cell_tag_valid_i,
    input  logic         icg_clk_i,
    input  logic         icg_rst_ni,
    input  logic         icg_en_i,
    input  logic         icg_te_i,
    output logic         cell_all_equiv_o,
    output logic         icg_gclk_behav_o,
    output logic         icg_gclk_ics55_o,

    // --- mosaic_xor_fe_iq_comp (32-slot, 4-wide) ---
    input  logic         iq_push_valid_i,
    input  logic [2:0]   iq_push_count_i,
    input  logic [255:0] iq_push_pc_i,
    input  logic [127:0] iq_push_insn_i,
    input  logic [11:0]  iq_push_len_i,
    output logic         iq_push_ready_o,
    input  logic [2:0]   iq_pop_count_i,
    output logic [3:0]   iq_out_valid_o,
    output logic [255:0] iq_out_pc_o,
    output logic [127:0] iq_out_insn_o,
    output logic [11:0]  iq_out_len_o,
    input  logic         iq_flush_i,
    input  logic         iq_hold_i,
    output logic [5:0]   iq_used_slots_o,
    output logic [5:0]   iq_bundle_count_o,
    output logic         iq_empty_o,
    output logic         iq_full_o,
    output logic [2:0]   iq_last_enc_mode_o,
    output logic [31:0]  iq_stat_compressed_bundles_o,
    output logic [31:0]  iq_stat_raw_bypass_bundles_o,
    output logic [31:0]  iq_stat_saved_bits_o,
    output logic [31:0]  iq_stat_toggle_reduced_bits_o,
    output logic [31:0]  iq_stat_raw_bus_toggles_o,
    output logic [31:0]  iq_stat_comp_bus_toggles_o,

    // --- mosaic_rob_pc_comp (128-entry, 8-page + 2-FB + 8-ckpt) ---
    input  logic         rob_alloc_valid_i,
    input  logic [2:0]   rob_alloc_count_i,
    input  logic [255:0] rob_alloc_pc_i,
    output logic         rob_alloc_ready_o,
    output logic [27:0]  rob_alloc_idx_o,
    input  logic         rob_retire_valid_i,
    input  logic [2:0]   rob_retire_count_i,
    output logic [3:0]   rob_retire_ok_o,
    output logic [255:0] rob_retire_pc_o,
    input  logic [6:0]   rob_exc_rd_idx_i,
    output logic         rob_exc_rd_valid_o,
    output logic [63:0]  rob_exc_rd_pc_o,
    input  logic         rob_ckpt_alloc_valid_i,
    input  logic [2:0]   rob_ckpt_alloc_id_i,
    input  logic [63:0]  rob_ckpt_alloc_rec_pc_i,
    output logic         rob_ckpt_alloc_ready_o,
    input  logic         rob_ckpt_free_valid_i,
    input  logic [2:0]   rob_ckpt_free_id_i,
    input  logic         rob_rollback_valid_i,
    input  logic [2:0]   rob_rollback_ckpt_id_i,
    output logic         rob_rollback_ok_o,
    output logic [63:0]  rob_rollback_rec_pc_o,
    input  logic         rob_flush_i,
    output logic [7:0]   rob_occupancy_o,
    output logic [3:0]   rob_active_pages_o,
    output logic [31:0]  rob_stat_total_allocs_o,
    output logic [31:0]  rob_stat_page_hits_o,
    output logic [31:0]  rob_stat_fallback_allocs_o,
    output logic [31:0]  rob_stat_table_stalls_o
);

  // 1. CSA42 (64b)
  logic [63:0] csa_s0, csa_c0, csa_s1, csa_c1;
  logic        csa_co0, csa_co1;
  logic [65:0] csa_f0, csa_f1;

  ics55_csa42_vec #(.W(64), .USE_ICS55_CELLS(1'b0), .VT_CLASS(0)) u_csa_ref (
      .a_i(cell_a_i), .b_i(cell_b_i), .c_i(cell_c_i), .d_i(cell_d_i), .cin_i(cell_cin_i),
      .csa_sum_o(csa_s0), .csa_carry_o(csa_c0), .csa_cout_o(csa_co0), .final_sum_o(csa_f0)
  );
  ics55_csa42_vec #(.W(64), .USE_ICS55_CELLS(1'b1), .VT_CLASS(1)) u_csa_dut (
      .a_i(cell_a_i), .b_i(cell_b_i), .c_i(cell_c_i), .d_i(cell_d_i), .cin_i(cell_cin_i),
      .csa_sum_o(csa_s1), .csa_carry_o(csa_c1), .csa_cout_o(csa_co1), .final_sum_o(csa_f1)
  );

  // 2. Prefix viota / popcount (16b)
  logic [79:0] viota0, viota1;
  logic [4:0]  pop0, pop1;
  ics55_prefix_viota_popcnt #(.W(16), .USE_ICS55_CELLS(1'b0), .VT_CLASS(0)) u_viota_ref (
      .mask_i(cell_mask_i), .viota_o(viota0), .popcnt_o(pop0)
  );
  ics55_prefix_viota_popcnt #(.W(16), .USE_ICS55_CELLS(1'b1), .VT_CLASS(2)) u_viota_dut (
      .mask_i(cell_mask_i), .viota_o(viota1), .popcnt_o(pop1)
  );

  // 3. AOI Picker Select (16-entry find-first-2)
  logic        any0, any1, g0v0, g0v1, g1v0, g1v1;
  logic [15:0] g0oh0, g0oh1, g1oh0, g1oh1;
  logic [3:0]  g0i0, g0i1, g1i0, g1i1;
  ics55_aoi_picker_select #(.N(16), .USE_ICS55_CELLS(1'b0), .VT_CLASS(1)) u_pick_ref (
      .req_i(cell_req_i), .any_req_o(any0),
      .gnt0_valid_o(g0v0), .gnt0_oh_o(g0oh0), .gnt0_idx_o(g0i0),
      .gnt1_valid_o(g1v0), .gnt1_oh_o(g1oh0), .gnt1_idx_o(g1i0)
  );
  ics55_aoi_picker_select #(.N(16), .USE_ICS55_CELLS(1'b1), .VT_CLASS(1)) u_pick_dut (
      .req_i(cell_req_i), .any_req_o(any1),
      .gnt0_valid_o(g0v1), .gnt0_oh_o(g0oh1), .gnt0_idx_o(g0i1),
      .gnt1_valid_o(g1v1), .gnt1_oh_o(g1oh1), .gnt1_idx_o(g1i1)
  );

  // 4. Wide XNOR Tag Comparator (64b & 90b)
  logic m64_0, m64_1, m90_0, m90_1;
  ics55_xnor_tag_cmp #(.TAG_W(64), .USE_ICS55_CELLS(1'b0), .VT_CLASS(1)) u_t64_ref (
      .tag_a_i(cell_tag_a_i[63:0]), .tag_b_i(cell_tag_b_i[63:0]),
      .valid_i(cell_tag_valid_i), .match_o(m64_0)
  );
  ics55_xnor_tag_cmp #(.TAG_W(64), .USE_ICS55_CELLS(1'b1), .VT_CLASS(1)) u_t64_dut (
      .tag_a_i(cell_tag_a_i[63:0]), .tag_b_i(cell_tag_b_i[63:0]),
      .valid_i(cell_tag_valid_i), .match_o(m64_1)
  );
  ics55_xnor_tag_cmp #(.TAG_W(90), .USE_ICS55_CELLS(1'b0), .VT_CLASS(0)) u_t90_ref (
      .tag_a_i(cell_tag_a_i), .tag_b_i(cell_tag_b_i),
      .valid_i(cell_tag_valid_i), .match_o(m90_0)
  );
  ics55_xnor_tag_cmp #(.TAG_W(90), .USE_ICS55_CELLS(1'b1), .VT_CLASS(0)) u_t90_dut (
      .tag_a_i(cell_tag_a_i), .tag_b_i(cell_tag_b_i),
      .valid_i(cell_tag_valid_i), .match_o(m90_1)
  );

  // 5. Multi-VT ICG
  ics55_multi_vt_icg #(.USE_ICS55_CELLS(1'b0), .VT_CLASS(0), .DRIVE(2)) u_icg_ref (
      .clk_i(icg_clk_i), .rst_ni(icg_rst_ni), .en_i(icg_en_i), .test_en_i(icg_te_i),
      .gclk_o(icg_gclk_behav_o)
  );
  ics55_multi_vt_icg #(.USE_ICS55_CELLS(1'b1), .VT_CLASS(0), .DRIVE(2)) u_icg_dut (
      .clk_i(icg_clk_i), .rst_ni(icg_rst_ni), .en_i(icg_en_i), .test_en_i(icg_te_i),
      .gclk_o(icg_gclk_ics55_o)
  );

  assign cell_all_equiv_o =
      (csa_s0 == csa_s1) && (csa_c0 == csa_c1) && (csa_co0 == csa_co1) && (csa_f0 == csa_f1) &&
      (viota0 == viota1) && (pop0 == pop1) &&
      (any0 == any1) && (g0v0 == g0v1) && (g0oh0 == g0oh1) && (g0i0 == g0i1) &&
      (g1v0 == g1v1) && (g1oh0 == g1oh1) && (g1i0 == g1i1) &&
      (m64_0 == m64_1) && (m90_0 == m90_1);

  // 6. XOR-Catalyst Compressed 4-Wide FE/IQ (32 half-slots = up to 31 bundles / 124 insns)
  //    ENABLE_TELEMETRY=1 in simulation bench for hardware toggle counters (0 in synthesis).
  mosaic_xor_fe_iq_comp #(
      .NUM_SLOTS(32), .NUM_ANCHORS(16), .NUM_PAGES(4), .RAW_PC_SLOTS(2), .XLEN(64),
      .ENABLE_TELEMETRY(1'b1)
  ) u_iq (
      .clk_i                     (clk_i),
      .rst_i                     (rst_i),
      .push_valid_i              (iq_push_valid_i),
      .push_count_i              (iq_push_count_i),
      .push_pc_i                 (iq_push_pc_i),
      .push_insn_i               (iq_push_insn_i),
      .push_len_i                (iq_push_len_i),
      .push_ready_o              (iq_push_ready_o),
      .pop_count_i               (iq_pop_count_i),
      .out_valid_o               (iq_out_valid_o),
      .out_pc_o                  (iq_out_pc_o),
      .out_insn_o                (iq_out_insn_o),
      .out_len_o                 (iq_out_len_o),
      .flush_i                   (iq_flush_i),
      .hold_i                    (iq_hold_i),
      .used_slots_o              (iq_used_slots_o),
      .bundle_count_o            (iq_bundle_count_o),
      .empty_o                   (iq_empty_o),
      .full_o                    (iq_full_o),
      .last_enc_mode_o           (iq_last_enc_mode_o),
      .stat_compressed_bundles_o (iq_stat_compressed_bundles_o),
      .stat_raw_bypass_bundles_o (iq_stat_raw_bypass_bundles_o),
      .stat_saved_bits_o         (iq_stat_saved_bits_o),
      .stat_toggle_reduced_bits_o(iq_stat_toggle_reduced_bits_o),
      .stat_raw_bus_toggles_o    (iq_stat_raw_bus_toggles_o),
      .stat_comp_bus_toggles_o   (iq_stat_comp_bus_toggles_o)
  );

  // 7. Page-Table-Factored + XOR-Delta Compressed 128-Entry ROB PC Store
  mosaic_rob_pc_comp #(
      .ROB_ENTRIES(128), .NUM_PAGES(8), .NUM_FB_PAGES(2), .NUM_CKPTS(8), .XLEN(64)
  ) u_rob (
      .clk_i                  (clk_i),
      .rst_i                  (rst_i),
      .alloc_valid_i          (rob_alloc_valid_i),
      .alloc_count_i          (rob_alloc_count_i),
      .alloc_pc_i             (rob_alloc_pc_i),
      .alloc_ready_o          (rob_alloc_ready_o),
      .alloc_idx_o            (rob_alloc_idx_o),
      .retire_valid_i         (rob_retire_valid_i),
      .retire_count_i         (rob_retire_count_i),
      .retire_ok_o            (rob_retire_ok_o),
      .retire_pc_o            (rob_retire_pc_o),
      .exc_rd_idx_i           (rob_exc_rd_idx_i),
      .exc_rd_valid_o         (rob_exc_rd_valid_o),
      .exc_rd_pc_o            (rob_exc_rd_pc_o),
      .ckpt_alloc_valid_i     (rob_ckpt_alloc_valid_i),
      .ckpt_alloc_id_i        (rob_ckpt_alloc_id_i),
      .ckpt_alloc_rec_pc_i    (rob_ckpt_alloc_rec_pc_i),
      .ckpt_alloc_ready_o     (rob_ckpt_alloc_ready_o),
      .ckpt_free_valid_i      (rob_ckpt_free_valid_i),
      .ckpt_free_id_i         (rob_ckpt_free_id_i),
      .rollback_valid_i       (rob_rollback_valid_i),
      .rollback_ckpt_id_i     (rob_rollback_ckpt_id_i),
      .rollback_ok_o          (rob_rollback_ok_o),
      .rollback_rec_pc_o      (rob_rollback_rec_pc_o),
      .flush_i                (rob_flush_i),
      .occupancy_o            (rob_occupancy_o),
      .active_pages_o         (rob_active_pages_o),
      .stat_total_allocs_o    (rob_stat_total_allocs_o),
      .stat_page_hits_o       (rob_stat_page_hits_o),
      .stat_fallback_allocs_o (rob_stat_fallback_allocs_o),
      .stat_table_stalls_o    (rob_stat_table_stalls_o)
  );

endmodule : ics55_cell_xor_bench_top

`default_nettype wire
`endif // ICS55_CELL_XOR_BENCH_TOP_SV_
