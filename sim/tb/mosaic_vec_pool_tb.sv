// Genuine execution-pool consumer: one shared architectural VRF, no shadow lanes.
// E/L change physical slots only. The acceptance fixture always has VLEN=128.
`default_nettype none
`resetall
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */
module mosaic_vec_pool_tb #(
    parameter int unsigned E = mosaic_cfg_pkg::MOSAIC_VEC_UNITS,
    parameter int unsigned L = mosaic_cfg_pkg::MOSAIC_VEC_LANES,
    parameter int unsigned S = E * L,
    parameter int unsigned GEN_W = 7,
    parameter int unsigned ROB_INDEX_W = 6,
    parameter int unsigned UOP_INDEX_W = 3
) (
    input logic clk, rst,
    input logic flush_i, commit_valid_i,
    input logic [4:0] quota_i,
    input logic [63:0] cfg_vtype_i,
    input logic [7:0] cfg_vl_i,
    input logic [6:0] cfg_vstart_i,
    input logic exec_valid_i, exec_fp_i,
    input logic [4:0] exec_family_i,
    input logic [3:0] exec_op_i,
    input logic [1:0] exec_form_i,
    input logic [4:0] exec_vd_i, exec_vs1_i, exec_vs2_i,
    input logic [63:0] exec_scalar_i,
    input logic exec_mask_en_i,
    input logic [GEN_W-1:0] exec_gen_i,
    input logic [ROB_INDEX_W-1:0] exec_rob_index_i,
    input logic [UOP_INDEX_W-1:0] exec_uop_index_i,
    output logic exec_busy_o, exec_done_o, exec_illegal_o, exec_trap_o,
    output logic [4:0] fflags_pending_o, fflags_arch_o,
    output logic [4:0] active_slots_o,
    output logic [S-1:0] wave_read_done_o, numeric_req_o, numeric_rsp_o,
    output logic [S-1:0] comp_valid_o,
    output logic [S*7-1:0] comp_index_o,
    output logic [S*64-1:0] comp_data_o,
    output logic [S*GEN_W-1:0] comp_gen_o,
    output logic [S*ROB_INDEX_W-1:0] comp_rob_index_o,
    output logic [S*UOP_INDEX_W-1:0] comp_uop_index_o,
    input logic [S-1:0] comp_ready_i,
    output logic [S-1:0] pool_rd_valid_o, pool_rd_gnt_o,
    output logic [S-1:0] pool_wr_valid_o, pool_wr_gnt_o,
    output logic [15:0] pool_rd_tag0_o,
    input logic stale_valid_i,
    input logic [15:0] stale_tag_i,
    input logic [63:0] stale_data_i,
    output logic stale_injected_o,
    input logic mem_owner_i, mem_rd_valid_i, mem_wr_valid_i,
    input logic [4:0] mem_base_i,
    input logic [6:0] mem_elem_i,
    input logic [2:0] mem_sew_i,
    input logic [63:0] mem_wr_data_i,
    output logic mem_rd_gnt_o, mem_rd_rsp_valid_o, mem_wr_gnt_o,
    output logic [63:0] mem_rd_rsp_data_o,
    output logic [31:0] o_units, o_lanes, o_slots, o_vlen,
    output logic [31:0] o_gen_w, o_rob_w, o_uop_w
);
  logic [S*5-1:0] pool_rd_base, pool_wr_base;
  logic [S*7-1:0] pool_rd_elem, pool_wr_elem;
  logic [S*3-1:0] pool_rd_sew, pool_wr_sew;
  logic [S*4-1:0] pool_rd_lmul, pool_wr_lmul;
  logic [S*16-1:0] pool_rd_tag;
  logic [S*64-1:0] pool_wr_data;
  logic [S-1:0] vrf_rd_valid, vrf_wr_valid, vrf_rd_gnt, vrf_wr_gnt;
  logic [S*5-1:0] vrf_rd_base, vrf_wr_base;
  logic [S*7-1:0] vrf_rd_elem, vrf_wr_elem;
  logic [S*3-1:0] vrf_rd_sew, vrf_wr_sew;
  logic [S*4-1:0] vrf_rd_lmul, vrf_wr_lmul;
  logic [S*16-1:0] vrf_rd_tag, vrf_rsp_tag;
  logic [S*64-1:0] vrf_wr_data, vrf_rsp_data;
  logic [S-1:0] vrf_rsp_valid;
  logic [S-1:0] pool_rsp_valid;
  logic [S*16-1:0] pool_rsp_tag;
  logic [S*64-1:0] pool_rsp_data;

  assign pool_rd_tag0_o = pool_rd_tag[0 +: 16];
  assign stale_injected_o = stale_valid_i && !mem_owner_i && !vrf_rsp_valid[0];
  always_comb begin
    pool_rsp_valid = mem_owner_i ? '0 : vrf_rsp_valid;
    pool_rsp_tag = vrf_rsp_tag;
    pool_rsp_data = vrf_rsp_data;
    // Replay an actually observed old transaction without dropping a real reply.
    if (stale_injected_o) begin
      pool_rsp_valid[0] = 1'b1;
      pool_rsp_tag[0 +: 16] = stale_tag_i;
      pool_rsp_data[0 +: 64] = stale_data_i;
    end
  end

  assign o_units = E;
  assign o_lanes = L;
  assign o_slots = S;
  assign o_gen_w = GEN_W;
  assign o_rob_w = ROB_INDEX_W;
  assign o_uop_w = UOP_INDEX_W;
  assign pool_rd_gnt_o = mem_owner_i ? '0 : vrf_rd_gnt;
  assign pool_wr_gnt_o = mem_owner_i ? '0 : vrf_wr_gnt;
  assign mem_rd_gnt_o = mem_owner_i && vrf_rd_gnt[0];
  assign mem_wr_gnt_o = mem_owner_i && vrf_wr_gnt[0];
  assign mem_rd_rsp_valid_o = mem_owner_i && vrf_rsp_valid[0];
  assign mem_rd_rsp_data_o = vrf_rsp_data[0 +: 64];

  always_comb begin
    vrf_rd_valid = pool_rd_valid_o;
    vrf_rd_base = pool_rd_base;
    vrf_rd_elem = pool_rd_elem;
    vrf_rd_sew = pool_rd_sew;
    vrf_rd_lmul = pool_rd_lmul;
    vrf_rd_tag = pool_rd_tag;
    vrf_wr_valid = pool_wr_valid_o;
    vrf_wr_base = pool_wr_base;
    vrf_wr_elem = pool_wr_elem;
    vrf_wr_sew = pool_wr_sew;
    vrf_wr_lmul = pool_wr_lmul;
    vrf_wr_data = pool_wr_data;
    if (mem_owner_i) begin
      vrf_rd_valid = '0;
      vrf_rd_base = '0;
      vrf_rd_elem = '0;
      vrf_rd_sew = '0;
      vrf_rd_lmul = '0;
      vrf_rd_tag = '0;
      vrf_wr_valid = '0;
      vrf_wr_base = '0;
      vrf_wr_elem = '0;
      vrf_wr_sew = '0;
      vrf_wr_lmul = '0;
      vrf_wr_data = '0;
      vrf_rd_valid[0] = mem_rd_valid_i;
      vrf_rd_base[0 +: 5] = mem_base_i;
      vrf_rd_elem[0 +: 7] = mem_elem_i;
      vrf_rd_sew[0 +: 3] = mem_sew_i;
      vrf_wr_valid[0] = mem_wr_valid_i;
      vrf_wr_base[0 +: 5] = mem_base_i;
      vrf_wr_elem[0 +: 7] = mem_elem_i;
      vrf_wr_sew[0 +: 3] = mem_sew_i;
      vrf_wr_data[0 +: 64] = mem_wr_data_i;
    end
  end

  mosaic_vec_exec_pool #(
      .VLEN(128), .ELEN(64), .E(E), .L(L), .S(S), .GEN_W(GEN_W),
      .ROB_INDEX_W(ROB_INDEX_W), .UOP_INDEX_W(UOP_INDEX_W)
  ) pool (
      .clk_i(clk), .rst_i(rst), .flush_i(flush_i), .quota_i(quota_i),
      .caps_alu_i(17'h1ffff), .caps_fp_i(15'h7fff),
      .cfg_vtype_i(cfg_vtype_i), .cfg_vl_i(cfg_vl_i),
      .cfg_vstart_i(cfg_vstart_i), .cfg_vxrm_i(2'b00), .cfg_frm_i(3'b000),
      .exec_valid_i(exec_valid_i), .exec_fp_i(exec_fp_i),
      .exec_family_i(exec_family_i), .exec_op_i(exec_op_i),
      .exec_form_i(exec_form_i), .exec_vd_i(exec_vd_i),
      .exec_vs1_i(exec_vs1_i), .exec_vs2_i(exec_vs2_i),
      .exec_scalar_i(exec_scalar_i), .exec_mask_en_i(exec_mask_en_i),
      .exec_rm_i(3'b000), .exec_gen_i(exec_gen_i),
      .exec_rob_index_i(exec_rob_index_i), .exec_uop_index_i(exec_uop_index_i),
      .commit_valid_i(commit_valid_i), .exec_busy_o(exec_busy_o),
      .exec_done_o(exec_done_o), .exec_illegal_o(exec_illegal_o),
      .exec_trap_o(exec_trap_o), .exec_sat_o(), .exec_trap_elem_o(),
      .exec_elems_o(), .exec_cur_o(), .exec_acc_o(),
      .fflags_pending_o(fflags_pending_o), .fflags_arch_o(fflags_arch_o),
      .o_commit_o(), .o_commit_fflags_o(), .o_commit_ctr_o(),
      .o_macro_pending_o(), .o_src_rd_ctr_o(), .o_fpu_issues_o(),
      .o_fpu_latency_o(), .o_last_latency_o(),
      .active_slots_o(active_slots_o), .wave_read_done_o(wave_read_done_o),
      .numeric_req_o(numeric_req_o), .numeric_rsp_o(numeric_rsp_o),
      .vrf_rd_valid_o(pool_rd_valid_o), .vrf_rd_base_o(pool_rd_base),
      .vrf_rd_elem_o(pool_rd_elem), .vrf_rd_sew_o(pool_rd_sew),
      .vrf_rd_lmul_o(pool_rd_lmul), .vrf_rd_tag_o(pool_rd_tag),
      .vrf_rd_gnt_i(pool_rd_gnt_o),
      .vrf_rd_rsp_valid_i(pool_rsp_valid),
      .vrf_rd_rsp_tag_i(pool_rsp_tag), .vrf_rd_rsp_data_i(pool_rsp_data),
      .vrf_wr_valid_o(pool_wr_valid_o), .vrf_wr_base_o(pool_wr_base),
      .vrf_wr_elem_o(pool_wr_elem), .vrf_wr_sew_o(pool_wr_sew),
      .vrf_wr_lmul_o(pool_wr_lmul), .vrf_wr_data_o(pool_wr_data),
      .vrf_wr_gnt_i(pool_wr_gnt_o), .comp_valid_o(comp_valid_o),
      .comp_index_o(comp_index_o), .comp_data_o(comp_data_o),
      .comp_gen_o(comp_gen_o), .comp_rob_index_o(comp_rob_index_o),
      .comp_uop_index_o(comp_uop_index_o), .comp_ready_i(comp_ready_i)
  );

  // Physical availability is S, not the mutable quota. The pool snapshots Q.
  mosaic_vrf #(.VLEN(128), .ELEN(64), .LANES_MAX(S)) vrf (
      .clk_i(clk), .rst_i(rst), .lane_count_i(4'(S)), .plat_i(2'b00),
      .rd_valid_i(vrf_rd_valid), .rd_base_i(vrf_rd_base),
      .rd_elem_i(vrf_rd_elem), .rd_sew_i(vrf_rd_sew),
      .rd_lmul_i(vrf_rd_lmul), .rd_tag_i(vrf_rd_tag),
      .rd_gnt_o(vrf_rd_gnt), .rd_rsp_valid_o(vrf_rsp_valid),
      .rd_rsp_tag_o(vrf_rsp_tag), .rd_rsp_data_o(vrf_rsp_data),
      .wr_valid_i(vrf_wr_valid), .wr_base_i(vrf_wr_base),
      .wr_elem_i(vrf_wr_elem), .wr_sew_i(vrf_wr_sew),
      .wr_lmul_i(vrf_wr_lmul), .wr_data_i(vrf_wr_data), .wr_gnt_o(vrf_wr_gnt),
      .q_valid_i(1'b0), .q_base_i(5'b0), .q_elem_i(7'b0),
      .q_sew_i(3'b011), .q_lmul_i(4'b0),
      .o_q_valid_o(), .o_q_phys_reg_o(), .o_q_row_o(), .o_q_lo_bit_o(),
      .o_q_hi_bit_o(), .o_q_nbanks_o(), .o_q_bank0_o(), .o_q_bank1_o(),
      .o_rd_gnt_ctr(), .o_rd_conflict_ctr(), .o_rd_bad_ctr(),
      .o_wr_gnt_ctr(), .o_wr_conflict_ctr(), .o_wr_hazard_ctr(), .o_wr_bad_ctr(),
      .o_busy(), .o_vlen_o(o_vlen), .o_elen_o(), .o_vregs_o(), .o_banks_o(),
      .o_bank_w_o(), .o_rows_o(), .o_regs_per_row_o(), .o_lane_max_o(),
      .o_rd_latency_o(), .o_rd_ports_o(), .o_wr_ports_o(), .o_plat_o()
  );
endmodule
`resetall
`default_nettype wire
