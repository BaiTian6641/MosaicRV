// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang138k_wasm_mmio.sv -- Wishbone B4 MMIO Bridge (`0x1001_0000`) to the
// Canonical Wave 14A Chimera v2 Hardware WebAssembly Engine:
//   * `archive/rtl_legacy_chimera/mosaic_chimera_ctrl.sv`    (CHM4 Pack Lifecycle & Dynamic Ztso)
//   * `archive/rtl_legacy_chimera/mosaic_chimera_parsevm.sv` (256-Entry 1RW SRAM LUT + LEB128 ParseVM)
//   * `archive/rtl_legacy_chimera/mosaic_chimera_emitter.sv` (4-Wide Stack-RAT + 66-bit Bounds Guard)
//
// Zero duplicated Chimera RTL: instantiates the canonical Wave 14A modules
// directly so bare-metal firmware on Tang Mega 138K can dynamically load
// `wasm_core_v1` pack templates, parse live Wasm bytecodes, run hardware
// Stack-RAT folding & OOB linear-memory bounds checks, and stream real
// hardware telemetry counters over UART.
//
// Register Map (8-byte aligned offsets from 0x1001_0000):
//   +0x00 WASM_CTRL_CMD    W: [2:0]=xcmd_op (0=QUERY,1=STAGE,2=VAL,3=ACT,4=ENTER,5=LEAVE,6=INV)
//                          R: {32'd0, active_pack_hash[31:0]}
//   +0x08 WASM_STATUS      R: [2:0]=pack_state, [5:3]=staged_state, [6]=active_valid,
//                             [7]=entered, [8]=stack_rat_en, [9]=linmem_guard_en,
//                             [10]=v2_emit, [11]=ztso_en, [12]=emit_busy, [13]=parse_busy,
//                             [14]=xcmd_ok_lat, [15]=xcmd_rej_lat, [20:16]=sp_depth,
//                             [23:21]=3'd0, [31:24]=decode_epoch,
//                             [39:32]=xcmd_fault, [47:40]=emit_trap_code_lat,
//                             [55:48]=parse_fault_lat, [63:56]={2'd0, parse_tpl_lat}
//   +0x10 WASM_CFG_ADDR    RW: [9:0]=idx, [12:10]=subword, [14:13]=cfg_op,
//                              [16]=sel_lut_ctrl, [17]=sel_lut_entry, [18]=sel_emit_tpl
//   +0x18 WASM_CFG_DATA    W: 64-bit payload routed per WASM_CFG_ADDR target
//   +0x20 WASM_LINMEM_BASE RW: 64-bit linear-memory sandbox base address
//   +0x28 WASM_LINMEM_LIM  RW: 64-bit sandbox limit (W triggers linmem_cfg_we, en=(val!=0))
//   +0x30 WASM_MODE_KEY    RW: [7:0]=mode_key (0=bypass, 3=wasm_core_v1),
//                              [8]=flush, [9]=ckpt_save, [10]=rollback_arch,
//                              [11]=arch_commit, [13:12]=ckpt_id
//   +0x38 WASM_PARSE_LO    RW: bytes[63:0]
//   +0x40 WASM_PARSE_HI    RW: bytes[127:64]
//   +0x48 WASM_PARSE_GO    W: [4:0]=valid_bytes -> trigger ParseVM lookup/parse
//                          R: {parse_busy, accept_lat, reject_lat, used_cam_lat, 4'd0,
//                              parse_fault_lat, 3'd0, parse_len_lat, 2'd0, parse_tpl_lat, 32'd0}
//   +0x50 WASM_PARSE_F0    R: latched parsevm.field0_o
//   +0x58 WASM_PARSE_F1    R: latched parsevm.field1_o
//   +0x60..+0x78 LANE_F0[0..3] RW: 64-bit field0 for emitter lanes 0..3
//   +0x80..+0x98 LANE_F1[0..3] RW: 64-bit field1 for emitter lanes 0..3
//   +0xA0 WASM_EMIT_GO     W: [3:0]=in_valid, [4]=auto_from_parse,
//                             [15:8]=tpl0, [23:16]=tpl1, [31:24]=tpl2, [39:32]=tpl3,
//                             [63:48]=pc_base[15:0]
//   +0xA8 WASM_EMIT_RES0   R: [3:0]=emit_valid_lat, [7]=trap_valid_lat, [15:8]=trap_code_lat,
//                             [21:16]=rd0, [27:22]=rs1_0, [33:28]=rs2_0, [39:34]=op0,
//                             [42:40]=cls0, [43]=bounds_ok0, [44]=is_linmem0, [45]=use_imm0,
//                             [46]=mfirst0, [47]=mlast0, [63:48]=imm0[15:0]
//   +0xB0 WASM_EMIT_TVAL   R: trap_valid_lat ? trap_tval_lat : imm0_lat (full 64b)
//   +0xB8 WASM_CTR_OPS     R: {o_emit_uop_ctr_o[31:0], o_guest_op_ctr_o[31:0]}
//   +0xC0 WASM_CTR_FOLDS   R: {o_oob_trap_ctr_o[31:0], o_fold_ctr_o[31:0]}
//   +0xC8 WASM_CTR_PARSE   R: {o_vm_accept_ctr_o[31:0], o_cam_hit_ctr_o[31:0]}
//   +0xD0 WASM_CTR_CTRL    R: {o_rollback_ctr_o[31:0], o_activate_ctr_o[31:0]}
// ============================================================================

`ifndef TANG138K_WASM_MMIO_SV_
`define TANG138K_WASM_MMIO_SV_

`default_nettype none

module tang138k_wasm_mmio #(
    parameter int unsigned CAM_ENTRIES  = 32,
    parameter int unsigned PROG_ENTRIES = 64,
    parameter int unsigned LUT_ENTRIES  = 256,
    parameter int unsigned EMIT_W       = 4,
    parameter int unsigned TPL_DEPTH    = 256,
    parameter int unsigned STACK_DEPTH  = 16,
    parameter int unsigned LOCAL_DEPTH  = 16,
    parameter int unsigned CKPT_N       = 4
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // 64-bit Wishbone B4 Pipelined Slave
    input  logic        wb_cyc_i,
    input  logic        wb_stb_i,
    input  logic        wb_we_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [11:0] wb_adr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [63:0] wb_dat_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [7:0]  wb_sel_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        wb_stall_o,
    output logic        wb_ack_o,
    output logic        wb_err_o,
    output logic [63:0] wb_dat_o,

    // Hardware status sideband to SoC LEDs / telemetry
    output logic        wasm_active_o,
    output logic        wasm_ztso_req_o,
    output logic [31:0] wasm_fold_ctr_o,
    output logic [31:0] wasm_oob_trap_ctr_o
);

  localparam int unsigned TPL_IDX_W = (TPL_DEPTH <= 1) ? 1 : $clog2(TPL_DEPTH);
  localparam int unsigned SP_W      = $clog2(STACK_DEPTH + 1);
  localparam int unsigned CKPT_W    = (CKPT_N <= 1) ? 1 : $clog2(CKPT_N);
  localparam logic [31:0] HW_CAPS_V2 = 32'h0000_FFFF;

  logic rst_n_c;
  assign rst_n_c = !rst_i;

  // ------------------------------------------------------- Control Signals
  logic        wb_req_c;
  logic [4:0]  reg_idx_c;
  assign wb_req_c  = wb_cyc_i && wb_stb_i;
  assign reg_idx_c = wb_adr_i[7:3];

  // MMIO configuration & launch registers
  logic [18:0] cfg_addr_q;
  logic [63:0] linmem_base_q;
  logic [63:0] linmem_lim_q;
  logic [7:0]  mode_key_q;
  logic [1:0]  ckpt_id_q;
  logic [63:0] parse_lo_q;
  logic [63:0] parse_hi_q;
  logic [63:0] lane_f0_q [0:3];
  logic [63:0] lane_f1_q [0:3];

  // One-cycle command pulses
  logic        xcmd_valid_q;
  logic [2:0]  xcmd_op_q;
  logic        ctrl_cfg_valid_q;
  logic [63:0] cfg_data_q;
  logic        lut_ctrl_we_q;
  logic        lut_we_q;
  logic        emit_tpl_we_q;
  logic        linmem_cfg_we_q;
  logic        linmem_cfg_en_q;
  logic        emit_flush_q;
  logic        ckpt_save_q;
  logic        rollback_valid_q;
  logic        arch_commit_q;

  logic        parse_req_valid_q;
  logic [4:0]  parse_valid_bytes_q;

  // 2-cycle Emitter Stage 0 -> Stage 1 launch FSM
  logic [1:0]  emit_stage_q;
  logic [3:0]  emit_valid_mask_q;
  logic [31:0] emit_tpl_ids_q;
  logic [15:0] emit_pc_base_q;

  // Quiesce CBC inv_ack (1-cycle deterministic completion for I11)
  logic        cbc_inv_ack_q;

  // Latched observability & result registers
  logic        xcmd_ok_lat_q;
  logic        xcmd_rej_lat_q;
  logic [7:0]  xcmd_fault_lat_q;

  logic        parse_accept_lat_q;
  logic        parse_reject_lat_q;
  logic        parse_used_cam_lat_q;
  logic [4:0]  parse_len_lat_q;
  logic [5:0]  parse_tpl_lat_q;
  logic [7:0]  parse_fault_lat_q;
  logic [63:0] parse_f0_lat_q;
  logic [63:0] parse_f1_lat_q;

  logic [63:0] emit_res0_lat_q;
  logic [63:0] emit_tval_lat_q;
  logic [7:0]  emit_trap_code_lat_q;

  // Wishbone response registers
  logic        wb_ack_q;
  logic [63:0] wb_dat_q;

  // ------------------------------------------------------- Submodule Wires
  logic        ctrl_cfg_clear_all_w;
  logic        ctrl_parse_cam_we_w;
  logic [4:0]  ctrl_parse_cam_idx_w;
  logic [2:0]  ctrl_parse_cam_subword_w;
  logic [63:0] ctrl_parse_cam_wdata_w;
  logic        ctrl_parse_prog_we_w;
  logic [5:0]  ctrl_parse_prog_idx_w;
  logic [63:0] ctrl_parse_prog_wdata_w;

  logic [2:0]  ctrl_pack_state_w;
  logic [2:0]  ctrl_staged_state_w;
  logic        ctrl_active_valid_w;
  logic [31:0] ctrl_active_hash_w;
  logic [7:0]  ctrl_decode_epoch_w;
  logic        ctrl_entered_w;
  logic        ctrl_cbc_inv_all_w;
  logic [31:0] ctrl_activate_ctr_w;
  logic        ctrl_ztso_en_w;
  logic        ctrl_stack_rat_en_w;
  logic        ctrl_linmem_guard_en_w;
  logic        ctrl_v2_emit_w;
  logic        ctrl_xcmd_ok_w;
  logic        ctrl_xcmd_rej_w;
  logic [7:0]  ctrl_xcmd_fault_w;

  logic        parse_accept_w;
  logic        parse_reject_w;
  logic        parse_busy_w;
  logic        parse_used_cam_w;
  logic [4:0]  parse_insn_len_w;
  logic [5:0]  parse_tpl_id_w;
  logic [63:0] parse_f0_w;
  logic [63:0] parse_f1_w;
  logic [7:0]  parse_fault_code_w;
  logic [31:0] parse_cam_hit_ctr_w;
  logic [31:0] parse_vm_accept_ctr_w;

  logic                     emit_in_ready_w;
  logic [EMIT_W-1:0]        emit_valid_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [EMIT_W*3-1:0]      emit_class_w;
  logic [EMIT_W*6-1:0]      emit_rd_w;
  logic [EMIT_W*6-1:0]      emit_rs1_w;
  logic [EMIT_W*6-1:0]      emit_rs2_w;
  logic [EMIT_W*64-1:0]     emit_imm_w;
  logic [EMIT_W*6-1:0]      emit_op_w;
  logic [EMIT_W-1:0]        emit_use_imm_w;
  logic [EMIT_W-1:0]        emit_is_linmem_w;
  logic [EMIT_W-1:0]        emit_bounds_ok_w;
  logic [EMIT_W-1:0]        emit_macro_first_w;
  logic [EMIT_W-1:0]        emit_macro_last_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                     emit_macro_inflight_w;
  logic                     emit_trap_valid_w;
  logic [7:0]               emit_trap_code_w;
  logic [63:0]              emit_trap_tval_w;
  logic [SP_W-1:0]          emit_sp_depth_w;
  logic [31:0]              emit_guest_op_ctr_w;
  logic [31:0]              emit_uop_ctr_w;
  logic [31:0]              emit_fold_ctr_w;
  logic [31:0]              emit_oob_trap_ctr_w;
  logic [31:0]              emit_rollback_ctr_w;

  // Pack emitter bundle inputs (4 lanes)
  logic [EMIT_W-1:0]            emit_in_valid_c;
  logic [EMIT_W*TPL_IDX_W-1:0]  emit_in_tpl_c;
  logic [EMIT_W*64-1:0]         emit_in_pc_c;
  logic [EMIT_W*5-1:0]          emit_in_len_c;
  logic [EMIT_W*64-1:0]         emit_in_f0_c;
  logic [EMIT_W*64-1:0]         emit_in_f1_c;

  always_comb begin : comb_emit_bundle
    emit_in_valid_c = (emit_stage_q == 2'd1) ? emit_valid_mask_q : {EMIT_W{1'b0}};
    emit_in_tpl_c   = '0;
    emit_in_pc_c    = '0;
    emit_in_len_c   = '0;
    emit_in_f0_c    = '0;
    emit_in_f1_c    = '0;
    for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
      emit_in_tpl_c[k*TPL_IDX_W +: TPL_IDX_W] = emit_tpl_ids_q[k*8 +: TPL_IDX_W];
      emit_in_pc_c[k*64 +: 64]                = {48'd0, emit_pc_base_q + 16'(k * 4)};
      emit_in_len_c[k*5 +: 5]                 = 5'd1;
      emit_in_f0_c[k*64 +: 64]                = lane_f0_q[k];
      emit_in_f1_c[k*64 +: 64]                = lane_f1_q[k];
    end
  end

  // ----------------------------------------- 1. Canonical mosaic_chimera_ctrl
  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_chimera_ctrl #(
      .CAM_ENTRIES  (CAM_ENTRIES),
      .PROG_ENTRIES (PROG_ENTRIES),
      .MICRO_DEPTH  (TPL_DEPTH),
      .MAX_STEPS    (128)
  ) u_ctrl (
      .clk_i                    (clk_i),
      .rst_n_i                  (rst_n_c),
      .hw_caps_i                (HW_CAPS_V2),
      .macro_inflight_i         (emit_macro_inflight_w),
      .cbc_inv_ack_i            (cbc_inv_ack_q),
      .cfg_valid_i              (ctrl_cfg_valid_q),
      .cfg_ready_o              (),
      .cfg_op_i                 (cfg_addr_q[14:13]),
      .cfg_idx_i                (cfg_addr_q[9:0]),
      .cfg_subword_i            (cfg_addr_q[12:10]),
      .cfg_data_i               (cfg_data_q),
      .cfg_reject_o             (),
      .xcmd_valid_i             (xcmd_valid_q),
      .xcmd_ready_o             (),
      .xcmd_op_i                (xcmd_op_q),
      .xcmd_arg_i               (64'd0),
      .xcmd_ok_o                (ctrl_xcmd_ok_w),
      .xcmd_reject_o            (ctrl_xcmd_rej_w),
      .xcmd_fault_code_o        (ctrl_xcmd_fault_w),
      .cfg_clear_all_o          (ctrl_cfg_clear_all_w),
      .parse_cam_we_o           (ctrl_parse_cam_we_w),
      .parse_cam_idx_o          (ctrl_parse_cam_idx_w),
      .parse_cam_subword_o      (ctrl_parse_cam_subword_w),
      .parse_cam_wdata_o        (ctrl_parse_cam_wdata_w),
      .parse_prog_we_o          (ctrl_parse_prog_we_w),
      .parse_prog_idx_o         (ctrl_parse_prog_idx_w),
      .parse_prog_wdata_o       (ctrl_parse_prog_wdata_w),
      .micro_prog_we_o          (),
      .micro_prog_idx_o         (),
      .micro_prog_wdata_o       (),
      .micro_tpl_we_o           (),
      .micro_tpl_idx_o          (),
      .micro_tpl_wdata_o        (),
      .pack_state_o             (ctrl_pack_state_w),
      .staged_state_o           (ctrl_staged_state_w),
      .active_valid_o           (ctrl_active_valid_w),
      .active_pack_hash_o       (ctrl_active_hash_w),
      .decode_epoch_o           (ctrl_decode_epoch_w),
      .chimera_entered_o        (ctrl_entered_w),
      .freeze_admission_o       (),
      .cbc_inv_all_o            (ctrl_cbc_inv_all_w),
      .inv_acked_o              (),
      .o_activate_ctr_o         (ctrl_activate_ctr_w),
      .o_reject_ctr_o           (),
      .pack_req_ztso_o          (),
      .ztso_en_o                (ctrl_ztso_en_w),
      .active_stack_rat_en_o    (ctrl_stack_rat_en_w),
      .active_linmem_guard_en_o (ctrl_linmem_guard_en_w),
      .active_v2_emit_o         (ctrl_v2_emit_w),
      .active_pack_caps_o       (),
      .staged_req_caps_o        (),
      .staged_v2_flags_o        ()
  );

  // -------------------------------------- 2. Canonical mosaic_chimera_parsevm
  mosaic_chimera_parsevm #(
      .CAM_ENTRIES  (CAM_ENTRIES),
      .PROG_ENTRIES (PROG_ENTRIES),
      .MAX_STEPS    (128),
      .LUT_ENTRIES  (LUT_ENTRIES)
  ) u_parsevm (
      .clk_i                    (clk_i),
      .rst_n_i                  (rst_n_c),
      .req_valid_i              (parse_req_valid_q),
      .req_ready_o              (),
      .abort_i                  (1'b0),
      .bytes_i                  ({parse_hi_q, parse_lo_q}),
      .valid_bytes_i            (parse_valid_bytes_q),
      .mode_key_i               (mode_key_q),
      .decode_epoch_i           (ctrl_decode_epoch_w),
      .cfg_clear_all_i          (ctrl_cfg_clear_all_w),
      .cfg_cam_we_i             (ctrl_parse_cam_we_w),
      .cfg_cam_idx_i            (ctrl_parse_cam_idx_w),
      .cfg_cam_subword_i        (ctrl_parse_cam_subword_w),
      .cfg_cam_wdata_i          (ctrl_parse_cam_wdata_w),
      .cfg_prog_we_i            (ctrl_parse_prog_we_w),
      .cfg_prog_idx_i           (ctrl_parse_prog_idx_w),
      .cfg_prog_wdata_i         (ctrl_parse_prog_wdata_w),
      .cfg_lut_ctrl_we_i        (lut_ctrl_we_q),
      .cfg_lut_ctrl_wdata_i     (cfg_data_q),
      .cfg_lut_we_i             (lut_we_q),
      .cfg_lut_idx_i            (cfg_addr_q[7:0]),
      .cfg_lut_subword_i        (cfg_addr_q[11:10]),
      .cfg_lut_wdata_i          (cfg_data_q),
      .accept_o                 (parse_accept_w),
      .reject_o                 (parse_reject_w),
      .busy_o                   (parse_busy_w),
      .used_cam_o               (parse_used_cam_w),
      .insn_len_o               (parse_insn_len_w),
      .template_id_o            (parse_tpl_id_w),
      .field0_o                 (parse_f0_w),
      .field1_o                 (parse_f1_w),
      .field2_o                 (),
      .field3_o                 (),
      .fault_code_o             (parse_fault_code_w),
      .step_cnt_o               (),
      .vm_running_o             (),
      .vm_accepted_this_cycle_o (),
      .o_cam_hit_ctr_o          (parse_cam_hit_ctr_w),
      .o_vm_accept_ctr_o        (parse_vm_accept_ctr_w),
      .o_reject_ctr_o           ()
  );

  // -------------------------------------- 3. Canonical mosaic_chimera_emitter
  mosaic_chimera_emitter #(
      .EMIT_W      (EMIT_W),
      .TPL_DEPTH   (TPL_DEPTH),
      .STACK_DEPTH (STACK_DEPTH),
      .LOCAL_DEPTH (LOCAL_DEPTH),
      .CKPT_N      (CKPT_N)
  ) u_emitter (
      .clk_i              (clk_i),
      .rst_n_i            (rst_n_c),
      .mode_key_i         (mode_key_q),
      .active_valid_i     (ctrl_active_valid_w),
      .chimera_entered_i  (ctrl_entered_w),
      .ztso_en_i          (ctrl_ztso_en_w),
      .stack_rat_en_i     (ctrl_stack_rat_en_w),
      .linmem_guard_en_i  (ctrl_linmem_guard_en_w),
      .flush_i            (emit_flush_q),
      .out_ready_i        (1'b1),
      .cfg_clear_all_i    (ctrl_cfg_clear_all_w),
      .cfg_tpl_we_i       (emit_tpl_we_q),
      .cfg_tpl_idx_i      (cfg_addr_q[TPL_IDX_W-1:0]),
      .cfg_tpl_wdata_i    (cfg_data_q),
      .linmem_cfg_we_i    (linmem_cfg_we_q),
      .linmem_cfg_en_i    (linmem_cfg_en_q),
      .linmem_base_i      (linmem_base_q),
      .linmem_limit_i     (linmem_lim_q),
      .ckpt_save_i        (ckpt_save_q),
      .ckpt_save_id_i     (ckpt_id_q[CKPT_W-1:0]),
      .arch_commit_i      (arch_commit_q),
      .rollback_valid_i   (rollback_valid_q),
      .rollback_to_arch_i (1'b1),
      .rollback_ckpt_id_i (ckpt_id_q[CKPT_W-1:0]),
      .in_valid_i         (emit_in_valid_c),
      .in_ready_o         (emit_in_ready_w),
      .in_tpl_id_i        (emit_in_tpl_c),
      .in_pc_i            (emit_in_pc_c),
      .in_len_i           (emit_in_len_c),
      .in_field0_i        (emit_in_f0_c),
      .in_field1_i        (emit_in_f1_c),
      .emit_valid_o       (emit_valid_w),
      .emit_class_o       (emit_class_w),
      .emit_domain_o      (),
      .emit_rd_o          (emit_rd_w),
      .emit_rs1_o         (emit_rs1_w),
      .emit_rs2_o         (emit_rs2_w),
      .emit_rs3_o         (),
      .emit_imm_o         (emit_imm_w),
      .emit_pc_o          (),
      .emit_op_o          (emit_op_w),
      .emit_mem_size_o    (),
      .emit_use_imm_o     (emit_use_imm_w),
      .emit_is_amo_o      (),
      .emit_amo_aq_o      (),
      .emit_amo_rl_o      (),
      .emit_ztso_o        (),
      .emit_is_mmio_o     (),
      .emit_is_linmem_o   (emit_is_linmem_w),
      .emit_bounds_ok_o   (emit_bounds_ok_w),
      .emit_is_ext_alu_o  (),
      .emit_wr_aux6_o     (),
      .emit_rd_aux6_o     (),
      .emit_op_flag0_o    (),
      .emit_op_flag1_o    (),
      .emit_aux_ctrl_o    (),
      .emit_macro_first_o (emit_macro_first_w),
      .emit_macro_last_o  (emit_macro_last_w),
      .emit_store_auth_o  (),
      .native_bypass_o    (),
      .macro_inflight_o   (emit_macro_inflight_w),
      .macro_open_o       (),
      .trap_valid_o       (emit_trap_valid_w),
      .trap_code_o        (emit_trap_code_w),
      .trap_pc_o          (),
      .trap_tval_o        (emit_trap_tval_w),
      .sp_depth_o         (emit_sp_depth_w),
      .arch_sp_depth_o    (),
      .tos_reg_o          (),
      .ckpt_valid_o       (),
      .linmem_base_o      (),
      .linmem_limit_o     (),
      .linmem_en_o        (),
      .o_guest_op_ctr_o   (emit_guest_op_ctr_w),
      .o_emit_uop_ctr_o   (emit_uop_ctr_w),
      .o_fold_ctr_o       (emit_fold_ctr_w),
      .o_oob_trap_ctr_o   (emit_oob_trap_ctr_w),
      .o_rollback_ctr_o   (emit_rollback_ctr_w),
      .f_s1_valid_o       (),
      .f_s1_tpl_ok_o      (),
      .f_s1_advance_o     (),
      .f_s1_tpl_rdata_o   (),
      .f_s1_f0_o          (),
      .f_s1_f1_o          (),
      .f_stack_rat_o      (),
      .f_stack_dom_o      (),
      .f_arch_rat_o       (),
      .f_arch_dom_o       (),
      .f_ckpt_sp_o        (),
      .f_ckpt_rat_o       (),
      .f_ckpt_dom_o       ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ------------------------------------------------ MMIO & Pipeline Control
  logic [63:0] status_word_c;
  logic [63:0] parse_word_c;

  assign status_word_c = {
      2'd0, parse_tpl_lat_q,
      parse_fault_lat_q,
      emit_trap_code_lat_q,
      xcmd_fault_lat_q,
      ctrl_decode_epoch_w,
      3'd0,
      {{(5-SP_W){1'b0}}, emit_sp_depth_w},
      xcmd_rej_lat_q,
      xcmd_ok_lat_q,
      parse_busy_w,
      (emit_stage_q != 2'd0),
      ctrl_ztso_en_w,
      ctrl_v2_emit_w,
      ctrl_linmem_guard_en_w,
      ctrl_stack_rat_en_w,
      ctrl_entered_w,
      ctrl_active_valid_w,
      ctrl_staged_state_w,
      ctrl_pack_state_w
  };

  assign parse_word_c = {
      parse_busy_w,
      parse_accept_lat_q,
      parse_reject_lat_q,
      parse_used_cam_lat_q,
      4'd0,
      parse_fault_lat_q,
      3'd0,
      parse_len_lat_q,
      2'd0,
      parse_tpl_lat_q,
      32'd0
  };

  always_ff @(posedge clk_i) begin : ff_wasm_mmio
    if (rst_i) begin
      cfg_addr_q           <= 19'd0;
      linmem_base_q        <= 64'd0;
      linmem_lim_q         <= 64'd0;
      mode_key_q           <= 8'd0;
      ckpt_id_q            <= 2'd0;
      parse_lo_q           <= 64'd0;
      parse_hi_q           <= 64'd0;
      for (int unsigned k = 0; k < 4; k = k + 1) begin
        lane_f0_q[k] <= 64'd0;
        lane_f1_q[k] <= 64'd0;
      end
      xcmd_valid_q         <= 1'b0;
      xcmd_op_q            <= 3'd0;
      ctrl_cfg_valid_q     <= 1'b0;
      cfg_data_q           <= 64'd0;
      lut_ctrl_we_q        <= 1'b0;
      lut_we_q             <= 1'b0;
      emit_tpl_we_q        <= 1'b0;
      linmem_cfg_we_q      <= 1'b0;
      linmem_cfg_en_q      <= 1'b0;
      emit_flush_q         <= 1'b0;
      ckpt_save_q          <= 1'b0;
      rollback_valid_q     <= 1'b0;
      arch_commit_q        <= 1'b0;
      parse_req_valid_q    <= 1'b0;
      parse_valid_bytes_q  <= 5'd0;
      emit_stage_q         <= 2'd0;
      emit_valid_mask_q    <= 4'd0;
      emit_tpl_ids_q       <= 32'd0;
      emit_pc_base_q       <= 16'd0;
      cbc_inv_ack_q        <= 1'b0;
      xcmd_ok_lat_q        <= 1'b0;
      xcmd_rej_lat_q       <= 1'b0;
      xcmd_fault_lat_q     <= 8'd0;
      parse_accept_lat_q   <= 1'b0;
      parse_reject_lat_q   <= 1'b0;
      parse_used_cam_lat_q <= 1'b0;
      parse_len_lat_q      <= 5'd0;
      parse_tpl_lat_q      <= 6'd0;
      parse_fault_lat_q    <= 8'd0;
      parse_f0_lat_q       <= 64'd0;
      parse_f1_lat_q       <= 64'd0;
      emit_res0_lat_q      <= 64'd0;
      emit_tval_lat_q      <= 64'd0;
      emit_trap_code_lat_q <= 8'd0;
      wb_ack_q             <= 1'b0;
      wb_dat_q             <= 64'd0;
    end else begin
      // Clear 1-cycle launch pulses
      xcmd_valid_q      <= 1'b0;
      ctrl_cfg_valid_q  <= 1'b0;
      lut_ctrl_we_q     <= 1'b0;
      lut_we_q          <= 1'b0;
      emit_tpl_we_q     <= 1'b0;
      linmem_cfg_we_q   <= 1'b0;
      emit_flush_q      <= 1'b0;
      ckpt_save_q       <= 1'b0;
      rollback_valid_q  <= 1'b0;
      arch_commit_q     <= 1'b0;
      parse_req_valid_q <= 1'b0;

      // 1-cycle deterministic CBC inv ack for u_ctrl quiesce barrier
      cbc_inv_ack_q <= ctrl_cbc_inv_all_w;

      // Latch u_ctrl xcmd responses
      if (ctrl_xcmd_ok_w || ctrl_xcmd_rej_w) begin
        xcmd_ok_lat_q    <= ctrl_xcmd_ok_w;
        xcmd_rej_lat_q   <= ctrl_xcmd_rej_w;
        xcmd_fault_lat_q <= ctrl_xcmd_fault_w;
      end

      // Latch u_parsevm completion (both 1-cycle LUT & multi-cycle LEB128 ParseVM)
      if (parse_accept_w || parse_reject_w) begin
        parse_accept_lat_q   <= parse_accept_w;
        parse_reject_lat_q   <= parse_reject_w;
        parse_used_cam_lat_q <= parse_used_cam_w;
        parse_len_lat_q      <= parse_insn_len_w;
        parse_tpl_lat_q      <= parse_tpl_id_w;
        parse_fault_lat_q    <= parse_fault_code_w;
        parse_f0_lat_q       <= parse_f0_w;
        parse_f1_lat_q       <= parse_f1_w;
      end

      // Advance Emitter Stage-0 -> Stage-1 capture FSM
      if (emit_stage_q == 2'd1) begin
        if (emit_in_ready_w) begin
          emit_stage_q <= 2'd2;
        end else begin
          emit_stage_q <= 2'd0;
        end
      end else if (emit_stage_q == 2'd2) begin
        emit_stage_q         <= 2'd0;
        emit_trap_code_lat_q <= emit_trap_valid_w ? emit_trap_code_w : 8'd0;
        emit_res0_lat_q      <= {
            emit_imm_w[15:0],
            emit_macro_last_w[0],
            emit_macro_first_w[0],
            emit_use_imm_w[0],
            emit_is_linmem_w[0],
            emit_bounds_ok_w[0],
            emit_class_w[2:0],
            emit_op_w[5:0],
            emit_rs2_w[5:0],
            emit_rs1_w[5:0],
            emit_rd_w[5:0],
            emit_trap_valid_w ? emit_trap_code_w : 8'd0,
            emit_trap_valid_w,
            3'd0,
            emit_valid_w[3:0]
        };
        emit_tval_lat_q <= emit_trap_valid_w ? emit_trap_tval_w : emit_imm_w[63:0];
      end

      // Wishbone B4 MMIO read/write decode
      wb_ack_q <= wb_req_c;
      if (wb_req_c) begin
        if (wb_we_i) begin
          wb_dat_q <= 64'd0;
          case (reg_idx_c)
            5'd0: begin // +0x00 WASM_CTRL_CMD
              xcmd_valid_q <= 1'b1;
              xcmd_op_q    <= wb_dat_i[2:0];
            end
            5'd2: begin // +0x10 WASM_CFG_ADDR
              cfg_addr_q <= wb_dat_i[18:0];
            end
            5'd3: begin // +0x18 WASM_CFG_DATA
              cfg_data_q <= wb_dat_i;
              if (cfg_addr_q[18]) begin
                emit_tpl_we_q <= 1'b1;
              end else if (cfg_addr_q[17]) begin
                lut_we_q <= 1'b1;
              end else if (cfg_addr_q[16]) begin
                lut_ctrl_we_q <= 1'b1;
              end else begin
                ctrl_cfg_valid_q <= 1'b1;
              end
            end
            5'd4: begin // +0x20 WASM_LINMEM_BASE
              linmem_base_q <= wb_dat_i;
            end
            5'd5: begin // +0x28 WASM_LINMEM_LIM
              linmem_lim_q    <= wb_dat_i;
              linmem_cfg_en_q <= (wb_dat_i != 64'd0);
              linmem_cfg_we_q <= 1'b1;
            end
            5'd6: begin // +0x30 WASM_MODE_KEY
              mode_key_q       <= wb_dat_i[7:0];
              emit_flush_q     <= wb_dat_i[8];
              ckpt_save_q      <= wb_dat_i[9];
              rollback_valid_q <= wb_dat_i[10];
              arch_commit_q    <= wb_dat_i[11];
              ckpt_id_q        <= wb_dat_i[13:12];
            end
            5'd7:  parse_lo_q <= wb_dat_i; // +0x38
            5'd8:  parse_hi_q <= wb_dat_i; // +0x40
            5'd9: begin // +0x48 WASM_PARSE_GO
              parse_req_valid_q   <= 1'b1;
              parse_valid_bytes_q <= wb_dat_i[4:0];
              parse_accept_lat_q  <= 1'b0;
              parse_reject_lat_q  <= 1'b0;
            end
            5'd12: lane_f0_q[0] <= wb_dat_i; // +0x60
            5'd13: lane_f0_q[1] <= wb_dat_i; // +0x68
            5'd14: lane_f0_q[2] <= wb_dat_i; // +0x70
            5'd15: lane_f0_q[3] <= wb_dat_i; // +0x78
            5'd16: lane_f1_q[0] <= wb_dat_i; // +0x80
            5'd17: lane_f1_q[1] <= wb_dat_i; // +0x88
            5'd18: lane_f1_q[2] <= wb_dat_i; // +0x90
            5'd19: lane_f1_q[3] <= wb_dat_i; // +0x98
            5'd20: begin // +0xA0 WASM_EMIT_GO
              emit_stage_q   <= 2'd1;
              emit_pc_base_q <= wb_dat_i[63:48];
              if (wb_dat_i[4]) begin
                emit_valid_mask_q <= 4'b0001;
                emit_tpl_ids_q    <= {24'd0, 2'd0, parse_tpl_lat_q};
                lane_f0_q[0]      <= parse_f0_lat_q;
                lane_f1_q[0]      <= parse_f1_lat_q;
              end else begin
                emit_valid_mask_q <= wb_dat_i[3:0];
                emit_tpl_ids_q    <= wb_dat_i[39:8];
              end
            end
            default: ;
          endcase
        end else begin
          case (reg_idx_c)
            5'd0:    wb_dat_q <= {32'd0, ctrl_active_hash_w};
            5'd1:    wb_dat_q <= status_word_c;
            5'd2:    wb_dat_q <= {45'd0, cfg_addr_q};
            5'd4:    wb_dat_q <= linmem_base_q;
            5'd5:    wb_dat_q <= linmem_lim_q;
            5'd6:    wb_dat_q <= {50'd0, ckpt_id_q, 4'd0, mode_key_q};
            5'd7:    wb_dat_q <= parse_lo_q;
            5'd8:    wb_dat_q <= parse_hi_q;
            5'd9:    wb_dat_q <= parse_word_c;
            5'd10:   wb_dat_q <= parse_f0_lat_q;
            5'd11:   wb_dat_q <= parse_f1_lat_q;
            5'd12:   wb_dat_q <= lane_f0_q[0];
            5'd13:   wb_dat_q <= lane_f0_q[1];
            5'd14:   wb_dat_q <= lane_f0_q[2];
            5'd15:   wb_dat_q <= lane_f0_q[3];
            5'd16:   wb_dat_q <= lane_f1_q[0];
            5'd17:   wb_dat_q <= lane_f1_q[1];
            5'd18:   wb_dat_q <= lane_f1_q[2];
            5'd19:   wb_dat_q <= lane_f1_q[3];
            5'd21:   wb_dat_q <= emit_res0_lat_q;
            5'd22:   wb_dat_q <= emit_tval_lat_q;
            5'd23:   wb_dat_q <= {emit_uop_ctr_w, emit_guest_op_ctr_w};
            5'd24:   wb_dat_q <= {emit_oob_trap_ctr_w, emit_fold_ctr_w};
            5'd25:   wb_dat_q <= {parse_vm_accept_ctr_w, parse_cam_hit_ctr_w};
            5'd26:   wb_dat_q <= {emit_rollback_ctr_w, ctrl_activate_ctr_w};
            default: wb_dat_q <= 64'd0;
          endcase
        end
      end
    end
  end

  assign wb_stall_o        = 1'b0;
  assign wb_ack_o          = wb_ack_q;
  assign wb_err_o          = 1'b0;
  assign wb_dat_o          = wb_dat_q;
  assign wasm_active_o     = ctrl_active_valid_w && ctrl_entered_w;
  assign wasm_ztso_req_o   = ctrl_ztso_en_w;
  assign wasm_fold_ctr_o   = emit_fold_ctr_w;
  assign wasm_oob_trap_ctr_o = emit_oob_trap_ctr_w;

endmodule : tang138k_wasm_mmio

`default_nettype wire
`endif // TANG138K_WASM_MMIO_SV_
