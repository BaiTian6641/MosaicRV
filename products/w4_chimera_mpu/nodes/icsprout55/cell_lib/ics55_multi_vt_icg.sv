// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_multi_vt_icg.sv
// ICsprout55 v2 (55nm 9T) Dedicated Multi-VT Integrated Clock Gating Wrapper.
//
// Liberty Verification (verified directly in
// `ICsprout55_9T{SVT,LVT,HVT}_{tt_v1p2_25c,ss_v1p08_125c,ff_v1p32_125c}_basic_nldm.lib`):
//   - Dedicated `clock_gating_integrated_cell : "latch_posedge_precontrol"`
//     cells exist across all three VT flavors with identical footprints:
//       * `CKGTX1_9T{SVT,LVT,HVT}` (area 6.84 um^2)
//       * `CKGTX2_9T{SVT,LVT,HVT}` (area 7.20 um^2)
//       * `CKGTX4_9T{SVT,LVT,HVT}` (area 9.36 um^2)
//   - Pins: `.CK(clk_i), .E(en_eff), .TE(test_en_i), .Q(gclk_o)`, where
//     `en_eff = en_i | (~rst_ni)` guarantees the gated clock NEVER locks up
//     downstream synchronous-reset flip-flops when `rst_ni == 1'b0`.
//   - `(* keep *)` preserves the explicit ICG instance through Yosys/ABC.
//
// Dual-Mode Interface:
//   - `USE_ICS55_CELLS = 0`:
//       * RTL sim / Verilator / Formal (`ifndef SYNTHESIS`): active-low
//         transparent latch matching `CKGTX*_9T*` (`latch_posedge_precontrol`)
//         bit-for-bit across arbitrary `rst_ni`, `en_i`, and `test_en_i`.
//       * Unmapped generic synthesis (`ifdef SYNTHESIS`): 0-$dlatch negedge-FF
//         behavioral clock-gate reference with `en_i | (~rst_ni) | test_en_i`.
//   - `USE_ICS55_CELLS = 1`: explicit `(* keep *) CKGTX{1,2,4}_9T{SVT,LVT,HVT}`
//     cell with `.E(en_i | (~rst_ni))`.
//
// Standalone / Unwired Status: standalone cell-library wrapper; core-wide ICG
// binding for `mosaic_icg.sv` uses `SYNTH_ICSPROUT55` / `USE_ICS55_ICG_CELL`.
// ============================================================================

`ifndef ICS55_MULTI_VT_ICG_SV_
`define ICS55_MULTI_VT_ICG_SV_

`default_nettype none

module ics55_multi_vt_icg #(
    parameter bit          USE_ICS55_CELLS = 1'b0,
    parameter int unsigned VT_CLASS        = 0,    // 0=SVT, 1=LVT, 2=HVT
    parameter int unsigned DRIVE           = 2     // 1=X1, 2=X2, 4=X4
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic en_i,
    input  logic test_en_i,
    output logic gclk_o
);

  generate
    if (VT_CLASS > 2) begin : g_err_vt
      $error("ics55_multi_vt_icg: VT_CLASS (%0d) must be 0(SVT), 1(LVT), or 2(HVT)", VT_CLASS);
    end
    if ((DRIVE != 1) && (DRIVE != 2) && (DRIVE != 4)) begin : g_err_drive
      $error("ics55_multi_vt_icg: DRIVE (%0d) must be 1, 2, or 4", DRIVE);
    end

    if (USE_ICS55_CELLS) begin : g_ics55_icg
      // Active-low reset override prevents synchronous-reset FF lockup when
      // rst_ni == 0 while en_i == 0.
      logic en_eff;
      assign en_eff = en_i | (~rst_ni);

      if (VT_CLASS == 1) begin : g_lvt
        if (DRIVE == 1) begin : g_x1
          (* keep *) CKGTX1_9TLVT u_icg (.CK(clk_i), .E(en_eff), .TE(test_en_i), .Q(gclk_o));
        end else if (DRIVE == 4) begin : g_x4
          (* keep *) CKGTX4_9TLVT u_icg (.CK(clk_i), .E(en_eff), .TE(test_en_i), .Q(gclk_o));
        end else begin : g_x2
          (* keep *) CKGTX2_9TLVT u_icg (.CK(clk_i), .E(en_eff), .TE(test_en_i), .Q(gclk_o));
        end
      end else if (VT_CLASS == 2) begin : g_hvt
        if (DRIVE == 1) begin : g_x1
          (* keep *) CKGTX1_9THVT u_icg (.CK(clk_i), .E(en_eff), .TE(test_en_i), .Q(gclk_o));
        end else if (DRIVE == 4) begin : g_x4
          (* keep *) CKGTX4_9THVT u_icg (.CK(clk_i), .E(en_eff), .TE(test_en_i), .Q(gclk_o));
        end else begin : g_x2
          (* keep *) CKGTX2_9THVT u_icg (.CK(clk_i), .E(en_eff), .TE(test_en_i), .Q(gclk_o));
        end
      end else begin : g_svt
        if (DRIVE == 1) begin : g_x1
          (* keep *) CKGTX1_9TSVT u_icg (.CK(clk_i), .E(en_eff), .TE(test_en_i), .Q(gclk_o));
        end else if (DRIVE == 4) begin : g_x4
          (* keep *) CKGTX4_9TSVT u_icg (.CK(clk_i), .E(en_eff), .TE(test_en_i), .Q(gclk_o));
        end else begin : g_x2
          (* keep *) CKGTX2_9TSVT u_icg (.CK(clk_i), .E(en_eff), .TE(test_en_i), .Q(gclk_o));
        end
      end
    end else begin : g_behav_icg
`ifdef SYNTHESIS
      // Generic unmapped synthesis baseline (0-$dlatch repo rule):
      // negedge-sampled enable register with synchronous reset un-gating.
      logic en_q;
      always_ff @(negedge clk_i) begin : ff_icg_en
        en_q <= en_i | (~rst_ni) | test_en_i;
      end
      assign gclk_o = clk_i & en_q;
`else
      // Behavioral RTL simulation & formal model: exact active-low transparent
      // latch matching `CKGTX*_9T*` (`latch_posedge_precontrol`) identically
      // across arbitrary rst_ni, en_i, and test_en_i transitions.
      /* verilator lint_off LATCH */
      /* verilator lint_off UNOPTFLAT */
      logic en_lat;
      always_latch begin : p_icg_latch
        if (!clk_i) begin
          en_lat = en_i | (~rst_ni) | test_en_i;
        end
      end
      assign gclk_o = clk_i & en_lat;
      /* verilator lint_on UNOPTFLAT */
      /* verilator lint_on LATCH */
`endif
    end
  endgenerate

endmodule : ics55_multi_vt_icg

`default_nettype wire
`endif // ICS55_MULTI_VT_ICG_SV_
