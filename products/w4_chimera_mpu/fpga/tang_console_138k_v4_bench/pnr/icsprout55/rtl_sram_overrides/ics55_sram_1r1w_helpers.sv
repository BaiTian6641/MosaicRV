// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_sram_1r1w_helpers.sv -- 55nm ICsprout55 ECOS Hard-SRAM Wrapper Primitives
// for W1.5-Chimera-MCU v4.6 (`mcu_core_top`) ASIC Synthesis & OpenROAD PnR.
//
// Provides:
//   1. `ics55_sram_1r2w_512x64_3bank` : Zero-stall, cycle-exact, stall-safe
//      1R2W `512 x 64b` array built from 3 x single-port 1RW
//      `ics55_ecos_sram_512x64_m4` hard macros + 512 x 2b LVT (`prot_bank`
//      stall protection guarantees Q is never disturbed by writes during stalls).
//   2. Stall-safe 1RW hard-SRAM wrappers (`hold_q` shields Q from subsequent
//      writes while holding an active read output across pipeline stalls):
//        - `ics55_sram_1rw_512x64_hold`   (`ics55_ecos_sram_512x64_m4`)
//        - `ics55_sram_1rw_256x64_hold`   (`ics55_ecos_sram_256x64_m4_ww`)
//        - `ics55_sram_1rw_128x64_hold`   (`ics55_ecos_sram_128x64_m4_vt2`)
//        - `ics55_sram_1rw_256x32_lp_hold`(`ics55_ecos_sram_256x32_m4_lp`)
//        - `ics55_sram_1rw_64x64_hold`    (`ics55_ecos_sram_64x64_m4_ww`)
//        - `ics55_sram_1rw_32x128_hold`   (`ics55_ecos_sram_32x128_m4_vt2`)
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef ICS55_SRAM_1R1W_HELPERS_SV_
`define ICS55_SRAM_1R1W_HELPERS_SV_

`default_nettype none

// ----------------------------------------------------------------------------
// 1. Conflict-Free Zero-Stall 1R2W 512x64b Built from 3x 1RW 512x64 Macros
// ----------------------------------------------------------------------------
module ics55_sram_1r2w_512x64_3bank (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        re_i,
    input  logic [8:0]  raddr_i,
    output logic [63:0] rdata_o,
    input  logic        w0_en_i,
    input  logic [8:0]  w0_addr_i,
    input  logic [63:0] w0_data_i,
    input  logic        w1_en_i,
    input  logic [8:0]  w1_addr_i,
    input  logic [63:0] w1_data_i
);
  // 2-bit bank selector per entry (`2'd0`, `2'd1`, or `2'd2`, never `2'd3`)
  logic [1:0] lvt_q [0:511];
  logic [1:0] rd_bank_q;

  wire [1:0] rb_c        = lvt_q[raddr_i];
  // Protect the reading bank during reads, OR protect rd_bank_q during stalls
  // so intervening writes never clobber the held Q output!
  wire [1:0] prot_bank_c = re_i ? rb_c : rd_bank_q;

  logic [1:0] wb0_c, wb1_c;
  always_comb begin : comb_pick_wbanks
    unique case (prot_bank_c)
      2'd0:    begin wb0_c = 2'd1; wb1_c = 2'd2; end
      2'd1:    begin wb0_c = 2'd0; wb1_c = 2'd2; end
      default: begin wb0_c = 2'd0; wb1_c = 2'd1; end
    endcase
  end

  // W1 takes priority over W0 on same-address dual writes
  wire w0_eff_c = w0_en_i && !(w1_en_i && (w0_addr_i == w1_addr_i));

  logic [2:0]  ceb_c, gweb_c;
  logic [8:0]  addr_c [0:2];
  logic [63:0] wdat_c [0:2];
  logic [63:0] q_w    [0:2];

  always_comb begin : comb_bank_mux
    for (int unsigned k = 0; k < 3; k = k + 1) begin
      logic do_rd_v, do_w0_v, do_w1_v;
      do_rd_v   = re_i     && (rb_c  == k[1:0]);
      do_w0_v   = w0_eff_c && (wb0_c == k[1:0]);
      do_w1_v   = w1_en_i  && (wb1_c == k[1:0]);
      ceb_c[k]  = ~(do_rd_v || do_w0_v || do_w1_v);
      gweb_c[k] = ~(do_w0_v || do_w1_v);
      addr_c[k] = do_w1_v ? w1_addr_i : (do_w0_v ? w0_addr_i : raddr_i);
      wdat_c[k] = do_w1_v ? w1_data_i : w0_data_i;
    end
  end

  genvar gk;
  generate
    for (gk = 0; gk < 3; gk = gk + 1) begin : g_b
      ics55_ecos_sram_512x64_m4 u_sram (
          .CLK  (clk_i),
          .CEB  (ceb_c[gk]),
          .GWEB (gweb_c[gk]),
          .WEB  (64'd0),
          .A    (addr_c[gk]),
          .D    (wdat_c[gk]),
          .Q    (q_w[gk]),
          .MARE (1'b0),
          .MAR  (4'b1000)
      );
    end
  endgenerate

  always_ff @(posedge clk_i) begin : ff_lvt_state
    if (rst_i) begin
      for (int i = 0; i < 512; i = i + 1) lvt_q[i] <= 2'd0;
      rd_bank_q <= 2'd0;
    end else begin
      if (w0_eff_c) lvt_q[w0_addr_i] <= wb0_c;
      if (w1_en_i)  lvt_q[w1_addr_i] <= wb1_c;
      if (re_i)     rd_bank_q        <= rb_c;
    end
  end

  assign rdata_o = (rd_bank_q == 2'd2) ? q_w[2]
                 : (rd_bank_q == 2'd1) ? q_w[1] : q_w[0];
endmodule : ics55_sram_1r2w_512x64_3bank

// ----------------------------------------------------------------------------
// 2. Stall-Safe 1RW 512x64b Bit-Masked Hard-SRAM Wrapper
// ----------------------------------------------------------------------------
module ics55_sram_1rw_512x64_hold (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        we_i,
    input  logic [63:0] wbit_en_i, // active-high bit write mask
    input  logic [8:0]  waddr_i,
    input  logic [63:0] wdata_i,
    input  logic        re_i,
    input  logic [8:0]  raddr_i,
    output logic [63:0] rdata_o
);
  wire        act_c  = we_i || re_i;
  wire        ceb_c  = ~act_c;
  wire        gweb_c = ~we_i;
  wire [8:0]  addr_c = we_i ? waddr_i : raddr_i;
  wire [63:0] web_c  = ~wbit_en_i;
  logic [63:0] q_w;
  logic [63:0] hold_q;
  logic        rd_live_q;

  ics55_ecos_sram_512x64_m4 u_sram (
      .CLK  (clk_i),
      .CEB  (ceb_c),
      .GWEB (gweb_c),
      .WEB  (web_c),
      .A    (addr_c),
      .D    (wdata_i),
      .Q    (q_w),
      .MARE (1'b0),
      .MAR  (4'b1000)
  );

  always_ff @(posedge clk_i) begin : ff_hold
    if (rst_i) begin
      rd_live_q <= 1'b0;
      hold_q    <= 64'd0;
    end else begin
      if (rd_live_q) hold_q <= q_w;
      rd_live_q <= re_i && !we_i;
    end
  end

  assign rdata_o = rd_live_q ? q_w : hold_q;
endmodule : ics55_sram_1rw_512x64_hold

// ----------------------------------------------------------------------------
// 3. Stall-Safe 1RW 256x64b Word-Write Hard-SRAM Wrapper
// ----------------------------------------------------------------------------
module ics55_sram_1rw_256x64_hold (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        we_i,
    input  logic [7:0]  waddr_i,
    input  logic [63:0] wdata_i,
    input  logic        re_i,
    input  logic [7:0]  raddr_i,
    output logic [63:0] rdata_o
);
  wire       ceb_c  = ~(we_i || re_i);
  wire       gweb_c = ~we_i;
  wire [7:0] addr_c = we_i ? waddr_i : raddr_i;
  logic [63:0] q_w;
  logic [63:0] hold_q;
  logic        rd_live_q;

  ics55_ecos_sram_256x64_m4_ww u_sram (
      .CLK  (clk_i),
      .CEB  (ceb_c),
      .GWEB (gweb_c),
      .A    (addr_c),
      .D    (wdata_i),
      .Q    (q_w),
      .MARE (1'b0),
      .MAR  (4'b1000)
  );

  always_ff @(posedge clk_i) begin : ff_hold
    if (rst_i) begin
      rd_live_q <= 1'b0;
      hold_q    <= 64'd0;
    end else begin
      if (rd_live_q) hold_q <= q_w;
      rd_live_q <= re_i && !we_i;
    end
  end

  assign rdata_o = rd_live_q ? q_w : hold_q;
endmodule : ics55_sram_1rw_256x64_hold

// ----------------------------------------------------------------------------
// 4. Stall-Safe 1RW 128x64b Bit-Masked Hard-SRAM Wrapper
// ----------------------------------------------------------------------------
module ics55_sram_1rw_128x64_hold (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        we_i,
    input  logic [6:0]  waddr_i,
    input  logic [63:0] wdata_i,
    input  logic        re_i,
    input  logic [6:0]  raddr_i,
    output logic [63:0] rdata_o
);
  wire       ceb_c  = ~(we_i || re_i);
  wire       gweb_c = ~we_i;
  wire [6:0] addr_c = we_i ? waddr_i : raddr_i;
  logic [63:0] q_w;
  logic [63:0] hold_q;
  logic        rd_live_q;

  ics55_ecos_sram_128x64_m4_vt2 u_sram (
      .CLK  (clk_i),
      .CEB  (ceb_c),
      .GWEB (gweb_c),
      .WEB  (64'd0),
      .A    (addr_c),
      .D    (wdata_i),
      .Q    (q_w),
      .MARE (1'b0),
      .MAR  (4'b1000)
  );

  always_ff @(posedge clk_i) begin : ff_hold
    if (rst_i) begin
      rd_live_q <= 1'b0;
      hold_q    <= 64'd0;
    end else begin
      if (rd_live_q) hold_q <= q_w;
      rd_live_q <= re_i && !we_i;
    end
  end

  assign rdata_o = rd_live_q ? q_w : hold_q;
endmodule : ics55_sram_1rw_128x64_hold

// ----------------------------------------------------------------------------
// 5. Stall-Safe 1RW 256x32b LP Bit-Masked Hard-SRAM Wrapper
// ----------------------------------------------------------------------------
module ics55_sram_1rw_256x32_lp_hold (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        we_i,
    input  logic [31:0] wbit_en_i, // active-high bit write mask
    input  logic [7:0]  waddr_i,
    input  logic [31:0] wdata_i,
    input  logic        re_i,
    input  logic [7:0]  raddr_i,
    output logic [31:0] rdata_o
);
  wire        ceb_c  = ~(we_i || re_i);
  wire        gweb_c = ~we_i;
  wire [7:0]  addr_c = we_i ? waddr_i : raddr_i;
  wire [31:0] web_c  = ~wbit_en_i;
  logic [31:0] q_w;
  logic [31:0] hold_q;
  logic        rd_live_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        unused_prdyb;
  /* verilator lint_on UNUSEDSIGNAL */

  ics55_ecos_sram_256x32_m4_lp u_sram (
      .CLK   (clk_i),
      .CEB   (ceb_c),
      .GWEB  (gweb_c),
      .WEB   (web_c),
      .A     (addr_c),
      .D     (wdata_i),
      .Q     (q_w),
      .MARE  (1'b0),
      .MAR   (4'b1000),
      .PWD   (1'b0),
      .RET   (1'b0),
      .NAP   (1'b0),
      .PRDYB (unused_prdyb)
  );

  always_ff @(posedge clk_i) begin : ff_hold
    if (rst_i) begin
      rd_live_q <= 1'b0;
      hold_q    <= 32'd0;
    end else begin
      if (rd_live_q) hold_q <= q_w;
      rd_live_q <= re_i && !we_i;
    end
  end

  assign rdata_o = rd_live_q ? q_w : hold_q;
endmodule : ics55_sram_1rw_256x32_lp_hold

// ----------------------------------------------------------------------------
// 6. Stall-Safe 1RW 64x64b Word-Write Hard-SRAM Wrapper
// ----------------------------------------------------------------------------
module ics55_sram_1rw_64x64_hold (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        we_i,
    input  logic [5:0]  waddr_i,
    input  logic [63:0] wdata_i,
    input  logic        re_i,
    input  logic [5:0]  raddr_i,
    output logic [63:0] rdata_o
);
  wire       ceb_c  = ~(we_i || re_i);
  wire       gweb_c = ~we_i;
  wire [5:0] addr_c = we_i ? waddr_i : raddr_i;
  logic [63:0] q_w;
  logic [63:0] hold_q;
  logic        rd_live_q;

  ics55_ecos_sram_64x64_m4_ww u_sram (
      .CLK  (clk_i),
      .CEB  (ceb_c),
      .GWEB (gweb_c),
      .A    (addr_c),
      .D    (wdata_i),
      .Q    (q_w),
      .MARE (1'b0),
      .MAR  (4'b1000)
  );

  always_ff @(posedge clk_i) begin : ff_hold
    if (rst_i) begin
      rd_live_q <= 1'b0;
      hold_q    <= 64'd0;
    end else begin
      if (rd_live_q) hold_q <= q_w;
      rd_live_q <= re_i && !we_i;
    end
  end

  assign rdata_o = rd_live_q ? q_w : hold_q;
endmodule : ics55_sram_1rw_64x64_hold

// ----------------------------------------------------------------------------
// 7. Stall-Safe 1RW 32x128b Hard-SRAM Wrapper
// ----------------------------------------------------------------------------
module ics55_sram_1rw_32x128_hold (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         we_i,
    input  logic [4:0]   waddr_i,
    input  logic [127:0] wdata_i,
    input  logic         re_i,
    input  logic [4:0]   raddr_i,
    output logic [127:0] rdata_o
);
  wire       ceb_c  = ~(we_i || re_i);
  wire       gweb_c = ~we_i;
  wire [4:0] addr_c = we_i ? waddr_i : raddr_i;
  logic [127:0] q_w;
  logic [127:0] hold_q;
  logic         rd_live_q;

  ics55_ecos_sram_32x128_m4_vt2 u_sram (
      .CLK  (clk_i),
      .CEB  (ceb_c),
      .GWEB (gweb_c),
      .WEB  (128'd0),
      .A    (addr_c),
      .D    (wdata_i),
      .Q    (q_w),
      .MARE (1'b0),
      .MAR  (4'b1000)
  );

  always_ff @(posedge clk_i) begin : ff_hold
    if (rst_i) begin
      rd_live_q <= 1'b0;
      hold_q    <= 128'd0;
    end else begin
      if (rd_live_q) hold_q <= q_w;
      rd_live_q <= re_i && !we_i;
    end
  end

  assign rdata_o = rd_live_q ? q_w : hold_q;
endmodule : ics55_sram_1rw_32x128_hold

`default_nettype wire
`endif // ICS55_SRAM_1R1W_HELPERS_SV_
