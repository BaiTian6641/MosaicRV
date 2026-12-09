// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 18B O6 — Direct Inline End-to-End Integration Wrapper
// (`sim/tb/tb_chimera_v25_core_inline_top.sv`)
// ============================================================================
// Connects LIVE `mosaic_chimera_v25_fe` -> LIVE `mosaic_chimera_uop_bridge` ->
// LIVE `mosaic_core` (`W4_STD` 4-wide OoO RVA23+RVV backend) directly into
// `u_iqueue`, proving:
//   1. `mode_key==0`: literal 0-cycle Native RVA23 bypass executing real RV64.
//   2. `mode_key!=0`: live guest bytecode -> Chimera v2.5 -> Bridge -> `u_iqueue`
//      -> Rename -> PRF -> IQ -> ALU/LSU/Tile-L0 -> ROB -> Architectural Retire
//      (including `O3a` Self-XOR, `O3b` Zba scaled-index LD/ST fusion, and
//      `P0-UOC-2` autonomous UOC auto-refill + 1-cycle warm UOC hit injection!).
//   3. Live `I08` OOB sandbox shrink -> precise trap delivery at `mosaic_core`
//      ROB head (`trap_valid_o=1`, `trap_cause_o=5`) with ZERO leaked stores!
// ============================================================================

`default_nettype none
`include "mosaic_cfg_pkg.svh"
`include "mosaic_id_pkg.svh"
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"

module tb_chimera_v25_core_inline_top #(
    parameter logic [63:0] RESET_PC = 64'h0000_0000_8000_0000,
    localparam int unsigned XLEN     = mosaic_cfg_pkg::MOSAIC_XLEN,
    localparam int unsigned FETCH_N  = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING,
    localparam int unsigned REQ_ID_W = (FETCH_N <= 1) ? 1 : $clog2(FETCH_N),
    localparam int unsigned ROB_N    = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned EPOCH_W  = (ROB_N <= 1) ? 2 : ($clog2(ROB_N) + 1),
    localparam int unsigned RET_N    = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    localparam int unsigned EMIT_W   = 4
) (
    input  logic                          clk_i,
    input  logic                          rst_n_i,

    // Chimera v2.5 Control, Pack Config & Guest Fetch Interface
    input  logic [7:0]                    mode_key_i,
    input  logic [7:0]                    vmid_i,
    input  logic                          cfg_valid_i,
    input  logic [2:0]                    cfg_op_i,
    input  logic [9:0]                    cfg_idx_i,
    input  logic [2:0]                    cfg_subword_i,
    input  logic [63:0]                   cfg_data_i,
    input  logic                          xcmd_valid_i,
    input  logic [2:0]                    xcmd_op_i,
    input  logic [63:0]                   xcmd_arg_i,
    input  logic                          linmem_cfg_we_i,
    input  logic                          linmem_cfg_en_i,
    input  logic [63:0]                   linmem_base_i,
    input  logic [63:0]                   linmem_limit_i,
    input  logic                          fetch_valid_i,
    input  logic [63:0]                   fetch_pc_i,
    input  logic [127:0]                  fetch_bytes_i,
    input  logic [4:0]                    fetch_valid_bytes_i,
    input  logic                          fetch_bundle_flush_i,
    input  logic                          uoc_en_i,
    input  logic                          uoc_auto_rf_en_i,
    input  logic                          addr_mem_fuse_en_i,
    input  logic                          uoc_lk_valid_i,
    input  logic [63:0]                   uoc_lk_pc_i,

    // Backing Native IMEM / DMEM Ports
    output logic                          imem_req_valid_o,
    input  logic                          imem_req_ready_i,
    output logic [XLEN-1:0]               imem_req_addr_o,
    output logic [REQ_ID_W-1:0]           imem_req_id_o,
    output logic [EPOCH_W-1:0]            imem_req_epoch_o,
    input  logic                          imem_rsp_valid_i,
    input  logic [XLEN-1:0]               imem_rsp_rdata_i,
    input  logic [REQ_ID_W-1:0]           imem_rsp_id_i,
    input  logic [EPOCH_W-1:0]            imem_rsp_epoch_i,
    input  logic [2:0]                    imem_rsp_len_i,

    output logic                          dmem_req_valid_o,
    input  logic                          dmem_req_ready_i,
    output logic                          dmem_req_we_o,
    output logic [XLEN-1:0]               dmem_req_addr_o,
    output logic [2:0]                    dmem_req_size_o,
    output logic [7:0]                    dmem_req_wstrb_o,
    output logic [XLEN-1:0]               dmem_req_wdata_o,
    input  logic                          dmem_rsp_valid_i,
    input  logic [XLEN-1:0]               dmem_rsp_rdata_i,

    // Observability (Chimera FE + Bridge + Live mosaic_core Retire/Trap)
    output logic                          fe_fetch_ready_o,
    output logic                          fe_native_bypass_o,
    output logic                          fe_xcmd_ok_o,
    output logic [2:0]                    fe_pack_state_o,
    output logic                          fe_chimera_entered_o,
    output logic                          fe_uoc_hit_o,
    output logic                          fe_uoc_auto_rf_fired_o,
    output logic [31:0]                   fe_uc_fill_ctr_o,
    output logic [31:0]                   fe_uc_hit_ctr_o,
    output logic                          bridge_inj_en_o,
    output logic                          bridge_inj_valid_o,
    output logic                          core_inj_ready_o,
    output logic [31:0]                   core_commit_ctr_o,
    output logic                          core_trap_valid_o,
    output logic [XLEN-1:0]               core_trap_cause_o,
    output logic [XLEN-1:0]               core_trap_epc_o,
    output logic [RET_N-1:0]              rvfi_valid_o,
    output logic [RET_N-1:0]              rvfi_trap_o,
    output logic [RET_N-1:0]              rvfi_rd_we_o,
    output logic [RET_N*5-1:0]            rvfi_rd_addr_o,
    output logic [RET_N*XLEN-1:0]         rvfi_rd_wdata_o,
    output logic [RET_N-1:0]              rvfi_mem_we_o,
    output logic [RET_N*XLEN-1:0]         rvfi_mem_addr_o,
    output logic [RET_N*XLEN-1:0]         rvfi_mem_wdata_o
);

    localparam int unsigned CTL_W = $bits(mosaic_pkg::decode_ctl_t);
    localparam int unsigned CNT_W = $clog2(EMIT_W + 1);

    // Chimera v2.5 FE outputs
    logic [EMIT_W-1:0]     fe_emit_valid_w;
    logic [EMIT_W*3-1:0]   fe_emit_cls_w;
    logic [EMIT_W*2-1:0]   fe_emit_dom_w;
    logic [EMIT_W*6-1:0]   fe_emit_rd_w, fe_emit_rs1_w, fe_emit_rs2_w, fe_emit_rs3_w, fe_emit_op_w;
    logic [EMIT_W*64-1:0]  fe_emit_imm_w, fe_emit_pc_w;
    logic [EMIT_W*3-1:0]   fe_emit_msz_w, fe_emit_aux_w;
    logic [EMIT_W-1:0]     fe_emit_uimm_w, fe_emit_amo_w, fe_emit_aq_w, fe_emit_rl_w;
    logic [EMIT_W-1:0]     fe_emit_ext_w, fe_emit_f0_w, fe_emit_f1_w;
    logic                  fe_trap_valid_w, fe_oob_trap_w;
    logic [63:0]           fe_trap_pc_w;
    logic                  core_coh_wr_v_w;
    logic [XLEN-1:0]       core_coh_wr_addr_w;

    // Bridge -> mosaic_core u_iqueue wires
    logic                  inj_en_w;
    logic                  inj_valid_w;
    logic [CNT_W-1:0]      inj_count_w;
    logic [EMIT_W*XLEN-1:0] inj_pc_w;
    logic [EMIT_W*CTL_W-1:0] inj_ctl_w;
    logic [EMIT_W*3-1:0]   inj_len_w;
    logic [EMIT_W*32-1:0]  inj_bits_w;
    logic                  inj_ready_w;
    logic                  chimera_active_c;

    assign chimera_active_c = (mode_key_i != 8'd0) && fe_chimera_entered_o;
    assign bridge_inj_en_o  = inj_en_w;
    assign bridge_inj_valid_o = inj_valid_w;
    assign core_inj_ready_o = inj_ready_w;

    /* verilator lint_off PINCONNECTEMPTY */
    mosaic_chimera_v25_fe #(
        .EMIT_W          (EMIT_W),
        .UOC_ENTRIES     (64),
        .UOC_WAYS        (4),
        .SKEWED_XOR_WAYS (1'b1),
        .TPL_XOR_COMPACT (1'b1),
        .LUT_XOR_COMPACT (1'b1),
        .SYNC_UOC_RD     (1'b0),
        .COLD_MCP2_EN    (1'b0)
    ) u_chimera_fe (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_i),
        .mode_key_i               (mode_key_i),
        .vmid_i                   (vmid_i),
        .hw_caps_i                (32'h000F_FFFF),
        .flush_i                  (1'b0),
        .out_ready_i              (chimera_active_c ? inj_ready_w : 1'b1),
        .native_valid_i           ('0),
        .native_pc_i              ('0),
        .native_insn_i            ('0),
        .cfg_valid_i              (cfg_valid_i),
        .cfg_op_i                 (cfg_op_i),
        .cfg_idx_i                (cfg_idx_i),
        .cfg_subword_i            (cfg_subword_i),
        .cfg_data_i               (cfg_data_i),
        .xcmd_valid_i             (xcmd_valid_i),
        .xcmd_op_i                (xcmd_op_i),
        .xcmd_arg_i               (xcmd_arg_i),
        .linmem_cfg_we_i          (linmem_cfg_we_i),
        .linmem_cfg_en_i          (linmem_cfg_en_i),
        .linmem_base_i            (linmem_base_i),
        .linmem_limit_i           (linmem_limit_i),
        .fence_i_i                (1'b0),
        .coh_inv_valid_i          (core_coh_wr_v_w && !chimera_active_c),
        .coh_inv_addr_i           (core_coh_wr_addr_w),
        .ckpt_save_i              (1'b0),
        .ckpt_save_id_i           ('0),
        .arch_commit_i            (1'b0),
        .rollback_valid_i         (1'b0),
        .rollback_to_arch_i       (1'b0),
        .rollback_ckpt_id_i       ('0),
        .fetch_valid_i            (fetch_valid_i),
        .fetch_pc_i               (fetch_pc_i),
        .fetch_bytes_i            (fetch_bytes_i),
        .fetch_valid_bytes_i      (fetch_valid_bytes_i),
        .fetch_asid_i             (16'd1),
        .fetch_phys_page_i        (44'h80000),
        .fetch_code_gen_i         (16'd1),
        .fetch_exec_perm_ok_i     (1'b1),
        .fetch_bundle_flush_i     (fetch_bundle_flush_i),
        .fetch_linmem_addr_i      (64'd0),
        .cstack_cmd_valid_i       (1'b0),
        .cstack_cmd_op_i          (3'd0),
        .cstack_cmd_depth_i       (5'd0),
        .cstack_cmd_cond_i        (1'b0),
        .cstack_cmd_taken_i       (1'b0),
        .cstack_cmd_arity_i       (2'd0),
        .cstack_cmd_cont_pc_i     (64'd0),
        .cstack_cmd_end_pc_i      (64'd0),
        .uoc_en_i                 (uoc_en_i),
        .uoc_lk_valid_i           (uoc_lk_valid_i),
        .uoc_lk_pc_i              (uoc_lk_pc_i),
        .uoc_lk_sp_i              (5'd0),
        .uoc_rf_valid_i           (1'b0),
        .uoc_rf_pc_i              (64'd0),
        .uoc_rf_sp_entry_i        (5'd0),
        .uoc_rf_sp_exit_i         (5'd0),
        .uoc_rf_guest_bytes_i     (7'd0),
        .uoc_rf_guest_ops_i       (4'd0),
        .uoc_rf_tail_kind_i       (3'd0),
        .uoc_rf_branch_tgt_pc_i   (64'd0),
        .uoc_rf_uop_valid_i       ('0),
        .uoc_rf_uop_cls_i         ('0),
        .uoc_rf_uop_dom_i         ('0),
        .uoc_rf_uop_rd_i          ('0),
        .uoc_rf_uop_rs1_i         ('0),
        .uoc_rf_uop_rs2_i         ('0),
        .uoc_rf_uop_rs3_i         ('0),
        .uoc_rf_uop_op_i          ('0),
        .uoc_rf_uop_msz_i         ('0),
        .uoc_rf_uop_aux_i         ('0),
        .uoc_rf_uop_use_imm_i     ('0),
        .uoc_rf_uop_is_amo_i      ('0),
        .uoc_rf_uop_amo_aq_i      ('0),
        .uoc_rf_uop_amo_rl_i      ('0),
        .uoc_rf_uop_is_linmem_i   ('0),
        .uoc_rf_uop_flag0_i       ('0),
        .uoc_rf_uop_flag1_i       ('0),
        .uoc_rf_uop_ztso_i        ('0),
        .uoc_rf_uop_wr_aux6_i     ('0),
        .uoc_rf_uop_rd_aux6_i     ('0),
        .uoc_rf_uop_ext_alu_i     ('0),
        .uoc_rf_uop_store_auth_i  ('0),
        .uoc_rf_uop_macro_cont_prev_i('0),
        .uoc_rf_uop_macro_cont_next_i('0),
        .uoc_rf_uop_imm_i         ('0),
        .uoc_canon_rat_en_i       (1'b0),
        .uoc_lk_canon_rat_ok_i    (1'b1),
        .uoc_rf_canon_rat_i       (1'b1),
        .uoc_rf_trace_has_br0_i   (1'b0),
        .uoc_rf_trace_br0_slot_i  (2'd0),
        .uoc_rf_trace_br0_pred_taken_i(1'b0),
        .uoc_rf_trace_br0_alt_pc_i(64'd0),
        .uoc_rf_trace_br0_alt_sp_i(5'd0),
        .uoc_auto_rf_en_i         (uoc_auto_rf_en_i),
        .addr_mem_fuse_en_i       (addr_mem_fuse_en_i),
        .call_push_i              (1'b0),
        .call_pop_i               (1'b0),
        .call_ret_pc_i            (64'd0),
        .call_caller_sp_i         (5'd0),
        .call_ret_pc_o            (),
        .call_caller_sp_o         (),
        .call_win_id_o            (),
        .call_depth_o             (),
        .frame_spill_req_o        (),
        .frame_fill_req_o         (),
        .uoc_hit_o                (fe_uoc_hit_o),
        .uoc_guest_bytes_o        (),
        .uoc_guest_ops_o          (),
        .uoc_sp_exit_o            (),
        .uoc_tail_kind_o          (),
        .uoc_fallthrough_pc_o     (),
        .uoc_branch_tgt_pc_o      (),
        .uoc_canon_rat_o          (),
        .uoc_trace_has_br0_o      (),
        .uoc_trace_br0_slot_o     (),
        .uoc_trace_br0_pred_taken_o(),
        .uoc_trace_br0_alt_pc_o   (),
        .uoc_trace_br0_alt_sp_o   (),
        .uoc_auto_rf_fired_o      (fe_uoc_auto_rf_fired_o),
        .native_bypass_o          (fe_native_bypass_o),
        .native_out_valid_o       (),
        .native_out_pc_o          (),
        .native_out_insn_o        (),
        .fetch_ready_o            (fe_fetch_ready_o),
        .fetch_consumed_valid_o   (),
        .fetch_consumed_bytes_o   (),
        .fetch_consumed_ops_o     (),
        .emit_valid_o             (fe_emit_valid_w),
        .emit_class_o             (fe_emit_cls_w),
        .emit_domain_o            (fe_emit_dom_w),
        .emit_rd_o                (fe_emit_rd_w),
        .emit_rs1_o               (fe_emit_rs1_w),
        .emit_rs2_o               (fe_emit_rs2_w),
        .emit_rs3_o               (fe_emit_rs3_w),
        .emit_imm_o               (fe_emit_imm_w),
        .emit_pc_o                (fe_emit_pc_w),
        .emit_op_o                (fe_emit_op_w),
        .emit_mem_size_o          (fe_emit_msz_w),
        .emit_aux_ctrl_o          (fe_emit_aux_w),
        .emit_use_imm_o           (fe_emit_uimm_w),
        .emit_is_amo_o            (fe_emit_amo_w),
        .emit_amo_aq_o            (fe_emit_aq_w),
        .emit_amo_rl_o            (fe_emit_rl_w),
        .emit_ztso_o              (),
        .emit_is_mmio_o           (),
        .emit_is_linmem_o         (),
        .emit_bounds_ok_o         (),
        .emit_is_ext_alu_o        (fe_emit_ext_w),
        .emit_wr_aux6_o           (),
        .emit_rd_aux6_o           (),
        .emit_op_flag0_o          (fe_emit_f0_w),
        .emit_op_flag1_o          (fe_emit_f1_w),
        .emit_macro_first_o       (),
        .emit_macro_last_o        (),
        .emit_store_auth_o        (),
        .cstack_br_valid_o        (),
        .cstack_br_target_o       (),
        .cstack_sp_o              (),
        .xcmd_ok_o                (fe_xcmd_ok_o),
        .pack_state_o             (fe_pack_state_o),
        .chimera_entered_o        (fe_chimera_entered_o),
        .pack_hash_o              (),
        .decode_epoch_o           (),
        .ztso_en_o                (),
        .stack_rat_en_o           (),
        .sp_depth_o               (),
        .f_emit_stack_rat_o       (),
        .macro_inflight_o         (),
        .trap_valid_o             (fe_trap_valid_w),
        .oob_trap_o               (fe_oob_trap_w),
        .trap_code_o              (),
        .trap_pc_o                (fe_trap_pc_w),
        .trap_tval_o              (),
        .o_duc_hit_ctr_o          (),
        .o_duc_miss_ctr_o         (),
        .o_guest_op_ctr_o         (),
        .o_emit_uop_ctr_o         (),
        .o_fold_ctr_o             (),
        .o_uc_hit_ctr_o           (fe_uc_hit_ctr_o),
        .o_uc_miss_ctr_o          (),
        .o_uc_fill_ctr_o          (fe_uc_fill_ctr_o)
    );

    mosaic_chimera_uop_bridge #(
        .EMIT_W (EMIT_W),
        .XLEN   (XLEN)
    ) u_bridge (
        .chimera_active_i (chimera_active_c),
        .emit_valid_i     (fe_emit_valid_w),
        .emit_class_i     (fe_emit_cls_w),
        .emit_domain_i    (fe_emit_dom_w),
        .emit_rd_i        (fe_emit_rd_w),
        .emit_rs1_i       (fe_emit_rs1_w),
        .emit_rs2_i       (fe_emit_rs2_w),
        .emit_rs3_i       (fe_emit_rs3_w),
        .emit_imm_i       (fe_emit_imm_w),
        .emit_pc_i        (fe_emit_pc_w),
        .emit_op_i        (fe_emit_op_w),
        .emit_mem_size_i  (fe_emit_msz_w),
        .emit_aux_ctrl_i  (fe_emit_aux_w),
        .emit_use_imm_i   (fe_emit_uimm_w),
        .emit_is_amo_i    (fe_emit_amo_w),
        .emit_amo_aq_i    (fe_emit_aq_w),
        .emit_amo_rl_i    (fe_emit_rl_w),
        .emit_is_ext_alu_i(fe_emit_ext_w),
        .emit_op_flag0_i  (fe_emit_f0_w),
        .emit_op_flag1_i  (fe_emit_f1_w),
        .trap_valid_i     (fe_trap_valid_w),
        .oob_trap_i       (fe_oob_trap_w),
        .trap_pc_i        (fe_trap_pc_w),
        .inj_en_o         (inj_en_w),
        .inj_valid_o      (inj_valid_w),
        .inj_count_o      (inj_count_w),
        .inj_pc_o         (inj_pc_w),
        .inj_ctl_o        (inj_ctl_w),
        .inj_len_o        (inj_len_w),
        .inj_bits_o       (inj_bits_w)
    );

    // Pack native IMEM/DMEM structs for canonical mosaic_core
    /* verilator lint_off UNUSEDSIGNAL */
    mosaic_uop_pkg::mem_req_t core_imem_req, core_dmem_req;
    /* verilator lint_on UNUSEDSIGNAL */
    mosaic_uop_pkg::mem_rsp_t core_imem_rsp, core_dmem_rsp;

    assign imem_req_addr_o    = core_imem_req.addr;
    assign dmem_req_we_o      = core_dmem_req.we;
    assign dmem_req_addr_o    = core_dmem_req.addr;
    assign dmem_req_size_o    = core_dmem_req.size;
    assign dmem_req_wstrb_o   = core_dmem_req.wstrb;
    assign dmem_req_wdata_o   = core_dmem_req.wdata;

    always_comb begin
        core_imem_rsp       = '0;
        core_imem_rsp.rdata = imem_rsp_rdata_i;
        core_imem_rsp.fault = 1'b0;
        core_dmem_rsp       = '0;
        core_dmem_rsp.rdata = dmem_rsp_rdata_i;
        core_dmem_rsp.fault = 1'b0;
    end

    /* verilator lint_off PINMISSING */
    mosaic_core #(
        .HART_ID    (0),
        .RESET_PC   (RESET_PC),
        .VEC_ENABLE (1'b0)
    ) u_core (
        .clk                    (clk_i),
        .rst                    (!rst_n_i),
        .fab_dyn_i              (1'b0),
        .fab_sched_mode_i       (2'd0),
        .cache_en_i             (1'b0),
        .loc_llb_en_i           (1'b0),
        .loc_pf_en_i            (1'b0),
        .loc_pf_conf_thresh_i   (2'd0),
        .loc_snoop_all_i        (1'b0),
        .lane_quota_req_i       (1'b0),
        .lane_quota_val_i       (5'd0),
        .vec_coalesce_dis_i     (1'b0),
        .imem_req_valid         (imem_req_valid_o),
        .imem_req               (core_imem_req),
        .imem_req_ready         (imem_req_ready_i),
        .imem_req_id            (imem_req_id_o),
        .imem_req_epoch         (imem_req_epoch_o),
        .imem_rsp_valid         (imem_rsp_valid_i),
        .imem_rsp_ready         (),
        .imem_rsp               (core_imem_rsp),
        .imem_rsp_id            (imem_rsp_id_i),
        .imem_rsp_epoch         (imem_rsp_epoch_i),
        .imem_rsp_len           (imem_rsp_len_i),
        .dmem_req_valid         (dmem_req_valid_o),
        .dmem_req_dirty_wb      (),
        .dmem_req               (core_dmem_req),
        .dmem_req_ready         (dmem_req_ready_i),
        .dmem_rsp_valid         (dmem_rsp_valid_i),
        .dmem_rsp_ready         (),
        .dmem_rsp               (core_dmem_rsp),
        .ext_write_valid        (1'b0),
        .ext_write_addr         ('0),
        .ext_write_bytes        (4'd0),
        .ev_valid               (rvfi_valid_o),
        .ev_trap                (rvfi_trap_o),
        .ev_reg_we              (rvfi_rd_we_o),
        .ev_rd                  (rvfi_rd_addr_o),
        .ev_value               (rvfi_rd_wdata_o),
        .ev_store               (rvfi_mem_we_o),
        .ev_store_addr          (rvfi_mem_addr_o),
        .ev_store_data          (rvfi_mem_wdata_o),
        .o_commit_ctr           (core_commit_ctr_o),
        .o_trap_valid           (core_trap_valid_o),
        .o_trap_cause           (core_trap_cause_o),
        .o_trap_epc             (core_trap_epc_o),
        .irq_soft_i             (1'b0),
        .irq_timer_i            (1'b0),
        .irq_ext_i              (1'b0),
        .irq_seip_i             (1'b0),
        .mtime_i                (64'd0),
        .unconv_lt_en_i         (1'b0),
        .unconv_mpp_en_i        (1'b0),
        .unconv_shadow_en_i     (1'b0),
        .unconv_vrep_en_i       (1'b0),
        .unconv_bctrl_en_i      (1'b0),
        .unconv_spec_off_i      (1'b1),
        .fe_bpu_en_i            (1'b1),
        .fe_fast_fetch_en_i     (1'b1),
        .ext_admit_hold_i       (1'b0),
        .ext_borrow_wb_valid_i  (1'b0),
        .ext_borrow_wb_ev_i     ('0),
        .o_coh_wr_valid         (core_coh_wr_v_w),
        .o_coh_wr_addr          (core_coh_wr_addr_w),
        .fe_policy_ovr_en_i     (1'b0),
        .fe_policy_i            (32'h0001_FFFF),
        .chimera_inj_en_i       (inj_en_w),
        .chimera_inj_valid_i    (inj_valid_w),
        .chimera_inj_count_i    (inj_count_w),
        .chimera_inj_pc_i       (inj_pc_w),
        .chimera_inj_ctl_i      (inj_ctl_w),
        .chimera_inj_len_i      (inj_len_w),
        .chimera_inj_bits_i     (inj_bits_w),
        .chimera_inj_ready_o    (inj_ready_w)
    );
    /* verilator lint_on PINMISSING */
    /* verilator lint_on PINCONNECTEMPTY */

endmodule
