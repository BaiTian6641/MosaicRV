// ============================================================================
// w4_sram_1rw_ihp130.sv -- IHP 130nm BiCMOS Open PDK (ihp-sg13g2) 1RW SRAM
// Wrapper for MosaicRV W4-Chimera-MPU L1I/L1D/Tag/BPU banks.
//
// Under `ifdef USE_IHP_SRAM_MACROS, maps onto IHP SG13G2 single-port SRAM
// macros (`RM_IHPSG13_1P_256x64_c2_bm_bist` / `RM_IHPSG13_1P_512x64_c2_bm_bist`).
// Otherwise elaborates a clean synthesizable single-port 1RW fallback.
// ============================================================================

`ifndef W4_SRAM_1RW_IHP130_SV_
`define W4_SRAM_1RW_IHP130_SV_

`default_nettype none

module w4_sram_1rw_ihp130 #(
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

`ifdef USE_IHP_SRAM_MACROS
  // Expand byte write mask to bit-granularity A_BM expected by RM_IHPSG13_1P_*
  logic [DATA_W-1:0] bit_mask_c;
  always_comb begin : comb_ihp_bm
    for (int unsigned i = 0; i < DATA_W; i = i + 1) begin
      bit_mask_c[i] = wmask_i[i >> 3];
    end
  end

  generate
    if ((DEPTH == 256) && (DATA_W == 64)) begin : gen_ihp_256x64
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
    end else if ((DEPTH == 512) && (DATA_W == 64)) begin : gen_ihp_512x64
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
    end else begin : gen_ihp_unsupported
      $error("w4_sram_1rw_ihp130: unsupported macro geometry DEPTH=%0d DATA_W=%0d", DEPTH, DATA_W);
    end
  endgenerate
`else
  logic [DATA_W-1:0] mem_q [0:DEPTH-1];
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

  assign rdata_o = rdata_q;
`endif

endmodule : w4_sram_1rw_ihp130

`default_nettype wire
`endif // W4_SRAM_1RW_IHP130_SV_
