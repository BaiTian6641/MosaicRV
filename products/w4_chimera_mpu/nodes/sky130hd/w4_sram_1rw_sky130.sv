// ============================================================================
// w4_sram_1rw_sky130.sv -- SkyWater 130nm HD (sky130hd) 1RW SRAM Wrapper for
// MosaicRV W4-Chimera-MPU L1I/L1D/Tag/BPU banks.
//
// Under `ifdef USE_SKY130_SRAM_MACROS, maps cleanly onto OpenRAM Sky130
// macros (`sky130_sram_2kbyte_1rw1r_32x512_8` / `sky130_sram_1kbyte_1rw1r_32x256_8`)
// with byte-write masks. Otherwise elaborates a clean synthesizable single-port
// 1RW synchronous memory fallback (zero async read, zero latches, zero $mod/$div).
// ============================================================================

`ifndef W4_SRAM_1RW_SKY130_SV_
`define W4_SRAM_1RW_SKY130_SV_

`default_nettype none

module w4_sram_1rw_sky130 #(
    parameter int unsigned DEPTH  = 256,
    parameter int unsigned DATA_W = 64,
    localparam int unsigned ADDR_W = (DEPTH <= 1) ? 1 : $clog2(DEPTH),
    localparam int unsigned MASK_W = (DATA_W + 7) / 8
) (
    input  logic              clk_i,
    input  logic              ce_i,       // Active-high chip enable
    input  logic              we_i,       // Active-high write enable
    input  logic [MASK_W-1:0] wmask_i,    // Active-high per-byte write mask
    input  logic [ADDR_W-1:0] addr_i,
    input  logic [DATA_W-1:0] wdata_i,
    output logic [DATA_W-1:0] rdata_o
);

`ifdef USE_SKY130_SRAM_MACROS
  // SkyWater 130nm OpenRAM macro mapping (2 KiB = 512x32, 1 KiB = 256x32).
  // Byte-granularity write masks map directly to wmask0[3:0]; spare R port tied off.
  localparam int unsigned LANES_32 = (DATA_W + 31) / 32;
  generate
    if ((DEPTH == 512) && (DATA_W % 32 == 0)) begin : gen_sky130_2k
      for (genvar b = 0; b < LANES_32; b = b + 1) begin : g_bank
        logic [31:0] dout_unused;
        sky130_sram_2kbyte_1rw1r_32x512_8 u_macro (
            .clk0   (clk_i),
            .csb0   (!ce_i),
            .web0   (!we_i),
            .wmask0 (wmask_i[b*4 +: 4]),
            .addr0  (addr_i[8:0]),
            .din0   (wdata_i[b*32 +: 32]),
            .dout0  (rdata_o[b*32 +: 32]),
            .clk1   (clk_i),
            .csb1   (1'b1),
            .addr1  (9'd0),
            .dout1  (dout_unused)
        );
      end
    end else if ((DEPTH == 256) && (DATA_W % 32 == 0)) begin : gen_sky130_1k
      for (genvar b = 0; b < LANES_32; b = b + 1) begin : g_bank
        logic [31:0] dout_unused;
        sky130_sram_1kbyte_1rw1r_32x256_8 u_macro (
            .clk0   (clk_i),
            .csb0   (!ce_i),
            .web0   (!we_i),
            .wmask0 (wmask_i[b*4 +: 4]),
            .addr0  (addr_i[7:0]),
            .din0   (wdata_i[b*32 +: 32]),
            .dout0  (rdata_o[b*32 +: 32]),
            .clk1   (clk_i),
            .csb1   (1'b1),
            .addr1  (8'd0),
            .dout1  (dout_unused)
        );
      end
    end else begin : gen_sky130_unsupported
      $error("w4_sram_1rw_sky130: unsupported macro geometry DEPTH=%0d DATA_W=%0d", DEPTH, DATA_W);
    end
  endgenerate
`else
  // Clean synthesizable 1RW synchronous SRAM behavioral fallback (SAME_ADDR=1,
  // RD_CLK_ENABLE=1, unreset bulk storage array for zero reset-fanout bloat).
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

endmodule : w4_sram_1rw_sky130

`default_nettype wire
`endif // W4_SRAM_1RW_SKY130_SV_
