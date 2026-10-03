// Simulation wrapper for CASE=idec_queue.depth_and_push.
//
// Built and driven by the Verilator harness; see tools/run_unit.py.
// Three independent `mosaic_idec_queue` instances under a common clock and
// reset, each with its own stimulus and observation ports:
//
//   u_d8w1   DEPTH=8,  PUSH_W=1  -- the one-lane push the queue always had
//   u_d8w2   DEPTH=8,  PUSH_W=2  -- a two-lane group against a shallow,
//                                    power-of-two depth
//   u_d32w2  DEPTH=32, PUSH_W=2  -- a two-lane group against the generated
//                                    default depth, where the occupancy counter
//                                    is six bits and wraps nowhere near full
//
// The C++ driver (sim/unit/tb_idec_queue.cpp) drives all three in the same
// cycle with the same-shaped stimulus but independently tracked shadow models,
// so a bug that only appears at one depth or one push width cannot hide behind
// the others.
//
// The push payload is exposed as plain flattened `logic` vectors, so the C++
// side never has to know `mosaic_pkg::decode_ctl_t`'s layout: the wrapper
// rebuilds the unpacked arrays with `decode_ctl_t'()` casts on the way in and
// reads the output control words back out as flat vectors. This is the only
// logic the wrapper contains -- it generates no clock, no reset and no stimulus,
// and it owns no result reporting; per sim/common/sim_common.h.

`default_nettype none

`include "mosaic_cfg_pkg.svh"
`include "mosaic_pkg.sv"

module mosaic_idec_queue_tb (
    input  wire  logic clk,
    input  wire  logic rst,

    // ---- mosaic_idec_queue DEPTH=8, PUSH_W=1 --------------------------------
    input  wire  logic                                 d8w1_push_valid,
    input  wire  logic [0:0]                           d8w1_push_count,
    input  wire  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] d8w1_push_lane_pc0,
    input  wire  logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] d8w1_push_lane_ctl0,
    input  wire  logic [2:0]                           d8w1_push_lane_len0,
    input  wire  logic [31:0]                          d8w1_push_lane_bits0,
    output wire  logic                                 d8w1_push_ready,
    input  wire  logic [1:0]                           d8w1_pop_count,
    output wire  logic                                 d8w1_out0_valid,
    output wire  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] d8w1_out0_pc,
    output wire  logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] d8w1_out0_ctl,
    output wire  logic [2:0]                           d8w1_out0_len,
    output wire  logic [31:0]                          d8w1_out0_bits,
    output wire  logic                                 d8w1_out1_valid,
    output wire  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] d8w1_out1_pc,
    output wire  logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] d8w1_out1_ctl,
    output wire  logic [2:0]                           d8w1_out1_len,
    output wire  logic [31:0]                          d8w1_out1_bits,
    input  wire  logic                                 d8w1_purge,
    input  wire  logic                                 d8w1_hold,
    output wire  logic [7:0]                           d8w1_count,
    output wire  logic                                 d8w1_full,

    // ---- mosaic_idec_queue DEPTH=8, PUSH_W=2 --------------------------------
    input  wire  logic                                 d8w2_push_valid,
    input  wire  logic [1:0]                           d8w2_push_count,
    input  wire  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] d8w2_push_lane_pc0,
    input  wire  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] d8w2_push_lane_pc1,
    input  wire  logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] d8w2_push_lane_ctl0,
    input  wire  logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] d8w2_push_lane_ctl1,
    input  wire  logic [2:0]                           d8w2_push_lane_len0,
    input  wire  logic [2:0]                           d8w2_push_lane_len1,
    input  wire  logic [31:0]                          d8w2_push_lane_bits0,
    input  wire  logic [31:0]                          d8w2_push_lane_bits1,
    output wire  logic                                 d8w2_push_ready,
    input  wire  logic [1:0]                           d8w2_pop_count,
    output wire  logic                                 d8w2_out0_valid,
    output wire  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] d8w2_out0_pc,
    output wire  logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] d8w2_out0_ctl,
    output wire  logic [2:0]                           d8w2_out0_len,
    output wire  logic [31:0]                          d8w2_out0_bits,
    output wire  logic                                 d8w2_out1_valid,
    output wire  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] d8w2_out1_pc,
    output wire  logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] d8w2_out1_ctl,
    output wire  logic [2:0]                           d8w2_out1_len,
    output wire  logic [31:0]                          d8w2_out1_bits,
    input  wire  logic                                 d8w2_purge,
    input  wire  logic                                 d8w2_hold,
    output wire  logic [7:0]                           d8w2_count,
    output wire  logic                                 d8w2_full,

    // ---- mosaic_idec_queue DEPTH=32, PUSH_W=2 -------------------------------
    input  wire  logic                                 d32w2_push_valid,
    input  wire  logic [1:0]                           d32w2_push_count,
    input  wire  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] d32w2_push_lane_pc0,
    input  wire  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] d32w2_push_lane_pc1,
    input  wire  logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] d32w2_push_lane_ctl0,
    input  wire  logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] d32w2_push_lane_ctl1,
    input  wire  logic [2:0]                           d32w2_push_lane_len0,
    input  wire  logic [2:0]                           d32w2_push_lane_len1,
    input  wire  logic [31:0]                          d32w2_push_lane_bits0,
    input  wire  logic [31:0]                          d32w2_push_lane_bits1,
    output wire  logic                                 d32w2_push_ready,
    input  wire  logic [1:0]                           d32w2_pop_count,
    output wire  logic                                 d32w2_out0_valid,
    output wire  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] d32w2_out0_pc,
    output wire  logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] d32w2_out0_ctl,
    output wire  logic [2:0]                           d32w2_out0_len,
    output wire  logic [31:0]                          d32w2_out0_bits,
    output wire  logic                                 d32w2_out1_valid,
    output wire  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] d32w2_out1_pc,
    output wire  logic [$bits(mosaic_pkg::decode_ctl_t)-1:0] d32w2_out1_ctl,
    output wire  logic [2:0]                           d32w2_out1_len,
    output wire  logic [31:0]                          d32w2_out1_bits,
    input  wire  logic                                 d32w2_purge,
    input  wire  logic                                 d32w2_hold,
    output wire  logic [7:0]                           d32w2_count,
    output wire  logic                                 d32w2_full
);

  // Output control words are struct ports on the DUT; read them into struct
  // nets and flatten them, so the C++ side sees a plain vector.
  mosaic_pkg::decode_ctl_t d8w1_out0_ctl_w;
  mosaic_pkg::decode_ctl_t d8w1_out1_ctl_w;
  mosaic_pkg::decode_ctl_t d8w2_out0_ctl_w;
  mosaic_pkg::decode_ctl_t d8w2_out1_ctl_w;
  mosaic_pkg::decode_ctl_t d32w2_out0_ctl_w;
  mosaic_pkg::decode_ctl_t d32w2_out1_ctl_w;

  // `count` is exposed as a fixed 8-bit observation vector; the DUT's counter is
  // narrower (4 bits at DEPTH=8, 6 at DEPTH=32), so read the exact width and
  // zero-extend for the C++ side.
  logic [3:0] d8w1_count_n;
  logic [3:0] d8w2_count_n;
  logic [5:0] d32w2_count_n;

  assign d8w1_count  = {4'b0, d8w1_count_n};
  assign d8w2_count  = {4'b0, d8w2_count_n};
  assign d32w2_count = {2'b0, d32w2_count_n};

  assign d8w1_out0_ctl  = d8w1_out0_ctl_w;
  assign d8w1_out1_ctl  = d8w1_out1_ctl_w;
  assign d8w2_out0_ctl  = d8w2_out0_ctl_w;
  assign d8w2_out1_ctl  = d8w2_out1_ctl_w;
  assign d32w2_out0_ctl = d32w2_out0_ctl_w;
  assign d32w2_out1_ctl = d32w2_out1_ctl_w;

  mosaic_idec_queue #(
      .DEPTH (8),
      .PUSH_W(1)
  ) u_d8w1 (
      .clk           (clk),
      .rst           (rst),
      .push_valid    (d8w1_push_valid),
      .push_count    (d8w1_push_count),
      .push_lane_pc  ('{d8w1_push_lane_pc0}),
      .push_lane_ctl ('{mosaic_pkg::decode_ctl_t'(d8w1_push_lane_ctl0)}),
      .push_lane_len ('{d8w1_push_lane_len0}),
      .push_lane_bits('{d8w1_push_lane_bits0}),
      .push_ready    (d8w1_push_ready),
      .pop_count     (d8w1_pop_count),
      .out0_valid    (d8w1_out0_valid),
      .out0_pc       (d8w1_out0_pc),
      .out0_ctl      (d8w1_out0_ctl_w),
      .out0_len      (d8w1_out0_len),
      .out0_bits     (d8w1_out0_bits),
      .out1_valid    (d8w1_out1_valid),
      .out1_pc       (d8w1_out1_pc),
      .out1_ctl      (d8w1_out1_ctl_w),
      .out1_len      (d8w1_out1_len),
      .out1_bits     (d8w1_out1_bits),
      .purge         (d8w1_purge),
      .hold          (d8w1_hold),
      .count         (d8w1_count_n),
      .full          (d8w1_full)
  );

  mosaic_idec_queue #(
      .DEPTH (8),
      .PUSH_W(2)
  ) u_d8w2 (
      .clk           (clk),
      .rst           (rst),
      .push_valid    (d8w2_push_valid),
      .push_count    (d8w2_push_count),
      .push_lane_pc  ('{d8w2_push_lane_pc0, d8w2_push_lane_pc1}),
      .push_lane_ctl ('{mosaic_pkg::decode_ctl_t'(d8w2_push_lane_ctl0),
                       mosaic_pkg::decode_ctl_t'(d8w2_push_lane_ctl1)}),
      .push_lane_len ('{d8w2_push_lane_len0, d8w2_push_lane_len1}),
      .push_lane_bits('{d8w2_push_lane_bits0, d8w2_push_lane_bits1}),
      .push_ready    (d8w2_push_ready),
      .pop_count     (d8w2_pop_count),
      .out0_valid    (d8w2_out0_valid),
      .out0_pc       (d8w2_out0_pc),
      .out0_ctl      (d8w2_out0_ctl_w),
      .out0_len      (d8w2_out0_len),
      .out0_bits     (d8w2_out0_bits),
      .out1_valid    (d8w2_out1_valid),
      .out1_pc       (d8w2_out1_pc),
      .out1_ctl      (d8w2_out1_ctl_w),
      .out1_len      (d8w2_out1_len),
      .out1_bits     (d8w2_out1_bits),
      .purge         (d8w2_purge),
      .hold          (d8w2_hold),
      .count         (d8w2_count_n),
      .full          (d8w2_full)
  );

  mosaic_idec_queue #(
      .DEPTH (32),
      .PUSH_W(2)
  ) u_d32w2 (
      .clk           (clk),
      .rst           (rst),
      .push_valid    (d32w2_push_valid),
      .push_count    (d32w2_push_count),
      .push_lane_pc  ('{d32w2_push_lane_pc0, d32w2_push_lane_pc1}),
      .push_lane_ctl ('{mosaic_pkg::decode_ctl_t'(d32w2_push_lane_ctl0),
                       mosaic_pkg::decode_ctl_t'(d32w2_push_lane_ctl1)}),
      .push_lane_len ('{d32w2_push_lane_len0, d32w2_push_lane_len1}),
      .push_lane_bits('{d32w2_push_lane_bits0, d32w2_push_lane_bits1}),
      .push_ready    (d32w2_push_ready),
      .pop_count     (d32w2_pop_count),
      .out0_valid    (d32w2_out0_valid),
      .out0_pc       (d32w2_out0_pc),
      .out0_ctl      (d32w2_out0_ctl_w),
      .out0_len      (d32w2_out0_len),
      .out0_bits     (d32w2_out0_bits),
      .out1_valid    (d32w2_out1_valid),
      .out1_pc       (d32w2_out1_pc),
      .out1_ctl      (d32w2_out1_ctl_w),
      .out1_len      (d32w2_out1_len),
      .out1_bits     (d32w2_out1_bits),
      .purge         (d32w2_purge),
      .hold          (d32w2_hold),
      .count         (d32w2_count_n),
      .full          (d32w2_full)
  );

endmodule : mosaic_idec_queue_tb

`default_nettype wire
