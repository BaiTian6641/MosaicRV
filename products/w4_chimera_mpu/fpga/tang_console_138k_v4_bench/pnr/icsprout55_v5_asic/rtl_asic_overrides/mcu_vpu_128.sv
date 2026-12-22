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

module mcu_vpu_128 #(
    parameter bit ICG_EN = 1'b1
) (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         dft_scan_en_i      = 1'b0,

    // Zero-Dark-Silicon Power Gating Controls (`mstatus.FS` & `mstatus.VS`)
    input  logic         mstatus_fs_on_i,
    input  logic         mstatus_vs_on_i,
    input  logic         guest_fp_req_i     = 1'b0,
    input  logic         chim_guest_flush_i = 1'b0,
    input  logic         vrf_clr_lo16_i     = 1'b0,
    input  logic [15:0]  vrf_clr_mask_i     = 16'd0,
    output logic         vpu_fp_clken_o,

    // ------------------------------------------- Disaggregated Scalar FP Ports
    // Shared zero-dark-silicon execution on Lane 0 (`HAS_SCALAR_CVT=1`),
    // Lane 1 (`2x FP32 FMA/cyc = 4 FLOP/cyc`!), and Non-Blocking `u_fp_divsqrt`!
    input  logic                        sca_s1_squash_i,
    input  logic                        sca_ds_flush_i,
    input  mcu_core_pkg::fp_lane_req_t  sca0_req_i,
    output mcu_core_pkg::fp_lane_rsp_t  sca0_rsp_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  mcu_core_pkg::fp_lane_req_t  sca1_req_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output mcu_core_pkg::fp_lane_rsp_t  sca1_rsp_o,
    input  mcu_core_pkg::fp_ds_req_t    scad_req_i,
    output logic                        scad_ready_o,
    output mcu_core_pkg::fp_ds_rsp_t    scad_rsp_o,
    input  logic                        scad_rsp_ready_i,
    output logic                        sca_lanes_ready_o,
    output logic                        fp_pipe_busy_o,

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
    input  logic [2:0]   req_vlmul_i        = 3'd0, // vtype[2:0] (fractional bit[2]=1 for widening EMUL<=1)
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
    output logic [127:0] v0_mask_o,
    output logic [15:0]  vrf_init_lo16_o,

    // [A0-P1-01]: Zero-overhead MBIST collar for 32x128b VRF ECOS SRAM
    input  logic         mbist_en_i         = 1'b0,
    input  logic         mbist_we_i         = 1'b0,
    input  logic [4:0]   mbist_addr_i       = 5'd0,
    input  logic [127:0] mbist_din_i        = 128'd0,
    output logic [127:0] mbist_dout_o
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
  localparam logic [5:0] VOP_WMACCU    = 6'd41; // vwmaccu.{vv,vx}  (U * U -> 2*SEW)
  localparam logic [5:0] VOP_WMACC     = 6'd42; // vwmacc.{vv,vx}   (S * S -> 2*SEW)
  localparam logic [5:0] VOP_WMACCSU   = 6'd43; // vwmaccsu.{vv,vx} (S(vs1) * U(vs2) -> 2*SEW)
  localparam logic [5:0] VOP_WMACCUS   = 6'd44; // vwmaccus.vx      (U(rs1) * S(vs2) -> 2*SEW)
  localparam logic [5:0] VOP_BITSELECT = 6'd47;
  localparam logic [5:0] VOP_SWIZZLE   = 6'd48;
  localparam logic [5:0] VOP_ABS       = 6'd50;
  localparam logic [5:0] VOP_NEG       = 6'd51;
  localparam logic [5:0] VOP_MERGE     = 6'd53;
  localparam logic [5:0] VOP_BITMASK   = 6'd54;

  // Canonical IEEE-754 Vector FP Formats & Opcodes (`VEC_FP64_MODE = 0`: FP32/FP16/BF16 HW!)
  localparam logic [1:0] FP_FMT_D      = 2'd0; // Unsupported -> traps cleanly (mcause=2)
  localparam logic [1:0] FP_FMT_S      = 2'd1; // IEEE-754 binary32 (4 lanes)
  localparam logic [2:0] FP_RM_RNE     = 3'd0;

  localparam logic [5:0] VFOP_ADD      = 6'd0;
  localparam logic [5:0] VFOP_SUB      = 6'd1;
  localparam logic [5:0] VFOP_RSUB     = 6'd2;
  localparam logic [5:0] VFOP_MUL      = 6'd3;
  localparam logic [5:0] VFOP_DIV      = 6'd4;
  localparam logic [5:0] VFOP_RDIV     = 6'd5;
  localparam logic [5:0] VFOP_SQRT     = 6'd6;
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
  localparam logic [5:0] VFOP_FMV      = 6'd26; // vfmv.v.f (FP scalar splat; traps on SEW=64)

  // [A0-P1-01]: Zero-Dark-Silicon Root Clock Gate for VPU/FPU (`mstatus.FS == Off && mstatus.VS == Off`)
  // Live gated `vpu_fp_clk_w` exercised in ALL RTL sims & ASIC synthesis (with DFT `dft_scan_en_i` bypass)!
  logic vpu_fp_icg_clk_w;
  logic vpu_fp_clk_w;
  logic vpu_any_active_c;
  assign vpu_fp_clken_o = rst_i || mstatus_fs_on_i || mstatus_vs_on_i || vpu_any_active_c;

  generate
    if (ICG_EN) begin : g_vpu_fp_icg
      mosaic_icg u_icg_vpu_fp (
          .clk_i     (clk_i),
          .en_i      (vpu_fp_clken_o),
          .test_en_i (dft_scan_en_i),
          .gclk_o    (vpu_fp_icg_clk_w)
      );
      assign vpu_fp_clk_w = vpu_fp_icg_clk_w;
    end else begin : g_vpu_fp_no_icg
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_dft_scan_w = dft_scan_en_i;
      /* verilator lint_on UNUSEDSIGNAL */
      assign vpu_fp_icg_clk_w = clk_i;
      assign vpu_fp_clk_w     = clk_i;
    end
  endgenerate

  // =========================================================================
  // 1. 55nm Hard-SRAM `32 x 128b` VRF (`ics55_ecos_sram_32x128_m4_vt2`) + 128b `v0` Shadow
  // =========================================================================
  logic [127:0] vrf_rdata_q;
  logic [127:0] v0_shadow_q;
  logic [31:0]  vrf_init_q;
  logic         vrf_rd_valid_q;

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

  ics55_sram_1rw_32x128_hold u_vrf_sram (
      .clk_i        (clk_i),
      .rst_i        (rst_i),
      .we_i         (vrf_we_c),
      .waddr_i      (vrf_waddr_c),
      .wdata_i      (vrf_wdata_c),
      .re_i         (vrf_re_c),
      .raddr_i      (vrf_raddr_c),
      .rdata_o      (vrf_rdata_q),
      .mbist_en_i   (mbist_en_i),
      .mbist_we_i   (mbist_we_i),
      .mbist_addr_i (mbist_addr_i),
      .mbist_din_i  (mbist_din_i),
      .mbist_q_o    (mbist_dout_o)
  );

  always_ff @(posedge clk_i) begin : ff_vrf_init
    if (rst_i || chim_guest_flush_i) begin
      vrf_init_q     <= 32'd0;
      vrf_rd_valid_q <= 1'b0;
    end else begin
      if (vrf_clr_lo16_i) begin
        vrf_init_q[15:0] <= vrf_init_q[15:0] & ~vrf_clr_mask_i;
      end
      if (vrf_we_c) begin
        vrf_init_q[vrf_waddr_c] <= 1'b1;
      end
      if (vrf_re_c) begin
        vrf_rd_valid_q <= vrf_init_q[vrf_raddr_c];
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_v0_shadow
    if (rst_i || chim_guest_flush_i) begin
      v0_shadow_q <= 128'd0;
    end else if (vrf_we_c && (vrf_waddr_c == 5'd0)) begin
      v0_shadow_q <= vrf_wdata_c;
    end else if (vrf_clr_lo16_i && vrf_clr_mask_i[0]) begin
      v0_shadow_q <= 128'd0;
    end
  end

  wire [127:0] vrf_rdata_safe_c = vrf_rd_valid_q ? vrf_rdata_q : 128'd0;
  assign ext_vrf_rdata_o = vrf_rdata_safe_c;
  assign v0_mask_o       = v0_shadow_q;
  assign vrf_init_lo16_o = vrf_init_q[15:0];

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
    VST_MERGE     = 5'd12,
    VST_WB        = 5'd13,
    VST_EX_RED4   = 5'd15,
    VST_FP_STREAM   = 5'd16,
    VST_FP_DRAIN    = 5'd17,
    VST_FP_DS_ISSUE = 5'd18,
    VST_FP_DS_WAIT  = 5'd19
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
  logic [3:0]   ex_beat_q;
  logic [7:0]   perm_lo_q;
  logic         seg_c64_q;
  logic         seg_eq64_q;

  logic         wb_vec_en_q;
  logic [63:0]  wb_scalar_q;
  logic         wb_has_scalar_q;
  logic         wb_illegal_q;
  logic         wb_fp64_trap_q;
  logic [4:0]   wb_fflags_q;

  // Disaggregated Dual-Lane Vector FP Beat & DivSqrt Sequencer State
  logic [1:0]  fp_beat_q;
  logic [2:0]  fp_lane_q;

  logic [63:0]  red_p0_q;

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

  function automatic logic is_mul_op(input logic [5:0] op);
    is_mul_op = (op >= VOP_MUL) && (op <= VOP_WMACCUS);
  endfunction

  function automatic logic is_wide_mul_op(input logic [5:0] op);
    is_wide_mul_op = (op >= VOP_WMACCU) && (op <= VOP_WMACCUS);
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

  function automatic logic is_fp_divsqrt_op(input logic [5:0] op);
    is_fp_divsqrt_op = (op == VFOP_DIV) || (op == VFOP_RDIV) || (op == VFOP_SQRT);
  endfunction

  function automatic logic is_fp_supported_op(input logic [5:0] op);
    is_fp_supported_op = (op <= VFOP_FMV);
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

  // Compact 64-bit scalar splat (replaces 128-bit `op_b_c` mux + 128->32/64 double-muxes!)
  logic [63:0] sca_splat64_c;
  always_comb begin : comb_sca_splat64
    unique case (r_sew_q)
      2'd0:    sca_splat64_c = {8{r_scalar_q[7:0]}};
      2'd1:    sca_splat64_c = {4{r_scalar_q[15:0]}};
      2'd2:    sca_splat64_c = {2{r_scalar_q[31:0]}};
      default: sca_splat64_c = r_scalar_q;
    endcase
  end

  // =========================================================================
  // 3. Ultra-Compact 32-bit 4-Beat Segmented Integer SIMD ALU / Compare / Bitwise
  //    (Quarter LUTs vs 128b, single 37-bit GW5A carry chain; beats 0..3!)
  // =========================================================================
  logic [31:0]  alu32_vec_c;
  logic [3:0]   alu32_mask_c;
  logic [3:0]   alu32_bm_c;
  logic         alu_is_mask_c;
  logic         alu_has_sca_c;
  logic         alu_pick_a0_c;
  logic         seg_eq32_c;

  logic [31:0]  alu_vs2_w_c, alu_opb_w_c, alu_vs1_w_c, alu_src3_w_c;
  logic [3:0]   alu_v0_w_c;
`ifdef GOWIN_FPGA_FIT
  // Shared 128->64->32b operand word extractor across mutually-exclusive VPU states
  // (ALU, SHIFT, PERM, MUL1, AUX/RED/EXTRACT, FP_STREAM, FP_DS_ISSUE) -> eliminates 12x 128b muxes!
  logic        sh_h64_sel_c, sh_w32_sel_c;
  logic [63:0] sh_vs2_h64_c, sh_vs1_h64_c, sh_src3_h64_c;
  logic [31:0] sh_vs2_w32_c, sh_vs1_w32_c, sh_src3_w32_c;

  always_comb begin : comb_shared_op_sel
    unique case (vst_q)
      VST_FP_STREAM, VST_FP_DS_ISSUE: begin
        sh_h64_sel_c = (r_fp_fmt_q == FP_FMT_S) ? fp_lane_q[1] : fp_lane_q[2];
        sh_w32_sel_c = (r_fp_fmt_q == FP_FMT_S) ? fp_lane_q[0] : fp_lane_q[1];
      end
      VST_EX_MUL1: begin
        sh_h64_sel_c = is_wide_mul_op(r_op_q) ? 1'b0
                     : ((r_sew_q == 2'd3) ? mul_beat_q[2]
                     : ((r_sew_q == 2'd1) ? mul_beat_q[0] : mul_beat_q[1]));
        sh_w32_sel_c = mul_beat_q[0];
      end
      VST_EX_PERM: begin
        sh_h64_sel_c = ex_beat_q[3];
        sh_w32_sel_c = ex_beat_q[2];
      end
      VST_EX_AUX: begin
        if (r_aux_class_q == 3'd6) begin
          sh_h64_sel_c = (r_sew_q == 2'd0) ? r_scalar_q[3]
                       : ((r_sew_q == 2'd1) ? r_scalar_q[2]
                       : ((r_sew_q == 2'd2) ? r_scalar_q[1] : r_scalar_q[0]));
          sh_w32_sel_c = (r_sew_q == 2'd0) ? r_scalar_q[2]
                       : ((r_sew_q == 2'd1) ? r_scalar_q[1] : r_scalar_q[0]);
        end else if ((r_aux_class_q == 3'd2) && (r_sew_q == 2'd3)) begin
          sh_h64_sel_c = ex_beat_q[0];
          sh_w32_sel_c = ex_beat_q[0];
        end else begin
          sh_h64_sel_c = ex_beat_q[1];
          sh_w32_sel_c = ex_beat_q[0];
        end
      end
      default: begin
        sh_h64_sel_c = ex_beat_q[1];
        sh_w32_sel_c = ex_beat_q[0];
      end
    endcase
    sh_vs2_h64_c  = sh_h64_sel_c ? op_vs2_q[127:64]  : op_vs2_q[63:0];
    sh_vs1_h64_c  = sh_h64_sel_c ? op_vs1_q[127:64]  : op_vs1_q[63:0];
    sh_src3_h64_c = sh_h64_sel_c ? op_src3_q[127:64] : op_src3_q[63:0];
    sh_vs2_w32_c  = sh_w32_sel_c ? sh_vs2_h64_c[63:32]  : sh_vs2_h64_c[31:0];
    sh_vs1_w32_c  = sh_w32_sel_c ? sh_vs1_h64_c[63:32]  : sh_vs1_h64_c[31:0];
    sh_src3_w32_c = sh_w32_sel_c ? sh_src3_h64_c[63:32] : sh_src3_h64_c[31:0];
  end
`endif
  always_comb begin : comb_alu_word_sel
`ifdef GOWIN_FPGA_FIT
    alu_vs2_w_c  = sh_vs2_w32_c;
    alu_vs1_w_c  = sh_vs1_w32_c;
    alu_src3_w_c = sh_src3_w32_c;
`else
    unique case (ex_beat_q[1:0])
      2'd0: begin
        alu_vs2_w_c  = op_vs2_q[31:0];
        alu_vs1_w_c  = op_vs1_q[31:0];   alu_src3_w_c = op_src3_q[31:0];
      end
      2'd1: begin
        alu_vs2_w_c  = op_vs2_q[63:32];
        alu_vs1_w_c  = op_vs1_q[63:32];  alu_src3_w_c = op_src3_q[63:32];
      end
      2'd2: begin
        alu_vs2_w_c  = op_vs2_q[95:64];
        alu_vs1_w_c  = op_vs1_q[95:64];  alu_src3_w_c = op_src3_q[95:64];
      end
      default: begin
        alu_vs2_w_c  = op_vs2_q[127:96];
        alu_vs1_w_c  = op_vs1_q[127:96]; alu_src3_w_c = op_src3_q[127:96];
      end
    endcase
`endif
    alu_opb_w_c = (r_form_q == 2'd0) ? alu_vs1_w_c
                : (ex_beat_q[0] ? sca_splat64_c[63:32] : sca_splat64_c[31:0]);

    unique case (r_sew_q)
      2'd0: begin
        unique case (ex_beat_q[1:0])
          2'd0:    alu_v0_w_c = v0_shadow_q[3:0];
          2'd1:    alu_v0_w_c = v0_shadow_q[7:4];
          2'd2:    alu_v0_w_c = v0_shadow_q[11:8];
          default: alu_v0_w_c = v0_shadow_q[15:12];
        endcase
      end
      2'd1: begin
        unique case (ex_beat_q[1:0])
          2'd0:    alu_v0_w_c = {2'd0, v0_shadow_q[1:0]};
          2'd1:    alu_v0_w_c = {2'd0, v0_shadow_q[3:2]};
          2'd2:    alu_v0_w_c = {2'd0, v0_shadow_q[5:4]};
          default: alu_v0_w_c = {2'd0, v0_shadow_q[7:6]};
        endcase
      end
      2'd2:    alu_v0_w_c = {3'd0, v0_shadow_q[{5'd0, ex_beat_q[1:0]}]};
      default: alu_v0_w_c = {3'd0, v0_shadow_q[{6'd0, ex_beat_q[1]}]};
    endcase
  end

  logic [31:0]  seg_sum_c;
  logic [3:0]   seg_cout_c;
  logic [3:0]   seg_a_msb_c, seg_b_msb_c, seg_s_msb_c;
  logic [35:0]  seg_a_h0_c, seg_b_h0_c;
  logic [36:0]  seg_s_h0_c;
  logic [2:0]   seg_brk_c;

  always_comb begin : comb_seg_pack
    logic [31:0] lhs_v, rhs_v;
    logic        cin_v;
    lhs_v = r_seg_rsub_q ? alu_opb_w_c : (r_seg_zero_a_q ? 32'd0 : alu_vs2_w_c);
    rhs_v = r_seg_rsub_q ? alu_vs2_w_c : (r_seg_zero_a_q ? alu_vs2_w_c : alu_opb_w_c);

    for (int bi = 0; bi < 3; bi = bi + 1) begin
      unique case (r_sew_q)
        2'd0:    seg_brk_c[bi] = 1'b1;
        2'd1:    seg_brk_c[bi] = (bi == 1);
        default: seg_brk_c[bi] = 1'b0;
      endcase
    end

    cin_v         = ((r_sew_q == 2'd3) && ex_beat_q[0]) ? seg_c64_q : r_seg_sub_q;
    seg_a_h0_c[0] = cin_v;
    seg_b_h0_c[0] = cin_v;

    for (int bi = 0; bi < 4; bi = bi + 1) begin
      seg_a_h0_c[bi*9 + 1 +: 8] = lhs_v[bi*8 +: 8];
      seg_b_h0_c[bi*9 + 1 +: 8] = r_seg_sub_q ? ~rhs_v[bi*8 +: 8] : rhs_v[bi*8 +: 8];
      seg_a_msb_c[bi]           = lhs_v[bi*8 + 7];
      seg_b_msb_c[bi]           = rhs_v[bi*8 + 7];
      if (bi < 3) begin
        seg_a_h0_c[bi*9 + 9] = seg_brk_c[bi] ? r_seg_sub_q : 1'b0;
        seg_b_h0_c[bi*9 + 9] = seg_brk_c[bi] ? r_seg_sub_q : 1'b1;
      end
    end
  end

  assign seg_s_h0_c = {1'b0, seg_a_h0_c} + {1'b0, seg_b_h0_c};

  always_comb begin : comb_seg_unpack
    for (int bi = 0; bi < 4; bi = bi + 1) begin
      seg_sum_c[bi*8 +: 8] = seg_s_h0_c[bi*9 + 1 +: 8];
      seg_s_msb_c[bi]      = seg_s_h0_c[bi*9 + 8];
      if (bi < 3) begin
        seg_cout_c[bi] = seg_brk_c[bi] ? seg_s_h0_c[bi*9 + 9] : ~seg_s_h0_c[bi*9 + 9];
      end else begin
        seg_cout_c[3]  = seg_s_h0_c[36];
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_seg_lsb_w = seg_s_h0_c[0];
  /* verilator lint_on UNUSEDSIGNAL */

  logic [3:0] lane_eq_c, lane_ltu_c, lane_lts_c, lane_cmp_c;
  always_comb begin : comb_lane_cmp
    logic [3:0] bzero_v, bovf_v;
    lane_eq_c  = 4'd0;
    lane_ltu_c = 4'd0;
    lane_lts_c = 4'd0;
    lane_cmp_c = 4'd0;
    for (int i = 0; i < 4; i = i + 1) begin
      bzero_v[i] = (seg_sum_c[i*8 +: 8] == 8'd0);
      bovf_v[i]  = (seg_a_msb_c[i] != seg_b_msb_c[i]) && (seg_s_msb_c[i] != seg_a_msb_c[i]);
    end
    seg_eq32_c = &bzero_v;

    unique case (r_sew_q)
      2'd0: for (int i = 0; i < 4; i++) begin
        lane_eq_c[i]  = bzero_v[i];
        lane_ltu_c[i] = ~seg_cout_c[i];
        lane_lts_c[i] = seg_s_msb_c[i] ^ bovf_v[i];
      end
      2'd1: for (int i = 0; i < 2; i++) begin
        lane_eq_c[i]  = &bzero_v[i*2 +: 2];
        lane_ltu_c[i] = ~seg_cout_c[i*2+1];
        lane_lts_c[i] = seg_s_msb_c[i*2+1] ^ bovf_v[i*2+1];
      end
      2'd2: begin
        lane_eq_c[0]  = seg_eq32_c;
        lane_ltu_c[0] = ~seg_cout_c[3];
        lane_lts_c[0] = seg_s_msb_c[3] ^ bovf_v[3];
      end
      default: begin // SEW=64 high beat combines saved low-word equality & carry-in
        lane_eq_c[0]  = seg_eq64_q & seg_eq32_c;
        lane_ltu_c[0] = ~seg_cout_c[3];
        lane_lts_c[0] = seg_s_msb_c[3] ^ bovf_v[3];
      end
    endcase

    for (int i = 0; i < 4; i = i + 1) begin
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
    logic [3:0] pick_a_v, bm_v;
    logic       abs_sgn64_v;
    alu32_vec_c   = seg_sum_c;
    alu32_mask_c  = lane_cmp_c;
    alu32_bm_c    = 4'd0;
    alu_is_mask_c = r_is_cmp_q && !r_is_packed128_q;
    alu_has_sca_c = (r_op_q == VOP_BITMASK);
    pick_a_v      = 4'd0;
    bm_v          = 4'd0;
    abs_sgn64_v   = ex_beat_q[1] ? op_vs2_q[127] : op_vs2_q[63];

    for (int i = 0; i < 4; i = i + 1) begin
      unique case (r_op_q)
        VOP_MINU: pick_a_v[i] = lane_ltu_c[i];
        VOP_MIN:  pick_a_v[i] = lane_lts_c[i];
        VOP_MAXU: pick_a_v[i] = ~lane_ltu_c[i];
        VOP_MAX:  pick_a_v[i] = ~lane_lts_c[i];
        default:  pick_a_v[i] = ~alu_v0_w_c[i];
      endcase
    end
    alu_pick_a0_c = pick_a_v[0];

    unique case (r_op_q)
      VOP_ADD, VOP_SUB, VOP_RSUB, VOP_NEG: alu32_vec_c = seg_sum_c;
      VOP_AND:       alu32_vec_c = alu_vs2_w_c & alu_opb_w_c;
      VOP_OR:        alu32_vec_c = alu_vs2_w_c | alu_opb_w_c;
      VOP_XOR:       alu32_vec_c = alu_vs2_w_c ^ alu_opb_w_c;
      VOP_ANDN:      alu32_vec_c = alu_vs2_w_c & ~alu_opb_w_c;
      VOP_NOT:       alu32_vec_c = ~alu_vs2_w_c;
      VOP_BITSELECT: alu32_vec_c = (alu_vs2_w_c & alu_src3_w_c) | (alu_vs1_w_c & ~alu_src3_w_c);
      VOP_ABS: begin
        unique case (r_sew_q)
          2'd0: for (int i = 0; i < 4; i++) alu32_vec_c[i*8  +: 8]  = alu_vs2_w_c[i*8  + 7]  ? seg_sum_c[i*8  +: 8]  : alu_vs2_w_c[i*8  +: 8];
          2'd1: for (int i = 0; i < 2; i++) alu32_vec_c[i*16 +: 16] = alu_vs2_w_c[i*16 + 15] ? seg_sum_c[i*16 +: 16] : alu_vs2_w_c[i*16 +: 16];
          2'd2: alu32_vec_c = alu_vs2_w_c[31] ? seg_sum_c : alu_vs2_w_c;
          default: alu32_vec_c = abs_sgn64_v ? seg_sum_c : alu_vs2_w_c;
        endcase
      end
      VOP_MINU, VOP_MIN, VOP_MAXU, VOP_MAX, VOP_MERGE: begin
        unique case (r_sew_q)
          2'd0: for (int i = 0; i < 4; i++) alu32_vec_c[i*8  +: 8]  = pick_a_v[i] ? alu_vs2_w_c[i*8  +: 8]  : alu_opb_w_c[i*8  +: 8];
          2'd1: for (int i = 0; i < 2; i++) alu32_vec_c[i*16 +: 16] = pick_a_v[i] ? alu_vs2_w_c[i*16 +: 16] : alu_opb_w_c[i*16 +: 16];
          default: alu32_vec_c = pick_a_v[0] ? alu_vs2_w_c : alu_opb_w_c;
        endcase
      end
      VOP_MSEQ, VOP_MSNE, VOP_MSLTU, VOP_MSLT, VOP_MSLEU, VOP_MSLE, VOP_MSGTU, VOP_MSGT: begin
        unique case (r_sew_q)
          2'd0: for (int i = 0; i < 4; i++) alu32_vec_c[i*8  +: 8]  = {8{lane_cmp_c[i]}};
          2'd1: for (int i = 0; i < 2; i++) alu32_vec_c[i*16 +: 16] = {16{lane_cmp_c[i]}};
          default: alu32_vec_c = {32{lane_cmp_c[0]}};
        endcase
      end
      VOP_BITMASK: begin
        unique case (r_sew_q)
          2'd0: for (int i = 0; i < 4; i++) bm_v[i] = alu_vs2_w_c[i*8  + 7];
          2'd1: for (int i = 0; i < 2; i++) bm_v[i] = alu_vs2_w_c[i*16 + 15];
          default: bm_v[0] = alu_vs2_w_c[31];
        endcase
        alu32_bm_c  = bm_v;
        alu32_vec_c = 32'd0;
      end
      default: alu32_vec_c = alu_vs2_w_c;
    endcase
  end

  // =========================================================================
  // 4. Ultra-Compact 32-bit 4-Beat Bit-Reversing Segmented Funnel Shifter
  //    (Half LUTs vs 64b; serves ALL SLL/SRL/SRA SEW=8..64 bit-exact!)
  // =========================================================================
  function automatic logic [31:0] bitrev32_by_sew(input logic [31:0] v, input logic [1:0] sew);
    logic [31:0] o;
    unique case (sew)
      2'd0:    for (int i = 0; i < 4; i++) for (int b = 0; b < 8;  b++) o[i*8  + b] = v[i*8  + (7  - b)];
      2'd1:    for (int i = 0; i < 2; i++) for (int b = 0; b < 16; b++) o[i*16 + b] = v[i*16 + (15 - b)];
      default: for (int b = 0; b < 32; b++) o[b] = v[31 - b];
    endcase
    bitrev32_by_sew = o;
  endfunction

  logic [31:0] sh32_vec_c;
  always_comb begin : comb_shifter
    logic        is_left_v, is_arith_v, fill64_v;
    logic [31:0] el_lo, el_hi, r_lo, r_hi, cur32, top32;
    logic [31:0] s0, s1, s2, s3, s4, s5;
    logic [15:0] t1;
    logic [7:0]  t2;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0]  t3;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        t4;
    logic [5:0]  sh6_v;
    logic [4:0]  bsh [0:3];
    logic [3:0]  bfill;

    is_left_v  = (r_op_q == VOP_SLL);
    is_arith_v = (r_op_q == VOP_SRA);
    cur32      = 32'd0;

`ifdef GOWIN_FPGA_FIT
    el_lo    = sh_vs2_h64_c[31:0];
    el_hi    = sh_vs2_h64_c[63:32];
    r_lo     = bitrev32_by_sew(el_lo, 2'd3);
    r_hi     = bitrev32_by_sew(el_hi, 2'd3);
    sh6_v    = (r_form_q == 2'd0) ? sh_vs1_h64_c[5:0] : r_scalar_q[5:0];
`else
    el_lo    = ex_beat_q[1] ? op_vs2_q[95:64]  : op_vs2_q[31:0];
    el_hi    = ex_beat_q[1] ? op_vs2_q[127:96] : op_vs2_q[63:32];
    r_lo     = bitrev32_by_sew(el_lo, 2'd3);
    r_hi     = bitrev32_by_sew(el_hi, 2'd3);
    sh6_v    = (r_form_q == 2'd0) ? (ex_beat_q[1] ? op_vs1_q[69:64] : op_vs1_q[5:0]) : r_scalar_q[5:0];
`endif
    fill64_v = is_arith_v & el_hi[31];

    if (r_sew_q == 2'd3) begin
      if (is_left_v) begin
        if (!ex_beat_q[0]) begin
          cur32 = sh6_v[5] ? 32'd0 : r_lo;
          top32 = 32'd0;
        end else begin
          cur32 = sh6_v[5] ? r_lo : r_hi;
          top32 = sh6_v[5] ? 32'd0 : r_lo;
        end
      end else begin
        if (!ex_beat_q[0]) begin
          cur32 = sh6_v[5] ? el_hi : el_lo;
          top32 = sh6_v[5] ? {32{fill64_v}} : el_hi;
        end else begin
          cur32 = sh6_v[5] ? {32{fill64_v}} : el_hi;
          top32 = {32{fill64_v}};
        end
      end
      s0 = cur32;
    end else begin
      top32 = 32'd0;
      s0    = is_left_v ? bitrev32_by_sew(alu_vs2_w_c, r_sew_q) : alu_vs2_w_c;
    end

    for (int by = 0; by < 4; by = by + 1) begin
      unique case (r_sew_q)
        2'd0: begin
          bsh[by]   = {2'd0, (r_form_q == 2'd0) ? alu_vs1_w_c[by*8 +: 3] : r_scalar_q[2:0]};
          bfill[by] = is_arith_v & alu_vs2_w_c[by*8 + 7];
        end
        2'd1: begin
          bsh[by]   = {1'b0, (r_form_q == 2'd0) ? alu_vs1_w_c[(by & ~1)*8 +: 4] : r_scalar_q[3:0]};
          bfill[by] = is_arith_v & alu_vs2_w_c[(by | 1)*8 + 7];
        end
        2'd2: begin
          bsh[by]   = (r_form_q == 2'd0) ? alu_vs1_w_c[4:0] : r_scalar_q[4:0];
          bfill[by] = is_arith_v & alu_vs2_w_c[31];
        end
        default: begin
          bsh[by]   = sh6_v[4:0];
          bfill[by] = fill64_v;
        end
      endcase
    end

    // Stage 1: shift right by 16 (SEW>=32)
    t1 = sh6_v[4] ? top32[31:16] : top32[15:0];
    for (int by = 0; by < 4; by = by + 1) begin
      if ((r_sew_q >= 2'd2) && bsh[by][4]) begin
        if (by < 2)             s1[by*8 +: 8] = s0[(by + 2)*8 +: 8];
        else if (r_sew_q == 2'd3) s1[by*8 +: 8] = top32[(by - 2)*8 +: 8];
        else                    s1[by*8 +: 8] = {8{bfill[by]}};
      end else begin
        s1[by*8 +: 8] = s0[by*8 +: 8];
      end
    end

    // Stage 2: shift right by 8 (SEW>=16)
    t2 = sh6_v[3] ? t1[15:8] : t1[7:0];
    for (int by = 0; by < 4; by = by + 1) begin
      logic in_l8;
      in_l8 = (r_sew_q == 2'd1) ? ((by & 1) == 0) : (by < 3);
      if ((r_sew_q >= 2'd1) && bsh[by][3]) begin
        if (in_l8 && (by < 3))    s2[by*8 +: 8] = s1[(by + 1)*8 +: 8];
        else if ((r_sew_q == 2'd3) && (by == 3)) s2[by*8 +: 8] = t1[7:0];
        else                      s2[by*8 +: 8] = {8{bfill[by]}};
      end else begin
        s2[by*8 +: 8] = s1[by*8 +: 8];
      end
    end

    // Stages 3, 4, 5: shift right by 4, 2, 1
    t3 = sh6_v[2] ? t2[7:4] : t2[3:0];
    for (int by = 0; by < 4; by = by + 1) begin
      logic       cross_ok;
      logic [3:0] hi4;
      cross_ok = (r_sew_q == 2'd0) ? 1'b0 : ((r_sew_q == 2'd1) ? ((by & 1) == 0) : (by < 3));
      if (cross_ok && (by < 3))               hi4 = s2[(by + 1)*8 +: 4];
      else if ((r_sew_q == 2'd3) && (by == 3)) hi4 = t2[3:0];
      else                                     hi4 = {4{bfill[by]}};
      s3[by*8 +: 8] = bsh[by][2] ? {hi4, s2[by*8 + 4 +: 4]} : s2[by*8 +: 8];
    end

    t4 = sh6_v[1] ? t3[2] : t3[0];
    for (int by = 0; by < 4; by = by + 1) begin
      logic       cross_ok;
      logic [1:0] hi2;
      cross_ok = (r_sew_q == 2'd0) ? 1'b0 : ((r_sew_q == 2'd1) ? ((by & 1) == 0) : (by < 3));
      if (cross_ok && (by < 3))               hi2 = s3[(by + 1)*8 +: 2];
      else if ((r_sew_q == 2'd3) && (by == 3)) hi2 = t3[1:0];
      else                                     hi2 = {2{bfill[by]}};
      s4[by*8 +: 8] = bsh[by][1] ? {hi2, s3[by*8 + 2 +: 6]} : s3[by*8 +: 8];
    end

    for (int by = 0; by < 4; by = by + 1) begin
      logic cross_ok, hi1;
      cross_ok = (r_sew_q == 2'd0) ? 1'b0 : ((r_sew_q == 2'd1) ? ((by & 1) == 0) : (by < 3));
      if (cross_ok && (by < 3))               hi1 = s4[(by + 1)*8];
      else if ((r_sew_q == 2'd3) && (by == 3)) hi1 = t4;
      else                                     hi1 = bfill[by];
      s5[by*8 +: 8] = bsh[by][0] ? {hi1, s4[by*8 + 1 +: 7]} : s4[by*8 +: 8];
    end

    sh32_vec_c = is_left_v ? bitrev32_by_sew(s5, r_sew_q) : s5;
  end

  // =========================================================================
  // 5. Ultra-Compact 1-Byte (8-bit) 16-Beat Permute Crossbar (16x Smaller LUTs!)
  //    Serves: VOP_SWIZZLE, VSLIDEUP/1UP, VSLIDEDOWN/1DOWN, VRGATHER, REPLACE
  // =========================================================================
  logic [7:0] perm8_vec_c;
  always_comb begin : comb_perm_xbar
`ifdef GOWIN_FPGA_FIT
    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0] shamt, vs1_w64;
    /* verilator lint_on UNUSEDSIGNAL */
`else
    logic [63:0] shamt, vs1_w64;
`endif
    logic [31:0] vs1_w32;
    logic [15:0] vs1_w16;
    logic [7:0]  sw_i, src3_b8;
    logic        sh_ovf;
    logic [4:0]  sh_clamped;
    logic [4:0]  nelems;
    logic [3:0]  by_v;
    logic [4:0]  elem_v, off_v, gi_v;
    logic [2:0]  sub_v;
    logic        active_v, gi_ovf;
    logic [3:0]  px_elem_v, px_idx_v;
    logic        px_zero_v, px_keep_v, px_sca_v, px_pack_v;
    logic        hi32_nz_v, hi16_nz_v, hi8_nz_v;

    shamt      = (r_form_q == 2'd2) ? {59'd0, r_scalar_q[4:0]} : r_scalar_q;
    sh_ovf     = (shamt[63:5] != 59'd0);
    sh_clamped = sh_ovf ? 5'd16 : shamt[4:0];
    unique case (r_sew_q)
      2'd0:    nelems = 5'd16;
      2'd1:    nelems = 5'd8;
      2'd2:    nelems = 5'd4;
      default: nelems = 5'd2;
    endcase

    by_v      = ex_beat_q;
`ifdef GOWIN_FPGA_FIT
    unique case (ex_beat_q[1:0])
      2'd0:    src3_b8 = sh_src3_w32_c[7:0];
      2'd1:    src3_b8 = sh_src3_w32_c[15:8];
      2'd2:    src3_b8 = sh_src3_w32_c[23:16];
      default: src3_b8 = sh_src3_w32_c[31:24];
    endcase
    vs1_w64   = sh_vs1_h64_c;
    vs1_w32   = sh_vs1_w32_c;
`else
    src3_b8   = byte_mux16(op_src3_q, by_v);
    vs1_w64   = ex_beat_q[3] ? op_vs1_q[127:64] : op_vs1_q[63:0];
    vs1_w32   = ex_beat_q[2] ? vs1_w64[63:32]   : vs1_w64[31:0];
`endif
    vs1_w16   = ex_beat_q[1] ? vs1_w32[31:16]   : vs1_w32[15:0];
    sw_i      = ex_beat_q[0] ? vs1_w16[15:8]    : vs1_w16[7:0];
    hi32_nz_v = |vs1_w64[63:32];
    hi16_nz_v = |vs1_w32[31:16];
    hi8_nz_v  = |vs1_w16[15:8];

    off_v     = 5'd0;
    gi_v      = sh_clamped;
    gi_ovf    = 1'b0;
    px_elem_v = 4'd0;
    px_idx_v  = by_v;
    px_pack_v = 1'b0;
    px_zero_v = 1'b0;
    px_keep_v = 1'b0;
    px_sca_v  = 1'b0;

    unique case (r_sew_q)
      2'd0:    begin elem_v = {1'b0, by_v};      sub_v = 3'd0;              end
      2'd1:    begin elem_v = {2'b0, by_v[3:1]}; sub_v = {2'b0, by_v[0]};   end
      2'd2:    begin elem_v = {3'b0, by_v[3:2]}; sub_v = {1'b0, by_v[1:0]}; end
      default: begin elem_v = {4'b0, by_v[3]};   sub_v = by_v[2:0];         end
    endcase

    active_v = (r_vstart_q[6:4] == 3'd0) && (elem_v[3:0] >= r_vstart_q[3:0]) &&
               ((r_vl_q[7:4] != 4'd0) || (elem_v[3:0] < r_vl_q[3:0])) &&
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
        px_elem_v = elem_v[3:0] - off_v[3:0];
        px_pack_v = 1'b1;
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
        px_elem_v = elem_v[3:0] + off_v[3:0];
        px_pack_v = 1'b1;
      end
    end else if (r_aux_class_q == 3'd5) begin
      if (r_aux_sub_q == 3'd0) begin
        unique case (r_sew_q)
          2'd0:    begin gi_ovf = (sw_i[7:4] != 4'd0);                                 gi_v = {1'b0, sw_i[3:0]};    end
          2'd1:    begin gi_ovf = hi8_nz_v || (vs1_w16[7:3] != 5'd0);                  gi_v = {2'd0, vs1_w16[2:0]}; end
          2'd2:    begin gi_ovf = hi16_nz_v || hi8_nz_v || (vs1_w32[7:2] != 6'd0);     gi_v = {3'd0, vs1_w32[1:0]}; end
          default: begin gi_ovf = hi32_nz_v || hi16_nz_v || hi8_nz_v || (|vs1_w64[7:1]); gi_v = {4'd0, vs1_w64[0]}; end
        endcase
      end
      if (!active_v) begin
        px_keep_v = 1'b1;
      end else if (gi_ovf || (gi_v >= nelems)) begin
        px_zero_v = 1'b1;
      end else begin
        px_elem_v = gi_v[3:0];
        px_pack_v = 1'b1;
      end
    end else begin
      if (elem_v[3:0] == r_vs1_q[3:0]) px_sca_v = 1'b1;
    end

    if (px_pack_v) begin
      unique case (r_sew_q)
        2'd0:    px_idx_v = px_elem_v;
        2'd1:    px_idx_v = {px_elem_v[2:0], sub_v[0]};
        2'd2:    px_idx_v = {px_elem_v[1:0], sub_v[1:0]};
        default: px_idx_v = {px_elem_v[0],   sub_v[2:0]};
      endcase
    end

    if (px_keep_v)      perm8_vec_c = src3_b8;
    else if (px_zero_v) perm8_vec_c = 8'd0;
    else if (px_sca_v)  perm8_vec_c = byte_mux8(r_scalar_q, sub_v);
    else                perm8_vec_c = byte_mux16(op_vs2_q, px_idx_v);
  end

  // =========================================================================
  // 6. Compact 3-Stage Pipelined 4x (17x17 -> 34b) Shared Hard-DSP Multiplier
  //    Shared between Integer Mul/MAC & IEEE-754 FP32/FP16/BF16 24x24 Mantissa!
  // =========================================================================
  logic         mul_a_sgn_c, mul_b_sgn_c, mul_is_high_c, mul_is_mac_c, mul_is_neg_c, mul_madd_c, mul_is_wide_c;
`ifdef GOWIN_FPGA_FIT
  logic [127:0] mul_addend_c;
`else
  logic [127:0] mul_src_a_c, mul_addend_c;
`endif

  assign mul_is_wide_c = !r_is_fp_q && (r_aux_class_q == 3'd0) && is_wide_mul_op(r_op_q);
  assign mul_a_sgn_c   = (r_op_q == VOP_MULH) || (r_op_q == VOP_MULHSU) ||
                         (r_op_q == VOP_WMACC) || (r_op_q == VOP_WMACCUS);
  assign mul_b_sgn_c   = (r_op_q == VOP_MULH) || (r_op_q == VOP_WMACC) || (r_op_q == VOP_WMACCSU);
  assign mul_is_high_c = (r_op_q == VOP_MULH) || (r_op_q == VOP_MULHU) || (r_op_q == VOP_MULHSU);
  assign mul_is_mac_c  = (r_op_q == VOP_MACC) || (r_op_q == VOP_NMSAC) || (r_op_q == VOP_MADD) || (r_op_q == VOP_NMSUB) || mul_is_wide_c;
  assign mul_is_neg_c  = (r_op_q == VOP_NMSAC) || (r_op_q == VOP_NMSUB);
  assign mul_madd_c    = (r_op_q == VOP_MADD)  || (r_op_q == VOP_NMSUB);
`ifndef GOWIN_FPGA_FIT
  assign mul_src_a_c   = mul_madd_c ? op_src3_q : op_vs2_q;
`endif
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

`ifdef GOWIN_FPGA_FIT
    w64_a = mul_madd_c ? sh_src3_h64_c : sh_vs2_h64_c;
    w64_b = (r_form_q != 2'd0) ? sca_splat64_c : sh_vs1_h64_c;
    w32_a = mul_madd_c ? sh_src3_w32_c : sh_vs2_w32_c;
    w32_b = (r_form_q != 2'd0) ? (mul_beat_q[0] ? sca_splat64_c[63:32] : sca_splat64_c[31:0]) : sh_vs1_w32_c;
`else
    w64_a = (!mul_is_wide_c && ((r_sew_q == 2'd3) ? mul_beat_q[2] : ((r_sew_q == 2'd1) ? mul_beat_q[0] : mul_beat_q[1])))
          ? mul_src_a_c[127:64] : mul_src_a_c[63:0];
    w64_b = (r_form_q != 2'd0)
          ? sca_splat64_c
          : ((!mul_is_wide_c && ((r_sew_q == 2'd3) ? mul_beat_q[2] : ((r_sew_q == 2'd1) ? mul_beat_q[0] : mul_beat_q[1])))
             ? op_vs1_q[127:64] : op_vs1_q[63:0]);
    w32_a = mul_beat_q[0] ? w64_a[63:32] : w64_a[31:0];
    w32_b = mul_beat_q[0] ? w64_b[63:32] : w64_b[31:0];
`endif

    unique case (mul_beat_q[1:0])
      2'd0:    begin qa = w64_a[31:0];  qb = w64_b[31:0];  qas = 1'b0;        qbs = 1'b0;        end
      2'd1:    begin qa = w64_a[31:0];  qb = w64_b[63:32]; qas = 1'b0;        qbs = mul_b_sgn_c; end
      2'd2:    begin qa = w64_a[63:32]; qb = w64_b[31:0];  qas = mul_a_sgn_c; qbs = 1'b0;        end
      default: begin qa = w64_a[63:32]; qb = w64_b[63:32]; qas = mul_a_sgn_c; qbs = mul_b_sgn_c; end
    endcase

    unique case (r_sew_q)
      2'd0: begin // 4x i8 lanes per beat (4 beats total)
        for (int k = 0; k < 4; k = k + 1) begin
          a8 = w32_a[k*8 +: 8];
          b8 = w32_b[k*8 +: 8];
          mul_ma_c[k] = $signed({{9{mul_a_sgn_c & a8[7]}}, a8});
          mul_mb_c[k] = $signed({{9{mul_b_sgn_c & b8[7]}}, b8});
        end
      end
      2'd1: begin // 4x i16 lanes per beat (single-width) or 2x i16->i32 lanes per beat (widening)
        if (mul_is_wide_c) begin
          for (int k = 0; k < 2; k = k + 1) begin
            a16 = w32_a[k*16 +: 16];
            b16 = w32_b[k*16 +: 16];
            mul_ma_c[k] = $signed({mul_a_sgn_c & a16[15], a16});
            mul_mb_c[k] = $signed({mul_b_sgn_c & b16[15], b16});
          end
        end else begin
          for (int k = 0; k < 4; k = k + 1) begin
            a16 = w64_a[k*16 +: 16];
            b16 = w64_b[k*16 +: 16];
            mul_ma_c[k] = $signed({mul_a_sgn_c & a16[15], a16});
            mul_mb_c[k] = $signed({mul_b_sgn_c & b16[15], b16});
          end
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

  // Stage M3 combinational lane MAC (ONE unified 64b segmented add/sub!) + 96b SEW=64 quadrant acc
  logic [127:0] mul_q64_next_c;
  logic [63:0]  mul_m3_w64_c;
  logic [7:0]   mul_m3_we16_c;
  always_comb begin : comb_mul_stage3
    logic [31:0] add32_v;
    logic [63:0] add64_v, mac_a64_v, mac_b64_v, mac_hi64_v, mac_sum64_v, mac_res64_v;
    logic [95:0] q64_add_b_v, q64_sum96_v;
    logic        c_in_v;
    logic [8:0]  b_sum_v;

    unique case (mul_beat3_q[1:0])
      2'd0:    add32_v = mul_addend_c[31:0];
      2'd1:    add32_v = mul_addend_c[63:32];
      2'd2:    add32_v = mul_addend_c[95:64];
      default: add32_v = mul_addend_c[127:96];
    endcase
    add64_v = (r_sew_q == 2'd3)
            ? (mul_beat3_q[2] ? mul_addend_c[127:64] : mul_addend_c[63:0])
            : (mul_beat3_q[0] ? mul_addend_c[127:64] : mul_addend_c[63:0]);

    q64_add_b_v    = (mul_beat3_q[1:0] == 2'd3)
                   ? {mul_u_66_q[63:0], 32'd0}
                   : {{30{mul_u_66_q[65]}}, mul_u_66_q};
    q64_sum96_v    = mul_q64_acc_q[127:32] + q64_add_b_v;
    mul_q64_next_c = (mul_beat3_q[1:0] == 2'd0)
                   ? {62'd0, mul_u_66_q}
                   : {q64_sum96_v, mul_q64_acc_q[31:0]};

    mul_m3_we16_c = 8'd0;
    if (mul_is_wide_c) begin
      mac_a64_v     = add64_v;
      mac_hi64_v    = 64'd0;
      mul_m3_we16_c = mul_v3_q ? (mul_beat3_q[0] ? 8'hF0 : 8'h0F) : 8'h00;
      unique case (r_sew_q)
        2'd0:    mac_b64_v = {mul_pp2_q[3][15:0], mul_pp2_q[2][15:0], mul_pp2_q[1][15:0], mul_pp2_q[0][15:0]};
        2'd1:    mac_b64_v = {mul_pp2_q[1][31:0], mul_pp2_q[0][31:0]};
        default: mac_b64_v = mul_u_66_q[63:0];
      endcase
    end else unique case (r_sew_q)
      2'd0: begin
        mac_a64_v  = {32'd0, add32_v};
        mac_b64_v  = {32'd0, mul_pp2_q[3][7:0],  mul_pp2_q[2][7:0],  mul_pp2_q[1][7:0],  mul_pp2_q[0][7:0]};
        mac_hi64_v = {32'd0, mul_pp2_q[3][15:8], mul_pp2_q[2][15:8], mul_pp2_q[1][15:8], mul_pp2_q[0][15:8]};
        if (mul_v3_q) begin
          unique case (mul_beat3_q[1:0])
            2'd0:    mul_m3_we16_c = 8'h03;
            2'd1:    mul_m3_we16_c = 8'h0C;
            2'd2:    mul_m3_we16_c = 8'h30;
            default: mul_m3_we16_c = 8'hC0;
          endcase
        end
      end
      2'd1: begin
        mac_a64_v     = add64_v;
        mac_b64_v     = {mul_pp2_q[3][15:0],  mul_pp2_q[2][15:0],  mul_pp2_q[1][15:0],  mul_pp2_q[0][15:0]};
        mac_hi64_v    = {mul_pp2_q[3][31:16], mul_pp2_q[2][31:16], mul_pp2_q[1][31:16], mul_pp2_q[0][31:16]};
        mul_m3_we16_c = mul_v3_q ? (mul_beat3_q[0] ? 8'hF0 : 8'h0F) : 8'h00;
      end
      2'd2: begin
        mac_a64_v  = {32'd0, add32_v};
        mac_b64_v  = {32'd0, mul_u_66_q[31:0]};
        mac_hi64_v = {32'd0, mul_u_66_q[63:32]};
        if (mul_v3_q) begin
          unique case (mul_beat3_q[1:0])
            2'd0:    mul_m3_we16_c = 8'h03;
            2'd1:    mul_m3_we16_c = 8'h0C;
            2'd2:    mul_m3_we16_c = 8'h30;
            default: mul_m3_we16_c = 8'hC0;
          endcase
        end
      end
      default: begin
        mac_a64_v     = add64_v;
        mac_b64_v     = mul_q64_next_c[63:0];
        mac_hi64_v    = mul_q64_next_c[127:64];
        mul_m3_we16_c = (mul_v3_q && (mul_beat3_q[1:0] == 2'd3))
                      ? (mul_beat3_q[2] ? 8'hF0 : 8'h0F)
                      : 8'h00;
      end
    endcase

    // ONE unified 64-bit byte-segmented add/sub across all SEW=8/16/32/64 & widening 2*SEW!
    c_in_v = mul_is_neg_c;
    for (int k = 0; k < 8; k = k + 1) begin
      logic [1:0] eff_sew_v;
      logic       seg_brk_v;
      logic [7:0] mb_k;
      eff_sew_v = mul_is_wide_c ? (r_sew_q + 2'd1) : r_sew_q;
      seg_brk_v = (k == 0) ||
                  (eff_sew_v == 2'd0) ||
                  ((eff_sew_v == 2'd1) && ((k & 1) == 0)) ||
                  ((eff_sew_v == 2'd2) && ((k & 3) == 0));
      mb_k    = mul_is_neg_c ? ~mac_b64_v[k*8 +: 8] : mac_b64_v[k*8 +: 8];
      b_sum_v = {1'b0, mac_a64_v[k*8 +: 8]} + {1'b0, mb_k} + {8'd0, (seg_brk_v ? mul_is_neg_c : c_in_v)};
      mac_sum64_v[k*8 +: 8] = b_sum_v[7:0];
      c_in_v                = b_sum_v[8];
    end

    mac_res64_v  = mul_is_high_c ? mac_hi64_v : (mul_is_mac_c ? mac_sum64_v : mac_b64_v);
    mul_m3_w64_c = (r_sew_q[0] || mul_is_wide_c) ? mac_res64_v : {mac_res64_v[31:0], mac_res64_v[31:0]};
  end

  // =========================================================================
  // 7. VMV / 4-Beat Sequential VREDSUM / LANE_EXTRACT Engine (Zero $mul/$shiftx!)
  // =========================================================================
  logic [127:0] aux_vec_res_c;
  logic [63:0]  aux_sca_res_c;
  logic         aux_has_sca_c;
  logic         aux_wr_vec_c;
  logic [63:0]  red_beat_add_c;

  always_comb begin : comb_aux_vpu
    logic [127:0] res_v;
    logic [63:0]  sca_v;
`ifdef GOWIN_FPGA_FIT
    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0]   lidx;
    /* verilator lint_on UNUSEDSIGNAL */
`else
    logic [3:0]   lidx;
`endif
    logic [7:0]   b8;
    logic [15:0]  h16;
    logic [31:0]  w32;
    logic [63:0]  d64;
    logic [9:0]   r8_v;
    logic [16:0]  r16_v;
`ifdef GOWIN_FPGA_FIT
    /* verilator lint_off UNUSEDSIGNAL */
    logic         h64_sel, h32_sel, h16_sel;
    /* verilator lint_on UNUSEDSIGNAL */
`else
    logic         h64_sel, h32_sel, h16_sel;
`endif

    b8   = 8'd0;  h16 = 16'd0; w32 = 32'd0; d64 = 64'd0;
    r8_v = 10'd0; r16_v = 17'd0;
    h64_sel = 1'b0; h32_sel = 1'b0; h16_sel = 1'b0;

    res_v         = op_src3_q;
    sca_v         = 64'd0;
    aux_has_sca_c = 1'b0;
    aux_wr_vec_c  = 1'b1;
    lidx          = r_scalar_q[3:0];

    // 4-beat sequential vredsum.vs reusing `ex_beat_q[1:0]` & `alu_vs2_w_c[31:0]`!
    red_beat_add_c = 64'd0;
    unique case (r_sew_q)
      2'd0: begin
        for (int i = 0; i < 4; i++) begin
          if (((r_vl_q[7:4] != 4'd0) || ({ex_beat_q[1:0], i[1:0]} < r_vl_q[3:0])) &&
              (!r_mask_en_q || v0_shadow_q[{3'd0, ex_beat_q[1:0], i[1:0]}]))
            r8_v = r8_v + {2'd0, alu_vs2_w_c[i*8 +: 8]};
        end
        red_beat_add_c = {54'd0, r8_v};
      end
      2'd1: begin
        for (int i = 0; i < 2; i++) begin
          if (((r_vl_q[7:4] != 4'd0) || ({1'b0, ex_beat_q[1:0], i[0]} < r_vl_q[3:0])) &&
              (!r_mask_en_q || v0_shadow_q[{4'd0, ex_beat_q[1:0], i[0]}]))
            r16_v = r16_v + {1'b0, alu_vs2_w_c[i*16 +: 16]};
        end
        red_beat_add_c = {47'd0, r16_v};
      end
      2'd2: begin
        if (((r_vl_q[7:4] != 4'd0) || ({2'd0, ex_beat_q[1:0]} < r_vl_q[3:0])) &&
            (!r_mask_en_q || v0_shadow_q[{5'd0, ex_beat_q[1:0]}]))
          red_beat_add_c = {32'd0, alu_vs2_w_c};
      end
      default: begin
        if (!ex_beat_q[1] && ((r_vl_q[7:4] != 4'd0) || ({3'd0, ex_beat_q[0]} < r_vl_q[3:0])) &&
            (!r_mask_en_q || v0_shadow_q[{6'd0, ex_beat_q[0]}]))
`ifdef GOWIN_FPGA_FIT
          red_beat_add_c = sh_vs2_h64_c;
`else
          red_beat_add_c = ex_beat_q[0] ? op_vs2_q[127:64] : op_vs2_q[63:0];
`endif
      end
    endcase

    if (r_is_fp_q && (r_op_q == VFOP_FMV)) begin
      res_v = (r_fp_fmt_q == FP_FMT_S) ? {4{r_scalar_q[31:0]}} : {8{r_scalar_q[15:0]}};
    end else unique case (r_aux_class_q)
      3'd1: begin // VMV / SPLAT (tail/vstart merge reuses shared `VST_MERGE`!)
        unique case (r_aux_sub_q)
          3'd0: begin // vmv.v.v / vmv1r.v
            res_v = op_vs1_q;
          end
          3'd1, 3'd2: begin // vmv.v.x / vmv.v.i / splat (reuses comb_sca_splat64 -> -192 LUTs!)
            res_v = {sca_splat64_c, sca_splat64_c};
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

      3'd6: begin // LANE_EXTRACT (nested 2:1 mux tree, zero $mul/$shiftx!)
        aux_has_sca_c = 1'b1;
        aux_wr_vec_c  = 1'b0;
`ifdef GOWIN_FPGA_FIT
        h16_sel = (r_sew_q == 2'd0) ? lidx[1] : lidx[0];
        d64     = sh_vs2_h64_c;
        w32     = sh_vs2_w32_c;
        h16     = h16_sel ? w32[31:16] : w32[15:0];
        b8      = lidx[0] ? h16[15:8]  : h16[7:0];
`else
        h64_sel = (r_sew_q == 2'd0) ? lidx[3] : ((r_sew_q == 2'd1) ? lidx[2] : ((r_sew_q == 2'd2) ? lidx[1] : lidx[0]));
        h32_sel = (r_sew_q == 2'd0) ? lidx[2] : ((r_sew_q == 2'd1) ? lidx[1] : lidx[0]);
        h16_sel = (r_sew_q == 2'd0) ? lidx[1] : lidx[0];
        d64     = h64_sel ? op_vs2_q[127:64] : op_vs2_q[63:0];
        w32     = h32_sel ? d64[63:32]       : d64[31:0];
        h16     = h16_sel ? w32[31:16]       : w32[15:0];
        b8      = lidx[0] ? h16[15:8]        : h16[7:0];
`endif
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
  // 7b. Disaggregated Dual-Lane IEEE-754 FP32 / FP16 / BF16 Engine + Shared
  //     Non-Blocking Radix-4 FDIV/FSQRT (`u_fp_lane0`, `u_fp_lane1`, `u_fp_divsqrt`)
  //     * Vector Lockstep Mode: 2 elements/cycle (`4xFP32` in 2 issue beats!)
  //     * Scalar Disaggregated Mode: 2 independent scalar ops/cyc (`4 FLOP/cyc`!)
  //     * Seamless automatic drain on mode switch with zero FPR/VRF clobber!
  // =========================================================================
  // Compact 64b Pair Extractor: shares ONE 2:1 64b mux per 128b operand for both
  // even (Lane 0) & odd (Lane 1) FP32/FP16/BF16 elements (cuts 6x 8:1 muxes in half!)
  function automatic logic [63:0] fp_pair_extract(input logic [127:0] vec,
                                                  input logic [1:0]   pair_beat,
                                                  input logic [1:0]   fmt);
    logic [63:0] w64;
    logic [31:0] w32;
    begin
      if (fmt == FP_FMT_S) begin
        w64             = pair_beat[0] ? vec[127:64] : vec[63:0];
        fp_pair_extract = w64;
      end else begin
        w64             = pair_beat[1] ? vec[127:64] : vec[63:0];
        w32             = pair_beat[0] ? w64[63:32]  : w64[31:0];
        fp_pair_extract = {16'd0, w32[31:16], 16'd0, w32[15:0]};
      end
    end
  endfunction

  function automatic logic [4:0] vfop_to_fop(input logic [5:0] vop);
    unique case (vop)
      VFOP_ADD:   vfop_to_fop = mcu_core_pkg::FOP_ADD;
      VFOP_SUB,
      VFOP_RSUB:  vfop_to_fop = mcu_core_pkg::FOP_SUB;
      VFOP_MUL:   vfop_to_fop = mcu_core_pkg::FOP_MUL;
      VFOP_MIN:   vfop_to_fop = mcu_core_pkg::FOP_MIN;
      VFOP_MAX:   vfop_to_fop = mcu_core_pkg::FOP_MAX;
      VFOP_SGNJ:  vfop_to_fop = mcu_core_pkg::FOP_SGNJ;
      VFOP_SGNJN: vfop_to_fop = mcu_core_pkg::FOP_SGNJN;
      VFOP_SGNJX: vfop_to_fop = mcu_core_pkg::FOP_SGNJX;
      VFOP_MFEQ:  vfop_to_fop = mcu_core_pkg::FOP_FEQ;
      VFOP_MFNE:  vfop_to_fop = mcu_core_pkg::FOP_FNE;
      VFOP_MFLT:  vfop_to_fop = mcu_core_pkg::FOP_FLT;
      VFOP_MFLE:  vfop_to_fop = mcu_core_pkg::FOP_FLE;
      VFOP_MFGT:  vfop_to_fop = mcu_core_pkg::FOP_FGT;
      VFOP_MFGE:  vfop_to_fop = mcu_core_pkg::FOP_FGE;
      VFOP_MACC,
      VFOP_MADD:  vfop_to_fop = mcu_core_pkg::FOP_MADD;
      VFOP_NMACC,
      VFOP_NMADD: vfop_to_fop = mcu_core_pkg::FOP_NMADD;
      VFOP_MSAC,
      VFOP_MSUB:  vfop_to_fop = mcu_core_pkg::FOP_MSUB;
      default:    vfop_to_fop = mcu_core_pkg::FOP_NMSUB; // VFOP_NMSAC / VFOP_NMSUB
    endcase
  endfunction

  function automatic logic fp_lane_active(
      input logic       is_p128,
      input logic [6:0] vstart,
      input logic [7:0] vl,
      input logic       mask_en,
      input logic [7:0] v0_lo,
      input logic [2:0] lane
  );
    fp_lane_active = is_p128 ||
                     (({5'd0, lane} >= {1'b0, vstart}) &&
                      ({5'd0, lane} < vl) &&
                      (!mask_en || v0_lo[lane]));
  endfunction

  wire       vec_fp_active_c = (vst_q == VST_FP_STREAM)   || (vst_q == VST_FP_DRAIN) ||
                               (vst_q == VST_FP_DS_ISSUE) || (vst_q == VST_FP_DS_WAIT);
  wire [1:0] fp_last_beat_c  = (r_fp_fmt_q == FP_FMT_S) ? 2'd1 : 2'd3;
  wire [2:0] fp_last_lane_c  = (r_fp_fmt_q == FP_FMT_S) ? 3'd3 : 3'd7;
  wire [1:0] fp_pair_beat_c  = (vst_q == VST_FP_DS_ISSUE) ? fp_lane_q[2:1] : fp_beat_q;
  wire [2:0] fp_lane_even_c  = {fp_pair_beat_c, 1'b0};
  wire [2:0] fp_lane_odd_c   = {fp_pair_beat_c, 1'b1};
  wire       fp_act_even_c   = fp_lane_active(r_is_packed128_q, r_vstart_q, r_vl_q, r_mask_en_q, v0_shadow_q[7:0], fp_lane_even_c);
  wire       fp_act_odd_c    = fp_lane_active(r_is_packed128_q, r_vstart_q, r_vl_q, r_mask_en_q, v0_shadow_q[7:0], fp_lane_odd_c);
  wire       fp_act_ds_c     = fp_lane_active(r_is_packed128_q, r_vstart_q, r_vl_q, r_mask_en_q, v0_shadow_q[7:0], fp_lane_q);

  // Vector operand extraction for even lane (Lane 0) and odd lane (Lane 1); DivSqrt shares even/odd muxes!
  logic [31:0] vec_l0_a_c, vec_l0_b_c, vec_l0_c_c;
  logic [31:0] vec_l1_a_c, vec_l1_b_c, vec_l1_c_c;
  logic [31:0] vec_ds_a_c, vec_ds_b_c;
  logic [4:0]  vec_fop_c;

  always_comb begin : comb_vec_fp_route
`ifndef GOWIN_FPGA_FIT
    logic [63:0] vs2_p, vs1_p, vd_p;
`endif
    logic [31:0] vs2_e, vs1_e, vd_e;
    logic [31:0] vs2_o, vs1_o, vd_o;
    logic [31:0] vs2_d, vs1_d, sca_el;

    sca_el = (r_fp_fmt_q == FP_FMT_S) ? r_scalar_q[31:0] : {16'd0, r_scalar_q[15:0]};

`ifdef GOWIN_FPGA_FIT
    vs2_e = (r_fp_fmt_q == FP_FMT_S) ? sh_vs2_w32_c
          : {16'd0, fp_lane_q[0] ? sh_vs2_w32_c[31:16]  : sh_vs2_w32_c[15:0]};
    vs1_e = (r_form_q == 2'd1) ? sca_el
          : ((r_fp_fmt_q == FP_FMT_S) ? sh_vs1_w32_c
                                      : {16'd0, fp_lane_q[0] ? sh_vs1_w32_c[31:16] : sh_vs1_w32_c[15:0]});
    vd_e  = (r_fp_fmt_q == FP_FMT_S) ? sh_src3_w32_c
          : {16'd0, fp_lane_q[0] ? sh_src3_w32_c[31:16] : sh_src3_w32_c[15:0]};
    vs2_o = 32'd0;
    vs1_o = 32'd0;
    vd_o  = 32'd0;
    vs2_d = vs2_e;
    vs1_d = vs1_e;
`else
    vs2_p = fp_pair_extract(op_vs2_q,  fp_pair_beat_c, r_fp_fmt_q);
    vs1_p = fp_pair_extract(op_vs1_q,  fp_pair_beat_c, r_fp_fmt_q);
    vd_p  = fp_pair_extract(op_src3_q, fp_pair_beat_c, r_fp_fmt_q);

    vs2_e = vs2_p[31:0];
    vs1_e = (r_form_q == 2'd1) ? sca_el : vs1_p[31:0];
    vd_e  = vd_p[31:0];

    vs2_o = vs2_p[63:32];
    vs1_o = (r_form_q == 2'd1) ? sca_el : vs1_p[63:32];
    vd_o  = vd_p[63:32];

    vs2_d = fp_lane_q[0] ? vs2_o : vs2_e;
    vs1_d = fp_lane_q[0] ? vs1_o : vs1_e;
`endif

    vec_fop_c = vfop_to_fop(r_op_q);

    // Default: vs2 = A, vs1 = B, vd = C (covers ADD/SUB/RSUB/MUL/MIN/MAX/SGNJ/CMP)
    vec_l0_a_c = vs2_e; vec_l0_b_c = vs1_e; vec_l0_c_c = vd_e;
    vec_l1_a_c = vs2_o; vec_l1_b_c = vs1_o; vec_l1_c_c = vd_o;

    unique case (r_op_q)
      VFOP_RSUB: begin
        vec_l0_a_c = vs1_e; vec_l0_b_c = vs2_e; vec_l0_c_c = vd_e;
        vec_l1_a_c = vs1_o; vec_l1_b_c = vs2_o; vec_l1_c_c = vd_o;
      end
      VFOP_MACC, VFOP_NMACC, VFOP_MSAC, VFOP_NMSAC: begin
        vec_l0_a_c = vs1_e; vec_l0_b_c = vs2_e; vec_l0_c_c = vd_e;
        vec_l1_a_c = vs1_o; vec_l1_b_c = vs2_o; vec_l1_c_c = vd_o;
      end
      VFOP_MADD, VFOP_NMADD, VFOP_MSUB, VFOP_NMSUB: begin
        vec_l0_a_c = vs1_e; vec_l0_b_c = vd_e;  vec_l0_c_c = vs2_e;
        vec_l1_a_c = vs1_o; vec_l1_b_c = vd_o;  vec_l1_c_c = vs2_o;
      end
      default: ;
    endcase

    if (r_op_q == VFOP_RDIV) begin
      vec_ds_a_c = vs1_d;
      vec_ds_b_c = vs2_d;
    end else begin
      vec_ds_a_c = vs2_d;
      vec_ds_b_c = vs1_d;
    end
  end

  // ---- Shared Lane 0 (`HAS_SCALAR_CVT=1`), Lane 1 (`HAS_SCALAR_CVT=0`), & DivSqrt ----
  // Tag: [15]=is_vec, [14:12]=v_lane, [11]=is_guest, [10]=dst_fp, [9]=mod_fs, [8:7]=dst_fmt, [6:2]=rd, [1:0]=0
  logic        l0_req_v_c, l1_req_v_c, ds_req_v_c;
  logic [4:0]  l0_req_op_c, l1_req_op_c;
  logic [1:0]  l0_req_sfmt_c, l0_req_dfmt_c, l1_req_sfmt_c, l1_req_dfmt_c, ds_req_fmt_c;
  logic [2:0]  l0_req_rm_c, l1_req_rm_c, ds_req_rm_c;
  logic [31:0] l0_req_a_c, l0_req_b_c, l0_req_c_c;
  logic [31:0] l1_req_a_c, l1_req_b_c, l1_req_c_c;
  logic [31:0] ds_req_a_c, ds_req_b_c;
  logic        ds_req_sqrt_c;
  logic [15:0] l0_req_tag_c, l1_req_tag_c, ds_req_tag_c;

  logic        l0_rsp_valid_w, l1_rsp_valid_w;
  logic [63:0] l0_rsp_data_w,  l1_rsp_data_w;
  logic [4:0]  l0_rsp_flags_w, l1_rsp_flags_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [15:0] l0_rsp_tag_w,   l1_rsp_tag_w, ds_rsp_tag_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        l0_busy_w,      l1_busy_w;

  logic        ds_req_ready_w, ds_rsp_valid_w, ds_rsp_ready_c, ds_busy_w;
  logic [31:0] ds_rsp_data_w;
  logic [4:0]  ds_rsp_flags_w;

  always_comb begin : comb_disagg_mux
    if (vec_fp_active_c) begin
`ifdef GOWIN_FPGA_FIT
      l0_req_v_c    = (vst_q == VST_FP_STREAM) && fp_act_ds_c;
      l0_req_op_c   = vec_fop_c;
      l0_req_sfmt_c = r_fp_fmt_q;
      l0_req_dfmt_c = r_fp_fmt_q;
      l0_req_rm_c   = r_frm_q;
      l0_req_a_c    = vec_l0_a_c;
      l0_req_b_c    = vec_l0_b_c;
      l0_req_c_c    = vec_l0_c_c;
      l0_req_tag_c  = {1'b1, fp_lane_q, 12'd0};

      l1_req_v_c    = 1'b0;
`else
      l0_req_v_c    = (vst_q == VST_FP_STREAM) && fp_act_even_c;
      l0_req_op_c   = vec_fop_c;
      l0_req_sfmt_c = r_fp_fmt_q;
      l0_req_dfmt_c = r_fp_fmt_q;
      l0_req_rm_c   = r_frm_q;
      l0_req_a_c    = vec_l0_a_c;
      l0_req_b_c    = vec_l0_b_c;
      l0_req_c_c    = vec_l0_c_c;
      l0_req_tag_c  = {1'b1, fp_lane_even_c, 12'd0};

      l1_req_v_c    = (vst_q == VST_FP_STREAM) && fp_act_odd_c;
`endif
      l1_req_op_c   = vec_fop_c;
      l1_req_sfmt_c = r_fp_fmt_q;
      l1_req_dfmt_c = r_fp_fmt_q;
      l1_req_rm_c   = r_frm_q;
      l1_req_a_c    = vec_l1_a_c;
      l1_req_b_c    = vec_l1_b_c;
      l1_req_c_c    = vec_l1_c_c;
      l1_req_tag_c  = {1'b1, fp_lane_odd_c, 12'd0};

      ds_req_v_c    = (vst_q == VST_FP_DS_ISSUE) && fp_act_ds_c;
      ds_req_sqrt_c = (r_op_q == VFOP_SQRT);
      ds_req_fmt_c  = r_fp_fmt_q;
      ds_req_rm_c   = r_frm_q;
      ds_req_a_c    = vec_ds_a_c;
      ds_req_b_c    = vec_ds_b_c;
      ds_req_tag_c  = {1'b1, fp_lane_q, 12'd0};
      ds_rsp_ready_c = (vst_q == VST_FP_DS_WAIT);
    end else begin
      l0_req_v_c    = sca0_req_i.valid;
      l0_req_op_c   = sca0_req_i.op;
      l0_req_sfmt_c = sca0_req_i.src_fmt;
      l0_req_dfmt_c = sca0_req_i.dst_fmt;
      l0_req_rm_c   = sca0_req_i.rm;
      l0_req_a_c    = sca0_req_i.a;
      l0_req_b_c    = sca0_req_i.b;
      l0_req_c_c    = sca0_req_i.c;
      l0_req_tag_c  = {1'b0, 3'd0, sca0_req_i.is_guest, sca0_req_i.dst_fp,
                       sca0_req_i.mod_fs, sca0_req_i.dst_fmt, sca0_req_i.rd, 2'd0};

      l1_req_v_c    = sca1_req_i.valid;
      l1_req_op_c   = sca1_req_i.op;
      l1_req_sfmt_c = sca1_req_i.src_fmt;
      l1_req_dfmt_c = sca1_req_i.dst_fmt;
      l1_req_rm_c   = sca1_req_i.rm;
      l1_req_a_c    = sca1_req_i.a;
      l1_req_b_c    = sca1_req_i.b;
      l1_req_c_c    = sca1_req_i.c;
      l1_req_tag_c  = {1'b0, 3'd0, sca1_req_i.is_guest, sca1_req_i.dst_fp,
                       sca1_req_i.mod_fs, sca1_req_i.dst_fmt, sca1_req_i.rd, 2'd0};

      ds_req_v_c    = scad_req_i.valid;
      ds_req_sqrt_c = scad_req_i.is_sqrt;
      ds_req_fmt_c  = scad_req_i.fmt;
      ds_req_rm_c   = scad_req_i.rm;
      ds_req_a_c    = scad_req_i.a;
      ds_req_b_c    = scad_req_i.b;
      ds_req_tag_c  = {1'b0, 3'd0, scad_req_i.is_guest, 1'b1, 1'b1,
                       scad_req_i.fmt, scad_req_i.rd, 2'd0};
      ds_rsp_ready_c = scad_rsp_ready_i;
    end
  end

  mcu_fp_lane #(
      .HAS_SCALAR_CVT (1'b1),
      .TAG_W          (16)
  ) u_fp_lane0 (
      .clk_i            (vpu_fp_clk_w),
      .rst_i            (rst_i),
      .s1_squash_i      (1'b0),
      .req_valid_i      (l0_req_v_c),
      .req_op_i         (l0_req_op_c),
      .req_src_fmt_i    (l0_req_sfmt_c),
      .req_dst_fmt_i    (l0_req_dfmt_c),
      .req_rm_i         (l0_req_rm_c),
      .req_a_i          (l0_req_a_c),
      .req_b_i          (l0_req_b_c),
      .req_c_i          (l0_req_c_c),
      .req_int_a_i      (sca0_req_i.int_a),
      .req_cvt_is64_i   (sca0_req_i.cvt_is64),
      .req_cvt_signed_i (sca0_req_i.cvt_signed),
      .req_nan_prop_i   (vec_fp_active_c ? r_is_packed128_q : sca0_req_i.is_guest),
      .req_tag_i        (l0_req_tag_c),
      .rsp_valid_o      (l0_rsp_valid_w),
      .rsp_data_o       (l0_rsp_data_w),
      .rsp_fflags_o     (l0_rsp_flags_w),
      .rsp_tag_o        (l0_rsp_tag_w),
      .busy_o           (l0_busy_w)
  );

`ifdef GOWIN_FPGA_FIT
  assign l1_rsp_valid_w = 1'b0;
  assign l1_rsp_data_w  = 64'd0;
  assign l1_rsp_flags_w = 5'd0;
  assign l1_rsp_tag_w   = 16'd0;
  assign l1_busy_w      = 1'b0;
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_fp_l1_w = |{sca_s1_squash_i, fp_last_beat_c, fp_act_even_c, fp_act_odd_c,
                          l1_req_v_c, l1_req_op_c, l1_req_sfmt_c, l1_req_dfmt_c, l1_req_rm_c,
                          l1_req_a_c, l1_req_b_c, l1_req_c_c, l1_req_tag_c};
  /* verilator lint_on UNUSEDSIGNAL */
`else
  mcu_fp_lane #(
      .HAS_SCALAR_CVT (1'b0),
      .TAG_W          (16)
  ) u_fp_lane1 (
      .clk_i            (vpu_fp_clk_w),
      .rst_i            (rst_i),
      .s1_squash_i      (sca_s1_squash_i && !vec_fp_active_c),
      .req_valid_i      (l1_req_v_c),
      .req_op_i         (l1_req_op_c),
      .req_src_fmt_i    (l1_req_sfmt_c),
      .req_dst_fmt_i    (l1_req_dfmt_c),
      .req_rm_i         (l1_req_rm_c),
      .req_a_i          (l1_req_a_c),
      .req_b_i          (l1_req_b_c),
      .req_c_i          (l1_req_c_c),
      .req_int_a_i      (64'd0),
      .req_cvt_is64_i   (1'b0),
      .req_cvt_signed_i (1'b0),
      .req_nan_prop_i   (vec_fp_active_c ? r_is_packed128_q : sca1_req_i.is_guest),
      .req_tag_i        (l1_req_tag_c),
      .rsp_valid_o      (l1_rsp_valid_w),
      .rsp_data_o       (l1_rsp_data_w),
      .rsp_fflags_o     (l1_rsp_flags_w),
      .rsp_tag_o        (l1_rsp_tag_w),
      .busy_o           (l1_busy_w)
  );
`endif

  mcu_fp_divsqrt #(
      .TAG_W (16)
  ) u_fp_divsqrt (
      .clk_i         (vpu_fp_clk_w),
      .rst_i         (rst_i),
      .flush_i       (sca_ds_flush_i && !vec_fp_active_c),
      .req_valid_i   (ds_req_v_c),
      .req_ready_o   (ds_req_ready_w),
      .req_is_sqrt_i (ds_req_sqrt_c),
      .req_fmt_i     (ds_req_fmt_c),
      .req_rm_i      (ds_req_rm_c),
      .req_a_i       (ds_req_a_c),
      .req_b_i       (ds_req_b_c),
      .req_tag_i     (ds_req_tag_c),
      .rsp_valid_o   (ds_rsp_valid_w),
      .rsp_ready_i   (ds_rsp_ready_c),
      .rsp_data_o    (ds_rsp_data_w),
      .rsp_fflags_o  (ds_rsp_flags_w),
      .rsp_tag_o     (ds_rsp_tag_w),
      .busy_o        (ds_busy_w)
  );

  // Disaggregated Scalar Response Unpacking & Status Outputs
  assign fp_pipe_busy_o    = l0_busy_w || l1_busy_w || ds_busy_w;
  assign sca_lanes_ready_o = !vec_fp_active_c;
  assign scad_ready_o      = !vec_fp_active_c && ds_req_ready_w;
  // Pure registered-state ICG activity gate (decoupled from np_lsu_stall_w-gated sca0/sca1/scad_req_i.valid;
  // native scalar FP fires require mstatus_fs_on_i == 1, vector FP fires run when vst_q != VST_IDLE,
  // and guest scalar FP fires are covered by pure-FF guest_fp_req_i)
  assign vpu_any_active_c  = (vst_q != VST_IDLE) || fp_pipe_busy_o || guest_fp_req_i;

  always_comb begin : comb_sca_rsp
    sca0_rsp_o          = '0;
    sca0_rsp_o.valid    = l0_rsp_valid_w && !l0_rsp_tag_w[15];
    sca0_rsp_o.data     = l0_rsp_data_w;
    sca0_rsp_o.fflags   = l0_rsp_flags_w;
    sca0_rsp_o.is_guest = l0_rsp_tag_w[11];
    sca0_rsp_o.dst_fp   = l0_rsp_tag_w[10];
    sca0_rsp_o.mod_fs   = l0_rsp_tag_w[9];
    sca0_rsp_o.dst_fmt  = l0_rsp_tag_w[8:7];
    sca0_rsp_o.rd       = l0_rsp_tag_w[6:2];

    sca1_rsp_o          = '0;
    sca1_rsp_o.valid    = l1_rsp_valid_w && !l1_rsp_tag_w[15];
    sca1_rsp_o.data     = l1_rsp_data_w;
    sca1_rsp_o.fflags   = l1_rsp_flags_w;
    sca1_rsp_o.is_guest = l1_rsp_tag_w[11];
    sca1_rsp_o.dst_fp   = l1_rsp_tag_w[10];
    sca1_rsp_o.mod_fs   = l1_rsp_tag_w[9];
    sca1_rsp_o.dst_fmt  = l1_rsp_tag_w[8:7];
    sca1_rsp_o.rd       = l1_rsp_tag_w[6:2];

    scad_rsp_o          = '0;
    scad_rsp_o.valid    = ds_rsp_valid_w && !ds_rsp_tag_w[15];
    scad_rsp_o.data     = ds_rsp_data_w;
    scad_rsp_o.fflags   = ds_rsp_flags_w;
    scad_rsp_o.is_guest = ds_rsp_tag_w[11];
    scad_rsp_o.fmt      = ds_rsp_tag_w[8:7];
    scad_rsp_o.rd       = ds_rsp_tag_w[6:2];
  end

  // =========================================================================
  // 8. RVV Mask / Tail / vstart Merge Combinational Helper (VST_MERGE)
  //    NOTE: For `VOP_MERGE`, `v0` is a source selector ONLY (NOT write-enable
  //    gating!), so ALL active body elements (`vstart <= i < vl`) write!
  // =========================================================================
  logic [127:0] merged_vec_c;
  wire          elem_mask_gate_c = r_mask_en_q && (r_is_fp_q || ((r_op_q != VOP_MERGE) && (r_aux_class_q != 3'd1)));
  always_comb begin : comb_rvv_merge
    logic [15:0] act16_v, be16_v, m16_v;
    logic        bypass_v, vs_lt16_v, vl_ge16_v;
    bypass_v  = r_is_packed128_q || (r_op_q == VOP_SWIZZLE) ||
                (r_aux_class_q == 3'd3) || (r_aux_class_q == 3'd4) ||
                (r_aux_class_q == 3'd5) || (r_aux_class_q == 3'd7);
    vs_lt16_v = (r_vstart_q[6:4] == 3'd0);
    vl_ge16_v = (r_vl_q[7:4] != 4'd0);
    for (int i = 0; i < 16; i = i + 1) begin
      act16_v[i] = vs_lt16_v && (4'(i) >= r_vstart_q[3:0]) &&
                   (vl_ge16_v || (4'(i) < r_vl_q[3:0])) &&
                   (!elem_mask_gate_c || v0_shadow_q[i]);
      m16_v[i]   = act16_v[i] ? raw_mask_q[i] : op_src3_q[i];
    end
    for (int b = 0; b < 16; b = b + 1) begin
      logic [1:0] eff_merge_sew_v;
      eff_merge_sew_v = mul_is_wide_c ? (r_sew_q + 2'd1) : r_sew_q;
      unique case (eff_merge_sew_v)
        2'd0:    be16_v[b] = act16_v[b];
        2'd1:    be16_v[b] = act16_v[b >> 1];
        2'd2:    be16_v[b] = act16_v[b >> 2];
        default: be16_v[b] = act16_v[b >> 3];
      endcase
      merged_vec_c[b*8 +: 8] = (bypass_v || (!raw_is_mask_q && be16_v[b]))
                             ? raw_vec_q[b*8 +: 8] : op_src3_q[b*8 +: 8];
    end
    if (!bypass_v && raw_is_mask_q) begin
      merged_vec_c[15:0] = m16_v;
    end
  end

  // =========================================================================
  // 9. Sequencer FSM
  // =========================================================================
  // Seamless Scalar <-> Vector mode switch: drain in-flight scalar FP pipe before starting Vector op!
  assign req_ready_o = (vst_q == VST_IDLE) && !fp_pipe_busy_o;

  wire req_is_wide_c      = !req_is_fp_i && (req_aux_class_i == 3'd0) && is_wide_mul_op(req_op_i);
  wire req_wide_illegal_c = req_is_wide_c && ((req_vsew_i > 3'd2) || !req_vlmul_i[2]);
  wire req_fp_illegal_c   = req_is_fp_i &&
                            ((req_fp_fmt_i == FP_FMT_D) || (req_vsew_i == 3'd0) ||
                             (req_vsew_i > 3'd3) || (req_frm_i >= 3'd5) ||
                             !is_fp_supported_op(req_op_i));
  wire req_any_illegal_c  = req_fp_illegal_c || req_wide_illegal_c || (req_vsew_i > 3'd3);

  function automatic vst_t next_exec_state(
      input logic       is_fp,
      input logic [2:0] aux_cls,
      input logic [5:0] op
  );
    if (is_fp)
      next_exec_state = (op == VFOP_FMV) ? VST_EX_AUX : (is_fp_divsqrt_op(op) ? VST_FP_DS_ISSUE : VST_FP_STREAM);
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

  // Opt-B2: Exact vl-bounded beat counts for MUL/MAC/WMACC & 32b ALU/SHIFT!
  function automatic logic [2:0] mul_beats_for_req(
      input logic [1:0] sew,
      input logic       is_wide,
      input logic [7:0] vl,
      input logic       is_p128
  );
    if (is_wide) begin
      unique case (sew)
        2'd0:    mul_beats_for_req = (vl <= 8'd4) ? 3'd0 : 3'd1; // 4x (8->16)/beat
        2'd1:    mul_beats_for_req = (vl <= 8'd2) ? 3'd0 : 3'd1; // 2x (16->32)/beat
        default: mul_beats_for_req = (vl <= 8'd1) ? 3'd0 : 3'd1; // 1x (32->64)/beat
      endcase
    end else if (is_p128) begin
      unique case (sew)
        2'd0:    mul_beats_for_req = 3'd3;
        2'd1:    mul_beats_for_req = 3'd1;
        2'd2:    mul_beats_for_req = 3'd3;
        default: mul_beats_for_req = 3'd7;
      endcase
    end else begin
      unique case (sew)
        2'd0:    mul_beats_for_req = (vl <= 8'd4) ? 3'd0 : (vl <= 8'd8) ? 3'd1 : (vl <= 8'd12) ? 3'd2 : 3'd3;
        2'd1:    mul_beats_for_req = (vl <= 8'd4) ? 3'd0 : 3'd1;
        2'd2:    mul_beats_for_req = (vl <= 8'd1) ? 3'd0 : (vl <= 8'd2) ? 3'd1 : (vl <= 8'd3)  ? 3'd2 : 3'd3;
        default: mul_beats_for_req = (vl <= 8'd1) ? 3'd3 : 3'd7;
      endcase
    end
  endfunction

  logic [1:0] ex_last_beat2_c;
  always_comb begin : comb_ex_last_beat2
    logic [3:0] last_el_v;
    last_el_v = (r_vl_q == 8'd0) ? 4'd0 : (r_vl_q[3:0] - 4'd1);
    if (r_is_packed128_q || (r_op_q == VOP_BITMASK)) begin
      ex_last_beat2_c = 2'd3;
    end else if (r_vl_q == 8'd0) begin
      ex_last_beat2_c = 2'd0;
    end else begin
      unique case (r_sew_q)
        2'd0:    ex_last_beat2_c = (r_vl_q >= 8'd16) ? 2'd3 : last_el_v[3:2];
        2'd1:    ex_last_beat2_c = (r_vl_q >= 8'd8)  ? 2'd3 : last_el_v[2:1];
        2'd2:    ex_last_beat2_c = (r_vl_q >= 8'd4)  ? 2'd3 : last_el_v[1:0];
        default: ex_last_beat2_c = (r_vl_q >= 8'd2)  ? 2'd3 : {last_el_v[0], 1'b1};
      endcase
    end
  end

  always_comb begin : comb_int_vrf_ctrl
    int_vrf_re_c    = 1'b0;
    int_vrf_raddr_c = 5'd0;
    int_vrf_we_c    = 1'b0;
    int_vrf_waddr_c = r_vd_q;
    int_vrf_wdata_c = raw_vec_q;

    unique case (vst_q)
      VST_IDLE: begin
        if (req_valid_i && !req_any_illegal_c) begin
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
      VST_MERGE: begin
        // Write merged_vec_c directly into VRF (removes 128b merged_vec_c mux on raw_vec_q -> -256 LUTs!)
        if (raw_wr_vec_q) begin
          int_vrf_we_c    = 1'b1;
          int_vrf_waddr_c = r_vd_q;
          int_vrf_wdata_c = merged_vec_c;
        end
      end
      VST_WB: begin
        if (wb_vec_en_q && !wb_illegal_q) begin
          int_vrf_we_c    = 1'b1;
          int_vrf_waddr_c = r_vd_q;
          int_vrf_wdata_c = raw_vec_q;
        end
      end
      default: ;
    endcase
  end

  // Unified Single-Port 64-bit Write Bus + 8-Slice 16b Enable for `raw_vec_q[127:0]`
  // Collapses ~20 partial bit-slice write muxes across FP/DS/ALU/SHIFT/PERM/MUL into ONE 64b bus!
  logic [63:0] raw_w64_c;
  logic [7:0]  raw_we16_c;
  logic [1:0]  raw_full_src_c; // 0: 64b partial bus, 1: aux_vec_res_c, 2: merged_vec_c, 3: red4 res_r

  always_comb begin : comb_raw_vec_wr
`ifdef GOWIN_FPGA_FIT
    logic        l0_vec_wr_v, alu_fix_mm_v, alu_fix_cmp_v;
    logic [31:0] alu_lo32_v;
    raw_w64_c        = 64'd0;
    raw_we16_c       = 8'd0;
    raw_full_src_c   = 2'd0;
    l0_vec_wr_v      = l0_rsp_valid_w && l0_rsp_tag_w[15] && !raw_is_mask_q;
`else
    logic        l0_vec_wr_v, l1_vec_wr_v, alu_fix_mm_v, alu_fix_cmp_v;
    logic [31:0] alu_lo32_v;
    raw_w64_c        = 64'd0;
    raw_we16_c       = 8'd0;
    raw_full_src_c   = 2'd0;
    l0_vec_wr_v      = l0_rsp_valid_w && l0_rsp_tag_w[15] && !raw_is_mask_q;
    l1_vec_wr_v      = l1_rsp_valid_w && l1_rsp_tag_w[15] && !raw_is_mask_q;
`endif
    alu_fix_mm_v     = (r_sew_q == 2'd3) && ex_beat_q[0] &&
                       ((r_op_q == VOP_MINU) || (r_op_q == VOP_MIN) ||
                        (r_op_q == VOP_MAXU) || (r_op_q == VOP_MAX));
    alu_fix_cmp_v    = (r_sew_q == 2'd3) && ex_beat_q[0] && r_is_cmp_q;
`ifdef GOWIN_FPGA_FIT
    alu_lo32_v       = alu_fix_mm_v
                     ? (alu_pick_a0_c ? sh_vs2_h64_c[31:0]
                                      : ((r_form_q == 2'd0) ? sh_vs1_h64_c[31:0] : sca_splat64_c[31:0]))
                     : alu32_vec_c;
`else
    alu_lo32_v       = alu_fix_mm_v
                     ? (alu_pick_a0_c ? (ex_beat_q[1] ? op_vs2_q[95:64] : op_vs2_q[31:0])
                                      : ((r_form_q == 2'd0) ? (ex_beat_q[1] ? op_vs1_q[95:64] : op_vs1_q[31:0])
                                                            : sca_splat64_c[31:0]))
                     : alu32_vec_c;
`endif

    unique case (vst_q)
      VST_FP_STREAM, VST_FP_DRAIN: begin
`ifdef GOWIN_FPGA_FIT
        if (r_fp_fmt_q == FP_FMT_S) begin
          raw_w64_c = {l0_rsp_data_w[31:0], l0_rsp_data_w[31:0]};
          if (l0_vec_wr_v) begin
            unique case (l0_rsp_tag_w[13:12])
              2'd0:    raw_we16_c = 8'h03;
              2'd1:    raw_we16_c = 8'h0C;
              2'd2:    raw_we16_c = 8'h30;
              default: raw_we16_c = 8'hC0;
            endcase
          end
        end else begin
          raw_w64_c = {4{l0_rsp_data_w[15:0]}};
          if (l0_vec_wr_v) raw_we16_c = 8'h01 << l0_rsp_tag_w[14:12];
        end
`else
        if (r_fp_fmt_q == FP_FMT_S) begin
          raw_w64_c = {l1_rsp_data_w[31:0], l0_rsp_data_w[31:0]};
          if (l0_vec_wr_v) raw_we16_c = raw_we16_c | (l0_rsp_tag_w[13] ? 8'h30 : 8'h03);
          if (l1_vec_wr_v) raw_we16_c = raw_we16_c | (l1_rsp_tag_w[13] ? 8'hC0 : 8'h0C);
        end else begin
          raw_w64_c = {l1_rsp_data_w[15:0], l0_rsp_data_w[15:0],
                       l1_rsp_data_w[15:0], l0_rsp_data_w[15:0]};
          if (l0_vec_wr_v) begin
            unique case (l0_rsp_tag_w[14:13])
              2'd0:    raw_we16_c[0] = 1'b1;
              2'd1:    raw_we16_c[2] = 1'b1;
              2'd2:    raw_we16_c[4] = 1'b1;
              default: raw_we16_c[6] = 1'b1;
            endcase
          end
          if (l1_vec_wr_v) begin
            unique case (l1_rsp_tag_w[14:13])
              2'd0:    raw_we16_c[1] = 1'b1;
              2'd1:    raw_we16_c[3] = 1'b1;
              2'd2:    raw_we16_c[5] = 1'b1;
              default: raw_we16_c[7] = 1'b1;
            endcase
          end
        end
`endif
      end

      VST_FP_DS_WAIT: begin
        if (ds_rsp_valid_w && ds_rsp_tag_w[15]) begin
          if (r_fp_fmt_q == FP_FMT_S) begin
            raw_w64_c = {ds_rsp_data_w, ds_rsp_data_w};
            unique case (fp_lane_q[1:0])
              2'd0:    raw_we16_c = 8'h03;
              2'd1:    raw_we16_c = 8'h0C;
              2'd2:    raw_we16_c = 8'h30;
              default: raw_we16_c = 8'hC0;
            endcase
          end else begin
            raw_w64_c  = {4{ds_rsp_data_w[15:0]}};
            raw_we16_c = 8'h01 << fp_lane_q;
          end
        end
      end

      VST_EX_ALU: begin
        raw_w64_c = {alu32_vec_c, alu_lo32_v};
        unique case (ex_beat_q[1:0])
          2'd0:    raw_we16_c = 8'h03;
          2'd1:    raw_we16_c = (alu_fix_mm_v || alu_fix_cmp_v) ? 8'h0F : 8'h0C;
          2'd2:    raw_we16_c = 8'h30;
          default: raw_we16_c = (alu_fix_mm_v || alu_fix_cmp_v) ? 8'hF0 : 8'hC0;
        endcase
      end

      VST_EX_SHIFT: begin
        raw_w64_c = {sh32_vec_c, sh32_vec_c};
        unique case (ex_beat_q[1:0])
          2'd0:    raw_we16_c = 8'h03;
          2'd1:    raw_we16_c = 8'h0C;
          2'd2:    raw_we16_c = 8'h30;
          default: raw_we16_c = 8'hC0;
        endcase
      end

      VST_EX_PERM: begin
        raw_w64_c  = {4{perm8_vec_c, perm_lo_q}};
        raw_we16_c = ex_beat_q[0] ? (8'h01 << ex_beat_q[3:1]) : 8'd0;
      end

      VST_EX_MUL1, VST_EX_MUL2, VST_EX_MUL3: begin
        raw_w64_c  = mul_m3_w64_c;
        raw_we16_c = mul_m3_we16_c;
      end

      VST_EX_AUX: begin
        if ((r_aux_class_q == 3'd1) || (r_is_fp_q && (r_op_q == VFOP_FMV))) raw_full_src_c = 2'd1;
      end

      VST_EX_RED4: begin
        raw_full_src_c = 2'd3;
      end

      default: ;
    endcase
  end

  // Reset-Free Write-Before-Read Datapath Registers (clean DFFE packing + DSP OREG absorption;
  // unified `raw_vec_q` doubles as WB staging register -> deletes redundant 128b `wb_vec_q`!)
  always_ff @(posedge clk_i) begin : ff_vpu_datapath
    logic [127:0] full128_v;
    full128_v = (raw_full_src_c == 2'd1) ? aux_vec_res_c : op_src3_q;
    if ((raw_full_src_c == 2'd3) && (r_vl_q != 8'd0)) begin
      unique case (r_sew_q)
        2'd0:    full128_v[7:0]  = red_p0_q[7:0];
        2'd1:    full128_v[15:0] = red_p0_q[15:0];
        2'd2:    full128_v[31:0] = red_p0_q[31:0];
        default: full128_v[63:0] = red_p0_q;
      endcase
    end

    // Unified Single-Port 64b-Bus + Full-128b Write into `raw_vec_q[127:0]`
    for (int h = 0; h < 8; h = h + 1) begin
      if ((raw_full_src_c != 2'd0) || raw_we16_c[h]) begin
        raw_vec_q[h*16 +: 16] <= (raw_full_src_c != 2'd0) ? full128_v[h*16 +: 16]
                                                          : raw_w64_c[(h & 3)*16 +: 16];
      end
    end

    // 4x (17x17 -> 34b) hard-DSP array for vector integer MUL/MAC (absorbs into MULTALU27X18 OREG!)
    if (vst_q == VST_EX_MUL1) begin
      for (int k = 0; k < 4; k = k + 1) begin
        mul_pp_q[k] <= mul_ma_c[k] * mul_mb_c[k];
      end
    end

    if ((vst_q == VST_EX_MUL1) || (vst_q == VST_EX_MUL2) || (vst_q == VST_EX_MUL3)) begin
      if (mul_v2_q) begin
        mul_u_66_q <= mul_u_66_c;
        for (int k = 0; k < 4; k = k + 1) mul_pp2_q[k] <= mul_pp_q[k][31:0];
      end
      if (mul_v3_q && (r_sew_q == 2'd3)) begin
        mul_q64_acc_q <= mul_q64_next_c;
      end
    end

    // Clean flat operand register loads (cuts 3x 128-bit nested FSM mux trees -> -380 LUTs!)
    if ((vst_q == VST_RD_VS2) ||
        ((vst_q == VST_IDLE) && req_valid_i && !req_any_illegal_c &&
         ((!req_is_fp_i && (req_aux_class_i == 3'd1) && ((req_aux_sub_i == 3'd1) || (req_aux_sub_i == 3'd2))) ||
          (req_is_fp_i && (req_op_i == VFOP_FMV))) &&
         !req_need_src3_i && (req_is_packed128_i || (req_vstart_i == 7'd0)))) begin
      op_vs2_q <= ((vst_q == VST_RD_VS2) && vrf_rd_valid_q) ? vrf_rdata_q : 128'd0;
    end
    if ((vst_q == VST_RD_VS1) ||
        ((vst_q == VST_RD_VS2) && !r_need_vs1_q) ||
        ((vst_q == VST_IDLE) && req_valid_i && !req_any_illegal_c &&
         ((!req_is_fp_i && (req_aux_class_i == 3'd1) && ((req_aux_sub_i == 3'd1) || (req_aux_sub_i == 3'd2))) ||
          (req_is_fp_i && (req_op_i == VFOP_FMV))) &&
         !req_need_src3_i && (req_is_packed128_i || (req_vstart_i == 7'd0)))) begin
      op_vs1_q <= ((vst_q == VST_RD_VS1) && vrf_rd_valid_q) ? vrf_rdata_q : 128'd0;
    end
    if ((vst_q == VST_RD_SRC3) ||
        ((vst_q == VST_RD_VS1) && !r_need_src3_q) ||
        ((vst_q == VST_RD_VS2) && !r_need_vs1_q && !r_need_src3_q) ||
        ((vst_q == VST_IDLE) && req_valid_i && !req_any_illegal_c &&
         ((!req_is_fp_i && (req_aux_class_i == 3'd1) && ((req_aux_sub_i == 3'd1) || (req_aux_sub_i == 3'd2))) ||
          (req_is_fp_i && (req_op_i == VFOP_FMV))) &&
         !req_need_src3_i && (req_is_packed128_i || (req_vstart_i == 7'd0)))) begin
      op_src3_q <= ((vst_q == VST_RD_SRC3) && vrf_rd_valid_q) ? vrf_rdata_q : 128'd0;
    end
    if ((vst_q == VST_IDLE) && req_valid_i) begin
      r_scalar_q <= req_scalar_i;
    end
    if ((vst_q == VST_EX_PERM) && !ex_beat_q[0]) begin
      perm_lo_q <= perm8_vec_c;
    end
    if ((vst_q == VST_EX_AUX) && (r_aux_class_q == 3'd2)) begin
      red_p0_q <= ((ex_beat_q[1:0] == 2'd0) ? op_vs1_q[63:0] : red_p0_q) + red_beat_add_c;
    end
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
      raw_mask_q       <= 16'd0;
      raw_is_mask_q    <= 1'b0;
      raw_has_sca_q    <= 1'b0;
      raw_sca_q        <= 64'd0;
      raw_wr_vec_q     <= 1'b0;
      ex_beat_q        <= 4'd0;
      seg_c64_q        <= 1'b0;
      seg_eq64_q       <= 1'b0;
      wb_vec_en_q      <= 1'b0;
      wb_scalar_q      <= 64'd0;
      wb_has_scalar_q  <= 1'b0;
      wb_illegal_q     <= 1'b0;
      wb_fp64_trap_q   <= 1'b0;
      wb_fflags_q      <= 5'd0;
      fp_beat_q        <= 2'd0;
      fp_lane_q        <= 3'd0;
      mul_beat_q       <= 3'd0;
      mul_last_q       <= 3'd0;
      mul_v2_q         <= 1'b0;
      mul_beat2_q      <= 3'd0;
      mul_v3_q         <= 1'b0;
      mul_beat3_q      <= 3'd0;
    end else begin
      // Capture Vector Lockstep Dual-Lane FP flags & compare mask from Lane 0 & Lane 1
      if ((vst_q == VST_FP_STREAM) || (vst_q == VST_FP_DRAIN)) begin
        logic l0_v_hit, l1_v_hit;
        l0_v_hit = l0_rsp_valid_w && l0_rsp_tag_w[15];
        l1_v_hit = l1_rsp_valid_w && l1_rsp_tag_w[15];
        if (l0_v_hit || l1_v_hit) begin
          wb_fflags_q <= wb_fflags_q |
                         (l0_v_hit ? l0_rsp_flags_w : 5'd0) |
                         (l1_v_hit ? l1_rsp_flags_w : 5'd0);
        end
        if (l0_v_hit && raw_is_mask_q) begin
`ifdef GOWIN_FPGA_FIT
          raw_mask_q[{1'b0, l0_rsp_tag_w[14:12]}] <= l0_rsp_data_w[0];
`else
          unique case (l0_rsp_tag_w[14:12])
            3'd0:    raw_mask_q[0] <= l0_rsp_data_w[0];
            3'd2:    raw_mask_q[2] <= l0_rsp_data_w[0];
            3'd4:    raw_mask_q[4] <= l0_rsp_data_w[0];
            default: raw_mask_q[6] <= l0_rsp_data_w[0];
          endcase
`endif
        end
        if (l1_v_hit && raw_is_mask_q) begin
          unique case (l1_rsp_tag_w[14:12])
            3'd1:    raw_mask_q[1] <= l1_rsp_data_w[0];
            3'd3:    raw_mask_q[3] <= l1_rsp_data_w[0];
            3'd5:    raw_mask_q[5] <= l1_rsp_data_w[0];
            default: raw_mask_q[7] <= l1_rsp_data_w[0];
          endcase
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
            mul_beat_q       <= 3'd0;
            mul_last_q       <= mul_beats_for_req(req_vsew_i[1:0], req_is_wide_c, req_vl_i, req_is_packed128_i);
            mul_v2_q         <= 1'b0;
            mul_v3_q         <= 1'b0;
            wb_fflags_q      <= 5'd0;
            fp_beat_q        <= 2'd0;
            fp_lane_q        <= 3'd0;
            ex_beat_q        <= 4'd0;
            seg_c64_q        <= 1'b0;
            seg_eq64_q       <= 1'b0;
            if (req_is_fp_i) begin
              raw_is_mask_q <= is_fp_cmp_op(req_op_i);
              raw_has_sca_q <= 1'b0;
              raw_sca_q     <= 64'd0;
              raw_wr_vec_q  <= 1'b1;
            end
            if (req_any_illegal_c) begin
              wb_vec_en_q     <= 1'b0;
              wb_has_scalar_q <= 1'b0;
              wb_illegal_q    <= 1'b1;
              wb_fp64_trap_q  <= req_is_fp_i && (req_fp_fmt_i == FP_FMT_D);
              vst_q           <= VST_WB;
            end else if (((!req_is_fp_i && (req_aux_class_i == 3'd1) && ((req_aux_sub_i == 3'd1) || (req_aux_sub_i == 3'd2))) ||
                          (req_is_fp_i && (req_op_i == VFOP_FMV))) &&
                         !req_need_src3_i && (req_is_packed128_i || (req_vstart_i == 7'd0))) begin
              vst_q     <= VST_EX_AUX;
            end else begin
              vst_q <= VST_RD_VS2;
            end
          end
        end

        VST_RD_VS2: begin
          if (r_need_vs1_q) begin
            vst_q <= VST_RD_VS1;
          end else if (r_need_src3_q) begin
            vst_q    <= VST_RD_SRC3;
          end else begin
            vst_q     <= next_exec_state(r_is_fp_q, r_aux_class_q, r_op_q);
          end
        end

        VST_RD_VS1: begin
          if (r_need_src3_q) begin
            vst_q <= VST_RD_SRC3;
          end else begin
            vst_q     <= next_exec_state(r_is_fp_q, r_aux_class_q, r_op_q);
          end
        end

        VST_RD_SRC3: begin
          vst_q     <= next_exec_state(r_is_fp_q, r_aux_class_q, r_op_q);
        end

        VST_EX_ALU: begin
          logic [15:0] next_mask_v, next_bm_v;
          next_mask_v = (ex_beat_q[1:0] == 2'd0) ? 16'd0 : raw_mask_q;
          next_bm_v   = (ex_beat_q[1:0] == 2'd0) ? 16'd0 : raw_sca_q[15:0];

          if (ex_beat_q[1:0] == 2'd0) begin
            raw_is_mask_q <= alu_is_mask_c;
            raw_has_sca_q <= alu_has_sca_c;
            raw_wr_vec_q  <= !alu_has_sca_c;
          end

          if (!ex_beat_q[0]) begin
            seg_c64_q  <= seg_cout_c[3];
            seg_eq64_q <= seg_eq32_c;
          end

          unique case (r_sew_q)
            2'd0: begin
              unique case (ex_beat_q[1:0])
                2'd0:    begin next_mask_v[3:0]   = alu32_mask_c;      next_bm_v[3:0]   = alu32_bm_c;      end
                2'd1:    begin next_mask_v[7:4]   = alu32_mask_c;      next_bm_v[7:4]   = alu32_bm_c;      end
                2'd2:    begin next_mask_v[11:8]  = alu32_mask_c;      next_bm_v[11:8]  = alu32_bm_c;      end
                default: begin next_mask_v[15:12] = alu32_mask_c;      next_bm_v[15:12] = alu32_bm_c;      end
              endcase
            end
            2'd1: begin
              unique case (ex_beat_q[1:0])
                2'd0:    begin next_mask_v[1:0] = alu32_mask_c[1:0];   next_bm_v[1:0] = alu32_bm_c[1:0];   end
                2'd1:    begin next_mask_v[3:2] = alu32_mask_c[1:0];   next_bm_v[3:2] = alu32_bm_c[1:0];   end
                2'd2:    begin next_mask_v[5:4] = alu32_mask_c[1:0];   next_bm_v[5:4] = alu32_bm_c[1:0];   end
                default: begin next_mask_v[7:6] = alu32_mask_c[1:0];   next_bm_v[7:6] = alu32_bm_c[1:0];   end
              endcase
            end
            2'd2: begin
              next_mask_v[{2'd0, ex_beat_q[1:0]}] = alu32_mask_c[0];
              next_bm_v[{2'd0, ex_beat_q[1:0]}]   = alu32_bm_c[0];
            end
            default: begin
              if (ex_beat_q[0]) begin
                next_mask_v[{3'd0, ex_beat_q[1]}] = alu32_mask_c[0];
                next_bm_v[{3'd0, ex_beat_q[1]}]   = alu32_bm_c[0];
              end
            end
          endcase

          raw_mask_q <= next_mask_v;
          raw_sca_q  <= {48'd0, next_bm_v};

          if (ex_beat_q[1:0] == ex_last_beat2_c) begin
            ex_beat_q <= 4'd0;
            vst_q     <= VST_MERGE;
          end else begin
            ex_beat_q <= ex_beat_q + 4'd1;
          end
        end

        VST_EX_SHIFT: begin
          if (ex_beat_q[1:0] == 2'd0) begin
            raw_mask_q    <= 16'd0;
            raw_is_mask_q <= 1'b0;
            raw_has_sca_q <= 1'b0;
            raw_sca_q     <= 64'd0;
            raw_wr_vec_q  <= 1'b1;
          end
          if (ex_beat_q[1:0] == ex_last_beat2_c) begin
            ex_beat_q <= 4'd0;
            vst_q     <= VST_MERGE;
          end else begin
            ex_beat_q <= ex_beat_q + 4'd1;
          end
        end

        VST_EX_PERM: begin
          if (ex_beat_q == 4'd15) begin
            raw_is_mask_q <= 1'b0;
            raw_has_sca_q <= 1'b0;
            raw_sca_q     <= 64'd0;
            raw_wr_vec_q  <= 1'b1;
            ex_beat_q     <= 4'd0;
            vst_q         <= VST_MERGE;
          end else begin
            ex_beat_q <= ex_beat_q + 4'd1;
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

          // Stage M2: control advance (mul_u_66_q & mul_pp2_q captured in reset-free ff_vpu_datapath)
          mul_v3_q    <= mul_v2_q;
          mul_beat3_q <= mul_beat2_q;
          if (vst_q == VST_EX_MUL2) begin
            vst_q <= VST_EX_MUL3;
          end

          // Stage M3: Compact beat-wise lane MAC directly into unified `raw_vec_q`!
          if (mul_v3_q && (vst_q == VST_EX_MUL3)) begin
            raw_mask_q    <= 16'd0;
            raw_is_mask_q <= 1'b0;
            raw_has_sca_q <= 1'b0;
            raw_sca_q     <= 64'd0;
            raw_wr_vec_q  <= 1'b1;
            vst_q         <= VST_MERGE;
          end
        end

        VST_EX_AUX: begin
          if (r_aux_class_q == 3'd2) begin
            if (ex_beat_q[1:0] == 2'd3) begin
              ex_beat_q <= 4'd0;
              vst_q     <= VST_EX_RED4;
            end else begin
              ex_beat_q <= ex_beat_q + 4'd1;
            end
          end else if (((r_aux_class_q == 3'd1) && (r_aux_sub_q <= 3'd2)) ||
                       (r_is_fp_q && (r_op_q == VFOP_FMV))) begin
            raw_mask_q    <= 16'd0;
            raw_is_mask_q <= 1'b0;
            raw_has_sca_q <= 1'b0;
            raw_sca_q     <= 64'd0;
            raw_wr_vec_q  <= 1'b1;
            vst_q         <= VST_MERGE;
          end else begin
            wb_vec_en_q     <= aux_wr_vec_c;
            wb_scalar_q     <= aux_sca_res_c;
            wb_has_scalar_q <= aux_has_sca_c;
            wb_illegal_q    <= 1'b0;
            wb_fp64_trap_q  <= 1'b0;
            vst_q           <= VST_WB;
          end
        end

        VST_EX_RED4: begin
          wb_vec_en_q     <= 1'b1;
          wb_scalar_q     <= 64'd0;
          wb_has_scalar_q <= 1'b0;
          wb_illegal_q    <= 1'b0;
          wb_fp64_trap_q  <= 1'b0;
          vst_q           <= VST_WB;
        end

        // ---- Dual-Lane Vector FP Lockstep Streaming (2 elems/cyc!) ----
        VST_FP_STREAM: begin
`ifdef GOWIN_FPGA_FIT
          if (fp_lane_q == fp_last_lane_c) begin
            vst_q <= VST_FP_DRAIN;
          end else begin
            fp_lane_q <= fp_lane_q + 3'd1;
          end
`else
          if (fp_beat_q == fp_last_beat_c) begin
            vst_q <= VST_FP_DRAIN;
          end else begin
            fp_beat_q <= fp_beat_q + 2'd1;
          end
`endif
        end

        VST_FP_DRAIN: begin
          if (!l0_busy_w && !l1_busy_w) begin
            vst_q <= VST_MERGE;
          end
        end

        // ---- Shared Radix-4 Vector FDIV / VFRDIV / VFSQRT Sequencer ----
        VST_FP_DS_ISSUE: begin
          if (!fp_act_ds_c) begin
            if (fp_lane_q == fp_last_lane_c) begin
              vst_q <= VST_MERGE;
            end else begin
              fp_lane_q <= fp_lane_q + 3'd1;
            end
          end else if (ds_req_ready_w) begin
            vst_q <= VST_FP_DS_WAIT;
          end
        end

        VST_FP_DS_WAIT: begin
          if (ds_rsp_valid_w && ds_rsp_tag_w[15]) begin
            wb_fflags_q <= wb_fflags_q | ds_rsp_flags_w;
            if (fp_lane_q == fp_last_lane_c) begin
              vst_q <= VST_MERGE;
            end else begin
              fp_lane_q <= fp_lane_q + 3'd1;
              vst_q     <= VST_FP_DS_ISSUE;
            end
          end
        end

        VST_MERGE: begin
          // Opt-B1: VRF write already occurs directly in VST_MERGE; complete immediately without dead VST_WB cycle!
          vst_q <= VST_IDLE;
        end

        VST_WB: begin
          vst_q <= VST_IDLE;
        end

        default: vst_q <= VST_IDLE;
      endcase
    end
  end

  wire rsp_from_merge_c   = (vst_q == VST_MERGE);
  assign rsp_valid_o      = (vst_q == VST_WB) || rsp_from_merge_c;
  assign rsp_illegal_o    = rsp_from_merge_c ? 1'b0          : wb_illegal_q;
  assign rsp_fp64_trap_o  = rsp_from_merge_c ? 1'b0          : wb_fp64_trap_q;
  assign rsp_has_scalar_o = rsp_from_merge_c ? raw_has_sca_q : wb_has_scalar_q;
  assign rsp_scalar_o     = rsp_from_merge_c ? raw_sca_q     : wb_scalar_q;
  assign rsp_fflags_o     = wb_fflags_q;
  assign rsp_vxsat_o      = 1'b0;

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_vpu_vlmul_w = &{1'b0, req_vlmul_i[1:0]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_vpu_128

`default_nettype wire
`endif // MCU_VPU_128_SV_
