// SPDX-License-Identifier: Apache-2.0
// Wave 11C Testbench Wrapper: `mosaic_chimera_complex` with `FORCE_WAVE10D4=1`
// exposing programmable frontend policy CSR/MMIO, expanded 2-to-1 fusion,
// multi-branch inner-loop buffer, and WB-L1D Chimera coherence snoops on p3.

`default_nettype none
`resetall

localparam int unsigned W11C_ROB_N    = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
localparam int unsigned W11C_FETCH_N  = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING;
localparam int unsigned W11C_REQ_ID_W = (W11C_FETCH_N <= 1) ? 1 : $clog2(W11C_FETCH_N);
localparam int unsigned W11C_EPOCH_W  = (W11C_ROB_N <= 1) ? 2 : $clog2(W11C_ROB_N) + 1;
localparam int unsigned W11C_RET_N    = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH;

module mosaic_wave11c_tb (
    input  logic        clk,
    input  logic        rst,

    input  logic        cache_en_i,
    input  logic        fe_opt_en_i,
    input  logic        unconv_b2_en_i,
    input  logic        ext_write_valid_i,
    input  logic [63:0] ext_write_addr_i,
    input  logic [3:0]  ext_write_bytes_i,

    // Core instruction memory port
    output logic                     imem_req_valid_o,
    output logic                     imem_req_we_o,
    output logic [63:0]              imem_req_addr_o,
    output logic [2:0]               imem_req_size_o,
    output logic [7:0]               imem_req_wstrb_o,
    output logic [63:0]              imem_req_wdata_o,
    output logic [W11C_REQ_ID_W-1:0] imem_req_id_o,
    output logic [W11C_EPOCH_W-1:0]  imem_req_epoch_o,
    input  logic                     imem_req_ready_i,
    input  logic                     imem_rsp_valid_i,
    output logic                     imem_rsp_ready_o,
    input  logic [63:0]              imem_rsp_rdata_i,
    input  logic                     imem_rsp_fault_i,
    input  logic [W11C_REQ_ID_W-1:0] imem_rsp_id_i,
    input  logic [W11C_EPOCH_W-1:0]  imem_rsp_epoch_i,
    input  logic [2:0]               imem_rsp_len_i,

    // Chimera instruction memory port
    output logic        ch_imem_req_valid_o,
    input  logic        ch_imem_req_ready_i,
    output logic [63:0] ch_imem_req_addr_o,
    input  logic        ch_imem_rsp_valid_i,
    output logic        ch_imem_rsp_ready_o,
    input  logic [63:0] ch_imem_rsp_rdata_i,
    input  logic        ch_imem_rsp_fault_i,

    // Unified external data memory port
    output logic        dmem_req_valid_o,
    output logic        dmem_req_we_o,
    output logic [63:0] dmem_req_addr_o,
    output logic [2:0]  dmem_req_size_o,
    output logic [7:0]  dmem_req_wstrb_o,
    output logic [63:0] dmem_req_wdata_o,
    output logic        dmem_req_amo_o,
    output logic [3:0]  dmem_req_amo_op_o,
    output logic        dmem_req_aq_o,
    output logic        dmem_req_rl_o,
    input  logic        dmem_req_ready_i,
    input  logic        dmem_rsp_valid_i,
    output logic        dmem_rsp_ready_o,
    input  logic [63:0] dmem_rsp_rdata_i,
    input  logic        dmem_rsp_fault_i,

    // Chimera guest register debug port
    input  logic [4:0]  ch_dbg_guest_idx_i,
    output logic [63:0] ch_dbg_guest_val_o,
    input  logic        ch_dbg_guest_wr_en_i,
    input  logic [4:0]  ch_dbg_guest_wr_idx_i,
    input  logic [63:0] ch_dbg_guest_wr_val_i,

    // Observation & telemetry
    output logic [31:0]            o_core_commit_ctr_o,
    output logic [W11C_RET_N-1:0]  o_core_ev_valid_o,
    output logic [W11C_RET_N-1:0]  o_core_ev_store_o,
    output logic [W11C_RET_N*64-1:0] o_core_ev_store_addr_o,
    output logic [31:0]            o_core_l0_hit_ctr_o,
    output logic [31:0]            o_core_l0_inv_ctr_o,
    output logic [63:0]            o_ch_pc_o,
    output logic [2:0]             o_ch_pack_state_o,
    output logic [7:0]             o_ch_decode_epoch_o,
    output logic [31:0]            o_ch_commit_ctr_o,
    output logic [31:0]            o_ch_cbc_hit_ctr_o,
    output logic [31:0]            o_ch_cbc_scrub_ctr_o,
    output logic                   o_ch_cbc_dbg_valid_o,
    output logic [63:0]            o_ch_cbc_dbg_field0_o,
    output logic [3:0]             o_ch_ibuf_bvalid_o,
    output logic [31:0]            o_ch_ibuf_hit_ctr_o,
    output logic [31:0]            o_snoop_core_to_ch_ctr_o,
    output logic [31:0]            o_snoop_ch_to_core_ctr_o,
    output logic [31:0]            o_mmio_txn_ctr_o,
    output logic [31:0]            o_fe_policy_eff_o,
    output logic [31:0]            o_fe_fus_ext_ctr_o,
    output logic [31:0]            o_fe_lb_multibr_hit_ctr_o
);

  mosaic_chimera_complex #(
      .FORCE_WAVE10D4 (1'b1)
  ) u_dut (
      .clk                      (clk),
      .rst                      (rst),
      .cache_en_i               (cache_en_i),
      .fe_opt_en_i              (fe_opt_en_i),
      .unconv_b2_en_i           (unconv_b2_en_i),
      .ext_write_valid_i        (ext_write_valid_i),
      .ext_write_addr_i         (ext_write_addr_i),
      .ext_write_bytes_i        (ext_write_bytes_i),
      .imem_req_valid_o         (imem_req_valid_o),
      .imem_req_we_o            (imem_req_we_o),
      .imem_req_addr_o          (imem_req_addr_o),
      .imem_req_size_o          (imem_req_size_o),
      .imem_req_wstrb_o         (imem_req_wstrb_o),
      .imem_req_wdata_o         (imem_req_wdata_o),
      .imem_req_id_o            (imem_req_id_o),
      .imem_req_epoch_o         (imem_req_epoch_o),
      .imem_req_ready_i         (imem_req_ready_i),
      .imem_rsp_valid_i         (imem_rsp_valid_i),
      .imem_rsp_ready_o         (imem_rsp_ready_o),
      .imem_rsp_rdata_i         (imem_rsp_rdata_i),
      .imem_rsp_fault_i         (imem_rsp_fault_i),
      .imem_rsp_id_i            (imem_rsp_id_i),
      .imem_rsp_epoch_i         (imem_rsp_epoch_i),
      .imem_rsp_len_i           (imem_rsp_len_i),
      .ch_imem_req_valid_o      (ch_imem_req_valid_o),
      .ch_imem_req_ready_i      (ch_imem_req_ready_i),
      .ch_imem_req_addr_o       (ch_imem_req_addr_o),
      .ch_imem_rsp_valid_i      (ch_imem_rsp_valid_i),
      .ch_imem_rsp_ready_o      (ch_imem_rsp_ready_o),
      .ch_imem_rsp_rdata_i      (ch_imem_rsp_rdata_i),
      .ch_imem_rsp_fault_i      (ch_imem_rsp_fault_i),
      .dmem_req_valid_o         (dmem_req_valid_o),
      .dmem_req_we_o            (dmem_req_we_o),
      .dmem_req_addr_o          (dmem_req_addr_o),
      .dmem_req_size_o          (dmem_req_size_o),
      .dmem_req_wstrb_o         (dmem_req_wstrb_o),
      .dmem_req_wdata_o         (dmem_req_wdata_o),
      .dmem_req_amo_o           (dmem_req_amo_o),
      .dmem_req_amo_op_o        (dmem_req_amo_op_o),
      .dmem_req_aq_o            (dmem_req_aq_o),
      .dmem_req_rl_o            (dmem_req_rl_o),
      .dmem_req_ready_i         (dmem_req_ready_i),
      .dmem_rsp_valid_i         (dmem_rsp_valid_i),
      .dmem_rsp_ready_o         (dmem_rsp_ready_o),
      .dmem_rsp_rdata_i         (dmem_rsp_rdata_i),
      .dmem_rsp_fault_i         (dmem_rsp_fault_i),
      .ch_dbg_guest_idx_i       (ch_dbg_guest_idx_i),
      .ch_dbg_guest_val_o       (ch_dbg_guest_val_o),
      .ch_dbg_guest_wr_en_i     (ch_dbg_guest_wr_en_i),
      .ch_dbg_guest_wr_idx_i    (ch_dbg_guest_wr_idx_i),
      .ch_dbg_guest_wr_val_i    (ch_dbg_guest_wr_val_i),
      .o_core_commit_ctr_o      (o_core_commit_ctr_o),
      .o_core_ev_valid_o        (o_core_ev_valid_o),
      .o_core_ev_store_o        (o_core_ev_store_o),
      .o_core_ev_store_addr_o   (o_core_ev_store_addr_o),
      .o_core_l0_hit_ctr_o      (o_core_l0_hit_ctr_o),
      .o_core_l0_inv_ctr_o      (o_core_l0_inv_ctr_o),
      .o_ch_pc_o                (o_ch_pc_o),
      .o_ch_pack_state_o        (o_ch_pack_state_o),
      .o_ch_decode_epoch_o      (o_ch_decode_epoch_o),
      .o_ch_commit_ctr_o        (o_ch_commit_ctr_o),
      .o_ch_cbc_hit_ctr_o       (o_ch_cbc_hit_ctr_o),
      .o_ch_cbc_scrub_ctr_o     (o_ch_cbc_scrub_ctr_o),
      .o_ch_cbc_dbg_valid_o     (o_ch_cbc_dbg_valid_o),
      .o_ch_cbc_dbg_field0_o    (o_ch_cbc_dbg_field0_o),
      .o_ch_ibuf_bvalid_o       (o_ch_ibuf_bvalid_o),
      .o_ch_ibuf_hit_ctr_o      (o_ch_ibuf_hit_ctr_o),
      .o_snoop_core_to_ch_ctr_o (o_snoop_core_to_ch_ctr_o),
      .o_snoop_ch_to_core_ctr_o (o_snoop_ch_to_core_ctr_o),
      .o_mmio_txn_ctr_o         (o_mmio_txn_ctr_o),
      .o_fe_policy_eff_o        (o_fe_policy_eff_o),
      .o_fe_fus_ext_ctr_o       (o_fe_fus_ext_ctr_o),
      .o_fe_lb_multibr_hit_ctr_o(o_fe_lb_multibr_hit_ctr_o)
  );

endmodule : mosaic_wave11c_tb

`default_nettype wire
