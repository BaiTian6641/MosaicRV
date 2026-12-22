// SPDX-License-Identifier: Apache-2.0
// pio_sm.sv - HyperPIO-TT v2.1 Cycle-Accurate Programmable-IO State Machine
//
// Split cleanly into:
//   * `pio_sm_state` : Full per-SM architectural register state, 12.8/16.8 fractional
//                      divider, hardware delay countdown, and breakpoint/step controller.
//   * `pio_sm_exec`  : Purely combinational 24-bit v1/v2.1 ISA execution datapath
//                      (instantiated as Dedicated Lane 0 for SM0 and Shared Priority
//                      Lane 1 for SM1 > SM2 in `pio_core.sv`, preserving 100% independent
//                      3-SM architectural state and zero-jitter concurrent SM0 + SM1 execution
//                      while cutting 3-layer Metal2-Metal4 routing congestion by >30%).
//   * `pio_sm`       : 1-to-1 single-SM wrapper combining `pio_sm_state` + `pio_sm_exec`.

/* verilator lint_off DECLFILENAME */

module pio_sm_state #(
  parameter int unsigned ABITS    = 6,
  parameter int unsigned PIO_PINS = 16
) (
  input  logic                clk_i,
  input  logic                rst_ni,

  // ---- control ----
  input  logic                en_i,
  input  logic                restart_i,
  input  logic                clkrestart_i,
  input  logic                inj_wr_i,
  input  logic [23:0]         inj_data_i,
  input  logic                clr_sticky_i,
  input  logic                clr_cnt_i,

  // ---- divider / entry / debug-break config ----
  input  logic [19:0]         clkdiv_i,
  input  logic [19:0]         clkdiv_nxt_i,
  input  logic [ABITS-1:0]    entry_i,
  input  logic                v2_en_i,
  input  logic [31:0]         crc_init_i,
  input  logic [31:0]         crc_xorout_i,
  input  logic                brk_en_i,
  input  logic [ABITS-1:0]    brk_pc_i,
  input  logic                step_pulse_i,
  input  logic [PIO_PINS-1:0] pin_in_p_i,
  input  logic                tx_empty_i,
  input  logic                rx_full_i,
  input  logic                side_zero_i,

  // ---- execution lane handshake ----
  output logic                fast_active_o,
  output logic                want_exec_o,
  input  logic                exec_gnt_i,
  output logic                do_exec_o,

  // ---- architectural state to execution lane ----
  output logic [ABITS-1:0]    pc_q_o,
  output logic [3:0]          dly_q_o,
  output logic [31:0]         x_q_o,
  output logic [31:0]         y_q_o,
  output logic [31:0]         z_q_o,
  output logic [31:0]         isr_q_o,
  output logic [31:0]         osr_q_o,
  output logic [5:0]          isrc_q_o,
  output logic [5:0]          osrc_q_o,
  output logic [PIO_PINS-1:0] lvl_q_o,
  output logic [PIO_PINS-1:0] oe_q_o,
  output logic                inj_valid_q_o,
  output logic [23:0]         inj_instr_q_o,
  output logic                irqw_q_o,
  output logic [1:0]          depth_q_o,
  output logic [ABITS-1:0]    lstart0_q_o,
  output logic [ABITS-1:0]    lstart1_q_o,
  output logic [ABITS-1:0]    lend0_q_o,
  output logic [ABITS-1:0]    lend1_q_o,
  output logic [11:0]         lcnt0_q_o,
  output logic [11:0]         lcnt1_q_o,
  output logic [ABITS-1:0]    cstack0_q_o,
  output logic [ABITS-1:0]    cstack1_q_o,
  output logic [1:0]          cdepth_q_o,
  output logic [31:0]         crc_q_o,
  output logic [PIO_PINS-1:0] pin_prev_q_o,
  output logic                dmem_rd_pend_q_o,
  output logic                nrzi_tx_q_o,
  output logic                nrzi_rx_q_o,

  // ---- next-state from execution lane (committed iff do_exec_o) ----
  input  logic [ABITS-1:0]    pc_d_i,
  input  logic [3:0]          dly_d_i,
  input  logic [31:0]         wb_data_i,
  input  logic                x_we_i,
  input  logic                y_we_i,
  input  logic                z_we_i,
  input  logic [31:0]         isr_d_i,
  input  logic [31:0]         osr_d_i,
  input  logic [5:0]          isrc_d_i,
  input  logic [5:0]          osrc_d_i,
  input  logic [PIO_PINS-1:0] lvl_d_i,
  input  logic [PIO_PINS-1:0] oe_d_i,
  input  logic                inj_valid_d_i,
  input  logic [23:0]         inj_instr_d_i,
  input  logic                irqw_d_i,
  input  logic                illegal_set_i,
  input  logic                loopovf_set_i,
  input  logic [1:0]          depth_d_i,
  input  logic [ABITS-1:0]    lstart0_d_i,
  input  logic [ABITS-1:0]    lstart1_d_i,
  input  logic [ABITS-1:0]    lend0_d_i,
  input  logic [ABITS-1:0]    lend1_d_i,
  input  logic [11:0]         lcnt0_d_i,
  input  logic [11:0]         lcnt1_d_i,
  input  logic [ABITS-1:0]    cstack0_d_i,
  input  logic [ABITS-1:0]    cstack1_d_i,
  input  logic [1:0]          cdepth_d_i,
  input  logic [31:0]         crc_d_i,
  input  logic                dmem_rd_pend_d_i,
  input  logic                nrzi_tx_d_i,
  input  logic                nrzi_rx_d_i,
  input  logic                stall_d_i,
  input  logic [2:0]          reason_d_i,
  input  logic                ev_rxdrop_i,
  input  logic                ev_txunder_i,

  // ---- core status / pins / debug ----
  output logic [31:0]         lvl_o,
  output logic [31:0]         oe_o,
  output logic                tick_o,
  output logic                ev_rxdrop_o,
  output logic                ev_txunder_o,
  output logic                ev_rxstall_o,
  output logic                ev_txstall_o,
  output logic                stalled_o,
  output logic [2:0]          stall_reason_o,
  output logic                delaying_o,
  output logic [1:0]          loop_depth_o,
  output logic                inj_valid_o,
  output logic [23:0]         inj_instr_o,
  output logic                illegal_o,
  output logic                loop_ovf_o,
  output logic [31:0]         cycles_o,
  output logic [31:0]         stalls_o,
  output logic [31:0]         dbg_loop0_o,
  output logic [31:0]         dbg_loop1_o,
  output logic [31:0]         crc_val_o,
  output logic                brk_hit_o,
  output logic                step_pend_o,
  output logic [1:0]          call_depth_o
);

  localparam logic [31:0] PIN_VALID_MASK =
    (PIO_PINS >= 32) ? 32'hFFFF_FFFF : ((32'd1 << PIO_PINS) - 32'd1);

  logic [ABITS-1:0]    pc_q;
  logic [3:0]          dly_q;
  logic [31:0]         x_q, y_q, z_q, isr_q, osr_q;
  logic [5:0]          isrc_q, osrc_q;
  logic [PIO_PINS-1:0] lvl_q, oe_q;
  logic                inj_valid_q;
  logic [23:0]         inj_instr_q;
  logic                irqw_q;
  logic                illegal_q, loopovf_q;
  logic [1:0]          depth_q;
  logic [ABITS-1:0]    lstart_q [2];
  logic [ABITS-1:0]    lend_q   [2];
  logic [11:0]         lcnt_q   [2];
  logic [19:0]         ph_q;
  logic                tick_q;
  logic                stall_q;
  logic [2:0]          reason_q;
  logic [7:0]          cycles_q, stalls_q;

  logic [ABITS-1:0]    cstack_q [2];
  logic [1:0]          cdepth_q;
  logic [31:0]         crc_q;
  logic [PIO_PINS-1:0] pin_prev_q;
  logic                dmem_rd_pend_q;
  logic                nrzi_tx_q, nrzi_rx_q;
  logic                brk_arm_step_q;

  wire [19:0] div_eff     = (clkdiv_i     < 20'd256) ? 20'd256 : clkdiv_i;
  wire [19:0] div_eff_nxt = (clkdiv_nxt_i < 20'd256) ? 20'd256 : clkdiv_nxt_i;
  wire [20:0] ph_sum      = {1'b0, ph_q} + 21'd256;
  wire        tick_raw    = tick_q;
  wire [19:0] ph_nxt      = (ph_sum >= {1'b0, div_eff}) ? 20'(ph_sum - {1'b0, div_eff}) : ph_sum[19:0];

  wire brk_match = v2_en_i && brk_en_i && (pc_q == brk_pc_i) && (dly_q == 4'd0) && !brk_arm_step_q && !inj_valid_q;
  wire run_raw   = tick_raw && ((en_i && !brk_match) || inj_valid_q || (v2_en_i && brk_arm_step_q)) && !restart_i;
  wire src_inj   = inj_valid_q;
  wire dly_step  = run_raw && !src_inj && (dly_q != 4'd0);
  wire fifo_hold = stall_q && !src_inj && side_zero_i &&
                   ((((reason_q == 3'd2) || (reason_q == 3'd4)) && tx_empty_i) ||
                    ((reason_q == 3'd3) && rx_full_i));
  wire fifo_step = run_raw && (dly_q == 4'd0) && fifo_hold;
  wire want_exec = run_raw && (src_inj || ((dly_q == 4'd0) && !fifo_hold));
  wire exec_wait = want_exec && !exec_gnt_i;
  wire do_exec   = want_exec && exec_gnt_i;
  wire tick_eff  = tick_raw && !exec_wait;
  wire run_eff   = run_raw  && !exec_wait;

  logic [19:0] ph_d;
  always_comb begin
    if (clkrestart_i || restart_i) ph_d = 20'd0;
    else if (exec_wait)            ph_d = ph_q;
    else                           ph_d = ph_nxt;
  end
  wire tick_d = (({1'b0, ph_d} + 21'd256) >= {1'b0, div_eff_nxt});

  assign fast_active_o = tick_q && (en_i || inj_valid_q || (v2_en_i && brk_arm_step_q))
                                && (inj_valid_q || ((dly_q == 4'd0) && !fifo_hold));
  assign want_exec_o   = want_exec;
  assign do_exec_o     = do_exec;
  assign tick_o        = run_eff && en_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pc_q <= '0; dly_q <= '0;
      x_q <= '0; y_q <= '0; z_q <= '0; isr_q <= '0; osr_q <= '0;
      isrc_q <= '0; osrc_q <= 6'd32;
      lvl_q <= '0; oe_q <= '0;
      inj_valid_q <= 1'b0; inj_instr_q <= '0;
      irqw_q <= 1'b0; illegal_q <= 1'b0; loopovf_q <= 1'b0;
      depth_q <= '0;
      for (int i = 0; i < 2; i++) begin
        lstart_q[i] <= '0; lend_q[i] <= '0; lcnt_q[i] <= '0;
      end
      ph_q <= '0; tick_q <= 1'b1; stall_q <= 1'b0; reason_q <= '0;
      cycles_q <= '0; stalls_q <= '0;
      for (int i = 0; i < 2; i++) cstack_q[i] <= '0;
      cdepth_q <= 2'd0;
      crc_q <= 32'd0;
      pin_prev_q <= '0;
      dmem_rd_pend_q <= 1'b0;
      nrzi_tx_q <= 1'b1; nrzi_rx_q <= 1'b1;
      brk_arm_step_q <= 1'b0;
    end else begin
      ph_q   <= ph_d;
      tick_q <= tick_d;
      if (tick_eff) pin_prev_q <= pin_in_p_i;
      if (run_eff && en_i) cycles_q <= cycles_q + 8'd1;
      if ((do_exec && stall_d_i) || exec_wait || fifo_step) stalls_q <= stalls_q + 8'd1;
      if (clr_cnt_i) begin cycles_q <= '0; stalls_q <= '0; end

      if (do_exec) begin
        pc_q        <= pc_d_i;
        dly_q       <= dly_d_i;
        if (x_we_i) x_q <= wb_data_i;
        if (y_we_i) y_q <= wb_data_i;
        if (z_we_i) z_q <= wb_data_i;
        isr_q       <= isr_d_i;
        osr_q       <= osr_d_i;
        isrc_q      <= isrc_d_i;
        osrc_q      <= osrc_d_i;
        lvl_q       <= lvl_d_i;
        oe_q        <= oe_d_i;
        inj_valid_q <= inj_valid_d_i;
        inj_instr_q <= inj_instr_d_i;
        irqw_q      <= irqw_d_i;
        if (illegal_set_i) illegal_q <= 1'b1;
        if (loopovf_set_i) loopovf_q <= 1'b1;
        depth_q     <= depth_d_i;
        lstart_q[0] <= lstart0_d_i;
        lstart_q[1] <= lstart1_d_i;
        lend_q[0]   <= lend0_d_i;
        lend_q[1]   <= lend1_d_i;
        lcnt_q[0]   <= lcnt0_d_i;
        lcnt_q[1]   <= lcnt1_d_i;
        cstack_q[0] <= cstack0_d_i;
        cstack_q[1] <= cstack1_d_i;
        cdepth_q    <= cdepth_d_i;
        crc_q       <= crc_d_i;
        dmem_rd_pend_q <= dmem_rd_pend_d_i;
        nrzi_tx_q   <= nrzi_tx_d_i;
        nrzi_rx_q   <= nrzi_rx_d_i;
        stall_q     <= stall_d_i;
        reason_q    <= reason_d_i;
      end else if (exec_wait) begin
        stall_q  <= 1'b1;
        reason_q <= 3'd6;
      end else if (dly_step) begin
        dly_q    <= dly_q - 4'd1;
        stall_q  <= 1'b0;
        reason_q <= 3'd0;
      end

      if (step_pulse_i) brk_arm_step_q <= 1'b1;
      else if (do_exec && !stall_d_i) brk_arm_step_q <= 1'b0;

      if (clr_sticky_i) begin illegal_q <= 1'b0; loopovf_q <= 1'b0; end

      if (restart_i) begin
        pc_q <= entry_i; dly_q <= '0;
        isr_q <= '0; isrc_q <= '0; osr_q <= '0; osrc_q <= 6'd32;
        depth_q <= '0;
        cdepth_q <= 2'd0;
        crc_q <= crc_init_i;
        dmem_rd_pend_q <= 1'b0;
        nrzi_tx_q <= 1'b1; nrzi_rx_q <= 1'b1;
        brk_arm_step_q <= 1'b0;
        inj_valid_q <= 1'b0;
        irqw_q <= 1'b0; illegal_q <= 1'b0; loopovf_q <= 1'b0;
        stall_q <= 1'b0; reason_q <= '0;
      end

      if (inj_wr_i) begin
        inj_valid_q <= 1'b1;
        inj_instr_q <= inj_data_i;
      end
    end
  end

  assign pc_q_o           = pc_q;
  assign dly_q_o          = dly_q;
  assign x_q_o            = x_q;
  assign y_q_o            = y_q;
  assign z_q_o            = z_q;
  assign isr_q_o          = isr_q;
  assign osr_q_o          = osr_q;
  assign isrc_q_o         = isrc_q;
  assign osrc_q_o         = osrc_q;
  assign lvl_q_o          = lvl_q;
  assign oe_q_o           = oe_q;
  assign inj_valid_q_o    = inj_valid_q;
  assign inj_instr_q_o    = inj_instr_q;
  assign irqw_q_o         = irqw_q;
  assign depth_q_o        = depth_q;
  assign lstart0_q_o      = lstart_q[0];
  assign lstart1_q_o      = lstart_q[1];
  assign lend0_q_o        = lend_q[0];
  assign lend1_q_o        = lend_q[1];
  assign lcnt0_q_o        = lcnt_q[0];
  assign lcnt1_q_o        = lcnt_q[1];
  assign cstack0_q_o      = cstack_q[0];
  assign cstack1_q_o      = cstack_q[1];
  assign cdepth_q_o       = cdepth_q;
  assign crc_q_o          = crc_q;
  assign pin_prev_q_o     = pin_prev_q;
  assign dmem_rd_pend_q_o = dmem_rd_pend_q;
  assign nrzi_tx_q_o      = nrzi_tx_q;
  assign nrzi_rx_q_o      = nrzi_rx_q;

  assign lvl_o          = 32'(lvl_q) & PIN_VALID_MASK;
  assign oe_o           = 32'(oe_q)  & PIN_VALID_MASK;
  assign ev_rxdrop_o    = do_exec && ev_rxdrop_i;
  assign ev_txunder_o   = do_exec && ev_txunder_i;
  assign ev_rxstall_o   = (do_exec && stall_d_i && (reason_d_i == 3'd3)) ||
                          (fifo_step && (reason_q == 3'd3));
  assign ev_txstall_o   = (do_exec && stall_d_i && (reason_d_i == 3'd2 || reason_d_i == 3'd4)) ||
                          (fifo_step && (reason_q == 3'd2 || reason_q == 3'd4));
  assign stalled_o      = stall_q;
  assign stall_reason_o = reason_q;
  assign delaying_o     = (dly_q != 4'd0);
  assign loop_depth_o   = depth_q;
  assign inj_valid_o    = inj_valid_q;
  assign inj_instr_o    = inj_instr_q;
  assign illegal_o      = illegal_q;
  assign loop_ovf_o     = loopovf_q;
  assign cycles_o       = {24'd0, cycles_q};
  assign stalls_o       = {24'd0, stalls_q};
  assign dbg_loop0_o    = {4'd0, lcnt_q[0], 8'(lend_q[0]), 8'(lstart_q[0])};
  assign dbg_loop1_o    = {4'd0, lcnt_q[1], 8'(lend_q[1]), 8'(lstart_q[1])};
  assign crc_val_o      = crc_q ^ crc_xorout_i;
  assign brk_hit_o      = brk_match;
  assign step_pend_o    = brk_arm_step_q || dmem_rd_pend_q;
  assign call_depth_o   = cdepth_q;

endmodule : pio_sm_state


module pio_sm_exec #(
  parameter int unsigned ABITS    = 6,
  parameter int unsigned PIO_PINS = 16,
  parameter int unsigned RF_AW    = 2
) (
  input  logic [2:0]          sm_id_i,
  input  logic                do_exec_i,
  input  logic [23:0]         instr_mem_i,

  // ---- shared core inputs ----
  input  logic [31:0]         pin_in_i,
  input  logic [7:0]          irq_flags_i,
  input  logic                v2_en_i,
  input  logic [31:0]         cyc_i,

  // ---- selected SM configuration ----
  input  logic [ABITS-1:0]    wrap_bottom_i,
  input  logic [ABITS-1:0]    wrap_top_i,
  input  logic                in_right_i,
  input  logic                out_right_i,
  input  logic                autopush_i,
  input  logic                autopull_i,
  input  logic [5:0]          push_thresh_i,
  input  logic [5:0]          pull_thresh_i,
  input  logic [4:0]          out_base_i,
  input  logic [5:0]          out_count_i,
  input  logic [4:0]          set_base_i,
  input  logic [3:0]          set_count_i,
  input  logic [4:0]          side_base_i,
  input  logic [2:0]          side_count_i,
  input  logic                side_opt_i,
  input  logic                side_pindir_i,
  input  logic [4:0]          in_base_i,
  input  logic [5:0]          in_count_i,
  input  logic [4:0]          jmp_pin_i,
  input  logic [2:0]          crc_poly_sel_i,
  input  logic                crc_auto_in_i,
  input  logic                crc_auto_out_i,
  input  logic [31:0]         crc_init_i,
  input  logic [31:0]         crc_xorout_i,
  input  logic [1:0]          line_mode_i,

  // ---- selected SM FIFO status & data ----
  input  logic                tx_empty_i,
  input  logic [31:0]         tx_data_i,
  input  logic                rx_full_i,
  input  logic                status_i,

  // ---- selected SM architectural state ----
  input  logic [ABITS-1:0]    pc_q_i,
  input  logic [3:0]          dly_q_i,
  input  logic [31:0]         x_q_i,
  input  logic [31:0]         y_q_i,
  input  logic [31:0]         z_q_i,
  input  logic [31:0]         isr_q_i,
  input  logic [31:0]         osr_q_i,
  input  logic [5:0]          isrc_q_i,
  input  logic [5:0]          osrc_q_i,
  input  logic [PIO_PINS-1:0] lvl_q_i,
  input  logic [PIO_PINS-1:0] oe_q_i,
  input  logic                inj_valid_q_i,
  input  logic [23:0]         inj_instr_q_i,
  input  logic                irqw_q_i,
  input  logic [1:0]          depth_q_i,
  input  logic [ABITS-1:0]    lstart0_q_i,
  input  logic [ABITS-1:0]    lstart1_q_i,
  input  logic [ABITS-1:0]    lend0_q_i,
  input  logic [ABITS-1:0]    lend1_q_i,
  input  logic [11:0]         lcnt0_q_i,
  input  logic [11:0]         lcnt1_q_i,
  input  logic [ABITS-1:0]    cstack0_q_i,
  input  logic [ABITS-1:0]    cstack1_q_i,
  input  logic [1:0]          cdepth_q_i,
  input  logic [31:0]         crc_q_i,
  input  logic [PIO_PINS-1:0] pin_prev_q_i,
  input  logic                dmem_rd_pend_q_i,
  input  logic                nrzi_tx_q_i,
  input  logic                nrzi_rx_q_i,

  // ---- next-state outputs ----
  output logic [ABITS-1:0]    pc_d_o,
  output logic [3:0]          dly_d_o,
  output logic [31:0]         wb_data_o,
  output logic                x_we_o,
  output logic                y_we_o,
  output logic                z_we_o,
  output logic [31:0]         isr_d_o,
  output logic [31:0]         osr_d_o,
  output logic [5:0]          isrc_d_o,
  output logic [5:0]          osrc_d_o,
  output logic [PIO_PINS-1:0] lvl_d_o,
  output logic [PIO_PINS-1:0] oe_d_o,
  output logic                inj_valid_d_o,
  output logic [23:0]         inj_instr_d_o,
  output logic                irqw_d_o,
  output logic                illegal_set_o,
  output logic                loopovf_set_o,
  output logic [1:0]          depth_d_o,
  output logic [ABITS-1:0]    lstart0_d_o,
  output logic [ABITS-1:0]    lstart1_d_o,
  output logic [ABITS-1:0]    lend0_d_o,
  output logic [ABITS-1:0]    lend1_d_o,
  output logic [11:0]         lcnt0_d_o,
  output logic [11:0]         lcnt1_d_o,
  output logic [ABITS-1:0]    cstack0_d_o,
  output logic [ABITS-1:0]    cstack1_d_o,
  output logic [1:0]          cdepth_d_o,
  output logic [31:0]         crc_d_o,
  output logic                dmem_rd_pend_d_o,
  output logic                nrzi_tx_d_o,
  output logic                nrzi_rx_d_o,
  output logic                stall_d_o,
  output logic [2:0]          reason_d_o,
  output logic                ev_rxdrop_o,
  output logic                ev_txunder_o,

  // ---- combinational FIFO / IRQ / RegFile / Coprocessor / DMEM / XFER ----
  output logic                tx_pop_o,
  output logic                rx_push_o,
  output logic [31:0]         rx_data_o,
  output logic [7:0]          irq_set_o,
  output logic [7:0]          irq_clr_o,
  output logic [7:0]          irq_tgl_o,
  output logic [31:0]         src_a_data_o,

  output logic                cop_req_o,
  output logic                cop_is_crc8_o,
  output logic [2:0]          cop_op_o,
  output logic [31:0]         cop_in_o,
  output logic [7:0]          cop_aux_o,
  input  logic                cop_gnt_i,
  input  logic [31:0]         cop_res_i,

  output logic [RF_AW-1:0]    rf_raddr_o,
  input  logic [31:0]         rf_rdata_i,
  output logic                rf_we_o,
  output logic [RF_AW-1:0]    rf_waddr_o,

  output logic                dmem_req_o,
  output logic                dmem_we_o,
  output logic [7:0]          dmem_addr_o,
  input  logic                dmem_gnt_i,
  input  logic [31:0]         dmem_rdata_i,

  output logic                xfer_req_o,
  output logic [2:0]          xfer_dst_o,
  input  logic                xfer_gnt_i
);

  localparam logic [31:0] PIN_VALID_MASK =
    (PIO_PINS >= 32) ? 32'hFFFF_FFFF : ((32'd1 << PIO_PINS) - 32'd1);

  function automatic logic [31:0] mask_n(input logic [5:0] cnt);
    logic [31:0] m0, m1, m2, m3, m4;
    m0 = cnt[0] ? {31'h7FFF_FFFF, 1'b0} : 32'hFFFF_FFFF;
    m1 = cnt[1] ? {m0[29:0], 2'b0}      : m0;
    m2 = cnt[2] ? {m1[27:0], 4'b0}      : m1;
    m3 = cnt[3] ? {m2[23:0], 8'b0}      : m2;
    m4 = cnt[4] ? {m3[15:0], 16'b0}     : m3;
    return cnt[5] ? 32'hFFFF_FFFF : ~m4;
  endfunction

  function automatic logic [15:0] mask16_n(input logic [5:0] cnt);
    logic [15:0] m0, m1, m2, m3;
    m0 = cnt[0] ? {15'h7FFF, 1'b0}  : 16'hFFFF;
    m1 = cnt[1] ? {m0[13:0], 2'b0}  : m0;
    m2 = cnt[2] ? {m1[11:0], 4'b0}  : m1;
    m3 = cnt[3] ? {m2[7:0],  8'b0}  : m2;
    return (cnt[5] || cnt[4]) ? 16'hFFFF : ~m3;
  endfunction

  function automatic logic [7:0] sm_rev8(input logic [7:0] b);
    return {b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]};
  endfunction

  function automatic logic [31:0] sm_rev32(input logic [31:0] v);
    return {sm_rev8(v[7:0]), sm_rev8(v[15:8]), sm_rev8(v[23:16]), sm_rev8(v[31:24])};
  endfunction

  function automatic logic [31:0] sm_bswap32(input logic [31:0] v);
    return {v[7:0], v[15:8], v[23:16], v[31:24]};
  endfunction

  function automatic logic [15:0] ror16(input logic [15:0] v, input logic [3:0] b);
    logic [15:0] s0, s1, s2;
    s0 = b[0] ? {v[0],    v[15:1]}  : v;
    s1 = b[1] ? {s0[1:0], s0[15:2]} : s0;
    s2 = b[2] ? {s1[3:0], s1[15:4]} : s1;
    return b[3] ? {s2[7:0], s2[15:8]} : s2;
  endfunction

  function automatic logic [15:0] rol16(input logic [15:0] v, input logic [3:0] b);
    logic [15:0] s0, s1, s2;
    s0 = b[0] ? {v[14:0],  v[15]}    : v;
    s1 = b[1] ? {s0[13:0], s0[15:14]} : s0;
    s2 = b[2] ? {s1[11:0], s1[15:12]} : s1;
    return b[3] ? {s2[7:0], s2[15:8]} : s2;
  endfunction

  function automatic logic [31:0] ror32(input logic [31:0] v, input logic [4:0] b);
    logic [31:0] s0, s1, s2, s3;
    s0 = b[0] ? {v[0],     v[31:1]}   : v;
    s1 = b[1] ? {s0[1:0],  s0[31:2]}  : s0;
    s2 = b[2] ? {s1[3:0],  s1[31:4]}  : s1;
    s3 = b[3] ? {s2[7:0],  s2[31:8]}  : s2;
    return b[4] ? {s3[15:0], s3[31:16]} : s3;
  endfunction

  function automatic logic [31:0] rol32(input logic [31:0] v, input logic [4:0] b);
    logic [31:0] s0, s1, s2, s3;
    s0 = b[0] ? {v[30:0],  v[31]}     : v;
    s1 = b[1] ? {s0[29:0], s0[31:30]} : s0;
    s2 = b[2] ? {s1[27:0], s1[31:28]} : s1;
    s3 = b[3] ? {s2[23:0], s2[31:24]} : s2;
    return b[4] ? {s3[15:0], s3[31:16]} : s3;
  endfunction

  function automatic logic [31:0] pin_ror(input logic [31:0] v, input logic [4:0] b);
    return (PIO_PINS <= 16) ? {16'd0, ror16(v[15:0], b[3:0])} : ror32(v, b);
  endfunction

  function automatic logic [31:0] pin_rol(input logic [31:0] v, input logic [4:0] b);
    return (PIO_PINS <= 16) ? {16'd0, rol16(v[15:0], b[3:0])} : rol32(v, b);
  endfunction

  function automatic logic [31:0] crc_step1(
    input logic [31:0] c,
    input logic        bit_in,
    input logic [2:0]  poly_sel
  );
    logic        is_msb, tap_b, fb;
    logic [31:0] poly_m, keep_m, sh_c;
    unique case (poly_sel)
      3'd0:    begin is_msb = 1'b0; tap_b = c[0];  poly_m = 32'h0000_0014; keep_m = 32'h0000_001F; end // CRC-5-USB
      3'd1:    begin is_msb = 1'b1; tap_b = c[6];  poly_m = 32'h0000_0009; keep_m = 32'h0000_007F; end // CRC-7-SD
      3'd2:    begin is_msb = 1'b0; tap_b = c[0];  poly_m = 32'h0000_008C; keep_m = 32'h0000_00FF; end // CRC-8-MAXIM
      3'd3:    begin is_msb = 1'b1; tap_b = c[15]; poly_m = 32'h0000_1021; keep_m = 32'h0000_FFFF; end // CRC-16-CCITT
      3'd4:    begin is_msb = 1'b0; tap_b = c[0];  poly_m = 32'hEDB8_8320; keep_m = 32'hFFFF_FFFF; end // CRC-32-IEEE
      3'd5:    begin is_msb = 1'b0; tap_b = c[0];  poly_m = 32'h0000_A001; keep_m = 32'h0000_FFFF; end // CRC-16-USB
      3'd6:    begin is_msb = 1'b1; tap_b = c[14]; poly_m = 32'h0000_4599; keep_m = 32'h0000_7FFF; end // CRC-15-CAN
      default: begin is_msb = 1'b1; tap_b = c[7];  poly_m = 32'h0000_001D; keep_m = 32'h0000_00FF; end // CRC-8-J1850
    endcase
    fb   = tap_b ^ bit_in;
    sh_c = is_msb ? {c[30:0], 1'b0} : {1'b0, (c[31:1] & keep_m[31:1])};
    return (sh_c & keep_m) ^ ({32{fb}} & poly_m);
  endfunction

  localparam logic [3:0] OP_JMP = 4'h0, OP_WAIT = 4'h1, OP_IN = 4'h2, OP_OUT = 4'h3, OP_FIFO = 4'h4,
                         OP_MOV = 4'h5, OP_ALUR = 4'h6, OP_ALUI = 4'h7, OP_SET = 4'h8, OP_LOOP = 4'h9,
                         OP_LOOPR = 4'hA, OP_IRQ = 4'hB, OP_NOP = 4'hC,
                         OP_CALL_BIT = 4'hD, OP_MEM_XFER = 4'hE, OP_ADV_IO = 4'hF;

  typedef enum logic [3:0] {
    D_NONE, D_PINS, D_X, D_Y, D_Z, D_PINDIRS, D_PC, D_ISR, D_OSR, D_EXEC, D_SETPINS, D_SETDIRS
  } dst_e;

  wire        src_inj = inj_valid_q_i;
  wire [23:0] ins     = src_inj ? inj_instr_q_i : instr_mem_i;
  wire [3:0]  f_dly   = ins[23:20];
  wire [3:0]  f_ss    = ins[19:16];
  wire [3:0]  f_op    = ins[15:12];
  wire [11:0] f_arg   = ins[11:0];

  wire [PIO_PINS-1:0] pin_in_p  = pin_in_i[PIO_PINS-1:0];
  wire [31:0]         pin_in_m  = 32'(pin_in_p) & PIN_VALID_MASK;
  wire [31:0]         inwin     = (PIO_PINS <= 16)
                                  ? {16'd0, ror16(pin_in_m[15:0], in_base_i[3:0])
                                            & ((in_count_i == 6'd0) ? 16'hFFFF : mask16_n(in_count_i))}
                                  : (pin_ror(pin_in_m, in_base_i)
                                     & ((in_count_i == 6'd0) ? 32'hFFFF_FFFF : mask_n(in_count_i)));
  wire [31:0]         crc_xored = crc_q_i ^ crc_xorout_i;
  wire [31:0]         status_v  = {32{status_i}};

  wire  [2:0]  src_ms = (f_op == OP_IN) ? f_arg[10:8] : f_arg[2:0];
  logic [2:0]  src_a_sel;
  logic        src_a_zero;
  logic [31:0] src_a_raw, src_a_val;

  always_comb begin
    src_a_sel  = 3'd0;
    src_a_zero = 1'b0;
    unique case (f_op)
      OP_ALUR: begin
        src_a_sel  = f_arg[6:4];
        src_a_zero = (f_arg[6:4] == 3'd7);
      end
      OP_ALUI: begin
        unique case (f_arg[11:10])
          2'd0:    src_a_sel = 3'd0;
          2'd1:    src_a_sel = 3'd1;
          default: src_a_sel = 3'd2;
        endcase
      end
      OP_IN, OP_MOV: begin
        unique case (src_ms)
          3'd0:    src_a_sel  = 3'd5; // inwin
          3'd1:    src_a_sel  = 3'd0; // x_q
          3'd2:    src_a_sel  = 3'd1; // y_q
          3'd3:    src_a_sel  = 3'd2; // z_q
          3'd4:    src_a_zero = 1'b1; // 0
          3'd5:    src_a_sel  = 3'd6; // status_v
          3'd6:    src_a_sel  = 3'd3; // isr_q
          default: src_a_sel  = 3'd4; // osr_q
        endcase
      end
      OP_CALL_BIT: begin
        src_a_sel  = (f_arg[7:5] == 3'd6) ? 3'd7 : f_arg[7:5];
        src_a_zero = (f_arg[7:5] == 3'd7);
      end
      OP_MEM_XFER: begin
        unique case (f_arg[11:10])
          2'b01: begin // RFPUT
            src_a_sel  = (f_arg[9:7] == 3'd6) ? 3'd7 : f_arg[9:7];
            src_a_zero = (f_arg[9:7] == 3'd7);
          end
          2'b10: begin // DMEM ST
            src_a_sel = {1'b0, f_arg[8:7]};
          end
          default: begin // XFER (5=crc, 6=inwin)
            if (f_arg[5:3] == 3'd5)      src_a_sel  = 3'd7;
            else if (f_arg[5:3] == 3'd6) src_a_sel  = 3'd5;
            else                         src_a_sel  = f_arg[5:3];
            src_a_zero = (f_arg[5:3] == 3'd7);
          end
        endcase
      end
      OP_ADV_IO: begin
        src_a_sel = {1'b0, f_arg[7:6]};
      end
      default: ;
    endcase
  end

  always_comb begin
    unique case (src_a_sel)
      3'd0:    src_a_raw = x_q_i;
      3'd1:    src_a_raw = y_q_i;
      3'd2:    src_a_raw = z_q_i;
      3'd3:    src_a_raw = isr_q_i;
      3'd4:    src_a_raw = osr_q_i;
      3'd5:    src_a_raw = inwin;
      3'd6:    src_a_raw = status_v;
      default: src_a_raw = crc_xored;
    endcase
    src_a_val = src_a_zero ? 32'd0 : src_a_raw;
  end

  assign src_a_data_o = src_a_val;

  assign rf_raddr_o = (do_exec_i && v2_en_i && (f_op == OP_MEM_XFER) && (f_arg[11:10] == 2'b00))
                      ? (f_arg[6] ? y_q_i[RF_AW-1:0] : f_arg[RF_AW-1:0]) : '0;

  always_comb begin
    dmem_req_o  = 1'b0;
    dmem_we_o   = 1'b0;
    dmem_addr_o = 8'd0;
    xfer_req_o  = 1'b0;
    xfer_dst_o  = 3'd0;
    if (do_exec_i && v2_en_i && (f_op == OP_MEM_XFER)) begin
      if (f_arg[11:10] == 2'b10) begin
        dmem_addr_o = f_arg[6] ? y_q_i[7:0] : {2'b00, f_arg[5:0]};
        if (f_arg[9]) begin
          dmem_req_o = 1'b1;
          dmem_we_o  = 1'b1;
        end else if (!dmem_rd_pend_q_i) begin
          dmem_req_o = 1'b1;
          dmem_we_o  = 1'b0;
        end
      end else if (f_arg[11:10] == 2'b11) begin
        xfer_req_o = 1'b1;
        xfer_dst_o = f_arg[6] ? 3'(sm_id_i + f_arg[9:7]) : f_arg[9:7];
      end
    end
  end

  wire top_i     = (depth_q_i == 2'd2);
  wire osr_empty = (osrc_q_i >= pull_thresh_i);
  wire isr_full  = (isrc_q_i >= push_thresh_i);

  function automatic logic [ABITS-1:0] wrap_next(input logic [ABITS-1:0] p,
                                                 input logic [ABITS-1:0] top,
                                                 input logic [ABITS-1:0] bot);
    return (p == top) ? bot : p + 1'b1;
  endfunction

  function automatic logic [1:0] calc_jump_depth(
    input logic [ABITS-1:0] tgt_p,
    input logic [1:0]       cur_depth,
    input logic [ABITS-1:0] ls0,
    input logic [ABITS-1:0] le0,
    input logic [ABITS-1:0] ls1,
    input logic [ABITS-1:0] le1
  );
    logic c0, c1;
    c0 = (tgt_p >= ls0) && (tgt_p <= le0);
    c1 = (tgt_p >= ls1) && (tgt_p <= le1);
    if (cur_depth == 2'd2)      return c1 ? 2'd2 : (c0 ? 2'd1 : 2'd0);
    else if (cur_depth == 2'd1) return c0 ? 2'd1 : 2'd0;
    else                        return 2'd0;
  endfunction

  wire [5:0]  n_pre      = (f_arg[4:0] == 5'd0) ? 6'd32 : {1'b0, f_arg[4:0]};
  wire [31:0] osr_use_w  = (autopull_i && osr_empty && !tx_empty_i) ? tx_data_i : osr_q_i;
  wire [5:0]  osrc_use_w = (autopull_i && osr_empty && !tx_empty_i) ? 6'd0      : osrc_q_i;

  // Dedicated fast OP_OUT shifter & OP_MOV transform so D_PC never serializes behind OP_IN / ALU / COP
  wire [31:0] out_sh_m   = mask_n(n_pre);
  wire [31:0] out_rot_in = out_right_i ? sm_rev32(osr_use_w) : osr_use_w;
  wire [31:0] out_rot_w  = rol32(out_rot_in, n_pre[4:0]);
  wire [31:0] out_v_w    = (out_right_i ? osr_use_w : out_rot_w) & out_sh_m;
  wire [31:0] out_shl_m  = out_rot_w & ~out_sh_m;
  wire [31:0] out_osr_n  = out_right_i ? sm_rev32(out_shl_m) : out_shl_m;

  logic [31:0] mov_v_w;
  always_comb begin
    unique case (f_arg[7:6])
      2'd1:    mov_v_w = ~src_a_val;
      2'd2:    mov_v_w = sm_rev32(src_a_val);
      2'd3:    mov_v_w = sm_bswap32(src_a_val);
      default: mov_v_w = src_a_val;
    endcase
  end

  logic [31:0] b_v_w;
  always_comb begin
    if (f_op == OP_ALUR) begin
      unique case (f_arg[3:1])
        3'd0: b_v_w = x_q_i;   3'd1: b_v_w = y_q_i;    3'd2: b_v_w = z_q_i;    3'd3: b_v_w = isr_q_i;
        3'd4: b_v_w = osr_q_i; 3'd5: b_v_w = inwin;    3'd6: b_v_w = status_v; default: b_v_w = 32'd0;
      endcase
    end else begin
      b_v_w = {25'd0, f_arg[6:0]};
    end
  end

  wire        inv_a_w    = (f_op == OP_ALUI) && (f_arg[9:7] == 3'd7);
  wire        inv_b_w    = ((f_op == OP_ALUR) || (f_op == OP_ALUI)) && (f_arg[9:7] != 3'd0) && !inv_a_w;
  wire        add_cin_w  = inv_a_w | inv_b_w;
  wire [33:0] sum34_w    = {1'b0, (inv_a_w ? ~src_a_val : src_a_val), add_cin_w}
                         + {1'b0, (inv_b_w ? ~b_v_w     : b_v_w),     1'b1};
  wire [32:0] add_res_w  = sum34_w[33:1];
  wire        _unused_sum34_0 = sum34_w[0];

  // Hoisted OP_JMP / OP_LOOPR comparators & parallel jump-target loop-depth evaluators
  wire        jmp_x_z    = (x_q_i == 32'd0);
  wire        jmp_y_z    = (y_q_i == 32'd0);
  wire        jmp_z_z    = (z_q_i == 32'd0);
  wire        jmp_x_eq_y = (x_q_i == y_q_i);
  wire        jmp_x_lt_y = (x_q_i <  y_q_i);
  wire [31:0] jmp_x_dec  = x_q_i - 32'd1;
  wire [31:0] jmp_y_dec  = y_q_i - 32'd1;

  wire [ABITS-1:0] dpc_tgt_w      = (f_op == OP_OUT) ? out_v_w[ABITS-1:0] : mov_v_w[ABITS-1:0];
  wire [ABITS-1:0] lp_skip_w      = pc_q_i + ABITS'(2) + ABITS'(f_arg[11:8]);
  wire [ABITS-1:0] ret_tgt_w      = (cdepth_q_i == 2'd2) ? cstack1_q_i : cstack0_q_i;
  wire [1:0]       depth_jmp_imm  = calc_jump_depth(f_arg[ABITS-1:0], depth_q_i, lstart0_q_i, lend0_q_i, lstart1_q_i, lend1_q_i);
  wire [1:0]       depth_jmp_ret  = calc_jump_depth(ret_tgt_w,        depth_q_i, lstart0_q_i, lend0_q_i, lstart1_q_i, lend1_q_i);
  wire [1:0]       depth_jmp_skip = calc_jump_depth(lp_skip_w,        depth_q_i, lstart0_q_i, lend0_q_i, lstart1_q_i, lend1_q_i);
  wire [1:0]       depth_jmp_dpc  = calc_jump_depth(dpc_tgt_w,        depth_q_i, lstart0_q_i, lend0_q_i, lstart1_q_i, lend1_q_i);

  always_comb begin
    logic       c8_in, c8_out, c8_adv, bop;
    logic [7:0] c8_byte;
    c8_in   = v2_en_i && (f_op == OP_IN)  && (f_arg[11:8] <= 4'd7) && crc_auto_in_i  && (n_pre == 6'd8);
    c8_out  = v2_en_i && (f_op == OP_OUT) && (f_arg[11:8] <= 4'd8) && crc_auto_out_i && (n_pre == 6'd8);
    c8_adv  = v2_en_i && (f_op == OP_ADV_IO) && (f_arg[11:10] == 2'b11) && (f_arg[9:8] == 2'd1);
    bop     = v2_en_i && (f_op == OP_CALL_BIT) && (f_arg[11:10] == 2'b10);
    c8_byte = c8_out ? (out_right_i ? osr_use_w[7:0] : osr_use_w[31:24]) : src_a_val[7:0];

    cop_req_o     = do_exec_i && (c8_in || c8_out || c8_adv || bop);
    cop_is_crc8_o = (c8_in || c8_out || c8_adv);
    cop_op_o      = cop_is_crc8_o ? crc_poly_sel_i : f_arg[4:2];
    cop_in_o      = cop_is_crc8_o ? crc_q_i : src_a_val;
    cop_aux_o     = c8_byte;
  end

  logic [ABITS-1:0] lstart_q [2];
  logic [ABITS-1:0] lend_q   [2];
  logic [11:0]      lcnt_q   [2];
  logic [ABITS-1:0] cstack_q [2];
  assign lstart_q[0] = lstart0_q_i;
  assign lstart_q[1] = lstart1_q_i;
  assign lend_q[0]   = lend0_q_i;
  assign lend_q[1]   = lend1_q_i;
  assign lcnt_q[0]   = lcnt0_q_i;
  assign lcnt_q[1]   = lcnt1_q_i;
  assign cstack_q[0] = cstack0_q_i;
  assign cstack_q[1] = cstack1_q_i;

  logic [ABITS-1:0] lstart_d [2];
  logic [ABITS-1:0] lend_d   [2];
  logic [11:0]      lcnt_d   [2];
  logic [ABITS-1:0] cstack_d [2];
  logic             rf_we_c;
  logic [RF_AW-1:0] rf_waddr_c;

  always_comb begin
    logic [31:0] v, a_v, b_v, alu_r, wv, isr_n, osr_n;
    logic [31:0] wv_pin, rev_a_v;
    logic [31:0] rot_in, rot_out, sh_mask, shl_masked, shr32_out;
    logic [5:0]  sh_amt;
    logic [4:0]  rot_amt;
    logic        do_rshift, in_rshift;
    logic [3:0]  ss_m4;
    logic [32:0] add_res;
    logic [5:0]  n, cnt_n, osrc_use, wn;
    logic [6:0]  sum7;
    logic        cond_t, stall, jump_v, pc_ovr, exec_set, illegal_hit, wait_ok;
    logic [ABITS-1:0] jump_t, ovr_t, lp_start, lp_end, lp_skip, nxt_pc;
    logic [23:0] exec_val;
    dst_e        dst;
    logic [4:0]  fidx;
    logic [2:0]  rsn;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] wmask, wval;
    logic [5:0]  wcount;
    logic [4:0]  wbase;
    logic [11:0] lcount;
    logic        lcount_zero;
    logic [2:0]  off3;
    logic        ss_en;
    logic [3:0]  ss_val;
    logic [31:0] ss_mask, ss_bits;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [1:0]  jump_kind;
    logic        nxt_n, cur_b, prv_b, eq_m;
    logic        crc_do1, crc_do8;
    logic        crc_in_bit;
    logic        wb_is_set;
    logic [4:0]  pin_idx5;
    logic        pin_cur_bit, pin_prv_bit;

    pc_d_o = pc_q_i;
    dly_d_o = dly_q_i;
    wb_data_o = 32'd0;
    x_we_o = 1'b0; y_we_o = 1'b0; z_we_o = 1'b0;
    isr_d_o = isr_q_i; osr_d_o = osr_q_i;
    isrc_d_o = isrc_q_i; osrc_d_o = osrc_q_i;
    lvl_d_o = lvl_q_i;
    oe_d_o  = oe_q_i;
    inj_valid_d_o = inj_valid_q_i;
    inj_instr_d_o = inj_instr_q_i;
    irqw_d_o      = irqw_q_i;
    illegal_set_o = 1'b0;
    loopovf_set_o = 1'b0;
    depth_d_o     = depth_q_i;
    for (int i = 0; i < 2; i++) begin
      lstart_d[i] = lstart_q[i]; lend_d[i] = lend_q[i]; lcnt_d[i] = lcnt_q[i];
      cstack_d[i] = cstack_q[i];
    end
    cdepth_d_o       = cdepth_q_i;
    crc_d_o          = crc_q_i;
    dmem_rd_pend_d_o = dmem_rd_pend_q_i;
    nrzi_tx_d_o      = nrzi_tx_q_i;
    nrzi_rx_d_o      = nrzi_rx_q_i;
    stall_d_o        = 1'b0;
    reason_d_o       = 3'd0;
    tx_pop_o         = 1'b0;
    rx_push_o        = 1'b0;
    irq_set_o        = '0;
    irq_clr_o        = '0;
    irq_tgl_o        = '0;
    ev_rxdrop_o      = 1'b0;
    ev_txunder_o     = 1'b0;
    rf_we_c          = 1'b0;
    rf_waddr_c       = '0;

    v = '0; a_v = src_a_val; b_v = b_v_w; alu_r = '0; wv = '0; wv_pin = '0;
    isr_n = isr_q_i; osr_n = osr_q_i;
    n = n_pre; cnt_n = '0; osrc_use = osrc_use_w; wn = '0; sum7 = '0;
    cond_t = 1'b0; stall = 1'b0; jump_v = 1'b0; pc_ovr = 1'b0; exec_set = 1'b0;
    illegal_hit = 1'b0; wait_ok = 1'b0;
    jump_t = '0; ovr_t = '0; lp_start = '0; lp_end = '0; lp_skip = '0; nxt_pc = '0;
    exec_val = '0; dst = D_NONE; fidx = '0; rsn = '0;
    wmask = '0; wval = '0; wcount = '0; wbase = '0; lcount = '0; lcount_zero = 1'b0; off3 = '0;
    ss_en = 1'b0; ss_val = '0; ss_mask = '0; ss_bits = '0; jump_kind = 2'd0;
    nxt_n = 1'b0; cur_b = 1'b0; prv_b = 1'b0; eq_m = 1'b0;
    crc_do1 = 1'b0; crc_do8 = 1'b0; crc_in_bit = 1'b0; wb_is_set = 1'b0;

    ss_m4   = 4'h0;
    add_res = add_res_w;
    rev_a_v = sm_rev32(a_v);

    if (f_op == OP_JMP) begin
      pin_idx5 = jmp_pin_i;
    end else if (((f_op == OP_WAIT) && (f_arg[10:9] == 2'd1)) ||
                 ((f_op == OP_ADV_IO) && f_arg[7])) begin
      pin_idx5 = 5'(in_base_i + f_arg[4:0]);
    end else begin
      pin_idx5 = f_arg[4:0];
    end
    pin_cur_bit = (int'(pin_idx5) < PIO_PINS) ? pin_in_p[pin_idx5[$clog2(PIO_PINS)-1:0]]     : 1'b0;
    pin_prv_bit = (int'(pin_idx5) < PIO_PINS) ? pin_prev_q_i[pin_idx5[$clog2(PIO_PINS)-1:0]] : 1'b0;

    if (f_op == OP_IN) begin
      v = src_a_val;
      if (v2_en_i && (f_arg[10:8] == 3'd0) && (n == 6'd1)) begin
        if ((line_mode_i == 2'd1) || (line_mode_i == 2'd3)) v = {31'd0, (inwin[0] == nrzi_rx_q_i)};
        else if (line_mode_i == 2'd2)                       v = {31'd0, inwin[1]};
      end
    end

    sh_amt     = ((f_op == OP_ALUR) || (f_op == OP_ALUI)) ? {1'b0, b_v[4:0]} : n;
    sh_mask    = mask_n(sh_amt);
    in_rshift  = (f_op == OP_IN) && in_right_i;
    do_rshift  = ((f_op == OP_ALUR) || (f_op == OP_ALUI)) && (f_arg[9:7] == 3'd6);
    rot_in     = in_rshift ? ((isr_q_i & ~sh_mask) | (v & sh_mask))
                           : (do_rshift ? rev_a_v : ((f_op == OP_IN) ? isr_q_i : a_v));
    rot_amt    = in_rshift ? (5'd0 - sh_amt[4:0]) : sh_amt[4:0];
    rot_out    = rol32(rot_in, rot_amt);
    shl_masked = rot_out & ~sh_mask;
    shr32_out  = sm_rev32(shl_masked);
    rx_data_o  = (f_op == OP_IN) ? (in_right_i ? rot_out : (shl_masked | (v & sh_mask))) : isr_q_i;

    if (do_exec_i) begin
      case (f_op)
        // ---------------------------------------------------------------- JMP
        OP_JMP: begin
          unique case (f_arg[11:8])
            4'd0:  cond_t = 1'b1;
            4'd1:  cond_t = jmp_x_z;
            4'd2:  cond_t = !jmp_x_z;
            4'd3:  cond_t = jmp_y_z;
            4'd4:  cond_t = !jmp_y_z;
            4'd5:  begin cond_t = !jmp_x_z; x_we_o = 1'b1; end
            4'd6:  begin cond_t = !jmp_y_z; y_we_o = 1'b1; end
            4'd7:  cond_t = jmp_x_eq_y;
            4'd8:  cond_t = !jmp_x_eq_y;
            4'd9:  cond_t = jmp_x_lt_y;
            4'd10: cond_t = pin_cur_bit;
            4'd11: cond_t = !pin_cur_bit;
            4'd12: cond_t = osr_empty;
            4'd13: cond_t = !osr_empty;
            4'd14: cond_t = isr_full;
            default: cond_t = rx_full_i;
          endcase
          if (cond_t) begin
            jump_v    = 1'b1;
            jump_kind = 2'd0;
            jump_t    = f_arg[ABITS-1:0];
          end
        end

        // ---------------------------------------------------------------- WAIT
        OP_WAIT: begin
          fidx = f_arg[4:0];
          off3 = (f_arg[8:7] == 2'd1) ? sm_id_i : (f_arg[8:7] == 2'd2) ? (sm_id_i + 3'd1) :
                 (f_arg[8:7] == 2'd3) ? (sm_id_i - 3'd1) : 3'd0;
          unique case (f_arg[10:9])
            2'd0,
            2'd1: wait_ok = (pin_cur_bit == f_arg[11]);
            2'd2: begin
              wait_ok = (irq_flags_i[3'(fidx[2:0] + off3)] == f_arg[11]);
              if (wait_ok && f_arg[11]) irq_clr_o[3'(fidx[2:0] + off3)] = 1'b1;
            end
            default: wait_ok = (x_q_i[fidx] == f_arg[11]);
          endcase
          if (!wait_ok) begin
            stall = 1'b1; rsn = 3'd1;
          end
        end

        // ---------------------------------------------------------------- IN
        OP_IN: begin
          illegal_hit = (f_arg[11:8] > 4'd7);
          if (!illegal_hit) begin
            isr_n = rx_data_o;
            sum7  = {1'b0, isrc_q_i} + {1'b0, n};
            cnt_n = (sum7 > 7'd32) ? 6'd32 : sum7[5:0];
            if (v2_en_i && crc_auto_in_i && (n == 6'd8)) begin
              crc_do8 = 1'b1;
            end
            if (autopush_i && (cnt_n >= push_thresh_i) && rx_full_i) begin
              stall = 1'b1; rsn = 3'd3;
            end else if (crc_do8 && !cop_gnt_i) begin
              stall = 1'b1; rsn = 3'd6;
            end else begin
              if (v2_en_i && (f_arg[10:8] == 3'd0) && (n == 6'd1)) begin
                if ((line_mode_i == 2'd1) || (line_mode_i == 2'd3)) nrzi_rx_d_o = inwin[0];
              end
              if (autopush_i && (cnt_n >= push_thresh_i)) begin
                rx_push_o = 1'b1;
                isr_d_o = '0; isrc_d_o = '0;
              end else begin
                isr_d_o = isr_n; isrc_d_o = cnt_n;
              end
              if (v2_en_i && crc_auto_in_i && (n == 6'd1)) begin
                crc_do1    = 1'b1;
                crc_in_bit = v[0];
              end
            end
          end
        end

        // ---------------------------------------------------------------- OUT
        OP_OUT: begin
          illegal_hit = (f_arg[11:8] > 4'd8);
          if (!illegal_hit) begin
            if (v2_en_i && crc_auto_out_i && (n == 6'd8)) begin
              crc_do8 = 1'b1;
            end
            if (autopull_i && osr_empty && tx_empty_i) begin
              stall = 1'b1; rsn = 3'd4;
            end else if (crc_do8 && !cop_gnt_i) begin
              stall = 1'b1; rsn = 3'd6;
            end else begin
              if (autopull_i && osr_empty) tx_pop_o = 1'b1;
              v        = out_v_w;
              osr_n    = out_osr_n;
              sum7     = {1'b0, osrc_use} + {1'b0, n};
              osr_d_o  = osr_n;
              osrc_d_o = (sum7 > 7'd32) ? 6'd32 : sum7[5:0];
              wv = v; wn = n;
              if (v2_en_i && crc_auto_out_i && (n == 6'd1)) begin
                crc_do1    = 1'b1;
                crc_in_bit = v[0];
              end
              if (v2_en_i && (f_arg[11:8] == 4'd0) && (n == 6'd1)) begin
                if (line_mode_i == 2'd1) begin
                  nxt_n       = v[0] ? nrzi_tx_q_i : ~nrzi_tx_q_i;
                  nrzi_tx_d_o = nxt_n;
                  wv          = {31'd0, nxt_n};
                end else if (line_mode_i == 2'd2) begin
                  wv = {30'd0, v[0], ~v[0]};
                  wn = 6'd2;
                end else if (line_mode_i == 2'd3) begin
                  nxt_n       = v[0] ? nrzi_tx_q_i : ~nrzi_tx_q_i;
                  nrzi_tx_d_o = nxt_n;
                  wv          = {30'd0, ~nxt_n, nxt_n};
                  wn          = 6'd2;
                end
              end
              wv_pin = wv;
              unique case (f_arg[11:8])
                4'd0: dst = D_PINS;
                4'd1: dst = D_X;
                4'd2: dst = D_Y;
                4'd3: dst = D_Z;
                4'd4: dst = D_NONE;
                4'd5: dst = D_PINDIRS;
                4'd6: dst = D_PC;
                4'd7: dst = D_ISR;
                default: dst = D_EXEC;
              endcase
            end
          end
        end

        // ---------------------------------------------------------------- PUSH / PULL
        OP_FIFO: begin
          if (!f_arg[11]) begin
            if (f_arg[10] && !isr_full) begin
            end else if (!rx_full_i) begin
              rx_push_o = 1'b1; isr_d_o = '0; isrc_d_o = '0;
            end else if (f_arg[9]) begin
              stall = 1'b1; rsn = 3'd3;
            end else begin
              isr_d_o = '0; isrc_d_o = '0; ev_rxdrop_o = 1'b1;
            end
          end else begin
            if (f_arg[10] && !osr_empty) begin
            end else if (!tx_empty_i) begin
              tx_pop_o = 1'b1; osr_d_o = tx_data_i; osrc_d_o = '0;
            end else if (f_arg[9]) begin
              stall = 1'b1; rsn = 3'd2;
            end else begin
              osr_d_o = x_q_i; osrc_d_o = '0; ev_txunder_o = 1'b1;
            end
          end
        end

        // ---------------------------------------------------------------- MOV
        OP_MOV: begin
          illegal_hit = (f_arg[3:0] > 4'd7) || (f_arg[11:8] > 4'd8);
          v = mov_v_w;
          wv = v; wv_pin = v; wn = 6'd32;
          if (!illegal_hit) begin
            unique case (f_arg[11:8])
              4'd0: dst = D_PINS;
              4'd1: dst = D_X;
              4'd2: dst = D_Y;
              4'd3: dst = D_Z;
              4'd4: dst = D_PINDIRS;
              4'd5: dst = D_PC;
              4'd6: dst = D_ISR;
              4'd7: dst = D_OSR;
              default: dst = D_EXEC;
            endcase
          end
        end

        // ---------------------------------------------------------------- ALUR / ALUI
        OP_ALUR, OP_ALUI: begin
          illegal_hit = (f_arg[11:10] == 2'd3);
          unique case (f_arg[9:7])
            3'd0, 3'd1: alu_r = add_res[31:0];
            3'd2:       alu_r = a_v & b_v;
            3'd3:       alu_r = a_v | b_v;
            3'd4:       alu_r = a_v ^ b_v;
            3'd5:       alu_r = shl_masked;
            3'd6:       alu_r = shr32_out;
            default:    alu_r = (f_op == OP_ALUR) ? {31'd0, !add_res[32]} : add_res[31:0];
          endcase
          wv = alu_r; wn = 6'd32;
          if (!illegal_hit) begin
            unique case (f_arg[11:10])
              2'd0: dst = D_X;
              2'd1: dst = D_Y;
              default: dst = D_Z;
            endcase
          end
        end

        // ---------------------------------------------------------------- SET
        OP_SET: begin
          wv     = {24'd0, f_arg[7:0]};
          wv_pin = wv;
          unique case (f_arg[11:8])
            4'd0: begin
              dst = D_SETPINS;
              if (v2_en_i && (line_mode_i == 2'd3)) begin
                if (f_arg[2]) begin
                  nxt_n       = ~nrzi_tx_q_i;
                  nrzi_tx_d_o = nxt_n;
                  nrzi_rx_d_o = ~nrzi_rx_q_i;
                  wv          = {30'd0, ~nxt_n, nxt_n};
                end else if (f_arg[1:0] == 2'b01) begin
                  nrzi_tx_d_o = 1'b1;
                  nrzi_rx_d_o = 1'b1;
                end else if (f_arg[1:0] == 2'b10) begin
                  nrzi_tx_d_o = 1'b0;
                  nrzi_rx_d_o = 1'b0;
                end
              end
              wv_pin = wv;
            end
            4'd1: dst = D_X;
            4'd2: dst = D_Y;
            4'd3: dst = D_Z;
            4'd4: dst = D_SETDIRS;
            default: illegal_hit = 1'b1;
          endcase
        end

        // ---------------------------------------------------------------- LOOP / LOOPR
        OP_LOOP, OP_LOOPR: begin
          if (src_inj || (f_op == OP_LOOPR && f_arg[7:6] == 2'd3)) begin
            illegal_hit = 1'b1;
          end else begin
            lp_start = wrap_next(pc_q_i, wrap_top_i, wrap_bottom_i);
            lp_end   = pc_q_i + ABITS'(1) + ABITS'(f_arg[11:8]);
            lp_skip  = lp_skip_w;
            if (f_op == OP_LOOP) begin
              lcount      = {4'd0, f_arg[7:0]};
              lcount_zero = (f_arg[7:0] == 8'd0);
            end else begin
              unique case (f_arg[7:6])
                2'd0:    begin lcount = x_q_i[11:0]; lcount_zero = jmp_x_z; end
                2'd1:    begin lcount = y_q_i[11:0]; lcount_zero = jmp_y_z; end
                default: begin lcount = z_q_i[11:0]; lcount_zero = jmp_z_z; end
              endcase
            end
            if (lcount_zero) begin
              jump_v = 1'b1; jump_kind = 2'd2; jump_t = lp_skip;
            end else if (depth_q_i == 2'd2) begin
              loopovf_set_o = 1'b1;
            end else begin
              lstart_d[depth_q_i[0]] = lp_start;
              lend_d[depth_q_i[0]]   = lp_end;
              lcnt_d[depth_q_i[0]]   = lcount;
              depth_d_o = depth_q_i + 2'd1;
              pc_ovr = 1'b1; ovr_t = lp_start;
            end
          end
        end

        // ---------------------------------------------------------------- IRQ
        OP_IRQ: begin
          off3 = (f_arg[9:8] == 2'd1) ? sm_id_i : (f_arg[9:8] == 2'd2) ? (sm_id_i + 3'd1) :
                 (f_arg[9:8] == 2'd3) ? (sm_id_i - 3'd1) : 3'd0;
          fidx = {2'd0, 3'(f_arg[2:0] + off3)};
          unique case (f_arg[11:10])
            2'd0: irq_set_o[fidx[2:0]] = 1'b1;
            2'd1: irq_clr_o[fidx[2:0]] = 1'b1;
            2'd2: begin
              if (!irqw_q_i) begin
                irq_set_o[fidx[2:0]] = 1'b1; irqw_d_o = 1'b1; stall = 1'b1; rsn = 3'd5;
              end else if (irq_flags_i[fidx[2:0]]) begin
                stall = 1'b1; rsn = 3'd5;
              end else begin
                irqw_d_o = 1'b0;
              end
            end
            default: irq_tgl_o[fidx[2:0]] = 1'b1;
          endcase
        end

        OP_NOP: ;

        // ---------------------------------------------------------------- v2: CALL / RET / BITOP
        OP_CALL_BIT: begin
          if (!v2_en_i) begin
            illegal_hit = 1'b1;
          end else begin
            unique case (f_arg[11:10])
              2'b00: begin
                if (cdepth_q_i == 2'd2) begin
                  illegal_hit = 1'b1;
                end else begin
                  cstack_d[cdepth_q_i[0]] = wrap_next(pc_q_i, wrap_top_i, wrap_bottom_i);
                  cdepth_d_o = cdepth_q_i + 2'd1;
                  jump_v     = 1'b1;
                  jump_kind  = 2'd0;
                  jump_t     = f_arg[ABITS-1:0];
                end
              end
              2'b01: begin
                if (cdepth_q_i == 2'd0) begin
                  illegal_hit = 1'b1;
                end else begin
                  cdepth_d_o = cdepth_q_i - 2'd1;
                  jump_v     = 1'b1;
                  jump_kind  = 2'd1;
                  jump_t     = ret_tgt_w;
                end
              end
              2'b10: begin
                if (!cop_gnt_i) begin
                  stall = 1'b1; rsn = 3'd6;
                end else begin
                  wv = cop_res_i; wn = 6'd32;
                  unique case (f_arg[9:8])
                    2'd0: dst = D_X;
                    2'd1: dst = D_Y;
                    2'd2: dst = D_Z;
                    default: dst = D_ISR;
                  endcase
                end
              end
              default: illegal_hit = 1'b1;
            endcase
          end
        end

        // ---------------------------------------------------------------- v2: RFGET / RFPUT / DMEM / XFER
        OP_MEM_XFER: begin
          if (!v2_en_i) begin
            illegal_hit = 1'b1;
          end else begin
            unique case (f_arg[11:10])
              2'b00: begin
                wv = rf_rdata_i; wv_pin = rf_rdata_i; wn = 6'd32;
                unique case (f_arg[9:7])
                  3'd0: dst = D_X;
                  3'd1: dst = D_Y;
                  3'd2: dst = D_Z;
                  3'd3: dst = D_ISR;
                  3'd4: dst = D_OSR;
                  3'd5: dst = D_PINS;
                  3'd6: dst = D_PINDIRS;
                  default: illegal_hit = 1'b1;
                endcase
              end
              2'b01: begin
                rf_waddr_c = f_arg[6] ? y_q_i[RF_AW-1:0] : f_arg[RF_AW-1:0];
                rf_we_c    = 1'b1;
              end
              2'b10: begin
                if (f_arg[9]) begin
                  if (!dmem_gnt_i) begin
                    stall = 1'b1; rsn = 3'd6;
                  end
                end else begin
                  if (!dmem_rd_pend_q_i) begin
                    stall = 1'b1; rsn = 3'd6;
                    if (dmem_gnt_i) dmem_rd_pend_d_o = 1'b1;
                  end else begin
                    dmem_rd_pend_d_o = 1'b0;
                    wv = dmem_rdata_i; wn = 6'd32;
                    unique case (f_arg[8:7])
                      2'd0: dst = D_X;
                      2'd1: dst = D_Y;
                      2'd2: dst = D_Z;
                      default: dst = D_ISR;
                    endcase
                  end
                end
              end
              default: begin
                if (!xfer_gnt_i && f_arg[2]) begin
                  stall = 1'b1; rsn = 3'd7;
                end
              end
            endcase
          end
        end

        // ---------------------------------------------------------------- v2: WAIT_EDGE / WAIT_MASK / TIMESTAMP / CRC
        OP_ADV_IO: begin
          if (!v2_en_i) begin
            illegal_hit = 1'b1;
          end else begin
            unique case (f_arg[11:10])
              2'b00: begin
                cur_b = pin_cur_bit;
                prv_b = pin_prv_bit;
                unique case (f_arg[9:8])
                  2'd1: wait_ok = (!prv_b && cur_b);
                  2'd2: wait_ok = (prv_b && !cur_b);
                  2'd3: wait_ok = (prv_b ^ cur_b);
                  default: begin illegal_hit = 1'b1; wait_ok = 1'b1; end
                endcase
                if (!wait_ok) begin
                  stall = 1'b1; rsn = 3'd1;
                end
              end
              2'b01: begin
                eq_m    = ((pin_in_m & y_q_i) == z_q_i);
                wait_ok = f_arg[9] ? !eq_m : eq_m;
                if (!wait_ok) begin
                  stall = 1'b1; rsn = 3'd1;
                end
              end
              2'b10: begin
                wv = cyc_i; wn = 6'd32;
                unique case (f_arg[9:8])
                  2'd0: dst = D_X;
                  2'd1: dst = D_Y;
                  2'd2: dst = D_Z;
                  default: dst = D_ISR;
                endcase
              end
              default: begin
                v = src_a_val;
                unique case (f_arg[9:8])
                  2'd0: begin
                    crc_d_o = crc_init_i;
                  end
                  2'd1: begin
                    crc_do8 = 1'b1;
                    if (!cop_gnt_i) begin
                      stall = 1'b1; rsn = 3'd6;
                    end
                  end
                  2'd2: begin crc_in_bit = v[0]; crc_do1 = 1'b1; end
                  default: begin
                    wv = crc_xored; wn = 6'd32;
                    unique case (f_arg[7:6])
                      2'd0: dst = D_X;
                      2'd1: dst = D_Y;
                      2'd2: dst = D_Z;
                      default: dst = D_ISR;
                    endcase
                  end
                endcase
              end
            endcase
          end
        end

        default: illegal_hit = 1'b1;
      endcase

      if (!stall) begin
        if (crc_do8)      crc_d_o = cop_res_i;
        else if (crc_do1) crc_d_o = crc_step1(crc_q_i, crc_in_bit, crc_poly_sel_i);
      end

      if (!stall) begin
        wb_is_set = (dst == D_SETPINS) || (dst == D_SETDIRS);
        wbase     = wb_is_set ? set_base_i : out_base_i;
        wcount    = wb_is_set ? {2'd0, set_count_i}
                              : ((f_op == OP_OUT) ? ((wn < out_count_i) ? wn : out_count_i) : out_count_i);
        wmask     = ((PIO_PINS <= 16) ? {16'd0, rol16(mask16_n(wcount), wbase[3:0])} : pin_rol(mask_n(wcount), wbase)) & PIN_VALID_MASK;
        wval      = ((PIO_PINS <= 16) ? {16'd0, rol16(wv_pin[15:0], wbase[3:0])}     : pin_rol(wv_pin, wbase))         & PIN_VALID_MASK;

        wb_data_o = (f_op == OP_JMP) ? ((f_arg[11:8] == 4'd6) ? jmp_y_dec : jmp_x_dec) : wv;

        unique case (dst)
          D_X: x_we_o = 1'b1;
          D_Y: y_we_o = 1'b1;
          D_Z: z_we_o = 1'b1;
          D_PINS, D_SETPINS: begin
            lvl_d_o = (lvl_q_i & ~wmask[PIO_PINS-1:0]) | (wval[PIO_PINS-1:0] & wmask[PIO_PINS-1:0]);
          end
          D_PINDIRS, D_SETDIRS: begin
            oe_d_o  = (oe_q_i  & ~wmask[PIO_PINS-1:0]) | (wval[PIO_PINS-1:0] & wmask[PIO_PINS-1:0]);
          end
          D_PC: begin
            jump_v = 1'b1; jump_kind = 2'd3; jump_t = dpc_tgt_w;
          end
          D_ISR: begin
            isr_d_o = wv; isrc_d_o = (f_op == OP_OUT) ? wn : 6'd0;
          end
          D_OSR: begin
            osr_d_o = wv; osrc_d_o = 6'd0;
          end
          D_EXEC: begin
            exec_set = 1'b1; exec_val = wv[23:0];
          end
          default: ;
        endcase
      end

      if (side_count_i != 3'd0) begin
        if (side_opt_i) begin
          ss_en  = f_ss[3];
          ss_val = {1'b0, f_ss[2:0]};
        end else begin
          ss_en  = 1'b1;
          ss_val = f_ss;
        end
        if (ss_en) begin
          unique case (side_count_i)
            3'd1:    ss_m4 = 4'b0001;
            3'd2:    ss_m4 = 4'b0011;
            3'd3:    ss_m4 = 4'b0111;
            default: ss_m4 = 4'b1111;
          endcase
          ss_mask = pin_rol({28'd0, ss_m4}, side_base_i);
          ss_bits = pin_rol({28'd0, (ss_val & ss_m4)}, side_base_i);
          if (side_pindir_i) oe_d_o  = (oe_d_o  & ~ss_mask[PIO_PINS-1:0]) | ss_bits[PIO_PINS-1:0];
          else               lvl_d_o = (lvl_d_o & ~ss_mask[PIO_PINS-1:0]) | ss_bits[PIO_PINS-1:0];
        end
      end

      illegal_set_o = illegal_hit;
      stall_d_o     = stall;
      reason_d_o    = stall ? rsn : 3'd0;

      if (!stall) begin
        dly_d_o = f_dly;
        if (src_inj) begin
          inj_valid_d_o = 1'b0;
          if (jump_v) begin
            pc_d_o = jump_t;
          end
        end else begin
          nxt_pc = wrap_next(pc_q_i, wrap_top_i, wrap_bottom_i);
          if (jump_v) begin
            pc_d_o = jump_t;
          end else if (pc_ovr) begin
            pc_d_o = ovr_t;
          end else begin
            pc_d_o = nxt_pc;
          end
        end
        if (exec_set) begin
          inj_valid_d_o = 1'b1;
          inj_instr_d_o = exec_val;
        end
      end

      if (!stall && !src_inj) begin
        if (jump_v) begin
          unique case (jump_kind)
            2'd0:    depth_d_o = depth_jmp_imm;
            2'd1:    depth_d_o = depth_jmp_ret;
            2'd2:    depth_d_o = depth_jmp_skip;
            default: depth_d_o = depth_jmp_dpc;
          endcase
        end else if (!pc_ovr && depth_q_i != 2'd0) begin
          if (pc_q_i == lend_q[top_i]) begin
            if (lcnt_q[top_i] != 12'd1) begin
              lcnt_d[top_i] = lcnt_q[top_i] - 12'd1;
              pc_d_o = lstart_q[top_i];
            end else begin
              depth_d_o = depth_q_i - 2'd1;
            end
          end
        end
      end
    end
  end

  assign lstart0_d_o = lstart_d[0];
  assign lstart1_d_o = lstart_d[1];
  assign lend0_d_o   = lend_d[0];
  assign lend1_d_o   = lend_d[1];
  assign lcnt0_d_o   = lcnt_d[0];
  assign lcnt1_d_o   = lcnt_d[1];
  assign cstack0_d_o = cstack_d[0];
  assign cstack1_d_o = cstack_d[1];
  assign rf_we_o     = do_exec_i && rf_we_c;
  assign rf_waddr_o  = rf_waddr_c;

  wire _unused_exec = &{1'b0, pin_in_i[31:0]};

endmodule : pio_sm_exec

/* verilator lint_on DECLFILENAME */
