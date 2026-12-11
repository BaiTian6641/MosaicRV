// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_lsu_1p5.sv -- 1.5-LSU Load/Store Subsystem & Wishbone B4 Master Arbiter
// for the Modular RV64IMACV + Chimera-Nano MCU Core.
//
// Sub-Units:
//   * 0.5-LSU: 4-Entry Decoupled Posted Store Buffer (STB) accepting cacheable
//     DDR3 stores (`0x4000_0000..0x7FFF_FFFF`) in 1 cycle from BOTH 6-stage
//     `CORE_NPIPE` and `I08`-verified Chimera-Nano guest stores, draining
//     autonomously on Wishbone while guaranteeing strict ordering before MMIO,
//     AMO/Zabha/Zacas, VMEM, IFETCH, or matching-address loads.
//   * NPIPE Stages 5 & 6 (`MEM` / `WB`): Pipelined aligned loads/stores +
//     pure-FF registered GPR writeback.
//   * Primary 1.0-LSU: Hardware 2-beat unaligned split loads/stores, RV64A +
//     Zabha (.B/.H) + Zacas (AMOCAS) via `mcu_amo_alu`, LR/SC reservation,
//     and RVV 1.0 + Guest v128 unit-stride/strided/masked Vector LSU.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_LSU_1P5_SV_
`define MCU_LSU_1P5_SV_

`default_nettype none

module mcu_lsu_1p5 #(
    parameter logic [63:0] RESET_PC = 64'h0000_0000_8000_0000
) (
    input  logic                        clk_i,
    input  logic                        rst_i,

    // 64-bit Wishbone B4 Pipelined Master
    output logic                        wb_cyc_o,
    output logic                        wb_stb_o,
    output logic                        wb_we_o,
    output logic [63:0]                 wb_adr_o,
    output logic [63:0]                 wb_dat_o,
    output logic [7:0]                  wb_sel_o,
    input  logic                        wb_stall_i,
    input  logic                        wb_ack_i,
    input  logic                        wb_err_i,
    input  logic [63:0]                 wb_dat_i,

    // NPIPE Stages 5 & 6 (MEM / WB)
    input  logic                        in_npipe_i,
    input  logic                        np_enter_i,
    input  logic                        np_flush_mem_i,
    input  mcu_core_pkg::ex_to_mem_t    ex_to_mem_i,

    output logic                        np_stall_mem_o,
    output logic                        mem_v_o,
    output logic [63:0]                 mem_pc_o,
    output logic                        mem_reg_wr_o,
    output logic                        mem_is_load_o,
    output logic [4:0]                  mem_rd_o,
    output logic [63:0]                 mem_alu_res_o,
    output logic                        mem_redir_o,
    output logic [63:0]                 mem_redir_tgt_o,
    output logic                        wb_v_o,
    output logic                        wb_reg_wr_o,
    output logic [4:0]                  wb_rd_o,
    output logic [63:0]                 wb_data_o,
    output logic                        np_mem_err_o,
    output logic                        np_mem_err_we_o,
    output logic [63:0]                 np_mem_err_pc_o,
    output logic [63:0]                 np_mem_err_adr_o,

    // STB & Reservation Status
    output logic                        stb_empty_o,
    output logic                        stb_drain_active_o,
    output logic                        rsv_valid_o,
    output logic [60:0]                 rsv_addr_o,
    input  logic                        rsv_clear_i,

    // Primary Scalar / Unaligned / AMO / Guest-Mem Request
    input  mcu_core_pkg::lsu_scalar_req_t scalar_req_i,
    input  mcu_core_pkg::lsu_vmem_req_t   vmem_req_i,

    // Zacas Expected Value GPR Readback
    output logic                        amo_rd_re_o,
    output logic [4:0]                  amo_rd_idx_o,
    input  logic [63:0]                 amo_rd_val_i,

    // Vector VRF External Port & Guest v128 Upper-Half I08 Check
    input  logic [127:0]                vmem_vrf_rdata_i,
    input  logic [127:0]                vmem_v0_mask_i,
    output logic                        vmem_vrf_we_o,
    output logic [4:0]                  vmem_vrf_waddr_o,
    output logic [127:0]                vmem_vrf_wdata_o,
    output logic                        vmem_vpu_cnt_inc_o,
    output logic                        vmem_chk2_v_o,
    output logic [63:0]                 vmem_chk2_eff_o,
    output logic [31:0]                 vmem_chk2_off_o,
    input  logic                        vmem_chk2_oob_i,

    // Primary LSU Completion Response (1-cycle pulses)
    output logic                        lsu_busy_o,
    output logic                        lsu_done_o,
    output logic                        lsu_err_o,
    output logic                        lsu_err_is_oob_o,
    output logic                        lsu_err_we_o,
    output logic [63:0]                 lsu_err_tval_o,
    output logic [63:0]                 lsu_rdata_o,
    output logic [3:0]                  lsu_rd_bank_o,
    output logic [4:0]                  lsu_rd_o,
    output logic                        lsu_to_rf_o,
    output logic                        lsu_is_vmem_o,

    // Secondary Wishbone Passthrough 0: Instruction Fetch IBUF Refill
    input  logic                        if_wb_req_i,
    input  logic [63:0]                 if_wb_adr_i,
    output logic                        if_wb_gnt_o,
    output logic                        if_wb_ack_o,
    output logic                        if_wb_err_o,
    output logic [63:0]                 if_wb_dat_o,

    // Secondary Wishbone Passthrough 1: Chimera Guest Auxiliary Mem (CF/BR_TBL/GPUSH_POP)
    input  logic                        g_wb_req_i,
    input  logic                        g_wb_we_i,
    input  logic [63:0]                 g_wb_adr_i,
    input  logic [63:0]                 g_wb_dat_i,
    input  logic [7:0]                  g_wb_sel_i,
    output logic                        g_wb_gnt_o,
    output logic                        g_wb_ack_o,
    output logic                        g_wb_err_o,
    output logic [63:0]                 g_wb_dat_o
);

  import mcu_core_pkg::*;

  // =========================================================================
  // 1. 4-Entry Decoupled Posted Store Buffer (0.5-LSU)
  // =========================================================================
  logic [60:0] stb_adr_q [0:3];
  logic [63:0] stb_dat_q [0:3];
  logic [7:0]  stb_sel_q [0:3];
  logic [3:0]  stb_valid_q;
  logic [1:0]  stb_head_q;
  logic [1:0]  stb_tail_q;
  logic [2:0]  stb_cnt_q;
  logic        stb_drain_active_q;
  logic        stb_wb_sent_q;

  wire stb_empty_w = (stb_cnt_q == 3'd0);
  wire stb_full_w  = (stb_cnt_q == 3'd4);
  assign stb_empty_o        = stb_empty_w;
  assign stb_drain_active_o = stb_drain_active_q;

  // =========================================================================
  // 2. NPIPE Stages 5 & 6 Registers (MEM / WB)
  // =========================================================================
  ex_to_mem_t mem_q;
  logic       np_mem_wb_sent_q;
  logic       wb_v_q;
  logic       wb_reg_wr_q;
  logic [4:0] wb_rd_q;
  logic [63:0] wb_data_q;

  logic np_mem_is_ddr_c;
  logic np_mem_post_st_c;
  logic np_mem_nc_st_c;
  logic np_mem_ld_c;
  logic stb_ld_hit_c;
  logic np_mem_wb_req_c;
  logic np_mem_done_c;
  logic np_stall_mem_c;

  assign np_mem_is_ddr_c  = (mem_q.agu_addr[63:32] == 32'd0) && (mem_q.agu_addr[31:30] == 2'b01);
  assign np_mem_post_st_c = in_npipe_i && mem_q.valid && mem_q.is_store && np_mem_is_ddr_c;
  assign np_mem_nc_st_c   = in_npipe_i && mem_q.valid && mem_q.is_store && !np_mem_is_ddr_c;
  assign np_mem_ld_c      = in_npipe_i && mem_q.valid && mem_q.is_load;
  assign stb_ld_hit_c     = (stb_valid_q[0] && (stb_adr_q[0] == mem_q.agu_addr[63:3])) ||
                            (stb_valid_q[1] && (stb_adr_q[1] == mem_q.agu_addr[63:3])) ||
                            (stb_valid_q[2] && (stb_adr_q[2] == mem_q.agu_addr[63:3])) ||
                            (stb_valid_q[3] && (stb_adr_q[3] == mem_q.agu_addr[63:3]));
  assign np_mem_wb_req_c  = (np_mem_ld_c && !stb_ld_hit_c && !stb_drain_active_q) ||
                            (np_mem_nc_st_c && stb_empty_w && !stb_drain_active_q);
  assign np_mem_done_c    = !mem_q.valid ||
                            (!mem_q.is_load && !mem_q.is_store) ||
                            (np_mem_post_st_c && !stb_full_w) ||
                            ((np_mem_ld_c || np_mem_nc_st_c) && np_mem_wb_sent_q && (wb_ack_i || wb_err_i));
  assign np_stall_mem_c   = in_npipe_i && mem_q.valid && !np_mem_done_c;

  assign np_stall_mem_o   = np_stall_mem_c;
  assign mem_v_o          = mem_q.valid;
  assign mem_pc_o         = mem_q.pc;
  assign mem_reg_wr_o     = mem_q.reg_write;
  assign mem_is_load_o    = mem_q.is_load;
  assign mem_rd_o         = mem_q.rd;
  assign mem_alu_res_o    = mem_q.alu_res;
  assign mem_redir_o      = mem_q.redir;
  assign mem_redir_tgt_o  = mem_q.redir_tgt;
  assign wb_v_o           = wb_v_q;
  assign wb_reg_wr_o      = wb_reg_wr_q;
  assign wb_rd_o          = wb_rd_q;
  assign wb_data_o        = wb_data_q;
  assign np_mem_err_o     = in_npipe_i && (np_mem_ld_c || np_mem_nc_st_c) && np_mem_wb_sent_q && wb_err_i;
  assign np_mem_err_we_o  = mem_q.is_store;
  assign np_mem_err_pc_o  = mem_q.pc;
  assign np_mem_err_adr_o = mem_q.agu_addr;

  // =========================================================================
  // 3. Primary 1.0-LSU (Scalar / Unaligned 2-Beat / LR-SC / AMO / VMEM)
  // =========================================================================
  typedef enum logic [2:0] {
    LSU_IDLE      = 3'd0,
    LSU_DMEM_WB   = 3'd1,
    LSU_AMO_RD    = 3'd2,
    LSU_AMO_CALC  = 3'd3,
    LSU_AMO_WR    = 3'd4,
    LSU_VMEM_PREP = 3'd5,
    LSU_VMEM_WB   = 3'd6
  } lsu_st_e;

  lsu_st_e     lsu_st_q;
  logic        wb_sent_q;

  logic        rsv_valid_q;
  logic [60:0] rsv_addr_q;
  assign rsv_valid_o = rsv_valid_q;
  assign rsv_addr_o  = rsv_addr_q;

  // Scalar / AMO staging regs
  logic        dmem_we_q;
  logic [63:0] dmem_adr_q;
  logic [63:0] dmem_wdat_q, dmem_wdat_hi_q;
  logic [7:0]  dmem_sel_q, dmem_sel_hi_q;
  logic [2:0]  dmem_size_q;
  logic        dmem_signed_q;
  logic [3:0]  dmem_rd_bank_q;
  logic [4:0]  dmem_rd_q;
  logic        dmem_zext32_q;
  logic        dmem_is_lr_q, dmem_is_sc_q;
  logic        dmem_split_q, dmem_hi_beat_q;
  logic [2:0]  dmem_orig_off_q;
  logic [63:0] dmem_lo_q;
  logic        dmem_i08_oob_q;
  logic [63:0] dmem_i08_tval_q;

  mosaic_pkg::amo_op_e amo_op_q;
  logic        amo_is_cas_q, amo_cas_lat_q;
  logic [63:0] amo_cas_exp_q, amo_operand_q, amo_old_win_q;

  // Vector LSU staging regs
  logic        vmem_we_q, vmem_fast128_q, vmem_from_guest_q, vmem_mask_en_q;
  logic [1:0]  vmem_eew_q;
  logic [4:0]  vmem_vreg_q;
  logic [63:0] vmem_addr_q, vmem_addr_hi_q, vmem_stride_q;
  logic [4:0]  vmem_idx_q, vmem_cnt_q, vmem_start_q;
  logic        vmem_subhi_q;
  logic [63:0] vmem_sublo_q;
  logic [127:0] vmem_buf_q;
  logic [63:0] vmem_guest_eff_q;
  logic [31:0] vmem_guest_off_q;
  logic        vmem_guest_wrap_q, vmem_guest_chk2_q;

  // AMO ALU
  logic [63:0] amo_new_win_w;
  mcu_amo_alu u_amo_alu (
      .op_i      (amo_op_q),
      .size_i    (dmem_size_q),
      .lane_i    (dmem_adr_q[2:0]),
      .old_win_i (amo_old_win_q),
      .operand_i (amo_operand_q),
      .new_win_o (amo_new_win_w),
      .cas_en_i  (amo_is_cas_q),
      .cas_exp_i (amo_cas_exp_q)
  );

  assign amo_rd_re_o  = (lsu_st_q == LSU_AMO_RD) && !wb_sent_q;
  assign amo_rd_idx_o = dmem_rd_q;

  // Unaligned 2-beat load combine & extend
  logic [127:0] dmem_cat128_c;
  logic [63:0]  dmem_raw64_c;
  logic [63:0]  dmem_ext_c;
  assign dmem_cat128_c = {wb_dat_i, dmem_lo_q};
  assign dmem_raw64_c  = dmem_hi_beat_q
                       ? dmem_cat128_c[{1'b0, dmem_orig_off_q, 3'b000} +: 64]
                       : (wb_dat_i >> {dmem_adr_q[2:0], 3'b000});
  assign dmem_ext_c    = load_extend(dmem_raw64_c, dmem_size_q, dmem_signed_q);

  // VMEM Wishbone Drive Helper
  logic [63:0] vmem_wb_wdat_c;
  logic [7:0]  vmem_wb_sel_c;
  logic [63:0] vmem_wb_adr_c;

  always_comb begin : comb_vmem_wb_drive
    logic [63:0]  elem64;
    logic [127:0] sh128;
    logic [15:0]  m16;
    elem64         = 64'd0;
    sh128          = 128'd0;
    m16            = 16'd0;
    vmem_wb_adr_c  = {vmem_addr_q[63:3], 3'b000};
    vmem_wb_wdat_c = 64'd0;
    vmem_wb_sel_c  = 8'hFF;

    if (vmem_fast128_q) begin
      vmem_wb_adr_c  = {vmem_addr_q[63:3], 3'b000};
      vmem_wb_wdat_c = vmem_idx_q[0] ? vmem_buf_q[127:64] : vmem_buf_q[63:0];
      vmem_wb_sel_c  = 8'hFF;
    end else begin
      unique case (vmem_eew_q)
        2'd0:    elem64 = {56'd0, vmem_buf_q[vmem_idx_q[3:0]*8 +: 8]};
        2'd1:    elem64 = {48'd0, vmem_buf_q[{vmem_idx_q[2:0], 4'b0000} +: 16]};
        2'd2:    elem64 = {32'd0, vmem_buf_q[{vmem_idx_q[1:0], 5'b00000} +: 32]};
        default: elem64 = vmem_buf_q[{vmem_idx_q[0], 6'b000000} +: 64];
      endcase
      sh128 = {64'd0, elem64} << {vmem_addr_q[2:0], 3'b000};
      m16   = size_to_wstrb16({1'b0, vmem_eew_q}, vmem_addr_q[2:0]);
      if (vmem_subhi_q) begin
        vmem_wb_adr_c  = vmem_addr_hi_q;
        vmem_wb_wdat_c = sh128[127:64];
        vmem_wb_sel_c  = m16[15:8];
      end else begin
        vmem_wb_adr_c  = {vmem_addr_q[63:3], 3'b000};
        vmem_wb_wdat_c = sh128[63:0];
        vmem_wb_sel_c  = m16[7:0];
      end
    end
  end

  // Unified active-element qualification gating BOTH Wishbone request & FSM skip!
  wire vmem_elem_active_c = vmem_fast128_q ||
                            ((vmem_idx_q >= vmem_start_q) &&
                             (!vmem_mask_en_q || vmem_v0_mask_i[{3'd0, vmem_idx_q[3:0]}]));

  assign vmem_vrf_we_o    = (lsu_st_q == LSU_VMEM_PREP) && !vmem_we_q && !vmem_guest_chk2_q && (vmem_cnt_q == 5'd0);
  assign vmem_vrf_waddr_o = vmem_vreg_q;
  assign vmem_vrf_wdata_o = vmem_buf_q;
  assign vmem_chk2_v_o    = (lsu_st_q == LSU_VMEM_PREP) && vmem_from_guest_q && vmem_guest_chk2_q;
  assign vmem_chk2_eff_o  = vmem_guest_eff_q;
  assign vmem_chk2_off_o  = vmem_guest_off_q;

  // Posted STB Enqueue / Pop / Drain Controls
  logic        dmem_post_stb_c;
  logic        stb_enq_c;
  logic [60:0] stb_enq_adr_c;
  logic [63:0] stb_enq_dat_c;
  logic [7:0]  stb_enq_sel_c;
  logic        stb_pop_c;
  logic        stb_start_drain_c;

  assign dmem_post_stb_c  = (lsu_st_q == LSU_DMEM_WB) && !dmem_i08_oob_q && !wb_sent_q &&
                            dmem_we_q && !dmem_split_q && !dmem_is_sc_q &&
                            (dmem_adr_q[63:32] == 32'd0) && (dmem_adr_q[31:30] == 2'b01) &&
                            !stb_full_w;
  assign stb_enq_c        = (np_mem_post_st_c && !stb_full_w) || dmem_post_stb_c;
  assign stb_enq_adr_c    = np_mem_post_st_c ? mem_q.agu_addr[63:3] : dmem_adr_q[63:3];
  assign stb_enq_dat_c    = np_mem_post_st_c ? mem_q.st_data        : dmem_wdat_q;
  assign stb_enq_sel_c    = np_mem_post_st_c ? mem_q.st_sel         : dmem_sel_q;
  assign stb_pop_c        = stb_drain_active_q && stb_wb_sent_q && (wb_ack_i || wb_err_i);

  // Secondary WB channel active tracking (for routing ack/err back cleanly)
  logic [1:0] ext_wb_owner_q; // 0=none, 1=IF, 2=GUEST
  wire ext_wb_busy_c = (ext_wb_owner_q != 2'd0);

  assign stb_start_drain_c = !stb_drain_active_q && !stb_empty_w &&
                             !wb_sent_q && !np_mem_wb_sent_q && !ext_wb_busy_c &&
                             !(np_mem_ld_c && !stb_ld_hit_c);

  // =========================================================================
  // 4. Unified Wishbone B4 Master Mux
  // =========================================================================
  logic if_wb_sel_c, g_wb_sel_c;

  always_comb begin : comb_wb_master
    wb_cyc_o    = 1'b0;
    wb_stb_o    = 1'b0;
    wb_we_o     = 1'b0;
    wb_adr_o    = 64'd0;
    wb_dat_o    = 64'd0;
    wb_sel_o    = 8'hFF;
    if_wb_sel_c = 1'b0;
    g_wb_sel_c  = 1'b0;

    if (stb_drain_active_q) begin
      wb_cyc_o = 1'b1;
      wb_stb_o = !stb_wb_sent_q;
      wb_we_o  = 1'b1;
      wb_adr_o = {stb_adr_q[stb_head_q], 3'b000};
      wb_dat_o = stb_dat_q[stb_head_q];
      wb_sel_o = stb_sel_q[stb_head_q];
    end else if (ext_wb_owner_q == 2'd1) begin
      wb_cyc_o = 1'b1;
      wb_stb_o = 1'b0;
      wb_adr_o = if_wb_adr_i;
    end else if (ext_wb_owner_q == 2'd2) begin
      wb_cyc_o = 1'b1;
      wb_stb_o = 1'b0;
      wb_we_o  = g_wb_we_i;
      wb_adr_o = g_wb_adr_i;
      wb_dat_o = g_wb_dat_i;
      wb_sel_o = g_wb_sel_i;
    end else if (in_npipe_i) begin
      if (np_mem_wb_req_c) begin
        wb_cyc_o = 1'b1;
        wb_stb_o = !np_mem_wb_sent_q;
        wb_we_o  = mem_q.is_store;
        wb_adr_o = {mem_q.agu_addr[63:3], 3'b000};
        wb_dat_o = mem_q.st_data;
        wb_sel_o = mem_q.is_store ? mem_q.st_sel : 8'hFF;
      end else if (if_wb_req_i && !np_mem_wb_sent_q && !stb_start_drain_c) begin
        wb_cyc_o    = 1'b1;
        wb_stb_o    = 1'b1;
        wb_we_o     = 1'b0;
        wb_adr_o    = if_wb_adr_i;
        if_wb_sel_c = 1'b1;
      end
    end else if (stb_empty_w) begin
      if (lsu_st_q != LSU_IDLE) begin
        case (lsu_st_q)
          LSU_DMEM_WB: begin
            if (!dmem_i08_oob_q && !dmem_post_stb_c) begin
              wb_cyc_o = 1'b1;
              wb_stb_o = !wb_sent_q;
              wb_we_o  = dmem_we_q;
              wb_adr_o = {dmem_adr_q[63:3], 3'b000};
              wb_dat_o = dmem_wdat_q;
              wb_sel_o = dmem_sel_q;
            end
          end
          LSU_AMO_RD: begin
            wb_cyc_o = 1'b1;
            wb_stb_o = !wb_sent_q;
            wb_adr_o = {dmem_adr_q[63:3], 3'b000};
          end
          LSU_AMO_WR: begin
            wb_cyc_o = 1'b1;
            wb_stb_o = !wb_sent_q;
            wb_we_o  = 1'b1;
            wb_adr_o = {dmem_adr_q[63:3], 3'b000};
            wb_dat_o = dmem_wdat_q;
            wb_sel_o = dmem_sel_q;
          end
          LSU_VMEM_WB: begin
            if (!dmem_i08_oob_q && vmem_elem_active_c) begin
              wb_cyc_o = 1'b1;
              wb_stb_o = !wb_sent_q;
              wb_we_o  = vmem_we_q;
              wb_adr_o = vmem_wb_adr_c;
              wb_dat_o = vmem_wb_wdat_c;
              wb_sel_o = vmem_we_q ? vmem_wb_sel_c : 8'hFF;
            end
          end
          default: ;
        endcase
      end else if (if_wb_req_i) begin
        wb_cyc_o    = 1'b1;
        wb_stb_o    = 1'b1;
        wb_we_o     = 1'b0;
        wb_adr_o    = if_wb_adr_i;
        if_wb_sel_c = 1'b1;
      end else if (g_wb_req_i) begin
        wb_cyc_o   = 1'b1;
        wb_stb_o   = 1'b1;
        wb_we_o    = g_wb_we_i;
        wb_adr_o   = g_wb_adr_i;
        wb_dat_o   = g_wb_dat_i;
        wb_sel_o   = g_wb_sel_i;
        g_wb_sel_c = 1'b1;
      end
    end
  end

  assign if_wb_gnt_o = if_wb_sel_c && !wb_stall_i;
  assign if_wb_ack_o = (ext_wb_owner_q == 2'd1) && wb_ack_i;
  assign if_wb_err_o = (ext_wb_owner_q == 2'd1) && wb_err_i;
  assign if_wb_dat_o = wb_dat_i;

  assign g_wb_gnt_o  = g_wb_sel_c && !wb_stall_i;
  assign g_wb_ack_o  = (ext_wb_owner_q == 2'd2) && wb_ack_i;
  assign g_wb_err_o  = (ext_wb_owner_q == 2'd2) && wb_err_i;
  assign g_wb_dat_o  = wb_dat_i;

  assign lsu_busy_o  = (lsu_st_q != LSU_IDLE);

  // =========================================================================
  // 5. Sequential LSU, STB, NPIPE MEM/WB & VMEM FSM
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_lsu
    if (rst_i) begin
      for (int unsigned k = 0; k < 4; k = k + 1) begin
        stb_adr_q[k] <= 61'd0;
        stb_dat_q[k] <= 64'd0;
        stb_sel_q[k] <= 8'd0;
      end
      stb_valid_q        <= 4'd0;
      stb_head_q         <= 2'd0;
      stb_tail_q         <= 2'd0;
      stb_cnt_q          <= 3'd0;
      stb_drain_active_q <= 1'b0;
      stb_wb_sent_q      <= 1'b0;
      ext_wb_owner_q     <= 2'd0;

      mem_q              <= '0;
      mem_q.pc           <= RESET_PC;
      mem_q.redir_tgt    <= RESET_PC;
      np_mem_wb_sent_q   <= 1'b0;
      wb_v_q             <= 1'b0;
      wb_reg_wr_q        <= 1'b0;
      wb_rd_q            <= 5'd0;
      wb_data_q          <= 64'd0;

      rsv_valid_q        <= 1'b0;
      rsv_addr_q         <= 61'd0;

      lsu_st_q           <= LSU_IDLE;
      wb_sent_q          <= 1'b0;
      dmem_we_q          <= 1'b0;
      dmem_adr_q         <= 64'd0;
      dmem_wdat_q        <= 64'd0;
      dmem_wdat_hi_q     <= 64'd0;
      dmem_sel_q         <= 8'd0;
      dmem_sel_hi_q      <= 8'd0;
      dmem_size_q        <= 3'd0;
      dmem_signed_q      <= 1'b0;
      dmem_rd_bank_q     <= 4'd0;
      dmem_rd_q          <= 5'd0;
      dmem_zext32_q      <= 1'b0;
      dmem_is_lr_q       <= 1'b0;
      dmem_is_sc_q       <= 1'b0;
      dmem_split_q       <= 1'b0;
      dmem_hi_beat_q     <= 1'b0;
      dmem_orig_off_q    <= 3'd0;
      dmem_lo_q          <= 64'd0;
      dmem_i08_oob_q     <= 1'b0;
      dmem_i08_tval_q    <= 64'd0;
      amo_op_q           <= mosaic_pkg::AMO_ADD;
      amo_is_cas_q       <= 1'b0;
      amo_cas_lat_q      <= 1'b0;
      amo_cas_exp_q      <= 64'd0;
      amo_operand_q      <= 64'd0;
      amo_old_win_q      <= 64'd0;

      vmem_we_q          <= 1'b0;
      vmem_fast128_q     <= 1'b0;
      vmem_from_guest_q  <= 1'b0;
      vmem_mask_en_q     <= 1'b0;
      vmem_eew_q         <= 2'd2;
      vmem_vreg_q        <= 5'd0;
      vmem_addr_q        <= 64'd0;
      vmem_addr_hi_q     <= 64'd0;
      vmem_stride_q      <= 64'd0;
      vmem_idx_q         <= 5'd0;
      vmem_cnt_q         <= 5'd0;
      vmem_start_q       <= 5'd0;
      vmem_subhi_q       <= 1'b0;
      vmem_sublo_q       <= 64'd0;
      vmem_buf_q         <= 128'd0;
      vmem_guest_eff_q   <= 64'd0;
      vmem_guest_off_q   <= 32'd0;
      vmem_guest_wrap_q  <= 1'b0;
      vmem_guest_chk2_q  <= 1'b0;

      lsu_done_o         <= 1'b0;
      lsu_err_o          <= 1'b0;
      lsu_err_is_oob_o   <= 1'b0;
      lsu_err_we_o       <= 1'b0;
      lsu_err_tval_o     <= 64'd0;
      lsu_rdata_o        <= 64'd0;
      lsu_rd_bank_o      <= 4'd0;
      lsu_rd_o           <= 5'd0;
      lsu_to_rf_o        <= 1'b0;
      lsu_is_vmem_o      <= 1'b0;
      vmem_vpu_cnt_inc_o <= 1'b0;
    end else begin
      lsu_done_o         <= 1'b0;
      lsu_err_o          <= 1'b0;
      lsu_err_is_oob_o   <= 1'b0;
      lsu_to_rf_o        <= 1'b0;
      vmem_vpu_cnt_inc_o <= 1'b0;

      if (rsv_clear_i) rsv_valid_q <= 1'b0;

      // ---- 0.5-LSU Background Posted Store Buffer ----
      if (stb_enq_c) begin
        stb_adr_q[stb_tail_q]   <= stb_enq_adr_c;
        stb_dat_q[stb_tail_q]   <= stb_enq_dat_c;
        stb_sel_q[stb_tail_q]   <= stb_enq_sel_c;
        stb_valid_q[stb_tail_q] <= 1'b1;
        stb_tail_q              <= stb_tail_q + 2'd1;
      end
      if (stb_pop_c) begin
        if (!stb_enq_c || (stb_tail_q != stb_head_q)) begin
          stb_valid_q[stb_head_q] <= 1'b0;
        end
        stb_head_q         <= stb_head_q + 2'd1;
        stb_drain_active_q <= 1'b0;
        stb_wb_sent_q      <= 1'b0;
      end else if (stb_drain_active_q) begin
        if (!stb_wb_sent_q && !wb_stall_i) stb_wb_sent_q <= 1'b1;
      end else if (stb_start_drain_c) begin
        stb_drain_active_q <= 1'b1;
        stb_wb_sent_q      <= 1'b0;
      end
      stb_cnt_q <= stb_cnt_q + (stb_enq_c ? 3'd1 : 3'd0) - (stb_pop_c ? 3'd1 : 3'd0);

      // ---- Secondary WB Owner Tracking ----
      if (ext_wb_owner_q != 2'd0) begin
        if (wb_ack_i || wb_err_i) ext_wb_owner_q <= 2'd0;
      end else if (if_wb_gnt_o) begin
        ext_wb_owner_q <= 2'd1;
      end else if (g_wb_gnt_o) begin
        ext_wb_owner_q <= 2'd2;
      end

      // ---- NPIPE Stages 5 & 6 (MEM / WB) ----
      if (np_enter_i || np_flush_mem_i) begin
        mem_q.valid      <= 1'b0;
        mem_q.redir      <= 1'b0;
        np_mem_wb_sent_q <= 1'b0;
        wb_v_q           <= 1'b0;
      end else if (in_npipe_i) begin
        if (np_mem_err_o) begin
          np_mem_wb_sent_q <= 1'b0;
          mem_q.valid      <= 1'b0;
          mem_q.redir      <= 1'b0;
          wb_v_q           <= 1'b0;
          rsv_valid_q      <= 1'b0;
        end else begin
          if (np_mem_ld_c || np_mem_nc_st_c) begin
            if (!np_mem_wb_sent_q) begin
              if (np_mem_wb_req_c && !ext_wb_busy_c && !wb_stall_i) np_mem_wb_sent_q <= 1'b1;
            end else if (wb_ack_i) begin
              np_mem_wb_sent_q <= 1'b0;
              if (mem_q.is_store) rsv_valid_q <= 1'b0;
            end
          end else if (np_mem_post_st_c && !stb_full_w) begin
            rsv_valid_q <= 1'b0;
          end

          if (!np_stall_mem_c) begin
            wb_v_q      <= mem_q.valid;
            wb_reg_wr_q <= mem_q.reg_write;
            wb_rd_q     <= mem_q.rd;
            wb_data_q   <= mem_q.is_load
                         ? load_extend(wb_dat_i >> {mem_q.agu_addr[2:0], 3'b000}, mem_q.mem_size, mem_q.mem_signed)
                         : mem_q.alu_res;
            mem_q       <= ex_to_mem_i;
          end else begin
            wb_v_q <= 1'b0;
          end
        end
      end else begin
        wb_v_q <= 1'b0;
      end

      // ---- Primary 1.0-LSU (Scalar / Unaligned / AMO / VMEM) ----
      unique case (lsu_st_q)
        LSU_IDLE: begin
          if (scalar_req_i.valid) begin
            dmem_we_q       <= scalar_req_i.we;
            dmem_adr_q      <= scalar_req_i.adr;
            dmem_wdat_q     <= scalar_req_i.wdat;
            dmem_wdat_hi_q  <= scalar_req_i.wdat_hi;
            dmem_sel_q      <= scalar_req_i.sel;
            dmem_sel_hi_q   <= scalar_req_i.sel_hi;
            dmem_size_q     <= scalar_req_i.size;
            dmem_signed_q   <= scalar_req_i.is_signed;
            dmem_rd_bank_q  <= scalar_req_i.rd_bank;
            dmem_rd_q       <= scalar_req_i.rd;
            dmem_zext32_q   <= scalar_req_i.zext32;
            dmem_is_lr_q    <= scalar_req_i.is_lr;
            dmem_is_sc_q    <= scalar_req_i.is_sc;
            dmem_split_q    <= scalar_req_i.is_split;
            dmem_hi_beat_q  <= 1'b0;
            dmem_orig_off_q <= scalar_req_i.orig_off;
            dmem_i08_oob_q  <= scalar_req_i.i08_oob;
            dmem_i08_tval_q <= scalar_req_i.i08_tval;
            amo_op_q        <= scalar_req_i.amo_op;
            amo_is_cas_q    <= scalar_req_i.is_cas;
            amo_cas_lat_q   <= 1'b0;
            amo_operand_q   <= scalar_req_i.amo_operand;
            wb_sent_q       <= 1'b0;
            if (scalar_req_i.we || scalar_req_i.is_amo || scalar_req_i.is_sc) rsv_valid_q <= 1'b0;
            lsu_st_q        <= scalar_req_i.is_amo ? LSU_AMO_RD : LSU_DMEM_WB;
          end else if (vmem_req_i.valid) begin
            dmem_i08_oob_q    <= vmem_req_i.i08_oob;
            dmem_i08_tval_q   <= vmem_req_i.i08_tval;
            vmem_we_q         <= vmem_req_i.we;
            vmem_fast128_q    <= vmem_req_i.fast128;
            vmem_from_guest_q <= vmem_req_i.from_guest;
            vmem_mask_en_q    <= vmem_req_i.mask_en;
            vmem_eew_q        <= vmem_req_i.eew;
            vmem_vreg_q       <= vmem_req_i.vreg;
            vmem_addr_q       <= vmem_req_i.addr;
            vmem_stride_q     <= vmem_req_i.stride;
            vmem_idx_q        <= 5'd0;
            vmem_cnt_q        <= vmem_req_i.cnt;
            vmem_start_q      <= vmem_req_i.vstart;
            vmem_subhi_q      <= 1'b0;
            vmem_guest_eff_q  <= vmem_req_i.guest_eff;
            vmem_guest_off_q  <= vmem_req_i.guest_off;
            vmem_guest_wrap_q <= vmem_req_i.guest_wrap;
            vmem_guest_chk2_q <= vmem_req_i.guest_chk2;
            wb_sent_q         <= 1'b0;
            if (vmem_req_i.we) rsv_valid_q <= 1'b0;
            lsu_st_q          <= LSU_VMEM_PREP;
          end
        end

        LSU_DMEM_WB: begin
          if (dmem_i08_oob_q) begin
            dmem_i08_oob_q   <= 1'b0;
            rsv_valid_q      <= 1'b0;
            lsu_done_o       <= 1'b1;
            lsu_err_o        <= 1'b1;
            lsu_err_is_oob_o <= 1'b1;
            lsu_err_we_o     <= dmem_we_q;
            lsu_err_tval_o   <= dmem_i08_tval_q;
            lsu_is_vmem_o    <= 1'b0;
            lsu_st_q         <= LSU_IDLE;
          end else if (dmem_post_stb_c) begin
            rsv_valid_q      <= 1'b0;
            lsu_done_o       <= 1'b1;
            lsu_is_vmem_o    <= 1'b0;
            lsu_st_q         <= LSU_IDLE;
          end else if (!wb_sent_q) begin
            if (stb_empty_w && !stb_drain_active_q && !ext_wb_busy_c && !wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q <= 1'b0;
            if (wb_err_i) begin
              rsv_valid_q      <= 1'b0;
              lsu_done_o       <= 1'b1;
              lsu_err_o        <= 1'b1;
              lsu_err_is_oob_o <= 1'b0;
              lsu_err_we_o     <= dmem_we_q;
              lsu_err_tval_o   <= dmem_adr_q;
              lsu_is_vmem_o    <= 1'b0;
              lsu_st_q         <= LSU_IDLE;
            end else if (dmem_split_q) begin
              dmem_lo_q      <= wb_dat_i;
              dmem_adr_q     <= {dmem_adr_q[63:3] + 61'd1, 3'b000};
              dmem_wdat_q    <= dmem_wdat_hi_q;
              dmem_sel_q     <= dmem_sel_hi_q;
              dmem_split_q   <= 1'b0;
              dmem_hi_beat_q <= 1'b1;
            end else begin
              lsu_done_o    <= 1'b1;
              lsu_is_vmem_o <= 1'b0;
              lsu_rd_bank_o <= dmem_rd_bank_q;
              lsu_rd_o      <= dmem_rd_q;
              if (dmem_is_sc_q) begin
                lsu_to_rf_o <= (dmem_rd_q != 5'd0);
                lsu_rdata_o <= 64'd0;
              end else if (!dmem_we_q) begin
                lsu_rdata_o <= dmem_zext32_q ? {32'd0, dmem_ext_c[31:0]} : dmem_ext_c;
                lsu_to_rf_o <= !((dmem_rd_bank_q[3:1] == 3'd0) && (dmem_rd_q == 5'd0));
                if (dmem_is_lr_q) begin
                  rsv_valid_q <= 1'b1;
                  rsv_addr_q  <= dmem_adr_q[63:3];
                end
              end
              lsu_st_q <= LSU_IDLE;
            end
          end
        end

        LSU_AMO_RD: begin
          if (wb_sent_q && !amo_cas_lat_q) begin
            amo_cas_lat_q <= 1'b1;
            amo_cas_exp_q <= amo_rd_val_i;
          end
          if (!wb_sent_q) begin
            if (stb_empty_w && !stb_drain_active_q && !ext_wb_busy_c && !wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q <= 1'b0;
            if (wb_err_i) begin
              lsu_done_o       <= 1'b1;
              lsu_err_o        <= 1'b1;
              lsu_err_is_oob_o <= 1'b0;
              lsu_err_we_o     <= 1'b1;
              lsu_err_tval_o   <= dmem_adr_q;
              lsu_is_vmem_o    <= 1'b0;
              lsu_st_q         <= LSU_IDLE;
            end else begin
              amo_old_win_q <= wb_dat_i;
              lsu_st_q      <= LSU_AMO_CALC;
            end
          end
        end

        LSU_AMO_CALC: begin
          dmem_wdat_q <= amo_new_win_w;
          lsu_st_q    <= LSU_AMO_WR;
        end

        LSU_AMO_WR: begin
          if (!wb_sent_q) begin
            if (stb_empty_w && !stb_drain_active_q && !ext_wb_busy_c && !wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q     <= 1'b0;
            lsu_done_o    <= 1'b1;
            lsu_is_vmem_o <= 1'b0;
            if (wb_err_i) begin
              lsu_err_o        <= 1'b1;
              lsu_err_is_oob_o <= 1'b0;
              lsu_err_we_o     <= 1'b1;
              lsu_err_tval_o   <= dmem_adr_q;
            end else begin
              lsu_rd_bank_o <= 4'd0;
              lsu_rd_o      <= dmem_rd_q;
              lsu_to_rf_o   <= (dmem_rd_q != 5'd0);
              lsu_rdata_o <= load_extend(amo_old_win_q >> {dmem_adr_q[2:0], 3'b000}, dmem_size_q, 1'b1);
            end
            lsu_st_q <= LSU_IDLE;
          end
        end

        LSU_VMEM_PREP: begin
          vmem_buf_q <= vmem_vrf_rdata_i;
          if (dmem_i08_oob_q) begin
            dmem_i08_oob_q    <= 1'b0;
            vmem_guest_chk2_q <= 1'b0;
            rsv_valid_q       <= 1'b0;
            lsu_done_o        <= 1'b1;
            lsu_err_o         <= 1'b1;
            lsu_err_is_oob_o  <= 1'b1;
            lsu_err_we_o      <= vmem_we_q;
            lsu_err_tval_o    <= dmem_i08_tval_q;
            lsu_is_vmem_o     <= 1'b1;
            lsu_st_q          <= LSU_IDLE;
          end else if (vmem_from_guest_q && vmem_guest_chk2_q) begin
            vmem_guest_chk2_q <= 1'b0;
            dmem_i08_oob_q    <= (vmem_chk2_oob_i || vmem_guest_wrap_q);
            dmem_i08_tval_q   <= vmem_guest_eff_q + {32'd0, vmem_guest_off_q};
            lsu_st_q          <= LSU_VMEM_WB;
          end else if (vmem_cnt_q == 5'd0) begin
            lsu_done_o    <= 1'b1;
            lsu_is_vmem_o <= 1'b1;
            lsu_st_q      <= LSU_IDLE;
          end else begin
            lsu_st_q <= LSU_VMEM_WB;
          end
        end

        LSU_VMEM_WB: begin
          if (dmem_i08_oob_q) begin
            dmem_i08_oob_q   <= 1'b0;
            rsv_valid_q      <= 1'b0;
            lsu_done_o       <= 1'b1;
            lsu_err_o        <= 1'b1;
            lsu_err_is_oob_o <= 1'b1;
            lsu_err_we_o     <= vmem_we_q;
            lsu_err_tval_o   <= dmem_i08_tval_q;
            lsu_is_vmem_o    <= 1'b1;
            lsu_st_q         <= LSU_IDLE;
          end else if (!vmem_elem_active_c && !wb_sent_q) begin
            if ((vmem_idx_q + 5'd1) >= vmem_cnt_q) begin
              if (vmem_we_q) begin
                lsu_done_o    <= 1'b1;
                lsu_is_vmem_o <= 1'b1;
                lsu_st_q      <= LSU_IDLE;
              end else begin
                vmem_cnt_q <= 5'd0;
                lsu_st_q   <= LSU_VMEM_PREP;
              end
            end else begin
              vmem_idx_q  <= vmem_idx_q + 5'd1;
              vmem_addr_q <= vmem_addr_q + vmem_stride_q;
            end
          end else if (!wb_sent_q) begin
            if (stb_empty_w && !stb_drain_active_q && !ext_wb_busy_c && !wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q <= 1'b0;
            if (wb_err_i) begin
              rsv_valid_q      <= 1'b0;
              lsu_done_o       <= 1'b1;
              lsu_err_o        <= 1'b1;
              lsu_err_is_oob_o <= 1'b0;
              lsu_err_we_o     <= vmem_we_q;
              lsu_err_tval_o   <= vmem_addr_q;
              lsu_is_vmem_o    <= 1'b1;
              lsu_st_q         <= LSU_IDLE;
            end else if (vmem_fast128_q) begin
              if (vmem_idx_q[0]) begin
                vmem_vpu_cnt_inc_o <= 1'b1;
                if (vmem_we_q) begin
                  lsu_done_o    <= 1'b1;
                  lsu_is_vmem_o <= 1'b1;
                  lsu_st_q      <= LSU_IDLE;
                end else begin
                  vmem_buf_q[127:64] <= wb_dat_i;
                  vmem_cnt_q         <= 5'd0;
                  lsu_st_q           <= LSU_VMEM_PREP;
                end
              end else begin
                if (!vmem_we_q) vmem_buf_q[63:0] <= wb_dat_i;
                vmem_idx_q  <= 5'd1;
                vmem_addr_q <= vmem_addr_q + 64'd8;
              end
            end else begin
              logic need_hi_v;
              need_hi_v = ({1'b0, vmem_addr_q[2:0]} + size_to_bytes({1'b0, vmem_eew_q})) > 4'd8;
              if (!vmem_subhi_q && need_hi_v) begin
                vmem_sublo_q   <= wb_dat_i;
                vmem_subhi_q   <= 1'b1;
                vmem_addr_hi_q <= {vmem_addr_q[63:3] + 61'd1, 3'b000};
              end else begin
                logic [127:0] cat128_v;
                logic [63:0]  raw_e_v;
                vmem_subhi_q <= 1'b0;
                if (!vmem_we_q) begin
                  cat128_v = {wb_dat_i, vmem_sublo_q};
                  raw_e_v  = vmem_subhi_q
                           ? cat128_v[{1'b0, vmem_addr_q[2:0], 3'b000} +: 64]
                           : (wb_dat_i >> {vmem_addr_q[2:0], 3'b000});
                  unique case (vmem_eew_q)
                    2'd0:    vmem_buf_q[vmem_idx_q[3:0]*8 +: 8]            <= raw_e_v[7:0];
                    2'd1:    vmem_buf_q[{vmem_idx_q[2:0], 4'b0000} +: 16]  <= raw_e_v[15:0];
                    2'd2:    vmem_buf_q[{vmem_idx_q[1:0], 5'b00000} +: 32] <= raw_e_v[31:0];
                    default: vmem_buf_q[{vmem_idx_q[0], 6'b000000} +: 64]  <= raw_e_v;
                  endcase
                end
                if ((vmem_idx_q + 5'd1) >= vmem_cnt_q) begin
                  vmem_vpu_cnt_inc_o <= 1'b1;
                  if (vmem_we_q) begin
                    lsu_done_o    <= 1'b1;
                    lsu_is_vmem_o <= 1'b1;
                    lsu_st_q      <= LSU_IDLE;
                  end else begin
                    vmem_cnt_q <= 5'd0;
                    lsu_st_q   <= LSU_VMEM_PREP;
                  end
                end else begin
                  vmem_idx_q  <= vmem_idx_q + 5'd1;
                  vmem_addr_q <= vmem_addr_q + vmem_stride_q;
                end
              end
            end
          end
        end

        default: lsu_st_q <= LSU_IDLE;
      endcase
    end
  end

endmodule : mcu_lsu_1p5

`default_nettype wire
`endif // MCU_LSU_1P5_SV_
