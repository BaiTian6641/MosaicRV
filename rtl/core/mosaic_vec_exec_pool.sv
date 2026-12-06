// Shared-VRF execution pool. Each unit owns L independent sequencers and
// numeric engines. Index-local operations execute ascending read-before-write
// waves; all other operations retain the slot-zero ordered walker.
//
// Wave 14B-2: Optional `COMPACT_PIPE128 = 1'b1` mode instantiates the compact
// pipelined 1x/2x128-bit RVV 1.0 + Wasm-v128 VPU (`mosaic_vpu_pipe128`) behind
// the exact same `mosaic_vec_exec_pool` ports (cutting pool area by >90%),
// while default `COMPACT_PIPE128 = 1'b0` keeps 100% bit-exact legacy behavior.
`default_nettype none
module mosaic_vec_exec_pool #(
    parameter int unsigned VLEN=128, ELEN=64, E=1, L=1, S=E*L,
    parameter int unsigned GEN_W=7, ROB_INDEX_W=6, UOP_INDEX_W=3,
    parameter bit          COMPACT_PIPE128   = 1'b0,
    parameter int unsigned COMPACT_VPU_LANES = 1,
    parameter int unsigned VEC_FP64_MODE     = 1,
    parameter bit          ENABLE_VEC_CRYPTO = 1'b1,
    parameter int unsigned VL_W              = $clog2(VLEN) + 1,
    parameter int unsigned IDX_W             = $clog2(VLEN)
) (
    input logic clk_i, rst_i, flush_i,
    input logic [4:0] quota_i,
    input logic [16:0] caps_alu_i,
    input logic [14:0] caps_fp_i,
    input logic [63:0] cfg_vtype_i,
    input logic [VL_W-1:0] cfg_vl_i,
    input logic [IDX_W-1:0] cfg_vstart_i,
    input logic [1:0] cfg_vxrm_i,
    input logic [2:0] cfg_frm_i,
    input logic exec_valid_i, exec_fp_i,
    input logic [4:0] exec_family_i,
    input logic [3:0] exec_op_i,
    input logic [1:0] exec_form_i,
    input logic [4:0] exec_vd_i, exec_vs1_i, exec_vs2_i,
    input logic [63:0] exec_scalar_i,
    input logic exec_mask_en_i,
    input logic [2:0] exec_rm_i,
    input logic [GEN_W-1:0] exec_gen_i,
    input logic [ROB_INDEX_W-1:0] exec_rob_index_i,
    input logic [UOP_INDEX_W-1:0] exec_uop_index_i,
    input logic commit_valid_i,
    output logic exec_busy_o, exec_done_o, exec_illegal_o, exec_trap_o, exec_sat_o,
    output logic [IDX_W-1:0] exec_trap_elem_o,
    output logic [VL_W-1:0] exec_elems_o, exec_cur_o,
    output logic [63:0] exec_acc_o,
    output logic [4:0] fflags_pending_o, fflags_arch_o,
    output logic o_commit_o,
    output logic [4:0] o_commit_fflags_o,
    output logic [15:0] o_commit_ctr_o,
    output logic o_macro_pending_o,
    output logic [31:0] o_src_rd_ctr_o, o_fpu_issues_o,
    output logic [7:0] o_fpu_latency_o, o_last_latency_o,
    output logic [4:0] active_slots_o,
    output logic [S-1:0] wave_read_done_o, numeric_req_o, numeric_rsp_o,
    output logic [S-1:0] comp_valid_o,
    output logic [S*IDX_W-1:0] comp_index_o,
    output logic [S*64-1:0] comp_data_o,
    output logic [S*GEN_W-1:0] comp_gen_o,
    output logic [S*ROB_INDEX_W-1:0] comp_rob_index_o,
    output logic [S*UOP_INDEX_W-1:0] comp_uop_index_o,
    input logic [S-1:0] comp_ready_i,
    output logic [S-1:0] vrf_rd_valid_o,
    output logic [S*5-1:0] vrf_rd_base_o,
    output logic [S*IDX_W-1:0] vrf_rd_elem_o,
    output logic [S*3-1:0] vrf_rd_sew_o,
    output logic [S*4-1:0] vrf_rd_lmul_o,
    output logic [S*16-1:0] vrf_rd_tag_o,
    input logic [S-1:0] vrf_rd_gnt_i, vrf_rd_rsp_valid_i,
    input logic [S*16-1:0] vrf_rd_rsp_tag_i,
    input logic [S*64-1:0] vrf_rd_rsp_data_i,
    output logic [S-1:0] vrf_wr_valid_o,
    output logic [S*5-1:0] vrf_wr_base_o,
    output logic [S*IDX_W-1:0] vrf_wr_elem_o,
    output logic [S*3-1:0] vrf_wr_sew_o,
    output logic [S*4-1:0] vrf_wr_lmul_o,
    output logic [S*64-1:0] vrf_wr_data_o,
    input logic [S-1:0] vrf_wr_gnt_i
);
  localparam int unsigned VLEN_LOG2 = $clog2(VLEN);

  generate
    if (!((VLEN == 128) || (VLEN == 256) || (VLEN == 512)) || (ELEN != 64)) begin : g_bad_vlen
      $error("mosaic_vec_exec_pool: VLEN must be 128, 256, or 512 and ELEN must be 64");
    end
  endgenerate

  initial begin
    assert (E >= 1 && E <= 4 && L >= 1 && S == E*L && S <= 16)
      else $fatal(1, "vector pool geometry must be E=1..4, L>=1, E*L<=16");
    assert (COMPACT_VPU_LANES == 1 || COMPACT_VPU_LANES == 2)
      else $fatal(1, "COMPACT_VPU_LANES must be 1 or 2");
  end

  localparam logic [4:0] VEC_FAM_CRYPTO = 5'd17;
  localparam logic [4:0] VEC_FAM_DIV    = 5'd18;
  localparam logic [4:0] VEC_FAM_VIOTA  = 5'd19; // op 0 = viota.m, op 1 = vid.v
  logic crypto_req_c, div_req_c, viota_req_c, pool_exec_valid_c;
  assign crypto_req_c      = ENABLE_VEC_CRYPTO && exec_valid_i && !exec_fp_i &&
                             (exec_family_i == VEC_FAM_CRYPTO);
  assign div_req_c         = exec_valid_i && !exec_fp_i &&
                             (exec_family_i == VEC_FAM_DIV);
  assign viota_req_c       = exec_valid_i && !exec_fp_i &&
                             (exec_family_i == VEC_FAM_VIOTA);
  assign pool_exec_valid_c = exec_valid_i && !crypto_req_c && !div_req_c && !viota_req_c;

  // Internal pool outputs (muxed with optional Wave 22 Zvkng/Zvksg/Zvbc unit
  // and mandatory RVV 1.0 iterative integer divider engine)
  logic                  pool_exec_busy, pool_exec_done, pool_exec_illegal, pool_exec_trap, pool_exec_sat;
  logic [IDX_W-1:0]      pool_exec_trap_elem;
  logic [VL_W-1:0]       pool_exec_elems, pool_exec_cur;
  logic [63:0]           pool_exec_acc;
  logic [4:0]            pool_fflags_pending, pool_fflags_arch;
  logic                  pool_o_commit;
  logic [4:0]            pool_o_commit_fflags;
  logic [15:0]           pool_o_commit_ctr;
  logic                  pool_o_macro_pending;
  logic [31:0]           pool_o_src_rd_ctr, pool_o_fpu_issues;
  logic [7:0]            pool_o_fpu_latency, pool_o_last_latency;
  logic [4:0]            pool_active_slots;
  logic [S-1:0]          pool_wave_read_done, pool_numeric_req, pool_numeric_rsp;
  logic [S-1:0]          pool_comp_valid;
  logic [S*IDX_W-1:0]    pool_comp_index;
  logic [S*64-1:0]       pool_comp_data;
  logic [S*GEN_W-1:0]    pool_comp_gen;
  logic [S*ROB_INDEX_W-1:0] pool_comp_rob_index;
  logic [S*UOP_INDEX_W-1:0] pool_comp_uop_index;
  logic [S-1:0]          pool_vrf_rd_valid;
  logic [S*5-1:0]        pool_vrf_rd_base;
  logic [S*IDX_W-1:0]    pool_vrf_rd_elem;
  logic [S*3-1:0]        pool_vrf_rd_sew;
  logic [S*4-1:0]        pool_vrf_rd_lmul;
  logic [S*16-1:0]       pool_vrf_rd_tag;
  logic [S-1:0]          pool_vrf_wr_valid;
  logic [S*5-1:0]        pool_vrf_wr_base;
  logic [S*IDX_W-1:0]    pool_vrf_wr_elem;
  logic [S*3-1:0]        pool_vrf_wr_sew;
  logic [S*4-1:0]        pool_vrf_wr_lmul;
  logic [S*64-1:0]       pool_vrf_wr_data;

  // Intermediate mux outputs (pool + crypto) before final RVV divider mux
  logic                  base_exec_busy, base_exec_done, base_exec_illegal, base_exec_trap, base_exec_sat;
  logic [IDX_W-1:0]      base_exec_trap_elem;
  logic [VL_W-1:0]       base_exec_elems, base_exec_cur;
  logic [63:0]           base_exec_acc;
  logic [7:0]            base_o_last_latency;
  logic [4:0]            base_active_slots;
  logic [S-1:0]          base_wave_read_done, base_numeric_req, base_numeric_rsp;
  logic [S-1:0]          base_comp_valid;
  logic [S*IDX_W-1:0]    base_comp_index;
  logic [S*64-1:0]       base_comp_data;
  logic [S*GEN_W-1:0]    base_comp_gen;
  logic [S*ROB_INDEX_W-1:0] base_comp_rob_index;
  logic [S*UOP_INDEX_W-1:0] base_comp_uop_index;
  logic [S-1:0]          base_vrf_rd_valid;
  logic [S*5-1:0]        base_vrf_rd_base;
  logic [S*IDX_W-1:0]    base_vrf_rd_elem;
  logic [S*3-1:0]        base_vrf_rd_sew;
  logic [S*4-1:0]        base_vrf_rd_lmul;
  logic [S*16-1:0]       base_vrf_rd_tag;
  logic [S-1:0]          base_vrf_wr_valid;
  logic [S*5-1:0]        base_vrf_wr_base;
  logic [S*IDX_W-1:0]    base_vrf_wr_elem;
  logic [S*3-1:0]        base_vrf_wr_sew;
  logic [S*4-1:0]        base_vrf_wr_lmul;
  logic [S*64-1:0]       base_vrf_wr_data;

  if (COMPACT_PIPE128) begin : g_compact_pipe128
    // ========================================================================
    // Compact Pipelined 1x/2x128-bit RVV 1.0 VPU Mode (Parameterized VLEN)
    // Supports VLEN in {128, 256, 512} with COMPACT_VPU_LANES in {1, 2}:
    //   - VLEN=128, L=1: 1 x 128b beat/vreg
    //   - VLEN=256, L=2: 1 x 256b single-beat/vreg (256b/cyc full native width)
    //   - VLEN=256, L=1 or VLEN=512, L=2: 2 beats/vreg (128b or 256b/beat)
    //   - VLEN=512, L=1: 4 x 128b beats/vreg
    // Replaces 8x mosaic_vec_alu + 8x mosaic_vec_fp with ONE mosaic_vpu_pipe128
    // instance + thin external-VRF gather/scatter adapter + compact 1-element
    // auxiliary micro-engine (zero extra multipliers/FPUs) covering all 17 Int
    // and 15 FP families, with strict fail-closed legality on unsupported sub-ops.
    // ========================================================================
    localparam int unsigned CP_DATA_W         = COMPACT_VPU_LANES * 128;
    localparam int unsigned CP_MASK_W         = COMPACT_VPU_LANES * 16;
    localparam int unsigned CP_BEAT_W         = (VLEN < CP_DATA_W) ? VLEN : CP_DATA_W;
    localparam int unsigned CP_BEATS          = VLEN / CP_BEAT_W;         // 1, 2, or 4 beats per vreg
    localparam int unsigned CP_BEAT_WORDS     = CP_BEAT_W / 64;           // 2 (128b) or 4 (256b)
    localparam int unsigned CP_BEAT_MASK_W    = CP_BEAT_W / 8;            // 16 or 32
    localparam int unsigned CP_BEAT_MASK_LOG2 = $clog2(CP_BEAT_MASK_W);   // 4 or 5
    localparam int unsigned CP_BEAT_SHIFT     = (CP_BEATS == 4) ? 2 : ((CP_BEATS == 2) ? 1 : 0);
    localparam int unsigned CP_WORD_SHIFT     = (CP_BEAT_WORDS == 4) ? 2 : 1;

    // Supported family masks intersected with caps_*_i (strict fail-closed)
    localparam logic [16:0] COMPACT_ALU_SUPPORTED_MASK = 17'h1FFFF;
    localparam logic [14:0] COMPACT_FP_SUPPORTED_MASK  = 15'h7FFF;

    typedef enum logic [4:0] {
      C_IDLE       = 5'd0,
      C_RD_VS2     = 5'd1,
      C_RD_VS1     = 5'd2,
      C_RD_VD      = 5'd3,
      C_RD_MASK    = 5'd4,
      C_VPU_ISS    = 5'd5,
      C_VPU_WAIT   = 5'd6,
      C_WR         = 5'd7,
      C_COMP       = 5'd8,
      C_FINISH     = 5'd9,
      // Compact 1-element auxiliary micro-engine states (zero extra mul/FPU!)
      CA_INIT      = 5'd14,
      CA_RD_RED0   = 5'd15,
      CA_STEP      = 5'd16,
      CA_RD_MASK   = 5'd17,
      CA_PLAN      = 5'd18,
      CA_RD_VS1    = 5'd19,
      CA_RD_VS2    = 5'd20,
      CA_EXEC      = 5'd21,
      CA_VPU_WAIT  = 5'd22,
      CA_RD_VD     = 5'd23,
      CA_WR        = 5'd24,
      CA_RED_FIN   = 5'd25
    } c_state_t;

    // Resettable control & status registers
    c_state_t           c_state_q;
    logic               c_rd_pend_q;
    logic [7:0]         c_epoch_q;
    logic [5:0]         c_beat_q, c_beat_end_q;
    logic [1:0]         c_widx_q;
    logic               c_wide_two_q;
    logic               c_illegal_q, c_trap_q, c_sat_q;
    logic [VL_W-1:0]    c_elems_q;
    logic [4:0]         c_flags_q, c_arch_q, c_commit_flags_q;
    logic               c_macro_pending_q, c_commit_q;
    logic [15:0]        c_commit_ctr_q;
    logic [31:0]        c_src_rd_ctr_q;
    logic [7:0]         c_last_lat_q;
    logic [4:0]         c_quota_q;
    logic               c_res_is_mask_q;
    logic               c_wphase_q;
    // Auxiliary micro-engine compact control registers
    logic [VL_W-1:0]    ca_cur_q, ca_dst_n_q, ca_cnt_q;
    logic               ca_mbit_q, ca_pfx_q, ca_mres_q, ca_comp_fill_q;

    // Unreset bulk request/operand/result payload registers (clock-only always_ff)
    logic                     c_fp_q, c_mask_q, c_vta_q, c_vma_q;
    logic [2:0]               c_lmul_enc_q;
    logic [4:0]               c_family_q, c_vd_q, c_vs1_q, c_vs2_q;
    logic [3:0]               c_op_q;
    logic [1:0]               c_form_q, c_vxrm_q, c_sew_q;
    logic [2:0]               c_frm_q;
    logic [63:0]              c_scalar_q;
    logic [VL_W-1:0]          c_vl_q;
    logic [IDX_W-1:0]         c_vstart_q;
    logic [GEN_W-1:0]         c_gen_q;
    logic [ROB_INDEX_W-1:0]   c_rob_q;
    logic [UOP_INDEX_W-1:0]   c_uop_q;
    logic [15:0]              c_rd_tag_q;
    logic [CP_BEAT_W-1:0]     c_vs2_d_q, c_vs1_d_q, c_vd_d_q, c_vd_hi_d_q, c_res_d_q, c_res_hi_q;
    logic [CP_BEAT_MASK_W-1:0] c_mask_bits_q, c_res_mask_acc_q;

    // Derived request geometry, strict fail-closed legality & Path 1/2 routing
    logic [2:0]  in_vsew_c, in_lmul_enc_c;
    logic [5:0]  in_beat_cnt_c;
    logic        in_wide_two_c;
    logic        in_illegal_c;
    logic        in_noop_c;
    logic        in_use_aux_c;
    logic        in_is_mask_dst_c;
    logic        in_is_f_mv_fs_c;
    logic [2:0]  in_rm_eff_c;
    logic [16:0] eff_caps_alu_c;
    logic [14:0] eff_caps_fp_c;

    assign eff_caps_alu_c = caps_alu_i & COMPACT_ALU_SUPPORTED_MASK;
    assign eff_caps_fp_c  = caps_fp_i  & COMPACT_FP_SUPPORTED_MASK;

    always_comb begin : compact_in_dec
      in_vsew_c        = cfg_vtype_i[5:3];
      in_lmul_enc_c    = cfg_vtype_i[2:0];
      case (in_lmul_enc_c)
        3'd0:    begin in_beat_cnt_c = 6'(1 * CP_BEATS); in_wide_two_c = 1'b1; end
        3'd1:    begin in_beat_cnt_c = 6'(2 * CP_BEATS); in_wide_two_c = 1'b1; end
        3'd2:    begin in_beat_cnt_c = 6'(4 * CP_BEATS); in_wide_two_c = 1'b1; end
        3'd3:    begin in_beat_cnt_c = 6'(8 * CP_BEATS); in_wide_two_c = 1'b1; end
        3'd7:    begin
          in_beat_cnt_c = (CP_BEATS >= 2) ? 6'(CP_BEATS >> 1) : 6'd1;
          in_wide_two_c = (CP_BEATS >= 2);
        end
        3'd6:    begin
          in_beat_cnt_c = (CP_BEATS >= 4) ? 6'(CP_BEATS >> 2) : 6'd1;
          in_wide_two_c = (CP_BEATS >= 4);
        end
        default: begin in_beat_cnt_c = 6'd1; in_wide_two_c = 1'b0; end
      endcase
      in_rm_eff_c      = (exec_rm_i == 3'b111) ? cfg_frm_i : exec_rm_i;
      in_is_mask_dst_c = (!exec_fp_i && ((exec_family_i == 5'd8)  ||
                                         (exec_family_i == 5'd10) ||
                                         (exec_family_i == 5'd11))) ||
                         ( exec_fp_i &&  (exec_family_i == 5'd3));
      in_is_f_mv_fs_c  = exec_fp_i && (exec_family_i == 5'd13) && (exec_op_i == 4'd4);
      in_noop_c        = ((cfg_vl_i == '0) || ({1'b0, cfg_vstart_i} >= cfg_vl_i)) &&
                         !in_is_f_mv_fs_c;

      // Route non-SIMD-native families to compact 1-element auxiliary micro-engine
      if (exec_fp_i) begin
        in_use_aux_c = (exec_family_i == 5'd7) || (exec_family_i == 5'd8) ||
                       (exec_family_i == 5'd9) ||
                       ((exec_family_i == 5'd13) && ((exec_op_i == 4'd3) || (exec_op_i == 4'd4) ||
                                                     (exec_op_i == 4'd7) || (exec_op_i == 4'd8))) ||
                       ((exec_family_i == 5'd14) && ((exec_op_i == 4'd3) || (exec_op_i == 4'd4)));
      end else begin
        in_use_aux_c = (exec_family_i == 5'd1)  || (exec_family_i == 5'd5)  ||
                       (exec_family_i == 5'd10) || (exec_family_i == 5'd11) ||
                       (exec_family_i == 5'd12) || (exec_family_i == 5'd13) ||
                       (exec_family_i == 5'd14) || (exec_family_i == 5'd15) ||
                       (exec_family_i == 5'd16);
      end

      // Strict fail-closed legality: ZERO unimplemented sub-ops may reach VPU!
      in_illegal_c = 1'b0;
      if ((in_vsew_c > 3'd3) || (in_lmul_enc_c == 3'd4)) begin
        in_illegal_c = 1'b1;
      end else if (exec_mask_en_i && (exec_vd_i == 5'd0) && !in_is_mask_dst_c) begin
        in_illegal_c = 1'b1;
      end else if (exec_fp_i) begin
        if ((exec_family_i >= 5'd15) || !eff_caps_fp_c[exec_family_i[3:0]] || (in_vsew_c == 3'd0)) begin
          in_illegal_c = 1'b1;
        end else begin
          case (exec_family_i)
            5'd0:  if (exec_op_i > 4'd5) in_illegal_c = 1'b1; // F_ELEM
            5'd1:  if (exec_op_i > 4'd1) in_illegal_c = 1'b1; // F_MINMAX
            5'd2:  if (exec_op_i > 4'd2) in_illegal_c = 1'b1; // F_SGNJ
            5'd3:  if (exec_op_i > 4'd5) in_illegal_c = 1'b1; // F_CMP
            5'd4:  if (exec_op_i > 4'd5) in_illegal_c = 1'b1; // F_CVT
            5'd5: begin // F_WIDE: only vfwcvt.f.f.v (op 4) supported in pipe128; int<->fp fail-closed
              if ((exec_op_i != 4'd4) || (in_vsew_c >= 3'd3) || (in_lmul_enc_c == 3'd3))
                in_illegal_c = 1'b1;
            end
            5'd6: begin // F_NARROW: only vfncvt.f.f.w (op 4) & vfncvt.rod.f.f.w (op 7) supported
              if ((in_lmul_enc_c == 3'd3) ||
                  !(((exec_op_i == 4'd4) && ((in_vsew_c == 3'd1) || (in_vsew_c == 3'd2))) ||
                    ((exec_op_i == 4'd7) && (in_vsew_c == 3'd2))))
                in_illegal_c = 1'b1;
            end
            5'd7:  if (exec_op_i > 4'd1) in_illegal_c = 1'b1; // F_REDSUM
            5'd8:  if (exec_op_i > 4'd1) in_illegal_c = 1'b1; // F_REDMINMAX
            5'd9:  if ((exec_op_i > 4'd1) || (in_vsew_c != 3'd2)) in_illegal_c = 1'b1; // F_REDWIDE
            5'd10: if (exec_op_i != 4'd0) in_illegal_c = 1'b1; // F_SQRT
            5'd11: if (exec_op_i > 4'd7) in_illegal_c = 1'b1; // F_FMA
            5'd12: if ((exec_op_i > 4'd3) || (in_vsew_c != 3'd2) || (in_lmul_enc_c == 3'd3)) in_illegal_c = 1'b1; // F_WIDEFMA
            5'd13: if (exec_op_i > 4'd8) in_illegal_c = 1'b1; // F_MISC
            5'd14: if ((exec_op_i > 4'd4) || (in_vsew_c != 3'd2) || (in_lmul_enc_c == 3'd3)) in_illegal_c = 1'b1; // F_WIDEARITH
            default: in_illegal_c = 1'b1;
          endcase
        end
      end else begin
        if ((exec_family_i >= 5'd17) || !eff_caps_alu_c[exec_family_i]) begin
          in_illegal_c = 1'b1;
        end else begin
          case (exec_family_i)
            5'd0:  if (exec_op_i > 4'd2) in_illegal_c = 1'b1; // F_ADDSUB
            5'd1: begin // F_WIDE
              if ((exec_op_i > 4'd8) || ((exec_op_i >= 4'd5) && (exec_form_i >= 2'd2)) ||
                  (in_vsew_c >= 3'd3) || (in_lmul_enc_c == 3'd3))
                in_illegal_c = 1'b1;
            end
            5'd2:  if (exec_op_i > 4'd7) in_illegal_c = 1'b1; // F_MUL (+ VOP_MACC..NMSUB 4..7)
            5'd3: begin // F_MULW
              if ((exec_op_i > 4'd2) || (in_vsew_c >= 3'd3) || (in_lmul_enc_c == 3'd3))
                in_illegal_c = 1'b1;
            end
            5'd4:  if (exec_op_i > 4'd10) in_illegal_c = 1'b1; // F_SHIFT (+ Zvbb)
            5'd5: begin // F_NARROW
              if ((exec_op_i > 4'd3) || (in_vsew_c >= 3'd3) || (in_lmul_enc_c == 3'd3))
                in_illegal_c = 1'b1;
            end
            5'd6:  if (exec_op_i > 4'd4) in_illegal_c = 1'b1; // F_LOGIC
            5'd7:  if (exec_op_i > 4'd3) in_illegal_c = 1'b1; // F_MINMAX
            5'd8:  if (exec_op_i > 4'd7) in_illegal_c = 1'b1; // F_CMP
            5'd9:  if (exec_op_i > 4'd7) in_illegal_c = 1'b1; // F_SAT (+ AADDU..ASUB)
            5'd10: if (exec_op_i > 4'd7) in_illegal_c = 1'b1; // F_MASKLOG
            5'd11: if ((exec_op_i > 4'd2) || (cfg_vstart_i != '0)) in_illegal_c = 1'b1; // F_MASKPFX
            5'd12: if (exec_op_i > 4'd3) in_illegal_c = 1'b1; // F_SLIDE
            5'd13: if (exec_op_i != 4'd0) in_illegal_c = 1'b1; // F_GATHER
            5'd14: if (exec_op_i != 4'd0) in_illegal_c = 1'b1; // F_COMPRESS
            5'd15: if (exec_op_i > 4'd7) in_illegal_c = 1'b1; // F_REDUCE
            5'd16: if ((exec_op_i > 4'd1) || (in_vsew_c >= 3'd3)) in_illegal_c = 1'b1; // F_REDWIDE
            default: in_illegal_c = 1'b1;
          endcase
        end
      end
    end

    // Map pool (fp_q, family_q, op_q, form_q) -> mosaic_vpu_pipe128 op & controls
    logic [5:0]               vpu_op_c;
    logic [1:0]               vpu_fp_fmt_c;
    logic                     vpu_need_vs2_c, vpu_need_vs1_c, vpu_need_vd_c, vpu_need_mask_c;
    logic [IDX_W-1:0]         c_elem_base_c;
    logic [VL_W-1:0]          c_elems_per_beat_c;
    logic [IDX_W-1:0]         c_half_elems_c;
    logic                     c_is_mulw_c, c_is_fp_wide_c, c_is_fp_nar_c, c_is_cmp_c;
    logic                     c_is_fp_merge_c, c_is_fp_mvvf_c, c_is_fp_merge_mv_c;
    logic                     c_wide_dst_c, c_wide_two_beats_c;
    logic                     c_mask_flush_wr_c;
    logic [CP_BEAT_MASK_W-1:0] c_mask_lane_w_c, c_mask_pos_c;
    logic [63:0]              fp_box_scalar_c;
    // Linear beat -> (architectural vreg offset, base 64b word inside vreg)
    logic [5:0]               c_dbl_beat_c;
    logic [4:0]               c_vreg_off_c, c_dbl_vreg_off_c;
    logic [2:0]               c_word_base_c, c_dbl_word_base_c;

    assign c_is_mulw_c        = !c_fp_q && (c_family_q == 5'd3);
    assign c_is_fp_wide_c     =  c_fp_q && ((c_family_q == 5'd5) || (c_family_q == 5'd12) ||
                                            ((c_family_q == 5'd14) && (c_op_q <= 4'd2)));
    assign c_is_fp_nar_c      =  c_fp_q && (c_family_q == 5'd6);
    assign c_is_cmp_c         = (!c_fp_q && (c_family_q == 5'd8)) ||
                                ( c_fp_q && (c_family_q == 5'd3));
    assign c_is_fp_merge_c    =  c_fp_q && (c_family_q == 5'd13) && (c_op_q == 4'd1);
    assign c_is_fp_mvvf_c     =  c_fp_q && (c_family_q == 5'd13) && (c_op_q == 4'd2);
    assign c_is_fp_merge_mv_c = c_is_fp_merge_c || c_is_fp_mvvf_c;
    assign c_wide_dst_c       = c_is_mulw_c || c_is_fp_wide_c;
    assign c_wide_two_beats_c = c_wide_dst_c && c_wide_two_q;

    assign c_dbl_beat_c      = {c_beat_q[4:0], c_wphase_q};
    assign c_vreg_off_c      = 5'(c_beat_q >> CP_BEAT_SHIFT);
    assign c_dbl_vreg_off_c  = 5'(c_dbl_beat_c >> CP_BEAT_SHIFT);
    assign c_word_base_c     = (CP_BEATS == 1) ? 3'd0
                               : (3'(c_beat_q[1:0] & 2'(CP_BEATS - 1)) << CP_WORD_SHIFT);
    assign c_dbl_word_base_c = (CP_BEATS == 1) ? 3'd0
                               : (3'(c_dbl_beat_c[1:0] & 2'(CP_BEATS - 1)) << CP_WORD_SHIFT);

    // F-extension NaN-boxing check for SEW=32 scalar operands
    assign fp_box_scalar_c   = (c_sew_q == 2'd2)
                               ? ((c_scalar_q[63:32] == 32'hFFFF_FFFF)
                                  ? c_scalar_q : 64'hFFFF_FFFF_7FC0_0000)
                               : c_scalar_q;

    always_comb begin : compact_op_map
      vpu_op_c        = 6'd0;
      vpu_fp_fmt_c    = (c_sew_q == 2'd3) ? 2'd0 : ((c_sew_q == 2'd2) ? 2'd1 : 2'd2);
      vpu_need_vs2_c  = !c_is_fp_mvvf_c;
      vpu_need_vs1_c  = (c_form_q == 2'd0);
      vpu_need_vd_c   = c_mask_q || !c_vta_q || (c_vstart_q != '0);
      vpu_need_mask_c = c_mask_q || c_is_fp_merge_c;

      unique case (c_sew_q)
        2'd0: begin
          c_elems_per_beat_c = VL_W'(CP_BEAT_W / 8);
          c_elem_base_c      = IDX_W'(c_beat_q) << CP_BEAT_MASK_LOG2;
          c_half_elems_c     = IDX_W'(CP_BEAT_W / 16);
          c_mask_lane_w_c    = '1;
        end
        2'd1: begin
          c_elems_per_beat_c = VL_W'(CP_BEAT_W / 16);
          c_elem_base_c      = IDX_W'(c_beat_q) << (CP_BEAT_MASK_LOG2 - 1);
          c_half_elems_c     = IDX_W'(CP_BEAT_W / 32);
          c_mask_lane_w_c    = CP_BEAT_MASK_W'((33'd1 << (CP_BEAT_W / 16)) - 33'd1);
        end
        2'd2: begin
          c_elems_per_beat_c = VL_W'(CP_BEAT_W / 32);
          c_elem_base_c      = IDX_W'(c_beat_q) << (CP_BEAT_MASK_LOG2 - 2);
          c_half_elems_c     = IDX_W'(CP_BEAT_W / 64);
          c_mask_lane_w_c    = CP_BEAT_MASK_W'((33'd1 << (CP_BEAT_W / 32)) - 33'd1);
        end
        2'd3: begin
          c_elems_per_beat_c = VL_W'(CP_BEAT_W / 64);
          c_elem_base_c      = IDX_W'(c_beat_q) << (CP_BEAT_MASK_LOG2 - 3);
          c_half_elems_c     = IDX_W'(CP_BEAT_W / 128);
          c_mask_lane_w_c    = CP_BEAT_MASK_W'((33'd1 << (CP_BEAT_W / 64)) - 33'd1);
        end
      endcase

      c_mask_pos_c      = c_mask_lane_w_c << c_elem_base_c[CP_BEAT_MASK_LOG2-1:0];
      c_mask_flush_wr_c = ((c_elem_base_c[CP_BEAT_MASK_LOG2-1:0] +
                            c_elems_per_beat_c[CP_BEAT_MASK_LOG2-1:0]) == '0) ||
                          ((c_beat_q + 6'd1) >= c_beat_end_q);

      if (c_fp_q) begin
        case (c_family_q)
          5'd0: begin // F_ELEM
            case (c_op_q)
              4'd0:    vpu_op_c = 6'd0;  // VFOP_ADD
              4'd1:    vpu_op_c = 6'd1;  // VFOP_SUB
              4'd2:    vpu_op_c = 6'd2;  // VFOP_RSUB
              4'd3:    vpu_op_c = 6'd3;  // VFOP_MUL
              4'd4:    vpu_op_c = 6'd4;  // VFOP_DIV
              default: vpu_op_c = 6'd5;  // VFOP_RDIV
            endcase
          end
          5'd1: vpu_op_c = (c_op_q == 4'd0) ? 6'd7 : 6'd8; // VFOP_MIN / MAX
          5'd2: begin // F_SGNJ
            case (c_op_q)
              4'd0:    vpu_op_c = 6'd9;
              4'd1:    vpu_op_c = 6'd10;
              default: vpu_op_c = 6'd11;
            endcase
          end
          5'd3: begin // F_CMP (RMW mask chunk at start of each CP_BEAT_MASK_W block)
            case (c_op_q)
              4'd0:    vpu_op_c = 6'd12;
              4'd1:    vpu_op_c = 6'd13;
              4'd2:    vpu_op_c = 6'd14;
              4'd3:    vpu_op_c = 6'd15;
              4'd4:    vpu_op_c = 6'd16;
              default: vpu_op_c = 6'd17;
            endcase
            vpu_need_vd_c = (c_elem_base_c[CP_BEAT_MASK_LOG2-1:0] == '0);
          end
          5'd4: begin // F_CVT
            vpu_need_vs1_c = 1'b0;
            vpu_op_c       = 6'd27 + {2'd0, c_op_q};
          end
          5'd5: begin // F_WIDE (vfwcvt.f.f.v)
            vpu_need_vs1_c = 1'b0;
            vpu_op_c       = 6'd36; // VFOP_WCVT_FF
          end
          5'd6: begin // F_NARROW (vfncvt.f.f.w / vfncvt.rod.f.f.w)
            vpu_need_vs1_c = 1'b0;
            vpu_op_c       = (c_op_q == 4'd7) ? 6'd38 : 6'd37;
          end
          5'd10: begin // F_SQRT
            vpu_need_vs1_c = 1'b0;
            vpu_op_c       = 6'd6;
          end
          5'd11: begin // F_FMA
            vpu_need_vd_c = 1'b1;
            vpu_op_c      = 6'd18 + {2'd0, c_op_q};
          end
          5'd12: begin // F_WIDEFMA
            vpu_need_vd_c = 1'b1;
            vpu_op_c      = 6'd44 + {2'd0, c_op_q};
          end
          5'd13: begin // F_MISC (vfclass, vfmerge.vfm, vfmv.v.f, vfrec7, vfrsqrt7)
            vpu_need_vs1_c = 1'b0;
            case (c_op_q)
              4'd0:       vpu_op_c = 6'd33; // VFOP_CLASS
              4'd1, 4'd2: vpu_op_c = 6'd53; // VOP_MERGE (routed on int lane)
              4'd5:       vpu_op_c = 6'd34; // VFOP_REC7
              default:    vpu_op_c = 6'd35; // VFOP_RSQRT7
            endcase
          end
          5'd14: begin // F_WIDEARITH (ops 0..2: vfwadd/sub/mul)
            case (c_op_q)
              4'd0:    vpu_op_c = 6'd41; // VFOP_WFADD
              4'd1:    vpu_op_c = 6'd42; // VFOP_WFSUB
              default: vpu_op_c = 6'd43; // VFOP_WFMUL
            endcase
          end
          default: vpu_op_c = 6'd0;
        endcase
      end else begin
        case (c_family_q)
          5'd0: begin // F_ADDSUB
            case (c_op_q)
              4'd0:    vpu_op_c = 6'd0; // VOP_ADD
              4'd1:    vpu_op_c = 6'd1; // VOP_SUB
              default: vpu_op_c = 6'd2; // VOP_RSUB
            endcase
          end
          5'd2: begin // F_MUL (+ VOP_MACC..NMSUB 4..7)
            vpu_op_c = 6'd33 + {3'd0, c_op_q[2:0]};
            if (c_op_q >= 4'd4) vpu_need_vd_c = 1'b1;
          end
          5'd3: begin // F_MULW (vwmulu / vwmulsu / vwmul — 2-pass VOP_MUL + VOP_MULH*)
            if (!c_wphase_q) begin
              vpu_op_c = 6'd33; // VOP_MUL (low SEW product bits)
            end else begin
              case (c_op_q)
                4'd0:    vpu_op_c = 6'd35; // VOP_MULHU (vwmulu)
                4'd1:    vpu_op_c = 6'd36; // VOP_MULHSU (vwmulsu)
                default: vpu_op_c = 6'd34; // VOP_MULH (vwmul)
              endcase
            end
          end
          5'd4: begin // F_SHIFT (+ Zvbb)
            case (c_op_q)
              4'd0:    vpu_op_c = 6'd8;  // VOP_SLL
              4'd1:    vpu_op_c = 6'd9;  // VOP_SRL
              4'd2:    vpu_op_c = 6'd10; // VOP_SRA
              4'd3:    vpu_op_c = 6'd11; // VOP_ROL
              4'd4:    vpu_op_c = 6'd12; // VOP_ROR
              4'd5:    begin vpu_op_c = 6'd41; vpu_need_vs1_c = 1'b0; end // VOP_BREV
              4'd6:    begin vpu_op_c = 6'd42; vpu_need_vs1_c = 1'b0; end // VOP_BREV8
              4'd7:    begin vpu_op_c = 6'd43; vpu_need_vs1_c = 1'b0; end // VOP_REV8
              4'd8:    begin vpu_op_c = 6'd44; vpu_need_vs1_c = 1'b0; end // VOP_CLZ
              4'd9:    begin vpu_op_c = 6'd45; vpu_need_vs1_c = 1'b0; end // VOP_CTZ
              default: begin vpu_op_c = 6'd46; vpu_need_vs1_c = 1'b0; end // VOP_CPOP
            endcase
          end
          5'd6: begin // F_LOGIC
            case (c_op_q)
              4'd0:    vpu_op_c = 6'd3; // VOP_AND
              4'd1:    vpu_op_c = 6'd4; // VOP_OR
              4'd2:    vpu_op_c = 6'd5; // VOP_XOR
              4'd4:    vpu_op_c = 6'd6; // VOP_ANDN
              default: begin vpu_op_c = 6'd7; vpu_need_vs1_c = 1'b0; end // VOP_NOT
            endcase
          end
          5'd7: begin // F_MINMAX
            vpu_op_c = 6'd13 + {4'd0, c_op_q[1:0]};
          end
          5'd8: begin // F_CMP (RMW mask chunk at start of each CP_BEAT_MASK_W block)
            vpu_op_c      = 6'd17 + {3'd0, c_op_q[2:0]};
            vpu_need_vd_c = (c_elem_base_c[CP_BEAT_MASK_LOG2-1:0] == '0);
          end
          5'd9: begin // F_SAT (vsaddu..vssub, vaaddu..vasub)
            vpu_op_c = 6'd25 + {3'd0, c_op_q[2:0]};
          end
          default: vpu_op_c = 6'd0;
        endcase
      end
    end

    // ========================================================================
    // Compact 1-Element Auxiliary Micro-Engine Decode & Datapath (Path 2)
    // Covers: Int F_WIDE/NARROW/MASKLOG/MASKPFX/SLIDE/GATHER/COMPRESS/REDUCE/REDWIDE,
    //         FP F_REDSUM/REDMINMAX/REDWIDE, FP F_MISC scalar moves/slides, FP F_WIDEARITH.w
    // Zero extra multipliers or FPUs (reuses u_vpu_pipe128 for FP reductions & .w!).
    // ========================================================================
    logic signed [3:0] ca_lmul_c;
    logic [2:0]        ca_sew_l_c, ca_src1_sew_c, ca_src2_sew_c, ca_dst_sew_c;
    logic [3:0]        ca_src1_lmul_c, ca_src2_lmul_c, ca_dst_lmul_c;
    logic [VL_W-1:0]   ca_vlmax_c, ca_red_tail_end_c;
    logic [63:0]       ca_mask1_c, ca_mask2_c, ca_ones_c, ca_eff_scalar_c;
    logic              ca_is_int_wide_c, ca_is_int_nar_c, ca_is_masklog_c, ca_is_maskpfx_c;
    logic              ca_is_slide_c, ca_is_gather_c, ca_is_compress_c;
    logic              ca_is_int_red_c, ca_is_int_redwide_c;
    logic              ca_is_fp_redsum_c, ca_is_fp_redmm_c, ca_is_fp_redwide_c;
    logic              ca_is_fp_mvsf_c, ca_is_fp_mvfs_c, ca_is_fp_s1up_c, ca_is_fp_s1dn_c;
    logic              ca_is_fp_wa_w_c;
    logic              ca_is_red_c, ca_is_redwide_c, ca_is_mask_dst_c, ca_use_vpu_fp_c;
    logic              ca_need_vs1_c;
    logic [5:0]        ca_vpu_fp_op_c;
    logic [IDX_W-1:0]  ca_src1_elem_c, ca_src2_elem_c, ca_wr_elem_c;
    logic [63:0]       ca_rd2_full_c;
    logic              ca_slideup_skip_c, ca_rd2_oob_zero_c, ca_slide1_scalar_c;
    logic [63:0]       ca_int_res_c;
    logic              ca_int_mres_c, ca_int_sat_c, ca_int_pfx_c;

    assign ca_is_int_wide_c    = !c_fp_q && (c_family_q == 5'd1);
    assign ca_is_int_nar_c     = !c_fp_q && (c_family_q == 5'd5);
    assign ca_is_masklog_c     = !c_fp_q && (c_family_q == 5'd10);
    assign ca_is_maskpfx_c     = !c_fp_q && (c_family_q == 5'd11);
    assign ca_is_slide_c       = !c_fp_q && (c_family_q == 5'd12);
    assign ca_is_gather_c      = !c_fp_q && (c_family_q == 5'd13);
    assign ca_is_compress_c    = !c_fp_q && (c_family_q == 5'd14);
    assign ca_is_int_red_c     = !c_fp_q && (c_family_q == 5'd15);
    assign ca_is_int_redwide_c = !c_fp_q && (c_family_q == 5'd16);
    assign ca_is_fp_redsum_c   =  c_fp_q && (c_family_q == 5'd7);
    assign ca_is_fp_redmm_c    =  c_fp_q && (c_family_q == 5'd8);
    assign ca_is_fp_redwide_c  =  c_fp_q && (c_family_q == 5'd9);
    assign ca_is_fp_mvsf_c     =  c_fp_q && (c_family_q == 5'd13) && (c_op_q == 4'd3);
    assign ca_is_fp_mvfs_c     =  c_fp_q && (c_family_q == 5'd13) && (c_op_q == 4'd4);
    assign ca_is_fp_s1up_c     =  c_fp_q && (c_family_q == 5'd13) && (c_op_q == 4'd7);
    assign ca_is_fp_s1dn_c     =  c_fp_q && (c_family_q == 5'd13) && (c_op_q == 4'd8);
    assign ca_is_fp_wa_w_c     =  c_fp_q && (c_family_q == 5'd14) && ((c_op_q == 4'd3) || (c_op_q == 4'd4));

    assign ca_is_redwide_c     = ca_is_int_redwide_c || ca_is_fp_redwide_c;
    assign ca_is_red_c         = ca_is_int_red_c || ca_is_int_redwide_c ||
                                 ca_is_fp_redsum_c || ca_is_fp_redmm_c || ca_is_fp_redwide_c;
    assign ca_is_mask_dst_c    = ca_is_masklog_c || ca_is_maskpfx_c;
    assign ca_use_vpu_fp_c     = ca_is_fp_redsum_c || ca_is_fp_redmm_c ||
                                 ca_is_fp_redwide_c || ca_is_fp_wa_w_c;

    function automatic logic [63:0] ca_sext_sew(input logic [63:0] v, input logic [1:0] sw);
      unique case (sw)
        2'd0: ca_sext_sew = {{56{v[7]}},  v[7:0]};
        2'd1: ca_sext_sew = {{48{v[15]}}, v[15:0]};
        2'd2: ca_sext_sew = {{32{v[31]}}, v[31:0]};
        2'd3: ca_sext_sew = v;
      endcase
    endfunction

    function automatic logic [63:0] ca_sext_2sew(input logic [63:0] v, input logic [1:0] sw);
      unique case (sw)
        2'd0:    ca_sext_2sew = {{48{v[15]}}, v[15:0]};
        2'd1:    ca_sext_2sew = {{32{v[31]}}, v[31:0]};
        default: ca_sext_2sew = v;
      endcase
    endfunction

    always_comb begin : compact_aux_geom
      int signed vlog_v;
      logic [63:0] ca_cur64_v, ca_vlmax64_v;
      ca_sew_l_c = {1'b0, c_sew_q} + 3'd3;
      case (c_lmul_enc_q)
        3'd0:    ca_lmul_c = 4'sd0;
        3'd1:    ca_lmul_c = 4'sd1;
        3'd2:    ca_lmul_c = 4'sd2;
        3'd3:    ca_lmul_c = 4'sd3;
        3'd5:    ca_lmul_c = -4'sd3;
        3'd6:    ca_lmul_c = -4'sd2;
        3'd7:    ca_lmul_c = -4'sd1;
        default: ca_lmul_c = 4'sd0;
      endcase
      vlog_v = int'(VLEN_LOG2) + int'(ca_lmul_c) - int'(ca_sew_l_c);
      if (vlog_v >= int'(VLEN_LOG2)) ca_vlmax_c = VL_W'(VLEN);
      else if (vlog_v >= 0)          ca_vlmax_c = VL_W'(1) << vlog_v[3:0];
      else                           ca_vlmax_c = '0;

      ca_cur64_v   = {{(64-VL_W){1'b0}}, ca_cur_q};
      ca_vlmax64_v = {{(64-VL_W){1'b0}}, ca_vlmax_c};

      unique case (c_sew_q)
        2'd0: begin ca_mask1_c = 64'h0000_0000_0000_00FF; ca_mask2_c = 64'h0000_0000_0000_FFFF; end
        2'd1: begin ca_mask1_c = 64'h0000_0000_0000_FFFF; ca_mask2_c = 64'h0000_0000_FFFF_FFFF; end
        2'd2: begin ca_mask1_c = 64'h0000_0000_FFFF_FFFF; ca_mask2_c = 64'hFFFF_FFFF_FFFF_FFFF; end
        2'd3: begin ca_mask1_c = 64'hFFFF_FFFF_FFFF_FFFF; ca_mask2_c = 64'hFFFF_FFFF_FFFF_FFFF; end
      endcase

      ca_src1_sew_c  = ca_sew_l_c;
      ca_src1_lmul_c = 4'(ca_lmul_c);
      ca_src2_sew_c  = ca_sew_l_c;
      ca_src2_lmul_c = 4'(ca_lmul_c);
      ca_dst_sew_c   = ca_sew_l_c;
      ca_dst_lmul_c  = 4'(ca_lmul_c);

      if (ca_is_mask_dst_c) begin
        ca_dst_sew_c   = 3'd3;
        ca_dst_lmul_c  = 4'd0;
        ca_src2_sew_c  = 3'd3;
        ca_src2_lmul_c = 4'd0;
      end
      if (ca_is_masklog_c) begin
        ca_src1_sew_c  = 3'd3;
        ca_src1_lmul_c = 4'd0;
      end
      if (ca_is_int_nar_c || ca_is_fp_wa_w_c ||
          (ca_is_int_wide_c && (c_op_q >= 4'd5) && (c_op_q <= 4'd8))) begin
        ca_src2_sew_c  = ca_sew_l_c + 3'd1;
        ca_src2_lmul_c = 4'(ca_lmul_c + 4'sd1);
      end
      if (ca_is_int_wide_c || ca_is_fp_wa_w_c || ca_is_redwide_c) begin
        ca_dst_sew_c  = ca_sew_l_c + 3'd1;
        ca_dst_lmul_c = 4'(ca_lmul_c + 4'sd1);
      end
      if (ca_is_red_c) begin
        ca_src1_sew_c  = ca_is_redwide_c ? (ca_sew_l_c + 3'd1) : ca_sew_l_c;
        ca_src1_lmul_c = 4'd0;
        ca_dst_lmul_c  = 4'd0;
      end
      if (ca_is_fp_mvsf_c || ca_is_fp_mvfs_c) begin
        ca_src2_lmul_c = 4'd0;
        ca_dst_lmul_c  = 4'd0;
      end

      unique case (ca_dst_sew_c)
        3'd3:    begin ca_ones_c = 64'h0000_0000_0000_00FF; ca_red_tail_end_c = VL_W'(VLEN / 8);  end
        3'd4:    begin ca_ones_c = 64'h0000_0000_0000_FFFF; ca_red_tail_end_c = VL_W'(VLEN / 16); end
        3'd5:    begin ca_ones_c = 64'h0000_0000_FFFF_FFFF; ca_red_tail_end_c = VL_W'(VLEN / 32); end
        default: begin ca_ones_c = 64'hFFFF_FFFF_FFFF_FFFF; ca_red_tail_end_c = VL_W'(VLEN / 64); end
      endcase

      ca_eff_scalar_c = c_fp_q ? (fp_box_scalar_c & ca_mask1_c) : (c_scalar_q & ca_mask1_c);
      ca_need_vs1_c   = ca_is_masklog_c ||
                        ((c_form_q == 2'd0) &&
                         (ca_is_int_wide_c || ca_is_int_nar_c || ca_is_gather_c || ca_is_fp_wa_w_c));
      ca_src1_elem_c  = ca_is_masklog_c ? {3'd0, ca_cur_q[IDX_W-1:3]} : ca_cur_q[IDX_W-1:0];

      // Compute source element index for vs2 (slide / gather / mask / direct)
      ca_slideup_skip_c  = 1'b0;
      ca_rd2_oob_zero_c  = 1'b0;
      ca_slide1_scalar_c = 1'b0;
      ca_rd2_full_c      = ca_cur64_v;
      if (ca_is_mask_dst_c) begin
        ca_rd2_full_c = {{(64-(IDX_W-3)){1'b0}}, ca_cur_q[IDX_W-1:3]};
      end else if (ca_is_fp_mvfs_c) begin
        ca_rd2_full_c = 64'd0;
      end else if (ca_is_slide_c) begin
        case (c_op_q)
          4'd0: begin // vslideup
            if (ca_cur64_v < c_scalar_q) begin
              ca_slideup_skip_c = 1'b1;
              ca_rd2_full_c     = 64'd0;
            end else begin
              ca_rd2_full_c     = ca_cur64_v - c_scalar_q;
            end
          end
          4'd1: begin // vslidedown
            ca_rd2_full_c = ca_cur64_v + c_scalar_q;
            if (ca_rd2_full_c >= ca_vlmax64_v) ca_rd2_oob_zero_c = 1'b1;
          end
          4'd2: begin // vslide1up
            if (ca_cur_q == '0) begin
              ca_slide1_scalar_c = 1'b1;
              ca_rd2_full_c      = 64'd0;
            end else begin
              ca_rd2_full_c      = ca_cur64_v - 64'd1;
            end
          end
          default: begin // vslide1down
            if ((ca_cur_q + VL_W'(1)) == c_vl_q) begin
              ca_slide1_scalar_c = 1'b1;
              ca_rd2_full_c      = 64'd0;
            end else begin
              ca_rd2_full_c      = ca_cur64_v + 64'd1;
            end
          end
        endcase
      end else if (ca_is_fp_s1up_c) begin
        if (ca_cur_q == '0) begin
          ca_slide1_scalar_c = 1'b1;
          ca_rd2_full_c      = 64'd0;
        end else begin
          ca_rd2_full_c      = ca_cur64_v - 64'd1;
        end
      end else if (ca_is_fp_s1dn_c) begin
        if ((ca_cur_q + VL_W'(1)) == c_vl_q) begin
          ca_slide1_scalar_c = 1'b1;
          ca_rd2_full_c      = 64'd0;
        end else begin
          ca_rd2_full_c      = ca_cur64_v + 64'd1;
        end
      end else if (ca_is_gather_c) begin
        ca_rd2_full_c = (c_form_q == 2'd0) ? (c_vs1_d_q[63:0] & ca_mask1_c) : c_scalar_q;
        if (ca_rd2_full_c >= ca_vlmax64_v) ca_rd2_oob_zero_c = 1'b1;
      end
      ca_src2_elem_c = ca_rd2_full_c[IDX_W-1:0];

      if (ca_is_mask_dst_c) begin
        ca_wr_elem_c = {3'd0, ca_cur_q[IDX_W-1:3]};
      end else if (ca_is_compress_c && !ca_comp_fill_q) begin
        ca_wr_elem_c = ca_cnt_q[IDX_W-1:0];
      end else begin
        ca_wr_elem_c = ca_cur_q[IDX_W-1:0];
      end

      // FP micro-op selection for u_vpu_pipe128 reuse in Path 2
      if (ca_is_fp_redsum_c)       ca_vpu_fp_op_c = 6'd0;  // VFOP_ADD
      else if (ca_is_fp_redmm_c)   ca_vpu_fp_op_c = (c_op_q == 4'd0) ? 6'd7 : 6'd8; // VFOP_MIN/MAX
      else if (ca_is_fp_redwide_c) ca_vpu_fp_op_c = 6'd41; // VFOP_WFADD (.w acc + narrow)
      else                         ca_vpu_fp_op_c = (c_op_q == 4'd3) ? 6'd41 : 6'd42; // vfwadd.w / vfwsub.w
    end

    // Compact 1-element integer auxiliary ALU (zero multipliers; ~2 kGE)
    always_comb begin : compact_aux_alu
      logic [63:0] op_a, op_b, au, bu, bu2, as, bs, bs2, acc_u, acc_s, acc_u2, acc_s2;
      logic [5:0]  sh_2w;
      logic        bbit, abit;
      logic [64:0] base65, rnd65, hi65, lo65;
      logic [63:0] raw64, below_m, below2_m;
      logic        vdm1, vd_b, below_nz, below2_nz, r_bit;

      op_a   = (c_form_q == 2'd0) ? c_vs1_d_q[63:0] : c_scalar_q;
      op_b   = c_vs2_d_q[63:0];
      au     = op_a & ca_mask1_c;
      bu     = op_b & ca_mask1_c;
      bu2    = op_b & ca_mask2_c;
      as     = ca_sext_sew(op_a, c_sew_q);
      bs     = ca_sext_sew(op_b, c_sew_q);
      bs2    = ca_sext_2sew(op_b, c_sew_q);
      acc_u  = c_res_d_q[63:0] & ca_mask1_c;
      acc_s  = ca_sext_sew(c_res_d_q[63:0], c_sew_q);
      acc_u2 = c_res_d_q[63:0] & ca_mask2_c;
      acc_s2 = ca_sext_2sew(c_res_d_q[63:0], c_sew_q);

      unique case (c_sew_q)
        2'd0:    sh_2w = {2'd0, op_a[3:0]};
        2'd1:    sh_2w = {1'b0, op_a[4:0]};
        default: sh_2w = op_a[5:0];
      endcase

      bbit = op_b[{3'd0, ca_cur_q[2:0]}];
      abit = op_a[{3'd0, ca_cur_q[2:0]}];

      ca_int_res_c  = bu;
      ca_int_mres_c = 1'b0;
      ca_int_sat_c  = 1'b0;
      ca_int_pfx_c  = ca_pfx_q;
      base65        = 65'd0;
      rnd65         = 65'd0;
      hi65          = 65'd0;
      lo65          = 65'd0;
      raw64         = 64'd0;
      below_m       = 64'd0;
      below2_m      = 64'd0;
      vdm1          = 1'b0;
      vd_b          = 1'b0;
      below_nz      = 1'b0;
      below2_nz     = 1'b0;
      r_bit         = 1'b0;

      if (ca_is_int_wide_c) begin
        case (c_op_q)
          4'd0:    ca_int_res_c = (bu  + au) & ca_mask2_c;  // vwaddu
          4'd1:    ca_int_res_c = (bs  + as) & ca_mask2_c;  // vwadd
          4'd2:    ca_int_res_c = (bu  - au) & ca_mask2_c;  // vwsubu
          4'd3:    ca_int_res_c = (bs  - as) & ca_mask2_c;  // vwsub
          4'd4:    ca_int_res_c = (bu << sh_2w) & ca_mask2_c; // vwsll (Zvbb)
          4'd5:    ca_int_res_c = (bu2 + au) & ca_mask2_c;  // vwaddu.w
          4'd6:    ca_int_res_c = (bs2 + as) & ca_mask2_c;  // vwadd.w
          4'd7:    ca_int_res_c = (bu2 - au) & ca_mask2_c;  // vwsubu.w
          default: ca_int_res_c = (bs2 - as) & ca_mask2_c;  // vwsub.w
        endcase
      end else if (ca_is_int_nar_c) begin
        case (c_op_q)
          4'd0: ca_int_res_c = (bu2 >> sh_2w) & ca_mask1_c; // vnsrl
          4'd1: ca_int_res_c = ($unsigned($signed(bs2) >>> sh_2w)) & ca_mask1_c; // vnsra
          4'd2: begin // vnclipu
            raw64     = bu2;
            base65    = {1'b0, (raw64 >> sh_2w)};
            vdm1      = (sh_2w >= 6'd1) ? raw64[sh_2w - 6'd1] : 1'b0;
            vd_b      = raw64[sh_2w];
            below_m   = (sh_2w >= 6'd1) ? ((64'd1 << sh_2w) - 64'd1) : 64'd0;
            below2_m  = (sh_2w >= 6'd2) ? ((64'd1 << (sh_2w - 6'd1)) - 64'd1) : 64'd0;
            below_nz  = |(raw64 & below_m);
            below2_nz = |(raw64 & below2_m);
            unique case (c_vxrm_q)
              2'd0: r_bit = vdm1;
              2'd1: r_bit = vdm1 & (below2_nz | vd_b);
              2'd2: r_bit = 1'b0;
              2'd3: r_bit = (~vd_b) & below_nz;
            endcase
            rnd65 = base65 + {64'd0, r_bit};
            if (rnd65 > {1'b0, ca_mask1_c}) begin
              ca_int_sat_c = 1'b1;
              ca_int_res_c = ca_mask1_c;
            end else begin
              ca_int_res_c = rnd65[63:0] & ca_mask1_c;
            end
          end
          default: begin // vnclip
            raw64     = bs2;
            base65    = $unsigned($signed({bs2[63], bs2}) >>> sh_2w);
            vdm1      = (sh_2w >= 6'd1) ? raw64[sh_2w - 6'd1] : 1'b0;
            vd_b      = raw64[sh_2w];
            below_m   = (sh_2w >= 6'd1) ? ((64'd1 << sh_2w) - 64'd1) : 64'd0;
            below2_m  = (sh_2w >= 6'd2) ? ((64'd1 << (sh_2w - 6'd1)) - 64'd1) : 64'd0;
            below_nz  = |(raw64 & below_m);
            below2_nz = |(raw64 & below2_m);
            unique case (c_vxrm_q)
              2'd0: r_bit = vdm1;
              2'd1: r_bit = vdm1 & (below2_nz | vd_b);
              2'd2: r_bit = 1'b0;
              2'd3: r_bit = (~vd_b) & below_nz;
            endcase
            rnd65 = base65 + {64'd0, r_bit};
            hi65  = {1'b0, (ca_mask1_c >> 1)};
            lo65  = ~hi65;
            if ($signed(rnd65) > $signed(hi65)) begin
              ca_int_sat_c = 1'b1;
              ca_int_res_c = hi65[63:0];
            end else if ($signed(rnd65) < $signed(lo65)) begin
              ca_int_sat_c = 1'b1;
              ca_int_res_c = lo65[63:0] & ca_mask1_c;
            end else begin
              ca_int_res_c = rnd65[63:0] & ca_mask1_c;
            end
          end
        endcase
      end else if (ca_is_masklog_c) begin
        case (c_op_q)
          4'd0:    ca_int_mres_c =   bbit & abit;    // vmand
          4'd1:    ca_int_mres_c = ~(bbit & abit);   // vmnand
          4'd2:    ca_int_mres_c =   bbit | abit;    // vmor
          4'd3:    ca_int_mres_c = ~(bbit | abit);   // vmnor
          4'd4:    ca_int_mres_c =   bbit ^ abit;    // vmxor
          4'd5:    ca_int_mres_c = ~(bbit ^ abit);   // vmxnor
          4'd6:    ca_int_mres_c =   bbit & (~abit); // vmandn
          default: ca_int_mres_c =   bbit | (~abit); // vmorn
        endcase
      end else if (ca_is_maskpfx_c) begin
        case (c_op_q)
          4'd0:    ca_int_mres_c = ~(ca_pfx_q | bbit); // vmsbf
          4'd1:    ca_int_mres_c = ~ca_pfx_q;          // vmsif
          default: ca_int_mres_c = bbit & (~ca_pfx_q); // vmsof
        endcase
        ca_int_pfx_c = ca_pfx_q | bbit;
      end else if (ca_is_slide_c || ca_is_fp_s1up_c || ca_is_fp_s1dn_c) begin
        ca_int_res_c = ca_slide1_scalar_c ? ca_eff_scalar_c : (ca_rd2_oob_zero_c ? 64'd0 : bu);
      end else if (ca_is_gather_c) begin
        ca_int_res_c = ca_rd2_oob_zero_c ? 64'd0 : bu;
      end else if (ca_is_compress_c) begin
        ca_int_res_c = bu;
      end else if (ca_is_int_red_c) begin
        case (c_op_q)
          4'd0:    ca_int_res_c = (acc_u + bu) & ca_mask1_c;                           // vredsum
          4'd1:    ca_int_res_c = (acc_u >= bu) ? acc_u : bu;                          // vredmaxu
          4'd2:    ca_int_res_c = ($signed(acc_s) >= $signed(bs)) ? acc_u : bu;        // vredmax
          4'd3:    ca_int_res_c = (acc_u <= bu) ? acc_u : bu;                          // vredminu
          4'd4:    ca_int_res_c = ($signed(acc_s) <= $signed(bs)) ? acc_u : bu;        // vredmin
          4'd5:    ca_int_res_c = (acc_u & bu) & ca_mask1_c;                           // vredand
          4'd6:    ca_int_res_c = (acc_u | bu) & ca_mask1_c;                           // vredor
          default: ca_int_res_c = (acc_u ^ bu) & ca_mask1_c;                           // vredxor
        endcase
      end else if (ca_is_int_redwide_c) begin
        ca_int_res_c = (c_op_q == 4'd0)
                       ? ((acc_u2 + bu) & ca_mask2_c)
                       : ((acc_s2 + bs) & ca_mask2_c);
      end
    end

    // Instantiate the compact pipelined 1x/2x128-bit VPU (external operand stream)
    logic                      vpu_req_valid_c, vpu_req_ready_c;
    logic                      vpu_req_is_fp_c, vpu_req_mask_en_c;
    logic [5:0]                vpu_req_op_c;
    logic [1:0]                vpu_req_form_c;
    logic [VL_W-1:0]           vpu_req_vl_c;
    logic [IDX_W-1:0]          vpu_req_vstart_c, vpu_req_ebase_c;
    logic [63:0]               vpu_req_scalar_c;
    logic                      vpu_rsp_valid_c, vpu_rsp_is_mask_c, vpu_rsp_vxsat_c, vpu_rsp_illegal_c, vpu_fp64_trap_c;
    logic [CP_DATA_W-1:0]      vpu_vs2_in_c, vpu_vs1_in_c, vpu_vd_in_c, vpu_rsp_data_c;
    logic [CP_MASK_W-1:0]      vpu_mask_in_c, vpu_rsp_mask_c;
    logic [CP_BEAT_MASK_W-1:0] vpu_rsp_mask_packed_c;
    logic [4:0]                vpu_rsp_fflags_c;
    logic [31:0]               vpu_fpu_issues_c;
    logic [7:0]                vpu_fpu_lat_c;

    // Pack contiguous beat mask into per-lane [15:0] / [31:16] slices for u_vpu_pipe128
    function automatic logic [31:0] pack_2lane_mask(
        input logic [31:0] m_flat,
        input logic [1:0]  sew_i,
        input logic        is_fp_wn_i
    );
      logic [15:0] l0, l1;
      l0 = m_flat[15:0];
      if (is_fp_wn_i) begin
        // Widening/narrowing FP: SEW=1 -> 4 elems/lane; SEW=2 -> 2 elems/lane
        l1 = (sew_i == 2'd1) ? {12'd0, m_flat[7:4]} : {14'd0, m_flat[3:2]};
      end else begin
        unique case (sew_i)
          2'd0: l1 = m_flat[31:16];
          2'd1: l1 = {8'd0,  m_flat[15:8]};
          2'd2: l1 = {12'd0, m_flat[7:4]};
          2'd3: l1 = {14'd0, m_flat[3:2]};
        endcase
      end
      return {l1, l0};
    endfunction

    // Pack/unpack helpers specialized via generate to avoid static OOB slices at CP_BEAT_W=128
    logic [CP_BEAT_W-1:0]      cp_cmp_vd_c, cp_fpw_vs2_c, cp_fpw_vs1_c, cp_fpn_vd_c;
    logic [CP_BEAT_MASK_W-1:0] cp_cmp_old_c, cp_msk_in_packed_c;
    assign cp_cmp_old_c = c_res_mask_acc_q >> c_elem_base_c[CP_BEAT_MASK_LOG2-1:0];

    if (CP_BEAT_W == 256) begin : g_cp_beat256
      always_comb begin : p_cp_pack256
        logic [31:0] cmp_32_v, msk_raw_v, msk_32_v;
        cmp_32_v              = pack_2lane_mask(cp_cmp_old_c, c_sew_q, 1'b0);
        cp_cmp_vd_c           = 256'd0;
        cp_cmp_vd_c[15:0]     = cmp_32_v[15:0];
        cp_cmp_vd_c[143:128]  = cmp_32_v[31:16];

        cp_fpw_vs2_c          = 256'd0;
        cp_fpw_vs1_c          = 256'd0;
        cp_fpw_vs2_c[63:0]    = c_wphase_q ? c_vs2_d_q[191:128] : c_vs2_d_q[63:0];
        cp_fpw_vs2_c[191:128] = c_wphase_q ? c_vs2_d_q[255:192] : c_vs2_d_q[127:64];
        cp_fpw_vs1_c[63:0]    = c_wphase_q ? c_vs1_d_q[191:128] : c_vs1_d_q[63:0];
        cp_fpw_vs1_c[191:128] = c_wphase_q ? c_vs1_d_q[255:192] : c_vs1_d_q[127:64];

        cp_fpn_vd_c           = 256'd0;
        cp_fpn_vd_c[63:0]     = c_wphase_q ? c_vd_d_q[191:128] : c_vd_d_q[63:0];
        cp_fpn_vd_c[191:128]  = c_wphase_q ? c_vd_d_q[255:192] : c_vd_d_q[127:64];

        msk_raw_v = (c_state_q == CA_EXEC) ? 32'hFFFF_FFFF
                  : ((c_is_fp_wide_c || c_is_fp_nar_c) && c_wphase_q)
                    ? (c_mask_bits_q >> c_half_elems_c[CP_BEAT_MASK_LOG2-1:0])
                    : c_mask_bits_q;
        msk_32_v           = pack_2lane_mask(msk_raw_v, c_sew_q, (c_is_fp_wide_c || c_is_fp_nar_c));
        cp_msk_in_packed_c = msk_32_v;

        unique case (c_sew_q)
          2'd0: vpu_rsp_mask_packed_c = {vpu_rsp_mask_c[31:16], vpu_rsp_mask_c[15:0]};
          2'd1: vpu_rsp_mask_packed_c = {16'd0, vpu_rsp_mask_c[23:16], vpu_rsp_mask_c[7:0]};
          2'd2: vpu_rsp_mask_packed_c = {24'd0, vpu_rsp_mask_c[19:16], vpu_rsp_mask_c[3:0]};
          2'd3: vpu_rsp_mask_packed_c = {28'd0, vpu_rsp_mask_c[17:16], vpu_rsp_mask_c[1:0]};
        endcase
      end
    end else begin : g_cp_beat128
      always_comb begin : p_cp_pack128
        cp_cmp_vd_c           = {112'd0, cp_cmp_old_c[15:0]};
        cp_fpw_vs2_c          = {64'd0, (c_wphase_q ? c_vs2_d_q[127:64] : c_vs2_d_q[63:0])};
        cp_fpw_vs1_c          = {64'd0, (c_wphase_q ? c_vs1_d_q[127:64] : c_vs1_d_q[63:0])};
        cp_fpn_vd_c           = {64'd0, (c_wphase_q ? c_vd_d_q[127:64]  : c_vd_d_q[63:0])};
        cp_msk_in_packed_c    = (c_state_q == CA_EXEC) ? 16'hFFFF
                              : ((c_is_fp_wide_c || c_is_fp_nar_c) && c_wphase_q)
                                ? (c_mask_bits_q >> c_half_elems_c[CP_BEAT_MASK_LOG2-1:0])
                                : c_mask_bits_q;
        vpu_rsp_mask_packed_c = vpu_rsp_mask_c[15:0];
      end
    end

    always_comb begin : compact_vpu_mux
      logic [CP_BEAT_W-1:0] vs2_b_v, vs1_b_v, vd_b_v;

      vpu_req_valid_c   = ((c_state_q == C_VPU_ISS) ||
                           ((c_state_q == CA_EXEC) && ca_use_vpu_fp_c)) && !flush_i;
      vpu_req_is_fp_c   = c_is_fp_merge_mv_c ? 1'b0 : c_fp_q;
      vpu_req_op_c      = vpu_op_c;
      vpu_req_form_c    = c_is_fp_merge_mv_c ? 2'd1 : c_form_q;
      vpu_req_vl_c      = c_is_mulw_c ? VL_W'(VLEN) : c_vl_q;
      vpu_req_vstart_c  = c_is_mulw_c ? '0          : c_vstart_q;
      vpu_req_ebase_c   = c_elem_base_c;
      vpu_req_mask_en_c = c_is_mulw_c ? 1'b0
                        : (c_is_fp_merge_c ? 1'b1 : (c_is_fp_mvvf_c ? 1'b0 : c_mask_q));
      vpu_req_scalar_c  = c_fp_q ? fp_box_scalar_c : c_scalar_q;

      vs2_b_v = c_vs2_d_q;
      vs1_b_v = c_vs1_d_q;
      vd_b_v  = c_vd_d_q;

      if (c_state_q == CA_EXEC) begin
        // Path 2 single-element FP reduction or F_WIDEARITH.w (lane 0 elem 0 only)
        vpu_req_is_fp_c   = 1'b1;
        vpu_req_op_c      = ca_vpu_fp_op_c;
        vpu_req_form_c    = (ca_is_fp_redwide_c || ca_is_fp_wa_w_c) ? 2'd3 : 2'd0;
        vpu_req_vl_c      = VL_W'(1);
        vpu_req_vstart_c  = '0;
        vpu_req_ebase_c   = '0;
        vpu_req_mask_en_c = 1'b0;
        vs2_b_v           = '0;
        vs1_b_v           = '0;
        vd_b_v            = '0;
        if (ca_is_fp_redwide_c) begin
          vs2_b_v[63:0]    = c_res_d_q[63:0];
          vpu_req_scalar_c = {32'hFFFF_FFFF, c_vs2_d_q[31:0]};
        end else if (ca_is_fp_wa_w_c) begin
          vs2_b_v[63:0]    = c_vs2_d_q[63:0];
          vpu_req_scalar_c = (c_form_q == 2'd0)
                             ? {32'hFFFF_FFFF, c_vs1_d_q[31:0]}
                             : fp_box_scalar_c;
        end else begin
          vs2_b_v[63:0]    = c_res_d_q[63:0];
          vs1_b_v[63:0]    = c_vs2_d_q[63:0];
        end
      end else if (c_is_cmp_c) begin
        vd_b_v = cp_cmp_vd_c;
      end else if (c_is_fp_wide_c) begin
        vs2_b_v         = cp_fpw_vs2_c;
        vs1_b_v         = cp_fpw_vs1_c;
        vd_b_v          = c_wphase_q ? c_vd_hi_d_q : c_vd_d_q;
        vpu_req_ebase_c = c_wphase_q ? (c_elem_base_c + c_half_elems_c) : c_elem_base_c;
      end else if (c_is_fp_nar_c) begin
        vs2_b_v         = c_vs2_d_q;
        vd_b_v          = cp_fpn_vd_c;
        vpu_req_ebase_c = c_wphase_q ? (c_elem_base_c + c_half_elems_c) : c_elem_base_c;
      end

      vpu_vs2_in_c  = '0;
      vpu_vs1_in_c  = '0;
      vpu_vd_in_c   = '0;
      vpu_mask_in_c = '0;
      vpu_vs2_in_c[CP_BEAT_W-1:0]       = vs2_b_v;
      vpu_vs1_in_c[CP_BEAT_W-1:0]       = vs1_b_v;
      vpu_vd_in_c[CP_BEAT_W-1:0]        = vd_b_v;
      vpu_mask_in_c[CP_BEAT_MASK_W-1:0] = cp_msk_in_packed_c;
    end

    /* verilator lint_off PINCONNECTEMPTY */
    mosaic_vpu_pipe128 #(
        .VPU_LANES     (COMPACT_VPU_LANES),
        .VLEN          (VLEN),
        .ELEN          (ELEN),
        .INTERNAL_VRF  (1'b0),
        .FAST_DIV_SQRT (1'b0),
        .PIPE_FMA      (1'b1),
        .VEC_FP64_MODE (VEC_FP64_MODE)
    ) u_vpu_pipe128 (
        .clk_i              (clk_i),
        .rst_i              (rst_i),
        .flush_i            (flush_i),
        .req_valid_i        (vpu_req_valid_c),
        .req_ready_o        (vpu_req_ready_c),
        .req_is_fp_i        (vpu_req_is_fp_c),
        .req_is_wasm_i      (1'b0),
        .req_fp_fmt_i       (vpu_fp_fmt_c),
        .req_op_i           (vpu_req_op_c),
        .req_form_i         (vpu_req_form_c),
        .req_vsew_i         ({1'b0, c_sew_q}),
        .req_vta_i          (c_vta_q),
        .req_vma_i          (c_vma_q),
        .req_vxrm_i         (c_vxrm_q),
        .req_frm_i          (c_frm_q),
        .req_vl_i           (vpu_req_vl_c),
        .req_vstart_i       (vpu_req_vstart_c),
        .req_elem_base_i    (vpu_req_ebase_c),
        .req_mask_en_i      (vpu_req_mask_en_c),
        .req_use_vrf_i      (1'b0),
        .req_vd_i           (c_vd_q),
        .req_vs1_i          (c_vs1_q),
        .req_vs2_i          (c_vs2_q),
        .req_scalar_i       (vpu_req_scalar_c),
        .req_vs2_data_i     (vpu_vs2_in_c),
        .req_vs1_data_i     (vpu_vs1_in_c),
        .req_vd_old_data_i  (vpu_vd_in_c),
        .req_mask_i         (vpu_mask_in_c),
        .req_tag_i          (c_epoch_q),
        .vrf_ext_wr_en_i    (1'b0),
        .vrf_ext_wr_addr_i  (5'd0),
        .vrf_ext_wr_data_i  (128'd0),
        .vrf_ext_rd_en_i    (1'b0),
        .vrf_ext_rd_addr_i  (5'd0),
        .vrf_ext_rd_valid_o (),
        .vrf_ext_rd_data_o  (),
        .rsp_valid_o        (vpu_rsp_valid_c),
        .rsp_ready_i        (1'b1),
        .rsp_data_o         (vpu_rsp_data_c),
        .rsp_mask_o         (vpu_rsp_mask_c),
        .rsp_is_mask_o      (vpu_rsp_is_mask_c),
        .rsp_fflags_o       (vpu_rsp_fflags_c),
        .rsp_vxsat_o        (vpu_rsp_vxsat_c),
        .rsp_illegal_o      (vpu_rsp_illegal_c),
        .fp64_trap_o        (vpu_fp64_trap_c),
        .rsp_tag_o          (),
        .rsp_vd_o           (),
        .o_busy_o           (),
        .o_issue_cnt_o      (),
        .o_retire_cnt_o     (),
        .o_fpu_issue_cnt_o  (vpu_fpu_issues_c),
        .o_fpu_latency_o    (vpu_fpu_lat_c)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // Widening F_MULW interleave + tail/mask/vstart merge (zero extra multipliers)
    logic [2*CP_BEAT_W-1:0] c_mulw_pair_c;
    logic [CP_BEAT_W-1:0]   c_wr_vec_c;
    always_comb begin : compact_mulw_merge
      c_mulw_pair_c = {c_vd_hi_d_q, c_vd_d_q};
      case (c_sew_q)
        2'd0: begin // SEW=8 -> 16 or 32 x 16b
          for (int unsigned e = 0; e < (CP_BEAT_W / 8); e++) begin
            logic [VL_W-1:0] e_idx;
            logic [15:0]     old_e;
            e_idx = {1'b0, c_elem_base_c} + VL_W'(e);
            old_e = c_mulw_pair_c[e*16 +: 16];
            if (e_idx < {1'b0, c_vstart_q})      c_mulw_pair_c[e*16 +: 16] = old_e;
            else if (e_idx >= c_vl_q)            c_mulw_pair_c[e*16 +: 16] = c_vta_q ? 16'hFFFF : old_e;
            else if (c_mask_q && !c_mask_bits_q[e])
                                                 c_mulw_pair_c[e*16 +: 16] = c_vma_q ? 16'hFFFF : old_e;
            else                                 c_mulw_pair_c[e*16 +: 16] = {c_res_hi_q[e*8 +: 8], c_res_d_q[e*8 +: 8]};
          end
        end
        2'd1: begin // SEW=16 -> 8 or 16 x 32b
          for (int unsigned e = 0; e < (CP_BEAT_W / 16); e++) begin
            logic [VL_W-1:0] e_idx;
            logic [31:0]     old_e;
            e_idx = {1'b0, c_elem_base_c} + VL_W'(e);
            old_e = c_mulw_pair_c[e*32 +: 32];
            if (e_idx < {1'b0, c_vstart_q})      c_mulw_pair_c[e*32 +: 32] = old_e;
            else if (e_idx >= c_vl_q)            c_mulw_pair_c[e*32 +: 32] = c_vta_q ? 32'hFFFF_FFFF : old_e;
            else if (c_mask_q && !c_mask_bits_q[e])
                                                 c_mulw_pair_c[e*32 +: 32] = c_vma_q ? 32'hFFFF_FFFF : old_e;
            else                                 c_mulw_pair_c[e*32 +: 32] = {c_res_hi_q[e*16 +: 16], c_res_d_q[e*16 +: 16]};
          end
        end
        2'd2: begin // SEW=32 -> 4 or 8 x 64b
          for (int unsigned e = 0; e < (CP_BEAT_W / 32); e++) begin
            logic [VL_W-1:0] e_idx;
            logic [63:0]     old_e;
            e_idx = {1'b0, c_elem_base_c} + VL_W'(e);
            old_e = c_mulw_pair_c[e*64 +: 64];
            if (e_idx < {1'b0, c_vstart_q})      c_mulw_pair_c[e*64 +: 64] = old_e;
            else if (e_idx >= c_vl_q)            c_mulw_pair_c[e*64 +: 64] = c_vta_q ? 64'hFFFF_FFFF_FFFF_FFFF : old_e;
            else if (c_mask_q && !c_mask_bits_q[e])
                                                 c_mulw_pair_c[e*64 +: 64] = c_vma_q ? 64'hFFFF_FFFF_FFFF_FFFF : old_e;
            else                                 c_mulw_pair_c[e*64 +: 64] = {c_res_hi_q[e*32 +: 32], c_res_d_q[e*32 +: 32]};
          end
        end
        default: ;
      endcase
      if (c_is_mulw_c) begin
        c_wr_vec_c = c_wphase_q ? c_mulw_pair_c[2*CP_BEAT_W-1 : CP_BEAT_W] : c_mulw_pair_c[CP_BEAT_W-1 : 0];
      end else if (c_is_fp_wide_c) begin
        c_wr_vec_c = c_wphase_q ? c_res_hi_q : c_res_d_q;
      end else begin
        c_wr_vec_c = c_res_d_q;
      end
    end

    // External VRF read/write slot-0 driving (universal across S=1..16, Path 1 + Path 2)
    logic             s0_rd_v_c, s0_wr_v_c;
    logic [4:0]       s0_rd_base_c, s0_wr_base_c;
    logic [IDX_W-1:0] s0_rd_elem_c, s0_wr_elem_c;
    logic [2:0]       s0_rd_sew_c, s0_wr_sew_c;
    logic [3:0]       s0_rd_lmul_c, s0_wr_lmul_c;
    logic [15:0]      s0_rd_tag_c;
    logic [63:0]      s0_wr_data_c;
    logic             s0_rd_rsp_ok_c;
    logic [7:0]       ca_byte_rmw_c;

    assign s0_rd_rsp_ok_c = vrf_rd_rsp_valid_i[0] && c_rd_pend_q && !flush_i &&
                            (vrf_rd_rsp_tag_i[0 +: 16] == c_rd_tag_q);
    always_comb begin
      ca_byte_rmw_c                 = c_vd_d_q[7:0];
      ca_byte_rmw_c[ca_cur_q[2:0]]  = ca_mres_q;
    end

    always_comb begin : compact_vrf_drv
      logic [2:0] rd_w_v, rd_vs2_w_v, rd_vd_w_v, wr_w_v;
      logic [2:0] mask_sew_v;
      mask_sew_v   = (CP_BEAT_MASK_W == 32) ? 3'd5 : 3'd4; // SEW=32 (32b) or SEW=16 (16b)
      rd_w_v       = c_word_base_c + {1'b0, c_widx_q};
      rd_vs2_w_v   = (c_is_fp_nar_c ? c_dbl_word_base_c : c_word_base_c) + {1'b0, c_widx_q};
      rd_vd_w_v    = (c_wide_dst_c  ? c_dbl_word_base_c : c_word_base_c) + {1'b0, c_widx_q};
      wr_w_v       = (c_wide_dst_c  ? c_dbl_word_base_c : c_word_base_c) + {1'b0, c_widx_q};

      s0_rd_v_c    = 1'b0;
      s0_rd_base_c = 5'd0;
      s0_rd_elem_c = '0;
      s0_rd_sew_c  = 3'd6; // SEW=64 (2 or 4 x 64b reads = full beat)
      s0_rd_lmul_c = 4'd0;
      s0_rd_tag_c  = {c_epoch_q, c_widx_q, c_wphase_q, c_state_q};

      case (c_state_q)
        C_RD_VS2: begin
          s0_rd_v_c    = !c_rd_pend_q;
          s0_rd_base_c = c_is_fp_nar_c ? (c_vs2_q + c_dbl_vreg_off_c)
                                       : (c_vs2_q + c_vreg_off_c);
          s0_rd_elem_c = IDX_W'(rd_vs2_w_v);
        end
        C_RD_VS1: begin
          s0_rd_v_c    = !c_rd_pend_q;
          s0_rd_base_c = c_vs1_q + c_vreg_off_c;
          s0_rd_elem_c = IDX_W'(rd_w_v);
        end
        C_RD_VD: begin
          s0_rd_v_c    = !c_rd_pend_q;
          if (c_is_cmp_c) begin
            // ARCH-P0-02: Read old 16b/32b mask word from vd (not vd+vreg_off!) for RMW
            s0_rd_base_c = c_vd_q;
            s0_rd_elem_c = IDX_W'(c_elem_base_c >> CP_BEAT_MASK_LOG2);
            s0_rd_sew_c  = mask_sew_v;
          end else begin
            s0_rd_base_c = c_wide_dst_c ? (c_vd_q + c_dbl_vreg_off_c)
                                        : (c_vd_q + c_vreg_off_c);
            s0_rd_elem_c = IDX_W'(rd_vd_w_v);
          end
        end
        C_RD_MASK: begin
          s0_rd_v_c    = !c_rd_pend_q;
          s0_rd_base_c = 5'd0;
          s0_rd_elem_c = IDX_W'(c_elem_base_c >> CP_BEAT_MASK_LOG2);
          s0_rd_sew_c  = mask_sew_v;
        end
        // Path 2 auxiliary reads
        CA_RD_RED0: begin
          s0_rd_v_c    = !c_rd_pend_q;
          s0_rd_base_c = c_vs1_q;
          s0_rd_elem_c = '0;
          s0_rd_sew_c  = ca_src1_sew_c;
          s0_rd_lmul_c = 4'd0;
        end
        CA_RD_MASK: begin
          s0_rd_v_c    = !c_rd_pend_q;
          s0_rd_base_c = ca_is_compress_c ? c_vs1_q : 5'd0;
          s0_rd_elem_c = {3'd0, ca_cur_q[IDX_W-1:3]};
          s0_rd_sew_c  = 3'd3; // SEW=8 mask byte
          s0_rd_lmul_c = 4'd0;
        end
        CA_RD_VS1: begin
          s0_rd_v_c    = !c_rd_pend_q;
          s0_rd_base_c = c_vs1_q;
          s0_rd_elem_c = ca_src1_elem_c;
          s0_rd_sew_c  = ca_src1_sew_c;
          s0_rd_lmul_c = ca_src1_lmul_c;
        end
        CA_RD_VS2: begin
          s0_rd_v_c    = !c_rd_pend_q;
          s0_rd_base_c = c_vs2_q;
          s0_rd_elem_c = ca_src2_elem_c;
          s0_rd_sew_c  = ca_src2_sew_c;
          s0_rd_lmul_c = ca_src2_lmul_c;
        end
        CA_RD_VD: begin
          s0_rd_v_c    = !c_rd_pend_q;
          s0_rd_base_c = c_vd_q;
          s0_rd_elem_c = {3'd0, ca_cur_q[IDX_W-1:3]};
          s0_rd_sew_c  = 3'd3; // SEW=8 mask byte RMW
          s0_rd_lmul_c = 4'd0;
        end
        default: s0_rd_v_c = 1'b0;
      endcase

      s0_wr_v_c    = 1'b0;
      s0_wr_base_c = c_wide_dst_c ? (c_vd_q + c_dbl_vreg_off_c)
                                  : (c_vd_q + c_vreg_off_c);
      s0_wr_elem_c = '0;
      s0_wr_sew_c  = 3'd6;
      s0_wr_lmul_c = 4'd0;
      s0_wr_data_c = c_wr_vec_c[63:0];

      if (c_state_q == C_WR) begin
        s0_wr_v_c = !flush_i;
        if (c_res_is_mask_q) begin
          // ARCH-P0-02: Write accumulated 16b/32b RMW mask word without clobbering lower bits
          s0_wr_base_c = c_vd_q;
          s0_wr_elem_c = IDX_W'(c_elem_base_c >> CP_BEAT_MASK_LOG2);
          s0_wr_sew_c  = mask_sew_v;
          s0_wr_data_c = {{(64-CP_BEAT_MASK_W){1'b0}}, c_res_mask_acc_q};
        end else begin
          s0_wr_elem_c = IDX_W'(wr_w_v);
          s0_wr_data_c = c_wr_vec_c[{c_widx_q[CP_WORD_SHIFT-1:0], 6'd0} +: 64];
        end
      end else if (c_state_q == CA_WR) begin
        s0_wr_v_c    = !flush_i;
        s0_wr_base_c = c_vd_q;
        s0_wr_elem_c = ca_wr_elem_c;
        s0_wr_sew_c  = ca_dst_sew_c;
        s0_wr_lmul_c = ca_dst_lmul_c;
        s0_wr_data_c = ca_is_mask_dst_c ? {56'd0, ca_byte_rmw_c}
                     : (ca_comp_fill_q  ? ca_ones_c : c_res_d_q[63:0]);
      end else if (c_state_q == CA_RED_FIN) begin
        s0_wr_v_c    = !flush_i;
        s0_wr_base_c = c_vd_q;
        s0_wr_elem_c = '0;
        s0_wr_sew_c  = ca_dst_sew_c;
        s0_wr_lmul_c = 4'd0;
        s0_wr_data_c = c_res_d_q[63:0];
      end
    end

    // Drive all S slots cleanly (slot 0 active, slots 1..S-1 tied off)
    always_comb begin : compact_slot_outputs
      pool_vrf_rd_valid   = '0;
      pool_vrf_rd_base    = '0;
      pool_vrf_rd_elem    = '0;
      pool_vrf_rd_sew     = '0;
      pool_vrf_rd_lmul    = '0;
      pool_vrf_rd_tag     = '0;
      pool_vrf_wr_valid   = '0;
      pool_vrf_wr_base    = '0;
      pool_vrf_wr_elem    = '0;
      pool_vrf_wr_sew     = '0;
      pool_vrf_wr_lmul    = '0;
      pool_vrf_wr_data    = '0;
      pool_comp_valid     = '0;
      pool_comp_index     = '0;
      pool_comp_data      = '0;
      pool_comp_gen       = '0;
      pool_comp_rob_index = '0;
      pool_comp_uop_index = '0;
      pool_wave_read_done = '0;
      pool_numeric_req    = '0;
      pool_numeric_rsp    = '0;

      pool_vrf_rd_valid[0]          = s0_rd_v_c && !flush_i;
      pool_vrf_rd_base[4:0]         = s0_rd_base_c;
      pool_vrf_rd_elem[IDX_W-1:0]   = s0_rd_elem_c;
      pool_vrf_rd_sew[2:0]          = s0_rd_sew_c;
      pool_vrf_rd_lmul[3:0]         = s0_rd_lmul_c;
      pool_vrf_rd_tag[15:0]         = s0_rd_tag_c;

      pool_vrf_wr_valid[0]          = s0_wr_v_c;
      pool_vrf_wr_base[4:0]         = s0_wr_base_c;
      pool_vrf_wr_elem[IDX_W-1:0]   = s0_wr_elem_c;
      pool_vrf_wr_sew[2:0]          = s0_wr_sew_c;
      pool_vrf_wr_lmul[3:0]         = s0_wr_lmul_c;
      pool_vrf_wr_data[63:0]        = s0_wr_data_c;

      pool_comp_valid[0]                   = (c_state_q == C_COMP) && !flush_i;
      pool_comp_index[IDX_W-1:0]           = c_elem_base_c;
      pool_comp_data[63:0]                 = c_res_d_q[63:0];
      pool_comp_gen[GEN_W-1:0]             = c_gen_q;
      pool_comp_rob_index[ROB_INDEX_W-1:0] = c_rob_q;
      pool_comp_uop_index[UOP_INDEX_W-1:0] = c_uop_q;

      pool_wave_read_done[0] = (c_state_q >= C_VPU_ISS) && (c_state_q != C_IDLE);
      pool_numeric_req[0]    = c_fp_q && vpu_req_valid_c && vpu_req_ready_c;
      pool_numeric_rsp[0]    = c_fp_q && vpu_rsp_valid_c;
    end

    // ARCH-P2-05: Clamp c_elems_q increment to remaining c_vl_q
    logic [VL_W-1:0] c_elems_clamped_c;
    assign c_elems_clamped_c = (({1'b0, c_elems_q} + {1'b0, c_elems_per_beat_c}) > {1'b0, c_vl_q})
                               ? c_vl_q : (c_elems_q + c_elems_per_beat_c);

    // Silence unused inputs for slots 1..S-1 when S > 1
    /* verilator lint_off UNUSEDSIGNAL */
    logic compact_unused_c;
    assign compact_unused_c = (|cfg_vtype_i[63:8]) ^ (|comp_ready_i) ^
                              (|vrf_rd_gnt_i) ^ (|vrf_rd_rsp_valid_i) ^
                              (|vrf_rd_rsp_tag_i) ^ (|vrf_rd_rsp_data_i) ^
                              (|vrf_wr_gnt_i) ^ (|vpu_rsp_data_c) ^ (|vpu_rsp_mask_c) ^
                              (|ca_rd2_full_c[63:IDX_W]);
    /* verilator lint_on UNUSEDSIGNAL */

    logic [7:0] s0_rd_byte_c;
    assign s0_rd_byte_c = vrf_rd_rsp_data_i[7:0];

    // Compact pool control FSM (cleanly reset)
    always_ff @(posedge clk_i) begin : compact_ctrl_ff
      if (rst_i) begin
        c_state_q         <= C_IDLE;
        c_rd_pend_q       <= 1'b0;
        c_epoch_q         <= 8'd0;
        c_beat_q          <= 6'd0;
        c_beat_end_q      <= 6'd1;
        c_widx_q          <= 2'd0;
        c_wide_two_q      <= 1'b1;
        c_illegal_q       <= 1'b0;
        c_trap_q          <= 1'b0;
        c_sat_q           <= 1'b0;
        c_elems_q         <= '0;
        c_flags_q         <= 5'd0;
        c_arch_q          <= 5'd0;
        c_commit_flags_q  <= 5'd0;
        c_macro_pending_q <= 1'b0;
        c_commit_q        <= 1'b0;
        c_commit_ctr_q    <= 16'd0;
        c_src_rd_ctr_q    <= 32'd0;
        c_last_lat_q      <= 8'd0;
        c_quota_q         <= 5'd1;
        c_res_is_mask_q   <= 1'b0;
        c_wphase_q        <= 1'b0;
        ca_cur_q          <= '0;
        ca_dst_n_q        <= '0;
        ca_cnt_q          <= '0;
        ca_mbit_q         <= 1'b1;
        ca_pfx_q          <= 1'b0;
        ca_mres_q         <= 1'b0;
        ca_comp_fill_q    <= 1'b0;
      end else if (flush_i) begin
        c_state_q         <= C_IDLE;
        c_rd_pend_q       <= 1'b0;
        c_epoch_q         <= c_epoch_q + 8'd1;
        c_widx_q          <= 2'd0;
        c_flags_q         <= 5'd0;
        c_macro_pending_q <= 1'b0;
        c_commit_q        <= 1'b0;
        c_wphase_q        <= 1'b0;
        ca_comp_fill_q    <= 1'b0;
      end else begin
        c_commit_q <= 1'b0;
        if (commit_valid_i && c_macro_pending_q &&
            (c_state_q == C_IDLE || c_state_q == C_FINISH)) begin
          c_arch_q          <= c_arch_q | c_flags_q;
          c_commit_flags_q  <= c_flags_q;
          c_commit_q        <= 1'b1;
          c_commit_ctr_q    <= c_commit_ctr_q + 16'd1;
          c_macro_pending_q <= 1'b0;
          c_flags_q         <= 5'd0;
        end

        if (s0_rd_v_c && vrf_rd_gnt_i[0]) begin
          c_rd_pend_q <= 1'b1;
          if ((c_state_q == C_RD_VS2) || (c_state_q == CA_RD_VS2)) begin
            c_src_rd_ctr_q <= c_src_rd_ctr_q + 32'd1;
          end
        end

        case (c_state_q)
          C_IDLE: begin
            if (pool_exec_valid_c) begin
              c_epoch_q         <= c_epoch_q + 8'd1;
              c_beat_q          <= 6'd0;
              c_beat_end_q      <= in_beat_cnt_c;
              c_widx_q          <= 2'd0;
              c_wide_two_q      <= in_wide_two_c;
              c_illegal_q       <= in_illegal_c;
              c_trap_q          <= 1'b0;
              c_sat_q           <= 1'b0;
              c_elems_q         <= '0;
              c_flags_q         <= 5'd0;
              c_macro_pending_q <= 1'b0;
              c_src_rd_ctr_q    <= 32'd0;
              c_quota_q         <= (quota_i == 5'd0) ? 5'd1 : ((quota_i > 5'(S)) ? 5'(S) : quota_i);
              c_wphase_q        <= 1'b0;
              c_res_is_mask_q   <= 1'b0;
              ca_cur_q          <= '0;
              ca_cnt_q          <= '0;
              ca_mbit_q         <= 1'b1;
              ca_pfx_q          <= 1'b0;
              ca_mres_q         <= 1'b0;
              ca_comp_fill_q    <= 1'b0;
              // ARCH-P0-02: vl==0 or vstart>=vl skips all VRF writes cleanly (RVV §5.3)
              if (in_illegal_c || in_noop_c) begin
                c_state_q <= C_FINISH;
              end else if (in_use_aux_c) begin
                c_state_q <= CA_INIT;
              end else if (exec_fp_i && (exec_family_i == 5'd13) && (exec_op_i == 4'd2)) begin
                // vfmv.v.f does not read vs2
                if (!cfg_vtype_i[6] || (cfg_vstart_i != '0)) c_state_q <= C_RD_VD;
                else                                         c_state_q <= C_VPU_ISS;
              end else begin
                c_state_q <= C_RD_VS2;
              end
            end
          end

          // ----------------------------- Path 1: Parameterized 128b/256b SIMD Pipeline States
          C_RD_VS2: if (s0_rd_rsp_ok_c) begin
            c_rd_pend_q <= 1'b0;
            if (c_widx_q != 2'(CP_BEAT_WORDS - 1)) begin
              c_widx_q <= c_widx_q + 2'd1;
            end else begin
              c_widx_q <= 2'd0;
              if (c_is_fp_nar_c && c_wphase_q) begin
                c_state_q <= C_VPU_ISS;
              end else if (vpu_need_vs1_c) begin
                c_state_q <= C_RD_VS1;
              end else if (vpu_need_vd_c) begin
                c_state_q <= C_RD_VD;
              end else if (vpu_need_mask_c) begin
                c_state_q <= C_RD_MASK;
              end else begin
                c_state_q <= C_VPU_ISS;
              end
            end
          end
          C_RD_VS1: if (s0_rd_rsp_ok_c) begin
            c_rd_pend_q <= 1'b0;
            if (c_widx_q != 2'(CP_BEAT_WORDS - 1)) begin
              c_widx_q <= c_widx_q + 2'd1;
            end else begin
              c_widx_q <= 2'd0;
              if (vpu_need_vd_c)        c_state_q <= C_RD_VD;
              else if (vpu_need_mask_c) c_state_q <= C_RD_MASK;
              else                      c_state_q <= C_VPU_ISS;
            end
          end
          C_RD_VD: if (s0_rd_rsp_ok_c) begin
            c_rd_pend_q <= 1'b0;
            if (c_is_cmp_c) begin
              // Single 16b/32b RMW read for mask-destination compares
              c_widx_q  <= 2'd0;
              c_state_q <= vpu_need_mask_c ? C_RD_MASK : C_VPU_ISS;
            end else if (c_widx_q != 2'(CP_BEAT_WORDS - 1)) begin
              c_widx_q <= c_widx_q + 2'd1;
            end else if (c_wide_two_beats_c && !c_wphase_q) begin
              c_widx_q   <= 2'd0;
              c_wphase_q <= 1'b1;
            end else begin
              c_widx_q   <= 2'd0;
              c_wphase_q <= 1'b0;
              c_state_q  <= vpu_need_mask_c ? C_RD_MASK : C_VPU_ISS;
            end
          end
          C_RD_MASK:   if (s0_rd_rsp_ok_c) begin c_rd_pend_q <= 1'b0; c_state_q <= C_VPU_ISS; end
          C_VPU_ISS:   if (vpu_req_ready_c) begin c_state_q <= C_VPU_WAIT; end
          C_VPU_WAIT:  if (vpu_rsp_valid_c) begin
            c_flags_q       <= c_flags_q | vpu_rsp_fflags_c;
            c_sat_q         <= c_sat_q | vpu_rsp_vxsat_c;
            c_illegal_q     <= c_illegal_q | vpu_rsp_illegal_c;
            c_trap_q        <= c_trap_q | vpu_fp64_trap_c;
            c_res_is_mask_q <= vpu_rsp_is_mask_c;
            c_last_lat_q    <= vpu_fpu_lat_c;
            if (vpu_fp64_trap_c || vpu_rsp_illegal_c) begin
              c_wphase_q <= 1'b0;
              c_state_q  <= C_FINISH;
            end else if ((c_is_mulw_c || (c_is_fp_wide_c && c_wide_two_q)) && !c_wphase_q) begin
              c_wphase_q <= 1'b1;
              c_state_q  <= C_VPU_ISS;
            end else if (c_is_fp_nar_c && c_wide_two_q && !c_wphase_q) begin
              // Phase 1 of FP narrowing reads second wide source beat
              c_wphase_q <= 1'b1;
              c_widx_q   <= 2'd0;
              c_state_q  <= C_RD_VS2;
            end else begin
              c_wphase_q <= 1'b0;
              c_widx_q   <= 2'd0;
              c_elems_q  <= c_elems_clamped_c;
              if (vpu_rsp_is_mask_c && !c_mask_flush_wr_c) begin
                c_state_q <= C_COMP;
              end else begin
                c_state_q <= C_WR;
              end
            end
          end
          C_WR: if (vrf_wr_gnt_i[0]) begin
            if (c_res_is_mask_q) begin
              c_widx_q  <= 2'd0;
              c_state_q <= C_COMP;
            end else if (c_widx_q != 2'(CP_BEAT_WORDS - 1)) begin
              c_widx_q <= c_widx_q + 2'd1;
            end else if (c_wide_two_beats_c && !c_wphase_q) begin
              c_widx_q   <= 2'd0;
              c_wphase_q <= 1'b1;
            end else begin
              c_widx_q   <= 2'd0;
              c_wphase_q <= 1'b0;
              c_state_q  <= C_COMP;
            end
          end
          C_COMP: if (comp_ready_i[0]) begin
            if ((c_beat_q + 6'd1) >= c_beat_end_q) begin
              c_state_q         <= C_FINISH;
              c_macro_pending_q <= c_fp_q && !c_illegal_q;
            end else begin
              c_beat_q <= c_beat_q + 6'd1;
              c_widx_q <= 2'd0;
              if (!vpu_need_vs2_c) begin
                c_state_q <= vpu_need_vd_c ? C_RD_VD : (vpu_need_mask_c ? C_RD_MASK : C_VPU_ISS);
              end else begin
                c_state_q <= C_RD_VS2;
              end
            end
          end

          // ----------------------------- Path 2: Compact 1-Element Aux States
          CA_INIT: begin
            ca_dst_n_q     <= (ca_is_mask_dst_c && (c_vl_q > ca_vlmax_c)) ? c_vl_q : ca_vlmax_c;
            ca_cur_q       <= ca_is_red_c ? {1'b0, c_vstart_q} : '0;
            ca_cnt_q       <= '0;
            ca_pfx_q       <= 1'b0;
            ca_comp_fill_q <= 1'b0;
            c_beat_q       <= c_beat_end_q; // ensures final C_COMP goes straight to C_FINISH
            if (ca_is_red_c) begin
              c_state_q <= CA_RD_RED0;
            end else if (ca_is_fp_mvfs_c) begin
              c_state_q <= CA_RD_VS2;
            end else if (ca_is_fp_mvsf_c) begin
              ca_cur_q  <= '0;
              c_state_q <= CA_WR;
            end else begin
              c_state_q <= CA_STEP;
            end
          end
          CA_RD_RED0: if (s0_rd_rsp_ok_c) begin
            c_rd_pend_q <= 1'b0;
            c_state_q   <= CA_STEP;
          end
          CA_STEP: begin
            if (ca_is_red_c && !ca_comp_fill_q) begin
              if (ca_cur_q >= c_vl_q) begin
                c_state_q <= CA_RED_FIN;
              end else if (c_mask_q) begin
                c_state_q <= CA_RD_MASK;
              end else begin
                ca_mbit_q <= 1'b1;
                c_state_q <= CA_RD_VS2;
              end
            end else if (ca_comp_fill_q) begin
              if (ca_cur_q >= ca_dst_n_q) begin
                c_state_q <= C_COMP;
              end else begin
                c_state_q <= CA_WR;
              end
            end else if (ca_is_compress_c) begin
              if (ca_cur_q >= c_vl_q) begin
                if (c_vta_q && (ca_cnt_q < ca_dst_n_q)) begin
                  ca_comp_fill_q <= 1'b1;
                  ca_cur_q       <= ca_cnt_q;
                  c_state_q      <= CA_STEP;
                end else begin
                  c_state_q <= C_COMP;
                end
              end else if (ca_cur_q < {1'b0, c_vstart_q}) begin
                ca_cur_q <= ca_cur_q + VL_W'(1);
              end else begin
                c_state_q <= CA_RD_MASK;
              end
            end else begin
              if (ca_cur_q >= ca_dst_n_q) begin
                c_state_q <= C_COMP;
              end else if (ca_cur_q >= c_vl_q) begin
                if (!c_vta_q) begin
                  c_state_q <= C_COMP;
                end else if (ca_is_mask_dst_c) begin
                  ca_mres_q <= 1'b1;
                  c_state_q <= CA_RD_VD;
                end else begin
                  c_state_q <= CA_WR;
                end
              end else if (ca_cur_q < {1'b0, c_vstart_q}) begin
                ca_cur_q <= ca_cur_q + VL_W'(1);
              end else if (c_mask_q && !ca_is_masklog_c) begin
                c_state_q <= CA_RD_MASK;
              end else begin
                ca_mbit_q <= 1'b1;
                c_state_q <= CA_PLAN;
              end
            end
          end
          CA_RD_MASK: if (s0_rd_rsp_ok_c) begin
            c_rd_pend_q <= 1'b0;
            ca_mbit_q   <= s0_rd_byte_c[ca_cur_q[2:0]];
            c_state_q   <= CA_PLAN;
          end
          CA_PLAN: begin
            if (ca_is_compress_c) begin
              if (ca_mbit_q) begin
                c_state_q <= CA_RD_VS2;
              end else begin
                ca_cur_q  <= ca_cur_q + VL_W'(1);
                c_state_q <= CA_STEP;
              end
            end else if (ca_is_red_c) begin
              if (ca_mbit_q) begin
                c_state_q <= CA_RD_VS2;
              end else begin
                ca_cur_q  <= ca_cur_q + VL_W'(1);
                c_state_q <= CA_STEP;
              end
            end else if (!ca_mbit_q) begin
              // Masked-off element: zero source accesses; write all-1s iff vma==1 (except vslideup < off)
              if (!c_vma_q || ca_slideup_skip_c) begin
                ca_cur_q  <= ca_cur_q + VL_W'(1);
                c_state_q <= CA_STEP;
              end else if (ca_is_mask_dst_c) begin
                ca_mres_q <= 1'b1;
                c_state_q <= CA_RD_VD;
              end else begin
                c_state_q <= CA_WR;
              end
            end else begin
              // Active element!
              if (ca_slideup_skip_c) begin
                ca_cur_q  <= ca_cur_q + VL_W'(1);
                c_state_q <= CA_STEP;
              end else if (ca_need_vs1_c) begin
                c_state_q <= CA_RD_VS1;
              end else if (ca_rd2_oob_zero_c || ca_slide1_scalar_c) begin
                c_state_q <= CA_EXEC;
              end else begin
                c_state_q <= CA_RD_VS2;
              end
            end
          end
          CA_RD_VS1: if (s0_rd_rsp_ok_c) begin
            c_rd_pend_q <= 1'b0;
            if (ca_is_gather_c && ((vrf_rd_rsp_data_i[63:0] & ca_mask1_c) >= {{(64-VL_W){1'b0}}, ca_vlmax_c})) begin
              c_state_q <= CA_EXEC;
            end else begin
              c_state_q <= CA_RD_VS2;
            end
          end
          CA_RD_VS2: if (s0_rd_rsp_ok_c) begin
            c_rd_pend_q <= 1'b0;
            if (ca_is_fp_mvfs_c) begin
              c_state_q <= C_COMP;
            end else begin
              c_state_q <= CA_EXEC;
            end
          end
          CA_EXEC: begin
            if (ca_use_vpu_fp_c) begin
              if (vpu_req_ready_c) c_state_q <= CA_VPU_WAIT;
            end else begin
              c_sat_q   <= c_sat_q | ca_int_sat_c;
              ca_pfx_q  <= ca_int_pfx_c;
              ca_mres_q <= ca_int_mres_c;
              if (ca_is_red_c) begin
                ca_cur_q  <= ca_cur_q + VL_W'(1);
                c_elems_q <= (c_elems_q < c_vl_q) ? (c_elems_q + VL_W'(1)) : c_vl_q;
                c_state_q <= CA_STEP;
              end else if (ca_is_mask_dst_c) begin
                c_state_q <= CA_RD_VD;
              end else begin
                c_state_q <= CA_WR;
              end
            end
          end
          CA_VPU_WAIT: if (vpu_rsp_valid_c) begin
            c_flags_q    <= c_flags_q | vpu_rsp_fflags_c;
            c_illegal_q  <= c_illegal_q | vpu_rsp_illegal_c;
            c_trap_q     <= c_trap_q | vpu_fp64_trap_c;
            c_last_lat_q <= vpu_fpu_lat_c;
            if (vpu_fp64_trap_c || vpu_rsp_illegal_c) begin
              c_state_q <= C_FINISH;
            end else if (ca_is_red_c) begin
              ca_cur_q  <= ca_cur_q + VL_W'(1);
              c_elems_q <= (c_elems_q < c_vl_q) ? (c_elems_q + VL_W'(1)) : c_vl_q;
              c_state_q <= CA_STEP;
            end else begin
              c_state_q <= CA_WR;
            end
          end
          CA_RD_VD: if (s0_rd_rsp_ok_c) begin
            c_rd_pend_q <= 1'b0;
            c_state_q   <= CA_WR;
          end
          CA_WR: if (vrf_wr_gnt_i[0]) begin
            if (ca_is_fp_mvsf_c && !ca_comp_fill_q) begin
              c_elems_q <= VL_W'(1);
              if (c_vta_q && (ca_red_tail_end_c > VL_W'(1))) begin
                ca_comp_fill_q <= 1'b1;
                ca_cur_q       <= VL_W'(1);
                ca_dst_n_q     <= ca_red_tail_end_c;
                c_state_q      <= CA_STEP;
              end else begin
                c_state_q <= C_COMP;
              end
            end else begin
              if (ca_is_compress_c && !ca_comp_fill_q) begin
                ca_cnt_q <= ca_cnt_q + VL_W'(1);
              end
              if (!ca_comp_fill_q && (ca_cur_q < c_vl_q)) begin
                c_elems_q <= (c_elems_q < c_vl_q) ? (c_elems_q + VL_W'(1)) : c_vl_q;
              end
              ca_cur_q  <= ca_cur_q + VL_W'(1);
              c_state_q <= CA_STEP;
            end
          end
          CA_RED_FIN: if (vrf_wr_gnt_i[0]) begin
            if (c_vta_q && (ca_red_tail_end_c > VL_W'(1))) begin
              ca_comp_fill_q <= 1'b1;
              ca_cur_q       <= VL_W'(1);
              ca_dst_n_q     <= ca_red_tail_end_c;
              c_state_q      <= CA_STEP;
            end else begin
              c_state_q <= C_COMP;
            end
          end

          C_FINISH: c_state_q <= C_IDLE;
          default:  c_state_q <= C_IDLE;
        endcase
      end
    end

    // Narrowing FP response capture helper (generate-specialized for CP_BEAT_W=128 vs 256)
    logic [CP_BEAT_W-1:0] cp_nar_next_res_c;
    if (CP_BEAT_W == 256) begin : g_cp_nar256
      always_comb begin : p_cp_nar256
        cp_nar_next_res_c = c_res_d_q;
        if (c_wphase_q) begin
          cp_nar_next_res_c[255:128] = {vpu_rsp_data_c[191:128], vpu_rsp_data_c[63:0]};
        end else begin
          cp_nar_next_res_c[127:0]   = {vpu_rsp_data_c[191:128], vpu_rsp_data_c[63:0]};
          if (!c_wide_two_q) begin
            cp_nar_next_res_c[255:128] = c_vta_q ? 128'hFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF
                                                 : c_vd_d_q[255:128];
          end
        end
      end
    end else begin : g_cp_nar128
      always_comb begin : p_cp_nar128
        cp_nar_next_res_c = c_res_d_q;
        if (c_wphase_q) begin
          cp_nar_next_res_c[127:64] = vpu_rsp_data_c[63:0];
        end else begin
          cp_nar_next_res_c[63:0]   = vpu_rsp_data_c[63:0];
          if (!c_wide_two_q) begin
            cp_nar_next_res_c[127:64] = c_vta_q ? 64'hFFFF_FFFF_FFFF_FFFF : c_vd_d_q[127:64];
          end
        end
      end
    end

    // Compact pool bulk payload registers (clock-only, unreset)
    always_ff @(posedge clk_i) begin : compact_pay_ff
      if (c_state_q == C_IDLE && pool_exec_valid_c) begin
        c_fp_q        <= exec_fp_i;
        c_mask_q      <= exec_mask_en_i;
        c_vta_q       <= cfg_vtype_i[6];
        c_vma_q       <= cfg_vtype_i[7];
        c_lmul_enc_q  <= cfg_vtype_i[2:0];
        c_sew_q       <= cfg_vtype_i[4:3];
        c_family_q    <= exec_family_i;
        c_op_q        <= exec_op_i;
        c_form_q      <= exec_form_i;
        c_vd_q        <= exec_vd_i;
        c_vs1_q       <= exec_vs1_i;
        c_vs2_q       <= exec_vs2_i;
        c_scalar_q    <= exec_scalar_i;
        c_vl_q        <= cfg_vl_i;
        c_vstart_q    <= cfg_vstart_i;
        c_vxrm_q      <= cfg_vxrm_i;
        c_frm_q       <= in_rm_eff_c;
        c_gen_q       <= exec_gen_i;
        c_rob_q       <= exec_rob_index_i;
        c_uop_q       <= exec_uop_index_i;
      end
      if (s0_rd_v_c && vrf_rd_gnt_i[0]) begin
        c_rd_tag_q <= s0_rd_tag_c;
      end
      if (s0_rd_rsp_ok_c) begin
        case (c_state_q)
          C_RD_VS2: c_vs2_d_q[{c_widx_q[CP_WORD_SHIFT-1:0], 6'd0} +: 64] <= vrf_rd_rsp_data_i[63:0];
          C_RD_VS1: c_vs1_d_q[{c_widx_q[CP_WORD_SHIFT-1:0], 6'd0} +: 64] <= vrf_rd_rsp_data_i[63:0];
          C_RD_VD:  if (c_is_cmp_c) begin
                      c_res_mask_acc_q <= vrf_rd_rsp_data_i[CP_BEAT_MASK_W-1:0];
                    end else if (c_wide_dst_c && c_wphase_q) begin
                      c_vd_hi_d_q[{c_widx_q[CP_WORD_SHIFT-1:0], 6'd0} +: 64] <= vrf_rd_rsp_data_i[63:0];
                    end else begin
                      c_vd_d_q[{c_widx_q[CP_WORD_SHIFT-1:0], 6'd0} +: 64]    <= vrf_rd_rsp_data_i[63:0];
                    end
          // ARCH-P0-02: Barrel right-shift v0 mask bits by c_elem_base_c low bits for SEW>=16, LMUL>1
          C_RD_MASK:   c_mask_bits_q <= vrf_rd_rsp_data_i[CP_BEAT_MASK_W-1:0] >> c_elem_base_c[CP_BEAT_MASK_LOG2-1:0];
          // Path 2 auxiliary response captures (reuse existing bulk registers!)
          CA_RD_RED0:  c_res_d_q[63:0] <= vrf_rd_rsp_data_i[63:0];
          CA_RD_VS1:   c_vs1_d_q[63:0] <= vrf_rd_rsp_data_i[63:0];
          CA_RD_VS2:   begin
            c_vs2_d_q[63:0] <= vrf_rd_rsp_data_i[63:0];
            if (ca_is_fp_mvfs_c) begin
              // vfmv.f.s: NaN-box SEW=32 scalar extract on exec_acc_o
              c_res_d_q[63:0] <= (c_sew_q == 2'd2)
                                 ? {32'hFFFF_FFFF, vrf_rd_rsp_data_i[31:0]}
                                 : vrf_rd_rsp_data_i[63:0];
            end
          end
          CA_RD_VD:    c_vd_d_q[7:0] <= vrf_rd_rsp_data_i[7:0];
          default: ;
        endcase
      end
      // Path 1 VPU response capture
      if (c_state_q == C_VPU_WAIT && vpu_rsp_valid_c) begin
        if (c_wide_dst_c && c_wphase_q) begin
          c_res_hi_q <= vpu_rsp_data_c[CP_BEAT_W-1:0];
        end else if (c_is_fp_nar_c) begin
          c_res_d_q <= cp_nar_next_res_c;
        end else begin
          c_res_d_q <= vpu_rsp_data_c[CP_BEAT_W-1:0];
        end
        if (vpu_rsp_is_mask_c) begin
          // ARCH-P0-02: Accumulate sub-chunk mask slice without clobbering other lanes
          c_res_mask_acc_q <= (c_res_mask_acc_q & ~c_mask_pos_c) |
                              ((vpu_rsp_mask_packed_c & c_mask_lane_w_c) << c_elem_base_c[CP_BEAT_MASK_LOG2-1:0]);
        end
      end
      // Path 2 data loads (vfmv.s.f, tail/mask-agnostic ones, integer ALU result, FP VPU result)
      if ((c_state_q == CA_INIT) && ca_is_fp_mvsf_c) begin
        c_res_d_q[63:0] <= ca_eff_scalar_c;
      end else if ((c_state_q == CA_STEP) && !ca_comp_fill_q &&
                   (!ca_is_red_c && !ca_is_compress_c && (ca_cur_q >= c_vl_q) && c_vta_q)) begin
        c_res_d_q[63:0] <= ca_ones_c;
      end else if ((c_state_q == CA_PLAN) && !ca_is_compress_c && !ca_is_red_c &&
                   !ca_mbit_q && c_vma_q && !ca_slideup_skip_c && !ca_is_mask_dst_c) begin
        c_res_d_q[63:0] <= ca_ones_c;
      end else if ((c_state_q == CA_EXEC) && !ca_use_vpu_fp_c) begin
        c_res_d_q[63:0] <= ca_int_res_c;
      end else if ((c_state_q == CA_VPU_WAIT) && vpu_rsp_valid_c) begin
        c_res_d_q[63:0] <= vpu_rsp_data_c[63:0];
      end
    end

    // Top-level pool status outputs
    assign pool_exec_busy       = (c_state_q != C_IDLE);
    assign pool_exec_done       = (c_state_q == C_FINISH) && !flush_i;
    assign pool_exec_illegal    = c_illegal_q;
    assign pool_exec_trap       = c_trap_q;
    assign pool_exec_trap_elem  = '0;
    assign pool_exec_sat        = c_sat_q;
    assign pool_exec_elems      = c_elems_q;
    assign pool_exec_cur        = (c_state_q >= CA_INIT) ? ca_cur_q : {1'b0, c_elem_base_c};
    assign pool_exec_acc        = c_res_d_q[63:0];
    assign pool_fflags_pending  = c_flags_q;
    assign pool_fflags_arch     = c_arch_q;
    assign pool_o_commit        = c_commit_q && !flush_i;
    assign pool_o_commit_fflags = c_commit_flags_q;
    assign pool_o_commit_ctr    = c_commit_ctr_q;
    assign pool_o_macro_pending = c_macro_pending_q;
    assign pool_o_src_rd_ctr    = c_src_rd_ctr_q;
    assign pool_o_fpu_issues    = vpu_fpu_issues_c;
    assign pool_o_fpu_latency   = vpu_fpu_lat_c;
    assign pool_o_last_latency  = c_last_lat_q;
    assign pool_active_slots    = c_quota_q;

  end else begin : g_legacy_pool

`ifdef MOSAIC_VEC_POOL_MUTANT_NEWFP_SERIAL
  // NEGATIVE CONTROL: the new floating-point families (10..14) are forced back
  // onto the slot-zero ordered walker, so no wave slot but slot zero ever
  // issues numeric work for them. The pool consumer's new-family scenarios
  // name the concurrent numeric-request/observation checks this breaks.
  localparam bit MutNewFpSerial = 1'b1;
`else
  localparam bit MutNewFpSerial = 1'b0;
`endif
  typedef enum logic [1:0] {IDLE, LAUNCH, RUN, FINISH} state_t;
  state_t state_q;
  logic fp_q, serial_q, mask_q;
  logic [4:0] family_q, vd_q, vs1_q, vs2_q, quota_q;
  logic [3:0] op_q;
  logic [1:0] form_q, vxrm_q;
  logic [2:0] frm_q, rm_q;
  logic [63:0] vtype_q, scalar_q;
  logic [VL_W-1:0] vl_q, wave_q, end_q;
  logic [IDX_W-1:0] vstart_q;
  logic [GEN_W-1:0] gen_q;
  logic [ROB_INDEX_W-1:0] rob_q;
  logic [UOP_INDEX_W-1:0] uop_q;
  logic [7:0] epoch_q;
  logic [S-1:0] active_c, done_q, done_c, read_done_c;
  logic writes_allowed_c;
  logic [4:0] flags_q, arch_q;
  logic [VL_W-1:0] elems_q;
  logic illegal_q, trap_q, sat_q;
  logic [IDX_W-1:0] trap_elem_q;
  logic macro_pending_q, commit_q;
  logic [4:0] commit_flags_q;
  logic [15:0] commit_ctr_q;
  logic [31:0] source_ctr_q, numeric_ctr_q;
  logic [S*8-1:0] fpu_latency, last_latency;
  typedef struct packed {
    logic rd_valid, wr_valid, illegal, trap, sat;
    logic [4:0] rd_base, wr_base;
    logic [IDX_W-1:0] rd_elem, wr_elem, trap_elem;
    logic [2:0] rd_sew, wr_sew;
    logic [3:0] rd_lmul, wr_lmul;
    logic [15:0] rd_tag;
    logic [63:0] wr_data, acc;
    logic [VL_W-1:0] elems, cur;
    logic comp_valid;
    logic [IDX_W-1:0] comp_index;
    logic [63:0] comp_data;
    logic [4:0] flags;
  } slot_t;
  slot_t alu [S], fp [S], selected [S];
  logic [S-1:0] alu_done, fp_done, alu_read_done, fp_read_done;
  logic [S-1:0] launch_c, rsp_valid_c, wr_gnt_c;
  logic [S*16-1:0] rsp_role_c;
  logic [S-1:0] rd_pending_q;
  logic [S*16-1:0] rd_expected_q;
  int signed lmul_c, count_log_c;
  logic [VL_W-1:0] elem_count_c;
  logic eligible_c;
  always_comb begin : leg_decode_comb
    case (cfg_vtype_i[2:0])
      0: lmul_c=0; 1: lmul_c=1; 2: lmul_c=2; 3: lmul_c=3;
      5: lmul_c=-3; 6: lmul_c=-2; 7: lmul_c=-1;
      default: lmul_c=0;
    endcase
    count_log_c = $clog2(VLEN) - (int'(cfg_vtype_i[5:3])+3) + lmul_c;
    elem_count_c = VL_W'((count_log_c >= 0 && count_log_c < 31) ? (1 << count_log_c) : 0);
    // Wave-eligible macros are the index-local ones: every element's result
    // depends only on sources at its own index, so one wave slot per element
    // cannot see another slot's write. The wave barrier (all slots' reads --
    // including a fused multiply-accumulate's old-destination read -- grant
    // before any write) covers exact vd/source overlap; multi-wave ordering
    // rests on the same VRF hazard rule the serial walker uses. The FP families
    // that stay on the slot-zero ordered walker are the mask-destination
    // compares (family 3: a mask byte is one RMW shared by eight elements),
    // the three reductions (families 7/8/9 fold a cross-element accumulator),
    // and the scalar move / FP slides (family 13 op 3/7/8): scalar moves
    // have EMUL=1 tails; slides read neighboring elements and retain the
    // same ascending ordered walker as the integer permutation families.
    eligible_c = exec_fp_i
      ? (((exec_family_i == 0) || (exec_family_i == 1) ||
          (exec_family_i == 2) || (exec_family_i == 4) ||
          (exec_family_i == 5) || (exec_family_i == 6) ||
          (exec_family_i == 10) || (exec_family_i == 11) ||
          (exec_family_i == 12) || (exec_family_i == 13) ||
          (exec_family_i == 14)) &&
         !((MutNewFpSerial && (exec_family_i >= 10)) ||
           ((exec_family_i == 13) &&
            ((exec_op_i == 4'd3) || (exec_op_i == 4'd7) || (exec_op_i == 4'd8)))))
      : ((exec_family_i == 0) || (exec_family_i == 2) ||
         (exec_family_i == 4) || (exec_family_i == 6) ||
         (exec_family_i == 7) || (exec_family_i == 9) ||
         (((exec_family_i == 1) || (exec_family_i == 3) ||
           (exec_family_i == 5)) &&
          (exec_vd_i != exec_vs1_i) && (exec_vd_i != exec_vs2_i)));
    // vd=v0 with a mask is illegal at the descriptor; never parallelize it.
    eligible_c = eligible_c && !(exec_mask_en_i && exec_vd_i == 0);
    active_c='0;
    for (int s=0; s<S; s++) begin
      active_c[s] = serial_q ? (s == 0)
        : ((s < int'(quota_q)) && ((int'(wave_q)+s < int'(end_q)) ||
                                   (end_q == 0 && s == 0)));
      selected[s] = fp_q ? fp[s] : alu[s];
    end
  end
  for (genvar s=0; s<S; s++) begin : wave_barrier
    assign done_c[s] = done_q[s] || (fp_q ? fp_done[s] : alu_done[s]) || !active_c[s];
    assign read_done_c[s] = (fp_q ? fp_read_done[s] : alu_read_done[s]) || done_c[s];
  end
  assign writes_allowed_c = serial_q || (&read_done_c);
  assign pool_exec_busy = state_q != IDLE;
  assign pool_exec_done = state_q == FINISH && !flush_i;
  assign pool_exec_illegal = illegal_q;
  assign pool_exec_trap = trap_q;
  assign pool_exec_trap_elem = trap_elem_q;
  assign pool_exec_sat = sat_q;
  assign pool_exec_elems = elems_q;
  assign pool_exec_cur = selected[0].cur;
  assign pool_exec_acc = selected[0].acc;
  assign pool_active_slots = quota_q;
  assign pool_wave_read_done = read_done_c & active_c;
  assign pool_fflags_pending = flags_q;
  assign pool_fflags_arch = arch_q;
  assign pool_o_commit = commit_q && !flush_i;
  assign pool_o_commit_fflags = commit_flags_q;
  assign pool_o_commit_ctr = commit_ctr_q;
  assign pool_o_macro_pending = macro_pending_q;
  assign pool_o_src_rd_ctr = source_ctr_q;
  assign pool_o_fpu_issues = numeric_ctr_q;
  // A pool observation covers the active physical lanes, not just slot zero.
  always_comb begin : leg_lat_comb
    pool_o_fpu_latency = '0;
    pool_o_last_latency = '0;
    for (int s=0; s<S; s++) begin
      if (active_c[s]) begin
        if (fpu_latency[s*8 +: 8] > pool_o_fpu_latency)
          pool_o_fpu_latency = fpu_latency[s*8 +: 8];
        if (last_latency[s*8 +: 8] > pool_o_last_latency)
          pool_o_last_latency = last_latency[s*8 +: 8];
      end
    end
  end
  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      source_ctr_q <= 0;
      numeric_ctr_q <= 0;
    end else begin
      logic [31:0] source_inc, numeric_inc;
      source_inc=0;
      numeric_inc=0;
      for (int s=0; s<S; s++) begin
        if (!fp_q && pool_vrf_rd_valid[s] && vrf_rd_gnt_i[s] &&
            selected[s].rd_tag == 16'h2000) source_inc++;
        if (pool_numeric_req[s]) numeric_inc++;
      end
      if (state_q == IDLE && pool_exec_valid_c) source_ctr_q <= 0;
      else source_ctr_q <= source_ctr_q + source_inc;
      numeric_ctr_q <= numeric_ctr_q + numeric_inc;
    end
  end

  for (genvar unit=0; unit<E; unit++) begin : units
    for (genvar lane=0; lane<L; lane++) begin : lanes
    localparam int unsigned s = unit*L+lane;
    assign launch_c[s] = state_q == LAUNCH && active_c[s] && !flush_i;
    assign rsp_valid_c[s] = vrf_rd_rsp_valid_i[s] && rd_pending_q[s] &&
      vrf_rd_rsp_tag_i[s*16 +: 16] == rd_expected_q[s*16 +: 16] &&
      vrf_rd_rsp_tag_i[s*16+8 +: 8] == epoch_q && state_q == RUN && !flush_i;
    assign rsp_role_c[s*16 +: 16] = {vrf_rd_rsp_tag_i[s*16 +: 4], 12'd0};
    assign pool_vrf_rd_valid[s] = selected[s].rd_valid && active_c[s] &&
      !rd_pending_q[s] && state_q == RUN && !flush_i;
    assign pool_vrf_rd_base[s*5 +: 5] = selected[s].rd_base;
    assign pool_vrf_rd_elem[s*IDX_W +: IDX_W] = selected[s].rd_elem;
    assign pool_vrf_rd_sew[s*3 +: 3] = selected[s].rd_sew;
    assign pool_vrf_rd_lmul[s*4 +: 4] = selected[s].rd_lmul;
    assign pool_vrf_rd_tag[s*16 +: 16] = {epoch_q, 4'd0, selected[s].rd_tag[15:12]};
    `ifdef MOSAIC_VEC_POOL_MUTANT_LOST_LANE
    localparam bit LostLane = (s > 0);
`else
    localparam bit LostLane = 1'b0;
`endif
    assign pool_vrf_wr_valid[s] = (LostLane == 0) && selected[s].wr_valid && active_c[s] &&
      writes_allowed_c && state_q == RUN && !flush_i;
    assign pool_vrf_wr_base[s*5 +: 5] = selected[s].wr_base;
    `ifdef MOSAIC_VEC_POOL_MUTANT_ALIAS_CLOBBER
    assign pool_vrf_wr_elem[s*IDX_W +: IDX_W] = (!serial_q && s > 0) ? wave_q[IDX_W-1:0] : selected[s].wr_elem;
`else
    assign pool_vrf_wr_elem[s*IDX_W +: IDX_W] = selected[s].wr_elem;
`endif
    assign pool_vrf_wr_sew[s*3 +: 3] = selected[s].wr_sew;
    assign pool_vrf_wr_lmul[s*4 +: 4] = selected[s].wr_lmul;
    assign pool_vrf_wr_data[s*64 +: 64] = selected[s].wr_data;
    assign wr_gnt_c[s] = (vrf_wr_gnt_i[s] && pool_vrf_wr_valid[s]) ||
      (LostLane && selected[s].wr_valid && writes_allowed_c && state_q == RUN && !flush_i);
    assign pool_comp_valid[s] = selected[s].comp_valid && active_c[s] &&
      state_q == RUN && !flush_i;
    assign pool_comp_index[s*IDX_W +: IDX_W] = selected[s].comp_index;
    assign pool_comp_data[s*64 +: 64] = selected[s].comp_data;
    assign pool_comp_gen[s*GEN_W +: GEN_W] = gen_q;
    assign pool_comp_rob_index[s*ROB_INDEX_W +: ROB_INDEX_W] = rob_q;
    assign pool_comp_uop_index[s*UOP_INDEX_W +: UOP_INDEX_W] = uop_q;
    always_ff @(posedge clk_i) begin
      if (rst_i || flush_i) begin
        rd_pending_q[s] <= 1'b0;
        rd_expected_q[s*16 +: 16] <= 16'd0;
      end else begin
        if (rsp_valid_c[s]) rd_pending_q[s] <= 1'b0;
        if (pool_vrf_rd_valid[s] && vrf_rd_gnt_i[s]) begin
          rd_pending_q[s] <= 1'b1;
          rd_expected_q[s*16 +: 16] <= pool_vrf_rd_tag[s*16 +: 16];
        end
      end
    end
/* verilator lint_off PINCONNECTEMPTY */
    mosaic_vec_alu #(.VLEN(VLEN), .ELEN(ELEN), .DIRECT_LANE_EN(1'b0)) u_alu (
      .clk_i(clk_i),
      .rst_i(rst_i || flush_i),
      .caps_i(caps_alu_i),
      .cfg_vtype_i(vtype_q),
      .cfg_vl_i(vl_q),
      .cfg_vstart_i(vstart_q),
      .exec_valid_i(launch_c[s] && (fp_q == 0)),
      .exec_family_i(family_q),
      .exec_op_i(op_q),
      .exec_form_i(form_q),
      .exec_vd_i(vd_q),
      .exec_vs1_i(vs1_q),
      .exec_vs2_i(vs2_q),
      .exec_scalar_i(scalar_q),
      .exec_mask_en_i(mask_q),
      .wv_single_i(serial_q == 0),
      .wv_elem_i(wave_q + VL_W'(s)),
      .wv_write_allowed_i(writes_allowed_c),
      .wv_read_done_o(alu_read_done[s]),
      .wv_comp_valid_o(alu[s].comp_valid),
      .wv_comp_index_o(alu[s].comp_index),
      .wv_comp_data_o(alu[s].comp_data),
      .wv_comp_ready_i(comp_ready_i[s]),
      .exec_done_o(alu_done[s]),
      .exec_illegal_o(alu[s].illegal),
      .exec_trap_o(alu[s].trap),
      .exec_trap_elem_o(alu[s].trap_elem),
      .exec_elems_o(alu[s].elems),
      .exec_cur_o(alu[s].cur),
      .exec_acc_o(alu[s].acc),
      .vrf_rd_gnt_i(vrf_rd_gnt_i[s] && pool_vrf_rd_valid[s] && (fp_q == 0)),
      .vrf_rd_rsp_valid_i(rsp_valid_c[s] && (fp_q == 0)),
      .vrf_rd_rsp_tag_i(rsp_role_c[s*16 +: 16]),
      .vrf_rd_rsp_data_i(vrf_rd_rsp_data_i[s*64 +: 64]),
      .vrf_wr_gnt_i(wr_gnt_c[s] && (fp_q == 0)),
      .vrf_rd_valid_o(alu[s].rd_valid),
      .vrf_rd_base_o(alu[s].rd_base),
      .vrf_rd_elem_o(alu[s].rd_elem),
      .vrf_rd_sew_o(alu[s].rd_sew),
      .vrf_rd_lmul_o(alu[s].rd_lmul),
      .vrf_rd_tag_o(alu[s].rd_tag),
      .vrf_wr_valid_o(alu[s].wr_valid),
      .vrf_wr_base_o(alu[s].wr_base),
      .vrf_wr_elem_o(alu[s].wr_elem),
      .vrf_wr_sew_o(alu[s].wr_sew),
      .vrf_wr_lmul_o(alu[s].wr_lmul),
      .vrf_wr_data_o(alu[s].wr_data),
      .cfg_vxrm_i(vxrm_q),
      .exec_sat_o(alu[s].sat),
      .exec_busy_o(),
      .exec_trace_valid_o(),
      .exec_trace_elem_o(),
      .exec_src_rd_ctr_o(),
      .e_valid_i(1'b0),
      .e_family_i(5'd0),
      .e_op_i(4'd0),
      .e_form_i(2'd0),
      .e_vs2_i(64'd0),
      .e_vs1_i(64'd0),
      .e_acc_i(64'd0),
      .e_mask_i(1'b0),
      .e_scalar_i(64'd0),
      .e_index_i('0),
      .e_pfx_i(1'b0),
      .e_result_o(),
      .e_mres_o(),
      .e_sat_o(),
      .e_illegal_o(),
      .e_trap_o(),
      .e_access_o(),
      .e_write_o(),
      .e_rd2_o(),
      .e_pfx_o()
    );
/* verilator lint_on PINCONNECTEMPTY */
    assign alu[s].flags = 5'd0;
/* verilator lint_off PINCONNECTEMPTY */
    mosaic_vec_fp #(.VLEN(VLEN), .ELEN(ELEN)) u_fp (
      .clk_i(clk_i),
      .rst_i(rst_i || flush_i),
      .caps_i(caps_fp_i),
      .cfg_vtype_i(vtype_q),
      .cfg_vl_i(vl_q),
      .cfg_vstart_i(vstart_q),
      .exec_valid_i(launch_c[s] && fp_q),
      .exec_family_i(family_q),
      .exec_op_i(op_q),
      .exec_form_i(form_q),
      .exec_vd_i(vd_q),
      .exec_vs1_i(vs1_q),
      .exec_vs2_i(vs2_q),
      .exec_scalar_i(scalar_q),
      .exec_mask_en_i(mask_q),
      .wv_single_i(serial_q == 0),
      .wv_elem_i(wave_q + VL_W'(s)),
      .wv_write_allowed_i(writes_allowed_c),
      .wv_read_done_o(fp_read_done[s]),
      .wv_comp_valid_o(fp[s].comp_valid),
      .wv_comp_index_o(fp[s].comp_index),
      .wv_comp_data_o(fp[s].comp_data),
      .wv_comp_ready_i(comp_ready_i[s]),
      .exec_done_o(fp_done[s]),
      .exec_illegal_o(fp[s].illegal),
      .exec_trap_o(fp[s].trap),
      .exec_trap_elem_o(fp[s].trap_elem),
      .exec_elems_o(fp[s].elems),
      .exec_cur_o(fp[s].cur),
      .exec_acc_o(fp[s].acc),
      .vrf_rd_gnt_i(vrf_rd_gnt_i[s] && pool_vrf_rd_valid[s] && fp_q),
      .vrf_rd_rsp_valid_i(rsp_valid_c[s] && fp_q),
      .vrf_rd_rsp_tag_i(rsp_role_c[s*16 +: 16]),
      .vrf_rd_rsp_data_i(vrf_rd_rsp_data_i[s*64 +: 64]),
      .vrf_wr_gnt_i(wr_gnt_c[s] && fp_q),
      .vrf_rd_valid_o(fp[s].rd_valid),
      .vrf_rd_base_o(fp[s].rd_base),
      .vrf_rd_elem_o(fp[s].rd_elem),
      .vrf_rd_sew_o(fp[s].rd_sew),
      .vrf_rd_lmul_o(fp[s].rd_lmul),
      .vrf_rd_tag_o(fp[s].rd_tag),
      .vrf_wr_valid_o(fp[s].wr_valid),
      .vrf_wr_base_o(fp[s].wr_base),
      .vrf_wr_elem_o(fp[s].wr_elem),
      .vrf_wr_sew_o(fp[s].wr_sew),
      .vrf_wr_lmul_o(fp[s].wr_lmul),
      .vrf_wr_data_o(fp[s].wr_data),
      .cfg_frm_i(frm_q),
      .exec_rm_i(rm_q),
      .commit_valid_i(1'b0),
      .flush_i(flush_i),
      .o_fflags_pending_o(fp[s].flags),
      .numeric_req_o(pool_numeric_req[s]),
      .numeric_rsp_o(pool_numeric_rsp[s]),
      .exec_busy_o(),
      .exec_writes_o(),
      .o_fflags_arch_o(),
      .o_commit_o(),
      .o_commit_fflags_o(),
      .o_commit_ctr_o(),
      .o_flush_ctr_o(),
      .o_spurious_ctr_o(),
      .o_inactive_flag_ctr_o(),
      .o_macro_pending_o(),
      .o_flag_trace_valid_o(),
      .o_flag_trace_elem_o(),
      .o_flag_trace_flags_o(),
      .o_fpu_issues_o(),
      .o_fpu_latency_o(fpu_latency[s*8 +: 8]),
      .o_last_latency_o(last_latency[s*8 +: 8])
    );
/* verilator lint_on PINCONNECTEMPTY */
    assign fp[s].sat = 1'b0;
  end
  end

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      state_q <= IDLE;
      fp_q<=0; serial_q<=1; mask_q<=0; family_q<=0; vd_q<=0; vs1_q<=0; vs2_q<=0;
      op_q<=0; quota_q<=1; form_q<=0; vxrm_q<=0; frm_q<=0; rm_q<=0;
      vtype_q<=0; scalar_q<=0; vl_q<=0; wave_q<=0; end_q<=0; vstart_q<=0;
      gen_q<=0; rob_q<=0; uop_q<=0; epoch_q<=0; done_q<='0;
      flags_q<=0; arch_q<=0; elems_q<=0; illegal_q<=0; trap_q<=0; sat_q<=0;
      trap_elem_q<=0;
      macro_pending_q<=0; commit_q<=0; commit_flags_q<=0; commit_ctr_q<=0;
    end else if (flush_i) begin
      state_q <= IDLE;
      epoch_q <= epoch_q + 8'd1;
      flags_q <= 0;
      done_q <= '0;
      macro_pending_q<=0; commit_q<=0;
    end else begin
      commit_q <= 1'b0;
      if (commit_valid_i && macro_pending_q &&
          (state_q == IDLE || state_q == FINISH)) begin
        arch_q <= arch_q | flags_q;
        commit_flags_q <= flags_q;
        commit_q <= 1'b1;
        commit_ctr_q <= commit_ctr_q + 16'd1;
        macro_pending_q <= 1'b0;
        flags_q <= 0;
      end
      case (state_q)
        IDLE: if (pool_exec_valid_c) begin
          state_q<=LAUNCH;
          macro_pending_q<=0;
          fp_q<=exec_fp_i; serial_q<=!eligible_c; mask_q<=exec_mask_en_i;
          family_q<=exec_family_i; op_q<=exec_op_i; form_q<=exec_form_i;
          vd_q<=exec_vd_i; vs1_q<=exec_vs1_i; vs2_q<=exec_vs2_i;
          scalar_q<=exec_scalar_i; vtype_q<=cfg_vtype_i; vl_q<=cfg_vl_i;
          vstart_q<=cfg_vstart_i; vxrm_q<=cfg_vxrm_i; frm_q<=cfg_frm_i; rm_q<=exec_rm_i;
          gen_q<=exec_gen_i; rob_q<=exec_rob_index_i; uop_q<=exec_uop_index_i;
          quota_q <= quota_i == 5'd0 ? 5'd1 : (quota_i > 5'(S) ? 5'(S) : quota_i);
          end_q<=elem_count_c; wave_q<='0; epoch_q<=epoch_q+8'd1;
          flags_q<=0; elems_q<='0; illegal_q<=0; trap_q<=0; sat_q<=0; trap_elem_q<='0;
        end
        LAUNCH: begin
          state_q<=RUN;
          done_q<=~active_c;
        end
        RUN: begin
          logic [4:0] flags_next;
          logic [VL_W-1:0] elems_next;
          logic illegal_next, trap_next, sat_next;
          logic [IDX_W-1:0] trap_elem_next;
          flags_next=flags_q; elems_next=elems_q;
          illegal_next=illegal_q; trap_next=trap_q; sat_next=sat_q;
          trap_elem_next=trap_elem_q;
          for (int s=0; s<S; s++) begin
            if (active_c[s] && done_c[s] && !done_q[s]) begin
              flags_next |= selected[s].flags;
              elems_next += selected[s].elems;
              illegal_next |= selected[s].illegal;
              sat_next |= selected[s].sat;
              if (selected[s].trap && (!trap_next || selected[s].trap_elem < trap_elem_next))
                trap_elem_next=selected[s].trap_elem;
              trap_next |= selected[s].trap;
            end
          end
          flags_q<=flags_next; elems_q<=elems_next;
          illegal_q<=illegal_next; trap_q<=trap_next; sat_q<=sat_next; trap_elem_q<=trap_elem_next;
          done_q<=done_c;
          if (&done_c) begin
            if (serial_q || illegal_next || trap_next ||
                int'(wave_q)+int'(quota_q) >= int'(end_q)) begin
              state_q<=FINISH;
              macro_pending_q<=fp_q && !illegal_next && !trap_next;
            end else begin
              wave_q<=wave_q+VL_W'(quota_q);
              epoch_q<=epoch_q+8'd1;
              state_q<=LAUNCH;
            end
          end
        end
        FINISH: state_q<=IDLE;
        default: state_q<=IDLE;
      endcase
    end
  end

  end

  // ==========================================================================
  // Wave 22: NIST-Exact Vector Cryptography (`Zvkng`/`Zvksg`/`Zvbc` + `Zkt`)
  // Intercepts `exec_family_i == 5'd17` (`!exec_fp_i`) cleanly above both
  // `g_compact_pipe128` and `g_legacy_pool` with ZERO impact on non-crypto ops.
  // ==========================================================================
  if (ENABLE_VEC_CRYPTO) begin : g_vec_crypto
    localparam int unsigned CR_CHUNKS_PER_REG = VLEN / 128; // 1, 2, or 4 x 128b EGW chunks/vreg
    localparam int unsigned CR_CHUNK_SHIFT    = (CR_CHUNKS_PER_REG == 4) ? 2
                                              : ((CR_CHUNKS_PER_REG == 2) ? 1 : 0);

    typedef enum logic [4:0] {
      CR_IDLE        = 5'd0,
      CR_RD_VS2_LO   = 5'd1,
      CR_RD_VS2_HI   = 5'd2,
      CR_RD_VS2_HILO = 5'd3,
      CR_RD_VS2_HIHI = 5'd4,
      CR_RD_VS1_LO   = 5'd5,
      CR_RD_VS1_HI   = 5'd6,
      CR_RD_VS1_HILO = 5'd7,
      CR_RD_VS1_HIHI = 5'd8,
      CR_RD_VD_LO    = 5'd9,
      CR_RD_VD_HI    = 5'd10,
      CR_RD_VD_HILO  = 5'd11,
      CR_RD_VD_HIHI  = 5'd12,
      CR_ISS         = 5'd13,
      CR_WAIT        = 5'd14,
      CR_WR_LO       = 5'd15,
      CR_WR_HI       = 5'd16,
      CR_WR_HILO     = 5'd17,
      CR_WR_HIHI     = 5'd18,
      CR_COMP        = 5'd19,
      CR_FINISH      = 5'd20
    } cr_state_t;

    cr_state_t              cr_state_q;
    logic                   cr_rd_pend_q;
    logic [1:0]             cr_pipe_live_q;
    logic [7:0]             cr_epoch_q;
    logic [5:0]             cr_chunk_idx_q, cr_chunk_end_q;
    logic                   cr_illegal_q;
    logic [VL_W-1:0]        cr_elems_q;
    logic [7:0]             cr_last_lat_q;
    logic [3:0]             cr_op_q;
    logic [1:0]             cr_form_q;
    logic [2:0]             cr_vsew_q;
    logic [4:0]             cr_vd_q, cr_vs1_q, cr_vs2_q, cr_rcon_q;
    logic [VL_W-1:0]        cr_vl_q;
    logic [IDX_W-1:0]       cr_vstart_q;
    logic                   cr_sha512_q;
    logic [GEN_W-1:0]       cr_gen_q;
    logic [ROB_INDEX_W-1:0] cr_rob_q;
    logic [UOP_INDEX_W-1:0] cr_uop_q;
    logic [15:0]            cr_rd_tag_q;
    logic [127:0]           cr_vs2_lo_q, cr_vs2_hi_q;
    logic [127:0]           cr_vs1_lo_q, cr_vs1_hi_q;
    logic [127:0]           cr_vd_lo_q,  cr_vd_hi_q;
    logic [127:0]           cr_res_lo_q, cr_res_hi_q;

    logic [2:0]             cr_in_vsew_c, cr_in_lmul_c;
    logic [5:0]             cr_in_max_chunks_c, cr_in_chunk_end_c;
    logic [VL_W-1:0]        cr_in_chunks_raw_c;
    logic                   cr_in_sha512_c, cr_in_clmul_c, cr_in_illegal_c, cr_in_noop_c;

    always_comb begin : p_cr_in_dec
      cr_in_vsew_c   = cfg_vtype_i[5:3];
      cr_in_lmul_c   = cfg_vtype_i[2:0];
      cr_in_sha512_c = (cr_in_vsew_c == 3'b011) &&
                       ((exec_op_i == 4'd6) || (exec_op_i == 4'd7) || (exec_op_i == 4'd14));
      cr_in_clmul_c  = (exec_op_i == 4'd0) || (exec_op_i == 4'd1);
      case (cr_in_lmul_c)
        3'd0:    cr_in_max_chunks_c = 6'(1 * CR_CHUNKS_PER_REG);
        3'd1:    cr_in_max_chunks_c = 6'(2 * CR_CHUNKS_PER_REG);
        3'd2:    cr_in_max_chunks_c = 6'(4 * CR_CHUNKS_PER_REG);
        3'd3:    cr_in_max_chunks_c = 6'(8 * CR_CHUNKS_PER_REG);
        default: cr_in_max_chunks_c = 6'd0;
      endcase
      cr_in_noop_c    = (cfg_vl_i == '0);
      cr_in_illegal_c = 1'b0;
      if (cfg_vtype_i[63] || (cr_in_lmul_c > 3'd3) || exec_mask_en_i) begin
        cr_in_illegal_c = 1'b1;
      end else if (!cr_in_noop_c) begin
        if (cfg_vstart_i != '0) begin
          cr_in_illegal_c = 1'b1;
        end else if (cr_in_sha512_c) begin
          if ((cr_in_max_chunks_c < 6'd2) || (cfg_vl_i[1:0] != 2'd0))
            cr_in_illegal_c = 1'b1;
        end else if (cr_in_clmul_c) begin
          if (cr_in_vsew_c != 3'b011)
            cr_in_illegal_c = 1'b1;
        end else begin
          if ((cr_in_vsew_c != 3'b010) || (cfg_vl_i[1:0] != 2'd0))
            cr_in_illegal_c = 1'b1;
        end
      end
      cr_in_chunks_raw_c = (cr_in_vsew_c == 3'b011)
                           ? ((cfg_vl_i + VL_W'(1)) >> 1)
                           : ((cfg_vl_i + VL_W'(3)) >> 2);
      if (cr_in_chunks_raw_c > VL_W'(cr_in_max_chunks_c))
        cr_in_chunk_end_c = cr_in_max_chunks_c;
      else if (cr_in_chunks_raw_c == '0)
        cr_in_chunk_end_c = 6'd1;
      else
        cr_in_chunk_end_c = cr_in_chunks_raw_c[5:0];
    end

    logic             cr_need_vs1_c, cr_vs2_scalar_c, cr_is_clmul_q_c;
    logic [5:0]       cr_chunk_step_c, cr_hi_chunk_c;
    logic [IDX_W-1:0] cr_elem_base_c;
    logic [VL_W-1:0]  cr_elems_per_iter_c, cr_elems_clamped_c;
    logic [4:0]       cr_lo_vreg_off_c, cr_hi_vreg_off_c;
    logic [2:0]       cr_lo_word0_c, cr_lo_word1_c, cr_hi_word0_c, cr_hi_word1_c;
    logic [7:0]       cr_vl_chunk_c;

    assign cr_need_vs1_c       = (cr_op_q == 4'd0) || (cr_op_q == 4'd1) ||
                                 (cr_op_q == 4'd2) || (cr_op_q == 4'd6) ||
                                 (cr_op_q == 4'd7) || (cr_op_q == 4'd9) ||
                                 (cr_op_q == 4'd14);
    assign cr_vs2_scalar_c     = (cr_form_q == 2'd1);
    assign cr_is_clmul_q_c     = (cr_op_q == 4'd0) || (cr_op_q == 4'd1);
    assign cr_chunk_step_c     = cr_sha512_q ? 6'd2 : 6'd1;
    assign cr_hi_chunk_c       = cr_chunk_idx_q + 6'd1;
    assign cr_lo_vreg_off_c    = 5'(cr_chunk_idx_q >> CR_CHUNK_SHIFT);
    assign cr_hi_vreg_off_c    = 5'(cr_hi_chunk_c  >> CR_CHUNK_SHIFT);
    assign cr_lo_word0_c       = (CR_CHUNKS_PER_REG == 1) ? 3'd0
                                 : (3'(cr_chunk_idx_q[1:0] & 2'(CR_CHUNKS_PER_REG - 1)) << 1);
    assign cr_lo_word1_c       = cr_lo_word0_c + 3'd1;
    assign cr_hi_word0_c       = (CR_CHUNKS_PER_REG == 1) ? 3'd0
                                 : (3'(cr_hi_chunk_c[1:0] & 2'(CR_CHUNKS_PER_REG - 1)) << 1);
    assign cr_hi_word1_c       = cr_hi_word0_c + 3'd1;
    assign cr_elem_base_c      = (cr_vsew_q == 3'b011)
                                 ? (IDX_W'(cr_chunk_idx_q) << 1)
                                 : (IDX_W'(cr_chunk_idx_q) << 2);
    assign cr_elems_per_iter_c = (cr_vsew_q == 3'b011)
                                 ? (cr_sha512_q ? VL_W'(4) : VL_W'(2))
                                 : VL_W'(4);
    assign cr_elems_clamped_c  = (({1'b0, cr_elems_q} + {1'b0, cr_elems_per_iter_c}) > {1'b0, cr_vl_q})
                                 ? cr_vl_q : (cr_elems_q + cr_elems_per_iter_c);
    assign cr_vl_chunk_c       = (cr_vsew_q == 3'b011)
                                 ? (cr_sha512_q ? 8'd4 : 8'd2)
                                 : 8'd4;

    // Instantiate ONE 128-bit EGW NIST-exact Zvkng/Zvksg/Zvbc + Zkt unit
    // (iterated across VLEN/128 chunks per vreg for zero area explosion at VLEN=256/512!)
    logic        cr_req_ready_w, cr_resp_valid_w, cr_resp_illegal_w;
    logic [127:0] cr_resp_lo_w, cr_resp_hi_w;
    logic [3:0]  cr_resp_lat_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        cr_unused_ready_c;
    assign cr_unused_ready_c = cr_req_ready_w ^ (|cr_vstart_q);
    /* verilator lint_on UNUSEDSIGNAL */

    /* verilator lint_off SYNCASYNCNET */
    wire cr_rst_n_c = !rst_i;
    /* verilator lint_on SYNCASYNCNET */

    mosaic_vec_crypto #(
      .VLEN           (128),
      .CRYPTO_LATENCY (2)
    ) u_vec_crypto (
      .clk                   (clk_i),
      .rst_n                 (cr_rst_n_c),
      .req_valid_i           ((cr_state_q == CR_ISS) && !flush_i),
      .op_sel_i              (cr_op_q),
      .vsew_i                (cr_vsew_q),
      .vl_i                  (cr_vl_chunk_c),
      .vstart_i              (7'd0),
      .vs1_data_i            (cr_vs1_lo_q),
      .vs2_data_i            (cr_vs2_lo_q),
      .vd_old_data_i         (cr_vd_lo_q),
      .rcon_imm_i            (cr_rcon_q),
      .req_ready_o           (cr_req_ready_w),
      .resp_valid_o          (cr_resp_valid_w),
      .resp_illegal_o        (cr_resp_illegal_w),
      .resp_data_o           (cr_resp_lo_w),
      .resp_latency_cycles_o (cr_resp_lat_w),
      .vs1_hi_data_i         (cr_vs1_hi_q),
      .vs2_hi_data_i         (cr_vs2_hi_q),
      .vd_old_hi_data_i      (cr_vd_hi_q),
      .resp_hi_data_o        (cr_resp_hi_w)
    );

    // Slot-0 VRF read/write driver for crypto unit
    logic             cr_rd_v_c, cr_wr_v_c, cr_rd_rsp_ok_c;
    logic [4:0]       cr_rd_base_c, cr_wr_base_c;
    logic [IDX_W-1:0] cr_rd_elem_c, cr_wr_elem_c;
    logic [15:0]      cr_rd_tag_c;
    logic [63:0]      cr_wr_data_c;
    logic [4:0]       cr_vs2_lo_base_c, cr_vs2_hi_base_c;
    logic [4:0]       cr_vs1_lo_base_c, cr_vs1_hi_base_c;
    logic [4:0]       cr_vd_lo_base_c,  cr_vd_hi_base_c;

    assign cr_vs2_lo_base_c = cr_vs2_scalar_c ? cr_vs2_q : (cr_vs2_q + cr_lo_vreg_off_c);
    assign cr_vs2_hi_base_c = cr_vs2_q + cr_hi_vreg_off_c;
    assign cr_vs1_lo_base_c = cr_vs1_q + cr_lo_vreg_off_c;
    assign cr_vs1_hi_base_c = cr_vs1_q + cr_hi_vreg_off_c;
    assign cr_vd_lo_base_c  = cr_vd_q  + cr_lo_vreg_off_c;
    assign cr_vd_hi_base_c  = cr_vd_q  + cr_hi_vreg_off_c;
    assign cr_rd_tag_c      = {cr_epoch_q, 3'd7, cr_state_q};
    assign cr_rd_rsp_ok_c   = vrf_rd_rsp_valid_i[0] && cr_rd_pend_q && !flush_i &&
                              (vrf_rd_rsp_tag_i[0 +: 16] == cr_rd_tag_q);

    always_comb begin : p_cr_vrf_drv
      cr_rd_v_c    = 1'b0;
      cr_rd_base_c = 5'd0;
      cr_rd_elem_c = '0;
      case (cr_state_q)
        CR_RD_VS2_LO:   begin cr_rd_v_c = !cr_rd_pend_q; cr_rd_base_c = cr_vs2_lo_base_c; cr_rd_elem_c = cr_vs2_scalar_c ? IDX_W'(0) : IDX_W'(cr_lo_word0_c); end
        CR_RD_VS2_HI:   begin cr_rd_v_c = !cr_rd_pend_q; cr_rd_base_c = cr_vs2_lo_base_c; cr_rd_elem_c = cr_vs2_scalar_c ? IDX_W'(1) : IDX_W'(cr_lo_word1_c); end
        CR_RD_VS2_HILO: begin cr_rd_v_c = !cr_rd_pend_q; cr_rd_base_c = cr_vs2_hi_base_c; cr_rd_elem_c = IDX_W'(cr_hi_word0_c); end
        CR_RD_VS2_HIHI: begin cr_rd_v_c = !cr_rd_pend_q; cr_rd_base_c = cr_vs2_hi_base_c; cr_rd_elem_c = IDX_W'(cr_hi_word1_c); end
        CR_RD_VS1_LO:   begin cr_rd_v_c = !cr_rd_pend_q; cr_rd_base_c = cr_vs1_lo_base_c; cr_rd_elem_c = IDX_W'(cr_lo_word0_c); end
        CR_RD_VS1_HI:   begin cr_rd_v_c = !cr_rd_pend_q; cr_rd_base_c = cr_vs1_lo_base_c; cr_rd_elem_c = IDX_W'(cr_lo_word1_c); end
        CR_RD_VS1_HILO: begin cr_rd_v_c = !cr_rd_pend_q; cr_rd_base_c = cr_vs1_hi_base_c; cr_rd_elem_c = IDX_W'(cr_hi_word0_c); end
        CR_RD_VS1_HIHI: begin cr_rd_v_c = !cr_rd_pend_q; cr_rd_base_c = cr_vs1_hi_base_c; cr_rd_elem_c = IDX_W'(cr_hi_word1_c); end
        CR_RD_VD_LO:    begin cr_rd_v_c = !cr_rd_pend_q; cr_rd_base_c = cr_vd_lo_base_c;  cr_rd_elem_c = IDX_W'(cr_lo_word0_c); end
        CR_RD_VD_HI:    begin cr_rd_v_c = !cr_rd_pend_q; cr_rd_base_c = cr_vd_lo_base_c;  cr_rd_elem_c = IDX_W'(cr_lo_word1_c); end
        CR_RD_VD_HILO:  begin cr_rd_v_c = !cr_rd_pend_q; cr_rd_base_c = cr_vd_hi_base_c;  cr_rd_elem_c = IDX_W'(cr_hi_word0_c); end
        CR_RD_VD_HIHI:  begin cr_rd_v_c = !cr_rd_pend_q; cr_rd_base_c = cr_vd_hi_base_c;  cr_rd_elem_c = IDX_W'(cr_hi_word1_c); end
        default:        cr_rd_v_c = 1'b0;
      endcase

      cr_wr_v_c    = 1'b0;
      cr_wr_base_c = cr_vd_lo_base_c;
      cr_wr_elem_c = '0;
      cr_wr_data_c = cr_res_lo_q[63:0];
      case (cr_state_q)
        CR_WR_LO:   begin cr_wr_v_c = !flush_i; cr_wr_base_c = cr_vd_lo_base_c; cr_wr_elem_c = IDX_W'(cr_lo_word0_c); cr_wr_data_c = cr_res_lo_q[63:0];   end
        CR_WR_HI:   begin cr_wr_v_c = !flush_i; cr_wr_base_c = cr_vd_lo_base_c; cr_wr_elem_c = IDX_W'(cr_lo_word1_c); cr_wr_data_c = cr_res_lo_q[127:64]; end
        CR_WR_HILO: begin cr_wr_v_c = !flush_i; cr_wr_base_c = cr_vd_hi_base_c; cr_wr_elem_c = IDX_W'(cr_hi_word0_c); cr_wr_data_c = cr_res_hi_q[63:0];   end
        CR_WR_HIHI: begin cr_wr_v_c = !flush_i; cr_wr_base_c = cr_vd_hi_base_c; cr_wr_elem_c = IDX_W'(cr_hi_word1_c); cr_wr_data_c = cr_res_hi_q[127:64]; end
        default:    cr_wr_v_c = 1'b0;
      endcase
    end

    always_ff @(posedge clk_i) begin : p_cr_fsm
      if (rst_i) begin
        cr_state_q     <= CR_IDLE;
        cr_rd_pend_q   <= 1'b0;
        cr_pipe_live_q <= 2'b00;
        cr_epoch_q     <= 8'd0;
        cr_chunk_idx_q <= 6'd0;
        cr_chunk_end_q <= 6'd1;
        cr_illegal_q   <= 1'b0;
        cr_elems_q     <= '0;
        cr_last_lat_q  <= 8'd0;
        cr_op_q        <= 4'd0;
        cr_form_q      <= 2'd0;
        cr_vsew_q      <= 3'd0;
        cr_vd_q        <= 5'd0;
        cr_vs1_q       <= 5'd0;
        cr_vs2_q       <= 5'd0;
        cr_rcon_q      <= 5'd0;
        cr_vl_q        <= '0;
        cr_vstart_q    <= '0;
        cr_sha512_q    <= 1'b0;
        cr_gen_q       <= '0;
        cr_rob_q       <= '0;
        cr_uop_q       <= '0;
        cr_rd_tag_q    <= 16'd0;
        cr_vs2_lo_q    <= 128'd0;
        cr_vs2_hi_q    <= 128'd0;
        cr_vs1_lo_q    <= 128'd0;
        cr_vs1_hi_q    <= 128'd0;
        cr_vd_lo_q     <= 128'd0;
        cr_vd_hi_q     <= 128'd0;
        cr_res_lo_q    <= 128'd0;
        cr_res_hi_q    <= 128'd0;
      end else if (flush_i) begin
        cr_state_q     <= CR_IDLE;
        cr_rd_pend_q   <= 1'b0;
        cr_pipe_live_q <= 2'b00;
        cr_epoch_q     <= cr_epoch_q + 8'd1;
      end else begin
        cr_pipe_live_q <= {cr_pipe_live_q[0], (cr_state_q == CR_ISS)};

        if (cr_rd_v_c && vrf_rd_gnt_i[0]) begin
          cr_rd_pend_q <= 1'b1;
          cr_rd_tag_q  <= cr_rd_tag_c;
        end

        case (cr_state_q)
          CR_IDLE: begin
            if (crypto_req_c) begin
              cr_epoch_q     <= cr_epoch_q + 8'd1;
              cr_chunk_idx_q <= 6'd0;
              cr_chunk_end_q <= cr_in_chunk_end_c;
              cr_illegal_q   <= cr_in_illegal_c;
              cr_elems_q     <= '0;
              cr_op_q        <= exec_op_i;
              cr_form_q      <= exec_form_i;
              cr_vsew_q      <= cr_in_vsew_c;
              cr_vd_q        <= exec_vd_i;
              cr_vs1_q       <= exec_vs1_i;
              cr_vs2_q       <= exec_vs2_i;
              cr_rcon_q      <= exec_scalar_i[4:0];
              cr_vl_q        <= cfg_vl_i;
              cr_vstart_q    <= cfg_vstart_i;
              cr_sha512_q    <= cr_in_sha512_c;
              cr_gen_q       <= exec_gen_i;
              cr_rob_q       <= exec_rob_index_i;
              cr_uop_q       <= exec_uop_index_i;
              if (cr_in_illegal_c || cr_in_noop_c)
                cr_state_q <= CR_FINISH;
              else
                cr_state_q <= CR_RD_VS2_LO;
            end
          end

          CR_RD_VS2_LO: if (cr_rd_rsp_ok_c) begin
            cr_rd_pend_q       <= 1'b0;
            cr_vs2_lo_q[63:0]  <= vrf_rd_rsp_data_i[63:0];
            cr_state_q         <= CR_RD_VS2_HI;
          end
          CR_RD_VS2_HI: if (cr_rd_rsp_ok_c) begin
            cr_rd_pend_q        <= 1'b0;
            cr_vs2_lo_q[127:64] <= vrf_rd_rsp_data_i[63:0];
            if (cr_sha512_q)        cr_state_q <= CR_RD_VS2_HILO;
            else if (cr_need_vs1_c) cr_state_q <= CR_RD_VS1_LO;
            else                    cr_state_q <= CR_RD_VD_LO;
          end
          CR_RD_VS2_HILO: if (cr_rd_rsp_ok_c) begin
            cr_rd_pend_q       <= 1'b0;
            cr_vs2_hi_q[63:0]  <= vrf_rd_rsp_data_i[63:0];
            cr_state_q         <= CR_RD_VS2_HIHI;
          end
          CR_RD_VS2_HIHI: if (cr_rd_rsp_ok_c) begin
            cr_rd_pend_q        <= 1'b0;
            cr_vs2_hi_q[127:64] <= vrf_rd_rsp_data_i[63:0];
            cr_state_q          <= cr_need_vs1_c ? CR_RD_VS1_LO : CR_RD_VD_LO;
          end

          CR_RD_VS1_LO: if (cr_rd_rsp_ok_c) begin
            cr_rd_pend_q       <= 1'b0;
            cr_vs1_lo_q[63:0]  <= vrf_rd_rsp_data_i[63:0];
            cr_state_q         <= CR_RD_VS1_HI;
          end
          CR_RD_VS1_HI: if (cr_rd_rsp_ok_c) begin
            cr_rd_pend_q        <= 1'b0;
            cr_vs1_lo_q[127:64] <= vrf_rd_rsp_data_i[63:0];
            cr_state_q          <= cr_sha512_q ? CR_RD_VS1_HILO : CR_RD_VD_LO;
          end
          CR_RD_VS1_HILO: if (cr_rd_rsp_ok_c) begin
            cr_rd_pend_q       <= 1'b0;
            cr_vs1_hi_q[63:0]  <= vrf_rd_rsp_data_i[63:0];
            cr_state_q         <= CR_RD_VS1_HIHI;
          end
          CR_RD_VS1_HIHI: if (cr_rd_rsp_ok_c) begin
            cr_rd_pend_q        <= 1'b0;
            cr_vs1_hi_q[127:64] <= vrf_rd_rsp_data_i[63:0];
            cr_state_q          <= CR_RD_VD_LO;
          end

          CR_RD_VD_LO: if (cr_rd_rsp_ok_c) begin
            cr_rd_pend_q      <= 1'b0;
            cr_vd_lo_q[63:0]  <= vrf_rd_rsp_data_i[63:0];
            cr_state_q        <= CR_RD_VD_HI;
          end
          CR_RD_VD_HI: if (cr_rd_rsp_ok_c) begin
            cr_rd_pend_q       <= 1'b0;
            cr_vd_lo_q[127:64] <= vrf_rd_rsp_data_i[63:0];
            cr_state_q         <= cr_sha512_q ? CR_RD_VD_HILO : CR_ISS;
          end
          CR_RD_VD_HILO: if (cr_rd_rsp_ok_c) begin
            cr_rd_pend_q      <= 1'b0;
            cr_vd_hi_q[63:0]  <= vrf_rd_rsp_data_i[63:0];
            cr_state_q        <= CR_RD_VD_HIHI;
          end
          CR_RD_VD_HIHI: if (cr_rd_rsp_ok_c) begin
            cr_rd_pend_q       <= 1'b0;
            cr_vd_hi_q[127:64] <= vrf_rd_rsp_data_i[63:0];
            cr_state_q         <= CR_ISS;
          end

          CR_ISS: begin
            cr_state_q <= CR_WAIT;
          end
          CR_WAIT: if (cr_resp_valid_w && cr_pipe_live_q[1]) begin
            cr_last_lat_q <= {4'd0, cr_resp_lat_w};
            if (cr_resp_illegal_w) begin
              cr_illegal_q <= 1'b1;
              cr_state_q   <= CR_FINISH;
            end else begin
              cr_res_lo_q[63:0]   <= cr_resp_lo_w[63:0];
              cr_res_lo_q[127:64] <= (cr_is_clmul_q_c && (({1'b0, cr_elem_base_c} + VL_W'(1)) >= cr_vl_q))
                                     ? cr_vd_lo_q[127:64] : cr_resp_lo_w[127:64];
              cr_res_hi_q         <= cr_resp_hi_w;
              cr_elems_q          <= cr_elems_clamped_c;
              cr_state_q          <= CR_WR_LO;
            end
          end

          CR_WR_LO:   if (vrf_wr_gnt_i[0]) cr_state_q <= CR_WR_HI;
          CR_WR_HI:   if (vrf_wr_gnt_i[0]) cr_state_q <= cr_sha512_q ? CR_WR_HILO : CR_COMP;
          CR_WR_HILO: if (vrf_wr_gnt_i[0]) cr_state_q <= CR_WR_HIHI;
          CR_WR_HIHI: if (vrf_wr_gnt_i[0]) cr_state_q <= CR_COMP;

          CR_COMP: if (comp_ready_i[0]) begin
            if ((cr_chunk_idx_q + cr_chunk_step_c) >= cr_chunk_end_q) begin
              cr_state_q <= CR_FINISH;
            end else begin
              cr_chunk_idx_q <= cr_chunk_idx_q + cr_chunk_step_c;
              cr_state_q     <= CR_RD_VS2_LO;
            end
          end
          CR_FINISH: cr_state_q <= CR_IDLE;
          default:   cr_state_q <= CR_IDLE;
        endcase
      end
    end

    logic cr_active_c;
    assign cr_active_c = (cr_state_q != CR_IDLE);

    assign base_exec_busy       = cr_active_c ? 1'b1 : pool_exec_busy;
    assign base_exec_done       = cr_active_c ? ((cr_state_q == CR_FINISH) && !flush_i) : pool_exec_done;
    assign base_exec_illegal    = cr_active_c ? cr_illegal_q : pool_exec_illegal;
    assign base_exec_trap       = cr_active_c ? 1'b0 : pool_exec_trap;
    assign base_exec_trap_elem  = cr_active_c ? '0 : pool_exec_trap_elem;
    assign base_exec_sat        = cr_active_c ? 1'b0 : pool_exec_sat;
    assign base_exec_elems      = cr_active_c ? cr_elems_q : pool_exec_elems;
    assign base_exec_cur        = cr_active_c ? {1'b0, cr_elem_base_c} : pool_exec_cur;
    assign base_exec_acc        = cr_active_c ? cr_res_lo_q[63:0] : pool_exec_acc;
    assign base_o_last_latency  = cr_active_c ? cr_last_lat_q : pool_o_last_latency;
    assign base_active_slots    = cr_active_c ? 5'd1 : pool_active_slots;

    always_comb begin : p_cr_slot_mux
      if (cr_active_c) begin
        base_vrf_rd_valid   = '0;
        base_vrf_rd_base    = '0;
        base_vrf_rd_elem    = '0;
        base_vrf_rd_sew     = '0;
        base_vrf_rd_lmul    = '0;
        base_vrf_rd_tag     = '0;
        base_vrf_wr_valid   = '0;
        base_vrf_wr_base    = '0;
        base_vrf_wr_elem    = '0;
        base_vrf_wr_sew     = '0;
        base_vrf_wr_lmul    = '0;
        base_vrf_wr_data    = '0;
        base_comp_valid     = '0;
        base_comp_index     = '0;
        base_comp_data      = '0;
        base_comp_gen       = '0;
        base_comp_rob_index = '0;
        base_comp_uop_index = '0;
        base_wave_read_done = '0;
        base_numeric_req    = '0;
        base_numeric_rsp    = '0;

        base_vrf_rd_valid[0]          = cr_rd_v_c && !flush_i;
        base_vrf_rd_base[4:0]         = cr_rd_base_c;
        base_vrf_rd_elem[IDX_W-1:0]   = cr_rd_elem_c;
        base_vrf_rd_sew[2:0]          = 3'd6;
        base_vrf_rd_lmul[3:0]         = 4'd0;
        base_vrf_rd_tag[15:0]         = cr_rd_tag_c;

        base_vrf_wr_valid[0]          = cr_wr_v_c;
        base_vrf_wr_base[4:0]         = cr_wr_base_c;
        base_vrf_wr_elem[IDX_W-1:0]   = cr_wr_elem_c;
        base_vrf_wr_sew[2:0]          = 3'd6;
        base_vrf_wr_lmul[3:0]         = 4'd0;
        base_vrf_wr_data[63:0]        = cr_wr_data_c;

        base_comp_valid[0]                   = (cr_state_q == CR_COMP) && !flush_i;
        base_comp_index[IDX_W-1:0]           = cr_elem_base_c;
        base_comp_data[63:0]                 = cr_res_lo_q[63:0];
        base_comp_gen[GEN_W-1:0]             = cr_gen_q;
        base_comp_rob_index[ROB_INDEX_W-1:0] = cr_rob_q;
        base_comp_uop_index[UOP_INDEX_W-1:0] = cr_uop_q;
        base_wave_read_done[0]               = (cr_state_q >= CR_ISS);
      end else begin
        base_vrf_rd_valid   = pool_vrf_rd_valid;
        base_vrf_rd_base    = pool_vrf_rd_base;
        base_vrf_rd_elem    = pool_vrf_rd_elem;
        base_vrf_rd_sew     = pool_vrf_rd_sew;
        base_vrf_rd_lmul    = pool_vrf_rd_lmul;
        base_vrf_rd_tag     = pool_vrf_rd_tag;
        base_vrf_wr_valid   = pool_vrf_wr_valid;
        base_vrf_wr_base    = pool_vrf_wr_base;
        base_vrf_wr_elem    = pool_vrf_wr_elem;
        base_vrf_wr_sew     = pool_vrf_wr_sew;
        base_vrf_wr_lmul    = pool_vrf_wr_lmul;
        base_vrf_wr_data    = pool_vrf_wr_data;
        base_comp_valid     = pool_comp_valid;
        base_comp_index     = pool_comp_index;
        base_comp_data      = pool_comp_data;
        base_comp_gen       = pool_comp_gen;
        base_comp_rob_index = pool_comp_rob_index;
        base_comp_uop_index = pool_comp_uop_index;
        base_wave_read_done = pool_wave_read_done;
        base_numeric_req    = pool_numeric_req;
        base_numeric_rsp    = pool_numeric_rsp;
      end
    end
  end else begin : g_no_vec_crypto
    assign base_exec_busy      = pool_exec_busy;
    assign base_exec_done      = pool_exec_done;
    assign base_exec_illegal   = pool_exec_illegal;
    assign base_exec_trap      = pool_exec_trap;
    assign base_exec_trap_elem = pool_exec_trap_elem;
    assign base_exec_sat       = pool_exec_sat;
    assign base_exec_elems     = pool_exec_elems;
    assign base_exec_cur       = pool_exec_cur;
    assign base_exec_acc       = pool_exec_acc;
    assign base_o_last_latency = pool_o_last_latency;
    assign base_active_slots   = pool_active_slots;
    assign base_wave_read_done = pool_wave_read_done;
    assign base_numeric_req    = pool_numeric_req;
    assign base_numeric_rsp    = pool_numeric_rsp;
    assign base_comp_valid     = pool_comp_valid;
    assign base_comp_index     = pool_comp_index;
    assign base_comp_data      = pool_comp_data;
    assign base_comp_gen       = pool_comp_gen;
    assign base_comp_rob_index = pool_comp_rob_index;
    assign base_comp_uop_index = pool_comp_uop_index;
    assign base_vrf_rd_valid   = pool_vrf_rd_valid;
    assign base_vrf_rd_base    = pool_vrf_rd_base;
    assign base_vrf_rd_elem    = pool_vrf_rd_elem;
    assign base_vrf_rd_sew     = pool_vrf_rd_sew;
    assign base_vrf_rd_lmul    = pool_vrf_rd_lmul;
    assign base_vrf_rd_tag     = pool_vrf_rd_tag;
    assign base_vrf_wr_valid   = pool_vrf_wr_valid;
    assign base_vrf_wr_base    = pool_vrf_wr_base;
    assign base_vrf_wr_elem    = pool_vrf_wr_elem;
    assign base_vrf_wr_sew     = pool_vrf_wr_sew;
    assign base_vrf_wr_lmul    = pool_vrf_wr_lmul;
    assign base_vrf_wr_data    = pool_vrf_wr_data;
  end

  // ==========================================================================
  // Mandatory RVV 1.0 Integer Vector Divide/Remainder (`vdivu`/`vdiv`/`vremu`/`vrem`)
  // Intercepts `exec_family_i == 5'd18` (`!exec_fp_i`) cleanly above both
  // `g_compact_pipe128` and `g_legacy_pool` using a synthesizable radix-2
  // restoring iterative divider FSM (0 `$div`, 0 `$mod`, 0 `$dlatch`).
  // ==========================================================================
  typedef enum logic [3:0] {
    DIV_IDLE    = 4'd0,
    DIV_STEP    = 4'd1,
    DIV_RD_MASK = 4'd2,
    DIV_RD_VS2  = 4'd3,
    DIV_RD_VS1  = 4'd4,
    DIV_PREP    = 4'd5,
    DIV_RUN     = 4'd6,
    DIV_SIGN    = 4'd7,
    DIV_WR      = 4'd8,
    DIV_COMP    = 4'd9,
    DIV_TAIL_WR = 4'd10,
    DIV_FINISH  = 4'd11
  } div_state_t;

  div_state_t             div_state_q;
  logic                   div_rd_pend_q;
  logic [7:0]             div_epoch_q;
  logic [15:0]            div_rd_tag_q;
  logic                   div_illegal_q;
  logic [1:0]             div_op_q;        // 0=vdivu, 1=vdiv, 2=vremu, 3=vrem
  logic [1:0]             div_form_q;      // 0=.vv, 1=.vx
  logic                   div_mask_en_q;
  logic                   div_vta_q, div_vma_q;
  logic [1:0]             div_sew_q;       // 0=8b, 1=16b, 2=32b, 3=64b
  logic [2:0]             div_lmul_q;      // raw vtype[2:0]
  logic [4:0]             div_vd_q, div_vs1_q, div_vs2_q;
  logic [63:0]            div_scalar_q;
  logic [VL_W-1:0]        div_vl_q, div_vlmax_q, div_cur_q, div_elems_q;
  logic [GEN_W-1:0]       div_gen_q;
  logic [ROB_INDEX_W-1:0] div_rob_q;
  logic [UOP_INDEX_W-1:0] div_uop_q;
  logic [63:0]            div_op_a_q, div_op_b_q;
  logic [63:0]            div_rem_q, div_quo_q, div_div_q, div_res_q;
  logic [6:0]             div_cnt_q;
  logic                   div_q_neg_q, div_r_neg_q;

  logic [2:0]             div_in_vsew_c, div_in_lmul_c;
  logic [VL_W-1:0]        div_in_vlen_elems_c, div_in_vlmax_c;
  logic [4:0]             div_in_vd_base_c;
  logic                   div_in_illegal_c, div_in_noop_c;

  always_comb begin : p_div_in_dec
    div_in_vsew_c       = cfg_vtype_i[5:3];
    div_in_lmul_c       = cfg_vtype_i[2:0];
    div_in_vlen_elems_c = VL_W'(VLEN >> (4'd3 + {2'd0, div_in_vsew_c[1:0]}));
    case (div_in_lmul_c)
      3'd0:    div_in_vlmax_c = div_in_vlen_elems_c;
      3'd1:    div_in_vlmax_c = div_in_vlen_elems_c << 1;
      3'd2:    div_in_vlmax_c = div_in_vlen_elems_c << 2;
      3'd3:    div_in_vlmax_c = div_in_vlen_elems_c << 3;
      3'd5:    div_in_vlmax_c = div_in_vlen_elems_c >> 3;
      3'd6:    div_in_vlmax_c = div_in_vlen_elems_c >> 2;
      3'd7:    div_in_vlmax_c = div_in_vlen_elems_c >> 1;
      default: div_in_vlmax_c = '0;
    endcase
    case (div_in_lmul_c)
      3'd1:    div_in_vd_base_c = exec_vd_i & 5'b11110;
      3'd2:    div_in_vd_base_c = exec_vd_i & 5'b11100;
      3'd3:    div_in_vd_base_c = exec_vd_i & 5'b11000;
      default: div_in_vd_base_c = exec_vd_i;
    endcase
    div_in_illegal_c = cfg_vtype_i[63] ||
                       (div_in_vsew_c > 3'd3) ||
                       (div_in_lmul_c == 3'd4) ||
                       ((div_in_lmul_c == 3'd5) && (div_in_vsew_c != 3'd0)) ||
                       ((div_in_lmul_c == 3'd6) && (div_in_vsew_c > 3'd1)) ||
                       ((div_in_lmul_c == 3'd7) && (div_in_vsew_c > 3'd2)) ||
                       (exec_form_i > 2'd1) ||
                       (exec_op_i > 4'd3) ||
                       (exec_mask_en_i && (div_in_vd_base_c == 5'd0));
    div_in_noop_c = (cfg_vl_i == '0) || ({1'b0, cfg_vstart_i} >= cfg_vl_i);
  end

  logic [2:0]  div_vrf_sew_c;
  logic [3:0]  div_vrf_lmul_c;
  logic [63:0] div_sew_mask_c, div_int_min_c;
  logic [63:0] div_a_u_c, div_b_u_c, div_a_mag_c, div_b_mag_c;
  logic        div_is_signed_c, div_is_rem_c, div_a_neg_c, div_b_neg_c;
  logic [64:0] div_rem_shift_c, div_diff_c;
  logic [63:0] div_q_signed_c, div_r_signed_c;

  always_comb begin : p_div_arith_comb
    div_vrf_sew_c = {1'b0, div_sew_q} + 3'd3;
    case (div_lmul_q)
      3'd0:    div_vrf_lmul_c = 4'd0;
      3'd1:    div_vrf_lmul_c = 4'd1;
      3'd2:    div_vrf_lmul_c = 4'd2;
      3'd3:    div_vrf_lmul_c = 4'd3;
      3'd5:    div_vrf_lmul_c = 4'hD; // -3 (mf8)
      3'd6:    div_vrf_lmul_c = 4'hE; // -2 (mf4)
      3'd7:    div_vrf_lmul_c = 4'hF; // -1 (mf2)
      default: div_vrf_lmul_c = 4'd0;
    endcase
    case (div_sew_q)
      2'd0: begin
        div_sew_mask_c = 64'h0000_0000_0000_00FF;
        div_int_min_c  = 64'h0000_0000_0000_0080;
      end
      2'd1: begin
        div_sew_mask_c = 64'h0000_0000_0000_FFFF;
        div_int_min_c  = 64'h0000_0000_0000_8000;
      end
      2'd2: begin
        div_sew_mask_c = 64'h0000_0000_FFFF_FFFF;
        div_int_min_c  = 64'h0000_0000_8000_0000;
      end
      default: begin
        div_sew_mask_c = 64'hFFFF_FFFF_FFFF_FFFF;
        div_int_min_c  = 64'h8000_0000_0000_0000;
      end
    endcase
    div_is_signed_c = div_op_q[0];
    div_is_rem_c    = div_op_q[1];
    div_a_u_c       = div_op_a_q & div_sew_mask_c;
    div_b_u_c       = div_op_b_q & div_sew_mask_c;
    div_a_neg_c     = div_is_signed_c && |(div_a_u_c & div_int_min_c);
    div_b_neg_c     = div_is_signed_c && |(div_b_u_c & div_int_min_c);
    div_a_mag_c     = div_a_neg_c ? ((~div_a_u_c + 64'd1) & div_sew_mask_c) : div_a_u_c;
    div_b_mag_c     = div_b_neg_c ? ((~div_b_u_c + 64'd1) & div_sew_mask_c) : div_b_u_c;
    div_rem_shift_c = {div_rem_q, div_quo_q[63]};
    div_diff_c      = div_rem_shift_c - {1'b0, div_div_q};
    div_q_signed_c  = div_q_neg_q ? ((~div_quo_q + 64'd1) & div_sew_mask_c) : (div_quo_q & div_sew_mask_c);
    div_r_signed_c  = div_r_neg_q ? ((~div_rem_q + 64'd1) & div_sew_mask_c) : (div_rem_q & div_sew_mask_c);
  end

  logic             div_rd_v_c, div_wr_v_c, div_rd_rsp_ok_c;
  logic [4:0]       div_rd_base_c;
  logic [IDX_W-1:0] div_rd_elem_c;
  logic [2:0]       div_rd_sew_c;
  logic [3:0]       div_rd_lmul_c;
  logic [15:0]      div_rd_tag_c;
  logic [63:0]      div_wr_data_c;

  assign div_rd_tag_c    = {div_epoch_q, 4'hD, div_state_q};
  assign div_rd_rsp_ok_c = vrf_rd_rsp_valid_i[0] && div_rd_pend_q && !flush_i &&
                           (vrf_rd_rsp_tag_i[0 +: 16] == div_rd_tag_q);
  logic [7:0] div_mask_byte_c;
  assign div_mask_byte_c = vrf_rd_rsp_data_i[7:0];

  always_comb begin : p_div_vrf_drv
    div_rd_v_c    = 1'b0;
    div_rd_base_c = 5'd0;
    div_rd_elem_c = div_cur_q[IDX_W-1:0];
    div_rd_sew_c  = div_vrf_sew_c;
    div_rd_lmul_c = div_vrf_lmul_c;
    case (div_state_q)
      DIV_RD_MASK: begin
        div_rd_v_c    = !div_rd_pend_q;
        div_rd_base_c = 5'd0;
        div_rd_elem_c = {3'd0, div_cur_q[IDX_W-1:3]};
        div_rd_sew_c  = 3'd3;
        div_rd_lmul_c = 4'd0;
      end
      DIV_RD_VS2: begin
        div_rd_v_c    = !div_rd_pend_q;
        div_rd_base_c = div_vs2_q;
      end
      DIV_RD_VS1: begin
        div_rd_v_c    = !div_rd_pend_q;
        div_rd_base_c = div_vs1_q;
      end
      default: div_rd_v_c = 1'b0;
    endcase

    div_wr_v_c    = ((div_state_q == DIV_WR) || (div_state_q == DIV_TAIL_WR)) && !flush_i;
    div_wr_data_c = (div_state_q == DIV_TAIL_WR) ? div_sew_mask_c : div_res_q;
  end

  always_ff @(posedge clk_i) begin : p_div_fsm
    if (rst_i) begin
      div_state_q   <= DIV_IDLE;
      div_rd_pend_q <= 1'b0;
      div_epoch_q   <= 8'd0;
      div_rd_tag_q  <= 16'd0;
      div_illegal_q <= 1'b0;
      div_op_q      <= 2'd0;
      div_form_q    <= 2'd0;
      div_mask_en_q <= 1'b0;
      div_vta_q     <= 1'b0;
      div_vma_q     <= 1'b0;
      div_sew_q     <= 2'd0;
      div_lmul_q    <= 3'd0;
      div_vd_q      <= 5'd0;
      div_vs1_q     <= 5'd0;
      div_vs2_q     <= 5'd0;
      div_scalar_q  <= 64'd0;
      div_vl_q      <= '0;
      div_vlmax_q   <= '0;
      div_cur_q     <= '0;
      div_elems_q   <= '0;
      div_gen_q     <= '0;
      div_rob_q     <= '0;
      div_uop_q     <= '0;
      div_op_a_q    <= 64'd0;
      div_op_b_q    <= 64'd0;
      div_rem_q     <= 64'd0;
      div_quo_q     <= 64'd0;
      div_div_q     <= 64'd0;
      div_res_q     <= 64'd0;
      div_cnt_q     <= 7'd0;
      div_q_neg_q   <= 1'b0;
      div_r_neg_q   <= 1'b0;
    end else if (flush_i) begin
      div_state_q   <= DIV_IDLE;
      div_rd_pend_q <= 1'b0;
      div_epoch_q   <= div_epoch_q + 8'd1;
    end else begin
      if (div_rd_v_c && vrf_rd_gnt_i[0]) begin
        div_rd_pend_q <= 1'b1;
        div_rd_tag_q  <= div_rd_tag_c;
      end

      case (div_state_q)
        DIV_IDLE: begin
          if (div_req_c) begin
            div_epoch_q   <= div_epoch_q + 8'd1;
            div_rd_pend_q <= 1'b0;
            div_illegal_q <= div_in_illegal_c;
            div_op_q      <= exec_op_i[1:0];
            div_form_q    <= exec_form_i;
            div_mask_en_q <= exec_mask_en_i;
            div_vta_q     <= cfg_vtype_i[6];
            div_vma_q     <= cfg_vtype_i[7];
            div_sew_q     <= cfg_vtype_i[4:3];
            div_lmul_q    <= cfg_vtype_i[2:0];
            div_vd_q      <= exec_vd_i;
            div_vs1_q     <= exec_vs1_i;
            div_vs2_q     <= exec_vs2_i;
            div_scalar_q  <= exec_scalar_i;
            div_vl_q      <= cfg_vl_i;
            div_vlmax_q   <= div_in_vlmax_c;
            div_cur_q     <= {1'b0, cfg_vstart_i};
            div_elems_q   <= '0;
            div_gen_q     <= exec_gen_i;
            div_rob_q     <= exec_rob_index_i;
            div_uop_q     <= exec_uop_index_i;
            if (div_in_illegal_c || div_in_noop_c)
              div_state_q <= DIV_FINISH;
            else
              div_state_q <= DIV_STEP;
          end
        end

        DIV_STEP: begin
          if (div_cur_q >= div_vlmax_q) begin
            div_state_q <= DIV_FINISH;
          end else if (div_cur_q >= div_vl_q) begin
            if (div_vta_q) begin
              div_res_q   <= div_sew_mask_c;
              div_state_q <= DIV_TAIL_WR;
            end else begin
              div_state_q <= DIV_FINISH;
            end
          end else if (div_mask_en_q) begin
            div_state_q <= DIV_RD_MASK;
          end else begin
            div_state_q <= DIV_RD_VS2;
          end
        end

        DIV_RD_MASK: if (div_rd_rsp_ok_c) begin
          div_rd_pend_q <= 1'b0;
          if (div_mask_byte_c[div_cur_q[2:0]]) begin
            div_state_q <= DIV_RD_VS2;
          end else if (div_vma_q) begin
            div_res_q   <= div_sew_mask_c;
            div_state_q <= DIV_WR;
          end else begin
            div_res_q   <= 64'd0;
            div_state_q <= DIV_COMP;
          end
        end

        DIV_RD_VS2: if (div_rd_rsp_ok_c) begin
          div_rd_pend_q <= 1'b0;
          div_op_a_q    <= vrf_rd_rsp_data_i[63:0];
          if (div_form_q == 2'd0) begin
            div_state_q <= DIV_RD_VS1;
          end else begin
            div_op_b_q  <= div_scalar_q;
            div_state_q <= DIV_PREP;
          end
        end

        DIV_RD_VS1: if (div_rd_rsp_ok_c) begin
          div_rd_pend_q <= 1'b0;
          div_op_b_q    <= vrf_rd_rsp_data_i[63:0];
          div_state_q   <= DIV_PREP;
        end

        DIV_PREP: begin
          if (div_b_u_c == 64'd0) begin
`ifdef MOSAIC_VEC_DIV_MUTANT_ZERO_RET_ZERO
            // NEGATIVE CONTROL: divide-by-zero returns 0 instead of RVV 1.0 all-1s / -1
            div_res_q <= div_is_rem_c ? div_a_u_c : 64'd0;
`else
            div_res_q <= div_is_rem_c ? div_a_u_c : div_sew_mask_c;
`endif
            div_state_q <= DIV_WR;
          end else if (div_is_signed_c && (div_a_u_c == div_int_min_c) &&
                       (div_b_u_c == div_sew_mask_c)) begin
            // RVV 1.0 signed overflow: INT_MIN / -1 = INT_MIN, INT_MIN % -1 = 0
            div_res_q   <= div_is_rem_c ? 64'd0 : div_int_min_c;
            div_state_q <= DIV_WR;
          end else begin
            div_rem_q   <= 64'd0;
            div_div_q   <= div_b_mag_c;
            div_q_neg_q <= div_a_neg_c ^ div_b_neg_c;
            div_r_neg_q <= div_a_neg_c;
            case (div_sew_q)
              2'd0: begin div_quo_q <= {div_a_mag_c[7:0],  56'd0}; div_cnt_q <= 7'd8;  end
              2'd1: begin div_quo_q <= {div_a_mag_c[15:0], 48'd0}; div_cnt_q <= 7'd16; end
              2'd2: begin div_quo_q <= {div_a_mag_c[31:0], 32'd0}; div_cnt_q <= 7'd32; end
              default: begin div_quo_q <= div_a_mag_c;             div_cnt_q <= 7'd64; end
            endcase
            div_state_q <= DIV_RUN;
          end
        end

        DIV_RUN: begin
          if (!div_diff_c[64]) begin
            div_rem_q <= div_diff_c[63:0];
            div_quo_q <= {div_quo_q[62:0], 1'b1};
          end else begin
            div_rem_q <= div_rem_shift_c[63:0];
            div_quo_q <= {div_quo_q[62:0], 1'b0};
          end
          div_cnt_q <= div_cnt_q - 7'd1;
          if (div_cnt_q == 7'd1) begin
            div_state_q <= DIV_SIGN;
          end
        end

        DIV_SIGN: begin
          div_res_q   <= div_is_rem_c ? div_r_signed_c : div_q_signed_c;
          div_state_q <= DIV_WR;
        end

        DIV_WR: if (vrf_wr_gnt_i[0]) begin
          div_state_q <= DIV_COMP;
        end

        DIV_COMP: if (comp_ready_i[0]) begin
          div_elems_q <= div_elems_q + VL_W'(1);
          div_cur_q   <= div_cur_q + VL_W'(1);
          div_state_q <= DIV_STEP;
        end

        DIV_TAIL_WR: if (vrf_wr_gnt_i[0]) begin
          div_cur_q   <= div_cur_q + VL_W'(1);
          div_state_q <= DIV_STEP;
        end

        DIV_FINISH: div_state_q <= DIV_IDLE;
        default:    div_state_q <= DIV_IDLE;
      endcase
    end
  end

  // ==========================================================================
  // Mandatory RVV 1.0 Mask Prefix-Count & Element-Index (`viota.m` / `vid.v`)
  // Intercepts `exec_family_i == 5'd19` (`!exec_fp_i`, op 0 = viota.m, op 1 =
  // vid.v) cleanly above both `g_compact_pipe128` and `g_legacy_pool`.
  // Synthesizable (0 `$dlatch`, 0 `$div`, 0 `$mod`), enforcing exact RVV 1.0
  // legality:
  //   - `viota.m`: `vstart != 0` traps illegal; `vd` group overlapping single
  //     source mask register `vs2` traps illegal; masked `vd` overlapping `v0`
  //     traps illegal; unaligned `vd` for LMUL > 1 traps illegal.
  //   - `vid.v`: `vs2 != 0` traps illegal; masked `vd` overlapping `v0` traps
  //     illegal; unaligned `vd` for LMUL > 1 traps illegal; supports `vstart`
  //     resume (prestart elements untouched; `vstart >= vl` is no-op).
  // ==========================================================================
  typedef enum logic [3:0] {
    VI_IDLE    = 4'd0,
    VI_STEP    = 4'd1,
    VI_RD_MASK = 4'd2,
    VI_RD_VS2  = 4'd3,
    VI_WR      = 4'd4,
    VI_COMP    = 4'd5,
    VI_TAIL_WR = 4'd6,
    VI_FINISH  = 4'd7
  } vi_state_t;

  vi_state_t              vi_state_q;
  logic                   vi_rd_pend_q;
  logic [7:0]             vi_epoch_q;
  logic [15:0]            vi_rd_tag_q;
  logic                   vi_illegal_q;
  logic                   vi_is_vid_q;     // 0 = viota.m, 1 = vid.v
  logic                   vi_mask_en_q;
  logic                   vi_vta_q, vi_vma_q;
  logic [1:0]             vi_sew_q;        // 0=8b, 1=16b, 2=32b, 3=64b
  logic [2:0]             vi_lmul_q;       // raw vtype[2:0]
  logic [4:0]             vi_vd_q, vi_vs2_q;
  logic [VL_W-1:0]        vi_vl_q, vi_vlmax_q, vi_cur_q, vi_sum_q, vi_elems_q;
  logic [63:0]            vi_res_q;
  logic [GEN_W-1:0]       vi_gen_q;
  logic [ROB_INDEX_W-1:0] vi_rob_q;
  logic [UOP_INDEX_W-1:0] vi_uop_q;

  logic [2:0]             vi_in_vsew_c, vi_in_lmul_c;
  logic [VL_W-1:0]        vi_in_vlen_elems_c, vi_in_vlmax_c;
  logic [4:0]             vi_in_vd_align_mask_c, vi_in_vd_base_c;
  logic                   vi_in_vd_unaligned_c, vi_in_vs2_overlap_c;
  logic                   vi_in_illegal_c, vi_in_noop_c;

  always_comb begin : p_viota_in_dec
    vi_in_vsew_c       = cfg_vtype_i[5:3];
    vi_in_lmul_c       = cfg_vtype_i[2:0];
    vi_in_vlen_elems_c = VL_W'(VLEN >> (4'd3 + {2'd0, vi_in_vsew_c[1:0]}));
    case (vi_in_lmul_c)
      3'd0:    vi_in_vlmax_c = vi_in_vlen_elems_c;
      3'd1:    vi_in_vlmax_c = vi_in_vlen_elems_c << 1;
      3'd2:    vi_in_vlmax_c = vi_in_vlen_elems_c << 2;
      3'd3:    vi_in_vlmax_c = vi_in_vlen_elems_c << 3;
      3'd5:    vi_in_vlmax_c = vi_in_vlen_elems_c >> 3;
      3'd6:    vi_in_vlmax_c = vi_in_vlen_elems_c >> 2;
      3'd7:    vi_in_vlmax_c = vi_in_vlen_elems_c >> 1;
      default: vi_in_vlmax_c = '0;
    endcase
    case (vi_in_lmul_c)
      3'd1:    vi_in_vd_align_mask_c = 5'b11110;
      3'd2:    vi_in_vd_align_mask_c = 5'b11100;
      3'd3:    vi_in_vd_align_mask_c = 5'b11000;
      default: vi_in_vd_align_mask_c = 5'b11111;
    endcase
    vi_in_vd_base_c      = exec_vd_i & vi_in_vd_align_mask_c;
    vi_in_vd_unaligned_c = (vi_in_vd_base_c != exec_vd_i);
    // Source mask vs2 is a single vector register (EMUL=1): it overlaps the
    // destination group [vd_base, vd_base + grp_regs - 1] iff their aligned
    // bases match.
    vi_in_vs2_overlap_c  = ((exec_vs2_i & vi_in_vd_align_mask_c) == vi_in_vd_base_c);

    vi_in_illegal_c = cfg_vtype_i[63] ||
                      (vi_in_vsew_c > 3'd3) ||
                      (vi_in_lmul_c == 3'd4) ||
                      ((vi_in_lmul_c == 3'd5) && (vi_in_vsew_c != 3'd0)) ||
                      ((vi_in_lmul_c == 3'd6) && (vi_in_vsew_c > 3'd1)) ||
                      ((vi_in_lmul_c == 3'd7) && (vi_in_vsew_c > 3'd2)) ||
                      (exec_form_i != 2'd0) ||
                      (exec_op_i > 4'd1) ||
                      vi_in_vd_unaligned_c ||
                      (exec_mask_en_i && (vi_in_vd_base_c == 5'd0)) ||
                      ((exec_op_i == 4'd0) && ((cfg_vstart_i != '0) || vi_in_vs2_overlap_c)) ||
                      ((exec_op_i == 4'd1) && (exec_vs2_i != 5'd0));
    vi_in_noop_c = (cfg_vl_i == '0) || ({1'b0, cfg_vstart_i} >= cfg_vl_i);
  end

  logic [2:0]  vi_vrf_sew_c;
  logic [3:0]  vi_vrf_lmul_c;
  logic [63:0] vi_sew_mask_c;

  always_comb begin : p_viota_geom_comb
    vi_vrf_sew_c = {1'b0, vi_sew_q} + 3'd3;
    case (vi_lmul_q)
      3'd0:    vi_vrf_lmul_c = 4'd0;
      3'd1:    vi_vrf_lmul_c = 4'd1;
      3'd2:    vi_vrf_lmul_c = 4'd2;
      3'd3:    vi_vrf_lmul_c = 4'd3;
      3'd5:    vi_vrf_lmul_c = 4'hD; // -3 (mf8)
      3'd6:    vi_vrf_lmul_c = 4'hE; // -2 (mf4)
      3'd7:    vi_vrf_lmul_c = 4'hF; // -1 (mf2)
      default: vi_vrf_lmul_c = 4'd0;
    endcase
    case (vi_sew_q)
      2'd0:    vi_sew_mask_c = 64'h0000_0000_0000_00FF;
      2'd1:    vi_sew_mask_c = 64'h0000_0000_0000_FFFF;
      2'd2:    vi_sew_mask_c = 64'h0000_0000_FFFF_FFFF;
      default: vi_sew_mask_c = 64'hFFFF_FFFF_FFFF_FFFF;
    endcase
  end

  logic             vi_rd_v_c, vi_wr_v_c, vi_rd_rsp_ok_c;
  logic [4:0]       vi_rd_base_c;
  logic [IDX_W-1:0] vi_rd_elem_c;
  logic [15:0]      vi_rd_tag_c;
  logic [63:0]      vi_wr_data_c;
  logic [7:0]       vi_mask_byte_c;

  assign vi_rd_tag_c    = {vi_epoch_q, 4'hA, vi_state_q};
  assign vi_rd_rsp_ok_c = vrf_rd_rsp_valid_i[0] && vi_rd_pend_q && !flush_i &&
                          (vrf_rd_rsp_tag_i[0 +: 16] == vi_rd_tag_q);
  assign vi_mask_byte_c = vrf_rd_rsp_data_i[7:0];

  always_comb begin : p_viota_vrf_drv
    vi_rd_v_c    = 1'b0;
    vi_rd_base_c = 5'd0;
    vi_rd_elem_c = {3'd0, vi_cur_q[IDX_W-1:3]};
    case (vi_state_q)
      VI_RD_MASK: begin
        vi_rd_v_c    = !vi_rd_pend_q;
        vi_rd_base_c = 5'd0;
      end
      VI_RD_VS2: begin
        vi_rd_v_c    = !vi_rd_pend_q;
        vi_rd_base_c = vi_vs2_q;
      end
      default: vi_rd_v_c = 1'b0;
    endcase
    vi_wr_v_c    = ((vi_state_q == VI_WR) || (vi_state_q == VI_TAIL_WR)) && !flush_i;
    vi_wr_data_c = (vi_state_q == VI_TAIL_WR) ? vi_sew_mask_c : vi_res_q;
  end

  always_ff @(posedge clk_i) begin : p_viota_fsm
    if (rst_i) begin
      vi_state_q   <= VI_IDLE;
      vi_rd_pend_q <= 1'b0;
      vi_epoch_q   <= 8'd0;
      vi_rd_tag_q  <= 16'd0;
      vi_illegal_q <= 1'b0;
      vi_is_vid_q  <= 1'b0;
      vi_mask_en_q <= 1'b0;
      vi_vta_q     <= 1'b0;
      vi_vma_q     <= 1'b0;
      vi_sew_q     <= 2'd0;
      vi_lmul_q    <= 3'd0;
      vi_vd_q      <= 5'd0;
      vi_vs2_q     <= 5'd0;
      vi_vl_q      <= '0;
      vi_vlmax_q   <= '0;
      vi_cur_q     <= '0;
      vi_sum_q     <= '0;
      vi_elems_q   <= '0;
      vi_res_q     <= 64'd0;
      vi_gen_q     <= '0;
      vi_rob_q     <= '0;
      vi_uop_q     <= '0;
    end else if (flush_i) begin
      vi_state_q   <= VI_IDLE;
      vi_rd_pend_q <= 1'b0;
      vi_epoch_q   <= vi_epoch_q + 8'd1;
    end else begin
      if (vi_rd_v_c && vrf_rd_gnt_i[0]) begin
        vi_rd_pend_q <= 1'b1;
        vi_rd_tag_q  <= vi_rd_tag_c;
      end

      case (vi_state_q)
        VI_IDLE: begin
          if (viota_req_c) begin
            vi_epoch_q   <= vi_epoch_q + 8'd1;
            vi_rd_pend_q <= 1'b0;
            vi_illegal_q <= vi_in_illegal_c;
            vi_is_vid_q  <= exec_op_i[0];
            vi_mask_en_q <= exec_mask_en_i;
            vi_vta_q     <= cfg_vtype_i[6];
            vi_vma_q     <= cfg_vtype_i[7];
            vi_sew_q     <= cfg_vtype_i[4:3];
            vi_lmul_q    <= cfg_vtype_i[2:0];
            vi_vd_q      <= exec_vd_i;
            vi_vs2_q     <= exec_vs2_i;
            vi_vl_q      <= cfg_vl_i;
            vi_vlmax_q   <= vi_in_vlmax_c;
            vi_cur_q     <= {1'b0, cfg_vstart_i};
            vi_sum_q     <= '0;
            vi_elems_q   <= '0;
            vi_res_q     <= 64'd0;
            vi_gen_q     <= exec_gen_i;
            vi_rob_q     <= exec_rob_index_i;
            vi_uop_q     <= exec_uop_index_i;
            if (vi_in_illegal_c || vi_in_noop_c)
              vi_state_q <= VI_FINISH;
            else
              vi_state_q <= VI_STEP;
          end
        end

        VI_STEP: begin
          if (vi_cur_q >= vi_vlmax_q) begin
            vi_state_q <= VI_FINISH;
          end else if (vi_cur_q >= vi_vl_q) begin
            if (vi_vta_q) begin
              vi_res_q   <= vi_sew_mask_c;
              vi_state_q <= VI_TAIL_WR;
            end else begin
              vi_state_q <= VI_FINISH;
            end
          end else if (vi_mask_en_q) begin
            vi_state_q <= VI_RD_MASK;
          end else if (vi_is_vid_q) begin
            vi_res_q   <= {{(64-VL_W){1'b0}}, vi_cur_q} & vi_sew_mask_c;
            vi_state_q <= VI_WR;
          end else begin
            vi_state_q <= VI_RD_VS2;
          end
        end

        VI_RD_MASK: if (vi_rd_rsp_ok_c) begin
          vi_rd_pend_q <= 1'b0;
          if (vi_mask_byte_c[vi_cur_q[2:0]]) begin
            if (vi_is_vid_q) begin
`ifdef MOSAIC_VEC_MUTANT_BAD_VIOTA_VID
              // NEGATIVE CONTROL: vid.v writes compressed active count instead
              // of architectural element index i (breaks Astra's dual-check).
              vi_res_q   <= {{(64-VL_W){1'b0}}, vi_sum_q} & vi_sew_mask_c;
              vi_sum_q   <= vi_sum_q + VL_W'(1);
`else
              vi_res_q   <= {{(64-VL_W){1'b0}}, vi_cur_q} & vi_sew_mask_c;
`endif
              vi_state_q <= VI_WR;
            end else begin
              vi_state_q <= VI_RD_VS2;
            end
          end else if (vi_vma_q) begin
            vi_res_q   <= vi_sew_mask_c;
            vi_state_q <= VI_WR;
          end else begin
            vi_res_q   <= 64'd0;
            vi_state_q <= VI_COMP;
          end
        end

        VI_RD_VS2: if (vi_rd_rsp_ok_c) begin
          vi_rd_pend_q <= 1'b0;
`ifdef MOSAIC_VEC_MUTANT_BAD_VIOTA_VID
          // NEGATIVE CONTROL: viota.m writes inclusive prefix count instead of
          // strict preceding count (off-by-1 whenever vs2[i] == 1).
          vi_res_q     <= {{(64-VL_W){1'b0}}, vi_sum_q + {{(VL_W-1){1'b0}}, vi_mask_byte_c[vi_cur_q[2:0]]}} & vi_sew_mask_c;
`else
          vi_res_q     <= {{(64-VL_W){1'b0}}, vi_sum_q} & vi_sew_mask_c;
`endif
          vi_sum_q     <= vi_sum_q + {{(VL_W-1){1'b0}}, vi_mask_byte_c[vi_cur_q[2:0]]};
          vi_state_q   <= VI_WR;
        end

        VI_WR: if (vrf_wr_gnt_i[0]) begin
          vi_state_q <= VI_COMP;
        end

        VI_COMP: if (comp_ready_i[0]) begin
          vi_elems_q <= vi_elems_q + VL_W'(1);
          vi_cur_q   <= vi_cur_q + VL_W'(1);
          vi_state_q <= VI_STEP;
        end

        VI_TAIL_WR: if (vrf_wr_gnt_i[0]) begin
          vi_cur_q   <= vi_cur_q + VL_W'(1);
          vi_state_q <= VI_STEP;
        end

        VI_FINISH: vi_state_q <= VI_IDLE;
        default:   vi_state_q <= VI_IDLE;
      endcase
    end
  end

  logic div_active_c, vi_active_c;
  assign div_active_c = (div_state_q != DIV_IDLE);
  assign vi_active_c  = (vi_state_q  != VI_IDLE);

  assign exec_busy_o       = div_active_c ? 1'b1 : (vi_active_c ? 1'b1 : base_exec_busy);
  assign exec_done_o       = div_active_c ? ((div_state_q == DIV_FINISH) && !flush_i)
                           : (vi_active_c ? ((vi_state_q  == VI_FINISH)  && !flush_i)
                                          : base_exec_done);
  assign exec_illegal_o    = div_active_c ? div_illegal_q
                           : (vi_active_c ? vi_illegal_q : base_exec_illegal);
  assign exec_trap_o       = (div_active_c || vi_active_c) ? 1'b0 : base_exec_trap;
  assign exec_trap_elem_o  = (div_active_c || vi_active_c) ? '0 : base_exec_trap_elem;
  assign exec_sat_o        = (div_active_c || vi_active_c) ? 1'b0 : base_exec_sat;
  assign exec_elems_o      = div_active_c ? div_elems_q
                           : (vi_active_c ? vi_elems_q : base_exec_elems);
  assign exec_cur_o        = div_active_c ? div_cur_q
                           : (vi_active_c ? vi_cur_q : base_exec_cur);
  assign exec_acc_o        = div_active_c ? div_res_q
                           : (vi_active_c ? vi_res_q : base_exec_acc);
  assign fflags_pending_o  = pool_fflags_pending;
  assign fflags_arch_o     = pool_fflags_arch;
  assign o_commit_o        = pool_o_commit;
  assign o_commit_fflags_o = pool_o_commit_fflags;
  assign o_commit_ctr_o    = pool_o_commit_ctr;
  assign o_macro_pending_o = pool_o_macro_pending;
  assign o_src_rd_ctr_o    = pool_o_src_rd_ctr;
  assign o_fpu_issues_o    = pool_o_fpu_issues;
  assign o_fpu_latency_o   = pool_o_fpu_latency;
  assign o_last_latency_o  = (div_active_c || vi_active_c) ? 8'd1 : base_o_last_latency;
  assign active_slots_o    = (div_active_c || vi_active_c) ? 5'd1 : base_active_slots;

  always_comb begin : p_div_slot_mux
    if (div_active_c) begin
      vrf_rd_valid_o   = '0;
      vrf_rd_base_o    = '0;
      vrf_rd_elem_o    = '0;
      vrf_rd_sew_o     = '0;
      vrf_rd_lmul_o    = '0;
      vrf_rd_tag_o     = '0;
      vrf_wr_valid_o   = '0;
      vrf_wr_base_o    = '0;
      vrf_wr_elem_o    = '0;
      vrf_wr_sew_o     = '0;
      vrf_wr_lmul_o    = '0;
      vrf_wr_data_o    = '0;
      comp_valid_o     = '0;
      comp_index_o     = '0;
      comp_data_o      = '0;
      comp_gen_o       = '0;
      comp_rob_index_o = '0;
      comp_uop_index_o = '0;
      wave_read_done_o = '0;
      numeric_req_o    = '0;
      numeric_rsp_o    = '0;

      vrf_rd_valid_o[0]          = div_rd_v_c && !flush_i;
      vrf_rd_base_o[4:0]         = div_rd_base_c;
      vrf_rd_elem_o[IDX_W-1:0]   = div_rd_elem_c;
      vrf_rd_sew_o[2:0]          = div_rd_sew_c;
      vrf_rd_lmul_o[3:0]         = div_rd_lmul_c;
      vrf_rd_tag_o[15:0]         = div_rd_tag_c;

      vrf_wr_valid_o[0]          = div_wr_v_c;
      vrf_wr_base_o[4:0]         = div_vd_q;
      vrf_wr_elem_o[IDX_W-1:0]   = div_cur_q[IDX_W-1:0];
      vrf_wr_sew_o[2:0]          = div_vrf_sew_c;
      vrf_wr_lmul_o[3:0]         = div_vrf_lmul_c;
      vrf_wr_data_o[63:0]        = div_wr_data_c;

      comp_valid_o[0]                   = (div_state_q == DIV_COMP) && !flush_i;
      comp_index_o[IDX_W-1:0]           = div_cur_q[IDX_W-1:0];
      comp_data_o[63:0]                 = div_res_q;
      comp_gen_o[GEN_W-1:0]             = div_gen_q;
      comp_rob_index_o[ROB_INDEX_W-1:0] = div_rob_q;
      comp_uop_index_o[UOP_INDEX_W-1:0] = div_uop_q;
      wave_read_done_o[0]               = (div_state_q >= DIV_PREP);
    end else if (vi_active_c) begin
      vrf_rd_valid_o   = '0;
      vrf_rd_base_o    = '0;
      vrf_rd_elem_o    = '0;
      vrf_rd_sew_o     = '0;
      vrf_rd_lmul_o    = '0;
      vrf_rd_tag_o     = '0;
      vrf_wr_valid_o   = '0;
      vrf_wr_base_o    = '0;
      vrf_wr_elem_o    = '0;
      vrf_wr_sew_o     = '0;
      vrf_wr_lmul_o    = '0;
      vrf_wr_data_o    = '0;
      comp_valid_o     = '0;
      comp_index_o     = '0;
      comp_data_o      = '0;
      comp_gen_o       = '0;
      comp_rob_index_o = '0;
      comp_uop_index_o = '0;
      wave_read_done_o = '0;
      numeric_req_o    = '0;
      numeric_rsp_o    = '0;

      vrf_rd_valid_o[0]          = vi_rd_v_c && !flush_i;
      vrf_rd_base_o[4:0]         = vi_rd_base_c;
      vrf_rd_elem_o[IDX_W-1:0]   = vi_rd_elem_c;
      vrf_rd_sew_o[2:0]          = 3'd3; // mask byte read (8-bit)
      vrf_rd_lmul_o[3:0]         = 4'd0; // single mask register (EMUL=1)
      vrf_rd_tag_o[15:0]         = vi_rd_tag_c;

      vrf_wr_valid_o[0]          = vi_wr_v_c;
      vrf_wr_base_o[4:0]         = vi_vd_q;
      vrf_wr_elem_o[IDX_W-1:0]   = vi_cur_q[IDX_W-1:0];
      vrf_wr_sew_o[2:0]          = vi_vrf_sew_c;
      vrf_wr_lmul_o[3:0]         = vi_vrf_lmul_c;
      vrf_wr_data_o[63:0]        = vi_wr_data_c;

      comp_valid_o[0]                   = (vi_state_q == VI_COMP) && !flush_i;
      comp_index_o[IDX_W-1:0]           = vi_cur_q[IDX_W-1:0];
      comp_data_o[63:0]                 = vi_res_q;
      comp_gen_o[GEN_W-1:0]             = vi_gen_q;
      comp_rob_index_o[ROB_INDEX_W-1:0] = vi_rob_q;
      comp_uop_index_o[UOP_INDEX_W-1:0] = vi_uop_q;
      wave_read_done_o[0]               = (vi_state_q >= VI_WR);
    end else begin
      vrf_rd_valid_o   = base_vrf_rd_valid;
      vrf_rd_base_o    = base_vrf_rd_base;
      vrf_rd_elem_o    = base_vrf_rd_elem;
      vrf_rd_sew_o     = base_vrf_rd_sew;
      vrf_rd_lmul_o    = base_vrf_rd_lmul;
      vrf_rd_tag_o     = base_vrf_rd_tag;
      vrf_wr_valid_o   = base_vrf_wr_valid;
      vrf_wr_base_o    = base_vrf_wr_base;
      vrf_wr_elem_o    = base_vrf_wr_elem;
      vrf_wr_sew_o     = base_vrf_wr_sew;
      vrf_wr_lmul_o    = base_vrf_wr_lmul;
      vrf_wr_data_o    = base_vrf_wr_data;
      comp_valid_o     = base_comp_valid;
      comp_index_o     = base_comp_index;
      comp_data_o      = base_comp_data;
      comp_gen_o       = base_comp_gen;
      comp_rob_index_o = base_comp_rob_index;
      comp_uop_index_o = base_comp_uop_index;
      wave_read_done_o = base_wave_read_done;
      numeric_req_o    = base_numeric_req;
      numeric_rsp_o    = base_numeric_rsp;
    end
  end
endmodule
`default_nettype wire
