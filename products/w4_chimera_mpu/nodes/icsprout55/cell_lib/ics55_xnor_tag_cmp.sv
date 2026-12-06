// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_xnor_tag_cmp.sv
// ICsprout55 v2 (55nm 9T) Wide 64b-90b `XNOR2` + Balanced Alternating
// `NAND4`/`NOR4` Static-CMOS Compound Tag Comparator Tree.
//
// Targets: Tile-L0, L1I/L1D, TLB, and Chimera uOp-Cache 0-wait tag lookup.
//
// Structure (`USE_ICS55_CELLS=1`):
//   - Stage 0: TAG_W parallel `XNOR2X1_9T*` bitwise equality gates.
//   - Stage 1: `NAND4X1_9T*` (4-bit groups -> active-low mismatch).
//   - Stage 2: `NOR4X1_9T*`  (16-bit groups -> active-high match).
//   - Stage 3: `NAND4X1_9T*` (64-bit groups -> active-low mismatch).
//   - Stage 4: `NOR2X1_9T*` (TAG_W<=64) or `NOR3X1_9T*` (65<=TAG_W<=128)
//              combining group mismatch with `~valid_i`.
//   Total critical path for 64-bit OR 90-bit tag + valid: ONLY 5 gate levels
//   with ZERO redundant intermediate inverters!
//
// Negative-Control Mutant (NEVER defined in production):
//   - `MUTANT_TAG_MASK_BIT`: forces MSB bit-compare match to 1'b1.
// ============================================================================

`ifndef ICS55_XNOR_TAG_CMP_SV_
`define ICS55_XNOR_TAG_CMP_SV_

`default_nettype none

module ics55_xnor_tag_cmp #(
    parameter int unsigned TAG_W           = 64, // Supports 1..128 (64b & 90b primary)
    parameter bit          USE_ICS55_CELLS = 1'b0,
    parameter int unsigned VT_CLASS        = 1   // 1=LVT default for 0-wait tag lookup
) (
    input  logic [TAG_W-1:0] tag_a_i,
    input  logic [TAG_W-1:0] tag_b_i,
    input  logic             valid_i,
    output logic             match_o
);

  generate
    if ((TAG_W < 1) || (TAG_W > 128)) begin : g_err_tag_w
      $error("ics55_xnor_tag_cmp: TAG_W (%0d) must be in 1..128", TAG_W);
    end
    if (VT_CLASS > 2) begin : g_err_vt
      $error("ics55_xnor_tag_cmp: VT_CLASS (%0d) must be 0, 1, or 2", VT_CLASS);
    end

    if (!USE_ICS55_CELLS) begin : g_behav
      assign match_o = valid_i && (tag_a_i == tag_b_i);
    end else begin : g_ics55
      localparam int unsigned PAD_W = (TAG_W <= 64) ? 64 : 128;
      localparam int unsigned N4    = PAD_W / 4;
      localparam int unsigned N16   = PAD_W / 16;
      localparam int unsigned N64   = PAD_W / 64;

      /* verilator lint_off UNUSEDSIGNAL */
      logic [PAD_W-1:0] eq_bit;
      logic [N4-1:0]    n4_mis;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [N16-1:0]   e16_eq;
      logic [N64-1:0]   n64_mis;
      logic             valid_n;

      genvar i, k, m, q;

      // Stage 0: Bitwise XNOR2X1_9T*
      for (i = 0; i < int'(PAD_W); i++) begin : g_xnor
        if (i < int'(TAG_W)) begin : g_act
`ifdef MUTANT_TAG_MASK_BIT
          if (i == int'(TAG_W - 1)) begin : g_mut
            /* verilator lint_off UNUSEDSIGNAL */
            logic unused_msb_a, unused_msb_b;
            assign unused_msb_a = tag_a_i[i];
            assign unused_msb_b = tag_b_i[i];
            /* verilator lint_on UNUSEDSIGNAL */
            assign eq_bit[i] = 1'b1;
          end else begin : g_ok
            ics55_gate_xnor2 #(.VT_CLASS(VT_CLASS)) u_xn (
                .A (tag_a_i[i]),
                .B (tag_b_i[i]),
                .Y (eq_bit[i])
            );
          end
`else
          ics55_gate_xnor2 #(.VT_CLASS(VT_CLASS)) u_xn (
              .A (tag_a_i[i]),
              .B (tag_b_i[i]),
              .Y (eq_bit[i])
          );
`endif
        end else begin : g_pad
          assign eq_bit[i] = 1'b1;
        end
      end

      // Stage 1: NAND4X1_9T* (active-low mismatch per 4-bit chunk)
      for (k = 0; k < int'(N4); k++) begin : g_n4
        if ((4 * k) < int'(TAG_W)) begin : g_act_n4
          ics55_gate_nand4 #(.VT_CLASS(VT_CLASS)) u_n4 (
              .A (eq_bit[4 * k + 0]),
              .B (eq_bit[4 * k + 1]),
              .C (eq_bit[4 * k + 2]),
              .D (eq_bit[4 * k + 3]),
              .Y (n4_mis[k])
          );
        end else begin : g_pad_n4
          assign n4_mis[k] = 1'b0;
        end
      end

      // Stage 2: NOR4X1_9T* (active-high match per 16-bit chunk)
      for (m = 0; m < int'(N16); m++) begin : g_e16
        if ((16 * m) < int'(TAG_W)) begin : g_act_e16
          ics55_gate_nor4 #(.VT_CLASS(VT_CLASS)) u_e16 (
              .A (n4_mis[4 * m + 0]),
              .B (n4_mis[4 * m + 1]),
              .C (n4_mis[4 * m + 2]),
              .D (n4_mis[4 * m + 3]),
              .Y (e16_eq[m])
          );
        end else begin : g_pad_e16
          assign e16_eq[m] = 1'b1;
        end
      end

      // Stage 3: NAND4X1_9T* (active-low mismatch per 64-bit chunk)
      for (q = 0; q < int'(N64); q++) begin : g_n64
        ics55_gate_nand4 #(.VT_CLASS(VT_CLASS)) u_n64 (
            .A (e16_eq[4 * q + 0]),
            .B (e16_eq[4 * q + 1]),
            .C (e16_eq[4 * q + 2]),
            .D (e16_eq[4 * q + 3]),
            .Y (n64_mis[q])
        );
      end

      // Stage 4: Gate with valid_i -> match_o
      ics55_gate_inv #(.VT_CLASS(VT_CLASS)) u_vn (
          .A (valid_i),
          .Y (valid_n)
      );

      if (N64 == 1) begin : g_fin64
        ics55_gate_nor2 #(.VT_CLASS(VT_CLASS)) u_fin (
            .A (n64_mis[0]),
            .B (valid_n),
            .Y (match_o)
        );
      end else begin : g_fin128
        ics55_gate_nor3 #(.VT_CLASS(VT_CLASS)) u_fin (
            .A (n64_mis[0]),
            .B (n64_mis[1]),
            .C (valid_n),
            .Y (match_o)
        );
      end
    end
  endgenerate

endmodule : ics55_xnor_tag_cmp

`default_nettype wire
`endif // ICS55_XNOR_TAG_CMP_SV_
