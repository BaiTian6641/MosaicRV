// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_sram_1rw_ihp_cmos5l.sv -- IHP 130nm 5-Metal Pure CMOS Open PDK
// (`ihp-sg13cmos5l`, M1-M4 + TopMetal1) Single-Port 1RW SRAM Wrapper for
// MosaicRV W4-Chimera-MPU L1I/L1D/Tag/BPU banks.
//
// UW-Madison ECE 551/552 Teaching Notes:
//   * In physical ASIC flows (OpenROAD / LibreLane), large on-chip SRAM arrays
//     must map onto foundry-compiled 6T bitcell hard macros rather than
//     synthesized flip-flops (which cost ~8-12x area and power per bit).
//   * Official IHP-Open-PDK `ihp-sg13cmos5l/libs.ref/sg13cmos5l_sram` links to
//     the verified IHP 130nm single-port SRAM library (`RM_IHPSG13_1P_*`),
//     which uses bit-granularity write masks (`A_BM[DATA_W-1:0]`). This wrapper
//     expands byte-level `wmask_i` into bit-level `A_BM`, ties off BIST ports
//     cleanly, and asserts `A_DLY = 1'b1` for nominal self-timed sense-amp
//     margin under `ifdef USE_IHP_CMOS5L_SRAM_MACROS.
//   * Without `USE_IHP_CMOS5L_SRAM_MACROS`, it elaborates a latch-free,
//     synthesizable synchronous 1RW behavioral model for RTL lint, Verilator
//     simulation, and generic Yosys read_slang checks.
//
// Strictly R01-compliant, zero $mod/$div/$dlatch, Verilator -Wall &
// slang-tidy clean.
// ============================================================================

`ifndef W4_SRAM_1RW_IHP_CMOS5L_SV_
`define W4_SRAM_1RW_IHP_CMOS5L_SV_

`default_nettype none

module w4_sram_1rw_ihp_cmos5l #(
    parameter int unsigned DEPTH  = 256,
    parameter int unsigned DATA_W = 64,
    localparam int unsigned ADDR_W = (DEPTH <= 1) ? 1 : $clog2(DEPTH),
    localparam int unsigned MASK_W = (DATA_W + 7) / 8
) (
    input  logic              clk_i,
    input  logic              ce_i,
    input  logic              we_i,
    input  logic [MASK_W-1:0] wmask_i,
    input  logic [ADDR_W-1:0] addr_i,
    input  logic [DATA_W-1:0] wdata_i,
    output logic [DATA_W-1:0] rdata_o
);

`ifdef USE_IHP_CMOS5L_SRAM_MACROS
  // Expand byte-enable write mask into bit-granularity A_BM expected by
  // IHP RM_IHPSG13_1P_* single-port SRAM macros.
  logic [DATA_W-1:0] bit_mask_c;
  always_comb begin : comb_ihp_cmos5l_bm
    for (int unsigned i = 0; i < DATA_W; i = i + 1) begin
      bit_mask_c[i] = wmask_i[i >> 3];
    end
  end

  generate
    if ((DEPTH == 256) && (DATA_W == 64)) begin : gen_cmos5l_256x64
      RM_IHPSG13_1P_256x64_c2_bm_bist u_macro (
          .A_CLK      (clk_i),
          .A_MEN      (ce_i),
          .A_WEN      (we_i),
          .A_REN      (ce_i && !we_i),
          .A_ADDR     (addr_i[7:0]),
          .A_DIN      (wdata_i),
          .A_DLY      (1'b1),
          .A_DOUT     (rdata_o),
          .A_BM       (bit_mask_c),
          .A_BIST_EN  (1'b0),
          .A_BIST_CLK (1'b0),
          .A_BIST_MEN (1'b0),
          .A_BIST_WEN (1'b0),
          .A_BIST_REN (1'b0),
          .A_BIST_ADDR(8'd0),
          .A_BIST_DIN (64'd0),
          .A_BIST_BM  (64'd0)
      );
    end else if ((DEPTH == 512) && (DATA_W == 64)) begin : gen_cmos5l_512x64
      RM_IHPSG13_1P_512x64_c2_bm_bist u_macro (
          .A_CLK      (clk_i),
          .A_MEN      (ce_i),
          .A_WEN      (we_i),
          .A_REN      (ce_i && !we_i),
          .A_ADDR     (addr_i[8:0]),
          .A_DIN      (wdata_i),
          .A_DLY      (1'b1),
          .A_DOUT     (rdata_o),
          .A_BM       (bit_mask_c),
          .A_BIST_EN  (1'b0),
          .A_BIST_CLK (1'b0),
          .A_BIST_MEN (1'b0),
          .A_BIST_WEN (1'b0),
          .A_BIST_REN (1'b0),
          .A_BIST_ADDR(9'd0),
          .A_BIST_DIN (64'd0),
          .A_BIST_BM  (64'd0)
      );
    end else if ((DEPTH == 1024) && (DATA_W == 64)) begin : gen_cmos5l_1024x64
      RM_IHPSG13_1P_1024x64_c2_bm_bist u_macro (
          .A_CLK      (clk_i),
          .A_MEN      (ce_i),
          .A_WEN      (we_i),
          .A_REN      (ce_i && !we_i),
          .A_ADDR     (addr_i[9:0]),
          .A_DIN      (wdata_i),
          .A_DLY      (1'b1),
          .A_DOUT     (rdata_o),
          .A_BM       (bit_mask_c),
          .A_BIST_EN  (1'b0),
          .A_BIST_CLK (1'b0),
          .A_BIST_MEN (1'b0),
          .A_BIST_WEN (1'b0),
          .A_BIST_REN (1'b0),
          .A_BIST_ADDR(10'd0),
          .A_BIST_DIN (64'd0),
          .A_BIST_BM  (64'd0)
      );
    end else begin : gen_cmos5l_unsupported
      $error("w4_sram_1rw_ihp_cmos5l: unsupported macro geometry DEPTH=%0d DATA_W=%0d", DEPTH, DATA_W);
    end
  endgenerate
`else
  // Synthesizable synchronous 1RW behavioral fallback (clock-only array writes,
  // no reset loops on bulk memory, zero latches).
  logic [DATA_W-1:0] mem_q [0:DEPTH-1];
  logic [DATA_W-1:0] rdata_q;

  always_ff @(posedge clk_i) begin : ff_sram_1rw_cmos5l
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

  assign rdata_o = rdata_q;
`endif

endmodule : w4_sram_1rw_ihp_cmos5l

`default_nettype wire
`endif // W4_SRAM_1RW_IHP_CMOS5L_SV_
