// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_sram_1r1w_helpers.sv -- 55nm ICsprout55 ECOS Hard-SRAM Wrapper Primitives
// for W1.5-v5 Dedicated ICS55 55nm ASIC (`mcu_core_top`).
//
// Provides stall-safe 1RW hard-SRAM wrappers (`hold_q` shields Q from
// subsequent writes while holding an active read output across stalls).
// Standby Power Note (`CSR_MCU_PWR_STAT[2]` / `sram_ceb_standby`):
//   All 55nm ECOS hard SRAMs enter active-high `CEB = 1` standby whenever
//   `!(we_i || re_i)` (including guest-idle `sram_sleep_en` standby). The
//   foundry ECOS macro views have no deep-sleep rail switch (dedicated
//   power-down/retention/nap pins, where present, are tied inactive to 1'b0).
//   - `ics55_sram_1rw_512x64_hold`    (`ics55_ecos_sram_512x64_m4`)
//   - `ics55_sram_1rw_256x64_hold`    (`ics55_ecos_sram_256x64_m4_ww`)
//   - `ics55_sram_1rw_128x64_hold`    (`ics55_ecos_sram_128x64_m4_vt2`)
//   - `ics55_sram_1rw_256x32_lp_hold` (`ics55_ecos_sram_256x32_m4_lp`)
//   - `ics55_sram_1rw_128x32_hold`    (`ics55_ecos_sram_128x32_m4_ww`)
//   - `ics55_sram_1rw_64x64_hold`     (`ics55_ecos_sram_64x64_m4_ww`)
//   - `ics55_sram_1rw_32x128_hold`    (`ics55_ecos_sram_32x128_m4_vt2`)
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef ICS55_SRAM_1R1W_HELPERS_SV_
`define ICS55_SRAM_1R1W_HELPERS_SV_

`default_nettype none

// ----------------------------------------------------------------------------
// 1. Stall-Safe 1RW 512x64b Bit-Masked Hard-SRAM Wrapper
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
    output logic [63:0] rdata_o,
    // [A0-P1-01]: Zero-overhead MBIST collar (default tied 0 when unused!)
    input  logic        mbist_en_i   = 1'b0,
    input  logic        mbist_we_i   = 1'b0,
    input  logic [8:0]  mbist_addr_i = 9'd0,
    input  logic [63:0] mbist_din_i  = 64'd0,
    output logic [63:0] mbist_q_o
);
  wire        act_c  = we_i || re_i;
  wire        ceb_c  = mbist_en_i ? 1'b0         : ~act_c;
  wire        gweb_c = mbist_en_i ? ~mbist_we_i  : ~we_i;
  wire [8:0]  addr_c = mbist_en_i ? mbist_addr_i : (we_i ? waddr_i : raddr_i);
  wire [63:0] web_c  = mbist_en_i ? 64'd0        : ~wbit_en_i;
  wire [63:0] d_c    = mbist_en_i ? mbist_din_i  : wdata_i;
  logic [63:0] q_w;
  logic [63:0] hold_q;
  logic        rd_live_q;

  ics55_ecos_sram_512x64_m4 u_sram (
      .CLK  (clk_i),
      .CEB  (ceb_c),
      .GWEB (gweb_c),
      .WEB  (web_c),
      .A    (addr_c),
      .D    (d_c),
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
      rd_live_q <= re_i && !we_i && !mbist_en_i;
    end
  end

  assign rdata_o   = rd_live_q ? q_w : hold_q;
  assign mbist_q_o = q_w;
endmodule : ics55_sram_1rw_512x64_hold

// ----------------------------------------------------------------------------
// 2. Stall-Safe 1RW 256x64b Word-Write Hard-SRAM Wrapper
// ----------------------------------------------------------------------------
module ics55_sram_1rw_256x64_hold (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        we_i,
    input  logic [7:0]  waddr_i,
    input  logic [63:0] wdata_i,
    input  logic        re_i,
    input  logic [7:0]  raddr_i,
    output logic [63:0] rdata_o,
    input  logic        mbist_en_i   = 1'b0,
    input  logic        mbist_we_i   = 1'b0,
    input  logic [7:0]  mbist_addr_i = 8'd0,
    input  logic [63:0] mbist_din_i  = 64'd0,
    output logic [63:0] mbist_q_o
);
  wire        ceb_c  = mbist_en_i ? 1'b0         : ~(we_i || re_i);
  wire        gweb_c = mbist_en_i ? ~mbist_we_i  : ~we_i;
  wire [7:0]  addr_c = mbist_en_i ? mbist_addr_i : (we_i ? waddr_i : raddr_i);
  wire [63:0] d_c    = mbist_en_i ? mbist_din_i  : wdata_i;
  logic [63:0] q_w;
  logic [63:0] hold_q;
  logic        rd_live_q;

  ics55_ecos_sram_256x64_m4_ww u_sram (
      .CLK  (clk_i),
      .CEB  (ceb_c),
      .GWEB (gweb_c),
      .A    (addr_c),
      .D    (d_c),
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
      rd_live_q <= re_i && !we_i && !mbist_en_i;
    end
  end

  assign rdata_o   = rd_live_q ? q_w : hold_q;
  assign mbist_q_o = q_w;
endmodule : ics55_sram_1rw_256x64_hold

// ----------------------------------------------------------------------------
// 3. Stall-Safe 1RW 128x64b Bit-Masked Hard-SRAM Wrapper
// ----------------------------------------------------------------------------
module ics55_sram_1rw_128x64_hold (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        we_i,
    input  logic [6:0]  waddr_i,
    input  logic [63:0] wdata_i,
    input  logic        re_i,
    input  logic [6:0]  raddr_i,
    output logic [63:0] rdata_o,
    input  logic        mbist_en_i   = 1'b0,
    input  logic        mbist_we_i   = 1'b0,
    input  logic [6:0]  mbist_addr_i = 7'd0,
    input  logic [63:0] mbist_din_i  = 64'd0,
    output logic [63:0] mbist_q_o
);
  wire        ceb_c  = mbist_en_i ? 1'b0         : ~(we_i || re_i);
  wire        gweb_c = mbist_en_i ? ~mbist_we_i  : ~we_i;
  wire [6:0]  addr_c = mbist_en_i ? mbist_addr_i : (we_i ? waddr_i : raddr_i);
  wire [63:0] d_c    = mbist_en_i ? mbist_din_i  : wdata_i;
  logic [63:0] q_w;
  logic [63:0] hold_q;
  logic        rd_live_q;

  ics55_ecos_sram_128x64_m4_vt2 u_sram (
      .CLK  (clk_i),
      .CEB  (ceb_c),
      .GWEB (gweb_c),
      .WEB  (64'd0),
      .A    (addr_c),
      .D    (d_c),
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
      rd_live_q <= re_i && !we_i && !mbist_en_i;
    end
  end

  assign rdata_o   = rd_live_q ? q_w : hold_q;
  assign mbist_q_o = q_w;
endmodule : ics55_sram_1rw_128x64_hold

// ----------------------------------------------------------------------------
// 4. Stall-Safe 1RW 256x32b LP Bit-Masked Hard-SRAM Wrapper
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
    output logic [31:0] rdata_o,
    input  logic        mbist_en_i   = 1'b0,
    input  logic        mbist_we_i   = 1'b0,
    input  logic [7:0]  mbist_addr_i = 8'd0,
    input  logic [31:0] mbist_din_i  = 32'd0,
    output logic [31:0] mbist_q_o
);
  wire        ceb_c  = mbist_en_i ? 1'b0         : ~(we_i || re_i);
  wire        gweb_c = mbist_en_i ? ~mbist_we_i  : ~we_i;
  wire [7:0]  addr_c = mbist_en_i ? mbist_addr_i : (we_i ? waddr_i : raddr_i);
  wire [31:0] web_c  = mbist_en_i ? 32'd0        : ~wbit_en_i;
  wire [31:0] d_c    = mbist_en_i ? mbist_din_i  : wdata_i;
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
      .D     (d_c),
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
      rd_live_q <= re_i && !we_i && !mbist_en_i;
    end
  end

  assign rdata_o   = rd_live_q ? q_w : hold_q;
  assign mbist_q_o = q_w;
endmodule : ics55_sram_1rw_256x32_lp_hold

// ----------------------------------------------------------------------------
// 5. Stall-Safe 1RW 128x32b Word-Write Hard-SRAM Wrapper
// ----------------------------------------------------------------------------
module ics55_sram_1rw_128x32_hold (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        we_i,
    input  logic [6:0]  waddr_i,
    input  logic [31:0] wdata_i,
    input  logic        re_i,
    input  logic [6:0]  raddr_i,
    output logic [31:0] rdata_o,
    input  logic        mbist_en_i   = 1'b0,
    input  logic        mbist_we_i   = 1'b0,
    input  logic [6:0]  mbist_addr_i = 7'd0,
    input  logic [31:0] mbist_din_i  = 32'd0,
    output logic [31:0] mbist_q_o
);
  wire        ceb_c  = mbist_en_i ? 1'b0         : ~(we_i || re_i);
  wire        gweb_c = mbist_en_i ? ~mbist_we_i  : ~we_i;
  wire [6:0]  addr_c = mbist_en_i ? mbist_addr_i : (we_i ? waddr_i : raddr_i);
  wire [31:0] d_c    = mbist_en_i ? mbist_din_i  : wdata_i;
  logic [31:0] q_w;
  logic [31:0] hold_q;
  logic        rd_live_q;

  ics55_ecos_sram_128x32_m4_ww u_sram (
      .CLK  (clk_i),
      .CEB  (ceb_c),
      .GWEB (gweb_c),
      .A    (addr_c),
      .D    (d_c),
      .Q    (q_w),
      .MARE (1'b0),
      .MAR  (4'b1000)
  );

  always_ff @(posedge clk_i) begin : ff_hold
    if (rst_i) begin
      rd_live_q <= 1'b0;
      hold_q    <= 32'd0;
    end else begin
      if (rd_live_q) hold_q <= q_w;
      rd_live_q <= re_i && !we_i && !mbist_en_i;
    end
  end

  assign rdata_o   = rd_live_q ? q_w : hold_q;
  assign mbist_q_o = q_w;
endmodule : ics55_sram_1rw_128x32_hold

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
    output logic [63:0] rdata_o,
    input  logic        mbist_en_i   = 1'b0,
    input  logic        mbist_we_i   = 1'b0,
    input  logic [5:0]  mbist_addr_i = 6'd0,
    input  logic [63:0] mbist_din_i  = 64'd0,
    output logic [63:0] mbist_q_o
);
  wire        ceb_c  = mbist_en_i ? 1'b0         : ~(we_i || re_i);
  wire        gweb_c = mbist_en_i ? ~mbist_we_i  : ~we_i;
  wire [5:0]  addr_c = mbist_en_i ? mbist_addr_i : (we_i ? waddr_i : raddr_i);
  wire [63:0] d_c    = mbist_en_i ? mbist_din_i  : wdata_i;
  logic [63:0] q_w;
  logic [63:0] hold_q;
  logic        rd_live_q;

  ics55_ecos_sram_64x64_m4_ww u_sram (
      .CLK  (clk_i),
      .CEB  (ceb_c),
      .GWEB (gweb_c),
      .A    (addr_c),
      .D    (d_c),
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
      rd_live_q <= re_i && !we_i && !mbist_en_i;
    end
  end

  assign rdata_o   = rd_live_q ? q_w : hold_q;
  assign mbist_q_o = q_w;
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
    output logic [127:0] rdata_o,
    input  logic         mbist_en_i   = 1'b0,
    input  logic         mbist_we_i   = 1'b0,
    input  logic [4:0]   mbist_addr_i = 5'd0,
    input  logic [127:0] mbist_din_i  = 128'd0,
    output logic [127:0] mbist_q_o
);
  wire         ceb_c  = mbist_en_i ? 1'b0         : ~(we_i || re_i);
  wire         gweb_c = mbist_en_i ? ~mbist_we_i  : ~we_i;
  wire [4:0]   addr_c = mbist_en_i ? mbist_addr_i : (we_i ? waddr_i : raddr_i);
  wire [127:0] d_c    = mbist_en_i ? mbist_din_i  : wdata_i;
  logic [127:0] q_w;
  logic [127:0] hold_q;
  logic         rd_live_q;

  ics55_ecos_sram_32x128_m4_vt2 u_sram (
      .CLK  (clk_i),
      .CEB  (ceb_c),
      .GWEB (gweb_c),
      .WEB  (128'd0),
      .A    (addr_c),
      .D    (d_c),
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
      rd_live_q <= re_i && !we_i && !mbist_en_i;
    end
  end

  assign rdata_o   = rd_live_q ? q_w : hold_q;
  assign mbist_q_o = q_w;
endmodule : ics55_sram_1rw_32x128_hold

`default_nettype wire
`endif // ICS55_SRAM_1R1W_HELPERS_SV_
