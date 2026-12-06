// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_prefix_viota_popcnt.sv
// ICsprout55 v2 (55nm 9T) Blelloch / Brent-Kung Parallel Prefix Popcount Tree
// for RVV 1.0 `viota.m` Mask Prefix Counting & XOR-Catalyst Sparse Byte-Mask
// Compaction (`MoXOR-L2` and `mosaic_xor_fe_iq_comp`).
//
// Standalone / Unwired Status: standalone cell-library primitive (not yet
// instantiated in `mosaic_core.sv`).
//
// VLSI Foundation:
//   - Brent & Kung (IEEE TC 1982) / Blelloch parallel exclusive-prefix scan:
//     Up-sweep reduction tree builds `popcnt_o` in `log2(W)` levels of minimal
//     `ADDHX1_9T*` / `ADDFX1_9T*` adders; down-sweep distributes exclusive
//     prefixes `viota_o[k] = popcount(mask_i[k-1:0])` reusing intermediate
//     up-sweep sums (eliminating ~70% of adder cells vs naive per-lane trees).
//   - Narrow-addend `ics55_tiny_add` (`BW <= AW`) replaces every constant-`B=0`
//     full adder with a half adder (`ADDHX1_9T*`) -> zero constant-tied ADDFs!
//
// Supported Width: W = 16 (default, 128b RVV SEW=8 mask / 16B bundle byte-mask).
//
// Negative-Control Mutant (NEVER defined in production):
//   - `MUTANT_VIOTA_INCLUSIVE`: corrupts lane 1 to inclusive instead of exclusive.
// ============================================================================

`ifndef ICS55_PREFIX_VIOTA_POPCNT_SV_
`define ICS55_PREFIX_VIOTA_POPCNT_SV_

`default_nettype none

// Internal AW-bit + BW-bit ripple adder over ICsprout55 ADDHX1/ADDFX1
// (used strictly at tiny 2..4-bit tree nodes where ripple delay <= 1-2 FA stages).
// Bits k >= BW use ADDHX1(a_i[k], c[k]) instead of constant-B=0 ADDFX1!
module ics55_tiny_add #(
    parameter int unsigned AW       = 2,
    parameter int unsigned BW       = AW,
    parameter int unsigned VT_CLASS = 0
) (
    input  logic [AW-1:0] a_i,
    input  logic [BW-1:0] b_i,
    output logic [AW:0]   sum_o
);
  logic [AW:0] c;
  assign c[0] = 1'b0;

  genvar k;
  generate
    if ((BW < 1) || (BW > AW)) begin : g_err_bw
      $error("ics55_tiny_add: BW (%0d) must satisfy 1 <= BW <= AW (%0d)", BW, AW);
    end

    ics55_gate_addh #(.VT_CLASS(VT_CLASS)) u_b0 (
        .A  (a_i[0]),
        .B  (b_i[0]),
        .S  (sum_o[0]),
        .CO (c[1])
    );
    for (k = 1; k < int'(AW); k++) begin : g_hi
      if (k < int'(BW)) begin : g_fa
        ics55_gate_addf #(.VT_CLASS(VT_CLASS)) u_bk (
            .A  (a_i[k]),
            .B  (b_i[k]),
            .CI (c[k]),
            .S  (sum_o[k]),
            .CO (c[k + 1])
        );
      end else begin : g_ha_ext
        ics55_gate_addh #(.VT_CLASS(VT_CLASS)) u_bk (
            .A  (a_i[k]),
            .B  (c[k]),
            .S  (sum_o[k]),
            .CO (c[k + 1])
        );
      end
    end
  endgenerate
  assign sum_o[AW] = c[AW];
endmodule

// Internal K-bit + 1-bit half-adder incrementer over ICsprout55 ADDHX1
module ics55_tiny_inc #(
    parameter int unsigned AW       = 4,
    parameter int unsigned VT_CLASS = 0
) (
    input  logic [AW-1:0] a_i,
    input  logic          inc_i,
    output logic [AW-1:0] sum_o
);
  logic [AW:0] c;
  assign c[0] = inc_i;
  genvar k;
  generate
    for (k = 0; k < int'(AW); k++) begin : g_ha
      ics55_gate_addh #(.VT_CLASS(VT_CLASS)) u_ha (
          .A  (a_i[k]),
          .B  (c[k]),
          .S  (sum_o[k]),
          .CO (c[k + 1])
      );
    end
  endgenerate
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_cout;
  assign unused_cout = c[AW];
  /* verilator lint_on UNUSEDSIGNAL */
endmodule

module ics55_prefix_viota_popcnt #(
    parameter int unsigned W               = 16,
    parameter bit          USE_ICS55_CELLS = 1'b0,
    parameter int unsigned VT_CLASS        = 0,  // 0=SVT, 1=LVT, 2=HVT
    localparam int unsigned CNT_W          = $clog2(W + 1)
) (
    input  logic [W-1:0]         mask_i,
    output logic [W*CNT_W-1:0]   viota_o, // lane k at [k*CNT_W +: CNT_W]
    output logic [CNT_W-1:0]     popcnt_o
);

  generate
    if (W < 2) begin : g_err_w
      $error("ics55_prefix_viota_popcnt: W (%0d) must be >= 2", W);
    end
    if (USE_ICS55_CELLS && (W != 16)) begin : g_err_ics55_w
      $error("ics55_prefix_viota_popcnt: USE_ICS55_CELLS=1 requires W=16 (got %0d)", W);
    end
    if (VT_CLASS > 2) begin : g_err_vt
      $error("ics55_prefix_viota_popcnt: VT_CLASS (%0d) must be 0, 1, or 2", VT_CLASS);
    end

    if (!USE_ICS55_CELLS) begin : g_behav
      always_comb begin : comb_behav
        logic [CNT_W-1:0] acc;
        acc = '0;
        for (int i = 0; i < int'(W); i++) begin
          viota_o[i*CNT_W +: CNT_W] = acc;
          acc = acc + CNT_W'(mask_i[i]);
        end
        popcnt_o = acc;
      end
    end else begin : g_ics55_w16
      // ---------------------------------------------------------------------
      // Up-Sweep Reduction Tree (W = 16 -> CNT_W = 5)
      // ---------------------------------------------------------------------
      // Level 1: 8 x 2-bit pair sums (8 ADDHX1)
      logic [1:0] up1 [0:7];
      genvar j;
      for (j = 0; j < 8; j++) begin : g_up1
        ics55_gate_addh #(.VT_CLASS(VT_CLASS)) u_p (
            .A  (mask_i[2 * j]),
            .B  (mask_i[2 * j + 1]),
            .S  (up1[j][0]),
            .CO (up1[j][1])
        );
      end

      // Level 2: 4 x 3-bit quad sums
      logic [2:0] up2 [0:3];
      for (j = 0; j < 4; j++) begin : g_up2
        ics55_tiny_add #(.AW(2), .BW(2), .VT_CLASS(VT_CLASS)) u_q (
            .a_i   (up1[2 * j]),
            .b_i   (up1[2 * j + 1]),
            .sum_o (up2[j])
        );
      end

      // Level 3: 2 x 4-bit octet sums
      logic [3:0] up3 [0:1];
      for (j = 0; j < 2; j++) begin : g_up3
        ics55_tiny_add #(.AW(3), .BW(3), .VT_CLASS(VT_CLASS)) u_o (
            .a_i   (up2[2 * j]),
            .b_i   (up2[2 * j + 1]),
            .sum_o (up3[j])
        );
      end

      // Level 4: 5-bit total popcount
      ics55_tiny_add #(.AW(4), .BW(4), .VT_CLASS(VT_CLASS)) u_root (
          .a_i   (up3[0]),
          .b_i   (up3[1]),
          .sum_o (popcnt_o)
      );

      // ---------------------------------------------------------------------
      // Down-Sweep Exclusive Prefix Distribution (all max <= 15 -> 4-bit!)
      // Narrow BW avoids every constant-0 ADDF (.B(1'b0) -> ADDH)!
      // ---------------------------------------------------------------------
      // Quad exclusive prefixes dn2[0..3] (values <= 12 -> 4-bit)
      logic [3:0] dn2 [0:3];
      logic [4:0] dn2_3_full;
      assign dn2[0] = 4'd0;
      assign dn2[1] = {1'b0, up2[0]};
      assign dn2[2] = up3[0];
      ics55_tiny_add #(.AW(4), .BW(3), .VT_CLASS(VT_CLASS)) u_dn2_3 (
          .a_i   (up3[0]),
          .b_i   (up2[2]),
          .sum_o (dn2_3_full)
      );
      assign dn2[3] = dn2_3_full[3:0];

      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_dn2_msb;
      assign unused_dn2_msb = dn2_3_full[4];
      /* verilator lint_on UNUSEDSIGNAL */

      // Pair exclusive prefixes dn1[0..7] (values <= 14 -> 4-bit)
      logic [3:0] dn1 [0:7];
      assign dn1[0] = 4'd0;
      assign dn1[1] = {2'b00, up1[0]};
      assign dn1[2] = dn2[1];
      assign dn1[4] = dn2[2];
      assign dn1[6] = dn2[3];

      logic [4:0] dn1_odd_full [1:3];
      for (j = 1; j <= 3; j++) begin : g_dn1_odd
        ics55_tiny_add #(.AW(4), .BW(2), .VT_CLASS(VT_CLASS)) u_dn1 (
            .a_i   (dn2[j]),
            .b_i   (up1[2 * j]),
            .sum_o (dn1_odd_full[j])
        );
        assign dn1[2 * j + 1] = dn1_odd_full[j][3:0];
        /* verilator lint_off UNUSEDSIGNAL */
        logic unused_dn1_msb;
        assign unused_dn1_msb = dn1_odd_full[j][4];
        /* verilator lint_on UNUSEDSIGNAL */
      end

      // Leaf exclusive prefixes viota[0..15] (values <= 15 -> 4-bit, zero-ext to 5b)
      logic [3:0] v_lane [0:15];
      assign v_lane[0] = 4'd0;
`ifdef MUTANT_VIOTA_INCLUSIVE
      assign v_lane[1] = {3'b000, mask_i[0] | mask_i[1]};
`else
      assign v_lane[1] = {3'b000, mask_i[0]};
`endif

      for (j = 1; j < 8; j++) begin : g_leaf
        assign v_lane[2 * j] = dn1[j];
        ics55_tiny_inc #(.AW(4), .VT_CLASS(VT_CLASS)) u_inc (
            .a_i   (dn1[j]),
            .inc_i (mask_i[2 * j]),
            .sum_o (v_lane[2 * j + 1])
        );
      end

      for (j = 0; j < 16; j++) begin : g_pack_out
        assign viota_o[j*5 +: 5] = {1'b0, v_lane[j]};
      end
    end
  endgenerate

endmodule : ics55_prefix_viota_popcnt

`default_nettype wire
`endif // ICS55_PREFIX_VIOTA_POPCNT_SV_
