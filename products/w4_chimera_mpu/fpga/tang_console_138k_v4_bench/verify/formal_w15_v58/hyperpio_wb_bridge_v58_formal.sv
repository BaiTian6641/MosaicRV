// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/formal_w15_v58/hyperpio_wb_bridge_v58_formal.sv
// Real-RTL SymbiYosys Formal Harness for `tang_hyperpio_wb_bridge.sv` +
// vendored HyperPIO v2.1 `pio_core.sv` (`rtl/periph/hyperpio/`).
//
// Proves on the REAL production RTL (unbounded k-induction + BMC + covers +
// 4 real-RTL negative-control mutants):
//   1. Wishbone B4 protocol safety & liveness:
//      - `wb_ack_o` and `wb_err_o` are mutually exclusive and only assert when
//        `wb_cyc_i` (and `wb_stb_i` under classic-WB master hold) is high and
//        an accepted transaction is in flight.
//      - Bounded `<= 2`-cycle response (1c CSR/IMEM/bridge/DMEM-wr, 2c DMEM-rd).
//      - Zero hang on aborted cycle (`!wb_cyc_i` returns to clean IDLE next cyc).
//   2. Reset X-clean output clamp (`uio_oe_o == 0`, `uio_out_o == 0`,
//      `uo_out_o == 0`, `pio_irq*_o == 0` during & immediately out of reset).
//   3. Hardware open-drain contention freedom:
//      `OPEN_DRAIN[p] => (uio_oe_o[p] & uio_out_o[p]) == 0 && uio_out_o[p] == 0`.
//   4. Sticky W1C IRQ safety (`BR_IRQ_STAT`): simultaneous hardware edge + W1C
//      clear ALWAYS preserves the new IRQ bit (zero lost edge).
// ============================================================================

`resetall
`default_nettype none

module hyperpio_wb_bridge_v58_formal (
  input  logic        clk_i,
  input  logic        rst_i,
  input  logic        wb_cyc_i,
  input  logic        wb_stb_i,
  input  logic        wb_we_i,
  input  logic [11:0] wb_adr_i,
  input  logic [63:0] wb_dat_i,
  input  logic [7:0]  wb_sel_i,
  input  logic [7:0]  ui_in_i,
  input  logic [7:0]  uio_in_i,
  input  logic [7:0]  ext_evt_i
);

  logic        wb_stall_w;
  logic        wb_ack_w;
  logic        wb_err_w;
  logic [63:0] wb_dat_w;
  logic [7:0]  uo_out_w;
  logic [7:0]  uio_out_w;
  logic [7:0]  uio_oe_w;
  logic [7:0]  ext_evt_o_w;
  logic        pio_irq_w;
  logic        pio_irq0_w;
  logic        pio_irq1_w;

  // Scaled IMEM/DMEM depth keeps state space tractable for unbounded k-induction
  // while preserving every CSR, open-drain, 2-cycle DMEM read, and W1C IRQ path.
  tang_hyperpio_wb_bridge #(
    .NUM_SM           (3),
    .PIO_PINS         (16),
    .IMEM_DEPTH       (8),
    .DMEM_WORDS       (8),
    .FIFO_DEPTH       (2),
    .IMEM_RD_EN       (1'b1),
    .CFG_SHADOW_RD_EN (1'b1)
  ) dut (
    .clk_i      (clk_i),
    .rst_i      (rst_i),
    .wb_cyc_i   (wb_cyc_i),
    .wb_stb_i   (wb_stb_i),
    .wb_we_i    (wb_we_i),
    .wb_adr_i   (wb_adr_i),
    .wb_dat_i   (wb_dat_i),
    .wb_sel_i   (wb_sel_i),
    .wb_stall_o (wb_stall_w),
    .wb_ack_o   (wb_ack_w),
    .wb_err_o   (wb_err_w),
    .wb_dat_o   (wb_dat_w),
    .ui_in_i    (ui_in_i),
    .uo_out_o   (uo_out_w),
    .uio_in_i   (uio_in_i),
    .uio_out_o  (uio_out_w),
    .uio_oe_o   (uio_oe_w),
    .ext_evt_i  (ext_evt_i),
    .ext_evt_o  (ext_evt_o_w),
    .pio_irq_o  (pio_irq_w),
    .pio_irq0_o (pio_irq0_w),
    .pio_irq1_o (pio_irq1_w)
  );

  // ---------------------------------------------------------------------------
  // 1. Minimal Standard Wishbone Master Assumptions (Non-Vacuous!)
  //    - Start from reset on cycle 0.
  //    - Wishbone B4 rule: `stb` is only asserted when `cyc` is asserted.
  //    - While a transaction is in flight (`f_inflight_q`) and master keeps
  //      `wb_cyc_i == 1`, classic WB master holds `wb_stb_i == 1` until `ack||err`;
  //      master is ALWAYS free to abort by dropping `wb_cyc_i <= 0` on ANY cycle!
  // ---------------------------------------------------------------------------
  reg f_past_valid = 1'b0;
  always @(posedge clk_i) f_past_valid <= 1'b1;

  // Auxiliary protocol observer tracking accepted in-flight transaction & wait cycles
  reg        f_inflight_q = 1'b0;
  reg [1:0]  f_wait_cnt_q = 2'd0;
  reg        f_aborted_q  = 1'b0;

  wire f_accept_c = !rst_i && wb_cyc_i && wb_stb_i && !wb_stall_w;
  wire f_rsp_c    = wb_ack_w || wb_err_w;

  always @(posedge clk_i) begin
    if (rst_i) begin
      f_inflight_q <= 1'b0;
      f_wait_cnt_q <= 2'd0;
      f_aborted_q  <= 1'b0;
    end else begin
      f_aborted_q <= (!wb_cyc_i && f_inflight_q);
      if (!wb_cyc_i) begin
        f_inflight_q <= 1'b0;
        f_wait_cnt_q <= 2'd0;
      end else if (f_rsp_c) begin
        f_inflight_q <= 1'b0;
        f_wait_cnt_q <= 2'd0;
      end else if (f_accept_c) begin
        f_inflight_q <= 1'b1;
        f_wait_cnt_q <= 2'd1;
      end else if (f_inflight_q) begin
        if (f_wait_cnt_q != 2'd3) f_wait_cnt_q <= f_wait_cnt_q + 2'd1;
      end
    end
  end

  always @(*) begin
    if (!f_past_valid) assume (rst_i);
    // Standard WB B4 invariant: stb implies cyc.
    // NOTE (P2-FORMAL-WB-PIPELINED-STB): We deliberately do NOT assume `wb_stb_i`
    // stays high while in flight, proving BOTH Classic WB (stb held) AND Pipelined
    // WB B4 (1-cycle stb launch pulse with cyc held, plus hostile spurious stb!).
    if (wb_stb_i) assume (wb_cyc_i);
  end

  // Inductive strengthening (k-induction bridge between observer FFs & DUT FFs):
  // Proved from reset in BMC and preserved across every inductive step.
`ifdef FORMAL_INDUCT_HELPER
  always @(posedge clk_i) begin
    if (f_past_valid) begin
      assert (f_inflight_q == (dut.dmem_wait_q || dut.wb_ack_q || dut.wb_err_q));
      assert (!(dut.dmem_wait_q && (dut.wb_ack_q || dut.wb_err_q)));
      assert (!(dut.wb_ack_q && dut.wb_err_q));
      assert (dut.core_rst_n_q == !dut.core_in_rst_q);
      if (dut.dmem_wait_q) begin
        assert (f_wait_cnt_q == 2'd1);
        assert (dut.u_pio_core.csr_dmem_rd_q == 1'b1);
      end else begin
        assert (dut.u_pio_core.csr_dmem_rd_q == 1'b0);
      end
      if (dut.wb_ack_q || dut.wb_err_q) begin
        assert (f_wait_cnt_q == 2'd1 || f_wait_cnt_q == 2'd2);
      end
      if (!f_inflight_q) begin
        assert (f_wait_cnt_q == 2'd0);
      end
    end
  end
`endif

  // ---------------------------------------------------------------------------
  // 2. Formal Safety & Liveness Assertions on Real `tang_hyperpio_wb_bridge`
  // ---------------------------------------------------------------------------
  always @(posedge clk_i) begin
    // A. Reset X-clean output clamp (combinational during reset + immediate post-reset)
    if (rst_i || dut.br_soft_rst_q || dut.core_in_rst_q) begin
      assert (uio_oe_w   == 8'h00);
      assert (uio_out_w  == 8'h00);
      assert (uo_out_w   == 8'h00);
      assert (ext_evt_o_w == 8'h00);
      assert (pio_irq0_w == 1'b0);
      assert (pio_irq1_w == 1'b0);
      assert (pio_irq_w  == 1'b0);
    end

    if (f_past_valid && $past(rst_i)) begin
      assert (uio_oe_w   == 8'h00);
      assert (uio_out_w  == 8'h00);
      assert (uo_out_w   == 8'h00);
      assert (wb_ack_w   == 1'b0);
      assert (wb_err_w   == 1'b0);
      assert (pio_irq_w  == 1'b0);
      // Glitch-free POR exit holds pio_core in reset for exactly 1 cycle
      assert (dut.core_in_rst_q == 1'b1);
    end

    if (f_past_valid && !rst_i) begin
      // Glitch-free reset FF releases strictly 1 cycle after rst_i/br_soft_rst_q deasserts
      if (!$past(rst_i) && !$past(dut.br_soft_rst_q)) begin
        assert (!dut.core_in_rst_q);
      end

      // B. Wishbone protocol safety & liveness (Classic + Pipelined WB B4!)
      assert (!(wb_ack_w && wb_err_w));
      if (wb_ack_w) begin
        assert (wb_cyc_i && f_inflight_q);
      end
      if (wb_err_w) begin
        assert (wb_cyc_i && f_inflight_q);
      end

      // Bounded <= 2-cycle response: wait counter NEVER reaches 3!
      assert (f_wait_cnt_q <= 2'd2);
      if (f_wait_cnt_q == 2'd2 && wb_cyc_i) begin
        assert (wb_ack_w || wb_err_w);
      end

      // Zero hang on aborted cycle: dropping wb_cyc_i returns to clean IDLE next cycle
      // (modulo the 1-cycle glitch-free POR/soft-reset exit hold on core_in_rst_q)
      if (!$past(rst_i) && !$past(wb_cyc_i)) begin
        assert (!wb_ack_w);
        assert (!wb_err_w);
        assert (!dut.dmem_wait_q);
        if (!$past(dut.br_soft_rst_q)) begin
          assert (!wb_stall_w);
        end
      end

      // C. Hardware open-drain contention freedom (`OPEN_DRAIN => (uio_oe & uio_out) == 0`)
      for (int p = 0; p < 8; p++) begin
        if (dut.core_pull_en_w[p] || dut.br_od_force_q) begin
          assert ((uio_oe_w[p] & uio_out_w[p]) == 1'b0);
          assert (uio_out_w[p] == 1'b0);
          if (uio_oe_w[p]) assert (dut.core_pio_o_w[p] == 1'b0);
        end
      end

      // D. Sticky W1C IRQ safety: zero lost IRQ edge on simultaneous set + W1C clear!
      if (!$past(rst_i) && !$past(dut.br_soft_rst_q)) begin
        for (int k = 0; k < 6; k++) begin
          if ($past(dut.irq_ev_c[k])) begin
            assert (dut.br_irq_stat_q[k] == 1'b1);
          end else if ($past(dut.w1c_clr_c[k])) begin
            assert (dut.br_irq_stat_q[k] == 1'b0);
          end else begin
            assert (dut.br_irq_stat_q[k] == $past(dut.br_irq_stat_q[k]));
          end
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 3. Non-Vacuity Reachability Covers
  // ---------------------------------------------------------------------------
`ifdef FORMAL_COVER
  always @(posedge clk_i) begin
    if (f_past_valid && !rst_i) begin
      // Cover 1: 1-cycle bridge ID read ACK
      cover (wb_ack_w && (wb_dat_w[31:0] == 32'h4850_5742));
      // Cover 2: 2-cycle DMEM read completion (`f_wait_cnt_q == 2 && wb_ack_w`)
      cover (wb_ack_w && (f_wait_cnt_q == 2'd2));
      // Cover 3: Aborted 2-cycle DMEM read followed by clean IDLE recovery
      cover (f_aborted_q && !wb_stall_w && !dut.dmem_wait_q);
      // Cover 4: Open-drain actively pulling a pin LOW (`uio_oe != 0 && uio_out == 0`)
      cover (dut.br_od_force_q && (uio_oe_w != 8'h00) && (uio_out_w == 8'h00));
      // Cover 5: Simultaneous hardware IRQ event + W1C clear -> sticky bit stays 1!
      cover (!$past(rst_i) && !$past(dut.br_soft_rst_q) &&
             (|($past(dut.irq_ev_c) & $past(dut.w1c_clr_c))) &&
             (|(dut.br_irq_stat_q & $past(dut.irq_ev_c) & $past(dut.w1c_clr_c))));
      // Cover 6: Both PLIC IRQ outputs reachable
      cover (pio_irq0_w);
      cover (pio_irq1_w);
    end
  end
`endif

endmodule : hyperpio_wb_bridge_v58_formal

`default_nettype wire
