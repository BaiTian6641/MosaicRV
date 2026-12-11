// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_chimera_fe.sv -- Pure `R01 == 0` Microcoded Chimera-Nano Frontend
// (Canonical W1-Chimera-MCU Shared-Backend Architecture).
//
// Strictly ZERO standalone execution units inside this frontend!
//   * Instantiates 100% unmodified canonical `rtl/core/mosaic_chimera_nano_mcu_fe.sv`
//     (R16 Castagnoli CRC-32C fail-closed pack lifecycle, 2x 256x64 LUT+TPL SRAMs,
//      16x48b hardware C-Stack, 66-bit wrap-safe `I08` bounds guard, root ICG).
//   * Instantiates `mcu_bsram_uoc` (warm direct-mapped BSRAM micro-op cache).
//   * Instantiates `mcu_chimera_ucode_seq` (pure RV64IMACBV microcode emitter).
//   * Owns ONLY frontend state: 15-FF 4-slot Hardware Stack-RAT (mapping onto
//     shared `u_id_rf` Bank 1 `x24..x27` + 256x64b BSRAM spill RAM `ostack_mem`),
//     4-bit `nzcv_q`, and pack/control BSRAM tables (`gcstk_mem`, `ftbl_mem`,
//     `itbl_mem`, `vsubop_mem`, 14-entry `ret_stk_q`).
//   * Emits ONLY standard 32-bit Native RV64IMACBV instructions (`fe_uop_insn32_o`
//     + `fe_uop_sb_o`) into ONE unified shared RV64IMACBV execution backend
//     (`u_id_rf` -> `u_ex_stage` -> `u_lsu_1p5` -> `u_vpu_128`).
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_CHIMERA_FE_SV_
`define MCU_CHIMERA_FE_SV_

`default_nettype none

module mcu_chimera_fe #(
    parameter int unsigned NANO_UOC_ENTRIES  = 0,
    parameter bit          BSRAM_UOC_EN      = 1'b1,
    parameter int unsigned BSRAM_UOC_ENTRIES = 2048,
    parameter bit          ICG_EN            = 1'b1
) (
    input  logic                        clk_i,
    input  logic                        rst_i,

    // Guest Activation & Preemption Control
    input  logic                        guest_active_i,
    input  logic                        guest_enter_i,
    input  logic [63:0]                 enter_pc_i,
    input  logic                        fence_i_flush_i,
    input  logic                        irq_take_i,
    input  logic [63:0]                 irq_cause_i,
    input  logic                        wdt_exp_i,

    // CSR Supervisor Config Inputs
    input  logic [7:0]                  chim_mode_key_i,
    input  logic [7:0]                  chim_cond_pop_op_i,
    input  logic [1:0]                  chim_cfg_lock_i,
    input  logic                        chim_op_byte_sel_i,
    input  logic [1:0]                  chim_cfg_op_i,
    input  logic [7:0]                  chim_cfg_idx_i,
    input  logic [63:0]                 chim_linmem_base_i,
    input  logic [63:0]                 chim_linmem_lim_i,
    input  logic [31:0]                 chim_linmem_max_i,
    input  logic [31:0]                 chim_vloc_mask_i,
    input  logic [31:0]                 chim_ret_sentinel_i,
    input  logic [63:0]                 chim_code_base_i,
    input  logic [63:0]                 chim_cf_base_i,
    input  logic                        chim_xcmd_v_i,
    input  logic [2:0]                  chim_xcmd_op_i,
    input  logic [63:0]                 chim_xcmd_arg_i,
    input  logic                        chim_cfg_v_i,
    input  logic [63:0]                 chim_cfg_data_i,
    input  logic                        chim_cstack_flush_i,
    input  logic                        chim_guest_flush_i,

    // Host CSR Table Write Port (active in M-mode CORE_EXEC)
    input  logic                        host_csr_wr_en_i,
    input  logic [11:0]                 host_csr_addr_i,
    input  logic [63:0]                 host_csr_wdata_i,

    // IBUF Interface (from mcu_if_stage)
    input  logic                        ibuf_hit_i,
    input  logic [63:0]                 ibuf_win64_i,
    input  logic                        ibuf_refill_done_i,
    input  logic                        ibuf_refill_err_i,
    output logic [63:0]                 g_lookup_pc_o,
    output logic                        g_ibuf_refill_start_o,

    // Native RV64IMACBV Micro-Op Stream -> Unified Shared Backend (Slow FSM)
    output logic                        fe_uop_valid_o,
    output logic [31:0]                 fe_uop_insn32_o,
    output mcu_core_pkg::fe_sideband_t  fe_uop_sb_o,
    input  logic                        backend_done_i,
    input  logic [63:0]                 backend_res_i,
    input  logic                        backend_err_i,

    // Pipelined 1.00 uop/cyc Streaming Port -> Shared CORE_NPIPE ID -> EX -> MEM(L0) -> WB!
    output logic                        in_guest_pipe_o,
    output logic                        fe_pipe_valid_o,
    output logic [63:0]                 fe_pipe_pc_o,
    output logic [31:0]                 fe_pipe_insn32_o,
    output mcu_core_pkg::fe_sideband_t  fe_pipe_sb_o,
    input  logic                        fe_pipe_ready_i,
    input  logic                        np_pipe_empty_i,
    input  logic                        id_wr_nzcv_i,
    input  logic                        ex_wr_nzcv_i,
    input  logic [2:0]                  ex_nzcv_wr_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                 ex_nzcv_dat_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [2:0]                  mem_mul_nz_i,
    input  logic                        pipe_cap_v_i,
    input  logic [1:0]                  pipe_cap_kind_i,
    input  logic [63:0]                 pipe_cap_data_i,
    input  logic                        ex_snoop_v_i,
    input  logic [2:0]                  ex_snoop_slot_i,
    input  logic [31:0]                 ex_snoop_dat_i,
    input  logic                        mem_snoop_v_i,
    input  logic [2:0]                  mem_snoop_slot_i,
    input  logic [31:0]                 mem_snoop_dat_i,
    input  logic                        wb_snoop_v_i,
    input  logic [2:0]                  wb_snoop_slot_i,
    input  logic [31:0]                 wb_snoop_dat_i,
    input  logic                        rf_wb_snoop_v_i,
    input  logic [2:0]                  rf_wb_snoop_slot_i,
    input  logic [31:0]                 rf_wb_snoop_dat_i,
    input  logic [7:0]                  pipe_tos_busy_mask_i,
    input  logic                        fe_pipe_abort_i,

    // Inline I08 66-bit Wrap-Safe Bounds Guard Relay (from Shared Backend & VMEM)
    input  logic                        be_i08_chk_v_i,
    input  logic [63:0]                 be_i08_eff_i,
    input  logic [31:0]                 be_i08_stat_i,
    input  logic [3:0]                  be_i08_sz_i,
    output logic                        be_i08_oob_o,
    output logic [63:0]                 be_i08_host_adr_o,

    input  logic                        vmem_chk2_v_i,
    input  logic [63:0]                 vmem_chk2_eff_i,
    input  logic [31:0]                 vmem_chk2_off_i,
    output logic                        vmem_chk2_oob_o,

    // Shared VPU / VMEM Dispatch (Guest 128b SIMD directly into shared u_vpu_128 & u_lsu_1p5)
    output mcu_core_pkg::lsu_vmem_req_t fe_vmem_req_o,
    output mcu_core_pkg::vpu_req_t      fe_vpu_req_o,
    input  logic                        vpu_req_r_i,
    input  logic                        vpu_rsp_v_i,
    input  logic                        vpu_rsp_ill_i,
    input  logic                        vpu_rsp_fp64_i,
    input  logic [63:0]                 vpu_rsp_sca_i,
    input  logic [4:0]                  vpu_rsp_fflags_i,
    input  logic                        vpu_rsp_vxsat_i,
    output logic                        g_vrf_re_o,
    output logic [4:0]                  g_vrf_raddr_o,
    output logic                        g_vrf_we_o,
    output logic [4:0]                  g_vrf_waddr_o,
    output logic [127:0]                g_vrf_wdata_o,
    input  logic [127:0]                vrf_rdata_i,

    // Auxiliary Read-Only Wishbone Port (Guest CF side-table, br_table, LEB64 tail bytes)
    output logic                        g_wb_req_o,
    output logic                        g_wb_we_o,
    output logic [63:0]                 g_wb_adr_o,
    output logic [63:0]                 g_wb_dat_o,
    output logic [7:0]                  g_wb_sel_o,
    input  logic                        g_wb_gnt_i,
    input  logic                        g_wb_ack_i,
    input  logic                        g_wb_err_i,
    input  logic [63:0]                 g_wb_dat_i,

    // Status, Retire, Dynamic Grow, Trap & PMU Outputs
    output logic [63:0]                 g_arch_pc_o,
    output logic                        g_retire_inc_o,
    output logic                        g_vpu_ops_inc_o,
    output logic                        g_vpu_flags_we_o,
    output logic [4:0]                  g_vpu_fflags_o,
    output logic                        g_vpu_vxsat_o,
    output logic                        g_linmem_grow_we_o,
    output logic [63:0]                 g_linmem_grow_lim_o,
    output mcu_core_pkg::trap_req_t     g_trap_req_o,

    output logic                        nano_native_bypass_o,
    output logic                        nano_warm_clk_en_o,
    output logic [2:0]                  nano_pack_state_o,
    output logic                        nano_active_valid_o,
    output logic [31:0]                 nano_active_hash_o,
    output logic [7:0]                  nano_decode_epoch_o,
    output logic [31:0]                 nano_crc32c_live_o,
    output logic [15:0]                 nano_cfg_wr_cnt_o,
    output logic [4:0]                  nano_cstack_depth_o,
    output logic                        nano_xcmd_ok_o,
    output logic                        nano_xcmd_reject_o,
    output logic [7:0]                  nano_xcmd_fault_o,
    output logic [31:0]                 nano_pmu_uoc_hits_o,
    output logic [31:0]                 nano_pmu_uoc_misses_o,
    output logic [31:0]                 nano_pmu_cstack_ops_o,
    output logic [31:0]                 nano_pmu_oob_traps_o,
    output logic [63:0]                 bsram_uoc_hits_o,
    output logic [63:0]                 gcstk_ops_o,

    output logic [8:0]                  g_osp_o,
    output logic [7:0]                  g_gcsp_o,
    output logic [15:0]                 g_itbl_len_o,
    output logic [3:0]                  g_greg_flags_o,
    output logic [4:0]                  g_vsp_o,
    output logic [15:0]                 g_cf_valid_o
);

  import mcu_core_pkg::*;

  localparam logic [3:0] BANK_WORK = 4'd1;
  localparam logic [3:0] BANK_GREG = 4'd2;
  localparam logic [4:0] REG_ZERO  = 5'd0;
  localparam logic [4:0] REG_T1    = 5'd29;

  wire rst_n_c = !rst_i;

  // =========================================================================
  // 1. Frontend FSM State & Architectural Metadata
  // =========================================================================
  typedef enum logic [4:0] {
    FE_IDLE       = 5'd0,
    FE_FETCH      = 5'd1,
    FE_UOC_CHK    = 5'd2,
    FE_IBUF_WAIT  = 5'd3,
    FE_WAIT_NANO  = 5'd4,
    FE_DISPATCH   = 5'd5,
    FE_ISSUE_UOP  = 5'd6,
    FE_RAT_SPILL  = 5'd7,
    FE_RAT_FILL   = 5'd8,
    FE_TOS_RD     = 5'd9,
    FE_CF_RD      = 5'd10,
    FE_BR_TBL     = 5'd11,
    FE_GCSTK_RD   = 5'd12,
    FE_GCALL_RD   = 5'd13,
    FE_CALL_SETUP = 5'd14,
    FE_UNWIND     = 5'd15,
    FE_PP_SEQ     = 5'd16,
    FE_VLOC_XFER  = 5'd17,
    FE_V128_SEQ   = 5'd18,
    FE_LEB64      = 5'd19,
    FE_WAIT_VPU   = 5'd20,
    FE_WAIT_VMEM  = 5'd21,
    FE_STREAM            = 5'd22,
    FE_STREAM_BR         = 5'd23,
    FE_PIPE_DRAIN        = 5'd24,
    FE_STREAM_PP         = 5'd25,
    FE_STREAM_CAP        = 5'd26,
    FE_STREAM_CALL_RD    = 5'd27,
    FE_STREAM_CALL_SETUP = 5'd28,
    FE_STREAM_UNW        = 5'd29,
    FE_STREAM_RAT_FILL   = 5'd30
  } fe_st_e;

  (* syn_maxfan = 16 *) fe_st_e fe_st_q;
  fe_st_e      rat_ret_st_q;
  fe_st_e      drain_next_st_q;
  logic [63:0] stream_pc_q;
  logic [31:0] rat_snoop_q [0:7];
  logic [3:0]  tos_act_q; // 0=ret, 1=if, 2=br_if, 3=br_tbl, 4=call_ind, 5=v128_arg, 6=r0_ret, 7=v128_push

  // Guest PC & Decoded Descriptor
  logic [63:0] g_pc_q, cur_pc_q, cur_next_pc_q;
  logic [31:0] cur_ir_q, greg_word_q;
  logic [63:0] guest_bytes_q, cur_const_q;
  logic [3:0]  cur_glen_q;
  logic        cur_from_uoc_q;
  logic        cur_nano_is_mem_q, cur_nano_is_v128_q;
  logic [3:0]  cur_nano_msz_q;
  logic        nano_sent_q;

  // 8-Slot Hardware Stack-RAT (maps onto shared u_id_rf Bank 1 x16..x23, +0 BSRAMs!)
  logic [2:0]  tos_ptr_q;
  logic [3:0]  rat_cnt_q;   // 0..8 live items in Bank 1 x16..x23
  logic [8:0]  osp_mem_q;   // 0..255 spilled items in ostack_mem
  logic [3:0]  call_sp_q;   // 0..13 active call depth (Bank = 2 + call_sp_q)
  wire [8:0]   osp_total_c  = osp_mem_q + {5'd0, rat_cnt_q};
  wire [3:0]   frame_bank_c = 4'd2 + call_sp_q;
  wire [4:0]   tos_r_c      = {2'b10, tos_ptr_q};
  wire [4:0]   nos_r_c      = {2'b10, (tos_ptr_q - 3'd1)};
  wire [4:0]   ths_r_c      = {2'b10, (tos_ptr_q - 3'd2)};
  wire [4:0]   push_r_c     = {2'b10, (tos_ptr_q + 3'd1)};
  wire [4:0]   fill_r_c     = {2'b10, (tos_ptr_q - rat_cnt_q[2:0])};

  // Condition Flags & Sequencer Step State
  logic [3:0]  nzcv_q;
  logic        saved_cin_q;
  logic [3:0]  step_q;
  logic [7:0]  sh_amt_q;
  logic [1:0]  imm_fn_ov_q;
  logic        uop_issued_q;
  logic [63:0] tos_val_q;
  logic        rat_fill_rd_q;

  // Auxiliary BSRAM Spill / Control / Call / Vector Pack Tables (NO local GPR RAM!)
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] ostack_mem [0:255];
  logic        ost_we_c, ost_re_c;
  logic [7:0]  ost_waddr_c, ost_raddr_c;
  logic [63:0] ost_wdata_c, ost_rd_q;

  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] gcstk_mem [0:127];
  logic        gcstk_we_c, gcstk_re_c;
  logic [6:0]  gcstk_waddr_c, gcstk_raddr_c;
  logic [35:0] gcstk_wdata_c, gcstk_rd_q;
  logic [7:0]  gcsp_q, frame_gcsp_base_q;

  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [45:0] ftbl_mem [0:127];
  logic        ftbl_we_c, ftbl_re_c;
  logic [6:0]  ftbl_waddr_c, ftbl_raddr_c;
  logic [45:0] ftbl_wdata_c, ftbl_rd_q;

  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] itbl_mem [0:63];
  logic        itbl_we_c, itbl_re_c;
  logic [5:0]  itbl_waddr_c, itbl_raddr_c;
  logic [15:0] itbl_wdata_c, itbl_rd_q;
  logic [15:0] itbl_len_q;

  logic [41:0] ret_stk_q [0:13];
  logic [5:0]  gsubop_tbl_q [0:15];

  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] vsubop_mem [0:255];
  logic [15:0] vsub_rd_q, vsub_desc_q;
  logic [3:0]  vsub_sublen_q, vsub_lane_q;
  logic [4:0]  vsp_q;
  logic        vloc_xfer_is_set_q, vloc_xfer_phase_q;
  logic [4:0]  vloc_xfer_src_q, vloc_xfer_dst_q;
  logic [1:0]  v128_phase_q;
  logic [31:0] v128_off_q;

  // Control-Flow / Call / Unwind / Block-Transfer State
  logic        cf_rd_is_if_q, cf_uoc_fill_q;
  logic [31:0] cf_uoc_aux_q;
  logic [3:0]  cf_uoc_msz_q;
  logic [7:0]  gc_br_depth_q;
  logic        gc_br_is_else_q;
  logic        gcall_is_ind_q, gcall_phase_q;
  logic [7:0]  gcall_exp_type_q;
  logic [31:0] gcall_tidx_q;
  logic [23:0] gcall_ret_off_q;
  logic [6:0]  gcall_fidx_q;
  logic [4:0]  cs_n_params_q;
  logic [5:0]  cs_n_locals_q, cs_idx_q;
  logic [1:0]  cs_phase_q; // 0=pop args, 1=zero locals
  logic [63:0] cs_tgt_pc_q;
  logic [8:0]  unw_tgt_osp_q;
  logic        unw_keep_q;
  logic [63:0] unw_tgt_pc_q;

  // Block-transfer & streamed pipe-capture state
  logic        pp_is_push_q, pp_is_ldmstm_q, pp_did_init_q, pp_did_pc_q;
  logic [4:0]  pp_base_reg_q;
  logic [3:0]  pp_extra_reg_q, pp_idx_q, pp_k_q, pp_cnt_q;
  logic [8:0]  pp_mask_q, pp_rem_mask_q;
  logic [30:0] pp_pop_pc_q;
  logic [1:0]  cap_mode_q;
  logic        cold_replay_q;

  // Priority encoder for 9-bit block-transfer register mask (0 wasted cycles on 0-bits!)
  function automatic logic [3:0] first_set_bit9(input logic [8:0] m);
    if      (m[0]) first_set_bit9 = 4'd0;
    else if (m[1]) first_set_bit9 = 4'd1;
    else if (m[2]) first_set_bit9 = 4'd2;
    else if (m[3]) first_set_bit9 = 4'd3;
    else if (m[4]) first_set_bit9 = 4'd4;
    else if (m[5]) first_set_bit9 = 4'd5;
    else if (m[6]) first_set_bit9 = 4'd6;
    else if (m[7]) first_set_bit9 = 4'd7;
    else if (m[8]) first_set_bit9 = 4'd8;
    else           first_set_bit9 = 4'd9;
  endfunction

  // LEB64 multi-byte accumulator
  logic [63:0] leb64_acc_q;
  logic [5:0]  leb64_sh_q;

  // Aux Wishbone Master (read-only CF / br_table / LEB64)
  logic        g_wb_sent_q;
  logic [63:0] g_wb_adr_q;

  // PMU & Epoch
  logic [7:0]  prev_decode_epoch_q;
  logic [63:0] bsram_uoc_hits_q, gcstk_ops_q;

  // =========================================================================
  // 2. Unmodified Canonical `mosaic_chimera_nano_mcu_fe` + `mcu_bsram_uoc`
  // =========================================================================
  wire [63:0] nano_guest_bytes_c = chim_op_byte_sel_i
                                 ? {guest_bytes_q[63:16], guest_bytes_q[7:0], guest_bytes_q[15:8]}
                                 : guest_bytes_q;

  wire nano_cs_rebal_c = guest_active_i && (fe_st_q == FE_FETCH) && (nano_cstack_depth_o >= 5'd12);
  logic        nano_guest_req_r_w, nano_emit_v_w, nano_emit_is_v128_w, nano_emit_is_mem_w;
  logic        nano_emit_is_cs_w, nano_emit_cs_taken_w;
  logic [39:0] nano_cstack_top_pc_w;
  logic [5:0]  nano_cstack_top_meta_w;
  logic [1:0]  nano_emit_cnt_w;
  logic [31:0] nano_emit_bits_w;
  logic [3:0]  nano_emit_glen_w, nano_emit_msz_w;
  logic [63:0] nano_emit_next_gpc_w;
  logic        nano_trap_v_w;
  logic [7:0]  nano_trap_cause_w;
  logic [63:0] nano_trap_pc_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        nano_cfg_r_w, nano_cfg_rej_w, nano_xcmd_r_w;
  logic        nano_emit_uoc_hit_w;
  logic [63:0] nano_emit_gpc_w;
  /* verilator lint_on UNUSEDSIGNAL */

  // Inline I08 66-bit Wrap-Safe Bounds Guard Mux (shared backend LSU + VMEM!)
  wire        i08_v128_chk0_c = (fe_st_q == FE_V128_SEQ) && (v128_phase_q == 2'd1) &&
                                ((vsub_desc_q[15:12] == 4'd1) || (vsub_desc_q[15:12] == 4'd2));
  wire        i08_chk_v_c     = be_i08_chk_v_i || vmem_chk2_v_i || i08_v128_chk0_c;
  wire [63:0] i08_eff_c       = be_i08_chk_v_i ? be_i08_eff_i
                              : vmem_chk2_v_i  ? vmem_chk2_eff_i : tos_val_q;
  wire [31:0] i08_stat_c      = be_i08_chk_v_i ? be_i08_stat_i
                              : vmem_chk2_v_i  ? vmem_chk2_off_i : v128_off_q;
  wire [3:0]  i08_sz_c        = be_i08_chk_v_i ? be_i08_sz_i : 4'd8;
  logic       nano_linmem_oob_w;
  logic [63:0] nano_linmem_host_w;

  assign be_i08_oob_o      = nano_linmem_oob_w;
  assign be_i08_host_adr_o = nano_linmem_host_w;
  assign vmem_chk2_oob_o   = nano_linmem_oob_w;

  mosaic_chimera_nano_mcu_fe #(
      .XLEN                 (64),
      .EMIT_W               (1),
      .UOC_ENTRIES          (NANO_UOC_ENTRIES),
      .CSTACK_DEPTH         (16),
      .USE_ICS55_HARD_SRAM  (1'b0),
      .USE_IHP130_HARD_SRAM (1'b0),
      .ICG_EN               (ICG_EN)
  ) u_chimera_nano (
      .clk_i                (clk_i),
      .rst_ni               (rst_n_c),
      .dft_scan_en_i        (1'b0),
      .mode_key_i           (chim_mode_key_i),
      .hw_caps_i            (32'h0000_0007),
      .cfg_lock_i           (chim_cfg_lock_i),
      .macro_inflight_i     (1'b0),
      .native_bypass_o      (nano_native_bypass_o),
      .warm_clk_en_o        (nano_warm_clk_en_o),
      .cfg_valid_i          (chim_cfg_v_i),
      .cfg_ready_o          (nano_cfg_r_w),
      .cfg_op_i             (chim_cfg_op_i),
      .cfg_idx_i            (chim_cfg_idx_i),
      .cfg_data_i           (chim_cfg_data_i),
      .cfg_reject_o         (nano_cfg_rej_w),
      .xcmd_valid_i         (chim_xcmd_v_i),
      .xcmd_ready_o         (nano_xcmd_r_w),
      .xcmd_op_i            (chim_xcmd_op_i),
      .xcmd_arg_i           (chim_xcmd_arg_i),
      .xcmd_ok_o            (nano_xcmd_ok_o),
      .xcmd_reject_o        (nano_xcmd_reject_o),
      .xcmd_fault_code_o    (nano_xcmd_fault_o),
      .pack_state_o         (nano_pack_state_o),
      .active_valid_o       (nano_active_valid_o),
      .active_pack_hash_o   (nano_active_hash_o),
      .decode_epoch_o       (nano_decode_epoch_o),
      .crc32c_live_o        (nano_crc32c_live_o),
      .cfg_wr_cnt_o         (nano_cfg_wr_cnt_o),
      .guest_req_valid_i    ((fe_st_q == FE_WAIT_NANO) && !nano_sent_q),
      .guest_req_ready_o    (nano_guest_req_r_w),
      .guest_pc_i           (cur_pc_q),
      .guest_bytes_i        (nano_guest_bytes_c),
      .branch_cond_i        (1'b0),
      .cstack_flush_i       (chim_cstack_flush_i || chim_guest_flush_i || nano_cs_rebal_c),
      .emit_valid_o         (nano_emit_v_w),
      .emit_ready_i         (fe_st_q == FE_WAIT_NANO),
      .emit_count_o         (nano_emit_cnt_w),
      .emit_bits_o          (nano_emit_bits_w),
      .emit_guest_pc_o      (nano_emit_gpc_w),
      .emit_guest_len_o     (nano_emit_glen_w),
      .emit_next_guest_pc_o (nano_emit_next_gpc_w),
      .emit_is_cstack_o     (nano_emit_is_cs_w),
      .emit_cstack_taken_o  (nano_emit_cs_taken_w),
      .emit_is_vec128_o     (nano_emit_is_v128_w),
      .emit_is_mem_o        (nano_emit_is_mem_w),
      .emit_mem_sz_o        (nano_emit_msz_w),
      .emit_uoc_hit_o       (nano_emit_uoc_hit_w),
      .cstack_depth_o       (nano_cstack_depth_o),
      .cstack_top_pc_o      (nano_cstack_top_pc_w),
      .cstack_top_meta_o    (nano_cstack_top_meta_w),
      .linmem_base_i        (chim_linmem_base_i),
      .linmem_limit_i       (chim_linmem_lim_i),
      .linmem_check_valid_i (i08_chk_v_c),
      .linmem_eff_off_i     (i08_eff_c),
      .linmem_static_off_i  (i08_stat_c),
      .linmem_access_sz_i   (i08_sz_c),
      .linmem_oob_trap_o    (nano_linmem_oob_w),
      .linmem_host_addr_o   (nano_linmem_host_w),
      .trap_valid_o         (nano_trap_v_w),
      .trap_cause_o         (nano_trap_cause_w),
      .trap_pc_o            (nano_trap_pc_w),
      .pmu_uoc_hits_o       (nano_pmu_uoc_hits_o),
      .pmu_uoc_misses_o     (nano_pmu_uoc_misses_o),
      .pmu_cstack_ops_o     (nano_pmu_cstack_ops_o),
      .pmu_oob_traps_o      (nano_pmu_oob_traps_o)
  );

  // Generic Direct-Mapped BSRAM Micro-Op Cache (`mcu_bsram_uoc`, R01=0)
  wire        uoc_flush_c = (nano_decode_epoch_o != prev_decode_epoch_q) ||
                            (chim_xcmd_v_i && ((chim_xcmd_op_i == 3'd1) || (chim_xcmd_op_i == 3'd3) ||
                                               (chim_xcmd_op_i == 3'd6) ||
                                               ((chim_xcmd_op_i == 3'd7) && (chim_xcmd_arg_i[1:0] == 2'd1)))) ||
                            fence_i_flush_i;
  logic       uoc_rd_en_c;
  logic [63:0] uoc_rd_pc_c;
  logic       uoc_wr_en_c, uoc_wr_sext64_c, uoc_wr_is_v128_c;
  logic [3:0] uoc_wr_len_c;
  logic [31:0] uoc_wr_aux32_c;
  logic       uoc_rd_hit_w, uoc_rd_is_mem_w, uoc_rd_is_v128_w;
  logic [31:0] uoc_rd_ir_w;
  logic [3:0] uoc_rd_len_w, uoc_rd_msz_w;
  logic [63:0] uoc_rd_aux64_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        uoc_scrub_busy_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mcu_bsram_uoc #(.ENTRIES(BSRAM_UOC_ENTRIES)) u_bsram_uoc (
      .clk_i          (clk_i),
      .rst_i          (rst_i),
      .flush_i        (uoc_flush_c),
      .rd_en_i        (uoc_rd_en_c),
      .rd_pc_i        (uoc_rd_pc_c),
      .wr_en_i        (uoc_wr_en_c),
      .wr_pc_i        (cur_pc_q),
      .wr_ir_i        (cur_ir_q),
      .wr_len_i       (uoc_wr_len_c),
      .wr_aux32_i     (uoc_wr_aux32_c),
      .wr_msz_i       (cf_uoc_fill_q ? cf_uoc_msz_q : cur_nano_msz_q),
      .wr_is_mem_i    (cur_nano_is_mem_q),
      .wr_sext64_i    (uoc_wr_sext64_c),
      .wr_is_vec128_i (uoc_wr_is_v128_c),
      .rd_hit_o       (uoc_rd_hit_w),
      .rd_ir_o        (uoc_rd_ir_w),
      .rd_len_o       (uoc_rd_len_w),
      .rd_aux64_o     (uoc_rd_aux64_w),
      .rd_msz_o       (uoc_rd_msz_w),
      .rd_is_mem_o    (uoc_rd_is_mem_w),
      .rd_is_vec128_o (uoc_rd_is_v128_w),
      .scrub_busy_o   (uoc_scrub_busy_w)
  );

  // =========================================================================
  // 3. Shared LEB128 Decoder, Live Pipelined Stream Signals & Microcode Sequencer
  // =========================================================================
  // Pure local fe_st_q decode (`fe_st_q >= FE_STREAM` covers all streamed pipe states; severs chim_mode_key_q!)
  assign in_guest_pipe_o = (fe_st_q >= FE_STREAM);

  // Live NZCV (older MEM-stage MUL NZ applied first, then younger EX-stage single-cycle ALU flags!)
  logic [3:0] live_nzcv_c;
  always_comb begin : comb_live_nzcv
    live_nzcv_c = nzcv_q;
    if (mem_mul_nz_i[2]) begin
      live_nzcv_c[3:2] = mem_mul_nz_i[1:0];
    end
    unique case (ex_nzcv_wr_i)
      3'd1: live_nzcv_c       = {ex_nzcv_dat_i[2], ex_nzcv_dat_i[3], ex_nzcv_dat_i[5], ex_nzcv_dat_i[4]};
      3'd2: live_nzcv_c       = {ex_nzcv_dat_i[2], ex_nzcv_dat_i[3], ~ex_nzcv_dat_i[5], ex_nzcv_dat_i[4]};
      3'd3: live_nzcv_c[3:2]  = {ex_nzcv_dat_i[31], (ex_nzcv_dat_i[31:0] == 32'd0)};
      3'd4: live_nzcv_c[1]    = ex_nzcv_dat_i[0];
      3'd5: live_nzcv_c[3:1]  = {ex_nzcv_dat_i[31], (ex_nzcv_dat_i[31:0] == 32'd0), ex_nzcv_dat_i[0]};
      3'd6: live_nzcv_c[3:1]  = {ex_nzcv_dat_i[31], (ex_nzcv_dat_i[31:0] == 32'd0), ex_nzcv_dat_i[31]};
      default: ;
    endcase
  end

  wire        nzcv_wait_c      = id_wr_nzcv_i || ex_wr_nzcv_i;
  wire        tos_wait_c       = pipe_tos_busy_mask_i[tos_ptr_q];
  wire [31:0] live_tos32_c     = (ex_snoop_v_i    && (ex_snoop_slot_i    == tos_ptr_q)) ? ex_snoop_dat_i
                               : (mem_snoop_v_i   && (mem_snoop_slot_i   == tos_ptr_q)) ? mem_snoop_dat_i
                               : (wb_snoop_v_i    && (wb_snoop_slot_i    == tos_ptr_q)) ? wb_snoop_dat_i
                               : (rf_wb_snoop_v_i && (rf_wb_snoop_slot_i == tos_ptr_q)) ? rf_wb_snoop_dat_i
                                                                                        : rat_snoop_q[tos_ptr_q];

  // Stream vs Slow descriptor mux into shared u_ucode_seq (ZERO duplicate sequencer!)
  wire        stream_step0_c   = (fe_st_q == FE_STREAM) && (step_q == 4'd0);
  wire [63:0] eff_pc_c         = stream_step0_c ? stream_pc_q : cur_pc_q;
  /* verilator lint_off UNUSEDSIGNAL */
  wire [63:0] eff_next_pc_c    = stream_step0_c ? (stream_pc_q + {60'd0, uoc_rd_len_w}) : cur_next_pc_q;
  /* verilator lint_on UNUSEDSIGNAL */
  wire [31:0] eff_ir_c         = stream_step0_c ? uoc_rd_ir_w : cur_ir_q;
  wire [63:0] eff_const_c      = stream_step0_c ? uoc_rd_aux64_w : cur_const_q;
  wire [31:0] eff_greg_w_c     = stream_step0_c ? uoc_rd_aux64_w[31:0] : greg_word_q;

  wire        c0_valid_c = (cur_ir_q[6:0] == OP_CUSTOM0);
  wire [2:0]  c0_f3_c    = cur_ir_q[14:12];
  wire [4:0]  c0_sub_c   = cur_ir_q[19:15];
  wire        c0_local_is_vec_c = c0_valid_c && (c0_f3_c == 3'd2) && (c0_sub_c < 5'd4) &&
                                  chim_vloc_mask_i[cur_ir_q[24:20]];

  // Stream-mode descriptor fields (when step_q == 0 on UOC hit)
  wire        s_c0_v_c       = (uoc_rd_ir_w[6:0] == OP_CUSTOM0);
  wire [2:0]  s_f3_c         = uoc_rd_ir_w[14:12];
  wire [4:0]  s_sub_c        = uoc_rd_ir_w[19:15];
  wire        s_loc_vec_c    = s_c0_v_c && (s_f3_c == 3'd2) && (s_sub_c < 5'd4) &&
                               chim_vloc_mask_i[uoc_rd_ir_w[24:20]];
  wire [63:0] s_next_pc_c    = stream_pc_q + {60'd0, uoc_rd_len_w};
  wire [23:0] s_coff_c       = stream_pc_q[23:0] - chim_code_base_i[23:0];

  // Single shared LEB128 decoder
  wire [38:0] leb_in_bytes_c  = (fe_st_q == FE_V128_SEQ)
                              ? ((vsub_sublen_q == 4'd1) ? guest_bytes_q[62:24] : {7'd0, guest_bytes_q[63:32]})
                              : (c0_f3_c == 3'd3) ? guest_bytes_q[54:16] : guest_bytes_q[46:8];
  wire        leb_is_signed_c = (fe_st_q != FE_V128_SEQ) && (c0_f3_c == 3'd1) && cur_ir_q[24];
  wire        leb_is_64_c     = (fe_st_q != FE_V128_SEQ) && (c0_f3_c == 3'd1) && cur_ir_q[25];
  wire [67:0] leb_shared_c    = decode_leb128(leb_in_bytes_c, leb_is_signed_c, leb_is_64_c);
  wire        leb64_cont_c    = cur_ir_q[25] && guest_bytes_q[15] && guest_bytes_q[23] &&
                                guest_bytes_q[31] && guest_bytes_q[39] && guest_bytes_q[47];

  // PC-relative & branch target calculations (pure frontend fetch/PC math, shared by Stream + Slow!)
  wire [23:0] cur_coff_c   = cur_pc_q[23:0] - chim_code_base_i[23:0];
  wire [31:0] greg_pcrel_c = (({eff_pc_c[31:2], 2'b00} + 32'd4) - chim_linmem_base_i[31:0])
                           + {22'd0, eff_greg_w_c[7:0], 2'b00};
  wire [31:0] cur_lr_val_c = (eff_next_pc_c[31:0] - chim_linmem_base_i[31:0]) | 32'd1;

  logic signed [63:0] greg_br_disp_c;
  always_comb begin : comb_greg_br_disp
    logic [9:0]  d10;
    logic [12:0] d13;
    logic [25:0] d26;
    logic s_v, i1_v, i2_v;
    d10  = {eff_greg_w_c[7], eff_greg_w_c[7:0], 1'b0} + 10'd4;
    d13  = {eff_greg_w_c[10], eff_greg_w_c[10:0], 1'b0} + 13'd4;
    s_v  = eff_greg_w_c[10];
    i1_v = ~(eff_greg_w_c[29] ^ s_v);
    i2_v = ~(eff_greg_w_c[27] ^ s_v);
    d26  = {s_v, s_v, i1_v, i2_v, eff_greg_w_c[9:0], eff_greg_w_c[26:16], 1'b0} + 26'd4;
    unique case (eff_ir_c[21:20])
      2'd0:    greg_br_disp_c = {{54{d10[9]}}, d10};
      2'd1:    greg_br_disp_c = {{51{d13[12]}}, d13};
      default: greg_br_disp_c = {{38{d26[25]}}, d26};
    endcase
  end
  wire [63:0] greg_br_tgt_c = eff_pc_c + greg_br_disp_c;

  // Return-stack top unpack
  wire [41:0] ret_top_c  = ret_stk_q[call_sp_q - 4'd1];
  wire [8:0]  ret_osp_c  = {1'b0, ret_top_c[39:32]};
  wire        ret_ar_c   = (ret_top_c[41:40] != 2'd0);
  wire [63:0] ret_rpc_c  = chim_code_base_i + {40'd0, ret_top_c[23:0]};

  // Pure Microcode Sequencer Instance (ZERO execution units!)
  logic        seq_uop_v_w, seq_is_last_w, seq_cap_sh_w, seq_cap_grow_w, seq_cap_pc_w, seq_need_push_w;
  logic [31:0] seq_uop_insn_w;
  fe_sideband_t seq_uop_sb_w;
  logic [1:0]  seq_need_ops_w;
  logic signed [2:0] seq_stack_delta_w;

  mcu_chimera_ucode_seq u_ucode_seq (
      .cur_ir_i       (eff_ir_c),
      .greg_word_i    (eff_greg_w_c),
      .gsubop_entry_i (gsubop_tbl_q[eff_greg_w_c[9:6]]),
      .const_val_i    (eff_const_c),
      .pcrel_off_i    (greg_pcrel_c),
      .cur_lr_val_i   (cur_lr_val_c),
      .mem_pages_i    (chim_linmem_lim_i[31:16]),
      .frame_bank_i   (frame_bank_c),
      .tos_r_i        (tos_r_c),
      .nos_r_i        (nos_r_c),
      .ths_r_i        (ths_r_c),
      .push_r_i       (push_r_c),
      .nzcv_i         (live_nzcv_c),
      .saved_cin_i    (saved_cin_q),
      .step_i         (step_q),
      .sh_amt_i       (sh_amt_q),
      .imm_fn_ov_i    (imm_fn_ov_q),
      .uop_valid_o    (seq_uop_v_w),
      .uop_insn32_o   (seq_uop_insn_w),
      .uop_sb_o       (seq_uop_sb_w),
      .uop_is_last_o  (seq_is_last_w),
      .uop_cap_sh_o   (seq_cap_sh_w),
      .uop_cap_grow_o (seq_cap_grow_w),
      .uop_cap_pc_o   (seq_cap_pc_w),
      .need_ops_o     (seq_need_ops_w),
      .need_push_o    (seq_need_push_w),
      .stack_delta_o  (seq_stack_delta_w)
  );

  // Fast Stream Eligibility Classification (1.00 uop/cyc UOC-hit streaming across ALL hot ops!)
  wire s_is_drop_c      = s_c0_v_c && (s_f3_c == 3'd0) && (s_sub_c == 5'd4);
  wire s_is_block_c     = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd0) && (gcsp_q < 8'd128);
  wire s_is_loop_c      = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd1) && (gcsp_q < 8'd128);
  wire s_is_if_c        = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd2) && (gcsp_q < 8'd128) && (rat_cnt_q != 4'd0);
  wire s_is_if_fill_c   = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd2) && (gcsp_q < 8'd128) && (rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0);
  wire s_is_else_c      = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd3);
  wire s_is_end_fast_c  = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd4) && (gcsp_q > frame_gcsp_base_q);
  wire s_is_ret_fast_c  = s_c0_v_c && (s_f3_c == 3'd5) &&
                          (((s_sub_c == 5'd4) && (gcsp_q <= frame_gcsp_base_q)) || (s_sub_c == 5'd8)) &&
                          (call_sp_q != 4'd0);
  wire s_is_br_c        = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd5);
  wire s_is_br_if_c     = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd6) && (rat_cnt_q != 4'd0);
  wire s_is_br_if_fill_c= s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd6) && (rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0);
  wire s_is_call_c      = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd9);
  wire s_is_call_ind_c  = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd10) && (rat_cnt_q != 4'd0);
  wire s_is_cind_fill_c = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd10) && (rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0);
  wire s_is_greg_b_c    = s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd2) && (uoc_rd_ir_w[21:20] == 2'd1);
  wire s_is_greg_bcc_c  = s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd2) && (uoc_rd_ir_w[21:20] == 2'd0);
  wire s_is_greg_bl_c   = (eff_ir_c[6:0] == OP_CUSTOM0) && (eff_ir_c[14:12] == 3'd6) &&
                          (eff_ir_c[19:15] == 5'd2) && (eff_ir_c[21:20] == 2'd2);
  wire s_is_pp_c        = s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd3);

  wire s_if_push_gc_c   = (live_tos32_c != 32'd0) || (uoc_rd_aux64_w[31:16] != 16'd0);
  wire [63:0] s_if_next_pc_c = (live_tos32_c != 32'd0)            ? s_next_pc_c
                             : (uoc_rd_aux64_w[31:16] != 16'd0)   ? (chim_code_base_i + {48'd0, uoc_rd_aux64_w[31:16]})
                                                                  : (chim_code_base_i + {48'd0, uoc_rd_aux64_w[15:0]});

  wire s_ret_1cyc_c     = !ret_ar_c || (osp_total_c == (ret_osp_c + 9'd1));

  wire s_is_0uop_fast_c = s_is_drop_c || s_is_block_c || s_is_loop_c || s_is_if_c || s_is_else_c ||
                          s_is_end_fast_c || s_is_ret_fast_c || s_is_br_c || s_is_br_if_c ||
                          s_is_call_c || s_is_call_ind_c || s_is_greg_b_c || s_is_greg_bcc_c || s_is_pp_c;

  wire s_seq_needs_cin_c = seq_uop_sb_w.alu_ext_v &&
                           ((seq_uop_sb_w.alu_ext_op == ALU_EXT_ADD_CARRY) ||
                            (seq_uop_sb_w.alu_ext_op == ALU_EXT_SUB_BORROW));
  wire s_seq_class_ok_c  = s_c0_v_c && !s_is_drop_c && !s_loc_vec_c &&
                           (s_f3_c != 3'd4) && (s_f3_c != 3'd5) && (s_f3_c != 3'd7) &&
                           !((s_f3_c == 3'd6) && (s_sub_c == 5'd2) && (uoc_rd_ir_w[21:20] < 2'd2)) &&
                           !((s_f3_c == 3'd6) && (s_sub_c == 5'd3));
  wire s_need_rat_spill_c= s_seq_class_ok_c && seq_uop_v_w && !seq_cap_grow_w &&
                           seq_need_push_w && (rat_cnt_q == 4'd8);
  wire s_need_rat_fill_c = ((s_seq_class_ok_c && seq_uop_v_w && !seq_cap_grow_w &&
                            (rat_cnt_q < {2'b00, seq_need_ops_w}) && (osp_mem_q != 9'd0)) &&
                           !s_need_rat_spill_c) ||
                           s_is_if_fill_c || s_is_br_if_fill_c || s_is_cind_fill_c;
  wire s_rat_ok_c        = !(seq_need_push_w && (rat_cnt_q == 4'd8)) &&
                           !((rat_cnt_q < {2'b00, seq_need_ops_w}) && (osp_mem_q != 9'd0));
  // Stream ALL micro-ops including reg-branch/PC writes (`seq_cap_pc_w`) & variable shifts (`seq_cap_sh_w`)!
  wire s_uop_stream_ok_c = s_seq_class_ok_c && seq_uop_v_w && !seq_cap_grow_w && s_rat_ok_c;

  wire [63:0] uoc_hit_inc_c = cold_replay_q ? 64'd0 : 64'd1;

  // Cold UOC-miss -> immediate FE_STREAM replay (executes freshly-cached ops at 1.00 uop/cyc
  // instead of slow CORE_EXEC / FE_PP_SEQ / FE_CALL_SETUP, with honest cold_replay_q PMU gating!)
  wire disp_cold_stream_c = !cur_from_uoc_q && uoc_wr_en_c && BSRAM_UOC_EN &&
                            nano_active_valid_o && !uoc_scrub_busy_w && !uoc_flush_c &&
                            c0_valid_c && !c0_local_is_vec_c &&
                            !((c0_f3_c == 3'd0) && (c0_sub_c == 5'd4)) &&
                            !((c0_f3_c == 3'd1) && leb64_cont_c) &&
                            (c0_f3_c != 3'd4) && (c0_f3_c != 3'd7) &&
                            !((c0_f3_c == 3'd5) && (c0_sub_c != 5'd6) && (c0_sub_c != 5'd9) && (c0_sub_c != 5'd10)) &&
                            !((c0_f3_c == 3'd6) && (c0_sub_c == 5'd2) && (cur_ir_q[21:20] < 2'd2)) &&
                            !seq_cap_grow_w;

  // Streamed Block-Transfer (`FE_STREAM_PP`) Priority-Encoded Next Register & Completion Signals
  wire [3:0]  spp_bit_c       = first_set_bit9(pp_rem_mask_q);
  wire        spp_has_more_c  = (pp_rem_mask_q != 9'd0);
  wire [8:0]  spp_after_mask_c= pp_rem_mask_q & ~(9'd1 << spp_bit_c);
  wire        spp_need_wb_c   = !(pp_is_ldmstm_q && !pp_is_push_q && pp_mask_q[{1'b0, pp_base_reg_q[2:0]}]) &&
                                !(pp_is_push_q && !pp_is_ldmstm_q);
  wire        spp_is_pc_pop_c = !pp_is_push_q && (spp_bit_c == 4'd8) && (pp_extra_reg_q == 4'd15);
  wire        spp_done_now_c  = (pp_cnt_q == 4'd0) ||
                                (pp_did_init_q && spp_has_more_c && (spp_after_mask_c == 9'd0) && !spp_need_wb_c) ||
                                (pp_did_init_q && !spp_has_more_c && spp_need_wb_c && !pp_did_pc_q);

  // Streamed Unwind (`FE_STREAM_UNW`) Alignment Signals
  wire [3:0]  sunw_keep4_c    = unw_tgt_osp_q[3:0] - osp_mem_q[3:0];
  wire [2:0]  sunw_base_p_c   = tos_ptr_q - rat_cnt_q[2:0] + 3'd1;
  wire [2:0]  sunw_dst_p_c    = sunw_base_p_c + sunw_keep4_c[2:0];
  wire        sunw_need_fill_c= (rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0);
  wire        sunw_need_uop_c = !sunw_need_fill_c && (unw_tgt_osp_q > osp_mem_q) && (sunw_dst_p_c != tos_ptr_q);

  // Streamed Pipe Capture Target PC Calculation (Pure-FF `pipe_cap_data_i`!)
  wire [30:0] cap_pc31_c      = pipe_cap_data_i[31:1];
  wire        cap_is_sent_c   = (cap_pc31_c == chim_ret_sentinel_i[31:1]);
  wire        cap_is_oob_c    = !cap_is_sent_c && ({cap_pc31_c, 1'b0} < chim_linmem_base_i[31:0]) &&
                                ({32'd0, cap_pc31_c, 1'b0} >= chim_linmem_lim_i);
  wire [63:0] cap_next_pc_c   = ({cap_pc31_c, 1'b0} < chim_linmem_base_i[31:0])
                              ? (chim_linmem_base_i + {32'd0, cap_pc31_c, 1'b0})
                              : {cur_pc_q[63:32], cap_pc31_c, 1'b0};

  // Pipelined FE -> CORE_NPIPE ID Emission Mux (strictly gated by R16 `nano_active_valid_o`!)
  wire fe_stream_step0_emit_c = (fe_st_q == FE_STREAM) && (step_q == 4'd0) &&
                                nano_active_valid_o && uoc_rd_hit_w &&
                                !irq_take_i && !wdt_exp_i && s_uop_stream_ok_c &&
                                !(s_seq_needs_cin_c && nzcv_wait_c);
  wire fe_stream_spill_emit_c = (fe_st_q == FE_STREAM) && (step_q == 4'd0) &&
                                nano_active_valid_o && uoc_rd_hit_w &&
                                !irq_take_i && !wdt_exp_i && s_need_rat_spill_c;
  wire fe_stream_stepn_emit_c = (fe_st_q == FE_STREAM) && (step_q != 4'd0) &&
                                nano_active_valid_o && seq_uop_v_w;

  always_comb begin : comb_fe_pipe_out
    logic [4:0] pp_xreg_v;
    pp_xreg_v        = (spp_bit_c == 4'd8) ? {1'b0, pp_extra_reg_q} : {1'b0, spp_bit_c};
    fe_pipe_valid_o  = 1'b0;
    fe_pipe_pc_o     = eff_pc_c;
    fe_pipe_insn32_o = seq_uop_insn_w;
    fe_pipe_sb_o     = seq_uop_sb_w;

    if (guest_active_i && nano_active_valid_o) begin
      if (fe_stream_step0_emit_c || fe_stream_stepn_emit_c) begin
        fe_pipe_valid_o       = 1'b1;
        fe_pipe_sb_o.cap_kind = seq_cap_pc_w ? FE_CAP_PC : (seq_cap_sh_w ? FE_CAP_SH : FE_CAP_NONE);
      end else if (fe_stream_spill_emit_c) begin
        fe_pipe_valid_o          = 1'b1;
        fe_pipe_pc_o             = stream_pc_q;
        fe_pipe_insn32_o         = rv_enc_i(12'd0, push_r_c, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
        fe_pipe_sb_o             = '0;
        fe_pipe_sb_o.r1_bank     = BANK_WORK;
        fe_pipe_sb_o.r2_bank     = BANK_WORK;
        fe_pipe_sb_o.rd_bank     = BANK_WORK;
        fe_pipe_sb_o.cap_kind    = FE_CAP_SPILL;
      end else if ((fe_st_q == FE_STREAM_PP) && (pp_cnt_q != 4'd0)) begin
        fe_pipe_pc_o         = cur_pc_q;
        fe_pipe_sb_o         = '0;
        fe_pipe_sb_o.r1_bank = BANK_WORK;
        fe_pipe_sb_o.r2_bank = BANK_WORK;
        fe_pipe_sb_o.rd_bank = BANK_WORK;
        if (!pp_did_init_q) begin
          fe_pipe_valid_o = 1'b1;
          if (pp_is_push_q && !pp_is_ldmstm_q) begin
            fe_pipe_sb_o.r1_bank      = BANK_GREG;
            fe_pipe_sb_o.rd_bank      = BANK_GREG;
            fe_pipe_sb_o.imm_override = 1'b1;
            fe_pipe_sb_o.imm_val      = 64'd0 - {58'd0, pp_cnt_q, 2'b00};
            fe_pipe_sb_o.zext32       = 1'b1;
            fe_pipe_insn32_o          = rv_enc_i(12'd0, 5'd13, 3'b000, 5'd13, mosaic_pkg::OP_IMM);
          end else begin
            fe_pipe_sb_o.r1_bank      = BANK_GREG;
            fe_pipe_sb_o.rd_bank      = BANK_WORK;
            fe_pipe_sb_o.zext32       = 1'b1;
            fe_pipe_insn32_o          = rv_enc_i(12'd0, pp_base_reg_q, 3'b000, REG_T1, mosaic_pkg::OP_IMM);
          end
        end else if (spp_has_more_c) begin
          fe_pipe_valid_o           = 1'b1;
          fe_pipe_sb_o.r1_bank      = (pp_is_push_q && !pp_is_ldmstm_q) ? BANK_GREG : BANK_WORK;
          fe_pipe_sb_o.r2_bank      = BANK_GREG;
          fe_pipe_sb_o.rd_bank      = spp_is_pc_pop_c ? BANK_WORK : BANK_GREG;
          fe_pipe_sb_o.is_linmem    = 1'b1;
          fe_pipe_sb_o.imm_override = 1'b1;
          fe_pipe_sb_o.imm_val      = {58'd0, pp_k_q, 2'b00};
          fe_pipe_sb_o.zext32       = 1'b1;
          fe_pipe_sb_o.cap_kind     = spp_is_pc_pop_c ? FE_CAP_PC : FE_CAP_NONE;
          fe_pipe_sb_o.guest_commit = (spp_after_mask_c == 9'd0) && !spp_need_wb_c && !spp_is_pc_pop_c;
          fe_pipe_insn32_o          = pp_is_push_q
                                    ? rv_enc_s(12'd0, pp_xreg_v, (pp_is_push_q && !pp_is_ldmstm_q) ? 5'd13 : REG_T1,
                                               3'b010, mosaic_pkg::OP_STORE)
                                    : rv_enc_i(12'd0, REG_T1, 3'b110, spp_is_pc_pop_c ? REG_ZERO : pp_xreg_v,
                                               mosaic_pkg::OP_LOAD);
        end else if (spp_need_wb_c) begin
          fe_pipe_valid_o           = 1'b1;
          fe_pipe_sb_o.r1_bank      = BANK_WORK;
          fe_pipe_sb_o.rd_bank      = BANK_GREG;
          fe_pipe_sb_o.imm_override = 1'b1;
          fe_pipe_sb_o.imm_val      = {58'd0, pp_cnt_q, 2'b00};
          fe_pipe_sb_o.zext32       = 1'b1;
          fe_pipe_sb_o.guest_commit = !pp_did_pc_q;
          fe_pipe_insn32_o          = rv_enc_i(12'd0, REG_T1, 3'b000, pp_base_reg_q, mosaic_pkg::OP_IMM);
        end
      end else if (fe_st_q == FE_STREAM_CALL_SETUP) begin
        fe_pipe_pc_o         = cur_pc_q;
        fe_pipe_sb_o         = '0;
        fe_pipe_sb_o.r1_bank = BANK_WORK;
        fe_pipe_sb_o.r2_bank = BANK_WORK;
        fe_pipe_sb_o.rd_bank = 4'd3 + call_sp_q;
        if ((cs_phase_q == 2'd0) && (cs_idx_q != 6'd0) && ((rat_cnt_q != 4'd0) || (osp_mem_q == 9'd0))) begin
          fe_pipe_valid_o  = 1'b1;
          fe_pipe_insn32_o = rv_enc_i(12'd0, (rat_cnt_q != 4'd0) ? tos_r_c : REG_ZERO, 3'b000,
                                      cs_idx_q[4:0] - 5'd1, mosaic_pkg::OP_IMM);
        end else if ((cs_phase_q == 2'd1) && (cs_idx_q < cs_n_locals_q)) begin
          fe_pipe_valid_o  = 1'b1;
          fe_pipe_insn32_o = rv_enc_i(12'd0, REG_ZERO, 3'b000, cs_idx_q[4:0], mosaic_pkg::OP_IMM);
        end
      end else if ((fe_st_q == FE_STREAM_UNW) && sunw_need_uop_c) begin
        fe_pipe_valid_o      = 1'b1;
        fe_pipe_pc_o         = cur_pc_q;
        fe_pipe_sb_o         = '0;
        fe_pipe_sb_o.r1_bank = BANK_WORK;
        fe_pipe_sb_o.r2_bank = BANK_WORK;
        fe_pipe_sb_o.rd_bank = BANK_WORK;
        fe_pipe_insn32_o     = rv_enc_i(12'd0, tos_r_c, 3'b000, {2'b10, sunw_dst_p_c}, mosaic_pkg::OP_IMM);
      end else if ((fe_st_q == FE_STREAM_RAT_FILL) && rat_fill_rd_q) begin
        fe_pipe_valid_o           = 1'b1;
        fe_pipe_pc_o              = stream_pc_q;
        fe_pipe_sb_o              = '0;
        fe_pipe_sb_o.r1_bank      = BANK_WORK;
        fe_pipe_sb_o.r2_bank      = BANK_WORK;
        fe_pipe_sb_o.rd_bank      = BANK_WORK;
        fe_pipe_sb_o.imm_override = 1'b1;
        fe_pipe_sb_o.imm_val      = ost_rd_q;
        fe_pipe_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, fill_r_c, mosaic_pkg::OP_IMM);
      end
    end
  end

  // FE_STREAM_BR Fast Branch Classification (zero-unwind loops, blocks & function-exit returns stay in FE_STREAM!)
  wire [7:0]  sbr_avail_c   = gcsp_q - frame_gcsp_base_q;
  wire [7:0]  sbr_idx_c     = gcsp_q - 8'd1 - gc_br_depth_q;
  wire [8:0]  sbr_tgt_osp_c = {1'b0, gcstk_rd_q[31:24]};
  wire        sbr_keep_c    = gcstk_rd_q[34];
  wire [63:0] sbr_tgt_pc_c  = chim_code_base_i + {40'd0, gcstk_rd_q[23:0]};
  wire        sbr_fast_ok_c = gc_br_is_else_q ||
                              ((gc_br_depth_q < sbr_avail_c) &&
                               (!sbr_keep_c || (osp_total_c == (sbr_tgt_osp_c + 9'd1))));
  wire        sbr_fn_ret_c  = !gc_br_is_else_q && (gc_br_depth_q >= sbr_avail_c) && (call_sp_q != 4'd0);

  // Synchronous Next-Cycle BSRAM UOC Read Drive (zero bubbles across ALL streamed ops!)
  always_comb begin : comb_uoc_rd
    uoc_rd_en_c = 1'b0;
    uoc_rd_pc_c = g_pc_q;
    if (BSRAM_UOC_EN && nano_active_valid_o && guest_active_i && !fe_pipe_abort_i) begin
      if ((fe_st_q == FE_FETCH) && !irq_take_i && !wdt_exp_i) begin
        uoc_rd_en_c = 1'b1;
        uoc_rd_pc_c = g_pc_q;
      end else if (fe_st_q == FE_STREAM) begin
        if (step_q != 4'd0) begin
          if (fe_pipe_ready_i && seq_uop_v_w && seq_is_last_w && !seq_cap_pc_w) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = s_is_greg_bl_c ? greg_br_tgt_c : cur_next_pc_q;
          end
        end else if (uoc_rd_hit_w && !irq_take_i && !wdt_exp_i) begin
          if (s_is_drop_c || s_is_block_c || s_is_loop_c || s_is_end_fast_c) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = s_next_pc_c;
          end else if (s_is_ret_fast_c && s_ret_1cyc_c) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = ret_rpc_c;
          end else if (s_is_if_c && !tos_wait_c) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = s_if_next_pc_c;
          end else if (s_is_br_if_c && !tos_wait_c && (live_tos32_c == 32'd0)) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = s_next_pc_c;
          end else if (s_is_greg_b_c) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = greg_br_tgt_c;
          end else if (s_is_greg_bcc_c && !nzcv_wait_c) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = eval_cond4(eff_greg_w_c[11:8], live_nzcv_c) ? greg_br_tgt_c : s_next_pc_c;
          end else if (fe_stream_step0_emit_c && fe_pipe_ready_i && seq_is_last_w && !seq_cap_pc_w) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = s_is_greg_bl_c ? greg_br_tgt_c : s_next_pc_c;
          end
        end
      end else if (fe_st_q == FE_STREAM_BR) begin
        if (sbr_fast_ok_c) begin
          uoc_rd_en_c = 1'b1;
          uoc_rd_pc_c = sbr_tgt_pc_c;
        end else if (sbr_fn_ret_c && s_ret_1cyc_c) begin
          uoc_rd_en_c = 1'b1;
          uoc_rd_pc_c = ret_rpc_c;
        end
      end else if (fe_st_q == FE_STREAM_PP) begin
        if ((pp_cnt_q == 4'd0) || (fe_pipe_ready_i && spp_done_now_c)) begin
          uoc_rd_en_c = 1'b1;
          uoc_rd_pc_c = cur_next_pc_q;
        end
      end else if ((fe_st_q == FE_STREAM_CAP) && pipe_cap_v_i && (pipe_cap_kind_i == cap_mode_q)) begin
        if ((cap_mode_q == FE_CAP_PC) && !cap_is_sent_c && !cap_is_oob_c) begin
          uoc_rd_en_c = 1'b1;
          uoc_rd_pc_c = cap_next_pc_c;
        end else if ((cap_mode_q == FE_CAP_SPILL) && (rat_ret_st_q == FE_STREAM)) begin
          uoc_rd_en_c = 1'b1;
          uoc_rd_pc_c = stream_pc_q;
        end
      end else if ((fe_st_q == FE_STREAM_CALL_RD) && (!gcall_is_ind_q || gcall_phase_q)) begin
        if (ftbl_rd_q[45] && (call_sp_q < 4'd13) && (osp_total_c >= {4'd0, ftbl_rd_q[28:24]}) &&
            (ftbl_rd_q[28:24] == 5'd0) && (ftbl_rd_q[34:29] == 6'd0)) begin
          uoc_rd_en_c = 1'b1;
          uoc_rd_pc_c = chim_code_base_i + {40'd0, ftbl_rd_q[23:0]};
        end
      end else if (fe_st_q == FE_STREAM_CALL_SETUP) begin
        if (fe_pipe_ready_i && (
            ((cs_phase_q == 2'd0) && (cs_idx_q == 6'd1) && ((rat_cnt_q != 4'd0) || (osp_mem_q == 9'd0)) &&
             ({1'b0, cs_n_params_q} >= cs_n_locals_q)) ||
            ((cs_phase_q == 2'd1) && (cs_idx_q < cs_n_locals_q) && ((cs_idx_q + 6'd1) >= cs_n_locals_q))
           )) begin
          uoc_rd_en_c = 1'b1;
          uoc_rd_pc_c = cs_tgt_pc_q;
        end else if ((cs_phase_q == 2'd1) && (cs_idx_q >= cs_n_locals_q)) begin
          uoc_rd_en_c = 1'b1;
          uoc_rd_pc_c = cs_tgt_pc_q;
        end
      end else if (fe_st_q == FE_STREAM_UNW) begin
        if (!sunw_need_fill_c && (!sunw_need_uop_c || fe_pipe_ready_i)) begin
          uoc_rd_en_c = 1'b1;
          uoc_rd_pc_c = unw_tgt_pc_q;
        end
      end else if ((fe_st_q == FE_STREAM_RAT_FILL) && rat_fill_rd_q && fe_pipe_ready_i && (rat_ret_st_q == FE_STREAM)) begin
        uoc_rd_en_c = 1'b1;
        uoc_rd_pc_c = stream_pc_q;
      end
    end
  end

  // =========================================================================
  // 4. Unified Micro-Op Output Mux (All FE Helper Sequences -> Native RV64!)
  // =========================================================================
  always_comb begin : comb_fe_uop_mux
    logic [2:0] keep3_v;
    logic [2:0] base_p_v, dst_p_v;
    logic [4:0] xreg_v;
    logic       is_pc_pop_v;

    keep3_v                = 3'd0;
    base_p_v               = 3'd0;
    dst_p_v                = 3'd0;
    xreg_v                 = 5'd0;
    is_pc_pop_v            = 1'b0;
    fe_uop_valid_o         = 1'b0;
    fe_uop_insn32_o        = 32'h0000_0013;
    fe_uop_sb_o            = '0;
    fe_uop_sb_o.r1_bank    = BANK_WORK;
    fe_uop_sb_o.r2_bank    = BANK_WORK;
    fe_uop_sb_o.rd_bank    = BANK_WORK;

    if (guest_active_i && !uop_issued_q) begin
      unique case (fe_st_q)
        FE_ISSUE_UOP: begin
          fe_uop_valid_o  = seq_uop_v_w;
          fe_uop_insn32_o = seq_uop_insn_w;
          fe_uop_sb_o     = seq_uop_sb_w;
        end

        FE_RAT_SPILL: begin // ADDI x0, OLDEST (push_r_c), 0 -> backend_res written to ostack_mem
          fe_uop_valid_o  = 1'b1;
          fe_uop_insn32_o = rv_enc_i(12'd0, push_r_c, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
        end

        FE_RAT_FILL: begin // Cycle 0 reads ostack_mem, Cycle 1 emits ADDI fill_r_c, x0, ost_rd_q
          if (rat_fill_rd_q) begin
            fe_uop_valid_o           = 1'b1;
            fe_uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, fill_r_c, mosaic_pkg::OP_IMM);
            fe_uop_sb_o.imm_override = 1'b1;
            fe_uop_sb_o.imm_val      = ost_rd_q;
          end
        end

        FE_TOS_RD: begin
          if (tos_act_q == 4'd6) begin // Read register-bank guest r0 (Bank 2 reg 0) for sentinel return!
            fe_uop_valid_o      = 1'b1;
            fe_uop_sb_o.r1_bank = BANK_GREG;
            fe_uop_insn32_o     = rv_enc_i(12'd0, 5'd0, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
          end else if (tos_act_q == 4'd7) begin // Push vpu_rsp_sca (tos_val_q) onto Stack-RAT!
            if (rat_cnt_q < 4'd8) begin
              fe_uop_valid_o           = 1'b1;
              fe_uop_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, push_r_c, mosaic_pkg::OP_IMM);
              fe_uop_sb_o.imm_override = 1'b1;
              fe_uop_sb_o.imm_val      = tos_val_q;
              fe_uop_sb_o.guest_commit = 1'b1;
            end
          end else if ((rat_cnt_q != 4'd0) || (osp_mem_q == 9'd0)) begin // Read TOS (Bank 1 tos_r_c)
            fe_uop_valid_o  = 1'b1;
            fe_uop_insn32_o = rv_enc_i(12'd0, (rat_cnt_q != 4'd0) ? tos_r_c : REG_ZERO, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
          end
        end

        FE_CALL_SETUP: begin
          if ((cs_phase_q == 2'd0) && (cs_idx_q != 6'd0)) begin
            if ((rat_cnt_q != 4'd0) || (osp_mem_q == 9'd0)) begin
              // Pop arg[cs_idx - 1] from TOS -> Bank(call_sp + 3)[cs_idx - 1]
              fe_uop_valid_o      = 1'b1;
              fe_uop_sb_o.r1_bank = BANK_WORK;
              fe_uop_sb_o.rd_bank = 4'd3 + call_sp_q;
              fe_uop_insn32_o     = rv_enc_i(12'd0, (rat_cnt_q != 4'd0) ? tos_r_c : REG_ZERO, 3'b000,
                                             cs_idx_q[4:0] - 5'd1, mosaic_pkg::OP_IMM);
            end
          end else if ((cs_phase_q == 2'd1) && (cs_idx_q < cs_n_locals_q)) begin
            // Zero callee local[cs_idx] -> Bank(call_sp + 3)[cs_idx]
            fe_uop_valid_o      = 1'b1;
            fe_uop_sb_o.r1_bank = BANK_WORK;
            fe_uop_sb_o.rd_bank = 4'd3 + call_sp_q;
            fe_uop_insn32_o     = rv_enc_i(12'd0, REG_ZERO, 3'b000, cs_idx_q[4:0], mosaic_pkg::OP_IMM);
          end
        end

        FE_UNWIND: begin
          // Only needs 1 ADDI move when keep_arity=1 and target_osp > osp_mem_q and not already at target!
          if (unw_keep_q && (rat_cnt_q != 4'd0) && (unw_tgt_osp_q > osp_mem_q)) begin
            keep3_v  = unw_tgt_osp_q[2:0] - osp_mem_q[2:0];
            base_p_v = tos_ptr_q - rat_cnt_q[2:0] + 3'd1;
            dst_p_v  = base_p_v + keep3_v;
            if ((osp_total_c != (unw_tgt_osp_q + 9'd1)) && (dst_p_v != tos_ptr_q)) begin
              fe_uop_valid_o  = 1'b1;
              fe_uop_insn32_o = rv_enc_i(12'd0, tos_r_c, 3'b000, {2'b10, dst_p_v}, mosaic_pkg::OP_IMM);
            end
          end
        end

        FE_PP_SEQ: begin
          // PUSH/POP/STMIA/LDMIA via standard RV64 ADDI + SW/LWU (is_linmem=1)!
          if (!pp_did_init_q) begin
            if (pp_is_push_q && !pp_is_ldmstm_q) begin
              // PUSH: ADDI SP, SP, -(4*cnt)
              fe_uop_valid_o           = 1'b1;
              fe_uop_sb_o.r1_bank      = BANK_GREG;
              fe_uop_sb_o.rd_bank      = BANK_GREG;
              fe_uop_sb_o.imm_override = 1'b1;
              fe_uop_sb_o.imm_val      = 64'd0 - {58'd0, pp_cnt_q, 2'b00};
              fe_uop_sb_o.zext32       = 1'b1;
              fe_uop_insn32_o          = rv_enc_i(12'd0, 5'd13, 3'b000, 5'd13, mosaic_pkg::OP_IMM);
            end else begin
              // POP/STMIA/LDMIA: snapshot base reg into Bank 1 t1 (REG_T1)
              fe_uop_valid_o      = 1'b1;
              fe_uop_sb_o.r1_bank = BANK_GREG;
              fe_uop_sb_o.rd_bank = BANK_WORK;
              fe_uop_sb_o.zext32  = 1'b1;
              fe_uop_insn32_o     = rv_enc_i(12'd0, pp_base_reg_q, 3'b000, REG_T1, mosaic_pkg::OP_IMM);
            end
          end else if (pp_idx_q < 4'd9) begin
            if (pp_mask_q[pp_idx_q]) begin
              xreg_v      = (pp_idx_q == 4'd8) ? {1'b0, pp_extra_reg_q} : {1'b0, pp_idx_q};
              is_pc_pop_v = !pp_is_push_q && (pp_idx_q == 4'd8) && (pp_extra_reg_q == 4'd15);
              fe_uop_valid_o           = 1'b1;
              fe_uop_sb_o.r1_bank      = (pp_is_push_q && !pp_is_ldmstm_q) ? BANK_GREG : BANK_WORK;
              fe_uop_sb_o.r2_bank      = BANK_GREG;
              fe_uop_sb_o.rd_bank      = is_pc_pop_v ? BANK_WORK : BANK_GREG;
              fe_uop_sb_o.is_linmem    = 1'b1;
              fe_uop_sb_o.imm_override = 1'b1;
              fe_uop_sb_o.imm_val      = {58'd0, pp_k_q, 2'b00};
              fe_uop_sb_o.zext32       = 1'b1;
              fe_uop_insn32_o          = pp_is_push_q
                                       ? rv_enc_s(12'd0, xreg_v, (pp_is_push_q && !pp_is_ldmstm_q) ? 5'd13 : REG_T1,
                                                  3'b010, mosaic_pkg::OP_STORE)
                                       : rv_enc_i(12'd0, REG_T1, 3'b110, is_pc_pop_v ? REG_ZERO : xreg_v,
                                                  mosaic_pkg::OP_LOAD);
            end
          end else begin
            // Final base writeback for POP/STMIA/LDMIA (skip if LDMIA loaded base reg itself!)
            if (!(pp_is_ldmstm_q && !pp_is_push_q && pp_mask_q[{1'b0, pp_base_reg_q[2:0]}]) &&
                !(pp_is_push_q && !pp_is_ldmstm_q)) begin
              fe_uop_valid_o           = 1'b1;
              fe_uop_sb_o.r1_bank      = BANK_WORK;
              fe_uop_sb_o.rd_bank      = BANK_GREG;
              fe_uop_sb_o.imm_override = 1'b1;
              fe_uop_sb_o.imm_val      = {58'd0, pp_cnt_q, 2'b00};
              fe_uop_sb_o.zext32       = 1'b1;
              fe_uop_sb_o.guest_commit = !pp_did_pc_q;
              fe_uop_insn32_o          = rv_enc_i(12'd0, REG_T1, 3'b000, pp_base_reg_q, mosaic_pkg::OP_IMM);
            end
          end
        end

        default: ;
      endcase
    end
  end

  // =========================================================================
  // 5. BSRAM Table Port Steering & Synchronous 1R1W Arrays
  // =========================================================================
  always_comb begin : comb_uoc_wr
    uoc_wr_en_c      = 1'b0;
    uoc_wr_len_c     = cur_glen_q;
    uoc_wr_aux32_c   = 32'd0;
    uoc_wr_sext64_c  = 1'b0;
    uoc_wr_is_v128_c = cur_nano_is_v128_q;
    if (BSRAM_UOC_EN) begin
      if (cf_uoc_fill_q) begin
        uoc_wr_en_c    = 1'b1;
        uoc_wr_len_c   = 4'd2;
        uoc_wr_aux32_c = cf_uoc_aux_q;
      end else if ((fe_st_q == FE_DISPATCH) && !cur_from_uoc_q && c0_valid_c) begin
        if ((c0_f3_c == 3'd0) || (c0_f3_c == 3'd4)) begin
          uoc_wr_en_c = 1'b1;
        end else if ((c0_f3_c == 3'd1) && !leb64_cont_c) begin
          uoc_wr_en_c     = 1'b1;
          uoc_wr_len_c    = 4'd1 + leb_shared_c[67:64];
          uoc_wr_aux32_c  = leb_shared_c[31:0];
          uoc_wr_sext64_c = cur_ir_q[25] && (leb_shared_c[63:32] == {32{leb_shared_c[31]}});
          if (cur_ir_q[25] && (leb_shared_c[63:32] != {32{leb_shared_c[31]}})) uoc_wr_en_c = 1'b0;
        end else if (c0_f3_c == 3'd2) begin
          uoc_wr_en_c    = 1'b1;
          uoc_wr_len_c   = ((c0_sub_c[2:0] == 3'd4) || (c0_sub_c[2:0] == 3'd5)) ? (4'd1 + leb_shared_c[67:64]) : cur_glen_q;
          uoc_wr_aux32_c = leb_shared_c[31:0];
        end else if (c0_f3_c == 3'd3) begin
          uoc_wr_en_c    = 1'b1;
          uoc_wr_len_c   = 4'd2 + leb_shared_c[67:64];
          uoc_wr_aux32_c = leb_shared_c[31:0];
        end else if ((c0_f3_c == 3'd5) && ((c0_sub_c == 5'd1) || (c0_sub_c == 5'd3) || (c0_sub_c == 5'd4) ||
                                            (c0_sub_c == 5'd5) || (c0_sub_c == 5'd6) || (c0_sub_c == 5'd8) ||
                                            (c0_sub_c == 5'd9) || (c0_sub_c == 5'd10))) begin
          uoc_wr_en_c    = 1'b1;
          uoc_wr_len_c   = (c0_sub_c == 5'd9)  ? (4'd1 + leb_shared_c[67:64])
                         : (c0_sub_c == 5'd10) ? (4'd2 + leb_shared_c[67:64]) : cur_glen_q;
          uoc_wr_aux32_c = leb_shared_c[31:0];
        end else if (c0_f3_c == 3'd6) begin
          uoc_wr_en_c    = 1'b1;
          uoc_wr_aux32_c = guest_bytes_q[31:0];
        end
      end
    end
  end

  always_comb begin : comb_bsram_ctrl
    logic [7:0]  br_d_v;
    br_d_v        = 8'd0;
    ost_we_c      = 1'b0; ost_waddr_c   = 8'd0; ost_wdata_c   = 64'd0;
    ost_re_c      = 1'b0; ost_raddr_c   = 8'd0;
    gcstk_we_c    = 1'b0; gcstk_waddr_c = 7'd0; gcstk_wdata_c = 36'd0;
    gcstk_re_c    = 1'b0; gcstk_raddr_c = 7'd0;
    ftbl_we_c     = 1'b0; ftbl_waddr_c  = 7'd0; ftbl_wdata_c  = 46'd0;
    ftbl_re_c     = 1'b0; ftbl_raddr_c  = 7'd0;
    itbl_we_c     = 1'b0; itbl_waddr_c  = 6'd0; itbl_wdata_c  = 16'd0;
    itbl_re_c     = 1'b0; itbl_raddr_c  = 6'd0;

    if (host_csr_wr_en_i) begin
      if (host_csr_addr_i == CSR_CHIM_FTBL_WR) begin
        ftbl_we_c = 1'b1; ftbl_waddr_c = host_csr_wdata_i[63:57]; ftbl_wdata_c = host_csr_wdata_i[45:0];
      end else if ((host_csr_addr_i == CSR_CHIM_ITBL_WR) && !host_csr_wdata_i[63]) begin
        itbl_we_c = 1'b1; itbl_waddr_c = host_csr_wdata_i[21:16]; itbl_wdata_c = host_csr_wdata_i[15:0];
      end
    end else if (guest_active_i) begin
      if ((fe_st_q == FE_RAT_SPILL) && uop_issued_q && backend_done_i) begin
        ost_we_c    = 1'b1;
        ost_waddr_c = osp_mem_q[7:0];
        ost_wdata_c = backend_res_i;
      end else if ((fe_st_q == FE_STREAM_CAP) && (cap_mode_q == FE_CAP_SPILL) &&
                   pipe_cap_v_i && (pipe_cap_kind_i == FE_CAP_SPILL)) begin
        ost_we_c    = 1'b1;
        ost_waddr_c = osp_mem_q[7:0];
        ost_wdata_c = pipe_cap_data_i;
      end
      if ((fe_st_q == FE_RAT_FILL) && !rat_fill_rd_q && (osp_mem_q != 9'd0)) begin
        ost_re_c    = 1'b1;
        ost_raddr_c = osp_mem_q[7:0] - 8'd1;
      end else if ((fe_st_q == FE_STREAM) && (step_q == 4'd0) && uoc_rd_hit_w && !irq_take_i && !wdt_exp_i &&
                   s_need_rat_fill_c) begin
        ost_re_c    = 1'b1;
        ost_raddr_c = osp_mem_q[7:0] - 8'd1;
      end else if ((fe_st_q == FE_STREAM_CALL_SETUP) && (cs_phase_q == 2'd0) && (cs_idx_q != 6'd0) &&
                   (rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0)) begin
        ost_re_c    = 1'b1;
        ost_raddr_c = osp_mem_q[7:0] - 8'd1;
      end else if ((fe_st_q == FE_STREAM_UNW) && sunw_need_fill_c) begin
        ost_re_c    = 1'b1;
        ost_raddr_c = osp_mem_q[7:0] - 8'd1;
      end

      // GCStk / FTBL / ITBL reads & writes (both FE_STREAM fast path and slow FE_DISPATCH!)
      if ((fe_st_q == FE_STREAM) && (step_q == 4'd0) && uoc_rd_hit_w && !irq_take_i && !wdt_exp_i) begin
        if (s_is_block_c) begin
          gcstk_we_c    = 1'b1;
          gcstk_waddr_c = gcsp_q[6:0];
          gcstk_wdata_c = {1'b0, uoc_rd_aux64_w[24], 2'd0, osp_total_c[7:0], uoc_rd_aux64_w[23:0]};
        end else if (s_is_if_c && !tos_wait_c && s_if_push_gc_c) begin
          gcstk_we_c    = 1'b1;
          gcstk_waddr_c = gcsp_q[6:0];
          gcstk_wdata_c = {1'b0, uoc_rd_msz_w[0], 2'd0, (osp_total_c[7:0] - 8'd1), 8'd0, uoc_rd_aux64_w[15:0]};
        end else if (s_is_loop_c) begin
          gcstk_we_c    = 1'b1;
          gcstk_waddr_c = gcsp_q[6:0];
          gcstk_wdata_c = {1'b1, 1'b0, 2'd0, osp_total_c[7:0], s_coff_c + 24'd2};
        end else if (s_is_else_c) begin
          gcstk_re_c    = 1'b1;
          gcstk_raddr_c = (gcsp_q > frame_gcsp_base_q) ? (gcsp_q[6:0] - 7'd1) : 7'd0;
        end else if (s_is_br_c || (s_is_br_if_c && !tos_wait_c && (live_tos32_c != 32'd0))) begin
          gcstk_re_c    = 1'b1;
          gcstk_raddr_c = (gcsp_q > (frame_gcsp_base_q + uoc_rd_ir_w[27:20]))
                        ? (gcsp_q[6:0] - 7'd1 - uoc_rd_ir_w[26:20]) : 7'd0;
        end else if (s_is_call_c) begin
          ftbl_re_c    = 1'b1;
          ftbl_raddr_c = uoc_rd_aux64_w[6:0];
        end else if (s_is_call_ind_c && !tos_wait_c) begin
          itbl_re_c    = 1'b1;
          itbl_raddr_c = live_tos32_c[5:0];
        end
      end else if ((fe_st_q == FE_STREAM_CALL_RD) && gcall_is_ind_q && !gcall_phase_q) begin
        ftbl_re_c    = 1'b1;
        ftbl_raddr_c = itbl_rd_q[6:0];
      end else if ((fe_st_q == FE_DISPATCH) && (c0_f3_c == 3'd5)) begin
        if ((c0_sub_c == 5'd0) && cur_from_uoc_q && (gcsp_q < 8'd128)) begin
          gcstk_we_c    = 1'b1;
          gcstk_waddr_c = gcsp_q[6:0];
          gcstk_wdata_c = {1'b0, cur_const_q[24], 2'd0, osp_total_c[7:0], cur_const_q[23:0]};
        end else if ((c0_sub_c == 5'd1) && (gcsp_q < 8'd128)) begin
          gcstk_we_c    = 1'b1;
          gcstk_waddr_c = gcsp_q[6:0];
          gcstk_wdata_c = {1'b1, 1'b0, 2'd0, osp_total_c[7:0], cur_next_pc_q[23:0] - chim_code_base_i[23:0]};
        end else if (c0_sub_c == 5'd3) begin
          gcstk_re_c    = 1'b1;
          gcstk_raddr_c = (gcsp_q > frame_gcsp_base_q) ? (gcsp_q[6:0] - 7'd1) : 7'd0;
        end else if (c0_sub_c == 5'd5) begin
          gcstk_re_c    = 1'b1;
          gcstk_raddr_c = (gcsp_q > (frame_gcsp_base_q + cur_ir_q[27:20]))
                        ? (gcsp_q[6:0] - 7'd1 - cur_ir_q[26:20]) : 7'd0;
        end else if (c0_sub_c == 5'd9) begin
          ftbl_re_c    = 1'b1;
          ftbl_raddr_c = cur_from_uoc_q ? cur_const_q[6:0] : leb_shared_c[6:0];
        end
      end else if ((fe_st_q == FE_CF_RD) && g_wb_sent_q && g_wb_ack_i && !g_wb_err_i) begin
        if (!cf_rd_is_if_q && (gcsp_q < 8'd128)) begin
          gcstk_we_c    = 1'b1;
          gcstk_waddr_c = gcsp_q[6:0];
          gcstk_wdata_c = {1'b0, g_wb_dat_i[24], 2'd0, osp_total_c[7:0], g_wb_dat_i[23:0]};
        end else if (cf_rd_is_if_q && (gcsp_q < 8'd128) && ((tos_val_q[31:0] != 32'd0) || (g_wb_dat_i[55:32] != 24'd0))) begin
          gcstk_we_c    = 1'b1;
          gcstk_waddr_c = gcsp_q[6:0];
          gcstk_wdata_c = {1'b0, g_wb_dat_i[24], 2'd0, osp_total_c[7:0], g_wb_dat_i[23:0]};
        end
      end else if ((fe_st_q == FE_TOS_RD) && uop_issued_q && backend_done_i) begin
        if ((tos_act_q == 4'd2) && (backend_res_i[31:0] != 32'd0)) begin // br_if taken!
          gcstk_re_c    = 1'b1;
          gcstk_raddr_c = (gcsp_q > (frame_gcsp_base_q + cur_ir_q[27:20]))
                        ? (gcsp_q[6:0] - 7'd1 - cur_ir_q[26:20]) : 7'd0;
        end else if (tos_act_q == 4'd4) begin // call_indirect -> read itbl
          itbl_re_c    = 1'b1;
          itbl_raddr_c = backend_res_i[5:0];
        end
      end else if ((fe_st_q == FE_BR_TBL) && g_wb_sent_q && g_wb_ack_i && !g_wb_err_i) begin
        br_d_v = gcall_phase_q ? g_wb_dat_i[{g_wb_adr_q[2:0], 3'b000} +: 8] : g_wb_dat_i[47:40];
        if (gcall_phase_q || (gcall_tidx_q >= {16'd0, g_wb_dat_i[39:24]})) begin
          gcstk_re_c    = 1'b1;
          gcstk_raddr_c = (gcsp_q > (frame_gcsp_base_q + br_d_v))
                        ? (gcsp_q[6:0] - 7'd1 - br_d_v[6:0]) : 7'd0;
        end
      end else if ((fe_st_q == FE_GCALL_RD) && gcall_is_ind_q && !gcall_phase_q) begin
        ftbl_re_c    = 1'b1;
        ftbl_raddr_c = itbl_rd_q[6:0];
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_bsram_ostack
    if (ost_we_c) ostack_mem[ost_waddr_c] <= ost_wdata_c;
    if (ost_re_c) ost_rd_q                <= ostack_mem[ost_raddr_c];
  end
  always_ff @(posedge clk_i) begin : ff_bsram_gcstk
    if (gcstk_we_c) gcstk_mem[gcstk_waddr_c] <= gcstk_wdata_c;
    if (gcstk_re_c) gcstk_rd_q               <= gcstk_mem[gcstk_raddr_c];
  end
  always_ff @(posedge clk_i) begin : ff_bsram_ftbl
    if (ftbl_we_c) ftbl_mem[ftbl_waddr_c] <= ftbl_wdata_c;
    if (ftbl_re_c) ftbl_rd_q              <= ftbl_mem[ftbl_raddr_c];
  end
  always_ff @(posedge clk_i) begin : ff_bsram_itbl
    if (itbl_we_c) itbl_mem[itbl_waddr_c] <= itbl_wdata_c;
    if (itbl_re_c) itbl_rd_q              <= itbl_mem[itbl_raddr_c];
  end
  wire vsub_we_c = host_csr_wr_en_i && (host_csr_addr_i == CSR_CHIM_VSUB_CFG);
  wire vsub_re_c = (fe_st_q == FE_DISPATCH) && c0_valid_c && (c0_f3_c == 3'd7);
  always_ff @(posedge clk_i) begin : ff_bsram_vsubop
    if (vsub_we_c) vsubop_mem[host_csr_wdata_i[23:16]] <= host_csr_wdata_i[15:0];
    if (vsub_re_c) vsub_rd_q                           <= vsubop_mem[leb_shared_c[7:0]];
  end

  // =========================================================================
  // 6. VRF Direct Copy & V128 VPU / VMEM Request Builders
  // =========================================================================
  assign g_vrf_re_o    = (fe_st_q == FE_VLOC_XFER) && !vloc_xfer_phase_q;
  assign g_vrf_raddr_o = vloc_xfer_src_q;
  assign g_vrf_we_o    = (fe_st_q == FE_VLOC_XFER) &&  vloc_xfer_phase_q;
  assign g_vrf_waddr_o = vloc_xfer_dst_q;
  assign g_vrf_wdata_o = vrf_rdata_i;

  always_comb begin : comb_fe_vpu_req
    logic [3:0] vkind;
    logic [1:0] vsew2;
    logic [5:0] vop6;
    logic [4:0] vt_m1, vt_m2, vt_m3, vt_p0;
    fe_vpu_req_o = '0;
    vkind        = vsub_desc_q[15:12];
    vsew2        = vsub_desc_q[7:6];
    vop6         = vsub_desc_q[5:0];
    vt_p0        = 5'd16 + {1'b0, vsp_q[3:0]};
    vt_m1        = 5'd16 + {1'b0, (vsp_q[3:0] - 4'd1)};
    vt_m2        = 5'd16 + {1'b0, (vsp_q[3:0] - 4'd2)};
    vt_m3        = 5'd16 + {1'b0, (vsp_q[3:0] - 4'd3)};

    if ((fe_st_q == FE_V128_SEQ) && (v128_phase_q == 2'd1) && (vkind >= 4'd3) && (vkind <= 4'd10)) begin
      fe_vpu_req_o.valid        = 1'b1;
      fe_vpu_req_o.is_packed128 = 1'b1;
      fe_vpu_req_o.vsew         = {1'b0, vsew2};
      fe_vpu_req_o.vl           = compute_vlmax({1'b0, vsew2});
      fe_vpu_req_o.op           = vop6;
      unique case (vkind)
        4'd3: begin fe_vpu_req_o.vd = vt_m2; fe_vpu_req_o.vs2 = vt_m2; fe_vpu_req_o.vs1 = vt_m1; fe_vpu_req_o.need_vs1 = 1'b1; end
        4'd4: begin fe_vpu_req_o.vd = vt_m1; fe_vpu_req_o.vs2 = vt_m1; end
        4'd5: begin fe_vpu_req_o.form = 2'd1; fe_vpu_req_o.vd = vt_m1; fe_vpu_req_o.vs2 = vt_m1; fe_vpu_req_o.scalar = tos_val_q; end
        4'd6: begin fe_vpu_req_o.vd = vt_m3; fe_vpu_req_o.vs2 = vt_m3; fe_vpu_req_o.vs1 = vt_m2; fe_vpu_req_o.vsrc3 = vt_m1; fe_vpu_req_o.need_vs1 = 1'b1; fe_vpu_req_o.need_src3 = 1'b1; end
        4'd7: begin fe_vpu_req_o.aux_class = 3'd1; fe_vpu_req_o.aux_sub = 3'd1; fe_vpu_req_o.vd = vt_p0; fe_vpu_req_o.scalar = tos_val_q; end
        4'd8: begin fe_vpu_req_o.aux_class = 3'd6; fe_vpu_req_o.form = {1'b0, vsub_desc_q[8]}; fe_vpu_req_o.vd = 5'd0; fe_vpu_req_o.vs2 = vt_m1; fe_vpu_req_o.scalar = {60'd0, vsub_lane_q}; end
        4'd9: begin fe_vpu_req_o.aux_class = 3'd7; fe_vpu_req_o.vd = vt_m1; fe_vpu_req_o.vs2 = vt_m1; fe_vpu_req_o.vs1 = {1'b0, vsub_lane_q}; fe_vpu_req_o.scalar = tos_val_q; end
        default: begin fe_vpu_req_o.op = 6'd54; fe_vpu_req_o.vd = 5'd0; fe_vpu_req_o.vs2 = vt_m1; end
      endcase
    end
  end

  // Aux Wishbone Drive (Read-Only: CF table, br_table, LEB64 tail bytes)
  assign g_wb_req_o = ((fe_st_q == FE_CF_RD) || (fe_st_q == FE_BR_TBL) || (fe_st_q == FE_LEB64)) && !g_wb_sent_q;
  assign g_wb_we_o  = 1'b0;
  assign g_wb_adr_o = {g_wb_adr_q[63:3], 3'b000};
  assign g_wb_dat_o = 64'd0;
  assign g_wb_sel_o = 8'hFF;

  // =========================================================================
  // 7. Main Pure-Frontend Sequencer State Machine
  // =========================================================================
  assign g_lookup_pc_o    = g_pc_q;
  assign g_arch_pc_o      = g_pc_q;
  assign bsram_uoc_hits_o = bsram_uoc_hits_q;
  assign gcstk_ops_o      = gcstk_ops_q;
  assign g_osp_o          = osp_total_c;
  assign g_gcsp_o         = gcsp_q;
  assign g_itbl_len_o     = itbl_len_q;
  assign g_greg_flags_o   = nzcv_q;
  assign g_vsp_o          = vsp_q;
  assign g_cf_valid_o     = 16'd0;

  wire [63:0] grow_new_lim_c = chim_linmem_lim_i + {16'd0, backend_res_i[31:0], 16'd0};

  always_ff @(posedge clk_i) begin : ff_chimera_fe
    if (rst_i) begin
      fe_st_q             <= FE_IDLE;
      rat_ret_st_q        <= FE_DISPATCH;
      drain_next_st_q     <= FE_FETCH;
      stream_pc_q         <= 64'd0;
      for (int k = 0; k < 8; k = k + 1) rat_snoop_q[k] <= 32'd0;
      tos_act_q           <= 4'd0;
      g_pc_q              <= 64'd0;
      cur_pc_q            <= 64'd0;
      cur_next_pc_q       <= 64'd0;
      cur_ir_q            <= 32'h0000_0013;
      greg_word_q         <= 32'd0;
      guest_bytes_q       <= 64'd0;
      cur_const_q         <= 64'd0;
      cur_glen_q          <= 4'd1;
      cur_from_uoc_q      <= 1'b0;
      cur_nano_is_mem_q   <= 1'b0;
      cur_nano_is_v128_q  <= 1'b0;
      cur_nano_msz_q      <= 4'd0;
      nano_sent_q         <= 1'b0;

      tos_ptr_q           <= 3'd0;
      rat_cnt_q           <= 4'd0;
      osp_mem_q           <= 9'd0;
      call_sp_q           <= 4'd0;
      nzcv_q              <= 4'd0;
      saved_cin_q         <= 1'b0;
      step_q              <= 4'd0;
      sh_amt_q            <= 8'd0;
      imm_fn_ov_q         <= 2'd0;
      uop_issued_q        <= 1'b0;
      tos_val_q           <= 64'd0;
      rat_fill_rd_q       <= 1'b0;

      gcsp_q              <= 8'd0;
      frame_gcsp_base_q   <= 8'd0;
      itbl_len_q          <= 16'd0;
      for (int k = 0; k < 14; k = k + 1) ret_stk_q[k]    <= 42'd0;
      for (int k = 0; k < 16; k = k + 1) gsubop_tbl_q[k] <= 6'd0;

      vsub_desc_q         <= 16'd0;
      vsub_sublen_q       <= 4'd1;
      vsub_lane_q         <= 4'd0;
      vsp_q               <= 5'd0;
      vloc_xfer_is_set_q  <= 1'b0;
      vloc_xfer_phase_q   <= 1'b0;
      vloc_xfer_src_q     <= 5'd0;
      vloc_xfer_dst_q     <= 5'd0;
      v128_phase_q        <= 2'd0;
      v128_off_q          <= 32'd0;

      cf_rd_is_if_q       <= 1'b0;
      cf_uoc_fill_q       <= 1'b0;
      cf_uoc_aux_q        <= 32'd0;
      cf_uoc_msz_q        <= 4'd0;
      gc_br_depth_q       <= 8'd0;
      gc_br_is_else_q     <= 1'b0;
      gcall_is_ind_q      <= 1'b0;
      gcall_phase_q       <= 1'b0;
      gcall_exp_type_q    <= 8'd0;
      gcall_tidx_q        <= 32'd0;
      gcall_ret_off_q     <= 24'd0;
      gcall_fidx_q        <= 7'd0;
      cs_n_params_q       <= 5'd0;
      cs_n_locals_q       <= 6'd0;
      cs_idx_q            <= 6'd0;
      cs_phase_q          <= 2'd0;
      cs_tgt_pc_q         <= 64'd0;
      unw_tgt_osp_q       <= 9'd0;
      unw_keep_q          <= 1'b0;
      unw_tgt_pc_q        <= 64'd0;

      pp_is_push_q        <= 1'b0;
      pp_is_ldmstm_q      <= 1'b0;
      pp_did_init_q       <= 1'b0;
      pp_did_pc_q         <= 1'b0;
      pp_base_reg_q       <= 5'd13;
      pp_extra_reg_q      <= 4'd0;
      pp_idx_q            <= 4'd0;
      pp_k_q              <= 4'd0;
      pp_cnt_q            <= 4'd0;
      pp_mask_q           <= 9'd0;
      pp_rem_mask_q       <= 9'd0;
      pp_pop_pc_q         <= 31'd0;
      cap_mode_q          <= FE_CAP_NONE;
      cold_replay_q       <= 1'b0;

      leb64_acc_q         <= 64'd0;
      leb64_sh_q          <= 6'd0;
      g_wb_sent_q         <= 1'b0;
      g_wb_adr_q          <= 64'd0;

      prev_decode_epoch_q <= 8'd0;
      bsram_uoc_hits_q    <= 64'd0;
      gcstk_ops_q         <= 64'd0;

      g_ibuf_refill_start_o <= 1'b0;
      fe_vmem_req_o         <= '0;
      g_retire_inc_o        <= 1'b0;
      g_vpu_ops_inc_o       <= 1'b0;
      g_vpu_flags_we_o      <= 1'b0;
      g_vpu_fflags_o        <= 5'd0;
      g_vpu_vxsat_o         <= 1'b0;
      g_linmem_grow_we_o    <= 1'b0;
      g_linmem_grow_lim_o   <= 64'd0;
      g_trap_req_o          <= '0;
    end else begin
      // Single-cycle pulse defaults
      g_ibuf_refill_start_o <= 1'b0;
      fe_vmem_req_o.valid   <= 1'b0;
      g_retire_inc_o        <= 1'b0;
      g_vpu_ops_inc_o       <= 1'b0;
      g_vpu_flags_we_o      <= 1'b0;
      g_linmem_grow_we_o    <= 1'b0;
      g_trap_req_o          <= '0;
      cf_uoc_fill_q         <= 1'b0;
      prev_decode_epoch_q   <= nano_decode_epoch_o;

      // Host CSR pack table writes (M-mode only)
      if (host_csr_wr_en_i) begin
        if (host_csr_addr_i == CSR_CHIM_GSUB_CFG) begin
          gsubop_tbl_q[host_csr_wdata_i[11:8]] <= host_csr_wdata_i[5:0];
        end else if ((host_csr_addr_i == CSR_CHIM_ITBL_WR) && host_csr_wdata_i[63]) begin
          itbl_len_q <= host_csr_wdata_i[15:0];
        end
      end

      // Fresh container launch flush (NEVER fires on IRQ resume mret!)
      if (chim_guest_flush_i) begin
        tos_ptr_q         <= 3'd0;
        rat_cnt_q         <= 4'd0;
        osp_mem_q         <= 9'd0;
        call_sp_q         <= 4'd0;
        gcsp_q            <= 8'd0;
        frame_gcsp_base_q <= 8'd0;
        nzcv_q            <= 4'd0;
        vsp_q             <= 5'd0;
        for (int k = 0; k < 8; k = k + 1) rat_snoop_q[k] <= 32'd0;
      end

      // Direct EX ALU & MEM MUL -> FE NZCV update + Pure-FF In-Order RF_WB Stack-RAT Shadow Snoop!
      if (mem_mul_nz_i[2] || (ex_nzcv_wr_i != 3'd0)) begin
        nzcv_q <= live_nzcv_c;
      end
      if (rf_wb_snoop_v_i) begin
        rat_snoop_q[rf_wb_snoop_slot_i] <= rf_wb_snoop_dat_i;
      end

      if (fe_uop_valid_o && !uop_issued_q) uop_issued_q <= 1'b1;

      if (guest_enter_i) begin
        g_pc_q        <= enter_pc_i;
        stream_pc_q   <= enter_pc_i;
        step_q        <= 4'd0;
        uop_issued_q  <= 1'b0;
        cold_replay_q <= 1'b0;
        fe_st_q       <= FE_FETCH;
      end else if (!guest_active_i || fe_pipe_abort_i) begin
        fe_st_q       <= FE_IDLE;
        step_q        <= 4'd0;
        uop_issued_q  <= 1'b0;
        cold_replay_q <= 1'b0;
      end else unique case (fe_st_q)
        FE_IDLE: ;

        // ---- 1. Exact Guest Macro Boundary: Check IRQ/WDT, Enter Pipelined FE_STREAM, or IBUF ----
        FE_FETCH: begin
          uop_issued_q <= 1'b0;
          step_q       <= 4'd0;
          imm_fn_ov_q  <= 2'd0;
          if (irq_take_i) begin
            g_trap_req_o.valid           <= 1'b1;
            g_trap_req_o.save_guest_mode <= 1'b1;
            g_trap_req_o.epc             <= g_pc_q;
            g_trap_req_o.cause           <= irq_cause_i;
            g_trap_req_o.tval            <= 64'd0;
            fe_st_q                      <= FE_IDLE;
          end else if (wdt_exp_i) begin
            g_trap_req_o.valid         <= 1'b1;
            g_trap_req_o.clear_wdt     <= 1'b1;
            g_trap_req_o.set_wdt_seen  <= 1'b1;
            g_trap_req_o.set_last_trap <= 1'b1;
            g_trap_req_o.last_trap     <= 8'd26;
            g_trap_req_o.epc           <= g_pc_q;
            g_trap_req_o.cause         <= EXC_CHIM_WDT;
            g_trap_req_o.tval          <= g_pc_q;
            fe_st_q                    <= FE_IDLE;
          end else if (BSRAM_UOC_EN && nano_active_valid_o) begin
            cur_pc_q    <= g_pc_q;
            stream_pc_q <= g_pc_q;
            fe_st_q     <= FE_STREAM;
          end else if (ibuf_hit_i) begin
            cur_pc_q      <= g_pc_q;
            guest_bytes_q <= ibuf_win64_i;
            nano_sent_q   <= 1'b0;
            fe_st_q       <= FE_WAIT_NANO;
          end else begin
            g_ibuf_refill_start_o <= 1'b1;
            fe_st_q               <= FE_IBUF_WAIT;
          end
        end

        // ---- 1A. Pipelined 1.00 uop/cyc Streaming into Shared CORE_NPIPE! ----
        FE_STREAM: begin
          if (step_q != 4'd0) begin
            // Multi-step streamable op (Step 1..N, including seq_cap_pc_w on final step!)
            if (fe_pipe_ready_i && seq_uop_v_w) begin
              if (seq_cap_pc_w) begin
                cap_mode_q <= FE_CAP_PC;
                step_q     <= 4'd0;
                fe_st_q    <= FE_STREAM_CAP;
              end else if (seq_is_last_w) begin
                logic [63:0] adv_pc_v;
                case (seq_stack_delta_w)
                  3'sd1:  begin tos_ptr_q <= tos_ptr_q + 3'd1; rat_cnt_q <= rat_cnt_q + 4'd1; end
                  -3'sd1: begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= (rat_cnt_q >= 4'd1) ? (rat_cnt_q - 4'd1) : 4'd0; end
                  -3'sd2: begin tos_ptr_q <= tos_ptr_q - 3'd2; rat_cnt_q <= (rat_cnt_q >= 4'd2) ? (rat_cnt_q - 4'd2) : 4'd0; end
                  default: ;
                endcase
                adv_pc_v    = s_is_greg_bl_c ? greg_br_tgt_c : cur_next_pc_q;
                g_pc_q      <= adv_pc_v;
                stream_pc_q <= adv_pc_v;
                step_q      <= 4'd0;
              end else begin
                step_q <= step_q + 4'd1;
              end
            end
          end else if (irq_take_i || wdt_exp_i) begin
            // Precise guest macro boundary IRQ/WDT: drain CORE_NPIPE (2-3 cycles) then trap!
            drain_next_st_q <= FE_FETCH;
            fe_st_q         <= FE_PIPE_DRAIN;
          end else if (!nano_active_valid_o || !uoc_rd_hit_w) begin
            // Inactive pack or UOC miss -> drain CORE_NPIPE then route through canonical u_chimera_nano!
            cold_replay_q   <= 1'b0;
            cur_pc_q        <= stream_pc_q;
            drain_next_st_q <= FE_UOC_CHK;
            fe_st_q         <= FE_PIPE_DRAIN;
          end else if (s_need_rat_spill_c) begin
            // Streamed Stack-RAT spill via CORE_NPIPE (ZERO pipeline drain!)
            if (fe_pipe_ready_i) begin
              cap_mode_q   <= FE_CAP_SPILL;
              rat_ret_st_q <= FE_STREAM;
              fe_st_q      <= FE_STREAM_CAP;
            end
          end else if (s_need_rat_fill_c) begin
            // Streamed Stack-RAT fill from ostack_mem (ost_re_c already issued this cycle!)
            rat_fill_rd_q <= 1'b1;
            rat_ret_st_q  <= FE_STREAM;
            fe_st_q       <= FE_STREAM_RAT_FILL;
          end else if (s_is_0uop_fast_c) begin
            // 0-uop fast frontend ops + streamed calls/returns/block-transfers (ZERO pipeline drain!)
            if (s_is_drop_c) begin
              if (rat_cnt_q != 4'd0) begin
                tos_ptr_q <= tos_ptr_q - 3'd1;
                rat_cnt_q <= rat_cnt_q - 4'd1;
              end else if (osp_mem_q != 9'd0) begin
                osp_mem_q <= osp_mem_q - 9'd1;
              end
              bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
              cold_replay_q    <= 1'b0;
              g_pc_q           <= s_next_pc_c;
              stream_pc_q      <= s_next_pc_c;
              g_retire_inc_o   <= 1'b1;
            end else if (s_is_block_c || s_is_loop_c) begin
              gcsp_q           <= gcsp_q + 8'd1;
              gcstk_ops_q      <= gcstk_ops_q + 64'd1;
              bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
              cold_replay_q    <= 1'b0;
              g_pc_q           <= s_next_pc_c;
              stream_pc_q      <= s_next_pc_c;
              g_retire_inc_o   <= 1'b1;
            end else if (s_is_if_c) begin
              if (!tos_wait_c) begin
                tos_ptr_q        <= tos_ptr_q - 3'd1;
                rat_cnt_q        <= rat_cnt_q - 4'd1;
                if (s_if_push_gc_c) gcsp_q <= gcsp_q + 8'd1;
                gcstk_ops_q      <= gcstk_ops_q + 64'd1;
                bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
                cold_replay_q    <= 1'b0;
                g_pc_q           <= s_if_next_pc_c;
                stream_pc_q      <= s_if_next_pc_c;
                g_retire_inc_o   <= 1'b1;
              end
            end else if (s_is_end_fast_c) begin
              gcsp_q           <= gcsp_q - 8'd1;
              gcstk_ops_q      <= gcstk_ops_q + 64'd1;
              bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
              cold_replay_q    <= 1'b0;
              g_pc_q           <= s_next_pc_c;
              stream_pc_q      <= s_next_pc_c;
              g_retire_inc_o   <= 1'b1;
            end else if (s_is_ret_fast_c) begin
              // 1-cycle streamed function return / function-end (ZERO pipeline drain!)
              call_sp_q         <= call_sp_q - 4'd1;
              gcsp_q            <= frame_gcsp_base_q;
              frame_gcsp_base_q <= ret_top_c[31:24];
              gcstk_ops_q       <= gcstk_ops_q + 64'd1;
              bsram_uoc_hits_q  <= bsram_uoc_hits_q + uoc_hit_inc_c;
              cold_replay_q     <= 1'b0;
              g_retire_inc_o    <= 1'b1;
              cur_pc_q          <= stream_pc_q;
              if (s_ret_1cyc_c) begin
                if (!ret_ar_c && (osp_total_c != ret_osp_c)) begin
                  if (ret_osp_c <= osp_mem_q) begin
                    osp_mem_q <= ret_osp_c;
                    rat_cnt_q <= 4'd0;
                  end else begin
                    logic [3:0] rkeep4_v;
                    logic [2:0] rdrop3_v;
                    rkeep4_v  = ret_osp_c[3:0] - osp_mem_q[3:0];
                    rdrop3_v  = rat_cnt_q[2:0] - rkeep4_v[2:0];
                    tos_ptr_q <= tos_ptr_q - rdrop3_v;
                    rat_cnt_q <= rkeep4_v;
                  end
                end
                g_pc_q      <= ret_rpc_c;
                stream_pc_q <= ret_rpc_c;
              end else begin
                unw_tgt_osp_q <= ret_osp_c;
                unw_keep_q    <= 1'b1;
                unw_tgt_pc_q  <= ret_rpc_c;
                fe_st_q       <= FE_STREAM_UNW;
              end
            end else if (s_is_else_c) begin
              bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
              cold_replay_q    <= 1'b0;
              cur_pc_q         <= stream_pc_q;
              gc_br_is_else_q  <= 1'b1;
              gc_br_depth_q    <= 8'd0;
              fe_st_q          <= FE_STREAM_BR;
            end else if (s_is_br_c) begin
              bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
              cold_replay_q    <= 1'b0;
              cur_pc_q         <= stream_pc_q;
              gc_br_is_else_q  <= 1'b0;
              gc_br_depth_q    <= uoc_rd_ir_w[27:20];
              fe_st_q          <= FE_STREAM_BR;
            end else if (s_is_br_if_c) begin
              if (!tos_wait_c) begin
                tos_ptr_q        <= tos_ptr_q - 3'd1;
                rat_cnt_q        <= rat_cnt_q - 4'd1;
                bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
                cold_replay_q    <= 1'b0;
                cur_pc_q         <= stream_pc_q;
                if (live_tos32_c != 32'd0) begin
                  gc_br_is_else_q <= 1'b0;
                  gc_br_depth_q   <= uoc_rd_ir_w[27:20];
                  fe_st_q         <= FE_STREAM_BR;
                end else begin
                  gcstk_ops_q    <= gcstk_ops_q + 64'd1;
                  g_pc_q         <= s_next_pc_c;
                  stream_pc_q    <= s_next_pc_c;
                  g_retire_inc_o <= 1'b1;
                end
              end
            end else if (s_is_call_c) begin
              // Streamed direct call (`ftbl_re_c` already issued this cycle!)
              bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
              cold_replay_q    <= 1'b0;
              cur_pc_q         <= stream_pc_q;
              gcall_is_ind_q   <= 1'b0;
              gcall_phase_q    <= 1'b0;
              gcall_fidx_q     <= uoc_rd_aux64_w[6:0];
              gcall_ret_off_q  <= s_next_pc_c[23:0] - chim_code_base_i[23:0];
              fe_st_q          <= FE_STREAM_CALL_RD;
            end else if (s_is_call_ind_c) begin
              // Streamed indirect call with exact HW CFI check (`itbl_re_c` already issued this cycle!)
              if (!tos_wait_c) begin
                tos_ptr_q        <= tos_ptr_q - 3'd1;
                rat_cnt_q        <= rat_cnt_q - 4'd1;
                bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
                cold_replay_q    <= 1'b0;
                cur_pc_q         <= stream_pc_q;
                gcall_is_ind_q   <= 1'b1;
                gcall_phase_q    <= 1'b0;
                gcall_exp_type_q <= uoc_rd_aux64_w[7:0];
                gcall_tidx_q     <= live_tos32_c;
                gcall_ret_off_q  <= s_next_pc_c[23:0] - chim_code_base_i[23:0];
                fe_st_q          <= FE_STREAM_CALL_RD;
              end
            end else if (s_is_greg_b_c) begin
              bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
              cold_replay_q    <= 1'b0;
              g_pc_q           <= greg_br_tgt_c;
              stream_pc_q      <= greg_br_tgt_c;
              g_retire_inc_o   <= 1'b1;
            end else if (s_is_greg_bcc_c) begin
              if (!nzcv_wait_c) begin
                logic [63:0] bcc_next_v;
                bcc_next_v       = eval_cond4(eff_greg_w_c[11:8], live_nzcv_c) ? greg_br_tgt_c : s_next_pc_c;
                bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
                cold_replay_q    <= 1'b0;
                g_pc_q           <= bcc_next_v;
                stream_pc_q      <= bcc_next_v;
                g_retire_inc_o   <= 1'b1;
              end
            end else if (s_is_pp_c) begin
              // Streamed block transfer (`PUSH/POP/STMIA/LDMIA`, ZERO pipeline drain, 1.00 uop/cyc!)
              logic [8:0] pm9_v;
              logic [3:0] ppc_v;
              pm9_v = uoc_rd_ir_w[25] ? {1'b0, uoc_rd_aux64_w[7:0]} : uoc_rd_aux64_w[8:0];
              ppc_v = {3'd0, pm9_v[0]} + {3'd0, pm9_v[1]} + {3'd0, pm9_v[2]} + {3'd0, pm9_v[3]} +
                      {3'd0, pm9_v[4]} + {3'd0, pm9_v[5]} + {3'd0, pm9_v[6]} + {3'd0, pm9_v[7]} +
                      {3'd0, pm9_v[8]};
              bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
              cold_replay_q    <= 1'b0;
              cur_pc_q         <= stream_pc_q;
              cur_next_pc_q    <= s_next_pc_c;
              pp_is_push_q     <= uoc_rd_ir_w[20];
              pp_is_ldmstm_q   <= uoc_rd_ir_w[25];
              pp_base_reg_q    <= uoc_rd_ir_w[25] ? {2'd0, uoc_rd_aux64_w[10:8]} : 5'd13;
              pp_extra_reg_q   <= uoc_rd_ir_w[24:21];
              pp_mask_q        <= pm9_v;
              pp_rem_mask_q    <= pm9_v;
              pp_cnt_q         <= ppc_v;
              pp_k_q           <= 4'd0;
              pp_did_init_q    <= 1'b0;
              pp_did_pc_q      <= 1'b0;
              fe_st_q          <= FE_STREAM_PP;
            end
          end else if (s_uop_stream_ok_c) begin
            // 1.00 uop/cyc Direct Injection into CORE_NPIPE ID (including seq_cap_pc_w & seq_cap_sh_w!)
            if (!(s_seq_needs_cin_c && nzcv_wait_c) && fe_pipe_ready_i) begin
              bsram_uoc_hits_q <= bsram_uoc_hits_q + uoc_hit_inc_c;
              cold_replay_q    <= 1'b0;
              if (seq_cap_pc_w) begin
                cur_pc_q   <= stream_pc_q;
                cap_mode_q <= FE_CAP_PC;
                fe_st_q    <= FE_STREAM_CAP;
              end else if (seq_cap_sh_w) begin
                cur_pc_q      <= stream_pc_q;
                cur_next_pc_q <= s_next_pc_c;
                cur_ir_q      <= uoc_rd_ir_w;
                cur_glen_q    <= uoc_rd_len_w;
                cur_const_q   <= uoc_rd_aux64_w;
                greg_word_q   <= uoc_rd_aux64_w[31:0];
                saved_cin_q   <= live_nzcv_c[1];
                step_q        <= 4'd1;
                cap_mode_q    <= FE_CAP_SH;
                fe_st_q       <= FE_STREAM_CAP;
              end else if (seq_is_last_w) begin
                logic [63:0] adv_pc_v;
                case (seq_stack_delta_w)
                  3'sd1:  begin tos_ptr_q <= tos_ptr_q + 3'd1; rat_cnt_q <= rat_cnt_q + 4'd1; end
                  -3'sd1: begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= (rat_cnt_q >= 4'd1) ? (rat_cnt_q - 4'd1) : 4'd0; end
                  -3'sd2: begin tos_ptr_q <= tos_ptr_q - 3'd2; rat_cnt_q <= (rat_cnt_q >= 4'd2) ? (rat_cnt_q - 4'd2) : 4'd0; end
                  default: ;
                endcase
                adv_pc_v    = s_is_greg_bl_c ? greg_br_tgt_c : s_next_pc_c;
                g_pc_q      <= adv_pc_v;
                stream_pc_q <= adv_pc_v;
              end else begin
                cur_pc_q      <= stream_pc_q;
                cur_next_pc_q <= s_next_pc_c;
                cur_ir_q      <= uoc_rd_ir_w;
                cur_glen_q    <= uoc_rd_len_w;
                cur_const_q   <= uoc_rd_aux64_w;
                greg_word_q   <= uoc_rd_aux64_w[31:0];
                saved_cin_q   <= live_nzcv_c[1];
                step_q        <= 4'd1;
              end
            end
          end else begin
            // Complex / Non-streamable UOC hit -> latch descriptor & drain CORE_NPIPE -> FE_DISPATCH!
            bsram_uoc_hits_q   <= bsram_uoc_hits_q + uoc_hit_inc_c;
            cold_replay_q      <= 1'b0;
            cur_pc_q           <= stream_pc_q;
            cur_ir_q           <= uoc_rd_ir_w;
            cur_glen_q         <= uoc_rd_len_w;
            cur_next_pc_q      <= s_next_pc_c;
            cur_const_q        <= uoc_rd_aux64_w;
            greg_word_q        <= uoc_rd_aux64_w[31:0];
            cur_nano_is_mem_q  <= uoc_rd_is_mem_w;
            cur_nano_is_v128_q <= uoc_rd_is_v128_w;
            cur_nano_msz_q     <= uoc_rd_msz_w;
            cur_from_uoc_q     <= 1'b1;
            drain_next_st_q    <= FE_DISPATCH;
            fe_st_q            <= FE_PIPE_DRAIN;
          end
        end

        // ---- 1B. 1-Cycle Fast Loop/Block Branch & Function-Exit Resolution (ZERO pipeline drain!) ----
        FE_STREAM_BR: begin
          if (sbr_fast_ok_c) begin
            gcstk_ops_q    <= gcstk_ops_q + 64'd1;
            g_retire_inc_o <= 1'b1;
            if (gc_br_is_else_q) begin
              if (gcsp_q > frame_gcsp_base_q) gcsp_q <= gcsp_q - 8'd1;
            end else begin
              gcsp_q <= gcstk_rd_q[35] ? (sbr_idx_c + 8'd1) : sbr_idx_c;
              if (!sbr_keep_c && (osp_total_c != sbr_tgt_osp_c)) begin
                if (sbr_tgt_osp_c <= osp_mem_q) begin
                  osp_mem_q <= sbr_tgt_osp_c;
                  rat_cnt_q <= 4'd0;
                end else begin
                  logic [3:0] keep4_v;
                  logic [2:0] drop3_v;
                  keep4_v   = sbr_tgt_osp_c[3:0] - osp_mem_q[3:0];
                  drop3_v   = rat_cnt_q[2:0] - keep4_v[2:0];
                  tos_ptr_q <= tos_ptr_q - drop3_v;
                  rat_cnt_q <= keep4_v;
                end
              end
            end
            g_pc_q      <= sbr_tgt_pc_c;
            stream_pc_q <= sbr_tgt_pc_c;
            fe_st_q     <= FE_STREAM;
          end else if (sbr_fn_ret_c) begin
            // Function exit via branch (call_sp_q != 0) -> streamed return / FE_STREAM_UNW!
            call_sp_q         <= call_sp_q - 4'd1;
            gcsp_q            <= frame_gcsp_base_q;
            frame_gcsp_base_q <= ret_top_c[31:24];
            gcstk_ops_q       <= gcstk_ops_q + 64'd1;
            g_retire_inc_o    <= 1'b1;
            if (s_ret_1cyc_c) begin
              if (!ret_ar_c && (osp_total_c != ret_osp_c)) begin
                if (ret_osp_c <= osp_mem_q) begin
                  osp_mem_q <= ret_osp_c;
                  rat_cnt_q <= 4'd0;
                end else begin
                  logic [3:0] bkeep4_v;
                  logic [2:0] bdrop3_v;
                  bkeep4_v  = ret_osp_c[3:0] - osp_mem_q[3:0];
                  bdrop3_v  = rat_cnt_q[2:0] - bkeep4_v[2:0];
                  tos_ptr_q <= tos_ptr_q - bdrop3_v;
                  rat_cnt_q <= bkeep4_v;
                end
              end
              g_pc_q      <= ret_rpc_c;
              stream_pc_q <= ret_rpc_c;
              fe_st_q     <= FE_STREAM;
            end else begin
              unw_tgt_osp_q <= ret_osp_c;
              unw_keep_q    <= 1'b1;
              unw_tgt_pc_q  <= ret_rpc_c;
              fe_st_q       <= FE_STREAM_UNW;
            end
          end else if (!gc_br_is_else_q && (gc_br_depth_q < sbr_avail_c)) begin
            // Value-preserving block branch -> streamed FE_STREAM_UNW (ZERO pipeline drain!)
            gcsp_q         <= gcstk_rd_q[35] ? (sbr_idx_c + 8'd1) : sbr_idx_c;
            gcstk_ops_q    <= gcstk_ops_q + 64'd1;
            g_retire_inc_o <= 1'b1;
            unw_tgt_osp_q  <= sbr_tgt_osp_c;
            unw_keep_q     <= 1'b1;
            unw_tgt_pc_q   <= sbr_tgt_pc_c;
            fe_st_q        <= FE_STREAM_UNW;
          end else begin
            // Top-level program exit (call_sp_q == 0) -> drain CORE_NPIPE then run FE_GCSTK_RD!
            drain_next_st_q <= FE_GCSTK_RD;
            fe_st_q         <= FE_PIPE_DRAIN;
          end
        end

        // ---- 1D. Streamed Block-Transfer (`PUSH/POP/STMIA/LDMIA`) at 1.00 uop/cyc! ----
        FE_STREAM_PP: begin
          if (pp_cnt_q == 4'd0) begin
            g_retire_inc_o <= 1'b1;
            g_pc_q         <= cur_next_pc_q;
            stream_pc_q    <= cur_next_pc_q;
            fe_st_q        <= FE_STREAM;
          end else if (fe_pipe_ready_i) begin
            if (!pp_did_init_q) begin
              pp_did_init_q <= 1'b1;
            end else if (spp_has_more_c) begin
              pp_rem_mask_q <= spp_after_mask_c;
              pp_k_q        <= pp_k_q + 4'd1;
              if (spp_is_pc_pop_c) pp_did_pc_q <= 1'b1;
              if ((spp_after_mask_c == 9'd0) && !spp_need_wb_c) begin
                g_pc_q      <= cur_next_pc_q;
                stream_pc_q <= cur_next_pc_q;
                fe_st_q     <= FE_STREAM;
              end
            end else begin
              if (pp_did_pc_q) begin
                cap_mode_q <= FE_CAP_PC;
                fe_st_q    <= FE_STREAM_CAP;
              end else begin
                g_pc_q      <= cur_next_pc_q;
                stream_pc_q <= cur_next_pc_q;
                fe_st_q     <= FE_STREAM;
              end
            end
          end
        end

        // ---- 1E. Streamed Pure-FF Pipe Capture (`FE_CAP_PC`, `FE_CAP_SH`, `FE_CAP_SPILL`) ----
        FE_STREAM_CAP: begin
          if (pipe_cap_v_i && (pipe_cap_kind_i == cap_mode_q)) begin
            unique case (cap_mode_q)
              FE_CAP_PC: begin
                if (cap_is_sent_c) begin
                  tos_act_q       <= 4'd6;
                  drain_next_st_q <= FE_TOS_RD;
                  fe_st_q         <= FE_PIPE_DRAIN;
                end else if (cap_is_oob_c) begin
                  g_trap_req_o.valid         <= 1'b1;
                  g_trap_req_o.set_oob_seen  <= 1'b1;
                  g_trap_req_o.set_last_trap <= 1'b1;
                  g_trap_req_o.last_trap     <= 8'd20;
                  g_trap_req_o.epc           <= cur_pc_q;
                  g_trap_req_o.cause         <= EXC_CHIM_OOB;
                  g_trap_req_o.tval          <= {32'd0, cap_pc31_c, 1'b0};
                  fe_st_q                    <= FE_IDLE;
                end else begin
                  g_pc_q         <= cap_next_pc_c;
                  stream_pc_q    <= cap_next_pc_c;
                  g_retire_inc_o <= 1'b1;
                  fe_st_q        <= FE_STREAM;
                end
              end
              FE_CAP_SH: begin
                sh_amt_q <= pipe_cap_data_i[7:0];
                fe_st_q  <= FE_STREAM;
              end
              FE_CAP_SPILL: begin
                if (osp_mem_q < 9'd255) osp_mem_q <= osp_mem_q + 9'd1;
                rat_cnt_q <= 4'd7;
                fe_st_q   <= rat_ret_st_q;
              end
              default: fe_st_q <= FE_STREAM;
            endcase
          end
        end

        // ---- 1F. Streamed Call Table & HW CFI Check (`FE_STREAM_CALL_RD` -> `FE_STREAM_CALL_SETUP`) ----
        FE_STREAM_CALL_RD: begin
          if (gcall_is_ind_q && !gcall_phase_q) begin
            if ((gcall_tidx_q >= {16'd0, itbl_len_q}) || !itbl_rd_q[15] || (itbl_rd_q[14:7] != gcall_exp_type_q)) begin
              // Exact HW CFI violation -> drain pipe and trap via FE_GCALL_RD (`mcause=23`)!
              drain_next_st_q <= FE_GCALL_RD;
              fe_st_q         <= FE_PIPE_DRAIN;
            end else begin
              gcall_fidx_q  <= itbl_rd_q[6:0];
              gcall_phase_q <= 1'b1;
            end
          end else begin
            if (!ftbl_rd_q[45] || (call_sp_q >= 4'd13) || (osp_total_c < {4'd0, ftbl_rd_q[28:24]})) begin
              drain_next_st_q <= FE_GCALL_RD;
              fe_st_q         <= FE_PIPE_DRAIN;
            end else begin
              logic [7:0]  sc_arg_base_v;
              logic [63:0] sc_tgt_pc_v;
              sc_arg_base_v        = osp_total_c[7:0] - {3'd0, ftbl_rd_q[28:24]};
              sc_tgt_pc_v          = chim_code_base_i + {40'd0, ftbl_rd_q[23:0]};
              ret_stk_q[call_sp_q] <= {ftbl_rd_q[36:35], sc_arg_base_v, frame_gcsp_base_q, gcall_ret_off_q};
              cs_n_params_q        <= ftbl_rd_q[28:24];
              cs_n_locals_q        <= ftbl_rd_q[34:29];
              cs_tgt_pc_q          <= sc_tgt_pc_v;
              gcstk_ops_q          <= gcstk_ops_q + 64'd1;
              g_retire_inc_o       <= 1'b1;
              if ((ftbl_rd_q[28:24] == 5'd0) && (ftbl_rd_q[34:29] == 6'd0)) begin
                call_sp_q         <= call_sp_q + 4'd1;
                frame_gcsp_base_q <= gcsp_q;
                g_pc_q            <= sc_tgt_pc_v;
                stream_pc_q       <= sc_tgt_pc_v;
                fe_st_q           <= FE_STREAM;
              end else begin
                cs_phase_q <= (ftbl_rd_q[28:24] != 5'd0) ? 2'd0 : 2'd1;
                cs_idx_q   <= (ftbl_rd_q[28:24] != 5'd0) ? {1'b0, ftbl_rd_q[28:24]} : 6'd0;
                fe_st_q    <= FE_STREAM_CALL_SETUP;
              end
            end
          end
        end

        FE_STREAM_CALL_SETUP: begin
          if ((cs_phase_q == 2'd0) && (cs_idx_q != 6'd0)) begin
            if ((rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0)) begin
              rat_fill_rd_q <= 1'b1;
              rat_ret_st_q  <= FE_STREAM_CALL_SETUP;
              fe_st_q       <= FE_STREAM_RAT_FILL;
            end else if (fe_pipe_ready_i) begin
              if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
              if (cs_idx_q == 6'd1) begin
                if ({1'b0, cs_n_params_q} < cs_n_locals_q) begin
                  cs_phase_q <= 2'd1;
                  cs_idx_q   <= {1'b0, cs_n_params_q};
                end else begin
                  call_sp_q         <= call_sp_q + 4'd1;
                  frame_gcsp_base_q <= gcsp_q;
                  g_pc_q            <= cs_tgt_pc_q;
                  stream_pc_q       <= cs_tgt_pc_q;
                  fe_st_q           <= FE_STREAM;
                end
              end else begin
                cs_idx_q <= cs_idx_q - 6'd1;
              end
            end
          end else if ((cs_phase_q == 2'd1) && (cs_idx_q < cs_n_locals_q)) begin
            if (fe_pipe_ready_i) begin
              if ((cs_idx_q + 6'd1) >= cs_n_locals_q) begin
                call_sp_q         <= call_sp_q + 4'd1;
                frame_gcsp_base_q <= gcsp_q;
                g_pc_q            <= cs_tgt_pc_q;
                stream_pc_q       <= cs_tgt_pc_q;
                fe_st_q           <= FE_STREAM;
              end else begin
                cs_idx_q <= cs_idx_q + 6'd1;
              end
            end
          end else begin
            call_sp_q         <= call_sp_q + 4'd1;
            frame_gcsp_base_q <= gcsp_q;
            g_pc_q            <= cs_tgt_pc_q;
            stream_pc_q       <= cs_tgt_pc_q;
            fe_st_q           <= FE_STREAM;
          end
        end

        // ---- 1G. Streamed Value-Preserving Stack Unwind & Stack-RAT Fill ----
        FE_STREAM_UNW: begin
          if (sunw_need_fill_c) begin
            rat_fill_rd_q <= 1'b1;
            rat_ret_st_q  <= FE_STREAM_UNW;
            fe_st_q       <= FE_STREAM_RAT_FILL;
          end else if (unw_tgt_osp_q <= osp_mem_q) begin
            osp_mem_q   <= unw_tgt_osp_q;
            rat_cnt_q   <= (rat_cnt_q != 4'd0) ? 4'd1 : 4'd0;
            g_pc_q      <= unw_tgt_pc_q;
            stream_pc_q <= unw_tgt_pc_q;
            fe_st_q     <= FE_STREAM;
          end else if (!sunw_need_uop_c) begin
            rat_cnt_q   <= sunw_keep4_c + 4'd1;
            g_pc_q      <= unw_tgt_pc_q;
            stream_pc_q <= unw_tgt_pc_q;
            fe_st_q     <= FE_STREAM;
          end else if (fe_pipe_ready_i) begin
            tos_ptr_q   <= sunw_dst_p_c;
            rat_cnt_q   <= sunw_keep4_c + 4'd1;
            g_pc_q      <= unw_tgt_pc_q;
            stream_pc_q <= unw_tgt_pc_q;
            fe_st_q     <= FE_STREAM;
          end
        end

        FE_STREAM_RAT_FILL: begin
          if (rat_fill_rd_q && fe_pipe_ready_i) begin
            rat_fill_rd_q <= 1'b0;
            osp_mem_q     <= osp_mem_q - 9'd1;
            rat_cnt_q     <= rat_cnt_q + 4'd1;
            fe_st_q       <= rat_ret_st_q;
          end
        end

        // ---- 1C. Clean CORE_NPIPE Drain before Slow FSM / UOC Miss / IRQ ----
        FE_PIPE_DRAIN: begin
          if (np_pipe_empty_i) begin
            fe_st_q <= drain_next_st_q;
          end
        end

        FE_UOC_CHK: begin
          if (ibuf_hit_i) begin
            guest_bytes_q  <= ibuf_win64_i;
            nano_sent_q    <= 1'b0;
            cur_from_uoc_q <= 1'b0;
            fe_st_q        <= FE_WAIT_NANO;
          end else begin
            g_ibuf_refill_start_o <= 1'b1;
            fe_st_q               <= FE_IBUF_WAIT;
          end
        end

        FE_IBUF_WAIT: begin
          if (ibuf_refill_done_i) begin
            if (ibuf_refill_err_i) begin
              g_trap_req_o.valid <= 1'b1;
              g_trap_req_o.epc   <= g_pc_q;
              g_trap_req_o.cause <= mosaic_pkg::EXC_INSN_ACCESS;
              g_trap_req_o.tval  <= g_pc_q;
              fe_st_q            <= FE_IDLE;
            end else begin
              cur_pc_q       <= g_pc_q;
              guest_bytes_q  <= ibuf_win64_i;
              nano_sent_q    <= 1'b0;
              cur_from_uoc_q <= 1'b0;
              fe_st_q        <= FE_WAIT_NANO;
            end
          end
        end

        FE_WAIT_NANO: begin
          if (!nano_sent_q) begin
            if (nano_guest_req_r_w) nano_sent_q <= 1'b1;
          end else if (nano_trap_v_w) begin
            g_trap_req_o.valid         <= 1'b1;
            g_trap_req_o.set_last_trap <= 1'b1;
            g_trap_req_o.last_trap     <= nano_trap_cause_w;
            g_trap_req_o.epc           <= cur_pc_q;
            g_trap_req_o.cause         <= {56'd0, nano_trap_cause_w};
            g_trap_req_o.tval          <= nano_trap_pc_w;
            fe_st_q                    <= FE_IDLE;
          end else if (nano_emit_v_w) begin
            if (nano_emit_is_cs_w) begin
              // Canonical `u_chimera_nano` 16x48b Hardware C-Stack Op (`CS_PUSH_LOOP` etc.)!
              cur_ir_q           <= {6'd0, nano_cstack_top_meta_w, 5'd1, 3'd5, 5'd0, OP_CUSTOM0};
              cur_next_pc_q      <= nano_emit_cs_taken_w
                                  ? nano_emit_next_gpc_w
                                  : {cur_pc_q[63:40], nano_cstack_top_pc_w};
              cur_glen_q         <= nano_emit_glen_w;
              cur_nano_is_mem_q  <= 1'b0;
              cur_nano_is_v128_q <= 1'b0;
              cur_nano_msz_q     <= 4'd0;
              greg_word_q        <= guest_bytes_q[31:0];
              fe_st_q            <= FE_DISPATCH;
            end else if (nano_emit_cnt_w == 2'd0) begin
              // Pure guest NOP
              g_pc_q         <= nano_emit_next_gpc_w;
              g_retire_inc_o <= 1'b1;
              fe_st_q        <= FE_FETCH;
            end else begin
              cur_ir_q           <= nano_emit_bits_w;
              cur_next_pc_q      <= nano_emit_next_gpc_w;
              cur_glen_q         <= nano_emit_glen_w;
              cur_nano_is_mem_q  <= nano_emit_is_mem_w;
              cur_nano_is_v128_q <= nano_emit_is_v128_w;
              cur_nano_msz_q     <= nano_emit_msz_w;
              greg_word_q        <= guest_bytes_q[31:0];
              fe_st_q            <= FE_DISPATCH;
            end
          end
        end

        // ---- 2. Dispatch Decoded Generic Pack Descriptor ----
        FE_DISPATCH: begin
          if (!c0_valid_c) begin
            g_trap_req_o.valid         <= 1'b1;
            g_trap_req_o.set_last_trap <= 1'b1;
            g_trap_req_o.last_trap     <= 8'd21;
            g_trap_req_o.epc           <= cur_pc_q;
            g_trap_req_o.cause         <= EXC_CHIM_UNKNOWN_OP;
            g_trap_req_o.tval          <= {32'd0, cur_ir_q};
            fe_st_q                    <= FE_IDLE;
          end else if (disp_cold_stream_c) begin
            // Freshly written UOC entry -> transition cleanly back to FE_STREAM via 1-cycle FE_FETCH
            // instead of paying slow CORE_EXEC / FE_PP_SEQ / FE_CALL_SETUP cycles!
            cold_replay_q <= 1'b1;
            g_pc_q        <= cur_pc_q;
            fe_st_q       <= FE_FETCH;
          end else if ((c0_f3_c == 3'd0) && (c0_sub_c == 5'd4)) begin
            // DROP (0 backend ALU cycles!)
            if (rat_cnt_q != 4'd0) begin
              tos_ptr_q <= tos_ptr_q - 3'd1;
              rat_cnt_q <= rat_cnt_q - 4'd1;
            end else if (osp_mem_q != 9'd0) begin
              osp_mem_q <= osp_mem_q - 9'd1;
            end
            g_pc_q         <= cur_next_pc_q;
            g_retire_inc_o <= 1'b1;
            fe_st_q        <= FE_FETCH;
          end else if ((c0_f3_c == 3'd1) && !cur_from_uoc_q && leb64_cont_c) begin
            // 6..10-byte 64-bit SLEB128 fetch
            leb64_acc_q <= {29'd0, guest_bytes_q[46:40], guest_bytes_q[38:32],
                            guest_bytes_q[30:24], guest_bytes_q[22:16], guest_bytes_q[14:8]};
            leb64_sh_q  <= 6'd35;
            g_wb_adr_q  <= cur_pc_q + 64'd6;
            g_wb_sent_q <= 1'b0;
            fe_st_q     <= FE_LEB64;
          end else if (c0_local_is_vec_c) begin
            vloc_xfer_phase_q  <= 1'b0;
            vloc_xfer_is_set_q <= (c0_sub_c[1:0] != 2'd0);
            if (c0_sub_c[1:0] == 2'd0) begin
              vloc_xfer_src_q <= {1'b0, cur_ir_q[23:20]};
              vloc_xfer_dst_q <= 5'd16 + {1'b0, vsp_q[3:0]};
              if (vsp_q < 5'd16) vsp_q <= vsp_q + 5'd1;
            end else begin
              vloc_xfer_src_q <= 5'd16 + {1'b0, (vsp_q[3:0] - 4'd1)};
              vloc_xfer_dst_q <= {1'b0, cur_ir_q[23:20]};
              if ((c0_sub_c[1:0] == 2'd1) && (vsp_q != 5'd0)) vsp_q <= vsp_q - 5'd1;
            end
            fe_st_q <= FE_VLOC_XFER;
          end else if (c0_f3_c == 3'd4) begin
            // Explicit guest return -> read TOS if stack non-empty
            if (osp_total_c == 9'd0) begin
              g_trap_req_o.valid         <= 1'b1;
              g_trap_req_o.clear_wdt     <= 1'b1;
              g_trap_req_o.set_ret_seen  <= 1'b1;
              g_trap_req_o.set_last_trap <= 1'b1;
              g_trap_req_o.last_trap     <= 8'd27;
              g_trap_req_o.epc           <= cur_pc_q;
              g_trap_req_o.cause         <= EXC_CHIM_GUEST_RET;
              g_trap_req_o.tval          <= 64'd0;
              g_retire_inc_o             <= 1'b1;
              fe_st_q                    <= FE_IDLE;
            end else begin
              tos_act_q <= 4'd0;
              if (rat_cnt_q == 4'd0) begin
                rat_fill_rd_q <= 1'b0; rat_ret_st_q <= FE_TOS_RD; fe_st_q <= FE_RAT_FILL;
              end else fe_st_q <= FE_TOS_RD;
            end
          end else if (c0_f3_c == 3'd5) begin
            // Structured Control Flow & Multi-Function Calls
            if (!cur_from_uoc_q) cur_const_q <= leb_shared_c[63:0];
            unique case (c0_sub_c)
              5'd0: begin // block
                if (cur_from_uoc_q) begin
                  if (gcsp_q < 8'd128) gcsp_q <= gcsp_q + 8'd1;
                  gcstk_ops_q    <= gcstk_ops_q + 64'd1;
                  g_pc_q         <= cur_next_pc_q;
                  g_retire_inc_o <= 1'b1;
                  fe_st_q        <= FE_FETCH;
                end else begin
                  cf_rd_is_if_q <= 1'b0;
                  g_wb_adr_q    <= chim_cf_base_i + {37'd0, cur_coff_c, 3'b000};
                  g_wb_sent_q   <= 1'b0;
                  fe_st_q       <= FE_CF_RD;
                end
              end
              5'd1: begin // loop
                if (gcsp_q < 8'd128) gcsp_q <= gcsp_q + 8'd1;
                gcstk_ops_q    <= gcstk_ops_q + 64'd1;
                g_pc_q         <= cur_next_pc_q;
                g_retire_inc_o <= 1'b1;
                fe_st_q        <= FE_FETCH;
              end
              5'd2: begin // if: read & pop TOS cond -> CF_RD
                tos_act_q <= 4'd1;
                if ((rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0)) begin
                  rat_fill_rd_q <= 1'b0; rat_ret_st_q <= FE_TOS_RD; fe_st_q <= FE_RAT_FILL;
                end else fe_st_q <= FE_TOS_RD;
              end
              5'd3: begin // else
                gc_br_is_else_q <= 1'b1;
                gc_br_depth_q   <= 8'd0;
                fe_st_q         <= FE_GCSTK_RD;
              end
              5'd4, 5'd8: begin // end / return
                if ((c0_sub_c == 5'd4) && (gcsp_q > frame_gcsp_base_q)) begin
                  gcsp_q         <= gcsp_q - 8'd1;
                  gcstk_ops_q    <= gcstk_ops_q + 64'd1;
                  g_pc_q         <= cur_next_pc_q;
                  g_retire_inc_o <= 1'b1;
                  fe_st_q        <= FE_FETCH;
                end else if (call_sp_q == 4'd0) begin
                  if (osp_total_c == 9'd0) begin
                    g_trap_req_o.valid         <= 1'b1;
                    g_trap_req_o.clear_wdt     <= 1'b1;
                    g_trap_req_o.set_ret_seen  <= 1'b1;
                    g_trap_req_o.set_last_trap <= 1'b1;
                    g_trap_req_o.last_trap     <= 8'd27;
                    g_trap_req_o.epc           <= cur_pc_q;
                    g_trap_req_o.cause         <= EXC_CHIM_GUEST_RET;
                    g_trap_req_o.tval          <= 64'd0;
                    g_retire_inc_o             <= 1'b1;
                    fe_st_q                    <= FE_IDLE;
                  end else begin
                    tos_act_q <= 4'd0;
                    if (rat_cnt_q == 4'd0) begin
                      rat_fill_rd_q <= 1'b0; rat_ret_st_q <= FE_TOS_RD; fe_st_q <= FE_RAT_FILL;
                    end else fe_st_q <= FE_TOS_RD;
                  end
                end else begin
                  call_sp_q         <= call_sp_q - 4'd1;
                  gcsp_q            <= frame_gcsp_base_q;
                  frame_gcsp_base_q <= ret_top_c[31:24];
                  gcstk_ops_q       <= gcstk_ops_q + 64'd1;
                  g_retire_inc_o    <= 1'b1;
                  unw_tgt_osp_q     <= ret_osp_c;
                  unw_keep_q        <= ret_ar_c;
                  unw_tgt_pc_q      <= ret_rpc_c;
                  fe_st_q           <= FE_UNWIND;
                end
              end
              5'd5: begin // br <depth>
                gc_br_is_else_q <= 1'b0;
                gc_br_depth_q   <= cur_ir_q[27:20];
                fe_st_q         <= FE_GCSTK_RD;
              end
              5'd6: begin // br_if <depth>: read & pop TOS cond
                tos_act_q <= 4'd2;
                if ((rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0)) begin
                  rat_fill_rd_q <= 1'b0; rat_ret_st_q <= FE_TOS_RD; fe_st_q <= FE_RAT_FILL;
                end else fe_st_q <= FE_TOS_RD;
              end
              5'd7: begin // br_table: read & pop TOS idx -> FE_BR_TBL
                tos_act_q <= 4'd3;
                if ((rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0)) begin
                  rat_fill_rd_q <= 1'b0; rat_ret_st_q <= FE_TOS_RD; fe_st_q <= FE_RAT_FILL;
                end else fe_st_q <= FE_TOS_RD;
              end
              5'd9: begin // call <fidx>
                gcall_is_ind_q  <= 1'b0;
                gcall_phase_q   <= 1'b0;
                gcall_fidx_q    <= cur_from_uoc_q ? cur_const_q[6:0] : leb_shared_c[6:0];
                gcall_ret_off_q <= cur_from_uoc_q
                                 ? (cur_next_pc_q[23:0] - chim_code_base_i[23:0])
                                 : (cur_coff_c + {20'd0, 4'd1 + leb_shared_c[67:64]});
                fe_st_q         <= FE_GCALL_RD;
              end
              5'd10: begin // call_indirect <type> <tbl>: read & pop TOS idx -> FE_GCALL_RD
                gcall_is_ind_q   <= 1'b1;
                gcall_phase_q    <= 1'b0;
                gcall_exp_type_q <= cur_from_uoc_q ? cur_const_q[7:0] : leb_shared_c[7:0];
                gcall_ret_off_q  <= cur_from_uoc_q
                                  ? (cur_next_pc_q[23:0] - chim_code_base_i[23:0])
                                  : (cur_coff_c + {20'd0, 4'd2 + leb_shared_c[67:64]});
                tos_act_q        <= 4'd4;
                if ((rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0)) begin
                  rat_fill_rd_q <= 1'b0; rat_ret_st_q <= FE_TOS_RD; fe_st_q <= FE_RAT_FILL;
                end else fe_st_q <= FE_TOS_RD;
              end
              default: begin // unreachable
                g_trap_req_o.valid         <= 1'b1;
                g_trap_req_o.set_last_trap <= 1'b1;
                g_trap_req_o.last_trap     <= 8'd21;
                g_trap_req_o.epc           <= cur_pc_q;
                g_trap_req_o.cause         <= EXC_CHIM_UNKNOWN_OP;
                g_trap_req_o.tval          <= cur_pc_q;
                fe_st_q                    <= FE_IDLE;
              end
            endcase
          end else if ((c0_f3_c == 3'd6) && (c0_sub_c == 5'd2) && (cur_ir_q[21:20] < 2'd2)) begin
            // Pure frontend conditional / unconditional branch (Bcc / B)
            g_pc_q         <= ((cur_ir_q[21:20] == 2'd1) || eval_cond4(greg_word_q[11:8], nzcv_q))
                            ? greg_br_tgt_c : cur_next_pc_q;
            g_retire_inc_o <= 1'b1;
            fe_st_q        <= FE_FETCH;
          end else if ((c0_f3_c == 3'd6) && (c0_sub_c == 5'd3)) begin
            // Block transfer (PUSH / POP / STMIA / LDMIA) -> FE_PP_SEQ
            logic [8:0] m9_v;
            logic [3:0] pc_v;
            m9_v = cur_ir_q[25] ? {1'b0, greg_word_q[7:0]} : greg_word_q[8:0];
            pc_v = {3'd0, m9_v[0]} + {3'd0, m9_v[1]} + {3'd0, m9_v[2]} + {3'd0, m9_v[3]} +
                   {3'd0, m9_v[4]} + {3'd0, m9_v[5]} + {3'd0, m9_v[6]} + {3'd0, m9_v[7]} +
                   {3'd0, m9_v[8]};
            pp_is_push_q   <= cur_ir_q[20];
            pp_is_ldmstm_q <= cur_ir_q[25];
            pp_base_reg_q  <= cur_ir_q[25] ? {2'd0, greg_word_q[10:8]} : 5'd13;
            pp_extra_reg_q <= cur_ir_q[24:21];
            pp_mask_q      <= m9_v;
            pp_cnt_q       <= pc_v;
            pp_idx_q       <= 4'd0;
            pp_k_q         <= 4'd0;
            pp_did_init_q  <= 1'b0;
            pp_did_pc_q    <= 1'b0;
            fe_st_q        <= FE_PP_SEQ;
          end else if (c0_f3_c == 3'd7) begin
            // Guest 128b SIMD -> vsubop_mem read already issued this cycle!
            vsub_sublen_q <= leb_shared_c[67:64];
            vsub_lane_q   <= (leb_shared_c[67:64] == 4'd1) ? guest_bytes_q[19:16] : guest_bytes_q[27:24];
            v128_phase_q  <= 2'd0;
            fe_st_q       <= FE_V128_SEQ;
          end else begin
            // ALL standard RV64IMACBV microcoded ops (via u_ucode_seq)!
            if (!cur_from_uoc_q) begin
              cur_const_q <= leb_shared_c[63:0];
              if (c0_f3_c == 3'd1) begin
                cur_next_pc_q <= cur_pc_q + {60'd0, 4'd1 + leb_shared_c[67:64]};
              end else if ((c0_f3_c == 3'd2) && ((c0_sub_c[2:0] == 3'd4) || (c0_sub_c[2:0] == 3'd5))) begin
                cur_next_pc_q <= cur_pc_q + {60'd0, 4'd1 + leb_shared_c[67:64]};
              end else if (c0_f3_c == 3'd3) begin
                cur_next_pc_q <= cur_pc_q + {59'd0, 5'd2 + {1'b0, leb_shared_c[67:64]}};
              end
            end
            // Ensure Stack-RAT capacity/operands before entering FE_ISSUE_UOP!
            if (seq_need_push_w && (rat_cnt_q == 4'd8)) begin
              rat_ret_st_q <= FE_ISSUE_UOP;
              fe_st_q      <= FE_RAT_SPILL;
            end else if ((rat_cnt_q < {2'b00, seq_need_ops_w}) && (osp_mem_q != 9'd0)) begin
              rat_fill_rd_q <= 1'b0;
              rat_ret_st_q  <= FE_DISPATCH; // Re-check in case 2+ fills needed!
              fe_st_q       <= FE_RAT_FILL;
            end else begin
              saved_cin_q <= nzcv_q[1];
              fe_st_q     <= FE_ISSUE_UOP;
            end
          end
        end

        // ---- 3. Issue Standard RV64IMACBV Micro-Ops to Unified Shared Backend ----
        FE_ISSUE_UOP: begin
          if (uop_issued_q && backend_done_i) begin
            uop_issued_q <= 1'b0;
            if (backend_err_i) begin
              fe_st_q <= FE_IDLE;
            end else begin
              // Update generic 4-bit NZCV flags from shared mosaic_alu / result
              unique case (seq_uop_sb_w.wr_nzcv)
                3'd1: nzcv_q <= {backend_res_i[2], backend_res_i[3], backend_res_i[5], backend_res_i[4]}; // ADD aux6
                3'd2: nzcv_q <= {backend_res_i[2], backend_res_i[3], ~backend_res_i[5], backend_res_i[4]}; // SUB aux6 (ARM C=~borrow!)
                3'd3: nzcv_q[3:2] <= {backend_res_i[31], (backend_res_i[31:0] == 32'd0)};
                3'd4: nzcv_q[1]   <= backend_res_i[0];
                3'd5: nzcv_q[3:1] <= {backend_res_i[31], (backend_res_i[31:0] == 32'd0), backend_res_i[0]};
                3'd6: nzcv_q[3:1] <= {backend_res_i[31], (backend_res_i[31:0] == 32'd0), backend_res_i[31]};
                default: ;
              endcase

              if (seq_cap_sh_w)   sh_amt_q <= backend_res_i[7:0];
              if (seq_cap_grow_w) begin
                cur_const_q[15:0] <= chim_linmem_lim_i[31:16];
                if ((backend_res_i[31:16] == 16'd0) && (grow_new_lim_c <= {32'd0, chim_linmem_max_i})) begin
                  imm_fn_ov_q         <= 2'd1;
                  g_linmem_grow_we_o  <= 1'b1;
                  g_linmem_grow_lim_o <= grow_new_lim_c;
                end else begin
                  imm_fn_ov_q <= 2'd2;
                end
              end

              if (seq_cap_pc_w) begin
                // BX Rm or MOV/ADD PC (r15) write!
                logic [30:0] pc31_v;
                pc31_v = backend_res_i[31:1];
                if (pc31_v == chim_ret_sentinel_i[31:1]) begin
                  tos_act_q <= 4'd6; // Read r0 -> trap EXC_CHIM_GUEST_RET!
                  fe_st_q   <= FE_TOS_RD;
                end else if ({pc31_v, 1'b0} < chim_linmem_base_i[31:0]) begin
                  if ({32'd0, pc31_v, 1'b0} >= chim_linmem_lim_i) begin
                    g_trap_req_o.valid         <= 1'b1;
                    g_trap_req_o.set_oob_seen  <= 1'b1;
                    g_trap_req_o.set_last_trap <= 1'b1;
                    g_trap_req_o.last_trap     <= 8'd20;
                    g_trap_req_o.epc           <= cur_pc_q;
                    g_trap_req_o.cause         <= EXC_CHIM_OOB;
                    g_trap_req_o.tval          <= {32'd0, pc31_v, 1'b0};
                    fe_st_q                    <= FE_IDLE;
                  end else begin
                    g_pc_q         <= chim_linmem_base_i + {32'd0, pc31_v, 1'b0};
                    g_retire_inc_o <= 1'b1;
                    fe_st_q        <= FE_FETCH;
                  end
                end else begin
                  g_pc_q         <= {cur_pc_q[63:32], pc31_v, 1'b0};
                  g_retire_inc_o <= 1'b1;
                  fe_st_q        <= FE_FETCH;
                end
              end else if (seq_is_last_w) begin
                // Commit Stack-RAT delta cleanly
                case (seq_stack_delta_w)
                  3'sd1: begin
                    tos_ptr_q <= tos_ptr_q + 3'd1;
                    rat_cnt_q <= rat_cnt_q + 4'd1;
                  end
                  -3'sd1: begin
                    tos_ptr_q <= tos_ptr_q - 3'd1;
                    rat_cnt_q <= (rat_cnt_q >= 4'd1) ? (rat_cnt_q - 4'd1) : 4'd0;
                  end
                  -3'sd2: begin
                    tos_ptr_q <= tos_ptr_q - 3'd2;
                    rat_cnt_q <= (rat_cnt_q >= 4'd2) ? (rat_cnt_q - 4'd2) : 4'd0;
                  end
                  default: ;
                endcase
                // Advance guest PC (BL jumps to greg_br_tgt_c; all others to cur_next_pc_q!)
                g_pc_q  <= ((c0_f3_c == 3'd6) && (c0_sub_c == 5'd2) && (cur_ir_q[21:20] == 2'd2))
                         ? greg_br_tgt_c : cur_next_pc_q;
                fe_st_q <= FE_FETCH;
              end else begin
                step_q <= step_q + 4'd1;
              end
            end
          end
        end

        // ---- 4. Hardware Stack-RAT Spill & Fill (via Standard ADDI uops!) ----
        FE_RAT_SPILL: begin
          if (uop_issued_q && backend_done_i) begin
            uop_issued_q <= 1'b0;
            if (osp_mem_q < 9'd255) osp_mem_q <= osp_mem_q + 9'd1;
            rat_cnt_q    <= 4'd7;
            saved_cin_q  <= nzcv_q[1];
            fe_st_q      <= rat_ret_st_q;
          end
        end

        FE_RAT_FILL: begin
          if (!rat_fill_rd_q) begin
            rat_fill_rd_q <= 1'b1;
          end else if (uop_issued_q && backend_done_i) begin
            uop_issued_q  <= 1'b0;
            rat_fill_rd_q <= 1'b0;
            osp_mem_q     <= osp_mem_q - 9'd1;
            rat_cnt_q     <= rat_cnt_q + 4'd1;
            fe_st_q       <= rat_ret_st_q;
          end
        end

        // ---- 5. TOS / r0 Read & Push Helper ----
        FE_TOS_RD: begin
          if ((tos_act_q == 4'd7) && (rat_cnt_q == 4'd8)) begin
            rat_ret_st_q <= FE_TOS_RD;
            fe_st_q      <= FE_RAT_SPILL;
          end else if (uop_issued_q && backend_done_i) begin
            uop_issued_q <= 1'b0;
            tos_val_q    <= backend_res_i;
            unique case (tos_act_q)
              4'd0, 4'd6: begin // Guest Return (Stack-RAT TOS or Bank-2 r0!)
                g_trap_req_o.valid         <= 1'b1;
                g_trap_req_o.clear_wdt     <= 1'b1;
                g_trap_req_o.set_ret_seen  <= 1'b1;
                g_trap_req_o.set_last_trap <= 1'b1;
                g_trap_req_o.last_trap     <= 8'd27;
                g_trap_req_o.epc           <= cur_pc_q;
                g_trap_req_o.cause         <= EXC_CHIM_GUEST_RET;
                g_trap_req_o.tval          <= (tos_act_q == 4'd6) ? {32'd0, backend_res_i[31:0]} : backend_res_i;
                g_retire_inc_o             <= 1'b1;
                fe_st_q                    <= FE_IDLE;
              end
              4'd1: begin // Structured `if`: pop cond -> CF_RD
                if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                cf_rd_is_if_q <= 1'b1;
                g_wb_adr_q    <= chim_cf_base_i + {37'd0, cur_coff_c, 3'b000};
                g_wb_sent_q   <= 1'b0;
                fe_st_q       <= FE_CF_RD;
              end
              4'd2: begin // Structured `br_if`: pop cond
                if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                if (backend_res_i[31:0] != 32'd0) begin
                  gc_br_is_else_q <= 1'b0;
                  gc_br_depth_q   <= cur_ir_q[27:20];
                  fe_st_q         <= FE_GCSTK_RD;
                end else begin
                  gcstk_ops_q    <= gcstk_ops_q + 64'd1;
                  g_pc_q         <= cur_next_pc_q;
                  g_retire_inc_o <= 1'b1;
                  fe_st_q        <= FE_FETCH;
                end
              end
              4'd3: begin // Structured `br_table`: pop idx -> FE_BR_TBL
                if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                gcall_tidx_q  <= backend_res_i[31:0];
                gcall_phase_q <= 1'b0;
                g_wb_adr_q    <= chim_cf_base_i + {37'd0, cur_coff_c, 3'b000};
                g_wb_sent_q   <= 1'b0;
                fe_st_q       <= FE_BR_TBL;
              end
              4'd4: begin // Indirect call: pop idx -> FE_GCALL_RD (itbl read issued this cycle!)
                if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                gcall_tidx_q <= backend_res_i[31:0];
                fe_st_q      <= FE_GCALL_RD;
              end
              4'd5: begin // Guest 128b SIMD scalar operand popped from TOS
                if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                v128_phase_q <= 2'd1;
                fe_st_q      <= FE_V128_SEQ;
              end
              4'd7: begin // Push v128 scalar result onto Stack-RAT -> done!
                tos_ptr_q <= tos_ptr_q + 3'd1;
                rat_cnt_q <= rat_cnt_q + 4'd1;
                g_pc_q    <= cur_next_pc_q;
                fe_st_q   <= FE_FETCH;
              end
              default: fe_st_q <= FE_FETCH;
            endcase
          end
        end

        // ---- 6. Guest Control-Flow Side-Table, br_table, GCStk & Call Frames ----
        FE_CF_RD: begin
          if (!g_wb_sent_q) begin
            if (g_wb_gnt_i) g_wb_sent_q <= 1'b1;
          end else if (g_wb_ack_i || g_wb_err_i) begin
            g_wb_sent_q <= 1'b0;
            if (g_wb_err_i) begin
              g_trap_req_o.valid <= 1'b1; g_trap_req_o.epc <= cur_pc_q;
              g_trap_req_o.cause <= mosaic_pkg::EXC_LOAD_ACCESS; g_trap_req_o.tval <= g_wb_adr_q;
              fe_st_q <= FE_IDLE;
            end else if (!cf_rd_is_if_q) begin
              if (gcsp_q < 8'd128) gcsp_q <= gcsp_q + 8'd1;
              cf_uoc_fill_q  <= 1'b1;
              cf_uoc_aux_q   <= g_wb_dat_i[31:0];
              cf_uoc_msz_q   <= 4'd0;
              gcstk_ops_q    <= gcstk_ops_q + 64'd1;
              g_pc_q         <= cur_pc_q + 64'd2;
              g_retire_inc_o <= 1'b1;
              fe_st_q        <= FE_FETCH;
            end else begin
              if (!cur_from_uoc_q && (g_wb_dat_i[23:16] == 8'd0) && (g_wb_dat_i[55:48] == 8'd0)) begin
                cf_uoc_fill_q <= 1'b1;
                cf_uoc_aux_q  <= {g_wb_dat_i[47:32], g_wb_dat_i[15:0]};
                cf_uoc_msz_q  <= {3'b000, g_wb_dat_i[24]};
              end
              if (tos_val_q[31:0] != 32'd0) begin
                if (gcsp_q < 8'd128) gcsp_q <= gcsp_q + 8'd1;
                g_pc_q <= cur_pc_q + 64'd2;
              end else if (g_wb_dat_i[55:32] != 24'd0) begin
                if (gcsp_q < 8'd128) gcsp_q <= gcsp_q + 8'd1;
                g_pc_q <= chim_code_base_i + {40'd0, g_wb_dat_i[55:32]};
              end else begin
                g_pc_q <= chim_code_base_i + {40'd0, g_wb_dat_i[23:0]};
              end
              gcstk_ops_q    <= gcstk_ops_q + 64'd1;
              g_retire_inc_o <= 1'b1;
              fe_st_q        <= FE_FETCH;
            end
          end
        end

        FE_BR_TBL: begin
          if (!g_wb_sent_q) begin
            if (g_wb_gnt_i) g_wb_sent_q <= 1'b1;
          end else if (g_wb_ack_i || g_wb_err_i) begin
            g_wb_sent_q <= 1'b0;
            if (g_wb_err_i) begin
              g_trap_req_o.valid <= 1'b1; g_trap_req_o.epc <= cur_pc_q;
              g_trap_req_o.cause <= mosaic_pkg::EXC_LOAD_ACCESS; g_trap_req_o.tval <= g_wb_adr_q;
              fe_st_q <= FE_IDLE;
            end else if (!gcall_phase_q) begin
              if (gcall_tidx_q >= {16'd0, g_wb_dat_i[39:24]}) begin
                gc_br_is_else_q <= 1'b0;
                gc_br_depth_q   <= g_wb_dat_i[47:40];
                fe_st_q         <= FE_GCSTK_RD;
              end else begin
                g_wb_adr_q    <= chim_cf_base_i + {40'd0, g_wb_dat_i[23:0]} + {32'd0, gcall_tidx_q};
                gcall_phase_q <= 1'b1;
              end
            end else begin
              /* verilator lint_off UNUSEDSIGNAL */
              logic [63:0] bsh_v;
              /* verilator lint_on UNUSEDSIGNAL */
              bsh_v           = g_wb_dat_i >> {g_wb_adr_q[2:0], 3'b000};
              gc_br_is_else_q <= 1'b0;
              gc_br_depth_q   <= bsh_v[7:0];
              fe_st_q         <= FE_GCSTK_RD;
            end
          end
        end

        FE_GCSTK_RD: begin
          logic [7:0] avail_v;
          avail_v     = gcsp_q - frame_gcsp_base_q;
          gcstk_ops_q <= gcstk_ops_q + 64'd1;
          if (gc_br_is_else_q) begin
            if (gcsp_q > frame_gcsp_base_q) gcsp_q <= gcsp_q - 8'd1;
            g_pc_q         <= chim_code_base_i + {40'd0, gcstk_rd_q[23:0]};
            g_retire_inc_o <= 1'b1;
            fe_st_q        <= FE_FETCH;
          end else if (gc_br_depth_q >= avail_v) begin
            if (call_sp_q == 4'd0) begin
              if (osp_total_c == 9'd0) begin
                g_trap_req_o.valid         <= 1'b1;
                g_trap_req_o.clear_wdt     <= 1'b1;
                g_trap_req_o.set_ret_seen  <= 1'b1;
                g_trap_req_o.set_last_trap <= 1'b1;
                g_trap_req_o.last_trap     <= 8'd27;
                g_trap_req_o.epc           <= cur_pc_q;
                g_trap_req_o.cause         <= EXC_CHIM_GUEST_RET;
                g_trap_req_o.tval          <= 64'd0;
                g_retire_inc_o             <= 1'b1;
                fe_st_q                    <= FE_IDLE;
              end else begin
                tos_act_q <= 4'd0;
                if (rat_cnt_q == 4'd0) begin
                  rat_fill_rd_q <= 1'b0; rat_ret_st_q <= FE_TOS_RD; fe_st_q <= FE_RAT_FILL;
                end else fe_st_q <= FE_TOS_RD;
              end
            end else begin
              call_sp_q         <= call_sp_q - 4'd1;
              gcsp_q            <= frame_gcsp_base_q;
              frame_gcsp_base_q <= ret_top_c[31:24];
              g_retire_inc_o    <= 1'b1;
              unw_tgt_osp_q     <= ret_osp_c;
              unw_keep_q        <= ret_ar_c;
              unw_tgt_pc_q      <= ret_rpc_c;
              fe_st_q           <= FE_UNWIND;
            end
          end else begin
            logic [7:0] idx_v;
            idx_v          = gcsp_q - 8'd1 - gc_br_depth_q;
            gcsp_q         <= gcstk_rd_q[35] ? (idx_v + 8'd1) : idx_v;
            g_retire_inc_o <= 1'b1;
            unw_tgt_osp_q  <= {1'b0, gcstk_rd_q[31:24]};
            unw_keep_q     <= gcstk_rd_q[34];
            unw_tgt_pc_q   <= chim_code_base_i + {40'd0, gcstk_rd_q[23:0]};
            fe_st_q        <= FE_UNWIND;
          end
        end

        FE_UNWIND: begin
          if (osp_total_c == (unw_tgt_osp_q + {8'd0, unw_keep_q})) begin
            g_pc_q  <= unw_tgt_pc_q;
            fe_st_q <= FE_FETCH;
          end else if (!unw_keep_q) begin
            if (unw_tgt_osp_q <= osp_mem_q) begin
              osp_mem_q <= unw_tgt_osp_q;
              rat_cnt_q <= 4'd0;
            end else begin
              logic [2:0] keep3_v;
              logic [3:0] keep4_v;
              logic [2:0] drop3_v;
              keep4_v   = unw_tgt_osp_q[3:0] - osp_mem_q[3:0];
              keep3_v   = keep4_v[2:0];
              drop3_v   = rat_cnt_q[2:0] - keep3_v;
              tos_ptr_q <= tos_ptr_q - drop3_v;
              rat_cnt_q <= keep4_v;
            end
            g_pc_q  <= unw_tgt_pc_q;
            fe_st_q <= FE_FETCH;
          end else if ((rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0)) begin
            rat_fill_rd_q <= 1'b0;
            rat_ret_st_q  <= FE_UNWIND;
            fe_st_q       <= FE_RAT_FILL;
          end else if (unw_tgt_osp_q <= osp_mem_q) begin
            osp_mem_q <= unw_tgt_osp_q;
            rat_cnt_q <= (rat_cnt_q != 4'd0) ? 4'd1 : 4'd0;
            g_pc_q    <= unw_tgt_pc_q;
            fe_st_q   <= FE_FETCH;
          end else if (uop_issued_q && backend_done_i) begin
            logic [3:0] keep4_v;
            logic [2:0] base_p_v, dst_p_v;
            uop_issued_q <= 1'b0;
            keep4_v      = unw_tgt_osp_q[3:0] - osp_mem_q[3:0];
            base_p_v     = tos_ptr_q - rat_cnt_q[2:0] + 3'd1;
            dst_p_v      = base_p_v + keep4_v[2:0];
            tos_ptr_q    <= dst_p_v;
            rat_cnt_q    <= keep4_v + 4'd1;
            g_pc_q       <= unw_tgt_pc_q;
            fe_st_q      <= FE_FETCH;
          end else if (!fe_uop_valid_o && !uop_issued_q) begin
            // Already aligned in dst_p == tos_ptr
            g_pc_q  <= unw_tgt_pc_q;
            fe_st_q <= FE_FETCH;
          end
        end

        FE_GCALL_RD: begin
          if (gcall_is_ind_q && !gcall_phase_q) begin
            // HW CFI bounds & type check on itbl_rd_q!
            if ((gcall_tidx_q >= {16'd0, itbl_len_q}) || !itbl_rd_q[15] || (itbl_rd_q[14:7] != gcall_exp_type_q)) begin
              g_trap_req_o.valid         <= 1'b1;
              g_trap_req_o.set_last_trap <= 1'b1;
              g_trap_req_o.last_trap     <= 8'd23;
              g_trap_req_o.epc           <= cur_pc_q;
              g_trap_req_o.cause         <= EXC_CHIM_CALL_TRAP;
              g_trap_req_o.tval          <= {16'd0, gcall_exp_type_q, 8'd0, gcall_tidx_q};
              fe_st_q                    <= FE_IDLE;
            end else begin
              gcall_fidx_q  <= itbl_rd_q[6:0];
              gcall_phase_q <= 1'b1;
            end
          end else begin
            if (!ftbl_rd_q[45] || (call_sp_q >= 4'd13) || (osp_total_c < {4'd0, ftbl_rd_q[28:24]})) begin
              g_trap_req_o.valid         <= 1'b1;
              g_trap_req_o.set_last_trap <= 1'b1;
              g_trap_req_o.last_trap     <= 8'd23;
              g_trap_req_o.epc           <= cur_pc_q;
              g_trap_req_o.cause         <= EXC_CHIM_CALL_TRAP;
              g_trap_req_o.tval          <= {57'd0, gcall_fidx_q};
              fe_st_q                    <= FE_IDLE;
            end else begin
              logic [7:0] arg_base_v;
              arg_base_v           = osp_total_c[7:0] - {3'd0, ftbl_rd_q[28:24]};
              ret_stk_q[call_sp_q] <= {ftbl_rd_q[36:35], arg_base_v, frame_gcsp_base_q, gcall_ret_off_q};
              cs_n_params_q        <= ftbl_rd_q[28:24];
              cs_n_locals_q        <= ftbl_rd_q[34:29];
              cs_tgt_pc_q          <= chim_code_base_i + {40'd0, ftbl_rd_q[23:0]};
              cs_phase_q           <= (ftbl_rd_q[28:24] != 5'd0) ? 2'd0 : 2'd1;
              cs_idx_q             <= (ftbl_rd_q[28:24] != 5'd0) ? {1'b0, ftbl_rd_q[28:24]} : 6'd0;
              gcstk_ops_q          <= gcstk_ops_q + 64'd1;
              g_retire_inc_o       <= 1'b1;
              fe_st_q              <= FE_CALL_SETUP;
            end
          end
        end

        FE_CALL_SETUP: begin
          if ((cs_phase_q == 2'd0) && (cs_idx_q == 6'd0)) begin
            cs_phase_q <= 2'd1;
            cs_idx_q   <= {1'b0, cs_n_params_q};
          end else if ((cs_phase_q == 2'd0) && (rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0)) begin
            rat_fill_rd_q <= 1'b0;
            rat_ret_st_q  <= FE_CALL_SETUP;
            fe_st_q       <= FE_RAT_FILL;
          end else if ((cs_phase_q == 2'd1) && (cs_idx_q >= cs_n_locals_q)) begin
            call_sp_q         <= call_sp_q + 4'd1;
            frame_gcsp_base_q <= gcsp_q;
            g_pc_q            <= cs_tgt_pc_q;
            fe_st_q           <= FE_FETCH;
          end else if (uop_issued_q && backend_done_i) begin
            uop_issued_q <= 1'b0;
            if (cs_phase_q == 2'd0) begin
              if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
              cs_idx_q <= cs_idx_q - 6'd1;
            end else begin
              cs_idx_q <= cs_idx_q + 6'd1;
            end
          end
        end

        // ---- 7. Register-Bank Block Transfer (`PUSH / POP / STMIA / LDMIA`) ----
        FE_PP_SEQ: begin
          if (!pp_did_init_q) begin
            if (uop_issued_q && backend_done_i) begin
              uop_issued_q  <= 1'b0;
              pp_did_init_q <= 1'b1;
            end
          end else if (pp_idx_q < 4'd9) begin
            if (!pp_mask_q[pp_idx_q]) begin
              pp_idx_q <= pp_idx_q + 4'd1;
            end else if (uop_issued_q && backend_done_i) begin
              uop_issued_q <= 1'b0;
              if (backend_err_i) begin
                fe_st_q <= FE_IDLE;
              end else begin
                if (!pp_is_push_q && (pp_idx_q == 4'd8) && (pp_extra_reg_q == 4'd15)) begin
                  pp_pop_pc_q <= backend_res_i[31:1];
                  pp_did_pc_q <= 1'b1;
                end
                pp_idx_q <= pp_idx_q + 4'd1;
                pp_k_q   <= pp_k_q + 4'd1;
              end
            end
          end else begin
            // Final writeback / PC branch / sentinel check
            logic need_wb_v;
            need_wb_v = !(pp_is_ldmstm_q && !pp_is_push_q && pp_mask_q[{1'b0, pp_base_reg_q[2:0]}]) &&
                        !(pp_is_push_q && !pp_is_ldmstm_q);
            if (!need_wb_v || (uop_issued_q && backend_done_i)) begin
              uop_issued_q <= 1'b0;
              if (pp_did_pc_q) begin
                if (pp_pop_pc_q == chim_ret_sentinel_i[31:1]) begin
                  tos_act_q <= 4'd6; // Read r0 -> trap EXC_CHIM_GUEST_RET!
                  fe_st_q   <= FE_TOS_RD;
                end else begin
                  g_pc_q         <= ({pp_pop_pc_q, 1'b0} < chim_linmem_base_i[31:0])
                                  ? (chim_linmem_base_i + {32'd0, pp_pop_pc_q, 1'b0})
                                  : {cur_pc_q[63:32], pp_pop_pc_q, 1'b0};
                  g_retire_inc_o <= 1'b1;
                  fe_st_q        <= FE_FETCH;
                end
              end else begin
                if (!need_wb_v) g_retire_inc_o <= 1'b1;
                g_pc_q  <= cur_next_pc_q;
                fe_st_q <= FE_FETCH;
              end
            end
          end
        end

        // ---- 8. Guest 128b SIMD -> Shared `u_vpu_128` & `u_lsu_1p5` ----
        FE_VLOC_XFER: begin
          if (!vloc_xfer_phase_q) begin
            vloc_xfer_phase_q <= 1'b1;
          end else begin
            g_pc_q         <= cur_next_pc_q;
            g_retire_inc_o <= 1'b1;
            fe_st_q        <= FE_FETCH;
          end
        end

        FE_V128_SEQ: begin
          if (v128_phase_q == 2'd0) begin
            logic [3:0] vk_v, vlen_v;
            vk_v   = vsub_rd_q[15:12];
            vlen_v = 4'd1 + vsub_sublen_q +
                     (((vk_v == 4'd1) || (vk_v == 4'd2)) ? (4'd1 + leb_shared_c[67:64])
                      : ((vk_v == 4'd8) || (vk_v == 4'd9)) ? 4'd1 : 4'd0);
            vsub_desc_q   <= vsub_rd_q;
            v128_off_q    <= leb_shared_c[31:0];
            cur_next_pc_q <= cur_pc_q + {60'd0, vlen_v};
            if (vk_v == 4'd0) begin
              g_trap_req_o.valid         <= 1'b1;
              g_trap_req_o.set_last_trap <= 1'b1;
              g_trap_req_o.last_trap     <= 8'd21;
              g_trap_req_o.epc           <= cur_pc_q;
              g_trap_req_o.cause         <= EXC_CHIM_UNKNOWN_OP;
              g_trap_req_o.tval          <= {48'd0, vsub_rd_q};
              fe_st_q                    <= FE_IDLE;
            end else if ((vk_v == 4'd1) || (vk_v == 4'd2) || (vk_v == 4'd5) ||
                         (vk_v == 4'd7) || (vk_v == 4'd9)) begin
              // Need 1 scalar operand from Stack-RAT TOS first!
              tos_act_q <= 4'd5;
              if ((rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0)) begin
                rat_fill_rd_q <= 1'b0; rat_ret_st_q <= FE_TOS_RD; fe_st_q <= FE_RAT_FILL;
              end else fe_st_q <= FE_TOS_RD;
            end else begin
              v128_phase_q <= 2'd1;
            end
          end else begin
            logic [3:0] vk_v;
            vk_v = vsub_desc_q[15:12];
            if ((vk_v == 4'd1) || (vk_v == 4'd2)) begin
              logic [32:0] hi_off_v;
              hi_off_v                = {1'b0, v128_off_q} + 33'd8;
              fe_vmem_req_o           <= '0;
              fe_vmem_req_o.valid     <= 1'b1;
              fe_vmem_req_o.we        <= (vk_v == 4'd2);
              fe_vmem_req_o.fast128   <= (nano_linmem_host_w[2:0] == 3'b000);
              fe_vmem_req_o.from_guest<= 1'b1;
              fe_vmem_req_o.eew       <= 2'd2;
              fe_vmem_req_o.vreg      <= (vk_v == 4'd2) ? (5'd16 + {1'b0, (vsp_q[3:0] - 4'd1)})
                                                        : (5'd16 + {1'b0, vsp_q[3:0]});
              fe_vmem_req_o.addr      <= nano_linmem_host_w;
              fe_vmem_req_o.stride    <= 64'd4;
              fe_vmem_req_o.cnt       <= (nano_linmem_host_w[2:0] == 3'b000) ? 5'd2 : 5'd4;
              fe_vmem_req_o.i08_oob   <= nano_linmem_oob_w;
              fe_vmem_req_o.i08_tval  <= tos_val_q + {32'd0, v128_off_q};
              fe_vmem_req_o.guest_eff <= tos_val_q;
              fe_vmem_req_o.guest_off <= hi_off_v[31:0];
              fe_vmem_req_o.guest_wrap<= hi_off_v[32];
              fe_vmem_req_o.guest_chk2<= !nano_linmem_oob_w;
              if ((vk_v == 4'd1) && (vsp_q < 5'd16)) vsp_q <= vsp_q + 5'd1;
              if ((vk_v == 4'd2) && (vsp_q != 5'd0)) vsp_q <= vsp_q - 5'd1;
              fe_st_q <= FE_WAIT_VMEM;
            end else if (vpu_req_r_i) begin
              fe_st_q <= FE_WAIT_VPU;
            end
          end
        end

        FE_WAIT_VMEM: begin
          if (backend_done_i) begin
            if (backend_err_i) begin
              fe_st_q <= FE_IDLE;
            end else begin
              g_pc_q         <= cur_next_pc_q;
              g_retire_inc_o <= 1'b1;
              fe_st_q        <= FE_FETCH;
            end
          end
        end

        FE_WAIT_VPU: begin
          if (vpu_rsp_v_i) begin
            if (vpu_rsp_ill_i || vpu_rsp_fp64_i) begin
              g_trap_req_o.valid         <= 1'b1;
              g_trap_req_o.set_last_trap <= 1'b1;
              g_trap_req_o.last_trap     <= 8'd21;
              g_trap_req_o.epc           <= cur_pc_q;
              g_trap_req_o.cause         <= EXC_CHIM_UNKNOWN_OP;
              g_trap_req_o.tval          <= {48'd0, vsub_desc_q};
              fe_st_q                    <= FE_IDLE;
            end else begin
              logic [3:0] vk_v;
              vk_v              = vsub_desc_q[15:12];
              g_vpu_ops_inc_o  <= 1'b1;
              g_vpu_flags_we_o <= 1'b1;
              g_vpu_fflags_o   <= vpu_rsp_fflags_i;
              g_vpu_vxsat_o    <= vpu_rsp_vxsat_i;
              unique case (vk_v)
                4'd3:    if (vsp_q >= 5'd2) vsp_q <= vsp_q - 5'd1;
                4'd6:    if (vsp_q >= 5'd3) vsp_q <= vsp_q - 5'd2;
                4'd7:    if (vsp_q < 5'd16) vsp_q <= vsp_q + 5'd1;
                4'd8,
                4'd10:   if (vsp_q != 5'd0) vsp_q <= vsp_q - 5'd1;
                default: ;
              endcase
              if ((vk_v == 4'd8) || (vk_v == 4'd10)) begin
                // Push scalar result onto Stack-RAT!
                tos_val_q <= vpu_rsp_sca_i;
                tos_act_q <= 4'd7;
                fe_st_q   <= FE_TOS_RD;
              end else begin
                g_pc_q         <= cur_next_pc_q;
                g_retire_inc_o <= 1'b1;
                fe_st_q        <= FE_FETCH;
              end
            end
          end
        end

        // ---- 9. 6..10-Byte 64-bit SLEB128 Constant Fetch ----
        FE_LEB64: begin
          if (!g_wb_sent_q) begin
            if (g_wb_gnt_i) g_wb_sent_q <= 1'b1;
          end else if (g_wb_ack_i || g_wb_err_i) begin
            g_wb_sent_q <= 1'b0;
            if (g_wb_err_i) begin
              g_trap_req_o.valid <= 1'b1; g_trap_req_o.epc <= cur_pc_q;
              g_trap_req_o.cause <= mosaic_pkg::EXC_LOAD_ACCESS; g_trap_req_o.tval <= g_wb_adr_q;
              fe_st_q <= FE_IDLE;
            end else begin
              logic [63:0] new_acc_v, s_ext_v;
              logic [7:0]  by_v;
              by_v      = g_wb_dat_i[{g_wb_adr_q[2:0], 3'b000} +: 8];
              new_acc_v = leb64_acc_q | ({57'd0, by_v[6:0]} << leb64_sh_q);
              if (!by_v[7] || (leb64_sh_q == 6'd63)) begin
                s_ext_v       = (by_v[6] && (leb64_sh_q < 6'd57))
                              ? (new_acc_v | (64'hFFFF_FFFF_FFFF_FFFF << (leb64_sh_q + 6'd7)))
                              : new_acc_v;
                cur_const_q   <= s_ext_v;
                cur_next_pc_q <= g_wb_adr_q + 64'd1;
                cur_from_uoc_q<= 1'b1; // Skip re-decoding LEB128 in FE_DISPATCH!
                if (rat_cnt_q == 4'd8) begin
                  rat_ret_st_q <= FE_ISSUE_UOP;
                  fe_st_q      <= FE_RAT_SPILL;
                end else begin
                  fe_st_q <= FE_ISSUE_UOP;
                end
              end else begin
                leb64_acc_q <= new_acc_v;
                leb64_sh_q  <= leb64_sh_q + 6'd7;
                g_wb_adr_q  <= g_wb_adr_q + 64'd1;
              end
            end
          end
        end

        default: fe_st_q <= FE_FETCH;
      endcase
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_fe_ok_w = &{1'b0, chim_cond_pop_op_i, chim_ret_sentinel_i[0], host_csr_wdata_i,
                          gcstk_rd_q, ftbl_rd_q, nano_cfg_r_w, nano_cfg_rej_w, nano_xcmd_r_w,
                          nano_emit_uoc_hit_w, nano_emit_gpc_w,
                          uoc_scrub_busy_w, vloc_xfer_is_set_q};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_chimera_fe

`default_nettype wire
`endif // MCU_CHIMERA_FE_SV_
