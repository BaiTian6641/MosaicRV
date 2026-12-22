// SPDX-License-Identifier: Apache-2.0
// pio_fifo.sv - First-Word-Fall-Through FIFO with RP2350-inspired Random-Access
//               Register-File Indexed Read/Write (HyperPIO-TT v2.1, DEPTH=4).

module pio_fifo #(
  parameter int unsigned DEPTH        = 4,
  parameter int unsigned DATA_W       = 32,
  parameter bit          HAS_IDX_PORT = 1'b1,
  localparam int unsigned PTR_W = (DEPTH <= 2) ? 1 : $clog2(DEPTH),
  localparam int unsigned CNT_W = $clog2(DEPTH + 1)
) (
  input  logic              clk_i,
  input  logic              rst_ni,
  input  logic              clr_i,

  input  logic              push_i,
  input  logic [DATA_W-1:0] wdata_i,
  input  logic              pop_i,
  output logic [DATA_W-1:0] rdata_o,

  // Random-Access RegFile ports (RFGET / RFPUT)
  input  logic [PTR_W-1:0]  idx_raddr_i,
  output logic [DATA_W-1:0] idx_rdata_o,
  input  logic              idx_we_i,
  input  logic [PTR_W-1:0]  idx_waddr_i,
  input  logic [DATA_W-1:0] idx_wdata_i,

  output logic              empty_o,
  output logic              full_o,
  output logic [CNT_W-1:0]  level_o
);

  logic [DATA_W-1:0] mem_q [DEPTH];
  logic [PTR_W-1:0]  wp_q, rp_q;
  logic [CNT_W-1:0]  cnt_q;

  assign empty_o     = (cnt_q == '0);
  assign full_o      = (cnt_q == CNT_W'(DEPTH));
  assign level_o     = cnt_q;
  assign rdata_o     = mem_q[rp_q];
  assign idx_rdata_o = HAS_IDX_PORT ? mem_q[idx_raddr_i] : '0;
  wire _unused_idx_p = HAS_IDX_PORT ? 1'b0 : &{1'b0, idx_raddr_i, idx_we_i, idx_waddr_i, idx_wdata_i};

  wire do_push = push_i && (!full_o || pop_i);
  wire do_pop  = pop_i  && !empty_o;

  function automatic logic [PTR_W-1:0] inc(input logic [PTR_W-1:0] p);
    return (p == PTR_W'(DEPTH - 1)) ? '0 : p + 1'b1;
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wp_q  <= '0;
      rp_q  <= '0;
      cnt_q <= '0;
    end else if (clr_i) begin
      wp_q  <= '0;
      rp_q  <= '0;
      cnt_q <= '0;
    end else begin
      if (do_push) wp_q <= inc(wp_q);
      if (do_pop)  rp_q <= inc(rp_q);
      cnt_q <= cnt_q + CNT_W'(do_push) - CNT_W'(do_pop);
    end
  end

  // Data array has no async reset; single factored write port avoids dual $memwr mux trees
  wire                  mem_we    = do_push || (HAS_IDX_PORT && idx_we_i);
  wire [PTR_W-1:0]      mem_waddr = do_push ? wp_q    : idx_waddr_i;
  wire [DATA_W-1:0]     mem_wdata = do_push ? wdata_i : idx_wdata_i;

  always_ff @(posedge clk_i) begin
    if (mem_we) mem_q[mem_waddr] <= mem_wdata;
  end

endmodule : pio_fifo
