// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w1_mosaic_mcu_wb_top.sv -- Dual-Core Verilator Verification Harness:
//   1. DUT: `w1_mosaic_mcu_wb_macro` (5-stage canonical RV64IM+Zicsr MCU +
//      64-bit Wishbone B4 Master + Chimera v2 Ctrl + CLINT/PLIC IRQ)
//   2. REF: Canonical `rtl/core/backend/mosaic_bringup_core.sv` (ISA golden model)
// ============================================================================

`default_nettype none

module tb_w1_mosaic_mcu_wb_top (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic [63:0] reset_vector_i,

    // DUT Wishbone B4 Master Bus
    output logic        wb_cyc_o,
    output logic        wb_stb_o,
    output logic        wb_we_o,
    output logic [63:0] wb_adr_o,
    output logic [63:0] wb_dat_o,
    output logic [7:0]  wb_sel_o,
    output logic        wb_lock_o,
    input  logic        wb_stall_i,
    input  logic        wb_ack_i,
    input  logic        wb_err_i,
    input  logic [63:0] wb_dat_i,

    // DUT Chimera v2 Port
    input  logic        chimera_cfg_valid_i,
    output logic        chimera_cfg_ready_o,
    input  logic [1:0]  chimera_cfg_op_i,
    input  logic [9:0]  chimera_cfg_idx_i,
    input  logic [2:0]  chimera_cfg_subword_i,
    input  logic [63:0] chimera_cfg_data_i,
    input  logic        chimera_xcmd_valid_i,
    output logic        chimera_xcmd_ready_o,
    input  logic [2:0]  chimera_xcmd_op_i,
    output logic        chimera_xcmd_ok_o,
    output logic        chimera_xcmd_reject_o,
    output logic        chimera_active_o,
    output logic [2:0]  chimera_pack_state_o,
    output logic [7:0]  chimera_epoch_o,
    output logic        chimera_v2_emit_o,
    output logic        chimera_stack_rat_en_o,
    output logic        chimera_linmem_guard_en_o,
    output logic        ztso_en_o,

    // DUT IRQ
    input  logic        irq_msip_i,
    input  logic        irq_mtip_i,
    input  logic        irq_meip_i,
    output logic        irq_valid_o,
    output logic        wfi_halt_o,

    // DUT Architectural Retire Tap
    output logic        dut_evt_valid_o,
    output logic        dut_evt_trap_o,
    output logic [63:0] dut_evt_pc_o,
    output logic [31:0] dut_evt_insn_o,
    output logic        dut_evt_rd_we_o,
    output logic [4:0]  dut_evt_rd_o,
    output logic [63:0] dut_evt_rd_val_o,
    output logic [7:0]  dut_evt_cause_o,
    output logic [31:0] dut_commit_ctr_o,

    // REF (`mosaic_bringup_core`) Memory & Retire Tap
    input  logic        ref_rst_i,
    output logic        ref_if_req_o,
    output logic [63:0] ref_if_addr_o,
    input  logic        ref_if_ack_i,
    input  logic [31:0] ref_if_rdata_i,
    input  logic        ref_if_fault_i,
    output logic        ref_dm_req_o,
    output logic        ref_dm_we_o,
    output logic [63:0] ref_dm_addr_o,
    output logic [2:0]  ref_dm_size_o,
    output logic [63:0] ref_dm_wdata_o,
    input  logic        ref_dm_ack_i,
    input  logic [63:0] ref_dm_rdata_i,
    input  logic        ref_dm_fault_i,

    output logic        ref_evt_valid_o,
    output logic        ref_evt_trap_o,
    output logic [63:0] ref_evt_pc_o,
    output logic [31:0] ref_evt_insn_o,
    output logic        ref_evt_rd_we_o,
    output logic [4:0]  ref_evt_rd_o,
    output logic [63:0] ref_evt_rd_val_o,
    output logic [63:0] ref_evt_cause_o
);

  /* verilator lint_off UNUSEDSIGNAL */
  logic        unused_rst_sync;
  logic        unused_freeze, unused_cbc_inv;
  logic [7:0]  unused_fault_code;
  logic [2:0]  unused_irq_pend;
  logic [31:0] unused_cyc, unused_pid;
  logic [1:0]  unused_sku;
  logic [2:0]  unused_node;
  /* verilator lint_on UNUSEDSIGNAL */

  w1_mosaic_mcu_wb_macro u_dut (
      .clk_i                     (clk_i),
      .rst_ni                    (rst_ni),
      .rst_sync_o                (unused_rst_sync),
      .reset_vector_i            (reset_vector_i),
      .wb_cyc_o                  (wb_cyc_o),
      .wb_stb_o                  (wb_stb_o),
      .wb_we_o                   (wb_we_o),
      .wb_adr_o                  (wb_adr_o),
      .wb_dat_o                  (wb_dat_o),
      .wb_sel_o                  (wb_sel_o),
      .wb_lock_o                 (wb_lock_o),
      .wb_stall_i                (wb_stall_i),
      .wb_ack_i                  (wb_ack_i),
      .wb_err_i                  (wb_err_i),
      .wb_dat_i                  (wb_dat_i),
      .chimera_cfg_valid_i       (chimera_cfg_valid_i),
      .chimera_cfg_ready_o       (chimera_cfg_ready_o),
      .chimera_cfg_op_i          (chimera_cfg_op_i),
      .chimera_cfg_idx_i         (chimera_cfg_idx_i),
      .chimera_cfg_subword_i     (chimera_cfg_subword_i),
      .chimera_cfg_data_i        (chimera_cfg_data_i),
      .chimera_xcmd_valid_i      (chimera_xcmd_valid_i),
      .chimera_xcmd_ready_o      (chimera_xcmd_ready_o),
      .chimera_xcmd_op_i         (chimera_xcmd_op_i),
      .chimera_xcmd_ok_o         (chimera_xcmd_ok_o),
      .chimera_xcmd_reject_o     (chimera_xcmd_reject_o),
      .chimera_active_o          (chimera_active_o),
      .chimera_pack_state_o      (chimera_pack_state_o),
      .chimera_epoch_o           (chimera_epoch_o),
      .chimera_v2_emit_o         (chimera_v2_emit_o),
      .chimera_stack_rat_en_o    (chimera_stack_rat_en_o),
      .chimera_linmem_guard_en_o (chimera_linmem_guard_en_o),
      .chimera_freeze_o          (unused_freeze),
      .chimera_cbc_inv_o         (unused_cbc_inv),
      .chimera_fault_code_o      (unused_fault_code),
      .ztso_en_o                 (ztso_en_o),
      .irq_msip_i                (irq_msip_i),
      .irq_mtip_i                (irq_mtip_i),
      .irq_meip_i                (irq_meip_i),
      .irq_seip_i                (1'b0),
      .irq_valid_o               (irq_valid_o),
      .irq_pending_o             (unused_irq_pend),
      .wfi_halt_o                (wfi_halt_o),
      .evt_valid_o               (dut_evt_valid_o),
      .evt_trap_o                (dut_evt_trap_o),
      .evt_pc_o                  (dut_evt_pc_o),
      .evt_insn_o                (dut_evt_insn_o),
      .evt_rd_we_o               (dut_evt_rd_we_o),
      .evt_rd_o                  (dut_evt_rd_o),
      .evt_rd_val_o              (dut_evt_rd_val_o),
      .evt_cause_o               (dut_evt_cause_o),
      .dbg_commit_ctr_o          (dut_commit_ctr_o),
      .dbg_cycle_ctr_o           (unused_cyc),
      .product_id_o              (unused_pid),
      .product_sku_o             (unused_sku),
      .product_node_o            (unused_node)
  );

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_bringup_core u_ref (
      .clk_i            (clk_i),
      .rst_i            (ref_rst_i),
      .reset_vector_i   (reset_vector_i),
      .ifetch_req_o     (ref_if_req_o),
      .ifetch_addr_o    (ref_if_addr_o),
      .ifetch_ack_i     (ref_if_ack_i),
      .ifetch_rdata_i   (ref_if_rdata_i),
      .ifetch_fault_i   (ref_if_fault_i),
      .dmem_req_o       (ref_dm_req_o),
      .dmem_we_o        (ref_dm_we_o),
      .dmem_addr_o      (ref_dm_addr_o),
      .dmem_size_o      (ref_dm_size_o),
      .dmem_wdata_o     (ref_dm_wdata_o),
      .dmem_ack_i       (ref_dm_ack_i),
      .dmem_rdata_i     (ref_dm_rdata_i),
      .dmem_fault_i     (ref_dm_fault_i),
      .evt_valid_o      (ref_evt_valid_o),
      .evt_trap_o       (ref_evt_trap_o),
      .evt_pc_o         (ref_evt_pc_o),
      .evt_next_pc_o    (),
      .evt_insn_o       (ref_evt_insn_o),
      .evt_has_rd_o     (ref_evt_rd_we_o),
      .evt_rd_o         (ref_evt_rd_o),
      .evt_rd_value_o   (ref_evt_rd_val_o),
      .evt_cause_o      (ref_evt_cause_o),
      .evt_tval_o       (),
      .evt_epc_o        (),
      .evt_is_store_o   (),
      .evt_store_addr_o (),
      .evt_store_data_o (),
      .evt_store_size_o (),
      .dbg_csr_addr_i   (12'd0),
      .dbg_csr_data_o   (),
      .dbg_pc_o         (),
      .dbg_state_o      ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule : tb_w1_mosaic_mcu_wb_top

`default_nettype wire
