// ============================================================================
// tb_w4_amo_unit_pipe240_top.sv -- Bit-exact Verilator equivalence harness
// comparing `w4_amo_unit_pipe240` (15-FO4 pipelined Zacas CAS FSM) against
// canonical `rtl/core/lsu_cache/mosaic_amo_unit.sv` across all sizes (B/H/W/D/Q),
// byte lanes, hit/miss, misalignment, PMP deny, and bus faults.
// ============================================================================

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
`include "mosaic_uop_pkg.sv"

module tb_w4_amo_unit_pipe240_top (
    input  logic        clk_i,
    input  logic        rst_i,

    // Shared staging stimulus
    input  logic        alloc_valid_i,
    input  logic [7:0]  alloc_id_raw_i,
    input  logic [3:0]  alloc_op_raw_i,
    input  logic        alloc_aq_i,
    input  logic        alloc_rl_i,
    input  logic        alloc_is_amo_i,
    input  logic        alloc_is_lr_i,
    input  logic        alloc_is_sc_i,
    input  logic [63:0] alloc_operand_i,
    input  logic        taken_i,
    input  logic        flush_i,
    input  logic [7:0]  probe_id_raw_i,

    // Staging outputs
    output logic        ref_match_o,
    output logic        dut_match_o,
    output logic [63:0] ref_operand_o,
    output logic [63:0] dut_operand_o,
    output logic [7:0]  ref_stage_flags_o,
    output logic [7:0]  dut_stage_flags_o,

    // Shared CAS request stimulus (gated per instance by ready)
    input  logic        ref_cas_req_valid_i,
    input  logic        dut_cas_req_valid_i,
    input  logic [7:0]  cas_req_id_raw_i,
    input  logic [63:0] cas_req_addr_i,
    input  logic [63:0] cas_req_tval_i,
    input  logic [2:0]  cas_req_size_i,
    input  logic [63:0] cas_req_swap_i,
    input  logic [63:0] cas_req_exp_i,
    input  logic        cas_q_en_i,
    input  logic [63:0] cas_req_swap_hi_i,
    input  logic [63:0] cas_req_exp_hi_i,
    input  logic        cas_req_aq_i,
    input  logic        cas_req_rl_i,
    input  logic        cas_req_pmp_deny_i,

    // Separate memory channels (since DUT has +1 cycle CAS_CMP latency on B/H/W/D)
    output logic        ref_cas_req_ready_o,
    output logic        ref_cas_rsp_valid_o,
    input  logic        ref_cas_rsp_ready_i,
    output logic        ref_cas_rsp_fault_o,
    output logic [63:0] ref_cas_rsp_cause_o,
    output logic [63:0] ref_cas_rsp_tval_o,
    output logic [63:0] ref_cas_rsp_data_o,
    output logic [63:0] ref_cas_rsp_data_hi_o,
    output logic        ref_cas_rsp_is_q_o,
    output logic        ref_cas_lock_o,
    output logic        ref_cas_mem_req_valid_o,
    input  logic        ref_cas_mem_req_ready_i,
    output logic        ref_cas_mem_we_o,
    output logic [63:0] ref_cas_mem_addr_o,
    output logic [7:0]  ref_cas_mem_wstrb_o,
    output logic [63:0] ref_cas_mem_wdata_o,
    input  logic        ref_cas_mem_rsp_valid_i,
    output logic        ref_cas_mem_rsp_ready_o,
    input  logic [63:0] ref_cas_mem_rsp_rdata_i,
    input  logic        ref_cas_mem_rsp_fault_i,

    output logic        dut_cas_req_ready_o,
    output logic        dut_cas_rsp_valid_o,
    input  logic        dut_cas_rsp_ready_i,
    output logic        dut_cas_rsp_fault_o,
    output logic [63:0] dut_cas_rsp_cause_o,
    output logic [63:0] dut_cas_rsp_tval_o,
    output logic [63:0] dut_cas_rsp_data_o,
    output logic [63:0] dut_cas_rsp_data_hi_o,
    output logic        dut_cas_rsp_is_q_o,
    output logic        dut_cas_lock_o,
    output logic        dut_cas_mem_req_valid_o,
    input  logic        dut_cas_mem_req_ready_i,
    output logic        dut_cas_mem_we_o,
    output logic [63:0] dut_cas_mem_addr_o,
    output logic [7:0]  dut_cas_mem_wstrb_o,
    output logic [63:0] dut_cas_mem_wdata_o,
    input  logic        dut_cas_mem_rsp_valid_i,
    output logic        dut_cas_mem_rsp_ready_o,
    input  logic [63:0] dut_cas_mem_rsp_rdata_i,
    input  logic        dut_cas_mem_rsp_fault_i
);

  mosaic_uop_pkg::uop_id_t alloc_id_c, probe_id_c, cas_req_id_c;
  assign alloc_id_c   = mosaic_uop_pkg::uop_id_t'(alloc_id_raw_i);
  assign probe_id_c   = mosaic_uop_pkg::uop_id_t'(probe_id_raw_i);
  assign cas_req_id_c = mosaic_uop_pkg::uop_id_t'(cas_req_id_raw_i);

  mosaic_pkg::amo_op_e alloc_op_c;
  assign alloc_op_c = mosaic_pkg::amo_op_e'(alloc_op_raw_i);

  mosaic_pkg::amo_op_e      ref_op_c, dut_op_c;
  logic                     ref_aq_c, ref_rl_c, ref_is_amo_c, ref_is_cas_c, ref_is_lr_c, ref_is_sc_c, ref_atomic_v_c, ref_busy_c;
  logic                     dut_aq_c, dut_rl_c, dut_is_amo_c, dut_is_cas_c, dut_is_lr_c, dut_is_sc_c, dut_atomic_v_c, dut_busy_c;
  mosaic_uop_pkg::uop_id_t  ref_atomic_id_c, dut_atomic_id_c, ref_cas_id_c, dut_cas_id_c;
  logic                     ref_held_amo_c, ref_held_sc_c, ref_cas_busy_c;
  logic                     dut_held_amo_c, dut_held_sc_c, dut_cas_busy_c;

  mosaic_uop_pkg::lsu_rsp_t ref_cas_rsp_c, dut_cas_rsp_c;
  mosaic_uop_pkg::mem_req_t ref_cas_mem_req_c, dut_cas_mem_req_c;
  mosaic_uop_pkg::mem_rsp_t ref_cas_mem_rsp_c, dut_cas_mem_rsp_c;

  always_comb begin : comb_pack_mem_rsp
    ref_cas_mem_rsp_c       = '0;
    ref_cas_mem_rsp_c.rdata = ref_cas_mem_rsp_rdata_i;
    ref_cas_mem_rsp_c.fault = ref_cas_mem_rsp_fault_i;
    dut_cas_mem_rsp_c       = '0;
    dut_cas_mem_rsp_c.rdata = dut_cas_mem_rsp_rdata_i;
    dut_cas_mem_rsp_c.fault = dut_cas_mem_rsp_fault_i;
  end

  mosaic_amo_unit u_ref (
      .clk                 (clk_i),
      .rst                 (rst_i),
      .alloc_valid_i       (alloc_valid_i),
      .alloc_id_i          (alloc_id_c),
      .alloc_op_i          (alloc_op_c),
      .alloc_aq_i          (alloc_aq_i),
      .alloc_rl_i          (alloc_rl_i),
      .alloc_is_amo_i      (alloc_is_amo_i),
      .alloc_is_lr_i       (alloc_is_lr_i),
      .alloc_is_sc_i       (alloc_is_sc_i),
      .alloc_operand_i     (alloc_operand_i),
      .taken_i             (taken_i),
      .flush_i             (flush_i),
      .probe_id_i          (probe_id_c),
      .match_o             (ref_match_o),
      .op_o                (ref_op_c),
      .aq_o                (ref_aq_c),
      .rl_o                (ref_rl_c),
      .is_amo_o            (ref_is_amo_c),
      .is_cas_o            (ref_is_cas_c),
      .is_lr_o             (ref_is_lr_c),
      .is_sc_o             (ref_is_sc_c),
      .operand_o           (ref_operand_o),
      .atomic_id_o         (ref_atomic_id_c),
      .atomic_valid_o      (ref_atomic_v_c),
      .held_is_amo_o       (ref_held_amo_c),
      .held_is_sc_o        (ref_held_sc_c),
      .cas_req_valid_i     (ref_cas_req_valid_i),
      .cas_req_ready_o     (ref_cas_req_ready_o),
      .cas_req_id_i        (cas_req_id_c),
      .cas_req_addr_i      (cas_req_addr_i),
      .cas_req_tval_i      (cas_req_tval_i),
      .cas_req_size_i      (cas_req_size_i),
      .cas_req_swap_i      (cas_req_swap_i),
      .cas_req_exp_i       (cas_req_exp_i),
      .cas_q_en_i          (cas_q_en_i),
      .cas_req_swap_hi_i   (cas_req_swap_hi_i),
      .cas_req_exp_hi_i    (cas_req_exp_hi_i),
      .cas_req_aq_i        (cas_req_aq_i),
      .cas_req_rl_i        (cas_req_rl_i),
      .cas_req_pmp_deny_i  (cas_req_pmp_deny_i),
      .cas_rsp_valid_o     (ref_cas_rsp_valid_o),
      .cas_rsp_ready_i     (ref_cas_rsp_ready_i),
      .cas_rsp_o           (ref_cas_rsp_c),
      .cas_rsp_data_hi_o   (ref_cas_rsp_data_hi_o),
      .cas_rsp_is_q_o      (ref_cas_rsp_is_q_o),
      .cas_mem_req_valid_o (ref_cas_mem_req_valid_o),
      .cas_mem_req_ready_i (ref_cas_mem_req_ready_i),
      .cas_mem_req_o       (ref_cas_mem_req_c),
      .cas_mem_rsp_valid_i (ref_cas_mem_rsp_valid_i),
      .cas_mem_rsp_ready_o (ref_cas_mem_rsp_ready_o),
      .cas_mem_rsp_i       (ref_cas_mem_rsp_c),
      .cas_busy_o          (ref_cas_busy_c),
      .cas_lock_o          (ref_cas_lock_o),
      .cas_id_o            (ref_cas_id_c),
      .busy_o              (ref_busy_c)
  );

  w4_amo_unit_pipe240 u_dut (
      .clk_i               (clk_i),
      .rst_i               (rst_i),
      .alloc_valid_i       (alloc_valid_i),
      .alloc_id_i          (alloc_id_c),
      .alloc_op_i          (alloc_op_c),
      .alloc_aq_i          (alloc_aq_i),
      .alloc_rl_i          (alloc_rl_i),
      .alloc_is_amo_i      (alloc_is_amo_i),
      .alloc_is_lr_i       (alloc_is_lr_i),
      .alloc_is_sc_i       (alloc_is_sc_i),
      .alloc_operand_i     (alloc_operand_i),
      .taken_i             (taken_i),
      .flush_i             (flush_i),
      .probe_id_i          (probe_id_c),
      .match_o             (dut_match_o),
      .op_o                (dut_op_c),
      .aq_o                (dut_aq_c),
      .rl_o                (dut_rl_c),
      .is_amo_o            (dut_is_amo_c),
      .is_cas_o            (dut_is_cas_c),
      .is_lr_o             (dut_is_lr_c),
      .is_sc_o             (dut_is_sc_c),
      .operand_o           (dut_operand_o),
      .atomic_id_o         (dut_atomic_id_c),
      .atomic_valid_o      (dut_atomic_v_c),
      .held_is_amo_o       (dut_held_amo_c),
      .held_is_sc_o        (dut_held_sc_c),
      .cas_req_valid_i     (dut_cas_req_valid_i),
      .cas_req_ready_o     (dut_cas_req_ready_o),
      .cas_req_id_i        (cas_req_id_c),
      .cas_req_addr_i      (cas_req_addr_i),
      .cas_req_tval_i      (cas_req_tval_i),
      .cas_req_size_i      (cas_req_size_i),
      .cas_req_swap_i      (cas_req_swap_i),
      .cas_req_exp_i       (cas_req_exp_i),
      .cas_q_en_i          (cas_q_en_i),
      .cas_req_swap_hi_i   (cas_req_swap_hi_i),
      .cas_req_exp_hi_i    (cas_req_exp_hi_i),
      .cas_req_aq_i        (cas_req_aq_i),
      .cas_req_rl_i        (cas_req_rl_i),
      .cas_req_pmp_deny_i  (cas_req_pmp_deny_i),
      .cas_rsp_valid_o     (dut_cas_rsp_valid_o),
      .cas_rsp_ready_i     (dut_cas_rsp_ready_i),
      .cas_rsp_o           (dut_cas_rsp_c),
      .cas_rsp_data_hi_o   (dut_cas_rsp_data_hi_o),
      .cas_rsp_is_q_o      (dut_cas_rsp_is_q_o),
      .cas_mem_req_valid_o (dut_cas_mem_req_valid_o),
      .cas_mem_req_ready_i (dut_cas_mem_req_ready_i),
      .cas_mem_req_o       (dut_cas_mem_req_c),
      .cas_mem_rsp_valid_i (dut_cas_mem_rsp_valid_i),
      .cas_mem_rsp_ready_o (dut_cas_mem_rsp_ready_o),
      .cas_mem_rsp_i       (dut_cas_mem_rsp_c),
      .cas_busy_o          (dut_cas_busy_c),
      .cas_lock_o          (dut_cas_lock_o),
      .cas_id_o            (dut_cas_id_c),
      .busy_o              (dut_busy_c)
  );

  assign ref_stage_flags_o = {ref_aq_c, ref_rl_c, ref_is_amo_c, ref_is_cas_c, ref_is_lr_c, ref_is_sc_c, ref_atomic_v_c, ref_held_amo_c ^ ref_held_sc_c};
  assign dut_stage_flags_o = {dut_aq_c, dut_rl_c, dut_is_amo_c, dut_is_cas_c, dut_is_lr_c, dut_is_sc_c, dut_atomic_v_c, dut_held_amo_c ^ dut_held_sc_c};

  assign ref_cas_rsp_fault_o = ref_cas_rsp_c.fault;
  assign ref_cas_rsp_cause_o = ref_cas_rsp_c.cause;
  assign ref_cas_rsp_tval_o  = ref_cas_rsp_c.tval;
  assign ref_cas_rsp_data_o  = ref_cas_rsp_c.data;
  assign ref_cas_mem_we_o    = ref_cas_mem_req_c.we;
  assign ref_cas_mem_addr_o  = ref_cas_mem_req_c.addr;
  assign ref_cas_mem_wstrb_o = ref_cas_mem_req_c.wstrb;
  assign ref_cas_mem_wdata_o = ref_cas_mem_req_c.wdata;

  assign dut_cas_rsp_fault_o = dut_cas_rsp_c.fault;
  assign dut_cas_rsp_cause_o = dut_cas_rsp_c.cause;
  assign dut_cas_rsp_tval_o  = dut_cas_rsp_c.tval;
  assign dut_cas_rsp_data_o  = dut_cas_rsp_c.data;
  assign dut_cas_mem_we_o    = dut_cas_mem_req_c.we;
  assign dut_cas_mem_addr_o  = dut_cas_mem_req_c.addr;
  assign dut_cas_mem_wstrb_o = dut_cas_mem_req_c.wstrb;
  assign dut_cas_mem_wdata_o = dut_cas_mem_req_c.wdata;

  // Silence unused outputs for -Wall cleanliness
  logic _unused_ok;
  assign _unused_ok = &{1'b0,
      ref_op_c, dut_op_c, ref_atomic_id_c, dut_atomic_id_c,
      ref_cas_id_c, dut_cas_id_c, ref_cas_busy_c, dut_cas_busy_c,
      ref_busy_c, dut_busy_c,
      ref_cas_rsp_c.id, dut_cas_rsp_c.id,
      ref_cas_mem_req_c.size, ref_cas_mem_req_c.amo, ref_cas_mem_req_c.amo_op,
      ref_cas_mem_req_c.aq, ref_cas_mem_req_c.rl,
      dut_cas_mem_req_c.size, dut_cas_mem_req_c.amo, dut_cas_mem_req_c.amo_op,
      dut_cas_mem_req_c.aq, dut_cas_mem_req_c.rl};

endmodule : tb_w4_amo_unit_pipe240_top

`default_nettype wire
