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
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [2:0]   req_frm_i,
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

  // Canonical IEEE-754 Vector FP Formats & Opcodes (`VEC_FP64_MODE = 0`: FP32/FP16/BF16 HW!)
  localparam logic [1:0] FP_FMT_D      = 2'd0; // Unsupported -> traps cleanly (mcause=2)
  localparam logic [1:0] FP_FMT_S      = 2'd1; // IEEE-754 binary32 (4 lanes)
  localparam logic [1:0] FP_FMT_H      = 2'd2; // IEEE-754 binary16 / Zvfh (8 lanes)
  localparam logic [1:0] FP_FMT_BF16   = 2'd3; // BFloat16 / altfmt=1 (8 lanes)

  localparam logic [2:0] FP_RM_RNE     = 3'd0;
  localparam logic [2:0] FP_RM_RTZ     = 3'd1;
  localparam logic [2:0] FP_RM_RDN     = 3'd2;
  localparam logic [2:0] FP_RM_RUP     = 3'd3;
  localparam logic [2:0] FP_RM_RMM     = 3'd4;

  localparam logic [5:0] VFOP_ADD      = 6'd0;
  localparam logic [5:0] VFOP_SUB      = 6'd1;
  localparam logic [5:0] VFOP_RSUB     = 6'd2;
  localparam logic [5:0] VFOP_MUL      = 6'd3;
  localparam logic [5:0] VFOP_MIN      = 6'd7;
  localparam logic [5:0] VFOP_MAX      = 6'd8;
  localparam logic [5:0] VFOP_SGNJ     = 6'd9;
  localparam logic [5:0] VFOP_SGNJN    = 6'd10;
  localparam logic [5:0] VFOP_SGNJX    = 6'd11;
  localparam logic [5:0] VFOP_MFEQ     = 6'd12;
  localparam logic [5:0] VFOP_MFNE     = 6'd13;
  localparam logic [5:0] VFOP_MFLT     = 6'd14;
  localparam logic [5:0] VFOP_MFLE     = 6'd15;
  localparam logic [5:0] VFOP_MFGT     = 6'd16;
  localparam logic [5:0] VFOP_MFGE     = 6'd17;
  localparam logic [5:0] VFOP_MACC     = 6'd18;
  localparam logic [5:0] VFOP_NMACC    = 6'd19;
  localparam logic [5:0] VFOP_MSAC     = 6'd20;
  localparam logic [5:0] VFOP_NMSAC    = 6'd21;
  localparam logic [5:0] VFOP_MADD     = 6'd22;
  localparam logic [5:0] VFOP_NMADD    = 6'd23;
  localparam logic [5:0] VFOP_MSUB     = 6'd24;
  localparam logic [5:0] VFOP_NMSUB    = 6'd25;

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
  typedef enum logic [4:0] {
    VST_IDLE      = 5'd0,
    VST_RD_VS2    = 5'd1,
    VST_RD_VS1    = 5'd2,
    VST_RD_SRC3   = 5'd3,
    VST_EX_ALU    = 5'd4,
    VST_EX_SHIFT  = 5'd5,
    VST_EX_MUL1   = 5'd6,
    VST_EX_MUL2   = 5'd7,
    VST_EX_MUL3   = 5'd8,
    VST_EX_PERM   = 5'd9,
    VST_EX_AUX    = 5'd10,
    VST_EX_RED2   = 5'd11,
    VST_MERGE     = 5'd12,
    VST_WB        = 5'd13,
    VST_EX_RED3   = 5'd14,
    VST_EX_RED4   = 5'd15,
    VST_FP_PREP   = 5'd16,
    VST_FP_MUL    = 5'd17,
    VST_FP_ALIGN1 = 5'd18,
    VST_FP_ALIGN2 = 5'd19,
    VST_FP_NORM   = 5'd20,
    VST_FP_PACK   = 5'd21,
    VST_FP_UNP_A  = 5'd22,
    VST_FP_UNP_B  = 5'd23
  } vst_t;

  (* syn_maxfan = 32 *) vst_t         vst_q;
  logic [2:0]   r_aux_class_q;
  logic [2:0]   r_aux_sub_q;
  logic         r_is_fp_q;
  logic [1:0]   r_fp_fmt_q;
  logic [2:0]   r_frm_q;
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
  logic [1:0]   ex_beat_q;

  logic [127:0] wb_vec_q;
  logic         wb_vec_en_q;
  logic [63:0]  wb_scalar_q;
  logic         wb_has_scalar_q;
  logic         wb_illegal_q;
  logic         wb_fp64_trap_q;
  logic [4:0]   wb_fflags_q;

  // Compact Time-Multiplexed Single-Lane IEEE-754 FP32/FP16/BF16 Pipeline Registers
  typedef struct packed {
    logic              sign;
    logic signed [9:0] exp;
    logic [23:0]       mant;
    logic              is_zero;
    logic              is_sub;
    logic              is_inf;
    logic              is_nan;
    logic              is_snan;
  } fp32_unp_t;

  typedef struct packed {
    logic [31:0] bits;
    logic [4:0]  flags; // {NV, DZ, OF, UF, NX}
  } fp32_res_t;

  logic [2:0]        fp_lane_q;
  fp32_unp_t         fp_ua_q, fp_ub_q;
  logic [31:0]       fp_raw_a_q, fp_raw_b_q, fp_raw_c_q;
  logic [23:0]       fp_ma_q, fp_mb_q, fp_mc_q;
  logic signed [9:0] fp_ep_q, fp_ec_q, fp_ediff0_q;
  logic              fp_psgn_q, fp_csgn_q, fp_czero_q;
  logic [47:0]       fp_f3_pa_q;
  logic              fp_f3_ptop_q, fp_f3_eq_q, fp_f3_shovf_q;
  logic [5:0]        fp_f3_sh_q;
  logic signed [9:0] fp_f3_ts_q;
  logic [50:0]       fp_f4_sum_q;
  logic signed [9:0] fp_f4_ts_q;
  logic              fp_f4_st_q, fp_f4_sign_q, fp_f4_eff_sub_q;
  logic [26:0]       fp_f5_sig27_q;
  logic [4:0]        fp_f5_sh_use_q;
  logic signed [9:0] fp_f5_d_emin_q;
  logic              fp_f5_st_q, fp_f5_is_tiny_q, fp_f5_sh_ovf_q;
  logic              fp_f5_sign_q, fp_f5_eff_sub_q, fp_f5_exact_zero_q;

  logic [63:0]  red_p0_q, red_p1_q, red_p2_q, red_p3_q;

  // Compact 3-stage pipelined 4x (17x17 -> 34b) hard-DSP multiplier registers
  // Shared by BOTH integer MUL/MAC AND IEEE-754 FP32/FP16/BF16 24x24 mantissa!
  // Maps cleanly to 4 x GW5AST-138B MULTALU27X18 hard DSP blocks (1.3% of 298 DSPs):
  //   * SEW=8  (16x i8)  : 4 lanes/beat (4 beats)
  //   * SEW=16 (8x i16)  : 4 lanes/beat (2 beats)
  //   * SEW=32 (4x i32)  : 1 full 33x33 lane/beat (4 beats)
  //   * SEW=64 (2x i64)  : 1 quadrant/beat (8 beats)
  //   * FP32/FP16/BF16   : 1 full 24x24 mantissa/cycle (4x 12x12 quadrants parallel!)
  logic [2:0]         mul_beat_q;
  logic [2:0]         mul_last_q;
  logic               mul_v2_q;
  logic [2:0]         mul_beat2_q;
  logic               mul_v3_q;
  logic [2:0]         mul_beat3_q;
  logic signed [33:0] mul_pp_q  [0:3];
  logic [31:0]        mul_pp2_q [0:3];
  logic [65:0]        mul_u_66_q;
  logic [127:0]       mul_q64_acc_q;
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

  function automatic logic is_fp_cmp_op(input logic [5:0] op);
    is_fp_cmp_op = (op >= VFOP_MFEQ) && (op <= VFOP_MFGE);
  endfunction

  function automatic logic is_fp_fast_op(input logic [5:0] op);
    is_fp_fast_op = (op >= VFOP_MIN) && (op <= VFOP_MFGE);
  endfunction

  function automatic logic is_fp_supported_op(input logic [5:0] op);
    is_fp_supported_op = (op <= VFOP_MUL) ||
                         ((op >= VFOP_MIN) && (op <= VFOP_NMSUB));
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
  // 3. Compact 64-bit 2-Beat Segmented Integer SIMD ALU / Compare / Bitwise
  //    (Half LUTs & single 73-bit unbroken GW5A carry chain; beats 0..1!)
  // =========================================================================
  logic [63:0]  alu64_vec_c;
  logic [7:0]   alu64_mask_c;
  logic [7:0]   alu64_bm_c;
  logic         alu_is_mask_c;
  logic         alu_has_sca_c;

  logic [63:0]  alu_vs2_h_c, alu_opb_h_c, alu_vs1_h_c, alu_src3_h_c;
  logic [7:0]   alu_v0_h_c;
  assign alu_vs2_h_c  = ex_beat_q[0] ? op_vs2_q[127:64]  : op_vs2_q[63:0];
  assign alu_opb_h_c  = ex_beat_q[0] ? op_b_c[127:64]    : op_b_c[63:0];
  assign alu_vs1_h_c  = ex_beat_q[0] ? op_vs1_q[127:64]  : op_vs1_q[63:0];
  assign alu_src3_h_c = ex_beat_q[0] ? op_src3_q[127:64] : op_src3_q[63:0];

  always_comb begin : comb_alu_v0_half
    if (!ex_beat_q[0]) begin
      alu_v0_h_c = v0_shadow_q[7:0];
    end else unique case (r_sew_q)
      2'd0:    alu_v0_h_c = v0_shadow_q[15:8];
      2'd1:    alu_v0_h_c = {4'd0, v0_shadow_q[7:4]};
      2'd2:    alu_v0_h_c = {6'd0, v0_shadow_q[3:2]};
      default: alu_v0_h_c = {7'd0, v0_shadow_q[1]};
    endcase
  end

  logic [63:0]  seg_sum_c;
  logic [7:0]   seg_cout_c;
  logic [7:0]   seg_a_msb_c, seg_b_msb_c, seg_s_msb_c;
  logic [71:0]  seg_a_h0_c, seg_b_h0_c;
  logic [72:0]  seg_s_h0_c;
  logic [6:0]   seg_brk_c;

  always_comb begin : comb_seg_pack
    logic [63:0] lhs_v, rhs_v;
    lhs_v = r_seg_rsub_q ? alu_opb_h_c : (r_seg_zero_a_q ? 64'd0 : alu_vs2_h_c);
    rhs_v = r_seg_rsub_q ? alu_vs2_h_c : (r_seg_zero_a_q ? alu_vs2_h_c : alu_opb_h_c);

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

    for (int bi = 0; bi < 8; bi = bi + 1) begin
      seg_a_h0_c[bi*9 + 1 +: 8] = lhs_v[bi*8 +: 8];
      seg_b_h0_c[bi*9 + 1 +: 8] = r_seg_sub_q ? ~rhs_v[bi*8 +: 8] : rhs_v[bi*8 +: 8];
      seg_a_msb_c[bi]           = lhs_v[bi*8 + 7];
      seg_b_msb_c[bi]           = rhs_v[bi*8 + 7];
      if (bi < 7) begin
        seg_a_h0_c[bi*9 + 9] = seg_brk_c[bi] ? r_seg_sub_q : 1'b0;
        seg_b_h0_c[bi*9 + 9] = seg_brk_c[bi] ? r_seg_sub_q : 1'b1;
      end
    end
  end

  assign seg_s_h0_c = {1'b0, seg_a_h0_c} + {1'b0, seg_b_h0_c};

  always_comb begin : comb_seg_unpack
    for (int bi = 0; bi < 8; bi = bi + 1) begin
      seg_sum_c[bi*8 +: 8] = seg_s_h0_c[bi*9 + 1 +: 8];
      seg_s_msb_c[bi]      = seg_s_h0_c[bi*9 + 8];
      if (bi < 7) begin
        seg_cout_c[bi] = seg_brk_c[bi] ? seg_s_h0_c[bi*9 + 9] : ~seg_s_h0_c[bi*9 + 9];
      end else begin
        seg_cout_c[7]  = seg_s_h0_c[72];
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_seg_lsb_w = seg_s_h0_c[0];
  /* verilator lint_on UNUSEDSIGNAL */

  logic [7:0] lane_eq_c, lane_ltu_c, lane_lts_c, lane_cmp_c;
  always_comb begin : comb_lane_cmp
    logic [7:0] bzero_v;
    logic       ovf_v;
    ovf_v      = 1'b0;
    lane_eq_c  = 8'd0;
    lane_ltu_c = 8'd0;
    lane_lts_c = 8'd0;
    lane_cmp_c = 8'd0;
    for (int i = 0; i < 8; i = i + 1) bzero_v[i] = (seg_sum_c[i*8 +: 8] == 8'd0);

    unique case (r_sew_q)
      2'd0: for (int i = 0; i < 8; i++) begin
        ovf_v         = (seg_a_msb_c[i] != seg_b_msb_c[i]) && (seg_s_msb_c[i] != seg_a_msb_c[i]);
        lane_eq_c[i]  = bzero_v[i];
        lane_ltu_c[i] = ~seg_cout_c[i];
        lane_lts_c[i] = seg_s_msb_c[i] ^ ovf_v;
      end
      2'd1: for (int i = 0; i < 4; i++) begin
        ovf_v         = (seg_a_msb_c[i*2+1] != seg_b_msb_c[i*2+1]) && (seg_s_msb_c[i*2+1] != seg_a_msb_c[i*2+1]);
        lane_eq_c[i]  = &bzero_v[i*2 +: 2];
        lane_ltu_c[i] = ~seg_cout_c[i*2+1];
        lane_lts_c[i] = seg_s_msb_c[i*2+1] ^ ovf_v;
      end
      2'd2: for (int i = 0; i < 2; i++) begin
        ovf_v         = (seg_a_msb_c[i*4+3] != seg_b_msb_c[i*4+3]) && (seg_s_msb_c[i*4+3] != seg_a_msb_c[i*4+3]);
        lane_eq_c[i]  = &bzero_v[i*4 +: 4];
        lane_ltu_c[i] = ~seg_cout_c[i*4+3];
        lane_lts_c[i] = seg_s_msb_c[i*4+3] ^ ovf_v;
      end
      default: begin
        ovf_v         = (seg_a_msb_c[7] != seg_b_msb_c[7]) && (seg_s_msb_c[7] != seg_a_msb_c[7]);
        lane_eq_c[0]  = &bzero_v;
        lane_ltu_c[0] = ~seg_cout_c[7];
        lane_lts_c[0] = seg_s_msb_c[7] ^ ovf_v;
      end
    endcase

    for (int i = 0; i < 8; i = i + 1) begin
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
    logic [7:0] pick_a_v, bm_v;
    alu64_vec_c   = seg_sum_c;
    alu64_mask_c  = lane_cmp_c;
    alu64_bm_c    = 8'd0;
    alu_is_mask_c = r_is_cmp_q && !r_is_packed128_q;
    alu_has_sca_c = (r_op_q == VOP_BITMASK);
    pick_a_v      = 8'd0;
    bm_v          = 8'd0;

    unique case (r_op_q)
      VOP_ADD, VOP_SUB, VOP_RSUB, VOP_NEG: alu64_vec_c = seg_sum_c;
      VOP_AND:       alu64_vec_c = alu_vs2_h_c & alu_opb_h_c;
      VOP_OR:        alu64_vec_c = alu_vs2_h_c | alu_opb_h_c;
      VOP_XOR:       alu64_vec_c = alu_vs2_h_c ^ alu_opb_h_c;
      VOP_ANDN:      alu64_vec_c = alu_vs2_h_c & ~alu_opb_h_c;
      VOP_NOT:       alu64_vec_c = ~alu_vs2_h_c;
      VOP_BITSELECT: alu64_vec_c = (alu_vs2_h_c & alu_src3_h_c) | (alu_vs1_h_c & ~alu_src3_h_c);
      VOP_ABS: begin
        unique case (r_sew_q)
          2'd0: for (int i = 0; i < 8; i++) alu64_vec_c[i*8  +: 8]  = alu_vs2_h_c[i*8  + 7]  ? seg_sum_c[i*8  +: 8]  : alu_vs2_h_c[i*8  +: 8];
          2'd1: for (int i = 0; i < 4; i++) alu64_vec_c[i*16 +: 16] = alu_vs2_h_c[i*16 + 15] ? seg_sum_c[i*16 +: 16] : alu_vs2_h_c[i*16 +: 16];
          2'd2: for (int i = 0; i < 2; i++) alu64_vec_c[i*32 +: 32] = alu_vs2_h_c[i*32 + 31] ? seg_sum_c[i*32 +: 32] : alu_vs2_h_c[i*32 +: 32];
          default: alu64_vec_c = alu_vs2_h_c[63] ? seg_sum_c : alu_vs2_h_c;
        endcase
      end
      VOP_MINU, VOP_MIN, VOP_MAXU, VOP_MAX, VOP_MERGE: begin
        for (int i = 0; i < 8; i = i + 1) begin
          unique case (r_op_q)
            VOP_MINU: pick_a_v[i] = lane_ltu_c[i];
            VOP_MIN:  pick_a_v[i] = lane_lts_c[i];
            VOP_MAXU: pick_a_v[i] = ~lane_ltu_c[i];
            VOP_MAX:  pick_a_v[i] = ~lane_lts_c[i];
            default:  pick_a_v[i] = ~alu_v0_h_c[i];
          endcase
        end
        unique case (r_sew_q)
          2'd0: for (int i = 0; i < 8; i++) alu64_vec_c[i*8  +: 8]  = pick_a_v[i] ? alu_vs2_h_c[i*8  +: 8]  : alu_opb_h_c[i*8  +: 8];
          2'd1: for (int i = 0; i < 4; i++) alu64_vec_c[i*16 +: 16] = pick_a_v[i] ? alu_vs2_h_c[i*16 +: 16] : alu_opb_h_c[i*16 +: 16];
          2'd2: for (int i = 0; i < 2; i++) alu64_vec_c[i*32 +: 32] = pick_a_v[i] ? alu_vs2_h_c[i*32 +: 32] : alu_opb_h_c[i*32 +: 32];
          default: alu64_vec_c = pick_a_v[0] ? alu_vs2_h_c : alu_opb_h_c;
        endcase
      end
      VOP_MSEQ, VOP_MSNE, VOP_MSLTU, VOP_MSLT, VOP_MSLEU, VOP_MSLE, VOP_MSGTU, VOP_MSGT: begin
        unique case (r_sew_q)
          2'd0: for (int i = 0; i < 8; i++) alu64_vec_c[i*8  +: 8]  = {8{lane_cmp_c[i]}};
          2'd1: for (int i = 0; i < 4; i++) alu64_vec_c[i*16 +: 16] = {16{lane_cmp_c[i]}};
          2'd2: for (int i = 0; i < 2; i++) alu64_vec_c[i*32 +: 32] = {32{lane_cmp_c[i]}};
          default: alu64_vec_c = {64{lane_cmp_c[0]}};
        endcase
      end
      VOP_BITMASK: begin
        unique case (r_sew_q)
          2'd0: for (int i = 0; i < 8; i++) bm_v[i] = alu_vs2_h_c[i*8  + 7];
          2'd1: for (int i = 0; i < 4; i++) bm_v[i] = alu_vs2_h_c[i*16 + 15];
          2'd2: for (int i = 0; i < 2; i++) bm_v[i] = alu_vs2_h_c[i*32 + 31];
          default: bm_v[0] = alu_vs2_h_c[63];
        endcase
        alu64_bm_c  = bm_v;
        alu64_vec_c = 64'd0;
      end
      default: alu64_vec_c = alu_vs2_h_c;
    endcase
  end

  // =========================================================================
  // 4. Compact 64-bit 2-Beat Bit-Reversing Segmented Funnel Shifter
  //    (Half LUTs vs 128-bit parallel; serves ALL SLL/SRL/SRA SEW=8..64!)
  // =========================================================================
  function automatic logic [63:0] bitrev64_by_sew(input logic [63:0] v, input logic [1:0] sew);
    logic [63:0] o;
    unique case (sew)
      2'd0:    for (int i = 0; i < 8; i++) for (int b = 0; b < 8;  b++) o[i*8  + b] = v[i*8  + (7  - b)];
      2'd1:    for (int i = 0; i < 4; i++) for (int b = 0; b < 16; b++) o[i*16 + b] = v[i*16 + (15 - b)];
      2'd2:    for (int i = 0; i < 2; i++) for (int b = 0; b < 32; b++) o[i*32 + b] = v[i*32 + (31 - b)];
      default: for (int b = 0; b < 64; b++) o[b] = v[63 - b];
    endcase
    bitrev64_by_sew = o;
  endfunction

  logic [63:0] sh64_vec_c;
  always_comb begin : comb_shifter
    logic        is_left_v, is_arith_v;
    logic [63:0] s0, s1, s2, s3, s4, s5, s6;
    logic [5:0]  bsh [0:7];
    logic [7:0]  bfill;

    is_left_v  = (r_op_q == VOP_SLL);
    is_arith_v = (r_op_q == VOP_SRA);
    s0         = is_left_v ? bitrev64_by_sew(alu_vs2_h_c, r_sew_q) : alu_vs2_h_c;

    for (int by = 0; by < 8; by = by + 1) begin
      unique case (r_sew_q)
        2'd0: begin
          bsh[by]   = {3'd0, (r_form_q == 2'd0) ? alu_vs1_h_c[by*8 +: 3] : r_scalar_q[2:0]};
          bfill[by] = is_arith_v & alu_vs2_h_c[by*8 + 7];
        end
        2'd1: begin
          bsh[by]   = {2'd0, (r_form_q == 2'd0) ? alu_vs1_h_c[(by & ~1)*8 +: 4] : r_scalar_q[3:0]};
          bfill[by] = is_arith_v & alu_vs2_h_c[(by | 1)*8 + 7];
        end
        2'd2: begin
          bsh[by]   = {1'b0, (r_form_q == 2'd0) ? alu_vs1_h_c[(by & ~3)*8 +: 5] : r_scalar_q[4:0]};
          bfill[by] = is_arith_v & alu_vs2_h_c[(by | 3)*8 + 7];
        end
        default: begin
          bsh[by]   = (r_form_q == 2'd0) ? alu_vs1_h_c[5:0] : r_scalar_q[5:0];
          bfill[by] = is_arith_v & alu_vs2_h_c[63];
        end
      endcase
    end

    // Stage 1: shift right by 32 (SEW=64 only)
    for (int by = 0; by < 8; by = by + 1) begin
      if ((r_sew_q == 2'd3) && bsh[by][5]) begin
        s1[by*8 +: 8] = (by < 4) ? s0[((by < 4) ? (by + 4) : 0)*8 +: 8] : {8{bfill[by]}};
      end else begin
        s1[by*8 +: 8] = s0[by*8 +: 8];
      end
    end

    // Stage 2: shift right by 16 (SEW>=32)
    for (int by = 0; by < 8; by = by + 1) begin
      logic in_lane16;
      in_lane16 = (r_sew_q == 2'd2) ? ((by & 3) < 2) : (by < 6);
      if ((r_sew_q >= 2'd2) && bsh[by][4]) begin
        s2[by*8 +: 8] = (in_lane16 && (by < 6)) ? s1[((by < 6) ? (by + 2) : 0)*8 +: 8] : {8{bfill[by]}};
      end else begin
        s2[by*8 +: 8] = s1[by*8 +: 8];
      end
    end

    // Stage 3: shift right by 8 (SEW>=16)
    for (int by = 0; by < 8; by = by + 1) begin
      logic in_lane8;
      unique case (r_sew_q)
        2'd1:    in_lane8 = ((by & 1) == 0);
        2'd2:    in_lane8 = ((by & 3) < 3);
        default: in_lane8 = (by < 7);
      endcase
      if ((r_sew_q >= 2'd1) && bsh[by][3]) begin
        s3[by*8 +: 8] = (in_lane8 && (by < 7)) ? s2[((by < 7) ? (by + 1) : 0)*8 +: 8] : {8{bfill[by]}};
      end else begin
        s3[by*8 +: 8] = s2[by*8 +: 8];
      end
    end

    // Stages 4, 5, 6: shift right by 4, 2, 1
    for (int by = 0; by < 8; by = by + 1) begin
      logic       cross_ok;
      logic [3:0] hi4;
      unique case (r_sew_q)
        2'd0:    cross_ok = 1'b0;
        2'd1:    cross_ok = ((by & 1) == 0);
        2'd2:    cross_ok = ((by & 3) < 3);
        default: cross_ok = (by < 7);
      endcase
      hi4           = (cross_ok && (by < 7)) ? s3[((by < 7) ? (by + 1) : 0)*8 +: 4] : {4{bfill[by]}};
      s4[by*8 +: 8] = bsh[by][2] ? {hi4, s3[by*8 + 4 +: 4]} : s3[by*8 +: 8];
    end
    for (int by = 0; by < 8; by = by + 1) begin
      logic       cross_ok;
      logic [1:0] hi2;
      unique case (r_sew_q)
        2'd0:    cross_ok = 1'b0;
        2'd1:    cross_ok = ((by & 1) == 0);
        2'd2:    cross_ok = ((by & 3) < 3);
        default: cross_ok = (by < 7);
      endcase
      hi2           = (cross_ok && (by < 7)) ? s4[((by < 7) ? (by + 1) : 0)*8 +: 2] : {2{bfill[by]}};
      s5[by*8 +: 8] = bsh[by][1] ? {hi2, s4[by*8 + 2 +: 6]} : s4[by*8 +: 8];
    end
    for (int by = 0; by < 8; by = by + 1) begin
      logic cross_ok;
      logic hi1;
      unique case (r_sew_q)
        2'd0:    cross_ok = 1'b0;
        2'd1:    cross_ok = ((by & 1) == 0);
        2'd2:    cross_ok = ((by & 3) < 3);
        default: cross_ok = (by < 7);
      endcase
      hi1           = (cross_ok && (by < 7)) ? s5[((by < 7) ? (by + 1) : 0)*8] : bfill[by];
      s6[by*8 +: 8] = bsh[by][0] ? {hi1, s5[by*8 + 1 +: 7]} : s5[by*8 +: 8];
    end

    sh64_vec_c = is_left_v ? bitrev64_by_sew(s6, r_sew_q) : s6;
  end

  // =========================================================================
  // 5. Compact 4-Byte (32-bit) 4-Beat Permute Crossbar (4x Smaller LUTs!)
  //    Serves: VOP_SWIZZLE, VSLIDEUP/1UP, VSLIDEDOWN/1DOWN, VRGATHER, REPLACE
  // =========================================================================
  logic [31:0] perm32_vec_c;
  always_comb begin : comb_perm_xbar
    logic [63:0] shamt, vs1_w64;
    logic [31:0] vs1_w32, src3_w32;
    logic        sh_ovf;
    logic [4:0]  sh_clamped;
    logic [4:0]  nelems;

    shamt      = (r_form_q == 2'd2) ? {59'd0, r_scalar_q[4:0]} : r_scalar_q;
    sh_ovf     = (shamt[63:5] != 59'd0);
    sh_clamped = sh_ovf ? 5'd16 : shamt[4:0];
    unique case (r_sew_q)
      2'd0:    nelems = 5'd16;
      2'd1:    nelems = 5'd8;
      2'd2:    nelems = 5'd4;
      default: nelems = 5'd2;
    endcase

    unique case (ex_beat_q)
      2'd0:    begin vs1_w32 = op_vs1_q[31:0];   src3_w32 = op_src3_q[31:0];   end
      2'd1:    begin vs1_w32 = op_vs1_q[63:32];  src3_w32 = op_src3_q[63:32];  end
      2'd2:    begin vs1_w32 = op_vs1_q[95:64];  src3_w32 = op_src3_q[95:64];  end
      default: begin vs1_w32 = op_vs1_q[127:96]; src3_w32 = op_src3_q[127:96]; end
    endcase
    vs1_w64 = ex_beat_q[1] ? op_vs1_q[127:64] : op_vs1_q[63:0];

    for (int j = 0; j < 4; j = j + 1) begin
      logic [3:0] by_v;
      logic [4:0] elem_v, off_v, gi_v;
      logic [2:0] sub_v;
      logic       active_v, gi_ovf;
      logic [7:0] sw_i;
      logic [3:0] se, de, px_idx_v;
      logic       px_zero_v, px_keep_v, px_sca_v;

      by_v      = {ex_beat_q, j[1:0]};
      off_v     = 5'd0;
      sw_i      = vs1_w32[j*8 +: 8];
      se        = 4'd0;
      de        = 4'd0;
      gi_v      = sh_clamped;
      gi_ovf    = 1'b0;
      px_idx_v  = by_v;
      px_zero_v = 1'b0;
      px_keep_v = 1'b0;
      px_sca_v  = 1'b0;

      unique case (r_sew_q)
        2'd0:    begin elem_v = {1'b0, by_v};      sub_v = 3'd0;              end
        2'd1:    begin elem_v = {2'b0, by_v[3:1]}; sub_v = {2'b0, by_v[0]};   end
        2'd2:    begin elem_v = {3'b0, by_v[3:2]}; sub_v = {1'b0, by_v[1:0]}; end
        default: begin elem_v = {4'b0, by_v[3]};   sub_v = by_v[2:0];         end
      endcase

      active_v = ({3'd0, elem_v} >= {1'b0, r_vstart_q}) &&
                 ({3'd0, elem_v} < r_vl_q) &&
                 (!r_mask_en_q || v0_shadow_q[{3'd0, elem_v[3:0]}]);

      if (r_aux_class_q == 3'd0) begin
        if (sw_i[7:4] == 4'd0) px_idx_v  = sw_i[3:0];
        else                   px_zero_v = 1'b1;
      end else if (r_aux_class_q == 3'd3) begin
        off_v = (r_aux_sub_q == 3'd1) ? 5'd1 : sh_clamped;
        if (!active_v) begin
          px_keep_v = 1'b1;
        end else if ((r_aux_sub_q == 3'd1) && (elem_v == 5'd0)) begin
          px_sca_v = 1'b1;
        end else if (elem_v < off_v) begin
          px_keep_v = 1'b1;
        end else begin
          se = elem_v[3:0] - off_v[3:0];
          unique case (r_sew_q)
            2'd0:    px_idx_v = se;
            2'd1:    px_idx_v = {se[2:0], sub_v[0]};
            2'd2:    px_idx_v = {se[1:0], sub_v[1:0]};
            default: px_idx_v = {se[0],   sub_v[2:0]};
          endcase
        end
      end else if (r_aux_class_q == 3'd4) begin
        off_v = (r_aux_sub_q == 3'd1) ? 5'd1 : sh_clamped;
        if (!active_v) begin
          px_keep_v = 1'b1;
        end else if ((r_aux_sub_q == 3'd1) && ({3'd0, elem_v + 5'd1} == r_vl_q)) begin
          px_sca_v = 1'b1;
        end else if ((elem_v + off_v) >= nelems) begin
          px_zero_v = 1'b1;
        end else begin
          de = elem_v[3:0] + off_v[3:0];
          unique case (r_sew_q)
            2'd0:    px_idx_v = de;
            2'd1:    px_idx_v = {de[2:0], sub_v[0]};
            2'd2:    px_idx_v = {de[1:0], sub_v[1:0]};
            default: px_idx_v = {de[0],   sub_v[2:0]};
          endcase
        end
      end else if (r_aux_class_q == 3'd5) begin
        if (r_aux_sub_q == 3'd0) begin
          unique case (r_sew_q)
            2'd0:    begin gi_ovf = (vs1_w32[j*8 + 4 +: 4] != 4'd0);            gi_v = {1'b0, vs1_w32[j*8 +: 4]}; end
            2'd1:    begin gi_ovf = (vs1_w32[(j & ~1)*8 + 3 +: 13] != 13'd0);   gi_v = {2'd0, vs1_w32[(j & ~1)*8 +: 3]}; end
            2'd2:    begin gi_ovf = (vs1_w32[31:2] != 30'd0);                   gi_v = {3'd0, vs1_w32[1:0]}; end
            default: begin gi_ovf = (vs1_w64[63:1] != 63'd0);                   gi_v = {4'd0, vs1_w64[0]}; end
          endcase
        end
        if (!active_v) begin
          px_keep_v = 1'b1;
        end else if (gi_ovf || (gi_v >= nelems)) begin
          px_zero_v = 1'b1;
        end else begin
          unique case (r_sew_q)
            2'd0:    px_idx_v = gi_v[3:0];
            2'd1:    px_idx_v = {gi_v[2:0], sub_v[0]};
            2'd2:    px_idx_v = {gi_v[1:0], sub_v[1:0]};
            default: px_idx_v = {gi_v[0],   sub_v[2:0]};
          endcase
        end
      end else begin
        if (elem_v[3:0] == r_vs1_q[3:0]) px_sca_v = 1'b1;
      end

      if (px_keep_v)      perm32_vec_c[j*8 +: 8] = src3_w32[j*8 +: 8];
      else if (px_zero_v) perm32_vec_c[j*8 +: 8] = 8'd0;
      else if (px_sca_v)  perm32_vec_c[j*8 +: 8] = byte_mux8(r_scalar_q, sub_v);
      else                perm32_vec_c[j*8 +: 8] = byte_mux16(op_vs2_q, px_idx_v);
    end
  end

  // =========================================================================
  // 6. Compact 3-Stage Pipelined 4x (17x17 -> 34b) Shared Hard-DSP Multiplier
  //    Shared between Integer Mul/MAC & IEEE-754 FP32/FP16/BF16 24x24 Mantissa!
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

  logic signed [16:0] mul_ma_c [0:3];
  logic signed [16:0] mul_mb_c [0:3];

  always_comb begin : comb_mul_stage1_in
    logic [63:0] w64_a, w64_b;
    logic [31:0] w32_a, w32_b, qa, qb;
    logic        qas, qbs;
    logic [7:0]  a8, b8;
    logic [15:0] a16, b16;

    a8  = 8'd0;  b8  = 8'd0;
    a16 = 16'd0; b16 = 16'd0;
    for (int k = 0; k < 4; k = k + 1) begin
      mul_ma_c[k] = 17'sd0;
      mul_mb_c[k] = 17'sd0;
    end

    unique case (mul_beat_q[1:0])
      2'd0:    begin w32_a = mul_src_a_c[31:0];   w32_b = op_b_c[31:0];   end
      2'd1:    begin w32_a = mul_src_a_c[63:32];  w32_b = op_b_c[63:32];  end
      2'd2:    begin w32_a = mul_src_a_c[95:64];  w32_b = op_b_c[95:64];  end
      default: begin w32_a = mul_src_a_c[127:96]; w32_b = op_b_c[127:96]; end
    endcase

    w64_a = (r_sew_q == 2'd3)
          ? (mul_beat_q[2] ? mul_src_a_c[127:64] : mul_src_a_c[63:0])
          : (mul_beat_q[0] ? mul_src_a_c[127:64] : mul_src_a_c[63:0]);
    w64_b = (r_sew_q == 2'd3)
          ? (mul_beat_q[2] ? op_b_c[127:64] : op_b_c[63:0])
          : (mul_beat_q[0] ? op_b_c[127:64] : op_b_c[63:0]);

    unique case (mul_beat_q[1:0])
      2'd0:    begin qa = w64_a[31:0];  qb = w64_b[31:0];  qas = 1'b0;        qbs = 1'b0;        end
      2'd1:    begin qa = w64_a[31:0];  qb = w64_b[63:32]; qas = 1'b0;        qbs = mul_b_sgn_c; end
      2'd2:    begin qa = w64_a[63:32]; qb = w64_b[31:0];  qas = mul_a_sgn_c; qbs = 1'b0;        end
      default: begin qa = w64_a[63:32]; qb = w64_b[63:32]; qas = mul_a_sgn_c; qbs = mul_b_sgn_c; end
    endcase

    if (vst_q == VST_FP_MUL) begin
      // Reuse ALL 4 17x17 hard-DSP slots for exact 24x24 unsigned FP mantissa multiply (1 cycle!)
      mul_ma_c[0] = $signed({5'd0, fp_ma_q[11:0]});  mul_mb_c[0] = $signed({5'd0, fp_mb_q[11:0]});
      mul_ma_c[1] = $signed({5'd0, fp_ma_q[11:0]});  mul_mb_c[1] = $signed({5'd0, fp_mb_q[23:12]});
      mul_ma_c[2] = $signed({5'd0, fp_ma_q[23:12]}); mul_mb_c[2] = $signed({5'd0, fp_mb_q[11:0]});
      mul_ma_c[3] = $signed({5'd0, fp_ma_q[23:12]}); mul_mb_c[3] = $signed({5'd0, fp_mb_q[23:12]});
    end else unique case (r_sew_q)
      2'd0: begin // 4x i8 lanes per beat (4 beats total)
        for (int k = 0; k < 4; k = k + 1) begin
          a8 = w32_a[k*8 +: 8];
          b8 = w32_b[k*8 +: 8];
          mul_ma_c[k] = $signed({{9{mul_a_sgn_c & a8[7]}}, a8});
          mul_mb_c[k] = $signed({{9{mul_b_sgn_c & b8[7]}}, b8});
        end
      end
      2'd1: begin // 4x i16 lanes per beat (2 beats total)
        for (int k = 0; k < 4; k = k + 1) begin
          a16 = w64_a[k*16 +: 16];
          b16 = w64_b[k*16 +: 16];
          mul_ma_c[k] = $signed({mul_a_sgn_c & a16[15], a16});
          mul_mb_c[k] = $signed({mul_b_sgn_c & b16[15], b16});
        end
      end
      2'd2: begin // 1x full (33x33) i32 lane per beat (4 beats total)
        mul_ma_c[0] = $signed({1'b0, w32_a[15:0]});                     mul_mb_c[0] = $signed({1'b0, w32_b[15:0]});
        mul_ma_c[1] = $signed({1'b0, w32_a[15:0]});                     mul_mb_c[1] = $signed({mul_b_sgn_c & w32_b[31], w32_b[31:16]});
        mul_ma_c[2] = $signed({mul_a_sgn_c & w32_a[31], w32_a[31:16]}); mul_mb_c[2] = $signed({1'b0, w32_b[15:0]});
        mul_ma_c[3] = $signed({mul_a_sgn_c & w32_a[31], w32_a[31:16]}); mul_mb_c[3] = $signed({mul_b_sgn_c & w32_b[31], w32_b[31:16]});
      end
      default: begin // SEW=64: 1x (33x33) quadrant per beat (8 beats total for 2x i64 lanes)
        mul_ma_c[0] = $signed({1'b0, qa[15:0]});              mul_mb_c[0] = $signed({1'b0, qb[15:0]});
        mul_ma_c[1] = $signed({1'b0, qa[15:0]});              mul_mb_c[1] = $signed({qbs & qb[31], qb[31:16]});
        mul_ma_c[2] = $signed({qas & qa[31], qa[31:16]});     mul_mb_c[2] = $signed({1'b0, qb[15:0]});
        mul_ma_c[3] = $signed({qas & qa[31], qa[31:16]});     mul_mb_c[3] = $signed({qbs & qb[31], qb[31:16]});
      end
    endcase
  end

  logic [65:0] mul_u_66_c;
  always_comb begin : comb_mul_stage2_sum
    logic signed [65:0] s_ll, s_lh, s_hl, s_hh, s_lo, s_hi;
    s_ll = $signed({32'd0, mul_pp_q[0]});
    s_lh = $signed({{16{mul_pp_q[1][33]}}, mul_pp_q[1], 16'd0});
    s_hl = $signed({{16{mul_pp_q[2][33]}}, mul_pp_q[2], 16'd0});
    s_hh = $signed({mul_pp_q[3], 32'd0});
    s_lo = s_ll + s_lh;
    s_hi = s_hl + s_hh;
    mul_u_66_c = 66'(s_lo + s_hi);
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
  // 7b. Compact Canonical Single-Lane IEEE-754 FP32 / FP16 / BF16 Engine
  //     (`VEC_FP64_MODE = 0`: FP64 traps cleanly; FP32/FP16/BF16 share ONE
  //      single `fp32_unpack` and the existing 4x DSPs -> ultra-compact LUTs!)
  // =========================================================================
  function automatic logic [3:0] fp_lzc16(input logic [15:0] x);
    logic [7:0] t8;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0] t4;
    /* verilator lint_on UNUSEDSIGNAL */
    logic       h8, h4, h2, h1;
    begin
      h8 = |x[15:8];  t8 = h8 ? x[15:8]  : x[7:0];
      h4 = |t8[7:4];  t4 = h4 ? t8[7:4]  : t8[3:0];
      h2 = |t4[3:2];  h1 = h2 ? t4[3]    : t4[1];
      return {!h8, !h4, !h2, !h1};
    end
  endfunction

  function automatic logic [31:0] fp32_canon_nan(input logic [1:0] fmt);
    unique case (fmt)
      FP_FMT_H:    fp32_canon_nan = 32'h0000_7E00;
      FP_FMT_BF16: fp32_canon_nan = 32'h0000_7FC0;
      default:     fp32_canon_nan = 32'h7FC0_0000;
    endcase
  endfunction

  function automatic logic [31:0] fp32_inf(input logic s, input logic [1:0] fmt);
    unique case (fmt)
      FP_FMT_H:    fp32_inf = {16'd0, s, 5'h1F, 10'd0};
      FP_FMT_BF16: fp32_inf = {16'd0, s, 8'hFF,  7'd0};
      default:     fp32_inf = {s, 8'hFF, 23'd0};
    endcase
  endfunction

  function automatic logic [31:0] fp32_max(input logic s, input logic [1:0] fmt);
    unique case (fmt)
      FP_FMT_H:    fp32_max = {16'd0, s, 5'h1E, 10'h3FF};
      FP_FMT_BF16: fp32_max = {16'd0, s, 8'hFE,  7'h7F};
      default:     fp32_max = {s, 8'hFE, 23'h7F_FFFF};
    endcase
  endfunction

  function automatic logic [31:0] fp32_zero(input logic s, input logic [1:0] fmt);
    unique case (fmt)
      FP_FMT_H,
      FP_FMT_BF16: fp32_zero = {16'd0, s, 15'd0};
      default:     fp32_zero = {s, 31'd0};
    endcase
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [31:0] fp32_with_sign(input logic [31:0] raw,
                                                 input logic        s,
                                                 input logic [1:0]  fmt);
    unique case (fmt)
      FP_FMT_H,
      FP_FMT_BF16: fp32_with_sign = {16'd0, s, raw[14:0]};
      default:     fp32_with_sign = {s, raw[30:0]};
    endcase
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [31:0] fp_lane_extract(input logic [127:0] vec,
                                                  input logic [2:0]   lane,
                                                  input logic [1:0]   fmt);
    if (fmt == FP_FMT_S) begin
      unique case (lane[1:0])
        2'd0:    fp_lane_extract = vec[31:0];
        2'd1:    fp_lane_extract = vec[63:32];
        2'd2:    fp_lane_extract = vec[95:64];
        default: fp_lane_extract = vec[127:96];
      endcase
    end else begin
      unique case (lane)
        3'd0:    fp_lane_extract = {16'd0, vec[15:0]};
        3'd1:    fp_lane_extract = {16'd0, vec[31:16]};
        3'd2:    fp_lane_extract = {16'd0, vec[47:32]};
        3'd3:    fp_lane_extract = {16'd0, vec[63:48]};
        3'd4:    fp_lane_extract = {16'd0, vec[79:64]};
        3'd5:    fp_lane_extract = {16'd0, vec[95:80]};
        3'd6:    fp_lane_extract = {16'd0, vec[111:96]};
        default: fp_lane_extract = {16'd0, vec[127:112]};
      endcase
    end
  endfunction

  function automatic fp32_unp_t fp32_unpack(input logic [31:0] bits,
                                            input logic [1:0]  fmt);
    fp32_unp_t         u;
    logic [7:0]        exp_raw, exp_max;
    logic [22:0]       frac;
    logic              frac_z, nz8_2, nz8_1;
    logic [1:0]        lz_hi;
    logic [6:0]        c8_hi;
    logic [2:0]        c4_hi;
    logic              h4, h2, h1;
    logic [2:0]        lz_lo;
    logic [4:0]        lz;
    logic [22:0]       s8, s4, s2, s1;
    logic signed [9:0] exp_base_s, exp_adj_s;
    begin
      u = '0;
      unique case (fmt)
        FP_FMT_H: begin
          u.sign  = bits[15];
          exp_raw = {3'b000, bits[14:10]};
          exp_max = 8'd31;
          frac    = {bits[9:0], 13'd0};
        end
        FP_FMT_BF16: begin
          u.sign  = bits[15];
          exp_raw = bits[14:7];
          exp_max = 8'd255;
          frac    = {bits[6:0], 16'd0};
        end
        default: begin // FP_FMT_S
          u.sign  = bits[31];
          exp_raw = bits[30:23];
          exp_max = 8'd255;
          frac    = bits[22:0];
        end
      endcase
      frac_z    = (frac == 23'd0);
      u.is_zero = (exp_raw == 8'd0) && frac_z;
      u.is_sub  = (exp_raw == 8'd0) && !frac_z;
      u.is_inf  = (exp_raw == exp_max) && frac_z;
      u.is_nan  = (exp_raw == exp_max) && !frac_z;
      u.is_snan = u.is_nan && !frac[22];

      nz8_2 = |frac[22:15];
      nz8_1 = |frac[14:7];
      if (nz8_2)      begin lz_hi = 2'd0; c8_hi = frac[22:16]; s8 = frac; end
      else if (nz8_1) begin lz_hi = 2'd1; c8_hi = frac[14:8];  s8 = {frac[14:0], 8'd0}; end
      else            begin lz_hi = 2'd2; c8_hi = frac[6:0];   s8 = {frac[6:0], 16'd0}; end

      h4    = |c8_hi[6:3]; c4_hi = h4 ? c8_hi[6:4] : c8_hi[2:0];
      h2    = |c4_hi[2:1]; h1    = h2 ? c4_hi[2]   : c4_hi[0];
      lz_lo = {!h4, !h2, !h1};
      lz    = {lz_hi, lz_lo};

      s4 = lz_lo[2] ? {s8[18:0], 4'd0} : s8;
      s2 = lz_lo[1] ? {s4[20:0], 2'd0} : s4;
      s1 = lz_lo[0] ? {s2[21:0], 1'd0} : s2;

      exp_base_s = u.is_sub ? $signed({5'b11111, ~lz}) : $signed({2'b00, exp_raw});
      exp_adj_s  = (fmt == FP_FMT_H) ? (u.is_sub ? -10'sd14 : -10'sd15)
                                     : (u.is_sub ? -10'sd126 : -10'sd127);

      if (u.is_zero) begin
        u.exp  = 10'sd0;
        u.mant = 24'd0;
      end else begin
        u.exp  = exp_base_s + exp_adj_s;
        u.mant = u.is_sub ? {s1, 1'b0} : {1'b1, frac};
      end
      return u;
    end
  endfunction

  function automatic logic [50:0] fp32_rshift50_sticky(input logic [49:0] x,
                                                       input logic [5:0]  sh,
                                                       input logic        ovf);
    logic [49:0] v5, v4, v3, v2, v1, v0;
    logic        st5, st4, st3, st2, st1, st0;
    begin
      if (ovf) begin
        return {|x, 50'd0};
      end else begin
        v5  = sh[5] ? {32'd0, x[49:32]}  : x;
        st5 = sh[5] & (|x[31:0]);
        v4  = sh[4] ? {16'd0, v5[49:16]} : v5;
        st4 = sh[4] & (|v5[15:0]);
        v3  = sh[3] ? {8'd0,  v4[49:8]}  : v4;
        st3 = sh[3] & (|v4[7:0]);
        v2  = sh[2] ? {4'd0,  v3[49:4]}  : v3;
        st2 = sh[2] & (|v3[3:0]);
        v1  = sh[1] ? {2'd0,  v2[49:2]}  : v2;
        st1 = sh[1] & (|v2[1:0]);
        v0  = sh[0] ? {1'd0,  v1[49:1]}  : v1;
        st0 = sh[0] & v1[0];
        return {(st5 | st4 | st3 | st2 | st1 | st0), v0};
      end
    end
  endfunction

  function automatic logic [27:0] fp32_rshift27_sticky(input logic [26:0] x,
                                                       input logic [4:0]  sh,
                                                       input logic        ovf);
    logic [26:0] v4, v3, v2, v1, v0;
    logic        st4, st3, st2, st1, st0;
    begin
      if (ovf) begin
        return {|x, 27'd0};
      end else begin
        v4  = sh[4] ? {16'd0, x[26:16]} : x;
        st4 = sh[4] & (|x[15:0]);
        v3  = sh[3] ? {8'd0,  v4[26:8]} : v4;
        st3 = sh[3] & (|v4[7:0]);
        v2  = sh[2] ? {4'd0,  v3[26:4]} : v3;
        st2 = sh[2] & (|v3[3:0]);
        v1  = sh[1] ? {2'd0,  v2[26:2]} : v2;
        st1 = sh[1] & (|v2[1:0]);
        v0  = sh[0] ? {1'd0,  v1[26:1]} : v1;
        st0 = sh[0] & v1[0];
        return {(st4 | st3 | st2 | st1 | st0), v0};
      end
    end
  endfunction

  function automatic fp32_res_t fp32_round_pack_p2(input logic              sign,
                                                   input logic signed [9:0] d_emin_s,
                                                   input logic              is_tiny,
                                                   input logic [23:0]       q24,
                                                   input logic              g,
                                                   input logic              rb,
                                                   input logic              sb,
                                                   input logic [1:0]        fmt,
                                                   input logic [2:0]        rm);
    fp32_res_t         r;
    logic [7:0]        exp_max_v;
    logic              inex, inc, hid_post, ovf_m, rm_max;
    logic [11:0]       q_lo_p1;
    logic [12:0]       q_hi_p1;
    logic [24:0]       q_p1, q_rnd;
    logic signed [9:0] exp_e1, exp_e2, exp_out_s;
    begin
      r         = '0;
      exp_max_v = (fmt == FP_FMT_H) ? 8'd31 : 8'd255;
      q_lo_p1   = q24[11:0] + 12'd1;
      q_hi_p1   = {1'b0, q24[23:12]} + 13'd1;
      q_p1      = {((&q24[11:0]) ? q_hi_p1 : {1'b0, q24[23:12]}), q_lo_p1};
      exp_e1    = d_emin_s + 10'sd1;
      exp_e2    = d_emin_s + 10'sd2;
      inex      = g | rb | sb;
      unique case (rm)
        FP_RM_RNE: inc = g & (rb | sb | q24[0]);
        FP_RM_RTZ: inc = 1'b0;
        FP_RM_RDN: inc = sign & inex;
        FP_RM_RUP: inc = (~sign) & inex;
        FP_RM_RMM: inc = g;
        default:   inc = g & (rb | sb | q24[0]);
      endcase
      q_rnd  = inc ? q_p1 : {1'b0, q24};
      rm_max = (rm == FP_RM_RTZ) ||
               ((rm == FP_RM_RUP) && sign) ||
               ((rm == FP_RM_RDN) && !sign);
      unique case (fmt)
        FP_FMT_H:    begin hid_post = q_rnd[10]; ovf_m = q_rnd[11]; end
        FP_FMT_BF16: begin hid_post = q_rnd[7];  ovf_m = q_rnd[8];  end
        default:     begin hid_post = q_rnd[23]; ovf_m = q_rnd[24]; end
      endcase
      if (is_tiny) begin
        if (hid_post) begin
          r.flags = {4'b0000, inex};
          unique case (fmt)
            FP_FMT_H:    r.bits = {16'd0, sign, 5'd1, 10'd0};
            FP_FMT_BF16: r.bits = {16'd0, sign, 8'd1,  7'd0};
            default:     r.bits = {sign, 8'd1, 23'd0};
          endcase
        end else begin
          r.flags = {3'b000, inex, inex};
          unique case (fmt)
            FP_FMT_H:    r.bits = {16'd0, sign, 5'd0, q_rnd[9:0]};
            FP_FMT_BF16: r.bits = {16'd0, sign, 8'd0, q_rnd[6:0]};
            default:     r.bits = {sign, 8'd0, q_rnd[22:0]};
          endcase
        end
      end else begin
        exp_out_s = ovf_m ? exp_e2 : exp_e1;
        if (exp_out_s >= $signed({2'b00, exp_max_v})) begin
          r.flags = 5'b00101; // OF | NX
          r.bits  = rm_max ? fp32_max(sign, fmt) : fp32_inf(sign, fmt);
        end else begin
          r.flags = {4'b0000, inex};
          unique case (fmt)
            FP_FMT_H:    r.bits = {16'd0, sign, exp_out_s[4:0], (ovf_m ? q_rnd[10:1] : q_rnd[9:0])};
            FP_FMT_BF16: r.bits = {16'd0, sign, exp_out_s[7:0], (ovf_m ? q_rnd[7:1]  : q_rnd[6:0])};
            default:     r.bits = {sign, exp_out_s[7:0], (ovf_m ? q_rnd[23:1] : q_rnd[22:0])};
          endcase
        end
      end
      return r;
    end
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic fp32_res_t fp32_hot_fast_op(input fp32_unp_t  ua,
                                                 input fp32_unp_t  ub,
                                                 input logic [31:0] raw_a,
                                                 input logic [31:0] raw_b,
                                                 input logic [5:0]  op,
                                                 input logic [1:0]  fmt);
    fp32_res_t   r;
    logic [30:0] ma, mb;
    logic [31:0] diff_m, mm_bits;
    logic        both_zero, mag_lt, mag_eq, eq, lt, is_min, is_sgnj, is_mm, s_new, cmp_v, any_nan, any_snan;
    begin
      r         = '0;
      ma        = (fmt == FP_FMT_S) ? raw_a[30:0] : {16'd0, raw_a[14:0]};
      mb        = (fmt == FP_FMT_S) ? raw_b[30:0] : {16'd0, raw_b[14:0]};
      diff_m    = {1'b0, ma} - {1'b0, mb};
      mag_lt    = diff_m[31];
      mag_eq    = (diff_m[30:0] == 31'd0);
      both_zero = ua.is_zero && ub.is_zero;
      eq        = both_zero || ((ua.sign == ub.sign) && mag_eq);
      lt        = !both_zero &&
                  ((ua.sign != ub.sign) ? ua.sign : (ua.sign ? (!mag_lt && !mag_eq) : mag_lt));
      any_nan   = ua.is_nan | ub.is_nan;
      any_snan  = ua.is_snan | ub.is_snan;

      is_sgnj = (op == VFOP_SGNJ) || (op == VFOP_SGNJN) || (op == VFOP_SGNJX);
      is_mm   = (op == VFOP_MIN)  || (op == VFOP_MAX);
      is_min  = (op == VFOP_MIN);

      s_new = (op == VFOP_SGNJN) ? (~ub.sign) : ((op == VFOP_SGNJX) ? (ua.sign ^ ub.sign) : ub.sign);

      if (ua.is_nan && ub.is_nan) mm_bits = fp32_canon_nan(fmt);
      else if (ua.is_nan)         mm_bits = raw_b;
      else if (ub.is_nan)         mm_bits = raw_a;
      else if (both_zero)         mm_bits = fp32_zero(is_min ? (ua.sign | ub.sign) : (ua.sign & ub.sign), fmt);
      else                        mm_bits = (is_min ^ lt) ? raw_b : raw_a;

      unique case (op)
        VFOP_MFEQ: cmp_v = (!any_nan) && eq;
        VFOP_MFNE: cmp_v = any_nan || (!eq);
        VFOP_MFLT: cmp_v = (!any_nan) && lt;
        VFOP_MFLE: cmp_v = (!any_nan) && (lt || eq);
        VFOP_MFGT: cmp_v = (!any_nan) && (!lt) && (!eq);
        default:   cmp_v = (!any_nan) && (!lt); // VFOP_MFGE
      endcase

      if (is_sgnj) begin
        r.bits  = fp32_with_sign(raw_a, s_new, fmt);
        r.flags = 5'd0;
      end else if (is_mm) begin
        r.bits  = mm_bits;
        r.flags = {any_snan, 4'b0000};
      end else begin
        r.bits  = {31'd0, cmp_v};
        r.flags = {(((op == VFOP_MFEQ) || (op == VFOP_MFNE)) ? any_snan : any_nan), 4'b0000};
      end
      return r;
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- Combinational Stages of the Single-Lane IEEE-754 FP Pipeline ----
  wire [2:0] fp_last_lane_c = (r_fp_fmt_q == FP_FMT_S) ? 3'd3 : 3'd7;
  wire       fp_lane_act_c  = r_is_packed128_q ||
                              (({5'd0, fp_lane_q} >= {1'b0, r_vstart_q}) &&
                               ({5'd0, fp_lane_q} < r_vl_q) &&
                               (!r_mask_en_q || v0_shadow_q[{4'd0, fp_lane_q}]));

  // ---- Single Shared `fp32_unpack` + Operand Routing (3x Smaller LUTs!) ----
  logic [31:0] fp_raw_a_c, fp_raw_b_c, fp_raw_c_c;
  logic        fp_is_addsub_c, fp_is_mul_c, fp_neg_p_c, fp_neg_c_c;
  logic [31:0] fp_unp_in_c;
  fp32_unp_t   fp_unp_out_c;

  always_comb begin : comb_fp_route_and_unp
    logic [31:0] raw_vs2, raw_vs1, raw_vd;
    raw_vs2 = fp_lane_extract(op_vs2_q, fp_lane_q, r_fp_fmt_q);
    raw_vs1 = (r_form_q == 2'd1)
            ? ((r_fp_fmt_q == FP_FMT_S) ? r_scalar_q[31:0] : {16'd0, r_scalar_q[15:0]})
            : fp_lane_extract(op_vs1_q, fp_lane_q, r_fp_fmt_q);
    raw_vd  = fp_lane_extract(op_src3_q, fp_lane_q, r_fp_fmt_q);

    fp_raw_a_c     = raw_vs2;
    fp_raw_b_c     = raw_vs1;
    fp_raw_c_c     = raw_vd;
    fp_is_addsub_c = 1'b0;
    fp_is_mul_c    = 1'b0;
    fp_neg_p_c     = 1'b0;
    fp_neg_c_c     = 1'b0;

    unique case (r_op_q)
      VFOP_ADD:   begin fp_raw_a_c = raw_vs2; fp_raw_c_c = raw_vs1; fp_is_addsub_c = 1'b1; end
      VFOP_SUB:   begin fp_raw_a_c = raw_vs2; fp_raw_c_c = raw_vs1; fp_is_addsub_c = 1'b1; fp_neg_c_c = 1'b1; end
      VFOP_RSUB:  begin fp_raw_a_c = raw_vs1; fp_raw_c_c = raw_vs2; fp_is_addsub_c = 1'b1; fp_neg_c_c = 1'b1; end
      VFOP_MUL:   begin fp_raw_a_c = raw_vs2; fp_raw_b_c = raw_vs1; fp_is_mul_c    = 1'b1; end
      VFOP_MACC:  begin fp_raw_a_c = raw_vs1; fp_raw_b_c = raw_vs2; fp_raw_c_c = raw_vd; end
      VFOP_NMACC: begin fp_raw_a_c = raw_vs1; fp_raw_b_c = raw_vs2; fp_raw_c_c = raw_vd; fp_neg_p_c = 1'b1; fp_neg_c_c = 1'b1; end
      VFOP_MSAC:  begin fp_raw_a_c = raw_vs1; fp_raw_b_c = raw_vs2; fp_raw_c_c = raw_vd; fp_neg_c_c = 1'b1; end
      VFOP_NMSAC: begin fp_raw_a_c = raw_vs1; fp_raw_b_c = raw_vs2; fp_raw_c_c = raw_vd; fp_neg_p_c = 1'b1; end
      VFOP_MADD:  begin fp_raw_a_c = raw_vs1; fp_raw_b_c = raw_vd;  fp_raw_c_c = raw_vs2; end
      VFOP_NMADD: begin fp_raw_a_c = raw_vs1; fp_raw_b_c = raw_vd;  fp_raw_c_c = raw_vs2; fp_neg_p_c = 1'b1; fp_neg_c_c = 1'b1; end
      VFOP_MSUB:  begin fp_raw_a_c = raw_vs1; fp_raw_b_c = raw_vd;  fp_raw_c_c = raw_vs2; fp_neg_c_c = 1'b1; end
      VFOP_NMSUB: begin fp_raw_a_c = raw_vs1; fp_raw_b_c = raw_vd;  fp_raw_c_c = raw_vs2; fp_neg_p_c = 1'b1; end
      default:    begin fp_raw_a_c = raw_vs2; fp_raw_b_c = raw_vs1; fp_raw_c_c = raw_vd; end
    endcase

    unique case (vst_q)
      VST_FP_UNP_A: fp_unp_in_c = fp_raw_a_c;
      VST_FP_UNP_B: fp_unp_in_c = fp_raw_b_q;
      default:      fp_unp_in_c = fp_raw_c_q;
    endcase
    fp_unp_out_c = fp32_unpack(fp_unp_in_c, r_fp_fmt_q);
  end

  logic              fp_p1_fast_c, fp_p1_sp_c, fp_p1_psgn_c, fp_p1_csgn_c, fp_p1_czero_c;
  logic [31:0]       fp_p1_bits_c;
  logic [4:0]        fp_p1_flags_c;
  logic [23:0]       fp_p1_ma_c, fp_p1_mb_c, fp_p1_mc_c;
  logic signed [9:0] fp_p1_ep_c, fp_p1_ec_c;

  always_comb begin : comb_fp_prep
    logic [31:0] sp_bits_v;
    logic        p_sgn, c_sgn, z_sgn, sp_sgn, sp_nv;
    logic [2:0]  sp_kind;
    /* verilator lint_off UNUSEDSIGNAL */
    fp32_unp_t   uc_v;
    /* verilator lint_on UNUSEDSIGNAL */
    fp32_res_t   fast_v;

    if (fp_is_mul_c) begin
      uc_v         = '0;
      uc_v.is_zero = 1'b1;
    end else begin
      uc_v = fp_unp_out_c;
    end

    fast_v = fp32_hot_fast_op(fp_ua_q, fp_ub_q, fp_raw_a_q, fp_raw_b_q, r_op_q, r_fp_fmt_q);

    p_sgn = fp_ua_q.sign ^ fp_ub_q.sign ^ fp_neg_p_c;
    c_sgn = fp_is_mul_c ? p_sgn : (uc_v.sign ^ fp_neg_c_c);
    z_sgn = (p_sgn == c_sgn) ? p_sgn : (r_frm_q == FP_RM_RDN);

    fp_p1_fast_c  = is_fp_fast_op(r_op_q);
    fp_p1_sp_c    = 1'b0;
    sp_nv         = 1'b0;
    sp_kind       = 3'd0;
    sp_sgn        = 1'b0;

    if (!fp_p1_fast_c) begin
      if ((fp_ua_q.is_inf && fp_ub_q.is_zero) || (fp_ua_q.is_zero && fp_ub_q.is_inf)) begin
        fp_p1_sp_c = 1'b1; sp_nv = 1'b1; sp_kind = 3'd0;
      end else if (fp_ua_q.is_nan || fp_ub_q.is_nan || (!fp_is_mul_c && uc_v.is_nan)) begin
        fp_p1_sp_c = 1'b1; sp_nv = fp_ua_q.is_snan | fp_ub_q.is_snan | (!fp_is_mul_c && uc_v.is_snan); sp_kind = 3'd0;
      end else if (fp_ua_q.is_inf || fp_ub_q.is_inf) begin
        fp_p1_sp_c = 1'b1;
        if (!fp_is_mul_c && uc_v.is_inf && (c_sgn != p_sgn)) begin
          sp_nv = 1'b1; sp_kind = 3'd0;
        end else begin
          sp_kind = 3'd1; sp_sgn = p_sgn;
        end
      end else if (!fp_is_mul_c && uc_v.is_inf) begin
        fp_p1_sp_c = 1'b1; sp_kind = 3'd1; sp_sgn = c_sgn;
      end else if (fp_ua_q.is_zero || fp_ub_q.is_zero) begin
        fp_p1_sp_c = 1'b1;
        if (fp_is_mul_c || uc_v.is_zero) begin sp_kind = 3'd2; sp_sgn = z_sgn; end
        else                             begin sp_kind = 3'd3; sp_sgn = c_sgn; end
      end else if (fp_is_addsub_c && uc_v.is_zero) begin
        fp_p1_sp_c = 1'b1; sp_kind = 3'd4; sp_sgn = fp_ua_q.sign;
      end
    end

    unique case (sp_kind)
      3'd0:    sp_bits_v = fp32_canon_nan(r_fp_fmt_q);
      3'd1:    sp_bits_v = fp32_inf(sp_sgn, r_fp_fmt_q);
      3'd2:    sp_bits_v = fp32_zero(sp_sgn, r_fp_fmt_q);
      3'd3:    sp_bits_v = fp32_with_sign(fp_raw_c_q, sp_sgn, r_fp_fmt_q);
      default: sp_bits_v = fp_raw_a_q;
    endcase

    fp_p1_bits_c  = fp_p1_fast_c ? fast_v.bits  : sp_bits_v;
    fp_p1_flags_c = fp_p1_fast_c ? fast_v.flags : {sp_nv, 4'b0000};
    fp_p1_ma_c    = fp_ua_q.mant;
    fp_p1_mb_c    = fp_ub_q.mant;
    fp_p1_mc_c    = uc_v.mant;
    fp_p1_ep_c    = fp_ua_q.exp + fp_ub_q.exp;
    fp_p1_ec_c    = uc_v.exp;
    fp_p1_psgn_c  = p_sgn;
    fp_p1_csgn_c  = c_sgn;
    fp_p1_czero_c = fp_is_mul_c || uc_v.is_zero;
  end

  // Stage ALIGN1: Combine 4x 12x12 DSP partial products -> 48b + alignment controls
  logic [47:0]       fp_f3_pa_c;
  logic              fp_f3_ptop_c, fp_f3_eq_c, fp_f3_shovf_c;
  logic [5:0]        fp_f3_sh_c;
  logic signed [9:0] fp_f3_ts_c;

  always_comb begin : comb_fp_align1
    logic [24:0]       mid25_v;
    logic [47:0]       pa_v;
    logic signed [9:0] ep0, ep1, d0, d1, abs0, abs1, ts0, ts1;
    logic              ptop0, ptop1, eq0, eq1, shovf0, shovf1;
    logic [5:0]        sh0, sh1;

    mid25_v = {1'b0, mul_pp_q[1][23:0]} + {1'b0, mul_pp_q[2][23:0]};
    pa_v    = {24'd0, mul_pp_q[0][23:0]} + {11'd0, mid25_v, 12'd0} + {mul_pp_q[3][23:0], 24'd0};

    ep0    = fp_ep_q;
    ep1    = ep0 + 10'sd1;
    d0     = fp_ediff0_q;
    d1     = d0 + 10'sd1;
    ptop0  = fp_czero_q || !d0[9];
    ts0    = ptop0 ? ep0 : fp_ec_q;
    eq0    = !fp_czero_q && (d0 == 10'sd0);
    abs0   = fp_czero_q ? 10'sd0 : (d0[9] ? (-d0) : d0);
    shovf0 = !fp_czero_q && (abs0 >= 10'sd50);
    sh0    = abs0[5:0];

    ptop1  = fp_czero_q || !d1[9];
    ts1    = ptop1 ? ep1 : fp_ec_q;
    eq1    = !fp_czero_q && (d1 == 10'sd0);
    abs1   = fp_czero_q ? 10'sd0 : (d1[9] ? (~d0) : d1);
    shovf1 = !fp_czero_q && (abs1 >= 10'sd50);
    sh1    = abs1[5:0];

    fp_f3_pa_c    = pa_v[47] ? pa_v : {pa_v[46:0], 1'b0};
    fp_f3_ptop_c  = pa_v[47] ? ptop1  : ptop0;
    fp_f3_ts_c    = pa_v[47] ? ts1    : ts0;
    fp_f3_eq_c    = pa_v[47] ? eq1    : eq0;
    fp_f3_shovf_c = pa_v[47] ? shovf1 : shovf0;
    fp_f3_sh_c    = fp_f3_shovf_c ? 6'd0 : (pa_v[47] ? sh1 : sh0);
  end

  // Stage ALIGN2: 50-bit sticky right-shift + 51-bit signed magnitude add/sub
  logic [50:0] fp_f4_sum_c;
  logic        fp_f4_st_c, fp_f4_sign_c, fp_f4_eff_sub_c;

  always_comb begin : comb_fp_align2
    logic [49:0] pa_top, c_top, big_op, sml_in, sml_sh, sml_eff, op_b;
    logic [50:0] sh_res, sum_raw, sum51;
    logic        swap_eq, swap_ab, eff_sub, st_v, cin_v;

    pa_top  = {fp_f3_pa_q, 2'b00};
    c_top   = {fp_mc_q, 26'd0};
    swap_eq = (pa_top[49:26] < fp_mc_q);
    swap_ab = fp_f3_eq_q ? swap_eq : !fp_f3_ptop_q;
    sml_in  = fp_f3_ptop_q ? c_top : pa_top;
    sh_res  = fp32_rshift50_sticky(sml_in, fp_f3_sh_q, fp_f3_shovf_q);
    st_v    = fp_f3_eq_q ? 1'b0 : sh_res[50];
    sml_sh  = sh_res[49:0];
    big_op  = swap_ab ? c_top : pa_top;
    sml_eff = fp_f3_eq_q ? (swap_eq ? pa_top : c_top) : sml_sh;
    eff_sub = !fp_czero_q && (fp_psgn_q ^ fp_csgn_q);
    op_b    = eff_sub ? (~sml_eff) : sml_eff;
    cin_v   = eff_sub & (~st_v);
    sum_raw = {1'b0, big_op} + {1'b0, op_b} + {50'd0, cin_v};
    sum51   = eff_sub ? {1'b0, sum_raw[49:0]} : sum_raw;

    fp_f4_sum_c     = sum51;
    fp_f4_st_c      = st_v;
    fp_f4_sign_c    = swap_ab ? fp_csgn_q : fp_psgn_q;
    fp_f4_eff_sub_c = eff_sub;
  end

  // Stage NORM: 51-bit 4x-lzc16 + top-27b left-shift + sticky + denorm shift ctrl
  logic [26:0]       fp_f5_sig27_c;
  logic [4:0]        fp_f5_sh_use_c;
  logic signed [9:0] fp_f5_d_emin_c;
  logic              fp_f5_st_c, fp_f5_is_tiny_c, fp_f5_sh_ovf_c, fp_f5_exact_zero_c;

  always_comb begin : comb_fp_norm
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [9:0] sh_use_s;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [3:0]        nz16, lz_c3, lz_c2, lz_c1, lz_c0, lzc_lo;
    logic [1:0]        lzc_hi;
    logic [50:0]       v_sh;
    logic [41:0]       w0;
    logic [33:0]       w8;
    logic [29:0]       w4;
    logic [27:0]       w2;
    logic [26:0]       w1;
    logic [14:0]       st_m;
    logic signed [9:0] exp_fin_s, emin_s, norm_sh_s, d_emin_s, sh_tiny_s;

    nz16[3] = |fp_f4_sum_q[50:35];
    nz16[2] = |fp_f4_sum_q[34:19];
    nz16[1] = |fp_f4_sum_q[18:3];
    nz16[0] = |fp_f4_sum_q[2:0];

    lz_c3 = fp_lzc16(fp_f4_sum_q[50:35]);
    lz_c2 = fp_lzc16(fp_f4_sum_q[34:19]);
    lz_c1 = fp_lzc16(fp_f4_sum_q[18:3]);
    lz_c0 = fp_lzc16({fp_f4_sum_q[2:0], 13'd0});

    if (nz16[3])      begin lzc_hi = 2'd0; lzc_lo = lz_c3; v_sh = fp_f4_sum_q;                end
    else if (nz16[2]) begin lzc_hi = 2'd1; lzc_lo = lz_c2; v_sh = {fp_f4_sum_q[34:0], 16'd0}; end
    else if (nz16[1]) begin lzc_hi = 2'd2; lzc_lo = lz_c1; v_sh = {fp_f4_sum_q[18:0], 32'd0}; end
    else              begin lzc_hi = 2'd3; lzc_lo = lz_c0; v_sh = {fp_f4_sum_q[2:0],  48'd0}; end

    w0 = v_sh[50:9];
    w8 = lzc_lo[3] ? w0[33:0] : w0[41:8];
    w4 = lzc_lo[2] ? w8[29:0] : w8[33:4];
    w2 = lzc_lo[1] ? w4[27:0] : w4[29:2];
    w1 = lzc_lo[0] ? w2[26:0] : w2[27:1];
    for (int j = 0; j < 15; j = j + 1) begin
      st_m[j] = v_sh[9 + j] & (lzc_lo <= 4'(14 - j));
    end

    unique case (r_fp_fmt_q)
      FP_FMT_H:    begin emin_s = -10'sd14;  norm_sh_s = 10'sd14; end
      FP_FMT_BF16: begin emin_s = -10'sd126; norm_sh_s = 10'sd17; end
      default:     begin emin_s = -10'sd126; norm_sh_s = 10'sd1;  end
    endcase

    exp_fin_s          = (fp_f4_ts_q + 10'sd1) - $signed({4'd0, lzc_hi, lzc_lo});
    d_emin_s           = exp_fin_s - emin_s;
    fp_f5_exact_zero_c = !(|nz16) && !fp_f4_st_q;
    fp_f5_is_tiny_c    = d_emin_s[9];
    sh_tiny_s          = (emin_s - exp_fin_s) + norm_sh_s;
    sh_use_s           = fp_f5_is_tiny_c ? sh_tiny_s : norm_sh_s;
    fp_f5_sh_ovf_c     = fp_f5_is_tiny_c && (sh_tiny_s >= 10'sd27);
    fp_f5_sh_use_c     = sh_use_s[4:0];
    fp_f5_d_emin_c     = d_emin_s;
    fp_f5_sig27_c      = w1;
    fp_f5_st_c         = fp_f4_st_q | (|v_sh[8:0]) | (|st_m);
  end

  // Stage PACK: 27-bit denorm right-shift + canonical IEEE-754 RNE/RTZ/RDN/RUP/RMM pack
  logic [31:0] fp_f6_bits_c;
  logic [4:0]  fp_f6_flags_c;

  always_comb begin : comb_fp_pack
    /* verilator lint_off UNUSEDSIGNAL */
    logic [27:0] sh_raw;
    /* verilator lint_on UNUSEDSIGNAL */
    fp32_res_t   rnd_v;
    logic        z_sgn;

    sh_raw = fp32_rshift27_sticky(fp_f5_sig27_q, fp_f5_sh_use_q, fp_f5_sh_ovf_q);
    rnd_v  = fp32_round_pack_p2(fp_f5_sign_q, fp_f5_d_emin_q, fp_f5_is_tiny_q,
                                sh_raw[25:2], sh_raw[1], sh_raw[0],
                                (fp_f5_st_q | sh_raw[27]), r_fp_fmt_q, r_frm_q);
    z_sgn  = fp_f5_eff_sub_q ? (r_frm_q == FP_RM_RDN) : fp_f5_sign_q;

    if (fp_f5_exact_zero_q) begin
      fp_f6_bits_c  = fp32_zero(z_sgn, r_fp_fmt_q);
      fp_f6_flags_c = 5'd0;
    end else begin
      fp_f6_bits_c  = rnd_v.bits;
      fp_f6_flags_c = rnd_v.flags;
    end
  end

  // =========================================================================
  // 8. RVV Mask / Tail / vstart Merge Combinational Helper (VST_MERGE)
  //    NOTE: For `VOP_MERGE`, `v0` is a source selector ONLY (NOT write-enable
  //    gating!), so ALL active body elements (`vstart <= i < vl`) write!
  // =========================================================================
  logic [127:0] merged_vec_c;
  wire          elem_mask_gate_c = r_mask_en_q && (r_is_fp_q || (r_op_q != VOP_MERGE));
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

  wire req_fp_illegal_c = req_is_fp_i &&
                          ((req_fp_fmt_i == FP_FMT_D) || (req_vsew_i == 3'd0) ||
                           (req_vsew_i > 3'd3) || (req_frm_i >= 3'd5) ||
                           !is_fp_supported_op(req_op_i));

  function automatic vst_t next_exec_state(
      input logic       is_fp,
      input logic [2:0] aux_cls,
      input logic [5:0] op
  );
    if (is_fp)
      next_exec_state = VST_FP_UNP_A;
    else if ((aux_cls == 3'd3) || (aux_cls == 3'd4) || (aux_cls == 3'd5) || (aux_cls == 3'd7))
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

  function automatic logic [2:0] mul_beats_for_sew(input logic [1:0] sew);
    unique case (sew)
      2'd0:    mul_beats_for_sew = 3'd3; // 4x i8/beat  -> 4 beats
      2'd1:    mul_beats_for_sew = 3'd1; // 4x i16/beat -> 2 beats
      2'd2:    mul_beats_for_sew = 3'd3; // 1x i32/beat -> 4 beats
      default: mul_beats_for_sew = 3'd7; // 1x quad/beat -> 8 beats (2x i64)
    endcase
  endfunction

  always_comb begin : comb_int_vrf_ctrl
    int_vrf_re_c    = 1'b0;
    int_vrf_raddr_c = 5'd0;
    int_vrf_we_c    = 1'b0;
    int_vrf_waddr_c = r_vd_q;
    int_vrf_wdata_c = wb_vec_q;

    unique case (vst_q)
      VST_IDLE: begin
        if (req_valid_i && !req_fp_illegal_c && (req_vsew_i <= 3'd3)) begin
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
      r_is_fp_q        <= 1'b0;
      r_fp_fmt_q       <= FP_FMT_S;
      r_frm_q          <= FP_RM_RNE;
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
      ex_beat_q        <= 2'd0;
      wb_vec_q         <= 128'd0;
      wb_vec_en_q      <= 1'b0;
      wb_scalar_q      <= 64'd0;
      wb_has_scalar_q  <= 1'b0;
      wb_illegal_q     <= 1'b0;
      wb_fp64_trap_q   <= 1'b0;
      wb_fflags_q      <= 5'd0;
      fp_lane_q        <= 3'd0;
      fp_ua_q          <= '0;
      fp_ub_q          <= '0;
      fp_raw_a_q       <= 32'd0;
      fp_raw_b_q       <= 32'd0;
      fp_raw_c_q       <= 32'd0;
      fp_ma_q          <= 24'd0;
      fp_mb_q          <= 24'd0;
      fp_mc_q          <= 24'd0;
      fp_ep_q          <= 10'sd0;
      fp_ec_q          <= 10'sd0;
      fp_ediff0_q      <= 10'sd0;
      fp_psgn_q        <= 1'b0;
      fp_csgn_q        <= 1'b0;
      fp_czero_q       <= 1'b0;
      fp_f3_pa_q       <= 48'd0;
      fp_f3_ptop_q     <= 1'b0;
      fp_f3_eq_q       <= 1'b0;
      fp_f3_shovf_q    <= 1'b0;
      fp_f3_sh_q       <= 6'd0;
      fp_f3_ts_q       <= 10'sd0;
      fp_f4_sum_q      <= 51'd0;
      fp_f4_ts_q       <= 10'sd0;
      fp_f4_st_q       <= 1'b0;
      fp_f4_sign_q     <= 1'b0;
      fp_f4_eff_sub_q  <= 1'b0;
      fp_f5_sig27_q    <= 27'd0;
      fp_f5_sh_use_q   <= 5'd0;
      fp_f5_d_emin_q   <= 10'sd0;
      fp_f5_st_q       <= 1'b0;
      fp_f5_is_tiny_q  <= 1'b0;
      fp_f5_sh_ovf_q   <= 1'b0;
      fp_f5_sign_q     <= 1'b0;
      fp_f5_eff_sub_q  <= 1'b0;
      fp_f5_exact_zero_q <= 1'b0;
      red_p0_q         <= 64'd0;
      red_p1_q         <= 64'd0;
      red_p2_q         <= 64'd0;
      red_p3_q         <= 64'd0;
      mul_beat_q       <= 3'd0;
      mul_last_q       <= 3'd0;
      mul_v2_q         <= 1'b0;
      mul_beat2_q      <= 3'd0;
      mul_v3_q         <= 1'b0;
      mul_beat3_q      <= 3'd0;
      mul_u_66_q       <= 66'd0;
      mul_q64_acc_q    <= 128'd0;
      mul_acc_q        <= 128'd0;
      for (int k = 0; k < 4; k = k + 1) begin
        mul_pp_q[k]  <= 34'sd0;
        mul_pp2_q[k] <= 32'd0;
      end
    end else begin
      // Shared single 4x (17x17 -> 34b) hard-DSP array for BOTH integer MUL/MAC & FP 24x24 mantissa!
      if ((vst_q == VST_EX_MUL1) || (vst_q == VST_FP_MUL)) begin
        for (int k = 0; k < 4; k = k + 1) begin
          mul_pp_q[k] <= mul_ma_c[k] * mul_mb_c[k];
        end
      end

      unique case (vst_q)
        VST_IDLE: begin
          if (req_valid_i) begin
            r_aux_class_q    <= req_aux_class_i;
            r_aux_sub_q      <= req_aux_sub_i;
            r_is_fp_q        <= req_is_fp_i;
            r_fp_fmt_q       <= req_fp_fmt_i;
            r_frm_q          <= req_frm_i;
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
            mul_beat_q       <= 3'd0;
            mul_last_q       <= mul_beats_for_sew(req_vsew_i[1:0]);
            mul_v2_q         <= 1'b0;
            mul_v3_q         <= 1'b0;
            mul_q64_acc_q    <= 128'd0;
            mul_acc_q        <= 128'd0;
            wb_fflags_q      <= 5'd0;
            fp_lane_q        <= 3'd0;
            ex_beat_q        <= 2'd0;
            if (req_is_fp_i) begin
              raw_is_mask_q <= is_fp_cmp_op(req_op_i);
              raw_has_sca_q <= 1'b0;
              raw_sca_q     <= 64'd0;
              raw_wr_vec_q  <= 1'b1;
            end
            if (req_fp_illegal_c || (req_vsew_i > 3'd3)) begin
              wb_vec_en_q     <= 1'b0;
              wb_has_scalar_q <= 1'b0;
              wb_illegal_q    <= 1'b1;
              wb_fp64_trap_q  <= req_is_fp_i && (req_fp_fmt_i == FP_FMT_D);
              vst_q           <= VST_WB;
            end else if (!req_is_fp_i && (req_aux_class_i == 3'd1) &&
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
            vst_q     <= next_exec_state(r_is_fp_q, r_aux_class_q, r_op_q);
          end
        end

        VST_RD_VS1: begin
          op_vs1_q <= vrf_rdata_q;
          if (r_need_src3_q) begin
            vst_q <= VST_RD_SRC3;
          end else begin
            op_src3_q <= 128'd0;
            vst_q     <= next_exec_state(r_is_fp_q, r_aux_class_q, r_op_q);
          end
        end

        VST_RD_SRC3: begin
          op_src3_q <= vrf_rdata_q;
          vst_q     <= next_exec_state(r_is_fp_q, r_aux_class_q, r_op_q);
        end

        VST_EX_ALU: begin
          if (!ex_beat_q[0]) begin
            raw_vec_q[63:0] <= alu64_vec_c;
            raw_mask_q      <= {8'd0, alu64_mask_c};
            raw_is_mask_q   <= alu_is_mask_c;
            raw_has_sca_q   <= alu_has_sca_c;
            raw_sca_q       <= {56'd0, alu64_bm_c};
            raw_wr_vec_q    <= !alu_has_sca_c;
            ex_beat_q       <= 2'd1;
          end else begin
            logic [15:0] full_mask_v, full_bm_v;
            full_mask_v = raw_mask_q;
            full_bm_v   = raw_sca_q[15:0];
            unique case (r_sew_q)
              2'd0:    begin full_mask_v[15:8] = alu64_mask_c;      full_bm_v[15:8] = alu64_bm_c;      end
              2'd1:    begin full_mask_v[7:4]  = alu64_mask_c[3:0]; full_bm_v[7:4]  = alu64_bm_c[3:0]; end
              2'd2:    begin full_mask_v[3:2]  = alu64_mask_c[1:0]; full_bm_v[3:2]  = alu64_bm_c[1:0]; end
              default: begin full_mask_v[1]    = alu64_mask_c[0];   full_bm_v[1]    = alu64_bm_c[0];   end
            endcase
            raw_vec_q[127:64] <= alu64_vec_c;
            raw_mask_q        <= full_mask_v;
            if (alu_has_sca_c) begin
              raw_sca_q <= {48'd0, full_bm_v};
              raw_vec_q <= {112'd0, full_bm_v};
            end
            ex_beat_q <= 2'd0;
            vst_q     <= VST_MERGE;
          end
        end

        VST_EX_SHIFT: begin
          if (!ex_beat_q[0]) begin
            raw_vec_q[63:0] <= sh64_vec_c;
            raw_mask_q      <= 16'd0;
            raw_is_mask_q   <= 1'b0;
            raw_has_sca_q   <= 1'b0;
            raw_sca_q       <= 64'd0;
            raw_wr_vec_q    <= 1'b1;
            ex_beat_q       <= 2'd1;
          end else begin
            raw_vec_q[127:64] <= sh64_vec_c;
            ex_beat_q         <= 2'd0;
            vst_q             <= VST_MERGE;
          end
        end

        VST_EX_PERM: begin
          unique case (ex_beat_q)
            2'd0:    wb_vec_q[31:0]   <= perm32_vec_c;
            2'd1:    wb_vec_q[63:32]  <= perm32_vec_c;
            2'd2:    wb_vec_q[95:64]  <= perm32_vec_c;
            default: wb_vec_q[127:96] <= perm32_vec_c;
          endcase
          if (ex_beat_q == 2'd3) begin
            wb_vec_en_q     <= 1'b1;
            wb_scalar_q     <= 64'd0;
            wb_has_scalar_q <= 1'b0;
            wb_illegal_q    <= 1'b0;
            wb_fp64_trap_q  <= 1'b0;
            ex_beat_q       <= 2'd0;
            vst_q           <= VST_WB;
          end else begin
            ex_beat_q <= ex_beat_q + 2'd1;
          end
        end

        VST_EX_MUL1, VST_EX_MUL2, VST_EX_MUL3: begin
          // Stage M1: 4x (17x17 -> 34b) shared hard-DSP partial products (captured above)
          if (vst_q == VST_EX_MUL1) begin
            mul_v2_q    <= 1'b1;
            mul_beat2_q <= mul_beat_q;
            if (mul_beat_q == mul_last_q) begin
              vst_q <= VST_EX_MUL2;
            end else begin
              mul_beat_q <= mul_beat_q + 3'd1;
            end
          end else begin
            mul_v2_q <= 1'b0;
          end

          // Stage M2: register single 66-bit quadrant sum & 4x low products
          mul_v3_q    <= mul_v2_q;
          mul_beat3_q <= mul_beat2_q;
          if (mul_v2_q) begin
            mul_u_66_q <= mul_u_66_c;
            for (int k = 0; k < 4; k = k + 1) mul_pp2_q[k] <= mul_pp_q[k][31:0];
          end
          if (vst_q == VST_EX_MUL2) begin
            vst_q <= VST_EX_MUL3;
          end

          // Stage M3: Compact beat-wise lane MAC / retire!
          if (mul_v3_q) begin
            logic [127:0] next_acc_v;
            logic [31:0]  add32_v, out32_v;
            logic [63:0]  add64_v, out64_v;
            next_acc_v = mul_acc_q;
            unique case (mul_beat3_q[1:0])
              2'd0:    add32_v = mul_addend_c[31:0];
              2'd1:    add32_v = mul_addend_c[63:32];
              2'd2:    add32_v = mul_addend_c[95:64];
              default: add32_v = mul_addend_c[127:96];
            endcase
            add64_v = (r_sew_q == 2'd3)
                    ? (mul_beat3_q[2] ? mul_addend_c[127:64] : mul_addend_c[63:0])
                    : (mul_beat3_q[0] ? mul_addend_c[127:64] : mul_addend_c[63:0]);
            out32_v = 32'd0;
            out64_v = 64'd0;
            unique case (r_sew_q)
              2'd0: begin // 4x i8 lanes per beat
                for (int k = 0; k < 4; k = k + 1) begin
                  logic [15:0] p16;
                  logic [7:0]  a8;
                  p16 = mul_pp2_q[k][15:0];
                  a8  = add32_v[k*8 +: 8];
                  if (mul_is_high_c)     out32_v[k*8 +: 8] = p16[15:8];
                  else if (mul_is_mac_c) out32_v[k*8 +: 8] = mul_is_neg_c ? (a8 - p16[7:0]) : (a8 + p16[7:0]);
                  else                   out32_v[k*8 +: 8] = p16[7:0];
                end
                unique case (mul_beat3_q[1:0])
                  2'd0:    next_acc_v[31:0]   = out32_v;
                  2'd1:    next_acc_v[63:32]  = out32_v;
                  2'd2:    next_acc_v[95:64]  = out32_v;
                  default: next_acc_v[127:96] = out32_v;
                endcase
              end
              2'd1: begin // 4x i16 lanes per beat
                for (int k = 0; k < 4; k = k + 1) begin
                  logic [31:0] p32;
                  logic [15:0] a16;
                  p32 = mul_pp2_q[k];
                  a16 = add64_v[k*16 +: 16];
                  if (mul_is_high_c)     out64_v[k*16 +: 16] = p32[31:16];
                  else if (mul_is_mac_c) out64_v[k*16 +: 16] = mul_is_neg_c ? (a16 - p32[15:0]) : (a16 + p32[15:0]);
                  else                   out64_v[k*16 +: 16] = p32[15:0];
                end
                if (mul_beat3_q[0]) next_acc_v[127:64] = out64_v;
                else                next_acc_v[63:0]   = out64_v;
              end
              2'd2: begin // 1x i32 lane per beat
                if (mul_is_high_c)     out32_v = mul_u_66_q[63:32];
                else if (mul_is_mac_c) out32_v = mul_is_neg_c ? (add32_v - mul_u_66_q[31:0]) : (add32_v + mul_u_66_q[31:0]);
                else                   out32_v = mul_u_66_q[31:0];
                unique case (mul_beat3_q[1:0])
                  2'd0:    next_acc_v[31:0]   = out32_v;
                  2'd1:    next_acc_v[63:32]  = out32_v;
                  2'd2:    next_acc_v[95:64]  = out32_v;
                  default: next_acc_v[127:96] = out32_v;
                endcase
              end
              default: begin // SEW=64: accumulate 4 quadrants across beats 0..3 / 4..7
                logic [127:0] full128_v;
                unique case (mul_beat3_q[1:0])
                  2'd0:    full128_v = {62'd0, mul_u_66_q};
                  2'd1,
                  2'd2:    full128_v = mul_q64_acc_q + {{30{mul_u_66_q[65]}}, mul_u_66_q, 32'd0};
                  default: full128_v = mul_q64_acc_q + {mul_u_66_q[63:0], 64'd0};
                endcase
                mul_q64_acc_q <= full128_v;
                if (mul_beat3_q[1:0] == 2'd3) begin
                  if (mul_is_high_c)     out64_v = full128_v[127:64];
                  else if (mul_is_mac_c) out64_v = mul_is_neg_c ? (add64_v - full128_v[63:0]) : (add64_v + full128_v[63:0]);
                  else                   out64_v = full128_v[63:0];
                  if (mul_beat3_q[2]) next_acc_v[127:64] = out64_v;
                  else                next_acc_v[63:0]   = out64_v;
                end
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

        VST_FP_UNP_A: begin
          if (!fp_lane_act_c) begin
            // Masked-off / tail / <vstart element: skip FP completely (ZERO fflags raised!)
            if (fp_lane_q == fp_last_lane_c) begin
              vst_q <= VST_MERGE;
            end else begin
              fp_lane_q <= fp_lane_q + 3'd1;
            end
          end else begin
            fp_ua_q    <= fp_unp_out_c;
            fp_raw_a_q <= fp_raw_a_c;
            fp_raw_b_q <= fp_raw_b_c;
            fp_raw_c_q <= fp_raw_c_c;
            vst_q      <= VST_FP_UNP_B;
          end
        end

        VST_FP_UNP_B: begin
          if (fp_is_addsub_c) begin
            fp_ub_q      <= '0;
            fp_ub_q.mant <= 24'h80_0000; // exact +1.0
          end else begin
            fp_ub_q <= fp_unp_out_c;
          end
          vst_q <= VST_FP_PREP;
        end

        VST_FP_PREP: begin
          if (fp_p1_fast_c || fp_p1_sp_c) begin
            wb_fflags_q <= wb_fflags_q | fp_p1_flags_c;
            if (raw_is_mask_q) begin
              unique case (fp_lane_q)
                3'd0:    raw_mask_q[0] <= fp_p1_bits_c[0];
                3'd1:    raw_mask_q[1] <= fp_p1_bits_c[0];
                3'd2:    raw_mask_q[2] <= fp_p1_bits_c[0];
                3'd3:    raw_mask_q[3] <= fp_p1_bits_c[0];
                3'd4:    raw_mask_q[4] <= fp_p1_bits_c[0];
                3'd5:    raw_mask_q[5] <= fp_p1_bits_c[0];
                3'd6:    raw_mask_q[6] <= fp_p1_bits_c[0];
                default: raw_mask_q[7] <= fp_p1_bits_c[0];
              endcase
            end else if (r_fp_fmt_q == FP_FMT_S) begin
              unique case (fp_lane_q[1:0])
                2'd0:    raw_vec_q[31:0]   <= fp_p1_bits_c;
                2'd1:    raw_vec_q[63:32]  <= fp_p1_bits_c;
                2'd2:    raw_vec_q[95:64]  <= fp_p1_bits_c;
                default: raw_vec_q[127:96] <= fp_p1_bits_c;
              endcase
            end else begin
              unique case (fp_lane_q)
                3'd0:    raw_vec_q[15:0]    <= fp_p1_bits_c[15:0];
                3'd1:    raw_vec_q[31:16]   <= fp_p1_bits_c[15:0];
                3'd2:    raw_vec_q[47:32]   <= fp_p1_bits_c[15:0];
                3'd3:    raw_vec_q[63:48]   <= fp_p1_bits_c[15:0];
                3'd4:    raw_vec_q[79:64]   <= fp_p1_bits_c[15:0];
                3'd5:    raw_vec_q[95:80]   <= fp_p1_bits_c[15:0];
                3'd6:    raw_vec_q[111:96]  <= fp_p1_bits_c[15:0];
                default: raw_vec_q[127:112] <= fp_p1_bits_c[15:0];
              endcase
            end
            if (fp_lane_q == fp_last_lane_c) begin
              vst_q <= VST_MERGE;
            end else begin
              fp_lane_q <= fp_lane_q + 3'd1;
              vst_q     <= VST_FP_UNP_A;
            end
          end else begin
            fp_ma_q    <= fp_p1_ma_c;
            fp_mb_q    <= fp_p1_mb_c;
            fp_mc_q    <= fp_p1_mc_c;
            fp_ep_q    <= fp_p1_ep_c;
            fp_ec_q    <= fp_p1_ec_c;
            fp_psgn_q  <= fp_p1_psgn_c;
            fp_csgn_q  <= fp_p1_csgn_c;
            fp_czero_q <= fp_p1_czero_c;
            vst_q      <= VST_FP_MUL;
          end
        end

        VST_FP_MUL: begin
          // Shared DSPs capture 4x (12x12) partial products into mul_pp_q[0..3] above
          fp_ediff0_q <= fp_ep_q - fp_ec_q;
          vst_q       <= VST_FP_ALIGN1;
        end

        VST_FP_ALIGN1: begin
          fp_f3_pa_q    <= fp_f3_pa_c;
          fp_f3_ptop_q  <= fp_f3_ptop_c;
          fp_f3_ts_q    <= fp_f3_ts_c;
          fp_f3_eq_q    <= fp_f3_eq_c;
          fp_f3_shovf_q <= fp_f3_shovf_c;
          fp_f3_sh_q    <= fp_f3_sh_c;
          vst_q         <= VST_FP_ALIGN2;
        end

        VST_FP_ALIGN2: begin
          fp_f4_sum_q     <= fp_f4_sum_c;
          fp_f4_ts_q      <= fp_f3_ts_q;
          fp_f4_st_q      <= fp_f4_st_c;
          fp_f4_sign_q    <= fp_f4_sign_c;
          fp_f4_eff_sub_q <= fp_f4_eff_sub_c;
          vst_q           <= VST_FP_NORM;
        end

        VST_FP_NORM: begin
          fp_f5_sig27_q      <= fp_f5_sig27_c;
          fp_f5_sh_use_q     <= fp_f5_sh_use_c;
          fp_f5_d_emin_q     <= fp_f5_d_emin_c;
          fp_f5_st_q         <= fp_f5_st_c;
          fp_f5_is_tiny_q    <= fp_f5_is_tiny_c;
          fp_f5_sh_ovf_q     <= fp_f5_sh_ovf_c;
          fp_f5_sign_q       <= fp_f4_sign_q;
          fp_f5_eff_sub_q    <= fp_f4_eff_sub_q;
          fp_f5_exact_zero_q <= fp_f5_exact_zero_c;
          vst_q              <= VST_FP_PACK;
        end

        VST_FP_PACK: begin
          wb_fflags_q <= wb_fflags_q | fp_f6_flags_c;
          if (r_fp_fmt_q == FP_FMT_S) begin
            unique case (fp_lane_q[1:0])
              2'd0:    raw_vec_q[31:0]   <= fp_f6_bits_c;
              2'd1:    raw_vec_q[63:32]  <= fp_f6_bits_c;
              2'd2:    raw_vec_q[95:64]  <= fp_f6_bits_c;
              default: raw_vec_q[127:96] <= fp_f6_bits_c;
            endcase
          end else begin
            unique case (fp_lane_q)
              3'd0:    raw_vec_q[15:0]    <= fp_f6_bits_c[15:0];
              3'd1:    raw_vec_q[31:16]   <= fp_f6_bits_c[15:0];
              3'd2:    raw_vec_q[47:32]   <= fp_f6_bits_c[15:0];
              3'd3:    raw_vec_q[63:48]   <= fp_f6_bits_c[15:0];
              3'd4:    raw_vec_q[79:64]   <= fp_f6_bits_c[15:0];
              3'd5:    raw_vec_q[95:80]   <= fp_f6_bits_c[15:0];
              3'd6:    raw_vec_q[111:96]  <= fp_f6_bits_c[15:0];
              default: raw_vec_q[127:112] <= fp_f6_bits_c[15:0];
            endcase
          end
          if (fp_lane_q == fp_last_lane_c) begin
            vst_q <= VST_MERGE;
          end else begin
            fp_lane_q <= fp_lane_q + 3'd1;
            vst_q     <= VST_FP_UNP_A;
          end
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
  assign rsp_fflags_o     = wb_fflags_q;
  assign rsp_vxsat_o      = 1'b0;

endmodule : mcu_vpu_128

`default_nettype wire
`endif // MCU_VPU_128_SV_
