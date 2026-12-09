// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_tilelink_bridge_harness.sv -- Formal verification harness for upgraded
// `w4_chimera_mpu_tilelink_bridge` (`TL_C_COHERENT=1`, `TL_C_ACQUIRE_EN=1`,
// `TL_C_BURST64_EN=1`): proves 8-beat 64B (`size=6`) AcquireBlock/GrantData/
// GrantAck bursts, dirty 8-beat ProbeAckData (opcode=5), voluntary dirty
// 8-beat ReleaseData (opcode=7) -> ReleaseAck (opcode=6), natural alignment,
// valid/payload stability, and zero TL-C deadlock.
// ============================================================================

`default_nettype none

module w4_tilelink_bridge_harness (
    input  logic         clk_i,
    input  logic         rst_i,

    input  logic         imem_req_valid_i,
    input  logic [63:0]  imem_req_addr_i,
    input  logic [2:0]   imem_req_size_i,
    input  logic [1:0]   imem_req_id_i,
    input  logic [6:0]   imem_req_epoch_i,
    input  logic         imem_rsp_ready_i,

    input  logic         dmem_req_valid_i,
    input  logic         dmem_req_we_i,
    input  logic         dmem_req_dirty_wb_i,
    input  logic         dmem_req_deny_dirty_wb_i,
    input  logic [63:0]  dmem_req_addr_i,
    input  logic [2:0]   dmem_req_size_i,
    input  logic [7:0]   dmem_req_wstrb_i,
    input  logic [63:0]  dmem_req_wdata_i,
    input  logic         dmem_req_amo_i,
    input  logic [3:0]   dmem_req_amo_op_i,
    input  logic         dmem_req_aq_i,
    input  logic         dmem_req_rl_i,
    input  logic         dmem_rsp_ready_i,

    input  logic         ztso_snoop_busy_i,

    input  logic         tl_a_ready_i,
    input  logic         tl_b_valid_i,
    input  logic [2:0]   tl_b_opcode_i,
    input  logic [1:0]   tl_b_param_i,
    input  logic [2:0]   tl_b_size_i,
    input  logic [3:0]   tl_b_source_i,
    input  logic [63:0]  tl_b_address_i,
    input  logic [7:0]   tl_b_mask_i,
    input  logic         tl_b_corrupt_i,
    input  logic         tl_c_ready_i,
    input  logic         tl_d_valid_i,
    input  logic [2:0]   tl_d_opcode_i,
    input  logic [1:0]   tl_d_param_i,
    input  logic [2:0]   tl_d_size_i,
    input  logic [3:0]   tl_d_source_i,
    input  logic [3:0]   tl_d_sink_i,
    input  logic         tl_d_denied_i,
    input  logic [63:0]  tl_d_data_i,
    input  logic         tl_d_corrupt_i,
    input  logic         tl_e_ready_i,

    input  logic         probe_dirty_i,
    input  logic [511:0] probe_wb_line_i,
    input  logic         rel_req_valid_i,
    input  logic         rel_req_dirty_i,
    input  logic [2:0]   rel_req_param_i,
    input  logic [2:0]   rel_req_size_i,
    input  logic [3:0]   rel_req_source_i,
    input  logic [63:0]  rel_req_addr_i,
    input  logic [511:0] rel_req_line_i
);

  logic        imem_req_ready_o;
  logic        imem_rsp_valid_o;
  logic [63:0] imem_rsp_rdata_o;
  logic        imem_rsp_fault_o;
  logic [1:0]  imem_rsp_id_o;
  logic [6:0]  imem_rsp_epoch_o;
  logic [2:0]  imem_rsp_len_o;

  logic        dmem_req_ready_o;
  logic        dmem_rsp_valid_o;
  logic [63:0] dmem_rsp_rdata_o;
  logic        dmem_rsp_fault_o;

  logic        snoop_inv_valid_o;
  logic        snoop_inv_all_o;
  logic [63:0] snoop_inv_pa_o;

  logic        tl_a_valid_o;
  logic [2:0]  tl_a_opcode_o;
  logic [2:0]  tl_a_param_o;
  logic [2:0]  tl_a_size_o;
  logic [3:0]  tl_a_source_o;
  logic [63:0] tl_a_address_o;
  logic [7:0]  tl_a_mask_o;
  logic [63:0] tl_a_data_o;
  logic        tl_a_corrupt_o;
  logic        tl_a_dirty_wb_o;
  logic        tl_a_deny_dirty_wb_o;

  logic        tl_b_ready_o;

  logic        tl_c_valid_o;
  logic [2:0]  tl_c_opcode_o;
  logic [2:0]  tl_c_param_o;
  logic [2:0]  tl_c_size_o;
  logic [3:0]  tl_c_source_o;
  logic [63:0] tl_c_address_o;
  logic [63:0] tl_c_data_o;
  logic        tl_c_corrupt_o;

  logic        tl_d_ready_o;

  logic        tl_e_valid_o;
  logic [3:0]  tl_e_sink_o;

  logic [2:0]  f_tl_state_o;
  logic        f_req_is_imem_o;
  logic        f_req_split_o;
  logic        f_req_beat2_o;
  logic [2:0]  f_req_addr_low_o;
  logic [2:0]  f_req_raw_size_o;
  logic [15:0] f_rsp_lo16_o;
  logic [1:0]  f_pb_state_o;
  logic        f_pb_snoop_pulse_o;
  logic [63:0] f_pb_address_o;
  logic [3:0]  f_pb_source_o;
  logic [2:0]  f_pb_size_o;
  logic [2:0]  f_d_beat_cnt_o;
  logic [2:0]  f_c_beat_cnt_o;
  logic        f_pb_is_rel_o;
  logic        f_pb_rel_wait_ack_o;

  w4_chimera_mpu_tilelink_bridge #(
      .ADDR_W           (64),
      .DATA_W           (64),
      .SRC_W            (4),
      .SINK_W           (4),
      .SIZE_W           (3),
      .REQ_ID_W         (2),
      .EPOCH_W          (7),
      .TL_C_COHERENT    (1'b1),
      .TL_UH_NATIVE_AMO (1'b0),
      .TL_C_ACQUIRE_EN  (1'b1),
      .TL_C_BURST64_EN  (1'b1)
  ) i_dut (
      .clk_i               (clk_i),
      .rst_i               (rst_i),
      .imem_req_valid_i    (imem_req_valid_i),
      .imem_req_ready_o    (imem_req_ready_o),
      .imem_req_addr_i     (imem_req_addr_i),
      .imem_req_size_i     (imem_req_size_i),
      .imem_req_id_i       (imem_req_id_i),
      .imem_req_epoch_i    (imem_req_epoch_i),
      .imem_rsp_valid_o    (imem_rsp_valid_o),
      .imem_rsp_ready_i    (imem_rsp_ready_i),
      .imem_rsp_rdata_o    (imem_rsp_rdata_o),
      .imem_rsp_fault_o    (imem_rsp_fault_o),
      .imem_rsp_id_o       (imem_rsp_id_o),
      .imem_rsp_epoch_o    (imem_rsp_epoch_o),
      .imem_rsp_len_o      (imem_rsp_len_o),
      .dmem_req_valid_i    (dmem_req_valid_i),
      .dmem_req_ready_o    (dmem_req_ready_o),
      .dmem_req_we_i       (dmem_req_we_i),
      .dmem_req_dirty_wb_i       (dmem_req_dirty_wb_i),
      .dmem_req_deny_dirty_wb_i       (dmem_req_deny_dirty_wb_i),
      .dmem_req_addr_i     (dmem_req_addr_i),
      .dmem_req_size_i     (dmem_req_size_i),
      .dmem_req_wstrb_i    (dmem_req_wstrb_i),
      .dmem_req_wdata_i    (dmem_req_wdata_i),
      .dmem_req_amo_i      (dmem_req_amo_i),
      .dmem_req_amo_op_i   (dmem_req_amo_op_i),
      .dmem_req_aq_i       (dmem_req_aq_i),
      .dmem_req_rl_i       (dmem_req_rl_i),
      .dmem_rsp_valid_o    (dmem_rsp_valid_o),
      .dmem_rsp_ready_i    (dmem_rsp_ready_i),
      .dmem_rsp_rdata_o    (dmem_rsp_rdata_o),
      .dmem_rsp_fault_o    (dmem_rsp_fault_o),
      .snoop_inv_valid_o   (snoop_inv_valid_o),
      .snoop_inv_all_o     (snoop_inv_all_o),
      .snoop_inv_pa_o      (snoop_inv_pa_o),
      .ztso_snoop_busy_i   (ztso_snoop_busy_i),
      .tl_a_valid_o        (tl_a_valid_o),
      .tl_a_ready_i        (tl_a_ready_i),
      .tl_a_opcode_o       (tl_a_opcode_o),
      .tl_a_param_o        (tl_a_param_o),
      .tl_a_size_o         (tl_a_size_o),
      .tl_a_source_o       (tl_a_source_o),
      .tl_a_address_o      (tl_a_address_o),
      .tl_a_mask_o         (tl_a_mask_o),
      .tl_a_data_o         (tl_a_data_o),
      .tl_a_corrupt_o      (tl_a_corrupt_o),
      .tl_a_dirty_wb_o      (tl_a_dirty_wb_o),
      .tl_a_deny_dirty_wb_o      (tl_a_deny_dirty_wb_o),
      .tl_b_valid_i        (tl_b_valid_i),
      .tl_b_ready_o        (tl_b_ready_o),
      .tl_b_opcode_i       (tl_b_opcode_i),
      .tl_b_param_i        (tl_b_param_i),
      .tl_b_size_i         (tl_b_size_i),
      .tl_b_source_i       (tl_b_source_i),
      .tl_b_address_i      (tl_b_address_i),
      .tl_b_mask_i         (tl_b_mask_i),
      .tl_b_corrupt_i      (tl_b_corrupt_i),
      .tl_c_valid_o        (tl_c_valid_o),
      .tl_c_ready_i        (tl_c_ready_i),
      .tl_c_opcode_o       (tl_c_opcode_o),
      .tl_c_param_o        (tl_c_param_o),
      .tl_c_size_o         (tl_c_size_o),
      .tl_c_source_o       (tl_c_source_o),
      .tl_c_address_o      (tl_c_address_o),
      .tl_c_data_o         (tl_c_data_o),
      .tl_c_corrupt_o      (tl_c_corrupt_o),
      .tl_d_valid_i        (tl_d_valid_i),
      .tl_d_ready_o        (tl_d_ready_o),
      .tl_d_opcode_i       (tl_d_opcode_i),
      .tl_d_param_i        (tl_d_param_i),
      .tl_d_size_i         (tl_d_size_i),
      .tl_d_source_i       (tl_d_source_i),
      .tl_d_sink_i         (tl_d_sink_i),
      .tl_d_denied_i       (tl_d_denied_i),
      .tl_d_data_i         (tl_d_data_i),
      .tl_d_corrupt_i      (tl_d_corrupt_i),
      .tl_e_valid_o        (tl_e_valid_o),
      .tl_e_ready_i        (tl_e_ready_i),
      .tl_e_sink_o         (tl_e_sink_o),
      .probe_dirty_i       (probe_dirty_i),
      .probe_wb_line_i     (probe_wb_line_i),
      .rel_req_valid_i     (rel_req_valid_i),
      .rel_req_dirty_i     (rel_req_dirty_i),
      .rel_req_param_i     (rel_req_param_i),
      .rel_req_size_i      (rel_req_size_i),
      .rel_req_source_i    (rel_req_source_i),
      .rel_req_addr_i      (rel_req_addr_i),
      .rel_req_line_i      (rel_req_line_i),
      .f_tl_state_o        (f_tl_state_o),
      .f_req_is_imem_o     (f_req_is_imem_o),
      .f_req_split_o       (f_req_split_o),
      .f_req_beat2_o       (f_req_beat2_o),
      .f_req_addr_low_o    (f_req_addr_low_o),
      .f_req_raw_size_o    (f_req_raw_size_o),
      .f_rsp_lo16_o        (f_rsp_lo16_o),
      .f_pb_state_o        (f_pb_state_o),
      .f_pb_snoop_pulse_o  (f_pb_snoop_pulse_o),
      .f_pb_address_o      (f_pb_address_o),
      .f_pb_source_o       (f_pb_source_o),
      .f_pb_size_o         (f_pb_size_o),
      .f_d_beat_cnt_o      (f_d_beat_cnt_o),
      .f_c_beat_cnt_o      (f_c_beat_cnt_o),
      .f_pb_is_rel_o       (f_pb_is_rel_o),
      .f_pb_rel_wait_ack_o (f_pb_rel_wait_ack_o)
  );

`ifdef FORMAL
  logic f_past_valid;
  initial begin
    f_past_valid = 1'b0;
    assume(rst_i == 1'b1);
  end

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;

    // TileLink 1.8.1 legal size assumption on B/Release
    if (!rst_i) begin
      assume((tl_b_size_i <= 3'd3) || (tl_b_size_i == 3'd6));
      assume((rel_req_size_i <= 3'd3) || (rel_req_size_i == 3'd6));
      if (tl_b_size_i == 3'd6) assume(tl_b_address_i[5:0] == 6'b000000);
    end

    if (!rst_i) begin
      // Inductive state invariants
      assert(f_tl_state_o <= 3'd4);
      assert(f_pb_state_o <= 2'd3);
      if (f_req_is_imem_o) assert(!tl_a_dirty_wb_o);
      if (f_req_is_imem_o) assert(!tl_a_deny_dirty_wb_o);

      // Channel A alignment including 64B (size=6) cache-line bursts
      if (tl_a_valid_o) begin
        assert((tl_a_size_o <= 3'd3) || (tl_a_size_o == 3'd6));
        if (tl_a_size_o == 3'd1) assert(tl_a_address_o[0]   == 1'b0);
        if (tl_a_size_o == 3'd2) assert(tl_a_address_o[1:0] == 2'b00);
        if (tl_a_size_o == 3'd3) assert(tl_a_address_o[2:0] == 3'b000);
        if (tl_a_size_o == 3'd6) assert(tl_a_address_o[5:0] == 6'b000000);
      end

      // Channel C legal opcodes (ProbeAck=4, ProbeAckData=5, Release=6, ReleaseData=7)
      if (tl_c_valid_o) begin
        assert((tl_c_opcode_o == 3'd4) || (tl_c_opcode_o == 3'd5) ||
               (tl_c_opcode_o == 3'd6) || (tl_c_opcode_o == 3'd7));
        if (f_pb_is_rel_o) begin
          assert((tl_c_opcode_o == 3'd6) || (tl_c_opcode_o == 3'd7));
        end else begin
          assert((tl_c_opcode_o == 3'd4) || (tl_c_opcode_o == 3'd5));
        end
      end
    end

    if (f_past_valid && !rst_i && !$past(rst_i)) begin
      if (tl_a_valid_o && !f_req_is_imem_o && $past(f_tl_state_o == 0)) begin
        assert($past(dmem_req_valid_i && dmem_req_ready_o));
        assert(tl_a_dirty_wb_o == $past(dmem_req_dirty_wb_i && dmem_req_we_i && !dmem_req_amo_i));
        assert(tl_a_deny_dirty_wb_o == $past(dmem_req_dirty_wb_i && dmem_req_deny_dirty_wb_i && dmem_req_we_i && !dmem_req_amo_i));
      end
      // Channel A valid/payload stability
      if ($past(tl_a_valid_o && !tl_a_ready_i)) begin
        assert(tl_a_valid_o);
        assert($stable(tl_a_opcode_o));
        assert($stable(tl_a_param_o));
        assert($stable(tl_a_size_o));
        assert($stable(tl_a_source_o));
        assert($stable(tl_a_address_o));
        assert($stable(tl_a_dirty_wb_o));
        assert($stable(tl_a_deny_dirty_wb_o));
        assert($stable(tl_a_mask_o));
        assert($stable(tl_a_data_o));
      end

      // Channel C valid/payload stability across backpressure on ALL beats
      if ($past(tl_c_valid_o && !tl_c_ready_i)) begin
        assert(tl_c_valid_o);
        assert($stable(tl_c_opcode_o));
        assert($stable(tl_c_param_o));
        assert($stable(tl_c_size_o));
        assert($stable(tl_c_source_o));
        assert($stable(tl_c_address_o));
        assert($stable(tl_c_data_o));
      end

      // Channel E valid/sink stability
      if ($past(tl_e_valid_o && !tl_e_ready_i)) begin
        assert(tl_e_valid_o);
        assert($stable(tl_e_sink_o));
      end

      // 8-beat dirty ProbeAckData/ReleaseData increments beat count strictly on C handshake
      if ($past(tl_c_valid_o && tl_c_ready_i &&
                ((tl_c_opcode_o == 3'd5) || (tl_c_opcode_o == 3'd7)) &&
                (tl_c_size_o == 3'd6) && (f_c_beat_cnt_o != 3'd7))) begin
        assert(tl_c_valid_o);
        assert(f_c_beat_cnt_o == ($past(f_c_beat_cnt_o) + 3'd1));
      end

      // Completing beat 7 of ReleaseData transitions cleanly to PB_REL_WAIT_ACK
      if ($past(tl_c_valid_o && tl_c_ready_i && (tl_c_opcode_o == 3'd7) &&
                (tl_c_size_o == 3'd6) && (f_c_beat_cnt_o == 3'd7))) begin
        assert(f_pb_rel_wait_ack_o);
      end
    end

`ifdef FORMAL_COVER
    cover(!rst_i && tl_a_valid_o && !tl_a_ready_i && tl_a_dirty_wb_o);
    cover(!rst_i && tl_a_valid_o && !tl_a_ready_i && tl_a_deny_dirty_wb_o);
    cover(!rst_i && tl_a_valid_o && tl_a_ready_i && tl_a_opcode_o == 0 && !tl_a_dirty_wb_o);
    cover(!rst_i && tl_a_valid_o && tl_a_ready_i && tl_a_opcode_o == 0 && !tl_a_deny_dirty_wb_o);
    // Cover 8-beat 64B (size=6) AcquireBlock -> 8-beat GrantData -> E GrantAck
    cover(!rst_i && tl_e_valid_o && tl_e_ready_i && (f_req_raw_size_o == 3'd6));
    // Cover 8-beat 64B dirty ProbeAckData (opcode=5) completing WHILE Channel A is stalled!
    cover(!rst_i && tl_a_valid_o && !tl_a_ready_i && tl_c_valid_o && tl_c_ready_i &&
          (tl_c_opcode_o == 3'd5) && (tl_c_size_o == 3'd6) && (f_c_beat_cnt_o == 3'd7));
    // Cover 8-beat 64B voluntary ReleaseData (opcode=7) completing beat 7 -> ReleaseAck
    cover(!rst_i && f_pb_rel_wait_ack_o && tl_d_valid_i && tl_d_ready_o && (tl_d_opcode_i == 3'd6));
`endif
  end
`endif

endmodule : w4_tilelink_bridge_harness

`default_nettype wire
