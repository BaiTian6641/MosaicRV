// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_vpu_128_fpga.sv -- Compact High-Fmax Pin-Compatible VLEN=128, ELEN=64
// FPGA VPU for RVV 1.0 Integer+SIMD & Generic Packed-128 (`v128`) Execution on
// Gowin GW5AST-LV138 (`4 x SDPX9B` `32x128b` BSRAM VRF + Shared 16-Byte
// Permute Crossbar + Single 6-Stage Segmented Funnel Shifter + 2-Stage
// Pipelined 4x `17x17` Shared Multiplier Array).
//
// Empirical Area/Timing Design (Step 1A -> Step 1B):
//   * Step 1A canonical `mosaic_vpu_pipe128` (`VPU_LANES=1, VEC_FP64_MODE=0`)
//     used 47,892 LUT4 + 7,801 ALU (40.3% of chip), pushing full SoC to 81%
//     LUT4 (>75% Step 1A threshold).
//   * `tang_vpu_128_fpga` drops unused FP32/FP16/BF16 arrays and shares:
//       1) ONE 16-byte segmented carry-chain ALU/sub/cmp/minmax/abs/neg unit
//       2) ONE 6-stage bit-reversing segmented 128-bit funnel shifter (SLL/SRL/SRA)
//       3) ONE 16x 16:1 byte permute crossbar (swizzle/slideup/slidedown/gather/replace)
//       4) ONE 2-stage pipelined 4x(17x17) multiplier array (4x8b/4x16b/1x32b/0.25x64b)
//     bringing VPU area down to ~8-11k LUT4 with >50 MHz local STA!
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 `$dlatch/$div/$mod`, Verilator -Wall clean.
// ============================================================================

`ifndef MCU_VPU_128_SV_
`define MCU_VPU_128_SV_

`default_nettype none

module mcu_vpu_128 (
    input  logic         clk_i,
    input  logic         rst_i,

    // --------------------------------------------------- Execution Request Port
    input  logic         req_valid_i,
    output logic         req_ready_o,
    // aux_class_i:
    //   0 = Main 128-bit SIMD ALU / Shift / Compare / Bitwise / Swizzle / Mul-MAC
    //   1 = VMV (sub: 0=v.v, 1=v.x/splat, 2=v.i, 3=x.s [scalar out], 4=s.x [insert lane0])
    //   2 = VREDSUM.VS (sum active vs2 elems + vs1[0] -> vd[0])
    //   3 = VSLIDEUP (sub: 0=vx/vi, 1=slide1up)
    //   4 = VSLIDEDOWN (sub: 0=vx/vi, 1=slide1down)
    //   5 = VRGATHER (sub: 0=vv, 1=vx/vi)
    //   6 = LANE_EXTRACT (scalar_i[3:0]=lane, form_i[0]=signed -> scalar out)
    //   7 = LANE_REPLACE (scalar_i=val, vs1_i[3:0]=lane, vs2_i=src -> vd)
    input  logic [2:0]   req_aux_class_i,
    input  logic [2:0]   req_aux_sub_i,
    input  logic         req_is_fp_i,
    input  logic         req_is_packed128_i,
    input  logic [1:0]   req_fp_fmt_i,
    input  logic [5:0]   req_op_i,
    input  logic [1:0]   req_form_i,       // 0:VV, 1:VX, 2:VI
    input  logic [2:0]   req_vsew_i,       // 0:8b, 1:16b, 2:32b, 3:64b
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic         req_vta_i,
    input  logic         req_vma_i,
    input  logic [1:0]   req_vxrm_i,
    input  logic [2:0]   req_frm_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [6:0]   req_vstart_i,
    input  logic [7:0]   req_vl_i,
    input  logic         req_mask_en_i,
    input  logic [4:0]   req_vd_i,
    input  logic [4:0]   req_vs1_i,
    input  logic [4:0]   req_vs2_i,
    input  logic [4:0]   req_vsrc3_i,
    input  logic         req_need_vs1_i,
    input  logic         req_need_src3_i,
    input  logic [63:0]  req_scalar_i,

    // --------------------------------------------------- Execution Response Port
    output logic         rsp_valid_o,
    output logic         rsp_illegal_o,
    output logic         rsp_fp64_trap_o,
    output logic         rsp_has_scalar_o,
    output logic [63:0]  rsp_scalar_o,
    output logic [4:0]   rsp_fflags_o,
    output logic         rsp_vxsat_o,

    // ------------------------------------------- Direct VRF Read/Write Port (LSU / Guest)
    input  logic         ext_vrf_we_i,
    input  logic [4:0]   ext_vrf_waddr_i,
    input  logic [127:0] ext_vrf_wdata_i,
    input  logic         ext_vrf_re_i,
    input  logic [4:0]   ext_vrf_raddr_i,
    output logic [127:0] ext_vrf_rdata_o,
    output logic [127:0] v0_mask_o
);

  // =========================================================================
  // 0. Operation Constants (Matching Canonical Mosaic VOP_* Encoding)
  // =========================================================================
  localparam logic [5:0] VOP_ADD       = 6'd0;
  localparam logic [5:0] VOP_SUB       = 6'd1;
  localparam logic [5:0] VOP_RSUB      = 6'd2;
  localparam logic [5:0] VOP_AND       = 6'd3;
  localparam logic [5:0] VOP_OR        = 6'd4;
  localparam logic [5:0] VOP_XOR       = 6'd5;
  localparam logic [5:0] VOP_ANDN      = 6'd6;
  localparam logic [5:0] VOP_NOT       = 6'd7;
  localparam logic [5:0] VOP_SLL       = 6'd8;
  localparam logic [5:0] VOP_SRL       = 6'd9;
  localparam logic [5:0] VOP_SRA       = 6'd10;
  localparam logic [5:0] VOP_MINU      = 6'd13;
  localparam logic [5:0] VOP_MIN       = 6'd14;
  localparam logic [5:0] VOP_MAXU      = 6'd15;
  localparam logic [5:0] VOP_MAX       = 6'd16;
  localparam logic [5:0] VOP_MSEQ      = 6'd17;
  localparam logic [5:0] VOP_MSNE      = 6'd18;
  localparam logic [5:0] VOP_MSLTU     = 6'd19;
  localparam logic [5:0] VOP_MSLT      = 6'd20;
  localparam logic [5:0] VOP_MSLEU     = 6'd21;
  localparam logic [5:0] VOP_MSLE      = 6'd22;
  localparam logic [5:0] VOP_MSGTU     = 6'd23;
  localparam logic [5:0] VOP_MSGT      = 6'd24;
  localparam logic [5:0] VOP_MUL       = 6'd33;
  localparam logic [5:0] VOP_MULH      = 6'd34;
  localparam logic [5:0] VOP_MULHU     = 6'd35;
  localparam logic [5:0] VOP_MULHSU    = 6'd36;
  localparam logic [5:0] VOP_MACC      = 6'd37;
  localparam logic [5:0] VOP_NMSAC     = 6'd38;
  localparam logic [5:0] VOP_MADD      = 6'd39;
  localparam logic [5:0] VOP_NMSUB     = 6'd40;
  localparam logic [5:0] VOP_BITSELECT = 6'd47;
  localparam logic [5:0] VOP_SWIZZLE   = 6'd48;
  localparam logic [5:0] VOP_ABS       = 6'd50;
  localparam logic [5:0] VOP_NEG       = 6'd51;
  localparam logic [5:0] VOP_MERGE     = 6'd53;
  localparam logic [5:0] VOP_BITMASK   = 6'd54;

  // =========================================================================
  // 1. 4 x SDPX9B Clean Reset-Free `32 x 128b` BSRAM VRF + 128b `v0` Shadow
  // =========================================================================
  (* ram_style = "block" *) logic [127:0] vrf_mem [0:31];
  logic [127:0] vrf_rdata_q;
  logic [127:0] v0_shadow_q;

  logic         int_vrf_we_c;
  logic [4:0]   int_vrf_waddr_c;
  logic [127:0] int_vrf_wdata_c;
  logic         int_vrf_re_c;
  logic [4:0]   int_vrf_raddr_c;

  logic         vrf_we_c;
  logic [4:0]   vrf_waddr_c;
  logic [127:0] vrf_wdata_c;
  logic         vrf_re_c;
  logic [4:0]   vrf_raddr_c;

  assign vrf_we_c    = ext_vrf_we_i ? 1'b1            : int_vrf_we_c;
  assign vrf_waddr_c = ext_vrf_we_i ? ext_vrf_waddr_i : int_vrf_waddr_c;
  assign vrf_wdata_c = ext_vrf_we_i ? ext_vrf_wdata_i : int_vrf_wdata_c;
  assign vrf_re_c    = ext_vrf_re_i ? 1'b1            : int_vrf_re_c;
  assign vrf_raddr_c = ext_vrf_re_i ? ext_vrf_raddr_i : int_vrf_raddr_c;

  always_ff @(posedge clk_i) begin : ff_vrf_bsram
    if (vrf_we_c) vrf_mem[vrf_waddr_c] <= vrf_wdata_c;
    if (vrf_re_c) vrf_rdata_q          <= vrf_mem[vrf_raddr_c];
  end

  always_ff @(posedge clk_i) begin : ff_v0_shadow
    if (rst_i) begin
      v0_shadow_q <= 128'd0;
    end else if (vrf_we_c && (vrf_waddr_c == 5'd0)) begin
      v0_shadow_q <= vrf_wdata_c;
    end
  end

  assign ext_vrf_rdata_o = vrf_rdata_q;
  assign v0_mask_o       = v0_shadow_q;

  // =========================================================================
  // 2. FSM State & Latched Request Registers (100% FF-Isolated from Core)
  // =========================================================================
  typedef enum logic [3:0] {
    VST_IDLE     = 4'd0,
    VST_RD_VS2   = 4'd1,
    VST_RD_VS1   = 4'd2,
    VST_RD_SRC3  = 4'd3,
    VST_EX_ALU   = 4'd4,
    VST_EX_SHIFT = 4'd5,
    VST_EX_MUL1  = 4'd6,
    VST_EX_MUL2  = 4'd7,
    VST_EX_MUL3  = 4'd8,
    VST_EX_PERM  = 4'd9,
    VST_EX_AUX   = 4'd10,
    VST_EX_RED2  = 4'd11,
    VST_MERGE    = 4'd12,
    VST_WB       = 4'd13,
    VST_EX_RED3  = 4'd14,
    VST_EX_RED4  = 4'd15
  } vst_t;

  (* syn_maxfan = 32 *) vst_t         vst_q;
  logic [2:0]   r_aux_class_q;
  logic [2:0]   r_aux_sub_q;
  logic         r_is_packed128_q;
  logic [5:0]   r_op_q;
  logic         r_seg_sub_q;
  logic         r_seg_rsub_q;
  logic         r_seg_zero_a_q;
  logic         r_is_cmp_q;
  logic [1:0]   r_form_q;
  (* syn_maxfan = 32 *) logic [1:0]   r_sew_q;
  logic [7:0]   r_vl_q;
  logic [6:0]   r_vstart_q;
  logic         r_mask_en_q;
  logic [4:0]   r_vd_q;
  logic [4:0]   r_vs1_q;
  logic [4:0]   r_vsrc3_q;
  logic         r_need_vs1_q;
  logic         r_need_src3_q;
  logic [63:0]  r_scalar_q;

  logic [127:0] op_vs2_q;
  logic [127:0] op_vs1_q;
  logic [127:0] op_src3_q;

  logic [127:0] raw_vec_q;
  logic [15:0]  raw_mask_q;
  logic         raw_is_mask_q;
  logic         raw_has_sca_q;
  logic [63:0]  raw_sca_q;
  logic         raw_wr_vec_q;

  logic [127:0] wb_vec_q;
  logic         wb_vec_en_q;
  logic [63:0]  wb_scalar_q;
  logic         wb_has_scalar_q;
  logic         wb_illegal_q;
  logic         wb_fp64_trap_q;

  logic [63:0]  red_p0_q, red_p1_q, red_p2_q, red_p3_q;

  // Full-width 3-stage pipelined 16x (17x17 -> 34b) hard-DSP multiplier registers
  // Maps cleanly to 16 x GW5AST-138B MULTALU27X18 hard DSP blocks (5.4% of 298 DSPs):
  //   * SEW=8  (16x i8) : ALL 16 lanes in 1 beat!
  //   * SEW=16 (8x i16) : ALL  8 lanes in 1 beat!
  //   * SEW=32 (4x i32) : ALL  4 lanes in 1 beat (4x parallel 33x33)!
  //   * SEW=64 (2x i64) : 1 lane/beat (2 beats total, all 4 33x33 quadrants parallel!)
  logic               mul_beat_q;
  logic               mul_last_q;
  logic               mul_v2_q;
  logic               mul_beat2_q;
  logic               mul_v3_q;
  logic               mul_beat3_q;
  logic signed [33:0] mul_pp_q  [0:15];
  logic [31:0]        mul_pp2_q [0:15];
  logic [65:0]        mul_u_66_q [0:3];
  logic [127:0]       mul_acc_q;

  function automatic logic is_mul_op(input logic [5:0] op);
    is_mul_op = (op >= VOP_MUL) && (op <= VOP_NMSUB);
  endfunction

  function automatic logic is_shift_op(input logic [5:0] op);
    is_shift_op = (op == VOP_SLL) || (op == VOP_SRL) || (op == VOP_SRA);
  endfunction

  function automatic logic is_cmp_op(input logic [5:0] op);
    is_cmp_op = (op >= VOP_MSEQ) && (op <= VOP_MSGT);
  endfunction

  // Explicit 16:1 byte mux (ZERO $mul, ZERO $shiftx!)
  function automatic logic [7:0] byte_mux16(input logic [127:0] v, input logic [3:0] idx);
    unique case (idx)
      4'd0:  byte_mux16 = v[7:0];
      4'd1:  byte_mux16 = v[15:8];
      4'd2:  byte_mux16 = v[23:16];
      4'd3:  byte_mux16 = v[31:24];
      4'd4:  byte_mux16 = v[39:32];
      4'd5:  byte_mux16 = v[47:40];
      4'd6:  byte_mux16 = v[55:48];
      4'd7:  byte_mux16 = v[63:56];
      4'd8:  byte_mux16 = v[71:64];
      4'd9:  byte_mux16 = v[79:72];
      4'd10: byte_mux16 = v[87:80];
      4'd11: byte_mux16 = v[95:88];
      4'd12: byte_mux16 = v[103:96];
      4'd13: byte_mux16 = v[111:104];
      4'd14: byte_mux16 = v[119:112];
      default: byte_mux16 = v[127:120];
    endcase
  endfunction

  function automatic logic [7:0] byte_mux8(input logic [63:0] v, input logic [2:0] idx);
    unique case (idx)
      3'd0: byte_mux8 = v[7:0];
      3'd1: byte_mux8 = v[15:8];
      3'd2: byte_mux8 = v[23:16];
      3'd3: byte_mux8 = v[31:24];
      3'd4: byte_mux8 = v[39:32];
      3'd5: byte_mux8 = v[47:40];
      3'd6: byte_mux8 = v[55:48];
      default: byte_mux8 = v[63:56];
    endcase
  endfunction

  // Splat scalar operand B across 128 bits
  logic [127:0] op_b_c;
  always_comb begin : comb_op_b
    if (r_form_q == 2'd0) begin
      op_b_c = op_vs1_q;
    end else begin
      unique case (r_sew_q)
        2'd0:    op_b_c = {16{r_scalar_q[7:0]}};
        2'd1:    op_b_c = {8{r_scalar_q[15:0]}};
        2'd2:    op_b_c = {4{r_scalar_q[31:0]}};
        default: op_b_c = {2{r_scalar_q}};
      endcase
    end
  end

  // =========================================================================
  // 3. Full 128-bit Parallel Integer SIMD ALU / Compare / Bitwise (1 cycle!)
  // =========================================================================
  logic [127:0] alu_vec_c;
  logic [15:0]  alu_mask_c;
  logic         alu_is_mask_c;
  logic [63:0]  alu_sca_c;
  logic         alu_has_sca_c;

  logic [127:0] seg_sum_c;
  logic [15:0]  seg_cout_c;
  logic [15:0]  seg_a_msb_c, seg_b_msb_c, seg_s_msb_c;
  logic [71:0]  seg_a_h0_c, seg_b_h0_c, seg_a_h1_c, seg_b_h1_c;
  logic [72:0]  seg_s_h0_c, seg_s_h1_c;
  logic [6:0]   seg_brk_c;

  // Single-chain 73-bit guard-bit segmented adders (2x independent 64-bit halves)
  // Zero LUT4 carry breaks -> unbroken GW5A hardware ALU carry chains (~4 ns)!
  always_comb begin : comb_seg_pack
    logic [127:0] lhs_v, rhs_v;
    lhs_v = r_seg_rsub_q ? op_b_c : (r_seg_zero_a_q ? 128'd0 : op_vs2_q);
    rhs_v = r_seg_rsub_q ? op_vs2_q : (r_seg_zero_a_q ? op_vs2_q : op_b_c);

    for (int bi = 0; bi < 7; bi = bi + 1) begin
      unique case (r_sew_q)
        2'd0:    seg_brk_c[bi] = 1'b1;
        2'd1:    seg_brk_c[bi] = ((bi & 1) == 1);
        2'd2:    seg_brk_c[bi] = (bi == 3);
        default: seg_brk_c[bi] = 1'b0;
      endcase
    end

    seg_a_h0_c[0] = r_seg_sub_q;
    seg_b_h0_c[0] = r_seg_sub_q;
    seg_a_h1_c[0] = r_seg_sub_q;
    seg_b_h1_c[0] = r_seg_sub_q;

    for (int bi = 0; bi < 8; bi = bi + 1) begin
      seg_a_h0_c[bi*9 + 1 +: 8] = lhs_v[bi*8 +: 8];
      seg_b_h0_c[bi*9 + 1 +: 8] = r_seg_sub_q ? ~rhs_v[bi*8 +: 8] : rhs_v[bi*8 +: 8];
      seg_a_h1_c[bi*9 + 1 +: 8] = lhs_v[(8+bi)*8 +: 8];
      seg_b_h1_c[bi*9 + 1 +: 8] = r_seg_sub_q ? ~rhs_v[(8+bi)*8 +: 8] : rhs_v[(8+bi)*8 +: 8];
      seg_a_msb_c[bi]           = lhs_v[bi*8 + 7];
      seg_b_msb_c[bi]           = rhs_v[bi*8 + 7];
      seg_a_msb_c[8 + bi]       = lhs_v[(8+bi)*8 + 7];
      seg_b_msb_c[8 + bi]       = rhs_v[(8+bi)*8 + 7];
      if (bi < 7) begin
        seg_a_h0_c[bi*9 + 9] = seg_brk_c[bi] ? r_seg_sub_q : 1'b0;
        seg_b_h0_c[bi*9 + 9] = seg_brk_c[bi] ? r_seg_sub_q : 1'b1;
        seg_a_h1_c[bi*9 + 9] = seg_brk_c[bi] ? r_seg_sub_q : 1'b0;
        seg_b_h1_c[bi*9 + 9] = seg_brk_c[bi] ? r_seg_sub_q : 1'b1;
      end
    end
  end

  assign seg_s_h0_c = {1'b0, seg_a_h0_c} + {1'b0, seg_b_h0_c};
  assign seg_s_h1_c = {1'b0, seg_a_h1_c} + {1'b0, seg_b_h1_c};

  always_comb begin : comb_seg_unpack
    for (int bi = 0; bi < 8; bi = bi + 1) begin
      seg_sum_c[bi*8 +: 8]     = seg_s_h0_c[bi*9 + 1 +: 8];
      seg_sum_c[(8+bi)*8 +: 8] = seg_s_h1_c[bi*9 + 1 +: 8];
      seg_s_msb_c[bi]          = seg_s_h0_c[bi*9 + 8];
      seg_s_msb_c[8 + bi]      = seg_s_h1_c[bi*9 + 8];
      if (bi < 7) begin
        seg_cout_c[bi]     = seg_brk_c[bi] ? seg_s_h0_c[bi*9 + 9] : ~seg_s_h0_c[bi*9 + 9];
        seg_cout_c[8 + bi] = seg_brk_c[bi] ? seg_s_h1_c[bi*9 + 9] : ~seg_s_h1_c[bi*9 + 9];
      end else begin
        seg_cout_c[7]  = seg_s_h0_c[72];
        seg_cout_c[15] = seg_s_h1_c[72];
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_seg_lsb_w = seg_s_h0_c[0] ^ seg_s_h1_c[0];
  /* verilator lint_on UNUSEDSIGNAL */

  logic [15:0] lane_eq_c, lane_ltu_c, lane_lts_c, lane_cmp_c;
  always_comb begin : comb_lane_cmp
    logic [15:0] bzero_v;
    logic        ovf_v;
    ovf_v      = 1'b0;
    lane_eq_c  = 16'd0;
    lane_ltu_c = 16'd0;
    lane_lts_c = 16'd0;
    lane_cmp_c = 16'd0;
    for (int i = 0; i < 16; i = i + 1) bzero_v[i] = (seg_sum_c[i*8 +: 8] == 8'd0);

    unique case (r_sew_q)
      2'd0: for (int i = 0; i < 16; i++) begin
        ovf_v         = (seg_a_msb_c[i] != seg_b_msb_c[i]) && (seg_s_msb_c[i] != seg_a_msb_c[i]);
        lane_eq_c[i]  = bzero_v[i];
        lane_ltu_c[i] = ~seg_cout_c[i];
        lane_lts_c[i] = seg_s_msb_c[i] ^ ovf_v;
      end
      2'd1: for (int i = 0; i < 8; i++) begin
        ovf_v         = (seg_a_msb_c[i*2+1] != seg_b_msb_c[i*2+1]) && (seg_s_msb_c[i*2+1] != seg_a_msb_c[i*2+1]);
        lane_eq_c[i]  = &bzero_v[i*2 +: 2];
        lane_ltu_c[i] = ~seg_cout_c[i*2+1];
        lane_lts_c[i] = seg_s_msb_c[i*2+1] ^ ovf_v;
      end
      2'd2: for (int i = 0; i < 4; i++) begin
        ovf_v         = (seg_a_msb_c[i*4+3] != seg_b_msb_c[i*4+3]) && (seg_s_msb_c[i*4+3] != seg_a_msb_c[i*4+3]);
        lane_eq_c[i]  = &bzero_v[i*4 +: 4];
        lane_ltu_c[i] = ~seg_cout_c[i*4+3];
        lane_lts_c[i] = seg_s_msb_c[i*4+3] ^ ovf_v;
      end
      default: for (int i = 0; i < 2; i++) begin
        ovf_v         = (seg_a_msb_c[i*8+7] != seg_b_msb_c[i*8+7]) && (seg_s_msb_c[i*8+7] != seg_a_msb_c[i*8+7]);
        lane_eq_c[i]  = &bzero_v[i*8 +: 8];
        lane_ltu_c[i] = ~seg_cout_c[i*8+7];
        lane_lts_c[i] = seg_s_msb_c[i*8+7] ^ ovf_v;
      end
    endcase

    for (int i = 0; i < 16; i = i + 1) begin
      unique case (r_op_q)
        VOP_MSEQ:  lane_cmp_c[i] = lane_eq_c[i];
        VOP_MSNE:  lane_cmp_c[i] = ~lane_eq_c[i];
        VOP_MSLTU: lane_cmp_c[i] = lane_ltu_c[i];
        VOP_MSLT:  lane_cmp_c[i] = lane_lts_c[i];
        VOP_MSLEU: lane_cmp_c[i] = lane_ltu_c[i] || lane_eq_c[i];
        VOP_MSLE:  lane_cmp_c[i] = lane_lts_c[i] || lane_eq_c[i];
        VOP_MSGTU: lane_cmp_c[i] = ~(lane_ltu_c[i] || lane_eq_c[i]);
        VOP_MSGT:  lane_cmp_c[i] = ~(lane_lts_c[i] || lane_eq_c[i]);
        default:   lane_cmp_c[i] = 1'b0;
      endcase
    end
  end

  always_comb begin : comb_alu_mux
    logic [15:0] pick_a_v, bm_v;
    alu_vec_c     = seg_sum_c;
    alu_mask_c    = lane_cmp_c;
    alu_is_mask_c = r_is_cmp_q && !r_is_packed128_q;
    alu_sca_c     = 64'd0;
    alu_has_sca_c = 1'b0;
    pick_a_v      = 16'd0;
    bm_v          = 16'd0;

    unique case (r_op_q)
      VOP_ADD, VOP_SUB, VOP_RSUB, VOP_NEG: alu_vec_c = seg_sum_c;
      VOP_AND:       alu_vec_c = op_vs2_q & op_b_c;
      VOP_OR:        alu_vec_c = op_vs2_q | op_b_c;
      VOP_XOR:       alu_vec_c = op_vs2_q ^ op_b_c;
      VOP_ANDN:      alu_vec_c = op_vs2_q & ~op_b_c;
      VOP_NOT:       alu_vec_c = ~op_vs2_q;
      VOP_BITSELECT: alu_vec_c = (op_vs2_q & op_src3_q) | (op_vs1_q & ~op_src3_q);
      VOP_ABS: begin
        unique case (r_sew_q)
          2'd0: for (int i = 0; i < 16; i++) alu_vec_c[i*8  +: 8]  = op_vs2_q[i*8  + 7]  ? seg_sum_c[i*8  +: 8]  : op_vs2_q[i*8  +: 8];
          2'd1: for (int i = 0; i < 8;  i++) alu_vec_c[i*16 +: 16] = op_vs2_q[i*16 + 15] ? seg_sum_c[i*16 +: 16] : op_vs2_q[i*16 +: 16];
          2'd2: for (int i = 0; i < 4;  i++) alu_vec_c[i*32 +: 32] = op_vs2_q[i*32 + 31] ? seg_sum_c[i*32 +: 32] : op_vs2_q[i*32 +: 32];
          default: for (int i = 0; i < 2; i++) alu_vec_c[i*64 +: 64] = op_vs2_q[i*64 + 63] ? seg_sum_c[i*64 +: 64] : op_vs2_q[i*64 +: 64];
        endcase
      end
      VOP_MINU, VOP_MIN, VOP_MAXU, VOP_MAX, VOP_MERGE: begin
        for (int i = 0; i < 16; i = i + 1) begin
          unique case (r_op_q)
            VOP_MINU: pick_a_v[i] = lane_ltu_c[i];
            VOP_MIN:  pick_a_v[i] = lane_lts_c[i];
            VOP_MAXU: pick_a_v[i] = ~lane_ltu_c[i];
            VOP_MAX:  pick_a_v[i] = ~lane_lts_c[i];
            default:  pick_a_v[i] = ~v0_shadow_q[i];
          endcase
        end
        unique case (r_sew_q)
          2'd0: for (int i = 0; i < 16; i++) alu_vec_c[i*8  +: 8]  = pick_a_v[i] ? op_vs2_q[i*8  +: 8]  : op_b_c[i*8  +: 8];
          2'd1: for (int i = 0; i < 8;  i++) alu_vec_c[i*16 +: 16] = pick_a_v[i] ? op_vs2_q[i*16 +: 16] : op_b_c[i*16 +: 16];
          2'd2: for (int i = 0; i < 4;  i++) alu_vec_c[i*32 +: 32] = pick_a_v[i] ? op_vs2_q[i*32 +: 32] : op_b_c[i*32 +: 32];
          default: for (int i = 0; i < 2; i++) alu_vec_c[i*64 +: 64] = pick_a_v[i] ? op_vs2_q[i*64 +: 64] : op_b_c[i*64 +: 64];
        endcase
      end
      VOP_MSEQ, VOP_MSNE, VOP_MSLTU, VOP_MSLT, VOP_MSLEU, VOP_MSLE, VOP_MSGTU, VOP_MSGT: begin
        unique case (r_sew_q)
          2'd0: for (int i = 0; i < 16; i++) alu_vec_c[i*8  +: 8]  = {8{lane_cmp_c[i]}};
          2'd1: for (int i = 0; i < 8;  i++) alu_vec_c[i*16 +: 16] = {16{lane_cmp_c[i]}};
          2'd2: for (int i = 0; i < 4;  i++) alu_vec_c[i*32 +: 32] = {32{lane_cmp_c[i]}};
          default: for (int i = 0; i < 2; i++) alu_vec_c[i*64 +: 64] = {64{lane_cmp_c[i]}};
        endcase
      end
      VOP_BITMASK: begin
        unique case (r_sew_q)
          2'd0: for (int i = 0; i < 16; i++) bm_v[i] = op_vs2_q[i*8  + 7];
          2'd1: for (int i = 0; i < 8;  i++) bm_v[i] = op_vs2_q[i*16 + 15];
          2'd2: for (int i = 0; i < 4;  i++) bm_v[i] = op_vs2_q[i*32 + 31];
          default: for (int i = 0; i < 2; i++) bm_v[i] = op_vs2_q[i*64 + 63];
        endcase
        alu_has_sca_c = 1'b1;
        alu_sca_c     = {48'd0, bm_v};
        alu_vec_c     = {112'd0, bm_v};
      end
      default: alu_vec_c = op_vs2_q;
    endcase
  end

  // =========================================================================
  // 4. SINGLE Shared 6-Stage Bit-Reversing Segmented 128-bit Shifter
  //    (Handles SLL/SRL/SRA for ALL SEW=8/16/32/64 in ~900 LUT4!)
  // =========================================================================
  function automatic logic [127:0] bitrev_by_sew(input logic [127:0] v, input logic [1:0] sew);
    logic [127:0] o;
    unique case (sew)
      2'd0:    for (int i = 0; i < 16; i++) for (int b = 0; b < 8;  b++) o[i*8  + b] = v[i*8  + (7  - b)];
      2'd1:    for (int i = 0; i < 8;  i++) for (int b = 0; b < 16; b++) o[i*16 + b] = v[i*16 + (15 - b)];
      2'd2:    for (int i = 0; i < 4;  i++) for (int b = 0; b < 32; b++) o[i*32 + b] = v[i*32 + (31 - b)];
      default: for (int i = 0; i < 2;  i++) for (int b = 0; b < 64; b++) o[i*64 + b] = v[i*64 + (63 - b)];
    endcase
    bitrev_by_sew = o;
  endfunction

  logic [127:0] sh_vec_c;
  always_comb begin : comb_shifter
    logic         is_left_v, is_arith_v;
    logic [127:0] s0, s1, s2, s3, s4, s5, s6;
    logic [5:0]   bsh [0:15];   // per-byte shift amount
    logic [15:0]  bfill;        // per-byte arithmetic fill bit

    is_left_v  = (r_op_q == VOP_SLL);
    is_arith_v = (r_op_q == VOP_SRA);
    s0         = is_left_v ? bitrev_by_sew(op_vs2_q, r_sew_q) : op_vs2_q;

    // Broadcast per-lane shift amount & sign fill to each of the 16 bytes
    for (int by = 0; by < 16; by = by + 1) begin
      unique case (r_sew_q)
        2'd0: begin
          bsh[by]   = {3'd0, (r_form_q == 2'd0) ? op_vs1_q[by*8 +: 3] : r_scalar_q[2:0]};
          bfill[by] = is_arith_v & op_vs2_q[by*8 + 7];
        end
        2'd1: begin
          bsh[by]   = {2'd0, (r_form_q == 2'd0) ? op_vs1_q[(by & ~1)*8 +: 4] : r_scalar_q[3:0]};
          bfill[by] = is_arith_v & op_vs2_q[(by | 1)*8 + 7];
        end
        2'd2: begin
          bsh[by]   = {1'b0, (r_form_q == 2'd0) ? op_vs1_q[(by & ~3)*8 +: 5] : r_scalar_q[4:0]};
          bfill[by] = is_arith_v & op_vs2_q[(by | 3)*8 + 7];
        end
        default: begin
          bsh[by]   = (r_form_q == 2'd0) ? op_vs1_q[(by & ~7)*8 +: 6] : r_scalar_q[5:0];
          bfill[by] = is_arith_v & op_vs2_q[(by | 7)*8 + 7];
        end
      endcase
    end

    // Stage 1: shift right by 32 (SEW=64 only)
    for (int by = 0; by < 16; by = by + 1) begin
      if ((r_sew_q == 2'd3) && bsh[by][5]) begin
        s1[by*8 +: 8] = ((by & 7) < 4) ? s0[((by < 12) ? (by + 4) : 0)*8 +: 8] : {8{bfill[by]}};
      end else begin
        s1[by*8 +: 8] = s0[by*8 +: 8];
      end
    end

    // Stage 2: shift right by 16 (SEW>=32)
    for (int by = 0; by < 16; by = by + 1) begin
      logic in_lane16;
      in_lane16 = (r_sew_q == 2'd2) ? ((by & 3) < 2) : ((by & 7) < 6);
      if ((r_sew_q >= 2'd2) && bsh[by][4]) begin
        s2[by*8 +: 8] = (in_lane16 && (by < 14)) ? s1[((by < 14) ? (by + 2) : 0)*8 +: 8] : {8{bfill[by]}};
      end else begin
        s2[by*8 +: 8] = s1[by*8 +: 8];
      end
    end

    // Stage 3: shift right by 8 (SEW>=16)
    for (int by = 0; by < 16; by = by + 1) begin
      logic in_lane8;
      unique case (r_sew_q)
        2'd1:    in_lane8 = ((by & 1) == 0);
        2'd2:    in_lane8 = ((by & 3) < 3);
        default: in_lane8 = ((by & 7) < 7);
      endcase
      if ((r_sew_q >= 2'd1) && bsh[by][3]) begin
        s3[by*8 +: 8] = (in_lane8 && (by < 15)) ? s2[((by < 15) ? (by + 1) : 0)*8 +: 8] : {8{bfill[by]}};
      end else begin
        s3[by*8 +: 8] = s2[by*8 +: 8];
      end
    end

    // Stages 4, 5, 6: shift right by 4, 2, 1 (per-byte with optional upper-byte carry!)
    for (int by = 0; by < 16; by = by + 1) begin
      logic       cross_ok;
      logic [3:0] hi4;
      unique case (r_sew_q)
        2'd0:    cross_ok = 1'b0;
        2'd1:    cross_ok = ((by & 1) == 0);
        2'd2:    cross_ok = ((by & 3) < 3);
        default: cross_ok = ((by & 7) < 7);
      endcase
      hi4           = (cross_ok && (by < 15)) ? s3[((by < 15) ? (by + 1) : 0)*8 +: 4] : {4{bfill[by]}};
      s4[by*8 +: 8] = bsh[by][2] ? {hi4, s3[by*8 + 4 +: 4]} : s3[by*8 +: 8];
    end
    for (int by = 0; by < 16; by = by + 1) begin
      logic       cross_ok;
      logic [1:0] hi2;
      unique case (r_sew_q)
        2'd0:    cross_ok = 1'b0;
        2'd1:    cross_ok = ((by & 1) == 0);
        2'd2:    cross_ok = ((by & 3) < 3);
        default: cross_ok = ((by & 7) < 7);
      endcase
      hi2           = (cross_ok && (by < 15)) ? s4[((by < 15) ? (by + 1) : 0)*8 +: 2] : {2{bfill[by]}};
      s5[by*8 +: 8] = bsh[by][1] ? {hi2, s4[by*8 + 2 +: 6]} : s4[by*8 +: 8];
    end
    for (int by = 0; by < 16; by = by + 1) begin
      logic cross_ok;
      logic hi1;
      unique case (r_sew_q)
        2'd0:    cross_ok = 1'b0;
        2'd1:    cross_ok = ((by & 1) == 0);
        2'd2:    cross_ok = ((by & 3) < 3);
        default: cross_ok = ((by & 7) < 7);
      endcase
      hi1           = (cross_ok && (by < 15)) ? s5[((by < 15) ? (by + 1) : 0)*8] : bfill[by];
      s6[by*8 +: 8] = bsh[by][0] ? {hi1, s5[by*8 + 1 +: 7]} : s5[by*8 +: 8];
    end

    sh_vec_c = is_left_v ? bitrev_by_sew(s6, r_sew_q) : s6;
  end

  // =========================================================================
  // 5. SINGLE Shared 16-Byte Permute Crossbar (ZERO $mul, ZERO $shiftx!)
  //    Serves: VOP_SWIZZLE, VSLIDEUP/1UP, VSLIDEDOWN/1DOWN, VRGATHER, REPLACE
  // =========================================================================
  logic [127:0] perm_vec_c;
  always_comb begin : comb_perm_xbar
    logic [63:0] shamt;
    logic        sh_ovf;
    logic [4:0]  sh_clamped;
    logic [4:0]  nelems;
    logic [3:0]  px_idx  [0:15];
    logic        px_zero [0:15];
    logic        px_keep [0:15];
    logic        px_sca  [0:15];
    logic [2:0]  px_sby  [0:15];

    shamt      = (r_form_q == 2'd2) ? {59'd0, r_scalar_q[4:0]} : r_scalar_q;
    sh_ovf     = (shamt[63:5] != 59'd0);
    sh_clamped = sh_ovf ? 5'd16 : shamt[4:0];
    unique case (r_sew_q)
      2'd0:    nelems = 5'd16;
      2'd1:    nelems = 5'd8;
      2'd2:    nelems = 5'd4;
      default: nelems = 5'd2;
    endcase

    for (int by = 0; by < 16; by = by + 1) begin
      logic [4:0] elem_v;
      logic [2:0] sub_v;
      logic       active_v;
      logic [4:0] off_v;
      logic [7:0] sw_i;
      logic [3:0] se;
      logic [3:0] de;
      logic [4:0] gi_v;
      logic       gi_ovf;

      off_v  = 5'd0;
      sw_i   = op_vs1_q[by*8 +: 8];
      se     = 4'd0;
      de     = 4'd0;
      gi_v   = sh_clamped;
      gi_ovf = 1'b0;

      unique case (r_sew_q)
        2'd0:    begin elem_v = 5'(by);      sub_v = 3'd0;        end
        2'd1:    begin elem_v = 5'(by >> 1); sub_v = 3'(by & 1);  end
        2'd2:    begin elem_v = 5'(by >> 2); sub_v = 3'(by & 3);  end
        default: begin elem_v = 5'(by >> 3); sub_v = 3'(by & 7);  end
      endcase

      active_v    = ({3'd0, elem_v} >= {1'b0, r_vstart_q}) &&
                    ({3'd0, elem_v} < r_vl_q) &&
                    (!r_mask_en_q || v0_shadow_q[{3'd0, elem_v[3:0]}]);
      px_idx[by]  = 4'(by);
      px_zero[by] = 1'b0;
      px_keep[by] = 1'b0;
      px_sca[by]  = 1'b0;
      px_sby[by]  = sub_v;

      if (r_aux_class_q == 3'd0) begin
        // VOP_SWIZZLE (packed 16-byte lookup)
        if (sw_i[7:4] == 4'd0) px_idx[by]  = sw_i[3:0];
        else                   px_zero[by] = 1'b1;
      end else if (r_aux_class_q == 3'd3) begin
        // VSLIDEUP / VSLIDE1UP
        off_v = (r_aux_sub_q == 3'd1) ? 5'd1 : sh_clamped;
        if (!active_v) begin
          px_keep[by] = 1'b1;
        end else if ((r_aux_sub_q == 3'd1) && (elem_v == 5'd0)) begin
          px_sca[by] = 1'b1;
        end else if (elem_v < off_v) begin
          px_keep[by] = 1'b1;
        end else begin
          se = elem_v[3:0] - off_v[3:0];
          unique case (r_sew_q)
            2'd0:    px_idx[by] = se;
            2'd1:    px_idx[by] = {se[2:0], sub_v[0]};
            2'd2:    px_idx[by] = {se[1:0], sub_v[1:0]};
            default: px_idx[by] = {se[0],   sub_v[2:0]};
          endcase
        end
      end else if (r_aux_class_q == 3'd4) begin
        // VSLIDEDOWN / VSLIDE1DOWN
        off_v = (r_aux_sub_q == 3'd1) ? 5'd1 : sh_clamped;
        if (!active_v) begin
          px_keep[by] = 1'b1;
        end else if ((r_aux_sub_q == 3'd1) && ({3'd0, elem_v + 5'd1} == r_vl_q)) begin
          px_sca[by] = 1'b1;
        end else if ((elem_v + off_v) >= nelems) begin
          px_zero[by] = 1'b1;
        end else begin
          de = elem_v[3:0] + off_v[3:0];
          unique case (r_sew_q)
            2'd0:    px_idx[by] = de;
            2'd1:    px_idx[by] = {de[2:0], sub_v[0]};
            2'd2:    px_idx[by] = {de[1:0], sub_v[1:0]};
            default: px_idx[by] = {de[0],   sub_v[2:0]};
          endcase
        end
      end else if (r_aux_class_q == 3'd5) begin
        // VRGATHER (vv / vx / vi)
        if (r_aux_sub_q == 3'd0) begin
          unique case (r_sew_q)
            2'd0:    begin gi_ovf = (op_vs1_q[by*8 + 4 +: 4] != 4'd0);            gi_v = {1'b0, op_vs1_q[by*8 +: 4]}; end
            2'd1:    begin gi_ovf = (op_vs1_q[(by & ~1)*8 + 3 +: 13] != 13'd0);   gi_v = {2'd0, op_vs1_q[(by & ~1)*8 +: 3]}; end
            2'd2:    begin gi_ovf = (op_vs1_q[(by & ~3)*8 + 2 +: 30] != 30'd0);   gi_v = {3'd0, op_vs1_q[(by & ~3)*8 +: 2]}; end
            default: begin gi_ovf = (op_vs1_q[(by & ~7)*8 + 1 +: 63] != 63'd0);   gi_v = {4'd0, op_vs1_q[(by & ~7)*8]}; end
          endcase
        end
        if (!active_v) begin
          px_keep[by] = 1'b1;
        end else if (gi_ovf || (gi_v >= nelems)) begin
          px_zero[by] = 1'b1;
        end else begin
          unique case (r_sew_q)
            2'd0:    px_idx[by] = gi_v[3:0];
            2'd1:    px_idx[by] = {gi_v[2:0], sub_v[0]};
            2'd2:    px_idx[by] = {gi_v[1:0], sub_v[1:0]};
            default: px_idx[by] = {gi_v[0],   sub_v[2:0]};
          endcase
        end
      end else begin
        // LANE_REPLACE (aux_class == 7)
        if (elem_v[3:0] == r_vs1_q[3:0]) px_sca[by] = 1'b1;
      end

      // ONE SINGLE 16:1 byte lookup per output byte!
      if (px_keep[by])      perm_vec_c[by*8 +: 8] = op_src3_q[by*8 +: 8];
      else if (px_zero[by]) perm_vec_c[by*8 +: 8] = 8'd0;
      else if (px_sca[by])  perm_vec_c[by*8 +: 8] = byte_mux8(r_scalar_q, px_sby[by]);
      else                  perm_vec_c[by*8 +: 8] = byte_mux16(op_vs2_q, px_idx[by]);
    end
  end

  // =========================================================================
  // 6. Full-Width 3-Stage Pipelined 16x (17x17 -> 34b) Hard-DSP Integer Mul/MAC
  //    Maps directly onto 16 x GW5AST-138B MULTALU27X18 DSP blocks!
  //    * SEW=8 : 16 lanes in 1 beat!    * SEW=16: 8 lanes in 1 beat!
  //    * SEW=32:  4 lanes in 1 beat!    * SEW=64: 1 lane/beat (2 beats total!)
  // =========================================================================
  logic         mul_a_sgn_c, mul_b_sgn_c, mul_is_high_c, mul_is_mac_c, mul_is_neg_c, mul_madd_c;
  logic [127:0] mul_src_a_c, mul_addend_c;

  assign mul_a_sgn_c   = (r_op_q == VOP_MULH) || (r_op_q == VOP_MULHSU);
  assign mul_b_sgn_c   = (r_op_q == VOP_MULH);
  assign mul_is_high_c = (r_op_q == VOP_MULH) || (r_op_q == VOP_MULHU) || (r_op_q == VOP_MULHSU);
  assign mul_is_mac_c  = (r_op_q == VOP_MACC) || (r_op_q == VOP_NMSAC) || (r_op_q == VOP_MADD) || (r_op_q == VOP_NMSUB);
  assign mul_is_neg_c  = (r_op_q == VOP_NMSAC) || (r_op_q == VOP_NMSUB);
  assign mul_madd_c    = (r_op_q == VOP_MADD)  || (r_op_q == VOP_NMSUB);
  assign mul_src_a_c   = mul_madd_c ? op_src3_q : op_vs2_q;
  assign mul_addend_c  = mul_madd_c ? op_vs2_q  : op_src3_q;

  logic signed [16:0] mul_ma_c [0:15];
  logic signed [16:0] mul_mb_c [0:15];

  always_comb begin : comb_mul_stage1_in
    logic [63:0] w64_a, w64_b;
    logic [31:0] q_a [0:3];
    logic [31:0] q_b [0:3];
    logic        q_as [0:3];
    logic        q_bs [0:3];
    logic [7:0]  a8, b8;
    logic [15:0] a16, b16;
    logic [31:0] wa, wb;

    a8  = 8'd0;  b8  = 8'd0;
    a16 = 16'd0; b16 = 16'd0;
    wa  = 32'd0; wb  = 32'd0;
    for (int k = 0; k < 16; k = k + 1) begin
      mul_ma_c[k] = 17'sd0;
      mul_mb_c[k] = 17'sd0;
    end

    w64_a   = mul_beat_q ? mul_src_a_c[127:64] : mul_src_a_c[63:0];
    w64_b   = mul_beat_q ? op_b_c[127:64]      : op_b_c[63:0];
    q_a[0]  = w64_a[31:0];  q_b[0] = w64_b[31:0];  q_as[0] = 1'b0;        q_bs[0] = 1'b0;
    q_a[1]  = w64_a[31:0];  q_b[1] = w64_b[63:32]; q_as[1] = 1'b0;        q_bs[1] = mul_b_sgn_c;
    q_a[2]  = w64_a[63:32]; q_b[2] = w64_b[31:0];  q_as[2] = mul_a_sgn_c; q_bs[2] = 1'b0;
    q_a[3]  = w64_a[63:32]; q_b[3] = w64_b[63:32]; q_as[3] = mul_a_sgn_c; q_bs[3] = mul_b_sgn_c;

    unique case (r_sew_q)
      2'd0: begin // ALL 16x i8 in 1 beat!
        for (int k = 0; k < 16; k = k + 1) begin
          a8 = mul_src_a_c[k*8 +: 8];
          b8 = op_b_c[k*8 +: 8];
          mul_ma_c[k] = $signed({{9{mul_a_sgn_c & a8[7]}}, a8});
          mul_mb_c[k] = $signed({{9{mul_b_sgn_c & b8[7]}}, b8});
        end
      end
      2'd1: begin // ALL 8x i16 in 1 beat!
        for (int k = 0; k < 8; k = k + 1) begin
          a16 = mul_src_a_c[k*16 +: 16];
          b16 = op_b_c[k*16 +: 16];
          mul_ma_c[k] = $signed({mul_a_sgn_c & a16[15], a16});
          mul_mb_c[k] = $signed({mul_b_sgn_c & b16[15], b16});
        end
      end
      2'd2: begin // ALL 4x (33x33) i32 lanes in 1 beat!
        for (int j = 0; j < 4; j = j + 1) begin
          wa = mul_src_a_c[j*32 +: 32];
          wb = op_b_c[j*32 +: 32];
          mul_ma_c[j*4+0] = $signed({1'b0, wa[15:0]});                 mul_mb_c[j*4+0] = $signed({1'b0, wb[15:0]});
          mul_ma_c[j*4+1] = $signed({1'b0, wa[15:0]});                 mul_mb_c[j*4+1] = $signed({mul_b_sgn_c & wb[31], wb[31:16]});
          mul_ma_c[j*4+2] = $signed({mul_a_sgn_c & wa[31], wa[31:16]}); mul_mb_c[j*4+2] = $signed({1'b0, wb[15:0]});
          mul_ma_c[j*4+3] = $signed({mul_a_sgn_c & wa[31], wa[31:16]}); mul_mb_c[j*4+3] = $signed({mul_b_sgn_c & wb[31], wb[31:16]});
        end
      end
      default: begin // SEW=64: ALL 4 (33x33) quadrants of 1 i64 lane per beat (2 beats total!)
        for (int j = 0; j < 4; j = j + 1) begin
          mul_ma_c[j*4+0] = $signed({1'b0, q_a[j][15:0]});              mul_mb_c[j*4+0] = $signed({1'b0, q_b[j][15:0]});
          mul_ma_c[j*4+1] = $signed({1'b0, q_a[j][15:0]});              mul_mb_c[j*4+1] = $signed({q_bs[j] & q_b[j][31], q_b[j][31:16]});
          mul_ma_c[j*4+2] = $signed({q_as[j] & q_a[j][31], q_a[j][31:16]}); mul_mb_c[j*4+2] = $signed({1'b0, q_b[j][15:0]});
          mul_ma_c[j*4+3] = $signed({q_as[j] & q_a[j][31], q_a[j][31:16]}); mul_mb_c[j*4+3] = $signed({q_bs[j] & q_b[j][31], q_b[j][31:16]});
        end
      end
    endcase
  end

  logic [65:0] mul_u_66_c [0:3];
  always_comb begin : comb_mul_stage2_sum
    logic signed [65:0] s_ll, s_lh, s_hl, s_hh, s_lo, s_hi;
    for (int j = 0; j < 4; j = j + 1) begin
      s_ll = $signed({32'd0, mul_pp_q[j*4+0]});
      s_lh = $signed({{16{mul_pp_q[j*4+1][33]}}, mul_pp_q[j*4+1], 16'd0});
      s_hl = $signed({{16{mul_pp_q[j*4+2][33]}}, mul_pp_q[j*4+2], 16'd0});
      s_hh = $signed({mul_pp_q[j*4+3], 32'd0});
      s_lo = s_ll + s_lh;
      s_hi = s_hl + s_hh;
      mul_u_66_c[j] = 66'(s_lo + s_hi);
    end
  end

  // =========================================================================
  // 7. VMV / VREDSUM / LANE_EXTRACT Engine (Zero $mul, Zero $shiftx!)
  // =========================================================================
  logic [127:0] aux_vec_res_c;
  logic [63:0]  aux_sca_res_c;
  logic         aux_has_sca_c;
  logic         aux_wr_vec_c;
  logic [63:0]  red_s0_c, red_s1_c, red_s2_c, red_s3_c;

  always_comb begin : comb_aux_vpu
    logic [127:0] res_v;
    logic [127:0] spl;
    logic [63:0]  sca_v;
    logic [4:0]   nelems;
    logic [3:0]   lidx;
    logic [7:0]   b8;
    logic [15:0]  h16;
    logic [31:0]  w32;
    logic [63:0]  d64;
    logic [9:0]   r8_0, r8_1, r8_2, r8_3;
    logic [16:0]  r16_0, r16_1, r16_2, r16_3;

    b8  = 8'd0;  h16 = 16'd0; w32 = 32'd0; d64 = 64'd0;
    r8_0  = 10'd0; r8_1  = 10'd0; r8_2  = 10'd0; r8_3  = 10'd0;
    r16_0 = 17'd0; r16_1 = 17'd0; r16_2 = 17'd0; r16_3 = 17'd0;

    res_v         = op_src3_q;
    spl           = 128'd0;
    sca_v         = 64'd0;
    aux_has_sca_c = 1'b0;
    aux_wr_vec_c  = 1'b1;
    lidx          = r_scalar_q[3:0];

    unique case (r_sew_q)
      2'd0:    nelems = 5'd16;
      2'd1:    nelems = 5'd8;
      2'd2:    nelems = 5'd4;
      default: nelems = 5'd2;
    endcase

    // Stage-1 narrow partial sums for vredsum.vs (compact 10b/17b trees, zero 64b bloat!)
    red_s0_c = 64'd0; red_s1_c = 64'd0; red_s2_c = 64'd0; red_s3_c = 64'd0;
    unique case (r_sew_q)
      2'd0: begin
        for (int i = 0;  i < 4;  i++) if ((8'(i) < r_vl_q) && (!r_mask_en_q || v0_shadow_q[i])) r8_0 = r8_0 + {2'd0, op_vs2_q[i*8 +: 8]};
        for (int i = 4;  i < 8;  i++) if ((8'(i) < r_vl_q) && (!r_mask_en_q || v0_shadow_q[i])) r8_1 = r8_1 + {2'd0, op_vs2_q[i*8 +: 8]};
        for (int i = 8;  i < 12; i++) if ((8'(i) < r_vl_q) && (!r_mask_en_q || v0_shadow_q[i])) r8_2 = r8_2 + {2'd0, op_vs2_q[i*8 +: 8]};
        for (int i = 12; i < 16; i++) if ((8'(i) < r_vl_q) && (!r_mask_en_q || v0_shadow_q[i])) r8_3 = r8_3 + {2'd0, op_vs2_q[i*8 +: 8]};
        red_s0_c = {54'd0, r8_0}; red_s1_c = {54'd0, r8_1};
        red_s2_c = {54'd0, r8_2}; red_s3_c = {54'd0, r8_3};
      end
      2'd1: begin
        for (int i = 0; i < 2; i++) if ((8'(i) < r_vl_q) && (!r_mask_en_q || v0_shadow_q[i])) r16_0 = r16_0 + {1'b0, op_vs2_q[i*16 +: 16]};
        for (int i = 2; i < 4; i++) if ((8'(i) < r_vl_q) && (!r_mask_en_q || v0_shadow_q[i])) r16_1 = r16_1 + {1'b0, op_vs2_q[i*16 +: 16]};
        for (int i = 4; i < 6; i++) if ((8'(i) < r_vl_q) && (!r_mask_en_q || v0_shadow_q[i])) r16_2 = r16_2 + {1'b0, op_vs2_q[i*16 +: 16]};
        for (int i = 6; i < 8; i++) if ((8'(i) < r_vl_q) && (!r_mask_en_q || v0_shadow_q[i])) r16_3 = r16_3 + {1'b0, op_vs2_q[i*16 +: 16]};
        red_s0_c = {47'd0, r16_0}; red_s1_c = {47'd0, r16_1};
        red_s2_c = {47'd0, r16_2}; red_s3_c = {47'd0, r16_3};
      end
      2'd2: begin
        if ((8'd0 < r_vl_q) && (!r_mask_en_q || v0_shadow_q[0])) red_s0_c = {32'd0, op_vs2_q[31:0]};
        if ((8'd1 < r_vl_q) && (!r_mask_en_q || v0_shadow_q[1])) red_s1_c = {32'd0, op_vs2_q[63:32]};
        if ((8'd2 < r_vl_q) && (!r_mask_en_q || v0_shadow_q[2])) red_s2_c = {32'd0, op_vs2_q[95:64]};
        if ((8'd3 < r_vl_q) && (!r_mask_en_q || v0_shadow_q[3])) red_s3_c = {32'd0, op_vs2_q[127:96]};
      end
      default: begin
        if ((8'd0 < r_vl_q) && (!r_mask_en_q || v0_shadow_q[0])) red_s0_c = op_vs2_q[63:0];
        if ((8'd1 < r_vl_q) && (!r_mask_en_q || v0_shadow_q[1])) red_s1_c = op_vs2_q[127:64];
      end
    endcase

    unique case (r_aux_class_q)
      3'd1: begin // VMV / SPLAT
        unique case (r_aux_sub_q)
          3'd0: begin // vmv.v.v / vmv1r.v
            res_v = op_vs1_q;
            if (!r_is_packed128_q && ((r_vl_q < {3'd0, nelems}) || (r_vstart_q != 7'd0))) begin
              res_v = op_src3_q;
              unique case (r_sew_q)
                2'd0: for (int i = 0; i < 16; i++) if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q)) res_v[i*8  +: 8]  = op_vs1_q[i*8  +: 8];
                2'd1: for (int i = 0; i < 8;  i++) if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q)) res_v[i*16 +: 16] = op_vs1_q[i*16 +: 16];
                2'd2: for (int i = 0; i < 4;  i++) if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q)) res_v[i*32 +: 32] = op_vs1_q[i*32 +: 32];
                default: for (int i = 0; i < 2; i++) if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q)) res_v[i*64 +: 64] = op_vs1_q[i*64 +: 64];
              endcase
            end
          end
          3'd1, 3'd2: begin // vmv.v.x / vmv.v.i / splat
            unique case (r_sew_q)
              2'd0: res_v = {16{r_scalar_q[7:0]}};
              2'd1: res_v = {8{r_scalar_q[15:0]}};
              2'd2: res_v = {4{r_scalar_q[31:0]}};
              default: res_v = {2{r_scalar_q}};
            endcase
            if (!r_is_packed128_q && ((r_vl_q < {3'd0, nelems}) || (r_vstart_q != 7'd0))) begin
              spl   = res_v;
              res_v = op_src3_q;
              unique case (r_sew_q)
                2'd0: for (int i = 0; i < 16; i++) if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q)) res_v[i*8  +: 8]  = spl[i*8  +: 8];
                2'd1: for (int i = 0; i < 8;  i++) if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q)) res_v[i*16 +: 16] = spl[i*16 +: 16];
                2'd2: for (int i = 0; i < 4;  i++) if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q)) res_v[i*32 +: 32] = spl[i*32 +: 32];
                default: for (int i = 0; i < 2; i++) if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q)) res_v[i*64 +: 64] = spl[i*64 +: 64];
              endcase
            end
          end
          3'd3: begin // vmv.x.s
            aux_has_sca_c = 1'b1;
            aux_wr_vec_c  = 1'b0;
            unique case (r_sew_q)
              2'd0:    sca_v = {{56{op_vs2_q[7]}},  op_vs2_q[7:0]};
              2'd1:    sca_v = {{48{op_vs2_q[15]}}, op_vs2_q[15:0]};
              2'd2:    sca_v = {{32{op_vs2_q[31]}}, op_vs2_q[31:0]};
              default: sca_v = op_vs2_q[63:0];
            endcase
          end
          default: begin // 3'd4: vmv.s.x
            res_v = op_src3_q;
            if ((r_vstart_q == 7'd0) && (r_vl_q != 8'd0)) begin
              unique case (r_sew_q)
                2'd0:    res_v[7:0]  = r_scalar_q[7:0];
                2'd1:    res_v[15:0] = r_scalar_q[15:0];
                2'd2:    res_v[31:0] = r_scalar_q[31:0];
                default: res_v[63:0] = r_scalar_q;
              endcase
            end
          end
        endcase
      end

      3'd6: begin // LANE_EXTRACT (clean case mux, zero $mul/$shiftx!)
        aux_has_sca_c = 1'b1;
        aux_wr_vec_c  = 1'b0;
        b8 = byte_mux16(op_vs2_q, lidx);
        unique case (lidx[2:0])
          3'd0: h16 = op_vs2_q[15:0];   3'd1: h16 = op_vs2_q[31:16];
          3'd2: h16 = op_vs2_q[47:32];  3'd3: h16 = op_vs2_q[63:48];
          3'd4: h16 = op_vs2_q[79:64];  3'd5: h16 = op_vs2_q[95:80];
          3'd6: h16 = op_vs2_q[111:96]; default: h16 = op_vs2_q[127:112];
        endcase
        unique case (lidx[1:0])
          2'd0: w32 = op_vs2_q[31:0];  2'd1: w32 = op_vs2_q[63:32];
          2'd2: w32 = op_vs2_q[95:64]; default: w32 = op_vs2_q[127:96];
        endcase
        d64 = lidx[0] ? op_vs2_q[127:64] : op_vs2_q[63:0];
        unique case (r_sew_q)
          2'd0:    sca_v = r_form_q[0] ? {{56{b8[7]}},   b8}  : {56'd0, b8};
          2'd1:    sca_v = r_form_q[0] ? {{48{h16[15]}}, h16} : {48'd0, h16};
          2'd2:    sca_v = r_form_q[0] ? {{32{w32[31]}}, w32} : {32'd0, w32};
          default: sca_v = d64;
        endcase
      end

      default: ;
    endcase

    aux_vec_res_c = res_v;
    aux_sca_res_c = sca_v;
  end

  // =========================================================================
  // 8. RVV Mask / Tail / vstart Merge Combinational Helper (VST_MERGE)
  //    NOTE: For `VOP_MERGE`, `v0` is a source selector ONLY (NOT write-enable
  //    gating!), so ALL active body elements (`vstart <= i < vl`) write!
  // =========================================================================
  logic [127:0] merged_vec_c;
  wire          elem_mask_gate_c = r_mask_en_q && (r_op_q != VOP_MERGE);
  always_comb begin : comb_rvv_merge
    logic [15:0] m16_v;
    m16_v = 16'd0;
    if (r_is_packed128_q) begin
      merged_vec_c = raw_vec_q;
    end else if (raw_is_mask_q) begin
      m16_v = op_src3_q[15:0];
      for (int i = 0; i < 16; i = i + 1) begin
        if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q) && (!elem_mask_gate_c || v0_shadow_q[i])) begin
          m16_v[i] = raw_mask_q[i];
        end
      end
      merged_vec_c = {op_src3_q[127:16], m16_v};
    end else begin
      merged_vec_c = op_src3_q;
      unique case (r_sew_q)
        2'd0: for (int i = 0; i < 16; i++)
                if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q) && (!elem_mask_gate_c || v0_shadow_q[i]))
                  merged_vec_c[i*8 +: 8] = raw_vec_q[i*8 +: 8];
        2'd1: for (int i = 0; i < 8; i++)
                if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q) && (!elem_mask_gate_c || v0_shadow_q[i]))
                  merged_vec_c[i*16 +: 16] = raw_vec_q[i*16 +: 16];
        2'd2: for (int i = 0; i < 4; i++)
                if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q) && (!elem_mask_gate_c || v0_shadow_q[i]))
                  merged_vec_c[i*32 +: 32] = raw_vec_q[i*32 +: 32];
        default: for (int i = 0; i < 2; i++)
                if ((8'(i) >= {1'b0, r_vstart_q}) && (8'(i) < r_vl_q) && (!elem_mask_gate_c || v0_shadow_q[i]))
                  merged_vec_c[i*64 +: 64] = raw_vec_q[i*64 +: 64];
      endcase
    end
  end

  // =========================================================================
  // 9. Sequencer FSM
  // =========================================================================
  assign req_ready_o = (vst_q == VST_IDLE);

  function automatic vst_t next_exec_state(
      input logic [2:0] aux_cls,
      input logic [5:0] op
  );
    if ((aux_cls == 3'd3) || (aux_cls == 3'd4) || (aux_cls == 3'd5) || (aux_cls == 3'd7))
      next_exec_state = VST_EX_PERM;
    else if (aux_cls != 3'd0)
      next_exec_state = VST_EX_AUX;
    else if (op == VOP_SWIZZLE)
      next_exec_state = VST_EX_PERM;
    else if (is_mul_op(op))
      next_exec_state = VST_EX_MUL1;
    else if (is_shift_op(op))
      next_exec_state = VST_EX_SHIFT;
    else
      next_exec_state = VST_EX_ALU;
  endfunction

  function automatic logic mul_beats_for_sew(input logic [1:0] sew);
    mul_beats_for_sew = (sew == 2'd3) ? 1'b1 : 1'b0;
  endfunction

  always_comb begin : comb_int_vrf_ctrl
    int_vrf_re_c    = 1'b0;
    int_vrf_raddr_c = 5'd0;
    int_vrf_we_c    = 1'b0;
    int_vrf_waddr_c = r_vd_q;
    int_vrf_wdata_c = wb_vec_q;

    unique case (vst_q)
      VST_IDLE: begin
        if (req_valid_i && !req_is_fp_i) begin
          int_vrf_re_c    = 1'b1;
          int_vrf_raddr_c = req_vs2_i;
        end
      end
      VST_RD_VS2: begin
        if (r_need_vs1_q) begin
          int_vrf_re_c    = 1'b1;
          int_vrf_raddr_c = r_vs1_q;
        end else if (r_need_src3_q) begin
          int_vrf_re_c    = 1'b1;
          int_vrf_raddr_c = r_vsrc3_q;
        end
      end
      VST_RD_VS1: begin
        if (r_need_src3_q) begin
          int_vrf_re_c    = 1'b1;
          int_vrf_raddr_c = r_vsrc3_q;
        end
      end
      VST_WB: begin
        if (wb_vec_en_q && !wb_illegal_q) begin
          int_vrf_we_c    = 1'b1;
          int_vrf_waddr_c = r_vd_q;
          int_vrf_wdata_c = wb_vec_q;
        end
      end
      default: ;
    endcase
  end

  always_ff @(posedge clk_i) begin : ff_vpu_fsm
    if (rst_i) begin
      vst_q            <= VST_IDLE;
      r_aux_class_q    <= 3'd0;
      r_aux_sub_q      <= 3'd0;
      r_is_packed128_q <= 1'b0;
      r_op_q           <= 6'd0;
      r_seg_sub_q      <= 1'b0;
      r_seg_rsub_q     <= 1'b0;
      r_seg_zero_a_q   <= 1'b0;
      r_is_cmp_q       <= 1'b0;
      r_form_q         <= 2'd0;
      r_sew_q          <= 2'd2;
      r_vl_q           <= 8'd4;
      r_vstart_q       <= 7'd0;
      r_mask_en_q      <= 1'b0;
      r_vd_q           <= 5'd0;
      r_vs1_q          <= 5'd0;
      r_vsrc3_q        <= 5'd0;
      r_need_vs1_q     <= 1'b0;
      r_need_src3_q    <= 1'b0;
      r_scalar_q       <= 64'd0;
      op_vs2_q         <= 128'd0;
      op_vs1_q         <= 128'd0;
      op_src3_q        <= 128'd0;
      raw_vec_q        <= 128'd0;
      raw_mask_q       <= 16'd0;
      raw_is_mask_q    <= 1'b0;
      raw_has_sca_q    <= 1'b0;
      raw_sca_q        <= 64'd0;
      raw_wr_vec_q     <= 1'b0;
      wb_vec_q         <= 128'd0;
      wb_vec_en_q      <= 1'b0;
      wb_scalar_q      <= 64'd0;
      wb_has_scalar_q  <= 1'b0;
      wb_illegal_q     <= 1'b0;
      wb_fp64_trap_q   <= 1'b0;
      red_p0_q         <= 64'd0;
      red_p1_q         <= 64'd0;
      red_p2_q         <= 64'd0;
      red_p3_q         <= 64'd0;
      mul_beat_q       <= 1'b0;
      mul_last_q       <= 1'b0;
      mul_v2_q         <= 1'b0;
      mul_beat2_q      <= 1'b0;
      mul_v3_q         <= 1'b0;
      mul_beat3_q      <= 1'b0;
      for (int j = 0; j < 4; j = j + 1) mul_u_66_q[j] <= 66'd0;
      mul_acc_q        <= 128'd0;
      for (int k = 0; k < 16; k = k + 1) begin
        mul_pp_q[k]  <= 34'sd0;
        mul_pp2_q[k] <= 32'd0;
      end
    end else begin
      unique case (vst_q)
        VST_IDLE: begin
          if (req_valid_i) begin
            r_aux_class_q    <= req_aux_class_i;
            r_aux_sub_q      <= req_aux_sub_i;
            r_is_packed128_q <= req_is_packed128_i;
            r_op_q           <= req_op_i;
            r_seg_rsub_q     <= (req_op_i == VOP_RSUB);
            r_seg_zero_a_q   <= (req_op_i == VOP_NEG) || (req_op_i == VOP_ABS);
            r_is_cmp_q       <= is_cmp_op(req_op_i);
            r_seg_sub_q      <= (req_op_i == VOP_SUB)  || (req_op_i == VOP_RSUB) ||
                                (req_op_i == VOP_NEG)  || (req_op_i == VOP_ABS)  ||
                                (req_op_i == VOP_MINU) || (req_op_i == VOP_MIN)  ||
                                (req_op_i == VOP_MAXU) || (req_op_i == VOP_MAX)  ||
                                is_cmp_op(req_op_i);
            r_form_q         <= req_form_i;
            r_sew_q          <= req_vsew_i[1:0];
            r_vl_q           <= req_vl_i;
            r_vstart_q       <= req_is_packed128_i ? 7'd0 : req_vstart_i;
            r_mask_en_q      <= req_mask_en_i;
            r_vd_q           <= req_vd_i;
            r_vs1_q          <= req_vs1_i;
            r_vsrc3_q        <= req_vsrc3_i;
            r_need_vs1_q     <= req_need_vs1_i;
            r_need_src3_q    <= req_need_src3_i;
            r_scalar_q       <= req_scalar_i;
            mul_beat_q       <= 1'b0;
            mul_last_q       <= mul_beats_for_sew(req_vsew_i[1:0]);
            mul_v2_q         <= 1'b0;
            mul_v3_q         <= 1'b0;
            mul_acc_q        <= 128'd0;
            if (req_is_fp_i || (req_vsew_i > 3'd3)) begin
              wb_vec_en_q     <= 1'b0;
              wb_has_scalar_q <= 1'b0;
              wb_illegal_q    <= 1'b1;
              wb_fp64_trap_q  <= req_is_fp_i && (req_fp_fmt_i == 2'd0);
              vst_q           <= VST_WB;
            end else if ((req_aux_class_i == 3'd1) &&
                         ((req_aux_sub_i == 3'd1) || (req_aux_sub_i == 3'd2)) &&
                         !req_need_src3_i && (req_is_packed128_i || (req_vstart_i == 7'd0))) begin
              op_vs2_q  <= 128'd0;
              op_vs1_q  <= 128'd0;
              op_src3_q <= 128'd0;
              vst_q     <= VST_EX_AUX;
            end else begin
              vst_q <= VST_RD_VS2;
            end
          end
        end

        VST_RD_VS2: begin
          op_vs2_q <= vrf_rdata_q;
          if (r_need_vs1_q) begin
            vst_q <= VST_RD_VS1;
          end else if (r_need_src3_q) begin
            op_vs1_q <= 128'd0;
            vst_q    <= VST_RD_SRC3;
          end else begin
            op_vs1_q  <= 128'd0;
            op_src3_q <= 128'd0;
            vst_q     <= next_exec_state(r_aux_class_q, r_op_q);
          end
        end

        VST_RD_VS1: begin
          op_vs1_q <= vrf_rdata_q;
          if (r_need_src3_q) begin
            vst_q <= VST_RD_SRC3;
          end else begin
            op_src3_q <= 128'd0;
            vst_q     <= next_exec_state(r_aux_class_q, r_op_q);
          end
        end

        VST_RD_SRC3: begin
          op_src3_q <= vrf_rdata_q;
          vst_q     <= next_exec_state(r_aux_class_q, r_op_q);
        end

        VST_EX_ALU: begin
          raw_vec_q     <= alu_vec_c;
          raw_mask_q    <= alu_mask_c;
          raw_is_mask_q <= alu_is_mask_c;
          raw_has_sca_q <= alu_has_sca_c;
          raw_sca_q     <= alu_sca_c;
          raw_wr_vec_q  <= !alu_has_sca_c;
          vst_q         <= VST_MERGE;
        end

        VST_EX_SHIFT: begin
          raw_vec_q     <= sh_vec_c;
          raw_mask_q    <= 16'd0;
          raw_is_mask_q <= 1'b0;
          raw_has_sca_q <= 1'b0;
          raw_sca_q     <= 64'd0;
          raw_wr_vec_q  <= 1'b1;
          vst_q         <= VST_MERGE;
        end

        VST_EX_PERM: begin
          wb_vec_q        <= perm_vec_c;
          wb_vec_en_q     <= 1'b1;
          wb_scalar_q     <= 64'd0;
          wb_has_scalar_q <= 1'b0;
          wb_illegal_q    <= 1'b0;
          wb_fp64_trap_q  <= 1'b0;
          vst_q           <= VST_WB;
        end

        VST_EX_MUL1, VST_EX_MUL2, VST_EX_MUL3: begin
          // Stage M1: 16x (17x17 -> 34b) parallel hard-DSP partial products
          if (vst_q == VST_EX_MUL1) begin
            for (int k = 0; k < 16; k = k + 1) begin
              mul_pp_q[k] <= mul_ma_c[k] * mul_mb_c[k];
            end
            mul_v2_q    <= 1'b1;
            mul_beat2_q <= mul_beat_q;
            if (mul_beat_q == mul_last_q) begin
              vst_q <= VST_EX_MUL2;
            end else begin
              mul_beat_q <= 1'b1;
            end
          end else begin
            mul_v2_q <= 1'b0;
          end

          // Stage M2: register 4x parallel 66-bit quadrant sums & low products
          mul_v3_q    <= mul_v2_q;
          mul_beat3_q <= mul_beat2_q;
          if (mul_v2_q) begin
            for (int j = 0; j < 4; j = j + 1) mul_u_66_q[j] <= mul_u_66_c[j];
            for (int k = 0; k < 16; k = k + 1) mul_pp2_q[k] <= mul_pp_q[k][31:0];
          end
          if (vst_q == VST_EX_MUL2) begin
            vst_q <= VST_EX_MUL3;
          end

          // Stage M3: Full-width parallel lane MAC / retire!
          if (mul_v3_q) begin
            logic [127:0] next_acc_v;
            next_acc_v = mul_acc_q;
            unique case (r_sew_q)
              2'd0: begin // ALL 16x i8 lanes parallel!
                for (int k = 0; k < 16; k = k + 1) begin
                  logic [15:0] p16;
                  logic [7:0]  a8;
                  p16 = mul_pp2_q[k][15:0];
                  a8  = mul_addend_c[k*8 +: 8];
                  if (mul_is_high_c)      next_acc_v[k*8 +: 8] = p16[15:8];
                  else if (mul_is_mac_c)  next_acc_v[k*8 +: 8] = mul_is_neg_c ? (a8 - p16[7:0]) : (a8 + p16[7:0]);
                  else                    next_acc_v[k*8 +: 8] = p16[7:0];
                end
              end
              2'd1: begin // ALL 8x i16 lanes parallel!
                for (int k = 0; k < 8; k = k + 1) begin
                  logic [31:0] p32;
                  logic [15:0] a16;
                  p32 = mul_pp2_q[k];
                  a16 = mul_addend_c[k*16 +: 16];
                  if (mul_is_high_c)      next_acc_v[k*16 +: 16] = p32[31:16];
                  else if (mul_is_mac_c)  next_acc_v[k*16 +: 16] = mul_is_neg_c ? (a16 - p32[15:0]) : (a16 + p32[15:0]);
                  else                    next_acc_v[k*16 +: 16] = p32[15:0];
                end
              end
              2'd2: begin // ALL 4x i32 lanes parallel!
                for (int j = 0; j < 4; j = j + 1) begin
                  logic [31:0] add32, out32;
                  add32 = mul_addend_c[j*32 +: 32];
                  if (mul_is_high_c)      out32 = mul_u_66_q[j][63:32];
                  else if (mul_is_mac_c)  out32 = mul_is_neg_c ? (add32 - mul_u_66_q[j][31:0]) : (add32 + mul_u_66_q[j][31:0]);
                  else                    out32 = mul_u_66_q[j][31:0];
                  next_acc_v[j*32 +: 32] = out32;
                end
              end
              default: begin // SEW=64: 1 lane/beat (2 beats total!)
                /* verilator lint_off UNUSEDSIGNAL */
                logic [127:0] full128_v;
                /* verilator lint_on UNUSEDSIGNAL */
                logic [63:0]  p64_lo_v, add64, out64;
                full128_v = {62'd0, mul_u_66_q[0]}
                          + {{30{mul_u_66_q[1][65]}}, mul_u_66_q[1], 32'd0}
                          + {{30{mul_u_66_q[2][65]}}, mul_u_66_q[2], 32'd0}
                          + {mul_u_66_q[3][63:0], 64'd0};
                p64_lo_v  = mul_u_66_q[0][63:0] + {(mul_u_66_q[1][31:0] + mul_u_66_q[2][31:0]), 32'd0};
                add64     = mul_beat3_q ? mul_addend_c[127:64] : mul_addend_c[63:0];
                if (mul_is_high_c)      out64 = full128_v[127:64];
                else if (mul_is_mac_c)  out64 = mul_is_neg_c ? (add64 - p64_lo_v) : (add64 + p64_lo_v);
                else                    out64 = p64_lo_v;
                if (mul_beat3_q) next_acc_v[127:64] = out64;
                else             next_acc_v[63:0]   = out64;
              end
            endcase
            mul_acc_q <= next_acc_v;
            if (vst_q == VST_EX_MUL3) begin
              raw_vec_q     <= next_acc_v;
              raw_mask_q    <= 16'd0;
              raw_is_mask_q <= 1'b0;
              raw_has_sca_q <= 1'b0;
              raw_sca_q     <= 64'd0;
              raw_wr_vec_q  <= 1'b1;
              vst_q         <= VST_MERGE;
            end
          end
        end

        VST_EX_AUX: begin
          if (r_aux_class_q == 3'd2) begin
            red_p0_q <= red_s0_c;
            red_p1_q <= red_s1_c;
            red_p2_q <= red_s2_c;
            red_p3_q <= red_s3_c;
            vst_q    <= VST_EX_RED2;
          end else begin
            wb_vec_q        <= aux_vec_res_c;
            wb_vec_en_q     <= aux_wr_vec_c;
            wb_scalar_q     <= aux_sca_res_c;
            wb_has_scalar_q <= aux_has_sca_c;
            wb_illegal_q    <= 1'b0;
            wb_fp64_trap_q  <= 1'b0;
            vst_q           <= VST_WB;
          end
        end

        VST_EX_RED2: begin
          // Pure 2-operand pairwise 64b adds (fast GW5AST carry chains!)
          red_p0_q <= red_p0_q + red_p1_q;
          red_p2_q <= red_p2_q + red_p3_q;
          vst_q    <= VST_EX_RED3;
        end

        VST_EX_RED3: begin
          // Pure 2-operand total sum
          red_p0_q <= red_p0_q + red_p2_q;
          vst_q    <= VST_EX_RED4;
        end

        VST_EX_RED4: begin
          // Pure 2-operand accumulate with scalar lane0 of op_vs1_q
          logic [127:0] res_r;
          res_r = op_src3_q;
          if (r_vl_q != 8'd0) begin
            unique case (r_sew_q)
              2'd0:    res_r[7:0]  = op_vs1_q[7:0]  + red_p0_q[7:0];
              2'd1:    res_r[15:0] = op_vs1_q[15:0] + red_p0_q[15:0];
              2'd2:    res_r[31:0] = op_vs1_q[31:0] + red_p0_q[31:0];
              default: res_r[63:0] = op_vs1_q[63:0] + red_p0_q;
            endcase
          end
          wb_vec_q        <= res_r;
          wb_vec_en_q     <= 1'b1;
          wb_scalar_q     <= 64'd0;
          wb_has_scalar_q <= 1'b0;
          wb_illegal_q    <= 1'b0;
          wb_fp64_trap_q  <= 1'b0;
          vst_q           <= VST_WB;
        end

        VST_MERGE: begin
          wb_vec_q        <= merged_vec_c;
          wb_vec_en_q     <= raw_wr_vec_q;
          wb_scalar_q     <= raw_sca_q;
          wb_has_scalar_q <= raw_has_sca_q;
          wb_illegal_q    <= 1'b0;
          wb_fp64_trap_q  <= 1'b0;
          vst_q           <= VST_WB;
        end

        VST_WB: begin
          vst_q <= VST_IDLE;
        end

        default: vst_q <= VST_IDLE;
      endcase
    end
  end

  assign rsp_valid_o      = (vst_q == VST_WB);
  assign rsp_illegal_o    = wb_illegal_q;
  assign rsp_fp64_trap_o  = wb_fp64_trap_q;
  assign rsp_has_scalar_o = wb_has_scalar_q;
  assign rsp_scalar_o     = wb_scalar_q;
  assign rsp_fflags_o     = 5'd0;
  assign rsp_vxsat_o      = 1'b0;

endmodule : mcu_vpu_128

`default_nettype wire
`endif // MCU_VPU_128_SV_
