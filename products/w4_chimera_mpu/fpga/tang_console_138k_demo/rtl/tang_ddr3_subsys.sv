// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_ddr3_subsys.sv -- 1 GiB DDR3 SDRAM Wishbone B4 Subsystem
// (`0x4000_0000 .. 0x7FFF_FFFF`, 32-bit DQ SSTL15 on Tang Console 138K).
//
// Three Clean Modes:
//   1. `-DGOWIN_DDR3_EMIF` (Gowin EDA Bitstream Build):
//      Instantiates Gowin GW5AST-138B Hard DDR3 Memory Interface IP
//      (`DDR3_Memory_Interface_Top` + `Gowin_PLL`) with exact hierarchy matching
//      `constraints/tang_console_138k_demo.cst` (`INS_LOC` constraints for
//      `u_ddr3_subsys/gen_gowin_emif.u_ddr3_emif` and `u_ddr3_pll`).
//   2. Verilator Full-SoC Simulation (`SIM_DDR_LATENCY = 1`, `SIM_WORDS = 65536`
//      = 512 KiB covering FB0, FB1, Z-Buffer, Canaries, Wasm Arena, Code):
//      Models realistic DDR3 open-row hit (2 cycles) vs row-miss precharge/
//      activate (5 cycles) timing & calibration countdown.
//   3. Open-Source Yosys GW5A Synthesis (`SIM_DDR_LATENCY = 0`):
//      Clean unreset synchronous 1RW Gowin BSRAM scratchpad (`SP` primitive),
//      zero latches, zero $div/$mod.
// ============================================================================

`ifndef TANG_DDR3_SUBSYS_SV_
`define TANG_DDR3_SUBSYS_SV_

`default_nettype none

module tang_ddr3_subsys #(
    parameter int unsigned SIM_WORDS         = 65536, // 65536 x 8B = 512 KiB in sim
    parameter bit          SIM_DDR_LATENCY   = 1'b1,  // 1 = row-hit/miss timing model
    /* verilator lint_off UNUSEDPARAM */
    parameter bit          ENABLE_DDR3_PINS  = 1'b0,
    parameter bit          COMPACT_BSRAM_MAP = 1'b0   // 1 = non-aliasing 256 KiB (32768x64b) remap
    /* verilator lint_on UNUSEDPARAM */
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

    output logic        ddr_calib_done_o
`ifdef TANG138K_ENABLE_DDR3_PINS
    ,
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
          .clkin   (clk_i),
          .clkout0 (ddr_pll_clk),
          .lock    (ddr_pll_lock)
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
  // Clean unreset synchronous 1RW BSRAM / Behavioral DDR3 array
  (* ram_style = "block" *) logic [63:0] mem_q [0:SIM_WORDS-1];
  logic [SIM_ADDR_W-1:0] mapped_adr_c;
  logic [SIM_ADDR_W-1:0] word_addr_c;
  logic                  mem_en_c;
  logic                  mem_we_c;
  logic [63:0]           mem_wdata_c;
  logic [7:0]            mem_sel_c;
  logic [63:0]           rdata_q;

  // Compact 256 KiB (16 x 16 KiB = 32768 x 64b = 128 GW5A BSRAMs) non-aliasing
  // address remapper for standalone open-source bitstreams (no proprietary EMIF).
  // Maps every active region in 0x4000_0000..0x4006_3FFF to a unique 16 KiB slot:
  //   FB0 (0x00000..0x0BFFF) -> 0..2  | FB1 (0x10000..0x1BFFF) -> 3..5
  //   ZBuf(0x20000..0x27FFF) -> 6..7  | Telem(0x30000..0x33FFF)-> 8
  //   PreC(0x3C000..0x3FFFF) -> 9     | Wasm (0x40000..0x4FFFF)-> 10..13
  //   Post(0x50000..0x53FFF) -> 14    | Code (0x60000..0x63FFF)-> 15
  generate
    if (COMPACT_BSRAM_MAP && (SIM_ADDR_W == 15)) begin : g_compact_map
      logic [3:0] phys_slot_c;
      always_comb begin : comb_compact_slot
        case (wb_adr_i[18:14])
          5'd0:    phys_slot_c = 4'd0;
          5'd1:    phys_slot_c = 4'd1;
          5'd2:    phys_slot_c = 4'd2;
          5'd4:    phys_slot_c = 4'd3;
          5'd5:    phys_slot_c = 4'd4;
          5'd6:    phys_slot_c = 4'd5;
          5'd8:    phys_slot_c = 4'd6;
          5'd9:    phys_slot_c = 4'd7;
          5'd12:   phys_slot_c = 4'd8;
          5'd15:   phys_slot_c = 4'd9;
          5'd16:   phys_slot_c = 4'd10;
          5'd17:   phys_slot_c = 4'd11;
          5'd18:   phys_slot_c = 4'd12;
          5'd19:   phys_slot_c = 4'd13;
          5'd20:   phys_slot_c = 4'd14;
          5'd24:   phys_slot_c = 4'd15;
          default: phys_slot_c = wb_adr_i[17:14];
        endcase
      end
      assign mapped_adr_c = {phys_slot_c, wb_adr_i[13:3]};
    end else begin : g_flat_map
      assign mapped_adr_c = wb_adr_i[SIM_ADDR_W+2 : 3];
    end
  endgenerate

  always_ff @(posedge clk_i) begin : ff_ddr_mem
    if (mem_en_c) begin
      if (mem_we_c) begin
        for (int unsigned b = 0; b < 8; b = b + 1) begin
          if (mem_sel_c[b]) begin
            mem_q[word_addr_c][b*8 +: 8] <= mem_wdata_c[b*8 +: 8];
          end
        end
      end else begin
        rdata_q <= mem_q[word_addr_c];
      end
    end
  end

  if (SIM_DDR_LATENCY) begin : g_sim_lat
    // Realistic open-row DDR3 timing model (row hit = 2 cyc, row miss = 5 cyc)
    logic        busy_q;
    logic [2:0]  lat_cnt_q;
    logic        lat_we_q;
    logic [SIM_ADDR_W-1:0] lat_adr_q;
    logic [63:0] lat_wdat_q;
    logic [7:0]  lat_sel_q;
    logic [18:0] open_row_q;
    logic        row_open_q;
    logic        ack_q;
    logic [3:0]  calib_cnt_q;
    logic        calib_done_q;

    logic req_accept_c;
    assign req_accept_c = wb_cyc_i && wb_stb_i && !busy_q && calib_done_q;

    assign mem_en_c    = busy_q && (lat_cnt_q == 3'd1);
    assign mem_we_c    = lat_we_q;
    assign word_addr_c = lat_adr_q;
    assign mem_wdata_c = lat_wdat_q;
    assign mem_sel_c   = lat_sel_q;

    always_ff @(posedge clk_i) begin : ff_ddr_timing
      if (rst_i) begin
        busy_q       <= 1'b0;
        lat_cnt_q    <= 3'd0;
        lat_we_q     <= 1'b0;
        lat_adr_q    <= '0;
        lat_wdat_q   <= 64'd0;
        lat_sel_q    <= 8'd0;
        open_row_q   <= 19'd0;
        row_open_q   <= 1'b0;
        ack_q        <= 1'b0;
        calib_cnt_q  <= 4'd0;
        calib_done_q <= 1'b0;
      end else begin
        ack_q <= 1'b0;
        if (!calib_done_q) begin
          if (calib_cnt_q == 4'd15) calib_done_q <= 1'b1;
          else                      calib_cnt_q  <= calib_cnt_q + 4'd1;
        end else if (busy_q) begin
          if (lat_cnt_q == 3'd1) begin
            busy_q <= 1'b0;
            ack_q  <= 1'b1;
          end else begin
            lat_cnt_q <= lat_cnt_q - 3'd1;
          end
        end else if (req_accept_c) begin
          busy_q     <= 1'b1;
          lat_we_q   <= wb_we_i;
          lat_adr_q  <= mapped_adr_c;
          lat_wdat_q <= wb_dat_i;
          lat_sel_q  <= wb_sel_i;
          row_open_q <= 1'b1;
          open_row_q <= wb_adr_i[29:11];
          // Row hit = 2 cycles total; Row miss = 5 cycles total
          if (row_open_q && (open_row_q == wb_adr_i[29:11])) begin
            lat_cnt_q <= 3'd1;
          end else begin
            lat_cnt_q <= 3'd4;
          end
        end
      end
    end

    assign wb_stall_o       = busy_q || !calib_done_q;
    assign wb_ack_o         = ack_q;
    assign wb_err_o         = 1'b0;
    assign wb_dat_o         = rdata_q;
    assign ddr_calib_done_o = calib_done_q;
  end else begin : g_fast_bram
    logic ack_q;
    assign mem_en_c    = wb_cyc_i && wb_stb_i;
    assign mem_we_c    = wb_we_i;
    assign word_addr_c = mapped_adr_c;
    assign mem_wdata_c = wb_dat_i;
    assign mem_sel_c   = wb_sel_i;

    always_ff @(posedge clk_i) begin : ff_ddr_fast_ack
      if (rst_i) ack_q <= 1'b0;
      else       ack_q <= wb_cyc_i && wb_stb_i;
    end

    assign wb_stall_o       = 1'b0;
    assign wb_ack_o         = ack_q;
    assign wb_err_o         = 1'b0;
    assign wb_dat_o         = rdata_q;
    assign ddr_calib_done_o = 1'b1;
  end

`ifdef TANG138K_ENABLE_DDR3_PINS
  assign ddr_addr_o   = 16'd0;
  assign ddr_bank_o   = 3'd0;
  assign ddr_dq_io    = 32'hZZZZ_ZZZZ;
  assign ddr_dqs_io   = 4'hZ;
  assign ddr_dm_o     = 4'hF;
  assign ddr_ck_o     = 1'b0;
  assign ddr_cke_o    = 1'b0;
  assign ddr_cs_o     = 1'b1;
  assign ddr_ras_o    = 1'b1;
  assign ddr_cas_o    = 1'b1;
  assign ddr_we_o     = 1'b1;
  assign ddr_odt_o    = 1'b0;
  assign ddr_reset_no = !rst_i;
`endif
`endif

endmodule : tang_ddr3_subsys

`default_nettype wire
`endif // TANG_DDR3_SUBSYS_SV_
