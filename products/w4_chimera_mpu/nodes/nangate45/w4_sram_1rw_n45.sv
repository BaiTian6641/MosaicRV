// ============================================================================
// w4_sram_1rw_n45.sv -- Nangate45 (FreePDK45 45nm) 1RW SRAM Wrapper for
// MosaicRV W4-Chimera-MPU L1I/L1D/Tag/BPU banks.
//
// Under `ifdef USE_NANGATE45_SRAM_MACROS, maps cleanly to ORFS `fakeram45_*`
// 1RW SRAM macros (`fakeram45_256x64` / `fakeram45_512x64` / `fakeram45_128x64`).
// Otherwise elaborates a clean synthesizable single-port 1RW fallback.
// ============================================================================

`ifndef W4_SRAM_1RW_N45_SV_
`define W4_SRAM_1RW_N45_SV_

`default_nettype none

module w4_sram_1rw_n45 #(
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

`ifdef USE_NANGATE45_SRAM_MACROS
  generate
    if ((DEPTH == 512) && (DATA_W == 64)) begin : gen_n45_512x64
      fakeram45_512x64 u_macro (
          .clk     (clk_i),
          .ce_in   (ce_i),
          .we_in   (we_i),
          .w_mask_in(wmask_i),
          .addr_in (addr_i[8:0]),
          .wd_in   (wdata_i),
          .rd_out  (rdata_o)
      );
    end else if ((DEPTH == 256) && (DATA_W == 64)) begin : gen_n45_256x64
      fakeram45_256x64 u_macro (
          .clk     (clk_i),
          .ce_in   (ce_i),
          .we_in   (we_i),
          .w_mask_in(wmask_i),
          .addr_in (addr_i[7:0]),
          .wd_in   (wdata_i),
          .rd_out  (rdata_o)
      );
    end else if ((DEPTH == 128) && (DATA_W == 64)) begin : gen_n45_128x64
      fakeram45_128x64 u_macro (
          .clk     (clk_i),
          .ce_in   (ce_i),
          .we_in   (we_i),
          .w_mask_in(wmask_i),
          .addr_in (addr_i[6:0]),
          .wd_in   (wdata_i),
          .rd_out  (rdata_o)
      );
    end else begin : gen_n45_unsupported
      $error("w4_sram_1rw_n45: unsupported macro geometry DEPTH=%0d DATA_W=%0d", DEPTH, DATA_W);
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

endmodule : w4_sram_1rw_n45

`default_nettype wire
`endif // W4_SRAM_1RW_N45_SV_
