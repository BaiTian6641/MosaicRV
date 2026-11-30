// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang138k_ddr3_wb.sv -- Wishbone B4 <-> 1 GiB DDR3 Memory Window Shim
// (`0x4000_0000` - `0x7FFF_FFFF`, 32-bit DQ SSTL15 on Tang Mega 138K).
//
// Two Clean Build Modes:
//   1. `SIM_BRAM_BACKED = 1` (Default Bare-Metal Bring-Up & Verilator Sim):
//      Backs the 1 GiB DDR3 address window with a compact synchronous 1RW
//      Gowin BSRAM window (`SIM_WORDS` x 64-bit, default 8 KiB) so bare-metal
//      firmware and Chimera linear-memory tests run immediately at 0x4000_0000
//      without waiting for DDR3 PHY calibration.
//   2. `GOWIN_DDR3_EMIF` (Hardware 1 GiB DDR3 Build in Gowin EDA) or
//      `TANG138K_ENABLE_DDR3_PINS` (LiteDRAM / External PHY pin hookup):
//      Exposes the exact Tang Mega 138K 32-bit DDR3 pins (`ddr_addr[15:0]`,
//      `ddr_bank[2:0]`, `ddr_dq[31:0]`, `ddr_dqs[3:0]`, `ddr_dm[3:0]`,
//      `ddr_ck`, `ddr_cke`, `ddr_cs`, `ddr_ras`, `ddr_cas`, `ddr_we`,
//      `ddr_odt`, `ddr_reset_n`) matching `constraints/tang_mega_138k_full_ddr3.cst`
//      including `INS_LOC` hierarchy `u_ddr3_wb/gen_gowin_emif.u_ddr3_emif`.
// ============================================================================

`ifndef TANG138K_DDR3_WB_SV_
`define TANG138K_DDR3_WB_SV_

`default_nettype none

module tang138k_ddr3_wb #(
    parameter bit          SIM_BRAM_BACKED  = 1'b1,
    parameter int unsigned SIM_WORDS        = 1024, // 1024 x 8B = 8 KiB bring-up window
    parameter bit          ENABLE_DDR3_PINS = 1'b0
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // 64-bit Wishbone B4 Pipelined Slave (0x4000_0000 .. 0x7FFF_FFFF)
    input  logic        wb_cyc_i,
    input  logic        wb_stb_i,
    input  logic        wb_we_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [29:0] wb_adr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [63:0] wb_dat_i,
    input  logic [7:0]  wb_sel_i,
    output logic        wb_stall_o,
    output logic        wb_ack_o,
    output logic        wb_err_o,
    output logic [63:0] wb_dat_o,

    // Calibration status
    output logic        ddr_calib_done_o
`ifdef TANG138K_ENABLE_DDR3_PINS
    ,
    // Exact Tang Mega 138K 1 GiB DDR3 SSTL15 Pins (32-bit DQ)
    output logic [15:0] ddr_addr_o,
    output logic [2:0]  ddr_bank_o,
    inout  wire  [31:0] ddr_dq_io,
    inout  wire  [3:0]  ddr_dqs_io,
    output logic [3:0]  ddr_dm_o,
    output logic        ddr_ck_o,
    output logic        ddr_cke_o,
    output logic        ddr_cs_o,
    output logic        ddr_ras_o,
    output logic        ddr_cas_o,
    output logic        ddr_we_o,
    output logic        ddr_odt_o,
    output logic        ddr_reset_no
`endif
);

  localparam int unsigned SIM_ADDR_W = (SIM_WORDS <= 1) ? 1 : $clog2(SIM_WORDS);

`ifdef GOWIN_DDR3_EMIF
  // -------------------------------------------------------------------------
  // Gowin GW5AST-138B Hard DDR3 Memory Interface IP (256-bit User APP Port)
  // Matches INS_LOC hierarchy in constraints/tang_mega_138k_full_ddr3.cst:
  //   u_ddr3_wb/gen_gowin_emif.u_ddr3_emif/gw3_top/u_ddr_phy_top/u_dll
  //   u_ddr3_wb/gen_gowin_emif.u_ddr3_pll/PLL_inst
  // -------------------------------------------------------------------------
  generate
    if (ENABLE_DDR3_PINS) begin : gen_gowin_emif
      logic         ddr_pll_clk;
      logic         ddr_pll_lock;
      logic         ddr_ui_clk;
      logic         ddr_ui_rst;
      logic         init_calib_complete;

      logic         app_en_q;
      logic [2:0]   app_cmd_q;
      logic [28:0]  app_addr_q;
      logic         app_rdy;
      logic         app_wdf_wren_q;
      logic [255:0] app_wdf_data_q;
      logic [31:0]  app_wdf_mask_q;
      logic         app_wdf_rdy;
      logic [255:0] app_rd_data;
      logic         app_rd_data_valid;

      Gowin_PLL u_ddr3_pll (
          .clkin  (clk_i),
          .clkout0(ddr_pll_clk),
          .lock   (ddr_pll_lock)
      );

      DDR3_Memory_Interface_Top u_ddr3_emif (
          .clk                 (clk_i),
          .memory_clk          (ddr_pll_clk),
          .pll_lock            (ddr_pll_lock),
          .rst_n               (!rst_i),
          .cmd_ready           (app_rdy),
          .cmd                 (app_cmd_q),
          .cmd_en              (app_en_q),
          .addr                (app_addr_q),
          .wr_data_rdy         (app_wdf_rdy),
          .wr_data             (app_wdf_data_q),
          .wr_data_en          (app_wdf_wren_q),
          .wr_data_end         (app_wdf_wren_q),
          .wr_data_mask        (app_wdf_mask_q),
          .rd_data             (app_rd_data),
          .rd_data_valid       (app_rd_data_valid),
          .rd_data_end         (),
          .sr_req              (1'b0),
          .ref_req             (1'b0),
          .sr_ack              (),
          .ref_ack             (),
          .init_calib_complete (init_calib_complete),
          .clk_out             (ddr_ui_clk),
          .ddr_rst             (ddr_ui_rst),
          .O_ddr_addr          (ddr_addr_o),
          .O_ddr_ba            (ddr_bank_o),
          .O_ddr_cs_n          (ddr_cs_o),
          .O_ddr_ras_n         (ddr_ras_o),
          .O_ddr_cas_n         (ddr_cas_o),
          .O_ddr_we_n          (ddr_we_o),
          .O_ddr_clk           (ddr_ck_o),
          .O_ddr_cke           (ddr_cke_o),
          .O_ddr_odt           (ddr_odt_o),
          .O_ddr_reset_n       (ddr_reset_no),
          .O_ddr_dqm           (ddr_dm_o),
          .IO_ddr_dq           (ddr_dq_io),
          .IO_ddr_dqs          (ddr_dqs_io)
      );

      // 64-bit Wishbone B4 <-> 256-bit Gowin DDR3 APP bridge FSM
      localparam logic [1:0] ST_IDLE = 2'd0;
      localparam logic [1:0] ST_WR   = 2'd1;
      localparam logic [1:0] ST_RD   = 2'd2;

      logic [1:0]  st_q;
      logic [1:0]  lane_q;
      logic        ack_q;
      logic [63:0] rdata_q;

      always_ff @(posedge clk_i) begin : ff_emif_wb
        if (rst_i || ddr_ui_rst) begin
          st_q           <= ST_IDLE;
          lane_q         <= 2'd0;
          app_en_q       <= 1'b0;
          app_cmd_q      <= 3'd0;
          app_addr_q     <= 29'd0;
          app_wdf_wren_q <= 1'b0;
          app_wdf_data_q <= 256'd0;
          app_wdf_mask_q <= 32'hFFFF_FFFF;
          ack_q          <= 1'b0;
          rdata_q        <= 64'd0;
        end else begin
          ack_q <= 1'b0;
          case (st_q)
            ST_IDLE: begin
              if (wb_cyc_i && wb_stb_i && init_calib_complete) begin
                lane_q     <= wb_adr_i[4:3];
                app_addr_q <= {wb_adr_i[29:5], 4'b0000};
                app_cmd_q  <= wb_we_i ? 3'd0 : 3'd1;
                app_en_q   <= 1'b1;
                if (wb_we_i) begin
                  app_wdf_wren_q <= 1'b1;
                  app_wdf_data_q <= {4{wb_dat_i}};
                  app_wdf_mask_q <= ~(32'h0000_00FF << {wb_adr_i[4:3], 3'b000}) |
                                    ({24'h000000, ~wb_sel_i} << {wb_adr_i[4:3], 3'b000});
                  st_q           <= ST_WR;
                end else begin
                  st_q           <= ST_RD;
                end
              end
            end
            ST_WR: begin
              if (app_rdy)     app_en_q       <= 1'b0;
              if (app_wdf_rdy) app_wdf_wren_q <= 1'b0;
              if ((!app_en_q || app_rdy) && (!app_wdf_wren_q || app_wdf_rdy)) begin
                ack_q <= 1'b1;
                st_q  <= ST_IDLE;
              end
            end
            ST_RD: begin
              if (app_rdy) app_en_q <= 1'b0;
              if (app_rd_data_valid) begin
                rdata_q <= app_rd_data[lane_q*64 +: 64];
                ack_q   <= 1'b1;
                st_q    <= ST_IDLE;
              end
            end
            default: st_q <= ST_IDLE;
          endcase
        end
      end

      assign wb_stall_o       = (st_q != ST_IDLE) || !init_calib_complete;
      assign wb_ack_o         = ack_q;
      assign wb_err_o         = 1'b0;
      assign wb_dat_o         = rdata_q;
      assign ddr_calib_done_o = init_calib_complete;
    end
  endgenerate
`else
  // -------------------------------------------------------------------------
  // Bare-Metal Bring-Up & Open-Source Synthesis Mode
  //   SIM_BRAM_BACKED=1: 1RW Gowin BSRAM scratchpad mapped into 0x4000_0000
  //   SIM_BRAM_BACKED=0: Clean bus error placeholder until LiteDRAM/EMIF linked
  // -------------------------------------------------------------------------
  generate
    if (SIM_BRAM_BACKED) begin : gen_sim_bram
      (* ram_style = "block" *) logic [63:0] mem_q [0:SIM_WORDS-1];
      logic [SIM_ADDR_W-1:0] word_addr_c;
      logic                  req_c;
      logic [63:0]           rdata_q;
      logic                  ack_q;

      assign word_addr_c = wb_adr_i[SIM_ADDR_W+2 : 3];
      assign req_c       = wb_cyc_i && wb_stb_i;

      // Clock-only unreset synchronous 1RW BSRAM (Gowin GW5A SP `no_change`)
      always_ff @(posedge clk_i) begin : ff_ddr_sim_bram
        if (req_c) begin
          if (wb_we_i) begin
            for (int unsigned b = 0; b < 8; b = b + 1) begin
              if (wb_sel_i[b]) begin
                mem_q[word_addr_c][b*8 +: 8] <= wb_dat_i[b*8 +: 8];
              end
            end
          end else begin
            rdata_q <= mem_q[word_addr_c];
          end
        end
      end

      always_ff @(posedge clk_i) begin : ff_ddr_sim_ack
        if (rst_i) begin
          ack_q <= 1'b0;
        end else begin
          ack_q <= req_c;
        end
      end

      assign wb_stall_o       = 1'b0;
      assign wb_ack_o         = ack_q;
      assign wb_err_o         = 1'b0;
      assign wb_dat_o         = rdata_q;
      assign ddr_calib_done_o = 1'b1;
    end else begin : gen_no_ddr3_stub
      logic err_q;
      always_ff @(posedge clk_i) begin : ff_ddr_stub_err
        if (rst_i) begin
          err_q <= 1'b0;
        end else begin
          err_q <= wb_cyc_i && wb_stb_i;
        end
      end
      assign wb_stall_o       = 1'b0;
      assign wb_ack_o         = 1'b0;
      assign wb_err_o         = err_q;
      assign wb_dat_o         = 64'd0;
      assign ddr_calib_done_o = 1'b0;
    end
  endgenerate

`ifdef TANG138K_ENABLE_DDR3_PINS
  // Safe DDR3 pin park state when physical DDR3 pins are exposed without
  // Gowin EMIF / LiteDRAM PHY linked yet (holds SDRAM cleanly in reset).
  assign ddr_addr_o   = 16'd0;
  assign ddr_bank_o   = 3'd0;
  assign ddr_dm_o     = 4'hF;
  assign ddr_ck_o     = 1'b0;
  assign ddr_cke_o    = 1'b0;
  assign ddr_cs_o     = 1'b1;
  assign ddr_ras_o    = 1'b1;
  assign ddr_cas_o    = 1'b1;
  assign ddr_we_o     = 1'b1;
  assign ddr_odt_o    = 1'b0;
  assign ddr_reset_no = ENABLE_DDR3_PINS ? 1'b0 : 1'b0;
  assign ddr_dq_io    = 32'hZZZZ_ZZZZ;
  assign ddr_dqs_io   = 4'hZ;
`else
  /* verilator lint_off UNUSEDPARAM */
  localparam bit UNUSED_ENABLE_DDR3_PINS = ENABLE_DDR3_PINS;
  /* verilator lint_on UNUSEDPARAM */
`endif
`endif // GOWIN_DDR3_EMIF

endmodule : tang138k_ddr3_wb

`default_nettype wire
`endif // TANG138K_DDR3_WB_SV_
