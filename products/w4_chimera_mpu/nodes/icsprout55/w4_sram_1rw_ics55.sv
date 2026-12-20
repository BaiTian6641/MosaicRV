// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_sram_1rw_ics55.sv -- ICsprout55 v2 (55nm 9T) Official Hard-SRAM 1RW Wrapper
//
// Maps single-port synchronous 1RW SRAM geometries onto the verified official
// ECOS Factory `ics55_ecos_sram_*` (TMHDSPZ055ABA) macros when
// `USE_HARD_SRAM=1` or `` `ifdef USE_ICS55_SRAM_MACROS ``:
//   - 128 x  64b (bit-write) : ics55_ecos_sram_128x64_m4_vt2  (L1D word subbank)
//   - 256 x 128b (bit-write) : ics55_ecos_sram_256x128_m4     (L1I 512b line slice)
//   - 512 x  64b (bit-write) : ics55_ecos_sram_512x64_m4      (standalone L1I / BPU)
//   - 128 x  32b (word-write): ics55_ecos_sram_128x32_m4_ww   (L1D tag bank)
//   - 256 x  64b (word-write): ics55_ecos_sram_256x64_m4_ww   (L1I tag / BPU / STLB)
//   - 256 x  32b (bit-wr LP) : ics55_ecos_sram_256x32_m4_lp   (BPU / STLB low-power)
//
// Polarity contract of official `ics55_ecos_sram_*`:
//   - CEB  : active-low chip enable   (0 = active, 1 = standby/hold Q)
//   - GWEB : active-low global write  (0 = write,  1 = read)
//   - WEB  : active-low bit write en  (0 = write bit, 1 = mask bit)
//   - MARE : 1'b0 (default characterized margin), MAR = 4'b1000 (nominal)
//
// Mandatory verification negative-control mutants (NEVER set in shipping builds):
//   - MOSAIC_ICS55_MUTANT_BAD_WEB : inverts active-low WEB / GWEB polarity
//   - MOSAIC_ICS55_MUTANT_BAD_LAT : adds +1 cycle read latency register
// ============================================================================

`ifndef W4_SRAM_1RW_ICS55_SV_
`define W4_SRAM_1RW_ICS55_SV_

`default_nettype none

module w4_sram_1rw_ics55 #(
    parameter int unsigned DEPTH         = 128,
    parameter int unsigned DATA_W        = 64,
    parameter bit          USE_HARD_SRAM = 1'b0,
    localparam int unsigned ADDR_W       = (DEPTH <= 1) ? 1 : $clog2(DEPTH),
    localparam int unsigned MASK_W       = (DATA_W + 7) / 8
) (
    input  logic              clk_i,
    input  logic              ce_i,
    input  logic              we_i,
    input  logic [MASK_W-1:0] wmask_i,
    input  logic [ADDR_W-1:0] addr_i,
    input  logic [DATA_W-1:0] wdata_i,
    output logic [DATA_W-1:0] rdata_o
);

`ifdef USE_ICS55_SRAM_MACROS
  localparam bit HARD_EN = 1'b1 | USE_HARD_SRAM;
`else
  localparam bit HARD_EN = USE_HARD_SRAM;
`endif

  // Active-low control signals for TMHDSPZ055ABA compiler macros
  logic              ceb_c;
  logic              gweb_c;
  logic [DATA_W-1:0] web_c;
  logic [DATA_W-1:0] rdata_raw_w;

  assign ceb_c = ~ce_i;

`ifdef MOSAIC_ICS55_MUTANT_BAD_WEB
  // NEGATIVE CONTROL: deliberately broken active-high WEB/GWEB polarity
  assign gweb_c = ((DEPTH == 128 && DATA_W == 32) || (DEPTH == 256 && DATA_W == 64))
                ? we_i
                : ~we_i;
  always_comb begin : comb_web_mutant
    for (int unsigned i = 0; i < DATA_W; i = i + 1) begin
      web_c[i] = wmask_i[i >> 3];
    end
  end
`else
  assign gweb_c = ~we_i;
  always_comb begin : comb_web_normal
    for (int unsigned i = 0; i < DATA_W; i = i + 1) begin
      web_c[i] = ~wmask_i[i >> 3];
    end
  end
`endif

  // Note on official vendor bit-write behavioral models (`*.v` under simulation):
  // Default `Q_NO_TOG=1` in bit-write models (`128x64_m4_vt2`, `256x128_m4`,
  // `512x64_m4`, `256x32_m4_lp`) executes a zero-delay blocking `Q_int = Q_tmp`
  // inside `always @(posedge CLK)` before `-> EVQ`, causing an active-region
  // shoot-through race with downstream FFs on back-to-back reads (whereas `_ww`
  // models omit it). Setting `#(.Q_NO_TOG(0))` strictly under simulation
  // (`!SYNTHESIS && !ICS55_SRAM_STUB`) makes `Q` update cleanly via `#Trcqx`
  // without modifying any official PDK file and with zero synthesis impact.
  if (HARD_EN) begin : g_hard_sram
      if ((DEPTH == 128) && (DATA_W == 64)) begin : g_128x64_vt2
        ics55_ecos_sram_128x64_m4_vt2
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
          #(.Q_NO_TOG(0))
`endif
`endif
          u_macro (
            .CLK  (clk_i),
            .CEB  (ceb_c),
            .GWEB (gweb_c),
            .WEB  (web_c),
            .A    (addr_i[6:0]),
            .D    (wdata_i),
            .Q    (rdata_raw_w),
            .MARE (1'b0),
            .MAR  (4'b1000)
        );
      end else if ((DEPTH == 256) && (DATA_W == 128)) begin : g_256x128
        ics55_ecos_sram_256x128_m4
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
          #(.Q_NO_TOG(0))
`endif
`endif
          u_macro (
            .CLK  (clk_i),
            .CEB  (ceb_c),
            .GWEB (gweb_c),
            .WEB  (web_c),
            .A    (addr_i[7:0]),
            .D    (wdata_i),
            .Q    (rdata_raw_w),
            .MARE (1'b0),
            .MAR  (4'b1000)
        );
      end else if ((DEPTH == 512) && (DATA_W == 64)) begin : g_512x64
        ics55_ecos_sram_512x64_m4
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
          #(.Q_NO_TOG(0))
`endif
`endif
          u_macro (
            .CLK  (clk_i),
            .CEB  (ceb_c),
            .GWEB (gweb_c),
            .WEB  (web_c),
            .A    (addr_i[8:0]),
            .D    (wdata_i),
            .Q    (rdata_raw_w),
            .MARE (1'b0),
            .MAR  (4'b1000)
        );
      end else if ((DEPTH == 128) && (DATA_W == 32)) begin : g_128x32_ww
        /* verilator lint_off UNUSEDSIGNAL */
        logic [DATA_W-1:0] unused_web;
        assign unused_web = web_c;
        /* verilator lint_on UNUSEDSIGNAL */
        ics55_ecos_sram_128x32_m4_ww u_macro (
            .CLK  (clk_i),
            .CEB  (ceb_c),
            .GWEB (gweb_c),
            .A    (addr_i[6:0]),
            .D    (wdata_i),
            .Q    (rdata_raw_w),
            .MARE (1'b0),
            .MAR  (4'b1000)
        );
      end else if ((DEPTH == 256) && (DATA_W == 64)) begin : g_256x64_ww
        /* verilator lint_off UNUSEDSIGNAL */
        logic [DATA_W-1:0] unused_web;
        assign unused_web = web_c;
        /* verilator lint_on UNUSEDSIGNAL */
        ics55_ecos_sram_256x64_m4_ww u_macro (
            .CLK  (clk_i),
            .CEB  (ceb_c),
            .GWEB (gweb_c),
            .A    (addr_i[7:0]),
            .D    (wdata_i),
            .Q    (rdata_raw_w),
            .MARE (1'b0),
            .MAR  (4'b1000)
        );
      end else if ((DEPTH == 256) && (DATA_W == 32)) begin : g_256x32_lp
        /* verilator lint_off UNUSEDSIGNAL */
        logic unused_prdyb;
        /* verilator lint_on UNUSEDSIGNAL */
        ics55_ecos_sram_256x32_m4_lp
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
          #(.Q_NO_TOG(0))
`endif
`endif
          u_macro (
            .CLK   (clk_i),
            .CEB   (ceb_c),
            .GWEB  (gweb_c),
            .WEB   (web_c),
            .A     (addr_i[7:0]),
            .D     (wdata_i),
            .Q     (rdata_raw_w),
            .MARE  (1'b0),
            .MAR   (4'b1000),
            .PWD   (1'b0),
            .RET   (1'b0),
            .NAP   (1'b0),
            .PRDYB (unused_prdyb)
        );
      end else begin : g_unsupported_geom
        w4_sram_1rw_ics55_unsupported_geometry u_bad_geom ();
      end
    end else begin : g_behav_sram
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_ctrl;
      assign unused_ctrl = ceb_c ^ gweb_c ^ (^web_c);
      /* verilator lint_on UNUSEDSIGNAL */

      (* ram_style = "block" *) logic [DATA_W-1:0] mem_q [0:DEPTH-1];
      logic [DATA_W-1:0] rdata_q;

      always_ff @(posedge clk_i) begin : ff_sram_1rw
        if (ce_i) begin
          if (we_i) begin
            for (int unsigned i = 0; i < DATA_W; i = i + 1) begin
              if (wmask_i[i >> 3]) begin
                mem_q[addr_i][i] <= wdata_i[i];
              end
            end
          end else begin
            rdata_q <= mem_q[addr_i];
          end
        end
      end

      assign rdata_raw_w = rdata_q;
    end

`ifdef MOSAIC_ICS55_MUTANT_BAD_LAT
  // NEGATIVE CONTROL: deliberately breaks 1-cycle synchronous read latency (+1 cycle)
  logic [DATA_W-1:0] rdata_mut_q;
  always_ff @(posedge clk_i) begin : ff_bad_lat_mutant
    rdata_mut_q <= rdata_raw_w;
  end
  assign rdata_o = rdata_mut_q;
`else
  assign rdata_o = rdata_raw_w;
`endif

endmodule : w4_sram_1rw_ics55

`default_nettype wire
`endif // W4_SRAM_1RW_ICS55_SV_
