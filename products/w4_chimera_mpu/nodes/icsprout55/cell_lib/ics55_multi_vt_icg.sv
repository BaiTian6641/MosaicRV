// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_multi_vt_icg.sv
// ICsprout55 v2 (55nm 9T) Dedicated Multi-VT Integrated Clock Gating Wrapper.
//
// Liberty Verification (verified directly in
// `ICsprout55_9T{SVT,LVT,HVT}_{tt_v1p2_25c,ss_v1p08_125c}_basic_nldm.lib`):
//   - Dedicated `clock_gating_integrated_cell : "latch_posedge_precontrol"`
//     cells exist across all three VT flavors with identical footprints:
//       * `CKGTX1_9T{SVT,LVT,HVT}` (area 6.84 um^2)
//       * `CKGTX2_9T{SVT,LVT,HVT}` (area 7.20 um^2)
//       * `CKGTX4_9T{SVT,LVT,HVT}` (area 9.36 um^2)
//   - Pins: `.CK(clk_i), .E(en_i), .TE(test_en_i), .Q(gclk_o)`.
//   - Replaces discrete `LATNQX1 + AND2X1 + OR2X1` (10.08 um^2) with a single
//     6.84-7.20 um^2 glitch-free foundry ICG cell (-28% to -32% area).
//
// Dual-Mode Interface:
//   - `USE_ICS55_CELLS = 0`: glitch-free, 0-$dlatch negedge-sampled behavioral
//     clock gate matching MosaicRV `w4_icg_n45.sv` / `w4_icg_sky130.sv`.
//   - `USE_ICS55_CELLS = 1`: explicit `CKGTX{1,2,4}_9T{SVT,LVT,HVT}` cell.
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
    if (USE_ICS55_CELLS) begin : g_ics55_icg
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_rst_n;
      assign unused_rst_n = rst_ni;
      /* verilator lint_on UNUSEDSIGNAL */

      if (VT_CLASS == 1) begin : g_lvt
        if (DRIVE == 1) begin : g_x1
          CKGTX1_9TLVT u_icg (.CK(clk_i), .E(en_i), .TE(test_en_i), .Q(gclk_o));
        end else if (DRIVE == 4) begin : g_x4
          CKGTX4_9TLVT u_icg (.CK(clk_i), .E(en_i), .TE(test_en_i), .Q(gclk_o));
        end else begin : g_x2
          CKGTX2_9TLVT u_icg (.CK(clk_i), .E(en_i), .TE(test_en_i), .Q(gclk_o));
        end
      end else if (VT_CLASS == 2) begin : g_hvt
        if (DRIVE == 1) begin : g_x1
          CKGTX1_9THVT u_icg (.CK(clk_i), .E(en_i), .TE(test_en_i), .Q(gclk_o));
        end else if (DRIVE == 4) begin : g_x4
          CKGTX4_9THVT u_icg (.CK(clk_i), .E(en_i), .TE(test_en_i), .Q(gclk_o));
        end else begin : g_x2
          CKGTX2_9THVT u_icg (.CK(clk_i), .E(en_i), .TE(test_en_i), .Q(gclk_o));
        end
      end else begin : g_svt
        if (DRIVE == 1) begin : g_x1
          CKGTX1_9TSVT u_icg (.CK(clk_i), .E(en_i), .TE(test_en_i), .Q(gclk_o));
        end else if (DRIVE == 4) begin : g_x4
          CKGTX4_9TSVT u_icg (.CK(clk_i), .E(en_i), .TE(test_en_i), .Q(gclk_o));
        end else begin : g_x2
          CKGTX2_9TSVT u_icg (.CK(clk_i), .E(en_i), .TE(test_en_i), .Q(gclk_o));
        end
      end
    end else begin : g_behav_icg
      logic en_q;
      always_ff @(negedge clk_i or negedge rst_ni) begin : ff_icg_en
        if (!rst_ni) begin
          en_q <= 1'b1;
        end else begin
          en_q <= en_i || test_en_i;
        end
      end
      assign gclk_o = clk_i && en_q;
    end
  endgenerate

endmodule : ics55_multi_vt_icg

`default_nettype wire
`endif // ICS55_MULTI_VT_ICG_SV_
