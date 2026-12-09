// ============================================================================
// w4_chimera_mpu_variant_tilelink.sv -- Standalone High-Fmax 130nm Formal
// Product Variant Macro for MosaicRV W4-Chimera-MPU (64-bit TileLink
// TL-UH / TL-C A/B/C/D/E Coherent Edition).
//
// Integrates 4 canonical MosaicRV production RTL subsystems with live TL-C
// coherence probe closing straight through `mosaic_ztso_snoop`:
//   1. `w4_chimera_mpu_tilelink_bridge`  (64-bit TileLink 1.8.1 A/B/C/D/E;
//                                         B-Probe -> Ztso Snoop -> C-ProbeAck)
//   2. `w4_ztso_snoop_banked`            (14-FO4 4-bank 16-entry Ztso engine)
//   3. `mosaic_chimera_ctrl`             (Chimera v2 pack lifecycle & Ztso ctrl)
//   4. `mosaic_interrupt`                (M/S/VS CLINT/PLIC/IMSIC IRQ + WFI)
//
// Pure 4-Edge Perimeter Pinout:
//   * EAST  Edge: TileLink Master Memory Channels A/D/E (`tl_a_*`, `tl_d_*`,
//                 `tl_e_*`, 242 pins)
//   * NORTH Edge: TileLink Coherent Probe Channels B/C (`tl_b_*`, `tl_c_*`) +
//                 Dynamic Ztso & Chimera Status (`ztso_*`, `chimera_*`, 302 pins)
//   * WEST  Edge: Native Core Command/Response Port (`core_cmd_*`, `core_rsp_*`)
//   * SOUTH Edge: Clock/Reset Synchronizer, CLINT/PLIC/IMSIC IRQ (`irq_*`,
//                 `wfi_*`), Product Identity (`product_*`)
//
// Strictly R01-compliant, zero $mod/$div operators, Verilator -Wall &
// slang-tidy clean.
// ============================================================================

`ifndef W4_CHIMERA_MPU_VARIANT_TILELINK_SV_
`define W4_CHIMERA_MPU_VARIANT_TILELINK_SV_

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "w4_chimera_mpu_pkg.sv"

module w4_chimera_mpu_variant_tilelink #(
    parameter logic [1:0]                   SKU_ID          = w4_chimera_mpu_pkg::SKU_STANDARD,
    parameter logic [2:0]                   NODE_ID         = w4_chimera_mpu_pkg::NODE_SKY130HD,
    parameter int unsigned                  RST_SYNC_STAGES = 2,
    parameter int unsigned                  TL_SRC_W        = w4_chimera_mpu_pkg::W4_TL_SRC_W,
    parameter int unsigned                  TL_SINK_W       = w4_chimera_mpu_pkg::W4_TL_SINK_W,
    parameter int unsigned                  TL_SIZE_W       = w4_chimera_mpu_pkg::W4_TL_SIZE_W,
    parameter bit                           TL_C_COHERENT   = 1'b1,
    parameter int unsigned                  LQ_DEPTH        = 16,
    parameter int unsigned                  ROB_W           = 6,
    localparam int unsigned                 XLEN            = 64,
    localparam int unsigned                 STRB_W          = XLEN / 8,
    localparam int unsigned                 REQ_ID_W        = 2,
    localparam int unsigned                 EPOCH_W         = 7,
    localparam int unsigned                 LQ_IDX_W        = (LQ_DEPTH <= 1) ? 1 : $clog2(LQ_DEPTH)
) (
    // --------------------------------------------------- SOUTH: Clock & Reset
    input  logic                    clk_i,
    input  logic                    rst_ni,
    output logic                    rst_sync_o,

    // ------------------------------- EAST: TileLink Master Channels A / D / E
    output logic                    tl_a_valid_o,
    input  logic                    tl_a_ready_i,
    output logic [2:0]              tl_a_opcode_o,
    output logic [2:0]              tl_a_param_o,
    output logic [TL_SIZE_W-1:0]    tl_a_size_o,
    output logic [TL_SRC_W-1:0]     tl_a_source_o,
    output logic [XLEN-1:0]         tl_a_address_o,
    output logic [STRB_W-1:0]       tl_a_mask_o,
    output logic [XLEN-1:0]         tl_a_data_o,
    output logic                    tl_a_corrupt_o,

    input  logic                    tl_d_valid_i,
    output logic                    tl_d_ready_o,
    input  logic [2:0]              tl_d_opcode_i,
    input  logic [1:0]              tl_d_param_i,
    input  logic [TL_SIZE_W-1:0]    tl_d_size_i,
    input  logic [TL_SRC_W-1:0]     tl_d_source_i,
    input  logic [TL_SINK_W-1:0]    tl_d_sink_i,
    input  logic                    tl_d_denied_i,
    input  logic [XLEN-1:0]         tl_d_data_i,
    input  logic                    tl_d_corrupt_i,

    output logic                    tl_e_valid_o,
    input  logic                    tl_e_ready_i,
    output logic [TL_SINK_W-1:0]    tl_e_sink_o,

    // ------------------- NORTH: TileLink Coherent Probe B / C + Ztso + Chimera
    input  logic                    tl_b_valid_i,
    output logic                    tl_b_ready_o,
    input  logic [2:0]              tl_b_opcode_i,
    input  logic [1:0]              tl_b_param_i,
    input  logic [TL_SIZE_W-1:0]    tl_b_size_i,
    input  logic [TL_SRC_W-1:0]     tl_b_source_i,
    input  logic [XLEN-1:0]         tl_b_address_i,
    input  logic [STRB_W-1:0]       tl_b_mask_i,
    input  logic                    tl_b_corrupt_i,

    output logic                    tl_c_valid_o,
    input  logic                    tl_c_ready_i,
    output logic [2:0]              tl_c_opcode_o,
    output logic [2:0]              tl_c_param_o,
    output logic [TL_SIZE_W-1:0]    tl_c_size_o,
    output logic [TL_SRC_W-1:0]     tl_c_source_o,
    output logic [XLEN-1:0]         tl_c_address_o,
    output logic [XLEN-1:0]         tl_c_data_o,
    output logic                    tl_c_corrupt_o,

    input  logic                    ztso_force_en_i,
    output logic                    ztso_en_o,
    output logic                    ztso_replay_valid_o,
    output logic [ROB_W-1:0]        ztso_replay_rob_o,
    output logic [LQ_IDX_W-1:0]     ztso_replay_lq_idx_o,
    output logic                    ztso_snoop_busy_o,
    output logic [31:0]             ztso_replay_ctr_o,

    output logic                    chimera_active_o,
    output logic [2:0]              chimera_pack_state_o,
    output logic [7:0]              chimera_epoch_o,
    output logic                    chimera_v2_emit_o,
    output logic                    chimera_stack_rat_en_o,
    output logic                    chimera_linmem_guard_en_o,
    output logic                    chimera_freeze_o,
    output logic                    chimera_cbc_inv_o,
    output logic [7:0]              chimera_fault_code_o,

    // ----------------------------- SOUTH: CLINT / PLIC / IMSIC IRQ & WFI
    input  logic                    irq_msip_i,
    input  logic                    irq_mtip_i,
    input  logic                    irq_meip_i,
    input  logic                    irq_seip_i,
    input  logic                    wfi_valid_i,
    input  logic                    core_can_trap_i,
    output logic                    irq_valid_o,
    output logic [XLEN-1:0]         irq_cause_o,
    output logic [2:0]              irq_pending_o,
    output logic                    wfi_halt_o,

    // --------------------------------- WEST: Native Core Command & Response
    input  logic                    core_cmd_valid_i,
    output logic                    core_cmd_ready_o,
    input  logic [2:0]              core_cmd_target_i,
    input  logic                    core_cmd_we_i,
    input  logic [4:0]              core_cmd_op_i,
    input  logic [2:0]              core_cmd_size_i,
    input  logic [STRB_W-1:0]       core_cmd_wstrb_i,
    input  logic [XLEN-1:0]         core_cmd_addr_i,
    input  logic [XLEN-1:0]         core_cmd_wdata_i,
    input  logic [11:0]             core_cmd_meta_i,
    output logic                    core_rsp_valid_o,
    input  logic                    core_rsp_ready_i,
    output logic                    core_rsp_fault_o,
    output logic [XLEN-1:0]         core_rsp_data_o,
    output logic [15:0]             core_rsp_meta_o,

    // ------------------------------------------- SOUTH: Product Identity
    output logic [31:0]             product_id_o,
    output logic [1:0]              product_sku_o,
    output logic [2:0]              product_node_o
);

  localparam logic [2:0] TGT_IMEM    = 3'd0;
  localparam logic [2:0] TGT_DMEM    = 3'd1;
  localparam logic [2:0] TGT_CHIMCFG = 3'd2;
  localparam logic [2:0] TGT_CHIMCMD = 3'd3;
  localparam logic [2:0] TGT_ZTSO    = 3'd4;
  localparam logic [2:0] TGT_IRQCSR  = 3'd5;

  assign product_id_o   = w4_chimera_mpu_pkg::W4_PRODUCT_ID;
  assign product_sku_o  = SKU_ID;
  assign product_node_o = NODE_ID;

  // ------------------------------------------------ Reset Synchronizer (2-FF)
  logic rst_sync_c;
  if (RST_SYNC_STAGES <= 1) begin : gen_rst_sync_1
    logic rst_pipe_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rst_1
      if (!rst_ni) rst_pipe_q <= 1'b1;
      else         rst_pipe_q <= 1'b0;
    end
    assign rst_sync_c = rst_pipe_q;
  end else begin : gen_rst_sync_n
    logic [RST_SYNC_STAGES-1:0] rst_pipe_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rst_n
      if (!rst_ni) rst_pipe_q <= {RST_SYNC_STAGES{1'b1}};
      else         rst_pipe_q <= {rst_pipe_q[RST_SYNC_STAGES-2:0], 1'b0};
    end
    assign rst_sync_c = rst_pipe_q[RST_SYNC_STAGES-1];
  end
  assign rst_sync_o = rst_sync_c;

  // ----------------------------------------- Registered Input Boundary Slice
  logic                cmd_valid_q;
  logic [2:0]          cmd_target_q;
  logic                cmd_we_q;
  logic [4:0]          cmd_op_q;
  logic [2:0]          cmd_size_q;
  logic [STRB_W-1:0]   cmd_wstrb_q;
  logic [XLEN-1:0]     cmd_addr_q;
  logic [XLEN-1:0]     cmd_wdata_q;
  logic [11:0]         cmd_meta_q;

  logic                wfi_valid_q;
  logic                core_can_trap_q;
  logic                ztso_force_en_q;
  logic                ztso_en_q;

  assign core_cmd_ready_o = !cmd_valid_q;
  assign ztso_en_o        = ztso_en_q;

  // Registered Control CSRs
  logic [63:0]      irq_mie_q;
  logic [63:0]      irq_mideleg_q;
  logic             irq_mstatus_mie_q;
  logic             irq_mstatus_sie_q;
  logic [1:0]       irq_priv_q;
  logic [ROB_W-1:0] rob_head_q;

  // Registered Response Output Slice
  logic                rsp_valid_q;
  logic                rsp_fault_q;
  logic [XLEN-1:0]     rsp_data_q;
  logic [15:0]         rsp_meta_q;
  logic                rsp_accept_c;
  assign rsp_accept_c = !rsp_valid_q;

  // ---------------------------------------- Canonical TileLink TL-C Bridge
  logic                  tl_imem_req_ready, tl_dmem_req_ready;
  logic                  tl_imem_rsp_valid, tl_dmem_rsp_valid;
  logic [XLEN-1:0]       tl_imem_rsp_rdata, tl_dmem_rsp_rdata;
  logic                  tl_imem_rsp_fault, tl_dmem_rsp_fault;
  logic [REQ_ID_W-1:0]   tl_imem_rsp_id;
  logic [EPOCH_W-1:0]    tl_imem_rsp_epoch;
  logic [2:0]            tl_imem_rsp_len;

  // B-Probe -> Banked Ztso Snoop -> C-ProbeAck coherence handshake
  // Both `tl_snoop_inv_valid` (bridge `pb_snoop_pulse_q`) and `ztso_snoop_busy_c`
  // (banked `en_q && (snoop_inv_valid_q || snoop_busy_q)`) are FF-sourced,
  // preserving full probe ordering with zero combinational path from snoop banks.
  logic                  tl_snoop_inv_valid;
  logic                  tl_snoop_inv_all;
  logic [XLEN-1:0]       tl_snoop_inv_pa;
  logic                  ztso_snoop_busy_c;
  logic                  tl_snoop_busy_c;
  assign tl_snoop_busy_c   = ztso_snoop_busy_c || (ztso_en_q && tl_snoop_inv_valid);
  assign ztso_snoop_busy_o = ztso_snoop_busy_c;

  w4_chimera_mpu_tilelink_bridge #(
      .ADDR_W        (XLEN),
      .DATA_W        (XLEN),
      .SRC_W         (TL_SRC_W),
      .SINK_W        (TL_SINK_W),
      .SIZE_W        (TL_SIZE_W),
      .REQ_ID_W      (REQ_ID_W),
      .EPOCH_W       (EPOCH_W),
      .TL_C_COHERENT (TL_C_COHERENT)
  ) u_tl_bridge (
      .clk_i             (clk_i),
      .rst_i             (rst_sync_c),
      .imem_req_valid_i  (cmd_valid_q && (cmd_target_q == TGT_IMEM)),
      .imem_req_ready_o  (tl_imem_req_ready),
      .imem_req_addr_i   (cmd_addr_q),
      .imem_req_size_i   (cmd_size_q),
      .imem_req_id_i     (cmd_meta_q[REQ_ID_W-1:0]),
      .imem_req_epoch_i  (cmd_meta_q[REQ_ID_W +: EPOCH_W]),
      .imem_rsp_valid_o  (tl_imem_rsp_valid),
      .imem_rsp_ready_i  (rsp_accept_c),
      .imem_rsp_rdata_o  (tl_imem_rsp_rdata),
      .imem_rsp_fault_o  (tl_imem_rsp_fault),
      .imem_rsp_id_o     (tl_imem_rsp_id),
      .imem_rsp_epoch_o  (tl_imem_rsp_epoch),
      .imem_rsp_len_o    (tl_imem_rsp_len),
      .dmem_req_valid_i  (cmd_valid_q && (cmd_target_q == TGT_DMEM)),
      .dmem_req_ready_o  (tl_dmem_req_ready),
      .dmem_req_we_i     (cmd_we_q),
      .dmem_req_dirty_wb_i (1'b0),
      .dmem_req_deny_dirty_wb_i (1'b0),
      .dmem_req_addr_i   (cmd_addr_q),
      .dmem_req_size_i   (cmd_size_q),
      .dmem_req_wstrb_i  (cmd_wstrb_q),
      .dmem_req_wdata_i  (cmd_wdata_q),
      .dmem_req_amo_i    (cmd_op_q[4]),
      .dmem_req_amo_op_i (cmd_op_q[3:0]),
      .dmem_req_aq_i     (cmd_meta_q[10]),
      .dmem_req_rl_i     (cmd_meta_q[11]),
      .dmem_rsp_valid_o  (tl_dmem_rsp_valid),
      .dmem_rsp_ready_i  (rsp_accept_c),
      .dmem_rsp_rdata_o  (tl_dmem_rsp_rdata),
      .dmem_rsp_fault_o  (tl_dmem_rsp_fault),
      .snoop_inv_valid_o (tl_snoop_inv_valid),
      .snoop_inv_all_o   (tl_snoop_inv_all),
      .snoop_inv_pa_o    (tl_snoop_inv_pa),
      .ztso_snoop_busy_i (tl_snoop_busy_c),
      .tl_a_valid_o      (tl_a_valid_o),
      .tl_a_ready_i      (tl_a_ready_i),
      .tl_a_opcode_o     (tl_a_opcode_o),
      .tl_a_param_o      (tl_a_param_o),
      .tl_a_size_o       (tl_a_size_o),
      .tl_a_source_o     (tl_a_source_o),
      .tl_a_address_o    (tl_a_address_o),
      .tl_a_mask_o       (tl_a_mask_o),
      .tl_a_data_o       (tl_a_data_o),
      .tl_a_corrupt_o    (tl_a_corrupt_o),
      .tl_a_dirty_wb_o   (),
      .tl_a_deny_dirty_wb_o (),
      .tl_b_valid_i      (tl_b_valid_i),
      .tl_b_ready_o      (tl_b_ready_o),
      .tl_b_opcode_i     (tl_b_opcode_i),
      .tl_b_param_i      (tl_b_param_i),
      .tl_b_size_i       (tl_b_size_i),
      .tl_b_source_i     (tl_b_source_i),
      .tl_b_address_i    (tl_b_address_i),
      .tl_b_mask_i       (tl_b_mask_i),
      .tl_b_corrupt_i    (tl_b_corrupt_i),
      .tl_c_valid_o      (tl_c_valid_o),
      .tl_c_ready_i      (tl_c_ready_i),
      .tl_c_opcode_o     (tl_c_opcode_o),
      .tl_c_param_o      (tl_c_param_o),
      .tl_c_size_o       (tl_c_size_o),
      .tl_c_source_o     (tl_c_source_o),
      .tl_c_address_o    (tl_c_address_o),
      .tl_c_data_o       (tl_c_data_o),
      .tl_c_corrupt_o    (tl_c_corrupt_o),
      .tl_d_valid_i      (tl_d_valid_i),
      .tl_d_ready_o      (tl_d_ready_o),
      .tl_d_opcode_i     (tl_d_opcode_i),
      .tl_d_param_i      (tl_d_param_i),
      .tl_d_size_i       (tl_d_size_i),
      .tl_d_source_i     (tl_d_source_i),
      .tl_d_sink_i       (tl_d_sink_i),
      .tl_d_denied_i     (tl_d_denied_i),
      .tl_d_data_i       (tl_d_data_i),
      .tl_d_corrupt_i    (tl_d_corrupt_i),
      .tl_e_valid_o      (tl_e_valid_o),
      .tl_e_ready_i      (tl_e_ready_i),
      .tl_e_sink_o       (tl_e_sink_o)
  );

  // ------------------------------------------------ Chimera v2 Pack Controller
  logic        chim_cfg_ready, chim_cfg_reject;
  logic        chim_xcmd_ready, chim_xcmd_ok, chim_xcmd_reject;
  logic [7:0]  chim_fault_code_c;
  logic        chim_cfg_clear_all;
  logic        chim_parse_cam_we;
  logic [4:0]  chim_parse_cam_idx;
  logic [2:0]  chim_parse_cam_sub;
  logic [63:0] chim_parse_cam_wdata;
  logic        chim_parse_prog_we;
  logic [5:0]  chim_parse_prog_idx;
  logic [63:0] chim_parse_prog_wdata;
  logic        chim_micro_prog_we;
  logic [7:0]  chim_micro_prog_idx;
  logic [63:0] chim_micro_prog_wdata;
  logic        chim_micro_tpl_we;
  logic [5:0]  chim_micro_tpl_idx;
  logic [63:0] chim_micro_tpl_wdata;
  logic [2:0]  chim_pack_state_c, chim_staged_state;
  logic        chim_active_c, chim_entered, chim_freeze_c, chim_cbc_inv_c, chim_inv_acked;
  logic [31:0] chim_active_hash, chim_act_ctr, chim_rej_ctr;
  logic [7:0]  chim_epoch_c;
  logic        chim_pack_req_ztso, chim_ztso_en;
  logic        chim_stack_rat_en_c, chim_linmem_guard_en_c, chim_v2_emit_c;
  logic [31:0] chim_active_caps, chim_staged_caps;
  logic [3:0]  chim_staged_v2_flags;
  logic        chim_cbc_inv_ack_q;
  logic [63:0] chim_cfg_digest_q;

  mosaic_chimera_ctrl u_chimera_ctrl (
      .clk_i                   (clk_i),
      .rst_n_i                 (!rst_sync_c),
      .hw_caps_i               (32'h0000_C1FF),
      .macro_inflight_i        (1'b0),
      .cbc_inv_ack_i           (chim_cbc_inv_ack_q),
      .cfg_valid_i             (cmd_valid_q && (cmd_target_q == TGT_CHIMCFG)),
      .cfg_ready_o             (chim_cfg_ready),
      .cfg_op_i                (cmd_op_q[1:0]),
      .cfg_idx_i               (cmd_addr_q[9:0]),
      .cfg_subword_i           (cmd_size_q),
      .cfg_data_i              (cmd_wdata_q),
      .cfg_reject_o            (chim_cfg_reject),
      .xcmd_valid_i            (cmd_valid_q && (cmd_target_q == TGT_CHIMCMD)),
      .xcmd_ready_o            (chim_xcmd_ready),
      .xcmd_op_i               (cmd_op_q[2:0]),
      .xcmd_arg_i              (cmd_wdata_q),
      .xcmd_ok_o               (chim_xcmd_ok),
      .xcmd_reject_o           (chim_xcmd_reject),
      .xcmd_fault_code_o       (chim_fault_code_c),
      .cfg_clear_all_o         (chim_cfg_clear_all),
      .parse_cam_we_o          (chim_parse_cam_we),
      .parse_cam_idx_o         (chim_parse_cam_idx),
      .parse_cam_subword_o     (chim_parse_cam_sub),
      .parse_cam_wdata_o       (chim_parse_cam_wdata),
      .parse_prog_we_o         (chim_parse_prog_we),
      .parse_prog_idx_o        (chim_parse_prog_idx),
      .parse_prog_wdata_o      (chim_parse_prog_wdata),
      .micro_prog_we_o         (chim_micro_prog_we),
      .micro_prog_idx_o        (chim_micro_prog_idx),
      .micro_prog_wdata_o      (chim_micro_prog_wdata),
      .micro_tpl_we_o          (chim_micro_tpl_we),
      .micro_tpl_idx_o         (chim_micro_tpl_idx),
      .micro_tpl_wdata_o       (chim_micro_tpl_wdata),
      .pack_state_o            (chim_pack_state_c),
      .staged_state_o          (chim_staged_state),
      .active_valid_o          (chim_active_c),
      .active_pack_hash_o      (chim_active_hash),
      .decode_epoch_o          (chim_epoch_c),
      .chimera_entered_o       (chim_entered),
      .freeze_admission_o      (chim_freeze_c),
      .cbc_inv_all_o           (chim_cbc_inv_c),
      .inv_acked_o             (chim_inv_acked),
      .o_activate_ctr_o        (chim_act_ctr),
      .o_reject_ctr_o          (chim_rej_ctr),
      .pack_req_ztso_o         (chim_pack_req_ztso),
      .ztso_en_o               (chim_ztso_en),
      .active_stack_rat_en_o   (chim_stack_rat_en_c),
      .active_linmem_guard_en_o(chim_linmem_guard_en_c),
      .active_v2_emit_o        (chim_v2_emit_c),
      .active_pack_caps_o      (chim_active_caps),
      .staged_req_caps_o       (chim_staged_caps),
      .staged_v2_flags_o       (chim_staged_v2_flags)
  );

  logic       chimera_active_q, chimera_v2_emit_q, chimera_stack_rat_en_q;
  logic       chimera_linmem_guard_en_q, chimera_freeze_q, chimera_cbc_inv_q;
  logic [2:0] chimera_pack_state_q;
  logic [7:0] chimera_epoch_q, chimera_fault_code_q;

  assign chimera_active_o          = chimera_active_q;
  assign chimera_pack_state_o      = chimera_pack_state_q;
  assign chimera_epoch_o           = chimera_epoch_q;
  assign chimera_v2_emit_o         = chimera_v2_emit_q;
  assign chimera_stack_rat_en_o    = chimera_stack_rat_en_q;
  assign chimera_linmem_guard_en_o = chimera_linmem_guard_en_q;
  assign chimera_freeze_o          = chimera_freeze_q;
  assign chimera_cbc_inv_o         = chimera_cbc_inv_q;
  assign chimera_fault_code_o      = chimera_fault_code_q;

  // ----------------------------- Banked Pipelined Dynamic Ztso Snoop Engine
  logic [LQ_DEPTH-1:0] ztso_tracked_valid;
  logic                ztso_cmd_c;
  assign ztso_cmd_c = cmd_valid_q && (cmd_target_q == TGT_ZTSO);

  w4_ztso_snoop_banked #(
      .LQ_DEPTH    (LQ_DEPTH),
      .N_BANKS     (4),
      .ROB_W       (ROB_W),
      .PA_W        (XLEN),
      .CL_OFF_W    (6),
      .ROB_ENTRIES (1 << ROB_W)
  ) u_ztso_snoop (
      .clk_i                (clk_i),
      .rst_i                (rst_sync_c),
      .ztso_en_i            (ztso_en_q),
      .rob_head_i           (rob_head_q),
      .ld_exec_valid_i      (ztso_cmd_c && (cmd_op_q[1:0] == 2'd0)),
      .ld_exec_lq_idx_i     (cmd_meta_q[LQ_IDX_W-1:0]),
      .ld_exec_rob_i        (cmd_meta_q[4 +: ROB_W]),
      .ld_exec_pa_i         (cmd_addr_q),
      .ld_retire_valid_i    (ztso_cmd_c && (cmd_op_q[1:0] == 2'd1)),
      .ld_retire_lq_idx_i   (cmd_meta_q[LQ_IDX_W-1:0]),
      .ld_flush_valid_i     (ztso_cmd_c && (cmd_op_q[1:0] == 2'd2)),
      .ld_flush_all_i       (cmd_we_q),
      .ld_flush_rob_i       (cmd_meta_q[4 +: ROB_W]),
      .snoop_inv_valid_i    (tl_snoop_inv_valid),
      .snoop_inv_all_i      (tl_snoop_inv_all),
      .snoop_inv_pa_i       (tl_snoop_inv_pa),
      .ztso_replay_valid_o  (ztso_replay_valid_o),
      .ztso_replay_rob_o    (ztso_replay_rob_o),
      .ztso_replay_lq_idx_o (ztso_replay_lq_idx_o),
      .ztso_snoop_busy_o    (ztso_snoop_busy_c),
      .tracked_valid_o      (ztso_tracked_valid),
      .replay_ctr_o         (ztso_replay_ctr_o)
  );

  // ----------------------------------------- CLINT / PLIC / IMSIC Interrupts
  logic [63:0] irq_mip_c, irq_cause_c;
  logic        irq_valid_c, wfi_halt_c;
  logic        irq_timer_pend, irq_soft_pend, irq_ext_pend;
  logic [7:0]  irq_ctr_c, irq_halt_ctr_c, irq_wake_ctr_c, irq_spur_ctr_c;
  logic [63:0] irq_hip_c;
  assign irq_hip_c = {54'd0, irq_seip_i, 9'd0};

  mosaic_interrupt u_interrupt (
      .clk_i               (clk_i),
      .rst_i               (rst_sync_c),
      .irq_soft_i          (irq_msip_i),
      .irq_timer_i         (irq_mtip_i),
      .irq_ext_i           (irq_meip_i),
      .mie_i               (irq_mie_q),
      .mideleg_i           (irq_mideleg_q),
      .mstatus_mie_i       (irq_mstatus_mie_q),
      .priv_i              (irq_priv_q),
      .mstatus_sie_i       (irq_mstatus_sie_q),
      .hip_i               (irq_hip_c),
      .hie_i               (irq_mie_q),
      .hideleg_i           (64'd0),
      .vsstatus_sie_i      (1'b0),
      .v_i                 (1'b0),
      .mip_we_i            (cmd_valid_q && (cmd_target_q == TGT_IRQCSR) && cmd_we_q && (cmd_op_q[1:0] == 2'd3)),
      .mip_op_i            (mosaic_pkg::csr_op_e'(cmd_op_q[3:2])),
      .mip_wdata_i         (cmd_wdata_q),
      .mip_o               (irq_mip_c),
      .stimecmp_pending_i  (1'b0),
      .stip_locked_i       (1'b0),
      .lcofi_req_i         (1'b0),
      .core_can_trap_i     (core_can_trap_q),
      .irq_valid_o         (irq_valid_c),
      .irq_cause_o         (irq_cause_c),
      .irq_timer_pending_o (irq_timer_pend),
      .o_irq_soft_pending  (irq_soft_pend),
      .o_irq_ext_pending   (irq_ext_pend),
      .wfi_valid_i         (wfi_valid_q),
      .wfi_halt_o          (wfi_halt_c),
      .o_irq_ctr           (irq_ctr_c),
      .o_halt_cycles       (irq_halt_ctr_c),
      .o_wake_ctr          (irq_wake_ctr_c),
      .o_spurious_wake_ctr (irq_spur_ctr_c)
  );

  logic        irq_valid_q, wfi_halt_q;
  logic [63:0] irq_cause_q;
  logic [2:0]  irq_pending_q;
  assign irq_valid_o   = irq_valid_q;
  assign irq_cause_o   = irq_cause_q;
  assign irq_pending_o = irq_pending_q;
  assign wfi_halt_o    = wfi_halt_q;

  // Command acceptance from registered input slice
  logic cmd_accept_c;
  always_comb begin : comb_cmd_accept
    case (cmd_target_q)
      TGT_IMEM:    cmd_accept_c = tl_imem_req_ready;
      TGT_DMEM:    cmd_accept_c = tl_dmem_req_ready;
      TGT_CHIMCFG: cmd_accept_c = chim_cfg_ready;
      TGT_CHIMCMD: cmd_accept_c = chim_xcmd_ready;
      default:     cmd_accept_c = 1'b1;
    endcase
  end

  logic [63:0] telemetry_a_q, telemetry_b_q;
  logic [15:0] status_meta_q;

  always_ff @(posedge clk_i) begin : ff_variant_tilelink
    if (rst_sync_c) begin
      cmd_valid_q               <= 1'b0;
      cmd_target_q              <= 3'd0;
      cmd_we_q                  <= 1'b0;
      cmd_op_q                  <= 5'd0;
      cmd_size_q                <= 3'd0;
      cmd_wstrb_q               <= {STRB_W{1'b0}};
      cmd_addr_q                <= {XLEN{1'b0}};
      cmd_wdata_q               <= {XLEN{1'b0}};
      cmd_meta_q                <= 12'd0;
      wfi_valid_q               <= 1'b0;
      core_can_trap_q           <= 1'b0;
      ztso_force_en_q           <= 1'b0;
      ztso_en_q                 <= 1'b0;
      irq_mie_q                 <= 64'd0;
      irq_mideleg_q             <= 64'd0;
      irq_mstatus_mie_q         <= 1'b0;
      irq_mstatus_sie_q         <= 1'b0;
      irq_priv_q                <= 2'd3;
      rob_head_q                <= {ROB_W{1'b0}};
      chim_cbc_inv_ack_q        <= 1'b0;
      chim_cfg_digest_q         <= 64'd0;
      chimera_active_q          <= 1'b0;
      chimera_pack_state_q      <= 3'd0;
      chimera_epoch_q           <= 8'd0;
      chimera_v2_emit_q         <= 1'b0;
      chimera_stack_rat_en_q    <= 1'b0;
      chimera_linmem_guard_en_q <= 1'b0;
      chimera_freeze_q          <= 1'b0;
      chimera_cbc_inv_q         <= 1'b0;
      chimera_fault_code_q      <= 8'd0;
      irq_valid_q               <= 1'b0;
      irq_cause_q               <= 64'd0;
      irq_pending_q             <= 3'd0;
      wfi_halt_q                <= 1'b0;
      telemetry_a_q             <= 64'd0;
      telemetry_b_q             <= 64'd0;
      status_meta_q             <= 16'd0;
      rsp_valid_q               <= 1'b0;
      rsp_fault_q               <= 1'b0;
      rsp_data_q                <= 64'd0;
      rsp_meta_q                <= 16'd0;
    end else begin
      wfi_valid_q     <= wfi_valid_i;
      core_can_trap_q <= core_can_trap_i;
      ztso_force_en_q <= ztso_force_en_i;
      ztso_en_q       <= ztso_force_en_q || chim_ztso_en;

      if (!cmd_valid_q) begin
        if (core_cmd_valid_i) begin
          cmd_valid_q  <= 1'b1;
          cmd_target_q <= core_cmd_target_i;
          cmd_we_q     <= core_cmd_we_i;
          cmd_op_q     <= core_cmd_op_i;
          cmd_size_q   <= core_cmd_size_i;
          cmd_wstrb_q  <= core_cmd_wstrb_i;
          cmd_addr_q   <= core_cmd_addr_i;
          cmd_wdata_q  <= core_cmd_wdata_i;
          cmd_meta_q   <= core_cmd_meta_i;
        end
      end else if (cmd_accept_c) begin
        cmd_valid_q <= 1'b0;
      end

      chim_cbc_inv_ack_q        <= chim_cbc_inv_c;
      chimera_active_q          <= chim_active_c;
      chimera_pack_state_q      <= chim_pack_state_c;
      chimera_epoch_q           <= chim_epoch_c;
      chimera_v2_emit_q         <= chim_v2_emit_c;
      chimera_stack_rat_en_q    <= chim_stack_rat_en_c;
      chimera_linmem_guard_en_q <= chim_linmem_guard_en_c;
      chimera_freeze_q          <= chim_freeze_c;
      chimera_cbc_inv_q         <= chim_cbc_inv_c;
      chimera_fault_code_q      <= chim_fault_code_c;

      irq_valid_q   <= irq_valid_c;
      irq_cause_q   <= irq_cause_c;
      irq_pending_q <= {irq_ext_pend, irq_timer_pend, irq_soft_pend};
      wfi_halt_q    <= wfi_halt_c;

      if (chim_cfg_clear_all) begin
        chim_cfg_digest_q <= 64'd0;
      end else if (chim_parse_cam_we) begin
        chim_cfg_digest_q <= chim_cfg_digest_q ^ chim_parse_cam_wdata ^
                             {56'd0, chim_parse_cam_idx, chim_parse_cam_sub};
      end else if (chim_parse_prog_we) begin
        chim_cfg_digest_q <= chim_cfg_digest_q ^ chim_parse_prog_wdata ^
                             {58'd0, chim_parse_prog_idx};
      end else if (chim_micro_prog_we) begin
        chim_cfg_digest_q <= chim_cfg_digest_q ^ chim_micro_prog_wdata ^
                             {56'd0, chim_micro_prog_idx};
      end else if (chim_micro_tpl_we) begin
        chim_cfg_digest_q <= chim_cfg_digest_q ^ chim_micro_tpl_wdata ^
                             {58'd0, chim_micro_tpl_idx};
      end

      if (ztso_cmd_c && (cmd_op_q[1:0] == 2'd3)) begin
        rob_head_q <= cmd_meta_q[ROB_W-1:0];
      end

      if (cmd_valid_q && (cmd_target_q == TGT_IRQCSR) && cmd_we_q) begin
        case (cmd_op_q[1:0])
          2'd0: irq_mie_q     <= cmd_wdata_q;
          2'd1: irq_mideleg_q <= cmd_wdata_q;
          2'd2: begin
            irq_mstatus_mie_q <= cmd_wdata_q[0];
            irq_mstatus_sie_q <= cmd_wdata_q[1];
            irq_priv_q        <= cmd_wdata_q[3:2];
          end
          default: ;
        endcase
      end

      telemetry_a_q <= chim_cfg_digest_q ^
                       {chim_active_hash, chim_active_caps} ^
                       {chim_act_ctr, chim_rej_ctr};
      telemetry_b_q <= {28'd0, chim_staged_v2_flags, chim_staged_caps} ^
                       {irq_ctr_c, irq_halt_ctr_c, irq_wake_ctr_c, irq_spur_ctr_c,
                        16'd0, ztso_tracked_valid} ^
                       irq_mip_c;
      status_meta_q <= {7'd0, chim_staged_state, chim_xcmd_ok, chim_xcmd_reject,
                        chim_cfg_reject, chim_entered, chim_inv_acked, chim_pack_req_ztso};

      if (rsp_valid_q) begin
        if (core_rsp_ready_i) begin
          rsp_valid_q <= 1'b0;
        end
      end else begin
        rsp_fault_q <= 1'b0;
        rsp_data_q  <= telemetry_a_q ^ telemetry_b_q;
        rsp_meta_q  <= status_meta_q;

        if (tl_dmem_rsp_valid) begin
          rsp_valid_q <= 1'b1;
          rsp_fault_q <= tl_dmem_rsp_fault;
          rsp_data_q  <= tl_dmem_rsp_rdata;
          rsp_meta_q  <= {12'd2, 1'b0, TGT_DMEM};
        end else if (tl_imem_rsp_valid) begin
          rsp_valid_q <= 1'b1;
          rsp_fault_q <= tl_imem_rsp_fault;
          rsp_data_q  <= tl_imem_rsp_rdata;
          rsp_meta_q  <= {4'd2, tl_imem_rsp_len, tl_imem_rsp_epoch, tl_imem_rsp_id};
        end
      end
    end
  end

  assign core_rsp_valid_o = rsp_valid_q;
  assign core_rsp_fault_o = rsp_fault_q;
  assign core_rsp_data_o  = rsp_data_q;
  assign core_rsp_meta_o  = rsp_meta_q;

endmodule : w4_chimera_mpu_variant_tilelink

`default_nettype wire
`endif // W4_CHIMERA_MPU_VARIANT_TILELINK_SV_
