// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_chimera_v2_complex_top.sv -- Core-Integrated MosaicRV W4-Chimera-MPU +
// Project Chimera v2 Programmable Frontend Complex (Wave 16A-2).
//
// Zero duplicated core or frontend RTL: directly wraps canonical
// `w4_chimera_mpu_top` (`mosaic_core` + `mosaic_ztso_snoop`) and canonical
// `mosaic_chimera_v2_fe` (`ctrl` + `cbc/DuC` + `parsevm` + `emitter` + `C-Stack`)
// with three live hardware coherency & control couplings:
//   1. Zero-overhead native RVA23 path (`mode_key == 8'd0`): `mosaic_chimera_v2_fe`
//      remains bypassed (`native_bypass_o == 1`) with `fe_ztso_en == 0`.
//   2. Dynamic Per-Pack Ztso coupling: entering a TSO-requiring Chimera v2 pack
//      (`wasm_core_v1`, `dbt_tso_assist_v1`) dynamically asserts `ztso_force_en_i`
//      on `w4_chimera_mpu_top`'s live `mosaic_ztso_snoop` engine; leaving or
//      switching to `ebpf_core_v1` / native RVA23 restores RVWMO (`0%` overhead).
//   3. Bidirectional Coherent SMC Invalidation: host RV64 store/AMO broadcasts
//      (`coh_wr_valid_o`/`coh_wr_addr_o`) and external snoops feed directly into
//      `mosaic_chimera_v2_fe.coh_inv_valid_i`/`coh_inv_addr_i` to invalidate
//      stale `Chimera-DuC` superblocks automatically on self-modifying code.
//   4. 64-bit MMIO Control & Dispatch Window (`CHIMERA_MMIO_BASE = 0x0200_0800`,
//      2 KiB inside canonical CLINT/device PMA) intercepted on `dmem` (zero added cycles on RAM accesses).
// ============================================================================

`ifndef W4_CHIMERA_V2_COMPLEX_TOP_SV_
`define W4_CHIMERA_V2_COMPLEX_TOP_SV_

`default_nettype none

`include "w4_chimera_mpu_top.sv"

module w4_chimera_v2_complex_top #(
    parameter int unsigned                HART_ID           = 0,
    parameter logic [63:0]                RESET_PC          = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter w4_chimera_mpu_pkg::w4_sku_e  SKU             = w4_chimera_mpu_pkg::W4_DEFAULT_SKU,
    parameter w4_chimera_mpu_pkg::w4_node_e NODE            = w4_chimera_mpu_pkg::NODE_NANGATE45,
    parameter logic [63:0]                CHIMERA_MMIO_BASE = 64'h0000_0000_0200_0800,
    localparam int unsigned XLEN          = mosaic_cfg_pkg::MOSAIC_XLEN,
    localparam int unsigned FETCH_N       = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING,
    localparam int unsigned REQ_ID_W      = (FETCH_N <= 1) ? 1 : $clog2(FETCH_N),
    localparam int unsigned ROB_N         = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned EPOCH_W       = (ROB_N <= 1) ? 2 : ($clog2(ROB_N) + 1)
) (
    input  logic                          clk_i,
    input  logic                          rst_ni,
    output logic                          rst_sync_o,

    // Runtime core controls
    input  logic                          cache_en_i,
    input  logic                          fab_dyn_i,
    input  logic [1:0]                    fab_sched_mode_i,
    input  logic                          fe_bpu_en_i,
    input  logic                          fe_fast_fetch_en_i,
    input  logic                          ztso_force_en_i,

    // Native Instruction Master Bus
    output logic                          imem_req_valid_o,
    input  logic                          imem_req_ready_i,
    output logic [XLEN-1:0]               imem_req_addr_o,
    output logic [2:0]                    imem_req_size_o,
    output logic [REQ_ID_W-1:0]           imem_req_id_o,
    output logic [EPOCH_W-1:0]            imem_req_epoch_o,
    input  logic                          imem_rsp_valid_i,
    output logic                          imem_rsp_ready_o,
    input  logic [XLEN-1:0]               imem_rsp_rdata_i,
    input  logic                          imem_rsp_fault_i,
    input  logic [REQ_ID_W-1:0]           imem_rsp_id_i,
    input  logic [EPOCH_W-1:0]            imem_rsp_epoch_i,
    input  logic [2:0]                    imem_rsp_len_i,

    // External Data Master Bus (non-MMIO traffic)
    output logic                          dmem_req_valid_o,
    input  logic                          dmem_req_ready_i,
    output logic                          dmem_req_we_o,
    output logic [XLEN-1:0]               dmem_req_addr_o,
    output logic [2:0]                    dmem_req_size_o,
    output logic [7:0]                    dmem_req_wstrb_o,
    output logic [XLEN-1:0]               dmem_req_wdata_o,
    output logic                          dmem_req_amo_o,
    output logic [3:0]                    dmem_req_amo_op_o,
    output logic                          dmem_req_aq_o,
    output logic                          dmem_req_rl_o,
    input  logic                          dmem_rsp_valid_i,
    output logic                          dmem_rsp_ready_o,
    input  logic [XLEN-1:0]               dmem_rsp_rdata_i,
    input  logic                          dmem_rsp_fault_i,

    // External snoop & interrupts
    input  logic                          snoop_inv_valid_i,
    input  logic                          snoop_inv_all_i,
    input  logic [XLEN-1:0]               snoop_inv_pa_i,
    input  logic                          irq_msip_i,
    input  logic                          irq_mtip_i,
    input  logic                          irq_meip_i,
    input  logic                          irq_seip_i,
    input  logic [XLEN-1:0]               mtime_i,

    // Core + Chimera v2 combined telemetry
    output logic                          ztso_en_o,
    output logic                          fe_ztso_en_o,
    output logic                          fe_native_bypass_o,
    output logic [31:0]                   fe_active_pack_hash_o,
    output logic [7:0]                    fe_decode_epoch_o,
    output logic [31:0]                   fe_duc_hit_ctr_o,
    output logic [31:0]                   fe_duc_inv_ctr_o,
    output logic [31:0]                   fe_emit_uop_ctr_o,
    output logic [31:0]                   fe_oob_trap_ctr_o,
    output logic [31:0]                   commit_ctr_o,
    output logic [31:0]                   cycle_ctr_o,
    output logic                          trap_valid_o,
    output logic [XLEN-1:0]               trap_cause_o,
    output logic [XLEN-1:0]               trap_epc_o,
    output logic                          geom_sku_match_o
);

  localparam logic [31:0] HW_CAPS_V2_FULL = 32'h000F_FFFF;

  // ------------------------------------------------ Core <-> MMIO Splitter
  logic                core_dmem_req_valid;
  logic                core_dmem_req_ready;
  logic                core_dmem_req_we;
  logic [XLEN-1:0]     core_dmem_req_addr;
  logic [2:0]          core_dmem_req_size;
  logic [7:0]          core_dmem_req_wstrb;
  logic [XLEN-1:0]     core_dmem_req_wdata;
  logic                core_dmem_req_amo;
  logic [3:0]          core_dmem_req_amo_op;
  logic                core_dmem_req_aq;
  logic                core_dmem_req_rl;
  logic                core_dmem_rsp_valid;
  logic                core_dmem_rsp_ready;
  logic [XLEN-1:0]     core_dmem_rsp_rdata;
  logic                core_dmem_rsp_fault;

  logic                core_coh_wr_valid;
  logic [XLEN-1:0]     core_coh_wr_addr;
  logic [3:0]          core_coh_wr_bytes;
  logic                core_coh_wr_all;

  logic                mmio_sel_c;
  logic                mmio_rsp_valid_q;
  logic [63:0]         mmio_rsp_rdata_q;
  logic                mmio_fire_c;
  logic [4:0]          mmio_reg_c;

  assign mmio_sel_c  = (core_dmem_req_addr[63:11] == CHIMERA_MMIO_BASE[63:11]);
  assign mmio_fire_c = core_dmem_req_valid && mmio_sel_c && !mmio_rsp_valid_q;
  assign mmio_reg_c  = core_dmem_req_addr[7:3];

  // External dmem pass-through (0 extra latency for normal RAM!)
  assign dmem_req_valid_o  = core_dmem_req_valid && !mmio_sel_c;
  assign dmem_req_we_o     = core_dmem_req_we;
  assign dmem_req_addr_o   = core_dmem_req_addr;
  assign dmem_req_size_o   = core_dmem_req_size;
  assign dmem_req_wstrb_o  = core_dmem_req_wstrb;
  assign dmem_req_wdata_o  = core_dmem_req_wdata;
  assign dmem_req_amo_o    = core_dmem_req_amo;
  assign dmem_req_amo_op_o = core_dmem_req_amo_op;
  assign dmem_req_aq_o     = core_dmem_req_aq;
  assign dmem_req_rl_o     = core_dmem_req_rl;

  assign core_dmem_req_ready = mmio_sel_c ? !mmio_rsp_valid_q : dmem_req_ready_i;
  assign core_dmem_rsp_valid = mmio_rsp_valid_q ? 1'b1 : dmem_rsp_valid_i;
  assign core_dmem_rsp_rdata = mmio_rsp_valid_q ? mmio_rsp_rdata_q : dmem_rsp_rdata_i;
  assign core_dmem_rsp_fault = mmio_rsp_valid_q ? 1'b0 : dmem_rsp_fault_i;
  assign dmem_rsp_ready_o    = !mmio_rsp_valid_q && core_dmem_rsp_ready;

  // ------------------------------------------------ Chimera v2 MMIO Registers
  logic        rst_n_c;
  assign rst_n_c = !rst_sync_o;

  logic [7:0]  mode_key_q;
  logic [2:0]  cfg_op_q;
  logic [9:0]  cfg_idx_q;
  logic [2:0]  cfg_sw_q;
  logic [63:0] linmem_base_q;
  logic [63:0] linmem_limit_q;
  logic [63:0] fetch_pc_q;
  logic [63:0] fetch_lo_q;
  logic [63:0] fetch_hi_q;
  logic [63:0] fetch_linmem_q;
  logic [4:0]  fetch_vbytes_q;
  logic        fetch_bflush_q;
  logic        fetch_exec_ok_q;
  logic [43:0] fetch_ppage_q;

  // One-cycle command pulses & live fetch hold
  logic        xcmd_valid_q;
  logic [2:0]  xcmd_op_q;
  logic        cfg_valid_q;
  logic [63:0] cfg_data_q;
  logic        linmem_we_q;
  logic        linmem_en_cmd_q;
  logic        fe_flush_q;
  logic        fe_fence_i_q;
  logic        fetch_pending_q;

  // Latched response observability
  logic        xcmd_ok_lat_q;
  logic        xcmd_rej_lat_q;
  logic [7:0]  xcmd_fault_lat_q;
  logic        oob_trap_lat_q;
  logic        trap_valid_lat_q;
  logic [7:0]  trap_code_lat_q;
  logic [3:0]  emit_valid_lat_q;
  logic [63:0] emit_meta0_lat_q;
  logic [63:0] emit_imm0_lat_q;

  // Wave 20A ARCH-P0-14: Inline Chimera v2.5 + Uop-Bridge controls & telemetry
  localparam bit SKU_IS_130NM = (SKU == w4_chimera_mpu_pkg::SKU_130NM);
  localparam int unsigned DEC_W     = mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH;
  localparam int unsigned GRP_CNT_W = (DEC_W <= 1) ? 1 : $clog2(DEC_W + 1);
  localparam int unsigned CTL_W     = $bits(mosaic_pkg::decode_ctl_t);

  logic [3:0]  uoc_way_lock_mask_q;
  logic        inline_inj_en_q;
  logic        uoc_mode_en_q;
  logic [31:0] fe_duc_inv_ctr_q;
  logic [31:0] fe_oob_trap_ctr_q;

  assign fe_duc_inv_ctr_o  = fe_duc_inv_ctr_q;
  assign fe_oob_trap_ctr_o = fe_oob_trap_ctr_q;

  // Chimera v2.5 FE + Uop-Bridge wires
  logic        fe_fetch_ready_w;
  logic        fe_xcmd_ok_w;
  logic        fe_xcmd_rej_w;
  logic [7:0]  fe_xcmd_fault_w;
  logic [3:0]  fe_emit_valid_w;
  logic [11:0] fe_emit_class_w;
  logic [7:0]  fe_emit_domain_w;
  logic [23:0] fe_emit_rd_w;
  logic [23:0] fe_emit_rs1_w;
  logic [23:0] fe_emit_rs2_w;
  logic [23:0] fe_emit_rs3_w;
  logic [255:0] fe_emit_imm_w;
  logic [255:0] fe_emit_pc_w;
  logic [23:0] fe_emit_op_w;
  logic [11:0] fe_emit_mem_size_w;
  logic [11:0] fe_emit_aux_w;
  logic [3:0]  fe_emit_use_imm_w;
  logic [3:0]  fe_emit_is_amo_w;
  logic [3:0]  fe_emit_amo_aq_w;
  logic [3:0]  fe_emit_amo_rl_w;
  logic [3:0]  fe_emit_ztso_w;
  logic [3:0]  fe_emit_is_linmem_w;
  logic [3:0]  fe_emit_bounds_ok_w;
  logic [3:0]  fe_emit_is_ext_alu_w;
  logic [3:0]  fe_emit_wr_aux6_w;
  logic [3:0]  fe_emit_rd_aux6_w;
  logic [3:0]  fe_emit_op_flag0_w;
  logic [3:0]  fe_emit_op_flag1_w;
  logic [3:0]  fe_emit_sys_int_w;
  logic [2:0]  fe_pack_state_w;
  logic [2:0]  fe_staged_state_w;
  logic        fe_active_valid_w;
  logic        fe_entered_w;
  logic        fe_chimera_ztso_req_w;
  logic        fe_oob_trap_w;
  logic        fe_trap_valid_w;
  logic [7:0]  fe_trap_code_w;
  logic [63:0] fe_trap_pc_w;
  logic [4:0]  fe_sp_depth_w;
  logic [31:0] fe_guest_op_ctr_w;
  logic [31:0] fe_fold_ctr_w;

  assign fe_xcmd_rej_w     = xcmd_valid_q && !fe_xcmd_ok_w;
  assign fe_xcmd_fault_w   = fe_trap_code_w;
  assign fe_active_valid_w = (fe_pack_state_w == 3'd3);
  assign fe_staged_state_w = fe_pack_state_w;

  logic                 br_inj_en_w;
  logic                 br_inj_valid_w;
  logic [GRP_CNT_W-1:0] br_inj_count_w;
  logic [DEC_W*XLEN-1:0] br_inj_pc_w;
  logic [DEC_W*CTL_W-1:0] br_inj_ctl_w;
  logic [DEC_W*3-1:0]   br_inj_len_w;
  logic [DEC_W*32-1:0]  br_inj_bits_w;
  logic                 br_emit_ready_w;
  logic                 core_inj_ready_w;

  // Coherent SMC snoop into Chimera-DuC:
  // Host RV64 store/AMO (outside MMIO window) OR external snoop invalidates DuC page!
  logic        fe_coh_inv_valid_c;
  logic [63:0] fe_coh_inv_addr_c;
  assign fe_coh_inv_valid_c = (core_coh_wr_valid && (core_coh_wr_addr[63:11] != CHIMERA_MMIO_BASE[63:11])) ||
                              snoop_inv_valid_i;
  assign fe_coh_inv_addr_c  = core_coh_wr_valid ? core_coh_wr_addr : snoop_inv_pa_i;

  // MMIO read mux
  logic [63:0] mmio_rd_data_c;
  always_comb begin : comb_mmio_rd
    mmio_rd_data_c = 64'd0;
    case (mmio_reg_c)
      5'h00: mmio_rd_data_c = {32'd0, fe_active_pack_hash_o};
      5'h01: mmio_rd_data_c = {
        15'd0,
        fe_sp_depth_w,
        fe_fetch_ready_w,
        fe_native_bypass_o,
        xcmd_rej_lat_q,
        xcmd_ok_lat_q,
        xcmd_fault_lat_q,
        trap_code_lat_q,
        fe_decode_epoch_o,
        emit_valid_lat_q,
        trap_valid_lat_q,
        oob_trap_lat_q,
        ztso_en_o,
        fe_ztso_en_o,
        fe_entered_w,
        fe_active_valid_w,
        fe_staged_state_w,
        fe_pack_state_w
      };
      5'h02: mmio_rd_data_c = {48'd0, cfg_sw_q, cfg_idx_q, cfg_op_q};
      5'h04: mmio_rd_data_c = {56'd0, mode_key_q};
      5'h05: mmio_rd_data_c = linmem_base_q;
      5'h06: mmio_rd_data_c = linmem_limit_q;
      5'h07: mmio_rd_data_c = fetch_pc_q;
      5'h0C: mmio_rd_data_c = emit_meta0_lat_q;
      5'h0D: mmio_rd_data_c = emit_imm0_lat_q;
      5'h0E: mmio_rd_data_c = {fe_duc_inv_ctr_o, fe_duc_hit_ctr_o};
      5'h0F: mmio_rd_data_c = {fe_oob_trap_ctr_o, fe_emit_uop_ctr_o};
      5'h10: mmio_rd_data_c = {fe_fold_ctr_w, fe_guest_op_ctr_w};
      default: mmio_rd_data_c = 64'd0;
    endcase
  end

  always_ff @(posedge clk_i) begin : ff_mmio
    if (rst_sync_o) begin
      mmio_rsp_valid_q <= 1'b0;
      mmio_rsp_rdata_q <= 64'd0;
      mode_key_q       <= 8'd0;
      cfg_op_q         <= 3'd0;
      cfg_idx_q        <= 10'd0;
      cfg_sw_q         <= 3'd0;
      linmem_base_q    <= 64'd0;
      linmem_limit_q   <= 64'd0;
      fetch_pc_q       <= 64'd0;
      fetch_lo_q       <= 64'd0;
      fetch_hi_q       <= 64'd0;
      fetch_linmem_q   <= 64'd0;
      fetch_vbytes_q   <= 5'd0;
      fetch_bflush_q   <= 1'b0;
      fetch_exec_ok_q  <= 1'b1;
      fetch_ppage_q    <= 44'd0;
      xcmd_valid_q     <= 1'b0;
      xcmd_op_q        <= 3'd0;
      cfg_valid_q      <= 1'b0;
      cfg_data_q       <= 64'd0;
      linmem_we_q      <= 1'b0;
      linmem_en_cmd_q  <= 1'b0;
      fe_flush_q       <= 1'b0;
      fe_fence_i_q     <= 1'b0;
      fetch_pending_q  <= 1'b0;
      xcmd_ok_lat_q    <= 1'b0;
      xcmd_rej_lat_q   <= 1'b0;
      xcmd_fault_lat_q <= 8'd0;
      oob_trap_lat_q   <= 1'b0;
      trap_valid_lat_q <= 1'b0;
      trap_code_lat_q  <= 8'd0;
      emit_valid_lat_q <= 4'd0;
      emit_meta0_lat_q <= 64'd0;
      emit_imm0_lat_q  <= 64'd0;
      uoc_way_lock_mask_q <= 4'd0;
      inline_inj_en_q  <= 1'b0;
      uoc_mode_en_q    <= 1'b0;
      fe_duc_inv_ctr_q <= 32'd0;
      fe_oob_trap_ctr_q <= 32'd0;
    end else begin
      if (fe_coh_inv_valid_c && !fe_native_bypass_o) begin
        fe_duc_inv_ctr_q <= fe_duc_inv_ctr_q + 32'd1;
      end
      if (fe_oob_trap_w) begin
        fe_oob_trap_ctr_q <= fe_oob_trap_ctr_q + 32'd1;
      end
      xcmd_valid_q <= 1'b0;
      cfg_valid_q  <= 1'b0;
      linmem_we_q  <= 1'b0;
      fe_flush_q   <= 1'b0;
      fe_fence_i_q <= 1'b0;

      if (mmio_rsp_valid_q && core_dmem_rsp_ready) begin
        mmio_rsp_valid_q <= 1'b0;
      end

      if (fetch_pending_q && fe_fetch_ready_w) begin
        fetch_pending_q <= 1'b0;
      end

      if (fe_xcmd_ok_w || fe_xcmd_rej_w) begin
        xcmd_ok_lat_q    <= fe_xcmd_ok_w;
        xcmd_rej_lat_q   <= fe_xcmd_rej_w;
        xcmd_fault_lat_q <= fe_xcmd_fault_w;
      end

      if (fe_trap_valid_w || fe_oob_trap_w) begin
        oob_trap_lat_q   <= fe_oob_trap_w;
        trap_valid_lat_q <= fe_trap_valid_w;
        trap_code_lat_q  <= fe_trap_code_w;
      end

      if (|fe_emit_valid_w) begin
        emit_valid_lat_q <= fe_emit_valid_w;
        emit_meta0_lat_q <= {
          24'd0,
          fe_emit_valid_w,
          fe_emit_bounds_ok_w[0],
          fe_emit_is_linmem_w[0],
          fe_emit_ztso_w[0],
          fe_emit_wr_aux6_w[0],
          fe_emit_rd_aux6_w[0],
          fe_emit_use_imm_w[0],
          fe_emit_aux_w[2:0],
          fe_emit_class_w[2:0],
          fe_emit_op_w[5:0],
          fe_emit_rd_w[5:0],
          fe_emit_rs1_w[5:0],
          fe_emit_rs2_w[5:0]
        };
        emit_imm0_lat_q <= fe_emit_imm_w[63:0];
      end

      if (mmio_fire_c) begin
        mmio_rsp_valid_q <= 1'b1;
        mmio_rsp_rdata_q <= mmio_rd_data_c;
        if (core_dmem_req_we) begin
          case (mmio_reg_c)
            5'h00: begin
              xcmd_valid_q   <= 1'b1;
              xcmd_op_q      <= core_dmem_req_wdata[2:0];
              xcmd_ok_lat_q  <= 1'b0;
              xcmd_rej_lat_q <= 1'b0;
            end
            5'h02: begin
              cfg_op_q  <= core_dmem_req_wdata[2:0];
              cfg_idx_q <= core_dmem_req_wdata[12:3];
              cfg_sw_q  <= core_dmem_req_wdata[15:13];
            end
            5'h03: begin
              cfg_valid_q <= 1'b1;
              cfg_data_q  <= core_dmem_req_wdata;
            end
            5'h04: begin
              mode_key_q          <= core_dmem_req_wdata[7:0];
              fe_flush_q          <= core_dmem_req_wdata[8];
              fe_fence_i_q        <= core_dmem_req_wdata[9];
              uoc_way_lock_mask_q <= core_dmem_req_wdata[15:12];
              inline_inj_en_q     <= core_dmem_req_wdata[16];
              uoc_mode_en_q       <= core_dmem_req_wdata[17];
              if (core_dmem_req_wdata[8]) begin
                oob_trap_lat_q   <= 1'b0;
                trap_valid_lat_q <= 1'b0;
                trap_code_lat_q  <= 8'd0;
                emit_valid_lat_q <= 4'd0;
              end
            end
            5'h05: linmem_base_q <= core_dmem_req_wdata;
            5'h06: begin
              linmem_limit_q  <= core_dmem_req_wdata;
              linmem_we_q     <= 1'b1;
              linmem_en_cmd_q <= (core_dmem_req_wdata != 64'd0);
            end
            5'h07: fetch_pc_q     <= core_dmem_req_wdata;
            5'h08: fetch_lo_q     <= core_dmem_req_wdata;
            5'h09: fetch_hi_q     <= core_dmem_req_wdata;
            5'h0A: fetch_linmem_q <= core_dmem_req_wdata;
            5'h0B: begin
              fetch_vbytes_q   <= core_dmem_req_wdata[4:0];
              fetch_bflush_q   <= core_dmem_req_wdata[5];
              fetch_exec_ok_q  <= core_dmem_req_wdata[6];
              fetch_ppage_q    <= core_dmem_req_wdata[50:7];
              fetch_pending_q  <= 1'b1;
              oob_trap_lat_q   <= 1'b0;
              trap_valid_lat_q <= 1'b0;
              trap_code_lat_q  <= 8'd0;
              emit_valid_lat_q <= 4'd0;
            end
            default: ;
          endcase
        end
      end
    end
  end

  // ----------------------------------------- Canonical W4-Chimera-MPU Core Top
  /* verilator lint_off PINCONNECTEMPTY */
  w4_chimera_mpu_top #(
      .HART_ID (HART_ID),
      .RESET_PC(RESET_PC),
      .SKU     (SKU),
      .NODE    (NODE)
  ) u_w4_core (
      .clk_i               (clk_i),
      .rst_ni              (rst_ni),
      .rst_sync_o          (rst_sync_o),
      .cache_en_i          (cache_en_i),
      .fab_dyn_i           (fab_dyn_i),
      .fab_sched_mode_i    (fab_sched_mode_i),
      .fe_bpu_en_i         (fe_bpu_en_i),
      .fe_fast_fetch_en_i  (fe_fast_fetch_en_i),
      .ztso_force_en_i     (ztso_force_en_i || fe_ztso_en_o || fe_chimera_ztso_req_w),
      .imem_req_valid_o    (imem_req_valid_o),
      .imem_req_ready_i    (imem_req_ready_i),
      .imem_req_addr_o     (imem_req_addr_o),
      .imem_req_size_o     (imem_req_size_o),
      .imem_req_id_o       (imem_req_id_o),
      .imem_req_epoch_o    (imem_req_epoch_o),
      .imem_rsp_valid_i    (imem_rsp_valid_i),
      .imem_rsp_ready_o    (imem_rsp_ready_o),
      .imem_rsp_rdata_i    (imem_rsp_rdata_i),
      .imem_rsp_fault_i    (imem_rsp_fault_i),
      .imem_rsp_id_i       (imem_rsp_id_i),
      .imem_rsp_epoch_i    (imem_rsp_epoch_i),
      .imem_rsp_len_i      (imem_rsp_len_i),
      .dmem_req_valid_o    (core_dmem_req_valid),
      .dmem_req_dirty_wb_o (),
      .dmem_req_ready_i    (core_dmem_req_ready),
      .dmem_req_we_o       (core_dmem_req_we),
      .dmem_req_addr_o     (core_dmem_req_addr),
      .dmem_req_size_o     (core_dmem_req_size),
      .dmem_req_wstrb_o    (core_dmem_req_wstrb),
      .dmem_req_wdata_o    (core_dmem_req_wdata),
      .dmem_req_amo_o      (core_dmem_req_amo),
      .dmem_req_amo_op_o   (core_dmem_req_amo_op),
      .dmem_req_aq_o       (core_dmem_req_aq),
      .dmem_req_rl_o       (core_dmem_req_rl),
      .dmem_rsp_valid_i    (core_dmem_rsp_valid),
      .dmem_rsp_ready_o    (core_dmem_rsp_ready),
      .dmem_rsp_rdata_i    (core_dmem_rsp_rdata),
      .dmem_rsp_fault_i    (core_dmem_rsp_fault),
      .snoop_inv_valid_i   (snoop_inv_valid_i),
      .snoop_inv_all_i     (snoop_inv_all_i),
      .snoop_inv_pa_i      (snoop_inv_pa_i),
      .ztso_en_o           (ztso_en_o),
      .ztso_replay_valid_o (),
      .ztso_replay_rob_o   (),
      .ztso_replay_lq_idx_o(),
      .ztso_snoop_busy_o   (),
      .ztso_replay_ctr_o   (),
      .coh_wr_valid_o      (core_coh_wr_valid),
      .coh_wr_addr_o       (core_coh_wr_addr),
      .coh_wr_bytes_o      (core_coh_wr_bytes),
      .coh_wr_all_o        (core_coh_wr_all),
      .irq_msip_i          (irq_msip_i),
      .irq_mtip_i          (irq_mtip_i),
      .irq_meip_i          (irq_meip_i),
      .irq_seip_i          (irq_seip_i),
      .mtime_i             (mtime_i),
      .wfi_halt_o          (),
      .inflight_busy_o     (),
      .priv_mode_o         (),
      .arch_pc_o           (),
      .commit_ctr_o        (commit_ctr_o),
      .cycle_ctr_o         (cycle_ctr_o),
      .trap_valid_o        (trap_valid_o),
      .trap_cause_o        (trap_cause_o),
      .trap_tval_o         (),
      .trap_epc_o          (trap_epc_o),
      .vec_macro_ctr_o     (),
      .vec_elem_ctr_o      (),
      .vec_retire_ctr_o    (),
      .vec_vlenb_o         (),
      .vec_vl_o            (),
      .product_id_o        (),
      .product_sku_o       (),
      .product_node_o      (),
      .geom_decode_w_o     (),
      .geom_rename_w_o     (),
      .geom_retire_w_o     (),
      .geom_rob_n_o        (),
      .geom_prf_n_o        (),
      .geom_lq_n_o         (),
      .geom_sq_n_o         (),
      .geom_lsu_n_o        (),
      .geom_fpu_n_o        (),
      .geom_vpu_lanes_o    (),
      .geom_sku_match_o    (geom_sku_match_o),
      .rvfi_valid_o        (),
      .rvfi_trap_o         (),
      .rvfi_pc_o           (),
      .rvfi_insn_o         (),
      .rvfi_rd_we_o        (),
      .rvfi_rd_addr_o      (),
      .rvfi_rd_wdata_o     (),
      .rvfi_mem_we_o       (),
      .rvfi_mem_addr_o     (),
      .rvfi_mem_wdata_o    (),
      .rvfi_mem_size_o     (),
      .rvfi_csr_we_o       (),
      .rvfi_csr_addr_o     (),
      .rvfi_csr_wdata_o    (),
      .chimera_inj_en_i    (inline_inj_en_q && br_inj_en_w),
      .chimera_inj_valid_i (inline_inj_en_q && br_inj_valid_w),
      .chimera_inj_count_i (br_inj_count_w),
      .chimera_inj_pc_i    (br_inj_pc_w),
      .chimera_inj_ctl_i   (br_inj_ctl_w),
      .chimera_inj_len_i   (br_inj_len_w),
      .chimera_inj_bits_i  (br_inj_bits_w),
      .chimera_inj_ready_o (core_inj_ready_w)
  );

  // -------------------------------- Canonical Chimera v2.5 FE + Uop-Bridge
  /* verilator lint_off PINMISSING */
  mosaic_chimera_v25_fe #(
      .EMIT_W       (4),
      .SYNC_UOC_RD  (SKU_IS_130NM),
      .COLD_MCP2_EN (1'b0)
  ) u_chimera_v25_fe (
      .clk_i                  (clk_i),
      .rst_n_i                (rst_n_c),
      .mode_key_i             (mode_key_q),
      .vmid_i                 (8'd0),
      .hw_caps_i              (HW_CAPS_V2_FULL),
      .flush_i                (fe_flush_q),
      .out_ready_i            (inline_inj_en_q ? br_emit_ready_w : 1'b1),
      .native_valid_i         (4'b0),
      .native_pc_i            (256'd0),
      .native_insn_i          (128'd0),
      .cfg_valid_i            (cfg_valid_q),
      .cfg_op_i               (cfg_op_q),
      .cfg_idx_i              (cfg_idx_q),
      .cfg_subword_i          (cfg_sw_q),
      .cfg_data_i             (cfg_data_q),
      .xcmd_valid_i           (xcmd_valid_q),
      .xcmd_op_i              (xcmd_op_q),
      .xcmd_arg_i             (64'd0),
      .linmem_cfg_we_i        (linmem_we_q),
      .linmem_cfg_en_i        (linmem_en_cmd_q),
      .linmem_base_i          (linmem_base_q),
      .linmem_limit_i         (linmem_limit_q),
      .fence_i_i              (fe_fence_i_q || core_coh_wr_all),
      .coh_inv_valid_i        (fe_coh_inv_valid_c),
      .coh_inv_addr_i         (fe_coh_inv_addr_c),
      .ckpt_save_i            (1'b0),
      .ckpt_save_id_i         (2'd0),
      .arch_commit_i          (1'b0),
      .rollback_valid_i       (1'b0),
      .rollback_to_arch_i     (1'b0),
      .rollback_ckpt_id_i     (2'd0),
      .fetch_valid_i          (fetch_pending_q),
      .fetch_pc_i             (fetch_pc_q),
      .fetch_bytes_i          ({fetch_hi_q, fetch_lo_q}),
      .fetch_valid_bytes_i    (fetch_vbytes_q),
      .fetch_asid_i           (16'd1),
      .fetch_phys_page_i      (fetch_ppage_q),
      .fetch_code_gen_i       (16'd1),
      .fetch_exec_perm_ok_i   (fetch_exec_ok_q),
      .fetch_bundle_flush_i   (fetch_bflush_q),
      .fetch_linmem_addr_i    (fetch_linmem_q),
      .cstack_cmd_valid_i     (1'b0),
      .cstack_cmd_op_i        (3'd0),
      .cstack_cmd_depth_i     (5'd0),
      .cstack_cmd_cond_i      (1'b0),
      .cstack_cmd_taken_i     (1'b0),
      .cstack_cmd_arity_i     (2'd0),
      .cstack_cmd_cont_pc_i   (64'd0),
      .cstack_cmd_end_pc_i    (64'd0),
      .uoc_en_i               (uoc_mode_en_q),
      .uoc_lk_valid_i         (uoc_mode_en_q && fetch_pending_q),
      .uoc_lk_pc_i            (fetch_pc_q),
      .uoc_lk_sp_i            (fe_sp_depth_w),
      .uoc_rf_valid_i         (1'b0),
      .uoc_rf_pc_i            (64'd0),
      .uoc_rf_sp_entry_i      (5'd0),
      .uoc_rf_sp_exit_i       (5'd0),
      .uoc_rf_guest_bytes_i   (7'd0),
      .uoc_rf_guest_ops_i     (4'd0),
      .uoc_rf_tail_kind_i     (3'd0),
      .uoc_rf_branch_tgt_pc_i (64'd0),
      .uoc_rf_uop_valid_i     (4'd0),
      .uoc_rf_uop_cls_i       (12'd0),
      .uoc_rf_uop_dom_i       (8'd0),
      .uoc_rf_uop_rd_i        (24'd0),
      .uoc_rf_uop_rs1_i       (24'd0),
      .uoc_rf_uop_rs2_i       (24'd0),
      .uoc_rf_uop_op_i        (24'd0),
      .uoc_rf_uop_msz_i       (12'd0),
      .uoc_rf_uop_aux_i       (12'd0),
      .uoc_rf_uop_use_imm_i   (4'd0),
      .uoc_rf_uop_is_linmem_i (4'd0),
      .uoc_rf_uop_flag0_i     (4'd0),
      .uoc_rf_uop_flag1_i     (4'd0),
      .uoc_rf_uop_ztso_i      (4'd0),
      .uoc_rf_uop_wr_aux6_i   (4'd0),
      .uoc_rf_uop_rd_aux6_i   (4'd0),
      .uoc_rf_uop_ext_alu_i   (4'd0),
      .uoc_rf_uop_imm_i       (256'd0),
      .uoc_auto_rf_en_i       (uoc_mode_en_q),
      .uoc_way_lock_mask_i    (uoc_way_lock_mask_q),
      .call_push_i            (1'b0),
      .call_pop_i             (1'b0),
      .call_ret_pc_i          (64'd0),
      .call_caller_sp_i       (5'd0),
      .fetch_ready_o          (fe_fetch_ready_w),
      .emit_valid_o           (fe_emit_valid_w),
      .emit_class_o           (fe_emit_class_w),
      .emit_domain_o          (fe_emit_domain_w),
      .emit_rd_o              (fe_emit_rd_w),
      .emit_rs1_o             (fe_emit_rs1_w),
      .emit_rs2_o             (fe_emit_rs2_w),
      .emit_rs3_o             (fe_emit_rs3_w),
      .emit_imm_o             (fe_emit_imm_w),
      .emit_pc_o              (fe_emit_pc_w),
      .emit_op_o              (fe_emit_op_w),
      .emit_mem_size_o        (fe_emit_mem_size_w),
      .emit_aux_ctrl_o        (fe_emit_aux_w),
      .emit_use_imm_o         (fe_emit_use_imm_w),
      .emit_is_amo_o          (fe_emit_is_amo_w),
      .emit_amo_aq_o          (fe_emit_amo_aq_w),
      .emit_amo_rl_o          (fe_emit_amo_rl_w),
      .emit_ztso_o            (fe_emit_ztso_w),
      .emit_is_linmem_o       (fe_emit_is_linmem_w),
      .emit_bounds_ok_o       (fe_emit_bounds_ok_w),
      .emit_is_ext_alu_o      (fe_emit_is_ext_alu_w),
      .emit_wr_aux6_o         (fe_emit_wr_aux6_w),
      .emit_rd_aux6_o         (fe_emit_rd_aux6_w),
      .emit_op_flag0_o        (fe_emit_op_flag0_w),
      .emit_op_flag1_o        (fe_emit_op_flag1_w),
      .native_bypass_o        (fe_native_bypass_o),
      .xcmd_ok_o              (fe_xcmd_ok_w),
      .pack_state_o           (fe_pack_state_w),
      .chimera_entered_o      (fe_entered_w),
      .pack_hash_o            (fe_active_pack_hash_o),
      .decode_epoch_o         (fe_decode_epoch_o),
      .ztso_en_o              (fe_ztso_en_o),
      .chimera_ztso_req_o     (fe_chimera_ztso_req_w),
      .emit_sys_intercept_o   (fe_emit_sys_int_w),
      .sp_depth_o             (fe_sp_depth_w),
      .trap_valid_o           (fe_trap_valid_w),
      .oob_trap_o             (fe_oob_trap_w),
      .trap_code_o            (fe_trap_code_w),
      .trap_pc_o              (fe_trap_pc_w),
      .o_duc_hit_ctr_o        (fe_duc_hit_ctr_o),
      .o_guest_op_ctr_o       (fe_guest_op_ctr_w),
      .o_emit_uop_ctr_o       (fe_emit_uop_ctr_o),
      .o_fold_ctr_o           (fe_fold_ctr_w)
  );

  mosaic_chimera_uop_bridge #(
      .EMIT_W     (DEC_W),
      .XLEN       (XLEN),
      .REG_OUT_EN (SKU_IS_130NM)
  ) u_chimera_uop_bridge (
      .chimera_active_i     (!fe_native_bypass_o),
      .emit_valid_i         (fe_emit_valid_w),
      .emit_class_i         (fe_emit_class_w),
      .emit_domain_i        (fe_emit_domain_w),
      .emit_rd_i            (fe_emit_rd_w),
      .emit_rs1_i           (fe_emit_rs1_w),
      .emit_rs2_i           (fe_emit_rs2_w),
      .emit_rs3_i           (fe_emit_rs3_w),
      .emit_imm_i           (fe_emit_imm_w),
      .emit_pc_i            (fe_emit_pc_w),
      .emit_op_i            (fe_emit_op_w),
      .emit_mem_size_i      (fe_emit_mem_size_w),
      .emit_aux_ctrl_i      (fe_emit_aux_w),
      .emit_use_imm_i       (fe_emit_use_imm_w),
      .emit_is_amo_i        (fe_emit_is_amo_w),
      .emit_amo_aq_i        (fe_emit_amo_aq_w),
      .emit_amo_rl_i        (fe_emit_amo_rl_w),
      .emit_is_ext_alu_i    (fe_emit_is_ext_alu_w),
      .emit_op_flag0_i      (fe_emit_op_flag0_w),
      .emit_op_flag1_i      (fe_emit_op_flag1_w),
      .trap_valid_i         (fe_trap_valid_w),
      .oob_trap_i           (fe_oob_trap_w),
      .trap_pc_i            (fe_trap_pc_w),
      .emit_sys_intercept_i (fe_emit_sys_int_w),
      .clk_i                (clk_i),
      .rst_n_i              (rst_n_c),
      .flush_i              (fe_flush_q),
      .inj_ready_i          (inline_inj_en_q ? core_inj_ready_w : 1'b1),
      .inj_en_o             (br_inj_en_w),
      .inj_valid_o          (br_inj_valid_w),
      .inj_count_o          (br_inj_count_w),
      .inj_pc_o             (br_inj_pc_w),
      .inj_ctl_o            (br_inj_ctl_w),
      .inj_len_o            (br_inj_len_w),
      .inj_bits_o           (br_inj_bits_w),
      .inj_sys_intercept_o  (),
      .inj_cfi_trap_o       (),
      .inj_cfi_kind_o       (),
      .inj_tag_valid_o      (),
      .inj_tag_pmm_o        (),
      .inj_tag_meta_o       (),
      .emit_ready_o         (br_emit_ready_w)
  );
  /* verilator lint_on PINMISSING */
  /* verilator lint_on PINCONNECTEMPTY */

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_complex_signals;
  assign unused_complex_signals = (^core_coh_wr_bytes) ^ (^fe_emit_ztso_w) ^
                                  (^fe_emit_is_linmem_w) ^ (^fe_emit_bounds_ok_w) ^
                                  (^fe_emit_wr_aux6_w) ^ (^fe_emit_rd_aux6_w);
  /* verilator lint_on UNUSEDSIGNAL */

endmodule

`default_nettype wire

`endif  // W4_CHIMERA_V2_COMPLEX_TOP_SV_
