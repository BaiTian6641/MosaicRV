// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_pod_fusion_w2_w4_top -- Dual-Pod Live Verification & Benchmark Top
// instantiating BOTH:
//   * `u_pod_w2`: `mosaic_fused_dualcore #(.BASE_WIDTH(1))` -> `W2 Pod` (`2xW1 <-> W2`)
//   * `u_pod_w4`: `mosaic_fused_dualcore #(.BASE_WIDTH(2))` -> `W4 Pod` (`2xW2 <-> W4`)
//
// Pedagogical Design Note (UW-Madison ECE 551/552):
//   Wrapping both `W2 Pod` (`BASE_WIDTH=1`) and `W4 Pod` (`BASE_WIDTH=2`) in
//   one synthesizable Verilator top lets a single testbench binary verify
//   power-of-2 pairwise scaling, Split-mode SWMR coherence, dynamic
//   SPLIT -> FUSE -> SPLIT transitions, fault/IRQ recovery, `pod_steer_c`
//   co-steering ablation, `pod_lsq_bridge` cross-slice forwarding, and
//   `1xW2 vs 1xW1` / `1xW4 vs 1xW2` speedups on the exact same RV64IM programs.
// ============================================================================

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */

module tb_pod_fusion_w2_w4_top #(
    parameter logic [63:0] CORE0_RESET_PC = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter logic [63:0] CORE1_RESET_PC = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR
) (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        pod_sel_i,          // 0 = W2 Pod (BASE_WIDTH=1), 1 = W4 Pod (BASE_WIDTH=2)

    input  logic [1:0]  core_en_i,
    input  logic        fuse_req_i,
    input  logic        split_req_i,
    input  logic        sw_coop_ack_i,
    input  logic [7:0]  pending_obligations_i,
    input  logic [15:0] c0_asid_override_i,
    input  logic [15:0] c1_asid_override_i,
    input  logic        fault_or_irq_i,
    input  logic        pod_steer_en_i,
    input  logic [4:0]  pod_dbg_reg_idx_i,

    // Instruction memory ports (Slice 0 & Slice 1)
    output logic        c0_imem_req_valid_o,
    input  logic        c0_imem_req_ready_i,
    output logic [63:0] c0_imem_req_addr_o,
    output logic [2:0]  c0_imem_req_size_o,
    input  logic        c0_imem_rsp_valid_i,
    output logic        c0_imem_rsp_ready_o,
    input  logic [63:0] c0_imem_rsp_rdata_i,
    input  logic        c0_imem_rsp_fault_i,

    output logic        c1_imem_req_valid_o,
    input  logic        c1_imem_req_ready_i,
    output logic [63:0] c1_imem_req_addr_o,
    output logic [2:0]  c1_imem_req_size_o,
    input  logic        c1_imem_rsp_valid_i,
    output logic        c1_imem_rsp_ready_o,
    input  logic [63:0] c1_imem_rsp_rdata_i,
    input  logic        c1_imem_rsp_fault_i,

    // Shared coherent downstream RAM port (via u_coh_xbar)
    output logic        sh_dmem_req_valid_o,
    input  logic        sh_dmem_req_ready_i,
    output logic        sh_dmem_req_we_o,
    output logic [63:0] sh_dmem_req_addr_o,
    output logic [2:0]  sh_dmem_req_size_o,
    output logic [7:0]  sh_dmem_req_wstrb_o,
    output logic [63:0] sh_dmem_req_wdata_o,
    input  logic        sh_dmem_rsp_valid_i,
    output logic        sh_dmem_rsp_ready_o,
    input  logic [63:0] sh_dmem_rsp_rdata_i,
    input  logic        sh_dmem_rsp_fault_i,

    // External coherent DMA write port
    input  logic        ext_dma_req_valid_i,
    output logic        ext_dma_req_ready_o,
    input  logic [63:0] ext_dma_req_addr_i,
    input  logic [63:0] ext_dma_req_wdata_i,
    input  logic [7:0]  ext_dma_req_wstrb_i,
    output logic        ext_dma_rsp_valid_o,
    output logic        ext_dma_rsp_fault_o,

    // Selected pod status, architectural PCs, GPR readback & telemetry
    output logic [2:0]  o_fusion_state_o,
    output logic        o_fusion_active_o,
    output logic        o_fusion_protocol_reject_o,
    output logic [4:0]  o_fusion_effective_width_o,
    output logic [63:0] o_fusion_h0_saved_pc_o,
    output logic [63:0] o_fusion_h1_saved_pc_o,
    output logic [7:0]  o_fusion_remaining_obligations_o,
    output logic [15:0] o_fusion_reconfig_cost_cycles_o,
    output logic [15:0] o_fusion_remote_op_cost_cycles_o,
    output logic [15:0] o_fusion_retired_ops_o,
    output logic        o_drob_retire_valid_o,
    output logic [1:0]  o_drob_retire_seg_o,
    output logic [31:0] o_geom_ret_n_o,
    output logic [63:0] o_c0_arch_pc_o,
    output logic [63:0] o_c1_arch_pc_o,
    output logic [31:0] o_c0_commit_ctr_o,
    output logic [31:0] o_c1_commit_ctr_o,
    output logic [31:0] o_coh_dir_req_ctr_o,
    output logic [31:0] o_coh_snoop_ctr_o,
    output logic [63:0] o_pod_s0_dbg_reg_o,
    output logic [63:0] o_pod_s1_dbg_reg_o,
    output logic [31:0] o_pod_co_steered_cnt_o,
    output logic [31:0] o_pod_local_bypass_cnt_o,
    output logic [31:0] o_pod_remote_stall_cnt_o,
    output logic [31:0] o_pod_lsq_fwd_cnt_o,
    output logic [31:0] o_pod_lsq_stall_cnt_o,
    output logic [31:0] o_pod_l0_s0_hit_cnt_o,
    output logic [31:0] o_pod_l0_s1_hit_cnt_o,
    output logic [31:0] o_pod_l0_dual_bank_hit_cnt_o,
    output logic [31:0] o_pod_l0_snoop_inv_cnt_o,
    output logic [31:0] o_pod_l0_flash_inv_cnt_o,
    output logic        o_pod_l0_mode_fused_o,
    output logic        o_pod_l0_barrier_clean_o,
    output logic        o_pod_s0_halted_o,
    output logic        o_pod_s1_halted_o
);

  // Per-pod wires (0 = W2 Pod, 1 = W4 Pod)
  logic        w2_c0_imem_v, w4_c0_imem_v, w2_c1_imem_v, w4_c1_imem_v;
  logic [63:0] w2_c0_imem_a, w4_c0_imem_a, w2_c1_imem_a, w4_c1_imem_a;
  logic [2:0]  w2_c0_imem_sz, w4_c0_imem_sz, w2_c1_imem_sz, w4_c1_imem_sz;
  logic        w2_c0_imem_rr, w4_c0_imem_rr, w2_c1_imem_rr, w4_c1_imem_rr;

  logic        w2_sh_v, w4_sh_v, w2_sh_we, w4_sh_we, w2_sh_rr, w4_sh_rr;
  logic [63:0] w2_sh_a, w4_sh_a, w2_sh_wd, w4_sh_wd;
  logic [2:0]  w2_sh_sz, w4_sh_sz;
  logic [7:0]  w2_sh_ws, w4_sh_ws;
  logic        w2_dma_rdy, w4_dma_rdy, w2_dma_rv, w4_dma_rv, w2_dma_flt, w4_dma_flt;

  logic [2:0]  w2_fst, w4_fst;
  logic        w2_fact, w4_fact, w2_rej, w4_rej;
  logic [4:0]  w2_ew, w4_ew;
  logic [63:0] w2_h0pc, w4_h0pc, w2_h1pc, w4_h1pc;
  logic [7:0]  w2_rem, w4_rem;
  logic [15:0] w2_rcfg, w4_rcfg, w2_remc, w4_remc, w2_ret, w4_ret;
  logic        w2_dr_v, w4_dr_v;
  logic [1:0]  w2_dr_s, w4_dr_s;
  logic [31:0] w2_gn, w4_gn;
  logic [63:0] w2_c0pc, w4_c0pc, w2_c1pc, w4_c1pc;
  logic [31:0] w2_c0c, w4_c0c, w2_c1c, w4_c1c;
  logic [31:0] w2_dir, w4_dir, w2_snp, w4_snp;
  logic [63:0] w2_r0, w4_r0, w2_r1, w4_r1;
  logic [31:0] w2_cs, w4_cs, w2_lb, w4_lb, w2_rs, w4_rs;
  logic [31:0] w2_lf, w4_lf, w2_ls, w4_ls;
  logic [31:0] w2_l0h0, w4_l0h0, w2_l0h1, w4_l0h1, w2_l0db, w4_l0db;
  logic [31:0] w2_l0si, w4_l0si, w2_l0fi, w4_l0fi;
  logic        w2_l0mf, w4_l0mf, w2_l0bc, w4_l0bc;
  logic        w2_h0, w4_h0, w2_h1, w4_h1;

  wire w2_rst_c = rst_i ||  pod_sel_i;
  wire w4_rst_c = rst_i || !pod_sel_i;

  /* verilator lint_off PINCONNECTEMPTY */
  // W2 Pod (`BASE_WIDTH = 1`: 2xW1 <-> W2)
  mosaic_fused_dualcore #(
      .CORE0_RESET_PC (CORE0_RESET_PC),
      .CORE1_RESET_PC (CORE1_RESET_PC),
      .BASE_WIDTH     (1)
  ) u_pod_w2 (
      .clk                              (clk_i),
      .rst                              (w2_rst_c),
      .core_en_i                        (core_en_i),
      .fe_fast_fetch_en_i               (1'b1),
      .fe_bpu_en_i                      (1'b1),
      .fab_dyn_i                        (1'b1),
      .cache_en_i                       (1'b1),
      .fuse_req_i                       (!pod_sel_i && fuse_req_i),
      .split_req_i                      (!pod_sel_i && split_req_i),
      .sw_coop_ack_i                    (sw_coop_ack_i),
      .pending_obligations_i            (pending_obligations_i),
      .fused_donor_exec_en_i            (1'b1),
      .asid_override_en_i               (1'b1),
      .c0_asid_override_i               (c0_asid_override_i),
      .c1_asid_override_i               (c1_asid_override_i),
      .fault_or_irq_i                   (!pod_sel_i && fault_or_irq_i),
      .drob_ext_en_i                    (1'b0),
      .drob_alloc_valid_i               (1'b0),
      .drob_alloc_seg_i                 (2'd0),
      .drob_alloc_pc_i                  (64'd0),
      .drob_alloc_rd_i                  (5'd0),
      .drob_comp_valid_i                (1'b0),
      .drob_comp_seq_i                  (8'd0),
      .drob_comp_value_i                (64'd0),
      .drob_comp_fault_i                (1'b0),
      .drob_comp_cause_i                (6'd0),
      .drob_inject_lost_token_i         (1'b0),
      .drob_recover_token_i             (1'b0),
      .c0_imem_req_valid_o              (w2_c0_imem_v),
      .c0_imem_req_ready_i              (!pod_sel_i && c0_imem_req_ready_i),
      .c0_imem_req_addr_o               (w2_c0_imem_a),
      .c0_imem_req_size_o               (w2_c0_imem_sz),
      .c0_imem_req_id_o                 (),
      .c0_imem_req_epoch_o              (),
      .c0_imem_rsp_valid_i              (!pod_sel_i && c0_imem_rsp_valid_i),
      .c0_imem_rsp_ready_o              (w2_c0_imem_rr),
      .c0_imem_rsp_rdata_i              (c0_imem_rsp_rdata_i),
      .c0_imem_rsp_fault_i              (c0_imem_rsp_fault_i),
      .c0_imem_rsp_id_i                 ('0),
      .c0_imem_rsp_epoch_i              ('0),
      .c0_imem_rsp_len_i                (3'd4),
      .c0_dmem_req_valid_o              (),
      .c0_dmem_req_dirty_wb_o           (),
      .c0_dmem_req_ready_i              (1'b0),
      .c0_dmem_req_we_o                 (),
      .c0_dmem_req_addr_o               (),
      .c0_dmem_req_size_o               (),
      .c0_dmem_req_wstrb_o              (),
      .c0_dmem_req_wdata_o              (),
      .c0_dmem_req_amo_o                (),
      .c0_dmem_req_amo_op_o             (),
      .c0_dmem_req_aq_o                 (),
      .c0_dmem_req_rl_o                 (),
      .c0_dmem_rsp_valid_i              (1'b0),
      .c0_dmem_rsp_ready_o              (),
      .c0_dmem_rsp_rdata_i              (64'd0),
      .c0_dmem_rsp_fault_i              (1'b0),
      .c0_ext_write_valid_i             (1'b0),
      .c0_ext_write_addr_i              (64'd0),
      .c0_ext_write_bytes_i             (4'd0),
      .c1_imem_req_valid_o              (w2_c1_imem_v),
      .c1_imem_req_ready_i              (!pod_sel_i && c1_imem_req_ready_i),
      .c1_imem_req_addr_o               (w2_c1_imem_a),
      .c1_imem_req_size_o               (w2_c1_imem_sz),
      .c1_imem_req_id_o                 (),
      .c1_imem_req_epoch_o              (),
      .c1_imem_rsp_valid_i              (!pod_sel_i && c1_imem_rsp_valid_i),
      .c1_imem_rsp_ready_o              (w2_c1_imem_rr),
      .c1_imem_rsp_rdata_i              (c1_imem_rsp_rdata_i),
      .c1_imem_rsp_fault_i              (c1_imem_rsp_fault_i),
      .c1_imem_rsp_id_i                 ('0),
      .c1_imem_rsp_epoch_i              ('0),
      .c1_imem_rsp_len_i                (3'd4),
      .c1_dmem_req_valid_o              (),
      .c1_dmem_req_dirty_wb_o           (),
      .c1_dmem_req_ready_i              (1'b0),
      .c1_dmem_req_we_o                 (),
      .c1_dmem_req_addr_o               (),
      .c1_dmem_req_size_o               (),
      .c1_dmem_req_wstrb_o              (),
      .c1_dmem_req_wdata_o              (),
      .c1_dmem_req_amo_o                (),
      .c1_dmem_req_amo_op_o             (),
      .c1_dmem_req_aq_o                 (),
      .c1_dmem_req_rl_o                 (),
      .c1_dmem_rsp_valid_i              (1'b0),
      .c1_dmem_rsp_ready_o              (),
      .c1_dmem_rsp_rdata_i              (64'd0),
      .c1_dmem_rsp_fault_i              (1'b0),
      .c1_ext_write_valid_i             (1'b0),
      .c1_ext_write_addr_i              (64'd0),
      .c1_ext_write_bytes_i             (4'd0),
      .o_fusion_state_o                 (w2_fst),
      .o_fusion_active_o                (w2_fact),
      .o_fusion_protocol_reject_o       (w2_rej),
      .o_fusion_effective_width_o       (w2_ew),
      .o_fusion_h0_saved_pc_o           (w2_h0pc),
      .o_fusion_h1_saved_pc_o           (w2_h1pc),
      .o_fusion_remaining_obligations_o (w2_rem),
      .o_fusion_reconfig_cost_cycles_o  (w2_rcfg),
      .o_fusion_remote_op_cost_cycles_o (w2_remc),
      .o_fusion_rob_ineff_cycles_o      (),
      .o_fusion_retired_ops_o           (w2_ret),
      .o_drob_alloc_ready_o             (),
      .o_drob_alloc_seq_o               (),
      .o_drob_retire_valid_o            (w2_dr_v),
      .o_drob_retire_trap_o             (),
      .o_drob_retire_seq_o              (),
      .o_drob_retire_seg_o              (w2_dr_s),
      .o_drob_retire_pc_o               (),
      .o_drob_retire_rd_o               (),
      .o_drob_retire_value_o            (),
      .o_drob_retire_cause_o            (),
      .o_drob_seg_flush_mask_o          (),
      .o_drob_head_seq_o                (),
      .o_drob_tail_seq_o                (),
      .o_drob_token_owner_seg_o         (),
      .o_drob_token_fault_stall_o       (),
      .o_drob_live_count_o              (),
      .o_geom_hart_w_o                  (),
      .o_geom_ret_n_o                   (w2_gn),
      .o_c0_commit_ctr_o                (w2_c0c),
      .o_c0_ev_valid_o                  (),
      .o_c0_ev_trap_o                   (),
      .o_c0_ev_pc_o                     (),
      .o_c0_ev_reg_we_o                 (),
      .o_c0_ev_rd_o                     (),
      .o_c0_ev_value_o                  (),
      .o_c0_ev_store_o                  (),
      .o_c0_ev_store_addr_o             (),
      .o_c0_ev_store_data_o             (),
      .o_c0_ev_trap_cause_o             (),
      .o_c0_arch_pc_o                   (w2_c0pc),
      .o_c0_arch_asid_o                 (),
      .o_c0_inflight_busy_o             (),
      .o_c0_trap_valid_o                (),
      .o_c0_wfi_halt_o                  (),
      .o_c0_rob_occupied_o              (),
      .o_c1_commit_ctr_o                (w2_c1c),
      .o_c1_ev_valid_o                  (),
      .o_c1_ev_trap_o                   (),
      .o_c1_ev_pc_o                     (),
      .o_c1_ev_reg_we_o                 (),
      .o_c1_ev_rd_o                     (),
      .o_c1_ev_value_o                  (),
      .o_c1_ev_store_o                  (),
      .o_c1_ev_store_addr_o             (),
      .o_c1_ev_store_data_o             (),
      .o_c1_ev_trap_cause_o             (),
      .o_c1_arch_pc_o                   (w2_c1pc),
      .o_c1_arch_asid_o                 (),
      .o_c1_inflight_busy_o             (),
      .o_c1_trap_valid_o                (),
      .o_c1_wfi_halt_o                  (),
      .o_c1_rob_occupied_o              (),
      .unconv_mpp_en_i                  (1'b1),
      .o_c0_unconv_l0_hit_cnt_o         (),
      .o_c0_unconv_l0_inv_cnt_o         (),
      .o_c1_unconv_l0_hit_cnt_o         (),
      .o_c1_unconv_l0_inv_cnt_o         (),
      .o_c0_mem_res_valid_o             (),
      .o_c1_mem_res_valid_o             (),
      .coh_xbar_en_i                    (1'b1),
      .sh_dmem_req_valid_o              (w2_sh_v),
      .sh_dmem_req_dirty_wb_o           (),
      .sh_dmem_req_ready_i              (!pod_sel_i && sh_dmem_req_ready_i),
      .sh_dmem_req_we_o                 (w2_sh_we),
      .sh_dmem_req_addr_o               (w2_sh_a),
      .sh_dmem_req_size_o               (w2_sh_sz),
      .sh_dmem_req_wstrb_o              (w2_sh_ws),
      .sh_dmem_req_wdata_o              (w2_sh_wd),
      .sh_dmem_req_amo_o                (),
      .sh_dmem_req_amo_op_o             (),
      .sh_dmem_req_aq_o                 (),
      .sh_dmem_req_rl_o                 (),
      .sh_dmem_rsp_valid_i              (!pod_sel_i && sh_dmem_rsp_valid_i),
      .sh_dmem_rsp_ready_o              (w2_sh_rr),
      .sh_dmem_rsp_rdata_i              (sh_dmem_rsp_rdata_i),
      .sh_dmem_rsp_fault_i              (sh_dmem_rsp_fault_i),
      .ext_dma_req_valid_i              (!pod_sel_i && ext_dma_req_valid_i),
      .ext_dma_req_ready_o              (w2_dma_rdy),
      .ext_dma_req_addr_i               (ext_dma_req_addr_i),
      .ext_dma_req_wdata_i              (ext_dma_req_wdata_i),
      .ext_dma_req_wstrb_i              (ext_dma_req_wstrb_i),
      .ext_dma_rsp_valid_o              (w2_dma_rv),
      .ext_dma_rsp_fault_o              (w2_dma_flt),
      .o_coh_dir_req_ctr_o              (w2_dir),
      .o_coh_snoop_ctr_o                (w2_snp),
      .o_coh_wb_drain_ctr_o             (),
      .o_coh_evict_snoop_ctr_o          (),
      .o_coh_upg_ctr_o                  (),
      .pod_exec_en_i                    (1'b1),
      .pod_steer_en_i                   (pod_steer_en_i),
      .pod_dbg_reg_idx_i                (pod_dbg_reg_idx_i)
  );

  // Hierarchical observability taps (keeps mosaic_fused_dualcore 100% port-compatible
  // with legacy unit TBs such as sim/tb/mosaic_wave10e_tb.sv under Verilator -Wall!)
  assign w2_r0   = u_pod_w2.pod_s0_dbg_reg_w;
  assign w2_r1   = u_pod_w2.pod_s1_dbg_reg_w;
  assign w2_cs   = u_pod_w2.pod_co_steered_cnt_q;
  assign w2_lb   = u_pod_w2.pod_local_bypass_cnt_q;
  assign w2_rs   = u_pod_w2.pod_remote_stall_cnt_q;
  assign w2_lf   = u_pod_w2.pod_lsq_fwd_cnt_q;
  assign w2_ls   = u_pod_w2.pod_lsq_stall_cnt_q;
  assign w2_l0h0 = u_pod_w2.pod_l0_s0_hit_cnt_w;
  assign w2_l0h1 = u_pod_w2.pod_l0_s1_hit_cnt_w;
  assign w2_l0db = u_pod_w2.pod_l0_dual_bank_hit_cnt_w;
  assign w2_l0si = u_pod_w2.pod_l0_snoop_inv_cnt_w;
  assign w2_l0fi = u_pod_w2.pod_l0_flash_inv_cnt_w;
  assign w2_l0mf = u_pod_w2.pod_l0_mode_fused_w;
  assign w2_l0bc = u_pod_w2.pod_l0_barrier_clean_w;
  assign w2_h0   = u_pod_w2.pod_s0_halted_q;
  assign w2_h1   = u_pod_w2.pod_s1_halted_q;

  // W4 Pod (`BASE_WIDTH = 2`: 2xW2 <-> W4)
  mosaic_fused_dualcore #(
      .CORE0_RESET_PC (CORE0_RESET_PC),
      .CORE1_RESET_PC (CORE1_RESET_PC),
      .BASE_WIDTH     (2)
  ) u_pod_w4 (
      .clk                              (clk_i),
      .rst                              (w4_rst_c),
      .core_en_i                        (core_en_i),
      .fe_fast_fetch_en_i               (1'b1),
      .fe_bpu_en_i                      (1'b1),
      .fab_dyn_i                        (1'b1),
      .cache_en_i                       (1'b1),
      .fuse_req_i                       (pod_sel_i && fuse_req_i),
      .split_req_i                      (pod_sel_i && split_req_i),
      .sw_coop_ack_i                    (sw_coop_ack_i),
      .pending_obligations_i            (pending_obligations_i),
      .fused_donor_exec_en_i            (1'b1),
      .asid_override_en_i               (1'b1),
      .c0_asid_override_i               (c0_asid_override_i),
      .c1_asid_override_i               (c1_asid_override_i),
      .fault_or_irq_i                   (pod_sel_i && fault_or_irq_i),
      .drob_ext_en_i                    (1'b0),
      .drob_alloc_valid_i               (1'b0),
      .drob_alloc_seg_i                 (2'd0),
      .drob_alloc_pc_i                  (64'd0),
      .drob_alloc_rd_i                  (5'd0),
      .drob_comp_valid_i                (1'b0),
      .drob_comp_seq_i                  (8'd0),
      .drob_comp_value_i                (64'd0),
      .drob_comp_fault_i                (1'b0),
      .drob_comp_cause_i                (6'd0),
      .drob_inject_lost_token_i         (1'b0),
      .drob_recover_token_i             (1'b0),
      .c0_imem_req_valid_o              (w4_c0_imem_v),
      .c0_imem_req_ready_i              (pod_sel_i && c0_imem_req_ready_i),
      .c0_imem_req_addr_o               (w4_c0_imem_a),
      .c0_imem_req_size_o               (w4_c0_imem_sz),
      .c0_imem_req_id_o                 (),
      .c0_imem_req_epoch_o              (),
      .c0_imem_rsp_valid_i              (pod_sel_i && c0_imem_rsp_valid_i),
      .c0_imem_rsp_ready_o              (w4_c0_imem_rr),
      .c0_imem_rsp_rdata_i              (c0_imem_rsp_rdata_i),
      .c0_imem_rsp_fault_i              (c0_imem_rsp_fault_i),
      .c0_imem_rsp_id_i                 ('0),
      .c0_imem_rsp_epoch_i              ('0),
      .c0_imem_rsp_len_i                (3'd4),
      .c0_dmem_req_valid_o              (),
      .c0_dmem_req_dirty_wb_o           (),
      .c0_dmem_req_ready_i              (1'b0),
      .c0_dmem_req_we_o                 (),
      .c0_dmem_req_addr_o               (),
      .c0_dmem_req_size_o               (),
      .c0_dmem_req_wstrb_o              (),
      .c0_dmem_req_wdata_o              (),
      .c0_dmem_req_amo_o                (),
      .c0_dmem_req_amo_op_o             (),
      .c0_dmem_req_aq_o                 (),
      .c0_dmem_req_rl_o                 (),
      .c0_dmem_rsp_valid_i              (1'b0),
      .c0_dmem_rsp_ready_o              (),
      .c0_dmem_rsp_rdata_i              (64'd0),
      .c0_dmem_rsp_fault_i              (1'b0),
      .c0_ext_write_valid_i             (1'b0),
      .c0_ext_write_addr_i              (64'd0),
      .c0_ext_write_bytes_i             (4'd0),
      .c1_imem_req_valid_o              (w4_c1_imem_v),
      .c1_imem_req_ready_i              (pod_sel_i && c1_imem_req_ready_i),
      .c1_imem_req_addr_o               (w4_c1_imem_a),
      .c1_imem_req_size_o               (w4_c1_imem_sz),
      .c1_imem_req_id_o                 (),
      .c1_imem_req_epoch_o              (),
      .c1_imem_rsp_valid_i              (pod_sel_i && c1_imem_rsp_valid_i),
      .c1_imem_rsp_ready_o              (w4_c1_imem_rr),
      .c1_imem_rsp_rdata_i              (c1_imem_rsp_rdata_i),
      .c1_imem_rsp_fault_i              (c1_imem_rsp_fault_i),
      .c1_imem_rsp_id_i                 ('0),
      .c1_imem_rsp_epoch_i              ('0),
      .c1_imem_rsp_len_i                (3'd4),
      .c1_dmem_req_valid_o              (),
      .c1_dmem_req_dirty_wb_o           (),
      .c1_dmem_req_ready_i              (1'b0),
      .c1_dmem_req_we_o                 (),
      .c1_dmem_req_addr_o               (),
      .c1_dmem_req_size_o               (),
      .c1_dmem_req_wstrb_o              (),
      .c1_dmem_req_wdata_o              (),
      .c1_dmem_req_amo_o                (),
      .c1_dmem_req_amo_op_o             (),
      .c1_dmem_req_aq_o                 (),
      .c1_dmem_req_rl_o                 (),
      .c1_dmem_rsp_valid_i              (1'b0),
      .c1_dmem_rsp_ready_o              (),
      .c1_dmem_rsp_rdata_i              (64'd0),
      .c1_dmem_rsp_fault_i              (1'b0),
      .c1_ext_write_valid_i             (1'b0),
      .c1_ext_write_addr_i              (64'd0),
      .c1_ext_write_bytes_i             (4'd0),
      .o_fusion_state_o                 (w4_fst),
      .o_fusion_active_o                (w4_fact),
      .o_fusion_protocol_reject_o       (w4_rej),
      .o_fusion_effective_width_o       (w4_ew),
      .o_fusion_h0_saved_pc_o           (w4_h0pc),
      .o_fusion_h1_saved_pc_o           (w4_h1pc),
      .o_fusion_remaining_obligations_o (w4_rem),
      .o_fusion_reconfig_cost_cycles_o  (w4_rcfg),
      .o_fusion_remote_op_cost_cycles_o (w4_remc),
      .o_fusion_rob_ineff_cycles_o      (),
      .o_fusion_retired_ops_o           (w4_ret),
      .o_drob_alloc_ready_o             (),
      .o_drob_alloc_seq_o               (),
      .o_drob_retire_valid_o            (w4_dr_v),
      .o_drob_retire_trap_o             (),
      .o_drob_retire_seq_o              (),
      .o_drob_retire_seg_o              (w4_dr_s),
      .o_drob_retire_pc_o               (),
      .o_drob_retire_rd_o               (),
      .o_drob_retire_value_o            (),
      .o_drob_retire_cause_o            (),
      .o_drob_seg_flush_mask_o          (),
      .o_drob_head_seq_o                (),
      .o_drob_tail_seq_o                (),
      .o_drob_token_owner_seg_o         (),
      .o_drob_token_fault_stall_o       (),
      .o_drob_live_count_o              (),
      .o_geom_hart_w_o                  (),
      .o_geom_ret_n_o                   (w4_gn),
      .o_c0_commit_ctr_o                (w4_c0c),
      .o_c0_ev_valid_o                  (),
      .o_c0_ev_trap_o                   (),
      .o_c0_ev_pc_o                     (),
      .o_c0_ev_reg_we_o                 (),
      .o_c0_ev_rd_o                     (),
      .o_c0_ev_value_o                  (),
      .o_c0_ev_store_o                  (),
      .o_c0_ev_store_addr_o             (),
      .o_c0_ev_store_data_o             (),
      .o_c0_ev_trap_cause_o             (),
      .o_c0_arch_pc_o                   (w4_c0pc),
      .o_c0_arch_asid_o                 (),
      .o_c0_inflight_busy_o             (),
      .o_c0_trap_valid_o                (),
      .o_c0_wfi_halt_o                  (),
      .o_c0_rob_occupied_o              (),
      .o_c1_commit_ctr_o                (w4_c1c),
      .o_c1_ev_valid_o                  (),
      .o_c1_ev_trap_o                   (),
      .o_c1_ev_pc_o                     (),
      .o_c1_ev_reg_we_o                 (),
      .o_c1_ev_rd_o                     (),
      .o_c1_ev_value_o                  (),
      .o_c1_ev_store_o                  (),
      .o_c1_ev_store_addr_o             (),
      .o_c1_ev_store_data_o             (),
      .o_c1_ev_trap_cause_o             (),
      .o_c1_arch_pc_o                   (w4_c1pc),
      .o_c1_arch_asid_o                 (),
      .o_c1_inflight_busy_o             (),
      .o_c1_trap_valid_o                (),
      .o_c1_wfi_halt_o                  (),
      .o_c1_rob_occupied_o              (),
      .unconv_mpp_en_i                  (1'b1),
      .o_c0_unconv_l0_hit_cnt_o         (),
      .o_c0_unconv_l0_inv_cnt_o         (),
      .o_c1_unconv_l0_hit_cnt_o         (),
      .o_c1_unconv_l0_inv_cnt_o         (),
      .o_c0_mem_res_valid_o             (),
      .o_c1_mem_res_valid_o             (),
      .coh_xbar_en_i                    (1'b1),
      .sh_dmem_req_valid_o              (w4_sh_v),
      .sh_dmem_req_dirty_wb_o           (),
      .sh_dmem_req_ready_i              (pod_sel_i && sh_dmem_req_ready_i),
      .sh_dmem_req_we_o                 (w4_sh_we),
      .sh_dmem_req_addr_o               (w4_sh_a),
      .sh_dmem_req_size_o               (w4_sh_sz),
      .sh_dmem_req_wstrb_o              (w4_sh_ws),
      .sh_dmem_req_wdata_o              (w4_sh_wd),
      .sh_dmem_req_amo_o                (),
      .sh_dmem_req_amo_op_o             (),
      .sh_dmem_req_aq_o                 (),
      .sh_dmem_req_rl_o                 (),
      .sh_dmem_rsp_valid_i              (pod_sel_i && sh_dmem_rsp_valid_i),
      .sh_dmem_rsp_ready_o              (w4_sh_rr),
      .sh_dmem_rsp_rdata_i              (sh_dmem_rsp_rdata_i),
      .sh_dmem_rsp_fault_i              (sh_dmem_rsp_fault_i),
      .ext_dma_req_valid_i              (pod_sel_i && ext_dma_req_valid_i),
      .ext_dma_req_ready_o              (w4_dma_rdy),
      .ext_dma_req_addr_i               (ext_dma_req_addr_i),
      .ext_dma_req_wdata_i              (ext_dma_req_wdata_i),
      .ext_dma_req_wstrb_i              (ext_dma_req_wstrb_i),
      .ext_dma_rsp_valid_o              (w4_dma_rv),
      .ext_dma_rsp_fault_o              (w4_dma_flt),
      .o_coh_dir_req_ctr_o              (w4_dir),
      .o_coh_snoop_ctr_o                (w4_snp),
      .o_coh_wb_drain_ctr_o             (),
      .o_coh_evict_snoop_ctr_o          (),
      .o_coh_upg_ctr_o                  (),
      .pod_exec_en_i                    (1'b1),
      .pod_steer_en_i                   (pod_steer_en_i),
      .pod_dbg_reg_idx_i                (pod_dbg_reg_idx_i)
  );
  /* verilator lint_on PINCONNECTEMPTY */

  assign w4_r0   = u_pod_w4.pod_s0_dbg_reg_w;
  assign w4_r1   = u_pod_w4.pod_s1_dbg_reg_w;
  assign w4_cs   = u_pod_w4.pod_co_steered_cnt_q;
  assign w4_lb   = u_pod_w4.pod_local_bypass_cnt_q;
  assign w4_rs   = u_pod_w4.pod_remote_stall_cnt_q;
  assign w4_lf   = u_pod_w4.pod_lsq_fwd_cnt_q;
  assign w4_ls   = u_pod_w4.pod_lsq_stall_cnt_q;
  assign w4_l0h0 = u_pod_w4.pod_l0_s0_hit_cnt_w;
  assign w4_l0h1 = u_pod_w4.pod_l0_s1_hit_cnt_w;
  assign w4_l0db = u_pod_w4.pod_l0_dual_bank_hit_cnt_w;
  assign w4_l0si = u_pod_w4.pod_l0_snoop_inv_cnt_w;
  assign w4_l0fi = u_pod_w4.pod_l0_flash_inv_cnt_w;
  assign w4_l0mf = u_pod_w4.pod_l0_mode_fused_w;
  assign w4_l0bc = u_pod_w4.pod_l0_barrier_clean_w;
  assign w4_h0   = u_pod_w4.pod_s0_halted_q;
  assign w4_h1   = u_pod_w4.pod_s1_halted_q;

  // Selected Pod Output Mux
  assign c0_imem_req_valid_o              = pod_sel_i ? w4_c0_imem_v  : w2_c0_imem_v;
  assign c0_imem_req_addr_o               = pod_sel_i ? w4_c0_imem_a  : w2_c0_imem_a;
  assign c0_imem_req_size_o               = pod_sel_i ? w4_c0_imem_sz : w2_c0_imem_sz;
  assign c0_imem_rsp_ready_o              = pod_sel_i ? w4_c0_imem_rr : w2_c0_imem_rr;
  assign c1_imem_req_valid_o              = pod_sel_i ? w4_c1_imem_v  : w2_c1_imem_v;
  assign c1_imem_req_addr_o               = pod_sel_i ? w4_c1_imem_a  : w2_c1_imem_a;
  assign c1_imem_req_size_o               = pod_sel_i ? w4_c1_imem_sz : w2_c1_imem_sz;
  assign c1_imem_rsp_ready_o              = pod_sel_i ? w4_c1_imem_rr : w2_c1_imem_rr;

  assign sh_dmem_req_valid_o              = pod_sel_i ? w4_sh_v       : w2_sh_v;
  assign sh_dmem_req_we_o                 = pod_sel_i ? w4_sh_we      : w2_sh_we;
  assign sh_dmem_req_addr_o               = pod_sel_i ? w4_sh_a       : w2_sh_a;
  assign sh_dmem_req_size_o               = pod_sel_i ? w4_sh_sz      : w2_sh_sz;
  assign sh_dmem_req_wstrb_o              = pod_sel_i ? w4_sh_ws      : w2_sh_ws;
  assign sh_dmem_req_wdata_o              = pod_sel_i ? w4_sh_wd      : w2_sh_wd;
  assign sh_dmem_rsp_ready_o              = pod_sel_i ? w4_sh_rr      : w2_sh_rr;
  assign ext_dma_req_ready_o              = pod_sel_i ? w4_dma_rdy    : w2_dma_rdy;
  assign ext_dma_rsp_valid_o              = pod_sel_i ? w4_dma_rv     : w2_dma_rv;
  assign ext_dma_rsp_fault_o              = pod_sel_i ? w4_dma_flt    : w2_dma_flt;

  assign o_fusion_state_o                 = pod_sel_i ? w4_fst        : w2_fst;
  assign o_fusion_active_o                = pod_sel_i ? w4_fact       : w2_fact;
  assign o_fusion_protocol_reject_o       = pod_sel_i ? w4_rej        : w2_rej;
  assign o_fusion_effective_width_o       = pod_sel_i ? w4_ew         : w2_ew;
  assign o_fusion_h0_saved_pc_o           = pod_sel_i ? w4_h0pc       : w2_h0pc;
  assign o_fusion_h1_saved_pc_o           = pod_sel_i ? w4_h1pc       : w2_h1pc;
  assign o_fusion_remaining_obligations_o = pod_sel_i ? w4_rem        : w2_rem;
  assign o_fusion_reconfig_cost_cycles_o  = pod_sel_i ? w4_rcfg       : w2_rcfg;
  assign o_fusion_remote_op_cost_cycles_o = pod_sel_i ? w4_remc       : w2_remc;
  assign o_fusion_retired_ops_o           = pod_sel_i ? w4_ret        : w2_ret;
  assign o_drob_retire_valid_o            = pod_sel_i ? w4_dr_v       : w2_dr_v;
  assign o_drob_retire_seg_o              = pod_sel_i ? w4_dr_s       : w2_dr_s;
  assign o_geom_ret_n_o                   = pod_sel_i ? w4_gn         : w2_gn;
  assign o_c0_arch_pc_o                   = pod_sel_i ? w4_c0pc       : w2_c0pc;
  assign o_c1_arch_pc_o                   = pod_sel_i ? w4_c1pc       : w2_c1pc;
  assign o_c0_commit_ctr_o                = pod_sel_i ? w4_c0c        : w2_c0c;
  assign o_c1_commit_ctr_o                = pod_sel_i ? w4_c1c        : w2_c1c;
  assign o_coh_dir_req_ctr_o              = pod_sel_i ? w4_dir        : w2_dir;
  assign o_coh_snoop_ctr_o                = pod_sel_i ? w4_snp        : w2_snp;
  assign o_pod_s0_dbg_reg_o               = pod_sel_i ? w4_r0         : w2_r0;
  assign o_pod_s1_dbg_reg_o               = pod_sel_i ? w4_r1         : w2_r1;
  assign o_pod_co_steered_cnt_o           = pod_sel_i ? w4_cs         : w2_cs;
  assign o_pod_local_bypass_cnt_o         = pod_sel_i ? w4_lb         : w2_lb;
  assign o_pod_remote_stall_cnt_o         = pod_sel_i ? w4_rs         : w2_rs;
  assign o_pod_lsq_fwd_cnt_o              = pod_sel_i ? w4_lf         : w2_lf;
  assign o_pod_lsq_stall_cnt_o            = pod_sel_i ? w4_ls         : w2_ls;
  assign o_pod_l0_s0_hit_cnt_o            = pod_sel_i ? w4_l0h0       : w2_l0h0;
  assign o_pod_l0_s1_hit_cnt_o            = pod_sel_i ? w4_l0h1       : w2_l0h1;
  assign o_pod_l0_dual_bank_hit_cnt_o     = pod_sel_i ? w4_l0db       : w2_l0db;
  assign o_pod_l0_snoop_inv_cnt_o         = pod_sel_i ? w4_l0si       : w2_l0si;
  assign o_pod_l0_flash_inv_cnt_o         = pod_sel_i ? w4_l0fi       : w2_l0fi;
  assign o_pod_l0_mode_fused_o            = pod_sel_i ? w4_l0mf       : w2_l0mf;
  assign o_pod_l0_barrier_clean_o         = pod_sel_i ? w4_l0bc       : w2_l0bc;
  assign o_pod_s0_halted_o                = pod_sel_i ? w4_h0         : w2_h0;
  assign o_pod_s1_halted_o                = pod_sel_i ? w4_h1         : w2_h1;

endmodule : tb_pod_fusion_w2_w4_top

`default_nettype wire
