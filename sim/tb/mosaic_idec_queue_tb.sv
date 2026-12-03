// Width-independent queue consumer regression: (depth,push,pop) =
// (8,1,1), (8,2,2), (32,2,2), (8,3,3), (8,4,4).
`default_nettype none
/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
`include "mosaic_pkg.sv"
module mosaic_idec_queue_tb (
    input logic clk, rst,
    input logic push_valid [0:4],
    input logic [2:0] push_count [0:4],
    input logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] push_pc [0:4][0:3],
    input logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] push_ctl [0:4][0:3],
    input logic [2:0] push_len [0:4][0:3],
    input logic [31:0] push_bits [0:4][0:3],
    input logic [2:0] pop_count [0:4],
    input logic purge [0:4], hold [0:4],
    output logic push_ready [0:4],
    output logic out_valid [0:4][0:3],
    output logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] out_pc [0:4][0:3],
    output logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] out_ctl [0:4][0:3],
    output logic [2:0] out_len [0:4][0:3],
    output logic [31:0] out_bits [0:4][0:3],
    output logic [5:0] count [0:4],
    output logic full [0:4],
    output logic [15:0] ctl_bits
);
  assign ctl_bits = 16'($bits(mosaic_pkg::decode_ctl_t));
  for (genvar i = 0; i < 5; i++) begin : g_queue
    localparam int W = (i == 0) ? 1 : ((i < 3) ? 2 : i);
    localparam int D = (i == 2) ? 32 : 8;
    localparam int CW = $clog2(W+1);
    logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] pc [0:W-1];
    mosaic_pkg::decode_ctl_t ctl [0:W-1], result_ctl [0:W-1];
    logic [2:0] len [0:W-1];
    logic [31:0] bits [0:W-1];
    logic valid [0:W-1];
    logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] result_pc [0:W-1];
    logic [2:0] result_len [0:W-1];
    logic [31:0] result_bits [0:W-1];
    logic [$clog2(D+1)-1:0] occupancy;
    assign count[i] = 6'(occupancy);
    for (genvar k = 0; k < 4; k++) begin : g_lane
      if (k < W) begin : g_live
        assign pc[k] = push_pc[i][k];
        assign ctl[k] = mosaic_pkg::decode_ctl_t'(push_ctl[i][k]);
        assign len[k] = push_len[i][k];
        assign bits[k] = push_bits[i][k];
        assign out_valid[i][k] = valid[k];
        assign out_pc[i][k] = result_pc[k];
        assign out_ctl[i][k] = result_ctl[k];
        assign out_len[i][k] = result_len[k];
        assign out_bits[i][k] = result_bits[k];
      end else begin : g_unused
        assign out_valid[i][k] = 1'b0;
        assign out_pc[i][k] = '0;
        assign out_ctl[i][k] = '0;
        assign out_len[i][k] = '0;
        assign out_bits[i][k] = '0;
      end
    end
    /* verilator lint_off PINCONNECTEMPTY */
    mosaic_idec_queue #(.DEPTH(D), .PUSH_W(W), .POP_W(W)) u_queue (
        .clk(clk), .rst(rst), .push_valid(push_valid[i]),
        .push_count(CW'(push_count[i])), .push_lane_pc(pc),
        .push_lane_ctl(ctl), .push_lane_len(len), .push_lane_bits(bits),
        .push_ready(push_ready[i]), .pop_count(CW'(pop_count[i])),
        .out_valid(valid), .out_pc(result_pc), .out_ctl(result_ctl),
        .out_len(result_len), .out_bits(result_bits),
        .obs_valid(), .obs_pc(), .obs_ctl(), .obs_len(), .obs_bits(),
        .purge(purge[i]),
        .hold(hold[i]), .count(occupancy), .full(full[i])
    );
    /* verilator lint_on PINCONNECTEMPTY */
  end
endmodule
`default_nettype wire
