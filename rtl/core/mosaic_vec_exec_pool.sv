// Shared-VRF execution pool. Each unit owns L independent sequencers and
// numeric engines. Index-local operations execute ascending read-before-write
// waves; all other operations retain the slot-zero ordered walker.
`default_nettype none
module mosaic_vec_exec_pool #(
    parameter int unsigned VLEN=128, ELEN=64, E=1, L=1, S=E*L,
    parameter int unsigned GEN_W=7, ROB_INDEX_W=6, UOP_INDEX_W=3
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
  end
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
  always_comb begin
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
  always_comb begin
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
endmodule
`default_nettype wire
