`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */

module mosaic_system_top #(
  parameter logic [63:0] HART0_RESET_PC    = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
  parameter logic [63:0] HART1_RESET_PC    = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
  parameter int unsigned COH_NUM_LINES     = 64,
  parameter int unsigned ICACHE_SETS       = 64,
  parameter int unsigned ICACHE_WAYS       = 2,
  parameter int unsigned ICACHE_LINE_BYTES = 64,
  parameter int unsigned ACCEL_MAX_CREDITS = 8
) (
  input  logic        clk_i,
  input  logic        rst_i,

  // Runtime per-hart enable and cache / locality / unconv controls
  input  logic [1:0]  hart_en_i,
  input  logic        icache_en_i,
  input  logic [1:0]  icache_flush_i,
  input  logic        dcache_en_i,
  input  logic        loc_llb_en_i,
  input  logic        loc_pf_en_i,
  input  logic [1:0]  loc_pf_conf_thresh_i,
  input  logic        loc_snoop_all_i,
  input  logic        unconv_lt_en_i,
  input  logic        unconv_mpp_en_i,
  input  logic        unconv_shadow_en_i,
  input  logic        unconv_vrep_en_i,
  input  logic        unconv_bctrl_en_i,
  input  logic        unconv_spec_off_i,
  input  logic        stall_soc_i,

  // Boot ROM preload port (direct into mosaic_soc)
  input  logic        rom_load_en_i,
  input  logic [8:0]  rom_load_index_i,
  input  logic [63:0] rom_load_data_i,

  // UART external serial IO
  input  logic        uart_rx_push_i,
  input  logic [7:0]  uart_rx_data_i,
  output logic        uart_rx_full_o,
  output logic        o_uart_tx_valid_o,
  output logic [7:0]  o_uart_tx_data_o,

  // Host / TB direct memory port (bypasses coherence directory into mosaic_soc m0)
  input  logic        host_req_valid_i,
  output logic        host_req_ready_o,
  input  logic        host_req_we_i,
  input  logic [63:0] host_req_addr_i,
  input  logic [2:0]  host_req_size_i,
  input  logic [7:0]  host_req_wstrb_i,
  input  logic [63:0] host_req_wdata_i,
  output logic        host_rsp_valid_o,
  input  logic        host_rsp_ready_i,
  output logic [63:0] host_rsp_rdata_o,
  output logic        host_rsp_fault_o,

  // LoomRV coherent accelerator command / reshape / external DMA port
  input  logic [((ACCEL_MAX_CREDITS > 0) ? $clog2(ACCEL_MAX_CREDITS + 1) : 1)-1:0] accel_max_credits_i,
  input  logic        accel_cmd_valid_i,
  output logic        accel_cmd_ready_o,
  input  logic [1:0]  accel_cmd_hart_i,
  input  logic [15:0] accel_cmd_epoch_i,
  input  logic [7:0]  accel_cmd_opcode_i,
  input  logic        accel_cmd_ext_amo_i,
  input  logic [63:0] accel_cmd_addr_i,
  input  logic [63:0] accel_cmd_arg_i,
  output logic        accel_cmd_reject_o,

  output logic        accel_ext_cmd_valid_o,
  input  logic        accel_ext_cmd_ready_i,
  output logic [1:0]  accel_ext_cmd_hart_o,
  output logic [15:0] accel_ext_cmd_epoch_o,
  output logic [((ACCEL_MAX_CREDITS > 1) ? $clog2(ACCEL_MAX_CREDITS) : 1)-1:0] accel_ext_cmd_ticket_o,
  output logic [7:0]  accel_ext_cmd_opcode_o,
  output logic        accel_ext_cmd_amo_o,
  output logic [63:0] accel_ext_cmd_addr_o,
  output logic [63:0] accel_ext_cmd_arg_o,

  input  logic        accel_done_valid_i,
  output logic        accel_done_ready_o,
  input  logic [15:0] accel_done_epoch_i,
  input  logic [((ACCEL_MAX_CREDITS > 1) ? $clog2(ACCEL_MAX_CREDITS) : 1)-1:0] accel_done_ticket_i,

  input  logic        accel_reshape_req_i,
  output logic        accel_reshape_ready_o,
  input  logic [1:0]  accel_reshape_new_hart_i,
  input  logic [3:0]  accel_reshape_target_mask_i,
  output logic        accel_reshape_export_req_o,
  input  logic        accel_reshape_export_ack_i,
  output logic        accel_reshape_scrub_req_o,
  input  logic        accel_reshape_scrub_ack_i,
  output logic        accel_reshape_import_req_o,
  input  logic        accel_reshape_import_ack_i,
  output logic [2:0]  accel_reshape_state_o,
  output logic [31:0] accel_reshape_gen_o,
  output logic [3:0]  accel_reshape_active_mask_o,
  output logic        accel_reshape_done_o,

  input  logic        accel_dma_wr_valid_i,
  output logic        accel_dma_wr_ready_o,
  input  logic [63:0] accel_dma_wr_addr_i,
  input  logic [63:0] accel_dma_wr_data_i,
  input  logic [7:0]  accel_dma_wr_wstrb_i,
  output logic        accel_dma_wr_ack_o,

  // Accelerator observability
  output logic [1:0]  o_accel_owner_hart_o,
  output logic [15:0] o_accel_owner_epoch_o,
  output logic [((ACCEL_MAX_CREDITS > 0) ? $clog2(ACCEL_MAX_CREDITS + 1) : 1)-1:0] o_accel_active_tickets_o,
  output logic [31:0] o_accel_cmd_accept_ctr_o,
  output logic [31:0] o_accel_reject_epoch_ctr_o,
  output logic [31:0] o_accel_stale_done_ctr_o,
  output logic [31:0] o_accel_dma_wr_ctr_o,

  // SoC exit / interrupt / fabric observability
  output logic        o_soc_exit_valid_o,
  output logic [31:0] o_soc_exit_code_o,
  output logic        o_soc_irq_timer_o,
  output logic        o_soc_irq_soft_o,
  output logic        o_soc_irq_ext_o,
  output logic [31:0] o_soc_accepted_ctr_o,
  output logic [31:0] o_soc_completed_normal_ctr_o,
  output logic [31:0] o_soc_completed_error_ctr_o,
  output logic [31:0] o_soc_outstanding_ctr_o,
  output logic        o_soc_conservation_ok_o,
  output logic        o_soc_id_mismatch_o,
  output logic [31:0] o_soc_uart_tx_ctr_o,
  output logic [31:0] o_soc_clint_exit_ctr_o,
  output logic [31:0] o_soc_dec_err_ctr_o,
  output logic [31:0] o_soc_slv_err_ctr_o,

  // Coherence directory observability
  output logic [31:0] o_coh_req_ctr_o,
  output logic [31:0] o_coh_snoop_inv_ctr_o,
  output logic [31:0] o_coh_llb_inv_ctr_o,
  output logic        o_coh_transient_busy_o,
  output logic [1:0]  o_coh_last_state_o,
  output logic [1:0]  o_coh_last_sharers_o,
  output logic [15:0] o_coh_last_version_o,

  // I-cache observability (Hart 0 & Hart 1)
  output logic [31:0] o_icache0_hit_ctr_o,
  output logic [31:0] o_icache0_miss_ctr_o,
  output logic [31:0] o_icache0_bypass_ctr_o,
  output logic [31:0] o_icache0_fencei_ctr_o,
  output logic [31:0] o_icache1_hit_ctr_o,
  output logic [31:0] o_icache1_miss_ctr_o,
  output logic [31:0] o_icache1_bypass_ctr_o,
  output logic [31:0] o_icache1_fencei_ctr_o,

  // Per-hart architectural / microarchitectural observability
  output logic [31:0] o_h0_commit_ctr_o,
  output logic [31:0] o_h1_commit_ctr_o,
  output logic [63:0] o_h0_fetch_pc_o,
  output logic [63:0] o_h1_fetch_pc_o,
  output logic [1:0]  o_h0_priv_o,
  output logic [1:0]  o_h1_priv_o,
  output logic [63:0] o_h0_satp_o,
  output logic [63:0] o_h1_satp_o,
  output logic        o_h0_trap_valid_o,
  output logic        o_h1_trap_valid_o,
  output logic [63:0] o_h0_trap_cause_o,
  output logic [63:0] o_h1_trap_cause_o,
  output logic [63:0] o_h0_trap_epc_o,
  output logic [63:0] o_h1_trap_epc_o,
  output logic [63:0] o_h0_trap_tval_o,
  output logic [63:0] o_h1_trap_tval_o,
  output logic [31:0] o_h0_trap_irq_ctr_o,
  output logic [31:0] o_h1_trap_irq_ctr_o,
  output logic        o_h0_wfi_halt_o,
  output logic        o_h1_wfi_halt_o,
  output logic        o_h0_res_valid_o,
  output logic        o_h1_res_valid_o,
  output logic [63:0] o_h0_res_granule_o,
  output logic [63:0] o_h1_res_granule_o,
  output logic [31:0] o_h0_res_ext_inval_ctr_o,
  output logic [31:0] o_h1_res_ext_inval_ctr_o,
  output logic [31:0] o_h0_sc_ok_ctr_o,
  output logic [31:0] o_h1_sc_ok_ctr_o,
  output logic [31:0] o_h0_sc_fail_ctr_o,
  output logic [31:0] o_h1_sc_fail_ctr_o,
  output logic [31:0] o_h0_loc_llb_hit_o,
  output logic [31:0] o_h1_loc_llb_hit_o,
  output logic [31:0] o_h0_loc_llb_inv_o,
  output logic [31:0] o_h1_loc_llb_inv_o,
  output logic [31:0] o_h0_unconv_mpp_issued_cnt_o,
  output logic [31:0] o_h1_unconv_mpp_issued_cnt_o,
  output logic [31:0] o_h0_unconv_mpp_drop_cnt_o,
  output logic [31:0] o_h1_unconv_mpp_drop_cnt_o,
  output logic [31:0] o_h0_unconv_tok_val_hit_cnt_o,
  output logic [31:0] o_h1_unconv_tok_val_hit_cnt_o,
  output logic [31:0] o_h0_unconv_shadow_pf_cnt_o,
  output logic [31:0] o_h1_unconv_shadow_pf_cnt_o,
  output logic [31:0] o_h0_unconv_l0_hit_cnt_o,
  output logic [31:0] o_h1_unconv_l0_hit_cnt_o,
  output logic [31:0] o_h0_unconv_l0_inv_cnt_o,
  output logic [31:0] o_h1_unconv_l0_inv_cnt_o,
  output logic [2:0]  o_h0_unconv_bctrl_mode_o,
  output logic [2:0]  o_h1_unconv_bctrl_mode_o
);

  // --------------------------------------------------------------------------
  // Elaboration geometry (inside module body for slang-tidy --single-unit)
  // --------------------------------------------------------------------------
  localparam int unsigned SYS_ROB_N      = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
  localparam int unsigned SYS_FETCH_N    = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING;
  localparam int unsigned SYS_REQ_ID_W   = (SYS_FETCH_N <= 1) ? 1 : $clog2(SYS_FETCH_N);
  localparam int unsigned SYS_EPOCH_W    = (SYS_ROB_N <= 1) ? 2 : $clog2(SYS_ROB_N) + 1;
  localparam int unsigned SYS_RET_N      = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH;

  localparam bit          SYS_HAS_MSIP   = (mosaic_cfg_pkg::MOSAIC_PROFILE_INDEX != 0);
  localparam logic [63:0] SYS_MSIP_BASE  = 64'h0000_0000_000C_0000;
  localparam logic [63:0] SYS_RAM_END    = mosaic_cfg_pkg::MOSAIC_RAM_BASE + mosaic_cfg_pkg::MOSAIC_RAM_SIZE;

  localparam logic [2:0]  COH_OP_GETS    = 3'd0;
  localparam logic [2:0]  COH_OP_GETM    = 3'd1;
  localparam logic [2:0]  COH_OP_DMA_WR  = 3'd3;

  localparam logic [1:0]  SRC_HOST       = 2'd0;
  localparam logic [1:0]  SRC_DMA        = 2'd1;
  localparam logic [1:0]  SRC_H0         = 2'd2;
  localparam logic [1:0]  SRC_H1         = 2'd3;

  // Instruction cache adapter FSM states
  localparam logic [2:0]  ICA_IDLE       = 3'd0;
  localparam logic [2:0]  ICA_REQ1       = 3'd1;
  localparam logic [2:0]  ICA_WAIT1      = 3'd2;
  localparam logic [2:0]  ICA_REQ2       = 3'd3;
  localparam logic [2:0]  ICA_WAIT2      = 3'd4;
  localparam logic [2:0]  ICA_DELIVER    = 3'd5;

  // Data-side coherence + backing SoC sequencer states
  localparam logic [2:0]  DM_IDLE        = 3'd0;
  localparam logic [2:0]  DM_COH_REQ     = 3'd1;
  localparam logic [2:0]  DM_COH_WAIT    = 3'd2;
  localparam logic [2:0]  DM_SOC_REQ     = 3'd3;
  localparam logic [2:0]  DM_SOC_WAIT    = 3'd4;
  localparam logic [2:0]  DM_DELIVER     = 3'd5;

  function automatic logic is_ram_addr(input logic [63:0] addr);
    begin
      is_ram_addr = (addr >= mosaic_cfg_pkg::MOSAIC_RAM_BASE) && (addr < SYS_RAM_END);
    end
  endfunction

  function automatic logic [3:0] size_to_nbytes(input logic [2:0] sz);
    begin
      case (sz)
        3'd0:    size_to_nbytes = 4'd1;
        3'd1:    size_to_nbytes = 4'd2;
        3'd2:    size_to_nbytes = 4'd4;
        default: size_to_nbytes = 4'd8;
      endcase
    end
  endfunction

  // --------------------------------------------------------------------------
  // Reset and CLINT mtime synchronization
  // --------------------------------------------------------------------------
  logic h0_rst, h1_rst;
  assign h0_rst = rst_i | ~hart_en_i[0];
  assign h1_rst = rst_i | ~hart_en_i[1];

  /* verilator lint_off SYNCASYNCNET */
  logic coh_rst_n_w;
  assign coh_rst_n_w   = ~rst_i;
  /* verilator lint_on SYNCASYNCNET */
  logic accel_rst_n_w;
  assign accel_rst_n_w = ~rst_i;

  // Free-running mtime shadow tracking mosaic_soc's internal mtime_q cycle-for-cycle
  logic [63:0] mtime_shadow_q;
  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      mtime_shadow_q <= 64'd0;
    end else begin
      mtime_shadow_q <= mtime_shadow_q + 64'd1;
    end
  end

  // --------------------------------------------------------------------------
  // Core 0 and Core 1 signals and instances
  // --------------------------------------------------------------------------
  logic                       h0_imem_req_valid, h0_imem_req_ready;
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_uop_pkg::mem_req_t   h0_imem_req;
  mosaic_uop_pkg::mem_req_t   h1_imem_req;
  mosaic_uop_pkg::mem_req_t   h0_dmem_req;
  mosaic_uop_pkg::mem_req_t   h1_dmem_req;
  logic [SYS_RET_N*32-1:0]    h0_ev_insn;
  logic [SYS_RET_N*32-1:0]    h1_ev_insn;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [SYS_REQ_ID_W-1:0]    h0_imem_req_id;
  logic [SYS_EPOCH_W-1:0]     h0_imem_req_epoch;
  logic                       h0_imem_rsp_valid, h0_imem_rsp_ready;
  mosaic_uop_pkg::mem_rsp_t   h0_imem_rsp;
  logic [SYS_REQ_ID_W-1:0]    h0_imem_rsp_id;
  logic [SYS_EPOCH_W-1:0]     h0_imem_rsp_epoch;
  logic [2:0]                 h0_imem_rsp_len;

  logic                       h0_dmem_req_valid, h0_dmem_req_ready;
  logic                       h0_dmem_rsp_valid, h0_dmem_rsp_ready;
  mosaic_uop_pkg::mem_rsp_t   h0_dmem_rsp;

  logic                       h1_imem_req_valid, h1_imem_req_ready;
  logic [SYS_REQ_ID_W-1:0]    h1_imem_req_id;
  logic [SYS_EPOCH_W-1:0]     h1_imem_req_epoch;
  logic                       h1_imem_rsp_valid, h1_imem_rsp_ready;
  mosaic_uop_pkg::mem_rsp_t   h1_imem_rsp;
  logic [SYS_REQ_ID_W-1:0]    h1_imem_rsp_id;
  logic [SYS_EPOCH_W-1:0]     h1_imem_rsp_epoch;
  logic [2:0]                 h1_imem_rsp_len;

  logic                       h1_dmem_req_valid, h1_dmem_req_ready;
  logic                       h1_dmem_rsp_valid, h1_dmem_rsp_ready;
  mosaic_uop_pkg::mem_rsp_t   h1_dmem_rsp;

  logic                       h0_ext_write_valid, h1_ext_write_valid;
  logic [63:0]                h0_ext_write_addr,  h1_ext_write_addr;
  logic [3:0]                 h0_ext_write_bytes, h1_ext_write_bytes;
  logic                       loc_snoop_all_eff;
  logic                       uc_lt_en_eff_c, uc_mpp_en_eff_c, uc_shadow_en_eff_c;
  logic                       uc_vrep_en_eff_c, uc_bctrl_en_eff_c, uc_spec_off_eff_c;

  // Isolate top-level unconv inputs from mosaic_core port default initializers
  // so Verilator _eval_initial never overwrites caller-configured top ports.
  assign uc_lt_en_eff_c     = unconv_lt_en_i     & ~rst_i;
  assign uc_mpp_en_eff_c    = unconv_mpp_en_i    & ~rst_i;
  assign uc_shadow_en_eff_c = unconv_shadow_en_i & ~rst_i;
  assign uc_vrep_en_eff_c   = unconv_vrep_en_i   & ~rst_i;
  assign uc_bctrl_en_eff_c  = unconv_bctrl_en_i  & ~rst_i;
  assign uc_spec_off_eff_c  = unconv_spec_off_i  & ~rst_i;

  logic [SYS_RET_N-1:0]       h0_ev_valid, h0_ev_trap;
  logic [SYS_RET_N-1:0]       h1_ev_valid, h1_ev_trap;

  logic                       soc_irq_timer, soc_irq_soft, soc_irq_ext;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_core #(
    .HART_ID  (0),
    .RESET_PC (HART0_RESET_PC)
  ) u_h0 (
    .clk                       (clk_i),
    .rst                       (h0_rst),
    .fab_dyn_i                 (1'b1),
    .fab_sched_mode_i          (2'b00),
    .cache_en_i                (dcache_en_i),
    .loc_llb_en_i              (loc_llb_en_i),
    .loc_pf_en_i               (loc_pf_en_i),
    .loc_pf_conf_thresh_i      (loc_pf_conf_thresh_i),
    .loc_snoop_all_i           (loc_snoop_all_eff),
    .lane_quota_req_i          (1'b0),
    .lane_quota_val_i          (5'd0),
    .vec_coalesce_dis_i        (1'b0),
    .imem_req_valid            (h0_imem_req_valid),
    .imem_req                  (h0_imem_req),
    .imem_req_ready            (h0_imem_req_ready),
    .imem_req_id               (h0_imem_req_id),
    .imem_req_epoch            (h0_imem_req_epoch),
    .imem_rsp_valid            (h0_imem_rsp_valid),
    .imem_rsp_ready            (h0_imem_rsp_ready),
    .imem_rsp                  (h0_imem_rsp),
    .imem_rsp_id               (h0_imem_rsp_id),
    .imem_rsp_epoch            (h0_imem_rsp_epoch),
    .imem_rsp_len              (h0_imem_rsp_len),
    .dmem_req_valid            (h0_dmem_req_valid),
    .dmem_req                  (h0_dmem_req),
    .dmem_req_ready            (h0_dmem_req_ready),
    .dmem_rsp_valid            (h0_dmem_rsp_valid),
    .dmem_rsp_ready            (h0_dmem_rsp_ready),
    .dmem_rsp                  (h0_dmem_rsp),
    .ext_write_valid           (h0_ext_write_valid),
    .ext_write_addr            (h0_ext_write_addr),
    .ext_write_bytes           (h0_ext_write_bytes),
    .o_mem_res_valid           (o_h0_res_valid_o),
    .o_mem_res_granule         (o_h0_res_granule_o),
    .o_mem_lr_ctr              (),
    .o_mem_sc_ok_ctr           (o_h0_sc_ok_ctr_o),
    .o_mem_sc_fail_ctr         (o_h0_sc_fail_ctr_o),
    .o_mem_res_ext_inval_ctr   (o_h0_res_ext_inval_ctr_o),
    .o_mem_dmem_kind           (),
    .o_mem_req_owner           (),
    .o_loc_llb_hit             (o_h0_loc_llb_hit_o),
    .o_loc_llb_miss            (),
    .o_loc_llb_bypass          (),
    .o_loc_llb_fill            (),
    .o_loc_llb_fill_refused    (),
    .o_loc_llb_inv             (o_h0_loc_llb_inv_o),
    .o_loc_mem_line            (),
    .o_loc_pf_issued           (),
    .o_loc_pf_useful           (),
    .o_loc_pf_useless          (),
    .o_loc_pf_late             (),
    .o_loc_pf_cancelled        (),
    .o_loc_pf_admitted         (),
    .o_loc_pf_fill             (),
    .o_loc_pf_fill_refused     (),
    .o_loc_pf_mem              (),
    .ev_valid                  (h0_ev_valid),
    .ev_trap                   (h0_ev_trap),
    .ev_seq                    (),
    .ev_pc                     (),
    .ev_len                    (),
    .ev_insn                   (h0_ev_insn),
    .ev_id                     (),
    .ev_reg_we                 (),
    .ev_rd                     (),
    .ev_value                  (),
    .ev_store                  (),
    .ev_store_addr             (),
    .ev_store_data             (),
    .ev_store_size             (),
    .ev_csr_we                 (),
    .ev_csr_addr               (),
    .ev_csr_value              (),
    .ev_trap_cause             (),
    .ev_trap_tval              (),
    .o_mem_lq_alloc            (),
    .o_mem_lq_issue            (),
    .o_mem_lq_done             (),
    .o_mem_lq_blocked          (),
    .o_mem_lq_fwd_bytes        (),
    .o_mem_lq_mem_bytes        (),
    .o_mem_lq_fault            (),
    .o_mem_lq_query_mismatch   (),
    .o_mem_lq_occupied         (),
    .o_mem_sq_alloc            (),
    .o_mem_sq_commit           (),
    .o_mem_sq_commit_stale     (),
    .o_mem_sq_drain            (),
    .o_mem_sq_squash           (),
    .o_mem_sq_spared           (),
    .o_mem_sq_occupied         (),
    .o_mem_sq_auth             (),
    .o_mem_sq_fault            (),
    .o_mem_lsu_txn             (),
    .o_mem_lsu_misaligned      (),
    .o_mem_lsu_access_fault    (),
    .o_mem_lsu_busy            (),
    .o_mem_ins_stall           (),
    .o_mem_squash_valid        (),
    .o_mem_dev_txn             (),
    .o_mem_ram_txn             (),
    .o_mem_dev_wait            (),
    .o_mem_dev_hold            (),
    .o_mem_dmem_dev            (),
    .o_mem_dmem_id             (),
    .o_dbg_mmio                (),
    .o_commit_ctr              (o_h0_commit_ctr_o),
    .o_illegal_ctr             (),
    .o_redirect_ctr            (),
    .o_recovering_ctr          (),
    .o_cycle_ctr               (),
    .o_c_count                 (),
    .o_c_grant_valid           (),
    .o_c_grant_uop             (),
    .o_c_alu_ctr               (),
    .o_c_branch_ctr            (),
    .o_muldiv_ctr              (),
    .o_wb_pub_valid            (),
    .o_wb_pub_index            (),
    .o_wb_pub_gen              (),
    .o_wb_pub_value            (),
    .o_wb_wr_ctr               (),
    .o_wb_wake_ctr             (),
    .o_wb_stale_ctr            (),
    .o_wb_dup_ctr              (),
    .o_wb_collision_ctr        (),
    .o_wb_drop_ctr             (),
    .o_free_count              (),
    .o_squash_not_committed_ctr(),
    .o_squash_underflow_ctr    (),
    .o_journal_overflow_ctr    (),
    .o_rob_occupied            (),
    .o_rob_free                (),
    .o_desc_live               (),
    .o_rename_boundary         (),
    .o_redir_act_ctr           (),
    .o_redir_wait_ctr          (),
    .o_redir_dead_ctr          (),
    .o_redirect_valid          (),
    .o_redirect_pc             (),
    .o_fetch_pc                (o_h0_fetch_pc_o),
    .o_squash_acc_ctr          (),
    .o_ckpt_ctr                (),
    .o_dbg_redir_bundle        (),
    .o_dbg_fetch_state         (),
    .irq_soft_i                (soc_irq_soft),
    .irq_timer_i               (soc_irq_timer),
    .irq_ext_i                 (soc_irq_ext),
    .mtime_i                   (mtime_shadow_q),
    .o_csr_mstatus             (),
    .o_csr_mtvec               (),
    .o_csr_mepc                (),
    .o_csr_mcause              (),
    .o_csr_mtval               (),
    .o_csr_mscratch            (),
    .o_csr_mie                 (),
    .o_csr_mip                 (),
    .o_csr_fcsr                (),
    .o_csr_fflags              (),
    .o_csr_frm                 (),
    .o_fp_issue_ctr            (),
    .o_fp_commit_ctr           (),
    .o_fp_flags_ctr            (),
    .o_fp_merge_ctr            (),
    .o_vec_vtype               (),
    .o_vec_vl                  (),
    .o_vec_vstart              (),
    .o_vec_vcsr                (),
    .o_vec_vlenb               (),
    .o_vec_vlmax               (),
    .o_vec_vill                (),
    .o_vec_macro_ctr           (),
    .o_vec_elem_ctr            (),
    .o_vec_trap_ctr            (),
    .o_vec_retire_ctr          (),
    .o_vec_fault_ctr           (),
    .o_vec_lsu_req_ctr         (),
    .o_vec_chain_accept_ctr    (),
    .o_vec_chain_refuse_ctr    (),
    .o_vec_desc_alloc_ctr      (),
    .o_vec_desc_release_ctr    (),
    .o_vec_alu_elems           (),
    .o_vec_alu_src_rd_ctr      (),
    .o_vec_alu_acc             (),
    .o_vec_vrf_rd_ctr          (),
    .o_vec_vrf_wr_ctr          (),
    .o_vec_vrf_bad_ctr         (),
    .o_vec_vrf_rows            (),
    .o_vec_vrf_banks           (),
    .o_vec_dbg0                (),
    .o_vec_dbg1                (),
    .o_vec_dbg2                (),
    .o_lane_quota              (),
    .o_lane_req_quota          (),
    .o_lane_gen                (),
    .o_lane_busy               (),
    .o_lane_stop_admit         (),
    .o_lane_macro_live         (),
    .o_lane_publish_ctr        (),
    .o_lane_ack_req_ctr        (),
    .o_lane_ack_ctr            (),
    .o_lane_req_mid_macro_ctr  (),
    .o_lane_pub_mid_macro_ctr  (),
    .o_lane_abort_ctr          (),
    .o_lane_elem_ctr           (),
    .o_vec_lsu_merge_ctr       (),
    .o_lane_quota_max          (),
    .o_lane_quota_reset        (),
    .o_geom_prf_banks          (),
    .o_geom_cache_line_bytes   (),
    .o_geom_cache_sets         (),
    .o_geom_cache_ways         (),
    .o_csr_wr_ctr              (),
    .o_csr_illegal_wr_ctr      (),
    .o_csr_trap_ctr            (),
    .o_csr_mret_ctr            (),
    .o_trap_valid              (o_h0_trap_valid_o),
    .o_trap_is_irq             (),
    .o_trap_cause              (o_h0_trap_cause_o),
    .o_trap_tval               (o_h0_trap_tval_o),
    .o_trap_epc                (o_h0_trap_epc_o),
    .o_trap_target             (),
    .o_mret_valid              (),
    .o_mret_target             (),
    .o_priv                    (o_h0_priv_o),
    .o_medeleg                 (),
    .o_mideleg                 (),
    .o_sret_valid              (),
    .o_sret_target             (),
    .o_sstatus                 (),
    .o_stvec                   (),
    .o_sepc                    (),
    .o_scause                  (),
    .o_stval                   (),
    .o_sscratch                (),
    .o_satp                    (o_h0_satp_o),
    .o_v                       (),
    .o_vsatp                   (),
    .o_hgatp                   (),
    .o_hstatus                 (),
    .o_vsstatus                (),
    .o_vstvec                  (),
    .o_vsepc                   (),
    .o_hedeleg                 (),
    .o_hideleg                 (),
    .o_htval                   (),
    .o_csr_sret_ctr            (),
    .o_csr_trap_s_ctr          (),
    .o_csr_priv_illegal_ctr    (),
    .o_csr_priv_change_ctr     (),
    .o_pmp_query_ctr           (),
    .o_pmp_deny_ctr            (),
    .o_pmp_fetch_deny_ctr      (),
    .o_pmp_locked_ctr          (),
    .o_pmp_store_deny_ctr      (),
    .o_pmp_data_matched        (),
    .o_pmp_data_locked         (),
    .o_pmp_fetch_matched       (),
    .o_pmp_fetch_locked        (),
    .o_csr_pmp_sel             (),
    .o_pmp_cfg                 (),
    .o_pmp_addr                (),
    .o_irq_valid               (),
    .o_irq_cause               (),
    .o_irq_ctr                 (),
    .o_wfi_halt                (o_h0_wfi_halt_o),
    .o_spurious_wake_ctr       (),
    .o_halt_cycles             (),
    .o_sys_exec_ctr            (),
    .o_exc_capture_ctr         (),
    .o_exc_gen_mismatch_ctr    (),
    .o_trap_irq_ctr            (o_h0_trap_irq_ctr_o),
    .o_sys_redirect_ctr        (),
    .o_tlb_hit_ctr             (),
    .o_tlb_miss_ctr            (),
    .o_tlb_install_ctr         (),
    .o_tlb_walk_ctr            (),
    .o_tlb_stale_ctr           (),
    .o_tlb_sfence_ctr          (),
    .o_tlb_satp_flush_ctr      (),
    .o_tlb_gen                 (),
    .o_itlb_sfence_ctr         (),
    .o_itlb_hit_ctr            (),
    .o_itlb_install_ctr        (),
    .o_dbg_deliver_valid       (),
    .o_dbg_deliver_pc          (),
    .o_dbg_deliver_bits        (),
    .o_dbg_head_valid          (),
    .o_dbg_head_complete       (),
    .o_dbg_head_index          (),
    .o_dbg_head_pc             (),
    .o_dbg_desc_rd             (),
    .o_dbg_alloc_ctr           (),
    .o_dbg_alloc_lane_ctr      (),
    .o_dbg_group_ctr           (),
    .o_dbg_insert_group_ctr    (),
    .o_dbg_disp_occ_sum        (),
    .o_dbg_iq_occ_sum          (),
    .o_dbg_iqueue_occ_sum      (),
    .o_dbg_barrier_ctr         (),
    .o_dbg_group_offer_ctr     (),
    .o_dbg_prefix_eligible_ctr (),
    .o_dbg_fetch_rsp_ctr       (),
    .o_dbg_fetch_req_ctr       (),
    .o_dbg_recover_ctr         (),
    .o_dbg_ins_ctr             (),
    .o_dbg_spec_map            (),
    .o_dbg_gen_valid           (),
    .o_dbg_wb_done             (),
    .o_fab_unit_issues         (),
    .o_fab_reason_ctr          (),
    .o_fab_grant_ctr           (),
    .o_fab_stall_ctr           (),
    .o_fab_reject_ctr          (),
    .o_fab_units               (),
    .o_fab_classes             (),
    .o_fab_age_w               (),
    .o_fab_occ_w               (),
    .o_fab_unit_w              (),
    .o_fab_alloc_bank          (),
    .o_fab_bp_captured_ctr     (),
    .o_fab_bp_hit_ctr          (),
    .o_fab_bp_unauth_ctr       (),
    .o_fab_bp_flush_ctr        (),
    .o_fab_reconfig_ctr        (),
    .o_pmu_uop_insert_ctr      (),
    .o_pmu_uop_issue_ctr       (),
    .o_pmu_uop_kill_ctr        (),
    .o_pmu_dcache_txn_ctr      (),
    .o_pmu_dcache_hit_ctr      (),
    .o_pmu_dcache_miss_ctr     (),
    .o_pmu_dcache_refill_ctr   (),
    .o_pmu_dcache_wb_ctr       (),
    .o_pmu_icache_miss_ctr     (),
    .unconv_lt_en_i            (uc_lt_en_eff_c),
    .unconv_mpp_en_i           (uc_mpp_en_eff_c),
    .unconv_shadow_en_i        (uc_shadow_en_eff_c),
    .unconv_vrep_en_i          (uc_vrep_en_eff_c),
    .unconv_bctrl_en_i         (uc_bctrl_en_eff_c),
    .unconv_spec_off_i         (uc_spec_off_eff_c),
    .fe_bpu_en_i               (1'b1),
    .fe_fast_fetch_en_i        (1'b1),
    .o_fe_br_total_ctr         (),
    .o_fe_br_mispred_ctr       (),
    .o_fe_fbuf_hit_ctr         (),
    .o_fe_fbuf_miss_ctr        (),
    .o_fe_dual_push_ctr        (),
    .o_fe_empty_cyc_ctr        (),
    .o_unconv_lt_l_cnt         (),
    .o_unconv_lt_t_cnt         (),
    .o_unconv_rc_hit_cnt       (),
    .o_unconv_rc_miss_cnt      (),
    .o_unconv_fusion_pkt_cnt   (),
    .o_unconv_mpp_issued_cnt   (o_h0_unconv_mpp_issued_cnt_o),
    .o_unconv_mpp_drop_cnt     (o_h0_unconv_mpp_drop_cnt_o),
    .o_unconv_tok_val_hit_cnt  (o_h0_unconv_tok_val_hit_cnt_o),
    .o_unconv_tok_fallback_cnt (),
    .o_unconv_l0_hit_cnt       (o_h0_unconv_l0_hit_cnt_o),
    .o_unconv_l0_inv_cnt       (o_h0_unconv_l0_inv_cnt_o),
    .o_unconv_shadow_pf_cnt    (o_h0_unconv_shadow_pf_cnt_o),
    .o_unconv_vrep_comp_cnt    (),
    .o_unconv_bctrl_mode       (o_h0_unconv_bctrl_mode_o),
    .ext_admit_hold_i          (1'b0),
    .ext_borrow_wb_valid_i     (1'b0),
    .ext_borrow_wb_ev_i        ('0),
    .ext_borrow_wb_ready_o     (),
    .o_inflight_busy           (),
    .o_arch_pc                 (),
    .o_arch_asid               (),
    .o_coh_wr_valid            (),
    .o_coh_wr_addr             (),
    .o_coh_wr_bytes            (),
    .o_coh_wr_all              (),
    .o_coh_snoop_busy          (),
    .fe_policy_ovr_en_i        (1'b0),
    .fe_policy_i               (32'h0001_FFFF),
    .o_fe_policy_eff_o         (),
    .o_fe_fus_ext_ctr          (),
    .o_fe_lb_multibr_hit_ctr   (),
    .chimera_inj_ready_o       ()
  );

  mosaic_core #(
    .HART_ID  (1),
    .RESET_PC (HART1_RESET_PC)
  ) u_h1 (
    .clk                       (clk_i),
    .rst                       (h1_rst),
    .fab_dyn_i                 (1'b1),
    .fab_sched_mode_i          (2'b00),
    .cache_en_i                (dcache_en_i),
    .loc_llb_en_i              (loc_llb_en_i),
    .loc_pf_en_i               (loc_pf_en_i),
    .loc_pf_conf_thresh_i      (loc_pf_conf_thresh_i),
    .loc_snoop_all_i           (loc_snoop_all_eff),
    .lane_quota_req_i          (1'b0),
    .lane_quota_val_i          (5'd0),
    .vec_coalesce_dis_i        (1'b0),
    .imem_req_valid            (h1_imem_req_valid),
    .imem_req                  (h1_imem_req),
    .imem_req_ready            (h1_imem_req_ready),
    .imem_req_id               (h1_imem_req_id),
    .imem_req_epoch            (h1_imem_req_epoch),
    .imem_rsp_valid            (h1_imem_rsp_valid),
    .imem_rsp_ready            (h1_imem_rsp_ready),
    .imem_rsp                  (h1_imem_rsp),
    .imem_rsp_id               (h1_imem_rsp_id),
    .imem_rsp_epoch            (h1_imem_rsp_epoch),
    .imem_rsp_len              (h1_imem_rsp_len),
    .dmem_req_valid            (h1_dmem_req_valid),
    .dmem_req                  (h1_dmem_req),
    .dmem_req_ready            (h1_dmem_req_ready),
    .dmem_rsp_valid            (h1_dmem_rsp_valid),
    .dmem_rsp_ready            (h1_dmem_rsp_ready),
    .dmem_rsp                  (h1_dmem_rsp),
    .ext_write_valid           (h1_ext_write_valid),
    .ext_write_addr            (h1_ext_write_addr),
    .ext_write_bytes           (h1_ext_write_bytes),
    .o_mem_res_valid           (o_h1_res_valid_o),
    .o_mem_res_granule         (o_h1_res_granule_o),
    .o_mem_lr_ctr              (),
    .o_mem_sc_ok_ctr           (o_h1_sc_ok_ctr_o),
    .o_mem_sc_fail_ctr         (o_h1_sc_fail_ctr_o),
    .o_mem_res_ext_inval_ctr   (o_h1_res_ext_inval_ctr_o),
    .o_mem_dmem_kind           (),
    .o_mem_req_owner           (),
    .o_loc_llb_hit             (o_h1_loc_llb_hit_o),
    .o_loc_llb_miss            (),
    .o_loc_llb_bypass          (),
    .o_loc_llb_fill            (),
    .o_loc_llb_fill_refused    (),
    .o_loc_llb_inv             (o_h1_loc_llb_inv_o),
    .o_loc_mem_line            (),
    .o_loc_pf_issued           (),
    .o_loc_pf_useful           (),
    .o_loc_pf_useless          (),
    .o_loc_pf_late             (),
    .o_loc_pf_cancelled        (),
    .o_loc_pf_admitted         (),
    .o_loc_pf_fill             (),
    .o_loc_pf_fill_refused     (),
    .o_loc_pf_mem              (),
    .ev_valid                  (h1_ev_valid),
    .ev_trap                   (h1_ev_trap),
    .ev_seq                    (),
    .ev_pc                     (),
    .ev_len                    (),
    .ev_insn                   (h1_ev_insn),
    .ev_id                     (),
    .ev_reg_we                 (),
    .ev_rd                     (),
    .ev_value                  (),
    .ev_store                  (),
    .ev_store_addr             (),
    .ev_store_data             (),
    .ev_store_size             (),
    .ev_csr_we                 (),
    .ev_csr_addr               (),
    .ev_csr_value              (),
    .ev_trap_cause             (),
    .ev_trap_tval              (),
    .o_mem_lq_alloc            (),
    .o_mem_lq_issue            (),
    .o_mem_lq_done             (),
    .o_mem_lq_blocked          (),
    .o_mem_lq_fwd_bytes        (),
    .o_mem_lq_mem_bytes        (),
    .o_mem_lq_fault            (),
    .o_mem_lq_query_mismatch   (),
    .o_mem_lq_occupied         (),
    .o_mem_sq_alloc            (),
    .o_mem_sq_commit           (),
    .o_mem_sq_commit_stale     (),
    .o_mem_sq_drain            (),
    .o_mem_sq_squash           (),
    .o_mem_sq_spared           (),
    .o_mem_sq_occupied         (),
    .o_mem_sq_auth             (),
    .o_mem_sq_fault            (),
    .o_mem_lsu_txn             (),
    .o_mem_lsu_misaligned      (),
    .o_mem_lsu_access_fault    (),
    .o_mem_lsu_busy            (),
    .o_mem_ins_stall           (),
    .o_mem_squash_valid        (),
    .o_mem_dev_txn             (),
    .o_mem_ram_txn             (),
    .o_mem_dev_wait            (),
    .o_mem_dev_hold            (),
    .o_mem_dmem_dev            (),
    .o_mem_dmem_id             (),
    .o_dbg_mmio                (),
    .o_commit_ctr              (o_h1_commit_ctr_o),
    .o_illegal_ctr             (),
    .o_redirect_ctr            (),
    .o_recovering_ctr          (),
    .o_cycle_ctr               (),
    .o_c_count                 (),
    .o_c_grant_valid           (),
    .o_c_grant_uop             (),
    .o_c_alu_ctr               (),
    .o_c_branch_ctr            (),
    .o_muldiv_ctr              (),
    .o_wb_pub_valid            (),
    .o_wb_pub_index            (),
    .o_wb_pub_gen              (),
    .o_wb_pub_value            (),
    .o_wb_wr_ctr               (),
    .o_wb_wake_ctr             (),
    .o_wb_stale_ctr            (),
    .o_wb_dup_ctr              (),
    .o_wb_collision_ctr        (),
    .o_wb_drop_ctr             (),
    .o_free_count              (),
    .o_squash_not_committed_ctr(),
    .o_squash_underflow_ctr    (),
    .o_journal_overflow_ctr    (),
    .o_rob_occupied            (),
    .o_rob_free                (),
    .o_desc_live               (),
    .o_rename_boundary         (),
    .o_redir_act_ctr           (),
    .o_redir_wait_ctr          (),
    .o_redir_dead_ctr          (),
    .o_redirect_valid          (),
    .o_redirect_pc             (),
    .o_fetch_pc                (o_h1_fetch_pc_o),
    .o_squash_acc_ctr          (),
    .o_ckpt_ctr                (),
    .o_dbg_redir_bundle        (),
    .o_dbg_fetch_state         (),
    .irq_soft_i                (soc_irq_soft),
    .irq_timer_i               (soc_irq_timer),
    .irq_ext_i                 (soc_irq_ext),
    .mtime_i                   (mtime_shadow_q),
    .o_csr_mstatus             (),
    .o_csr_mtvec               (),
    .o_csr_mepc                (),
    .o_csr_mcause              (),
    .o_csr_mtval               (),
    .o_csr_mscratch            (),
    .o_csr_mie                 (),
    .o_csr_mip                 (),
    .o_csr_fcsr                (),
    .o_csr_fflags              (),
    .o_csr_frm                 (),
    .o_fp_issue_ctr            (),
    .o_fp_commit_ctr           (),
    .o_fp_flags_ctr            (),
    .o_fp_merge_ctr            (),
    .o_vec_vtype               (),
    .o_vec_vl                  (),
    .o_vec_vstart              (),
    .o_vec_vcsr                (),
    .o_vec_vlenb               (),
    .o_vec_vlmax               (),
    .o_vec_vill                (),
    .o_vec_macro_ctr           (),
    .o_vec_elem_ctr            (),
    .o_vec_trap_ctr            (),
    .o_vec_retire_ctr          (),
    .o_vec_fault_ctr           (),
    .o_vec_lsu_req_ctr         (),
    .o_vec_chain_accept_ctr    (),
    .o_vec_chain_refuse_ctr    (),
    .o_vec_desc_alloc_ctr      (),
    .o_vec_desc_release_ctr    (),
    .o_vec_alu_elems           (),
    .o_vec_alu_src_rd_ctr      (),
    .o_vec_alu_acc             (),
    .o_vec_vrf_rd_ctr          (),
    .o_vec_vrf_wr_ctr          (),
    .o_vec_vrf_bad_ctr         (),
    .o_vec_vrf_rows            (),
    .o_vec_vrf_banks           (),
    .o_vec_dbg0                (),
    .o_vec_dbg1                (),
    .o_vec_dbg2                (),
    .o_lane_quota              (),
    .o_lane_req_quota          (),
    .o_lane_gen                (),
    .o_lane_busy               (),
    .o_lane_stop_admit         (),
    .o_lane_macro_live         (),
    .o_lane_publish_ctr        (),
    .o_lane_ack_req_ctr        (),
    .o_lane_ack_ctr            (),
    .o_lane_req_mid_macro_ctr  (),
    .o_lane_pub_mid_macro_ctr  (),
    .o_lane_abort_ctr          (),
    .o_lane_elem_ctr           (),
    .o_vec_lsu_merge_ctr       (),
    .o_lane_quota_max          (),
    .o_lane_quota_reset        (),
    .o_geom_prf_banks          (),
    .o_geom_cache_line_bytes   (),
    .o_geom_cache_sets         (),
    .o_geom_cache_ways         (),
    .o_csr_wr_ctr              (),
    .o_csr_illegal_wr_ctr      (),
    .o_csr_trap_ctr            (),
    .o_csr_mret_ctr            (),
    .o_trap_valid              (o_h1_trap_valid_o),
    .o_trap_is_irq             (),
    .o_trap_cause              (o_h1_trap_cause_o),
    .o_trap_tval               (o_h1_trap_tval_o),
    .o_trap_epc                (o_h1_trap_epc_o),
    .o_trap_target             (),
    .o_mret_valid              (),
    .o_mret_target             (),
    .o_priv                    (o_h1_priv_o),
    .o_medeleg                 (),
    .o_mideleg                 (),
    .o_sret_valid              (),
    .o_sret_target             (),
    .o_sstatus                 (),
    .o_stvec                   (),
    .o_sepc                    (),
    .o_scause                  (),
    .o_stval                   (),
    .o_sscratch                (),
    .o_satp                    (o_h1_satp_o),
    .o_v                       (),
    .o_vsatp                   (),
    .o_hgatp                   (),
    .o_hstatus                 (),
    .o_vsstatus                (),
    .o_vstvec                  (),
    .o_vsepc                   (),
    .o_hedeleg                 (),
    .o_hideleg                 (),
    .o_htval                   (),
    .o_csr_sret_ctr            (),
    .o_csr_trap_s_ctr          (),
    .o_csr_priv_illegal_ctr    (),
    .o_csr_priv_change_ctr     (),
    .o_pmp_query_ctr           (),
    .o_pmp_deny_ctr            (),
    .o_pmp_fetch_deny_ctr      (),
    .o_pmp_locked_ctr          (),
    .o_pmp_store_deny_ctr      (),
    .o_pmp_data_matched        (),
    .o_pmp_data_locked         (),
    .o_pmp_fetch_matched       (),
    .o_pmp_fetch_locked        (),
    .o_csr_pmp_sel             (),
    .o_pmp_cfg                 (),
    .o_pmp_addr                (),
    .o_irq_valid               (),
    .o_irq_cause               (),
    .o_irq_ctr                 (),
    .o_wfi_halt                (o_h1_wfi_halt_o),
    .o_spurious_wake_ctr       (),
    .o_halt_cycles             (),
    .o_sys_exec_ctr            (),
    .o_exc_capture_ctr         (),
    .o_exc_gen_mismatch_ctr    (),
    .o_trap_irq_ctr            (o_h1_trap_irq_ctr_o),
    .o_sys_redirect_ctr        (),
    .o_tlb_hit_ctr             (),
    .o_tlb_miss_ctr            (),
    .o_tlb_install_ctr         (),
    .o_tlb_walk_ctr            (),
    .o_tlb_stale_ctr           (),
    .o_tlb_sfence_ctr          (),
    .o_tlb_satp_flush_ctr      (),
    .o_tlb_gen                 (),
    .o_itlb_sfence_ctr         (),
    .o_itlb_hit_ctr            (),
    .o_itlb_install_ctr        (),
    .o_dbg_deliver_valid       (),
    .o_dbg_deliver_pc          (),
    .o_dbg_deliver_bits        (),
    .o_dbg_head_valid          (),
    .o_dbg_head_complete       (),
    .o_dbg_head_index          (),
    .o_dbg_head_pc             (),
    .o_dbg_desc_rd             (),
    .o_dbg_alloc_ctr           (),
    .o_dbg_alloc_lane_ctr      (),
    .o_dbg_group_ctr           (),
    .o_dbg_insert_group_ctr    (),
    .o_dbg_disp_occ_sum        (),
    .o_dbg_iq_occ_sum          (),
    .o_dbg_iqueue_occ_sum      (),
    .o_dbg_barrier_ctr         (),
    .o_dbg_group_offer_ctr     (),
    .o_dbg_prefix_eligible_ctr (),
    .o_dbg_fetch_rsp_ctr       (),
    .o_dbg_fetch_req_ctr       (),
    .o_dbg_recover_ctr         (),
    .o_dbg_ins_ctr             (),
    .o_dbg_spec_map            (),
    .o_dbg_gen_valid           (),
    .o_dbg_wb_done             (),
    .o_fab_unit_issues         (),
    .o_fab_reason_ctr          (),
    .o_fab_grant_ctr           (),
    .o_fab_stall_ctr           (),
    .o_fab_reject_ctr          (),
    .o_fab_units               (),
    .o_fab_classes             (),
    .o_fab_age_w               (),
    .o_fab_occ_w               (),
    .o_fab_unit_w              (),
    .o_fab_alloc_bank          (),
    .o_fab_bp_captured_ctr     (),
    .o_fab_bp_hit_ctr          (),
    .o_fab_bp_unauth_ctr       (),
    .o_fab_bp_flush_ctr        (),
    .o_fab_reconfig_ctr        (),
    .o_pmu_uop_insert_ctr      (),
    .o_pmu_uop_issue_ctr       (),
    .o_pmu_uop_kill_ctr        (),
    .o_pmu_dcache_txn_ctr      (),
    .o_pmu_dcache_hit_ctr      (),
    .o_pmu_dcache_miss_ctr     (),
    .o_pmu_dcache_refill_ctr   (),
    .o_pmu_dcache_wb_ctr       (),
    .o_pmu_icache_miss_ctr     (),
    .unconv_lt_en_i            (uc_lt_en_eff_c),
    .unconv_mpp_en_i           (uc_mpp_en_eff_c),
    .unconv_shadow_en_i        (uc_shadow_en_eff_c),
    .unconv_vrep_en_i          (uc_vrep_en_eff_c),
    .unconv_bctrl_en_i         (uc_bctrl_en_eff_c),
    .unconv_spec_off_i         (uc_spec_off_eff_c),
    .fe_bpu_en_i               (1'b1),
    .fe_fast_fetch_en_i        (1'b1),
    .o_fe_br_total_ctr         (),
    .o_fe_br_mispred_ctr       (),
    .o_fe_fbuf_hit_ctr         (),
    .o_fe_fbuf_miss_ctr        (),
    .o_fe_dual_push_ctr        (),
    .o_fe_empty_cyc_ctr        (),
    .o_unconv_lt_l_cnt         (),
    .o_unconv_lt_t_cnt         (),
    .o_unconv_rc_hit_cnt       (),
    .o_unconv_rc_miss_cnt      (),
    .o_unconv_fusion_pkt_cnt   (),
    .o_unconv_mpp_issued_cnt   (o_h1_unconv_mpp_issued_cnt_o),
    .o_unconv_mpp_drop_cnt     (o_h1_unconv_mpp_drop_cnt_o),
    .o_unconv_tok_val_hit_cnt  (o_h1_unconv_tok_val_hit_cnt_o),
    .o_unconv_tok_fallback_cnt (),
    .o_unconv_l0_hit_cnt       (o_h1_unconv_l0_hit_cnt_o),
    .o_unconv_l0_inv_cnt       (o_h1_unconv_l0_inv_cnt_o),
    .o_unconv_shadow_pf_cnt    (o_h1_unconv_shadow_pf_cnt_o),
    .o_unconv_vrep_comp_cnt    (),
    .o_unconv_bctrl_mode       (o_h1_unconv_bctrl_mode_o),
    .ext_admit_hold_i          (1'b0),
    .ext_borrow_wb_valid_i     (1'b0),
    .ext_borrow_wb_ev_i        ('0),
    .ext_borrow_wb_ready_o     (),
    .o_inflight_busy           (),
    .o_arch_pc                 (),
    .o_arch_asid               (),
    .o_coh_wr_valid            (),
    .o_coh_wr_addr             (),
    .o_coh_wr_bytes            (),
    .o_coh_wr_all              (),
    .o_coh_snoop_busy          (),
    .fe_policy_ovr_en_i        (1'b0),
    .fe_policy_i               (32'h0001_FFFF),
    .o_fe_policy_eff_o         (),
    .o_fe_fus_ext_ctr          (),
    .o_fe_lb_multibr_hit_ctr   (),
    .chimera_inj_ready_o       ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // --------------------------------------------------------------------------
  // Instruction Side: 2x mosaic_icache + adapters -> mosaic_soc m1 port
  // --------------------------------------------------------------------------
  logic        ic0_fence_i, ic0_req_valid, ic0_req_ready, ic0_req_cacheable;
  logic [63:0] ic0_req_addr;
  logic        ic0_rsp_valid, ic0_rsp_ready, ic0_rsp_fault;
  logic [63:0] ic0_rsp_rdata;
  logic        ic0_mem_req_valid, ic0_mem_req_ready;
  logic [63:0] ic0_mem_req_addr;
  logic [2:0]  ic0_mem_req_size;
  logic        ic0_mem_rsp_valid, ic0_mem_rsp_ready, ic0_mem_rsp_fault;
  logic [63:0] ic0_mem_rsp_rdata;

  logic        ic1_fence_i, ic1_req_valid, ic1_req_ready, ic1_req_cacheable;
  logic [63:0] ic1_req_addr;
  logic        ic1_rsp_valid, ic1_rsp_ready, ic1_rsp_fault;
  logic [63:0] ic1_rsp_rdata;
  logic        ic1_mem_req_valid, ic1_mem_req_ready;
  logic [63:0] ic1_mem_req_addr;
  logic [2:0]  ic1_mem_req_size;
  logic        ic1_mem_rsp_valid, ic1_mem_rsp_ready, ic1_mem_rsp_fault;
  logic [63:0] ic1_mem_rsp_rdata;

  // Per-hart retire FENCE.I detection
  logic h0_ret_fencei_c, h1_ret_fencei_c;
  always_comb begin
    h0_ret_fencei_c = 1'b0;
    h1_ret_fencei_c = 1'b0;
    for (int unsigned k = 0; k < SYS_RET_N; k++) begin
      if (h0_ev_valid[k] && !h0_ev_trap[k] &&
          (h0_ev_insn[k*32 +: 7] == mosaic_pkg::OP_MISC_MEM) &&
          (h0_ev_insn[k*32 + 12 +: 3] == 3'b001)) begin
        h0_ret_fencei_c = 1'b1;
      end
      if (h1_ev_valid[k] && !h1_ev_trap[k] &&
          (h1_ev_insn[k*32 +: 7] == mosaic_pkg::OP_MISC_MEM) &&
          (h1_ev_insn[k*32 + 12 +: 3] == 3'b001)) begin
        h1_ret_fencei_c = 1'b1;
      end
    end
  end

  // Hart 0 I-cache adapter FSM (handles unaligned PCs, RVC 16-bit & 6-mod-8 straddles)
  logic [2:0]              ica0_state_q;
  logic [63:0]             ica0_addr_q;
  logic [SYS_REQ_ID_W-1:0] ica0_id_q;
  logic [SYS_EPOCH_W-1:0]  ica0_epoch_q;
  logic [15:0]             ica0_lo16_q;
  logic [2:0]              ica0_size_q;
  logic [63:0]             ica0_rsp_data_q;
  logic                    ica0_rsp_fault_q;
  logic [2:0]              ica0_rsp_len_q;
  logic                    ica0_fence_pend_q;
  logic [63:0]             ica0_next_dw_addr_c;

  assign ic0_fence_i = ica0_fence_pend_q && (ica0_state_q == ICA_IDLE);
  assign h0_imem_req_ready = (ica0_state_q == ICA_IDLE) && !ica0_fence_pend_q && !icache_flush_i[0];
  assign ica0_next_dw_addr_c = {ica0_addr_q[63:3], 3'b000} + 64'd8;

  always_comb begin
    ic0_req_valid     = 1'b0;
    ic0_req_addr      = 64'd0;
    ic0_req_cacheable = 1'b0;
    ic0_rsp_ready     = 1'b0;
    h0_imem_rsp_valid = 1'b0;
    h0_imem_rsp.rdata = 64'd0;
    h0_imem_rsp.fault = 1'b0;
    h0_imem_rsp_id    = ica0_id_q;
    h0_imem_rsp_epoch = ica0_epoch_q;
    h0_imem_rsp_len   = ica0_rsp_len_q;

    if (ica0_state_q == ICA_REQ1) begin
      ic0_req_valid     = 1'b1;
      ic0_req_addr      = {ica0_addr_q[63:3], 3'b000};
      ic0_req_cacheable = icache_en_i && is_ram_addr(ica0_addr_q);
    end else if (ica0_state_q == ICA_REQ2) begin
      ic0_req_valid     = 1'b1;
      ic0_req_addr      = ica0_next_dw_addr_c;
      ic0_req_cacheable = icache_en_i && is_ram_addr(ica0_next_dw_addr_c);
    end else if ((ica0_state_q == ICA_WAIT1) || (ica0_state_q == ICA_WAIT2)) begin
      ic0_rsp_ready     = 1'b1;
    end else if (ica0_state_q == ICA_DELIVER) begin
      h0_imem_rsp_valid = 1'b1;
      h0_imem_rsp.rdata = ica0_rsp_data_q;
      h0_imem_rsp.fault = ica0_rsp_fault_q;
    end
  end

  always_ff @(posedge clk_i) begin
    if (h0_rst) begin
      ica0_state_q      <= ICA_IDLE;
      ica0_addr_q       <= 64'd0;
      ica0_id_q         <= {SYS_REQ_ID_W{1'b0}};
      ica0_epoch_q      <= {SYS_EPOCH_W{1'b0}};
      ica0_lo16_q       <= 16'd0;
      ica0_size_q       <= mosaic_pkg::SZ_WORD;
      ica0_rsp_data_q   <= 64'd0;
      ica0_rsp_fault_q  <= 1'b0;
      ica0_rsp_len_q    <= 3'd4;
      ica0_fence_pend_q <= 1'b0;
    end else begin
      if (h0_ret_fencei_c || icache_flush_i[0]) begin
        ica0_fence_pend_q <= 1'b1;
      end else if ((ica0_state_q == ICA_IDLE) && ica0_fence_pend_q) begin
        ica0_fence_pend_q <= 1'b0;
      end

      case (ica0_state_q)
        ICA_IDLE: begin
          if (h0_imem_req_valid && h0_imem_req_ready) begin
            ica0_addr_q  <= h0_imem_req.addr;
            ica0_size_q  <= h0_imem_req.size;
            ica0_id_q    <= h0_imem_req_id;
            ica0_epoch_q <= h0_imem_req_epoch;
            ica0_state_q <= ICA_REQ1;
          end
        end
        ICA_REQ1: begin
          if (ic0_req_valid && ic0_req_ready) begin
            ica0_state_q <= ICA_WAIT1;
          end
        end
        ICA_WAIT1: begin
          if (ic0_rsp_valid) begin
            /* verilator lint_off UNUSEDSIGNAL */
            logic [63:0] shifted_dw;
            /* verilator lint_on UNUSEDSIGNAL */
            shifted_dw = ic0_rsp_rdata >> ({3'b000, ica0_addr_q[2:0]} * 6'd8);
            if (!ic0_rsp_fault && (ica0_size_q == mosaic_pkg::SZ_DBL) && (ica0_addr_q[2:0] == 3'd0)) begin
              ica0_rsp_fault_q <= 1'b0;
              ica0_rsp_data_q  <= ic0_rsp_rdata;
              ica0_rsp_len_q   <= 3'd4;
              ica0_state_q     <= ICA_DELIVER;
            end else if (!ic0_rsp_fault && (ica0_addr_q[2:0] == 3'd6) && (shifted_dw[1:0] == 2'b11)) begin
              ica0_lo16_q  <= shifted_dw[15:0];
              ica0_state_q <= ICA_REQ2;
            end else begin
              ica0_rsp_fault_q <= ic0_rsp_fault;
              ica0_rsp_data_q  <= ic0_rsp_fault ? 64'd0 : {32'd0, shifted_dw[31:0]};
              ica0_rsp_len_q   <= (shifted_dw[1:0] != 2'b11) ? 3'd2 : 3'd4;
              ica0_state_q     <= ICA_DELIVER;
            end
          end
        end
        ICA_REQ2: begin
          if (ic0_req_valid && ic0_req_ready) begin
            ica0_state_q <= ICA_WAIT2;
          end
        end
        ICA_WAIT2: begin
          if (ic0_rsp_valid) begin
            ica0_rsp_fault_q <= ic0_rsp_fault;
            ica0_rsp_data_q  <= ic0_rsp_fault ? 64'd0 : {32'd0, ic0_rsp_rdata[15:0], ica0_lo16_q};
            ica0_rsp_len_q   <= 3'd4;
            ica0_state_q     <= ICA_DELIVER;
          end
        end
        ICA_DELIVER: begin
          if (h0_imem_rsp_ready) begin
            ica0_state_q <= ICA_IDLE;
          end
        end
        default: begin
          ica0_state_q <= ICA_IDLE;
        end
      endcase
    end
  end

  // Hart 1 I-cache adapter FSM
  logic [2:0]              ica1_state_q;
  logic [63:0]             ica1_addr_q;
  logic [SYS_REQ_ID_W-1:0] ica1_id_q;
  logic [SYS_EPOCH_W-1:0]  ica1_epoch_q;
  logic [15:0]             ica1_lo16_q;
  logic [2:0]              ica1_size_q;
  logic [63:0]             ica1_rsp_data_q;
  logic                    ica1_rsp_fault_q;
  logic [2:0]              ica1_rsp_len_q;
  logic                    ica1_fence_pend_q;
  logic [63:0]             ica1_next_dw_addr_c;

  assign ic1_fence_i = ica1_fence_pend_q && (ica1_state_q == ICA_IDLE);
  assign h1_imem_req_ready = (ica1_state_q == ICA_IDLE) && !ica1_fence_pend_q && !icache_flush_i[1];
  assign ica1_next_dw_addr_c = {ica1_addr_q[63:3], 3'b000} + 64'd8;

  always_comb begin
    ic1_req_valid     = 1'b0;
    ic1_req_addr      = 64'd0;
    ic1_req_cacheable = 1'b0;
    ic1_rsp_ready     = 1'b0;
    h1_imem_rsp_valid = 1'b0;
    h1_imem_rsp.rdata = 64'd0;
    h1_imem_rsp.fault = 1'b0;
    h1_imem_rsp_id    = ica1_id_q;
    h1_imem_rsp_epoch = ica1_epoch_q;
    h1_imem_rsp_len   = ica1_rsp_len_q;

    if (ica1_state_q == ICA_REQ1) begin
      ic1_req_valid     = 1'b1;
      ic1_req_addr      = {ica1_addr_q[63:3], 3'b000};
      ic1_req_cacheable = icache_en_i && is_ram_addr(ica1_addr_q);
    end else if (ica1_state_q == ICA_REQ2) begin
      ic1_req_valid     = 1'b1;
      ic1_req_addr      = ica1_next_dw_addr_c;
      ic1_req_cacheable = icache_en_i && is_ram_addr(ica1_next_dw_addr_c);
    end else if ((ica1_state_q == ICA_WAIT1) || (ica1_state_q == ICA_WAIT2)) begin
      ic1_rsp_ready     = 1'b1;
    end else if (ica1_state_q == ICA_DELIVER) begin
      h1_imem_rsp_valid = 1'b1;
      h1_imem_rsp.rdata = ica1_rsp_data_q;
      h1_imem_rsp.fault = ica1_rsp_fault_q;
    end
  end

  always_ff @(posedge clk_i) begin
    if (h1_rst) begin
      ica1_state_q      <= ICA_IDLE;
      ica1_addr_q       <= 64'd0;
      ica1_id_q         <= {SYS_REQ_ID_W{1'b0}};
      ica1_epoch_q      <= {SYS_EPOCH_W{1'b0}};
      ica1_lo16_q       <= 16'd0;
      ica1_size_q       <= mosaic_pkg::SZ_WORD;
      ica1_rsp_data_q   <= 64'd0;
      ica1_rsp_fault_q  <= 1'b0;
      ica1_rsp_len_q    <= 3'd4;
      ica1_fence_pend_q <= 1'b0;
    end else begin
      if (h1_ret_fencei_c || icache_flush_i[1]) begin
        ica1_fence_pend_q <= 1'b1;
      end else if ((ica1_state_q == ICA_IDLE) && ica1_fence_pend_q) begin
        ica1_fence_pend_q <= 1'b0;
      end

      case (ica1_state_q)
        ICA_IDLE: begin
          if (h1_imem_req_valid && h1_imem_req_ready) begin
            ica1_addr_q  <= h1_imem_req.addr;
            ica1_size_q  <= h1_imem_req.size;
            ica1_id_q    <= h1_imem_req_id;
            ica1_epoch_q <= h1_imem_req_epoch;
            ica1_state_q <= ICA_REQ1;
          end
        end
        ICA_REQ1: begin
          if (ic1_req_valid && ic1_req_ready) begin
            ica1_state_q <= ICA_WAIT1;
          end
        end
        ICA_WAIT1: begin
          if (ic1_rsp_valid) begin
            /* verilator lint_off UNUSEDSIGNAL */
            logic [63:0] shifted_dw;
            /* verilator lint_on UNUSEDSIGNAL */
            shifted_dw = ic1_rsp_rdata >> ({3'b000, ica1_addr_q[2:0]} * 6'd8);
            if (!ic1_rsp_fault && (ica1_size_q == mosaic_pkg::SZ_DBL) && (ica1_addr_q[2:0] == 3'd0)) begin
              ica1_rsp_fault_q <= 1'b0;
              ica1_rsp_data_q  <= ic1_rsp_rdata;
              ica1_rsp_len_q   <= 3'd4;
              ica1_state_q     <= ICA_DELIVER;
            end else if (!ic1_rsp_fault && (ica1_addr_q[2:0] == 3'd6) && (shifted_dw[1:0] == 2'b11)) begin
              ica1_lo16_q  <= shifted_dw[15:0];
              ica1_state_q <= ICA_REQ2;
            end else begin
              ica1_rsp_fault_q <= ic1_rsp_fault;
              ica1_rsp_data_q  <= ic1_rsp_fault ? 64'd0 : {32'd0, shifted_dw[31:0]};
              ica1_rsp_len_q   <= (shifted_dw[1:0] != 2'b11) ? 3'd2 : 3'd4;
              ica1_state_q     <= ICA_DELIVER;
            end
          end
        end
        ICA_REQ2: begin
          if (ic1_req_valid && ic1_req_ready) begin
            ica1_state_q <= ICA_WAIT2;
          end
        end
        ICA_WAIT2: begin
          if (ic1_rsp_valid) begin
            ica1_rsp_fault_q <= ic1_rsp_fault;
            ica1_rsp_data_q  <= ic1_rsp_fault ? 64'd0 : {32'd0, ic1_rsp_rdata[15:0], ica1_lo16_q};
            ica1_rsp_len_q   <= 3'd4;
            ica1_state_q     <= ICA_DELIVER;
          end
        end
        ICA_DELIVER: begin
          if (h1_imem_rsp_ready) begin
            ica1_state_q <= ICA_IDLE;
          end
        end
        default: begin
          ica1_state_q <= ICA_IDLE;
        end
      endcase
    end
  end

  mosaic_icache #(
    .SETS       (ICACHE_SETS),
    .WAYS       (ICACHE_WAYS),
    .LINE_BYTES (ICACHE_LINE_BYTES),
    .ADDR_WIDTH (64),
    .DATA_WIDTH (64)
  ) u_icache0 (
    .clk             (clk_i),
    .rst_n           (~h0_rst),
    .fence_i_i       (ic0_fence_i),
    .req_valid_i     (ic0_req_valid),
    .req_ready_o     (ic0_req_ready),
    .req_addr_i      (ic0_req_addr),
    .req_size_i      (mosaic_pkg::SZ_DBL),
    .req_cacheable_i (ic0_req_cacheable),
    .req_cancel_i    (1'b0),
    .rsp_valid_o     (ic0_rsp_valid),
    .rsp_ready_i     (ic0_rsp_ready),
    .rsp_rdata_o     (ic0_rsp_rdata),
    .rsp_fault_o     (ic0_rsp_fault),
    .mem_req_valid_o (ic0_mem_req_valid),
    .mem_req_ready_i (ic0_mem_req_ready),
    .mem_req_addr_o  (ic0_mem_req_addr),
    .mem_req_size_o  (ic0_mem_req_size),
    .mem_rsp_valid_i (ic0_mem_rsp_valid),
    .mem_rsp_ready_o (ic0_mem_rsp_ready),
    .mem_rsp_rdata_i (ic0_mem_rsp_rdata),
    .mem_rsp_fault_i (ic0_mem_rsp_fault),
    .hit_ctr_o       (o_icache0_hit_ctr_o),
    .miss_ctr_o      (o_icache0_miss_ctr_o),
    .bypass_ctr_o    (o_icache0_bypass_ctr_o),
    .fencei_ctr_o    (o_icache0_fencei_ctr_o)
  );

  mosaic_icache #(
    .SETS       (ICACHE_SETS),
    .WAYS       (ICACHE_WAYS),
    .LINE_BYTES (ICACHE_LINE_BYTES),
    .ADDR_WIDTH (64),
    .DATA_WIDTH (64)
  ) u_icache1 (
    .clk             (clk_i),
    .rst_n           (~h1_rst),
    .fence_i_i       (ic1_fence_i),
    .req_valid_i     (ic1_req_valid),
    .req_ready_o     (ic1_req_ready),
    .req_addr_i      (ic1_req_addr),
    .req_size_i      (mosaic_pkg::SZ_DBL),
    .req_cacheable_i (ic1_req_cacheable),
    .req_cancel_i    (1'b0),
    .rsp_valid_o     (ic1_rsp_valid),
    .rsp_ready_i     (ic1_rsp_ready),
    .rsp_rdata_o     (ic1_rsp_rdata),
    .rsp_fault_o     (ic1_rsp_fault),
    .mem_req_valid_o (ic1_mem_req_valid),
    .mem_req_ready_i (ic1_mem_req_ready),
    .mem_req_addr_o  (ic1_mem_req_addr),
    .mem_req_size_o  (ic1_mem_req_size),
    .mem_rsp_valid_i (ic1_mem_rsp_valid),
    .mem_rsp_ready_o (ic1_mem_rsp_ready),
    .mem_rsp_rdata_i (ic1_mem_rsp_rdata),
    .mem_rsp_fault_i (ic1_mem_rsp_fault),
    .hit_ctr_o       (o_icache1_hit_ctr_o),
    .miss_ctr_o      (o_icache1_miss_ctr_o),
    .bypass_ctr_o    (o_icache1_bypass_ctr_o),
    .fencei_ctr_o    (o_icache1_fencei_ctr_o)
  );

  // Round-robin arbiter from icache0 & icache1 -> mosaic_soc m1 instruction port
  logic        m1_req_valid, m1_req_ready;
  logic [63:0] m1_req_addr;
  logic [2:0]  m1_req_size;
  logic [3:0]  m1_req_id;
  logic        m1_rsp_valid, m1_rsp_ready, m1_rsp_fault;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0]  m1_rsp_err;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] m1_rsp_rdata;
  logic [3:0]  m1_rsp_id;

  logic m1_rr_q;
  logic m1_pick_c;
  logic m0_soc_req_valid, m0_soc_req_ready;
  logic m1_soc_req_valid, m1_soc_req_ready, m1_soc_rsp_ready;
  logic soc_dlv0_fire_c, soc_dlv1_fire_c, soc_any_dlv_c;

  // Non-looping ready/grant: ic0 ready uses only !ic1 or m1_rr_q==0 (never ic0_mem_req_valid)
  always_comb begin
    ic0_mem_req_ready = m1_req_ready && (!m1_rr_q || !ic1_mem_req_valid);
    ic1_mem_req_ready = m1_req_ready && ( m1_rr_q || !ic0_mem_req_valid);
    m1_pick_c = ic0_mem_req_valid && (!m1_rr_q || !ic1_mem_req_valid) ? 1'b0 : 1'b1;
    m1_req_valid = ic0_mem_req_valid || ic1_mem_req_valid;
    m1_req_addr  = (m1_pick_c == 1'b0) ? ic0_mem_req_addr : ic1_mem_req_addr;
    m1_req_size  = (m1_pick_c == 1'b0) ? ic0_mem_req_size : ic1_mem_req_size;
    m1_req_id    = (m1_pick_c == 1'b0) ? 4'd0             : 4'd1;

    // Gate icache response visibility cleanly behind SoC single-event-per-cycle guard
    ic0_mem_rsp_valid = m1_rsp_valid && !soc_dlv0_fire_c && (m1_rsp_id == 4'd0);
    ic0_mem_rsp_rdata = m1_rsp_rdata;
    ic0_mem_rsp_fault = m1_rsp_fault;

    ic1_mem_rsp_valid = m1_rsp_valid && !soc_dlv0_fire_c && (m1_rsp_id == 4'd1);
    ic1_mem_rsp_rdata = m1_rsp_rdata;
    ic1_mem_rsp_fault = m1_rsp_fault;

    m1_rsp_ready = (m1_rsp_id == 4'd0) ? ic0_mem_rsp_ready :
                   (m1_rsp_id == 4'd1) ? ic1_mem_rsp_ready : 1'b1;
  end

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      m1_rr_q <= 1'b0;
    end else if (m1_req_valid && m1_req_ready) begin
      m1_rr_q <= ~m1_pick_c;
    end
  end

  // --------------------------------------------------------------------------
  // LoomRV Accelerator Port
  // --------------------------------------------------------------------------
  logic        accel_coh_req_valid, accel_coh_req_ready;
  logic        accel_coh_req_hart;
  logic [2:0]  accel_coh_req_op;
  logic [63:0] accel_coh_req_addr, accel_coh_req_wdata;
  logic [7:0]  accel_coh_req_wstrb;
  logic        accel_coh_resp_valid;

  mosaic_accel_port #(
    .HART_W      (2),
    .EPOCH_W     (16),
    .MAX_CREDITS (ACCEL_MAX_CREDITS),
    .TARGET_W    (4),
    .OPCODE_W    (8),
    .ADDR_WIDTH  (64),
    .DATA_WIDTH  (64)
  ) u_accel_port (
    .clk                   (clk_i),
    .rst_n                 (accel_rst_n_w),
    .max_credits_i         (accel_max_credits_i),
    .cmd_valid_i           (accel_cmd_valid_i),
    .cmd_ready_o           (accel_cmd_ready_o),
    .cmd_hart_i            (accel_cmd_hart_i),
    .cmd_epoch_i           (accel_cmd_epoch_i),
    .cmd_opcode_i          (accel_cmd_opcode_i),
    .cmd_ext_amo_i         (accel_cmd_ext_amo_i),
    .cmd_addr_i            (accel_cmd_addr_i),
    .cmd_arg_i             (accel_cmd_arg_i),
    .cmd_reject_o          (accel_cmd_reject_o),
    .ext_cmd_valid_o       (accel_ext_cmd_valid_o),
    .ext_cmd_ready_i       (accel_ext_cmd_ready_i),
    .ext_cmd_hart_o        (accel_ext_cmd_hart_o),
    .ext_cmd_epoch_o       (accel_ext_cmd_epoch_o),
    .ext_cmd_ticket_o      (accel_ext_cmd_ticket_o),
    .ext_cmd_opcode_o      (accel_ext_cmd_opcode_o),
    .ext_cmd_amo_o         (accel_ext_cmd_amo_o),
    .ext_cmd_addr_o        (accel_ext_cmd_addr_o),
    .ext_cmd_arg_o         (accel_ext_cmd_arg_o),
    .done_valid_i          (accel_done_valid_i),
    .done_ready_o          (accel_done_ready_o),
    .done_epoch_i          (accel_done_epoch_i),
    .done_ticket_i         (accel_done_ticket_i),
    .reshape_req_i         (accel_reshape_req_i),
    .reshape_ready_o       (accel_reshape_ready_o),
    .reshape_new_hart_i    (accel_reshape_new_hart_i),
    .reshape_target_mask_i (accel_reshape_target_mask_i),
    .reshape_export_req_o  (accel_reshape_export_req_o),
    .reshape_export_ack_i  (accel_reshape_export_ack_i),
    .reshape_scrub_req_o   (accel_reshape_scrub_req_o),
    .reshape_scrub_ack_i   (accel_reshape_scrub_ack_i),
    .reshape_import_req_o  (accel_reshape_import_req_o),
    .reshape_import_ack_i  (accel_reshape_import_ack_i),
    .reshape_state_o       (accel_reshape_state_o),
    .reshape_gen_o         (accel_reshape_gen_o),
    .reshape_active_mask_o (accel_reshape_active_mask_o),
    .reshape_done_o        (accel_reshape_done_o),
    .dma_wr_valid_i        (accel_dma_wr_valid_i),
    .dma_wr_ready_o        (accel_dma_wr_ready_o),
    .dma_wr_addr_i         (accel_dma_wr_addr_i),
    .dma_wr_data_i         (accel_dma_wr_data_i),
    .dma_wr_wstrb_i        (accel_dma_wr_wstrb_i),
    .dma_wr_ack_o          (accel_dma_wr_ack_o),
    .coh_req_valid_o       (accel_coh_req_valid),
    .coh_req_ready_i       (accel_coh_req_ready),
    .coh_req_hart_o        (accel_coh_req_hart),
    .coh_req_op_o          (accel_coh_req_op),
    .coh_req_addr_o        (accel_coh_req_addr),
    .coh_req_wdata_o       (accel_coh_req_wdata),
    .coh_req_wstrb_o       (accel_coh_req_wstrb),
    .coh_resp_valid_i      (accel_coh_resp_valid),
    .owner_hart_o          (o_accel_owner_hart_o),
    .owner_epoch_o         (o_accel_owner_epoch_o),
    .active_tickets_o      (o_accel_active_tickets_o),
    .cmd_accept_ctr_o      (o_accel_cmd_accept_ctr_o),
    .reject_epoch_ctr_o    (o_accel_reject_epoch_ctr_o),
    .stale_done_ctr_o      (o_accel_stale_done_ctr_o),
    .dma_wr_ctr_o          (o_accel_dma_wr_ctr_o)
  );

  // --------------------------------------------------------------------------
  // Coherence Directory and Unified Data-Side Sequencer -> mosaic_soc m0
  // --------------------------------------------------------------------------
  logic        coh_req_valid, coh_req_ready, coh_req_hart;
  logic [2:0]  coh_req_op;
  logic [63:0] coh_req_addr, coh_req_wdata;
  logic [7:0]  coh_req_wstrb;

  logic        coh_snoop_inv_valid, coh_snoop_need_wb, coh_snoop_ack;
  logic [1:0]  coh_snoop_inv_targets;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] coh_snoop_inv_addr;
  logic [63:0] coh_llb_inv_addr;
  logic        coh_resp_hart;
  logic [2:0]  coh_resp_op;
  logic [63:0] coh_resp_addr, coh_resp_rdata;
  logic        coh_resp_owner, coh_resp_dirty;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        coh_llb_inv_valid;
  logic        coh_resp_valid;
  logic [15:0] coh_resp_version;
  logic [1:0]  coh_resp_state, coh_resp_sharers;

  mosaic_coherence_dir #(
    .NUM_LINES  (COH_NUM_LINES),
    .LINE_WORDS (8)
  ) u_coh_dir (
    .clk                 (clk_i),
    .rst_n               (coh_rst_n_w),
    .req_valid_i         (coh_req_valid),
    .req_ready_o         (coh_req_ready),
    .req_hart_i          (coh_req_hart),
    .req_op_i            (coh_req_op),
    .req_addr_i          (coh_req_addr),
    .req_wdata_i         (coh_req_wdata),
    .req_wstrb_i         (coh_req_wstrb),
    .snoop_inv_valid_o   (coh_snoop_inv_valid),
    .snoop_inv_targets_o (coh_snoop_inv_targets),
    .snoop_need_wb_o     (coh_snoop_need_wb),
    .snoop_inv_addr_o    (coh_snoop_inv_addr),
    .snoop_ack_i         (coh_snoop_ack),
    .snoop_wb_valid_i    (1'b0),
    .snoop_wb_word_idx_i (3'd0),
    .snoop_wb_data_i     (64'd0),
    .llb_inv_valid_o     (coh_llb_inv_valid),
    .llb_inv_addr_o      (coh_llb_inv_addr),
    .resp_valid_o        (coh_resp_valid),
    .resp_hart_o         (coh_resp_hart),
    .resp_op_o           (coh_resp_op),
    .resp_addr_o         (coh_resp_addr),
    .resp_rdata_o        (coh_resp_rdata),
    .resp_version_o      (coh_resp_version),
    .resp_state_o        (coh_resp_state),
    .resp_sharers_o      (coh_resp_sharers),
    .resp_owner_o        (coh_resp_owner),
    .resp_dirty_o        (coh_resp_dirty),
    .transient_busy_o    (o_coh_transient_busy_o)
  );

  // Unified data-side arbiter & sequencer state
  logic [2:0]  dm_state_q;
  logic [1:0]  dm_rr_q;
  logic [1:0]  dm_lat_src_q;
  logic        dm_lat_we_q;
  logic [63:0] dm_lat_addr_q;
  logic [2:0]  dm_lat_size_q;
  logic [7:0]  dm_lat_wstrb_q;
  logic [63:0] dm_lat_wdata_q;
  logic        dm_lat_amo_q;
  logic [2:0]  dm_lat_coh_op_q;
  logic        dm_lat_coh_hart_q;
  logic [63:0] dm_lat_rdata_q;
  logic        dm_lat_fault_q;
  logic [1:0]  dm_snoop_sent_q;

  // Atomic RMW Beat 1 -> Beat 2 lock across harts / DMA / host
  logic        amo_lock_q;
  logic        amo_lock_hart_q;
  logic [4:0]  amo_lock_timer_q;

  // Counters / coherence observability registers
  logic [31:0] coh_req_ctr_q, coh_snoop_inv_ctr_q, coh_llb_inv_ctr_q;
  logic [1:0]  coh_last_state_q, coh_last_sharers_q;
  logic [15:0] coh_last_version_q;

  assign o_coh_req_ctr_o       = coh_req_ctr_q;
  assign o_coh_snoop_inv_ctr_o = coh_snoop_inv_ctr_q;
  assign o_coh_llb_inv_ctr_o   = coh_llb_inv_ctr_q;
  assign o_coh_last_state_o    = coh_last_state_q;
  assign o_coh_last_sharers_o  = coh_last_sharers_q;
  assign o_coh_last_version_o  = coh_last_version_q;

  // Non-looping 4-source round-robin arbiter in DM_IDLE
  logic [3:0] dm_req_v_c;
  logic [3:0] dm_elig_c;
  logic [3:0] dm_cand_c;
  logic [3:0] dm_higher_busy_c;
  logic [3:0] dm_ready_c;
  logic [3:0] dm_accept_c;
  logic       dm_any_accept_c;
  logic [1:0] dm_win_src_c;

  always_comb begin
    dm_req_v_c[SRC_HOST] = host_req_valid_i;
    dm_req_v_c[SRC_DMA]  = accel_coh_req_valid;
    dm_req_v_c[SRC_H0]   = h0_dmem_req_valid && hart_en_i[0];
    dm_req_v_c[SRC_H1]   = h1_dmem_req_valid && hart_en_i[1];

    dm_elig_c[SRC_HOST]  = !amo_lock_q;
    dm_elig_c[SRC_DMA]   = !amo_lock_q;
    dm_elig_c[SRC_H0]    = !amo_lock_q || !amo_lock_hart_q;
    dm_elig_c[SRC_H1]    = !amo_lock_q ||  amo_lock_hart_q;

    dm_cand_c = dm_req_v_c & dm_elig_c;

    dm_higher_busy_c = 4'b0000;
    begin
      logic [1:0] p0, p1, p2, p3;
      p0 = dm_rr_q;
      p1 = dm_rr_q + 2'd1;
      p2 = dm_rr_q + 2'd2;
      p3 = dm_rr_q + 2'd3;
      dm_higher_busy_c[p0] = 1'b0;
      dm_higher_busy_c[p1] = dm_cand_c[p0];
      dm_higher_busy_c[p2] = dm_cand_c[p0] | dm_cand_c[p1];
      dm_higher_busy_c[p3] = dm_cand_c[p0] | dm_cand_c[p1] | dm_cand_c[p2];
    end

    for (int unsigned s = 0; s < 4; s++) begin
      dm_ready_c[s]  = (dm_state_q == DM_IDLE) && dm_elig_c[s] && !dm_higher_busy_c[s];
      dm_accept_c[s] = dm_req_v_c[s] && dm_ready_c[s];
    end

    dm_any_accept_c = |dm_accept_c;
    dm_win_src_c    = SRC_HOST;
    if (dm_accept_c[SRC_DMA]) begin
      dm_win_src_c = SRC_DMA;
    end else if (dm_accept_c[SRC_H0]) begin
      dm_win_src_c = SRC_H0;
    end else if (dm_accept_c[SRC_H1]) begin
      dm_win_src_c = SRC_H1;
    end
  end

  assign host_req_ready_o    = dm_ready_c[SRC_HOST];
  assign accel_coh_req_ready = dm_ready_c[SRC_DMA];
  assign h0_dmem_req_ready   = dm_ready_c[SRC_H0];
  assign h1_dmem_req_ready   = dm_ready_c[SRC_H1];

  // m0 -> mosaic_soc request/response wires
  logic        m0_req_valid, m0_req_ready;
  logic        m0_rsp_valid, m0_rsp_ready, m0_rsp_fault;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0]  m0_rsp_err;
  logic [3:0]  m0_rsp_id;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] m0_rsp_rdata;

  // Core external write coherence snoop forwarding (gated by mutant define)
  logic        h0_inval_fire_c, h1_inval_fire_c;
  logic [3:0]  inval_nbytes_c;

  always_comb begin
    inval_nbytes_c  = size_to_nbytes(dm_lat_size_q);
    h0_inval_fire_c = 1'b0;
    h1_inval_fire_c = 1'b0;

    if (dm_state_q == DM_COH_WAIT) begin
      if (coh_snoop_inv_valid) begin
        if (coh_snoop_inv_targets[0] && !dm_snoop_sent_q[0]) begin
          h0_inval_fire_c = 1'b1;
        end
        if (coh_snoop_inv_targets[1] && !dm_snoop_sent_q[1]) begin
          h1_inval_fire_c = 1'b1;
        end
      end
      if (coh_resp_valid && coh_llb_inv_valid && (dm_lat_src_q == SRC_DMA)) begin
        if (!dm_snoop_sent_q[0]) begin
          h0_inval_fire_c = 1'b1;
        end
        if (!dm_snoop_sent_q[1]) begin
          h1_inval_fire_c = 1'b1;
        end
      end
    end
  end

`ifdef MOSAIC_SYS_MUTANT_NO_COH_SNOOP
  // NEGATIVE CONTROL: suppress all coherence snoops / ext_write invalidations to both cores
  /* verilator lint_off UNUSEDSIGNAL */
  logic mut_no_coh_sink_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign mut_no_coh_sink_c  = loc_snoop_all_i | h0_inval_fire_c | h1_inval_fire_c | (|inval_nbytes_c);
  assign h0_ext_write_valid = 1'b0;
  assign h0_ext_write_addr  = 64'd0;
  assign h0_ext_write_bytes = 4'd0;
  assign h1_ext_write_valid = 1'b0;
  assign h1_ext_write_addr  = 64'd0;
  assign h1_ext_write_bytes = 4'd0;
  assign loc_snoop_all_eff  = 1'b0;
`else
  assign h0_ext_write_valid = h0_inval_fire_c;
  assign h0_ext_write_addr  = dm_lat_addr_q;
  assign h0_ext_write_bytes = inval_nbytes_c;
  assign h1_ext_write_valid = h1_inval_fire_c;
  assign h1_ext_write_addr  = dm_lat_addr_q;
  assign h1_ext_write_bytes = inval_nbytes_c;
  assign loc_snoop_all_eff  = loc_snoop_all_i;
`endif

  // Ignore snoop_need_wb (write-through backing RAM guarantees up-to-date memory)
  logic coh_unused_wb_c;
  assign coh_unused_wb_c = coh_snoop_need_wb;

  always_comb begin
    coh_req_valid        = (dm_state_q == DM_COH_REQ);
    coh_req_hart         = dm_lat_coh_hart_q;
    coh_req_op           = dm_lat_coh_op_q;
    coh_req_addr         = dm_lat_addr_q;
    coh_req_wdata        = dm_lat_wdata_q;
    coh_req_wstrb        = dm_lat_wstrb_q;
    coh_snoop_ack        = (dm_state_q == DM_COH_WAIT) && coh_snoop_inv_valid &&
                           (coh_unused_wb_c || !coh_unused_wb_c);

    m0_req_valid         = (dm_state_q == DM_SOC_REQ);
    m0_rsp_ready         = (dm_state_q == DM_SOC_WAIT);

    host_rsp_valid_o     = (dm_state_q == DM_DELIVER) && (dm_lat_src_q == SRC_HOST);
    host_rsp_rdata_o     = dm_lat_rdata_q;
    host_rsp_fault_o     = dm_lat_fault_q;

    accel_coh_resp_valid = (dm_state_q == DM_DELIVER) && (dm_lat_src_q == SRC_DMA);

    h0_dmem_rsp_valid    = (dm_state_q == DM_DELIVER) && (dm_lat_src_q == SRC_H0);
    h0_dmem_rsp.rdata    = dm_lat_rdata_q;
    h0_dmem_rsp.fault    = dm_lat_fault_q;

    h1_dmem_rsp_valid    = (dm_state_q == DM_DELIVER) && (dm_lat_src_q == SRC_H1);
    h1_dmem_rsp.rdata    = dm_lat_rdata_q;
    h1_dmem_rsp.fault    = dm_lat_fault_q;
  end

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      dm_state_q          <= DM_IDLE;
      dm_rr_q             <= 2'd0;
      dm_lat_src_q        <= SRC_HOST;
      dm_lat_we_q         <= 1'b0;
      dm_lat_addr_q       <= 64'd0;
      dm_lat_size_q       <= 3'd0;
      dm_lat_wstrb_q      <= 8'd0;
      dm_lat_wdata_q      <= 64'd0;
      dm_lat_amo_q        <= 1'b0;
      dm_lat_coh_op_q     <= COH_OP_GETS;
      dm_lat_coh_hart_q   <= 1'b0;
      dm_lat_rdata_q      <= 64'd0;
      dm_lat_fault_q      <= 1'b0;
      dm_snoop_sent_q     <= 2'b00;
      amo_lock_q          <= 1'b0;
      amo_lock_hart_q     <= 1'b0;
      amo_lock_timer_q    <= 5'd0;
      coh_req_ctr_q       <= 32'd0;
      coh_snoop_inv_ctr_q <= 32'd0;
      coh_llb_inv_ctr_q   <= 32'd0;
      coh_last_state_q    <= 2'd0;
      coh_last_sharers_q  <= 2'd0;
      coh_last_version_q  <= 16'd0;
    end else begin
      if (coh_llb_inv_valid) begin
        coh_llb_inv_ctr_q <= coh_llb_inv_ctr_q + 32'd1;
      end
      if (coh_resp_valid) begin
        coh_last_state_q   <= coh_resp_state;
        coh_last_sharers_q <= coh_resp_sharers;
        coh_last_version_q <= coh_resp_version;
      end

      case (dm_state_q)
        DM_IDLE: begin
          if (dm_any_accept_c) begin
            logic        sel_we;
            logic [63:0] sel_addr;
            logic [2:0]  sel_size;
            logic [7:0]  sel_wstrb;
            logic [63:0] sel_wdata;
            logic        sel_amo;
            logic [2:0]  sel_coh_op;
            logic        sel_coh_hart;

            sel_we       = 1'b0;
            sel_addr     = 64'd0;
            sel_size     = 3'd3;
            sel_wstrb    = 8'hFF;
            sel_wdata    = 64'd0;
            sel_amo      = 1'b0;
            sel_coh_op   = COH_OP_GETS;
            sel_coh_hart = 1'b0;

            case (dm_win_src_c)
              SRC_HOST: begin
                sel_we    = host_req_we_i;
                sel_addr  = host_req_addr_i;
                sel_size  = host_req_size_i;
                sel_wstrb = host_req_wstrb_i;
                sel_wdata = host_req_wdata_i;
              end
              SRC_DMA: begin
                sel_we       = 1'b1;
                sel_addr     = accel_coh_req_addr;
                sel_size     = mosaic_pkg::SZ_DBL;
                sel_wstrb    = accel_coh_req_wstrb;
                sel_wdata    = accel_coh_req_wdata;
                sel_coh_op   = (accel_coh_req_op == COH_OP_DMA_WR) ? COH_OP_DMA_WR : accel_coh_req_op;
                sel_coh_hart = accel_coh_req_hart;
              end
              SRC_H0: begin
                sel_we       = h0_dmem_req.we;
                sel_addr     = h0_dmem_req.addr;
                sel_size     = h0_dmem_req.size;
                sel_wstrb    = h0_dmem_req.wstrb;
                sel_wdata    = h0_dmem_req.wdata;
                sel_amo      = h0_dmem_req.amo;
                sel_coh_op   = h0_dmem_req.we ? COH_OP_GETM : COH_OP_GETS;
                sel_coh_hart = 1'b0;
              end
              default: begin
                sel_we       = h1_dmem_req.we;
                sel_addr     = h1_dmem_req.addr;
                sel_size     = h1_dmem_req.size;
                sel_wstrb    = h1_dmem_req.wstrb;
                sel_wdata    = h1_dmem_req.wdata;
                sel_amo      = h1_dmem_req.amo;
                sel_coh_op   = h1_dmem_req.we ? COH_OP_GETM : COH_OP_GETS;
                sel_coh_hart = 1'b1;
              end
            endcase

            dm_lat_src_q      <= dm_win_src_c;
            dm_lat_we_q       <= sel_we;
            dm_lat_addr_q     <= sel_addr;
            dm_lat_size_q     <= sel_size;
            dm_lat_wstrb_q    <= sel_wstrb;
            dm_lat_wdata_q    <= sel_wdata;
            dm_lat_amo_q      <= sel_amo;
            dm_lat_coh_op_q   <= sel_coh_op;
            dm_lat_coh_hart_q <= sel_coh_hart;
            dm_snoop_sent_q   <= 2'b00;
            dm_rr_q           <= dm_win_src_c + 2'd1;

            // Beat 2 acceptance clears the Beat 1 AMO lock
            amo_lock_q        <= 1'b0;
            amo_lock_timer_q  <= 5'd0;

            if ((dm_win_src_c != SRC_HOST) && is_ram_addr(sel_addr)) begin
              dm_state_q <= DM_COH_REQ;
            end else begin
              dm_state_q <= DM_SOC_REQ;
            end
          end else if (amo_lock_q) begin
            if (amo_lock_timer_q == 5'd31) begin
              amo_lock_q       <= 1'b0;
              amo_lock_timer_q <= 5'd0;
            end else begin
              amo_lock_timer_q <= amo_lock_timer_q + 5'd1;
            end
          end
        end

        DM_COH_REQ: begin
          if (coh_req_ready) begin
            coh_req_ctr_q <= coh_req_ctr_q + 32'd1;
            dm_state_q    <= DM_COH_WAIT;
          end
        end

        DM_COH_WAIT: begin
          if (coh_snoop_inv_valid && coh_snoop_ack) begin
            coh_snoop_inv_ctr_q <= coh_snoop_inv_ctr_q + 32'd1;
            dm_snoop_sent_q[0]  <= dm_snoop_sent_q[0] | coh_snoop_inv_targets[0];
            dm_snoop_sent_q[1]  <= dm_snoop_sent_q[1] | coh_snoop_inv_targets[1];
          end
          if (coh_resp_valid) begin
            dm_state_q <= DM_SOC_REQ;
          end
        end

        DM_SOC_REQ: begin
          if (m0_req_ready) begin
            dm_state_q <= DM_SOC_WAIT;
          end
        end

        DM_SOC_WAIT: begin
          if (m0_rsp_valid) begin
            dm_lat_rdata_q <= m0_rsp_rdata;
            dm_lat_fault_q <= m0_rsp_fault;
            if (((dm_lat_src_q == SRC_H0) || (dm_lat_src_q == SRC_H1)) &&
                dm_lat_amo_q && !dm_lat_we_q && !m0_rsp_fault) begin
              amo_lock_q       <= 1'b1;
              amo_lock_hart_q  <= (dm_lat_src_q == SRC_H1);
              amo_lock_timer_q <= 5'd0;
            end
            dm_state_q <= DM_DELIVER;
          end
        end

        DM_DELIVER: begin
          case (dm_lat_src_q)
            SRC_HOST: if (host_rsp_ready_i)  dm_state_q <= DM_IDLE;
            SRC_DMA:                         dm_state_q <= DM_IDLE;
            SRC_H0:   if (h0_dmem_rsp_ready) dm_state_q <= DM_IDLE;
            default:  if (h1_dmem_rsp_ready) dm_state_q <= DM_IDLE;
          endcase
        end

        default: begin
          dm_state_q <= DM_IDLE;
        end
      endcase
    end
  end

  // --------------------------------------------------------------------------
  // Shared SoC Fabric, RAM, BootROM, UART, CLINT, MSIP
  // Serialize accept vs dlv_take0 vs dlv_take1 so mosaic_soc's outstanding_q
  // never receives concurrent non-blocking increments/decrements on one edge.
  // --------------------------------------------------------------------------
  assign soc_dlv0_fire_c  = m0_rsp_valid && m0_rsp_ready;
  assign m1_soc_rsp_ready = m1_rsp_ready && !soc_dlv0_fire_c;
  assign soc_dlv1_fire_c  = m1_rsp_valid && m1_soc_rsp_ready;
  assign soc_any_dlv_c    = soc_dlv0_fire_c || soc_dlv1_fire_c;
  assign m0_soc_req_valid = m0_req_valid && !soc_any_dlv_c;
  assign m0_req_ready     = m0_soc_req_ready && !soc_any_dlv_c;
  assign m1_soc_req_valid = m1_req_valid && !soc_any_dlv_c;
  assign m1_req_ready     = m1_soc_req_ready && !soc_any_dlv_c;

  mosaic_soc #(
    .ID_W            (4),
    .MAX_OUTSTANDING (4),
    .HAS_MSIP        (SYS_HAS_MSIP),
    .MSIP_BASE       (SYS_MSIP_BASE)
  ) u_soc (
    .clk                   (clk_i),
    .rst                   (rst_i),
    .m0_req_valid_i        (m0_soc_req_valid),
    .m0_req_ready_o        (m0_soc_req_ready),
    .m0_req_we_i           (dm_lat_we_q),
    .m0_req_addr_i         (dm_lat_addr_q),
    .m0_req_size_i         (dm_lat_size_q),
    .m0_req_wstrb_i        (dm_lat_wstrb_q),
    .m0_req_wdata_i        (dm_lat_wdata_q),
    .m0_req_amo_i          (dm_lat_amo_q),
    .m0_req_id_i           ({2'b00, dm_lat_src_q}),
    .m0_rsp_valid_o        (m0_rsp_valid),
    .m0_rsp_ready_i        (m0_rsp_ready),
    .m0_rsp_rdata_o        (m0_rsp_rdata),
    .m0_rsp_fault_o        (m0_rsp_fault),
    .m0_rsp_err_o          (m0_rsp_err),
    .m0_rsp_id_o           (m0_rsp_id),
    .m1_req_valid_i        (m1_soc_req_valid),
    .m1_req_ready_o        (m1_soc_req_ready),
    .m1_req_we_i           (1'b0),
    .m1_req_addr_i         (m1_req_addr),
    .m1_req_size_i         (m1_req_size),
    .m1_req_wstrb_i        (8'd0),
    .m1_req_wdata_i        (64'd0),
    .m1_req_amo_i          (1'b0),
    .m1_req_id_i           (m1_req_id),
    .m1_rsp_valid_o        (m1_rsp_valid),
    .m1_rsp_ready_i        (m1_soc_rsp_ready),
    .m1_rsp_rdata_o        (m1_rsp_rdata),
    .m1_rsp_fault_o        (m1_rsp_fault),
    .m1_rsp_err_o          (m1_rsp_err),
    .m1_rsp_id_o           (m1_rsp_id),
    .stall_i               (stall_soc_i),
    .rom_load_en_i         (rom_load_en_i),
    .rom_load_index_i      (rom_load_index_i),
    .rom_load_data_i       (rom_load_data_i),
    .uart_rx_push_i        (uart_rx_push_i),
    .uart_rx_data_i        (uart_rx_data_i),
    .uart_rx_full_o        (uart_rx_full_o),
    .uart_tx_valid_o       (o_uart_tx_valid_o),
    .uart_tx_data_o        (o_uart_tx_data_o),
    .irq_timer_o           (soc_irq_timer),
    .irq_soft_o            (soc_irq_soft),
    .irq_ext_o             (soc_irq_ext),
    .exit_valid_o          (o_soc_exit_valid_o),
    .exit_code_o           (o_soc_exit_code_o),
    .o_accepted_ctr        (o_soc_accepted_ctr_o),
    .o_completed_normal_ctr(o_soc_completed_normal_ctr_o),
    .o_completed_error_ctr (o_soc_completed_error_ctr_o),
    .o_outstanding_ctr     (o_soc_outstanding_ctr_o),
    .o_conservation_ok     (o_soc_conservation_ok_o),
    /* verilator lint_off PINCONNECTEMPTY */
    .o_abort_pulse         (),
    .o_id_mismatch         (o_soc_id_mismatch_o),
    .o_uart_rx_pop_ctr     (),
    /* verilator lint_on PINCONNECTEMPTY */
    .o_uart_tx_ctr         (o_soc_uart_tx_ctr_o),
    .o_clint_exit_ctr      (o_soc_clint_exit_ctr_o),
    .o_dec_err_ctr         (o_soc_dec_err_ctr_o),
    .o_slv_err_ctr         (o_soc_slv_err_ctr_o)
  );

  assign o_soc_irq_timer_o = soc_irq_timer;
  assign o_soc_irq_soft_o  = soc_irq_soft;
  assign o_soc_irq_ext_o   = soc_irq_ext;

endmodule

`resetall
