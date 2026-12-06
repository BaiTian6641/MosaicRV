// ============================================================================
// mosaic_vpu_pipe128 -- Wave 15A High-Fmax Pipelined 1x/2x128-bit RVV 1.0 &
// Wasm-v128 VPU (No Independent FP64 Array; Native 4x 24x24 FP32/FP16/BF16 +
// Shared 2-Phase Split FP64 or Optional Trap)
//
// Architecture:
//   * Parameterized `VPU_LANES = 1 | 2` (128b/cyc or 256b/cyc), `VLEN = 128 | 256 | 512`,
//     `ELEN = 64`, `VEC_FP64_MODE = 1` (default 2-phase split) | `0` (trap).
//   * High-Fmax Slim Integer SIMD (`SEW = 8 / 16 / 32 / 64`, `II = 1.00`):
//       - Split 2-stage carry-segmented 128b ALU (EX1 16x8b KS adder -> EX2
//         sat/avg/cmp/minmax/abs) with zero redundant EX0 ALU operand copies.
//       - Single shared 6-stage segmented 128b right-shift/rotate barrel
//         shifter split EX1 (bitrev + sh32/16/8) -> EX2 (sh4/2/1 + bitrev).
//       - Zvbb unary bit-manipulation + Wasm `v128` bitselect/swizzle/shuffle.
//       - 2-stage `16x (17x17)` SIMD mul/MAC with quadrant carry-save reuse
//         for `SEW = 64` (zero 16-input 128b Wallace tree bloat).
//   * Native `4x` Compact 24x24 `FP32 / FP16 (Zvfh) / BF16 (Zvfbfmin/Zvfbfwma)`
//     7-stage lockstep `II = 1.00` FMA pipeline per 128b lane (`II = 1.00` for
//     FP32, Wasm `f32x4`, `vfwmaccbf16`, `wcvt/ncvt sew=1`; `II = 2.00` for
//     8x FP16/BF16) + 1x compact 27-bit restoring DIV/SQRT per lane.
//   * `VEC_FP64_MODE = 0` (`TRAP`): ZERO FP64 hardware in the VPU; any FP64
//     vector op raises `fp64_trap_o` & `rsp_illegal_o` with zero VRF writes.
//   * `VEC_FP64_MODE = 1` (`SPLIT_2PHASE`): ZERO independent per-lane FP64
//     arrays; ONE compact 1x-per-VPU shared 53-bit AUX engine (`1x 18x18` split
//     mul + shared 54b CPA / 108b align / 57b DIV-SQRT) with registered
//     `f32_to_f64_exact` pre-stage and 1-element/phase micro-sequencer (2
//     phases L1, 4 phases L2), 100% IEEE-754 bit-exact with lossless backpressure.
//   * Optional built-in reset-free `2R1W` `$mem_v2` VRF SRAM (`INTERNAL_VRF=1`).
//   * Zero `$mod`/`$div`/`$dlatch`; strict Verilator `-Wall` and `slang-tidy`
//     `[RegisterHasNoReset]` clean; Sky130HD `nand2_1`/`a21oi_1` DE hygiene.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

module mosaic_vpu_pipe128 #(
    parameter int unsigned VPU_LANES     = 1,    // 1 (128b/cyc) or 2 (256b/cyc)
    parameter int unsigned VLEN          = 128,  // Architectural VLEN (128, 256, or 512)
    parameter int unsigned ELEN          = 64,   // Maximum element width (64b)
    parameter bit          INTERNAL_VRF  = 1'b1, // 1: reset-free 2R1W $mem_v2 VRF SRAM
    /* verilator lint_off UNUSEDPARAM */
    parameter bit          FAST_DIV_SQRT = 1'b0, // Backward-compatible parameter
    parameter bit          PIPE_FMA      = 1'b1, // Backward-compatible parameter
    /* verilator lint_on UNUSEDPARAM */
    parameter int unsigned VEC_FP64_MODE = 1,    // 0: TRAP (zero FP64 HW); 1: SPLIT_2PHASE (1 shared FP64)
    parameter int unsigned DATA_W        = VPU_LANES * 128,
    parameter int unsigned MASK_W        = VPU_LANES * 16,
    parameter int unsigned VL_W          = $clog2(VLEN) + 1,
    parameter int unsigned IDX_W         = $clog2(VLEN)
) (
    input  logic                clk_i,
    input  logic                rst_i,
    input  logic                flush_i,

    // --------------------------------------------------- Issue / Request Channel
    input  logic                req_valid_i,
    output logic                req_ready_o,
    input  logic                req_is_fp_i,       // 0: Int/Zvbb/Wasm-Int; 1: FP/Zvfh/Zvfbfwma/Wasm-FP
    input  logic                req_is_wasm_i,     // 1: Wasm v128 lane-mask & Wasm semantics
    input  logic [1:0]          req_fp_fmt_i,      // 0:FP64(D), 1:FP32(S), 2:FP16(Zvfh), 3:BF16(Zvfbf*)
    input  logic [5:0]          req_op_i,          // VOP_* (int) or VFOP_* (fp)
    input  logic [1:0]          req_form_i,        // 0:VV, 1:VX/VF (scalar), 2:VI (imm), 3:WV/WX
    input  logic [2:0]          req_vsew_i,        // 0:SEW8, 1:SEW16, 2:SEW32, 3:SEW64
    input  logic                req_vta_i,         // tail agnostic (1 -> all-ones)
    input  logic                req_vma_i,         // mask agnostic (1 -> all-ones)
    input  logic [1:0]          req_vxrm_i,        // fixed-point rounding mode (0:rnu,1:rne,2:rdn,3:rod)
    input  logic [2:0]          req_frm_i,         // FP rounding mode (0:RNE..4:RMM)
    input  logic [VL_W-1:0]     req_vl_i,          // vector length (elements, up to VLEN)
    input  logic [IDX_W-1:0]    req_vstart_i,      // start element index (0..VLEN-1)
    input  logic [IDX_W-1:0]    req_elem_base_i,   // starting logical element index of lane 0
    input  logic                req_mask_en_i,     // 1: masked execution using mask bits
    input  logic                req_use_vrf_i,     // 1: read/write internal 2R1W VRF SRAM (when INTERNAL_VRF=1)
    input  logic [4:0]          req_vd_i,
    input  logic [4:0]          req_vs1_i,
    input  logic [4:0]          req_vs2_i,
    input  logic [63:0]         req_scalar_i,      // scalar / immediate operand for VX/VF/VI
    input  logic [DATA_W-1:0]   req_vs2_data_i,    // direct operand A / vs2 (when !req_use_vrf_i)
    input  logic [DATA_W-1:0]   req_vs1_data_i,    // direct operand B / vs1 (when !req_use_vrf_i)
    input  logic [DATA_W-1:0]   req_vd_old_data_i, // direct old vd / 3rd operand (MAC/FMA/bitselect/shuffle)
    input  logic [MASK_W-1:0]   req_mask_i,        // direct mask bits (1 bit per byte slot)
    input  logic [7:0]          req_tag_i,

    // ----------------------------------------- External VRF Access (when INTERNAL_VRF=1)
    input  logic                vrf_ext_wr_en_i,
    input  logic [4:0]          vrf_ext_wr_addr_i,
    input  logic [127:0]        vrf_ext_wr_data_i,
    input  logic                vrf_ext_rd_en_i,
    input  logic [4:0]          vrf_ext_rd_addr_i,
    output logic                vrf_ext_rd_valid_o,
    output logic [127:0]        vrf_ext_rd_data_o,

    // --------------------------------------------------- Response Channel
    output logic                rsp_valid_o,
    input  logic                rsp_ready_i,
    output logic [DATA_W-1:0]   rsp_data_o,
    output logic [MASK_W-1:0]   rsp_mask_o,
    output logic                rsp_is_mask_o,
    output logic [4:0]          rsp_fflags_o,
    output logic                rsp_vxsat_o,
    output logic                rsp_illegal_o,
    output logic                fp64_trap_o,       // 1 on SEW=64 FP vector trap when VEC_FP64_MODE==0
    output logic [7:0]          rsp_tag_o,
    output logic [4:0]          rsp_vd_o,

    // --------------------------------------------------- Status & Perf Counters
    output logic                o_busy_o,
    output logic [31:0]         o_issue_cnt_o,
    output logic [31:0]         o_retire_cnt_o,
    output logic [31:0]         o_fpu_issue_cnt_o,
    output logic [7:0]          o_fpu_latency_o
);

  localparam int unsigned DIFF_W = VL_W + 1; // Signed difference width (9/10/11 for VLEN=128/256/512)

  generate
    if (!((VPU_LANES == 1) || (VPU_LANES == 2))) begin : g_bad_lanes
      $error("mosaic_vpu_pipe128: VPU_LANES must be 1 or 2");
    end
    if (!((VLEN == 128) || (VLEN == 256) || (VLEN == 512)) || (ELEN != 64)) begin : g_bad_vlen
      $error("mosaic_vpu_pipe128: VLEN must be 128, 256, or 512 and ELEN must be 64");
    end
    if (!((VEC_FP64_MODE == 0) || (VEC_FP64_MODE == 1))) begin : g_bad_fp64_mode
      $error("mosaic_vpu_pipe128: VEC_FP64_MODE must be 0 or 1");
    end
  endgenerate

`ifndef SYNTHESIS
  // Parameter sanity guards (simulation time)
  initial begin
    assert ((VPU_LANES == 1) || (VPU_LANES == 2))
      else $fatal(1, "mosaic_vpu_pipe128: VPU_LANES must be 1 or 2");
    assert (((VLEN == 128) || (VLEN == 256) || (VLEN == 512)) && (ELEN == 64))
      else $fatal(1, "mosaic_vpu_pipe128: VLEN in {128,256,512}, ELEN=64 required");
    assert ((VEC_FP64_MODE == 0) || (VEC_FP64_MODE == 1))
      else $fatal(1, "mosaic_vpu_pipe128: VEC_FP64_MODE must be 0 or 1");
  end
`endif

  // ==========================================================================
  // 1. Operation Encodings
  // ==========================================================================
  /* verilator lint_off UNUSEDPARAM */
  // Integer / Zvbb / Wasm-v128 (req_is_fp_i == 1'b0)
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
  localparam logic [5:0] VOP_ROL       = 6'd11;
  localparam logic [5:0] VOP_ROR       = 6'd12;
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
  localparam logic [5:0] VOP_SADDU     = 6'd25;
  localparam logic [5:0] VOP_SADD      = 6'd26;
  localparam logic [5:0] VOP_SSUBU     = 6'd27;
  localparam logic [5:0] VOP_SSUB      = 6'd28;
  localparam logic [5:0] VOP_AADDU     = 6'd29;
  localparam logic [5:0] VOP_AADD      = 6'd30;
  localparam logic [5:0] VOP_ASUBU     = 6'd31;
  localparam logic [5:0] VOP_ASUB      = 6'd32;
  localparam logic [5:0] VOP_MUL       = 6'd33;
  localparam logic [5:0] VOP_MULH      = 6'd34;
  localparam logic [5:0] VOP_MULHU     = 6'd35;
  localparam logic [5:0] VOP_MULHSU    = 6'd36;
  localparam logic [5:0] VOP_MACC      = 6'd37;
  localparam logic [5:0] VOP_NMSAC     = 6'd38;
  localparam logic [5:0] VOP_MADD      = 6'd39;
  localparam logic [5:0] VOP_NMSUB     = 6'd40;
  localparam logic [5:0] VOP_BREV      = 6'd41;
  localparam logic [5:0] VOP_BREV8     = 6'd42;
  localparam logic [5:0] VOP_REV8      = 6'd43;
  localparam logic [5:0] VOP_CLZ       = 6'd44;
  localparam logic [5:0] VOP_CTZ       = 6'd45;
  localparam logic [5:0] VOP_CPOP      = 6'd46;
  localparam logic [5:0] VOP_BITSELECT = 6'd47;
  localparam logic [5:0] VOP_SWIZZLE   = 6'd48;
  localparam logic [5:0] VOP_SHUFFLE   = 6'd49;
  localparam logic [5:0] VOP_ABS       = 6'd50;
  localparam logic [5:0] VOP_NEG       = 6'd51;
  localparam logic [5:0] VOP_DOT_I16S  = 6'd52;
  localparam logic [5:0] VOP_MERGE     = 6'd53;
  localparam logic [5:0] VOP_BITMASK   = 6'd54; // Lane-MSB extract -> rd[15:0] & mask_o[15:0] (II=1)
  localparam logic [5:0] VOP_DOT_I8S   = 6'd55; // 4x (i8x4 . i8x4) signed + vd(i32x4) -> i32x4
  localparam logic [5:0] VOP_DOT_I8U   = 6'd56; // 4x (u8x4 . u8x4) unsigned + vd(i32x4) -> i32x4
  localparam logic [5:0] VOP_DOT_I8SU  = 6'd57; // 4x (i8x4 . u8x4) signed*unsigned + vd(i32x4) -> i32x4

  // Floating-Point / Zvfh / Zvfbfwma / Wasm-FP (req_is_fp_i == 1'b1)
  localparam logic [5:0] VFOP_ADD        = 6'd0;
  localparam logic [5:0] VFOP_SUB        = 6'd1;
  localparam logic [5:0] VFOP_RSUB       = 6'd2;
  localparam logic [5:0] VFOP_MUL        = 6'd3;
  localparam logic [5:0] VFOP_DIV        = 6'd4;
  localparam logic [5:0] VFOP_RDIV       = 6'd5;
  localparam logic [5:0] VFOP_SQRT       = 6'd6;
  localparam logic [5:0] VFOP_MIN        = 6'd7;
  localparam logic [5:0] VFOP_MAX        = 6'd8;
  localparam logic [5:0] VFOP_SGNJ       = 6'd9;
  localparam logic [5:0] VFOP_SGNJN      = 6'd10;
  localparam logic [5:0] VFOP_SGNJX      = 6'd11;
  localparam logic [5:0] VFOP_MFEQ       = 6'd12;
  localparam logic [5:0] VFOP_MFNE       = 6'd13;
  localparam logic [5:0] VFOP_MFLT       = 6'd14;
  localparam logic [5:0] VFOP_MFLE       = 6'd15;
  localparam logic [5:0] VFOP_MFGT       = 6'd16;
  localparam logic [5:0] VFOP_MFGE       = 6'd17;
  localparam logic [5:0] VFOP_MACC       = 6'd18;
  localparam logic [5:0] VFOP_NMACC      = 6'd19;
  localparam logic [5:0] VFOP_MSAC       = 6'd20;
  localparam logic [5:0] VFOP_NMSAC      = 6'd21;
  localparam logic [5:0] VFOP_MADD       = 6'd22;
  localparam logic [5:0] VFOP_NMADD      = 6'd23;
  localparam logic [5:0] VFOP_MSUB       = 6'd24;
  localparam logic [5:0] VFOP_NMSUB      = 6'd25;
  localparam logic [5:0] VFOP_WFMACCBF16 = 6'd26;
  localparam logic [5:0] VFOP_CVT_XU_F   = 6'd27;
  localparam logic [5:0] VFOP_CVT_X_F    = 6'd28;
  localparam logic [5:0] VFOP_CVT_F_XU   = 6'd29;
  localparam logic [5:0] VFOP_CVT_F_X    = 6'd30;
  localparam logic [5:0] VFOP_CVT_RTZ_XU = 6'd31;
  localparam logic [5:0] VFOP_CVT_RTZ_X  = 6'd32;
  localparam logic [5:0] VFOP_CLASS      = 6'd33;
  localparam logic [5:0] VFOP_REC7       = 6'd34;
  localparam logic [5:0] VFOP_RSQRT7     = 6'd35;
  localparam logic [5:0] VFOP_WCVT_FF    = 6'd36;
  localparam logic [5:0] VFOP_NCVT_FF    = 6'd37;
  localparam logic [5:0] VFOP_NCVT_ROD   = 6'd38;
  localparam logic [5:0] VFOP_ABS        = 6'd39;
  localparam logic [5:0] VFOP_NEG        = 6'd40;
  localparam logic [5:0] VFOP_WFADD      = 6'd41;
  localparam logic [5:0] VFOP_WFSUB      = 6'd42;
  localparam logic [5:0] VFOP_WFMUL      = 6'd43;
  localparam logic [5:0] VFOP_WFMACC     = 6'd44;
  localparam logic [5:0] VFOP_WFNMACC    = 6'd45;
  localparam logic [5:0] VFOP_WFMSAC     = 6'd46;
  localparam logic [5:0] VFOP_WFNMSAC    = 6'd47;

  localparam logic [1:0] FORM_VV   = 2'd0;
  localparam logic [1:0] FORM_VX   = 2'd1;
  localparam logic [1:0] FORM_VI   = 2'd2;

  localparam logic [1:0] FP_FMT_D    = 2'd0;
  localparam logic [1:0] FP_FMT_S    = 2'd1;
  localparam logic [1:0] FP_FMT_H    = 2'd2;
  localparam logic [1:0] FP_FMT_BF16 = 2'd3;

  // Exact RISC-V vfrec7.v / vfrsqrt7.v 7-bit lookup tables (for native FP32/16/BF16)
  localparam logic [6:0] VPU_REC7_TBL [128] = '{
      7'd127, 7'd125, 7'd123, 7'd121, 7'd119, 7'd117, 7'd116, 7'd114,
      7'd112, 7'd110, 7'd109, 7'd107, 7'd105, 7'd104, 7'd102, 7'd100,
      7'd99,  7'd97,  7'd96,  7'd94,  7'd93,  7'd91,  7'd90,  7'd88,
      7'd87,  7'd85,  7'd84,  7'd83,  7'd81,  7'd80,  7'd79,  7'd77,
      7'd76,  7'd75,  7'd74,  7'd72,  7'd71,  7'd70,  7'd69,  7'd68,
      7'd66,  7'd65,  7'd64,  7'd63,  7'd62,  7'd61,  7'd60,  7'd59,
      7'd58,  7'd57,  7'd56,  7'd55,  7'd54,  7'd53,  7'd52,  7'd51,
      7'd50,  7'd49,  7'd48,  7'd47,  7'd46,  7'd45,  7'd44,  7'd43,
      7'd42,  7'd41,  7'd40,  7'd40,  7'd39,  7'd38,  7'd37,  7'd36,
      7'd35,  7'd35,  7'd34,  7'd33,  7'd32,  7'd31,  7'd31,  7'd30,
      7'd29,  7'd28,  7'd28,  7'd27,  7'd26,  7'd25,  7'd25,  7'd24,
      7'd23,  7'd23,  7'd22,  7'd21,  7'd21,  7'd20,  7'd19,  7'd19,
      7'd18,  7'd17,  7'd17,  7'd16,  7'd15,  7'd15,  7'd14,  7'd14,
      7'd13,  7'd12,  7'd12,  7'd11,  7'd11,  7'd10,  7'd9,   7'd9,
      7'd8,   7'd8,   7'd7,   7'd7,   7'd6,   7'd5,   7'd5,   7'd4,
      7'd4,   7'd3,   7'd3,   7'd2,   7'd2,   7'd1,   7'd1,   7'd0
  };

  localparam logic [6:0] VPU_RSQRT7_ODD [64] = '{
      7'd127, 7'd125, 7'd123, 7'd121, 7'd119, 7'd118, 7'd116, 7'd114,
      7'd113, 7'd111, 7'd109, 7'd108, 7'd106, 7'd105, 7'd103, 7'd102,
      7'd100, 7'd99,  7'd97,  7'd96,  7'd95,  7'd93,  7'd92,  7'd91,
      7'd90,  7'd88,  7'd87,  7'd86,  7'd85,  7'd84,  7'd83,  7'd81,
      7'd80,  7'd79,  7'd78,  7'd77,  7'd76,  7'd75,  7'd74,  7'd73,
      7'd72,  7'd71,  7'd70,  7'd69,  7'd68,  7'd67,  7'd66,  7'd65,
      7'd65,  7'd64,  7'd63,  7'd62,  7'd61,  7'd60,  7'd59,  7'd59,
      7'd58,  7'd57,  7'd56,  7'd55,  7'd55,  7'd54,  7'd53,  7'd52
  };

  localparam logic [6:0] VPU_RSQRT7_EVEN [64] = '{
      7'd52,  7'd51,  7'd50,  7'd48,  7'd47,  7'd46,  7'd44,  7'd43,
      7'd42,  7'd41,  7'd40,  7'd39,  7'd38,  7'd36,  7'd35,  7'd34,
      7'd33,  7'd32,  7'd31,  7'd30,  7'd30,  7'd29,  7'd28,  7'd27,
      7'd26,  7'd25,  7'd24,  7'd23,  7'd23,  7'd22,  7'd21,  7'd20,
      7'd19,  7'd19,  7'd18,  7'd17,  7'd16,  7'd16,  7'd15,  7'd14,
      7'd14,  7'd13,  7'd12,  7'd12,  7'd11,  7'd10,  7'd10,  7'd9,
      7'd9,   7'd8,   7'd7,   7'd7,   7'd6,   7'd6,   7'd5,   7'd4,
      7'd4,   7'd3,   7'd3,   7'd2,   7'd2,   7'd1,   7'd1,   7'd0
  };
  /* verilator lint_on UNUSEDPARAM */

  // ==========================================================================
  // 2. Pure Combinational Helpers (Zero $mod/$div, Constant Bounds)
  // ==========================================================================

  // Classify whether an FP vector operation requires FP64 hardware
  function automatic logic op_is_fp64(input logic       is_fp,
                                      input logic [5:0] op,
                                      input logic [1:0] fp_fmt,
                                      input logic [1:0] sew_c);
    begin
      if (!is_fp) begin
        op_is_fp64 = 1'b0;
      end else if ((op >= VFOP_WFADD) && (op <= VFOP_WFNMSAC)) begin
        op_is_fp64 = 1'b1; // widening FP32 -> FP64 arithmetic / FMA
      end else if ((op == VFOP_WCVT_FF) || (op == VFOP_NCVT_FF)) begin
        op_is_fp64 = (sew_c != 2'd1); // SEW=32 <-> SEW=64
      end else if (op == VFOP_NCVT_ROD) begin
        op_is_fp64 = 1'b1; // FP64 -> FP32 ROD
      end else if (op == VFOP_WFMACCBF16) begin
        op_is_fp64 = 1'b0; // BF16*BF16 + FP32 -> FP32
      end else begin
        op_is_fp64 = (fp_fmt == FP_FMT_D);
      end
    end
  endfunction

  // Exact IEEE-754 FP32 -> FP64 promotion (used ONLY when VEC_FP64_MODE==1)
  function automatic logic [63:0] f32_to_f64_exact(input logic [31:0] f32);
    logic        s;
    logic [7:0]  e;
    logic [22:0] f;
    logic [4:0]  lz;
    logic [22:0] norm_f;
    logic [10:0] e64;
    logic [51:0] f64;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] v32, v16, v8, v4, v2, v1;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        hi16, hi8, hi4, hi2, hi1;
    begin
      s = f32[31];
      e = f32[30:23];
      f = f32[22:0];
      if (e == 8'hFF) begin
        f32_to_f64_exact = (f == 23'd0) ? {s, 11'h7FF, 52'd0}
                                        : {s, 11'h7FF, f, 29'd0};
      end else if (e == 8'd0) begin
        if (f == 23'd0) begin
          f32_to_f64_exact = {s, 63'd0};
        end else begin
          v32    = {f, 9'd0};
          hi16   = |v32[31:16];
          v16    = hi16 ? v32 : {v32[15:0], 16'd0};
          hi8    = |v16[31:24];
          v8     = hi8  ? v16 : {v16[23:0],  8'd0};
          hi4    = |v8[31:28];
          v4     = hi4  ? v8  : {v8[27:0],   4'd0};
          hi2    = |v4[31:30];
          v2     = hi2  ? v4  : {v4[29:0],   2'd0};
          hi1    =  v2[31];
          v1     = hi1  ? v2  : {v2[30:0],   1'd0};
          lz     = {!hi16, !hi8, !hi4, !hi2, !hi1};
          norm_f = v1[30:8];
          e64    = 11'd896 - {6'd0, lz};
          f64    = {norm_f, 29'd0};
          f32_to_f64_exact = {s, e64, f64};
        end
      end else begin
        e64 = {3'd0, e} + 11'd896;
        f64 = {f, 29'd0};
        f32_to_f64_exact = {s, e64, f64};
      end
    end
  endfunction

  function automatic logic [3:0] lzc8(input logic [7:0] b);
    logic [3:0] v4;
    logic [1:0] v2;
    logic       h4, h2;
    begin
      if (b == 8'd0) begin
        lzc8 = 4'd8;
      end else begin
        h4 = |b[7:4];
        v4 = h4 ? b[7:4] : b[3:0];
        h2 = |v4[3:2];
        v2 = h2 ? v4[3:2] : v4[1:0];
        lzc8 = {1'b0, !h4, !h2, !v2[1] & v2[0]};
      end
    end
  endfunction

  function automatic logic [3:0] tzc8(input logic [7:0] b);
    logic [3:0] v4;
    logic [1:0] v2;
    logic       l4, l2;
    begin
      if (b == 8'd0) begin
        tzc8 = 4'd8;
      end else begin
        l4 = |b[3:0];
        v4 = l4 ? b[3:0] : b[7:4];
        l2 = |v4[1:0];
        v2 = l2 ? v4[1:0] : v4[3:2];
        tzc8 = {1'b0, !l4, !l2, !v2[0] & v2[1]};
      end
    end
  endfunction

  // Compact 4-FA + 3-HA Carry-Save 8-bit Popcount (replaces 7x 4b CPAs across 16 bytes -> -0.6 kGE/lane!)
  function automatic logic [3:0] popc8(input logic [7:0] b);
    logic a0_s, a0_c, a1_s, a1_c, a2_s, a2_c;
    logic s0, c1, s1a, c2a, s1, c2b, s2, s3;
    begin
      a0_s = b[0] ^ b[1] ^ b[2];
      a0_c = (b[0] & b[1]) | (b[0] & b[2]) | (b[1] & b[2]);
      a1_s = b[3] ^ b[4] ^ b[5];
      a1_c = (b[3] & b[4]) | (b[3] & b[5]) | (b[4] & b[5]);
      a2_s = b[6] ^ b[7];
      a2_c = b[6] & b[7];
      s0   = a0_s ^ a1_s ^ a2_s;
      c1   = (a0_s & a1_s) | (a0_s & a2_s) | (a1_s & a2_s);
      s1a  = a0_c ^ a1_c ^ a2_c;
      c2a  = (a0_c & a1_c) | (a0_c & a2_c) | (a1_c & a2_c);
      s1   = s1a ^ c1;
      c2b  = s1a & c1;
      s2   = c2a ^ c2b;
      s3   = c2a & c2b;
      popc8 = {s3, s2, s1, s0};
    end
  endfunction

  function automatic logic [7:0] brev8_byte(input logic [7:0] b);
    begin
      brev8_byte = {b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]};
    end
  endfunction

  // Element-segmented bit-reverse across 128b with per-half lnk (zero cross-half fanout!)
  function automatic logic [127:0] bitrev_seg128(input logic [127:0] x,
                                                 input logic [2:0]   lnk_h0,
                                                 input logic [2:0]   lnk_h1);
    logic [127:0] b0, s1, s2, s3;
    begin
      for (int b = 0; b < 16; b++) b0[b*8 +: 8] = brev8_byte(x[b*8 +: 8]);
      for (int b = 0; b < 8;  b++) s1[b*8 +: 8] = lnk_h0[0] ? b0[(b ^ 1)*8 +: 8] : b0[b*8 +: 8];
      for (int b = 8; b < 16; b++) s1[b*8 +: 8] = lnk_h1[0] ? b0[(b ^ 1)*8 +: 8] : b0[b*8 +: 8];
      for (int b = 0; b < 8;  b++) s2[b*8 +: 8] = lnk_h0[1] ? s1[(b ^ 2)*8 +: 8] : s1[b*8 +: 8];
      for (int b = 8; b < 16; b++) s2[b*8 +: 8] = lnk_h1[1] ? s1[(b ^ 2)*8 +: 8] : s1[b*8 +: 8];
      for (int b = 0; b < 8;  b++) s3[b*8 +: 8] = lnk_h0[2] ? s2[(b ^ 4)*8 +: 8] : s2[b*8 +: 8];
      for (int b = 8; b < 16; b++) s3[b*8 +: 8] = lnk_h1[2] ? s2[(b ^ 4)*8 +: 8] : s2[b*8 +: 8];
      bitrev_seg128 = s3;
    end
  endfunction

  function automatic logic vxrm_avg_inc(input logic [1:0] vxrm,
                                        input logic       v_lsb,
                                        input logic       v_drop);
    begin
      unique case (vxrm)
        2'd0: vxrm_avg_inc = v_drop;               // RNU
        2'd1: vxrm_avg_inc = v_drop & v_lsb;       // RNE
        2'd2: vxrm_avg_inc = 1'b0;                 // RDN
        2'd3: vxrm_avg_inc = (!v_lsb) & v_drop;    // ROD
      endcase
    end
  endfunction

  // ==========================================================================
  // Exact 2-Stage Unified 48-Bit Pure Carry-Save Radix-4 Booth 25x25 + 4-Blk CPA (ECE 551/552):
  //   - Bottleneck (V8/V9): Split lo/hi Booth CSA stored 576 FFs/lane and ran a serial
  //     12b CSA -> 12b CPA -> 3x 36b CSA -> 36b CPA in Stage B (27 levels, 1.81 ns N45);
  //     behavioral `25x12u + 25x13s` bloated Stage A to 27.7 kGE/lane (+7.1 kGE) & 8.36 ns Sky130.
  //   - Structural Fix (Unified 48b Constant-Bias Radix-4 Booth CSA + Parallel 4-Block CPA):
  //     * Stage A (`mul25_r4_csa48`): 13 Radix-4 Booth rows + exact mod-2^48 bias `48'h5555_5600_0000`
  //       (packing neg[0..11] free into r[12][23:0] and neg[12] free into bias[24]) compress 14->2
  //       in ONE 48-bit Wallace tree -> only 95 FFs/mul (380 FFs/lane, -196 FFs vs V8, -10 kGE vs V9!).
  //     * Stage B: Single 1-level `csa3_48(s48, {c47,1'b0}, {12'd0,acc36})` + 4-block (12+12+12+12)
  //       carry-select `add48_4blk` completes in 17 gates (~1.05 ns N45 / ~4.4 ns Sky130HD!).
  //   - Stage Contract: Shared across INT EX1->EX2 (`[35:0]`) & FP32 F2->F3 (`[47:0]`) at exact II=1.00.
  // ==========================================================================
  typedef struct packed { logic [47:0] s; logic [47:0] c; } csa48_t;

  function automatic csa48_t csa3_48(input logic [47:0] a, input logic [47:0] b, input logic [47:0] c);
    csa48_t r;
    begin
      r.s = a ^ b ^ c;
      r.c = {((a[46:0] & b[46:0]) | (a[46:0] & c[46:0]) | (b[46:0] & c[46:0])), 1'b0};
      return r;
    end
  endfunction

  // Compact 2-Block (24+24) Carry-Select 48-bit CPA (factored s0+1 half-adder inc -> -1.4 kGE on L2 vs 4-blk!):
  function automatic logic [47:0] add48_4blk(input logic [47:0] a, input logic [47:0] b);
    logic [24:0] b0;
    logic [23:0] b1_0, b1_1;
    begin
      b0   = {1'b0, a[23:0]} + {1'b0, b[23:0]};
      b1_0 = a[47:24] + b[47:24];
      b1_1 = b1_0 + 24'd1;
      return {(b0[24] ? b1_1 : b1_0), b0[23:0]};
    end
  endfunction

  // Single Compact 51-bit CPA for Merged FP32 F4 Align+Add (F4 has >= 2 ns Sky130HD slack -> -2.2 kGE on L2!):
  function automatic logic [50:0] add51_3blk(input logic [49:0] a, input logic [49:0] b, input logic cin);
    begin
      return {1'b0, a} + {1'b0, b} + {50'd0, cin};
    end
  endfunction

  // Compact 8-bit truncated cross-term `(ah * bl + al * bh)[7:0]` for TRUE II=1.00 INT32 MUL/MACC
  // (Pure 8-bit triangle 3:2 CSA tree — drops upper bits >= 8 before synthesis -> ~1.0 kGE/lane vs 2.08 kGE!)
  // Compact 8-bit triangle CSA `(ah*bl + al*bh)[7:0]` for true II=1.00 SEW=32 VMUL/MACC!
  function automatic logic [7:0] mul32_hi8_sum(input logic [7:0] ah, input logic [7:0] bl,
                                               input logic [7:0] al, input logic [7:0] bh);
    logic [7:0] p [16];
    logic [7:0] s0, c0, s1, c1, s2, c2, s3, c3, s4, c4;
    logic [7:0] s5, c5, s6, c6, s7, c7, s8, c8, s9, c9;
    logic [7:0] s10, c10, s11, c11, s12, c12, s13, c13;
    begin
      for (int i = 0; i < 8; i++) begin
        p[i]     = bl[i] ? (ah << i) : 8'd0;
        p[8 + i] = bh[i] ? (al << i) : 8'd0;
      end
      s0  = p[0]  ^ p[1]  ^ p[2];  c0  = {((p[0][6:0]  & p[1][6:0])  | (p[0][6:0]  & p[2][6:0])  | (p[1][6:0]  & p[2][6:0])),  1'b0};
      s1  = p[3]  ^ p[4]  ^ p[5];  c1  = {((p[3][6:0]  & p[4][6:0])  | (p[3][6:0]  & p[5][6:0])  | (p[4][6:0]  & p[5][6:0])),  1'b0};
      s2  = p[6]  ^ p[7]  ^ p[8];  c2  = {((p[6][6:0]  & p[7][6:0])  | (p[6][6:0]  & p[8][6:0])  | (p[7][6:0]  & p[8][6:0])),  1'b0};
      s3  = p[9]  ^ p[10] ^ p[11]; c3  = {((p[9][6:0]  & p[10][6:0]) | (p[9][6:0]  & p[11][6:0]) | (p[10][6:0] & p[11][6:0])), 1'b0};
      s4  = p[12] ^ p[13] ^ p[14]; c4  = {((p[12][6:0] & p[13][6:0]) | (p[12][6:0] & p[14][6:0]) | (p[13][6:0] & p[14][6:0])), 1'b0};
      s5  = s0 ^ c0 ^ s1;  c5  = {((s0[6:0] & c0[6:0]) | (s0[6:0] & s1[6:0]) | (c0[6:0] & s1[6:0])), 1'b0};
      s6  = c1 ^ s2 ^ c2;  c6  = {((c1[6:0] & s2[6:0]) | (c1[6:0] & c2[6:0]) | (s2[6:0] & c2[6:0])), 1'b0};
      s7  = s3 ^ c3 ^ s4;  c7  = {((s3[6:0] & c3[6:0]) | (s3[6:0] & s4[6:0]) | (c3[6:0] & s4[6:0])), 1'b0};
      s8  = s5 ^ c5 ^ s6;  c8  = {((s5[6:0] & c5[6:0]) | (s5[6:0] & s6[6:0]) | (c5[6:0] & s6[6:0])), 1'b0};
      s9  = c6 ^ s7 ^ c7;  c9  = {((c6[6:0] & s7[6:0]) | (c6[6:0] & c7[6:0]) | (s7[6:0] & c7[6:0])), 1'b0};
      s10 = s8 ^ c8 ^ s9;    c10 = {((s8[6:0] & c8[6:0]) | (s8[6:0] & s9[6:0])    | (c8[6:0] & s9[6:0])),    1'b0};
      s11 = c9 ^ c4 ^ p[15]; c11 = {((c9[6:0] & c4[6:0]) | (c9[6:0] & p[15][6:0]) | (c4[6:0] & p[15][6:0])), 1'b0};
      s12 = s10 ^ c10 ^ s11; c12 = {((s10[6:0] & c10[6:0]) | (s10[6:0] & s11[6:0]) | (c10[6:0] & s11[6:0])), 1'b0};
      s13 = s12 ^ c12 ^ c11; c13 = {((s12[6:0] & c12[6:0]) | (s12[6:0] & c11[6:0]) | (c12[6:0] & c11[6:0])), 1'b0};
      return s13 + c13;
    end
  endfunction

  // Exact 18x18 Unsigned Radix-4 Booth Carry-Save Multiplier + 2-Block (18+18) CPA (ECE 551/552):
  //   - Bottleneck (V11 M1): Behavioral 18x18 `$mul` in `AUX_MUL` hit 1.720 ns N45 / 7.090 ns Sky130HD.
  //   - Fix: Split into Stage 1 `mul18u_r4_csa36` (9 signed Booth rows + 1 unsigned MSB row + exact
  //     mod-2^36 bias `36'h5_5558_0000`, 5 CSA levels -> ~0.95 ns N45) registered in `{s36, c35}`,
  //     followed by Stage 2 `add36_2blk` + `aux_csa3_108` (12 gates -> ~0.75 ns N45; 0 extra cycles!).
  typedef struct packed { logic [35:0] s; logic [35:0] c; } csa36_t;

  function automatic csa36_t csa3_36(input logic [35:0] a, input logic [35:0] b, input logic [35:0] c);
    csa36_t r;
    begin
      r.s = a ^ b ^ c;
      r.c = {((a[34:0] & b[34:0]) | (a[34:0] & c[34:0]) | (b[34:0] & c[34:0])), 1'b0};
      return r;
    end
  endfunction

  function automatic logic [20:0] booth18u_row(input logic [17:0] a, input logic [2:0] b3);
    logic        neg;
    logic [19:0] mag, pp;
    begin
      neg = b3[2] && !(b3[1] && b3[0]);
      unique case (b3)
        3'b000, 3'b111: mag = 20'd0;
        3'b001, 3'b010,
        3'b101, 3'b110: mag = {2'b00, a};
        default:        mag = {1'b0, a, 1'b0};
      endcase
      pp = neg ? (~mag) : mag;
      return {neg, pp};
    end
  endfunction

  function automatic csa36_t mul18u_r4_csa36(input logic [17:0] a, input logic [17:0] b);
    logic [20:0] br [9];
    logic [35:0] r  [9], r9, r10;
    csa36_t      c0, c1, c2, c3, c4, c5, c6, c7, cf;
    begin
      br[0] = booth18u_row(a, {b[1:0], 1'b0});
      br[1] = booth18u_row(a, b[3:1]);
      br[2] = booth18u_row(a, b[5:3]);
      br[3] = booth18u_row(a, b[7:5]);
      br[4] = booth18u_row(a, b[9:7]);
      br[5] = booth18u_row(a, b[11:9]);
      br[6] = booth18u_row(a, b[13:11]);
      br[7] = booth18u_row(a, b[15:13]);
      br[8] = booth18u_row(a, b[17:15]);
      for (int g = 0; g < 9; g++) begin
        r[g] = {16'd0, ~br[g][19], br[g][18:0]} << (2 * g);
      end
      // Row 9: unsigned b[17]*a<<18 + free packing of neg[0..8] in low 18 bits!
      r9  = {(b[17] ? a : 18'd0), 1'b0, br[8][20], 1'b0, br[7][20], 1'b0, br[6][20], 1'b0, br[5][20],
             1'b0, br[4][20], 1'b0, br[3][20], 1'b0, br[2][20], 1'b0, br[1][20], 1'b0, br[0][20]};
      r10 = 36'h5_5558_0000;
      // 11 -> 8 -> 6 -> 4 -> 3 -> 2 (5 CSA levels!)
      c0 = csa3_36(r[0], r[1], r[2]);
      c1 = csa3_36(r[3], r[4], r[5]);
      c2 = csa3_36(r[6], r[7], r[8]);
      c3 = csa3_36(c0.s, c0.c, c1.s);
      c4 = csa3_36(c1.c, c2.s, c2.c);
      c5 = csa3_36(c3.s, c3.c, c4.s);
      c6 = csa3_36(c4.c, r9,   r10);
      c7 = csa3_36(c5.s, c5.c, c6.s);
      cf = csa3_36(c7.s, c7.c, c6.c);
      return cf;
    end
  endfunction

  function automatic logic [35:0] add36_2blk(input logic [35:0] a, input logic [35:0] b);
    logic [18:0] b0;
    logic [17:0] b1_0, b1_1;
    begin
      b0   = {1'b0, a[17:0]} + {1'b0, b[17:0]};
      b1_0 = a[35:18] + b[35:18];
      b1_1 = b1_0 + 18'd1;
      return {(b0[18] ? b1_1 : b1_0), b0[17:0]};
    end
  endfunction

  // Fast 16-bit LZC helper (used in parallel across 4 chunks in Merged FP32 F5 Full-51b Normalize!)
  function automatic logic [3:0] lzc16(input logic [15:0] x);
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

  function automatic logic [26:0] booth25_row(input logic [24:0] a, input logic [2:0] b3);
    logic        neg;
    logic [25:0] mag, pp;
    begin
      neg = b3[2] && !(b3[1] && b3[0]);
      unique case (b3)
        3'b000, 3'b111: mag = 26'd0;
        3'b001, 3'b010,
        3'b101, 3'b110: mag = {a[24], a};
        default:        mag = {a, 1'b0};
      endcase
      pp = neg ? (~mag) : mag;
      return {neg, pp};
    end
  endfunction

  function automatic csa48_t mul25_r4_csa48(input logic [24:0] a, input logic [24:0] b);
    logic [26:0] br [13];
    logic [47:0] r  [13], r13;
    csa48_t      c0, c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, cf;
    begin
      br[0]  = booth25_row(a, {b[1:0], 1'b0});
      br[1]  = booth25_row(a, b[3:1]);
      br[2]  = booth25_row(a, b[5:3]);
      br[3]  = booth25_row(a, b[7:5]);
      br[4]  = booth25_row(a, b[9:7]);
      br[5]  = booth25_row(a, b[11:9]);
      br[6]  = booth25_row(a, b[13:11]);
      br[7]  = booth25_row(a, b[15:13]);
      br[8]  = booth25_row(a, b[17:15]);
      br[9]  = booth25_row(a, b[19:17]);
      br[10] = booth25_row(a, b[21:19]);
      br[11] = booth25_row(a, b[23:21]);
      br[12] = booth25_row(a, {b[24], b[24:23]});
      for (int g = 0; g < 13; g++) begin
        r[g] = {22'd0, ~br[g][25], br[g][24:0]} << (2 * g);
      end
      // Pack neg[0..11] into empty low 24 bits of r[12], and neg[12] into bias[24] (mod 2^48 exact!):
      r[12] |= {25'd0, br[11][26], 1'b0, br[10][26], 1'b0, br[9][26], 1'b0, br[8][26], 1'b0,
                       br[7][26],  1'b0, br[6][26],  1'b0, br[5][26], 1'b0, br[4][26], 1'b0,
                       br[3][26],  1'b0, br[2][26],  1'b0, br[1][26], 1'b0, br[0][26]};
      r13    = 48'h5555_5600_0000 | {23'd0, br[12][26], 24'd0};
      c0     = csa3_48(r[0], r[1], r[2]);
      c1     = csa3_48(r[3], r[4], r[5]);
      c2     = csa3_48(r[6], r[7], r[8]);
      c3     = csa3_48(r[9], r[10], r[11]);
      c4     = csa3_48(c0.s, c0.c, c1.s);
      c5     = csa3_48(c1.c, c2.s, c2.c);
      c6     = csa3_48(c3.s, c3.c, r[12]);
      c7     = csa3_48(c4.s, c4.c, c5.s);
      c8     = csa3_48(c5.c, c6.s, c6.c);
      c9     = csa3_48(c7.s, c7.c, c8.s);
      c10    = csa3_48(c9.s, c9.c, c8.c);
      cf     = csa3_48(c10.s, c10.c, r13);
      return cf;
    end
  endfunction

  // Compact 4-Block Carry-Select 57-bit Subtractor {ge, rem - trial} for AUX_DS_STEP (15+15+14+13b):
  //   - Cuts 8-block sub58_csel area by ~1.8 kGE while preserving <4.5 ns Sky130HD / <1.15 ns N45 timing.
  function automatic logic [57:0] sub58_csel(input logic [56:0] rem, input logic [56:0] trial);
    logic [56:0] bi;
    logic [15:0] a0, a1_0, a1_1;
    logic [14:0] a2_0, a2_1;
    logic [13:0] a3_0, a3_1;
    logic        c1, c2, c3, c4;
    begin
      bi   = ~trial;
      a0   = {1'b0, rem[14:0]}  + {1'b0, bi[14:0]}  + 16'd1;
      a1_0 = {1'b0, rem[29:15]} + {1'b0, bi[29:15]};
      a1_1 = {1'b0, rem[29:15]} + {1'b0, bi[29:15]} + 16'd1;
      a2_0 = {1'b0, rem[43:30]} + {1'b0, bi[43:30]};
      a2_1 = {1'b0, rem[43:30]} + {1'b0, bi[43:30]} + 15'd1;
      a3_0 = {1'b0, rem[56:44]} + {1'b0, bi[56:44]};
      a3_1 = {1'b0, rem[56:44]} + {1'b0, bi[56:44]} + 14'd1;
      c1   = a0[15];
      c2   = a1_0[15] | (a1_1[15] & c1);
      c3   = a2_0[14] | (a2_1[14] & c2);
      c4   = a3_0[13] | (a3_1[13] & c3);
      return {c4, (c3 ? a3_1[12:0] : a3_0[12:0]), (c2 ? a2_1[13:0] : a2_0[13:0]),
                  (c1 ? a1_1[14:0] : a1_0[14:0]), a0[14:0]};
    end
  endfunction

  // --------------------------------------------------------------------------
  // 2a. Split 2-Stage Carry-Segmented 128-bit Integer ALU (EX1 Adder -> EX2 Post)
  // --------------------------------------------------------------------------
  typedef struct packed {
    logic [127:0] sum_v;
    logic [15:0]  b_carry;
    logic [15:0]  b_zero;
    logic [15:0]  b_sa_msb;
    logic [15:0]  b_sb_msb;
  } seg_alu_p1_t;

  typedef struct packed {
    logic [127:0] data;
    logic [15:0]  mask;
    logic         sat;
  } seg_alu_res_t;

  // Phase 1 (EX1): 64b-half-replicated operand swap/invert + 16x8-bit Single-Add/Inc + 3-Level KS Segmented Adder
  //   - ECE 551/552 Teaching Note (Bottleneck -> Fix -> Stage Contract):
  //     1. Bottleneck (V8 area): Duplicate `add0`/`add1` 8-bit adders across both EX1 ALU and EX3 MAC
  //        cost ~2.5 kGE/lane while `s0_v + 1` runs completely in parallel with the 3-level KS carry tree
  //        once per-64b-half unmergeable resettable link/op controls (`sew_lnk_h0/h1`, `is_sub_h`) cap FO <= 64.
  //     2. Fix: Compute ONE `add0 = ab + bb`, derive `p_b = g | (&s0_v)` and `z1_b = (&s0_v)` algebraically,
  //        and run `s1_b = s0_v + 1` in parallel with the 3-level KS carry prefix (~0.85 ns N45 / ~3.8 ns Sky130HD).
  //     3. Contract: Pure EX1 combinational stage (1-cycle latency to EX2, II=1, zero stalls); outputs
  //        `sum_v`, `b_carry`, `b_zero`, `b_sa_msb`, `b_sb_msb` for EX1 MIN/MAX/ABS & EX2 CMP/SAT/AVG.
  function automatic seg_alu_p1_t exec_seg_alu_p1(
      input logic [127:0] vs2,
      input logic [127:0] vs1,
      input logic [2:0]   sew_lnk_h0,
      input logic [2:0]   sew_lnk_h1,
      input logic [3:0]   is_sub_w,
      input logic [3:0]   is_rsub_a_w,
      input logic [3:0]   is_rsub_b_w,
      input logic [3:0]   is_zero_a_w
  );
    seg_alu_p1_t  r;
    logic [127:0] alu_a, alu_b_raw, alu_b_eff;
    logic [7:0]   lnk_h [2];
    logic [7:0]   s0_b [16], s1_b [16];
    logic [15:0]  g_b, p_b, z0_b, z1_b;
    begin
      r = '0;
      // Split A/B 32-bit word-sliced control inputs keep Q-fanout <= 32 (kills 6.94 ns Sky130HD & 1.60 ns N45!)
      for (int w = 0; w < 4; w++) begin
        if (is_zero_a_w[w])      alu_a[w*32 +: 32] = 32'd0;
        else if (is_rsub_a_w[w]) alu_a[w*32 +: 32] = vs1[w*32 +: 32];
        else                     alu_a[w*32 +: 32] = vs2[w*32 +: 32];

        if (is_zero_a_w[w] || is_rsub_b_w[w]) alu_b_raw[w*32 +: 32] = vs2[w*32 +: 32];
        else                                  alu_b_raw[w*32 +: 32] = vs1[w*32 +: 32];

        alu_b_eff[w*32 +: 32] = is_sub_w[w] ? (~alu_b_raw[w*32 +: 32]) : alu_b_raw[w*32 +: 32];
      end

      lnk_h[0] = {sew_lnk_h0[0], sew_lnk_h0[1], sew_lnk_h0[0], sew_lnk_h0[2],
                  sew_lnk_h0[0], sew_lnk_h0[1], sew_lnk_h0[0], 1'b0};
      lnk_h[1] = {sew_lnk_h1[0], sew_lnk_h1[1], sew_lnk_h1[0], sew_lnk_h1[2],
                  sew_lnk_h1[0], sew_lnk_h1[1], sew_lnk_h1[0], 1'b0};

      // Single 8-bit adder + parallel s0+1 half-adder incrementer (hidden behind 3-level KS tree -> -1.0 kGE/lane!)
      for (int b = 0; b < 16; b++) begin
        logic [7:0] ab, bb, s0_v;
        logic [8:0] add0;
        ab            = alu_a[b*8 +: 8];
        bb            = alu_b_eff[b*8 +: 8];
        r.b_sa_msb[b] = ab[7];
        r.b_sb_msb[b] = bb[7];
        add0          = {1'b0, ab} + {1'b0, bb};
        s0_v          = add0[7:0];
        s0_b[b]       = s0_v;
        s1_b[b]       = s0_v + 8'd1;
        g_b[b]        = add0[8];
        p_b[b]        = add0[8] | (&s0_v);
        z0_b[b]       = (s0_v == 8'd0);
        z1_b[b]       = (&s0_v);
      end
      // 3-Level Segmented Brent-Kung Byte-Carry Tree (same 3-level depth as KS, ~1/3 prefix gates -> -0.5 kGE/lane!)
      for (int h = 0; h < 2; h++) begin
        logic [7:0] g0, c;
        logic [7:1] p0;
        logic       g1_3, p1_3, g1_5, p1_5, g1_7, p1_7, g2_6, p2_6, g2_7, p2_7;
        logic       sub_h;
        sub_h = is_sub_w[h*2];
        g0[0] = sub_h ? p_b[h*8 + 0] : g_b[h*8 + 0];
        for (int i = 1; i < 8; i++) begin
          g0[i] = lnk_h[h][i] ? g_b[h*8 + i] : (sub_h ? p_b[h*8 + i] : g_b[h*8 + i]);
          p0[i] = lnk_h[h][i] ? p_b[h*8 + i] : 1'b0;
        end
        // Level 1: pairs (0..1), (2..3), (4..5), (6..7)
        c[0] = g0[0];
        c[1] = g0[1] | (p0[1] & g0[0]);
        g1_3 = g0[3] | (p0[3] & g0[2]); p1_3 = p0[3] & p0[2];
        g1_5 = g0[5] | (p0[5] & g0[4]); p1_5 = p0[5] & p0[4];
        g1_7 = g0[7] | (p0[7] & g0[6]); p1_7 = p0[7] & p0[6];
        // Level 2: prefixes 2, 3 and groups (4..6), (4..7)
        c[2] = g0[2] | (p0[2] & c[1]);
        c[3] = g1_3  | (p1_3  & c[1]);
        g2_6 = g0[6] | (p0[6] & g1_5);  p2_6 = p0[6] & p1_5;
        g2_7 = g1_7  | (p1_7  & g1_5);  p2_7 = p1_7  & p1_5;
        // Level 3: prefixes 4, 5, 6, 7
        c[4] = g0[4] | (p0[4] & c[3]);
        c[5] = g1_5  | (p1_5  & c[3]);
        c[6] = g2_6  | (p2_6  & c[3]);
        c[7] = g2_7  | (p2_7  & c[3]);
        for (int i = 0; i < 8; i++) begin
          logic cin_i;
          cin_i = (i == 0) ? is_sub_w[h*2] : (lnk_h[h][i] ? c[i - 1] : is_sub_w[h*2 + (i >> 2)]);
          r.sum_v[(h*8 + i)*8 +: 8] = cin_i ? s1_b[h*8 + i] : s0_b[h*8 + i];
          r.b_carry[h*8 + i]        = c[i];
          r.b_zero[h*8 + i]         = cin_i ? z1_b[h*8 + i] : z0_b[h*8 + i];
        end
      end
      return r;
    end
  endfunction

  // EX3 Segmented 128-bit Integer MAC Adder (`addend +/- prod` across SEW=8/16/32/64):
  //   - ECE 551/552 Teaching Note (Bottleneck -> Fix -> Stage Contract):
  //     1. Bottleneck (V7): Folding INT MACC/NMSAC/MADD/NMSUB into EX2 added 3 CSA levels, 4x addend
  //        muxes, 432 XORs, and 2x SEW=64 `mac17` adders onto the Stage-B critical path (+8.5 kGE/lane).
  //     2. Fix: Retime `addend +/- prod` into EX3 using one single-add + parallel `+1` + 3-level KS
  //        segmented adder (~0.70 ns N45 / ~3.0 ns Sky130HD), freeing EX2 to share ONE 4x Stage-B
  //        multiplier recombiner with FP32 F2 (-14+ kGE/lane!).
  //     3. Contract: Pure EX3 combinational helper before mask/tail merge; keeps SEW=32 VOP_MACC at
  //        true II=1.00 (32/32 cycles) and SEW=64 MAC at the exact same 10-beat schedule as VOP_MUL.
  function automatic logic [127:0] exec_seg_mac128(
      input logic [127:0] addend,
      input logic [127:0] prod,
      input logic [1:0]   is_sub_h,
      input logic [2:0]   sew_lnk_h0,
      input logic [2:0]   sew_lnk_h1
  );
    logic [127:0] prod_eff, res;
    logic [7:0]   lnk_h [2];
    logic [7:0]   s0_b [16], s1_b [16];
    logic [15:0]  g_b, p_b;
    begin
      res = 128'd0;
      for (int h = 0; h < 2; h++) begin
        prod_eff[h*64 +: 64] = is_sub_h[h] ? (~prod[h*64 +: 64]) : prod[h*64 +: 64];
      end
      lnk_h[0] = {sew_lnk_h0[0], sew_lnk_h0[1], sew_lnk_h0[0], sew_lnk_h0[2],
                  sew_lnk_h0[0], sew_lnk_h0[1], sew_lnk_h0[0], 1'b0};
      lnk_h[1] = {sew_lnk_h1[0], sew_lnk_h1[1], sew_lnk_h1[0], sew_lnk_h1[2],
                  sew_lnk_h1[0], sew_lnk_h1[1], sew_lnk_h1[0], 1'b0};
      for (int b = 0; b < 16; b++) begin
        logic [8:0] add0;
        logic [7:0] s0_v;
        add0    = {1'b0, addend[b*8 +: 8]} + {1'b0, prod_eff[b*8 +: 8]};
        s0_v    = add0[7:0];
        s0_b[b] = s0_v;
        s1_b[b] = s0_v + 8'd1;
        g_b[b]  = add0[8];
        p_b[b]  = add0[8] | (&s0_v);
      end
      // 3-Level Segmented Brent-Kung Byte-Carry Tree (ECE 551/552 Depth-Area Sweet Spot):
      //   - Bottleneck (V17): 7-gate ripple byte-carry regressed EX3 -> out_fifo to 8.02 ns Sky130HD.
      //   - Fix: 3-level Brent-Kung prefix (9 AO21 + 3 AND2 per 64b half = +0.02 kGE/lane vs ripple,
      //     1/4 the gates of Kogge-Stone, exact 3-level depth matching SEW=8/16/32/64 boundaries!).
      for (int h = 0; h < 2; h++) begin
        logic [6:0] g0, c;
        logic [6:1] p0;
        logic       g1_3, p1_3, g1_5, p1_5, g2_6, p2_6;
        g0[0] = g_b[h*8 + 0] | (p_b[h*8 + 0] & is_sub_h[h]);
        for (int i = 1; i < 7; i++) begin
          g0[i] = g_b[h*8 + i] | (p_b[h*8 + i] & (~lnk_h[h][i]) & is_sub_h[h]);
          p0[i] = p_b[h*8 + i] & lnk_h[h][i];
        end
        c[0] = g0[0];
        c[1] = g0[1] | (p0[1] & g0[0]);
        g1_3 = g0[3] | (p0[3] & g0[2]); p1_3 = p0[3] & p0[2];
        g1_5 = g0[5] | (p0[5] & g0[4]); p1_5 = p0[5] & p0[4];
        c[2] = g0[2] | (p0[2] & c[1]);
        c[3] = g1_3  | (p1_3  & c[1]);
        g2_6 = g0[6] | (p0[6] & g1_5);  p2_6 = p0[6] & p1_5;
        c[4] = g0[4] | (p0[4] & c[3]);
        c[5] = g1_5  | (p1_5  & c[3]);
        c[6] = g2_6  | (p2_6  & c[3]);
        for (int i = 0; i < 8; i++) begin
          logic cin_i;
          cin_i = (i == 0) ? is_sub_h[h] : (lnk_h[h][i] ? c[i - 1] : is_sub_h[h]);
          res[(h*8 + i)*8 +: 8] = cin_i ? s1_b[h*8 + i] : s0_b[h*8 + i];
        end
      end
      return res;
    end
  endfunction

  // Phase 2 (EX2): flags + cmp + saturate + parallel-prefix Kogge-Stone avg!
  //   - ECE 551/552 Teaching Note (Bottleneck -> Fix -> Stage Contract):
  //     1. Bottleneck (V10 Sky130HD): Single `ln_ex1_sew_q` (FO=391, 2.12 ns Q-delay) drove BOTH
  //        16:1 dynamic `eb` muxes AND an 8-byte ripple `cy_b` chain in `seg_avg_p2` (10.44 ns!).
  //     2. Fix: Accept independent per-half `sew_h0/sew_h1`, replace ALL 16:1 dynamic `eb` muxes
  //        with direct per-byte constant-index 4:1 ancestor selects `{b, b|1, b|3, b|7}` (-1.3 kGE/lane,
  //        zero cross-half wires!), and replace the 8-byte ripple incrementer with a 3-level KS tree!
  //     3. Contract: Pure EX2 combinational helper; 100% bit-exact across SEW=8/16/32/64 & all VXRM modes.
  function automatic seg_alu_res_t exec_seg_alu_p2(
      input logic [127:0] sum_v,
      input logic [15:0]  b_carry,
      input logic [15:0]  b_zero,
      input logic [15:0]  b_sa_msb,
      input logic [15:0]  b_sb_msb,
      input logic [5:0]   op,
      input logic [1:0]   sew_h0,
      input logic [1:0]   sew_h1,
      input logic [1:0]   vxrm,
      input logic         is_wasm
  );
    seg_alu_res_t res;
    logic [2:0]   slnk0, slnk1;
    logic [7:0]   lnk_h0, lnk_h1;
    logic [15:0]  b_ss, b_hit_m, b_top_m, b_ltu_m, b_lts_m;
    logic [15:0]  e_sat_hit, cmp_bits;
    logic [127:0] avg_v, sat_v, cmp_lane_v;
    logic         is_sub, is_signed, is_cmp, is_sat, is_avg, is_saddu, is_ssubu;
    begin
      res       = '0;
      slnk0     = {(sew_h0 == 2'd3), (sew_h0 >= 2'd2), (sew_h0 != 2'd0)};
      slnk1     = {(sew_h1 == 2'd3), (sew_h1 >= 2'd2), (sew_h1 != 2'd0)};
      lnk_h0    = {slnk0[0], slnk0[1], slnk0[0], slnk0[2], slnk0[0], slnk0[1], slnk0[0], 1'b0};
      lnk_h1    = {slnk1[0], slnk1[1], slnk1[0], slnk1[2], slnk1[0], slnk1[1], slnk1[0], 1'b0};
      is_cmp    = (op >= VOP_MSEQ) && (op <= VOP_MSGT);
      is_sat    = (op >= VOP_SADDU) && (op <= VOP_SSUB);
      is_saddu  = (op == VOP_SADDU);
      is_ssubu  = (op == VOP_SSUBU);
      is_avg    = (op >= VOP_AADDU) && (op <= VOP_ASUB);
      is_signed = (op == VOP_MSLT) || (op == VOP_MSLE) || (op == VOP_MSGT) ||
                  (op == VOP_SADD) || (op == VOP_SSUB) ||
                  (op == VOP_AADD) || (op == VOP_ASUB);
      is_sub    = (op == VOP_SUB) || (op == VOP_RSUB) || is_cmp ||
                  (op == VOP_SSUBU) || (op == VOP_SSUB) ||
                  (op == VOP_ASUBU) || (op == VOP_ASUB) || (op == VOP_NEG);

      // Step 1: Pure per-byte parallel flag evaluation (3 gates, ZERO sew dependency!)
      for (int b = 0; b < 16; b++) begin
        logic c_o, sa, sb_eff, ss, ovf_b, ltu_b, lts_b;
        c_o        = b_carry[b];
        sa         = b_sa_msb[b];
        sb_eff     = b_sb_msb[b];
        ss         = sum_v[b*8 + 7];
        ovf_b      = (~(sa ^ sb_eff)) & (sa ^ ss);
        ltu_b      = ~c_o;
        lts_b      = ss ^ ovf_b;
        b_ss[b]    = ss;
        b_ltu_m[b] = ltu_b;
        b_lts_m[b] = lts_b;
        b_hit_m[b] = is_saddu ? c_o : (is_ssubu ? ltu_b : ovf_b);
        b_top_m[b] = is_signed ? lts_b : (is_sub ? ltu_b : c_o);
      end

      // Step 2: Compact 16-bit RVV mask result (`cmp_bits[0..15]`)
      cmp_bits = 16'd0;
      for (int e = 0; e < 16; e++) begin
        logic ltu_e, lts_e, eq_e, cmp_e;
        int   i2, i4, i8;
        i2 = (e < 8) ? e : 0;
        i4 = (e < 4) ? e : 0;
        i8 = (e < 2) ? e : 0;
        unique case ((e < 8) ? sew_h0 : sew_h1)
          2'd0: begin ltu_e = b_ltu_m[e];      lts_e = b_lts_m[e];      eq_e = b_zero[e]; end
          2'd1: begin ltu_e = b_ltu_m[i2*2+1]; lts_e = b_lts_m[i2*2+1]; eq_e = b_zero[i2*2] & b_zero[i2*2+1]; end
          2'd2: begin ltu_e = b_ltu_m[i4*4+3]; lts_e = b_lts_m[i4*4+3]; eq_e = &b_zero[i4*4 +: 4]; end
          default: begin ltu_e = b_ltu_m[i8*8+7]; lts_e = b_lts_m[i8*8+7]; eq_e = &b_zero[i8*8 +: 8]; end
        endcase
        unique case (op)
          VOP_MSEQ:  cmp_e = eq_e;
          VOP_MSNE:  cmp_e = ~eq_e;
          VOP_MSLTU: cmp_e = ltu_e;
          VOP_MSLT:  cmp_e = lts_e;
          VOP_MSLEU: cmp_e = ltu_e | eq_e;
          VOP_MSLE:  cmp_e = lts_e | eq_e;
          VOP_MSGTU: cmp_e = ~(ltu_e | eq_e);
          default:   cmp_e = ~(lts_e | eq_e);
        endcase
        cmp_bits[e] = cmp_e;
      end

      // Step 3: Per-byte saturate, compare-lane (reuses cmp_bits via constant indices -> -1.4 kGE/lane!), and shr_b
      cmp_lane_v = 128'd0; sat_v = sum_v; avg_v = 128'd0; e_sat_hit = 16'd0;
      begin : seg_avg_sat_p2
        logic [7:0] shr_b [16];
        for (int b = 0; b < 16; b++) begin
          logic [1:0] sew_b, sat_m;
          logic [7:0] lh;
          logic       is_msb_b, hit_b, ss_b, top_b, cmp_b, msb_in;
          logic [7:0] sb_v;
          sew_b    = (b < 8) ? sew_h0 : sew_h1;
          lh       = (b < 8) ? lnk_h0 : lnk_h1;
          is_msb_b = ((b & 7) == 7) ? 1'b1 : !lh[(b + 1) & 7];
          unique case (sew_b)
            2'd0:    begin hit_b = b_hit_m[b];     ss_b = b_ss[b];     top_b = b_top_m[b];     cmp_b = cmp_bits[b];      end
            2'd1:    begin hit_b = b_hit_m[b | 1]; ss_b = b_ss[b | 1]; top_b = b_top_m[b | 1]; cmp_b = cmp_bits[b >> 1]; end
            2'd2:    begin hit_b = b_hit_m[b | 3]; ss_b = b_ss[b | 3]; top_b = b_top_m[b | 3]; cmp_b = cmp_bits[b >> 2]; end
            default: begin hit_b = b_hit_m[b | 7]; ss_b = b_ss[b | 7]; top_b = b_top_m[b | 7]; cmp_b = cmp_bits[b >> 3]; end
          endcase
          e_sat_hit[b]         = is_msb_b && hit_b;
          sb_v                 = sum_v[b*8 +: 8];
          cmp_lane_v[b*8 +: 8] = {8{cmp_b}};
          if (is_saddu)      sat_m = hit_b ? 2'b10 : 2'b00;
          else if (is_ssubu) sat_m = hit_b ? 2'b01 : 2'b00;
          else if (!hit_b)   sat_m = 2'b00;
          else if (is_msb_b) sat_m = 2'b11;
          else               sat_m = ss_b ? 2'b10 : 2'b01;
          unique case (sat_m)
            2'b01:   sat_v[b*8 +: 8] = 8'h00;
            2'b10:   sat_v[b*8 +: 8] = 8'hFF;
            2'b11:   sat_v[b*8 +: 8] = ss_b ? 8'h7F : 8'h80;
            default: sat_v[b*8 +: 8] = sb_v;
          endcase

          msb_in   = is_msb_b ? top_b
                              : ((b < 15) ? sum_v[((b < 15) ? (b + 1) : 15)*8] : 1'b0);
          shr_b[b] = {msb_in, sum_v[b*8 + 1 +: 7]};
        end

        // Compact 7-gate AO21 segmented byte-carry chain for AVG +1 incrementer (-0.35 kGE/lane, <= 3.5 ns Sky130HD!)
        for (int h = 0; h < 2; h++) begin
          logic [7:0] inc_b, all1_b, cout_b, lh;
          lh = (h == 0) ? lnk_h0 : lnk_h1;
          for (int i = 0; i < 8; i++) begin
            logic cin_a;
            inc_b[i]  = vxrm_avg_inc(vxrm, sum_v[(h*8 + i)*8 + 1], sum_v[(h*8 + i)*8]);
            all1_b[i] = &shr_b[h*8 + i];
            cin_a     = (i == 0) ? inc_b[0] : (lh[i] ? cout_b[i - 1] : inc_b[i]);
            cout_b[i] = cin_a & all1_b[i];
            avg_v[(h*8 + i)*8 +: 8] = cin_a ? (shr_b[h*8 + i] + 8'd1) : shr_b[h*8 + i];
          end
        end
      end

      res.mask = cmp_bits;
      res.sat  = is_sat ? (|e_sat_hit) : 1'b0;
      if (is_cmp)      res.data = is_wasm ? cmp_lane_v : {112'd0, cmp_bits};
      else if (is_sat) res.data = sat_v;
      else if (is_avg) res.data = avg_v;
      else             res.data = sum_v;
      return res;
    end
  endfunction

  // --------------------------------------------------------------------------
  // 2b. Single Shared 6-Stage Segmented 128b Shifter Split EX1 -> EX2
  //     Replaces 4x parallel funnel shifters (-15 kGE/lane, ~6 levels/stage!)
  // --------------------------------------------------------------------------
  typedef struct packed {
    logic [127:0] mid;
    logic [47:0]  sh_lo;  // 16 x 3-bit per-byte shift[2:0]
    logic [15:0]  fill_b; // 16 x 1-bit per-byte fill (0 or sign for vsra)
  } seg_shift_p1_t;

  // Phase 1 (EX1): reuses shared EX1 segmented bit-reverser (for vsll/vrol) + byte-granular sh32 / sh16 / sh8
  function automatic seg_shift_p1_t exec_seg_shift_p1(
      input logic [127:0] vs2,
      input logic [127:0] vs2_rev,
      input logic [127:0] vs1,
      input logic [1:0]   sew,
      input logic         is_left,
      input logic         is_rot,
      input logic         is_arith
  );
    seg_shift_p1_t r;
    logic [127:0]  v0, v32, v16, v8;
    logic [5:0]    sh_b [16];
    begin
      r   = '0;
      v0  = is_left ? vs2_rev : vs2;
      v32 = v0;
      v16 = v0;
      v8  = v0;

      for (int b = 0; b < 16; b++) begin
        logic sign_b;
        unique case (sew)
          2'd0: begin sh_b[b] = {3'b000, vs1[b*8 +: 3]};          sign_b = vs2[b*8 + 7];           end
          2'd1: begin sh_b[b] = {2'b00,  vs1[(b>>1)*16 +: 4]};    sign_b = vs2[(b>>1)*16 + 15];    end
          2'd2: begin sh_b[b] = {1'b0,   vs1[(b>>2)*32 +: 5]};    sign_b = vs2[(b>>2)*32 + 31];    end
          2'd3: begin sh_b[b] =          vs1[(b>>3)*64 +: 6];     sign_b = vs2[(b>>3)*64 + 63];    end
        endcase
        r.sh_lo[b*3 +: 3] = sh_b[b][2:0];
        r.fill_b[b]       = is_arith ? sign_b : 1'b0;
      end

      // Stage 32 (byte swap by 4, active ONLY for SEW=64 since sh_b[5]==0 for SEW<=32)
      for (int b = 0; b < 16; b++) begin
        int lo_b;
        logic [7:0] src32;
        lo_b = b & 7;
        if (lo_b < 4) src32 = v0[(b + 4)*8 +: 8];
        else          src32 = is_rot ? v0[(b - 4)*8 +: 8] : {8{r.fill_b[b]}};
        v32[b*8 +: 8] = sh_b[b][5] ? src32 : v0[b*8 +: 8];
      end

      // Stage 16 (byte shift by 2, active for SEW=32/64 since sh_b[4]==0 for SEW<=16)
      for (int b = 0; b < 16; b++) begin
        int         lo32, lo64;
        logic [7:0] src16;
        lo32 = b & 3;
        lo64 = b & 7;
        if (sew == 2'd2) begin
          src16 = (lo32 < 2) ? v32[(b + 2)*8 +: 8]
                             : (is_rot ? v32[(b - 2)*8 +: 8] : {8{r.fill_b[b]}});
        end else begin
          src16 = (lo64 < 6) ? v32[(b + 2)*8 +: 8]
                             : (is_rot ? v32[(b - 6)*8 +: 8] : {8{r.fill_b[b]}});
        end
        v16[b*8 +: 8] = sh_b[b][4] ? src16 : v32[b*8 +: 8];
      end

      // Stage 8 (byte shift by 1, active for SEW=16/32/64 since sh_b[3]==0 for SEW==8)
      for (int b = 0; b < 16; b++) begin
        int         lo16, lo32, lo64;
        logic [7:0] src8;
        lo16 = b & 1;
        lo32 = b & 3;
        lo64 = b & 7;
        if (sew == 2'd1) begin
          src8 = (lo16 < 1) ? v16[(b + 1)*8 +: 8]
                            : (is_rot ? v16[(b - 1)*8 +: 8] : {8{r.fill_b[b]}});
        end else if (sew == 2'd2) begin
          src8 = (lo32 < 3) ? v16[(b + 1)*8 +: 8]
                            : (is_rot ? v16[(b - 3)*8 +: 8] : {8{r.fill_b[b]}});
        end else begin
          src8 = (lo64 < 7) ? v16[(b + 1)*8 +: 8]
                            : (is_rot ? v16[(b - 7)*8 +: 8] : {8{r.fill_b[b]}});
        end
        v8[b*8 +: 8] = sh_b[b][3] ? src8 : v16[b*8 +: 8];
      end

      r.mid = v8;
      return r;
    end
  endfunction

  // Phase 2 (EX2): sub-byte right-shift/rotate sh4 / sh2 / sh1 + optional bit-reverse out (~6 levels!)
  // Uses strictly constant per-byte wrap indices + independent per-half `sew_h0/sew_h1` (FO <= 45!)
  function automatic logic [127:0] exec_seg_shift_p2(
      input logic [127:0] mid,
      input logic [47:0]  sh_lo,
      input logic [15:0]  fill_b,
      input logic [1:0]   sew_h0,
      input logic [1:0]   sew_h1,
      input logic         is_left,
      input logic         is_rot
  );
    logic [127:0] v4, v2, v1;
    logic [2:0]   lnk_h0, lnk_h1;
    begin
      lnk_h0 = {(sew_h0 == 2'd3), (sew_h0 >= 2'd2), (sew_h0 != 2'd0)};
      lnk_h1 = {(sew_h1 == 2'd3), (sew_h1 >= 2'd2), (sew_h1 != 2'd0)};
      v4 = mid;
      // Stage 4 (right-shift by 4 bits within each element, constant wrap indices!)
      for (int b = 0; b < 16; b++) begin
        logic [3:0] top4, w4;
        logic       is_msb;
        unique case ((b < 8) ? sew_h0 : sew_h1)
          2'd0: begin is_msb = 1'b1;           w4 = mid[b*8 +: 4];        end
          2'd1: begin is_msb = ((b & 1) == 1); w4 = mid[(b & ~1)*8 +: 4]; end
          2'd2: begin is_msb = ((b & 3) == 3); w4 = mid[(b & ~3)*8 +: 4]; end
          2'd3: begin is_msb = ((b & 7) == 7); w4 = mid[(b & ~7)*8 +: 4]; end
        endcase
        top4 = is_msb ? (is_rot ? w4 : {4{fill_b[b]}})
                      : ((b < 15) ? mid[((b < 15) ? (b + 1) : 15)*8 +: 4] : 4'd0);
        v4[b*8 +: 8] = sh_lo[b*3 + 2] ? {top4, mid[b*8 + 4 +: 4]} : mid[b*8 +: 8];
      end
      // Stage 2 (right-shift by 2 bits within each element)
      v2 = v4;
      for (int b = 0; b < 16; b++) begin
        logic [1:0] top2, w2;
        logic       is_msb;
        unique case ((b < 8) ? sew_h0 : sew_h1)
          2'd0: begin is_msb = 1'b1;           w2 = v4[b*8 +: 2];        end
          2'd1: begin is_msb = ((b & 1) == 1); w2 = v4[(b & ~1)*8 +: 2]; end
          2'd2: begin is_msb = ((b & 3) == 3); w2 = v4[(b & ~3)*8 +: 2]; end
          2'd3: begin is_msb = ((b & 7) == 7); w2 = v4[(b & ~7)*8 +: 2]; end
        endcase
        top2 = is_msb ? (is_rot ? w2 : {2{fill_b[b]}})
                      : ((b < 15) ? v4[((b < 15) ? (b + 1) : 15)*8 +: 2] : 2'd0);
        v2[b*8 +: 8] = sh_lo[b*3 + 1] ? {top2, v4[b*8 + 2 +: 6]} : v4[b*8 +: 8];
      end
      // Stage 1 (right-shift by 1 bit within each element)
      v1 = v2;
      for (int b = 0; b < 16; b++) begin
        logic top1, w1, is_msb;
        unique case ((b < 8) ? sew_h0 : sew_h1)
          2'd0: begin is_msb = 1'b1;           w1 = v2[b*8];        end
          2'd1: begin is_msb = ((b & 1) == 1); w1 = v2[(b & ~1)*8]; end
          2'd2: begin is_msb = ((b & 3) == 3); w1 = v2[(b & ~3)*8]; end
          2'd3: begin is_msb = ((b & 7) == 7); w1 = v2[(b & ~7)*8]; end
        endcase
        top1 = is_msb ? (is_rot ? w1 : fill_b[b])
                      : ((b < 15) ? v2[((b < 15) ? (b + 1) : 15)*8] : 1'b0);
        v1[b*8 +: 8] = sh_lo[b*3 + 0] ? {top1, v2[b*8 + 1 +: 7]} : v2[b*8 +: 8];
      end
      return is_left ? bitrev_seg128(v1, lnk_h0, lnk_h1) : v1;
    end
  endfunction

  // Zvbb unary bit-manipulation (`vbrev`, `vbrev8`, `vrev8`, `vclz`, `vctz`, `vcpop`):
  //   - ECE 551/552 Area Sharing (V7/V8): Reuses the SINGLE EX1 element-wise bit/byte reverser
  //     (`rev_out` / `brev8_v`) shared with `exec_seg_shift_p1` (saving 384 MUX2s/lane) AND computes
  //     `vctz(x) == vclz(bitrev(x))`, deleting all 16x tzc8 + 8x tz16 + 4x tz32 + 2x tz64 trees!
  function automatic logic [127:0] exec_zvbb128(
      input logic [127:0] vs2,
      input logic [127:0] brev8_v,
      input logic [127:0] rev_out,
      input logic [5:0]   op,
      input logic [2:0]   sew_oh_n
  );
    logic [127:0] lzc_in, cnt_v;
    logic [3:0]   blz [16], bpc [16], c8 [16];
    logic [4:0]   lz16 [8], pc16 [8], c16 [8];
    logic [5:0]   lz32 [4], pc32 [4], c32 [4];
    logic [6:0]   c64 [2];
    logic         is_lz;
    begin
      cnt_v   = 128'd0;
      is_lz   = (op == VOP_CLZ) || (op == VOP_CTZ);
      lzc_in  = (op == VOP_CTZ) ? rev_out : vs2;
      for (int b = 0; b < 16; b++) begin
        blz[b] = lzc8(lzc_in[b*8 +: 8]);
        bpc[b] = popc8(vs2[b*8 +: 8]);
        c8[b]  = is_lz ? blz[b] : bpc[b];
      end
      for (int e = 0; e < 8; e++) begin
        lz16[e] = blz[e*2+1][3] ? {blz[e*2][3], ~blz[e*2][3], blz[e*2][2:0]} : {1'b0, blz[e*2+1]};
        pc16[e] = {1'b0, bpc[e*2]} + {1'b0, bpc[e*2+1]};
        c16[e]  = is_lz ? lz16[e] : pc16[e];
      end
      for (int e = 0; e < 4; e++) begin
        lz32[e] = lz16[e*2+1][4] ? {lz16[e*2][4], ~lz16[e*2][4], lz16[e*2][3:0]} : {1'b0, lz16[e*2+1]};
        pc32[e] = {1'b0, pc16[e*2]} + {1'b0, pc16[e*2+1]};
        c32[e]  = is_lz ? lz32[e] : pc32[e];
      end
      for (int e = 0; e < 2; e++) begin
        logic [6:0] lz64_v, pc64_v;
        lz64_v = lz32[e*2+1][5] ? {lz32[e*2][5], ~lz32[e*2][5], lz32[e*2][4:0]} : {1'b0, lz32[e*2+1]};
        pc64_v = {1'b0, pc32[e*2]} + {1'b0, pc32[e*2+1]};
        c64[e] = is_lz ? lz64_v : pc64_v;
      end

      if (!sew_oh_n[0])      for (int e = 0; e < 16; e++) cnt_v[e*8  +: 8]  = {4'd0,  c8[e]};
      else if (!sew_oh_n[1]) for (int e = 0; e < 8;  e++) cnt_v[e*16 +: 16] = {11'd0, c16[e]};
      else if (!sew_oh_n[2]) for (int e = 0; e < 4;  e++) cnt_v[e*32 +: 32] = {26'd0, c32[e]};
      else                   for (int e = 0; e < 2;  e++) cnt_v[e*64 +: 64] = {57'd0, c64[e]};

      unique case (op)
        VOP_BREV, VOP_REV8: exec_zvbb128 = rev_out;
        VOP_BREV8:          exec_zvbb128 = brev8_v;
        default:            exec_zvbb128 = cnt_v;
      endcase
    end
  endfunction

  // Static 16:1 byte-mux swizzle/shuffle (ZERO 128b $shiftx bloat!)
  function automatic logic [7:0] mux16_byte128(input logic [127:0] v, input logic [3:0] sel);
    unique case (sel)
      4'd0:  return v[  7:  0]; 4'd1:  return v[ 15:  8];
      4'd2:  return v[ 23: 16]; 4'd3:  return v[ 31: 24];
      4'd4:  return v[ 39: 32]; 4'd5:  return v[ 47: 40];
      4'd6:  return v[ 55: 48]; 4'd7:  return v[ 63: 56];
      4'd8:  return v[ 71: 64]; 4'd9:  return v[ 79: 72];
      4'd10: return v[ 87: 80]; 4'd11: return v[ 95: 88];
      4'd12: return v[103: 96]; 4'd13: return v[111:104];
      4'd14: return v[119:112]; 4'd15: return v[127:120];
    endcase
  endfunction

  // Ultra-Compact 2-Byte Eighth-Lane Swizzle/Shuffle Primitive (ECE 551/552 Area Cut):
  //   - Bottleneck (V8/V14): 4x 16:1 byte muxes cost ~1.4 kGE/lane (~2.8 kGE L2) for rare Wasm permute ops.
  //   - Structural Fix: Time-multiplex ONLY 2x 16:1 byte muxes across 8 beats (SWIZZLE) or 16 beats
  //     (SHUFFLE: vs2/vs1 pairs per 16b halfword), reusing `ln_mul_acc_q` (-0.85 kGE/lane, -1.7 kGE L2).
  function automatic logic [17:0] exec_swizzle_shuffle16(
      input logic [127:0] src_vec,
      input logic [15:0]  idx_half,
      input logic         is_shuffle
  );
    logic [15:0] out_v;
    logic [1:0]  sel_hi_m;
    begin
      out_v    = 16'd0;
      sel_hi_m = 2'd0;
      for (int i = 0; i < 2; i++) begin
        logic [7:0] idx_b, byte_v;
        idx_b           = idx_half[i*8 +: 8];
        byte_v          = mux16_byte128(src_vec, idx_b[3:0]);
        sel_hi_m[i]     = idx_b[4];
        out_v[i*8 +: 8] = is_shuffle ? byte_v : ((idx_b[7:4] == 4'd0) ? byte_v : 8'd0);
      end
      return {sel_hi_m, out_v};
    end
  endfunction

  function automatic logic is_int_mul_op(input logic [5:0] op);
    begin
      is_int_mul_op = ((op >= VOP_MUL) && (op <= VOP_NMSUB)) || (op == VOP_DOT_I16S) ||
                      (op == VOP_DOT_I8S) || (op == VOP_DOT_I8U) || (op == VOP_DOT_I8SU);
    end
  endfunction

  function automatic logic is_int_cmp_op(input logic [5:0] op);
    begin
      is_int_cmp_op = (op >= VOP_MSEQ) && (op <= VOP_MSGT);
    end
  endfunction

  function automatic logic op_needs_vd_src(input logic       is_fp,
                                           input logic [5:0] op);
    begin
      if (is_fp) begin
        op_needs_vd_src = ((op >= VFOP_MACC) && (op <= VFOP_WFMACCBF16)) ||
                          ((op >= VFOP_WFMACC) && (op <= VFOP_WFNMSAC));
      end else begin
        op_needs_vd_src = ((op >= VOP_MACC) && (op <= VOP_NMSUB)) ||
                          (op == VOP_BITSELECT) || (op == VOP_SHUFFLE) ||
                          (op == VOP_DOT_I8S) || (op == VOP_DOT_I8U) || (op == VOP_DOT_I8SU);
      end
    end
  endfunction

  // --------------------------------------------------------------------------
  // 2c. Compact Native 24x24 FP32 / FP16 (Zvfh) / BF16 (Zvfbf*) Helpers
  // --------------------------------------------------------------------------
  typedef struct packed {
    logic              sign;
    logic signed [9:0] exp;      // signed unbiased exponent ([-149..+127])
    logic [23:0]       mant;     // normalized with implicit 1 at bit 23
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

  function automatic logic [31:0] fp32_canon_nan(input logic [1:0] fmt);
    begin
      unique case (fmt)
        FP_FMT_H:    fp32_canon_nan = 32'h0000_7E00;
        FP_FMT_BF16: fp32_canon_nan = 32'h0000_7FC0;
        default:     fp32_canon_nan = 32'h7FC0_0000;
      endcase
    end
  endfunction

  function automatic logic [31:0] fp32_inf(input logic s, input logic [1:0] fmt);
    begin
      unique case (fmt)
        FP_FMT_H:    fp32_inf = {16'd0, s, 5'h1F, 10'd0};
        FP_FMT_BF16: fp32_inf = {16'd0, s, 8'hFF,  7'd0};
        default:     fp32_inf = {s, 8'hFF, 23'd0};
      endcase
    end
  endfunction

  function automatic logic [31:0] fp32_max(input logic s, input logic [1:0] fmt);
    begin
      unique case (fmt)
        FP_FMT_H:    fp32_max = {16'd0, s, 5'h1E, 10'h3FF};
        FP_FMT_BF16: fp32_max = {16'd0, s, 8'hFE,  7'h7F};
        default:     fp32_max = {s, 8'hFE, 23'h7F_FFFF};
      endcase
    end
  endfunction

  function automatic logic [31:0] fp32_zero(input logic s, input logic [1:0] fmt);
    begin
      unique case (fmt)
        FP_FMT_H,
        FP_FMT_BF16: fp32_zero = {16'd0, s, 15'd0};
        default:     fp32_zero = {s, 31'd0};
      endcase
    end
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [31:0] fp32_with_sign(input logic [31:0] raw,
                                                 input logic        s,
                                                 input logic [1:0]  fmt);
    begin
      unique case (fmt)
        FP_FMT_H,
        FP_FMT_BF16: fp32_with_sign = {16'd0, s, raw[14:0]};
        default:     fp32_with_sign = {s, raw[30:0]};
      endcase
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Unpack & normalize FP32 / FP16 / BF16 -> 24-bit mantissa + 10-bit signed exp (single-adder exp -> -1.0 kGE/lane!)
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

      // Parallel O(log N) 3x8-bit chunk LZC + 2-stage coarse/fine shift
      nz8_2 = |frac[22:15];
      nz8_1 = |frac[14:7];
      if (nz8_2)      begin lz_hi = 2'd0; c8_hi = frac[22:16]; s8 = frac; end
      else if (nz8_1) begin lz_hi = 2'd1; c8_hi = frac[14:8];  s8 = {frac[14:0], 8'd0}; end
      else            begin lz_hi = 2'd2; c8_hi = frac[6:0];   s8 = {frac[6:0], 16'd0}; end

      h4    = |c8_hi[6:3]; c4_hi = h4 ? c8_hi[6:4] : c8_hi[2:0];
      h2    = |c4_hi[2:1]; h1 = h2 ? c4_hi[2] : c4_hi[0];
      lz_lo = {!h4, !h2, !h1};
      lz    = {lz_hi, lz_lo};

      s4 = lz_lo[2] ? {s8[18:0], 4'd0} : s8;
      s2 = lz_lo[1] ? {s4[20:0], 2'd0} : s4;
      s1 = lz_lo[0] ? {s2[21:0], 1'd0} : s2;

      // Exact single-adder exponent: `~lz + (-bias+1) == (-lz-1) + (-bias+1) == -lz - bias`!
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

  // Compact 6-Stage 2:1 50-bit Right-Shifter with Per-Stage Sticky (ECE 551/552 Area Cut: -1.3 kGE/lane vs 3x 4:1!)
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

  // Compact 3-Stage 27-bit Right-Shifter with 4-Way Split Stage-1 Shift Controls (ECE 551/552):
  //   - Bottleneck (V13/V14 Sky130HD): Even 7b + st1 on `sh_lo[4:3]` exceeded 16 gate pins (17 pins) ->
  //     triggered `clkdlybuf4s50_1` (0.736 ns -> 6.749 ns).
  //   - Fix: 4-way Stage-1 `sh[4:3]` split: `sh_lo` ([4:0] = 5b), `sh_mid43` ([10:5] = 6b),
  //     `sh_st43` ([12:11] + st1), and `sh_hi` ([26:13]) -> EVERY FF bit has FO <= 12, ZERO clkdlybuf!
  function automatic logic [27:0] fp32_rshift27_sticky(input logic [26:0] x,
                                                       input logic [4:0]  sh_lo,
                                                       input logic [1:0]  sh_mid43,
                                                       input logic [1:0]  sh_st43,
                                                       input logic [4:0]  sh_hi,
                                                       input logic        ovf);
    logic [26:0] v1, v2, v3;
    logic        st1, st2, st3;
    begin
      if (ovf) begin
        return {|x, 27'd0};
      end else begin
        unique case (sh_hi[4:3])
          2'd0:    v1[26:13] = x[26:13];
          2'd1:    v1[26:13] = {8'd0, x[26:21]};
          default: v1[26:13] = 14'd0;
        endcase
        unique case (sh_st43)
          2'd0: begin v1[12:11] = x[12:11]; st1 = 1'b0;     end
          2'd1: begin v1[12:11] = x[20:19]; st1 = |x[7:0];  end
          2'd2: begin v1[12:11] = 2'd0;     st1 = |x[15:0]; end
          2'd3: begin v1[12:11] = 2'd0;     st1 = |x[23:0]; end
        endcase
        unique case (sh_mid43)
          2'd0: v1[10:5] = x[10:5];
          2'd1: v1[10:5] = x[18:13];
          2'd2: v1[10:5] = x[26:21];
          2'd3: v1[10:5] = 6'd0;
        endcase
        unique case (sh_lo[4:3])
          2'd0: v1[4:0] = x[4:0];
          2'd1: v1[4:0] = x[12:8];
          2'd2: v1[4:0] = x[20:16];
          2'd3: v1[4:0] = {2'd0, x[26:24]};
        endcase
        unique case (sh_hi[2:1])
          2'd0: v2[26:13] = v1[26:13];
          2'd1: v2[26:13] = {2'd0, v1[26:15]};
          2'd2: v2[26:13] = {4'd0, v1[26:17]};
          2'd3: v2[26:13] = {6'd0, v1[26:19]};
        endcase
        unique case (sh_lo[2:1])
          2'd0: begin v2[12:0] = v1[12:0]; st2 = 1'b0;     end
          2'd1: begin v2[12:0] = v1[14:2]; st2 = |v1[1:0]; end
          2'd2: begin v2[12:0] = v1[16:4]; st2 = |v1[3:0]; end
          2'd3: begin v2[12:0] = v1[18:6]; st2 = |v1[5:0]; end
        endcase
        v3[26:13] = sh_hi[0] ? {1'd0, v2[26:14]} : v2[26:13];
        v3[12:0]  = sh_lo[0] ? v2[13:1]          : v2[12:0];
        st3       = sh_lo[0] & v2[0];
        return {(st1 | st2 | st3), v3};
      end
    end
  endfunction

  // Fast 4-Block (16+16+16+16) Parallel Carry-Select 65-bit Incrementer (ECE 551/552):
  //   - Bottleneck (V12 M1): Behavioral 64b `+ 64'd1` in `AUX_FI2` chained 64 carries from
  //     `aux_ps_q[0]` (fo=27 -> 1.46 ns clkdlybuf4s50_1 -> 7.492 ns Sky130HD).
  //   - Fix: Four parallel 16-bit incrementers + 3-bit carry lookahead cap bit-0 fanout <= 8
  //     and cut carry depth 4x (~2.5 ns faster on Sky130HD!).
  function automatic logic [64:0] inc64_4blk(input logic [63:0] v);
    logic [15:0] b0, b1, b2, b3, p0, p1, p2, p3;
    logic        a0, a1, a2, a3, c1, c2, c3, c4;
    begin
      b0 = v[15:0];  b1 = v[31:16]; b2 = v[47:32]; b3 = v[63:48];
      p0 = b0 + 16'd1; p1 = b1 + 16'd1; p2 = b2 + 16'd1; p3 = b3 + 16'd1;
      a0 = &b0; a1 = &b1; a2 = &b2; a3 = &b3;
      c1 = a0;
      c2 = a0 & a1;
      c3 = a0 & a1 & a2;
      c4 = a0 & a1 & a2 & a3;
      return {c4, (c3 ? p3 : b3), (c2 ? p2 : b2), (c1 ? p1 : b1), p0};
    end
  endfunction

  // Phase-2 IEEE-754 Round & Pack with Speculative 2-Block (12+12) Parallel `q24 + 1` (ECE 551/552):
  //   - Bottleneck (V5/V12 Sky130HD): Serial `rshift27 -> inc -> 24b CPA` hit 7.59 ns.
  //   - Fix: Compute 2-block parallel `q_p1 = q24 + 1` simultaneously with sticky/inex/inc and
  //     select `q_rnd = inc ? q_p1 : {1'b0, q24}` at the end, cutting incrementer depth in half!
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
        mosaic_pkg::FP_RM_RNE: inc = g & (rb | sb | q24[0]);
        mosaic_pkg::FP_RM_RTZ: inc = 1'b0;
        mosaic_pkg::FP_RM_RDN: inc = sign & inex;
        mosaic_pkg::FP_RM_RUP: inc = (~sign) & inex;
        mosaic_pkg::FP_RM_RMM: inc = g;
        default:               inc = g & (rb | sb | q24[0]);
      endcase
      q_rnd  = inc ? q_p1 : {1'b0, q24};
      rm_max = (rm == mosaic_pkg::FP_RM_RTZ) ||
               ((rm == mosaic_pkg::FP_RM_RUP) && sign) ||
               ((rm == mosaic_pkg::FP_RM_RDN) && !sign);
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

  // Compact Factored Hot Fast Ops (SGNJ/N/X, MIN/MAX, MFEQ..MFGE — SINGLE 31b subtractor!):
  //   - Bottleneck (V5): Separate `<`, `==`, and 10-way 32b case mux replicated 4x/lane cost ~7.0 kGE/lane.
  //   - Fix: Single 32b subtraction `{0,ma}-{0,mb}` yields both `mag_lt` & `mag_eq`, while factoring
  //     SGNJ (1-bit sign patch), MIN/MAX (1-bit mux), and CMP (1-bit LSB) cuts area by ~2.5x!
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

      if ((op == VFOP_MFEQ) || (op == VFOP_MFNE))      cmp_v = (!any_nan) && eq;
      else if ((op == VFOP_MFLT) || (op == VFOP_MFGT)) cmp_v = (!any_nan) && lt;
      else                                             cmp_v = (!any_nan) && (lt || eq);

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

  // Shared 1x/lane rare ops: CLASS, REC7, RSQRT7 (NOT replicated 4x!)
  function automatic fp32_res_t fp32_rare_est_cls(input fp32_unp_t ua,
                                                  input logic [5:0] op,
                                                  input logic [1:0] fmt,
                                                  input logic [2:0] rm);
    fp32_res_t         r;
    logic [9:0]        cls_m;
    logic [6:0]        sig7;
    logic              is_rec7, odd, rm_max;
    logic signed [9:0] bias_s, onorm_s, obias_s, two_bias_s;
    begin
      r = '0;
      if (op == VFOP_CLASS) begin
        cls_m = 10'd0;
        if (ua.is_nan)       cls_m = ua.is_snan ? 10'h100 : 10'h200;
        else if (ua.is_inf)  cls_m = ua.sign    ? 10'h001 : 10'h080;
        else if (ua.is_zero) cls_m = ua.sign    ? 10'h008 : 10'h010;
        else if (ua.is_sub)  cls_m = ua.sign    ? 10'h004 : 10'h020;
        else                 cls_m = ua.sign    ? 10'h002 : 10'h040;
        r.bits = {22'd0, cls_m};
      end else begin
        is_rec7    = (op == VFOP_REC7);
        bias_s     = (fmt == FP_FMT_H) ? 10'sd15 : 10'sd127;
        two_bias_s = {bias_s[8:0], 1'b0};
        onorm_s    = (bias_s - 10'sd1) - ua.exp;
        obias_s    = ((two_bias_s - 10'sd1) - ua.exp) >>> 1;
        odd        = ~ua.exp[0];
        sig7       = is_rec7 ? VPU_REC7_TBL[ua.mant[22:16]]
                             : (odd ? VPU_RSQRT7_ODD[ua.mant[22:17]] : VPU_RSQRT7_EVEN[ua.mant[22:17]]);
        rm_max     = (rm == mosaic_pkg::FP_RM_RTZ) ||
                     ((rm == mosaic_pkg::FP_RM_RUP) && ua.sign) ||
                     ((rm == mosaic_pkg::FP_RM_RDN) && !ua.sign);
        if (ua.is_nan) begin
          r.flags = {ua.is_snan, 4'b0000};
          r.bits  = fp32_canon_nan(fmt);
        end else if (ua.is_zero) begin
          r.flags = 5'b01000;
          r.bits  = fp32_inf(ua.sign, fmt);
        end else if (ua.is_inf) begin
          if (!is_rec7 && ua.sign) begin
            r.flags = 5'b10000;
            r.bits  = fp32_canon_nan(fmt);
          end else begin
            r.bits  = fp32_zero(is_rec7 ? ua.sign : 1'b0, fmt);
          end
        end else if (!is_rec7 && ua.sign) begin
          r.flags = 5'b10000;
          r.bits  = fp32_canon_nan(fmt);
        end else if (is_rec7) begin
          if (onorm_s > two_bias_s) begin
            r.flags = 5'b00101;
            r.bits  = rm_max ? fp32_max(ua.sign, fmt) : fp32_inf(ua.sign, fmt);
          end else if (onorm_s <= 10'sd0) begin
            unique case (fmt)
              FP_FMT_H:    r.bits = (onorm_s == 10'sd0) ? {16'd0, ua.sign, 5'd0, 1'b1, sig7, 2'd0}
                                                        : {16'd0, ua.sign, 5'd0, 2'b01, sig7, 1'd0};
              FP_FMT_BF16: r.bits = (onorm_s == 10'sd0) ? {16'd0, ua.sign, 8'd0, 1'b1, sig7[6:1]}
                                                        : {16'd0, ua.sign, 8'd0, 2'b01, sig7[6:2]};
              default:     r.bits = (onorm_s == 10'sd0) ? {ua.sign, 8'd0, 1'b1, sig7, 15'd0}
                                                        : {ua.sign, 8'd0, 2'b01, sig7, 14'd0};
            endcase
          end else begin
            unique case (fmt)
              FP_FMT_H:    r.bits = {16'd0, ua.sign, onorm_s[4:0], sig7, 3'b0};
              FP_FMT_BF16: r.bits = {16'd0, ua.sign, onorm_s[7:0], sig7};
              default:     r.bits = {ua.sign, onorm_s[7:0], sig7, 16'b0};
            endcase
          end
        end else begin
          unique case (fmt)
            FP_FMT_H:    r.bits = {16'd0, ua.sign, obias_s[4:0], sig7, 3'b0};
            FP_FMT_BF16: r.bits = {16'd0, ua.sign, obias_s[7:0], sig7};
            default:     r.bits = {ua.sign, obias_s[7:0], sig7, 16'b0};
          endcase
        end
      end
      return r;
    end
  endfunction

  // Shared 1x/lane FP32/FP16/BF16 -> 32b/16b signed/unsigned integer convert (runs in FDS!)
  function automatic fp32_res_t fp32_cvt_fi(input fp32_unp_t ua,
                                            input logic      is_sgn,
                                            input logic      is_i16,
                                            input logic [2:0] rm);
    fp32_res_t         r;
    logic signed [9:0] sh_r_s, sh_l_s;
    logic [27:0]       sh_raw;
    logic [31:0]       q32;
    logic [32:0]       mag33, lim_neg, lim_pos, lim_u;
    logic              g, rb, sb, inex, inc, ovf_hi;
    logic [31:0]       max_u, max_s, min_s;
    begin
      r       = '0;
      max_u   = is_i16 ? 32'h0000_FFFF : 32'hFFFF_FFFF;
      max_s   = is_i16 ? 32'h0000_7FFF : 32'h7FFF_FFFF;
      min_s   = is_i16 ? 32'hFFFF_8000 : 32'h8000_0000;
      lim_neg = is_i16 ? 33'h0_0000_8000 : 33'h0_8000_0000;
      lim_pos = is_i16 ? 33'h0_0000_7FFF : 33'h0_7FFF_FFFF;
      lim_u   = is_i16 ? 33'h0_0000_FFFF : 33'h0_FFFF_FFFF;
      if (ua.is_nan) begin
        r.flags = 5'b10000;
        r.bits  = is_sgn ? max_s : max_u;
      end else if (ua.is_inf) begin
        r.flags = 5'b10000;
        r.bits  = ua.sign ? (is_sgn ? min_s : 32'd0) : (is_sgn ? max_s : max_u);
      end else if (ua.is_zero) begin
        r.bits  = 32'd0;
      end else begin
        sh_r_s = 10'sd23 - ua.exp;
        sh_l_s = ua.exp - 10'sd23;
        ovf_hi = is_i16 ? (ua.exp >= 10'sd16) : (ua.exp >= 10'sd32);
        if (ua.exp >= 10'sd23) begin
          q32 = ({8'd0, ua.mant}) << sh_l_s[3:0];
          g   = 1'b0; rb = 1'b0; sb = 1'b0;
        end else begin
          sh_raw = fp32_rshift27_sticky({1'b0, ua.mant, 2'b00}, sh_r_s[4:0], sh_r_s[4:3], sh_r_s[4:3], sh_r_s[4:0], (sh_r_s >= 10'sd27));
          q32    = {8'd0, sh_raw[25:2]};
          g      = sh_raw[1];
          rb     = sh_raw[0];
          sb     = sh_raw[27];
        end
        inex = g | rb | sb;
        unique case (rm)
          mosaic_pkg::FP_RM_RNE: inc = g & (rb | sb | q32[0]);
          mosaic_pkg::FP_RM_RTZ: inc = 1'b0;
          mosaic_pkg::FP_RM_RDN: inc = ua.sign & inex;
          mosaic_pkg::FP_RM_RUP: inc = (~ua.sign) & inex;
          mosaic_pkg::FP_RM_RMM: inc = g;
          default:               inc = g & (rb | sb | q32[0]);
        endcase
        mag33 = {1'b0, q32} + {32'd0, inc};
        if (is_sgn) begin
          if (ua.sign) begin
            if (ovf_hi || (mag33 > lim_neg)) begin
              r.flags = 5'b10000;
              r.bits  = min_s;
            end else begin
              r.flags = {4'b0000, inex};
              r.bits  = (~mag33[31:0]) + 32'd1;
            end
          end else begin
            if (ovf_hi || (mag33 > lim_pos)) begin
              r.flags = 5'b10000;
              r.bits  = max_s;
            end else begin
              r.flags = {4'b0000, inex};
              r.bits  = mag33[31:0];
            end
          end
        end else begin
          if (ua.sign) begin
            if (ovf_hi || (mag33 != 33'd0)) begin
              r.flags = 5'b10000;
              r.bits  = 32'd0;
            end else begin
              r.flags = {4'b0000, inex};
              r.bits  = 32'd0;
            end
          end else begin
            if (ovf_hi || (mag33 > lim_u)) begin
              r.flags = 5'b10000;
              r.bits  = max_u;
            end else begin
              r.flags = {4'b0000, inex};
              r.bits  = mag33[31:0];
            end
          end
        end
      end
      return r;
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Compact FP64/Unified-AUX helpers (instantiated ONLY when VEC_FP64_MODE == 1!)
  typedef struct packed {
    logic [107:0] s;
    logic [107:0] c;
  } csa108_t;

  function automatic csa108_t aux_csa3_108(input logic [107:0] a,
                                           input logic [107:0] b,
                                           input logic [107:0] c);
    csa108_t r;
    begin
      r.s = a ^ b ^ c;
      r.c = {((a[106:0] & b[106:0]) | (a[106:0] & c[106:0]) | (b[106:0] & c[106:0])), 1'b0};
      return r;
    end
  endfunction

  function automatic logic [108:0] aux_rshift108_sticky(input logic [107:0] x,
                                                        input logic [6:0]   sh_lo,
                                                        input logic [6:0]   sh_hi,
                                                        input logic         ovf);
    logic [107:0] s1, s2, s3, s4, s5, s6, s7;
    logic         st;
    begin
      if (ovf) begin
        return {|x, 108'd0};
      end else begin
        st = 1'b0;
        st = st | (sh_lo[6] & (|x[63:0]));
        s1[53:0]   = sh_lo[6] ? {10'd0, x[107:64]} : x[53:0];
        s1[107:54] = sh_hi[6] ? 54'd0              : x[107:54];
        st = st | (sh_lo[5] & (|s1[31:0]));
        s2[53:0]   = sh_lo[5] ? s1[85:32]           : s1[53:0];
        s2[107:54] = sh_hi[5] ? {32'd0, s1[107:86]} : s1[107:54];
        st = st | (sh_lo[4] & (|s2[15:0]));
        s3[53:0]   = sh_lo[4] ? s2[69:16]           : s2[53:0];
        s3[107:54] = sh_hi[4] ? {16'd0, s2[107:70]} : s2[107:54];
        st = st | (sh_lo[3] & (|s3[7:0]));
        s4[53:0]   = sh_lo[3] ? s3[61:8]            : s3[53:0];
        s4[107:54] = sh_hi[3] ? {8'd0, s3[107:62]}  : s3[107:54];
        st = st | (sh_lo[2] & (|s4[3:0]));
        s5[53:0]   = sh_lo[2] ? s4[57:4]            : s4[53:0];
        s5[107:54] = sh_hi[2] ? {4'd0, s4[107:58]}  : s4[107:54];
        st = st | (sh_lo[1] & (|s5[1:0]));
        s6[53:0]   = sh_lo[1] ? s5[55:2]            : s5[53:0];
        s6[107:54] = sh_hi[1] ? {2'd0, s5[107:56]}  : s5[107:54];
        st = st | (sh_lo[0] & s6[0]);
        s7[53:0]   = sh_lo[0] ? s6[54:1]            : s6[53:0];
        s7[107:54] = sh_hi[0] ? {1'b0, s6[107:55]}  : s6[107:54];
        return {st, s7};
      end
    end
  endfunction

  function automatic logic [56:0] aux_rshift56_sticky(input logic [55:0] x,
                                                      input logic [5:0]  sh,
                                                      input logic        ovf);
    logic [55:0] s1, s2, s3, s4, s5, s6;
    logic        st;
    begin
      if (ovf) begin
        return {|x, 56'd0};
      end else begin
        st = 1'b0;
        st = st | (sh[5] & (|x[31:0]));  s1 = sh[5] ? {32'd0, x[55:32]} : x;
        st = st | (sh[4] & (|s1[15:0])); s2 = sh[4] ? {16'd0, s1[55:16]} : s1;
        st = st | (sh[3] & (|s2[7:0]));  s3 = sh[3] ? {8'd0,  s2[55:8]}  : s2;
        st = st | (sh[2] & (|s3[3:0]));  s4 = sh[2] ? {4'd0,  s3[55:4]}  : s3;
        st = st | (sh[1] & (|s4[1:0]));  s5 = sh[1] ? {2'd0,  s4[55:2]}  : s4;
        st = st | (sh[0] & s5[0]);       s6 = sh[0] ? {1'd0,  s5[55:1]}  : s5;
        return {st, s6};
      end
    end
  endfunction

  // ==========================================================================
  // 3. Optional Built-In Reset-Free 2R1W $mem_v2 VRF SRAM (`INTERNAL_VRF=1`)
  // ==========================================================================
  logic [4:0]        vrf_r0_addr_c, vrf_r1_addr_c;
  logic [DATA_W-1:0] vrf_r0_data_q, vrf_r1_data_q;
  logic              vrf_wb_en_c;
  logic [4:0]        vrf_wb_addr_c;
  logic [DATA_W-1:0] vrf_wb_data_c;
  logic [MASK_W-1:0] v0_shadow_q;

  typedef struct packed {
    logic              is_fp;
    logic              is_wasm;
    logic [1:0]        fp_fmt;
    logic [5:0]        op;
    logic [1:0]        form;
    logic [1:0]        sew;
    logic              vta;
    logic              vma;
    logic [1:0]        vxrm;
    logic [2:0]        frm;
    logic [VL_W-1:0]   vl;
    logic [IDX_W-1:0]  vstart;
    logic [IDX_W-1:0]  elem_base;
    logic              mask_en;
    logic              use_vrf;
    logic [4:0]        vd;
    logic [4:0]        vs2;
    logic [63:0]       scalar;
    logic [7:0]        tag;
  } req_meta_t;

  // Compact Shared-Hold metadata without 64b scalar / vs2 (scalar already splatted into eff_vs1_c -> -69 FFs!)
  typedef struct packed {
    logic              is_fp;
    logic              is_wasm;
    logic [1:0]        fp_fmt;
    logic [5:0]        op;
    logic [1:0]        form;
    logic [1:0]        sew;
    logic              vta;
    logic              vma;
    logic [1:0]        vxrm;
    logic [2:0]        frm;
    logic [VL_W-1:0]   vl;
    logic [IDX_W-1:0]  vstart;
    logic [IDX_W-1:0]  elem_base;
    logic              mask_en;
    logic              use_vrf;
    logic [4:0]        vd;
    logic [7:0]        tag;
  } sh_meta_t;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic sh_meta_t to_sh_meta(input req_meta_t m);
  /* verilator lint_on UNUSEDSIGNAL */
    sh_meta_t r;
    begin
      r.is_fp     = m.is_fp;
      r.is_wasm   = m.is_wasm;
      r.fp_fmt    = m.fp_fmt;
      r.op        = m.op;
      r.form      = m.form;
      r.sew       = m.sew;
      r.vta       = m.vta;
      r.vma       = m.vma;
      r.vxrm      = m.vxrm;
      r.frm       = m.frm;
      r.vl        = m.vl;
      r.vstart    = m.vstart;
      r.elem_base = m.elem_base;
      r.mask_en   = m.mask_en;
      r.use_vrf   = m.use_vrf;
      r.vd        = m.vd;
      r.tag       = m.tag;
      return r;
    end
  endfunction

  logic              rf_valid_q;
  (* keep *) logic   rf_valid_meta_n_q, rf_valid_sc_q, rf_valid_mask_q;
  (* keep *) logic   rf_need_vd_q;
  // Per-16b-slice strictly unmergeable RF read/fwd enables (ECE 551/552 Sky130HD FO <= 16 Closure):
  //   - Bottleneck (V14 Sky130HD): Single `vrf_rd_en1_c` (130 loads) & `rf_fwd_en0_c` (71 loads) mapped
  //     to `lpflow_clkbufkapwr_1` (1.93 ns) + `nand2b_4` (1.32 ns) = 7.23 ns R2R / 8.30 ns ALL.
  //   - Fix: Pre-registered `int_pipe_busy_q`/`fp32_fma_busy_q`/`aux_busy_q`/`out_credit_lt8_q` cut
  //     `req_ready_noflush` to 3 gates, while 16b-sliced `rf_need_vd_*_s_q` cap EVERY VRF/FWD `/DE` net <= 16 loads!
  (* keep *) logic [VPU_LANES*8-1:0] rf_need_vd_r0_s_q, rf_need_vd_r1_s_q, rf_need_vd_fw_s_q;
  logic              req_ready_noflush_c, req_ready_nf_0_c, req_ready_nf_1_c, req_ready_nf_m_c;
  // Per-64b-slice alternating-polarity RF mux controls (ECE 551/552 Fanout Cap):
  //   - Bottleneck (V8): `rf_valid_q` merged with `rf_valid_s_q[0]` (both rst=0, EN=1), piling 370
  //     data/meta/ctrl loads onto `rf_valid_s_q[0]` (1.87 ns N45 / 10.46 ns Sky130HD!).
  //   - Fix: Isolate `rf_valid_q` (~12 ctrl loads, EN=1), `rf_valid_meta_n_q` (eff_meta/mask, rst=1,
  //     distinct EN), and `rf_valid_s_q` (per-64b data muxes, distinct EN) so opt_merge NEVER collapses them!
  (* keep *) logic [VPU_LANES*2-1:0] rf_valid_s_q, rf_3src_vv_s_q, rf_needs_vd_s_q;
  (* keep *) logic [VPU_LANES*2-1:0] rf_fwd_r0_s_q, rf_fwd_r1_s_q;
  logic              rf_is_fp64_q,  rf_is_fp_sign_fast_q, rf_is_fp32_pipe_q, rf_is_aux_q, rf_fp32_need_vd_q;
  logic              req_is_fp64_c, req_is_fp_sign_fast_c, req_is_fp32_pipe_c, req_is_fp32_ds_c, req_is_fp64_exec_c, req_is_aux_c, req_fp32_need_vd_c;
  logic              rf_3src_vv_req_c;
  req_meta_t         rf_meta_q;
  logic              vrf_ext_rd_v_q;
  logic [DATA_W-1:0] rf_fwd_data_q;

  // Shared Hold Register (declared before g_int_vrf so 3-src VRF Cycle 1->2 & in-place AUX reuse it -> -384 FFs/lane!)
  (* keep *) logic                   sh_hold_we_meta_q;
  (* keep *) logic [VPU_LANES*2-1:0] sh_hold_we_vs2_q, sh_hold_we_vs1_q, sh_hold_we_vd_old_q;
  sh_meta_t                          sh_hold_meta_q;
  logic [DATA_W-1:0]                 sh_hold_vs2_q, sh_hold_vs1_q, sh_hold_vd_old_q;
  logic [MASK_W-1:0]                 sh_hold_mask_q;
  logic                              aux_vd_wr_en_next_c;
  logic [VPU_LANES*2-1:0]            aux_vd_wr_en_c;
  logic [DATA_W-1:0]                 aux_vd_wr_data_c;

  logic              pipe_accept_c;
  logic              eff_req_valid_c;
  req_meta_t         eff_meta_c;
  logic [DATA_W-1:0] rf_r0_fwd_c, rf_r1_fwd_c;
  logic [DATA_W-1:0] rf_eff_vs2_c, rf_eff_vs1_c, rf_eff_vd_old_c;
  logic [DATA_W-1:0] eff_vs2_c, eff_vs1_c, eff_vd_old_c;
  logic [MASK_W-1:0] eff_mask_c;

  // Credit-Gated 8-Entry Power-of-2 Output Drain FIFO (ECE 551/552 Pure Registered Read):
  //   - Bottleneck (V8): Empty-FIFO bypass (`out_fifo_bypass_c`) pushed `aux_st_q`/`flush_i` into
  //     `out_fifo_has_room_c -> req_ready_o -> vrf_r1_data_q/DE` (8.04 ns Sky130HD) and added +1.8 kGE muxes.
  //   - Fix: Merging F0+F1 into a 7-stage FP32 pipeline (with registered F6 `fp32_f6_bits_q`) fits
  //     losslessly inside `OUT_FIFO_DEPTH = 8` at exact II = 1.00 (16/16 cycles) with ZERO empty bypass!
  //     Per-16b-slice distinct reset XOR masks `3'(s)` prevent Yosys opt_merge (FO <= 32 pins/bit even on L2!).
  localparam int unsigned OUT_FIFO_DEPTH = 8;
  logic [DATA_W-1:0] out_fifo_data_q      [OUT_FIFO_DEPTH];
  logic              out_fifo_is_mask_q   [OUT_FIFO_DEPTH];
  logic [4:0]        out_fifo_fflags_q    [OUT_FIFO_DEPTH];
  logic              out_fifo_vxsat_q     [OUT_FIFO_DEPTH];
  logic              out_fifo_illegal_q   [OUT_FIFO_DEPTH];
  logic              out_fifo_fp64_trap_q [OUT_FIFO_DEPTH];
  logic [7:0]        out_fifo_tag_q       [OUT_FIFO_DEPTH];
  logic [4:0]        out_fifo_vd_q        [OUT_FIFO_DEPTH];
  logic              out_fifo_wr_vrf_q    [OUT_FIFO_DEPTH];
  (* keep *) logic [2:0] out_fifo_rd_ptr_ctrl_q, out_fifo_rd_ptr_m_n_q;
  (* keep *) logic [2:0] out_fifo_rd_ptr_d_q [VPU_LANES*8];
  // Output Drain FIFO one-hot active-low write ring (NOR2-friendly on Sky130HD: no and2_0!)
  logic [OUT_FIFO_DEPTH-1:0] out_fifo_wr_oh_n_q;
  logic [3:0]        out_fifo_cnt_q, out_credit_q;
  logic              out_credit_lt8_q, out_credit_eq8_q, out_fifo_nonempty_q;
  logic              out_fifo_push_c, out_fifo_nonempty_c, out_fifo_pop_c, out_fifo_has_room_c;
  logic [DATA_W-1:0] out_fifo_rd_data_c;
  logic [2:0]        rsp_rp_m_c;

  // Unified push payload into Output Drain FIFO (driven in Section 7)
  logic [DATA_W-1:0] fifo_push_data_c;
  logic              fifo_push_is_mask_c, fifo_push_vxsat_c, fifo_push_illegal_c;
  logic              fifo_push_fp64_trap_c, fifo_push_wr_vrf_c;
  logic [4:0]        fifo_push_fflags_c, fifo_push_vd_c;
  logic [7:0]        fifo_push_tag_c;

  assign out_fifo_nonempty_c = out_fifo_nonempty_q;
  assign out_fifo_pop_c      = out_fifo_nonempty_c && rsp_ready_i && !flush_i;
  // Pre-registered credit flags (`out_credit_q = out_fifo_cnt_q + inflight_cnt_q`): ZERO 5b adder & ZERO flush_i!
  assign out_fifo_has_room_c = out_credit_lt8_q || (out_fifo_nonempty_q && rsp_ready_i && out_credit_eq8_q);
  assign rsp_rp_m_c          = ~out_fifo_rd_ptr_m_n_q;

  always_comb begin : out_fifo_rd_mux
    out_fifo_rd_data_c = '0;
    for (int s = 0; s < VPU_LANES*8; s++) begin
      logic [2:0] rps;
      rps = out_fifo_rd_ptr_d_q[s] ^ 3'(s);
      out_fifo_rd_data_c[s*16 +: 16] = out_fifo_data_q[rps][s*16 +: 16];
    end
  end

  assign vrf_wb_en_c   = INTERNAL_VRF && out_fifo_pop_c &&
                         out_fifo_wr_vrf_q[rsp_rp_m_c] && !out_fifo_illegal_q[rsp_rp_m_c];
  assign vrf_wb_addr_c = out_fifo_vd_q[rsp_rp_m_c];
  assign vrf_wb_data_c = out_fifo_rd_data_c;

  if (INTERNAL_VRF) begin : g_int_vrf
    // NOTE (ECE 551/552 Sky130HD Synthesis Hygiene): NEVER put `(* keep *)` on combinational wires!
    //   - Bottleneck (V12/V14): Single 130-load `vrf_rd_en1_c` and `flush_i` inside `rf_launch` drove
    //     Sky130HD `vrf_r1_data_q/DE` to 7.23 ns R2R / 8.30 ns ALL.
    //   - Fix: Decouple `flush_i` (rf_ctrl_ff clears valid/ext_rd_v on flush_i anyway) and slice VRF/FWD
    //     enables per 16 bits using distinct `rf_need_vd_*_s_q` + 4 unmergeable `rf_launch_*_c` copies (FO <= 16!).
    localparam logic [VPU_LANES*8-1:0] RF_VD_POL = {VPU_LANES*4{2'b10}};
    logic              rf_launch_vrf_c, rf_req_3src_vv_c, rf_req_needs_vd_c;
    logic              rf_launch_r0_c, rf_launch_r1_c, rf_launch_fw_c, rf_launch_m_c;
    logic [VPU_LANES*8-1:0] rf_fwd_en_s_c;
    logic              vrf_wr_fire_c, vrf_rd_is_ext_c;
    logic [4:0]        vrf_wr_addr_eff_c;
    logic [DATA_W-1:0] vrf_wr_data_eff_c;

    assign rf_req_needs_vd_c = op_needs_vd_src(req_is_fp_i, req_op_i) ||
                               (!req_is_wasm_i && ((req_mask_en_i && !req_vma_i) ||
                                                   !req_vta_i || (req_vstart_i != '0)));
    assign rf_req_3src_vv_c  = (req_form_i == FORM_VV) && rf_req_needs_vd_c;
    assign rf_3src_vv_req_c  = rf_req_3src_vv_c;
    assign rf_launch_vrf_c   = req_valid_i && req_ready_noflush_c && req_use_vrf_i;
    assign rf_launch_r0_c    = req_valid_i && req_ready_nf_0_c    && req_use_vrf_i;
    assign rf_launch_r1_c    = req_valid_i && req_ready_nf_1_c    && req_use_vrf_i;
    assign rf_launch_fw_c    = req_valid_i && req_ready_noflush_c && req_use_vrf_i;
    assign rf_launch_m_c     = req_valid_i && req_ready_nf_m_c    && req_use_vrf_i;
    assign vrf_rd_is_ext_c   = vrf_ext_rd_en_i && !rf_launch_vrf_c && !rf_need_vd_q;
    for (genvar s = 0; s < VPU_LANES*8; s++) begin : g_rf_fwd_en
      assign rf_fwd_en_s_c[s] = rf_launch_fw_c || (rf_need_vd_fw_s_q[s] ^ s[0]);
    end

    always_comb begin : vrf_rd_addr_mux
      if (rf_need_vd_q) begin
        vrf_r0_addr_c = rf_meta_q.vs2;
        vrf_r1_addr_c = rf_meta_q.vd;
      end else if (rf_launch_vrf_c) begin
        vrf_r0_addr_c = req_vs2_i;
        vrf_r1_addr_c = ((req_form_i != FORM_VV) && rf_req_needs_vd_c) ? req_vd_i : req_vs1_i;
      end else begin
        vrf_r0_addr_c = vrf_ext_rd_addr_i;
        vrf_r1_addr_c = 5'd0;
      end
    end

    assign vrf_wr_fire_c     = vrf_wb_en_c || (vrf_ext_wr_en_i && !vrf_wb_en_c);
    assign vrf_wr_addr_eff_c = vrf_wb_en_c ? vrf_wb_addr_c : vrf_ext_wr_addr_i;

    if (VPU_LANES == 1) begin : g_vrf_1lane
      logic [127:0] vrf_mem_q [32];
      logic [127:0] vrf_r0_word_c, vrf_r1_word_c;
      logic [7:0]   vrf_rd_en0_s_c, vrf_rd_en1_s_c;
      assign vrf_r0_word_c = vrf_mem_q[vrf_r0_addr_c];
      assign vrf_r1_word_c = vrf_mem_q[vrf_r1_addr_c];
      for (genvar s = 0; s < 8; s++) begin : g_vrf_en1
        assign vrf_rd_en0_s_c[s] = rf_launch_r0_c || (rf_need_vd_r0_s_q[s] ^ s[0]) || vrf_rd_is_ext_c;
        assign vrf_rd_en1_s_c[s] = rf_launch_r1_c || (rf_need_vd_r1_s_q[s] ^ s[0]);
      end
      assign vrf_wr_data_eff_c = vrf_wb_en_c ? vrf_wb_data_c : vrf_ext_wr_data_i;
      always_ff @(posedge clk_i) begin : vrf_sram_1l
        if (vrf_wr_fire_c) begin
          vrf_mem_q[vrf_wr_addr_eff_c] <= vrf_wr_data_eff_c;
          if (vrf_wr_addr_eff_c == 5'd0) v0_shadow_q <= vrf_wr_data_eff_c[MASK_W-1:0];
        end
        for (int s = 0; s < 8; s++) begin
          if (vrf_rd_en0_s_c[s]) vrf_r0_data_q[s*16 +: 16] <= vrf_r0_word_c[s*16 +: 16];
          if (vrf_rd_en1_s_c[s]) vrf_r1_data_q[s*16 +: 16] <= vrf_r1_word_c[s*16 +: 16];
        end
      end
      assign vrf_ext_rd_data_o = vrf_r0_data_q;
    end else begin : g_vrf_2lane
      logic [127:0] vrf_even_q [16], vrf_odd_q [16];
      logic [127:0] r0_e_w_c, r0_o_w_c, r1_e_w_c, r1_o_w_c;
      logic [127:0] r0_e_q, r0_o_q, r1_e_q, r1_o_q;
      (* keep *) logic [15:0] r0_odd_s_q, r1_odd_s_q;
      logic [3:0]   r0_idx_c, r1_idx_c, w_idx_c;
      logic         wb_odd_c, w_even_en_c, w_odd_en_c;
      logic [127:0] w_even_d_c, w_odd_d_c;
      logic [7:0]   vrf_rd_en_r0e_s_c, vrf_rd_en_r0o_s_c, vrf_rd_en_r1e_s_c, vrf_rd_en_r1o_s_c;

      for (genvar s = 0; s < 8; s++) begin : g_vrf_en2
        assign vrf_rd_en_r0e_s_c[s] = rf_launch_r0_c || (rf_need_vd_r0_s_q[s]     ^ s[0]) || vrf_rd_is_ext_c;
        assign vrf_rd_en_r0o_s_c[s] = rf_launch_r0_c || (rf_need_vd_r0_s_q[s + 8] ^ s[0]) || vrf_rd_is_ext_c;
        assign vrf_rd_en_r1e_s_c[s] = rf_launch_r1_c || (rf_need_vd_r1_s_q[s]     ^ s[0]);
        assign vrf_rd_en_r1o_s_c[s] = rf_launch_r1_c || (rf_need_vd_r1_s_q[s + 8] ^ s[0]);
      end
      assign r0_idx_c          = vrf_r0_addr_c[4:1];
      assign r1_idx_c          = vrf_r1_addr_c[4:1];
      assign w_idx_c           = vrf_wr_addr_eff_c[4:1];
      assign r0_e_w_c          = vrf_even_q[r0_idx_c];
      assign r0_o_w_c          = vrf_odd_q[r0_idx_c];
      assign r1_e_w_c          = vrf_even_q[r1_idx_c];
      assign r1_o_w_c          = vrf_odd_q[r1_idx_c];
      assign wb_odd_c          = vrf_wb_en_c && vrf_wb_addr_c[0];
      assign w_even_en_c       = vrf_wb_en_c ? 1'b1 : (vrf_ext_wr_en_i && !vrf_ext_wr_addr_i[0]);
      assign w_odd_en_c        = vrf_wb_en_c ? 1'b1 : (vrf_ext_wr_en_i &&  vrf_ext_wr_addr_i[0]);
      assign w_even_d_c        = vrf_wb_en_c ? (wb_odd_c ? vrf_wb_data_c[255:128] : vrf_wb_data_c[127:0])
                                             : vrf_ext_wr_data_i;
      assign w_odd_d_c         = vrf_wb_en_c ? (wb_odd_c ? vrf_wb_data_c[127:0]   : vrf_wb_data_c[255:128])
                                             : vrf_ext_wr_data_i;
      assign vrf_wr_data_eff_c = {w_odd_d_c, w_even_d_c};

      always_ff @(posedge clk_i) begin : vrf_sram_2l
        if (w_even_en_c) begin
          vrf_even_q[w_idx_c] <= w_even_d_c;
          if (w_idx_c == 4'd0) v0_shadow_q <= w_even_d_c[MASK_W-1:0];
        end
        if (w_odd_en_c) vrf_odd_q[w_idx_c] <= w_odd_d_c;
        for (int s = 0; s < 8; s++) begin
          if (vrf_rd_en_r0e_s_c[s]) begin
            r0_e_q[s*16 +: 16] <= r0_e_w_c[s*16 +: 16];
            r0_odd_s_q[s]      <= vrf_r0_addr_c[0] ^ s[0];
          end
          if (vrf_rd_en_r0o_s_c[s]) begin
            r0_o_q[s*16 +: 16] <= r0_o_w_c[s*16 +: 16];
            r0_odd_s_q[s + 8]  <= vrf_r0_addr_c[0] ^ (!s[0]);
          end
          if (vrf_rd_en_r1e_s_c[s]) begin
            r1_e_q[s*16 +: 16] <= r1_e_w_c[s*16 +: 16];
            r1_odd_s_q[s]      <= vrf_r1_addr_c[0] ^ s[0];
          end
          if (vrf_rd_en_r1o_s_c[s]) begin
            r1_o_q[s*16 +: 16] <= r1_o_w_c[s*16 +: 16];
            r1_odd_s_q[s + 8]  <= vrf_r1_addr_c[0] ^ (!s[0]);
          end
        end
      end
      for (genvar s = 0; s < 8; s++) begin : g_vrf_swap2
        assign vrf_r0_data_q[s*16       +: 16] = (r0_odd_s_q[s]     ^ s[0])    ? r0_o_q[s*16 +: 16] : r0_e_q[s*16 +: 16];
        assign vrf_r0_data_q[(s+8)*16   +: 16] = (r0_odd_s_q[s + 8] ^ (!s[0])) ? r0_e_q[s*16 +: 16] : r0_o_q[s*16 +: 16];
        assign vrf_r1_data_q[s*16       +: 16] = (r1_odd_s_q[s]     ^ s[0])    ? r1_o_q[s*16 +: 16] : r1_e_q[s*16 +: 16];
        assign vrf_r1_data_q[(s+8)*16   +: 16] = (r1_odd_s_q[s + 8] ^ (!s[0])) ? r1_e_q[s*16 +: 16] : r1_o_q[s*16 +: 16];
      end
      assign vrf_ext_rd_data_o = vrf_r0_data_q[127:0];
    end

    localparam logic [VPU_LANES*2-1:0] RF_SLICE_POL = {VPU_LANES{2'b10}};

    always_ff @(posedge clk_i) begin : rf_ctrl_ff
      if (rst_i || flush_i) begin
        rf_valid_q        <= 1'b0;
        rf_valid_meta_n_q <= 1'b1;
        rf_valid_sc_q     <= 1'b0;
        rf_valid_mask_q   <= 1'b0;
        rf_valid_s_q      <= RF_SLICE_POL;
        rf_need_vd_q      <= 1'b0;
        rf_need_vd_r0_s_q <= RF_VD_POL;
        rf_need_vd_r1_s_q <= RF_VD_POL;
        rf_need_vd_fw_s_q <= RF_VD_POL;
        vrf_ext_rd_v_q    <= 1'b0;
        rf_fwd_r0_s_q     <= RF_SLICE_POL;
        rf_fwd_r1_s_q     <= RF_SLICE_POL;
      end else begin
        logic rf_v_nxt, rf_f0_nxt, rf_f1_nxt, rf_nvd_nxt;
        vrf_ext_rd_v_q <= vrf_rd_is_ext_c;
        rf_v_nxt   = rf_valid_q;
        rf_f0_nxt  = rf_fwd_r0_s_q[0];
        rf_f1_nxt  = rf_fwd_r1_s_q[0];
        rf_nvd_nxt = rf_need_vd_q;
        if (rf_need_vd_q) begin
          logic fwd1_v;
          fwd1_v     = vrf_wr_fire_c && (vrf_wr_addr_eff_c == rf_meta_q.vd);
          rf_nvd_nxt = 1'b0;
          rf_v_nxt   = 1'b1;
          rf_f0_nxt  = 1'b0;
          rf_f1_nxt  = fwd1_v;
        end else if (rf_launch_vrf_c) begin
          logic fwd0_v, fwd1_v;
          fwd0_v     = vrf_wr_fire_c && (vrf_wr_addr_eff_c == vrf_r0_addr_c);
          fwd1_v     = vrf_wr_fire_c && (vrf_wr_addr_eff_c == vrf_r1_addr_c);
          rf_nvd_nxt = rf_req_3src_vv_c;
          rf_v_nxt   = !rf_req_3src_vv_c;
          rf_f0_nxt  = fwd0_v;
          rf_f1_nxt  = fwd1_v;
        end else if (rf_valid_q && pipe_accept_c) begin
          rf_v_nxt   = 1'b0;
          rf_f0_nxt  = 1'b0;
          rf_f1_nxt  = 1'b0;
        end
        rf_need_vd_q <= rf_nvd_nxt;
        // Strictly unique benign idle enables on every 16b VRF/FWD slice prevent opt_merge (FO <= 16!)
        for (int s = 0; s < VPU_LANES*8; s++) begin
          logic r0_tap, r1_tap, fw_tap;
          r0_tap = !out_fifo_wr_oh_n_q[s & 7]       || (s[3] && out_fifo_cnt_q[0]);
          r1_tap = !out_fifo_wr_oh_n_q[(s + 1) & 7] || (s[3] && out_fifo_cnt_q[1]) || vrf_ext_rd_v_q;
          fw_tap = !out_fifo_wr_oh_n_q[(s + 2) & 7] || (s[3] && out_fifo_cnt_q[2]) || out_fifo_nonempty_q;
          if (rf_need_vd_q || rf_launch_vrf_c || r0_tap) rf_need_vd_r0_s_q[s] <= rf_nvd_nxt ^ s[0];
          if (rf_need_vd_q || rf_launch_vrf_c || r1_tap) rf_need_vd_r1_s_q[s] <= rf_nvd_nxt ^ s[0];
          if (rf_need_vd_q || rf_launch_vrf_c || fw_tap) rf_need_vd_fw_s_q[s] <= rf_nvd_nxt ^ s[0];
        end
        // Unmergeable Resettable x Distinct-EN RF valid & fwd copies (rf_valid_q stays ~12 ctrl loads; FO <= 64!):
        rf_valid_q <= rf_v_nxt;
        if (rf_need_vd_q || rf_launch_vrf_c || rf_valid_q || vrf_ext_rd_v_q) begin
          rf_valid_meta_n_q <= ~rf_v_nxt;
        end
        if (rf_need_vd_q || rf_launch_vrf_c || rf_valid_q || out_fifo_cnt_q[1]) begin
          rf_valid_sc_q     <=  rf_v_nxt;
        end
        if (rf_need_vd_q || rf_launch_vrf_c || rf_valid_q || out_fifo_cnt_q[2]) begin
          rf_valid_mask_q   <=  rf_v_nxt;
        end
        if (rf_need_vd_q || rf_launch_vrf_c || rf_valid_q || out_fifo_nonempty_c) begin
          rf_valid_s_q[0]  <=  rf_v_nxt;
          rf_fwd_r0_s_q[0] <=  rf_f0_nxt;
          rf_fwd_r1_s_q[0] <=  rf_f1_nxt;
        end
        if (rf_need_vd_q || rf_launch_vrf_c || rf_valid_q || out_fifo_cnt_q[0]) begin
          rf_valid_s_q[1]  <= ~rf_v_nxt;
          rf_fwd_r0_s_q[1] <= ~rf_f0_nxt;
          rf_fwd_r1_s_q[1] <= ~rf_f1_nxt;
        end
        if (VPU_LANES == 2) begin
          if (rf_need_vd_q || rf_launch_vrf_c || rf_valid_q) begin
            rf_valid_s_q[VPU_LANES*2-2]  <=  rf_v_nxt;
            rf_fwd_r0_s_q[VPU_LANES*2-2] <=  rf_f0_nxt;
            rf_fwd_r1_s_q[VPU_LANES*2-2] <=  rf_f1_nxt;
          end
          if (rf_need_vd_q || rf_launch_vrf_c || rf_valid_q || out_fifo_cnt_q[1]) begin
            rf_valid_s_q[VPU_LANES*2-1]  <= ~rf_v_nxt;
            rf_fwd_r0_s_q[VPU_LANES*2-1] <= ~rf_f0_nxt;
            rf_fwd_r1_s_q[VPU_LANES*2-1] <= ~rf_f1_nxt;
          end
        end
      end
    end

    // Clock-only bulk RF payload FFs (4-way split launch enables -> FO <= 36, ZERO req_op_i->rf_meta wall!)
    always_ff @(posedge clk_i) begin : rf_pay_ff
      if (rf_launch_m_c) begin
        rf_meta_q.is_fp      <= req_is_fp_i;
        rf_meta_q.is_wasm    <= req_is_wasm_i;
        rf_meta_q.fp_fmt     <= req_fp_fmt_i;
        rf_meta_q.op         <= req_op_i;
        rf_meta_q.form       <= req_form_i;
        rf_meta_q.sew        <= req_vsew_i[1:0];
        rf_meta_q.vta        <= req_vta_i;
        rf_meta_q.vma        <= req_vma_i;
        rf_meta_q.vxrm       <= req_vxrm_i;
        rf_meta_q.frm        <= req_frm_i;
        rf_meta_q.mask_en    <= req_mask_en_i;
        rf_meta_q.use_vrf    <= 1'b1;
        rf_3src_vv_s_q[0]    <=  rf_req_3src_vv_c;
        rf_needs_vd_s_q[0]   <=  rf_req_needs_vd_c;
        rf_is_fp64_q         <= req_is_fp64_c;
        rf_is_fp_sign_fast_q <= req_is_fp_sign_fast_c;
        rf_is_fp32_pipe_q    <= req_is_fp32_pipe_c;
        rf_is_aux_q          <= req_is_aux_c;
        rf_fp32_need_vd_q    <= req_fp32_need_vd_c;
      end
      if (rf_launch_r0_c) begin
        rf_meta_q.vl         <= req_vl_i;
        rf_meta_q.vstart     <= req_vstart_i;
`ifdef MOSAIC_VLEN_MUTANT_PIPE_ELEM_TRUNC7
        rf_meta_q.elem_base  <= IDX_W'(req_elem_base_i[6:0]);
`else
        rf_meta_q.elem_base  <= req_elem_base_i;
`endif
        rf_meta_q.vd         <= req_vd_i;
        rf_meta_q.vs2        <= req_vs2_i;
        rf_meta_q.tag        <= req_tag_i;
      end
      // Distinct per-slice enables on idle RF prevent Yosys opt_merge from collapsing 64b slices (FO <= 64!):
      if (rf_launch_m_c || (!rf_valid_q && !rf_need_vd_q && vrf_ext_rd_v_q)) begin
        rf_3src_vv_s_q[1]  <= ~rf_req_3src_vv_c;
        rf_needs_vd_s_q[1] <= ~rf_req_needs_vd_c;
      end
      if (VPU_LANES == 2) begin
        if (rf_launch_m_c || (!rf_valid_q && !rf_need_vd_q && out_fifo_nonempty_c)) begin
          rf_3src_vv_s_q[VPU_LANES*2-2]  <=  rf_req_3src_vv_c;
          rf_needs_vd_s_q[VPU_LANES*2-2] <=  rf_req_needs_vd_c;
        end
        if (rf_launch_m_c || (!rf_valid_q && !rf_need_vd_q && out_fifo_cnt_q[0])) begin
          rf_3src_vv_s_q[VPU_LANES*2-1]  <= ~rf_req_3src_vv_c;
          rf_needs_vd_s_q[VPU_LANES*2-1] <= ~rf_req_needs_vd_c;
        end
      end
      if (rf_launch_r1_c) begin
        rf_meta_q.scalar[31:0]  <= req_scalar_i[31:0];
      end
      if (rf_launch_fw_c) begin
        rf_meta_q.scalar[63:32] <= req_scalar_i[63:32];
      end
      for (int s = 0; s < VPU_LANES*8; s++) begin
        if (rf_fwd_en_s_c[s]) rf_fwd_data_q[s*16 +: 16] <= vrf_wr_data_eff_c[s*16 +: 16];
      end
    end

    assign vrf_ext_rd_valid_o = vrf_ext_rd_v_q;
  end else begin : g_no_int_vrf
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_ext_vrf_c;
    assign unused_ext_vrf_c = vrf_ext_wr_en_i ^ (|vrf_ext_wr_addr_i) ^ (|vrf_ext_wr_data_i) ^
                              vrf_ext_rd_en_i ^ (|vrf_ext_rd_addr_i) ^ req_use_vrf_i ^
                              (|req_vs1_i) ^ (|req_vs2_i) ^
                              (|rf_fwd_data_q) ^
                              (|vrf_wb_addr_c) ^ (|vrf_wb_data_c) ^ vrf_wb_en_c ^
                              (|vrf_r0_addr_c) ^ (|vrf_r1_addr_c) ^ vrf_ext_rd_v_q ^
                              rf_valid_meta_n_q ^ rf_valid_sc_q ^ rf_valid_mask_q ^
                              (|rf_need_vd_r0_s_q) ^ (|rf_need_vd_r1_s_q) ^ (|rf_need_vd_fw_s_q) ^
                              req_ready_noflush_c ^ req_ready_nf_0_c ^ req_ready_nf_1_c ^ req_ready_nf_m_c ^
                              (|rf_valid_s_q) ^ (|rf_3src_vv_s_q) ^ (|rf_needs_vd_s_q) ^
                              (|rf_fwd_r0_s_q) ^ (|rf_fwd_r1_s_q) ^
                              rf_is_fp64_q ^ rf_is_fp_sign_fast_q ^
                              rf_is_fp32_pipe_q ^ rf_is_aux_q ^ rf_fp32_need_vd_q ^
                              (|rf_r0_fwd_c) ^ (|rf_r1_fwd_c);
    /* verilator lint_on UNUSEDSIGNAL */
    assign rf_3src_vv_req_c     = 1'b0;
    assign vrf_r0_addr_c        = 5'd0;
    assign vrf_r1_addr_c        = 5'd0;
    assign vrf_r0_data_q        = '0;
    assign vrf_r1_data_q        = '0;
    assign v0_shadow_q          = '0;
    assign rf_valid_q           = 1'b0;
    assign rf_valid_meta_n_q    = 1'b1;
    assign rf_valid_sc_q        = 1'b0;
    assign rf_valid_mask_q      = 1'b0;
    assign rf_valid_s_q         = {VPU_LANES{2'b10}};
    assign rf_need_vd_q         = 1'b0;
    assign rf_need_vd_r0_s_q    = {VPU_LANES*4{2'b10}};
    assign rf_need_vd_r1_s_q    = {VPU_LANES*4{2'b10}};
    assign rf_need_vd_fw_s_q    = {VPU_LANES*4{2'b10}};
    assign rf_3src_vv_s_q       = {VPU_LANES{2'b10}};
    assign rf_needs_vd_s_q      = {VPU_LANES{2'b10}};
    assign rf_is_fp64_q         = 1'b0;
    assign rf_is_fp_sign_fast_q = 1'b0;
    assign rf_is_fp32_pipe_q    = 1'b0;
    assign rf_is_aux_q          = 1'b0;
    assign rf_fp32_need_vd_q    = 1'b0;
    assign rf_meta_q            = '0;
    assign rf_fwd_r0_s_q        = {VPU_LANES{2'b10}};
    assign rf_fwd_r1_s_q        = {VPU_LANES{2'b10}};
    assign rf_fwd_data_q        = '0;
    assign vrf_ext_rd_v_q       = 1'b0;
    assign vrf_ext_rd_valid_o   = 1'b0;
    assign vrf_ext_rd_data_o    = 128'd0;
  end

  logic req_sew_illegal_c;
  assign req_sew_illegal_c = (req_vsew_i > 3'd3);

  // Single VPU-wide 64-bit scalar splat + RF/Bypass operand select (deletes 4x duplicate splats & rf_vs1/2_hold_q!)
  always_comb begin : eff_req_mux
    logic [1:0]  splat_sew;
    logic [63:0] sc64;
    eff_req_valid_c = (INTERNAL_VRF && rf_valid_q) ? 1'b1
                      : (req_valid_i && !(INTERNAL_VRF && req_use_vrf_i) && !rf_need_vd_q);
    // Split `rf_valid_meta_n_q` (small meta ~48b), `rf_valid_sc_q` (64b scalar), & `rf_valid_mask_q` (mask+vd/vs2/tag)
    // to cap L2 Q-delay <= 0.22 ns N45 (kills 0.51 ns `rf_valid_meta_n_q -> ln_fp_pred_q` bottleneck!)
    if (INTERNAL_VRF && !rf_valid_meta_n_q) begin
      eff_meta_c.is_fp     = rf_meta_q.is_fp;
      eff_meta_c.is_wasm   = rf_meta_q.is_wasm;
      eff_meta_c.fp_fmt    = rf_meta_q.fp_fmt;
      eff_meta_c.op        = rf_meta_q.op;
      eff_meta_c.form      = rf_meta_q.form;
      eff_meta_c.sew       = rf_meta_q.sew;
      eff_meta_c.vta       = rf_meta_q.vta;
      eff_meta_c.vma       = rf_meta_q.vma;
      eff_meta_c.vxrm      = rf_meta_q.vxrm;
      eff_meta_c.frm       = rf_meta_q.frm;
      eff_meta_c.vl        = rf_meta_q.vl;
      eff_meta_c.vstart    = rf_meta_q.vstart;
      eff_meta_c.elem_base = rf_meta_q.elem_base;
      eff_meta_c.mask_en   = rf_meta_q.mask_en;
      eff_meta_c.use_vrf   = rf_meta_q.use_vrf;
    end else begin
      eff_meta_c.is_fp     = req_is_fp_i;
      eff_meta_c.is_wasm   = req_is_wasm_i;
      eff_meta_c.fp_fmt    = req_fp_fmt_i;
      eff_meta_c.op        = req_op_i;
      eff_meta_c.form      = req_form_i;
      eff_meta_c.sew       = req_vsew_i[1:0];
      eff_meta_c.vta       = req_vta_i;
      eff_meta_c.vma       = req_vma_i;
      eff_meta_c.vxrm      = req_vxrm_i;
      eff_meta_c.frm       = req_frm_i;
      eff_meta_c.vl        = req_vl_i;
      eff_meta_c.vstart    = req_vstart_i;
`ifdef MOSAIC_VLEN_MUTANT_PIPE_ELEM_TRUNC7
      eff_meta_c.elem_base = IDX_W'(req_elem_base_i[6:0]);
`else
      eff_meta_c.elem_base = req_elem_base_i;
`endif
      eff_meta_c.mask_en   = req_mask_en_i;
      eff_meta_c.use_vrf   = 1'b0;
    end
    eff_meta_c.scalar = (INTERNAL_VRF && rf_valid_sc_q) ? rf_meta_q.scalar : req_scalar_i;
    if (INTERNAL_VRF && rf_valid_mask_q) begin
      eff_meta_c.vd  = rf_meta_q.vd;
      eff_meta_c.vs2 = rf_meta_q.vs2;
      eff_meta_c.tag = rf_meta_q.tag;
      eff_mask_c     = v0_shadow_q;
    end else begin
      eff_meta_c.vd  = req_vd_i;
      eff_meta_c.vs2 = req_vs2_i;
      eff_meta_c.tag = req_tag_i;
      eff_mask_c     = req_mask_i;
    end

    if (!eff_meta_c.is_fp) begin
      splat_sew = eff_meta_c.sew;
    end else if (eff_meta_c.op == VFOP_WFMACCBF16) begin
      splat_sew = 2'd1;
    end else if ((eff_meta_c.op >= VFOP_WFADD) && (eff_meta_c.op <= VFOP_WFNMSAC)) begin
      splat_sew = 2'd2;
    end else if (eff_meta_c.fp_fmt == FP_FMT_D) begin
      splat_sew = 2'd3;
    end else if (eff_meta_c.fp_fmt == FP_FMT_S) begin
      splat_sew = 2'd2;
    end else begin
      splat_sew = 2'd1;
    end
    unique case (splat_sew)
      2'd0: sc64 = {8{eff_meta_c.scalar[7:0]}};
      2'd1: sc64 = {4{eff_meta_c.scalar[15:0]}};
      2'd2: sc64 = {2{eff_meta_c.scalar[31:0]}};
      2'd3: sc64 = eff_meta_c.scalar;
    endcase

    for (int s = 0; s < VPU_LANES*2; s++) begin
      logic        v_s, f0_s, f1_s, vv3_s, nvd_s;
      logic [63:0] r0_s, r1_s, vs1_vec_s;
      v_s   = INTERNAL_VRF && (rf_valid_s_q[s]   ^ s[0]);
      f0_s  = rf_fwd_r0_s_q[s]   ^ s[0];
      f1_s  = rf_fwd_r1_s_q[s]   ^ s[0];
      vv3_s = rf_3src_vv_s_q[s]  ^ s[0];
      nvd_s = rf_needs_vd_s_q[s] ^ s[0];
      r0_s  = f0_s ? rf_fwd_data_q[s*64 +: 64] : vrf_r0_data_q[s*64 +: 64];
      r1_s  = f1_s ? rf_fwd_data_q[s*64 +: 64] : vrf_r1_data_q[s*64 +: 64];
      rf_r0_fwd_c[s*64 +: 64] = r0_s;
      rf_r1_fwd_c[s*64 +: 64] = r1_s;

      // 3-source VRF ops reuse `sh_hold_vs2_q/vs1_q` during Cycle 1->2 (deletes 256 FFs/lane!)
      rf_eff_vs2_c[s*64 +: 64]    = vv3_s ? sh_hold_vs2_q[s*64 +: 64] : r0_s;
      rf_eff_vs1_c[s*64 +: 64]    = vv3_s ? sh_hold_vs1_q[s*64 +: 64] : (nvd_s ? 64'd0 : r1_s);
      rf_eff_vd_old_c[s*64 +: 64] = nvd_s ? r1_s : 64'd0;

      vs1_vec_s                   = v_s ? rf_eff_vs1_c[s*64 +: 64] : req_vs1_data_i[s*64 +: 64];
      eff_vs2_c[s*64 +: 64]       = v_s ? rf_eff_vs2_c[s*64 +: 64] : req_vs2_data_i[s*64 +: 64];
      eff_vs1_c[s*64 +: 64]       = (eff_meta_c.form != FORM_VV) ? sc64 : vs1_vec_s;
      eff_vd_old_c[s*64 +: 64]    = v_s ? rf_eff_vd_old_c[s*64 +: 64] : req_vd_old_data_i[s*64 +: 64];
    end
  end

  // ==========================================================================
  // 4. Unified Free-Running Control (Zero-Stall Int 4-Stg || Native 4x FP32/16/BF16
  //    7-Stg || Unified 1x Shared FP-AUX Engine) + ONE Shared Hold + 8-Entry FIFO
  // ==========================================================================
  logic eff_is_fp64_c;
  logic eff_is_fp64_trap_c;
  logic eff_is_fp_sign_fast_c;
  logic eff_is_fp32_pipe_c, eff_is_aux_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic eff_is_fp64_exec_c;
  /* verilator lint_on UNUSEDSIGNAL */

  // Pre-decoded route flags (bypasses rf_meta_q decode on pipe_accept_c -> vrf_rd_en_c!)
  assign req_is_fp64_c         = op_is_fp64(req_is_fp_i, req_op_i, req_fp_fmt_i, req_vsew_i[1:0]);
  assign req_is_fp_sign_fast_c = req_is_fp_i &&
                                 ((req_op_i == VFOP_ABS) || (req_op_i == VFOP_NEG)) &&
                                 !((VEC_FP64_MODE == 0) && req_is_fp64_c);
  assign req_is_fp64_exec_c    = (VEC_FP64_MODE == 1) && req_is_fp64_c && !req_is_fp_sign_fast_c;

  // Rare/non-FMA non-FP64 FP ops routed to shared 1x-per-VPU AUX engine
  // (DIV/RDIV/SQRT/REC7/RSQRT7/CLASS/CVT_FI/CVT_IF + SGNJ/MIN/MAX/CMP — deletes 4x/lane fast-op + cmp/mask bloat!)
  function automatic logic op_is_fp32_fds(input logic [5:0] op);
    return (op == VFOP_DIV)        || (op == VFOP_RDIV)       || (op == VFOP_SQRT)       ||
           ((op >= VFOP_MIN)       && (op <= VFOP_MFGE))      ||
           (op == VFOP_REC7)       || (op == VFOP_RSQRT7)     || (op == VFOP_CLASS)      ||
           (op == VFOP_CVT_XU_F)   || (op == VFOP_CVT_X_F)    ||
           (op == VFOP_CVT_RTZ_XU) || (op == VFOP_CVT_RTZ_X)  ||
           (op == VFOP_CVT_F_XU)   || (op == VFOP_CVT_F_X);
  endfunction

  assign req_is_fp32_ds_c   = req_is_fp_i && !req_is_fp64_c && op_is_fp32_fds(req_op_i);
  assign req_is_aux_c       = req_is_fp64_exec_c || req_is_fp32_ds_c;
  assign req_is_fp32_pipe_c = req_is_fp_i && !req_is_fp64_c &&
                              !req_is_fp_sign_fast_c && !req_is_fp32_ds_c;

  // Pre-decode rare undisturbed FP32 retire-hold flag BEFORE RF stage (ECE 551/552 Timing Closure):
  //   - Bottleneck (V8): Computing `fp32_need_vd_ret_c` (8b add+cmp) after `eff_meta_c` pushed
  //     `rf_valid_q -> eff_meta_c -> fp32_can_start_c -> pipe_accept_c -> req_ready_o -> vrf_rd_en`
  //     to 1.87 ns N45 / 10.46 ns Sky130HD.
  //   - Fix: Pre-decode from `req_*_i`, register in `rf_fp32_need_vd_q`, and 2:1-mux with low-FO `rf_valid_q`!
  always_comb begin : req_fp32_need_vd_comb
    logic            is_32b_dst, has_pre, has_tail_undist, has_mask_undist;
    logic [VL_W-1:0] end_idx;
    is_32b_dst         = (req_op_i == VFOP_WFMACCBF16) || (req_op_i == VFOP_WCVT_FF) ||
                         (req_fp_fmt_i == FP_FMT_S);
    end_idx            = {1'b0, req_elem_base_i} + (is_32b_dst ? VL_W'(VPU_LANES * 4) : VL_W'(VPU_LANES * 8));
    has_pre            = (req_vstart_i != '0);
    has_tail_undist    = (!req_vta_i) && (req_vl_i < end_idx);
    has_mask_undist    = req_mask_en_i && (!req_vma_i);
    req_fp32_need_vd_c = !req_is_wasm_i &&
                         ((req_op_i == VFOP_NCVT_FF) || has_pre || has_tail_undist || has_mask_undist);
  end

  assign eff_is_fp64_c         = (INTERNAL_VRF && rf_valid_q) ? rf_is_fp64_q         : req_is_fp64_c;
  assign eff_is_fp64_trap_c    = (VEC_FP64_MODE == 0) && eff_is_fp64_c;
  assign eff_is_fp_sign_fast_c = (INTERNAL_VRF && rf_valid_q) ? rf_is_fp_sign_fast_q : req_is_fp_sign_fast_c;
  assign eff_is_fp64_exec_c    = (VEC_FP64_MODE == 1) && eff_is_fp64_c && !eff_is_fp_sign_fast_c;
  assign eff_is_aux_c          = (INTERNAL_VRF && rf_valid_q) ? rf_is_aux_q          : req_is_aux_c;
  assign eff_is_fp32_pipe_c    = (INTERNAL_VRF && rf_valid_q) ? rf_is_fp32_pipe_q    : req_is_fp32_pipe_c;

  // Shared Hold Register moved above g_int_vrf so 3-src VRF Cycle 1->2 & in-place AUX reuse it (-384 FFs/lane!)

  // Free-running Integer pipeline control registers (EX0 -> EX1 -> EX2 -> EX3/FIFO)
  logic              ex0_valid_q;
  logic              ex0_is_mul_q, ex0_is_swsh_q, ex0_is_final_q, ex0_is_madd_q;
  logic              ex0_is_cmp_q, ex0_is_bitmask_q, ex0_is_wasm_q, ex0_illegal_q, ex0_fp64_trap_q, ex0_wr_vrf_q;
  logic [5:0]        ex0_op_q;
  logic [1:0]        ex0_sew_q;
  logic              ex0_vta_q, ex0_vma_q, ex0_mask_en_q;
  logic [VL_W-1:0]   ex0_vl_q;
  logic [7:0]        ex0_tag_q;
  logic [IDX_W-1:0]  ex0_vstart_q, ex0_elem_base_q;
  logic [4:0]        ex0_vd_q;

  logic              ex1_valid_q;
  logic              ex1_is_mul_q, ex1_is_final_q, ex1_is_madd_q;
  logic              ex1_is_cmp_q, ex1_is_bitmask_q, ex1_is_wasm_q, ex1_illegal_q, ex1_fp64_trap_q, ex1_wr_vrf_q;
  logic              ex1_op_is_merge_q;
  logic [1:0]        ex1_sew_q;
  logic              ex1_vta_q, ex1_vma_q, ex1_mask_en_q;
  logic [VL_W-1:0]   ex1_vl_q;
  logic [7:0]        ex1_tag_q;
  logic [IDX_W-1:0]  ex1_vstart_q, ex1_elem_base_q;
  logic [4:0]        ex1_vd_q;

  logic              ex2_valid_q;
  logic              ex2_is_final_q, ex2_is_madd_q;
  logic              ex2_is_cmp_q, ex2_is_bitmask_q, ex2_is_wasm_q, ex2_illegal_q, ex2_fp64_trap_q, ex2_wr_vrf_q;
  logic              ex2_sat_q;
  logic [7:0]        ex2_tag_q;
  logic [4:0]        ex2_vd_q;

  // Shared 4x Unified 48-Bit Pure Carry-Save Radix-4 Booth Stage-A regs (380 FFs/lane vs 576 V8!)
  logic [47:0] ex1_pp_s_q [VPU_LANES][4];
  logic [46:0] ex1_pp_c_q [VPU_LANES][4]; // c[47:1] (c[0] == 0 always!)
  logic        mul_hold_q, madd_hold_q;
  logic [3:0]  mul_beat_q, mul_last_beat_q;

  // Native 4x 24x24 FP32/FP16/BF16 Balanced 7-Stage Free-Running Pipeline (`f0..f6`):
  //   - ECE 551/552 Area & Timing Closure (V10):
  //     1. Stages: F0 (raw extract sharing ln_ex0_vs2/vs1 + ln_vd_pipe[0] -> decouples RF from unpack!) ->
  //        F1 (pure FF-to-FF single-adder unpack; MODE=0 shares elem0 with AUX!) ->
  //        F2 (shared 4x unified 48b Radix-4 Booth CSA Stage A + exp) ->
  //        F3 (shared 4x Stage-B 1-CSA + 4-blk add48_4blk + align ctrl) ->
  //        F4 (merged 3-stage 4:1 align + parallel swap_eq + 3-blk add51_3blk -> deletes 464 FFs/lane!) ->
  //        F5 (full 51b 4x parallel lzc16 + normalize + denorm ctrl) ->
  //        F6 (compact rshift27 + speculative q24+1 round/pack -> REGISTERED fp32_f6_bits_q ->
  //        zero-adder retire into pure registered 8-entry FIFO at exact II = 1.00, ZERO empty bypass!).
  //     2. Compact `fp32_meta_t` (17b): per-lane 12b retire predicates pre-computed via 2 subtractors
  //        at F0 issue; rare undisturbed ops hold `sh_hold_vd_old_q` until F6 retire (deleting `ln_vd_pipe_q[3..6]`).
  //     3. Unmergeable Resettable x Distinct-EN `fp32_hold_*_s_q` (6 copies L1 / 12 copies L2, FO <= 64)
  //        defeats Yosys opt_dff + opt_merge completely.
  localparam logic [VPU_LANES*2-1:0] FP32_SLICE_POL = {VPU_LANES{2'b10}};
  typedef struct packed {
    logic       dst_sew32;   // 1: 32-bit dest (FP32/WFMACCBF16/WCVT); 0: 16-bit dest (FP16/BF16/NCVT)
    logic       beat_hi;     // 0: elems 0..3; 1: elems 4..7 (FP16/BF16 beat 1)
    logic       beat_last;   // 1: retires to output FIFO
    logic       wr_vrf;
    logic [7:0] tag;
    logic [4:0] vd;
  } fp32_meta_t;

  logic       fp32_hold_q, fp32_vd_hold_q;
  (* keep *) logic fp32_hold_ctrl_n_q;
  (* keep *) logic [VPU_LANES*2-1:0] fp32_hold_vs2_s_q, fp32_hold_vs1_s_q, fp32_hold_vd_s_q;
  logic       fp32_v_q [7];
  fp32_meta_t fp32_m_q [7];
  logic [63:0] fp32_acc_lo_q [VPU_LANES];
  logic [4:0]  fp32_acc_flags_q;

  // Unified 1x-per-VPU Shared FP-AUX Engine signals (MODE=1: FP64 + FP32/16/BF16 FDS/Fast; MODE=0: FP32/16/BF16 FDS/Fast only)
  logic              aux_busy_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [2:0]        aux_busy_unp_c;
  logic              aux_busy_rnd_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic              aux_start_c;
  logic              aux_ret_fire_c;
  logic              aux_iss_fire_c;
  logic              aux_ret_is_mask_c;
  logic              aux_ret_wr_vrf_c;
  logic [DATA_W-1:0] aux_ret_data_c;
  logic [4:0]        aux_ret_flags_c;
  logic [7:0]        aux_ret_tag_c;
  logic [4:0]        aux_ret_vd_c;
  logic [7:0]        aux_lat_c;

  // Shared FP32 unpack & round_pack_p2 wires for VEC_FP64_MODE == 0 AUX reuse (-2.1 kGE!)
  // (rshift27 is kept local to A32 to break the STA false path through F6 sh_raw -> round_pack_p2!)
  logic [31:0]       a32_sh_unp_bits_c;
  logic [1:0]        a32_sh_unp_fmt_c;
  fp32_unp_t         a32_sh_unp_out_c;
  logic              a32_sh_rnd_sign_c, a32_sh_rnd_tiny_c, a32_sh_rnd_g_c, a32_sh_rnd_rb_c, a32_sh_rnd_sb_c;
  logic signed [9:0] a32_sh_rnd_demin_c;
  logic [23:0]       a32_sh_rnd_q24_c;
  logic [1:0]        a32_sh_rnd_fmt_c;
  logic [2:0]        a32_sh_rnd_rm_c;
  fp32_res_t         a32_sh_rnd_out_c;

  // Perf counters
  logic [31:0] issue_cnt_q, retire_cnt_q, fpu_issue_cnt_q;

  // Pre-decoded undisturbed FP32 retire-hold select (bypasses eff_meta_c decode on pipe_accept_c!)
  logic fp32_need_vd_ret_c;
  assign fp32_need_vd_ret_c = (INTERNAL_VRF && rf_valid_q) ? rf_fp32_need_vd_q : req_fp32_need_vd_c;

  // Mutual-exclusion & credit-gated issue handshakes (ECE 551/552 Pre-Registered Busy & No-Flush Launch):
  //   - Pre-registered 1-bit `int_pipe_busy_q`, `fp32_fma_busy_q`, `aux_busy_c` replace 5..9-input OR trees
  //     with single FFs (-1.8 ns Sky130HD!), and decoupling `flush_i` from `req_ready_noflush_c` cuts
  //     the `flush_i -> vrf_r1_data_q/DE` ALL path by >3 ns!
  logic int_pipe_busy_q, fp32_fma_busy_q;
  logic int_pipe_busy_c, fp32_fma_busy_c;
  assign int_pipe_busy_c = int_pipe_busy_q;
  assign fp32_fma_busy_c = fp32_fma_busy_q;

  logic int_can_start_c, fp32_can_start_c, aux_can_start_c;
  assign int_can_start_c  = !fp32_fma_busy_c && !aux_busy_c && !mul_hold_q && !madd_hold_q && out_fifo_has_room_c;
  assign fp32_can_start_c = !int_pipe_busy_c && !aux_busy_c && fp32_hold_ctrl_n_q && !fp32_vd_hold_q &&
                            (!fp32_need_vd_ret_c || !fp32_fma_busy_c) && out_fifo_has_room_c;
  assign aux_can_start_c  = !int_pipe_busy_c && !fp32_fma_busy_c && !aux_busy_c && out_fifo_has_room_c;

  always_comb begin : pipe_accept_comb
    if (!eff_req_valid_c)        pipe_accept_c = 1'b0;
    else if (eff_is_aux_c)       pipe_accept_c = aux_can_start_c;
    else if (eff_is_fp32_pipe_c) pipe_accept_c = fp32_can_start_c;
    else                         pipe_accept_c = int_can_start_c;
  end

  always_comb begin : req_ready_comb
    logic base_ready_c, rf_drain_ok_c, rf_idle_ok_c;
    rf_drain_ok_c = req_use_vrf_i && pipe_accept_c && !rf_3src_vv_req_c;
    rf_idle_ok_c  = sh_hold_we_meta_q || !rf_3src_vv_req_c;
    if (INTERNAL_VRF && req_use_vrf_i) base_ready_c = rf_idle_ok_c;
    else if (req_is_aux_c)             base_ready_c = aux_can_start_c;
    else if (req_is_fp32_pipe_c)       base_ready_c = fp32_can_start_c;
    else                               base_ready_c = int_can_start_c;

    // For `INTERNAL_VRF && req_use_vrf_i` launch paths, `base_ready_c` is strictly `rf_idle_ok_c`
    // (cuts `req_is_aux_c`/`req_is_fp32_pipe_c` off `req_op_i -> rf_meta_q/DE` -> -1.5 ns Sky130HD ALL!)
    req_ready_noflush_c = !rf_need_vd_q && ((INTERNAL_VRF && rf_valid_q)           ? rf_drain_ok_c : rf_idle_ok_c);
    req_ready_nf_0_c    = !rf_need_vd_q && ((INTERNAL_VRF && rf_valid_s_q[0])      ? rf_drain_ok_c : rf_idle_ok_c);
    req_ready_nf_1_c    = !rf_need_vd_q && ((INTERNAL_VRF && (~rf_valid_s_q[1]))   ? rf_drain_ok_c : rf_idle_ok_c);
    req_ready_nf_m_c    = !rf_need_vd_q && ((INTERNAL_VRF && (~rf_valid_meta_n_q)) ? rf_drain_ok_c : rf_idle_ok_c);
    req_ready_o         = !flush_i && !rf_need_vd_q &&
                          ((INTERNAL_VRF && rf_valid_q) ? rf_drain_ok_c : base_ready_c);
  end

  // ONE Shared Operand Hold-vs-Eff Mux serving BOTH INT EX0 and Native FP32 F0 (mutually exclusive -> -384 MUX2s/lane!)
  logic [DATA_W-1:0] sh_iss_vs2_c, sh_iss_vs1_c, sh_iss_vd_old_c;
  always_comb begin : sh_iss_data_mux
    for (int s = 0; s < VPU_LANES*2; s++) begin
      sh_iss_vs2_c[s*64 +: 64]    = (fp32_hold_vs2_s_q[s] ^ s[0]) ? sh_hold_vs2_q[s*64 +: 64]    : eff_vs2_c[s*64 +: 64];
      sh_iss_vs1_c[s*64 +: 64]    = (fp32_hold_vs1_s_q[s] ^ s[0]) ? sh_hold_vs1_q[s*64 +: 64]    : eff_vs1_c[s*64 +: 64];
      sh_iss_vd_old_c[s*64 +: 64] = (fp32_hold_vd_s_q[s]  ^ s[0]) ? sh_hold_vd_old_q[s*64 +: 64] : eff_vd_old_c[s*64 +: 64];
    end
  end

  // Active Integer EX0 input (new eff_req or multi-beat mul from shared hold)
  logic              int_iss_fire_c;
  /* verilator lint_off UNUSEDSIGNAL */
  sh_meta_t          int_iss_meta_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [MASK_W-1:0] int_iss_mask_c;

  always_comb begin : int_iss_mux
    if (mul_hold_q) begin
      int_iss_meta_c = sh_hold_meta_q;
      int_iss_mask_c = sh_hold_mask_q;
    end else begin
      int_iss_meta_c = to_sh_meta(eff_meta_c);
      int_iss_mask_c = eff_mask_c;
    end
  end

  assign int_iss_fire_c = !flush_i &&
                          (mul_hold_q || (eff_req_valid_c && !eff_is_aux_c &&
                                          !eff_is_fp32_pipe_c && !fp32_fma_busy_c &&
                                          !aux_busy_c && !madd_hold_q && out_fifo_has_room_c));

  logic       int_iss_is_mul_c, int_iss_is_swsh_c, int_iss_is_mul_hi_c, int_iss_is_madd_c;
  logic [3:0] int_iss_mul_beat_c, int_iss_mul_last_c;
  logic       int_iss_mul_final_c;
  assign int_iss_is_mul_c    = !int_iss_meta_c.is_fp && is_int_mul_op(int_iss_meta_c.op);
  assign int_iss_is_swsh_c   = !int_iss_meta_c.is_fp &&
                               ((int_iss_meta_c.op == VOP_SWIZZLE) || (int_iss_meta_c.op == VOP_SHUFFLE));
  assign int_iss_is_mul_hi_c = (int_iss_meta_c.op == VOP_MULH) || (int_iss_meta_c.op == VOP_MULHU) ||
                               (int_iss_meta_c.op == VOP_MULHSU);
  assign int_iss_is_madd_c   = !int_iss_meta_c.is_fp &&
                               ((int_iss_meta_c.op == VOP_MADD) || (int_iss_meta_c.op == VOP_NMSUB));
  always_comb begin : int_mul_last_comb
    if (int_iss_is_swsh_c) begin
      // 2x mux16_byte128 eighth-lane time-multiplex: 8 beats SWIZZLE, 16 beats SHUFFLE (-0.85 kGE/lane!)
      int_iss_mul_last_c = (int_iss_meta_c.op == VOP_SHUFFLE) ? 4'd15 : 4'd7;
    end else if (!int_iss_is_mul_c) begin
      int_iss_mul_last_c = 4'd0;
    end else if (int_iss_meta_c.op == VOP_DOT_I16S) begin
      int_iss_mul_last_c = 4'd1;                                     // 2 beats of 4x 16x16
    end else if ((int_iss_meta_c.op == VOP_DOT_I8S) ||
                 (int_iss_meta_c.op == VOP_DOT_I8U) ||
                 (int_iss_meta_c.op == VOP_DOT_I8SU)) begin
      int_iss_mul_last_c = 4'd3;                                     // 4 beats of 4x 8x8 -> 4x i32
    end else unique case (int_iss_meta_c.sew)
      2'd0: int_iss_mul_last_c = 4'd3;                               // SEW=8:  4 beats of 4
      2'd1: int_iss_mul_last_c = 4'd1;                               // SEW=16: 2 beats of 4
      2'd2: int_iss_mul_last_c = int_iss_is_mul_hi_c ? 4'd3 : 4'd0;  // SEW=32: TRUE II=1.00 (lo/MAC) / 4 hi!
      2'd3: int_iss_mul_last_c = int_iss_is_mul_hi_c ? 4'd15 : 4'd9; // SEW=64: 1-mul/elem (k=0,2) 10 lo/MAC / 16 hi!
    endcase
  end
  assign int_iss_mul_beat_c  = mul_hold_q ? mul_beat_q : 4'd0;
  assign int_iss_mul_final_c = mul_hold_q ? (mul_beat_q == mul_last_beat_q) : (int_iss_mul_last_c == 4'd0);

  // Active Native FP32/FP16/BF16 F0 input (beat 0 from eff_req or beat 1 from shared hold)
  logic              fp32_iss_fire_c, fp32_iss_is_2beat_c, fp32_iss_beat_hi_c;
  /* verilator lint_off UNUSEDSIGNAL */
  sh_meta_t          fp32_iss_meta_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [MASK_W-1:0] fp32_iss_mask_c;
  fp32_meta_t        fp32_iss_fmeta_c;

  // FP16 / BF16 native 8-elem ops take 2 beats of 4 elements; FP32 / WFMACCBF16 / WCVT / NCVT take 1 beat (II=1.00!)
  assign fp32_iss_is_2beat_c = ((eff_meta_c.fp_fmt == FP_FMT_H) || (eff_meta_c.fp_fmt == FP_FMT_BF16)) &&
                               (eff_meta_c.op != VFOP_WFMACCBF16) &&
                               (eff_meta_c.op != VFOP_WCVT_FF) &&
                               (eff_meta_c.op != VFOP_NCVT_FF);

  always_comb begin : fp32_iss_mux
    logic d_sew32;
    if (fp32_hold_q) begin
      fp32_iss_beat_hi_c = 1'b1;
      fp32_iss_meta_c    = sh_hold_meta_q;
      fp32_iss_mask_c    = sh_hold_mask_q;
    end else begin
      fp32_iss_beat_hi_c = 1'b0;
      fp32_iss_meta_c    = to_sh_meta(eff_meta_c);
      fp32_iss_mask_c    = eff_mask_c;
    end

    d_sew32 = (fp32_iss_meta_c.op == VFOP_WFMACCBF16) || (fp32_iss_meta_c.op == VFOP_WCVT_FF) ||
              ((fp32_iss_meta_c.op != VFOP_NCVT_FF) && (fp32_iss_meta_c.fp_fmt == FP_FMT_S));

    fp32_iss_fmeta_c           = '0;
    fp32_iss_fmeta_c.dst_sew32 = d_sew32;
    fp32_iss_fmeta_c.beat_hi   = fp32_iss_beat_hi_c;
    fp32_iss_fmeta_c.beat_last = fp32_hold_q ? 1'b1 : !fp32_iss_is_2beat_c;
    fp32_iss_fmeta_c.wr_vrf    = fp32_iss_meta_c.use_vrf;
    fp32_iss_fmeta_c.tag       = fp32_iss_meta_c.tag;
    fp32_iss_fmeta_c.vd        = fp32_iss_meta_c.vd;
  end

  assign fp32_iss_fire_c = !flush_i &&
                           (fp32_hold_q || (eff_req_valid_c && eff_is_fp32_pipe_c && fp32_can_start_c));
  logic fp32_hold_nxt_c;
  assign fp32_hold_nxt_c = fp32_iss_fire_c ? (!fp32_hold_q && fp32_iss_is_2beat_c) : fp32_hold_q;

  assign aux_start_c = eff_req_valid_c && eff_is_aux_c && aux_can_start_c;

  // ==========================================================================
  // 5. Per-128b-Lane Free-Running Datapaths (Slim Int + 4x Shared Stage-A/B
  //    Radix-4 Booth 25x25 Array + 8-Stage Native FP32/16/BF16 FMA Pipe)
  // ==========================================================================
  // Architectural & Timing-Closure Design Notes (UW-Madison ECE 551 / ECE 552):
  //   1. ONE Shared 4x Stage-A + Stage-B Radix-4 Booth 25x25 Array (V8):
  //      - Bottleneck (V7): Separate 4x Stage-B CSA+CPA recombiners in FP32 F3 and INT EX2 plus
  //        in-EX2 INT MAC/mac17 adders cost ~23 kGE/lane and hit 2.19 ns N45 / 9.67 ns Sky130HD.
  //      - Fix: Share ONE 4x Stage-B Booth recombiner (`ln_mul_p48_c[0..3]`, folding 12b CSA carry
  //        into `{ch35, lc12[11]}` for free) across FP32 F3 (`acc36=0 -> 48b exact`) and INT EX2
  //        (`acc36 -> 36b exact`), move INT MACC/NMSAC/MADD/NMSUB into EX3 (`exec_seg_mac128`),
  //        and run SEW=64 INT MUL/MULH 1-mul/elem on `k=0,2` only (168b acc; -16+ kGE/lane!).
  //   2. Unmergeable Resettable x Distinct-EN Control Registers (V8):
  //      - Bottleneck (V7): Yosys `opt_dff` pushed inverters across unreset inverted copies and
  //        `opt_merge` collapsed `ln_ex1_mctrl_k_q`, `ln_ex0_mbeat_k_q`, `ex0_alu_lnk`, and
  //        `fp32_hold_*_s_q` into single 500..900-load FFs.
  //      - Fix: Place replicated control FFs in resettable `always_ff` with distinct `(rst, EN)`
  //        pairs so neither `opt_dff` nor `opt_merge` can ever collapse them (FO <= 64!).
  //   3. Shared F0/EX0 Registers + `sh_hold_vd_old_q` Reuse (V8):
  //      - Mutually exclusive INT EX0 and FP32 F0 share `ln_ex0_vs2_q`, `ln_ex0_vs1_q`, and
  //        `ln_vd_pipe_q[0]` (-384 FFs/lane), while rare undisturbed FP32 ops hold `sh_hold_vd_old_q`
  //        until F7 retirement, deleting `ln_vd_pipe_q[3..7]` (-640 FFs/lane) at zero II=1.00 loss!
  logic [VPU_LANES-1:0] ex2_comb_alu_sat_v;
  logic [47:0]          ex1_comb_s_c [VPU_LANES][4];
  logic [46:0]          ex1_comb_c_c [VPU_LANES][4];
  logic [DATA_W-1:0]    ex3_final_data_c;

  logic [DATA_W-1:0]    fp32_ret_data_c;
  logic [4:0]           fp32_ret_flags_v [VPU_LANES];

  for (genvar ln = 0; ln < VPU_LANES; ln++) begin : g_lane
    localparam int unsigned LANE_ELEM_OFF_8  = ln * 16;
    localparam int unsigned LANE_ELEM_OFF_16 = ln * 8;
    localparam int unsigned LANE_ELEM_OFF_32 = ln * 4;
    localparam int unsigned LANE_ELEM_OFF_64 = ln * 2;
    localparam logic        LN_INV           = ln[0];

    // ------------------------------------------------------------------ 5a. Shared F0/EX0 Extract, Pre-Decoded FP32 Predicates & 3-Stage INT vd_old Pipe
    // Single VPU-wide scalar splat in eff_req_mux + unified sh_iss_*_c eliminates all per-lane splat & hold muxes!
    logic [127:0] fp32_ln_vs2_c, fp32_ln_vs1_c, fp32_ln_vd_c;
    assign fp32_ln_vs2_c = sh_iss_vs2_c[ln*128 +: 128];
    assign fp32_ln_vs1_c = sh_iss_vs1_c[ln*128 +: 128];
    assign fp32_ln_vd_c  = sh_iss_vd_old_c[ln*128 +: 128];

    // Pre-decoded F0 op & extract controls (decoded ONCE per lane; non-FMA SGNJ/MIN/MAX/CMP routed to AUX!)
    logic       f0_iss_is_fma_c, f0_iss_is_addsub_c, f0_iss_is_mul_c, f0_iss_neg_p_c, f0_iss_neg_c_c;
    logic       f0_iss_is_cvt_ff_c;
    logic [1:0] f0_iss_src_fmt_c, f0_iss_dst_fmt_c;
    logic [2:0] f0_iss_rm_c;
    logic [1:0] f0_iss_ext_mode_c, f0_iss_sel_b_c, f0_iss_sel_c_c;
    logic       f0_iss_sel_a_c;

    always_comb begin : fp32_iss_dec_comb
      logic [5:0] op_v;
      op_v               = fp32_iss_meta_c.op;
      f0_iss_is_fma_c    = 1'b0;
      f0_iss_is_addsub_c = 1'b0;
      f0_iss_is_mul_c    = 1'b0;
      f0_iss_neg_p_c     = 1'b0;
      f0_iss_neg_c_c     = 1'b0;
      f0_iss_is_cvt_ff_c = 1'b0;
      f0_iss_rm_c        = fp32_iss_meta_c.frm;
      f0_iss_sel_a_c     = 1'b0;
      f0_iss_sel_b_c     = 2'd0;
      f0_iss_sel_c_c     = 2'd0;

      if (op_v == VFOP_WFMACCBF16) begin
        f0_iss_src_fmt_c  = FP_FMT_S;
        f0_iss_dst_fmt_c  = FP_FMT_S;
        f0_iss_ext_mode_c = 2'd1;
      end else if (op_v == VFOP_WCVT_FF) begin
        f0_iss_src_fmt_c  = (fp32_iss_meta_c.fp_fmt == FP_FMT_BF16) ? FP_FMT_BF16 : FP_FMT_H;
        f0_iss_dst_fmt_c  = FP_FMT_S;
        f0_iss_ext_mode_c = 2'd2;
      end else if (op_v == VFOP_NCVT_FF) begin
        f0_iss_src_fmt_c  = FP_FMT_S;
        f0_iss_dst_fmt_c  = (fp32_iss_meta_c.fp_fmt == FP_FMT_BF16) ? FP_FMT_BF16 : FP_FMT_H;
        f0_iss_ext_mode_c = 2'd0;
      end else if (fp32_iss_meta_c.fp_fmt == FP_FMT_S) begin
        f0_iss_src_fmt_c  = FP_FMT_S;
        f0_iss_dst_fmt_c  = FP_FMT_S;
        f0_iss_ext_mode_c = 2'd0;
      end else begin
        f0_iss_src_fmt_c  = fp32_iss_meta_c.fp_fmt;
        f0_iss_dst_fmt_c  = fp32_iss_meta_c.fp_fmt;
        f0_iss_ext_mode_c = 2'd3;
      end

      case (op_v)
        VFOP_ADD: begin
          f0_iss_is_fma_c = 1'b1; f0_iss_is_addsub_c = 1'b1;
          f0_iss_sel_a_c = 1'b0; f0_iss_sel_b_c = 2'd3; f0_iss_sel_c_c = 2'd1;
        end
        VFOP_SUB: begin
          f0_iss_is_fma_c = 1'b1; f0_iss_is_addsub_c = 1'b1; f0_iss_neg_c_c = 1'b1;
          f0_iss_sel_a_c = 1'b0; f0_iss_sel_b_c = 2'd3; f0_iss_sel_c_c = 2'd1;
        end
        VFOP_RSUB: begin
          f0_iss_is_fma_c = 1'b1; f0_iss_is_addsub_c = 1'b1; f0_iss_neg_c_c = 1'b1;
          f0_iss_sel_a_c = 1'b1; f0_iss_sel_b_c = 2'd3; f0_iss_sel_c_c = 2'd2;
        end
        VFOP_MUL: begin
          f0_iss_is_fma_c = 1'b1; f0_iss_is_mul_c = 1'b1;
        end
        VFOP_MACC, VFOP_WFMACCBF16: begin
          f0_iss_is_fma_c = 1'b1;
          f0_iss_sel_a_c = 1'b1; f0_iss_sel_b_c = 2'd1; f0_iss_sel_c_c = 2'd3;
        end
        VFOP_NMACC: begin
          f0_iss_is_fma_c = 1'b1; f0_iss_neg_p_c = 1'b1; f0_iss_neg_c_c = 1'b1;
          f0_iss_sel_a_c = 1'b1; f0_iss_sel_b_c = 2'd1; f0_iss_sel_c_c = 2'd3;
        end
        VFOP_MSAC: begin
          f0_iss_is_fma_c = 1'b1; f0_iss_neg_c_c = 1'b1;
          f0_iss_sel_a_c = 1'b1; f0_iss_sel_b_c = 2'd1; f0_iss_sel_c_c = 2'd3;
        end
        VFOP_NMSAC: begin
          f0_iss_is_fma_c = 1'b1; f0_iss_neg_p_c = 1'b1;
          f0_iss_sel_a_c = 1'b1; f0_iss_sel_b_c = 2'd1; f0_iss_sel_c_c = 2'd3;
        end
        VFOP_MADD: begin
          f0_iss_is_fma_c = 1'b1;
          f0_iss_sel_a_c = 1'b1; f0_iss_sel_b_c = 2'd2; f0_iss_sel_c_c = 2'd2;
        end
        VFOP_NMADD: begin
          f0_iss_is_fma_c = 1'b1; f0_iss_neg_p_c = 1'b1; f0_iss_neg_c_c = 1'b1;
          f0_iss_sel_a_c = 1'b1; f0_iss_sel_b_c = 2'd2; f0_iss_sel_c_c = 2'd2;
        end
        VFOP_MSUB: begin
          f0_iss_is_fma_c = 1'b1; f0_iss_neg_c_c = 1'b1;
          f0_iss_sel_a_c = 1'b1; f0_iss_sel_b_c = 2'd2; f0_iss_sel_c_c = 2'd2;
        end
        VFOP_NMSUB: begin
          f0_iss_is_fma_c = 1'b1; f0_iss_neg_p_c = 1'b1;
          f0_iss_sel_a_c = 1'b1; f0_iss_sel_b_c = 2'd2; f0_iss_sel_c_c = 2'd2;
        end
        default: begin // VFOP_WCVT_FF, VFOP_NCVT_FF
          f0_iss_is_cvt_ff_c = 1'b1;
        end
      endcase
    end

    // Shared F0 raw extract (registered into `ln_ex0_vs2_q`, `ln_ex0_vs1_q`, `ln_vd_pipe_q[0]` -> -384 FFs/lane!)
    (* keep *) logic [5:0] ln_fp32_hold_sel_q;
    (* keep *) logic [1:0] ln_fp32_m6_sew32_q, ln_fp32_m6_beathi_q;
    logic [127:0] fp32_f0_a_vec_c, fp32_f0_b_vec_c, fp32_f0_c_vec_c;
    always_comb begin : fp32_s0_extract
      fp32_f0_a_vec_c = 128'd0;
      fp32_f0_b_vec_c = 128'd0;
      fp32_f0_c_vec_c = 128'd0;
      for (int fe = 0; fe < 4; fe++) begin
        logic [31:0] evs2, evs1, evd, fa, fb, fc;
        logic [15:0] h_vs2, h_vs1, h_vd;
        logic        bh_vs2, bh_vs1, bh_vd;
        // Per-lane, per-operand, per-half unmergeable beat-hi select (kills L2 `fp32_hold_q` FO=690 4.53 ns wall!)
        bh_vs2 = (fe < 2) ? (ln_fp32_hold_sel_q[0] ^ LN_INV) : (ln_fp32_hold_sel_q[1] ^ (!LN_INV));
        bh_vs1 = (fe < 2) ? (ln_fp32_hold_sel_q[2] ^ LN_INV) : (ln_fp32_hold_sel_q[3] ^ (!LN_INV));
        bh_vd  = (fe < 2) ? (ln_fp32_hold_sel_q[4] ^ LN_INV) : (ln_fp32_hold_sel_q[5] ^ (!LN_INV));
        h_vs2  = bh_vs2 ? fp32_ln_vs2_c[(fe + 4)*16 +: 16] : fp32_ln_vs2_c[fe*16 +: 16];
        h_vs1  = bh_vs1 ? fp32_ln_vs1_c[(fe + 4)*16 +: 16] : fp32_ln_vs1_c[fe*16 +: 16];
        h_vd   = bh_vd  ? fp32_ln_vd_c[(fe + 4)*16 +: 16]  : fp32_ln_vd_c[fe*16 +: 16];
        unique case (f0_iss_ext_mode_c)
          2'd1: begin // VFOP_WFMACCBF16
            evs2 = {fp32_ln_vs2_c[fe*16 +: 16], 16'h0000};
            evs1 = {fp32_ln_vs1_c[fe*16 +: 16], 16'h0000};
            evd  = fp32_ln_vd_c[fe*32 +: 32];
          end
          2'd2: begin // VFOP_WCVT_FF
            evs2 = {16'd0, fp32_ln_vs2_c[fe*16 +: 16]};
            evs1 = 32'd0;
            evd  = 32'd0;
          end
          2'd3: begin // FP16 / BF16 native (beat 0 or beat 1)
            evs2 = {16'd0, h_vs2};
            evs1 = {16'd0, h_vs1};
            evd  = {16'd0, h_vd};
          end
          default: begin // FP32 / NCVT_FF
            evs2 = fp32_ln_vs2_c[fe*32 +: 32];
            evs1 = fp32_ln_vs1_c[fe*32 +: 32];
            evd  = fp32_ln_vd_c[fe*32 +: 32];
          end
        endcase
        fa = f0_iss_sel_a_c ? evs1 : evs2;
        unique case (f0_iss_sel_b_c)
          2'd0: fb = evs1;
          2'd1: fb = evs2;
          2'd2: fb = evd;
          2'd3: fb = 32'd0;
        endcase
        unique case (f0_iss_sel_c_c)
          2'd0: fc = 32'd0;
          2'd1: fc = evs1;
          2'd2: fc = evs2;
          2'd3: fc = evd;
        endcase
        fp32_f0_a_vec_c[fe*32 +: 32] = fa;
        fp32_f0_b_vec_c[fe*32 +: 32] = fb;
        fp32_f0_c_vec_c[fe*32 +: 32] = fc;
      end
    end

    // Pre-compute compact 12-bit per-lane FP32 retire predicates at F0 issue via 1 constant-offset adder + 2 subtractors!
    logic [11:0] ln_fp_pred_iss_c;
    logic [11:0] ln_fp_pred_q [7];
    always_comb begin : fp32_iss_pred_comb
      logic [VL_W-1:0]        eb_off, eb_beat;
      logic signed [DIFF_W-1:0] pre_diff, vl_diff;
      logic [2:0]             pre_cnt, vl_rem;
      logic [15:0]            v0_m;
      logic                   is_nar_v, bh_p;
      bh_p     = ln_fp32_hold_sel_q[0] ^ LN_INV;
      is_nar_v = (fp32_iss_meta_c.op == VFOP_NCVT_FF);
      // Fold LANE_ELEM_OFF + (beat_hi ? 4 : 0) into ONE constant offset (deletes 1 serial adder!)
      eb_off   = (is_nar_v || fp32_iss_fmeta_c.dst_sew32)
                 ? (bh_p ? (VL_W'(LANE_ELEM_OFF_32) + VL_W'(4)) : VL_W'(LANE_ELEM_OFF_32))
                 : (bh_p ? (VL_W'(LANE_ELEM_OFF_16) + VL_W'(4)) : VL_W'(LANE_ELEM_OFF_16));
      eb_beat  = {1'b0, fp32_iss_meta_c.elem_base} + eb_off;
      pre_diff = $signed({2'b00, fp32_iss_meta_c.vstart}) - $signed({1'b0, eb_beat});
      vl_diff  = $signed({1'b0,  fp32_iss_meta_c.vl})     - $signed({1'b0, eb_beat});
      pre_cnt  = pre_diff[DIFF_W-1] ? 3'd0 : ((|pre_diff[DIFF_W-2:2]) ? 3'd4 : {1'b0, pre_diff[1:0]});
      vl_rem   = vl_diff[DIFF_W-1]  ? 3'd0 : ((|vl_diff[DIFF_W-2:2])  ? 3'd4 : {1'b0, vl_diff[1:0]});
      v0_m     = fp32_iss_mask_c[ln*16 +: 16];
      ln_fp_pred_iss_c = 12'd0;
      for (int fe = 0; fe < 4; fe++) begin
        logic       v0_b, pre_v, tl_v, moff_v, is_act;
        logic [1:0] sel_v;
        v0_b   = bh_p ? v0_m[fe + 4] : v0_m[fe];
        pre_v  = !fp32_iss_meta_c.is_wasm && (3'(fe) < pre_cnt);
        tl_v   = !fp32_iss_meta_c.is_wasm && (3'(fe) >= vl_rem);
        moff_v = !fp32_iss_meta_c.is_wasm && !pre_v && !tl_v && fp32_iss_meta_c.mask_en && !v0_b;
        is_act = fp32_iss_meta_c.is_wasm || (!pre_v && !tl_v && !moff_v);
        if (pre_v)       sel_v = 2'd1;
        else if (tl_v)   sel_v = fp32_iss_meta_c.vta ? 2'd2 : 2'd1;
        else if (moff_v) sel_v = fp32_iss_meta_c.vma ? 2'd2 : 2'd1;
        else             sel_v = 2'd0;
        ln_fp_pred_iss_c[fe*3 +: 3] = {sel_v, is_act};
      end
    end

    // Slim 3-stage vd_old shift register for INT EX0..EX2 ONLY (`[0]` also shared with FP32 F0_c -> -640 FFs/lane!)
    logic [127:0] ln_vd_pipe_q [3];

    // ------------------------------------------------------------------ 5b. Slim Integer EX0 Control Pre-Decode
    logic [127:0] ln_iss_vs2_c, ln_iss_vs1_c, ln_iss_vd_c;
    assign ln_iss_vs2_c = sh_iss_vs2_c[ln*128 +: 128];
    assign ln_iss_vs1_c = sh_iss_vs1_c[ln*128 +: 128];
    assign ln_iss_vd_c  = sh_iss_vd_old_c[ln*128 +: 128];

    // Per-operand, per-64b-half F0/EX0 share select driven by unmergeable `ln_fp32_hold_sel_q[5:0]`
    // (kills L2 `fp32_hold_q` FO=688 4.53 ns Sky130HD Q-delay -> FO <= 64 per bit!)
    logic [1:0] ln_sel_fp32_a_c, ln_sel_fp32_b_c, ln_sel_fp32_c_c;
    assign ln_sel_fp32_a_c[0] = !mul_hold_q && ((ln_fp32_hold_sel_q[0] ^ LN_INV)    || eff_is_fp32_pipe_c);
    assign ln_sel_fp32_a_c[1] = !mul_hold_q && ((ln_fp32_hold_sel_q[1] ^ (!LN_INV)) || eff_is_fp32_pipe_c);
    assign ln_sel_fp32_b_c[0] = !mul_hold_q && ((ln_fp32_hold_sel_q[2] ^ LN_INV)    || eff_is_fp32_pipe_c);
    assign ln_sel_fp32_b_c[1] = !mul_hold_q && ((ln_fp32_hold_sel_q[3] ^ (!LN_INV)) || eff_is_fp32_pipe_c);
    assign ln_sel_fp32_c_c[0] = !mul_hold_q && ((ln_fp32_hold_sel_q[4] ^ LN_INV)    || eff_is_fp32_pipe_c);
    assign ln_sel_fp32_c_c[1] = !mul_hold_q && ((ln_fp32_hold_sel_q[5] ^ (!LN_INV)) || eff_is_fp32_pipe_c);

    logic [2:0]  iss_sew_oh_c, iss_alu_lnk_c, iss_res_sel_c;
    logic        iss_alu_is_sub_c, iss_alu_is_rsub_c, iss_alu_is_zero_a_c;
    logic        iss_shf_is_left_c, iss_shf_is_rot_c, iss_shf_is_arith_c, iss_is_rev8_c;
    logic        iss_mul_is_dot_c, iss_mul_is_dot8_c, iss_mul_is_hi_c, iss_mul_m32_lo_c;
    logic        iss_mul_asgn_c, iss_mul_bsgn_c, iss_mul_madd_c, iss_is_shuffle_c;
    logic        iss_mul_is_mac_c, iss_mul_mac_sub_c;

    always_comb begin : ln_ex0_predec
      logic [5:0] op_v;
      logic [1:0] sew_v;
      op_v  = int_iss_meta_c.op;
      sew_v = int_iss_meta_c.sew;

      iss_sew_oh_c        = {(sew_v == 2'd2), (sew_v == 2'd1), (sew_v == 2'd0)};
      iss_alu_lnk_c       = {(sew_v == 2'd3), (sew_v >= 2'd2), (sew_v != 2'd0)};
      iss_alu_is_rsub_c   = (op_v == VOP_RSUB);
      iss_alu_is_zero_a_c = (op_v == VOP_ABS) || (op_v == VOP_NEG);
      iss_alu_is_sub_c    = (op_v == VOP_SUB) || iss_alu_is_rsub_c ||
                            ((op_v >= VOP_MSEQ) && (op_v <= VOP_MSGT)) ||
                            ((op_v >= VOP_MINU) && (op_v <= VOP_MAX)) ||
                            (op_v == VOP_SSUBU) || (op_v == VOP_SSUB) ||
                            (op_v == VOP_ASUBU) || (op_v == VOP_ASUB) || iss_alu_is_zero_a_c;

      iss_shf_is_left_c   = (op_v == VOP_SLL) || (op_v == VOP_ROL);
      iss_shf_is_rot_c    = (op_v == VOP_ROL) || (op_v == VOP_ROR);
      iss_shf_is_arith_c  = (op_v == VOP_SRA);
      iss_is_rev8_c       = (op_v == VOP_REV8);

      iss_mul_is_dot8_c   = (op_v == VOP_DOT_I8S) || (op_v == VOP_DOT_I8U) || (op_v == VOP_DOT_I8SU);
      iss_mul_is_dot_c    = (op_v == VOP_DOT_I16S) || iss_mul_is_dot8_c;
      iss_mul_is_hi_c     = (op_v == VOP_MULH) || (op_v == VOP_MULHU) || (op_v == VOP_MULHSU);
      iss_mul_m32_lo_c    = !iss_mul_is_dot_c && (sew_v == 2'd2) && !iss_mul_is_hi_c;
      iss_mul_asgn_c      = (op_v == VOP_MULH) || (op_v == VOP_MULHSU) || (op_v == VOP_DOT_I16S) ||
                            (op_v == VOP_DOT_I8S) || (op_v == VOP_DOT_I8SU);
      iss_mul_bsgn_c      = (op_v == VOP_MULH) || (op_v == VOP_DOT_I16S) || (op_v == VOP_DOT_I8S);
      iss_mul_madd_c      = (op_v == VOP_MADD) || (op_v == VOP_NMSUB);
      iss_mul_is_mac_c    = (op_v == VOP_MACC) || (op_v == VOP_NMSAC) ||
                            (op_v == VOP_MADD) || (op_v == VOP_NMSUB) || iss_mul_is_dot8_c;
      iss_mul_mac_sub_c   = (op_v == VOP_NMSAC) || (op_v == VOP_NMSUB);
      iss_is_shuffle_c    = (op_v == VOP_SHUFFLE);

      if (int_iss_meta_c.is_fp)                                                     iss_res_sel_c = 3'd6;
      else if (((op_v >= VOP_AND) && (op_v <= VOP_NOT)) || (op_v == VOP_BITSELECT) ||
               (op_v == VOP_BITMASK) || int_iss_is_mul_c)                           iss_res_sel_c = 3'd1;
      else if ((op_v >= VOP_SLL) && (op_v <= VOP_ROR))                              iss_res_sel_c = 3'd2;
      else if ((op_v >= VOP_BREV) && (op_v <= VOP_CPOP))                            iss_res_sel_c = 3'd3;
      else if ((op_v == VOP_SWIZZLE) || (op_v == VOP_SHUFFLE))                      iss_res_sel_c = 3'd4;
      else if (op_v == VOP_MERGE)                                                   iss_res_sel_c = 3'd5;
      else                                                                          iss_res_sel_c = 3'd0;
    end

    // Shared EX0/F0 datapath registers + EX0/EX1/EX2 controls
    logic [127:0] ln_ex0_vs2_q, ln_ex0_vs1_q;
    logic [15:0]  ln_ex0_mask_q;
    logic [5:0]   ln_ex0_op_q;
    logic [1:0]   ln_ex0_sew_q, ln_ex0_vxrm_q, ln_ex0_fp_fmt_q;
    logic [3:0]   ln_ex0_mul_beat_q;
    logic         ln_ex0_mask_en_q, ln_ex0_is_wasm_q, ln_ex0_is_fp_q;
    logic [2:0]   ln_ex0_zvbb_sew_oh_n_q, ln_ex0_res_sel_q;
    logic         ln_ex0_shf_is_left_q, ln_ex0_shf_is_rot_q, ln_ex0_shf_is_arith_q;
    logic         ln_ex0_mul_madd_q, ln_ex0_is_shuffle_q;
    logic         ln_ex0_mul_is_dot_q, ln_ex0_mul_is_hi_q, ln_ex0_mul_is_mac_q, ln_ex0_mul_mac_sub_q;

    // Resettable unmergeable EX0 ALU/Shift/Zvbb & EX2 MAC controls (4x 32b word-sliced ALU/rev8 ops -> FO <= 32!)
    //   - ECE 551/552 Fanout Cap (V12): Splitting `is_rev8_w_q[3:0]` (FO 128->32) and separating
    //     `is_rsub_a_w_q[3:0]` (op_a mux) from `is_rsub_b_w_q[3:0]` (op_b mux, FO 64->32) eliminates
    //     Sky130HD `edfxtp_1` Q-delay bloat across EX0 -> EX1.
    (* keep *) logic [2:0] ln_ex0_alu_lnk_h0_q, ln_ex0_alu_lnk_h1_q, ln_ex0_zvbb_lnk_q;
    (* keep *) logic [1:0] ln_ex0_shf_sew_q;
    (* keep *) logic [3:0] ln_ex0_alu_is_sub_w_q, ln_ex0_alu_is_rsub_a_w_q, ln_ex0_alu_is_rsub_b_w_q, ln_ex0_alu_is_zero_a_w_q;
    (* keep *) logic [3:0] ln_ex0_is_rev8_w_q;
    (* keep *) logic [7:0] ln_ex0_mul_madd_h_q;
    (* keep *) logic [1:0] ln_ex2_is_mac_h_q, ln_ex2_mac_sub_h_q, ln_ex2_is_madd_h_q;
    (* keep *) logic [2:0] ln_ex2_mac_lnk_h0_q, ln_ex2_mac_lnk_h1_q;

    // Pre-decoded per-multiplier unmergeable flat halfword controls (driven by `g_mk_ctrl[0..3]` below!)
    //   - ECE 551/552 Area & Fanout Closure (V13): Pre-decoding halfword indices (ha/hb) and sign/byte
    //     flags at EX0 issue eliminates 5 duplicate mode muxes per multiplier (-3.8 kGE/lane) and caps
    //     every EX1 select FF at FO <= 16 (eliminating Sky130HD `clkdlybuf4s50_1` delay buffers!).
    logic [2:0] ln_ex0_mha_lo_e [4], ln_ex0_mha_hi_e [4];
    logic [2:0] ln_ex0_mhb_lo_e [4], ln_ex0_mhb_hi_e [4];
    logic [2:0] ln_ex0_msa_e    [4], ln_ex0_msb_e    [4]; // {is_s8, sext, m32_lo}
    logic       ln_fp_sela_e    [4];
    logic       ln_fp_selb_e    [4];
    logic [3:0] ln_ex1_mbeat_e  [4];
    logic [1:0] ln_ex1_msew_e   [4];
    logic [2:0] ln_ex1_mctrl_e  [4]; // {acc_en, is_dot, is_hi}
    logic       ln_ex1_mhi_acc_e[4]; // dedicated copy of is_hi for acc36_k (kills 1.05 ns Sky130HD Q-delay!)

    // De-polarized EX0 scalar controls
    logic [5:0] ex0_op_e;
    logic [1:0] ex0_sew_e, ex0_vxrm_e, ex0_fp_fmt_e;
    logic [3:0] ex0_mul_beat_e;
    logic [2:0] ex0_zvbb_sew_oh_n_e, ex0_res_sel_e;
    logic       ex0_mask_en_e, ex0_is_wasm_e, ex0_is_fp_e;
    logic       ex0_shf_is_left_e, ex0_shf_is_rot_e, ex0_shf_is_arith_e;
    logic       ex0_mul_madd_e, ex0_is_shuffle_e;
    logic       ex0_mul_is_dot_e, ex0_mul_is_hi_e, ex0_mul_is_mac_e, ex0_mul_mac_sub_e;

    assign ex0_op_e            = ln_ex0_op_q            ^ {6{LN_INV}};
    assign ex0_sew_e           = ln_ex0_sew_q           ^ {2{LN_INV}};
    assign ex0_vxrm_e          = ln_ex0_vxrm_q          ^ {2{LN_INV}};
    assign ex0_fp_fmt_e        = ln_ex0_fp_fmt_q        ^ {2{LN_INV}};
    assign ex0_mul_beat_e      = ln_ex0_mul_beat_q      ^ {4{LN_INV}};
    assign ex0_zvbb_sew_oh_n_e = ln_ex0_zvbb_sew_oh_n_q ^ {3{LN_INV}};
    assign ex0_res_sel_e       = ln_ex0_res_sel_q       ^ {3{LN_INV}};
    assign ex0_mask_en_e       = ln_ex0_mask_en_q       ^ LN_INV;
    assign ex0_is_wasm_e       = ln_ex0_is_wasm_q       ^ LN_INV;
    assign ex0_is_fp_e         = ln_ex0_is_fp_q         ^ LN_INV;
    assign ex0_shf_is_left_e   = ln_ex0_shf_is_left_q   ^ LN_INV;
    assign ex0_shf_is_rot_e    = ln_ex0_shf_is_rot_q    ^ LN_INV;
    assign ex0_shf_is_arith_e  = ln_ex0_shf_is_arith_q  ^ LN_INV;
    assign ex0_mul_madd_e      = ln_ex0_mul_madd_q      ^ LN_INV;
    assign ex0_is_shuffle_e    = ln_ex0_is_shuffle_q    ^ LN_INV;
    assign ex0_mul_is_dot_e    = ln_ex0_mul_is_dot_q    ^ LN_INV;
    assign ex0_mul_is_hi_e     = ln_ex0_mul_is_hi_q     ^ LN_INV;
    assign ex0_mul_is_mac_e    = ln_ex0_mul_is_mac_q    ^ LN_INV;
    assign ex0_mul_mac_sub_e   = ln_ex0_mul_mac_sub_q   ^ LN_INV;

    // 4x Strictly Unmergeable Resettable x Unique-EN Per-Multiplier Control FFs (ECE 551/552 Fanout Cap):
    //   - Yosys `opt_dff` pushes inversions across sync-reset DFFs and `opt_merge` collapses identical ENs.
    //     Every one of the 8 multipliers (4 per lane x 2 lanes) gets a STRICTLY UNIQUE enable expression
    //     so `opt_merge` NEVER collapses any two multipliers or merges `mk_x1_sew_q` with `ex1_sew_q` (FO <= 36!).
    for (genvar k = 0; k < 4; k++) begin : g_mk_ctrl
      localparam logic K_POL = k[0] ^ LN_INV;
      logic tap_x0, tap_x1, tap_fpa, tap_fpb;
      logic en_x0_k, en_x1_k, en_fpa_k, en_fpb_k;
      if (ln == 0) begin : g_tap_l0
        if (k == 0) begin : g_k0
          assign tap_x0  = ex1_valid_q;        assign tap_x1  = ex2_valid_q;
          assign tap_fpa = fp32_v_q[2];        assign tap_fpb = mul_hold_q;
        end else if (k == 1) begin : g_k1
          assign tap_x0  = ex2_valid_q;        assign tap_x1  = mul_hold_q;
          assign tap_fpa = fp32_v_q[3];        assign tap_fpb = aux_busy_c;
        end else if (k == 2) begin : g_k2
          assign tap_x0  = mul_hold_q;         assign tap_x1  = fp32_v_q[0];
          assign tap_fpa = fp32_v_q[4];        assign tap_fpb = out_fifo_nonempty_c;
        end else begin : g_k3
          assign tap_x0  = fp32_v_q[0];        assign tap_x1  = fp32_v_q[1];
          assign tap_fpa = fp32_v_q[5];        assign tap_fpb = fp32_hold_q;
        end
      end else begin : g_tap_l1
        if (k == 0) begin : g_k0
          assign tap_x0  = fp32_v_q[1];        assign tap_x1  = fp32_v_q[2];
          assign tap_fpa = fp32_v_q[6];        assign tap_fpb = rf_valid_q;
        end else if (k == 1) begin : g_k1
          assign tap_x0  = fp32_v_q[2];        assign tap_x1  = fp32_v_q[3];
          assign tap_fpa = ex0_valid_q;        assign tap_fpb = fp32_vd_hold_q;
        end else if (k == 2) begin : g_k2
          assign tap_x0  = fp32_v_q[3];        assign tap_x1  = fp32_v_q[4];
          assign tap_fpa = ex1_valid_q;        assign tap_fpb = ex0_is_mul_q;
        end else begin : g_k3
          assign tap_x0  = fp32_v_q[4];        assign tap_x1  = fp32_v_q[5];
          assign tap_fpa = ex2_valid_q;        assign tap_fpb = ex1_is_mul_q;
        end
      end
      assign en_x0_k  = int_iss_fire_c || ex0_valid_q || tap_x0;
      assign en_x1_k  = ex0_valid_q    || ex1_valid_q || tap_x1;
      assign en_fpa_k = fp32_v_q[0]    || fp32_v_q[1] || tap_fpa;
      assign en_fpb_k = fp32_v_q[0]    || fp32_v_q[1] || tap_fpb;

      // Four strictly unique EX0 enables per multiplier so lo/hi halfword index FFs NEVER merge (FO <= 16!)
      logic en_x0b_k, en_x0c_k, en_x0d_k;
      assign en_x0b_k = int_iss_fire_c || ex0_valid_q || tap_fpb;
      assign en_x0c_k = int_iss_fire_c || ex0_valid_q || tap_x1;
      assign en_x0d_k = int_iss_fire_c || ex0_valid_q || tap_fpa;

      logic [2:0] pre_ha_c, pre_hb_c;
      logic       pre_s8_c, pre_s8o_c, pre_sa_c, pre_sb_c;
      always_comb begin : mk_predec_k
        logic [1:0] la64, lb64;
        unique case (int_iss_mul_beat_c)
          4'd0, 4'd1, 4'd3, 4'd6:   la64 = 2'd0;
          4'd2, 4'd4, 4'd7, 4'd10:  la64 = 2'd1;
          4'd5, 4'd8, 4'd11, 4'd13: la64 = 2'd2;
          default:                  la64 = 2'd3;
        endcase
        unique case (int_iss_mul_beat_c)
          4'd0, 4'd2, 4'd5, 4'd9:   lb64 = 2'd0;
          4'd1, 4'd4, 4'd8, 4'd12:  lb64 = 2'd1;
          4'd3, 4'd7, 4'd11, 4'd14: lb64 = 2'd2;
          default:                  lb64 = 2'd3;
        endcase
        pre_s8_c  = 1'b0;
        pre_s8o_c = 1'b0;
        if (iss_mul_is_dot8_c) begin
          pre_ha_c  = {k[1:0], int_iss_mul_beat_c[1]};
          pre_hb_c  = {k[1:0], int_iss_mul_beat_c[1]};
          pre_s8_c  = 1'b1;
          pre_s8o_c = int_iss_mul_beat_c[0];
          pre_sa_c  = iss_mul_asgn_c;
          pre_sb_c  = iss_mul_bsgn_c;
        end else if (iss_mul_is_dot_c) begin
          pre_ha_c = {k[1:0], int_iss_mul_beat_c[0]};
          pre_hb_c = {k[1:0], int_iss_mul_beat_c[0]};
          pre_sa_c = 1'b1;
          pre_sb_c = 1'b1;
        end else unique case (int_iss_meta_c.sew)
          2'd0: begin
            pre_ha_c  = {int_iss_mul_beat_c[1:0], k[1]};
            pre_hb_c  = {int_iss_mul_beat_c[1:0], k[1]};
            pre_s8_c  = 1'b1;
            pre_s8o_c = k[0];
            pre_sa_c  = iss_mul_asgn_c;
            pre_sb_c  = iss_mul_bsgn_c;
          end
          2'd1: begin
            pre_ha_c = {int_iss_mul_beat_c[0], k[1:0]};
            pre_hb_c = {int_iss_mul_beat_c[0], k[1:0]};
            pre_sa_c = iss_mul_asgn_c;
            pre_sb_c = iss_mul_bsgn_c;
          end
          2'd2: begin
            pre_ha_c = {k[1:0], iss_mul_is_hi_c && int_iss_mul_beat_c[1]};
            pre_hb_c = {k[1:0], iss_mul_is_hi_c && int_iss_mul_beat_c[0]};
            pre_sa_c = iss_mul_asgn_c && int_iss_mul_beat_c[1];
            pre_sb_c = iss_mul_bsgn_c && int_iss_mul_beat_c[0];
          end
          default: begin
            pre_ha_c = {k[1], la64};
            pre_hb_c = {k[1], lb64};
            pre_sa_c = iss_mul_asgn_c && (la64 == 2'd3);
            pre_sb_c = iss_mul_bsgn_c && (lb64 == 2'd3);
          end
        endcase
      end

      (* keep *) logic [2:0] mk_x0_ha_lo_q, mk_x0_ha_hi_q, mk_x0_hb_lo_q, mk_x0_hb_hi_q;
      (* keep *) logic [2:0] mk_x0_sa_q, mk_x0_sb_q;
      (* keep *) logic [3:0] mk_x1_beat_q;
      (* keep *) logic [1:0] mk_x1_sew_q;
      (* keep *) logic [2:0] mk_x1_ctrl_q;
      (* keep *) logic       mk_x1_hi_acc_q;
      (* keep *) logic       mk_fp_sela_q, mk_fp_selb_q;

      always_ff @(posedge clk_i) begin : mk_ctrl_ff
        if (rst_i || flush_i) begin
          mk_x0_ha_lo_q  <= {3{K_POL}};
          mk_x0_ha_hi_q  <= {3{!K_POL}};
          mk_x0_hb_lo_q  <= {3{K_POL}};
          mk_x0_hb_hi_q  <= {3{!K_POL}};
          mk_x0_sa_q     <= {3{K_POL}};
          mk_x0_sb_q     <= {3{!K_POL}};
          mk_x1_beat_q   <= {4{K_POL}};
          mk_x1_sew_q    <= {2{K_POL}};
          mk_x1_ctrl_q   <= {3{K_POL}};
          mk_x1_hi_acc_q <= !K_POL;
          mk_fp_sela_q   <= K_POL;
          mk_fp_selb_q   <= !K_POL;
        end else begin
          if (en_x0_k) begin
            mk_x0_ha_lo_q <= pre_ha_c ^ {3{K_POL}};
            mk_x0_sa_q    <= {pre_s8_c, pre_sa_c, (pre_s8_c ? pre_s8o_c : iss_mul_m32_lo_c)} ^ {3{K_POL}};
          end
          if (en_x0b_k) mk_x0_ha_hi_q <= pre_ha_c ^ {3{!K_POL}};
          if (en_x0c_k) begin
            mk_x0_hb_lo_q <= pre_hb_c ^ {3{K_POL}};
            mk_x0_sb_q    <= {pre_s8_c, pre_sb_c, (pre_s8_c ? pre_s8o_c : iss_mul_m32_lo_c)} ^ {3{!K_POL}};
          end
          if (en_x0d_k) mk_x0_hb_hi_q <= pre_hb_c ^ {3{!K_POL}};
          if (en_x1_k) begin
            mk_x1_beat_q <= ex0_mul_beat_e ^ {4{K_POL}};
            mk_x1_sew_q  <= ex0_sew_e      ^ {2{K_POL}};
            mk_x1_ctrl_q <= {(ex0_valid_q && ex0_is_mul_q), ex0_mul_is_dot_e, ex0_mul_is_hi_e} ^ {3{K_POL}};
          end
          if (en_x1_k || tap_fpa) mk_x1_hi_acc_q <= ex0_mul_is_hi_e ^ (!K_POL);
          if (en_fpa_k) mk_fp_sela_q <= fp32_v_q[0] ^ K_POL;
          if (en_fpb_k) mk_fp_selb_q <= fp32_v_q[0] ^ (!K_POL);
        end
      end

      assign ln_ex0_mha_lo_e[k]  = mk_x0_ha_lo_q  ^ {3{K_POL}};
      assign ln_ex0_mha_hi_e[k]  = mk_x0_ha_hi_q  ^ {3{!K_POL}};
      assign ln_ex0_mhb_lo_e[k]  = mk_x0_hb_lo_q  ^ {3{K_POL}};
      assign ln_ex0_mhb_hi_e[k]  = mk_x0_hb_hi_q  ^ {3{!K_POL}};
      assign ln_ex0_msa_e[k]     = mk_x0_sa_q     ^ {3{K_POL}};
      assign ln_ex0_msb_e[k]     = mk_x0_sb_q     ^ {3{!K_POL}};
      assign ln_ex1_mbeat_e[k]   = mk_x1_beat_q   ^ {4{K_POL}};
      assign ln_ex1_msew_e[k]    = mk_x1_sew_q    ^ {2{K_POL}};
      assign ln_ex1_mctrl_e[k]   = mk_x1_ctrl_q   ^ {3{K_POL}};
      assign ln_ex1_mhi_acc_e[k] = mk_x1_hi_acc_q ^ (!K_POL);
      assign ln_fp_sela_e[k]    = mk_fp_sela_q  ^ K_POL;
      assign ln_fp_selb_e[k]    = mk_fp_selb_q  ^ (!K_POL);
    end

    // EX1 payload registers (reuses ln_ex1_data_q for MADD vs2 -> deletes ln_ex1_vs2_q (-128 FFs/lane)!)
    // 4x unmergeable SEW copies (alu0/alu1/shf0/shf1 -> FO <= 45 vs 391 in V10!)
    logic [127:0] ln_ex1_data_q;
    logic [7:0]   ln_ex1_mul32_hi8_q [4];
    logic [63:0]  ln_ex1_aux_q;
    logic [15:0]  ln_ex1_mask_q;
    logic [5:0]   ln_ex1_op_q;
    (* keep *) logic [1:0] ln_ex1_sew_alu0_q, ln_ex1_sew_alu1_q, ln_ex1_sew_shf0_q, ln_ex1_sew_shf1_q;
    (* keep *) logic [1:0] ln_ex1_mul_sew_q;
    (* keep *) logic       ln_ex1_mul_dot_q, ln_ex1_mul_hi_q, ln_ex1_is_swsh_acc_q;
    logic [1:0]   ln_ex1_vxrm_q;
    logic [3:0]   ln_ex1_mul_beat_q;
    logic [2:0]   ln_ex1_res_sel_q;
    logic         ln_ex1_is_mul_q, ln_ex1_is_swsh_q, ln_ex1_is_shuffle_q, ln_ex1_is_wasm_q, ln_ex1_is_fp_q;
    logic         ln_ex1_shf_is_left_q, ln_ex1_shf_is_rot_q;
    logic         ln_ex1_is_mac_q, ln_ex1_mac_sub_q, ln_ex1_is_madd_q;

    // EX2 payload registers + ONE compact 168-bit multi-beat accumulator (MADD reuses sh_hold_vs2_q -> -128 FFs/lane!)
    logic [127:0] ln_ex2_data_q;
    logic [167:0] ln_mul_acc_q;
    logic [15:0]  ln_ex2_alu_mask_q, ln_ex2_mask_q;
    logic [15:0]  ln_ex2_pre_q, ln_ex2_tl_q;
    logic [1:0]   ln_ex2_sew_q;
    logic         ln_ex2_vta_q, ln_ex2_vma_q, ln_ex2_mask_en_q;
    logic         ln_ex2_op_is_merge_q, ln_ex2_is_cmp_q, ln_ex2_is_bitmask_q, ln_ex2_is_wasm_q;

    // ------------------------------------------------------------------ 5c. EX1: Shared bitrev128 + ALU P1 (w/ MIN/MAX/ABS) + Shift P1 + Zvbb/Swizzle16/Logic + 4x Unified 48b Booth CSA
    logic [127:0]  ln_brev8_c, ln_bitrev_c;
    seg_alu_p1_t   ln_alu_p1_c;
    seg_shift_p1_t ln_shf_p1_c;
    logic [17:0]   ln_swsh16_c;
    logic [127:0]  ln_zvbb_c, ln_logic_c, ln_merge_c, ln_fp_sign_c, ln_alu_or_mm_c;
    logic [127:0]  ln_ex1_data_c;
    logic [63:0]   ln_ex1_aux_c;

    // ONE shared segmented bit/byte reverser feeding BOTH `exec_seg_shift_p1` & `exec_zvbb128` (-1.3 kGE/lane!)
    // Word-sliced `ln_ex0_is_rev8_w_q[3:0]` caps FF fanout from 128 -> 32!
    always_comb begin : ln_shared_bitrev
      logic [127:0] rev_in, s1_v, s2_v;
      logic [2:0]   zlnk;
      zlnk = ln_ex0_zvbb_lnk_q ^ {3{LN_INV}};
      ln_brev8_c  = 128'd0; rev_in = 128'd0; s1_v = 128'd0; s2_v = 128'd0; ln_bitrev_c = 128'd0;
      for (int b = 0; b < 16; b++) ln_brev8_c[b*8 +: 8] = brev8_byte(ln_ex0_vs2_q[b*8 +: 8]);
      for (int w = 0; w < 4; w++) begin
        rev_in[w*32 +: 32] = (ln_ex0_is_rev8_w_q[w] ^ (w[0] ? (!LN_INV) : LN_INV))
                             ? ln_ex0_vs2_q[w*32 +: 32] : ln_brev8_c[w*32 +: 32];
      end
      for (int b = 0; b < 16; b++) s1_v[b*8 +: 8]        = zlnk[0] ? rev_in[(b ^ 1)*8 +: 8] : rev_in[b*8 +: 8];
      for (int b = 0; b < 16; b++) s2_v[b*8 +: 8]        = zlnk[1] ? s1_v[(b ^ 2)*8 +: 8]   : s1_v[b*8 +: 8];
      for (int b = 0; b < 16; b++) ln_bitrev_c[b*8 +: 8] = zlnk[2] ? s2_v[(b ^ 4)*8 +: 8]   : s2_v[b*8 +: 8];
    end

    assign ln_alu_p1_c = exec_seg_alu_p1(
        ln_ex0_vs2_q, ln_ex0_vs1_q,
        (ln_ex0_alu_lnk_h0_q ^ {3{LN_INV}}),
        (ln_ex0_alu_lnk_h1_q ^ {3{!LN_INV}}),
        (ln_ex0_alu_is_sub_w_q    ^ {(!LN_INV), LN_INV, (!LN_INV), LN_INV}),
        (ln_ex0_alu_is_rsub_a_w_q ^ {(!LN_INV), LN_INV, (!LN_INV), LN_INV}),
        (ln_ex0_alu_is_rsub_b_w_q ^ {LN_INV, (!LN_INV), LN_INV, (!LN_INV)}),
        (ln_ex0_alu_is_zero_a_w_q ^ {(!LN_INV), LN_INV, (!LN_INV), LN_INV})
    );
    assign ln_shf_p1_c = exec_seg_shift_p1(
        ln_ex0_vs2_q, ln_bitrev_c, ln_ex0_vs1_q,
        (ln_ex0_shf_sew_q ^ {2{!LN_INV}}),
        ex0_shf_is_left_e, ex0_shf_is_rot_e, ex0_shf_is_arith_e
    );
    assign ln_zvbb_c   = exec_zvbb128(ln_ex0_vs2_q, ln_brev8_c, ln_bitrev_c, ex0_op_e, ex0_zvbb_sew_oh_n_e);
    always_comb begin : ln_swsh16_comb
      logic [127:0] idx_vec;
      logic [2:0]   h_sel;
      logic [15:0]  idx_h;
      idx_vec = ex0_is_shuffle_e ? ln_vd_pipe_q[0] : ln_ex0_vs1_q;
      h_sel   = ex0_is_shuffle_e ? ex0_mul_beat_e[3:1] : ex0_mul_beat_e[2:0];
      unique case (h_sel)
        3'd0: idx_h = idx_vec[ 15:  0];
        3'd1: idx_h = idx_vec[ 31: 16];
        3'd2: idx_h = idx_vec[ 47: 32];
        3'd3: idx_h = idx_vec[ 63: 48];
        3'd4: idx_h = idx_vec[ 79: 64];
        3'd5: idx_h = idx_vec[ 95: 80];
        3'd6: idx_h = idx_vec[111: 96];
        3'd7: idx_h = idx_vec[127:112];
      endcase
      ln_swsh16_c = exec_swizzle_shuffle16(
          (ex0_is_shuffle_e && ex0_mul_beat_e[0]) ? ln_ex0_vs1_q : ln_ex0_vs2_q,
          idx_h, ex0_is_shuffle_e
      );
    end

    // EX1 MINU/MIN/MAXU/MAX/ABS folded directly into ALU output `res_sel == 3'd0`:
    //   - ECE 551/552 Teaching Note (V10 -> V11): Computing `e_take_a[eb]` with a runtime 4-bit
    //     index built a 16:1 dynamic mux AFTER `exec_seg_alu_p1` crossing half 0 into half 1
    //     (2.221 ns N45 / 8.06 ns Sky130HD!). Evaluating `take_b[k]` directly per byte `k=0..15`
    //     and selecting via compile-time constant ancestors `{b, b|1, b|3, b|7}` cuts 11 gates
    //     (-0.75 ns N45, -2.8 ns Sky130HD, -1.5 kGE/lane) with zero cross-half wires!
    always_comb begin : ln_logic_merge_sign
      logic [15:0] take_b;
      logic        is_mm_op, is_mm_sgn, is_mm_min, is_mm_abs;
      is_mm_op  = (ex0_op_e >= VOP_MINU) && (ex0_op_e <= VOP_MAX);
      is_mm_sgn = (ex0_op_e == VOP_MIN)  || (ex0_op_e == VOP_MAX);
      is_mm_min = (ex0_op_e == VOP_MINU) || (ex0_op_e == VOP_MIN);
      is_mm_abs = (ex0_op_e == VOP_ABS);
      for (int k = 0; k < 16; k++) begin
        logic ltu_k, lts_k, lt_k;
        ltu_k     = ~ln_alu_p1_c.b_carry[k];
        lts_k     = (ln_alu_p1_c.b_sa_msb[k] == ln_alu_p1_c.b_sb_msb[k]) ? ln_alu_p1_c.b_sa_msb[k] : ltu_k;
        lt_k      = is_mm_sgn ? lts_k : ltu_k;
        take_b[k] = is_mm_min ? lt_k : ~lt_k;
      end
      ln_alu_or_mm_c = 128'd0;
      for (int b = 0; b < 16; b++) begin
        logic take_sel, sign_a_b;
        unique case (ex0_sew_e)
          2'd0:    begin take_sel = take_b[b];     sign_a_b = ln_ex0_vs2_q[b*8 + 7];       end
          2'd1:    begin take_sel = take_b[b | 1]; sign_a_b = ln_ex0_vs2_q[(b | 1)*8 + 7]; end
          2'd2:    begin take_sel = take_b[b | 3]; sign_a_b = ln_ex0_vs2_q[(b | 3)*8 + 7]; end
          default: begin take_sel = take_b[b | 7]; sign_a_b = ln_ex0_vs2_q[(b | 7)*8 + 7]; end
        endcase
        if (is_mm_abs)     ln_alu_or_mm_c[b*8 +: 8] = sign_a_b ? ln_alu_p1_c.sum_v[b*8 +: 8] : ln_ex0_vs2_q[b*8 +: 8];
        else if (is_mm_op) ln_alu_or_mm_c[b*8 +: 8] = take_sel ? ln_ex0_vs2_q[b*8 +: 8]       : ln_ex0_vs1_q[b*8 +: 8];
        else               ln_alu_or_mm_c[b*8 +: 8] = ln_alu_p1_c.sum_v[b*8 +: 8];
      end

      unique case (ex0_op_e)
        VOP_AND:       ln_logic_c = ln_ex0_vs2_q & ln_ex0_vs1_q;
        VOP_OR:        ln_logic_c = ln_ex0_vs2_q | ln_ex0_vs1_q;
        VOP_XOR:       ln_logic_c = ln_ex0_vs2_q ^ ln_ex0_vs1_q;
        VOP_ANDN:      ln_logic_c = ln_ex0_vs2_q & (~ln_ex0_vs1_q);
        VOP_NOT:       ln_logic_c = ~ln_ex0_vs2_q;
        VOP_BITSELECT: ln_logic_c = (ln_ex0_vs2_q & ln_vd_pipe_q[0]) | (ln_ex0_vs1_q & (~ln_vd_pipe_q[0]));
        VOP_BITMASK: begin
          logic [15:0] bm16;
          bm16 = 16'd0;
          unique case (ex0_sew_e)
            2'd0:    for (int b = 0; b < 16; b++) bm16[b] = ln_ex0_vs2_q[b*8  + 7];
            2'd1:    for (int e = 0; e < 8;  e++) bm16[e] = ln_ex0_vs2_q[e*16 + 15];
            2'd2:    for (int e = 0; e < 4;  e++) bm16[e] = ln_ex0_vs2_q[e*32 + 31];
            default: for (int e = 0; e < 2;  e++) bm16[e] = ln_ex0_vs2_q[e*64 + 63];
          endcase
          ln_logic_c = {112'd0, bm16};
        end
        default:       ln_logic_c = ln_ex0_vs2_q;
      endcase

      ln_merge_c = ln_ex0_vs2_q;
      for (int b = 0; b < 16; b++) begin
        logic m_bit;
        logic m_sel_vs1;
        if (!ex0_zvbb_sew_oh_n_e[0])      m_bit = ln_ex0_mask_q[b];
        else if (!ex0_zvbb_sew_oh_n_e[1]) m_bit = ln_ex0_mask_q[b >> 1];
        else if (!ex0_zvbb_sew_oh_n_e[2]) m_bit = ln_ex0_mask_q[b >> 2];
        else                              m_bit = ln_ex0_mask_q[b >> 3];
        m_sel_vs1            = (!ex0_mask_en_e) || m_bit;
        ln_merge_c[b*8 +: 8] = m_sel_vs1 ? ln_ex0_vs1_q[b*8 +: 8] : ln_ex0_vs2_q[b*8 +: 8];
      end

      ln_fp_sign_c = ln_ex0_vs2_q;
      if (ex0_fp_fmt_e == FP_FMT_D) begin
        for (int e = 0; e < 2; e++)
          ln_fp_sign_c[e*64 + 63] = (ex0_op_e == VFOP_ABS) ? 1'b0 : ~ln_ex0_vs2_q[e*64 + 63];
      end else if (ex0_fp_fmt_e == FP_FMT_S) begin
        for (int e = 0; e < 4; e++)
          ln_fp_sign_c[e*32 + 31] = (ex0_op_e == VFOP_ABS) ? 1'b0 : ~ln_ex0_vs2_q[e*32 + 31];
      end else begin
        for (int e = 0; e < 8; e++)
          ln_fp_sign_c[e*16 + 15] = (ex0_op_e == VFOP_ABS) ? 1'b0 : ~ln_ex0_vs2_q[e*16 + 15];
      end

      unique case (ex0_res_sel_e)
        3'd1:    ln_ex1_data_c = ln_logic_c;
        3'd2:    ln_ex1_data_c = ln_shf_p1_c.mid;
        3'd3:    ln_ex1_data_c = ln_zvbb_c;
        3'd4:    ln_ex1_data_c = {110'd0, ln_swsh16_c};
        3'd5:    ln_ex1_data_c = ln_merge_c;
        3'd6:    ln_ex1_data_c = ln_fp_sign_c;
        default: ln_ex1_data_c = ln_alu_or_mm_c;
      endcase
      ln_ex1_aux_c = (ex0_res_sel_e == 3'd2)
                     ? {ln_shf_p1_c.fill_b, ln_shf_p1_c.sh_lo}
                     : {ln_alu_p1_c.b_sb_msb, ln_alu_p1_c.b_sa_msb, ln_alu_p1_c.b_zero, ln_alu_p1_c.b_carry};
    end

    // Shared 4x Unified 48-Bit Pure Carry-Save Radix-4 Booth 25x25 Stage-A Array (380 FFs/lane!)
    // + ONE Lane-Level `madd` Operand Mux (`FO <= 16` via 8x 16b slices -> deletes 384 MUX2s/lane!)
    // + Flat Pre-Decoded Halfword Extractors (`FO <= 16`, deletes 5 duplicate mode muxes/mul -> -3.8 kGE/lane!)
    // + Compact 8-bit triangle CSA `mul32_hi8_sum` for TRUE II=1.00 INT32 MUL/MACC!
    logic [23:0]  fp32_f1_ma_w [4], fp32_f1_mb_w [4];
    logic [7:0]   ln_mul32_hi8_c [4];
    logic [127:0] ln_mul_ak_src_c;

    always_comb begin : ln_mul_s1_prep
      for (int h = 0; h < 8; h++) begin
        logic mh;
        mh = ln_ex0_mul_madd_h_q[h] ^ (h[0] ? (!LN_INV) : LN_INV);
        ln_mul_ak_src_c[h*16 +: 16] = mh ? ln_vd_pipe_q[0][h*16 +: 16] : ln_ex0_vs2_q[h*16 +: 16];
      end

      for (int k = 0; k < 4; k++) begin
        logic [2:0]  ha_lo, ha_hi, hb_lo, hb_hi, sa_k, sb_k;
        logic [15:0] ha16, hb16;
        logic [16:0] a17, b17;
        logic        s8a, sexa, m32a, s8b, sexb, m32b, sa_bit, sb_bit;
        logic [24:0] im_a, im_b, ma_v, mb_v;
        csa48_t      p_csa;

        ha_lo = ln_ex0_mha_lo_e[k]; ha_hi = ln_ex0_mha_hi_e[k];
        hb_lo = ln_ex0_mhb_lo_e[k]; hb_hi = ln_ex0_mhb_hi_e[k];
        sa_k  = ln_ex0_msa_e[k];    sb_k  = ln_ex0_msb_e[k];
        s8a   = sa_k[2]; sexa = sa_k[1]; m32a = !s8a && sa_k[0];
        s8b   = sb_k[2]; sexb = sb_k[1]; m32b = !s8b && sb_k[0];

        // Exact per-multiplier halfword subset muxes (3:1..7:1 instead of 8:1 -> -1.2 kGE/lane & FO <= 16!)
        if (k == 0) begin
          unique case (ha_lo)
            3'd0:    ha16[7:0] = ln_mul_ak_src_c[  0 +: 8];
            3'd1:    ha16[7:0] = ln_mul_ak_src_c[ 16 +: 8];
            3'd2:    ha16[7:0] = ln_mul_ak_src_c[ 32 +: 8];
            3'd3:    ha16[7:0] = ln_mul_ak_src_c[ 48 +: 8];
            3'd4:    ha16[7:0] = ln_mul_ak_src_c[ 64 +: 8];
            default: ha16[7:0] = ln_mul_ak_src_c[ 96 +: 8];
          endcase
          unique case (ha_hi)
            3'd0:    ha16[15:8] = ln_mul_ak_src_c[  8 +: 8];
            3'd1:    ha16[15:8] = ln_mul_ak_src_c[ 24 +: 8];
            3'd2:    ha16[15:8] = ln_mul_ak_src_c[ 40 +: 8];
            3'd3:    ha16[15:8] = ln_mul_ak_src_c[ 56 +: 8];
            default: ha16[15:8] = ln_mul_ak_src_c[ 72 +: 8];
          endcase
          unique case (hb_lo)
            3'd0:    hb16[7:0] = ln_ex0_vs1_q[  0 +: 8];
            3'd1:    hb16[7:0] = ln_ex0_vs1_q[ 16 +: 8];
            3'd2:    hb16[7:0] = ln_ex0_vs1_q[ 32 +: 8];
            3'd3:    hb16[7:0] = ln_ex0_vs1_q[ 48 +: 8];
            3'd4:    hb16[7:0] = ln_ex0_vs1_q[ 64 +: 8];
            default: hb16[7:0] = ln_ex0_vs1_q[ 96 +: 8];
          endcase
          unique case (hb_hi)
            3'd0:    hb16[15:8] = ln_ex0_vs1_q[  8 +: 8];
            3'd1:    hb16[15:8] = ln_ex0_vs1_q[ 24 +: 8];
            3'd2:    hb16[15:8] = ln_ex0_vs1_q[ 40 +: 8];
            3'd3:    hb16[15:8] = ln_ex0_vs1_q[ 56 +: 8];
            default: hb16[15:8] = ln_ex0_vs1_q[ 72 +: 8];
          endcase
        end else if (k == 1) begin
          unique case (ha_lo)
            3'd1:    ha16[7:0] = ln_mul_ak_src_c[ 16 +: 8];
            3'd2:    ha16[7:0] = ln_mul_ak_src_c[ 32 +: 8];
            3'd3:    ha16[7:0] = ln_mul_ak_src_c[ 48 +: 8];
            default: ha16[7:0] = ln_mul_ak_src_c[ 80 +: 8];
          endcase
          unique case (ha_hi)
            3'd0:    ha16[15:8] = ln_mul_ak_src_c[  8 +: 8];
            3'd1:    ha16[15:8] = ln_mul_ak_src_c[ 24 +: 8];
            3'd2:    ha16[15:8] = ln_mul_ak_src_c[ 40 +: 8];
            3'd3:    ha16[15:8] = ln_mul_ak_src_c[ 56 +: 8];
            3'd4:    ha16[15:8] = ln_mul_ak_src_c[ 72 +: 8];
            3'd5:    ha16[15:8] = ln_mul_ak_src_c[ 88 +: 8];
            default: ha16[15:8] = ln_mul_ak_src_c[104 +: 8];
          endcase
          unique case (hb_lo)
            3'd1:    hb16[7:0] = ln_ex0_vs1_q[ 16 +: 8];
            3'd2:    hb16[7:0] = ln_ex0_vs1_q[ 32 +: 8];
            3'd3:    hb16[7:0] = ln_ex0_vs1_q[ 48 +: 8];
            default: hb16[7:0] = ln_ex0_vs1_q[ 80 +: 8];
          endcase
          unique case (hb_hi)
            3'd0:    hb16[15:8] = ln_ex0_vs1_q[  8 +: 8];
            3'd1:    hb16[15:8] = ln_ex0_vs1_q[ 24 +: 8];
            3'd2:    hb16[15:8] = ln_ex0_vs1_q[ 40 +: 8];
            3'd3:    hb16[15:8] = ln_ex0_vs1_q[ 56 +: 8];
            3'd4:    hb16[15:8] = ln_ex0_vs1_q[ 72 +: 8];
            3'd5:    hb16[15:8] = ln_ex0_vs1_q[ 88 +: 8];
            default: hb16[15:8] = ln_ex0_vs1_q[104 +: 8];
          endcase
        end else if (k == 2) begin
          unique case (ha_lo)
            3'd1:    ha16[7:0] = ln_mul_ak_src_c[ 16 +: 8];
            3'd2:    ha16[7:0] = ln_mul_ak_src_c[ 32 +: 8];
            3'd3:    ha16[7:0] = ln_mul_ak_src_c[ 48 +: 8];
            3'd4:    ha16[7:0] = ln_mul_ak_src_c[ 64 +: 8];
            3'd5:    ha16[7:0] = ln_mul_ak_src_c[ 80 +: 8];
            3'd6:    ha16[7:0] = ln_mul_ak_src_c[ 96 +: 8];
            default: ha16[7:0] = ln_mul_ak_src_c[112 +: 8];
          endcase
          unique case (ha_hi)
            3'd2:    ha16[15:8] = ln_mul_ak_src_c[ 40 +: 8];
            3'd4:    ha16[15:8] = ln_mul_ak_src_c[ 72 +: 8];
            3'd5:    ha16[15:8] = ln_mul_ak_src_c[ 88 +: 8];
            3'd6:    ha16[15:8] = ln_mul_ak_src_c[104 +: 8];
            default: ha16[15:8] = ln_mul_ak_src_c[120 +: 8];
          endcase
          unique case (hb_lo)
            3'd1:    hb16[7:0] = ln_ex0_vs1_q[ 16 +: 8];
            3'd2:    hb16[7:0] = ln_ex0_vs1_q[ 32 +: 8];
            3'd3:    hb16[7:0] = ln_ex0_vs1_q[ 48 +: 8];
            3'd4:    hb16[7:0] = ln_ex0_vs1_q[ 64 +: 8];
            3'd5:    hb16[7:0] = ln_ex0_vs1_q[ 80 +: 8];
            3'd6:    hb16[7:0] = ln_ex0_vs1_q[ 96 +: 8];
            default: hb16[7:0] = ln_ex0_vs1_q[112 +: 8];
          endcase
          unique case (hb_hi)
            3'd2:    hb16[15:8] = ln_ex0_vs1_q[ 40 +: 8];
            3'd4:    hb16[15:8] = ln_ex0_vs1_q[ 72 +: 8];
            3'd5:    hb16[15:8] = ln_ex0_vs1_q[ 88 +: 8];
            3'd6:    hb16[15:8] = ln_ex0_vs1_q[104 +: 8];
            default: hb16[15:8] = ln_ex0_vs1_q[120 +: 8];
          endcase
        end else begin
          unique case (ha_lo)
            3'd3:    ha16[7:0] = ln_mul_ak_src_c[ 48 +: 8];
            3'd6:    ha16[7:0] = ln_mul_ak_src_c[ 96 +: 8];
            default: ha16[7:0] = ln_mul_ak_src_c[112 +: 8];
          endcase
          unique case (ha_hi)
            3'd1:    ha16[15:8] = ln_mul_ak_src_c[ 24 +: 8];
            3'd3:    ha16[15:8] = ln_mul_ak_src_c[ 56 +: 8];
            3'd5:    ha16[15:8] = ln_mul_ak_src_c[ 88 +: 8];
            3'd6:    ha16[15:8] = ln_mul_ak_src_c[104 +: 8];
            default: ha16[15:8] = ln_mul_ak_src_c[120 +: 8];
          endcase
          unique case (hb_lo)
            3'd3:    hb16[7:0] = ln_ex0_vs1_q[ 48 +: 8];
            3'd6:    hb16[7:0] = ln_ex0_vs1_q[ 96 +: 8];
            default: hb16[7:0] = ln_ex0_vs1_q[112 +: 8];
          endcase
          unique case (hb_hi)
            3'd1:    hb16[15:8] = ln_ex0_vs1_q[ 24 +: 8];
            3'd3:    hb16[15:8] = ln_ex0_vs1_q[ 56 +: 8];
            3'd5:    hb16[15:8] = ln_ex0_vs1_q[ 88 +: 8];
            3'd6:    hb16[15:8] = ln_ex0_vs1_q[104 +: 8];
            default: hb16[15:8] = ln_ex0_vs1_q[120 +: 8];
          endcase
        end

        a17[7:0]  = (s8a && sa_k[0]) ? ha16[15:8] : ha16[7:0];
        sa_bit    = s8a ? (sexa & a17[7]) : (sexa & ha16[15]);
        a17[15:8] = s8a ? {8{sa_bit}} : ha16[15:8];
        a17[16]   = sa_bit;

        b17[7:0]  = (s8b && sb_k[0]) ? hb16[15:8] : hb16[7:0];
        sb_bit    = s8b ? (sexb & b17[7]) : (sexb & hb16[15]);
        b17[15:8] = s8b ? {8{sb_bit}} : hb16[15:8];
        b17[16]   = sb_bit;

        // `m32_lo` already has `ha = hb = 2*k` -> `a17/b17[15:0]` equals low 16b directly (only mux [24:16] = 9 bits!)
        im_a = {(m32a ? {1'b0, ln_mul_ak_src_c[k*32 + 16 +: 8]} : {9{a17[16]}}), a17[15:0]};
        im_b = {(m32b ? {1'b0, ln_ex0_vs1_q[k*32 + 16 +: 8]}    : {9{b17[16]}}), b17[15:0]};

        ma_v = ln_fp_sela_e[k] ? {1'b0, fp32_f1_ma_w[k]} : im_a;
        mb_v = ln_fp_selb_e[k] ? {1'b0, fp32_f1_mb_w[k]} : im_b;

        p_csa = mul25_r4_csa48(ma_v, mb_v);
        ex1_comb_s_c[ln][k] = p_csa.s;
        ex1_comb_c_c[ln][k] = p_csa.c[47:1];

        ln_mul32_hi8_c[k] = mul32_hi8_sum(ln_mul_ak_src_c[k*32 + 24 +: 8], ln_ex0_vs1_q[k*32 +: 8],
                                          ln_mul_ak_src_c[k*32 +: 8],      ln_ex0_vs1_q[k*32 + 24 +: 8]);
      end
    end

    // ------------------------------------------------------------------ 5d. EX2: ALU P2 || Shift P2 || ONE Shared 4x Stage-B 1-CSA + 4-Blk CPA (FP32 F3 + INT EX2!)
    //   - ECE 551/552 Teaching Note (Bottleneck -> Fix -> Stage Contract):
    //     1. Bottleneck (V8/V9): Split lo/hi Booth needed 12b CSA + 12b CPA + 3x 36b CSA + 36b CPA
    //        (27 levels, 1.81 ns N45); behavioral 25x12+25x13 bloated Stage A by +7.1 kGE/lane.
    //     2. Fix: Unified 48b Booth CSA in Stage A collapses Stage B to ONE `csa3_48` + ONE 4-block
    //        (12+12+12+12) carry-select `add48_4blk` (17 gates total = ~1.05 ns N45 / ~4.4 ns Sky130HD!).
    //     3. Contract: `ln_mul_p48_c[k]` serves FP32 F3 (`acc36=0 -> 48b exact`) and INT EX2 (`acc36 -> 36b exact`);
    //        `acc_en_k` is guaranteed 0 during FP32 F3 by mutual exclusion of INT and FP32 pipes.
    seg_alu_res_t ln_alu_p2_c;
    logic [127:0] ln_shf_p2_c;
    logic [47:0]  ln_mul_p48_c [4];
    logic [127:0] ln_ex2_pre_merge_c;
    logic [167:0] ln_mul_acc_next_c;
    logic [15:0]  ln_ex2_mask_next_c;
    logic [15:0]  ln_ex2_pre_c, ln_ex2_tl_c;

    assign ln_alu_p2_c = exec_seg_alu_p2(
        ln_ex1_data_q, ln_ex1_aux_q[15:0], ln_ex1_aux_q[31:16],
        ln_ex1_aux_q[47:32], ln_ex1_aux_q[63:48],
        ln_ex1_op_q,
        (ln_ex1_sew_alu0_q ^ {2{LN_INV}}),
        (ln_ex1_sew_alu1_q ^ {2{!LN_INV}}),
        ln_ex1_vxrm_q, ln_ex1_is_wasm_q ^ LN_INV
    );
    assign ln_shf_p2_c = exec_seg_shift_p2(
        ln_ex1_data_q, ln_ex1_aux_q[47:0], ln_ex1_aux_q[63:48],
        (ln_ex1_sew_shf0_q ^ {2{LN_INV}}),
        (ln_ex1_sew_shf1_q ^ {2{!LN_INV}}),
        ln_ex1_shf_is_left_q ^ LN_INV, ln_ex1_shf_is_rot_q ^ LN_INV
    );

    always_comb begin : ln_ex2_comb
      logic [127:0]             mul_res_v, swsh_res_v, non_mul_v;
      logic [VL_W-1:0]          ebase_v;
      logic signed [DIFF_W-1:0] pre_diff_v, vl_diff_v;
      logic [4:0]               pre_cnt_v, vl_rem_v;
      logic [1:0]        bt0, sew0;
      logic              is_dot0, is_mul_hi0;

      // ONE Shared 4x 48-bit Stage-B Recombiner (1-lvl csa3_48 + 4-blk add48_4blk -> 17 gates total!)
      for (int k = 0; k < 4; k++) begin
        logic        acc_en_k, is_dot_k, is_hi_k;
        logic [3:0]  bt_k;
        logic [1:0]  sew_k;
        logic [35:0] acc36_k;
        csa48_t      p0;

        bt_k     = ln_ex1_mbeat_e[k];
        sew_k    = ln_ex1_msew_e[k];
        acc_en_k = ln_ex1_mctrl_e[k][2];
        is_dot_k = ln_ex1_mctrl_e[k][1];
        is_hi_k  = ln_ex1_mhi_acc_e[k];

        acc36_k = 36'd0;
        if (acc_en_k) begin
          if (is_dot_k) begin
            acc36_k = (bt_k != 4'd0) ? {4'd0, ln_mul_acc_q[k*32 +: 32]} : 36'd0;
          end else if (sew_k == 2'd2) begin
            if (!is_hi_k) begin
              acc36_k = {4'd0, ln_ex1_mul32_hi8_q[k], 24'd0};
            end else begin
              unique case (bt_k[1:0])
                2'd0:    acc36_k = 36'd0;
                2'd1,
                2'd2:    acc36_k = {1'b0, ln_mul_acc_q[k*35 +: 35]};
                default: acc36_k = {{17{ln_mul_acc_q[k*35 + 18]}}, ln_mul_acc_q[k*35 +: 19]};
              endcase
            end
          end else if ((sew_k == 2'd3) && (k[0] == 1'b0)) begin
            acc36_k = (bt_k == 4'd0) ? 36'd0 : ln_mul_acc_q[(k >> 1)*84 +: 36];
          end
        end

        p0              = csa3_48(ex1_pp_s_q[ln][k], {ex1_pp_c_q[ln][k], 1'b0}, {12'd0, acc36_k});
        ln_mul_p48_c[k] = add48_4blk(p0.s, p0.c);
      end

      // Dedicated lane EX1 mul controls (decouples mul_res_v/ln_mul_acc from k=0 mk_x1_ctrl_q -> FO 245->20!)
      bt0        = ln_ex1_mul_beat_q[1:0];
      sew0       = ln_ex1_mul_sew_q ^ {2{LN_INV}};
      is_dot0    = ln_ex1_mul_dot_q ^ LN_INV;
      is_mul_hi0 = ln_ex1_mul_hi_q  ^ LN_INV;

      mul_res_v         = 128'd0;
      swsh_res_v        = 128'd0;
      // Zero self-feedback default: per-slice pre-registered `ln_mul_acc_we_q[14:0]` guarantees
      // Yosys `opt_dff` NEVER extracts a combinational `a2111oi_0` DE enable (-5.0 ns Sky130HD, -168 MUX2s!)
      ln_mul_acc_next_c = 168'd0;

      if (ln_ex1_is_swsh_acc_q ^ LN_INV) begin
        logic [15:0] sw16, base16, mrg16;
        logic [1:0]  sel_hi_m;
        sw16     = ln_ex1_data_q[15:0];
        sel_hi_m = ln_ex1_data_q[17:16];
        if (!(ln_ex1_is_shuffle_q ^ LN_INV)) begin
          unique case (ln_ex1_mul_beat_q[2:0])
            3'd0: ln_mul_acc_next_c[ 15:  0] = sw16;
            3'd1: ln_mul_acc_next_c[ 31: 16] = sw16;
            3'd2: ln_mul_acc_next_c[ 47: 32] = sw16;
            3'd3: ln_mul_acc_next_c[ 63: 48] = sw16;
            3'd4: ln_mul_acc_next_c[ 79: 64] = sw16;
            3'd5: ln_mul_acc_next_c[ 95: 80] = sw16;
            3'd6: ln_mul_acc_next_c[111: 96] = sw16;
            3'd7: swsh_res_v                 = {sw16, ln_mul_acc_q[111:0]};
          endcase
        end else begin
          unique case (ln_ex1_mul_beat_q[3:1])
            3'd0: base16 = ln_mul_acc_q[ 15:  0];
            3'd1: base16 = ln_mul_acc_q[ 31: 16];
            3'd2: base16 = ln_mul_acc_q[ 47: 32];
            3'd3: base16 = ln_mul_acc_q[ 63: 48];
            3'd4: base16 = ln_mul_acc_q[ 79: 64];
            3'd5: base16 = ln_mul_acc_q[ 95: 80];
            3'd6: base16 = ln_mul_acc_q[111: 96];
            3'd7: base16 = ln_mul_acc_q[127:112];
          endcase
          for (int i = 0; i < 2; i++) begin
            mrg16[i*8 +: 8] = sel_hi_m[i] ? sw16[i*8 +: 8] : base16[i*8 +: 8];
          end
          unique case (ln_ex1_mul_beat_q)
            4'd0:  ln_mul_acc_next_c[ 15:  0] = sw16;
            4'd1:  ln_mul_acc_next_c[ 15:  0] = mrg16;
            4'd2:  ln_mul_acc_next_c[ 31: 16] = sw16;
            4'd3:  ln_mul_acc_next_c[ 31: 16] = mrg16;
            4'd4:  ln_mul_acc_next_c[ 47: 32] = sw16;
            4'd5:  ln_mul_acc_next_c[ 47: 32] = mrg16;
            4'd6:  ln_mul_acc_next_c[ 63: 48] = sw16;
            4'd7:  ln_mul_acc_next_c[ 63: 48] = mrg16;
            4'd8:  ln_mul_acc_next_c[ 79: 64] = sw16;
            4'd9:  ln_mul_acc_next_c[ 79: 64] = mrg16;
            4'd10: ln_mul_acc_next_c[ 95: 80] = sw16;
            4'd11: ln_mul_acc_next_c[ 95: 80] = mrg16;
            4'd12: ln_mul_acc_next_c[111: 96] = sw16;
            4'd13: ln_mul_acc_next_c[111: 96] = mrg16;
            4'd14: ln_mul_acc_next_c[127:112] = sw16;
            4'd15: swsh_res_v                 = {mrg16, ln_mul_acc_q[111:0]};
          endcase
        end
      end else if (is_dot0) begin
        for (int k = 0; k < 4; k++) begin
          ln_mul_acc_next_c[k*32 +: 32] = ln_mul_p48_c[k][31:0];
          mul_res_v[k*32 +: 32]         = ln_mul_p48_c[k][31:0];
        end
      end else unique case (sew0)
        2'd0: begin // SEW=8: 4 beats of 4 bytes
          logic [31:0] grp_r;
          grp_r = 32'd0;
          for (int k = 0; k < 4; k++) begin
            grp_r[k*8 +: 8] = ln_ex1_mctrl_e[k][0] ? ln_mul_p48_c[k][15:8] : ln_mul_p48_c[k][7:0];
          end
          unique case (bt0[1:0])
            2'd0: ln_mul_acc_next_c[31:0]  = grp_r;
            2'd1: ln_mul_acc_next_c[63:32] = grp_r;
            2'd2: ln_mul_acc_next_c[95:64] = grp_r;
            2'd3: mul_res_v                = {grp_r, ln_mul_acc_q[95:0]};
          endcase
        end
        2'd1: begin // SEW=16: 2 beats of 4 halfwords
          logic [63:0] grp_r;
          grp_r = 64'd0;
          for (int k = 0; k < 4; k++) begin
            grp_r[k*16 +: 16] = ln_ex1_mctrl_e[k][0] ? ln_mul_p48_c[k][31:16] : ln_mul_p48_c[k][15:0];
          end
          ln_mul_acc_next_c[63:0] = grp_r;
          mul_res_v               = {grp_r, ln_mul_acc_q[63:0]};
        end
        2'd2: begin // SEW=32: 1-beat II=1.00 (lo/MAC) / 4-beat (hi)
          for (int k = 0; k < 4; k++) begin
            if (!is_mul_hi0) begin
              mul_res_v[k*32 +: 32] = ln_mul_p48_c[k][31:0];
            end else begin
              unique case (bt0[1:0])
                2'd0:    ln_mul_acc_next_c[k*35 +: 35] = {19'd0, ln_mul_p48_c[k][31:16]};
                2'd1:    ln_mul_acc_next_c[k*35 +: 35] = ln_mul_p48_c[k][34:0];
                2'd2:    ln_mul_acc_next_c[k*35 +: 35] = {16'd0, ln_mul_p48_c[k][34:16]};
                default: mul_res_v[k*32 +: 32]         = ln_mul_p48_c[k][31:0];
              endcase
            end
          end
        end
        default: begin // SEW=64: 1-mul/elem diagonal (10 beats lo/MAC, 16 beats hi; k=0,2 ONLY!)
          for (int e = 0; e < 2; e++) begin
            logic [35:0] s36, sh16;
            logic [15:0] p16;
            logic [3:0]  bt_e;
            bt_e = ln_ex1_mbeat_e[2*e];
            s36  = ln_mul_p48_c[2*e][35:0];
            p16  = s36[15:0];
            sh16 = {{16{s36[35]}}, s36[35:16]};
            unique case (bt_e)
              4'd0: begin
                ln_mul_acc_next_c[e*84      +: 36] = sh16;
                ln_mul_acc_next_c[e*84 + 36 +: 16] = p16;
              end
              4'd2: begin
                ln_mul_acc_next_c[e*84      +: 36] = sh16;
                ln_mul_acc_next_c[e*84 + 52 +: 16] = p16;
              end
              4'd5: begin
                ln_mul_acc_next_c[e*84      +: 36] = sh16;
                ln_mul_acc_next_c[e*84 + 68 +: 16] = p16;
              end
              4'd9: begin // Final beat for VOP_MUL / MACC / NMSAC / MADD / NMSUB; carries into d=4 for MULH!
                ln_mul_acc_next_c[e*84      +: 36] = sh16;
                mul_res_v[e*64 +: 64]              = {p16, ln_mul_acc_q[e*84 + 36 +: 48]};
              end
              4'd12: begin
                ln_mul_acc_next_c[e*84      +: 36] = sh16;
                ln_mul_acc_next_c[e*84 + 36 +: 16] = p16;
              end
              4'd14: begin
                ln_mul_acc_next_c[e*84      +: 36] = sh16;
                ln_mul_acc_next_c[e*84 + 52 +: 16] = p16;
              end
              4'd15: begin // Final beat for MULH / MULHU / MULHSU!
                mul_res_v[e*64 +: 64]              = {s36[31:0], ln_mul_acc_q[e*84 + 36 +: 32]};
              end
              default: begin // Accumulate within diagonal (beats 1,3,4,6,7,8,10,11,13)
                ln_mul_acc_next_c[e*84      +: 36] = s36;
              end
            endcase
          end
        end
      endcase

      if (ln_ex1_res_sel_q == 3'd0)      non_mul_v = ln_alu_p2_c.data;
      else if (ln_ex1_res_sel_q == 3'd2) non_mul_v = ln_shf_p2_c;
      else                               non_mul_v = ln_ex1_data_q;

      ex2_comb_alu_sat_v[ln] = (!(ln_ex1_is_fp_q ^ LN_INV) && !(ln_ex1_is_mul_q ^ LN_INV) && (ln_ex1_res_sel_q == 3'd0))
                               ? ln_alu_p2_c.sat : 1'b0;
      ln_ex2_pre_merge_c     = (ln_ex1_is_mul_q  ^ LN_INV) ? mul_res_v  :
                               (ln_ex1_is_swsh_q ^ LN_INV) ? swsh_res_v : non_mul_v;
      ln_ex2_mask_next_c     = ln_alu_p2_c.mask;

      unique case (ex1_sew_q)
        2'd0: ebase_v = {1'b0, ex1_elem_base_q} + VL_W'(LANE_ELEM_OFF_8);
        2'd1: ebase_v = {1'b0, ex1_elem_base_q} + VL_W'(LANE_ELEM_OFF_16);
        2'd2: ebase_v = {1'b0, ex1_elem_base_q} + VL_W'(LANE_ELEM_OFF_32);
        2'd3: ebase_v = {1'b0, ex1_elem_base_q} + VL_W'(LANE_ELEM_OFF_64);
      endcase
      // Pre-compute EX3 vstart/vl boundary predicates via 2 subtractors + 5b thermometer decode (-1.5 kGE/lane!)
      pre_diff_v = $signed({2'b00, ex1_vstart_q}) - $signed({1'b0, ebase_v});
      vl_diff_v  = $signed({1'b0,  ex1_vl_q})     - $signed({1'b0, ebase_v});
      pre_cnt_v  = pre_diff_v[DIFF_W-1] ? 5'd0 : ((|pre_diff_v[DIFF_W-2:4]) ? 5'd16 : {1'b0, pre_diff_v[3:0]});
      vl_rem_v   = vl_diff_v[DIFF_W-1]  ? 5'd0 : ((|vl_diff_v[DIFF_W-2:4])  ? 5'd16 : {1'b0, vl_diff_v[3:0]});
      for (int e = 0; e < 16; e++) begin
        ln_ex2_pre_c[e] = (5'(e) < pre_cnt_v);
        ln_ex2_tl_c[e]  = (5'(e) >= vl_rem_v);
      end
    end

    // ------------------------------------------------------------------ 5e. EX3: Segmented MAC Adder + Zero-Comparator Mask/Tail Merge -> FIFO/Bypass
    always_comb begin : ln_ex3_mask_tail
      logic [127:0] mac_sum, out_d;
      logic [15:0]  out_m, e_moff_d, e_moff_c;
      logic [4:0]   n_elems;
      logic         m_en_d, pre_b, tl_b, moff_b;

      logic         ex2_vta_e, ex2_vma_e, ex2_mask_en_e, ex2_merge_e, ex2_cmp_e, ex2_bm_e, ex2_wasm_e;
      ex2_vta_e     = ln_ex2_vta_q         ^ LN_INV;
      ex2_vma_e     = ln_ex2_vma_q         ^ LN_INV;
      ex2_mask_en_e = ln_ex2_mask_en_q     ^ LN_INV;
      ex2_merge_e   = ln_ex2_op_is_merge_q ^ LN_INV;
      ex2_cmp_e     = ln_ex2_is_cmp_q      ^ LN_INV;
      ex2_bm_e      = ln_ex2_is_bitmask_q  ^ LN_INV;
      ex2_wasm_e    = ln_ex2_is_wasm_q     ^ LN_INV;
      pre_b  = 1'b0;
      tl_b   = 1'b0;
      moff_b = 1'b0;
      unique case (ln_ex2_sew_q)
        2'd0: n_elems = 5'd16;
        2'd1: n_elems = 5'd8;
        2'd2: n_elems = 5'd4;
        2'd3: n_elems = 5'd2;
      endcase
      m_en_d = ex2_mask_en_e && !ex2_merge_e;
      for (int e = 0; e < 16; e++) begin
        e_moff_d[e] = m_en_d && !ln_ex2_mask_q[e];
        e_moff_c[e] = ex2_mask_en_e && !ln_ex2_mask_q[e];
      end

      out_m = ln_vd_pipe_q[2][15:0];
      for (int e = 0; e < 16; e++) begin
        if (5'(e) < n_elems) begin
          if (ln_ex2_pre_q[e])     out_m[e] = ln_vd_pipe_q[2][e];
          else if (ln_ex2_tl_q[e]) out_m[e] = ex2_vta_e ? 1'b1 : ln_vd_pipe_q[2][e];
          else if (e_moff_c[e])    out_m[e] = ex2_vma_e ? 1'b1 : ln_vd_pipe_q[2][e];
          else                     out_m[e] = ln_ex2_alu_mask_q[e];
        end
      end

      begin
        logic [127:0] mac_addend_v;
        mac_addend_v[63:0]   = (ln_ex2_is_madd_h_q[0] ^ LN_INV)    ? sh_hold_vs2_q[ln*128      +: 64] : ln_vd_pipe_q[2][63:0];
        mac_addend_v[127:64] = (ln_ex2_is_madd_h_q[1] ^ (!LN_INV)) ? sh_hold_vs2_q[ln*128 + 64 +: 64] : ln_vd_pipe_q[2][127:64];
        mac_sum       = exec_seg_mac128(
            mac_addend_v, ln_ex2_data_q,
            (ln_ex2_mac_sub_h_q ^ {(!LN_INV), LN_INV}),
            (ln_ex2_mac_lnk_h0_q ^ {3{LN_INV}}),
            (ln_ex2_mac_lnk_h1_q ^ {3{!LN_INV}})
        );
      end
      out_d[63:0]   = (ln_ex2_is_mac_h_q[0] ^ LN_INV)    ? mac_sum[63:0]   : ln_ex2_data_q[63:0];
      out_d[127:64] = (ln_ex2_is_mac_h_q[1] ^ (!LN_INV)) ? mac_sum[127:64] : ln_ex2_data_q[127:64];

      if (!ex2_wasm_e && !ex2_bm_e) begin
        for (int b = 0; b < 16; b++) begin
          unique case (ln_ex2_sew_q)
            2'd0: begin pre_b = ln_ex2_pre_q[b];      tl_b = ln_ex2_tl_q[b];      moff_b = e_moff_d[b];      end
            2'd1: begin pre_b = ln_ex2_pre_q[b >> 1]; tl_b = ln_ex2_tl_q[b >> 1]; moff_b = e_moff_d[b >> 1]; end
            2'd2: begin pre_b = ln_ex2_pre_q[b >> 2]; tl_b = ln_ex2_tl_q[b >> 2]; moff_b = e_moff_d[b >> 2]; end
            2'd3: begin pre_b = ln_ex2_pre_q[b >> 3]; tl_b = ln_ex2_tl_q[b >> 3]; moff_b = e_moff_d[b >> 3]; end
          endcase
          if (pre_b)       out_d[b*8 +: 8] = ln_vd_pipe_q[2][b*8 +: 8];
          else if (tl_b)   out_d[b*8 +: 8] = ex2_vta_e ? 8'hFF : ln_vd_pipe_q[2][b*8 +: 8];
          else if (moff_b) out_d[b*8 +: 8] = ex2_vma_e ? 8'hFF : ln_vd_pipe_q[2][b*8 +: 8];
        end
      end

      ex3_final_data_c[ln*128 +: 128] = (ex2_cmp_e && !ex2_wasm_e)
                                        ? {112'd0, out_m} : out_d;
    end

    // Pre-registered 15-slice zero-feedback 168b accumulator write-enables (EVERY slice FO <= 16!):
    //   - ECE 551/552 Timing Closure (V14): V13 self-feedback `ln_mul_acc_next_c = ln_mul_acc_q` let
    //     Yosys `opt_dff` extract a 5-input `a2111oi_0` (5.052 ns!) onto `ln_mul_acc_q/DE`. Pre-computing
    //     the exact per-slice beat write-enables 1 cycle early in EX0 (`ln_ctrl_ff`) with `ln_mul_acc_next_c = '0`
    //     makes every `ln_mul_acc_q` FF a direct 1-FF->DE wire (FO <= 16, ZERO a2111oi_0, ZERO clkdlybuf!).
    (* keep *) logic [17:0] ln_mul_acc_we_q;

    // ------------------------------------------------------------------ 5f. Per-Lane Resettable Unmergeable Controls + Bulk Datapath FFs
    // Lane-shared per-stage FP32 control (F0..F5; F6 holds registered packed bits/flags!)
    logic [1:0] ln_fp_fmt_q    [6];
    logic [2:0] ln_fp_rm_q     [6];
    logic       ln_fp_is_fma_q [5];

    logic [31:0] fp32_f6_bits_q  [4];
    logic [4:0]  fp32_f6_flags_q [4];

    // Strictly unique enables across all word-sliced EX0 ALU/rev8, 4x EX1 SEW, EX1 mul-acc, & EX2 MAC controls!
    // (Prevents Yosys opt_merge from EVER collapsing slices/halves/lanes -> Q-fanout <= 56 everywhere!)
    logic ln_en_x0_w0_c, ln_en_x0_w1_c, ln_en_x0_w2_c, ln_en_x0_w3_c, ln_en_x0_z_c;
    logic ln_en_x0_rb0_c, ln_en_x0_rb1_c, ln_en_x0_rb2_c, ln_en_x0_rb3_c;
    logic ln_en_x1_alu0_c, ln_en_x1_alu1_c, ln_en_x1_shf0_c, ln_en_x1_shf1_c, ln_en_x1_mul_c;
    logic ln_en_x2_h0_c, ln_en_x2_h1_c;
    if (ln == 0) begin : g_ln_en0
      assign ln_en_x0_w0_c   = int_iss_fire_c || ex0_valid_q || fp32_v_q[5];
      assign ln_en_x0_w1_c   = int_iss_fire_c || ex0_valid_q || fp32_v_q[4];
      assign ln_en_x0_w2_c   = int_iss_fire_c || ex0_valid_q || aux_busy_c;
      assign ln_en_x0_w3_c   = int_iss_fire_c || ex0_valid_q || mul_hold_q;
      assign ln_en_x0_z_c    = int_iss_fire_c || ex0_valid_q || rf_valid_q;
      assign ln_en_x0_rb0_c  = int_iss_fire_c || ex0_valid_q || ex1_valid_q;
      assign ln_en_x0_rb1_c  = int_iss_fire_c || ex0_valid_q || ex2_valid_q;
      assign ln_en_x0_rb2_c  = int_iss_fire_c || ex0_valid_q || fp32_v_q[0];
      assign ln_en_x0_rb3_c  = int_iss_fire_c || ex0_valid_q || fp32_v_q[1];
      assign ln_en_x1_alu0_c = ex0_valid_q    || ex1_valid_q || fp32_v_q[6];
      assign ln_en_x1_alu1_c = ex0_valid_q    || ex1_valid_q || fp32_v_q[5];
      assign ln_en_x1_shf0_c = ex0_valid_q    || ex1_valid_q || fp32_v_q[4];
      assign ln_en_x1_shf1_c = ex0_valid_q    || ex1_valid_q || fp32_v_q[3];
      assign ln_en_x1_mul_c  = ex0_valid_q    || ex1_valid_q || fp32_v_q[2];
      assign ln_en_x2_h0_c   = ex1_valid_q    || ex2_valid_q || ex0_valid_q;
      assign ln_en_x2_h1_c   = ex1_valid_q    || ex2_valid_q || fp32_v_q[0];
    end else begin : g_ln_en1
      assign ln_en_x0_w0_c   = int_iss_fire_c || ex0_valid_q || fp32_v_q[6];
      assign ln_en_x0_w1_c   = int_iss_fire_c || ex0_valid_q || fp32_v_q[3];
      assign ln_en_x0_w2_c   = int_iss_fire_c || ex0_valid_q || ex2_is_madd_q;
      assign ln_en_x0_w3_c   = int_iss_fire_c || ex0_valid_q || fp32_vd_hold_q;
      assign ln_en_x0_z_c    = int_iss_fire_c || ex0_valid_q || out_fifo_nonempty_c;
      assign ln_en_x0_rb0_c  = int_iss_fire_c || ex0_valid_q || fp32_v_q[2];
      assign ln_en_x0_rb1_c  = int_iss_fire_c || ex0_valid_q || fp32_v_q[4];
      assign ln_en_x0_rb2_c  = int_iss_fire_c || ex0_valid_q || ex0_is_mul_q;
      assign ln_en_x0_rb3_c  = int_iss_fire_c || ex0_valid_q || ex1_is_mul_q;
      assign ln_en_x1_alu0_c = ex0_valid_q    || ex1_valid_q || aux_busy_c;
      assign ln_en_x1_alu1_c = ex0_valid_q    || ex1_valid_q || ex2_is_cmp_q;
      assign ln_en_x1_shf0_c = ex0_valid_q    || ex1_valid_q || mul_hold_q;
      assign ln_en_x1_shf1_c = ex0_valid_q    || ex1_valid_q || rf_valid_q;
      assign ln_en_x1_mul_c  = ex0_valid_q    || ex1_valid_q || out_fifo_nonempty_c;
      assign ln_en_x2_h0_c   = ex1_valid_q    || ex2_valid_q || mul_hold_q;
      assign ln_en_x2_h1_c   = ex1_valid_q    || ex2_valid_q || fp32_v_q[1];
    end

    // Resettable strictly unmergeable EX0 ALU/Shift/Zvbb, 4x EX1 SEW, EX1 Mul & EX2 MAC controls (`slang-tidy` PASS!)
    always_ff @(posedge clk_i) begin : ln_ctrl_ff
      if (rst_i || flush_i) begin
        ln_ex0_alu_lnk_h0_q      <= {3{LN_INV}};
        ln_ex0_alu_lnk_h1_q      <= {3{!LN_INV}};
        ln_ex0_zvbb_lnk_q        <= {3{LN_INV}};
        ln_ex0_shf_sew_q         <= {2{!LN_INV}};
        ln_ex0_alu_is_sub_w_q    <= {(!LN_INV), LN_INV, (!LN_INV), LN_INV};
        ln_ex0_alu_is_rsub_a_w_q <= {(!LN_INV), LN_INV, (!LN_INV), LN_INV};
        ln_ex0_alu_is_rsub_b_w_q <= {LN_INV, (!LN_INV), LN_INV, (!LN_INV)};
        ln_ex0_alu_is_zero_a_w_q <= {(!LN_INV), LN_INV, (!LN_INV), LN_INV};
        ln_ex0_is_rev8_w_q       <= {(!LN_INV), LN_INV, (!LN_INV), LN_INV};
        ln_ex0_mul_madd_h_q      <= {4{(!LN_INV), LN_INV}};
        ln_ex1_sew_alu0_q        <= {2{LN_INV}};
        ln_ex1_sew_alu1_q        <= {2{!LN_INV}};
        ln_ex1_sew_shf0_q        <= {2{LN_INV}};
        ln_ex1_sew_shf1_q        <= {2{!LN_INV}};
        ln_ex1_mul_sew_q         <= {2{LN_INV}};
        ln_ex1_mul_dot_q         <= LN_INV;
        ln_ex1_mul_hi_q          <= LN_INV;
        ln_ex1_is_swsh_acc_q     <= LN_INV;
        ln_mul_acc_we_q          <= 18'd0;
        ln_ex2_is_mac_h_q        <= {(!LN_INV), LN_INV};
        ln_ex2_mac_sub_h_q       <= {(!LN_INV), LN_INV};
        ln_ex2_is_madd_h_q       <= {(!LN_INV), LN_INV};
        ln_ex2_mac_lnk_h0_q      <= {3{LN_INV}};
        ln_ex2_mac_lnk_h1_q      <= {3{!LN_INV}};
        ln_fp32_hold_sel_q       <= {3{(!LN_INV), LN_INV}};
        ln_fp32_m6_sew32_q       <= {(!LN_INV), LN_INV};
        ln_fp32_m6_beathi_q      <= {(!LN_INV), LN_INV};
      end else begin
        logic       acc_we_nxt, sw_h0, sw_h1, sw_h2, sw_h3, sw_h4, sw_h5, sw_h6, sw_h7;
        logic       m_s0, m_s1, m_s2, m_s3, s3_012, s3_214, s3_5, is_dot_v;
        logic [17:0] w_acc;
        logic [2:0]  sw_h;
        acc_we_nxt = ex0_valid_q && (ex0_is_mul_q || ex0_is_swsh_q) && !ex0_is_final_q;
        sw_h       = ex0_is_shuffle_e ? ex0_mul_beat_e[3:1] : ex0_mul_beat_e[2:0];
        sw_h0      = ex0_is_swsh_q && (sw_h == 3'd0);
        sw_h1      = ex0_is_swsh_q && (sw_h == 3'd1);
        sw_h2      = ex0_is_swsh_q && (sw_h == 3'd2);
        sw_h3      = ex0_is_swsh_q && (sw_h == 3'd3);
        sw_h4      = ex0_is_swsh_q && (sw_h == 3'd4);
        sw_h5      = ex0_is_swsh_q && (sw_h == 3'd5);
        sw_h6      = ex0_is_swsh_q && (sw_h == 3'd6);
        sw_h7      = ex0_is_swsh_q && ex0_is_shuffle_e && (ex0_mul_beat_e == 4'd14);
        is_dot_v   = !ex0_is_swsh_q && ex0_mul_is_dot_e;
        m_s0       = !ex0_is_swsh_q && !ex0_mul_is_dot_e && (ex0_sew_e == 2'd0);
        m_s1       = !ex0_is_swsh_q && !ex0_mul_is_dot_e && (ex0_sew_e == 2'd1);
        m_s2       = !ex0_is_swsh_q && !ex0_mul_is_dot_e && (ex0_sew_e == 2'd2);
        m_s3       = !ex0_is_swsh_q && !ex0_mul_is_dot_e && (ex0_sew_e == 2'd3);
        s3_012     = m_s3 && ((ex0_mul_beat_e == 4'd0) || (ex0_mul_beat_e == 4'd12));
        s3_214     = m_s3 && ((ex0_mul_beat_e == 4'd2) || (ex0_mul_beat_e == 4'd14));
        s3_5       = m_s3 && (ex0_mul_beat_e == 4'd5);
        w_acc[0]   = acc_we_nxt && (sw_h0 || is_dot_v || (m_s0 && (ex0_mul_beat_e[1:0] == 2'd0)) || m_s1 || m_s2 || m_s3);
        w_acc[1]   = acc_we_nxt && (sw_h1 || is_dot_v || (m_s0 && (ex0_mul_beat_e[1:0] == 2'd0)) || m_s1 || m_s2 || m_s3);
        w_acc[2]   = acc_we_nxt && (sw_h2 || is_dot_v || (m_s0 && (ex0_mul_beat_e[1:0] == 2'd1)) || m_s1 || m_s2 || m_s3);
        w_acc[3]   = acc_we_nxt && (sw_h2 || is_dot_v || (m_s0 && (ex0_mul_beat_e[1:0] == 2'd1)) || m_s1 || m_s2 || s3_012);
        w_acc[4]   = acc_we_nxt && (sw_h3 || is_dot_v || (m_s0 && (ex0_mul_beat_e[1:0] == 2'd1)) || m_s1 || m_s2 || s3_012);
        w_acc[5]   = acc_we_nxt && (sw_h3 || is_dot_v || (m_s0 && (ex0_mul_beat_e[1:0] == 2'd1)) || m_s1 || m_s2 || s3_214);
        w_acc[6]   = acc_we_nxt && (sw_h4 || is_dot_v || (m_s0 && (ex0_mul_beat_e[1:0] == 2'd2)) || m_s2 || s3_214);
        w_acc[7]   = acc_we_nxt && (sw_h4 || is_dot_v || (m_s0 && (ex0_mul_beat_e[1:0] == 2'd2)) || m_s2 || s3_5);
        w_acc[8]   = acc_we_nxt && (sw_h5 || is_dot_v || (m_s0 && (ex0_mul_beat_e[1:0] == 2'd2)) || m_s2 || s3_5);
        w_acc[9]   = acc_we_nxt && (sw_h5 || is_dot_v || (m_s0 && (ex0_mul_beat_e[1:0] == 2'd2)) || m_s2 || m_s3);
        w_acc[10]  = acc_we_nxt && (sw_h6 || is_dot_v || m_s2 || m_s3);
        w_acc[11]  = acc_we_nxt && (sw_h6 || is_dot_v || m_s2 || m_s3);
        w_acc[12]  = acc_we_nxt && (sw_h7 || is_dot_v || m_s2 || m_s3);
        w_acc[13]  = acc_we_nxt && (sw_h7 || is_dot_v || m_s2 || s3_012);
        w_acc[14]  = acc_we_nxt && (m_s2 || s3_012);
        w_acc[15]  = acc_we_nxt && (m_s2 || s3_214);
        w_acc[16]  = acc_we_nxt && s3_214;
        w_acc[17]  = acc_we_nxt && s3_5;

        if (ln_en_x0_w0_c) begin
          ln_ex0_alu_lnk_h0_q         <= iss_alu_lnk_c       ^ {3{LN_INV}};
          ln_ex0_alu_is_sub_w_q[0]    <= iss_alu_is_sub_c    ^ LN_INV;
          ln_ex0_alu_is_rsub_a_w_q[0] <= iss_alu_is_rsub_c   ^ LN_INV;
          ln_ex0_alu_is_zero_a_w_q[0] <= iss_alu_is_zero_a_c ^ LN_INV;
          ln_ex0_is_rev8_w_q[0]       <= iss_is_rev8_c       ^ LN_INV;
          ln_ex0_mul_madd_h_q[0]      <= iss_mul_madd_c      ^ LN_INV;
        end
        if (ln_en_x0_w1_c) begin
          ln_ex0_alu_is_sub_w_q[1]    <= iss_alu_is_sub_c    ^ (!LN_INV);
          ln_ex0_alu_is_rsub_a_w_q[1] <= iss_alu_is_rsub_c   ^ (!LN_INV);
          ln_ex0_alu_is_zero_a_w_q[1] <= iss_alu_is_zero_a_c ^ (!LN_INV);
          ln_ex0_is_rev8_w_q[1]       <= iss_is_rev8_c       ^ (!LN_INV);
          ln_ex0_mul_madd_h_q[1]      <= iss_mul_madd_c      ^ (!LN_INV);
        end
        if (ln_en_x0_w2_c) begin
          ln_ex0_alu_lnk_h1_q         <= iss_alu_lnk_c       ^ {3{!LN_INV}};
          ln_ex0_alu_is_sub_w_q[2]    <= iss_alu_is_sub_c    ^ LN_INV;
          ln_ex0_alu_is_rsub_a_w_q[2] <= iss_alu_is_rsub_c   ^ LN_INV;
          ln_ex0_alu_is_zero_a_w_q[2] <= iss_alu_is_zero_a_c ^ LN_INV;
          ln_ex0_is_rev8_w_q[2]       <= iss_is_rev8_c       ^ LN_INV;
          ln_ex0_mul_madd_h_q[2]      <= iss_mul_madd_c      ^ LN_INV;
        end
        if (ln_en_x0_w3_c) begin
          ln_ex0_alu_is_sub_w_q[3]    <= iss_alu_is_sub_c    ^ (!LN_INV);
          ln_ex0_alu_is_rsub_a_w_q[3] <= iss_alu_is_rsub_c   ^ (!LN_INV);
          ln_ex0_alu_is_zero_a_w_q[3] <= iss_alu_is_zero_a_c ^ (!LN_INV);
          ln_ex0_is_rev8_w_q[3]       <= iss_is_rev8_c       ^ (!LN_INV);
          ln_ex0_mul_madd_h_q[3]      <= iss_mul_madd_c      ^ (!LN_INV);
        end
        if (ln_en_x0_rb0_c) begin
          ln_ex0_alu_is_rsub_b_w_q[0] <= iss_alu_is_rsub_c ^ (!LN_INV);
          ln_ex0_mul_madd_h_q[4]      <= iss_mul_madd_c    ^ LN_INV;
        end
        if (ln_en_x0_rb1_c) begin
          ln_ex0_alu_is_rsub_b_w_q[1] <= iss_alu_is_rsub_c ^ LN_INV;
          ln_ex0_mul_madd_h_q[5]      <= iss_mul_madd_c    ^ (!LN_INV);
        end
        if (ln_en_x0_rb2_c) begin
          ln_ex0_alu_is_rsub_b_w_q[2] <= iss_alu_is_rsub_c ^ (!LN_INV);
          ln_ex0_mul_madd_h_q[6]      <= iss_mul_madd_c    ^ LN_INV;
        end
        if (ln_en_x0_rb3_c) begin
          ln_ex0_alu_is_rsub_b_w_q[3] <= iss_alu_is_rsub_c ^ LN_INV;
          ln_ex0_mul_madd_h_q[7]      <= iss_mul_madd_c    ^ (!LN_INV);
        end
        if (ln_en_x0_z_c) begin
          ln_ex0_zvbb_lnk_q <= iss_alu_lnk_c      ^ {3{LN_INV}};
          ln_ex0_shf_sew_q  <= int_iss_meta_c.sew ^ {2{!LN_INV}};
        end
        if (ln_en_x1_alu0_c) begin
          ln_ex1_sew_alu0_q  <= ex0_sew_e ^ {2{LN_INV}};
          ln_mul_acc_we_q[0] <= w_acc[0];
        end
        if (ln_en_x1_alu1_c) begin
          ln_ex1_sew_alu1_q  <= ex0_sew_e ^ {2{!LN_INV}};
          ln_mul_acc_we_q[1] <= w_acc[1];
        end
        if (ln_en_x1_shf0_c) begin
          ln_ex1_sew_shf0_q   <= ex0_sew_e ^ {2{LN_INV}};
          ln_mul_acc_we_q[10] <= w_acc[10];
        end
        if (ln_en_x1_shf1_c) begin
          ln_ex1_sew_shf1_q   <= ex0_sew_e ^ {2{!LN_INV}};
          ln_mul_acc_we_q[11] <= w_acc[11];
        end
        if (ln_en_x1_mul_c) begin
          ln_ex1_mul_sew_q      <= ex0_sew_e        ^ {2{LN_INV}};
          ln_ex1_mul_dot_q      <= ex0_mul_is_dot_e ^ LN_INV;
          ln_ex1_mul_hi_q       <= ex0_mul_is_hi_e  ^ LN_INV;
          ln_ex1_is_swsh_acc_q  <= ex0_is_swsh_q    ^ LN_INV;
          ln_mul_acc_we_q[9:2]  <= w_acc[9:2];
          ln_mul_acc_we_q[17:12]<= w_acc[17:12];
        end
        begin
          logic       ex2_mac_v;
          logic [2:0] ex2_lnk_v;
          ex2_mac_v = ex1_valid_q && ex1_is_mul_q && ln_ex1_is_mac_q;
          ex2_lnk_v = (ln_ex1_mul_dot_q ^ LN_INV)
                      ? 3'b011
                      : {(ex1_sew_q == 2'd3), (ex1_sew_q >= 2'd2), (ex1_sew_q != 2'd0)};
          if (ln_en_x2_h0_c) begin
            ln_ex2_is_mac_h_q[0]  <= ex2_mac_v        ^ LN_INV;
            ln_ex2_mac_sub_h_q[0] <= ln_ex1_mac_sub_q ^ LN_INV;
            ln_ex2_is_madd_h_q[0] <= ln_ex1_is_madd_q ^ LN_INV;
            ln_ex2_mac_lnk_h0_q   <= ex2_lnk_v        ^ {3{LN_INV}};
          end
          if (ln_en_x2_h1_c) begin
            ln_ex2_is_mac_h_q[1]  <= ex2_mac_v        ^ (!LN_INV);
            ln_ex2_mac_sub_h_q[1] <= ln_ex1_mac_sub_q ^ (!LN_INV);
            ln_ex2_is_madd_h_q[1] <= ln_ex1_is_madd_q ^ (!LN_INV);
            ln_ex2_mac_lnk_h1_q   <= ex2_lnk_v        ^ {3{!LN_INV}};
          end
        end
        // Per-lane, per-operand, per-64b-half unmergeable FP32 hold & F6 retire controls (caps L2 FO <= 64!)
        if (fp32_iss_fire_c || ln_en_x0_w0_c)   ln_fp32_hold_sel_q[0] <= fp32_hold_nxt_c ^ LN_INV;
        if (fp32_iss_fire_c || ln_en_x0_w1_c)   ln_fp32_hold_sel_q[1] <= fp32_hold_nxt_c ^ (!LN_INV);
        if (fp32_iss_fire_c || ln_en_x0_w2_c)   ln_fp32_hold_sel_q[2] <= fp32_hold_nxt_c ^ LN_INV;
        if (fp32_iss_fire_c || ln_en_x0_w3_c)   ln_fp32_hold_sel_q[3] <= fp32_hold_nxt_c ^ (!LN_INV);
        if (fp32_iss_fire_c || ln_en_x1_alu0_c) ln_fp32_hold_sel_q[4] <= fp32_hold_nxt_c ^ LN_INV;
        if (fp32_iss_fire_c || ln_en_x1_alu1_c) ln_fp32_hold_sel_q[5] <= fp32_hold_nxt_c ^ (!LN_INV);
        if (fp32_v_q[5] || ln_en_x2_h0_c) begin
          ln_fp32_m6_sew32_q[0]  <= fp32_m_q[5].dst_sew32 ^ LN_INV;
          ln_fp32_m6_beathi_q[0] <= fp32_m_q[5].beat_hi   ^ LN_INV;
        end
        if (fp32_v_q[5] || ln_en_x2_h1_c) begin
          ln_fp32_m6_sew32_q[1]  <= fp32_m_q[5].dst_sew32 ^ (!LN_INV);
          ln_fp32_m6_beathi_q[1] <= fp32_m_q[5].beat_hi   ^ (!LN_INV);
        end
      end
    end

    // Free-running ZERO-STALL per-lane Integer, Shared-Mul, Shared EX0/F0 & FP32 Control FFs
    always_ff @(posedge clk_i) begin : ln_int_dp_ff
      // Shared EX0 / FP32-F0 operand registers (64b-half sliced select -> kills L2 fp32_hold_q FO=688!)
      ln_ex0_vs2_q[63:0]     <= ln_sel_fp32_a_c[0] ? fp32_f0_a_vec_c[63:0]   : ln_iss_vs2_c[63:0];
      ln_ex0_vs2_q[127:64]   <= ln_sel_fp32_a_c[1] ? fp32_f0_a_vec_c[127:64] : ln_iss_vs2_c[127:64];
      ln_ex0_vs1_q[63:0]     <= ln_sel_fp32_b_c[0] ? fp32_f0_b_vec_c[63:0]   : ln_iss_vs1_c[63:0];
      ln_ex0_vs1_q[127:64]   <= ln_sel_fp32_b_c[1] ? fp32_f0_b_vec_c[127:64] : ln_iss_vs1_c[127:64];
      ln_vd_pipe_q[0][63:0]  <= ln_sel_fp32_c_c[0] ? fp32_f0_c_vec_c[63:0]   : ln_iss_vd_c[63:0];
      ln_vd_pipe_q[0][127:64]<= ln_sel_fp32_c_c[1] ? fp32_f0_c_vec_c[127:64] : ln_iss_vd_c[127:64];
      ln_vd_pipe_q[1] <= ln_vd_pipe_q[0];
      ln_vd_pipe_q[2] <= ln_vd_pipe_q[1];

      // Lane-shared FP32 per-stage control (F0..F5) & compact 12-bit retire predicates (F0..F6)
      ln_fp_fmt_q[0]    <= f0_iss_dst_fmt_c;
      ln_fp_rm_q[0]     <= f0_iss_rm_c;
      ln_fp_is_fma_q[0] <= f0_iss_is_fma_c ^ LN_INV;
      ln_fp_pred_q[0]   <= ln_fp_pred_iss_c;
      for (int st = 1; st < 6; st++) begin
        ln_fp_fmt_q[st] <= ln_fp_fmt_q[st - 1];
        ln_fp_rm_q[st]  <= ln_fp_rm_q[st - 1];
      end
      for (int st = 1; st < 5; st++) begin
        ln_fp_is_fma_q[st] <= ln_fp_is_fma_q[st - 1];
      end
      for (int st = 1; st < 7; st++) begin
        ln_fp_pred_q[st] <= ln_fp_pred_q[st - 1];
      end

      ln_ex0_mask_q          <= int_iss_mask_c[ln*16 +: 16];
      ln_ex0_op_q            <= int_iss_meta_c.op      ^ {6{LN_INV}};
      ln_ex0_sew_q           <= int_iss_meta_c.sew     ^ {2{LN_INV}};
      ln_ex0_vxrm_q          <= int_iss_meta_c.vxrm    ^ {2{LN_INV}};
      ln_ex0_fp_fmt_q        <= int_iss_meta_c.fp_fmt  ^ {2{LN_INV}};
      ln_ex0_mul_beat_q      <= int_iss_mul_beat_c     ^ {4{LN_INV}};
      ln_ex0_mask_en_q       <= int_iss_meta_c.mask_en ^ LN_INV;
      ln_ex0_is_wasm_q       <= int_iss_meta_c.is_wasm ^ LN_INV;
      ln_ex0_is_fp_q         <= int_iss_meta_c.is_fp   ^ LN_INV;
      ln_ex0_res_sel_q       <= iss_res_sel_c          ^ {3{LN_INV}};
      ln_ex0_is_shuffle_q    <= iss_is_shuffle_c       ^ LN_INV;
      ln_ex0_shf_is_left_q   <= iss_shf_is_left_c      ^ LN_INV;
      ln_ex0_shf_is_rot_q    <= iss_shf_is_rot_c       ^ LN_INV;
      ln_ex0_shf_is_arith_q  <= iss_shf_is_arith_c     ^ LN_INV;
      ln_ex0_zvbb_sew_oh_n_q <= (~iss_sew_oh_c)        ^ {3{LN_INV}};
      ln_ex0_mul_madd_q      <= iss_mul_madd_c         ^ LN_INV;
      ln_ex0_mul_is_dot_q    <= iss_mul_is_dot_c       ^ LN_INV;
      ln_ex0_mul_is_hi_q     <= iss_mul_is_hi_c        ^ LN_INV;
      ln_ex0_mul_is_mac_q    <= iss_mul_is_mac_c       ^ LN_INV;
      ln_ex0_mul_mac_sub_q   <= iss_mul_mac_sub_c      ^ LN_INV;

      ln_ex1_data_q        <= ln_ex1_data_c;
      ln_ex1_aux_q         <= ln_ex1_aux_c;
      for (int k = 0; k < 4; k++) ln_ex1_mul32_hi8_q[k] <= ln_mul32_hi8_c[k];
      ln_ex1_mask_q        <= ln_ex0_mask_q;
      ln_ex1_op_q          <= ex0_op_e;
      ln_ex1_vxrm_q        <= ex0_vxrm_e;
      ln_ex1_mul_beat_q    <= ex0_mul_beat_e;
      ln_ex1_res_sel_q     <= ex0_res_sel_e;
      ln_ex1_is_mul_q      <= ex0_is_mul_q      ^ LN_INV;
      ln_ex1_is_swsh_q     <= ex0_is_swsh_q     ^ LN_INV;
      ln_ex1_is_shuffle_q  <= ex0_is_shuffle_e  ^ LN_INV;
      ln_ex1_is_wasm_q     <= ex0_is_wasm_e     ^ LN_INV;
      ln_ex1_is_fp_q       <= ex0_is_fp_e       ^ LN_INV;
      ln_ex1_shf_is_left_q <= ex0_shf_is_left_e ^ LN_INV;
      ln_ex1_shf_is_rot_q  <= ex0_shf_is_rot_e  ^ LN_INV;
      ln_ex1_is_mac_q      <= ex0_mul_is_mac_e;
      ln_ex1_mac_sub_q     <= ex0_mul_mac_sub_e;
      ln_ex1_is_madd_q     <= ex0_mul_madd_e;

      for (int k = 0; k < 4; k++) begin
        ex1_pp_s_q[ln][k] <= ex1_comb_s_c[ln][k];
        ex1_pp_c_q[ln][k] <= ex1_comb_c_c[ln][k];
      end

      ln_ex2_data_q        <= ln_ex2_pre_merge_c;
      ln_ex2_alu_mask_q    <= ln_ex2_mask_next_c;
      ln_ex2_mask_q        <= ln_ex1_mask_q;
      ln_ex2_pre_q         <= ln_ex2_pre_c;
      ln_ex2_tl_q          <= ln_ex2_tl_c;
      ln_ex2_sew_q         <= ex1_sew_q;
      ln_ex2_vta_q         <= ex1_vta_q         ^ LN_INV;
      ln_ex2_vma_q         <= ex1_vma_q         ^ LN_INV;
      ln_ex2_mask_en_q     <= ex1_mask_en_q     ^ LN_INV;
      ln_ex2_op_is_merge_q <= ex1_op_is_merge_q ^ LN_INV;
      ln_ex2_is_cmp_q      <= ex1_is_cmp_q      ^ LN_INV;
      ln_ex2_is_bitmask_q  <= ex1_is_bitmask_q  ^ LN_INV;
      ln_ex2_is_wasm_q     <= ex1_is_wasm_q     ^ LN_INV;

      // 18-slice zero-feedback 168b multi-beat INT mul/swizzle16 accumulator (direct 1-FF->DE, FO <= 16!)
      if (ln_mul_acc_we_q[0])  ln_mul_acc_q[ 15:  0] <= ln_mul_acc_next_c[ 15:  0];
      if (ln_mul_acc_we_q[1])  ln_mul_acc_q[ 31: 16] <= ln_mul_acc_next_c[ 31: 16];
      if (ln_mul_acc_we_q[2])  ln_mul_acc_q[ 35: 32] <= ln_mul_acc_next_c[ 35: 32];
      if (ln_mul_acc_we_q[3])  ln_mul_acc_q[ 47: 36] <= ln_mul_acc_next_c[ 47: 36];
      if (ln_mul_acc_we_q[4])  ln_mul_acc_q[ 51: 48] <= ln_mul_acc_next_c[ 51: 48];
      if (ln_mul_acc_we_q[5])  ln_mul_acc_q[ 63: 52] <= ln_mul_acc_next_c[ 63: 52];
      if (ln_mul_acc_we_q[6])  ln_mul_acc_q[ 67: 64] <= ln_mul_acc_next_c[ 67: 64];
      if (ln_mul_acc_we_q[7])  ln_mul_acc_q[ 79: 68] <= ln_mul_acc_next_c[ 79: 68];
      if (ln_mul_acc_we_q[8])  ln_mul_acc_q[ 83: 80] <= ln_mul_acc_next_c[ 83: 80];
      if (ln_mul_acc_we_q[9])  ln_mul_acc_q[ 95: 84] <= ln_mul_acc_next_c[ 95: 84];
      if (ln_mul_acc_we_q[10]) ln_mul_acc_q[107: 96] <= ln_mul_acc_next_c[107: 96];
      if (ln_mul_acc_we_q[11]) ln_mul_acc_q[111:108] <= ln_mul_acc_next_c[111:108];
      if (ln_mul_acc_we_q[12]) ln_mul_acc_q[119:112] <= ln_mul_acc_next_c[119:112];
      if (ln_mul_acc_we_q[13]) ln_mul_acc_q[127:120] <= ln_mul_acc_next_c[127:120];
      if (ln_mul_acc_we_q[14]) ln_mul_acc_q[135:128] <= ln_mul_acc_next_c[135:128];
      if (ln_mul_acc_we_q[15]) ln_mul_acc_q[139:136] <= ln_mul_acc_next_c[139:136];
      if (ln_mul_acc_we_q[16]) ln_mul_acc_q[151:140] <= ln_mul_acc_next_c[151:140];
      if (ln_mul_acc_we_q[17]) ln_mul_acc_q[167:152] <= ln_mul_acc_next_c[167:152];
    end

    // 4x Per-Element Unmergeable Resettable x Unique-EN F0->F1 Controls (splits src_fmt_a/b -> Sky130HD FO <= 42!)
    (* keep *) logic [1:0] f0_src_fmt_a_q [4], f0_src_fmt_b_q [4], f0_dst_fmt_q [4];
    (* keep *) logic [2:0] f0_rm_q [4];
    (* keep *) logic       f0_is_fma_q [4], f0_is_addsub_q [4], f0_is_mul_q [4];
    (* keep *) logic       f0_neg_p_q [4], f0_neg_c_q [4], f0_is_cvt_ff_q [4];

    for (genvar fc = 0; fc < 4; fc++) begin : g_f0_ctrl
      localparam logic FC_INV = fc[0] ^ LN_INV;
      logic tap_a, tap_b, en_f0_a, en_f0_b;
      if (ln == 0) begin : g_f0t_l0
        if (fc == 0) begin : g_c0
          assign tap_a = fp32_v_q[2];        assign tap_b = ex0_valid_q;
        end else if (fc == 1) begin : g_c1
          assign tap_a = fp32_v_q[3];        assign tap_b = ex1_valid_q;
        end else if (fc == 2) begin : g_c2
          assign tap_a = fp32_v_q[4];        assign tap_b = ex2_valid_q;
        end else begin : g_c3
          assign tap_a = fp32_v_q[5];        assign tap_b = mul_hold_q;
        end
      end else begin : g_f0t_l1
        if (fc == 0) begin : g_c0
          assign tap_a = fp32_v_q[6];        assign tap_b = fp32_hold_q;
        end else if (fc == 1) begin : g_c1
          assign tap_a = aux_busy_c;         assign tap_b = rf_valid_q;
        end else if (fc == 2) begin : g_c2
          assign tap_a = out_fifo_nonempty_c; assign tap_b = fp32_vd_hold_q;
        end else begin : g_c3
          assign tap_a = ex0_is_mul_q;       assign tap_b = ex1_is_mul_q;
        end
      end
      assign en_f0_a = fp32_iss_fire_c || fp32_v_q[0] || tap_a;
      assign en_f0_b = fp32_iss_fire_c || fp32_v_q[0] || tap_b;
      always_ff @(posedge clk_i) begin : fh_ctrl_ff
        if (rst_i || flush_i) begin
          f0_src_fmt_a_q[fc] <= {2{FC_INV}};
          f0_src_fmt_b_q[fc] <= {2{!FC_INV}};
          f0_dst_fmt_q[fc]   <= {2{FC_INV}};
          f0_rm_q[fc]        <= {3{FC_INV}};
          f0_is_fma_q[fc]    <= FC_INV;
          f0_is_addsub_q[fc] <= FC_INV;
          f0_is_mul_q[fc]    <= FC_INV;
          f0_neg_p_q[fc]     <= FC_INV;
          f0_neg_c_q[fc]     <= FC_INV;
          f0_is_cvt_ff_q[fc] <= FC_INV;
        end else begin
          if (en_f0_a) begin
            f0_src_fmt_a_q[fc] <= f0_iss_src_fmt_c   ^ {2{FC_INV}};
            f0_dst_fmt_q[fc]   <= f0_iss_dst_fmt_c   ^ {2{FC_INV}};
            f0_rm_q[fc]        <= f0_iss_rm_c        ^ {3{FC_INV}};
            f0_is_fma_q[fc]    <= f0_iss_is_fma_c    ^ FC_INV;
            f0_is_addsub_q[fc] <= f0_iss_is_addsub_c ^ FC_INV;
            f0_is_mul_q[fc]    <= f0_iss_is_mul_c    ^ FC_INV;
            f0_neg_p_q[fc]     <= f0_iss_neg_p_c     ^ FC_INV;
            f0_neg_c_q[fc]     <= f0_iss_neg_c_c     ^ FC_INV;
            f0_is_cvt_ff_q[fc] <= f0_iss_is_cvt_ff_c ^ FC_INV;
          end
          if (en_f0_b) begin
            f0_src_fmt_b_q[fc] <= f0_iss_src_fmt_c   ^ {2{!FC_INV}};
          end
        end
      end
    end

    // ------------------------------------------------------------------ 5g. Native 4x Compact 24x24 FP32 / FP16 / BF16 Balanced 7-Stage Pipeline (`f0..f6`)
    // (F0 shared EX0 regs -> F1 FF-to-FF unpack -> F2 Booth48-A -> F3 add48_4blk -> F4 Align+Add51 ->
    //  F5 4x-lzc16 Norm -> F6 registered `fp32_f6_bits_q` -> pure registered 8-entry FIFO at II=1.00!)
    for (genvar fe = 0; fe < 4; fe++) begin : g_fp32_elem
      localparam logic FC_INV = fe[0] ^ LN_INV;

      // Read F0 operands directly from shared EX0/F0 regs (ZERO duplicate f0_a/b/c_q FFs!)
      logic [31:0] f0_a_w, f0_b_w, f0_c_w;
      assign f0_a_w = ln_ex0_vs2_q[fe*32 +: 32];
      assign f0_b_w = ln_ex0_vs1_q[fe*32 +: 32];
      assign f0_c_w = ln_vd_pipe_q[0][fe*32 +: 32];

      // ---- F1 combinational (Pure FF-to-FF Single-Adder Unpack + Special Detect; shares ua_v with MODE=0 AUX!)
      logic signed [9:0] f1_ep_base_c, f1_uc_exp_c;
      logic [23:0]       f1_ua_mant_c, f1_ub_mant_c, f1_uc_mant_c;
      logic              f1_sp_c, f1_sp_nv_c, f1_p_sign_c, f1_c_sign_c, f1_c_zero_c;
      fp32_unp_t         fe_ua_out_c;

      always_comb begin : fe_s1_unpack
        logic [31:0] sp_bits_v, ua_bits_in;
        logic [1:0]  ua_fmt_in, sfmta_e, sfmtb_e, dfmt_e;
        logic [2:0]  rm_e;
        logic        fma_e, addsub_e, mul_e, negp_e, negc_e, cvtff_e;
        /* verilator lint_off UNUSEDSIGNAL */
        fp32_unp_t   ua_v, ub_v, uc_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic        p_sgn, c_sgn, z_sgn, sp_sgn;
        logic [2:0]  sp_kind;

        sfmta_e  = f0_src_fmt_a_q[fe] ^ {2{FC_INV}};
        sfmtb_e  = f0_src_fmt_b_q[fe] ^ {2{!FC_INV}};
        dfmt_e   = f0_dst_fmt_q[fe]   ^ {2{FC_INV}};
        rm_e     = f0_rm_q[fe]        ^ {3{FC_INV}};
        fma_e    = f0_is_fma_q[fe]    ^ FC_INV;
        addsub_e = f0_is_addsub_q[fe] ^ FC_INV;
        mul_e    = f0_is_mul_q[fe]    ^ FC_INV;
        negp_e   = f0_neg_p_q[fe]     ^ FC_INV;
        negc_e   = f0_neg_c_q[fe]     ^ FC_INV;
        cvtff_e  = f0_is_cvt_ff_q[fe] ^ FC_INV;

        if ((VEC_FP64_MODE == 0) && (ln == 0) && (fe == 0)) begin
          // 3-way sliced `aux_busy_unp_c[2:0]` keeps Sky130HD FO <= 12 per bit (kills 1.25 ns dfxtp_1 Q-delay!)
          ua_bits_in[11:0]  = aux_busy_unp_c[0] ? a32_sh_unp_bits_c[11:0]  : f0_a_w[11:0];
          ua_bits_in[23:12] = aux_busy_unp_c[1] ? a32_sh_unp_bits_c[23:12] : f0_a_w[23:12];
          ua_bits_in[31:24] = aux_busy_unp_c[2] ? a32_sh_unp_bits_c[31:24] : f0_a_w[31:24];
          ua_fmt_in         = aux_busy_unp_c[2] ? a32_sh_unp_fmt_c         : sfmta_e;
        end else begin
          ua_bits_in = f0_a_w;
          ua_fmt_in  = sfmta_e;
        end
        ua_v        = fp32_unpack(ua_bits_in, ua_fmt_in);
        fe_ua_out_c = ua_v;

        if (addsub_e) begin
          ub_v      = '0;
          ub_v.mant = 24'h80_0000; // exact +1.0
        end else begin
          ub_v = fp32_unpack(f0_b_w, sfmtb_e);
        end
        if (mul_e) begin
          uc_v         = '0;
          uc_v.is_zero = 1'b1;
        end else begin
          uc_v = fp32_unpack(f0_c_w, dfmt_e);
        end

        p_sgn = ua_v.sign ^ ub_v.sign ^ negp_e;
        c_sgn = mul_e ? p_sgn : (uc_v.sign ^ negc_e);
        z_sgn = (p_sgn == c_sgn) ? p_sgn : (rm_e == mosaic_pkg::FP_RM_RDN);

        f1_ep_base_c  = fma_e ? (ua_v.exp + ub_v.exp) : ua_v.exp;
        f1_uc_exp_c   = uc_v.exp;
        f1_p_sign_c   = cvtff_e ? ua_v.sign : p_sgn;
        f1_c_sign_c   = c_sgn;
        f1_c_zero_c   = mul_e || uc_v.is_zero;
        f1_sp_c       = 1'b0;
        f1_sp_nv_c    = 1'b0;
        sp_kind       = 3'd0;
        sp_sgn        = 1'b0;

        if (cvtff_e) begin
          if (ua_v.is_nan)       begin f1_sp_c = 1'b1; f1_sp_nv_c = ua_v.is_snan; sp_kind = 3'd0; end
          else if (ua_v.is_inf)  begin f1_sp_c = 1'b1; sp_kind = 3'd1; sp_sgn = ua_v.sign; end
          else if (ua_v.is_zero) begin f1_sp_c = 1'b1; sp_kind = 3'd2; sp_sgn = ua_v.sign; end
        end else if (fma_e) begin
          if ((ua_v.is_inf && ub_v.is_zero) || (ua_v.is_zero && ub_v.is_inf)) begin
            f1_sp_c = 1'b1; f1_sp_nv_c = 1'b1; sp_kind = 3'd0;
          end else if (ua_v.is_nan || ub_v.is_nan || (!mul_e && uc_v.is_nan)) begin
            f1_sp_c = 1'b1; f1_sp_nv_c = ua_v.is_snan | ub_v.is_snan | (!mul_e && uc_v.is_snan); sp_kind = 3'd0;
          end else if (ua_v.is_inf || ub_v.is_inf) begin
            f1_sp_c = 1'b1;
            if (!mul_e && uc_v.is_inf && (c_sgn != p_sgn)) begin
              f1_sp_nv_c = 1'b1; sp_kind = 3'd0;
            end else begin
              sp_kind = 3'd1; sp_sgn = p_sgn;
            end
          end else if (!mul_e && uc_v.is_inf) begin
            f1_sp_c = 1'b1; sp_kind = 3'd1; sp_sgn = c_sgn;
          end else if (ua_v.is_zero || ub_v.is_zero) begin
            f1_sp_c = 1'b1;
            if (mul_e || uc_v.is_zero) begin sp_kind = 3'd2; sp_sgn = z_sgn; end
            else                       begin sp_kind = 3'd3; sp_sgn = c_sgn; end
          end else if (addsub_e && uc_v.is_zero) begin
            f1_sp_c = 1'b1; sp_kind = 3'd4; sp_sgn = ua_v.sign;
          end
        end

        unique case (sp_kind)
          3'd0:    sp_bits_v = fp32_canon_nan(dfmt_e);
          3'd1:    sp_bits_v = fp32_inf(sp_sgn, dfmt_e);
          3'd2:    sp_bits_v = fp32_zero(sp_sgn, dfmt_e);
          3'd3:    sp_bits_v = fp32_with_sign(f0_c_w, sp_sgn, dfmt_e);
          default: sp_bits_v = f0_a_w;
        endcase

        f1_ua_mant_c = f1_sp_c ? sp_bits_v[23:0]           : ua_v.mant;
        f1_ub_mant_c = f1_sp_c ? {16'd0, sp_bits_v[31:24]} : ub_v.mant;
        f1_uc_mant_c = uc_v.mant;
      end

      logic signed [9:0] f1_ep_base_q, f1_uc_exp_q;
      logic [23:0]       f1_ua_mant_q, f1_ub_mant_q, f1_uc_mant_q;
      logic              f1_sp_q, f1_sp_nv_q, f1_p_sign_q, f1_c_sign_q, f1_c_zero_q;

      // Export 24b mantissas directly to lane's shared 4x Unified 48b Booth CSA Stage-A array!
      assign fp32_f1_ma_w[fe] = f1_ua_mant_q;
      assign fp32_f1_mb_w[fe] = f1_ub_mant_q;

      // ---- F2 combinational (exp diff in parallel with Unified Booth48 Stage A!) & registers
      logic signed [9:0] f2_ep_base_c, f2_ediff0_c;
      logic [23:0]       f2_mc_c;

      always_comb begin : fe_s2_mul_exp
        f2_ep_base_c = f1_ep_base_q;
        f2_ediff0_c  = f1_ep_base_q - f1_uc_exp_q;
        f2_mc_c      = ((ln_fp_is_fma_q[1] ^ LN_INV) && !f1_sp_q) ? f1_uc_mant_q : f1_ua_mant_q;
      end

      logic signed [9:0] f2_ep_base_q, f2_ediff0_q, f2_ec_q;
      logic [23:0]       f2_mc_q;
      logic              f2_sp_q, f2_sp_nv_q, f2_p_sign_q, f2_c_sign_q, f2_c_zero_q;

      // ---- F3 combinational (Reuses Shared Stage-B `ln_mul_p48_c[fe]` + Pre-Shifts `pa_v` to Delete f3_pa47_q!)
      logic [47:0]       f3_pa_c;
      logic              f3_ptop_c, f3_eq_c, f3_shovf_c;
      logic [5:0]        f3_sh_c;
      logic signed [9:0] f3_ts_c;

      always_comb begin : fe_s3_cpa_align_ctrl
        logic [47:0]       pa_v;
        logic signed [9:0] ep0, ep1, d0, d1, abs0, abs1, ts0, ts1;
        logic              ptop0, ptop1, eq0, eq1, shovf0, shovf1;
        logic [5:0]        sh0, sh1;

        pa_v   = ln_mul_p48_c[fe];

        ep0    = f2_ep_base_q;
        ep1    = ep0 + 10'sd1;
        d0     = f2_ediff0_q;
        d1     = d0 + 10'sd1;
        ptop0  = f2_c_zero_q || !d0[9];
        ts0    = ptop0 ? ep0 : f2_ec_q;
        eq0    = (d0 == 10'sd0);
        abs0   = f2_c_zero_q ? 10'sd0 : (d0[9] ? (-d0) : d0);
        shovf0 = !f2_c_zero_q && (abs0 >= 10'sd50);
        sh0    = abs0[5:0];

        ptop1  = f2_c_zero_q || !d1[9];
        ts1    = ptop1 ? ep1 : f2_ec_q;
        eq1    = (d1 == 10'sd0);
        abs1   = f2_c_zero_q ? 10'sd0 : (d1[9] ? (~d0) : d1);
        shovf1 = !f2_c_zero_q && (abs1 >= 10'sd50);
        sh1    = abs1[5:0];

        if (f2_sp_q)                f3_pa_c = {16'd0, f2_ec_q[7:0], f2_mc_q};
        else if (ln_fp_is_fma_q[2] ^ LN_INV) f3_pa_c = pa_v[47] ? pa_v : {pa_v[46:0], 1'b0};
        else                        f3_pa_c = {f2_mc_q, 24'd0};
        f3_ptop_c  = pa_v[47] ? ptop1  : ptop0;
        f3_ts_c    = (ln_fp_is_fma_q[2] ^ LN_INV) ? (pa_v[47] ? ts1 : ts0) : f2_ep_base_q;
        f3_eq_c    = pa_v[47] ? eq1    : eq0;
        f3_shovf_c = pa_v[47] ? shovf1 : shovf0;
        f3_sh_c    = f3_shovf_c ? 6'd0 : (pa_v[47] ? sh1 : sh0);
      end

      logic [47:0]       f3_pa_q;
      logic [23:0]       f3_mc_q;
      logic              f3_ptop_q, f3_eq_q, f3_shovf_q;
      // 4x12b split resettable+enabled copies of `!f3_ptop_q` driving `sml_shift_in` (FO = 12 <= 16, ZERO clkdlybuf!)
      (* keep *) logic   f3_ptop_s0_n_q, f3_ptop_s1_n_q, f3_ptop_s2_n_q, f3_ptop_s3_n_q;
      logic [5:0]        f3_sh_q;
      logic signed [9:0] f3_ts_q;
      logic              f3_sp_q, f3_sp_nv_q, f3_p_sign_q, f3_c_sign_q;

      always_ff @(posedge clk_i) begin : fe_ptop_ff
        if (rst_i || flush_i) begin
          f3_ptop_s0_n_q <= 1'b1;
          f3_ptop_s1_n_q <= 1'b1;
          f3_ptop_s2_n_q <= 1'b1;
          f3_ptop_s3_n_q <= 1'b1;
        end else begin
          if (fp32_v_q[2])                 f3_ptop_s0_n_q <= ~f3_ptop_c;
          if (fp32_v_q[2] || fp32_v_q[3])  f3_ptop_s1_n_q <= ~f3_ptop_c;
          if (fp32_v_q[2] || fp32_v_q[4])  f3_ptop_s2_n_q <= ~f3_ptop_c;
          if (fp32_v_q[2] || fp32_v_q[5])  f3_ptop_s3_n_q <= ~f3_ptop_c;
        end
      end

      // ---- F4 combinational (MERGED 3-Stage 4:1 Align + Parallel swap_eq + 3-Block add51_3blk!)
      logic [50:0] f4_sum_c;
      logic        f4_st_c, f4_sign_c, f4_eff_sub_c;

      always_comb begin : fe_s4_align_add
        logic [49:0] pa_top, c_top, big_op, sml_shift_in, sml_sh, sml_eff, op_b;
        logic [50:0] sh_res, sum_raw, sum51;
        logic        swap_eq, swap_ab, eff_sub, st_v, cin_v;

        pa_top       = {f3_pa_q, 2'b00};
        c_top        = {f3_mc_q, 26'd0};
        // swap_eq runs in PARALLEL with rshift50 (when f3_eq_q==1, shift amount is 0 and sticky is 0!)
        swap_eq      = (pa_top[49:26] < f3_mc_q);
        swap_ab      = f3_eq_q ? swap_eq : !f3_ptop_q;
        sml_shift_in[1:0]   = 2'b00;
        sml_shift_in[13:2]  = f3_ptop_s0_n_q ? pa_top[13:2]  : 12'd0;
        sml_shift_in[25:14] = f3_ptop_s1_n_q ? pa_top[25:14] : 12'd0;
        sml_shift_in[37:26] = f3_ptop_s2_n_q ? pa_top[37:26] : c_top[37:26];
        sml_shift_in[49:38] = f3_ptop_s3_n_q ? pa_top[49:38] : c_top[49:38];
        sh_res       = fp32_rshift50_sticky(sml_shift_in, f3_sh_q, f3_shovf_q);
        st_v         = f3_eq_q ? 1'b0 : sh_res[50];
        sml_sh       = sh_res[49:0];
        big_op       = swap_ab ? c_top : pa_top;
        sml_eff      = f3_eq_q ? (swap_eq ? pa_top : c_top) : sml_sh;
        eff_sub      = f3_p_sign_q ^ f3_c_sign_q;

        op_b         = eff_sub ? (~sml_eff) : sml_eff;
        cin_v        = eff_sub & (~st_v);
        sum_raw      = add51_3blk(big_op, op_b, cin_v);
        sum51        = eff_sub ? {1'b0, sum_raw[49:0]} : sum_raw;

        if (f3_sp_q) begin
          f4_sum_c     = {19'd0, f3_pa_q[31:0]};
          f4_st_c      = 1'b0;
          f4_sign_c    = 1'b0;
          f4_eff_sub_c = 1'b0;
        end else if (ln_fp_is_fma_q[3] ^ LN_INV) begin
          f4_sum_c     = sum51;
          f4_st_c      = st_v;
          f4_sign_c    = swap_ab ? f3_c_sign_q : f3_p_sign_q;
          f4_eff_sub_c = eff_sub;
        end else begin
          f4_sum_c     = {f3_pa_q[47:24], 27'd0};
          f4_st_c      = 1'b0;
          f4_sign_c    = f3_p_sign_q;
          f4_eff_sub_c = 1'b0;
        end
      end

      logic [50:0]       f4_sum_q;
      logic signed [9:0] f4_ts_q;
      logic              f4_st_q, f4_sign_q, f4_eff_sub_q, f4_sp_q, f4_sp_nv_q;

      // ---- F5 combinational (Full 51b Parallel-4x-lzc16 + Coarse/Fine Shift + Pre-Biased Denorm Ctrl) & registers
      logic [26:0]       f5_sig27_c;
      logic [4:0]        f5_sp_hi5_c, f5_sh_use_c;
      logic signed [9:0] f5_d_emin_c;
      logic              f5_st_c, f5_is_tiny_c, f5_sh_ovf_c, f5_exact_zero_c;

      always_comb begin : fe_s5_full_norm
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
        logic              is_fma4;
        logic signed [9:0] exp_fin_s, emin_s, norm_sh_s, d_emin_s, sh_tiny_s;

        is_fma4 = ln_fp_is_fma_q[4] ^ LN_INV;
        nz16[3] = |f4_sum_q[50:35];
        nz16[2] = |f4_sum_q[34:19];
        nz16[1] = |f4_sum_q[18:3];
        nz16[0] = |f4_sum_q[2:0];

        // Parallel 4x 16-bit LZC runs simultaneously with coarse shift (lzc_lo ready at gate 6!)
        lz_c3 = lzc16(f4_sum_q[50:35]);
        lz_c2 = lzc16(f4_sum_q[34:19]);
        lz_c1 = lzc16(f4_sum_q[18:3]);
        lz_c0 = lzc16({f4_sum_q[2:0], 13'd0});

        if (nz16[3])      begin lzc_hi = 2'd0; lzc_lo = lz_c3; v_sh = f4_sum_q;                end
        else if (nz16[2]) begin lzc_hi = 2'd1; lzc_lo = lz_c2; v_sh = {f4_sum_q[34:0], 16'd0}; end
        else if (nz16[1]) begin lzc_hi = 2'd2; lzc_lo = lz_c1; v_sh = {f4_sum_q[18:0], 32'd0}; end
        else              begin lzc_hi = 2'd3; lzc_lo = lz_c0; v_sh = {f4_sum_q[2:0],  48'd0}; end

        // Exact-width top-27b fine left-shifter + direct sticky mask (cuts 85 MUX2s/elem = -2.0 kGE on L2!)
        w0 = v_sh[50:9];
        w8 = lzc_lo[3] ? w0[33:0] : w0[41:8];
        w4 = lzc_lo[2] ? w8[29:0] : w8[33:4];
        w2 = lzc_lo[1] ? w4[27:0] : w4[29:2];
        w1 = lzc_lo[0] ? w2[26:0] : w2[27:1];
        for (int j = 0; j < 15; j++) begin
          st_m[j] = v_sh[9 + j] & (lzc_lo <= 4'(14 - j));
        end

        unique case (ln_fp_fmt_q[4])
          FP_FMT_H:    begin emin_s = -10'sd14;  norm_sh_s = 10'sd14; end
          FP_FMT_BF16: begin emin_s = -10'sd126; norm_sh_s = 10'sd17; end
          default:     begin emin_s = -10'sd126; norm_sh_s = 10'sd1;  end
        endcase

        exp_fin_s       = is_fma4 ? ((f4_ts_q + 10'sd1) - $signed({4'd0, lzc_hi, lzc_lo})) : f4_ts_q;
        d_emin_s        = exp_fin_s - emin_s;
        f5_exact_zero_c = !f4_sp_q && is_fma4 && !(|nz16) && !f4_st_q;
        f5_is_tiny_c    = d_emin_s[9];
        sh_tiny_s       = (emin_s - exp_fin_s) + norm_sh_s;
        sh_use_s        = f5_is_tiny_c ? sh_tiny_s : norm_sh_s;
        f5_sh_ovf_c     = f5_is_tiny_c && (sh_tiny_s >= 10'sd27);
        f5_sh_use_c     = sh_use_s[4:0];
        f5_d_emin_c     = d_emin_s;
        f5_sig27_c      = f4_sp_q ? f4_sum_q[26:0] : (is_fma4 ? w1 : f4_sum_q[50:24]);
        f5_sp_hi5_c     = f4_sum_q[31:27];
        f5_st_c         = f4_st_q | (is_fma4 && ((|v_sh[8:0]) || (|st_m)));
      end

      logic [26:0]       f5_sig27_q;
      logic [4:0]        f5_sp_hi5_q, f5_sh_use_q;
      // 4-way split Stage-1 shift controls (`sh_lo`, `sh43_mid`, `sh43_st`, `sh_hi` -> EVERY FF bit FO <= 12, ZERO clkdlybuf!)
      (* keep *) logic [4:0] f5_sh_hi_q;
      (* keep *) logic [1:0] f5_sh43_mid_q, f5_sh43_st_q;
      logic signed [9:0] f5_d_emin_q;
      logic              f5_st_q, f5_is_tiny_q, f5_sh_ovf_q;
      logic              f5_sign_q, f5_eff_sub_q, f5_exact_zero_q, f5_sp_q, f5_sp_nv_q;

      always_ff @(posedge clk_i) begin : fe_sh_hi_ff
        if (rst_i || flush_i) begin
          f5_sh_hi_q    <= 5'd0;
          f5_sh43_mid_q <= 2'd0;
          f5_sh43_st_q  <= 2'd3;
        end else begin
          if (fp32_v_q[4])                f5_sh_hi_q    <= f5_sh_use_c;
          if (fp32_v_q[4] || fp32_v_q[5]) f5_sh43_mid_q <= f5_sh_use_c[4:3];
          if (fp32_v_q[4] || fp32_v_q[6]) f5_sh43_st_q  <= ~f5_sh_use_c[4:3];
        end
      end

      // ---- F6 combinational (Compact 27b Denorm Shift + Speculative q24+1 Round/Pack -> F6 Reg!)
      //   Registering F6 isolates round/pack from retire/FIFO AND lets (ln==0, fe==0) share
      //   `fp32_round_pack_p2` with `g_aux_fp32_only` in MODE=0 while keeping `rshift27` unshared
      //   (breaks STA false path `a32_fmt_rnd_n_q -> rshift27 -> round_pack_p2` -> -2.7 ns Sky130HD!).
      logic [31:0] f6_bits_c;
      logic [4:0]  f6_flags_c;
      fp32_res_t   fe_rnd_out_c;
      always_comb begin : fe_s6_round_pack
        /* verilator lint_off UNUSEDSIGNAL */
        logic [27:0]       sh_raw;
        /* verilator lint_on UNUSEDSIGNAL */
        fp32_res_t         rnd_v;
        logic              z_sgn;
        logic              rnd_sgn_in, rnd_tiny_in, rnd_g_in, rnd_rb_in, rnd_sb_in;
        logic signed [9:0] rnd_demin_in;
        logic [23:0]       rnd_q24_in;
        logic [1:0]        rnd_fmt_in;
        logic [2:0]        rnd_rm_in;

        sh_raw = fp32_rshift27_sticky(f5_sig27_q, f5_sh_use_q, f5_sh43_mid_q, (~f5_sh43_st_q), f5_sh_hi_q, f5_sh_ovf_q);

        if ((VEC_FP64_MODE == 0) && (ln == 0) && (fe == 0)) begin
          rnd_sgn_in   = aux_busy_rnd_c ? a32_sh_rnd_sign_c  : f5_sign_q;
          rnd_demin_in = aux_busy_rnd_c ? a32_sh_rnd_demin_c : f5_d_emin_q;
          rnd_tiny_in  = aux_busy_rnd_c ? a32_sh_rnd_tiny_c  : f5_is_tiny_q;
          rnd_q24_in   = aux_busy_rnd_c ? a32_sh_rnd_q24_c   : sh_raw[25:2];
          rnd_g_in     = aux_busy_rnd_c ? a32_sh_rnd_g_c     : sh_raw[1];
          rnd_rb_in    = aux_busy_rnd_c ? a32_sh_rnd_rb_c    : sh_raw[0];
          rnd_sb_in    = aux_busy_rnd_c ? a32_sh_rnd_sb_c    : (f5_st_q | sh_raw[27]);
          rnd_fmt_in   = aux_busy_rnd_c ? a32_sh_rnd_fmt_c   : ln_fp_fmt_q[5];
          rnd_rm_in    = aux_busy_rnd_c ? a32_sh_rnd_rm_c    : ln_fp_rm_q[5];
        end else begin
          rnd_sgn_in   = f5_sign_q;
          rnd_demin_in = f5_d_emin_q;
          rnd_tiny_in  = f5_is_tiny_q;
          rnd_q24_in   = sh_raw[25:2];
          rnd_g_in     = sh_raw[1];
          rnd_rb_in    = sh_raw[0];
          rnd_sb_in    = f5_st_q | sh_raw[27];
          rnd_fmt_in   = ln_fp_fmt_q[5];
          rnd_rm_in    = ln_fp_rm_q[5];
        end
        rnd_v        = fp32_round_pack_p2(rnd_sgn_in, rnd_demin_in, rnd_tiny_in,
                                          rnd_q24_in, rnd_g_in, rnd_rb_in, rnd_sb_in,
                                          rnd_fmt_in, rnd_rm_in);
        fe_rnd_out_c = rnd_v;
        z_sgn        = f5_eff_sub_q ? (ln_fp_rm_q[5] == mosaic_pkg::FP_RM_RDN) : f5_sign_q;

        if (f5_sp_q) begin
          f6_bits_c  = {f5_sp_hi5_q, f5_sig27_q};
          f6_flags_c = {f5_sp_nv_q, 4'b0000};
        end else if (f5_exact_zero_q) begin
          f6_bits_c  = fp32_zero(z_sgn, ln_fp_fmt_q[5]);
          f6_flags_c = 5'd0;
        end else begin
          f6_bits_c  = rnd_v.bits;
          f6_flags_c = rnd_v.flags;
        end
      end

      if ((ln == 0) && (fe == 0)) begin : g_share_a32_out
        assign a32_sh_unp_out_c = fe_ua_out_c;
        assign a32_sh_rnd_out_c = fe_rnd_out_c;
      end else begin : g_no_share_a32_out
        /* verilator lint_off UNUSEDSIGNAL */
        logic unused_fe_sh_c;
        assign unused_fe_sh_c = (^fe_ua_out_c) ^ (^fe_rnd_out_c);
        /* verilator lint_on UNUSEDSIGNAL */
      end

      // Free-running ZERO-STALL datapath FFs for element `fe` (ZERO if(en) -> pure dfxtp_1 / DFF_X1!)
      always_ff @(posedge clk_i) begin : fe_dp_ff
        f1_ep_base_q    <= f1_ep_base_c;
        f1_uc_exp_q     <= f1_uc_exp_c;
        f1_ua_mant_q    <= f1_ua_mant_c;
        f1_ub_mant_q    <= f1_ub_mant_c;
        f1_uc_mant_q    <= f1_uc_mant_c;
        f1_sp_q         <= f1_sp_c;
        f1_sp_nv_q      <= f1_sp_nv_c;
        f1_p_sign_q     <= f1_p_sign_c;
        f1_c_sign_q     <= f1_c_sign_c;
        f1_c_zero_q     <= f1_c_zero_c;

        f2_ep_base_q    <= f2_ep_base_c;
        f2_ediff0_q     <= f2_ediff0_c;
        f2_ec_q         <= f1_sp_q ? $signed({2'b00, f1_ub_mant_q[7:0]}) : f1_uc_exp_q;
        f2_mc_q         <= f2_mc_c;
        f2_sp_q         <= f1_sp_q;
        f2_sp_nv_q      <= f1_sp_nv_q;
        f2_p_sign_q     <= f1_p_sign_q;
        f2_c_sign_q     <= f1_c_sign_q;
        f2_c_zero_q     <= f1_c_zero_q;

        f3_pa_q         <= f3_pa_c;
        f3_mc_q         <= f2_mc_q;
        f3_ptop_q       <= f3_ptop_c;
        f3_eq_q         <= f3_eq_c;
        f3_shovf_q      <= f3_shovf_c;
        f3_sh_q         <= f3_sh_c;
        f3_ts_q         <= f3_ts_c;
        f3_sp_q         <= f2_sp_q;
        f3_sp_nv_q      <= f2_sp_nv_q;
        f3_p_sign_q     <= f2_p_sign_q;
        f3_c_sign_q     <= f2_c_sign_q;

        f4_sum_q        <= f4_sum_c;
        f4_st_q         <= f4_st_c;
        f4_sign_q       <= f4_sign_c;
        f4_eff_sub_q    <= f4_eff_sub_c;
        f4_ts_q         <= f3_ts_q;
        f4_sp_q         <= f3_sp_q;
        f4_sp_nv_q      <= f3_sp_nv_q;

        f5_sig27_q      <= f5_sig27_c;
        f5_sp_hi5_q     <= f5_sp_hi5_c;
        f5_sh_use_q     <= f5_sh_use_c;
        f5_d_emin_q     <= f5_d_emin_c;
        f5_st_q         <= f5_st_c;
        f5_is_tiny_q    <= f5_is_tiny_c;
        f5_sh_ovf_q     <= f5_sh_ovf_c;
        f5_sign_q       <= f4_sign_q;
        f5_eff_sub_q    <= f4_eff_sub_q;
        f5_exact_zero_q <= f5_exact_zero_c;
        f5_sp_q         <= f4_sp_q;
        f5_sp_nv_q      <= f4_sp_nv_q;

        fp32_f6_bits_q[fe]  <= f6_bits_c;
        fp32_f6_flags_q[fe] <= f6_flags_c;
      end
    end

    // ---- Native FP32/FP16/BF16 Retirement Merge (1-level 3:1 mux on registered F6 bits & F0 predicates!)
    always_comb begin : ln_fp32_ret_comb
      logic [127:0] old_d, acc_d;
      logic [4:0]   beat_fl;
      logic [31:0]  el_out [4];

      // Rare undisturbed ops hold `sh_hold_vd_old_q` until F6 (deleting `ln_vd_pipe_q[3..6]`!)
      old_d   = sh_hold_vd_old_q[ln*128 +: 128];
      beat_fl = 5'd0;

      for (int fe = 0; fe < 4; fe++) begin
        logic [1:0]  psel;
        logic        is_act, m6_sew32, m6_beathi;
        logic [15:0] old_e16;
        logic [31:0] old_e;

        m6_sew32  = (fe < 2) ? (ln_fp32_m6_sew32_q[0]  ^ LN_INV) : (ln_fp32_m6_sew32_q[1]  ^ (!LN_INV));
        m6_beathi = (fe < 2) ? (ln_fp32_m6_beathi_q[0] ^ LN_INV) : (ln_fp32_m6_beathi_q[1] ^ (!LN_INV));
        is_act    = ln_fp_pred_q[6][fe*3];
        psel      = ln_fp_pred_q[6][fe*3 + 1 +: 2];
        if (is_act) beat_fl = beat_fl | fp32_f6_flags_q[fe];

        old_e16 = m6_beathi ? old_d[(fe + 4)*16 +: 16] : old_d[fe*16 +: 16];
        old_e   = m6_sew32  ? old_d[fe*32 +: 32] : {16'd0, old_e16};
        unique case (psel)
          2'd1:    el_out[fe] = old_e;
          2'd2:    el_out[fe] = 32'hFFFF_FFFF;
          default: el_out[fe] = fp32_f6_bits_q[fe];
        endcase
      end

      begin
        logic s32_h0, bh_h0, s32_h1, bh_h1;
        s32_h0 = ln_fp32_m6_sew32_q[0]  ^ LN_INV;
        bh_h0  = ln_fp32_m6_beathi_q[0] ^ LN_INV;
        s32_h1 = ln_fp32_m6_sew32_q[1]  ^ (!LN_INV);
        bh_h1  = ln_fp32_m6_beathi_q[1] ^ (!LN_INV);
        if (s32_h0)     acc_d[63:0]   = {el_out[1], el_out[0]};
        else if (bh_h0) acc_d[63:0]   = fp32_acc_lo_q[ln];
        else            acc_d[63:0]   = {el_out[3][15:0], el_out[2][15:0], el_out[1][15:0], el_out[0][15:0]};
        if (s32_h1)     acc_d[127:64] = {el_out[3], el_out[2]};
        else if (bh_h1) acc_d[127:64] = {el_out[3][15:0], el_out[2][15:0], el_out[1][15:0], el_out[0][15:0]};
        else            acc_d[127:64] = old_d[127:64];
      end

      fp32_ret_data_c[ln*128 +: 128] = acc_d;
      fp32_ret_flags_v[ln]           = beat_fl;
    end
  end

  // Combine per-lane native FP32/16/BF16 flags
  logic [4:0] fp32_ret_flags_comb_c;
  always_comb begin : fp32_flags_reduce
    fp32_ret_flags_comb_c = fp32_m_q[6].beat_hi ? fp32_acc_flags_q : 5'd0;
    for (int ln = 0; ln < VPU_LANES; ln++) begin
      fp32_ret_flags_comb_c = fp32_ret_flags_comb_c | fp32_ret_flags_v[ln];
    end
  end

  // ==========================================================================
  // 6. Unified 1x-per-VPU Shared FP-AUX Engine
  //    * VEC_FP64_MODE == 1: Compact 1x 53-bit Shared Engine (1x 18x18 mul +
  //      split 54b CPA + 108b align + 32b LZC + 57b restoring DIV/SQRT + unified
  //      4-fmt rounder w/ ROD) serving BOTH SEW=64 FP64 & FP32/16/BF16 FDS!
  //    * VEC_FP64_MODE == 0: Ultra-lean 1x 27-bit Shared FP32/16/BF16 FDS Engine
  //      ONLY (ZERO FP64 hardware synthesized; SEW=64 FP ops trap cleanly!).
  // ==========================================================================
  if (VEC_FP64_MODE == 1) begin : g_aux_fp64_unified
    typedef struct packed {
      logic               sign;
      logic               is_zero;
      logic               is_sub;
      logic               is_inf;
      logic               is_nan;
      logic               is_snan;
      logic signed [12:0] exp;
      logic [52:0]        mant; // normalized leading 1 at bit 52 across ALL 4 formats!
    } aux_unp_t;

    function automatic logic [63:0] aux_canon_nan(input logic [1:0] fmt);
      unique case (fmt)
        FP_FMT_D:    return 64'h7FF8_0000_0000_0000;
        FP_FMT_H:    return 64'h0000_0000_0000_7E00;
        FP_FMT_BF16: return 64'h0000_0000_0000_7FC0;
        default:     return 64'h0000_0000_7FC0_0000;
      endcase
    endfunction

    function automatic logic [63:0] aux_inf(input logic s, input logic [1:0] fmt);
      unique case (fmt)
        FP_FMT_D:    return {s, 11'h7FF, 52'd0};
        FP_FMT_H:    return {48'd0, s, 5'h1F, 10'd0};
        FP_FMT_BF16: return {48'd0, s, 8'hFF,  7'd0};
        default:     return {32'd0, s, 8'hFF, 23'd0};
      endcase
    endfunction

    function automatic logic [63:0] aux_max(input logic s, input logic [1:0] fmt);
      unique case (fmt)
        FP_FMT_D:    return {s, 11'h7FE, 52'hF_FFFF_FFFF_FFFF};
        FP_FMT_H:    return {48'd0, s, 5'h1E, 10'h3FF};
        FP_FMT_BF16: return {48'd0, s, 8'hFE,  7'h7F};
        default:     return {32'd0, s, 8'hFE, 23'h7F_FFFF};
      endcase
    endfunction

    function automatic logic [63:0] aux_zero(input logic s, input logic [1:0] fmt);
      unique case (fmt)
        FP_FMT_D:    return {s, 63'd0};
        FP_FMT_S:    return {32'd0, s, 31'd0};
        default:     return {48'd0, s, 15'd0};
      endcase
    endfunction

    // ONE time-multiplexed 4-format unpacker with Parallel 7x8-bit Chunk LZC (ECE 551/552):
    //   - Bottleneck (V5 Sky130HD): 6-stage serial 52-bit shift/LZC hit 7.46 ns (`aux_st_q -> aux_ua_q`).
    //   - Fix: Parallel 7x8-bit chunk non-zero scan + 8b coarse / 4-2-1 fine shift cuts ~6 gate levels.
    function automatic aux_unp_t aux_unpack64(input logic [63:0] bits,
                                              input logic [1:0]  fmt);
      aux_unp_t           u;
      logic [10:0]        exp_raw, exp_max;
      logic signed [12:0] bias_s;
      logic [51:0]        frac, s8, s4, s2, s1;
      logic               frac_z, h4, h2, h1;
      logic [6:1]         nz8;
      logic [6:0]         c8_hi;
      logic [2:0]         c4_hi, lz_hi, lz_lo;
      logic [5:0]         lz;
      begin
        u = '0;
        unique case (fmt)
          FP_FMT_D: begin
            u.sign  = bits[63];
            exp_raw = bits[62:52];
            exp_max = 11'd2047;
            bias_s  = 13'sd1023;
            frac    = bits[51:0];
          end
          FP_FMT_H: begin
            u.sign  = bits[15];
            exp_raw = {6'd0, bits[14:10]};
            exp_max = 11'd31;
            bias_s  = 13'sd15;
            frac    = {bits[9:0], 42'd0};
          end
          FP_FMT_BF16: begin
            u.sign  = bits[15];
            exp_raw = {3'd0, bits[14:7]};
            exp_max = 11'd255;
            bias_s  = 13'sd127;
            frac    = {bits[6:0], 45'd0};
          end
          default: begin // FP_FMT_S
            u.sign  = bits[31];
            exp_raw = {3'd0, bits[30:23]};
            exp_max = 11'd255;
            bias_s  = 13'sd127;
            frac    = {bits[22:0], 29'd0};
          end
        endcase
        frac_z    = (frac == 52'd0);
        u.is_zero = (exp_raw == 11'd0) && frac_z;
        u.is_sub  = (exp_raw == 11'd0) && !frac_z;
        u.is_inf  = (exp_raw == exp_max) && frac_z;
        u.is_nan  = (exp_raw == exp_max) && !frac_z;
        u.is_snan = u.is_nan && !frac[51];

        nz8[6] = |frac[51:44];
        nz8[5] = |frac[43:36];
        nz8[4] = |frac[35:28];
        nz8[3] = |frac[27:20];
        nz8[2] = |frac[19:12];
        nz8[1] = |frac[11:4];
        if      (nz8[6]) begin lz_hi = 3'd0; c8_hi = frac[51:45];      s8 = frac; end
        else if (nz8[5]) begin lz_hi = 3'd1; c8_hi = frac[43:37];      s8 = {frac[43:0], 8'd0};  end
        else if (nz8[4]) begin lz_hi = 3'd2; c8_hi = frac[35:29];      s8 = {frac[35:0], 16'd0}; end
        else if (nz8[3]) begin lz_hi = 3'd3; c8_hi = frac[27:21];      s8 = {frac[27:0], 24'd0}; end
        else if (nz8[2]) begin lz_hi = 3'd4; c8_hi = frac[19:13];      s8 = {frac[19:0], 32'd0}; end
        else if (nz8[1]) begin lz_hi = 3'd5; c8_hi = frac[11:5];       s8 = {frac[11:0], 40'd0}; end
        else             begin lz_hi = 3'd6; c8_hi = {frac[3:0], 3'b0}; s8 = {frac[3:0],  48'd0}; end

        h4    = |c8_hi[6:3]; c4_hi = h4 ? c8_hi[6:4] : c8_hi[2:0];
        h2    = |c4_hi[2:1]; h1    = h2 ? c4_hi[2]   : c4_hi[0];
        lz_lo = {!h4, !h2, !h1};
        lz    = {lz_hi, lz_lo};

        s4 = lz_lo[2] ? {s8[47:0], 4'd0} : s8;
        s2 = lz_lo[1] ? {s4[49:0], 2'd0} : s4;
        s1 = lz_lo[0] ? {s2[50:0], 1'd0} : s2;

        if (u.is_zero) begin
          u.exp  = 13'sd0;
          u.mant = 53'd0;
        end else begin
          u.exp  = (u.is_sub ? (-$signed({7'd0, lz})) : $signed({2'b00, exp_raw})) - bias_s;
          u.mant = u.is_sub ? {s1, 1'b0} : {1'b1, frac};
        end
        return u;
      end
    endfunction

    typedef enum logic [4:0] {
      AUX_IDLE        = 5'd0,
      AUX_EXT         = 5'd1,
      AUX_UNP_A       = 5'd2,
      AUX_UNP_B       = 5'd3,
      AUX_UNP_C       = 5'd4,
      AUX_DEC         = 5'd5,
      AUX_MUL         = 5'd6,
      AUX_MUL_CPA_LO  = 5'd7,
      AUX_MUL_CPA_HI  = 5'd8,
      AUX_FMA_ALIGN1  = 5'd9,
      AUX_FMA_ALIGN2  = 5'd10,
      AUX_FMA_ADD_LO  = 5'd11,
      AUX_FMA_ADD_HI  = 5'd12,
      AUX_NORM_COARSE = 5'd13,
      AUX_NORM_FINE   = 5'd14,
      AUX_DS_STEP     = 5'd15,
      AUX_FI1         = 5'd16,
      AUX_FI2         = 5'd17,
      AUX_RND1        = 5'd18,
      AUX_RND2        = 5'd19,
      AUX_PACK        = 5'd20,
      AUX_RET         = 5'd21
    } aux_st_e;

    // Resettable FSM & decoded control registers (per-slice `aux_elem_pack_d_q` & dedicated `aux_elem_old_q` keep FO <= 70!)
    aux_st_e    aux_st_q;
    logic       aux_busy_q;
    logic [3:0] aux_elem_q, aux_last_elem_q;
    (* keep *) logic [3:0]             aux_elem_ext_q, aux_elem_old_q, aux_elem_pack_n_q;
    (* keep *) logic [3:0]             aux_elem_pack_d_q [VPU_LANES*2];
    (* keep *) logic                   aux_pa105_ep_q;
    (* keep *) logic [7:0]             aux_pa105_q;
    logic [5:0] aux_iter_q;
    logic [5:0] aux_op_q;
    logic [2:0] aux_rm_q;
    logic [1:0] aux_src_a_fmt_q, aux_src_b_fmt_q, aux_src_c_fmt_q, aux_dst_fmt_q;
    // Split format/sqrt/fi1-shift copies with distinct benign ENs (caps Sky130HD FO <= 16, ZERO clkdlybuf!)
    (* keep *) logic [1:0] aux_dst_fmt_fi_n_q, aux_dst_fmt_rnd_n_q, aux_dst_fmt_est_n_q;
    (* keep *) logic [1:0] aux_dst_fmt_sh_q, aux_dst_fmt_pack_q, aux_dst_fmt_fast_q;
    logic       aux_is_fp64_q, aux_is_wide32_q, aux_is_wcvt_q, aux_is_narrow_q, aux_is_rod_q;
    logic       aux_is_cmp_q, aux_cmp_inv_q, aux_is_sgn_q;
    logic       aux_is_addsub_q, aux_is_mul_q, aux_neg_p_q, aux_neg_c_q;
    logic       aux_is_fast_q, aux_is_est_cls_q, aux_is_div_q, aux_is_sqrt_q;
    // Split `aux_ua_q.sign` into 3 unmergeable 1b FFs (`aux_ua_q.sign`, `est_n`, `oth` -> kills 2x clkdlybuf = -1.58 ns Sky130HD!)
    (* keep *) logic       aux_ua_sign_est_n_q, aux_ua_sign_oth_q;
    (* keep *) logic       aux_is_fast_hi_n_q, aux_is_est_cls_hi_n_q;
    (* keep *) logic [3:0] aux_sqrt_r_q, aux_sqrt_t_n_q;
    (* keep *) logic [3:0] aux_fi1_shl_q [4];
    // Split `aux_ua_q.exp[0]` (SQRT 54b mux) & pre-register `AUX_FI1` right-shift (kills 101-load 2.54 ns edfxtp_1!)
    (* keep *) logic [3:0] aux_ua_exp0_sq_q;
    (* keep *) logic [5:0] aux_fi1_shr_q;
    (* keep *) logic       aux_fi1_shr_ovf_q;
    // Pre-registered 8x14-mux `aux_add54_lo_q` (kills 108-mux 4-buffer 1.63 ns tree in front of 54b CPA!)
    (* keep *) logic [7:0] aux_add54_lo_q;
    logic       aux_is_cvt_fi_q, aux_is_cvt_if_q, aux_is_cvt_ff_q;
    logic       aux_need_b_q, aux_need_c_q;
    logic [4:0] aux_acc_flags_q;

    // Pre-registered 1-cycle-early keep-protected AUX datapath write-enables:
    //   - Bottleneck (V3/V11 Sky130HD): Multi-state `unique case (aux_st_q)` inside `aux_dp_ff`
    //     synthesized high-fanout combinational DE gates (a2111oi_0 = 10.79 ns -> aux_res/ps/pc/exp).
    //   - Fix: Compute `aux_st_next_c`/`aux_iter_next_c` combinationally and register 1-bit
    //     `(* keep *)` enable FFs (<=72 FFs/enable, including `aux_exp_we_q`) in `aux_ctrl_ff`,
    //     turning every bulk datapath edfxtp_1/DE pin into a direct FF->DE wire with ZERO extra cycles.
    (* keep *) logic [2:0]             aux_ext_we_q;
    (* keep *) logic                   aux_ua_we_q, aux_ub_we_q, aux_uc_we_q;
    (* keep *) logic                   aux_mul_we_q, aux_res_we_q, aux_sig56_we_q, aux_exp_we_q;
    (* keep *) logic                   aux_ps_lo_we_q, aux_ps_hi_we_q;
    (* keep *) logic                   aux_pc_lo_we_q, aux_pc_hi_we_q;
    (* keep *) logic [VPU_LANES*2-1:0] aux_acc_we_q;

    // Clock-only bulk datapath registers (shared across MUL/FMA/DIV/SQRT/CVT/RND; packs in-place into sh_hold_vd_old_q!)
    logic [63:0]        aux_raw_a_q, aux_raw_b_q, aux_raw_c_q;
    aux_unp_t           aux_ua_q;
    /* verilator lint_off UNUSEDSIGNAL */
    aux_unp_t           aux_ub_q, aux_uc_q;
    /* verilator lint_on UNUSEDSIGNAL */
    // 2-Stage Split 18x18 Radix-4 Booth CSA regs (c[0]==0 always -> 71 FFs; eliminates 7.09 ns Sky130HD $mul wall!)
    logic [35:0]        aux_p36_s_q;
    logic [34:0]        aux_p36_c_q;
    logic [2:0]         aux_sh_idx_q;
    logic [109:0]       aux_ps_q; // Mul S | FMA op_a/sum | SQRT rad110 | FI q64 | RND q53
    logic [112:0]       aux_pc_q; // Mul C | FMA op_b     | DS {rem57,q56}
    logic [55:0]        aux_sig56_q;
    logic signed [12:0] aux_exp_q;
    // Split shift-amount & FI/RND flag FFs out of aux_pc_q[3:0] (kills Sky130HD edfxtp_1 FO=165..176!)
    (* keep *) logic [6:0] aux_sh_lo_q, aux_sh_hi_n_q;
    logic               aux_shovf_q, aux_cry_q, aux_sticky_q;
    (* keep *) logic    aux_fi2_ovf_q, aux_rnd2_tiny_q;
    logic [2:0]         aux_rnd2_grs_q;
    logic               aux_p_sign_q, aux_c_sign_q, aux_sign_q, aux_eff_sub_q;
    logic [63:0]        aux_res_bits_q;
    logic [4:0]         aux_res_flags_q;
    logic [MASK_W-1:0]  aux_acc_mask_q;

    assign aux_busy_c        = aux_busy_q;
    assign aux_busy_unp_c    = 3'd0;
    assign aux_busy_rnd_c    = 1'b0;
    assign aux_iss_fire_c    = (aux_st_q == AUX_PACK) && !flush_i;
    assign aux_ret_fire_c    = (aux_st_q == AUX_RET) && !flush_i;
    assign aux_ret_is_mask_c = aux_is_cmp_q && !sh_hold_meta_q.is_wasm;
    assign aux_ret_wr_vrf_c  = sh_hold_meta_q.use_vrf;
    assign aux_ret_tag_c     = sh_hold_meta_q.tag;
    assign aux_ret_vd_c      = sh_hold_meta_q.vd;
    assign aux_lat_c         = 8'd14;

    // ---- Helper: Static element extraction (ZERO $shiftx!)
    logic [63:0] aux_ext_a_c, aux_ext_b_c, aux_ext_c_c;
    always_comb begin : aux_ext_comb
      logic [127:0] ln_vs2, ln_vs1, ln_vd;
      logic [63:0]  e_vs2, e_vs1, e_vd;
      logic         ln_sel;
      logic [2:0]   el_loc;

      if (aux_is_fp64_q) begin
        ln_sel = (VPU_LANES == 2) ? aux_elem_ext_q[1] : 1'b0;
        el_loc = {2'd0, aux_elem_ext_q[0]};
      end else if (aux_src_a_fmt_q == FP_FMT_S) begin
        ln_sel = (VPU_LANES == 2) ? aux_elem_ext_q[2] : 1'b0;
        el_loc = {1'b0, aux_elem_ext_q[1:0]};
      end else begin
        ln_sel = (VPU_LANES == 2) ? aux_elem_ext_q[3] : 1'b0;
        el_loc = aux_elem_ext_q[2:0];
      end

      ln_vs2 = (VPU_LANES == 2 && ln_sel) ? sh_hold_vs2_q[DATA_W-1 -: 128]    : sh_hold_vs2_q[127:0];
      ln_vs1 = (VPU_LANES == 2 && ln_sel) ? sh_hold_vs1_q[DATA_W-1 -: 128]    : sh_hold_vs1_q[127:0];
      ln_vd  = (VPU_LANES == 2 && ln_sel) ? sh_hold_vd_old_q[DATA_W-1 -: 128] : sh_hold_vd_old_q[127:0];

      if (aux_is_wide32_q) begin
        e_vs2 = (sh_hold_meta_q.form == 2'd3)
                ? (el_loc[0] ? ln_vs2[127:64] : ln_vs2[63:0])
                : {32'd0, (el_loc[0] ? ln_vs2[63:32] : ln_vs2[31:0])};
        e_vs1 = {32'd0, (el_loc[0] ? ln_vs1[63:32] : ln_vs1[31:0])};
        e_vd  = el_loc[0] ? ln_vd[127:64] : ln_vd[63:0];
      end else if (aux_is_wcvt_q) begin
        e_vs2 = {32'd0, (el_loc[0] ? ln_vs2[63:32] : ln_vs2[31:0])};
        e_vs1 = 64'd0;
        e_vd  = 64'd0;
      end else if (aux_is_fp64_q) begin
        e_vs2 = el_loc[0] ? ln_vs2[127:64] : ln_vs2[63:0];
        e_vs1 = el_loc[0] ? ln_vs1[127:64] : ln_vs1[63:0];
        e_vd  = el_loc[0] ? ln_vd[127:64]  : ln_vd[63:0];
      end else if (aux_src_a_fmt_q == FP_FMT_S) begin
        unique case (el_loc[1:0])
          2'd0: begin e_vs2 = {32'd0, ln_vs2[31:0]};   e_vs1 = {32'd0, ln_vs1[31:0]};   end
          2'd1: begin e_vs2 = {32'd0, ln_vs2[63:32]};  e_vs1 = {32'd0, ln_vs1[63:32]};  end
          2'd2: begin e_vs2 = {32'd0, ln_vs2[95:64]};  e_vs1 = {32'd0, ln_vs1[95:64]};  end
          2'd3: begin e_vs2 = {32'd0, ln_vs2[127:96]}; e_vs1 = {32'd0, ln_vs1[127:96]}; end
        endcase
        e_vd = 64'd0;
      end else begin
        unique case (el_loc)
          3'd0: begin e_vs2 = {48'd0, ln_vs2[15:0]};    e_vs1 = {48'd0, ln_vs1[15:0]};    end
          3'd1: begin e_vs2 = {48'd0, ln_vs2[31:16]};   e_vs1 = {48'd0, ln_vs1[31:16]};   end
          3'd2: begin e_vs2 = {48'd0, ln_vs2[47:32]};   e_vs1 = {48'd0, ln_vs1[47:32]};   end
          3'd3: begin e_vs2 = {48'd0, ln_vs2[63:48]};   e_vs1 = {48'd0, ln_vs1[63:48]};   end
          3'd4: begin e_vs2 = {48'd0, ln_vs2[79:64]};   e_vs1 = {48'd0, ln_vs1[79:64]};   end
          3'd5: begin e_vs2 = {48'd0, ln_vs2[95:80]};   e_vs1 = {48'd0, ln_vs1[95:80]};   end
          3'd6: begin e_vs2 = {48'd0, ln_vs2[111:96]};  e_vs1 = {48'd0, ln_vs1[111:96]};  end
          3'd7: begin e_vs2 = {48'd0, ln_vs2[127:112]}; e_vs1 = {48'd0, ln_vs1[127:112]}; end
        endcase
        e_vd = 64'd0;
      end

      aux_ext_c_c = 64'd0;
      case (aux_op_q)
        VFOP_ADD, VFOP_SUB, VFOP_WFADD, VFOP_WFSUB: begin
          aux_ext_a_c = e_vs2; aux_ext_b_c = 64'd0; aux_ext_c_c = e_vs1;
        end
        VFOP_RSUB: begin
          aux_ext_a_c = e_vs1; aux_ext_b_c = 64'd0; aux_ext_c_c = e_vs2;
        end
        VFOP_MACC, VFOP_NMACC, VFOP_MSAC, VFOP_NMSAC,
        VFOP_WFMACC, VFOP_WFNMACC, VFOP_WFMSAC, VFOP_WFNMSAC: begin
          aux_ext_a_c = e_vs1; aux_ext_b_c = e_vs2; aux_ext_c_c = e_vd;
        end
        VFOP_MADD, VFOP_NMADD, VFOP_MSUB, VFOP_NMSUB: begin
          aux_ext_a_c = e_vs1; aux_ext_b_c = e_vd;  aux_ext_c_c = e_vs2;
        end
        VFOP_RDIV, VFOP_MFGT, VFOP_MFGE: begin
          aux_ext_a_c = e_vs1; aux_ext_b_c = e_vs2;
        end
        default: begin
          aux_ext_a_c = e_vs2; aux_ext_b_c = e_vs1;
        end
      endcase
    end

    // ---- Shared time-multiplexed unpack input mux (reads ONLY registered raw_a/b/c!)
    logic [63:0] aux_unp_raw_c;
    logic [1:0]  aux_unp_fmt_c;
    aux_unp_t    aux_unp_out_c;
    always_comb begin : aux_unp_mux
      if (aux_st_q == AUX_UNP_B) begin
        aux_unp_raw_c = aux_raw_b_q; aux_unp_fmt_c = aux_src_b_fmt_q;
      end else if (aux_st_q == AUX_UNP_C) begin
        aux_unp_raw_c = aux_raw_c_q; aux_unp_fmt_c = aux_src_c_fmt_q;
      end else begin
        aux_unp_raw_c = aux_raw_a_q; aux_unp_fmt_c = aux_src_a_fmt_q;
      end
      aux_unp_out_c = aux_unpack64(aux_unp_raw_c, aux_unp_fmt_c);
    end

    // ---- CVT_IF integer abs prep (runs during AUX_UNP_A, feeds AUX_NORM_COARSE!)
    logic [63:0] aux_if_mag_c;
    logic        aux_if_sgn_c, aux_if_zero_c;
    always_comb begin : aux_if_prep
      logic [63:0] i64;
      unique case (aux_dst_fmt_q)
        FP_FMT_D: i64 = aux_raw_a_q;
        FP_FMT_S: i64 = aux_is_sgn_q ? {{32{aux_raw_a_q[31]}}, aux_raw_a_q[31:0]} : {32'd0, aux_raw_a_q[31:0]};
        default:  i64 = aux_is_sgn_q ? {{48{aux_raw_a_q[15]}}, aux_raw_a_q[15:0]} : {48'd0, aux_raw_a_q[15:0]};
      endcase
      aux_if_sgn_c  = aux_is_sgn_q && i64[63];
      aux_if_zero_c = (i64 == 64'd0);
      aux_if_mag_c  = aux_if_sgn_c ? ((~i64) + 64'd1) : i64;
    end

    // ---- Shared 56-bit right-shifter (serves BOTH AUX_FI1 AND AUX_RND1!)
    logic [55:0] aux_sh56_in_c;
    logic [5:0]  aux_sh56_amt_c;
    logic        aux_sh56_ovf_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [56:0] aux_sh56_out_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        aux_rnd_tiny_c;
    logic signed [12:0] aux_rnd_ebase_c;
    always_comb begin : aux_sh56_shared
      logic signed [12:0] emin_s, norm_sh_s, d_emin_s, sh_tiny_s;
      unique case (aux_dst_fmt_sh_q)
        FP_FMT_D:    begin emin_s = -13'sd1022; norm_sh_s = 13'sd1;  end
        FP_FMT_H:    begin emin_s = -13'sd14;   norm_sh_s = 13'sd43; end
        FP_FMT_BF16: begin emin_s = -13'sd126;  norm_sh_s = 13'sd46; end
        default:     begin emin_s = -13'sd126;  norm_sh_s = 13'sd30; end
      endcase
      d_emin_s        = aux_exp_q - emin_s;
      aux_rnd_tiny_c  = d_emin_s[12];
      aux_rnd_ebase_c = d_emin_s + 13'sd1;
      sh_tiny_s       = (emin_s - aux_exp_q) + norm_sh_s;

      if (aux_st_q == AUX_FI1) begin
        aux_sh56_in_c  = {1'b0, aux_ua_q.mant, 2'b00};
        aux_sh56_amt_c = aux_fi1_shr_q;
        aux_sh56_ovf_c = aux_fi1_shr_ovf_q;
      end else begin
        aux_sh56_in_c  = aux_sig56_q;
        aux_sh56_amt_c = aux_rnd_tiny_c ? sh_tiny_s[5:0] : norm_sh_s[5:0];
        aux_sh56_ovf_c = aux_rnd_tiny_c && (sh_tiny_s >= 13'sd56);
      end
      aux_sh56_out_c = aux_rshift56_sticky(aux_sh56_in_c, aux_sh56_amt_c, aux_sh56_ovf_c);
    end

    // ---- AUX_DEC combinational: Fast Ops + Est/Class + DIV/SQRT Init + FMA Special Check
    logic [63:0] aux_dec_bits_c;
    logic [4:0]  aux_dec_flags_c;
    logic        aux_dec_done_c;      // jump directly to AUX_PACK
    logic        aux_dec_to_rnd_c;    // jump directly to AUX_RND1 (CVT_FF or zero-add bypass)
    logic [55:0] aux_dec_sig56_c;
    logic signed [12:0] aux_dec_exp_c;
    logic        aux_dec_sign_c, aux_dec_p_sign_c, aux_dec_c_sign_c;
    logic [109:0] aux_dec_rad_c;
    logic [56:0] aux_dec_rem_c;
    always_comb begin : aux_dec_comb
      logic [62:0]        ma, mb;
      logic               both_z, mag_lt, mag_eq, eq_v, lt_v, is_min;
      logic [9:0]         cls_m;
      logic [6:0]         sig7;
      logic               is_rec7, odd_e, rm_max_e;
      logic signed [12:0] bias_s, two_bias_s, onorm_s;
      /* verilator lint_off UNUSEDSIGNAL */
      logic signed [12:0] obias_s;
      /* verilator lint_on UNUSEDSIGNAL */
      logic               p_sgn, c_sgn, z_sgn, s_div;
      logic [111:0]       rad112;
      logic [63:0]        max_u, max_s, min_s;
      logic [63:0]        fast_bits_v, est_bits_v, other_bits_v;
      logic [4:0]         fast_flags_v, est_flags_v, other_flags_v;

      aux_dec_bits_c   = 64'd0;
      aux_dec_flags_c  = 5'd0;
      aux_dec_done_c   = 1'b0;
      aux_dec_to_rnd_c = 1'b0;
      aux_dec_sig56_c  = {aux_ua_q.mant, 3'b000};
      aux_dec_exp_c    = aux_ua_q.exp;
      aux_dec_sign_c   = aux_ua_q.sign;
      aux_dec_rad_c    = 110'd0;
      aux_dec_rem_c    = 57'd0;
      fast_bits_v      = 64'd0;
      est_bits_v       = 64'd0;
      other_bits_v     = 64'd0;
      fast_flags_v     = 5'd0;
      est_flags_v      = 5'd0;
      other_flags_v    = 5'd0;

      // Single 63-bit multi-format magnitude compare (serves FP64 + FP32/16/BF16 SGNJ/MIN/MAX/CMP!)
      unique case (aux_dst_fmt_fast_q)
        FP_FMT_D: begin ma = aux_raw_a_q[62:0];         mb = aux_raw_b_q[62:0];         end
        FP_FMT_S: begin ma = {32'd0, aux_raw_a_q[30:0]}; mb = {32'd0, aux_raw_b_q[30:0]}; end
        default:  begin ma = {48'd0, aux_raw_a_q[14:0]}; mb = {48'd0, aux_raw_b_q[14:0]}; end
      endcase
      both_z = aux_ua_q.is_zero && aux_ub_q.is_zero;
      mag_lt = (ma < mb);
      mag_eq = (ma == mb);
      eq_v   = both_z || ((aux_ua_q.sign == aux_ub_q.sign) && mag_eq);
      lt_v   = !both_z && ((aux_ua_q.sign != aux_ub_q.sign) ? aux_ua_q.sign : (aux_ua_q.sign ? (!mag_lt && !mag_eq) : mag_lt));

      p_sgn            = aux_ua_q.sign ^ (aux_is_addsub_q ? 1'b0 : aux_ub_q.sign) ^ aux_neg_p_q;
      c_sgn            = aux_is_mul_q ? p_sgn : (aux_uc_q.sign ^ aux_neg_c_q);
      z_sgn            = (p_sgn == c_sgn) ? p_sgn : (aux_rm_q == mosaic_pkg::FP_RM_RDN);
      s_div            = aux_ua_q.sign ^ aux_ub_q.sign;
      aux_dec_p_sign_c = p_sgn;
      aux_dec_c_sign_c = c_sgn;

      // Integer clamp constants for CVT_FI NaN/Inf
      unique case (aux_dst_fmt_fast_q)
        FP_FMT_D: begin max_u = 64'hFFFF_FFFF_FFFF_FFFF; max_s = 64'h7FFF_FFFF_FFFF_FFFF; min_s = 64'h8000_0000_0000_0000; end
        FP_FMT_S: begin max_u = 64'h0000_0000_FFFF_FFFF; max_s = 64'h0000_0000_7FFF_FFFF; min_s = 64'h0000_0000_8000_0000; end
        default:  begin max_u = 64'h0000_0000_0000_FFFF; max_s = 64'h0000_0000_0000_7FFF; min_s = 64'h0000_0000_0000_8000; end
      endcase

      // Parallel Fast / Est-Class / Special decode + split lo/hi 32b select (ECE 551/552 Logic Flattening):
      //   - Flattens nested priority chain & splits `aux_is_fast/est_cls` into lo/hi 32b FFs (FO <= 34!).
      begin
        logic s_new;
        s_new = (aux_op_q == VFOP_SGNJN) ? (~aux_ub_q.sign)
              : ((aux_op_q == VFOP_SGNJX) ? (aux_ua_q.sign ^ aux_ub_q.sign) : aux_ub_q.sign);
        case (aux_op_q)
          VFOP_SGNJ, VFOP_SGNJN, VFOP_SGNJX: begin
            unique case (aux_dst_fmt_fast_q)
              FP_FMT_D: fast_bits_v = {s_new, aux_raw_a_q[62:0]};
              FP_FMT_S: fast_bits_v = {32'd0, s_new, aux_raw_a_q[30:0]};
              default:  fast_bits_v = {48'd0, s_new, aux_raw_a_q[14:0]};
            endcase
          end
          VFOP_MIN, VFOP_MAX: begin
            is_min       = (aux_op_q == VFOP_MIN);
            fast_flags_v = {aux_ua_q.is_snan | aux_ub_q.is_snan, 4'b0000};
            if (aux_ua_q.is_nan && aux_ub_q.is_nan) fast_bits_v = aux_canon_nan(aux_dst_fmt_fast_q);
            else if (aux_ua_q.is_nan)               fast_bits_v = aux_raw_b_q;
            else if (aux_ub_q.is_nan)               fast_bits_v = aux_raw_a_q;
            else if (both_z)                        fast_bits_v = aux_zero(is_min ? (aux_ua_q.sign | aux_ub_q.sign) : (aux_ua_q.sign & aux_ub_q.sign), aux_dst_fmt_fast_q);
            else if (is_min)                        fast_bits_v = lt_v ? aux_raw_a_q : aux_raw_b_q;
            else                                    fast_bits_v = lt_v ? aux_raw_b_q : aux_raw_a_q;
          end
          VFOP_MFEQ, VFOP_MFNE: begin
            fast_flags_v = {aux_ua_q.is_snan | aux_ub_q.is_snan, 4'b0000};
            fast_bits_v  = {63'd0, (!aux_ua_q.is_nan && !aux_ub_q.is_nan) && eq_v};
          end
          VFOP_MFLT, VFOP_MFGT: begin
            fast_flags_v = {aux_ua_q.is_nan | aux_ub_q.is_nan, 4'b0000};
            fast_bits_v  = {63'd0, (!aux_ua_q.is_nan && !aux_ub_q.is_nan) && lt_v};
          end
          default: begin // MFLE, MFGE
            fast_flags_v = {aux_ua_q.is_nan | aux_ub_q.is_nan, 4'b0000};
            fast_bits_v  = {63'd0, (!aux_ua_q.is_nan && !aux_ub_q.is_nan) && (lt_v || eq_v)};
          end
        endcase
      end

      if (aux_op_q == VFOP_CLASS) begin
        logic ua_s_e;
        ua_s_e = ~aux_ua_sign_est_n_q;
        if (aux_ua_q.is_nan)       cls_m = aux_ua_q.is_snan ? 10'h100 : 10'h200;
        else if (aux_ua_q.is_inf)  cls_m = ua_s_e           ? 10'h001 : 10'h080;
        else if (aux_ua_q.is_zero) cls_m = ua_s_e           ? 10'h008 : 10'h010;
        else if (aux_ua_q.is_sub)  cls_m = ua_s_e           ? 10'h004 : 10'h020;
        else                       cls_m = ua_s_e           ? 10'h002 : 10'h040;
        est_bits_v = {54'd0, cls_m};
      end else begin
        logic       ua_s_e;
        logic [1:0] dst_fmt_e;
        ua_s_e     = ~aux_ua_sign_est_n_q;
        dst_fmt_e  = ~aux_dst_fmt_est_n_q;
        is_rec7    = (aux_op_q == VFOP_REC7);
        unique case (dst_fmt_e)
          FP_FMT_D: bias_s = 13'sd1023;
          FP_FMT_H: bias_s = 13'sd15;
          default:  bias_s = 13'sd127;
        endcase
        two_bias_s = {bias_s[11:0], 1'b0};
        onorm_s    = (bias_s - 13'sd1) - aux_ua_q.exp;
        obias_s    = ((two_bias_s - 13'sd1) - aux_ua_q.exp) >>> 1;
        odd_e      = ~aux_ua_q.exp[0];
        sig7       = is_rec7 ? VPU_REC7_TBL[aux_ua_q.mant[51:45]]
                             : (odd_e ? VPU_RSQRT7_ODD[aux_ua_q.mant[51:46]] : VPU_RSQRT7_EVEN[aux_ua_q.mant[51:46]]);
        rm_max_e   = (aux_rm_q == mosaic_pkg::FP_RM_RTZ) ||
                     ((aux_rm_q == mosaic_pkg::FP_RM_RUP) && ua_s_e) ||
                     ((aux_rm_q == mosaic_pkg::FP_RM_RDN) && !ua_s_e);
        if (aux_ua_q.is_nan) begin
          est_flags_v = {aux_ua_q.is_snan, 4'b0000};
          est_bits_v  = aux_canon_nan(dst_fmt_e);
        end else if (aux_ua_q.is_zero) begin
          est_flags_v = 5'b01000;
          est_bits_v  = aux_inf(ua_s_e, dst_fmt_e);
        end else if (aux_ua_q.is_inf) begin
          if (!is_rec7 && ua_s_e) begin
            est_flags_v = 5'b10000;
            est_bits_v  = aux_canon_nan(dst_fmt_e);
          end else begin
            est_bits_v  = aux_zero(is_rec7 ? ua_s_e : 1'b0, dst_fmt_e);
          end
        end else if (!is_rec7 && ua_s_e) begin
          est_flags_v = 5'b10000;
          est_bits_v  = aux_canon_nan(dst_fmt_e);
        end else if (is_rec7) begin
          if (onorm_s > two_bias_s) begin
            est_flags_v = 5'b00101;
            est_bits_v  = rm_max_e ? aux_max(ua_s_e, dst_fmt_e) : aux_inf(ua_s_e, dst_fmt_e);
          end else if (onorm_s <= 13'sd0) begin
            unique case (dst_fmt_e)
              FP_FMT_D:    est_bits_v = (onorm_s == 13'sd0) ? {ua_s_e, 11'd0, 1'b1, sig7, 44'd0}
                                                            : {ua_s_e, 11'd0, 2'b01, sig7, 43'd0};
              FP_FMT_H:    est_bits_v = (onorm_s == 13'sd0) ? {48'd0, ua_s_e, 5'd0, 1'b1, sig7, 2'd0}
                                                            : {48'd0, ua_s_e, 5'd0, 2'b01, sig7, 1'd0};
              FP_FMT_BF16: est_bits_v = (onorm_s == 13'sd0) ? {48'd0, ua_s_e, 8'd0, 1'b1, sig7[6:1]}
                                                            : {48'd0, ua_s_e, 8'd0, 2'b01, sig7[6:2]};
              default:     est_bits_v = (onorm_s == 13'sd0) ? {32'd0, ua_s_e, 8'd0, 1'b1, sig7, 15'd0}
                                                            : {32'd0, ua_s_e, 8'd0, 2'b01, sig7, 14'd0};
            endcase
          end else begin
            unique case (dst_fmt_e)
              FP_FMT_D:    est_bits_v = {ua_s_e, onorm_s[10:0], sig7, 45'd0};
              FP_FMT_H:    est_bits_v = {48'd0, ua_s_e, onorm_s[4:0], sig7, 3'd0};
              FP_FMT_BF16: est_bits_v = {48'd0, ua_s_e, onorm_s[7:0], sig7};
              default:     est_bits_v = {32'd0, ua_s_e, onorm_s[7:0], sig7, 16'd0};
            endcase
          end
        end else begin
          unique case (dst_fmt_e)
            FP_FMT_D:    est_bits_v = {ua_s_e, obias_s[10:0], sig7, 45'd0};
            FP_FMT_H:    est_bits_v = {48'd0, ua_s_e, obias_s[4:0], sig7, 3'd0};
            FP_FMT_BF16: est_bits_v = {48'd0, ua_s_e, obias_s[7:0], sig7};
            default:     est_bits_v = {32'd0, ua_s_e, obias_s[7:0], sig7, 16'd0};
          endcase
        end
      end

      if (aux_is_fast_q || aux_is_est_cls_q) begin
        aux_dec_done_c = 1'b1;
      end else if (aux_is_cvt_fi_q) begin
        if (aux_ua_q.is_nan) begin
          aux_dec_done_c = 1'b1;
          other_flags_v  = 5'b10000;
          other_bits_v   = aux_is_sgn_q ? max_s : max_u;
        end else if (aux_ua_q.is_inf) begin
          aux_dec_done_c = 1'b1;
          other_flags_v  = 5'b10000;
          other_bits_v   = aux_ua_sign_oth_q ? (aux_is_sgn_q ? min_s : 64'd0) : (aux_is_sgn_q ? max_s : max_u);
        end else if (aux_ua_q.is_zero) begin
          aux_dec_done_c = 1'b1;
          other_bits_v   = 64'd0;
        end
      end else if (aux_is_cvt_ff_q) begin
        if (aux_ua_q.is_nan) begin
          aux_dec_done_c = 1'b1;
          other_flags_v  = {aux_ua_q.is_snan, 4'b0000};
          other_bits_v   = aux_canon_nan(aux_dst_fmt_q);
        end else if (aux_ua_q.is_inf) begin
          aux_dec_done_c = 1'b1;
          other_bits_v   = aux_inf(aux_ua_sign_oth_q, aux_dst_fmt_q);
        end else if (aux_ua_q.is_zero) begin
          aux_dec_done_c = 1'b1;
          other_bits_v   = aux_zero(aux_ua_sign_oth_q, aux_dst_fmt_q);
        end else begin
          aux_dec_to_rnd_c = 1'b1;
        end
      end else if (aux_is_sqrt_q) begin
        if (aux_ua_q.is_nan) begin
          aux_dec_done_c = 1'b1; other_flags_v = {aux_ua_q.is_snan, 4'b0}; other_bits_v = aux_canon_nan(aux_dst_fmt_q);
        end else if (aux_ua_q.is_zero) begin
          aux_dec_done_c = 1'b1; other_bits_v = aux_zero(aux_ua_sign_oth_q, aux_dst_fmt_q);
        end else if (aux_ua_sign_oth_q) begin
          aux_dec_done_c = 1'b1; other_flags_v = 5'b10000; other_bits_v = aux_canon_nan(aux_dst_fmt_q);
        end else if (aux_ua_q.is_inf) begin
          aux_dec_done_c = 1'b1; other_bits_v = aux_inf(1'b0, aux_dst_fmt_q);
        end else begin
          aux_dec_sign_c = 1'b0;
          aux_dec_exp_c  = aux_ua_q.exp >>> 1;
          begin : aux_sqrt_rad_slice
            logic [53:0] sq_hi, sq_lo, sq_sel;
            sq_hi  = {aux_ua_q.mant, 1'b0};
            sq_lo  = {1'b0, aux_ua_q.mant};
            sq_sel = 54'd0;
            for (int q = 0; q < 4; q++) begin
              logic e0_q;
              e0_q = aux_ua_exp0_sq_q[q] ^ q[0];
              for (int b = 0; b < 14; b++) begin
                if (q*14 + b < 54) sq_sel[q*14 + b] = e0_q ? sq_hi[q*14 + b] : sq_lo[q*14 + b];
              end
            end
            rad112 = {sq_sel, 58'd0};
          end
          aux_dec_rem_c  = {55'd0, rad112[111:110]} - 57'd1;
          aux_dec_rad_c  = rad112[109:0];
        end
      end else if (aux_is_div_q) begin
        aux_dec_sign_c = s_div;
        if (aux_ua_q.is_nan || aux_ub_q.is_nan) begin
          aux_dec_done_c = 1'b1; other_flags_v = {aux_ua_q.is_snan | aux_ub_q.is_snan, 4'b0}; other_bits_v = aux_canon_nan(aux_dst_fmt_q);
        end else if ((aux_ua_q.is_inf && aux_ub_q.is_inf) || (aux_ua_q.is_zero && aux_ub_q.is_zero)) begin
          aux_dec_done_c = 1'b1; other_flags_v = 5'b10000; other_bits_v = aux_canon_nan(aux_dst_fmt_q);
        end else if (aux_ua_q.is_inf) begin
          aux_dec_done_c = 1'b1; other_bits_v = aux_inf(s_div, aux_dst_fmt_q);
        end else if (aux_ub_q.is_zero) begin
          aux_dec_done_c = 1'b1; other_flags_v = 5'b01000; other_bits_v = aux_inf(s_div, aux_dst_fmt_q);
        end else if (aux_ua_q.is_zero || aux_ub_q.is_inf) begin
          aux_dec_done_c = 1'b1; other_bits_v = aux_zero(s_div, aux_dst_fmt_q);
        end else if (aux_ua_q.mant >= aux_ub_q.mant) begin
          aux_dec_exp_c = aux_ua_q.exp - aux_ub_q.exp;
          aux_dec_rem_c = {4'd0, aux_ua_q.mant} - {4'd0, aux_ub_q.mant};
        end else begin
          aux_dec_exp_c = aux_ua_q.exp - aux_ub_q.exp - 13'sd1;
          aux_dec_rem_c = {3'd0, aux_ua_q.mant, 1'b0} - {4'd0, aux_ub_q.mant};
        end
      end else begin // FMA / ADD / SUB / RSUB / MUL
        if ((!aux_is_addsub_q) && ((aux_ua_q.is_inf && aux_ub_q.is_zero) || (aux_ua_q.is_zero && aux_ub_q.is_inf))) begin
          aux_dec_done_c = 1'b1; other_flags_v = 5'b10000; other_bits_v = aux_canon_nan(aux_dst_fmt_q);
        end else if (aux_ua_q.is_nan || (!aux_is_addsub_q && aux_ub_q.is_nan) || (!aux_is_mul_q && aux_uc_q.is_nan)) begin
          aux_dec_done_c = 1'b1;
          other_flags_v  = {aux_ua_q.is_snan | (!aux_is_addsub_q && aux_ub_q.is_snan) | (!aux_is_mul_q && aux_uc_q.is_snan), 4'b0};
          other_bits_v   = aux_canon_nan(aux_dst_fmt_q);
        end else if (aux_ua_q.is_inf || (!aux_is_addsub_q && aux_ub_q.is_inf)) begin
          aux_dec_done_c = 1'b1;
          if (!aux_is_mul_q && aux_uc_q.is_inf && (c_sgn != p_sgn)) begin
            other_flags_v = 5'b10000; other_bits_v = aux_canon_nan(aux_dst_fmt_q);
          end else begin
            other_bits_v = aux_inf(p_sgn, aux_dst_fmt_q);
          end
        end else if (!aux_is_mul_q && aux_uc_q.is_inf) begin
          aux_dec_done_c = 1'b1; other_bits_v = aux_inf(c_sgn, aux_dst_fmt_q);
        end else if (aux_ua_q.is_zero || (!aux_is_addsub_q && aux_ub_q.is_zero)) begin
          if (aux_is_mul_q || aux_uc_q.is_zero) begin
            aux_dec_done_c = 1'b1; other_bits_v = aux_zero(z_sgn, aux_dst_fmt_q);
          end else begin
            // Route finite non-zero C through RND1 -> exact across widening & subnormals!
            aux_dec_to_rnd_c = 1'b1;
            aux_dec_sig56_c  = {aux_uc_q.mant, 3'b000};
            aux_dec_exp_c    = aux_uc_q.exp;
            aux_dec_sign_c   = c_sgn;
          end
        end else if (aux_is_addsub_q && aux_uc_q.is_zero) begin
          aux_dec_to_rnd_c = 1'b1;
          aux_dec_sig56_c  = {aux_ua_q.mant, 3'b000};
          aux_dec_exp_c    = aux_ua_q.exp;
          aux_dec_sign_c   = p_sgn;
        end else begin
          aux_dec_exp_c = aux_is_addsub_q ? aux_ua_q.exp : (aux_ua_q.exp + aux_ub_q.exp);
        end
      end

      aux_dec_bits_c[31:0]  = aux_is_fast_q ? fast_bits_v[31:0]
                            : (aux_is_est_cls_q ? est_bits_v[31:0] : other_bits_v[31:0]);
      aux_dec_bits_c[63:32] = (!aux_is_fast_hi_n_q) ? fast_bits_v[63:32]
                            : ((!aux_is_est_cls_hi_n_q) ? est_bits_v[63:32] : other_bits_v[63:32]);
      aux_dec_flags_c       = aux_is_fast_q ? fast_flags_v
                            : (aux_is_est_cls_q ? est_flags_v : other_flags_v);
    end

    // ---- 1x 2-Stage Split 18x18 Radix-4 Booth CSA + 2-Block 36b CPA + Pipelined 108-bit CSA (AUX_MUL)
    //   - ECE 551/552 Pipeline Splitting (V12): Behavioral `a_c * b_c` synthesized a 1.72 ns N45 / 7.09 ns
    //     Sky130HD single-cycle 18x18 multiply. Splitting into Stage 1 (`mul18u_r4_csa36`, 5 CSA levels ->
    //     `aux_p36_s_q/c_q`) and Stage 2 (`add36_2blk` -> `aux_csa3_108`, exact mod-2^36 sum -> zero wrap!)
    //     cuts critical depth nearly in half with ZERO extra FSM cycles!
    csa36_t       aux_mul18_csa_c;
    logic [2:0]   aux_mul_sh_next_c;
    csa108_t      aux_mul_csa_c;
    always_comb begin : aux_mul18_comb
      logic [17:0]  a_c, b_c;
      logic [35:0]  p36_v;
      logic [107:0] term108;
      unique case (aux_iter_q[3:0])
        4'd0: begin a_c = aux_ua_q.mant[17:0];          b_c = aux_ub_q.mant[17:0];          aux_mul_sh_next_c = 3'd0; end
        4'd1: begin a_c = aux_ua_q.mant[17:0];          b_c = aux_ub_q.mant[35:18];         aux_mul_sh_next_c = 3'd1; end
        4'd2: begin a_c = aux_ua_q.mant[17:0];          b_c = {1'b0, aux_ub_q.mant[52:36]}; aux_mul_sh_next_c = 3'd2; end
        4'd3: begin a_c = aux_ua_q.mant[35:18];         b_c = aux_ub_q.mant[17:0];          aux_mul_sh_next_c = 3'd1; end
        4'd4: begin a_c = aux_ua_q.mant[35:18];         b_c = aux_ub_q.mant[35:18];         aux_mul_sh_next_c = 3'd2; end
        4'd5: begin a_c = aux_ua_q.mant[35:18];         b_c = {1'b0, aux_ub_q.mant[52:36]}; aux_mul_sh_next_c = 3'd3; end
        4'd6: begin a_c = {1'b0, aux_ua_q.mant[52:36]}; b_c = aux_ub_q.mant[17:0];          aux_mul_sh_next_c = 3'd2; end
        4'd7: begin a_c = {1'b0, aux_ua_q.mant[52:36]}; b_c = aux_ub_q.mant[35:18];         aux_mul_sh_next_c = 3'd3; end
        default: begin a_c = {1'b0, aux_ua_q.mant[52:36]}; b_c = {1'b0, aux_ub_q.mant[52:36]}; aux_mul_sh_next_c = 3'd4; end
      endcase
      aux_mul18_csa_c = mul18u_r4_csa36(a_c, b_c);

      p36_v = add36_2blk(aux_p36_s_q, {aux_p36_c_q, 1'b0});
      unique case (aux_sh_idx_q)
        3'd0:    term108 = {72'd0, p36_v};
        3'd1:    term108 = {54'd0, p36_v, 18'd0};
        3'd2:    term108 = {36'd0, p36_v, 36'd0};
        3'd3:    term108 = {18'd0, p36_v, 54'd0};
        default: term108 = {p36_v, 72'd0};
      endcase
      aux_mul_csa_c = aux_csa3_108(aux_ps_q[107:0], aux_pc_q[107:0], term108);
    end

    // ---- Shared 54-bit Split CPA (serves BOTH AUX_MUL_CPA_LO/HI AND AUX_FMA_ADD_LO/HI!)
    //   - ECE 551/552 Teaching Note: Pre-registered 8x14-mux `aux_add54_lo_q` replaces combinational
    //     `(aux_st_q == AUX_MUL_CPA_LO || AUX_FMA_ADD_LO)` driving 108 muxes (4-buffer 1.63 ns Sky130HD tree!).
    logic [54:0] aux_add54_c;
    always_comb begin : aux_add54_comb
      logic [53:0] op_a, op_b;
      logic        cin_v;
      op_a = 54'd0;
      op_b = 54'd0;
      for (int q = 0; q < 8; q++) begin
        logic lo_q;
        lo_q = aux_add54_lo_q[q] ^ q[0];
        for (int b = 0; b < 7; b++) begin
          if (q*7 + b < 54) begin
            op_a[q*7 + b] = lo_q ? aux_ps_q[q*7 + b] : aux_ps_q[54 + q*7 + b];
            op_b[q*7 + b] = lo_q ? aux_pc_q[q*7 + b] : aux_pc_q[54 + q*7 + b];
          end
        end
      end
      cin_v = (aux_st_q == AUX_MUL_CPA_LO) ? 1'b0 : aux_cry_q;
      aux_add54_c = {1'b0, op_a} + {1'b0, op_b} + {54'd0, cin_v};
    end

    // ---- AUX_FMA_ALIGN1 & AUX_FMA_ALIGN2 (4-slice keep-protected aux_pa105_q & aux_swap_c!)
    //   - Bottleneck (V4 Sky130HD): aux_ps_q[105] drove a 108-bit mux + swap_ab (3.78 ns Q-delay
    //     + 0.97 ns lpflow_clkbufkapwr_1 buffer tree -> 10.03 ns total).
    //   - Fix: Pre-register 4 keep-protected copies of pa105 during AUX_MUL_CPA_HI (and clear on
    //     AUX_DEC) + 4 keep-protected swap_ab slices -> <= 27 loads/slice (~4.1 ns faster!).
    logic [107:0]       aux_al1_big_c, aux_al1_sml_c;
    logic signed [12:0] aux_al1_ts_c;
    logic [6:0]         aux_al1_sh_c;
    logic               aux_al1_shovf_c, aux_al1_sign_c, aux_al1_eff_sub_c;
    logic [108:0]       aux_al2_sh_c;
    logic [3:0]         aux_swap_c;
    always_comb begin : aux_fma_align_comb
      logic               c_zero, ptop, swap_ab;
      logic signed [12:0] ep, d, abs_d;
      logic [107:0]       pa_top, c_top, pa_sh2, pa_sh3;
      pa_sh2  = {aux_ps_q[105:0], 2'b00};
      pa_sh3  = {aux_ps_q[104:0], 3'b000};
      for (int q = 0; q < 8; q++) begin
        if (q < 7) pa_top[q*14 +: 14] = (aux_pa105_q[q] ^ q[0]) ? pa_sh2[q*14 +: 14] : pa_sh3[q*14 +: 14];
        else       pa_top[107:98]     = (aux_pa105_q[7] ^ 1'b1) ? pa_sh2[107:98]     : pa_sh3[107:98];
      end
      ep      = (~aux_pa105_ep_q) ? (aux_exp_q + 13'sd1) : aux_exp_q;
      c_top   = {aux_uc_q.mant, 55'd0};
      c_zero  = aux_is_mul_q || aux_uc_q.is_zero;
      d       = ep - aux_uc_q.exp;
      ptop    = c_zero || !d[12];
      abs_d   = c_zero ? 13'sd0 : (d[12] ? (-d) : d);
      swap_ab = !c_zero && ((d == 13'sd0) ? (pa_top[107:55] < aux_uc_q.mant) : !ptop);
      for (int q = 0; q < 4; q++) begin
        aux_swap_c[q]           = swap_ab;
        aux_al1_big_c[q*27 +: 27] = aux_swap_c[q] ? c_top[q*27 +: 27] : pa_top[q*27 +: 27];
        aux_al1_sml_c[q*27 +: 27] = c_zero ? 27'd0 : (aux_swap_c[q] ? pa_top[q*27 +: 27] : c_top[q*27 +: 27]);
      end
      aux_al1_ts_c      = ptop ? ep : aux_uc_q.exp;
      aux_al1_shovf_c   = !c_zero && (abs_d >= 13'sd108);
      aux_al1_sh_c      = abs_d[6:0];
      aux_al1_sign_c    = swap_ab ? aux_c_sign_q : aux_p_sign_q;
      aux_al1_eff_sub_c = !c_zero && (aux_p_sign_q ^ aux_c_sign_q);

      aux_al2_sh_c      = aux_rshift108_sticky(aux_pc_q[107:0], aux_sh_lo_q, ~aux_sh_hi_n_q, aux_shovf_q);
    end

    // ---- AUX_NORM_COARSE & AUX_NORM_FINE (shared by FMA AND CVT_IF!)
    logic [107:0]       aux_nc_v_c;
    logic [1:0]         aux_nc_hi_c;
    logic               aux_nc_zero_c;
    logic [55:0]        aux_nf_sig56_c;
    logic               aux_nf_sticky_c;
    logic [4:0]         aux_nf_lo_c;
    always_comb begin : aux_norm_comb
      logic [3:0]   nz32;
      logic [31:0]  t32;
      logic [15:0]  t16;
      logic [7:0]   t8;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [3:0]   t4;
      /* verilator lint_on UNUSEDSIGNAL */
      logic         h16, h8, h4, h2, h1;
      logic [107:0] v16, v8, v4, v2, v1;

      nz32[3] = |aux_ps_q[107:76];
      nz32[2] = |aux_ps_q[75:44];
      nz32[1] = |aux_ps_q[43:12];
      nz32[0] = |aux_ps_q[11:0];
      aux_nc_zero_c = !(|nz32);
      if (nz32[3])      aux_nc_hi_c = 2'd0;
      else if (nz32[2]) aux_nc_hi_c = 2'd1;
      else if (nz32[1]) aux_nc_hi_c = 2'd2;
      else              aux_nc_hi_c = 2'd3;
      unique case (aux_nc_hi_c)
        2'd0: aux_nc_v_c = aux_ps_q[107:0];
        2'd1: aux_nc_v_c = {aux_ps_q[75:0], 32'd0};
        2'd2: aux_nc_v_c = {aux_ps_q[43:0], 64'd0};
        2'd3: aux_nc_v_c = {aux_ps_q[11:0], 96'd0};
      endcase

      t32 = aux_ps_q[107:76];
      h16 = |t32[31:16]; t16 = h16 ? t32[31:16] : t32[15:0];
      h8  = |t16[15:8];  t8  = h8  ? t16[15:8]  : t16[7:0];
      h4  = |t8[7:4];    t4  = h4  ? t8[7:4]    : t8[3:0];
      h2  = |t4[3:2];    h1  = h2  ? t4[3]      : t4[1];
      aux_nf_lo_c = {!h16, !h8, !h4, !h2, !h1};

      v16 = aux_nf_lo_c[4] ? {aux_ps_q[91:0], 16'd0} : aux_ps_q[107:0];
      v8  = aux_nf_lo_c[3] ? {v16[99:0],       8'd0} : v16;
      v4  = aux_nf_lo_c[2] ? {v8[103:0],       4'd0} : v8;
      v2  = aux_nf_lo_c[1] ? {v4[105:0],       2'd0} : v4;
      v1  = aux_nf_lo_c[0] ? {v2[106:0],       1'd0} : v2;
      aux_nf_sig56_c  = v1[107:52];
      aux_nf_sticky_c = aux_sticky_q | (|v1[51:0]);
    end

    // ---- AUX_DS_STEP (57-bit Restoring DIV/SQRT with 8x8 Carry-Select Subtractor -> ~4.4ns Sky130HD!)
    logic [56:0] aux_ds_rem_n_c;
    logic [55:0] aux_ds_q_n_c;
    always_comb begin : aux_ds_step_comb
      /* verilator lint_off UNUSEDSIGNAL */
      logic [56:0] rem57;
      logic [55:0] q56;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [56:0] rem2, trial;
      logic [57:0] sub_r;
      rem57 = aux_pc_q[112:56];
      q56   = aux_pc_q[55:0];
      // 4x15b split sqrt select FFs cap Sky130HD fanout from 126 -> <=15 (ZERO clkdlybuf4s50_1!)
      rem2[14:0]   = aux_sqrt_r_q[0] ? {rem57[12:0], aux_ps_q[109:108]} : {rem57[13:0], 1'b0};
      rem2[28:15]  = aux_sqrt_r_q[1] ? rem57[26:13]                     : rem57[27:14];
      rem2[42:29]  = aux_sqrt_r_q[2] ? rem57[40:27]                     : rem57[41:28];
      rem2[56:43]  = aux_sqrt_r_q[3] ? rem57[54:41]                     : rem57[55:42];
      trial[14:0]  = (!aux_sqrt_t_n_q[0]) ? {q56[12:0], 2'b01} : aux_ub_q.mant[14:0];
      trial[28:15] = (!aux_sqrt_t_n_q[1]) ? q56[26:13]         : aux_ub_q.mant[28:15];
      trial[42:29] = (!aux_sqrt_t_n_q[2]) ? q56[40:27]         : aux_ub_q.mant[42:29];
      trial[56:43] = (!aux_sqrt_t_n_q[3]) ? q56[54:41]         : {4'd0, aux_ub_q.mant[52:43]};
      sub_r = sub58_csel(rem2, trial);
      if (sub_r[57]) begin
        aux_ds_rem_n_c = sub_r[56:0];
        aux_ds_q_n_c   = {q56[54:0], 1'b1};
      end else begin
        aux_ds_rem_n_c = rem2;
        aux_ds_q_n_c   = {q56[54:0], 1'b0};
      end
    end

    // ---- AUX_FI1 & AUX_FI2 (2-Stage FP -> 64b/32b/16b Integer Convert, 4-Block Prefix Incrementers!)
    //   - Bottleneck (V12 Sky130HD): Behavioral 64b `+ 64'd1` and `sh_l_s[0]` (FO=101) hit 7.49/7.11 ns.
    //   - Fix: Pre-register 4x16b `aux_fi1_shl_q` in `AUX_DEC` (FO <= 16!) and use 4x16b `inc64_4blk`
    //     plus split `aux_dst_fmt_fi_n_q` -> cuts AUX_FI1/FI2 by ~2.4 ns on Sky130HD!
    logic [63:0] aux_fi1_q64_c;
    logic [3:0]  aux_fi1_meta_c;
    logic [63:0] aux_fi2_bits_c;
    logic [4:0]  aux_fi2_flags_c;
    always_comb begin : aux_fi_comb
      logic [1:0]  fi_fmt;
      logic        ovf_hi, g, rb, sb, inex, inc;
      logic        ovf_u, ovf_sp, ovf_sn;
      logic [64:0] q64_p1, mag65;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [64:0] neg_q64_w;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [63:0] max_u, max_s, min_s, q64_r, neg_q64, neg_mag64;
      logic [63:0] shx0, shx8, shx4, shx2, shx1;
      logic [63:0] v8, v4, v2, v1;

      fi_fmt = ~aux_dst_fmt_fi_n_q;
      unique case (fi_fmt)
        FP_FMT_D: ovf_hi = (aux_ua_q.exp >= 13'sd64);
        FP_FMT_S: ovf_hi = (aux_ua_q.exp >= 13'sd32);
        default:  ovf_hi = (aux_ua_q.exp >= 13'sd16);
      endcase
      // 4x16b-sliced barrel left-shift driven by pre-registered `aux_fi1_shl_q[0..3]` (FO <= 16!)
      shx0 = {11'd0, aux_ua_q.mant};
      shx8 = {shx0[55:0], 8'd0};
      for (int s = 0; s < 4; s++) v8[s*16 +: 16] = aux_fi1_shl_q[s][3] ? shx8[s*16 +: 16] : shx0[s*16 +: 16];
      shx4 = {v8[59:0], 4'd0};
      for (int s = 0; s < 4; s++) v4[s*16 +: 16] = aux_fi1_shl_q[s][2] ? shx4[s*16 +: 16] : v8[s*16 +: 16];
      shx2 = {v4[61:0], 2'd0};
      for (int s = 0; s < 4; s++) v2[s*16 +: 16] = aux_fi1_shl_q[s][1] ? shx2[s*16 +: 16] : v4[s*16 +: 16];
      shx1 = {v2[62:0], 1'd0};
      for (int s = 0; s < 4; s++) v1[s*16 +: 16] = aux_fi1_shl_q[s][0] ? shx1[s*16 +: 16] : v2[s*16 +: 16];

      if (aux_ua_q.exp >= 13'sd52) begin
        aux_fi1_q64_c  = v1;
        aux_fi1_meta_c = {ovf_hi, 3'b000};
      end else begin
        aux_fi1_q64_c  = {11'd0, aux_sh56_out_c[54:2]};
        aux_fi1_meta_c = {ovf_hi, aux_sh56_out_c[1], aux_sh56_out_c[0], aux_sh56_out_c[56]};
      end

      q64_r     = aux_ps_q[63:0];
      q64_p1    = inc64_4blk(q64_r);
      neg_q64_w = inc64_4blk(~q64_r);
      neg_q64   = neg_q64_w[63:0];
      g         = aux_rnd2_grs_q[2];
      rb        = aux_rnd2_grs_q[1];
      sb        = aux_rnd2_grs_q[0];
      inex      = g | rb | sb;
      unique case (aux_rm_q)
        mosaic_pkg::FP_RM_RNE: inc = g & (rb | sb | q64_r[0]);
        mosaic_pkg::FP_RM_RTZ: inc = 1'b0;
        mosaic_pkg::FP_RM_RDN: inc = aux_ua_q.sign & inex;
        mosaic_pkg::FP_RM_RUP: inc = (~aux_ua_q.sign) & inex;
        mosaic_pkg::FP_RM_RMM: inc = g;
        default:               inc = g & (rb | sb | q64_r[0]);
      endcase
      mag65     = inc ? q64_p1 : {1'b0, q64_r};
      neg_mag64 = inc ? (~q64_r) : neg_q64; // Exact 2's complement: -(q + 1) == ~q!

      unique case (fi_fmt)
        FP_FMT_D: begin
          max_u  = 64'hFFFF_FFFF_FFFF_FFFF; max_s = 64'h7FFF_FFFF_FFFF_FFFF; min_s = 64'h8000_0000_0000_0000;
          ovf_u  = mag65[64];
          ovf_sp = |mag65[64:63];
          ovf_sn = mag65[64] || (mag65[63] && (|mag65[62:0]));
        end
        FP_FMT_S: begin
          max_u  = 64'h0000_0000_FFFF_FFFF; max_s = 64'h0000_0000_7FFF_FFFF; min_s = 64'h0000_0000_8000_0000;
          ovf_u  = |mag65[64:32];
          ovf_sp = |mag65[64:31];
          ovf_sn = (|mag65[64:32]) || (mag65[31] && (|mag65[30:0]));
        end
        default: begin
          max_u  = 64'h0000_0000_0000_FFFF; max_s = 64'h0000_0000_0000_7FFF; min_s = 64'h0000_0000_0000_8000;
          ovf_u  = |mag65[64:16];
          ovf_sp = |mag65[64:15];
          ovf_sn = (|mag65[64:16]) || (mag65[15] && (|mag65[14:0]));
        end
      endcase

      if (aux_is_sgn_q) begin
        if (aux_ua_q.sign) begin
          if (aux_fi2_ovf_q || ovf_sn) begin aux_fi2_flags_c = 5'b10000; aux_fi2_bits_c = min_s; end
          else                         begin aux_fi2_flags_c = {4'b0, inex}; aux_fi2_bits_c = neg_mag64; end
        end else begin
          if (aux_fi2_ovf_q || ovf_sp) begin aux_fi2_flags_c = 5'b10000; aux_fi2_bits_c = max_s; end
          else                         begin aux_fi2_flags_c = {4'b0, inex}; aux_fi2_bits_c = mag65[63:0]; end
        end
      end else begin
        if (aux_ua_q.sign) begin
          if (aux_fi2_ovf_q || (|mag65)) begin aux_fi2_flags_c = 5'b10000; aux_fi2_bits_c = 64'd0; end
          else                           begin aux_fi2_flags_c = {4'b0, inex}; aux_fi2_bits_c = 64'd0; end
        end else begin
          if (aux_fi2_ovf_q || ovf_u)    begin aux_fi2_flags_c = 5'b10000; aux_fi2_bits_c = max_u; end
          else                           begin aux_fi2_flags_c = {4'b0, inex}; aux_fi2_bits_c = mag65[63:0]; end
        end
      end
    end

    // ---- AUX_RND2 (Unified 4-Format Round/Pack + Round-to-Odd!)
    logic [63:0] aux_rnd2_bits_c;
    logic [4:0]  aux_rnd2_flags_c;
    always_comb begin : aux_rnd2_comb
      logic [52:0]        q53;
      logic [53:0]        q_rnd;
      logic               is_tiny, g, rb, sb, inex, inc, hid_post, ovf_m, rm_max;
      logic signed [12:0] exp_out_s, exp_max_s;

      q53     = aux_ps_q[52:0];
      is_tiny = aux_rnd2_tiny_q;
      g       = aux_rnd2_grs_q[2];
      rb      = aux_rnd2_grs_q[1];
      sb      = aux_rnd2_grs_q[0];
      inex    = g | rb | sb;

      if (aux_is_rod_q) begin
        q_rnd  = {1'b0, (q53 | {52'd0, inex})};
        rm_max = 1'b1;
      end else begin
        unique case (aux_rm_q)
          mosaic_pkg::FP_RM_RNE: inc = g & (rb | sb | q53[0]);
          mosaic_pkg::FP_RM_RTZ: inc = 1'b0;
          mosaic_pkg::FP_RM_RDN: inc = aux_sign_q & inex;
          mosaic_pkg::FP_RM_RUP: inc = (~aux_sign_q) & inex;
          mosaic_pkg::FP_RM_RMM: inc = g;
          default:               inc = g & (rb | sb | q53[0]);
        endcase
        q_rnd  = {1'b0, q53} + {53'd0, inc};
        rm_max = (aux_rm_q == mosaic_pkg::FP_RM_RTZ) ||
                 ((aux_rm_q == mosaic_pkg::FP_RM_RUP) && aux_sign_q) ||
                 ((aux_rm_q == mosaic_pkg::FP_RM_RDN) && !aux_sign_q);
      end

      begin
        logic [1:0] rf;
        rf = ~aux_dst_fmt_rnd_n_q;
        unique case (rf)
          FP_FMT_D:    begin hid_post = q_rnd[52]; ovf_m = q_rnd[53]; exp_max_s = 13'sd2047; end
          FP_FMT_H:    begin hid_post = q_rnd[10]; ovf_m = q_rnd[11]; exp_max_s = 13'sd31;   end
          FP_FMT_BF16: begin hid_post = q_rnd[7];  ovf_m = q_rnd[8];  exp_max_s = 13'sd255;  end
          default:     begin hid_post = q_rnd[23]; ovf_m = q_rnd[24]; exp_max_s = 13'sd255;  end
        endcase

        if (is_tiny) begin
          if (hid_post) begin
            aux_rnd2_flags_c = {4'b0000, inex};
            unique case (rf)
              FP_FMT_D:    aux_rnd2_bits_c = {aux_sign_q, 11'd1, 52'd0};
              FP_FMT_H:    aux_rnd2_bits_c = {48'd0, aux_sign_q, 5'd1, 10'd0};
              FP_FMT_BF16: aux_rnd2_bits_c = {48'd0, aux_sign_q, 8'd1,  7'd0};
              default:     aux_rnd2_bits_c = {32'd0, aux_sign_q, 8'd1, 23'd0};
            endcase
          end else begin
            aux_rnd2_flags_c = {3'b000, inex, inex};
            unique case (rf)
              FP_FMT_D:    aux_rnd2_bits_c = {aux_sign_q, 11'd0, q_rnd[51:0]};
              FP_FMT_H:    aux_rnd2_bits_c = {48'd0, aux_sign_q, 5'd0, q_rnd[9:0]};
              FP_FMT_BF16: aux_rnd2_bits_c = {48'd0, aux_sign_q, 8'd0, q_rnd[6:0]};
              default:     aux_rnd2_bits_c = {32'd0, aux_sign_q, 8'd0, q_rnd[22:0]};
            endcase
          end
        end else begin
          exp_out_s = aux_exp_q + {12'd0, ovf_m};
          if (exp_out_s >= exp_max_s) begin
            aux_rnd2_flags_c = 5'b00101;
            aux_rnd2_bits_c  = rm_max ? aux_max(aux_sign_q, rf) : aux_inf(aux_sign_q, rf);
          end else begin
            aux_rnd2_flags_c = {4'b0000, inex};
            unique case (rf)
              FP_FMT_D:    aux_rnd2_bits_c = {aux_sign_q, exp_out_s[10:0], (ovf_m ? q_rnd[52:1] : q_rnd[51:0])};
              FP_FMT_H:    aux_rnd2_bits_c = {48'd0, aux_sign_q, exp_out_s[4:0], (ovf_m ? q_rnd[10:1] : q_rnd[9:0])};
              FP_FMT_BF16: aux_rnd2_bits_c = {48'd0, aux_sign_q, exp_out_s[7:0], (ovf_m ? q_rnd[7:1]  : q_rnd[6:0])};
              default:     aux_rnd2_bits_c = {32'd0, aux_sign_q, exp_out_s[7:0], (ovf_m ? q_rnd[23:1] : q_rnd[22:0])};
            endcase
          end
        end
      end
    end

    // ---- AUX_PACK: Static-indexed RVV Mask/Tail/vstart Merge + Flags Accumulate (ZERO $shiftx!)
    logic [DATA_W-1:0] aux_pack_data_c;
    logic [MASK_W-1:0] aux_pack_mask_c;
    logic [4:0]        aux_pack_flags_c;
    always_comb begin : aux_pack_comb
      logic [DATA_W-1:0] prev_d, out_d;
      logic [MASK_W-1:0] prev_m, out_m;
      logic [7:0]        ln_old_m;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [15:0]       v0_m;
      /* verilator lint_on UNUSEDSIGNAL */
      logic              ln_sel, v0_b, old_mb, pre_vs, in_tl, m_off, is_act, cmp_bit, m_val;
      logic [2:0]        el_loc;
      logic [3:0]        elem_p;
      logic [VL_W-1:0]   g_idx;
      logic [63:0]       old_e, el_d;

      // Pack elements in-place inside `sh_hold_vd_old_q` (deletes duplicate `aux_acc_data_q` -> -128/-256 FFs!)
      m_val  = 1'b0;
      prev_d = sh_hold_vd_old_q;
      elem_p = ~aux_elem_pack_n_q;

      prev_m = aux_acc_mask_q;
      if (aux_elem_q == 4'd0) begin
        for (int ln = 0; ln < VPU_LANES; ln++) prev_m[ln*16 +: 16] = sh_hold_vd_old_q[ln*128 +: 16];
      end

      if (aux_is_fp64_q) begin
        ln_sel = (VPU_LANES == 2) ? elem_p[1] : 1'b0;
        el_loc = {2'd0, elem_p[0]};
      end else if (aux_dst_fmt_q == FP_FMT_S) begin
        ln_sel = (VPU_LANES == 2) ? elem_p[2] : 1'b0;
        el_loc = {1'b0, elem_p[1:0]};
      end else begin
        ln_sel = (VPU_LANES == 2) ? elem_p[3] : 1'b0;
        el_loc = elem_p[2:0];
      end

      ln_old_m = (VPU_LANES == 2 && ln_sel) ? sh_hold_vd_old_q[DATA_W-128 +: 8] : sh_hold_vd_old_q[7:0];
      v0_m     = (VPU_LANES == 2 && ln_sel) ? sh_hold_mask_q[MASK_W-1 -: 16]    : sh_hold_mask_q[15:0];
      g_idx    = {1'b0, sh_hold_meta_q.elem_base} + VL_W'(elem_p);

      unique case (el_loc)
        3'd0: begin v0_b = v0_m[0]; old_mb = ln_old_m[0]; end
        3'd1: begin v0_b = v0_m[1]; old_mb = ln_old_m[1]; end
        3'd2: begin v0_b = v0_m[2]; old_mb = ln_old_m[2]; end
        3'd3: begin v0_b = v0_m[3]; old_mb = ln_old_m[3]; end
        3'd4: begin v0_b = v0_m[4]; old_mb = ln_old_m[4]; end
        3'd5: begin v0_b = v0_m[5]; old_mb = ln_old_m[5]; end
        3'd6: begin v0_b = v0_m[6]; old_mb = ln_old_m[6]; end
        3'd7: begin v0_b = v0_m[7]; old_mb = ln_old_m[7]; end
      endcase

      pre_vs  = !sh_hold_meta_q.is_wasm && (g_idx < {1'b0, sh_hold_meta_q.vstart});
      in_tl   = !sh_hold_meta_q.is_wasm && (g_idx >= sh_hold_meta_q.vl);
      m_off   = !sh_hold_meta_q.is_wasm && !pre_vs && !in_tl && sh_hold_meta_q.mask_en && !v0_b;
      is_act  = sh_hold_meta_q.is_wasm || (!pre_vs && !in_tl && !m_off);
      cmp_bit = aux_res_bits_q[0] ^ aux_cmp_inv_q;

      out_m = prev_m;
      if (aux_is_cmp_q) begin
        if (sh_hold_meta_q.is_wasm) m_val = cmp_bit;
        else if (pre_vs)            m_val = old_mb;
        else if (in_tl)             m_val = sh_hold_meta_q.vta ? 1'b1 : old_mb;
        else if (m_off)             m_val = sh_hold_meta_q.vma ? 1'b1 : old_mb;
        else                        m_val = cmp_bit;
        for (int ln = 0; ln < VPU_LANES; ln++) begin
          if (ln[0] == ln_sel) begin
            unique case (el_loc)
              3'd0: out_m[ln*16 + 0] = m_val;
              3'd1: out_m[ln*16 + 1] = m_val;
              3'd2: out_m[ln*16 + 2] = m_val;
              3'd3: out_m[ln*16 + 3] = m_val;
              3'd4: out_m[ln*16 + 4] = m_val;
              3'd5: out_m[ln*16 + 5] = m_val;
              3'd6: out_m[ln*16 + 6] = m_val;
              3'd7: out_m[ln*16 + 7] = m_val;
            endcase
          end
        end
      end

      // Dedicated `aux_elem_old_q` drives `old_e` mux (keeps `aux_elem_ext_q` & `aux_elem_pack_n_q` FO low -> MODE=1 N45 > 650 MHz!)
      begin
        logic       ln_old_sel;
        logic [2:0] el_old;
        logic [127:0] ln_old_e;
        if (aux_is_fp64_q) begin
          ln_old_sel = (VPU_LANES == 2) ? aux_elem_old_q[1] : 1'b0;
          el_old     = {2'd0, aux_elem_old_q[0]};
        end else if (aux_dst_fmt_pack_q == FP_FMT_S) begin
          ln_old_sel = (VPU_LANES == 2) ? aux_elem_old_q[2] : 1'b0;
          el_old     = {1'b0, aux_elem_old_q[1:0]};
        end else begin
          ln_old_sel = (VPU_LANES == 2) ? aux_elem_old_q[3] : 1'b0;
          el_old     = aux_elem_old_q[2:0];
        end
        ln_old_e = (VPU_LANES == 2 && ln_old_sel) ? sh_hold_vd_old_q[DATA_W-1 -: 128] : sh_hold_vd_old_q[127:0];
        if (aux_is_narrow_q) begin
          old_e = {32'd0, (el_old[0] ? ln_old_e[63:32] : ln_old_e[31:0])};
        end else if (aux_is_fp64_q) begin
          old_e = el_old[0] ? ln_old_e[127:64] : ln_old_e[63:0];
        end else if (aux_dst_fmt_pack_q == FP_FMT_S) begin
          unique case (el_old[1:0])
            2'd0: old_e = {32'd0, ln_old_e[31:0]};
            2'd1: old_e = {32'd0, ln_old_e[63:32]};
            2'd2: old_e = {32'd0, ln_old_e[95:64]};
            2'd3: old_e = {32'd0, ln_old_e[127:96]};
          endcase
        end else begin
          unique case (el_old)
            3'd0: old_e = {48'd0, ln_old_e[15:0]};
            3'd1: old_e = {48'd0, ln_old_e[31:16]};
            3'd2: old_e = {48'd0, ln_old_e[47:32]};
            3'd3: old_e = {48'd0, ln_old_e[63:48]};
            3'd4: old_e = {48'd0, ln_old_e[79:64]};
            3'd5: old_e = {48'd0, ln_old_e[95:80]};
            3'd6: old_e = {48'd0, ln_old_e[111:96]};
            3'd7: old_e = {48'd0, ln_old_e[127:112]};
          endcase
        end
      end

      if (aux_is_cmp_q && sh_hold_meta_q.is_wasm) el_d = {64{cmp_bit}};
      else if (pre_vs)                            el_d = old_e;
      else if (in_tl)                             el_d = sh_hold_meta_q.vta ? 64'hFFFF_FFFF_FFFF_FFFF : old_e;
      else if (m_off)                             el_d = sh_hold_meta_q.vma ? 64'hFFFF_FFFF_FFFF_FFFF : old_e;
      else                                        el_d = aux_res_bits_q;

      // Per-64b-slice element decode using strictly unmergeable `aux_elem_pack_d_q[s]` (FO 262 -> <= 68!)
      out_d = prev_d;
      for (int s = 0; s < VPU_LANES*2; s++) begin
        logic [3:0] ep_s;
        logic       ln_s;
        logic [2:0] el_s;
        ep_s = aux_elem_pack_d_q[s] ^ {4{!s[0]}};
        if (aux_is_fp64_q) begin
          ln_s = (VPU_LANES == 2) ? ep_s[1] : 1'b0;
          el_s = {2'd0, ep_s[0]};
        end else if (aux_dst_fmt_pack_q == FP_FMT_S) begin
          ln_s = (VPU_LANES == 2) ? ep_s[2] : 1'b0;
          el_s = {1'b0, ep_s[1:0]};
        end else begin
          ln_s = (VPU_LANES == 2) ? ep_s[3] : 1'b0;
          el_s = ep_s[2:0];
        end
        if (s[1] == ln_s) begin
          if (aux_is_narrow_q) begin
            if (!s[0]) begin
              if (el_s[0]) out_d[s*64 + 32 +: 32] = el_d[31:0];
              else         out_d[s*64      +: 32] = el_d[31:0];
            end
          end else if (aux_is_fp64_q) begin
            if (el_s[0] == s[0]) out_d[s*64 +: 64] = el_d;
          end else if (aux_dst_fmt_pack_q == FP_FMT_S) begin
            if (el_s[1] == s[0]) begin
              if (el_s[0]) out_d[s*64 + 32 +: 32] = el_d[31:0];
              else         out_d[s*64      +: 32] = el_d[31:0];
            end
          end else begin
            if (el_s[2] == s[0]) begin
              unique case (el_s[1:0])
                2'd0: out_d[s*64 +  0 +: 16] = el_d[15:0];
                2'd1: out_d[s*64 + 16 +: 16] = el_d[15:0];
                2'd2: out_d[s*64 + 32 +: 16] = el_d[15:0];
                2'd3: out_d[s*64 + 48 +: 16] = el_d[15:0];
              endcase
            end
          end
        end
      end

      aux_pack_data_c  = out_d;
      aux_pack_mask_c  = out_m;
      aux_pack_flags_c = ((aux_elem_q == 4'd0) ? 5'd0 : aux_acc_flags_q) | (is_act ? aux_res_flags_q : 5'd0);
      // AUX_RET drives out_fifo directly from registered sh_hold_vd_old_q / aux_acc_mask_q / aux_acc_flags_q!
      aux_ret_flags_c  = aux_acc_flags_q;
      if (aux_ret_is_mask_c) begin
        aux_ret_data_c = '0;
        for (int ln = 0; ln < VPU_LANES; ln++) aux_ret_data_c[ln*128 +: 16] = aux_acc_mask_q[ln*16 +: 16];
      end else begin
        aux_ret_data_c = sh_hold_vd_old_q;
      end
    end

    assign aux_vd_wr_en_c      = aux_acc_we_q;
    assign aux_vd_wr_data_c    = aux_pack_data_c;

    // ---- Combinational next-state & next-iter (feeds 1-cycle-early pre-registered DE enables)
    aux_st_e    aux_st_next_c;
    logic [5:0] aux_iter_next_c;
    assign aux_vd_wr_en_next_c = (aux_st_next_c == AUX_PACK) && !aux_ret_is_mask_c;
    always_comb begin : aux_next_st_comb
      aux_st_next_c   = aux_st_q;
      aux_iter_next_c = aux_iter_q;
      unique case (aux_st_q)
        AUX_IDLE: begin
          if (aux_start_c) begin
            aux_st_next_c   = AUX_EXT;
            aux_iter_next_c = 6'd0;
          end
        end
        AUX_EXT: aux_st_next_c = AUX_UNP_A;
        AUX_UNP_A: begin
          if (aux_is_cvt_if_q)      aux_st_next_c = aux_if_zero_c ? AUX_PACK : AUX_NORM_COARSE;
          else if (aux_need_b_q)    aux_st_next_c = AUX_UNP_B;
          else if (aux_need_c_q)    aux_st_next_c = AUX_UNP_C;
          else                      aux_st_next_c = AUX_DEC;
        end
        AUX_UNP_B: aux_st_next_c = aux_need_c_q ? AUX_UNP_C : AUX_DEC;
        AUX_UNP_C: aux_st_next_c = AUX_DEC;
        AUX_DEC: begin
          if (aux_dec_done_c) begin
            aux_st_next_c = AUX_PACK;
          end else if (aux_dec_to_rnd_c) begin
            aux_st_next_c = AUX_RND1;
          end else if (aux_is_cvt_fi_q) begin
            aux_st_next_c = AUX_FI1;
          end else if (aux_is_div_q || aux_is_sqrt_q) begin
            aux_iter_next_c = (aux_dst_fmt_q == FP_FMT_D) ? 6'd55 : 6'd26;
            aux_st_next_c   = AUX_DS_STEP;
          end else if (aux_is_addsub_q) begin
            aux_st_next_c = AUX_FMA_ALIGN1;
          end else begin
            aux_iter_next_c = 6'd0;
            aux_st_next_c   = AUX_MUL;
          end
        end
        AUX_MUL: begin
          if (aux_iter_q == 6'd9) aux_st_next_c   = AUX_MUL_CPA_LO;
          else                    aux_iter_next_c = aux_iter_q + 6'd1;
        end
        AUX_MUL_CPA_LO:  aux_st_next_c = AUX_MUL_CPA_HI;
        AUX_MUL_CPA_HI:  aux_st_next_c = AUX_FMA_ALIGN1;
        AUX_FMA_ALIGN1:  aux_st_next_c = AUX_FMA_ALIGN2;
        AUX_FMA_ALIGN2:  aux_st_next_c = AUX_FMA_ADD_LO;
        AUX_FMA_ADD_LO:  aux_st_next_c = AUX_FMA_ADD_HI;
        // Fast-jump to AUX_RND1 on carry-out overflow: eliminates `aux_ps_q[53:0]` self-feedback
        // (`opt_dff` a31oi_4 = 1.54 ns on `/DE`) AND saves 2 normalization cycles!
        AUX_FMA_ADD_HI:  aux_st_next_c = (!aux_eff_sub_q && aux_add54_c[54]) ? AUX_RND1 : AUX_NORM_COARSE;
        AUX_NORM_COARSE: aux_st_next_c = aux_nc_zero_c ? AUX_PACK : AUX_NORM_FINE;
        AUX_NORM_FINE:   aux_st_next_c = AUX_RND1;
        AUX_DS_STEP: begin
          if (aux_iter_q == 6'd1) aux_st_next_c   = AUX_RND1;
          else                    aux_iter_next_c = aux_iter_q - 6'd1;
        end
        AUX_FI1:  aux_st_next_c = AUX_FI2;
        AUX_FI2:  aux_st_next_c = AUX_PACK;
        AUX_RND1: aux_st_next_c = AUX_RND2;
        AUX_RND2: aux_st_next_c = AUX_PACK;
        AUX_PACK: aux_st_next_c = (aux_elem_q == aux_last_elem_q) ? AUX_RET : AUX_EXT;
        AUX_RET:  aux_st_next_c = AUX_IDLE;
        default:  aux_st_next_c = AUX_IDLE;
      endcase
    end

    // ---- Resettable AUX FSM & decoded control FFs (`slang-tidy` PASS!)
    always_ff @(posedge clk_i) begin : aux_ctrl_ff
      if (rst_i || flush_i) begin
        aux_st_q          <= AUX_IDLE;
        aux_busy_q        <= 1'b0;
        aux_elem_q        <= 4'd0;
        aux_elem_ext_q    <= 4'd0;
        aux_elem_old_q    <= 4'd0;
        aux_elem_pack_n_q <= 4'hF;
        for (int s = 0; s < VPU_LANES*2; s++) aux_elem_pack_d_q[s] <= {4{!s[0]}};
        aux_pa105_ep_q    <= 1'b1;
        aux_pa105_q       <= 8'b1010_1010;
        aux_last_elem_q  <= 4'd0;
        aux_iter_q       <= 6'd0;
        aux_op_q         <= 6'd0;
        aux_rm_q         <= 3'd0;
        aux_src_a_fmt_q       <= FP_FMT_D;
        aux_src_b_fmt_q       <= FP_FMT_D;
        aux_src_c_fmt_q       <= FP_FMT_D;
        aux_dst_fmt_q         <= FP_FMT_D;
        aux_dst_fmt_fi_n_q    <= ~FP_FMT_D;
        aux_dst_fmt_rnd_n_q   <= ~FP_FMT_D;
        aux_dst_fmt_est_n_q   <= ~FP_FMT_D;
        aux_dst_fmt_sh_q      <= FP_FMT_D;
        aux_dst_fmt_pack_q    <= FP_FMT_D;
        aux_dst_fmt_fast_q    <= FP_FMT_D;
        aux_is_fp64_q         <= 1'b0;
        aux_is_wide32_q       <= 1'b0;
        aux_is_wcvt_q         <= 1'b0;
        aux_is_narrow_q       <= 1'b0;
        aux_is_rod_q          <= 1'b0;
        aux_is_cmp_q          <= 1'b0;
        aux_cmp_inv_q         <= 1'b0;
        aux_is_sgn_q          <= 1'b0;
        aux_is_addsub_q       <= 1'b0;
        aux_is_mul_q          <= 1'b0;
        aux_neg_p_q           <= 1'b0;
        aux_neg_c_q           <= 1'b0;
        aux_is_fast_q         <= 1'b0;
        aux_is_est_cls_q      <= 1'b0;
        aux_is_div_q          <= 1'b0;
        aux_is_sqrt_q         <= 1'b0;
        aux_ua_sign_est_n_q   <= 1'b1;
        aux_ua_sign_oth_q     <= 1'b0;
        aux_is_fast_hi_n_q    <= 1'b1;
        aux_is_est_cls_hi_n_q <= 1'b1;
        aux_sqrt_r_q          <= 4'd0;
        aux_sqrt_t_n_q        <= 4'hF;
        for (int s = 0; s < 4; s++) aux_fi1_shl_q[s] <= 4'd0;
        aux_ua_exp0_sq_q      <= 4'b1010;
        aux_fi1_shr_q         <= 6'd0;
        aux_fi1_shr_ovf_q     <= 1'b0;
        aux_add54_lo_q        <= 8'b1010_1010;
        aux_is_cvt_fi_q  <= 1'b0;
        aux_is_cvt_if_q  <= 1'b0;
        aux_is_cvt_ff_q  <= 1'b0;
        aux_need_b_q     <= 1'b0;
        aux_need_c_q     <= 1'b0;
        aux_acc_flags_q  <= 5'd0;
        aux_ext_we_q     <= 3'd0;
        aux_ua_we_q      <= 1'b0;
        aux_ub_we_q      <= 1'b0;
        aux_uc_we_q      <= 1'b0;
        aux_mul_we_q     <= 1'b0;
        aux_res_we_q     <= 1'b0;
        aux_sig56_we_q   <= 1'b0;
        aux_exp_we_q     <= 1'b0;
        aux_ps_lo_we_q   <= 1'b0;
        aux_ps_hi_we_q   <= 1'b0;
        aux_pc_lo_we_q   <= 1'b0;
        aux_pc_hi_we_q   <= 1'b0;
        aux_acc_we_q     <= '0;
      end else begin
        aux_st_q       <= aux_st_next_c;
        aux_busy_q     <= aux_start_c || (aux_busy_q && (aux_st_q != AUX_RET));
        aux_iter_q     <= aux_iter_next_c;

        // Pre-registered 1-cycle-early DE enables (direct FF->DE, <=72 FFs each!)
        aux_ext_we_q   <= {3{(aux_st_next_c == AUX_EXT)}};
        aux_ua_we_q    <= (aux_st_next_c == AUX_UNP_A);
        aux_ub_we_q    <= (aux_st_next_c == AUX_UNP_B);
        aux_uc_we_q    <= (aux_st_next_c == AUX_UNP_C);
        aux_mul_we_q   <= (aux_st_next_c == AUX_MUL);
        aux_res_we_q   <= (aux_st_next_c == AUX_UNP_A) || (aux_st_next_c == AUX_DEC) ||
                          (aux_st_next_c == AUX_NORM_COARSE) || (aux_st_next_c == AUX_FI2) ||
                          (aux_st_next_c == AUX_RND2);
        aux_sig56_we_q <= (aux_st_next_c == AUX_DEC) || (aux_st_next_c == AUX_FMA_ADD_HI) ||
                          (aux_st_next_c == AUX_NORM_FINE) ||
                          ((aux_st_next_c == AUX_DS_STEP) && (aux_iter_next_c == 6'd1));
        aux_exp_we_q   <= (aux_st_next_c == AUX_UNP_A) || (aux_st_next_c == AUX_DEC) ||
                          (aux_st_next_c == AUX_FMA_ALIGN1) || (aux_st_next_c == AUX_FMA_ADD_HI) ||
                          (aux_st_next_c == AUX_NORM_COARSE) || (aux_st_next_c == AUX_NORM_FINE) ||
                          (aux_st_next_c == AUX_RND1);
        aux_ps_lo_we_q <= (aux_st_next_c == AUX_UNP_A) || (aux_st_next_c == AUX_DEC) ||
                          ((aux_st_next_c == AUX_MUL) && (aux_iter_next_c != 6'd0)) ||
                          (aux_st_next_c == AUX_MUL_CPA_LO) || (aux_st_next_c == AUX_FMA_ALIGN1) ||
                          (aux_st_next_c == AUX_FMA_ADD_LO) ||
                          (aux_st_next_c == AUX_NORM_COARSE) || (aux_st_next_c == AUX_DS_STEP) ||
                          (aux_st_next_c == AUX_FI1) || (aux_st_next_c == AUX_RND1);
        aux_ps_hi_we_q <= (aux_st_next_c == AUX_UNP_A) || (aux_st_next_c == AUX_DEC) ||
                          ((aux_st_next_c == AUX_MUL) && (aux_iter_next_c != 6'd0)) ||
                          (aux_st_next_c == AUX_MUL_CPA_HI) || (aux_st_next_c == AUX_FMA_ALIGN1) ||
                          (aux_st_next_c == AUX_FMA_ADD_HI) || (aux_st_next_c == AUX_NORM_COARSE) ||
                          (aux_st_next_c == AUX_DS_STEP) || (aux_st_next_c == AUX_FI1);
        aux_pc_lo_we_q <= (aux_st_next_c == AUX_DEC) ||
                          ((aux_st_next_c == AUX_MUL) && (aux_iter_next_c != 6'd0)) ||
                          (aux_st_next_c == AUX_FMA_ALIGN1) || (aux_st_next_c == AUX_FMA_ALIGN2) ||
                          (aux_st_next_c == AUX_DS_STEP);
        aux_pc_hi_we_q <= (aux_st_next_c == AUX_DEC) ||
                          ((aux_st_next_c == AUX_MUL) && (aux_iter_next_c != 6'd0)) ||
                          (aux_st_next_c == AUX_FMA_ALIGN1) || (aux_st_next_c == AUX_FMA_ALIGN2) ||
                          (aux_st_next_c == AUX_DS_STEP);
        aux_acc_we_q[0] <= (aux_st_next_c == AUX_PACK);
        for (int s = 1; s < VPU_LANES*2; s++) begin
          if ((aux_st_next_c == AUX_PACK) || aux_acc_we_q[s] || (aux_st_q == aux_st_e'(5'd2 + 5'(s))))
            aux_acc_we_q[s] <= (aux_st_next_c == AUX_PACK);
        end

        if ((aux_st_q == AUX_IDLE) && aux_start_c) begin
          logic [5:0] op_v;
          logic       is_w32, is_wcvt, is_nar, is_add, is_mul, is_fma, is_div, is_sqrt;
          logic       is_fi, is_if, is_ff, is_ec, is_fast;
          op_v    = eff_meta_c.op;
          is_w32  = (op_v >= VFOP_WFADD) && (op_v <= VFOP_WFNMSAC);
          is_wcvt = eff_is_fp64_exec_c && (op_v == VFOP_WCVT_FF);
          is_nar  = eff_is_fp64_exec_c && ((op_v == VFOP_NCVT_FF) || (op_v == VFOP_NCVT_ROD));
          is_add  = (op_v == VFOP_ADD) || (op_v == VFOP_SUB) || (op_v == VFOP_RSUB) ||
                    (op_v == VFOP_WFADD) || (op_v == VFOP_WFSUB);
          is_mul  = (op_v == VFOP_MUL) || (op_v == VFOP_WFMUL);
          is_fma  = is_add || is_mul ||
                    ((op_v >= VFOP_MACC) && (op_v <= VFOP_NMSUB)) ||
                    ((op_v >= VFOP_WFMACC) && (op_v <= VFOP_WFNMSAC));
          is_div  = (op_v == VFOP_DIV) || (op_v == VFOP_RDIV);
          is_sqrt = (op_v == VFOP_SQRT);
          is_fi   = (op_v == VFOP_CVT_XU_F) || (op_v == VFOP_CVT_X_F) ||
                    (op_v == VFOP_CVT_RTZ_XU) || (op_v == VFOP_CVT_RTZ_X);
          is_if   = (op_v == VFOP_CVT_F_XU) || (op_v == VFOP_CVT_F_X);
          is_ff   = is_wcvt || is_nar;
          is_ec   = (op_v == VFOP_CLASS) || (op_v == VFOP_REC7) || (op_v == VFOP_RSQRT7);
          is_fast = ((op_v >= VFOP_MIN) && (op_v <= VFOP_MFGE));

          aux_elem_q        <= 4'd0;
          aux_elem_ext_q    <= 4'd0;
          aux_elem_old_q    <= 4'd0;
          aux_elem_pack_n_q <= 4'hF;
          for (int s = 0; s < VPU_LANES*2; s++) aux_elem_pack_d_q[s] <= {4{!s[0]}};
          aux_last_elem_q  <= eff_is_fp64_exec_c ? 4'(VPU_LANES*2 - 1)
                                                 : ((eff_meta_c.fp_fmt == FP_FMT_S) ? 4'(VPU_LANES*4 - 1)
                                                                                    : 4'(VPU_LANES*8 - 1));
          aux_op_q         <= op_v;
          aux_rm_q         <= ((op_v == VFOP_CVT_RTZ_XU) || (op_v == VFOP_CVT_RTZ_X))
                              ? mosaic_pkg::FP_RM_RTZ : eff_meta_c.frm;
          aux_is_fp64_q    <= eff_is_fp64_exec_c;
          aux_is_wide32_q  <= is_w32;
          aux_is_wcvt_q    <= is_wcvt;
          aux_is_narrow_q  <= is_nar;
          aux_is_rod_q     <= (op_v == VFOP_NCVT_ROD);
          aux_is_cmp_q     <= (op_v >= VFOP_MFEQ) && (op_v <= VFOP_MFGE);
          aux_cmp_inv_q    <= (op_v == VFOP_MFNE);
          aux_is_sgn_q     <= (op_v == VFOP_CVT_X_F) || (op_v == VFOP_CVT_RTZ_X) || (op_v == VFOP_CVT_F_X);
          aux_is_addsub_q  <= is_add;
          aux_is_mul_q     <= is_mul;
          aux_neg_p_q      <= (op_v == VFOP_NMACC) || (op_v == VFOP_NMSAC) ||
                              (op_v == VFOP_NMADD) || (op_v == VFOP_NMSUB) ||
                              (op_v == VFOP_WFNMACC) || (op_v == VFOP_WFNMSAC);
          aux_neg_c_q      <= (op_v == VFOP_SUB) || (op_v == VFOP_RSUB) || (op_v == VFOP_WFSUB) ||
                              (op_v == VFOP_NMACC) || (op_v == VFOP_MSAC) ||
                              (op_v == VFOP_NMADD) || (op_v == VFOP_MSUB) ||
                              (op_v == VFOP_WFNMACC) || (op_v == VFOP_WFMSAC);
          aux_is_fast_q         <= is_fast;
          aux_is_est_cls_q      <= is_ec;
          aux_is_div_q          <= is_div;
          aux_is_sqrt_q         <= is_sqrt;
          aux_is_fast_hi_n_q    <= ~is_fast;
          aux_is_est_cls_hi_n_q <= ~is_ec;
          aux_sqrt_r_q          <= {4{is_sqrt}};
          aux_sqrt_t_n_q        <= {4{~is_sqrt}};
          aux_is_cvt_fi_q  <= is_fi;
          aux_is_cvt_if_q  <= is_if;
          aux_is_cvt_ff_q  <= is_ff;
          aux_need_b_q     <= is_fast || is_div || (is_fma && !is_add);
          aux_need_c_q     <= is_fma && !is_mul;
          aux_acc_flags_q  <= 5'd0;

          if (is_w32) begin
            aux_src_a_fmt_q     <= ((eff_meta_c.form == 2'd3) && is_add) ? FP_FMT_D : FP_FMT_S;
            aux_src_b_fmt_q     <= FP_FMT_S;
            aux_src_c_fmt_q     <= is_add ? FP_FMT_S : FP_FMT_D;
            aux_dst_fmt_q       <= FP_FMT_D;
            aux_dst_fmt_fi_n_q  <= ~FP_FMT_D;
            aux_dst_fmt_rnd_n_q <= ~FP_FMT_D;
            aux_dst_fmt_est_n_q <= ~FP_FMT_D;
            aux_dst_fmt_sh_q    <= FP_FMT_D;
            aux_dst_fmt_pack_q  <= FP_FMT_D;
            aux_dst_fmt_fast_q  <= FP_FMT_D;
          end else if (is_wcvt) begin
            aux_src_a_fmt_q     <= FP_FMT_S;
            aux_src_b_fmt_q     <= FP_FMT_S;
            aux_src_c_fmt_q     <= FP_FMT_D;
            aux_dst_fmt_q       <= FP_FMT_D;
            aux_dst_fmt_fi_n_q  <= ~FP_FMT_D;
            aux_dst_fmt_rnd_n_q <= ~FP_FMT_D;
            aux_dst_fmt_est_n_q <= ~FP_FMT_D;
            aux_dst_fmt_sh_q    <= FP_FMT_D;
            aux_dst_fmt_pack_q  <= FP_FMT_D;
            aux_dst_fmt_fast_q  <= FP_FMT_D;
          end else if (is_nar) begin
            aux_src_a_fmt_q     <= FP_FMT_D;
            aux_src_b_fmt_q     <= FP_FMT_D;
            aux_src_c_fmt_q     <= FP_FMT_S;
            aux_dst_fmt_q       <= FP_FMT_S;
            aux_dst_fmt_fi_n_q  <= ~FP_FMT_S;
            aux_dst_fmt_rnd_n_q <= ~FP_FMT_S;
            aux_dst_fmt_est_n_q <= ~FP_FMT_S;
            aux_dst_fmt_sh_q    <= FP_FMT_S;
            aux_dst_fmt_pack_q  <= FP_FMT_S;
            aux_dst_fmt_fast_q  <= FP_FMT_S;
          end else if (eff_is_fp64_exec_c) begin
            aux_src_a_fmt_q     <= FP_FMT_D;
            aux_src_b_fmt_q     <= FP_FMT_D;
            aux_src_c_fmt_q     <= FP_FMT_D;
            aux_dst_fmt_q       <= FP_FMT_D;
            aux_dst_fmt_fi_n_q  <= ~FP_FMT_D;
            aux_dst_fmt_rnd_n_q <= ~FP_FMT_D;
            aux_dst_fmt_est_n_q <= ~FP_FMT_D;
            aux_dst_fmt_sh_q    <= FP_FMT_D;
            aux_dst_fmt_pack_q  <= FP_FMT_D;
            aux_dst_fmt_fast_q  <= FP_FMT_D;
          end else begin
            aux_src_a_fmt_q     <= eff_meta_c.fp_fmt;
            aux_src_b_fmt_q     <= eff_meta_c.fp_fmt;
            aux_src_c_fmt_q     <= eff_meta_c.fp_fmt;
            aux_dst_fmt_q       <= eff_meta_c.fp_fmt;
            aux_dst_fmt_fi_n_q  <= ~eff_meta_c.fp_fmt;
            aux_dst_fmt_rnd_n_q <= ~eff_meta_c.fp_fmt;
            aux_dst_fmt_est_n_q <= ~eff_meta_c.fp_fmt;
            aux_dst_fmt_sh_q    <= eff_meta_c.fp_fmt;
            aux_dst_fmt_pack_q  <= eff_meta_c.fp_fmt;
            aux_dst_fmt_fast_q  <= eff_meta_c.fp_fmt;
          end
        end else if (aux_st_q == AUX_PACK) begin
          aux_acc_flags_q <= aux_pack_flags_c;
          if (aux_elem_q != aux_last_elem_q) begin
            aux_elem_q        <= aux_elem_q + 4'd1;
            aux_elem_ext_q    <= aux_elem_q + 4'd1;
            aux_elem_old_q    <= aux_elem_q + 4'd1;
            aux_elem_pack_n_q <= ~(aux_elem_q + 4'd1);
            for (int s = 0; s < VPU_LANES*2; s++) aux_elem_pack_d_q[s] <= (aux_elem_q + 4'd1) ^ {4{!s[0]}};
          end
        end else if (aux_st_q == AUX_RET) begin
          aux_acc_flags_q <= 5'd0;
        end else begin
          // Distinct benign reloads while stationary -> prevents Yosys opt_merge across split fanout copies!
          for (int s = 0; s < VPU_LANES*2; s++) begin
            if (aux_st_q == aux_st_e'(5'd2 + 5'(s))) aux_elem_pack_d_q[s] <= aux_elem_q ^ {4{!s[0]}};
          end
          if (aux_st_q == AUX_UNP_B) begin
            aux_elem_old_q        <= aux_elem_q;
            aux_dst_fmt_est_n_q   <= ~aux_dst_fmt_q;
          end
          if (aux_st_q == AUX_EXT) begin
            aux_is_fast_hi_n_q    <= ~aux_is_fast_q;
            aux_is_est_cls_hi_n_q <= ~aux_is_est_cls_q;
            aux_dst_fmt_fi_n_q    <= ~aux_dst_fmt_q;
          end
          if (aux_st_q == AUX_UNP_A) begin
            aux_dst_fmt_rnd_n_q   <= ~aux_dst_fmt_q;
          end
          if (aux_st_q == AUX_DEC) begin
            aux_dst_fmt_sh_q      <= aux_dst_fmt_q;
          end
          if (aux_st_q == AUX_UNP_C) begin
            aux_dst_fmt_pack_q    <= aux_dst_fmt_q;
          end
          if (aux_st_q == AUX_FI1) begin
            aux_dst_fmt_fast_q    <= aux_dst_fmt_q;
          end
          for (int i = 0; i < 4; i++) begin
            if (aux_st_q == aux_st_e'(5'd1 + 5'(i))) aux_sqrt_r_q[i]   <= aux_is_sqrt_q;
            if (aux_st_q == aux_st_e'(5'd5 + 5'(i))) aux_sqrt_t_n_q[i] <= ~aux_is_sqrt_q;
          end
        end

        // Pre-register 4x16b AUX_FI1 left-shift & right-shift in AUX_DEC (caps Sky130HD FO <= 16!)
        for (int s = 0; s < 4; s++) begin
          if ((aux_st_q == AUX_DEC) || (aux_st_q == aux_st_e'(5'd1 + 5'(s)))) begin
            aux_fi1_shl_q[s] <= aux_ua_q.exp[3:0] - 4'd4;
          end
        end
        if (aux_st_q == AUX_DEC) begin
          logic signed [12:0] sh_r_dec_v;
          sh_r_dec_v         = 13'sd52 - aux_ua_q.exp;
          aux_fi1_shr_q     <= sh_r_dec_v[5:0];
          aux_fi1_shr_ovf_q <= (sh_r_dec_v >= 13'sd56);
        end

        // 4x14b unmergeable `aux_ua_q.exp[0]` copies for SQRT rad112 mux (kills 101-load 2.54 ns edfxtp_1!)
        for (int q = 0; q < 4; q++) begin
          if (aux_ua_we_q)                              aux_ua_exp0_sq_q[q] <= aux_unp_out_c.exp[0] ^ q[0];
          else if (aux_st_q == aux_st_e'(5'd6 + 5'(q))) aux_ua_exp0_sq_q[q] <= aux_ua_q.exp[0]      ^ q[0];
        end

        // 8x14-mux unmergeable pre-registered `aux_add54_lo_q` (FO <= 14 each; kills 1.63 ns 4-buffer CPA tree!)
        begin
          logic lo_nxt_v;
          lo_nxt_v = (aux_st_next_c == AUX_MUL_CPA_LO) || (aux_st_next_c == AUX_FMA_ADD_LO);
          for (int q = 0; q < 8; q++) begin
            if (lo_nxt_v || (aux_add54_lo_q[q] ^ q[0]) || (aux_st_q == aux_st_e'(5'd13 + 5'(q))))
              aux_add54_lo_q[q] <= lo_nxt_v ^ q[0];
          end
        end

        // Dedicated unmergeable `aux_ua_q.sign` copies for EST/CLS & OTHER (caps Sky130HD FO <= 14 -> -1.58 ns!)
        if (aux_ua_we_q)                 aux_ua_sign_est_n_q <= ~aux_unp_out_c.sign;
        else if (aux_st_q == AUX_UNP_B)  aux_ua_sign_est_n_q <= ~aux_ua_q.sign;
        if (aux_ua_we_q)                 aux_ua_sign_oth_q   <=  aux_unp_out_c.sign;
        else if (aux_st_q == AUX_UNP_C)  aux_ua_sign_oth_q   <=  aux_ua_q.sign;

        // Pre-register dedicated `aux_pa105_ep_q` (13 loads) & 8x strictly unmergeable `aux_pa105_q` (<=14 loads each!)
        if ((aux_st_q == AUX_DEC) || (aux_st_q == AUX_MUL_CPA_LO)) aux_pa105_ep_q <= 1'b1;
        else if (aux_st_q == AUX_MUL_CPA_HI)                       aux_pa105_ep_q <= ~aux_add54_c[51];
        for (int q = 0; q < 8; q++) begin
          if ((aux_st_q == AUX_DEC) || ((aux_st_q == AUX_MUL) && (aux_iter_q == 6'(q))))
            aux_pa105_q[q] <= q[0];
          else if (aux_st_q == AUX_MUL_CPA_HI)
            aux_pa105_q[q] <= aux_add54_c[51] ^ q[0];
        end
      end
    end

    // ---- Clock-only bulk AUX datapath FFs (no reset; direct 1-FF DE enables -> ZERO a2111oi_0!)
    always_ff @(posedge clk_i) begin : aux_dp_ff
      if (aux_ext_we_q[0]) aux_raw_a_q <= aux_ext_a_c;
      if (aux_ext_we_q[1]) aux_raw_b_q <= aux_ext_b_c;
      if (aux_ext_we_q[2]) aux_raw_c_q <= aux_ext_c_c;

      if (aux_ua_we_q) aux_ua_q <= aux_unp_out_c;
      if (aux_ub_we_q) aux_ub_q <= aux_unp_out_c;
      if (aux_uc_we_q) aux_uc_q <= aux_unp_out_c;

      if (aux_mul_we_q) begin
        aux_p36_s_q  <= aux_mul18_csa_c.s;
        aux_p36_c_q  <= aux_mul18_csa_c.c[35:1];
        aux_sh_idx_q <= aux_mul_sh_next_c;
      end

      if (aux_res_we_q) begin
        unique case (aux_st_q)
          AUX_UNP_A: begin
            aux_res_bits_q  <= aux_zero(1'b0, aux_dst_fmt_pack_q);
            aux_res_flags_q <= 5'd0;
          end
          AUX_DEC: begin
            aux_res_bits_q  <= aux_dec_bits_c;
            aux_res_flags_q <= aux_dec_flags_c;
          end
          AUX_NORM_COARSE: begin
            aux_res_bits_q  <= aux_zero(aux_eff_sub_q ? (aux_rm_q == mosaic_pkg::FP_RM_RDN) : aux_sign_q, aux_dst_fmt_pack_q);
            aux_res_flags_q <= 5'd0;
          end
          AUX_FI2: begin
            aux_res_bits_q  <= aux_fi2_bits_c;
            aux_res_flags_q <= aux_fi2_flags_c;
          end
          default: begin
            aux_res_bits_q  <= aux_rnd2_bits_c;
            aux_res_flags_q <= aux_rnd2_flags_c;
          end
        endcase
      end

      if (aux_sig56_we_q) begin
        unique case (aux_st_q)
          AUX_DEC:        aux_sig56_q <= aux_dec_sig56_c;
          AUX_FMA_ADD_HI: aux_sig56_q <= {1'b1, aux_add54_c[53:0], aux_ps_q[53]};
          AUX_NORM_FINE:  aux_sig56_q <= aux_nf_sig56_c;
          default:        aux_sig56_q <= (aux_dst_fmt_pack_q == FP_FMT_D) ? aux_ds_q_n_c : {aux_ds_q_n_c[26:0], 29'd0};
        endcase
      end

      if (aux_ps_lo_we_q) begin
        unique case (aux_st_q)
          AUX_UNP_A:                      aux_ps_q[53:0] <= {aux_if_mag_c[9:0], 44'd0};
          AUX_DEC:                        aux_ps_q[53:0] <= (aux_is_div_q || aux_is_sqrt_q) ? aux_dec_rad_c[53:0]
                                                          : (aux_is_addsub_q ? {aux_ua_q.mant[1:0], 52'd0} : 54'd0);
          AUX_MUL:                        aux_ps_q[53:0] <= aux_mul_csa_c.s[53:0];
          AUX_MUL_CPA_LO, AUX_FMA_ADD_LO: aux_ps_q[53:0] <= aux_add54_c[53:0];
          AUX_FMA_ALIGN1:                 aux_ps_q[53:0] <= aux_al1_big_c[53:0];
          AUX_NORM_COARSE:                aux_ps_q[53:0] <= aux_nc_v_c[53:0];
          AUX_DS_STEP:                    aux_ps_q[53:0] <= {aux_ps_q[51:0], 2'b00};
          AUX_FI1:                        aux_ps_q[53:0] <= aux_fi1_q64_c[53:0];
          default:                        aux_ps_q[53:0] <= {1'b0, aux_sh56_out_c[54:2]};
        endcase
      end

      if (aux_ps_hi_we_q) begin
        unique case (aux_st_q)
          AUX_UNP_A:       aux_ps_q[109:54] <= {2'b00, aux_if_mag_c[63:10]};
          AUX_DEC:         aux_ps_q[109:54] <= (aux_is_div_q || aux_is_sqrt_q) ? aux_dec_rad_c[109:54]
                                             : (aux_is_addsub_q ? {5'd0, aux_ua_q.mant[52:2]} : 56'd0);
          AUX_MUL:         aux_ps_q[109:54] <= {2'b00, aux_mul_csa_c.s[107:54]};
          AUX_MUL_CPA_HI:  aux_ps_q[109:54] <= {2'b00, aux_add54_c[53:0]};
          AUX_FMA_ALIGN1:  aux_ps_q[109:54] <= {2'b00, aux_al1_big_c[107:54]};
          AUX_FMA_ADD_HI:  aux_ps_q[109:54] <= {2'b00, aux_add54_c[53:0]};
          AUX_NORM_COARSE: aux_ps_q[109:54] <= {2'b00, aux_nc_v_c[107:54]};
          AUX_DS_STEP:     aux_ps_q[109:54] <= aux_ps_q[107:52];
          default:         aux_ps_q[109:54] <= {46'd0, aux_fi1_q64_c[63:54]};
        endcase
      end

      if (aux_pc_lo_we_q) begin
        unique case (aux_st_q)
          AUX_DEC:        aux_pc_q[55:0] <= (aux_is_div_q || aux_is_sqrt_q) ? 56'd1 : 56'd0;
          AUX_MUL:        aux_pc_q[55:0] <= aux_mul_csa_c.c[55:0];
          AUX_FMA_ALIGN1: aux_pc_q[55:0] <= aux_al1_sml_c[55:0];
          AUX_FMA_ALIGN2: aux_pc_q[55:0] <= aux_eff_sub_q ? (~aux_al2_sh_c[55:0]) : aux_al2_sh_c[55:0];
          default:        aux_pc_q[55:0] <= aux_ds_q_n_c;
        endcase
      end

      if (aux_pc_hi_we_q) begin
        unique case (aux_st_q)
          AUX_DEC:        aux_pc_q[112:56] <= (aux_is_div_q || aux_is_sqrt_q) ? aux_dec_rem_c : 57'd0;
          AUX_MUL:        aux_pc_q[112:56] <= {5'd0, aux_mul_csa_c.c[107:56]};
          AUX_FMA_ALIGN1: aux_pc_q[112:56] <= {5'd0, aux_al1_sml_c[107:56]};
          AUX_FMA_ALIGN2: aux_pc_q[112:56] <= {5'd0, (aux_eff_sub_q ? (~aux_al2_sh_c[107:56]) : aux_al2_sh_c[107:56])};
          default:        aux_pc_q[112:56] <= aux_ds_rem_n_c;
        endcase
      end

      if (aux_acc_we_q[0]) aux_acc_mask_q <= aux_pack_mask_c;

      // Pre-registered 1-FF->DE exponent update (kills 7.30 ns Sky130HD aux_st_q->aux_exp_q/DE wall!)
      if (aux_exp_we_q) begin
        unique case (aux_st_q)
          AUX_UNP_A:       aux_exp_q <= 13'sd63;
          AUX_DEC:         aux_exp_q <= aux_dec_exp_c;
          AUX_FMA_ALIGN1:  aux_exp_q <= aux_al1_ts_c;
          AUX_FMA_ADD_HI:  aux_exp_q <= aux_exp_q + {12'd0, (!aux_eff_sub_q && aux_add54_c[54])};
          AUX_NORM_COARSE: aux_exp_q <= aux_exp_q - $signed({6'd0, aux_nc_hi_c, 5'd0});
          AUX_NORM_FINE:   aux_exp_q <= aux_exp_q - $signed({8'd0, aux_nf_lo_c});
          default:         aux_exp_q <= aux_rnd_ebase_c;
        endcase
      end

      // Small scalar AUX state flags (~20 FFs total -> low fanout directly from aux_st_q)
      unique case (aux_st_q)
        AUX_UNP_A: begin
          if (aux_is_cvt_if_q && !aux_if_zero_c) begin
            aux_sign_q    <= aux_if_sgn_c;
            aux_sticky_q  <= 1'b0;
            aux_eff_sub_q <= 1'b0;
          end
        end
        AUX_DEC: begin
          aux_p_sign_q  <= aux_dec_p_sign_c;
          aux_c_sign_q  <= aux_dec_c_sign_c;
          aux_sign_q    <= aux_dec_sign_c;
          aux_sticky_q  <= 1'b0;
          aux_eff_sub_q <= 1'b0;
          aux_sh_hi_n_q <= ~aux_al1_sh_c; // Distinct EN vs aux_sh_lo_q -> prevents Yosys opt_merge!
        end
        AUX_MUL_CPA_LO, AUX_FMA_ADD_LO: begin
          aux_cry_q <= aux_add54_c[54];
        end
        AUX_FMA_ALIGN1: begin
          aux_sh_lo_q   <= aux_al1_sh_c;
          aux_sh_hi_n_q <= ~aux_al1_sh_c;
          aux_shovf_q   <= aux_al1_shovf_c;
          aux_sign_q    <= aux_al1_sign_c;
          aux_eff_sub_q <= aux_al1_eff_sub_c;
        end
        AUX_FMA_ALIGN2: begin
          aux_cry_q    <= aux_eff_sub_q & (~aux_al2_sh_c[108]);
          aux_sticky_q <= aux_al2_sh_c[108];
        end
        AUX_FMA_ADD_HI: begin
          if (!aux_eff_sub_q && aux_add54_c[54]) begin
            aux_sticky_q <= aux_sticky_q | (|aux_ps_q[52:0]);
          end
        end
        AUX_NORM_FINE: begin
          aux_sticky_q <= aux_nf_sticky_c;
        end
        AUX_FI1: begin
          aux_fi2_ovf_q  <= aux_fi1_meta_c[3];
          aux_rnd2_grs_q <= aux_fi1_meta_c[2:0];
        end
        // NOTE (ECE 551/552 Timing Closure): DIV/SQRT final remainder sticky `|aux_pc_q[112:56]` is
        // retimed out of `AUX_DS_STEP` (`sub58_csel -> 57-OR` hit 8.10 ns Sky130HD!) into `AUX_RND1`!
        AUX_RND1: begin
          aux_rnd2_tiny_q <= aux_rnd_tiny_c;
          aux_rnd2_grs_q  <= {aux_sh56_out_c[1], aux_sh56_out_c[0],
                              (aux_sticky_q | aux_sh56_out_c[56] |
                               ((aux_is_div_q || aux_is_sqrt_q) && (|aux_pc_q[112:56])))};
        end
        default: ;
      endcase
    end

    // MODE=1 uses unified 53-bit AUX engine; tie off MODE=0 FP32 sharing wires cleanly!
    assign a32_sh_unp_bits_c  = 32'd0;
    assign a32_sh_unp_fmt_c   = 2'd0;
    assign a32_sh_rnd_sign_c  = 1'b0;
    assign a32_sh_rnd_demin_c = 10'sd0;
    assign a32_sh_rnd_tiny_c  = 1'b0;
    assign a32_sh_rnd_q24_c   = 24'd0;
    assign a32_sh_rnd_g_c     = 1'b0;
    assign a32_sh_rnd_rb_c    = 1'b0;
    assign a32_sh_rnd_sb_c    = 1'b0;
    assign a32_sh_rnd_fmt_c   = 2'd0;
    assign a32_sh_rnd_rm_c    = 3'd0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_a32_sh_c;
    assign unused_a32_sh_c = (^a32_sh_unp_out_c) ^ (^a32_sh_rnd_out_c);
    /* verilator lint_on UNUSEDSIGNAL */
  end else begin : g_aux_fp32_only
    // VEC_FP64_MODE == 0: ZERO FP64 hardware! Ultra-lean 1x-per-VPU 27-bit FP32/16/BF16 FDS engine!
    //   - Area & Fmax Fix (V6): Time-multiplexes ONE shared `fp32_unpack` (A32_EXT -> A32_UNP_A ->
    //     A32_UNP_B), shares ONE `fp32_rshift27_sticky` across CVT_FI & A32_RND1, applies `-(q+1)=~q`
    //     in A32_FI2, and uses 1-cycle A32_RET to decouple packing from `out_fifo_data_q`!
    typedef enum logic [3:0] {
      A32_IDLE  = 4'd0,
      A32_EXT   = 4'd1,
      A32_UNP_A = 4'd2,
      A32_UNP_B = 4'd3,
      A32_INIT  = 4'd4,
      A32_FI2   = 4'd5,
      A32_STEP  = 4'd6,
      A32_RND1  = 4'd7,
      A32_RND2  = 4'd8,
      A32_PACK  = 4'd9,
      A32_RET   = 4'd10
    } a32_st_e;

    a32_st_e           a32_st_q;
    logic [3:0]        a32_elem_q, a32_last_elem_q;
    logic [4:0]        a32_iter_q;
    logic [5:0]        a32_op_q;
    logic [1:0]        a32_fmt_q;
    (* keep *) logic [1:0] a32_fmt_rnd_n_q, a32_fmt_unp_n_q, a32_fmt_init_q;
    logic [2:0]        a32_rm_q;
    logic              a32_is_sqrt_q, a32_swap_ab_q, a32_need_b_q, a32_is_fast_q, a32_is_cmp_q, a32_cmp_inv_q, a32_is_sgn_q;
    logic [4:0]        a32_acc_flags_q;
    (* keep *) logic                   a32_ext_we_q, a32_unpa_we_q, a32_unpb_we_q, a32_init_we_q, a32_exp_we_q;
    (* keep *) logic                   a32_res_we_q, a32_step_we_q, a32_rad_we_q;
    (* keep *) logic [VPU_LANES*2-1:0] a32_acc_we_q;

    logic [31:0]       a32_raw_a_q, a32_raw_b_q;
    fp32_unp_t         a32_ua_q;
    logic              a32_ub_sign_q, a32_ub_zero_q, a32_ub_inf_q, a32_ub_nan_q, a32_ub_snan_q;
    logic signed [9:0] a32_ub_exp_q;
    logic [23:0]       a32_ub_mant_q;
    logic              a32_if_sgn_q, a32_if_z_q, a32_sign_q;
    logic [31:0]       a32_res_bits_q;
    logic [4:0]        a32_res_flags_q;
    logic signed [9:0] a32_exp_q;
    logic [27:0]       a32_rem_q;
    logic [26:0]       a32_q_q;
    logic [31:0]       a32_rad_q;
    logic [MASK_W-1:0] a32_acc_mask_q;
    logic              a32_busy_q;
    (* keep *) logic [2:0] a32_busy_unp_n_q;
    (* keep *) logic       a32_busy_rnd_q;

    assign aux_busy_c        = a32_busy_q;
    assign aux_busy_unp_c    = ~a32_busy_unp_n_q;
    assign aux_busy_rnd_c    = a32_busy_rnd_q;
    assign aux_iss_fire_c    = (a32_st_q == A32_PACK) && !flush_i;
    assign aux_ret_fire_c    = (a32_st_q == A32_RET) && !flush_i;
    assign aux_ret_is_mask_c = a32_is_cmp_q && !sh_hold_meta_q.is_wasm;
    assign aux_ret_wr_vrf_c  = sh_hold_meta_q.use_vrf;
    assign aux_ret_tag_c     = sh_hold_meta_q.tag;
    assign aux_ret_vd_c      = sh_hold_meta_q.vd;
    assign aux_lat_c         = 8'd8;

    // Stage A32_EXT: Static-indexed raw element extract (registered before unpack; scalar pre-splatted!)
    logic [31:0] a32_ext_a_c, a32_ext_b_c;
    always_comb begin : a32_ext_comb
      logic [127:0] ln_vs2, ln_vs1;
      logic [31:0]  e_vs2, e_vs1;
      logic         ln_sel;
      logic [2:0]   el_loc;

      if (a32_fmt_q == FP_FMT_S) begin
        ln_sel = (VPU_LANES == 2) ? a32_elem_q[2] : 1'b0;
        el_loc = {1'b0, a32_elem_q[1:0]};
      end else begin
        ln_sel = (VPU_LANES == 2) ? a32_elem_q[3] : 1'b0;
        el_loc = a32_elem_q[2:0];
      end

      ln_vs2 = (VPU_LANES == 2 && ln_sel) ? sh_hold_vs2_q[DATA_W-1 -: 128] : sh_hold_vs2_q[127:0];
      ln_vs1 = (VPU_LANES == 2 && ln_sel) ? sh_hold_vs1_q[DATA_W-1 -: 128] : sh_hold_vs1_q[127:0];

      if (a32_fmt_q == FP_FMT_S) begin
        unique case (el_loc[1:0])
          2'd0: begin e_vs2 = ln_vs2[31:0];   e_vs1 = ln_vs1[31:0];   end
          2'd1: begin e_vs2 = ln_vs2[63:32];  e_vs1 = ln_vs1[63:32];  end
          2'd2: begin e_vs2 = ln_vs2[95:64];  e_vs1 = ln_vs1[95:64];  end
          2'd3: begin e_vs2 = ln_vs2[127:96]; e_vs1 = ln_vs1[127:96]; end
        endcase
      end else begin
        unique case (el_loc)
          3'd0: begin e_vs2 = {16'd0, ln_vs2[15:0]};    e_vs1 = {16'd0, ln_vs1[15:0]};    end
          3'd1: begin e_vs2 = {16'd0, ln_vs2[31:16]};   e_vs1 = {16'd0, ln_vs1[31:16]};   end
          3'd2: begin e_vs2 = {16'd0, ln_vs2[47:32]};   e_vs1 = {16'd0, ln_vs1[47:32]};   end
          3'd3: begin e_vs2 = {16'd0, ln_vs2[63:48]};   e_vs1 = {16'd0, ln_vs1[63:48]};   end
          3'd4: begin e_vs2 = {16'd0, ln_vs2[79:64]};   e_vs1 = {16'd0, ln_vs1[79:64]};   end
          3'd5: begin e_vs2 = {16'd0, ln_vs2[95:80]};   e_vs1 = {16'd0, ln_vs1[95:80]};   end
          3'd6: begin e_vs2 = {16'd0, ln_vs2[111:96]};  e_vs1 = {16'd0, ln_vs1[111:96]};  end
          3'd7: begin e_vs2 = {16'd0, ln_vs2[127:112]}; e_vs1 = {16'd0, ln_vs1[127:112]}; end
        endcase
      end
      a32_ext_a_c = a32_swap_ab_q ? e_vs1 : e_vs2;
      a32_ext_b_c = a32_swap_ab_q ? e_vs2 : e_vs1;
    end

    // Stage A32_UNP_A / A32_UNP_B: Reuses lane-0 elem-0 `fp32_unpack` (mutually exclusive -> -0.8 kGE!) + CVT_IF abs!
    fp32_unp_t   a32_unp_out_c;
    logic [31:0] a32_if_mag_c;
    logic        a32_if_sgn_c, a32_if_z_c;
    assign a32_sh_unp_bits_c = (a32_st_q == A32_UNP_B) ? a32_raw_b_q : a32_raw_a_q;
    assign a32_sh_unp_fmt_c  = ~a32_fmt_unp_n_q;
    assign a32_unp_out_c     = a32_sh_unp_out_c;
    always_comb begin : a32_unp_comb
      logic [31:0] raw_i;
      if (a32_fmt_q == FP_FMT_S) raw_i = a32_raw_a_q;
      else if (a32_is_sgn_q)     raw_i = {{16{a32_raw_a_q[15]}}, a32_raw_a_q[15:0]};
      else                       raw_i = {16'd0, a32_raw_a_q[15:0]};
      a32_if_sgn_c = a32_is_sgn_q && raw_i[31];
      a32_if_z_c   = (raw_i == 32'd0);
      a32_if_mag_c = a32_if_sgn_c ? ((~raw_i) + 32'd1) : raw_i;
    end

    // Local compact `fp32_rshift27_sticky` shared across A32_INIT (CVT_FI) & A32_RND1
    // (Unshared from lane-0 F6 to break the STA false path `a32_fmt_rnd_n_q -> rshift27 -> round_pack_p2`!)
    logic [1:0]        a32_fmt_rnd_c;
    logic signed [9:0] a32_rnd1_demin_c;
    logic              a32_rnd1_tiny_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [27:0]       a32_sh27_out_c;
    /* verilator lint_on UNUSEDSIGNAL */
    assign a32_fmt_rnd_c  = ~a32_fmt_rnd_n_q;

    always_comb begin : a32_sh27_shared
      logic signed [9:0] emin_s, norm_sh_s, d_emin_s, sh_tiny_s, sh_r_s;
      /* verilator lint_off UNUSEDSIGNAL */
      logic signed [9:0] sh_use_s;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [26:0]       rsh_x;
      logic [4:0]        rsh_amt;
      logic              rsh_ovf;

      unique case (a32_fmt_rnd_c)
        FP_FMT_H:    begin emin_s = -10'sd14;  norm_sh_s = 10'sd14; end
        FP_FMT_BF16: begin emin_s = -10'sd126; norm_sh_s = 10'sd17; end
        default:     begin emin_s = -10'sd126; norm_sh_s = 10'sd1;  end
      endcase
      d_emin_s         = a32_exp_q - emin_s;
      a32_rnd1_demin_c = d_emin_s;
      a32_rnd1_tiny_c  = d_emin_s[9];
      sh_tiny_s        = (emin_s - a32_exp_q) + norm_sh_s;
      sh_use_s         = a32_rnd1_tiny_c ? sh_tiny_s : norm_sh_s;

      sh_r_s = 10'sd23 - a32_ua_q.exp;
      if (a32_st_q == A32_INIT) begin
        rsh_x   = {1'b0, a32_ua_q.mant, 2'b00};
        rsh_amt = sh_r_s[4:0];
        rsh_ovf = (sh_r_s >= 10'sd27);
      end else begin
        rsh_x   = a32_q_q;
        rsh_amt = sh_use_s[4:0];
        rsh_ovf = a32_rnd1_tiny_c && (sh_tiny_s >= 10'sd27);
      end
      a32_sh27_out_c = fp32_rshift27_sticky(rsh_x, rsh_amt, rsh_amt[4:3], rsh_amt[4:3], rsh_amt, rsh_ovf);
    end

    // Stage A32_INIT: REC7/RSQRT7/CLASS || CVT_FI Phase 1 || CVT_IF 32b LZC || DIV/SQRT Init
    logic              a32_init_done_c, a32_init_to_fi2_c, a32_init_to_rnd_c, a32_init_sign_c;
    logic [31:0]       a32_init_bits_c;
    logic [4:0]        a32_init_flags_c;
    logic signed [9:0] a32_init_exp_c;
    logic [27:0]       a32_init_rem_c;
    logic [26:0]       a32_init_q_c;
    logic [31:0]       a32_init_rad_c;
    always_comb begin : a32_init_comb
      logic [33:0]       rad34;
      logic              s_div, is_i16, ovf_hi;
      fp32_unp_t         ub_v;
      fp32_res_t         est_v, fast_v;
      logic [31:0]       im, s8, s4, s2, s1, q32_fi, max_u, max_s, min_s;
      logic [3:1]        nz8;
      logic [6:0]        c8_hi;
      logic [2:0]        c4_hi, lz_lo;
      logic [1:0]        lz_hi;
      logic              h4, h2, h1;
      logic [4:0]        lz_i;
      /* verilator lint_off UNUSEDSIGNAL */
      logic signed [9:0] sh_l_s;
      /* verilator lint_on UNUSEDSIGNAL */

      rad34        = 34'd0;
      s_div        = a32_ua_q.sign ^ a32_ub_sign_q;
      is_i16       = (a32_fmt_init_q != FP_FMT_S);
      max_u        = is_i16 ? 32'h0000_FFFF : 32'hFFFF_FFFF;
      max_s        = is_i16 ? 32'h0000_7FFF : 32'h7FFF_FFFF;
      min_s        = is_i16 ? 32'hFFFF_8000 : 32'h8000_0000;
      ub_v         = '0;
      ub_v.sign    = a32_ub_sign_q;
      ub_v.is_zero = a32_ub_zero_q;
      ub_v.is_inf  = a32_ub_inf_q;
      ub_v.is_nan  = a32_ub_nan_q;
      ub_v.is_snan = a32_ub_snan_q;
      ub_v.exp     = a32_ub_exp_q;
      ub_v.mant    = a32_ub_mant_q;
      est_v        = fp32_rare_est_cls(a32_ua_q, a32_op_q, a32_fmt_init_q, a32_rm_q);
      fast_v       = fp32_hot_fast_op(a32_ua_q, ub_v, a32_raw_a_q, a32_raw_b_q, a32_op_q, a32_fmt_init_q);

      // Parallel 4x8-bit LZC for 32-bit CVT_IF
      im     = a32_rad_q[31:0];
      nz8[3] = |im[31:24]; nz8[2] = |im[23:16]; nz8[1] = |im[15:8];
      if      (nz8[3]) begin lz_hi = 2'd0; c8_hi = im[31:25]; s8 = im; end
      else if (nz8[2]) begin lz_hi = 2'd1; c8_hi = im[23:17]; s8 = {im[23:0], 8'd0}; end
      else if (nz8[1]) begin lz_hi = 2'd2; c8_hi = im[15:9];  s8 = {im[15:0], 16'd0}; end
      else             begin lz_hi = 2'd3; c8_hi = im[7:1];   s8 = {im[7:0],  24'd0}; end
      h4    = |c8_hi[6:3]; c4_hi = h4 ? c8_hi[6:4] : c8_hi[2:0];
      h2    = |c4_hi[2:1]; h1    = h2 ? c4_hi[2]   : c4_hi[0];
      lz_lo = {!h4, !h2, !h1};
      lz_i  = {lz_hi, lz_lo};
      s4    = lz_lo[2] ? {s8[27:0], 4'd0} : s8;
      s2    = lz_lo[1] ? {s4[29:0], 2'd0} : s4;
      s1    = lz_lo[0] ? {s2[30:0], 1'd0} : s2;

      sh_l_s = a32_ua_q.exp - 10'sd23;
      ovf_hi = is_i16 ? (a32_ua_q.exp >= 10'sd16) : (a32_ua_q.exp >= 10'sd32);
      q32_fi = (a32_ua_q.exp >= 10'sd23) ? (({8'd0, a32_ua_q.mant}) << sh_l_s[3:0]) : {8'd0, a32_sh27_out_c[25:2]};

      a32_init_done_c   = 1'b0;
      a32_init_to_fi2_c = 1'b0;
      a32_init_to_rnd_c = 1'b0;
      a32_init_bits_c   = 32'd0;
      a32_init_flags_c  = 5'd0;
      a32_init_sign_c   = a32_is_sqrt_q ? a32_ua_q.sign : s_div;
      a32_init_exp_c    = 10'sd0;
      a32_init_rem_c    = 28'd0;
      a32_init_q_c      = 27'd1;
      a32_init_rad_c    = 32'd0;

      if (a32_is_fast_q) begin
        a32_init_done_c  = 1'b1;
        a32_init_bits_c  = fast_v.bits;
        a32_init_flags_c = fast_v.flags;
      end else case (a32_op_q)
        VFOP_REC7, VFOP_RSQRT7, VFOP_CLASS: begin
          a32_init_done_c  = 1'b1;
          a32_init_bits_c  = est_v.bits;
          a32_init_flags_c = est_v.flags;
        end
        VFOP_CVT_XU_F, VFOP_CVT_X_F, VFOP_CVT_RTZ_XU, VFOP_CVT_RTZ_X: begin
          if (a32_ua_q.is_nan) begin
            a32_init_done_c = 1'b1; a32_init_flags_c = 5'b10000; a32_init_bits_c = a32_is_sgn_q ? max_s : max_u;
          end else if (a32_ua_q.is_inf) begin
            a32_init_done_c = 1'b1; a32_init_flags_c = 5'b10000;
            a32_init_bits_c = a32_ua_q.sign ? (a32_is_sgn_q ? min_s : 32'd0) : (a32_is_sgn_q ? max_s : max_u);
          end else if (a32_ua_q.is_zero) begin
            a32_init_done_c = 1'b1; a32_init_bits_c = 32'd0;
          end else begin
            a32_init_to_fi2_c = 1'b1;
            a32_init_rad_c    = q32_fi;
            a32_init_rem_c    = (a32_ua_q.exp >= 10'sd23) ? {24'd0, ovf_hi, 3'b000}
                                                          : {24'd0, ovf_hi, a32_sh27_out_c[1], a32_sh27_out_c[0], a32_sh27_out_c[27]};
          end
        end
        VFOP_CVT_F_XU, VFOP_CVT_F_X: begin
          if (a32_if_z_q) begin
            a32_init_done_c = 1'b1; a32_init_bits_c = fp32_zero(1'b0, a32_fmt_init_q);
          end else begin
            a32_init_to_rnd_c = 1'b1;
            a32_init_sign_c   = a32_if_sgn_q;
            a32_init_exp_c    = 10'sd31 - $signed({5'd0, lz_i});
            a32_init_q_c      = s1[31:5];
            a32_init_rem_c    = {27'd0, |s1[4:0]};
          end
        end
        VFOP_SQRT: begin
          if (a32_ua_q.is_nan) begin
            a32_init_done_c = 1'b1; a32_init_flags_c = {a32_ua_q.is_snan, 4'b0}; a32_init_bits_c = fp32_canon_nan(a32_fmt_init_q);
          end else if (a32_ua_q.is_zero) begin
            a32_init_done_c = 1'b1; a32_init_bits_c = fp32_zero(a32_ua_q.sign, a32_fmt_init_q);
          end else if (a32_ua_q.sign) begin
            a32_init_done_c = 1'b1; a32_init_flags_c = 5'b10000; a32_init_bits_c = fp32_canon_nan(a32_fmt_init_q);
          end else if (a32_ua_q.is_inf) begin
            a32_init_done_c = 1'b1; a32_init_bits_c = fp32_inf(1'b0, a32_fmt_init_q);
          end else begin
            a32_init_exp_c = a32_ua_q.exp >>> 1;
            rad34          = a32_ua_q.exp[0] ? {a32_ua_q.mant, 10'd0} : {1'b0, a32_ua_q.mant, 9'd0};
            a32_init_rem_c = {26'd0, rad34[33:32]} - 28'd1;
            a32_init_q_c   = 27'd1;
            a32_init_rad_c = rad34[31:0];
          end
        end
        default: begin // VFOP_DIV / VFOP_RDIV
          if (a32_ua_q.is_nan || a32_ub_nan_q) begin
            a32_init_done_c = 1'b1; a32_init_flags_c = {a32_ua_q.is_snan | a32_ub_snan_q, 4'b0}; a32_init_bits_c = fp32_canon_nan(a32_fmt_init_q);
          end else if ((a32_ua_q.is_inf && a32_ub_inf_q) || (a32_ua_q.is_zero && a32_ub_zero_q)) begin
            a32_init_done_c = 1'b1; a32_init_flags_c = 5'b10000; a32_init_bits_c = fp32_canon_nan(a32_fmt_init_q);
          end else if (a32_ua_q.is_inf) begin
            a32_init_done_c = 1'b1; a32_init_bits_c = fp32_inf(s_div, a32_fmt_init_q);
          end else if (a32_ub_zero_q) begin
            a32_init_done_c = 1'b1; a32_init_flags_c = 5'b01000; a32_init_bits_c = fp32_inf(s_div, a32_fmt_init_q);
          end else if (a32_ua_q.is_zero || a32_ub_inf_q) begin
            a32_init_done_c = 1'b1; a32_init_bits_c = fp32_zero(s_div, a32_fmt_init_q);
          end else if (a32_ua_q.mant >= a32_ub_mant_q) begin
            a32_init_exp_c = a32_ua_q.exp - a32_ub_exp_q;
            a32_init_rem_c = {4'd0, a32_ua_q.mant} - {4'd0, a32_ub_mant_q};
            a32_init_q_c   = 27'd1;
          end else begin
            a32_init_exp_c = a32_ua_q.exp - a32_ub_exp_q - 10'sd1;
            a32_init_rem_c = {3'd0, a32_ua_q.mant, 1'b0} - {4'd0, a32_ub_mant_q};
            a32_init_q_c   = 27'd1;
          end
        end
      endcase
    end

    // Stage A32_FI2: Round/Negate/Clamp for CVT_FI (parallel `q+1` & `-(q+1)=~q`, bit-OR overflow!)
    fp32_res_t a32_fi2_res_c;
    always_comb begin : a32_fi2_comb
      logic        is_i16, g, rb, sb, inex, inc, ovf_u, ovf_sp, ovf_sn;
      logic [31:0] q32, max_u, max_s, min_s, neg_q32, neg_mag32;
      logic [32:0] q32_p1, mag33;
      is_i16  = (a32_fmt_init_q != FP_FMT_S);
      max_u   = is_i16 ? 32'h0000_FFFF : 32'hFFFF_FFFF;
      max_s   = is_i16 ? 32'h0000_7FFF : 32'h7FFF_FFFF;
      min_s   = is_i16 ? 32'hFFFF_8000 : 32'h8000_0000;
      q32     = a32_rad_q[31:0];
      q32_p1  = {1'b0, q32} + 33'd1;
      neg_q32 = (~q32) + 32'd1;
      g       = a32_rem_q[2];
      rb      = a32_rem_q[1];
      sb      = a32_rem_q[0];
      inex    = g | rb | sb;
      unique case (a32_rm_q)
        mosaic_pkg::FP_RM_RNE: inc = g & (rb | sb | q32[0]);
        mosaic_pkg::FP_RM_RTZ: inc = 1'b0;
        mosaic_pkg::FP_RM_RDN: inc = a32_ua_q.sign & inex;
        mosaic_pkg::FP_RM_RUP: inc = (~a32_ua_q.sign) & inex;
        mosaic_pkg::FP_RM_RMM: inc = g;
        default:               inc = g & (rb | sb | q32[0]);
      endcase
      mag33     = inc ? q32_p1 : {1'b0, q32};
      neg_mag32 = inc ? (~q32) : neg_q32;
      ovf_u     = is_i16 ? (|mag33[32:16]) : mag33[32];
      ovf_sp    = is_i16 ? (|mag33[32:15]) : (|mag33[32:31]);
      ovf_sn    = is_i16 ? ((|mag33[32:16]) || (mag33[15] && (|mag33[14:0])))
                         : (mag33[32]       || (mag33[31] && (|mag33[30:0])));
      if (a32_is_sgn_q) begin
        if (a32_ua_q.sign) begin
          if (a32_rem_q[3] || ovf_sn) a32_fi2_res_c = '{bits: min_s, flags: 5'b10000};
          else                        a32_fi2_res_c = '{bits: neg_mag32, flags: {4'b0, inex}};
        end else begin
          if (a32_rem_q[3] || ovf_sp) a32_fi2_res_c = '{bits: max_s, flags: 5'b10000};
          else                        a32_fi2_res_c = '{bits: mag33[31:0], flags: {4'b0, inex}};
        end
      end else begin
        if (a32_ua_q.sign) begin
          if (a32_rem_q[3] || (|mag33)) a32_fi2_res_c = '{bits: 32'd0, flags: 5'b10000};
          else                          a32_fi2_res_c = '{bits: 32'd0, flags: {4'b0, inex}};
        end else begin
          if (a32_rem_q[3] || ovf_u)    a32_fi2_res_c = '{bits: max_u, flags: 5'b10000};
          else                          a32_fi2_res_c = '{bits: mag33[31:0], flags: {4'b0, inex}};
        end
      end
    end

    // Stage A32_STEP & Split A32_RND1 / A32_RND2 (reuses lane-0 elem-0 `fp32_round_pack_p2` -> -1.1 kGE!)
    logic [27:0] a32_rem_next_c;
    logic [26:0] a32_q_next_c;
    logic [27:0] a32_rnd1_pack_c;
    fp32_res_t   a32_rnd2_res_c;
    assign a32_sh_rnd_sign_c  = a32_sign_q;
    assign a32_sh_rnd_demin_c = a32_exp_q;
    assign a32_sh_rnd_tiny_c  = a32_rad_q[27];
    assign a32_sh_rnd_q24_c   = a32_rad_q[26:3];
    assign a32_sh_rnd_g_c     = a32_rad_q[2];
    assign a32_sh_rnd_rb_c    = a32_rad_q[1];
    assign a32_sh_rnd_sb_c    = a32_rad_q[0];
    assign a32_sh_rnd_fmt_c   = a32_fmt_rnd_c;
    assign a32_sh_rnd_rm_c    = a32_rm_q;
    assign a32_rnd2_res_c     = a32_sh_rnd_out_c;
    always_comb begin : a32_step_rnd_comb
      logic [27:0] rem2, trial;
      logic [28:0] diff;
      rem2  = a32_is_sqrt_q ? {a32_rem_q[25:0], a32_rad_q[31:30]} : {a32_rem_q[26:0], 1'b0};
      trial = a32_is_sqrt_q ? {a32_q_q[25:0], 2'b01} : {4'd0, a32_ub_mant_q};
      diff  = {1'b0, rem2} - {1'b0, trial};
      if (!diff[28]) begin
        a32_rem_next_c = diff[27:0];
        a32_q_next_c   = {a32_q_q[25:0], 1'b1};
      end else begin
        a32_rem_next_c = rem2;
        a32_q_next_c   = {a32_q_q[25:0], 1'b0};
      end
      a32_rnd1_pack_c = {a32_rnd1_tiny_c, a32_sh27_out_c[25:2], a32_sh27_out_c[1],
                         a32_sh27_out_c[0], ((|a32_rem_q) | a32_sh27_out_c[27])};
    end

    // Stage A32_PACK: Static-indexed RVV Mask/Tail/vstart Merge; A32_RET drives FIFO directly!
    logic [DATA_W-1:0] a32_pack_data_c;
    logic [4:0]        a32_pack_flags_c;
    logic [MASK_W-1:0] a32_pack_mask_c;
    always_comb begin : a32_pack_comb
      logic [DATA_W-1:0] prev_d, out_d;
      logic [MASK_W-1:0] prev_m, out_m;
      logic [127:0]      ln_old;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [15:0]       v0_m;
      /* verilator lint_on UNUSEDSIGNAL */
      logic              ln_sel, v0_b, old_mb, pre_vs, in_tl, m_off, is_act, cmp_bit, m_val;
      logic [2:0]        el_loc;
      logic [VL_W-1:0]   g_idx;
      logic [31:0]       old_e, el_d;

      // Pack elements in-place inside `sh_hold_vd_old_q` (deletes duplicate `a32_acc_data_q` -> -128/-256 FFs!)
      m_val  = 1'b0;
      prev_d = sh_hold_vd_old_q;
      prev_m = a32_acc_mask_q;
      if (a32_elem_q == 4'd0) begin
        for (int ln = 0; ln < VPU_LANES; ln++) prev_m[ln*16 +: 16] = sh_hold_vd_old_q[ln*128 +: 16];
      end

      if (a32_fmt_q == FP_FMT_S) begin
        ln_sel = (VPU_LANES == 2) ? a32_elem_q[2] : 1'b0;
        el_loc = {1'b0, a32_elem_q[1:0]};
      end else begin
        ln_sel = (VPU_LANES == 2) ? a32_elem_q[3] : 1'b0;
        el_loc = a32_elem_q[2:0];
      end

      ln_old = (VPU_LANES == 2 && ln_sel) ? sh_hold_vd_old_q[DATA_W-1 -: 128] : sh_hold_vd_old_q[127:0];
      v0_m   = (VPU_LANES == 2 && ln_sel) ? sh_hold_mask_q[MASK_W-1 -: 16]    : sh_hold_mask_q[15:0];
      g_idx  = {1'b0, sh_hold_meta_q.elem_base} + VL_W'(a32_elem_q);

      unique case (el_loc)
        3'd0: begin v0_b = v0_m[0]; old_mb = ln_old[0]; end
        3'd1: begin v0_b = v0_m[1]; old_mb = ln_old[1]; end
        3'd2: begin v0_b = v0_m[2]; old_mb = ln_old[2]; end
        3'd3: begin v0_b = v0_m[3]; old_mb = ln_old[3]; end
        3'd4: begin v0_b = v0_m[4]; old_mb = ln_old[4]; end
        3'd5: begin v0_b = v0_m[5]; old_mb = ln_old[5]; end
        3'd6: begin v0_b = v0_m[6]; old_mb = ln_old[6]; end
        3'd7: begin v0_b = v0_m[7]; old_mb = ln_old[7]; end
      endcase
      pre_vs  = !sh_hold_meta_q.is_wasm && (g_idx < {1'b0, sh_hold_meta_q.vstart});
      in_tl   = !sh_hold_meta_q.is_wasm && (g_idx >= sh_hold_meta_q.vl);
      m_off   = !sh_hold_meta_q.is_wasm && !pre_vs && !in_tl && sh_hold_meta_q.mask_en && !v0_b;
      is_act  = sh_hold_meta_q.is_wasm || (!pre_vs && !in_tl && !m_off);
      cmp_bit = a32_res_bits_q[0] ^ a32_cmp_inv_q;

      out_m = prev_m;
      if (a32_is_cmp_q) begin
        if (sh_hold_meta_q.is_wasm) m_val = cmp_bit;
        else if (pre_vs)            m_val = old_mb;
        else if (in_tl)             m_val = sh_hold_meta_q.vta ? 1'b1 : old_mb;
        else if (m_off)             m_val = sh_hold_meta_q.vma ? 1'b1 : old_mb;
        else                        m_val = cmp_bit;
        for (int ln = 0; ln < VPU_LANES; ln++) begin
          if (ln[0] == ln_sel) begin
            unique case (el_loc)
              3'd0: out_m[ln*16 + 0] = m_val;
              3'd1: out_m[ln*16 + 1] = m_val;
              3'd2: out_m[ln*16 + 2] = m_val;
              3'd3: out_m[ln*16 + 3] = m_val;
              3'd4: out_m[ln*16 + 4] = m_val;
              3'd5: out_m[ln*16 + 5] = m_val;
              3'd6: out_m[ln*16 + 6] = m_val;
              3'd7: out_m[ln*16 + 7] = m_val;
            endcase
          end
        end
      end

      if (a32_fmt_q == FP_FMT_S) begin
        unique case (el_loc[1:0])
          2'd0: old_e = ln_old[31:0];   2'd1: old_e = ln_old[63:32];
          2'd2: old_e = ln_old[95:64];  2'd3: old_e = ln_old[127:96];
        endcase
      end else begin
        unique case (el_loc)
          3'd0: old_e = {16'd0, ln_old[15:0]};    3'd1: old_e = {16'd0, ln_old[31:16]};
          3'd2: old_e = {16'd0, ln_old[47:32]};   3'd3: old_e = {16'd0, ln_old[63:48]};
          3'd4: old_e = {16'd0, ln_old[79:64]};   3'd5: old_e = {16'd0, ln_old[95:80]};
          3'd6: old_e = {16'd0, ln_old[111:96]};  3'd7: old_e = {16'd0, ln_old[127:112]};
        endcase
      end

      if (a32_is_cmp_q && sh_hold_meta_q.is_wasm) el_d = {32{cmp_bit}};
      else if (pre_vs)                            el_d = old_e;
      else if (in_tl)                             el_d = sh_hold_meta_q.vta ? 32'hFFFF_FFFF : old_e;
      else if (m_off)                             el_d = sh_hold_meta_q.vma ? 32'hFFFF_FFFF : old_e;
      else                                        el_d = a32_res_bits_q;

      out_d = prev_d;
      for (int ln = 0; ln < VPU_LANES; ln++) begin
        if (ln[0] == ln_sel) begin
          if (a32_fmt_q == FP_FMT_S) begin
            unique case (el_loc[1:0])
              2'd0: out_d[ln*128 +  0 +: 32] = el_d;
              2'd1: out_d[ln*128 + 32 +: 32] = el_d;
              2'd2: out_d[ln*128 + 64 +: 32] = el_d;
              2'd3: out_d[ln*128 + 96 +: 32] = el_d;
            endcase
          end else begin
            unique case (el_loc)
              3'd0: out_d[ln*128 +   0 +: 16] = el_d[15:0];
              3'd1: out_d[ln*128 +  16 +: 16] = el_d[15:0];
              3'd2: out_d[ln*128 +  32 +: 16] = el_d[15:0];
              3'd3: out_d[ln*128 +  48 +: 16] = el_d[15:0];
              3'd4: out_d[ln*128 +  64 +: 16] = el_d[15:0];
              3'd5: out_d[ln*128 +  80 +: 16] = el_d[15:0];
              3'd6: out_d[ln*128 +  96 +: 16] = el_d[15:0];
              3'd7: out_d[ln*128 + 112 +: 16] = el_d[15:0];
            endcase
          end
        end
      end

      a32_pack_data_c  = out_d;
      a32_pack_mask_c  = out_m;
      a32_pack_flags_c = ((a32_elem_q == 4'd0) ? 5'd0 : a32_acc_flags_q) | (is_act ? a32_res_flags_q : 5'd0);
      aux_ret_flags_c  = a32_acc_flags_q;
      if (aux_ret_is_mask_c) begin
        aux_ret_data_c = '0;
        for (int ln = 0; ln < VPU_LANES; ln++) aux_ret_data_c[ln*128 +: 16] = a32_acc_mask_q[ln*16 +: 16];
      end else begin
        aux_ret_data_c = sh_hold_vd_old_q;
      end
    end

    assign aux_vd_wr_en_c   = a32_acc_we_q;
    assign aux_vd_wr_data_c = a32_pack_data_c;

    a32_st_e    a32_st_next_c;
    logic [4:0] a32_iter_next_c;
    assign aux_vd_wr_en_next_c = (a32_st_next_c == A32_PACK) && !aux_ret_is_mask_c;
    always_comb begin : a32_next_st_comb
      a32_st_next_c   = a32_st_q;
      a32_iter_next_c = a32_iter_q;
      unique case (a32_st_q)
        A32_IDLE: begin
          if (aux_start_c) begin
            a32_st_next_c   = A32_EXT;
            a32_iter_next_c = 5'd0;
          end
        end
        A32_EXT:   a32_st_next_c = A32_UNP_A;
        A32_UNP_A: a32_st_next_c = a32_need_b_q ? A32_UNP_B : A32_INIT;
        A32_UNP_B: a32_st_next_c = A32_INIT;
        A32_INIT: begin
          if (a32_init_done_c)        a32_st_next_c = A32_PACK;
          else if (a32_init_to_fi2_c) a32_st_next_c = A32_FI2;
          else if (a32_init_to_rnd_c) a32_st_next_c = A32_RND1;
          else begin
            a32_iter_next_c = 5'd26;
            a32_st_next_c   = A32_STEP;
          end
        end
        A32_FI2: a32_st_next_c = A32_PACK;
        A32_STEP: begin
          if (a32_iter_q == 5'd1) a32_st_next_c   = A32_RND1;
          else                    a32_iter_next_c = a32_iter_q - 5'd1;
        end
        A32_RND1: a32_st_next_c = A32_RND2;
        A32_RND2: a32_st_next_c = A32_PACK;
        A32_PACK: a32_st_next_c = (a32_elem_q == a32_last_elem_q) ? A32_RET : A32_EXT;
        A32_RET:  a32_st_next_c = A32_IDLE;
        default:  a32_st_next_c = A32_IDLE;
      endcase
    end

    always_ff @(posedge clk_i) begin : a32_ctrl_ff
      if (rst_i || flush_i) begin
        a32_st_q         <= A32_IDLE;
        a32_busy_q       <= 1'b0;
        a32_busy_unp_n_q <= 3'b111;
        a32_busy_rnd_q   <= 1'b0;
        a32_elem_q       <= 4'd0;
        a32_last_elem_q <= 4'd0;
        a32_iter_q      <= 5'd0;
        a32_op_q        <= 6'd0;
        a32_fmt_q       <= FP_FMT_S;
        a32_fmt_rnd_n_q <= ~FP_FMT_S;
        a32_fmt_unp_n_q <= ~FP_FMT_S;
        a32_fmt_init_q  <= FP_FMT_S;
        a32_rm_q        <= 3'd0;
        a32_is_sqrt_q   <= 1'b0;
        a32_swap_ab_q   <= 1'b0;
        a32_need_b_q    <= 1'b0;
        a32_is_fast_q   <= 1'b0;
        a32_is_cmp_q    <= 1'b0;
        a32_cmp_inv_q   <= 1'b0;
        a32_is_sgn_q    <= 1'b0;
        a32_acc_flags_q <= 5'd0;
        a32_ext_we_q    <= 1'b0;
        a32_unpa_we_q   <= 1'b0;
        a32_unpb_we_q   <= 1'b0;
        a32_init_we_q   <= 1'b0;
        a32_exp_we_q    <= 1'b0;
        a32_res_we_q    <= 1'b0;
        a32_step_we_q   <= 1'b0;
        a32_rad_we_q    <= 1'b0;
        a32_acc_we_q    <= '0;
      end else begin
        a32_st_q      <= a32_st_next_c;
        a32_busy_q    <= aux_start_c || (a32_busy_q && (a32_st_q != A32_RET));
        if (aux_start_c || (a32_st_q == A32_RET) || (a32_st_q == A32_PACK))
          a32_busy_unp_n_q[0] <= ~(aux_start_c || (a32_busy_q && (a32_st_q != A32_RET)));
        if (aux_start_c || (a32_st_q == A32_RET) || (a32_st_q == A32_RND1))
          a32_busy_unp_n_q[1] <= ~(aux_start_c || (a32_busy_q && (a32_st_q != A32_RET)));
        if (aux_start_c || (a32_st_q == A32_RET) || (a32_st_q == A32_RND2))
          a32_busy_unp_n_q[2] <= ~(aux_start_c || (a32_busy_q && (a32_st_q != A32_RET)));
        if (aux_start_c || (a32_st_q == A32_RET) || (a32_st_q == A32_INIT))
          a32_busy_rnd_q      <=  (aux_start_c || (a32_busy_q && (a32_st_q != A32_RET)));
        a32_iter_q    <= a32_iter_next_c;
        a32_ext_we_q  <= (a32_st_next_c == A32_EXT);
        a32_unpa_we_q <= (a32_st_next_c == A32_UNP_A);
        a32_unpb_we_q <= (a32_st_next_c == A32_UNP_B);
        a32_init_we_q <= (a32_st_next_c == A32_INIT);
        a32_exp_we_q  <= (a32_st_next_c == A32_INIT) || (a32_st_next_c == A32_RND1);
        a32_res_we_q  <= (a32_st_next_c == A32_INIT) || (a32_st_next_c == A32_FI2) || (a32_st_next_c == A32_RND2);
        a32_step_we_q <= (a32_st_next_c == A32_INIT) || (a32_st_next_c == A32_STEP);
        a32_rad_we_q  <= (a32_st_next_c == A32_UNP_A) || (a32_st_next_c == A32_INIT) ||
                         (a32_st_next_c == A32_STEP)  || (a32_st_next_c == A32_RND1);
        a32_acc_we_q[0] <= (a32_st_next_c == A32_PACK);
        for (int s = 1; s < VPU_LANES*2; s++) begin
          if ((a32_st_next_c == A32_PACK) || a32_acc_we_q[s] || (a32_st_q == a32_st_e'(4'd1 + 4'(s))))
            a32_acc_we_q[s] <= (a32_st_next_c == A32_PACK);
        end

        if ((a32_st_q == A32_IDLE) && aux_start_c) begin
          logic is_fast_v;
          is_fast_v       = (eff_meta_c.op >= VFOP_MIN) && (eff_meta_c.op <= VFOP_MFGE);
          a32_elem_q      <= 4'd0;
          a32_last_elem_q <= (eff_meta_c.fp_fmt == FP_FMT_S) ? 4'(VPU_LANES*4 - 1) : 4'(VPU_LANES*8 - 1);
          a32_op_q        <= eff_meta_c.op;
          a32_fmt_q       <= eff_meta_c.fp_fmt;
          a32_fmt_rnd_n_q <= ~eff_meta_c.fp_fmt;
          a32_fmt_unp_n_q <= ~eff_meta_c.fp_fmt;
          a32_fmt_init_q  <= eff_meta_c.fp_fmt;
          a32_rm_q        <= ((eff_meta_c.op == VFOP_CVT_RTZ_XU) || (eff_meta_c.op == VFOP_CVT_RTZ_X))
                             ? mosaic_pkg::FP_RM_RTZ : eff_meta_c.frm;
          a32_is_sqrt_q   <= (eff_meta_c.op == VFOP_SQRT);
          a32_swap_ab_q   <= (eff_meta_c.op == VFOP_RDIV) || (eff_meta_c.op == VFOP_MFGT) || (eff_meta_c.op == VFOP_MFGE);
          a32_need_b_q    <= (eff_meta_c.op == VFOP_DIV) || (eff_meta_c.op == VFOP_RDIV) || is_fast_v;
          a32_is_fast_q   <= is_fast_v;
          a32_is_cmp_q    <= (eff_meta_c.op >= VFOP_MFEQ) && (eff_meta_c.op <= VFOP_MFGE);
          a32_cmp_inv_q   <= (eff_meta_c.op == VFOP_MFNE);
          a32_is_sgn_q    <= (eff_meta_c.op == VFOP_CVT_X_F) || (eff_meta_c.op == VFOP_CVT_RTZ_X) ||
                             (eff_meta_c.op == VFOP_CVT_F_X);
          a32_acc_flags_q <= 5'd0;
        end else if (a32_st_q == A32_PACK) begin
          a32_fmt_unp_n_q <= ~a32_fmt_q;
          a32_acc_flags_q <= a32_pack_flags_c;
          if (a32_elem_q != a32_last_elem_q) begin
            a32_elem_q <= a32_elem_q + 4'd1;
          end
        end else if (a32_st_q == A32_EXT) begin
          a32_fmt_init_q  <= a32_fmt_q;
        end else if (a32_st_q == A32_RET) begin
          a32_acc_flags_q <= 5'd0;
        end
      end
    end

    always_ff @(posedge clk_i) begin : a32_dp_ff
      if (a32_ext_we_q) begin
        a32_raw_a_q <= a32_ext_a_c;
        a32_raw_b_q <= a32_ext_b_c;
      end
      if (a32_unpa_we_q) begin
        a32_ua_q     <= a32_unp_out_c;
        a32_if_sgn_q <= a32_if_sgn_c;
        a32_if_z_q   <= a32_if_z_c;
      end
      if (a32_unpb_we_q) begin
        a32_ub_sign_q <= a32_unp_out_c.sign;
        a32_ub_zero_q <= a32_unp_out_c.is_zero;
        a32_ub_inf_q  <= a32_unp_out_c.is_inf;
        a32_ub_nan_q  <= a32_unp_out_c.is_nan;
        a32_ub_snan_q <= a32_unp_out_c.is_snan;
        a32_ub_exp_q  <= a32_unp_out_c.exp;
        a32_ub_mant_q <= a32_unp_out_c.mant;
      end
      if (a32_init_we_q) begin
        a32_sign_q <= a32_init_sign_c;
      end
      if (a32_exp_we_q) begin
        a32_exp_q <= (a32_st_q == A32_INIT) ? a32_init_exp_c : a32_rnd1_demin_c;
      end
      if (a32_res_we_q) begin
        unique case (a32_st_q)
          A32_INIT: begin a32_res_bits_q <= a32_init_bits_c;     a32_res_flags_q <= a32_init_flags_c;     end
          A32_FI2:  begin a32_res_bits_q <= a32_fi2_res_c.bits;  a32_res_flags_q <= a32_fi2_res_c.flags;  end
          default:  begin a32_res_bits_q <= a32_rnd2_res_c.bits; a32_res_flags_q <= a32_rnd2_res_c.flags; end
        endcase
      end
      if (a32_step_we_q) begin
        a32_rem_q <= (a32_st_q == A32_INIT) ? a32_init_rem_c : a32_rem_next_c;
        a32_q_q   <= (a32_st_q == A32_INIT) ? a32_init_q_c   : a32_q_next_c;
      end
      if (a32_rad_we_q) begin
        unique case (a32_st_q)
          A32_UNP_A: a32_rad_q <= a32_if_mag_c;
          A32_INIT:  a32_rad_q <= a32_init_rad_c;
          A32_STEP:  a32_rad_q <= {a32_rad_q[29:0], 2'b00};
          default:   a32_rad_q <= {4'd0, a32_rnd1_pack_c};
        endcase
      end
      if (a32_acc_we_q[0]) a32_acc_mask_q <= a32_pack_mask_c;
    end
  end

  // ==========================================================================
  // 7. Resettable Control / Valid / Credit-FIFO Registers (`slang-tidy` PASS)
  // ==========================================================================
  logic ex3_ret_fire_c, fp32_f6_fire_c, fp32_ret_fire_c;
  assign ex3_ret_fire_c  = ex2_valid_q && ex2_is_final_q && !flush_i;
  assign fp32_f6_fire_c  = fp32_v_q[6] && !flush_i;
  assign fp32_ret_fire_c = fp32_f6_fire_c && fp32_m_q[6].beat_last;
  assign out_fifo_push_c = aux_ret_fire_c || fp32_ret_fire_c || ex3_ret_fire_c;

  always_comb begin : out_fifo_push_mux
    if (aux_ret_fire_c) begin
      fifo_push_data_c      = aux_ret_data_c;
      fifo_push_is_mask_c   = aux_ret_is_mask_c;
      fifo_push_fflags_c    = aux_ret_flags_c;
      fifo_push_vxsat_c     = 1'b0;
      fifo_push_illegal_c   = 1'b0;
      fifo_push_fp64_trap_c = 1'b0;
      fifo_push_wr_vrf_c    = aux_ret_wr_vrf_c;
      fifo_push_tag_c       = aux_ret_tag_c;
      fifo_push_vd_c        = aux_ret_vd_c;
    end else if (fp32_ret_fire_c) begin
      fifo_push_data_c      = fp32_ret_data_c;
      fifo_push_is_mask_c   = 1'b0;
      fifo_push_fflags_c    = fp32_ret_flags_comb_c;
      fifo_push_vxsat_c     = 1'b0;
      fifo_push_illegal_c   = 1'b0;
      fifo_push_fp64_trap_c = 1'b0;
      fifo_push_wr_vrf_c    = fp32_m_q[6].wr_vrf;
      fifo_push_tag_c       = fp32_m_q[6].tag;
      fifo_push_vd_c        = fp32_m_q[6].vd;
    end else begin
      fifo_push_data_c      = ex2_fp64_trap_q ? '0 : ex3_final_data_c;
      fifo_push_is_mask_c   = ((ex2_is_cmp_q && !ex2_is_wasm_q) || ex2_is_bitmask_q) && !ex2_fp64_trap_q;
      fifo_push_fflags_c    = 5'd0;
      fifo_push_vxsat_c     = ex2_sat_q && !ex2_fp64_trap_q;
      fifo_push_illegal_c   = ex2_illegal_q;
      fifo_push_fp64_trap_c = ex2_fp64_trap_q;
      fifo_push_wr_vrf_c    = ex2_wr_vrf_q;
      fifo_push_tag_c       = ex2_tag_q;
      fifo_push_vd_c        = ex2_vd_q;
    end
  end

  localparam logic [OUT_FIFO_DEPTH-1:0] OUT_FIFO_OH_N_INIT = ~{{(OUT_FIFO_DEPTH-1){1'b0}}, 1'b1};

  // NOR2-friendly 64b-split Output FIFO write-enables (pure registered FIFO, ZERO bypass mux!)
  (* keep *) logic out_fifo_push_n_m_c;
  (* keep *) logic [VPU_LANES*2-1:0] out_fifo_push_n_d_c;
  (* keep *) logic [OUT_FIFO_DEPTH-1:0] fifo_we_meta_c;
  (* keep *) logic [OUT_FIFO_DEPTH-1:0] fifo_we_d_c [VPU_LANES*2];
  assign out_fifo_push_n_m_c = !out_fifo_push_c;
  for (genvar s = 0; s < VPU_LANES*2; s++) begin : g_fifo_push_n
    assign out_fifo_push_n_d_c[s] = !out_fifo_push_c;
  end
  for (genvar e = 0; e < OUT_FIFO_DEPTH; e++) begin : g_fifo_we
    assign fifo_we_meta_c[e] = !(out_fifo_push_n_m_c || out_fifo_wr_oh_n_q[e]);
    for (genvar s = 0; s < VPU_LANES*2; s++) begin : g_fifo_we_s
      assign fifo_we_d_c[s][e] = !(out_fifo_push_n_d_c[s] || out_fifo_wr_oh_n_q[e]);
    end
  end

  always_ff @(posedge clk_i) begin : ctrl_regs_ff
    if (rst_i) begin
      sh_hold_we_meta_q      <= 1'b1;
      sh_hold_we_vs2_q       <= '1;
      sh_hold_we_vs1_q       <= '1;
      sh_hold_we_vd_old_q    <= '1;
      ex0_valid_q            <= 1'b0;
      ex0_is_mul_q           <= 1'b0; ex0_is_swsh_q <= 1'b0; ex0_is_final_q  <= 1'b0; ex0_is_madd_q <= 1'b0;
      ex0_is_cmp_q           <= 1'b0; ex0_is_bitmask_q <= 1'b0; ex0_is_wasm_q <= 1'b0;
      ex0_illegal_q          <= 1'b0; ex0_fp64_trap_q <= 1'b0; ex0_wr_vrf_q  <= 1'b0;
      ex1_valid_q            <= 1'b0;
      ex1_is_mul_q           <= 1'b0; ex1_is_final_q  <= 1'b0; ex1_is_madd_q <= 1'b0;
      ex1_is_cmp_q           <= 1'b0; ex1_is_bitmask_q <= 1'b0; ex1_is_wasm_q <= 1'b0;
      ex1_illegal_q          <= 1'b0; ex1_fp64_trap_q <= 1'b0; ex1_wr_vrf_q  <= 1'b0;
      ex2_valid_q            <= 1'b0;
      ex2_is_final_q         <= 1'b0; ex2_is_madd_q <= 1'b0;
      ex2_is_cmp_q           <= 1'b0; ex2_is_bitmask_q <= 1'b0; ex2_is_wasm_q <= 1'b0;
      ex2_illegal_q          <= 1'b0; ex2_fp64_trap_q <= 1'b0; ex2_wr_vrf_q  <= 1'b0;
      mul_hold_q             <= 1'b0; madd_hold_q <= 1'b0;
      mul_beat_q             <= 4'd0; mul_last_beat_q <= 4'd0;
      fp32_hold_q            <= 1'b0; fp32_hold_ctrl_n_q <= 1'b1; fp32_vd_hold_q <= 1'b0;
      fp32_hold_vs2_s_q      <= FP32_SLICE_POL;
      fp32_hold_vs1_s_q      <= FP32_SLICE_POL;
      fp32_hold_vd_s_q       <= FP32_SLICE_POL;
      for (int st = 0; st < 7; st++) fp32_v_q[st] <= 1'b0;
      fp32_acc_flags_q       <= 5'd0;
      out_fifo_rd_ptr_ctrl_q <= 3'd0;
      out_fifo_rd_ptr_m_n_q  <= 3'h7;
      for (int s = 0; s < VPU_LANES*8; s++) out_fifo_rd_ptr_d_q[s] <= 3'(s);
      out_fifo_wr_oh_n_q     <= OUT_FIFO_OH_N_INIT;
      out_fifo_cnt_q         <= 4'd0;
      out_credit_q           <= 4'd0;
      out_credit_lt8_q       <= 1'b1;
      out_credit_eq8_q       <= 1'b0;
      out_fifo_nonempty_q    <= 1'b0;
      int_pipe_busy_q        <= 1'b0;
      fp32_fma_busy_q        <= 1'b0;
      issue_cnt_q            <= 32'd0;
      retire_cnt_q           <= 32'd0;
      fpu_issue_cnt_q        <= 32'd0;
    end else if (flush_i) begin
      sh_hold_we_meta_q      <= 1'b1;
      sh_hold_we_vs2_q       <= '1;
      sh_hold_we_vs1_q       <= '1;
      sh_hold_we_vd_old_q    <= '1;
      ex0_valid_q            <= 1'b0;
      ex0_is_mul_q           <= 1'b0; ex0_is_swsh_q <= 1'b0; ex0_is_final_q  <= 1'b0; ex0_is_madd_q <= 1'b0;
      ex0_is_cmp_q           <= 1'b0; ex0_is_bitmask_q <= 1'b0; ex0_is_wasm_q <= 1'b0;
      ex0_illegal_q          <= 1'b0; ex0_fp64_trap_q <= 1'b0; ex0_wr_vrf_q  <= 1'b0;
      ex1_valid_q            <= 1'b0;
      ex1_is_mul_q           <= 1'b0; ex1_is_final_q  <= 1'b0; ex1_is_madd_q <= 1'b0;
      ex1_is_cmp_q           <= 1'b0; ex1_is_bitmask_q <= 1'b0; ex1_is_wasm_q <= 1'b0;
      ex1_illegal_q          <= 1'b0; ex1_fp64_trap_q <= 1'b0; ex1_wr_vrf_q  <= 1'b0;
      ex2_valid_q            <= 1'b0;
      ex2_is_final_q         <= 1'b0; ex2_is_madd_q <= 1'b0;
      ex2_is_cmp_q           <= 1'b0; ex2_is_bitmask_q <= 1'b0; ex2_is_wasm_q <= 1'b0;
      ex2_illegal_q          <= 1'b0; ex2_fp64_trap_q <= 1'b0; ex2_wr_vrf_q  <= 1'b0;
      mul_hold_q             <= 1'b0; madd_hold_q <= 1'b0;
      mul_beat_q             <= 4'd0; mul_last_beat_q <= 4'd0;
      fp32_hold_q            <= 1'b0; fp32_hold_ctrl_n_q <= 1'b1; fp32_vd_hold_q <= 1'b0;
      fp32_hold_vs2_s_q      <= FP32_SLICE_POL;
      fp32_hold_vs1_s_q      <= FP32_SLICE_POL;
      fp32_hold_vd_s_q       <= FP32_SLICE_POL;
      for (int st = 0; st < 7; st++) fp32_v_q[st] <= 1'b0;
      fp32_acc_flags_q       <= 5'd0;
      out_fifo_rd_ptr_ctrl_q <= 3'd0;
      out_fifo_rd_ptr_m_n_q  <= 3'h7;
      for (int s = 0; s < VPU_LANES*8; s++) out_fifo_rd_ptr_d_q[s] <= 3'(s);
      out_fifo_wr_oh_n_q     <= OUT_FIFO_OH_N_INIT;
      out_fifo_cnt_q         <= 4'd0;
      out_credit_q           <= 4'd0;
      out_credit_lt8_q       <= 1'b1;
      out_credit_eq8_q       <= 1'b0;
      out_fifo_nonempty_q    <= 1'b0;
      int_pipe_busy_q        <= 1'b0;
      fp32_fma_busy_q        <= 1'b0;
    end else begin
      // Perf counters
      if (pipe_accept_c)       issue_cnt_q     <= issue_cnt_q     + 32'd1;
      if (out_fifo_pop_c)      retire_cnt_q    <= retire_cnt_q    + 32'd1;
      if (fp32_iss_fire_c)     fpu_issue_cnt_q <= fpu_issue_cnt_q + 32'(VPU_LANES * 4);
      else if (aux_iss_fire_c) fpu_issue_cnt_q <= fpu_issue_cnt_q + 32'd1;

      // Credit & Output Drain FIFO pointer/count updates (pre-registered credit flags -> ZERO 5b adder!)
      begin
        logic [3:0] cred_nxt, fcnt_nxt;
        cred_nxt            = out_credit_q   + {3'd0, pipe_accept_c}   - {3'd0, out_fifo_pop_c};
        fcnt_nxt            = out_fifo_cnt_q + {3'd0, out_fifo_push_c} - {3'd0, out_fifo_pop_c};
        out_credit_q        <= cred_nxt;
        out_credit_lt8_q    <= (cred_nxt < 4'(OUT_FIFO_DEPTH));
        out_credit_eq8_q    <= (cred_nxt == 4'(OUT_FIFO_DEPTH));
        out_fifo_cnt_q      <= fcnt_nxt;
        out_fifo_nonempty_q <= (fcnt_nxt != 4'd0);
      end
      if (out_fifo_push_c) begin
        out_fifo_wr_oh_n_q <= {out_fifo_wr_oh_n_q[OUT_FIFO_DEPTH-2:0], out_fifo_wr_oh_n_q[OUT_FIFO_DEPTH-1]};
      end
      if (out_fifo_pop_c) begin
        logic [2:0] next_rp;
        next_rp = out_fifo_rd_ptr_ctrl_q + 3'd1;
        out_fifo_rd_ptr_ctrl_q <= next_rp;
        out_fifo_rd_ptr_m_n_q  <= ~next_rp;
        for (int s = 0; s < VPU_LANES*8; s++) begin
          out_fifo_rd_ptr_d_q[s] <= next_rp ^ 3'(s);
        end
      end else if (out_fifo_push_c && !out_fifo_nonempty_q) begin
        // Distinct benign reload for upper-lane slices (s >= 8) so Yosys opt_merge cannot fold L2 into L1 pointers!
        for (int s = 8; s < VPU_LANES*8; s++) begin
          out_fifo_rd_ptr_d_q[s] <= out_fifo_rd_ptr_ctrl_q ^ 3'(s);
        end
      end

      // Shared Hold active-high write-enables with distinct per-operand/slice enables (blocks opt_merge -> FO <= 64!)
      // `sh_hold_we_vd_old_q[s]` also pulses 1 cycle early on `aux_vd_wr_en_next_c` for in-place AUX packing!
      begin
        logic sh_clr, sh_set, sh_upd, sh_nxt;
        logic sh_upd_vd, sh_nxt_vd;
        sh_clr = (int_iss_fire_c && !mul_hold_q && ((int_iss_mul_last_c != 4'd0) || int_iss_is_madd_c)) ||
                 (fp32_iss_fire_c && !fp32_hold_q && (fp32_iss_is_2beat_c || fp32_need_vd_ret_c)) ||
                 aux_start_c;
        sh_set = (int_iss_fire_c && mul_hold_q && (mul_beat_q == mul_last_beat_q) && !madd_hold_q) ||
                 (ex3_ret_fire_c && ex2_is_madd_q) ||
                 (fp32_iss_fire_c && fp32_hold_q && !fp32_vd_hold_q) ||
                 (fp32_ret_fire_c && fp32_vd_hold_q) ||
                 aux_ret_fire_c;
        sh_upd    = sh_clr || sh_set;
        sh_nxt    = sh_clr ? 1'b0 : (sh_set ? 1'b1 : sh_hold_we_meta_q);
        sh_upd_vd = sh_upd || aux_vd_wr_en_next_c || aux_vd_wr_en_c[0];
        sh_nxt_vd = sh_nxt || aux_vd_wr_en_next_c;

        if (sh_upd)                           sh_hold_we_meta_q      <= sh_nxt;
        sh_hold_we_vs2_q[0]                                          <= sh_nxt;
        if (sh_upd || ex0_valid_q)            sh_hold_we_vs2_q[1]    <= sh_nxt;
        if (sh_upd || ex1_valid_q)            sh_hold_we_vs1_q[0]    <= sh_nxt;
        if (sh_upd || ex2_valid_q)            sh_hold_we_vs1_q[1]    <= sh_nxt;
        if (sh_upd_vd || fp32_v_q[0])         sh_hold_we_vd_old_q[0] <= sh_nxt_vd;
        if (sh_upd_vd || fp32_v_q[1])         sh_hold_we_vd_old_q[1] <= sh_nxt_vd;
        if (VPU_LANES == 2) begin
          if (sh_upd || fp32_v_q[2])          sh_hold_we_vs2_q[VPU_LANES*2-2]    <= sh_nxt;
          if (sh_upd || fp32_v_q[3])          sh_hold_we_vs2_q[VPU_LANES*2-1]    <= sh_nxt;
          if (sh_upd || fp32_v_q[4])          sh_hold_we_vs1_q[VPU_LANES*2-2]    <= sh_nxt;
          if (sh_upd || fp32_v_q[5])          sh_hold_we_vs1_q[VPU_LANES*2-1]    <= sh_nxt;
          if (sh_upd_vd || fp32_v_q[6])       sh_hold_we_vd_old_q[VPU_LANES*2-2] <= sh_nxt_vd;
          if (sh_upd_vd || mul_hold_q)        sh_hold_we_vd_old_q[VPU_LANES*2-1] <= sh_nxt_vd;
        end
      end

      // Free-running Integer 4-stage pipeline control (ZERO stall!)
      ex2_valid_q     <= ex1_valid_q;
      ex2_is_final_q  <= ex1_is_final_q;
      ex2_is_madd_q   <= ex1_is_madd_q;
      ex2_is_cmp_q     <= ex1_is_cmp_q;
      ex2_is_bitmask_q <= ex1_is_bitmask_q;
      ex2_is_wasm_q    <= ex1_is_wasm_q;
      ex2_illegal_q   <= ex1_illegal_q;
      ex2_fp64_trap_q <= ex1_fp64_trap_q;
      ex2_wr_vrf_q    <= ex1_wr_vrf_q;

      ex1_valid_q     <= ex0_valid_q;
      ex1_is_mul_q    <= ex0_is_mul_q;
      ex1_is_final_q  <= ex0_is_final_q;
      ex1_is_madd_q   <= ex0_is_madd_q;
      ex1_is_cmp_q     <= ex0_is_cmp_q;
      ex1_is_bitmask_q <= ex0_is_bitmask_q;
      ex1_is_wasm_q    <= ex0_is_wasm_q;
      ex1_illegal_q   <= ex0_illegal_q;
      ex1_fp64_trap_q <= ex0_fp64_trap_q;
      ex1_wr_vrf_q    <= ex0_wr_vrf_q;

      if (int_iss_fire_c) begin
        logic is_fp64_trap_iss;
        is_fp64_trap_iss = !mul_hold_q && eff_is_fp64_trap_c;
        ex0_valid_q     <= 1'b1;
        ex0_is_mul_q    <= int_iss_is_mul_c;
        ex0_is_swsh_q   <= int_iss_is_swsh_c;
        ex0_is_final_q  <= int_iss_mul_final_c;
        ex0_is_madd_q   <= int_iss_is_madd_c;
        ex0_is_cmp_q     <= !int_iss_meta_c.is_fp && is_int_cmp_op(int_iss_meta_c.op);
        ex0_is_bitmask_q <= !int_iss_meta_c.is_fp && (int_iss_meta_c.op == VOP_BITMASK);
        ex0_is_wasm_q    <= int_iss_meta_c.is_wasm;
        ex0_illegal_q   <= (req_sew_illegal_c && !mul_hold_q && !rf_valid_q) || is_fp64_trap_iss;
        ex0_fp64_trap_q <= is_fp64_trap_iss;
        ex0_wr_vrf_q    <= int_iss_meta_c.use_vrf && !is_fp64_trap_iss;
        if (!mul_hold_q && (int_iss_mul_last_c != 4'd0)) begin
          mul_hold_q      <= 1'b1;
          mul_beat_q      <= 4'd1;
          mul_last_beat_q <= int_iss_mul_last_c;
        end else if (mul_hold_q) begin
          if (mul_beat_q == mul_last_beat_q) begin
            mul_hold_q <= 1'b0;
            mul_beat_q <= 4'd0;
          end else begin
            mul_beat_q <= mul_beat_q + 4'd1;
          end
        end
        if (!mul_hold_q && int_iss_is_madd_c) madd_hold_q <= 1'b1;
      end else begin
        ex0_valid_q    <= 1'b0;
        ex0_is_mul_q   <= 1'b0;
        ex0_is_swsh_q  <= 1'b0;
        ex0_is_final_q <= 1'b0;
        ex0_is_madd_q  <= 1'b0;
      end
      if (ex3_ret_fire_c && ex2_is_madd_q) madd_hold_q <= 1'b0;

      // Free-running Native FP32/FP16/BF16 7-stage control (ZERO stall!)
      for (int st = 6; st >= 1; st--) fp32_v_q[st] <= fp32_v_q[st - 1];
      fp32_v_q[0] <= fp32_iss_fire_c;

      // Unmergeable Resettable x Distinct-EN shared issue hold-selects (`mul_hold_nxt || fp32_hold_nxt`, FO <= 64!)
      // + Pre-registered 1-bit `int_pipe_busy_q` & `fp32_fma_busy_q` (cycle-exact, ZERO OR-tree delay!)
      begin
        logic mul_hold_nxt, madd_hold_nxt, fp32_hold_nxt, fp32_vd_hold_nxt, sh_iss_hold_nxt, sh_iss_upd;
        if (int_iss_fire_c) begin
          if (!mul_hold_q && (int_iss_mul_last_c != 4'd0))        mul_hold_nxt = 1'b1;
          else if (mul_hold_q && (mul_beat_q == mul_last_beat_q)) mul_hold_nxt = 1'b0;
          else                                                    mul_hold_nxt = mul_hold_q;
        end else begin
          mul_hold_nxt = mul_hold_q;
        end
        madd_hold_nxt    = (ex3_ret_fire_c && ex2_is_madd_q) ? 1'b0
                           : ((int_iss_fire_c && !mul_hold_q && int_iss_is_madd_c) ? 1'b1 : madd_hold_q);
        fp32_hold_nxt    = fp32_iss_fire_c ? (!fp32_hold_q && fp32_iss_is_2beat_c) : fp32_hold_q;
        fp32_vd_hold_nxt = (fp32_iss_fire_c && !fp32_hold_q && fp32_need_vd_ret_c) ? 1'b1
                           : ((fp32_ret_fire_c && fp32_vd_hold_q) ? 1'b0 : fp32_vd_hold_q);
        int_pipe_busy_q <= int_iss_fire_c || ex0_valid_q || ex1_valid_q || mul_hold_nxt || madd_hold_nxt;
        fp32_fma_busy_q <= fp32_hold_nxt || fp32_vd_hold_nxt || fp32_iss_fire_c ||
                           fp32_v_q[0] || fp32_v_q[1] || fp32_v_q[2] ||
                           fp32_v_q[3] || fp32_v_q[4] || fp32_v_q[5];
        sh_iss_hold_nxt  = mul_hold_nxt || fp32_hold_nxt;
        sh_iss_upd       = int_iss_fire_c || fp32_iss_fire_c;
        if (fp32_iss_fire_c) begin
          fp32_hold_q        <= fp32_hold_nxt;
          fp32_hold_ctrl_n_q <= ~fp32_hold_nxt;
        end
        fp32_hold_vs2_s_q[0] <=  sh_iss_hold_nxt;
        fp32_hold_vs2_s_q[1] <= ~sh_iss_hold_nxt;
        if (sh_iss_upd || fp32_v_q[1]) begin
          fp32_hold_vs1_s_q[0] <=  sh_iss_hold_nxt;
          fp32_hold_vs1_s_q[1] <= ~sh_iss_hold_nxt;
        end
        if (sh_iss_upd || fp32_v_q[3]) begin
          fp32_hold_vd_s_q[0] <=  sh_iss_hold_nxt;
          fp32_hold_vd_s_q[1] <= ~sh_iss_hold_nxt;
        end
        if (VPU_LANES == 2) begin
          if (sh_iss_upd || fp32_v_q[0]) begin
            fp32_hold_vs2_s_q[VPU_LANES*2-2] <=  sh_iss_hold_nxt;
            fp32_hold_vs2_s_q[VPU_LANES*2-1] <= ~sh_iss_hold_nxt;
          end
          if (sh_iss_upd || fp32_v_q[2]) begin
            fp32_hold_vs1_s_q[VPU_LANES*2-2] <=  sh_iss_hold_nxt;
            fp32_hold_vs1_s_q[VPU_LANES*2-1] <= ~sh_iss_hold_nxt;
          end
          if (sh_iss_upd || fp32_v_q[4]) begin
            fp32_hold_vd_s_q[VPU_LANES*2-2] <=  sh_iss_hold_nxt;
            fp32_hold_vd_s_q[VPU_LANES*2-1] <= ~sh_iss_hold_nxt;
          end
        end
      end

      if (fp32_iss_fire_c && !fp32_hold_q && fp32_need_vd_ret_c) begin
        fp32_vd_hold_q <= 1'b1;
      end else if (fp32_ret_fire_c && fp32_vd_hold_q) begin
        fp32_vd_hold_q <= 1'b0;
      end

      if (fp32_f6_fire_c) begin
        fp32_acc_flags_q <= fp32_m_q[6].beat_last ? 5'd0 : fp32_ret_flags_comb_c;
      end
    end
  end

  // ==========================================================================
  // 8. Bulk Datapath / Pipeline Payload Registers (Clock-Only, Unreset)
  // ==========================================================================
  always_ff @(posedge clk_i) begin : dp_payload_ff
    // ONE Shared Hold Register (direct keep-protected single-FF Q->DE, <=64 data FFs/slice!):
    //   - Reused for: (a) 3-src VRF Cycle 1->2 vs2/vs1 capture (-256 FFs/lane),
    //                 (b) in-place AUX result packing in sh_hold_vd_old_q (-128/-256 FFs),
    //                 (c) compact 56b sh_meta_t (scalar already pre-splatted into sh_hold_vs1_q!).
    if (sh_hold_we_meta_q) begin
      sh_hold_meta_q <= to_sh_meta(eff_meta_c);
      sh_hold_mask_q <= eff_mask_c;
    end
    for (int s = 0; s < VPU_LANES*2; s++) begin
      if (sh_hold_we_vs2_q[s]) begin
        for (int k = 0; k < 4; k++) begin
          logic rf_cap_vs2_k;
          rf_cap_vs2_k = INTERNAL_VRF && (rf_need_vd_r0_s_q[s*4 + k] ^ k[0]);
          sh_hold_vs2_q[(s*4 + k)*16 +: 16] <= rf_cap_vs2_k ? rf_r0_fwd_c[(s*4 + k)*16 +: 16] : eff_vs2_c[(s*4 + k)*16 +: 16];
        end
      end
      if (sh_hold_we_vs1_q[s]) begin
        for (int k = 0; k < 4; k++) begin
          logic rf_cap_vs1_k;
          rf_cap_vs1_k = INTERNAL_VRF && (rf_need_vd_r1_s_q[s*4 + k] ^ k[0]);
          sh_hold_vs1_q[(s*4 + k)*16 +: 16] <= rf_cap_vs1_k ? rf_r1_fwd_c[(s*4 + k)*16 +: 16] : eff_vs1_c[(s*4 + k)*16 +: 16];
        end
      end
      if (sh_hold_we_vd_old_q[s]) begin
        sh_hold_vd_old_q[s*64 +: 64] <= aux_vd_wr_en_c[s] ? aux_vd_wr_data_c[s*64 +: 64] : eff_vd_old_c[s*64 +: 64];
      end
    end

    // Free-running Int EX0..EX2 shared metadata (ZERO stall enables!)
    ex0_op_q          <= int_iss_meta_c.op;
    ex0_sew_q         <= int_iss_meta_c.sew;
    ex0_vta_q         <= int_iss_meta_c.vta;
    ex0_vma_q         <= int_iss_meta_c.vma;
    ex0_mask_en_q     <= int_iss_meta_c.mask_en;
    ex0_vl_q          <= int_iss_meta_c.vl;
    ex0_vstart_q      <= int_iss_meta_c.vstart;
    ex0_elem_base_q   <= int_iss_meta_c.elem_base;
    ex0_tag_q         <= int_iss_meta_c.tag;
    ex0_vd_q          <= int_iss_meta_c.vd;

    ex1_op_is_merge_q <= (ex0_op_q == VOP_MERGE);
    ex1_sew_q         <= ex0_sew_q;
    ex1_vta_q         <= ex0_vta_q;
    ex1_vma_q         <= ex0_vma_q;
    ex1_mask_en_q     <= ex0_mask_en_q;
    ex1_vl_q          <= ex0_vl_q;
    ex1_vstart_q      <= ex0_vstart_q;
    ex1_elem_base_q   <= ex0_elem_base_q;
    ex1_tag_q         <= ex0_tag_q;
    ex1_vd_q          <= ex0_vd_q;

    ex2_sat_q         <= |ex2_comb_alu_sat_v;
    ex2_tag_q         <= ex1_tag_q;
    ex2_vd_q          <= ex1_vd_q;

    // Free-running Native FP32/FP16/BF16 compact 17-bit metadata & 2-beat accumulator (7 stages!)
    fp32_m_q[0] <= fp32_iss_fmeta_c;
    for (int st = 1; st < 7; st++) fp32_m_q[st] <= fp32_m_q[st - 1];

    if (fp32_f6_fire_c && !fp32_m_q[6].beat_last) begin
      for (int ln = 0; ln < VPU_LANES; ln++) begin
        fp32_acc_lo_q[ln] <= fp32_ret_data_c[ln*128 +: 64];
      end
    end

    // Credit-Gated 8-Entry Power-of-2 Output Drain FIFO writes (NOR2-friendly <=64b slices!)
    for (int e = 0; e < OUT_FIFO_DEPTH; e++) begin
      if (fifo_we_meta_c[e]) begin
        out_fifo_is_mask_q[e]    <= fifo_push_is_mask_c;
        out_fifo_fflags_q[e]     <= fifo_push_fflags_c;
        out_fifo_vxsat_q[e]      <= fifo_push_vxsat_c;
        out_fifo_illegal_q[e]    <= fifo_push_illegal_c;
        out_fifo_fp64_trap_q[e]  <= fifo_push_fp64_trap_c;
        out_fifo_tag_q[e]        <= fifo_push_tag_c;
        out_fifo_vd_q[e]         <= fifo_push_vd_c;
        out_fifo_wr_vrf_q[e]     <= fifo_push_wr_vrf_c;
      end
      for (int s = 0; s < VPU_LANES*2; s++) begin
        if (fifo_we_d_c[s][e]) out_fifo_data_q[e][s*64 +: 64] <= fifo_push_data_c[s*64 +: 64];
      end
    end
  end

  // ==========================================================================
  // 9. Outputs (Pure Registered Credit-Gated 8-Entry Output Drain FIFO!)
  // ==========================================================================
  always_comb begin : rsp_mask_extract
    rsp_mask_o = '0;
    if (out_fifo_is_mask_q[rsp_rp_m_c]) begin
      for (int ln = 0; ln < VPU_LANES; ln++) begin
        rsp_mask_o[ln*16 +: 16] = out_fifo_rd_data_c[ln*128 +: 16];
      end
    end
  end

  assign rsp_valid_o       = out_fifo_nonempty_c && !flush_i;
  assign rsp_data_o        = out_fifo_rd_data_c;
  assign rsp_is_mask_o     = out_fifo_is_mask_q[rsp_rp_m_c];
  assign rsp_fflags_o      = out_fifo_fflags_q[rsp_rp_m_c];
  assign rsp_vxsat_o       = out_fifo_vxsat_q[rsp_rp_m_c];
  assign rsp_illegal_o     = out_fifo_illegal_q[rsp_rp_m_c];
  assign fp64_trap_o       = out_fifo_fp64_trap_q[rsp_rp_m_c] && rsp_valid_o;
  assign rsp_tag_o         = out_fifo_tag_q[rsp_rp_m_c];
  assign rsp_vd_o          = out_fifo_vd_q[rsp_rp_m_c];

  assign o_busy_o          = rf_valid_q || rf_need_vd_q || int_pipe_busy_c ||
                             fp32_fma_busy_c || aux_busy_c || out_fifo_nonempty_c;
  assign o_issue_cnt_o     = issue_cnt_q;
  assign o_retire_cnt_o    = retire_cnt_q;
  assign o_fpu_issue_cnt_o = fpu_issue_cnt_q;
  assign o_fpu_latency_o   = aux_lat_c;

endmodule : mosaic_vpu_pipe128

`resetall
`default_nettype wire
