// SPDX-License-Identifier: Apache-2.0
// Behavioral Simulation Stub for Gowin `DDR3_Memory_Interface_Top` (400 MHz / 1:4 UI).
// Exercises the exact `-DGOWIN_DDR3_EMIF` 2-FF toggle CDC bridge inside `tang_ddr3_subsys.sv`
// across two asynchronous clocks (`clk_i` vs `ddr_ui_clk`) with realistic calibration delay,
// pseudo-random `cmd_ready`/`wr_data_rdy` backpressure, active-HIGH byte mask (`wr_data_mask`),
// and multi-cycle read return latency!
`default_nettype none

module DDR3_Memory_Interface_Top (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic         clk,
    output logic         pll_stop,
    input  logic         memory_clk,
    input  logic         pll_lock,
    input  logic         rst_n,
    output logic         clk_out,
    output logic         ddr_rst,
    output logic         init_calib_complete,
    output logic         cmd_ready,
    input  logic [2:0]   cmd,
    input  logic         cmd_en,
    input  logic [28:0]  addr,
    output logic         wr_data_rdy,
    input  logic [255:0] wr_data,
    input  logic         wr_data_en,
    input  logic         wr_data_end,
    input  logic [31:0]  wr_data_mask,
    output logic [255:0] rd_data,
    output logic         rd_data_valid,
    output logic         rd_data_end,
    input  logic         sr_req,
    input  logic         ref_req,
    output logic         sr_ack,
    output logic         ref_ack,
    input  logic         burst,
    output logic [14:0]  O_ddr_addr,
    output logic [2:0]   O_ddr_ba,
    output logic         O_ddr_cs_n,
    output logic         O_ddr_ras_n,
    output logic         O_ddr_cas_n,
    output logic         O_ddr_we_n,
    output logic         O_ddr_clk,
    output logic         O_ddr_clk_n,
    output logic         O_ddr_cke,
    output logic         O_ddr_odt,
    output logic         O_ddr_reset_n,
    output logic [3:0]   O_ddr_dqm,
    inout  wire  [31:0]  IO_ddr_dq,
    inout  wire  [3:0]   IO_ddr_dqs,
    inout  wire  [3:0]   IO_ddr_dqs_n
    /* verilator lint_on UNUSEDSIGNAL */
);
  assign pll_stop      = 1'b0;
  assign clk_out       = memory_clk;
  assign sr_ack        = 1'b0;
  assign ref_ack       = 1'b0;
  assign O_ddr_addr    = 15'd0;
  assign O_ddr_ba      = 3'd0;
  assign O_ddr_cs_n    = 1'b1;
  assign O_ddr_ras_n   = 1'b1;
  assign O_ddr_cas_n   = 1'b1;
  assign O_ddr_we_n    = 1'b1;
  assign O_ddr_clk     = 1'b0;
  assign O_ddr_clk_n   = 1'b1;
  assign O_ddr_cke     = 1'b0;
  assign O_ddr_odt     = 1'b0;
  assign O_ddr_reset_n = 1'b1;
  assign O_ddr_dqm     = 4'd0;
  assign IO_ddr_dq     = 32'd0;
  assign IO_ddr_dqs    = 4'd0;
  assign IO_ddr_dqs_n  = 4'hF;

  localparam int unsigned DEPTH = 1024;
  logic [255:0] mem_q [0:DEPTH-1];

  logic [7:0]   cal_cnt_q;
  logic [15:0]  lfsr_q;
  logic [2:0]   rd_lat_q;
  logic         rd_pend_q;
  logic [255:0] rd_buf_q;
  logic         wr_cmd_have_q;
  logic [9:0]   wr_cmd_idx_q;
  logic         wr_dat_have_q;
  logic [255:0] wr_dat_buf_q;
  logic [31:0]  wr_msk_buf_q;

  assign ddr_rst             = !rst_n || !pll_lock;
  assign init_calib_complete = (cal_cnt_q == 8'd24);
  assign cmd_ready           = init_calib_complete && !rd_pend_q && !wr_cmd_have_q && lfsr_q[0];
  assign wr_data_rdy         = init_calib_complete && !wr_dat_have_q && lfsr_q[1];

  always_ff @(posedge clk_out) begin
    if (ddr_rst) begin
      cal_cnt_q     <= 8'd0;
      lfsr_q        <= 16'hACE1;
      rd_pend_q     <= 1'b0;
      rd_lat_q      <= 3'd0;
      rd_buf_q      <= 256'd0;
      wr_cmd_have_q <= 1'b0;
      wr_cmd_idx_q  <= 10'd0;
      wr_dat_have_q <= 1'b0;
      wr_dat_buf_q  <= 256'd0;
      wr_msk_buf_q  <= 32'hFFFF_FFFF;
      rd_data       <= 256'd0;
      rd_data_valid <= 1'b0;
      rd_data_end   <= 1'b0;
    end else begin
      logic       take_wcmd_c, take_wdat_c;
      logic [9:0] eff_idx_c;
      logic [255:0] eff_wdat_c;
      logic [31:0]  eff_wmsk_c;

      lfsr_q        <= {lfsr_q[14:0], lfsr_q[15] ^ lfsr_q[13] ^ lfsr_q[12] ^ lfsr_q[10]};
      rd_data_valid <= 1'b0;
      rd_data_end   <= 1'b0;

      if (cal_cnt_q < 8'd24) begin
        cal_cnt_q <= cal_cnt_q + 8'd1;
      end

      take_wcmd_c = init_calib_complete && cmd_en && cmd_ready && (cmd == 3'b000);
      take_wdat_c = init_calib_complete && wr_data_en && wr_data_rdy;
      eff_idx_c   = wr_cmd_have_q ? wr_cmd_idx_q : addr[12:3];
      eff_wdat_c  = wr_dat_have_q ? wr_dat_buf_q : wr_data;
      eff_wmsk_c  = wr_dat_have_q ? wr_msk_buf_q : wr_data_mask;

      if ((wr_cmd_have_q || take_wcmd_c) && (wr_dat_have_q || take_wdat_c)) begin
        for (int b = 0; b < 32; ++b) begin
          if (!eff_wmsk_c[b]) begin
            mem_q[eff_idx_c][b*8 +: 8] <= eff_wdat_c[b*8 +: 8];
          end
        end
        wr_cmd_have_q <= 1'b0;
        wr_dat_have_q <= 1'b0;
      end else begin
        if (take_wcmd_c) begin
          wr_cmd_have_q <= 1'b1;
          wr_cmd_idx_q  <= addr[12:3];
        end
        if (take_wdat_c) begin
          wr_dat_have_q <= 1'b1;
          wr_dat_buf_q  <= wr_data;
          wr_msk_buf_q  <= wr_data_mask;
        end
      end

      if (rd_pend_q) begin
        if (rd_lat_q == 3'd0) begin
          rd_pend_q     <= 1'b0;
          rd_data       <= rd_buf_q;
          rd_data_valid <= 1'b1;
          rd_data_end   <= 1'b1;
        end else begin
          rd_lat_q <= rd_lat_q - 3'd1;
        end
      end else if (init_calib_complete && cmd_en && cmd_ready && (cmd == 3'b001)) begin
        rd_buf_q  <= mem_q[addr[12:3]];
        rd_lat_q  <= 3'd3;
        rd_pend_q <= 1'b1;
      end
    end
  end
endmodule
`default_nettype wire
