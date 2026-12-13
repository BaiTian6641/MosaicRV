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
    parameter bit          ICG_EN            = 1'b1,
    parameter bit          ASIC_PIPE_OPT     = 1'b0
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

    // Pipelined 2-Wide Streaming Port -> Shared CORE_NPIPE ID -> EX -> MEM(L0) -> WB!
    output logic                        in_guest_pipe_o,
    output logic                        fe_pipe_valid_o,
    output logic [63:0]                 fe_pipe_pc_o,
    output logic [31:0]                 fe_pipe_insn32_o,
    output mcu_core_pkg::fe_sideband_t  fe_pipe_sb_o,
    output logic                        fe_pipe_p1_valid_o,
    output logic [31:0]                 fe_pipe_p1_insn32_o,
    output mcu_core_pkg::fe_p1_sb_t     fe_pipe_p1_sb_o,
    input  logic                        fe_pipe_ready_i,
    input  logic                        np_pipe_empty_i,
    input  logic                        id_wr_nzcv_i,
    input  logic                        ex_wr_nzcv_i,
    input  logic [3:0]                  ex_nzcv_mask_i,
    input  logic [3:0]                  ex_nzcv_val_i,
    output logic [3:0]                  fe_live_nzcv_o,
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
    input  logic                        mem_p1_snoop_v_i,
    input  logic [2:0]                  mem_p1_snoop_slot_i,
    input  logic [31:0]                 mem_p1_snoop_dat_i,
    input  logic                        wb_snoop_v_i,
    input  logic [2:0]                  wb_snoop_slot_i,
    input  logic [31:0]                 wb_snoop_dat_i,
    input  logic                        wb_p1_snoop_v_i,
    input  logic [2:0]                  wb_p1_snoop_slot_i,
    input  logic [31:0]                 wb_p1_snoop_dat_i,
    input  logic                        rf_wb_snoop_v_i,
    input  logic [2:0]                  rf_wb_snoop_slot_i,
    input  logic [31:0]                 rf_wb_snoop_dat_i,
    input  logic                        rf_wb_p1_snoop_v_i,
    input  logic [2:0]                  rf_wb_p1_snoop_slot_i,
    input  logic [31:0]                 rf_wb_p1_snoop_dat_i,
    input  logic [7:0]                  pipe_tos_busy_mask_i,
    input  logic                        fe_pipe_abort_i,

    // Shared `u_bpu` Prediction, Guest RAS & EX Speculative Guest Branch Resolution Port (0 Extra BSRAMs!)
    output logic                        fe_bpu_pred_en_o,
    output logic [63:0]                 fe_bpu_pred_pc_o,
    input  mcu_core_pkg::bpu_pred_t     bpu_pred_i,
    output logic                        fe_bpu_spec_cond_o,
    output logic                        fe_bpu_spec_tkn_o,
    output logic                        fe_ras_push_o,
    output logic [30:0]                 fe_ras_link_o,
    output logic                        fe_ras_pop_o,
    output logic                        fe_ras_restore_o,
    output logic [2:0]                  fe_ras_restore_sp_o,
    output logic [3:0]                  fe_ras_restore_cnt_o,
    input  logic                        bpu_g_ras_valid_i,
    input  logic [31:0]                 bpu_g_ras_top_i,
    input  logic [2:0]                  bpu_g_ras_sp_i,
    input  logic [3:0]                  bpu_g_ras_cnt_i,
    output logic [63:0]                 fe_spec_br_tgt_o,
    output logic                        fe_spec_force_mispred_o,
    input  logic                        g_ex_br_ok_i,
    input  logic                        g_ex_redir_i,
    input  logic                        g_ex_redir_taken_i,
    input  logic [63:0]                 g_ex_redir_tgt_i,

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

    // Shared Disaggregated Scalar FP32 Micro-Op Port (`R01 == 0` -> u_vpu_128 Lane 0 / DivSqrt!)
    output mcu_core_pkg::fp_lane_req_t  fe_sca0_req_o,
    input  mcu_core_pkg::fp_lane_rsp_t  sca0_rsp_i,
    input  logic                        sca_lanes_ready_i,
    output mcu_core_pkg::fp_ds_req_t    fe_scad_req_o,
    input  logic                        scad_ready_i,
    input  mcu_core_pkg::fp_ds_rsp_t    scad_rsp_i,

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
    output logic [1:0]                  g_retire_cnt_o,
    output logic                        g_vpu_ops_inc_o,
    output logic                        g_vpu_flags_we_o,
    output logic [4:0]                  g_vpu_fflags_o,
    output logic                        g_vpu_vxsat_o,
    output logic                        g_linmem_grow_we_o,
    output logic [63:0]                 g_linmem_grow_lim_o,
    output mcu_core_pkg::trap_req_t     g_trap_req_o,

    output logic                        nano_native_bypass_o,
    output logic                        nano_warm_clk_en_o,
    output logic                        sram_sleep_en_o,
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
  localparam logic [4:0] REG_T0    = 5'd28;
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
    FE_GCSTK_RD   = 5'd12,
    FE_GCALL_RD   = 5'd13, // HW CFI / call-table trap emitter (reached from FE_STREAM_CALL_RD)
    FE_UNWIND     = 5'd15,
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
    FE_STREAM_RAT_FILL   = 5'd30,
    FE_STREAM_BRTBL      = 5'd31
  } fe_st_e;

  (* syn_maxfan = 16 *) fe_st_e fe_st_q;
  fe_st_e      rat_ret_st_q;
  fe_st_e      drain_next_st_q;
  logic [31:0] rat_snoop_q [0:7];
  logic [3:0]  tos_act_q; // 0=ret, 1=if, 2=br_if, 3=br_tbl, 4=call_ind, 5=v128_arg, 6=r0_ret, 7=v128_push

  // Guest PC (32b lower + single latched hi32 segment -> cuts 10x 64b adders & mux trees in half!) & Decoded Descriptor
  logic [31:0] g_pc_hi_q;
  logic [31:0] g_pc_q, cur_pc_q, cur_next_pc_q;
  wire  [31:0] stream_pc_q = g_pc_q;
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
  wire [4:0]   push_r_c     = {2'b10, (tos_ptr_q + 3'd1)};
  wire [4:0]   fill_r_c     = {2'b10, (tos_ptr_q - rat_cnt_q[2:0])};

  // Internal 2-wide FE 0-uop retirement pulse accumulator (exact guest minstret!)
  logic        g_retire_inc_q, g_retire_inc2_q;
  assign g_retire_cnt_o = {1'b0, g_retire_inc_q} + {1'b0, g_retire_inc2_q};

  // 4-Entry Strictly In-Order Sliding Descriptor FIFO (`gbuf0_q..gbuf3_q`, scalar regs -> 0 memwr muxes, 0 BSRAMs!)
  typedef struct packed {
    logic [31:0] ir;
    logic [3:0]  len;
    logic [31:0] aux32;
    logic        sext64;
    logic [3:0]  msz;
    logic        is_mem;
    logic        is_v128;
    logic        cold;
  } gbuf_ent_t;

  gbuf_ent_t   gbuf0_q, gbuf1_q, gbuf2_q, gbuf3_q;
  logic [2:0]  gbuf_cnt_q;
  logic        pair_wr_en_q;
  logic [9:0]  pair_wr_idx_q;
  logic        pair_wr_way_q;
  logic [31:0] pair_wr_ir_q;
  logic [3:0]  pair_wr_len_q;
  logic [31:0] pair_wr_aux32_q;
  logic        pair_wr_sext64_q;
  logic        pair_wr_msz0_q;
  logic        pair_wr_is_mem_q;
  logic [31:0] fetch_pc_q;
  logic        uoc_pend_q;
  logic [31:0] uoc_pend_pc_q;
  logic        uoc_pend_cold_q;
  logic        uoc_miss_pend_q;
  logic [31:0] uoc_miss_pc_q;
  logic        cold_pipe_live_q;  // Keeps CORE_NPIPE active during normal cold UOC fill (ZERO FE_PIPE_DRAIN!)
  // Compact single-entry location latch for uncached structured br/else UOC aux32 patch (0 FIFO overhead!)
  logic        br_loc_v_q, br_loc_way_q;
  logic [15:0] br_loc_pc_q;
  logic [9:0]  br_loc_idx_q;
  // 16-Entry Distributed-RAM Structured Jump-Table Target Cache (0 BSRAMs, ~54 LUTs, 1-cyc br_table!)
  (* ram_style = "distributed" *) logic [53:0] bt_mem [0:15];
  logic [15:0] bt_v_q;
  logic        sbr_from_bt_q;

  // 2-Deep Shared-BPU Speculative Guest Branch Checkpoint FIFO (`spec_q[0..1]`, strictly in-order!)
  typedef struct packed {
    logic [2:0]  tos_ptr;
    logic [3:0]  rat_cnt;
    logic [7:0]  gcsp_save;
    logic [31:0] br_pc;
    logic        pred_tkn;
    logic        is_br_if;
    logic        is_if;
    logic        if_has_else;
    logic [7:0]  br_depth;
    logic [8:0]  osp_after_pop;
    logic [31:0] br_taken_tgt;
    logic        br_fast_ok;
    logic [7:0]  br_new_gcsp;
    logic        force_mispred;
    logic        is_ras_ret;
    logic        ras_is_pop;
    logic [2:0]  ras_sp;
    logic [3:0]  ras_cnt;
  } spec_ent_t;

  spec_ent_t   spec0_q, spec1_q;
  logic        spec_head_q, spec_tail_q;
  logic [1:0]  spec_cnt_q;
  logic        spec_br_gc_rd_pend_q;
  logic        spec_br_gc_rd_slot_q;
  logic        sbr_already_retired_q;
  logic        sbr_has_loc_q, sbr_uoc_way_q;
  logic [9:0]  sbr_uoc_idx_q;
  logic        ras_force_cap_q, ras_cap_retired_q, ras_pop_cap_pend_q, ras_is_pop_cap_q, pp_ras_pc_q;

  wire spec_ent_t spec_head_c = spec_head_q ? spec1_q : spec0_q;
  wire [7:0]      spec_gc_depth_c = spec_br_gc_rd_slot_q ? spec1_q.br_depth      : spec0_q.br_depth;
  wire [8:0]      spec_gc_osp_c   = spec_br_gc_rd_slot_q ? spec1_q.osp_after_pop : spec0_q.osp_after_pop;
  wire         spec_active_c = (spec_cnt_q != 2'd0);
  wire         spec_full_c   = (spec_cnt_q == 2'd2);
  wire         spec_can_br_c = !spec_full_c && !spec_br_gc_rd_pend_q &&
                               !(spec_active_c && spec_head_c.is_br_if && spec_head_c.pred_tkn) &&
                               !(spec_active_c && spec_head_c.force_mispred);

  // Dynamic 2-Wide UOC Pair-Learn Tracker (100% ISA-agnostic sequential pair capture)
  logic        prev_uoc_v_q;
  logic [9:0]  prev_uoc_idx_q;
  logic        prev_uoc_way_q;
  logic [31:0] prev_uoc_next_pc_q;

  // Condition Flags & Sequencer Step State
  logic [3:0]  nzcv_q;
  logic        saved_cin_q;
  logic [3:0]  step_q;
  logic [7:0]  sh_amt_q;
  logic [1:0]  imm_fn_ov_q;
  logic        uop_issued_q;
  logic [63:0] tos_val_q;
  logic        rat_fill_rd_q;

  // Auxiliary 55nm Hard-SRAM Spill / Control / Call / Vector Pack Tables (NO local GPR RAM!)
  logic        ost_we_c, ost_re_c;
  logic [7:0]  ost_waddr_c, ost_raddr_c;
  logic [63:0] ost_wdata_c, ost_rd_q;

  logic        gcstk_we_c, gcstk_re_c;
  logic [6:0]  gcstk_waddr_c, gcstk_raddr_c;
  logic [35:0] gcstk_wdata_c, gcstk_rd_q;
  logic [7:0]  gcsp_q, frame_gcsp_base_q;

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
  logic [31:0] cs_tgt_pc_q;
  logic [8:0]  unw_tgt_osp_q;
  logic        unw_keep_q;
  logic [31:0] unw_tgt_pc_q;

  // Block-transfer & streamed pipe-capture state
  logic        pp_is_push_q, pp_is_ldmstm_q, pp_did_init_q, pp_did_pc_q;
  logic [4:0]  pp_base_reg_q;
  logic [3:0]  pp_extra_reg_q, pp_k_q, pp_cnt_q;
  logic [8:0]  pp_mask_q, pp_rem_mask_q;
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

  // LEB64 multi-byte accumulator & Generic Guest Scalar FP32 Micro-Op State (`R01 == 0`)
  logic [63:0] leb64_acc_q;
  logic [2:0]  leb64_idx_q;
  logic [31:0] sfp_a_q, sfp_b_q;
  logic        sfp_sent_q, sfp_mode_q;

  // Aux Wishbone Master (read-only CF / br_table / LEB64)
  logic        g_wb_sent_q;
  logic [31:0] g_wb_adr_q;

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
      .USE_ICS55_HARD_SRAM  (1'b1),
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
      .guest_pc_i           ({g_pc_hi_q, cur_pc_q}),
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

  // Generic 2-Way Paired Super-Entry BSRAM Micro-Op Cache (`mcu_bsram_uoc`, R01=0)
  wire        uoc_flush_c = (nano_decode_epoch_o != prev_decode_epoch_q) ||
                            (chim_xcmd_v_i && ((chim_xcmd_op_i == 3'd1) || (chim_xcmd_op_i == 3'd3) ||
                                               (chim_xcmd_op_i == 3'd6) ||
                                               ((chim_xcmd_op_i == 3'd7) && (chim_xcmd_arg_i[1:0] == 2'd1)))) ||
                            fence_i_flush_i;
  logic       uoc_rd_en_c;
  logic [31:0] uoc_rd_pc_c;
  logic       uoc_wr_can_c, uoc_wr_en_c, uoc_wr_sext64_c, uoc_wr_is_v128_c;
  logic [3:0] uoc_wr_len_c;
  logic [31:0] uoc_wr_aux32_c;
  logic       pair_wr_en_c;
  logic       uoc_aux_patch_en_c;
  logic [9:0] uoc_aux_patch_idx_c;
  logic       uoc_aux_patch_way_c;
  logic [31:0] uoc_aux_patch_dat_c;
  logic       uoc_rd_hit_w, uoc_rd_hit_way_w, uoc_rd_is_mem_w, uoc_rd_is_v128_w;
  logic [9:0] uoc_rd_hit_idx_w;
  logic [31:0] uoc_rd_ir_w;
  logic [3:0] uoc_rd_len_w, uoc_rd_msz_w;
  logic [63:0] uoc_rd_aux64_w;
  logic       uoc_rd_p2_valid_w, uoc_rd_p2_msz0_w, uoc_rd_p2_is_mem_w;
  logic [31:0] uoc_rd_p2_ir_w;
  logic [3:0] uoc_rd_p2_len_w;
  logic [63:0] uoc_rd_p2_aux64_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        uoc_scrub_busy_w;
  /* verilator lint_on UNUSEDSIGNAL */

  wire sram_sleep_en_c = !rst_i && !nano_warm_clk_en_o && !host_csr_wr_en_i;
  assign sram_sleep_en_o = sram_sleep_en_c;

  mcu_bsram_uoc #(.ENTRIES(BSRAM_UOC_ENTRIES)) u_bsram_uoc (
      .clk_i            (clk_i),
      .rst_i            (rst_i),
      .flush_i          (uoc_flush_c),
      .sram_sleep_en_i  (sram_sleep_en_c),
      .rd_en_i          (uoc_rd_en_c),
      .rd_pc_i          ({g_pc_hi_q, uoc_rd_pc_c}),
      .wr_en_i          (uoc_wr_en_c),
      .wr_pc_i          ({g_pc_hi_q, cur_pc_q}),
      .wr_ir_i          (cur_ir_q),
      .wr_len_i         (uoc_wr_len_c),
      .wr_aux32_i       (uoc_wr_aux32_c),
      .wr_msz_i         (cf_uoc_fill_q ? cf_uoc_msz_q : cur_nano_msz_q),
      .wr_is_mem_i      (cur_nano_is_mem_q),
      .wr_sext64_i      (uoc_wr_sext64_c),
      .wr_is_vec128_i   (uoc_wr_is_v128_c),
      .pair_wr_en_i     (ASIC_PIPE_OPT ? (pair_wr_en_q && !uoc_flush_c && !fe_pipe_abort_i) : pair_wr_en_c),
      .pair_wr_idx_i    (ASIC_PIPE_OPT ? pair_wr_idx_q    : prev_uoc_idx_q),
      .pair_wr_way_i    (ASIC_PIPE_OPT ? pair_wr_way_q    : prev_uoc_way_q),
      .pair_wr_ir_i     (ASIC_PIPE_OPT ? pair_wr_ir_q     : uoc_rd_ir_w),
      .pair_wr_len_i    (ASIC_PIPE_OPT ? pair_wr_len_q    : uoc_rd_len_w),
      .pair_wr_aux32_i  (ASIC_PIPE_OPT ? pair_wr_aux32_q  : uoc_rd_aux64_w[31:0]),
      .pair_wr_sext64_i (ASIC_PIPE_OPT ? pair_wr_sext64_q : uoc_rd_aux64_w[63]),
      .pair_wr_msz0_i   (ASIC_PIPE_OPT ? pair_wr_msz0_q   : uoc_rd_msz_w[0]),
      .pair_wr_is_mem_i (ASIC_PIPE_OPT ? pair_wr_is_mem_q : uoc_rd_is_mem_w),
      .aux_patch_en_i   (uoc_aux_patch_en_c),
      .aux_patch_idx_i  (uoc_aux_patch_idx_c),
      .aux_patch_way_i  (uoc_aux_patch_way_c),
      .aux_patch_dat_i  (uoc_aux_patch_dat_c),
      .rd_hit_o         (uoc_rd_hit_w),
      .rd_hit_idx_o     (uoc_rd_hit_idx_w),
      .rd_hit_way_o     (uoc_rd_hit_way_w),
      .rd_ir_o          (uoc_rd_ir_w),
      .rd_len_o         (uoc_rd_len_w),
      .rd_aux64_o       (uoc_rd_aux64_w),
      .rd_msz_o         (uoc_rd_msz_w),
      .rd_is_mem_o      (uoc_rd_is_mem_w),
      .rd_is_vec128_o   (uoc_rd_is_v128_w),
      .rd_p2_valid_o    (uoc_rd_p2_valid_w),
      .rd_p2_ir_o       (uoc_rd_p2_ir_w),
      .rd_p2_len_o      (uoc_rd_p2_len_w),
      .rd_p2_aux64_o    (uoc_rd_p2_aux64_w),
      .rd_p2_msz0_o     (uoc_rd_p2_msz0_w),
      .rd_p2_is_mem_o   (uoc_rd_p2_is_mem_w),
      .scrub_busy_o     (uoc_scrub_busy_w)
  );

  // Speculative EX branch target & force-mispredict read from OLDEST unpopped checkpoint
  // Under ASIC_PIPE_OPT=1, g_ex_br_ok_i is 1-cycle registered, so if g_ex_br_ok_i==1 a younger
  // branch already in EX reads the next slot (~spec_head_q) while spec_head_q pops on this posedge!
  wire        spec_eff_head_c    = (ASIC_PIPE_OPT && g_ex_br_ok_i) ? ~spec_head_q : spec_head_q;
  wire spec_ent_t spec_ex_head_c = spec_eff_head_c ? spec1_q : spec0_q;
  assign fe_spec_br_tgt_o        = {g_pc_hi_q, spec_ex_head_c.br_taken_tgt};
  assign fe_spec_force_mispred_o = spec_ex_head_c.force_mispred;

  // =========================================================================
  // 2B. 4-Entry Sliding Descriptor Window + 0-Cycle Slot-0 Marker Elision
  // =========================================================================
  wire        in_hit_c = uoc_pend_q && uoc_rd_hit_w;
  wire [1:0]  in_cnt_c = !in_hit_c ? 2'd0 : (uoc_rd_p2_valid_w ? 2'd2 : 2'd1);
  wire [31:0] in_end_pc_c = uoc_pend_pc_q + {27'd0, ({1'b0, uoc_rd_len_w} + (uoc_rd_p2_valid_w ? {1'b0, uoc_rd_p2_len_w} : 5'd0))};

  gbuf_ent_t in0_c, in1_c;
  always_comb begin : comb_in_ents
    in0_c          = '0;
    in0_c.ir       = uoc_rd_ir_w;
    in0_c.len      = uoc_rd_len_w;
    in0_c.aux32    = uoc_rd_aux64_w[31:0];
    in0_c.sext64   = uoc_rd_aux64_w[63];
    in0_c.msz      = uoc_rd_msz_w;
    in0_c.is_mem   = uoc_rd_is_mem_w;
    in0_c.is_v128  = uoc_rd_is_v128_w;
    in0_c.cold     = uoc_pend_cold_q;

    in1_c          = '0;
    in1_c.ir       = uoc_rd_p2_ir_w;
    in1_c.len      = uoc_rd_p2_len_w;
    in1_c.aux32    = uoc_rd_p2_aux64_w[31:0];
    in1_c.sext64   = uoc_rd_p2_aux64_w[63];
    in1_c.msz      = {3'd0, uoc_rd_p2_msz0_w};
    in1_c.is_mem   = uoc_rd_p2_is_mem_w;
    in1_c.is_v128  = 1'b0;
    in1_c.cold     = 1'b0;
  end

  wire [2:0] mwin_cnt_c = ASIC_PIPE_OPT ? gbuf_cnt_q : (gbuf_cnt_q + {1'b0, in_cnt_c});
  gbuf_ent_t mwin_c [0:2];
  always_comb begin : comb_mwin
    if (ASIC_PIPE_OPT) begin
      mwin_c[0] = gbuf0_q;
      mwin_c[1] = gbuf1_q;
      mwin_c[2] = gbuf2_q;
    end else begin
      mwin_c[0] = (gbuf_cnt_q >= 3'd1) ? gbuf0_q : in0_c;
      mwin_c[1] = (gbuf_cnt_q >= 3'd2) ? gbuf1_q : (gbuf_cnt_q == 3'd1) ? in0_c : in1_c;
      mwin_c[2] = (gbuf_cnt_q >= 3'd3) ? gbuf2_q : (gbuf_cnt_q == 3'd2) ? in0_c : in1_c;
    end
  end
  // Sequential in-order PC reconstruction from g_pc_q + 4-bit lens (0 PC bits in gbuf0..3!)
  wire [4:0]  mwin_len01_c  = {1'b0, mwin_c[0].len} + {1'b0, mwin_c[1].len};
  wire [5:0]  mwin_len012_c = {1'b0, mwin_len01_c}  + {2'b0, mwin_c[2].len};
  wire [31:0] mwin_end_pc_c [0:2];
  assign mwin_end_pc_c[0] = g_pc_q + {28'd0, mwin_c[0].len};
  assign mwin_end_pc_c[1] = g_pc_q + {27'd0, mwin_len01_c};
  assign mwin_end_pc_c[2] = g_pc_q + {26'd0, mwin_len012_c};

  // 0-Cycle Slot-0 Marker Elision (`drop`/`block`/`loop`/`end` at mwin[0] elided in parallel with mwin[1]!)
  wire        m0_c0_c      = (mwin_c[0].ir[6:0] == OP_CUSTOM0);
  wire [2:0]  m0_f3_c      = mwin_c[0].ir[14:12];
  wire [4:0]  m0_sub_c     = mwin_c[0].ir[19:15];
  wire        m0_is_drop_c = m0_c0_c && (m0_f3_c == 3'd0) && (m0_sub_c == 5'd4) && (rat_cnt_q >= 4'd1);
  wire        m0_is_blk_c  = m0_c0_c && (m0_f3_c == 3'd5) && (m0_sub_c == 5'd0) && (gcsp_q < 8'd128);
  wire        m0_is_loop_c = m0_c0_c && (m0_f3_c == 3'd5) && (m0_sub_c == 5'd1) && (gcsp_q < 8'd128);
  wire        m0_is_end_c  = m0_c0_c && (m0_f3_c == 3'd5) && (m0_sub_c == 5'd4) && (gcsp_q > frame_gcsp_base_q);
  wire        m0_is_mrk_c  = m0_is_drop_c || m0_is_blk_c || m0_is_loop_c || m0_is_end_c;
  wire        m0_is_gc_c   = m0_is_blk_c || m0_is_loop_c || m0_is_end_c;
  wire [23:0] m0_coff_c    = g_pc_q[23:0] - chim_code_base_i[23:0];

  wire        m1_c0_c      = (mwin_c[1].ir[6:0] == OP_CUSTOM0);
  wire [2:0]  m1_f3_c      = mwin_c[1].ir[14:12];
  wire [4:0]  m1_sub_c     = mwin_c[1].ir[19:15];
  wire        m1_loc_vec_c = m1_c0_c && (m1_f3_c == 3'd2) && (m1_sub_c < 5'd4) && chim_vloc_mask_i[mwin_c[1].ir[24:20]];
  wire        m1_elide_ok_c= m1_c0_c && (m1_f3_c <= 3'd3) && !m1_loc_vec_c &&
                             !((m1_f3_c == 3'd0) && ((m1_sub_c == 5'd4) || (m1_sub_c == 5'd8)));

  wire        elide0_c     = (fe_st_q == FE_STREAM) && (step_q == 4'd0) && nano_active_valid_o &&
                             !spec_active_c && !g_ex_redir_i && !irq_take_i && !wdt_exp_i &&
                             (mwin_cnt_c >= 3'd2) && m0_is_mrk_c && m1_elide_ok_c;

  // Effective 3-Op Sliding Inspection Window (`op0, op1, op2`) + Effective Stack-RAT / GCSP after Slot-0 Elision!
  wire        op0_v_c      = (mwin_cnt_c >= 3'd1);
  wire        op1_v_c      = elide0_c ? (mwin_cnt_c >= 3'd3) : (mwin_cnt_c >= 3'd2);
  wire        op2_v_c      = !elide0_c && (mwin_cnt_c >= 3'd3);
  gbuf_ent_t  op0_c, op1_c, op2_c;
  assign op0_c             = elide0_c ? mwin_c[1] : mwin_c[0];
  assign op1_c             = elide0_c ? mwin_c[2] : mwin_c[1];
  assign op2_c             = mwin_c[2];
  wire [31:0] op0_pc_c     = elide0_c ? mwin_end_pc_c[0] : g_pc_q;
  wire [31:0] op1_pc_c     = elide0_c ? mwin_end_pc_c[1] : mwin_end_pc_c[0];

  wire [63:0] op0_aux64_c  = {{32{op0_c.sext64}}, op0_c.aux32};
  wire [63:0] op1_aux64_c  = {{32{op1_c.sext64}}, op1_c.aux32};
  wire [63:0] op2_aux64_c  = {{32{op2_c.sext64}}, op2_c.aux32};

  wire [2:0]  eff_tos_ptr_c = (elide0_c && m0_is_drop_c) ? (tos_ptr_q - 3'd1) : tos_ptr_q;
  wire [3:0]  eff_rat_cnt_c = (elide0_c && m0_is_drop_c) ? (rat_cnt_q - 4'd1) : rat_cnt_q;
  wire [8:0]  eff_osp_tot_c = osp_mem_q + {5'd0, eff_rat_cnt_c};
  wire [7:0]  eff_gcsp_c    = (elide0_c && (m0_is_blk_c || m0_is_loop_c)) ? (gcsp_q + 8'd1)
                            : (elide0_c && m0_is_end_c)                   ? (gcsp_q - 8'd1)
                                                                          : gcsp_q;
  wire [4:0]  eff_tos_r_c   = {2'b10, eff_tos_ptr_c};
  wire [4:0]  eff_nos_r_c   = {2'b10, (eff_tos_ptr_c - 3'd1)};
  wire [4:0]  eff_ths_r_c   = {2'b10, (eff_tos_ptr_c - 3'd2)};
  wire [4:0]  eff_push_r_c  = {2'b10, (eff_tos_ptr_c + 3'd1)};

  // =========================================================================
  // 3. Shared LEB128 Decoder, Live Pipelined Stream Signals & Microcode Sequencer
  // =========================================================================
  // Pure local fe_st_q decode + non-draining cold UOC fill (`cold_pipe_live_q`) keeps CORE_NPIPE active!
  assign in_guest_pipe_o = (fe_st_q >= FE_STREAM) || cold_pipe_live_q;

  // Live NZCV (older MEM-stage MUL NZ applied first, then younger 8-FF EX-stage Pipe-0+Pipe-1 flags!)
  logic [3:0] live_nzcv_c;
  always_comb begin : comb_live_nzcv
    live_nzcv_c = nzcv_q;
    if (mem_mul_nz_i[2]) begin
      live_nzcv_c[3:2] = mem_mul_nz_i[1:0];
    end
    for (int b = 0; b < 4; b = b + 1) begin
      if (ex_nzcv_mask_i[b]) live_nzcv_c[b] = ex_nzcv_val_i[b];
    end
  end
  assign fe_live_nzcv_o = live_nzcv_c;

  wire        nzcv_wait_c      = id_wr_nzcv_i || ex_wr_nzcv_i;
  wire        tos_wait_c       = pipe_tos_busy_mask_i[eff_tos_ptr_c];
  wire [31:0] live_tos32_c     = (ex_snoop_v_i       && (ex_snoop_slot_i       == eff_tos_ptr_c)) ? ex_snoop_dat_i
                               : (mem_p1_snoop_v_i   && (mem_p1_snoop_slot_i   == eff_tos_ptr_c)) ? mem_p1_snoop_dat_i
                               : (mem_snoop_v_i      && (mem_snoop_slot_i      == eff_tos_ptr_c)) ? mem_snoop_dat_i
                               : (wb_p1_snoop_v_i    && (wb_p1_snoop_slot_i    == eff_tos_ptr_c)) ? wb_p1_snoop_dat_i
                               : (wb_snoop_v_i       && (wb_snoop_slot_i       == eff_tos_ptr_c)) ? wb_snoop_dat_i
                               : (rf_wb_p1_snoop_v_i && (rf_wb_p1_snoop_slot_i == eff_tos_ptr_c)) ? rf_wb_p1_snoop_dat_i
                               : (rf_wb_snoop_v_i    && (rf_wb_snoop_slot_i    == eff_tos_ptr_c)) ? rf_wb_snoop_dat_i
                                                                                                  : rat_snoop_q[eff_tos_ptr_c];

  // Stream vs Slow descriptor mux into shared u_ucode_seq (ZERO duplicate sequencer!)
  wire        stream_step0_c   = (fe_st_q == FE_STREAM) && (step_q == 4'd0);
  wire [31:0] eff_pc_c         = stream_step0_c ? op0_pc_c : cur_pc_q;
  wire [31:0] s_next_pc_c      = elide0_c ? mwin_end_pc_c[1] : mwin_end_pc_c[0];
  /* verilator lint_off UNUSEDSIGNAL */
  wire [31:0] eff_next_pc_c    = stream_step0_c ? s_next_pc_c : cur_next_pc_q;
  /* verilator lint_on UNUSEDSIGNAL */
  wire [31:0] eff_ir_c         = stream_step0_c ? op0_c.ir : cur_ir_q;
  wire [63:0] eff_const_c      = stream_step0_c ? op0_aux64_c : cur_const_q;
  wire [31:0] eff_greg_w_c     = stream_step0_c ? op0_c.aux32 : greg_word_q;

  wire        c0_valid_c = (cur_ir_q[6:0] == OP_CUSTOM0);
  wire [2:0]  c0_f3_c    = cur_ir_q[14:12];
  wire [4:0]  c0_sub_c   = cur_ir_q[19:15];
  wire        c0_local_is_vec_c = c0_valid_c && (c0_f3_c == 3'd2) && (c0_sub_c < 5'd4) &&
                                  chim_vloc_mask_i[cur_ir_q[24:20]];

  // Stream-mode descriptor fields (from sliding FIFO op0_c when step_q == 0)
  wire        s_c0_v_c       = (op0_c.ir[6:0] == OP_CUSTOM0);
  wire [2:0]  s_f3_c         = op0_c.ir[14:12];
  wire [4:0]  s_sub_c        = op0_c.ir[19:15];
  wire        s_loc_vec_c    = s_c0_v_c && (s_f3_c == 3'd2) && (s_sub_c < 5'd4) &&
                               chim_vloc_mask_i[op0_c.ir[24:20]];
  wire [23:0] s_coff_c       = op0_pc_c[23:0] - chim_code_base_i[23:0];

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

  logic signed [31:0] greg_br_disp_c;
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
      2'd0:    greg_br_disp_c = {{22{d10[9]}}, d10};
      2'd1:    greg_br_disp_c = {{19{d13[12]}}, d13};
      default: greg_br_disp_c = {{6{d26[25]}}, d26};
    endcase
  end
  wire [31:0] greg_br_tgt_c = eff_pc_c + greg_br_disp_c;

  // Return-stack top unpack
  wire [41:0] ret_top_c  = ret_stk_q[call_sp_q - 4'd1];
  wire [8:0]  ret_osp_c  = {1'b0, ret_top_c[39:32]};
  wire        ret_ar_c   = (ret_top_c[41:40] != 2'd0);
  wire [31:0] ret_rpc_c  = chim_code_base_i[31:0] + {8'd0, ret_top_c[23:0]};

  // Pure Microcode Sequencer Instance (ZERO execution units!)
  logic        seq_uop_v_w, seq_p1_v_w, seq_is_last_w, seq_cap_sh_w, seq_cap_grow_w, seq_cap_pc_w, seq_need_push_w;
  logic [31:0] seq_uop_insn_w, seq_p1_insn_w;
  fe_sideband_t seq_uop_sb_w;
  fe_p1_sb_t    seq_p1_sb_w;
  logic [1:0]  seq_step_inc_w;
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
      .tos_r_i        (eff_tos_r_c),
      .nos_r_i        (eff_nos_r_c),
      .ths_r_i        (eff_ths_r_c),
      .push_r_i       (eff_push_r_c),
      .nzcv_i         (live_nzcv_c),
      .saved_cin_i    (saved_cin_q),
      .is_stream_i    (fe_st_q == FE_STREAM),
      .step_i         (step_q),
      .sh_amt_i       (sh_amt_q),
      .imm_fn_ov_i    (imm_fn_ov_q),
      .uop_valid_o    (seq_uop_v_w),
      .uop_insn32_o   (seq_uop_insn_w),
      .uop_sb_o       (seq_uop_sb_w),
      .p1_valid_o     (seq_p1_v_w),
      .p1_insn32_o    (seq_p1_insn_w),
      .p1_sb_o        (seq_p1_sb_w),
      .step_inc_o     (seq_step_inc_w),
      .uop_is_last_o  (seq_is_last_w),
      .uop_cap_sh_o   (seq_cap_sh_w),
      .uop_cap_grow_o (seq_cap_grow_w),
      .uop_cap_pc_o   (seq_cap_pc_w),
      .need_ops_o     (seq_need_ops_w),
      .need_push_o    (seq_need_push_w),
      .stack_delta_o  (seq_stack_delta_w)
  );

  // Fast Stream Eligibility Classification (uses eff_rat_cnt_c / eff_gcsp_c for seamless Slot-0 elision!)
  wire s_is_drop_c      = s_c0_v_c && (s_f3_c == 3'd0) && (s_sub_c == 5'd4);
  wire s_is_block_c     = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd0) && (eff_gcsp_c < 8'd128);
  wire s_is_loop_c      = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd1) && (eff_gcsp_c < 8'd128);
  wire s_is_if_c        = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd2) && (eff_gcsp_c < 8'd128) && (eff_rat_cnt_c != 4'd0);
  wire s_is_if_fill_c   = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd2) && (eff_gcsp_c < 8'd128) && (eff_rat_cnt_c == 4'd0) && (osp_mem_q != 9'd0);
  wire s_is_else_c      = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd3);
  wire s_is_end_fast_c  = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd4) && (eff_gcsp_c > frame_gcsp_base_q);
  wire s_is_ret_fast_c  = s_c0_v_c && (s_f3_c == 3'd5) &&
                          (((s_sub_c == 5'd4) && (eff_gcsp_c <= frame_gcsp_base_q)) || (s_sub_c == 5'd8)) &&
                          (call_sp_q != 4'd0);
  wire s_is_br_c        = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd5);
  wire s_br_cached_c    = (s_is_br_c || s_is_else_c) && op0_c.aux32[31];
  wire [7:0]  s_br_cached_gdrop_c = s_is_else_c ? 8'd1 : (op0_c.aux32[30] ? op0_c.ir[27:20] : (op0_c.ir[27:20] + 8'd1));
  wire s_is_br_if_c     = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd6) && ((eff_rat_cnt_c != 4'd0) || (osp_mem_q == 9'd0));
  wire s_is_br_if_fill_c= s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd6) && (eff_rat_cnt_c == 4'd0) && (osp_mem_q != 9'd0);
  wire s_is_br_tbl_c    = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd7) && ((eff_rat_cnt_c != 4'd0) || (osp_mem_q == 9'd0));
  wire s_is_br_tbl_fill_c= s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd7) && (eff_rat_cnt_c == 4'd0) && (osp_mem_q != 9'd0);
  // 16-Entry Distributed-RAM Structured Jump-Table Target Cache Lookup (1-cyc zero-bubble jump!)
  wire [3:0]  bt_ridx_c    = s_coff_c[3:0] ^ live_tos32_c[3:0];
  wire [53:0] bt_rd_c      = bt_mem[bt_ridx_c];
  wire [7:0]  bt_gdrop_c   = bt_rd_c[31:24];
  // Shared single 32b code-base target adder for Slot-0 `br`/`else`/`br_table`/`if` (replaces 5x 32b adders!)
  wire [15:0] s_if_off16_c = (op0_c.aux32[31:16] != 16'd0) ? op0_c.aux32[31:16] : op0_c.aux32[15:0];
  wire [23:0] s_cb_off24_c = s_is_br_tbl_c ? bt_rd_c[23:0]
                           : s_is_if_c     ? {8'd0, s_if_off16_c}
                                           : op0_c.aux32[23:0];
  wire [31:0] s_cb_tgt_c   = chim_code_base_i[31:0] + {8'd0, s_cb_off24_c};
  wire [31:0] s_br_cached_tgt_c = s_cb_tgt_c;
  wire [31:0] bt_tgt_pc_c       = s_cb_tgt_c;
  wire        bt_hit_ok_c  = s_is_br_tbl_c && !tos_wait_c && (rat_cnt_q != 4'd0) &&
                             (s_coff_c[23:16] == 8'd0) && (live_tos32_c[31:6] == 26'd0) &&
                             bt_v_q[bt_ridx_c] && (bt_rd_c[53:38] == s_coff_c[15:0]) &&
                             (bt_rd_c[37:32] == live_tos32_c[5:0]) &&
                             (gcsp_q >= (frame_gcsp_base_q + bt_gdrop_c));
  // Compact UOC patch location match (same-cycle in0_c bypass OR 1-entry br_loc_*_q!)
  wire        in0_is_br_loc_c = in_hit_c && !uoc_pend_cold_q && (in0_c.ir[6:0] == OP_CUSTOM0) &&
                                (in0_c.ir[14:12] == 3'd5) &&
                                ((in0_c.ir[19:15] == 5'd3) || (in0_c.ir[19:15] == 5'd5)) && !in0_c.aux32[31];
  wire        sbr_loc_now_c   = !ASIC_PIPE_OPT && in0_is_br_loc_c && (op0_pc_c[15:0] == uoc_pend_pc_q[15:0]);
  wire        sbr_loc_hit_c   = sbr_loc_now_c || (br_loc_v_q && (op0_pc_c[15:0] == br_loc_pc_q));
  wire [9:0]  sbr_loc_idx_c   = sbr_loc_now_c ? uoc_rd_hit_idx_w : br_loc_idx_q;
  wire        sbr_loc_way_c   = sbr_loc_now_c ? uoc_rd_hit_way_w : br_loc_way_q;
  wire s_is_call_c      = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd9);
  wire s_is_call_ind_c  = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd10) && ((eff_rat_cnt_c != 4'd0) || (osp_mem_q == 9'd0));
  wire s_is_cind_fill_c = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd10) && (eff_rat_cnt_c == 4'd0) && (osp_mem_q != 9'd0);
  wire s_is_greg_b_c    = s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd2) && (op0_c.ir[21:20] == 2'd1);
  wire s_is_greg_bcc_c  = s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd2) && (op0_c.ir[21:20] == 2'd0);
  wire s_is_greg_bl_c   = (eff_ir_c[6:0] == OP_CUSTOM0) && (eff_ir_c[14:12] == 3'd6) &&
                          (eff_ir_c[19:15] == 5'd2) && (eff_ir_c[21:20] == 2'd2);
  wire s_is_greg_bx_lr_c= s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd2) &&
                          (op0_c.ir[21:20] == 2'd3) && (op0_c.aux32[6:3] == 4'd14);
  wire s_is_ras_bx_c    = s_is_greg_bx_lr_c && bpu_g_ras_valid_i && spec_can_br_c && !ras_force_cap_q && !elide0_c;
  wire [31:0] ras_exp_lr32_c = (bpu_g_ras_top_i - chim_linmem_base_i[31:0]) | 32'd1;
  wire s_is_pp_c        = s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd3);

  wire s_if_push_gc_c   = (live_tos32_c != 32'd0) || (op0_c.aux32[31:16] != 16'd0);
  wire [31:0] s_if_next_pc_c   = (live_tos32_c != 32'd0) ? s_next_pc_c : s_cb_tgt_c;
  wire [31:0] s_if_taken_tgt_c = s_cb_tgt_c;

  wire s_ret_1cyc_c     = !ret_ar_c || (eff_osp_tot_c == (ret_osp_c + 9'd1));

  wire s_is_0uop_fast_c = s_is_drop_c || s_is_block_c || s_is_loop_c || s_is_if_c || s_is_else_c ||
                          s_is_end_fast_c || s_is_ret_fast_c || s_is_br_c || s_is_br_if_c || s_is_br_tbl_c ||
                          s_is_call_c || s_is_call_ind_c || s_is_greg_b_c || s_is_greg_bcc_c || s_is_pp_c;

  wire s_seq_needs_cin_c = seq_uop_sb_w.alu_ext_v &&
                           ((seq_uop_sb_w.alu_ext_op == ALU_EXT_ADD_CARRY) ||
                            (seq_uop_sb_w.alu_ext_op == ALU_EXT_SUB_BORROW));
  wire s_seq_class_ok_c  = s_c0_v_c && !s_is_drop_c && !s_loc_vec_c &&
                           !((s_f3_c == 3'd0) && (s_sub_c == 5'd8)) &&
                           (s_f3_c != 3'd4) && (s_f3_c != 3'd5) && (s_f3_c != 3'd7) &&
                           !((s_f3_c == 3'd6) && (s_sub_c == 5'd2) && (op0_c.ir[21:20] < 2'd2)) &&
                           !((s_f3_c == 3'd6) && (s_sub_c == 5'd3));
  wire s_need_rat_spill_c= s_seq_class_ok_c && seq_uop_v_w && !seq_cap_grow_w &&
                           seq_need_push_w && (eff_rat_cnt_c == 4'd8);
  wire s_need_rat_fill_c = ((s_seq_class_ok_c && seq_uop_v_w && !seq_cap_grow_w &&
                            (eff_rat_cnt_c < {2'b00, seq_need_ops_w}) && (osp_mem_q != 9'd0)) &&
                           !s_need_rat_spill_c) ||
                           s_is_if_fill_c || s_is_br_if_fill_c || s_is_br_tbl_fill_c || s_is_cind_fill_c;
  wire s_rat_ok_c        = !(seq_need_push_w && (eff_rat_cnt_c == 4'd8)) &&
                           !((eff_rat_cnt_c < {2'b00, seq_need_ops_w}) && (osp_mem_q != 9'd0));
  wire s_uop_stream_ok_c = s_seq_class_ok_c && seq_uop_v_w && !seq_cap_grow_w && s_rat_ok_c;

  // Generic RV64I ALU Encoder Helper (R01 == 0, mirrors u_ucode_seq for paired Slot-1 fold/dual-issue!)
  function automatic logic [31:0] fe_enc_alu_r(
      input logic [5:0] aop, input logic [4:0] rd, input logic [4:0] rs1, input logic [4:0] rs2
  );
    case (aop)
      6'd0:  fe_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b000, rd, mosaic_pkg::OP_MUL_DIV);
      6'd1:  fe_enc_alu_r = rv_enc_r(7'b0100000, rs2, rs1, 3'b000, rd, mosaic_pkg::OP_MUL_DIV);
      6'd2:  fe_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b001, rd, mosaic_pkg::OP_MUL_DIV);
      6'd3:  fe_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b010, rd, mosaic_pkg::OP_MUL_DIV);
      6'd4:  fe_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b011, rd, mosaic_pkg::OP_MUL_DIV);
      6'd5:  fe_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b100, rd, mosaic_pkg::OP_MUL_DIV);
      6'd6:  fe_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b101, rd, mosaic_pkg::OP_MUL_DIV);
      6'd7:  fe_enc_alu_r = rv_enc_r(7'b0100000, rs2, rs1, 3'b101, rd, mosaic_pkg::OP_MUL_DIV);
      6'd8:  fe_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b110, rd, mosaic_pkg::OP_MUL_DIV);
      6'd9:  fe_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b111, rd, mosaic_pkg::OP_MUL_DIV);
      6'd10: fe_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b000, rd, mosaic_pkg::OP_32);
      6'd11: fe_enc_alu_r = rv_enc_r(7'b0100000, rs2, rs1, 3'b000, rd, mosaic_pkg::OP_32);
      6'd12: fe_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b001, rd, mosaic_pkg::OP_32);
      6'd13: fe_enc_alu_r = rv_enc_r(7'b0000000, rs2, rs1, 3'b101, rd, mosaic_pkg::OP_32);
      6'd14: fe_enc_alu_r = rv_enc_r(7'b0100000, rs2, rs1, 3'b101, rd, mosaic_pkg::OP_32);
      default: fe_enc_alu_r = rv_enc_i(12'd0, rs2, 3'b000, rd, mosaic_pkg::OP_IMM);
    endcase
  endfunction

  // =========================================================================
  // 3A. 2-Wide & 3-Guest-Op Sliding-Window Stack-Fold / Macro-Fusion Decoder (R01=0)
  //     Inspects [op0_c, op1_c, op2_c] from gbuf_q[0..3]:
  //     F1 (Cmp+BrIf/If), F2 (FlagALU+Bcc), W1 (Push+Consumer, incl. arbitrary 32b W1g),
  //     W2 (Producer+Set/Tee), W3 (Push+Push), W4 (Op+Push), W-SET2 (Op+Set on P1),
  //     W-BR (Op+Cached br/else), T2 / T2-Swap / T2-UncondB,
  //     3A (Push+Push+Consumer -> 1 P0 uop!), 3B-Set (Pair+Set retarget -> 1 P0 uop!),
  //     3C (1-uop Pair + Push/Set on P1!), 3D (2-op Pair + Marker/CachedBr/UncondB!)
  // =========================================================================
  wire        p2_c0_v_c       = (op1_c.ir[6:0] == OP_CUSTOM0);
  wire [2:0]  p2_f3_c         = op1_c.ir[14:12];
  wire [4:0]  p2_sub_c        = op1_c.ir[19:15];
  wire [6:0]  p2_f7_c         = op1_c.ir[31:25];
  wire        p2_loc_vec_c    = p2_c0_v_c && (p2_f3_c == 3'd2) && (p2_sub_c < 5'd4) &&
                                chim_vloc_mask_i[op1_c.ir[24:20]];
  wire [31:0] p2_pc_c         = op1_pc_c;
  wire [31:0] p2_next_pc_c    = elide0_c ? mwin_end_pc_c[2] : mwin_end_pc_c[1];
  wire [31:0] p2_greg_w_c     = op1_c.aux32;
  wire [9:0]  p2_bcc_d10_c    = {p2_greg_w_c[7], p2_greg_w_c[7:0], 1'b0} + 10'd4;
  wire [12:0] p2_b_d13_c      = {p2_greg_w_c[10], p2_greg_w_c[10:0], 1'b0} + 13'd4;
  wire signed [31:0] p2_bcc_disp_c = {{22{p2_bcc_d10_c[9]}}, p2_bcc_d10_c};
  wire signed [31:0] p2_rel_disp_c = (op1_c.ir[21:20] == 2'd1) ? {{19{p2_b_d13_c[12]}}, p2_b_d13_c} : p2_bcc_disp_c;
  wire [31:0] p2_rel_tgt_c    = p2_pc_c + p2_rel_disp_c;
  wire [31:0] p2_bcc_tgt_c    = p2_rel_tgt_c;
  wire [31:0] p2_b_tgt_c      = p2_rel_tgt_c;
  wire [31:0] p2_pcrel_c      = (({p2_pc_c[31:2], 2'b00} + 32'd4) - chim_linmem_base_i[31:0])
                              + {22'd0, p2_greg_w_c[7:0], 2'b00};
  wire        p2_is_br_c      = p2_c0_v_c && (p2_f3_c == 3'd5) && (p2_sub_c == 5'd5);
  wire        p2_is_else_c    = p2_c0_v_c && (p2_f3_c == 3'd5) && (p2_sub_c == 5'd3);
  wire        p2_br_cached_c  = (p2_is_br_c || p2_is_else_c) && op1_c.aux32[31];
  wire [15:0] p2_if_off16_c   = (op1_c.aux32[31:16] != 16'd0) ? op1_c.aux32[31:16] : op1_c.aux32[15:0];
  wire [23:0] p2_cb_off24_c   = p2_br_cached_c ? op1_c.aux32[23:0] : {8'd0, p2_if_off16_c};
  wire [31:0] p2_cb_tgt_c     = chim_code_base_i[31:0] + {8'd0, p2_cb_off24_c};
  wire [31:0] p2_if_tgt_c     = p2_cb_tgt_c;
  wire [31:0] p2_br_tgt_c     = p2_cb_tgt_c;
  wire [7:0]  p2_br_gdrop_c   = p2_is_else_c ? 8'd1 : (op1_c.aux32[30] ? op1_c.ir[27:20] : (op1_c.ir[27:20] + 8'd1));

  // Slot-2 (`op2_c`) Lean Unpack for Unified 3-Guest-Op Peak Issue
  wire        p3_c0_v_c       = (op2_c.ir[6:0] == OP_CUSTOM0);
  wire [2:0]  p3_f3_c         = op2_c.ir[14:12];
  wire [4:0]  p3_sub_c        = op2_c.ir[19:15];
  wire [6:0]  p3_f7_c         = op2_c.ir[31:25];
  wire        p3_loc_vec_c    = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c < 5'd4) &&
                                chim_vloc_mask_i[op2_c.ir[24:20]];
  wire [31:0] p3_next_pc_c    = mwin_end_pc_c[2];

  // Shared Slot-0 / Slot-1 / Slot-2 Push Descriptors (zero duplicate decode LUTs!)
  wire        s0_lget_c       = s_c0_v_c && (s_f3_c == 3'd2) && (s_sub_c[2:0] == 3'd0) && !s_loc_vec_c;
  wire        s0_gget_c       = s_c0_v_c && (s_f3_c == 3'd2) && (s_sub_c[2:0] == 3'd4);
  wire        s0_const_c      = s_c0_v_c && (s_f3_c == 3'd1);
  wire        s0_msz_c        = s_c0_v_c && (s_f3_c == 3'd2) && (s_sub_c[2:0] == 3'd6);
  wire        s0_reg_push_c   = s0_lget_c || s0_gget_c;
  wire        s0_push_any_c   = s0_reg_push_c || s0_const_c || s0_msz_c;
  wire [3:0]  s0_src_bank_c   = s0_lget_c ? frame_bank_c : BANK_WORK;
  wire [4:0]  s0_src_reg_c    = s0_lget_c ? op0_c.ir[24:20] : (5'd1 + {2'd0, op0_c.aux32[2:0]});

  wire        s1_lget_c       = p2_c0_v_c && (p2_f3_c == 3'd2) && (p2_sub_c[2:0] == 3'd0) && !p2_loc_vec_c;
  wire        s1_gget_c       = p2_c0_v_c && (p2_f3_c == 3'd2) && (p2_sub_c[2:0] == 3'd4);
  wire        s1_const_c      = p2_c0_v_c && (p2_f3_c == 3'd1);
  wire        s1_msz_c        = p2_c0_v_c && (p2_f3_c == 3'd2) && (p2_sub_c[2:0] == 3'd6);
  wire        s1_reg_push_c   = s1_lget_c || s1_gget_c;
  wire        s1_push_any_c   = s1_reg_push_c || s1_const_c || s1_msz_c;
  wire [3:0]  s1_src_bank_c   = s1_lget_c ? frame_bank_c : BANK_WORK;
  wire [4:0]  s1_src_reg_c    = s1_lget_c ? op1_c.ir[24:20] : (5'd1 + {2'd0, op1_c.aux32[2:0]});

  wire        s2_lget_c       = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c[2:0] == 3'd0) && !p3_loc_vec_c;
  wire        s2_gget_c       = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c[2:0] == 3'd4);
  wire        s2_const_c      = p3_c0_v_c && (p3_f3_c == 3'd1);
  wire        s2_msz_c        = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c[2:0] == 3'd6);
  wire        s2_push_any_c   = s2_lget_c || s2_gget_c || s2_const_c || s2_msz_c;
  wire        s2_lset_c       = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c[2:0] == 3'd1) && !p3_loc_vec_c;
  wire        s2_gset_c       = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c[2:0] == 3'd5);
  wire        s2_set_any_c    = s2_lset_c || s2_gset_c;

  // Slot-0 & Slot-1 Register-Bank Unpack for F2 & T2
  wire [2:0]  g0_fmt_c        = op0_c.ir[27:25];
  wire        g0_usesub_c     = op0_c.ir[29];
  wire [5:0]  g0_subent_c     = gsubop_tbl_q[op0_c.aux32[9:6]];
  wire        g0_setfl_c      = g0_usesub_c ? g0_subent_c[4] : op0_c.ir[20];
  wire        g0_wrrd_c       = g0_usesub_c ? g0_subent_c[5] : op0_c.ir[28];
  wire [3:0]  g0_fn_c         = g0_usesub_c ? g0_subent_c[3:0]
                              : ((g0_fmt_c == 3'd6) ? (op0_c.aux32[7] ? 4'd2 : 4'd1)
                              : ((g0_fmt_c == 3'd7) && op0_c.ir[30]) ? 4'd0
                              : op0_c.ir[24:21]);

  wire [2:0]  g1_fmt_c        = op1_c.ir[27:25];
  wire        g1_usesub_c     = op1_c.ir[29];
  wire [5:0]  g1_subent_c     = gsubop_tbl_q[p2_greg_w_c[9:6]];
  wire        g1_setfl_c      = g1_usesub_c ? g1_subent_c[4] : op1_c.ir[20];
  wire        g1_wrrd_c       = g1_usesub_c ? g1_subent_c[5] : op1_c.ir[28];
  wire [3:0]  g1_fn_c         = g1_usesub_c ? g1_subent_c[3:0]
                              : ((g1_fmt_c == 3'd6) ? (p2_greg_w_c[7] ? 4'd2 : 4'd1)
                              : ((g1_fmt_c == 3'd7) && op1_c.ir[30]) ? 4'd0
                              : op1_c.ir[24:21]);

  logic        iss_valid_c;
  logic [1:0]  iss_cnt_c;       // 2'd2 or 2'd3 guest ops consumed from [op0, op1, op2]
  logic [31:0] iss_p0_insn_c;
  fe_sideband_t iss_p0_sb_c;
  logic        iss_p1_valid_c;
  logic [31:0] iss_p1_insn_c;
  fe_p1_sb_t   iss_p1_sb_c;
  logic signed [2:0] iss_stack_delta_c;
  logic [31:0] iss_next_pc_c;
  logic        iss_is_redir_c;
  logic        iss_is_spec_br_c;
  logic        iss_is_f1_br_if_c;
  logic        iss_is_f1_if_c;
  logic        iss_spec_pred_tkn_c;
  logic [3:0]  iss_f1_pop_c;
  logic [7:0]  iss_gc_drop_c;   // >0 for cached br/else (gdrop)

  always_comb begin : comb_pair_dec
    logic [3:0]  s1_p1_r1_bank_v;
    logic [4:0]  s1_p1_r1_reg_v;
    logic        s1_p1_imm_ov_v, s1_p1_imm_sext_v, s1_p1_zext32_v;
    logic [31:0] s1_p1_imm_val_v;
    logic        f1_en_v, f2_en_v;
    logic [3:0]  f1_nops_v;
    logic        f1_pred_tkn_v, f2_pred_tkn_v;
    logic [3:0]  cmp_code_v;
    logic [2:0]  cmp_f3_v;
    logic        cmp_swap_v;
    logic        use_3a_alu_v, use_3a_cmp_v;
    logic [5:0]  alu_r_op_v;
    logic [4:0]  alu_r_rd_v, alu_r_rs1_v, alu_r_rs2_v;
    logic [31:0] alu_r_insn_v;
    logic        pair_prod_tos_v;
    logic        s0_prod_set_v, s0_prod_tee_v, s0_w4_ok_v, w4_raw_v;
    logic        s0_set2_ok_v, s1_set_v, wset2_waw_v;
    logic [2:0]  w4_p1_slot_v;
    logic        w4_rat_ok_v;
    logic [32:0] w1f_caddr33_v;
    logic        w1f_const_ok_v, w1g_const_ok_v;
    logic [4:0]  g0_rd_v, g1_rd_v, g1_ra_v, g1_rb_v, g1_dst_v;
    logic [3:0]  g1_dst_bank_v;
    logic        g1_uimm_v;
    logic [31:0] g1_imm32_v;
    logic        p0_wr_g_v, p1_rd_ra_v, p1_rd_rb_v, t2_p0_ok_v, t2_p1_ok_v, t2_haz_v;
    logic        t2_s0_p1_ok_v, t2_p2_mem_ok_v, t2_swap_haz_v, t2_uncond_b_ok_v;
    logic [1:0]  m1_sz2_v;
    logic [2:0]  m1_f3_v;
    logic [31:0] m1_imm32_v;
    logic [4:0]  m1_rd_v, m1_ra_v, m1_breg_v;
    logic [3:0]  m1_bbank_v;
    logic        m1_uses_ra_v;
    logic        w0uop_base_ok_v;
    logic signed [4:0] rat_after_s0_v, rat_after_pair_v;
    logic [31:0] t2_p1_insn_v;
    fe_p1_sb_t   t2_p1_sb_v;
    logic [2:0]  pair_imm_sel_v; // 0=seq_uop_sb_w, 1=op0_aux64, 2=op1_aux32, 3=w1f_caddr33, 4=m1_imm32, 5={op0,op1}, 6=op1_aux64
    logic [2:0]  p1_sel_v;       // 0=none, 1=seq_p1, 2=seq_p0(W2-tee/T2-Swap), 3=T2, 4=s1_push, 5=s2_push, 6=s1_set, 7=s2_set
    logic [2:0]  p1_slot_v;
    logic [4:0]  p3_set_reg_v, p3_p1_r1_reg_v;
    logic [3:0]  p3_set_bank_v, p3_p1_r1_bank_v;
    logic        p3_push_raw_v, p3_set_waw_v;

    iss_valid_c         = 1'b0;
    iss_cnt_c           = 2'd2;
    iss_p0_insn_c       = seq_uop_insn_w;
    iss_p0_sb_c         = seq_uop_sb_w;
    pair_imm_sel_v      = 3'd0;
    p1_sel_v            = 3'd0;
    p1_slot_v           = 3'd0;
    iss_p1_valid_c      = 1'b0;
    iss_p1_insn_c       = 32'h0000_0013;
    iss_p1_sb_c         = '0;
    iss_p1_sb_c.r1_bank = BANK_WORK;
    iss_p1_sb_c.r2_bank = BANK_WORK;
    iss_p1_sb_c.rd_bank = BANK_WORK;
    iss_stack_delta_c   = 3'sd0;
    iss_next_pc_c       = p2_next_pc_c;
    iss_is_redir_c      = 1'b0;
    pair_prod_tos_v     = 1'b0;
    iss_is_spec_br_c    = 1'b0;
    iss_is_f1_br_if_c   = 1'b0;
    iss_is_f1_if_c      = 1'b0;
    iss_spec_pred_tkn_c = 1'b0;
    iss_f1_pop_c        = 4'd0;
    iss_gc_drop_c       = 8'd0;

    s1_p1_r1_bank_v = s1_lget_c ? frame_bank_c : BANK_WORK;
    s1_p1_r1_reg_v  = s1_lget_c ? op1_c.ir[24:20]
                    : s1_gget_c ? (5'd1 + {2'd0, op1_c.aux32[2:0]}) : REG_ZERO;
    s1_p1_imm_ov_v  = s1_const_c || s1_msz_c;
    s1_p1_imm_sext_v= s1_const_c && op1_c.sext64;
    s1_p1_imm_val_v = s1_msz_c ? {16'd0, chim_linmem_lim_i[31:16]} : op1_c.aux32;
    s1_p1_zext32_v  = s1_const_c && !op1_c.ir[25];

    // Defaults for local temporaries
    f1_nops_v    = (op0_c.ir[28:25] == 4'd0) ? 4'd1 : 4'd2;
    f1_en_v      = spec_can_br_c && !elide0_c && s_c0_v_c && (s_f3_c == 3'd0) && (s_sub_c == 5'd2) &&
                   p2_c0_v_c && (p2_f3_c == 3'd5) &&
                   ((p2_sub_c == 5'd6) || ((p2_sub_c == 5'd2) && (eff_gcsp_c < 8'd128))) &&
                   (eff_rat_cnt_c >= f1_nops_v);
    f1_pred_tkn_v= bpu_pred_i.btb_hit ? bpu_pred_i.taken : 1'b0;

    f2_en_v      = spec_can_br_c && !elide0_c && s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd0) &&
                   g0_setfl_c && seq_uop_v_w && seq_is_last_w && !seq_cap_pc_w && !seq_cap_sh_w &&
                   (g0_fn_c != 4'd9) && (g0_fn_c != 4'd13) && (g0_fn_c != 4'd14) &&
                   p2_c0_v_c && (p2_f3_c == 3'd6) && (p2_sub_c == 5'd2) && (op1_c.ir[21:20] == 2'd0);
    f2_pred_tkn_v= bpu_pred_i.btb_hit ? bpu_pred_i.taken : p2_bcc_disp_c[31];

    // 3A-ALU & 3A-CMP qualification (shares SINGLE fe_enc_alu_r, SINGLE cmp_f3_v & SINGLE imm_val mux!)
    use_3a_alu_v = op2_v_c && s0_reg_push_c && (s1_reg_push_c || s1_const_c) && p3_c0_v_c && !p3_loc_vec_c &&
                   (p3_f3_c == 3'd0) && (p3_sub_c == 5'd0) && (eff_rat_cnt_c <= 4'd7);
    use_3a_cmp_v = op2_v_c && s0_reg_push_c && (s1_reg_push_c || s1_const_c) && p3_c0_v_c && !p3_loc_vec_c &&
                   (p3_f3_c == 3'd0) && (p3_sub_c == 5'd2) && (p3_f7_c[3:0] != 4'd0) && (eff_rat_cnt_c <= 4'd7);

    alu_r_op_v   = use_3a_alu_v ? p3_f7_c[5:0] : p2_f7_c[5:0];
    alu_r_rd_v   = use_3a_alu_v ? eff_push_r_c : eff_tos_r_c;
    alu_r_rs1_v  = use_3a_alu_v ? s0_src_reg_c : eff_tos_r_c;
    alu_r_rs2_v  = use_3a_alu_v ? (s1_const_c ? REG_ZERO : s1_src_reg_c)
                                : (s0_const_c ? REG_ZERO : s0_src_reg_c);
    alu_r_insn_v = fe_enc_alu_r(alu_r_op_v, alu_r_rd_v, alu_r_rs1_v, alu_r_rs2_v);

    cmp_code_v   = use_3a_cmp_v ? p3_f7_c[3:0] : p2_f7_c[3:0];
    cmp_f3_v     = 3'b000;
    cmp_swap_v   = 1'b0;
    case (cmp_code_v)
      4'd1:    begin cmp_f3_v = 3'b000; cmp_swap_v = 1'b0; end
      4'd2:    begin cmp_f3_v = 3'b001; cmp_swap_v = 1'b0; end
      4'd3:    begin cmp_f3_v = 3'b100; cmp_swap_v = 1'b0; end
      4'd4:    begin cmp_f3_v = 3'b110; cmp_swap_v = 1'b0; end
      4'd5:    begin cmp_f3_v = 3'b100; cmp_swap_v = 1'b1; end
      4'd6:    begin cmp_f3_v = 3'b110; cmp_swap_v = 1'b1; end
      4'd7:    begin cmp_f3_v = 3'b101; cmp_swap_v = 1'b1; end
      4'd8:    begin cmp_f3_v = 3'b111; cmp_swap_v = 1'b1; end
      4'd9:    begin cmp_f3_v = 3'b101; cmp_swap_v = 1'b0; end
      default: begin cmp_f3_v = 3'b111; cmp_swap_v = 1'b0; end
    endcase

    s0_prod_set_v = s_c0_v_c && !s_loc_vec_c && seq_uop_v_w && seq_is_last_w && !seq_p1_v_w &&
                    (eff_rat_cnt_c >= {2'b00, seq_need_ops_w}) && (
                      ((s_f3_c == 3'd0) && (s_sub_c != 5'd3) && (s_sub_c != 5'd4) && (s_sub_c != 5'd8)) ||
                      ((s_f3_c == 3'd3) && !op0_c.ir[15]) ||
                      s0_msz_c
                    );
    s0_prod_tee_v = s_c0_v_c && !s_loc_vec_c && seq_uop_v_w && seq_is_last_w && !seq_p1_v_w && s_rat_ok_c && (
                      ((s_f3_c == 3'd0) && ((s_sub_c == 5'd0) || (s_sub_c == 5'd5) || (s_sub_c == 5'd6) || (s_sub_c == 5'd7))) ||
                      s0_push_any_c
                    );
    s0_w4_ok_v    = s_c0_v_c && !s_loc_vec_c && seq_uop_v_w && seq_is_last_w && !seq_p1_v_w && (
                      ((s_f3_c == 3'd0) && ((s_sub_c == 5'd0) || ((s_sub_c == 5'd1) && !op0_c.ir[27]) ||
                                            (s_sub_c == 5'd2) || (s_sub_c == 5'd5) || (s_sub_c == 5'd6) || (s_sub_c == 5'd7))) ||
                      ((s_f3_c == 3'd2) && ((s_sub_c[2:0] == 3'd1) || (s_sub_c[2:0] == 3'd2) || (s_sub_c[2:0] == 3'd5))) ||
                      (s_f3_c == 3'd3)
                    );
    w4_raw_v      = ((s_f3_c == 3'd2) && ((s_sub_c[2:0] == 3'd1) || (s_sub_c[2:0] == 3'd2)) && s1_lget_c &&
                     (op0_c.ir[24:20] == op1_c.ir[24:20])) ||
                    ((s_f3_c == 3'd2) && (s_sub_c[2:0] == 3'd5) && s1_gget_c &&
                     (op0_c.aux32[2:0] == op1_c.aux32[2:0]));
    w4_p1_slot_v  = eff_tos_ptr_c + seq_stack_delta_w[2:0] + 3'd1;
    w4_rat_ok_v   = (eff_rat_cnt_c >= {2'b00, seq_need_ops_w}) &&
                    ((seq_stack_delta_w != 3'sd0) || (eff_rat_cnt_c <= 4'd7));
    s0_set2_ok_v  = s_c0_v_c && !s_loc_vec_c && seq_uop_v_w && seq_is_last_w && !seq_p1_v_w &&
                    (eff_rat_cnt_c >= {2'b00, seq_need_ops_w}) && (
                      ((s_f3_c == 3'd2) && ((s_sub_c[2:0] == 3'd1) || (s_sub_c[2:0] == 3'd5))) ||
                      ((s_f3_c == 3'd3) && op0_c.ir[15])
                    );
    s1_set_v      = p2_c0_v_c && !p2_loc_vec_c && (p2_f3_c == 3'd2) && ((p2_sub_c[2:0] == 3'd1) || (p2_sub_c[2:0] == 3'd5));
    wset2_waw_v   = (s_f3_c == 3'd2) && (s_sub_c[2:0] == p2_sub_c[2:0]) &&
                    ((s_sub_c[2:0] == 3'd1) ? (op0_c.ir[24:20] == op1_c.ir[24:20]) : (op0_c.aux32[2:0] == op1_c.aux32[2:0]));
    w1f_caddr33_v = {1'b0, op0_c.aux32} + {1'b0, op1_c.aux32};
    w1f_const_ok_v= s0_const_c && !op0_c.ir[25] && !op0_c.ir[26] && !w1f_caddr33_v[32];
    w1g_const_ok_v= s0_const_c &&
                    (((op0_c.aux32 == 32'd0) && !op0_c.sext64) ||
                     (!op0_c.ir[25] && !op0_c.ir[26] && (op1_c.ir[18:17] != 2'b11)));
    rat_after_s0_v= $signed({1'b0, eff_rat_cnt_c}) + $signed({{2{seq_stack_delta_w[2]}}, seq_stack_delta_w});
    w0uop_base_ok_v = !spec_active_c && (s_f3_c != 3'd6) && s_uop_stream_ok_c && seq_is_last_w &&
                      !seq_cap_pc_w && !seq_cap_sh_w && !seq_p1_v_w && p2_c0_v_c && !p2_loc_vec_c;

    // Register-bank Slot-0 dest + Slot-1 unpack for T2 dual-issue
    g0_rd_v = 5'd0;
    if (s_sub_c == 5'd0) begin
      unique case (g0_fmt_c)
        3'd0, 3'd1, 3'd2, 3'd4: g0_rd_v = {2'd0, op0_c.aux32[2:0]};
        3'd3, 3'd7:             g0_rd_v = {2'd0, op0_c.aux32[10:8]};
        3'd5:                   g0_rd_v = {1'b0, op0_c.aux32[7], op0_c.aux32[2:0]};
        default:                g0_rd_v = 5'd13;
      endcase
    end else if (s_sub_c == 5'd1) begin
      g0_rd_v = (op0_c.ir[26:24] >= 3'd2) ? {2'd0, op0_c.aux32[10:8]} : {2'd0, op0_c.aux32[2:0]};
    end else begin
      g0_rd_v = {2'd0, op0_c.aux32[2:0]};
    end

    g1_rd_v = 5'd0; g1_ra_v = 5'd0; g1_rb_v = 5'd0; g1_uimm_v = 1'b0; g1_imm32_v = 32'd0;
    if (p2_sub_c == 5'd0) begin
      unique case (g1_fmt_c)
        3'd0: begin g1_rd_v = {2'd0, p2_greg_w_c[2:0]};  g1_ra_v = {2'd0, p2_greg_w_c[5:3]};  g1_uimm_v = 1'b1; g1_imm32_v = {27'd0, p2_greg_w_c[10:6]}; end
        3'd1: begin g1_rd_v = {2'd0, p2_greg_w_c[2:0]};  g1_ra_v = {2'd0, p2_greg_w_c[5:3]};  g1_rb_v   = {2'd0, p2_greg_w_c[8:6]}; end
        3'd2: begin g1_rd_v = {2'd0, p2_greg_w_c[2:0]};  g1_ra_v = {2'd0, p2_greg_w_c[5:3]};  g1_uimm_v = 1'b1; g1_imm32_v = {29'd0, p2_greg_w_c[8:6]}; end
        3'd3: begin g1_rd_v = {2'd0, p2_greg_w_c[10:8]}; g1_ra_v = {2'd0, p2_greg_w_c[10:8]}; g1_uimm_v = 1'b1; g1_imm32_v = {24'd0, p2_greg_w_c[7:0]}; end
        3'd4: begin g1_rd_v = {2'd0, p2_greg_w_c[2:0]};  g1_ra_v = {2'd0, p2_greg_w_c[2:0]};  g1_rb_v   = {2'd0, p2_greg_w_c[5:3]}; end
        3'd5: begin g1_rd_v = {1'b0, p2_greg_w_c[7], p2_greg_w_c[2:0]}; g1_ra_v = {1'b0, p2_greg_w_c[7], p2_greg_w_c[2:0]}; g1_rb_v = {1'b0, p2_greg_w_c[6:3]}; end
        3'd6: begin g1_rd_v = 5'd13; g1_ra_v = 5'd13; g1_uimm_v = 1'b1; g1_imm32_v = {23'd0, p2_greg_w_c[6:0], 2'b00}; end
        default: begin
          g1_rd_v   = {2'd0, p2_greg_w_c[10:8]};
          g1_uimm_v = 1'b1;
          if (op1_c.ir[30]) begin g1_ra_v = 5'd0;  g1_imm32_v = p2_pcrel_c; end
          else              begin g1_ra_v = 5'd13; g1_imm32_v = {22'd0, p2_greg_w_c[7:0], 2'b00}; end
        end
      endcase
    end else begin
      g1_rd_v = {2'd0, p2_greg_w_c[2:0]};
      g1_ra_v = {2'd0, p2_greg_w_c[5:3]};
    end
    g1_dst_v      = (p2_sub_c == 5'd4) ? g1_rd_v : (g1_wrrd_c ? g1_rd_v : REG_ZERO);
    g1_dst_bank_v = (p2_sub_c == 5'd4) ? BANK_GREG : (g1_wrrd_c ? BANK_GREG : BANK_WORK);

    p0_wr_g_v  = ((s_sub_c == 5'd0) && g0_wrrd_c) || ((s_sub_c == 5'd1) && !op0_c.ir[20]) || (s_sub_c == 5'd4);
    p1_rd_ra_v = (p2_sub_c == 5'd4) || ((g1_fn_c != 4'd0) && (g1_fn_c != 4'd10) && (g1_fn_c != 4'd11));
    p1_rd_rb_v = (p2_sub_c == 5'd0) && ((g1_fn_c == 4'd10) || (g1_fn_c == 4'd11) || !g1_uimm_v);
    t2_p0_ok_v = s_c0_v_c && (s_f3_c == 3'd6) && seq_uop_v_w && seq_is_last_w && !seq_cap_pc_w &&
                 !seq_cap_sh_w && !seq_p1_v_w && !(s_seq_needs_cin_c && nzcv_wait_c) &&
                 ((s_sub_c == 5'd0) || (s_sub_c == 5'd1) || ((s_sub_c == 5'd4) && !op0_c.ir[20]));
    t2_p1_ok_v = p2_c0_v_c && (p2_f3_c == 3'd6) && (
                   ((p2_sub_c == 5'd0) && !(g1_wrrd_c && (g1_rd_v == 5'd15)) && (
                      (g1_fn_c == 4'd0) || (g1_fn_c == 4'd1) || (g1_fn_c == 4'd2) ||
                      (g1_fn_c == 4'd3) || (g1_fn_c == 4'd4) || (g1_fn_c == 4'd5) ||
                      (g1_fn_c == 4'd10) || (g1_fn_c == 4'd11) || (g1_fn_c == 4'd12) ||
                      (((g1_fn_c == 4'd6) || (g1_fn_c == 4'd7) || (g1_fn_c == 4'd8)) && g1_uimm_v && (g1_imm32_v[7:0] <= 8'd31))
                   )) ||
                   ((p2_sub_c == 5'd4) && !op1_c.ir[20])
                 );
    t2_haz_v   = (p0_wr_g_v && ((p1_rd_ra_v && (g1_ra_v == g0_rd_v)) ||
                                (p1_rd_rb_v && (g1_rb_v == g0_rd_v)) ||
                                (((p2_sub_c == 5'd4) || g1_wrrd_c) && (g1_rd_v == g0_rd_v)))) ||
                 ((s_sub_c == 5'd0) && (g0_fn_c == 4'd9) && g0_setfl_c && (p2_sub_c == 5'd0) && g1_setfl_c);

    // T2-Swap (Slot-0 ALU/ImmShift/Extend on P1 + Slot-1 immediate/SP/PC-rel LDR/STR on P0!) & T2-UncondB
    t2_s0_p1_ok_v = s_c0_v_c && (s_f3_c == 3'd6) && seq_uop_v_w && seq_is_last_w && !seq_cap_pc_w &&
                    !seq_cap_sh_w && !seq_p1_v_w && !seq_uop_sb_w.alu_ext_v && (
                      ((s_sub_c == 5'd0) && !(g0_wrrd_c && (g0_rd_v == 5'd15)) &&
                       (g0_fn_c != 4'd9) && (g0_fn_c != 4'd13) && (g0_fn_c != 4'd14) && (g0_fn_c != 4'd15) &&
                       ((seq_uop_sb_w.wr_nzcv == 3'd0) || (seq_uop_sb_w.wr_nzcv == 3'd3) ||
                        (seq_uop_sb_w.wr_nzcv == 3'd7) || ((seq_uop_sb_w.wr_nzcv == 3'd5) && (g0_fmt_c == 3'd0)))) ||
                      ((s_sub_c == 5'd4) && !op0_c.ir[20])
                    );
    m1_sz2_v      = op1_c.ir[23:22];
    m1_f3_v       = op1_c.ir[20] ? {1'b0, m1_sz2_v} : {!op1_c.ir[21], m1_sz2_v};
    unique case (op1_c.ir[26:24])
      3'd0:    m1_imm32_v = {27'd0, p2_greg_w_c[10:6]} << m1_sz2_v;
      3'd2:    m1_imm32_v = {22'd0, p2_greg_w_c[7:0], 2'b00};
      3'd3:    m1_imm32_v = p2_pcrel_c;
      default: m1_imm32_v = 32'd0;
    endcase
    m1_rd_v       = (op1_c.ir[26:24] >= 3'd2) ? {2'd0, p2_greg_w_c[10:8]} : {2'd0, p2_greg_w_c[2:0]};
    m1_ra_v       = (op1_c.ir[26:24] == 3'd2) ? 5'd13 : {2'd0, p2_greg_w_c[5:3]};
    m1_uses_ra_v  = (op1_c.ir[26:24] != 3'd3);
    m1_bbank_v    = (op1_c.ir[26:24] == 3'd3) ? BANK_WORK : BANK_GREG;
    m1_breg_v     = (op1_c.ir[26:24] == 3'd3) ? REG_ZERO  : m1_ra_v;
    t2_p2_mem_ok_v= p2_c0_v_c && (p2_f3_c == 3'd6) && (p2_sub_c == 5'd1) && (op1_c.ir[26:24] != 3'd1);
    t2_swap_haz_v = p0_wr_g_v && ((m1_uses_ra_v && (m1_ra_v == g0_rd_v)) || (m1_rd_v == g0_rd_v));
    t2_uncond_b_ok_v = s_c0_v_c && (s_f3_c == 3'd6) && seq_uop_v_w && seq_is_last_w && !seq_cap_pc_w &&
                       !seq_cap_sh_w && !s_is_greg_bl_c && !(s_seq_needs_cin_c && nzcv_wait_c) &&
                       p2_c0_v_c && (p2_f3_c == 3'd6) && (p2_sub_c == 5'd2) && (op1_c.ir[21:20] == 2'd1);

    t2_p1_insn_v = 32'h0000_0013;
    t2_p1_sb_v   = '0;
    t2_p1_sb_v.r1_bank      = BANK_GREG;
    t2_p1_sb_v.r2_bank      = BANK_GREG;
    t2_p1_sb_v.rd_bank      = g1_dst_bank_v;
    t2_p1_sb_v.zext32       = 1'b1;
    t2_p1_sb_v.guest_commit = 1'b1;
    if (p2_sub_c == 5'd4) begin
      unique case (p2_greg_w_c[7:6])
        2'b00: t2_p1_insn_v = rv_enc_i(12'h605, g1_ra_v, 3'b001, g1_rd_v, mosaic_pkg::OP_IMM);
        2'b01: t2_p1_insn_v = rv_enc_i(12'h604, g1_ra_v, 3'b001, g1_rd_v, mosaic_pkg::OP_IMM);
        2'b10: t2_p1_insn_v = rv_enc_r(7'b0000100, REG_ZERO, g1_ra_v, 3'b100, g1_rd_v, mosaic_pkg::OP_32);
        2'b11: t2_p1_insn_v = rv_enc_i(12'h0FF, g1_ra_v, 3'b111, g1_rd_v, mosaic_pkg::OP_IMM);
      endcase
    end else begin
      unique case (g1_fn_c)
        4'd0: begin
          t2_p1_sb_v.r1_bank      = g1_uimm_v ? BANK_WORK : BANK_GREG;
          t2_p1_sb_v.imm_override = g1_uimm_v;
          t2_p1_sb_v.imm_val      = g1_imm32_v;
          t2_p1_sb_v.wr_nzcv      = g1_setfl_c ? 3'd3 : 3'd0;
          t2_p1_insn_v            = rv_enc_i(12'd0, g1_uimm_v ? REG_ZERO : g1_rb_v, 3'b000, g1_dst_v, mosaic_pkg::OP_IMM);
        end
        4'd1: begin
          t2_p1_sb_v.imm_override = g1_uimm_v;
          t2_p1_sb_v.imm_val      = g1_imm32_v;
          t2_p1_sb_v.wr_nzcv      = g1_setfl_c ? 3'd7 : 3'd0;
          t2_p1_insn_v            = g1_uimm_v
                                  ? rv_enc_i(12'd0, g1_ra_v, 3'b000, g1_dst_v, mosaic_pkg::OP_IMM)
                                  : rv_enc_r(7'b0000000, g1_rb_v, g1_ra_v, 3'b000, g1_dst_v, mosaic_pkg::OP_MUL_DIV);
        end
        4'd2: begin
          t2_p1_sb_v.imm_override = g1_uimm_v;
          t2_p1_sb_v.imm_val      = g1_imm32_v;
          t2_p1_sb_v.wr_nzcv      = g1_setfl_c ? 3'd7 : 3'd0;
          t2_p1_insn_v            = rv_enc_r(7'b0100000, g1_rb_v, g1_ra_v, 3'b000, g1_dst_v, mosaic_pkg::OP_MUL_DIV);
        end
        4'd11: begin
          t2_p1_sb_v.r1_bank      = BANK_WORK;
          t2_p1_sb_v.wr_nzcv      = g1_setfl_c ? 3'd7 : 3'd0;
          t2_p1_insn_v            = rv_enc_r(7'b0100000, g1_rb_v, REG_ZERO, 3'b000, g1_dst_v, mosaic_pkg::OP_MUL_DIV);
        end
        4'd3: begin t2_p1_sb_v.wr_nzcv = g1_setfl_c ? 3'd3 : 3'd0; t2_p1_insn_v = rv_enc_r(7'b0000000, g1_rb_v, g1_ra_v, 3'b111, g1_dst_v, mosaic_pkg::OP_MUL_DIV); end
        4'd4: begin t2_p1_sb_v.wr_nzcv = g1_setfl_c ? 3'd3 : 3'd0; t2_p1_insn_v = rv_enc_r(7'b0000000, g1_rb_v, g1_ra_v, 3'b110, g1_dst_v, mosaic_pkg::OP_MUL_DIV); end
        4'd5: begin t2_p1_sb_v.wr_nzcv = g1_setfl_c ? 3'd3 : 3'd0; t2_p1_insn_v = rv_enc_r(7'b0000000, g1_rb_v, g1_ra_v, 3'b100, g1_dst_v, mosaic_pkg::OP_MUL_DIV); end
        4'd10: begin
          t2_p1_sb_v.r1_bank = BANK_WORK;
          t2_p1_sb_v.wr_nzcv = g1_setfl_c ? 3'd3 : 3'd0;
          t2_p1_insn_v       = rv_enc_r(7'b0100000, g1_rb_v, REG_ZERO, 3'b100, g1_dst_v, mosaic_pkg::OP_MUL_DIV);
        end
        4'd12: begin t2_p1_sb_v.wr_nzcv = g1_setfl_c ? 3'd3 : 3'd0; t2_p1_insn_v = rv_enc_r(7'b0100000, g1_rb_v, g1_ra_v, 3'b111, g1_dst_v, mosaic_pkg::OP_MUL_DIV); end
        default: begin // Immediate shift by 0..31 (LSLS/LSRS/ASRS #imm5 on Pipe-1!)
          if (g1_imm32_v[4:0] == 5'd0) begin
            t2_p1_sb_v.wr_nzcv = g1_setfl_c ? 3'd3 : 3'd0;
            t2_p1_insn_v       = rv_enc_i(12'd0, g1_ra_v, 3'b000, g1_dst_v, mosaic_pkg::OP_IMM);
          end else begin
            t2_p1_sb_v.wr_nzcv = g1_setfl_c ? 3'd5 : 3'd0;
            t2_p1_insn_v       = (g1_fn_c == 4'd6)
                               ? rv_enc_i({7'b0000000, g1_imm32_v[4:0]}, g1_ra_v, 3'b001, g1_dst_v, mosaic_pkg::OP_IMM_32)
                               : (g1_fn_c == 4'd7)
                               ? rv_enc_i({7'b0000000, g1_imm32_v[4:0]}, g1_ra_v, 3'b101, g1_dst_v, mosaic_pkg::OP_IMM_32)
                               : rv_enc_i({7'b0100000, g1_imm32_v[4:0]}, g1_ra_v, 3'b101, g1_dst_v, mosaic_pkg::OP_IMM_32);
          end
        end
      endcase
    end

    p3_set_reg_v     = s2_lset_c ? op2_c.ir[24:20] : (5'd1 + {2'd0, op2_c.aux32[2:0]});
    p3_set_bank_v    = s2_lset_c ? frame_bank_c : BANK_WORK;
    p3_p1_r1_bank_v  = s2_lget_c ? frame_bank_c : BANK_WORK;
    p3_p1_r1_reg_v   = s2_lget_c ? op2_c.ir[24:20]
                     : s2_gget_c ? (5'd1 + {2'd0, op2_c.aux32[2:0]}) : REG_ZERO;
    p3_push_raw_v    = 1'b0;
    p3_set_waw_v     = 1'b0;
    rat_after_pair_v = 5'sd0;

    if ((fe_st_q == FE_STREAM) && (step_q == 4'd0) && nano_active_valid_o && op1_v_c) begin
      // ---- F1: Stack Compare + Conditional Branch (1-Cycle EX-Resolved Macro Fusion!) ----
      if (f1_en_v) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = '0;
        iss_p0_sb_c.r1_bank      = BANK_WORK;
        iss_p0_sb_c.r2_bank      = BANK_WORK;
        iss_p0_sb_c.rd_bank      = BANK_WORK;
        iss_p0_sb_c.cmp32        = !op0_c.ir[31];
        iss_p0_sb_c.guest_commit = 1'b1;
        iss_p0_sb_c.guest_commit2= 1'b1;
        iss_p0_sb_c.g_br_chk     = 1'b1;
        iss_p0_sb_c.g_br_kind    = GBR_CMP;
        iss_p0_sb_c.g_br_inv     = (p2_sub_c == 5'd2);
        iss_p0_sb_c.g_br_use_fe_tgt = (p2_sub_c == 5'd6);
        iss_p0_sb_c.g_br_pred_tkn= f1_pred_tkn_v;
        iss_stack_delta_c        = (f1_nops_v == 4'd1) ? -3'sd1 : -3'sd2;
        iss_is_spec_br_c         = 1'b1;
        iss_is_f1_br_if_c        = (p2_sub_c == 5'd6);
        iss_is_f1_if_c           = (p2_sub_c == 5'd2);
        iss_spec_pred_tkn_c      = f1_pred_tkn_v;
        iss_f1_pop_c             = f1_nops_v;
        iss_is_redir_c           = f1_pred_tkn_v;
        iss_next_pc_c            = f1_pred_tkn_v ? ((p2_sub_c == 5'd2) ? p2_if_tgt_c : bpu_pred_i.target[31:0]) : p2_next_pc_c;

      // ---- F2: Register-Bank Flag-Setting ALU/Shift + Conditional Branch (1-Cycle Macro Fusion!) ----
      end else if (f2_en_v) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        iss_p0_sb_c.guest_commit = 1'b1;
        iss_p0_sb_c.guest_commit2= 1'b1;
        iss_p0_sb_c.g_br_chk     = 1'b1;
        iss_p0_sb_c.g_br_kind    = GBR_EX_NZCV;
        iss_p0_sb_c.g_br_cc      = p2_greg_w_c[11:8];
        iss_p0_sb_c.g_br_pred_tkn= f2_pred_tkn_v;
        p1_sel_v                 = 3'd1;
        iss_is_spec_br_c         = 1'b1;
        iss_spec_pred_tkn_c      = f2_pred_tkn_v;
        iss_is_redir_c           = f2_pred_tkn_v;
        iss_next_pc_c            = f2_pred_tkn_v ? p2_bcc_tgt_c : p2_next_pc_c;

      // ---- 3A-ALU / 3A-CMP: (RegPush0, RegPush1/Const1) + Op2 -> 1 Single P0 uop (3 Guest Ops/Cyc!) ----
      end else if (use_3a_alu_v) begin
        iss_valid_c              = 1'b1;
        iss_cnt_c                = 2'd3;
        iss_p0_sb_c              = '0;
        iss_p0_sb_c.r1_bank      = s0_src_bank_c;
        iss_p0_sb_c.r2_bank      = s1_const_c ? BANK_WORK : s1_src_bank_c;
        iss_p0_sb_c.rd_bank      = BANK_WORK;
        iss_p0_sb_c.imm_override = s1_const_c;
        pair_imm_sel_v           = 3'd6;
        iss_p0_sb_c.zext32       = !p3_f7_c[6];
        iss_p0_sb_c.guest_commit = 1'b1;
        iss_p0_sb_c.guest_commit2= 1'b1;
        iss_p0_sb_c.guest_commit3= 1'b1;
        iss_p0_insn_c            = alu_r_insn_v;
        iss_stack_delta_c        = 3'sd1;
        iss_next_pc_c            = p3_next_pc_c;
      end else if (use_3a_cmp_v) begin
        iss_valid_c              = 1'b1;
        iss_cnt_c                = 2'd3;
        iss_p0_sb_c              = '0;
        iss_p0_sb_c.rd_bank      = BANK_WORK;
        iss_p0_sb_c.cmp_to_rd    = 1'b1;
        iss_p0_sb_c.cmp32        = !p3_f7_c[6];
        iss_p0_sb_c.imm_override = s1_const_c;
        pair_imm_sel_v           = 3'd6;
        iss_p0_sb_c.cmp_imm_swap = s1_const_c && cmp_swap_v;
        iss_p0_sb_c.guest_commit = 1'b1;
        iss_p0_sb_c.guest_commit2= 1'b1;
        iss_p0_sb_c.guest_commit3= 1'b1;
        if (s1_const_c) begin
          iss_p0_sb_c.r1_bank = cmp_swap_v ? BANK_WORK     : s0_src_bank_c;
          iss_p0_sb_c.r2_bank = cmp_swap_v ? s0_src_bank_c : BANK_WORK;
          iss_p0_insn_c       = cmp_swap_v
                              ? {7'd0, s0_src_reg_c, REG_ZERO,     cmp_f3_v, eff_push_r_c, mosaic_pkg::OP_BRANCH}
                              : {7'd0, REG_ZERO,     s0_src_reg_c, cmp_f3_v, eff_push_r_c, mosaic_pkg::OP_BRANCH};
        end else begin
          iss_p0_sb_c.r1_bank = cmp_swap_v ? s1_src_bank_c : s0_src_bank_c;
          iss_p0_sb_c.r2_bank = cmp_swap_v ? s0_src_bank_c : s1_src_bank_c;
          iss_p0_insn_c       = cmp_swap_v
                              ? {7'd0, s0_src_reg_c, s1_src_reg_c, cmp_f3_v, eff_push_r_c, mosaic_pkg::OP_BRANCH}
                              : {7'd0, s1_src_reg_c, s0_src_reg_c, cmp_f3_v, eff_push_r_c, mosaic_pkg::OP_BRANCH};
        end
        iss_stack_delta_c        = 3'sd1;
        iss_next_pc_c            = p3_next_pc_c;

      // ---- W1: Stack Push (`local.get`/`global.get`/`const`) Folded into Consumer! ----
      end else if ((s0_reg_push_c || s0_const_c) && p2_c0_v_c && !p2_loc_vec_c) begin
        if ((p2_f3_c == 3'd0) && (p2_sub_c == 5'd0) && (eff_rat_cnt_c >= 4'd1)) begin // W1a: Push + Binary ALU
          iss_valid_c              = 1'b1;
          pair_prod_tos_v          = 1'b1;
          iss_p0_sb_c              = '0;
          iss_p0_sb_c.r1_bank      = BANK_WORK;
          iss_p0_sb_c.r2_bank      = s0_const_c ? BANK_WORK : s0_src_bank_c;
          iss_p0_sb_c.rd_bank      = BANK_WORK;
          iss_p0_sb_c.imm_override = s0_const_c;
          pair_imm_sel_v           = 3'd1;
          iss_p0_sb_c.zext32       = !p2_f7_c[6];
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          iss_p0_insn_c            = alu_r_insn_v;
          iss_stack_delta_c        = 3'sd0;
        end else if ((p2_f3_c == 3'd0) && (p2_sub_c == 5'd7) && (p2_f7_c[2:0] <= 3'd1) && (eff_rat_cnt_c >= 4'd1)) begin // W1b: Push + ROLW/RORW
          iss_valid_c              = 1'b1;
          pair_prod_tos_v          = 1'b1;
          iss_p0_sb_c              = '0;
          iss_p0_sb_c.r1_bank      = BANK_WORK;
          iss_p0_sb_c.r2_bank      = s0_const_c ? BANK_WORK : s0_src_bank_c;
          iss_p0_sb_c.rd_bank      = BANK_WORK;
          iss_p0_sb_c.imm_override = s0_const_c;
          pair_imm_sel_v           = 3'd1;
          iss_p0_sb_c.zext32       = 1'b1;
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          iss_p0_insn_c            = rv_enc_r(7'b0110000, s0_const_c ? REG_ZERO : s0_src_reg_c, eff_tos_r_c,
                                              p2_f7_c[0] ? 3'b101 : 3'b001, eff_tos_r_c, mosaic_pkg::OP_32);
          iss_stack_delta_c        = 3'sd0;
        end else if (s0_reg_push_c && (p2_f3_c == 3'd0) && (eff_rat_cnt_c <= 4'd7) &&
                     ((p2_sub_c == 5'd5) || (p2_sub_c == 5'd6) ||
                      ((p2_sub_c == 5'd7) && (p2_f7_c[2:0] >= 3'd2)) ||
                      ((p2_sub_c == 5'd2) && (p2_f7_c[3:0] == 4'd0)))) begin // W1c: RegPush + Unary Cast/Bitmanip/EQZ
          iss_valid_c              = 1'b1;
          pair_prod_tos_v          = 1'b1;
          iss_p0_sb_c              = '0;
          iss_p0_sb_c.r1_bank      = s0_src_bank_c;
          iss_p0_sb_c.r2_bank      = BANK_WORK;
          iss_p0_sb_c.rd_bank      = BANK_WORK;
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          iss_stack_delta_c        = 3'sd1;
          if (p2_sub_c == 5'd2) begin
            iss_p0_sb_c.cmp_to_rd = 1'b1;
            iss_p0_sb_c.cmp32     = !p2_f7_c[6];
            iss_p0_insn_c         = {7'd0, REG_ZERO, s0_src_reg_c, 3'b000, eff_push_r_c, mosaic_pkg::OP_BRANCH};
          end else if (p2_sub_c == 5'd5) begin
            iss_p0_insn_c         = p2_f7_c[0]
                                  ? rv_enc_i(12'd0, s0_src_reg_c, 3'b000, eff_push_r_c, mosaic_pkg::OP_IMM_32)
                                  : rv_enc_r(7'b0000100, REG_ZERO, s0_src_reg_c, 3'b000, eff_push_r_c, mosaic_pkg::OP_32);
          end else if (p2_sub_c == 5'd6) begin
            iss_p0_sb_c.zext32    = 1'b1;
            iss_p0_insn_c         = rv_enc_r(7'b0000100, REG_ZERO, s0_src_reg_c, 3'b000, eff_push_r_c, mosaic_pkg::OP_32);
          end else begin
            iss_p0_sb_c.zext32    = 1'b1;
            unique case (p2_f7_c[2:0])
              3'd2:    iss_p0_insn_c = rv_enc_i(12'h600, s0_src_reg_c, 3'b001, eff_push_r_c, mosaic_pkg::OP_IMM_32);
              3'd3:    iss_p0_insn_c = rv_enc_i(12'h601, s0_src_reg_c, 3'b001, eff_push_r_c, mosaic_pkg::OP_IMM_32);
              3'd4:    iss_p0_insn_c = rv_enc_i(12'h602, s0_src_reg_c, 3'b001, eff_push_r_c, mosaic_pkg::OP_IMM_32);
              3'd5:    iss_p0_insn_c = rv_enc_i(12'h604, s0_src_reg_c, 3'b001, eff_push_r_c, mosaic_pkg::OP_IMM);
              default: iss_p0_insn_c = rv_enc_i(12'h605, s0_src_reg_c, 3'b001, eff_push_r_c, mosaic_pkg::OP_IMM);
            endcase
          end
        end else if ((p2_f3_c == 3'd0) && (p2_sub_c == 5'd2) && (p2_f7_c[3:0] != 4'd0) && (eff_rat_cnt_c >= 4'd1)) begin // W1d: Push + Binary Compare
          iss_valid_c              = 1'b1;
          pair_prod_tos_v          = 1'b1;
          iss_p0_sb_c              = '0;
          iss_p0_sb_c.rd_bank      = BANK_WORK;
          iss_p0_sb_c.cmp_to_rd    = 1'b1;
          iss_p0_sb_c.cmp32        = !p2_f7_c[6];
          iss_p0_sb_c.imm_override = s0_const_c;
          pair_imm_sel_v           = 3'd1;
          iss_p0_sb_c.cmp_imm_swap = s0_const_c && cmp_swap_v;
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          iss_stack_delta_c        = 3'sd0;
          if (s0_const_c) begin
            iss_p0_sb_c.r1_bank = BANK_WORK;
            iss_p0_sb_c.r2_bank = BANK_WORK;
            iss_p0_insn_c       = cmp_swap_v
                                ? {7'd0, eff_tos_r_c, REG_ZERO,    cmp_f3_v, eff_tos_r_c, mosaic_pkg::OP_BRANCH}
                                : {7'd0, REG_ZERO,    eff_tos_r_c, cmp_f3_v, eff_tos_r_c, mosaic_pkg::OP_BRANCH};
          end else begin
            iss_p0_sb_c.r1_bank = cmp_swap_v ? s0_src_bank_c : BANK_WORK;
            iss_p0_sb_c.r2_bank = cmp_swap_v ? BANK_WORK     : s0_src_bank_c;
            iss_p0_insn_c       = cmp_swap_v
                                ? {7'd0, eff_tos_r_c,  s0_src_reg_c, cmp_f3_v, eff_tos_r_c, mosaic_pkg::OP_BRANCH}
                                : {7'd0, s0_src_reg_c, eff_tos_r_c,  cmp_f3_v, eff_tos_r_c, mosaic_pkg::OP_BRANCH};
          end
        end else if (s0_reg_push_c && (p2_f3_c == 3'd0) && (p2_sub_c == 5'd1) && (eff_rat_cnt_c >= 4'd1)) begin // W1e: RegPush + MulDiv
          iss_valid_c              = 1'b1;
          pair_prod_tos_v          = 1'b1;
          iss_p0_sb_c              = '0;
          iss_p0_sb_c.r1_bank      = BANK_WORK;
          iss_p0_sb_c.r2_bank      = s0_src_bank_c;
          iss_p0_sb_c.rd_bank      = BANK_WORK;
          iss_p0_sb_c.zext32       = !p2_f7_c[6];
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          iss_p0_insn_c            = rv_enc_r(7'b0000001, s0_src_reg_c, eff_tos_r_c, p2_f7_c[2:0], eff_tos_r_c,
                                              p2_f7_c[3] ? mosaic_pkg::OP_32 : mosaic_pkg::OP_MUL_DIV);
          iss_stack_delta_c        = 3'sd0;
        end else if ((s0_reg_push_c || w1f_const_ok_v) && (p2_f3_c == 3'd3) && !op1_c.ir[15] && (eff_rat_cnt_c <= 4'd7)) begin // W1f: RegPush/Const + LinMem Load
          iss_valid_c              = 1'b1;
          pair_prod_tos_v          = 1'b1;
          iss_p0_sb_c              = '0;
          iss_p0_sb_c.r1_bank      = s0_const_c ? BANK_WORK : s0_src_bank_c;
          iss_p0_sb_c.r2_bank      = BANK_WORK;
          iss_p0_sb_c.rd_bank      = BANK_WORK;
          iss_p0_sb_c.is_linmem    = 1'b1;
          iss_p0_sb_c.imm_override = 1'b1;
          pair_imm_sel_v           = s0_const_c ? 3'd3 : 3'd2;
          iss_p0_sb_c.zext32       = !op1_c.ir[20];
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          iss_p0_insn_c            = rv_enc_i(12'd0, s0_const_c ? REG_ZERO : s0_src_reg_c,
                                              {!op1_c.ir[16] && (op1_c.ir[19:17] != 3'd3), op1_c.ir[18:17]},
                                              eff_push_r_c, mosaic_pkg::OP_LOAD);
          iss_stack_delta_c        = 3'sd1;
        end else if ((s0_reg_push_c || w1g_const_ok_v) && (p2_f3_c == 3'd3) && op1_c.ir[15] && (eff_rat_cnt_c >= 4'd1)) begin // W1g: RegPush/Any32bConst + LinMem Store
          iss_valid_c              = 1'b1;
          iss_p0_sb_c              = '0;
          iss_p0_sb_c.r1_bank      = BANK_WORK;
          iss_p0_sb_c.r2_bank      = s0_const_c ? BANK_WORK : s0_src_bank_c;
          iss_p0_sb_c.rd_bank      = BANK_WORK;
          iss_p0_sb_c.is_linmem    = 1'b1;
          iss_p0_sb_c.imm_override = 1'b1;
          iss_p0_sb_c.cmp_imm_swap = s0_const_c && (op0_c.aux32 != 32'd0);
          pair_imm_sel_v           = (s0_const_c && (op0_c.aux32 != 32'd0)) ? 3'd5 : 3'd2;
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          iss_p0_insn_c            = rv_enc_s(12'd0, s0_const_c ? REG_ZERO : s0_src_reg_c, eff_tos_r_c, {1'b0, op1_c.ir[18:17]}, mosaic_pkg::OP_STORE);
          iss_stack_delta_c        = -3'sd1;
        end else if (spec_can_br_c && !elide0_c && s0_reg_push_c && (p2_f3_c == 3'd5) &&
                     ((p2_sub_c == 5'd6) || ((p2_sub_c == 5'd2) && (eff_gcsp_c < 8'd128)))) begin // W1i: RegPush + br_if/if Speculative Fusion!
          iss_valid_c              = 1'b1;
          iss_p0_insn_c            = {7'd0, REG_ZERO, s0_src_reg_c, 3'b001, 5'd0, mosaic_pkg::OP_BRANCH};
          iss_p0_sb_c              = '0;
          iss_p0_sb_c.r1_bank      = s0_src_bank_c;
          iss_p0_sb_c.r2_bank      = BANK_WORK;
          iss_p0_sb_c.rd_bank      = BANK_WORK;
          iss_p0_sb_c.cmp32        = 1'b1;
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          iss_p0_sb_c.g_br_chk     = 1'b1;
          iss_p0_sb_c.g_br_kind    = GBR_CMP;
          iss_p0_sb_c.g_br_inv     = (p2_sub_c == 5'd2);
          iss_p0_sb_c.g_br_use_fe_tgt = (p2_sub_c == 5'd6);
          iss_p0_sb_c.g_br_pred_tkn= f1_pred_tkn_v;
          iss_stack_delta_c        = 3'sd0;
          iss_is_spec_br_c         = 1'b1;
          iss_is_f1_br_if_c        = (p2_sub_c == 5'd6);
          iss_is_f1_if_c           = (p2_sub_c == 5'd2);
          iss_spec_pred_tkn_c      = f1_pred_tkn_v;
          iss_f1_pop_c             = 4'd0;
          iss_is_redir_c           = f1_pred_tkn_v;
          iss_next_pc_c            = f1_pred_tkn_v ? ((p2_sub_c == 5'd2) ? p2_if_tgt_c : bpu_pred_i.target[31:0]) : p2_next_pc_c;
        end else if ((p2_f3_c == 3'd2) && ((p2_sub_c[2:0] == 3'd1) || (p2_sub_c[2:0] == 3'd5))) begin // W1h: Push + local.set/global.set
          iss_valid_c              = 1'b1;
          iss_p0_sb_c              = '0;
          iss_p0_sb_c.r1_bank      = s0_const_c ? BANK_WORK : s0_src_bank_c;
          iss_p0_sb_c.r2_bank      = BANK_WORK;
          iss_p0_sb_c.rd_bank      = (p2_sub_c[2:0] == 3'd1) ? frame_bank_c : BANK_WORK;
          iss_p0_sb_c.imm_override = s0_const_c;
          pair_imm_sel_v           = 3'd1;
          iss_p0_sb_c.zext32       = s0_const_c && !op0_c.ir[25];
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          iss_p0_insn_c            = rv_enc_i(12'd0, s0_const_c ? REG_ZERO : s0_src_reg_c, 3'b000,
                                              (p2_sub_c[2:0] == 3'd1) ? op1_c.ir[24:20] : (5'd1 + {2'd0, op1_c.aux32[2:0]}),
                                              mosaic_pkg::OP_IMM);
          iss_stack_delta_c        = 3'sd0;
        end
      end

      // ---- W2: Stack Producer + local.set / global.set (1-uop P0) or local.tee (P0->local, P1->Stack-RAT!) ----
      if (!iss_valid_c && s0_prod_set_v && p2_c0_v_c && !p2_loc_vec_c &&
          (p2_f3_c == 3'd2) && ((p2_sub_c[2:0] == 3'd1) || (p2_sub_c[2:0] == 3'd5))) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = {seq_uop_insn_w[31:12],
                                    (p2_sub_c[2:0] == 3'd1) ? op1_c.ir[24:20] : (5'd1 + {2'd0, op1_c.aux32[2:0]}),
                                    seq_uop_insn_w[6:0]};
        iss_p0_sb_c              = seq_uop_sb_w;
        iss_p0_sb_c.rd_bank      = (p2_sub_c[2:0] == 3'd1) ? frame_bank_c : BANK_WORK;
        iss_p0_sb_c.guest_commit = 1'b1;
        iss_p0_sb_c.guest_commit2= 1'b1;
        iss_stack_delta_c        = seq_stack_delta_w - 3'sd1;
      end else if (!iss_valid_c && s0_prod_tee_v && p2_c0_v_c && !p2_loc_vec_c && (p2_f3_c == 3'd2) && (p2_sub_c[2:0] == 3'd2)) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = {seq_uop_insn_w[31:12], op1_c.ir[24:20], seq_uop_insn_w[6:0]};
        iss_p0_sb_c              = seq_uop_sb_w;
        iss_p0_sb_c.rd_bank      = frame_bank_c;
        p1_sel_v                 = 3'd2;
        iss_stack_delta_c        = seq_stack_delta_w;

      // ---- W3 (Push + Push), W4 (Op + Push), W-SET2 (Set/Store + Set on Pipe-1!) ----
      end else if (!iss_valid_c && s0_push_any_c && s1_push_any_c && (eff_rat_cnt_c <= 4'd6)) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        p1_sel_v                 = 3'd4;
        p1_slot_v                = eff_tos_ptr_c + 3'd2;
        iss_stack_delta_c        = 3'sd2;
      end else if (!iss_valid_c && s0_w4_ok_v && s1_push_any_c && !w4_raw_v && w4_rat_ok_v) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        p1_sel_v                 = 3'd4;
        p1_slot_v                = w4_p1_slot_v;
        iss_stack_delta_c        = seq_stack_delta_w + 3'sd1;
      end else if (!iss_valid_c && s0_set2_ok_v && s1_set_v && !wset2_waw_v && (rat_after_s0_v >= 5'sd1)) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        p1_sel_v                 = 3'd6;
        p1_slot_v                = eff_tos_ptr_c + seq_stack_delta_w[2:0];
        iss_stack_delta_c        = seq_stack_delta_w - 3'sd1;

      // ---- T2: Register-Bank Dual-Issue (Op0 on P0 + ALU/Shift/Extend on P1!) ----
      end else if (!iss_valid_c && t2_p0_ok_v && t2_p1_ok_v && !t2_haz_v) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        p1_sel_v                 = 3'd3;
        iss_stack_delta_c        = 3'sd0;

      // ---- T2-Swap: Register-Bank ALU/ImmShift/Extend (Slot-0 -> P1) + Independent LDR/STR (Slot-1 -> P0)! ----
      end else if (!iss_valid_c && t2_s0_p1_ok_v && t2_p2_mem_ok_v && !t2_swap_haz_v) begin
        iss_valid_c              = 1'b1;
        iss_p0_sb_c              = '0;
        iss_p0_sb_c.r1_bank      = m1_bbank_v;
        iss_p0_sb_c.r2_bank      = BANK_GREG;
        iss_p0_sb_c.rd_bank      = BANK_GREG;
        iss_p0_sb_c.is_linmem    = 1'b1;
        iss_p0_sb_c.imm_override = 1'b1;
        pair_imm_sel_v           = 3'd4;
        iss_p0_sb_c.zext32       = 1'b1;
        iss_p0_sb_c.guest_commit = 1'b1;
        iss_p0_insn_c            = op1_c.ir[20]
                                 ? rv_enc_s(12'd0, m1_rd_v, m1_breg_v, m1_f3_v, mosaic_pkg::OP_STORE)
                                 : rv_enc_i(12'd0, m1_breg_v, m1_f3_v, m1_rd_v, mosaic_pkg::OP_LOAD);
        p1_sel_v                 = 3'd2;
        iss_stack_delta_c        = 3'sd0;

      // ---- T2-UncondB: 1-Cycle Register-Bank Op + Unconditional Branch Fusion (0 Branch Cycles!) ----
      end else if (!iss_valid_c && t2_uncond_b_ok_v) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        iss_p0_sb_c.guest_commit = 1'b1;
        iss_p0_sb_c.guest_commit2= 1'b1;
        p1_sel_v                 = 3'd1;
        iss_next_pc_c            = p2_b_tgt_c;
        iss_is_redir_c           = 1'b1;
        iss_stack_delta_c        = 3'sd0;
      end

      // ---- W-BR: Any 1-Cycle Stack Op + Cached `br`/`else` Fusion (0 Branch Cycles; markers elided at Slot-0!) ----
      if (!iss_valid_c && w0uop_base_ok_v && !(elide0_c && m0_is_gc_c) &&
          p2_br_cached_c && (eff_gcsp_c >= (frame_gcsp_base_q + p2_br_gdrop_c))) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        iss_p0_sb_c.guest_commit = 1'b1;
        iss_p0_sb_c.guest_commit2= 1'b1;
        iss_stack_delta_c        = seq_stack_delta_w;
        iss_gc_drop_c            = p2_br_gdrop_c;
        iss_next_pc_c            = p2_br_tgt_c;
        iss_is_redir_c           = 1'b1;
      end

      // ---- Single-Layer Lean 3-Guest-Op Extension (`3B-Set`, `3C-Push`, `3C-Set`) ----
      if (op2_v_c && iss_valid_c && (iss_cnt_c == 2'd2) && (p1_sel_v == 3'd0) &&
          !iss_is_spec_br_c && !iss_is_redir_c && (iss_gc_drop_c == 8'd0) &&
          !iss_p0_sb_c.g_br_chk && p3_c0_v_c && !p3_loc_vec_c) begin
        p3_push_raw_v    = (s2_lget_c && (iss_p0_sb_c.rd_bank == frame_bank_c) && (iss_p0_insn_c[11:7] == op2_c.ir[24:20])) ||
                           (s2_gget_c && (iss_p0_sb_c.rd_bank == BANK_WORK) && (iss_p0_insn_c[11:7] == (5'd1 + {2'd0, op2_c.aux32[2:0]})));
        p3_set_waw_v     = (iss_p0_sb_c.rd_bank == p3_set_bank_v) && (iss_p0_insn_c[11:7] == p3_set_reg_v);
        rat_after_pair_v = $signed({1'b0, eff_rat_cnt_c}) + $signed({{2{iss_stack_delta_c[2]}}, iss_stack_delta_c});

        if (pair_prod_tos_v && s2_set_any_c) begin // 3B-Set (retarget rd/rd_bank!)
          iss_cnt_c                 = 2'd3;
          iss_p0_insn_c[11:7]       = p3_set_reg_v;
          iss_p0_sb_c.rd_bank       = p3_set_bank_v;
          iss_p0_sb_c.guest_commit3 = 1'b1;
          iss_stack_delta_c         = iss_stack_delta_c - 3'sd1;
          iss_next_pc_c             = p3_next_pc_c;
        end else if (s2_push_any_c && !p3_push_raw_v && (rat_after_pair_v <= 5'sd7)) begin // 3C-Push
          iss_cnt_c                 = 2'd3;
          p1_sel_v                  = 3'd5;
          p1_slot_v                 = eff_tos_ptr_c + iss_stack_delta_c[2:0] + 3'd1;
          iss_stack_delta_c         = iss_stack_delta_c + 3'sd1;
          iss_next_pc_c             = p3_next_pc_c;
        end else if (s2_set_any_c && !pair_prod_tos_v && !p3_set_waw_v && (rat_after_pair_v >= 5'sd1)) begin // 3C-Set
          iss_cnt_c                 = 2'd3;
          p1_sel_v                  = 3'd7;
          p1_slot_v                 = eff_tos_ptr_c + iss_stack_delta_c[2:0];
          iss_stack_delta_c         = iss_stack_delta_c - 3'sd1;
          iss_next_pc_c             = p3_next_pc_c;
        end
      end

      // Shared single-point Pipe-1 encoder mux (replaces 8 chained Pipe-1 mux blocks!)
      unique case (p1_sel_v)
        3'd1: begin // seq_p1 (F2 / T2-UncondB)
          iss_p1_valid_c = seq_p1_v_w;
          iss_p1_insn_c  = seq_p1_insn_w;
          iss_p1_sb_c    = seq_p1_sb_w;
        end
        3'd2: begin // seq_p0 on Pipe-1 (W2-tee / T2-Swap)
          iss_p1_valid_c           = 1'b1;
          iss_p1_insn_c            = seq_uop_insn_w;
          iss_p1_sb_c.r1_bank      = seq_uop_sb_w.r1_bank;
          iss_p1_sb_c.r2_bank      = seq_uop_sb_w.r2_bank;
          iss_p1_sb_c.rd_bank      = (s_f3_c == 3'd6) ? seq_uop_sb_w.rd_bank : BANK_WORK;
          iss_p1_sb_c.imm_override = seq_uop_sb_w.imm_override;
          iss_p1_sb_c.imm_sext64   = (s_f3_c == 3'd6) ? 1'b0 : seq_uop_sb_w.imm_val[63];
          iss_p1_sb_c.imm_val      = seq_uop_sb_w.imm_val[31:0];
          iss_p1_sb_c.zext32       = seq_uop_sb_w.zext32;
          iss_p1_sb_c.wr_nzcv      = (s_f3_c == 3'd6) ? seq_uop_sb_w.wr_nzcv : 3'd0;
          iss_p1_sb_c.guest_commit = 1'b1;
        end
        3'd3: begin // T2 dual-issue Pipe-1
          iss_p1_valid_c = 1'b1;
          iss_p1_insn_c  = t2_p1_insn_v;
          iss_p1_sb_c    = t2_p1_sb_v;
        end
        3'd4, 3'd5: begin // Shared Stack Push on Pipe-1 (W3 / W4 / 3C-Push)
          iss_p1_valid_c           = 1'b1;
          iss_p1_insn_c            = rv_enc_i(12'd0, (p1_sel_v == 3'd5) ? p3_p1_r1_reg_v : s1_p1_r1_reg_v,
                                              3'b000, {2'b10, p1_slot_v}, mosaic_pkg::OP_IMM);
          iss_p1_sb_c.r1_bank      = (p1_sel_v == 3'd5) ? p3_p1_r1_bank_v : s1_p1_r1_bank_v;
          iss_p1_sb_c.rd_bank      = BANK_WORK;
          iss_p1_sb_c.imm_override = (p1_sel_v == 3'd5) ? (s2_const_c || s2_msz_c) : s1_p1_imm_ov_v;
          iss_p1_sb_c.imm_sext64   = (p1_sel_v == 3'd5) ? (s2_const_c && op2_c.sext64) : s1_p1_imm_sext_v;
          iss_p1_sb_c.imm_val      = (p1_sel_v == 3'd5) ? (s2_msz_c ? {16'd0, chim_linmem_lim_i[31:16]} : op2_c.aux32)
                                                        : s1_p1_imm_val_v;
          iss_p1_sb_c.zext32       = (p1_sel_v == 3'd5) ? (s2_const_c && !op2_c.ir[25]) : s1_p1_zext32_v;
          iss_p1_sb_c.guest_commit = 1'b1;
        end
        3'd6, 3'd7: begin // Shared Stack Set on Pipe-1 (W-SET2 / 3C-Set)
          iss_p1_valid_c           = 1'b1;
          iss_p1_insn_c            = rv_enc_i(12'd0, {2'b10, p1_slot_v}, 3'b000,
                                              (p1_sel_v == 3'd7) ? p3_set_reg_v
                                              : ((p2_sub_c[2:0] == 3'd1) ? op1_c.ir[24:20] : (5'd1 + {2'd0, op1_c.aux32[2:0]})),
                                              mosaic_pkg::OP_IMM);
          iss_p1_sb_c.r1_bank      = BANK_WORK;
          iss_p1_sb_c.rd_bank      = (p1_sel_v == 3'd7) ? p3_set_bank_v
                                   : ((p2_sub_c[2:0] == 3'd1) ? frame_bank_c : BANK_WORK);
          iss_p1_sb_c.guest_commit = 1'b1;
        end
        default: ;
      endcase

      // Shared single-point 64b immediate mux (ONE 64-bit mux for ALL 2-op & 3-op patterns!)
      unique case (pair_imm_sel_v)
        3'd1:    iss_p0_sb_c.imm_val = op0_aux64_c;
        3'd2:    iss_p0_sb_c.imm_val = {32'd0, op1_c.aux32};
        3'd3:    iss_p0_sb_c.imm_val = {32'd0, w1f_caddr33_v[31:0]};
        3'd4:    iss_p0_sb_c.imm_val = {32'd0, m1_imm32_v};
        3'd5:    iss_p0_sb_c.imm_val = {op0_c.aux32, op1_c.aux32};
        3'd6:    iss_p0_sb_c.imm_val = op1_aux64_c;
        default: iss_p0_sb_c.imm_val = seq_uop_sb_w.imm_val;
      endcase
    end
  end

  // Dynamic Pair-Learn Qualification at UOC-Return Boundary (100% ISA-agnostic sequential pair capture!)
  wire        in0_c0_v_c    = (uoc_rd_ir_w[6:0] == OP_CUSTOM0);
  wire [2:0]  in0_f3_c      = uoc_rd_ir_w[14:12];
  wire [4:0]  in0_sub_c     = uoc_rd_ir_w[19:15];
  wire        in0_loc_vec_c = in0_c0_v_c && (in0_f3_c == 3'd2) && (in0_sub_c < 5'd4) &&
                              chim_vloc_mask_i[uoc_rd_ir_w[24:20]];
  wire        in0_is_bl_c   = in0_c0_v_c && (in0_f3_c == 3'd6) && (in0_sub_c == 5'd2) && (uoc_rd_ir_w[21:20] == 2'd2);
  wire        in0_slot0_learnable_c = in0_c0_v_c && !in0_loc_vec_c && !uoc_rd_is_v128_w && !in0_is_bl_c &&
                                      !((in0_f3_c == 3'd0) && (in0_sub_c == 5'd8)) &&
                                      ((in0_f3_c <= 3'd3) ||
                                       ((in0_f3_c == 3'd5) && ((in0_sub_c == 5'd0) || (in0_sub_c == 5'd1) || (in0_sub_c == 5'd4))) ||
                                       ((in0_f3_c == 3'd6) && ((in0_sub_c == 5'd0) || (in0_sub_c == 5'd1) ||
                                                               ((in0_sub_c == 5'd4) && !uoc_rd_ir_w[20]))));
  wire        in0_slot1_useful_c    = in0_c0_v_c && !in0_loc_vec_c && !uoc_rd_is_v128_w && (
                                        ((in0_f3_c == 3'd0) && (in0_sub_c != 5'd3) && (in0_sub_c != 5'd8)) ||
                                        (in0_f3_c == 3'd1) ||
                                        ((in0_f3_c == 3'd2) && (in0_sub_c[2:0] != 3'd3) && (in0_sub_c[2:0] != 3'd7)) ||
                                        (in0_f3_c == 3'd3) ||
                                        ((in0_f3_c == 3'd5) && ((in0_sub_c == 5'd0) || (in0_sub_c == 5'd1) ||
                                                                (in0_sub_c == 5'd2) || (in0_sub_c == 5'd4) || (in0_sub_c == 5'd6) ||
                                                                (((in0_sub_c == 5'd3) || (in0_sub_c == 5'd5)) && uoc_rd_aux64_w[31]))) ||
                                        ((in0_f3_c == 3'd6) && ((in0_sub_c == 5'd0) || (in0_sub_c == 5'd1) ||
                                                                ((in0_sub_c == 5'd2) && (uoc_rd_ir_w[21:20] <= 2'd1)) ||
                                                                ((in0_sub_c == 5'd4) && !uoc_rd_ir_w[20])))
                                      );
  assign pair_wr_en_c = BSRAM_UOC_EN && guest_active_i && !fe_pipe_abort_i && !uoc_flush_c && !g_ex_redir_i &&
                        (fe_st_q == FE_STREAM) && (step_q == 4'd0) && nano_active_valid_o && in_hit_c &&
                        prev_uoc_v_q && (uoc_pend_pc_q == prev_uoc_next_pc_q) && in0_slot1_useful_c;

  // Standalone Speculative Guest Conditional Branches & Hardware Guest RAS Returns (0 Bubbles!)
  wire        s_is_spec_br_if_c    = s_is_br_if_c && spec_can_br_c && !elide0_c &&
                                     (spec_active_c || tos_wait_c || (live_tos32_c != 32'd0));
  wire        s_is_spec_if_c       = s_is_if_c && spec_can_br_c && !elide0_c && (spec_active_c || tos_wait_c);
  wire        s_is_spec_bcc_c      = s_is_greg_bcc_c && spec_can_br_c && !elide0_c && (spec_active_c || nzcv_wait_c);
  wire        s_is_spec_br_c       = s_is_spec_br_if_c || s_is_spec_if_c || s_is_spec_bcc_c || s_is_ras_bx_c;
  wire        s_spec_br_pred_tkn_c = s_is_ras_bx_c   ? 1'b1
                                   : s_is_spec_bcc_c ? (bpu_pred_i.btb_hit ? bpu_pred_i.taken : greg_br_disp_c[31])
                                                     : (bpu_pred_i.btb_hit ? bpu_pred_i.taken : 1'b0);
  wire [31:0] s_spec_br_next_pc_c  = s_is_ras_bx_c         ? bpu_g_ras_top_i
                                   : !s_spec_br_pred_tkn_c ? s_next_pc_c
                                   : s_is_spec_bcc_c       ? greg_br_tgt_c
                                   : s_is_spec_if_c        ? s_if_taken_tgt_c
                                                           : bpu_pred_i.target[31:0];

  // Cold UOC-miss -> immediate FE_STREAM direct enqueue (0 FE_PIPE_DRAIN, 0 FE_FETCH bounce!)
  wire disp_cold_stream_c = !cur_from_uoc_q && uoc_wr_can_c && BSRAM_UOC_EN &&
                            nano_active_valid_o && !uoc_scrub_busy_w && !uoc_flush_c &&
                            c0_valid_c && !c0_local_is_vec_c &&
                            !((c0_f3_c == 3'd0) && (c0_sub_c == 5'd8)) &&
                            !((c0_f3_c == 3'd1) && !cur_ir_q[26] && leb64_cont_c) &&
                            (c0_f3_c != 3'd4) && (c0_f3_c != 3'd7) &&
                            !((c0_f3_c == 3'd5) && ((c0_sub_c == 5'd0) || (c0_sub_c == 5'd2) || (c0_sub_c == 5'd8))) &&
                            !seq_cap_grow_w;

  // Streamed Block-Transfer (`FE_STREAM_PP`) Priority-Encoded Next Register & Completion Signals
  wire [3:0]  spp_bit_c       = first_set_bit9(pp_rem_mask_q);
  wire        spp_has_more_c  = (pp_rem_mask_q != 9'd0);
  wire [8:0]  spp_after_mask_c= pp_rem_mask_q & ~(9'd1 << spp_bit_c);
  wire        spp_need_wb_c   = !(pp_is_ldmstm_q && !pp_is_push_q && pp_mask_q[{1'b0, pp_base_reg_q[2:0]}]) &&
                                !(pp_is_push_q && !pp_is_ldmstm_q);
  wire        spp_is_pc_pop_c = !pp_is_push_q && (spp_bit_c == 4'd8) && (pp_extra_reg_q == 4'd15);
  wire        spp_pc_use_ras_c= spp_is_pc_pop_c && bpu_g_ras_valid_i && spec_can_br_c;
  wire        spp_ras_fin_c   = pp_did_init_q && !spp_has_more_c && spp_need_wb_c && pp_ras_pc_q;
  wire        spp_done_now_c  = (pp_cnt_q == 4'd0) ||
                                (pp_did_init_q && spp_has_more_c && (spp_after_mask_c == 9'd0) && !spp_need_wb_c) ||
                                (pp_did_init_q && !spp_has_more_c && spp_need_wb_c && !pp_did_pc_q);

  // 2-Wide Call Setup (`FE_STREAM_CALL_SETUP`) Shared Classification (0 extra BSRAMs!)
  wire        cs_p0_2param_c  = (cs_phase_q == 2'd0) && (cs_idx_q >= 6'd2) && (rat_cnt_q >= 4'd2);
  wire        cs_p0_1p1z_c    = (cs_phase_q == 2'd0) && (cs_idx_q == 6'd1) &&
                                ((rat_cnt_q != 4'd0) || (osp_mem_q == 9'd0)) &&
                                ({1'b0, cs_n_params_q} < cs_n_locals_q);
  wire        cs_p0_1param_c  = (cs_phase_q == 2'd0) && (cs_idx_q != 6'd0) &&
                                ((rat_cnt_q != 4'd0) || (osp_mem_q == 9'd0)) &&
                                !cs_p0_2param_c && !cs_p0_1p1z_c;
  wire        cs_p1_zero_c    = (cs_phase_q == 2'd1) && (cs_idx_q < cs_n_locals_q);
  wire        cs_done_now_c   = (fe_pipe_ready_i && (
                                  (cs_p0_2param_c && (cs_idx_q == 6'd2) && ({1'b0, cs_n_params_q} >= cs_n_locals_q)) ||
                                  (cs_p0_1p1z_c   && (({1'b0, cs_n_params_q} + 6'd1) >= cs_n_locals_q)) ||
                                  (cs_p0_1param_c && (cs_idx_q == 6'd1) && ({1'b0, cs_n_params_q} >= cs_n_locals_q)) ||
                                  (cs_p1_zero_c   && ((cs_idx_q + 6'd2) >= cs_n_locals_q))
                                )) || ((cs_phase_q == 2'd1) && (cs_idx_q >= cs_n_locals_q));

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
  wire [31:0] cap_next_pc_c   = ({cap_pc31_c, 1'b0} < chim_linmem_base_i[31:0])
                              ? (chim_linmem_base_i[31:0] + {cap_pc31_c, 1'b0})
                              : {cap_pc31_c, 1'b0};

  // Pipelined 2-Wide / 3-Guest-Op FE -> CORE_NPIPE ID Emission Mux (strictly gated by R16 `nano_active_valid_o`!)
  wire fe_stream_step0_base_c = (fe_st_q == FE_STREAM) && (step_q == 4'd0) &&
                                nano_active_valid_o && op0_v_c && !g_ex_redir_i &&
                                (spec_active_c || (!irq_take_i && !wdt_exp_i));
  wire fe_stream_pair_emit_c  = fe_stream_step0_base_c && iss_valid_c;
  wire fe_stream_spec_br_c    = fe_stream_step0_base_c && !iss_valid_c && spec_can_br_c && s_is_spec_br_c;
  wire fe_stream_spill_emit_c = fe_stream_step0_base_c && !iss_valid_c && !fe_stream_spec_br_c &&
                                !spec_active_c && !elide0_c && s_need_rat_spill_c;
  wire s_spec_single_ok_c     = s_uop_stream_ok_c && seq_is_last_w && !seq_cap_pc_w && !seq_cap_sh_w &&
                                !s_is_greg_bl_c && !(s_seq_needs_cin_c && nzcv_wait_c);
  wire fe_stream_step0_emit_c = fe_stream_step0_base_c && !iss_valid_c && !fe_stream_spec_br_c &&
                                (spec_active_c
                                 ? s_spec_single_ok_c
                                 : (s_uop_stream_ok_c && !(s_seq_needs_cin_c && nzcv_wait_c) &&
                                    !(elide0_c && (!seq_is_last_w || seq_cap_pc_w || seq_cap_sh_w))));
  wire fe_stream_stepn_emit_c = (fe_st_q == FE_STREAM) && (step_q != 4'd0) && !g_ex_redir_i &&
                                nano_active_valid_o && seq_uop_v_w;

  // Unified Step-0 Sliding FIFO Consumption / Redirect / Elision Controller (shared by comb_uoc_rd, BPU, ff_chimera_fe!)
  logic [2:0]  st0_consume_c;
  logic        st0_redir_c;
  logic [31:0] st0_redir_pc_c;
  logic        st0_leave_c;
  logic        st0_elide_only_c;
  logic        st0_elide_with_op_c;
  wire         s_br_cached_ok_c = s_br_cached_c && (eff_gcsp_c >= (frame_gcsp_base_q + s_br_cached_gdrop_c));

  always_comb begin : comb_stream_ctrl
    st0_consume_c       = 3'd0;
    st0_redir_c         = 1'b0;
    st0_redir_pc_c      = s_next_pc_c;
    st0_leave_c         = 1'b0;
    st0_elide_only_c    = 1'b0;
    st0_elide_with_op_c = 1'b0;

    if (fe_stream_step0_base_c) begin
      if (fe_stream_pair_emit_c) begin
        if (fe_pipe_ready_i) begin
          st0_consume_c       = {1'b0, iss_cnt_c} + {2'd0, elide0_c};
          st0_elide_with_op_c = elide0_c;
          st0_redir_c         = iss_is_redir_c;
          st0_redir_pc_c      = iss_next_pc_c;
        end else if (elide0_c) begin
          st0_elide_only_c    = 1'b1;
          st0_consume_c       = 3'd1;
        end
      end else if (fe_stream_spec_br_c) begin
        if (fe_pipe_ready_i) begin
          st0_consume_c  = 3'd1;
          st0_redir_c    = s_spec_br_pred_tkn_c;
          st0_redir_pc_c = s_spec_br_next_pc_c;
        end
      end else if (fe_stream_step0_emit_c) begin
        if (fe_pipe_ready_i) begin
          if (seq_cap_pc_w || seq_cap_sh_w || !seq_is_last_w) begin
            st0_leave_c   = 1'b1;
            st0_consume_c = 3'd1;
          end else begin
            st0_consume_c       = 3'd1 + {2'd0, elide0_c};
            st0_elide_with_op_c = elide0_c;
            st0_redir_c         = s_is_greg_bl_c;
            st0_redir_pc_c      = greg_br_tgt_c;
          end
        end else if (elide0_c) begin
          st0_elide_only_c = 1'b1;
          st0_consume_c    = 3'd1;
        end
      end else if (spec_active_c) begin
        // Wait for speculative branch to resolve before non-speculative op
      end else if (elide0_c) begin
        // Complete Slot-0 0-uop marker cleanly while mwin[1] shifts to head for next cycle
        st0_elide_only_c = 1'b1;
        st0_consume_c    = 3'd1;
      end else if (s_need_rat_spill_c) begin
        if (fe_pipe_ready_i) st0_leave_c = 1'b1;
      end else if (s_need_rat_fill_c) begin
        st0_leave_c = 1'b1;
      end else if (s_is_0uop_fast_c) begin
        if (s_is_drop_c || s_is_block_c || s_is_loop_c || s_is_end_fast_c) begin
          st0_consume_c = 3'd1;
        end else if (s_br_cached_ok_c) begin
          st0_consume_c  = 3'd1;
          st0_redir_c    = 1'b1;
          st0_redir_pc_c = s_br_cached_tgt_c;
        end else if (s_is_ret_fast_c) begin
          if (s_ret_1cyc_c) begin
            st0_consume_c  = 3'd1;
            st0_redir_c    = 1'b1;
            st0_redir_pc_c = ret_rpc_c;
          end else begin
            st0_leave_c = 1'b1;
          end
        end else if (s_is_if_c) begin
          if (!tos_wait_c) begin
            st0_consume_c = 3'd1;
            if (live_tos32_c == 32'd0) begin
              st0_redir_c    = 1'b1;
              st0_redir_pc_c = s_if_next_pc_c;
            end
          end
        end else if (s_is_br_if_c) begin
          if (!tos_wait_c) begin
            if (live_tos32_c == 32'd0) st0_consume_c = 3'd1;
            else                       st0_leave_c   = 1'b1;
          end
        end else if (s_is_greg_b_c) begin
          st0_consume_c  = 3'd1;
          st0_redir_c    = 1'b1;
          st0_redir_pc_c = greg_br_tgt_c;
        end else if (s_is_greg_bcc_c) begin
          if (!nzcv_wait_c) begin
            st0_consume_c = 3'd1;
            if (eval_cond4(eff_greg_w_c[11:8], live_nzcv_c)) begin
              st0_redir_c    = 1'b1;
              st0_redir_pc_c = greg_br_tgt_c;
            end
          end
        end else if (s_is_br_tbl_c) begin
          if (bt_hit_ok_c) begin
            st0_consume_c  = 3'd1;
            st0_redir_c    = 1'b1;
            st0_redir_pc_c = bt_tgt_pc_c;
          end else if (!tos_wait_c) begin
            st0_leave_c = 1'b1;
          end
        end else if (s_is_call_ind_c) begin
          if (!tos_wait_c) st0_leave_c = 1'b1;
        end else begin
          st0_leave_c = 1'b1;
        end
      end else begin
        st0_leave_c = 1'b1;
      end
    end
  end

  wire [2:0]  st0_rem_cnt_c    = mwin_cnt_c - st0_consume_c;
  wire [2:0]  st0_next_gbuf_cnt_c = st0_rem_cnt_c + (in_hit_c ? {1'b0, in_cnt_c} : 3'd0);
  wire [31:0] seq_fetch_pc_c   = in_hit_c ? in_end_pc_c : fetch_pc_q;
  wire        in_miss_now_c    = uoc_pend_q && !uoc_rd_hit_w;

  // ASIC_PIPE_OPT=1: 4-entry sliding FIFO shift + append from registered UOC return (0 SRAM bypass into mwin!)
  gbuf_ent_t  gbuf_sh_c [0:3];
  gbuf_ent_t  gbuf_pipe_next_c [0:3];
  always_comb begin : comb_gbuf_pipe_next
    unique case (st0_consume_c)
      3'd0:    begin gbuf_sh_c[0] = gbuf0_q; gbuf_sh_c[1] = gbuf1_q; gbuf_sh_c[2] = gbuf2_q; gbuf_sh_c[3] = gbuf3_q; end
      3'd1:    begin gbuf_sh_c[0] = gbuf1_q; gbuf_sh_c[1] = gbuf2_q; gbuf_sh_c[2] = gbuf3_q; gbuf_sh_c[3] = '0;      end
      3'd2:    begin gbuf_sh_c[0] = gbuf2_q; gbuf_sh_c[1] = gbuf3_q; gbuf_sh_c[2] = '0;      gbuf_sh_c[3] = '0;      end
      default: begin gbuf_sh_c[0] = gbuf3_q; gbuf_sh_c[1] = '0;      gbuf_sh_c[2] = '0;      gbuf_sh_c[3] = '0;      end
    endcase
    gbuf_pipe_next_c[0] = gbuf_sh_c[0];
    gbuf_pipe_next_c[1] = gbuf_sh_c[1];
    gbuf_pipe_next_c[2] = gbuf_sh_c[2];
    gbuf_pipe_next_c[3] = gbuf_sh_c[3];
    if (in_hit_c) begin
      unique case (st0_rem_cnt_c)
        3'd0: begin gbuf_pipe_next_c[0] = in0_c; if (uoc_rd_p2_valid_w) gbuf_pipe_next_c[1] = in1_c; end
        3'd1: begin gbuf_pipe_next_c[1] = in0_c; if (uoc_rd_p2_valid_w) gbuf_pipe_next_c[2] = in1_c; end
        3'd2: begin gbuf_pipe_next_c[2] = in0_c; if (uoc_rd_p2_valid_w) gbuf_pipe_next_c[3] = in1_c; end
        default: ;
      endcase
    end
  end

  assign fe_bpu_spec_cond_o   = guest_active_i && nano_active_valid_o && fe_pipe_ready_i &&
                                ((fe_stream_pair_emit_c && iss_is_spec_br_c) ||
                                 (fe_stream_spec_br_c && !s_is_ras_bx_c));
  assign fe_bpu_spec_tkn_o    = fe_stream_pair_emit_c ? iss_spec_pred_tkn_c : s_spec_br_pred_tkn_c;

  // Shared Guest Hardware RAS Control Outputs (`BL` push, `BX lr`/`POP {pc}` pop, EX mispredict restore!)
  assign fe_ras_push_o        = guest_active_i && !fe_pipe_abort_i && (
                                  ((fe_st_q == FE_STREAM) && !g_ex_redir_i && fe_pipe_ready_i && s_is_greg_bl_c &&
                                   ((fe_stream_step0_emit_c && seq_is_last_w) ||
                                    (fe_stream_stepn_emit_c && seq_is_last_w))) ||
                                  ((fe_st_q == FE_ISSUE_UOP) && uop_issued_q && backend_done_i && !backend_err_i &&
                                   !seq_cap_pc_w && seq_is_last_w &&
                                   (c0_f3_c == 3'd6) && (c0_sub_c == 5'd2) && (cur_ir_q[21:20] == 2'd2))
                                );
  assign fe_ras_link_o        = ((fe_st_q == FE_STREAM) && (step_q == 4'd0))
                              ? s_next_pc_c[31:1] : cur_next_pc_q[31:1];
  assign fe_ras_pop_o         = guest_active_i && !fe_pipe_abort_i && fe_pipe_ready_i && (
                                  (fe_stream_spec_br_c && s_is_ras_bx_c) ||
                                  ((fe_st_q == FE_STREAM_PP) && (pp_cnt_q != 4'd0) && spp_ras_fin_c)
                                );
  assign fe_ras_restore_o     = guest_active_i && !fe_pipe_abort_i && (fe_st_q == FE_STREAM) &&
                                g_ex_redir_i && spec_active_c;
  assign fe_ras_restore_sp_o  = spec_head_c.ras_sp;
  assign fe_ras_restore_cnt_o = spec_head_c.ras_cnt;

  always_comb begin : comb_fe_pipe_out
    logic [4:0] pp_xreg_v;
    pp_xreg_v              = (spp_bit_c == 4'd8) ? {1'b0, pp_extra_reg_q} : {1'b0, spp_bit_c};
    fe_pipe_valid_o        = 1'b0;
    fe_pipe_pc_o           = {g_pc_hi_q, eff_pc_c};
    fe_pipe_insn32_o       = seq_uop_insn_w;
    fe_pipe_sb_o           = seq_uop_sb_w;
    fe_pipe_p1_valid_o     = 1'b0;
    fe_pipe_p1_insn32_o    = 32'h0000_0013;
    fe_pipe_p1_sb_o        = '0;
    fe_pipe_p1_sb_o.r1_bank= BANK_WORK;
    fe_pipe_p1_sb_o.r2_bank= BANK_WORK;
    fe_pipe_p1_sb_o.rd_bank= BANK_WORK;

    if (guest_active_i && nano_active_valid_o) begin
      if (fe_stream_pair_emit_c) begin
        fe_pipe_valid_o     = 1'b1;
        fe_pipe_pc_o        = {g_pc_hi_q, op0_pc_c};
        fe_pipe_insn32_o    = iss_p0_insn_c;
        fe_pipe_sb_o        = iss_p0_sb_c;
        fe_pipe_p1_valid_o  = iss_p1_valid_c;
        fe_pipe_p1_insn32_o = iss_p1_insn_c;
        fe_pipe_p1_sb_o     = iss_p1_sb_c;
      end else if (fe_stream_spec_br_c) begin
        fe_pipe_valid_o           = 1'b1;
        fe_pipe_pc_o              = {g_pc_hi_q, op0_pc_c};
        fe_pipe_sb_o              = '0;
        fe_pipe_sb_o.r1_bank      = BANK_WORK;
        fe_pipe_sb_o.r2_bank      = BANK_WORK;
        fe_pipe_sb_o.rd_bank      = BANK_WORK;
        fe_pipe_sb_o.guest_commit = 1'b1;
        fe_pipe_sb_o.g_br_chk     = 1'b1;
        fe_pipe_sb_o.g_br_pred_tkn= s_spec_br_pred_tkn_c;
        if (s_is_ras_bx_c) begin
          fe_pipe_insn32_o          = {7'd0, REG_ZERO, 5'd14, 3'b000, 5'd0, mosaic_pkg::OP_BRANCH};
          fe_pipe_sb_o.r1_bank      = BANK_GREG;
          fe_pipe_sb_o.cmp32        = 1'b1;
          fe_pipe_sb_o.imm_override = 1'b1;
          fe_pipe_sb_o.imm_val      = {32'd0, ras_exp_lr32_c};
          fe_pipe_sb_o.g_br_kind    = GBR_RAS;
        end else if (s_is_spec_bcc_c) begin
          fe_pipe_insn32_o        = 32'h0000_0013;
          fe_pipe_sb_o.g_br_kind  = GBR_MEM_NZCV;
          fe_pipe_sb_o.g_br_cc    = eff_greg_w_c[11:8];
        end else if (s_is_spec_if_c) begin
          fe_pipe_insn32_o        = {7'd0, REG_ZERO, eff_tos_r_c, 3'b001, 5'd0, mosaic_pkg::OP_BRANCH};
          fe_pipe_sb_o.cmp32      = 1'b1;
          fe_pipe_sb_o.g_br_kind  = GBR_CMP;
          fe_pipe_sb_o.g_br_inv   = 1'b1;
        end else begin // s_is_spec_br_if_c
          fe_pipe_insn32_o            = {7'd0, REG_ZERO, eff_tos_r_c, 3'b001, 5'd0, mosaic_pkg::OP_BRANCH};
          fe_pipe_sb_o.cmp32          = 1'b1;
          fe_pipe_sb_o.g_br_kind      = GBR_CMP;
          fe_pipe_sb_o.g_br_use_fe_tgt= 1'b1;
        end
      end else if (fe_stream_step0_emit_c || fe_stream_stepn_emit_c) begin
        fe_pipe_valid_o       = 1'b1;
        fe_pipe_sb_o.cap_kind = seq_cap_pc_w ? FE_CAP_PC : (seq_cap_sh_w ? FE_CAP_SH : FE_CAP_NONE);
        fe_pipe_p1_valid_o    = seq_p1_v_w;
        fe_pipe_p1_insn32_o   = seq_p1_insn_w;
        fe_pipe_p1_sb_o       = seq_p1_sb_w;
      end else if (fe_stream_spill_emit_c) begin
        fe_pipe_valid_o          = 1'b1;
        fe_pipe_pc_o             = {g_pc_hi_q, op0_pc_c};
        fe_pipe_insn32_o         = rv_enc_i(12'd0, eff_push_r_c, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
        fe_pipe_sb_o             = '0;
        fe_pipe_sb_o.r1_bank     = BANK_WORK;
        fe_pipe_sb_o.r2_bank     = BANK_WORK;
        fe_pipe_sb_o.rd_bank     = BANK_WORK;
        fe_pipe_sb_o.cap_kind    = FE_CAP_SPILL;
      end else if ((fe_st_q == FE_STREAM_PP) && (pp_cnt_q != 4'd0)) begin
        fe_pipe_pc_o         = {g_pc_hi_q, cur_pc_q};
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
          fe_pipe_sb_o.cap_kind     = (spp_is_pc_pop_c && !spp_pc_use_ras_c) ? FE_CAP_PC : FE_CAP_NONE;
          fe_pipe_sb_o.guest_commit = (spp_after_mask_c == 9'd0) && !spp_need_wb_c && !spp_is_pc_pop_c;
          fe_pipe_insn32_o          = pp_is_push_q
                                    ? rv_enc_s(12'd0, pp_xreg_v, (pp_is_push_q && !pp_is_ldmstm_q) ? 5'd13 : REG_T1,
                                               3'b010, mosaic_pkg::OP_STORE)
                                    : rv_enc_i(12'd0, REG_T1, 3'b110,
                                               spp_pc_use_ras_c ? REG_T0 : (spp_is_pc_pop_c ? REG_ZERO : pp_xreg_v),
                                               mosaic_pkg::OP_LOAD);
        end else if (spp_ras_fin_c) begin
          // Hardware Guest RAS Return on POP {..., pc}: P0 checks REG_T0 == RAS top, P1 updates SP in parallel!
          fe_pipe_valid_o           = 1'b1;
          fe_pipe_insn32_o          = {7'd0, REG_ZERO, REG_T0, 3'b000, 5'd0, mosaic_pkg::OP_BRANCH};
          fe_pipe_sb_o.r1_bank      = BANK_WORK;
          fe_pipe_sb_o.cmp32        = 1'b1;
          fe_pipe_sb_o.imm_override = 1'b1;
          fe_pipe_sb_o.imm_val      = {32'd0, ras_exp_lr32_c};
          fe_pipe_sb_o.guest_commit = 1'b1;
          fe_pipe_sb_o.g_br_chk     = 1'b1;
          fe_pipe_sb_o.g_br_kind    = GBR_RAS;
          fe_pipe_sb_o.g_br_pred_tkn= 1'b1;
          fe_pipe_p1_valid_o        = 1'b1;
          fe_pipe_p1_insn32_o       = rv_enc_i(12'd0, REG_T1, 3'b000, pp_base_reg_q, mosaic_pkg::OP_IMM);
          fe_pipe_p1_sb_o.r1_bank   = BANK_WORK;
          fe_pipe_p1_sb_o.rd_bank   = BANK_GREG;
          fe_pipe_p1_sb_o.imm_override = 1'b1;
          fe_pipe_p1_sb_o.imm_val   = {26'd0, pp_cnt_q, 2'b00};
          fe_pipe_p1_sb_o.zext32    = 1'b1;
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
      end else if ((fe_st_q == FE_STREAM_CAP) && ras_pop_cap_pend_q) begin
        // Exact fallback capture after Guest RAS mispredict (r14 or REG_T0 -> FE_CAP_PC, 0 double-retire!)
        fe_pipe_valid_o       = 1'b1;
        fe_pipe_pc_o          = {g_pc_hi_q, cur_pc_q};
        fe_pipe_sb_o          = '0;
        fe_pipe_sb_o.r1_bank  = ras_is_pop_cap_q ? BANK_WORK : BANK_GREG;
        fe_pipe_sb_o.r2_bank  = BANK_WORK;
        fe_pipe_sb_o.rd_bank  = BANK_WORK;
        fe_pipe_sb_o.cap_kind = FE_CAP_PC;
        fe_pipe_insn32_o      = rv_enc_i(12'd0, ras_is_pop_cap_q ? REG_T0 : 5'd14, 3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
      end else if (fe_st_q == FE_STREAM_CALL_SETUP) begin
        // 2-Wide Call Frame Setup (P0 + P1 write callee frame locals in Banks 3..15, +0 BSRAMs!)
        fe_pipe_pc_o         = {g_pc_hi_q, cur_pc_q};
        fe_pipe_sb_o         = '0;
        fe_pipe_sb_o.r1_bank = BANK_WORK;
        fe_pipe_sb_o.r2_bank = BANK_WORK;
        fe_pipe_sb_o.rd_bank = 4'd3 + call_sp_q;
        if (cs_p0_2param_c) begin
          fe_pipe_valid_o        = 1'b1;
          fe_pipe_insn32_o       = rv_enc_i(12'd0, tos_r_c, 3'b000, cs_idx_q[4:0] - 5'd1, mosaic_pkg::OP_IMM);
          fe_pipe_p1_valid_o     = 1'b1;
          fe_pipe_p1_insn32_o    = rv_enc_i(12'd0, nos_r_c, 3'b000, cs_idx_q[4:0] - 5'd2, mosaic_pkg::OP_IMM);
          fe_pipe_p1_sb_o.r1_bank= BANK_WORK;
          fe_pipe_p1_sb_o.rd_bank= 4'd3 + call_sp_q;
        end else if (cs_p0_1p1z_c) begin
          fe_pipe_valid_o        = 1'b1;
          fe_pipe_insn32_o       = rv_enc_i(12'd0, (rat_cnt_q != 4'd0) ? tos_r_c : REG_ZERO, 3'b000, 5'd0, mosaic_pkg::OP_IMM);
          fe_pipe_p1_valid_o     = 1'b1;
          fe_pipe_p1_insn32_o    = rv_enc_i(12'd0, REG_ZERO, 3'b000, cs_n_params_q, mosaic_pkg::OP_IMM);
          fe_pipe_p1_sb_o.r1_bank= BANK_WORK;
          fe_pipe_p1_sb_o.rd_bank= 4'd3 + call_sp_q;
        end else if (cs_p0_1param_c) begin
          fe_pipe_valid_o        = 1'b1;
          fe_pipe_insn32_o       = rv_enc_i(12'd0, (rat_cnt_q != 4'd0) ? tos_r_c : REG_ZERO, 3'b000,
                                            cs_idx_q[4:0] - 5'd1, mosaic_pkg::OP_IMM);
        end else if (cs_p1_zero_c) begin
          fe_pipe_valid_o        = 1'b1;
          fe_pipe_insn32_o       = rv_enc_i(12'd0, REG_ZERO, 3'b000, cs_idx_q[4:0], mosaic_pkg::OP_IMM);
          if ((cs_idx_q + 6'd1) < cs_n_locals_q) begin
            fe_pipe_p1_valid_o     = 1'b1;
            fe_pipe_p1_insn32_o    = rv_enc_i(12'd0, REG_ZERO, 3'b000, cs_idx_q[4:0] + 5'd1, mosaic_pkg::OP_IMM);
            fe_pipe_p1_sb_o.r1_bank= BANK_WORK;
            fe_pipe_p1_sb_o.rd_bank= 4'd3 + call_sp_q;
          end
        end
      end else if ((fe_st_q == FE_STREAM_UNW) && sunw_need_uop_c) begin
        fe_pipe_valid_o      = 1'b1;
        fe_pipe_pc_o         = {g_pc_hi_q, cur_pc_q};
        fe_pipe_sb_o         = '0;
        fe_pipe_sb_o.r1_bank = BANK_WORK;
        fe_pipe_sb_o.r2_bank = BANK_WORK;
        fe_pipe_sb_o.rd_bank = BANK_WORK;
        fe_pipe_insn32_o     = rv_enc_i(12'd0, tos_r_c, 3'b000, {2'b10, sunw_dst_p_c}, mosaic_pkg::OP_IMM);
      end else if ((fe_st_q == FE_STREAM_RAT_FILL) && rat_fill_rd_q) begin
        fe_pipe_valid_o           = 1'b1;
        fe_pipe_pc_o              = {g_pc_hi_q, stream_pc_q};
        fe_pipe_sb_o              = '0;
        fe_pipe_sb_o.r1_bank      = BANK_WORK;
        fe_pipe_sb_o.r2_bank      = BANK_WORK;
        fe_pipe_sb_o.rd_bank      = BANK_WORK;
        fe_pipe_sb_o.imm_override = 1'b1;
        fe_pipe_sb_o.imm_val      = ost_rd_q;
        fe_pipe_insn32_o          = rv_enc_i(12'd0, REG_ZERO, 3'b000, fill_r_c, mosaic_pkg::OP_IMM);
      end
    end

    // Dedicated lightweight branch-target muxes (keeps 64 bits out of wide pair/3-op muxes!)
    fe_pipe_sb_o.g_br_tgt     = fe_stream_pair_emit_c
                              ? (iss_is_f1_if_c ? p2_if_tgt_c : p2_bcc_tgt_c)
                              : (s_is_ras_bx_c || ((fe_st_q == FE_STREAM_PP) && spp_ras_fin_c)) ? bpu_g_ras_top_i
                              : (s_is_spec_bcc_c ? greg_br_tgt_c : s_if_taken_tgt_c);
    fe_pipe_sb_o.g_br_next_pc = fe_stream_pair_emit_c ? p2_next_pc_c
                              : (s_is_ras_bx_c ? op0_pc_c : ((fe_st_q == FE_STREAM_PP) ? cur_pc_q : s_next_pc_c));
  end

  // FE_STREAM_BR Fast Branch Classification (zero-unwind loops, blocks & function-exit returns stay in FE_STREAM!)
  wire [7:0]  sbr_avail_c   = gcsp_q - frame_gcsp_base_q;
  wire [7:0]  sbr_idx_c     = gcsp_q - 8'd1 - gc_br_depth_q;
  wire [8:0]  sbr_tgt_osp_c = {1'b0, gcstk_rd_q[31:24]};
  wire        sbr_keep_c    = gcstk_rd_q[34];
  wire [31:0] sbr_tgt_pc_c  = chim_code_base_i[31:0] + {8'd0, gcstk_rd_q[23:0]};
  wire        sbr_fast_ok_c = gc_br_is_else_q ||
                              ((gc_br_depth_q < sbr_avail_c) &&
                               (!sbr_keep_c || (osp_total_c == (sbr_tgt_osp_c + 9'd1))));
  wire        sbr_fn_ret_c  = !gc_br_is_else_q && (gc_br_depth_q >= sbr_avail_c) && (call_sp_q != 4'd0);

  // In-Place UOC Aux32 Patch for Structured `br`/`else` (eliminates 2-cyc FE_STREAM_BR bubble on loops!)
  assign uoc_aux_patch_en_c  = BSRAM_UOC_EN && guest_active_i && !fe_pipe_abort_i && !uoc_flush_c && !uoc_scrub_busy_w &&
                               (fe_st_q == FE_STREAM_BR) && sbr_has_loc_q && sbr_fast_ok_c &&
                               (gc_br_is_else_q || (osp_total_c == (sbr_tgt_osp_c + {8'd0, sbr_keep_c})));
  assign uoc_aux_patch_idx_c = sbr_uoc_idx_q;
  assign uoc_aux_patch_way_c = sbr_uoc_way_q;
  assign uoc_aux_patch_dat_c = {1'b1, (gc_br_is_else_q ? 1'b0 : gcstk_rd_q[35]), 6'd0, gcstk_rd_q[23:0]};

  // Shared single-point next-head PC for consumed 1..3 ops (st0_consume_c is strictly <= 3!)
  wire [31:0] st0_next_head_c = (st0_consume_c == 3'd3) ? mwin_end_pc_c[2]
                              : (st0_consume_c == 3'd2) ? mwin_end_pc_c[1]
                              : mwin_end_pc_c[0];

  // Synchronous Next-Cycle BSRAM UOC Read & Decoupled Shared-BPU Lookup Drive (0 Bubbles!)
  always_comb begin : comb_uoc_rd
    uoc_rd_en_c      = 1'b0;
    uoc_rd_pc_c      = g_pc_q;
    fe_bpu_pred_en_o = 1'b0;
    fe_bpu_pred_pc_o = {g_pc_hi_q, g_pc_q};

    if (BSRAM_UOC_EN && nano_active_valid_o && guest_active_i && !fe_pipe_abort_i) begin
      if ((fe_st_q == FE_FETCH) && !irq_take_i && !wdt_exp_i) begin
        uoc_rd_en_c      = 1'b1;
        uoc_rd_pc_c      = g_pc_q;
        fe_bpu_pred_en_o = 1'b1;
        fe_bpu_pred_pc_o = {g_pc_hi_q, g_pc_q};
      end else if ((fe_st_q == FE_DISPATCH) && !uoc_scrub_busy_w && disp_cold_stream_c) begin
        // Direct gbuf_q[0] enqueue -> pre-lookup BPU for cur_pc_q without UOC R/W conflict!
        fe_bpu_pred_en_o = 1'b1;
        fe_bpu_pred_pc_o = {g_pc_hi_q, cur_pc_q};
      end else if ((fe_st_q == FE_WAIT_NANO) && nano_sent_q && !nano_trap_v_w && nano_emit_v_w &&
                   !nano_emit_is_cs_w && (nano_emit_cnt_w == 2'd0) && cold_pipe_live_q && !np_pipe_empty_i) begin
        // Non-draining cold pure NOP -> return directly to FE_STREAM!
        uoc_rd_en_c      = 1'b1;
        uoc_rd_pc_c      = nano_emit_next_gpc_w[31:0];
        fe_bpu_pred_en_o = 1'b1;
        fe_bpu_pred_pc_o = {g_pc_hi_q, nano_emit_next_gpc_w[31:0]};
      end else if (fe_st_q == FE_STREAM) begin
        if (g_ex_redir_i) begin
          if (!spec_head_c.is_ras_ret &&
              !(spec_head_c.is_br_if && g_ex_redir_taken_i && !spec_head_c.br_fast_ok)) begin
            uoc_rd_en_c      = 1'b1;
            uoc_rd_pc_c      = g_ex_redir_tgt_i[31:0];
            fe_bpu_pred_en_o = 1'b1;
            fe_bpu_pred_pc_o = {g_pc_hi_q, g_ex_redir_tgt_i[31:0]};
          end
        end else if (step_q != 4'd0) begin
          if (fe_pipe_ready_i && seq_uop_v_w && seq_is_last_w && !seq_cap_pc_w) begin
            uoc_rd_en_c      = 1'b1;
            uoc_rd_pc_c      = s_is_greg_bl_c ? greg_br_tgt_c : cur_next_pc_q;
            fe_bpu_pred_en_o = 1'b1;
            fe_bpu_pred_pc_o = {g_pc_hi_q, uoc_rd_pc_c};
          end
        end else if (op0_v_c && (spec_active_c || (!irq_take_i && !wdt_exp_i))) begin
          if (st0_redir_c) begin
            uoc_rd_en_c      = 1'b1;
            uoc_rd_pc_c      = st0_redir_pc_c;
            fe_bpu_pred_en_o = 1'b1;
            fe_bpu_pred_pc_o = {g_pc_hi_q, st0_redir_pc_c};
          end else if (!st0_leave_c) begin
            if (ASIC_PIPE_OPT) begin
              // Pipelined back-to-back UOC prefetch: sustains 2.0 ops/cyc steady-state while keeping mwin 100% pure-FF!
              if ((st0_next_gbuf_cnt_c <= 3'd2) && !uoc_miss_pend_q && !in_miss_now_c) begin
                uoc_rd_en_c = 1'b1;
                uoc_rd_pc_c = seq_fetch_pc_c;
              end
            end else if ((st0_rem_cnt_c <= 3'd1) && !uoc_miss_pend_q && !in_miss_now_c) begin
              uoc_rd_en_c = 1'b1;
              uoc_rd_pc_c = seq_fetch_pc_c;
            end
            if (st0_consume_c != 3'd0) begin
              fe_bpu_pred_en_o = 1'b1;
              fe_bpu_pred_pc_o = {g_pc_hi_q, st0_next_head_c};
            end
          end
        end else if (ASIC_PIPE_OPT && !op0_v_c && uoc_pend_q && (spec_active_c || (!irq_take_i && !wdt_exp_i))) begin
          // Pure-FF BPU re-lookup on the 1-cycle registered UOC fill into gbuf0_q (0 SRAM->BPU path!)
          // Plus immediate next-entry UOC prefetch into gbuf2..3_q for zero-bubble steady-state streaming!
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, g_pc_q};
          if (in_hit_c && !uoc_miss_pend_q) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = in_end_pc_c;
          end
        end
      end else if (fe_st_q == FE_STREAM_BR) begin
        if (sbr_fast_ok_c) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = sbr_tgt_pc_c;
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, sbr_tgt_pc_c};
        end else if (sbr_fn_ret_c && s_ret_1cyc_c) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = ret_rpc_c;
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, ret_rpc_c};
        end
      end else if (fe_st_q == FE_STREAM_PP) begin
        if ((pp_cnt_q == 4'd0) || (fe_pipe_ready_i && spp_done_now_c)) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = cur_next_pc_q;
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, cur_next_pc_q};
        end else if (fe_pipe_ready_i && spp_ras_fin_c) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = bpu_g_ras_top_i;
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, bpu_g_ras_top_i};
        end
      end else if ((fe_st_q == FE_STREAM_CAP) && !ras_pop_cap_pend_q && pipe_cap_v_i && (pipe_cap_kind_i == cap_mode_q)) begin
        if ((cap_mode_q == FE_CAP_PC) && !cap_is_sent_c && !cap_is_oob_c) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = cap_next_pc_c;
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, cap_next_pc_c};
        end else if ((cap_mode_q == FE_CAP_SPILL) && (rat_ret_st_q == FE_STREAM)) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = stream_pc_q;
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, stream_pc_q};
        end
      end else if ((fe_st_q == FE_STREAM_CALL_RD) && (!gcall_is_ind_q || gcall_phase_q)) begin
        if (ftbl_rd_q[45] && (call_sp_q < 4'd13) && (osp_total_c >= {4'd0, ftbl_rd_q[28:24]}) &&
            (ftbl_rd_q[28:24] == 5'd0) && (ftbl_rd_q[34:29] == 6'd0)) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = chim_code_base_i[31:0] + {8'd0, ftbl_rd_q[23:0]};
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, uoc_rd_pc_c};
        end
      end else if (fe_st_q == FE_STREAM_CALL_SETUP) begin
        if (cs_done_now_c) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = cs_tgt_pc_q;
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, cs_tgt_pc_q};
        end
      end else if (fe_st_q == FE_STREAM_UNW) begin
        if (!sunw_need_fill_c && (!sunw_need_uop_c || fe_pipe_ready_i)) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = unw_tgt_pc_q;
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, unw_tgt_pc_q};
        end
      end else if ((fe_st_q == FE_STREAM_RAT_FILL) && rat_fill_rd_q && fe_pipe_ready_i && (rat_ret_st_q == FE_STREAM)) begin
        uoc_rd_en_c      = 1'b1;
        uoc_rd_pc_c      = stream_pc_q;
        fe_bpu_pred_en_o = 1'b1;
        fe_bpu_pred_pc_o = {g_pc_hi_q, stream_pc_q};
      end
    end
  end

  // =========================================================================
  // 4. Unified Micro-Op Output Mux (All FE Helper Sequences -> Native RV64!)
  // =========================================================================
  always_comb begin : comb_fe_uop_mux
    logic [2:0] keep3_v;
    logic [2:0] base_p_v, dst_p_v;

    keep3_v                = 3'd0;
    base_p_v               = 3'd0;
    dst_p_v                = 3'd0;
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

        default: ;
      endcase
    end
  end

  // =========================================================================
  // 5. BSRAM Table Port Steering & Synchronous 1R1W Arrays
  // =========================================================================
  always_comb begin : comb_uoc_wr
    uoc_wr_can_c     = 1'b0;
    uoc_wr_len_c     = cur_glen_q;
    uoc_wr_aux32_c   = 32'd0;
    uoc_wr_sext64_c  = 1'b0;
    uoc_wr_is_v128_c = cur_nano_is_v128_q;
    if (BSRAM_UOC_EN) begin
      if (cf_uoc_fill_q) begin
        uoc_wr_can_c   = 1'b1;
        uoc_wr_len_c   = 4'd2;
        uoc_wr_aux32_c = cf_uoc_aux_q;
      end else if ((fe_st_q == FE_DISPATCH) && !cur_from_uoc_q && c0_valid_c) begin
        if ((c0_f3_c == 3'd0) || (c0_f3_c == 3'd4)) begin
          uoc_wr_can_c = 1'b1;
        end else if ((c0_f3_c == 3'd1) && cur_ir_q[26]) begin
          // Generic 4-byte raw little-endian literal push (`len = 5` bytes)
          uoc_wr_can_c    = 1'b1;
          uoc_wr_len_c    = 4'd5;
          uoc_wr_aux32_c  = guest_bytes_q[39:8];
          uoc_wr_sext64_c = 1'b0;
        end else if ((c0_f3_c == 3'd1) && !leb64_cont_c) begin
          uoc_wr_can_c    = 1'b1;
          uoc_wr_len_c    = 4'd1 + leb_shared_c[67:64];
          uoc_wr_aux32_c  = leb_shared_c[31:0];
          uoc_wr_sext64_c = cur_ir_q[25] && (leb_shared_c[63:32] == {32{leb_shared_c[31]}});
          if (cur_ir_q[25] && (leb_shared_c[63:32] != {32{leb_shared_c[31]}})) uoc_wr_can_c = 1'b0;
        end else if (c0_f3_c == 3'd2) begin
          uoc_wr_can_c   = 1'b1;
          uoc_wr_len_c   = ((c0_sub_c[2:0] == 3'd4) || (c0_sub_c[2:0] == 3'd5)) ? (4'd1 + leb_shared_c[67:64]) : cur_glen_q;
          uoc_wr_aux32_c = leb_shared_c[31:0];
        end else if (c0_f3_c == 3'd3) begin
          uoc_wr_can_c   = 1'b1;
          uoc_wr_len_c   = 4'd2 + leb_shared_c[67:64];
          uoc_wr_aux32_c = leb_shared_c[31:0];
        end else if ((c0_f3_c == 3'd5) && ((c0_sub_c == 5'd1) || (c0_sub_c == 5'd3) || (c0_sub_c == 5'd4) ||
                                            (c0_sub_c == 5'd5) || (c0_sub_c == 5'd6) || (c0_sub_c == 5'd7) ||
                                            (c0_sub_c == 5'd8) || (c0_sub_c == 5'd9) || (c0_sub_c == 5'd10))) begin
          uoc_wr_can_c   = 1'b1;
          uoc_wr_len_c   = (c0_sub_c == 5'd9)  ? (4'd1 + leb_shared_c[67:64])
                         : (c0_sub_c == 5'd10) ? (4'd2 + leb_shared_c[67:64]) : cur_glen_q;
          // Cold br/else MUST initialize aux32=0 so cached-target valid bit [31] starts clean 0!
          uoc_wr_aux32_c = ((c0_sub_c == 5'd3) || (c0_sub_c == 5'd5)) ? 32'd0 : leb_shared_c[31:0];
        end else if (c0_f3_c == 3'd6) begin
          uoc_wr_can_c   = 1'b1;
          uoc_wr_aux32_c = guest_bytes_q[31:0];
        end
      end
    end
  end
  assign uoc_wr_en_c = uoc_wr_can_c && (cf_uoc_fill_q || !cold_pipe_live_q || np_pipe_empty_i || disp_cold_stream_c);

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
      end else if ((fe_st_q == FE_STREAM_CAP) && !ras_pop_cap_pend_q && (cap_mode_q == FE_CAP_SPILL) &&
                   pipe_cap_v_i && (pipe_cap_kind_i == FE_CAP_SPILL)) begin
        ost_we_c    = 1'b1;
        ost_waddr_c = osp_mem_q[7:0];
        ost_wdata_c = pipe_cap_data_i;
      end
      if ((fe_st_q == FE_RAT_FILL) && !rat_fill_rd_q && (osp_mem_q != 9'd0)) begin
        ost_re_c    = 1'b1;
        ost_raddr_c = osp_mem_q[7:0] - 8'd1;
      end else if ((fe_st_q == FE_STREAM) && (step_q == 4'd0) && op0_v_c && !irq_take_i && !wdt_exp_i &&
                   !spec_active_c && !g_ex_redir_i && !elide0_c && !iss_valid_c && s_need_rat_fill_c) begin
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

      // GCStk / FTBL / ITBL reads & writes (FE_STREAM 2-deep spec + Slot-0 elision + 3-op + slow FE_DISPATCH!)
      if (fe_stream_step0_base_c) begin
        if (elide0_c && (m0_is_blk_c || m0_is_loop_c)) begin
          gcstk_we_c    = 1'b1;
          gcstk_waddr_c = gcsp_q[6:0];
          gcstk_wdata_c = m0_is_blk_c
                        ? {1'b0, mwin_c[0].aux32[24], 2'd0, osp_total_c[7:0], mwin_c[0].aux32[23:0]}
                        : {1'b1, 1'b0, 2'd0, osp_total_c[7:0], m0_coff_c + 24'd2};
        end else if (fe_stream_pair_emit_c && iss_is_f1_br_if_c && fe_pipe_ready_i) begin
          gcstk_re_c    = 1'b1;
          gcstk_raddr_c = (gcsp_q > (frame_gcsp_base_q + op1_c.ir[27:20]))
                        ? (gcsp_q[6:0] - 7'd1 - op1_c.ir[26:20]) : 7'd0;
        end else if (fe_stream_pair_emit_c && iss_is_f1_if_c && fe_pipe_ready_i) begin
          gcstk_we_c    = 1'b1;
          gcstk_waddr_c = gcsp_q[6:0];
          gcstk_wdata_c = {1'b0, op1_c.msz[0], 2'd0, (eff_osp_tot_c[7:0] - {4'd0, iss_f1_pop_c}), 8'd0, op1_c.aux32[15:0]};
        end else if (fe_stream_spec_br_c && s_is_spec_br_if_c && fe_pipe_ready_i) begin
          gcstk_re_c    = 1'b1;
          gcstk_raddr_c = (gcsp_q > (frame_gcsp_base_q + op0_c.ir[27:20]))
                        ? (gcsp_q[6:0] - 7'd1 - op0_c.ir[26:20]) : 7'd0;
        end else if (fe_stream_spec_br_c && s_is_spec_if_c && fe_pipe_ready_i) begin
          gcstk_we_c    = 1'b1;
          gcstk_waddr_c = gcsp_q[6:0];
          gcstk_wdata_c = {1'b0, op0_c.msz[0], 2'd0, (osp_total_c[7:0] - 8'd1), 8'd0, op0_c.aux32[15:0]};
        end else if (!spec_active_c && !elide0_c && !iss_valid_c && !s_is_spec_br_c) begin
          if (s_is_block_c) begin
            gcstk_we_c    = 1'b1;
            gcstk_waddr_c = gcsp_q[6:0];
            gcstk_wdata_c = {1'b0, op0_c.aux32[24], 2'd0, osp_total_c[7:0], op0_c.aux32[23:0]};
          end else if (s_is_if_c && !tos_wait_c && s_if_push_gc_c) begin
            gcstk_we_c    = 1'b1;
            gcstk_waddr_c = gcsp_q[6:0];
            gcstk_wdata_c = {1'b0, op0_c.msz[0], 2'd0, (osp_total_c[7:0] - 8'd1), 8'd0, op0_c.aux32[15:0]};
          end else if (s_is_loop_c) begin
            gcstk_we_c    = 1'b1;
            gcstk_waddr_c = gcsp_q[6:0];
            gcstk_wdata_c = {1'b1, 1'b0, 2'd0, osp_total_c[7:0], s_coff_c + 24'd2};
          end else if (s_is_else_c && !s_br_cached_ok_c) begin
            gcstk_re_c    = 1'b1;
            gcstk_raddr_c = (gcsp_q > frame_gcsp_base_q) ? (gcsp_q[6:0] - 7'd1) : 7'd0;
          end else if (s_is_br_c && !s_br_cached_ok_c) begin
            gcstk_re_c    = 1'b1;
            gcstk_raddr_c = (gcsp_q > (frame_gcsp_base_q + op0_c.ir[27:20]))
                          ? (gcsp_q[6:0] - 7'd1 - op0_c.ir[26:20]) : 7'd0;
          end else if (s_is_call_c) begin
            ftbl_re_c    = 1'b1;
            ftbl_raddr_c = op0_c.aux32[6:0];
          end else if (s_is_call_ind_c && !tos_wait_c) begin
            itbl_re_c    = 1'b1;
            itbl_raddr_c = live_tos32_c[5:0];
          end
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
      end else if ((fe_st_q == FE_STREAM_BRTBL) && g_wb_sent_q && g_wb_ack_i && !g_wb_err_i) begin
        br_d_v = gcall_phase_q ? g_wb_dat_i[{g_wb_adr_q[2:0], 3'b000} +: 8] : g_wb_dat_i[47:40];
        if (gcall_phase_q || (gcall_tidx_q >= {16'd0, g_wb_dat_i[39:24]})) begin
          gcstk_re_c    = 1'b1;
          gcstk_raddr_c = (gcsp_q > (frame_gcsp_base_q + br_d_v))
                        ? (gcsp_q[6:0] - 7'd1 - br_d_v[6:0]) : 7'd0;
        end
      end
    end
  end

  // Generic Guest Scalar FP32 Micro-Op Request Builder (`R01 == 0`, shared Lane 0 & DivSqrt!)
  wire sfp_is_ds_c = (cur_ir_q[24:20] == 5'd28) || (cur_ir_q[24:20] == 5'd29);
  always_comb begin : comb_fe_sfp_req
    fe_sca0_req_o = '0;
    fe_scad_req_o = '0;
    if ((fe_st_q == FE_WAIT_VPU) && sfp_mode_q && !sfp_sent_q) begin
      if (sfp_is_ds_c) begin
        fe_scad_req_o.valid    = 1'b1;
        fe_scad_req_o.is_sqrt  = cur_ir_q[20]; // 28=FDIV (0), 29=FSQRT (1)
        fe_scad_req_o.fmt      = FP_FMT_S;
        fe_scad_req_o.rm       = 3'd0;
        fe_scad_req_o.a        = sfp_a_q;
        fe_scad_req_o.b        = sfp_b_q;
        fe_scad_req_o.rd       = 5'd0;
        fe_scad_req_o.is_guest = 1'b1;
      end else begin
        fe_sca0_req_o.valid      = 1'b1;
        fe_sca0_req_o.op         = cur_ir_q[24:20];
        fe_sca0_req_o.src_fmt    = FP_FMT_S;
        fe_sca0_req_o.dst_fmt    = FP_FMT_S;
        fe_sca0_req_o.rm         = (cur_ir_q[24:20] == FOP_CVT_FI) ? 3'd1 : 3'd0;
        fe_sca0_req_o.a          = sfp_a_q;
        fe_sca0_req_o.b          = sfp_b_q;
        fe_sca0_req_o.c          = 32'd0;
        fe_sca0_req_o.int_a      = cur_ir_q[26] ? {{32{sfp_a_q[31]}}, sfp_a_q} : {32'd0, sfp_a_q};
        fe_sca0_req_o.cvt_is64   = 1'b0;
        fe_sca0_req_o.cvt_signed = cur_ir_q[26];
        fe_sca0_req_o.rd         = 5'd0;
        fe_sca0_req_o.dst_fp     = 1'b0;
        fe_sca0_req_o.mod_fs     = 1'b0;
        fe_sca0_req_o.is_guest   = 1'b1;
      end
    end
  end

  // 55nm ICsprout55 Hard-SRAM instances for ostack (256x64), gcstk (128x36), ftbl (128x46), vsubop (256x16)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] gcstk_rd64_w, ftbl_rd64_w;
  logic [31:0] vsub_rd32_w;
  /* verilator lint_on UNUSEDSIGNAL */

  ics55_sram_1rw_256x64_hold u_ostack_sram (
      .clk_i   (clk_i),
      .rst_i   (rst_i),
      .we_i    (ost_we_c && !sram_sleep_en_c),
      .waddr_i (ost_waddr_c),
      .wdata_i (ost_wdata_c),
      .re_i    (ost_re_c && !sram_sleep_en_c),
      .raddr_i (ost_raddr_c),
      .rdata_o (ost_rd_q)
  );

  ics55_sram_1rw_128x64_hold u_gcstk_sram (
      .clk_i   (clk_i),
      .rst_i   (rst_i),
      .we_i    (gcstk_we_c && !sram_sleep_en_c),
      .waddr_i (gcstk_waddr_c),
      .wdata_i ({28'd0, gcstk_wdata_c}),
      .re_i    (gcstk_re_c && !sram_sleep_en_c),
      .raddr_i (gcstk_raddr_c),
      .rdata_o (gcstk_rd64_w)
  );
  assign gcstk_rd_q = gcstk_rd64_w[35:0];

  ics55_sram_1rw_128x64_hold u_ftbl_sram (
      .clk_i   (clk_i),
      .rst_i   (rst_i),
      .we_i    (ftbl_we_c),
      .waddr_i (ftbl_waddr_c),
      .wdata_i ({18'd0, ftbl_wdata_c}),
      .re_i    (ftbl_re_c && !sram_sleep_en_c),
      .raddr_i (ftbl_raddr_c),
      .rdata_o (ftbl_rd64_w)
  );
  assign ftbl_rd_q = ftbl_rd64_w[45:0];

  always_ff @(posedge clk_i) begin : ff_bsram_itbl
    if (itbl_we_c)                      itbl_mem[itbl_waddr_c] <= itbl_wdata_c;
    if (itbl_re_c && !sram_sleep_en_c)  itbl_rd_q              <= itbl_mem[itbl_raddr_c];
  end

  wire vsub_we_c = host_csr_wr_en_i && (host_csr_addr_i == CSR_CHIM_VSUB_CFG);
  wire vsub_re_c = (fe_st_q == FE_DISPATCH) && c0_valid_c && (c0_f3_c == 3'd7);
  ics55_sram_1rw_256x32_lp_hold u_vsubop_sram (
      .clk_i     (clk_i),
      .rst_i     (rst_i),
      .we_i      (vsub_we_c),
      .wbit_en_i (32'h0000_FFFF),
      .waddr_i   (host_csr_wdata_i[23:16]),
      .wdata_i   ({16'd0, host_csr_wdata_i[15:0]}),
      .re_i      (vsub_re_c && !sram_sleep_en_c),
      .raddr_i   (leb_shared_c[7:0]),
      .rdata_o   (vsub_rd32_w)
  );
  assign vsub_rd_q = vsub_rd32_w[15:0];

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
  assign g_wb_req_o = ((fe_st_q == FE_CF_RD) || (fe_st_q == FE_STREAM_BRTBL) || (fe_st_q == FE_LEB64)) && !g_wb_sent_q;
  assign g_wb_we_o  = 1'b0;
  assign g_wb_adr_o = {g_pc_hi_q, g_wb_adr_q[31:3], 3'b000};
  assign g_wb_dat_o = 64'd0;
  assign g_wb_sel_o = 8'hFF;

  // =========================================================================
  // 7. Main Pure-Frontend Sequencer State Machine
  // =========================================================================
  assign g_lookup_pc_o    = {g_pc_hi_q, g_pc_q};
  assign g_arch_pc_o      = {g_pc_hi_q, g_pc_q};
  assign bsram_uoc_hits_o = bsram_uoc_hits_q;
  assign gcstk_ops_o      = gcstk_ops_q;
  assign g_osp_o          = osp_total_c;
  assign g_gcsp_o         = gcsp_q;
  assign g_itbl_len_o     = itbl_len_q;
  assign g_greg_flags_o   = nzcv_q;
  assign g_vsp_o          = vsp_q;
  assign g_cf_valid_o     = 16'd0;

  wire [63:0] grow_new_lim_c = chim_linmem_lim_i + {16'd0, backend_res_i[31:0], 16'd0};

  // Shared 2-Deep Speculative Checkpoint FIFO Push / Pop Qualifiers (handles simultaneous push + pop!)
  wire spec_push_stream_c = guest_active_i && !fe_pipe_abort_i && (fe_st_q == FE_STREAM) && !g_ex_redir_i &&
                            (step_q == 4'd0) && fe_pipe_ready_i &&
                            ((fe_stream_pair_emit_c && iss_is_spec_br_c) || fe_stream_spec_br_c);
  wire spec_push_pp_c     = guest_active_i && !fe_pipe_abort_i && (fe_st_q == FE_STREAM_PP) &&
                            (pp_cnt_q != 4'd0) && spp_ras_fin_c && fe_pipe_ready_i;
  wire spec_push_any_c    = spec_push_stream_c || spec_push_pp_c;
  wire spec_pop_ok_c      = guest_active_i && !fe_pipe_abort_i && g_ex_br_ok_i && !g_ex_redir_i && spec_active_c;

  always_ff @(posedge clk_i) begin : ff_chimera_fe
    if (rst_i) begin
      fe_st_q             <= FE_IDLE;
      rat_ret_st_q        <= FE_DISPATCH;
      drain_next_st_q     <= FE_FETCH;
      for (int k = 0; k < 8; k = k + 1) rat_snoop_q[k] <= 32'd0;
      tos_act_q           <= 4'd0;
      g_pc_hi_q           <= 32'd0;
      g_pc_q              <= 32'd0;
      cur_pc_q            <= 32'd0;
      cur_next_pc_q       <= 32'd0;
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

      gbuf0_q               <= '0;
      gbuf1_q               <= '0;
      gbuf2_q               <= '0;
      gbuf3_q               <= '0;
      gbuf_cnt_q            <= 3'd0;
      pair_wr_en_q          <= 1'b0;
      pair_wr_idx_q         <= 10'd0;
      pair_wr_way_q         <= 1'b0;
      pair_wr_ir_q          <= 32'd0;
      pair_wr_len_q         <= 4'd0;
      pair_wr_aux32_q       <= 32'd0;
      pair_wr_sext64_q      <= 1'b0;
      pair_wr_msz0_q        <= 1'b0;
      pair_wr_is_mem_q      <= 1'b0;
      fetch_pc_q            <= 32'd0;
      uoc_pend_q            <= 1'b0;
      uoc_pend_pc_q         <= 32'd0;
      uoc_pend_cold_q       <= 1'b0;
      uoc_miss_pend_q       <= 1'b0;
      uoc_miss_pc_q         <= 32'd0;
      cold_pipe_live_q      <= 1'b0;
      br_loc_v_q            <= 1'b0;
      br_loc_way_q          <= 1'b0;
      br_loc_pc_q           <= 16'd0;
      br_loc_idx_q          <= 10'd0;
      bt_v_q                <= 16'd0;
      sbr_from_bt_q         <= 1'b0;

      spec0_q               <= '0;
      spec1_q               <= '0;
      spec_head_q           <= 1'b0;
      spec_tail_q           <= 1'b0;
      spec_cnt_q            <= 2'd0;
      spec_br_gc_rd_pend_q  <= 1'b0;
      spec_br_gc_rd_slot_q  <= 1'b0;
      sbr_already_retired_q <= 1'b0;
      sbr_has_loc_q         <= 1'b0;
      sbr_uoc_idx_q         <= 10'd0;
      sbr_uoc_way_q         <= 1'b0;
      ras_force_cap_q       <= 1'b0;
      ras_cap_retired_q     <= 1'b0;
      ras_pop_cap_pend_q    <= 1'b0;
      ras_is_pop_cap_q      <= 1'b0;
      pp_ras_pc_q           <= 1'b0;
      prev_uoc_v_q          <= 1'b0;
      prev_uoc_idx_q        <= 10'd0;
      prev_uoc_way_q        <= 1'b0;
      prev_uoc_next_pc_q    <= 32'd0;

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
      sfp_a_q             <= 32'd0;
      sfp_b_q             <= 32'd0;
      sfp_sent_q          <= 1'b0;
      sfp_mode_q          <= 1'b0;
      cs_n_params_q       <= 5'd0;
      cs_n_locals_q       <= 6'd0;
      cs_idx_q            <= 6'd0;
      cs_phase_q          <= 2'd0;
      cs_tgt_pc_q         <= 32'd0;
      unw_tgt_osp_q       <= 9'd0;
      unw_keep_q          <= 1'b0;
      unw_tgt_pc_q        <= 32'd0;

      pp_is_push_q        <= 1'b0;
      pp_is_ldmstm_q      <= 1'b0;
      pp_did_init_q       <= 1'b0;
      pp_did_pc_q         <= 1'b0;
      pp_base_reg_q       <= 5'd13;
      pp_extra_reg_q      <= 4'd0;
      pp_k_q              <= 4'd0;
      pp_cnt_q            <= 4'd0;
      pp_mask_q           <= 9'd0;
      pp_rem_mask_q       <= 9'd0;
      cap_mode_q          <= FE_CAP_NONE;
      cold_replay_q       <= 1'b0;

      leb64_acc_q         <= 64'd0;
      leb64_idx_q         <= 3'd0;
      g_wb_sent_q         <= 1'b0;
      g_wb_adr_q          <= 32'd0;

      prev_decode_epoch_q <= 8'd0;
      bsram_uoc_hits_q    <= 64'd0;
      gcstk_ops_q         <= 64'd0;

      g_ibuf_refill_start_o <= 1'b0;
      fe_vmem_req_o         <= '0;
      g_retire_inc_q        <= 1'b0;
      g_retire_inc2_q       <= 1'b0;
      g_vpu_ops_inc_o       <= 1'b0;
      g_vpu_flags_we_o      <= 1'b0;
      g_vpu_fflags_o        <= 5'd0;
      g_vpu_vxsat_o         <= 1'b0;
      g_linmem_grow_we_o    <= 1'b0;
      g_linmem_grow_lim_o   <= 64'd0;
      g_trap_req_o.valid           <= 1'b0;
      g_trap_req_o.save_guest_mode <= 1'b0;
      g_trap_req_o.clear_wdt       <= 1'b0;
      g_trap_req_o.set_oob_seen    <= 1'b0;
      g_trap_req_o.set_wdt_seen    <= 1'b0;
      g_trap_req_o.set_ret_seen    <= 1'b0;
      g_trap_req_o.set_last_trap   <= 1'b0;
    end else begin
      // Single-cycle pulse defaults
      g_ibuf_refill_start_o <= 1'b0;
      fe_vmem_req_o.valid   <= 1'b0;
      g_retire_inc_q        <= 1'b0;
      g_retire_inc2_q       <= 1'b0;
      g_vpu_ops_inc_o       <= 1'b0;
      g_vpu_flags_we_o      <= 1'b0;
      g_linmem_grow_we_o    <= 1'b0;
      g_trap_req_o.valid           <= 1'b0;
      g_trap_req_o.save_guest_mode <= 1'b0;
      g_trap_req_o.clear_wdt       <= 1'b0;
      g_trap_req_o.set_oob_seen    <= 1'b0;
      g_trap_req_o.set_wdt_seen    <= 1'b0;
      g_trap_req_o.set_ret_seen    <= 1'b0;
      g_trap_req_o.set_last_trap   <= 1'b0;
      cf_uoc_fill_q         <= 1'b0;
      prev_decode_epoch_q   <= nano_decode_epoch_o;

      // Universal synchronous UOC lookup tracker (matches u_bsram_uoc.rd_en_i 1:1!)
      uoc_pend_q <= uoc_rd_en_c;
      if (uoc_rd_en_c) begin
        uoc_pend_pc_q   <= uoc_rd_pc_c;
        uoc_pend_cold_q <= (fe_st_q == FE_FETCH) ? cold_replay_q : 1'b0;
      end
      if (ASIC_PIPE_OPT) begin
        pair_wr_en_q <= pair_wr_en_c && !(op0_v_c && (st0_redir_c || st0_leave_c));
        if (pair_wr_en_c) begin
          pair_wr_idx_q    <= prev_uoc_idx_q;
          pair_wr_way_q    <= prev_uoc_way_q;
          pair_wr_ir_q     <= uoc_rd_ir_w;
          pair_wr_len_q    <= uoc_rd_len_w;
          pair_wr_aux32_q  <= uoc_rd_aux64_w[31:0];
          pair_wr_sext64_q <= uoc_rd_aux64_w[63];
          pair_wr_msz0_q   <= uoc_rd_msz_w[0];
          pair_wr_is_mem_q <= uoc_rd_is_mem_w;
        end
      end
      if (cold_pipe_live_q && np_pipe_empty_i) begin
        cold_pipe_live_q <= 1'b0;
      end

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
        tos_ptr_q             <= 3'd0;
        rat_cnt_q             <= 4'd0;
        osp_mem_q             <= 9'd0;
        call_sp_q             <= 4'd0;
        gcsp_q                <= 8'd0;
        frame_gcsp_base_q     <= 8'd0;
        nzcv_q                <= 4'd0;
        vsp_q                 <= 5'd0;
        gbuf_cnt_q            <= 3'd0;
        pair_wr_en_q          <= 1'b0;
        uoc_pend_q            <= 1'b0;
        uoc_miss_pend_q       <= 1'b0;
        cold_pipe_live_q      <= 1'b0;
        spec_cnt_q            <= 2'd0;
        spec_head_q           <= 1'b0;
        spec_tail_q           <= 1'b0;
        spec_br_gc_rd_pend_q  <= 1'b0;
        sbr_already_retired_q <= 1'b0;
        sbr_has_loc_q         <= 1'b0;
        sbr_from_bt_q         <= 1'b0;
        br_loc_v_q            <= 1'b0;
        bt_v_q                <= 16'd0;
        ras_force_cap_q       <= 1'b0;
        ras_cap_retired_q     <= 1'b0;
        ras_pop_cap_pend_q    <= 1'b0;
        ras_is_pop_cap_q      <= 1'b0;
        pp_ras_pc_q           <= 1'b0;
        prev_uoc_v_q          <= 1'b0;
        pair_wr_en_q          <= 1'b0;
        for (int k = 0; k < 8; k = k + 1) rat_snoop_q[k] <= 32'd0;
      end
      if (uoc_flush_c) begin
        prev_uoc_v_q <= 1'b0;
        pair_wr_en_q <= 1'b0;
        br_loc_v_q   <= 1'b0;
        bt_v_q       <= 16'd0;
      end

      // Direct EX P0/P1 ALU & MEM MUL -> FE NZCV update + Pure-FF In-Order RF_WB Stack-RAT Shadow Snoop!
      if (mem_mul_nz_i[2] || (ex_nzcv_mask_i != 4'd0)) begin
        nzcv_q <= live_nzcv_c;
      end
      if (rf_wb_snoop_v_i) begin
        rat_snoop_q[rf_wb_snoop_slot_i] <= rf_wb_snoop_dat_i;
      end
      if (rf_wb_p1_snoop_v_i) begin
        rat_snoop_q[rf_wb_p1_snoop_slot_i] <= rf_wb_p1_snoop_dat_i;
      end

      // Capture GCStk target & fast-path check 1 cycle after speculative br_if / F1 emit (pure FFs into EX!)
      if (spec_br_gc_rd_pend_q) begin
        logic [7:0]  sp_avail_v, sp_idx_v, sp_new_gcsp_v;
        logic [8:0]  sp_tgt_osp_v;
        logic [31:0] sp_tgt_v;
        logic        sp_keep_v, sp_fast_v;
        sp_avail_v    = gcsp_q - frame_gcsp_base_q;
        sp_idx_v      = gcsp_q - 8'd1 - spec_gc_depth_c;
        sp_tgt_osp_v  = {1'b0, gcstk_rd_q[31:24]};
        sp_keep_v     = gcstk_rd_q[34];
        sp_fast_v     = (spec_gc_depth_c < sp_avail_v) &&
                        (sp_keep_v ? (spec_gc_osp_c == (sp_tgt_osp_v + 9'd1))
                                   : (spec_gc_osp_c == sp_tgt_osp_v));
        sp_tgt_v      = (spec_gc_depth_c < sp_avail_v)
                      ? (chim_code_base_i[31:0] + {8'd0, gcstk_rd_q[23:0]})
                      : ret_rpc_c;
        sp_new_gcsp_v = gcstk_rd_q[35] ? (sp_idx_v + 8'd1) : sp_idx_v;
        spec_br_gc_rd_pend_q <= 1'b0;
        if (spec_br_gc_rd_slot_q) begin
          spec1_q.br_taken_tgt  <= sp_tgt_v;
          spec1_q.br_new_gcsp   <= sp_new_gcsp_v;
          spec1_q.br_fast_ok    <= sp_fast_v;
          spec1_q.force_mispred <= !sp_fast_v;
        end else begin
          spec0_q.br_taken_tgt  <= sp_tgt_v;
          spec0_q.br_new_gcsp   <= sp_new_gcsp_v;
          spec0_q.br_fast_ok    <= sp_fast_v;
          spec0_q.force_mispred <= !sp_fast_v;
        end
      end

      // Authoritative EX-Stage Correct Speculative Guest Branch Resolution + 2-Deep FIFO Pointer Advance!
      if (spec_pop_ok_c || spec_push_any_c) begin
        spec_cnt_q <= spec_cnt_q + {1'b0, spec_push_any_c} - {1'b0, spec_pop_ok_c};
      end
      if (spec_pop_ok_c) begin
        spec_head_q <= ~spec_head_q;
        if (spec_head_c.is_br_if) begin
          gcstk_ops_q <= gcstk_ops_q + 64'd1;
          if (spec_head_c.pred_tkn) gcsp_q <= spec_head_c.br_new_gcsp;
        end else if (spec_head_c.is_if) begin
          gcstk_ops_q <= gcstk_ops_q + 64'd1;
        end
      end
      if (spec_push_any_c) begin
        spec_tail_q <= ~spec_tail_q;
      end

      if (fe_uop_valid_o && !uop_issued_q) uop_issued_q <= 1'b1;

      if (guest_enter_i) begin
        g_pc_hi_q             <= enter_pc_i[63:32];
        g_pc_q                <= enter_pc_i[31:0];
        fetch_pc_q            <= enter_pc_i[31:0];
        step_q                <= 4'd0;
        uop_issued_q          <= 1'b0;
        cold_replay_q         <= 1'b0;
        gbuf_cnt_q            <= 3'd0;
        pair_wr_en_q          <= 1'b0;
        uoc_pend_q            <= 1'b0;
        uoc_miss_pend_q       <= 1'b0;
        cold_pipe_live_q      <= 1'b0;
        spec_cnt_q            <= 2'd0;
        spec_head_q           <= 1'b0;
        spec_tail_q           <= 1'b0;
        spec_br_gc_rd_pend_q  <= 1'b0;
        sbr_already_retired_q <= 1'b0;
        sbr_has_loc_q         <= 1'b0;
        sbr_from_bt_q         <= 1'b0;
        br_loc_v_q            <= 1'b0;
        ras_force_cap_q       <= 1'b0;
        ras_cap_retired_q     <= 1'b0;
        ras_pop_cap_pend_q    <= 1'b0;
        ras_is_pop_cap_q      <= 1'b0;
        pp_ras_pc_q           <= 1'b0;
        prev_uoc_v_q          <= 1'b0;
        fe_st_q               <= FE_FETCH;
      end else if (!guest_active_i || fe_pipe_abort_i) begin
        fe_st_q               <= FE_IDLE;
        step_q                <= 4'd0;
        uop_issued_q          <= 1'b0;
        cold_replay_q         <= 1'b0;
        gbuf_cnt_q            <= 3'd0;
        pair_wr_en_q          <= 1'b0;
        uoc_pend_q            <= 1'b0;
        uoc_miss_pend_q       <= 1'b0;
        cold_pipe_live_q      <= 1'b0;
        spec_cnt_q            <= 2'd0;
        spec_head_q           <= 1'b0;
        spec_tail_q           <= 1'b0;
        spec_br_gc_rd_pend_q  <= 1'b0;
        sbr_already_retired_q <= 1'b0;
        sbr_has_loc_q         <= 1'b0;
        sbr_from_bt_q         <= 1'b0;
        br_loc_v_q            <= 1'b0;
        ras_force_cap_q       <= 1'b0;
        ras_cap_retired_q     <= 1'b0;
        ras_pop_cap_pend_q    <= 1'b0;
        ras_is_pop_cap_q      <= 1'b0;
        pp_ras_pc_q           <= 1'b0;
        prev_uoc_v_q          <= 1'b0;
      end else unique case (fe_st_q)
        FE_IDLE: ;

        // ---- 1. Exact Guest Macro Boundary: Check IRQ/WDT, Enter Pipelined FE_STREAM, or IBUF ----
        FE_FETCH: begin
          uop_issued_q     <= 1'b0;
          step_q           <= 4'd0;
          imm_fn_ov_q      <= 2'd0;
          cold_pipe_live_q <= 1'b0;
          if (irq_take_i) begin
            g_trap_req_o.valid           <= 1'b1;
            g_trap_req_o.save_guest_mode <= 1'b1;
            g_trap_req_o.epc             <= {g_pc_hi_q, g_pc_q};
            g_trap_req_o.cause           <= irq_cause_i;
            g_trap_req_o.tval            <= 64'd0;
            fe_st_q                      <= FE_IDLE;
          end else if (wdt_exp_i) begin
            g_trap_req_o.valid         <= 1'b1;
            g_trap_req_o.clear_wdt     <= 1'b1;
            g_trap_req_o.set_wdt_seen  <= 1'b1;
            g_trap_req_o.set_last_trap <= 1'b1;
            g_trap_req_o.last_trap     <= 8'd26;
            g_trap_req_o.epc           <= {g_pc_hi_q, g_pc_q};
            g_trap_req_o.cause         <= EXC_CHIM_WDT;
            g_trap_req_o.tval          <= {g_pc_hi_q, g_pc_q};
            fe_st_q                    <= FE_IDLE;
          end else if (BSRAM_UOC_EN && nano_active_valid_o) begin
            cur_pc_q        <= g_pc_q;
            fetch_pc_q      <= g_pc_q;
            gbuf_cnt_q      <= 3'd0;
            uoc_miss_pend_q <= 1'b0;
            cold_replay_q   <= 1'b0;
            fe_st_q         <= FE_STREAM;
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

        // ---- 1A. Pipelined 4-Entry Sliding FIFO + 3-Guest-Op/2-uop Issue + 2-Deep Speculation! ----
        FE_STREAM: begin
          if (g_ex_redir_i) begin
            // Authoritative EX-Stage Guest Branch / RAS Mispredict Recovery (exact checkpoint restore!)
            spec_cnt_q           <= 2'd0;
            spec_head_q          <= 1'b0;
            spec_tail_q          <= 1'b0;
            spec_br_gc_rd_pend_q <= 1'b0;
            gbuf_cnt_q           <= 3'd0;
            uoc_miss_pend_q      <= 1'b0;
            prev_uoc_v_q         <= 1'b0;
            br_loc_v_q           <= 1'b0;
            tos_ptr_q            <= spec_head_c.tos_ptr;
            rat_cnt_q            <= spec_head_c.rat_cnt;
            step_q               <= 4'd0;
            if (spec_head_c.is_ras_ret) begin
              // Hardware Guest RAS miss -> capture exact target from r14 / REG_T0 via FE_STREAM_CAP (0 double-retire!)
              gcsp_q             <= spec_head_c.gcsp_save;
              cur_pc_q           <= spec_head_c.br_pc;
              cap_mode_q         <= FE_CAP_PC;
              ras_pop_cap_pend_q <= 1'b1;
              ras_is_pop_cap_q   <= spec_head_c.ras_is_pop;
              ras_cap_retired_q  <= 1'b1;
              fe_st_q            <= FE_STREAM_CAP;
            end else if (spec_head_c.is_br_if) begin
              gcstk_ops_q <= gcstk_ops_q + 64'd1;
              if (g_ex_redir_taken_i) begin
                if (spec_head_c.br_fast_ok) begin
                  gcsp_q      <= spec_head_c.br_new_gcsp;
                  g_pc_q      <= g_ex_redir_tgt_i[31:0];
                  fetch_pc_q  <= g_ex_redir_tgt_i[31:0];
                end else begin
                  gcsp_q                <= spec_head_c.gcsp_save;
                  cur_pc_q              <= spec_head_c.br_pc;
                  gc_br_is_else_q       <= 1'b0;
                  gc_br_depth_q         <= spec_head_c.br_depth;
                  sbr_already_retired_q <= 1'b1;
                  sbr_has_loc_q         <= 1'b0;
                  sbr_from_bt_q         <= 1'b0;
                  fe_st_q               <= FE_STREAM_BR;
                end
              end else begin
                gcsp_q      <= spec_head_c.gcsp_save;
                g_pc_q      <= g_ex_redir_tgt_i[31:0];
                fetch_pc_q  <= g_ex_redir_tgt_i[31:0];
              end
            end else if (spec_head_c.is_if) begin
              gcstk_ops_q <= gcstk_ops_q + 64'd1;
              gcsp_q      <= (!g_ex_redir_taken_i || spec_head_c.if_has_else)
                           ? (spec_head_c.gcsp_save + 8'd1)
                           : spec_head_c.gcsp_save;
              g_pc_q      <= g_ex_redir_tgt_i[31:0];
              fetch_pc_q  <= g_ex_redir_tgt_i[31:0];
            end else begin
              gcsp_q      <= spec_head_c.gcsp_save;
              g_pc_q      <= g_ex_redir_tgt_i[31:0];
              fetch_pc_q  <= g_ex_redir_tgt_i[31:0];
            end
          end else if (step_q != 4'd0) begin
            // Multi-step streamable op (Step 1..N, including streamed variable shifts & seq_cap_pc_w!)
            prev_uoc_v_q <= 1'b0;
            if (fe_pipe_ready_i && seq_uop_v_w) begin
              if (seq_cap_pc_w) begin
                cap_mode_q <= FE_CAP_PC;
                step_q     <= 4'd0;
                fe_st_q    <= FE_STREAM_CAP;
              end else if (seq_is_last_w) begin
                logic [31:0] adv_pc_v;
                case (seq_stack_delta_w)
                  3'sd1:  begin tos_ptr_q <= tos_ptr_q + 3'd1; rat_cnt_q <= rat_cnt_q + 4'd1; end
                  -3'sd1: begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= (rat_cnt_q >= 4'd1) ? (rat_cnt_q - 4'd1) : 4'd0; end
                  -3'sd2: begin tos_ptr_q <= tos_ptr_q - 3'd2; rat_cnt_q <= (rat_cnt_q >= 4'd2) ? (rat_cnt_q - 4'd2) : 4'd0; end
                  default: ;
                endcase
                adv_pc_v        = s_is_greg_bl_c ? greg_br_tgt_c : cur_next_pc_q;
                g_pc_q          <= adv_pc_v;
                fetch_pc_q      <= adv_pc_v;
                gbuf_cnt_q      <= 3'd0;
                uoc_miss_pend_q <= 1'b0;
                step_q          <= 4'd0;
              end else begin
                step_q <= step_q + {2'd0, seq_step_inc_w};
              end
            end
          end else if (!spec_active_c && (irq_take_i || wdt_exp_i)) begin
            // Precise guest macro boundary IRQ/WDT: drain CORE_NPIPE (2-3 cycles) then trap!
            prev_uoc_v_q    <= 1'b0;
            gbuf_cnt_q      <= 3'd0;
            uoc_miss_pend_q <= 1'b0;
            drain_next_st_q <= FE_FETCH;
            fe_st_q         <= FE_PIPE_DRAIN;
          end else if (ASIC_PIPE_OPT && nano_active_valid_o && !op0_v_c && in_hit_c) begin
            // ASIC_PIPE_OPT=1: 1-stage registered UOC fill into gbuf0_q..gbuf1_q (severs SRAM->decode!)
            gbuf0_q    <= in0_c;
            gbuf1_q    <= in1_c;
            gbuf_cnt_q <= {1'b0, in_cnt_c};
            fetch_pc_q <= in_end_pc_c;
            if (in0_is_br_loc_c) begin
              br_loc_v_q   <= 1'b1;
              br_loc_pc_q  <= uoc_pend_pc_q[15:0];
              br_loc_idx_q <= uoc_rd_hit_idx_w;
              br_loc_way_q <= uoc_rd_hit_way_w;
            end
            if (!uoc_rd_p2_valid_w && in0_slot0_learnable_c && !uoc_flush_c) begin
              prev_uoc_v_q       <= 1'b1;
              prev_uoc_idx_q     <= uoc_rd_hit_idx_w;
              prev_uoc_way_q     <= uoc_rd_hit_way_w;
              prev_uoc_next_pc_q <= uoc_pend_pc_q + {28'd0, uoc_rd_len_w};
            end else begin
              prev_uoc_v_q <= 1'b0;
            end
          end else if (!nano_active_valid_o || !op0_v_c) begin
            // UOC miss (or inactive pack): wait if spec_active_c; else NON-DRAINING cold UOC fill!
            prev_uoc_v_q <= 1'b0;
            if (!spec_active_c) begin
              logic [31:0] miss_pc_v;
              miss_pc_v        = in_miss_now_c ? uoc_pend_pc_q : (uoc_miss_pend_q ? uoc_miss_pc_q : g_pc_q);
              gbuf_cnt_q       <= 3'd0;
              uoc_miss_pend_q  <= 1'b0;
              cold_replay_q    <= 1'b0;
              g_pc_q           <= miss_pc_v;
              cur_pc_q         <= miss_pc_v;
              if (!nano_active_valid_o) begin
                drain_next_st_q <= FE_UOC_CHK;
                fe_st_q         <= FE_PIPE_DRAIN;
              end else begin
                // Non-draining cold UOC fill: stall new issue while u_chimera_nano fills UOC (0 FE_PIPE_DRAIN!)
                cold_pipe_live_q <= !np_pipe_empty_i;
                fe_st_q          <= FE_UOC_CHK;
              end
            end
          end else begin
            // ---- Step-0 Sliding Window Execution & FIFO Shift (`op0_v_c == 1`) ----
            // Compact 1-entry UOC aux-patch location latch for queued uncached structured br/else
            if (st0_redir_c || st0_leave_c) begin
              br_loc_v_q <= 1'b0;
            end else if (in0_is_br_loc_c) begin
              br_loc_v_q   <= 1'b1;
              br_loc_pc_q  <= uoc_pend_pc_q[15:0];
              br_loc_idx_q <= uoc_rd_hit_idx_w;
              br_loc_way_q <= uoc_rd_hit_way_w;
            end

            // Dynamic 2-Wide Pair-Learn Tracker at UOC-Return Boundary (chains A->B->C!)
            if (in_hit_c && !st0_redir_c && !st0_leave_c) begin
              if (!uoc_rd_p2_valid_w && in0_slot0_learnable_c && !uoc_flush_c) begin
                prev_uoc_v_q       <= 1'b1;
                prev_uoc_idx_q     <= uoc_rd_hit_idx_w;
                prev_uoc_way_q     <= uoc_rd_hit_way_w;
                prev_uoc_next_pc_q <= uoc_pend_pc_q + {28'd0, uoc_rd_len_w};
              end else begin
                prev_uoc_v_q <= 1'b0;
              end
            end else if (st0_redir_c || st0_leave_c || in_miss_now_c) begin
              prev_uoc_v_q <= 1'b0;
            end

            // Update Sliding FIFO (`gbuf0_q..gbuf3_q`), `fetch_pc_q`, `g_pc_q`, and deferred miss flag!
            if (st0_redir_c) begin
              gbuf_cnt_q      <= 3'd0;
              uoc_miss_pend_q <= 1'b0;
              fetch_pc_q      <= st0_redir_pc_c;
              g_pc_q          <= st0_redir_pc_c;
            end else if (st0_leave_c) begin
              gbuf_cnt_q      <= 3'd0;
              uoc_miss_pend_q <= 1'b0;
            end else begin
              if (ASIC_PIPE_OPT) begin
                gbuf_cnt_q <= st0_rem_cnt_c + (in_hit_c ? {1'b0, in_cnt_c} : 3'd0);
                gbuf0_q    <= gbuf_pipe_next_c[0];
                gbuf1_q    <= gbuf_pipe_next_c[1];
                gbuf2_q    <= gbuf_pipe_next_c[2];
                gbuf3_q    <= gbuf_pipe_next_c[3];
              end else begin
                gbuf_cnt_q <= st0_rem_cnt_c;
                unique case (st0_consume_c)
                  3'd0: begin gbuf0_q <= mwin_c[0]; gbuf1_q <= mwin_c[1]; gbuf2_q <= mwin_c[2]; end
                  3'd1: begin gbuf0_q <= mwin_c[1]; gbuf1_q <= mwin_c[2]; end
                  3'd2: begin gbuf0_q <= mwin_c[2]; end
                  default: ;
                endcase
              end
              if (in_hit_c) fetch_pc_q <= in_end_pc_c;
              if (in_miss_now_c) begin
                uoc_miss_pend_q <= 1'b1;
                uoc_miss_pc_q   <= uoc_pend_pc_q;
              end
              if (st0_consume_c != 3'd0) g_pc_q <= st0_next_head_c;
            end

            // Commit Slot-0 Elided 0-uop Marker (`drop`/`block`/`loop`/`end`) whenever executed alone or with op!
            if (st0_elide_only_c) begin
              if (m0_is_drop_c) begin
                tos_ptr_q <= tos_ptr_q - 3'd1;
                rat_cnt_q <= rat_cnt_q - 4'd1;
              end else if (m0_is_blk_c || m0_is_loop_c) begin
                gcsp_q      <= gcsp_q + 8'd1;
                gcstk_ops_q <= gcstk_ops_q + 64'd1;
              end else if (m0_is_end_c) begin
                gcsp_q      <= gcsp_q - 8'd1;
                gcstk_ops_q <= gcstk_ops_q + 64'd1;
              end
              if (!mwin_c[0].cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
              g_retire_inc_q <= 1'b1;
            end else if (fe_stream_pair_emit_c) begin
              // 2-Op / 3-Op Paired / Folded / Dual-Issue Dispatch (plus optional Slot-0 Marker Elision!)
              if (fe_pipe_ready_i) begin
                logic [2:0] p_tos_v;
                logic [3:0] p_rat_v;
                logic [7:0] p_gcsp_v;
                p_tos_v  = eff_tos_ptr_c;
                p_rat_v  = eff_rat_cnt_c;
                p_gcsp_v = eff_gcsp_c;
                case (iss_stack_delta_c)
                  3'sd2:  begin p_tos_v = eff_tos_ptr_c + 3'd2; p_rat_v = eff_rat_cnt_c + 4'd2; end
                  3'sd1:  begin p_tos_v = eff_tos_ptr_c + 3'd1; p_rat_v = eff_rat_cnt_c + 4'd1; end
                  -3'sd1: begin p_tos_v = eff_tos_ptr_c - 3'd1; p_rat_v = (eff_rat_cnt_c >= 4'd1) ? (eff_rat_cnt_c - 4'd1) : 4'd0; end
                  -3'sd2: begin p_tos_v = eff_tos_ptr_c - 3'd2; p_rat_v = (eff_rat_cnt_c >= 4'd2) ? (eff_rat_cnt_c - 4'd2) : 4'd0; end
                  -3'sd3: begin p_tos_v = eff_tos_ptr_c - 3'd3; p_rat_v = (eff_rat_cnt_c >= 4'd3) ? (eff_rat_cnt_c - 4'd3) : 4'd0; end
                  default: ;
                endcase
                tos_ptr_q        <= p_tos_v;
                rat_cnt_q        <= p_rat_v;
                bsram_uoc_hits_q <= bsram_uoc_hits_q +
                                    {63'd0, (elide0_c && !mwin_c[0].cold)} +
                                    {63'd0, !op0_c.cold} + {63'd0, !op1_c.cold} +
                                    {63'd0, ((iss_cnt_c == 2'd3) && !op2_c.cold)};
                if (elide0_c) g_retire_inc_q <= 1'b1;

                // Update gcsp_q & gcstk_ops_q (Slot-0 marker + W-BR cached br/else + speculative if!)
                if (iss_gc_drop_c != 8'd0) begin
                  p_gcsp_v    = eff_gcsp_c - iss_gc_drop_c;
                  gcstk_ops_q <= gcstk_ops_q + 64'd1 + {63'd0, (elide0_c && m0_is_gc_c)};
                end else if (iss_is_spec_br_c && iss_is_f1_if_c && (!iss_spec_pred_tkn_c || (op1_c.aux32[31:16] != 16'd0))) begin
                  p_gcsp_v    = eff_gcsp_c + 8'd1;
                end else if (elide0_c && m0_is_gc_c) begin
                  gcstk_ops_q <= gcstk_ops_q + 64'd1;
                end
                if ((p_gcsp_v != gcsp_q) || (elide0_c && m0_is_gc_c)) gcsp_q <= p_gcsp_v;

                if (iss_is_spec_br_c) begin
                  spec_ent_t sp_new_v;
                  sp_new_v               = '0;
                  sp_new_v.tos_ptr       = p_tos_v;
                  sp_new_v.rat_cnt       = p_rat_v;
                  sp_new_v.gcsp_save     = eff_gcsp_c;
                  sp_new_v.br_pc         = op0_pc_c;
                  sp_new_v.pred_tkn      = iss_spec_pred_tkn_c;
                  sp_new_v.is_br_if      = iss_is_f1_br_if_c;
                  sp_new_v.is_if         = iss_is_f1_if_c;
                  sp_new_v.if_has_else   = (op1_c.aux32[31:16] != 16'd0);
                  sp_new_v.br_depth      = op1_c.ir[27:20];
                  sp_new_v.osp_after_pop = eff_osp_tot_c - {5'd0, iss_f1_pop_c};
                  sp_new_v.ras_sp        = bpu_g_ras_sp_i;
                  sp_new_v.ras_cnt       = bpu_g_ras_cnt_i;
                  if (spec_tail_q) spec1_q <= sp_new_v;
                  else             spec0_q <= sp_new_v;
                  spec_br_gc_rd_pend_q     <= iss_is_f1_br_if_c;
                  spec_br_gc_rd_slot_q     <= spec_tail_q;
                end
              end
            end else if (fe_stream_spec_br_c) begin
              // Standalone Speculative Guest Conditional Branch OR Hardware Guest RAS Return (`BX lr`, 1c!)
              if (fe_pipe_ready_i) begin
                logic [2:0] sb_tos_v;
                logic [3:0] sb_rat_v;
                spec_ent_t  sb_new_v;
                sb_tos_v = (s_is_spec_br_if_c || s_is_spec_if_c) ? (eff_tos_ptr_c - 3'd1) : eff_tos_ptr_c;
                sb_rat_v = (s_is_spec_br_if_c || s_is_spec_if_c) ? (eff_rat_cnt_c - 4'd1) : eff_rat_cnt_c;
                tos_ptr_q        <= sb_tos_v;
                rat_cnt_q        <= sb_rat_v;
                if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                if (s_is_spec_if_c && (!s_spec_br_pred_tkn_c || (op0_c.aux32[31:16] != 16'd0))) begin
                  gcsp_q <= gcsp_q + 8'd1;
                end
                sb_new_v               = '0;
                sb_new_v.tos_ptr       = sb_tos_v;
                sb_new_v.rat_cnt       = sb_rat_v;
                sb_new_v.gcsp_save     = gcsp_q;
                sb_new_v.br_pc         = op0_pc_c;
                sb_new_v.pred_tkn      = s_spec_br_pred_tkn_c;
                sb_new_v.is_br_if      = s_is_spec_br_if_c;
                sb_new_v.is_if         = s_is_spec_if_c;
                sb_new_v.if_has_else   = (op0_c.aux32[31:16] != 16'd0);
                sb_new_v.br_depth      = op0_c.ir[27:20];
                sb_new_v.osp_after_pop = osp_total_c - 9'd1;
                sb_new_v.is_ras_ret    = s_is_ras_bx_c;
                sb_new_v.ras_sp        = bpu_g_ras_sp_i;
                sb_new_v.ras_cnt       = bpu_g_ras_cnt_i;
                if (spec_tail_q) spec1_q <= sb_new_v;
                else             spec0_q <= sb_new_v;
                spec_br_gc_rd_pend_q     <= s_is_spec_br_if_c;
                spec_br_gc_rd_slot_q     <= spec_tail_q;
              end
            end else if (fe_stream_step0_emit_c) begin
              // Single 1.00 uop/cyc Direct Injection into CORE_NPIPE ID (plus optional Slot-0 Marker Elision!)
              if (fe_pipe_ready_i) begin
                bsram_uoc_hits_q <= bsram_uoc_hits_q +
                                    {63'd0, (elide0_c && !mwin_c[0].cold)} + {63'd0, !op0_c.cold};
                if (elide0_c) begin
                  g_retire_inc_q <= 1'b1;
                  if (m0_is_gc_c) begin
                    gcsp_q      <= eff_gcsp_c;
                    gcstk_ops_q <= gcstk_ops_q + 64'd1;
                  end
                end
                if (seq_cap_pc_w) begin
                  cur_pc_q          <= op0_pc_c;
                  cap_mode_q        <= FE_CAP_PC;
                  ras_pop_cap_pend_q<= 1'b0;
                  ras_cap_retired_q <= 1'b0;
                  fe_st_q           <= FE_STREAM_CAP;
                end else if (seq_cap_sh_w) begin
                  cur_pc_q      <= op0_pc_c;
                  cur_next_pc_q <= s_next_pc_c;
                  cur_ir_q      <= op0_c.ir;
                  cur_glen_q    <= op0_c.len;
                  cur_const_q   <= op0_aux64_c;
                  greg_word_q   <= op0_c.aux32;
                  saved_cin_q   <= live_nzcv_c[1];
                  step_q        <= 4'd1;
                  cap_mode_q    <= FE_CAP_SH;
                  fe_st_q       <= FE_STREAM_CAP;
                end else if (seq_is_last_w) begin
                  case (seq_stack_delta_w)
                    3'sd1:  begin tos_ptr_q <= eff_tos_ptr_c + 3'd1; rat_cnt_q <= eff_rat_cnt_c + 4'd1; end
                    -3'sd1: begin tos_ptr_q <= eff_tos_ptr_c - 3'd1; rat_cnt_q <= (eff_rat_cnt_c >= 4'd1) ? (eff_rat_cnt_c - 4'd1) : 4'd0; end
                    -3'sd2: begin tos_ptr_q <= eff_tos_ptr_c - 3'd2; rat_cnt_q <= (eff_rat_cnt_c >= 4'd2) ? (eff_rat_cnt_c - 4'd2) : 4'd0; end
                    default: begin tos_ptr_q <= eff_tos_ptr_c; rat_cnt_q <= eff_rat_cnt_c; end
                  endcase
                end else begin
                  cur_pc_q      <= op0_pc_c;
                  cur_next_pc_q <= s_next_pc_c;
                  cur_ir_q      <= op0_c.ir;
                  cur_glen_q    <= op0_c.len;
                  cur_const_q   <= op0_aux64_c;
                  greg_word_q   <= op0_c.aux32;
                  saved_cin_q   <= live_nzcv_c[1];
                  step_q        <= {2'd0, seq_step_inc_w};
                end
              end
            end else if (spec_active_c) begin
              // Hold non-speculative op cleanly until speculative branch resolves in EX!
            end else if (s_need_rat_spill_c) begin
              // Streamed Stack-RAT spill via CORE_NPIPE (ZERO pipeline drain!)
              if (fe_pipe_ready_i) begin
                cap_mode_q         <= FE_CAP_SPILL;
                ras_pop_cap_pend_q <= 1'b0;
                rat_ret_st_q       <= FE_STREAM;
                fe_st_q            <= FE_STREAM_CAP;
              end
            end else if (s_need_rat_fill_c) begin
              // Streamed Stack-RAT fill from ostack_mem (ost_re_c already issued this cycle!)
              rat_fill_rd_q <= 1'b1;
              rat_ret_st_q  <= FE_STREAM;
              fe_st_q       <= FE_STREAM_RAT_FILL;
            end else if (s_is_0uop_fast_c) begin
              // 0-uop fast frontend ops + cached br/else + streamed calls/returns/block-transfers!
              if (s_is_drop_c) begin
                if (rat_cnt_q != 4'd0) begin
                  tos_ptr_q <= tos_ptr_q - 3'd1;
                  rat_cnt_q <= rat_cnt_q - 4'd1;
                end else if (osp_mem_q != 9'd0) begin
                  osp_mem_q <= osp_mem_q - 9'd1;
                end
                if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                g_retire_inc_q <= 1'b1;
              end else if (s_is_block_c || s_is_loop_c) begin
                gcsp_q         <= gcsp_q + 8'd1;
                gcstk_ops_q    <= gcstk_ops_q + 64'd1;
                if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                g_retire_inc_q <= 1'b1;
              end else if (s_is_if_c) begin
                if (!tos_wait_c) begin
                  tos_ptr_q      <= tos_ptr_q - 3'd1;
                  rat_cnt_q      <= rat_cnt_q - 4'd1;
                  if (s_if_push_gc_c) gcsp_q <= gcsp_q + 8'd1;
                  gcstk_ops_q    <= gcstk_ops_q + 64'd1;
                  if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                  g_retire_inc_q <= 1'b1;
                end
              end else if (s_is_end_fast_c) begin
                gcsp_q         <= gcsp_q - 8'd1;
                gcstk_ops_q    <= gcstk_ops_q + 64'd1;
                if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                g_retire_inc_q <= 1'b1;
              end else if (s_br_cached_ok_c) begin
                // 1-Cycle Cached Structured `br`/`else` (ZERO FE_STREAM_BR bubble!)
                gcsp_q         <= gcsp_q - s_br_cached_gdrop_c;
                gcstk_ops_q    <= gcstk_ops_q + 64'd1;
                if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                g_retire_inc_q <= 1'b1;
              end else if (s_is_ret_fast_c) begin
                // 1-cycle streamed function return / function-end (ZERO pipeline drain!)
                call_sp_q         <= call_sp_q - 4'd1;
                gcsp_q            <= frame_gcsp_base_q;
                frame_gcsp_base_q <= ret_top_c[31:24];
                gcstk_ops_q       <= gcstk_ops_q + 64'd1;
                if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                g_retire_inc_q    <= 1'b1;
                cur_pc_q          <= op0_pc_c;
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
                end else begin
                  unw_tgt_osp_q <= ret_osp_c;
                  unw_keep_q    <= 1'b1;
                  unw_tgt_pc_q  <= ret_rpc_c;
                  fe_st_q       <= FE_STREAM_UNW;
                end
              end else if (s_is_else_c) begin
                if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                cur_pc_q        <= op0_pc_c;
                gc_br_is_else_q <= 1'b1;
                gc_br_depth_q   <= 8'd0;
                sbr_has_loc_q   <= sbr_loc_hit_c;
                sbr_uoc_idx_q   <= sbr_loc_idx_c;
                sbr_uoc_way_q   <= sbr_loc_way_c;
                sbr_from_bt_q   <= 1'b0;
                fe_st_q         <= FE_STREAM_BR;
              end else if (s_is_br_c) begin
                if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                cur_pc_q        <= op0_pc_c;
                gc_br_is_else_q <= 1'b0;
                gc_br_depth_q   <= op0_c.ir[27:20];
                sbr_has_loc_q   <= sbr_loc_hit_c;
                sbr_uoc_idx_q   <= sbr_loc_idx_c;
                sbr_uoc_way_q   <= sbr_loc_way_c;
                sbr_from_bt_q   <= 1'b0;
                fe_st_q         <= FE_STREAM_BR;
              end else if (s_is_br_if_c) begin
                if (!tos_wait_c) begin
                  if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                  if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                  cur_pc_q <= op0_pc_c;
                  if (live_tos32_c != 32'd0) begin
                    gc_br_is_else_q <= 1'b0;
                    gc_br_depth_q   <= op0_c.ir[27:20];
                    sbr_has_loc_q   <= 1'b0;
                    sbr_from_bt_q   <= 1'b0;
                    fe_st_q         <= FE_STREAM_BR;
                  end else begin
                    gcstk_ops_q    <= gcstk_ops_q + 64'd1;
                    g_retire_inc_q <= 1'b1;
                  end
                end
              end else if (s_is_br_tbl_c) begin
                if (!tos_wait_c) begin
                  if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                  if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                  if (bt_hit_ok_c) begin
                    gcsp_q         <= gcsp_q - bt_gdrop_c;
                    gcstk_ops_q    <= gcstk_ops_q + 64'd1;
                    g_retire_inc_q <= 1'b1;
                  end else begin
                    cur_pc_q      <= op0_pc_c;
                    gcall_tidx_q  <= live_tos32_c;
                    gcall_phase_q <= 1'b0;
                    g_wb_adr_q    <= chim_cf_base_i[31:0] + {5'd0, s_coff_c, 3'b000};
                    g_wb_sent_q   <= 1'b0;
                    fe_st_q       <= FE_STREAM_BRTBL;
                  end
                end
              end else if (s_is_call_c) begin
                if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                cur_pc_q        <= op0_pc_c;
                gcall_is_ind_q  <= 1'b0;
                gcall_phase_q   <= 1'b0;
                gcall_fidx_q    <= op0_c.aux32[6:0];
                gcall_ret_off_q <= s_next_pc_c[23:0] - chim_code_base_i[23:0];
                fe_st_q         <= FE_STREAM_CALL_RD;
              end else if (s_is_call_ind_c) begin
                if (!tos_wait_c) begin
                  if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                  if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                  cur_pc_q         <= op0_pc_c;
                  gcall_is_ind_q   <= 1'b1;
                  gcall_phase_q    <= 1'b0;
                  gcall_exp_type_q <= op0_c.aux32[7:0];
                  gcall_tidx_q     <= live_tos32_c;
                  gcall_ret_off_q  <= s_next_pc_c[23:0] - chim_code_base_i[23:0];
                  fe_st_q          <= FE_STREAM_CALL_RD;
                end
              end else if (s_is_greg_b_c) begin
                if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                g_retire_inc_q <= 1'b1;
              end else if (s_is_greg_bcc_c) begin
                if (!nzcv_wait_c) begin
                  if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                  g_retire_inc_q <= 1'b1;
                end
              end else if (s_is_pp_c) begin
                logic [8:0] pm9_v;
                logic [3:0] ppc_v;
                pm9_v = op0_c.ir[25] ? {1'b0, op0_c.aux32[7:0]} : op0_c.aux32[8:0];
                ppc_v = {3'd0, pm9_v[0]} + {3'd0, pm9_v[1]} + {3'd0, pm9_v[2]} + {3'd0, pm9_v[3]} +
                        {3'd0, pm9_v[4]} + {3'd0, pm9_v[5]} + {3'd0, pm9_v[6]} + {3'd0, pm9_v[7]} +
                        {3'd0, pm9_v[8]};
                if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
                cur_pc_q       <= op0_pc_c;
                cur_next_pc_q  <= s_next_pc_c;
                pp_is_push_q   <= op0_c.ir[20];
                pp_is_ldmstm_q <= op0_c.ir[25];
                pp_base_reg_q  <= op0_c.ir[25] ? {2'd0, op0_c.aux32[10:8]} : 5'd13;
                pp_extra_reg_q <= op0_c.ir[24:21];
                pp_mask_q      <= pm9_v;
                pp_rem_mask_q  <= pm9_v;
                pp_cnt_q       <= ppc_v;
                pp_k_q         <= 4'd0;
                pp_did_init_q  <= 1'b0;
                pp_did_pc_q    <= 1'b0;
                pp_ras_pc_q    <= 1'b0;
                fe_st_q        <= FE_STREAM_PP;
              end
            end else begin
              // Complex / Non-streamable UOC hit -> latch descriptor & drain CORE_NPIPE -> FE_DISPATCH!
              if (!op0_c.cold) bsram_uoc_hits_q <= bsram_uoc_hits_q + 64'd1;
              cur_pc_q           <= op0_pc_c;
              cur_ir_q           <= op0_c.ir;
              cur_glen_q         <= op0_c.len;
              cur_next_pc_q      <= s_next_pc_c;
              cur_const_q        <= op0_aux64_c;
              greg_word_q        <= op0_c.aux32;
              cur_nano_is_mem_q  <= op0_c.is_mem;
              cur_nano_is_v128_q <= op0_c.is_v128;
              cur_nano_msz_q     <= op0_c.msz;
              cur_from_uoc_q     <= 1'b1;
              drain_next_st_q    <= FE_DISPATCH;
              fe_st_q            <= FE_PIPE_DRAIN;
            end
          end
        end

        // ---- 1B. 1-Cycle Fast Loop/Block Branch & Function-Exit Resolution (+ In-Place UOC Aux & BT Patch!) ----
        FE_STREAM_BR: begin
          sbr_has_loc_q <= 1'b0;
          sbr_from_bt_q <= 1'b0;
          if (sbr_fast_ok_c) begin
            if (sbr_from_bt_q && !gc_br_is_else_q && !uoc_flush_c &&
                (osp_total_c == (sbr_tgt_osp_c + {8'd0, sbr_keep_c})) &&
                (cur_coff_c[23:16] == 8'd0) && (gcall_tidx_q[31:6] == 26'd0)) begin
              logic [3:0] bt_wi_v;
              logic [7:0] bt_gd_v;
              bt_wi_v          = cur_coff_c[3:0] ^ gcall_tidx_q[3:0];
              bt_gd_v          = gcstk_rd_q[35] ? gc_br_depth_q : (gc_br_depth_q + 8'd1);
              bt_mem[bt_wi_v] <= {cur_coff_c[15:0], gcall_tidx_q[5:0], bt_gd_v, gcstk_rd_q[23:0]};
              bt_v_q[bt_wi_v] <= 1'b1;
            end
            if (!sbr_already_retired_q) begin
              gcstk_ops_q    <= gcstk_ops_q + 64'd1;
              g_retire_inc_q <= 1'b1;
            end
            sbr_already_retired_q <= 1'b0;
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
            g_pc_q          <= sbr_tgt_pc_c;
            fetch_pc_q      <= sbr_tgt_pc_c;
            gbuf_cnt_q      <= 3'd0;
            uoc_miss_pend_q <= 1'b0;
            fe_st_q         <= FE_STREAM;
          end else if (sbr_fn_ret_c) begin
            call_sp_q         <= call_sp_q - 4'd1;
            gcsp_q            <= frame_gcsp_base_q;
            frame_gcsp_base_q <= ret_top_c[31:24];
            if (!sbr_already_retired_q) begin
              gcstk_ops_q    <= gcstk_ops_q + 64'd1;
              g_retire_inc_q <= 1'b1;
            end
            sbr_already_retired_q <= 1'b0;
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
              g_pc_q          <= ret_rpc_c;
              fetch_pc_q      <= ret_rpc_c;
              gbuf_cnt_q      <= 3'd0;
              uoc_miss_pend_q <= 1'b0;
              fe_st_q         <= FE_STREAM;
            end else begin
              unw_tgt_osp_q <= ret_osp_c;
              unw_keep_q    <= 1'b1;
              unw_tgt_pc_q  <= ret_rpc_c;
              fe_st_q       <= FE_STREAM_UNW;
            end
          end else if (!gc_br_is_else_q && (gc_br_depth_q < sbr_avail_c)) begin
            gcsp_q <= gcstk_rd_q[35] ? (sbr_idx_c + 8'd1) : sbr_idx_c;
            if (!sbr_already_retired_q) begin
              gcstk_ops_q    <= gcstk_ops_q + 64'd1;
              g_retire_inc_q <= 1'b1;
            end
            sbr_already_retired_q <= 1'b0;
            unw_tgt_osp_q  <= sbr_tgt_osp_c;
            unw_keep_q     <= 1'b1;
            unw_tgt_pc_q   <= sbr_tgt_pc_c;
            fe_st_q        <= FE_STREAM_UNW;
          end else begin
            sbr_already_retired_q <= 1'b0;
            drain_next_st_q       <= FE_GCSTK_RD;
            fe_st_q               <= FE_PIPE_DRAIN;
          end
        end

        // ---- 1D. Streamed Block-Transfer (`PUSH/POP/STMIA/LDMIA`) + Hardware Guest RAS POP {pc}! ----
        FE_STREAM_PP: begin
          if (pp_cnt_q == 4'd0) begin
            g_retire_inc_q  <= 1'b1;
            g_pc_q          <= cur_next_pc_q;
            fetch_pc_q      <= cur_next_pc_q;
            gbuf_cnt_q      <= 3'd0;
            uoc_miss_pend_q <= 1'b0;
            fe_st_q         <= FE_STREAM;
          end else if (fe_pipe_ready_i) begin
            if (!pp_did_init_q) begin
              pp_did_init_q <= 1'b1;
            end else if (spp_has_more_c) begin
              pp_rem_mask_q <= spp_after_mask_c;
              pp_k_q        <= pp_k_q + 4'd1;
              if (spp_is_pc_pop_c) begin
                pp_did_pc_q <= 1'b1;
                if (spp_pc_use_ras_c) pp_ras_pc_q <= 1'b1;
              end
              if ((spp_after_mask_c == 9'd0) && !spp_need_wb_c) begin
                g_pc_q          <= cur_next_pc_q;
                fetch_pc_q      <= cur_next_pc_q;
                gbuf_cnt_q      <= 3'd0;
                uoc_miss_pend_q <= 1'b0;
                fe_st_q         <= FE_STREAM;
              end
            end else if (pp_ras_pc_q) begin
              // Hardware Guest RAS POP {..., pc}: P0 GBR_RAS + P1 SP wb emitted! Jump to RAS target!
              spec_ent_t pp_sp_v;
              pp_sp_v               = '0;
              pp_sp_v.tos_ptr       = tos_ptr_q;
              pp_sp_v.rat_cnt       = rat_cnt_q;
              pp_sp_v.gcsp_save     = gcsp_q;
              pp_sp_v.br_pc         = cur_pc_q;
              pp_sp_v.pred_tkn      = 1'b1;
              pp_sp_v.osp_after_pop = osp_total_c;
              pp_sp_v.is_ras_ret    = 1'b1;
              pp_sp_v.ras_is_pop    = 1'b1;
              pp_sp_v.ras_sp        = bpu_g_ras_sp_i;
              pp_sp_v.ras_cnt       = bpu_g_ras_cnt_i;
              pp_ras_pc_q           <= 1'b0;
              if (spec_tail_q) spec1_q <= pp_sp_v;
              else             spec0_q <= pp_sp_v;
              g_pc_q          <= bpu_g_ras_top_i;
              fetch_pc_q      <= bpu_g_ras_top_i;
              gbuf_cnt_q      <= 3'd0;
              uoc_miss_pend_q <= 1'b0;
              fe_st_q         <= FE_STREAM;
            end else begin
              if (pp_did_pc_q) begin
                cap_mode_q         <= FE_CAP_PC;
                ras_pop_cap_pend_q <= 1'b0;
                ras_cap_retired_q  <= 1'b0;
                fe_st_q            <= FE_STREAM_CAP;
              end else begin
                g_pc_q          <= cur_next_pc_q;
                fetch_pc_q      <= cur_next_pc_q;
                gbuf_cnt_q      <= 3'd0;
                uoc_miss_pend_q <= 1'b0;
                fe_st_q         <= FE_STREAM;
              end
            end
          end
        end

        // ---- 1E. Streamed Pure-FF Pipe Capture (`FE_CAP_PC`, `FE_CAP_SH`, `FE_CAP_SPILL`) ----
        FE_STREAM_CAP: begin
          if (ras_pop_cap_pend_q) begin
            if (fe_pipe_ready_i) ras_pop_cap_pend_q <= 1'b0;
          end else if (pipe_cap_v_i && (pipe_cap_kind_i == cap_mode_q)) begin
            unique case (cap_mode_q)
              FE_CAP_PC: begin
                if (cap_is_sent_c) begin
                  tos_act_q       <= 4'd6;
                  drain_next_st_q <= FE_TOS_RD;
                  fe_st_q         <= FE_PIPE_DRAIN;
                end else if (cap_is_oob_c) begin
                  ras_cap_retired_q          <= 1'b0;
                  g_trap_req_o.valid         <= 1'b1;
                  g_trap_req_o.set_oob_seen  <= 1'b1;
                  g_trap_req_o.set_last_trap <= 1'b1;
                  g_trap_req_o.last_trap     <= 8'd20;
                  g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
                  g_trap_req_o.cause         <= EXC_CHIM_OOB;
                  g_trap_req_o.tval          <= {32'd0, cap_pc31_c, 1'b0};
                  fe_st_q                    <= FE_IDLE;
                end else begin
                  g_pc_q            <= cap_next_pc_c;
                  fetch_pc_q        <= cap_next_pc_c;
                  gbuf_cnt_q        <= 3'd0;
                  uoc_miss_pend_q   <= 1'b0;
                  if (!ras_cap_retired_q) g_retire_inc_q <= 1'b1;
                  ras_cap_retired_q <= 1'b0;
                  fe_st_q           <= FE_STREAM;
                end
              end
              FE_CAP_SH: begin
                sh_amt_q <= pipe_cap_data_i[7:0];
                fe_st_q  <= FE_STREAM;
              end
              FE_CAP_SPILL: begin
                if (osp_mem_q < 9'd255) osp_mem_q <= osp_mem_q + 9'd1;
                rat_cnt_q       <= 4'd7;
                gbuf_cnt_q      <= 3'd0;
                uoc_miss_pend_q <= 1'b0;
                fetch_pc_q      <= stream_pc_q;
                fe_st_q         <= rat_ret_st_q;
              end
              default: fe_st_q <= FE_STREAM;
            endcase
          end
        end

        // ---- 1F. Streamed Call Table & HW CFI Check (`FE_STREAM_CALL_RD` -> 2-Wide `FE_STREAM_CALL_SETUP`) ----
        FE_STREAM_CALL_RD: begin
          if (gcall_is_ind_q && !gcall_phase_q) begin
            if ((gcall_tidx_q >= {16'd0, itbl_len_q}) || !itbl_rd_q[15] || (itbl_rd_q[14:7] != gcall_exp_type_q)) begin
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
              logic [31:0] sc_tgt_pc_v;
              sc_arg_base_v        = osp_total_c[7:0] - {3'd0, ftbl_rd_q[28:24]};
              sc_tgt_pc_v          = chim_code_base_i[31:0] + {8'd0, ftbl_rd_q[23:0]};
              ret_stk_q[call_sp_q] <= {ftbl_rd_q[36:35], sc_arg_base_v, frame_gcsp_base_q, gcall_ret_off_q};
              cs_n_params_q        <= ftbl_rd_q[28:24];
              cs_n_locals_q        <= ftbl_rd_q[34:29];
              cs_tgt_pc_q          <= sc_tgt_pc_v;
              gcstk_ops_q          <= gcstk_ops_q + 64'd1;
              g_retire_inc_q       <= 1'b1;
              if ((ftbl_rd_q[28:24] == 5'd0) && (ftbl_rd_q[34:29] == 6'd0)) begin
                call_sp_q         <= call_sp_q + 4'd1;
                frame_gcsp_base_q <= gcsp_q;
                g_pc_q            <= sc_tgt_pc_v;
                fetch_pc_q        <= sc_tgt_pc_v;
                gbuf_cnt_q        <= 3'd0;
                uoc_miss_pend_q   <= 1'b0;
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
              if (cs_p0_2param_c) begin
                tos_ptr_q <= tos_ptr_q - 3'd2;
                rat_cnt_q <= rat_cnt_q - 4'd2;
                if (cs_idx_q == 6'd2) begin
                  if ({1'b0, cs_n_params_q} < cs_n_locals_q) begin
                    cs_phase_q <= 2'd1;
                    cs_idx_q   <= {1'b0, cs_n_params_q};
                  end else begin
                    call_sp_q         <= call_sp_q + 4'd1;
                    frame_gcsp_base_q <= gcsp_q;
                    g_pc_q            <= cs_tgt_pc_q;
                    fetch_pc_q        <= cs_tgt_pc_q;
                    gbuf_cnt_q        <= 3'd0;
                    uoc_miss_pend_q   <= 1'b0;
                    fe_st_q           <= FE_STREAM;
                  end
                end else begin
                  cs_idx_q <= cs_idx_q - 6'd2;
                end
              end else if (cs_p0_1p1z_c) begin
                if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                if (({1'b0, cs_n_params_q} + 6'd1) >= cs_n_locals_q) begin
                  call_sp_q         <= call_sp_q + 4'd1;
                  frame_gcsp_base_q <= gcsp_q;
                  g_pc_q            <= cs_tgt_pc_q;
                  fetch_pc_q        <= cs_tgt_pc_q;
                  gbuf_cnt_q        <= 3'd0;
                  uoc_miss_pend_q   <= 1'b0;
                  fe_st_q           <= FE_STREAM;
                end else begin
                  cs_phase_q <= 2'd1;
                  cs_idx_q   <= {1'b0, cs_n_params_q} + 6'd1;
                end
              end else begin
                if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                if (cs_idx_q == 6'd1) begin
                  call_sp_q         <= call_sp_q + 4'd1;
                  frame_gcsp_base_q <= gcsp_q;
                  g_pc_q            <= cs_tgt_pc_q;
                  fetch_pc_q        <= cs_tgt_pc_q;
                  gbuf_cnt_q        <= 3'd0;
                  uoc_miss_pend_q   <= 1'b0;
                  fe_st_q           <= FE_STREAM;
                end else begin
                  cs_idx_q <= cs_idx_q - 6'd1;
                end
              end
            end
          end else if (cs_p1_zero_c) begin
            if (fe_pipe_ready_i) begin
              if ((cs_idx_q + 6'd2) >= cs_n_locals_q) begin
                call_sp_q         <= call_sp_q + 4'd1;
                frame_gcsp_base_q <= gcsp_q;
                g_pc_q            <= cs_tgt_pc_q;
                fetch_pc_q        <= cs_tgt_pc_q;
                gbuf_cnt_q        <= 3'd0;
                uoc_miss_pend_q   <= 1'b0;
                fe_st_q           <= FE_STREAM;
              end else begin
                cs_idx_q <= cs_idx_q + 6'd2;
              end
            end
          end else begin
            call_sp_q         <= call_sp_q + 4'd1;
            frame_gcsp_base_q <= gcsp_q;
            g_pc_q            <= cs_tgt_pc_q;
            fetch_pc_q        <= cs_tgt_pc_q;
            gbuf_cnt_q        <= 3'd0;
            uoc_miss_pend_q   <= 1'b0;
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
            osp_mem_q       <= unw_tgt_osp_q;
            rat_cnt_q       <= (rat_cnt_q != 4'd0) ? 4'd1 : 4'd0;
            g_pc_q          <= unw_tgt_pc_q;
            fetch_pc_q      <= unw_tgt_pc_q;
            gbuf_cnt_q      <= 3'd0;
            uoc_miss_pend_q <= 1'b0;
            fe_st_q         <= FE_STREAM;
          end else if (!sunw_need_uop_c) begin
            rat_cnt_q       <= sunw_keep4_c + 4'd1;
            g_pc_q          <= unw_tgt_pc_q;
            fetch_pc_q      <= unw_tgt_pc_q;
            gbuf_cnt_q      <= 3'd0;
            uoc_miss_pend_q <= 1'b0;
            fe_st_q         <= FE_STREAM;
          end else if (fe_pipe_ready_i) begin
            tos_ptr_q       <= sunw_dst_p_c;
            rat_cnt_q       <= sunw_keep4_c + 4'd1;
            g_pc_q          <= unw_tgt_pc_q;
            fetch_pc_q      <= unw_tgt_pc_q;
            gbuf_cnt_q      <= 3'd0;
            uoc_miss_pend_q <= 1'b0;
            fe_st_q         <= FE_STREAM;
          end
        end

        FE_STREAM_RAT_FILL: begin
          if (rat_fill_rd_q && fe_pipe_ready_i) begin
            rat_fill_rd_q   <= 1'b0;
            osp_mem_q       <= osp_mem_q - 9'd1;
            rat_cnt_q       <= rat_cnt_q + 4'd1;
            gbuf_cnt_q      <= 3'd0;
            uoc_miss_pend_q <= 1'b0;
            fetch_pc_q      <= stream_pc_q;
            fe_st_q         <= rat_ret_st_q;
          end
        end

        FE_STREAM_BRTBL: begin
          if (!g_wb_sent_q) begin
            if (g_wb_gnt_i) g_wb_sent_q <= 1'b1;
          end else if (g_wb_ack_i || g_wb_err_i) begin
            g_wb_sent_q <= 1'b0;
            if (g_wb_err_i) begin
              g_trap_req_o.valid <= 1'b1; g_trap_req_o.epc <= {g_pc_hi_q, cur_pc_q};
              g_trap_req_o.cause <= mosaic_pkg::EXC_LOAD_ACCESS; g_trap_req_o.tval <= {g_pc_hi_q, g_wb_adr_q};
              fe_st_q <= FE_IDLE;
            end else if (!gcall_phase_q) begin
              if (gcall_tidx_q >= {16'd0, g_wb_dat_i[39:24]}) begin
                gc_br_is_else_q <= 1'b0;
                gc_br_depth_q   <= g_wb_dat_i[47:40];
                sbr_has_loc_q   <= 1'b0;
                sbr_from_bt_q   <= 1'b1;
                fe_st_q         <= FE_STREAM_BR;
              end else begin
                g_wb_adr_q    <= chim_cf_base_i[31:0] + {8'd0, g_wb_dat_i[23:0]} + gcall_tidx_q;
                gcall_phase_q <= 1'b1;
              end
            end else begin
              /* verilator lint_off UNUSEDSIGNAL */
              logic [63:0] sbsh_v;
              /* verilator lint_on UNUSEDSIGNAL */
              sbsh_v          = g_wb_dat_i >> {g_wb_adr_q[2:0], 3'b000};
              gc_br_is_else_q <= 1'b0;
              gc_br_depth_q   <= sbsh_v[7:0];
              sbr_has_loc_q   <= 1'b0;
              sbr_from_bt_q   <= 1'b1;
              fe_st_q         <= FE_STREAM_BR;
            end
          end
        end

        // ---- 1C. Clean CORE_NPIPE Drain before Slow FSM / Trap / IRQ ----
        FE_PIPE_DRAIN: begin
          if (np_pipe_empty_i) begin
            cold_pipe_live_q <= 1'b0;
            fe_st_q          <= drain_next_st_q;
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
              if (cold_pipe_live_q && !np_pipe_empty_i) begin
                drain_next_st_q <= FE_FETCH;
                fe_st_q         <= FE_PIPE_DRAIN;
              end else begin
                cold_pipe_live_q   <= 1'b0;
                g_trap_req_o.valid <= 1'b1;
                g_trap_req_o.epc   <= {g_pc_hi_q, g_pc_q};
                g_trap_req_o.cause <= mosaic_pkg::EXC_INSN_ACCESS;
                g_trap_req_o.tval  <= {g_pc_hi_q, g_pc_q};
                fe_st_q            <= FE_IDLE;
              end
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
            if (cold_pipe_live_q && !np_pipe_empty_i) begin
              drain_next_st_q <= FE_UOC_CHK;
              fe_st_q         <= FE_PIPE_DRAIN;
            end else begin
              cold_pipe_live_q           <= 1'b0;
              g_trap_req_o.valid         <= 1'b1;
              g_trap_req_o.set_last_trap <= 1'b1;
              g_trap_req_o.last_trap     <= nano_trap_cause_w;
              g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
              g_trap_req_o.cause         <= {56'd0, nano_trap_cause_w};
              g_trap_req_o.tval          <= nano_trap_pc_w;
              fe_st_q                    <= FE_IDLE;
            end
          end else if (nano_emit_v_w) begin
            if (nano_emit_is_cs_w) begin
              // Canonical `u_chimera_nano` 16x48b Hardware C-Stack Op (`CS_PUSH_LOOP` etc.)!
              cur_ir_q           <= {6'd0, nano_cstack_top_meta_w, 5'd1, 3'd5, 5'd0, OP_CUSTOM0};
              cur_next_pc_q      <= nano_emit_cs_taken_w
                                  ? nano_emit_next_gpc_w[31:0]
                                  : nano_cstack_top_pc_w[31:0];
              cur_glen_q         <= nano_emit_glen_w;
              cur_nano_is_mem_q  <= 1'b0;
              cur_nano_is_v128_q <= 1'b0;
              cur_nano_msz_q     <= 4'd0;
              greg_word_q        <= guest_bytes_q[31:0];
              fe_st_q            <= FE_DISPATCH;
            end else if (nano_emit_cnt_w == 2'd0) begin
              // Pure guest NOP (stay in FE_STREAM if non-draining cold pipe is live!)
              g_pc_q         <= nano_emit_next_gpc_w[31:0];
              fetch_pc_q     <= nano_emit_next_gpc_w[31:0];
              g_retire_inc_q <= 1'b1;
              if (cold_pipe_live_q && !np_pipe_empty_i && BSRAM_UOC_EN && nano_active_valid_o) begin
                gbuf_cnt_q      <= 3'd0;
                uoc_miss_pend_q <= 1'b0;
                cold_pipe_live_q<= 1'b0;
                fe_st_q         <= FE_STREAM;
              end else begin
                cold_pipe_live_q <= 1'b0;
                fe_st_q          <= FE_FETCH;
              end
            end else begin
              cur_ir_q           <= nano_emit_bits_w;
              cur_next_pc_q      <= nano_emit_next_gpc_w[31:0];
              cur_glen_q         <= nano_emit_glen_w;
              cur_nano_is_mem_q  <= nano_emit_is_mem_w;
              cur_nano_is_v128_q <= nano_emit_is_v128_w;
              cur_nano_msz_q     <= nano_emit_msz_w;
              greg_word_q        <= guest_bytes_q[31:0];
              fe_st_q            <= FE_DISPATCH;
            end
          end
        end

        // ---- 2. Dispatch Decoded Generic Pack Descriptor (Direct gbuf_q[0] Enqueue on Cold Stream!) ----
        FE_DISPATCH: begin
          if (uoc_scrub_busy_w) begin
            // Hold until UOC scrub finishes so uoc_wr_en_c & disp_cold_stream_c always succeed!
          end else if (disp_cold_stream_c) begin
            // Non-draining cold fill -> direct enqueue into gbuf0_q & jump straight to FE_STREAM!
            gbuf0_q.ir        <= cur_ir_q;
            gbuf0_q.len       <= uoc_wr_len_c;
            gbuf0_q.aux32     <= uoc_wr_aux32_c;
            gbuf0_q.sext64    <= uoc_wr_sext64_c && uoc_wr_aux32_c[31];
            gbuf0_q.msz       <= cur_nano_msz_q;
            gbuf0_q.is_mem    <= cur_nano_is_mem_q;
            gbuf0_q.is_v128   <= uoc_wr_is_v128_c;
            gbuf0_q.cold      <= 1'b1;
            gbuf_cnt_q        <= 3'd1;
            fetch_pc_q        <= cur_pc_q + {28'd0, uoc_wr_len_c};
            uoc_miss_pend_q   <= 1'b0;
            cold_pipe_live_q  <= 1'b0;
            g_pc_q            <= cur_pc_q;
            fe_st_q           <= FE_STREAM;
          end else if (cold_pipe_live_q && !np_pipe_empty_i) begin
            // Slow op or illegal op arrived while CORE_NPIPE still had older ops -> drain cleanly first!
            drain_next_st_q <= FE_DISPATCH;
            fe_st_q         <= FE_PIPE_DRAIN;
          end else if (!c0_valid_c) begin
            cold_pipe_live_q           <= 1'b0;
            g_trap_req_o.valid         <= 1'b1;
            g_trap_req_o.set_last_trap <= 1'b1;
            g_trap_req_o.last_trap     <= 8'd21;
            g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
            g_trap_req_o.cause         <= EXC_CHIM_UNKNOWN_OP;
            g_trap_req_o.tval          <= {32'd0, cur_ir_q};
            fe_st_q                    <= FE_IDLE;
          end else if ((c0_f3_c == 3'd0) && (c0_sub_c == 5'd4)) begin
            // DROP (0 backend ALU cycles!)
            if (rat_cnt_q != 4'd0) begin
              tos_ptr_q <= tos_ptr_q - 3'd1;
              rat_cnt_q <= rat_cnt_q - 4'd1;
            end else if (osp_mem_q != 9'd0) begin
              osp_mem_q <= osp_mem_q - 9'd1;
            end
            g_pc_q         <= cur_next_pc_q;
            g_retire_inc_q <= 1'b1;
            fe_st_q        <= FE_FETCH;
          end else if ((c0_f3_c == 3'd0) && (c0_sub_c == 5'd8)) begin
            // Generic 32-bit Scalar FP32 Micro-Op (`R01 == 0`) -> Shared u_vpu_128 Lane 0 / DivSqrt!
            logic [3:0] sfp_need_v;
            sfp_need_v = cur_ir_q[25] ? 4'd1 : 4'd2;
            if ((rat_cnt_q < sfp_need_v) && (osp_mem_q != 9'd0)) begin
              rat_fill_rd_q <= 1'b0;
              rat_ret_st_q  <= FE_DISPATCH;
              fe_st_q       <= FE_RAT_FILL;
            end else begin
              sfp_a_q    <= cur_ir_q[25] ? rat_snoop_q[tos_ptr_q] : rat_snoop_q[tos_ptr_q - 3'd1];
              sfp_b_q    <= rat_snoop_q[tos_ptr_q];
              sfp_sent_q <= 1'b0;
              sfp_mode_q <= 1'b1;
              if (cur_ir_q[25]) begin
                if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
              end else begin
                if (rat_cnt_q >= 4'd2) begin tos_ptr_q <= tos_ptr_q - 3'd2; rat_cnt_q <= rat_cnt_q - 4'd2; end
                else                   begin tos_ptr_q <= tos_ptr_q - rat_cnt_q[2:0]; rat_cnt_q <= 4'd0; end
              end
              fe_st_q <= FE_WAIT_VPU;
            end
          end else if ((c0_f3_c == 3'd1) && !cur_from_uoc_q && !cur_ir_q[26] && leb64_cont_c) begin
            // 6..10-byte 64-bit SLEB128 fetch
            leb64_acc_q <= {29'd0, guest_bytes_q[46:40], guest_bytes_q[38:32],
                            guest_bytes_q[30:24], guest_bytes_q[22:16], guest_bytes_q[14:8]};
            leb64_idx_q <= 3'd0;
            g_wb_adr_q  <= cur_pc_q + 32'd6;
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
              g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
              g_trap_req_o.cause         <= EXC_CHIM_GUEST_RET;
              g_trap_req_o.tval          <= 64'd0;
              g_retire_inc_q             <= 1'b1;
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
                  g_retire_inc_q <= 1'b1;
                  fe_st_q        <= FE_FETCH;
                end else begin
                  cf_rd_is_if_q <= 1'b0;
                  g_wb_adr_q    <= chim_cf_base_i[31:0] + {5'd0, cur_coff_c, 3'b000};
                  g_wb_sent_q   <= 1'b0;
                  fe_st_q       <= FE_CF_RD;
                end
              end
              5'd1: begin // loop
                if (gcsp_q < 8'd128) gcsp_q <= gcsp_q + 8'd1;
                gcstk_ops_q    <= gcstk_ops_q + 64'd1;
                g_pc_q         <= cur_next_pc_q;
                g_retire_inc_q <= 1'b1;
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
                  g_retire_inc_q <= 1'b1;
                  fe_st_q        <= FE_FETCH;
                end else if (call_sp_q == 4'd0) begin
                  if (osp_total_c == 9'd0) begin
                    g_trap_req_o.valid         <= 1'b1;
                    g_trap_req_o.clear_wdt     <= 1'b1;
                    g_trap_req_o.set_ret_seen  <= 1'b1;
                    g_trap_req_o.set_last_trap <= 1'b1;
                    g_trap_req_o.last_trap     <= 8'd27;
                    g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
                    g_trap_req_o.cause         <= EXC_CHIM_GUEST_RET;
                    g_trap_req_o.tval          <= 64'd0;
                    g_retire_inc_q             <= 1'b1;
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
                  g_retire_inc_q    <= 1'b1;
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
              default: begin // unreachable (br_if/br_table/call/call_indirect stream via FE_STREAM!)
                g_trap_req_o.valid         <= 1'b1;
                g_trap_req_o.set_last_trap <= 1'b1;
                g_trap_req_o.last_trap     <= 8'd21;
                g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
                g_trap_req_o.cause         <= EXC_CHIM_UNKNOWN_OP;
                g_trap_req_o.tval          <= {g_pc_hi_q, cur_pc_q};
                fe_st_q                    <= FE_IDLE;
              end
            endcase
          end else if ((c0_f3_c == 3'd6) && (c0_sub_c == 5'd2) && (cur_ir_q[21:20] < 2'd2)) begin
            // Pure frontend conditional / unconditional branch (Bcc / B)
            g_pc_q         <= ((cur_ir_q[21:20] == 2'd1) || eval_cond4(greg_word_q[11:8], nzcv_q))
                            ? greg_br_tgt_c : cur_next_pc_q;
            g_retire_inc_q <= 1'b1;
            fe_st_q        <= FE_FETCH;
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
                cur_next_pc_q <= cur_pc_q + {28'd0, 4'd1 + leb_shared_c[67:64]};
              end else if ((c0_f3_c == 3'd2) && ((c0_sub_c[2:0] == 3'd4) || (c0_sub_c[2:0] == 3'd5))) begin
                cur_next_pc_q <= cur_pc_q + {28'd0, 4'd1 + leb_shared_c[67:64]};
              end else if (c0_f3_c == 3'd3) begin
                cur_next_pc_q <= cur_pc_q + {27'd0, 5'd2 + {1'b0, leb_shared_c[67:64]}};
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
                    g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
                    g_trap_req_o.cause         <= EXC_CHIM_OOB;
                    g_trap_req_o.tval          <= {32'd0, pc31_v, 1'b0};
                    fe_st_q                    <= FE_IDLE;
                  end else begin
                    g_pc_q         <= chim_linmem_base_i[31:0] + {pc31_v, 1'b0};
                    g_retire_inc_q <= 1'b1;
                    fe_st_q        <= FE_FETCH;
                  end
                end else begin
                  g_pc_q         <= {pc31_v, 1'b0};
                  g_retire_inc_q <= 1'b1;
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
                g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
                g_trap_req_o.cause         <= EXC_CHIM_GUEST_RET;
                g_trap_req_o.tval          <= (tos_act_q == 4'd6) ? {32'd0, backend_res_i[31:0]} : backend_res_i;
                if (!ras_cap_retired_q) g_retire_inc_q <= 1'b1;
                ras_cap_retired_q          <= 1'b0;
                fe_st_q                    <= FE_IDLE;
              end
              4'd1: begin // Structured `if`: pop cond -> CF_RD
                if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                cf_rd_is_if_q <= 1'b1;
                g_wb_adr_q    <= chim_cf_base_i[31:0] + {5'd0, cur_coff_c, 3'b000};
                g_wb_sent_q   <= 1'b0;
                fe_st_q       <= FE_CF_RD;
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
              g_trap_req_o.valid <= 1'b1; g_trap_req_o.epc <= {g_pc_hi_q, cur_pc_q};
              g_trap_req_o.cause <= mosaic_pkg::EXC_LOAD_ACCESS; g_trap_req_o.tval <= {g_pc_hi_q, g_wb_adr_q};
              fe_st_q <= FE_IDLE;
            end else if (!cf_rd_is_if_q) begin
              if (gcsp_q < 8'd128) gcsp_q <= gcsp_q + 8'd1;
              cf_uoc_fill_q  <= 1'b1;
              cf_uoc_aux_q   <= g_wb_dat_i[31:0];
              cf_uoc_msz_q   <= 4'd0;
              gcstk_ops_q    <= gcstk_ops_q + 64'd1;
              g_pc_q         <= cur_pc_q + 32'd2;
              g_retire_inc_q <= 1'b1;
              fe_st_q        <= FE_FETCH;
            end else begin
              if (!cur_from_uoc_q && (g_wb_dat_i[23:16] == 8'd0) && (g_wb_dat_i[55:48] == 8'd0)) begin
                cf_uoc_fill_q <= 1'b1;
                cf_uoc_aux_q  <= {g_wb_dat_i[47:32], g_wb_dat_i[15:0]};
                cf_uoc_msz_q  <= {3'b000, g_wb_dat_i[24]};
              end
              if (tos_val_q[31:0] != 32'd0) begin
                if (gcsp_q < 8'd128) gcsp_q <= gcsp_q + 8'd1;
                g_pc_q <= cur_pc_q + 32'd2;
              end else if (g_wb_dat_i[55:32] != 24'd0) begin
                if (gcsp_q < 8'd128) gcsp_q <= gcsp_q + 8'd1;
                g_pc_q <= chim_code_base_i[31:0] + {8'd0, g_wb_dat_i[55:32]};
              end else begin
                g_pc_q <= chim_code_base_i[31:0] + {8'd0, g_wb_dat_i[23:0]};
              end
              gcstk_ops_q    <= gcstk_ops_q + 64'd1;
              g_retire_inc_q <= 1'b1;
              fe_st_q        <= FE_FETCH;
            end
          end
        end

        FE_GCSTK_RD: begin
          logic [7:0] avail_v;
          avail_v     = gcsp_q - frame_gcsp_base_q;
          gcstk_ops_q <= gcstk_ops_q + 64'd1;
          if (gc_br_is_else_q) begin
            if (gcsp_q > frame_gcsp_base_q) gcsp_q <= gcsp_q - 8'd1;
            g_pc_q         <= chim_code_base_i[31:0] + {8'd0, gcstk_rd_q[23:0]};
            g_retire_inc_q <= 1'b1;
            fe_st_q        <= FE_FETCH;
          end else if (gc_br_depth_q >= avail_v) begin
            if (call_sp_q == 4'd0) begin
              if (osp_total_c == 9'd0) begin
                g_trap_req_o.valid         <= 1'b1;
                g_trap_req_o.clear_wdt     <= 1'b1;
                g_trap_req_o.set_ret_seen  <= 1'b1;
                g_trap_req_o.set_last_trap <= 1'b1;
                g_trap_req_o.last_trap     <= 8'd27;
                g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
                g_trap_req_o.cause         <= EXC_CHIM_GUEST_RET;
                g_trap_req_o.tval          <= 64'd0;
                g_retire_inc_q             <= 1'b1;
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
              g_retire_inc_q    <= 1'b1;
              unw_tgt_osp_q     <= ret_osp_c;
              unw_keep_q        <= ret_ar_c;
              unw_tgt_pc_q      <= ret_rpc_c;
              fe_st_q           <= FE_UNWIND;
            end
          end else begin
            logic [7:0] idx_v;
            idx_v          = gcsp_q - 8'd1 - gc_br_depth_q;
            gcsp_q         <= gcstk_rd_q[35] ? (idx_v + 8'd1) : idx_v;
            g_retire_inc_q <= 1'b1;
            unw_tgt_osp_q  <= {1'b0, gcstk_rd_q[31:24]};
            unw_keep_q     <= gcstk_rd_q[34];
            unw_tgt_pc_q   <= chim_code_base_i[31:0] + {8'd0, gcstk_rd_q[23:0]};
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

        // ---- 7. HW CFI / Call-Table Trap Emitter (reached from FE_STREAM_CALL_RD after pipe drain) ----
        FE_GCALL_RD: begin
          g_trap_req_o.valid         <= 1'b1;
          g_trap_req_o.set_last_trap <= 1'b1;
          g_trap_req_o.last_trap     <= 8'd23;
          g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
          g_trap_req_o.cause         <= EXC_CHIM_CALL_TRAP;
          g_trap_req_o.tval          <= (gcall_is_ind_q && !gcall_phase_q)
                                      ? {16'd0, gcall_exp_type_q, 8'd0, gcall_tidx_q}
                                      : {57'd0, gcall_fidx_q};
          fe_st_q                    <= FE_IDLE;
        end

        // ---- 8. Guest 128b SIMD -> Shared `u_vpu_128` & `u_lsu_1p5` ----
        FE_VLOC_XFER: begin
          if (!vloc_xfer_phase_q) begin
            vloc_xfer_phase_q <= 1'b1;
          end else begin
            g_pc_q         <= cur_next_pc_q;
            g_retire_inc_q <= 1'b1;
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
            cur_next_pc_q <= cur_pc_q + {28'd0, vlen_v};
            if (vk_v == 4'd0) begin
              g_trap_req_o.valid         <= 1'b1;
              g_trap_req_o.set_last_trap <= 1'b1;
              g_trap_req_o.last_trap     <= 8'd21;
              g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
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
              sfp_mode_q <= 1'b0;
              fe_st_q    <= FE_WAIT_VPU;
            end
          end
        end

        FE_WAIT_VMEM: begin
          if (backend_done_i) begin
            if (backend_err_i) begin
              fe_st_q <= FE_IDLE;
            end else begin
              g_pc_q         <= cur_next_pc_q;
              g_retire_inc_q <= 1'b1;
              fe_st_q        <= FE_FETCH;
            end
          end
        end

        FE_WAIT_VPU: begin
          if (sfp_mode_q) begin
            // Generic Guest Scalar FP32 Wait (Shared u_fp_lane0 / u_fp_divsqrt!)
            if (!sfp_sent_q) begin
              if ((!sfp_is_ds_c && sca_lanes_ready_i) || (sfp_is_ds_c && scad_ready_i)) begin
                sfp_sent_q <= 1'b1;
              end
            end else if (!sfp_is_ds_c && sca0_rsp_i.valid && sca0_rsp_i.is_guest) begin
              sfp_mode_q <= 1'b0;
              tos_val_q  <= {32'd0, sca0_rsp_i.data[31:0]};
              tos_act_q  <= 4'd7;
              fe_st_q    <= FE_TOS_RD;
            end else if (sfp_is_ds_c && scad_rsp_i.valid && scad_rsp_i.is_guest) begin
              sfp_mode_q <= 1'b0;
              tos_val_q  <= {32'd0, scad_rsp_i.data[31:0]};
              tos_act_q  <= 4'd7;
              fe_st_q    <= FE_TOS_RD;
            end
          end else if (vpu_rsp_v_i) begin
            if (vpu_rsp_ill_i || vpu_rsp_fp64_i) begin
              g_trap_req_o.valid         <= 1'b1;
              g_trap_req_o.set_last_trap <= 1'b1;
              g_trap_req_o.last_trap     <= 8'd21;
              g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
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
                g_retire_inc_q <= 1'b1;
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
              g_trap_req_o.valid <= 1'b1; g_trap_req_o.epc <= {g_pc_hi_q, cur_pc_q};
              g_trap_req_o.cause <= mosaic_pkg::EXC_LOAD_ACCESS; g_trap_req_o.tval <= {g_pc_hi_q, g_wb_adr_q};
              fe_st_q <= FE_IDLE;
            end else begin
              logic [63:0] new_acc_v, s_ext_v;
              logic [7:0]  by_v;
              by_v      = g_wb_dat_i[{g_wb_adr_q[2:0], 3'b000} +: 8];
              new_acc_v = leb64_acc_q;
              s_ext_v   = leb64_acc_q;
              unique case (leb64_idx_q)
                3'd0: begin
                  new_acc_v[41:35] = by_v[6:0];
                  s_ext_v[41:35]   = by_v[6:0];
                  s_ext_v[63:42]   = by_v[6] ? 22'h3F_FFFF : 22'd0;
                end
                3'd1: begin
                  new_acc_v[48:42] = by_v[6:0];
                  s_ext_v[48:42]   = by_v[6:0];
                  s_ext_v[63:49]   = by_v[6] ? 15'h7FFF : 15'd0;
                end
                3'd2: begin
                  new_acc_v[55:49] = by_v[6:0];
                  s_ext_v[55:49]   = by_v[6:0];
                  s_ext_v[63:56]   = by_v[6] ? 8'hFF : 8'd0;
                end
                3'd3: begin
                  new_acc_v[62:56] = by_v[6:0];
                  s_ext_v[62:56]   = by_v[6:0];
                  s_ext_v[63]      = by_v[6];
                end
                default: begin
                  new_acc_v[63]    = by_v[0];
                  s_ext_v[63]      = by_v[0];
                end
              endcase
              if (!by_v[7] || (leb64_idx_q == 3'd4)) begin
                cur_const_q   <= s_ext_v;
                cur_next_pc_q <= g_wb_adr_q + 32'd1;
                cur_from_uoc_q<= 1'b1; // Skip re-decoding LEB128 in FE_DISPATCH!
                if (rat_cnt_q == 4'd8) begin
                  rat_ret_st_q <= FE_ISSUE_UOP;
                  fe_st_q      <= FE_RAT_SPILL;
                end else begin
                  fe_st_q <= FE_ISSUE_UOP;
                end
              end else begin
                leb64_acc_q <= new_acc_v;
                leb64_idx_q <= leb64_idx_q + 3'd1;
                g_wb_adr_q  <= g_wb_adr_q + 32'd1;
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
                          chim_code_base_i[63:32], chim_cf_base_i[63:32], g_ex_redir_tgt_i[63:32],
                          bpu_pred_i, nano_emit_next_gpc_w[63:32], nano_cstack_top_pc_w[39:32],
                          gcstk_rd_q, ftbl_rd_q, nano_cfg_r_w, nano_cfg_rej_w, nano_xcmd_r_w,
                          nano_emit_uoc_hit_w, nano_emit_gpc_w,
                          uoc_scrub_busy_w, uoc_rd_aux64_w[62:32], uoc_rd_p2_is_mem_w, uoc_rd_p2_ir_w[11:7],
                          uoc_rd_p2_aux64_w[62:32], p2_greg_w_c[31:12], vloc_xfer_is_set_q,
                          op1_aux64_c, op2_aux64_c, op0_c, op1_c, op2_c, spec_head_c,
                          st0_elide_with_op_c, ras_force_cap_q, g_retire_inc2_q,
                          bpu_g_ras_top_i[0], sca0_rsp_i, scad_rsp_i, seq_fetch_pc_c,
                          gbuf3_q, gbuf_pipe_next_c[0], gbuf_pipe_next_c[1], gbuf_pipe_next_c[2], gbuf_pipe_next_c[3],
                          pair_wr_en_q, pair_wr_idx_q, pair_wr_way_q, pair_wr_ir_q, pair_wr_len_q,
                          pair_wr_aux32_q, pair_wr_sext64_q, pair_wr_msz0_q, pair_wr_is_mem_q,
                          spec_ex_head_c, st0_next_gbuf_cnt_c};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_chimera_fe

`default_nettype wire
`endif // MCU_CHIMERA_FE_SV_
