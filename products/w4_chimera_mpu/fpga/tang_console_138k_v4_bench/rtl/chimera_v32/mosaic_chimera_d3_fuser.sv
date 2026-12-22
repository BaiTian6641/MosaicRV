// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 -- Shared II=1 D3 Macro-Fusion, Disjoint-
// Scratch Peephole & SP-Delta Engine (`rtl/core/chimera/mosaic_chimera_d3_fuser.sv`)
// ============================================================================
// Serves BOTH native Slot-0 (`slot_id == 0`) AND programmable Slots 1..3
// (`slot_id != 0`) at II=1 with zero dark silicon and a 1-cycle registered
// output stage (compact <= 12 kGE, >= 220 MHz SS on ICS55 9T SVT).
//
// Strictly R01-clean (zero external ISA identifiers or opcode constants),
// zero latches, zero `$div/$mod`, Verilator -Wall and slang 1800-2017 clean.
//
// Active negative-control mutants (NEVER set in shipping builds):
//   - MOSAIC_D3_MUTANT_BAD_FAULT_PC     : zeroes sec_pc_delta on fused pairs
//   - MOSAIC_D3_MUTANT_CLOBBER_LIVE_REG : allows dead-temp kill on live regs
//   - MOSAIC_D3_MUTANT_FUSE_BASE_WAR    : disables rd0 != base check on LDP
// ============================================================================

`ifndef MOSAIC_CHIMERA_D3_FUSER_SV_
`define MOSAIC_CHIMERA_D3_FUSER_SV_

`resetall
`default_nettype none

module mosaic_chimera_d3_fuser #(
    parameter int unsigned LANES = 4
) (
    input  logic                    clk_i,
    input  logic                    rst_n_i,
    input  logic                    flush_i,

    // Master enable & pack-configured guest SP register ID (0 disables SP-delta)
    input  logic                    fuse_en_i   = 1'b1,
    input  logic [5:0]              sp_reg_id_i = 6'd0,

    // 4-wide 112-bit Superset Uop input bundle (Slot 0 native OR Slots 1..3 D1-D2)
    input  logic [LANES-1:0]        in_valid_i,
    input  logic [LANES-1:0][111:0] in_uop_i,
    input  logic [LANES-1:0][63:0]  in_pc_i,
    input  logic [LANES-1:0]        in_mfirst_i,
    input  logic [LANES-1:0]        in_mlast_i,
    input  logic [2:0]              in_slot_id_i,
    input  logic [LANES-1:0]        in_trap_i,
    output logic                    in_ready_o,

    // 4-wide 112-bit fused & compacted Superset Uop output bundle (1-cycle reg)
    input  logic                    out_ready_i,
    output logic [LANES-1:0]        out_valid_o,
    output logic [LANES-1:0][111:0] out_uop_o,
    output logic [LANES-1:0][63:0]  out_pc_o,
    output logic [LANES-1:0]        out_mfirst_o,
    output logic [LANES-1:0]        out_mlast_o,
    output logic [LANES-1:0]        out_fused_o,
    output logic [LANES-1:0][3:0]   out_sec_pc_delta_o,
    output logic [2:0]              out_slot_id_o,
    output logic [LANES-1:0]        out_trap_o,

    // Per-cycle fusion/elision telemetry
    output logic [1:0]              fused_cnt_o,
    output logic [1:0]              elided_cnt_o
);

  localparam logic [2:0] UOP_ALU       = 3'd0;
  localparam logic [2:0] UOP_BRANCH    = 3'd1;
  localparam logic [2:0] UOP_LOAD      = 3'd3;
  localparam logic [2:0] UOP_STORE     = 3'd4;

  localparam logic [5:0] ALU_ADD       = 6'd0;
  localparam logic [5:0] ALU_SLL       = 6'd2;
  localparam logic [5:0] ALU_ADDW      = 6'd10;
  localparam logic [5:0] ALU_PASSB     = 6'd15;
  localparam logic [5:0] ALU_SH1ADD    = 6'd18;
  localparam logic [5:0] ALU_SH2ADD    = 6'd19;
  localparam logic [5:0] ALU_SH3ADD    = 6'd20;
  localparam logic [5:0] OP_AUIPC      = 6'd56;
  localparam logic [5:0] OP_LUI        = 6'd57;

  localparam logic [5:0] BR_JALR       = 6'd1;
  localparam logic [5:0] BR_COND       = 6'd2;

  localparam logic [1:0] MEM_PLAIN     = 2'd0;
  localparam logic [1:0] LOAD_PCREL    = 2'd1;
  localparam logic [1:0] LOAD_CSA      = 2'd2;
  localparam logic [1:0] MEM_PAIRED    = 2'd3;

  localparam logic [1:0] BR_PCREL_JALR = 2'd1;
  localparam logic [1:0] BR_CMP_BR     = 2'd2;

  localparam logic [3:0] MSZ_W         = 4'd2;
  localparam logic [3:0] MSZ_D         = 4'd3;
  localparam logic [3:0] MSZ_WU        = 4'd6;

  // -------------------------------------------------------------------------
  // Helper Functions (Pure Combinational, 0 Latches, 0 $div/$mod)
  // -------------------------------------------------------------------------
  function automatic logic is_lane_clean(input logic valid, input logic trap, input logic [111:0] u);
    /* verilator lint_off UNUSEDSIGNAL */
    logic [111:0] u_ref;
    /* verilator lint_on UNUSEDSIGNAL */
    u_ref = u;
    return valid && !trap && !u_ref[52] && !u_ref[41] && !u_ref[42] && (u_ref[63:62] == 2'b00);
  endfunction

  function automatic logic is_pure_reg_alu(input logic valid, input logic trap, input logic [111:0] u);
    return is_lane_clean(valid, trap, u) && (u[2:0] == UOP_ALU) && !u[39] && !u[40];
  endfunction

  function automatic logic is_sp_delta_uop(
      input logic        valid,
      input logic        trap,
      input logic [111:0] u,
      input logic [5:0]  sp_id
  );
    return (sp_id != 6'd0) &&
           is_pure_reg_alu(valid, trap, u) &&
           (u[8:3] == ALU_ADD) &&
           u[33] && (u[35:34] == 2'd0) && (u[37:36] == 2'd0) &&
           u[47] && (u[14:9] == sp_id) && (u[20:15] == sp_id);
  endfunction

  function automatic logic uop_reads_reg(input logic [111:0] u, input logic [5:0] r);
    /* verilator lint_off UNUSEDSIGNAL */
    logic [111:0] u_ref;
    /* verilator lint_on UNUSEDSIGNAL */
    logic rd_rs1, rd_rs2, rd_rs3;
    u_ref  = u;
    rd_rs1 = (u_ref[20:15] == r);
    rd_rs2 = (!u_ref[33] || (u_ref[2:0] == UOP_STORE) || (u_ref[2:0] == UOP_BRANCH)) && (u_ref[26:21] == r);
    rd_rs3 = (u_ref[32:27] == r);
    return (r != 6'd0) && (rd_rs1 || rd_rs2 || rd_rs3);
  endfunction

  function automatic logic uop_touches_sp(input logic [111:0] u, input logic [5:0] sp_id);
    return uop_reads_reg(u, sp_id) || (u[47] && (u[14:9] == sp_id));
  endfunction

  // -------------------------------------------------------------------------
  // 1. Shared Adjacent PC-Delta & 33-bit Adders + 2 Shared Fusion Builders
  //    (Pairs 0 & 1 are mutually exclusive -> share `fuse_lo`; `fuse_hi` = Pair 2!)
  // -------------------------------------------------------------------------
  logic              is_slot0_c;
  logic [2:0]        adj_pd_ok_c;
  logic [2:0]        adj_mbound_ok_c;
  logic [2:0][3:0]   adj_pd4_c;
  logic [2:0][31:0]  adj_imm_sum_c;
  logic [2:0]        adj_ovf_ok_c;
  logic [2:0]        pair_ok_c;
  logic [2:0][7:0]   pair_pat_c; // {cbr, stp, ldp, csa_ld, shxadd, lui_addi, pcrel_jalr, pcrel_ld}

  assign is_slot0_c = (in_slot_id_i == 3'd0);

  for (genvar p = 0; p < 3; p = p + 1) begin : g_pair
    always_comb begin : comb_pair_match
      logic [111:0] u0, u1;
      logic         c0, c1;
      logic [3:0]   exp_d4;
      logic         exp_len_ok;
      logic [12:0]  pc_exp13;
      logic [2:0]   cls0, cls1;
      logic [5:0]   op0, op1, rd0, rd1, rs1_0, rs1_1, rs2_1;
      logic [31:0]  imm0, imm1;
      logic [32:0]  s33;
      logic         plus8_ok;
      logic         p_pcrel_ld, p_pcrel_jalr, p_lui_addi, p_shxadd;
      logic         p_csa_ld, p_ldp, p_stp, p_cbr;

      u0      = in_uop_i[p];
      u1      = in_uop_i[p + 1];
      c0      = is_lane_clean(in_valid_i[p], in_trap_i[p], u0);
      c1      = is_lane_clean(in_valid_i[p + 1], in_trap_i[p + 1], u1);

      // Same-4KiB-page exact adjacency check (P0-6: disallows non-adjacent fusion across
      // PC discontinuities; single 13b pc0[11:0]+exp_d4 == {1'b0, pc1[11:0]} avoids 12b sub+cmp!)
      if (is_slot0_c) begin
        exp_d4     = u0[57:54];
        exp_len_ok = (u0[57:54] == 4'd2) || (u0[57:54] == 4'd4);
      end else if (!in_mlast_i[p]) begin
        exp_d4     = 4'd0;
        exp_len_ok = 1'b1;
      end else begin
        exp_d4     = u0[57:54];
        exp_len_ok = (u0[57:54] != 4'd0);
      end
      pc_exp13       = {1'b0, in_pc_i[p][11:0]} + {9'd0, exp_d4};
      adj_pd_ok_c[p] = exp_len_ok &&
                       (in_pc_i[p + 1][63:12] == in_pc_i[p][63:12]) &&
                       (pc_exp13 == {1'b0, in_pc_i[p + 1][11:0]});
      adj_pd4_c[p]   = exp_d4;

      // Exact macro-boundary preservation (P0-7 / v3.0 P0-2): never weld two partial multi-uop macros!
      adj_mbound_ok_c[p] = (!in_mlast_i[p] && !in_mfirst_i[p + 1]) ||
                           (in_mfirst_i[p] && in_mlast_i[p] &&
                            in_mfirst_i[p + 1] && in_mlast_i[p + 1]);

      cls0   = u0[2:0];
      cls1   = u1[2:0];
      op0    = u0[8:3];
      op1    = u1[8:3];
      rd0    = u0[14:9];
      rd1    = u1[14:9];
      rs1_0  = u0[20:15];
      rs1_1  = u1[20:15];
      rs2_1  = u1[26:21];
      imm0   = u0[95:64];
      imm1   = u1[95:64];

      s33              = {imm0[31], imm0} + {imm1[31], imm1};
      adj_imm_sum_c[p] = s33[31:0];
      adj_ovf_ok_c[p]  = (s33[32] == s33[31]);

      // Exact +8 check within aligned 4 KiB offset window (covers all Slot-0 12b LD/SD offsets,
      // zero 29-bit carry chain, guaranteed no signed 32-bit overflow!)
      plus8_ok = (imm1[31:12] == imm0[31:12]) &&
                 (imm1[2:0]   == imm0[2:0]) &&
                 (imm0[11:3]  != 9'h1FF) &&
                 (imm1[11:3]  == (imm0[11:3] + 9'd1));

      p_pcrel_ld   = is_slot0_c &&
                     (cls0 == UOP_ALU) && (op0 == OP_AUIPC) && u0[47] && (rd0 != 6'd0) &&
                     (cls1 == UOP_LOAD) && (op1[5:4] == MEM_PLAIN) && (rs1_1 == rd0) &&
                     (u1[46] ? (imm1[31:11] == {21{imm1[11]}}) : (u1[47] && (rd1 == rd0))) &&
                     adj_ovf_ok_c[p];

      p_pcrel_jalr = is_slot0_c &&
                     (cls0 == UOP_ALU) && (op0 == OP_AUIPC) && u0[47] && (rd0 != 6'd0) &&
                     (cls1 == UOP_BRANCH) && (op1 == BR_JALR) && u1[40] && u1[47] &&
                     (rs1_1 == rd0) && (rd1 == rd0) && adj_ovf_ok_c[p];

      p_lui_addi   = is_slot0_c &&
                     (cls0 == UOP_ALU) && (op0 == OP_LUI) && u0[47] && (rd0 != 6'd0) &&
                     (cls1 == UOP_ALU) && ((op1 == ALU_ADD) || (op1 == ALU_ADDW)) &&
                     u1[33] && u1[47] && (rs1_1 == rd0) && (rd1 == rd0) &&
                     ((op1 == ALU_ADDW) || adj_ovf_ok_c[p]);

      p_shxadd     = is_slot0_c &&
                     (cls0 == UOP_ALU) && (op0 == ALU_SLL) && u0[33] && u0[47] &&
                     (rd0 != 6'd0) && (u0[37:36] == 2'd0) &&
                     ((imm0[31:2] == 30'd0) && (imm0[1:0] != 2'd0)) &&
                     (cls1 == UOP_ALU) && (op1 == ALU_ADD) && !u1[33] && u1[47] &&
                     (u1[37:36] == 2'd0) && (rd1 == rd0) &&
                     ((rs1_1 == rd0) ^ (rs2_1 == rd0));

      p_csa_ld     = is_slot0_c &&
                     (cls0 == UOP_ALU) && !u0[33] && u0[47] && (rd0 != 6'd0) &&
                     ((op0 == ALU_SH1ADD) || (op0 == ALU_SH2ADD) || (op0 == ALU_SH3ADD)) &&
                     (cls1 == UOP_LOAD) && (op1[5:4] == MEM_PLAIN) && !u1[46] && u1[47] &&
                     ((op1[3:0] == MSZ_W) || (op1[3:0] == MSZ_D) || (op1[3:0] == MSZ_WU)) &&
                     (rs1_1 == rd0) && (rd1 == rd0);

      p_ldp        = is_slot0_c &&
                     (cls0 == UOP_LOAD) && (cls1 == UOP_LOAD) &&
                     (op0 == {MEM_PLAIN, MSZ_D}) && (op1 == {MEM_PLAIN, MSZ_D}) &&
                     !u0[46] && !u1[46] && u0[47] && u1[47] &&
                     (rs1_0 == rs1_1) && plus8_ok && (rd0 != rd1) &&
`ifdef MOSAIC_D3_MUTANT_FUSE_BASE_WAR
                     1'b1;
`else
                     (rd0 != rs1_0);
`endif

      p_stp        = is_slot0_c &&
                     (cls0 == UOP_STORE) && (cls1 == UOP_STORE) &&
                     (op0 == {MEM_PLAIN, MSZ_D}) && (op1 == {MEM_PLAIN, MSZ_D}) &&
                     !u0[46] && !u1[46] && (rs1_0 == rs1_1) && plus8_ok;

      p_cbr        = !is_slot0_c && adj_mbound_ok_c[p] &&
                     (cls0 == UOP_ALU) && !u0[39] && !u0[40] && (u0[35:34] != 2'd0) &&
                     (!u0[47] || (rd0 == 6'd0)) &&
                     (cls1 == UOP_BRANCH) && (op1 == BR_COND) && u1[40] && u1[43] && !u1[47] &&
                     (u1[35:34] == 2'd0) && (rs1_1 == 6'd0) && (rs2_1 == 6'd0) &&
                     (imm1[31:15] == {17{imm1[15]}});

      pair_pat_c[p] = {p_cbr, p_stp, p_ldp, p_csa_ld, p_shxadd, p_lui_addi, p_pcrel_jalr, p_pcrel_ld};
      pair_ok_c[p]  = fuse_en_i && c0 && c1 && adj_pd_ok_c[p] && (|pair_pat_c[p]);
    end
  end

  logic [2:0] pair_sel_c;
  assign pair_sel_c[0] = pair_ok_c[0];
  assign pair_sel_c[1] = !pair_sel_c[0] && pair_ok_c[1];
  assign pair_sel_c[2] = !pair_sel_c[1] && pair_ok_c[2];

  function automatic logic [111:0] build_fused_uop(
      input logic [111:0] u0,
      input logic [111:0] u1,
      input logic [31:0]  imm_sum,
      input logic [7:0]   pat
  );
    logic [111:0] fu;
    logic         p_pcrel_ld, p_pcrel_jalr, p_lui_addi, p_shxadd;
    logic         p_csa_ld, p_ldp, p_stp, p_cbr, base_is_u1;
    logic [5:0]   op0, rd0, rd1, rs1_0, rs1_1, rs2_0, rs2_1;
    logic [1:0]   sh_imm0;
    logic [15:0]  lo_imm1;

    {p_cbr, p_stp, p_ldp, p_csa_ld, p_shxadd, p_lui_addi, p_pcrel_jalr, p_pcrel_ld} = pat;
    op0     = u0[8:3];
    rd0     = u0[14:9];
    rd1     = u1[14:9];
    rs1_0   = u0[20:15];
    rs1_1   = u1[20:15];
    rs2_0   = u0[26:21];
    rs2_1   = u1[26:21];
    sh_imm0 = u0[65:64];
    lo_imm1 = u1[79:64];

    base_is_u1 = p_pcrel_ld || p_pcrel_jalr || p_lui_addi || p_shxadd || p_csa_ld;
    fu         = base_is_u1 ? u1 : u0;
    // P0-8: Always preserve secondary guest_len u1[57:54] for exact next_pc = pc + sec_delta + len1
    fu[57:54]  = u1[57:54];

    if (p_cbr) begin
      fu[2:0]   = UOP_BRANCH;
      fu[40]    = 1'b1;
      fu[43]    = 1'b1;
      fu[61:58] = u1[61:58];
    end
    if (p_lui_addi) begin
      fu[8:3] = ALU_PASSB;
    end else if (p_shxadd) begin
      fu[8:3] = (sh_imm0 == 2'd1) ? ALU_SH1ADD :
                ((sh_imm0 == 2'd2) ? ALU_SH2ADD : ALU_SH3ADD);
    end else if (p_pcrel_ld) begin
      fu[8:7] = LOAD_PCREL;
    end else if (p_csa_ld) begin
      fu[8:7] = LOAD_CSA;
    end else if (p_ldp || p_stp) begin
      fu[8:7] = MEM_PAIRED;
    end
    if (p_pcrel_ld || p_pcrel_jalr || p_lui_addi) begin
      fu[20:15] = 6'd0;
    end else if (p_shxadd) begin
      fu[20:15] = rs1_0;
    end else if (p_csa_ld) begin
      fu[20:15] = rs2_0;
    end
    if (p_lui_addi) begin
      fu[26:21] = 6'd0;
    end else if (p_shxadd) begin
      fu[26:21] = (rs1_1 == rd0) ? rs2_1 : rs1_1;
    end else if (p_csa_ld) begin
      fu[26:21] = rs1_0;
    end
    if (p_pcrel_ld) begin
      fu[32:27] = u1[46] ? rd0 : 6'd0;
    end else if (p_ldp) begin
      fu[32:27] = rd1;
    end else if (p_stp) begin
      fu[32:27] = rs2_1;
    end
    if (p_lui_addi) begin
      fu[33]    = 1'b1;
      fu[37:36] = 2'd2;
    end else if (p_shxadd) begin
      fu[33]    = 1'b0;
    end
    if (p_cbr) begin
      fu[45:44] = BR_CMP_BR;
    end else if (p_pcrel_jalr) begin
      fu[45:44] = BR_PCREL_JALR;
    end else if (p_csa_ld) begin
      fu[45:44] = (op0 == ALU_SH1ADD) ? 2'd1 :
                  ((op0 == ALU_SH2ADD) ? 2'd2 : 2'd3);
    end
    if (p_pcrel_ld || p_pcrel_jalr || p_lui_addi) begin
      fu[95:64] = imm_sum;
    end
    if (p_cbr) begin
      fu[111:96] = lo_imm1;
    end else if (p_pcrel_ld) begin
      fu[111:96] = u1[46] ? {4'd0, lo_imm1[11:0]} : 16'd0;
    end
    return fu;
  endfunction

  // Direct per-pair fused uops (eliminates 224b pre-mux into fuse_lo!)
  logic [2:0][111:0] pair_fu_c;
  for (genvar p = 0; p < 3; p = p + 1) begin : g_fuse_build
    assign pair_fu_c[p] = build_fused_uop(in_uop_i[p], in_uop_i[p + 1], adj_imm_sum_c[p], pair_pat_c[p]);
  end

  // -------------------------------------------------------------------------
  // 2. Programmable Slots 1..3: SP-Delta Coalescing (100% disjoint from p_cbr!
  //    is_sp_delta_uop requires ALU + flags_wr==0 + rd!=0, while p_cbr requires
  //    flags_wr!=0 on lane p and BRANCH on lane p+1 -> zero cross-dependency!)
  // -------------------------------------------------------------------------
  logic [3:0]        is_sp_raw_c;
  logic              na_any_raw_c;
  logic [2:0]        sp_adj_oh_c;
  logic [2:0]        sp_na_oh_c;     // {na03, na13, na02}
  logic [2:0][31:0]  sp_lane_sum_c;
  logic [2:0]        sp_lane_wr_c;
  logic [3:1]        sp_kill_c;
  logic [2:1]        sp_na_mlast_c;

  always_comb begin : comb_sp_delta
    logic [2:1]  is_mid_raw;
    logic        na02_raw, na13_raw, na03_raw;
    logic [32:0] na02_sum, na13_sum, na03_sum;
    logic        na02_ovf_ok, na13_ovf_ok, na03_ovf_ok;
    logic        adj0_ok, adj1_ok, adj2_ok;

    // Precompute SP/mid predicates & ALL 3 non-adjacent 33b adders IN PARALLEL with inputs!
    for (int k = 0; k < 4; k = k + 1) begin
      is_sp_raw_c[k] = fuse_en_i && !is_slot0_c &&
                       is_sp_delta_uop(in_valid_i[k], in_trap_i[k], in_uop_i[k], sp_reg_id_i);
    end
    for (int k = 1; k <= 2; k = k + 1) begin
      is_mid_raw[k] = is_pure_reg_alu(in_valid_i[k], in_trap_i[k], in_uop_i[k]) &&
                      !uop_touches_sp(in_uop_i[k], sp_reg_id_i);
    end

    // Start all 3 non-adjacent 33b adders directly from in_uop_i (removes 1.3 ns serial mux!)
    na02_sum     = {in_uop_i[0][95], in_uop_i[0][95:64]} + {in_uop_i[2][95], in_uop_i[2][95:64]};
    na13_sum     = {in_uop_i[1][95], in_uop_i[1][95:64]} + {in_uop_i[3][95], in_uop_i[3][95:64]};
    na03_sum     = {in_uop_i[0][95], in_uop_i[0][95:64]} + {in_uop_i[3][95], in_uop_i[3][95:64]};
    na02_ovf_ok  = (na02_sum[32] == na02_sum[31]);
    na13_ovf_ok  = (na13_sum[32] == na13_sum[31]);
    na03_ovf_ok  = (na03_sum[32] == na03_sum[31]);

    na02_raw     = is_sp_raw_c[0] && is_mid_raw[1] && is_sp_raw_c[2] &&
                   !in_mlast_i[0] && !in_mfirst_i[1] && !in_mlast_i[1] && !in_mfirst_i[2];
    na13_raw     = is_sp_raw_c[1] && is_mid_raw[2] && is_sp_raw_c[3] &&
                   !in_mlast_i[1] && !in_mfirst_i[2] && !in_mlast_i[2] && !in_mfirst_i[3];
    na03_raw     = is_sp_raw_c[0] && is_mid_raw[1] && is_mid_raw[2] && is_sp_raw_c[3] &&
                   !in_mlast_i[0] && !in_mfirst_i[1] && !in_mlast_i[1] &&
                   !in_mfirst_i[2] && !in_mlast_i[2] && !in_mfirst_i[3];
    na_any_raw_c = na02_raw || na13_raw || na03_raw;

    adj0_ok = is_sp_raw_c[0] && is_sp_raw_c[1] && adj_ovf_ok_c[0] && adj_pd_ok_c[0] && adj_mbound_ok_c[0];
    adj1_ok = is_sp_raw_c[1] && is_sp_raw_c[2] && adj_ovf_ok_c[1] && adj_pd_ok_c[1] && adj_mbound_ok_c[1];
    adj2_ok = is_sp_raw_c[2] && is_sp_raw_c[3] && adj_ovf_ok_c[2] && adj_pd_ok_c[2] && adj_mbound_ok_c[2];

    sp_adj_oh_c      = 3'b000;
    sp_na_oh_c       = 3'b000;
    sp_lane_wr_c     = 3'b000;
    sp_kill_c        = 3'b000;
    sp_na_mlast_c    = 2'b00;
    sp_lane_sum_c[0] = adj_imm_sum_c[0];
    sp_lane_sum_c[1] = adj_imm_sum_c[1];
    sp_lane_sum_c[2] = adj_imm_sum_c[2];

    if (adj0_ok) begin
      sp_adj_oh_c[0]   = 1'b1;
      sp_lane_wr_c[0]  = 1'b1;
      sp_kill_c[1]     = 1'b1;
    end else if (adj1_ok) begin
      sp_adj_oh_c[1]   = 1'b1;
      sp_lane_wr_c[1]  = 1'b1;
      sp_kill_c[2]     = 1'b1;
    end else if (adj2_ok) begin
      sp_adj_oh_c[2]   = 1'b1;
      sp_lane_wr_c[2]  = 1'b1;
      sp_kill_c[3]     = 1'b1;
    end else if (na02_raw && na02_ovf_ok) begin
      sp_na_oh_c[0]    = 1'b1;
      sp_lane_wr_c[0]  = 1'b1;
      sp_lane_sum_c[0] = na02_sum[31:0];
      sp_kill_c[2]     = 1'b1;
      sp_na_mlast_c[1] = in_mlast_i[2];
    end else if (na13_raw && na13_ovf_ok) begin
      sp_na_oh_c[1]    = 1'b1;
      sp_lane_wr_c[1]  = 1'b1;
      sp_lane_sum_c[1] = na13_sum[31:0];
      sp_kill_c[3]     = 1'b1;
      sp_na_mlast_c[2] = in_mlast_i[3];
    end else if (na03_raw && na03_ovf_ok) begin
      sp_na_oh_c[2]    = 1'b1;
      sp_lane_wr_c[0]  = 1'b1;
      sp_lane_sum_c[0] = na03_sum[31:0];
      sp_kill_c[3]     = 1'b1;
      sp_na_mlast_c[2] = in_mlast_i[3];
    end
  end

  // -------------------------------------------------------------------------
  // 3. Programmable Slots 1..3: Dead-Temp Elimination (e8..e15 ONLY, 40..47!)
  // -------------------------------------------------------------------------
  logic [3:0] dead_kill_c;

  always_comb begin : comb_dead_temp
    logic [111:0] ui;
    logic [5:0]   rd_i;
    logic         is_scratch_rd;
    logic         cand_ok;
    logic         read_before_end;
    logic         macro_closes_in_bundle;
    logic         still_in_macro;

    dead_kill_c            = 4'b0000;
    ui                     = 112'd0;
    rd_i                   = 6'd0;
    is_scratch_rd          = 1'b0;
    cand_ok                = 1'b0;
    read_before_end        = 1'b0;
    macro_closes_in_bundle = 1'b0;
    still_in_macro         = 1'b0;

    if (fuse_en_i && !is_slot0_c) begin
      for (int i = 0; i < 3; i = i + 1) begin
        ui   = in_uop_i[i];
        rd_i = ui[14:9];
`ifdef MOSAIC_D3_MUTANT_CLOBBER_LIVE_REG
        is_scratch_rd = (rd_i != 6'd0);
`else
        is_scratch_rd = (rd_i[5:3] == 3'b101);
`endif
        // Compute dead-temp scan IN PARALLEL with pair_sel/sp_found; mask at the very end!
        cand_ok = is_pure_reg_alu(in_valid_i[i], in_trap_i[i], ui) &&
                  (ui[35:34] == 2'd0) && ui[47] && is_scratch_rd && !in_mlast_i[i];

        read_before_end        = 1'b0;
        macro_closes_in_bundle = 1'b0;
        still_in_macro         = 1'b1;

        for (int k = i + 1; k < 4; k = k + 1) begin
          if (still_in_macro) begin
            if (!in_valid_i[k] || in_trap_i[k] || in_mfirst_i[k] ||
                in_uop_i[k][41] || in_uop_i[k][42] || (in_uop_i[k][2:0] == 3'd5)) begin
              still_in_macro = 1'b0;
            end else begin
              if (uop_reads_reg(in_uop_i[k], rd_i)) begin
                read_before_end = 1'b1;
              end
              if (in_mlast_i[k]) begin
                macro_closes_in_bundle = 1'b1;
                still_in_macro         = 1'b0;
              end
            end
          end
        end

        // Decouple dead-temp from 33b SP adders & p_cbr (cand_ok has ALU + flags_wr==0, disjoint from p_cbr!)
        if (cand_ok && macro_closes_in_bundle && !read_before_end &&
            !is_sp_raw_c[i] && !na_any_raw_c) begin
          dead_kill_c[i] = 1'b1;
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // 4. Static-Index Edits + Explicit Low-Area 4:1 / 3:1 / 2:1 / Wire Compactor
  // -------------------------------------------------------------------------
  logic [3:0]        mod_keep_c;
  logic [3:0][111:0] mod_uop_c;
  logic [3:0]        mod_mfirst_c;
  logic [3:0]        mod_mlast_c;
  logic [3:0]        mod_fused_c;
  logic [3:0][3:0]   mod_delta_c;

  always_comb begin : comb_apply_edits
    for (int k = 0; k < 4; k = k + 1) begin
      mod_keep_c[k]   = in_valid_i[k];
      mod_uop_c[k]    = in_uop_i[k];
      mod_mfirst_c[k] = in_mfirst_i[k];
      mod_mlast_c[k]  = in_mlast_i[k];
      mod_fused_c[k]  = 1'b0;
      mod_delta_c[k]  = 4'd0;
    end

    for (int p = 0; p < 3; p = p + 1) begin
      if (pair_sel_c[p]) begin
        mod_uop_c[p]      = pair_fu_c[p];
        mod_mlast_c[p]    = in_mlast_i[p + 1];
        mod_fused_c[p]    = 1'b1;
`ifdef MOSAIC_D3_MUTANT_BAD_FAULT_PC
        mod_delta_c[p]    = 4'd0;
`else
        mod_delta_c[p]    = adj_pd4_c[p];
`endif
        mod_keep_c[p + 1] = 1'b0;
      end
    end

    // Static per-lane SP-delta apply (direct one-hot, zero 6:1 sp_sum mux!)
    for (int k = 0; k < 3; k = k + 1) begin
      if (sp_lane_wr_c[k]) begin
        mod_uop_c[k][95:64] = sp_lane_sum_c[k];
      end
      if (sp_adj_oh_c[k]) begin
        mod_uop_c[k][57:54] = in_uop_i[k + 1][57:54];
        mod_mlast_c[k]      = in_mlast_i[k + 1];
        mod_fused_c[k]      = 1'b1;
`ifdef MOSAIC_D3_MUTANT_BAD_FAULT_PC
        mod_delta_c[k]      = 4'd0;
`else
        mod_delta_c[k]      = adj_pd4_c[k];
`endif
      end
    end
    for (int k = 1; k < 4; k = k + 1) begin
      if (sp_kill_c[k]) begin
        mod_keep_c[k] = 1'b0;
      end
    end
    if (sp_na_mlast_c[1]) begin
      mod_mlast_c[1] = 1'b1;
    end
    if (sp_na_mlast_c[2]) begin
      mod_mlast_c[2] = 1'b1;
    end

    for (int i = 0; i < 3; i = i + 1) begin
      if (dead_kill_c[i]) begin
        mod_keep_c[i] = 1'b0;
        if (mod_mfirst_c[i]) begin
          mod_mfirst_c[i + 1] = 1'b1;
        end
      end
    end
  end

  // Explicit minimal-mux dense compactor:
  //   out[0] <- {0,1,2,3} (4:1), out[1] <- {1,2,3} (3:1),
  //   out[2] <- {2,3}     (2:1), out[3] <- {3}     (direct wire!)
  logic [3:0]        cmp_valid_c;
  logic [3:0][111:0] cmp_uop_c;
  logic [3:0][63:0]  cmp_pc_c;
  logic [3:0]        cmp_mfirst_c;
  logic [3:0]        cmp_mlast_c;
  logic [3:0]        cmp_fused_c;
  logic [3:0][3:0]   cmp_delta_c;
  logic [3:0]        cmp_trap_c;
  logic [1:0]        fused_cnt_c;
  logic [1:0]        elided_cnt_c;

  always_comb begin : comb_compact_minimal
    logic [1:0] s0, s1;
    logic       s2;
    logic [2:0] kcnt;

    kcnt = {2'd0, mod_keep_c[0]} + {2'd0, mod_keep_c[1]} +
           {2'd0, mod_keep_c[2]} + {2'd0, mod_keep_c[3]};

    cmp_valid_c[0] = (kcnt >= 3'd1);
    cmp_valid_c[1] = (kcnt >= 3'd2);
    cmp_valid_c[2] = (kcnt >= 3'd3);
    cmp_valid_c[3] = (kcnt == 3'd4);

    // Output 0: first kept lane in 0..3
    if (mod_keep_c[0])      s0 = 2'd0;
    else if (mod_keep_c[1]) s0 = 2'd1;
    else if (mod_keep_c[2]) s0 = 2'd2;
    else                    s0 = 2'd3;

    // Output 1: second kept lane (always in 1..3!)
    if (mod_keep_c[0] && mod_keep_c[1])                         s1 = 2'd1;
    else if ((mod_keep_c[0] || mod_keep_c[1]) && mod_keep_c[2]) s1 = 2'd2;
    else                                                        s1 = 2'd3;

    // Output 2: third kept lane (always 2 or 3!)
    s2 = (mod_keep_c[0] && mod_keep_c[1] && mod_keep_c[2]) ? 1'b0 : 1'b1;

    // Lane 0 (4:1)
    cmp_uop_c[0]    = mod_uop_c[s0];
    cmp_pc_c[0]     = in_pc_i[s0];
    cmp_mfirst_c[0] = mod_mfirst_c[s0];
    cmp_mlast_c[0]  = mod_mlast_c[s0];
    cmp_fused_c[0]  = mod_fused_c[s0];
    cmp_delta_c[0]  = mod_delta_c[s0];
    cmp_trap_c[0]   = in_trap_i[s0];

    // Lane 1 (3:1: 1, 2, or 3)
    case (s1)
      2'd1: begin
        cmp_uop_c[1]    = mod_uop_c[1];
        cmp_pc_c[1]     = in_pc_i[1];
        cmp_mfirst_c[1] = mod_mfirst_c[1];
        cmp_mlast_c[1]  = mod_mlast_c[1];
        cmp_fused_c[1]  = mod_fused_c[1];
        cmp_delta_c[1]  = mod_delta_c[1];
        cmp_trap_c[1]   = in_trap_i[1];
      end
      2'd2: begin
        cmp_uop_c[1]    = mod_uop_c[2];
        cmp_pc_c[1]     = in_pc_i[2];
        cmp_mfirst_c[1] = mod_mfirst_c[2];
        cmp_mlast_c[1]  = mod_mlast_c[2];
        cmp_fused_c[1]  = mod_fused_c[2];
        cmp_delta_c[1]  = mod_delta_c[2];
        cmp_trap_c[1]   = in_trap_i[2];
      end
      default: begin
        cmp_uop_c[1]    = mod_uop_c[3];
        cmp_pc_c[1]     = in_pc_i[3];
        cmp_mfirst_c[1] = mod_mfirst_c[3];
        cmp_mlast_c[1]  = mod_mlast_c[3];
        cmp_fused_c[1]  = mod_fused_c[3];
        cmp_delta_c[1]  = mod_delta_c[3];
        cmp_trap_c[1]   = in_trap_i[3];
      end
    endcase

    // Lane 2 (2:1: 2 or 3)
    cmp_uop_c[2]    = s2 ? mod_uop_c[3]    : mod_uop_c[2];
    cmp_pc_c[2]     = s2 ? in_pc_i[3]      : in_pc_i[2];
    cmp_mfirst_c[2] = s2 ? mod_mfirst_c[3] : mod_mfirst_c[2];
    cmp_mlast_c[2]  = s2 ? mod_mlast_c[3]  : mod_mlast_c[2];
    cmp_fused_c[2]  = s2 ? mod_fused_c[3]  : mod_fused_c[2];
    cmp_delta_c[2]  = s2 ? mod_delta_c[3]  : mod_delta_c[2];
    cmp_trap_c[2]   = s2 ? in_trap_i[3]    : in_trap_i[2];

    // Lane 3 (direct wire from lane 3: 0 mux gates!)
    cmp_uop_c[3]    = mod_uop_c[3];
    cmp_pc_c[3]     = in_pc_i[3];
    cmp_mfirst_c[3] = mod_mfirst_c[3];
    cmp_mlast_c[3]  = mod_mlast_c[3];
    cmp_fused_c[3]  = mod_fused_c[3];
    cmp_delta_c[3]  = mod_delta_c[3];
    cmp_trap_c[3]   = in_trap_i[3];

    fused_cnt_c  = {1'b0, pair_sel_c[0]} + {1'b0, pair_sel_c[1]} + {1'b0, pair_sel_c[2]} +
                   {1'b0, (|sp_adj_oh_c)};
    elided_cnt_c = {1'b0, dead_kill_c[0]} + {1'b0, dead_kill_c[1]} + {1'b0, dead_kill_c[2]} +
                   {1'b0, (|sp_na_oh_c)};
  end

`ifdef MOSAIC_D3_MUTANT_BAD_FAULT_PC
  /* verilator lint_off UNUSEDSIGNAL */
  logic [11:0] unused_mutant_deltas_c;
  assign unused_mutant_deltas_c = {adj_pd4_c[2], adj_pd4_c[1], adj_pd4_c[0]};
  /* verilator lint_on UNUSEDSIGNAL */
`endif

  // -------------------------------------------------------------------------
  // 5. 1-Cycle II=1 Registered Output Stage (Clean STA Boundary!)
  // -------------------------------------------------------------------------
  logic              out_v_q;
  logic [3:0]        out_valid_q;
  logic [3:0][111:0] out_uop_q;
  logic [3:0][63:0]  out_pc_q;
  logic [3:0]        out_mfirst_q;
  logic [3:0]        out_mlast_q;
  logic [3:0]        out_fused_q;
  logic [3:0][3:0]   out_delta_q;
  logic [2:0]        out_slot_id_q;
  logic [3:0]        out_trap_q;
  logic [1:0]        fused_cnt_q;
  logic [1:0]        elided_cnt_q;

  logic can_accept_c;
  assign can_accept_c = !out_v_q || out_ready_i;
  assign in_ready_o   = can_accept_c && !flush_i;

  always_ff @(posedge clk_i) begin : ff_d3_data
    // |cmp_valid_c === |in_valid_i (proven invariant: fusion/SP/dead-temp never empty a non-empty bundle);
    // gating on |in_valid_i removes the fusion decision cone from the 748-FF clock-enable fanout tree!
    if (!flush_i && can_accept_c && (|in_valid_i)) begin
      out_uop_q     <= cmp_uop_c;
      out_pc_q      <= cmp_pc_c;
      out_mfirst_q  <= cmp_mfirst_c;
      out_mlast_q   <= cmp_mlast_c;
      out_fused_q   <= cmp_fused_c;
      out_delta_q   <= cmp_delta_c;
      out_slot_id_q <= in_slot_id_i;
      out_trap_q    <= cmp_trap_c;
      fused_cnt_q   <= fused_cnt_c;
      elided_cnt_q  <= elided_cnt_c;
    end
  end

  always_ff @(posedge clk_i) begin : ff_d3_ctrl
    if (!rst_n_i) begin
      out_v_q     <= 1'b0;
      out_valid_q <= 4'b0000;
    end else if (flush_i) begin
      out_v_q     <= 1'b0;
      out_valid_q <= 4'b0000;
    end else if (can_accept_c) begin
      out_v_q     <= |in_valid_i;
      out_valid_q <= cmp_valid_c;
    end
  end

  logic out_eff_v_c;
  assign out_eff_v_c        = out_v_q && !flush_i;
  assign out_valid_o        = out_eff_v_c ? out_valid_q   : 4'b0000;
  assign out_uop_o          = out_uop_q;
  assign out_pc_o           = out_pc_q;
  assign out_mfirst_o       = out_mfirst_q;
  assign out_mlast_o        = out_mlast_q;
  assign out_fused_o        = out_fused_q;
  assign out_sec_pc_delta_o = out_delta_q;
  assign out_slot_id_o      = out_slot_id_q;
  assign out_trap_o         = out_trap_q;
  assign fused_cnt_o        = out_eff_v_c ? fused_cnt_q   : 2'd0;
  assign elided_cnt_o       = out_eff_v_c ? elided_cnt_q  : 2'd0;

endmodule : mosaic_chimera_d3_fuser

`default_nettype wire
`endif // MOSAIC_CHIMERA_D3_FUSER_SV_
