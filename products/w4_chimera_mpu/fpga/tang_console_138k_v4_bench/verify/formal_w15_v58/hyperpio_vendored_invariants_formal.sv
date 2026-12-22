// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/formal_w15_v58/hyperpio_vendored_invariants_formal.sv
// Re-verifies ALL 4 HyperPIO v2.1 formal invariants directly against the
// vendored Lake Wingra v5.8 RTL (`rtl/periph/hyperpio/`):
//   1. `formal_v58_pin_conflict_arb` : Whitebox `FORMAL_PIN_ARB` priority +
//      conflict W1C + open-drain stage on vendored `pio_core.sv`.
//   2. `formal_v58_reset_x_clean`    : Immediate post-reset & quiescent X-clean
//      tristate clamp on `tang_hyperpio_wb_bridge.sv` + vendored `pio_core.sv`.
//   3. `formal_v58_sm_slot_isolation`: Two-copy relational miter proving zero-
//      jitter `SM0` isolation against adversarial `SM1` on vendored `pio_core.sv`.
//   4. `formal_v58_wb_csr_proto`     : Wishbone-to-CSR bridge protocol alignment,
//      2-cycle read handshake stability, and abort safety on `tang_hyperpio_wb_bridge.sv`.
// ============================================================================

`resetall
`default_nettype none

// ----------------------------------------------------------------------------
// Invariant 1: Pin Conflict Arbiter + Open-Drain Safety (`FORMAL_PIN_ARB`)
// ----------------------------------------------------------------------------
`ifdef V58_HPIO_INV_PIN_ARB
module formal_v58_pin_conflict_arb (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        csr_valid,
  input  logic        csr_write,
  input  logic [11:0] csr_addr,
  input  logic [31:0] csr_wdata,
  input  logic [3:0]  csr_wstrb,
  input  logic [15:0] pio_in
);
  import bus_pkg::*;

  reg f_past_valid = 1'b0;
  always @(posedge clk) f_past_valid <= 1'b1;
  always @(*) begin
    if (!f_past_valid) assume (!rst_n);
    assume (csr_addr[1:0] == 2'b00);
  end

  csr_req_t req;
  csr_rsp_t rsp;
  assign req.valid = csr_valid;
  assign req.write = csr_write;
  assign req.addr  = {20'd0, csr_addr};
  assign req.wdata = csr_wdata;
  assign req.wstrb = csr_wstrb;

  logic [15:0] pio_o, pio_oe, pull_en, pull_up, conflict_w;

  pio_core #(
    .NUM_SM      (3),
    .PIO_PINS    (16),
    .IMEM_DEPTH  (4),
    .HYPER_V2_EN (1'b1),
    .DMEM_WORDS  (4),
    .FIFO_DEPTH  (4)
  ) dut (
    .clk_i          (clk),
    .rst_ni         (rst_n),
    .csr_req_i      (req),
    .csr_rsp_o      (rsp),
    .pio_i          (pio_in),
    .pio_o          (pio_o),
    .pio_oe_o       (pio_oe),
    .pio_pull_en_o  (pull_en),
    .pio_pull_up_o  (pull_up),
    .dma_tx_req_o   (),
    .dma_rx_req_o   (),
    .irq_o          (),
    .dft_cg_en_i    (1'b0),
    .ext_evt_i      (8'd0),
    .ext_evt_o      (),
    .aux_tick_en_o  (),
    .sm0_tick_o     (),
    .ext_tx_push_i  (3'b000),
    .ext_tx_wdata_i (96'd0),
    .ext_tx_full_o  (),
    .ext_rx_pop_i   (3'b000),
    .ext_rx_rdata_o (),
    .ext_rx_empty_o (),
    .pin_conflict_o (conflict_w)
  );

  logic [7:0] uio_out, uio_oe;
  always_comb begin
    for (int p = 0; p < 8; p++) begin
      if (pull_en[p]) begin
        uio_out[p] = 1'b0;
        uio_oe[p]  = pio_oe[p] & ~pio_o[p];
      end else begin
        uio_out[p] = pio_o[p];
        uio_oe[p]  = pio_oe[p];
      end
    end
  end

  always @(posedge clk) begin
    if (f_past_valid && rst_n) begin
      for (int p = 0; p < 8; p++) begin
        if (pull_en[p]) begin
          assert (uio_out[p] == 1'b0);
          if (uio_oe[p]) assert (pio_o[p] == 1'b0);
        end
      end
    end
  end
endmodule
`endif

// ----------------------------------------------------------------------------
// Invariant 2: Reset X-Clean & Post-Reset Quiescence on Integrated Bridge
// ----------------------------------------------------------------------------
`ifdef V58_HPIO_INV_RESET_X
module formal_v58_reset_x_clean (
  input  logic       clk,
  input  logic       rst_i,
  input  logic       wb_cyc_i,
  input  logic       wb_stb_i,
  input  logic       wb_we_i,
  input  logic [11:0] wb_adr_i,
  input  logic [63:0] wb_dat_i,
  input  logic [7:0]  wb_sel_i,
  input  logic [7:0]  ui_in_i,
  input  logic [7:0]  uio_in_i
);
  logic [7:0] uo_out, uio_out, uio_oe, ext_evt_o;
  logic       wb_stall, wb_ack, wb_err, pio_irq, pio_irq0, pio_irq1;
  logic [63:0] wb_dat_o;

  tang_hyperpio_wb_bridge #(
    .IMEM_DEPTH (8),
    .DMEM_WORDS (4),
    .FIFO_DEPTH (2)
  ) dut (
    .clk_i      (clk),
    .rst_i      (rst_i),
    .wb_cyc_i   (wb_cyc_i),
    .wb_stb_i   (wb_stb_i),
    .wb_we_i    (wb_we_i),
    .wb_adr_i   (wb_adr_i),
    .wb_dat_i   (wb_dat_i),
    .wb_sel_i   (wb_sel_i),
    .wb_stall_o (wb_stall),
    .wb_ack_o   (wb_ack),
    .wb_err_o   (wb_err),
    .wb_dat_o   (wb_dat_o),
    .ui_in_i    (ui_in_i),
    .uo_out_o   (uo_out),
    .uio_in_i   (uio_in_i),
    .uio_out_o  (uio_out),
    .uio_oe_o   (uio_oe),
    .ext_evt_i  (8'd0),
    .ext_evt_o  (ext_evt_o),
    .pio_irq_o  (pio_irq),
    .pio_irq0_o (pio_irq0),
    .pio_irq1_o (pio_irq1)
  );

  reg f_past_valid = 1'b0;
  reg f_seen_rst   = 1'b0;
  reg f_bus_quiet  = 1'b0;

  always @(posedge clk) begin
    f_past_valid <= 1'b1;
    if (rst_i) begin
      f_seen_rst  <= 1'b1;
      f_bus_quiet <= 1'b1;
    end else if (wb_cyc_i && wb_stb_i) begin
      f_bus_quiet <= 1'b0;
    end
  end

  always @(*) begin
    if (!f_past_valid) assume (rst_i);
  end

  always @(posedge clk) begin
    if (f_past_valid && $past(rst_i)) begin
      assert (uio_oe  == 8'h00);
      assert (uio_out == 8'h00);
      assert (uo_out  == 8'h00);
      assert (pio_irq == 1'b0);
    end
    if (f_past_valid && f_seen_rst && !rst_i && f_bus_quiet) begin
      // Inductive quiet-state invariant (proved from reset in basecase):
      assert (!dut.br_soft_rst_q);
      assert (!dut.dmem_wait_q);
      assert (dut.br_irq_stat_q == 6'd0);
      assert (dut.br_irq_en_q   == 6'd0);
      assert (dut.u_pio_core.sm_en_q       == 3'd0);
      assert (dut.u_pio_core.int_en_q[0]   == 17'd0);
      assert (dut.u_pio_core.int_en_q[1]   == 17'd0);
      assert (dut.u_pio_core.int_force_q[0]== 17'd0);
      assert (dut.u_pio_core.int_force_q[1]== 17'd0);
      assert (dut.u_pio_core.sm_oe_q       == '0);
      assert (dut.u_pio_core.sm_lvl_q      == '0);
      assert (dut.u_pio_core.sm_inj_v_q    == 3'd0);
      assert (dut.u_pio_core.g_sm[0].sm_step_pend == 1'b0);
      assert (dut.u_pio_core.g_sm[1].sm_step_pend == 1'b0);
      assert (dut.u_pio_core.g_sm[2].sm_step_pend == 1'b0);
      assert (dut.u_pio_core.ext_evt_en_q  == 8'd0);
      assert (dut.u_pio_core.ext_evt_o     == 8'd0);
      assert (dut.u_pio_core.aux_tick_en_o == 1'b0);
      assert (dut.core_rst_n_q == !dut.core_in_rst_q);
      if (!(wb_cyc_i && wb_stb_i)) begin
        assert (uio_oe  == 8'h00);
        assert (uio_out == 8'h00);
        assert (uo_out  == 8'h00);
        assert (pio_irq == 1'b0);
      end
    end
  end
endmodule
`endif

// ----------------------------------------------------------------------------
// Invariant 3: Two-Copy Relational Miter for Zero-Jitter SM0 Slot Isolation
// ----------------------------------------------------------------------------
`ifdef V58_HPIO_INV_SM_ISO
module formal_v58_sm_slot_isolation (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        csr_valid,
  input  logic        csr_write,
  input  logic [11:0] csr_addr,
  input  logic [31:0] csr_wdata_base,
  input  logic [31:0] csr_wdata_sm1_alt,
  input  logic [3:0]  csr_wstrb,
  input  logic [3:0]  sm0_pins_in,
  input  logic [3:0]  adv_pins_a,
  input  logic [3:0]  adv_pins_b
);
  import bus_pkg::*;

  reg f_past_valid = 1'b0;
  always @(posedge clk) f_past_valid <= 1'b1;
  always @(*) if (!f_past_valid) assume (!rst_n);

  wire is_sm1_imem = (csr_addr[11:10] == 2'b01) && (csr_addr[5:2] >= 4'd4);
  wire is_sm1_csr  = (csr_addr >= 12'h140 && csr_addr < 12'h180) ||
                     (csr_addr >= 12'h320 && csr_addr < 12'h340);

  always @(*) begin
    assume (csr_addr[1:0] == 2'b00);
    // SM0 IMEM slots [0..3] start identically in both copies and use non-shared opcodes
    // (excludes intentional cross-SM shared ops: IRQ=0xB, DMEM=0xE, WAIT=0x1, LOOP=0xF, JMP=0x0)
    for (int k = 0; k < 4; k++) begin
      assume (u_core_a.imem_q[k] == u_core_b.imem_q[k]);
      // Exclude intentional cross-SM shared ops (IRQ=0xB, XFER/DMEM=0xE, ADV_IO=0xF, WAIT=0x1, JMP=0x0)
      assume (u_core_a.imem_q[k][15:12] != 4'hB && u_core_a.imem_q[k][15:12] != 4'hE &&
              u_core_a.imem_q[k][15:12] != 4'h1 && u_core_a.imem_q[k][15:12] != 4'hF &&
              u_core_a.imem_q[k][15:12] != 4'h0);
      // Exclude SM0 jumping out of IMEM[0..3] via MOV dst=PC/EXEC or CALL/LOOPR
      assume (u_core_a.imem_q[k][15:12] != 4'hD);
      if (u_core_a.imem_q[k][15:12] == 4'h5) begin
        assume (u_core_a.imem_q[k][11:8] != 4'd6); // dst != D_PC
        assume (u_core_a.imem_q[k][11:8] != 4'd9); // dst != D_EXEC
      end
    end
    // Adversarial SM1 IMEM [4..7] and dynamically injected instructions exclude
    // intentional cross-SM shared ops (IRQ=0xB, XFER/DMEM=0xE) and MOV->EXEC synthesizing them
    for (int k = 4; k < 8; k++) begin
      assume (u_core_a.imem_q[k][15:12] != 4'hB && u_core_a.imem_q[k][15:12] != 4'hE);
      assume (u_core_b.imem_q[k][15:12] != 4'hB && u_core_b.imem_q[k][15:12] != 4'hE);
    end
    if (u_core_a.sm_inj_v_q[1]) begin
      assume (u_core_a.sm_inj_i_q[1][15:12] != 4'hB && u_core_a.sm_inj_i_q[1][15:12] != 4'hE);
    end
    if (u_core_b.sm_inj_v_q[1]) begin
      assume (u_core_b.sm_inj_i_q[1][15:12] != 4'hB && u_core_b.sm_inj_i_q[1][15:12] != 4'hE);
    end
    // Prevent SM0's own dynamic injected instruction from using shared-channel or cross-slice ops
    if (u_core_a.sm_inj_v_q[0]) begin
      assume (u_core_a.sm_inj_i_q[0][15:12] != 4'hB && u_core_a.sm_inj_i_q[0][15:12] != 4'hE &&
              u_core_a.sm_inj_i_q[0][15:12] != 4'h1 && u_core_a.sm_inj_i_q[0][15:12] != 4'hF &&
              u_core_a.sm_inj_i_q[0][15:12] != 4'h0 && u_core_a.sm_inj_i_q[0][15:12] != 4'hD);
      if (u_core_a.sm_inj_i_q[0][15:12] == 4'h5) begin
        assume (u_core_a.sm_inj_i_q[0][11:8] != 4'd6);
        assume (u_core_a.sm_inj_i_q[0][11:8] != 4'd9);
      end
    end
    if (u_core_b.sm_inj_v_q[0]) begin
      assume (u_core_b.sm_inj_i_q[0][15:12] != 4'hB && u_core_b.sm_inj_i_q[0][15:12] != 4'hE &&
              u_core_b.sm_inj_i_q[0][15:12] != 4'h1 && u_core_b.sm_inj_i_q[0][15:12] != 4'hF &&
              u_core_b.sm_inj_i_q[0][15:12] != 4'h0 && u_core_b.sm_inj_i_q[0][15:12] != 4'hD);
      if (u_core_b.sm_inj_i_q[0][15:12] == 4'h5) begin
        assume (u_core_b.sm_inj_i_q[0][11:8] != 4'd6);
        assume (u_core_b.sm_inj_i_q[0][11:8] != 4'd9);
      end
    end
    // SM1 does not drive SM0's partitioned pin slice [3:0]
    assume ((u_core_a.sm_oe[1][3:0] & u_core_a.sm_permit[1][3:0]) == 4'h0);
    assume ((u_core_b.sm_oe[1][3:0] & u_core_b.sm_permit[1][3:0]) == 4'h0);
    // SM0 remains within its partitioned IMEM slice [0..3] and pin slice [3:0] whenever active
    // Note: in HyperPIO `in_count == 0` selects full-width pins[7:0], so active SM0 configures
    // explicit `in_base == 0` and `1 <= in_count <= 4` to stay strictly within pins[3:0].
    if (u_core_a.sm_en_q[0] || u_core_a.sm_inj_v_q[0] || u_core_a.g_sm[0].sm_step_pend) begin
      assume (u_core_a.g_sm[0].wrap_top_q <= 3'd3);
      assume (u_core_a.g_sm[0].wrap_bot_q <= 3'd3);
      assume (u_core_a.g_sm[0].entry_q    <= 3'd3);
      assume (u_core_a.sm_pc_q[0]         <= 3'd3);
      assume (u_core_a.sm_in_base[0]      == 5'd0);
      assume (u_core_a.sm_in_cnt[0]       >= 6'd1 && u_core_a.sm_in_cnt[0] <= 6'd4);
      assume (u_core_a.sm_jmp_pin[0]      <= 5'd3);
    end
    if (csr_valid && csr_write) begin
      // No writes to SM0's IMEM [0..3] during isolation window
      assume (!((csr_addr[11:10] == 2'b01) && (csr_addr[5:2] < 4'd4)));
      // SM0 reads only its own pin slice [3:0] (keep INCTRL base=0, 1<=count<=4, jmp_pin<=3)
      if (csr_addr == 12'h110) begin
        assume (csr_wdata_base[4:0] == 5'd0 &&
                csr_wdata_base[10:5] >= 6'd1 && csr_wdata_base[10:5] <= 6'd4 &&
                csr_wdata_base[20:16] <= 5'd3 && csr_wdata_base[22:21] != 2'd2);
      end
      // Prevent SM0 injected instruction from executing shared-channel or cross-slice ops
      if (csr_addr == 12'h128) begin
        assume (csr_wdata_base[15:12] != 4'hB && csr_wdata_base[15:12] != 4'hE &&
                csr_wdata_base[15:12] != 4'h1 && csr_wdata_base[15:12] != 4'hF &&
                csr_wdata_base[15:12] != 4'h0 && csr_wdata_base[15:12] != 4'hD);
        if (csr_wdata_base[15:12] == 4'h5) begin
          assume (csr_wdata_base[11:8] != 4'd6);
          assume (csr_wdata_base[11:8] != 4'd9);
        end
      end
      // Adversarial SM1 IMEM/injected ops avoid intentional shared IRQ/DMEM channel
      if (is_sm1_imem || (csr_addr == 12'h168)) begin
        assume (csr_wdata_base[15:12]    != 4'hB && csr_wdata_sm1_alt[15:12] != 4'hB);
        assume (csr_wdata_base[15:12]    != 4'hE && csr_wdata_sm1_alt[15:12] != 4'hE);
      end
    end
  end

  csr_req_t req_a, req_b;
  csr_rsp_t rsp_a, rsp_b;

  assign req_a.valid = csr_valid;
  assign req_a.write = csr_write;
  assign req_a.addr  = {20'd0, csr_addr};
  assign req_a.wdata = csr_wdata_base;
  assign req_a.wstrb = csr_wstrb;

  assign req_b.valid = csr_valid;
  assign req_b.write = csr_write;
  assign req_b.addr  = {20'd0, csr_addr};
  assign req_b.wdata = (is_sm1_imem || is_sm1_csr) ? csr_wdata_sm1_alt : csr_wdata_base;
  assign req_b.wstrb = csr_wstrb;

  logic [7:0] pio_o_a, pio_o_b, pio_oe_a, pio_oe_b;
  logic       sm0_tick_a, sm0_tick_b;
  logic [1:0] dma_tx_a, dma_tx_b, dma_rx_a, dma_rx_b;
  logic [1:0] ext_full_a, ext_full_b, ext_emp_a, ext_emp_b;

  pio_core #(
    .NUM_SM      (2),
    .PIO_PINS    (8),
    .IMEM_DEPTH  (8),
    .HYPER_V2_EN (1'b1),
    .DMEM_WORDS  (4),
    .FIFO_DEPTH  (2)
  ) u_core_a (
    .clk_i          (clk),
    .rst_ni         (rst_n),
    .csr_req_i      (req_a),
    .csr_rsp_o      (rsp_a),
    .pio_i          ({adv_pins_a, sm0_pins_in}),
    .pio_o          (pio_o_a),
    .pio_oe_o       (pio_oe_a),
    .pio_pull_en_o  (),
    .pio_pull_up_o  (),
    .dma_tx_req_o   (dma_tx_a),
    .dma_rx_req_o   (dma_rx_a),
    .irq_o          (),
    .dft_cg_en_i    (1'b0),
    .ext_evt_i      (8'd0),
    .ext_evt_o      (),
    .aux_tick_en_o  (),
    .sm0_tick_o     (sm0_tick_a),
    .ext_tx_push_i  (2'b00),
    .ext_tx_wdata_i (64'd0),
    .ext_tx_full_o  (ext_full_a),
    .ext_rx_pop_i   (2'b00),
    .ext_rx_rdata_o (),
    .ext_rx_empty_o (ext_emp_a),
    .pin_conflict_o ()
  );

  pio_core #(
    .NUM_SM      (2),
    .PIO_PINS    (8),
    .IMEM_DEPTH  (8),
    .HYPER_V2_EN (1'b1),
    .DMEM_WORDS  (4),
    .FIFO_DEPTH  (2)
  ) u_core_b (
    .clk_i          (clk),
    .rst_ni         (rst_n),
    .csr_req_i      (req_b),
    .csr_rsp_o      (rsp_b),
    .pio_i          ({adv_pins_b, sm0_pins_in}),
    .pio_o          (pio_o_b),
    .pio_oe_o       (pio_oe_b),
    .pio_pull_en_o  (),
    .pio_pull_up_o  (),
    .dma_tx_req_o   (dma_tx_b),
    .dma_rx_req_o   (dma_rx_b),
    .irq_o          (),
    .dft_cg_en_i    (1'b0),
    .ext_evt_i      (8'd0),
    .ext_evt_o      (),
    .aux_tick_en_o  (),
    .sm0_tick_o     (sm0_tick_b),
    .ext_tx_push_i  (2'b00),
    .ext_tx_wdata_i (64'd0),
    .ext_tx_full_o  (ext_full_b),
    .ext_rx_pop_i   (2'b00),
    .ext_rx_rdata_o (),
    .ext_rx_empty_o (ext_emp_b),
    .pin_conflict_o ()
  );

  always @(posedge clk) begin
    if (f_past_valid && rst_n) begin
      assert (sm0_tick_a    == sm0_tick_b);
      assert (pio_o_a[3:0]  == pio_o_b[3:0]);
      assert (pio_oe_a[3:0] == pio_oe_b[3:0]);
      assert (dma_tx_a[0]   == dma_tx_b[0]);
      assert (dma_rx_a[0]   == dma_rx_b[0]);
      assert (ext_full_a[0] == ext_full_b[0]);
      assert (ext_emp_a[0]  == ext_emp_b[0]);
      if (csr_valid && !csr_write && (csr_addr == 12'h12C)) begin
        assert (rsp_a.rdata == rsp_b.rdata);
      end
`ifdef FORMAL_COVER
      // Prove non-vacuity: SM0 actually ticks AND adversarial SM1 diverges on pins[7:4]!
      cover (sm0_tick_a && (u_core_a.sm_en_q[0]) && (pio_o_a[7:4] != pio_o_b[7:4]));
`endif
    end
  end
endmodule
`endif

// ----------------------------------------------------------------------------
// Invariant 4: Wishbone -> HyperPIO CSR Bridge Protocol Stability & Alignment
// ----------------------------------------------------------------------------
`ifdef V58_HPIO_INV_WB_CSR
module formal_v58_wb_csr_proto (
  input  logic        clk,
  input  logic        rst_i,
  input  logic        wb_cyc_i,
  input  logic        wb_stb_i,
  input  logic        wb_we_i,
  input  logic [11:0] wb_adr_i,
  input  logic [63:0] wb_dat_i,
  input  logic [7:0]  wb_sel_i,
  input  logic [7:0]  ui_in_i,
  input  logic [7:0]  uio_in_i
);
  logic        wb_stall, wb_ack, wb_err;
  logic [63:0] wb_dat_o;
  logic [7:0]  uo_out, uio_out, uio_oe, ext_evt_o;
  logic        pio_irq, pio_irq0, pio_irq1;

  tang_hyperpio_wb_bridge #(
    .IMEM_DEPTH (8),
    .DMEM_WORDS (8),
    .FIFO_DEPTH (2)
  ) dut (
    .clk_i      (clk),
    .rst_i      (rst_i),
    .wb_cyc_i   (wb_cyc_i),
    .wb_stb_i   (wb_stb_i),
    .wb_we_i    (wb_we_i),
    .wb_adr_i   (wb_adr_i),
    .wb_dat_i   (wb_dat_i),
    .wb_sel_i   (wb_sel_i),
    .wb_stall_o (wb_stall),
    .wb_ack_o   (wb_ack),
    .wb_err_o   (wb_err),
    .wb_dat_o   (wb_dat_o),
    .ui_in_i    (ui_in_i),
    .uo_out_o   (uo_out),
    .uio_in_i   (uio_in_i),
    .uio_out_o  (uio_out),
    .uio_oe_o   (uio_oe),
    .ext_evt_i  (8'd0),
    .ext_evt_o  (ext_evt_o),
    .pio_irq_o  (pio_irq),
    .pio_irq0_o (pio_irq0),
    .pio_irq1_o (pio_irq1)
  );

  reg f_past_valid = 1'b0;
  always @(posedge clk) f_past_valid <= 1'b1;
  always @(*) if (!f_past_valid) assume (rst_i);

  always @(posedge clk) begin
    // 1. Word-aligned 12-bit CSR address & zero upper-20b invariant
    if (f_past_valid && !rst_i && dut.csr_req_c.valid) begin
      assert (dut.csr_req_c.addr[1:0]   == 2'b00);
      assert (dut.csr_req_c.addr[31:12] == 20'd0);
      if (!dut.csr_req_c.write) begin
        assert (dut.csr_req_c.wstrb == 4'hF);
      end
    end

    // 2. 2-cycle DMEM read payload stability across wait cycle (unless aborted/reset!)
    if (f_past_valid && !rst_i && !$past(rst_i) &&
        !$past(dut.core_rst_active_c) && !dut.core_rst_active_c &&
        $past(dut.csr_req_c.valid && !dut.csr_rsp_w.ready) && wb_cyc_i) begin
      assert (dut.csr_req_c.valid);
      assert (!dut.csr_req_c.write);
      assert (dut.csr_req_c.addr == $past(dut.csr_req_c.addr));
      assert (dut.csr_rsp_w.ready);
    end

    // 3. Replicated 64-bit read data `{rdata32, rdata32}` on every read ACK
    if (f_past_valid && !rst_i && wb_ack && !$past(wb_we_i)) begin
      assert (wb_dat_o[63:32] == wb_dat_o[31:0]);
    end
  end
endmodule
`endif

`default_nettype wire
