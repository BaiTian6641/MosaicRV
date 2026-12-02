// ============================================================================
// wishbone_bridge_harness.sv -- Formal verification harness for
// `w4_chimera_mpu_wishbone_bridge` (Wishbone B4 Pipelined compliance: BMC +
// k-induction prove + cover).
// ============================================================================

`default_nettype none

module wishbone_bridge_harness (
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
    input  logic [63:0] dmem_req_addr_i,
    input  logic [2:0]  dmem_req_size_i,
    input  logic [7:0]  dmem_req_wstrb_i,
    input  logic [63:0] dmem_req_wdata_i,
    input  logic        dmem_req_amo_i,
    input  logic [3:0]  dmem_req_amo_op_i,
    input  logic        dmem_req_aq_i,
    input  logic        dmem_req_rl_i,
    input  logic        dmem_rsp_ready_i,

    input  logic        wb_stall_i,
    input  logic        wb_ack_i,
    input  logic        wb_err_i,
    input  logic [63:0] wb_dat_i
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

  logic        wb_cyc_o;
  logic        wb_stb_o;
  logic        wb_we_o;
  logic [63:0] wb_adr_o;
  logic [63:0] wb_dat_o;
  logic [7:0]  wb_sel_o;
  logic        wb_lock_o;

  logic [1:0]  f_state_o;
  logic        f_req_is_imem_o;
  logic        f_req_split_o;
  logic        f_req_beat2_o;
  logic [2:0]  f_req_addr_low_o;
  logic [2:0]  f_req_size_o;
  logic [15:0] f_rsp_lo16_o;
  logic [63:0] f_req_adr_o;
  logic [1:0]  f_req_id_o;
  logic [6:0]  f_req_epoch_o;
  logic        f_rsp_fault_o;

  w4_chimera_mpu_wishbone_bridge #(
      .ADDR_W   (64),
      .DATA_W   (64),
      .REQ_ID_W (2),
      .EPOCH_W  (7)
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
      .wb_cyc_o          (wb_cyc_o),
      .wb_stb_o          (wb_stb_o),
      .wb_we_o           (wb_we_o),
      .wb_adr_o          (wb_adr_o),
      .wb_dat_o          (wb_dat_o),
      .wb_sel_o          (wb_sel_o),
      .wb_lock_o         (wb_lock_o),
      .wb_stall_i        (wb_stall_i),
      .wb_ack_i          (wb_ack_i),
      .wb_err_i          (wb_err_i),
      .wb_dat_i          (wb_dat_i)
`ifdef FORMAL
      ,
      .f_state_o         (f_state_o),
      .f_req_is_imem_o   (f_req_is_imem_o),
      .f_req_split_o     (f_req_split_o),
      .f_req_beat2_o     (f_req_beat2_o),
      .f_req_addr_low_o  (f_req_addr_low_o),
      .f_req_size_o      (f_req_size_o),
      .f_rsp_lo16_o      (f_rsp_lo16_o),
      .f_req_adr_o       (f_req_adr_o),
      .f_req_id_o        (f_req_id_o),
      .f_req_epoch_o     (f_req_epoch_o),
      .f_rsp_fault_o     (f_rsp_fault_o)
`endif
  );

`ifdef FORMAL
  logic        f_past_valid;
  logic        f_inflight_q;
  logic        f_is_imem_q;
  logic [1:0]  f_imem_id_q;
  logic [6:0]  f_imem_epoch_q;
  logic        f_expect_err_q;
  logic        f_split_off6_q;
  logic [15:0] f_beat0_hi16_q;
  logic [15:0] f_beat1_lo16_q;

  logic f_beat0_split_cont_c;
  assign f_beat0_split_cont_c = wb_cyc_o && (!wb_stb_o || !wb_stall_i) &&
                                wb_ack_i && !wb_err_i &&
                                f_req_is_imem_o && f_req_split_o && !f_req_beat2_o;

  initial begin
    f_past_valid   = 1'b0;
    f_inflight_q   = 1'b0;
    f_is_imem_q    = 1'b0;
    f_imem_id_q    = 2'd0;
    f_imem_epoch_q = 7'd0;
    f_expect_err_q = 1'b0;
    f_split_off6_q = 1'b0;
    f_beat0_hi16_q = 16'd0;
    f_beat1_lo16_q = 16'd0;
    assume(rst_i == 1'b1);
  end

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;

    // Wishbone B4 Slave compliance: ACK and ERR are mutually exclusive
    assume(!(wb_ack_i && wb_err_i));

    if (rst_i) begin
      f_inflight_q   <= 1'b0;
      f_is_imem_q    <= 1'b0;
      f_imem_id_q    <= 2'd0;
      f_imem_epoch_q <= 7'd0;
      f_expect_err_q <= 1'b0;
      f_split_off6_q <= 1'b0;
      f_beat0_hi16_q <= 16'd0;
      f_beat1_lo16_q <= 16'd0;
    end else begin
      if (imem_req_valid_i && imem_req_ready_o) begin
        f_inflight_q   <= 1'b1;
        f_is_imem_q    <= 1'b1;
        f_imem_id_q    <= imem_req_id_i;
        f_imem_epoch_q <= imem_req_epoch_i;
        f_split_off6_q <= (imem_req_size_i == 3'd2) && (imem_req_addr_i[2:0] == 3'd6);
      end else if (dmem_req_valid_i && dmem_req_ready_o) begin
        f_inflight_q   <= 1'b1;
        f_is_imem_q    <= 1'b0;
        f_split_off6_q <= 1'b0;
      end else if ((imem_rsp_valid_o && imem_rsp_ready_i) ||
                   (dmem_rsp_valid_o && dmem_rsp_ready_i)) begin
        f_inflight_q   <= 1'b0;
        f_split_off6_q <= 1'b0;
      end

      if (wb_cyc_o && (!wb_stb_o || !wb_stall_i) && (wb_ack_i || wb_err_i)) begin
        f_expect_err_q <= wb_err_i;
        if (f_split_off6_q && !f_req_beat2_o) begin
          f_beat0_hi16_q <= wb_dat_i[63:48];
        end else if (f_split_off6_q && f_req_beat2_o) begin
          f_beat1_lo16_q <= wb_dat_i[15:0];
        end
      end
    end

    if (!rst_i) begin
      // Inductive invariants linking tracker and DUT
      assert(f_inflight_q == (f_state_o != 2'd0));
      if (f_state_o == 2'd0 || f_state_o == 2'd3 || !f_req_is_imem_o) begin
        assert(!f_req_split_o && !f_req_beat2_o);
      end
      if (f_state_o == 2'd0) begin
        assert(!f_split_off6_q);
      end
      if (f_req_beat2_o) begin
        assert(f_req_split_o && f_req_is_imem_o);
      end
      if (f_split_off6_q) begin
        assert(f_inflight_q && f_is_imem_q && f_req_is_imem_o);
        assert(f_req_addr_low_o == 3'd6);
        assert(f_req_size_o == 3'd2);
        if (f_state_o == 2'd1 || f_state_o == 2'd2) begin
          assert(f_req_split_o);
          if (f_req_beat2_o) begin
            assert(f_rsp_lo16_o == f_beat0_hi16_q);
          end
        end
        if (f_state_o == 2'd3 && !f_rsp_fault_o) begin
          assert(imem_rsp_rdata_o == {32'd0, f_beat1_lo16_q, f_beat0_hi16_q});
        end
      end
      if (f_state_o != 2'd0) begin
        assert(f_is_imem_q == f_req_is_imem_o);
        assert(f_req_adr_o[2:0] == 3'b000);
      end
      if (f_state_o != 2'd0 && f_is_imem_q) begin
        assert(!wb_we_o);
        assert(f_req_id_o == f_imem_id_q);
        assert(f_req_epoch_o == f_imem_epoch_q);
      end
      if (f_state_o == 2'd3) begin
        assert(f_rsp_fault_o == f_expect_err_q);
      end

      // P1 & P2: Wishbone B4 STB/LOCK qualification & 64-bit aligned ADR
      assert(!wb_stb_o || wb_cyc_o);
      assert(!wb_lock_o || wb_cyc_o);
      if (wb_cyc_o) begin
        assert(wb_adr_o[2:0] == 3'b000);
      end

      // Mutual exclusion
      assert(!(imem_req_ready_o && dmem_req_ready_o));
      assert(!(imem_rsp_valid_o && dmem_rsp_valid_o));

      // Response integrity & PC%8==6 split stitching
      if (imem_rsp_valid_o) begin
        assert(f_inflight_q && f_is_imem_q);
        assert(imem_rsp_id_o == f_imem_id_q);
        assert(imem_rsp_epoch_o == f_imem_epoch_q);
        assert(imem_rsp_fault_o == f_expect_err_q);
        if (f_split_off6_q && !imem_rsp_fault_o) begin
          assert(imem_rsp_rdata_o == {32'd0, f_beat1_lo16_q, f_beat0_hi16_q});
        end
      end
      if (dmem_rsp_valid_o) begin
        assert(f_inflight_q && !f_is_imem_q);
        assert(dmem_rsp_fault_o == f_expect_err_q);
      end
    end

    // P3..P5: Temporal Wishbone B4 Pipelined Master rules
    if (f_past_valid && !rst_i && !$past(rst_i)) begin
      // STALL stability
      if ($past(wb_cyc_o && wb_stb_o && wb_stall_i)) begin
        assert(wb_cyc_o);
        assert(wb_stb_o);
        assert($stable(wb_we_o));
        assert($stable(wb_adr_o));
        assert($stable(wb_dat_o));
        assert($stable(wb_sel_o));
        assert($stable(wb_lock_o));
      end

      // STB drops after acceptance unless beat 0 of a 2-beat split fetch
      // received a same-cycle ACK and immediately starts beat 1 at adr+8.
      if ($past(wb_cyc_o && wb_stb_o && !wb_stall_i)) begin
        if ($past(f_beat0_split_cont_c)) begin
          assert(wb_cyc_o && wb_stb_o);
        end else begin
          assert(!wb_stb_o);
          if (!$past(wb_ack_i || wb_err_i)) begin
            assert(wb_cyc_o);
          end
        end
      end

      // Final beat ACK/ERR terminates CYC cleanly and presents core response;
      // beat-0 split ACK advances immediately to beat-1 STB.
      if ($past(wb_cyc_o && (!wb_stb_o || !wb_stall_i) && (wb_ack_i || wb_err_i))) begin
        if ($past(f_beat0_split_cont_c)) begin
          assert(wb_cyc_o && wb_stb_o);
          assert(!imem_rsp_valid_o && !dmem_rsp_valid_o);
        end else begin
          assert(!wb_cyc_o);
          assert(imem_rsp_valid_o || dmem_rsp_valid_o);
        end
      end
    end

`ifdef FORMAL_COVER
    // Cover 0-cycle combinational ACK, multi-cycle stalled+delayed ACK, ERR, LOCK, and PC%8==6 split
    cover(!rst_i && wb_cyc_o && wb_stb_o && !wb_stall_i && wb_ack_i);
    cover(!rst_i && wb_cyc_o && !wb_stb_o && wb_ack_i);
    cover(!rst_i && dmem_rsp_valid_o && dmem_rsp_fault_o);
    cover(!rst_i && wb_cyc_o && wb_lock_o);
    cover(!rst_i && imem_rsp_valid_o && f_split_off6_q && !imem_rsp_fault_o && (imem_rsp_rdata_o[31:16] != 16'd0));
`endif
  end
`endif

endmodule : wishbone_bridge_harness

`default_nettype wire
