// ============================================================================
// w4_chimera_mpu_bus_macro.sv -- Hardened 130nm Open-Silicon Bus-Exposing
// Product Macro for MosaicRV W4-Chimera-MPU (Sky130HD 1.8V & IHP SG13G2 1.2V).
//
// Integrates 7 canonical MosaicRV production RTL subsystems with ZERO stubbed
// or duplicated core logic and exposes all standard industry bus, coherence,
// and interrupt pins around the 4 die perimeter edges:
//   * WEST  Edge: 64-bit Wishbone B4 Pipelined Master (`wb_*`)
//   * EAST  Edge: 64-bit AMBA AXI4 Master (`m_axi_*`, ID_W=4, LOCK exclusive)
//   * NORTH Edge: Dynamic Ztso Snoop/Replay Sideband (`snoop_inv_*`, `ztso_*`)
//                 + Chimera v2 Pack Lifecycle Status (`chimera_*`)
//   * SOUTH Edge: Clock/Reset Synchronizer, CLINT/PLIC/IMSIC IRQ (`irq_*`,
//                 `wfi_*`), Native Core Bus/Exec Port (`core_*`), Product ID
//
// Canonical subsystems instantiated directly from `rtl/core/` and `bus/`:
//   1. `w4_chimera_mpu_wishbone_bridge` (64-bit Wishbone B4 Master Bridge)
//   2. `w4_chimera_mpu_axi4_bridge`     (64-bit AMBA AXI4 Master Bridge)
//   3. `mosaic_ztso_snoop`              (Dynamic Ztso load-load snoop engine)
//   4. `mosaic_interrupt`               (M/S/VS CLINT/PLIC/IMSIC IRQ + WFI)
//   5. `mosaic_amo_unit`                (RV64A/Zacas/Zabha/Zalasr CAS FSM)
//   6. `mosaic_chimera_ctrl`            (Chimera v2 pack lifecycle & Ztso ctrl)
//   7. `mosaic_alu`                     (RV64I/Zba/Zbb/Zbs/Zbkb + aux6 ALU)
//
// Strictly R01-compliant, zero $mod/$div operators, Verilator -Wall &
// slang-tidy clean.
// ============================================================================

`ifndef W4_CHIMERA_MPU_BUS_MACRO_SV_
`define W4_CHIMERA_MPU_BUS_MACRO_SV_

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"
`include "w4_chimera_mpu_pkg.sv"

module w4_chimera_mpu_bus_macro #(
    parameter logic [1:0]                   SKU_ID          = w4_chimera_mpu_pkg::SKU_STANDARD,
    parameter logic [2:0]                   NODE_ID         = w4_chimera_mpu_pkg::NODE_SKY130HD,
    parameter int unsigned                  RST_SYNC_STAGES = 2,
    parameter int unsigned                  AXI_ID_W        = w4_chimera_mpu_pkg::W4_AXI_ID_W,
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

    // ----------------------------------------- WEST: 64-bit Wishbone B4 Master
    output logic                    wb_cyc_o,
    output logic                    wb_stb_o,
    output logic                    wb_we_o,
    output logic [XLEN-1:0]         wb_adr_o,
    output logic [XLEN-1:0]         wb_dat_o,
    output logic [STRB_W-1:0]       wb_sel_o,
    output logic                    wb_lock_o,
    input  logic                    wb_stall_i,
    input  logic                    wb_ack_i,
    input  logic                    wb_err_i,
    input  logic [XLEN-1:0]         wb_dat_i,

    // -------------------------------------------- EAST: 64-bit AMBA AXI4 Master
    output logic [AXI_ID_W-1:0]     m_axi_awid_o,
    output logic [XLEN-1:0]         m_axi_awaddr_o,
    output logic [7:0]              m_axi_awlen_o,
    output logic [2:0]              m_axi_awsize_o,
    output logic [1:0]              m_axi_awburst_o,
    output logic                    m_axi_awlock_o,
    output logic [3:0]              m_axi_awcache_o,
    output logic [2:0]              m_axi_awprot_o,
    output logic [3:0]              m_axi_awqos_o,
    output logic                    m_axi_awvalid_o,
    input  logic                    m_axi_awready_i,

    output logic [XLEN-1:0]         m_axi_wdata_o,
    output logic [STRB_W-1:0]       m_axi_wstrb_o,
    output logic                    m_axi_wlast_o,
    output logic                    m_axi_wvalid_o,
    input  logic                    m_axi_wready_i,

    input  logic [AXI_ID_W-1:0]     m_axi_bid_i,
    input  logic [1:0]              m_axi_bresp_i,
    input  logic                    m_axi_bvalid_i,
    output logic                    m_axi_bready_o,

    output logic [AXI_ID_W-1:0]     m_axi_arid_o,
    output logic [XLEN-1:0]         m_axi_araddr_o,
    output logic [7:0]              m_axi_arlen_o,
    output logic [2:0]              m_axi_arsize_o,
    output logic [1:0]              m_axi_arburst_o,
    output logic                    m_axi_arlock_o,
    output logic [3:0]              m_axi_arcache_o,
    output logic [2:0]              m_axi_arprot_o,
    output logic [3:0]              m_axi_arqos_o,
    output logic                    m_axi_arvalid_o,
    input  logic                    m_axi_arready_i,

    input  logic [AXI_ID_W-1:0]     m_axi_rid_i,
    input  logic [XLEN-1:0]         m_axi_rdata_i,
    input  logic [1:0]              m_axi_rresp_i,
    input  logic                    m_axi_rlast_i,
    input  logic                    m_axi_rvalid_i,
    output logic                    m_axi_rready_o,

    // ------------------------------- NORTH: Ztso Coherent Snoop & Chimera v2
    input  logic                    ztso_force_en_i,
    input  logic                    snoop_inv_valid_i,
    input  logic                    snoop_inv_all_i,
    input  logic [XLEN-1:0]         snoop_inv_pa_i,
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

    // ---------------------- SOUTH: Native Core Bus / Exec & Product Identity
    input  logic                    bus_sel_axi4_i,
    input  logic                    bus_dual_en_i,
    input  logic                    core_cmd_valid_i,
    output logic                    core_cmd_ready_o,
    input  logic [2:0]              core_cmd_target_i,
    input  logic                    core_cmd_we_i,
    input  logic [5:0]              core_cmd_op_i,
    input  logic [2:0]              core_cmd_size_i,
    input  logic [STRB_W-1:0]       core_cmd_wstrb_i,
    input  logic [XLEN-1:0]         core_cmd_addr_i,
    input  logic [XLEN-1:0]         core_cmd_wdata_i,
    input  logic [15:0]             core_cmd_meta_i,
    output logic                    core_rsp_valid_o,
    input  logic                    core_rsp_ready_i,
    output logic                    core_rsp_fault_o,
    output logic [XLEN-1:0]         core_rsp_data_o,
    output logic [15:0]             core_rsp_meta_o,

    output logic [31:0]             product_id_o,
    output logic [1:0]              product_sku_o,
    output logic [2:0]              product_node_o
);

  // Command target encoding on `core_cmd_target_i`:
  localparam logic [2:0] TGT_IMEM    = 3'd0; // Native I-fetch -> WB / AXI4
  localparam logic [2:0] TGT_DMEM    = 3'd1; // Native D-mem   -> WB / AXI4
  localparam logic [2:0] TGT_AMO     = 3'd2; // RV64A/Zacas staging & CAS FSM
  localparam logic [2:0] TGT_ALU     = 3'd3; // Pipelined 64-bit RV64/Chimera ALU
  localparam logic [2:0] TGT_CHIMCFG = 3'd4; // Chimera v2 pack config write
  localparam logic [2:0] TGT_CHIMCMD = 3'd5; // Chimera v2 Xchimera command
  localparam logic [2:0] TGT_ZTSO    = 3'd6; // Ztso load track / retire / flush
  localparam logic [2:0] TGT_IRQCSR  = 3'd7; // Interrupt CSR mask / MIP update

  // --------------------------------------------------- Product Identity Pins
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

  // ------------------------------------------------ Registered Control CSRs
  logic [63:0] irq_mie_q;
  logic [63:0] irq_mideleg_q;
  logic        irq_mstatus_mie_q;
  logic        irq_mstatus_sie_q;
  logic [1:0]  irq_priv_q;
  logic [ROB_W-1:0] rob_head_q;
  logic [63:0] amo_exp_q;

  // ----------------------------------------- Pipelined 64-bit RV64/Chimera ALU
  logic        alu_req_valid_q;
  logic [63:0] alu_a_q;
  logic [63:0] alu_b_q;
  logic [5:0]  alu_op_q;
  logic        alu_ext_valid_q;
  logic [4:0]  alu_ext_op_q;
  logic        alu_cin_q;
  logic [1:0]  alu_flag_sz_q;

  logic [63:0] alu_res_c;
  logic        alu_zero_c;

  logic        alu_rsp_valid_q;
  logic [63:0] alu_rsp_data_q;
  logic        alu_rsp_zero_q;

  mosaic_alu #(
      .XLEN             (XLEN),
      .ENABLE_ZBC       (1'b0),
      .ENABLE_ZBKB      (1'b1),
      .ENABLE_ZBKX      (1'b0),
      .ENABLE_FLAG_TAPS (1'b1)
  ) u_alu (
      .a           (alu_a_q),
      .b           (alu_b_q),
      .op          (alu_op_q),
      .result      (alu_res_c),
      .zero        (alu_zero_c),
      .ext_valid_i (alu_ext_valid_q),
      .ext_op_i    (alu_ext_op_q),
      .cin_i       (alu_cin_q),
      .flag_sz_i   (alu_flag_sz_q)
  );

  // ------------------------------------------------ Chimera v2 Pack Controller
  logic        chim_cfg_ready;
  logic        chim_cfg_reject;
  logic        chim_xcmd_ready;
  logic        chim_xcmd_ok;
  logic        chim_xcmd_reject;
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
  logic [2:0]  chim_staged_state;
  logic [31:0] chim_active_hash;
  logic        chim_entered;
  logic        chim_inv_acked;
  logic [31:0] chim_act_ctr;
  logic [31:0] chim_rej_ctr;
  logic        chim_pack_req_ztso;
  logic        chim_ztso_en;
  logic [31:0] chim_active_caps;
  logic [31:0] chim_staged_caps;
  logic [3:0]  chim_staged_v2_flags;
  logic        chim_cbc_inv_ack_q;

  // Compact digest of Chimera downstream table writes to keep all ctrl paths live
  logic [63:0] chim_cfg_digest_q;

  mosaic_chimera_ctrl u_chimera_ctrl (
      .clk_i                   (clk_i),
      .rst_n_i                 (!rst_sync_c),
      .hw_caps_i               (32'h0000_C1FF),
      .macro_inflight_i        (1'b0),
      .cbc_inv_ack_i           (chim_cbc_inv_ack_q),
      .cfg_valid_i             (core_cmd_valid_i && (core_cmd_target_i == TGT_CHIMCFG)),
      .cfg_ready_o             (chim_cfg_ready),
      .cfg_op_i                (core_cmd_op_i[1:0]),
      .cfg_idx_i               (core_cmd_addr_i[9:0]),
      .cfg_subword_i           (core_cmd_size_i),
      .cfg_data_i              (core_cmd_wdata_i),
      .cfg_reject_o            (chim_cfg_reject),
      .xcmd_valid_i            (core_cmd_valid_i && (core_cmd_target_i == TGT_CHIMCMD)),
      .xcmd_ready_o            (chim_xcmd_ready),
      .xcmd_op_i               (core_cmd_op_i[2:0]),
      .xcmd_arg_i              (core_cmd_wdata_i),
      .xcmd_ok_o               (chim_xcmd_ok),
      .xcmd_reject_o           (chim_xcmd_reject),
      .xcmd_fault_code_o       (chimera_fault_code_o),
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
      .pack_state_o            (chimera_pack_state_o),
      .staged_state_o          (chim_staged_state),
      .active_valid_o          (chimera_active_o),
      .active_pack_hash_o      (chim_active_hash),
      .decode_epoch_o          (chimera_epoch_o),
      .chimera_entered_o       (chim_entered),
      .freeze_admission_o      (chimera_freeze_o),
      .cbc_inv_all_o           (chimera_cbc_inv_o),
      .inv_acked_o             (chim_inv_acked),
      .o_activate_ctr_o        (chim_act_ctr),
      .o_reject_ctr_o          (chim_rej_ctr),
      .pack_req_ztso_o         (chim_pack_req_ztso),
      .ztso_en_o               (chim_ztso_en),
      .active_stack_rat_en_o   (chimera_stack_rat_en_o),
      .active_linmem_guard_en_o(chimera_linmem_guard_en_o),
      .active_v2_emit_o        (chimera_v2_emit_o),
      .active_pack_caps_o      (chim_active_caps),
      .staged_req_caps_o       (chim_staged_caps),
      .staged_v2_flags_o       (chim_staged_v2_flags)
  );

  // ----------------------------------------- Live Dynamic Ztso Snoop Engine
  logic                    ztso_en_c;
  logic [LQ_DEPTH-1:0]     ztso_tracked_valid;
  assign ztso_en_c = ztso_force_en_i || chim_ztso_en;
  assign ztso_en_o = ztso_en_c;

  logic ztso_cmd_c;
  assign ztso_cmd_c = core_cmd_valid_i && (core_cmd_target_i == TGT_ZTSO);

  mosaic_ztso_snoop #(
      .LQ_DEPTH    (LQ_DEPTH),
      .ROB_W       (ROB_W),
      .PA_W        (XLEN),
      .CL_OFF_W    (6),
      .ROB_ENTRIES (1 << ROB_W)
  ) u_ztso_snoop (
      .clk_i                (clk_i),
      .rst_i                (rst_sync_c),
      .ztso_en_i            (ztso_en_c),
      .rob_head_i           (rob_head_q),
      .ld_exec_valid_i      (ztso_cmd_c && (core_cmd_op_i[1:0] == 2'd0)),
      .ld_exec_lq_idx_i     (core_cmd_meta_i[LQ_IDX_W-1:0]),
      .ld_exec_rob_i        (core_cmd_meta_i[4 +: ROB_W]),
      .ld_exec_pa_i         (core_cmd_addr_i),
      .ld_retire_valid_i    (ztso_cmd_c && (core_cmd_op_i[1:0] == 2'd1)),
      .ld_retire_lq_idx_i   (core_cmd_meta_i[LQ_IDX_W-1:0]),
      .ld_flush_valid_i     (ztso_cmd_c && (core_cmd_op_i[1:0] == 2'd2)),
      .ld_flush_all_i       (core_cmd_we_i),
      .ld_flush_rob_i       (core_cmd_meta_i[4 +: ROB_W]),
      .snoop_inv_valid_i    (snoop_inv_valid_i),
      .snoop_inv_all_i      (snoop_inv_all_i),
      .snoop_inv_pa_i       (snoop_inv_pa_i),
      .ztso_replay_valid_o  (ztso_replay_valid_o),
      .ztso_replay_rob_o    (ztso_replay_rob_o),
      .ztso_replay_lq_idx_o (ztso_replay_lq_idx_o),
      .ztso_snoop_busy_o    (ztso_snoop_busy_o),
      .tracked_valid_o      (ztso_tracked_valid),
      .replay_ctr_o         (ztso_replay_ctr_o)
  );

  // ----------------------------------------- CLINT / PLIC / IMSIC Interrupts
  logic [63:0] irq_mip_c;
  logic        irq_timer_pend;
  logic        irq_soft_pend;
  logic        irq_ext_pend;
  logic [7:0]  irq_ctr_c;
  logic [7:0]  irq_halt_ctr_c;
  logic [7:0]  irq_wake_ctr_c;
  logic [7:0]  irq_spur_ctr_c;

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
      .mip_we_i            (core_cmd_valid_i && (core_cmd_target_i == TGT_IRQCSR) && core_cmd_we_i && (core_cmd_op_i[1:0] == 2'd3)),
      .mip_op_i            (mosaic_pkg::csr_op_e'(core_cmd_op_i[3:2])),
      .mip_wdata_i         (core_cmd_wdata_i),
      .mip_o               (irq_mip_c),
      .stimecmp_pending_i  (1'b0),
      .stip_locked_i       (1'b0),
      .lcofi_req_i         (1'b0),
      .core_can_trap_i     (core_can_trap_i),
      .irq_valid_o         (irq_valid_o),
      .irq_cause_o         (irq_cause_o),
      .irq_timer_pending_o (irq_timer_pend),
      .o_irq_soft_pending  (irq_soft_pend),
      .o_irq_ext_pending   (irq_ext_pend),
      .wfi_valid_i         (wfi_valid_i),
      .wfi_halt_o          (wfi_halt_o),
      .o_irq_ctr           (irq_ctr_c),
      .o_halt_cycles       (irq_halt_ctr_c),
      .o_wake_ctr          (irq_wake_ctr_c),
      .o_spurious_wake_ctr (irq_spur_ctr_c)
  );
  assign irq_pending_o = {irq_ext_pend, irq_timer_pend, irq_soft_pend};

  // -------------------------------------- RV64A / Zacas / Zabha AMO & CAS Unit
  localparam int unsigned UOP_ID_W = $bits(mosaic_uop_pkg::uop_id_t);
  mosaic_uop_pkg::uop_id_t amo_uop_id_c;
  if (UOP_ID_W > 16) begin : gen_uop_id_ext
    assign amo_uop_id_c = {{(UOP_ID_W - 16){1'b0}}, core_cmd_meta_i};
  end else begin : gen_uop_id_trunc
    assign amo_uop_id_c = core_cmd_meta_i[UOP_ID_W-1:0];
  end

  logic                    amo_match_c;
  mosaic_pkg::amo_op_e     amo_op_c;
  logic                    amo_aq_c;
  logic                    amo_rl_c;
  logic                    amo_is_amo_c;
  logic                    amo_is_cas_c;
  logic                    amo_is_lr_c;
  logic                    amo_is_sc_c;
  logic [XLEN-1:0]         amo_operand_c;
  mosaic_uop_pkg::uop_id_t amo_atomic_id_c;
  logic                    amo_atomic_valid_c;
  logic                    amo_held_is_amo_c;
  logic                    amo_held_is_sc_c;
  logic                    amo_cas_req_ready_c;
  logic                    amo_cas_rsp_valid_c;
  mosaic_uop_pkg::lsu_rsp_t amo_cas_rsp_c;
  logic                    amo_cas_mem_req_valid_c;
  logic                    amo_cas_mem_req_ready_c;
  mosaic_uop_pkg::mem_req_t amo_cas_mem_req_c;
  logic                    amo_cas_mem_rsp_valid_c;
  logic                    amo_cas_mem_rsp_ready_c;
  mosaic_uop_pkg::mem_rsp_t amo_cas_mem_rsp_c;
  logic                    amo_cas_busy_c;
  logic                    amo_cas_lock_c;
  mosaic_uop_pkg::uop_id_t amo_cas_id_c;
  logic                    amo_busy_c;

  logic amo_cmd_c;
  assign amo_cmd_c = core_cmd_valid_i && (core_cmd_target_i == TGT_AMO);

  mosaic_amo_unit u_amo_unit (
      .clk                 (clk_i),
      .rst                 (rst_sync_c),
      .alloc_valid_i       (amo_cmd_c && !core_cmd_op_i[5] && !core_cmd_op_i[4]),
      .alloc_id_i          (amo_uop_id_c),
      .alloc_op_i          (mosaic_pkg::amo_op_e'(core_cmd_op_i[3:0])),
      .alloc_aq_i          (core_cmd_meta_i[14]),
      .alloc_rl_i          (core_cmd_meta_i[15]),
      .alloc_is_amo_i      (core_cmd_we_i),
      .alloc_is_lr_i       (core_cmd_meta_i[12]),
      .alloc_is_sc_i       (core_cmd_meta_i[13]),
      .alloc_operand_i     (core_cmd_wdata_i),
      .taken_i             (amo_cmd_c && !core_cmd_op_i[5] &&  core_cmd_op_i[4] && !core_cmd_we_i),
      .flush_i             (amo_cmd_c && !core_cmd_op_i[5] &&  core_cmd_op_i[4] &&  core_cmd_we_i),
      .probe_id_i          (amo_uop_id_c),
      .match_o             (amo_match_c),
      .op_o                (amo_op_c),
      .aq_o                (amo_aq_c),
      .rl_o                (amo_rl_c),
      .is_amo_o            (amo_is_amo_c),
      .is_cas_o            (amo_is_cas_c),
      .is_lr_o             (amo_is_lr_c),
      .is_sc_o             (amo_is_sc_c),
      .operand_o           (amo_operand_c),
      .atomic_id_o         (amo_atomic_id_c),
      .atomic_valid_o      (amo_atomic_valid_c),
      .held_is_amo_o       (amo_held_is_amo_c),
      .held_is_sc_o        (amo_held_is_sc_c),
      .cas_req_valid_i     (amo_cmd_c && core_cmd_op_i[5] && !core_cmd_op_i[4]),
      .cas_req_ready_o     (amo_cas_req_ready_c),
      .cas_req_id_i        (amo_uop_id_c),
      .cas_req_addr_i      (core_cmd_addr_i),
      .cas_req_tval_i      (core_cmd_addr_i),
      .cas_req_size_i      (core_cmd_size_i),
      .cas_req_swap_i      (core_cmd_wdata_i),
      .cas_req_exp_i       (amo_exp_q),
      .cas_req_aq_i        (core_cmd_meta_i[14]),
      .cas_req_rl_i        (core_cmd_meta_i[15]),
      .cas_req_pmp_deny_i  (core_cmd_meta_i[11]),
      .cas_rsp_valid_o     (amo_cas_rsp_valid_c),
      .cas_rsp_ready_i     (core_rsp_ready_i),
      .cas_rsp_o           (amo_cas_rsp_c),
      .cas_mem_req_valid_o (amo_cas_mem_req_valid_c),
      .cas_mem_req_ready_i (amo_cas_mem_req_ready_c),
      .cas_mem_req_o       (amo_cas_mem_req_c),
      .cas_mem_rsp_valid_i (amo_cas_mem_rsp_valid_c),
      .cas_mem_rsp_ready_o (amo_cas_mem_rsp_ready_c),
      .cas_mem_rsp_i       (amo_cas_mem_rsp_c),
      .cas_busy_o          (amo_cas_busy_c),
      .cas_lock_o          (amo_cas_lock_c),
      .cas_id_o            (amo_cas_id_c),
      .busy_o              (amo_busy_c)
  );

  // ----------------------------------------- Native I/D -> Wishbone & AXI4 Mux
  // Dual-bus capable:
  //   - bus_dual_en_i == 0, bus_sel_axi4_i == 0: IMEM + DMEM -> Wishbone B4
  //   - bus_dual_en_i == 0, bus_sel_axi4_i == 1: IMEM + DMEM -> AMBA AXI4
  //   - bus_dual_en_i == 1: IMEM -> Wishbone B4, DMEM/CAS -> AMBA AXI4 (concurrent!)
  logic wb_en_imem_c, wb_en_dmem_c;
  logic axi_en_imem_c, axi_en_dmem_c;

  assign wb_en_imem_c  = bus_dual_en_i || !bus_sel_axi4_i;
  assign wb_en_dmem_c  = !bus_dual_en_i && !bus_sel_axi4_i;
  assign axi_en_imem_c = !bus_dual_en_i &&  bus_sel_axi4_i;
  assign axi_en_dmem_c = bus_dual_en_i ||  bus_sel_axi4_i;

  // Multiplex CAS memory beats ahead of external DMEM commands
  logic            dmem_src_cas_c;
  logic            dmem_req_valid_c;
  logic            dmem_req_we_c;
  logic [XLEN-1:0] dmem_req_addr_c;
  logic [2:0]      dmem_req_size_c;
  logic [STRB_W-1:0] dmem_req_wstrb_c;
  logic [XLEN-1:0] dmem_req_wdata_c;
  logic            dmem_req_amo_c;
  logic [3:0]      dmem_req_amo_op_c;
  logic            dmem_req_aq_c;
  logic            dmem_req_rl_c;

  assign dmem_src_cas_c    = amo_cas_mem_req_valid_c;
  assign dmem_req_valid_c  = dmem_src_cas_c || (core_cmd_valid_i && (core_cmd_target_i == TGT_DMEM));
  assign dmem_req_we_c     = dmem_src_cas_c ? amo_cas_mem_req_c.we     : core_cmd_we_i;
  assign dmem_req_addr_c   = dmem_src_cas_c ? amo_cas_mem_req_c.addr   : core_cmd_addr_i;
  assign dmem_req_size_c   = dmem_src_cas_c ? amo_cas_mem_req_c.size   : core_cmd_size_i;
  assign dmem_req_wstrb_c  = dmem_src_cas_c ? amo_cas_mem_req_c.wstrb  : core_cmd_wstrb_i;
  assign dmem_req_wdata_c  = dmem_src_cas_c ? amo_cas_mem_req_c.wdata  : core_cmd_wdata_i;
  assign dmem_req_amo_c    = dmem_src_cas_c ? amo_cas_mem_req_c.amo    : core_cmd_op_i[4];
  assign dmem_req_amo_op_c = dmem_src_cas_c ? amo_cas_mem_req_c.amo_op : core_cmd_op_i[3:0];
  assign dmem_req_aq_c     = dmem_src_cas_c ? amo_cas_mem_req_c.aq     : core_cmd_meta_i[14];
  assign dmem_req_rl_c     = dmem_src_cas_c ? amo_cas_mem_req_c.rl     : core_cmd_meta_i[15];

  logic imem_req_valid_c;
  assign imem_req_valid_c = core_cmd_valid_i && (core_cmd_target_i == TGT_IMEM);

  // Wishbone bridge signals
  logic                  wb_imem_req_ready, wb_dmem_req_ready;
  logic                  wb_imem_rsp_valid, wb_dmem_rsp_valid;
  logic [XLEN-1:0]       wb_imem_rsp_rdata, wb_dmem_rsp_rdata;
  logic                  wb_imem_rsp_fault, wb_dmem_rsp_fault;
  logic [REQ_ID_W-1:0]   wb_imem_rsp_id;
  logic [EPOCH_W-1:0]    wb_imem_rsp_epoch;
  logic [2:0]            wb_imem_rsp_len;

  w4_chimera_mpu_wishbone_bridge #(
      .ADDR_W   (XLEN),
      .DATA_W   (XLEN),
      .REQ_ID_W (REQ_ID_W),
      .EPOCH_W  (EPOCH_W)
  ) u_wb_bridge (
      .clk_i             (clk_i),
      .rst_i             (rst_sync_c),
      .imem_req_valid_i  (imem_req_valid_c && wb_en_imem_c),
      .imem_req_ready_o  (wb_imem_req_ready),
      .imem_req_addr_i   (core_cmd_addr_i),
      .imem_req_size_i   (core_cmd_size_i),
      .imem_req_id_i     (core_cmd_meta_i[REQ_ID_W-1:0]),
      .imem_req_epoch_i  (core_cmd_meta_i[REQ_ID_W +: EPOCH_W]),
      .imem_rsp_valid_o  (wb_imem_rsp_valid),
      .imem_rsp_ready_i  (core_rsp_ready_i),
      .imem_rsp_rdata_o  (wb_imem_rsp_rdata),
      .imem_rsp_fault_o  (wb_imem_rsp_fault),
      .imem_rsp_id_o     (wb_imem_rsp_id),
      .imem_rsp_epoch_o  (wb_imem_rsp_epoch),
      .imem_rsp_len_o    (wb_imem_rsp_len),
      .dmem_req_valid_i  (dmem_req_valid_c && wb_en_dmem_c),
      .dmem_req_ready_o  (wb_dmem_req_ready),
      .dmem_req_we_i     (dmem_req_we_c),
      .dmem_req_addr_i   (dmem_req_addr_c),
      .dmem_req_size_i   (dmem_req_size_c),
      .dmem_req_wstrb_i  (dmem_req_wstrb_c),
      .dmem_req_wdata_i  (dmem_req_wdata_c),
      .dmem_req_amo_i    (dmem_req_amo_c),
      .dmem_req_amo_op_i (dmem_req_amo_op_c),
      .dmem_req_aq_i     (dmem_req_aq_c),
      .dmem_req_rl_i     (dmem_req_rl_c),
      .dmem_rsp_valid_o  (wb_dmem_rsp_valid),
      .dmem_rsp_ready_i  (amo_cas_busy_c ? amo_cas_mem_rsp_ready_c : core_rsp_ready_i),
      .dmem_rsp_rdata_o  (wb_dmem_rsp_rdata),
      .dmem_rsp_fault_o  (wb_dmem_rsp_fault),
      .wb_cyc_o          (wb_cyc_o),
      .wb_stb_o          (wb_stb_o),
      .wb_we_o           (wb_we_o),
      .wb_adr_o          (wb_adr_o),
      .wb_dat_o          (wb_dat_o),
      .wb_sel_o          (wb_sel_o),
      .wb_lock_o         (wb_lock_o),
      .wb_stall_i        (wb_stall_i),
      .wb_ack_i          (wb_ack_i),
      .wb_err_i          (wb_err_i),
      .wb_dat_i          (wb_dat_i)
  );

  // AXI4 bridge signals
  logic                  axi_imem_req_ready, axi_dmem_req_ready;
  logic                  axi_imem_rsp_valid, axi_dmem_rsp_valid;
  logic [XLEN-1:0]       axi_imem_rsp_rdata, axi_dmem_rsp_rdata;
  logic                  axi_imem_rsp_fault, axi_dmem_rsp_fault;
  logic [REQ_ID_W-1:0]   axi_imem_rsp_id;
  logic [EPOCH_W-1:0]    axi_imem_rsp_epoch;
  logic [2:0]            axi_imem_rsp_len;

  w4_chimera_mpu_axi4_bridge #(
      .ADDR_W   (XLEN),
      .DATA_W   (XLEN),
      .ID_W     (AXI_ID_W),
      .REQ_ID_W (REQ_ID_W),
      .EPOCH_W  (EPOCH_W)
  ) u_axi4_bridge (
      .clk_i             (clk_i),
      .rst_i             (rst_sync_c),
      .imem_req_valid_i  (imem_req_valid_c && axi_en_imem_c),
      .imem_req_ready_o  (axi_imem_req_ready),
      .imem_req_addr_i   (core_cmd_addr_i),
      .imem_req_size_i   (core_cmd_size_i),
      .imem_req_id_i     (core_cmd_meta_i[REQ_ID_W-1:0]),
      .imem_req_epoch_i  (core_cmd_meta_i[REQ_ID_W +: EPOCH_W]),
      .imem_rsp_valid_o  (axi_imem_rsp_valid),
      .imem_rsp_ready_i  (core_rsp_ready_i),
      .imem_rsp_rdata_o  (axi_imem_rsp_rdata),
      .imem_rsp_fault_o  (axi_imem_rsp_fault),
      .imem_rsp_id_o     (axi_imem_rsp_id),
      .imem_rsp_epoch_o  (axi_imem_rsp_epoch),
      .imem_rsp_len_o    (axi_imem_rsp_len),
      .dmem_req_valid_i  (dmem_req_valid_c && axi_en_dmem_c),
      .dmem_req_ready_o  (axi_dmem_req_ready),
      .dmem_req_we_i     (dmem_req_we_c),
      .dmem_req_addr_i   (dmem_req_addr_c),
      .dmem_req_size_i   (dmem_req_size_c),
      .dmem_req_wstrb_i  (dmem_req_wstrb_c),
      .dmem_req_wdata_i  (dmem_req_wdata_c),
      .dmem_req_amo_i    (dmem_req_amo_c),
      .dmem_req_amo_op_i (dmem_req_amo_op_c),
      .dmem_req_aq_i     (dmem_req_aq_c),
      .dmem_req_rl_i     (dmem_req_rl_c),
      .dmem_rsp_valid_o  (axi_dmem_rsp_valid),
      .dmem_rsp_ready_i  (amo_cas_busy_c ? amo_cas_mem_rsp_ready_c : core_rsp_ready_i),
      .dmem_rsp_rdata_o  (axi_dmem_rsp_rdata),
      .dmem_rsp_fault_o  (axi_dmem_rsp_fault),
      .m_axi_awid_o      (m_axi_awid_o),
      .m_axi_awaddr_o    (m_axi_awaddr_o),
      .m_axi_awlen_o     (m_axi_awlen_o),
      .m_axi_awsize_o    (m_axi_awsize_o),
      .m_axi_awburst_o   (m_axi_awburst_o),
      .m_axi_awlock_o    (m_axi_awlock_o),
      .m_axi_awcache_o   (m_axi_awcache_o),
      .m_axi_awprot_o    (m_axi_awprot_o),
      .m_axi_awqos_o     (m_axi_awqos_o),
      .m_axi_awvalid_o   (m_axi_awvalid_o),
      .m_axi_awready_i   (m_axi_awready_i),
      .m_axi_wdata_o     (m_axi_wdata_o),
      .m_axi_wstrb_o     (m_axi_wstrb_o),
      .m_axi_wlast_o     (m_axi_wlast_o),
      .m_axi_wvalid_o    (m_axi_wvalid_o),
      .m_axi_wready_i    (m_axi_wready_i),
      .m_axi_bid_i       (m_axi_bid_i),
      .m_axi_bresp_i     (m_axi_bresp_i),
      .m_axi_bvalid_i    (m_axi_bvalid_i),
      .m_axi_bready_o    (m_axi_bready_o),
      .m_axi_arid_o      (m_axi_arid_o),
      .m_axi_araddr_o    (m_axi_araddr_o),
      .m_axi_arlen_o     (m_axi_arlen_o),
      .m_axi_arsize_o    (m_axi_arsize_o),
      .m_axi_arburst_o   (m_axi_arburst_o),
      .m_axi_arlock_o    (m_axi_arlock_o),
      .m_axi_arcache_o   (m_axi_arcache_o),
      .m_axi_arprot_o    (m_axi_arprot_o),
      .m_axi_arqos_o     (m_axi_arqos_o),
      .m_axi_arvalid_o   (m_axi_arvalid_o),
      .m_axi_arready_i   (m_axi_arready_i),
      .m_axi_rid_i       (m_axi_rid_i),
      .m_axi_rdata_i     (m_axi_rdata_i),
      .m_axi_rresp_i     (m_axi_rresp_i),
      .m_axi_rlast_i     (m_axi_rlast_i),
      .m_axi_rvalid_i    (m_axi_rvalid_i),
      .m_axi_rready_o    (m_axi_rready_o)
  );

  // Hook CAS FSM memory beat handshake to active DMEM bridge
  assign amo_cas_mem_req_ready_c = wb_en_dmem_c ? wb_dmem_req_ready : axi_dmem_req_ready;
  assign amo_cas_mem_rsp_valid_c = amo_cas_busy_c && (wb_en_dmem_c ? wb_dmem_rsp_valid : axi_dmem_rsp_valid);
  assign amo_cas_mem_rsp_c.rdata = wb_en_dmem_c ? wb_dmem_rsp_rdata : axi_dmem_rsp_rdata;
  assign amo_cas_mem_rsp_c.fault = wb_en_dmem_c ? wb_dmem_rsp_fault : axi_dmem_rsp_fault;

  // ------------------------------------------------ Sequential Control State
  always_ff @(posedge clk_i) begin : ff_macro_ctrl
    if (rst_sync_c) begin
      irq_mie_q          <= 64'd0;
      irq_mideleg_q      <= 64'd0;
      irq_mstatus_mie_q  <= 1'b0;
      irq_mstatus_sie_q  <= 1'b0;
      irq_priv_q         <= 2'd3;
      rob_head_q         <= '0;
      amo_exp_q          <= 64'd0;
      alu_req_valid_q    <= 1'b0;
      alu_a_q            <= 64'd0;
      alu_b_q            <= 64'd0;
      alu_op_q           <= 6'd0;
      alu_ext_valid_q    <= 1'b0;
      alu_ext_op_q       <= 5'd0;
      alu_cin_q          <= 1'b0;
      alu_flag_sz_q      <= 2'd3;
      alu_rsp_valid_q    <= 1'b0;
      alu_rsp_data_q     <= 64'd0;
      alu_rsp_zero_q     <= 1'b0;
      chim_cbc_inv_ack_q <= 1'b0;
      chim_cfg_digest_q  <= 64'd0;
    end else begin
      chim_cbc_inv_ack_q <= chimera_cbc_inv_o;

      // Capture Chimera downstream config writes into observability digest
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

      // Registered ALU 2-stage pipeline (input capture -> mosaic_alu -> output capture)
      if (core_cmd_valid_i && (core_cmd_target_i == TGT_ALU)) begin
        alu_req_valid_q <= 1'b1;
        alu_a_q         <= core_cmd_addr_i;
        alu_b_q         <= core_cmd_wdata_i;
        alu_op_q        <= core_cmd_op_i;
        alu_ext_valid_q <= core_cmd_we_i;
        alu_ext_op_q    <= core_cmd_meta_i[4:0];
        alu_cin_q       <= core_cmd_meta_i[5];
        alu_flag_sz_q   <= core_cmd_meta_i[7:6];
      end else begin
        alu_req_valid_q <= 1'b0;
      end

      if (alu_req_valid_q) begin
        alu_rsp_valid_q <= 1'b1;
        alu_rsp_data_q  <= alu_res_c;
        alu_rsp_zero_q  <= alu_zero_c;
      end else if (core_rsp_ready_i) begin
        alu_rsp_valid_q <= 1'b0;
      end

      // AMO expected operand latch (`TGT_AMO` with op[5:4] == 2'b11)
      if (amo_cmd_c && core_cmd_op_i[5] && core_cmd_op_i[4]) begin
        amo_exp_q <= core_cmd_wdata_i;
      end

      // Ztso ROB head update (`TGT_ZTSO` with op[1:0] == 2'b11)
      if (ztso_cmd_c && (core_cmd_op_i[1:0] == 2'd3)) begin
        rob_head_q <= core_cmd_meta_i[ROB_W-1:0];
      end

      // Interrupt CSR controls
      if (core_cmd_valid_i && (core_cmd_target_i == TGT_IRQCSR) && core_cmd_we_i) begin
        case (core_cmd_op_i[1:0])
          2'd0: irq_mie_q     <= core_cmd_wdata_i;
          2'd1: irq_mideleg_q <= core_cmd_wdata_i;
          2'd2: begin
            irq_mstatus_mie_q <= core_cmd_wdata_i[0];
            irq_mstatus_sie_q <= core_cmd_wdata_i[1];
            irq_priv_q        <= core_cmd_wdata_i[3:2];
          end
          default: ;
        endcase
      end
    end
  end

  // ----------------------------------------- Native Command Ready & Response
  always_comb begin : comb_cmd_ready
    unique case (core_cmd_target_i)
      TGT_IMEM:    core_cmd_ready_o = wb_en_imem_c ? wb_imem_req_ready : axi_imem_req_ready;
      TGT_DMEM:    core_cmd_ready_o = !dmem_src_cas_c && (wb_en_dmem_c ? wb_dmem_req_ready : axi_dmem_req_ready);
      TGT_AMO:     core_cmd_ready_o = core_cmd_op_i[5] ? amo_cas_req_ready_c : !amo_busy_c;
      TGT_ALU:     core_cmd_ready_o = 1'b1;
      TGT_CHIMCFG: core_cmd_ready_o = chim_cfg_ready;
      TGT_CHIMCMD: core_cmd_ready_o = chim_xcmd_ready;
      TGT_ZTSO:    core_cmd_ready_o = 1'b1;
      TGT_IRQCSR:  core_cmd_ready_o = 1'b1;
    endcase
  end

  logic [63:0] telemetry_word_c;
  assign telemetry_word_c = chim_cfg_digest_q ^
                            {chim_active_hash, chim_active_caps} ^
                            {chim_act_ctr, chim_rej_ctr} ^
                            {28'd0, chim_staged_v2_flags, chim_staged_caps} ^
                            {irq_ctr_c, irq_halt_ctr_c, irq_wake_ctr_c, irq_spur_ctr_c,
                             16'd0, ztso_tracked_valid} ^
                            amo_operand_c ^ irq_mip_c;

  logic [15:0] status_meta_c;
  assign status_meta_c = {
      amo_cas_lock_c, amo_cas_busy_c, amo_atomic_valid_c, amo_match_c,
      amo_is_amo_c, amo_is_cas_c, amo_is_lr_c, amo_is_sc_c,
      amo_held_is_amo_c, amo_held_is_sc_c, amo_aq_c, amo_rl_c,
      chim_entered, chim_inv_acked, chim_pack_req_ztso, alu_rsp_zero_q
  };

  logic [15:0] amo_id_fold_c;
  assign amo_id_fold_c = {amo_cas_id_c[7:0], amo_atomic_id_c[7:0]} ^
                         {13'd0, ^amo_cas_id_c[UOP_ID_W-1:8],
                                 ^amo_atomic_id_c[UOP_ID_W-1:8],
                                 ^amo_cas_rsp_c.id};

  always_comb begin : comb_rsp_mux
    core_rsp_valid_o = 1'b0;
    core_rsp_fault_o = 1'b0;
    core_rsp_data_o  = telemetry_word_c;
    core_rsp_meta_o  = status_meta_c ^
                       {6'd0, chim_staged_state, chim_xcmd_ok, chim_xcmd_reject,
                        chim_cfg_reject, amo_op_c};

    if (amo_cas_rsp_valid_c) begin
      core_rsp_valid_o = 1'b1;
      core_rsp_fault_o = amo_cas_rsp_c.fault;
      core_rsp_data_o  = amo_cas_rsp_c.fault ? (amo_cas_rsp_c.cause ^ amo_cas_rsp_c.tval)
                                             : amo_cas_rsp_c.data;
      core_rsp_meta_o  = status_meta_c ^ amo_id_fold_c;
    end else if (wb_dmem_rsp_valid && !amo_cas_busy_c) begin
      core_rsp_valid_o = 1'b1;
      core_rsp_fault_o = wb_dmem_rsp_fault;
      core_rsp_data_o  = wb_dmem_rsp_rdata;
      core_rsp_meta_o  = {13'd0, TGT_DMEM};
    end else if (axi_dmem_rsp_valid && !amo_cas_busy_c) begin
      core_rsp_valid_o = 1'b1;
      core_rsp_fault_o = axi_dmem_rsp_fault;
      core_rsp_data_o  = axi_dmem_rsp_rdata;
      core_rsp_meta_o  = {12'd1, 1'b0, TGT_DMEM};
    end else if (wb_imem_rsp_valid) begin
      core_rsp_valid_o = 1'b1;
      core_rsp_fault_o = wb_imem_rsp_fault;
      core_rsp_data_o  = wb_imem_rsp_rdata;
      core_rsp_meta_o  = {4'd0, wb_imem_rsp_len, wb_imem_rsp_epoch, wb_imem_rsp_id};
    end else if (axi_imem_rsp_valid) begin
      core_rsp_valid_o = 1'b1;
      core_rsp_fault_o = axi_imem_rsp_fault;
      core_rsp_data_o  = axi_imem_rsp_rdata;
      core_rsp_meta_o  = {4'd1, axi_imem_rsp_len, axi_imem_rsp_epoch, axi_imem_rsp_id};
    end else if (alu_rsp_valid_q) begin
      core_rsp_valid_o = 1'b1;
      core_rsp_fault_o = 1'b0;
      core_rsp_data_o  = alu_rsp_data_q;
      core_rsp_meta_o  = status_meta_c;
    end
  end

endmodule : w4_chimera_mpu_bus_macro

`default_nettype wire
`endif // W4_CHIMERA_MPU_BUS_MACRO_SV_
