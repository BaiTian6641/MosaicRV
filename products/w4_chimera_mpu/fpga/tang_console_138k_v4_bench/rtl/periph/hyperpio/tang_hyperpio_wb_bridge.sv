// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_hyperpio_wb_bridge.sv -- Native Wishbone B4 MMIO Slave Bridge for
// HyperPIO v2.1 (`pio_core.sv`) in Lake Wingra v5.8 SoC (`0x1006_0000`).
//
// Features:
//   * Direct zero-SPI-latency bridge to `pio_core` internal CSR bus (`0x000..0xBFC`)
//     with 1-cycle response for all CSRs/IMEM/DMEM-writes and 2-cycle response
//     for synchronous DMEM reads (`<= 2` cycles bounded, abort-safe on `!wb_cyc_i`).
//   * Supports both 32-bit (`lw`/`sw` on lower or upper 64-bit lane via `wb_sel_i`
//     and `wb_adr_i[2]`) and 64-bit Wishbone transactions (`wb_dat_o` replicates
//     `{rdata32, rdata32}`).
//   * Bridge Control & Sticky W1C IRQ Space (`0xF00..0xF14`):
//       +0xF00 BR_ID           (RO): 32'h4850_5742 ("HPWB")
//       +0xF04 BR_CTRL         (RW): [0]=soft_rst (rst 0), [1]=od_force_all (rst 0),
//                                    [2]=irq_glob_en (rst 1)
//       +0xF08 BR_IRQ_STAT (R/W1C) : Sticky set-wins-over-W1C IRQ status:
//                                    [0]=core_irq0, [1]=core_irq1, [2]=pin_conflict,
//                                    [3]=sm0_rx_req, [4]=sm1_rx_req, [5]=sm2_rx_req
//       +0xF0C BR_IRQ_EN       (RW): 6-bit sticky IRQ enable mask (rst 0; bits 0,3,4,5
//                                    route to `pio_irq0_o`, bits 1,2 to `pio_irq1_o`)
//       +0xF10 BR_PIN_STAT     (RO): {uo_out_o[7:0], ui_in_i[7:0], uio_oe_o[7:0], uio_in_i[7:0]}
//       +0xF14 BR_CONFLICT     (RO): {16'd0, pin_conflict_w[15:0]}
//   * Deterministic Reset Safety: `uio_oe_o == 8'h00`, `uio_out_o == 8'h00`,
//     `uo_out_o == 8'h00`, `pio_irq*_o == 1'b0` during and immediately out of reset.
//   * Hardware Open-Drain Contention-Freedom: per-pin `A_PULL_EN[p]` (CSR `0x058`)
//     or global `BR_CTRL[1]` forces `uio_out_o[p] = 1'b0` and
//     `uio_oe_o[p] = core_pio_oe[p] & ~core_pio_o[p]`, proving `(uio_oe & uio_out) == 0`.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod.
// Clean under Verilator `-Wall`, Slang `-Werror`, Yosys GW5A, and SymbiYosys.
// ============================================================================

`ifndef TANG_HYPERPIO_WB_BRIDGE_SV_
`define TANG_HYPERPIO_WB_BRIDGE_SV_

`default_nettype none

module tang_hyperpio_wb_bridge #(
  parameter int unsigned NUM_SM           = 3,
  parameter int unsigned PIO_PINS         = 16,
  parameter int unsigned IMEM_DEPTH       = 64,
  parameter int unsigned DMEM_WORDS       = 256,
  parameter int unsigned FIFO_DEPTH       = 4,
  parameter bit          IMEM_RD_EN       = 1'b1,
  parameter bit          CFG_SHADOW_RD_EN = 1'b1
) (
  input  logic        clk_i,
  input  logic        rst_i,

  // 64-Bit Wishbone B4 Slave (`0x1006_0000 .. 0x1006_0FFF`)
  input  logic        wb_cyc_i,
  input  logic        wb_stb_i,
  input  logic        wb_we_i,
  input  logic [11:0] wb_adr_i,
  input  logic [63:0] wb_dat_i,
  input  logic [7:0]  wb_sel_i,
  output logic        wb_stall_o,
  output logic        wb_ack_o,
  output logic        wb_err_o,
  output logic [63:0] wb_dat_o,

  // HyperPIO Pad Interface (matching tt_um_baitian_hyperpio pinout)
  input  logic [7:0]  ui_in_i,
  output logic [7:0]  uo_out_o,
  input  logic [7:0]  uio_in_i,
  output logic [7:0]  uio_out_o,
  output logic [7:0]  uio_oe_o,

  // SoC Event & Interrupt Sideband
  input  logic [7:0]  ext_evt_i  = 8'd0,
  output logic [7:0]  ext_evt_o,
  output logic        pio_irq_o,
  output logic        pio_irq0_o,
  output logic        pio_irq1_o
);

  import bus_pkg::*;

  localparam logic [31:0] BRIDGE_ID_VAL = 32'h4850_5742; // "HPWB"

  // Bridge Control & Sticky W1C IRQ Registers
  logic        br_soft_rst_q;
  logic        br_od_force_q;
  logic        br_irq_glob_en_q;
  logic [5:0]  br_irq_stat_q;
  logic [5:0]  br_irq_en_q;

  // Glitch-free reset FF dedicated solely to pio_core.rst_ni (zero async-reset glitch)
  logic        core_rst_n_q;
  logic        core_in_rst_q;

  // Wishbone B4 Slave Handshake State
  logic        dmem_wait_q;
  logic [11:0] dmem_a12_q;
  logic        wb_ack_q;
  logic        wb_err_q;
  logic [63:0] wb_dat_q;

  wire core_rst_active_c = rst_i || br_soft_rst_q || core_in_rst_q;

  // Pure FF stall (zero combinational loop with wb_cyc_i/wb_stb_i; holds 1 cycle on POR exit)
  assign wb_stall_o = dmem_wait_q || wb_ack_q || wb_err_q || (core_in_rst_q && !br_soft_rst_q);
  assign wb_ack_o   = wb_ack_q && wb_cyc_i;
  assign wb_err_o   = wb_err_q && wb_cyc_i;
  assign wb_dat_o   = wb_dat_q;

  wire req_fire_c = wb_cyc_i && wb_stb_i && !wb_stall_o;

  // 32-bit lane decode supporting both aligned and upper-word (`wb_sel_i[7:4]`) writes
  wire        wr_hi_lane_c = wb_we_i && (wb_sel_i[7:4] != 4'h0) && (wb_sel_i[3:0] == 4'h0);
  wire        eff_word_hi  = wb_we_i ? (wr_hi_lane_c ? 1'b1 : wb_adr_i[2]) : wb_adr_i[2];
  wire [11:0] eff_a12_c    = {wb_adr_i[11:3], eff_word_hi, 2'b00};
  wire [31:0] eff_wdata_c  = wr_hi_lane_c ? wb_dat_i[63:32] : wb_dat_i[31:0];
  wire [3:0]  eff_wstrb_c  = wr_hi_lane_c ? wb_sel_i[7:4]   : wb_sel_i[3:0];

  wire is_br_reg_c = (eff_a12_c[11:8] == 4'hF);

  // ---------------------------------------------------------------------------
  // 1. Direct Internal CSR Bus Connection to `pio_core`
  // ---------------------------------------------------------------------------
  csr_req_t csr_req_c;
  csr_rsp_t csr_rsp_w;

  always_comb begin : comb_csr_req
    csr_req_c = '0;
    if (!core_rst_active_c) begin
      if (dmem_wait_q && wb_cyc_i) begin
        csr_req_c.valid = 1'b1;
        csr_req_c.write = 1'b0;
        csr_req_c.addr  = {20'd0, dmem_a12_q};
        csr_req_c.wdata = 32'd0;
        csr_req_c.wstrb = 4'hF;
      end else if (req_fire_c && !is_br_reg_c) begin
        csr_req_c.valid = 1'b1;
        csr_req_c.write = wb_we_i;
        csr_req_c.addr  = {20'd0, eff_a12_c};
        csr_req_c.wdata = eff_wdata_c;
        csr_req_c.wstrb = wb_we_i ? eff_wstrb_c : 4'hF;
      end
    end
  end

  logic [PIO_PINS-1:0]       core_pio_i_w;
  logic [PIO_PINS-1:0]       core_pio_o_w;
  logic [PIO_PINS-1:0]       core_pio_oe_w;
  logic [PIO_PINS-1:0]       core_pull_en_w;
  logic [PIO_PINS-1:0]       core_pull_up_w;
  logic [NUM_SM-1:0]         core_dma_tx_w;
  logic [NUM_SM-1:0]         core_dma_rx_w;
  logic [1:0]                core_irq_w;
  logic [7:0]                core_ext_evt_o_w;
  logic                      aux_tick_en_w;
  logic                      sm0_tick_w;
  logic [NUM_SM-1:0]         ext_tx_full_w;
  logic [NUM_SM-1:0][31:0]   ext_rx_rdata_w;
  logic [NUM_SM-1:0]         ext_rx_empty_w;
  logic [PIO_PINS-1:0]       core_conflict_w;

  // Pin input map (1:1 compatible with HyperPIO-TT v2.1 programs)
  //   pio[7:0]   <- uio_in_i[7:0]  (8 bidirectional / hardware open-drain pins)
  //   pio[11:8]  <- 4'd0           (4 dedicated push-pull outputs; loopback works internally)
  //   pio[15:12] <- ui_in_i[7:4]   (4 dedicated protocol inputs)
  assign core_pio_i_w = {ui_in_i[7:4], 4'd0, uio_in_i[7:0]};

  pio_core #(
    .NUM_SM           (NUM_SM),
    .PIO_PINS         (PIO_PINS),
    .IMEM_DEPTH       (IMEM_DEPTH),
    .HYPER_V2_EN      (1'b1),
    .DMEM_WORDS       (DMEM_WORDS),
    .FIFO_DEPTH       (FIFO_DEPTH),
    .DBG_MUX_EN       (1'b0),
    .IMEM_RD_EN       (IMEM_RD_EN),
    .CFG_SHADOW_RD_EN (CFG_SHADOW_RD_EN)
  ) u_pio_core (
    .clk_i          (clk_i),
    .rst_ni         (core_rst_n_q),
    .csr_req_i      (csr_req_c),
    .csr_rsp_o      (csr_rsp_w),
    .pio_i          (core_pio_i_w),
    .pio_o          (core_pio_o_w),
    .pio_oe_o       (core_pio_oe_w),
    .pio_pull_en_o  (core_pull_en_w),
    .pio_pull_up_o  (core_pull_up_w),
    .dma_tx_req_o   (core_dma_tx_w),
    .dma_rx_req_o   (core_dma_rx_w),
    .irq_o          (core_irq_w),
    .dft_cg_en_i    (1'b0),
    .ext_evt_i      (ext_evt_i | {7'd0, ui_in_i[3]}),
    .ext_evt_o      (core_ext_evt_o_w),
    .aux_tick_en_o  (aux_tick_en_w),
    .sm0_tick_o     (sm0_tick_w),
    .ext_tx_push_i  ('0),
    .ext_tx_wdata_i ('0),
    .ext_tx_full_o  (ext_tx_full_w),
    .ext_rx_pop_i   ('0),
    .ext_rx_rdata_o (ext_rx_rdata_w),
    .ext_rx_empty_o (ext_rx_empty_w),
    .pin_conflict_o (core_conflict_w)
  );

  // ---------------------------------------------------------------------------
  // 2. Hardware Open-Drain Safety & Deterministic Reset Pad Outputs
  // ---------------------------------------------------------------------------
  logic [7:0] uio_out_c;
  logic [7:0] uio_oe_c;
  logic [7:0] uo_out_c;

  always_comb begin : comb_pad_mux
    for (int p = 0; p < 8; p++) begin
      if (core_rst_active_c) begin
        uio_out_c[p] = 1'b0;
        uio_oe_c[p]  = 1'b0;
      end else if (core_pull_en_w[p] || br_od_force_q) begin
        // True open-drain: clamp data low and enable driver only when pulling low
        uio_out_c[p] = 1'b0;
        uio_oe_c[p]  = core_pio_oe_w[p] & ~core_pio_o_w[p];
      end else begin
        uio_out_c[p] = core_pio_o_w[p];
        uio_oe_c[p]  = core_pio_oe_w[p];
      end
    end

    if (core_rst_active_c) begin
      uo_out_c = 8'h00;
    end else begin
      uo_out_c[0]   = 1'b0;
      uo_out_c[1]   = pio_irq_o;
      uo_out_c[2]   = core_ext_evt_o_w[7];
      uo_out_c[6:3] = core_pio_o_w[11:8];
      uo_out_c[7]   = aux_tick_en_w ? sm0_tick_w : core_pio_o_w[12];
    end
  end

  assign uio_out_o = uio_out_c;
  assign uio_oe_o  = uio_oe_c;
  assign uo_out_o  = uo_out_c;
  assign ext_evt_o = core_rst_active_c ? 8'h00 : core_ext_evt_o_w;

  // ---------------------------------------------------------------------------
  // 3. Sticky W1C IRQ Aggregation (Set-Wins-Over-Clear: Zero Lost Edges!)
  // ---------------------------------------------------------------------------
  logic [2:0] sm_rx_ev_c;
  always_comb begin : comb_rx_ev
    sm_rx_ev_c = 3'd0;
    for (int s = 0; s < 3; s++) begin
      if (s < NUM_SM) sm_rx_ev_c[s] = core_dma_rx_w[s];
    end
  end

  wire [5:0] irq_ev_c  = core_rst_active_c ? 6'd0
                       : {sm_rx_ev_c, (|core_conflict_w), core_irq_w[1], core_irq_w[0]};
  wire       w1c_wr_c  = req_fire_c && wb_we_i && is_br_reg_c &&
                         (eff_a12_c == 12'hF08) && eff_wstrb_c[0];
  wire [5:0] w1c_clr_c = w1c_wr_c ? eff_wdata_c[5:0] : 6'd0;

  wire [5:0] br_irq_masked_c = br_irq_stat_q & br_irq_en_q;
  assign pio_irq0_o = !core_rst_active_c && br_irq_glob_en_q &&
                      (core_irq_w[0] || (|(br_irq_masked_c & 6'b11_1001)));
  assign pio_irq1_o = !core_rst_active_c && br_irq_glob_en_q &&
                      (core_irq_w[1] || (|(br_irq_masked_c & 6'b00_0110)));
  assign pio_irq_o  = pio_irq0_o || pio_irq1_o;

  // ---------------------------------------------------------------------------
  // 4. Bridge Register Read Mux & Sequential State Update
  // ---------------------------------------------------------------------------
  logic [31:0] br_rdata_c;
  logic        br_addr_ok_c;
  always_comb begin : comb_br_rd
    br_rdata_c   = 32'd0;
    br_addr_ok_c = 1'b1;
    case (eff_a12_c[7:0])
      8'h00:   br_rdata_c = BRIDGE_ID_VAL;
      8'h04:   br_rdata_c = {29'd0, br_irq_glob_en_q, br_od_force_q, br_soft_rst_q};
      8'h08:   br_rdata_c = {26'd0, br_irq_stat_q};
      8'h0C:   br_rdata_c = {26'd0, br_irq_en_q};
      8'h10:   br_rdata_c = {uo_out_o, ui_in_i, uio_oe_o, uio_in_i};
      8'h14:   br_rdata_c = 32'(core_conflict_w);
      default: br_addr_ok_c = 1'b0;
    endcase
  end

  always_ff @(posedge clk_i) begin : ff_core_rst
    core_rst_n_q  <= !(rst_i || br_soft_rst_q);
    core_in_rst_q <=  (rst_i || br_soft_rst_q);
  end

  always_ff @(posedge clk_i) begin : ff_wb_bridge
    if (rst_i) begin
      br_soft_rst_q    <= 1'b0;
      br_od_force_q    <= 1'b0;
      br_irq_glob_en_q <= 1'b1;
      br_irq_stat_q    <= 6'd0;
      br_irq_en_q      <= 6'd0;
      dmem_wait_q      <= 1'b0;
      dmem_a12_q       <= 12'd0;
      wb_ack_q         <= 1'b0;
      wb_err_q         <= 1'b0;
      wb_dat_q         <= 64'd0;
    end else begin
      // Sticky W1C IRQ update: simultaneous new event always beats W1C clear!
      if (br_soft_rst_q) begin
        br_irq_stat_q <= 6'd0;
      end else begin
        br_irq_stat_q <= (br_irq_stat_q & ~w1c_clr_c) | irq_ev_c;
      end

      // Default single-cycle pulse completion / abort recovery
      wb_ack_q <= 1'b0;
      wb_err_q <= 1'b0;

      if (!wb_cyc_i) begin
        // Aborted or completed Wishbone cycle: immediately return to clean IDLE
        dmem_wait_q <= 1'b0;
      end else if (dmem_wait_q) begin
        // Cycle 1 of 2-cycle DMEM read: capture synchronous SRAM data
        dmem_wait_q <= 1'b0;
        if (core_rst_active_c) begin
          wb_ack_q <= 1'b1;
          wb_dat_q <= 64'd0;
        end else begin
          wb_ack_q <= !csr_rsp_w.err;
          wb_err_q <= csr_rsp_w.err;
          wb_dat_q <= {csr_rsp_w.rdata, csr_rsp_w.rdata};
        end
      end else if (req_fire_c) begin
        if (is_br_reg_c) begin
          wb_ack_q <= br_addr_ok_c;
          wb_err_q <= !br_addr_ok_c;
          if (wb_we_i) begin
            wb_dat_q <= 64'd0;
            if (eff_wstrb_c[0]) begin
              case (eff_a12_c[7:0])
                8'h04: begin
                  br_soft_rst_q    <= eff_wdata_c[0];
                  br_od_force_q    <= eff_wdata_c[1];
                  br_irq_glob_en_q <= eff_wdata_c[2];
                end
                8'h0C: br_irq_en_q <= eff_wdata_c[5:0];
                default: ;
              endcase
            end
          end else begin
            wb_dat_q <= {br_rdata_c, br_rdata_c};
          end
        end else if (core_rst_active_c) begin
          // Safe immediate response if firmware accesses pio_core while soft_rst=1
          wb_ack_q <= 1'b1;
          wb_dat_q <= 64'd0;
        end else if (!csr_rsp_w.ready) begin
          // Valid synchronous DMEM read: wait 1 cycle for SRAM output
          dmem_wait_q <= 1'b1;
          dmem_a12_q  <= eff_a12_c;
        end else begin
          wb_ack_q <= !csr_rsp_w.err;
          wb_err_q <= csr_rsp_w.err;
          wb_dat_q <= wb_we_i ? 64'd0 : {csr_rsp_w.rdata, csr_rsp_w.rdata};
        end
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_hpio_bridge = &{1'b0, wb_adr_i[1:0], ui_in_i[2:0], core_pio_o_w[15:13],
                               core_pio_oe_w[15:8], core_pull_en_w[15:8], core_pull_up_w,
                               core_dma_tx_w, core_ext_evt_o_w[6:0], ext_tx_full_w,
                               ext_rx_rdata_w, ext_rx_empty_w};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : tang_hyperpio_wb_bridge

`default_nettype wire
`endif // TANG_HYPERPIO_WB_BRIDGE_SV_
