// SPDX-License-Identifier: Apache-2.0
// MosaicRV — VX-03: Exact Vector Representation Classifier, Closed-Form
// Evaluator & Materializer (REPR_FULL, REPR_UNIFORM, REPR_AFFINE, REPR_SPARSE).
//
// Inspects ALL active elements [vstart .. vl-1] (never samples a subset) under
// modular SEW={8,16,32,64} wraparound arithmetic. Applies exact closed-form
// evaluation for VADD, VSUB, VAND, VOR, VXOR, VMUL_SCALAR on closed pairs
// (UNIFORM+UNIFORM -> UNIFORM, AFFINE+UNIFORM -> AFFINE, AFFINE+AFFINE -> AFFINE)
// ONLY when semantically valid (vl>0, vstart==0, no partial fault, no
// saturation/widening/FP rounding, and vta/vma or active-coverage permit).
// Falls back to element-by-element materialization preserving old_dst on
// prestart, tu/mu, vl==0, partial-fault new_vstart boundary, and non-closed forms.

`default_nettype none
`resetall

module mosaic_vec_rep #(
    parameter int unsigned MAX_ELEMS = 16
) (
    input  logic                        clk_i,
    input  logic                        rst_i,

    input  logic                        req_valid_i,
    input  logic [2:0]                  op_i,           // 0=ADD,1=SUB,2=AND,3=OR,4=XOR,5=MUL_SCALAR
    input  logic [1:0]                  vsew_i,         // 0=8b, 1=16b, 2=32b, 3=64b
    input  logic [4:0]                  vl_i,           // 0..MAX_ELEMS
    input  logic [4:0]                  vstart_i,       // 0..MAX_ELEMS
    input  logic                        vta_i,          // 1=tail agnostic, 0=tail undisturbed
    input  logic                        vma_i,          // 1=mask agnostic, 0=mask undisturbed
    input  logic                        mask_en_i,
    input  logic [MAX_ELEMS-1:0]        mask_i,
    input  logic                        use_scalar_i,   // vs1 comes from scalar_i
    input  logic                        is_sat_i,
    input  logic                        is_widen_i,
    input  logic                        is_fp_round_i,
    input  logic                        partial_fault_i,
    input  logic [4:0]                  fault_elem_i,

    input  logic [MAX_ELEMS*64-1:0]     vs2_data_i,
    input  logic [MAX_ELEMS*64-1:0]     vs1_data_i,
    input  logic [63:0]                 scalar_i,
    input  logic [MAX_ELEMS*64-1:0]     old_dst_i,

    output logic                        rsp_valid_o,
    output logic [1:0]                  vs2_repr_o,
    output logic [1:0]                  vs1_repr_o,
    output logic [1:0]                  dst_repr_o,
    output logic [63:0]                 dst_base_o,
    output logic [63:0]                 dst_stride_o,
    output logic [4:0]                  dst_sparse_cnt_o,
    output logic [MAX_ELEMS-1:0]        dst_sparse_mask_o,
    output logic                        dst_closed_form_used_o,
    output logic                        dst_materialized_o,
    output logic [MAX_ELEMS*64-1:0]     vd_data_o,
    output logic                        fault_o,
    output logic [4:0]                  new_vstart_o,

    output logic [31:0]                 o_closed_form_ctr_o,
    output logic [31:0]                 o_materialize_ctr_o,
    output logic [31:0]                 o_eval_ctr_o
);

  // Representation encodings
  localparam logic [1:0] REPR_FULL    = 2'd0;
  localparam logic [1:0] REPR_UNIFORM = 2'd1;
  localparam logic [1:0] REPR_AFFINE  = 2'd2;
  localparam logic [1:0] REPR_SPARSE  = 2'd3;

  // Operation encodings
  localparam logic [2:0] VOP_ADD        = 3'd0;
  localparam logic [2:0] VOP_SUB        = 3'd1;
  localparam logic [2:0] VOP_AND        = 3'd2;
  localparam logic [2:0] VOP_OR         = 3'd3;
  localparam logic [2:0] VOP_XOR        = 3'd4;
  localparam logic [2:0] VOP_MUL_SCALAR = 3'd5;

  function automatic logic [63:0] get_sew_mask(input logic [1:0] vsew);
    begin
      case (vsew)
        2'd0:    get_sew_mask = 64'h0000_0000_0000_00FF;
        2'd1:    get_sew_mask = 64'h0000_0000_0000_FFFF;
        2'd2:    get_sew_mask = 64'h0000_0000_FFFF_FFFF;
        default: get_sew_mask = 64'hFFFF_FFFF_FFFF_FFFF;
      endcase
    end
  endfunction

  function automatic logic [63:0] alu_elem_op(
      input logic [2:0]  op,
      input logic [63:0] a,
      input logic [63:0] b,
      input logic [63:0] smask
  );
    logic [63:0] raw;
    begin
      case (op)
        VOP_ADD:        raw = a + b;
        VOP_SUB:        raw = a - b;
        VOP_AND:        raw = a & b;
        VOP_OR:         raw = a | b;
        VOP_XOR:        raw = a ^ b;
        VOP_MUL_SCALAR: raw = a * b;
        default:        raw = 64'd0;
      endcase
      alu_elem_op = raw & smask;
    end
  endfunction

  // Combinational classifier + evaluator + materializer signals
  logic [63:0]            sew_mask_c;
  logic [4:0]             vl_eff_c;
  logic                   fault_cond_c;
  logic [4:0]             exec_end_c;
  logic [MAX_ELEMS-1:0]   act_mask_c;
  logic [4:0]             act_cnt_c;
  logic                   all_ones_mask_vl_c;
  logic [3:0]             first_act_idx_c;
  logic                   has_adj_pair_c;
  logic [3:0]             adj_pair_idx_c;
  logic [63:0]            elem_val_c;

  logic [63:0]            vs2_elem_c [0:MAX_ELEMS-1];
  logic [63:0]            vs1_elem_c [0:MAX_ELEMS-1];
  logic [63:0]            scalar_eff_c;

  // Classifier outputs for vs2 and vs1
  logic [1:0]             vs2_repr_c;
  logic [63:0]            vs2_base_c;
  logic [63:0]            vs2_stride_c;
  logic [1:0]             vs1_repr_c;
  logic [63:0]            vs1_base_c;
  logic [63:0]            vs1_stride_c;

  // Classifier internals
  logic                   vs2_unif_c, vs2_aff_c;
  logic [63:0]            vs2_cand_base_c, vs2_cand_stride_c;
  logic [4:0]             vs2_nz_cnt_c;
  logic                   vs1_unif_c, vs1_aff_c;
  logic [63:0]            vs1_cand_base_c, vs1_cand_stride_c;
  logic [4:0]             vs1_nz_cnt_c;

  // Closed-form evaluation signals
  logic                   policy_ok_c;
  logic                   op_closed_c;
  logic                   cf_eligible_c;
  logic [1:0]             cf_repr_c;
  logic [63:0]            cf_base_c;
  logic [63:0]            cf_stride_c;
  logic [63:0]            cf_sum_stride_c;

  // Materialized output signals
  logic [MAX_ELEMS*64-1:0] vd_next_c;
  logic [1:0]              dst_repr_c;
  logic [63:0]             dst_base_c;
  logic [63:0]             dst_stride_c;
  logic [4:0]              dst_sparse_cnt_c;
  logic [MAX_ELEMS-1:0]    dst_sparse_mask_c;

  always_comb begin : comb_vec_rep
    sew_mask_c     = get_sew_mask(vsew_i);
    vl_eff_c       = (vl_i > 5'(MAX_ELEMS)) ? 5'(MAX_ELEMS) : vl_i;
    fault_cond_c   = partial_fault_i && (vl_eff_c != 5'd0) &&
                     (fault_elem_i >= vstart_i) && (fault_elem_i < vl_eff_c);
    exec_end_c     = fault_cond_c ? fault_elem_i : vl_eff_c;

    act_mask_c         = {MAX_ELEMS{1'b0}};
    act_cnt_c          = 5'd0;
    all_ones_mask_vl_c = 1'b1;
    first_act_idx_c    = 4'd0;
    has_adj_pair_c     = 1'b0;
    adj_pair_idx_c     = 4'd0;
    elem_val_c         = 64'd0;

    for (int unsigned i = 0; i < MAX_ELEMS; i = i + 1) begin
      vs2_elem_c[i] = vs2_data_i[i*64 +: 64] & sew_mask_c;
      vs1_elem_c[i] = use_scalar_i ? (scalar_i & sew_mask_c) : (vs1_data_i[i*64 +: 64] & sew_mask_c);

      if ((i[4:0] < vl_eff_c) && mask_en_i && !mask_i[i]) begin
        all_ones_mask_vl_c = 1'b0;
      end

      if ((i[4:0] >= vstart_i) && (i[4:0] < vl_eff_c) && (!mask_en_i || mask_i[i])) begin
        act_mask_c[i] = 1'b1;
        if (act_cnt_c == 5'd0) begin
          first_act_idx_c = i[3:0];
        end
        act_cnt_c = act_cnt_c + 5'd1;
      end
    end

    for (int unsigned i = 0; i < MAX_ELEMS - 1; i = i + 1) begin
      if (!has_adj_pair_c && act_mask_c[i] && act_mask_c[i + 1]) begin
        has_adj_pair_c = 1'b1;
        adj_pair_idx_c = i[3:0];
      end
    end

    scalar_eff_c = scalar_i & sew_mask_c;

    // ------------------------------------------------------------------
    // Classify vs2 & vs1 across ALL active elements [vstart .. vl-1]
    // ------------------------------------------------------------------
    vs2_unif_c        = (act_cnt_c != 5'd0);
    vs2_aff_c         = (act_cnt_c >= 5'd2) && has_adj_pair_c;
    vs2_cand_base_c   = vs2_elem_c[first_act_idx_c];
    vs2_cand_stride_c = 64'd0;
    vs2_nz_cnt_c      = 5'd0;

    vs1_unif_c        = (act_cnt_c != 5'd0);
    vs1_aff_c         = (act_cnt_c >= 5'd2) && has_adj_pair_c;
    vs1_cand_base_c   = vs1_elem_c[first_act_idx_c];
    vs1_cand_stride_c = 64'd0;
    vs1_nz_cnt_c      = 5'd0;

    if (has_adj_pair_c) begin
`ifdef MOSAIC_VREP_MUTANT_SEW_WRAP
      // Mutant: computes stride in 64-bit without modular SEW wraparound
      vs2_cand_stride_c = vs2_elem_c[adj_pair_idx_c + 4'd1] - vs2_elem_c[adj_pair_idx_c];
      vs2_cand_base_c   = vs2_elem_c[first_act_idx_c] -
                          (64'(first_act_idx_c) * vs2_cand_stride_c);
      vs1_cand_stride_c = vs1_elem_c[adj_pair_idx_c + 4'd1] - vs1_elem_c[adj_pair_idx_c];
      vs1_cand_base_c   = vs1_elem_c[first_act_idx_c] -
                          (64'(first_act_idx_c) * vs1_cand_stride_c);
`else
      vs2_cand_stride_c = (vs2_elem_c[adj_pair_idx_c + 4'd1] -
                           vs2_elem_c[adj_pair_idx_c]) & sew_mask_c;
      vs2_cand_base_c   = (vs2_elem_c[first_act_idx_c] -
                           (64'(first_act_idx_c) * vs2_cand_stride_c)) & sew_mask_c;
      vs1_cand_stride_c = (vs1_elem_c[adj_pair_idx_c + 4'd1] -
                           vs1_elem_c[adj_pair_idx_c]) & sew_mask_c;
      vs1_cand_base_c   = (vs1_elem_c[first_act_idx_c] -
                           (64'(first_act_idx_c) * vs1_cand_stride_c)) & sew_mask_c;
`endif
    end

    for (int unsigned i = 0; i < MAX_ELEMS; i = i + 1) begin
      if (act_mask_c[i]) begin
        if (vs2_elem_c[i] != 64'd0) vs2_nz_cnt_c = vs2_nz_cnt_c + 5'd1;
        if (vs1_elem_c[i] != 64'd0) vs1_nz_cnt_c = vs1_nz_cnt_c + 5'd1;

`ifdef MOSAIC_VREP_MUTANT_SAMPLE_ONLY
        // Mutant: inspects only elements 0..1 when classifying UNIFORM / AFFINE
        if (i < 2) begin
          if (vs2_elem_c[i] != vs2_elem_c[first_act_idx_c]) begin
            vs2_unif_c = 1'b0;
          end
          if (vs2_elem_c[i] != ((vs2_cand_base_c + (64'(i) * vs2_cand_stride_c)) & sew_mask_c)) begin
            vs2_aff_c = 1'b0;
          end
          if (vs1_elem_c[i] != vs1_elem_c[first_act_idx_c]) begin
            vs1_unif_c = 1'b0;
          end
          if (vs1_elem_c[i] != ((vs1_cand_base_c + (64'(i) * vs1_cand_stride_c)) & sew_mask_c)) begin
            vs1_aff_c = 1'b0;
          end
        end
`else
        if (vs2_elem_c[i] != vs2_elem_c[first_act_idx_c]) begin
          vs2_unif_c = 1'b0;
        end
        if (vs2_elem_c[i] != ((vs2_cand_base_c + (64'(i) * vs2_cand_stride_c)) & sew_mask_c)) begin
          vs2_aff_c = 1'b0;
        end
        if (vs1_elem_c[i] != vs1_elem_c[first_act_idx_c]) begin
          vs1_unif_c = 1'b0;
        end
        if (vs1_elem_c[i] != ((vs1_cand_base_c + (64'(i) * vs1_cand_stride_c)) & sew_mask_c)) begin
          vs1_aff_c = 1'b0;
        end
`endif
      end
    end

    // Assign final operand representations
    vs2_repr_c   = REPR_FULL;
    vs2_base_c   = 64'd0;
    vs2_stride_c = 64'd0;
    if (act_cnt_c != 5'd0) begin
      if (vs2_unif_c) begin
        vs2_repr_c   = REPR_UNIFORM;
        vs2_base_c   = vs2_elem_c[first_act_idx_c];
        vs2_stride_c = 64'd0;
      end else if (vs2_aff_c && (vs2_cand_stride_c != 64'd0)) begin
        vs2_repr_c   = REPR_AFFINE;
        vs2_base_c   = vs2_cand_base_c;
        vs2_stride_c = vs2_cand_stride_c;
      end else if ((act_cnt_c > 5'd4) && (vs2_nz_cnt_c <= 5'd4)) begin
        vs2_repr_c   = REPR_SPARSE;
      end
    end

    vs1_repr_c   = REPR_FULL;
    vs1_base_c   = 64'd0;
    vs1_stride_c = 64'd0;
    if (op_i == VOP_MUL_SCALAR) begin
      vs1_repr_c   = (act_cnt_c != 5'd0) ? REPR_UNIFORM : REPR_FULL;
      vs1_base_c   = scalar_eff_c;
      vs1_stride_c = 64'd0;
    end else if (act_cnt_c != 5'd0) begin
      if (vs1_unif_c) begin
        vs1_repr_c   = REPR_UNIFORM;
        vs1_base_c   = vs1_elem_c[first_act_idx_c];
        vs1_stride_c = 64'd0;
      end else if (vs1_aff_c && (vs1_cand_stride_c != 64'd0)) begin
        vs1_repr_c   = REPR_AFFINE;
        vs1_base_c   = vs1_cand_base_c;
        vs1_stride_c = vs1_cand_stride_c;
      end else if ((act_cnt_c > 5'd4) && (vs1_nz_cnt_c <= 5'd4)) begin
        vs1_repr_c   = REPR_SPARSE;
      end
    end

    // ------------------------------------------------------------------
    // Closed-form legality & evaluation
    // ------------------------------------------------------------------
    policy_ok_c = (vl_eff_c != 5'd0) &&
                  (vstart_i == 5'd0) &&
                  !fault_cond_c &&
                  !is_sat_i &&
                  !is_widen_i &&
                  !is_fp_round_i &&
                  ((vta_i && vma_i) ||
                   (all_ones_mask_vl_c && ((vl_eff_c == 5'(MAX_ELEMS)) || vta_i)));

    op_closed_c     = 1'b0;
    cf_repr_c       = REPR_FULL;
    cf_base_c       = 64'd0;
    cf_stride_c     = 64'd0;
    cf_sum_stride_c = 64'd0;

    if ((op_i == VOP_ADD) || (op_i == VOP_SUB)) begin
      if (((vs2_repr_c == REPR_UNIFORM) || (vs2_repr_c == REPR_AFFINE)) &&
          ((vs1_repr_c == REPR_UNIFORM) || (vs1_repr_c == REPR_AFFINE))) begin
        op_closed_c = 1'b1;
        if (op_i == VOP_ADD) begin
          cf_base_c       = vs2_base_c + vs1_base_c;
          cf_sum_stride_c = vs2_stride_c + vs1_stride_c;
        end else begin
          cf_base_c       = vs2_base_c - vs1_base_c;
          cf_sum_stride_c = vs2_stride_c - vs1_stride_c;
        end
`ifndef MOSAIC_VREP_MUTANT_SEW_WRAP
        cf_base_c       = cf_base_c & sew_mask_c;
        cf_sum_stride_c = cf_sum_stride_c & sew_mask_c;
`endif
        cf_stride_c = cf_sum_stride_c;
        cf_repr_c   = (cf_stride_c == 64'd0) ? REPR_UNIFORM : REPR_AFFINE;
      end
    end else if ((op_i == VOP_AND) || (op_i == VOP_OR) || (op_i == VOP_XOR)) begin
      if ((vs2_repr_c == REPR_UNIFORM) && (vs1_repr_c == REPR_UNIFORM)) begin
        op_closed_c = 1'b1;
        cf_repr_c   = REPR_UNIFORM;
        cf_stride_c = 64'd0;
        cf_base_c   = alu_elem_op(op_i, vs2_base_c, vs1_base_c, sew_mask_c);
      end
    end else if (op_i == VOP_MUL_SCALAR) begin
      if ((vs2_repr_c == REPR_UNIFORM) || (vs2_repr_c == REPR_AFFINE)) begin
        op_closed_c = 1'b1;
`ifdef MOSAIC_VREP_MUTANT_SEW_WRAP
        cf_base_c   = vs2_base_c * scalar_eff_c;
        cf_stride_c = vs2_stride_c * scalar_eff_c;
`else
        cf_base_c   = (vs2_base_c * scalar_eff_c) & sew_mask_c;
        cf_stride_c = (vs2_stride_c * scalar_eff_c) & sew_mask_c;
`endif
        cf_repr_c   = (cf_stride_c == 64'd0) ? REPR_UNIFORM : REPR_AFFINE;
      end
    end

    cf_eligible_c = policy_ok_c && op_closed_c;

    // ------------------------------------------------------------------
    // Destination materialization / expansion
    // ------------------------------------------------------------------
    vd_next_c         = old_dst_i;
    dst_repr_c        = REPR_FULL;
    dst_base_c        = 64'd0;
    dst_stride_c      = 64'd0;
    dst_sparse_cnt_c  = 5'd0;
    dst_sparse_mask_c = {MAX_ELEMS{1'b0}};

    if (vl_eff_c == 5'd0) begin
      // RVV rule: vl == 0 leaves entire destination unchanged (complete no-op)
      vd_next_c = old_dst_i;
    end else if (cf_eligible_c) begin
      dst_repr_c   = cf_repr_c;
      dst_base_c   = cf_base_c;
      dst_stride_c = cf_stride_c;
      for (int unsigned i = 0; i < MAX_ELEMS; i = i + 1) begin
        if (i[4:0] >= vl_eff_c) begin
          // Tail (only reached here when vta_i == 1)
          vd_next_c[i*64 +: 64] = sew_mask_c;
        end else if (mask_en_i && !mask_i[i]) begin
          // Masked-off (only reached here when vma_i == 1)
          vd_next_c[i*64 +: 64] = sew_mask_c;
        end else begin
`ifdef MOSAIC_VREP_MUTANT_SEW_WRAP
          // Mutant: evaluates affine element in 64-bit without SEW truncation
          vd_next_c[i*64 +: 64] = cf_base_c + (64'(i) * cf_stride_c);
`else
          vd_next_c[i*64 +: 64] = (cf_base_c + (64'(i) * cf_stride_c)) & sew_mask_c;
`endif
        end
      end
    end else begin
      // Mandatory element-by-element materialization fallback
      for (int unsigned i = 0; i < MAX_ELEMS; i = i + 1) begin
        if (i[4:0] < vstart_i) begin
          // Prestart element MUST preserve old_dst regardless of vta/vma
`ifdef MOSAIC_VREP_MUTANT_DROP_OLD_DEST
          vd_next_c[i*64 +: 64] = 64'd0;
`else
          vd_next_c[i*64 +: 64] = old_dst_i[i*64 +: 64];
`endif
        end else if (i[4:0] >= vl_eff_c) begin
          // Tail element
`ifdef MOSAIC_VREP_MUTANT_DROP_OLD_DEST
          vd_next_c[i*64 +: 64] = sew_mask_c;
`else
          vd_next_c[i*64 +: 64] = vta_i ? sew_mask_c : old_dst_i[i*64 +: 64];
`endif
        end else if (fault_cond_c && (i[4:0] >= exec_end_c)) begin
          // Post-fault element MUST preserve old_dst
`ifdef MOSAIC_VREP_MUTANT_DROP_OLD_DEST
          vd_next_c[i*64 +: 64] = sew_mask_c;
`else
          vd_next_c[i*64 +: 64] = old_dst_i[i*64 +: 64];
`endif
        end else if (mask_en_i && !mask_i[i]) begin
          // Masked-off element
`ifdef MOSAIC_VREP_MUTANT_DROP_OLD_DEST
          vd_next_c[i*64 +: 64] = sew_mask_c;
`else
          vd_next_c[i*64 +: 64] = vma_i ? sew_mask_c : old_dst_i[i*64 +: 64];
`endif
        end else begin
          elem_val_c = alu_elem_op(op_i, vs2_elem_c[i],
                                   (op_i == VOP_MUL_SCALAR) ? scalar_eff_c : vs1_elem_c[i],
                                   sew_mask_c);
          vd_next_c[i*64 +: 64] = elem_val_c;
          if (elem_val_c != 64'd0) begin
            dst_sparse_cnt_c     = dst_sparse_cnt_c + 5'd1;
            dst_sparse_mask_c[i] = 1'b1;
          end
        end
      end

      if (!fault_cond_c && (act_cnt_c > 5'd4) && (dst_sparse_cnt_c <= 5'd4)) begin
        dst_repr_c = REPR_SPARSE;
      end else begin
        dst_repr_c = REPR_FULL;
      end
    end
  end

  // Registered outputs & accounting
  logic                    rsp_valid_q;
  logic [1:0]              vs2_repr_q;
  logic [1:0]              vs1_repr_q;
  logic [1:0]              dst_repr_q;
  logic [63:0]             dst_base_q;
  logic [63:0]             dst_stride_q;
  logic [4:0]              dst_sparse_cnt_q;
  logic [MAX_ELEMS-1:0]    dst_sparse_mask_q;
  logic                    dst_cf_used_q;
  logic                    dst_mat_q;
  logic [MAX_ELEMS*64-1:0] vd_data_q;
  logic                    fault_q;
  logic [4:0]              new_vstart_q;
  logic [31:0]             closed_form_ctr_q;
  logic [31:0]             materialize_ctr_q;
  logic [31:0]             eval_ctr_q;

  assign rsp_valid_o            = rsp_valid_q;
  assign vs2_repr_o             = vs2_repr_q;
  assign vs1_repr_o             = vs1_repr_q;
  assign dst_repr_o             = dst_repr_q;
  assign dst_base_o             = dst_base_q;
  assign dst_stride_o           = dst_stride_q;
  assign dst_sparse_cnt_o       = dst_sparse_cnt_q;
  assign dst_sparse_mask_o      = dst_sparse_mask_q;
  assign dst_closed_form_used_o = dst_cf_used_q;
  assign dst_materialized_o     = dst_mat_q;
  assign vd_data_o              = vd_data_q;
  assign fault_o                = fault_q;
  assign new_vstart_o           = new_vstart_q;
  assign o_closed_form_ctr_o    = closed_form_ctr_q;
  assign o_materialize_ctr_o    = materialize_ctr_q;
  assign o_eval_ctr_o           = eval_ctr_q;

  always_ff @(posedge clk_i) begin : ff_vec_rep
    if (rst_i) begin
      rsp_valid_q       <= 1'b0;
      vs2_repr_q        <= REPR_FULL;
      vs1_repr_q        <= REPR_FULL;
      dst_repr_q        <= REPR_FULL;
      dst_base_q        <= 64'd0;
      dst_stride_q      <= 64'd0;
      dst_sparse_cnt_q  <= 5'd0;
      dst_sparse_mask_q <= {MAX_ELEMS{1'b0}};
      dst_cf_used_q     <= 1'b0;
      dst_mat_q         <= 1'b0;
      vd_data_q         <= {(MAX_ELEMS*64){1'b0}};
      fault_q           <= 1'b0;
      new_vstart_q      <= 5'd0;
      closed_form_ctr_q <= 32'd0;
      materialize_ctr_q <= 32'd0;
      eval_ctr_q        <= 32'd0;
    end else begin
      rsp_valid_q <= req_valid_i;
      if (req_valid_i) begin
        vs2_repr_q        <= vs2_repr_c;
        vs1_repr_q        <= vs1_repr_c;
        dst_repr_q        <= dst_repr_c;
        dst_base_q        <= dst_base_c;
        dst_stride_q      <= dst_stride_c;
        dst_sparse_cnt_q  <= dst_sparse_cnt_c;
        dst_sparse_mask_q <= dst_sparse_mask_c;
        dst_cf_used_q     <= cf_eligible_c;
        dst_mat_q         <= !cf_eligible_c;
        vd_data_q         <= vd_next_c;
        fault_q           <= fault_cond_c;
        new_vstart_q      <= fault_cond_c ? fault_elem_i : 5'd0;
        eval_ctr_q        <= eval_ctr_q + 32'd1;
        if (cf_eligible_c) begin
          closed_form_ctr_q <= closed_form_ctr_q + 32'd1;
        end else begin
          materialize_ctr_q <= materialize_ctr_q + 32'd1;
        end
      end
    end
  end

endmodule : mosaic_vec_rep

`resetall
`default_nettype wire
