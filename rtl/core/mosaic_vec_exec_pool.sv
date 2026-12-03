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
    parameter int unsigned VEC_FP64_MODE     = 1
) (
    input logic clk_i, rst_i, flush_i,
    input logic [4:0] quota_i,
    input logic [16:0] caps_alu_i,
    input logic [14:0] caps_fp_i,
    input logic [63:0] cfg_vtype_i,
    input logic [7:0] cfg_vl_i,
    input logic [6:0] cfg_vstart_i,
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
    output logic [6:0] exec_trap_elem_o,
    output logic [7:0] exec_elems_o, exec_cur_o,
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
    output logic [S*7-1:0] comp_index_o,
    output logic [S*64-1:0] comp_data_o,
    output logic [S*GEN_W-1:0] comp_gen_o,
    output logic [S*ROB_INDEX_W-1:0] comp_rob_index_o,
    output logic [S*UOP_INDEX_W-1:0] comp_uop_index_o,
    input logic [S-1:0] comp_ready_i,
    output logic [S-1:0] vrf_rd_valid_o,
    output logic [S*5-1:0] vrf_rd_base_o,
    output logic [S*7-1:0] vrf_rd_elem_o,
    output logic [S*3-1:0] vrf_rd_sew_o,
    output logic [S*4-1:0] vrf_rd_lmul_o,
    output logic [S*16-1:0] vrf_rd_tag_o,
    input logic [S-1:0] vrf_rd_gnt_i, vrf_rd_rsp_valid_i,
    input logic [S*16-1:0] vrf_rd_rsp_tag_i,
    input logic [S*64-1:0] vrf_rd_rsp_data_i,
    output logic [S-1:0] vrf_wr_valid_o,
    output logic [S*5-1:0] vrf_wr_base_o,
    output logic [S*7-1:0] vrf_wr_elem_o,
    output logic [S*3-1:0] vrf_wr_sew_o,
    output logic [S*4-1:0] vrf_wr_lmul_o,
    output logic [S*64-1:0] vrf_wr_data_o,
    input logic [S-1:0] vrf_wr_gnt_i
);
  initial begin
    assert (E >= 1 && E <= 4 && L >= 1 && S == E*L && S <= 16)
      else $fatal(1, "vector pool geometry must be E=1..4, L>=1, E*L<=16");
    assert (COMPACT_VPU_LANES == 1 || COMPACT_VPU_LANES == 2)
      else $fatal(1, "COMPACT_VPU_LANES must be 1 or 2");
  end

  if (COMPACT_PIPE128) begin : g_compact_pipe128
    // ========================================================================
    // Compact Pipelined 1x/2x128-bit RVV 1.0 VPU Mode (Wave 14B-2)
    // Replaces 8x mosaic_vec_alu + 8x mosaic_vec_fp with ONE mosaic_vpu_pipe128
    // instance + thin external-VRF register gather/scatter adapter.
    // ========================================================================
    localparam int unsigned CP_DATA_W = COMPACT_VPU_LANES * 128;
    localparam int unsigned CP_MASK_W = COMPACT_VPU_LANES * 16;

    typedef enum logic [3:0] {
      C_IDLE      = 4'd0,
      C_RD_VS2_LO = 4'd1,
      C_RD_VS2_HI = 4'd2,
      C_RD_VS1_LO = 4'd3,
      C_RD_VS1_HI = 4'd4,
      C_RD_VD_LO  = 4'd5,
      C_RD_VD_HI  = 4'd6,
      C_RD_MASK   = 4'd7,
      C_VPU_ISS   = 4'd8,
      C_VPU_WAIT  = 4'd9,
      C_WR_LO     = 4'd10,
      C_WR_HI     = 4'd11,
      C_COMP      = 4'd12,
      C_FINISH    = 4'd13
    } c_state_t;

    // Resettable control & status registers
    c_state_t      c_state_q;
    logic          c_rd_pend_q;
    logic [7:0]    c_epoch_q;
    logic [3:0]    c_reg_idx_q, c_reg_end_q;
    logic          c_illegal_q, c_trap_q, c_sat_q;
    logic [7:0]    c_elems_q;
    logic [4:0]    c_flags_q, c_arch_q, c_commit_flags_q;
    logic          c_macro_pending_q, c_commit_q;
    logic [15:0]   c_commit_ctr_q;
    logic [31:0]   c_src_rd_ctr_q;
    logic [7:0]    c_last_lat_q;
    logic [4:0]    c_quota_q;
    logic          c_res_is_mask_q;
    logic          c_wphase_q;

    // Unreset bulk request/operand/result payload registers (clock-only always_ff)
    logic          c_fp_q, c_mask_q, c_vta_q, c_vma_q, c_lmul_frac_q;
    logic [4:0]    c_family_q, c_vd_q, c_vs1_q, c_vs2_q;
    logic [3:0]    c_op_q;
    logic [1:0]    c_form_q, c_vxrm_q, c_sew_q;
    logic [2:0]    c_frm_q;
    logic [63:0]   c_scalar_q;
    logic [7:0]    c_vl_q;
    logic [6:0]    c_vstart_q;
    logic [GEN_W-1:0]       c_gen_q;
    logic [ROB_INDEX_W-1:0] c_rob_q;
    logic [UOP_INDEX_W-1:0] c_uop_q;
    logic [15:0]   c_rd_tag_q;
    logic [127:0]  c_vs2_d_q, c_vs1_d_q, c_vd_d_q, c_vd_hi_d_q, c_res_d_q, c_res_hi_q;
    logic [15:0]   c_mask_bits_q, c_res_mask_q;

    // Derived request geometry & legality
    logic [2:0]  in_vsew_c;
    logic [3:0]  in_reg_cnt_c;
    logic        in_illegal_c;
    logic [2:0]  in_rm_eff_c;
    always_comb begin : compact_in_dec
      in_vsew_c = cfg_vtype_i[5:3];
      case (cfg_vtype_i[2:0])
        3'd0:    in_reg_cnt_c = 4'd1;
        3'd1:    in_reg_cnt_c = 4'd2;
        3'd2:    in_reg_cnt_c = 4'd4;
        3'd3:    in_reg_cnt_c = 4'd8;
        default: in_reg_cnt_c = 4'd1;
      endcase
      in_rm_eff_c = (exec_rm_i == 3'b111) ? cfg_frm_i : exec_rm_i;
      in_illegal_c = 1'b0;
      if (in_vsew_c > 3'd3) begin
        in_illegal_c = 1'b1;
      end else if (exec_mask_en_i && (exec_vd_i == 5'd0)) begin
        in_illegal_c = 1'b1;
      end else if (exec_fp_i) begin
        if ((exec_family_i >= 5'd15) || !caps_fp_i[exec_family_i[3:0]])
          in_illegal_c = 1'b1;
      end else begin
        if ((exec_family_i >= 5'd17) || !caps_alu_i[exec_family_i]) begin
          in_illegal_c = 1'b1;
        end else if ((exec_family_i == 5'd3) &&
                     ((in_vsew_c >= 3'd3) || (cfg_vtype_i[2:0] == 3'd3))) begin
          // F_MULW requires 2*SEW <= ELEN (SEW <= 32) and 2*LMUL <= 8
          in_illegal_c = 1'b1;
        end
      end
    end

    // Map pool (fp_q, family_q, op_q, form_q) -> mosaic_vpu_pipe128 op & controls
    logic [5:0] vpu_op_c;
    logic [1:0] vpu_fp_fmt_c;
    logic       vpu_need_vs1_c, vpu_need_vd_c;
    logic [6:0] c_elem_base_c;
    logic [7:0] c_elems_per_reg_c;
    logic       c_is_mulw_c, c_mulw_two_regs_c;

    assign c_is_mulw_c       = !c_fp_q && (c_family_q == 5'd3);
    assign c_mulw_two_regs_c = c_is_mulw_c && !c_lmul_frac_q;

    always_comb begin : compact_op_map
      vpu_op_c       = 6'd0;
      vpu_fp_fmt_c   = (c_sew_q == 2'd3) ? 2'd0 : ((c_sew_q == 2'd2) ? 2'd1 : 2'd2);
      vpu_need_vs1_c = (c_form_q == 2'd0);
      vpu_need_vd_c  = c_mask_q || !c_vta_q || (c_vstart_q != 7'd0);

      unique case (c_sew_q)
        2'd0: begin c_elems_per_reg_c = 8'd16; c_elem_base_c = {c_reg_idx_q[2:0], 4'b0000}; end
        2'd1: begin c_elems_per_reg_c = 8'd8;  c_elem_base_c = {1'b0, c_reg_idx_q[2:0], 3'b000}; end
        2'd2: begin c_elems_per_reg_c = 8'd4;  c_elem_base_c = {2'b00, c_reg_idx_q[2:0], 2'b00}; end
        2'd3: begin c_elems_per_reg_c = 8'd2;  c_elem_base_c = {3'b000, c_reg_idx_q[2:0], 1'b0}; end
      endcase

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
          5'd3: begin // F_CMP
            case (c_op_q)
              4'd0:    vpu_op_c = 6'd12;
              4'd1:    vpu_op_c = 6'd13;
              4'd2:    vpu_op_c = 6'd14;
              4'd3:    vpu_op_c = 6'd15;
              4'd4:    vpu_op_c = 6'd16;
              default: vpu_op_c = 6'd17;
            endcase
            vpu_need_vd_c = 1'b1;
          end
          5'd4: begin // F_CVT
            vpu_need_vs1_c = 1'b0;
            vpu_op_c       = 6'd27 + {2'd0, c_op_q};
          end
          5'd5: begin // F_WIDE
            vpu_need_vs1_c = 1'b0;
            vpu_op_c       = 6'd36; // VFOP_WCVT_FF
          end
          5'd6: begin // F_NARROW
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
          5'd13: begin // F_MISC
            vpu_need_vs1_c = 1'b0;
            case (c_op_q)
              4'd0:    vpu_op_c = 6'd33; // VFOP_CLASS
              4'd5:    vpu_op_c = 6'd34; // VFOP_REC7
              4'd6:    vpu_op_c = 6'd35; // VFOP_RSQRT7
              default: vpu_op_c = 6'd0;
            endcase
          end
          5'd14: begin // F_WIDEARITH
            case (c_op_q)
              4'd0, 4'd3: vpu_op_c = 6'd41; // VFOP_WFADD
              4'd1, 4'd4: vpu_op_c = 6'd42; // VFOP_WFSUB
              default:    vpu_op_c = 6'd43; // VFOP_WFMUL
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
          5'd2: begin // F_MUL
            vpu_op_c = 6'd33 + {4'd0, c_op_q[1:0]};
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
          5'd8: begin // F_CMP
            vpu_op_c      = 6'd17 + {3'd0, c_op_q[2:0]};
            vpu_need_vd_c = 1'b1;
          end
          5'd9: begin // F_SAT
            vpu_op_c = 6'd25 + {3'd0, c_op_q[2:0]};
          end
          default: vpu_op_c = 6'd0;
        endcase
      end
    end

    // Instantiate the compact pipelined 1x/2x128-bit VPU (external operand stream)
    logic                 vpu_req_valid_c, vpu_req_ready_c;
    logic                 vpu_rsp_valid_c, vpu_rsp_is_mask_c, vpu_rsp_vxsat_c, vpu_rsp_illegal_c, vpu_fp64_trap_c;
    logic [CP_DATA_W-1:0] vpu_vs2_in_c, vpu_vs1_in_c, vpu_vd_in_c, vpu_rsp_data_c;
    logic [CP_MASK_W-1:0] vpu_mask_in_c, vpu_rsp_mask_c;
    logic [4:0]           vpu_rsp_fflags_c;
    logic [31:0]          vpu_fpu_issues_c;
    logic [7:0]           vpu_fpu_lat_c;

    assign vpu_req_valid_c = (c_state_q == C_VPU_ISS) && !flush_i;
    assign vpu_vs2_in_c    = {{(CP_DATA_W-128){1'b0}}, c_vs2_d_q};
    assign vpu_vs1_in_c    = {{(CP_DATA_W-128){1'b0}}, c_vs1_d_q};
    assign vpu_vd_in_c     = {{(CP_DATA_W-128){1'b0}}, c_vd_d_q};
    assign vpu_mask_in_c   = {{(CP_MASK_W-16){1'b0}},  c_mask_bits_q};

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
        .req_is_fp_i        (c_fp_q),
        .req_is_wasm_i      (1'b0),
        .req_fp_fmt_i       (vpu_fp_fmt_c),
        .req_op_i           (vpu_op_c),
        .req_form_i         (c_form_q),
        .req_vsew_i         ({1'b0, c_sew_q}),
        .req_vta_i          (c_vta_q),
        .req_vma_i          (c_vma_q),
        .req_vxrm_i         (c_vxrm_q),
        .req_frm_i          (c_frm_q),
        .req_vl_i           (c_is_mulw_c ? 8'hFF : c_vl_q),
        .req_vstart_i       (c_is_mulw_c ? 7'd0  : c_vstart_q),
        .req_elem_base_i    (c_elem_base_c),
        .req_mask_en_i      (c_is_mulw_c ? 1'b0  : c_mask_q),
        .req_use_vrf_i      (1'b0),
        .req_vd_i           (c_vd_q),
        .req_vs1_i          (c_vs1_q),
        .req_vs2_i          (c_vs2_q),
        .req_scalar_i       (c_scalar_q),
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
    logic [255:0] c_mulw_pair_c;
    logic [127:0] c_wr_vec128_c;
    always_comb begin : compact_mulw_merge
      c_mulw_pair_c = {c_vd_hi_d_q, c_vd_d_q};
      case (c_sew_q)
        2'd0: begin // SEW=8 -> 16x16b
          for (int unsigned e = 0; e < 16; e++) begin
            logic [7:0]  e_idx;
            logic [15:0] old_e;
            e_idx = {1'b0, c_elem_base_c} + 8'(e);
            old_e = c_mulw_pair_c[e*16 +: 16];
            if (e_idx < {1'b0, c_vstart_q})      c_mulw_pair_c[e*16 +: 16] = old_e;
            else if (e_idx >= c_vl_q)            c_mulw_pair_c[e*16 +: 16] = c_vta_q ? 16'hFFFF : old_e;
            else if (c_mask_q && !c_mask_bits_q[e])
                                                 c_mulw_pair_c[e*16 +: 16] = c_vma_q ? 16'hFFFF : old_e;
            else                                 c_mulw_pair_c[e*16 +: 16] = {c_res_hi_q[e*8 +: 8], c_res_d_q[e*8 +: 8]};
          end
        end
        2'd1: begin // SEW=16 -> 8x32b
          for (int unsigned e = 0; e < 8; e++) begin
            logic [7:0]  e_idx;
            logic [31:0] old_e;
            e_idx = {1'b0, c_elem_base_c} + 8'(e);
            old_e = c_mulw_pair_c[e*32 +: 32];
            if (e_idx < {1'b0, c_vstart_q})      c_mulw_pair_c[e*32 +: 32] = old_e;
            else if (e_idx >= c_vl_q)            c_mulw_pair_c[e*32 +: 32] = c_vta_q ? 32'hFFFF_FFFF : old_e;
            else if (c_mask_q && !c_mask_bits_q[e])
                                                 c_mulw_pair_c[e*32 +: 32] = c_vma_q ? 32'hFFFF_FFFF : old_e;
            else                                 c_mulw_pair_c[e*32 +: 32] = {c_res_hi_q[e*16 +: 16], c_res_d_q[e*16 +: 16]};
          end
        end
        2'd2: begin // SEW=32 -> 4x64b
          for (int unsigned e = 0; e < 4; e++) begin
            logic [7:0]  e_idx;
            logic [63:0] old_e;
            e_idx = {1'b0, c_elem_base_c} + 8'(e);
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
      c_wr_vec128_c = c_is_mulw_c ? (c_wphase_q ? c_mulw_pair_c[255:128] : c_mulw_pair_c[127:0])
                                  : c_res_d_q;
    end

    // External VRF read/write slot-0 driving (universal across S=1..16)
    logic        s0_rd_v_c, s0_wr_v_c;
    logic [4:0]  s0_rd_base_c, s0_wr_base_c;
    logic [6:0]  s0_rd_elem_c, s0_wr_elem_c;
    logic [2:0]  s0_rd_sew_c, s0_wr_sew_c;
    logic [15:0] s0_rd_tag_c;
    logic [63:0] s0_wr_data_c;
    logic        s0_rd_rsp_ok_c;

    assign s0_rd_rsp_ok_c = vrf_rd_rsp_valid_i[0] && c_rd_pend_q && !flush_i &&
                            (vrf_rd_rsp_tag_i[0 +: 16] == c_rd_tag_q);

    always_comb begin : compact_vrf_drv
      s0_rd_v_c    = 1'b0;
      s0_rd_base_c = 5'd0;
      s0_rd_elem_c = 7'd0;
      s0_rd_sew_c  = 3'd6; // SEW=64 (2 x 64b reads = full 128b register)
      s0_rd_tag_c  = {c_epoch_q, 3'd0, c_wphase_q, c_state_q};

      case (c_state_q)
        C_RD_VS2_LO: begin s0_rd_v_c = !c_rd_pend_q; s0_rd_base_c = c_vs2_q + {1'b0, c_reg_idx_q}; s0_rd_elem_c = 7'd0; end
        C_RD_VS2_HI: begin s0_rd_v_c = !c_rd_pend_q; s0_rd_base_c = c_vs2_q + {1'b0, c_reg_idx_q}; s0_rd_elem_c = 7'd1; end
        C_RD_VS1_LO: begin s0_rd_v_c = !c_rd_pend_q; s0_rd_base_c = c_vs1_q + {1'b0, c_reg_idx_q}; s0_rd_elem_c = 7'd0; end
        C_RD_VS1_HI: begin s0_rd_v_c = !c_rd_pend_q; s0_rd_base_c = c_vs1_q + {1'b0, c_reg_idx_q}; s0_rd_elem_c = 7'd1; end
        C_RD_VD_LO:  begin
          s0_rd_v_c    = !c_rd_pend_q;
          s0_rd_base_c = c_is_mulw_c ? (c_vd_q + {1'b0, c_reg_idx_q[2:0], c_wphase_q})
                                     : (c_vd_q + {1'b0, c_reg_idx_q});
          s0_rd_elem_c = 7'd0;
        end
        C_RD_VD_HI:  begin
          s0_rd_v_c    = !c_rd_pend_q;
          s0_rd_base_c = c_is_mulw_c ? (c_vd_q + {1'b0, c_reg_idx_q[2:0], c_wphase_q})
                                     : (c_vd_q + {1'b0, c_reg_idx_q});
          s0_rd_elem_c = 7'd1;
        end
        C_RD_MASK:   begin
          s0_rd_v_c    = !c_rd_pend_q;
          s0_rd_base_c = 5'd0;
          s0_rd_elem_c = {4'd0, c_elem_base_c[6:4]};
          s0_rd_sew_c  = 3'd4; // SEW=16 (up to 16 mask bits per 128b register)
        end
        default: s0_rd_v_c = 1'b0;
      endcase

      s0_wr_v_c    = 1'b0;
      s0_wr_base_c = c_is_mulw_c ? (c_vd_q + {1'b0, c_reg_idx_q[2:0], c_wphase_q})
                                 : (c_vd_q + {1'b0, c_reg_idx_q});
      s0_wr_elem_c = 7'd0;
      s0_wr_sew_c  = 3'd6;
      s0_wr_data_c = c_wr_vec128_c[63:0];

      if (c_state_q == C_WR_LO) begin
        s0_wr_v_c = !flush_i;
        if (c_res_is_mask_q) begin
          s0_wr_base_c = c_vd_q;
          s0_wr_elem_c = {4'd0, c_elem_base_c[6:4]};
          s0_wr_sew_c  = 3'd4;
          s0_wr_data_c = {48'd0, c_res_mask_q};
        end else begin
          s0_wr_elem_c = 7'd0;
          s0_wr_data_c = c_wr_vec128_c[63:0];
        end
      end else if (c_state_q == C_WR_HI) begin
        s0_wr_v_c    = !flush_i;
        s0_wr_elem_c = 7'd1;
        s0_wr_data_c = c_wr_vec128_c[127:64];
      end
    end

    // Drive all S slots cleanly (slot 0 active, slots 1..S-1 tied off)
    always_comb begin : compact_slot_outputs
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

      vrf_rd_valid_o[0]    = s0_rd_v_c && !flush_i;
      vrf_rd_base_o[4:0]   = s0_rd_base_c;
      vrf_rd_elem_o[6:0]   = s0_rd_elem_c;
      vrf_rd_sew_o[2:0]    = s0_rd_sew_c;
      vrf_rd_lmul_o[3:0]   = 4'd0;
      vrf_rd_tag_o[15:0]   = s0_rd_tag_c;

      vrf_wr_valid_o[0]    = s0_wr_v_c;
      vrf_wr_base_o[4:0]   = s0_wr_base_c;
      vrf_wr_elem_o[6:0]   = s0_wr_elem_c;
      vrf_wr_sew_o[2:0]    = s0_wr_sew_c;
      vrf_wr_lmul_o[3:0]   = 4'd0;
      vrf_wr_data_o[63:0]  = s0_wr_data_c;

      comp_valid_o[0]                   = (c_state_q == C_COMP) && !flush_i;
      comp_index_o[6:0]                 = c_elem_base_c;
      comp_data_o[63:0]                 = c_res_d_q[63:0];
      comp_gen_o[GEN_W-1:0]             = c_gen_q;
      comp_rob_index_o[ROB_INDEX_W-1:0] = c_rob_q;
      comp_uop_index_o[UOP_INDEX_W-1:0] = c_uop_q;

      wave_read_done_o[0] = (c_state_q >= C_VPU_ISS) && (c_state_q != C_IDLE);
      numeric_req_o[0]    = c_fp_q && vpu_req_valid_c && vpu_req_ready_c;
      numeric_rsp_o[0]    = c_fp_q && vpu_rsp_valid_c;
    end

    // Silence unused inputs for slots 1..S-1 when S > 1
    /* verilator lint_off UNUSEDSIGNAL */
    logic compact_unused_c;
    assign compact_unused_c = (|cfg_vtype_i[63:8]) ^ (|comp_ready_i) ^
                              (|vrf_rd_gnt_i) ^ (|vrf_rd_rsp_valid_i) ^
                              (|vrf_rd_rsp_tag_i) ^ (|vrf_rd_rsp_data_i) ^
                              (|vrf_wr_gnt_i) ^ (|vpu_rsp_data_c) ^ (|vpu_rsp_mask_c);
    /* verilator lint_on UNUSEDSIGNAL */

    // Compact pool control FSM (cleanly reset)
    always_ff @(posedge clk_i) begin : compact_ctrl_ff
      if (rst_i) begin
        c_state_q         <= C_IDLE;
        c_rd_pend_q       <= 1'b0;
        c_epoch_q         <= 8'd0;
        c_reg_idx_q       <= 4'd0;
        c_reg_end_q       <= 4'd1;
        c_illegal_q       <= 1'b0;
        c_trap_q          <= 1'b0;
        c_sat_q           <= 1'b0;
        c_elems_q         <= 8'd0;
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
      end else if (flush_i) begin
        c_state_q         <= C_IDLE;
        c_rd_pend_q       <= 1'b0;
        c_epoch_q         <= c_epoch_q + 8'd1;
        c_flags_q         <= 5'd0;
        c_macro_pending_q <= 1'b0;
        c_commit_q        <= 1'b0;
        c_wphase_q        <= 1'b0;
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
          if ((c_state_q == C_RD_VS2_LO) || (c_state_q == C_RD_VS2_HI)) begin
            c_src_rd_ctr_q <= c_src_rd_ctr_q + 32'd1;
          end
        end

        case (c_state_q)
          C_IDLE: begin
            if (exec_valid_i) begin
              c_epoch_q         <= c_epoch_q + 8'd1;
              c_reg_idx_q       <= 4'd0;
              c_reg_end_q       <= in_reg_cnt_c;
              c_illegal_q       <= in_illegal_c;
              c_trap_q          <= 1'b0;
              c_sat_q           <= 1'b0;
              c_elems_q         <= 8'd0;
              c_flags_q         <= 5'd0;
              c_macro_pending_q <= 1'b0;
              c_src_rd_ctr_q    <= 32'd0;
              c_quota_q         <= (quota_i == 5'd0) ? 5'd1 : ((quota_i > 5'(S)) ? 5'(S) : quota_i);
              c_wphase_q        <= 1'b0;
              c_state_q         <= in_illegal_c ? C_FINISH : C_RD_VS2_LO;
            end
          end
          C_RD_VS2_LO: if (s0_rd_rsp_ok_c) begin c_rd_pend_q <= 1'b0; c_state_q <= C_RD_VS2_HI; end
          C_RD_VS2_HI: if (s0_rd_rsp_ok_c) begin
            c_rd_pend_q <= 1'b0;
            if (vpu_need_vs1_c)     c_state_q <= C_RD_VS1_LO;
            else if (vpu_need_vd_c) c_state_q <= C_RD_VD_LO;
            else if (c_mask_q)      c_state_q <= C_RD_MASK;
            else                    c_state_q <= C_VPU_ISS;
          end
          C_RD_VS1_LO: if (s0_rd_rsp_ok_c) begin c_rd_pend_q <= 1'b0; c_state_q <= C_RD_VS1_HI; end
          C_RD_VS1_HI: if (s0_rd_rsp_ok_c) begin
            c_rd_pend_q <= 1'b0;
            if (vpu_need_vd_c) c_state_q <= C_RD_VD_LO;
            else if (c_mask_q) c_state_q <= C_RD_MASK;
            else               c_state_q <= C_VPU_ISS;
          end
          C_RD_VD_LO:  if (s0_rd_rsp_ok_c) begin c_rd_pend_q <= 1'b0; c_state_q <= C_RD_VD_HI; end
          C_RD_VD_HI:  if (s0_rd_rsp_ok_c) begin
            c_rd_pend_q <= 1'b0;
            if (c_mulw_two_regs_c && !c_wphase_q) begin
              c_wphase_q <= 1'b1;
              c_state_q  <= C_RD_VD_LO;
            end else begin
              c_wphase_q <= 1'b0;
              c_state_q  <= c_mask_q ? C_RD_MASK : C_VPU_ISS;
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
            if (c_is_mulw_c && !c_wphase_q && !(vpu_fp64_trap_c || vpu_rsp_illegal_c)) begin
              c_wphase_q <= 1'b1;
              c_state_q  <= C_VPU_ISS;
            end else begin
              c_wphase_q <= 1'b0;
              c_elems_q  <= c_elems_q + c_elems_per_reg_c;
              c_state_q  <= (vpu_fp64_trap_c || vpu_rsp_illegal_c) ? C_FINISH : C_WR_LO;
            end
          end
          C_WR_LO: if (vrf_wr_gnt_i[0]) begin
            c_state_q <= c_res_is_mask_q ? C_COMP : C_WR_HI;
          end
          C_WR_HI: if (vrf_wr_gnt_i[0]) begin
            if (c_mulw_two_regs_c && !c_wphase_q) begin
              c_wphase_q <= 1'b1;
              c_state_q  <= C_WR_LO;
            end else begin
              c_wphase_q <= 1'b0;
              c_state_q  <= C_COMP;
            end
          end
          C_COMP: if (comp_ready_i[0]) begin
            if ((c_reg_idx_q + 4'd1) >= c_reg_end_q) begin
              c_state_q         <= C_FINISH;
              c_macro_pending_q <= c_fp_q && !c_illegal_q;
            end else begin
              c_reg_idx_q <= c_reg_idx_q + 4'd1;
              c_state_q   <= C_RD_VS2_LO;
            end
          end
          C_FINISH: c_state_q <= C_IDLE;
          default:  c_state_q <= C_IDLE;
        endcase
      end
    end

    // Compact pool bulk payload registers (clock-only, unreset)
    always_ff @(posedge clk_i) begin : compact_pay_ff
      if (c_state_q == C_IDLE && exec_valid_i) begin
        c_fp_q     <= exec_fp_i;
        c_mask_q   <= exec_mask_en_i;
        c_vta_q       <= cfg_vtype_i[6];
        c_vma_q       <= cfg_vtype_i[7];
        c_lmul_frac_q <= (cfg_vtype_i[2:0] >= 3'd5);
        c_sew_q       <= cfg_vtype_i[4:3];
        c_family_q <= exec_family_i;
        c_op_q     <= exec_op_i;
        c_form_q   <= exec_form_i;
        c_vd_q     <= exec_vd_i;
        c_vs1_q    <= exec_vs1_i;
        c_vs2_q    <= exec_vs2_i;
        c_scalar_q <= exec_scalar_i;
        c_vl_q     <= cfg_vl_i;
        c_vstart_q <= cfg_vstart_i;
        c_vxrm_q   <= cfg_vxrm_i;
        c_frm_q    <= in_rm_eff_c;
        c_gen_q    <= exec_gen_i;
        c_rob_q    <= exec_rob_index_i;
        c_uop_q    <= exec_uop_index_i;
      end
      if (s0_rd_v_c && vrf_rd_gnt_i[0]) begin
        c_rd_tag_q <= s0_rd_tag_c;
      end
      if (s0_rd_rsp_ok_c) begin
        case (c_state_q)
          C_RD_VS2_LO: c_vs2_d_q[63:0]   <= vrf_rd_rsp_data_i[63:0];
          C_RD_VS2_HI: c_vs2_d_q[127:64] <= vrf_rd_rsp_data_i[63:0];
          C_RD_VS1_LO: c_vs1_d_q[63:0]   <= vrf_rd_rsp_data_i[63:0];
          C_RD_VS1_HI: c_vs1_d_q[127:64] <= vrf_rd_rsp_data_i[63:0];
          C_RD_VD_LO:  if (c_is_mulw_c && c_wphase_q) c_vd_hi_d_q[63:0]   <= vrf_rd_rsp_data_i[63:0];
                       else                           c_vd_d_q[63:0]      <= vrf_rd_rsp_data_i[63:0];
          C_RD_VD_HI:  if (c_is_mulw_c && c_wphase_q) c_vd_hi_d_q[127:64] <= vrf_rd_rsp_data_i[63:0];
                       else                           c_vd_d_q[127:64]    <= vrf_rd_rsp_data_i[63:0];
          C_RD_MASK:   c_mask_bits_q     <= vrf_rd_rsp_data_i[15:0];
          default: ;
        endcase
      end
      if (c_state_q == C_VPU_WAIT && vpu_rsp_valid_c) begin
        if (c_is_mulw_c && c_wphase_q) begin
          c_res_hi_q <= vpu_rsp_data_c[127:0];
        end else begin
          c_res_d_q  <= vpu_rsp_data_c[127:0];
        end
        c_res_mask_q <= vpu_rsp_mask_c[15:0];
      end
    end

    // Top-level pool status outputs
    assign exec_busy_o       = (c_state_q != C_IDLE);
    assign exec_done_o       = (c_state_q == C_FINISH) && !flush_i;
    assign exec_illegal_o    = c_illegal_q;
    assign exec_trap_o       = c_trap_q;
    assign exec_trap_elem_o  = 7'd0;
    assign exec_sat_o        = c_sat_q;
    assign exec_elems_o      = c_elems_q;
    assign exec_cur_o        = {1'b0, c_elem_base_c};
    assign exec_acc_o        = c_res_d_q[63:0];
    assign fflags_pending_o  = c_flags_q;
    assign fflags_arch_o     = c_arch_q;
    assign o_commit_o        = c_commit_q && !flush_i;
    assign o_commit_fflags_o = c_commit_flags_q;
    assign o_commit_ctr_o    = c_commit_ctr_q;
    assign o_macro_pending_o = c_macro_pending_q;
    assign o_src_rd_ctr_o    = c_src_rd_ctr_q;
    assign o_fpu_issues_o    = vpu_fpu_issues_c;
    assign o_fpu_latency_o   = vpu_fpu_lat_c;
    assign o_last_latency_o  = c_last_lat_q;
    assign active_slots_o    = c_quota_q;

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
  logic [7:0] vl_q, wave_q, end_q;
  logic [6:0] vstart_q;
  logic [GEN_W-1:0] gen_q;
  logic [ROB_INDEX_W-1:0] rob_q;
  logic [UOP_INDEX_W-1:0] uop_q;
  logic [7:0] epoch_q;
  logic [S-1:0] active_c, done_q, done_c, read_done_c;
  logic writes_allowed_c;
  logic [4:0] flags_q, arch_q;
  logic [7:0] elems_q;
  logic illegal_q, trap_q, sat_q;
  logic [6:0] trap_elem_q;
  logic macro_pending_q, commit_q;
  logic [4:0] commit_flags_q;
  logic [15:0] commit_ctr_q;
  logic [31:0] source_ctr_q, numeric_ctr_q;
  logic [S*8-1:0] fpu_latency, last_latency;
  typedef struct packed {
    logic rd_valid, wr_valid, illegal, trap, sat;
    logic [4:0] rd_base, wr_base;
    logic [6:0] rd_elem, wr_elem, trap_elem;
    logic [2:0] rd_sew, wr_sew;
    logic [3:0] rd_lmul, wr_lmul;
    logic [15:0] rd_tag;
    logic [63:0] wr_data, acc;
    logic [7:0] elems, cur;
    logic comp_valid;
    logic [6:0] comp_index;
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
  logic [7:0] elem_count_c;
  logic eligible_c;
  always_comb begin : leg_decode_comb
    case (cfg_vtype_i[2:0])
      0: lmul_c=0; 1: lmul_c=1; 2: lmul_c=2; 3: lmul_c=3;
      5: lmul_c=-3; 6: lmul_c=-2; 7: lmul_c=-1;
      default: lmul_c=0;
    endcase
    count_log_c = $clog2(VLEN) - (int'(cfg_vtype_i[5:3])+3) + lmul_c;
    elem_count_c = 8'((count_log_c >= 0 && count_log_c < 31) ? (1 << count_log_c) : 0);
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
  assign exec_busy_o = state_q != IDLE;
  assign exec_done_o = state_q == FINISH && !flush_i;
  assign exec_illegal_o = illegal_q;
  assign exec_trap_o = trap_q;
  assign exec_trap_elem_o = trap_elem_q;
  assign exec_sat_o = sat_q;
  assign exec_elems_o = elems_q;
  assign exec_cur_o = selected[0].cur;
  assign exec_acc_o = selected[0].acc;
  assign active_slots_o = quota_q;
  assign wave_read_done_o = read_done_c & active_c;
  assign fflags_pending_o = flags_q;
  assign fflags_arch_o = arch_q;
  assign o_commit_o = commit_q && !flush_i;
  assign o_commit_fflags_o = commit_flags_q;
  assign o_commit_ctr_o = commit_ctr_q;
  assign o_macro_pending_o = macro_pending_q;
  assign o_src_rd_ctr_o = source_ctr_q;
  assign o_fpu_issues_o = numeric_ctr_q;
  // A pool observation covers the active physical lanes, not just slot zero.
  always_comb begin : leg_lat_comb
    o_fpu_latency_o = '0;
    o_last_latency_o = '0;
    for (int s=0; s<S; s++) begin
      if (active_c[s]) begin
        if (fpu_latency[s*8 +: 8] > o_fpu_latency_o)
          o_fpu_latency_o = fpu_latency[s*8 +: 8];
        if (last_latency[s*8 +: 8] > o_last_latency_o)
          o_last_latency_o = last_latency[s*8 +: 8];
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
        if (!fp_q && vrf_rd_valid_o[s] && vrf_rd_gnt_i[s] &&
            selected[s].rd_tag == 16'h2000) source_inc++;
        if (numeric_req_o[s]) numeric_inc++;
      end
      if (state_q == IDLE && exec_valid_i) source_ctr_q <= 0;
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
    assign vrf_rd_valid_o[s] = selected[s].rd_valid && active_c[s] &&
      !rd_pending_q[s] && state_q == RUN && !flush_i;
    assign vrf_rd_base_o[s*5 +: 5] = selected[s].rd_base;
    assign vrf_rd_elem_o[s*7 +: 7] = selected[s].rd_elem;
    assign vrf_rd_sew_o[s*3 +: 3] = selected[s].rd_sew;
    assign vrf_rd_lmul_o[s*4 +: 4] = selected[s].rd_lmul;
    assign vrf_rd_tag_o[s*16 +: 16] = {epoch_q, 4'd0, selected[s].rd_tag[15:12]};
    `ifdef MOSAIC_VEC_POOL_MUTANT_LOST_LANE
    localparam bit LostLane = (s > 0);
`else
    localparam bit LostLane = 1'b0;
`endif
    assign vrf_wr_valid_o[s] = (LostLane == 0) && selected[s].wr_valid && active_c[s] &&
      writes_allowed_c && state_q == RUN && !flush_i;
    assign vrf_wr_base_o[s*5 +: 5] = selected[s].wr_base;
    `ifdef MOSAIC_VEC_POOL_MUTANT_ALIAS_CLOBBER
    assign vrf_wr_elem_o[s*7 +: 7] = (!serial_q && s > 0) ? wave_q[6:0] : selected[s].wr_elem;
`else
    assign vrf_wr_elem_o[s*7 +: 7] = selected[s].wr_elem;
`endif
    assign vrf_wr_sew_o[s*3 +: 3] = selected[s].wr_sew;
    assign vrf_wr_lmul_o[s*4 +: 4] = selected[s].wr_lmul;
    assign vrf_wr_data_o[s*64 +: 64] = selected[s].wr_data;
    assign wr_gnt_c[s] = (vrf_wr_gnt_i[s] && vrf_wr_valid_o[s]) ||
      (LostLane && selected[s].wr_valid && writes_allowed_c && state_q == RUN && !flush_i);
    assign comp_valid_o[s] = selected[s].comp_valid && active_c[s] &&
      state_q == RUN && !flush_i;
    assign comp_index_o[s*7 +: 7] = selected[s].comp_index;
    assign comp_data_o[s*64 +: 64] = selected[s].comp_data;
    assign comp_gen_o[s*GEN_W +: GEN_W] = gen_q;
    assign comp_rob_index_o[s*ROB_INDEX_W +: ROB_INDEX_W] = rob_q;
    assign comp_uop_index_o[s*UOP_INDEX_W +: UOP_INDEX_W] = uop_q;
    always_ff @(posedge clk_i) begin
      if (rst_i || flush_i) begin
        rd_pending_q[s] <= 1'b0;
        rd_expected_q[s*16 +: 16] <= 16'd0;
      end else begin
        if (rsp_valid_c[s]) rd_pending_q[s] <= 1'b0;
        if (vrf_rd_valid_o[s] && vrf_rd_gnt_i[s]) begin
          rd_pending_q[s] <= 1'b1;
          rd_expected_q[s*16 +: 16] <= vrf_rd_tag_o[s*16 +: 16];
        end
      end
    end
/* verilator lint_off PINCONNECTEMPTY */
    mosaic_vec_alu #(.VLEN(VLEN), .ELEN(ELEN)) u_alu (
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
      .wv_elem_i(wave_q + 8'(s)),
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
      .vrf_rd_gnt_i(vrf_rd_gnt_i[s] && vrf_rd_valid_o[s] && (fp_q == 0)),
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
      .e_index_i(8'd0),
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
      .wv_elem_i(wave_q + 8'(s)),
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
      .vrf_rd_gnt_i(vrf_rd_gnt_i[s] && vrf_rd_valid_o[s] && fp_q),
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
      .numeric_req_o(numeric_req_o[s]),
      .numeric_rsp_o(numeric_rsp_o[s]),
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
        IDLE: if (exec_valid_i) begin
          state_q<=LAUNCH;
          macro_pending_q<=0;
          fp_q<=exec_fp_i; serial_q<=!eligible_c; mask_q<=exec_mask_en_i;
          family_q<=exec_family_i; op_q<=exec_op_i; form_q<=exec_form_i;
          vd_q<=exec_vd_i; vs1_q<=exec_vs1_i; vs2_q<=exec_vs2_i;
          scalar_q<=exec_scalar_i; vtype_q<=cfg_vtype_i; vl_q<=cfg_vl_i;
          vstart_q<=cfg_vstart_i; vxrm_q<=cfg_vxrm_i; frm_q<=cfg_frm_i; rm_q<=exec_rm_i;
          gen_q<=exec_gen_i; rob_q<=exec_rob_index_i; uop_q<=exec_uop_index_i;
          quota_q <= quota_i == 5'd0 ? 5'd1 : (quota_i > 5'(S) ? 5'(S) : quota_i);
          end_q<=8'(elem_count_c); wave_q<=0; epoch_q<=epoch_q+8'd1;
          flags_q<=0; elems_q<=0; illegal_q<=0; trap_q<=0; sat_q<=0; trap_elem_q<=0;
        end
        LAUNCH: begin
          state_q<=RUN;
          done_q<=~active_c;
        end
        RUN: begin
          logic [4:0] flags_next;
          logic [7:0] elems_next;
          logic illegal_next, trap_next, sat_next;
          logic [6:0] trap_elem_next;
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
              wave_q<=wave_q+8'(quota_q);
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
endmodule
`default_nettype wire
