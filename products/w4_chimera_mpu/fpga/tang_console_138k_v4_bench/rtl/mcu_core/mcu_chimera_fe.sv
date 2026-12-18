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
    parameter int unsigned BSRAM_UOC_ENTRIES = 1024,
    parameter bit          ICG_EN            = 1'b1,
    parameter bit          OPT1_AGU_EN       = 1'b1,
    parameter bit          OPT2_FILLOPT_EN   = 1'b1,
    parameter bit          OPT3_RESCHED_EN   = 1'b1,
    parameter bit          OPT4_FRAME_EN     = 1'b1,
    parameter bit          OPT5_TRACE_UOC_EN = 1'b1
) (
    input  logic                        clk_i,
    input  logic                        rst_i,
    input  logic                        dft_scan_en_i         = 1'b0,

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
    input  logic [31:0]                 chim_code_lim_i       = 32'd0,
    input  logic [63:0]                 chim_cf_base_i,
    input  logic [31:0]                 chim_cf_lim_i         = 32'd0,
    input  logic                        chim_code_bounds_wr_i = 1'b0,
    input  logic                        chim_xcmd_v_i,
    input  logic [2:0]                  chim_xcmd_op_i,
    input  logic [63:0]                 chim_xcmd_arg_i,
    input  logic                        chim_cfg_v_i,
    input  logic [63:0]                 chim_cfg_data_i,
    input  logic                        chim_cstack_flush_i,
    input  logic                        chim_guest_flush_i,

    // v5.6 UOC Context-Retention Filter (CRF): physical write taps + retention permission.
    // Defaults keep the legacy behaviour (UOC flushed on EVERY chim_guest_flush_i).
    input  logic                        uoc_keep_allow_i    = 1'b0,  // bare PA==VA guest fetch, no DTCM
    input  logic                        uoc_wr_tap0_v_i     = 1'b0,  // posted STB enqueue
    input  logic [63:3]                 uoc_wr_tap0_pa_i    = 61'd0,
    input  logic                        uoc_wr_tap1_v_i     = 1'b0,  // non-posted AXI AW
    input  logic [63:3]                 uoc_wr_tap1_pa_i    = 61'd0,
    input  logic                        uoc_wr_tap2_v_i     = 1'b0,  // external DMA snoop (32B line)
    input  logic [63:5]                 uoc_wr_tap2_pa_i    = 59'd0,

    // Host CSR Table Write Port (active in M-mode CORE_EXEC)
    input  logic                        host_csr_wr_en_i,
    input  logic [11:0]                 host_csr_addr_i,
    input  logic [63:0]                 host_csr_wdata_i,

    // IBUF Interface (from mcu_if_stage)
    input  logic                        ibuf_hit_i,
    input  logic [63:0]                 ibuf_win64_i,
    input  logic                        ibuf_refill_done_i,
    input  logic                        ibuf_refill_err_i,
    input  logic [3:0]                  ibuf_refill_cause_i = 4'd1,
    input  logic [63:0]                 ibuf_refill_tval_i  = 64'd0,
    input  logic                        ibuf_hi_err_i       = 1'b0,
    input  logic [3:0]                  ibuf_hi_err_lim_i   = 4'd0,
    input  logic [3:0]                  ibuf_hi_err_cause_i = 4'd1,
    input  logic [63:0]                 ibuf_hi_err_tval_i  = 64'd0,
    output logic [63:0]                 g_lookup_pc_o,
    output logic                        g_ibuf_refill_start_o,
    output logic                        g_ibuf_hi_oob_o,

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
    input  logic                        pipe_stall_ex_i,
    input  logic                        pipe_stall_mem_i,
    input  logic                        pipe_ex_defer_i,
    input  logic                        g_ex_squash_i,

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
    output logic                        g_vrf_clr_lo16_o,
    output logic [15:0]                 g_vrf_clr_mask_o,
    input  logic [15:0]                 vrf_init_lo16_i = 16'd0,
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
    input  logic [3:0]                  g_wb_err_cause_i = 4'd5,
    input  logic [63:0]                 g_wb_dat_i,

    // Status, Retire, Dynamic Grow, Trap & PMU Outputs
    output logic [63:0]                 g_arch_pc_o,
    output logic [2:0]                  g_retire_cnt_o,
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
    FE_GCALL_RD   = 5'd13, // HW CFI / call-table trap emitter (reached from FE_STREAM_CALL_RD)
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
`ifdef GOWIN_FPGA_FIT
  (* syn_ramstyle = "registers" *) logic [31:0] rat_snoop_q [0:7];
`else
  logic [31:0] rat_snoop_q [0:7];
`endif
  logic [3:0]  tos_act_q; // 0=ret, 1=if, 2=br_if, 3=br_tbl, 4=call_ind, 5=v128_arg, 6=r0_ret, 7=v128_push

  // Guest PC (32b lower + single latched hi32 segment -> cuts 10x 64b adders & mux trees in half!) & Decoded Descriptor
  logic [31:0] g_pc_hi_q;
  logic [31:0] g_pc_q, cur_pc_q, cur_next_pc_q;
  wire  [31:0] stream_pc_q = g_pc_q;
  logic [31:0] cur_ir_q, greg_word_q;
  logic [63:0] guest_bytes_q, cur_const_q;
  logic        g_ibuf_err_q;
  logic [3:0]  g_ibuf_err_lim_q, g_ibuf_err_cause_q;
  logic [63:0] g_ibuf_err_tval_q;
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

  // Internal FE 0-uop retirement pulse (exact guest minstret, incl. multi-marker runs!)
  logic        g_retire_inc_q;
  logic [2:0]  g_retire_add_q;
  assign g_retire_cnt_o = g_retire_inc_q ? 3'd1 : g_retire_add_q;

  // 2-Entry Strictly In-Order Sliding Descriptor FIFO (`gbuf0_q, gbuf1_q`) + Direct 3-Op Window (`mwin_c[0..2]`, 0 BSRAMs!)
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

  localparam int unsigned UOC_SETS_LP  = (BSRAM_UOC_ENTRIES <= 2) ? 1 : (BSRAM_UOC_ENTRIES / 2);
  localparam int unsigned UOC_IDX_W_LP = (UOC_SETS_LP <= 1) ? 1 : $clog2(UOC_SETS_LP);

`ifdef GOWIN_FPGA_FIT_NOPAIR
  gbuf_ent_t   gbuf0_q;
  logic        gbuf_cnt_q;
`else
  gbuf_ent_t   gbuf0_q, gbuf1_q;
  logic [1:0]  gbuf_cnt_q;
  logic        gbuf0_trace_p2_q;
`endif
  logic [31:0] fetch_pc_q;
  logic        uoc_pend_q;
  logic [31:0] uoc_pend_pc_q;
  logic        uoc_miss_pend_q;
  logic [31:0] uoc_miss_pc_q;
  logic        cold_pipe_live_q;  // Keeps CORE_NPIPE active during normal cold UOC fill (ZERO FE_PIPE_DRAIN!)
  // Compact single-entry location latch for uncached structured br/else aux32 patch & trace-branch learning (0 FIFO overhead!)
  logic        br_loc_v_q, br_loc_way_q;
  logic [15:0] br_loc_pc_q;
  logic [UOC_IDX_W_LP-1:0] br_loc_idx_q;
  // Shared 64x32b Single-Port (`SP`) Aux BSRAM: [0..31] Jump-Table Target Cache, [32..47] Return Stack (1 BSRAM total!)
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] fe_aux_mem [0:63];
  logic [31:0] fe_aux_rd_q;
`ifndef GOWIN_FPGA_FIT
  logic [31:0] bt_v_q;
  logic [4:0]  bt_ridx_q;
  logic        bt_chk_q;
`else
  wire         bt_chk_q = 1'b0;
`endif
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
    logic [31:0] br_taken_tgt;
    logic        br_fast_ok;
    logic [7:0]  br_new_gcsp;
    logic        force_mispred;
    logic        is_ras_ret;
    logic        ras_is_pop;
    logic [2:0]  ras_sp;
    logic [3:0]  ras_cnt;
    logic [2:0]  ret0;
    logic [15:0] loc_zero;
  } spec_ent_t;

`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: Strictly non-speculative FE_STREAM (zero spec0_q / rollback / guest-BPU/RAS routing!)
  wire spec_ent_t spec0_q            = '0;
  wire            spec_cnt_q         = 1'b0;
  wire            spec_br_gc_rd_pend_q = 1'b0;
  wire [8:0]      spec_gc_osp_q      = 9'd0;
  wire            sbr_already_retired_q = 1'b0;
  logic           sbr_has_loc_q, sbr_uoc_way_q;
  logic [UOC_IDX_W_LP-1:0] sbr_uoc_idx_q;
  wire            ras_cap_retired_q  = 1'b0;
  wire            ras_pop_cap_pend_q = 1'b0;
  wire            ras_is_pop_cap_q   = 1'b0;
  wire            pp_ras_pc_q        = 1'b0;
  logic           cap_is_cbz_q, cap_cbz_inv_q;

  wire spec_ent_t spec_head_c     = '0;
  wire spec_ent_t spec_h1_c       = '0;
  wire spec_ent_t spec_gcrd_c     = '0;
  wire [7:0]      spec_gc_depth_c = 8'd0;
  wire [8:0]      spec_gc_osp_c   = 9'd0;
  logic [7:0]  pred_blk_q;
  wire         pred_blk_act_c = (pred_blk_q[3:0] != 4'd0);
  wire         pred_blk_last_c= pred_blk_act_c && (pred_blk_q[2:0] == 3'b000);
  wire         spec_active_c  = 1'b0;
  wire         spec_full_c    = 1'b1;
  wire         spec_fifo_ok_c = 1'b0;
  wire         spec_can_br_c  = 1'b0;
  wire         spec_gcsp_pend_c = 1'b0;
  wire spec_ent_t spec_last_c   = '0;
  wire [2:0]   spec_last_ret0_c = 3'd0;
`else
  spec_ent_t   spec0_q, spec1_q;
  logic        spec_head_q, spec_tail_q;
  logic [1:0]  spec_cnt_q;
  logic        spec_br_gc_rd_pend_q;
  logic        spec_br_gc_rd_slot_q;
  logic [8:0]  spec_gc_osp_q;
  logic        sbr_already_retired_q;
  logic        sbr_has_loc_q, sbr_uoc_way_q;
  logic [UOC_IDX_W_LP-1:0] sbr_uoc_idx_q;
  logic        ras_cap_retired_q, ras_pop_cap_pend_q, ras_is_pop_cap_q, pp_ras_pc_q;

  wire spec_ent_t spec_head_c     = spec_head_q ? spec1_q : spec0_q;
  wire spec_ent_t spec_h1_c       = spec_head_q ? spec0_q : spec1_q;
  wire spec_ent_t spec_gcrd_c     = spec_br_gc_rd_slot_q ? spec1_q : spec0_q;
  wire [7:0]      spec_gc_depth_c = spec_gcrd_c.br_depth;
  wire [8:0]      spec_gc_osp_c   = spec_gc_osp_q;
  logic [7:0]  pred_blk_q;
  wire         pred_blk_act_c = (pred_blk_q[3:0] != 4'd0);
  wire         pred_blk_last_c= pred_blk_act_c && (pred_blk_q[2:0] == 3'b000);
  wire         spec_active_c  = (spec_cnt_q != 2'd0);
  wire         spec_full_c    = (spec_cnt_q == 2'd2);
  wire         spec_fifo_ok_c = !spec_full_c && !spec_br_gc_rd_pend_q && !irq_take_i && !wdt_exp_i &&
                                !(spec_active_c && spec_head_c.force_mispred && spec_head_c.pred_tkn);
  wire         spec_can_br_c  = !pred_blk_act_c && spec_fifo_ok_c;
  wire         spec_gcsp_pend_c = spec_active_c && (
                                    (spec_br_gc_rd_pend_q && spec_gcrd_c.pred_tkn) ||
                                    (spec_head_c.force_mispred && spec_head_c.pred_tkn) ||
                                    ((spec_cnt_q == 2'd2) && spec_h1_c.force_mispred && spec_h1_c.pred_tkn)
                                  );
  wire         spec_last_idx_c  = ~spec_tail_q;
  wire spec_ent_t spec_last_c   = spec_last_idx_c ? spec1_q : spec0_q;
  wire [2:0]   spec_last_ret0_c = spec_last_c.ret0;
`endif

  // Dynamic 2-Wide UOC Pair-Learn + Opt 2 Super-Op Promotion + Opt 5 Micro-Trace Learn Tracker (R01 == 0)
`ifndef GOWIN_FPGA_FIT
  logic        prev_uoc_v_q;
  logic        prev_uoc_is_trace_q;
  logic        prev_uoc_trace_cbr_q;
  logic [UOC_IDX_W_LP-1:0] prev_uoc_idx_q;
  logic        prev_uoc_way_q;
  logic [31:0] prev_uoc_next_pc_q;
  logic [31:0] prev_uoc_ir_q;
  logic [3:0]  prev_uoc_len_q;
  logic [31:0] prev_uoc_aux32_q;
  logic [3:0]  prev_uoc_msz_q;
  logic        prev_uoc_sext64_q;
`endif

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

  // Dual-Bank Even/Odd Control-Stack BSRAM (`2 x 64x36b`, supports exact 1-cycle 2-block `SUP_BLK2` push with 0 lazy misses!)
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] gcstk_even_mem [0:63];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [35:0] gcstk_odd_mem  [0:63];
  logic        gcstk_we_c, gcstk_we2_c, gcstk_re_c, gcstk_rd_odd_q;
  logic [6:0]  gcstk_waddr_c, gcstk_raddr_c;
  logic [35:0] gcstk_wdata_c, gcstk_wdata2_c, gcstk_rd_even_q, gcstk_rd_odd_dat_q;
  /* verilator lint_off UNUSEDSIGNAL */
  wire  [35:0] gcstk_rd_q = gcstk_rd_odd_q ? gcstk_rd_odd_dat_q : gcstk_rd_even_q;
  /* verilator lint_on UNUSEDSIGNAL */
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

  // 16-Entry 32b Return Stack (stored in fe_aux_mem[32..47]) + 32b Top-of-Stack FF Cache (0-cyc read!)
  logic [31:0] ret_top_q;
  logic        ret_rd_pend_q;
  logic [5:0]  gsubop_tbl_q [0:15];

  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [15:0] vsubop_mem [0:255];
  logic [15:0] vsub_rd_q, vsub_desc_q;
  logic [3:0]  vsub_sublen_q, vsub_lane_q;
  logic [4:0]  vsp_q;
  (* ram_style = "distributed" *) logic [20:0] vframe_stk_q [0:15];
  logic        vloc_xfer_is_set_q, vloc_xfer_phase_q;
  logic [4:0]  vloc_xfer_src_q, vloc_xfer_dst_q;
  logic [1:0]  v128_phase_q;

  // Control-Flow / Call / Unwind / Block-Transfer State
  logic        cf_rd_is_if_q, cf_uoc_fill_q;
  logic [31:0] cf_uoc_aux_q;
  logic [3:0]  cf_uoc_msz_q;
  logic [7:0]  gc_br_depth_q;
  logic        gc_br_is_else_q;
  logic        gcall_is_ind_q, gcall_phase_q, gcall_vloc_trap_q;
  logic [7:0]  gcall_exp_type_q;
  logic [15:0] gcall_ret_off_q;
  logic [6:0]  gcall_fidx_q;
  logic [4:0]  cs_n_params_q;
  logic [5:0]  cs_n_locals_q, cs_idx_q;
  logic [1:0]  cs_phase_q; // 0=pop args, 1=zero locals
  logic [15:0] cur_loc_zero_q, cs_pend_locz_q;
  logic [15:0] locz_stk_q [0:3];
  typedef struct packed {
    logic [2:0]  tos_ptr;
    logic [3:0]  rat_cnt;
    logic [15:0] cur_loc_zero;
    logic [7:0]  gcsp;
    logic [3:0]  call_sp;
    logic [7:0]  frame_gcsp_base;
    logic [7:0]  pred_blk;
    logic [8:0]  osp_mem;
    logic [4:0]  vsp;
  } linmem_ckpt_t;
  logic         id_lm_v_q, ex_lm_v_q, mem_lm_v_q;
  linmem_ckpt_t id_lm_ckpt_q, ex_lm_ckpt_q, mem_lm_ckpt_q;
  wire          linmem_inflight_c  = id_lm_v_q || ex_lm_v_q || mem_lm_v_q;
  wire          linmem_call_wait_c = id_lm_v_q || ex_lm_v_q || (mem_lm_v_q && pipe_stall_mem_i);
  wire          lm_ret_restore_c   = fe_pipe_abort_i && mem_lm_v_q && (mem_lm_ckpt_q.call_sp != 4'd0);
  logic [8:0]  unw_tgt_osp_q;
  logic        unw_keep_q;

  // Block-transfer (16-bit full register mask!) & streamed pipe-capture state
  logic        pp_is_push_q, pp_is_db_q, pp_wb_en_q, pp_did_init_q, pp_did_chk_q, pp_did_pc_q;
  logic [4:0]  pp_base_reg_q, pp_cnt_q;
  logic [3:0]  pp_k_q;
  logic [15:0] pp_mask_q, pp_rem_mask_q;
  logic [1:0]  cap_mode_q;

  // Priority encoder for 16-bit block-transfer register mask (0 wasted cycles on 0-bits!)
  function automatic logic [3:0] first_set_bit16(input logic [15:0] m);
    if      (m[0])  first_set_bit16 = 4'd0;
    else if (m[1])  first_set_bit16 = 4'd1;
    else if (m[2])  first_set_bit16 = 4'd2;
    else if (m[3])  first_set_bit16 = 4'd3;
    else if (m[4])  first_set_bit16 = 4'd4;
    else if (m[5])  first_set_bit16 = 4'd5;
    else if (m[6])  first_set_bit16 = 4'd6;
    else if (m[7])  first_set_bit16 = 4'd7;
    else if (m[8])  first_set_bit16 = 4'd8;
    else if (m[9])  first_set_bit16 = 4'd9;
    else if (m[10]) first_set_bit16 = 4'd10;
    else if (m[11]) first_set_bit16 = 4'd11;
    else if (m[12]) first_set_bit16 = 4'd12;
    else if (m[13]) first_set_bit16 = 4'd13;
    else if (m[14]) first_set_bit16 = 4'd14;
    else if (m[15]) first_set_bit16 = 4'd15;
    else            first_set_bit16 = 4'd15;
  endfunction

  // LEB64 multi-byte accumulator & Generic Guest Scalar FP32 Micro-Op State (`R01 == 0`)
  // (leb64_acc, sfp_a/b, v128_off, gcall_tidx share cur_const_q; cs_tgt_pc/unw_tgt_pc share cur_next_pc_q!)
  logic [2:0]  leb64_idx_q;
  logic        sfp_sent_q, sfp_mode_q;

  // Aux Wishbone Master (read-only CF / br_table / LEB64)
  logic        g_wb_sent_q;
  logic        g_wb_wrap_q;
  logic [31:0] g_wb_adr_q;
  logic [15:0] cs_vloc_clr_mask_q;

  // PMU & Epoch
  logic [7:0]  prev_decode_epoch_q;
`ifdef GOWIN_FPGA_FIT
  localparam int unsigned FE_PMU_W = 32;
`else
  localparam int unsigned FE_PMU_W = 64;
`endif
  logic [FE_PMU_W-1:0] bsram_uoc_hits_q, gcstk_ops_q;

  // =========================================================================
  // 2. Unmodified Canonical `mosaic_chimera_nano_mcu_fe` + `mcu_bsram_uoc`
  // =========================================================================
  logic       nano_early_req_c;
  wire [63:0] nano_raw_bytes_c   = nano_early_req_c ? ibuf_win64_i : guest_bytes_q;
  wire [63:0] nano_guest_bytes_c = chim_op_byte_sel_i
                                 ? {nano_raw_bytes_c[63:16], nano_raw_bytes_c[7:0], nano_raw_bytes_c[15:8]}
                                 : nano_raw_bytes_c;

  wire nano_cs_rebal_c = guest_active_i && ((fe_st_q == FE_FETCH) || (fe_st_q == FE_UOC_CHK)) && (nano_cstack_depth_o >= 5'd12);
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
                              : vmem_chk2_v_i  ? vmem_chk2_off_i : cur_const_q[31:0];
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
      .dft_scan_en_i        (dft_scan_en_i),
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
      .guest_req_valid_i    (nano_early_req_c || ((fe_st_q == FE_WAIT_NANO) && !nano_sent_q)),
      .guest_req_ready_o    (nano_guest_req_r_w),
      .guest_pc_i           ({g_pc_hi_q, nano_early_req_c ? g_pc_q : cur_pc_q}),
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
  // [A0-P0-03]: Always flush UOC on decode/pack/bounds/fence.i/PC-hi domain switch, or whenever
  // a relaunch (`chim_guest_flush_i`) is not provably same-image in Bare physical mode.
  logic       crf_dirty_q;
  logic       crf_flush_gf_c;
  wire        uoc_flush_c = (nano_decode_epoch_o != prev_decode_epoch_q) ||
                            (chim_xcmd_v_i && ((chim_xcmd_op_i == 3'd1) || (chim_xcmd_op_i == 3'd3) ||
                                               (chim_xcmd_op_i == 3'd6) ||
                                               ((chim_xcmd_op_i == 3'd7) && (chim_xcmd_arg_i[1:0] == 2'd1)))) ||
                            fence_i_flush_i || crf_flush_gf_c || chim_code_bounds_wr_i ||
                            (guest_enter_i && (enter_pc_i[63:32] != g_pc_hi_q));

  // [A0-P0-02]: Effective Guest Code & CF Side-Table Bounds (shared by comb_code_bounds_chk & ff_uoc_crf)
  wire        code_lim_exp_c    = (chim_code_lim_i != 32'd0);
  wire [63:0] eff_code_base_c   = code_lim_exp_c
                                ? chim_code_base_i
                                : ((!chim_op_byte_sel_i && (chim_code_base_i != 64'd0))
                                   ? chim_code_base_i : chim_linmem_base_i);
  wire [31:0] eff_code_lim32_c  = code_lim_exp_c
                                ? chim_code_lim_i
                                : ((|chim_linmem_lim_i[63:32]) ? 32'hFFFF_FFFF : chim_linmem_lim_i[31:0]);
  wire [31:0] eff_cf_lim32_c    = (chim_cf_lim_i != 32'd0)
                                ? chim_cf_lim_i
                                : ((chim_cf_base_i != 64'd0)
                                   ? ((|eff_code_lim32_c[31:29]) ? 32'hFFFF_FFFF : {eff_code_lim32_c[28:0], 3'b000})
                                   : 32'd0);

  // ---- v5.6 UOC Context-Retention Filter (warm same-image Bare relaunch, fail-closed) ----
  //   * Active ONLY when `uoc_keep_allow_i == 1` (Bare physical PA==VA mode with DTCM disabled).
  //     Whenever Sv39 translation (`satp.MODE != 0`) or DTCM is active, `uoc_keep_allow_i == 0`
  //     forces an immediate UOC flush on every `chim_guest_flush_i`.
  //   * Forces immediate UOC flush on `chim_guest_flush_i` (0-cycle shift) whenever ANY of:
  //       - any CPU write (posted STB enqueue / non-posted AW) or external-DMA snoop overlapped
  //         the effective guest code window `[eff_code_base_c, +eff_code_lim32_c)` or CF window
  //         `[chim_cf_base_i, +eff_cf_lim32_c)` since the last UOC flush (or any tap is live now);
  //       - any decode-relevant Chimera CSR changed relative to the context under which the UOC
  //         entries were populated (`crf_ctx_sig_q`, `crf_ctx_vloc_q`, or `crf_csr_dirty_c`);
  //       - `!uoc_keep_allow_i` or reset.
  function automatic logic crf_win_hit(input logic [63:0] lo_pa, input logic [63:0] hi_pa,
                                       input logic [63:0] base, input logic [31:0] lim);
    logic [64:0] end_v;
    end_v = {1'b0, base} + {33'd0, lim};
    return (lim != 32'd0) && (({1'b0, hi_pa} >= {1'b0, base}) && ({1'b0, lo_pa} < end_v));
  endfunction

  logic [26:0] crf_mode_sig_q;   // current CSR_CHIM_MODE decode fields (last write)
  logic [26:0] crf_ctx_sig_q;    // decode fields in effect when the UOC was last flushed
  logic [31:0] crf_ctx_vloc_q;   // VLOC mask in effect when the UOC was last flushed
  logic        crf_t0_v_q, crf_t1_v_q, crf_t2_v_q;
  logic [63:3] crf_t0_pa_q, crf_t1_pa_q;
  logic [63:5] crf_t2_pa_q;
  wire  [26:0] crf_mode_sig_c = {host_csr_wdata_i[28:26], host_csr_wdata_i[23:0]};
  wire         crf_t0_hit_c = crf_t0_v_q &&
                              (crf_win_hit({crf_t0_pa_q, 3'b000}, {crf_t0_pa_q, 3'b111}, eff_code_base_c, eff_code_lim32_c) ||
                               crf_win_hit({crf_t0_pa_q, 3'b000}, {crf_t0_pa_q, 3'b111}, chim_cf_base_i, eff_cf_lim32_c));
  wire         crf_t1_hit_c = crf_t1_v_q &&
                              (crf_win_hit({crf_t1_pa_q, 3'b000}, {crf_t1_pa_q, 3'b111}, eff_code_base_c, eff_code_lim32_c) ||
                               crf_win_hit({crf_t1_pa_q, 3'b000}, {crf_t1_pa_q, 3'b111}, chim_cf_base_i, eff_cf_lim32_c));
  wire         crf_t2_hit_c = crf_t2_v_q &&
                              (crf_win_hit({crf_t2_pa_q, 5'd0}, {crf_t2_pa_q, 5'h1F}, eff_code_base_c, eff_code_lim32_c) ||
                               crf_win_hit({crf_t2_pa_q, 5'd0}, {crf_t2_pa_q, 5'h1F}, chim_cf_base_i, eff_cf_lim32_c));
  wire         crf_csr_data_c = (host_csr_addr_i == CSR_CHIM_WDT_QUOTA)  || (host_csr_addr_i == CSR_CHIM_STATUS)     ||
                                (host_csr_addr_i == CSR_CHIM_LOCAL_IDX)  || (host_csr_addr_i == CSR_CHIM_LOCAL_DATA) ||
                                (host_csr_addr_i == CSR_CHIM_TRAP_INFO)  || (host_csr_addr_i == CSR_CHIM_CRC_LIVE)   ||
                                (host_csr_addr_i == CSR_CHIM_GUEST_CNT)  || (host_csr_addr_i == CSR_CHIM_PMU_UOC)    ||
                                (host_csr_addr_i == CSR_CHIM_PMU_SEC)    ||
                                ((host_csr_addr_i >= CSR_CHIM_VPU_PMU)   && (host_csr_addr_i <= CSR_BPU_MISPREDS64)) ||
                                (host_csr_addr_i == CSR_MCU_PWR_STAT)    || (host_csr_addr_i == CSR_FP_OPS64)        ||
                                (host_csr_addr_i == CSR_FP_DUAL64)       ||
                                ((host_csr_addr_i >= CSR_MCU_BUS_ERR)    && (host_csr_addr_i <= CSR_MMU_PMU_FAULT64));
  wire         crf_csr_dirty_c = host_csr_wr_en_i && (
                                   (host_csr_addr_i == CSR_MENVCFG) ||
                                   ((host_csr_addr_i[11:6] == 6'b0111_11) && (host_csr_addr_i != CSR_CHIM_MODE) &&
                                    (host_csr_addr_i != CSR_CHIM_VLOC_MASK) && !crf_csr_data_c));
  wire         crf_ctx_diff_c  = (crf_mode_sig_q != crf_ctx_sig_q) || (chim_vloc_mask_i != crf_ctx_vloc_q);
  wire         crf_hit_now_c   = crf_t0_hit_c || crf_t1_hit_c || crf_t2_hit_c;
  wire         crf_live_tap_c  = uoc_wr_tap0_v_i || uoc_wr_tap1_v_i || uoc_wr_tap2_v_i;
  assign       crf_flush_gf_c  = chim_guest_flush_i &&
                                 (!uoc_keep_allow_i || crf_dirty_q || crf_hit_now_c || crf_live_tap_c ||
                                  crf_ctx_diff_c);

  always_ff @(posedge clk_i) begin : ff_uoc_crf
    if (rst_i) begin
      crf_dirty_q    <= 1'b1;
      crf_mode_sig_q <= '0;
      crf_ctx_sig_q  <= '0;
      crf_ctx_vloc_q <= '0;
      crf_t0_v_q     <= 1'b0;
      crf_t1_v_q     <= 1'b0;
      crf_t2_v_q     <= 1'b0;
      crf_t0_pa_q    <= '0;
      crf_t1_pa_q    <= '0;
      crf_t2_pa_q    <= '0;
    end else begin
      crf_t0_v_q   <= uoc_wr_tap0_v_i;
      crf_t1_v_q   <= uoc_wr_tap1_v_i;
      crf_t2_v_q   <= uoc_wr_tap2_v_i;
      if (uoc_wr_tap0_v_i) crf_t0_pa_q <= uoc_wr_tap0_pa_i;
      if (uoc_wr_tap1_v_i) crf_t1_pa_q <= uoc_wr_tap1_pa_i;
      if (uoc_wr_tap2_v_i) crf_t2_pa_q <= uoc_wr_tap2_pa_i;
      if (host_csr_wr_en_i && (host_csr_addr_i == CSR_CHIM_MODE)) begin
        crf_mode_sig_q <= crf_mode_sig_c;
      end
      if (uoc_flush_c) begin
        crf_ctx_sig_q  <= crf_mode_sig_q;
        crf_ctx_vloc_q <= chim_vloc_mask_i;
      end
      if (uoc_flush_c) crf_dirty_q <= crf_hit_now_c || crf_live_tap_c || crf_csr_dirty_c || !uoc_keep_allow_i;
      else if (crf_hit_now_c || crf_csr_dirty_c || !uoc_keep_allow_i) crf_dirty_q <= 1'b1;
    end
  end
  logic       uoc_rd_en_c;
  logic [31:0] uoc_rd_pc_c;
  logic       uoc_wr_can_c, uoc_wr_en_c, uoc_wr_sext64_c, uoc_wr_is_v128_c;
  logic [3:0] uoc_wr_len_c;
  logic       disp_hi_fault_c;
  logic [31:0] uoc_wr_aux32_c;
  logic       pair_wr_en_c;
  logic       sup_wr_en_c, sup_wr_clr_p2_c, sup_wr_b1_c, sup_reclaim_c, cold_fold_ok_c;
  logic       uoc_wr_way_w;
  logic       fo_sup_fold_v_w, fo_dfe_fold_v_w, fo_in0_hold_pair_w;
  logic [31:0] fo_sup_ir_w, fo_sup_aux32_w;
  logic [3:0]  fo_sup_len_w, fo_sup_msz_w;
  logic       uoc_aux_patch_en_c;
  logic [UOC_IDX_W_LP-1:0] uoc_aux_patch_idx_c;
  logic       uoc_aux_patch_way_c;
  logic [31:0] uoc_aux_patch_dat_c;
  logic       uoc_rd_hit_w, uoc_rd_learn_ok_w, uoc_rd_hit_way_w, uoc_rd_is_mem_w, uoc_rd_is_v128_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [11:0] uoc_rd_hit_idx_w;
  /* verilator lint_on UNUSEDSIGNAL */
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
`ifdef GOWIN_FPGA_FIT
      .pair_wr_en_i     (1'b0),
      .pair_wr_idx_i    (12'd0),
      .pair_wr_way_i    (1'b0),
      .pair_wr_ir_i     (32'd0),
      .pair_wr_len_i    (4'd0),
      .pair_wr_aux32_i  (32'd0),
      .pair_wr_sext64_i (1'b0),
      .pair_wr_msz0_i   (1'b0),
      .pair_wr_is_mem_i (1'b0),
      .aux_patch_en_i   (uoc_aux_patch_en_c),
      .aux_patch_idx_i  (12'(uoc_aux_patch_idx_c)),
      .aux_patch_way_i  (uoc_aux_patch_way_c),
      .aux_patch_dat_i  (uoc_aux_patch_dat_c),
      .sup_wr_en_i      (1'b0),
      .sup_wr_clr_p2_i  (1'b0),
      .sup_wr_b1_i      (1'b0),
      .sup_reclaim_rd_i (1'b0),
      .sup_wr_idx_i     (12'd0),
      .sup_wr_way_i     (1'b0),
      .sup_wr_ir_i      (32'd0),
      .sup_wr_len_i     (4'd0),
      .sup_wr_aux32_i   (32'd0),
      .sup_wr_msz_i     (4'd0),
`else
      .pair_wr_en_i     (pair_wr_en_c),
      .pair_wr_idx_i    (12'(prev_uoc_idx_q)),
      .pair_wr_way_i    (prev_uoc_way_q),
      .pair_wr_ir_i     (uoc_rd_ir_w),
      .pair_wr_len_i    (uoc_rd_len_w),
      .pair_wr_aux32_i  (uoc_rd_aux64_w[31:0]),
      .pair_wr_sext64_i (uoc_rd_aux64_w[63]),
      .pair_wr_msz0_i   (uoc_rd_msz_w[0]),
      .pair_wr_is_mem_i (uoc_rd_is_mem_w),
      .aux_patch_en_i   (uoc_aux_patch_en_c),
      .aux_patch_idx_i  (12'(uoc_aux_patch_idx_c)),
      .aux_patch_way_i  (uoc_aux_patch_way_c),
      .aux_patch_dat_i  (uoc_aux_patch_dat_c),
      .sup_wr_en_i      (sup_wr_en_c),
      .sup_wr_clr_p2_i  (sup_wr_clr_p2_c),
      .sup_wr_b1_i      (sup_wr_b1_c),
      .sup_reclaim_rd_i (sup_reclaim_c),
      .sup_wr_idx_i     (12'(prev_uoc_idx_q)),
      .sup_wr_way_i     (prev_uoc_way_q),
      .sup_wr_ir_i      (fo_sup_ir_w),
      .sup_wr_len_i     (fo_sup_len_w),
      .sup_wr_aux32_i   (fo_sup_aux32_w),
      .sup_wr_msz_i     (fo_sup_msz_w),
`endif
      .wr_way_o         (uoc_wr_way_w),
      .rd_hit_o         (uoc_rd_hit_w),
      .rd_learn_ok_o    (uoc_rd_learn_ok_w),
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

  // Speculative EX branch target & force-mispredict read from OLDEST checkpoint (`spec_head_c`)
  assign fe_spec_br_tgt_o        = {g_pc_hi_q, spec_head_c.br_taken_tgt};
  assign fe_spec_force_mispred_o = spec_head_c.force_mispred;

  // =========================================================================
  // 2B. 4-Entry Sliding Descriptor Window + Opt 5 Micro-Trace Slot-1 Guard
  // =========================================================================
  wire        in0_c0_v_c    = (uoc_rd_ir_w[6:0] == OP_CUSTOM0);
`ifdef GOWIN_FPGA_FIT
  wire        in0_sup_v_c   = 1'b0;
`else
  wire        in0_sup_v_c   = OPT2_FILLOPT_EN && (uoc_rd_ir_w[6:0] == OP_SUPER);
`endif
  wire [2:0]  in0_f3_c      = uoc_rd_ir_w[14:12];
  wire [4:0]  in0_sub_c     = uoc_rd_ir_w[19:15];
  wire        in0_is_trace_ubr_c = in0_c0_v_c && (
                                     ((in0_f3_c == 3'd6) && (
                                        ((in0_sub_c == 5'd2) && (uoc_rd_ir_w[21:20] == 2'd1)) ||
                                        ((in0_sub_c == 5'd6) && uoc_rd_aux64_w[31] && !uoc_rd_aux64_w[30] && uoc_rd_aux64_w[28])
                                     )) ||
                                     ((in0_f3_c == 3'd5) && ((in0_sub_c == 5'd3) || (in0_sub_c == 5'd5)) && uoc_rd_aux64_w[31])
                                   );
  wire        in0_is_trace_cbr_c = (in0_sup_v_c && (uoc_rd_ir_w[9:7] == SUP_CMP_BR)) ||
                                   (in0_c0_v_c && (in0_f3_c == 3'd6) && (
                                      ((in0_sub_c == 5'd2) && (uoc_rd_ir_w[21:20] == 2'd0)) ||
                                      ((in0_sub_c == 5'd6) && uoc_rd_aux64_w[31] && !uoc_rd_aux64_w[30] && !uoc_rd_aux64_w[28]) ||
                                      ((in0_sub_c == 5'd11) && (uoc_rd_aux64_w[15:8] != 8'hBF))
                                   ));
  wire        in0_is_trace_br_c  = in0_is_trace_ubr_c || in0_is_trace_cbr_c;
  logic       shared_code_oob_c;
  logic       v128_code_oob_c;
  logic       g_ibuf_hi_oob_c;
  logic [31:0] bnd_lo32_c;
  // UOC is flushed on any guest_flush/bounds/pc_hi change & fills are gated by !shared_code_oob_c -> hits are always in-bounds!
  wire        in_hit_c       = uoc_pend_q && uoc_rd_hit_w;
  wire        in_learn_hit_c = in_hit_c && uoc_rd_learn_ok_w;
`ifdef GOWIN_FPGA_FIT_NOPAIR
  wire        in_p2_use_c = 1'b0;
  wire        op0_trace_p2_c = 1'b0;
  wire [1:0]  in_cnt_c = {1'b0, in_hit_c};
  wire [31:0] uoc_pend_end0_c = uoc_pend_pc_q + {28'd0, uoc_rd_len_w};
  wire [31:0] in_end_pc_c     = uoc_pend_end0_c;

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
    in0_c.cold     = 1'b0;
    in1_c          = '0;
  end

  wire [2:0] mwin_cnt_c = {2'd0, gbuf_cnt_q} + {2'd0, in_hit_c};
  gbuf_ent_t mwin_c [0:2];
  always_comb begin : comb_mwin
    mwin_c[0] = gbuf_cnt_q ? gbuf0_q : in0_c;
    mwin_c[1] = '0;
    mwin_c[2] = '0;
  end
  wire [31:0] mwin_end_pc_c [0:2];
  assign mwin_end_pc_c[0] = g_pc_q + {28'd0, mwin_c[0].len};
  assign mwin_end_pc_c[1] = mwin_end_pc_c[0];
  assign mwin_end_pc_c[2] = mwin_end_pc_c[0];

  wire        op0_v_c       = gbuf_cnt_q || in_hit_c;
  wire        op1_v_c       = 1'b0;
  wire        op2_v_c       = 1'b0;
`else
  wire        in_p2_use_c = uoc_rd_p2_valid_w &&
                            !(OPT5_TRACE_UOC_EN && in0_is_trace_br_c && ((gbuf_cnt_q != 2'd0) || pred_blk_act_c));
  wire        op0_trace_p2_c = OPT5_TRACE_UOC_EN &&
                               ((gbuf_cnt_q == 2'd2) ? gbuf0_trace_p2_q
                                                     : ((gbuf_cnt_q == 2'd0) && in_hit_c && in0_is_trace_br_c && in_p2_use_c));
  wire [1:0]  in_cnt_c = !in_hit_c ? 2'd0 : (in_p2_use_c ? 2'd2 : 2'd1);
  wire [31:0] uoc_pend_end0_c = uoc_pend_pc_q + {28'd0, uoc_rd_len_w};
  wire [31:0] in_end_pc_c     = uoc_pend_pc_q + {27'd0, ({1'b0, uoc_rd_len_w} + (in_p2_use_c ? {1'b0, uoc_rd_p2_len_w} : 5'd0))};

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
    in0_c.cold     = 1'b0;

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

  wire [2:0] mwin_cnt_c = {1'b0, gbuf_cnt_q} + {1'b0, in_cnt_c};
  gbuf_ent_t mwin_c [0:2];
  always_comb begin : comb_mwin
    mwin_c[0] = (gbuf_cnt_q != 2'd0) ? gbuf0_q : in0_c;
    mwin_c[1] = (gbuf_cnt_q == 2'd2) ? gbuf1_q : (gbuf_cnt_q == 2'd1) ? in0_c : in1_c;
    mwin_c[2] = in1_c; // uoc_rd_en_c only fires when gbuf_cnt<=1, so 3rd op is ALWAYS in1_c (0 mux LUTs!)
  end
  // Sequential in-order PC reconstruction from g_pc_q + 4-bit lens (0 PC bits in gbuf0..3!)
  wire [4:0]  mwin_len01_c  = {1'b0, mwin_c[0].len} + {1'b0, mwin_c[1].len};
  wire [5:0]  mwin_len012_c = {1'b0, mwin_len01_c}  + {2'b0, mwin_c[2].len};
  wire [31:0] mwin_end_pc_c [0:2];
  assign mwin_end_pc_c[0] = g_pc_q + {28'd0, mwin_c[0].len};
  assign mwin_end_pc_c[1] = g_pc_q + {27'd0, mwin_len01_c};
  assign mwin_end_pc_c[2] = g_pc_q + {26'd0, mwin_len012_c};

  // Direct 3-Op Sliding Inspection Window (`op0, op1, op2` — zero front-end elision muxes!)
  wire        op0_v_c       = (mwin_cnt_c >= 3'd1);
  wire        op1_v_c       = (mwin_cnt_c >= 3'd2);
  wire        op2_v_c       = (mwin_cnt_c >= 3'd3);
`endif
  gbuf_ent_t  op0_c, op1_c, op2_c;
  assign op0_c              = mwin_c[0];
  assign op1_c              = mwin_c[1];
  assign op2_c              = mwin_c[2];
  wire [31:0] op0_pc_c      = g_pc_q;
  wire [31:0] op1_pc_c      = mwin_end_pc_c[0];

  wire [63:0] op0_aux64_c   = {{32{op0_c.sext64}}, op0_c.aux32};
  wire [63:0] op1_aux64_c   = {{32{op1_c.sext64}}, op1_c.aux32};
  wire [63:0] op2_aux64_c   = {{32{op2_c.sext64}}, op2_c.aux32};

  wire [2:0]  eff_tos_ptr_c = tos_ptr_q;
  wire [3:0]  eff_rat_cnt_c = rat_cnt_q;
  wire [8:0]  eff_osp_tot_c = osp_total_c;
  wire [7:0]  eff_gcsp_c    = gcsp_q;
  wire [4:0]  eff_tos_r_c   = tos_r_c;
  wire [4:0]  eff_nos_r_c   = nos_r_c;
  wire [4:0]  eff_ths_r_c   = {2'b10, (tos_ptr_q - 3'd2)};
  wire [4:0]  eff_push_r_c  = push_r_c;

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
  wire        pred_pass_c      = !pred_blk_act_c || eval_cond4(pred_blk_q[7:4], live_nzcv_c);
  wire [7:0]  pred_blk_next_c  = (pred_blk_q[2:0] == 3'b000) ? 8'd0 : {pred_blk_q[7:5], pred_blk_q[3:0], 1'b0};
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
  wire [31:0] s_next_pc_c      = mwin_end_pc_c[0];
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
  wire [32:0] s_coff_diff_c  = {1'b0, op0_pc_c} - {1'b0, chim_code_base_i[31:0]};
  wire [23:0] s_coff_c       = s_coff_diff_c[23:0];
  wire        s_coff_oob_c   = s_coff_diff_c[32] || (|s_coff_diff_c[31:24]);
  wire [32:0] s_cf_adr_c     = {1'b0, chim_cf_base_i[31:0]} + {6'd0, s_coff_c, 3'b000};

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
  wire [32:0] cur_coff_diff_c = {1'b0, cur_pc_q} - {1'b0, chim_code_base_i[31:0]};
  wire [23:0] cur_coff_c      = cur_coff_diff_c[23:0];
  wire        cur_coff_oob_c  = cur_coff_diff_c[32] || (|cur_coff_diff_c[31:24]);
  wire [32:0] cur_cf_adr_c    = {1'b0, chim_cf_base_i[31:0]} + {6'd0, cur_coff_c, 3'b000};
  // [R3-A0-P2-01]: 34-bit signed PC-relative offset preserves underflow & >=4 GiB overflow into 66-bit I08!
  wire [32:0] greg_pc_lo_diff_c = {1'b0, eff_pc_c[31:2], 2'b00} - {1'b0, chim_linmem_base_i[31:0]};
  wire [31:0] greg_pc_hi_diff_c = g_pc_hi_q - chim_linmem_base_i[63:32] - {31'd0, greg_pc_lo_diff_c[32]};
  wire        greg_pc_far_oob_c = (greg_pc_hi_diff_c != 32'd0) && (greg_pc_hi_diff_c != 32'hFFFF_FFFF);
  wire [33:0] greg_pc_al4_c     = {greg_pc_hi_diff_c[31], greg_pc_hi_diff_c[31], greg_pc_lo_diff_c[31:0]} + 34'd4;
`ifdef GOWIN_FPGA_FIT
  logic [33:0] greg_pcrel_raw_c;
  always_comb begin : comb_greg_pcrel_raw
    logic [11:0] pr_off12_v;
    logic        pr_sub_v;
    case (eff_ir_c[19:15])
      5'd7:    begin pr_off12_v = eff_greg_w_c[27:16];                                          pr_sub_v = !eff_greg_w_c[7]; end
      5'd6:    begin pr_off12_v = {eff_greg_w_c[10], eff_greg_w_c[30:28], eff_greg_w_c[23:16]}; pr_sub_v =  eff_greg_w_c[7]; end
      5'd10:   begin pr_off12_v = {2'b00, eff_greg_w_c[23:16], 2'b00};                          pr_sub_v = !eff_greg_w_c[7]; end
      default: begin pr_off12_v = {2'b00, eff_greg_w_c[7:0],   2'b00};                          pr_sub_v = 1'b0; end
    endcase
    greg_pcrel_raw_c = pr_sub_v ? (greg_pc_al4_c - {22'd0, pr_off12_v})
                                : (greg_pc_al4_c + {22'd0, pr_off12_v});
  end
`else
  wire [33:0] greg_pcrel_raw_c  = (eff_ir_c[19:15] == 5'd7)
                                ? (eff_greg_w_c[7] ? (greg_pc_al4_c + {22'd0, eff_greg_w_c[27:16]})
                                                   : (greg_pc_al4_c - {22'd0, eff_greg_w_c[27:16]}))
                                : (eff_ir_c[19:15] == 5'd6)
                                ? (eff_greg_w_c[7] ? (greg_pc_al4_c - {22'd0, eff_greg_w_c[10], eff_greg_w_c[30:28], eff_greg_w_c[23:16]})
                                                   : (greg_pc_al4_c + {22'd0, eff_greg_w_c[10], eff_greg_w_c[30:28], eff_greg_w_c[23:16]}))
                                : (eff_ir_c[19:15] == 5'd10)
                                ? (eff_greg_w_c[7] ? (greg_pc_al4_c + {24'd0, eff_greg_w_c[23:16], 2'b00})
                                                   : (greg_pc_al4_c - {24'd0, eff_greg_w_c[23:16], 2'b00}))
                                : (greg_pc_al4_c + {24'd0, eff_greg_w_c[7:0], 2'b00});
`endif
  wire [33:0] greg_pcrel_c      = greg_pc_far_oob_c ? {2'b11, greg_pcrel_raw_c[31:0]} : greg_pcrel_raw_c;
`ifdef GOWIN_FPGA_FIT
  // Match `cap_next_pc_c` (`eff_code_base_c`) when explicit split code/data windows are active without RAS.
  wire [31:0] cur_lr_base_c = (chim_code_lim_i != 32'd0)
                            ? chim_code_base_i[31:0]
                            : ((!chim_op_byte_sel_i && (chim_code_base_i != 64'd0))
                               ? chim_code_base_i[31:0] : chim_linmem_base_i[31:0]);
  wire [31:0] cur_lr_val_c  = (eff_next_pc_c[31:0] - cur_lr_base_c) | 32'd1;
`else
  wire [31:0] cur_lr_val_c = (eff_next_pc_c[31:0] - chim_linmem_base_i[31:0]) | 32'd1;
`endif

  logic signed [31:0] greg_br_disp_c;
`ifdef GOWIN_FPGA_FIT
  always_comb begin : comb_greg_br_disp
    logic signed [31:0] disp_raw_v;
    logic s_v, i1_v, i2_v;
    s_v  = eff_greg_w_c[10];
    i1_v = ~(eff_greg_w_c[29] ^ s_v);
    i2_v = ~(eff_greg_w_c[27] ^ s_v);
    if (eff_ir_c[19:15] == 5'd11) begin
      disp_raw_v = {25'd0, eff_greg_w_c[9], eff_greg_w_c[7:3], 1'b0};
    end else if (eff_ir_c[19:15] == 5'd6) begin
      disp_raw_v = eff_greg_w_c[28]
                 ? {{8{s_v}}, i1_v, i2_v, eff_greg_w_c[9:0], eff_greg_w_c[26:16], 1'b0}
                 : {{12{s_v}}, eff_greg_w_c[27], eff_greg_w_c[29], eff_greg_w_c[5:0], eff_greg_w_c[26:16], 1'b0};
    end else unique case (eff_ir_c[21:20])
      2'd0:    disp_raw_v = {{23{eff_greg_w_c[7]}},  eff_greg_w_c[7:0],  1'b0};
      2'd1:    disp_raw_v = {{20{eff_greg_w_c[10]}}, eff_greg_w_c[10:0], 1'b0};
      default: disp_raw_v = {{8{s_v}}, i1_v, i2_v, eff_greg_w_c[9:0], eff_greg_w_c[26:16], 1'b0};
    endcase
    greg_br_disp_c = disp_raw_v + 32'sd4;
  end
`else
  always_comb begin : comb_greg_br_disp
    logic [9:0]  d10;
    logic [12:0] d13;
    logic [21:0] d22;
    logic [25:0] d26;
    logic s_v, i1_v, i2_v;
    d10  = {eff_greg_w_c[7], eff_greg_w_c[7:0], 1'b0} + 10'd4;
    d13  = {eff_greg_w_c[10], eff_greg_w_c[10:0], 1'b0} + 13'd4;
    s_v  = eff_greg_w_c[10];
    i1_v = ~(eff_greg_w_c[29] ^ s_v);
    i2_v = ~(eff_greg_w_c[27] ^ s_v);
    d22  = {s_v, s_v, eff_greg_w_c[27], eff_greg_w_c[29], eff_greg_w_c[5:0], eff_greg_w_c[26:16], 1'b0} + 22'd4;
    d26  = {s_v, s_v, i1_v, i2_v, eff_greg_w_c[9:0], eff_greg_w_c[26:16], 1'b0} + 26'd4;
    if (eff_ir_c[19:15] == 5'd11) begin
      greg_br_disp_c = {24'd0, eff_greg_w_c[9], eff_greg_w_c[7:3], 1'b0} + 32'd4;
    end else if (eff_ir_c[19:15] == 5'd6) begin
      greg_br_disp_c = eff_greg_w_c[28] ? {{6{d26[25]}}, d26} : {{10{d22[21]}}, d22};
    end else unique case (eff_ir_c[21:20])
      2'd0:    greg_br_disp_c = {{22{d10[9]}}, d10};
      2'd1:    greg_br_disp_c = {{19{d13[12]}}, d13};
      default: greg_br_disp_c = {{6{d26[25]}}, d26};
    endcase
  end
`endif
  wire [31:0] greg_br_tgt_c = eff_pc_c + greg_br_disp_c;
  wire [3:0]  greg_bcc_cc_c = (eff_ir_c[19:15] == 5'd6) ? eff_greg_w_c[9:6] : eff_greg_w_c[11:8];

  // [R2-A0-P2-02]: Vector local call-frame overlap guard & saved vsp / owned-mask lookup
  wire [15:0] cs_vloc_req_c      = ((ftbl_rd_q[34:29] >= 6'd16) ? 16'hFFFF : ~(16'hFFFF << ftbl_rd_q[32:29])) &
                                   chim_vloc_mask_i[15:0];
  wire        cs_vloc_conflict_c = ((vrf_init_lo16_i & cs_vloc_req_c) != 16'd0);
  wire [20:0] ret_vframe_c       = vframe_stk_q[call_sp_q - 4'd1];
  wire [4:0]  ret_vsp_c          = ret_vframe_c[20:16];
  wire [15:0] ret_vloc_own_c     = ret_vframe_c[15:0];

  // Return-stack top unpack (0-cycle bypass over synchronous BSRAM!) + shared sub-op table read
  wire        ret_stk_we_c = !rst_i && !guest_enter_i && guest_active_i && !fe_pipe_abort_i &&
                             (fe_st_q == FE_STREAM_CALL_RD) && !(gcall_is_ind_q && !gcall_phase_q) && !linmem_call_wait_c &&
                             ftbl_rd_q[45] && (call_sp_q < 4'd13) && (osp_total_c >= {4'd0, ftbl_rd_q[28:24]}) &&
                             !cs_vloc_conflict_c;
  wire [31:0] ret_stk_wd_c = {(ftbl_rd_q[36:35] != 2'd0), (osp_total_c[7:0] - {3'd0, ftbl_rd_q[28:24]}),
                              frame_gcsp_base_q[6:0], gcall_ret_off_q[15:0]};
  wire [31:0] ret_top_c    = ret_rd_pend_q ? fe_aux_rd_q : ret_top_q;
  wire [5:0]  eff_subent_c = gsubop_tbl_q[eff_greg_w_c[9:6]];
  wire [5:0]  g1_subent_c  = gsubop_tbl_q[op1_c.aux32[9:6]];
  wire [8:0]  ret_osp_c  = {1'b0, ret_top_c[30:23]};
  wire        ret_ar_c   = ret_top_c[31];
  wire [31:0] ret_rpc_c  = chim_code_base_i[31:0] + {16'd0, ret_top_c[15:0]};

  // Pure Microcode Sequencer Instance (ZERO execution units!)
  logic        seq_uop_v_w, seq_p1_v_w, seq_is_last_w, seq_cap_sh_w, seq_cap_grow_w, seq_cap_pc_w, seq_need_push_w;
  logic [31:0] seq_uop_insn_w, seq_p1_insn_w;
  fe_sideband_t seq_uop_sb_w;
  fe_p1_sb_t    seq_p1_sb_w;
  logic [1:0]  seq_step_inc_w;
  logic [1:0]  seq_need_ops_w;
  logic signed [2:0] seq_stack_delta_w;

  mcu_chimera_ucode_seq #(.OPT1_AGU_EN(OPT1_AGU_EN)) u_ucode_seq (
      .cur_ir_i       (eff_ir_c),
      .greg_word_i    (eff_greg_w_c),
      .gsubop_entry_i (eff_subent_c),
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
      .in_pred_blk_i  (pred_blk_act_c),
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

`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: OPT2 Fill-Time Super-Op Fold disabled (1-wide canonical Pipe-0).
  assign fo_sup_fold_v_w    = 1'b0;
  assign fo_dfe_fold_v_w    = 1'b0;
  assign fo_sup_ir_w        = 32'd0;
  assign fo_sup_len_w       = 4'd0;
  assign fo_sup_aux32_w     = 32'd0;
  assign fo_sup_msz_w       = 4'd0;
  assign fo_in0_hold_pair_w = 1'b0;
`else
  // Opt 2: Flatten gsubop_tbl_q (16 x 6b = 96b) & instantiate Fill-Time Super-Op Fold + Emit Modules (R01 == 0)
  logic [95:0] gsubop_flat_c;
  always_comb begin : comb_gsubop_flat
    for (int k = 0; k < 16; k = k + 1) begin
      gsubop_flat_c[k*6 +: 6] = gsubop_tbl_q[k];
    end
  end
  wire fo_from_cold_c = (fe_st_q == FE_DISPATCH);
  mcu_chimera_fillopt_fold #(.OPT1_AGU_EN(OPT1_AGU_EN)) u_fillopt_fold (
      .prev_ir_i        (prev_uoc_ir_q),
      .prev_len_i       (prev_uoc_len_q),
      .prev_aux32_i     (prev_uoc_aux32_q),
      .prev_msz_i       (prev_uoc_msz_q),
      .prev_sext64_i    (prev_uoc_sext64_q),
      .next_ir_i        (fo_from_cold_c ? cur_ir_q        : uoc_rd_ir_w),
      .next_len_i       (fo_from_cold_c ? uoc_wr_len_c    : uoc_rd_len_w),
      .next_aux32_i     (fo_from_cold_c ? uoc_wr_aux32_c  : uoc_rd_aux64_w[31:0]),
      .next_msz_i       (fo_from_cold_c ? cur_nano_msz_q  : uoc_rd_msz_w),
      .next_sext64_i    (fo_from_cold_c ? uoc_wr_sext64_c : uoc_rd_aux64_w[63]),
      .chim_vloc_mask_i (chim_vloc_mask_i),
      .gsubop_flat_i    (gsubop_flat_c),
      .sup_fold_v_o     (fo_sup_fold_v_w),
      .dfe_fold_v_o     (fo_dfe_fold_v_w),
      .sup_ir_o         (fo_sup_ir_w),
      .sup_len_o        (fo_sup_len_w),
      .sup_aux32_o      (fo_sup_aux32_w),
      .sup_msz_o        (fo_sup_msz_w),
      .in0_hold_pair_o  (fo_in0_hold_pair_w)
  );
`endif

  logic        sup0_is_uop_w, sup0_is_cmp_br_w, sup0_cmp_is_if_w, sup0_if_has_else_w, sup0_if_keep_w;
  logic        sup0_is_mrk_w, sup0_mrk_end_w, sup0_can_f1_alu_w, sup0_wr_v_w, sup0_p1_v_w, t2_sup_ok_w;
  logic        sup0_need_pop_w, sup0_u1_w, sup0_u2_w;
  logic [4:0]  sup0_br_depth_w, sup0_wr_reg_w, sup0_r1_w, sup0_r2_w;
  logic [31:0] sup0_if_tgt_w, sup0_p0_insn_w, sup0_p1_insn_w, t2_sup_p1_insn_w;
  logic [2:0]  sup0_mrk_cnt_w;
  logic [1:0]  sup0_need_push_w;
  logic [3:0]  sup0_wr_bank_w, sup0_r1b_w, sup0_r2b_w;
  fe_sideband_t sup0_p0_sb_w;
  fe_p1_sb_t    sup0_p1_sb_w, t2_sup_p1_sb_w;
  logic signed [2:0] sup0_delta_w, t2_sup_delta_w;

`ifdef GOWIN_FPGA_FIT
  wire s_sup_v_c         = 1'b0;
`else
  wire s_sup_v_c         = OPT2_FILLOPT_EN && (op0_c.ir[6:0] == OP_SUPER);
`endif
  wire op0_is_sup_mrk_c  = s_sup_v_c && (op0_c.ir[9:7] == SUP_MRK_RUN);
  wire [2:0] op0_sup_mrk_cnt_c = op0_c.ir[13:11];
  wire [7:0] s_gc_avail_c = eff_gcsp_c - frame_gcsp_base_q;
  wire s_sup_mrk_end_c   = op0_is_sup_mrk_c &&  op0_c.ir[10];
  wire s_sup_mrk_blk_c   = op0_is_sup_mrk_c && !op0_c.ir[10];
  wire s_sup_end_full_c  = s_sup_mrk_end_c && (s_gc_avail_c >= {5'd0, op0_sup_mrk_cnt_c});
  wire s_sup_blk_fast_c  = s_sup_mrk_blk_c && (({1'b0, eff_gcsp_c} + 9'd2) <= 9'd128);

  wire s_is_drop_c       = s_c0_v_c && (s_f3_c == 3'd0) && (s_sub_c == 5'd4);
  wire s_is_block_c      = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd0) && (eff_gcsp_c < 8'd128);
  wire s_is_loop_c       = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd1) && (eff_gcsp_c < 8'd128);
  wire s_is_end_fast_c   = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd4) && (eff_gcsp_c > frame_gcsp_base_q);

  wire s0_lget_c         = s_c0_v_c && (s_f3_c == 3'd2) && (s_sub_c[2:0] == 3'd0) && !s_loc_vec_c;
  wire s0_ltee_sw_c      = s_c0_v_c && (s_f3_c == 3'd2) && (s_sub_c[2:0] == 3'd2) && !s_loc_vec_c &&
                           (eff_rat_cnt_c != 4'd0) && (frame_bank_c <= 4'd5) && !op0_c.ir[24];
  wire s0_gget_c         = s_c0_v_c && (s_f3_c == 3'd2) && (s_sub_c[2:0] == 3'd4);
  wire s0_const_c        = s_c0_v_c && (s_f3_c == 3'd1);
  wire s0_msz_c          = s_c0_v_c && (s_f3_c == 3'd2) && (s_sub_c[2:0] == 3'd6);
  wire s0_reg_push_c     = s0_lget_c || s0_gget_c;
  wire s0_push_any_c     = s0_reg_push_c || s0_const_c || s0_msz_c;
  wire [3:0] s0_src_bank_c = s0_lget_c ? frame_bank_c : BANK_WORK;
  wire [4:0] s0_src_reg_c  = s0_lget_c ? op0_c.ir[24:20] : (5'd1 + {2'd0, op0_c.aux32[2:0]});

  // 2-entry exact speculative + 3-stage linmem gcstk/ostack push safety (never overwrites any in-flight checkpoint!)
  wire lm_gc_push_safe_c   = (!id_lm_v_q  || (eff_gcsp_c >= id_lm_ckpt_q.gcsp)) &&
                             (!ex_lm_v_q  || (eff_gcsp_c >= ex_lm_ckpt_q.gcsp)) &&
                             (!mem_lm_v_q || (eff_gcsp_c >= mem_lm_ckpt_q.gcsp));
  wire lm_osp_push_safe_c  = (!id_lm_v_q  || (osp_mem_q  >= id_lm_ckpt_q.osp_mem)) &&
                             (!ex_lm_v_q  || (osp_mem_q  >= ex_lm_ckpt_q.osp_mem)) &&
                             (!mem_lm_v_q || (osp_mem_q  >= mem_lm_ckpt_q.osp_mem));
  wire spec_gc_push_safe_c = lm_gc_push_safe_c && (!spec_active_c || (
                               (eff_gcsp_c >= spec_head_c.gcsp_save)
`ifndef GOWIN_FPGA_FIT
                               && ((spec_cnt_q < 2'd2) || (eff_gcsp_c >= spec_h1_c.gcsp_save))
`endif
                             ));

  // Opt 3: Zero-duplicate u_fillopt_emit input mux for OP_SUPER T2-SWAP, Push+OP_SUPER Swap, and W-PRE-MRK!
  function automatic logic is_tos_sup_fn(
    input logic [9:0] ir9_0, input logic ir14, input logic ir19, input logic ir24, input logic ir29, input logic aux9
  );
    return (ir9_0[6:0] == OP_SUPER) && (
             ((ir9_0[9:7] == SUP_ALU_RI) && ir24 && ir14) ||
             ((ir9_0[9:7] == SUP_ALU_RR) && aux9) ||
             ((ir9_0[9:7] == SUP_MEM_LD) && !ir29 && ir19) ||
             ((ir9_0[9:7] == SUP_CMP_BR) && ir24 && ir19)
           );
  endfunction
  wire op0_is_tos_sup_c  = is_tos_sup_fn(op0_c.ir[9:0], op0_c.ir[14], op0_c.ir[19], op0_c.ir[24], op0_c.ir[29], op0_c.aux32[9]);
  wire op1_is_tos_sup_c  = is_tos_sup_fn(op1_c.ir[9:0], op1_c.ir[14], op1_c.ir[19], op1_c.ir[24], op1_c.ir[29], op1_c.aux32[9]);
  wire op0_p1_sup_c      = OPT2_FILLOPT_EN && s_sup_v_c && !op0_is_tos_sup_c && (
                             ((op0_c.ir[9:7] == SUP_ALU_RR) && (op0_c.aux32[1:0] == 2'd0) && (op0_c.aux32[3:2] != 2'd3) && (op0_c.aux32[8:6] <= 3'd4)) ||
                             ((op0_c.ir[9:7] == SUP_ALU_RI) && ((op0_c.ir[21:20] == 2'd0) || (op0_c.ir[21:20] == 2'd3)) &&
                              (op0_c.ir[23:22] != 2'd3))
                           );
  wire op0_p1_sup_push_c = (op0_c.ir[9:7] == SUP_ALU_RR) ? (op0_c.aux32[3:2] == 2'd0) : (op0_c.ir[23:22] == 2'd0);
  wire op1_p0_only_sup_c = OPT2_FILLOPT_EN && op1_v_c && (op1_c.ir[6:0] == OP_SUPER) && !op1_is_tos_sup_c && (
                             (op1_c.ir[9:7] == SUP_MEM_LD) ||
                             (op1_c.ir[9:7] == SUP_MEM_ST) ||
                             ((op1_c.ir[9:7] == SUP_ALU_RR) && (op1_c.aux32[1:0] != 2'd0) && (op1_c.aux32[3:2] != 2'd3)) ||
                             ((op1_c.ir[9:7] == SUP_ALU_RI) && ((op1_c.ir[21:20] == 2'd1) || (op1_c.ir[21:20] == 2'd2)) &&
                              (op1_c.ir[23:22] != 2'd3))
                           );
  wire op1_any_uop_sup_c = OPT2_FILLOPT_EN && op1_v_c && (op1_c.ir[6:0] == OP_SUPER) && !op1_is_tos_sup_c &&
                           (op1_c.ir[9:7] != SUP_CMP_BR) && (op1_c.ir[9:7] != SUP_MRK_RUN);
  wire op1_ltee_sup_c    = OPT2_FILLOPT_EN && op1_v_c && (op1_c.ir[6:0] == OP_SUPER) && (
                             (op1_c.ir[9:7] == SUP_MEM_LD) ||
                             (op1_c.ir[9:7] == SUP_MEM_ST) ||
                             ((op1_c.ir[9:7] == SUP_ALU_RR) && (op1_c.aux32[3:2] != 2'd3)) ||
                             ((op1_c.ir[9:7] == SUP_ALU_RI) && (op1_c.ir[23:22] != 2'd3))
                           );
  wire op0_pre_mrk_c     = OPT3_RESCHED_EN && !spec_gcsp_pend_c && (
                             (s_is_block_c && spec_gc_push_safe_c) ||
                             (s_is_loop_c  && spec_gc_push_safe_c) ||
                             (s_sup_blk_fast_c && spec_gc_push_safe_c) ||
                             s_is_end_fast_c || s_sup_end_full_c
                           );
  wire [2:0] op0_pre_mrk_cnt_c = s_sup_blk_fast_c ? 3'd2 : s_sup_end_full_c ? op0_sup_mrk_cnt_c : 3'd1;
  wire        op0_trace_br_c   = OPT5_TRACE_UOC_EN && op0_trace_p2_c && !pred_blk_act_c && !spec_gcsp_pend_c &&
                                 s_c0_v_c && (s_f3_c == 3'd5) && ((s_sub_c == 5'd3) || (s_sub_c == 5'd5)) && op0_c.aux32[31] &&
                                 (eff_gcsp_c >= (frame_gcsp_base_q + ((s_sub_c == 5'd3) ? 8'd1 : (op0_c.aux32[30] ? op0_c.ir[27:20] : (op0_c.ir[27:20] + 8'd1)))));
  wire fe_sup_swap_try_c   = OPT3_RESCHED_EN && !op0_trace_p2_c && op0_p1_sup_c && op1_p0_only_sup_c;
  wire fe_push_swap_try_c  = OPT3_RESCHED_EN && !op0_trace_p2_c && s0_push_any_c && op1_p0_only_sup_c;
  wire fe_ltee_swap_try_c  = OPT3_RESCHED_EN && !op0_trace_p2_c && s0_ltee_sw_c && op1_ltee_sup_c;
  wire fe_premrk_sup_try_c = (op0_pre_mrk_c || op0_trace_br_c) && op1_any_uop_sup_c;
  wire emit_use_op1_c      = fe_sup_swap_try_c || fe_push_swap_try_c || fe_ltee_swap_try_c || fe_premrk_sup_try_c;

  wire p0_seq_wr_v_c     = (seq_uop_insn_w[6:0] != mosaic_pkg::OP_STORE) &&
                           ((seq_uop_insn_w[6:0] != mosaic_pkg::OP_BRANCH) || seq_uop_sb_w.cmp_to_rd);
  wire p0_t2s_wr_v_c     = s_sup_v_c ? sup0_wr_v_w    : p0_seq_wr_v_c;
  wire [3:0] p0_t2s_bk_c = s_sup_v_c ? sup0_wr_bank_w : seq_uop_sb_w.rd_bank;
  wire [4:0] p0_t2s_rg_c = s_sup_v_c ? sup0_wr_reg_w  : seq_uop_insn_w[11:7];
  wire signed [2:0] p0_t2s_dl_c = s_sup_v_c ? sup0_delta_w : seq_stack_delta_w;

`ifdef GOWIN_FPGA_FIT
  assign sup0_is_uop_w      = 1'b0;
  assign sup0_is_cmp_br_w   = 1'b0;
  assign sup0_cmp_is_if_w   = 1'b0;
  assign sup0_br_depth_w    = 5'd0;
  assign sup0_if_tgt_w      = 32'd0;
  assign sup0_if_has_else_w = 1'b0;
  assign sup0_if_keep_w     = 1'b0;
  assign sup0_is_mrk_w      = 1'b0;
  assign sup0_mrk_end_w     = 1'b0;
  assign sup0_mrk_cnt_w     = 3'd0;
  assign sup0_need_pop_w    = 1'b0;
  assign sup0_need_push_w   = 2'd0;
  assign sup0_can_f1_alu_w  = 1'b0;
  assign sup0_wr_v_w        = 1'b0;
  assign sup0_wr_bank_w     = 4'd0;
  assign sup0_wr_reg_w      = 5'd0;
  assign sup0_u1_w          = 1'b0;
  assign sup0_r1b_w         = 4'd0;
  assign sup0_r1_w          = 5'd0;
  assign sup0_u2_w          = 1'b0;
  assign sup0_r2b_w         = 4'd0;
  assign sup0_r2_w          = 5'd0;
  assign sup0_p0_insn_w     = 32'h0000_0013;
  assign sup0_p0_sb_w       = '0;
  assign sup0_p1_v_w        = 1'b0;
  assign sup0_p1_insn_w     = 32'h0000_0013;
  assign sup0_p1_sb_w       = '0;
  assign sup0_delta_w       = 3'sd0;
  assign t2_sup_ok_w        = 1'b0;
  assign t2_sup_p1_insn_w   = 32'h0000_0013;
  assign t2_sup_p1_sb_w     = '0;
  assign t2_sup_delta_w     = 3'sd0;
`else
  mcu_chimera_fillopt_emit u_fillopt_emit (
      .op0_ir_i           (emit_use_op1_c ? op1_c.ir    : op0_c.ir),
      .op0_aux32_i        (emit_use_op1_c ? op1_c.aux32 : op0_c.aux32),
      .op0_msz_i          (emit_use_op1_c ? op1_c.msz   : op0_c.msz),
      .op1_v_i            (OPT2_FILLOPT_EN && (fe_sup_swap_try_c ? 1'b1 : (!emit_use_op1_c && op1_v_c))),
      .op1_ir_i           (fe_sup_swap_try_c ? op0_c.ir    : op1_c.ir),
      .op1_aux32_i        (fe_sup_swap_try_c ? op0_c.aux32 : op1_c.aux32),
      .frame_bank_i       (frame_bank_c),
      .tos_ptr_i          (eff_tos_ptr_c),
      .rat_cnt_i          (eff_rat_cnt_c),
      .chim_code_base_i   (chim_code_base_i[31:0]),
      .p0_wr_v_i          (p0_t2s_wr_v_c),
      .p0_wr_bank_i       (p0_t2s_bk_c),
      .p0_wr_reg_i        (p0_t2s_rg_c),
      .p0_delta_i         (p0_t2s_dl_c),
      .sup0_push_off_i    (fe_push_swap_try_c || (fe_sup_swap_try_c && op0_p1_sup_push_c)),
      .t2_sup_swap_i      (fe_sup_swap_try_c),
      .sup0_is_uop_o      (sup0_is_uop_w),
      .sup0_is_cmp_br_o   (sup0_is_cmp_br_w),
      .sup0_cmp_is_if_o   (sup0_cmp_is_if_w),
      .sup0_br_depth_o    (sup0_br_depth_w),
      .sup0_if_tgt_o      (sup0_if_tgt_w),
      .sup0_if_has_else_o (sup0_if_has_else_w),
      .sup0_if_keep_o     (sup0_if_keep_w),
      .sup0_is_mrk_o      (sup0_is_mrk_w),
      .sup0_mrk_end_o     (sup0_mrk_end_w),
      .sup0_mrk_cnt_o     (sup0_mrk_cnt_w),
      .sup0_need_pop_o    (sup0_need_pop_w),
      .sup0_need_push_o   (sup0_need_push_w),
      .sup0_can_f1_alu_o  (sup0_can_f1_alu_w),
      .sup0_wr_v_o        (sup0_wr_v_w),
      .sup0_wr_bank_o     (sup0_wr_bank_w),
      .sup0_wr_reg_o      (sup0_wr_reg_w),
      .sup0_u1_o          (sup0_u1_w),
      .sup0_r1b_o         (sup0_r1b_w),
      .sup0_r1_o          (sup0_r1_w),
      .sup0_u2_o          (sup0_u2_w),
      .sup0_r2b_o         (sup0_r2b_w),
      .sup0_r2_o          (sup0_r2_w),
      .sup0_p0_insn_o     (sup0_p0_insn_w),
      .sup0_p0_sb_o       (sup0_p0_sb_w),
      .sup0_p1_v_o        (sup0_p1_v_w),
      .sup0_p1_insn_o     (sup0_p1_insn_w),
      .sup0_p1_sb_o       (sup0_p1_sb_w),
      .sup0_delta_o       (sup0_delta_w),
      .t2_sup_ok_o        (t2_sup_ok_w),
      .t2_sup_p1_insn_o   (t2_sup_p1_insn_w),
      .t2_sup_p1_sb_o     (t2_sup_p1_sb_w),
      .t2_sup_delta_o     (t2_sup_delta_w)
  );
`endif

  // Solo Slot-0 OP_SUPER view (uses t2_sup_p1_* when fe_sup_swap_try_c falls back to solo op0 on hazard!)
  fe_sideband_t solo_sup0_sb_c;
  always_comb begin : comb_solo_sup0_sb
    if (fe_sup_swap_try_c) begin
      solo_sup0_sb_c                 = '0;
      solo_sup0_sb_c.r1_bank         = t2_sup_p1_sb_w.r1_bank;
      solo_sup0_sb_c.r2_bank         = t2_sup_p1_sb_w.r2_bank;
      solo_sup0_sb_c.rd_bank         = t2_sup_p1_sb_w.rd_bank;
      solo_sup0_sb_c.imm_override    = t2_sup_p1_sb_w.imm_override;
      solo_sup0_sb_c.imm_val         = {{32{t2_sup_p1_sb_w.imm_sext64}}, t2_sup_p1_sb_w.imm_val};
      solo_sup0_sb_c.zext32          = t2_sup_p1_sb_w.zext32;
      solo_sup0_sb_c.guest_commit    = 1'b1;
      solo_sup0_sb_c.guest_extra_ret = {1'b0, t2_sup_p1_sb_w.guest_extra_ret};
    end else begin
      solo_sup0_sb_c = sup0_p0_sb_w;
    end
  end
  wire        solo_sup0_is_uop_c    = fe_sup_swap_try_c ? 1'b1 : (!emit_use_op1_c && sup0_is_uop_w);
  wire        solo_sup0_need_pop_c  = !fe_sup_swap_try_c && !emit_use_op1_c && sup0_need_pop_w;
  wire [1:0]  solo_sup0_need_push_c = fe_sup_swap_try_c ? {1'b0, op0_p1_sup_push_c} : sup0_need_push_w;
  wire [31:0] solo_sup0_insn_c      = fe_sup_swap_try_c ? t2_sup_p1_insn_w : sup0_p0_insn_w;
  wire        solo_sup0_p1_v_c      = fe_sup_swap_try_c ? 1'b0             : sup0_p1_v_w;
  wire signed [2:0] solo_sup0_delta_c = fe_sup_swap_try_c ? t2_sup_delta_w : sup0_delta_w;

  // Fast Stream Eligibility Classification (uses eff_rat_cnt_c / eff_gcsp_c for seamless Slot-0 elision!)
  wire s_sup_rat_ok_c   = ({1'b0, eff_rat_cnt_c} + {3'd0, solo_sup0_need_push_c}) <= 5'd8;
  wire s_sup_pop_ok_c   = !solo_sup0_need_pop_c || (eff_rat_cnt_c != 4'd0) || (osp_mem_q == 9'd0);
  wire s_sup_uop_ok_c   = s_sup_v_c && !op0_is_sup_mrk_c && solo_sup0_is_uop_c && s_sup_rat_ok_c && s_sup_pop_ok_c;
  wire s_sup_spill_c    = s_sup_v_c && !op0_is_sup_mrk_c && solo_sup0_is_uop_c && !s_sup_rat_ok_c;
  wire s_sup_fill_c     = s_sup_v_c && !op0_is_sup_mrk_c &&
                          (solo_sup0_is_uop_c || (!emit_use_op1_c && sup0_is_cmp_br_w)) &&
                          solo_sup0_need_pop_c && (eff_rat_cnt_c == 4'd0) && (osp_mem_q != 9'd0);
  wire s_sup_cmp_br_c   = s_sup_v_c && !emit_use_op1_c && sup0_is_cmp_br_w && spec_can_br_c &&
                          (!sup0_need_pop_w || (eff_rat_cnt_c != 4'd0) || (osp_mem_q == 9'd0)) &&
                          (!sup0_cmp_is_if_w || ((eff_gcsp_c < 8'd128) && spec_gc_push_safe_c));

  wire s_is_if_c        = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd2) && (eff_gcsp_c < 8'd128) && (eff_rat_cnt_c != 4'd0);
  wire s_is_if_fill_c   = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd2) && (eff_gcsp_c < 8'd128) && (eff_rat_cnt_c == 4'd0) && (osp_mem_q != 9'd0);
  wire s_is_else_c      = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd3);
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
  // 32-Entry Single-SP Structured Jump-Table Target Cache Lookup (shared in fe_aux_mem[0..31], 100% bijective!)
`ifdef GOWIN_FPGA_FIT
  wire [4:0]  bt_ridx_c    = 5'd0;
  wire [7:0]  bt_gdrop_c   = 8'd0;
  wire [31:0] bt_tgt_pc_c  = 32'd0;
  wire        bt_hit_ok_c  = 1'b0;
`else
  wire [4:0]  bt_ridx_c    = s_coff_c[4:0] ^ live_tos32_c[4:0];
  wire [7:0]  bt_gdrop_c   = {5'd0, fe_aux_rd_q[17:15]};
  wire [31:0] bt_tgt_pc_c  = chim_code_base_i[31:0] + {17'd0, fe_aux_rd_q[14:0]};
  wire        bt_hit_ok_c  = (cur_coff_c[23:14] == 10'd0) && (cur_const_q[31:5] == 27'd0) &&
                             bt_v_q[bt_ridx_q] && (fe_aux_rd_q[31:23] == cur_coff_c[13:5]) &&
                             (fe_aux_rd_q[22:18] == cur_const_q[4:0]) &&
                             (gcsp_q >= (frame_gcsp_base_q + bt_gdrop_c));
`endif
  // Shared single 32b code-base target adder for Slot-0 `br`/`else`/`if`
  wire [15:0] s_if_off16_c = (op0_c.aux32[31:16] != 16'd0) ? op0_c.aux32[31:16] : op0_c.aux32[15:0];
  wire [23:0] s_cb_off24_c = s_is_if_c ? {8'd0, s_if_off16_c} : op0_c.aux32[23:0];
  wire [31:0] s_cb_tgt_c   = chim_code_base_i[31:0] + {8'd0, s_cb_off24_c};
  wire [31:0] s_br_cached_tgt_c = s_cb_tgt_c;
  // Compact UOC patch location match (same-cycle in0_c bypass OR 1-entry br_loc_*_q!)
  wire        in0_is_br_loc_c = in_learn_hit_c && (in0_c.ir[6:0] == OP_CUSTOM0) &&
                                (in0_c.ir[14:12] == 3'd5) &&
                                ((in0_c.ir[19:15] == 5'd3) || (in0_c.ir[19:15] == 5'd5)) && !in0_c.aux32[31];
  wire        sbr_loc_now_c   = in0_is_br_loc_c && (op0_pc_c[15:0] == uoc_pend_pc_q[15:0]);
  wire        sbr_loc_hit_c   = sbr_loc_now_c || (br_loc_v_q && (op0_pc_c[15:0] == br_loc_pc_q));
  wire [UOC_IDX_W_LP-1:0] sbr_loc_idx_c = sbr_loc_now_c ? uoc_rd_hit_idx_w[UOC_IDX_W_LP-1:0] : br_loc_idx_q;
  wire        sbr_loc_way_c   = sbr_loc_now_c ? uoc_rd_hit_way_w : br_loc_way_q;
  wire s_is_call_c      = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd9);
  wire s_is_call_ind_c  = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd10) &&
                          ((eff_rat_cnt_c != 4'd0) || (osp_mem_q == 9'd0));
  wire s_is_cind_fill_c = s_c0_v_c && (s_f3_c == 3'd5) && (s_sub_c == 5'd10) && (eff_rat_cnt_c == 4'd0) && (osp_mem_q != 9'd0);
  wire s_is_greg_b_c    = s_c0_v_c && (s_f3_c == 3'd6) && (
                            ((s_sub_c == 5'd2) && (op0_c.ir[21:20] == 2'd1)) ||
                            ((s_sub_c == 5'd6) && op0_c.aux32[31] && !op0_c.aux32[30] && op0_c.aux32[28])
                          );
  wire s_is_greg_bcc_c  = s_c0_v_c && (s_f3_c == 3'd6) && (
                            ((s_sub_c == 5'd2) && (op0_c.ir[21:20] == 2'd0)) ||
                            ((s_sub_c == 5'd6) && op0_c.aux32[31] && !op0_c.aux32[30] && !op0_c.aux32[28])
                          );
  wire s_is_greg_bl_c   = (eff_ir_c[6:0] == OP_CUSTOM0) && (eff_ir_c[14:12] == 3'd6) && (
                            ((eff_ir_c[19:15] == 5'd2) && (eff_ir_c[21:20] == 2'd2)) ||
                            ((eff_ir_c[19:15] == 5'd6) && eff_greg_w_c[31] && eff_greg_w_c[30] && eff_greg_w_c[28])
                          );
  wire s_is_greg_bx_lr_c= s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd2) &&
                          (op0_c.ir[21:20] == 2'd3) && !op0_c.aux32[7] && (op0_c.aux32[6:3] == 4'd14);
  wire s_is_greg_blx_c  = s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd2) &&
                          (op0_c.ir[21:20] == 2'd3) && op0_c.aux32[7];
  wire s_is_ras_bx_c    = s_is_greg_bx_lr_c && bpu_g_ras_valid_i && spec_can_br_c;
  wire [31:0] ras_exp_lr32_c = (bpu_g_ras_top_i - chim_linmem_base_i[31:0]) | 32'd1;
  wire s_is_pp_c        = s_c0_v_c && (s_f3_c == 3'd6) &&
                          ((s_sub_c == 5'd3) || ((s_sub_c == 5'd10) && !op0_c.aux32[6]));
  wire s_is_greg_cbz_c  = s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd11) && (op0_c.aux32[15:8] != 8'hBF);
  wire s_is_greg_it_c   = s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd11) && (op0_c.aux32[15:8] == 8'hBF);

  wire s_if_push_gc_c   = (live_tos32_c != 32'd0) || (op0_c.aux32[31:16] != 16'd0);
  wire [31:0] s_if_next_pc_c   = (live_tos32_c != 32'd0) ? s_next_pc_c : s_cb_tgt_c;
  wire [31:0] s_if_taken_tgt_c = s_cb_tgt_c;

  wire s_ret_1cyc_c     = !ret_ar_c || (eff_osp_tot_c == (ret_osp_c + 9'd1));
  wire s_ret_no_osp_c   = s_ret_1cyc_c && (ret_ar_c || (eff_osp_tot_c == ret_osp_c)) && (ret_vloc_own_c == 16'd0);

  wire s_is_0uop_fast_c = s_is_drop_c || s_is_block_c || s_is_loop_c || s_is_if_c || s_is_else_c ||
                          s_is_end_fast_c || s_is_ret_fast_c || s_is_br_c || s_is_br_if_c || s_is_br_tbl_c ||
                          s_is_call_c || s_is_call_ind_c || s_is_greg_b_c || s_is_greg_bcc_c || s_is_pp_c ||
                          s_is_greg_it_c || s_sup_mrk_end_c || s_sup_mrk_blk_c;

  wire s_g32_rotx_c      = s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd5) &&
                           (op0_c.aux32[21:20] == 2'd3) && ({op0_c.aux32[30:28], op0_c.aux32[23:22]} == 5'd0);
  wire s_seq_needs_cin_c = (seq_uop_sb_w.alu_ext_v &&
                           ((seq_uop_sb_w.alu_ext_op == ALU_EXT_ADD_CARRY) ||
                            (seq_uop_sb_w.alu_ext_op == ALU_EXT_SUB_BORROW) ||
                            (seq_uop_sb_w.alu_ext_op == ALU_EXT_ALU_FLAGS_ADD) ||
                            (seq_uop_sb_w.alu_ext_op == ALU_EXT_ALU_FLAGS_SUB))) ||
                           s_g32_rotx_c;
  wire s_seq_class_ok_c  = s_c0_v_c && !s_is_drop_c && !s_loc_vec_c &&
                           !((s_f3_c == 3'd0) && (s_sub_c == 5'd8)) &&
                           (s_f3_c != 3'd4) && (s_f3_c != 3'd5) && (s_f3_c != 3'd7) &&
                           !s_is_greg_b_c && !s_is_greg_bcc_c && !s_is_pp_c && !s_is_greg_cbz_c && !s_is_greg_it_c;
  wire s_need_rat_spill_c= (s_seq_class_ok_c && seq_uop_v_w && !seq_cap_grow_w &&
                            seq_need_push_w && (eff_rat_cnt_c == 4'd8)) || s_sup_spill_c;
  wire s_need_rat_fill_c = ((s_seq_class_ok_c && seq_uop_v_w && !seq_cap_grow_w &&
                            (eff_rat_cnt_c < {2'b00, seq_need_ops_w}) && (osp_mem_q != 9'd0)) &&
                           !s_need_rat_spill_c) ||
                           s_is_if_fill_c || s_is_br_if_fill_c || s_is_br_tbl_fill_c || s_is_cind_fill_c || s_sup_fill_c;
  wire s_rat_ok_c        = !(seq_need_push_w && (eff_rat_cnt_c == 4'd8)) &&
                           !((eff_rat_cnt_c < {2'b00, seq_need_ops_w}) && (osp_mem_q != 9'd0));
  wire s_uop_stream_ok_c = s_seq_class_ok_c && seq_uop_v_w && !seq_cap_grow_w && s_rat_ok_c;
  wire s_cin_wait_c      = !spec_active_c && s_uop_stream_ok_c && s_seq_needs_cin_c && nzcv_wait_c;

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
  // =========================================================================
`ifdef GOWIN_FPGA_FIT_NOPAIR
  // GW5AST-138B FPGA-Fit: 2-op/3-op macro-fusion & pair decoder completely bypassed (-4k+ Logic);
  // 1-op/cyc FE_STREAM executes op0_c directly with full predicated-block execution preserved!
  wire [31:0] p2_next_pc_c    = mwin_end_pc_c[0];
  wire [31:0] p2_greg_w_c     = 32'd0;
  wire [31:0] p2_bcc_tgt_c    = 32'd0;
  wire [31:0] p2_if_tgt_c     = 32'd0;
  wire [23:0] p2_coff_c       = 24'd0;
  wire [2:0]  g0_fmt_c        = op0_c.ir[27:25];
  wire        g0_usesub_c     = op0_c.ir[29];
  wire [5:0]  g0_subent_c     = eff_subent_c;
  wire [3:0]  g0_fn_c         = g0_usesub_c ? g0_subent_c[3:0]
                              : ((g0_fmt_c == 3'd6) ? (op0_c.aux32[7] ? 4'd2 : 4'd1)
                              : ((g0_fmt_c == 3'd7) && op0_c.ir[30]) ? 4'd0
                              : op0_c.ir[24:21]);
  wire        s_ex_pred_ok_c  = pred_blk_act_c && (step_q == 4'd0) && s_c0_v_c && (s_f3_c == 3'd6) &&
                                seq_uop_v_w && seq_is_last_w && !seq_cap_pc_w && !seq_cap_sh_w && !seq_p1_v_w &&
                                !s_seq_needs_cin_c && !s_is_greg_bl_c && (
                                  ((s_sub_c == 5'd0) && (g0_fn_c != 4'd9) && (g0_fn_c != 4'd13) && (g0_fn_c != 4'd14)) ||
                                  ((s_sub_c == 5'd4) && !op0_c.ir[20]) ||
                                  (s_sub_c == 5'd5) ||
                                  ((s_sub_c == 5'd6) && !op0_c.aux32[31]) ||
                                  ((s_sub_c == 5'd8) && (op0_c.aux32[7:4] != 4'b1001))
                                );
  wire        pred_blk_wait_c = pred_blk_act_c && !s_ex_pred_ok_c && nzcv_wait_c;
  wire        pred_blk_skip_c = pred_blk_act_c && !s_ex_pred_ok_c && !nzcv_wait_c && !pred_pass_c;

  wire        iss_valid_c         = 1'b0;
  wire        iss_t2_it_c         = 1'b0;
  wire [1:0]  iss_cnt_c           = 2'd2;
  wire [31:0] iss_p0_pc_c         = 32'd0;
  wire signed [2:0] iss_swap_p1_dl_c = 3'sd0;
  wire [31:0] iss_p0_insn_c       = 32'h0000_0013;
  wire fe_sideband_t iss_p0_sb_c  = '0;
  wire        iss_p1_valid_c      = 1'b0;
  wire [31:0] iss_p1_insn_c       = 32'h0000_0013;
  wire fe_p1_sb_t iss_p1_sb_c     = '0;
  wire signed [2:0] iss_stack_delta_c = 3'sd0;
  wire [31:0] iss_next_pc_c       = 32'd0;
  wire        iss_is_redir_c      = 1'b0;
  wire        iss_is_spec_br_c    = 1'b0;
  wire        iss_is_f1_br_if_c   = 1'b0;
  wire        iss_is_f1_if_c      = 1'b0;
  wire        iss_spec_pred_tkn_c = 1'b0;
  wire [3:0]  iss_f1_pop_c        = 4'd0;
  wire [7:0]  iss_gc_drop_c       = 8'd0;
  wire        iss_gc_push_c       = 1'b0;
  wire        iss_gc_push2_c      = 1'b0;
  wire        iss_gc_is_loop_c    = 1'b0;
  wire        iss_gc_pre_c        = 1'b0;
  wire        trace_t2_p1_ok_c    = 1'b0;
  wire [31:0] trace_t2_p1_insn_c  = 32'h0000_0013;
  wire fe_p1_sb_t trace_t2_p1_sb_c = '0;
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_nopair_fit_w = &{1'b0, op1_v_c, op2_v_c, op1_pc_c, in_cnt_c, in1_c, in_p2_use_c,
                               uoc_rd_p2_msz0_w, uoc_rd_p2_ir_w, uoc_rd_p2_len_w, uoc_rd_p2_aux64_w,
                               g1_subent_c, sup0_can_f1_alu_w, s0_src_bank_c, op0_pre_mrk_cnt_c, g0_subent_c,
                               sbr_from_bt_q,
                               iss_swap_p1_dl_c, iss_p1_sb_c, trace_t2_p1_sb_c,
                               s0_lget_c, s0_ltee_sw_c, s0_gget_c, s0_const_c, s0_msz_c, s0_push_any_c, s0_src_reg_c,
                               op0_p1_sup_c, op0_p1_sup_push_c, op1_p0_only_sup_c, op1_any_uop_sup_c, op1_ltee_sup_c,
                               fe_ltee_swap_try_c, sup0_u1_w, sup0_r1b_w, sup0_r1_w, sup0_u2_w, sup0_r2b_w, sup0_r2_w,
                               p2_next_pc_c, p2_greg_w_c, p2_bcc_tgt_c, p2_if_tgt_c, p2_coff_c,
                               iss_t2_it_c, iss_cnt_c, iss_p0_pc_c, iss_p0_insn_c, iss_p0_sb_c,
                               iss_p1_valid_c, iss_p1_insn_c, iss_stack_delta_c, iss_next_pc_c,
                               iss_is_redir_c, iss_is_spec_br_c, iss_is_f1_br_if_c, iss_is_f1_if_c,
                               iss_spec_pred_tkn_c, iss_f1_pop_c, iss_gc_drop_c, iss_gc_push_c,
                               iss_gc_push2_c, iss_gc_is_loop_c, iss_gc_pre_c,
                               trace_t2_p1_ok_c, trace_t2_p1_insn_c};
  /* verilator lint_on UNUSEDSIGNAL */
`else
  wire        p2_c0_v_c       = (op1_c.ir[6:0] == OP_CUSTOM0);
  wire [2:0]  p2_f3_c         = op1_c.ir[14:12];
  wire [4:0]  p2_sub_c        = op1_c.ir[19:15];
  wire [6:0]  p2_f7_c         = op1_c.ir[31:25];
  wire        p2_loc_vec_c    = p2_c0_v_c && (p2_f3_c == 3'd2) && (p2_sub_c < 5'd4) &&
                                chim_vloc_mask_i[op1_c.ir[24:20]];
  wire [31:0] p2_pc_c         = op1_pc_c;
  wire [31:0] p2_next_pc_c    = mwin_end_pc_c[1];
  wire [31:0] p2_greg_w_c     = op1_c.aux32;
  wire        p2_is_greg_b_c  = p2_c0_v_c && (p2_f3_c == 3'd6) && (
                                  ((p2_sub_c == 5'd2) && (op1_c.ir[21:20] == 2'd1)) ||
                                  ((p2_sub_c == 5'd6) && p2_greg_w_c[31] && !p2_greg_w_c[30] && p2_greg_w_c[28])
                                );
  wire        p2_is_greg_bcc_c= p2_c0_v_c && (p2_f3_c == 3'd6) && (
                                  ((p2_sub_c == 5'd2) && (op1_c.ir[21:20] == 2'd0)) ||
                                  ((p2_sub_c == 5'd6) && p2_greg_w_c[31] && !p2_greg_w_c[30] && !p2_greg_w_c[28])
                                );
  wire        p2_is_greg_it_c = p2_c0_v_c && (p2_f3_c == 3'd6) && (p2_sub_c == 5'd11) && (p2_greg_w_c[15:8] == 8'hBF);
  wire [3:0]  p2_bcc_cc_c     = (p2_sub_c == 5'd6) ? p2_greg_w_c[9:6] : p2_greg_w_c[11:8];
`ifdef GOWIN_FPGA_FIT
  wire        p2_s_v_c        = p2_greg_w_c[10];
  wire signed [31:0] p2_bcc_raw_c = (p2_sub_c == 5'd6)
                                  ? {{12{p2_s_v_c}}, p2_greg_w_c[27], p2_greg_w_c[29], p2_greg_w_c[5:0], p2_greg_w_c[26:16], 1'b0}
                                  : {{23{p2_greg_w_c[7]}}, p2_greg_w_c[7:0], 1'b0};
  wire signed [31:0] p2_b_raw_c   = (p2_sub_c == 5'd6)
                                  ? {{8{p2_s_v_c}}, ~(p2_greg_w_c[29] ^ p2_s_v_c), ~(p2_greg_w_c[27] ^ p2_s_v_c),
                                     p2_greg_w_c[9:0], p2_greg_w_c[26:16], 1'b0}
                                  : {{20{p2_greg_w_c[10]}}, p2_greg_w_c[10:0], 1'b0};
  wire signed [31:0] p2_rel_disp_c = (p2_is_greg_b_c ? p2_b_raw_c : p2_bcc_raw_c) + 32'sd4;
  wire [31:31]       p2_bcc_disp_c = p2_rel_disp_c[31];
`else
  wire [9:0]  p2_bcc_d10_c    = {p2_greg_w_c[7], p2_greg_w_c[7:0], 1'b0} + 10'd4;
  wire [12:0] p2_b_d13_c      = {p2_greg_w_c[10], p2_greg_w_c[10:0], 1'b0} + 13'd4;
  wire        p2_s_v_c        = p2_greg_w_c[10];
  wire [21:0] p2_bcc_d22_c    = {p2_s_v_c, p2_s_v_c, p2_greg_w_c[27], p2_greg_w_c[29],
                                 p2_greg_w_c[5:0], p2_greg_w_c[26:16], 1'b0} + 22'd4;
  wire [25:0] p2_b_d26_c      = {p2_s_v_c, p2_s_v_c, ~(p2_greg_w_c[29] ^ p2_s_v_c), ~(p2_greg_w_c[27] ^ p2_s_v_c),
                                 p2_greg_w_c[9:0], p2_greg_w_c[26:16], 1'b0} + 26'd4;
  wire signed [31:0] p2_bcc_disp_c = (p2_sub_c == 5'd6) ? {{10{p2_bcc_d22_c[21]}}, p2_bcc_d22_c}
                                                        : {{22{p2_bcc_d10_c[9]}},  p2_bcc_d10_c};
  wire signed [31:0] p2_rel_disp_c = p2_is_greg_b_c
                                   ? ((p2_sub_c == 5'd6) ? {{6{p2_b_d26_c[25]}}, p2_b_d26_c}
                                                         : {{19{p2_b_d13_c[12]}}, p2_b_d13_c})
                                   : p2_bcc_disp_c;
`endif
  wire [31:0] p2_rel_tgt_c    = p2_pc_c + p2_rel_disp_c;
  wire [31:0] p2_bcc_tgt_c    = p2_rel_tgt_c;
  wire [31:0] p2_b_tgt_c      = p2_rel_tgt_c;
  wire        p2_is_br_c      = p2_c0_v_c && (p2_f3_c == 3'd5) && (p2_sub_c == 5'd5);
  wire        p2_is_else_c    = p2_c0_v_c && (p2_f3_c == 3'd5) && (p2_sub_c == 5'd3);
  wire        p2_br_cached_c  = (p2_is_br_c || p2_is_else_c) && op1_c.aux32[31];
  wire [15:0] p2_if_off16_c   = (op1_c.aux32[31:16] != 16'd0) ? op1_c.aux32[31:16] : op1_c.aux32[15:0];
  wire [23:0] p2_cb_off24_c   = p2_br_cached_c ? op1_c.aux32[23:0] : {8'd0, p2_if_off16_c};
  wire [31:0] p2_cb_tgt_c     = chim_code_base_i[31:0] + {8'd0, p2_cb_off24_c};
  wire [31:0] p2_if_tgt_c     = p2_cb_tgt_c;
  wire [31:0] p2_br_tgt_c     = p2_cb_tgt_c;
  wire [7:0]  p2_br_gdrop_c   = p2_is_else_c ? 8'd1 : (op1_c.aux32[30] ? op1_c.ir[27:20] : (op1_c.ir[27:20] + 8'd1));
  wire        p2_is_drop_c    = p2_c0_v_c && (p2_f3_c == 3'd0) && (p2_sub_c == 5'd4);
  wire        p2_is_blk_c     = p2_c0_v_c && (p2_f3_c == 3'd5) && (p2_sub_c == 5'd0) && (gcsp_q < 8'd128);
  wire        p2_is_loop_c    = p2_c0_v_c && (p2_f3_c == 3'd5) && (p2_sub_c == 5'd1) && (gcsp_q < 8'd128);
  wire        p2_is_end_c     = p2_c0_v_c && (p2_f3_c == 3'd5) && (p2_sub_c == 5'd4) && (gcsp_q > frame_gcsp_base_q);
  wire [23:0] p2_coff_c       = p2_pc_c[23:0] - chim_code_base_i[23:0];

  // Slot-2 (`op2_c`) Lean Unpack for Unified 3-Guest-Op Peak Issue
  wire        p3_c0_v_c       = (op2_c.ir[6:0] == OP_CUSTOM0);
  wire [2:0]  p3_f3_c         = op2_c.ir[14:12];
  wire [4:0]  p3_sub_c        = op2_c.ir[19:15];
  wire        p3_loc_vec_c    = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c < 5'd4) &&
                                chim_vloc_mask_i[op2_c.ir[24:20]];
  wire [31:0] p3_next_pc_c    = mwin_end_pc_c[2];

  // Shared Slot-1 / Slot-2 Push Descriptors (Slot-0 s0_* declared above u_fillopt_emit!)
  wire        s1_lget_c       = p2_c0_v_c && (p2_f3_c == 3'd2) && (p2_sub_c[2:0] == 3'd0) && !p2_loc_vec_c;
  wire        s1_gget_c       = p2_c0_v_c && (p2_f3_c == 3'd2) && (p2_sub_c[2:0] == 3'd4);
  wire        s1_const_c      = p2_c0_v_c && (p2_f3_c == 3'd1);
  wire        s1_msz_c        = p2_c0_v_c && (p2_f3_c == 3'd2) && (p2_sub_c[2:0] == 3'd6);
  wire        s1_push_any_c   = s1_lget_c || s1_gget_c || s1_const_c || s1_msz_c;

  wire        s2_lget_c       = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c[2:0] == 3'd0) && !p3_loc_vec_c;
  wire        s2_gget_c       = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c[2:0] == 3'd4);
  wire        s2_const_c      = p3_c0_v_c && (p3_f3_c == 3'd1);
  wire        s2_msz_c        = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c[2:0] == 3'd6);
  wire        s2_push_any_c   = s2_lget_c || s2_gget_c || s2_const_c || s2_msz_c;
  wire        s2_lset_c       = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c[2:0] == 3'd1) && !p3_loc_vec_c;
  wire        s2_ltee_c       = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c[2:0] == 3'd2) && !p3_loc_vec_c;
  wire        s2_gset_c       = p3_c0_v_c && (p3_f3_c == 3'd2) && (p3_sub_c[2:0] == 3'd5);
  wire        s2_set_any_c    = s2_lset_c || s2_gset_c;

  // Slot-0 & Slot-1 Register-Bank Unpack for F2, T2 & T2-SWAP (16-bit + 32-bit ALU/MOVW/LD/ST, `ir[7]=DFE`!)
  function automatic logic [3:0] g32_p1_op4_fn(input logic [3:0] op4, input logic rn15);
    case (op4)
      4'd0:    g32_p1_op4_fn = 4'd3;
      4'd1:    g32_p1_op4_fn = 4'd12;
      4'd2:    g32_p1_op4_fn = rn15 ? 4'd0  : 4'd4;
      4'd3:    g32_p1_op4_fn = 4'd10;
      4'd4:    g32_p1_op4_fn = 4'd5;
      4'd8:    g32_p1_op4_fn = 4'd1;
      4'd13:   g32_p1_op4_fn = 4'd2;
      4'd14:   g32_p1_op4_fn = 4'd11;
      default: g32_p1_op4_fn = 4'd0;
    endcase
  endfunction

  wire [2:0]  g0_fmt_c        = op0_c.ir[27:25];
  wire        g0_usesub_c     = op0_c.ir[29];
  wire [5:0]  g0_subent_c     = eff_subent_c;
  wire        g0_32sr_c       = (s_sub_c == 5'd5);
  wire        g0_32mi_c       = (s_sub_c == 5'd6) && !op0_c.aux32[31] && !op0_c.aux32[9];
  wire        g0_32pl_c       = (s_sub_c == 5'd6) && !op0_c.aux32[31] &&  op0_c.aux32[9];
  wire [4:0]  g0_32sh5_c      = {op0_c.aux32[30:28], op0_c.aux32[23:22]};
  wire [1:0]  g0_32st2_c      = op0_c.aux32[21:20];
  wire        g0_32mimm_z_c   = ({op0_c.aux32[10], op0_c.aux32[30]} == 2'b00) && (op0_c.aux32[23:16] == 8'd0);
  wire        g0_32sr_msh_c   = g0_32sr_c && (op0_c.aux32[3:0] == 4'd15) && (op0_c.aux32[8:5] == 4'd2);
  wire        g0_32sr_ok_c    = g0_32sr_c && (
                                  (g0_32sr_msh_c && (op0_c.aux32[27:24] != 4'd15) &&
                                   (g0_32st2_c != 2'd3) && !((g0_32st2_c != 2'd0) && (g0_32sh5_c == 5'd0))) ||
                                  (!g0_32sr_msh_c && (g0_32sh5_c == 5'd0) && (g0_32st2_c == 2'd0) &&
                                   (op0_c.aux32[8:5] inside {4'd0, 4'd1, 4'd2, 4'd4, 4'd8, 4'd13, 4'd14} ||
                                    ((op0_c.aux32[8:5] == 4'd3) && (op0_c.aux32[3:0] == 4'd15))))
                                );
  wire        g0_32mi_ok_c    = g0_32mi_c &&
                                (op0_c.aux32[8:5] inside {4'd0, 4'd1, 4'd2, 4'd4, 4'd8, 4'd13} ||
                                 ((op0_c.aux32[8:5] == 4'd3) && (op0_c.aux32[3:0] == 4'd15)) ||
                                 ((op0_c.aux32[8:5] == 4'd14) && g0_32mimm_z_c)) &&
                                !(op0_c.aux32[4] && ({op0_c.aux32[10], op0_c.aux32[30]} != 2'b00) &&
                                  (op0_c.aux32[8:5] <= 4'd4));
  wire        g0_32pl_ok_c    = g0_32pl_c && (op0_c.aux32[27:24] != 4'd15) && (
                                  (op0_c.aux32[8:4] == 5'b00100) ||
                                  (((op0_c.aux32[8:4] == 5'b00000) || (op0_c.aux32[8:4] == 5'b01010)) && (op0_c.aux32[3:0] != 4'd15))
                                );
  wire        g0_wrrd_c       = (s_sub_c == 5'd0) ? (g0_usesub_c ? g0_subent_c[5] : op0_c.ir[28])
                              : (op0_c.aux32[27:24] != 4'd15);
  wire        g0_setfl_c      = !(pred_blk_act_c && (s_sub_c == 5'd0) && g0_wrrd_c) && (
                                  (s_sub_c == 5'd0) ? (g0_usesub_c ? g0_subent_c[4] : op0_c.ir[20])
                                : (g0_32sr_c || g0_32mi_c) ? op0_c.aux32[4] : 1'b0
                                );
  wire [3:0]  g0_fn_c         = (s_sub_c == 5'd0) ? (
                                  g0_usesub_c ? g0_subent_c[3:0]
                                : ((g0_fmt_c == 3'd6) ? (op0_c.aux32[7] ? 4'd2 : 4'd1)
                                : ((g0_fmt_c == 3'd7) && op0_c.ir[30]) ? 4'd0
                                : op0_c.ir[24:21])
                                )
                              : g0_32sr_msh_c ? ((g0_32st2_c == 2'd0) ? ((g0_32sh5_c == 5'd0) ? 4'd0 : 4'd6)
                                               : (g0_32st2_c == 2'd1) ? 4'd7 : 4'd8)
                              : (g0_32sr_c && (op0_c.aux32[8:5] == 4'd14)) ? 4'd2
                              : g0_32pl_c ? ((op0_c.aux32[8:4] == 5'b00100) ? 4'd0
                                           : (op0_c.aux32[8:4] == 5'b00000) ? 4'd1 : 4'd2)
                              : g32_p1_op4_fn(op0_c.aux32[8:5], (op0_c.aux32[3:0] == 4'd15));

  wire [2:0]  g1_fmt_c        = op1_c.ir[27:25];
  wire        g1_usesub_c     = op1_c.ir[29];
  wire        g1_32sr_c       = (p2_sub_c == 5'd5);
  wire        g1_32mi_c       = (p2_sub_c == 5'd6) && !p2_greg_w_c[31] && !p2_greg_w_c[9];
  wire        g1_32pl_c       = (p2_sub_c == 5'd6) && !p2_greg_w_c[31] &&  p2_greg_w_c[9];
  wire [4:0]  g1_32sh5_c      = {p2_greg_w_c[30:28], p2_greg_w_c[23:22]};
  wire [1:0]  g1_32st2_c      = p2_greg_w_c[21:20];
  wire        g1_32mimm_z_c   = ({p2_greg_w_c[10], p2_greg_w_c[30]} == 2'b00) && (p2_greg_w_c[23:16] == 8'd0);
  wire        g1_32sr_msh_c   = g1_32sr_c && (p2_greg_w_c[3:0] == 4'd15) && (p2_greg_w_c[8:5] == 4'd2);
  wire        g1_32sr_ok_c    = g1_32sr_c && (
                                  (g1_32sr_msh_c && (p2_greg_w_c[27:24] != 4'd15) &&
                                   (g1_32st2_c != 2'd3) && !((g1_32st2_c != 2'd0) && (g1_32sh5_c == 5'd0))) ||
                                  (!g1_32sr_msh_c && (g1_32sh5_c == 5'd0) && (g1_32st2_c == 2'd0) &&
                                   (p2_greg_w_c[8:5] inside {4'd0, 4'd1, 4'd2, 4'd4, 4'd8, 4'd13, 4'd14} ||
                                    ((p2_greg_w_c[8:5] == 4'd3) && (p2_greg_w_c[3:0] == 4'd15))))
                                );
  wire        g1_32mi_ok_c    = g1_32mi_c &&
                                (p2_greg_w_c[8:5] inside {4'd0, 4'd1, 4'd2, 4'd4, 4'd8, 4'd13} ||
                                 ((p2_greg_w_c[8:5] == 4'd3) && (p2_greg_w_c[3:0] == 4'd15)) ||
                                 ((p2_greg_w_c[8:5] == 4'd14) && g1_32mimm_z_c)) &&
                                !(p2_greg_w_c[4] && ({p2_greg_w_c[10], p2_greg_w_c[30]} != 2'b00) &&
                                  (p2_greg_w_c[8:5] <= 4'd4));
  wire        g1_32pl_ok_c    = g1_32pl_c && (p2_greg_w_c[27:24] != 4'd15) && (
                                  (p2_greg_w_c[8:4] == 5'b00100) ||
                                  (((p2_greg_w_c[8:4] == 5'b00000) || (p2_greg_w_c[8:4] == 5'b01010)) && (p2_greg_w_c[3:0] != 4'd15))
                                );
  wire        g1_setfl_c      = (p2_sub_c == 5'd0) ? (g1_usesub_c ? g1_subent_c[4] : op1_c.ir[20])
                              : (g1_32sr_c || g1_32mi_c) ? p2_greg_w_c[4] : 1'b0;
  wire        g1_wrrd_c       = (p2_sub_c == 5'd0) ? (g1_usesub_c ? g1_subent_c[5] : op1_c.ir[28])
                              : (p2_greg_w_c[27:24] != 4'd15);
  wire [3:0]  g1_fn_c         = (p2_sub_c == 5'd0) ? (
                                  g1_usesub_c ? g1_subent_c[3:0]
                                : ((g1_fmt_c == 3'd6) ? (p2_greg_w_c[7] ? 4'd2 : 4'd1)
                                : ((g1_fmt_c == 3'd7) && op1_c.ir[30]) ? 4'd0
                                : op1_c.ir[24:21])
                                )
                              : g1_32sr_msh_c ? ((g1_32st2_c == 2'd0) ? ((g1_32sh5_c == 5'd0) ? 4'd0 : 4'd6)
                                               : (g1_32st2_c == 2'd1) ? 4'd7 : 4'd8)
                              : (g1_32sr_c && (p2_greg_w_c[8:5] == 4'd14)) ? 4'd2
                              : g1_32pl_c ? ((p2_greg_w_c[8:4] == 5'b00100) ? 4'd0
                                           : (p2_greg_w_c[8:4] == 5'b00000) ? 4'd1 : 4'd2)
                              : g32_p1_op4_fn(p2_greg_w_c[8:5], (p2_greg_w_c[3:0] == 4'd15));

  // Zero-stall EX-stage predication eligibility (1-cycle pure register-bank ALU/MOV/CMP/Shift/Extend/WideImm!)
  wire        s_ex_pred_ok_c  = pred_blk_act_c && (step_q == 4'd0) && s_c0_v_c && (s_f3_c == 3'd6) &&
                                seq_uop_v_w && seq_is_last_w && !seq_cap_pc_w && !seq_cap_sh_w && !seq_p1_v_w &&
                                !s_seq_needs_cin_c && !s_is_greg_bl_c && (
                                  ((s_sub_c == 5'd0) && (g0_fn_c != 4'd9) && (g0_fn_c != 4'd13) && (g0_fn_c != 4'd14)) ||
                                  ((s_sub_c == 5'd4) && !op0_c.ir[20]) ||
                                  (s_sub_c == 5'd5) ||
                                  ((s_sub_c == 5'd6) && !op0_c.aux32[31]) ||
                                  ((s_sub_c == 5'd8) && (op0_c.aux32[7:4] != 4'b1001))
                                );
  wire        pred_blk_wait_c = pred_blk_act_c && !s_ex_pred_ok_c && nzcv_wait_c;
  wire        pred_blk_skip_c = pred_blk_act_c && !s_ex_pred_ok_c && !nzcv_wait_c && !pred_pass_c;

  logic        iss_valid_c;
  logic        iss_t2_it_c;
  logic [1:0]  iss_cnt_c;       // 2'd2 or 2'd3 guest ops consumed from [op0, op1, op2]
  logic [31:0] iss_p0_pc_c;
  logic signed [2:0] iss_swap_p1_dl_c;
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
  logic [7:0]  iss_gc_drop_c;   // >0 for cached br/else (gdrop) or W-MRK end (1..7)
  logic        iss_gc_push_c;   // 1 for W-MRK / W-PRE-MRK block/loop/SUP_BLK2 push
  logic        iss_gc_push2_c;  // 1 for W-MRK / W-PRE-MRK 2-block SUP_BLK2 push
  logic        iss_gc_is_loop_c;// 1 for W-MRK / W-PRE-MRK loop vs 0 for block
  logic        iss_gc_pre_c;    // 1 for W-PRE-MRK (op0 is marker -> pre-op1 osp/aux/coff!)
  logic        trace_t2_p1_ok_c;
  logic [31:0] trace_t2_p1_insn_c;
  fe_p1_sb_t   trace_t2_p1_sb_c;

  always_comb begin : comb_pair_dec
    logic [3:0]  s1_p1_r1_bank_v;
    logic [4:0]  s1_p1_r1_reg_v;
    logic        s1_p1_imm_ov_v, s1_p1_imm_sext_v, s1_p1_zext32_v;
    logic [31:0] s1_p1_imm_val_v;
    logic [3:0]  s0_p1_r1_bank_v;
    logic [4:0]  s0_p1_r1_reg_v;
    logic        s0_p1_imm_ov_v, s0_p1_imm_sext_v, s0_p1_zext32_v;
    logic [31:0] s0_p1_imm_val_v;
    logic        f1_en_v, f1_ltee_v, f1_alu_v, f1_sup_alu_v, f2_en_v;
    logic        p2_br_or_if_v, s0_alu32_f1_v, t2_sup_p0_ok_v, wsup_push_ok_v, wsup_push_raw_v;
    logic        w0uop_sup_ok_v, p2_sup_end_v, p2_sup_blk2_v, push_swap_war_v, wmrk_spec_ok_v;
    logic [3:0]  f1_nops_v;
    logic        f1_pred_tkn_v, f2_pred_tkn_v;
    logic [2:0]  cmp_f3_v;
    logic        cmp_swap_v;
    logic [31:0] alu_r_insn_v;
    logic        pair_prod_tos_v;
    logic        w1a_ok_v;
`ifndef GOWIN_FPGA_FIT
    logic        w1d_ok_v;
`endif
    logic        s0_prod_set_v, s0_prod_tee_v, s0_w4_ok_v, w4_raw_v;
    logic [2:0]  w4_p1_slot_v;
    logic        w4_rat_ok_v;
    logic [32:0] w1f_caddr33_v;
    logic        w1f_const_ok_v, w1g_const_ok_v;
    logic [4:0]  g0_rd_v, g0_ra_v, g0_rb_v, g0_dst_v, g1_rd_v, g1_ra_v, g1_rb_v, g1_dst_v;
    logic [3:0]  g0_dst_bank_v, g1_dst_bank_v;
    logic        g0_uimm_v, g1_uimm_v;
    logic [15:0] g0_imm16_v, g1_imm16_v;
    logic [11:0] t2_enc_mimm12_v;
    logic        t2_enc_32mi_v;
    logic        p0_wr_g_v, p1_rd_ra_v, p1_rd_rb_v, t2_p0_ok_v, t2_p1_ok_v, t2_haz_v;
    logic        g0_rd_ra_v, g0_rd_rb_v, g0_p1_ok_v, m1_ldst_ok_v, t2_swap_haz_v, t2_swap_ok_v;
    logic [2:0]  m1_amode_v, m1_f3_v;
    logic [1:0]  m1_sz2_v, m1_sh2_v;
    logic        m1_is_st_v, m1_idx_en_v;
    logic [4:0]  m1_rt_v, m1_rn_v, m1_rm_v;
    logic [31:0] m1_imm32_v;
    logic        t2_enc_sub4_v, t2_enc_uimm_v, t2_enc_setfl_v;
    logic [3:0]  t2_enc_fn_v, t2_enc_dst_bank_v;
    logic [4:0]  t2_enc_rd_v, t2_enc_ra_v, t2_enc_rb_v, t2_enc_dst_v;
    logic [31:0] t2_enc_imm32_v;
    logic [1:0]  t2_enc_ext_v;
    logic        t2_uncond_b_ok_v, t2_it_ok_v, t2_movwt_ok_v, trace_greg_ubr_v;
    logic [15:0] g0_movw_imm16_v, p2_movt_imm16_v;
    logic        w0uop_base_ok_v;
    logic signed [4:0] rat_after_pair_v;
    logic [31:0] t2_p1_insn_v;
    fe_p1_sb_t   t2_p1_sb_v;
    logic [3:0]  pair_imm_sel_v; // 0=seq_uop_sb_w, 1=op0_aux64, 2=op1_aux32, 3=w1f_caddr33, 4=s1_push, 5={op0,op1}, 6=sup0, 7=m1_imm32, 8=movw+movt
    logic [3:0]  p1_sel_v;       // 0=none, 1=seq_p1, 2=seq_p0(W2-tee), 3=T2/T2-SWAP, 4=s1_push, 5=s2_push, 6=T2-SUPER, 7=s0_push, 8=sup0_p1
    logic [2:0]  p1_slot_v;
    logic [4:0]  p3_set_reg_v, p3_p1_r1_reg_v;
    logic [3:0]  p3_set_bank_v, p3_p1_r1_bank_v;
    logic        p3_push_raw_v;
    logic [31:0] wm_insn_v;
    fe_sideband_t wm_sb_v;
    logic signed [2:0] wm_dl_v;
`ifdef GOWIN_FPGA_FIT
    logic        wm_hit_v, wm_c2_v;
    logic [2:0]  wm_eret_v;
`endif

    iss_valid_c         = 1'b0;
    iss_t2_it_c         = 1'b0;
    wm_insn_v           = 32'h0000_0013;
    wm_sb_v             = '0;
    wm_dl_v             = 3'sd0;
`ifdef GOWIN_FPGA_FIT
    wm_hit_v            = 1'b0;
    wm_c2_v             = 1'b0;
    wm_eret_v           = 3'd0;
`endif
    iss_cnt_c           = 2'd2;
    iss_p0_pc_c         = op0_pc_c;
    iss_swap_p1_dl_c    = 3'sd0;
    iss_p0_insn_c       = seq_uop_insn_w;
    iss_p0_sb_c         = seq_uop_sb_w;
    pair_imm_sel_v      = 4'd0;
    p1_sel_v            = 4'd0;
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
    w1a_ok_v            = 1'b0;
`ifndef GOWIN_FPGA_FIT
    w1d_ok_v            = 1'b0;
`endif
    iss_is_spec_br_c    = 1'b0;
    iss_is_f1_br_if_c   = 1'b0;
    iss_is_f1_if_c      = 1'b0;
    iss_spec_pred_tkn_c = 1'b0;
    iss_f1_pop_c        = 4'd0;
    iss_gc_drop_c       = 8'd0;
    iss_gc_push_c       = 1'b0;
    iss_gc_push2_c      = 1'b0;
    iss_gc_is_loop_c    = 1'b0;
    iss_gc_pre_c        = 1'b0;

    s1_p1_r1_bank_v = s1_lget_c ? frame_bank_c : BANK_WORK;
    s1_p1_r1_reg_v  = s1_lget_c ? op1_c.ir[24:20]
                    : s1_gget_c ? (5'd1 + {2'd0, op1_c.aux32[2:0]}) : REG_ZERO;
    s1_p1_imm_ov_v  = s1_const_c || s1_msz_c;
    s1_p1_imm_sext_v= s1_const_c && op1_c.sext64;
    s1_p1_imm_val_v = s1_msz_c ? {16'd0, chim_linmem_lim_i[31:16]} : op1_c.aux32;
    s1_p1_zext32_v  = s1_const_c && !op1_c.ir[25];

    s0_p1_r1_bank_v = s0_lget_c ? frame_bank_c : BANK_WORK;
    s0_p1_r1_reg_v  = s0_lget_c ? op0_c.ir[24:20]
                    : s0_gget_c ? (5'd1 + {2'd0, op0_c.aux32[2:0]}) : REG_ZERO;
    s0_p1_imm_ov_v  = s0_const_c || s0_msz_c;
    s0_p1_imm_sext_v= s0_const_c && op0_c.sext64;
    s0_p1_imm_val_v = s0_msz_c ? {16'd0, chim_linmem_lim_i[31:16]} : op0_c.aux32;
    s0_p1_zext32_v  = s0_const_c && !op0_c.ir[25];

    // Defaults for local temporaries
    f1_nops_v    = (op0_c.ir[28:25] == 4'd0) ? 4'd1 : 4'd2;
    p2_br_or_if_v= p2_c0_v_c && (p2_f3_c == 3'd5) &&
                   ((p2_sub_c == 5'd6) || ((p2_sub_c == 5'd2) && (eff_gcsp_c < 8'd128) && spec_gc_push_safe_c));
    f1_en_v      = spec_can_br_c && s_c0_v_c && (s_f3_c == 3'd0) && (s_sub_c == 5'd2) &&
                   p2_br_or_if_v && (eff_rat_cnt_c >= f1_nops_v);
    f1_ltee_v    = OPT2_FILLOPT_EN && spec_can_br_c && s_c0_v_c && !s_loc_vec_c &&
                   (s_f3_c == 3'd2) && (s_sub_c[2:0] == 3'd2) && p2_br_or_if_v && (eff_rat_cnt_c >= 4'd1);
    s0_alu32_f1_v= !op0_c.ir[31] && ((op0_c.ir[30:25] == 6'd10) || (op0_c.ir[30:25] == 6'd11) ||
                                     (op0_c.ir[30:25] == 6'd5)  || (op0_c.ir[30:25] == 6'd8)  ||
                                     (op0_c.ir[30:25] == 6'd9));
    f1_alu_v     = OPT2_FILLOPT_EN && spec_can_br_c && s_c0_v_c && (s_f3_c == 3'd0) && (s_sub_c == 5'd0) &&
                   s0_alu32_f1_v && p2_br_or_if_v && (eff_rat_cnt_c >= 4'd2);
    f1_sup_alu_v = OPT2_FILLOPT_EN && spec_can_br_c && s_sup_v_c && !emit_use_op1_c && sup0_can_f1_alu_w && p2_br_or_if_v;
    f1_pred_tkn_v= bpu_pred_i.btb_hit ? bpu_pred_i.taken : 1'b0;
    t2_sup_p0_ok_v = OPT2_FILLOPT_EN && !emit_use_op1_c && t2_sup_ok_w && (
                       (s_sup_uop_ok_c && (!sup0_p1_v_w || (op0_c.ir[9:7] == SUP_PAIR_RR))) ||
                       (s_uop_stream_ok_c && seq_is_last_w && !seq_p1_v_w && !seq_cap_pc_w &&
                        !seq_cap_sh_w && (s_f3_c != 3'd6) && !seq_uop_sb_w.linmem_idx_p1)
                     );
    wsup_push_raw_v = sup0_wr_v_w && (
                        (s1_lget_c && (sup0_wr_bank_w == frame_bank_c) && (sup0_wr_reg_w == op1_c.ir[24:20])) ||
                        (s1_gget_c && (sup0_wr_bank_w == BANK_WORK) && (sup0_wr_reg_w == (5'd1 + {2'd0, op1_c.aux32[2:0]})))
                      );
    wsup_push_ok_v  = OPT2_FILLOPT_EN && !emit_use_op1_c && s_sup_uop_ok_c && !sup0_p1_v_w && s1_push_any_c && !wsup_push_raw_v &&
                      (($signed({1'b0, eff_rat_cnt_c}) + $signed({{2{sup0_delta_w[2]}}, sup0_delta_w})) <= 5'sd7);
    push_swap_war_v = sup0_wr_v_w && (sup0_delta_w == 3'sd0) && (
                        (s0_lget_c && (sup0_wr_bank_w == frame_bank_c) && (sup0_wr_reg_w == op0_c.ir[24:20])) ||
                        (s0_gget_c && (sup0_wr_bank_w == BANK_WORK) && (sup0_wr_reg_w == (5'd1 + {2'd0, op0_c.aux32[2:0]})))
                      );
    wmrk_spec_ok_v  = !spec_active_c || (OPT3_RESCHED_EN && !spec_gcsp_pend_c);
    p2_sup_end_v    = OPT2_FILLOPT_EN && (op1_c.ir[6:0] == OP_SUPER) && (op1_c.ir[9:7] == SUP_MRK_RUN) &&
                      op1_c.ir[10] && (s_gc_avail_c >= {5'd0, op1_c.ir[13:11]});
    p2_sup_blk2_v   = OPT2_FILLOPT_EN && (op1_c.ir[6:0] == OP_SUPER) && (op1_c.ir[9:7] == SUP_MRK_RUN) &&
                      !op1_c.ir[10] && (({1'b0, eff_gcsp_c} + 9'd2) <= 9'd128) && spec_gc_push_safe_c;
    w0uop_sup_ok_v  = OPT2_FILLOPT_EN && !emit_use_op1_c && wmrk_spec_ok_v && s_sup_uop_ok_c && !sup0_p1_v_w &&
                      (p2_c0_v_c || p2_sup_end_v || p2_sup_blk2_v) && !p2_loc_vec_c;

    f2_en_v      = spec_fifo_ok_c && (!pred_blk_act_c || (pred_blk_last_c && s_ex_pred_ok_c)) &&
                   s_c0_v_c && (s_f3_c == 3'd6) &&
                   ((s_sub_c == 5'd0) || g0_32sr_ok_c || g0_32mi_ok_c) &&
                   g0_setfl_c && seq_uop_v_w && seq_is_last_w && !seq_cap_pc_w && !seq_cap_sh_w && !seq_p1_v_w &&
                   (g0_fn_c != 4'd9) && (g0_fn_c != 4'd13) && (g0_fn_c != 4'd14) &&
                   p2_is_greg_bcc_c;
    f2_pred_tkn_v= bpu_pred_i.btb_hit ? bpu_pred_i.taken : p2_bcc_disp_c[31];

    alu_r_insn_v = fe_enc_alu_r(p2_f7_c[5:0], eff_tos_r_c, eff_tos_r_c, s0_const_c ? REG_ZERO : s0_src_reg_c);

    cmp_f3_v     = 3'b000;
    cmp_swap_v   = 1'b0;
    case (p2_f7_c[3:0])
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
                      ((s_f3_c == 3'd0) && ((s_sub_c == 5'd0) || (s_sub_c == 5'd5) || (s_sub_c == 5'd6))) ||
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
    w1f_caddr33_v = {1'b0, op0_c.aux32} + {1'b0, op1_c.aux32};
    w1f_const_ok_v= s0_const_c && !op0_c.ir[25] && !op0_c.ir[26] && !w1f_caddr33_v[32];
    w1g_const_ok_v= s0_const_c &&
                    (((op0_c.aux32 == 32'd0) && !op0_c.sext64) ||
                     (!op0_c.ir[25] && !op0_c.ir[26] && (op1_c.ir[18:17] != 2'b11)));
    w0uop_base_ok_v = wmrk_spec_ok_v && (s_f3_c != 3'd6) && s_uop_stream_ok_c && seq_is_last_w &&
                      !seq_cap_pc_w && !seq_cap_sh_w && !seq_p1_v_w && (p2_c0_v_c || p2_sup_end_v || p2_sup_blk2_v) && !p2_loc_vec_c;

    // Register-bank Slot-0 & Slot-1 unpack for T2 + Opt 3/4 Reg-Bank T2-SWAP (16b + 32b ALU/LD/ST!)
    g0_rd_v = 5'd0; g0_ra_v = 5'd0; g0_rb_v = 5'd0; g0_uimm_v = 1'b0; g0_imm16_v = 16'd0;
    if (s_sub_c == 5'd0) begin
      unique case (g0_fmt_c)
        3'd0: begin g0_rd_v = {2'd0, op0_c.aux32[2:0]};  g0_ra_v = {2'd0, op0_c.aux32[5:3]};  g0_uimm_v = 1'b1; g0_imm16_v = {11'd0, op0_c.aux32[10:6]}; end
        3'd1: begin g0_rd_v = {2'd0, op0_c.aux32[2:0]};  g0_ra_v = {2'd0, op0_c.aux32[5:3]};  g0_rb_v   = {2'd0, op0_c.aux32[8:6]}; end
        3'd2: begin g0_rd_v = {2'd0, op0_c.aux32[2:0]};  g0_ra_v = {2'd0, op0_c.aux32[5:3]};  g0_uimm_v = 1'b1; g0_imm16_v = {13'd0, op0_c.aux32[8:6]}; end
        3'd3: begin g0_rd_v = {2'd0, op0_c.aux32[10:8]}; g0_ra_v = {2'd0, op0_c.aux32[10:8]}; g0_uimm_v = 1'b1; g0_imm16_v = {8'd0, op0_c.aux32[7:0]}; end
        3'd4: begin g0_rd_v = {2'd0, op0_c.aux32[2:0]};  g0_ra_v = {2'd0, op0_c.aux32[2:0]};  g0_rb_v   = {2'd0, op0_c.aux32[5:3]}; end
        3'd5: begin g0_rd_v = {1'b0, op0_c.aux32[7], op0_c.aux32[2:0]}; g0_ra_v = {1'b0, op0_c.aux32[7], op0_c.aux32[2:0]}; g0_rb_v = {1'b0, op0_c.aux32[6:3]}; end
        3'd6: begin g0_rd_v = 5'd13; g0_ra_v = 5'd13; g0_uimm_v = 1'b1; g0_imm16_v = {7'd0, op0_c.aux32[6:0], 2'b00}; end
        default: begin
          g0_rd_v   = {2'd0, op0_c.aux32[10:8]};
          g0_ra_v   = 5'd13;
          g0_uimm_v = 1'b1;
          g0_imm16_v = {6'd0, op0_c.aux32[7:0], 2'b00};
        end
      endcase
    end else if (s_sub_c == 5'd1) begin
      g0_rd_v = (op0_c.ir[26:24] >= 3'd2) ? {2'd0, op0_c.aux32[10:8]} : {2'd0, op0_c.aux32[2:0]};
    end else if (s_sub_c == 5'd4) begin
      g0_rd_v = {2'd0, op0_c.aux32[2:0]};
      g0_ra_v = {2'd0, op0_c.aux32[5:3]};
    end else if (s_sub_c == 5'd5) begin
      g0_rd_v = {1'b0, op0_c.aux32[27:24]};
      if (g0_32sr_msh_c) begin
        g0_ra_v = {1'b0, op0_c.aux32[19:16]}; g0_rb_v = {1'b0, op0_c.aux32[19:16]};
        g0_uimm_v = (g0_32sh5_c != 5'd0); g0_imm16_v = {11'd0, g0_32sh5_c};
      end else if (op0_c.aux32[8:5] == 4'd14) begin
        g0_ra_v = {1'b0, op0_c.aux32[19:16]}; g0_rb_v = {1'b0, op0_c.aux32[3:0]};
      end else begin
        g0_ra_v = {1'b0, op0_c.aux32[3:0]};   g0_rb_v = {1'b0, op0_c.aux32[19:16]};
      end
    end else if (s_sub_c == 5'd6) begin
      g0_rd_v = {1'b0, op0_c.aux32[27:24]};
      g0_ra_v = {1'b0, op0_c.aux32[3:0]};
      g0_rb_v = {1'b0, op0_c.aux32[3:0]};
      if (g0_32pl_c) begin
        g0_uimm_v  = 1'b1;
        g0_imm16_v = (op0_c.aux32[8:4] == 5'b00100)
                   ? {op0_c.aux32[3:0], op0_c.aux32[10], op0_c.aux32[30:28], op0_c.aux32[23:16]}
                   : {4'd0, op0_c.aux32[10], op0_c.aux32[30:28], op0_c.aux32[23:16]};
      end else begin
        g0_uimm_v  = !(op0_c.aux32[8:5] == 4'd14);
      end
    end else if (s_sub_c == 5'd7) begin
      g0_rd_v = {1'b0, op0_c.aux32[31:28]};
    end else begin // s_sub_c == 5'd8 / 5'd9
      g0_rd_v = {1'b0, op0_c.aux32[27:24]};
    end
    g0_dst_v      = (s_sub_c == 5'd4) ? g0_rd_v : (g0_wrrd_c ? g0_rd_v : REG_ZERO);
    g0_dst_bank_v = (s_sub_c == 5'd4) ? BANK_GREG : (g0_wrrd_c ? BANK_GREG : BANK_WORK);

    g1_rd_v = 5'd0; g1_ra_v = 5'd0; g1_rb_v = 5'd0; g1_uimm_v = 1'b0; g1_imm16_v = 16'd0;
    if (p2_sub_c == 5'd0) begin
      unique case (g1_fmt_c)
        3'd0: begin g1_rd_v = {2'd0, p2_greg_w_c[2:0]};  g1_ra_v = {2'd0, p2_greg_w_c[5:3]};  g1_uimm_v = 1'b1; g1_imm16_v = {11'd0, p2_greg_w_c[10:6]}; end
        3'd1: begin g1_rd_v = {2'd0, p2_greg_w_c[2:0]};  g1_ra_v = {2'd0, p2_greg_w_c[5:3]};  g1_rb_v   = {2'd0, p2_greg_w_c[8:6]}; end
        3'd2: begin g1_rd_v = {2'd0, p2_greg_w_c[2:0]};  g1_ra_v = {2'd0, p2_greg_w_c[5:3]};  g1_uimm_v = 1'b1; g1_imm16_v = {13'd0, p2_greg_w_c[8:6]}; end
        3'd3: begin g1_rd_v = {2'd0, p2_greg_w_c[10:8]}; g1_ra_v = {2'd0, p2_greg_w_c[10:8]}; g1_uimm_v = 1'b1; g1_imm16_v = {8'd0, p2_greg_w_c[7:0]}; end
        3'd4: begin g1_rd_v = {2'd0, p2_greg_w_c[2:0]};  g1_ra_v = {2'd0, p2_greg_w_c[2:0]};  g1_rb_v   = {2'd0, p2_greg_w_c[5:3]}; end
        3'd5: begin g1_rd_v = {1'b0, p2_greg_w_c[7], p2_greg_w_c[2:0]}; g1_ra_v = {1'b0, p2_greg_w_c[7], p2_greg_w_c[2:0]}; g1_rb_v = {1'b0, p2_greg_w_c[6:3]}; end
        3'd6: begin g1_rd_v = 5'd13; g1_ra_v = 5'd13; g1_uimm_v = 1'b1; g1_imm16_v = {7'd0, p2_greg_w_c[6:0], 2'b00}; end
        default: begin
          g1_rd_v   = {2'd0, p2_greg_w_c[10:8]};
          g1_ra_v   = 5'd13;
          g1_uimm_v = 1'b1;
          g1_imm16_v = {6'd0, p2_greg_w_c[7:0], 2'b00};
        end
      endcase
    end else if (p2_sub_c == 5'd5) begin
      g1_rd_v = {1'b0, p2_greg_w_c[27:24]};
      if (g1_32sr_msh_c) begin
        g1_ra_v = {1'b0, p2_greg_w_c[19:16]}; g1_rb_v = {1'b0, p2_greg_w_c[19:16]};
        g1_uimm_v = (g1_32sh5_c != 5'd0); g1_imm16_v = {11'd0, g1_32sh5_c};
      end else if (p2_greg_w_c[8:5] == 4'd14) begin
        g1_ra_v = {1'b0, p2_greg_w_c[19:16]}; g1_rb_v = {1'b0, p2_greg_w_c[3:0]};
      end else begin
        g1_ra_v = {1'b0, p2_greg_w_c[3:0]};   g1_rb_v = {1'b0, p2_greg_w_c[19:16]};
      end
    end else if (p2_sub_c == 5'd6) begin
      g1_rd_v = {1'b0, p2_greg_w_c[27:24]};
      g1_ra_v = {1'b0, p2_greg_w_c[3:0]};
      g1_rb_v = {1'b0, p2_greg_w_c[3:0]};
      if (g1_32pl_c) begin
        g1_uimm_v  = 1'b1;
        g1_imm16_v = (p2_greg_w_c[8:4] == 5'b00100)
                   ? {p2_greg_w_c[3:0], p2_greg_w_c[10], p2_greg_w_c[30:28], p2_greg_w_c[23:16]}
                   : {4'd0, p2_greg_w_c[10], p2_greg_w_c[30:28], p2_greg_w_c[23:16]};
      end else begin
        g1_uimm_v  = !(p2_greg_w_c[8:5] == 4'd14);
      end
    end else begin
      g1_rd_v = {2'd0, p2_greg_w_c[2:0]};
      g1_ra_v = {2'd0, p2_greg_w_c[5:3]};
    end
    g1_dst_v      = (p2_sub_c == 5'd4) ? g1_rd_v : (g1_wrrd_c ? g1_rd_v : REG_ZERO);
    g1_dst_bank_v = (p2_sub_c == 5'd4) ? BANK_GREG : (g1_wrrd_c ? BANK_GREG : BANK_WORK);

    p0_wr_g_v  = ((s_sub_c == 5'd0) && g0_wrrd_c) || ((s_sub_c == 5'd1) && !op0_c.ir[20]) || (s_sub_c == 5'd4) ||
                 ((s_sub_c == 5'd5) && (op0_c.aux32[27:24] != 4'd15)) ||
                 ((s_sub_c == 5'd6) && !op0_c.aux32[31] && (op0_c.aux32[27:24] != 4'd15)) ||
                 ((s_sub_c == 5'd7) && op0_c.aux32[4]) ||
                 (s_sub_c == 5'd8) || (s_sub_c == 5'd9);
    p1_rd_ra_v = (p2_sub_c == 5'd4) || ((g1_fn_c != 4'd0) && (g1_fn_c != 4'd10) && (g1_fn_c != 4'd11));
    p1_rd_rb_v = (p2_sub_c != 5'd4) && ((g1_fn_c == 4'd11) || !g1_uimm_v);
    t2_p0_ok_v = s_c0_v_c && (s_f3_c == 3'd6) && seq_uop_v_w && seq_is_last_w && !seq_cap_pc_w &&
                 !seq_cap_sh_w && !seq_p1_v_w && !seq_uop_sb_w.linmem_idx_p1 && !(s_seq_needs_cin_c && nzcv_wait_c) &&
                 ((s_sub_c == 5'd0) || (s_sub_c == 5'd1) || ((s_sub_c == 5'd4) && !op0_c.ir[20]) ||
                  (s_sub_c == 5'd5) || ((s_sub_c == 5'd6) && !op0_c.aux32[31]) ||
                  (s_sub_c == 5'd7) || (s_sub_c == 5'd8) ||
                  ((s_sub_c == 5'd9) && (op0_c.aux32[7:4] == 4'b0000)));
    t2_p1_ok_v = p2_c0_v_c && (p2_f3_c == 3'd6) && (
                   ((p2_sub_c == 5'd0) && !(g1_wrrd_c && (g1_rd_v == 5'd15)) &&
                    !((g1_fmt_c == 3'd7) && op1_c.ir[30]) && (
                      (g1_fn_c == 4'd0) || (g1_fn_c == 4'd1) || (g1_fn_c == 4'd2) ||
                      (g1_fn_c == 4'd3) || (g1_fn_c == 4'd4) || (g1_fn_c == 4'd5) ||
                      (g1_fn_c == 4'd10) || (g1_fn_c == 4'd11) || (g1_fn_c == 4'd12) ||
                      (((g1_fn_c == 4'd6) || (g1_fn_c == 4'd7) || (g1_fn_c == 4'd8)) && g1_uimm_v && (g1_imm16_v[7:0] <= 8'd31))
                   )) ||
                   ((p2_sub_c == 5'd4) && !op1_c.ir[20]) ||
                   g1_32sr_ok_c || g1_32mi_ok_c || g1_32pl_ok_c
                 );
    t2_haz_v   = (p0_wr_g_v && ((p1_rd_ra_v && (g1_ra_v == g0_rd_v)) ||
                                (p1_rd_rb_v && (g1_rb_v == g0_rd_v)) ||
                                (((p2_sub_c == 5'd4) || g1_wrrd_c) && (g1_rd_v == g0_rd_v)))) ||
                 ((s_sub_c == 5'd0) && (g0_fn_c == 4'd9) && g0_setfl_c && !op0_c.ir[7] && g1_setfl_c);

    t2_uncond_b_ok_v = s_c0_v_c && (s_f3_c == 3'd6) && seq_uop_v_w && seq_is_last_w && !seq_cap_pc_w &&
                       !seq_cap_sh_w && !s_is_greg_bl_c && !(s_seq_needs_cin_c && nzcv_wait_c) &&
                       p2_is_greg_b_c;
    t2_it_ok_v       = s_c0_v_c && (s_f3_c == 3'd6) && seq_uop_v_w && seq_is_last_w && !seq_cap_pc_w &&
                       !seq_cap_sh_w && !s_is_greg_bl_c && !(s_seq_needs_cin_c && nzcv_wait_c) &&
                       p2_is_greg_it_c;
    t2_movwt_ok_v    = s_c0_v_c && (s_f3_c == 3'd6) && (s_sub_c == 5'd6) && !op0_c.aux32[31] && op0_c.aux32[9] &&
                       (op0_c.aux32[8:4] == 5'b00100) &&
                       p2_c0_v_c && (p2_f3_c == 3'd6) && (p2_sub_c == 5'd6) && !p2_greg_w_c[31] && p2_greg_w_c[9] &&
                       (p2_greg_w_c[8:4] == 5'b01100) && (op0_c.aux32[27:24] == p2_greg_w_c[27:24]);
    g0_movw_imm16_v  = {op0_c.aux32[3:0], op0_c.aux32[10], op0_c.aux32[30:28], op0_c.aux32[23:16]};
    p2_movt_imm16_v  = {p2_greg_w_c[3:0], p2_greg_w_c[10], p2_greg_w_c[30:28], p2_greg_w_c[23:16]};

    // Opt 3/4: Reg-Bank T2-SWAP (op0 = P1-eligible 16b/32b ALU/MOV/Shift/Ext, op1 = independent 16b/32b LD/ST!)
    g0_rd_ra_v = (s_sub_c == 5'd4) || ((g0_fn_c != 4'd0) && (g0_fn_c != 4'd10) && (g0_fn_c != 4'd11));
    g0_rd_rb_v = (s_sub_c != 5'd4) && ((g0_fn_c == 4'd11) || !g0_uimm_v);
    g0_p1_ok_v = s_c0_v_c && (s_f3_c == 3'd6) && (
                   ((s_sub_c == 5'd0) && !(g0_wrrd_c && (g0_rd_v == 5'd15)) &&
                    !((g0_fmt_c == 3'd7) && op0_c.ir[30]) && (
                      (g0_fn_c == 4'd0) || (g0_fn_c == 4'd1) || (g0_fn_c == 4'd2) ||
                      (g0_fn_c == 4'd3) || (g0_fn_c == 4'd4) || (g0_fn_c == 4'd5) ||
                      (g0_fn_c == 4'd10) || (g0_fn_c == 4'd11) || (g0_fn_c == 4'd12) ||
                      (((g0_fn_c == 4'd6) || (g0_fn_c == 4'd7) || (g0_fn_c == 4'd8)) && g0_uimm_v && (g0_imm16_v[7:0] <= 8'd31))
                   )) ||
                   ((s_sub_c == 5'd4) && !op0_c.ir[20]) ||
                   g0_32sr_ok_c || g0_32mi_ok_c || g0_32pl_ok_c
                 );
    m1_amode_v  = op1_c.ir[26:24];
    m1_is_st_v  = (p2_sub_c == 5'd7) ? !p2_greg_w_c[4] : op1_c.ir[20];
    m1_sz2_v    = (p2_sub_c == 5'd7) ? p2_greg_w_c[6:5] : op1_c.ir[23:22];
    m1_f3_v     = m1_is_st_v ? {1'b0, m1_sz2_v}
                : (p2_sub_c == 5'd7) ? {!p2_greg_w_c[8], m1_sz2_v} : {!op1_c.ir[21], m1_sz2_v};
    m1_rt_v     = (p2_sub_c == 5'd7) ? {1'b0, p2_greg_w_c[31:28]}
                : (m1_amode_v == 3'd2) ? {2'd0, p2_greg_w_c[10:8]} : {2'd0, p2_greg_w_c[2:0]};
    m1_rn_v     = (p2_sub_c == 5'd7) ? {1'b0, p2_greg_w_c[3:0]}
                : (m1_amode_v == 3'd2) ? 5'd13                     : {2'd0, p2_greg_w_c[5:3]};
    m1_rm_v     = (p2_sub_c == 5'd7) ? {1'b0, p2_greg_w_c[19:16]}  : {2'd0, p2_greg_w_c[8:6]};
    m1_idx_en_v = (p2_sub_c == 5'd7) ? (!p2_greg_w_c[7] && !p2_greg_w_c[27]) : (m1_amode_v == 3'd1);
    m1_sh2_v    = (p2_sub_c == 5'd7) ? p2_greg_w_c[21:20] : 2'd0;
    m1_imm32_v  = (p2_sub_c == 5'd7) ? (p2_greg_w_c[7] ? {20'd0, p2_greg_w_c[27:16]} : 32'd0)
                : (m1_amode_v == 3'd2) ? {22'd0, p2_greg_w_c[7:0], 2'b00}
                : (m1_amode_v == 3'd0) ? ({27'd0, p2_greg_w_c[10:6]} << m1_sz2_v)
                                       : 32'd0;
    m1_ldst_ok_v = p2_c0_v_c && (p2_f3_c == 3'd6) && (
                     ((p2_sub_c == 5'd1) &&
                      ((m1_amode_v == 3'd0) || (m1_amode_v == 3'd2) ||
                       ((m1_amode_v == 3'd1) && OPT1_AGU_EN && !op1_c.ir[20]))) ||
                     ((p2_sub_c == 5'd7) && (m1_rn_v != 5'd15) && !(!m1_is_st_v && (m1_rt_v == 5'd15)) &&
                      (p2_greg_w_c[7] || (!p2_greg_w_c[27] && OPT1_AGU_EN && !m1_is_st_v)))
                   );
    t2_swap_haz_v = (p0_wr_g_v && ((m1_rn_v == g0_rd_v) ||
                                   (m1_idx_en_v && (m1_rm_v == g0_rd_v)) ||
                                   (m1_is_st_v && (m1_rt_v == g0_rd_v)))) ||
                    (!m1_is_st_v && ((g0_rd_ra_v && (g0_ra_v == m1_rt_v)) ||
                                     (g0_rd_rb_v && (g0_rb_v == m1_rt_v)) ||
                                     (p0_wr_g_v  && (g0_rd_v == m1_rt_v))));
    t2_swap_ok_v = OPT3_RESCHED_EN && !op0_trace_p2_c && g0_p1_ok_v && m1_ldst_ok_v && !t2_swap_haz_v;
    trace_greg_ubr_v = OPT5_TRACE_UOC_EN && op0_trace_p2_c && !pred_blk_act_c && (
                         s_is_greg_b_c ||
                         (s_is_greg_bcc_c && !spec_active_c && !nzcv_wait_c && eval_cond4(greg_bcc_cc_c, live_nzcv_c))
                       );

    // Shared single Pipe-1 Reg-Bank ALU/Shift/Extend encoder (serves BOTH T2 [op1] and T2-SWAP [op0]!)
    t2_enc_sub4_v     = t2_swap_ok_v ? (s_sub_c == 5'd4)  : (p2_sub_c == 5'd4);
    t2_enc_uimm_v     = t2_swap_ok_v ? g0_uimm_v          : g1_uimm_v;
    t2_enc_setfl_v    = t2_swap_ok_v ? g0_setfl_c         : g1_setfl_c;
    t2_enc_fn_v       = t2_swap_ok_v ? g0_fn_c            : g1_fn_c;
    t2_enc_dst_bank_v = t2_swap_ok_v ? g0_dst_bank_v      : g1_dst_bank_v;
    t2_enc_rd_v       = t2_swap_ok_v ? g0_rd_v            : g1_rd_v;
    t2_enc_ra_v       = t2_swap_ok_v ? g0_ra_v            : g1_ra_v;
    t2_enc_rb_v       = t2_swap_ok_v ? g0_rb_v            : g1_rb_v;
    t2_enc_dst_v      = t2_swap_ok_v ? g0_dst_v           : g1_dst_v;
    t2_enc_32mi_v     = t2_swap_ok_v ? g0_32mi_c : g1_32mi_c;
    t2_enc_mimm12_v   = t2_swap_ok_v ? {op0_c.aux32[10], op0_c.aux32[30:28], op0_c.aux32[23:16]}
                                     : {p2_greg_w_c[10], p2_greg_w_c[30:28], p2_greg_w_c[23:16]};
    t2_enc_imm32_v    = t2_enc_32mi_v ? greg32_mod_imm(t2_enc_mimm12_v)
                                      : {16'd0, (t2_swap_ok_v ? g0_imm16_v : g1_imm16_v)};
    t2_enc_ext_v      = t2_swap_ok_v ? op0_c.aux32[7:6]   : p2_greg_w_c[7:6];

    t2_p1_insn_v = 32'h0000_0013;
    t2_p1_sb_v   = '0;
    t2_p1_sb_v.r1_bank      = BANK_GREG;
    t2_p1_sb_v.r2_bank      = BANK_GREG;
    t2_p1_sb_v.rd_bank      = t2_enc_dst_bank_v;
    t2_p1_sb_v.zext32       = 1'b1;
    t2_p1_sb_v.guest_commit = 1'b1;
    if (t2_enc_sub4_v) begin
      unique case (t2_enc_ext_v)
        2'b00: t2_p1_insn_v = rv_enc_i(12'h605, t2_enc_ra_v, 3'b001, t2_enc_rd_v, mosaic_pkg::OP_IMM);
        2'b01: t2_p1_insn_v = rv_enc_i(12'h604, t2_enc_ra_v, 3'b001, t2_enc_rd_v, mosaic_pkg::OP_IMM);
        2'b10: t2_p1_insn_v = rv_enc_r(7'b0000100, REG_ZERO, t2_enc_ra_v, 3'b100, t2_enc_rd_v, mosaic_pkg::OP_32);
        2'b11: t2_p1_insn_v = rv_enc_i(12'h0FF, t2_enc_ra_v, 3'b111, t2_enc_rd_v, mosaic_pkg::OP_IMM);
      endcase
    end else begin
      unique case (t2_enc_fn_v)
        4'd0: begin
          t2_p1_sb_v.r1_bank      = t2_enc_uimm_v ? BANK_WORK : BANK_GREG;
          t2_p1_sb_v.imm_override = t2_enc_uimm_v;
          t2_p1_sb_v.imm_val      = t2_enc_imm32_v;
          t2_p1_sb_v.wr_nzcv      = t2_enc_setfl_v ? 3'd3 : 3'd0;
          t2_p1_insn_v            = rv_enc_i(12'd0, t2_enc_uimm_v ? REG_ZERO : t2_enc_rb_v, 3'b000, t2_enc_dst_v, mosaic_pkg::OP_IMM);
        end
        4'd1: begin
          t2_p1_sb_v.imm_override = t2_enc_uimm_v;
          t2_p1_sb_v.imm_val      = t2_enc_imm32_v;
          t2_p1_sb_v.wr_nzcv      = t2_enc_setfl_v ? 3'd7 : 3'd0;
          t2_p1_insn_v            = t2_enc_uimm_v
                                  ? rv_enc_i(12'd0, t2_enc_ra_v, 3'b000, t2_enc_dst_v, mosaic_pkg::OP_IMM)
                                  : rv_enc_r(7'b0000000, t2_enc_rb_v, t2_enc_ra_v, 3'b000, t2_enc_dst_v, mosaic_pkg::OP_MUL_DIV);
        end
        4'd2: begin
          t2_p1_sb_v.imm_override = t2_enc_uimm_v;
          t2_p1_sb_v.imm_val      = t2_enc_imm32_v;
          t2_p1_sb_v.wr_nzcv      = t2_enc_setfl_v ? 3'd7 : 3'd0;
          t2_p1_insn_v            = rv_enc_r(7'b0100000, t2_enc_rb_v, t2_enc_ra_v, 3'b000, t2_enc_dst_v, mosaic_pkg::OP_MUL_DIV);
        end
        4'd11: begin
          t2_p1_sb_v.r1_bank      = BANK_WORK;
          t2_p1_sb_v.wr_nzcv      = t2_enc_setfl_v ? 3'd7 : 3'd0;
          t2_p1_insn_v            = rv_enc_r(7'b0100000, t2_enc_rb_v, REG_ZERO, 3'b000, t2_enc_dst_v, mosaic_pkg::OP_MUL_DIV);
        end
        4'd3: begin
          t2_p1_sb_v.imm_override = t2_enc_uimm_v;
          t2_p1_sb_v.imm_val      = t2_enc_imm32_v;
          t2_p1_sb_v.wr_nzcv      = t2_enc_setfl_v ? 3'd3 : 3'd0;
          t2_p1_insn_v            = rv_enc_r(7'b0000000, t2_enc_rb_v, t2_enc_ra_v, 3'b111, t2_enc_dst_v, mosaic_pkg::OP_MUL_DIV);
        end
        4'd4: begin
          t2_p1_sb_v.imm_override = t2_enc_uimm_v;
          t2_p1_sb_v.imm_val      = t2_enc_imm32_v;
          t2_p1_sb_v.wr_nzcv      = t2_enc_setfl_v ? 3'd3 : 3'd0;
          t2_p1_insn_v            = rv_enc_r(7'b0000000, t2_enc_rb_v, t2_enc_ra_v, 3'b110, t2_enc_dst_v, mosaic_pkg::OP_MUL_DIV);
        end
        4'd5: begin
          t2_p1_sb_v.imm_override = t2_enc_uimm_v;
          t2_p1_sb_v.imm_val      = t2_enc_imm32_v;
          t2_p1_sb_v.wr_nzcv      = t2_enc_setfl_v ? 3'd3 : 3'd0;
          t2_p1_insn_v            = rv_enc_r(7'b0000000, t2_enc_rb_v, t2_enc_ra_v, 3'b100, t2_enc_dst_v, mosaic_pkg::OP_MUL_DIV);
        end
        4'd10: begin
          t2_p1_sb_v.r1_bank      = BANK_WORK;
          t2_p1_sb_v.imm_override = t2_enc_uimm_v;
          t2_p1_sb_v.imm_val      = t2_enc_imm32_v;
          t2_p1_sb_v.wr_nzcv      = t2_enc_setfl_v ? 3'd3 : 3'd0;
          t2_p1_insn_v            = rv_enc_r(7'b0100000, t2_enc_rb_v, REG_ZERO, 3'b100, t2_enc_dst_v, mosaic_pkg::OP_MUL_DIV);
        end
        4'd12: begin
          t2_p1_sb_v.imm_override = t2_enc_uimm_v;
          t2_p1_sb_v.imm_val      = t2_enc_imm32_v;
          t2_p1_sb_v.wr_nzcv      = t2_enc_setfl_v ? 3'd3 : 3'd0;
          t2_p1_insn_v            = rv_enc_r(7'b0100000, t2_enc_rb_v, t2_enc_ra_v, 3'b111, t2_enc_dst_v, mosaic_pkg::OP_MUL_DIV);
        end
        default: begin // Immediate shift by 0..31 (LSLS/LSRS/ASRS #imm5 on Pipe-1!)
          if (t2_enc_imm32_v[4:0] == 5'd0) begin
            t2_p1_sb_v.wr_nzcv = t2_enc_setfl_v ? 3'd3 : 3'd0;
            t2_p1_insn_v       = rv_enc_i(12'd0, t2_enc_ra_v, 3'b000, t2_enc_dst_v, mosaic_pkg::OP_IMM);
          end else begin
            t2_p1_sb_v.wr_nzcv = t2_enc_setfl_v ? 3'd5 : 3'd0;
            t2_p1_insn_v       = (t2_enc_fn_v == 4'd6)
                               ? rv_enc_i({7'b0000000, t2_enc_imm32_v[4:0]}, t2_enc_ra_v, 3'b001, t2_enc_dst_v, mosaic_pkg::OP_IMM_32)
                               : (t2_enc_fn_v == 4'd7)
                               ? rv_enc_i({7'b0000000, t2_enc_imm32_v[4:0]}, t2_enc_ra_v, 3'b101, t2_enc_dst_v, mosaic_pkg::OP_IMM_32)
                               : rv_enc_i({7'b0100000, t2_enc_imm32_v[4:0]}, t2_enc_ra_v, 3'b101, t2_enc_dst_v, mosaic_pkg::OP_IMM_32);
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
    rat_after_pair_v = 5'sd0;

    // Export Slot-1 Reg-Bank ALU decoder for Opt 5 Speculative Conditional Trace-UOC P1!
`ifdef GOWIN_FPGA_FIT_NOPAIR
    trace_t2_p1_ok_c            = 1'b0;
    trace_t2_p1_insn_c          = 32'h0000_0013;
    trace_t2_p1_sb_c            = '0;

    if (1'b0) begin
`else
    trace_t2_p1_ok_c            = t2_p1_ok_v;
    trace_t2_p1_insn_c          = t2_p1_insn_v;
    trace_t2_p1_sb_c            = t2_p1_sb_v;

    if ((fe_st_q == FE_STREAM) && (step_q == 4'd0) && (!pred_blk_act_c || (pred_blk_last_c && s_ex_pred_ok_c)) &&
        nano_active_valid_o && op1_v_c) begin
`endif
      // ---- Opt 5 Hot-Loop Micro-Trace UOC: Taken-Path Trace Execution (0 Branch Cycles!) ----
      if (op0_trace_p2_c) begin
        if (trace_greg_ubr_v && m1_ldst_ok_v) begin
          iss_valid_c               = 1'b1;
          iss_p0_pc_c               = greg_br_tgt_c;
          iss_p0_sb_c               = '0;
          iss_p0_sb_c.r1_bank       = BANK_GREG;
          iss_p0_sb_c.r2_bank       = BANK_GREG;
          iss_p0_sb_c.rd_bank       = BANK_GREG;
          iss_p0_sb_c.is_linmem     = 1'b1;
          iss_p0_sb_c.linmem_idx_en = m1_idx_en_v;
          iss_p0_sb_c.linmem_idx_p1 = 1'b0;
          iss_p0_sb_c.linmem_idx_sh = m1_sh2_v;
          iss_p0_sb_c.imm_override  = 1'b1;
          pair_imm_sel_v            = 4'd7;
          iss_p0_sb_c.zext32        = 1'b1;
          iss_p0_sb_c.guest_commit  = 1'b1;
          iss_p0_sb_c.guest_commit2 = 1'b1;
          iss_p0_insn_c             = m1_is_st_v
                                    ? rv_enc_s(12'd0, m1_rt_v, m1_rn_v, m1_f3_v, mosaic_pkg::OP_STORE)
                                    : rv_enc_i({7'd0, (m1_idx_en_v ? m1_rm_v : REG_ZERO)},
                                               m1_rn_v, m1_f3_v, m1_rt_v, mosaic_pkg::OP_LOAD);
          iss_is_redir_c            = 1'b1;
          iss_next_pc_c             = greg_br_tgt_c + {28'd0, op1_c.len};
        end else if (trace_greg_ubr_v && t2_p1_ok_v) begin
          iss_valid_c               = 1'b1;
          iss_p0_insn_c             = t2_p1_insn_v;
          iss_p0_sb_c               = '0;
          iss_p0_sb_c.r1_bank       = t2_p1_sb_v.r1_bank;
          iss_p0_sb_c.r2_bank       = t2_p1_sb_v.r2_bank;
          iss_p0_sb_c.rd_bank       = t2_p1_sb_v.rd_bank;
          iss_p0_sb_c.imm_override  = t2_p1_sb_v.imm_override;
          pair_imm_sel_v            = 4'd9;
          iss_p0_sb_c.zext32        = t2_p1_sb_v.zext32;
          iss_p0_sb_c.wr_nzcv       = t2_p1_sb_v.wr_nzcv;
          iss_p0_sb_c.guest_commit  = 1'b1;
          iss_p0_sb_c.guest_commit2 = 1'b1;
          iss_is_redir_c            = 1'b1;
          iss_next_pc_c             = greg_br_tgt_c + {28'd0, op1_c.len};
        end else if (op0_trace_br_c && op1_any_uop_sup_c &&
                     (({1'b0, eff_rat_cnt_c} + {3'd0, sup0_need_push_w}) <= 5'd8) &&
                     (({1'b0, sup0_p0_sb_w.guest_extra_ret} + 4'd1) <= 4'd7)) begin
          iss_valid_c                 = 1'b1;
          iss_p0_pc_c                 = s_br_cached_tgt_c;
          iss_p0_insn_c               = sup0_p0_insn_w;
          iss_p0_sb_c                 = sup0_p0_sb_w;
          iss_p0_sb_c.guest_extra_ret = sup0_p0_sb_w.guest_extra_ret + 3'd1;
          pair_imm_sel_v              = 4'd6;
          p1_sel_v                    = sup0_p1_v_w ? 4'd8 : 4'd0;
          iss_stack_delta_c           = sup0_delta_w;
          iss_gc_drop_c               = s_br_cached_gdrop_c;
          iss_is_redir_c              = 1'b1;
          iss_next_pc_c               = s_br_cached_tgt_c + {28'd0, op1_c.len};
        end else if (op0_trace_br_c && s1_push_any_c && (eff_rat_cnt_c <= 4'd7)) begin
          iss_valid_c                 = 1'b1;
          iss_p0_sb_c                 = '0;
          iss_p0_sb_c.r1_bank         = s1_p1_r1_bank_v;
          iss_p0_sb_c.r2_bank         = BANK_WORK;
          iss_p0_sb_c.rd_bank         = BANK_WORK;
          iss_p0_sb_c.imm_override    = s1_p1_imm_ov_v;
          pair_imm_sel_v              = 4'd4;
          iss_p0_sb_c.zext32          = s1_p1_zext32_v;
          iss_p0_sb_c.guest_commit    = 1'b1;
          iss_p0_sb_c.guest_commit2   = 1'b1;
          iss_p0_insn_c               = rv_enc_i(12'd0, s1_p1_r1_reg_v, 3'b000, eff_push_r_c, mosaic_pkg::OP_IMM);
          iss_stack_delta_c           = 3'sd1;
          iss_gc_drop_c               = s_br_cached_gdrop_c;
          iss_is_redir_c              = 1'b1;
          iss_next_pc_c               = s_br_cached_tgt_c + {28'd0, op1_c.len};
        end
      end else if (f2_en_v) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        iss_p0_sb_c.pred_en      = pred_blk_act_c;
        iss_p0_sb_c.pred_cc      = pred_blk_q[7:4];
        iss_p0_sb_c.guest_commit = 1'b1;
        iss_p0_sb_c.guest_commit2= 1'b1;
        iss_p0_sb_c.g_br_chk     = 1'b1;
        iss_p0_sb_c.g_br_kind    = GBR_EX_NZCV;
        iss_p0_sb_c.g_br_cc      = p2_bcc_cc_c;
        iss_p0_sb_c.g_br_pred_tkn= f2_pred_tkn_v;
        p1_sel_v                 = 4'd1;
        iss_is_spec_br_c         = 1'b1;
        iss_spec_pred_tkn_c      = f2_pred_tkn_v;
        iss_is_redir_c           = f2_pred_tkn_v;
        iss_next_pc_c            = f2_pred_tkn_v ? p2_bcc_tgt_c : p2_next_pc_c;
      end else if (!pred_blk_act_c) begin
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

      // ---- Opt 2 F1-LTEE / F1-ALU / F1-SUP-ALU: 1-Cycle EX-Resolved Branch Fusion via GBR_EX_NZCV! ----
      end else if (f1_ltee_v || f1_alu_v || f1_sup_alu_v) begin
        iss_valid_c                 = 1'b1;
        iss_p0_insn_c               = f1_sup_alu_v ? {sup0_p0_insn_w[31:12], REG_ZERO, sup0_p0_insn_w[6:0]}
                                    : f1_alu_v     ? {seq_uop_insn_w[31:12], REG_ZERO, seq_uop_insn_w[6:0]}
                                                   : seq_uop_insn_w;
        iss_p0_sb_c                 = f1_sup_alu_v ? sup0_p0_sb_w : seq_uop_sb_w;
        if (f1_sup_alu_v || f1_alu_v) iss_p0_sb_c.rd_bank = BANK_WORK;
        iss_p0_sb_c.wr_nzcv         = 3'd3;
        iss_p0_sb_c.guest_commit    = 1'b1;
        iss_p0_sb_c.guest_commit2   = 1'b1;
        iss_p0_sb_c.g_br_chk        = 1'b1;
        iss_p0_sb_c.g_br_kind       = GBR_EX_NZCV;
        iss_p0_sb_c.g_br_cc         = (p2_sub_c == 5'd2) ? 4'h0 : 4'h1; // EQ for `if` (branch if 0), NE for `br_if`
        iss_p0_sb_c.g_br_use_fe_tgt = (p2_sub_c == 5'd6);
        iss_p0_sb_c.g_br_pred_tkn   = f1_pred_tkn_v;
        iss_stack_delta_c           = f1_sup_alu_v ? 3'sd0 : (f1_ltee_v ? -3'sd1 : -3'sd2);
        iss_is_spec_br_c            = 1'b1;
        iss_is_f1_br_if_c           = (p2_sub_c == 5'd6);
        iss_is_f1_if_c              = (p2_sub_c == 5'd2);
        iss_spec_pred_tkn_c         = f1_pred_tkn_v;
        iss_f1_pop_c                = f1_sup_alu_v ? 4'd0 : (f1_ltee_v ? 4'd1 : 4'd2);
        iss_is_redir_c              = f1_pred_tkn_v;
        iss_next_pc_c               = f1_pred_tkn_v ? ((p2_sub_c == 5'd2) ? p2_if_tgt_c : bpu_pred_i.target[31:0]) : p2_next_pc_c;
        pair_imm_sel_v              = f1_sup_alu_v ? 4'd6 : 4'd0;

      // ---- W1: Stack Push (`local.get`/`global.get`/`const`) Folded into Consumer! ----
      end else if ((s0_reg_push_c || s0_const_c) && p2_c0_v_c && !p2_loc_vec_c) begin
        if ((p2_f3_c == 3'd0) && (p2_sub_c == 5'd0) && (eff_rat_cnt_c >= 4'd1)) begin // W1a: Push + Binary ALU
          iss_valid_c              = 1'b1;
          pair_prod_tos_v          = 1'b1;
          w1a_ok_v                 = 1'b1;
          iss_p0_sb_c              = '0;
          iss_p0_sb_c.r1_bank      = BANK_WORK;
          iss_p0_sb_c.r2_bank      = s0_const_c ? BANK_WORK : s0_src_bank_c;
          iss_p0_sb_c.rd_bank      = BANK_WORK;
          iss_p0_sb_c.imm_override = s0_const_c;
          pair_imm_sel_v           = 4'd1;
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
          pair_imm_sel_v           = 4'd1;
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
`ifndef GOWIN_FPGA_FIT
          w1d_ok_v                 = 1'b1;
`endif
          iss_p0_sb_c              = '0;
          iss_p0_sb_c.rd_bank      = BANK_WORK;
          iss_p0_sb_c.cmp_to_rd    = 1'b1;
          iss_p0_sb_c.cmp32        = !p2_f7_c[6];
          iss_p0_sb_c.imm_override = s0_const_c;
          pair_imm_sel_v           = 4'd1;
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
          pair_imm_sel_v           = s0_const_c ? 4'd3 : 4'd2;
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
          pair_imm_sel_v           = (s0_const_c && (op0_c.aux32 != 32'd0)) ? 4'd5 : 4'd2;
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          iss_p0_insn_c            = rv_enc_s(12'd0, s0_const_c ? REG_ZERO : s0_src_reg_c, eff_tos_r_c, {1'b0, op1_c.ir[18:17]}, mosaic_pkg::OP_STORE);
          iss_stack_delta_c        = -3'sd1;
        end else if ((p2_f3_c == 3'd2) && ((p2_sub_c[2:0] == 3'd1) || (p2_sub_c[2:0] == 3'd5))) begin // W1h: Push + local.set/global.set
          iss_valid_c              = 1'b1;
          iss_p0_sb_c              = '0;
          iss_p0_sb_c.r1_bank      = s0_const_c ? BANK_WORK : s0_src_bank_c;
          iss_p0_sb_c.r2_bank      = BANK_WORK;
          iss_p0_sb_c.rd_bank      = (p2_sub_c[2:0] == 3'd1) ? frame_bank_c : BANK_WORK;
          iss_p0_sb_c.imm_override = s0_const_c;
          pair_imm_sel_v           = 4'd1;
          iss_p0_sb_c.zext32       = s0_const_c && !op0_c.ir[25];
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          iss_p0_insn_c            = rv_enc_i(12'd0, s0_const_c ? REG_ZERO : s0_src_reg_c, 3'b000,
                                              (p2_sub_c[2:0] == 3'd1) ? op1_c.ir[24:20] : (5'd1 + {2'd0, op1_c.aux32[2:0]}),
                                              mosaic_pkg::OP_IMM);
          iss_stack_delta_c        = 3'sd0;
        end
      end

      // ---- Opt 1 (W-AGU): Stack 32-Bit Add + Linear-Memory Load -> 1 Indexed I08 Load uop! ----
      if (!iss_valid_c && OPT1_AGU_EN && s_c0_v_c && (s_f3_c == 3'd0) && (s_sub_c == 5'd0) &&
          (op0_c.ir[31:25] == 7'd10) && (eff_rat_cnt_c >= 4'd2) &&
          p2_c0_v_c && (p2_f3_c == 3'd3) && !op1_c.ir[15]) begin
        iss_valid_c               = 1'b1;
        pair_prod_tos_v           = 1'b1;
        iss_p0_sb_c               = '0;
        iss_p0_sb_c.r1_bank       = BANK_WORK;
        iss_p0_sb_c.r2_bank       = BANK_WORK;
        iss_p0_sb_c.rd_bank       = BANK_WORK;
        iss_p0_sb_c.is_linmem     = 1'b1;
        iss_p0_sb_c.linmem_idx_en = 1'b1;
        iss_p0_sb_c.linmem_idx_p1 = 1'b0;
        iss_p0_sb_c.linmem_idx_sh = 2'd0;
        iss_p0_sb_c.imm_override  = 1'b1;
        pair_imm_sel_v            = 4'd2;
        iss_p0_sb_c.zext32        = !op1_c.ir[20];
        iss_p0_sb_c.guest_commit  = 1'b1;
        iss_p0_sb_c.guest_commit2 = 1'b1;
        iss_p0_insn_c             = rv_enc_i({7'd0, eff_tos_r_c}, eff_nos_r_c,
                                             {!op1_c.ir[16] && (op1_c.ir[19:17] != 3'd3), op1_c.ir[18:17]},
                                             eff_nos_r_c, mosaic_pkg::OP_LOAD);
        iss_stack_delta_c         = -3'sd1;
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
        p1_sel_v                 = 4'd2;
        iss_stack_delta_c        = seq_stack_delta_w;

      // ---- W3 (Push + Push), W4 (Op + Push), W-SET2 (Set/Store + Set on Pipe-1!) ----
      end else if (!iss_valid_c && s0_push_any_c && s1_push_any_c && (eff_rat_cnt_c <= 4'd6)) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        p1_sel_v                 = 4'd4;
        p1_slot_v                = eff_tos_ptr_c + 3'd2;
        iss_stack_delta_c        = 3'sd2;
      end else if (!iss_valid_c && s0_w4_ok_v && s1_push_any_c && !w4_raw_v && w4_rat_ok_v) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        p1_sel_v                 = 4'd4;
        p1_slot_v                = w4_p1_slot_v;
        iss_stack_delta_c        = seq_stack_delta_w + 3'sd1;

      // ---- Opt 4B Wide-Imm Lo+Hi 1-Cycle Macro-Fusion (3 cyc -> 1 single 32b ADDI!) ----
      end else if (!iss_valid_c && t2_movwt_ok_v) begin
        iss_valid_c              = 1'b1;
        iss_p0_sb_c              = '0;
        iss_p0_sb_c.r1_bank      = BANK_WORK;
        iss_p0_sb_c.r2_bank      = BANK_WORK;
        iss_p0_sb_c.rd_bank      = BANK_GREG;
        iss_p0_sb_c.imm_override = 1'b1;
        pair_imm_sel_v           = 4'd8;
        iss_p0_sb_c.zext32       = 1'b1;
        iss_p0_sb_c.guest_commit = 1'b1;
        iss_p0_sb_c.guest_commit2= 1'b1;
        iss_p0_insn_c            = rv_enc_i(12'd0, REG_ZERO, 3'b000, {1'b0, op0_c.aux32[27:24]}, mosaic_pkg::OP_IMM);
        iss_stack_delta_c        = 3'sd0;

      // ---- T2: Register-Bank Dual-Issue (Op0 on P0 + ALU/Shift/Extend on P1!) ----
      end else if (!iss_valid_c && t2_p0_ok_v && t2_p1_ok_v && !t2_haz_v) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        // Lossless Opt 2 DFE: suppress op0's dead flag write ONLY on atomic T2 dual-issue!
        if (op0_c.ir[7] && g1_setfl_c) iss_p0_sb_c.wr_nzcv = 3'd0;
        p1_sel_v                 = 4'd3;
        iss_stack_delta_c        = 3'sd0;

      // ---- Opt 3 T2-SWAP: Register-Bank ALU/Shift/Extend (P1) + Independent LD/ST (P0, hoisted 1 cycle!) ----
      end else if (!iss_valid_c && t2_swap_ok_v) begin
        iss_valid_c                    = 1'b1;
        iss_p0_pc_c                    = s_next_pc_c;
        iss_swap_p1_dl_c               = 3'sd0;
        iss_p0_sb_c                    = '0;
        iss_p0_sb_c.r1_bank            = BANK_GREG;
        iss_p0_sb_c.r2_bank            = BANK_GREG;
        iss_p0_sb_c.rd_bank            = BANK_GREG;
        iss_p0_sb_c.is_linmem          = 1'b1;
        iss_p0_sb_c.linmem_idx_en      = m1_idx_en_v;
        iss_p0_sb_c.linmem_idx_p1      = 1'b0;
        iss_p0_sb_c.linmem_idx_sh      = m1_sh2_v;
        iss_p0_sb_c.imm_override       = 1'b1;
        pair_imm_sel_v                 = 4'd7;
        iss_p0_sb_c.zext32             = 1'b1;
        iss_p0_sb_c.guest_commit       = 1'b1;
        iss_p0_sb_c.p0_is_younger_swap = 1'b1;
        iss_p0_insn_c                  = m1_is_st_v
                                       ? rv_enc_s(12'd0, m1_rt_v, m1_rn_v, m1_f3_v, mosaic_pkg::OP_STORE)
                                       : rv_enc_i({7'd0, (m1_idx_en_v ? m1_rm_v : REG_ZERO)},
                                                  m1_rn_v, m1_f3_v, m1_rt_v, mosaic_pkg::OP_LOAD);
        p1_sel_v                       = 4'd3;
        iss_stack_delta_c              = 3'sd0;

      // ---- T2-UncondB: 1-Cycle Register-Bank Op + Unconditional Branch Fusion (0 Branch Cycles!) ----
      end else if (!iss_valid_c && t2_uncond_b_ok_v) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        iss_p0_sb_c.guest_commit = 1'b1;
        iss_p0_sb_c.guest_commit2= 1'b1;
        p1_sel_v                 = 4'd1;
        iss_next_pc_c            = p2_b_tgt_c;
        iss_is_redir_c           = 1'b1;
        iss_stack_delta_c        = 3'sd0;

      // ---- T2-PredBlk: 1-Cycle Register-Bank Op + Predicated-Block Latch Fusion (0 Latch Cycles!) ----
      end else if (!iss_valid_c && t2_it_ok_v) begin
        iss_valid_c              = 1'b1;
        iss_p0_insn_c            = seq_uop_insn_w;
        iss_p0_sb_c              = seq_uop_sb_w;
        iss_p0_sb_c.guest_commit = 1'b1;
        iss_p0_sb_c.guest_commit2= 1'b1;
        p1_sel_v                 = 4'd1;
        iss_t2_it_c              = (op1_c.aux32[3:0] != 4'd0);
        iss_stack_delta_c        = 3'sd0;
      end

      // ---- Opt 2 T2-SUPER / W-SUP-PUSH + Opt 3 OP_SUPER/Push T2-SWAP + W-PRE-MRK! ----
      if (!iss_valid_c && t2_sup_p0_ok_v) begin
        iss_valid_c       = 1'b1;
        iss_p0_insn_c     = s_sup_v_c ? sup0_p0_insn_w : seq_uop_insn_w;
        iss_p0_sb_c       = s_sup_v_c ? sup0_p0_sb_w   : seq_uop_sb_w;
        pair_imm_sel_v    = s_sup_v_c ? 4'd6           : 4'd0;
        p1_sel_v          = 4'd6;
        iss_stack_delta_c = (s_sup_v_c ? sup0_delta_w : seq_stack_delta_w) + t2_sup_delta_w;
      end else if (!iss_valid_c && fe_sup_swap_try_c && t2_sup_ok_w) begin
        iss_valid_c                    = 1'b1;
        iss_p0_pc_c                    = s_next_pc_c;
        iss_swap_p1_dl_c               = t2_sup_delta_w;
        iss_p0_insn_c                  = sup0_p0_insn_w;
        iss_p0_sb_c                    = sup0_p0_sb_w;
        iss_p0_sb_c.p0_is_younger_swap = 1'b1;
        pair_imm_sel_v                 = 4'd6;
        p1_sel_v                       = 4'd6;
        iss_stack_delta_c              = sup0_delta_w + t2_sup_delta_w;
      end else if (!iss_valid_c && fe_push_swap_try_c && !push_swap_war_v &&
                   (({1'b0, eff_rat_cnt_c} + 5'd1 + {3'd0, sup0_need_push_w}) <= 5'd8)) begin
        iss_valid_c                    = 1'b1;
        iss_p0_pc_c                    = s_next_pc_c;
        iss_swap_p1_dl_c               = 3'sd1;
        iss_p0_insn_c                  = sup0_p0_insn_w;
        iss_p0_sb_c                    = sup0_p0_sb_w;
        iss_p0_sb_c.p0_is_younger_swap = 1'b1;
        pair_imm_sel_v                 = 4'd6;
        p1_sel_v                       = 4'd7;
        p1_slot_v                      = eff_tos_ptr_c + 3'd1;
        iss_stack_delta_c              = sup0_delta_w + 3'sd1;
      end else if (!iss_valid_c && fe_ltee_swap_try_c &&
                   !(sup0_u1_w  && (sup0_r1b_w     == frame_bank_c) && (sup0_r1_w     == op0_c.ir[24:20])) &&
                   !(sup0_u2_w  && (sup0_r2b_w     == frame_bank_c) && (sup0_r2_w     == op0_c.ir[24:20])) &&
                   !(sup0_wr_v_w&& (sup0_wr_bank_w == frame_bank_c) && (sup0_wr_reg_w == op0_c.ir[24:20])) &&
                   (({1'b0, eff_rat_cnt_c} + {3'd0, sup0_need_push_w}) <= 5'd8)) begin
        iss_valid_c                    = 1'b1;
        iss_p0_pc_c                    = s_next_pc_c;
        iss_swap_p1_dl_c               = 3'sd0;
        iss_p0_insn_c                  = sup0_p0_insn_w;
        iss_p0_sb_c                    = sup0_p0_sb_w;
        iss_p0_sb_c.p0_is_younger_swap = 1'b1;
        pair_imm_sel_v                 = 4'd6;
        p1_sel_v                       = 4'd10;
        iss_stack_delta_c              = sup0_delta_w;
      end else if (!iss_valid_c && wsup_push_ok_v) begin
        iss_valid_c       = 1'b1;
        iss_p0_insn_c     = sup0_p0_insn_w;
        iss_p0_sb_c       = sup0_p0_sb_w;
        pair_imm_sel_v    = 4'd6;
        p1_sel_v          = 4'd4;
        p1_slot_v         = eff_tos_ptr_c + sup0_delta_w[2:0] + 3'd1;
        iss_stack_delta_c = sup0_delta_w + 3'sd1;
      end else if (!iss_valid_c && fe_premrk_sup_try_c &&
                   (({1'b0, eff_rat_cnt_c} + {3'd0, sup0_need_push_w}) <= 5'd8) &&
                   (({1'b0, sup0_p0_sb_w.guest_extra_ret} + {1'b0, op0_pre_mrk_cnt_c}) <= 4'd7)) begin
        // Opt 3 W-PRE-MRK: op0 = block/loop/end/SUP_BLK2/SUP_MRK_RUN + op1 = OP_SUPER in 1 cycle!
        iss_valid_c                 = 1'b1;
        iss_p0_pc_c                 = s_next_pc_c;
        iss_p0_insn_c               = sup0_p0_insn_w;
        iss_p0_sb_c                 = sup0_p0_sb_w;
        iss_p0_sb_c.guest_extra_ret = sup0_p0_sb_w.guest_extra_ret + op0_pre_mrk_cnt_c;
        pair_imm_sel_v              = 4'd6;
        p1_sel_v                    = sup0_p1_v_w ? 4'd8 : 4'd0;
        iss_stack_delta_c           = sup0_delta_w;
        iss_gc_pre_c                = 1'b1;
        iss_gc_drop_c               = s_is_end_fast_c ? 8'd1 : (s_sup_end_full_c ? {5'd0, op0_sup_mrk_cnt_c} : 8'd0);
        iss_gc_push_c               = s_is_block_c || s_is_loop_c || s_sup_blk_fast_c;
        iss_gc_push2_c              = s_sup_blk_fast_c;
        iss_gc_is_loop_c            = s_is_loop_c;
      end else if (!iss_valid_c && op0_pre_mrk_c && s1_push_any_c && (eff_rat_cnt_c <= 4'd7) &&
                   (op0_pre_mrk_cnt_c <= 3'd6)) begin
        // Opt 3 W-PRE-MRK: op0 = block/loop/end/SUP_BLK2/SUP_MRK_RUN + op1 = Stack Push in 1 cycle!
        iss_valid_c                 = 1'b1;
        iss_p0_sb_c                 = '0;
        iss_p0_sb_c.r1_bank         = s1_p1_r1_bank_v;
        iss_p0_sb_c.r2_bank         = BANK_WORK;
        iss_p0_sb_c.rd_bank         = BANK_WORK;
        iss_p0_sb_c.imm_override    = s1_p1_imm_ov_v;
        pair_imm_sel_v              = 4'd4;
        iss_p0_sb_c.zext32          = s1_p1_zext32_v;
        iss_p0_sb_c.guest_commit    = 1'b1;
        iss_p0_sb_c.guest_extra_ret = op0_pre_mrk_cnt_c;
        iss_p0_insn_c               = rv_enc_i(12'd0, s1_p1_r1_reg_v, 3'b000, eff_push_r_c, mosaic_pkg::OP_IMM);
        iss_stack_delta_c           = 3'sd1;
        iss_gc_pre_c                = 1'b1;
        iss_gc_drop_c               = s_is_end_fast_c ? 8'd1 : (s_sup_end_full_c ? {5'd0, op0_sup_mrk_cnt_c} : 8'd0);
        iss_gc_push_c               = s_is_block_c || s_is_loop_c || s_sup_blk_fast_c;
        iss_gc_push2_c              = s_sup_blk_fast_c;
        iss_gc_is_loop_c            = s_is_loop_c;
      end

      // ---- W-BR / W-MRK: Any 1-Cycle Stack Op / OP_SUPER + Cached `br`/`else` OR 0-uop Marker (`drop`/`block`/`loop`/`end`/`SUP_MRK_RUN`) ----
`ifdef GOWIN_FPGA_FIT
      if (!iss_valid_c && (w0uop_base_ok_v || w0uop_sup_ok_v)) begin
        wm_insn_v = w0uop_sup_ok_v ? sup0_p0_insn_w : seq_uop_insn_w;
        wm_sb_v   = w0uop_sup_ok_v ? sup0_p0_sb_w   : seq_uop_sb_w;
        wm_dl_v   = w0uop_sup_ok_v ? sup0_delta_w   : seq_stack_delta_w;
        wm_hit_v  = 1'b0;
        wm_c2_v   = 1'b1;
        wm_eret_v = wm_sb_v.guest_extra_ret;
        if (p2_br_cached_c && (eff_gcsp_c >= (frame_gcsp_base_q + p2_br_gdrop_c))) begin
          wm_hit_v       = 1'b1;
          iss_gc_drop_c  = p2_br_gdrop_c;
          iss_next_pc_c  = p2_br_tgt_c;
          iss_is_redir_c = 1'b1;
        end else if (p2_is_drop_c && (($signed({1'b0, eff_rat_cnt_c}) + $signed({{2{wm_dl_v[2]}}, wm_dl_v})) >= 5'sd1)) begin
          wm_hit_v       = 1'b1;
          wm_dl_v        = wm_dl_v - 3'sd1;
        end else if (p2_sup_end_v && (({1'b0, wm_sb_v.guest_extra_ret} + {1'b0, op1_c.ir[13:11]}) <= 4'd7)) begin
          wm_hit_v       = 1'b1;
          wm_c2_v        = 1'b0;
          wm_eret_v      = wm_sb_v.guest_extra_ret + op1_c.ir[13:11];
          iss_gc_drop_c  = {5'd0, op1_c.ir[13:11]};
        end else if (p2_is_end_c) begin
          wm_hit_v       = 1'b1;
          iss_gc_drop_c  = 8'd1;
        end else if (p2_sup_blk2_v && (({1'b0, wm_sb_v.guest_extra_ret} + 4'd2) <= 4'd7)) begin
          wm_hit_v       = 1'b1;
          wm_c2_v        = 1'b0;
          wm_eret_v      = wm_sb_v.guest_extra_ret + 3'd2;
          iss_gc_push_c  = 1'b1;
          iss_gc_push2_c = 1'b1;
        end else if ((p2_is_blk_c || p2_is_loop_c) && spec_gc_push_safe_c) begin
          wm_hit_v         = 1'b1;
          iss_gc_push_c    = 1'b1;
          iss_gc_is_loop_c = p2_is_loop_c;
        end
        if (wm_hit_v) begin
          iss_valid_c                 = 1'b1;
          iss_p0_insn_c               = wm_insn_v;
          iss_p0_sb_c                 = wm_sb_v;
          iss_p0_sb_c.guest_commit    = 1'b1;
          iss_p0_sb_c.guest_commit2   = wm_c2_v ? 1'b1 : wm_sb_v.guest_commit2;
          iss_p0_sb_c.guest_extra_ret = wm_eret_v;
          pair_imm_sel_v              = w0uop_sup_ok_v ? 4'd6 : 4'd0;
          iss_stack_delta_c           = wm_dl_v;
        end
      end
`else
      if (!iss_valid_c && (w0uop_base_ok_v || w0uop_sup_ok_v)) begin
        wm_insn_v = w0uop_sup_ok_v ? sup0_p0_insn_w : seq_uop_insn_w;
        wm_sb_v   = w0uop_sup_ok_v ? sup0_p0_sb_w   : seq_uop_sb_w;
        wm_dl_v   = w0uop_sup_ok_v ? sup0_delta_w   : seq_stack_delta_w;
        if (p2_br_cached_c && (eff_gcsp_c >= (frame_gcsp_base_q + p2_br_gdrop_c))) begin
          iss_valid_c              = 1'b1;
          iss_p0_insn_c            = wm_insn_v;
          iss_p0_sb_c              = wm_sb_v;
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          pair_imm_sel_v           = w0uop_sup_ok_v ? 4'd6 : 4'd0;
          iss_stack_delta_c        = wm_dl_v;
          iss_gc_drop_c            = p2_br_gdrop_c;
          iss_next_pc_c            = p2_br_tgt_c;
          iss_is_redir_c           = 1'b1;
        end else if (p2_is_drop_c && (($signed({1'b0, eff_rat_cnt_c}) + $signed({{2{wm_dl_v[2]}}, wm_dl_v})) >= 5'sd1)) begin
          iss_valid_c              = 1'b1;
          iss_p0_insn_c            = wm_insn_v;
          iss_p0_sb_c              = wm_sb_v;
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          pair_imm_sel_v           = w0uop_sup_ok_v ? 4'd6 : 4'd0;
          iss_stack_delta_c        = wm_dl_v - 3'sd1;
        end else if (p2_sup_end_v && (({1'b0, wm_sb_v.guest_extra_ret} + {1'b0, op1_c.ir[13:11]}) <= 4'd7)) begin
          iss_valid_c                 = 1'b1;
          iss_p0_insn_c               = wm_insn_v;
          iss_p0_sb_c                 = wm_sb_v;
          iss_p0_sb_c.guest_commit    = 1'b1;
          iss_p0_sb_c.guest_extra_ret = wm_sb_v.guest_extra_ret + op1_c.ir[13:11];
          pair_imm_sel_v              = w0uop_sup_ok_v ? 4'd6 : 4'd0;
          iss_stack_delta_c           = wm_dl_v;
          iss_gc_drop_c               = {5'd0, op1_c.ir[13:11]};
        end else if (p2_is_end_c) begin
          iss_valid_c              = 1'b1;
          iss_p0_insn_c            = wm_insn_v;
          iss_p0_sb_c              = wm_sb_v;
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          pair_imm_sel_v           = w0uop_sup_ok_v ? 4'd6 : 4'd0;
          iss_stack_delta_c        = wm_dl_v;
          iss_gc_drop_c            = 8'd1;
        end else if (p2_sup_blk2_v && (({1'b0, wm_sb_v.guest_extra_ret} + 4'd2) <= 4'd7)) begin
          iss_valid_c                 = 1'b1;
          iss_p0_insn_c               = wm_insn_v;
          iss_p0_sb_c                 = wm_sb_v;
          iss_p0_sb_c.guest_commit    = 1'b1;
          iss_p0_sb_c.guest_extra_ret = wm_sb_v.guest_extra_ret + 3'd2;
          pair_imm_sel_v              = w0uop_sup_ok_v ? 4'd6 : 4'd0;
          iss_stack_delta_c           = wm_dl_v;
          iss_gc_push_c               = 1'b1;
          iss_gc_push2_c              = 1'b1;
        end else if ((p2_is_blk_c || p2_is_loop_c) && spec_gc_push_safe_c) begin
          iss_valid_c              = 1'b1;
          iss_p0_insn_c            = wm_insn_v;
          iss_p0_sb_c              = wm_sb_v;
          iss_p0_sb_c.guest_commit = 1'b1;
          iss_p0_sb_c.guest_commit2= 1'b1;
          pair_imm_sel_v           = w0uop_sup_ok_v ? 4'd6 : 4'd0;
          iss_stack_delta_c        = wm_dl_v;
          iss_gc_push_c            = 1'b1;
          iss_gc_is_loop_c         = p2_is_loop_c;
        end
      end
`endif

      // ---- v5.6 Single-Layer Lean 3-Guest-Op Extension (`3B-Set`, `3B-Tee`, `3A-CmpBr`, `3C-Push`) ----
      if (op2_v_c && !s_sup_v_c && p2_c0_v_c && !op0_trace_p2_c &&
          iss_valid_c && (iss_cnt_c == 2'd2) && (p1_sel_v == 4'd0) &&
          !iss_p0_sb_c.p0_is_younger_swap &&
          !iss_is_spec_br_c && !iss_is_redir_c && (iss_gc_drop_c == 8'd0) && !iss_gc_push_c &&
          !iss_p0_sb_c.g_br_chk && p3_c0_v_c && !p3_loc_vec_c) begin
        p3_push_raw_v    = (s2_lget_c && (iss_p0_sb_c.rd_bank == frame_bank_c) && (iss_p0_insn_c[11:7] == op2_c.ir[24:20])) ||
                           (s2_gget_c && (iss_p0_sb_c.rd_bank == BANK_WORK) && (iss_p0_insn_c[11:7] == (5'd1 + {2'd0, op2_c.aux32[2:0]})));
        rat_after_pair_v = $signed({1'b0, eff_rat_cnt_c}) + $signed({{2{iss_stack_delta_c[2]}}, iss_stack_delta_c});

        if (pair_prod_tos_v && s2_set_any_c) begin // 3B-Set (retarget rd/rd_bank!)
          iss_cnt_c                 = 2'd3;
          iss_p0_insn_c[11:7]       = p3_set_reg_v;
          iss_p0_sb_c.rd_bank       = p3_set_bank_v;
          iss_p0_sb_c.guest_commit3 = 1'b1;
          iss_stack_delta_c         = iss_stack_delta_c - 3'sd1;
          iss_next_pc_c             = p3_next_pc_c;
        end else if (w1a_ok_v && s2_ltee_c) begin // 3B-Tee ([push, alu, ltee] -> P0: local, P1: TOS!)
          iss_cnt_c                 = 2'd3;
          iss_p0_insn_c[11:7]       = op2_c.ir[24:20];
          iss_p0_sb_c.rd_bank       = frame_bank_c;
          p1_sel_v                  = 4'd9;
          iss_next_pc_c             = p3_next_pc_c;
`ifndef GOWIN_FPGA_FIT
        end else if (w1d_ok_v && spec_can_br_c && (p3_f3_c == 3'd5) && (p3_sub_c == 5'd6)) begin // 3A-CmpBr ([push, cmp, br_if] -> 1-uop EX branch!)
          iss_cnt_c                    = 2'd3;
          iss_p0_insn_c[11:7]          = 5'd0;
          iss_p0_sb_c.cmp_to_rd        = 1'b0;
          iss_p0_sb_c.guest_commit3    = 1'b1;
          iss_p0_sb_c.g_br_chk         = 1'b1;
          iss_p0_sb_c.g_br_kind        = GBR_CMP;
          iss_p0_sb_c.g_br_use_fe_tgt  = 1'b1;
          iss_p0_sb_c.g_br_pred_tkn    = f1_pred_tkn_v;
          iss_stack_delta_c            = -3'sd1;
          iss_is_spec_br_c             = 1'b1;
          iss_is_f1_br_if_c            = 1'b1;
          iss_spec_pred_tkn_c          = f1_pred_tkn_v;
          iss_f1_pop_c                 = 4'd1;
          iss_is_redir_c               = f1_pred_tkn_v;
          iss_next_pc_c                = f1_pred_tkn_v ? bpu_pred_i.target[31:0] : p3_next_pc_c;
`endif
        end else if (s2_push_any_c && !p3_push_raw_v && !iss_p0_sb_c.is_linmem && (rat_after_pair_v <= 5'sd7)) begin // 3C-Push
          iss_cnt_c                 = 2'd3;
          p1_sel_v                  = 4'd5;
          p1_slot_v                 = eff_tos_ptr_c + iss_stack_delta_c[2:0] + 3'd1;
          iss_stack_delta_c         = iss_stack_delta_c + 3'sd1;
          iss_next_pc_c             = p3_next_pc_c;
        end
      end

      end // !pred_blk_act_c

      // Shared single-point Pipe-1 encoder mux (replaces 8 chained Pipe-1 mux blocks!)
      unique case (p1_sel_v)
        4'd1: begin // seq_p1 (F2 / T2-UncondB)
          iss_p1_valid_c = seq_p1_v_w;
          iss_p1_insn_c  = seq_p1_insn_w;
          iss_p1_sb_c    = seq_p1_sb_w;
        end
        4'd2: begin // seq_p0 on Pipe-1 (W2-tee)
          iss_p1_valid_c           = 1'b1;
          iss_p1_insn_c            = seq_uop_insn_w;
          iss_p1_sb_c.r1_bank      = seq_uop_sb_w.r1_bank;
          iss_p1_sb_c.r2_bank      = seq_uop_sb_w.r2_bank;
          iss_p1_sb_c.rd_bank      = BANK_WORK;
          iss_p1_sb_c.imm_override = seq_uop_sb_w.imm_override;
          iss_p1_sb_c.imm_sext64   = seq_uop_sb_w.imm_val[63];
          iss_p1_sb_c.imm_val      = seq_uop_sb_w.imm_val[31:0];
          iss_p1_sb_c.zext32       = seq_uop_sb_w.zext32;
          iss_p1_sb_c.guest_commit = 1'b1;
        end
        4'd3: begin // T2 / Opt 3 T2-SWAP dual-issue Pipe-1
          iss_p1_valid_c = 1'b1;
          iss_p1_insn_c  = t2_p1_insn_v;
          iss_p1_sb_c    = t2_p1_sb_v;
        end
        4'd4, 4'd5, 4'd7: begin // Shared Stack Push on Pipe-1 (W3 / W4 / 3C-Push / Opt 3 Push-Swap!)
          iss_p1_valid_c           = 1'b1;
          iss_p1_insn_c            = rv_enc_i(12'd0,
                                              (p1_sel_v == 4'd7) ? s0_p1_r1_reg_v
                                            : (p1_sel_v == 4'd5) ? p3_p1_r1_reg_v : s1_p1_r1_reg_v,
                                              3'b000, {2'b10, p1_slot_v}, mosaic_pkg::OP_IMM);
          iss_p1_sb_c.r1_bank      = (p1_sel_v == 4'd7) ? s0_p1_r1_bank_v
                                   : (p1_sel_v == 4'd5) ? p3_p1_r1_bank_v : s1_p1_r1_bank_v;
          iss_p1_sb_c.rd_bank      = BANK_WORK;
          iss_p1_sb_c.imm_override = (p1_sel_v == 4'd7) ? s0_p1_imm_ov_v
                                   : (p1_sel_v == 4'd5) ? (s2_const_c || s2_msz_c) : s1_p1_imm_ov_v;
          iss_p1_sb_c.imm_sext64   = (p1_sel_v == 4'd7) ? s0_p1_imm_sext_v
                                   : (p1_sel_v == 4'd5) ? (s2_const_c && op2_c.sext64) : s1_p1_imm_sext_v;
          iss_p1_sb_c.imm_val      = (p1_sel_v == 4'd7) ? s0_p1_imm_val_v
                                   : (p1_sel_v == 4'd5) ? (s2_msz_c ? {16'd0, chim_linmem_lim_i[31:16]} : op2_c.aux32)
                                                        : s1_p1_imm_val_v;
          iss_p1_sb_c.zext32       = (p1_sel_v == 4'd7) ? s0_p1_zext32_v
                                   : (p1_sel_v == 4'd5) ? (s2_const_c && !op2_c.ir[25]) : s1_p1_zext32_v;
          iss_p1_sb_c.guest_commit = 1'b1;
        end
        4'd6: begin // Opt 2 T2-SUPER / Opt 3 OP_SUPER T2-SWAP Pipe-1
          iss_p1_valid_c = 1'b1;
          iss_p1_insn_c  = t2_sup_p1_insn_w;
          iss_p1_sb_c    = t2_sup_p1_sb_w;
        end
        4'd8: begin // Opt 3 W-PRE-MRK op1 OP_SUPER Pipe-1 (SUP_PAIR_* / LTEE!)
          iss_p1_valid_c = 1'b1;
          iss_p1_insn_c  = sup0_p1_insn_w;
          iss_p1_sb_c    = sup0_p1_sb_w;
        end
        4'd10: begin // Opt 3 LTEE-Swap (`op0 = local.tee x` on Pipe-1 + `op1 = OP_SUPER` on Pipe-0!)
          iss_p1_valid_c           = 1'b1;
          iss_p1_insn_c            = rv_enc_i(12'd0, eff_tos_r_c, 3'b000, op0_c.ir[24:20], mosaic_pkg::OP_IMM);
          iss_p1_sb_c.r1_bank      = BANK_WORK;
          iss_p1_sb_c.rd_bank      = frame_bank_c;
          iss_p1_sb_c.guest_commit = 1'b1;
        end
        4'd9: begin // v5.6 3B-Tee: mirror W1a (Push + Binary ALU) onto Pipe-1 -> eff_tos_r_c!
          iss_p1_valid_c           = 1'b1;
          iss_p1_insn_c            = alu_r_insn_v;
          iss_p1_sb_c.r1_bank      = BANK_WORK;
          iss_p1_sb_c.r2_bank      = s0_const_c ? BANK_WORK : s0_src_bank_c;
          iss_p1_sb_c.rd_bank      = BANK_WORK;
          iss_p1_sb_c.imm_override = s0_const_c;
          iss_p1_sb_c.imm_sext64   = op0_c.sext64;
          iss_p1_sb_c.imm_val      = op0_c.aux32;
          iss_p1_sb_c.zext32       = !p2_f7_c[6];
          iss_p1_sb_c.guest_commit = 1'b1;
        end
        default: ;
      endcase

      // Shared single-point 64b immediate mux (ONE 64-bit mux for ALL 2-op, 3-op & OP_SUPER patterns!)
      unique case (pair_imm_sel_v)
        4'd1:    iss_p0_sb_c.imm_val = op0_aux64_c;
        4'd2:    iss_p0_sb_c.imm_val = {32'd0, op1_c.aux32};
        4'd3:    iss_p0_sb_c.imm_val = {32'd0, w1f_caddr33_v[31:0]};
        4'd4:    iss_p0_sb_c.imm_val = {{32{s1_p1_imm_sext_v}}, s1_p1_imm_val_v};
        4'd5:    iss_p0_sb_c.imm_val = {op0_c.aux32, op1_c.aux32};
        4'd6:    iss_p0_sb_c.imm_val = sup0_p0_sb_w.imm_val;
        4'd7:    iss_p0_sb_c.imm_val = {32'd0, m1_imm32_v};
        4'd8:    iss_p0_sb_c.imm_val = {32'd0, p2_movt_imm16_v, g0_movw_imm16_v};
        4'd9:    iss_p0_sb_c.imm_val = {32'd0, t2_p1_sb_v.imm_val};
        default: iss_p0_sb_c.imm_val = seq_uop_sb_w.imm_val;
      endcase
    end
  end
`endif // !GOWIN_FPGA_FIT_NOPAIR

  // Dynamic Pair-Learn + Opt 2 Fill-Time Super-Op Promotion & DFE + Opt 5 Micro-Trace Learn at UOC Boundary (R01 == 0!)
`ifdef GOWIN_FPGA_FIT
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_fit_sup_w = &{1'b0, sbr_from_bt_q, iss_t2_it_c, iss_spec_pred_tkn_c,
                            fo_sup_fold_v_w, fo_dfe_fold_v_w, fo_in0_hold_pair_w,
                            fo_sup_ir_w, fo_sup_len_w, fo_sup_aux32_w, fo_sup_msz_w,
                            p0_t2s_wr_v_c, p0_t2s_bk_c, p0_t2s_rg_c, p0_t2s_dl_c,
                            op0_p1_sup_push_c, fe_push_swap_try_c, fe_ltee_swap_try_c, fe_sup_swap_try_c, emit_use_op1_c,
                            sup0_u1_w, sup0_r1b_w, sup0_r1_w, sup0_u2_w, sup0_r2b_w, sup0_r2_w,
                            uoc_rd_p2_valid_w, in0_sup_v_c, pred_blk_last_c,
                            pair_wr_en_c, sup_wr_en_c, sup_wr_clr_p2_c, sup_wr_b1_c, sup_reclaim_c,
                            cold_fold_ok_c, uoc_wr_way_w,
                            SUP_PAIR_RR, SUP_PAIR_RI};
  /* verilator lint_on UNUSEDSIGNAL */
  assign sup_wr_en_c    = 1'b0;
  assign sup_wr_clr_p2_c= 1'b0;
  assign sup_wr_b1_c    = 1'b0;
  assign sup_reclaim_c  = 1'b0;
  assign cold_fold_ok_c = 1'b0;
  assign pair_wr_en_c   = 1'b0;
`else
  // v5.6: MUST mirror `mcu_bsram_uoc` set index exactly (two-sided high-PC XOR fold rev(hi)^hi)
  function automatic logic [UOC_IDX_W_LP-1:0] uoc_set_idx(input logic [31:0] pc);
    logic [UOC_IDX_W_LP-1:0] f;
    for (int b = 0; b < UOC_IDX_W_LP; b = b + 1)
      f[UOC_IDX_W_LP-1-b] = pc[UOC_IDX_W_LP+1+b] ^ pc[2*UOC_IDX_W_LP-b];
    return {pc[UOC_IDX_W_LP] ^ pc[0], pc[UOC_IDX_W_LP-1:1]} ^ f;
  endfunction
  wire [UOC_IDX_W_LP-1:0] uoc_rd_idx_c = uoc_set_idx(uoc_rd_pc_c);
  wire        sup_rd_clash_c= uoc_rd_en_c && (uoc_rd_idx_c == prev_uoc_idx_q);
  wire        in0_loc_vec_c = in0_c0_v_c && (in0_f3_c == 3'd2) && (in0_sub_c < 5'd4) &&
                              chim_vloc_mask_i[uoc_rd_ir_w[24:20]];
  wire        in0_is_bl_c   = in0_c0_v_c && (in0_f3_c == 3'd6) && (
                                ((in0_sub_c == 5'd2) && (uoc_rd_ir_w[21:20] == 2'd2)) ||
                                ((in0_sub_c == 5'd6) && uoc_rd_aux64_w[31] && uoc_rd_aux64_w[30] && uoc_rd_aux64_w[28])
                              );
  wire        in0_slot0_learnable_c = (!pred_blk_act_c || pred_blk_last_c) && (
                                      (in0_sup_v_c && (uoc_rd_ir_w[9:7] != SUP_CMP_BR)) ||
                                      (in0_c0_v_c && !in0_loc_vec_c && !uoc_rd_is_v128_w && !in0_is_bl_c &&
                                       !((in0_f3_c == 3'd0) && (in0_sub_c == 5'd8)) &&
                                       ((in0_f3_c <= 3'd3) ||
                                        ((in0_f3_c == 3'd5) && ((in0_sub_c == 5'd0) || (in0_sub_c == 5'd1) || (in0_sub_c == 5'd4))) ||
                                        ((in0_f3_c == 3'd6) && ((in0_sub_c == 5'd0) || (in0_sub_c == 5'd1) ||
                                                                ((in0_sub_c == 5'd4) && !uoc_rd_ir_w[20]) ||
                                                                (in0_sub_c == 5'd5) ||
                                                                ((in0_sub_c == 5'd6) && !uoc_rd_aux64_w[31]) ||
                                                                (in0_sub_c == 5'd7) || (in0_sub_c == 5'd8) || (in0_sub_c == 5'd9)))))
                                      );
  wire        in0_slot1_useful_c    = !pred_blk_act_c && (
                                      in0_sup_v_c ||
                                      (in0_c0_v_c && !in0_loc_vec_c && !uoc_rd_is_v128_w && (
                                         ((in0_f3_c == 3'd0) && (in0_sub_c != 5'd8)) ||
                                         (in0_f3_c == 3'd1) ||
                                         ((in0_f3_c == 3'd2) && (in0_sub_c[2:0] != 3'd3) && (in0_sub_c[2:0] != 3'd7)) ||
                                         (in0_f3_c == 3'd3) ||
                                         ((in0_f3_c == 3'd5) && ((in0_sub_c == 5'd0) || (in0_sub_c == 5'd1) ||
                                                                 (in0_sub_c == 5'd2) || (in0_sub_c == 5'd4) || (in0_sub_c == 5'd6) ||
                                                                 (((in0_sub_c == 5'd3) || (in0_sub_c == 5'd5)) && uoc_rd_aux64_w[31]))) ||
                                         ((in0_f3_c == 3'd6) && ((in0_sub_c == 5'd0) || (in0_sub_c == 5'd1) ||
                                                                 ((in0_sub_c == 5'd2) && (uoc_rd_ir_w[21:20] <= 2'd1)) ||
                                                                 ((in0_sub_c == 5'd4) && !uoc_rd_ir_w[20]) ||
                                                                 (in0_sub_c == 5'd5) ||
                                                                 ((in0_sub_c == 5'd6) && !(uoc_rd_aux64_w[31] && uoc_rd_aux64_w[30])) ||
                                                                 (in0_sub_c == 5'd7) || (in0_sub_c == 5'd11)))
                                       ))
                                      );
  wire        in0_is_tos_sup_c      = is_tos_sup_fn(uoc_rd_ir_w[9:0], uoc_rd_ir_w[14], uoc_rd_ir_w[19], uoc_rd_ir_w[24], uoc_rd_ir_w[29], uoc_rd_aux64_w[9]);
  wire        in0_trace_p1_ok_c     = !pred_blk_act_c && (
                                      (in0_sup_v_c && !in0_is_tos_sup_c && (
                                         ((uoc_rd_ir_w[9:7] == SUP_ALU_RR) && (uoc_rd_aux64_w[1:0] == 2'd0) && (uoc_rd_aux64_w[3:2] != 2'd3) && (uoc_rd_aux64_w[8:6] <= 3'd4)) ||
                                         ((uoc_rd_ir_w[9:7] == SUP_ALU_RI) && ((uoc_rd_ir_w[21:20] == 2'd0) || (uoc_rd_ir_w[21:20] == 2'd3)) &&
                                          (uoc_rd_ir_w[23:22] != 2'd3))
                                      )) ||
                                      (in0_c0_v_c && !in0_loc_vec_c && !uoc_rd_is_v128_w && (
                                         (in0_f3_c == 3'd1) ||
                                         ((in0_f3_c == 3'd2) && ((in0_sub_c[2:0] == 3'd0) || (in0_sub_c[2:0] == 3'd4) || (in0_sub_c[2:0] == 3'd6))) ||
                                         ((in0_f3_c == 3'd6) && ((in0_sub_c == 5'd0) || ((in0_sub_c == 5'd4) && !uoc_rd_ir_w[20]) ||
                                                                 (in0_sub_c == 5'd5) || ((in0_sub_c == 5'd6) && !uoc_rd_aux64_w[31])))
                                      ))
                                    );
  wire        in0_trace_p0_ok_c     = !pred_blk_act_c && (
                                      (in0_sup_v_c && !in0_is_tos_sup_c &&
                                       (uoc_rd_ir_w[9:7] != SUP_CMP_BR) && (uoc_rd_ir_w[9:7] != SUP_MRK_RUN)) ||
                                      (in0_c0_v_c && (in0_f3_c == 3'd6) && ((in0_sub_c == 5'd1) || (in0_sub_c == 5'd7)))
                                    );
  wire        learn_seq_ok_c = BSRAM_UOC_EN && guest_active_i && !fe_pipe_abort_i && !uoc_flush_c && !g_ex_redir_i &&
                               !uoc_scrub_busy_w && !pred_blk_act_c && (fe_st_q == FE_STREAM) && (step_q == 4'd0) &&
                               fe_stream_irq_ok_c && nano_active_valid_o && op0_v_c && in_hit_c &&
                               prev_uoc_v_q && (uoc_pend_pc_q == prev_uoc_next_pc_q);
  wire        cold_is_bl_c   = c0_valid_c && (c0_f3_c == 3'd6) && (
                                 ((c0_sub_c == 5'd2) && (cur_ir_q[21:20] == 2'd2)) ||
                                 ((c0_sub_c == 5'd6) && uoc_wr_aux32_c[31] && uoc_wr_aux32_c[30] && uoc_wr_aux32_c[28])
                               );
  wire        cold_slot0_learnable_c = !pred_blk_act_c && c0_valid_c && !c0_local_is_vec_c &&
                                       !cur_nano_is_v128_q && !cold_is_bl_c &&
                                       !((c0_f3_c == 3'd0) && (c0_sub_c == 5'd8)) &&
                                       ((c0_f3_c <= 3'd3) ||
                                        ((c0_f3_c == 3'd5) && ((c0_sub_c == 5'd1) || (c0_sub_c == 5'd4))) ||
                                        ((c0_f3_c == 3'd6) && ((c0_sub_c == 5'd0) || (c0_sub_c == 5'd1) ||
                                                               ((c0_sub_c == 5'd4) && !cur_ir_q[20]) ||
                                                               (c0_sub_c == 5'd5) ||
                                                               ((c0_sub_c == 5'd6) && !uoc_wr_aux32_c[31]) ||
                                                               (c0_sub_c == 5'd7) || (c0_sub_c == 5'd8) || (c0_sub_c == 5'd9))));
  wire        cold_disp_go_c = BSRAM_UOC_EN && guest_active_i && !fe_pipe_abort_i && !uoc_flush_c &&
                               !uoc_scrub_busy_w && (fe_st_q == FE_DISPATCH) && !disp_hi_fault_c && disp_cold_stream_c;
  assign      cold_fold_ok_c = OPT2_FILLOPT_EN && cold_disp_go_c && !pred_blk_act_c &&
                               prev_uoc_v_q && !prev_uoc_is_trace_q && (cur_pc_q == prev_uoc_next_pc_q) &&
                               fo_sup_fold_v_w;
  wire        prev_msz3_need_c = !prev_uoc_msz_q[3] && (
                                   (prev_uoc_ir_q[6:0] == OP_SUPER) ||
                                   ((prev_uoc_ir_q[6:0] == OP_CUSTOM0) && (prev_uoc_ir_q[14:12] != 3'd0) &&
                                    (prev_uoc_ir_q[14:12] != 3'd4) && (prev_uoc_ir_q[14:12] != 3'd6))
                                 );
  wire        warm_sup_wr_c  = OPT2_FILLOPT_EN && learn_seq_ok_c && !prev_uoc_is_trace_q && !sup_rd_clash_c &&
                               (fo_sup_fold_v_w || fo_dfe_fold_v_w || prev_msz3_need_c);
  assign sup_wr_en_c    = warm_sup_wr_c || cold_fold_ok_c;
  assign sup_wr_clr_p2_c= fo_sup_fold_v_w;
  assign sup_wr_b1_c    = fo_sup_fold_v_w || prev_msz3_need_c;
  assign sup_reclaim_c  = warm_sup_wr_c && sup_wr_clr_p2_c && !uoc_rd_p2_valid_w && !st0_redir_c && !st0_leave_c;
  assign pair_wr_en_c   = learn_seq_ok_c && (
                            prev_uoc_is_trace_q
                            ? (OPT5_TRACE_UOC_EN && (prev_uoc_trace_cbr_q ? in0_trace_p1_ok_c : (in0_trace_p0_ok_c || in0_trace_p1_ok_c)))
                            : (in0_slot1_useful_c &&
                               !(OPT2_FILLOPT_EN && fo_sup_fold_v_w) &&
                               !(OPT2_FILLOPT_EN && !uoc_rd_p2_valid_w && fo_in0_hold_pair_w))
                          );
`endif

  // Standalone Speculative Guest Conditional Branches, SUP_CMP_BR & Hardware Guest RAS Returns (0 Bubbles!)
  wire        s_is_spec_br_if_c    = s_is_br_if_c && spec_can_br_c &&
                                     (spec_active_c || tos_wait_c || (live_tos32_c != 32'd0));
  wire        s_is_spec_if_c       = s_is_if_c && spec_can_br_c && spec_gc_push_safe_c && (spec_active_c || tos_wait_c);
  wire        s_is_spec_bcc_c      = s_is_greg_bcc_c && spec_can_br_c && (spec_active_c || nzcv_wait_c);
  wire        s_is_spec_cbz_c      = s_is_greg_cbz_c && spec_can_br_c;
  wire        s_is_spec_br_c       = s_is_spec_br_if_c || s_is_spec_if_c || s_is_spec_bcc_c || s_is_spec_cbz_c ||
                                     s_is_ras_bx_c || s_sup_cmp_br_c;
  wire        s_spec_br_pop1_c     = s_is_spec_br_if_c || s_is_spec_if_c || (s_sup_cmp_br_c && sup0_need_pop_w);
  wire        s_spec_br_pred_tkn_c = s_is_ras_bx_c   ? 1'b1
                                   : s_is_spec_bcc_c ? (bpu_pred_i.btb_hit ? bpu_pred_i.taken : greg_br_disp_c[31])
                                                     : (bpu_pred_i.btb_hit ? bpu_pred_i.taken : 1'b0);
  wire [31:0] s_spec_br_next_pc_c  = s_is_ras_bx_c         ? bpu_g_ras_top_i
                                   : !s_spec_br_pred_tkn_c ? s_next_pc_c
                                   : (s_is_spec_bcc_c || s_is_spec_cbz_c) ? greg_br_tgt_c
                                   : s_is_spec_if_c        ? s_if_taken_tgt_c
                                   : (s_sup_cmp_br_c && sup0_cmp_is_if_w) ? sup0_if_tgt_w
                                                           : bpu_pred_i.target[31:0];
  // Opt 5: Speculative Conditional Trace-UOC Inline Guarded Pipe-1 Qualification
`ifdef GOWIN_FPGA_FIT
  wire        s_trace_cbr_base_c   = 1'b0;
`else
  wire        s_trace_cbr_base_c   = OPT5_TRACE_UOC_EN && op0_trace_p2_c && op1_v_c && s_spec_br_pred_tkn_c;
`endif
  wire        s_trace_cbr_t2_c     = s_trace_cbr_base_c && (s_is_spec_bcc_c || s_is_spec_cbz_c) && trace_t2_p1_ok_c;
  wire        s_trace_cbr_sup_c    = s_trace_cbr_base_c && s_sup_cmp_br_c && !sup0_need_pop_w && OPT2_FILLOPT_EN && t2_sup_ok_w;
  wire        s_trace_cbr_p1_c     = s_trace_cbr_t2_c || s_trace_cbr_sup_c;
  wire        s_trace_cbr_push1_c  = s_trace_cbr_sup_c && (t2_sup_delta_w == 3'sd1);

  // Cold UOC-miss -> immediate FE_STREAM direct enqueue (0 FE_PIPE_DRAIN, 0 FE_FETCH bounce!)
  wire disp_cold_stream_c = !cur_from_uoc_q && !shared_code_oob_c && !disp_hi_fault_c && uoc_wr_can_c && BSRAM_UOC_EN &&
                            nano_active_valid_o && !uoc_scrub_busy_w && !uoc_flush_c &&
                            c0_valid_c && !c0_local_is_vec_c &&
                            !((c0_f3_c == 3'd0) && (c0_sub_c == 5'd8)) &&
                            !((c0_f3_c == 3'd1) && !cur_ir_q[26] && leb64_cont_c) &&
                            (c0_f3_c != 3'd4) && (c0_f3_c != 3'd7) &&
                            !((c0_f3_c == 3'd5) && ((c0_sub_c == 5'd0) || (c0_sub_c == 5'd2))) &&
                            !seq_cap_grow_w;

  // Streamed Block-Transfer (`FE_STREAM_PP`, 16-bit full register mask!) Priority-Encoded Next Register & Completion
  wire [3:0]  spp_bit_c       = first_set_bit16(pp_rem_mask_q);
  wire        spp_has_more_c  = (pp_rem_mask_q != 16'd0);
  wire [15:0] spp_after_mask_c= pp_rem_mask_q & ~(16'd1 << spp_bit_c);
  wire        spp_is_pc_pop_c = !pp_is_push_q && (spp_bit_c == 4'd15);
  // [A0-P1-05]: Never pre-commit sp/base before upfront I08 span check; fuse DB sp writeback onto final Pipe-1!
  wire        spp_ia_fast_c   = !pp_is_db_q && !pp_mask_q[pp_base_reg_q[3:0]];
`ifdef GOWIN_FPGA_FIT
  wire        spp_ia_p1_wb_c  = 1'b0;
  wire        spp_db_p1_wb_c  = 1'b0;
  wire        spp_need_wb_c   = pp_wb_en_q;
  wire        spp_pc_use_ras_c= 1'b0;
  wire        spp_ras_fin_c   = 1'b0;
`else
  wire        spp_ia_p1_wb_c  = spp_ia_fast_c && pp_wb_en_q && spp_has_more_c &&
                                (spp_after_mask_c == 16'd0) && !spp_is_pc_pop_c;
  wire        spp_db_p1_wb_c  = pp_is_db_q && pp_wb_en_q && spp_has_more_c &&
                                (spp_after_mask_c == 16'd0) && !spp_is_pc_pop_c;
  wire        spp_need_wb_c   = pp_wb_en_q && !spp_ia_p1_wb_c && !spp_db_p1_wb_c;
  wire        spp_pc_use_ras_c= spp_is_pc_pop_c && bpu_g_ras_valid_i && spec_can_br_c;
  wire        spp_ras_fin_c   = pp_did_init_q && pp_did_chk_q && !spp_has_more_c && spp_need_wb_c && pp_ras_pc_q;
`endif
  wire        spp_done_now_c  = (pp_cnt_q == 5'd0) ||
                                (pp_did_init_q && pp_did_chk_q && spp_has_more_c && (spp_after_mask_c == 16'd0) && !spp_need_wb_c && !spp_is_pc_pop_c) ||
                                (pp_did_init_q && pp_did_chk_q && !spp_has_more_c && spp_need_wb_c && !pp_did_pc_q);

  // 2-Wide Call Setup (`FE_STREAM_CALL_SETUP`) Shared Classification (Opt 4A: Fast Call Frames + 16-Local Lazy Zeroing!)
  wire        cs_use_lazy_z_c = OPT4_FRAME_EN && (call_sp_q < 4'd4) && (ftbl_rd_q[34:29] <= 6'd16);
  wire [15:0] cs_init_locz_c  = (ftbl_rd_q[28] ? 16'd0 : (16'hFFFF << ftbl_rd_q[27:24])) &
                                ((ftbl_rd_q[34:29] >= 6'd16) ? 16'hFFFF : ~(16'hFFFF << ftbl_rd_q[32:29]));
`ifdef GOWIN_FPGA_FIT
  wire        cs_p1_z2_ok_c   = 1'b0;
  wire        cs_p0_2param_c  = 1'b0;
  wire        cs_p0_1p1z_c    = 1'b0;
`else
  wire        cs_p1_bk_ok_c   = OPT4_FRAME_EN ? (call_sp_q < 4'd3) : (call_sp_q < 4'd2);
  wire        cs_p1_2p_ok_c   = OPT4_FRAME_EN ? (cs_p1_bk_ok_c && (cs_idx_q <= 6'd17)) : (cs_p1_bk_ok_c && (cs_idx_q <= 6'd9));
  wire        cs_p1_1p1z_ok_c = OPT4_FRAME_EN ? (cs_p1_bk_ok_c && !cs_n_params_q[4])   : (cs_p1_bk_ok_c && (cs_n_params_q[4:3] == 2'd0));
  wire        cs_p1_z2_ok_c   = OPT4_FRAME_EN ? (cs_p1_bk_ok_c && ((cs_idx_q + 6'd1) < cs_n_locals_q) && (cs_idx_q < 6'd15))
                                              : (cs_p1_bk_ok_c && ((cs_idx_q + 6'd1) < cs_n_locals_q) && (cs_idx_q < 6'd7));
  wire        cs_p0_2param_c  = (cs_phase_q == 2'd0) && (cs_idx_q >= 6'd2) && (rat_cnt_q >= 4'd2) && cs_p1_2p_ok_c;
  wire        cs_p0_1p1z_c    = (cs_phase_q == 2'd0) && (cs_idx_q == 6'd1) &&
                                ((rat_cnt_q != 4'd0) || (osp_mem_q == 9'd0)) &&
                                ({1'b0, cs_n_params_q} < cs_n_locals_q) && cs_p1_1p1z_ok_c;
`endif
  wire        cs_p0_1param_c  = (cs_phase_q == 2'd0) && (cs_idx_q != 6'd0) &&
                                ((rat_cnt_q != 4'd0) || (osp_mem_q == 9'd0)) &&
                                !cs_p0_2param_c && !cs_p0_1p1z_c;
  wire        cs_p1_zero_c    = (cs_phase_q == 2'd1) && (cs_idx_q < cs_n_locals_q);
  wire        cs_done_now_c   = (fe_pipe_ready_i && (
                                  (cs_p0_2param_c && (cs_idx_q == 6'd2) && ({1'b0, cs_n_params_q} >= cs_n_locals_q)) ||
                                  (cs_p0_1p1z_c   && (({1'b0, cs_n_params_q} + 6'd1) >= cs_n_locals_q)) ||
                                  (cs_p0_1param_c && (cs_idx_q == 6'd1) && ({1'b0, cs_n_params_q} >= cs_n_locals_q)) ||
                                  (cs_p1_zero_c   && ((cs_idx_q + (cs_p1_z2_ok_c ? 6'd2 : 6'd1)) >= cs_n_locals_q))
                                )) || ((cs_phase_q == 2'd1) && (cs_idx_q >= cs_n_locals_q));

  // Streamed Unwind (`FE_STREAM_UNW`) Alignment Signals
  wire [3:0]  sunw_keep4_c    = unw_tgt_osp_q[3:0] - osp_mem_q[3:0];
  wire [2:0]  sunw_base_p_c   = tos_ptr_q - rat_cnt_q[2:0] + 3'd1;
  wire [2:0]  sunw_dst_p_c    = sunw_base_p_c + sunw_keep4_c[2:0];
  wire        sunw_need_fill_c= (rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0);
  wire        sunw_need_uop_c = !sunw_need_fill_c && (unw_tgt_osp_q > osp_mem_q) && (sunw_dst_p_c != tos_ptr_q);

  // [A0-P0-02]: Lean Single Shared 33-Bit + Hi32 Comparator (eff_code_base_c / eff_code_lim32_c / eff_cf_lim32_c declared above)
  wire [3:0]  g_pc_span4_c      = chim_op_byte_sel_i ? 4'd2 : 4'd1;

  // Streamed Pipe Capture Target PC Calculation (Pure-FF `pipe_cap_data_i`!)
  wire [30:0] cap_pc31_c        = pipe_cap_data_i[31:1];
  wire        cap_is_sent_c     = (cap_pc31_c == chim_ret_sentinel_i[31:1]);
  wire        cap_is_rel_c      = (g_pc_hi_q == 32'd0) &&
                                  ((eff_code_base_c[63:32] != 32'd0) || ({cap_pc31_c, 1'b0} < eff_code_base_c[31:0]));
  wire [31:0] cap_next_pc_c     = cap_is_rel_c
                                ? (eff_code_base_c[31:0] + {cap_pc31_c, 1'b0})
                                : {cap_pc31_c, 1'b0};

  wire [3:0]  v128_vk_c         = vsub_rd_q[15:12];
  wire [3:0]  v128_len_c        = 4'd1 + vsub_sublen_q +
                                  (((v128_vk_c == 4'd1) || (v128_vk_c == 4'd2)) ? (4'd1 + leb_shared_c[67:64])
                                   : ((v128_vk_c == 4'd8) || (v128_vk_c == 4'd9)) ? 4'd1 : 4'd0);
  wire        eff_code_hi_eq0_c = (g_pc_hi_q == eff_code_base_c[63:32]);
  wire        eff_code_hi_eq1_c = (g_pc_hi_q == (eff_code_base_c[63:32] + 32'd1)) && !(&eff_code_base_c[63:32]);
  wire        bnd_is_cf_c       = (fe_st_q == FE_CF_RD) || (fe_st_q == FE_STREAM_BRTBL);

  always_comb begin : comb_code_bounds_chk
    logic [31:0] bnd_base_lo_v, bnd_lim32_v, off32_v;
    logic [3:0]  bnd_span4_v;
    logic        bnd_use_rel_v, borrow_v, hi_bad_v, wrap64_base_v, wrap64_v, wrap64_v128_v, rem_small_v, oob_base_v;
    logic [32:0] sub33_v, rem33_v;

    bnd_lo32_c    = g_pc_q;
    bnd_span4_v   = g_pc_span4_c;
    bnd_base_lo_v = bnd_is_cf_c ? chim_cf_base_i[31:0] : eff_code_base_c[31:0];
    bnd_lim32_v   = bnd_is_cf_c ? eff_cf_lim32_c       : eff_code_lim32_c;
    bnd_use_rel_v = 1'b0;

    case (fe_st_q)
      FE_DISPATCH: begin
        bnd_lo32_c  = cur_pc_q;
        bnd_span4_v = (cur_glen_q == 4'd0) ? g_pc_span4_c : cur_glen_q;
      end
      FE_V128_SEQ: begin
        bnd_lo32_c  = cur_pc_q;
      end
      FE_LEB64: begin
        bnd_lo32_c  = g_wb_adr_q;
        bnd_span4_v = 4'd1;
      end
      FE_CF_RD: begin
        bnd_lo32_c  = g_wb_adr_q;
        bnd_span4_v = 4'd8;
      end
      FE_STREAM_BRTBL: begin
        bnd_lo32_c  = g_wb_adr_q;
        bnd_span4_v = gcall_phase_q ? 4'd1 : 4'd8;
      end
      FE_STREAM_CAP: begin
        bnd_lo32_c    = {cap_pc31_c, 1'b0};
        bnd_span4_v   = 4'd2;
        bnd_use_rel_v = cap_is_rel_c;
      end
      default: ;
    endcase

    sub33_v           = {1'b0, bnd_lo32_c} - {1'b0, bnd_base_lo_v};
    borrow_v          = !bnd_use_rel_v && sub33_v[32];
    off32_v           = bnd_use_rel_v ? bnd_lo32_c : sub33_v[31:0];
    hi_bad_v          = !bnd_use_rel_v &&
                        (bnd_is_cf_c ? borrow_v : !(borrow_v ? eff_code_hi_eq1_c : eff_code_hi_eq0_c));
    wrap64_base_v     = !bnd_use_rel_v && (bnd_is_cf_c ? (&chim_cf_base_i[63:32]) : (&g_pc_hi_q)) &&
                        (&bnd_lo32_c[31:4]);
    wrap64_v          = wrap64_base_v && ({1'b0, bnd_lo32_c[3:0]} + {1'b0, bnd_span4_v} > 5'd16);
    wrap64_v128_v     = wrap64_base_v && ({1'b0, bnd_lo32_c[3:0]} + {1'b0, v128_len_c}  > 5'd16);
    rem33_v           = {1'b0, bnd_lim32_v} - {1'b0, off32_v};
    rem_small_v       = !(|rem33_v[31:4]);
    oob_base_v        = (bnd_lim32_v == 32'd0) || hi_bad_v || rem33_v[32];
    shared_code_oob_c = oob_base_v || wrap64_v || (rem_small_v && (rem33_v[3:0] < bnd_span4_v));
    v128_code_oob_c   = oob_base_v || wrap64_v128_v || (rem_small_v && (rem33_v[3:0] < v128_len_c));
    g_ibuf_hi_oob_c   = shared_code_oob_c || ((&g_pc_hi_q) && (&g_pc_q[31:3])) ||
                        (rem_small_v && (rem33_v[3:0] <= (4'd8 - {1'b0, g_pc_q[2:0]})));
  end

  wire        cap_is_oob_c    = !cap_is_sent_c && shared_code_oob_c;
  wire        g_wb_oob_c      = g_wb_wrap_q || shared_code_oob_c;
  wire        fe_oob_wb_st_c  = (fe_st_q == FE_CF_RD) || (fe_st_q == FE_LEB64) ||
                                ((fe_st_q == FE_STREAM_BRTBL) && !bt_chk_q);
  wire        fe_oob_cd_st_c  = ((fe_st_q == FE_FETCH) && !irq_take_i && !wdt_exp_i) ||
                                (fe_st_q == FE_UOC_CHK) || (fe_st_q == FE_DISPATCH);
  wire        fe_oob_v128_st_c= (fe_st_q == FE_V128_SEQ) && (v128_phase_q == 2'd0);
  wire        fe_oob_cap_st_c = (fe_st_q == FE_STREAM_CAP) && !ras_pop_cap_pend_q &&
                                pipe_cap_v_i && (pipe_cap_kind_i == FE_CAP_PC) && (cap_mode_q == FE_CAP_PC);
  wire        fe_oob_hit_c    = (fe_oob_wb_st_c && !g_wb_sent_q && g_wb_oob_c) ||
                                (fe_oob_cd_st_c && shared_code_oob_c) ||
                                (fe_oob_v128_st_c && v128_code_oob_c) ||
                                (fe_oob_cap_st_c && cap_is_oob_c);
  wire        fe_oob_ready_c  = np_pipe_empty_i || fe_oob_cap_st_c ||
                                (fe_st_q == FE_FETCH) || (fe_st_q == FE_V128_SEQ);
  wire [63:0] fe_oob_epc_c    = {g_pc_hi_q, ((fe_st_q == FE_FETCH) || (fe_st_q == FE_UOC_CHK)) ? g_pc_q : cur_pc_q};
  wire [63:0] fe_oob_tval_c   = {bnd_is_cf_c ? chim_cf_base_i[63:32] :
                                 ((fe_st_q == FE_STREAM_CAP) ? 32'd0 : g_pc_hi_q),
                                 bnd_lo32_c};

  // Pipelined 2-Wide / 3-Guest-Op FE -> CORE_NPIPE ID Emission Mux (strictly gated by R16 `nano_active_valid_o`!)
  wire fe_stream_irq_ok_c     = spec_active_c || pred_blk_act_c || (!irq_take_i && !wdt_exp_i);
  wire fe_stream_step0_base_c = (fe_st_q == FE_STREAM) && (step_q == 4'd0) &&
                                nano_active_valid_o && op0_v_c && !g_ex_redir_i &&
                                fe_stream_irq_ok_c;
  wire fe_stream_pair_emit_c  = fe_stream_step0_base_c && !pred_blk_wait_c && !pred_blk_skip_c && iss_valid_c;
  wire fe_stream_spec_br_c    = fe_stream_step0_base_c && !pred_blk_wait_c && !pred_blk_skip_c &&
                                !iss_valid_c && spec_can_br_c && s_is_spec_br_c;
  wire fe_stream_spill_emit_c = fe_stream_step0_base_c && !pred_blk_wait_c && !pred_blk_skip_c &&
                                !iss_valid_c && !fe_stream_spec_br_c &&
                                !spec_active_c && s_need_rat_spill_c && lm_osp_push_safe_c;
  wire s_spec_single_ok_c     = (s_uop_stream_ok_c && seq_is_last_w && !seq_cap_pc_w && !seq_cap_sh_w &&
                                 !s_is_greg_bl_c && !(s_seq_needs_cin_c && nzcv_wait_c)) || s_sup_uop_ok_c;
  wire fe_stream_step0_emit_c = fe_stream_step0_base_c && !pred_blk_wait_c && !pred_blk_skip_c &&
                                !iss_valid_c && !fe_stream_spec_br_c &&
                                (spec_active_c
                                 ? s_spec_single_ok_c
                                 : ((s_uop_stream_ok_c && !(s_seq_needs_cin_c && nzcv_wait_c)) || s_sup_uop_ok_c));
  wire fe_stream_stepn_emit_c = (fe_st_q == FE_STREAM) && (step_q != 4'd0) && !g_ex_redir_i &&
                                nano_active_valid_o && seq_uop_v_w;

  // Unified Step-0 Sliding FIFO Consumption / Redirect Controller (shared by comb_uoc_rd, BPU, ff_chimera_fe!)
  logic [2:0]  st0_consume_c;
  logic        st0_redir_c;
  logic [31:0] st0_redir_pc_c;
  logic        st0_leave_c;
  wire         s_br_cached_ok_c = s_br_cached_c && (eff_gcsp_c >= (frame_gcsp_base_q + s_br_cached_gdrop_c));
  wire         op0_is_trace_ubr_c = s_is_greg_b_c || s_br_cached_ok_c;
  wire         op0_is_trace_cbr_c = s_is_greg_bcc_c || s_is_greg_cbz_c || s_sup_cmp_br_c;
  wire         op0_is_trace_br_c  = op0_is_trace_ubr_c || op0_is_trace_cbr_c;
  // Opt 3: Safe Speculative 0-uop Marker Execution (exact checkpoint-safe gcstk + ret0 commit on branch resolve!)
  wire         spec_pop_ok_c      = guest_active_i && !fe_pipe_abort_i && g_ex_br_ok_i && !g_ex_redir_i && spec_active_c;
`ifdef GOWIN_FPGA_FIT_NOPAIR
  wire [2:0]   s_spec_0uop_add_c  = 3'd1;
  wire         spec_0uop_fire_c   = 1'b0;
`else
  wire         s_spec_0uop_elig_c = (s_is_drop_c && (eff_rat_cnt_c != 4'd0)) ||
                                    ((s_is_block_c || s_is_loop_c) && spec_gc_push_safe_c) ||
                                    (s_sup_blk_fast_c && spec_gc_push_safe_c) ||
                                    s_is_end_fast_c || s_sup_end_full_c || s_br_cached_ok_c ||
                                    s_is_greg_b_c || s_is_greg_it_c;
  wire [2:0]   s_spec_0uop_add_c  = s_sup_blk_fast_c ? 3'd2
                                  : s_sup_end_full_c ? op0_sup_mrk_cnt_c : 3'd1;
  wire         spec_0uop_fire_c   = OPT3_RESCHED_EN && fe_stream_step0_base_c && !pred_blk_act_c &&
                                    !fe_stream_pair_emit_c && !fe_stream_spec_br_c && !fe_stream_step0_emit_c &&
                                    spec_active_c && !spec_gcsp_pend_c && !spec_pop_ok_c &&
                                    s_spec_0uop_elig_c &&
                                    (({1'b0, spec_last_ret0_c} + {1'b0, s_spec_0uop_add_c}) <= 4'd7);
`endif
`ifdef GOWIN_FPGA_FIT
  wire fe_stream_cbz_cap_c    = fe_stream_step0_base_c && !pred_blk_wait_c && !pred_blk_skip_c &&
                                !iss_valid_c && !fe_stream_spec_br_c && !fe_stream_step0_emit_c &&
                                !spec_0uop_fire_c && !spec_active_c && s_is_greg_cbz_c;
`endif

  always_comb begin : comb_stream_ctrl
    st0_consume_c       = 3'd0;
    st0_redir_c         = 1'b0;
    st0_redir_pc_c      = s_next_pc_c;
    st0_leave_c         = 1'b0;

    if (fe_stream_step0_base_c) begin
      if (pred_blk_wait_c) begin
        // Wait for live flags before evaluating predicated block condition
      end else if (pred_blk_skip_c) begin
        st0_consume_c = 3'd1;
        if (op0_trace_p2_c) begin
          st0_redir_c    = 1'b1;
          st0_redir_pc_c = s_next_pc_c;
        end
      end else if (fe_stream_pair_emit_c) begin
        if (fe_pipe_ready_i) begin
          st0_consume_c  = {1'b0, iss_cnt_c};
          st0_redir_c    = iss_is_redir_c;
          st0_redir_pc_c = iss_next_pc_c;
        end
      end else if (fe_stream_spec_br_c) begin
        if (fe_pipe_ready_i) begin
          st0_consume_c  = 3'd1;
          st0_redir_c    = s_spec_br_pred_tkn_c || op0_trace_p2_c;
          st0_redir_pc_c = s_trace_cbr_p1_c ? (s_spec_br_next_pc_c + {28'd0, op1_c.len}) : s_spec_br_next_pc_c;
        end
      end else if (fe_stream_step0_emit_c) begin
        if (fe_pipe_ready_i) begin
          if (!s_sup_uop_ok_c && (seq_cap_pc_w || seq_cap_sh_w || !seq_is_last_w)) begin
            st0_leave_c   = 1'b1;
            st0_consume_c = 3'd1;
          end else begin
            st0_consume_c  = 3'd1;
            st0_redir_c    = !s_sup_uop_ok_c && s_is_greg_bl_c;
            st0_redir_pc_c = greg_br_tgt_c;
          end
        end
      end else if (spec_0uop_fire_c) begin
        st0_consume_c = 3'd1;
        if (s_br_cached_ok_c || s_is_greg_b_c) begin
          st0_redir_c    = 1'b1;
          st0_redir_pc_c = s_is_greg_b_c ? greg_br_tgt_c : s_br_cached_tgt_c;
        end
      end else if (spec_active_c) begin
        // Wait for speculative branch to resolve before non-speculative op
      end else if (s_sup_v_c && !emit_use_op1_c && sup0_is_cmp_br_w && !s_sup_fill_c) begin
        // Wait for speculative checkpoint slot to free up for SUP_CMP_BR
      end else if (s_is_greg_cbz_c) begin
`ifdef GOWIN_FPGA_FIT
        if (fe_pipe_ready_i) st0_leave_c = 1'b1;
`else
        // Wait for speculative checkpoint slot to free up for compare-zero branch
`endif
      end else if (s_cin_wait_c) begin
        // Hold carry-consumer (ADC/SBC/RRX) in FE_STREAM until in-flight NZCV retires!
      end else if (!spec_active_c && s_need_rat_spill_c) begin
        if (fe_pipe_ready_i && lm_osp_push_safe_c) st0_leave_c = 1'b1;
      end else if (!spec_active_c && s_need_rat_fill_c) begin
        st0_leave_c = 1'b1;
      end else if (s_is_0uop_fast_c) begin
        if (s_is_drop_c || s_is_end_fast_c || s_sup_end_full_c) begin
          st0_consume_c = 3'd1;
        end else if (s_is_block_c || s_is_loop_c || s_sup_blk_fast_c) begin
          if (lm_gc_push_safe_c) st0_consume_c = 3'd1;
        end else if (s_sup_mrk_end_c) begin
          // Partial multi-end run hitting function return boundary: peel available block ends & redirect!
          st0_consume_c  = 3'd1;
          st0_redir_c    = 1'b1;
          st0_redir_pc_c = op0_pc_c + {24'd0, s_gc_avail_c};
        end else if (s_sup_mrk_blk_c) begin
          // Rare lazy-table-full fallback -> single-block FE_CF_RD
          if (lm_gc_push_safe_c) st0_leave_c = 1'b1;
        end else if (s_br_cached_ok_c) begin
          st0_consume_c  = 3'd1;
          st0_redir_c    = 1'b1;
          st0_redir_pc_c = s_br_cached_tgt_c;
        end else if (s_is_ret_fast_c) begin
          if (s_ret_no_osp_c) begin
            st0_consume_c  = 3'd1;
            st0_redir_c    = 1'b1;
            st0_redir_pc_c = ret_rpc_c;
          end else if (!linmem_inflight_c) begin
            if (s_ret_1cyc_c) begin
              st0_consume_c  = 3'd1;
              st0_redir_c    = 1'b1;
              st0_redir_pc_c = ret_rpc_c;
            end else begin
              st0_leave_c = 1'b1;
            end
          end
        end else if (s_is_if_c) begin
          if (!tos_wait_c && (!s_if_push_gc_c || lm_gc_push_safe_c)) begin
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
            if (eval_cond4(greg_bcc_cc_c, live_nzcv_c) || op0_trace_p2_c) begin
              st0_redir_c    = 1'b1;
              st0_redir_pc_c = eval_cond4(greg_bcc_cc_c, live_nzcv_c) ? greg_br_tgt_c : s_next_pc_c;
            end
          end
        end else if (s_is_greg_it_c) begin
          st0_consume_c = 3'd1;
        end else if (s_is_br_tbl_c) begin
          if (!tos_wait_c) st0_leave_c = 1'b1;
        end else if (s_is_call_c) begin
          st0_leave_c = 1'b1;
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
  wire [31:0] seq_fetch_pc_c   = in_hit_c ? in_end_pc_c : fetch_pc_q;
  wire        in_miss_now_c    = uoc_pend_q && !uoc_rd_hit_w;

`ifdef GOWIN_FPGA_FIT
  assign fe_bpu_spec_cond_o   = 1'b0;
  assign fe_bpu_spec_tkn_o    = 1'b0;
  assign fe_ras_push_o        = 1'b0;
  assign fe_ras_link_o        = 31'd0;
  assign fe_ras_pop_o         = 1'b0;
  assign fe_ras_restore_o     = 1'b0;
  assign fe_ras_restore_sp_o  = 3'd0;
  assign fe_ras_restore_cnt_o = 4'd0;
`else
  assign fe_bpu_spec_cond_o   = guest_active_i && nano_active_valid_o && fe_pipe_ready_i &&
                                ((fe_stream_pair_emit_c && iss_is_spec_br_c) ||
                                 (fe_stream_spec_br_c && !s_is_ras_bx_c));
  assign fe_bpu_spec_tkn_o    = fe_stream_pair_emit_c ? iss_spec_pred_tkn_c : s_spec_br_pred_tkn_c;

  // Shared Guest Hardware RAS Control Outputs (`BL`/`BLX` push, `BX lr`/`POP {pc}` pop, EX mispredict restore!)
  assign fe_ras_push_o        = guest_active_i && !fe_pipe_abort_i &&
                                (fe_st_q == FE_STREAM) && !g_ex_redir_i && fe_pipe_ready_i && (
                                  (s_is_greg_bl_c && ((fe_stream_step0_emit_c && seq_is_last_w) ||
                                                      (fe_stream_stepn_emit_c && seq_is_last_w))) ||
                                  (s_is_greg_blx_c && fe_stream_step0_emit_c && seq_cap_pc_w)
                                );
  assign fe_ras_link_o        = ((fe_st_q == FE_STREAM) && (step_q == 4'd0))
                              ? s_next_pc_c[31:1] : cur_next_pc_q[31:1];
  assign fe_ras_pop_o         = guest_active_i && !fe_pipe_abort_i && fe_pipe_ready_i && (
                                  (fe_stream_spec_br_c && s_is_ras_bx_c) ||
                                  ((fe_st_q == FE_STREAM_PP) && (pp_cnt_q != 5'd0) && spp_ras_fin_c)
                                );
  assign fe_ras_restore_o     = guest_active_i && !fe_pipe_abort_i && (fe_st_q == FE_STREAM) &&
                                g_ex_redir_i && spec_active_c;
  assign fe_ras_restore_sp_o  = spec_head_c.ras_sp;
  assign fe_ras_restore_cnt_o = spec_head_c.ras_cnt;
`endif

  always_comb begin : comb_fe_pipe_out
    logic [4:0] pp_xreg_v;
    pp_xreg_v              = {1'b0, spp_bit_c};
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
        fe_pipe_pc_o        = {g_pc_hi_q, iss_p0_pc_c};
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
        if (s_sup_cmp_br_c) begin
          fe_pipe_insn32_o          = sup0_p0_insn_w;
          fe_pipe_sb_o              = sup0_p0_sb_w;
          fe_pipe_sb_o.g_br_pred_tkn= s_spec_br_pred_tkn_c;
        end else if (s_is_ras_bx_c) begin
          fe_pipe_insn32_o          = {7'd0, REG_ZERO, 5'd14, 3'b000, 5'd0, mosaic_pkg::OP_BRANCH};
          fe_pipe_sb_o.r1_bank      = BANK_GREG;
          fe_pipe_sb_o.cmp32        = 1'b1;
          fe_pipe_sb_o.imm_override = 1'b1;
          fe_pipe_sb_o.imm_val      = {32'd0, ras_exp_lr32_c};
          fe_pipe_sb_o.g_br_kind    = GBR_RAS;
        end else if (s_is_spec_bcc_c) begin
          fe_pipe_insn32_o        = 32'h0000_0013;
          fe_pipe_sb_o.g_br_kind  = GBR_MEM_NZCV;
          fe_pipe_sb_o.g_br_cc    = greg_bcc_cc_c;
        end else if (s_is_spec_cbz_c) begin
          fe_pipe_insn32_o        = {7'd0, REG_ZERO, {2'd0, op0_c.aux32[2:0]},
                                     op0_c.aux32[11] ? 3'b001 : 3'b000, 5'd0, mosaic_pkg::OP_BRANCH};
          fe_pipe_sb_o.r1_bank    = BANK_GREG;
          fe_pipe_sb_o.r2_bank    = BANK_WORK;
          fe_pipe_sb_o.cmp32      = 1'b1;
          fe_pipe_sb_o.g_br_kind  = GBR_CMP;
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
        if (s_trace_cbr_p1_c) begin
          fe_pipe_p1_valid_o = 1'b1;
          if (s_trace_cbr_t2_c) begin
            fe_pipe_p1_insn32_o = trace_t2_p1_insn_c;
            fe_pipe_p1_sb_o     = trace_t2_p1_sb_c;
          end else begin
            fe_pipe_p1_insn32_o = t2_sup_p1_insn_w;
            fe_pipe_p1_sb_o     = t2_sup_p1_sb_w;
          end
          fe_pipe_p1_sb_o.spec_guard = 1'b1;
        end
      end else if (fe_stream_step0_emit_c || fe_stream_stepn_emit_c) begin
        fe_pipe_valid_o       = 1'b1;
        if (fe_stream_step0_emit_c && s_sup_uop_ok_c) begin
          fe_pipe_pc_o        = {g_pc_hi_q, op0_pc_c};
          fe_pipe_insn32_o    = solo_sup0_insn_c;
          fe_pipe_sb_o        = solo_sup0_sb_c;
          fe_pipe_p1_valid_o  = solo_sup0_p1_v_c;
          fe_pipe_p1_insn32_o = sup0_p1_insn_w;
          fe_pipe_p1_sb_o     = sup0_p1_sb_w;
        end else begin
          fe_pipe_sb_o.cap_kind = seq_cap_pc_w ? FE_CAP_PC : (seq_cap_sh_w ? FE_CAP_SH : FE_CAP_NONE);
          if (fe_stream_step0_emit_c && s_ex_pred_ok_c) begin
            fe_pipe_sb_o.pred_en = 1'b1;
            fe_pipe_sb_o.pred_cc = pred_blk_q[7:4];
          end
          fe_pipe_p1_valid_o    = seq_p1_v_w;
          fe_pipe_p1_insn32_o   = seq_p1_insn_w;
          fe_pipe_p1_sb_o       = seq_p1_sb_w;
        end
      end else if (fe_stream_spill_emit_c) begin
        fe_pipe_valid_o          = 1'b1;
        fe_pipe_pc_o             = {g_pc_hi_q, op0_pc_c};
        fe_pipe_insn32_o         = rv_enc_i(12'd0, {2'b10, (eff_tos_ptr_c - eff_rat_cnt_c[2:0] + 3'd1)},
                                            3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
        fe_pipe_sb_o             = '0;
        fe_pipe_sb_o.r1_bank     = BANK_WORK;
        fe_pipe_sb_o.r2_bank     = BANK_WORK;
        fe_pipe_sb_o.rd_bank     = BANK_WORK;
        fe_pipe_sb_o.cap_kind    = FE_CAP_SPILL;
`ifdef GOWIN_FPGA_FIT
      end else if (fe_stream_cbz_cap_c) begin
        // Non-speculative CBZ/CBNZ: read r0..r7 via shared FE_CAP_SH pipe capture (zero speculation!)
        fe_pipe_valid_o          = 1'b1;
        fe_pipe_pc_o             = {g_pc_hi_q, op0_pc_c};
        fe_pipe_insn32_o         = rv_enc_i(12'd0, {2'd0, op0_c.aux32[2:0]}, 3'b000, REG_T0, mosaic_pkg::OP_IMM);
        fe_pipe_sb_o             = '0;
        fe_pipe_sb_o.r1_bank     = BANK_GREG;
        fe_pipe_sb_o.r2_bank     = BANK_WORK;
        fe_pipe_sb_o.rd_bank     = BANK_WORK;
        fe_pipe_sb_o.cap_kind    = FE_CAP_SH;
`endif
      end else if ((fe_st_q == FE_STREAM_PP) && (pp_cnt_q != 5'd0)) begin
        fe_pipe_pc_o         = {g_pc_hi_q, cur_pc_q};
        fe_pipe_sb_o         = '0;
        fe_pipe_sb_o.r1_bank = BANK_WORK;
        fe_pipe_sb_o.r2_bank = BANK_WORK;
        fe_pipe_sb_o.rd_bank = BANK_WORK;
        if (!pp_did_init_q) begin
          // [A0-P1-05]: Compute DB base into BANK_WORK[REG_T1] WITHOUT zext32 (preserves 64b underflow!)
          fe_pipe_valid_o           = 1'b1;
          fe_pipe_sb_o.r1_bank      = BANK_GREG;
          fe_pipe_sb_o.rd_bank      = BANK_WORK;
          fe_pipe_sb_o.imm_override = pp_is_db_q;
          fe_pipe_sb_o.imm_val      = pp_is_db_q ? (64'd0 - {57'd0, pp_cnt_q, 2'b00}) : 64'd0;
          fe_pipe_sb_o.zext32       = !pp_is_db_q;
          fe_pipe_insn32_o          = rv_enc_i(12'd0, pp_base_reg_q, 3'b000, REG_T1, mosaic_pkg::OP_IMM);
        end else if (!pp_did_chk_q) begin
          // [A0-P1-05]: Upfront 65b I08 span check on last word [base + 4*(cnt-1) + 4) BEFORE ANY sp/rN/mem write!
          fe_pipe_valid_o           = 1'b1;
          fe_pipe_sb_o.r1_bank      = spp_ia_fast_c ? BANK_GREG : BANK_WORK;
          fe_pipe_sb_o.rd_bank      = BANK_WORK;
          fe_pipe_sb_o.is_linmem    = 1'b1;
          fe_pipe_sb_o.imm_override = 1'b1;
          fe_pipe_sb_o.imm_val      = {57'd0, (pp_cnt_q - 5'd1), 2'b00};
          fe_pipe_insn32_o          = rv_enc_i(12'd0, spp_ia_fast_c ? pp_base_reg_q : REG_T1,
                                               3'b000, REG_ZERO, mosaic_pkg::OP_IMM);
        end else if (spp_has_more_c) begin
          fe_pipe_valid_o           = 1'b1;
          fe_pipe_sb_o.r1_bank      = spp_ia_fast_c ? BANK_GREG : BANK_WORK;
          fe_pipe_sb_o.r2_bank      = BANK_GREG;
          fe_pipe_sb_o.rd_bank      = spp_is_pc_pop_c ? BANK_WORK : BANK_GREG;
          fe_pipe_sb_o.is_linmem    = 1'b1;
          fe_pipe_sb_o.imm_override = 1'b1;
          fe_pipe_sb_o.imm_val      = {58'd0, pp_k_q, 2'b00};
          fe_pipe_sb_o.zext32       = 1'b1;
          fe_pipe_sb_o.cap_kind     = (spp_is_pc_pop_c && !spp_pc_use_ras_c) ? FE_CAP_PC : FE_CAP_NONE;
          fe_pipe_sb_o.guest_commit = (spp_after_mask_c == 16'd0) && !spp_need_wb_c && !spp_is_pc_pop_c;
          fe_pipe_insn32_o          = pp_is_push_q
                                    ? rv_enc_s(12'd0, pp_xreg_v, spp_ia_fast_c ? pp_base_reg_q : REG_T1,
                                               3'b010, mosaic_pkg::OP_STORE)
                                    : rv_enc_i(12'd0, spp_ia_fast_c ? pp_base_reg_q : REG_T1, 3'b110,
                                               spp_pc_use_ras_c ? REG_T0 : (spp_is_pc_pop_c ? REG_ZERO : pp_xreg_v),
                                               mosaic_pkg::OP_LOAD);
          if (spp_ia_p1_wb_c || spp_db_p1_wb_c) begin
            fe_pipe_p1_valid_o          = 1'b1;
            fe_pipe_p1_insn32_o         = rv_enc_i(12'd0, spp_ia_p1_wb_c ? pp_base_reg_q : REG_T1,
                                                   3'b000, pp_base_reg_q, mosaic_pkg::OP_IMM);
            fe_pipe_p1_sb_o.r1_bank     = spp_ia_p1_wb_c ? BANK_GREG : BANK_WORK;
            fe_pipe_p1_sb_o.rd_bank     = BANK_GREG;
            fe_pipe_p1_sb_o.imm_override= spp_ia_p1_wb_c;
            fe_pipe_p1_sb_o.imm_val     = spp_ia_p1_wb_c ? {25'd0, pp_cnt_q, 2'b00} : 32'd0;
            fe_pipe_p1_sb_o.zext32      = 1'b1;
          end
        end else if (spp_ras_fin_c) begin
          // Hardware Guest RAS Return on POP/POP.W {..., pc}: P0 checks REG_T0 == RAS top, P1 updates SP in parallel!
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
          fe_pipe_p1_insn32_o       = rv_enc_i(12'd0, spp_ia_fast_c ? pp_base_reg_q : REG_T1, 3'b000, pp_base_reg_q, mosaic_pkg::OP_IMM);
          fe_pipe_p1_sb_o.r1_bank   = spp_ia_fast_c ? BANK_GREG : BANK_WORK;
          fe_pipe_p1_sb_o.rd_bank   = BANK_GREG;
          fe_pipe_p1_sb_o.imm_override = !pp_is_db_q;
          fe_pipe_p1_sb_o.imm_val   = pp_is_db_q ? 32'd0 : {25'd0, pp_cnt_q, 2'b00};
          fe_pipe_p1_sb_o.zext32    = 1'b1;
        end else if (spp_need_wb_c) begin
          fe_pipe_valid_o           = 1'b1;
          fe_pipe_sb_o.r1_bank      = spp_ia_fast_c ? BANK_GREG : BANK_WORK;
          fe_pipe_sb_o.rd_bank      = BANK_GREG;
          fe_pipe_sb_o.imm_override = !pp_is_db_q;
          fe_pipe_sb_o.imm_val      = pp_is_db_q ? 64'd0 : {57'd0, pp_cnt_q, 2'b00};
          fe_pipe_sb_o.zext32       = 1'b1;
          fe_pipe_sb_o.guest_commit = !pp_did_pc_q;
          fe_pipe_insn32_o          = rv_enc_i(12'd0, spp_ia_fast_c ? pp_base_reg_q : REG_T1, 3'b000, pp_base_reg_q, mosaic_pkg::OP_IMM);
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
          if (cs_p1_z2_ok_c) begin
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
`ifdef GOWIN_FPGA_FIT
    fe_pipe_sb_o.g_br_tgt     = 32'd0;
    fe_pipe_sb_o.g_br_next_pc = 32'd0;
`else
    fe_pipe_sb_o.g_br_tgt     = fe_stream_pair_emit_c
                              ? (iss_is_f1_if_c ? p2_if_tgt_c : p2_bcc_tgt_c)
                              : (s_is_ras_bx_c || ((fe_st_q == FE_STREAM_PP) && spp_ras_fin_c)) ? bpu_g_ras_top_i
                              : s_sup_cmp_br_c ? sup0_if_tgt_w
                              : ((s_is_spec_bcc_c || s_is_spec_cbz_c) ? greg_br_tgt_c : s_if_taken_tgt_c);
    fe_pipe_sb_o.g_br_next_pc = fe_stream_pair_emit_c ? ((iss_cnt_c == 2'd3) ? p3_next_pc_c : p2_next_pc_c)
                              : (s_is_ras_bx_c ? op0_pc_c : ((fe_st_q == FE_STREAM_PP) ? cur_pc_q : s_next_pc_c));
`endif

    // Opt 4A: Zero-Cycle Lazy Local-Zeroing Read Rewrite (substitutes x0 for uninitialized callee locals 0..15!)
    if (OPT4_FRAME_EN && (call_sp_q != 4'd0) && fe_pipe_valid_o && (fe_st_q != FE_STREAM_CALL_SETUP)) begin
      if ((fe_pipe_sb_o.r1_bank == frame_bank_c) && !fe_pipe_insn32_o[19] && cur_loc_zero_q[fe_pipe_insn32_o[18:15]]) begin
        fe_pipe_sb_o.r1_bank    = 4'd0;
        fe_pipe_insn32_o[19:15] = 5'd0;
      end
      if ((fe_pipe_sb_o.r2_bank == frame_bank_c) &&
          ((fe_pipe_insn32_o[6:0] == mosaic_pkg::OP_MUL_DIV)     ||
           (fe_pipe_insn32_o[6:0] == mosaic_pkg::OP_32)  ||
           (fe_pipe_insn32_o[6:0] == mosaic_pkg::OP_BRANCH) ||
           (fe_pipe_insn32_o[6:0] == mosaic_pkg::OP_STORE)  ||
           (fe_pipe_sb_o.linmem_idx_en && !fe_pipe_sb_o.linmem_idx_p1)) &&
          !fe_pipe_insn32_o[24] && cur_loc_zero_q[fe_pipe_insn32_o[23:20]]) begin
        fe_pipe_sb_o.r2_bank    = 4'd0;
        fe_pipe_insn32_o[24:20] = 5'd0;
      end
      if ((fe_pipe_p1_valid_o || (fe_pipe_sb_o.linmem_idx_en && fe_pipe_sb_o.linmem_idx_p1)) &&
          (fe_pipe_p1_sb_o.r1_bank == frame_bank_c) &&
          !fe_pipe_p1_insn32_o[19] && cur_loc_zero_q[fe_pipe_p1_insn32_o[18:15]]) begin
        fe_pipe_p1_sb_o.r1_bank    = 4'd0;
        fe_pipe_p1_insn32_o[19:15] = 5'd0;
      end
      if (fe_pipe_p1_valid_o && (fe_pipe_p1_sb_o.r2_bank == frame_bank_c) &&
          ((fe_pipe_p1_insn32_o[6:0] == mosaic_pkg::OP_MUL_DIV) ||
           (fe_pipe_p1_insn32_o[6:0] == mosaic_pkg::OP_32)) &&
          !fe_pipe_p1_insn32_o[24] && cur_loc_zero_q[fe_pipe_p1_insn32_o[23:20]]) begin
        fe_pipe_p1_sb_o.r2_bank    = 4'd0;
        fe_pipe_p1_insn32_o[24:20] = 5'd0;
      end
    end
  end

  // FE_STREAM_BR Fast Branch Classification
  wire [7:0]  sbr_avail_c   = gcsp_q - frame_gcsp_base_q;
  wire [7:0]  sbr_idx_c     = gcsp_q - 8'd1 - gc_br_depth_q;
  wire [8:0]  sbr_tgt_osp_c = {1'b0, gcstk_rd_q[31:24]};
  wire        sbr_keep_c    = gcstk_rd_q[34];
  wire [31:0] sbr_tgt_pc_c  = chim_code_base_i[31:0] + {8'd0, gcstk_rd_q[23:0]};
  wire        sbr_fast_ok_c = gc_br_is_else_q ||
                              ((gc_br_depth_q < sbr_avail_c) &&
                               (!sbr_keep_c || (osp_total_c == (sbr_tgt_osp_c + 9'd1))));
  wire        sbr_fn_ret_c  = !gc_br_is_else_q && (gc_br_depth_q >= sbr_avail_c) && (call_sp_q != 4'd0);
`ifdef GOWIN_FPGA_FIT
  wire [4:0]  bt_wi_c       = 5'd0;
  wire        bt_we_c       = 1'b0;
  wire [31:0] bt_wd_c       = 32'd0;
`else
  wire [4:0]  bt_wi_c       = cur_coff_c[4:0] ^ cur_const_q[4:0];
  wire [7:0]  bt_gd_c       = gcstk_rd_q[35] ? gc_br_depth_q : (gc_br_depth_q + 8'd1);
  wire        bt_we_c       = !rst_i && !guest_enter_i && guest_active_i && !fe_pipe_abort_i &&
                              (fe_st_q == FE_STREAM_BR) && sbr_fast_ok_c && sbr_from_bt_q && !gc_br_is_else_q &&
                              !uoc_flush_c && (osp_total_c == (sbr_tgt_osp_c + {8'd0, sbr_keep_c})) &&
                              (cur_coff_c[23:14] == 10'd0) && (cur_const_q[31:5] == 27'd0) &&
                              (gcstk_rd_q[23:15] == 9'd0) && (bt_gd_c[7:3] == 5'd0);
  wire [31:0] bt_wd_c       = {cur_coff_c[13:5], cur_const_q[4:0], bt_gd_c[2:0], gcstk_rd_q[14:0]};
`endif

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
        // Direct gbuf_q[0] enqueue -> pre-lookup BPU for cur_pc_q & pre-fetch next sequential PC when set differs!
        fe_bpu_pred_en_o = 1'b1;
        fe_bpu_pred_pc_o = {g_pc_hi_q, cur_pc_q};
`ifndef GOWIN_FPGA_FIT
        if (uoc_set_idx(cur_pc_q + {28'd0, uoc_wr_len_c}) != (cold_fold_ok_c ? prev_uoc_idx_q : uoc_set_idx(cur_pc_q))) begin
          uoc_rd_en_c = 1'b1;
          uoc_rd_pc_c = cur_pc_q + {28'd0, uoc_wr_len_c};
        end
`endif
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
        end else if (op0_v_c && fe_stream_irq_ok_c) begin
          if (st0_redir_c) begin
            uoc_rd_en_c      = 1'b1;
            uoc_rd_pc_c      = st0_redir_pc_c;
            fe_bpu_pred_en_o = 1'b1;
            fe_bpu_pred_pc_o = {g_pc_hi_q, st0_redir_pc_c};
          end else if (!st0_leave_c) begin
`ifdef GOWIN_FPGA_FIT_NOPAIR
            if ((st0_rem_cnt_c == 3'd0) && !uoc_miss_pend_q && !in_miss_now_c) begin
`else
            if ((st0_rem_cnt_c <= 3'd1) && !uoc_miss_pend_q && !in_miss_now_c) begin
`endif
              uoc_rd_en_c = 1'b1;
              uoc_rd_pc_c = seq_fetch_pc_c;
            end
            if (st0_consume_c != 3'd0) begin
              fe_bpu_pred_en_o = 1'b1;
              fe_bpu_pred_pc_o = {g_pc_hi_q, st0_next_head_c};
            end
          end
        end
      end else if ((fe_st_q == FE_STREAM_BRTBL) && bt_chk_q && bt_hit_ok_c) begin
        uoc_rd_en_c      = 1'b1;
        uoc_rd_pc_c      = bt_tgt_pc_c;
        fe_bpu_pred_en_o = 1'b1;
        fe_bpu_pred_pc_o = {g_pc_hi_q, bt_tgt_pc_c};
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
        if ((pp_cnt_q == 5'd0) || (fe_pipe_ready_i && spp_done_now_c)) begin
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
`ifdef GOWIN_FPGA_FIT
        end else if ((cap_mode_q == FE_CAP_SH) && cap_is_cbz_q) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = ((pipe_cap_data_i[31:0] == 32'd0) ^ cap_cbz_inv_q) ? cur_next_pc_q : cur_pc_q;
`endif
        end
      end else if ((fe_st_q == FE_STREAM_CALL_RD) && (!gcall_is_ind_q || gcall_phase_q)) begin
        if (ftbl_rd_q[45] && (call_sp_q < 4'd13) && (osp_total_c >= {4'd0, ftbl_rd_q[28:24]}) && !cs_vloc_conflict_c &&
            (ftbl_rd_q[28:24] == 5'd0) && ((ftbl_rd_q[34:29] == 6'd0) || cs_use_lazy_z_c)) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = chim_code_base_i[31:0] + {8'd0, ftbl_rd_q[23:0]};
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, uoc_rd_pc_c};
        end
      end else if (fe_st_q == FE_STREAM_CALL_SETUP) begin
        if (cs_done_now_c) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = cur_next_pc_q;
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, cur_next_pc_q};
        end
      end else if (fe_st_q == FE_STREAM_UNW) begin
        if (!sunw_need_fill_c && (!sunw_need_uop_c || fe_pipe_ready_i)) begin
          uoc_rd_en_c      = 1'b1;
          uoc_rd_pc_c      = cur_next_pc_q;
          fe_bpu_pred_en_o = 1'b1;
          fe_bpu_pred_pc_o = {g_pc_hi_q, cur_next_pc_q};
        end
      end else if ((fe_st_q == FE_STREAM_RAT_FILL) && rat_fill_rd_q && fe_pipe_ready_i && (rat_ret_st_q == FE_STREAM)) begin
        uoc_rd_en_c      = 1'b1;
        uoc_rd_pc_c      = stream_pc_q;
        fe_bpu_pred_en_o = 1'b1;
        fe_bpu_pred_pc_o = {g_pc_hi_q, stream_pc_q};
      end
    end
`ifdef GOWIN_FPGA_FIT
    fe_bpu_pred_en_o = 1'b0;
    fe_bpu_pred_pc_o = 64'd0;
`endif
  end

  // =========================================================================
  // 4. Unified Micro-Op Output Mux (All FE Helper Sequences -> Native RV64!)
  // =========================================================================
  always_comb begin : comb_fe_uop_mux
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

        default: ;
      endcase
    end

    if (OPT4_FRAME_EN && (call_sp_q != 4'd0) && fe_uop_valid_o) begin
      if ((fe_uop_sb_o.r1_bank == frame_bank_c) && !fe_uop_insn32_o[19] && cur_loc_zero_q[fe_uop_insn32_o[18:15]]) begin
        fe_uop_sb_o.r1_bank    = 4'd0;
        fe_uop_insn32_o[19:15] = 5'd0;
      end
    end
  end

  logic [15:0] cur_loc_zero_post_c, cur_loc_zero_p1_only_c;
  always_comb begin : comb_locz_clr
    cur_loc_zero_post_c    = cur_loc_zero_q;
    cur_loc_zero_p1_only_c = cur_loc_zero_q;
    if (OPT4_FRAME_EN && (call_sp_q != 4'd0)) begin
      if (fe_pipe_valid_o && fe_pipe_ready_i && (fe_st_q != FE_STREAM_CALL_SETUP)) begin
        if ((fe_pipe_sb_o.rd_bank == frame_bank_c) && !fe_pipe_insn32_o[11] &&
            (fe_pipe_insn32_o[6:0] != mosaic_pkg::OP_STORE) &&
            ((fe_pipe_insn32_o[6:0] != mosaic_pkg::OP_BRANCH) || fe_pipe_sb_o.cmp_to_rd)) begin
          cur_loc_zero_post_c[fe_pipe_insn32_o[10:7]] = 1'b0;
        end
        if (fe_pipe_p1_valid_o && (fe_pipe_p1_sb_o.rd_bank == frame_bank_c) && !fe_pipe_p1_insn32_o[11]) begin
          cur_loc_zero_post_c[fe_pipe_p1_insn32_o[10:7]]    = 1'b0;
          cur_loc_zero_p1_only_c[fe_pipe_p1_insn32_o[10:7]] = 1'b0;
        end
      end
      if (fe_uop_valid_o && !uop_issued_q && (fe_uop_sb_o.rd_bank == frame_bank_c) && !fe_uop_insn32_o[11] &&
          (fe_uop_insn32_o[6:0] != mosaic_pkg::OP_STORE) &&
          ((fe_uop_insn32_o[6:0] != mosaic_pkg::OP_BRANCH) || fe_uop_sb_o.cmp_to_rd)) begin
        cur_loc_zero_post_c[fe_uop_insn32_o[10:7]] = 1'b0;
      end
    end
  end

  // Lockstep 3-stage (ID -> EX -> MEM) linmem trap checkpoint for exact OOB/AXI-err resume rollback!
  wire          lm_ckpt_in_v_c = fe_pipe_valid_o && (fe_st_q != FE_STREAM_CALL_SETUP) && fe_pipe_sb_o.is_linmem;
  linmem_ckpt_t lm_ckpt_in_c;
  always_comb begin : comb_lm_ckpt_in
    lm_ckpt_in_c                 = '0;
    lm_ckpt_in_c.gcsp            = (fe_stream_pair_emit_c && (iss_gc_pre_c || op0_trace_p2_c))
                                 ? (eff_gcsp_c - iss_gc_drop_c + (iss_gc_push_c ? (iss_gc_push2_c ? 8'd2 : 8'd1) : 8'd0))
                                 : eff_gcsp_c;
    lm_ckpt_in_c.call_sp         = call_sp_q;
    lm_ckpt_in_c.frame_gcsp_base = frame_gcsp_base_q;
    lm_ckpt_in_c.pred_blk        = pred_blk_q;
    lm_ckpt_in_c.osp_mem         = osp_mem_q;
    lm_ckpt_in_c.vsp             = vsp_q;
    if (fe_pipe_sb_o.p0_is_younger_swap) begin
      lm_ckpt_in_c.tos_ptr      = eff_tos_ptr_c + iss_swap_p1_dl_c[2:0];
      lm_ckpt_in_c.rat_cnt      = eff_rat_cnt_c + {iss_swap_p1_dl_c[2], iss_swap_p1_dl_c};
      lm_ckpt_in_c.cur_loc_zero = cur_loc_zero_p1_only_c;
    end else begin
      lm_ckpt_in_c.tos_ptr      = eff_tos_ptr_c;
      lm_ckpt_in_c.rat_cnt      = eff_rat_cnt_c;
      lm_ckpt_in_c.cur_loc_zero = cur_loc_zero_q;
    end
  end

  always_ff @(posedge clk_i) begin : ff_linmem_ckpt_v
    if (rst_i || chim_guest_flush_i || guest_enter_i || !guest_active_i || fe_pipe_abort_i) begin
      id_lm_v_q  <= 1'b0;
      ex_lm_v_q  <= 1'b0;
      mem_lm_v_q <= 1'b0;
    end else begin
      if (!pipe_stall_mem_i && !pipe_ex_defer_i) begin
        mem_lm_v_q <= ex_lm_v_q;
      end
      if (!pipe_stall_ex_i) begin
        ex_lm_v_q <= (g_ex_squash_i || pipe_ex_defer_i || !fe_pipe_ready_i) ? 1'b0 : id_lm_v_q;
      end
      if (g_ex_squash_i || g_ex_redir_i) begin
        id_lm_v_q <= 1'b0;
      end else if (fe_pipe_ready_i) begin
        id_lm_v_q <= lm_ckpt_in_v_c;
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_linmem_ckpt_d
    if (!pipe_stall_mem_i && !pipe_ex_defer_i && ex_lm_v_q) begin
      mem_lm_ckpt_q <= ex_lm_ckpt_q;
    end
    if (!pipe_stall_ex_i && !g_ex_squash_i && !pipe_ex_defer_i && fe_pipe_ready_i && id_lm_v_q) begin
      ex_lm_ckpt_q <= id_lm_ckpt_q;
    end
    if (!g_ex_squash_i && !g_ex_redir_i && fe_pipe_ready_i && lm_ckpt_in_v_c) begin
      id_lm_ckpt_q <= lm_ckpt_in_c;
    end
  end

  wire cs_call_commit_c = guest_active_i && !fe_pipe_abort_i && !guest_enter_i &&
                          (fe_st_q == FE_STREAM_CALL_RD) && (!gcall_is_ind_q || gcall_phase_q) && !linmem_call_wait_c &&
                          ftbl_rd_q[45] && (call_sp_q < 4'd13) && (osp_total_c >= {4'd0, ftbl_rd_q[28:24]}) &&
                          !cs_vloc_conflict_c;
  always_ff @(posedge clk_i) begin : ff_vframe_stk
    if (cs_call_commit_c) vframe_stk_q[call_sp_q] <= {vsp_q, cs_vloc_req_c};
  end
  always_ff @(posedge clk_i) begin : ff_locz_stk
    if (rst_i) begin
      for (int li = 0; li < 4; li = li + 1) locz_stk_q[li] <= 16'd0;
    end else if (OPT4_FRAME_EN && cs_call_commit_c && (call_sp_q != 4'd0) && (call_sp_q <= 4'd4)) begin
      locz_stk_q[call_sp_q[1:0] - 2'd1] <= cur_loc_zero_q;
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
    if (cf_uoc_fill_q) begin
      uoc_wr_can_c   = BSRAM_UOC_EN;
      uoc_wr_len_c   = 4'd2;
      uoc_wr_aux32_c = cf_uoc_aux_q;
    end else if ((fe_st_q == FE_DISPATCH) && !cur_from_uoc_q && c0_valid_c) begin
      if ((c0_f3_c == 3'd0) || (c0_f3_c == 3'd4)) begin
        uoc_wr_can_c = BSRAM_UOC_EN;
      end else if ((c0_f3_c == 3'd1) && cur_ir_q[26]) begin
        // Generic 4-byte raw little-endian literal push (`len = 5` bytes)
        uoc_wr_can_c    = BSRAM_UOC_EN;
        uoc_wr_len_c    = 4'd5;
        uoc_wr_aux32_c  = guest_bytes_q[39:8];
        uoc_wr_sext64_c = 1'b0;
      end else if ((c0_f3_c == 3'd1) && !leb64_cont_c) begin
        uoc_wr_can_c    = BSRAM_UOC_EN;
        uoc_wr_len_c    = 4'd1 + leb_shared_c[67:64];
        uoc_wr_aux32_c  = leb_shared_c[31:0];
        uoc_wr_sext64_c = cur_ir_q[25] && (leb_shared_c[63:32] == {32{leb_shared_c[31]}});
        if (cur_ir_q[25] && (leb_shared_c[63:32] != {32{leb_shared_c[31]}})) uoc_wr_can_c = 1'b0;
      end else if (c0_f3_c == 3'd2) begin
        uoc_wr_can_c   = BSRAM_UOC_EN;
        uoc_wr_len_c   = ((c0_sub_c[2:0] == 3'd4) || (c0_sub_c[2:0] == 3'd5)) ? (4'd1 + leb_shared_c[67:64]) : cur_glen_q;
        uoc_wr_aux32_c = leb_shared_c[31:0];
      end else if (c0_f3_c == 3'd3) begin
        uoc_wr_can_c   = BSRAM_UOC_EN;
        uoc_wr_len_c   = 4'd2 + leb_shared_c[67:64];
        uoc_wr_aux32_c = leb_shared_c[31:0];
      end else if ((c0_f3_c == 3'd5) && ((c0_sub_c == 5'd1) || (c0_sub_c == 5'd3) || (c0_sub_c == 5'd4) ||
                                          (c0_sub_c == 5'd5) || (c0_sub_c == 5'd6) || (c0_sub_c == 5'd7) ||
                                          (c0_sub_c == 5'd8) || (c0_sub_c == 5'd9) || (c0_sub_c == 5'd10))) begin
        uoc_wr_can_c   = BSRAM_UOC_EN;
        uoc_wr_len_c   = (c0_sub_c == 5'd9)  ? (4'd1 + leb_shared_c[67:64])
                       : (c0_sub_c == 5'd10) ? (4'd2 + leb_shared_c[67:64]) : cur_glen_q;
        // Cold br/else MUST initialize aux32=0 so cached-target valid bit [31] starts clean 0!
        uoc_wr_aux32_c = ((c0_sub_c == 5'd3) || (c0_sub_c == 5'd5)) ? 32'd0 : leb_shared_c[31:0];
      end else if (c0_f3_c == 3'd6) begin
        uoc_wr_can_c   = BSRAM_UOC_EN;
        uoc_wr_aux32_c = guest_bytes_q[31:0];
      end
    end
  end
  wire [3:0] disp_ibuf_len_c = (c0_valid_c && (c0_f3_c == 3'd1) && !cur_ir_q[26] && leb64_cont_c)
                             ? (guest_bytes_q[55] ? 4'd8 : 4'd7)
                             : (c0_valid_c && (c0_f3_c == 3'd7))
                             ? (4'd1 + leb_shared_c[67:64])
                             : ((uoc_wr_len_c == 4'd0) ? 4'd1 : uoc_wr_len_c);
  assign disp_hi_fault_c     = (fe_st_q == FE_DISPATCH) && !cur_from_uoc_q && g_ibuf_err_q &&
                               (({1'b0, cur_pc_q[2:0]} + disp_ibuf_len_c) > g_ibuf_err_lim_q);
  assign uoc_wr_en_c = BSRAM_UOC_EN && uoc_wr_can_c && !disp_hi_fault_c && !cold_fold_ok_c &&
                       ((fe_st_q != FE_DISPATCH) || !shared_code_oob_c) &&
                       (cf_uoc_fill_q || !cold_pipe_live_q || np_pipe_empty_i || disp_cold_stream_c);

  always_comb begin : comb_bsram_ctrl
    logic [7:0]  br_d_v, sb_d_v, post_osp_v;
    logic [31:0] gc_aux_v;
    logic [23:0] gc_coff_v;
    br_d_v        = 8'd0;
    sb_d_v        = 8'd0;
    post_osp_v    = 8'd0;
    gc_aux_v      = 32'd0;
    gc_coff_v     = 24'd0;
    ost_we_c      = 1'b0; ost_waddr_c   = 8'd0; ost_wdata_c   = 64'd0;
    ost_re_c      = 1'b0; ost_raddr_c   = 8'd0;
    gcstk_we_c     = 1'b0; gcstk_we2_c    = 1'b0;
    gcstk_waddr_c  = 7'd0; gcstk_wdata_c  = 36'd0; gcstk_wdata2_c = 36'd0;
    gcstk_re_c     = 1'b0; gcstk_raddr_c  = 7'd0;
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
                   !spec_active_c && !g_ex_redir_i && !iss_valid_c && s_need_rat_fill_c) begin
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

      // GCStk / FTBL / ITBL reads & writes (FE_STREAM 2-deep spec + W-MRK + 3-op + slow FE_DISPATCH!)
      if (fe_stream_step0_base_c) begin
        if (fe_stream_pair_emit_c && iss_gc_push_c && fe_pipe_ready_i) begin
          post_osp_v     = iss_gc_pre_c ? osp_total_c[7:0]
                                        : (osp_total_c[7:0] + {{5{iss_stack_delta_c[2]}}, iss_stack_delta_c});
          gc_aux_v       = iss_gc_pre_c ? op0_c.aux32 : op1_c.aux32;
          gc_coff_v      = iss_gc_pre_c ? s_coff_c    : p2_coff_c;
          gcstk_we_c     = 1'b1;
          gcstk_we2_c    = iss_gc_push2_c;
          gcstk_waddr_c  = gcsp_q[6:0];
          gcstk_wdata_c  = iss_gc_push2_c   ? {1'b0, 1'b0, 2'd0, post_osp_v, 8'd0, gc_aux_v[15:0]}
                         : iss_gc_is_loop_c ? {1'b1, 1'b0, 2'd0, post_osp_v, gc_coff_v + 24'd2}
                                            : {1'b0, gc_aux_v[24], 2'd0, post_osp_v, gc_aux_v[23:0]};
          gcstk_wdata2_c = {1'b0, 1'b0, 2'd0, post_osp_v, 8'd0, gc_aux_v[31:16]};
        end else if (fe_stream_pair_emit_c && iss_is_f1_br_if_c && fe_pipe_ready_i) begin
          sb_d_v        = (iss_cnt_c == 2'd3) ? op2_c.ir[27:20] : op1_c.ir[27:20];
          gcstk_re_c    = 1'b1;
          gcstk_raddr_c = (gcsp_q > (frame_gcsp_base_q + sb_d_v))
                        ? (gcsp_q[6:0] - 7'd1 - sb_d_v[6:0]) : 7'd0;
        end else if (fe_stream_pair_emit_c && iss_is_f1_if_c && fe_pipe_ready_i) begin
          gcstk_we_c    = 1'b1;
          gcstk_waddr_c = gcsp_q[6:0];
          gcstk_wdata_c = {1'b0, op1_c.msz[0], 2'd0, (eff_osp_tot_c[7:0] - {4'd0, iss_f1_pop_c}), 8'd0, op1_c.aux32[15:0]};
        end else if (fe_stream_spec_br_c && (s_is_spec_br_if_c || (s_sup_cmp_br_c && !sup0_cmp_is_if_w)) && fe_pipe_ready_i) begin
          sb_d_v        = s_sup_cmp_br_c ? {3'd0, sup0_br_depth_w} : op0_c.ir[27:20];
          gcstk_re_c    = 1'b1;
          gcstk_raddr_c = (gcsp_q > (frame_gcsp_base_q + sb_d_v))
                        ? (gcsp_q[6:0] - 7'd1 - sb_d_v[6:0]) : 7'd0;
        end else if (fe_stream_spec_br_c && (s_is_spec_if_c || (s_sup_cmp_br_c && sup0_cmp_is_if_w)) && fe_pipe_ready_i) begin
          gcstk_we_c    = 1'b1;
          gcstk_waddr_c = gcsp_q[6:0];
          gcstk_wdata_c = s_sup_cmp_br_c
                        ? {1'b0, sup0_if_keep_w, 2'd0, (s_spec_br_pop1_c ? (osp_total_c[7:0] - 8'd1) : osp_total_c[7:0]), 8'd0, op0_c.aux32[15:0]}
                        : {1'b0, op0_c.msz[0],   2'd0, (osp_total_c[7:0] - 8'd1), 8'd0, op0_c.aux32[15:0]};
        end else if ((!spec_active_c || spec_0uop_fire_c) && !iss_valid_c && !s_is_spec_br_c) begin
          if (s_sup_blk_fast_c && lm_gc_push_safe_c) begin
            gcstk_we_c     = 1'b1;
            gcstk_we2_c    = 1'b1;
            gcstk_waddr_c  = gcsp_q[6:0];
            gcstk_wdata_c  = {1'b0, 1'b0, 2'd0, osp_total_c[7:0], 8'd0, op0_c.aux32[15:0]};
            gcstk_wdata2_c = {1'b0, 1'b0, 2'd0, osp_total_c[7:0], 8'd0, op0_c.aux32[31:16]};
          end else if (s_is_block_c && lm_gc_push_safe_c) begin
            gcstk_we_c    = 1'b1;
            gcstk_waddr_c = gcsp_q[6:0];
            gcstk_wdata_c = {1'b0, op0_c.aux32[24], 2'd0, osp_total_c[7:0], op0_c.aux32[23:0]};
          end else if (s_is_loop_c && lm_gc_push_safe_c) begin
            gcstk_we_c    = 1'b1;
            gcstk_waddr_c = gcsp_q[6:0];
            gcstk_wdata_c = {1'b1, 1'b0, 2'd0, osp_total_c[7:0], s_coff_c + 24'd2};
          end else if (!spec_active_c && s_is_if_c && !tos_wait_c && s_if_push_gc_c && lm_gc_push_safe_c) begin
            gcstk_we_c    = 1'b1;
            gcstk_waddr_c = gcsp_q[6:0];
            gcstk_wdata_c = {1'b0, op0_c.msz[0], 2'd0, (osp_total_c[7:0] - 8'd1), 8'd0, op0_c.aux32[15:0]};
          end else if (!spec_active_c && s_is_else_c && !s_br_cached_ok_c) begin
            gcstk_re_c    = 1'b1;
            gcstk_raddr_c = (gcsp_q > frame_gcsp_base_q) ? (gcsp_q[6:0] - 7'd1) : 7'd0;
          end else if (!spec_active_c && s_is_br_c && !s_br_cached_ok_c) begin
            gcstk_re_c    = 1'b1;
            gcstk_raddr_c = (gcsp_q > (frame_gcsp_base_q + op0_c.ir[27:20]))
                          ? (gcsp_q[6:0] - 7'd1 - op0_c.ir[26:20]) : 7'd0;
          end else if (!spec_active_c && s_is_br_if_c && !tos_wait_c && (live_tos32_c != 32'd0)) begin
            gcstk_re_c    = 1'b1;
            gcstk_raddr_c = (gcsp_q > (frame_gcsp_base_q + op0_c.ir[27:20]))
                          ? (gcsp_q[6:0] - 7'd1 - op0_c.ir[26:20]) : 7'd0;
          end else if (!spec_active_c && s_is_call_c) begin
            ftbl_re_c    = 1'b1;
            ftbl_raddr_c = op0_c.aux32[6:0];
          end else if (!spec_active_c && s_is_call_ind_c && !tos_wait_c) begin
            itbl_re_c    = 1'b1;
            itbl_raddr_c = live_tos32_c[5:0];
          end
        end
      end else if ((fe_st_q == FE_STREAM_CALL_RD) && gcall_is_ind_q && !gcall_phase_q) begin
        ftbl_re_c    = 1'b1;
        ftbl_raddr_c = itbl_rd_q[6:0];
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
        if (gcall_phase_q || (cur_const_q[31:0] >= {16'd0, g_wb_dat_i[39:24]})) begin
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
        fe_scad_req_o.a        = cur_const_q[31:0];
        fe_scad_req_o.b        = cur_const_q[63:32];
        fe_scad_req_o.rd       = 5'd0;
        fe_scad_req_o.is_guest = 1'b1;
      end else begin
        fe_sca0_req_o.valid      = 1'b1;
        fe_sca0_req_o.op         = cur_ir_q[24:20];
        fe_sca0_req_o.src_fmt    = FP_FMT_S;
        fe_sca0_req_o.dst_fmt    = FP_FMT_S;
        fe_sca0_req_o.rm         = (cur_ir_q[24:20] == FOP_CVT_FI) ? 3'd1 : 3'd0;
        fe_sca0_req_o.a          = cur_const_q[31:0];
        fe_sca0_req_o.b          = cur_const_q[63:32];
        fe_sca0_req_o.c          = 32'd0;
        fe_sca0_req_o.int_a      = cur_ir_q[26] ? {{32{cur_const_q[31]}}, cur_const_q[31:0]} : {32'd0, cur_const_q[31:0]};
        fe_sca0_req_o.cvt_is64   = 1'b0;
        fe_sca0_req_o.cvt_signed = cur_ir_q[26];
        fe_sca0_req_o.rd         = 5'd0;
        fe_sca0_req_o.dst_fp     = 1'b0;
        fe_sca0_req_o.mod_fs     = 1'b0;
        fe_sca0_req_o.is_guest   = 1'b1;
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_bsram_ostack
    if (ost_we_c && !sram_sleep_en_c) ostack_mem[ost_waddr_c] <= ost_wdata_c;
    if (ost_re_c && !sram_sleep_en_c) ost_rd_q                <= ostack_mem[ost_raddr_c];
  end
  wire        gcstk_even_we_c = gcstk_we_c && (!gcstk_waddr_c[0] || gcstk_we2_c) && !sram_sleep_en_c;
  wire [5:0]  gcstk_even_wa_c = gcstk_waddr_c[0] ? (gcstk_waddr_c[6:1] + 6'd1) : gcstk_waddr_c[6:1];
  wire [35:0] gcstk_even_wd_c = gcstk_waddr_c[0] ? gcstk_wdata2_c : gcstk_wdata_c;
  wire        gcstk_odd_we_c  = gcstk_we_c && ( gcstk_waddr_c[0] || gcstk_we2_c) && !sram_sleep_en_c;
  wire [5:0]  gcstk_odd_wa_c  = gcstk_waddr_c[6:1];
  wire [35:0] gcstk_odd_wd_c  = gcstk_waddr_c[0] ? gcstk_wdata_c  : gcstk_wdata2_c;
  always_ff @(posedge clk_i) begin : ff_bsram_gcstk_even
    if (gcstk_even_we_c)              gcstk_even_mem[gcstk_even_wa_c] <= gcstk_even_wd_c;
    if (gcstk_re_c && !sram_sleep_en_c) gcstk_rd_even_q               <= gcstk_even_mem[gcstk_raddr_c[6:1]];
  end
  always_ff @(posedge clk_i) begin : ff_bsram_gcstk_odd
    if (gcstk_odd_we_c)               gcstk_odd_mem[gcstk_odd_wa_c]   <= gcstk_odd_wd_c;
    if (gcstk_re_c && !sram_sleep_en_c) gcstk_rd_odd_dat_q            <= gcstk_odd_mem[gcstk_raddr_c[6:1]];
  end
  always_ff @(posedge clk_i) begin : ff_gcstk_rd_sel
    if (rst_i)                          gcstk_rd_odd_q <= 1'b0;
    else if (gcstk_re_c && !sram_sleep_en_c) gcstk_rd_odd_q <= gcstk_raddr_c[0];
  end
  always_ff @(posedge clk_i) begin : ff_bsram_ftbl
    if (ftbl_we_c)                      ftbl_mem[ftbl_waddr_c] <= ftbl_wdata_c;
    if (ftbl_re_c && !sram_sleep_en_c)  ftbl_rd_q              <= ftbl_mem[ftbl_raddr_c];
  end
`ifdef GOWIN_FPGA_FIT
  wire        fe_aux_we_c   = ret_stk_we_c;
  wire [5:0]  fe_aux_addr_c = ret_stk_we_c     ? {2'b10, call_sp_q}
                            : lm_ret_restore_c ? {2'b10, (mem_lm_ckpt_q.call_sp - 4'd1)}
                                               : {2'b10, (call_sp_q - 4'd2)};
  wire [31:0] fe_aux_wdat_c = ret_stk_wd_c;
`else
  wire        fe_aux_we_c   = ret_stk_we_c || bt_we_c;
  wire [5:0]  fe_aux_addr_c = ret_stk_we_c     ? {2'b10, call_sp_q}
                            : bt_we_c          ? {1'b0, bt_wi_c}
                            : lm_ret_restore_c ? {2'b10, (mem_lm_ckpt_q.call_sp - 4'd1)}
                            : ((fe_st_q == FE_STREAM) && s_is_br_tbl_c) ? {1'b0, bt_ridx_c}
                                                                        : {2'b10, (call_sp_q - 4'd2)};
  wire [31:0] fe_aux_wdat_c = ret_stk_we_c ? ret_stk_wd_c : bt_wd_c;
`endif
  always_ff @(posedge clk_i) begin : ff_bsram_fe_aux
    if (fe_aux_we_c) fe_aux_mem[fe_aux_addr_c] <= fe_aux_wdat_c;
    else             fe_aux_rd_q               <= fe_aux_mem[fe_aux_addr_c];
  end
  always_ff @(posedge clk_i) begin : ff_bsram_itbl
    if (itbl_we_c)                      itbl_mem[itbl_waddr_c] <= itbl_wdata_c;
    if (itbl_re_c && !sram_sleep_en_c)  itbl_rd_q              <= itbl_mem[itbl_raddr_c];
  end
  wire vsub_we_c = host_csr_wr_en_i && (host_csr_addr_i == CSR_CHIM_VSUB_CFG);
  wire vsub_re_c = (fe_st_q == FE_DISPATCH) && c0_valid_c && (c0_f3_c == 3'd7);
  always_ff @(posedge clk_i) begin : ff_bsram_vsubop
    if (vsub_we_c)                      vsubop_mem[host_csr_wdata_i[23:16]] <= host_csr_wdata_i[15:0];
    if (vsub_re_c && !sram_sleep_en_c)  vsub_rd_q                           <= vsubop_mem[leb_shared_c[7:0]];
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

  // Aux Wishbone Drive (Read-Only: CF table, br_table on BSRAM miss, LEB64 tail bytes; strictly bounds-gated!)
  assign g_wb_req_o = ((fe_st_q == FE_CF_RD) || ((fe_st_q == FE_STREAM_BRTBL) && !bt_chk_q) || (fe_st_q == FE_LEB64)) &&
                      !g_wb_sent_q && !g_wb_oob_c;
  assign g_wb_we_o  = 1'b0;
  assign g_wb_adr_o = (fe_st_q == FE_LEB64) ? {g_pc_hi_q, g_wb_adr_q[31:3], 3'b000}
                                            : {chim_cf_base_i[63:32], g_wb_adr_q[31:3], 3'b000};
  assign g_wb_dat_o = 64'd0;
  assign g_wb_sel_o = 8'hFF;

  // =========================================================================
  // 7. Main Pure-Frontend Sequencer State Machine
  // =========================================================================
  assign g_lookup_pc_o    = {g_pc_hi_q, g_pc_q};
  assign g_arch_pc_o      = {g_pc_hi_q, g_pc_q};
  assign bsram_uoc_hits_o = 64'(bsram_uoc_hits_q);
  assign gcstk_ops_o      = 64'(gcstk_ops_q);
  assign g_osp_o          = osp_total_c;
  assign g_gcsp_o         = gcsp_q;
  assign g_itbl_len_o     = itbl_len_q;
  assign g_greg_flags_o   = nzcv_q;
  assign g_vsp_o          = vsp_q;
  assign g_cf_valid_o     = 16'd0;

  wire [16:0] grow_pages17_c = {1'b0, chim_linmem_lim_i[31:16]} + {1'b0, backend_res_i[15:0]};
  wire [31:0] grow_new_lo_c  = {grow_pages17_c[15:0], chim_linmem_lim_i[15:0]};
  wire        grow_lim_ok_c  = (chim_linmem_lim_i[63:32] == 32'd0) && (backend_res_i[31:16] == 16'd0) &&
                               !grow_pages17_c[16] && (grow_new_lo_c <= chim_linmem_max_i);

`ifndef GOWIN_FPGA_FIT
  // Shared 2-Deep Speculative Checkpoint FIFO Push / Pop Qualifiers (handles simultaneous push + pop!)
  wire spec_push_pair_c   = guest_active_i && !fe_pipe_abort_i && (fe_st_q == FE_STREAM) && !g_ex_redir_i &&
                            (step_q == 4'd0) && fe_stream_irq_ok_c &&
                            nano_active_valid_o && op0_v_c && fe_stream_pair_emit_c && iss_is_spec_br_c && fe_pipe_ready_i;
  wire spec_push_solo_c   = guest_active_i && !fe_pipe_abort_i && (fe_st_q == FE_STREAM) && !g_ex_redir_i &&
                            (step_q == 4'd0) && fe_stream_irq_ok_c &&
                            nano_active_valid_o && op0_v_c && !fe_stream_pair_emit_c && fe_stream_spec_br_c && fe_pipe_ready_i;
  wire spec_push_pp_c     = guest_active_i && !fe_pipe_abort_i && (fe_st_q == FE_STREAM_PP) &&
                            (pp_cnt_q != 5'd0) && spp_ras_fin_c && fe_pipe_ready_i;
  wire spec_push_any_c    = spec_push_pair_c || spec_push_solo_c || spec_push_pp_c;

  // Factored single-point speculative checkpoint builder & dedicated `ff_spec` + `ff_gbuf` blocks!
  // (Pulls 380+ data FFs out of the giant 28-state FSM case -> cuts ~1,000+ LUTs!)
  spec_ent_t spec_push_ent_c;
  logic [2:0] pair_tos_post_c;
  logic [3:0] pair_rat_post_c;
  always_comb begin : comb_spec_push
    case (iss_stack_delta_c)
      3'sd2:  begin pair_tos_post_c = eff_tos_ptr_c + 3'd2; pair_rat_post_c = eff_rat_cnt_c + 4'd2; end
      3'sd1:  begin pair_tos_post_c = eff_tos_ptr_c + 3'd1; pair_rat_post_c = eff_rat_cnt_c + 4'd1; end
      -3'sd1: begin pair_tos_post_c = eff_tos_ptr_c - 3'd1; pair_rat_post_c = (eff_rat_cnt_c >= 4'd1) ? (eff_rat_cnt_c - 4'd1) : 4'd0; end
      -3'sd2: begin pair_tos_post_c = eff_tos_ptr_c - 3'd2; pair_rat_post_c = (eff_rat_cnt_c >= 4'd2) ? (eff_rat_cnt_c - 4'd2) : 4'd0; end
      -3'sd3: begin pair_tos_post_c = eff_tos_ptr_c - 3'd3; pair_rat_post_c = (eff_rat_cnt_c >= 4'd3) ? (eff_rat_cnt_c - 4'd3) : 4'd0; end
      default:begin pair_tos_post_c = eff_tos_ptr_c;        pair_rat_post_c = eff_rat_cnt_c; end
    endcase

    spec_push_ent_c           = '0;
    spec_push_ent_c.gcsp_save = eff_gcsp_c;
    spec_push_ent_c.ras_sp    = bpu_g_ras_sp_i;
    spec_push_ent_c.ras_cnt   = bpu_g_ras_cnt_i;
    spec_push_ent_c.loc_zero  = (spec_push_solo_c && s_trace_cbr_p1_c) ? cur_loc_zero_q : cur_loc_zero_post_c;
    if (spec_push_pair_c) begin
      spec_push_ent_c.tos_ptr     = pair_tos_post_c;
      spec_push_ent_c.rat_cnt     = pair_rat_post_c;
      spec_push_ent_c.br_pc       = op0_pc_c;
      spec_push_ent_c.pred_tkn    = iss_spec_pred_tkn_c;
      spec_push_ent_c.is_br_if    = iss_is_f1_br_if_c;
      spec_push_ent_c.is_if       = iss_is_f1_if_c;
      spec_push_ent_c.if_has_else = (op1_c.aux32[31:16] != 16'd0);
      spec_push_ent_c.br_depth    = (iss_cnt_c == 2'd3) ? op2_c.ir[27:20] : op1_c.ir[27:20];
    end else if (spec_push_solo_c) begin
      spec_push_ent_c.tos_ptr     = s_spec_br_pop1_c ? (eff_tos_ptr_c - 3'd1) : eff_tos_ptr_c;
      spec_push_ent_c.rat_cnt     = s_spec_br_pop1_c ? ((eff_rat_cnt_c != 4'd0) ? (eff_rat_cnt_c - 4'd1) : 4'd0) : eff_rat_cnt_c;
      spec_push_ent_c.br_pc       = op0_pc_c;
      spec_push_ent_c.pred_tkn    = s_spec_br_pred_tkn_c;
      spec_push_ent_c.is_br_if    = s_is_spec_br_if_c || (s_sup_cmp_br_c && !sup0_cmp_is_if_w);
      spec_push_ent_c.is_if       = s_is_spec_if_c    || (s_sup_cmp_br_c &&  sup0_cmp_is_if_w);
      spec_push_ent_c.if_has_else = s_sup_cmp_br_c ? sup0_if_has_else_w : (op0_c.aux32[31:16] != 16'd0);
      spec_push_ent_c.br_depth    = s_sup_cmp_br_c ? {3'd0, sup0_br_depth_w} : op0_c.ir[27:20];
      spec_push_ent_c.is_ras_ret  = s_is_ras_bx_c;
    end else begin // spec_push_pp_c
      spec_push_ent_c.tos_ptr     = tos_ptr_q;
      spec_push_ent_c.rat_cnt     = rat_cnt_q;
      spec_push_ent_c.br_pc       = cur_pc_q;
      spec_push_ent_c.pred_tkn    = 1'b1;
      spec_push_ent_c.is_ras_ret  = 1'b1;
      spec_push_ent_c.ras_is_pop  = 1'b1;
    end
  end

  wire [7:0]  sp_gc_avail_c    = gcsp_q - frame_gcsp_base_q;
  wire [7:0]  sp_gc_idx_c      = gcsp_q - 8'd1 - spec_gc_depth_c;
  wire [8:0]  sp_gc_tgt_osp_c  = {1'b0, gcstk_rd_q[31:24]};
  wire        sp_gc_keep_c     = gcstk_rd_q[34];
  wire        sp_gc_fast_c     = (spec_gc_depth_c < sp_gc_avail_c) &&
                                 (sp_gc_keep_c ? (spec_gc_osp_c == (sp_gc_tgt_osp_c + 9'd1))
                                               : (spec_gc_osp_c == sp_gc_tgt_osp_c));
  wire [31:0] sp_gc_tgt_c      = (spec_gc_depth_c < sp_gc_avail_c)
                               ? (chim_code_base_i[31:0] + {8'd0, gcstk_rd_q[23:0]})
                               : ret_rpc_c;
  wire [7:0]  sp_gc_new_gcsp_c = gcstk_rd_q[35] ? (sp_gc_idx_c + 8'd1) : sp_gc_idx_c;

  // Resetless explicit FF speculative checkpoint entries (2-deep default)
  always_ff @(posedge clk_i) begin : ff_spec_entries
    if (spec_br_gc_rd_pend_q) begin
      if (!spec_br_gc_rd_slot_q) begin
        spec0_q.br_taken_tgt  <= sp_gc_tgt_c;
        spec0_q.br_new_gcsp   <= sp_gc_new_gcsp_c;
        spec0_q.br_fast_ok    <= sp_gc_fast_c;
        spec0_q.force_mispred <= !sp_gc_fast_c;
      end else begin
        spec1_q.br_taken_tgt  <= sp_gc_tgt_c;
        spec1_q.br_new_gcsp   <= sp_gc_new_gcsp_c;
        spec1_q.br_fast_ok    <= sp_gc_fast_c;
        spec1_q.force_mispred <= !sp_gc_fast_c;
      end
    end
    if (spec_push_any_c) begin
      if (!spec_tail_q) spec0_q <= spec_push_ent_c;
      else              spec1_q <= spec_push_ent_c;
    end else if (spec_0uop_fire_c) begin
      if (!spec_last_idx_c) spec0_q.ret0 <= spec_last_ret0_c + s_spec_0uop_add_c;
      else                  spec1_q.ret0 <= spec_last_ret0_c + s_spec_0uop_add_c;
    end
  end
`else
  wire [2:0]  pair_tos_post_c = eff_tos_ptr_c;
  wire [3:0]  pair_rat_post_c = eff_rat_cnt_c;
`endif

  // Isolated 8x32b Stack-RAT shadow snoop FFs + isolated UOC/IBUF/RetTop pure-data FFs (breaks high-fanout FE CE!)
  always_ff @(posedge clk_i) begin : ff_rat_snoop
    if (rst_i || chim_guest_flush_i) begin
      for (int k = 0; k < 8; k = k + 1) rat_snoop_q[k] <= 32'd0;
    end else begin
      if (rf_wb_snoop_v_i)    rat_snoop_q[rf_wb_snoop_slot_i]    <= rf_wb_snoop_dat_i;
      if (rf_wb_p1_snoop_v_i) rat_snoop_q[rf_wb_p1_snoop_slot_i] <= rf_wb_p1_snoop_dat_i;
    end
  end

`ifndef GOWIN_FPGA_FIT
  wire prev_uoc_cap_c = !guest_enter_i && guest_active_i && !fe_pipe_abort_i &&
                        (fe_st_q == FE_STREAM) && !g_ex_redir_i && (step_q == 4'd0) &&
                        (!pred_blk_act_c || pred_blk_last_c) &&
                        fe_stream_irq_ok_c &&
                        nano_active_valid_o && op0_v_c && in_hit_c &&
                        !st0_redir_c && !st0_leave_c && !uoc_rd_p2_valid_w &&
                        in0_slot0_learnable_c && !uoc_flush_c;
`endif

  wire [31:0] stream_miss_pc_c = in_miss_now_c ? uoc_pend_pc_q : (uoc_miss_pend_q ? uoc_miss_pc_q : g_pc_q);
  wire        stream_miss_go_c = (fe_st_q == FE_STREAM) && !g_ex_redir_i && (step_q == 4'd0) &&
                                 fe_stream_irq_ok_c && nano_active_valid_o && !op0_v_c && !spec_active_c &&
                                 (stream_miss_pc_c == g_pc_q) && !shared_code_oob_c && (nano_cstack_depth_o < 5'd12);

  always_ff @(posedge clk_i) begin : ff_fe_pure_data
    if (uoc_rd_en_c) uoc_pend_pc_q <= uoc_rd_pc_c;
`ifndef GOWIN_FPGA_FIT
    if (sup_reclaim_c || cold_fold_ok_c) begin
      prev_uoc_ir_q     <= fo_sup_ir_w;
      prev_uoc_len_q    <= fo_sup_len_w;
      prev_uoc_aux32_q  <= fo_sup_aux32_w;
      prev_uoc_msz_q    <= fo_sup_msz_w;
      prev_uoc_sext64_q <= 1'b0;
    end else if (cold_disp_go_c && cold_slot0_learnable_c) begin
      prev_uoc_ir_q     <= cur_ir_q;
      prev_uoc_len_q    <= uoc_wr_len_c;
      prev_uoc_aux32_q  <= uoc_wr_aux32_c;
      prev_uoc_msz_q    <= cur_nano_msz_q;
      prev_uoc_sext64_q <= uoc_wr_sext64_c;
    end else if (prev_uoc_cap_c) begin
      prev_uoc_ir_q     <= uoc_rd_ir_w;
      prev_uoc_len_q    <= uoc_rd_len_w;
      prev_uoc_aux32_q  <= uoc_rd_aux64_w[31:0];
      prev_uoc_msz_q    <= uoc_rd_msz_w;
      prev_uoc_sext64_q <= uoc_rd_aux64_w[63];
    end
`endif
    if (ret_rd_pend_q) begin
      ret_top_q <= fe_aux_rd_q;
    end else if (ret_stk_we_c) begin
      ret_top_q <= ret_stk_wd_c;
    end
    if (((fe_st_q == FE_FETCH) && !irq_take_i && !wdt_exp_i && !(BSRAM_UOC_EN && nano_active_valid_o) && ibuf_hit_i) ||
        (stream_miss_go_c && ibuf_hit_i) ||
        ((fe_st_q == FE_UOC_CHK) && ibuf_hit_i) ||
        ((fe_st_q == FE_IBUF_WAIT) && ibuf_refill_done_i && !ibuf_refill_err_i)) begin
      guest_bytes_q <= ibuf_win64_i;
    end
    if ((fe_st_q == FE_CF_RD) && g_wb_sent_q && g_wb_ack_i && !g_wb_err_i) begin
      if (!cf_rd_is_if_q) begin
        cf_uoc_aux_q <= g_wb_dat_i[31:0];
        cf_uoc_msz_q <= 4'd0;
      end else if (!cur_from_uoc_q && (g_wb_dat_i[23:16] == 8'd0) && (g_wb_dat_i[55:48] == 8'd0)) begin
        cf_uoc_aux_q <= {g_wb_dat_i[47:32], g_wb_dat_i[15:0]};
        cf_uoc_msz_q <= {3'b000, g_wb_dat_i[24]};
      end
    end
  end

  (* syn_maxfan = 48 *) wire fe_ctrl_idle_c = !guest_active_i || fe_pipe_abort_i;
  (* syn_maxfan = 48 *) wire fe_ctrl_enter_c = guest_enter_i;
  assign nano_early_req_c = !fe_ctrl_enter_c && !fe_ctrl_idle_c && !fe_oob_hit_c && (
                              (stream_miss_go_c          && ibuf_hit_i) ||
                              ((fe_st_q == FE_UOC_CHK)   && ibuf_hit_i && !nano_cs_rebal_c) ||
                              ((fe_st_q == FE_IBUF_WAIT) && ibuf_refill_done_i && !ibuf_refill_err_i)
                            );

  gbuf_ent_t gbuf_cold_ent_c;
  always_comb begin : comb_gbuf_cold
    gbuf_cold_ent_c         = '0;
    gbuf_cold_ent_c.ir      = cur_ir_q;
    gbuf_cold_ent_c.len     = uoc_wr_len_c;
    gbuf_cold_ent_c.aux32   = uoc_wr_aux32_c;
    gbuf_cold_ent_c.sext64  = uoc_wr_sext64_c && uoc_wr_aux32_c[31];
    gbuf_cold_ent_c.msz     = cur_nano_msz_q;
    gbuf_cold_ent_c.is_mem  = cur_nano_is_mem_q;
    gbuf_cold_ent_c.is_v128 = uoc_wr_is_v128_c;
    gbuf_cold_ent_c.cold    = 1'b1;
  end

  wire gbuf_cold_en_c  = !guest_enter_i && guest_active_i && !fe_pipe_abort_i &&
                         (fe_st_q == FE_DISPATCH) && !uoc_scrub_busy_w && disp_cold_stream_c;
  wire gbuf_shift_en_c = !guest_enter_i && guest_active_i && !fe_pipe_abort_i &&
                         (fe_st_q == FE_STREAM) && !g_ex_redir_i && (step_q == 4'd0) &&
                         fe_stream_irq_ok_c &&
                         nano_active_valid_o && op0_v_c && !st0_redir_c && !st0_leave_c;

  always_ff @(posedge clk_i) begin : ff_gbuf_entries
`ifdef GOWIN_FPGA_FIT_NOPAIR
    if (gbuf_cold_en_c) begin
      gbuf0_q <= gbuf_cold_ent_c;
    end else if (gbuf_shift_en_c && (st0_consume_c == 3'd0)) begin
      gbuf0_q <= mwin_c[0];
    end
`else
    if (gbuf_cold_en_c) begin
      gbuf0_q          <= gbuf_cold_ent_c;
      gbuf0_trace_p2_q <= 1'b0;
    end else if (gbuf_shift_en_c) begin
      unique case (st0_consume_c[1:0])
        2'd0: begin
          gbuf0_q          <= mwin_c[0];
          gbuf1_q          <= mwin_c[1];
          gbuf0_trace_p2_q <= (gbuf_cnt_q != 2'd0) ? gbuf0_trace_p2_q
                                                   : (OPT5_TRACE_UOC_EN && in_hit_c && in0_is_trace_br_c && in_p2_use_c);
        end
        2'd1: begin gbuf0_q <= mwin_c[1]; gbuf1_q <= in1_c; gbuf0_trace_p2_q <= 1'b0; end
        2'd2: begin gbuf0_q <= in1_c;                       gbuf0_trace_p2_q <= 1'b0; end
        default: gbuf0_trace_p2_q <= 1'b0;
      endcase
    end
`endif
  end

`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: pull wide single/few-source payload FFs (fe_vmem_req_o, g_linmem_grow_lim_o,
  // g_pc_hi_q, g_ibuf_err_tval_q, tos_val_q) out of 28-state ff_chimera_fe into flat resetless FFs
  // and eliminate constant fields (fe_vmem_req_o.stride/eew/from_guest/cnt/mask_en/vstart, grow_lim[63:32])!
  logic        fe_vmem_req_v_q;
  logic        fe_vmem_we_q, fe_vmem_fast128_q, fe_vmem_i08_oob_q, fe_vmem_guest_wrap_q;
  logic [4:0]  fe_vmem_vreg_q;
  logic [63:0] fe_vmem_addr_q, fe_vmem_i08_tval_q, fe_vmem_guest_eff_q;
  logic [31:0] fe_vmem_guest_off_q;
  logic [31:0] g_linmem_grow_lim_lo_q;

  wire [32:0] fe_vmem_hi_off_c = {1'b0, cur_const_q[31:0]} + 33'd8;
  wire fe_vmem_fire_c    = !fe_ctrl_enter_c && !fe_ctrl_idle_c && !fe_oob_hit_c &&
                           (fe_st_q == FE_V128_SEQ) && (v128_phase_q != 2'd0) &&
                           ((vsub_desc_q[15:12] == 4'd1) || (vsub_desc_q[15:12] == 4'd2));
  wire fe_grow_lim_en_c  = !fe_ctrl_enter_c && !fe_ctrl_idle_c && !fe_oob_hit_c &&
                           (fe_st_q == FE_ISSUE_UOP) && uop_issued_q && backend_done_i &&
                           !backend_err_i && seq_cap_grow_w && grow_lim_ok_c;
  wire fe_ibuf_tval_en_c = !fe_ctrl_enter_c && !fe_ctrl_idle_c && !fe_oob_hit_c && (
                           ((fe_st_q == FE_FETCH) && !irq_take_i && !wdt_exp_i &&
                            !(BSRAM_UOC_EN && nano_active_valid_o) && ibuf_hit_i) ||
                           (stream_miss_go_c && ibuf_hit_i) ||
                           ((fe_st_q == FE_UOC_CHK) && ibuf_hit_i) ||
                           ((fe_st_q == FE_IBUF_WAIT) && ibuf_refill_done_i && !ibuf_refill_err_i));
  wire fe_tos_rd_en_c    = !fe_ctrl_enter_c && !fe_ctrl_idle_c && !fe_oob_hit_c &&
                           (fe_st_q == FE_TOS_RD) && !((tos_act_q == 4'd7) && (rat_cnt_q == 4'd8)) &&
                           uop_issued_q && backend_done_i;
  wire fe_tos_sca0_en_c  = !fe_ctrl_enter_c && !fe_ctrl_idle_c && !fe_oob_hit_c &&
                           (fe_st_q == FE_WAIT_VPU) && sfp_mode_q && sfp_sent_q && !sfp_is_ds_c &&
                           sca0_rsp_i.valid && sca0_rsp_i.is_guest &&
                           !((cur_ir_q[24:20] == FOP_CVT_FI) && !cur_ir_q[27] && sca0_rsp_i.fflags[4]);
  wire fe_tos_scad_en_c  = !fe_ctrl_enter_c && !fe_ctrl_idle_c && !fe_oob_hit_c &&
                           (fe_st_q == FE_WAIT_VPU) && sfp_mode_q && sfp_sent_q && sfp_is_ds_c &&
                           scad_rsp_i.valid && scad_rsp_i.is_guest;
  wire fe_tos_vpu_en_c   = !fe_ctrl_enter_c && !fe_ctrl_idle_c && !fe_oob_hit_c &&
                           (fe_st_q == FE_WAIT_VPU) && !sfp_mode_q && vpu_rsp_v_i &&
                           !vpu_rsp_ill_i && !vpu_rsp_fp64_i &&
                           ((vsub_desc_q[15:12] == 4'd8) || (vsub_desc_q[15:12] == 4'd10));

  always_ff @(posedge clk_i) begin : ff_fe_payload_fit
    if (fe_ctrl_enter_c)   g_pc_hi_q              <= enter_pc_i[63:32];
    if (fe_grow_lim_en_c)  g_linmem_grow_lim_lo_q <= grow_new_lo_c;
    if (fe_ibuf_tval_en_c) g_ibuf_err_tval_q      <= ibuf_hi_err_tval_i;
    if (fe_tos_rd_en_c)        tos_val_q <= backend_res_i;
    else if (fe_tos_sca0_en_c) tos_val_q <= {32'd0, sca0_rsp_i.data[31:0]};
    else if (fe_tos_scad_en_c) tos_val_q <= {32'd0, scad_rsp_i.data[31:0]};
    else if (fe_tos_vpu_en_c)  tos_val_q <= vpu_rsp_sca_i;
    if (fe_vmem_fire_c) begin
      fe_vmem_we_q         <= (vsub_desc_q[15:12] == 4'd2);
      fe_vmem_fast128_q    <= (nano_linmem_host_w[2:0] == 3'b000);
      fe_vmem_vreg_q       <= (vsub_desc_q[15:12] == 4'd2) ? (5'd16 + {1'b0, (vsp_q[3:0] - 4'd1)})
                                                           : (5'd16 + {1'b0, vsp_q[3:0]});
      fe_vmem_addr_q       <= nano_linmem_host_w;
      fe_vmem_i08_oob_q    <= nano_linmem_oob_w;
      fe_vmem_i08_tval_q   <= tos_val_q + {32'd0, cur_const_q[31:0]};
      fe_vmem_guest_eff_q  <= tos_val_q;
      fe_vmem_guest_off_q  <= fe_vmem_hi_off_c[31:0];
      fe_vmem_guest_wrap_q <= fe_vmem_hi_off_c[32];
    end
  end

  always_comb begin : comb_fe_vmem_fit
    fe_vmem_req_o            = '0;
    fe_vmem_req_o.valid      = fe_vmem_req_v_q;
    fe_vmem_req_o.we         = fe_vmem_we_q;
    fe_vmem_req_o.fast128    = fe_vmem_fast128_q;
    fe_vmem_req_o.from_guest = 1'b1;
    fe_vmem_req_o.eew        = 2'd2;
    fe_vmem_req_o.vreg       = fe_vmem_vreg_q;
    fe_vmem_req_o.addr       = fe_vmem_addr_q;
    fe_vmem_req_o.stride     = 64'd4;
    fe_vmem_req_o.cnt        = fe_vmem_fast128_q ? 5'd2 : 5'd4;
    fe_vmem_req_o.i08_oob    = fe_vmem_i08_oob_q;
    fe_vmem_req_o.i08_tval   = fe_vmem_i08_tval_q;
    fe_vmem_req_o.guest_eff  = fe_vmem_guest_eff_q;
    fe_vmem_req_o.guest_off  = fe_vmem_guest_off_q;
    fe_vmem_req_o.guest_wrap = fe_vmem_guest_wrap_q;
    fe_vmem_req_o.guest_chk2 = !fe_vmem_i08_oob_q;
    g_linmem_grow_lim_o      = {32'd0, g_linmem_grow_lim_lo_q};
  end
`endif

  always_ff @(posedge clk_i) begin : ff_chimera_fe
    if (rst_i) begin
      fe_st_q             <= FE_IDLE;
      rat_ret_st_q        <= FE_DISPATCH;
      drain_next_st_q     <= FE_FETCH;
      tos_act_q           <= 4'd0;
`ifndef GOWIN_FPGA_FIT
      g_pc_hi_q           <= 32'd0;
`endif
      g_pc_q              <= 32'd0;
      cur_pc_q            <= 32'd0;
      cur_next_pc_q       <= 32'd0;
      cur_ir_q            <= 32'h0000_0013;
      greg_word_q         <= 32'd0;
      cur_const_q         <= 64'd0;
      g_ibuf_err_q        <= 1'b0;
      g_ibuf_err_lim_q    <= 4'd0;
      g_ibuf_err_cause_q  <= 4'd1;
`ifndef GOWIN_FPGA_FIT
      g_ibuf_err_tval_q   <= 64'd0;
`endif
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
`ifndef GOWIN_FPGA_FIT
      tos_val_q           <= 64'd0;
`endif
      rat_fill_rd_q       <= 1'b0;

      gbuf_cnt_q            <= '0;
      fetch_pc_q            <= 32'd0;
      uoc_pend_q            <= 1'b0;
      uoc_miss_pend_q       <= 1'b0;
      uoc_miss_pc_q         <= 32'd0;
      cold_pipe_live_q      <= 1'b0;
      br_loc_v_q            <= 1'b0;
      br_loc_way_q          <= 1'b0;
      br_loc_pc_q           <= 16'd0;
      br_loc_idx_q          <= '0;
`ifndef GOWIN_FPGA_FIT
      bt_v_q                <= 32'd0;
      bt_ridx_q             <= 5'd0;
      bt_chk_q              <= 1'b0;
`endif
      sbr_from_bt_q         <= 1'b0;
      ret_rd_pend_q         <= 1'b0;

`ifndef GOWIN_FPGA_FIT
      spec_head_q           <= 1'b0;
      spec_tail_q           <= 1'b0;
      spec_br_gc_rd_slot_q  <= 1'b0;
      spec_cnt_q            <= '0;
      spec_br_gc_rd_pend_q  <= 1'b0;
      spec_gc_osp_q         <= 9'd0;
      sbr_already_retired_q <= 1'b0;
      ras_cap_retired_q     <= 1'b0;
      ras_pop_cap_pend_q    <= 1'b0;
      ras_is_pop_cap_q      <= 1'b0;
      pp_ras_pc_q           <= 1'b0;
`else
      cap_is_cbz_q          <= 1'b0;
      cap_cbz_inv_q         <= 1'b0;
`endif
      sbr_has_loc_q         <= 1'b0;
      sbr_uoc_idx_q         <= '0;
      sbr_uoc_way_q         <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      prev_uoc_v_q          <= 1'b0;
      prev_uoc_is_trace_q   <= 1'b0;
      prev_uoc_trace_cbr_q  <= 1'b0;
      prev_uoc_idx_q        <= '0;
      prev_uoc_way_q        <= 1'b0;
      prev_uoc_next_pc_q    <= 32'd0;
`endif

      gcsp_q              <= 8'd0;
      frame_gcsp_base_q   <= 8'd0;
      itbl_len_q          <= 16'd0;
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

      cf_rd_is_if_q       <= 1'b0;
      cf_uoc_fill_q       <= 1'b0;
      gc_br_depth_q       <= 8'd0;
      gc_br_is_else_q     <= 1'b0;
      gcall_is_ind_q      <= 1'b0;
      gcall_phase_q       <= 1'b0;
      gcall_vloc_trap_q   <= 1'b0;
      gcall_exp_type_q    <= 8'd0;
      gcall_ret_off_q     <= 16'd0;
      gcall_fidx_q        <= 7'd0;
      sfp_sent_q          <= 1'b0;
      sfp_mode_q          <= 1'b0;
      cs_n_params_q       <= 5'd0;
      cs_n_locals_q       <= 6'd0;
      cs_idx_q            <= 6'd0;
      cs_phase_q          <= 2'd0;
      cur_loc_zero_q      <= 16'd0;
      cs_pend_locz_q      <= 16'd0;
      unw_tgt_osp_q       <= 9'd0;
      unw_keep_q          <= 1'b0;

      pp_is_push_q        <= 1'b0;
      pp_is_db_q          <= 1'b0;
      pp_wb_en_q          <= 1'b0;
      pp_did_init_q       <= 1'b0;
      pp_did_chk_q        <= 1'b0;
      pp_did_pc_q         <= 1'b0;
      pp_base_reg_q       <= 5'd13;
      pp_k_q              <= 4'd0;
      pp_cnt_q            <= 5'd0;
      pp_mask_q           <= 16'd0;
      pp_rem_mask_q       <= 16'd0;
      pred_blk_q          <= 8'd0;
      cap_mode_q          <= FE_CAP_NONE;

      leb64_idx_q         <= 3'd0;
      g_wb_sent_q         <= 1'b0;
      g_wb_wrap_q         <= 1'b0;
      g_wb_adr_q          <= 32'd0;
      cs_vloc_clr_mask_q  <= 16'd0;

      prev_decode_epoch_q <= 8'd0;
      bsram_uoc_hits_q    <= '0;
      gcstk_ops_q         <= '0;

      g_ibuf_refill_start_o <= 1'b0;
      g_ibuf_hi_oob_o       <= 1'b0;
      g_vrf_clr_lo16_o      <= 1'b0;
      g_vrf_clr_mask_o      <= 16'd0;
`ifdef GOWIN_FPGA_FIT
      fe_vmem_req_v_q       <= 1'b0;
`else
      fe_vmem_req_o         <= '0;
`endif
      g_retire_inc_q        <= 1'b0;
      g_retire_add_q        <= 3'd0;
      g_vpu_ops_inc_o       <= 1'b0;
      g_vpu_flags_we_o      <= 1'b0;
      g_vpu_fflags_o        <= 5'd0;
      g_vpu_vxsat_o         <= 1'b0;
      g_linmem_grow_we_o    <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      g_linmem_grow_lim_o   <= 64'd0;
`endif
      g_trap_req_o.valid           <= 1'b0;
      g_trap_req_o.save_guest_mode <= 1'b0;
      g_trap_req_o.clear_wdt       <= 1'b0;
      g_trap_req_o.set_oob_seen    <= 1'b0;
      g_trap_req_o.set_wdt_seen    <= 1'b0;
      g_trap_req_o.set_ret_seen    <= 1'b0;
      g_trap_req_o.set_last_trap   <= 1'b0;
    end else begin
      logic [1:0] uoc_hit_inc_v;
      logic [7:0] gcstk_inc_v;
      uoc_hit_inc_v = 2'd0;
      gcstk_inc_v   = 8'd0;
      // Single-cycle pulse defaults
      g_ibuf_refill_start_o <= 1'b0;
      g_vrf_clr_lo16_o      <= 1'b0;
`ifdef GOWIN_FPGA_FIT
      fe_vmem_req_v_q       <= 1'b0;
`else
      fe_vmem_req_o.valid   <= 1'b0;
`endif
      g_retire_inc_q        <= 1'b0;
      g_retire_add_q        <= 3'd0;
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

      // Complete 1-cycle synchronous BSRAM return-stack top latch
      if (ret_rd_pend_q) begin
        ret_rd_pend_q <= 1'b0;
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
        gbuf_cnt_q            <= '0;
        uoc_pend_q            <= 1'b0;
        uoc_miss_pend_q       <= 1'b0;
        cold_pipe_live_q      <= 1'b0;
`ifndef GOWIN_FPGA_FIT
        spec_cnt_q            <= '0;
        spec_head_q           <= 1'b0;
        spec_tail_q           <= 1'b0;
        spec_br_gc_rd_pend_q  <= 1'b0;
        sbr_already_retired_q <= 1'b0;
        bt_chk_q              <= 1'b0;
        bt_v_q                <= 32'd0;
        ras_cap_retired_q     <= 1'b0;
        ras_pop_cap_pend_q    <= 1'b0;
        ras_is_pop_cap_q      <= 1'b0;
        pp_ras_pc_q           <= 1'b0;
        prev_uoc_v_q          <= 1'b0;
`else
        cap_is_cbz_q          <= 1'b0;
`endif
        sbr_has_loc_q         <= 1'b0;
        sbr_from_bt_q         <= 1'b0;
        br_loc_v_q            <= 1'b0;
        ret_rd_pend_q         <= 1'b0;
        cur_loc_zero_q        <= 16'd0;
        pred_blk_q            <= 8'd0;
      end
      if (uoc_flush_c) begin
`ifndef GOWIN_FPGA_FIT
        prev_uoc_v_q <= 1'b0;
`endif
        br_loc_v_q   <= 1'b0;
`ifndef GOWIN_FPGA_FIT
        bt_v_q       <= 32'd0;
`endif
      end

      // Direct EX P0/P1 ALU & MEM MUL -> FE NZCV update
      if (mem_mul_nz_i[2] || (ex_nzcv_mask_i != 4'd0)) begin
        nzcv_q <= live_nzcv_c;
      end

`ifndef GOWIN_FPGA_FIT
      // Clear 1-cycle speculative GCStk lookup pending flag (patch performed cleanly in ff_spec_entries!)
      if (spec_br_gc_rd_pend_q) begin
        spec_br_gc_rd_pend_q <= 1'b0;
        if (OPT3_RESCHED_EN && sp_gc_fast_c && spec_gcrd_c.pred_tkn) begin
          gcsp_q <= sp_gc_new_gcsp_c;
        end
      end

      // Authoritative EX-Stage Correct Speculative Guest Branch Resolution + FIFO Pointer Advance!
      if (spec_pop_ok_c || spec_push_any_c) begin
        spec_cnt_q <= spec_cnt_q + {1'b0, spec_push_any_c} - {1'b0, spec_pop_ok_c};
      end
      if (spec_pop_ok_c) begin
        spec_head_q <= ~spec_head_q;
        if (spec_head_c.ret0 != 3'd0) g_retire_add_q <= spec_head_c.ret0;
        if (spec_head_c.is_br_if) begin
          gcstk_inc_v = 8'd1;
          if (!OPT3_RESCHED_EN && spec_head_c.pred_tkn) gcsp_q <= spec_head_c.br_new_gcsp;
        end else if (spec_head_c.is_if) begin
          gcstk_inc_v = 8'd1;
        end
      end
      if (spec_push_any_c) begin
        spec_tail_q <= ~spec_tail_q;
      end
`endif

      if (fe_uop_valid_o && !uop_issued_q) uop_issued_q <= 1'b1;
      if (OPT4_FRAME_EN && !chim_guest_flush_i && !fe_ctrl_enter_c && !fe_ctrl_idle_c) begin
        cur_loc_zero_q <= cur_loc_zero_post_c;
      end

      if (fe_ctrl_enter_c) begin
`ifndef GOWIN_FPGA_FIT
        g_pc_hi_q             <= enter_pc_i[63:32];
`endif
        g_pc_q                <= enter_pc_i[31:0];
        fetch_pc_q            <= enter_pc_i[31:0];
        g_ibuf_err_q          <= 1'b0;
        step_q                <= 4'd0;
        uop_issued_q          <= 1'b0;
        gbuf_cnt_q            <= '0;
        uoc_pend_q            <= 1'b0;
        uoc_miss_pend_q       <= 1'b0;
        cold_pipe_live_q      <= 1'b0;
`ifndef GOWIN_FPGA_FIT
        spec_cnt_q            <= '0;
        spec_head_q           <= 1'b0;
        spec_tail_q           <= 1'b0;
        spec_br_gc_rd_pend_q  <= 1'b0;
        sbr_already_retired_q <= 1'b0;
        bt_chk_q              <= 1'b0;
        ras_cap_retired_q     <= 1'b0;
        ras_pop_cap_pend_q    <= 1'b0;
        ras_is_pop_cap_q      <= 1'b0;
        pp_ras_pc_q           <= 1'b0;
        prev_uoc_v_q          <= 1'b0;
`else
        cap_is_cbz_q          <= 1'b0;
`endif
        sbr_has_loc_q         <= 1'b0;
        sbr_from_bt_q         <= 1'b0;
        br_loc_v_q            <= 1'b0;
        fe_st_q               <= FE_FETCH;
      end else if (fe_ctrl_idle_c) begin
        if (fe_pipe_abort_i && mem_lm_v_q) begin
          tos_ptr_q         <= mem_lm_ckpt_q.tos_ptr;
          rat_cnt_q         <= mem_lm_ckpt_q.rat_cnt;
          cur_loc_zero_q    <= mem_lm_ckpt_q.cur_loc_zero;
          gcsp_q            <= mem_lm_ckpt_q.gcsp;
          call_sp_q         <= mem_lm_ckpt_q.call_sp;
          frame_gcsp_base_q <= mem_lm_ckpt_q.frame_gcsp_base;
          pred_blk_q        <= mem_lm_ckpt_q.pred_blk;
          osp_mem_q         <= mem_lm_ckpt_q.osp_mem;
          vsp_q             <= mem_lm_ckpt_q.vsp;
          ret_rd_pend_q     <= (mem_lm_ckpt_q.call_sp != 4'd0);
        end
        fe_st_q               <= FE_IDLE;
        g_ibuf_err_q          <= 1'b0;
        step_q                <= 4'd0;
        uop_issued_q          <= 1'b0;
        gbuf_cnt_q            <= '0;
        uoc_pend_q            <= 1'b0;
        uoc_miss_pend_q       <= 1'b0;
        cold_pipe_live_q      <= 1'b0;
`ifndef GOWIN_FPGA_FIT
        spec_cnt_q            <= '0;
        spec_head_q           <= 1'b0;
        spec_tail_q           <= 1'b0;
        spec_br_gc_rd_pend_q  <= 1'b0;
        sbr_already_retired_q <= 1'b0;
        bt_chk_q              <= 1'b0;
        ras_cap_retired_q     <= 1'b0;
        ras_pop_cap_pend_q    <= 1'b0;
        ras_is_pop_cap_q      <= 1'b0;
        pp_ras_pc_q           <= 1'b0;
        prev_uoc_v_q          <= 1'b0;
`else
        cap_is_cbz_q          <= 1'b0;
`endif
        sbr_has_loc_q         <= 1'b0;
        sbr_from_bt_q         <= 1'b0;
        br_loc_v_q            <= 1'b0;
      end else if (fe_oob_hit_c) begin
        if (fe_oob_ready_c) begin
          cold_pipe_live_q           <= 1'b0;
`ifndef GOWIN_FPGA_FIT
          ras_cap_retired_q          <= 1'b0;
`endif
          g_trap_req_o.valid         <= 1'b1;
          g_trap_req_o.set_oob_seen  <= 1'b1;
          g_trap_req_o.set_last_trap <= 1'b1;
          g_trap_req_o.last_trap     <= 8'd20;
          g_trap_req_o.epc           <= fe_oob_epc_c;
          g_trap_req_o.cause         <= EXC_CHIM_OOB;
          g_trap_req_o.tval          <= fe_oob_tval_c;
          fe_st_q                    <= FE_IDLE;
        end
      end else unique case (fe_st_q)
        FE_IDLE: ;

        // ---- 1. Exact Guest Macro Boundary: Check IRQ/WDT, Enter Pipelined FE_STREAM, or IBUF ----
        FE_FETCH: begin
          uop_issued_q     <= 1'b0;
          step_q           <= 4'd0;
          imm_fn_ov_q      <= 2'd0;
          cold_pipe_live_q <= 1'b0;
`ifndef GOWIN_FPGA_FIT
          prev_uoc_v_q     <= 1'b0;
`endif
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
            gbuf_cnt_q      <= '0;
            uoc_miss_pend_q <= 1'b0;
            fe_st_q         <= FE_STREAM;
          end else if (ibuf_hit_i) begin
            cur_pc_q           <= g_pc_q;
            g_ibuf_err_q       <= ibuf_hi_err_i;
            g_ibuf_err_lim_q   <= ibuf_hi_err_lim_i;
            g_ibuf_err_cause_q <= ibuf_hi_err_cause_i;
`ifndef GOWIN_FPGA_FIT
            g_ibuf_err_tval_q  <= ibuf_hi_err_tval_i;
`endif
            nano_sent_q        <= 1'b0;
            fe_st_q            <= FE_WAIT_NANO;
          end else begin
            g_ibuf_refill_start_o <= 1'b1;
            g_ibuf_hi_oob_o       <= g_ibuf_hi_oob_c;
            fe_st_q               <= FE_IBUF_WAIT;
          end
        end

        // ---- 1A. Pipelined 4-Entry Sliding FIFO + 3-Guest-Op/2-uop Issue + 2-Deep Speculation! ----
        FE_STREAM: begin
`ifndef GOWIN_FPGA_FIT
          if (g_ex_redir_i) begin
            // Authoritative EX-Stage Guest Branch / RAS Mispredict Recovery (exact checkpoint restore!)
            spec_cnt_q           <= '0;
            spec_head_q          <= 1'b0;
            spec_tail_q          <= 1'b0;
            spec_br_gc_rd_pend_q <= 1'b0;
            gbuf_cnt_q           <= '0;
            pred_blk_q           <= 8'd0;
            if (OPT4_FRAME_EN) cur_loc_zero_q <= spec_head_c.loc_zero;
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
              gcstk_inc_v = 8'd1;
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
              gcstk_inc_v = 8'd1;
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
`else
          if (step_q != 4'd0) begin
`endif
            // Multi-step streamable op (Step 1..N, including streamed variable shifts & seq_cap_pc_w!)
`ifndef GOWIN_FPGA_FIT
            prev_uoc_v_q <= 1'b0;
`endif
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
                gbuf_cnt_q      <= '0;
                uoc_miss_pend_q <= 1'b0;
                step_q          <= 4'd0;
                if (pred_blk_act_c) pred_blk_q <= s_is_greg_bl_c ? 8'd0 : pred_blk_next_c;
              end else begin
                step_q <= step_q + {2'd0, seq_step_inc_w};
              end
            end
          end else if (!fe_stream_irq_ok_c) begin
            // Precise guest macro boundary IRQ/WDT: drain CORE_NPIPE (2-3 cycles) then trap!
`ifndef GOWIN_FPGA_FIT
            prev_uoc_v_q    <= 1'b0;
`endif
            gbuf_cnt_q      <= '0;
            uoc_miss_pend_q <= 1'b0;
            drain_next_st_q <= FE_FETCH;
            fe_st_q         <= FE_PIPE_DRAIN;
          end else if (!nano_active_valid_o || !op0_v_c) begin
            // UOC miss (or inactive pack): wait if spec_active_c; else NON-DRAINING cold UOC fill!
            if (!spec_active_c) begin
              logic [31:0] miss_pc_v;
              miss_pc_v        = in_miss_now_c ? uoc_pend_pc_q : (uoc_miss_pend_q ? uoc_miss_pc_q : g_pc_q);
`ifndef GOWIN_FPGA_FIT
              if (!nano_active_valid_o || prev_uoc_is_trace_q || (miss_pc_v != prev_uoc_next_pc_q)) begin
                prev_uoc_v_q <= 1'b0;
              end
`endif
              gbuf_cnt_q       <= '0;
              uoc_miss_pend_q  <= 1'b0;
              g_pc_q           <= miss_pc_v;
              cur_pc_q         <= miss_pc_v;
              if (!nano_active_valid_o) begin
                drain_next_st_q <= FE_UOC_CHK;
                fe_st_q         <= FE_PIPE_DRAIN;
              end else if (stream_miss_go_c) begin
                // Direct 0-bubble FE_STREAM miss launch (bypasses FE_UOC_CHK when g_pc_q == miss_pc_v!)
                cold_pipe_live_q <= !np_pipe_empty_i;
                if (ibuf_hit_i) begin
                  g_ibuf_err_q       <= ibuf_hi_err_i;
                  g_ibuf_err_lim_q   <= ibuf_hi_err_lim_i;
                  g_ibuf_err_cause_q <= ibuf_hi_err_cause_i;
`ifndef GOWIN_FPGA_FIT
                  g_ibuf_err_tval_q  <= ibuf_hi_err_tval_i;
`endif
                  nano_sent_q        <= nano_early_req_c && nano_guest_req_r_w;
                  cur_from_uoc_q     <= 1'b0;
                  fe_st_q            <= FE_WAIT_NANO;
                end else begin
                  g_ibuf_refill_start_o <= 1'b1;
                  g_ibuf_hi_oob_o       <= g_ibuf_hi_oob_c;
                  fe_st_q               <= FE_IBUF_WAIT;
                end
              end else begin
                // Non-draining cold UOC fill: stall new issue while u_chimera_nano fills UOC (0 FE_PIPE_DRAIN!)
                cold_pipe_live_q <= !np_pipe_empty_i;
                fe_st_q          <= FE_UOC_CHK;
              end
            end
          end else begin
            // ---- Step-0 Sliding Window Execution & FIFO Shift (`op0_v_c == 1`) ----
            // Compact 1-entry UOC patch/trace location latch for queued uncached br/else & trace branches
            if (st0_redir_c || st0_leave_c) begin
              br_loc_v_q <= 1'b0;
            end else if (in0_is_br_loc_c || (OPT5_TRACE_UOC_EN && in_learn_hit_c && !uoc_rd_p2_valid_w && in0_is_trace_br_c)) begin
              br_loc_v_q   <= 1'b1;
              br_loc_pc_q  <= uoc_pend_pc_q[15:0];
              br_loc_idx_q <= uoc_rd_hit_idx_w[UOC_IDX_W_LP-1:0];
              br_loc_way_q <= uoc_rd_hit_way_w;
            end

`ifndef GOWIN_FPGA_FIT
            // Dynamic 2-Wide Pair-Learn + Single-Pass Chained Promotion + Opt 5 Hot-Loop Micro-Trace Learn Tracker
            if (sup_reclaim_c) begin
              prev_uoc_v_q         <= (fo_sup_ir_w[9:7] != SUP_CMP_BR);
              prev_uoc_is_trace_q  <= 1'b0;
              prev_uoc_trace_cbr_q <= 1'b0;
              prev_uoc_next_pc_q   <= uoc_pend_end0_c;
            end else if (in_learn_hit_c && !st0_redir_c && !st0_leave_c) begin
              if (!uoc_rd_p2_valid_w && in0_slot0_learnable_c && !uoc_flush_c && !(sup_wr_en_c && sup_wr_clr_p2_c)) begin
                prev_uoc_v_q         <= 1'b1;
                prev_uoc_is_trace_q  <= 1'b0;
                prev_uoc_trace_cbr_q <= 1'b0;
                prev_uoc_idx_q       <= uoc_rd_hit_idx_w[UOC_IDX_W_LP-1:0];
                prev_uoc_way_q       <= uoc_rd_hit_way_w;
                prev_uoc_next_pc_q   <= uoc_pend_end0_c;
              end else begin
                prev_uoc_v_q <= 1'b0;
              end
            end else if (OPT5_TRACE_UOC_EN && st0_redir_c && !st0_leave_c && !pred_blk_act_c && !uoc_flush_c &&
                         (st0_redir_pc_c != op0_pc_c) && (st0_redir_pc_c != s_next_pc_c) && (
                           (in_learn_hit_c && (gbuf_cnt_q == '0) && !uoc_rd_p2_valid_w && in0_is_trace_br_c) ||
                           ((gbuf_cnt_q != '0) && br_loc_v_q && (op0_pc_c[15:0] == br_loc_pc_q) && op0_is_trace_br_c && !op0_trace_p2_c)
                         )) begin
              prev_uoc_v_q         <= 1'b1;
              prev_uoc_is_trace_q  <= 1'b1;
              prev_uoc_trace_cbr_q <= (gbuf_cnt_q == '0) ? in0_is_trace_cbr_c : op0_is_trace_cbr_c;
              prev_uoc_idx_q       <= (gbuf_cnt_q == '0) ? uoc_rd_hit_idx_w[UOC_IDX_W_LP-1:0] : br_loc_idx_q;
              prev_uoc_way_q       <= (gbuf_cnt_q == '0) ? uoc_rd_hit_way_w : br_loc_way_q;
              prev_uoc_next_pc_q   <= st0_redir_pc_c;
            end else if (st0_redir_c || st0_leave_c ||
                         (in_miss_now_c && (prev_uoc_is_trace_q || (uoc_pend_pc_q != prev_uoc_next_pc_q)))) begin
              prev_uoc_v_q <= 1'b0;
            end
`endif

            // Update Sliding FIFO count (`gbuf0_q` / `gbuf1_q` shift in ff_gbuf_entries!), `fetch_pc_q`, `g_pc_q`!
            if (st0_redir_c) begin
              gbuf_cnt_q      <= '0;
              uoc_miss_pend_q <= 1'b0;
              fetch_pc_q      <= st0_redir_pc_c;
              g_pc_q          <= st0_redir_pc_c;
            end else if (st0_leave_c) begin
              gbuf_cnt_q      <= '0;
              uoc_miss_pend_q <= 1'b0;
            end else begin
`ifdef GOWIN_FPGA_FIT_NOPAIR
              gbuf_cnt_q <= st0_rem_cnt_c[0];
              if (in_hit_c) begin
                fetch_pc_q <= in_end_pc_c;
              end
`else
              // If stalled with 3 ops in mwin (gbuf_cnt==1 && in_cnt==2 && consume==0), clamp to 2 & keep fetch_pc at in1!
              gbuf_cnt_q <= (st0_rem_cnt_c == 3'd3) ? 2'd2 : st0_rem_cnt_c[1:0];
              if (in_hit_c) begin
                fetch_pc_q <= (st0_rem_cnt_c == 3'd3) ? uoc_pend_end0_c : in_end_pc_c;
              end
`endif
              if (in_miss_now_c) begin
                uoc_miss_pend_q <= 1'b1;
                uoc_miss_pc_q   <= uoc_pend_pc_q;
              end
              if (st0_consume_c != 3'd0) g_pc_q <= st0_next_head_c;
            end

            // 2-Op / 3-Op Paired / Folded / Dual-Issue / Predicated-Block / W-MRK Dispatch!
            if (pred_blk_wait_c) begin
              // Wait for live NZCV before evaluating predicated block condition
            end else if (pred_blk_skip_c) begin
              pred_blk_q     <= pred_blk_next_c;
              g_retire_inc_q <= 1'b1;
              if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
`ifndef GOWIN_FPGA_FIT
            end else if (fe_stream_pair_emit_c) begin
              if (fe_pipe_ready_i) begin
                logic [7:0] p_gcsp_v;
                p_gcsp_v = eff_gcsp_c;
                tos_ptr_q        <= pair_tos_post_c;
                rat_cnt_q        <= pair_rat_post_c;
                uoc_hit_inc_v = {1'b0, !op0_c.cold} + {1'b0, !op1_c.cold} +
                                {1'b0, ((iss_cnt_c == 2'd3) && !op2_c.cold)};

                // Update gcsp_q & gcstk_ops_q (W-BR cached br/else + W-MRK block/loop/end + speculative if!)
                if (iss_gc_drop_c != 8'd0) begin
                  p_gcsp_v    = eff_gcsp_c - iss_gc_drop_c;
                  gcstk_inc_v = 8'd1;
                end else if (iss_gc_push_c) begin
                  p_gcsp_v    = eff_gcsp_c + (iss_gc_push2_c ? 8'd2 : 8'd1);
                  gcstk_inc_v = iss_gc_push2_c ? 8'd2 : 8'd1;
                end else if (iss_is_spec_br_c && iss_is_f1_if_c && (!iss_spec_pred_tkn_c || (op1_c.aux32[31:16] != 16'd0))) begin
                  p_gcsp_v    = eff_gcsp_c + 8'd1;
                end
                if (p_gcsp_v != gcsp_q) gcsp_q <= p_gcsp_v;

                if (iss_is_spec_br_c) begin
                  spec_br_gc_rd_pend_q <= iss_is_f1_br_if_c;
                  spec_br_gc_rd_slot_q <= spec_tail_q;
                  spec_gc_osp_q        <= eff_osp_tot_c - {5'd0, iss_f1_pop_c};
                end
                if (pred_blk_act_c)   pred_blk_q <= 8'd0;
                else if (iss_t2_it_c) pred_blk_q <= op1_c.aux32[7:0];
              end
            end else if (fe_stream_spec_br_c) begin
              // Standalone Speculative Guest Conditional Branch, SUP_CMP_BR (+ Opt 5 Trace P1) OR Hardware Guest RAS Return!
              if (fe_pipe_ready_i) begin
                tos_ptr_q        <= s_spec_br_pop1_c                      ? (eff_tos_ptr_c - 3'd1)
                                  : s_trace_cbr_push1_c                   ? (eff_tos_ptr_c + 3'd1) : eff_tos_ptr_c;
                rat_cnt_q        <= s_spec_br_pop1_c                      ? ((eff_rat_cnt_c != 4'd0) ? (eff_rat_cnt_c - 4'd1) : 4'd0)
                                  : s_trace_cbr_push1_c                   ? (eff_rat_cnt_c + 4'd1) : eff_rat_cnt_c;
                uoc_hit_inc_v = {1'b0, !op0_c.cold} + {1'b0, (s_trace_cbr_p1_c && !op1_c.cold)};
                if ((s_is_spec_if_c && (!s_spec_br_pred_tkn_c || (op0_c.aux32[31:16] != 16'd0))) ||
                    (s_sup_cmp_br_c && sup0_cmp_is_if_w && (!s_spec_br_pred_tkn_c || sup0_if_has_else_w))) begin
                  gcsp_q <= gcsp_q + 8'd1;
                end
                spec_br_gc_rd_pend_q <= s_is_spec_br_if_c || (s_sup_cmp_br_c && !sup0_cmp_is_if_w);
                spec_br_gc_rd_slot_q <= spec_tail_q;
                spec_gc_osp_q        <= s_spec_br_pop1_c ? (eff_osp_tot_c - 9'd1) : eff_osp_tot_c;
              end
`endif
            end else if (fe_stream_step0_emit_c) begin
              // Single 1.00 uop/cyc Direct Injection into CORE_NPIPE ID (+ Opt 2 OP_SUPER!)
              if (fe_pipe_ready_i) begin
                if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                if (s_sup_uop_ok_c) begin
                  case (solo_sup0_delta_c)
                    3'sd2:  begin tos_ptr_q <= eff_tos_ptr_c + 3'd2; rat_cnt_q <= eff_rat_cnt_c + 4'd2; end
                    3'sd1:  begin tos_ptr_q <= eff_tos_ptr_c + 3'd1; rat_cnt_q <= eff_rat_cnt_c + 4'd1; end
                    -3'sd1: begin tos_ptr_q <= eff_tos_ptr_c - 3'd1; rat_cnt_q <= (eff_rat_cnt_c >= 4'd1) ? (eff_rat_cnt_c - 4'd1) : 4'd0; end
                    -3'sd2: begin tos_ptr_q <= eff_tos_ptr_c - 3'd2; rat_cnt_q <= (eff_rat_cnt_c >= 4'd2) ? (eff_rat_cnt_c - 4'd2) : 4'd0; end
                    default: begin tos_ptr_q <= eff_tos_ptr_c; rat_cnt_q <= eff_rat_cnt_c; end
                  endcase
                end else if (seq_cap_pc_w) begin
                  cur_pc_q          <= op0_pc_c;
                  cap_mode_q        <= FE_CAP_PC;
`ifndef GOWIN_FPGA_FIT
                  ras_pop_cap_pend_q<= 1'b0;
                  ras_cap_retired_q <= 1'b0;
`endif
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
`ifdef GOWIN_FPGA_FIT
                  cap_is_cbz_q  <= 1'b0;
`endif
                  fe_st_q       <= FE_STREAM_CAP;
                end else if (seq_is_last_w) begin
                  case (seq_stack_delta_w)
                    3'sd1:  begin tos_ptr_q <= eff_tos_ptr_c + 3'd1; rat_cnt_q <= eff_rat_cnt_c + 4'd1; end
                    -3'sd1: begin tos_ptr_q <= eff_tos_ptr_c - 3'd1; rat_cnt_q <= (eff_rat_cnt_c >= 4'd1) ? (eff_rat_cnt_c - 4'd1) : 4'd0; end
                    -3'sd2: begin tos_ptr_q <= eff_tos_ptr_c - 3'd2; rat_cnt_q <= (eff_rat_cnt_c >= 4'd2) ? (eff_rat_cnt_c - 4'd2) : 4'd0; end
                    default: begin tos_ptr_q <= eff_tos_ptr_c; rat_cnt_q <= eff_rat_cnt_c; end
                  endcase
                  if (pred_blk_act_c) pred_blk_q <= s_is_greg_bl_c ? 8'd0 : pred_blk_next_c;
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
`ifndef GOWIN_FPGA_FIT
            end else if (spec_0uop_fire_c) begin
              // Opt 3: Safe speculative 0-uop marker / drop / cached-br (commits ret0 on spec_pop_ok_c!)
              if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
              if (s_is_drop_c) begin
                tos_ptr_q <= tos_ptr_q - 3'd1;
                rat_cnt_q <= rat_cnt_q - 4'd1;
              end else if (s_is_block_c || s_is_loop_c) begin
                gcsp_q      <= gcsp_q + 8'd1;
                gcstk_inc_v = 8'd1;
              end else if (s_is_end_fast_c) begin
                gcsp_q      <= gcsp_q - 8'd1;
                gcstk_inc_v = 8'd1;
              end else if (s_sup_end_full_c) begin
                gcsp_q      <= gcsp_q - {5'd0, op0_sup_mrk_cnt_c};
                gcstk_inc_v = {5'd0, op0_sup_mrk_cnt_c};
              end else if (s_sup_blk_fast_c) begin
                gcsp_q      <= gcsp_q + 8'd2;
                gcstk_inc_v = 8'd2;
              end else if (s_br_cached_ok_c) begin
                gcsp_q      <= gcsp_q - s_br_cached_gdrop_c;
                gcstk_inc_v = 8'd1;
              end else if (s_is_greg_it_c && (op0_c.aux32[3:0] != 4'd0)) begin
                pred_blk_q  <= op0_c.aux32[7:0];
              end
            end else if (spec_active_c) begin
              // Hold non-speculative op cleanly until speculative branch resolves in EX!
            end else if (s_sup_v_c && !emit_use_op1_c && sup0_is_cmp_br_w && !s_sup_fill_c) begin
              // Wait for speculative checkpoint slot to free up for SUP_CMP_BR!
            end else if (s_is_greg_cbz_c) begin
              // Wait for speculative checkpoint slot to free up for compare-zero branch!
`else
            end else if (s_is_greg_cbz_c) begin
              if (fe_pipe_ready_i) begin
                if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                cur_pc_q      <= s_next_pc_c;
                cur_next_pc_q <= greg_br_tgt_c;
                cap_mode_q    <= FE_CAP_SH;
                cap_is_cbz_q  <= 1'b1;
                cap_cbz_inv_q <= op0_c.aux32[11];
                fe_st_q       <= FE_STREAM_CAP;
              end
`endif
            end else if (s_cin_wait_c) begin
              // Hold carry-consumer (ADC/SBC/RRX) in FE_STREAM until live NZCV retires!
            end else if (s_need_rat_spill_c) begin
              // Streamed Stack-RAT spill via CORE_NPIPE (ZERO pipeline drain!)
              if (fe_pipe_ready_i && lm_osp_push_safe_c) begin
                cap_mode_q         <= FE_CAP_SPILL;
`ifndef GOWIN_FPGA_FIT
                ras_pop_cap_pend_q <= 1'b0;
`endif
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
                if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                g_retire_inc_q <= 1'b1;
              end else if (s_is_block_c || s_is_loop_c) begin
                if (lm_gc_push_safe_c) begin
                  gcsp_q         <= gcsp_q + 8'd1;
                  gcstk_inc_v = 8'd1;
                  if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                  g_retire_inc_q <= 1'b1;
                end
              end else if (s_is_if_c) begin
                if (!tos_wait_c && (!s_if_push_gc_c || lm_gc_push_safe_c)) begin
                  tos_ptr_q      <= tos_ptr_q - 3'd1;
                  rat_cnt_q      <= rat_cnt_q - 4'd1;
                  if (s_if_push_gc_c) gcsp_q <= gcsp_q + 8'd1;
                  gcstk_inc_v = 8'd1;
                  if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                  g_retire_inc_q <= 1'b1;
                end
              end else if (s_is_end_fast_c) begin
                gcsp_q         <= gcsp_q - 8'd1;
                gcstk_inc_v = 8'd1;
                if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                g_retire_inc_q <= 1'b1;
              end else if (s_sup_mrk_end_c) begin
                // Opt 2: Multi-End Run (`SUP_MRK_RUN`, 2..7 consecutive structured ends in 1 cycle!)
                if (s_sup_end_full_c) begin
                  gcsp_q         <= gcsp_q - {5'd0, op0_sup_mrk_cnt_c};
                  gcstk_inc_v = {5'd0, op0_sup_mrk_cnt_c};
                  g_retire_add_q <= op0_sup_mrk_cnt_c;
                end else begin
                  gcsp_q         <= frame_gcsp_base_q;
                  gcstk_inc_v = s_gc_avail_c;
                  g_retire_add_q <= s_gc_avail_c[2:0];
                end
                if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
              end else if (s_sup_mrk_blk_c) begin
                // Opt 2: Exact 2-Block Push (`SUP_BLK2`, dual-bank even/odd gcstk_mem, 0 lazy misses / 0 fake mispredicts!)
                if (lm_gc_push_safe_c) begin
                  if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                  if (s_sup_blk_fast_c) begin
                    gcsp_q         <= gcsp_q + 8'd2;
                    gcstk_inc_v = 8'd2;
                    g_retire_add_q <= 3'd2;
                  end else begin
                    cur_pc_q       <= op0_pc_c;
                    cur_from_uoc_q <= 1'b1;
                    cf_rd_is_if_q  <= 1'b0;
                    g_wb_adr_q     <= s_cf_adr_c[31:0];
                    g_wb_wrap_q    <= s_cf_adr_c[32] || s_coff_oob_c;
                    g_wb_sent_q    <= 1'b0;
                    fe_st_q        <= FE_CF_RD;
                  end
                end
              end else if (s_br_cached_ok_c) begin
                // 1-Cycle Cached Structured `br`/`else` (ZERO FE_STREAM_BR bubble!)
                gcsp_q         <= gcsp_q - s_br_cached_gdrop_c;
                gcstk_inc_v = 8'd1;
                if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                g_retire_inc_q <= 1'b1;
              end else if (s_is_ret_fast_c) begin
                // 1-cycle streamed function return (0 linmem stall via exact return-stack checkpoint rollback!)
                if (s_ret_no_osp_c || !linmem_inflight_c) begin
                  call_sp_q         <= call_sp_q - 4'd1;
                  vsp_q             <= ret_vsp_c;
                  if (ret_vloc_own_c != 16'd0) begin
                    g_vrf_clr_lo16_o <= 1'b1;
                    g_vrf_clr_mask_o <= ret_vloc_own_c;
                  end
                  cur_loc_zero_q    <= (OPT4_FRAME_EN && (call_sp_q >= 4'd2) && (call_sp_q <= 4'd5))
                                     ? locz_stk_q[call_sp_q[1:0] - 2'd2] : 16'd0;
                  ret_rd_pend_q     <= (call_sp_q >= 4'd2);
                  gcsp_q            <= frame_gcsp_base_q;
                  frame_gcsp_base_q <= {1'b0, ret_top_c[22:16]};
                  gcstk_inc_v = 8'd1;
                  if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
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
                    cur_next_pc_q <= ret_rpc_c;
                    fe_st_q       <= FE_STREAM_UNW;
                  end
                end
              end else if (s_is_else_c) begin
                if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                cur_pc_q        <= op0_pc_c;
                gc_br_is_else_q <= 1'b1;
                gc_br_depth_q   <= 8'd0;
                sbr_has_loc_q   <= sbr_loc_hit_c;
                sbr_uoc_idx_q   <= sbr_loc_idx_c;
                sbr_uoc_way_q   <= sbr_loc_way_c;
                sbr_from_bt_q   <= 1'b0;
                fe_st_q         <= FE_STREAM_BR;
              end else if (s_is_br_c) begin
                if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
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
                  if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                  cur_pc_q <= op0_pc_c;
                  if (live_tos32_c != 32'd0) begin
                    gc_br_is_else_q <= 1'b0;
                    gc_br_depth_q   <= op0_c.ir[27:20];
                    sbr_has_loc_q   <= 1'b0;
                    sbr_from_bt_q   <= 1'b0;
                    fe_st_q         <= FE_STREAM_BR;
                  end else begin
                    gcstk_inc_v = 8'd1;
                    g_retire_inc_q <= 1'b1;
                  end
                end
              end else if (s_is_br_tbl_c) begin
                if (!tos_wait_c) begin
                  if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                  if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                  cur_pc_q          <= op0_pc_c;
                  cur_const_q[31:0] <= live_tos32_c;
                  gcall_phase_q     <= 1'b0;
`ifndef GOWIN_FPGA_FIT
                  bt_ridx_q     <= bt_ridx_c;
                  bt_chk_q      <= 1'b1;
`endif
                  g_wb_adr_q    <= s_cf_adr_c[31:0];
                  g_wb_wrap_q   <= s_cf_adr_c[32] || s_coff_oob_c;
                  g_wb_sent_q   <= 1'b0;
                  fe_st_q       <= FE_STREAM_BRTBL;
                end
              end else if (s_is_call_c) begin
                if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                cur_pc_q        <= op0_pc_c;
                gcall_is_ind_q  <= 1'b0;
                gcall_phase_q   <= 1'b0;
                gcall_fidx_q    <= op0_c.aux32[6:0];
                gcall_ret_off_q <= s_next_pc_c[15:0] - chim_code_base_i[15:0];
                fe_st_q         <= FE_STREAM_CALL_RD;
              end else if (s_is_call_ind_c) begin
                if (!tos_wait_c) begin
                  if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                  if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                  cur_pc_q         <= op0_pc_c;
                  gcall_is_ind_q   <= 1'b1;
                  gcall_phase_q    <= 1'b0;
                  gcall_exp_type_q  <= op0_c.aux32[7:0];
                  cur_const_q[31:0] <= live_tos32_c;
                  gcall_ret_off_q   <= s_next_pc_c[15:0] - chim_code_base_i[15:0];
                  fe_st_q          <= FE_STREAM_CALL_RD;
                end
              end else if (s_is_greg_b_c) begin
                if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                g_retire_inc_q <= 1'b1;
                if (pred_blk_act_c) pred_blk_q <= 8'd0;
              end else if (s_is_greg_bcc_c) begin
                if (!nzcv_wait_c) begin
                  if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                  g_retire_inc_q <= 1'b1;
                  if (pred_blk_act_c) pred_blk_q <= 8'd0;
                end
              end else if (s_is_greg_it_c) begin
                if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                if (op0_c.aux32[3:0] != 4'd0) pred_blk_q <= op0_c.aux32[7:0];
                g_retire_inc_q <= 1'b1;
              end else if (s_is_pp_c) begin
                logic [15:0] pm16_v;
                logic [4:0]  ppc_v, base_v;
                logic        is_push_v, is_db_v, wb_v;
                if (s_sub_c == 5'd3) begin
                  is_push_v = op0_c.ir[20];
                  is_db_v   = !op0_c.ir[25] && op0_c.ir[20];
                  base_v    = op0_c.ir[25] ? {2'd0, op0_c.aux32[10:8]} : 5'd13;
                  pm16_v    = op0_c.ir[25] ? {8'd0, op0_c.aux32[7:0]}
                            : op0_c.ir[20] ? {1'b0, op0_c.aux32[8], 6'd0, op0_c.aux32[7:0]}
                                           : {op0_c.aux32[8], 7'd0, op0_c.aux32[7:0]};
                  wb_v      = !(op0_c.ir[25] && !op0_c.ir[20] && pm16_v[base_v[3:0]]);
                end else begin // 32-bit block transfer (c0_sub == 5'd10, !hw0[6])
                  is_push_v = !op0_c.aux32[4];
                  is_db_v   = op0_c.aux32[8];
                  base_v    = {1'b0, op0_c.aux32[3:0]};
                  pm16_v    = op0_c.aux32[31:16];
                  wb_v      = op0_c.aux32[5] && !(!is_push_v && pm16_v[base_v[3:0]]);
                end
                ppc_v = {4'd0, pm16_v[0]}  + {4'd0, pm16_v[1]}  + {4'd0, pm16_v[2]}  + {4'd0, pm16_v[3]}  +
                        {4'd0, pm16_v[4]}  + {4'd0, pm16_v[5]}  + {4'd0, pm16_v[6]}  + {4'd0, pm16_v[7]}  +
                        {4'd0, pm16_v[8]}  + {4'd0, pm16_v[9]}  + {4'd0, pm16_v[10]} + {4'd0, pm16_v[11]} +
                        {4'd0, pm16_v[12]} + {4'd0, pm16_v[13]} + {4'd0, pm16_v[14]} + {4'd0, pm16_v[15]};
                if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
                cur_pc_q      <= op0_pc_c;
                cur_next_pc_q <= s_next_pc_c;
                pp_is_push_q  <= is_push_v;
                pp_is_db_q    <= is_db_v;
                pp_wb_en_q    <= wb_v;
                pp_base_reg_q <= base_v;
                pp_mask_q     <= pm16_v;
                pp_rem_mask_q <= pm16_v;
                pp_cnt_q      <= ppc_v;
                pp_k_q        <= 4'd0;
                pp_did_init_q <= !is_db_v && !pm16_v[base_v[3:0]];
                pp_did_chk_q  <= 1'b0;
                pp_did_pc_q   <= 1'b0;
`ifndef GOWIN_FPGA_FIT
                pp_ras_pc_q   <= 1'b0;
`endif
                fe_st_q       <= FE_STREAM_PP;
              end
            end else begin
              // Complex / Non-streamable UOC hit -> latch descriptor & drain CORE_NPIPE -> FE_DISPATCH!
              if (!op0_c.cold) uoc_hit_inc_v = 2'd1;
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
`ifndef GOWIN_FPGA_FIT
            if (bt_we_c) begin
              bt_v_q[bt_wi_c] <= 1'b1;
            end
`endif
            if (!sbr_already_retired_q) begin
              gcstk_inc_v = 8'd1;
              g_retire_inc_q <= 1'b1;
            end
`ifndef GOWIN_FPGA_FIT
            sbr_already_retired_q <= 1'b0;
`endif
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
            gbuf_cnt_q      <= '0;
            uoc_miss_pend_q <= 1'b0;
            fe_st_q         <= FE_STREAM;
          end else if (sbr_fn_ret_c) begin
            call_sp_q         <= call_sp_q - 4'd1;
            vsp_q             <= ret_vsp_c;
            if (ret_vloc_own_c != 16'd0) begin
              g_vrf_clr_lo16_o <= 1'b1;
              g_vrf_clr_mask_o <= ret_vloc_own_c;
            end
            cur_loc_zero_q    <= (OPT4_FRAME_EN && (call_sp_q >= 4'd2) && (call_sp_q <= 4'd5))
                               ? locz_stk_q[call_sp_q[1:0] - 2'd2] : 16'd0;
            ret_rd_pend_q     <= (call_sp_q >= 4'd2);
            gcsp_q            <= frame_gcsp_base_q;
            frame_gcsp_base_q <= {1'b0, ret_top_c[22:16]};
            if (!sbr_already_retired_q) begin
              gcstk_inc_v = 8'd1;
              g_retire_inc_q <= 1'b1;
            end
`ifndef GOWIN_FPGA_FIT
            sbr_already_retired_q <= 1'b0;
`endif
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
              gbuf_cnt_q      <= '0;
              uoc_miss_pend_q <= 1'b0;
              fe_st_q         <= FE_STREAM;
            end else begin
              unw_tgt_osp_q <= ret_osp_c;
              unw_keep_q    <= 1'b1;
              cur_next_pc_q <= ret_rpc_c;
              fe_st_q       <= FE_STREAM_UNW;
            end
          end else if (!gc_br_is_else_q && (gc_br_depth_q < sbr_avail_c)) begin
            gcsp_q <= gcstk_rd_q[35] ? (sbr_idx_c + 8'd1) : sbr_idx_c;
            if (!sbr_already_retired_q) begin
              gcstk_inc_v = 8'd1;
              g_retire_inc_q <= 1'b1;
            end
`ifndef GOWIN_FPGA_FIT
            sbr_already_retired_q <= 1'b0;
`endif
            unw_tgt_osp_q  <= sbr_tgt_osp_c;
            unw_keep_q     <= 1'b1;
            cur_next_pc_q  <= sbr_tgt_pc_c;
            fe_st_q        <= FE_STREAM_UNW;
          end else begin
            // Exclusively top-level function exit (`call_sp_q == 0`) -> drain & emit EXC_CHIM_GUEST_RET!
            cur_ir_q              <= {17'd0, 3'd4, 5'd0, OP_CUSTOM0};
            cur_from_uoc_q        <= 1'b1;
`ifndef GOWIN_FPGA_FIT
            ras_cap_retired_q     <= sbr_already_retired_q;
            sbr_already_retired_q <= 1'b0;
`endif
            drain_next_st_q       <= FE_DISPATCH;
            fe_st_q               <= FE_PIPE_DRAIN;
          end
        end

        // ---- 1D. Streamed Block-Transfer (`PUSH/POP/STMIA/LDMIA`) + Hardware Guest RAS POP {pc}! ----
        FE_STREAM_PP: begin
          if (pp_cnt_q == 5'd0) begin
            g_retire_inc_q  <= 1'b1;
            g_pc_q          <= cur_next_pc_q;
            fetch_pc_q      <= cur_next_pc_q;
            gbuf_cnt_q      <= '0;
            uoc_miss_pend_q <= 1'b0;
            if (pred_blk_act_c) pred_blk_q <= pred_blk_next_c;
            fe_st_q         <= FE_STREAM;
          end else if (fe_pipe_ready_i) begin
            if (!pp_did_init_q) begin
              pp_did_init_q <= 1'b1;
            end else if (!pp_did_chk_q) begin
              pp_did_chk_q  <= 1'b1;
            end else if (spp_has_more_c) begin
              pp_rem_mask_q <= spp_after_mask_c;
              pp_k_q        <= pp_k_q + 4'd1;
              if (spp_is_pc_pop_c) begin
                pp_did_pc_q <= 1'b1;
`ifndef GOWIN_FPGA_FIT
                if (spp_pc_use_ras_c) pp_ras_pc_q <= 1'b1;
`endif
              end
              if ((spp_after_mask_c == 16'd0) && !spp_need_wb_c) begin
                if (spp_is_pc_pop_c) begin
                  cap_mode_q         <= FE_CAP_PC;
`ifndef GOWIN_FPGA_FIT
                  ras_pop_cap_pend_q <= 1'b0;
                  ras_cap_retired_q  <= 1'b0;
`endif
                  fe_st_q            <= FE_STREAM_CAP;
                end else begin
                  g_pc_q          <= cur_next_pc_q;
                  fetch_pc_q      <= cur_next_pc_q;
                  gbuf_cnt_q      <= '0;
                  uoc_miss_pend_q <= 1'b0;
                  if (pred_blk_act_c) pred_blk_q <= pred_blk_next_c;
                  fe_st_q         <= FE_STREAM;
                end
              end
`ifndef GOWIN_FPGA_FIT
            end else if (pp_ras_pc_q) begin
              // Hardware Guest RAS POP/POP.W {..., pc}: P0 GBR_RAS + P1 SP wb emitted!
              pp_ras_pc_q     <= 1'b0;
              g_pc_q          <= bpu_g_ras_top_i;
              fetch_pc_q      <= bpu_g_ras_top_i;
              gbuf_cnt_q      <= '0;
              uoc_miss_pend_q <= 1'b0;
              if (pred_blk_act_c) pred_blk_q <= 8'd0;
              fe_st_q         <= FE_STREAM;
`endif
            end else begin
              if (pp_did_pc_q) begin
                cap_mode_q         <= FE_CAP_PC;
`ifndef GOWIN_FPGA_FIT
                ras_pop_cap_pend_q <= 1'b0;
                ras_cap_retired_q  <= 1'b0;
`endif
                fe_st_q            <= FE_STREAM_CAP;
              end else begin
                g_pc_q          <= cur_next_pc_q;
                fetch_pc_q      <= cur_next_pc_q;
                gbuf_cnt_q      <= '0;
                uoc_miss_pend_q <= 1'b0;
                if (pred_blk_act_c) pred_blk_q <= pred_blk_next_c;
                fe_st_q         <= FE_STREAM;
              end
            end
          end
        end

        // ---- 1E. Streamed Pure-FF Pipe Capture (`FE_CAP_PC`, `FE_CAP_SH`, `FE_CAP_SPILL`) ----
        FE_STREAM_CAP: begin
`ifndef GOWIN_FPGA_FIT
          if (ras_pop_cap_pend_q) begin
            if (fe_pipe_ready_i) ras_pop_cap_pend_q <= 1'b0;
          end else if (pipe_cap_v_i && (pipe_cap_kind_i == cap_mode_q)) begin
`else
          if (pipe_cap_v_i && (pipe_cap_kind_i == cap_mode_q)) begin
`endif
            unique case (cap_mode_q)
              FE_CAP_PC: begin
                if (cap_is_sent_c) begin
                  tos_act_q       <= 4'd6;
                  drain_next_st_q <= FE_TOS_RD;
                  fe_st_q         <= FE_PIPE_DRAIN;
                end else begin
                  g_pc_q            <= cap_next_pc_c;
                  fetch_pc_q        <= cap_next_pc_c;
                  gbuf_cnt_q        <= '0;
                  uoc_miss_pend_q   <= 1'b0;
                  if (pred_blk_act_c) pred_blk_q <= 8'd0;
                  if (!ras_cap_retired_q) g_retire_inc_q <= 1'b1;
`ifndef GOWIN_FPGA_FIT
                  ras_cap_retired_q <= 1'b0;
`endif
                  fe_st_q           <= FE_STREAM;
                end
              end
              FE_CAP_SH: begin
`ifdef GOWIN_FPGA_FIT
                if (cap_is_cbz_q) begin
                  logic [31:0] cbz_pc_v;
                  cbz_pc_v        = ((pipe_cap_data_i[31:0] == 32'd0) ^ cap_cbz_inv_q) ? cur_next_pc_q : cur_pc_q;
                  cap_is_cbz_q    <= 1'b0;
                  g_pc_q          <= cbz_pc_v;
                  fetch_pc_q      <= cbz_pc_v;
                  gbuf_cnt_q      <= '0;
                  uoc_miss_pend_q <= 1'b0;
                  g_retire_inc_q  <= 1'b1;
                  fe_st_q         <= FE_STREAM;
                end else begin
                  sh_amt_q <= pipe_cap_data_i[7:0];
                  fe_st_q  <= FE_STREAM;
                end
`else
                sh_amt_q <= pipe_cap_data_i[7:0];
                fe_st_q  <= FE_STREAM;
`endif
              end
              FE_CAP_SPILL: begin
                if (osp_mem_q < 9'd255) osp_mem_q <= osp_mem_q + 9'd1;
                rat_cnt_q       <= rat_cnt_q - 4'd1;
                gbuf_cnt_q      <= '0;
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
            if ((cur_const_q[31:0] >= {16'd0, itbl_len_q}) || !itbl_rd_q[15] || (itbl_rd_q[14:7] != gcall_exp_type_q)) begin
              gcall_vloc_trap_q <= 1'b0;
              drain_next_st_q   <= FE_GCALL_RD;
              fe_st_q           <= FE_PIPE_DRAIN;
            end else begin
              gcall_fidx_q  <= itbl_rd_q[6:0];
              gcall_phase_q <= 1'b1;
            end
          end else if (!linmem_call_wait_c) begin
            if (!ftbl_rd_q[45] || (call_sp_q >= 4'd13) || (osp_total_c < {4'd0, ftbl_rd_q[28:24]}) || cs_vloc_conflict_c) begin
              gcall_vloc_trap_q <= ftbl_rd_q[45] && (call_sp_q < 4'd13) &&
                                   (osp_total_c >= {4'd0, ftbl_rd_q[28:24]}) && cs_vloc_conflict_c;
              drain_next_st_q   <= FE_GCALL_RD;
              fe_st_q           <= FE_PIPE_DRAIN;
            end else begin
              logic [31:0] sc_tgt_pc_v;
              logic [15:0] cs_vloc_clr_v;
              sc_tgt_pc_v          = chim_code_base_i[31:0] + {8'd0, ftbl_rd_q[23:0]};
              cs_vloc_clr_v        = cs_init_locz_c & chim_vloc_mask_i[15:0];
              ret_rd_pend_q        <= 1'b0;
              cs_n_params_q        <= ftbl_rd_q[28:24];
              cs_n_locals_q        <= cs_use_lazy_z_c ? {1'b0, ftbl_rd_q[28:24]} : ftbl_rd_q[34:29];
              cur_next_pc_q        <= sc_tgt_pc_v;
              gcstk_inc_v = 8'd1;
              g_retire_inc_q       <= 1'b1;
              if ((ftbl_rd_q[28:24] == 5'd0) && ((ftbl_rd_q[34:29] == 6'd0) || cs_use_lazy_z_c)) begin
                if (cs_vloc_clr_v != 16'd0) begin
                  g_vrf_clr_lo16_o <= 1'b1;
                  g_vrf_clr_mask_o <= cs_vloc_clr_v;
                end
                call_sp_q         <= call_sp_q + 4'd1;
                cur_loc_zero_q    <= cs_use_lazy_z_c ? cs_init_locz_c : 16'd0;
                frame_gcsp_base_q <= gcsp_q;
                g_pc_q            <= sc_tgt_pc_v;
                fetch_pc_q        <= sc_tgt_pc_v;
                gbuf_cnt_q        <= '0;
                uoc_miss_pend_q   <= 1'b0;
                fe_st_q           <= FE_STREAM;
              end else begin
                cs_vloc_clr_mask_q <= cs_vloc_clr_v;
                cs_pend_locz_q <= cs_use_lazy_z_c ? cs_init_locz_c : 16'd0;
                cs_phase_q     <= (ftbl_rd_q[28:24] != 5'd0) ? 2'd0 : 2'd1;
                cs_idx_q       <= (ftbl_rd_q[28:24] != 5'd0) ? {1'b0, ftbl_rd_q[28:24]} : 6'd0;
                fe_st_q        <= FE_STREAM_CALL_SETUP;
              end
            end
          end
        end

        FE_STREAM_CALL_SETUP: begin
          if ((cs_phase_q == 2'd0) && (cs_idx_q != 6'd0) && (rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0)) begin
            rat_fill_rd_q <= 1'b1;
            rat_ret_st_q  <= FE_STREAM_CALL_SETUP;
            fe_st_q       <= FE_STREAM_RAT_FILL;
          end else if (cs_done_now_c) begin
            if ((cs_phase_q == 2'd0) && (cs_idx_q != 6'd0)) begin
              if (cs_p0_2param_c) begin
                tos_ptr_q <= tos_ptr_q - 3'd2;
                rat_cnt_q <= rat_cnt_q - 4'd2;
              end else if (rat_cnt_q != 4'd0) begin
                tos_ptr_q <= tos_ptr_q - 3'd1;
                rat_cnt_q <= rat_cnt_q - 4'd1;
              end
            end
            if (cs_vloc_clr_mask_q != 16'd0) begin
              g_vrf_clr_lo16_o <= 1'b1;
              g_vrf_clr_mask_o <= cs_vloc_clr_mask_q;
            end
            call_sp_q         <= call_sp_q + 4'd1;
            cur_loc_zero_q    <= OPT4_FRAME_EN ? cs_pend_locz_q : 16'd0;
            frame_gcsp_base_q <= gcsp_q;
            g_pc_q            <= cur_next_pc_q;
            fetch_pc_q        <= cur_next_pc_q;
            gbuf_cnt_q        <= '0;
            uoc_miss_pend_q   <= 1'b0;
            fe_st_q           <= FE_STREAM;
          end else if (fe_pipe_ready_i) begin
            if ((cs_phase_q == 2'd0) && (cs_idx_q != 6'd0)) begin
              if (cs_p0_2param_c) begin
                tos_ptr_q <= tos_ptr_q - 3'd2;
                rat_cnt_q <= rat_cnt_q - 4'd2;
                if (cs_idx_q == 6'd2) begin
                  cs_phase_q <= 2'd1;
                  cs_idx_q   <= {1'b0, cs_n_params_q};
                end else begin
                  cs_idx_q <= cs_idx_q - 6'd2;
                end
              end else if (cs_p0_1p1z_c) begin
                if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                cs_phase_q <= 2'd1;
                cs_idx_q   <= {1'b0, cs_n_params_q} + 6'd1;
              end else begin
                if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                if (cs_idx_q == 6'd1) begin
                  cs_phase_q <= 2'd1;
                  cs_idx_q   <= {1'b0, cs_n_params_q};
                end else begin
                  cs_idx_q <= cs_idx_q - 6'd1;
                end
              end
            end else if (cs_p1_zero_c) begin
              cs_idx_q <= cs_idx_q + (cs_p1_z2_ok_c ? 6'd2 : 6'd1);
            end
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
            g_pc_q          <= cur_next_pc_q;
            fetch_pc_q      <= cur_next_pc_q;
            gbuf_cnt_q      <= '0;
            uoc_miss_pend_q <= 1'b0;
            fe_st_q         <= FE_STREAM;
          end else if (!sunw_need_uop_c) begin
            rat_cnt_q       <= sunw_keep4_c + 4'd1;
            g_pc_q          <= cur_next_pc_q;
            fetch_pc_q      <= cur_next_pc_q;
            gbuf_cnt_q      <= '0;
            uoc_miss_pend_q <= 1'b0;
            fe_st_q         <= FE_STREAM;
          end else if (fe_pipe_ready_i) begin
            tos_ptr_q       <= sunw_dst_p_c;
            rat_cnt_q       <= sunw_keep4_c + 4'd1;
            g_pc_q          <= cur_next_pc_q;
            fetch_pc_q      <= cur_next_pc_q;
            gbuf_cnt_q      <= '0;
            uoc_miss_pend_q <= 1'b0;
            fe_st_q         <= FE_STREAM;
          end
        end

        FE_STREAM_RAT_FILL: begin
          if (rat_fill_rd_q && fe_pipe_ready_i) begin
            rat_fill_rd_q   <= 1'b0;
            osp_mem_q       <= osp_mem_q - 9'd1;
            rat_cnt_q       <= rat_cnt_q + 4'd1;
            gbuf_cnt_q      <= '0;
            uoc_miss_pend_q <= 1'b0;
            fetch_pc_q      <= stream_pc_q;
            fe_st_q         <= rat_ret_st_q;
          end
        end

        FE_STREAM_BRTBL: begin
`ifndef GOWIN_FPGA_FIT
          if (bt_chk_q) begin
            bt_chk_q <= 1'b0;
            if (bt_hit_ok_c) begin
              gcsp_q          <= gcsp_q - bt_gdrop_c;
              gcstk_inc_v = 8'd1;
              g_retire_inc_q  <= 1'b1;
              g_pc_q          <= bt_tgt_pc_c;
              fetch_pc_q      <= bt_tgt_pc_c;
              gbuf_cnt_q      <= '0;
              uoc_miss_pend_q <= 1'b0;
              fe_st_q         <= FE_STREAM;
            end
          end else
`endif
          if (!g_wb_sent_q) begin
            if (g_wb_gnt_i) g_wb_sent_q <= 1'b1;
          end else if (g_wb_ack_i || g_wb_err_i) begin
            g_wb_sent_q <= 1'b0;
            if (g_wb_err_i) begin
              g_trap_req_o.valid <= 1'b1; g_trap_req_o.epc <= {g_pc_hi_q, cur_pc_q};
              g_trap_req_o.cause <= {60'd0, g_wb_err_cause_i}; g_trap_req_o.tval <= {chim_cf_base_i[63:32], g_wb_adr_q};
              fe_st_q <= FE_IDLE;
            end else if (!gcall_phase_q) begin
              if (cur_const_q[31:0] >= {16'd0, g_wb_dat_i[39:24]}) begin
                gc_br_is_else_q <= 1'b0;
                gc_br_depth_q   <= g_wb_dat_i[47:40];
                sbr_has_loc_q   <= 1'b0;
                sbr_from_bt_q   <= 1'b1;
                fe_st_q         <= FE_STREAM_BR;
              end else begin
                logic [33:0] bt_sum_v;
                bt_sum_v      = {2'd0, chim_cf_base_i[31:0]} + {10'd0, g_wb_dat_i[23:0]} + {2'd0, cur_const_q[31:0]};
                g_wb_wrap_q   <= |bt_sum_v[33:32];
                g_wb_adr_q    <= bt_sum_v[31:0];
                gcall_phase_q <= 1'b1;
              end
            end else begin
`ifdef GOWIN_FPGA_FIT
              gc_br_is_else_q <= 1'b0;
              gc_br_depth_q   <= g_wb_dat_i[{g_wb_adr_q[2:0], 3'b000} +: 8];
`else
              /* verilator lint_off UNUSEDSIGNAL */
              logic [63:0] sbsh_v;
              /* verilator lint_on UNUSEDSIGNAL */
              sbsh_v          = g_wb_dat_i >> {g_wb_adr_q[2:0], 3'b000};
              gc_br_is_else_q <= 1'b0;
              gc_br_depth_q   <= sbsh_v[7:0];
`endif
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
            cur_pc_q           <= g_pc_q;
            g_ibuf_err_q       <= ibuf_hi_err_i;
            g_ibuf_err_lim_q   <= ibuf_hi_err_lim_i;
            g_ibuf_err_cause_q <= ibuf_hi_err_cause_i;
`ifndef GOWIN_FPGA_FIT
            g_ibuf_err_tval_q  <= ibuf_hi_err_tval_i;
`endif
            nano_sent_q        <= nano_early_req_c && nano_guest_req_r_w;
            cur_from_uoc_q     <= 1'b0;
            fe_st_q            <= FE_WAIT_NANO;
          end else begin
            g_ibuf_refill_start_o <= 1'b1;
            g_ibuf_hi_oob_o       <= g_ibuf_hi_oob_c;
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
                g_trap_req_o.cause <= {60'd0, ibuf_refill_cause_i};
                g_trap_req_o.tval  <= ibuf_refill_tval_i;
                fe_st_q            <= FE_IDLE;
              end
            end else begin
              cur_pc_q           <= g_pc_q;
              g_ibuf_err_q       <= ibuf_hi_err_i;
              g_ibuf_err_lim_q   <= ibuf_hi_err_lim_i;
              g_ibuf_err_cause_q <= ibuf_hi_err_cause_i;
`ifndef GOWIN_FPGA_FIT
              g_ibuf_err_tval_q  <= ibuf_hi_err_tval_i;
`endif
              nano_sent_q        <= nano_early_req_c && nano_guest_req_r_w;
              cur_from_uoc_q     <= 1'b0;
              fe_st_q            <= FE_WAIT_NANO;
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
`ifndef GOWIN_FPGA_FIT
              prev_uoc_v_q <= 1'b0;
`endif
              // Pure guest NOP: still check deferred IBUF boundary fault if multi-byte!
              if (g_ibuf_err_q &&
                  (({1'b0, cur_pc_q[2:0]} + ((nano_emit_glen_w == 4'd0) ? 4'd1 : nano_emit_glen_w)) > g_ibuf_err_lim_q)) begin
                if (cold_pipe_live_q && !np_pipe_empty_i) begin
                  drain_next_st_q <= FE_FETCH;
                  fe_st_q         <= FE_PIPE_DRAIN;
                end else begin
                  cold_pipe_live_q   <= 1'b0;
                  g_trap_req_o.valid <= 1'b1;
                  g_trap_req_o.epc   <= {g_pc_hi_q, cur_pc_q};
                  g_trap_req_o.cause <= {60'd0, g_ibuf_err_cause_q};
                  g_trap_req_o.tval  <= g_ibuf_err_tval_q;
                  fe_st_q            <= FE_IDLE;
                end
              end else begin
                // Pure guest NOP (stay in FE_STREAM if non-draining cold pipe is live!)
                g_pc_q         <= nano_emit_next_gpc_w[31:0];
                fetch_pc_q     <= nano_emit_next_gpc_w[31:0];
                g_retire_inc_q <= 1'b1;
                if (cold_pipe_live_q && !np_pipe_empty_i && BSRAM_UOC_EN && nano_active_valid_o) begin
                  gbuf_cnt_q      <= '0;
                  uoc_miss_pend_q <= 1'b0;
                  cold_pipe_live_q<= 1'b0;
                  fe_st_q         <= FE_STREAM;
                end else begin
                  cold_pipe_live_q <= 1'b0;
                  fe_st_q          <= FE_FETCH;
                end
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
          if (!uoc_scrub_busy_w && !disp_cold_stream_c) begin
`ifndef GOWIN_FPGA_FIT
            prev_uoc_v_q <= 1'b0;
`endif
          end
          if (disp_hi_fault_c) begin
`ifndef GOWIN_FPGA_FIT
            prev_uoc_v_q <= 1'b0;
`endif
            // Guest instruction actually spans past deferred IBUF page/PMP fault boundary!
            if (cold_pipe_live_q && !np_pipe_empty_i) begin
              drain_next_st_q <= FE_FETCH;
              fe_st_q         <= FE_PIPE_DRAIN;
            end else begin
              cold_pipe_live_q   <= 1'b0;
              g_trap_req_o.valid <= 1'b1;
              g_trap_req_o.epc   <= {g_pc_hi_q, cur_pc_q};
              g_trap_req_o.cause <= {60'd0, g_ibuf_err_cause_q};
              g_trap_req_o.tval  <= g_ibuf_err_tval_q;
              fe_st_q            <= FE_IDLE;
            end
          end else if (uoc_scrub_busy_w) begin
            // Hold until UOC scrub finishes so uoc_wr_en_c & disp_cold_stream_c always succeed!
          end else if (disp_cold_stream_c) begin
            // Non-draining cold fill -> direct enqueue into gbuf0_q (in ff_gbuf_entries!) & jump straight to FE_STREAM!
`ifndef GOWIN_FPGA_FIT
            if (cold_fold_ok_c) begin
              prev_uoc_v_q         <= (fo_sup_ir_w[9:7] != SUP_CMP_BR);
              prev_uoc_is_trace_q  <= 1'b0;
              prev_uoc_trace_cbr_q <= 1'b0;
              prev_uoc_next_pc_q   <= cur_pc_q + {28'd0, uoc_wr_len_c};
            end else if (cold_slot0_learnable_c && !uoc_flush_c) begin
              prev_uoc_v_q         <= 1'b1;
              prev_uoc_is_trace_q  <= 1'b0;
              prev_uoc_trace_cbr_q <= 1'b0;
              prev_uoc_idx_q       <= uoc_set_idx(cur_pc_q);
              prev_uoc_way_q       <= uoc_wr_way_w;
              prev_uoc_next_pc_q   <= cur_pc_q + {28'd0, uoc_wr_len_c};
            end else begin
              prev_uoc_v_q <= 1'b0;
            end
`endif
`ifdef GOWIN_FPGA_FIT_NOPAIR
            gbuf_cnt_q        <= 1'b1;
`else
            gbuf_cnt_q        <= 2'd1;
`endif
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
          end else if ((c0_f3_c == 3'd0) && (c0_sub_c == 5'd8)) begin
            // Generic 32-bit Scalar FP32 Micro-Op (`R01 == 0`) -> Shared u_vpu_128 Lane 0 / DivSqrt!
            logic [3:0] sfp_need_v;
            sfp_need_v = cur_ir_q[25] ? 4'd1 : 4'd2;
            if ((rat_cnt_q < sfp_need_v) && (osp_mem_q != 9'd0)) begin
              rat_fill_rd_q <= 1'b0;
              rat_ret_st_q  <= FE_DISPATCH;
              fe_st_q       <= FE_RAT_FILL;
            end else begin
              cur_const_q[31:0]  <= cur_ir_q[25] ? rat_snoop_q[tos_ptr_q] : rat_snoop_q[tos_ptr_q - 3'd1];
              cur_const_q[63:32] <= rat_snoop_q[tos_ptr_q];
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
            cur_const_q <= {29'd0, guest_bytes_q[46:40], guest_bytes_q[38:32],
                            guest_bytes_q[30:24], guest_bytes_q[22:16], guest_bytes_q[14:8]};
            leb64_idx_q <= 3'd0;
            {g_wb_wrap_q, g_wb_adr_q} <= {1'b0, cur_pc_q} + 33'd6;
            g_wb_sent_q <= 1'b0;
            fe_st_q     <= FE_LEB64;
          end else if (c0_local_is_vec_c) begin
            // [A0-P0-01]: Trap on v128 local index >=16, push overflow (vsp==16), or pop/tee underflow (vsp==0)!
            if (cur_ir_q[24] ||
                ((c0_sub_c[1:0] == 2'd0) ? (vsp_q >= 5'd16) : (vsp_q == 5'd0))) begin
              g_trap_req_o.valid         <= 1'b1;
              g_trap_req_o.set_last_trap <= 1'b1;
              g_trap_req_o.last_trap     <= 8'd21;
              g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
              g_trap_req_o.cause         <= EXC_CHIM_UNKNOWN_OP;
              g_trap_req_o.tval          <= {32'd0, cur_ir_q};
              fe_st_q                    <= FE_IDLE;
            end else begin
              vloc_xfer_phase_q  <= 1'b0;
              vloc_xfer_is_set_q <= (c0_sub_c[1:0] != 2'd0);
              if (c0_sub_c[1:0] == 2'd0) begin
                vloc_xfer_src_q <= {1'b0, cur_ir_q[23:20]};
                vloc_xfer_dst_q <= 5'd16 + {1'b0, vsp_q[3:0]};
                vsp_q           <= vsp_q + 5'd1;
              end else begin
                vloc_xfer_src_q <= 5'd16 + {1'b0, (vsp_q[3:0] - 4'd1)};
                vloc_xfer_dst_q <= {1'b0, cur_ir_q[23:20]};
                if (c0_sub_c[1:0] == 2'd1) vsp_q <= vsp_q - 5'd1;
              end
              fe_st_q <= FE_VLOC_XFER;
            end
          end else if ((c0_f3_c == 3'd4) ||
                       ((c0_f3_c == 3'd5) && ((c0_sub_c == 5'd4) || (c0_sub_c == 5'd8)))) begin
            // Top-level Guest Return (`call_sp_q == 0`, or explicit f3=4) -> read TOS if stack non-empty!
            if (osp_total_c == 9'd0) begin
              g_trap_req_o.valid         <= 1'b1;
              g_trap_req_o.clear_wdt     <= 1'b1;
              g_trap_req_o.set_ret_seen  <= 1'b1;
              g_trap_req_o.set_last_trap <= 1'b1;
              g_trap_req_o.last_trap     <= 8'd27;
              g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
              g_trap_req_o.cause         <= EXC_CHIM_GUEST_RET;
              g_trap_req_o.tval          <= 64'd0;
              if (!ras_cap_retired_q) g_retire_inc_q <= 1'b1;
`ifndef GOWIN_FPGA_FIT
              ras_cap_retired_q          <= 1'b0;
`endif
              fe_st_q                    <= FE_IDLE;
            end else begin
              tos_act_q <= 4'd0;
              if (rat_cnt_q == 4'd0) begin
                rat_fill_rd_q <= 1'b0; rat_ret_st_q <= FE_TOS_RD; fe_st_q <= FE_RAT_FILL;
              end else fe_st_q <= FE_TOS_RD;
            end
          end else if ((c0_f3_c == 3'd5) && (c0_sub_c == 5'd0)) begin
            // Cold `block`: read end-offset from CF side-table & populate UOC
            cf_rd_is_if_q <= 1'b0;
            g_wb_adr_q    <= cur_cf_adr_c[31:0];
            g_wb_wrap_q   <= cur_cf_adr_c[32] || cur_coff_oob_c;
            g_wb_sent_q   <= 1'b0;
            fe_st_q       <= FE_CF_RD;
          end else if ((c0_f3_c == 3'd5) && (c0_sub_c == 5'd2)) begin
            // Cold `if`: read & pop TOS cond -> CF_RD
            tos_act_q <= 4'd1;
            if ((rat_cnt_q == 4'd0) && (osp_mem_q != 9'd0)) begin
              rat_fill_rd_q <= 1'b0; rat_ret_st_q <= FE_TOS_RD; fe_st_q <= FE_RAT_FILL;
            end else fe_st_q <= FE_TOS_RD;
          end else if (c0_f3_c == 3'd5) begin
            g_trap_req_o.valid         <= 1'b1;
            g_trap_req_o.set_last_trap <= 1'b1;
            g_trap_req_o.last_trap     <= 8'd21;
            g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
            g_trap_req_o.cause         <= EXC_CHIM_UNKNOWN_OP;
            g_trap_req_o.tval          <= {g_pc_hi_q, cur_pc_q};
            fe_st_q                    <= FE_IDLE;
          end else if (c0_f3_c == 3'd7) begin
            // Guest 128b SIMD -> vsubop_mem read already issued this cycle!
            vsub_sublen_q <= leb_shared_c[67:64];
            vsub_lane_q   <= (leb_shared_c[67:64] == 4'd1) ? guest_bytes_q[19:16] : guest_bytes_q[27:24];
            v128_phase_q  <= 2'd0;
            fe_st_q       <= FE_V128_SEQ;
          end else begin
            // Slow-path non-UOC uops (`i64.const` >32b & `memory.grow` -> u_ucode_seq)!
            if (!cur_from_uoc_q) begin
              cur_const_q <= leb_shared_c[63:0];
              if (c0_f3_c == 3'd1) begin
                cur_next_pc_q <= cur_pc_q + {28'd0, 4'd1 + leb_shared_c[67:64]};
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

        // ---- 3. Issue Slow-Path Non-UOC Micro-Ops (`i64.const` >32b, `memory.grow`) ----
        FE_ISSUE_UOP: begin
          if (uop_issued_q && backend_done_i) begin
            uop_issued_q <= 1'b0;
            if (backend_err_i) begin
              fe_st_q <= FE_IDLE;
            end else begin
              if (seq_cap_grow_w) begin
                cur_const_q[15:0] <= chim_linmem_lim_i[31:16];
                if (grow_lim_ok_c) begin
                  imm_fn_ov_q         <= 2'd1;
                  g_linmem_grow_we_o  <= 1'b1;
`ifndef GOWIN_FPGA_FIT
                  g_linmem_grow_lim_o <= {32'd0, grow_new_lo_c};
`endif
                end else begin
                  imm_fn_ov_q <= 2'd2;
                end
              end
              if (seq_is_last_w) begin
                if (seq_stack_delta_w == 3'sd1) begin
                  tos_ptr_q <= tos_ptr_q + 3'd1;
                  rat_cnt_q <= rat_cnt_q + 4'd1;
                end
                g_pc_q  <= cur_next_pc_q;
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
`ifndef GOWIN_FPGA_FIT
            tos_val_q    <= backend_res_i;
`endif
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
`ifndef GOWIN_FPGA_FIT
                ras_cap_retired_q          <= 1'b0;
`endif
                fe_st_q                    <= FE_IDLE;
              end
              4'd1: begin // Structured `if`: pop cond -> CF_RD
                if (rat_cnt_q != 4'd0) begin tos_ptr_q <= tos_ptr_q - 3'd1; rat_cnt_q <= rat_cnt_q - 4'd1; end
                cf_rd_is_if_q <= 1'b1;
                g_wb_adr_q    <= cur_cf_adr_c[31:0];
                g_wb_wrap_q   <= cur_cf_adr_c[32] || cur_coff_oob_c;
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
              g_trap_req_o.cause <= {60'd0, g_wb_err_cause_i}; g_trap_req_o.tval <= {chim_cf_base_i[63:32], g_wb_adr_q};
              fe_st_q <= FE_IDLE;
            end else if (!cf_rd_is_if_q) begin
              if (gcsp_q < 8'd128) gcsp_q <= gcsp_q + 8'd1;
              cf_uoc_fill_q  <= !cur_from_uoc_q;
              gcstk_inc_v = 8'd1;
              g_pc_q         <= cur_pc_q + 32'd2;
              g_retire_inc_q <= 1'b1;
              fe_st_q        <= FE_FETCH;
            end else begin
              if (!cur_from_uoc_q && (g_wb_dat_i[23:16] == 8'd0) && (g_wb_dat_i[55:48] == 8'd0)) begin
                cf_uoc_fill_q <= 1'b1;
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
              gcstk_inc_v = 8'd1;
              g_retire_inc_q <= 1'b1;
              fe_st_q        <= FE_FETCH;
            end
          end
        end

        // ---- 7. HW CFI / Call-Table Trap Emitter (reached from FE_STREAM_CALL_RD after pipe drain) ----
        FE_GCALL_RD: begin
          g_trap_req_o.valid         <= 1'b1;
          g_trap_req_o.set_last_trap <= 1'b1;
          g_trap_req_o.last_trap     <= gcall_vloc_trap_q ? 8'd21 : 8'd23;
          g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
          g_trap_req_o.cause         <= gcall_vloc_trap_q ? EXC_CHIM_UNKNOWN_OP : EXC_CHIM_CALL_TRAP;
          g_trap_req_o.tval          <= gcall_vloc_trap_q ? {32'd0, cur_ir_q}
                                      : (gcall_is_ind_q && !gcall_phase_q)
                                        ? {16'd0, gcall_exp_type_q, 8'd0, cur_const_q[31:0]}
                                        : {57'd0, gcall_fidx_q};
          gcall_vloc_trap_q          <= 1'b0;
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
            logic [3:0] vk_v;
            logic       vsp_fault_v;
            vk_v   = v128_vk_c;
            case (vk_v)
              4'd1, 4'd7:                   vsp_fault_v = (vsp_q >= 5'd16);
              4'd2, 4'd4, 4'd5, 4'd8, 4'd9,
              4'd10:                        vsp_fault_v = (vsp_q < 5'd1);
              4'd3:                         vsp_fault_v = (vsp_q < 5'd2);
              4'd6:                         vsp_fault_v = (vsp_q < 5'd3);
              default:                      vsp_fault_v = 1'b1;
            endcase
            vsub_desc_q       <= vsub_rd_q;
            cur_const_q[31:0] <= leb_shared_c[31:0];
            cur_next_pc_q     <= cur_pc_q + {28'd0, v128_len_c};
            if (g_ibuf_err_q && (({1'b0, cur_pc_q[2:0]} + v128_len_c) > g_ibuf_err_lim_q)) begin
              g_trap_req_o.valid <= 1'b1;
              g_trap_req_o.epc   <= {g_pc_hi_q, cur_pc_q};
              g_trap_req_o.cause <= {60'd0, g_ibuf_err_cause_q};
              g_trap_req_o.tval  <= g_ibuf_err_tval_q;
              fe_st_q            <= FE_IDLE;
            end else if ((vk_v == 4'd0) || vsp_fault_v) begin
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
`ifdef GOWIN_FPGA_FIT
              fe_vmem_req_v_q <= 1'b1;
`else
              logic [32:0] hi_off_v;
              hi_off_v                = {1'b0, cur_const_q[31:0]} + 33'd8;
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
              fe_vmem_req_o.i08_tval  <= tos_val_q + {32'd0, cur_const_q[31:0]};
              fe_vmem_req_o.guest_eff <= tos_val_q;
              fe_vmem_req_o.guest_off <= hi_off_v[31:0];
              fe_vmem_req_o.guest_wrap<= hi_off_v[32];
              fe_vmem_req_o.guest_chk2<= !nano_linmem_oob_w;
`endif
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
              // [A0-P1-04]: Trapping FP->Int conversion traps on NV (NaN/Inf/out-of-range); sat mode (bit 27) returns 0 on NaN!
              if ((cur_ir_q[24:20] == FOP_CVT_FI) && !cur_ir_q[27] && sca0_rsp_i.fflags[4]) begin
                g_trap_req_o.valid         <= 1'b1;
                g_trap_req_o.set_last_trap <= 1'b1;
                g_trap_req_o.last_trap     <= 8'd21;
                g_trap_req_o.epc           <= {g_pc_hi_q, cur_pc_q};
                g_trap_req_o.cause         <= EXC_CHIM_UNKNOWN_OP;
                g_trap_req_o.tval          <= {32'd0, cur_ir_q};
                fe_st_q                    <= FE_IDLE;
              end else begin
`ifndef GOWIN_FPGA_FIT
                tos_val_q  <= {32'd0, sca0_rsp_i.data[31:0]};
`endif
                tos_act_q  <= 4'd7;
                fe_st_q    <= FE_TOS_RD;
              end
            end else if (sfp_is_ds_c && scad_rsp_i.valid && scad_rsp_i.is_guest) begin
              sfp_mode_q <= 1'b0;
`ifndef GOWIN_FPGA_FIT
              tos_val_q  <= {32'd0, scad_rsp_i.data[31:0]};
`endif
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
`ifndef GOWIN_FPGA_FIT
                tos_val_q <= vpu_rsp_sca_i;
`endif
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
              g_trap_req_o.cause <= {60'd0, g_wb_err_cause_i}; g_trap_req_o.tval <= {g_pc_hi_q, g_wb_adr_q};
              fe_st_q <= FE_IDLE;
            end else begin
              logic [63:0] new_acc_v, s_ext_v;
              logic [7:0]  by_v;
              by_v      = g_wb_dat_i[{g_wb_adr_q[2:0], 3'b000} +: 8];
              new_acc_v = cur_const_q;
              s_ext_v   = cur_const_q;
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
                cur_const_q               <= new_acc_v;
                leb64_idx_q               <= leb64_idx_q + 3'd1;
                {g_wb_wrap_q, g_wb_adr_q} <= {1'b0, g_wb_adr_q} + 33'd1;
              end
            end
          end
        end

        default: fe_st_q <= FE_FETCH;
      endcase
      if (uoc_hit_inc_v != 2'd0) bsram_uoc_hits_q <= bsram_uoc_hits_q + FE_PMU_W'(uoc_hit_inc_v);
      if (gcstk_inc_v   != 8'd0) gcstk_ops_q      <= gcstk_ops_q      + FE_PMU_W'(gcstk_inc_v);
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_fe_ok_w = &{1'b0, chim_cond_pop_op_i, chim_ret_sentinel_i[0], host_csr_wdata_i,
                          frame_gcsp_base_q[7],
                          chim_code_base_i[63:32], chim_cf_base_i[63:32], g_ex_redir_tgt_i[63:32],
                          bpu_pred_i, nano_emit_next_gpc_w[63:32], nano_cstack_top_pc_w[39:32],
                          gcstk_rd_q, ftbl_rd_q, nano_cfg_r_w, nano_cfg_rej_w, nano_xcmd_r_w,
                          nano_emit_uoc_hit_w, nano_emit_gpc_w,
                          uoc_scrub_busy_w, uoc_rd_aux64_w[62:32], uoc_rd_p2_is_mem_w, uoc_rd_p2_ir_w[11:7],
                          uoc_rd_p2_aux64_w[62:32], p2_greg_w_c[31:12], vloc_xfer_is_set_q,
                          op1_aux64_c, op2_aux64_c, op0_c, op1_c, op2_c, spec_head_c, spec_h1_c, spec_gcrd_c, spec_last_c,
                          sup0_is_mrk_w, sup0_mrk_end_w, sup0_mrk_cnt_w,
                          unw_keep_q, bpu_g_ras_top_i[0], sca0_rsp_i, scad_rsp_i
`ifdef GOWIN_FPGA_FIT
                          , bt_ridx_c, bt_gdrop_c, bt_tgt_pc_c, bt_wi_c, bt_we_c, bt_wd_c,
                          spec0_q, spec_cnt_q, spec_br_gc_rd_pend_q, spec_gc_osp_q, spec_gc_depth_c, spec_gc_osp_c,
                          spec_full_c, spec_fifo_ok_c, spec_last_ret0_c, spec_pop_ok_c, s_spec_0uop_add_c,
                          pair_tos_post_c, pair_rat_post_c, pp_ras_pc_q, sup0_if_has_else_w, s_is_greg_blx_c,
                          s_trace_cbr_push1_c, GBR_EX_NZCV, op0_is_trace_br_c,
                          bpu_g_ras_sp_i, bpu_g_ras_cnt_i, g_ex_br_ok_i, g_ex_redir_taken_i, g_ex_redir_tgt_i
`endif
                          };
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_chimera_fe

`default_nettype wire
`endif // MCU_CHIMERA_FE_SV_
