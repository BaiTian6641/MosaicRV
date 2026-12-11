// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_icache_32k.sv -- 32 KiB Direct-Mapped L1 Instruction Cache
// (`1024` lines x `32 B` = `4096 x 64b`, `17` GW5A BSRAMs).
//
// Microarchitecture:
//   * Data Array: 4 x (4096 x 16b) synchronous SDPB BSRAM banks = 16 BSRAMs
//     (16-bit width avoids GW5AST `convert_sdp32_36_to_sdp16_18` doubling!).
//   * Tag Array : 1024 x 17b (`adr[31:15]`) synchronous SDPX9B = 1 BSRAM.
//   * Valid Bits: 1024-bit FF vector (`0.7%` FFs) for true 1-cycle synchronous
//     reset and 1-cycle `FENCE.I` flash-invalidation!
//   * Latency   : 1-cycle hit (feeds `CORE_NPIPE` at 0-wait 1.0 IPC directly
//     out of Hardware SPI Flash XIP `0x2000_0000` and DDR3 `0x4000_0000`!).
//   * PMU       : 64-bit `pmu_hits_o` and `pmu_misses_o` counters.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_ICACHE_32K_SV_
`define MCU_ICACHE_32K_SV_

`default_nettype none

module mcu_icache_32k (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        flush_i,

    // Synchronous 1-Cycle Lookup Port (word address = pc[31:3])
    input  logic        rd_en_i,
    input  logic [28:0] rd_adr_i,
    output logic        rd_hit_o,
    output logic [63:0] rd_dat_o,

    // Refill Write Port (4 sequential 64-bit beats per 32-byte line)
    input  logic        wr_en_i,
    input  logic [28:0] wr_adr_i,
    input  logic [63:0] wr_dat_i,
    input  logic        wr_commit_line_i,

    // 64-bit Hardware PMU
    input  logic        pmu_hit_inc_i,
    input  logic        pmu_miss_inc_i,
    output logic [63:0] pmu_hits_o,
    output logic [63:0] pmu_misses_o
);

  // Address breakdown for 32 KiB (1024 lines x 32 B = 4096 x 64b words):
  //   adr_i[28:0] = byte_addr[31:3]
  //   line_idx    = adr_i[11:2] ^ {3'b000, adr_i[18:12]} (XOR-hashed 0..1023)
  //   word_idx    = {line_idx, adr_i[1:0]}               (0..4095)
  //   tag         = adr_i[28:12] (17 bits = byte_addr[31:15], bijective w/ XOR!)
  wire [9:0]  rd_lidx_c = rd_adr_i[11:2] ^ {3'b000, rd_adr_i[18:12]};
  wire [11:0] rd_widx_c = {rd_lidx_c, rd_adr_i[1:0]};
  wire [16:0] rd_tag_c  = rd_adr_i[28:12];

  wire [9:0]  wr_lidx_c = wr_adr_i[11:2] ^ {3'b000, wr_adr_i[18:12]};
  wire [11:0] wr_widx_c = {wr_lidx_c, wr_adr_i[1:0]};
  wire [16:0] wr_tag_c  = wr_adr_i[28:12];

  // 4 x (4096 x 16b) Data BSRAMs (= 16 x SDPB on GW5AST-138B)
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] dat_h0_mem [0:4095];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] dat_h1_mem [0:4095];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] dat_h2_mem [0:4095];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] dat_h3_mem [0:4095];

  // 1024 x 17b Tag BSRAM (= 1 x SDPX9B on GW5AST-138B)
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [16:0] tag_mem    [0:1023];

  logic [15:0] rd_h0_q, rd_h1_q, rd_h2_q, rd_h3_q;
  logic [16:0] rd_tag_mem_q;
  logic [9:0]  rd_lidx_q;
  logic [16:0] rd_tag_req_q;
  logic        rd_clash_q;
  logic [1023:0] valid_q;

  logic [63:0] pmu_hits_q;
  logic [63:0] pmu_misses_q;

  // Unreset synchronous BSRAM arrays
  always_ff @(posedge clk_i) begin : ff_ic_data_bsram
    if (wr_en_i) begin
      dat_h0_mem[wr_widx_c] <= wr_dat_i[15:0];
      dat_h1_mem[wr_widx_c] <= wr_dat_i[31:16];
      dat_h2_mem[wr_widx_c] <= wr_dat_i[47:32];
      dat_h3_mem[wr_widx_c] <= wr_dat_i[63:48];
    end
    if (rd_en_i) begin
      rd_h0_q <= dat_h0_mem[rd_widx_c];
      rd_h1_q <= dat_h1_mem[rd_widx_c];
      rd_h2_q <= dat_h2_mem[rd_widx_c];
      rd_h3_q <= dat_h3_mem[rd_widx_c];
    end
  end

  always_ff @(posedge clk_i) begin : ff_ic_tag_bsram
    if (wr_en_i && wr_commit_line_i) begin
      tag_mem[wr_lidx_c] <= wr_tag_c;
    end
    if (rd_en_i) begin
      rd_tag_mem_q <= tag_mem[rd_lidx_c];
    end
  end

  // Control, 1-Cycle Flash-Invalidate Valid Vector & 64-bit PMUs
  always_ff @(posedge clk_i) begin : ff_ic_ctrl
    if (rst_i) begin
      valid_q      <= 1024'd0;
      rd_lidx_q    <= 10'd0;
      rd_tag_req_q <= 17'd0;
      rd_clash_q   <= 1'b0;
      pmu_hits_q   <= 64'd0;
      pmu_misses_q <= 64'd0;
    end else begin
      if (flush_i) begin
        valid_q <= 1024'd0;
      end else if (wr_en_i) begin
        // Clear valid on beats 0..2 so partial/torn lines can NEVER hit; set valid on beat 3 commit!
        valid_q[wr_lidx_c] <= wr_commit_line_i;
      end

      if (rd_en_i) begin
        rd_lidx_q    <= rd_lidx_c;
        rd_tag_req_q <= rd_tag_c;
        rd_clash_q   <= wr_en_i && (wr_lidx_c == rd_lidx_c);
      end

      if (pmu_hit_inc_i)  pmu_hits_q   <= pmu_hits_q   + 64'd1;
      if (pmu_miss_inc_i) pmu_misses_q <= pmu_misses_q + 64'd1;
    end
  end

  assign rd_hit_o     = !rd_clash_q && valid_q[rd_lidx_q] && (rd_tag_mem_q == rd_tag_req_q);
  assign rd_dat_o     = {rd_h3_q, rd_h2_q, rd_h1_q, rd_h0_q};
  assign pmu_hits_o   = pmu_hits_q;
  assign pmu_misses_o = pmu_misses_q;

endmodule : mcu_icache_32k

`default_nettype wire
`endif // MCU_ICACHE_32K_SV_
