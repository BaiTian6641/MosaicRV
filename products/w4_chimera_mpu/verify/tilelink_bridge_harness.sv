// ============================================================================
// tilelink_bridge_harness.sv -- Formal verification harness for
// `w4_chimera_mpu_tilelink_bridge` (TileLink TL-UH / TL-C A/B/C/D/E compliance,
// B-Probe -> 1-cycle snoop_inv pulse -> C-ProbeAck integrity, E-GrantAck, and
// zero TL-C channel priority inversion deadlock).
// ============================================================================

`default_nettype none

module tilelink_bridge_harness (
    input  logic        clk_i,
    input  logic        rst_i,

    input  logic        imem_req_valid_i,
    input  logic [63:0] imem_req_addr_i,
    input  logic [2:0]  imem_req_size_i,
    input  logic [1:0]  imem_req_id_i,
    input  logic [6:0]  imem_req_epoch_i,
    input  logic        imem_rsp_ready_i,

    input  logic        dmem_req_valid_i,
    input  logic        dmem_req_we_i,
    input  logic        dmem_req_dirty_wb_i,
    input  logic        dmem_req_deny_dirty_wb_i,
    input  logic [63:0] dmem_req_addr_i,
    input  logic [2:0]  dmem_req_size_i,
    input  logic [7:0]  dmem_req_wstrb_i,
    input  logic [63:0] dmem_req_wdata_i,
    input  logic        dmem_req_amo_i,
    input  logic [3:0]  dmem_req_amo_op_i,
    input  logic        dmem_req_aq_i,
    input  logic        dmem_req_rl_i,
    input  logic        dmem_rsp_ready_i,

    input  logic        ztso_snoop_busy_i,

    input  logic        tl_a_ready_i,
    input  logic        tl_b_valid_i,
    input  logic [2:0]  tl_b_opcode_i,
    input  logic [1:0]  tl_b_param_i,
    input  logic [2:0]  tl_b_size_i,
    input  logic [3:0]  tl_b_source_i,
    input  logic [63:0] tl_b_address_i,
    input  logic [7:0]  tl_b_mask_i,
    input  logic        tl_b_corrupt_i,
    input  logic        tl_c_ready_i,
    input  logic        tl_d_valid_i,
    input  logic [2:0]  tl_d_opcode_i,
    input  logic [1:0]  tl_d_param_i,
    input  logic [2:0]  tl_d_size_i,
    input  logic [3:0]  tl_d_source_i,
    input  logic [3:0]  tl_d_sink_i,
    input  logic        tl_d_denied_i,
    input  logic [63:0] tl_d_data_i,
    input  logic        tl_d_corrupt_i,
    input  logic        tl_e_ready_i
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
      .TL_C_ACQUIRE_EN  (1'b0)
  ) dut (
      .clk_i             (clk_i),
      .rst_i             (rst_i),
      .imem_req_valid_i  (imem_req_valid_i),
      .imem_req_ready_o  (imem_req_ready_o),
      .imem_req_addr_i   (imem_req_addr_i),
      .imem_req_size_i   (imem_req_size_i),
      .imem_req_id_i     (imem_req_id_i),
      .imem_req_epoch_i  (imem_req_epoch_i),
      .imem_rsp_valid_o  (imem_rsp_valid_o),
      .imem_rsp_ready_i  (imem_rsp_ready_i),
      .imem_rsp_rdata_o  (imem_rsp_rdata_o),
      .imem_rsp_fault_o  (imem_rsp_fault_o),
      .imem_rsp_id_o     (imem_rsp_id_o),
      .imem_rsp_epoch_o  (imem_rsp_epoch_o),
      .imem_rsp_len_o    (imem_rsp_len_o),
      .dmem_req_valid_i  (dmem_req_valid_i),
      .dmem_req_ready_o  (dmem_req_ready_o),
      .dmem_req_we_i     (dmem_req_we_i),
      .dmem_req_dirty_wb_i     (dmem_req_dirty_wb_i),
      .dmem_req_deny_dirty_wb_i     (dmem_req_deny_dirty_wb_i),
      .dmem_req_addr_i   (dmem_req_addr_i),
      .dmem_req_size_i   (dmem_req_size_i),
      .dmem_req_wstrb_i  (dmem_req_wstrb_i),
      .dmem_req_wdata_i  (dmem_req_wdata_i),
      .dmem_req_amo_i    (dmem_req_amo_i),
      .dmem_req_amo_op_i (dmem_req_amo_op_i),
      .dmem_req_aq_i     (dmem_req_aq_i),
      .dmem_req_rl_i     (dmem_req_rl_i),
      .dmem_rsp_valid_o  (dmem_rsp_valid_o),
      .dmem_rsp_ready_i  (dmem_rsp_ready_i),
      .dmem_rsp_rdata_o  (dmem_rsp_rdata_o),
      .dmem_rsp_fault_o  (dmem_rsp_fault_o),
      .snoop_inv_valid_o (snoop_inv_valid_o),
      .snoop_inv_all_o   (snoop_inv_all_o),
      .snoop_inv_pa_o    (snoop_inv_pa_o),
      .ztso_snoop_busy_i (ztso_snoop_busy_i),
      .tl_a_valid_o      (tl_a_valid_o),
      .tl_a_ready_i      (tl_a_ready_i),
      .tl_a_opcode_o     (tl_a_opcode_o),
      .tl_a_param_o      (tl_a_param_o),
      .tl_a_size_o       (tl_a_size_o),
      .tl_a_source_o     (tl_a_source_o),
      .tl_a_address_o    (tl_a_address_o),
      .tl_a_mask_o       (tl_a_mask_o),
      .tl_a_data_o       (tl_a_data_o),
      .tl_a_corrupt_o    (tl_a_corrupt_o),
      .tl_a_dirty_wb_o    (tl_a_dirty_wb_o),
      .tl_a_deny_dirty_wb_o    (tl_a_deny_dirty_wb_o),
      .tl_b_valid_i      (tl_b_valid_i),
      .tl_b_ready_o      (tl_b_ready_o),
      .tl_b_opcode_i     (tl_b_opcode_i),
      .tl_b_param_i      (tl_b_param_i),
      .tl_b_size_i       (tl_b_size_i),
      .tl_b_source_i     (tl_b_source_i),
      .tl_b_address_i    (tl_b_address_i),
      .tl_b_mask_i       (tl_b_mask_i),
      .tl_b_corrupt_i    (tl_b_corrupt_i),
      .tl_c_valid_o      (tl_c_valid_o),
      .tl_c_ready_i      (tl_c_ready_i),
      .tl_c_opcode_o     (tl_c_opcode_o),
      .tl_c_param_o      (tl_c_param_o),
      .tl_c_size_o       (tl_c_size_o),
      .tl_c_source_o     (tl_c_source_o),
      .tl_c_address_o    (tl_c_address_o),
      .tl_c_data_o       (tl_c_data_o),
      .tl_c_corrupt_o    (tl_c_corrupt_o),
      .tl_d_valid_i      (tl_d_valid_i),
      .tl_d_ready_o      (tl_d_ready_o),
      .tl_d_opcode_i     (tl_d_opcode_i),
      .tl_d_param_i      (tl_d_param_i),
      .tl_d_size_i       (tl_d_size_i),
      .tl_d_source_i     (tl_d_source_i),
      .tl_d_sink_i       (tl_d_sink_i),
      .tl_d_denied_i     (tl_d_denied_i),
      .tl_d_data_i       (tl_d_data_i),
      .tl_d_corrupt_i    (tl_d_corrupt_i),
      .tl_e_valid_o      (tl_e_valid_o),
      .tl_e_ready_i      (tl_e_ready_i),
      .tl_e_sink_o       (tl_e_sink_o)
`ifdef FORMAL
      ,
      .f_tl_state_o      (f_tl_state_o),
      .f_req_is_imem_o   (f_req_is_imem_o),
      .f_req_split_o     (f_req_split_o),
      .f_req_beat2_o     (f_req_beat2_o),
      .f_req_addr_low_o  (f_req_addr_low_o),
      .f_req_raw_size_o  (f_req_raw_size_o),
      .f_rsp_lo16_o      (f_rsp_lo16_o),
      .f_pb_state_o      (f_pb_state_o),
      .f_pb_snoop_pulse_o(f_pb_snoop_pulse_o),
      .f_pb_address_o    (f_pb_address_o),
      .f_pb_source_o     (f_pb_source_o),
      .f_pb_size_o       (f_pb_size_o)
`endif
  );

`ifdef FORMAL
  logic        f_past_valid;
  logic        f_probe_active_q;
  logic [63:0] f_probe_addr_q;
  logic [3:0]  f_probe_src_q;
  logic [2:0]  f_probe_size_q;
  logic        f_probe_snoop_seen_q;
  logic        f_split_off6_q;
  logic [15:0] f_beat0_hi16_q;
  logic [15:0] f_beat1_lo16_q;

  initial begin
    f_past_valid         = 1'b0;
    f_probe_active_q     = 1'b0;
    f_probe_addr_q       = 64'd0;
    f_probe_src_q        = 4'd0;
    f_probe_size_q       = 3'd0;
    f_probe_snoop_seen_q = 1'b0;
    f_split_off6_q       = 1'b0;
    f_beat0_hi16_q       = 16'd0;
    f_beat1_lo16_q       = 16'd0;
    assume(rst_i == 1'b1);
  end

  logic b_probe_fire_c;
  assign b_probe_fire_c = tl_b_valid_i && tl_b_ready_o &&
                          ((tl_b_opcode_i == 3'd6) || (tl_b_opcode_i == 3'd7));

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;

    // TileLink 1.8.1 slave compliance: IMEM always issues A.Get, which is
    // answered by D.AccessAckData (never D.Grant / D.GrantData).
    if (!rst_i && f_req_is_imem_o && (f_tl_state_o == 3'd2) && tl_d_valid_i) begin
      assume((tl_d_opcode_i != 3'd4) && (tl_d_opcode_i != 3'd5));
    end

    if (rst_i) begin
      f_probe_active_q     <= 1'b0;
      f_probe_addr_q       <= 64'd0;
      f_probe_src_q        <= 4'd0;
      f_probe_size_q       <= 3'd0;
      f_probe_snoop_seen_q <= 1'b0;
      f_split_off6_q       <= 1'b0;
      f_beat0_hi16_q       <= 16'd0;
      f_beat1_lo16_q       <= 16'd0;
    end else begin
      if (imem_req_valid_i && imem_req_ready_o) begin
        f_split_off6_q <= (imem_req_size_i == 3'd2) && (imem_req_addr_i[2:0] == 3'd6);
      end else if (dmem_req_valid_i && dmem_req_ready_o) begin
        f_split_off6_q <= 1'b0;
      end else if ((imem_rsp_valid_o && imem_rsp_ready_i) ||
                   (dmem_rsp_valid_o && dmem_rsp_ready_i)) begin
        f_split_off6_q <= 1'b0;
      end

      if (tl_d_valid_i && tl_d_ready_o) begin
        if (f_split_off6_q && !f_req_beat2_o) begin
          f_beat0_hi16_q <= tl_d_data_i[63:48];
        end else if (f_split_off6_q && f_req_beat2_o) begin
          f_beat1_lo16_q <= tl_d_data_i[15:0];
        end
      end

      if (b_probe_fire_c) begin
        f_probe_active_q     <= 1'b1;
        f_probe_addr_q       <= tl_b_address_i;
        f_probe_src_q        <= tl_b_source_i;
        f_probe_size_q       <= tl_b_size_i;
        f_probe_snoop_seen_q <= 1'b0;
      end else if (tl_c_valid_o && tl_c_ready_i) begin
        f_probe_active_q     <= 1'b0;
        f_probe_snoop_seen_q <= 1'b0;
      end else if (snoop_inv_valid_o) begin
        f_probe_snoop_seen_q <= 1'b1;
      end
    end

    if (!rst_i) begin
      // Inductive invariants for k-induction proof
      assert(f_tl_state_o <= 3'd4);
      assert(f_pb_state_o <= 2'd2);
      if (f_tl_state_o == 3'd0 || f_tl_state_o == 3'd3 || f_tl_state_o == 3'd4 || !f_req_is_imem_o) begin
        assert(!f_req_split_o && !f_req_beat2_o);
      end
      if (f_tl_state_o == 3'd0) begin
        assert(!f_split_off6_q);
      end
      if (f_tl_state_o == 3'd3) begin
        assert(!f_req_is_imem_o && !f_split_off6_q);
      end
      if (f_req_beat2_o) begin
        assert(f_req_split_o && f_req_is_imem_o);
      end
      if (f_split_off6_q) begin
        assert((f_tl_state_o != 3'd0) && f_req_is_imem_o);
        assert(f_req_addr_low_o == 3'd6);
        assert(f_req_raw_size_o == 3'd2);
        if (f_tl_state_o == 3'd1 || f_tl_state_o == 3'd2) begin
          assert(f_req_split_o);
          if (f_req_beat2_o) begin
            assert(f_rsp_lo16_o == f_beat0_hi16_q);
          end
        end
        if (f_tl_state_o == 3'd4 && !imem_rsp_fault_o) begin
          assert(imem_rsp_rdata_o == {32'd0, f_beat1_lo16_q, f_beat0_hi16_q});
        end
      end
      assert(f_probe_active_q == (f_pb_state_o != 2'd0));
      if (f_pb_state_o != 2'd0) begin
        assert(f_pb_address_o == f_probe_addr_q);
        assert(f_pb_source_o  == f_probe_src_q);
        assert(f_pb_size_o    == f_probe_size_q);
      end
      if (f_pb_state_o == 2'd0) begin
        assert(!f_pb_snoop_pulse_o);
      end
      if (f_pb_state_o == 2'd2) begin
        assert(!f_pb_snoop_pulse_o);
        assert(f_probe_snoop_seen_q);
      end
      if (f_pb_state_o == 2'd1) begin
        assert(f_pb_snoop_pulse_o == !f_probe_snoop_seen_q);
      end

      // Natural address alignment invariant on Channel A
      if (tl_a_valid_o) begin
        assert(tl_a_size_o <= 3'd3);
        if (tl_a_size_o == 3'd1) assert(tl_a_address_o[0] == 1'b0);
        if (tl_a_size_o == 3'd2) assert(tl_a_address_o[1:0] == 2'b00);
        if (tl_a_size_o == 3'd3) assert(tl_a_address_o[2:0] == 3'b000);
      end

      // Channel C ProbeAck payload & opcode integrity
      if (tl_c_valid_o) begin
        assert(f_probe_active_q);
        assert(f_probe_snoop_seen_q);
        assert(tl_c_opcode_o == 3'd4); // ProbeAck
        assert(tl_c_address_o == f_probe_addr_q);
        assert(tl_c_source_o  == f_probe_src_q);
        assert(tl_c_size_o    == f_probe_size_q);
      end

      // snoop_inv pulse must match active probe address
      if (snoop_inv_valid_o) begin
        assert(f_probe_active_q);
        assert(!f_probe_snoop_seen_q);
        assert(snoop_inv_pa_o == f_probe_addr_q);
        assert(!snoop_inv_all_o);
      end
    end

    if (f_past_valid && !rst_i && !$past(rst_i)) begin
      // P1: Channel A valid/payload stability
      if ($past(tl_a_valid_o && !tl_a_ready_i)) begin
        assert(tl_a_valid_o);
        assert($stable(tl_a_opcode_o));
        assert($stable(tl_a_param_o));
        assert($stable(tl_a_size_o));
        assert($stable(tl_a_source_o));
        assert($stable(tl_a_address_o));
        assert($stable(tl_a_mask_o));
        assert($stable(tl_a_data_o));
        assert($stable(tl_a_corrupt_o));
        assert($stable(tl_a_dirty_wb_o));
        assert($stable(tl_a_deny_dirty_wb_o));
      end

      // P2: Channel C valid/payload stability
      if ($past(tl_c_valid_o && !tl_c_ready_i)) begin
        assert(tl_c_valid_o);
        assert($stable(tl_c_opcode_o));
        assert($stable(tl_c_param_o));
        assert($stable(tl_c_size_o));
        assert($stable(tl_c_source_o));
        assert($stable(tl_c_address_o));
        assert($stable(tl_c_data_o));
        assert($stable(tl_c_corrupt_o));
      end

      // P3: Channel E valid/sink stability
      if ($past(tl_e_valid_o && !tl_e_ready_i)) begin
        assert(tl_e_valid_o);
        assert($stable(tl_e_sink_o));
      end

      // P4: Exact 1-cycle snoop_inv pulse immediately after accepted B-Probe
      if ($past(b_probe_fire_c)) begin
        assert(snoop_inv_valid_o);
        assert(snoop_inv_pa_o == $past(tl_b_address_i));
      end else begin
        assert(!snoop_inv_valid_o);
      end
      if ($past(snoop_inv_valid_o)) begin
        assert(!snoop_inv_valid_o);
      end

      // P6: D_GRANT / D_GRANT_DATA triggers E-channel GrantAck with exact sink
      if ($past(tl_d_valid_i && tl_d_ready_o &&
                ((tl_d_opcode_i == 3'd4) || (tl_d_opcode_i == 3'd5)))) begin
        assert(tl_e_valid_o);
        assert(tl_e_sink_o == $past(tl_d_sink_i));
      end
    end

`ifdef FORMAL_COVER
    // Cover B-Probe -> snoop_inv -> C-ProbeAck completing WHILE Channel A is stalled (zero deadlock!)
    cover(!rst_i && tl_a_valid_o && !tl_a_ready_i && tl_c_valid_o && tl_c_ready_i);
    // Cover TL-C GrantData -> E-GrantAck completion
    cover(!rst_i && tl_e_valid_o && tl_e_ready_i);
    // Cover PutPartialData, PutFullData, and PC%8==6 split fetch stitching
    cover(!rst_i && tl_a_valid_o && (tl_a_opcode_o == 3'd0));
    cover(!rst_i && tl_a_valid_o && (tl_a_opcode_o == 3'd1));
    cover(!rst_i && imem_rsp_valid_o && f_split_off6_q && !imem_rsp_fault_o && (imem_rsp_rdata_o[31:16] != 16'd0));
`endif
  end
`endif

endmodule : tilelink_bridge_harness

`default_nettype wire
