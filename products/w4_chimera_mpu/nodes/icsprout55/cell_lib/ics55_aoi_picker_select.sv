// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_aoi_picker_select.sv
// ICsprout55 v2 (55nm 9T) Radix-4 Inverting-Tree (`NOR4`/`NOR3`/`NOR2`/
// `NAND4`/`NAND3`/`NAND2`/`INV`) Oldest-First Find-First-2 Priority Picker.
//
// Targets: Out-of-Order Issue Queue (IQ), ROB/Dispatch oldest-first wakeup
// select, and Chimera ParseVM slot arbitration.
// Standalone / Unwired Status: standalone cell-library primitive (not yet
// instantiated in `mosaic_core.sv`).
//
// Academic Foundations:
//   - P. G. Sassone, J. Rupley, E. Brekelbaum, G. H. Loh, B. Black,
//     "Matrix Scheduler Reloaded", ISCA '07 (logarithmic tree-based selection).
//   - M. D. Brown, J. Stark, Y. N. Patt, "Select-Free Instruction Scheduling
//     Logic", MICRO '01.
//
// Structure (`USE_ICS55_CELLS=1`, N=16):
//   - 4-way hierarchical prefix-empty tree (`NOR4` -> `INV/NAND2/3/4` ->
//     `NOR2/3/4`, `NAND2`, `INV`) achieving 3-gate pick1 depth vs 15-stage
//     linear daisy-chain priority encoders, with ZERO constant-tied cells!
//   - Find-second-oldest (`gnt1`) reuses `u_pick0`'s inverted `req_n_o`
//     (zero duplicate `req_i` inverters!) and masks out `gnt0` via a single
//     `NOR2` stage (`req2[i] = ~(req_n[i] | gnt0_oh[i])`) feeding `u_pick1`.
//   - Binary index encoders use 2-level `NOR4` -> `NAND2` trees.
//
// Negative-Control Mutant (NEVER defined in production):
//   - `MUTANT_PICKER_WRONG_PRIO`: swaps priority between lanes 2 and 3.
// ============================================================================

`ifndef ICS55_AOI_PICKER_SELECT_SV_
`define ICS55_AOI_PICKER_SELECT_SV_

`default_nettype none

// Internal 16-entry 3-gate-depth radix-4 inverting-tree find-first-1 picker
module ics55_pick1_16 #(
    parameter int unsigned VT_CLASS = 1 // LVT critical-path default
) (
    input  logic [15:0] req_i,
    output logic [15:0] req_n_o,
    output logic        valid_o,
    output logic [15:0] gnt_oh_o,
    output logic [3:0]  gnt_idx_o
);
  logic [15:0] req_n;
  logic [3:0]  grp_empty; // 1 when all 4 reqs in group are 0
  logic [3:1]  grp_blk;   // 1 when any older group has a request (group 0 never blocked)

  assign req_n_o = req_n;

  genvar i, g;
  generate
    for (i = 0; i < 16; i++) begin : g_inv
      ics55_gate_inv #(.VT_CLASS(VT_CLASS)) u_in (
          .A (req_i[i]),
          .Y (req_n[i])
      );
    end

    // Level 1: 4-entry group emptiness via NOR4X1
    for (g = 0; g < 4; g++) begin : g_grp
      ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_ge (
          .A (req_i[4*g + 0]),
          .B (req_i[4*g + 1]),
          .C (req_i[4*g + 2]),
          .D (req_i[4*g + 3]),
          .Y (grp_empty[g])
      );
    end

    // Level 2: Group blocking & global valid via INV/NAND2/NAND3/NAND4
    ics55_gate_inv #(.VT_CLASS(VT_CLASS)) u_blk1 (
        .A (grp_empty[0]),
        .Y (grp_blk[1])
    );
    ics55_gate_nand2 #(.VT_CLASS(VT_CLASS)) u_blk2 (
        .A (grp_empty[0]),
        .B (grp_empty[1]),
        .Y (grp_blk[2])
    );
    ics55_gate_nand3 #(.VT_CLASS(VT_CLASS)) u_blk3 (
        .A (grp_empty[0]),
        .B (grp_empty[1]),
        .C (grp_empty[2]),
        .Y (grp_blk[3])
    );
    ics55_gate_nand4 #(.VT_CLASS(VT_CLASS)) u_any (
        .A (grp_empty[0]),
        .B (grp_empty[1]),
        .C (grp_empty[2]),
        .D (grp_empty[3]),
        .Y (valid_o)
    );

    // Level 3: Per-lane one-hot grants with zero constant-tied gate inputs
    // Group 0 has no older group (grp_blk[0] == 0 identically)
    assign gnt_oh_o[0] = req_i[0];
    ics55_gate_nor2 #(.VT_CLASS(VT_CLASS)) u_g0_1 (
        .A (req_n[1]),
        .B (req_i[0]),
        .Y (gnt_oh_o[1])
    );
`ifdef MUTANT_PICKER_WRONG_PRIO
    // Mutant: prioritize lane 3 over lane 2 in group 0
    ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_g0_2_m (
        .A (req_n[2]),
        .B (req_i[0]),
        .C (req_i[1]),
        .D (req_i[3]),
        .Y (gnt_oh_o[2])
    );
    ics55_gate_nor3 #(.VT_CLASS(VT_CLASS)) u_g0_3_m (
        .A (req_n[3]),
        .B (req_i[0]),
        .C (req_i[1]),
        .Y (gnt_oh_o[3])
    );
`else
    ics55_gate_nor3 #(.VT_CLASS(VT_CLASS)) u_g0_2 (
        .A (req_n[2]),
        .B (req_i[0]),
        .C (req_i[1]),
        .Y (gnt_oh_o[2])
    );
    ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_g0_3 (
        .A (req_n[3]),
        .B (req_i[0]),
        .C (req_i[1]),
        .D (req_i[2]),
        .Y (gnt_oh_o[3])
    );
`endif

    // Groups 1..3: gated by grp_blk[g]
    for (g = 1; g < 4; g++) begin : g_lane
      localparam int B = 4 * g;
      logic prev3_empty;
      logic n_r3_p3;

      // Lane 0: req[0] & ~grp_blk
      ics55_gate_nor2 #(.VT_CLASS(VT_CLASS)) u_g0 (
          .A (req_n[B + 0]),
          .B (grp_blk[g]),
          .Y (gnt_oh_o[B + 0])
      );
      // Lane 1: req[1] & ~req[0] & ~grp_blk
      ics55_gate_nor3 #(.VT_CLASS(VT_CLASS)) u_g1 (
          .A (req_n[B + 1]),
          .B (req_i[B + 0]),
          .C (grp_blk[g]),
          .Y (gnt_oh_o[B + 1])
      );
      // Lane 2: req[2] & ~req[0] & ~req[1] & ~grp_blk
      ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_g2 (
          .A (req_n[B + 2]),
          .B (req_i[B + 0]),
          .C (req_i[B + 1]),
          .D (grp_blk[g]),
          .Y (gnt_oh_o[B + 2])
      );
      // Lane 3: req[3] & ~(req[0]|req[1]|req[2]) & ~grp_blk
      ics55_gate_nor3 #(.VT_CLASS(VT_CLASS)) u_p3e (
          .A (req_i[B + 0]),
          .B (req_i[B + 1]),
          .C (req_i[B + 2]),
          .Y (prev3_empty)
      );
      ics55_gate_nand2 #(.VT_CLASS(VT_CLASS)) u_r3p3 (
          .A (req_i[B + 3]),
          .B (prev3_empty),
          .Y (n_r3_p3)
      );
      ics55_gate_nor2 #(.VT_CLASS(VT_CLASS)) u_g3 (
          .A (n_r3_p3),
          .B (grp_blk[g]),
          .Y (gnt_oh_o[B + 3])
      );
    end

    // 2-level NOR4 -> NAND2 16-to-4 one-hot -> binary index encoder
    logic b0_lo_n, b0_hi_n;
    ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_b0l (.A(gnt_oh_o[1]),  .B(gnt_oh_o[3]),  .C(gnt_oh_o[5]),  .D(gnt_oh_o[7]),  .Y(b0_lo_n));
    ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_b0h (.A(gnt_oh_o[9]),  .B(gnt_oh_o[11]), .C(gnt_oh_o[13]), .D(gnt_oh_o[15]), .Y(b0_hi_n));
    ics55_gate_nand2 #(.VT_CLASS(VT_CLASS)) u_b0 (.A(b0_lo_n), .B(b0_hi_n), .Y(gnt_idx_o[0]));

    logic b1_lo_n, b1_hi_n;
    ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_b1l (.A(gnt_oh_o[2]),  .B(gnt_oh_o[3]),  .C(gnt_oh_o[6]),  .D(gnt_oh_o[7]),  .Y(b1_lo_n));
    ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_b1h (.A(gnt_oh_o[10]), .B(gnt_oh_o[11]), .C(gnt_oh_o[14]), .D(gnt_oh_o[15]), .Y(b1_hi_n));
    ics55_gate_nand2 #(.VT_CLASS(VT_CLASS)) u_b1 (.A(b1_lo_n), .B(b1_hi_n), .Y(gnt_idx_o[1]));

    logic b2_lo_n, b2_hi_n;
    ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_b2l (.A(gnt_oh_o[4]),  .B(gnt_oh_o[5]),  .C(gnt_oh_o[6]),  .D(gnt_oh_o[7]),  .Y(b2_lo_n));
    ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_b2h (.A(gnt_oh_o[12]), .B(gnt_oh_o[13]), .C(gnt_oh_o[14]), .D(gnt_oh_o[15]), .Y(b2_hi_n));
    ics55_gate_nand2 #(.VT_CLASS(VT_CLASS)) u_b2 (.A(b2_lo_n), .B(b2_hi_n), .Y(gnt_idx_o[2]));

    logic b3_lo_n, b3_hi_n;
    ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_b3l (.A(gnt_oh_o[8]),  .B(gnt_oh_o[9]),  .C(gnt_oh_o[10]), .D(gnt_oh_o[11]), .Y(b3_lo_n));
    ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_b3h (.A(gnt_oh_o[12]), .B(gnt_oh_o[13]), .C(gnt_oh_o[14]), .D(gnt_oh_o[15]), .Y(b3_hi_n));
    ics55_gate_nand2 #(.VT_CLASS(VT_CLASS)) u_b3 (.A(b3_lo_n), .B(b3_hi_n), .Y(gnt_idx_o[3]));
  endgenerate
endmodule

module ics55_aoi_picker_select #(
    parameter int unsigned N               = 16,
    parameter bit          USE_ICS55_CELLS = 1'b0,
    parameter int unsigned VT_CLASS        = 1,  // 1=LVT default for critical wakeup-select
    localparam int unsigned IDX_W          = $clog2(N)
) (
    input  logic [N-1:0]     req_i,

    output logic             any_req_o,
    output logic             gnt0_valid_o,
    output logic [N-1:0]     gnt0_oh_o,
    output logic [IDX_W-1:0] gnt0_idx_o,

    output logic             gnt1_valid_o,
    output logic [N-1:0]     gnt1_oh_o,
    output logic [IDX_W-1:0] gnt1_idx_o
);

  generate
    if (N < 2) begin : g_err_n
      $error("ics55_aoi_picker_select: N (%0d) must be >= 2", N);
    end
    if (USE_ICS55_CELLS && (N != 16)) begin : g_err_ics55_n
      $error("ics55_aoi_picker_select: USE_ICS55_CELLS=1 requires N=16 (got %0d)", N);
    end
    if (VT_CLASS > 2) begin : g_err_vt
      $error("ics55_aoi_picker_select: VT_CLASS (%0d) must be 0, 1, or 2", VT_CLASS);
    end

    if (!USE_ICS55_CELLS) begin : g_behav
      always_comb begin : comb_behav
        logic [N-1:0] rem;
        any_req_o    = |req_i;
        gnt0_valid_o = 1'b0;
        gnt0_oh_o    = '0;
        gnt0_idx_o   = '0;
        gnt1_valid_o = 1'b0;
        gnt1_oh_o    = '0;
        gnt1_idx_o   = '0;

        for (int i = 0; i < int'(N); i++) begin
          if (!gnt0_valid_o && req_i[i]) begin
            gnt0_valid_o = 1'b1;
            gnt0_oh_o[i] = 1'b1;
            gnt0_idx_o   = IDX_W'(i);
          end
        end

        rem = req_i & ~gnt0_oh_o;
        for (int i = 0; i < int'(N); i++) begin
          if (!gnt1_valid_o && rem[i]) begin
            gnt1_valid_o = 1'b1;
            gnt1_oh_o[i] = 1'b1;
            gnt1_idx_o   = IDX_W'(i);
          end
        end
      end
    end else begin : g_ics55_n16
      // Picker 0 (oldest ready entry); exports req_n directly (no double inversion!)
      logic [15:0] req_n;
      ics55_pick1_16 #(.VT_CLASS(VT_CLASS)) u_pick0 (
          .req_i     (req_i),
          .req_n_o   (req_n),
          .valid_o   (gnt0_valid_o),
          .gnt_oh_o  (gnt0_oh_o),
          .gnt_idx_o (gnt0_idx_o)
      );
      assign any_req_o = gnt0_valid_o;

      // Mask out Picker 0 winner via single NOR2 stage (no constant-tied AOI21!):
      // req2[i] = req[i] & ~gnt0[i] = ~(req_n[i] | gnt0_oh[i])
      logic [15:0] req2;
      genvar i;
      for (i = 0; i < 16; i++) begin : g_mask
        ics55_gate_nor2 #(.VT_CLASS(VT_CLASS)) u_m (
            .A (req_n[i]),
            .B (gnt0_oh_o[i]),
            .Y (req2[i])
        );
      end

      // Picker 1 (second-oldest ready entry)
      /* verilator lint_off UNUSEDSIGNAL */
      logic [15:0] unused_req2_n;
      /* verilator lint_on UNUSEDSIGNAL */
      ics55_pick1_16 #(.VT_CLASS(VT_CLASS)) u_pick1 (
          .req_i     (req2),
          .req_n_o   (unused_req2_n),
          .valid_o   (gnt1_valid_o),
          .gnt_oh_o  (gnt1_oh_o),
          .gnt_idx_o (gnt1_idx_o)
      );
    end
  endgenerate

endmodule : ics55_aoi_picker_select

`default_nettype wire
`endif // ICS55_AOI_PICKER_SELECT_SV_
