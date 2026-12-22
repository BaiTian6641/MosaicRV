// ============================================================================
// mosaic_fpu -- Unified 3-Stage Pipelined FMA FPU (Wave 13C-1, Defect #7)
// supporting IEEE-754 FP64 (D), FP32 (S), full Zfh (FP16), Zfbfmin (BF16),
// mandatory Zfa + Zfhmin, and internal RVV 1.0 vector numeric helpers.
//
// Architecture (Wave 13C-1):
//   * ONE single 53x53-bit significand multiplier shared across FADD/FSUB/
//     FMUL/FMADD/FMSUB/FNMADD/FNMSUB in D, S, H, and BF16.
//   * ONE shared 108-bit alignment right-shifter (sticky-accumulating),
//     ONE 109-bit add/sub, ONE balanced 7-level LZC + 109-bit left normalizer,
//     and ONE unified 4-format `fpuc_round_pack` rounder across all ops.
//   * ONE shared 60-bit restoring div/sqrt engine (1 step/cycle legacy or
//     2 steps/cycle Radix-4 when `FAST_DIV_SQRT=1 && fast_div_en_i=1`), with
//     zero combinational `$div`/`$mod` and constant operand-independent latency
//     (Zkt compliant).
//   * Parameter `PIPE_FMA` (default `FAST_DIV_SQRT`):
//       - `PIPE_FMA=1`: True II=1 (1 op/cycle) elastic 3-stage pipeline
//         (p1 -> p2 -> res, uniform 3-cycle latency for all non-DIV/SQRT ops,
//         30/31-cycle Radix-4 DIV/SQRT draining into p2 -> res) with per-stage
//         partial flush (`pflush_*`) support.
//       - `PIPE_FMA=0`: identical single shared hardware datapath with zero
//         intermediate FMA pipeline regs, preserving exact legacy 1/66/58-cycle
//         unit-test contracts (`tb_fpu`, `tb_vec`).
//   * Pure bulk datapath/pipeline payload registers live in a clock-only
//     `always_ff @(posedge clk_i)` block (`slang-tidy` `[RegisterHasNoReset]`
//     clean), while all control/FSM/valid/counter state is cleanly reset.
// ============================================================================

`default_nettype none
`resetall

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*res_data_hi16_o*"
lint_off -rule PINMISSING -file "*" -match "*res_fp80_cc_o*"
`verilog
`endif

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

module mosaic_fpu #(
    // Constant-time Radix-4 (2 restoring steps/cycle) div/sqrt when enabled;
    // default 0 preserves legacy 66/58-cycle div/sqrt contracts.
    parameter bit          FAST_DIV_SQRT = 1'b0,
    // True II=1 3-stage elastic pipelined FMA when enabled; defaults to
    // FAST_DIV_SQRT so legacy TBs keep 1-cycle fast-op latency while high-Fmax
    // core builds run the full II=1 3-stage pipelined FMA.
    parameter bit          PIPE_FMA      = FAST_DIV_SQRT,
    // High-Fmax 11-stage II=1 split-multiply 15-FO4 pipelined FMA
    // (p0a unpack-LZC -> p0b unpack-shift -> p1a 9x(18x18) split mul ->
    // p1b CSA+88b csel add -> p2a1 coarse align -> p2a2 fine align/swap ->
    // p2b 109b csel add -> p3a coarse norm -> p3b fine norm/exp ->
    // p3c 56b denorm shift -> res csel inc/pack); default 0 preserves exact
    // 3-cycle PIPE_FMA=1 latency.
    parameter bit          PIPE_FMA_DEEP  = 1'b0,
    // ROB entry count for per-stage partial flush distance checks.
    parameter int unsigned ROB_N          = (1 << mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX),
    // Optional explicit 2-stage 53x53 split-multiply selector (defaults to PIPE_FMA_DEEP).
    parameter bit          PIPE_FMA_SPLIT = PIPE_FMA_DEEP,
    // Optional slim VPU shared-FP64 mode (strips unused ROB pflush & scalar-only Zfa FLI/MV).
    parameter bit          SLIM_VPU_FP64  = 1'b0,
    // W4 v3.1 Phase 3A: Native x87 (FP80) 64-bit mantissa / 15-bit exponent +
    // idle integer 64x64 mul / 66b div borrow (disabled cleanly when 0 or SLIM_VPU_FP64=1).
    parameter bit          FP80_EN        = 1'b1,
    localparam int unsigned FPU_ROB_INDEX_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX,
    localparam int unsigned FPU_ROB_GEN_W   = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN,
    localparam int unsigned FPU_UOP_INDEX_W = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX,
    localparam int unsigned FPU_DIV_STEPS   = 65,
    localparam logic [7:0]  FPU_LAT_DIV     = 8'd66,
    localparam logic [7:0]  FPU_LAT_FAST    = 8'd1
) (
    input  logic                        clk_i,
    input  logic                        rst_i,

    // request -- tagged, pipelined (II=1 when PIPE_FMA=1) or single in flight
    input  logic                        req_valid_i,
    output logic                        req_ready_o,
    input  mosaic_pkg::fp_op_e          req_op_i,
    input  logic                        req_fmt_i,   // 1 = single (S), 0 = double (D)
    input  logic [2:0]                  req_rm_i,    // resolved rounding mode
    input  logic                        req_iw_i,    // cvt: 1 = 64-bit integer side
    input  logic                        req_is_i,    // cvt: 1 = signed integer side
    input  logic [63:0]                 req_a_i,     // rs1 bits (FP or integer)
    input  logic [63:0]                 req_b_i,     // rs2 bits (FP)
    input  logic [63:0]                 req_c_i,     // rs3 bits (FMA third operand)
    input  logic [FPU_ROB_INDEX_W-1:0]  req_rob_index_i,
    input  logic [FPU_ROB_GEN_W-1:0]    req_rob_gen_i,
    input  logic [FPU_UOP_INDEX_W-1:0]  req_uop_index_i,

    input  logic                        flush_i,

    // response -- the same tag, an explicit ready/valid pair, and the flags
    output logic                        res_valid_o,
    input  logic                        res_ready_i,
    output logic [63:0]                 res_data_o,
    output logic [4:0]                  res_fflags_o,   // {NV,DZ,OF,UF,NX}
    output logic [FPU_ROB_INDEX_W-1:0]  res_rob_index_o,
    output logic [FPU_ROB_GEN_W-1:0]    res_rob_gen_o,
    output logic [FPU_UOP_INDEX_W-1:0]  res_uop_index_o,

    // status and coverage
    output logic                        o_busy,
    output logic [7:0]                  o_latency_o,
    output logic [6:0]                  o_iter,
    output logic [31:0]                 o_accepted_ctr,
    output logic [31:0]                 o_completed_ctr,
    output logic [31:0]                 o_cancelled_ctr,
    output logic [31:0]                 o_killed_res_ctr,
    input  logic                        fast_div_en_i    = 1'b1,
    // Optional extended 2-bit format selector for full Zfh (2'd2) & Zfbfmin (2'd3).
    input  logic                        req_fmt_ext_en_i = 1'b0,
    input  logic [1:0]                  req_fmt_ext_i    = 2'd0,
    // Optional per-stage ROB partial flush (used by mosaic_fp_unit when PIPE_FMA=1).
    input  logic                        pflush_valid_i   = 1'b0,
    input  logic [FPU_ROB_INDEX_W-1:0]  pflush_head_i    = '0,
    input  logic [$clog2(ROB_N + 1)-1:0] pflush_keep_i   = '0,
    // W4 v3.1 Phase 3A: Native x87 (FP80) & Reverse-Empowerment Integer Borrow Ports
    // (all new inputs default to '0 / 2'b11 so legacy instantiations need zero edits).
    // When req_int_borrow_en_i == 1: req_iw_i == 1 selects RV64M *W (32-bit word) forms.
    input  logic                        req_fp80_en_i         = 1'b0,
    input  logic [15:0]                 req_a_hi16_i          = 16'd0,
    input  logic [15:0]                 req_b_hi16_i          = 16'd0,
    input  logic [15:0]                 req_c_hi16_i          = 16'd0,
    input  logic [1:0]                  req_fp80_pc_i         = 2'b11,
    input  logic [1:0]                  req_fp80_aux_op_i     = 2'd0,
    input  logic                        req_fp80_to_narrow_i  = 1'b0,
    output logic [15:0]                 res_data_hi16_o,
    output logic [3:0]                  res_fp80_cc_o,
    input  logic                        req_int_borrow_en_i   = 1'b0,
    input  logic [2:0]                  req_int_borrow_op_i   = 3'd0
);

  // ---------------------------------------------------------------- mutants
  // All mutant defines checked by run_fpu_controls.py, run_zfa_controls.py,
  // run_zvfhmin_controls.py, and run_stage_g3_controls.py are declared here.
`ifdef MOSAIC_FPU_MUTANT_RM_TIE_AWAY
  localparam bit MutTieAway        = 1'b1;
`else
  localparam bit MutTieAway        = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_DROP_NX
  localparam bit MutDropNx         = 1'b1;
`else
  localparam bit MutDropNx         = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_NONCANONICAL_NAN
  localparam bit MutNonCanon       = 1'b1;
`else
  localparam bit MutNonCanon       = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FLUSH_SUBNORMAL
  localparam bit MutFlushSub       = 1'b1;
`else
  localparam bit MutFlushSub       = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FMA_RS3_IGNORED
  localparam bit MutFmaRs3Ignored  = 1'b1;
`else
  localparam bit MutFmaRs3Ignored  = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_SQRT_DROP_REM
  localparam bit MutSqrtDropRem    = 1'b1;
`else
  localparam bit MutSqrtDropRem    = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_DIV_DROP_STICKY
  localparam bit MutDivDropSticky  = 1'b1;
`else
  localparam bit MutDivDropSticky  = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_TININESS_BEFORE
  localparam bit MutTininessBefore = 1'b1;
`else
  localparam bit MutTininessBefore = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_CVT_H_ALWAYS_RNE
  localparam bit MutCvtHAlwaysRne  = 1'b1;
`else
  localparam bit MutCvtHAlwaysRne  = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FMV_X_H_NOEXT
  localparam bit MutFmvXHNoExt     = 1'b1;
`else
  localparam bit MutFmvXHNoExt     = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FLI_WRONG
  localparam bit MutFliWrong       = 1'b1;
`else
  localparam bit MutFliWrong       = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FMINM_NAN
  localparam bit MutFminmNan       = 1'b1;
`else
  localparam bit MutFminmNan       = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_MINM_ZERO_SIGN
  localparam bit MutMinmZeroSign   = 1'b1;
`else
  localparam bit MutMinmZeroSign   = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FLEQ_SIGNALLING
  localparam bit MutFleqSignalling = 1'b1;
`else
  localparam bit MutFleqSignalling = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_ROUND_NX
  localparam bit MutRoundNx        = 1'b1;
`else
  localparam bit MutRoundNx        = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_CVTMOD_SATURATE
  localparam bit MutCvtmodSaturate = 1'b1;
`else
  localparam bit MutCvtmodSaturate = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FP80_PC_IGNORE
  localparam bit MutFp80PcIgnore   = 1'b1;
`else
  localparam bit MutFp80PcIgnore   = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FP80_UNNORMAL_OK
  localparam bit MutFp80UnnormalOk = 1'b1;
`else
  localparam bit MutFp80UnnormalOk = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_FP80_TRUNC53
  localparam bit MutFp80Trunc53    = 1'b1;
`else
  localparam bit MutFp80Trunc53    = 1'b0;
`endif
`ifdef MOSAIC_FPU_MUTANT_INT_BORROW_BAD
  localparam bit MutIntBorrowBad   = 1'b1;
`else
  localparam bit MutIntBorrowBad   = 1'b0;
`endif

  // Parameterized datapath widths: single unified engine widened to 64b/18b/130b/70b
  // when FP80_EN=1 && !SLIM_VPU_FP64 across ALL pipeline modes (PIPE_FMA=0/1,
  // PIPE_FMA_SPLIT=1, PIPE_FMA_DEEP=1), collapsing to exact 53b/14b/108b/60b
  // when FP80_EN=0 or SLIM_VPU_FP64=1.
  localparam bit          USE_PIPE_DEEP = PIPE_FMA && (PIPE_FMA_DEEP || PIPE_FMA_SPLIT);
  localparam bit          USE_FP80      = FP80_EN && !SLIM_VPU_FP64;
  localparam int unsigned MANT_W        = USE_FP80 ? 64 : 53;
  localparam int unsigned FRAC_W        = MANT_W - 1;
  localparam int unsigned EXP_W         = USE_FP80 ? 18 : 14;
  localparam int unsigned EXP_EXT_W     = USE_FP80 ? 18 : 16;
  localparam int unsigned PROD_W        = 2 * MANT_W;
  localparam int unsigned ALIGN_W       = PROD_W + 2;
  localparam int unsigned SUM_W         = ALIGN_W + 1;
  localparam int unsigned SIG_W         = MANT_W + 3;
  localparam int unsigned Q_W           = MANT_W + 1;
  localparam int unsigned DS_REM_W      = USE_FP80 ? 68 : 58;
  localparam int unsigned DS_QUOT_W     = USE_FP80 ? 67 : 57;
  localparam int unsigned DS_AUX_W      = USE_FP80 ? 66 : 54;
  localparam int unsigned DS_SUB_W      = USE_FP80 ? 70 : 60;


`include "mosaic_fpu_shared_funcs.svh"

  generate
    if (USE_PIPE_DEEP) begin : g_pipe_deep
      mosaic_fpu_pipe_deep #(
        .FAST_DIV_SQRT  (FAST_DIV_SQRT),
        .PIPE_FMA       (PIPE_FMA),
        .PIPE_FMA_DEEP  (PIPE_FMA_DEEP),
        .ROB_N          (ROB_N),
        .PIPE_FMA_SPLIT (PIPE_FMA_SPLIT),
        .SLIM_VPU_FP64  (SLIM_VPU_FP64),
        .FP80_EN        (FP80_EN)
      ) u_pipe_deep (
        .clk_i                (clk_i),
        .rst_i                (rst_i),
        .req_valid_i          (req_valid_i),
        .req_ready_o          (req_ready_o),
        .req_op_i             (req_op_i),
        .req_fmt_i            (req_fmt_i),
        .req_rm_i             (req_rm_i),
        .req_iw_i             (req_iw_i),
        .req_is_i             (req_is_i),
        .req_a_i              (req_a_i),
        .req_b_i              (req_b_i),
        .req_c_i              (req_c_i),
        .req_rob_index_i      (req_rob_index_i),
        .req_rob_gen_i        (req_rob_gen_i),
        .req_uop_index_i      (req_uop_index_i),
        .flush_i              (flush_i),
        .res_valid_o          (res_valid_o),
        .res_ready_i          (res_ready_i),
        .res_data_o           (res_data_o),
        .res_fflags_o         (res_fflags_o),
        .res_rob_index_o      (res_rob_index_o),
        .res_rob_gen_o        (res_rob_gen_o),
        .res_uop_index_o      (res_uop_index_o),
        .o_busy               (o_busy),
        .o_latency_o          (o_latency_o),
        .o_iter               (o_iter),
        .o_accepted_ctr       (o_accepted_ctr),
        .o_completed_ctr      (o_completed_ctr),
        .o_cancelled_ctr      (o_cancelled_ctr),
        .o_killed_res_ctr     (o_killed_res_ctr),
        .fast_div_en_i        (fast_div_en_i),
        .req_fmt_ext_en_i     (req_fmt_ext_en_i),
        .req_fmt_ext_i        (req_fmt_ext_i),
        .pflush_valid_i       (pflush_valid_i),
        .pflush_head_i        (pflush_head_i),
        .pflush_keep_i        (pflush_keep_i),
        .req_fp80_en_i        (req_fp80_en_i),
        .req_a_hi16_i         (req_a_hi16_i),
        .req_b_hi16_i         (req_b_hi16_i),
        .req_c_hi16_i         (req_c_hi16_i),
        .req_fp80_pc_i        (req_fp80_pc_i),
        .req_fp80_aux_op_i    (req_fp80_aux_op_i),
        .req_fp80_to_narrow_i (req_fp80_to_narrow_i),
        .res_data_hi16_o      (res_data_hi16_o),
        .res_fp80_cc_o        (res_fp80_cc_o),
        .req_int_borrow_en_i  (req_int_borrow_en_i),
        .req_int_borrow_op_i  (req_int_borrow_op_i)
      );
    end else begin : g_std_fpu
  // ==========================================================================
  // Unified Datapath Wiring & Elastic II=1 3-Stage / 11-Stage Split-Mul FPU
  // ==========================================================================
  localparam int unsigned FPU_PFLUSH_OCC_W = $clog2(ROB_N + 1);
  localparam int unsigned FPU_PFLUSH_SUM_W = FPU_PFLUSH_OCC_W + 1;

  // Shared circular-window ROB partial-flush precompute (replaces 12x chained sub+add+cmp!):
  //   - Bottleneck (R12 Sky130HD): Each of the 12 pipeline stages computed `dist = (idx >= head)
  //     ? (idx - head) : (ROB_N - head + idx); dist >= keep` (12 logic levels, 3.27ns -> 5.95ns
  //     through o_cancelled_ctr popcount).
  //   - Fix (ECE 551 algebraic hoisting): Compute cut = (head + keep) mod ROB_N ONCE across all
  //     12 stages; each stage only evaluates two parallel W-bit compares `(idx < head)` and
  //     `(idx >= cut)` combined by 1 mux (4 levels, ~1.0ns; saves 24 adders, 100% cycle-exact).
  //   - Contract: Bit-exact for all ROB_N >= 1, 0 <= head/idx < ROB_N, 0 <= keep <= ROB_N.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [FPU_PFLUSH_SUM_W-1:0] pflush_sum_hk_c;
  logic                        pflush_wrap_c, pflush_all_c, pflush_none_c;
  logic [FPU_ROB_INDEX_W-1:0]  pflush_cut_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign pflush_sum_hk_c = FPU_PFLUSH_SUM_W'(pflush_head_i) + FPU_PFLUSH_SUM_W'(pflush_keep_i);
  assign pflush_wrap_c   = (pflush_sum_hk_c >= FPU_PFLUSH_SUM_W'(ROB_N));
  assign pflush_all_c    = (pflush_keep_i == '0);
  assign pflush_none_c   = (pflush_keep_i >= FPU_PFLUSH_OCC_W'(ROB_N));
  assign pflush_cut_c    = pflush_wrap_c
                           ? FPU_ROB_INDEX_W'(pflush_sum_hk_c - FPU_PFLUSH_SUM_W'(ROB_N))
                           : FPU_ROB_INDEX_W'(pflush_sum_hk_c);

  // ECE 551/552 Teaching Note — Circular ROB Partial-Flush Age Comparator:
  //   - Bottleneck: Computing `(idx - head) mod ROB_N >= keep` per pipeline stage places an
  //     extra subtractor on every stage's valid/flush cone across 11 deep pipeline stages.
  //   - Fix: Pre-compute `cut = (head + keep) mod ROB_N` and `wrap` ONCE at the top level, then
  //     reduce each stage's younger-than-cut test to two parallel magnitude compares (`< head`,
  //     `>= cut`) plus a 2:1 wrap mux (~5 logic levels). `SLIM_VPU_FP64` folds this to `1'b0`.
  //   - Contract: Exact circular-buffer age match on single-cycle `pflush_valid_i`; zero extra
  //     latency; cleanly squashes only speculative entries younger than the mispredicted ROB slot.
  function automatic logic fpu_rob_younger(input logic [FPU_ROB_INDEX_W-1:0] idx);
    logic lt_h, ge_c, in_flush_win;
    if (SLIM_VPU_FP64) begin
      fpu_rob_younger = 1'b0;
    end else begin
      lt_h         = (idx < pflush_head_i);
      ge_c         = (idx >= pflush_cut_c);
      in_flush_win = pflush_wrap_c ? (lt_h && ge_c) : (lt_h || ge_c);
      fpu_rob_younger = pflush_valid_i && (pflush_all_c || (!pflush_none_c && in_flush_win));
    end
  endfunction

  typedef enum logic [2:0] {
    DS_IDLE  = 3'd0,
    DS_DIV   = 3'd1,
    DS_SQRT  = 3'd2,
    DS_PREP1 = 3'd3,
    DS_PREP2 = 3'd4,
    DS_FIN   = 3'd5
  } ds_state_e;

  // Control / valid / counter registers (cleanly reset on rst_i).
  ds_state_e   ds_state_r;
  logic        res_valid_r;
  logic [7:0]  lat_r;
  logic [6:0]  iter_r;
  logic        ds_special_r;
  logic [31:0] accepted_r, completed_r, cancelled_r, killed_r;

  // Bulk datapath payload registers (unreset, always written before read).
  logic [FPU_ROB_INDEX_W-1:0] res_rob_r;
  logic [FPU_ROB_GEN_W-1:0]   res_gen_r;
  logic [FPU_UOP_INDEX_W-1:0] res_uop_r;
  logic [63:0]                res_data_r;
  logic [4:0]                 res_flags_r;
  logic [15:0]                res_hi16_out_c;
  logic [3:0]                 res_cc_out_c;

  // Shared DIV/SQRT working datapath + metadata registers (unreset).
  logic [2:0]                 ds_rm_r;
  logic [FPU_ROB_INDEX_W-1:0] ds_rob_r;
  logic [FPU_ROB_GEN_W-1:0]   ds_gen_r;
  logic [FPU_UOP_INDEX_W-1:0] ds_uop_r;
  logic [63:0]                ds_special_bits_r;
  logic [4:0]                 ds_special_flags_r;
  logic                       ds_sign_r;
  logic                       ds_qlead_r;
  logic                       ds_tail_nz_r;

  // Parameterized DIV/SQRT registers for !USE_PIPE_DEEP (single shared engine!).
  /* verilator lint_off UNUSEDSIGNAL */
  logic [2:0]                 ds_fmt3_r;
  logic [1:0]                 ds_pc_r;
  logic                       ds_is_fp80_r;
  logic                       ds_fp80_cc_en_r;
  logic                       ds_is_int_r;
  logic                       ds_int_is_rem_r;
  logic                       ds_int_w_r;
  logic                       ds_int_rneg_r;
  logic [15:0]                ds_special_hi16_r;
  logic [3:0]                 ds_special_cc_r;
  logic [DS_REM_W-1:0]        ds_rem_w_r;
  logic [DS_QUOT_W-1:0]       ds_quot_w_r;
  logic [DS_AUX_W-1:0]        ds_aux_w_r;
  logic signed [EXP_W-1:0]    ds_exp_w_r;
  /* verilator lint_on UNUSEDSIGNAL */

  // --------------------------------------------------- format & op decode
  logic [1:0] op_fmt_c, src_fmt_c, dst_fmt_c;
  logic       op_is_addsub_c, op_is_mul_c, op_is_fma4_c, op_uses_fma_c;
  logic       op_is_div_c, op_is_sqrt_c;
  logic       op_is_cvt_if_c, op_is_cvt_ff_c, op_is_round_c, op_uses_rnd_pipe_c;
  logic       op_is_cvtmod_c;
  logic       fma_neg_p_c, fma_neg_c_c;

  // W4 v3.1 FP80 & Integer Borrow unified decode
  /* verilator lint_off UNUSEDSIGNAL */
  logic       int_borrow_eff_c, int_is_mul_c, int_is_div_c;
  logic       fp80_en_eff_c, fp80_aux_rndint_c, fp80_aux_fscale_c, fp80_aux_cvt_c, fp80_aux_any_c;
  logic [1:0] narrow_fmt_c;
  logic [2:0] op_fmt3_c, src_fmt3_c, dst_fmt3_c;
  logic [1:0] fp80_pc_eff_c;
  logic       fp80_cc_en_c, fp80_i16_c;
  logic       op_is_addsub_w_c, op_is_mul_w_c, op_uses_fma_w_c;
  logic       op_is_div_w_c, op_is_sqrt_w_c;
  logic       op_is_cvt_if_w_c, op_is_round_w_c, op_uses_rnd_pipe_w_c, op_is_cvtmod_w_c;
  /* verilator lint_on UNUSEDSIGNAL */

  assign op_fmt_c  = fpuc_op_fmt(req_op_i, req_fmt_i, req_fmt_ext_en_i, req_fmt_ext_i);
  assign src_fmt_c = fpuc_src_fmt(req_op_i, op_fmt_c, req_fmt_ext_en_i, req_fmt_ext_i);
  assign dst_fmt_c = fpuc_dst_fmt(req_op_i, op_fmt_c, req_fmt_ext_en_i, req_fmt_ext_i);

  assign op_is_addsub_c = (req_op_i == mosaic_pkg::FP_ADD) ||
                          (req_op_i == mosaic_pkg::FP_SUB);
  assign op_is_mul_c    = (req_op_i == mosaic_pkg::FP_MUL);
  assign op_is_fma4_c   = (req_op_i == mosaic_pkg::FP_MADD)    ||
                          (req_op_i == mosaic_pkg::FP_MSUB)    ||
                          (req_op_i == mosaic_pkg::FP_NMADD)   ||
                          (req_op_i == mosaic_pkg::FP_NMSUB)   ||
                          (req_op_i == mosaic_pkg::FP_MADD_H)  ||
                          (req_op_i == mosaic_pkg::FP_MSUB_H)  ||
                          (req_op_i == mosaic_pkg::FP_NMADD_H) ||
                          (req_op_i == mosaic_pkg::FP_NMSUB_H);
  assign op_uses_fma_c  = op_is_addsub_c || op_is_mul_c || op_is_fma4_c;

  assign op_is_div_c    = (req_op_i == mosaic_pkg::FP_DIV) ||
                          (req_op_i == mosaic_pkg::FP_DIV_H);
  assign op_is_sqrt_c   = (req_op_i == mosaic_pkg::FP_SQRT) ||
                          (req_op_i == mosaic_pkg::FP_SQRT_H);

  assign op_is_cvt_if_c = (req_op_i == mosaic_pkg::FP_CVT_IF);
  assign op_is_cvt_ff_c = (req_op_i == mosaic_pkg::FP_CVT_FS)  ||
                          (req_op_i == mosaic_pkg::FP_CVT_SF)  ||
                          (req_op_i == mosaic_pkg::FP_CVT_S_H) ||
                          (req_op_i == mosaic_pkg::FP_CVT_D_H) ||
                          (req_op_i == mosaic_pkg::FP_CVT_H_S) ||
                          (req_op_i == mosaic_pkg::FP_CVT_H_D);
  assign op_is_round_c  = (req_op_i == mosaic_pkg::FP_ROUND) ||
                          (req_op_i == mosaic_pkg::FP_ROUNDNX);
  assign op_uses_rnd_pipe_c = op_is_cvt_if_c || op_is_cvt_ff_c || op_is_round_c;
  assign op_is_cvtmod_c = (req_op_i == mosaic_pkg::FP_CVTMOD);

  assign fma_neg_p_c = (req_op_i == mosaic_pkg::FP_NMADD)   ||
                       (req_op_i == mosaic_pkg::FP_NMSUB)   ||
                       (req_op_i == mosaic_pkg::FP_NMADD_H) ||
                       (req_op_i == mosaic_pkg::FP_NMSUB_H);
  assign fma_neg_c_c = (req_op_i == mosaic_pkg::FP_SUB)     ||
                       (req_op_i == mosaic_pkg::FP_MSUB)    ||
                       (req_op_i == mosaic_pkg::FP_NMADD)   ||
                       (req_op_i == mosaic_pkg::FP_MSUB_H)  ||
                       (req_op_i == mosaic_pkg::FP_NMADD_H);

  assign int_borrow_eff_c  = USE_FP80 && req_int_borrow_en_i;
  assign int_is_mul_c      = int_borrow_eff_c && !req_int_borrow_op_i[2];
  assign int_is_div_c      = int_borrow_eff_c &&  req_int_borrow_op_i[2];
  assign fp80_en_eff_c     = USE_FP80 && req_fp80_en_i && !int_borrow_eff_c;
  assign fp80_aux_rndint_c = fp80_en_eff_c && (req_fp80_aux_op_i == 2'd1);
  assign fp80_aux_fscale_c = fp80_en_eff_c && (req_fp80_aux_op_i == 2'd2);
  assign fp80_aux_cvt_c    = fp80_en_eff_c && (req_fp80_aux_op_i == 2'd3);
  assign fp80_aux_any_c    = fp80_aux_rndint_c || fp80_aux_fscale_c || fp80_aux_cvt_c;
  assign narrow_fmt_c      = req_fmt_ext_en_i ? req_fmt_ext_i
                                              : (req_fmt_i ? FPU_FMT_S : FPU_FMT_D);
  assign op_fmt3_c         = fp80_en_eff_c ? FPU_FMT3_FP80 : {1'b0, op_fmt_c};
  assign src_fmt3_c        = fp80_aux_cvt_c
                             ? (req_fp80_to_narrow_i ? FPU_FMT3_FP80 : {1'b0, narrow_fmt_c})
                             : (fp80_en_eff_c ? FPU_FMT3_FP80 : {1'b0, src_fmt_c});
  assign dst_fmt3_c        = fp80_aux_cvt_c
                             ? (req_fp80_to_narrow_i ? {1'b0, narrow_fmt_c} : FPU_FMT3_FP80)
                             : (fp80_en_eff_c ? FPU_FMT3_FP80 : {1'b0, dst_fmt_c});

  assign op_is_addsub_w_c     = !int_borrow_eff_c && !fp80_aux_any_c && op_is_addsub_c;
  assign op_is_mul_w_c        = !int_borrow_eff_c && !fp80_aux_any_c && op_is_mul_c;
  assign op_uses_fma_w_c      = int_is_mul_c ||
                                (!int_borrow_eff_c && !fp80_aux_any_c && op_uses_fma_c);
  assign op_is_div_w_c        = int_is_div_c ||
                                (!int_borrow_eff_c && !fp80_aux_any_c && op_is_div_c);
  assign op_is_sqrt_w_c       = !int_borrow_eff_c && !fp80_aux_any_c && op_is_sqrt_c;
  assign op_is_cvt_if_w_c     = !int_borrow_eff_c && !fp80_aux_any_c && op_is_cvt_if_c;
  assign op_is_round_w_c      = !int_borrow_eff_c && !fp80_aux_any_c && op_is_round_c;
  assign op_uses_rnd_pipe_w_c = !int_borrow_eff_c &&
                                (fp80_aux_any_c || op_uses_rnd_pipe_c);
  assign op_is_cvtmod_w_c     = !int_borrow_eff_c && !fp80_aux_any_c && op_is_cvtmod_c;
  // x87 FCW.PC applies strictly to FP80 arithmetic ops (FADD/FSUB/FMUL/FMA/FDIV/FSQRT).
  assign fp80_pc_eff_c        = (fp80_en_eff_c && !fp80_aux_any_c &&
                                 (op_uses_fma_c || op_is_div_c || op_is_sqrt_c))
                                ? req_fp80_pc_i : 2'b11;
  assign fp80_cc_en_c         = fp80_en_eff_c;
  assign fp80_i16_c           = fp80_en_eff_c && !fp80_aux_any_c &&
                                req_fmt_ext_en_i && (req_fmt_ext_i == FPU_FMT_H) && !req_iw_i;

  // ------------------------------------------------ 3 shared unpackers total
  logic [63:0] c_in_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [15:0] c_hi16_in_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign c_in_c      = (op_is_fma4_c && MutFmaRs3Ignored) ? 64'd0 : req_c_i;
  assign c_hi16_in_c = (op_is_fma4_c && MutFmaRs3Ignored) ? 16'd0 : req_c_hi16_i;

  /* verilator lint_off UNUSEDSIGNAL */
  fp_unpack_w_t ua_w_c, ub_w_c, uc_w_c;
  fp_unpack_w_t fma_ub_w_c, fma_uc_w_c;
  logic [63:0]  fma_c_raw_w_c;
  /* verilator lint_on UNUSEDSIGNAL */
    if (!USE_PIPE_DEEP) begin : g_unp_std
      assign ua_w_c = fpuc_unpack_w(req_a_i, req_a_hi16_i, src_fmt3_c);
      assign ub_w_c = fpuc_unpack_w(req_b_i, req_b_hi16_i, op_fmt3_c);
      assign uc_w_c = fpuc_unpack_w(c_in_c,  c_hi16_in_c,  op_fmt3_c);
      always_comb begin
        if (op_is_addsub_w_c) begin
          fma_ub_w_c      = '0;
          fma_ub_w_c.mant = {1'b1, {FRAC_W{1'b0}}}; // exact +1.0
          fma_uc_w_c      = ub_w_c;
          fma_c_raw_w_c   = req_b_i;
        end else begin
          fma_ub_w_c      = ub_w_c;
          fma_uc_w_c      = uc_w_c;
          fma_c_raw_w_c   = c_in_c;
        end
      end
    end else begin : g_unp_deep_stub
      assign ua_w_c        = '0;
      assign ub_w_c        = '0;
      assign uc_w_c        = '0;
      assign fma_ub_w_c    = '0;
      assign fma_uc_w_c    = '0;
      assign fma_c_raw_w_c = 64'd0;
    end

  // ----------------------------------------------- Stage 1 shared inputs
  /* verilator lint_off UNUSEDSIGNAL */
  // Parameterized Stage-1 wires (driven by g_pipe_deep; tied to '0 when !USE_PIPE_DEEP)
  fp_unpack_w_t       s1_ua_w_c;
  logic [63:0]        s1_a_c, s1_b_c;
  logic [15:0]        s1_a_hi16_c, s1_b_hi16_c;
  mosaic_pkg::fp_op_e s1_op_c;
  logic [2:0]         s1_dst_fmt3_c, s1_op_fmt3_c;

  // Parameterized FMA Stage 1 & Stage 2 (!USE_PIPE_DEEP ONLY -> single shared multiplier!)
  fma_s1_w_t          fma_s1_w_comb;
  fma_s1_w_t          fma_s2_w_in_c;
  fma_s2_w_t          fma_s2_w_comb;
  /* verilator lint_on UNUSEDSIGNAL */
    if (!USE_PIPE_DEEP) begin : g_fma_s2_std
      assign s1_ua_w_c     = '0;
      assign s1_a_c        = 64'd0;
      assign s1_b_c        = 64'd0;
      assign s1_a_hi16_c   = 16'd0;
      assign s1_b_hi16_c   = 16'd0;
      assign s1_op_c       = mosaic_pkg::FP_ADD;
      assign s1_dst_fmt3_c = 3'd0;
      assign s1_op_fmt3_c  = 3'd0;

      assign fma_s1_w_comb = fp_fma_stage1_w(
          ua_w_c, fma_ub_w_c, fma_uc_w_c, req_a_i, req_b_i, fma_c_raw_w_c,
          dst_fmt3_c, req_rm_i, fma_neg_p_c, fma_neg_c_c,
          op_is_addsub_w_c, op_is_mul_w_c,
          int_is_mul_c, req_int_borrow_op_i, req_iw_i
      );
      assign fma_s2_w_comb = fp_fma_stage2_w(fma_s2_w_in_c);
    end else begin : g_fma_s2_deep_stub
      assign fma_s1_w_comb = '0;
      assign fma_s2_w_comb = '0;
    end

  // ----------------------------------------------- Shared FP->Int, FROUND & FRNDINT prep
  /* verilator lint_off UNUSEDSIGNAL */
  fp_fi_shared_w_t fi_shared_w_c;
  /* verilator lint_on UNUSEDSIGNAL */
    if (!USE_PIPE_DEEP) begin : g_fi_std
      assign fi_shared_w_c = fp_fi_shared_w(
          ua_w_c, src_fmt3_c, req_rm_i, req_iw_i, req_is_i, fp80_i16_c, op_is_cvtmod_w_c
      );
    end else begin : g_fi_deep_stub
      assign fi_shared_w_c = '0;
    end

  // ----------------------------------------------- Shared CVT_IF / CVT_FF / FROUND / FRNDINT / FSCALE prep
  /* verilator lint_off UNUSEDSIGNAL */
  fma_s2_w_t cvt_rnd_prep_w_c;
  logic      cvt_needs_norm_w_c;
  /* verilator lint_on UNUSEDSIGNAL */
    if (!USE_PIPE_DEEP) begin : g_cvt_rnd_std
      always_comb begin : cvt_rnd_prep
        logic [63:0]                 int_src, int_mag;
        logic                        int_sign;
        logic                        round_nx_v;
        logic signed [EXP_EXT_W-1:0] scale_k, scale_exp;
        logic [15:0]                 scale_mag16;
        logic signed [63:0]          b_signed64;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [63:0]                 ub_m64;
        /* verilator lint_on UNUSEDSIGNAL */

        cvt_rnd_prep_w_c   = '0;
        cvt_needs_norm_w_c = 1'b0;
        scale_k            = exp_ext_s_t'(0);
        scale_exp          = exp_ext_s_t'(0);
        scale_mag16        = 16'd0;
        b_signed64         = 64'sd0;
        ub_m64             = 64'd0;
        if (fp80_i16_c) begin
          int_src = req_is_i ? {{48{req_a_i[15]}}, req_a_i[15:0]}
                             : {48'd0, req_a_i[15:0]};
        end else begin
          int_src = req_iw_i ? req_a_i
                             : (req_is_i ? {{32{req_a_i[31]}}, req_a_i[31:0]}
                                         : {32'd0, req_a_i[31:0]});
        end
        if (op_is_round_w_c || fp80_aux_rndint_c) begin
          int_sign = ua_w_c.sign;
          int_mag  = fi_shared_w_c.round_ip;
        end else if (req_is_i && int_src[63]) begin
          int_sign = 1'b1;
          int_mag  = (~int_src) + 64'd1;
        end else begin
          int_sign = 1'b0;
          int_mag  = int_src;
        end

        if (fp80_aux_rndint_c) begin
          round_nx_v = MutDropNx ? 1'b0 : fi_shared_w_c.round_inex;
        end else begin
          round_nx_v = MutRoundNx ? fi_shared_w_c.round_inex
                                  : ((req_op_i == mosaic_pkg::FP_ROUNDNX) & fi_shared_w_c.round_inex);
        end

        if (op_is_cvt_if_w_c) begin
          if (int_mag == 64'd0) begin
            cvt_rnd_prep_w_c.special = 1'b1;
            cvt_rnd_prep_w_c.sp_bits = fpuc_zero_lo(1'b0, dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16 = fpuc_zero_hi16(1'b0, dst_fmt3_c);
          end else begin
            cvt_needs_norm_w_c        = 1'b1;
            cvt_rnd_prep_w_c.sign_res = int_sign;
            cvt_rnd_prep_w_c.t_s      = exp_ext_s_t'(SUM_W - 2);
            cvt_rnd_prep_w_c.sum      = {{(SUM_W - 64){1'b0}}, int_mag};
            cvt_rnd_prep_w_c.sticky   = 1'b0;
          end
        end else if (op_is_round_w_c || fp80_aux_rndint_c) begin
          if (ua_w_c.is_nan) begin
            cvt_rnd_prep_w_c.special  = 1'b1;
            cvt_rnd_prep_w_c.sp_flags = {ua_w_c.is_snan, 4'b0000};
            cvt_rnd_prep_w_c.sp_bits  = fpuc_canon_nan_lo(dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16  = fpuc_canon_nan_hi16(dst_fmt3_c);
          end else if (ua_w_c.is_zero) begin
            cvt_rnd_prep_w_c.special = 1'b1;
            cvt_rnd_prep_w_c.sp_bits = fpuc_zero_lo(ua_w_c.sign, dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16 = fpuc_zero_hi16(ua_w_c.sign, dst_fmt3_c);
          end else if (ua_w_c.is_inf) begin
            cvt_rnd_prep_w_c.special = 1'b1;
            cvt_rnd_prep_w_c.sp_bits = fpuc_inf_lo(ua_w_c.sign, dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16 = fpuc_inf_hi16(ua_w_c.sign, dst_fmt3_c);
          end else if (fi_shared_w_c.round_pass) begin
            cvt_rnd_prep_w_c.special = 1'b1;
            cvt_rnd_prep_w_c.sp_bits = (USE_FP80 && dst_fmt3_c[2])
                                       ? req_a_i
                                       : fpuc_with_sign(req_a_i, ua_w_c.sign, dst_fmt3_c[1:0]);
            cvt_rnd_prep_w_c.sp_hi16 = (USE_FP80 && dst_fmt3_c[2]) ? req_a_hi16_i : 16'd0;
          end else if (int_mag == 64'd0) begin
            cvt_rnd_prep_w_c.special  = 1'b1;
            cvt_rnd_prep_w_c.sp_flags = {4'b0000, round_nx_v};
            cvt_rnd_prep_w_c.sp_bits  = fpuc_zero_lo(ua_w_c.sign, dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16  = fpuc_zero_hi16(ua_w_c.sign, dst_fmt3_c);
          end else begin
            cvt_needs_norm_w_c        = 1'b1;
            cvt_rnd_prep_w_c.sign_res = ua_w_c.sign;
            cvt_rnd_prep_w_c.t_s      = exp_ext_s_t'(SUM_W - 2);
            cvt_rnd_prep_w_c.sum      = {{(SUM_W - 64){1'b0}}, int_mag};
            cvt_rnd_prep_w_c.sticky   = 1'b0;
            cvt_rnd_prep_w_c.nx_ovr   = 1'b1;
            cvt_rnd_prep_w_c.nx_val   = round_nx_v;
            cvt_rnd_prep_w_c.c1_ovr   = fp80_aux_rndint_c;
            cvt_rnd_prep_w_c.c1_val   = fi_shared_w_c.round_inc;
          end
        end else if (USE_FP80 && fp80_aux_fscale_c) begin
          // x87 FSCALE: scale FP80 `a` by 2^k, where k is either:
          //   req_is_i == 0: truncated FP80 `b` ({req_b_hi16_i, req_b_i}) per Intel SDM
          //   req_is_i == 1: signed 64-bit integer in req_b_i
          b_signed64         = $signed(req_b_i);
          ub_m64             = 64'd0;
          ub_m64[MANT_W-1:0] = ub_w_c.mant;
          scale_k            = exp_ext_s_t'(0);
          scale_mag16        = 16'd0;
          if (!req_is_i) begin
            if (ua_w_c.is_nan || ub_w_c.is_nan) begin
              cvt_rnd_prep_w_c.special  = 1'b1;
              cvt_rnd_prep_w_c.sp_flags = {ua_w_c.is_snan | ub_w_c.is_snan, 4'b0000};
              cvt_rnd_prep_w_c.sp_bits  = fpuc_canon_nan_lo(FPU_FMT3_FP80);
              cvt_rnd_prep_w_c.sp_hi16  = fpuc_canon_nan_hi16(FPU_FMT3_FP80);
            end else if (ub_w_c.is_inf) begin
              cvt_rnd_prep_w_c.special = 1'b1;
              if ((ua_w_c.is_zero && !ub_w_c.sign) || (ua_w_c.is_inf && ub_w_c.sign)) begin
                cvt_rnd_prep_w_c.sp_flags = 5'b10000;
                cvt_rnd_prep_w_c.sp_bits  = fpuc_canon_nan_lo(FPU_FMT3_FP80);
                cvt_rnd_prep_w_c.sp_hi16  = fpuc_canon_nan_hi16(FPU_FMT3_FP80);
              end else if (!ub_w_c.sign) begin
                cvt_rnd_prep_w_c.sp_bits  = fpuc_inf_lo(ua_w_c.sign, FPU_FMT3_FP80);
                cvt_rnd_prep_w_c.sp_hi16  = fpuc_inf_hi16(ua_w_c.sign, FPU_FMT3_FP80);
              end else begin
                cvt_rnd_prep_w_c.sp_bits  = fpuc_zero_lo(ua_w_c.sign, FPU_FMT3_FP80);
                cvt_rnd_prep_w_c.sp_hi16  = fpuc_zero_hi16(ua_w_c.sign, FPU_FMT3_FP80);
              end
            end else if (ua_w_c.is_inf) begin
              cvt_rnd_prep_w_c.special = 1'b1;
              cvt_rnd_prep_w_c.sp_bits = fpuc_inf_lo(ua_w_c.sign, FPU_FMT3_FP80);
              cvt_rnd_prep_w_c.sp_hi16 = fpuc_inf_hi16(ua_w_c.sign, FPU_FMT3_FP80);
            end else if (ua_w_c.is_zero) begin
              cvt_rnd_prep_w_c.special = 1'b1;
              cvt_rnd_prep_w_c.sp_bits = fpuc_zero_lo(ua_w_c.sign, FPU_FMT3_FP80);
              cvt_rnd_prep_w_c.sp_hi16 = fpuc_zero_hi16(ua_w_c.sign, FPU_FMT3_FP80);
            end else begin
              if (ub_w_c.is_zero || (fp_sext_exp(ub_w_c.exp) < exp_ext_s_t'(0))) begin
                scale_k = exp_ext_s_t'(0);
              end else if (fp_sext_exp(ub_w_c.exp) >= exp_ext_s_t'(16)) begin
                // Clamp at |b| >= 2^16 so ua.exp + scale_k stays inside [-81981, +81919],
                // guaranteeing zero 18-bit signed wrap while always overflowing/underflowing FP80.
                scale_k = ub_w_c.sign ? -exp_ext_s_t'(65536) : exp_ext_s_t'(65536);
              end else begin
                scale_mag16 = ub_m64[63:48] >> (4'd15 - ub_w_c.exp[3:0]);
                scale_k     = ub_w_c.sign ? -exp_ext_s_t'({2'b00, scale_mag16})
                                          :  exp_ext_s_t'({2'b00, scale_mag16});
              end
              scale_exp                     = fp_sext_exp(ua_w_c.exp) + scale_k;
              cvt_rnd_prep_w_c.sign_res     = ua_w_c.sign;
              cvt_rnd_prep_w_c.t_s          = scale_exp;
              cvt_rnd_prep_w_c.sum[SIG_W-1:0] = {ua_w_c.mant, 3'b000};
              cvt_rnd_prep_w_c.sticky       = 1'b0;
            end
          end else begin
            // Signed int64 exponent scale in req_b_i
            if (ua_w_c.is_nan) begin
              cvt_rnd_prep_w_c.special  = 1'b1;
              cvt_rnd_prep_w_c.sp_flags = {ua_w_c.is_snan, 4'b0000};
              cvt_rnd_prep_w_c.sp_bits  = fpuc_canon_nan_lo(FPU_FMT3_FP80);
              cvt_rnd_prep_w_c.sp_hi16  = fpuc_canon_nan_hi16(FPU_FMT3_FP80);
            end else if (ua_w_c.is_inf) begin
              cvt_rnd_prep_w_c.special = 1'b1;
              cvt_rnd_prep_w_c.sp_bits = fpuc_inf_lo(ua_w_c.sign, FPU_FMT3_FP80);
              cvt_rnd_prep_w_c.sp_hi16 = fpuc_inf_hi16(ua_w_c.sign, FPU_FMT3_FP80);
            end else if (ua_w_c.is_zero) begin
              cvt_rnd_prep_w_c.special = 1'b1;
              cvt_rnd_prep_w_c.sp_bits = fpuc_zero_lo(ua_w_c.sign, FPU_FMT3_FP80);
              cvt_rnd_prep_w_c.sp_hi16 = fpuc_zero_hi16(ua_w_c.sign, FPU_FMT3_FP80);
            end else begin
              if (b_signed64 > 64'sd65536)       scale_k =  exp_ext_s_t'(65536);
              else if (b_signed64 < -64'sd65536) scale_k = -exp_ext_s_t'(65536);
              else                               scale_k =  exp_ext_s_t'(req_b_i[EXP_EXT_W-1:0]);
              scale_exp                     = fp_sext_exp(ua_w_c.exp) + scale_k;
              cvt_rnd_prep_w_c.sign_res     = ua_w_c.sign;
              cvt_rnd_prep_w_c.t_s          = scale_exp;
              cvt_rnd_prep_w_c.sum[SIG_W-1:0] = {ua_w_c.mant, 3'b000};
              cvt_rnd_prep_w_c.sticky       = 1'b0;
            end
          end
        end else begin
          // Cross-format FP -> FP conversions (D<->S, H<->S/D, BF16<->S/D, FP80<->D/S/H/BF16)
          if (ua_w_c.is_nan) begin
            cvt_rnd_prep_w_c.special  = 1'b1;
            cvt_rnd_prep_w_c.sp_flags = {ua_w_c.is_snan, 4'b0000};
            cvt_rnd_prep_w_c.sp_bits  = fpuc_canon_nan_lo(dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16  = fpuc_canon_nan_hi16(dst_fmt3_c);
          end else if (ua_w_c.is_inf) begin
            cvt_rnd_prep_w_c.special = 1'b1;
            cvt_rnd_prep_w_c.sp_bits = fpuc_inf_lo(ua_w_c.sign, dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16 = fpuc_inf_hi16(ua_w_c.sign, dst_fmt3_c);
          end else if (ua_w_c.is_zero) begin
            cvt_rnd_prep_w_c.special = 1'b1;
            cvt_rnd_prep_w_c.sp_bits = fpuc_zero_lo(ua_w_c.sign, dst_fmt3_c);
            cvt_rnd_prep_w_c.sp_hi16 = fpuc_zero_hi16(ua_w_c.sign, dst_fmt3_c);
          end else begin
            cvt_rnd_prep_w_c.sign_res       = ua_w_c.sign;
            cvt_rnd_prep_w_c.t_s            = fp_sext_exp(ua_w_c.exp);
            cvt_rnd_prep_w_c.sum[SIG_W-1:0] = {ua_w_c.mant, 3'b000};
            cvt_rnd_prep_w_c.sticky         = 1'b0;
          end
        end
      end
    end else begin : g_cvt_rnd_deep_stub
      assign cvt_rnd_prep_w_c   = '0;
      assign cvt_needs_norm_w_c = 1'b0;
    end

  // ----------------------------------------------- Shared DIV/SQRT prep & step
  logic fast_div_eff_c;
  assign fast_div_eff_c = FAST_DIV_SQRT && fast_div_en_i;

  // Latency table:
  //   PIPE_FMA=0 (legacy): DIV=66, SQRT=58, all others=1.
  //   PIPE_FMA=1 (II=1 3-stage pipeline):
  //     All non-DIV/SQRT ops = uniform 3 cycles (p1 -> p2 -> res, II=1)
  //     DIV  = 30 cycles (fast Radix-4) or 66 cycles (legacy 1-step)
  //     SQRT = 31 cycles (fast Radix-4) or 59 cycles (legacy 1-step)
  //     FP80 DIV  = 35 (fast) / 68 (slow); FP80 SQRT = 36 (fast) / 69 (slow)
  //     INT  DIV  = 34 (fast) / 66 (slow)
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [7:0] FPU_LAT_PIPE3        = 8'd3;
  localparam logic [7:0] FPU_LAT_PIPE11       = 8'd11;
  localparam logic [7:0] FPU_LAT_DIV_R4       = 8'd30;
  localparam logic [7:0] FPU_LAT_DIV_R4D      = 8'd34;
  localparam logic [7:0] FPU_LAT_DIV_R2D      = 8'd70;
  localparam logic [7:0] FPU_LAT_SQRT_R4      = 8'd31;
  localparam logic [7:0] FPU_LAT_SQRT_R4D     = 8'd35;
  localparam logic [7:0] FPU_LAT_SQRT_R2D     = 8'd63;
  localparam logic [7:0] FPU_LAT_SQRT_P1      = 8'd59;
  localparam logic [7:0] FPU_LAT_FP80_DIV_R4  = 8'd35;
  localparam logic [7:0] FPU_LAT_FP80_DIV_R2  = 8'd68;
  localparam logic [7:0] FPU_LAT_FP80_SQRT_R4 = 8'd36;
  localparam logic [7:0] FPU_LAT_FP80_SQRT_R2 = 8'd69;
  localparam logic [7:0] FPU_LAT_INT_DIV_R4   = 8'd34;
  localparam logic [7:0] FPU_LAT_INT_DIV_R2   = 8'd66;
  /* verilator lint_on UNUSEDPARAM */

  logic                 ds_active_c;
  logic                 ds_is_sqrt_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                 ds_shift_q0_c;
  logic                 ds_shift_q0_w_c;
  fp_ds_prep_w_t        ds_prep_w_c;
  fp_ds_step_w_t        ds_step0_w_c;
  logic [DS_REM_W-1:0]  ds_rem_w_n_c;
  logic [DS_QUOT_W-1:0] ds_quot_w_n_c;
  logic [DS_AUX_W-1:0]  ds_aux_w_n_c;
  logic                 ds_tail_nz_n_c;
  fma_s2_w_t            ds_rnd_prep_w_c;
  /* verilator lint_on UNUSEDSIGNAL */

  assign ds_active_c     = (ds_state_r != DS_IDLE);
  assign ds_is_sqrt_c    = (ds_state_r == DS_SQRT);
  assign ds_shift_q0_c   = ds_is_sqrt_c || fast_div_eff_c || (iter_r < 7'd56);
  assign ds_shift_q0_w_c = ds_is_sqrt_c || (USE_FP80 && (ds_is_int_r || ds_is_fp80_r)) ||
                           fast_div_eff_c || (iter_r < 7'd56);

    if (!USE_PIPE_DEEP) begin : g_ds_std
      assign ds_prep_w_c  = (USE_FP80 && int_is_div_c)
                            ? fp_int_div_prep_w(req_int_borrow_op_i, req_iw_i, req_a_i, req_b_i)
                            : (op_is_sqrt_w_c ? fp_sqrt_prep_w(ua_w_c, dst_fmt3_c)
                                              : fp_div_prep_w(ua_w_c, ub_w_c, dst_fmt3_c));
      assign ds_step0_w_c = fp_ds_step_w(ds_is_sqrt_c, USE_FP80 && ds_is_int_r, ds_shift_q0_w_c,
                                         ds_rem_w_r, ds_quot_w_r, ds_aux_w_r);
      if (FAST_DIV_SQRT) begin : g_ds_r4
        logic          ds_step_2x_c;
        logic          ds_shift_q1_c;
        fp_ds_step_w_t ds_step1_w_c;
        assign ds_step_2x_c   = fast_div_eff_c &&
                                ((USE_FP80 && ds_is_int_r)  ? (iter_r < 7'd32) :
                                 (USE_FP80 && ds_is_fp80_r) ? (iter_r < 7'd33) :
                                                              (iter_r < 7'd28));
        assign ds_shift_q1_c  = ds_is_sqrt_c || (USE_FP80 && (ds_is_int_r || ds_is_fp80_r)) || fast_div_eff_c;
        assign ds_step1_w_c   = fp_ds_step_w(ds_is_sqrt_c, USE_FP80 && ds_is_int_r, ds_shift_q1_c,
                                             ds_step0_w_c.rem, ds_step0_w_c.quot, ds_step0_w_c.aux);
        assign ds_rem_w_n_c   = ds_step_2x_c ? ds_step1_w_c.rem  : ds_step0_w_c.rem;
        assign ds_quot_w_n_c  = ds_step_2x_c ? ds_step1_w_c.quot : ds_step0_w_c.quot;
        assign ds_aux_w_n_c   = ds_step_2x_c ? ds_step1_w_c.aux  : ds_step0_w_c.aux;
        assign ds_tail_nz_n_c = ds_tail_nz_r |
                                ((!ds_is_sqrt_c && !(USE_FP80 && ds_is_int_r) && !ds_shift_q0_w_c) ? ds_step0_w_c.ge : 1'b0) |
                                ((!ds_is_sqrt_c && !(USE_FP80 && ds_is_int_r) && ds_step_2x_c && !ds_shift_q1_c) ? ds_step1_w_c.ge : 1'b0);
      end else begin : g_ds_r2
        assign ds_rem_w_n_c   = ds_step0_w_c.rem;
        assign ds_quot_w_n_c  = ds_step0_w_c.quot;
        assign ds_aux_w_n_c   = ds_step0_w_c.aux;
        assign ds_tail_nz_n_c = ds_tail_nz_r |
                                ((!ds_is_sqrt_c && !(USE_FP80 && ds_is_int_r) && !ds_shift_q0_w_c) ? ds_step0_w_c.ge : 1'b0);
      end

      always_comb begin : ds_rnd_prep
        logic [56:0]                 q57;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [66:0]                 q67, quot67_v, sig67_v;
        logic [67:0]                 rem68_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [63:0]                 int_mag_v, int_val_v, int_res_v;
        logic                        int_neg_v;
        logic signed [EXP_EXT_W-1:0] dexp;
        logic                        rem_nz, div_st, sqrt_st;
        ds_rnd_prep_w_c          = '0;
        q57                      = 57'd0;
        q67                      = 67'd0;
        quot67_v                 = 67'd0;
        quot67_v[DS_QUOT_W-1:0]  = ds_quot_w_n_c;
        rem68_v                  = 68'd0;
        rem68_v[DS_REM_W-1:0]    = ds_rem_w_n_c;
        sig67_v                  = 67'd0;
        int_mag_v                = 64'd0;
        int_val_v                = 64'd0;
        int_res_v                = 64'd0;
        int_neg_v                = 1'b0;
        dexp                     = exp_ext_s_t'(0);
        div_st                   = 1'b0;
        sqrt_st                  = 1'b0;
        ds_rnd_prep_w_c.special  = ds_special_r;
        ds_rnd_prep_w_c.sp_bits  = ds_special_bits_r;
        ds_rnd_prep_w_c.sp_hi16  = ds_special_hi16_r;
        ds_rnd_prep_w_c.sp_cc    = ds_special_cc_r;
        ds_rnd_prep_w_c.sp_flags = ds_special_flags_r;
        rem_nz                   = (ds_rem_w_n_c != '0);

        if (USE_FP80 && ds_is_int_r) begin
          int_mag_v = ds_int_is_rem_r ? rem68_v[63:0] : quot67_v[63:0];
          int_neg_v = ds_int_is_rem_r ? ds_int_rneg_r : ds_sign_r;
          int_val_v = int_neg_v ? ((~int_mag_v) + 64'd1) : int_mag_v;
          int_res_v = ds_special_r
                      ? ds_special_bits_r
                      : (ds_int_w_r ? {{32{int_val_v[31]}}, int_val_v[31:0]} : int_val_v);
          ds_rnd_prep_w_c.special  = 1'b1;
          ds_rnd_prep_w_c.sp_bits  = MutIntBorrowBad ? (int_res_v ^ 64'd1) : int_res_v;
          ds_rnd_prep_w_c.sp_hi16  = 16'd0;
          ds_rnd_prep_w_c.sp_cc    = 4'd0;
          ds_rnd_prep_w_c.sp_flags = 5'd0;
        end else if (ds_is_sqrt_c) begin
          ds_rnd_prep_w_c.sign_res = 1'b0;
          ds_rnd_prep_w_c.t_s      = fp_sext_exp(ds_exp_w_r);
          if (USE_FP80 && ds_is_fp80_r) begin
            ds_rnd_prep_w_c.sum[SIG_W-1:0] = quot67_v[SIG_W-1:0];
            ds_rnd_prep_w_c.sticky         = MutSqrtDropRem ? 1'b0 : rem_nz;
          end else begin
            sqrt_st = quot67_v[0] | (MutSqrtDropRem ? 1'b0 : rem_nz);
            ds_rnd_prep_w_c.sum[SIG_W-1 -: 56] = quot67_v[56:1];
            ds_rnd_prep_w_c.sticky             = sqrt_st;
          end
        end else begin
          dexp = fp_sext_exp(ds_exp_w_r) + (ds_qlead_r ? exp_ext_s_t'(0) : -exp_ext_s_t'(1));
          ds_rnd_prep_w_c.sign_res = ds_sign_r;
          ds_rnd_prep_w_c.t_s      = dexp;
          if (USE_FP80 && ds_is_fp80_r) begin
            q67     = {ds_qlead_r, quot67_v[65:0]};
            div_st  = (ds_qlead_r ? q67[0] : 1'b0) | rem_nz;
            sig67_v = ds_qlead_r ? {q67[66:1], 1'b0} : {q67[65:0], 1'b0};
            ds_rnd_prep_w_c.sum[SIG_W-1:0] = sig67_v[SIG_W-1:0];
            ds_rnd_prep_w_c.sticky         = MutDivDropSticky ? 1'b0 : div_st;
          end else begin
            q57    = {ds_qlead_r, quot67_v[55:0]};
            div_st = (ds_qlead_r ? q57[0] : 1'b0) | ds_tail_nz_n_c | rem_nz;
            ds_rnd_prep_w_c.sum[SIG_W-1 -: 56] = ds_qlead_r ? q57[56:1] : q57[55:0];
            ds_rnd_prep_w_c.sticky             = MutDivDropSticky ? 1'b0 : div_st;
          end
        end
      end
    end else begin : g_ds_deep_stub
      assign ds_prep_w_c     = '0;
      assign ds_step0_w_c    = '0;
      assign ds_rem_w_n_c    = '0;
      assign ds_quot_w_n_c   = '0;
      assign ds_aux_w_n_c    = '0;
      assign ds_tail_nz_n_c  = 1'b0;
      assign ds_rnd_prep_w_c = '0;
    end

  // ----------------------------------------- SINGLE SHARED ROUNDER STAGE!
  // Deep-pipeline result mux bindings (driven by g_pipe_deep; tied '0 when !USE_PIPE_DEEP)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [2:0]                rnd_in_fc3_c;
  logic [2:0]                rnd_in_rm_c;
  logic                      rnd_in_special_c;
  logic [63:0]               rnd_in_sp_bits_c;
  logic [15:0]               rnd_in_sp_hi16_c;
  logic [3:0]                rnd_in_sp_cc_c;
  logic [4:0]                rnd_in_sp_flags_c;
  logic                      rnd_in_exact_zero_c;
  logic                      rnd_in_nx_ovr_c;
  logic                      rnd_in_nx_val_c;
  logic                      rnd_in_cc_en_c;
  logic                      rnd_in_c1_ovr_c;
  logic                      rnd_in_c1_val_c;
  fp_round_w_t               rnd_deep_out_w_c;

  // Parameterized 5-format rounder wires
  fma_s2_w_t                 s3_in_w_c;
  logic                      s3_is_fma_w_c;
  logic [2:0]                s3_fc3_w_c;
  logic [1:0]                s3_pc_w_c;
  logic [2:0]                s3_rm_w_c;
  logic                      s3_fp80_cc_en_w_c;
  fma_norm_w_t               s3_norm_w_c;
  logic [SIG_W-1:0]          rnd_sig_w_c;
  logic                      rnd_sticky_w_c;
  logic signed [EXP_W-1:0]   rnd_exp_w_c;
  fp_round_w_t               rnd_out_w_c;
  fp_result_w_t              s3_res_w_c;
  /* verilator lint_on UNUSEDSIGNAL */

    if (!USE_PIPE_DEEP) begin : g_s3_std
      assign rnd_in_fc3_c        = 3'd0;
      assign rnd_in_rm_c         = 3'd0;
      assign rnd_in_special_c    = 1'b0;
      assign rnd_in_sp_bits_c    = 64'd0;
      assign rnd_in_sp_hi16_c    = 16'd0;
      assign rnd_in_sp_cc_c      = 4'd0;
      assign rnd_in_sp_flags_c   = 5'd0;
      assign rnd_in_exact_zero_c = 1'b0;
      assign rnd_in_nx_ovr_c     = 1'b0;
      assign rnd_in_nx_val_c     = 1'b0;
      assign rnd_in_cc_en_c      = 1'b0;
      assign rnd_in_c1_ovr_c     = 1'b0;
      assign rnd_in_c1_val_c     = 1'b0;
      assign rnd_deep_out_w_c    = '0;

      assign s3_norm_w_c    = fp_fma_stage3_norm_w(s3_in_w_c);
      assign rnd_sig_w_c    = s3_is_fma_w_c ? s3_norm_w_c.sig    : s3_in_w_c.sum[SIG_W-1:0];
      assign rnd_sticky_w_c = s3_is_fma_w_c ? s3_norm_w_c.sticky : s3_in_w_c.sticky;
      assign rnd_exp_w_c    = s3_is_fma_w_c ? s3_norm_w_c.exp    : s3_in_w_c.t_s[EXP_W-1:0];
      assign rnd_out_w_c    = fpuc_round_pack_w(
          s3_in_w_c.sign_res, rnd_exp_w_c, rnd_sig_w_c, rnd_sticky_w_c,
          s3_fc3_w_c, s3_pc_w_c, s3_rm_w_c
      );

      always_comb begin : s3_result_mux_w
        logic zsign_v, c1_eff_v;
        s3_res_w_c = '0;
        zsign_v    = (s3_rm_w_c == mosaic_pkg::FP_RM_RDN);
        c1_eff_v   = s3_in_w_c.c1_ovr ? s3_in_w_c.c1_val : rnd_out_w_c.c1;
        if (s3_in_w_c.special) begin
          s3_res_w_c.bits = s3_in_w_c.sp_bits;
          s3_res_w_c.hi16 = s3_in_w_c.sp_hi16;
          s3_res_w_c.cc   = s3_in_w_c.sp_cc;
          s3_res_w_c.nv   = s3_in_w_c.sp_flags[4];
          s3_res_w_c.dz   = s3_in_w_c.sp_flags[3];
          s3_res_w_c.of   = s3_in_w_c.sp_flags[2];
          s3_res_w_c.uf   = s3_in_w_c.sp_flags[1];
          s3_res_w_c.nx   = s3_in_w_c.sp_flags[0];
        end else if (s3_is_fma_w_c && s3_in_w_c.exact_zero) begin
          s3_res_w_c.bits = fpuc_zero_lo(zsign_v, s3_fc3_w_c);
          s3_res_w_c.hi16 = fpuc_zero_hi16(zsign_v, s3_fc3_w_c);
          s3_res_w_c.cc   = 4'd0;
        end else begin
          s3_res_w_c.bits = rnd_out_w_c.bits;
          s3_res_w_c.hi16 = rnd_out_w_c.hi16;
          s3_res_w_c.of   = rnd_out_w_c.of;
          s3_res_w_c.uf   = rnd_out_w_c.uf;
          s3_res_w_c.nx   = s3_in_w_c.nx_ovr ? s3_in_w_c.nx_val : rnd_out_w_c.nx;
          s3_res_w_c.cc   = (USE_FP80 && s3_fp80_cc_en_w_c) ? {2'b00, c1_eff_v, 1'b0} : 4'd0;
        end
      end
    end else begin : g_s3_deep_bind
      assign s3_norm_w_c    = '0;
      assign rnd_sig_w_c    = '0;
      assign rnd_sticky_w_c = 1'b0;
      assign rnd_exp_w_c    = '0;
      assign rnd_out_w_c    = '0;

      always_comb begin : s3_result_mux_deep
        logic zsign_v, c1_eff_v;
        s3_res_w_c = '0;
        zsign_v    = (rnd_in_rm_c == mosaic_pkg::FP_RM_RDN);
        c1_eff_v   = rnd_in_c1_ovr_c ? rnd_in_c1_val_c : rnd_deep_out_w_c.c1;
        if (rnd_in_special_c) begin
          s3_res_w_c.bits = rnd_in_sp_bits_c;
          s3_res_w_c.hi16 = USE_FP80 ? rnd_in_sp_hi16_c : 16'd0;
          s3_res_w_c.cc   = USE_FP80 ? rnd_in_sp_cc_c   : 4'd0;
          s3_res_w_c.nv   = rnd_in_sp_flags_c[4];
          s3_res_w_c.dz   = rnd_in_sp_flags_c[3];
          s3_res_w_c.of   = rnd_in_sp_flags_c[2];
          s3_res_w_c.uf   = rnd_in_sp_flags_c[1];
          s3_res_w_c.nx   = rnd_in_sp_flags_c[0];
        end else if (rnd_in_exact_zero_c) begin
          s3_res_w_c.bits = fpuc_zero_lo(zsign_v, rnd_in_fc3_c);
          s3_res_w_c.hi16 = fpuc_zero_hi16(zsign_v, rnd_in_fc3_c);
          s3_res_w_c.cc   = 4'd0;
        end else begin
          s3_res_w_c.bits = rnd_deep_out_w_c.bits;
          s3_res_w_c.hi16 = USE_FP80 ? rnd_deep_out_w_c.hi16 : 16'd0;
          s3_res_w_c.of   = rnd_deep_out_w_c.of;
          s3_res_w_c.uf   = rnd_deep_out_w_c.uf;
          s3_res_w_c.nx   = rnd_in_nx_ovr_c ? rnd_in_nx_val_c : rnd_deep_out_w_c.nx;
          s3_res_w_c.cc   = (USE_FP80 && rnd_in_cc_en_c) ? {2'b00, c1_eff_v, 1'b0} : 4'd0;
        end
      end
    end

  // ----------------------------------------------- Non-FMA/non-rounding ops
  /* verilator lint_off UNUSEDSIGNAL */
  fp_result_t   cmp_minmax_res_c, class_res_c, sgnj_res_c, mv_res_c, fli_res_c;
  fp_result_t   rod_res_c, rec7_res_c, rsqrt7_res_c, fast_res_c;
  fp_result_w_t fast_res_w_c;
  /* verilator lint_on UNUSEDSIGNAL */

    if (!USE_PIPE_DEEP) begin : g_fast_std
      fp_result_w_t cmp_minmax_w_c, class_w_c, sgnj_w_c, mv_w_c;
      fp_result_t   fli_53_c, rod_53_c, rec7_53_c, rsqrt7_53_c;
      fp_unpack_t   ua_53_c;

      assign cmp_minmax_res_c = '0;
      assign class_res_c      = '0;
      assign sgnj_res_c       = '0;
      assign mv_res_c         = '0;
      assign fli_res_c        = '0;
      assign rod_res_c        = '0;
      assign rec7_res_c       = '0;
      assign rsqrt7_res_c     = '0;
      assign fast_res_c       = '0;

      assign ua_53_c        = fp_unpack_w_to_53(ua_w_c);
      assign cmp_minmax_w_c = fp_cmp_minmax_w(ua_w_c, ub_w_c, req_a_i, req_a_hi16_i,
                                              req_b_i, req_b_hi16_i, dst_fmt3_c, req_op_i,
                                              req_fmt_ext_en_i);
      assign class_w_c      = fp_classify_w(ua_w_c, op_fmt3_c);
      assign sgnj_w_c       = fp_sgnj_w(req_a_i, req_a_hi16_i, req_b_i, req_b_hi16_i,
                                        dst_fmt3_c, req_op_i);
      assign mv_w_c         = SLIM_VPU_FP64 ? '0
                                            : fp_move_w(req_a_i, req_a_hi16_i, op_fmt3_c,
                                                        (req_op_i == mosaic_pkg::FP_MV_X) ||
                                                        (req_op_i == mosaic_pkg::FP_MV_X_H));
      assign fli_53_c       = SLIM_VPU_FP64 ? '0 : fp_fli_u(req_a_i[4:0], dst_fmt_c);
      assign rod_53_c       = fp_cvt_f_f_rod(ua_53_c, 1'b1);
      assign rec7_53_c      = fp_rec7(ua_53_c, req_fmt_i, req_rm_i);
      assign rsqrt7_53_c    = fp_rsqrt7(ua_53_c, req_fmt_i);

      always_comb begin : fast_op_mux_w
        fast_res_w_c = '0;
        if (!PIPE_FMA && (op_uses_fma_w_c || op_uses_rnd_pipe_w_c)) begin
          fast_res_w_c = s3_res_w_c;
        end else begin
          unique case (req_op_i)
            mosaic_pkg::FP_SGNJ, mosaic_pkg::FP_SGNJN, mosaic_pkg::FP_SGNJX:
              fast_res_w_c = sgnj_w_c;
            mosaic_pkg::FP_MIN, mosaic_pkg::FP_MAX, mosaic_pkg::FP_MINM, mosaic_pkg::FP_MAXM,
            mosaic_pkg::FP_CMP_EQ, mosaic_pkg::FP_CMP_LT, mosaic_pkg::FP_CMP_LE,
            mosaic_pkg::FP_CMP_LEQ, mosaic_pkg::FP_CMP_LTQ:
              fast_res_w_c = cmp_minmax_w_c;
            mosaic_pkg::FP_CLASS:
              fast_res_w_c = class_w_c;
            mosaic_pkg::FP_MV_X, mosaic_pkg::FP_MV_W,
            mosaic_pkg::FP_MV_X_H, mosaic_pkg::FP_MV_H_X:
              fast_res_w_c = mv_w_c;
            mosaic_pkg::FP_CVT_FI, mosaic_pkg::FP_CVTMOD:
              fast_res_w_c = fi_shared_w_c.cvt_res;
            mosaic_pkg::FP_FLI: begin
              fast_res_w_c.bits = fli_53_c.bits;
              fast_res_w_c.nv   = fli_53_c.nv;
              fast_res_w_c.dz   = fli_53_c.dz;
              fast_res_w_c.of   = fli_53_c.of;
              fast_res_w_c.uf   = fli_53_c.uf;
              fast_res_w_c.nx   = fli_53_c.nx;
            end
            mosaic_pkg::FP_CVT_F_F_ROD: begin
              fast_res_w_c.bits = rod_53_c.bits;
              fast_res_w_c.nv   = rod_53_c.nv;
              fast_res_w_c.dz   = rod_53_c.dz;
              fast_res_w_c.of   = rod_53_c.of;
              fast_res_w_c.uf   = rod_53_c.uf;
              fast_res_w_c.nx   = rod_53_c.nx;
            end
            mosaic_pkg::FP_REC7: begin
              fast_res_w_c.bits = rec7_53_c.bits;
              fast_res_w_c.nv   = rec7_53_c.nv;
              fast_res_w_c.dz   = rec7_53_c.dz;
              fast_res_w_c.of   = rec7_53_c.of;
              fast_res_w_c.uf   = rec7_53_c.uf;
              fast_res_w_c.nx   = rec7_53_c.nx;
            end
            mosaic_pkg::FP_RSQRT7: begin
              fast_res_w_c.bits = rsqrt7_53_c.bits;
              fast_res_w_c.nv   = rsqrt7_53_c.nv;
              fast_res_w_c.dz   = rsqrt7_53_c.dz;
              fast_res_w_c.of   = rsqrt7_53_c.of;
              fast_res_w_c.uf   = rsqrt7_53_c.uf;
              fast_res_w_c.nx   = rsqrt7_53_c.nx;
            end
            default: begin
              fast_res_w_c.bits = fpuc_canon_nan_lo(dst_fmt3_c);
              fast_res_w_c.hi16 = fpuc_canon_nan_hi16(dst_fmt3_c);
              fast_res_w_c.nv   = 1'b1;
            end
          endcase
        end
      end
    end else begin : g_fast_deep
      fp_result_w_t class_w_c, sgnj_w_c, mv_w_c;
      fp_result_t   fli_53_c;

      assign cmp_minmax_res_c = '0;
      assign class_res_c      = '0;
      assign sgnj_res_c       = '0;
      assign mv_res_c         = '0;
      assign fli_res_c        = '0;
      assign rod_res_c        = '0;
      assign rec7_res_c       = '0;
      assign rsqrt7_res_c     = '0;
      assign fast_res_c       = '0;

      assign class_w_c = fp_classify_w(s1_ua_w_c, s1_op_fmt3_c);
      assign sgnj_w_c  = fp_sgnj_w(s1_a_c, s1_a_hi16_c, s1_b_c, s1_b_hi16_c,
                                   s1_dst_fmt3_c, s1_op_c);
      assign mv_w_c    = SLIM_VPU_FP64 ? '0
                                       : fp_move_w(s1_a_c, s1_a_hi16_c, s1_op_fmt3_c,
                                                   (s1_op_c == mosaic_pkg::FP_MV_X) ||
                                                   (s1_op_c == mosaic_pkg::FP_MV_X_H));
      assign fli_53_c  = SLIM_VPU_FP64 ? '0 : fp_fli_u(s1_a_c[4:0], s1_dst_fmt3_c[1:0]);

      always_comb begin : fast_op_mux
        fast_res_w_c = '0;
        unique case (s1_op_c)
          mosaic_pkg::FP_SGNJ, mosaic_pkg::FP_SGNJN, mosaic_pkg::FP_SGNJX:
            fast_res_w_c = sgnj_w_c;
          mosaic_pkg::FP_CLASS:
            fast_res_w_c = class_w_c;
          mosaic_pkg::FP_MV_X, mosaic_pkg::FP_MV_W,
          mosaic_pkg::FP_MV_X_H, mosaic_pkg::FP_MV_H_X:
            fast_res_w_c = mv_w_c;
          mosaic_pkg::FP_FLI: begin
            fast_res_w_c.bits = fli_53_c.bits;
            fast_res_w_c.nv   = fli_53_c.nv;
            fast_res_w_c.dz   = fli_53_c.dz;
            fast_res_w_c.of   = fli_53_c.of;
            fast_res_w_c.uf   = fli_53_c.uf;
            fast_res_w_c.nx   = fli_53_c.nx;
          end
          default: begin
            fast_res_w_c.bits = fpuc_canon_nan_lo(s1_dst_fmt3_c);
            fast_res_w_c.hi16 = fpuc_canon_nan_hi16(s1_dst_fmt3_c);
            fast_res_w_c.nv   = 1'b1;
          end
        endcase
      end
    end

  // Terminal iteration counts for DIV and SQRT:
  logic [6:0] div_last_iter_c, sqrt_last_iter_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [6:0] div_last_iter_w_c, sqrt_last_iter_w_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign div_last_iter_c    = fast_div_eff_c ? 7'd27
                                             : (PIPE_FMA ? 7'd63 : 7'(FPU_DIV_STEPS - 1));
  assign sqrt_last_iter_c   = fast_div_eff_c ? 7'd28
                                             : 7'(FPU_SQRT_BITS - 1);
  assign div_last_iter_w_c  = (USE_FP80 && ds_is_int_r)  ? (fast_div_eff_c ? 7'd31 : 7'd63) :
                              (USE_FP80 && ds_is_fp80_r) ? (fast_div_eff_c ? 7'd32 : 7'd65) :
                                                           div_last_iter_c;
  assign sqrt_last_iter_w_c = (USE_FP80 && ds_is_fp80_r) ? (fast_div_eff_c ? 7'd33 : 7'd66) :
                                                           sqrt_last_iter_c;

  /* verilator lint_off UNUSEDSIGNAL */
  logic div_done_c, sqrt_done_c;
  logic div_done_w_c, sqrt_done_w_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign div_done_c    = (ds_state_r == DS_DIV)  && (iter_r == div_last_iter_c);
  assign sqrt_done_c   = (ds_state_r == DS_SQRT) && (iter_r == sqrt_last_iter_c);
  assign div_done_w_c  = (ds_state_r == DS_DIV)  && (iter_r == div_last_iter_w_c);
  assign sqrt_done_w_c = (ds_state_r == DS_SQRT) && (iter_r == sqrt_last_iter_w_c);

  logic flush_cancel, res_pflush_c, ds_pflush_c, accept_fire_c;
  assign flush_cancel  = flush_i;
  assign res_pflush_c  = res_valid_r && fpu_rob_younger(res_rob_r);
  assign ds_pflush_c   = ds_active_c && fpu_rob_younger(ds_rob_r);
  assign res_valid_o   = res_valid_r && !flush_cancel && !res_pflush_c;
  assign accept_fire_c = req_valid_i && req_ready_o;

  assign res_data_o       = res_data_r;
  assign res_data_hi16_o  = res_hi16_out_c;
  assign res_fp80_cc_o    = res_cc_out_c;
  assign res_fflags_o     = res_flags_r;
  assign res_rob_index_o  = res_rob_r;
  assign res_rob_gen_o    = res_gen_r;
  assign res_uop_index_o  = res_uop_r;
  assign o_latency_o      = o_busy ? lat_r : 8'd0;
  assign o_iter           = iter_r;
  assign o_accepted_ctr   = accepted_r;
  assign o_completed_ctr  = completed_r;
  assign o_cancelled_ctr  = cancelled_r;
  assign o_killed_res_ctr = killed_r;


      if (PIPE_FMA) begin : g_pipe3
      // Elastic 3-stage II=1 pipeline registers (single shared datapath for
      // FP80/FP64/FP32/FP16/BF16 AND idle integer 64x64 MUL/DIV borrow!):
      //   Control (reset): p1_valid_r, p1_is_fma_r, p2_valid_r, p2_is_fma_r
      //   Payload (unreset): p1_s1_w_r, p2_s2_w_r, stage metadata (fmt3/pc/rm/id)
      localparam int unsigned CVT_PACK_W = USE_FP80 ? SIG_W : 64;

      logic                       p1_valid_r, p1_is_fma_r;
      logic                       p2_valid_r, p2_is_fma_r;
      fma_s1_w_t                  p1_s1_w_r;
      fma_s2_w_t                  p2_s2_w_r;
      logic [2:0]                 p1_fmt3_r, p2_fmt3_r;
      logic [1:0]                 p1_pc_r,   p2_pc_r;
      logic                       p1_cc_en_r, p2_cc_en_r;
      logic [2:0]                 p1_rm_r,   p2_rm_r;
      logic [FPU_ROB_INDEX_W-1:0] p1_rob_r,  p2_rob_r;
      logic [FPU_ROB_GEN_W-1:0]   p1_gen_r,  p2_gen_r;
      logic [FPU_UOP_INDEX_W-1:0] p1_uop_r,  p2_uop_r;
      logic [15:0]                res_hi16_r;
      logic [3:0]                 res_cc_r;

      logic p1_pflush_c, p2_pflush_c;
      logic p1_live_c, p2_live_c, res_live_c, ds_live_c;
      logic res_can_accept_c, p2_can_accept_c, p1_can_accept_c;
      logic accept_pipe_c, accept_ds_c;
      logic p1_to_p2_c, ds_to_p2_c, p2_to_res_c;

      assign p1_pflush_c = p1_valid_r && fpu_rob_younger(p1_rob_r);
      assign p2_pflush_c = p2_valid_r && fpu_rob_younger(p2_rob_r);

      assign res_live_c = res_valid_r && !res_pflush_c;
      assign p2_live_c  = p2_valid_r  && !p2_pflush_c;
      assign p1_live_c  = p1_valid_r  && !p1_pflush_c;
      assign ds_live_c  = ds_active_c && !ds_pflush_c;

      assign res_can_accept_c = !res_live_c || res_ready_i;
      assign p2_can_accept_c  = !p2_live_c  || res_can_accept_c;
      assign p1_can_accept_c  = !p1_live_c  || p2_can_accept_c;

      assign req_ready_o = !ds_active_c && p1_can_accept_c && !flush_cancel && !pflush_valid_i;
      assign o_busy      = p1_valid_r || p2_valid_r || res_valid_r || ds_active_c;

      assign accept_pipe_c = accept_fire_c && !op_is_div_w_c && !op_is_sqrt_w_c;
      assign accept_ds_c   = accept_fire_c && (op_is_div_w_c || op_is_sqrt_w_c);
      assign p1_to_p2_c    = p1_live_c && p2_can_accept_c;
      assign ds_to_p2_c    = ds_live_c && (div_done_w_c || sqrt_done_w_c) && !p1_live_c && p2_can_accept_c;
      assign p2_to_res_c   = p2_live_c && res_can_accept_c;

      // Stage 2 & Stage 3 datapath bindings (strictly register-bounded!).
      assign fma_s2_w_in_c     = p1_s1_w_r;
      assign s3_in_w_c         = p2_s2_w_r;
      assign s3_is_fma_w_c     = p2_is_fma_r;
      assign s3_fc3_w_c        = p2_fmt3_r;
      assign s3_pc_w_c         = p2_pc_r;
      assign s3_rm_w_c         = p2_rm_r;
      assign s3_fp80_cc_en_w_c = p2_cc_en_r;
      assign res_hi16_out_c    = USE_FP80 ? res_hi16_r : 16'd0;
      assign res_cc_out_c      = USE_FP80 ? res_cc_r   : 4'd0;

      // Pack CVT/FROUND/FRNDINT/FSCALE or fast-op payload into `fma_s1_w_t` (zero extra FFs!).
      fma_s1_w_t p1_s1_w_load_c;
      always_comb begin : p1_payload_mux
        if (op_uses_fma_w_c) begin
          p1_s1_w_load_c = fma_s1_w_comb;
        end else if (op_uses_rnd_pipe_w_c) begin
          p1_s1_w_load_c                    = '0;
          p1_s1_w_load_c.special            = cvt_rnd_prep_w_c.special;
          p1_s1_w_load_c.sp_bits            = cvt_rnd_prep_w_c.sp_bits;
          p1_s1_w_load_c.sp_hi16            = cvt_rnd_prep_w_c.sp_hi16;
          p1_s1_w_load_c.sp_cc              = cvt_rnd_prep_w_c.sp_cc;
          p1_s1_w_load_c.sp_flags           = cvt_rnd_prep_w_c.sp_flags;
          p1_s1_w_load_c.p_sign             = cvt_rnd_prep_w_c.sign_res;
          p1_s1_w_load_c.e_p_base           = cvt_rnd_prep_w_c.t_s;
          p1_s1_w_load_c.pa[CVT_PACK_W-1:0] = cvt_rnd_prep_w_c.sum[CVT_PACK_W-1:0];
          p1_s1_w_load_c.pa[CVT_PACK_W]     = cvt_rnd_prep_w_c.sticky;
          p1_s1_w_load_c.pa[CVT_PACK_W + 1] = cvt_rnd_prep_w_c.nx_ovr;
          p1_s1_w_load_c.pa[CVT_PACK_W + 2] = cvt_rnd_prep_w_c.nx_val;
          p1_s1_w_load_c.pa[CVT_PACK_W + 3] = cvt_needs_norm_w_c;
          p1_s1_w_load_c.pa[CVT_PACK_W + 4] = cvt_rnd_prep_w_c.c1_ovr;
          p1_s1_w_load_c.pa[CVT_PACK_W + 5] = cvt_rnd_prep_w_c.c1_val;
        end else begin
          p1_s1_w_load_c          = '0;
          p1_s1_w_load_c.special  = 1'b1;
          p1_s1_w_load_c.sp_bits  = fast_res_w_c.bits;
          p1_s1_w_load_c.sp_hi16  = fast_res_w_c.hi16;
          p1_s1_w_load_c.sp_cc    = fast_res_w_c.cc;
          p1_s1_w_load_c.sp_flags = {fast_res_w_c.nv, fast_res_w_c.dz, fast_res_w_c.of,
                                     fast_res_w_c.uf, fast_res_w_c.nx};
        end
      end

      // Unpack non-FMA payload from `p1_s1_w_r` directly into `p2_s2_w_r` (bypasses FMA S2).
      fma_s2_w_t p2_rnd_unpack_c;
      always_comb begin : p2_unpack_mux
        p2_rnd_unpack_c                     = '0;
        p2_rnd_unpack_c.special             = p1_s1_w_r.special;
        p2_rnd_unpack_c.sp_bits             = p1_s1_w_r.sp_bits;
        p2_rnd_unpack_c.sp_hi16             = p1_s1_w_r.sp_hi16;
        p2_rnd_unpack_c.sp_cc               = p1_s1_w_r.sp_cc;
        p2_rnd_unpack_c.sp_flags            = p1_s1_w_r.sp_flags;
        p2_rnd_unpack_c.sign_res            = p1_s1_w_r.p_sign;
        p2_rnd_unpack_c.t_s                 = p1_s1_w_r.e_p_base;
        p2_rnd_unpack_c.sum[CVT_PACK_W-1:0] = p1_s1_w_r.pa[CVT_PACK_W-1:0];
        p2_rnd_unpack_c.sticky              = p1_s1_w_r.pa[CVT_PACK_W];
        p2_rnd_unpack_c.nx_ovr              = p1_s1_w_r.pa[CVT_PACK_W + 1];
        p2_rnd_unpack_c.nx_val              = p1_s1_w_r.pa[CVT_PACK_W + 2];
        p2_rnd_unpack_c.c1_ovr              = p1_s1_w_r.pa[CVT_PACK_W + 4];
        p2_rnd_unpack_c.c1_val              = p1_s1_w_r.pa[CVT_PACK_W + 5];
      end

      // Control / valid / counter registers (cleanly reset).
      always_ff @(posedge clk_i) begin : pipe_ctrl
        if (rst_i) begin
          p1_valid_r   <= 1'b0;
          p1_is_fma_r  <= 1'b0;
          p2_valid_r   <= 1'b0;
          p2_is_fma_r  <= 1'b0;
          res_valid_r  <= 1'b0;
          ds_state_r   <= DS_IDLE;
          lat_r        <= 8'd0;
          iter_r       <= 7'd0;
          ds_special_r <= 1'b0;
          accepted_r   <= 32'd0;
          completed_r  <= 32'd0;
          cancelled_r  <= 32'd0;
          killed_r     <= 32'd0;
        end else if (flush_cancel) begin
          cancelled_r  <= cancelled_r + {31'd0, p1_valid_r} + {31'd0, p2_valid_r} +
                                        {31'd0, res_valid_r} + {31'd0, ds_active_c};
          if (res_valid_r) killed_r <= killed_r + 32'd1;
          p1_valid_r   <= 1'b0;
          p1_is_fma_r  <= 1'b0;
          p2_valid_r   <= 1'b0;
          p2_is_fma_r  <= 1'b0;
          res_valid_r  <= 1'b0;
          ds_state_r   <= DS_IDLE;
          iter_r       <= 7'd0;
          ds_special_r <= 1'b0;
        end else begin
          // Partial flush accounting
          if (p1_pflush_c || p2_pflush_c || res_pflush_c || ds_pflush_c) begin
            cancelled_r <= cancelled_r + {31'd0, p1_pflush_c} + {31'd0, p2_pflush_c} +
                                         {31'd0, res_pflush_c} + {31'd0, ds_pflush_c};
            if (res_pflush_c) killed_r <= killed_r + 32'd1;
          end

          // Completion accounting
          if (res_live_c && res_ready_i) begin
            completed_r <= completed_r + 32'd1;
          end

          // Admission accounting & declared latency
          if (accept_fire_c) begin
            accepted_r <= accepted_r + 32'd1;
            if (int_is_div_c) begin
              lat_r <= fast_div_eff_c ? FPU_LAT_INT_DIV_R4 : FPU_LAT_INT_DIV_R2;
            end else if (op_is_div_w_c) begin
              lat_r <= fp80_en_eff_c
                       ? (fast_div_eff_c ? FPU_LAT_FP80_DIV_R4 : FPU_LAT_FP80_DIV_R2)
                       : (fast_div_eff_c ? FPU_LAT_DIV_R4      : FPU_LAT_DIV);
            end else if (op_is_sqrt_w_c) begin
              lat_r <= fp80_en_eff_c
                       ? (fast_div_eff_c ? FPU_LAT_FP80_SQRT_R4 : FPU_LAT_FP80_SQRT_R2)
                       : (fast_div_eff_c ? FPU_LAT_SQRT_R4      : FPU_LAT_SQRT_P1);
            end else begin
              lat_r <= FPU_LAT_PIPE3;
            end
          end

          // Stage 3 -> res valid
          if (p2_to_res_c) begin
            res_valid_r <= 1'b1;
          end else if (res_can_accept_c) begin
            res_valid_r <= 1'b0;
          end

          // Stage 2 valid
          if (p1_to_p2_c) begin
            p2_valid_r  <= 1'b1;
            p2_is_fma_r <= p1_is_fma_r ? !p1_s1_w_r.is_int_mul : p1_s1_w_r.pa[CVT_PACK_W + 3];
          end else if (ds_to_p2_c) begin
            p2_valid_r  <= 1'b1;
            p2_is_fma_r <= 1'b0;
          end else if (p2_can_accept_c) begin
            p2_valid_r  <= 1'b0;
          end

          // Stage 1 valid
          if (accept_pipe_c) begin
            p1_valid_r  <= 1'b1;
            p1_is_fma_r <= op_uses_fma_w_c;
          end else if (p1_can_accept_c) begin
            p1_valid_r  <= 1'b0;
          end

          // Shared DIV/SQRT FSM
          if (accept_ds_c) begin
            ds_state_r   <= op_is_div_w_c ? DS_DIV : DS_SQRT;
            iter_r       <= 7'd0;
            ds_special_r <= ds_prep_w_c.special;
          end else if (ds_pflush_c || ds_to_p2_c) begin
            ds_state_r   <= DS_IDLE;
            iter_r       <= 7'd0;
            ds_special_r <= 1'b0;
          end else if (ds_live_c && !(div_done_w_c || sqrt_done_w_c)) begin
            iter_r <= iter_r + 7'd1;
          end
        end
      end

      // Bulk datapath / pipeline payload registers (no reset, written before read).
      always_ff @(posedge clk_i) begin : pipe_dp_payload
        if (accept_pipe_c) begin
          p1_s1_w_r  <= p1_s1_w_load_c;
          p1_fmt3_r  <= dst_fmt3_c;
          p1_pc_r    <= fp80_pc_eff_c;
          p1_cc_en_r <= fp80_cc_en_c;
          p1_rm_r    <= req_rm_i;
          p1_rob_r   <= req_rob_index_i;
          p1_gen_r   <= req_rob_gen_i;
          p1_uop_r   <= req_uop_index_i;
        end

        if (p1_to_p2_c) begin
          p2_s2_w_r  <= p1_is_fma_r ? fma_s2_w_comb : p2_rnd_unpack_c;
          p2_fmt3_r  <= p1_fmt3_r;
          p2_pc_r    <= p1_pc_r;
          p2_cc_en_r <= p1_cc_en_r;
          p2_rm_r    <= p1_rm_r;
          p2_rob_r   <= p1_rob_r;
          p2_gen_r   <= p1_gen_r;
          p2_uop_r   <= p1_uop_r;
        end else if (ds_to_p2_c) begin
          p2_s2_w_r  <= ds_rnd_prep_w_c;
          p2_fmt3_r  <= ds_fmt3_r;
          p2_pc_r    <= ds_pc_r;
          p2_cc_en_r <= ds_fp80_cc_en_r;
          p2_rm_r    <= ds_rm_r;
          p2_rob_r   <= ds_rob_r;
          p2_gen_r   <= ds_gen_r;
          p2_uop_r   <= ds_uop_r;
        end

        if (p2_to_res_c) begin
          res_data_r  <= s3_res_w_c.bits;
          res_hi16_r  <= s3_res_w_c.hi16;
          res_cc_r    <= s3_res_w_c.cc;
          res_flags_r <= {s3_res_w_c.nv, s3_res_w_c.dz, s3_res_w_c.of,
                          s3_res_w_c.uf, s3_res_w_c.nx};
          res_rob_r   <= p2_rob_r;
          res_gen_r   <= p2_gen_r;
          res_uop_r   <= p2_uop_r;
        end

        if (accept_ds_c) begin
          ds_fmt3_r          <= dst_fmt3_c;
          ds_pc_r            <= fp80_pc_eff_c;
          ds_is_fp80_r       <= fp80_en_eff_c;
          ds_fp80_cc_en_r    <= fp80_cc_en_c;
          ds_is_int_r        <= int_is_div_c;
          ds_int_is_rem_r    <= (req_int_borrow_op_i == mosaic_pkg::MD_REM) ||
                                (req_int_borrow_op_i == mosaic_pkg::MD_REMU);
          ds_int_w_r         <= req_iw_i;
          ds_int_rneg_r      <= ds_prep_w_c.r_neg;
          ds_rm_r            <= req_rm_i;
          ds_rob_r           <= req_rob_index_i;
          ds_gen_r           <= req_rob_gen_i;
          ds_uop_r           <= req_uop_index_i;
          ds_sign_r          <= ds_prep_w_c.sign;
          ds_qlead_r         <= ds_prep_w_c.qlead;
          ds_tail_nz_r       <= 1'b0;
          ds_rem_w_r         <= ds_prep_w_c.rem_init;
          ds_quot_w_r        <= ds_prep_w_c.quot_init;
          ds_aux_w_r         <= ds_prep_w_c.aux_init;
          ds_exp_w_r         <= ds_prep_w_c.exp_init;
          ds_special_bits_r  <= ds_prep_w_c.result.bits;
          ds_special_hi16_r  <= ds_prep_w_c.result.hi16;
          ds_special_cc_r    <= ds_prep_w_c.result.cc;
          ds_special_flags_r <= {ds_prep_w_c.result.nv, ds_prep_w_c.result.dz,
                                 ds_prep_w_c.result.of, ds_prep_w_c.result.uf,
                                 ds_prep_w_c.result.nx};
        end else if (ds_live_c && !(div_done_w_c || sqrt_done_w_c)) begin
          ds_rem_w_r   <= ds_rem_w_n_c;
          ds_quot_w_r  <= ds_quot_w_n_c;
          ds_aux_w_r   <= ds_aux_w_n_c;
          ds_tail_nz_r <= ds_tail_nz_n_c;
        end
      end
    end else begin : g_legacy1
      // Legacy 1/66/58-cycle mode: zero intermediate FMA pipeline FFs, exact
      // same single shared datapath & rounder.
      logic        ds_live_c, res_live_c;
      logic [15:0] res_hi16_r;
      logic [3:0]  res_cc_r;

      assign ds_live_c      = ds_active_c && !ds_pflush_c;
      assign res_live_c     = res_valid_r && !res_pflush_c;
      assign req_ready_o    = !ds_active_c && (!res_live_c || res_ready_i) &&
                              !flush_cancel && !pflush_valid_i;
      assign o_busy         = res_valid_r || ds_active_c;
      assign fma_s2_w_in_c  = fma_s1_w_comb;
      assign res_hi16_out_c = USE_FP80 ? res_hi16_r : 16'd0;
      assign res_cc_out_c   = USE_FP80 ? res_cc_r   : 4'd0;

      always_comb begin : leg_rnd_mux
        if (ds_active_c) begin
          s3_in_w_c         = ds_rnd_prep_w_c;
          s3_is_fma_w_c     = 1'b0;
          s3_fc3_w_c        = ds_fmt3_r;
          s3_pc_w_c         = ds_pc_r;
          s3_rm_w_c         = ds_rm_r;
          s3_fp80_cc_en_w_c = ds_fp80_cc_en_r;
        end else if (op_uses_fma_w_c) begin
          s3_in_w_c         = fma_s2_w_comb;
          s3_is_fma_w_c     = !int_is_mul_c;
          s3_fc3_w_c        = dst_fmt3_c;
          s3_pc_w_c         = fp80_pc_eff_c;
          s3_rm_w_c         = req_rm_i;
          s3_fp80_cc_en_w_c = fp80_cc_en_c;
        end else begin
          s3_in_w_c         = cvt_rnd_prep_w_c;
          s3_is_fma_w_c     = cvt_needs_norm_w_c;
          s3_fc3_w_c        = dst_fmt3_c;
          s3_pc_w_c         = fp80_pc_eff_c;
          s3_rm_w_c         = req_rm_i;
          s3_fp80_cc_en_w_c = fp80_cc_en_c;
        end
      end

      always_ff @(posedge clk_i) begin : leg_ctrl
        if (rst_i) begin
          ds_state_r   <= DS_IDLE;
          res_valid_r  <= 1'b0;
          lat_r        <= 8'd0;
          iter_r       <= 7'd0;
          ds_special_r <= 1'b0;
          accepted_r   <= 32'd0;
          completed_r  <= 32'd0;
          cancelled_r  <= 32'd0;
          killed_r     <= 32'd0;
        end else if (flush_cancel) begin
          cancelled_r  <= cancelled_r + {31'd0, res_valid_r} + {31'd0, ds_active_c};
          if (res_valid_r) killed_r <= killed_r + 32'd1;
          ds_state_r   <= DS_IDLE;
          res_valid_r  <= 1'b0;
          iter_r       <= 7'd0;
          ds_special_r <= 1'b0;
        end else begin
          if (res_pflush_c || ds_pflush_c) begin
            cancelled_r <= cancelled_r + {31'd0, res_pflush_c} + {31'd0, ds_pflush_c};
            if (res_pflush_c) killed_r <= killed_r + 32'd1;
          end

          if (res_live_c && res_ready_i) begin
            completed_r <= completed_r + 32'd1;
            if (!accept_fire_c) res_valid_r <= 1'b0;
          end else if (res_pflush_c) begin
            res_valid_r <= 1'b0;
          end

          if (accept_fire_c) begin
            accepted_r <= accepted_r + 32'd1;
            if (int_is_div_c) begin
              ds_state_r   <= DS_DIV;
              iter_r       <= 7'd0;
              ds_special_r <= ds_prep_w_c.special;
              lat_r        <= fast_div_eff_c ? 8'd33 : 8'd65;
              res_valid_r  <= 1'b0;
            end else if (op_is_div_w_c) begin
              ds_state_r   <= DS_DIV;
              iter_r       <= 7'd0;
              ds_special_r <= ds_prep_w_c.special;
              lat_r        <= fp80_en_eff_c
                              ? (fast_div_eff_c ? 8'd34 : 8'd67)
                              : (fast_div_eff_c ? 8'd29 : FPU_LAT_DIV);
              res_valid_r  <= 1'b0;
            end else if (op_is_sqrt_w_c) begin
              ds_state_r   <= DS_SQRT;
              iter_r       <= 7'd0;
              ds_special_r <= ds_prep_w_c.special;
              lat_r        <= fp80_en_eff_c
                              ? (fast_div_eff_c ? 8'd35 : 8'd68)
                              : (fast_div_eff_c ? 8'd30 : FPU_LAT_SQRT);
              res_valid_r  <= 1'b0;
            end else begin
              ds_state_r   <= DS_IDLE;
              lat_r        <= FPU_LAT_FAST;
              res_valid_r  <= 1'b1;
            end
          end else if (ds_pflush_c) begin
            ds_state_r   <= DS_IDLE;
            iter_r       <= 7'd0;
            ds_special_r <= 1'b0;
          end else if (ds_live_c) begin
            if (div_done_w_c || sqrt_done_w_c) begin
              ds_state_r   <= DS_IDLE;
              res_valid_r  <= 1'b1;
            end else begin
              iter_r <= iter_r + 7'd1;
            end
          end
        end
      end

      // Bulk datapath payload registers (no reset, written before read).
      always_ff @(posedge clk_i) begin : leg_dp_payload
        if (accept_fire_c) begin
          if (op_is_div_w_c || op_is_sqrt_w_c) begin
            ds_fmt3_r          <= dst_fmt3_c;
            ds_pc_r            <= fp80_pc_eff_c;
            ds_is_fp80_r       <= fp80_en_eff_c;
            ds_fp80_cc_en_r    <= fp80_cc_en_c;
            ds_is_int_r        <= int_is_div_c;
            ds_int_is_rem_r    <= (req_int_borrow_op_i == mosaic_pkg::MD_REM) ||
                                  (req_int_borrow_op_i == mosaic_pkg::MD_REMU);
            ds_int_w_r         <= req_iw_i;
            ds_int_rneg_r      <= ds_prep_w_c.r_neg;
            ds_rm_r            <= req_rm_i;
            ds_rob_r           <= req_rob_index_i;
            ds_gen_r           <= req_rob_gen_i;
            ds_uop_r           <= req_uop_index_i;
            ds_sign_r          <= ds_prep_w_c.sign;
            ds_qlead_r         <= ds_prep_w_c.qlead;
            ds_tail_nz_r       <= 1'b0;
            ds_rem_w_r         <= ds_prep_w_c.rem_init;
            ds_quot_w_r        <= ds_prep_w_c.quot_init;
            ds_aux_w_r         <= ds_prep_w_c.aux_init;
            ds_exp_w_r         <= ds_prep_w_c.exp_init;
            ds_special_bits_r  <= ds_prep_w_c.result.bits;
            ds_special_hi16_r  <= ds_prep_w_c.result.hi16;
            ds_special_cc_r    <= ds_prep_w_c.result.cc;
            ds_special_flags_r <= {ds_prep_w_c.result.nv, ds_prep_w_c.result.dz,
                                   ds_prep_w_c.result.of, ds_prep_w_c.result.uf,
                                   ds_prep_w_c.result.nx};
          end else begin
            res_data_r  <= fast_res_w_c.bits;
            res_hi16_r  <= fast_res_w_c.hi16;
            res_cc_r    <= fast_res_w_c.cc;
            res_flags_r <= {fast_res_w_c.nv, fast_res_w_c.dz, fast_res_w_c.of,
                            fast_res_w_c.uf, fast_res_w_c.nx};
            res_rob_r   <= req_rob_index_i;
            res_gen_r   <= req_rob_gen_i;
            res_uop_r   <= req_uop_index_i;
          end
        end else if (ds_live_c) begin
          if (div_done_w_c || sqrt_done_w_c) begin
            res_data_r  <= s3_res_w_c.bits;
            res_hi16_r  <= s3_res_w_c.hi16;
            res_cc_r    <= s3_res_w_c.cc;
            res_flags_r <= {s3_res_w_c.nv, s3_res_w_c.dz, s3_res_w_c.of,
                            s3_res_w_c.uf, s3_res_w_c.nx};
            res_rob_r   <= ds_rob_r;
            res_gen_r   <= ds_gen_r;
            res_uop_r   <= ds_uop_r;
          end else begin
            ds_rem_w_r   <= ds_rem_w_n_c;
            ds_quot_w_r  <= ds_quot_w_n_c;
            ds_aux_w_r   <= ds_aux_w_n_c;
            ds_tail_nz_r <= ds_tail_nz_n_c;
          end
        end
      end
    end
    end // g_std_fpu
  endgenerate

endmodule : mosaic_fpu

`resetall
`default_nettype wire
