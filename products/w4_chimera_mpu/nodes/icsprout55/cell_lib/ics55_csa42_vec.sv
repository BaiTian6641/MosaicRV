// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_csa42_vec.sv
// ICsprout55 v2 (55nm 9T) Standard-Cell-Aware 4:2 Carry-Save Compressor +
// Dual-Rail Static-CMOS Han-Carlson Parallel Prefix Final Adder.
//
// Targets: Vector Unit (`mosaic_vec_alu` / `mosaic_vec_exec_pool`), FPU MAC,
// and wide integer multiply-accumulate datapaths.
//
// VLSI Foundations:
//   - Wallace (IEEE TEC 1964) & Dadda (1965): constant-depth 4:2 CSA reduction
//     on `ADDFX1_9T*` cells (2 full-adder delays regardless of bit width W).
//   - Han & Carlson (1987) / Kogge & Stone (IEEE TC 1973): alternating
//     active-low (`AOI21` + `NAND2`) / active-high (`OAI21` + `NOR2`) static
//     CMOS prefix network with `ADDHX1` PG pre-processing and `CLKXOR2X1` sum.
//
// Dual-Mode Interface:
//   - `USE_ICS55_CELLS = 0`: clean synthesizable behavioral RTL reference.
//   - `USE_ICS55_CELLS = 1`: explicit `ICsprout55_9T{SVT,LVT,HVT}` structural
//     mapping (`VT_CLASS`: 0=SVT, 1=LVT, 2=HVT).
//
// Negative-Control Mutant (NEVER defined in production):
//   - `MUTANT_CSA_DROP_CARRY`: drops CSA carry bit 1 in structural mode.
// ============================================================================

`ifndef ICS55_CSA42_VEC_SV_
`define ICS55_CSA42_VEC_SV_

`default_nettype none

module ics55_csa42_vec #(
    parameter int unsigned W               = 64, // Power-of-2 >= 4 (16, 32, 64)
    parameter bit          USE_ICS55_CELLS = 1'b0,
    parameter int unsigned VT_CLASS        = 0   // 0=SVT, 1=LVT, 2=HVT
) (
    input  logic [W-1:0] a_i,
    input  logic [W-1:0] b_i,
    input  logic [W-1:0] c_i,
    input  logic [W-1:0] d_i,
    input  logic         cin_i,

    // Exact 4:2 carry-save outputs:
    //   {2'b0, csa_sum_o} + {1'b0, csa_carry_o, 1'b0} + ({1'b0, csa_cout_o} << W)
    //   == a_i + b_i + c_i + d_i + cin_i
    output logic [W-1:0] csa_sum_o,
    output logic [W-1:0] csa_carry_o,
    output logic         csa_cout_o,

    // Exact full-precision (W+2)-bit final sum: a_i + b_i + c_i + d_i + cin_i
    output logic [W+1:0] final_sum_o
);

  localparam int unsigned LOG2_W = $clog2(W);
  localparam int unsigned STAGES = (LOG2_W > 1) ? (LOG2_W - 1) : 1;

  generate
    if ((W < 4) || ((W & (W - 1)) != 0)) begin : g_err_w
      $error("ics55_csa42_vec: W (%0d) must be a power of 2 >= 4", W);
    end
    if (VT_CLASS > 2) begin : g_err_vt
      $error("ics55_csa42_vec: VT_CLASS (%0d) must be 0, 1, or 2", VT_CLASS);
    end

    if (!USE_ICS55_CELLS) begin : g_behav
      logic [W-1:0] s1;
      logic [W:0]   t_carry;

      always_comb begin : comb_behav
        t_carry[0] = cin_i;
        for (int i = 0; i < int'(W); i++) begin
          s1[i]          = a_i[i] ^ b_i[i] ^ c_i[i];
          t_carry[i + 1] = (a_i[i] & b_i[i]) | (a_i[i] & c_i[i]) | (b_i[i] & c_i[i]);
          csa_sum_o[i]   = s1[i] ^ d_i[i] ^ t_carry[i];
          csa_carry_o[i] = (s1[i] & d_i[i]) | (s1[i] & t_carry[i]) | (d_i[i] & t_carry[i]);
        end
        csa_cout_o  = t_carry[W];
        final_sum_o = {2'b00, a_i} + {2'b00, b_i} + {2'b00, c_i} + {2'b00, d_i} + {{(W+1){1'b0}}, cin_i};
      end
    end else begin : g_ics55
      // ---------------------------------------------------------------------
      // Stage A: Constant-Depth 4:2 Carry-Save Compressor on ADDFX1_9T*
      // ---------------------------------------------------------------------
      logic [W-1:0] s1;
      logic [W:0]   t_carry;
      logic [W-1:0] csa_carry_raw;

      assign t_carry[0] = cin_i;

      genvar i;
      for (i = 0; i < int'(W); i++) begin : g_csa
        ics55_gate_addf #(.VT_CLASS(VT_CLASS)) u_fa1 (
            .A  (a_i[i]),
            .B  (b_i[i]),
            .CI (c_i[i]),
            .S  (s1[i]),
            .CO (t_carry[i + 1])
        );
        ics55_gate_addf #(.VT_CLASS(VT_CLASS)) u_fa2 (
            .A  (s1[i]),
            .B  (d_i[i]),
            .CI (t_carry[i]),
            .S  (csa_sum_o[i]),
            .CO (csa_carry_raw[i])
        );
      end

      assign csa_cout_o = t_carry[W];

`ifdef MUTANT_CSA_DROP_CARRY
      assign csa_carry_o = {csa_carry_raw[W-1:2], 1'b0, csa_carry_raw[0]};
`else
      assign csa_carry_o = csa_carry_raw;
`endif

      // ---------------------------------------------------------------------
      // Stage B: W-bit Dual-Rail Static-CMOS Han-Carlson Parallel Prefix CPA
      // Adds A_cpa = {t_carry[W], csa_sum_o[W-1:1]} + B_cpa = csa_carry_o[W-1:0]
      // Bit 0 of final sum is directly csa_sum_o[0] (carry-in to bit 1 is 0).
      // ---------------------------------------------------------------------
      logic [W-1:0] a_cpa;
      logic [W-1:0] b_cpa;
      logic [W-1:0] p0;
      logic [W-1:0] g0;

      assign a_cpa = {csa_cout_o, csa_sum_o[W-1:1]};
      assign b_cpa = csa_carry_o;

      for (i = 0; i < int'(W); i++) begin : g_pg0
        ics55_gate_addh #(.VT_CLASS(VT_CLASS)) u_pg (
            .A  (a_cpa[i]),
            .B  (b_cpa[i]),
            .S  (p0[i]),
            .CO (g0[i])
        );
      end

      // Prefix tree state arrays across stages 0..STAGES (indexed by odd bits)
      // Stage 0 outputs active-low (Gn, Pn).
      // Odd stage s (1,3,5) outputs active-high (G, P) via OAI21 + NOR2.
      // Even stage s (2,4) outputs active-low (Gn, Pn) via AOI21 + NAND2.
      /* verilator lint_off UNUSEDSIGNAL */
      logic [W-1:0] st_g [0:STAGES];
      logic [W-1:0] st_p [0:STAGES];
      /* verilator lint_on UNUSEDSIGNAL */

      // Stage 0: compress even->odd pairs into active-low (Gn, Pn) on odd bits
      for (i = 0; i < int'(W); i++) begin : g_st0
        if ((i % 2) == 1) begin : g_odd0
          ics55_gate_aoi21 #(.VT_CLASS(VT_CLASS)) u_gn0 (
              .A0 (p0[i]),
              .A1 (g0[i - 1]),
              .B0 (g0[i]),
              .Y  (st_g[0][i])
          );
          ics55_gate_nand2 #(.VT_CLASS(VT_CLASS)) u_pn0 (
              .A (p0[i]),
              .B (p0[i - 1]),
              .Y (st_p[0][i])
          );
        end else begin : g_even0
          assign st_g[0][i] = 1'b0;
          assign st_p[0][i] = 1'b0;
        end
      end

      // Stages 1..STAGES: Kogge-Stone prefix over odd bits with alternating polarity
      genvar s;
      for (s = 1; s <= int'(STAGES); s++) begin : g_stage
        localparam int unsigned SPAN = (1 << s);
        for (i = 0; i < int'(W); i++) begin : g_bit
          if ((i % 2) == 1) begin : g_odd
            if (i >= int'(SPAN)) begin : g_merge
              if ((s % 2) == 1) begin : g_to_hi
                // Active-low -> Active-high: G = ~((Pn_hi | Gn_lo) & Gn_hi)
                ics55_gate_oai21 #(.VT_CLASS(VT_CLASS)) u_g (
                    .A0 (st_p[s - 1][i]),
                    .A1 (st_g[s - 1][i - SPAN]),
                    .B0 (st_g[s - 1][i]),
                    .Y  (st_g[s][i])
                );
                ics55_gate_nor2 #(.VT_CLASS(VT_CLASS)) u_p (
                    .A (st_p[s - 1][i]),
                    .B (st_p[s - 1][i - SPAN]),
                    .Y (st_p[s][i])
                );
              end else begin : g_to_lo
                // Active-high -> Active-low: Gn = ~((P_hi & G_lo) | G_hi)
                ics55_gate_aoi21 #(.VT_CLASS(VT_CLASS)) u_gn (
                    .A0 (st_p[s - 1][i]),
                    .A1 (st_g[s - 1][i - SPAN]),
                    .B0 (st_g[s - 1][i]),
                    .Y  (st_g[s][i])
                );
                ics55_gate_nand2 #(.VT_CLASS(VT_CLASS)) u_pn (
                    .A (st_p[s - 1][i]),
                    .B (st_p[s - 1][i - SPAN]),
                    .Y (st_p[s][i])
                );
              end
            end else begin : g_pass
              // Invert polarity for pass-through odd indices
              ics55_gate_inv #(.VT_CLASS(VT_CLASS)) u_ig (
                  .A (st_g[s - 1][i]),
                  .Y (st_g[s][i])
              );
              ics55_gate_inv #(.VT_CLASS(VT_CLASS)) u_ip (
                  .A (st_p[s - 1][i]),
                  .Y (st_p[s][i])
              );
            end
          end else begin : g_even_unused
            assign st_g[s][i] = 1'b0;
            assign st_p[s][i] = 1'b0;
          end
        end
      end

      // Recover active-high carries for all bits 0..W-1
      logic [W-1:0] carry_out;
      assign carry_out[0] = g0[0];

      for (i = 1; i < int'(W); i++) begin : g_cout_odd
        if ((i % 2) == 1) begin : g_odd_c
          if ((STAGES % 2) == 1) begin : g_already_hi
            assign carry_out[i] = st_g[STAGES][i];
          end else begin : g_inv_hi
            ics55_gate_inv #(.VT_CLASS(VT_CLASS)) u_ic (
                .A (st_g[STAGES][i]),
                .Y (carry_out[i])
            );
          end
        end
      end

      // Post-processing: fill even carries i = 2, 4, ..., W-2 in 1 AOI21+INV step
      for (i = 2; i < int'(W); i += 2) begin : g_cout_even
        logic ce_n;
        ics55_gate_aoi21 #(.VT_CLASS(VT_CLASS)) u_ce_n (
            .A0 (p0[i]),
            .A1 (carry_out[i - 1]),
            .B0 (g0[i]),
            .Y  (ce_n)
        );
        ics55_gate_inv #(.VT_CLASS(VT_CLASS)) u_ce (
            .A (ce_n),
            .Y (carry_out[i])
        );
      end

      // Final sum via CLKXOR2X1_9T* (balanced rise/fall XOR)
      logic [W-1:0] cpa_sum;
      assign cpa_sum[0] = p0[0];
      for (i = 1; i < int'(W); i++) begin : g_sum
        ics55_gate_clkxor2 #(.VT_CLASS(VT_CLASS)) u_xor (
            .A (p0[i]),
            .B (carry_out[i - 1]),
            .Y (cpa_sum[i])
        );
      end

      assign final_sum_o = {carry_out[W - 1], cpa_sum, csa_sum_o[0]};
    end
  endgenerate

endmodule : ics55_csa42_vec

`default_nettype wire
`endif // ICS55_CSA42_VEC_SV_
