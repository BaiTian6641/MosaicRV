// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_core_top.sv -- Canonical W1-Chimera-MCU v4.1 High-IPC Unified
// Shared-Backend Core Top (`rtl/mcu_core/`).
//
// v4.1 Architectural Breakthroughs (ZERO standalone guest execution units!):
//   * `u_if_stage`      (`mcu_if_stage`)     : Zero-Bubble IF1/IF2 BPU +
//                                              32 KiB L1 I-Cache + Dedicated M0
//                                              AXI4 4-Beat Burst Master
//   * `u_bpu`           (`mcu_bpu`)          : 512-BTB + 1024-GShare + 8-RAS (3 BSRAMs)
//   * `u_id_rf`         (`mcu_id_rf_stage`)  : Full RV64IMACB + Zicond Decoder +
//                                              16-Bank BSRAM GPR File + 9-bit
//                                              Bank-Aware Forwarding + Pipelined
//                                              Chimera-FE Injection Port
//   * `u_ex_stage`      (`mcu_ex_stage`)     : ONE Canonical `mosaic_alu` +
//                                              EX-Stage Branch Resolver (2-cyc
//                                              mispredict!) + In-Pipeline 2-cyc
//                                              16-DSP MulDiv + Inline I08 Check
//   * `u_lsu_1p5`       (`mcu_lsu_1p5`)      : Core-Internal UNMODIFIED Canonical
//                                              `mosaic_tile_l0` (2 KiB, 0-stall
//                                              1-cyc hit!) + Byte-Accurate STB
//                                              Forwarding + Inline 2-Beat Split +
//                                              Decoupled Split-Channel M1 AXI4!
//   * `u_chimera_fe`    (`mcu_chimera_fe`)   : 1024-Entry BSRAM-UOC + 1.00 uop/cyc
//                                              Pipelined `FE_STREAM` directly into
//                                              shared `CORE_NPIPE`!
//   * `u_csr_pmu_trap`  (`mcu_csr_pmu_trap`) : M-Mode/RVV/Chimera CSRs + 64b PMUs
//   * `u_vpu_128`       (`mcu_vpu_128`)      : ONE Shared VLEN=128 16-DSP VPU
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_CORE_TOP_SV_
`define MCU_CORE_TOP_SV_

`default_nettype none

module mcu_core_top #(
    parameter logic [63:0] RESET_PC          = 64'h0000_0000_8000_0000,
    parameter int unsigned NANO_UOC_ENTRIES  = 0,
    parameter bit          BSRAM_UOC_EN      = 1'b1,
    parameter int unsigned BSRAM_UOC_ENTRIES = 1024,
    parameter bit          PIPE_MUL_EN       = 1'b1,
    parameter bit          ICG_EN            = 1'b1,
    parameter bit          OPT1_AGU_EN       = 1'b1,
    parameter bit          OPT2_FILLOPT_EN   = 1'b1,
    parameter bit          OPT3_RESCHED_EN   = 1'b1,
    parameter bit          OPT4_FRAME_EN     = 1'b1,
    parameter bit          OPT5_TRACE_UOC_EN = 1'b1,
    parameter logic [31:0] EPOCH_WRAP_MAX    = 32'hFFFF_FFFE,
    parameter bit          MMU_EN              = 1'b1,
    parameter bit          PMP_EN              = 1'b1,
    parameter bit          L1D_CACHE_EN        = 1'b1,
    parameter int unsigned TLB_SETS            = 8,
    parameter bit          CHIMERA_V32_NANO_EN = 1'b1,
    parameter int unsigned UOC_KB              = 8,
    parameter bit          ASIC_PIPE_OPT       = 1'b0
) (
    input  logic         clk_i,
    input  logic         rst_i,

    // Dedicated M0 AXI4 Read-Only I-Side Master (32B I$ bursts + IBUF refills)
    output logic         imem_arvalid_o,
    input  logic         imem_arready_i,
    output logic [63:0]  imem_araddr_o,
    output logic [7:0]   imem_arlen_o,
    input  logic         imem_rvalid_i,
    output logic         imem_rready_o,
    input  logic [63:0]  imem_rdata_i,
    input  logic [1:0]   imem_rresp_i,
    input  logic         imem_rlast_i,

    // Dedicated M1 Split-Channel AXI4 D-Side Master (AR/R decoupled from AW/W/B!)
    output logic         dmem_arvalid_o,
    input  logic         dmem_arready_i,
    output logic [63:0]  dmem_araddr_o,
    output logic [7:0]   dmem_arlen_o,
    input  logic         dmem_rvalid_i,
    output logic         dmem_rready_o,
    input  logic [63:0]  dmem_rdata_i,
    input  logic [1:0]   dmem_rresp_i,
    input  logic         dmem_rlast_i,
    input  logic         dmem_fill256_valid_i,
    input  logic [255:0] dmem_fill256_data_i,

    output logic         dmem_awvalid_o,
    input  logic         dmem_awready_i,
    output logic [63:0]  dmem_awaddr_o,
    output logic         dmem_wvalid_o,
    input  logic         dmem_wready_i,
    output logic [63:0]  dmem_wdata_o,
    output logic [7:0]   dmem_wstrb_o,
    output logic         dmem_wlast_o,
    input  logic         dmem_bvalid_i,
    output logic         dmem_bready_o,
    input  logic [1:0]   dmem_bresp_i,

    // Core-Internal Canonical `mosaic_tile_l0` Control & 64-Bit PMUs
    input  logic         l0_en_i,
    input  logic         l0_dtcm_en_i,
    input  logic         l0_flash_inv_i,
    input  logic [3:0]   l0_domain_id_i,
    input  logic         l0_clear_ctrs_i,
    output logic [63:0]  l0_pmu_hits_o,
    output logic [63:0]  l0_pmu_misses_o,
    output logic [63:0]  l0_pmu_invs_o,
    output logic [63:0]  l0_pmu_scrubs_o,
    output logic         l0_scrub_busy_o,

    // v5.6 External Write-DMA Snoop-Invalidate (valid/ready; SoC hub holds
    // valid + 32B-aligned PA until ready). Accepted snoops (`valid && ready`)
    // clear the exact L1D line AND the matching 64B Tile-L0 line/fill buffer.
    input  logic         snoop_inv_valid_i = 1'b0,
    input  logic [63:0]  snoop_inv_pa_i    = 64'd0,
    output logic         snoop_inv_ready_o,
    output logic [63:0]  snoop_pmu_invs_o,

    // Dedicated Port-A True Dual-Port Stage-0 BRAM I-Fetch (16 KiB window)
    output logic         bram_if_en_o,
    output logic [31:0]  bram_if_adr_o,
    input  logic [63:0]  bram_if_dat_i,

    // Interrupts & Wall-Clock Time
    input  logic         irq_msip_i,
    input  logic         irq_mtip_i,
    input  logic         irq_meip_i,
    input  logic [63:0]  mtime_i,

    // Observability / Telemetry Sideband (incl. 64-bit L1 I-Cache PMUs)
    output logic         chim_guest_active_o,
    output logic         chim_native_bypass_o,
    output logic         chim_warm_clk_en_o,
    output logic [2:0]   chim_pack_state_o,
    output logic [63:0]  chim_oob_traps_o,
    output logic [63:0]  chim_cstack_ops_o,
    output logic [63:0]  ic_pmu_hits_o,
    output logic [63:0]  ic_pmu_misses_o,
    output logic [63:0]  l1d_pmu_hits_o,
    output logic [63:0]  l1d_pmu_misses_o,
    output logic [63:0]  mmu_pmu_hits_o,
    output logic [63:0]  mmu_pmu_misses_o,
    output logic [63:0]  mmu_pmu_walks_o,
    output logic [63:0]  mmu_pmu_faults_o,
    output logic [63:0]  arch_pc_o,
    output logic [63:0]  mcycle_o,
    output logic [63:0]  minstret_o,

    // [A0-P1-01]: A0 Silicon DFT / Scan / MBIST Collar Ports (default tied 0 in FPGA/SoC functional mode!)
    input  logic         dft_scan_en_i    = 1'b0,
    input  logic         dft_test_mode_i  = 1'b0,
    input  logic         mbist_en_i       = 1'b0,
    input  logic         mbist_we_i       = 1'b0,
    input  logic [5:0]   mbist_sel_i      = 6'd0,
    input  logic [10:0]  mbist_addr_i     = 11'd0,
    input  logic [127:0] mbist_din_i      = 128'd0,
    output logic [127:0] mbist_dout_o
);

  import mcu_core_pkg::*;

  // =========================================================================
  // 1. Top-Level Unified Execution Coordinator State
  // =========================================================================
  (* syn_maxfan = 48 *) core_top_st_e st_q;
  logic [63:0]             pc_q;
  logic [63:0]             cur_pc_q;
  logic [31:0]             cur_ir_q;
  logic                    cur_is_rvc_q;
  logic [63:0]             cur_next_pc_q;
  logic                    cur_from_guest_q;
  logic                    cur_is_hook_uop_q;
  logic                    cur_hook_mlast_q;
  logic [3:0]              cur_hook_rd_bank_q;
  fe_sideband_t            cur_sb_q;
  logic                    wfi_halt_q;
  mosaic_pkg::decode_ctl_t dec_ctl_q;
  logic [4:0]              vpu_native_rd_q;
  logic                    slow_fp_wait_ds_q;
`ifdef GOWIN_FPGA_FIT
  wire                     fp_p1_mem_pend_q    = 1'b0;
  wire                     fp_p1_mem_kill_q    = 1'b0;
  wire                     fp_p1_s1_q          = 1'b0;
  wire                     fp_p1_s2_q          = 1'b0;
  wire                     fp_p1_s3_q          = 1'b0;
  wire                     fp_p1_hold_v_q      = 1'b0;
  wire [4:0]               fp_p1_hold_rd_q     = 5'd0;
  wire [31:0]              fp_p1_hold_dat_q    = 32'd0;
  wire [4:0]               fp_p1_hold_fflags_q = 5'd0;
`else
  logic                    fp_p1_mem_pend_q, fp_p1_mem_kill_q;
  logic                    fp_p1_s1_q, fp_p1_s2_q, fp_p1_s3_q;
  logic                    fp_p1_hold_v_q;
  logic [4:0]              fp_p1_hold_rd_q;
  logic [31:0]             fp_p1_hold_dat_q;
  logic [4:0]              fp_p1_hold_fflags_q;
`endif
  logic                    fp_ld_skid_v_q;
  logic [4:0]              fp_ld_skid_rd_q;
  logic [31:0]             fp_ld_skid_dat_q;

  // 32-bit In-Order FP Scoreboard (`fp_busy_mask_q`, ZERO OoO!; Architectural FPR lives in `u_fpr_rf` 12x SDPB!)
  logic [31:0]             fp_busy_mask_q;

  // Unified Registered Banked GPR Writeback Port (Host Bank 0 + Guest Banks 1..15, 2W!)
  logic        rf_wb_we_q;
  logic        rf_wb_host_preload_q;
  logic [3:0]  rf_wb_bank_q;
  (* syn_maxfan = 16 *) logic [4:0]  rf_wb_addr_q;
  logic [63:0] rf_wb_data_q;
`ifdef GOWIN_FPGA_FIT
  wire         rf_wb_p1_we_q   = 1'b0;
  wire [3:0]   rf_wb_p1_bank_q = 4'd0;
  wire [4:0]   rf_wb_p1_addr_q = 5'd0;
  wire [63:0]  rf_wb_p1_data_q = 64'd0;
`else
  logic        rf_wb_p1_we_q;
  logic [3:0]  rf_wb_p1_bank_q;
  (* syn_maxfan = 16 *) logic [4:0]  rf_wb_p1_addr_q;
  logic [63:0] rf_wb_p1_data_q;
`endif

  // Backend Completion Pulse -> Chimera-Nano Microcode Frontend (Slow FSM)
  logic        be_done_q;
  logic        be_err_q;
  logic [63:0] be_res_q;

  // =========================================================================
  // 2. Inter-Module Wires
  // =========================================================================
  // IF + 32 KiB L1 I-Cache + Zero-Bubble IF1/IF2 BPU
  logic [63:0] nif_pc_w, nif_next_pc_w;
  logic [31:0] nif_word32_w;
  logic        nif_is_rvc_w, nif_in_bram_w, nif_ready_w, nif_consume_w, ic_fill_busy_w;
  logic        ibuf_hit_w, ibuf_fetch_is_rvc_w, ibuf_refill_busy_w, ibuf_refill_done_w, ibuf_refill_err_w;
  logic [3:0]  nif_exc_cause_w, id_exc_cause_w, ibuf_refill_cause_w;
  logic [63:0] ibuf_win64_w, ibuf_refill_tval_w;
  logic        ibuf_hi_err_w;
  logic [3:0]  ibuf_hi_err_lim_w, ibuf_hi_err_cause_w;
  logic [63:0] ibuf_hi_err_tval_w, ibuf_pa0_w;

  logic        bpu_pred_en_w;
  logic [63:0] bpu_pred_pc_w;
  bpu_pred_t   bpu_pred_w, nif_pred_w;
  logic        nif_p1_valid_w, nif_p1_is_rvc_w;
  logic [31:0] nif_p1_word32_w;
  logic        bpu_spec_redir_w, bpu_spec_is_call_w, bpu_spec_is_ret_w;
  logic [63:0] bpu_spec_link_pc_w;
  logic        bpu_spec_cond_w, bpu_spec_cond_taken_w;
  bpu_upd_t    bpu_upd_w;
  logic [63:0] bpu_pmu_preds_w, bpu_pmu_mispreds_w;

  // ID/RF (Banked 512x64b)
  logic        id_v_w, id_from_guest_w, id_is_rvc_w, id_acc_err_w, id_acc_err_hi_w, np_id_is_fast_w, np_id_lu_w, np_id_drain_w;
  logic        id_wr_nzcv_w, fe_pipe_ready_w;
  logic [7:0]  id_tos_busy_mask_w;
  logic [63:0] id_pc_w, id_next_pc_w;
  logic [31:0] id_ir_w;
  mosaic_pkg::decode_ctl_t np_dec_w, slow_dec_w;
  id_to_ex_t   id_to_ex_w;
  logic [63:0] np_rs1_fwd_w, np_rs2_fwd_w, np_rs1_nol0_fwd_w, np_rs2_nol0_fwd_w, np_p1_rs1_fwd_w, np_p1_rs2_fwd_w, rs1_val_w, rs2_val_w, amo_rd_val_w;
  logic        ex_rs1_from_mem_ld_w, ex_rs2_from_mem_ld_w, ex_rs1_hi0_w;
  amo_dec_t    amo_dec_w;
  rvv_dec_t    rvv_dec_w;
  fp_dec_t     cur_fp_dec_w;
  logic [63:0] vset_new_vtype_w;
  logic [7:0]  vset_new_vl_w;

  // EX (2x Canonical mosaic_alu + 1x mosaic_branch_cmp + 16-DSP u_muldiv + Unified Native/Guest EX Branch Resolver)
  logic        ex_v_w, ex_from_guest_w, ex_is_mul_w, ex_wr_nzcv_w, ex_tos_fwd_v_w, ex_squash_w, ex_redir_w, ex_md_stall_w, ex_i08_oob_w, ex_i08_defer_w, ex_div_trap_w;
  logic        g_ex_squash_w, g_ex_br_ok_w, g_ex_redir_w, g_ex_redir_taken_w;
  logic        ex_l0_likely_w, ex_l0_req_v_w, ex_l0_launched_w, ex_l0_hit_w;
  logic [63:0] ex_l0_req_pa_w, np_mul_res_w;
  logic [1:0]  ex_l0_req_sz_w;
  logic [63:0] ex_pc_w, ex_next_pc_w, ex_redir_tgt_w, g_ex_redir_tgt_w, ex_i08_pc_w, ex_i08_tval_w;
  logic [3:0]  ex_r1_bank_w, ex_r2_bank_w, ex_rd_bank_w, ex_p1_r1_bank_w, ex_p1_r2_bank_w;
  logic [31:0] ex_tos_fwd_dat_w;
  logic [7:0]  ex_tos_busy_mask_w;
  logic [2:0]  mem_mul_nz_w;
  logic [4:0]  ex_rs1_w, ex_rs2_w, ex_rd_w, ex_p1_rs1_w, ex_p1_rs2_w;
  logic [3:0]  ex_nzcv_mask_w, ex_nzcv_val_w, fe_live_nzcv_w;
  logic        np_i08_chk_v_w;
  logic [63:0] np_i08_eff_w;
  logic [31:0] np_i08_stat_w;
  logic        np_i08_stat_neg_w;
  logic [3:0]  np_i08_sz_w;
  mosaic_pkg::mem_kind_e ex_mem_kind_w;
  ex_to_mem_t  ex_to_mem_w;
  logic [63:0] slow_alu_res_w, slow_btgt_target_w;
  logic        slow_br_taken_w, slow_btgt_taken_w;
  logic        md_req_r_w, md_res_v_w;
  logic [63:0] md_res_data_w;

  // Disaggregated Scalar FPU EX Dispatch & Scoreboard Wires
  logic [31:0] ex_fp_wr_mask_w;
  logic        ex_sca0_fire_w, ex_sca1_fire_w, ex_scad_fire_w, ex_fp_ld_fire_w, ex_fp_st_fire_w;
  logic        ex_fp_dual2_w, ex_fp_dual_mix_w;
  logic [4:0]  ex_fp_op_w, ex_fp_rd_w, ex_fp_rs1_w, ex_fp_rs2_w, ex_fp_rs3_w;
  logic [1:0]  ex_fp_sfmt_w, ex_fp_dfmt_w;
  logic [2:0]  ex_fp_rm_w;
  logic        ex_fp_dst_fp_w, ex_fp_mod_fs_w, ex_fp_cvt_is64_w, ex_fp_cvt_signed_w, ex_fp_ds_sqrt_w;
  logic [63:0] ex_fp_int_a_w;
  logic [4:0]  ex_p1_fp_op_w, ex_p1_fp_rd_w, ex_p1_fp_rs1_w, ex_p1_fp_rs2_w, ex_p1_fp_rs3_w;
  logic [1:0]  ex_p1_fp_fmt_w;
  logic [2:0]  ex_p1_fp_rm_w;

  // LSU 1.5 (Core-Internal Canonical mosaic_tile_l0 + Split AXI4 + Inline Split + W1.5 Sidecar)
  logic        np_stall_mem_w, mem_v_w, mem_reg_wr_w, mem_is_load_w, mem_is_mul_w, mem_ld_hi0_w;
  logic [63:0] mem_pc_w, mem_alu_res_w, mem_fwd_data_w;
  logic [3:0]  mem_rd_bank_w;
  logic [7:0]  mem_tos_busy_mask_w;
  logic [4:0]  mem_rd_w;
  logic        mem_p1_v_w, mem_p1_reg_wr_w;
  logic [3:0]  mem_p1_rd_bank_w;
  logic [4:0]  mem_p1_rd_w;
  logic [63:0] mem_p1_data_w;
  logic        wb_v_w, wb_reg_wr_w, wb_is_fp_ld_w, wb_fp_is_h_w, wb_from_guest_w, wb_guest_commit_w, wb_guest_commit2_w, wb_guest_commit3_w;
  logic [2:0]  wb_guest_extra_ret_w;
  logic        pipe_cap_v_w;
  logic [1:0]  pipe_cap_kind_w;
  logic [63:0] pipe_cap_data_w;
  logic [3:0]  wb_rd_bank_w;
  logic [4:0]  wb_rd_w;
  logic [63:0] wb_data_w;
  logic        wb_p1_v_w, wb_p1_reg_wr_w, wb_p1_guest_commit_w;
  logic [1:0]  wb_p1_guest_extra_ret_w;
  logic [3:0]  wb_p1_rd_bank_w;
  logic [4:0]  wb_p1_rd_w;
  logic [63:0] wb_p1_data_w;
  logic        np_mem_err_w, np_mem_err_we_w, np_mem_err_from_guest_w;
  logic [63:0] np_mem_err_pc_w, np_mem_err_adr_w;
  logic [3:0]  np_mem_err_cause_w, lsu_err_cause_w, g_wb_err_cause_w;
  logic        stb_empty_w, stb_drain_active_w, stb_bus_err_w, stb_b_err_pulse_w, rsv_valid_w, rsv_is_dword_w;
  logic        d_bare_pmp_fault_w;

  // v5.5 Internal LSU <-> 16 KiB L1D Cache AXI4 Interconnect
  logic         lsu_dmem_arvalid_w, lsu_dmem_arready_w, lsu_dmem_ar_cacheable_w;
  logic [63:0]  lsu_dmem_araddr_w;
  logic         lsu_dmem_rvalid_w, lsu_dmem_rready_w, lsu_dmem_rlast_w, lsu_dmem_fill256_valid_w;
  logic [63:0]  lsu_dmem_rdata_w;
  logic [1:0]   lsu_dmem_rresp_w;
  logic [255:0] lsu_dmem_fill256_data_w;
  logic         lsu_dmem_awvalid_w, lsu_dmem_awready_w;
  logic [63:0]  lsu_dmem_awaddr_w;
  logic         lsu_dmem_wvalid_w, lsu_dmem_wready_w, lsu_dmem_wlast_w;
  logic [63:0]  lsu_dmem_wdata_w;
  logic [7:0]   lsu_dmem_wstrb_w;
  logic         lsu_dmem_bvalid_w, lsu_dmem_bready_w;
  logic [1:0]   lsu_dmem_bresp_w;
  logic [63:0]  l1d_mbist_dout_w;

  // v5.5 Micro-MMU + 8-Entry PMP Interconnect
  logic [1:0]   priv_w, d_priv_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]  stvec_w, sepc_w, medeleg_w, mideleg_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [3:0]   satp_mode_w;
  logic [43:0]  satp_ppn_w;
  logic [15:0]  satp_asid_w;
  logic         mstatus_sum_w, mstatus_mxr_w, mstatus_tvm_w, mstatus_tw_w, mstatus_tsr_w;
  logic         menvcfg_pbmte_w, satp_write_w, pmp_csr_we_w, pmp_any_locked_w;
  logic [63:0]  pmp_csr_rdata_w;

  logic         immu_req_valid_w, immu_cancel_w, immu_uitlb_hit_inc_w;
  logic [63:0]  immu_va_w;
  logic [3:0]   immu_bytes_w;
  logic         immu_hit_w, immu_bare_w, immu_pmp_ok_w, immu_pmp_uni_w;
`ifdef GOWIN_FPGA_FIT
  logic         immu_pmp_gnt_w, dmmu_pmp_need_w, dmmu_pmp_gnt_w;
`else
  wire          immu_pmp_gnt_w = 1'b1;
`endif
  logic [63:0]  immu_pa_w;
  logic [1:0]   immu_pbmt_w;
  logic         immu_rsp_valid_w, immu_rsp_fault_w;
  logic [63:0]  immu_rsp_pa_w, immu_rsp_tval_w;
  logic [1:0]   immu_rsp_pbmt_w;
  logic [3:0]   immu_rsp_cause_w;

  logic         dmmu_req_valid_w, dmmu_is_amo_w, dmmu_cancel_w;
  logic [63:0]  dmmu_va_w;
  logic [1:0]   dmmu_kind_w;
  logic [3:0]   dmmu_bytes_w;
  logic         dmmu_bare_w, dmmu_byp_pmp_ok_w;
  logic [63:0]  dmmu_byp_pa_w;
  logic         dmmu_udtlb_hit_w, dmmu_udtlb_pmp_ok_w, dmmu_udtlb_hit_inc_w, dmmu_udtlb_fault_inc_w;
  logic [63:0]  dmmu_udtlb_pa_w;
  logic [1:0]   dmmu_udtlb_pbmt_w;
  logic         dmmu_rsp_valid_w, dmmu_rsp_fault_w;
  logic [63:0]  dmmu_rsp_pa_w, dmmu_rsp_tval_w;
  logic [1:0]   dmmu_rsp_pbmt_w;
  logic [3:0]   dmmu_rsp_cause_w;

  logic         ptw_rd_valid_w, ptw_rd_ready_w, ptw_rd_rsp_valid_w, ptw_rd_rsp_err_w;
  logic [63:0]  ptw_rd_addr_w, ptw_rd_rsp_data_w;

  /* verilator lint_off UNUSEDSIGNAL */
  logic         obs_uitlb_valid_w, obs_tlb_busy_w;
  logic [26:0]  obs_uitlb_vpn_w;
  logic [43:0]  obs_uitlb_ppn_w;
  logic [1:0]   obs_uitlb_pbmt_w;
  logic [3:0]   obs_udtlb_valid_w;
  logic [21:0]  obs_udtlb_hit_meta_w;
  logic [15:0]  obs_tlb_gen_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] stb_bus_err_adr_w;
  logic [61:0] rsv_addr_w;
  logic        amo_rd_re_w;
  logic [4:0]  amo_rd_idx_w;
  logic        vmem_vrf_we_w, vmem_vpu_cnt_inc_w, vmem_chk2_v_w, vmem_chk2_oob_w;
  logic [4:0]  vmem_vrf_waddr_w;
  logic [127:0] vmem_vrf_wdata_w;
  logic [63:0] vmem_chk2_eff_w;
  logic [31:0] vmem_chk2_off_w;
  logic        lsu_busy_w, lsu_done_w, lsu_err_w, lsu_err_is_oob_w, lsu_err_we_w;
  logic [63:0] lsu_err_tval_w, lsu_rdata_w;
  logic [3:0]  lsu_rd_bank_w;
  logic [4:0]  lsu_rd_w;
  logic        lsu_to_rf_w, lsu_is_vmem_w;

  // CSR / PMU / Trap
  logic        irq_pending_w, irq_take_w, wdt_exp_w, csr_legal_w;
  logic [63:0] irq_cause_w, csr_rdata_w, csr_wdata_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] mtvec_w, mepc_w, vtype_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [2:0]  frm_w;
  logic        mstatus_fs_on_w, mstatus_vs_on_w;
  logic        sram_sleep_en_w, vpu_fp_clken_w;
  logic [7:0]  vl_w;
  logic [6:0]  vstart_w;
  logic [7:0]  chim_mode_key_w, chim_saved_mode_w, chim_cond_pop_op_w, chim_cfg_idx_w;
  logic        chim_bailout_active_w;
  logic [1:0]  chim_cfg_lock_w, chim_cfg_op_w;
  logic        chim_op_byte_sel_w, chim_xcmd_v_w, chim_cfg_v_w, chim_cstack_flush_w, chim_guest_flush_w;
  logic        rf_scrub_busy_w;
  logic [2:0]  chim_xcmd_op_w;
  logic [63:0] chim_xcmd_arg_w, chim_cfg_data_w, chim_linmem_base_w, chim_linmem_lim_w;
  logic [31:0] chim_linmem_max_w, chim_vloc_mask_w, chim_ret_sentinel_w;
  logic [6:0]  chim_local_idx_w;
  logic [63:0] chim_code_base_w, chim_cf_base_w;
  logic [31:0] chim_code_lim_w, chim_cf_lim_w;
  logic        chim_code_bounds_wr_w;
  logic        stb_bus_err_clr_w;
  logic        nif_acc_err_w, nif_acc_err_hi_w;

  // Chimera-Nano Pure Microcoded Frontend (Slow FSM + 1.00 uop/cyc Pipelined FE_STREAM!)
  logic [63:0] g_lookup_pc_w, g_arch_pc_w, g_linmem_grow_lim_w;
  logic        g_ibuf_refill_start_w, g_ibuf_hi_oob_w, fe_uop_valid_w;
  logic        g_vrf_clr_lo16_w;
  logic [15:0] g_vrf_clr_mask_w, vrf_init_lo16_w;
  logic [31:0] fe_uop_insn32_w;
  fe_sideband_t fe_uop_sb_w;
  logic        in_guest_pipe_w, fe_pipe_valid_w, fe_pipe_p1_valid_w;
  logic [63:0] fe_pipe_pc_w;
  logic [31:0] fe_pipe_insn32_w, fe_pipe_p1_insn32_w;
  fe_sideband_t fe_pipe_sb_w;
  fe_p1_sb_t    fe_pipe_p1_sb_w;
  logic         fe_bpu_pred_en_w, fe_bpu_spec_cond_w, fe_bpu_spec_tkn_w, fe_spec_force_mispred_w;
  logic [63:0]  fe_bpu_pred_pc_w, fe_spec_br_tgt_w;
  logic         fe_ras_push_w, fe_ras_pop_w, fe_ras_restore_w, bpu_g_ras_valid_w;
  logic [30:0]  fe_ras_link_w;
  logic [2:0]   fe_ras_restore_sp_w, bpu_g_ras_sp_w;
  logic [3:0]   fe_ras_restore_cnt_w, bpu_g_ras_cnt_w;
  logic [31:0]  bpu_g_ras_top_w;
  logic        be_i08_oob_w;
  logic [63:0] be_i08_host_adr_w;
  lsu_vmem_req_t fe_vmem_req_w;
  vpu_req_t    fe_vpu_req_w;
  logic        g_vrf_re_w, g_vrf_we_w;
  logic [4:0]  g_vrf_raddr_w, g_vrf_waddr_w;
  logic [127:0] g_vrf_wdata_w;
  logic        g_wb_req_w, g_wb_we_w, g_wb_gnt_w, g_wb_ack_w, g_wb_err_w;
  logic [63:0] g_wb_adr_w, g_wb_dat_w, g_wb_rdat_w;
  logic [7:0]  g_wb_sel_w;
  logic [2:0]  fe_retire_cnt_w;
  logic        g_vpu_ops_inc_w, g_vpu_flags_we_w, g_linmem_grow_we_w;
  logic [4:0]  g_vpu_fflags_w;
  logic        g_vpu_vxsat_w;
  trap_req_t   fe_trap_req_w;
  logic        nano_active_valid_w, nano_xcmd_ok_w, nano_xcmd_reject_w;
  logic [31:0] nano_active_hash_w, nano_crc32c_live_w;
  logic [7:0]  nano_decode_epoch_w, nano_xcmd_fault_w;
  logic [15:0] nano_cfg_wr_cnt_w, g_itbl_len_w, g_cf_valid_w;
  logic [4:0]  nano_cstack_depth_w, g_vsp_w;
  logic [31:0] nano_pmu_uoc_hits_w, nano_pmu_uoc_misses_w, nano_pmu_cstack_ops_w, nano_pmu_oob_traps_w;
  logic [63:0] bsram_uoc_hits_w, gcstk_ops_w;
  logic [8:0]  g_osp_w;
  logic [7:0]  g_gcsp_w;
  logic [3:0]  g_greg_flags_w;

  // Chimera-Nano v3.2 Compact 4-CSR RTOS Context & Post-Silicon Hook CAM Wires
  logic [63:0] v32_mode_csr_w, v32_ustate_w, v32_ustate_wdata_w;
  logic        v32_ustate_we_w;
  logic [63:0] v32_sp_bound_w, v32_sp_hi_bound_w, v32_vm_ctx_w, v32_helper_base_w;
  logic [63:0] v32_safepoint_w;
  logic        v32_safepoint_we_w;
  logic [63:0] v32_obj_cfg_w, v32_tag_cfg0_w, v32_tag_cfg1_w, v32_tag_cfg2_w, v32_tag_cfg3_w;
  logic        v32_helper_base_we_w, v32_ic_fill_we_w, v32_ic_inv_w, v32_trap_ret_w;
  logic [63:0] v32_ic_fill_data_w;
  logic [4:0]  v32_cfg_op_w;
  logic [10:0] v32_cfg_idx_w;
  logic        v32_pack_ready_w, v32_patch_locked_w, v32_crc_ok_w;
  logic [7:0]  v32_active_pack_id_w, v32_patch_epoch_w;
  logic        v32_s0_hook_hit_w, v32_s0_milli_trap_w, v32_hook_seq_active_w, v32_hook_pipe_busy_w;
  logic [63:0] v32_s0_milli_pc_w;
  logic        v32_hook_uop_valid_w, v32_hook_uop_mlast_w;
  logic [31:0] v32_hook_uop_insn32_w;
  logic [3:0]  v32_hook_uop_r1_bank_w, v32_hook_uop_r2_bank_w, v32_hook_uop_rd_bank_w;
  logic        v32_fp64_blocked_w, v32_ext_reg_blocked_w;
  logic [4:0]  v32_eff_sp_reg_w;
  logic [63:0] v32_rf_sp_val_w, v32_dyn_r1_val_w, v32_dyn_r2_val_w;
  logic [3:0]  v32_dyn_r1_bank_w, v32_dyn_r2_bank_w;
  logic [4:0]  v32_dyn_r1_idx_w, v32_dyn_r2_idx_w;
  logic        v32_rf_wr_en_w;
  logic [3:0]  v32_rf_wr_bank_w;
  logic [4:0]  v32_rf_wr_addr_w;
  logic [63:0] v32_rf_wr_data_w;
  logic        v32_bail_fire_w;
  logic [63:0] v32_bail_target_pc_w;
  logic        v32_resume_fire_w, v32_resume_trap_valid_w;
  logic [7:0]  v32_resume_pack_id_w, v32_resume_trap_cause_w;
  logic [63:0] v32_resume_next_pc_w, v32_resume_new_sp_w;

  // VPU 128 + Disaggregated Dual-Lane Scalar FPU Wires
  logic        vpu_req_r_w, vpu_rsp_v_w, vpu_rsp_has_sca_w, vpu_rsp_vxsat_w, vpu_rsp_ill_w, vpu_rsp_fp64_w;
  logic [63:0] vpu_rsp_sca_w;
  logic [4:0]  vpu_rsp_fflags_w;
  logic [127:0] ext_vrf_rdata_w, vpu_v0_mask_w;
  fp_lane_req_t fe_sca0_req_w, mux_sca0_req_c, mux_sca1_req_c;
  fp_lane_rsp_t sca0_rsp_w, sca1_rsp_w;
  fp_ds_req_t   fe_scad_req_w, mux_scad_req_c;
  fp_ds_rsp_t   scad_rsp_w;
  logic         sca_lanes_ready_w, scad_ready_w, fp_pipe_busy_w;

  // =========================================================================
  // 3. Unified Arbitration & Shared Backend Control Glue
  // =========================================================================
  logic            host_ibuf_refill_q, ibuf_inval_q, guest_enter_q;
  logic [63:0]     guest_enter_pc_q;
`ifdef GOWIN_FPGA_FIT
  logic            lsu_req_v_q;
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_off UNDRIVEN */
  lsu_scalar_req_t lsu_req_d_q;
  /* verilator lint_on UNDRIVEN */
  /* verilator lint_on UNUSEDSIGNAL */
  lsu_scalar_req_t lsu_req_q;
  always_comb begin : comb_lsu_req_pack
    lsu_req_q       = lsu_req_d_q;
    lsu_req_q.valid = lsu_req_v_q;
  end

  logic            vmem_req_v_q;
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_off UNDRIVEN */
  lsu_vmem_req_t   vmem_req_d_q;
  /* verilator lint_on UNDRIVEN */
  /* verilator lint_on UNUSEDSIGNAL */
  lsu_vmem_req_t   vmem_req_q;
  always_comb begin : comb_vmem_req_pack
    vmem_req_q            = vmem_req_d_q;
    vmem_req_q.valid      = vmem_req_v_q;
    vmem_req_q.from_guest = 1'b0;
    vmem_req_q.i08_oob    = 1'b0;
    vmem_req_q.i08_tval   = 64'd0;
    vmem_req_q.guest_eff  = 64'd0;
    vmem_req_q.guest_off  = 32'd0;
    vmem_req_q.guest_wrap = 1'b0;
    vmem_req_q.guest_chk2 = 1'b0;
  end
`else
  lsu_scalar_req_t lsu_req_q;
  lsu_vmem_req_t   vmem_req_q;
`endif
  trap_req_t       core_trap_req_q;
  logic            host_mret_q, host_sret_q, host_sfence_q, host_satp_wr_q, host_pmp_wr_q;
  logic            host_v32_resume_q;
  logic [7:0]      host_v32_resume_pid_q;
  logic            v32_hook_irq_take_q, v32_hook_uop_done_q, v32_hook_uop_mlast_done_q, v32_hook_fault_q;
  logic            md_flush_q;
  logic            host_ibuf_pmp_fault_q, host_rsv_clr_q, host_fence_i_q;
  logic [1:0]      priv_prev_q;
  wire             priv_change_c      = (priv_w != priv_prev_q);
  // CN-P1-07: Separate FE pipeline flush (on satp/priv switch) from hard UOC wipe (FENCE.I/SFENCE.VMA/PMP)!
  wire             fe_pipe_flush_c    = host_fence_i_q || host_sfence_q || host_satp_wr_q ||
                                        host_pmp_wr_q || priv_change_c;
  wire             v32_uoc_hard_inv_c = host_fence_i_q || host_sfence_q || host_pmp_wr_q;
  logic [63:0]     sfence_va_q;
  logic            sfence_has_va_q, sfence_has_asid_q;
  logic [15:0]     sfence_asid_q;
  logic [2:0]      bpu_guest_epoch_q;
  wire             bpu_gflush_c = chim_guest_flush_w ||
                                  (guest_enter_q && (guest_enter_pc_q[63:32] != g_arch_pc_w[63:32]));
  logic            core_retire_q, core_guest_retire_q;
  logic            host_vpu_inc_q, host_vpu_flags_q, host_vset_we_q, host_vstart_clr_q;
  logic [4:0]      host_vpu_fflags_q;
  logic            host_vpu_vxsat_q;
  logic [63:0]     host_vset_vtype_q;
  logic [7:0]      host_vset_vl_q;

  wire in_npipe_c       = (st_q == CORE_NPIPE);
  wire guest_mode_c     = (chim_mode_key_w != 8'd0);
  wire fe_guest_active_c = guest_mode_c && (st_q != CORE_FETCH);
  wire in_guest_fe_c    = (st_q == CORE_GUEST_FE);
  wire in_guest_pipe_c  = in_guest_fe_c && in_guest_pipe_w;
  wire in_pipe_c        = in_npipe_c || in_guest_pipe_c;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic is_npipe_pa(input logic [63:0] a);
    return (a[63:14] == 50'h0000_0000_20000) || // 16 KiB Stage-0 BRAM
           (a[63:24] == 40'h0000_0000_20)    || // 16 MiB SPI Flash XIP (CS0#)
           (a[63:24] == 40'h0000_0000_30)    || // 16 MiB QSPI PSRAM XIP (CS1#)
           (a[63:30] == 34'h0000_0000_1);       // Main SRAM / DDR3
  endfunction

  function automatic logic [63:0] calc_trap_vec(
      input logic [63:0] cause,
      input logic [1:0]  cur_priv,
      input logic [63:0] medeleg,
      input logic [63:0] mideleg,
      input logic [63:0] mtvec,
      input logic [63:0] stvec
  );
    if (MMU_EN && trap_is_delegated(MMU_EN, cur_priv, cause, medeleg, mideleg)) begin
      return {stvec[63:2], 2'b00};
    end else begin
      return {mtvec[63:2], 2'b00};
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  wire if_mmu_active_c  = MMU_EN && (satp_mode_w == 4'd8) && (priv_w != PRIV_M);
  wire if_pmp_active_c  = MMU_EN && PMP_EN && ((priv_w != PRIV_M) || pmp_any_locked_w);
  wire if_xl_active_c   = if_mmu_active_c || if_pmp_active_c;
  wire d_mmu_active_c   = MMU_EN && (satp_mode_w == 4'd8) && (d_priv_w != PRIV_M);
  wire d_pmp_active_c   = MMU_EN && PMP_EN && ((d_priv_w != PRIV_M) || pmp_any_locked_w);

  wire pc_in_npipe_c    = if_xl_active_c
                        ? (immu_hit_w && (!if_pmp_active_c || immu_pmp_gnt_w) && immu_pmp_ok_w && (immu_pbmt_w == 2'b00) &&
                           is_npipe_pa(immu_pa_w) && (pc_q[11:3] != 9'h1FF))
                        : is_npipe_pa(pc_q);
  // Native Slot-0 Post-Silicon Errata & Extension Hook Probe (0-cycle bypass when no hook matches!)
  // P0-CORE-01: Qualify both Slot-0 Hook CAM and Nano UOC hits with live Sv39 + PMP X=1 permission!
  wire        v32_if_x_ok_c            = !if_xl_active_c ||
                                         (immu_hit_w && (!if_pmp_active_c || immu_pmp_gnt_w) &&
                                          immu_pmp_ok_w && !ibuf_hi_err_w);
  wire        v32_native_patch_armed_c = CHIMERA_V32_NANO_EN && v32_pack_ready_w &&
                                         (v32_active_pack_id_w == 8'd0);
  wire        v32_fetch_settle_c       = core_trap_req_q.valid || host_mret_q || host_sret_q ||
                                         host_v32_resume_q || host_sfence_q || host_satp_wr_q ||
                                         host_pmp_wr_q || host_vset_we_q || fp_pipe_busy_w ||
                                         fp_ld_skid_v_q || fp_p1_hold_v_q || ibuf_refill_busy_w;
  wire        v32_s0_valid_c           = CHIMERA_V32_NANO_EN && (st_q == CORE_FETCH) &&
                                         !v32_fetch_settle_c && !irq_take_w && !wfi_halt_q &&
                                         !guest_mode_c && ibuf_hit_w && !ibuf_fetch_is_rvc_w &&
                                         v32_if_x_ok_c &&
                                         !v32_hook_pipe_busy_w && !v32_hook_uop_valid_w;
  wire        v32_hook_ready_c         = CHIMERA_V32_NANO_EN && (st_q == CORE_FETCH) &&
                                         !v32_fetch_settle_c && !irq_take_w && !wfi_halt_q &&
                                         !guest_mode_c;
  wire        v32_use_hook_uop_c       = v32_hook_ready_c && v32_hook_uop_valid_w;

  // [A0-P3-01]: Host M-mode (Bank 0) runs freely during Base-FPGA Guest-Bank wrap scrub!
  wire np_enter_c       = (st_q == CORE_FETCH) && !v32_fetch_settle_c &&
                          !irq_take_w && !wfi_halt_q && !guest_mode_c && pc_in_npipe_c &&
                          !(v32_native_patch_armed_c ||
                            (CHIMERA_V32_NANO_EN && (v32_s0_hook_hit_w || v32_hook_pipe_busy_w || v32_hook_uop_valid_w)));

  wire np_stall_ex_c    = np_stall_mem_w || ex_md_stall_w;
  wire np_stall_id_c    = np_stall_ex_c || np_id_lu_w || np_id_drain_w || ex_i08_defer_w;
  // `!ex_v_w` already guarantees `!ex_squash_w`; removing redundant `!ex_squash_w` severs EX->np_flush_mem_i->LSU CE!
  // Drain in-flight scalar FP pipeline & scoreboard before CSR/VPU/IRQ/CORE_EXEC handoff (100% exact fflags/FPR!)
  // [R2-A0-P3-01]: Stall ultra-early FP/V ops during Base-FPGA 32-cycle FPR POR BSRAM scrub.
  logic fpr_scrub_busy_w;
  wire  id_is_fp_opc_c   = id_v_w && !id_is_rvc_w && ((id_ir_w[6:2] == 5'b00001) || (id_ir_w[6:2] == 5'b01001) ||
                           (id_ir_w[6:4] == 3'b100) || (id_ir_w[6:3] == 4'b1010));
  wire  slow_is_fp_opc_c = !ibuf_fetch_is_rvc_w && ((ibuf_win64_w[6:2] == 5'b00001) || (ibuf_win64_w[6:2] == 5'b01001) ||
                           (ibuf_win64_w[6:4] == 3'b100) || (ibuf_win64_w[6:3] == 4'b1010));
  wire np_id_handoff_c  = in_npipe_c && !ex_redir_w && !ex_v_w && !mem_v_w && !wb_v_w &&
                          !fp_pipe_busy_w && !fp_ld_skid_v_q && !fp_p1_hold_v_q && (fp_busy_mask_q == 32'd0) &&
                          !(fpr_scrub_busy_w && id_is_fp_opc_c) &&
                          stb_empty_w && !stb_drain_active_w && !ic_fill_busy_w && np_id_drain_w;
  wire guest_pipe_trap_c= in_guest_pipe_c && (ex_i08_oob_w || ex_div_trap_w || np_mem_err_w);
  wire np_flush_all_c   = (in_npipe_c && np_mem_err_w) || np_id_handoff_c || guest_pipe_trap_c;
  wire np_pipe_empty_c  = !id_v_w && !ex_v_w && !mem_v_w && !wb_v_w && !rf_wb_we_q && !rf_wb_p1_we_q;

  wire [4:0] rd_idx_c   = cur_from_guest_q
                        ? (cur_sb_q.cmp_to_rd ? cur_ir_q[11:7] : dec_ctl_q.rd)
                        : ((amo_dec_w.valid || rvv_dec_w.is_vset || rvv_dec_w.writes_rd) ? cur_ir_q[11:7] : dec_ctl_q.rd);

  // Unified Slow/Guest/Hook Decode & Banked RF Read Port Mux
  wire        use_fe_uop_c  = in_guest_fe_c && !in_guest_pipe_w && fe_uop_valid_w;
  wire [31:0] dec_word_c    = use_fe_uop_c       ? fe_uop_insn32_w
                            : v32_use_hook_uop_c ? v32_hook_uop_insn32_w
                                                 : ibuf_win64_w[31:0];
  wire        dec_is16_c    = (use_fe_uop_c || v32_use_hook_uop_c) ? 1'b0 : ibuf_fetch_is_rvc_w;
  wire [9:0]  fetch_rs12_c  = pre_extract_rs1_rs2(dec_word_c[24:0]);

  // Piggyback Host CSR_CHIM_LOCAL_DATA reads onto rs2 (legacy mode ONLY! In v3.2 Nano,
  // 0x7C9 is CSR_CHIM_VM_CTX and must NEVER hijack rs2!)
  wire        host_csr_loc_rd_c = !CHIMERA_V32_NANO_EN && (
                                  ((st_q == CORE_FETCH) && !ibuf_fetch_is_rvc_w &&
                                   (ibuf_win64_w[6:0] == mosaic_pkg::OP_SYSTEM) &&
                                   (ibuf_win64_w[14:12] != 3'b000) &&
                                   (ibuf_win64_w[31:20] == CSR_CHIM_LOCAL_DATA)) ||
                                  (in_npipe_c && id_v_w && !id_is_rvc_w &&
                                   (id_ir_w[6:0] == mosaic_pkg::OP_SYSTEM) &&
                                   (id_ir_w[14:12] != 3'b000) &&
                                   (id_ir_w[31:20] == CSR_CHIM_LOCAL_DATA)));
  wire [3:0]  csr_loc_bank_c    = chim_local_idx_w[6] ? 4'd1 : 4'd2;
  wire [4:0]  csr_loc_reg_c     = chim_local_idx_w[6] ? (5'd1 + {2'd0, chim_local_idx_w[2:0]}) : chim_local_idx_w[4:0];

  wire        slow_rf_re_c      = use_fe_uop_c || (st_q == CORE_FETCH) || amo_rd_re_w;
  wire [3:0]  slow_rf_r1_bank_c = use_fe_uop_c       ? fe_uop_sb_w.r1_bank
                                : v32_use_hook_uop_c ? v32_hook_uop_r1_bank_w : 4'd0;
  wire [4:0]  slow_rf_r1_c      = amo_rd_re_w  ? amo_rd_idx_w        : fetch_rs12_c[4:0];
  wire [3:0]  slow_rf_r2_bank_c = use_fe_uop_c       ? fe_uop_sb_w.r2_bank
                                : v32_use_hook_uop_c ? v32_hook_uop_r2_bank_w
                                : (host_csr_loc_rd_c ? csr_loc_bank_c : 4'd0);
  wire [4:0]  amo_rs2_hi_idx_c  = (cur_ir_q[24:20] == 5'd0) ? 5'd0 : (cur_ir_q[24:20] | 5'd1);
  wire [4:0]  slow_rf_r2_c      = amo_rd_re_w       ? amo_rs2_hi_idx_c
                                : host_csr_loc_rd_c ? csr_loc_reg_c : fetch_rs12_c[9:5];

  // Inline I08 Check Mux (Pure local `st_q == CORE_EXEC` select severs chim_mode_key_q & np_stall_mem_w from I08!)
  // [R3-A0-P3-01]: Align slow-path `CORE_EXEC` check-only `is_linmem` uops (`MEM_NONE`, sz=4) with `mcu_ex_stage`!
  wire        exec_st_c           = (st_q == CORE_EXEC);
  wire        exec_is_guest_mem_c = exec_st_c && cur_from_guest_q && cur_sb_q.is_linmem;
  wire        mux_i08_chk_v_c     = (in_guest_pipe_c && np_i08_chk_v_w) || exec_is_guest_mem_c;
  wire [63:0] mux_i08_eff_c       = exec_st_c ? rs1_val_w             : np_i08_eff_w;
  wire [31:0] mux_i08_stat_c      = exec_st_c ? cur_sb_q.imm_val[31:0]: np_i08_stat_w;
  wire        mux_i08_stat_neg_c  = exec_st_c ? cur_sb_q.imm_val[32]  : np_i08_stat_neg_w;
  wire [3:0]  mux_i08_sz_c        = exec_st_c
                                  ? (amo_dec_w.valid ? size_to_bytes(amo_dec_w.size)
                                    : (dec_ctl_q.mem_kind != mosaic_pkg::MEM_NONE) ? size_to_bytes(dec_ctl_q.mem_size) : 4'd4)
                                  : np_i08_sz_w;

  // 8-Slot Stack-RAT Shadow Snoop + Live EX/MEM/WB/RF_WB Zero-Wait Forwarding (Pipe-0 + Pipe-1, Bank 1 x16..x23!)
  wire        ex_snoop_v_c          = in_guest_pipe_c && ex_tos_fwd_v_w;
  wire [2:0]  ex_snoop_slot_c       = ex_rd_w[2:0];
  wire [31:0] ex_snoop_dat_c        = ex_tos_fwd_dat_w;
  wire        mem_snoop_v_c         = in_guest_pipe_c && mem_v_w && mem_reg_wr_w && !mem_is_load_w && !mem_is_mul_w &&
                                      (mem_rd_bank_w == 4'd1) && (mem_rd_w[4:3] == 2'b10);
  wire [2:0]  mem_snoop_slot_c      = mem_rd_w[2:0];
  wire [31:0] mem_snoop_dat_c       = mem_alu_res_w[31:0];
  wire        mem_p1_snoop_v_c      = in_guest_pipe_c && mem_p1_v_w && mem_p1_reg_wr_w &&
                                      (mem_p1_rd_bank_w == 4'd1) && (mem_p1_rd_w[4:3] == 2'b10);
  wire [2:0]  mem_p1_snoop_slot_c   = mem_p1_rd_w[2:0];
  wire [31:0] mem_p1_snoop_dat_c    = mem_p1_data_w[31:0];
  wire        wb_snoop_v_c          = in_guest_pipe_c && wb_v_w && wb_reg_wr_w &&
                                      (wb_rd_bank_w == 4'd1) && (wb_rd_w[4:3] == 2'b10);
  wire [2:0]  wb_snoop_slot_c       = wb_rd_w[2:0];
  wire [31:0] wb_snoop_dat_c        = wb_data_w[31:0];
  wire        wb_p1_snoop_v_c       = in_guest_pipe_c && wb_v_w && wb_p1_v_w && wb_p1_reg_wr_w &&
                                      (wb_p1_rd_bank_w == 4'd1) && (wb_p1_rd_w[4:3] == 2'b10);
  wire [2:0]  wb_p1_snoop_slot_c    = wb_p1_rd_w[2:0];
  wire [31:0] wb_p1_snoop_dat_c     = wb_p1_data_w[31:0];
  wire        rf_wb_snoop_v_c       = rf_wb_we_q && (rf_wb_bank_q == 4'd1) && (rf_wb_addr_q[4:3] == 2'b10);
  wire [2:0]  rf_wb_snoop_slot_c    = rf_wb_addr_q[2:0];
  wire [31:0] rf_wb_snoop_dat_c     = rf_wb_data_q[31:0];
  wire        rf_wb_p1_snoop_v_c    = rf_wb_p1_we_q && (rf_wb_p1_bank_q == 4'd1) && (rf_wb_p1_addr_q[4:3] == 2'b10);
  wire [2:0]  rf_wb_p1_snoop_slot_c = rf_wb_p1_addr_q[2:0];
  wire [31:0] rf_wb_p1_snoop_dat_c  = rf_wb_p1_data_q[31:0];
  wire [7:0]  tos_busy_mask_c       = id_tos_busy_mask_w | ex_tos_busy_mask_w | mem_tos_busy_mask_w;

  // Disaggregated Scalar FPU Request Muxes, 2-Write-Port LVT BSRAM FPR Arbiter & Scoreboard Masks
  // Precise Pipe-1 Scalar FP Commit Hold & Squash across Multi-Cycle AXI MEM Stalls:
  //   - 1-cycle MEM fault: squashes Lane-1 Stage 1 (`sca_s1_squash_c`).
  //   - 2-cycle MEM fault: sets `fp_p1_mem_kill_q` to drop Lane-1 response on Stage 3 (`sca1_drop_c`).
  //   - 3-cycle MEM fault: drops Lane-1 response immediately on Stage 3 (`sca1_drop_c`).
  //   - >3-cycle MEM stall: captures Lane-1 response in 1-entry `fp_p1_hold_*_q`, dropping cleanly
  //     on fault (`fp_p1_hold_drop_c`) or committing on clean MEM completion (`fp_p1_hold_ok_c`).
  wire        fp_p1_new_mem_c   = ex_sca1_fire_w && (ex_mem_kind_w != mosaic_pkg::MEM_NONE);
  wire        fp_p1_mem_err_c   = in_npipe_c && np_mem_err_w && fp_p1_mem_pend_q;
  wire        fp_p1_mem_done_c  = fp_p1_mem_pend_q && (!in_npipe_c || (!np_stall_mem_w && !np_mem_err_w));
  wire        fp_p1_keep_trk_c  = (fp_p1_mem_pend_q && !fp_p1_mem_done_c) || fp_p1_mem_err_c || fp_p1_mem_kill_q;
  wire        sca_s1_squash_c   = fp_p1_mem_err_c && fp_p1_s1_q;

  wire        sca1_drop_c       = sca1_rsp_w.valid && !sca1_rsp_w.is_guest && fp_p1_s3_q && (fp_p1_mem_kill_q || fp_p1_mem_err_c);
  wire        sca1_hold_c       = sca1_rsp_w.valid && !sca1_rsp_w.is_guest && fp_p1_s3_q && !sca1_drop_c && fp_p1_mem_pend_q && !fp_p1_mem_done_c;
  wire        sca1_live_ok_c    = sca1_rsp_w.valid && !sca1_rsp_w.is_guest && !sca1_drop_c && !sca1_hold_c;
  wire        fp_p1_hold_drop_c = fp_p1_hold_v_q && (fp_p1_mem_err_c || !in_npipe_c);
  wire        fp_p1_hold_ok_c   = fp_p1_hold_v_q && !fp_p1_hold_drop_c && !np_stall_mem_w;

  wire        wb_fp_ld_commit_c = in_npipe_c && wb_v_w && wb_is_fp_ld_w;
  wire [31:0] wb_fp_ld_dat_c    = wb_fp_is_h_w ? {16'hFFFF, wb_data_w[15:0]} : wb_data_w[31:0];
  wire        sca0_fpr_wr_c     = sca0_rsp_w.valid && !sca0_rsp_w.is_guest && sca0_rsp_w.dst_fp;
  wire        sca1_fpr_wr_c     = (sca1_live_ok_c && sca1_rsp_w.dst_fp) || fp_p1_hold_ok_c;
  wire        scad_fpr_wr_c     = scad_rsp_w.valid && !scad_rsp_w.is_guest;

  logic        fpr_w0_we_c, fpr_w1_we_c;
  logic [4:0]  fpr_w0_addr_c, fpr_w1_addr_c;
  logic [31:0] fpr_w0_data_c, fpr_w1_data_c;
  logic        fp_skid_take_c, fp_ld_take_c, scad_take_c, scad_rsp_ready_c;

  always_comb begin : comb_fpr_wb_arb
    fpr_w0_we_c      = 1'b0; fpr_w0_addr_c = 5'd0; fpr_w0_data_c = 32'd0;
    fpr_w1_we_c      = 1'b0; fpr_w1_addr_c = 5'd0; fpr_w1_data_c = 32'd0;
    fp_skid_take_c   = 1'b0;
    fp_ld_take_c     = 1'b0;
    scad_take_c      = 1'b0;
    scad_rsp_ready_c = 1'b0;

    if (sca0_fpr_wr_c) begin
      fpr_w0_we_c = 1'b1; fpr_w0_addr_c = sca0_rsp_w.rd; fpr_w0_data_c = sca0_rsp_w.data[31:0];
    end else if (fp_ld_skid_v_q) begin
      fpr_w0_we_c = 1'b1; fpr_w0_addr_c = fp_ld_skid_rd_q; fpr_w0_data_c = fp_ld_skid_dat_q;
      fp_skid_take_c = 1'b1;
    end else if (wb_fp_ld_commit_c) begin
      fpr_w0_we_c = 1'b1; fpr_w0_addr_c = wb_rd_w; fpr_w0_data_c = wb_fp_ld_dat_c;
      fp_ld_take_c = 1'b1;
    end else begin
      scad_rsp_ready_c = 1'b1;
      if (scad_fpr_wr_c) begin
        fpr_w0_we_c = 1'b1; fpr_w0_addr_c = scad_rsp_w.rd; fpr_w0_data_c = scad_rsp_w.data;
        scad_take_c = 1'b1;
      end
    end

    if (fp_p1_hold_ok_c) begin
      fpr_w1_we_c = 1'b1; fpr_w1_addr_c = fp_p1_hold_rd_q; fpr_w1_data_c = fp_p1_hold_dat_q;
    end else if (sca1_fpr_wr_c) begin
      fpr_w1_we_c = 1'b1; fpr_w1_addr_c = sca1_rsp_w.rd; fpr_w1_data_c = sca1_rsp_w.data[31:0];
    end else if (fp_ld_skid_v_q && !fp_skid_take_c) begin
      fpr_w1_we_c = 1'b1; fpr_w1_addr_c = fp_ld_skid_rd_q; fpr_w1_data_c = fp_ld_skid_dat_q;
      fp_skid_take_c = 1'b1;
    end else if (wb_fp_ld_commit_c && !fp_ld_take_c) begin
      fpr_w1_we_c = 1'b1; fpr_w1_addr_c = wb_rd_w; fpr_w1_data_c = wb_fp_ld_dat_c;
      fp_ld_take_c = 1'b1;
    end else if (!scad_rsp_ready_c) begin
      scad_rsp_ready_c = 1'b1;
      if (scad_fpr_wr_c) begin
        fpr_w1_we_c = 1'b1; fpr_w1_addr_c = scad_rsp_w.rd; fpr_w1_data_c = scad_rsp_w.data;
        scad_take_c = 1'b1;
      end
    end
  end

  logic [31:0] fp_wb_clr_mask_c;
  logic [31:0] fp_set_mask_c;
  always_comb begin : comb_fp_sb_masks
    fp_wb_clr_mask_c = 32'd0;
    if (fpr_w0_we_c)        fp_wb_clr_mask_c[fpr_w0_addr_c]   = 1'b1;
    if (fpr_w1_we_c)        fp_wb_clr_mask_c[fpr_w1_addr_c]   = 1'b1;
    if (sca1_drop_c)        fp_wb_clr_mask_c[sca1_rsp_w.rd]   = 1'b1;
    if (fp_p1_hold_drop_c)  fp_wb_clr_mask_c[fp_p1_hold_rd_q] = 1'b1;

    fp_set_mask_c = 32'd0;
    if (ex_fp_ld_fire_w || ex_scad_fire_w || (ex_sca0_fire_w && ex_fp_dst_fp_w)) begin
      fp_set_mask_c[ex_fp_rd_w] = 1'b1;
    end
    if (ex_sca1_fire_w) begin
      fp_set_mask_c[ex_p1_fp_rd_w] = 1'b1;
    end
  end

  wire slow_fp_alu_go_c = (st_q == CORE_EXEC) && (!cur_from_guest_q || CHIMERA_V32_NANO_EN) && mstatus_fs_on_w &&
                          cur_fp_dec_w.valid && cur_fp_dec_w.is_alu && sca_lanes_ready_w;
  wire slow_fp_ds_go_c  = (st_q == CORE_EXEC) && (!cur_from_guest_q || CHIMERA_V32_NANO_EN) && mstatus_fs_on_w &&
                          cur_fp_dec_w.valid && cur_fp_dec_w.is_divsqrt && scad_ready_w;

  // 6R2W LVT BSRAM Architectural FPR (`12 x SDPB`, sync read on ID->EX & NPIPE/FETCH/GUEST->EXEC!)
  wire        fpr_re_c       = in_npipe_c ? ((!np_stall_ex_c && !np_id_lu_w) || np_id_handoff_c)
                                          : ((st_q == CORE_FETCH) || use_fe_uop_c);
  wire [4:0]  fpr_r0a_idx_c  = in_npipe_c ? id_ir_w[19:15] : dec_word_c[19:15];
  wire [4:0]  fpr_r0b_idx_c  = in_npipe_c ? id_ir_w[24:20] : dec_word_c[24:20];
  wire [4:0]  fpr_r0c_idx_c  = in_npipe_c ? id_ir_w[31:27] : dec_word_c[31:27];
  logic [31:0] fpr_r0a_raw_w, fpr_r0b_raw_w, fpr_r0c_raw_w;
  logic [31:0] fpr_r1a_raw_w, fpr_r1b_raw_w, fpr_r1c_raw_w;

  mcu_fpr_rf u_fpr_rf (
      .clk_i      (clk_i),
      .rst_i      (rst_i),
      .re_i       (fpr_re_c),
      .r0a_addr_i (fpr_r0a_idx_c),
      .r0b_addr_i (fpr_r0b_idx_c),
      .r0c_addr_i (fpr_r0c_idx_c),
      .r1a_addr_i (id_to_ex_w.p1_fp_rs1),
      .r1b_addr_i (id_to_ex_w.p1_fp_rs2),
      .r1c_addr_i (id_to_ex_w.p1_fp_rs3),
      .r0a_data_o (fpr_r0a_raw_w),
      .r0b_data_o (fpr_r0b_raw_w),
      .r0c_data_o (fpr_r0c_raw_w),
      .r1a_data_o (fpr_r1a_raw_w),
      .r1b_data_o (fpr_r1b_raw_w),
      .r1c_data_o (fpr_r1c_raw_w),
      .w0_we_i    (fpr_w0_we_c),
      .w0_addr_i  (fpr_w0_addr_c),
      .w0_data_i  (fpr_w0_data_c),
      .w1_we_i          (fpr_w1_we_c),
      .w1_addr_i        (fpr_w1_addr_c),
      .w1_data_i        (fpr_w1_data_c),
      .fpr_scrub_busy_o (fpr_scrub_busy_w)
  );

  wire [1:0]  fpr_r0_fmt_c  = in_npipe_c ? ex_fp_sfmt_w : (rvv_dec_w.is_op ? rvv_dec_w.fp_fmt : cur_fp_dec_w.src_fmt);
  wire        fpr_r0a_ubx_c = in_npipe_c ? 1'b1 : (rvv_dec_w.is_op ? 1'b1 : (cur_fp_dec_w.op != FOP_MV_X));
  wire [31:0] fpr_r0a_ub_c  = fp32_unbox(fpr_r0a_raw_w, fpr_r0_fmt_c, fpr_r0a_ubx_c);
  wire [31:0] fpr_r0b_ub_c  = fp32_unbox(fpr_r0b_raw_w, fpr_r0_fmt_c, 1'b1);
  wire [31:0] fpr_r0c_ub_c  = fp32_unbox(fpr_r0c_raw_w, fpr_r0_fmt_c, 1'b1);

  always_comb begin : comb_sca_fp_reqs
    mux_sca0_req_c = '0;
    mux_sca1_req_c = '0;
    mux_scad_req_c = '0;

    if (in_guest_fe_c && fe_sca0_req_w.valid) begin
      mux_sca0_req_c = fe_sca0_req_w;
    end else if (slow_fp_alu_go_c || ex_sca0_fire_w) begin
      mux_sca0_req_c.valid      = 1'b1;
      mux_sca0_req_c.op         = slow_fp_alu_go_c ? cur_fp_dec_w.op         : ex_fp_op_w;
      mux_sca0_req_c.src_fmt    = slow_fp_alu_go_c ? cur_fp_dec_w.src_fmt    : ex_fp_sfmt_w;
      mux_sca0_req_c.dst_fmt    = slow_fp_alu_go_c ? cur_fp_dec_w.dst_fmt    : ex_fp_dfmt_w;
      mux_sca0_req_c.rm         = slow_fp_alu_go_c ? cur_fp_dec_w.rm         : ex_fp_rm_w;
      mux_sca0_req_c.a          = fpr_r0a_ub_c;
      mux_sca0_req_c.b          = fpr_r0b_ub_c;
      mux_sca0_req_c.c          = fpr_r0c_ub_c;
      mux_sca0_req_c.int_a      = slow_fp_alu_go_c ? rs1_val_w               : ex_fp_int_a_w;
      mux_sca0_req_c.cvt_is64   = slow_fp_alu_go_c ? cur_fp_dec_w.cvt_is64   : ex_fp_cvt_is64_w;
      mux_sca0_req_c.cvt_signed = slow_fp_alu_go_c ? cur_fp_dec_w.cvt_signed : ex_fp_cvt_signed_w;
      mux_sca0_req_c.rd         = slow_fp_alu_go_c ? cur_fp_dec_w.rd         : ex_fp_rd_w;
      mux_sca0_req_c.dst_fp     = slow_fp_alu_go_c ? cur_fp_dec_w.dst_fp     : ex_fp_dst_fp_w;
      mux_sca0_req_c.mod_fs     = slow_fp_alu_go_c ? cur_fp_dec_w.mod_fs     : ex_fp_mod_fs_w;
      mux_sca0_req_c.is_guest   = 1'b0;
    end

`ifndef GOWIN_FPGA_FIT
    if (ex_sca1_fire_w) begin
      mux_sca1_req_c.valid    = 1'b1;
      mux_sca1_req_c.op       = ex_p1_fp_op_w;
      mux_sca1_req_c.src_fmt  = ex_p1_fp_fmt_w;
      mux_sca1_req_c.dst_fmt  = ex_p1_fp_fmt_w;
      mux_sca1_req_c.rm       = ex_p1_fp_rm_w;
      mux_sca1_req_c.a        = fp32_unbox(fpr_r1a_raw_w, ex_p1_fp_fmt_w, 1'b1);
      mux_sca1_req_c.b        = fp32_unbox(fpr_r1b_raw_w, ex_p1_fp_fmt_w, 1'b1);
      mux_sca1_req_c.c        = fp32_unbox(fpr_r1c_raw_w, ex_p1_fp_fmt_w, 1'b1);
      mux_sca1_req_c.rd       = ex_p1_fp_rd_w;
      mux_sca1_req_c.dst_fp   = 1'b1;
      mux_sca1_req_c.mod_fs   = 1'b1;
      mux_sca1_req_c.is_guest = 1'b0;
    end
`endif

    if (in_guest_fe_c && fe_scad_req_w.valid) begin
      mux_scad_req_c = fe_scad_req_w;
    end else if (slow_fp_ds_go_c || ex_scad_fire_w) begin
      mux_scad_req_c.valid    = 1'b1;
      mux_scad_req_c.is_sqrt  = slow_fp_ds_go_c ? cur_fp_dec_w.is_sqrt : ex_fp_ds_sqrt_w;
      mux_scad_req_c.fmt      = slow_fp_ds_go_c ? cur_fp_dec_w.dst_fmt : ex_fp_dfmt_w;
      mux_scad_req_c.rm       = slow_fp_ds_go_c ? cur_fp_dec_w.rm      : ex_fp_rm_w;
      mux_scad_req_c.a        = fpr_r0a_ub_c;
      mux_scad_req_c.b        = fpr_r0b_ub_c;
      mux_scad_req_c.rd       = slow_fp_ds_go_c ? cur_fp_dec_w.rd      : ex_fp_rd_w;
      mux_scad_req_c.is_guest = 1'b0;
    end
  end

  wire       fp_flags_we_c = (sca0_rsp_w.valid && !sca0_rsp_w.is_guest) ||
                             sca1_live_ok_c || fp_p1_hold_ok_c ||
                             scad_take_c;
  wire [4:0] fp_fflags_c   = ((sca0_rsp_w.valid && !sca0_rsp_w.is_guest) ? sca0_rsp_w.fflags : 5'd0) |
                             (sca1_live_ok_c                             ? sca1_rsp_w.fflags : 5'd0) |
                             (fp_p1_hold_ok_c                            ? fp_p1_hold_fflags_q : 5'd0) |
                             (scad_take_c                                ? scad_rsp_w.fflags : 5'd0);
  wire       fp_dirty_c    = wb_fp_ld_commit_c ||
                             (sca0_rsp_w.valid && !sca0_rsp_w.is_guest && sca0_rsp_w.mod_fs) ||
                             (sca1_live_ok_c && sca1_rsp_w.mod_fs) ||
                             fp_p1_hold_ok_c ||
                             scad_take_c;
  wire [1:0] fp_ops_inc_c  = {1'b0, (sca0_rsp_w.valid || ex_fp_ld_fire_w || ex_fp_st_fire_w)} +
                             {1'b0, (sca1_live_ok_c || fp_p1_hold_ok_c || (scad_rsp_w.valid && scad_rsp_ready_c))};

  always_ff @(posedge clk_i) begin : ff_fpr_scoreboard
    if (rst_i) begin
      fp_busy_mask_q      <= 32'd0;
`ifndef GOWIN_FPGA_FIT
      fp_p1_mem_pend_q    <= 1'b0;
      fp_p1_mem_kill_q    <= 1'b0;
      fp_p1_s1_q          <= 1'b0;
      fp_p1_s2_q          <= 1'b0;
      fp_p1_s3_q          <= 1'b0;
      fp_p1_hold_v_q      <= 1'b0;
      fp_p1_hold_rd_q     <= 5'd0;
      fp_p1_hold_dat_q    <= 32'd0;
      fp_p1_hold_fflags_q <= 5'd0;
`endif
      fp_ld_skid_v_q      <= 1'b0;
      fp_ld_skid_rd_q     <= 5'd0;
      fp_ld_skid_dat_q    <= 32'd0;
    end else begin
      if (wb_fp_ld_commit_c && !fp_ld_take_c) begin
        fp_ld_skid_v_q   <= 1'b1;
        fp_ld_skid_rd_q  <= wb_rd_w;
        fp_ld_skid_dat_q <= wb_fp_ld_dat_c;
      end else if (fp_skid_take_c) begin
        fp_ld_skid_v_q   <= 1'b0;
      end

      if ((st_q == CORE_FETCH) && !fp_pipe_busy_w && !fp_ld_skid_v_q && !fp_p1_hold_v_q) begin
        fp_busy_mask_q <= 32'd0;
      end else begin
        fp_busy_mask_q <= (fp_busy_mask_q & ~fp_wb_clr_mask_c) | fp_set_mask_c;
      end

`ifndef GOWIN_FPGA_FIT
      fp_p1_mem_pend_q <= fp_p1_new_mem_c || (fp_p1_mem_pend_q && !fp_p1_mem_done_c && !fp_p1_mem_err_c);
      fp_p1_mem_kill_q <= (fp_p1_mem_err_c && fp_p1_s2_q) || (fp_p1_mem_kill_q && !fp_p1_s3_q);
      fp_p1_s1_q       <= fp_p1_new_mem_c;
      fp_p1_s2_q       <= fp_p1_keep_trk_c && fp_p1_s1_q && !sca_s1_squash_c;
      fp_p1_s3_q       <= fp_p1_keep_trk_c && fp_p1_s2_q;
      if (sca1_hold_c) begin
        fp_p1_hold_v_q      <= 1'b1;
        fp_p1_hold_rd_q     <= sca1_rsp_w.rd;
        fp_p1_hold_dat_q    <= sca1_rsp_w.data[31:0];
        fp_p1_hold_fflags_q <= sca1_rsp_w.fflags;
      end else if (fp_p1_hold_ok_c || fp_p1_hold_drop_c) begin
        fp_p1_hold_v_q      <= 1'b0;
      end
`endif
    end
  end

  // Unified Native + Guest VPU Request & VRF External Port
  vpu_req_t host_vpu_req_c;
  always_comb begin : comb_host_vpu_req
    host_vpu_req_c = '0;
    if ((st_q == CORE_EXEC) && !cur_from_guest_q && mstatus_vs_on_w &&
        !(rvv_dec_w.is_fp && (rvv_dec_w.form == 2'd1) && !mstatus_fs_on_w) &&
        rvv_dec_w.is_op && vpu_req_r_w &&
        (!vtype_w[63] || (cur_ir_q[31:26] == 6'b100111 && cur_ir_q[14:12] == 3'b011))) begin
      host_vpu_req_c.valid     = 1'b1;
      host_vpu_req_c.aux_class = rvv_dec_w.aux_class;
      host_vpu_req_c.aux_sub   = rvv_dec_w.aux_sub;
      host_vpu_req_c.is_fp     = rvv_dec_w.is_fp;
      host_vpu_req_c.fp_fmt    = rvv_dec_w.fp_fmt;
      host_vpu_req_c.op        = rvv_dec_w.op;
      host_vpu_req_c.form      = rvv_dec_w.form;
      host_vpu_req_c.vsew      = vtype_w[5:3];
      host_vpu_req_c.vl        = (cur_ir_q[31:26] == 6'b100111 && cur_ir_q[14:12] == 3'b011) ? compute_vlmax(vtype_w[5:3]) : vl_w;
      host_vpu_req_c.vstart    = (cur_ir_q[31:26] == 6'b100111 && cur_ir_q[14:12] == 3'b011) ? 7'd0 : vstart_w;
      host_vpu_req_c.mask_en   = rvv_dec_w.mask_en;
      host_vpu_req_c.vd        = cur_ir_q[11:7];
      host_vpu_req_c.vs1       = (cur_ir_q[31:26] == 6'b100111 && cur_ir_q[14:12] == 3'b011) ? cur_ir_q[24:20] : cur_ir_q[19:15];
      host_vpu_req_c.vs2       = cur_ir_q[24:20];
      host_vpu_req_c.vsrc3     = cur_ir_q[11:7];
      host_vpu_req_c.need_vs1  = rvv_dec_w.need_vs1;
      host_vpu_req_c.need_src3 = rvv_dec_w.need_src3;
      host_vpu_req_c.scalar    = (rvv_dec_w.form == 2'd2) ? {{59{cur_ir_q[19]}}, cur_ir_q[19:15]}
                               : (rvv_dec_w.is_fp && (rvv_dec_w.form == 2'd1))
                                 ? {32'd0, fpr_r0a_ub_c}
                                 : rs1_val_w;
    end
  end

  wire vpu_req_t mux_vpu_req_c = fe_vpu_req_w.valid ? fe_vpu_req_w : host_vpu_req_c;
  wire        ext_vrf_re_c     = g_vrf_re_w || (fe_vmem_req_w.valid && fe_vmem_req_w.we) ||
                                 ((st_q == CORE_EXEC) && !cur_from_guest_q && rvv_dec_w.is_ldst);
  wire [4:0]  ext_vrf_ra_c     = g_vrf_re_w ? g_vrf_raddr_w
                               : (fe_vmem_req_w.valid && fe_vmem_req_w.we) ? fe_vmem_req_w.vreg : cur_ir_q[11:7];
  wire        ext_vrf_we_c     = vmem_vrf_we_w || g_vrf_we_w;
  wire [4:0]  ext_vrf_wa_c     = vmem_vrf_we_w ? vmem_vrf_waddr_w : g_vrf_waddr_w;
  wire [127:0] ext_vrf_wd_c    = vmem_vrf_we_w ? vmem_vrf_wdata_w : g_vrf_wdata_w;

  // Shared CSR / Slow MulDiv / VMEM / Trap Muxes
  wire host_csr_exec_c  = (st_q == CORE_EXEC) && !cur_from_guest_q && dec_ctl_q.valid && !amo_dec_w.valid &&
                          !rvv_dec_w.is_vset && !rvv_dec_w.is_ldst && !rvv_dec_w.is_op &&
                          !(!cur_is_rvc_q && (cur_ir_q == INSN_WFI)) &&
                          (dec_ctl_q.csr_reads || dec_ctl_q.csr_writes);
  wire host_csr_wr_en_c = host_csr_exec_c && dec_ctl_q.csr_writes && csr_legal_w;

  wire md_req_v_c = (st_q == CORE_EXEC) && dec_ctl_q.valid && dec_ctl_q.is_muldiv &&
                    (cur_from_guest_q || (!amo_dec_w.valid && !rvv_dec_w.is_vset && !rvv_dec_w.is_ldst && !rvv_dec_w.is_op));
  wire lsu_vmem_req_t mux_vmem_req_c = fe_vmem_req_w.valid ? fe_vmem_req_w : vmem_req_q;
`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: RV64 + Chimera trap causes always have bits [62:8] == 0, and guest
  // fe_trap_req_w.epc[63:32] is always g_arch_pc_w[63:32] (g_pc_hi_q) -> trims 142 FFs + FSM muxes!
  trap_req_t          mux_trap_req_c;
  always_comb begin : comb_mux_trap_fit
    mux_trap_req_c       = fe_trap_req_w.valid ? fe_trap_req_w : core_trap_req_q;
    mux_trap_req_c.cause = {fe_trap_req_w.valid ? fe_trap_req_w.cause[63] : core_trap_req_q.cause[63],
                            55'd0,
                            fe_trap_req_w.valid ? fe_trap_req_w.cause[7:0] : core_trap_req_q.cause[7:0]};
    if (fe_trap_req_w.valid) begin
      mux_trap_req_c.epc = {g_arch_pc_w[63:32], fe_trap_req_w.epc[31:0]};
    end
  end
  // Single shared trap-vector delegation unit (replaces 18x inline calc_trap_vec calls!)
  wire [63:0]         trap_vec_w     = calc_trap_vec(mux_trap_req_c.cause, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`else
  wire trap_req_t     mux_trap_req_c = fe_trap_req_w.valid ? fe_trap_req_w : core_trap_req_q;
`endif

  // =========================================================================
  // 4. Modular Sub-Block Instantiations (Textbook Unified Shared Backend!)
  // =========================================================================
  // [A0-P1-01]: Unified ECOS Hard-SRAM MBIST Collar Routing (zero FPGA overhead when tied 0!)
  logic [5:0]   mbist_sel_q;
  logic [63:0]  if_mbist_dout_w, bpu_mbist_dout_w;
  logic [127:0] lsu_mbist_dout_w, vpu_mbist_dout_w;
  wire          mb_en_if_c  = mbist_en_i && (mbist_sel_i <= 6'd8);
  wire          mb_en_l1d_c = mbist_en_i && (mbist_sel_i >= 6'd9) && (mbist_sel_i <= 6'd13);
  wire [5:0]    mb_l1d_idx_c = mbist_sel_i - 6'd9;
  wire          mb_en_bpu_c = mbist_en_i && (mbist_sel_i[5:3] == 3'b010) && (mbist_sel_i[2:0] <= 3'd5);
  wire          mb_en_vpu_c = mbist_en_i && (mbist_sel_i == 6'd23);
  wire          mb_en_lsu_c = mbist_en_i && mbist_sel_i[5] && (mbist_sel_i[1:0] == 2'd3);

  always_ff @(posedge clk_i) begin : ff_mbist_sel_d
    if (rst_i)           mbist_sel_q <= 6'd0;
    else if (mbist_en_i) mbist_sel_q <= mbist_sel_i;
  end

  mcu_if_stage #(.RESET_PC(RESET_PC)) u_if_stage (
      .clk_i                 (clk_i),
      .rst_i                 (rst_i),
      .bram_if_en_o          (bram_if_en_o),
      .bram_if_adr_o         (bram_if_adr_o),
      .bram_if_dat_i         (bram_if_dat_i),
      .ic_flush_i            (host_fence_i_q),
      .ic_fill_busy_o        (ic_fill_busy_w),
      .ic_pmu_hits_o         (ic_pmu_hits_o),
      .ic_pmu_misses_o       (ic_pmu_misses_o),
      .in_npipe_i            (in_npipe_c),
      .np_enter_i            (np_enter_c),
      .enter_pc_i            (pc_q),
      .np_stall_id_i         (np_stall_id_c),
      .np_ex_redir_i         (ex_redir_w),
      .np_ex_redir_tgt_i     (ex_redir_tgt_w),
      .mstatus_fs_on_i       (mstatus_fs_on_w),
      .frm_legal_i           (frm_w < 3'd5),
      .bpu_pred_en_o         (bpu_pred_en_w),
      .bpu_pred_pc_o         (bpu_pred_pc_w),
      .bpu_pred_i            (bpu_pred_w),
      .bpu_spec_redir_o      (bpu_spec_redir_w),
      .bpu_spec_is_call_o    (bpu_spec_is_call_w),
      .bpu_spec_is_ret_o     (bpu_spec_is_ret_w),
      .bpu_spec_link_pc_o    (bpu_spec_link_pc_w),
      .bpu_spec_cond_o       (bpu_spec_cond_w),
      .bpu_spec_cond_taken_o (bpu_spec_cond_taken_w),
      .nif_pc_o              (nif_pc_w),
      .nif_next_pc_o         (nif_next_pc_w),
      .nif_word32_o          (nif_word32_w),
      .nif_is_rvc_o          (nif_is_rvc_w),
      .nif_in_bram_o         (nif_in_bram_w),
      .nif_ready_o           (nif_ready_w),
      .nif_consume_o         (nif_consume_w),
      .nif_pred_o            (nif_pred_w),
      .nif_p1_valid_o        (nif_p1_valid_w),
      .nif_p1_word32_o       (nif_p1_word32_w),
      .nif_p1_is_rvc_o       (nif_p1_is_rvc_w),
      .nif_acc_err_o         (nif_acc_err_w),
      .nif_acc_err_hi_o      (nif_acc_err_hi_w),
      .nif_exc_cause_o       (nif_exc_cause_w),
      .lookup_pc_i           (fe_guest_active_c ? g_lookup_pc_w : pc_q),
      .ibuf_inval_i          (ibuf_inval_q),
      .ibuf_refill_start_i   (fe_guest_active_c ? g_ibuf_refill_start_w : host_ibuf_refill_q),
      .ibuf_refill_pc_i      (fe_guest_active_c ? g_lookup_pc_w : pc_q),
      .ibuf_hi_oob_i         (fe_guest_active_c ? g_ibuf_hi_oob_w : 1'b0),
      .ibuf_for_guest_i      (fe_guest_active_c),
      .ibuf_hit_o            (ibuf_hit_w),
      .ibuf_win64_o          (ibuf_win64_w),
      .ibuf_fetch_is_rvc_o   (ibuf_fetch_is_rvc_w),
      .ibuf_refill_busy_o    (ibuf_refill_busy_w),
      .ibuf_refill_done_o    (ibuf_refill_done_w),
      .ibuf_refill_err_o     (ibuf_refill_err_w),
      .ibuf_refill_cause_o   (ibuf_refill_cause_w),
      .ibuf_refill_tval_o    (ibuf_refill_tval_w),
      .ibuf_hi_err_o         (ibuf_hi_err_w),
      .ibuf_hi_err_lim_o     (ibuf_hi_err_lim_w),
      .ibuf_hi_err_cause_o   (ibuf_hi_err_cause_w),
      .ibuf_hi_err_tval_o    (ibuf_hi_err_tval_w),
      .ibuf_pa0_o            (ibuf_pa0_w),
      .mmu_if_en_i           (if_mmu_active_c),
      .pmp_if_en_i           (if_pmp_active_c),
      .immu_req_valid_o      (immu_req_valid_w),
      .immu_va_o             (immu_va_w),
      .immu_bytes_o          (immu_bytes_w),
      .immu_cancel_o         (immu_cancel_w),
      .immu_uitlb_hit_inc_o  (immu_uitlb_hit_inc_w),
      .immu_hit_i            (immu_hit_w),
      .immu_pa_i             (immu_pa_w),
      .immu_pbmt_i           (immu_pbmt_w),
      .immu_pmp_ok_i         (immu_pmp_ok_w),
      .immu_pmp_uni_i        (immu_pmp_uni_w),
`ifdef GOWIN_FPGA_FIT
      .immu_pmp_gnt_i        (immu_pmp_gnt_w),
`endif
      .immu_rsp_valid_i      (immu_rsp_valid_w),
      .immu_rsp_pa_i         (immu_rsp_pa_w),
      .immu_rsp_pbmt_i       (immu_rsp_pbmt_w),
      .immu_rsp_fault_i      (immu_rsp_fault_w),
      .immu_rsp_cause_i      (immu_rsp_cause_w),
      .immu_rsp_tval_i       (immu_rsp_tval_w),
      .imem_arvalid_o        (imem_arvalid_o),
      .imem_arready_i        (imem_arready_i),
      .imem_araddr_o         (imem_araddr_o),
      .imem_arlen_o          (imem_arlen_o),
      .imem_rvalid_i         (imem_rvalid_i),
      .imem_rready_o         (imem_rready_o),
      .imem_rdata_i          (imem_rdata_i),
      .imem_rresp_i          (imem_rresp_i),
      .imem_rlast_i          (imem_rlast_i),
      .mbist_en_i            (mb_en_if_c),
      .mbist_we_i            (mbist_we_i),
      .mbist_sel_i           (mbist_sel_i[3:0]),
      .mbist_addr_i          (mbist_addr_i[8:0]),
      .mbist_din_i           (mbist_din_i[63:0]),
      .mbist_dout_o          (if_mbist_dout_w)
  );

  mcu_bpu u_bpu (
      .clk_i                (clk_i),
      .rst_i                (rst_i),
      .flush_btb_i          (host_fence_i_q || (bpu_gflush_c && (bpu_guest_epoch_q == 3'd7))),
      .guest_flush_i        (bpu_gflush_c),
      .pred_en_i            (in_guest_fe_c ? fe_bpu_pred_en_w : bpu_pred_en_w),
      .pred_guest_i         (in_guest_fe_c),
      .guest_epoch_i        (bpu_guest_epoch_q),
      .pred_pc_i            (in_guest_fe_c ? fe_bpu_pred_pc_w : bpu_pred_pc_w),
      .pred_o               (bpu_pred_w),
      .spec_redirect_fire_i (in_npipe_c && bpu_spec_redir_w),
      .spec_is_call_i       (bpu_spec_is_call_w),
      .spec_is_ret_i        (bpu_spec_is_ret_w),
      .spec_link_pc_i       (bpu_spec_link_pc_w),
      .spec_cond_fire_i     (in_guest_fe_c ? fe_bpu_spec_cond_w : bpu_spec_cond_w),
      .spec_cond_taken_i    (in_guest_fe_c ? fe_bpu_spec_tkn_w  : bpu_spec_cond_taken_w),
      .upd_i                (bpu_upd_w),
      .g_ras_active_i       (in_guest_fe_c),
      .g_ras_flush_i        (chim_guest_flush_w),
      .g_ras_push_i         (fe_ras_push_w),
      .g_ras_link_i         (fe_ras_link_w),
      .g_ras_pop_i          (fe_ras_pop_w),
      .g_ras_restore_i      (fe_ras_restore_w),
      .g_ras_restore_sp_i   (fe_ras_restore_sp_w),
      .g_ras_restore_cnt_i  (fe_ras_restore_cnt_w),
      .g_ras_valid_o        (bpu_g_ras_valid_w),
      .g_ras_top_o          (bpu_g_ras_top_w),
      .g_ras_sp_o           (bpu_g_ras_sp_w),
      .g_ras_cnt_o          (bpu_g_ras_cnt_w),
      .pmu_preds_o          (bpu_pmu_preds_w),
      .pmu_mispreds_o       (bpu_pmu_mispreds_w),
      .mbist_hold_i         (mbist_en_i),
      .mbist_en_i           (mb_en_bpu_c),
      .mbist_we_i           (mbist_we_i),
      .mbist_sel_i          (mbist_sel_i[2:0]),
      .mbist_addr_i         (mbist_addr_i[7:0]),
      .mbist_din_i          (mbist_din_i[63:0]),
      .mbist_dout_o         (bpu_mbist_dout_w)
  );

  mcu_id_rf_stage #(
      .RESET_PC            (RESET_PC),
      .PIPE_MUL_EN         (PIPE_MUL_EN),
      .EPOCH_WRAP_MAX      (EPOCH_WRAP_MAX),
      .CHIMERA_V32_NANO_EN (CHIMERA_V32_NANO_EN)
  ) u_id_rf (
      .clk_i              (clk_i),
      .rst_i              (rst_i),
      .in_npipe_i         (in_npipe_c),
      .in_guest_pipe_i    (in_guest_pipe_c),
      .np_enter_i         (np_enter_c),
      .np_flush_id_i      (ex_squash_w || ex_redir_w || g_ex_squash_w || g_ex_redir_w || np_flush_all_c),
      .np_flush_ex_i      (ex_squash_w || ex_redir_w || g_ex_squash_w || g_ex_redir_w || np_flush_all_c),
      .np_flush_all_i     (np_flush_all_c),
      .np_stall_id_i      (np_stall_id_c),
      .np_stall_ex_i      (np_stall_ex_c),
      .irq_take_i         (irq_take_w),
      .chim_guest_flush_i (chim_guest_flush_w),
      .rf_scrub_busy_o    (rf_scrub_busy_w),
      .mstatus_fs_on_i       (mstatus_fs_on_w),
      .frm_i                 (frm_w),
      .fp_busy_mask_i        (fp_busy_mask_q),
      .fp_wb_clr_mask_i      (fp_wb_clr_mask_c),
      .ex_fp_wr_mask_i       (ex_fp_wr_mask_w),
      .vpu_sca_lanes_ready_i (sca_lanes_ready_w),
      .vpu_scad_ready_i      (scad_ready_w && !ex_scad_fire_w),
      .fpr_scrub_busy_i      (fpr_scrub_busy_w),
      .nif_ready_i        (nif_ready_w),
      .nif_pc_i           (nif_pc_w),
      .nif_next_pc_i      (nif_next_pc_w),
      .nif_word32_i       (nif_word32_w),
      .nif_is_rvc_i       (nif_is_rvc_w),
      .nif_in_bram_i      (nif_in_bram_w),
      .nif_pred_i         (nif_pred_w),
      .nif_p1_valid_i     (nif_p1_valid_w),
      .nif_p1_word32_i    (nif_p1_word32_w),
      .nif_p1_is_rvc_i    (nif_p1_is_rvc_w),
      .nif_acc_err_i      (nif_acc_err_w),
      .nif_acc_err_hi_i   (nif_acc_err_hi_w),
      .nif_exc_cause_i    (nif_exc_cause_w),
      .fe_pipe_valid_i    (fe_pipe_valid_w),
      .fe_pipe_pc_i       (fe_pipe_pc_w),
      .fe_pipe_insn32_i   (fe_pipe_insn32_w),
      .fe_pipe_sb_i       (fe_pipe_sb_w),
      .fe_pipe_pred_i     (bpu_pred_w),
      .fe_pipe_p1_valid_i (fe_pipe_p1_valid_w),
      .fe_pipe_p1_insn32_i(fe_pipe_p1_insn32_w),
      .fe_pipe_p1_sb_i    (fe_pipe_p1_sb_w),
      .chim_linmem_base32_i(chim_linmem_base_w[31:0]),
      .fe_pipe_ready_o    (fe_pipe_ready_w),
      .id_v_o             (id_v_w),
      .id_from_guest_o    (id_from_guest_w),
      .id_pc_o            (id_pc_w),
      .id_next_pc_o       (id_next_pc_w),
      .id_ir_o            (id_ir_w),
      .id_is_rvc_o        (id_is_rvc_w),
      .id_acc_err_o       (id_acc_err_w),
      .id_acc_err_hi_o    (id_acc_err_hi_w),
      .id_exc_cause_o     (id_exc_cause_w),
      .np_dec_o           (np_dec_w),
      .np_id_is_fast_o    (np_id_is_fast_w),
      .np_id_lu_o         (np_id_lu_w),
      .np_id_drain_o      (np_id_drain_w),
      .id_to_ex_o         (id_to_ex_w),
      .id_wr_nzcv_o       (id_wr_nzcv_w),
      .id_tos_busy_mask_o (id_tos_busy_mask_w),
      .ex_v_i             (ex_v_w),
      .ex_from_guest_i    (ex_from_guest_w),
      .ex_is_mul_i        (ex_is_mul_w),
      .ex_mem_kind_i      (ex_mem_kind_w),
      .ex_r1_bank_i       (ex_r1_bank_w),
      .ex_r2_bank_i       (ex_r2_bank_w),
      .ex_rd_bank_i       (ex_rd_bank_w),
      .ex_rs1_i           (ex_rs1_w),
      .ex_rs2_i           (ex_rs2_w),
      .ex_rd_i            (ex_rd_w),
      .ex_p1_r1_bank_i    (ex_p1_r1_bank_w),
      .ex_p1_r2_bank_i    (ex_p1_r2_bank_w),
      .ex_p1_rs1_i        (ex_p1_rs1_w),
      .ex_p1_rs2_i        (ex_p1_rs2_w),
      .mem_v_i            (mem_v_w),
      .mem_reg_wr_i       (mem_reg_wr_w),
      .mem_is_load_i      (mem_is_load_w),
      .mem_is_mul_i       (mem_is_mul_w),
      .mem_rd_bank_i      (mem_rd_bank_w),
      .mem_rd_i           (mem_rd_w),
      .mem_alu_res_i      (mem_alu_res_w),
      .mem_fwd_data_i     (mem_fwd_data_w),
      .mem_ld_hi0_i       (mem_ld_hi0_w),
      .mem_p1_v_i         (mem_p1_v_w),
      .mem_p1_reg_wr_i    (mem_p1_reg_wr_w),
      .mem_p1_rd_bank_i   (mem_p1_rd_bank_w),
      .mem_p1_rd_i        (mem_p1_rd_w),
      .mem_p1_data_i      (mem_p1_data_w),
      .wb_v_i             (wb_v_w),
      .wb_reg_wr_i        (wb_reg_wr_w),
      .wb_rd_bank_i       (wb_rd_bank_w),
      .wb_rd_i            (wb_rd_w),
      .wb_data_i          (wb_data_w),
      .wb_p1_v_i          (wb_p1_v_w),
      .wb_p1_reg_wr_i     (wb_p1_reg_wr_w),
      .wb_p1_rd_bank_i    (wb_p1_rd_bank_w),
      .wb_p1_rd_i         (wb_p1_rd_w),
      .wb_p1_data_i       (wb_p1_data_w),
      .np_rs1_fwd_o         (np_rs1_fwd_w),
      .np_rs2_fwd_o         (np_rs2_fwd_w),
      .np_rs1_nol0_fwd_o    (np_rs1_nol0_fwd_w),
      .np_rs2_nol0_fwd_o    (np_rs2_nol0_fwd_w),
      .ex_rs1_from_mem_ld_o (ex_rs1_from_mem_ld_w),
      .ex_rs2_from_mem_ld_o (ex_rs2_from_mem_ld_w),
      .ex_rs1_hi0_o         (ex_rs1_hi0_w),
      .np_p1_rs1_fwd_o      (np_p1_rs1_fwd_w),
      .np_p1_rs2_fwd_o      (np_p1_rs2_fwd_w),
      .slow_dec_word_i    (dec_word_c),
      .slow_dec_16_i      (dec_is16_c),
      .slow_dec_o         (slow_dec_w),
      .slow_rf_re_i       (slow_rf_re_c),
      .slow_rf_r1_bank_i  (slow_rf_r1_bank_c),
      .slow_rf_r1_i       (slow_rf_r1_c),
      .slow_rf_r2_bank_i  (slow_rf_r2_bank_c),
      .slow_rf_r2_i       (slow_rf_r2_c),
      .rs1_val_o          (rs1_val_w),
      .rs2_val_o          (rs2_val_w),
      .amo_rd_val_o       (amo_rd_val_w),
      .amo_rd_idx_i       (amo_rd_idx_w),
      .v32_rf_sp_idx_i    (v32_eff_sp_reg_w),
      .v32_rf_sp_val_o    (v32_rf_sp_val_w),
      .v32_dyn_r1_bank_i  (v32_dyn_r1_bank_w),
      .v32_dyn_r1_idx_i   (v32_dyn_r1_idx_w),
      .v32_dyn_r1_val_o   (v32_dyn_r1_val_w),
      .v32_dyn_r2_bank_i  (v32_dyn_r2_bank_w),
      .v32_dyn_r2_idx_i   (v32_dyn_r2_idx_w),
      .v32_dyn_r2_val_o   (v32_dyn_r2_val_w),
      .rf_wb_we_i           (rf_wb_we_q),
      .rf_wb_host_preload_i (rf_wb_host_preload_q),
      .rf_wb_bank_i         (rf_wb_bank_q),
      .rf_wb_addr_i       (rf_wb_addr_q),
      .rf_wb_data_i       (rf_wb_data_q),
      .rf_wb_p1_we_i      (rf_wb_p1_we_q),
      .rf_wb_p1_bank_i    (rf_wb_p1_bank_q),
      .rf_wb_p1_addr_i    (rf_wb_p1_addr_q),
      .rf_wb_p1_data_i    (rf_wb_p1_data_q),
      .cur_ir_i           (cur_ir_q),
      .cur_is_rvc_i       (cur_is_rvc_q),
      .vtype_i            (vtype_w),
      .vl_i               (vl_w),
      .vstart_i           (vstart_w),
      .amo_dec_o          (amo_dec_w),
      .rvv_dec_o          (rvv_dec_w),
      .cur_fp_dec_o       (cur_fp_dec_w),
      .vset_new_vtype_o   (vset_new_vtype_w),
      .vset_new_vl_o      (vset_new_vl_w)
  );

  mcu_ex_stage #(.RESET_PC(RESET_PC), .PIPE_MUL_EN(PIPE_MUL_EN), .OPT1_AGU_EN(OPT1_AGU_EN)) u_ex_stage (
      .clk_i              (clk_i),
      .rst_i              (rst_i),
      .in_npipe_i         (in_pipe_c),
      .np_enter_i         (np_enter_c),
      .np_flush_ex_i      (ex_squash_w || ex_redir_w || g_ex_squash_w || g_ex_redir_w || np_flush_all_c),
      .np_flush_all_i     (np_flush_all_c),
      .np_stall_ex_i      (np_stall_ex_c),
      .np_stall_mem_i     (np_stall_mem_w),
      .id_to_ex_i           (id_to_ex_w),
      .np_rs1_fwd_i         (np_rs1_fwd_w),
      .np_rs2_fwd_i         (np_rs2_fwd_w),
      .np_rs1_nol0_fwd_i    (np_rs1_nol0_fwd_w),
      .np_rs2_nol0_fwd_i    (np_rs2_nol0_fwd_w),
      .ex_rs1_from_mem_ld_i (ex_rs1_from_mem_ld_w),
      .ex_rs2_from_mem_ld_i (ex_rs2_from_mem_ld_w),
      .ex_rs1_hi0_i         (ex_rs1_hi0_w),
      .mem_ld_fin_i         (mem_fwd_data_w),
      .np_p1_rs1_fwd_i      (np_p1_rs1_fwd_w),
      .np_p1_rs2_fwd_i      (np_p1_rs2_fwd_w),
      .ex_v_o             (ex_v_w),
      .ex_from_guest_o    (ex_from_guest_w),
      .ex_is_mul_o        (ex_is_mul_w),
      .ex_pc_o            (ex_pc_w),
      .ex_next_pc_o       (ex_next_pc_w),
      .ex_r1_bank_o       (ex_r1_bank_w),
      .ex_r2_bank_o       (ex_r2_bank_w),
      .ex_rd_bank_o       (ex_rd_bank_w),
      .ex_rs1_o           (ex_rs1_w),
      .ex_rs2_o           (ex_rs2_w),
      .ex_rd_o            (ex_rd_w),
      .ex_p1_r1_bank_o    (ex_p1_r1_bank_w),
      .ex_p1_r2_bank_o    (ex_p1_r2_bank_w),
      .ex_p1_rs1_o        (ex_p1_rs1_w),
      .ex_p1_rs2_o        (ex_p1_rs2_w),
      .ex_mem_kind_o      (ex_mem_kind_w),
      .ex_wr_nzcv_o       (ex_wr_nzcv_w),
      .ex_tos_fwd_v_o     (ex_tos_fwd_v_w),
      .ex_tos_fwd_dat_o   (ex_tos_fwd_dat_w),
      .ex_tos_busy_mask_o (ex_tos_busy_mask_w),
      .mem_mul_nz_o       (mem_mul_nz_w),
      .ex_squash_o        (ex_squash_w),
      .ex_redir_o         (ex_redir_w),
      .ex_redir_tgt_o     (ex_redir_tgt_w),
      .fe_live_nzcv_i     (fe_live_nzcv_w),
      .fe_spec_br_tgt_i   (fe_spec_br_tgt_w),
      .fe_spec_force_mispred_i(fe_spec_force_mispred_w),
      .g_ex_squash_o      (g_ex_squash_w),
      .g_ex_br_ok_o       (g_ex_br_ok_w),
      .g_ex_redir_o       (g_ex_redir_w),
      .g_ex_redir_taken_o (g_ex_redir_taken_w),
      .g_ex_redir_tgt_o   (g_ex_redir_tgt_w),
      .bpu_upd_o          (bpu_upd_w),
      .ex_md_stall_o      (ex_md_stall_w),
      .ex_nzcv_mask_o     (ex_nzcv_mask_w),
      .ex_nzcv_val_o      (ex_nzcv_val_w),
      .np_i08_chk_v_o     (np_i08_chk_v_w),
      .np_i08_eff_o       (np_i08_eff_w),
      .np_i08_stat_o      (np_i08_stat_w),
      .np_i08_stat_neg_o  (np_i08_stat_neg_w),
      .np_i08_sz_o        (np_i08_sz_w),
      .np_i08_oob_i       (be_i08_oob_w),
      .np_i08_host_adr_i  (be_i08_host_adr_w),
      .ex_i08_oob_o       (ex_i08_oob_w),
      .ex_i08_defer_o     (ex_i08_defer_w),
      .ex_i08_pc_o        (ex_i08_pc_w),
      .ex_i08_tval_o      (ex_i08_tval_w),
      .g_div_trap_en_i    (!CHIMERA_V32_NANO_EN && !chim_op_byte_sel_w),
      .ex_div_trap_o      (ex_div_trap_w),
      .d_xl_active_i      (d_mmu_active_c || d_pmp_active_c),
      .ex_l0_likely_o     (ex_l0_likely_w),
      .ex_l0_req_v_o      (ex_l0_req_v_w),
      .ex_l0_req_pa_o     (ex_l0_req_pa_w),
      .ex_l0_req_sz_o     (ex_l0_req_sz_w),
      .ex_l0_launched_i   (ex_l0_launched_w),
      .ex_l0_hit_i        (ex_l0_hit_w),
      .np_mul_res_o       (np_mul_res_w),
      .ex_to_mem_o        (ex_to_mem_w),
      .ex_fp_st_data_i    (fpr_r0b_raw_w),
      .ex_fp_wr_mask_o    (ex_fp_wr_mask_w),
      .ex_sca0_fire_o     (ex_sca0_fire_w),
      .ex_sca1_fire_o     (ex_sca1_fire_w),
      .ex_scad_fire_o     (ex_scad_fire_w),
      .ex_fp_ld_fire_o    (ex_fp_ld_fire_w),
      .ex_fp_st_fire_o    (ex_fp_st_fire_w),
      .ex_fp_dual2_o      (ex_fp_dual2_w),
      .ex_fp_dual_mix_o   (ex_fp_dual_mix_w),
      .ex_fp_op_o         (ex_fp_op_w),
      .ex_fp_sfmt_o       (ex_fp_sfmt_w),
      .ex_fp_dfmt_o       (ex_fp_dfmt_w),
      .ex_fp_rm_o         (ex_fp_rm_w),
      .ex_fp_rd_o         (ex_fp_rd_w),
      .ex_fp_rs1_o        (ex_fp_rs1_w),
      .ex_fp_rs2_o        (ex_fp_rs2_w),
      .ex_fp_rs3_o        (ex_fp_rs3_w),
      .ex_fp_dst_fp_o     (ex_fp_dst_fp_w),
      .ex_fp_mod_fs_o     (ex_fp_mod_fs_w),
      .ex_fp_cvt_is64_o   (ex_fp_cvt_is64_w),
      .ex_fp_cvt_signed_o (ex_fp_cvt_signed_w),
      .ex_fp_ds_sqrt_o    (ex_fp_ds_sqrt_w),
      .ex_fp_int_a_o      (ex_fp_int_a_w),
      .ex_p1_fp_op_o      (ex_p1_fp_op_w),
      .ex_p1_fp_fmt_o     (ex_p1_fp_fmt_w),
      .ex_p1_fp_rm_o      (ex_p1_fp_rm_w),
      .ex_p1_fp_rd_o      (ex_p1_fp_rd_w),
      .ex_p1_fp_rs1_o     (ex_p1_fp_rs1_w),
      .ex_p1_fp_rs2_o     (ex_p1_fp_rs2_w),
      .ex_p1_fp_rs3_o     (ex_p1_fp_rs3_w),
      .slow_exec_cap_i    (st_q == CORE_EXEC),
      .slow_pc_i          (cur_pc_q),
      .slow_is_rvc_i      (cur_is_rvc_q),
      .slow_dec_i         (dec_ctl_q),
      .slow_rs1_i         (rs1_val_w),
      .slow_rs2_i         (rs2_val_w),
      .slow_imm_ov_i      (cur_from_guest_q && cur_sb_q.imm_override),
      .slow_imm_val_i     (cur_sb_q.imm_val),
      .slow_cmp32_i       (cur_from_guest_q && cur_sb_q.cmp32),
      .slow_alu_ext_v_i   (cur_from_guest_q && cur_sb_q.alu_ext_v),
      .slow_alu_ext_op_i  (cur_sb_q.alu_ext_op),
      .slow_alu_cin_i     (cur_sb_q.alu_cin),
      .slow_alu_res_o     (slow_alu_res_w),
      .slow_br_taken_o    (slow_br_taken_w),
      .slow_btgt_taken_o  (slow_btgt_taken_w),
      .slow_btgt_target_o (slow_btgt_target_w),
      .md_req_v_i         (md_req_v_c),
      .md_req_r_o         (md_req_r_w),
      .md_op_i            (dec_ctl_q.md_op),
      .md_w_i             (dec_ctl_q.md_w),
      .md_a_i             (rs1_val_w),
      .md_b_i             (rs2_val_w),
      .md_flush_i         (md_flush_q),
      .md_res_v_o         (md_res_v_w),
      .md_res_r_i         (st_q == CORE_WAIT_MD),
      .md_res_data_o      (md_res_data_w)
  );

  // v5.6 External Write-DMA Snoop handshake (see u_l1d_cache below)
  logic l1d_snp_ready_w;
  logic snp_acc_c;

  // v5.6 CPU Store Write-Tap from u_lsu_1p5 (consumer: u_chimera_fe UOC retention filter)
  logic        lsu_st_tap0_v_w, lsu_st_tap1_v_w;
  logic [63:3] lsu_st_tap0_pa_w, lsu_st_tap1_pa_w;

  mcu_lsu_1p5 #(.RESET_PC(RESET_PC)) u_lsu_1p5 (
      .clk_i                   (clk_i),
      .rst_i                   (rst_i),
      .dmem_arvalid_o          (lsu_dmem_arvalid_w),
      .dmem_arready_i          (lsu_dmem_arready_w),
      .dmem_araddr_o           (lsu_dmem_araddr_w),
      .dmem_ar_cacheable_o     (lsu_dmem_ar_cacheable_w),
      .dmem_rvalid_i           (lsu_dmem_rvalid_w),
      .dmem_rready_o           (lsu_dmem_rready_w),
      .dmem_rdata_i            (lsu_dmem_rdata_w),
      .dmem_rresp_i            (lsu_dmem_rresp_w),
      .dmem_rlast_i            (lsu_dmem_rlast_w),
      .dmem_fill256_valid_i    (lsu_dmem_fill256_valid_w),
      .dmem_fill256_data_i     (lsu_dmem_fill256_data_w),
      .dmem_awvalid_o          (lsu_dmem_awvalid_w),
      .dmem_awready_i          (lsu_dmem_awready_w),
      .dmem_awaddr_o           (lsu_dmem_awaddr_w),
      .dmem_wvalid_o           (lsu_dmem_wvalid_w),
      .dmem_wready_i           (lsu_dmem_wready_w),
      .dmem_wdata_o            (lsu_dmem_wdata_w),
      .dmem_wstrb_o            (lsu_dmem_wstrb_w),
      .dmem_wlast_o            (lsu_dmem_wlast_w),
      .dmem_bvalid_i           (lsu_dmem_bvalid_w),
      .dmem_bready_o           (lsu_dmem_bready_w),
      .dmem_bresp_i            (lsu_dmem_bresp_w),
      .l0_en_i                 (l0_en_i),
      .l0_dtcm_en_i            (l0_dtcm_en_i),
      .l0_flash_inv_i          (l0_flash_inv_i),
      .l0_domain_id_i          (l0_domain_id_i),
      .l0_clear_ctrs_i         (l0_clear_ctrs_i),
      .l0_pmu_hits_o           (l0_pmu_hits_o),
      .l0_pmu_misses_o         (l0_pmu_misses_o),
      .l0_pmu_invs_o           (l0_pmu_invs_o),
      .l0_pmu_scrubs_o         (l0_pmu_scrubs_o),
      .l0_scrub_busy_o         (l0_scrub_busy_o),
      .snoop_inv_i             (snp_acc_c),
      .snoop_inv_pa_i          (snoop_inv_pa_i),
      .st_tap0_v_o             (lsu_st_tap0_v_w),
      .st_tap0_pa_o            (lsu_st_tap0_pa_w),
      .st_tap1_v_o             (lsu_st_tap1_v_w),
      .st_tap1_pa_o            (lsu_st_tap1_pa_w),
      .in_npipe_i              (in_pipe_c),
      .np_enter_i              (np_enter_c),
      .np_flush_mem_i          (np_flush_all_c),
      .ex_l0_likely_i          (ex_l0_likely_w),
      .ex_l0_req_v_i           (ex_l0_req_v_w),
      .ex_l0_req_pa_i          (ex_l0_req_pa_w),
      .ex_l0_req_sz_i          (ex_l0_req_sz_w),
      .ex_l0_launched_o        (ex_l0_launched_w),
      .ex_l0_hit_o             (ex_l0_hit_w),
      .np_mul_res_i            (np_mul_res_w),
      .ex_to_mem_i             (ex_to_mem_w),
      .np_stall_mem_o          (np_stall_mem_w),
      .mem_v_o                 (mem_v_w),
      .mem_pc_o                (mem_pc_w),
      .mem_reg_wr_o            (mem_reg_wr_w),
      .mem_is_load_o           (mem_is_load_w),
      .mem_is_mul_o            (mem_is_mul_w),
      .mem_rd_bank_o           (mem_rd_bank_w),
      .mem_rd_o                (mem_rd_w),
      .mem_alu_res_o           (mem_alu_res_w),
      .mem_fwd_data_o          (mem_fwd_data_w),
      .mem_ld_hi0_o            (mem_ld_hi0_w),
      .mem_tos_busy_mask_o     (mem_tos_busy_mask_w),
      .mem_p1_v_o              (mem_p1_v_w),
      .mem_p1_reg_wr_o         (mem_p1_reg_wr_w),
      .mem_p1_rd_bank_o        (mem_p1_rd_bank_w),
      .mem_p1_rd_o             (mem_p1_rd_w),
      .mem_p1_data_o           (mem_p1_data_w),
      .wb_v_o                  (wb_v_w),
      .wb_reg_wr_o             (wb_reg_wr_w),
      .wb_is_fp_ld_o           (wb_is_fp_ld_w),
      .wb_fp_is_h_o            (wb_fp_is_h_w),
      .wb_rd_bank_o            (wb_rd_bank_w),
      .wb_rd_o                 (wb_rd_w),
      .wb_data_o               (wb_data_w),
      .wb_from_guest_o         (wb_from_guest_w),
      .wb_guest_commit_o       (wb_guest_commit_w),
      .wb_guest_commit2_o      (wb_guest_commit2_w),
      .wb_guest_commit3_o      (wb_guest_commit3_w),
      .wb_guest_extra_ret_o    (wb_guest_extra_ret_w),
      .pipe_cap_v_o            (pipe_cap_v_w),
      .pipe_cap_kind_o         (pipe_cap_kind_w),
      .pipe_cap_data_o         (pipe_cap_data_w),
      .wb_p1_v_o               (wb_p1_v_w),
      .wb_p1_reg_wr_o          (wb_p1_reg_wr_w),
      .wb_p1_rd_bank_o         (wb_p1_rd_bank_w),
      .wb_p1_rd_o              (wb_p1_rd_w),
      .wb_p1_data_o            (wb_p1_data_w),
      .wb_p1_guest_commit_o    (wb_p1_guest_commit_w),
      .wb_p1_guest_extra_ret_o (wb_p1_guest_extra_ret_w),
      .np_mem_err_o            (np_mem_err_w),
      .np_mem_err_we_o         (np_mem_err_we_w),
      .np_mem_err_from_guest_o (np_mem_err_from_guest_w),
      .np_mem_err_pc_o         (np_mem_err_pc_w),
      .np_mem_err_adr_o        (np_mem_err_adr_w),
      .np_mem_err_cause_o      (np_mem_err_cause_w),
      .stb_empty_o             (stb_empty_w),
      .stb_drain_active_o      (stb_drain_active_w),
      .stb_bus_err_clr_i       (stb_bus_err_clr_w),
      .stb_bus_err_o           (stb_bus_err_w),
      .stb_bus_err_adr_o       (stb_bus_err_adr_w),
      .stb_b_err_pulse_o       (stb_b_err_pulse_w),
      .rsv_valid_o             (rsv_valid_w),
      .rsv_addr_o              (rsv_addr_w),
      .rsv_is_dword_o          (rsv_is_dword_w),
      .rsv_clear_i             (host_rsv_clr_q || fe_trap_req_w.valid),
      .scalar_req_i            (lsu_req_q),
      .vmem_req_i              (mux_vmem_req_c),
      .amo_rd_re_o             (amo_rd_re_w),
      .amo_rd_idx_o            (amo_rd_idx_w),
      .amo_rd_val_i            (amo_rd_val_w),
      .amo_rs2_hi_i            (rs2_val_w),
      .vmem_vrf_rdata_i        (ext_vrf_rdata_w),
      .vmem_v0_mask_i          (vpu_v0_mask_w),
      .vmem_vrf_we_o           (vmem_vrf_we_w),
      .vmem_vrf_waddr_o        (vmem_vrf_waddr_w),
      .vmem_vrf_wdata_o        (vmem_vrf_wdata_w),
      .vmem_vpu_cnt_inc_o      (vmem_vpu_cnt_inc_w),
      .vmem_chk2_v_o           (vmem_chk2_v_w),
      .vmem_chk2_eff_o         (vmem_chk2_eff_w),
      .vmem_chk2_off_o         (vmem_chk2_off_w),
      .vmem_chk2_oob_i         (vmem_chk2_oob_w),
      .lsu_busy_o              (lsu_busy_w),
      .lsu_done_o              (lsu_done_w),
      .lsu_err_o               (lsu_err_w),
      .lsu_err_is_oob_o        (lsu_err_is_oob_w),
      .lsu_err_we_o            (lsu_err_we_w),
      .lsu_err_tval_o          (lsu_err_tval_w),
      .lsu_err_cause_o         (lsu_err_cause_w),
      .lsu_rdata_o             (lsu_rdata_w),
      .lsu_rd_bank_o           (lsu_rd_bank_w),
      .lsu_rd_o                (lsu_rd_w),
      .lsu_to_rf_o             (lsu_to_rf_w),
      .lsu_is_vmem_o           (lsu_is_vmem_w),
      .g_wb_req_i              (g_wb_req_w),
      .g_wb_we_i               (g_wb_we_w),
      .g_wb_adr_i              (g_wb_adr_w),
      .g_wb_dat_i              (g_wb_dat_w),
      .g_wb_sel_i              (g_wb_sel_w),
      .g_wb_gnt_o              (g_wb_gnt_w),
      .g_wb_ack_o              (g_wb_ack_w),
      .g_wb_err_o              (g_wb_err_w),
      .g_wb_err_cause_o        (g_wb_err_cause_w),
      .g_wb_dat_o              (g_wb_rdat_w),
      .d_mmu_en_i              (d_mmu_active_c),
      .d_pmp_en_i              (d_pmp_active_c),
      .dmmu_req_valid_o        (dmmu_req_valid_w),
      .dmmu_va_o               (dmmu_va_w),
      .dmmu_kind_o             (dmmu_kind_w),
      .dmmu_is_amo_o           (dmmu_is_amo_w),
      .dmmu_bytes_o            (dmmu_bytes_w),
      .dmmu_cancel_o           (dmmu_cancel_w),
`ifdef GOWIN_FPGA_FIT
      .dmmu_pmp_need_o         (dmmu_pmp_need_w),
`endif
      .dmmu_bare_i             (dmmu_bare_w),
      .dmmu_byp_pmp_ok_i       (dmmu_byp_pmp_ok_w),
`ifdef GOWIN_FPGA_FIT
      .dmmu_pmp_gnt_i          (dmmu_pmp_gnt_w),
`endif
      .dmmu_udtlb_hit_i        (dmmu_udtlb_hit_w),
      .dmmu_udtlb_pa_i         (dmmu_udtlb_pa_w),
      .dmmu_udtlb_pbmt_i       (dmmu_udtlb_pbmt_w),
      .dmmu_udtlb_pmp_ok_i     (dmmu_udtlb_pmp_ok_w),
      .dmmu_udtlb_hit_inc_o    (dmmu_udtlb_hit_inc_w),
      .dmmu_udtlb_fault_inc_o  (dmmu_udtlb_fault_inc_w),
      .dmmu_rsp_valid_i        (dmmu_rsp_valid_w),
      .dmmu_rsp_pa_i           (dmmu_rsp_pa_w),
      .dmmu_rsp_pbmt_i         (dmmu_rsp_pbmt_w),
      .dmmu_rsp_fault_i        (dmmu_rsp_fault_w),
      .dmmu_rsp_cause_i        (dmmu_rsp_cause_w),
      .dmmu_rsp_tval_i         (dmmu_rsp_tval_w),
      .d_bare_pmp_fault_o      (d_bare_pmp_fault_w),
      .ptw_rd_valid_i          (ptw_rd_valid_w),
      .ptw_rd_ready_o          (ptw_rd_ready_w),
      .ptw_rd_addr_i           (ptw_rd_addr_w),
      .ptw_rd_rsp_valid_o      (ptw_rd_rsp_valid_w),
      .ptw_rd_rsp_data_o       (ptw_rd_rsp_data_w),
      .ptw_rd_rsp_err_o        (ptw_rd_rsp_err_w),
      .mbist_en_i              (mb_en_lsu_c),
      .mbist_we_i              (mbist_we_i),
      .mbist_sel_i             (mbist_sel_i[4:2]),
      .mbist_addr_i            (mbist_addr_i[4:0]),
      .mbist_din_i             (mbist_din_i),
      .mbist_dout_o            (lsu_mbist_dout_w)
  );

  // v5.5 16 KiB 2-Way PIPT L1 Data Cache (0-cycle wire bypass when L1D_CACHE_EN=0)
  mcu_l1d_cache_16k #(
      .L1D_CACHE_EN (L1D_CACHE_EN)
  ) u_l1d_cache (
      .clk_i                (clk_i),
      .rst_i                (rst_i),
      .flush_i              (host_fence_i_q || l0_flash_inv_i || !l0_en_i || stb_b_err_pulse_w),
      .s_arvalid_i          (lsu_dmem_arvalid_w),
      .s_arready_o          (lsu_dmem_arready_w),
      .s_araddr_i           (lsu_dmem_araddr_w),
      .s_ar_cacheable_i     (l0_en_i && lsu_dmem_ar_cacheable_w),
      .s_rvalid_o           (lsu_dmem_rvalid_w),
      .s_rready_i           (lsu_dmem_rready_w),
      .s_rdata_o            (lsu_dmem_rdata_w),
      .s_rresp_o            (lsu_dmem_rresp_w),
      .s_rlast_o            (lsu_dmem_rlast_w),
      .s_fill256_valid_o    (lsu_dmem_fill256_valid_w),
      .s_fill256_data_o     (lsu_dmem_fill256_data_w),
      .s_awvalid_i          (lsu_dmem_awvalid_w),
      .s_awready_o          (lsu_dmem_awready_w),
      .s_awaddr_i           (lsu_dmem_awaddr_w),
      .s_wvalid_i           (lsu_dmem_wvalid_w),
      .s_wready_o           (lsu_dmem_wready_w),
      .s_wdata_i            (lsu_dmem_wdata_w),
      .s_wstrb_i            (lsu_dmem_wstrb_w),
      .s_wlast_i            (lsu_dmem_wlast_w),
      .s_bvalid_o           (lsu_dmem_bvalid_w),
      .s_bready_i           (lsu_dmem_bready_w),
      .s_bresp_o            (lsu_dmem_bresp_w),
      .m_arvalid_o          (dmem_arvalid_o),
      .m_arready_i          (dmem_arready_i),
      .m_araddr_o           (dmem_araddr_o),
      .m_arlen_o            (dmem_arlen_o),
      .m_rvalid_i           (dmem_rvalid_i),
      .m_rready_o           (dmem_rready_o),
      .m_rdata_i            (dmem_rdata_i),
      .m_rresp_i            (dmem_rresp_i),
      .m_rlast_i            (dmem_rlast_i),
      .m_fill256_valid_i    (dmem_fill256_valid_i),
      .m_fill256_data_i     (dmem_fill256_data_i),
      .m_awvalid_o          (dmem_awvalid_o),
      .m_awready_i          (dmem_awready_i),
      .m_awaddr_o           (dmem_awaddr_o),
      .m_wvalid_o           (dmem_wvalid_o),
      .m_wready_i           (dmem_wready_i),
      .m_wdata_o            (dmem_wdata_o),
      .m_wstrb_o            (dmem_wstrb_o),
      .m_wlast_o            (dmem_wlast_o),
      .m_bvalid_i           (dmem_bvalid_i),
      .m_bready_o           (dmem_bready_o),
      .m_bresp_i            (dmem_bresp_i),
      .snoop_inv_valid_i    (snoop_inv_valid_i),
      .snoop_inv_pa_i       (snoop_inv_pa_i),
      .snoop_inv_ready_o    (l1d_snp_ready_w),
      .l1d_pmu_hits_o       (l1d_pmu_hits_o),
      .l1d_pmu_misses_o     (l1d_pmu_misses_o),
      .mbist_en_i           (mb_en_l1d_c),
      .mbist_we_i           (mbist_we_i),
      .mbist_sel_i          (mb_l1d_idx_c[2:0]),
      .mbist_addr_i         (mbist_addr_i[8:0]),
      .mbist_din_i          (mbist_din_i[63:0]),
      .mbist_dout_o         (l1d_mbist_dout_w)
  );

  // v5.6 Snoop accept = L1D exact tag clear done (0-wait when L1D_CACHE_EN=0);
  // the SAME cycle pulses Tile-L0 `inv_snoop_i` + fill-buffer squash in u_lsu_1p5.
  assign snoop_inv_ready_o = l1d_snp_ready_w;
  assign snp_acc_c         = snoop_inv_valid_i && l1d_snp_ready_w;

`ifdef GOWIN_FPGA_FIT
  logic [31:0] snp_pmu_q;
  assign snoop_pmu_invs_o = {32'd0, snp_pmu_q};
`else
  logic [63:0] snp_pmu_q;
  assign snoop_pmu_invs_o = snp_pmu_q;
`endif
  always_ff @(posedge clk_i) begin : ff_snoop_pmu
    if (rst_i)          snp_pmu_q <= '0;
    else if (snp_acc_c) snp_pmu_q <= snp_pmu_q + 1'b1;
  end

  // v5.5 Micro-MMU (Unmodified Canonical mosaic_tlb + mosaic_ptw + mosaic_pmp + Micro-ITLB/DTLB)
  mcu_mmu_wrap #(
      .MMU_EN   (MMU_EN),
      .PMP_EN   (PMP_EN),
      .TLB_SETS (TLB_SETS),
      .TLB_WAYS (2)
  ) u_mmu_wrap (
      .clk_i                (clk_i),
      .rst_i                (rst_i),
      .priv_i               (priv_w),
      .d_priv_i             (d_priv_w),
      .satp_mode_i          (satp_mode_w),
      .satp_ppn_i           (satp_ppn_w),
      .satp_asid_i          (satp_asid_w),
      .sum_i                (mstatus_sum_w),
      .mxr_i                (mstatus_mxr_w),
      .pbmte_i              (menvcfg_pbmte_w),
      .sfence_valid_i       (host_sfence_q),
      .sfence_va_i          (sfence_va_q),
      .sfence_has_va_i      (sfence_has_va_q),
      .sfence_asid_i        (sfence_asid_q),
      .sfence_has_asid_i    (sfence_has_asid_q),
      .satp_write_i         (host_satp_wr_q),
      .pmp_csr_addr_i       (dec_ctl_q.csr_addr),
      .pmp_csr_we_i         (pmp_csr_we_w),
      .pmp_csr_wdata_i      (csr_wdata_w),
      .pmp_csr_rdata_o      (pmp_csr_rdata_w),
      .pmp_any_locked_o     (pmp_any_locked_w),
      .stb_empty_i          (stb_empty_w && !stb_drain_active_w),
      .i_va_i               (immu_va_w),
      .i_bytes_i            (immu_bytes_w),
      .i_req_valid_i        (immu_req_valid_w),
      .i_cancel_i           (immu_cancel_w),
      .i_uitlb_hit_inc_i    (immu_uitlb_hit_inc_w),
      .i_hit_o              (immu_hit_w),
      .i_pa_o               (immu_pa_w),
      .i_pbmt_o             (immu_pbmt_w),
      .i_bare_o             (immu_bare_w),
      .i_pmp_ok_o           (immu_pmp_ok_w),
      .i_pmp_uni_o          (immu_pmp_uni_w),
`ifdef GOWIN_FPGA_FIT
      .i_pmp_gnt_o          (immu_pmp_gnt_w),
`endif
      .i_rsp_valid_o        (immu_rsp_valid_w),
      .i_rsp_pa_o           (immu_rsp_pa_w),
      .i_rsp_pbmt_o         (immu_rsp_pbmt_w),
      .i_rsp_fault_o        (immu_rsp_fault_w),
      .i_rsp_cause_o        (immu_rsp_cause_w),
      .i_rsp_tval_o         (immu_rsp_tval_w),
      .d_req_valid_i        (dmmu_req_valid_w),
      .d_va_i               (dmmu_va_w),
      .d_kind_i             (dmmu_kind_w),
      .d_is_amo_i           (dmmu_is_amo_w),
      .d_bytes_i            (dmmu_bytes_w),
      .d_cancel_i           (dmmu_cancel_w),
`ifdef GOWIN_FPGA_FIT
      .d_pmp_need_i         (dmmu_pmp_need_w),
`endif
      .d_udtlb_hit_inc_i    (dmmu_udtlb_hit_inc_w),
      .d_udtlb_fault_inc_i  (dmmu_udtlb_fault_inc_w),
      .d_bare_o             (dmmu_bare_w),
      .d_bypass_pa_o        (dmmu_byp_pa_w),
      .d_bypass_pmp_ok_o    (dmmu_byp_pmp_ok_w),
`ifdef GOWIN_FPGA_FIT
      .d_pmp_gnt_o          (dmmu_pmp_gnt_w),
`endif
      .d_udtlb_hit_o        (dmmu_udtlb_hit_w),
      .d_udtlb_pa_o         (dmmu_udtlb_pa_w),
      .d_udtlb_pbmt_o       (dmmu_udtlb_pbmt_w),
      .d_udtlb_pmp_ok_o     (dmmu_udtlb_pmp_ok_w),
      .d_rsp_valid_o        (dmmu_rsp_valid_w),
      .d_rsp_pa_o           (dmmu_rsp_pa_w),
      .d_rsp_pbmt_o         (dmmu_rsp_pbmt_w),
      .d_rsp_fault_o        (dmmu_rsp_fault_w),
      .d_rsp_cause_o        (dmmu_rsp_cause_w),
      .d_rsp_tval_o         (dmmu_rsp_tval_w),
      .ptw_rd_valid_o       (ptw_rd_valid_w),
      .ptw_rd_ready_i       (ptw_rd_ready_w),
      .ptw_rd_addr_o        (ptw_rd_addr_w),
      .ptw_rd_rsp_valid_i   (ptw_rd_rsp_valid_w),
      .ptw_rd_rsp_data_i    (ptw_rd_rsp_data_w),
      .ptw_rd_rsp_err_i     (ptw_rd_rsp_err_w),
      .pmp_bare_fault_inc_i (d_bare_pmp_fault_w || host_ibuf_pmp_fault_q ||
                             (np_id_handoff_c && id_v_w && id_acc_err_w && if_pmp_active_c && !if_mmu_active_c)),
      .mmu_pmu_hits_o       (mmu_pmu_hits_o),
      .mmu_pmu_misses_o     (mmu_pmu_misses_o),
      .mmu_pmu_walks_o      (mmu_pmu_walks_o),
      .mmu_pmu_faults_o     (mmu_pmu_faults_o),
      .obs_uitlb_valid_o    (obs_uitlb_valid_w),
      .obs_uitlb_vpn_o      (obs_uitlb_vpn_w),
      .obs_uitlb_ppn_o      (obs_uitlb_ppn_w),
      .obs_uitlb_pbmt_o     (obs_uitlb_pbmt_w),
      .obs_udtlb_valid_o    (obs_udtlb_valid_w),
      .obs_udtlb_hit_meta_o (obs_udtlb_hit_meta_w),
      .obs_tlb_busy_o       (obs_tlb_busy_w),
      .obs_tlb_gen_o        (obs_tlb_gen_w)
  );

  wire [3:0] pipe_wb_guest_cnt_c = (in_guest_pipe_c && wb_v_w)
                                 ? ({3'd0, wb_guest_commit_w} + {3'd0, wb_guest_commit2_w} +
                                    {3'd0, wb_guest_commit3_w} + {1'b0, wb_guest_extra_ret_w} +
                                    {3'd0, (wb_p1_v_w && wb_p1_guest_commit_w)} +
                                    (wb_p1_v_w ? {2'd0, wb_p1_guest_extra_ret_w} : 4'd0))
                                 : 4'd0;
  wire [3:0] pipe_wb_nat_cnt_c   = (in_npipe_c && wb_v_w)
                                 ? (4'd1 + {3'd0, wb_p1_v_w}) : 4'd0;
  wire [3:0] total_retire_cnt_c  = {3'd0, core_retire_q} + {1'b0, fe_retire_cnt_w} +
                                   pipe_wb_nat_cnt_c + pipe_wb_guest_cnt_c;
  wire [3:0] guest_retire_cnt_c  = {3'd0, core_guest_retire_q} + {1'b0, fe_retire_cnt_w} +
                                   pipe_wb_guest_cnt_c;

  mcu_csr_pmu_trap #(
      .RESET_PC            (RESET_PC),
      .MMU_EN              (MMU_EN),
      .PMP_EN              (PMP_EN),
      .CHIMERA_V32_NANO_EN (CHIMERA_V32_NANO_EN)
  ) u_csr_pmu_trap (
      .clk_i                 (clk_i),
      .rst_i                 (rst_i),
      .irq_msip_i            (irq_msip_i),
      .irq_mtip_i            (irq_mtip_i),
      .irq_meip_i            (irq_meip_i),
      .mtime_i               (mtime_i),
      .irq_pending_o         (irq_pending_w),
      .irq_take_o            (irq_take_w),
      .irq_cause_o           (irq_cause_w),
      .wdt_exp_o             (wdt_exp_w),
      .csr_addr_i            (dec_ctl_q.csr_addr),
      .csr_op_i              (dec_ctl_q.csr_op),
      .csr_imm_form_i        (dec_ctl_q.csr_imm_form),
      .csr_rs1_idx_i         (dec_ctl_q.rs1),
      .csr_rs1_val_i         (rs1_val_w),
      .csr_wr_en_i           (host_csr_wr_en_c),
      .csr_writes_i          (dec_ctl_q.csr_writes),
      .csr_rdata_o           (csr_rdata_w),
      .csr_wdata_o           (csr_wdata_w),
      .csr_legal_o           (csr_legal_w),
      .trap_req_i            (mux_trap_req_c),
      .mret_en_i             (host_mret_q),
      .sret_en_i             (host_sret_q),
      .pmp_csr_rdata_i       (pmp_csr_rdata_w),
      .pmp_csr_we_o          (pmp_csr_we_w),
      .l1d_pmu_hits_i        (l1d_pmu_hits_o),
      .l1d_pmu_misses_i      (l1d_pmu_misses_o),
      .mmu_pmu_hits_i        (mmu_pmu_hits_o),
      .mmu_pmu_misses_i      (mmu_pmu_misses_o),
      .mmu_pmu_walks_i       (mmu_pmu_walks_o),
      .mmu_pmu_faults_i      (mmu_pmu_faults_o),
      .retire_cnt_i          (total_retire_cnt_c),
      .guest_retire_cnt_i    (guest_retire_cnt_c),
      .vpu_ops_inc_i         (host_vpu_inc_q || g_vpu_ops_inc_w || vmem_vpu_cnt_inc_w),
      .vpu_flags_we_i        (host_vpu_flags_q || g_vpu_flags_we_w),
      .vpu_fflags_i          (g_vpu_flags_we_w ? g_vpu_fflags_w : host_vpu_fflags_q),
      .vpu_vxsat_i           (g_vpu_flags_we_w ? g_vpu_vxsat_w  : host_vpu_vxsat_q),
      .vset_we_i             (host_vset_we_q),
      .vset_vtype_i          (host_vset_vtype_q),
      .vset_vl_i             (host_vset_vl_q),
      .vstart_clr_i          (host_vstart_clr_q),
      .fp_flags_we_i         (fp_flags_we_c),
      .fp_fflags_i           (fp_fflags_c),
      .fp_dirty_i            (fp_dirty_c),
      .vs_dirty_i            (vmem_vpu_cnt_inc_w),
      .fp_ops_inc_i          (fp_ops_inc_c),
      .fp_dual2_inc_i        (ex_fp_dual2_w),
      .fp_dual_mix_inc_i     (ex_fp_dual_mix_w),
      .vpu_fp_clken_i        (vpu_fp_clken_w),
      .sram_sleep_en_i       (sram_sleep_en_w),
      .l0_dtcm_en_i          (l0_dtcm_en_i),
      .stb_bus_err_i         (stb_bus_err_w),
      .stb_bus_err_adr_i     (stb_bus_err_adr_w),
      .stb_bus_err_clr_o     (stb_bus_err_clr_w),
      .g_linmem_grow_we_i    (g_linmem_grow_we_w),
      .g_linmem_grow_lim_i   (g_linmem_grow_lim_w),
      .nano_native_bypass_i  (chim_native_bypass_o),
      .nano_warm_clk_en_i    (chim_warm_clk_en_o),
      .nano_pack_state_i     (chim_pack_state_o),
      .nano_active_valid_i   (nano_active_valid_w),
      .nano_active_hash_i    (nano_active_hash_w),
      .nano_decode_epoch_i   (nano_decode_epoch_w),
      .nano_crc32c_live_i    (nano_crc32c_live_w),
      .nano_cfg_wr_cnt_i     (nano_cfg_wr_cnt_w),
      .nano_cstack_depth_i   (nano_cstack_depth_w),
      .nano_xcmd_ok_i        (nano_xcmd_ok_w),
      .nano_xcmd_reject_i    (nano_xcmd_reject_w),
      .nano_xcmd_fault_i     (nano_xcmd_fault_w),
      .nano_pmu_uoc_hits_i   (nano_pmu_uoc_hits_w),
      .nano_pmu_uoc_misses_i (nano_pmu_uoc_misses_w),
      .nano_pmu_cstack_ops_i (nano_pmu_cstack_ops_w),
      .nano_pmu_oob_traps_i  (nano_pmu_oob_traps_w),
      .bsram_uoc_hits_i      (bsram_uoc_hits_w),
      .gcstk_ops_i           (gcstk_ops_w),
      .bpu_pmu_preds_i       (bpu_pmu_preds_w),
      .bpu_pmu_mispreds_i    (bpu_pmu_mispreds_w),
      .g_local_rdata_i       (rs2_val_w),
      .g_osp_i               (g_osp_w),
      .g_gcsp_i              (g_gcsp_w),
      .g_itbl_len_i          (g_itbl_len_w),
      .g_greg_flags_i        (g_greg_flags_w),
      .g_vsp_i               (g_vsp_w),
      .g_cf_valid_i          (g_cf_valid_w),
      .priv_o                (priv_w),
      .d_priv_o              (d_priv_w),
      .mtvec_o               (mtvec_w),
      .mepc_o                (mepc_w),
      .stvec_o               (stvec_w),
      .sepc_o                (sepc_w),
      .medeleg_o             (medeleg_w),
      .mideleg_o             (mideleg_w),
      .satp_mode_o           (satp_mode_w),
      .satp_ppn_o            (satp_ppn_w),
      .satp_asid_o           (satp_asid_w),
      .mstatus_sum_o         (mstatus_sum_w),
      .mstatus_mxr_o         (mstatus_mxr_w),
      .mstatus_tvm_o         (mstatus_tvm_w),
      .mstatus_tw_o          (mstatus_tw_w),
      .mstatus_tsr_o         (mstatus_tsr_w),
      .menvcfg_pbmte_o       (menvcfg_pbmte_w),
      .satp_write_o          (satp_write_w),
      .mstatus_fs_on_o       (mstatus_fs_on_w),
      .mstatus_vs_on_o       (mstatus_vs_on_w),
      .frm_o                 (frm_w),
      .vl_o                  (vl_w),
      .vtype_o               (vtype_w),
      .vstart_o              (vstart_w),
      .mcycle_o              (mcycle_o),
      .minstret_o            (minstret_o),
      .chim_mode_key_o       (chim_mode_key_w),
      .chim_saved_mode_o     (chim_saved_mode_w),
      .chim_bailout_active_o (chim_bailout_active_w),
      .chim_cond_pop_op_o    (chim_cond_pop_op_w),
      .chim_cfg_lock_o       (chim_cfg_lock_w),
      .chim_op_byte_sel_o    (chim_op_byte_sel_w),
      .chim_cfg_op_o         (chim_cfg_op_w),
      .chim_cfg_idx_o        (chim_cfg_idx_w),
      .chim_linmem_base_o    (chim_linmem_base_w),
      .chim_linmem_lim_o     (chim_linmem_lim_w),
      .chim_linmem_max_o     (chim_linmem_max_w),
      .chim_local_idx_o      (chim_local_idx_w),
      .chim_vloc_mask_o      (chim_vloc_mask_w),
      .chim_ret_sentinel_o   (chim_ret_sentinel_w),
      .chim_code_base_o      (chim_code_base_w),
      .chim_code_lim_o       (chim_code_lim_w),
      .chim_cf_base_o        (chim_cf_base_w),
      .chim_cf_lim_o         (chim_cf_lim_w),
      .chim_code_bounds_wr_o (chim_code_bounds_wr_w),
      .chim_xcmd_v_o         (chim_xcmd_v_w),
      .chim_xcmd_op_o        (chim_xcmd_op_w),
      .chim_xcmd_arg_o       (chim_xcmd_arg_w),
      .chim_cfg_v_o          (chim_cfg_v_w),
      .chim_cfg_data_o       (chim_cfg_data_w),
      .chim_cstack_flush_o   (chim_cstack_flush_w),
      .chim_guest_flush_o    (chim_guest_flush_w),
      .chim_oob_traps_o      (chim_oob_traps_o),
      .chim_cstack_ops_o     (chim_cstack_ops_o),
      .v32_ustate_i          (v32_ustate_w),
      .v32_pack_ready_i      (v32_pack_ready_w),
      .v32_patch_locked_i    (v32_patch_locked_w),
      .v32_crc_ok_i          (v32_crc_ok_w),
      .v32_patch_epoch_i     (v32_patch_epoch_w),
      .v32_hook_active_i     (v32_hook_pipe_busy_w),
      .v32_bail_fire_i       (CHIMERA_V32_NANO_EN && (st_q == CORE_GUEST_FE) && v32_bail_fire_w),
      .v32_resume_fire_i     (host_v32_resume_q),
      .v32_resume_pack_id_i  (host_v32_resume_pid_q),
      .v32_obj_cfg_i         (v32_obj_cfg_w),
      .v32_tag_cfg0_i        (v32_tag_cfg0_w),
      .v32_tag_cfg1_i        (v32_tag_cfg1_w),
      .v32_tag_cfg2_i        (v32_tag_cfg2_w),
      .v32_tag_cfg3_i        (v32_tag_cfg3_w),
      .v32_mode_csr_o        (v32_mode_csr_w),
      .v32_ustate_we_o       (v32_ustate_we_w),
      .v32_ustate_wdata_o    (v32_ustate_wdata_w),
      .v32_sp_bound_o        (v32_sp_bound_w),
      .v32_sp_hi_bound_o     (v32_sp_hi_bound_w),
      .v32_vm_ctx_o          (v32_vm_ctx_w),
      .v32_helper_base_o     (v32_helper_base_w),
      .v32_helper_base_we_o  (v32_helper_base_we_w),
      .v32_ic_fill_we_o      (v32_ic_fill_we_w),
      .v32_ic_fill_data_o    (v32_ic_fill_data_w),
      .v32_ic_inv_o          (v32_ic_inv_w),
      .v32_safepoint_o       (v32_safepoint_w),
      .v32_safepoint_we_o    (v32_safepoint_we_w),
      .v32_cfg_op_o          (v32_cfg_op_w),
      .v32_cfg_idx_o         (v32_cfg_idx_w),
      .v32_trap_ret_o        (v32_trap_ret_w)
  );

  // Hardened CHIMERA.RESUME rs1, rs2 (OP_CUSTOM0, f3=0, f7=7'b000_0010, rd=0)
  wire exec_chim_resume_c     = CHIMERA_V32_NANO_EN && !cur_from_guest_q && !cur_is_rvc_q &&
                                (cur_ir_q[6:0] == OP_CUSTOM0) && (cur_ir_q[14:12] == 3'b000) &&
                                (cur_ir_q[31:25] == 7'b000_0010) && (cur_ir_q[11:7] == 5'd0);
  wire exec_chim_resume_req_c = (st_q == CORE_EXEC) && exec_chim_resume_c;

  mcu_chimera_fe #(
      .NANO_UOC_ENTRIES  (NANO_UOC_ENTRIES),
      .BSRAM_UOC_EN      (BSRAM_UOC_EN),
      .BSRAM_UOC_ENTRIES (BSRAM_UOC_ENTRIES),
      .UOC_KB            (UOC_KB),
      .ICG_EN            (ICG_EN),
      .OPT1_AGU_EN       (OPT1_AGU_EN),
      .OPT2_FILLOPT_EN   (OPT2_FILLOPT_EN),
      .OPT3_RESCHED_EN   (OPT3_RESCHED_EN),
      .OPT4_FRAME_EN     (OPT4_FRAME_EN),
      .OPT5_TRACE_UOC_EN (OPT5_TRACE_UOC_EN)
  ) u_chimera_fe (
      .clk_i                 (clk_i),
      .rst_i                 (rst_i),
      .dft_scan_en_i         (dft_scan_en_i),
      .guest_active_i        (fe_guest_active_c),
      .guest_enter_i         (guest_enter_q),
      .enter_pc_i            (guest_enter_pc_q),
      .fence_i_flush_i       (fe_pipe_flush_c),
      .irq_take_i            (irq_take_w),
      .irq_cause_i           (irq_cause_w),
      .wdt_exp_i             (wdt_exp_w),
      .chim_mode_key_i       (chim_mode_key_w),
      .chim_cond_pop_op_i    (chim_cond_pop_op_w),
      .chim_cfg_lock_i       (chim_cfg_lock_w),
      .chim_op_byte_sel_i    (chim_op_byte_sel_w),
      .chim_cfg_op_i         (chim_cfg_op_w),
      .chim_cfg_idx_i        (chim_cfg_idx_w),
      .chim_linmem_base_i    (chim_linmem_base_w),
      .chim_linmem_lim_i     (chim_linmem_lim_w),
      .chim_linmem_max_i     (chim_linmem_max_w),
      .chim_vloc_mask_i      (chim_vloc_mask_w),
      .chim_ret_sentinel_i   (chim_ret_sentinel_w),
      .chim_code_base_i      (chim_code_base_w),
      .chim_code_lim_i       (chim_code_lim_w),
      .chim_cf_base_i        (chim_cf_base_w),
      .chim_cf_lim_i         (chim_cf_lim_w),
      .chim_code_bounds_wr_i (chim_code_bounds_wr_w),
      .chim_xcmd_v_i         (chim_xcmd_v_w),
      .chim_xcmd_op_i        (chim_xcmd_op_w),
      .chim_xcmd_arg_i       (chim_xcmd_arg_w),
      .chim_cfg_v_i          (chim_cfg_v_w),
      .chim_cfg_data_i       (chim_cfg_data_w),
      .chim_cstack_flush_i   (chim_cstack_flush_w),
      .chim_guest_flush_i    (chim_guest_flush_w),
      // v5.6 UOC Context-Retention Filter: PA==VA guest fetch only (satp.MODE == Bare, no DTCM);
      // every CPU store (posted STB enqueue + non-posted AW) and accepted DMA snoop is tapped.
      .uoc_keep_allow_i      (!(MMU_EN && (satp_mode_w != 4'd0)) && !l0_dtcm_en_i),
      .uoc_wr_tap0_v_i       (lsu_st_tap0_v_w),
      .uoc_wr_tap0_pa_i      (lsu_st_tap0_pa_w),
      .uoc_wr_tap1_v_i       (lsu_st_tap1_v_w),
      .uoc_wr_tap1_pa_i      (lsu_st_tap1_pa_w),
      .uoc_wr_tap2_v_i       (snp_acc_c),
      .uoc_wr_tap2_pa_i      (snoop_inv_pa_i[63:5]),
      .host_csr_wr_en_i      (host_csr_wr_en_c),
      .host_csr_addr_i       (dec_ctl_q.csr_addr),
      .host_csr_wdata_i      (csr_wdata_w),
      .v32_priv_cur_i        (priv_w),
      .v32_asid_i            (satp_asid_w[7:0]),
      .v32_mode_csr_i        (v32_mode_csr_w),
      .v32_ustate_we_i       (v32_ustate_we_w),
      .v32_ustate_wdata_i    (v32_ustate_wdata_w),
      .v32_sp_bound_i        (v32_sp_bound_w),
      .v32_sp_hi_bound_i     (v32_sp_hi_bound_w),
      .v32_vm_ctx_i          (v32_vm_ctx_w),
      .v32_helper_base_i     (v32_helper_base_w),
      .v32_helper_base_we_i  (v32_helper_base_we_w),
      .v32_ic_fill_we_i      (v32_ic_fill_we_w),
      .v32_ic_fill_data_i    (v32_ic_fill_data_w),
      .v32_ic_inv_i          (v32_ic_inv_w),
      .v32_safepoint_csr_i   (v32_safepoint_w),
      .v32_safepoint_we_i    (v32_safepoint_we_w),
      .v32_cfg_op_i          (v32_cfg_op_w),
      .v32_cfg_idx_i         (v32_cfg_idx_w),
      .v32_trap_ret_i        (v32_trap_ret_w),
      .v32_uoc_hard_inv_i    (v32_uoc_hard_inv_c),
      .v32_if_xl_active_i    (if_xl_active_c),
      .v32_immu_hit_i        (1'b1),
      .v32_immu_pa_i         (ibuf_pa0_w),
      .v32_immu_x_ok_i       (v32_if_x_ok_c),
      .v32_rf_sp_val_i       (v32_rf_sp_val_w),
      .v32_dyn_r1_val_i      (v32_dyn_r1_val_w),
      .v32_dyn_r2_val_i      (v32_dyn_r2_val_w),
      .v32_native_resume_req_i(exec_chim_resume_req_c),
      .v32_native_resume_pc_i(rs1_val_w),
      .v32_native_resume_sp_i(rs2_val_w),
      .v32_resume_enter_i    (host_v32_resume_q),
      .v32_s0_valid_i        (v32_s0_valid_c),
      .v32_s0_insn_i         (ibuf_win64_w[31:0]),
      .v32_s0_pc_i           (pc_q),
      .v32_hook_uop_ready_i  (v32_hook_ready_c),
      .v32_hook_irq_take_i   (v32_hook_irq_take_q),
      .v32_hook_uop_done_i   (v32_hook_uop_done_q),
      .v32_hook_uop_mlast_done_i(v32_hook_uop_mlast_done_q),
      .v32_hook_fault_i      (v32_hook_fault_q),
      .v32_ustate_o          (v32_ustate_w),
      .v32_pack_ready_o      (v32_pack_ready_w),
      .v32_patch_locked_o    (v32_patch_locked_w),
      .v32_crc_ok_o          (v32_crc_ok_w),
      .v32_active_pack_id_o  (v32_active_pack_id_w),
      .v32_patch_epoch_o     (v32_patch_epoch_w),
      .v32_s0_hook_hit_o     (v32_s0_hook_hit_w),
      .v32_s0_milli_trap_o   (v32_s0_milli_trap_w),
      .v32_s0_milli_pc_o     (v32_s0_milli_pc_w),
      .v32_hook_seq_active_o (v32_hook_seq_active_w),
      .v32_hook_pipe_busy_o  (v32_hook_pipe_busy_w),
      .v32_hook_uop_valid_o  (v32_hook_uop_valid_w),
      .v32_hook_uop_insn32_o (v32_hook_uop_insn32_w),
      .v32_hook_uop_mlast_o  (v32_hook_uop_mlast_w),
      .v32_hook_uop_r1_bank_o(v32_hook_uop_r1_bank_w),
      .v32_hook_uop_r2_bank_o(v32_hook_uop_r2_bank_w),
      .v32_hook_uop_rd_bank_o(v32_hook_uop_rd_bank_w),
      .v32_fp64_blocked_o    (v32_fp64_blocked_w),
      .v32_ext_reg_blocked_o (v32_ext_reg_blocked_w),
      .v32_eff_sp_reg_o      (v32_eff_sp_reg_w),
      .v32_dyn_r1_bank_o     (v32_dyn_r1_bank_w),
      .v32_dyn_r1_idx_o      (v32_dyn_r1_idx_w),
      .v32_dyn_r2_bank_o     (v32_dyn_r2_bank_w),
      .v32_dyn_r2_idx_o      (v32_dyn_r2_idx_w),
      .v32_rf_wr_en_o        (v32_rf_wr_en_w),
      .v32_rf_wr_bank_o      (v32_rf_wr_bank_w),
      .v32_rf_wr_addr_o      (v32_rf_wr_addr_w),
      .v32_rf_wr_data_o      (v32_rf_wr_data_w),
      .v32_bail_fire_o       (v32_bail_fire_w),
      .v32_bail_target_pc_o  (v32_bail_target_pc_w),
      .v32_resume_fire_o     (v32_resume_fire_w),
      .v32_resume_pack_id_o  (v32_resume_pack_id_w),
      .v32_resume_next_pc_o  (v32_resume_next_pc_w),
      .v32_resume_new_sp_o   (v32_resume_new_sp_w),
      .v32_resume_trap_valid_o(v32_resume_trap_valid_w),
      .v32_resume_trap_cause_o(v32_resume_trap_cause_w),
      .v32_obj_cfg_o         (v32_obj_cfg_w),
      .v32_tag_cfg0_o        (v32_tag_cfg0_w),
      .v32_tag_cfg1_o        (v32_tag_cfg1_w),
      .v32_tag_cfg2_o        (v32_tag_cfg2_w),
      .v32_tag_cfg3_o        (v32_tag_cfg3_w),
      .ibuf_hit_i            (ibuf_hit_w),
      .ibuf_win64_i          (ibuf_win64_w),
      .ibuf_refill_busy_i    (ibuf_refill_busy_w),
      .ibuf_inval_i          (ibuf_inval_q),
      .ibuf_refill_done_i    (ibuf_refill_done_w),
      .ibuf_refill_err_i     (ibuf_refill_err_w),
      .ibuf_refill_cause_i   (ibuf_refill_cause_w),
      .ibuf_refill_tval_i    (ibuf_refill_tval_w),
      .ibuf_hi_err_i         (ibuf_hi_err_w),
      .ibuf_hi_err_lim_i     (ibuf_hi_err_lim_w),
      .ibuf_hi_err_cause_i   (ibuf_hi_err_cause_w),
      .ibuf_hi_err_tval_i    (ibuf_hi_err_tval_w),
      .g_lookup_pc_o         (g_lookup_pc_w),
      .g_ibuf_refill_start_o (g_ibuf_refill_start_w),
      .g_ibuf_hi_oob_o       (g_ibuf_hi_oob_w),
      .fe_uop_valid_o        (fe_uop_valid_w),
      .fe_uop_insn32_o       (fe_uop_insn32_w),
      .fe_uop_sb_o           (fe_uop_sb_w),
      .backend_done_i        (be_done_q),
      .backend_res_i         (be_res_q),
      .backend_err_i         (be_err_q),
      .in_guest_pipe_o       (in_guest_pipe_w),
      .fe_pipe_valid_o       (fe_pipe_valid_w),
      .fe_pipe_pc_o          (fe_pipe_pc_w),
      .fe_pipe_insn32_o      (fe_pipe_insn32_w),
      .fe_pipe_sb_o           (fe_pipe_sb_w),
      .fe_pipe_p1_valid_o     (fe_pipe_p1_valid_w),
      .fe_pipe_p1_insn32_o    (fe_pipe_p1_insn32_w),
      .fe_pipe_p1_sb_o        (fe_pipe_p1_sb_w),
      .fe_pipe_ready_i        (fe_pipe_ready_w),
      .pipe_stall_ex_i        (np_stall_ex_c),
      .pipe_stall_mem_i       (np_stall_mem_w),
      .pipe_ex_defer_i        (ex_i08_defer_w),
      .g_ex_squash_i          (g_ex_squash_w),
      .np_pipe_empty_i        (np_pipe_empty_c),
      .id_wr_nzcv_i           (id_wr_nzcv_w),
      .ex_wr_nzcv_i           (ex_wr_nzcv_w),
      .ex_nzcv_mask_i         (ex_nzcv_mask_w),
      .ex_nzcv_val_i          (ex_nzcv_val_w),
      .fe_live_nzcv_o         (fe_live_nzcv_w),
      .mem_mul_nz_i           (mem_mul_nz_w),
      .pipe_cap_v_i           (pipe_cap_v_w),
      .pipe_cap_kind_i        (pipe_cap_kind_w),
      .pipe_cap_data_i        (pipe_cap_data_w),
      .ex_snoop_v_i           (ex_snoop_v_c),
      .ex_snoop_slot_i        (ex_snoop_slot_c),
      .ex_snoop_dat_i         (ex_snoop_dat_c),
      .mem_snoop_v_i          (mem_snoop_v_c),
      .mem_snoop_slot_i       (mem_snoop_slot_c),
      .mem_snoop_dat_i        (mem_snoop_dat_c),
      .mem_p1_snoop_v_i       (mem_p1_snoop_v_c),
      .mem_p1_snoop_slot_i    (mem_p1_snoop_slot_c),
      .mem_p1_snoop_dat_i     (mem_p1_snoop_dat_c),
      .wb_snoop_v_i           (wb_snoop_v_c),
      .wb_snoop_slot_i        (wb_snoop_slot_c),
      .wb_snoop_dat_i         (wb_snoop_dat_c),
      .wb_p1_snoop_v_i        (wb_p1_snoop_v_c),
      .wb_p1_snoop_slot_i     (wb_p1_snoop_slot_c),
      .wb_p1_snoop_dat_i      (wb_p1_snoop_dat_c),
      .rf_wb_snoop_v_i        (rf_wb_snoop_v_c),
      .rf_wb_snoop_slot_i     (rf_wb_snoop_slot_c),
      .rf_wb_snoop_dat_i      (rf_wb_snoop_dat_c),
      .rf_wb_p1_snoop_v_i     (rf_wb_p1_snoop_v_c),
      .rf_wb_p1_snoop_slot_i  (rf_wb_p1_snoop_slot_c),
      .rf_wb_p1_snoop_dat_i   (rf_wb_p1_snoop_dat_c),
      .pipe_tos_busy_mask_i   (tos_busy_mask_c),
      .fe_pipe_abort_i        (guest_pipe_trap_c),
      .fe_bpu_pred_en_o       (fe_bpu_pred_en_w),
      .fe_bpu_pred_pc_o       (fe_bpu_pred_pc_w),
      .bpu_pred_i             (bpu_pred_w),
      .fe_bpu_spec_cond_o     (fe_bpu_spec_cond_w),
      .fe_bpu_spec_tkn_o      (fe_bpu_spec_tkn_w),
      .fe_ras_push_o          (fe_ras_push_w),
      .fe_ras_link_o          (fe_ras_link_w),
      .fe_ras_pop_o           (fe_ras_pop_w),
      .fe_ras_restore_o       (fe_ras_restore_w),
      .fe_ras_restore_sp_o    (fe_ras_restore_sp_w),
      .fe_ras_restore_cnt_o   (fe_ras_restore_cnt_w),
      .bpu_g_ras_valid_i      (bpu_g_ras_valid_w),
      .bpu_g_ras_top_i        (bpu_g_ras_top_w),
      .bpu_g_ras_sp_i         (bpu_g_ras_sp_w),
      .bpu_g_ras_cnt_i        (bpu_g_ras_cnt_w),
      .fe_spec_br_tgt_o       (fe_spec_br_tgt_w),
      .fe_spec_force_mispred_o(fe_spec_force_mispred_w),
      .g_ex_br_ok_i           (g_ex_br_ok_w),
      .g_ex_redir_i           (g_ex_redir_w),
      .g_ex_redir_taken_i     (g_ex_redir_taken_w),
      .g_ex_redir_tgt_i       (g_ex_redir_tgt_w),
      .be_i08_chk_v_i        (mux_i08_chk_v_c),
      .be_i08_eff_i          (mux_i08_eff_c),
      .be_i08_stat_i         (mux_i08_stat_c),
      .be_i08_stat_neg_i     (mux_i08_stat_neg_c),
      .be_i08_sz_i           (mux_i08_sz_c),
      .be_i08_oob_o          (be_i08_oob_w),
      .be_i08_host_adr_o     (be_i08_host_adr_w),
      .vmem_chk2_v_i         (vmem_chk2_v_w),
      .vmem_chk2_eff_i       (vmem_chk2_eff_w),
      .vmem_chk2_off_i       (vmem_chk2_off_w),
      .vmem_chk2_oob_o       (vmem_chk2_oob_w),
      .fe_vmem_req_o         (fe_vmem_req_w),
      .fe_vpu_req_o          (fe_vpu_req_w),
      .vpu_req_r_i           (vpu_req_r_w),
      .vpu_rsp_v_i           (vpu_rsp_v_w),
      .vpu_rsp_ill_i         (vpu_rsp_ill_w),
      .vpu_rsp_fp64_i        (vpu_rsp_fp64_w),
      .vpu_rsp_sca_i         (vpu_rsp_sca_w),
      .vpu_rsp_fflags_i      (vpu_rsp_fflags_w),
      .vpu_rsp_vxsat_i       (vpu_rsp_vxsat_w),
      .g_vrf_re_o            (g_vrf_re_w),
      .g_vrf_raddr_o         (g_vrf_raddr_w),
      .g_vrf_we_o            (g_vrf_we_w),
      .g_vrf_waddr_o         (g_vrf_waddr_w),
      .g_vrf_wdata_o         (g_vrf_wdata_w),
      .g_vrf_clr_lo16_o      (g_vrf_clr_lo16_w),
      .g_vrf_clr_mask_o      (g_vrf_clr_mask_w),
      .vrf_init_lo16_i       (vrf_init_lo16_w),
      .vrf_rdata_i           (ext_vrf_rdata_w),
      .fe_sca0_req_o         (fe_sca0_req_w),
      .sca0_rsp_i            (sca0_rsp_w),
      .sca_lanes_ready_i     (sca_lanes_ready_w),
      .fe_scad_req_o         (fe_scad_req_w),
      .scad_ready_i          (scad_ready_w),
      .scad_rsp_i            (scad_rsp_w),
      .g_wb_req_o            (g_wb_req_w),
      .g_wb_we_o             (g_wb_we_w),
      .g_wb_adr_o            (g_wb_adr_w),
      .g_wb_dat_o            (g_wb_dat_w),
      .g_wb_sel_o            (g_wb_sel_w),
      .g_wb_gnt_i            (g_wb_gnt_w),
      .g_wb_ack_i            (g_wb_ack_w),
      .g_wb_err_i            (g_wb_err_w),
      .g_wb_err_cause_i      (g_wb_err_cause_w),
      .g_wb_dat_i            (g_wb_rdat_w),
      .g_arch_pc_o           (g_arch_pc_w),
      .g_retire_cnt_o        (fe_retire_cnt_w),
      .g_vpu_ops_inc_o       (g_vpu_ops_inc_w),
      .g_vpu_flags_we_o      (g_vpu_flags_we_w),
      .g_vpu_fflags_o        (g_vpu_fflags_w),
      .g_vpu_vxsat_o         (g_vpu_vxsat_w),
      .g_linmem_grow_we_o    (g_linmem_grow_we_w),
      .g_linmem_grow_lim_o   (g_linmem_grow_lim_w),
      .g_trap_req_o          (fe_trap_req_w),
      .nano_native_bypass_o  (chim_native_bypass_o),
      .nano_warm_clk_en_o    (chim_warm_clk_en_o),
      .sram_sleep_en_o       (sram_sleep_en_w),
      .nano_pack_state_o     (chim_pack_state_o),
      .nano_active_valid_o   (nano_active_valid_w),
      .nano_active_hash_o    (nano_active_hash_w),
      .nano_decode_epoch_o   (nano_decode_epoch_w),
      .nano_crc32c_live_o    (nano_crc32c_live_w),
      .nano_cfg_wr_cnt_o     (nano_cfg_wr_cnt_w),
      .nano_cstack_depth_o   (nano_cstack_depth_w),
      .nano_xcmd_ok_o        (nano_xcmd_ok_w),
      .nano_xcmd_reject_o    (nano_xcmd_reject_w),
      .nano_xcmd_fault_o     (nano_xcmd_fault_w),
      .nano_pmu_uoc_hits_o   (nano_pmu_uoc_hits_w),
      .nano_pmu_uoc_misses_o (nano_pmu_uoc_misses_w),
      .nano_pmu_cstack_ops_o (nano_pmu_cstack_ops_w),
      .nano_pmu_oob_traps_o  (nano_pmu_oob_traps_w),
      .bsram_uoc_hits_o      (bsram_uoc_hits_w),
      .gcstk_ops_o           (gcstk_ops_w),
      .g_osp_o               (g_osp_w),
      .g_gcsp_o              (g_gcsp_w),
      .g_itbl_len_o          (g_itbl_len_w),
      .g_greg_flags_o        (g_greg_flags_w),
      .g_vsp_o               (g_vsp_w),
      .g_cf_valid_o          (g_cf_valid_w)
  );

  // Pure-FF guest scalar FP wakeup for u_icg_vpu_fp/E (decoupled from NPIPE/MMU/LSU!)
  wire guest_fp_req_c = in_guest_fe_c && (fe_sca0_req_w.valid || fe_scad_req_w.valid);

  mcu_vpu_128 #(.ICG_EN(ICG_EN)) u_vpu_128 (
      .clk_i               (clk_i),
      .rst_i               (rst_i),
      .dft_scan_en_i       (dft_scan_en_i),
      .chim_guest_flush_i  (chim_guest_flush_w),
      .vrf_clr_lo16_i      (g_vrf_clr_lo16_w),
      .vrf_clr_mask_i      (g_vrf_clr_mask_w),
      .mstatus_fs_on_i     (mstatus_fs_on_w),
      .mstatus_vs_on_i     (mstatus_vs_on_w),
      .guest_fp_req_i      (guest_fp_req_c),
      .vpu_fp_clken_o      (vpu_fp_clken_w),
      .sca_s1_squash_i     (sca_s1_squash_c),
      .sca_ds_flush_i      (1'b0),
      .sca0_req_i          (mux_sca0_req_c),
      .sca0_rsp_o          (sca0_rsp_w),
      .sca1_req_i          (mux_sca1_req_c),
      .sca1_rsp_o          (sca1_rsp_w),
      .scad_req_i          (mux_scad_req_c),
      .scad_ready_o        (scad_ready_w),
      .scad_rsp_o          (scad_rsp_w),
      .scad_rsp_ready_i    (scad_rsp_ready_c),
      .sca_lanes_ready_o   (sca_lanes_ready_w),
      .fp_pipe_busy_o      (fp_pipe_busy_w),
      .req_valid_i         (mux_vpu_req_c.valid),
      .req_ready_o         (vpu_req_r_w),
      .req_aux_class_i     (mux_vpu_req_c.aux_class),
      .req_aux_sub_i       (mux_vpu_req_c.aux_sub),
      .req_is_fp_i         (mux_vpu_req_c.is_fp),
      .req_is_packed128_i  (mux_vpu_req_c.is_packed128),
      .req_fp_fmt_i        (mux_vpu_req_c.fp_fmt),
      .req_op_i            (mux_vpu_req_c.op),
      .req_form_i          (mux_vpu_req_c.form),
      .req_vsew_i          (mux_vpu_req_c.vsew),
      .req_vta_i           (vtype_w[6]),
      .req_vma_i           (vtype_w[7]),
      .req_vxrm_i          (2'd0),
      .req_frm_i           (frm_w),
      .req_vstart_i        (mux_vpu_req_c.vstart),
      .req_vl_i            (mux_vpu_req_c.vl),
      .req_mask_en_i       (mux_vpu_req_c.mask_en),
      .req_vd_i            (mux_vpu_req_c.vd),
      .req_vs1_i           (mux_vpu_req_c.vs1),
      .req_vs2_i           (mux_vpu_req_c.vs2),
      .req_vsrc3_i         (mux_vpu_req_c.vsrc3),
      .req_need_vs1_i      (mux_vpu_req_c.need_vs1),
      .req_need_src3_i     (mux_vpu_req_c.need_src3),
      .req_scalar_i        (mux_vpu_req_c.scalar),
      .rsp_valid_o         (vpu_rsp_v_w),
      .rsp_illegal_o       (vpu_rsp_ill_w),
      .rsp_fp64_trap_o     (vpu_rsp_fp64_w),
      .rsp_has_scalar_o    (vpu_rsp_has_sca_w),
      .rsp_scalar_o        (vpu_rsp_sca_w),
      .rsp_fflags_o        (vpu_rsp_fflags_w),
      .rsp_vxsat_o         (vpu_rsp_vxsat_w),
      .ext_vrf_we_i        (ext_vrf_we_c),
      .ext_vrf_waddr_i     (ext_vrf_wa_c),
      .ext_vrf_wdata_i     (ext_vrf_wd_c),
      .ext_vrf_re_i        (ext_vrf_re_c),
      .ext_vrf_raddr_i     (ext_vrf_ra_c),
      .ext_vrf_rdata_o     (ext_vrf_rdata_w),
      .v0_mask_o           (vpu_v0_mask_w),
      .vrf_init_lo16_o     (vrf_init_lo16_w),
      .mbist_en_i          (mb_en_vpu_c),
      .mbist_we_i          (mbist_we_i),
      .mbist_addr_i        (mbist_addr_i[4:0]),
      .mbist_din_i         (mbist_din_i),
      .mbist_dout_o        (vpu_mbist_dout_w)
  );

  // =========================================================================
  // 5. Thin Top-Level Unified Execution Coordinator
  // =========================================================================
  assign chim_guest_active_o = guest_mode_c;
  assign arch_pc_o           = guest_mode_c ? g_arch_pc_w
                             : in_npipe_c   ? (mem_v_w ? mem_pc_w : (ex_v_w ? ex_pc_w : (id_v_w ? id_pc_w : nif_pc_w)))
                                            : pc_q;

`ifdef GOWIN_FPGA_FIT
  // Shared CORE_EXEC decode & single 64-bit address/I08 adder + reset-free payload FFs
  // (pulls ~1,200 payload bits out of 9-state ff_core_coord & deletes 2x 64-bit adders!)
  wire        exec_wfi_c    = !cur_from_guest_q && !cur_is_rvc_q && (cur_ir_q == INSN_WFI);
  wire        exec_sret_c   = MMU_EN && !cur_from_guest_q && !cur_is_rvc_q && (cur_ir_q == INSN_SRET);
  wire        exec_sfence_c = MMU_EN && !cur_from_guest_q && !cur_is_rvc_q &&
                              (cur_ir_q[31:25] == 7'b0001001) && (cur_ir_q[14:12] == 3'b000) &&
                              (cur_ir_q[11:7]  == 5'd0)       && (cur_ir_q[6:0]   == mosaic_pkg::OP_SYSTEM);
  wire        exec_amo_c    = (!cur_from_guest_q || CHIMERA_V32_NANO_EN) && amo_dec_w.valid;
  wire        exec_vset_c   = !cur_from_guest_q && rvv_dec_w.is_vset;
  wire        exec_vldst_c  = !cur_from_guest_q && rvv_dec_w.is_ldst;
  wire        exec_vop_c    = !cur_from_guest_q && rvv_dec_w.is_op;
  wire        exec_fp_c     = (!cur_from_guest_q || CHIMERA_V32_NANO_EN) && cur_fp_dec_w.is_fp_insn;
  wire        exec_csr_c    = !cur_from_guest_q && (dec_ctl_q.csr_reads || dec_ctl_q.csr_writes);
  wire [63:0] exec_add_b_c  = exec_is_guest_mem_c
                            ? {32'd0, cur_sb_q.imm_val[31:0]}
                            : (cur_from_guest_q && cur_sb_q.imm_override ? cur_sb_q.imm_val : dec_ctl_q.imm);
  wire [63:0] exec_rs1_add_c = rs1_val_w + exec_add_b_c;
  wire [63:0] exec_eff_a_c  = exec_is_guest_mem_c ? be_i08_host_adr_w
                            : exec_amo_c          ? rs1_val_w
                                                  : exec_rs1_add_c;
  wire [2:0]  exec_off3_c   = exec_eff_a_c[2:0];
  wire [15:0] exec_m16_c    = size_to_wstrb16(exec_amo_c ? amo_dec_w.size : dec_ctl_q.mem_size, exec_off3_c);
  wire        exec_illegal_c =
    (exec_wfi_c    && MMU_EN && (priv_w != PRIV_M) && mstatus_tw_w) ||
    (exec_sret_c   && ((priv_w == PRIV_U) || ((priv_w == PRIV_S) && mstatus_tsr_w))) ||
    (exec_sfence_c && ((priv_w == PRIV_U) || ((priv_w == PRIV_S) && mstatus_tvm_w))) ||
    (!cur_from_guest_q && dec_ctl_q.is_mret && MMU_EN && (priv_w != PRIV_M)) ||
    (exec_vset_c   && !mstatus_vs_on_w) ||
    (exec_vldst_c  && (!mstatus_vs_on_w || (vtype_w[63] && !rvv_dec_w.ldst_whole))) ||
    (exec_vop_c    && (!mstatus_vs_on_w ||
                       (rvv_dec_w.is_fp && (rvv_dec_w.form == 2'd1) && !mstatus_fs_on_w) ||
                       (vtype_w[63] && !(cur_ir_q[31:26] == 6'b100111 && cur_ir_q[14:12] == 3'b011)))) ||
    (exec_fp_c     && (!mstatus_fs_on_w || !cur_fp_dec_w.valid || cur_fp_dec_w.is_load || cur_fp_dec_w.is_store)) ||
    (!exec_wfi_c && !exec_sret_c && !exec_sfence_c && !exec_chim_resume_c && !exec_amo_c && !exec_vset_c && !exec_vldst_c && !exec_vop_c && !exec_fp_c &&
     (!dec_ctl_q.valid || (exec_csr_c && !csr_legal_w)));

  wire exec_amo_misalign_c = ((amo_dec_w.size == 3'b001) &&  exec_eff_a_c[0])    ||
                             ((amo_dec_w.size == 3'b010) && |exec_eff_a_c[1:0])  ||
                             ((amo_dec_w.size == 3'b011) && |exec_eff_a_c[2:0])  ||
                             ((amo_dec_w.size == 3'b100) && |exec_eff_a_c[3:0]);
  wire exec_sc_ok_c        = rsv_valid_w && (rsv_addr_w == exec_eff_a_c[63:2]) &&
                             (rsv_is_dword_w == (amo_dec_w.size == 3'b011));
  wire [4:0] exec_vnelems_c = (rvv_dec_w.ldst_eew == 2'd0) ? 5'd16
                            : (rvv_dec_w.ldst_eew == 2'd1) ? 5'd8
                            : (rvv_dec_w.ldst_eew == 2'd2) ? 5'd4 : 5'd2;
  wire [4:0] exec_veff_cnt_c = rvv_dec_w.ldst_whole ? exec_vnelems_c
                             : ((vl_w > {3'd0, exec_vnelems_c}) ? exec_vnelems_c : vl_w[4:0]);
  wire       exec_vfast128_c = !rvv_dec_w.ldst_strided && !(!cur_ir_q[25] && !rvv_dec_w.ldst_whole) &&
                               (vstart_w == 7'd0) && (exec_veff_cnt_c == exec_vnelems_c) && (rs1_val_w[2:0] == 3'b000);
  wire       exec_vldst_go_c = (st_q == CORE_EXEC) && !exec_illegal_c && !exec_wfi_c && !exec_sret_c &&
                               !exec_sfence_c && !exec_chim_resume_c && !exec_amo_c && !exec_vset_c && exec_vldst_c &&
                               !((exec_veff_cnt_c == 5'd0) || (!rvv_dec_w.ldst_whole && (vstart_w >= {2'd0, exec_veff_cnt_c})));
  wire       exec_amo_go_c   = (st_q == CORE_EXEC) && !exec_illegal_c && !exec_wfi_c && !exec_sret_c &&
                               !exec_sfence_c && !exec_chim_resume_c && exec_amo_c &&
                               !(exec_is_guest_mem_c && be_i08_oob_w) && !exec_amo_misalign_c &&
                               (!amo_dec_w.is_sc || exec_sc_ok_c);
  wire       exec_mem_go_c   = (st_q == CORE_EXEC) && !exec_illegal_c && !exec_wfi_c && !exec_sret_c &&
                               !exec_sfence_c && !exec_chim_resume_c && !exec_amo_c && !exec_vset_c && !exec_vldst_c &&
                               !exec_vop_c && !exec_fp_c &&
                               !((!cur_from_guest_q || CHIMERA_V32_NANO_EN) && dec_ctl_q.is_ecall) &&
                               !((!cur_from_guest_q || CHIMERA_V32_NANO_EN) && dec_ctl_q.is_ebreak) &&
                               !(!cur_from_guest_q && dec_ctl_q.is_mret) &&
                               !dec_ctl_q.is_muldiv && (dec_ctl_q.mem_kind != mosaic_pkg::MEM_NONE);

  wire core_fetch_settle_c = core_trap_req_q.valid || host_mret_q || host_sret_q || host_v32_resume_q ||
                             host_sfence_q || host_satp_wr_q || host_pmp_wr_q || host_vset_we_q ||
                             fp_pipe_busy_w || fp_ld_skid_v_q || fp_p1_hold_v_q ||
                             ibuf_refill_busy_w;
  wire core_fetch_slow_go_c = (st_q == CORE_FETCH) && !core_fetch_settle_c && !irq_take_w && !wfi_halt_q &&
                              !guest_mode_c && !np_enter_c && !v32_use_hook_uop_c &&
                              !(CHIMERA_V32_NANO_EN && (v32_s0_hook_hit_w || v32_hook_pipe_busy_w)) &&
                              ibuf_hit_w &&
                              !(if_pmp_active_c && immu_hit_w && !immu_pmp_gnt_w && (pc_q[11:3] != 9'h1FF)) &&
                              !(if_pmp_active_c && immu_hit_w && !immu_pmp_ok_w  && (pc_q[11:3] != 9'h1FF)) &&
                              !(if_mmu_active_c && !immu_hit_w && (pc_q[11:3] != 9'h1FF)) &&
                              !(rf_scrub_busy_w && host_csr_loc_rd_c) && !(fpr_scrub_busy_w && slow_is_fp_opc_c);
  wire core_npipe_slow_go_c = (st_q == CORE_NPIPE) && !np_mem_err_w && np_id_handoff_c && !irq_take_w &&
                              !(id_v_w && id_acc_err_w) && id_v_w && !np_id_is_fast_w;
  wire core_guest_vmem_go_c = (st_q == CORE_GUEST_FE) && !fe_trap_req_w.valid && !guest_pipe_trap_c &&
                              !(CHIMERA_V32_NANO_EN && v32_bail_fire_w) &&
                              !in_guest_pipe_w && fe_vmem_req_w.valid;
  wire core_guest_uop_go_c  = (st_q == CORE_GUEST_FE) && !fe_trap_req_w.valid && !guest_pipe_trap_c &&
                              !(CHIMERA_V32_NANO_EN && v32_bail_fire_w) &&
                              !in_guest_pipe_w && !fe_vmem_req_w.valid && fe_uop_valid_w;

  always_ff @(posedge clk_i) begin : ff_core_data_fit
    if (core_fetch_slow_go_c || core_npipe_slow_go_c || core_guest_uop_go_c || v32_use_hook_uop_c) begin
      dec_ctl_q <= slow_dec_w;
    end
    if (core_guest_uop_go_c) begin
      cur_sb_q <= fe_uop_sb_w;
    end
    if (v32_use_hook_uop_c) begin
      cur_pc_q      <= pc_q;
      cur_ir_q      <= v32_hook_uop_insn32_w;
      cur_next_pc_q <= pc_q + 64'd4;
    end else if (core_fetch_slow_go_c) begin
      cur_pc_q      <= pc_q;
      cur_ir_q      <= ibuf_win64_w[31:0];
      cur_next_pc_q <= pc_q + (ibuf_fetch_is_rvc_w ? 64'd2 : 64'd4);
    end else if (core_npipe_slow_go_c) begin
      cur_pc_q      <= id_pc_w;
      cur_ir_q      <= id_ir_w;
      cur_next_pc_q <= id_next_pc_w;
    end else if (core_guest_uop_go_c) begin
      cur_pc_q      <= g_arch_pc_w;
      cur_ir_q      <= fe_uop_insn32_w;
    end else if (core_guest_vmem_go_c) begin
      cur_pc_q      <= g_arch_pc_w;
    end
    if ((st_q == CORE_FETCH) && !core_fetch_settle_c && !irq_take_w && !wfi_halt_q &&
        guest_mode_c && !rf_scrub_busy_w) begin
      guest_enter_pc_q <= pc_q;
    end
    if ((st_q == CORE_EXEC) && !exec_illegal_c && !exec_wfi_c && !exec_sret_c && exec_sfence_c &&
        stb_empty_w && !stb_drain_active_w && !ic_fill_busy_w) begin
      sfence_va_q   <= rs1_val_w;
      sfence_asid_q <= rs2_val_w[15:0];
    end
    if ((st_q == CORE_EXEC) && !exec_illegal_c && !exec_wfi_c && !exec_sret_c && !exec_sfence_c &&
        !exec_amo_c && exec_vset_c) begin
      host_vset_vtype_q <= vset_new_vtype_w;
      host_vset_vl_q    <= vset_new_vl_w;
    end
    if (exec_vldst_go_c) begin
      vmem_req_d_q.we      <= rvv_dec_w.ldst_we;
      vmem_req_d_q.fast128 <= exec_vfast128_c;
      vmem_req_d_q.mask_en <= !cur_ir_q[25] && !rvv_dec_w.ldst_whole;
      vmem_req_d_q.eew     <= rvv_dec_w.ldst_eew;
      vmem_req_d_q.vreg    <= cur_ir_q[11:7];
      vmem_req_d_q.addr    <= rs1_val_w;
      vmem_req_d_q.stride  <= rvv_dec_w.ldst_strided ? rs2_val_w : (64'd1 << rvv_dec_w.ldst_eew);
      vmem_req_d_q.cnt     <= exec_vfast128_c ? 5'd2 : exec_veff_cnt_c;
      vmem_req_d_q.vstart  <= rvv_dec_w.ldst_whole ? 5'd0 : vstart_w[4:0];
    end
    if (exec_amo_go_c) begin
      lsu_req_d_q.we          <= amo_dec_w.is_sc;
      lsu_req_d_q.is_lr       <= amo_dec_w.is_lr;
      lsu_req_d_q.is_sc       <= amo_dec_w.is_sc;
      lsu_req_d_q.is_amo      <= !amo_dec_w.is_lr && !amo_dec_w.is_sc;
      lsu_req_d_q.is_cas      <= !amo_dec_w.is_lr && !amo_dec_w.is_sc && amo_dec_w.is_cas;
      lsu_req_d_q.is_casq     <= !amo_dec_w.is_lr && !amo_dec_w.is_sc && (amo_dec_w.size == 3'b100);
      lsu_req_d_q.is_split    <= 1'b0;
      lsu_req_d_q.zext32      <= cur_from_guest_q && cur_sb_q.zext32;
      lsu_req_d_q.i08_oob     <= 1'b0;
      lsu_req_d_q.adr         <= exec_eff_a_c;
      lsu_req_d_q.wdat        <= rs2_val_w;
      lsu_req_d_q.size        <= amo_dec_w.size;
      lsu_req_d_q.is_signed   <= 1'b1;
      lsu_req_d_q.sel         <= amo_dec_w.is_lr ? 8'hFF : exec_m16_c[7:0];
      lsu_req_d_q.orig_off    <= exec_eff_a_c[2:0];
      lsu_req_d_q.rd_bank     <= cur_from_guest_q ? cur_sb_q.rd_bank : (cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0);
      lsu_req_d_q.rd          <= rd_idx_c;
      lsu_req_d_q.amo_op      <= amo_dec_w.op;
      lsu_req_d_q.amo_operand <= rs2_val_w;
    end else if (exec_mem_go_c) begin
      lsu_req_d_q.we          <= (dec_ctl_q.mem_kind == mosaic_pkg::MEM_STORE);
      lsu_req_d_q.is_lr       <= 1'b0;
      lsu_req_d_q.is_sc       <= 1'b0;
      lsu_req_d_q.is_amo      <= 1'b0;
      lsu_req_d_q.is_cas      <= 1'b0;
      lsu_req_d_q.is_casq     <= 1'b0;
      lsu_req_d_q.is_split    <= ({1'b0, exec_off3_c} + size_to_bytes(dec_ctl_q.mem_size)) > 4'd8;
      lsu_req_d_q.zext32      <= cur_from_guest_q && cur_sb_q.zext32;
      lsu_req_d_q.i08_oob     <= exec_is_guest_mem_c && be_i08_oob_w;
      lsu_req_d_q.i08_tval    <= exec_rs1_add_c;
      lsu_req_d_q.adr         <= exec_eff_a_c;
      lsu_req_d_q.wdat        <= rs2_val_w;
      lsu_req_d_q.sel         <= exec_m16_c[7:0];
      lsu_req_d_q.sel_hi      <= exec_m16_c[15:8];
      lsu_req_d_q.size        <= dec_ctl_q.mem_size;
      lsu_req_d_q.is_signed   <= dec_ctl_q.mem_signed;
      lsu_req_d_q.orig_off    <= exec_off3_c;
      lsu_req_d_q.rd_bank     <= cur_from_guest_q ? cur_sb_q.rd_bank : (cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0);
      lsu_req_d_q.rd          <= rd_idx_c;
    end
    if ((st_q == CORE_EXEC_WB) && cur_from_guest_q) begin
      logic [63:0] r_v;
      r_v = cur_sb_q.cmp_to_rd ? {63'd0, slow_br_taken_w} : (dec_ctl_q.writes_link ? cur_next_pc_q : slow_alu_res_w);
      be_res_q <= cur_sb_q.zext32 ? {32'd0, r_v[31:0]} : r_v;
    end else if ((st_q == CORE_WAIT_MD) && md_res_v_w && cur_from_guest_q) begin
      be_res_q <= cur_sb_q.zext32 ? {32'd0, md_res_data_w[31:0]} : md_res_data_w;
    end else if ((st_q == CORE_WAIT_LSU) && !(lsu_to_rf_w && !lsu_done_w) && lsu_done_w && !lsu_err_w && cur_from_guest_q) begin
      be_res_q <= lsu_rdata_w;
    end
  end
`endif

  always_ff @(posedge clk_i) begin : ff_core_coord
    if (rst_i) begin
      st_q                <= CORE_FETCH;
      pc_q                <= RESET_PC;
`ifndef GOWIN_FPGA_FIT
      cur_pc_q            <= RESET_PC;
      cur_ir_q            <= 32'h0000_0013;
`endif
      cur_is_rvc_q        <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      cur_next_pc_q       <= RESET_PC + 64'd4;
`endif
      cur_from_guest_q    <= 1'b0;
      cur_is_hook_uop_q   <= 1'b0;
      cur_hook_mlast_q    <= 1'b0;
      cur_hook_rd_bank_q  <= 4'd0;
`ifndef GOWIN_FPGA_FIT
      cur_sb_q            <= '0;
`endif
      wfi_halt_q          <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      dec_ctl_q           <= '0;
`endif
      vpu_native_rd_q     <= 5'd0;
      slow_fp_wait_ds_q   <= 1'b0;
      rf_wb_we_q           <= 1'b0;
      rf_wb_host_preload_q <= 1'b0;
      rf_wb_bank_q         <= 4'd0;
      rf_wb_addr_q        <= 5'd0;
      rf_wb_data_q        <= 64'd0;
`ifndef GOWIN_FPGA_FIT
      rf_wb_p1_we_q       <= 1'b0;
      rf_wb_p1_bank_q     <= 4'd0;
      rf_wb_p1_addr_q     <= 5'd0;
      rf_wb_p1_data_q     <= 64'd0;
`endif
      be_done_q           <= 1'b0;
      be_err_q            <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      be_res_q            <= 64'd0;
`endif
      host_ibuf_refill_q  <= 1'b0;
      ibuf_inval_q        <= 1'b0;
      guest_enter_q       <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      guest_enter_pc_q    <= RESET_PC;
      lsu_req_q           <= '0;
      vmem_req_q          <= '0;
`else
      lsu_req_v_q         <= 1'b0;
      vmem_req_v_q        <= 1'b0;
`endif
      core_trap_req_q     <= '0;
      host_mret_q         <= 1'b0;
      host_sret_q         <= 1'b0;
      host_v32_resume_q   <= 1'b0;
      host_v32_resume_pid_q <= 8'd0;
      v32_hook_irq_take_q <= 1'b0;
      v32_hook_uop_done_q <= 1'b0;
      v32_hook_uop_mlast_done_q <= 1'b0;
      v32_hook_fault_q    <= 1'b0;
      md_flush_q          <= 1'b0;
      host_sfence_q       <= 1'b0;
      host_satp_wr_q      <= 1'b0;
      host_pmp_wr_q       <= 1'b0;
      host_ibuf_pmp_fault_q <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      sfence_va_q         <= 64'd0;
`endif
      sfence_has_va_q     <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      sfence_asid_q       <= 16'd0;
`endif
      sfence_has_asid_q   <= 1'b0;
      host_rsv_clr_q      <= 1'b0;
      host_fence_i_q      <= 1'b0;
      priv_prev_q         <= PRIV_M;
      bpu_guest_epoch_q   <= 3'd1;
      core_retire_q       <= 1'b0;
      core_guest_retire_q <= 1'b0;
      host_vpu_inc_q      <= 1'b0;
      host_vpu_flags_q    <= 1'b0;
      host_vpu_fflags_q   <= 5'd0;
      host_vpu_vxsat_q    <= 1'b0;
      host_vset_we_q      <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      host_vset_vtype_q   <= 64'd0;
      host_vset_vl_q      <= 8'd0;
`endif
      host_vstart_clr_q   <= 1'b0;
    end else begin
      // Single-cycle pulse defaults
      rf_wb_we_q           <= 1'b0;
      rf_wb_host_preload_q <= 1'b0;
`ifndef GOWIN_FPGA_FIT
      rf_wb_p1_we_q        <= 1'b0;
`endif
      be_done_q           <= 1'b0;
      be_err_q            <= 1'b0;
      host_ibuf_refill_q  <= 1'b0;
      ibuf_inval_q        <= 1'b0;
      guest_enter_q       <= 1'b0;
`ifdef GOWIN_FPGA_FIT
      lsu_req_v_q                     <= 1'b0;
      vmem_req_v_q                    <= 1'b0;
`else
      lsu_req_q.valid                 <= 1'b0;
      vmem_req_q.valid                <= 1'b0;
`endif
      core_trap_req_q.valid           <= 1'b0;
      core_trap_req_q.save_guest_mode <= 1'b0;
      core_trap_req_q.set_oob_seen    <= 1'b0;
      core_trap_req_q.set_last_trap   <= 1'b0;
      host_mret_q         <= 1'b0;
      host_sret_q         <= 1'b0;
      host_v32_resume_q   <= 1'b0;
      v32_hook_irq_take_q <= 1'b0;
      v32_hook_uop_done_q <= 1'b0;
      v32_hook_uop_mlast_done_q <= 1'b0;
      v32_hook_fault_q    <= 1'b0;
      md_flush_q          <= 1'b0;
      host_sfence_q       <= 1'b0;
      host_satp_wr_q      <= 1'b0;
      host_pmp_wr_q       <= 1'b0;
      host_ibuf_pmp_fault_q <= 1'b0;
      host_rsv_clr_q      <= 1'b0;
      host_fence_i_q      <= 1'b0;
      priv_prev_q         <= priv_w;
      if (host_fence_i_q || (bpu_gflush_c && (bpu_guest_epoch_q == 3'd7))) begin
        bpu_guest_epoch_q <= 3'd1;
      end else if (bpu_gflush_c) begin
        bpu_guest_epoch_q <= bpu_guest_epoch_q + 3'd1;
      end
      core_retire_q       <= 1'b0;
      core_guest_retire_q <= 1'b0;
      host_vpu_inc_q      <= 1'b0;
      host_vpu_flags_q    <= 1'b0;
      host_vset_we_q      <= 1'b0;
      host_vstart_clr_q   <= 1'b0;

      if (wfi_halt_q && irq_pending_w) wfi_halt_q <= 1'b0;

      unique case (st_q)
        CORE_FETCH: begin
          cur_from_guest_q <= 1'b0;
          // [A0-P3-01] / v5.5: 1-cycle settle bubble for CSR/MMU/PMP/SRET/SFENCE/FP/RESUME commit!
          if (core_trap_req_q.valid || host_mret_q || host_sret_q || host_v32_resume_q ||
              host_sfence_q || host_satp_wr_q || host_pmp_wr_q || host_vset_we_q ||
              fp_pipe_busy_w || fp_ld_skid_v_q || fp_p1_hold_v_q ||
              ibuf_refill_busy_w) begin
            // 1-cycle settle bubble for CSR commit, FP drain, or aborted IBUF drain!
`ifdef GOWIN_FPGA_FIT
            if (core_trap_req_q.valid) pc_q <= trap_vec_w;
`endif
          end else if (irq_take_w) begin
            wfi_halt_q                      <= 1'b0;
            host_rsv_clr_q                  <= 1'b1;
            v32_hook_irq_take_q             <= CHIMERA_V32_NANO_EN && !guest_mode_c;
            core_trap_req_q.valid           <= 1'b1;
            core_trap_req_q.save_guest_mode <= 1'b1;
            core_trap_req_q.epc             <= pc_q;
            core_trap_req_q.cause           <= irq_cause_w;
            core_trap_req_q.tval            <= 64'd0;
`ifndef GOWIN_FPGA_FIT
            pc_q                            <= calc_trap_vec(irq_cause_w, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
            ibuf_inval_q                    <= 1'b1;
          end else if (!wfi_halt_q) begin
            if (guest_mode_c) begin
              if (!rf_scrub_busy_w) begin
                guest_enter_q    <= 1'b1;
`ifndef GOWIN_FPGA_FIT
                guest_enter_pc_q <= pc_q;
`endif
                st_q             <= CORE_GUEST_FE;
              end
            end else if (v32_use_hook_uop_c) begin
              // Post-Silicon Inline Microcode Errata Workaround uop (0 trap cycles, exact minstret+=1 on mlast!)
`ifndef GOWIN_FPGA_FIT
              cur_pc_q           <= pc_q;
              cur_ir_q           <= v32_hook_uop_insn32_w;
              dec_ctl_q          <= slow_dec_w;
              cur_next_pc_q      <= pc_q + 64'd4;
`endif
              cur_is_rvc_q       <= 1'b0;
              cur_is_hook_uop_q  <= 1'b1;
              cur_hook_mlast_q   <= v32_hook_uop_mlast_w;
              cur_hook_rd_bank_q <= v32_hook_uop_rd_bank_w;
              st_q               <= CORE_EXEC;
            end else if (CHIMERA_V32_NANO_EN && v32_s0_hook_hit_w) begin
              if (v32_s0_milli_trap_w) begin
                // Post-Silicon ACT_MILLI_TRAP: save return PC (pc_q+4) in ra (x1) & jump to
                // signed 16 KiB Millicode ROM in strict caller priv (returns via native `ret`)!
                rf_wb_we_q   <= 1'b1;
                rf_wb_bank_q <= 4'd0;
                rf_wb_addr_q <= 5'd1;
                rf_wb_data_q <= pc_q + 64'd4;
                pc_q         <= v32_s0_milli_pc_w;
                ibuf_inval_q <= 1'b1;
              end
              // For ACT_INLINE_UCODE, wait 1 cycle while u_v32_fe pushes replacement uops into elastic queue!
            end else if (CHIMERA_V32_NANO_EN && v32_hook_pipe_busy_w) begin
              // Wait for next inline hook replacement uop from elastic queue
            end else if (np_enter_c) begin
              cur_is_hook_uop_q  <= 1'b0;
              cur_hook_mlast_q   <= 1'b0;
              cur_hook_rd_bank_q <= 4'd0;
              st_q               <= CORE_NPIPE;
            end else if (ibuf_hit_w) begin
              if (if_pmp_active_c && immu_hit_w && !immu_pmp_gnt_w && (pc_q[11:3] != 9'h1FF)) begin
                // Wait 1 cycle for shared canonical mosaic_pmp under GOWIN_FPGA_FIT
              end else if (if_pmp_active_c && immu_hit_w && !immu_pmp_ok_w && (pc_q[11:3] != 9'h1FF)) begin
                host_rsv_clr_q        <= 1'b1;
                host_ibuf_pmp_fault_q <= 1'b1;
                core_trap_req_q.valid <= 1'b1;
                core_trap_req_q.epc   <= pc_q;
                core_trap_req_q.cause <= mosaic_pkg::EXC_INSN_ACCESS;
                core_trap_req_q.tval  <= pc_q;
`ifndef GOWIN_FPGA_FIT
                pc_q                  <= calc_trap_vec(mosaic_pkg::EXC_INSN_ACCESS, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
                ibuf_inval_q          <= 1'b1;
              end else if (if_mmu_active_c && !immu_hit_w && (pc_q[11:3] != 9'h1FF)) begin
                host_ibuf_refill_q <= 1'b1;
                st_q               <= CORE_IFETCH_WB;
              end else if (!(rf_scrub_busy_w && host_csr_loc_rd_c) && !(fpr_scrub_busy_w && slow_is_fp_opc_c)) begin
`ifndef GOWIN_FPGA_FIT
                cur_pc_q      <= pc_q;
                cur_ir_q      <= ibuf_win64_w[31:0];
                dec_ctl_q     <= slow_dec_w;
                cur_next_pc_q <= pc_q + (ibuf_fetch_is_rvc_w ? 64'd2 : 64'd4);
`endif
                cur_is_rvc_q       <= ibuf_fetch_is_rvc_w;
                cur_is_hook_uop_q  <= 1'b0;
                cur_hook_mlast_q   <= 1'b0;
                cur_hook_rd_bank_q <= 4'd0;
                st_q               <= CORE_EXEC;
              end
            end else begin
              host_ibuf_refill_q <= 1'b1;
              st_q               <= CORE_IFETCH_WB;
            end
          end
        end

        CORE_IFETCH_WB: begin
          if (ibuf_refill_done_w) begin
            if (ibuf_refill_err_w) begin
              host_rsv_clr_q        <= 1'b1;
              core_trap_req_q.valid <= 1'b1;
              core_trap_req_q.epc   <= pc_q;
              core_trap_req_q.cause <= {60'd0, ibuf_refill_cause_w};
              core_trap_req_q.tval  <= ibuf_refill_tval_w;
`ifndef GOWIN_FPGA_FIT
              pc_q                  <= calc_trap_vec({60'd0, ibuf_refill_cause_w}, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
            end
            st_q <= CORE_FETCH;
          end
        end

        CORE_NPIPE: begin
          if (wb_v_w && wb_reg_wr_w && (wb_rd_w != 5'd0)) begin
            rf_wb_we_q   <= 1'b1;
            rf_wb_bank_q <= 4'd0;
            rf_wb_addr_q <= wb_rd_w;
            rf_wb_data_q <= wb_data_w;
          end
`ifndef GOWIN_FPGA_FIT
          if (wb_v_w && wb_p1_v_w && wb_p1_reg_wr_w && (wb_p1_rd_w != 5'd0)) begin
            rf_wb_p1_we_q   <= 1'b1;
            rf_wb_p1_bank_q <= 4'd0;
            rf_wb_p1_addr_q <= wb_p1_rd_w;
            rf_wb_p1_data_q <= wb_p1_data_w;
          end
`endif

          if (np_mem_err_w) begin
            host_rsv_clr_q        <= 1'b1;
            core_trap_req_q.valid <= 1'b1;
            core_trap_req_q.epc   <= np_mem_err_pc_w;
            core_trap_req_q.cause <= {60'd0, np_mem_err_cause_w};
            core_trap_req_q.tval  <= np_mem_err_adr_w;
`ifndef GOWIN_FPGA_FIT
            pc_q                  <= calc_trap_vec({60'd0, np_mem_err_cause_w}, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
            ibuf_inval_q          <= 1'b1;
            st_q                  <= CORE_FETCH;
          end else if (np_id_handoff_c) begin
            if (irq_take_w) begin
              pc_q         <= id_v_w ? id_pc_w : nif_pc_w;
              ibuf_inval_q <= 1'b1;
              st_q         <= CORE_FETCH;
            end else if (id_v_w && id_acc_err_w) begin
              // [A0-P1-02] / v5.5: Precise I-side Access / Page Fault from NPIPE!
              host_rsv_clr_q        <= 1'b1;
              core_trap_req_q.valid <= 1'b1;
              core_trap_req_q.epc   <= id_pc_w;
              core_trap_req_q.cause <= {60'd0, id_exc_cause_w};
              core_trap_req_q.tval  <= id_acc_err_hi_w ? (id_pc_w + 64'd2) : id_pc_w;
`ifndef GOWIN_FPGA_FIT
              pc_q                  <= calc_trap_vec({60'd0, id_exc_cause_w}, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
              ibuf_inval_q          <= 1'b1;
              st_q                  <= CORE_FETCH;
            end else if (id_v_w && !np_id_is_fast_w) begin
`ifndef GOWIN_FPGA_FIT
              cur_pc_q         <= id_pc_w;
              cur_next_pc_q    <= id_next_pc_w;
              cur_ir_q         <= id_ir_w;
              dec_ctl_q        <= np_dec_w;
`endif
              pc_q             <= id_pc_w;
              cur_is_rvc_q     <= id_is_rvc_w;
              cur_from_guest_q <= 1'b0;
              st_q             <= CORE_EXEC;
            end else begin
              pc_q         <= nif_pc_w;
              ibuf_inval_q <= 1'b1;
              st_q         <= CORE_FETCH;
            end
          end
        end

        // ---- Chimera-Nano Microcode Frontend (1.00 uop/cyc Pipelined FE_STREAM + Slow Fallback!) ----
        CORE_GUEST_FE: begin
          // 2-Wide Banked Writeback from Shared CORE_NPIPE while FE_STREAM / FE_PIPE_DRAIN is active!
          if (in_guest_pipe_w && wb_v_w && wb_reg_wr_w &&
              !((wb_rd_bank_w[3:1] == 3'd0) && (wb_rd_w == 5'd0))) begin
            rf_wb_we_q   <= 1'b1;
            rf_wb_bank_q <= wb_rd_bank_w;
            rf_wb_addr_q <= wb_rd_w;
            rf_wb_data_q <= wb_data_w;
          end
`ifndef GOWIN_FPGA_FIT
          if (in_guest_pipe_w && wb_v_w && wb_p1_v_w && wb_p1_reg_wr_w &&
              !((wb_p1_rd_bank_w[3:1] == 3'd0) && (wb_p1_rd_w == 5'd0))) begin
            rf_wb_p1_we_q   <= 1'b1;
            rf_wb_p1_bank_q <= wb_p1_rd_bank_w;
            rf_wb_p1_addr_q <= wb_p1_rd_w;
            rf_wb_p1_data_q <= wb_p1_data_w;
          end
`endif

          // Direct Nano v3.2 Bank-0 RF Writeback (ToS sp +/- 8, TAG_* ALU result, BAILOUT ABI a0..a3)
          if (CHIMERA_V32_NANO_EN && v32_rf_wr_en_w &&
              !((v32_rf_wr_bank_w[3:1] == 3'd0) && (v32_rf_wr_addr_w == 5'd0))) begin
            rf_wb_we_q   <= 1'b1;
            rf_wb_bank_q <= v32_rf_wr_bank_w;
            rf_wb_addr_q <= v32_rf_wr_addr_w;
            rf_wb_data_q <= v32_rf_wr_data_w;
          end

          if (fe_trap_req_w.valid) begin
`ifdef GOWIN_FPGA_FIT
            pc_q         <= trap_vec_w;
`else
            pc_q         <= calc_trap_vec(fe_trap_req_w.cause, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
            ibuf_inval_q <= 1'b1;
            st_q         <= CORE_FETCH;
          end else if (guest_pipe_trap_c) begin
            host_rsv_clr_q        <= 1'b1;
            core_trap_req_q.valid <= 1'b1;
            if (ex_i08_oob_w) begin
              core_trap_req_q.set_oob_seen  <= 1'b1;
              core_trap_req_q.set_last_trap <= 1'b1;
              core_trap_req_q.last_trap     <= 8'd20;
              core_trap_req_q.epc           <= ex_i08_pc_w;
              core_trap_req_q.cause         <= EXC_CHIM_OOB;
              core_trap_req_q.tval          <= ex_i08_tval_w;
`ifndef GOWIN_FPGA_FIT
              pc_q                          <= calc_trap_vec(EXC_CHIM_OOB, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
            end else if (ex_div_trap_w) begin
              // [A0-P1-04]: Stack-mode guest integer div-by-zero / signed div overflow trap!
              core_trap_req_q.set_last_trap <= 1'b1;
              core_trap_req_q.last_trap     <= 8'd21;
              core_trap_req_q.epc           <= ex_i08_pc_w;
              core_trap_req_q.cause         <= EXC_CHIM_UNKNOWN_OP;
              core_trap_req_q.tval          <= 64'd0;
`ifndef GOWIN_FPGA_FIT
              pc_q                          <= calc_trap_vec(EXC_CHIM_UNKNOWN_OP, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
            end else begin
              core_trap_req_q.save_guest_mode <= 1'b1;
              core_trap_req_q.epc             <= np_mem_err_pc_w;
              core_trap_req_q.cause           <= {60'd0, np_mem_err_cause_w};
              core_trap_req_q.tval            <= np_mem_err_adr_w;
`ifndef GOWIN_FPGA_FIT
              pc_q                            <= calc_trap_vec({60'd0, np_mem_err_cause_w}, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
            end
            ibuf_inval_q <= 1'b1;
            st_q         <= CORE_FETCH;
          end else if (CHIMERA_V32_NANO_EN && v32_bail_fire_w) begin
            // 2-3c BAILOUT_HELPER / SOFT_FP64_BAILOUT: enter native caller priv at HELPER_BASE + 8*cls!
            pc_q         <= v32_bail_target_pc_w;
            ibuf_inval_q <= 1'b1;
            st_q         <= CORE_FETCH;
          end else if (!in_guest_pipe_w && fe_vmem_req_w.valid) begin
            cur_from_guest_q <= 1'b1;
`ifndef GOWIN_FPGA_FIT
            cur_pc_q         <= g_arch_pc_w;
`endif
            st_q             <= CORE_WAIT_LSU;
          end else if (!in_guest_pipe_w && fe_uop_valid_w) begin
            // Slow-path fallback uop enters ONE unified CORE_EXEC backend!
`ifndef GOWIN_FPGA_FIT
            cur_pc_q         <= g_arch_pc_w;
            cur_ir_q         <= fe_uop_insn32_w;
            cur_sb_q         <= fe_uop_sb_w;
            dec_ctl_q        <= slow_dec_w;
`endif
            cur_is_rvc_q     <= 1'b0;
            cur_from_guest_q <= 1'b1;
            st_q             <= CORE_EXEC;
          end
        end

        // ---- ONE UNIFIED CORE_EXEC (Native Slow RV64 + Complex Chimera-Nano uops!) ----
        CORE_EXEC: begin
`ifdef GOWIN_FPGA_FIT
          if (exec_illegal_c) begin
            host_rsv_clr_q        <= 1'b1;
            core_trap_req_q.valid <= 1'b1;
            core_trap_req_q.epc   <= cur_pc_q;
            core_trap_req_q.cause <= mosaic_pkg::EXC_ILLEGAL_INSN;
            core_trap_req_q.tval  <= {32'd0, cur_ir_q};
            if (cur_from_guest_q) begin
              be_done_q <= 1'b1;
              be_err_q  <= 1'b1;
            end
            if (cur_is_hook_uop_q) begin
              v32_hook_fault_q   <= 1'b1;
              cur_is_hook_uop_q  <= 1'b0;
              cur_hook_mlast_q   <= 1'b0;
              cur_hook_rd_bank_q <= 4'd0;
            end
            ibuf_inval_q          <= 1'b1;
            st_q                  <= CORE_FETCH;
          end else if (exec_wfi_c) begin
            wfi_halt_q    <= !irq_pending_w;
            pc_q          <= cur_next_pc_q;
            core_retire_q <= 1'b1;
            st_q          <= CORE_FETCH;
          end else if (exec_sret_c) begin
            host_rsv_clr_q <= 1'b1;
            host_sret_q    <= 1'b1;
            pc_q           <= {sepc_w[63:1], 1'b0};
            ibuf_inval_q   <= 1'b1;
            core_retire_q  <= 1'b1;
            st_q           <= CORE_FETCH;
          end else if (exec_sfence_c) begin
            if (stb_empty_w && !stb_drain_active_w && !ic_fill_busy_w) begin
              host_rsv_clr_q    <= 1'b1;
              host_sfence_q     <= 1'b1;
              sfence_has_va_q   <= (cur_ir_q[19:15] != 5'd0);
              sfence_has_asid_q <= (cur_ir_q[24:20] != 5'd0);
              ibuf_inval_q      <= 1'b1;
              v32_hook_uop_done_q       <= cur_is_hook_uop_q;
              v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
              cur_is_hook_uop_q         <= 1'b0;
              cur_hook_mlast_q          <= 1'b0;
              cur_hook_rd_bank_q        <= 4'd0;
              if (cur_is_hook_uop_q && !cur_hook_mlast_q) begin
                st_q <= CORE_FETCH;
              end else begin
                pc_q          <= cur_next_pc_q;
                core_retire_q <= 1'b1;
                st_q          <= CORE_FETCH;
              end
            end
          end else if (exec_chim_resume_c) begin
            if (!rf_scrub_busy_w) begin
              if (v32_resume_fire_w && !v32_resume_trap_valid_w &&
                  ((priv_w == PRIV_M) || chim_bailout_active_w)) begin
                if (v32_eff_sp_reg_w != 5'd0) begin
                  rf_wb_we_q   <= 1'b1;
                  rf_wb_bank_q <= 4'd0;
                  rf_wb_addr_q <= v32_eff_sp_reg_w;
                  rf_wb_data_q <= v32_resume_new_sp_w;
                end
                host_v32_resume_q     <= 1'b1;
                host_v32_resume_pid_q <= v32_resume_pack_id_w;
                pc_q                  <= v32_resume_next_pc_w;
                ibuf_inval_q          <= 1'b1;
                core_retire_q         <= 1'b1;
                st_q                  <= CORE_FETCH;
              end else begin
                host_rsv_clr_q        <= 1'b1;
                core_trap_req_q.valid <= 1'b1;
                core_trap_req_q.epc   <= cur_pc_q;
                core_trap_req_q.cause <= v32_resume_trap_valid_w ? {56'd0, v32_resume_trap_cause_w}
                                                                 : mosaic_pkg::EXC_ILLEGAL_INSN;
                core_trap_req_q.tval  <= cur_pc_q;
                ibuf_inval_q          <= 1'b1;
                st_q                  <= CORE_FETCH;
              end
            end
          end else if (exec_amo_c) begin
            if (exec_is_guest_mem_c && be_i08_oob_w) begin
              host_rsv_clr_q                <= 1'b1;
              core_trap_req_q.valid         <= 1'b1;
              core_trap_req_q.set_oob_seen  <= 1'b1;
              core_trap_req_q.set_last_trap <= 1'b1;
              core_trap_req_q.last_trap     <= 8'd20;
              core_trap_req_q.epc           <= cur_pc_q;
              core_trap_req_q.cause         <= EXC_CHIM_OOB;
              core_trap_req_q.tval          <= rs1_val_w;
              be_done_q                     <= 1'b1;
              be_err_q                      <= 1'b1;
              ibuf_inval_q                  <= 1'b1;
              st_q                          <= CORE_FETCH;
            end else if (exec_amo_misalign_c) begin
              host_rsv_clr_q        <= 1'b1;
              core_trap_req_q.valid <= 1'b1;
              core_trap_req_q.epc   <= cur_pc_q;
              core_trap_req_q.cause <= amo_dec_w.is_lr ? mosaic_pkg::EXC_LOAD_MISALIGNED
                                                       : mosaic_pkg::EXC_STORE_MISALIGNED;
              core_trap_req_q.tval  <= exec_eff_a_c;
              if (cur_from_guest_q) begin
                be_done_q <= 1'b1;
                be_err_q  <= 1'b1;
              end
              if (cur_is_hook_uop_q) begin
                v32_hook_fault_q   <= 1'b1;
                cur_is_hook_uop_q  <= 1'b0;
                cur_hook_mlast_q   <= 1'b0;
                cur_hook_rd_bank_q <= 4'd0;
              end
              ibuf_inval_q          <= 1'b1;
              st_q                  <= CORE_FETCH;
            end else if (amo_dec_w.is_sc && !exec_sc_ok_c) begin
              host_rsv_clr_q <= 1'b1;
              if (rd_idx_c != 5'd0) begin
                rf_wb_we_q   <= 1'b1;
                rf_wb_bank_q <= cur_from_guest_q ? cur_sb_q.rd_bank : (cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0);
                rf_wb_addr_q <= rd_idx_c;
                rf_wb_data_q <= 64'd1;
              end
              if (cur_from_guest_q) begin
                be_done_q           <= 1'b1;
                core_retire_q       <= cur_sb_q.guest_commit;
                core_guest_retire_q <= cur_sb_q.guest_commit;
                st_q                <= CORE_GUEST_FE;
              end else begin
                v32_hook_uop_done_q       <= cur_is_hook_uop_q;
                v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
                cur_is_hook_uop_q         <= 1'b0;
                cur_hook_mlast_q          <= 1'b0;
                cur_hook_rd_bank_q        <= 4'd0;
                if (!(cur_is_hook_uop_q && !cur_hook_mlast_q)) begin
                  pc_q          <= cur_next_pc_q;
                  core_retire_q <= 1'b1;
                end
                st_q <= CORE_FETCH;
              end
            end else begin
              lsu_req_v_q <= 1'b1;
              st_q        <= CORE_WAIT_LSU;
            end
          end else if (exec_vset_c) begin
            host_vset_we_q <= 1'b1;
            if (rd_idx_c != 5'd0) begin
              rf_wb_we_q <= 1'b1; rf_wb_bank_q <= 4'd0; rf_wb_addr_q <= rd_idx_c; rf_wb_data_q <= {56'd0, vset_new_vl_w};
            end
            pc_q <= cur_next_pc_q; core_retire_q <= 1'b1; st_q <= CORE_FETCH;
          end else if (exec_vldst_c) begin
            if ((exec_veff_cnt_c == 5'd0) || (!rvv_dec_w.ldst_whole && (vstart_w >= {2'd0, exec_veff_cnt_c}))) begin
              host_vstart_clr_q <= 1'b1; pc_q <= cur_next_pc_q; core_retire_q <= 1'b1; st_q <= CORE_FETCH;
            end else begin
              vmem_req_v_q <= 1'b1;
              st_q         <= CORE_WAIT_LSU;
            end
          end else if (exec_vop_c) begin
            if (vpu_req_r_w) begin
              vpu_native_rd_q <= rd_idx_c;
              st_q            <= CORE_WAIT_VPU;
            end
          end else if (exec_fp_c) begin
            if (cur_fp_dec_w.is_alu) begin
              if (sca_lanes_ready_w) begin
                slow_fp_wait_ds_q <= 1'b0;
                st_q              <= CORE_WAIT_FP;
              end
            end else if (cur_fp_dec_w.is_divsqrt) begin
              if (scad_ready_w) begin
                slow_fp_wait_ds_q <= 1'b1;
                st_q              <= CORE_WAIT_FP;
              end
            end
          end else if ((!cur_from_guest_q || CHIMERA_V32_NANO_EN) && dec_ctl_q.is_ecall) begin
            host_rsv_clr_q                  <= 1'b1;
            core_trap_req_q.valid           <= 1'b1;
            core_trap_req_q.save_guest_mode <= cur_from_guest_q;
            core_trap_req_q.epc             <= cur_pc_q;
            core_trap_req_q.cause           <= !MMU_EN            ? mosaic_pkg::EXC_ECALL_M
                                             : (priv_w == PRIV_U) ? mosaic_pkg::EXC_ECALL_U
                                             : (priv_w == PRIV_S) ? mosaic_pkg::EXC_ECALL_S
                                                                  : mosaic_pkg::EXC_ECALL_M;
            core_trap_req_q.tval            <= 64'd0;
            if (cur_from_guest_q) begin
              be_done_q <= 1'b1;
              be_err_q  <= 1'b1;
            end
            if (cur_is_hook_uop_q) begin
              v32_hook_fault_q   <= 1'b1;
              cur_is_hook_uop_q  <= 1'b0;
              cur_hook_mlast_q   <= 1'b0;
              cur_hook_rd_bank_q <= 4'd0;
            end
            ibuf_inval_q                    <= 1'b1;
            st_q                            <= CORE_FETCH;
          end else if ((!cur_from_guest_q || CHIMERA_V32_NANO_EN) && dec_ctl_q.is_ebreak) begin
            host_rsv_clr_q                  <= 1'b1;
            core_trap_req_q.valid           <= 1'b1;
            core_trap_req_q.save_guest_mode <= cur_from_guest_q;
            core_trap_req_q.epc             <= cur_pc_q;
            core_trap_req_q.cause           <= mosaic_pkg::EXC_BREAKPOINT;
            core_trap_req_q.tval            <= cur_pc_q;
            if (cur_from_guest_q) begin
              be_done_q <= 1'b1;
              be_err_q  <= 1'b1;
            end
            if (cur_is_hook_uop_q) begin
              v32_hook_fault_q   <= 1'b1;
              cur_is_hook_uop_q  <= 1'b0;
              cur_hook_mlast_q   <= 1'b0;
              cur_hook_rd_bank_q <= 4'd0;
            end
            ibuf_inval_q                    <= 1'b1;
            st_q                            <= CORE_FETCH;
          end else if (!cur_from_guest_q && dec_ctl_q.is_mret) begin
            host_rsv_clr_q <= 1'b1;
            host_mret_q    <= 1'b1;
            pc_q           <= mepc_w;
            ibuf_inval_q   <= 1'b1;
            core_retire_q  <= 1'b1;
            st_q           <= CORE_FETCH;
          end else if (dec_ctl_q.is_muldiv) begin
            logic slow_div_b0_v, slow_div_ovf_v;
            slow_div_b0_v  = dec_ctl_q.md_w ? (rs2_val_w[31:0] == 32'd0) : (rs2_val_w == 64'd0);
            slow_div_ovf_v = (dec_ctl_q.md_op == mosaic_pkg::MD_DIV) &&
                             (dec_ctl_q.md_w ? ((rs1_val_w[31:0] == 32'h8000_0000) && (rs2_val_w[31:0] == 32'hFFFF_FFFF))
                                             : ((rs1_val_w == 64'h8000_0000_0000_0000) && (rs2_val_w == 64'hFFFF_FFFF_FFFF_FFFF)));
            if (!CHIMERA_V32_NANO_EN && cur_from_guest_q && !chim_op_byte_sel_w && dec_ctl_q.md_op[2] && (slow_div_b0_v || slow_div_ovf_v)) begin
              host_rsv_clr_q                <= 1'b1;
              core_trap_req_q.valid         <= 1'b1;
              core_trap_req_q.set_last_trap <= 1'b1;
              core_trap_req_q.last_trap     <= 8'd21;
              core_trap_req_q.epc           <= cur_pc_q;
              core_trap_req_q.cause         <= EXC_CHIM_UNKNOWN_OP;
              core_trap_req_q.tval          <= 64'd0;
              be_done_q                     <= 1'b1;
              be_err_q                      <= 1'b1;
              ibuf_inval_q                  <= 1'b1;
              st_q                          <= CORE_FETCH;
            end else if (md_req_r_w) begin
              st_q <= CORE_WAIT_MD;
            end
          end else if (dec_ctl_q.mem_kind != mosaic_pkg::MEM_NONE) begin
            lsu_req_v_q <= 1'b1;
            st_q        <= CORE_WAIT_LSU;
          end else if (exec_is_guest_mem_c && (dec_ctl_q.mem_kind == mosaic_pkg::MEM_NONE) && be_i08_oob_w) begin
            host_rsv_clr_q                <= 1'b1;
            core_trap_req_q.valid         <= 1'b1;
            core_trap_req_q.set_oob_seen  <= 1'b1;
            core_trap_req_q.set_last_trap <= 1'b1;
            core_trap_req_q.last_trap     <= 8'd20;
            core_trap_req_q.epc           <= cur_pc_q;
            core_trap_req_q.cause         <= EXC_CHIM_OOB;
            core_trap_req_q.tval          <= exec_rs1_add_c;
            be_done_q                     <= 1'b1;
            be_err_q                      <= 1'b1;
            ibuf_inval_q                  <= 1'b1;
            st_q                          <= CORE_FETCH;
          end else if (exec_csr_c) begin
            if (!(rf_scrub_busy_w && (dec_ctl_q.csr_addr == CSR_CHIM_LOCAL_DATA))) begin
              if (!CHIMERA_V32_NANO_EN && dec_ctl_q.csr_writes && (dec_ctl_q.csr_addr == CSR_CHIM_LOCAL_DATA)) begin
                rf_wb_we_q           <= 1'b1;
                rf_wb_host_preload_q <= 1'b1;
                rf_wb_bank_q         <= csr_loc_bank_c;
                rf_wb_addr_q         <= csr_loc_reg_c;
                rf_wb_data_q         <= csr_wdata_w;
              end else if (dec_ctl_q.reg_write && (rd_idx_c != 5'd0)) begin
                rf_wb_we_q   <= 1'b1;
                rf_wb_bank_q <= cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0;
                rf_wb_addr_q <= rd_idx_c;
                rf_wb_data_q <= csr_rdata_w;
              end
              if (satp_write_w || pmp_csr_we_w) begin
                host_rsv_clr_q <= 1'b1;
                ibuf_inval_q   <= 1'b1;
                host_satp_wr_q <= satp_write_w;
                host_pmp_wr_q  <= pmp_csr_we_w;
              end else if (dec_ctl_q.csr_writes &&
                           ((dec_ctl_q.csr_addr == CSR_CHIM_MODE) || (dec_ctl_q.csr_addr == CSR_MENVCFG))) begin
                ibuf_inval_q <= 1'b1;
              end
              v32_hook_uop_done_q       <= cur_is_hook_uop_q;
              v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
              cur_is_hook_uop_q         <= 1'b0;
              cur_hook_mlast_q          <= 1'b0;
              cur_hook_rd_bank_q        <= 4'd0;
              if (cur_is_hook_uop_q && !cur_hook_mlast_q) begin
                st_q <= CORE_FETCH;
              end else begin
                pc_q          <= cur_next_pc_q;
                core_retire_q <= 1'b1;
                st_q          <= CORE_FETCH;
              end
            end
          end else if ((!cur_from_guest_q || CHIMERA_V32_NANO_EN) && dec_ctl_q.is_fence_i) begin
            if (stb_empty_w && !stb_drain_active_w && !ic_fill_busy_w) begin
              host_rsv_clr_q <= 1'b1;
              ibuf_inval_q   <= 1'b1;
              host_fence_i_q <= 1'b1;
              if (cur_from_guest_q) begin
                be_done_q           <= 1'b1;
                core_retire_q       <= cur_sb_q.guest_commit;
                core_guest_retire_q <= cur_sb_q.guest_commit;
                st_q                <= CORE_GUEST_FE;
              end else begin
                v32_hook_uop_done_q       <= cur_is_hook_uop_q;
                v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
                cur_is_hook_uop_q         <= 1'b0;
                cur_hook_mlast_q          <= 1'b0;
                cur_hook_rd_bank_q        <= 4'd0;
                if (!(cur_is_hook_uop_q && !cur_hook_mlast_q)) begin
                  pc_q          <= cur_next_pc_q;
                  core_retire_q <= 1'b1;
                end
                st_q <= CORE_FETCH;
              end
            end
          end else if ((!cur_from_guest_q || CHIMERA_V32_NANO_EN) && dec_ctl_q.is_miscmem) begin
            if (stb_empty_w && !stb_drain_active_w) begin
              host_rsv_clr_q <= 1'b1;
              if (cur_from_guest_q) begin
                be_done_q           <= 1'b1;
                core_retire_q       <= cur_sb_q.guest_commit;
                core_guest_retire_q <= cur_sb_q.guest_commit;
                st_q                <= CORE_GUEST_FE;
              end else begin
                v32_hook_uop_done_q       <= cur_is_hook_uop_q;
                v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
                cur_is_hook_uop_q         <= 1'b0;
                cur_hook_mlast_q          <= 1'b0;
                cur_hook_rd_bank_q        <= 4'd0;
                if (!(cur_is_hook_uop_q && !cur_hook_mlast_q)) begin
                  pc_q          <= cur_next_pc_q;
                  core_retire_q <= 1'b1;
                end
                st_q <= CORE_FETCH;
              end
            end
          end else begin
            st_q <= CORE_EXEC_WB;
          end
`else
          logic exec_wfi_v, exec_sret_v, exec_sfence_v, exec_amo_v, exec_vset_v, exec_vldst_v, exec_vop_v, exec_fp_v, exec_csr_v;
          logic exec_illegal_v;
          logic [63:0]  exec_eff_a_v;
          logic [2:0]   exec_off3_v;
          logic [15:0]  exec_m16_v;
          exec_wfi_v    = !cur_from_guest_q && !cur_is_rvc_q && (cur_ir_q == INSN_WFI);
          exec_sret_v   = MMU_EN && !cur_from_guest_q && !cur_is_rvc_q && (cur_ir_q == INSN_SRET);
          exec_sfence_v = MMU_EN && !cur_from_guest_q && !cur_is_rvc_q &&
                          (cur_ir_q[31:25] == 7'b0001001) && (cur_ir_q[14:12] == 3'b000) &&
                          (cur_ir_q[11:7]  == 5'd0)       && (cur_ir_q[6:0]   == mosaic_pkg::OP_SYSTEM);
          exec_amo_v    = (!cur_from_guest_q || CHIMERA_V32_NANO_EN) && amo_dec_w.valid;
          exec_vset_v   = !cur_from_guest_q && rvv_dec_w.is_vset;
          exec_vldst_v  = !cur_from_guest_q && rvv_dec_w.is_ldst;
          exec_vop_v    = !cur_from_guest_q && rvv_dec_w.is_op;
          exec_fp_v     = (!cur_from_guest_q || CHIMERA_V32_NANO_EN) && cur_fp_dec_w.is_fp_insn;
          exec_csr_v    = !cur_from_guest_q && (dec_ctl_q.csr_reads || dec_ctl_q.csr_writes);
          exec_eff_a_v  = exec_is_guest_mem_c ? be_i08_host_adr_w
                        : exec_amo_v          ? rs1_val_w
                        : (rs1_val_w + (cur_from_guest_q && cur_sb_q.imm_override ? cur_sb_q.imm_val : dec_ctl_q.imm));
          exec_off3_v   = exec_eff_a_v[2:0];
          exec_m16_v    = size_to_wstrb16(exec_amo_v ? amo_dec_w.size : dec_ctl_q.mem_size, exec_off3_v);
          exec_illegal_v =
            (exec_wfi_v    && MMU_EN && (priv_w != PRIV_M) && mstatus_tw_w) ||
            (exec_sret_v   && ((priv_w == PRIV_U) || ((priv_w == PRIV_S) && mstatus_tsr_w))) ||
            (exec_sfence_v && ((priv_w == PRIV_U) || ((priv_w == PRIV_S) && mstatus_tvm_w))) ||
            (!cur_from_guest_q && dec_ctl_q.is_mret && MMU_EN && (priv_w != PRIV_M)) ||
            (exec_vset_v   && !mstatus_vs_on_w) ||
            (exec_vldst_v  && (!mstatus_vs_on_w || (vtype_w[63] && !rvv_dec_w.ldst_whole))) ||
            (exec_vop_v    && (!mstatus_vs_on_w ||
                               (rvv_dec_w.is_fp && (rvv_dec_w.form == 2'd1) && !mstatus_fs_on_w) ||
                               (vtype_w[63] && !(cur_ir_q[31:26] == 6'b100111 && cur_ir_q[14:12] == 3'b011)))) ||
            (exec_fp_v     && (!mstatus_fs_on_w || !cur_fp_dec_w.valid || cur_fp_dec_w.is_load || cur_fp_dec_w.is_store)) ||
            (!exec_wfi_v && !exec_sret_v && !exec_sfence_v && !exec_chim_resume_c && !exec_amo_v && !exec_vset_v && !exec_vldst_v && !exec_vop_v && !exec_fp_v &&
             (!dec_ctl_q.valid || (exec_csr_v && !csr_legal_w)));

          if (exec_illegal_v) begin
            host_rsv_clr_q        <= 1'b1;
            core_trap_req_q.valid <= 1'b1;
            core_trap_req_q.epc   <= cur_pc_q;
            core_trap_req_q.cause <= mosaic_pkg::EXC_ILLEGAL_INSN;
            core_trap_req_q.tval  <= {32'd0, cur_ir_q};
            if (cur_from_guest_q) begin
              be_done_q <= 1'b1;
              be_err_q  <= 1'b1;
            end
            if (cur_is_hook_uop_q) begin
              v32_hook_fault_q   <= 1'b1;
              cur_is_hook_uop_q  <= 1'b0;
              cur_hook_mlast_q   <= 1'b0;
              cur_hook_rd_bank_q <= 4'd0;
            end
`ifndef GOWIN_FPGA_FIT
            pc_q                  <= calc_trap_vec(mosaic_pkg::EXC_ILLEGAL_INSN, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
            ibuf_inval_q          <= 1'b1;
            st_q                  <= CORE_FETCH;
          end else if (exec_wfi_v) begin
            wfi_halt_q    <= !irq_pending_w;
            pc_q          <= cur_next_pc_q;
            core_retire_q <= 1'b1;
            st_q          <= CORE_FETCH;
          end else if (exec_sret_v) begin
            host_rsv_clr_q <= 1'b1;
            host_sret_q    <= 1'b1;
            pc_q           <= {sepc_w[63:1], 1'b0};
            ibuf_inval_q   <= 1'b1;
            core_retire_q  <= 1'b1;
            st_q           <= CORE_FETCH;
          end else if (exec_sfence_v) begin
            // Drain Posted STB & I-Cache fill before flushing TLB + micro-ITLB + IBUF!
            if (stb_empty_w && !stb_drain_active_w && !ic_fill_busy_w) begin
              host_rsv_clr_q    <= 1'b1;
              host_sfence_q     <= 1'b1;
              sfence_va_q       <= rs1_val_w;
              sfence_has_va_q   <= (cur_ir_q[19:15] != 5'd0);
              sfence_asid_q     <= rs2_val_w[15:0];
              sfence_has_asid_q <= (cur_ir_q[24:20] != 5'd0);
              ibuf_inval_q      <= 1'b1;
              v32_hook_uop_done_q       <= cur_is_hook_uop_q;
              v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
              cur_is_hook_uop_q         <= 1'b0;
              cur_hook_mlast_q          <= 1'b0;
              cur_hook_rd_bank_q        <= 4'd0;
              if (cur_is_hook_uop_q && !cur_hook_mlast_q) begin
                st_q <= CORE_FETCH;
              end else begin
                pc_q          <= cur_next_pc_q;
                core_retire_q <= 1'b1;
                st_q          <= CORE_FETCH;
              end
            end
          end else if (exec_chim_resume_c) begin
            if (!rf_scrub_busy_w) begin
              if (v32_resume_fire_w && !v32_resume_trap_valid_w &&
                  ((priv_w == PRIV_M) || chim_bailout_active_w)) begin
                if (v32_eff_sp_reg_w != 5'd0) begin
                  rf_wb_we_q   <= 1'b1;
                  rf_wb_bank_q <= 4'd0;
                  rf_wb_addr_q <= v32_eff_sp_reg_w;
                  rf_wb_data_q <= v32_resume_new_sp_w;
                end
                host_v32_resume_q     <= 1'b1;
                host_v32_resume_pid_q <= v32_resume_pack_id_w;
                pc_q                  <= v32_resume_next_pc_w;
                ibuf_inval_q          <= 1'b1;
                core_retire_q         <= 1'b1;
                st_q                  <= CORE_FETCH;
              end else begin
                logic [63:0] res_cause_v;
                res_cause_v           = v32_resume_trap_valid_w ? {56'd0, v32_resume_trap_cause_w}
                                                                : mosaic_pkg::EXC_ILLEGAL_INSN;
                host_rsv_clr_q        <= 1'b1;
                core_trap_req_q.valid <= 1'b1;
                core_trap_req_q.epc   <= cur_pc_q;
                core_trap_req_q.cause <= res_cause_v;
                core_trap_req_q.tval  <= cur_pc_q;
                pc_q                  <= calc_trap_vec(res_cause_v, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
                ibuf_inval_q          <= 1'b1;
                st_q                  <= CORE_FETCH;
              end
            end
          end else if (exec_amo_v) begin
            // [A0-P0-04]: Strict I08 bounds + natural-alignment traps on LR/SC/AMO/AMOCAS BEFORE any bus/RF side effect!
            logic amo_misalign_v;
            amo_misalign_v = ((amo_dec_w.size == 3'b001) &&  exec_eff_a_v[0])    ||
                             ((amo_dec_w.size == 3'b010) && |exec_eff_a_v[1:0])  ||
                             ((amo_dec_w.size == 3'b011) && |exec_eff_a_v[2:0])  ||
                             ((amo_dec_w.size == 3'b100) && |exec_eff_a_v[3:0]);
            if (exec_is_guest_mem_c && be_i08_oob_w) begin
              host_rsv_clr_q                <= 1'b1;
              core_trap_req_q.valid         <= 1'b1;
              core_trap_req_q.set_oob_seen  <= 1'b1;
              core_trap_req_q.set_last_trap <= 1'b1;
              core_trap_req_q.last_trap     <= 8'd20;
              core_trap_req_q.epc           <= cur_pc_q;
              core_trap_req_q.cause         <= EXC_CHIM_OOB;
              core_trap_req_q.tval          <= rs1_val_w;
              be_done_q                     <= 1'b1;
              be_err_q                      <= 1'b1;
              pc_q                          <= calc_trap_vec(EXC_CHIM_OOB, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
              ibuf_inval_q                  <= 1'b1;
              st_q                          <= CORE_FETCH;
            end else if (amo_misalign_v) begin
              logic [63:0] amo_mis_cause_v;
              amo_mis_cause_v       = amo_dec_w.is_lr ? mosaic_pkg::EXC_LOAD_MISALIGNED
                                                      : mosaic_pkg::EXC_STORE_MISALIGNED;
              host_rsv_clr_q        <= 1'b1;
              core_trap_req_q.valid <= 1'b1;
              core_trap_req_q.epc   <= cur_pc_q;
              core_trap_req_q.cause <= amo_mis_cause_v;
              core_trap_req_q.tval  <= exec_eff_a_v;
              if (cur_from_guest_q) begin
                be_done_q <= 1'b1;
                be_err_q  <= 1'b1;
              end
              if (cur_is_hook_uop_q) begin
                v32_hook_fault_q   <= 1'b1;
                cur_is_hook_uop_q  <= 1'b0;
                cur_hook_mlast_q   <= 1'b0;
                cur_hook_rd_bank_q <= 4'd0;
              end
              pc_q                  <= calc_trap_vec(amo_mis_cause_v, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
              ibuf_inval_q          <= 1'b1;
              st_q                  <= CORE_FETCH;
            end else if (amo_dec_w.is_lr) begin
              lsu_req_q.valid     <= 1'b1;
              lsu_req_q.we        <= 1'b0;
              lsu_req_q.is_lr     <= 1'b1;
              lsu_req_q.is_sc     <= 1'b0;
              lsu_req_q.is_amo    <= 1'b0;
              lsu_req_q.is_cas    <= 1'b0;
              lsu_req_q.is_casq   <= 1'b0;
              lsu_req_q.is_split  <= 1'b0;
              lsu_req_q.zext32    <= cur_from_guest_q && cur_sb_q.zext32;
              lsu_req_q.i08_oob   <= 1'b0;
              lsu_req_q.adr       <= exec_eff_a_v;
              lsu_req_q.size      <= amo_dec_w.size;
              lsu_req_q.is_signed <= 1'b1;
              lsu_req_q.sel       <= 8'hFF;
              lsu_req_q.orig_off  <= exec_eff_a_v[2:0];
              lsu_req_q.rd_bank   <= cur_from_guest_q ? cur_sb_q.rd_bank : (cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0);
              lsu_req_q.rd        <= rd_idx_c;
              st_q                <= CORE_WAIT_LSU;
            end else if (amo_dec_w.is_sc) begin
              if (rsv_valid_w && (rsv_addr_w == exec_eff_a_v[63:2]) &&
                  (rsv_is_dword_w == (amo_dec_w.size == 3'b011))) begin
                lsu_req_q.valid    <= 1'b1;
                lsu_req_q.we       <= 1'b1;
                lsu_req_q.is_lr    <= 1'b0;
                lsu_req_q.is_sc    <= 1'b1;
                lsu_req_q.is_amo   <= 1'b0;
                lsu_req_q.is_cas   <= 1'b0;
                lsu_req_q.is_casq  <= 1'b0;
                lsu_req_q.is_split <= 1'b0;
                lsu_req_q.zext32   <= cur_from_guest_q && cur_sb_q.zext32;
                lsu_req_q.i08_oob  <= 1'b0;
                lsu_req_q.adr      <= exec_eff_a_v;
                lsu_req_q.size     <= amo_dec_w.size;
                lsu_req_q.sel      <= exec_m16_v[7:0];
                lsu_req_q.wdat     <= rs2_val_w;
                lsu_req_q.rd_bank  <= cur_from_guest_q ? cur_sb_q.rd_bank : (cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0);
                lsu_req_q.rd       <= rd_idx_c;
                st_q               <= CORE_WAIT_LSU;
              end else begin
                host_rsv_clr_q <= 1'b1;
                if (rd_idx_c != 5'd0) begin
                  rf_wb_we_q   <= 1'b1;
                  rf_wb_bank_q <= cur_from_guest_q ? cur_sb_q.rd_bank : (cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0);
                  rf_wb_addr_q <= rd_idx_c;
                  rf_wb_data_q <= 64'd1;
                end
                if (cur_from_guest_q) begin
                  be_done_q           <= 1'b1;
                  be_res_q            <= 64'd1;
                  core_retire_q       <= cur_sb_q.guest_commit;
                  core_guest_retire_q <= cur_sb_q.guest_commit;
                  st_q                <= CORE_GUEST_FE;
                end else begin
                  v32_hook_uop_done_q       <= cur_is_hook_uop_q;
                  v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
                  cur_is_hook_uop_q         <= 1'b0;
                  cur_hook_mlast_q          <= 1'b0;
                  cur_hook_rd_bank_q        <= 4'd0;
                  if (!(cur_is_hook_uop_q && !cur_hook_mlast_q)) begin
                    pc_q          <= cur_next_pc_q;
                    core_retire_q <= 1'b1;
                  end
                  st_q <= CORE_FETCH;
                end
              end
            end else begin
              lsu_req_q.valid       <= 1'b1;
              lsu_req_q.we          <= 1'b0;
              lsu_req_q.is_lr       <= 1'b0;
              lsu_req_q.is_sc       <= 1'b0;
              lsu_req_q.is_amo      <= 1'b1;
              lsu_req_q.is_cas      <= amo_dec_w.is_cas;
              lsu_req_q.is_casq     <= (amo_dec_w.size == 3'b100);
              lsu_req_q.is_split    <= 1'b0;
              lsu_req_q.zext32      <= cur_from_guest_q && cur_sb_q.zext32;
              lsu_req_q.i08_oob     <= 1'b0;
              lsu_req_q.adr         <= exec_eff_a_v;
              lsu_req_q.size        <= amo_dec_w.size;
              lsu_req_q.sel         <= exec_m16_v[7:0];
              lsu_req_q.rd_bank     <= cur_from_guest_q ? cur_sb_q.rd_bank : (cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0);
              lsu_req_q.rd          <= rd_idx_c;
              lsu_req_q.amo_op      <= amo_dec_w.op;
              lsu_req_q.amo_operand <= rs2_val_w;
              st_q                  <= CORE_WAIT_LSU;
            end
          end else if (exec_vset_v) begin
            host_vset_we_q    <= 1'b1;
            host_vset_vtype_q <= vset_new_vtype_w;
            host_vset_vl_q    <= vset_new_vl_w;
            if (rd_idx_c != 5'd0) begin
              rf_wb_we_q <= 1'b1; rf_wb_bank_q <= 4'd0; rf_wb_addr_q <= rd_idx_c; rf_wb_data_q <= {56'd0, vset_new_vl_w};
            end
            pc_q <= cur_next_pc_q; core_retire_q <= 1'b1; st_q <= CORE_FETCH;
          end else if (exec_vldst_v) begin
            logic [4:0] nelems_v, eff_cnt_v;
            logic       fast128_v;
            nelems_v  = (rvv_dec_w.ldst_eew == 2'd0) ? 5'd16
                      : (rvv_dec_w.ldst_eew == 2'd1) ? 5'd8
                      : (rvv_dec_w.ldst_eew == 2'd2) ? 5'd4 : 5'd2;
            eff_cnt_v = rvv_dec_w.ldst_whole ? nelems_v : ((vl_w > {3'd0, nelems_v}) ? nelems_v : vl_w[4:0]);
            fast128_v = !rvv_dec_w.ldst_strided && !(!cur_ir_q[25] && !rvv_dec_w.ldst_whole) &&
                        (vstart_w == 7'd0) && (eff_cnt_v == nelems_v) && (rs1_val_w[2:0] == 3'b000);
            if ((eff_cnt_v == 5'd0) || (!rvv_dec_w.ldst_whole && (vstart_w >= {2'd0, eff_cnt_v}))) begin
              host_vstart_clr_q <= 1'b1; pc_q <= cur_next_pc_q; core_retire_q <= 1'b1; st_q <= CORE_FETCH;
            end else begin
              vmem_req_q.valid      <= 1'b1;
              vmem_req_q.we         <= rvv_dec_w.ldst_we;
              vmem_req_q.fast128    <= fast128_v;
              vmem_req_q.mask_en    <= !cur_ir_q[25] && !rvv_dec_w.ldst_whole;
              vmem_req_q.guest_wrap <= 1'b0;
              vmem_req_q.guest_chk2 <= 1'b0;
              vmem_req_q.i08_oob    <= 1'b0;
              vmem_req_q.eew        <= rvv_dec_w.ldst_eew;
              vmem_req_q.vreg       <= cur_ir_q[11:7];
              vmem_req_q.addr       <= rs1_val_w;
              vmem_req_q.stride     <= rvv_dec_w.ldst_strided ? rs2_val_w : (64'd1 << rvv_dec_w.ldst_eew);
              vmem_req_q.cnt        <= fast128_v ? 5'd2 : eff_cnt_v;
              vmem_req_q.vstart     <= rvv_dec_w.ldst_whole ? 5'd0 : vstart_w[4:0];
              st_q                  <= CORE_WAIT_LSU;
            end
          end else if (exec_vop_v) begin
            if (vpu_req_r_w) begin
              vpu_native_rd_q <= rd_idx_c;
              st_q            <= CORE_WAIT_VPU;
            end
          end else if (exec_fp_v) begin
            if (cur_fp_dec_w.is_alu) begin
              if (sca_lanes_ready_w) begin
                slow_fp_wait_ds_q <= 1'b0;
                st_q              <= CORE_WAIT_FP;
              end
            end else if (cur_fp_dec_w.is_divsqrt) begin
              if (scad_ready_w) begin
                slow_fp_wait_ds_q <= 1'b1;
                st_q              <= CORE_WAIT_FP;
              end
            end
          end else if ((!cur_from_guest_q || CHIMERA_V32_NANO_EN) && dec_ctl_q.is_ecall) begin
            logic [63:0] ecall_cause_v;
            ecall_cause_v                   = !MMU_EN            ? mosaic_pkg::EXC_ECALL_M
                                            : (priv_w == PRIV_U) ? mosaic_pkg::EXC_ECALL_U
                                            : (priv_w == PRIV_S) ? mosaic_pkg::EXC_ECALL_S
                                                                 : mosaic_pkg::EXC_ECALL_M;
            host_rsv_clr_q                  <= 1'b1;
            core_trap_req_q.valid           <= 1'b1;
            core_trap_req_q.save_guest_mode <= cur_from_guest_q;
            core_trap_req_q.epc             <= cur_pc_q;
            core_trap_req_q.cause           <= ecall_cause_v;
            core_trap_req_q.tval            <= 64'd0;
            if (cur_from_guest_q) begin
              be_done_q <= 1'b1;
              be_err_q  <= 1'b1;
            end
            if (cur_is_hook_uop_q) begin
              v32_hook_fault_q   <= 1'b1;
              cur_is_hook_uop_q  <= 1'b0;
              cur_hook_mlast_q   <= 1'b0;
              cur_hook_rd_bank_q <= 4'd0;
            end
            pc_q                            <= calc_trap_vec(ecall_cause_v, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
            ibuf_inval_q                    <= 1'b1;
            st_q                            <= CORE_FETCH;
          end else if ((!cur_from_guest_q || CHIMERA_V32_NANO_EN) && dec_ctl_q.is_ebreak) begin
            host_rsv_clr_q                  <= 1'b1;
            core_trap_req_q.valid           <= 1'b1;
            core_trap_req_q.save_guest_mode <= cur_from_guest_q;
            core_trap_req_q.epc             <= cur_pc_q;
            core_trap_req_q.cause           <= mosaic_pkg::EXC_BREAKPOINT;
            core_trap_req_q.tval            <= cur_pc_q;
            if (cur_from_guest_q) begin
              be_done_q <= 1'b1;
              be_err_q  <= 1'b1;
            end
            if (cur_is_hook_uop_q) begin
              v32_hook_fault_q   <= 1'b1;
              cur_is_hook_uop_q  <= 1'b0;
              cur_hook_mlast_q   <= 1'b0;
              cur_hook_rd_bank_q <= 4'd0;
            end
            pc_q                            <= calc_trap_vec(mosaic_pkg::EXC_BREAKPOINT, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
            ibuf_inval_q                    <= 1'b1;
            st_q                            <= CORE_FETCH;
          end else if (!cur_from_guest_q && dec_ctl_q.is_mret) begin
            host_rsv_clr_q <= 1'b1;
            host_mret_q    <= 1'b1;
            pc_q           <= mepc_w;
            ibuf_inval_q   <= 1'b1;
            core_retire_q  <= 1'b1;
            st_q           <= CORE_FETCH;
          end else if (dec_ctl_q.is_muldiv) begin
            // [A0-P1-04]: Stack-mode guest slow-path integer div-by-zero / signed div overflow trap!
            logic slow_div_b0_v, slow_div_ovf_v;
            slow_div_b0_v  = dec_ctl_q.md_w ? (rs2_val_w[31:0] == 32'd0) : (rs2_val_w == 64'd0);
            slow_div_ovf_v = (dec_ctl_q.md_op == mosaic_pkg::MD_DIV) &&
                             (dec_ctl_q.md_w ? ((rs1_val_w[31:0] == 32'h8000_0000) && (rs2_val_w[31:0] == 32'hFFFF_FFFF))
                                             : ((rs1_val_w == 64'h8000_0000_0000_0000) && (rs2_val_w == 64'hFFFF_FFFF_FFFF_FFFF)));
            if (!CHIMERA_V32_NANO_EN && cur_from_guest_q && !chim_op_byte_sel_w && dec_ctl_q.md_op[2] && (slow_div_b0_v || slow_div_ovf_v)) begin
              host_rsv_clr_q                <= 1'b1;
              core_trap_req_q.valid         <= 1'b1;
              core_trap_req_q.set_last_trap <= 1'b1;
              core_trap_req_q.last_trap     <= 8'd21;
              core_trap_req_q.epc           <= cur_pc_q;
              core_trap_req_q.cause         <= EXC_CHIM_UNKNOWN_OP;
              core_trap_req_q.tval          <= 64'd0;
              be_done_q                     <= 1'b1;
              be_err_q                      <= 1'b1;
              pc_q                          <= calc_trap_vec(EXC_CHIM_UNKNOWN_OP, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
              ibuf_inval_q                  <= 1'b1;
              st_q                          <= CORE_FETCH;
            end else if (md_req_r_w) begin
              st_q <= CORE_WAIT_MD;
            end
          end else if (dec_ctl_q.mem_kind != mosaic_pkg::MEM_NONE) begin
            lsu_req_q.valid     <= 1'b1;
            lsu_req_q.we        <= (dec_ctl_q.mem_kind == mosaic_pkg::MEM_STORE);
            lsu_req_q.is_lr     <= 1'b0;
            lsu_req_q.is_sc     <= 1'b0;
            lsu_req_q.is_amo    <= 1'b0;
            lsu_req_q.is_cas    <= 1'b0;
            lsu_req_q.is_casq   <= 1'b0;
            lsu_req_q.is_split  <= ({1'b0, exec_off3_v} + size_to_bytes(dec_ctl_q.mem_size)) > 4'd8;
            lsu_req_q.zext32    <= cur_from_guest_q && cur_sb_q.zext32;
            lsu_req_q.i08_oob   <= exec_is_guest_mem_c && be_i08_oob_w;
            lsu_req_q.i08_tval  <= rs1_val_w + {32'd0, cur_sb_q.imm_val[31:0]};
            lsu_req_q.adr       <= exec_eff_a_v;
            lsu_req_q.wdat      <= rs2_val_w;
            lsu_req_q.sel       <= exec_m16_v[7:0];
            lsu_req_q.sel_hi    <= exec_m16_v[15:8];
            lsu_req_q.size      <= dec_ctl_q.mem_size;
            lsu_req_q.is_signed <= dec_ctl_q.mem_signed;
            lsu_req_q.orig_off  <= exec_off3_v;
            lsu_req_q.rd_bank   <= cur_from_guest_q ? cur_sb_q.rd_bank : (cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0);
            lsu_req_q.rd        <= rd_idx_c;
            st_q                <= CORE_WAIT_LSU;
          end else if (exec_is_guest_mem_c && (dec_ctl_q.mem_kind == mosaic_pkg::MEM_NONE) && be_i08_oob_w) begin
            // [R3-A0-P3-01]: Slow-path CORE_EXEC I08 trap for check-only `is_linmem` uops (`BSRAM_UOC_EN=0` parity!)
            host_rsv_clr_q                <= 1'b1;
            core_trap_req_q.valid         <= 1'b1;
            core_trap_req_q.set_oob_seen  <= 1'b1;
            core_trap_req_q.set_last_trap <= 1'b1;
            core_trap_req_q.last_trap     <= 8'd20;
            core_trap_req_q.epc           <= cur_pc_q;
            core_trap_req_q.cause         <= EXC_CHIM_OOB;
            core_trap_req_q.tval          <= rs1_val_w + {32'd0, cur_sb_q.imm_val[31:0]};
            be_done_q                     <= 1'b1;
            be_err_q                      <= 1'b1;
            pc_q                          <= calc_trap_vec(EXC_CHIM_OOB, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
            ibuf_inval_q                  <= 1'b1;
            st_q                          <= CORE_FETCH;
          end else if (exec_csr_v) begin
            if (!(rf_scrub_busy_w && (dec_ctl_q.csr_addr == CSR_CHIM_LOCAL_DATA))) begin
              if (!CHIMERA_V32_NANO_EN && dec_ctl_q.csr_writes && (dec_ctl_q.csr_addr == CSR_CHIM_LOCAL_DATA)) begin
                rf_wb_we_q           <= 1'b1;
                rf_wb_host_preload_q <= 1'b1;
                rf_wb_bank_q         <= csr_loc_bank_c;
                rf_wb_addr_q         <= csr_loc_reg_c;
                rf_wb_data_q         <= csr_wdata_w;
              end else if (dec_ctl_q.reg_write && (rd_idx_c != 5'd0)) begin
                rf_wb_we_q   <= 1'b1;
                rf_wb_bank_q <= cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0;
                rf_wb_addr_q <= rd_idx_c;
                rf_wb_data_q <= csr_rdata_w;
              end
              if (satp_write_w || pmp_csr_we_w) begin
                host_rsv_clr_q <= 1'b1;
                ibuf_inval_q   <= 1'b1;
                host_satp_wr_q <= satp_write_w;
                host_pmp_wr_q  <= pmp_csr_we_w;
              end else if (dec_ctl_q.csr_writes &&
                           ((dec_ctl_q.csr_addr == CSR_CHIM_MODE) || (dec_ctl_q.csr_addr == CSR_MENVCFG))) begin
                ibuf_inval_q <= 1'b1;
              end
              v32_hook_uop_done_q       <= cur_is_hook_uop_q;
              v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
              cur_is_hook_uop_q         <= 1'b0;
              cur_hook_mlast_q          <= 1'b0;
              cur_hook_rd_bank_q        <= 4'd0;
              if (cur_is_hook_uop_q && !cur_hook_mlast_q) begin
                st_q <= CORE_FETCH;
              end else begin
                pc_q          <= cur_next_pc_q;
                core_retire_q <= 1'b1;
                st_q          <= CORE_FETCH;
              end
            end
          end else if ((!cur_from_guest_q || CHIMERA_V32_NANO_EN) && dec_ctl_q.is_fence_i) begin
            // [A0-P1-02]: Drain STB & active I-Cache refill BEFORE pulsing host_fence_i_q!
            if (stb_empty_w && !stb_drain_active_w && !ic_fill_busy_w) begin
              host_rsv_clr_q <= 1'b1;
              ibuf_inval_q   <= 1'b1;
              host_fence_i_q <= 1'b1;
              if (cur_from_guest_q) begin
                be_done_q           <= 1'b1;
                core_retire_q       <= cur_sb_q.guest_commit;
                core_guest_retire_q <= cur_sb_q.guest_commit;
                st_q                <= CORE_GUEST_FE;
              end else begin
                v32_hook_uop_done_q       <= cur_is_hook_uop_q;
                v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
                cur_is_hook_uop_q         <= 1'b0;
                cur_hook_mlast_q          <= 1'b0;
                cur_hook_rd_bank_q        <= 4'd0;
                if (!(cur_is_hook_uop_q && !cur_hook_mlast_q)) begin
                  pc_q          <= cur_next_pc_q;
                  core_retire_q <= 1'b1;
                end
                st_q <= CORE_FETCH;
              end
            end
          end else if ((!cur_from_guest_q || CHIMERA_V32_NANO_EN) && dec_ctl_q.is_miscmem) begin
            // FENCE: drain posted STB and clear LR/SC reservation cleanly!
            if (stb_empty_w && !stb_drain_active_w) begin
              host_rsv_clr_q <= 1'b1;
              if (cur_from_guest_q) begin
                be_done_q           <= 1'b1;
                core_retire_q       <= cur_sb_q.guest_commit;
                core_guest_retire_q <= cur_sb_q.guest_commit;
                st_q                <= CORE_GUEST_FE;
              end else begin
                v32_hook_uop_done_q       <= cur_is_hook_uop_q;
                v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
                cur_is_hook_uop_q         <= 1'b0;
                cur_hook_mlast_q          <= 1'b0;
                cur_hook_rd_bank_q        <= 4'd0;
                if (!(cur_is_hook_uop_q && !cur_hook_mlast_q)) begin
                  pc_q          <= cur_next_pc_q;
                  core_retire_q <= 1'b1;
                end
                st_q <= CORE_FETCH;
              end
            end
          end else begin
            // Capture `u_shared_alu` / `u_br_cmp` / `u_br_tgt` into EX output FFs -> retire in CORE_EXEC_WB!
            st_q <= CORE_EXEC_WB;
          end
`endif
        end

        CORE_EXEC_WB: begin
          logic [63:0] raw_res_v, fin_res_v;
          logic [3:0]  wb_bk_v;
          logic        do_wb_v;
          raw_res_v = (cur_from_guest_q && cur_sb_q.cmp_to_rd) ? {63'd0, slow_br_taken_w}
                    : dec_ctl_q.writes_link ? cur_next_pc_q : slow_alu_res_w;
          fin_res_v = (cur_from_guest_q && cur_sb_q.zext32) ? {32'd0, raw_res_v[31:0]} : raw_res_v;
          wb_bk_v   = cur_from_guest_q  ? cur_sb_q.rd_bank
                    : cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0;
          do_wb_v   = (dec_ctl_q.reg_write || (cur_from_guest_q && (cur_sb_q.cmp_to_rd || ((wb_bk_v >= 4'd2) && !dec_ctl_q.is_branch)))) &&
                      !((wb_bk_v[3:1] == 3'd0) && (rd_idx_c == 5'd0));

          if (!cur_from_guest_q && dec_ctl_q.is_fence_i) begin
            ibuf_inval_q   <= 1'b1;
            host_fence_i_q <= 1'b1;
          end
          if (do_wb_v) begin
            rf_wb_we_q   <= 1'b1;
            rf_wb_bank_q <= wb_bk_v;
            rf_wb_addr_q <= rd_idx_c;
            rf_wb_data_q <= fin_res_v;
          end

          if (cur_from_guest_q) begin
            be_done_q           <= 1'b1;
`ifndef GOWIN_FPGA_FIT
            be_res_q            <= fin_res_v;
`endif
            core_retire_q       <= cur_sb_q.guest_commit;
            core_guest_retire_q <= cur_sb_q.guest_commit;
            st_q                <= CORE_GUEST_FE;
          end else if (cur_is_hook_uop_q && !cur_hook_mlast_q) begin
            // Intermediate inline hook replacement uop: preserve pc_q & minstret!
            v32_hook_uop_done_q <= 1'b1;
            cur_is_hook_uop_q   <= 1'b0;
            cur_hook_mlast_q    <= 1'b0;
            cur_hook_rd_bank_q  <= 4'd0;
            st_q                <= CORE_FETCH;
          end else begin
            v32_hook_uop_done_q       <= cur_is_hook_uop_q;
            v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
            pc_q                      <= slow_btgt_taken_w ? slow_btgt_target_w : cur_next_pc_q;
            core_retire_q             <= 1'b1;
            cur_is_hook_uop_q         <= 1'b0;
            cur_hook_mlast_q          <= 1'b0;
            cur_hook_rd_bank_q        <= 4'd0;
            st_q                      <= CORE_FETCH;
          end
        end

        CORE_WAIT_MD: begin
          if (irq_take_w && !cur_from_guest_q && !md_res_v_w) begin
            // Preempt long iterative DIV/REM immediately (<8c!) & restart cleanly on MRET!
            md_flush_q                      <= 1'b1;
            wfi_halt_q                      <= 1'b0;
            host_rsv_clr_q                  <= 1'b1;
            v32_hook_irq_take_q             <= CHIMERA_V32_NANO_EN && cur_is_hook_uop_q;
            cur_is_hook_uop_q               <= 1'b0;
            cur_hook_mlast_q                <= 1'b0;
            cur_hook_rd_bank_q              <= 4'd0;
            core_trap_req_q.valid           <= 1'b1;
            core_trap_req_q.save_guest_mode <= 1'b1;
            core_trap_req_q.epc             <= cur_pc_q;
            core_trap_req_q.cause           <= irq_cause_w;
            core_trap_req_q.tval            <= 64'd0;
`ifndef GOWIN_FPGA_FIT
            pc_q                            <= calc_trap_vec(irq_cause_w, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
            ibuf_inval_q                    <= 1'b1;
            st_q                            <= CORE_FETCH;
          end else if (md_res_v_w) begin
            logic [63:0] md_fin_v;
            logic [3:0]  wb_bk_v;
            md_fin_v = (cur_from_guest_q && cur_sb_q.zext32) ? {32'd0, md_res_data_w[31:0]} : md_res_data_w;
            wb_bk_v  = cur_from_guest_q  ? cur_sb_q.rd_bank
                     : cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0;
            if ((dec_ctl_q.reg_write || (cur_from_guest_q && (wb_bk_v >= 4'd2))) && !((wb_bk_v[3:1] == 3'd0) && (rd_idx_c == 5'd0))) begin
              rf_wb_we_q   <= 1'b1;
              rf_wb_bank_q <= wb_bk_v;
              rf_wb_addr_q <= rd_idx_c;
              rf_wb_data_q <= md_fin_v;
            end
            if (cur_from_guest_q) begin
              be_done_q           <= 1'b1;
`ifndef GOWIN_FPGA_FIT
              be_res_q            <= md_fin_v;
`endif
              core_retire_q       <= cur_sb_q.guest_commit;
              core_guest_retire_q <= cur_sb_q.guest_commit;
              st_q                <= CORE_GUEST_FE;
            end else if (cur_is_hook_uop_q && !cur_hook_mlast_q) begin
              v32_hook_uop_done_q <= 1'b1;
              cur_is_hook_uop_q   <= 1'b0;
              cur_hook_mlast_q    <= 1'b0;
              cur_hook_rd_bank_q  <= 4'd0;
              st_q                <= CORE_FETCH;
            end else begin
              v32_hook_uop_done_q       <= cur_is_hook_uop_q;
              v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
              pc_q                      <= cur_next_pc_q;
              core_retire_q             <= 1'b1;
              cur_is_hook_uop_q         <= 1'b0;
              cur_hook_mlast_q          <= 1'b0;
              cur_hook_rd_bank_q        <= 4'd0;
              st_q                      <= CORE_FETCH;
            end
          end
        end

        CORE_WAIT_LSU: begin
          if (lsu_to_rf_w && !lsu_done_w) begin
            // [A0-P2-03]: AMOCAS.Q Beat-1 GPR writeback (`rd <= old_lo`) on single existing WB port!
            rf_wb_we_q   <= 1'b1;
            rf_wb_bank_q <= lsu_rd_bank_w;
            rf_wb_addr_q <= lsu_rd_w;
            rf_wb_data_q <= lsu_rdata_w;
          end else if (lsu_done_w) begin
            if (lsu_err_w) begin
              host_rsv_clr_q        <= 1'b1;
              core_trap_req_q.valid <= 1'b1;
              core_trap_req_q.epc   <= cur_pc_q;
              core_trap_req_q.tval  <= lsu_err_tval_w;
              if (lsu_err_is_oob_w) begin
                core_trap_req_q.set_oob_seen  <= 1'b1;
                core_trap_req_q.set_last_trap <= 1'b1;
                core_trap_req_q.last_trap     <= 8'd20;
                core_trap_req_q.cause         <= EXC_CHIM_OOB;
`ifndef GOWIN_FPGA_FIT
                pc_q                          <= calc_trap_vec(EXC_CHIM_OOB, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
              end else begin
                core_trap_req_q.save_guest_mode <= cur_from_guest_q;
                core_trap_req_q.cause           <= {60'd0, lsu_err_cause_w};
`ifndef GOWIN_FPGA_FIT
                pc_q                            <= calc_trap_vec({60'd0, lsu_err_cause_w}, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
              end
              if (cur_from_guest_q) begin
                be_done_q <= 1'b1;
                be_err_q  <= 1'b1;
              end
              if (cur_is_hook_uop_q) begin
                v32_hook_fault_q   <= 1'b1;
                cur_is_hook_uop_q  <= 1'b0;
                cur_hook_mlast_q   <= 1'b0;
                cur_hook_rd_bank_q <= 4'd0;
              end
              ibuf_inval_q <= 1'b1;
              st_q         <= CORE_FETCH;
            end else begin
              if (lsu_to_rf_w) begin
                rf_wb_we_q   <= 1'b1;
                rf_wb_bank_q <= lsu_rd_bank_w;
                rf_wb_addr_q <= lsu_rd_w;
                rf_wb_data_q <= lsu_rdata_w;
              end
              if (cur_from_guest_q) begin
                be_done_q           <= 1'b1;
`ifndef GOWIN_FPGA_FIT
                be_res_q            <= lsu_rdata_w;
`endif
                core_retire_q       <= !lsu_is_vmem_w && cur_sb_q.guest_commit;
                core_guest_retire_q <= !lsu_is_vmem_w && cur_sb_q.guest_commit;
                st_q                <= CORE_GUEST_FE;
              end else if (cur_is_hook_uop_q && !cur_hook_mlast_q) begin
                v32_hook_uop_done_q <= 1'b1;
                cur_is_hook_uop_q   <= 1'b0;
                cur_hook_mlast_q    <= 1'b0;
                cur_hook_rd_bank_q  <= 4'd0;
                st_q                <= CORE_FETCH;
              end else begin
                v32_hook_uop_done_q       <= cur_is_hook_uop_q;
                v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
                if (lsu_is_vmem_w) host_vstart_clr_q <= 1'b1;
                pc_q                      <= cur_next_pc_q;
                core_retire_q             <= 1'b1;
                cur_is_hook_uop_q         <= 1'b0;
                cur_hook_mlast_q          <= 1'b0;
                cur_hook_rd_bank_q        <= 4'd0;
                st_q                      <= CORE_FETCH;
              end
            end
          end
        end

        CORE_WAIT_VPU: begin
          if (vpu_rsp_v_w) begin
            if (vpu_rsp_ill_w || vpu_rsp_fp64_w) begin
              host_rsv_clr_q        <= 1'b1;
              core_trap_req_q.valid <= 1'b1;
              core_trap_req_q.epc   <= cur_pc_q;
              core_trap_req_q.cause <= mosaic_pkg::EXC_ILLEGAL_INSN;
              core_trap_req_q.tval  <= {32'd0, cur_ir_q};
              if (cur_is_hook_uop_q) begin
                v32_hook_fault_q   <= 1'b1;
                cur_is_hook_uop_q  <= 1'b0;
                cur_hook_mlast_q   <= 1'b0;
                cur_hook_rd_bank_q <= 4'd0;
              end
`ifndef GOWIN_FPGA_FIT
              pc_q                  <= calc_trap_vec(mosaic_pkg::EXC_ILLEGAL_INSN, priv_w, medeleg_w, mideleg_w, mtvec_w, stvec_w);
`endif
              ibuf_inval_q          <= 1'b1;
            end else begin
              host_vpu_inc_q    <= 1'b1;
              host_vpu_flags_q  <= 1'b1;
              host_vpu_fflags_q <= vpu_rsp_fflags_w;
              host_vpu_vxsat_q  <= vpu_rsp_vxsat_w;
              if (vpu_rsp_has_sca_w && (vpu_native_rd_q != 5'd0)) begin
                rf_wb_we_q <= 1'b1; rf_wb_bank_q <= 4'd0; rf_wb_addr_q <= vpu_native_rd_q; rf_wb_data_q <= vpu_rsp_sca_w;
              end
              pc_q          <= cur_next_pc_q;
              core_retire_q <= 1'b1;
            end
            st_q <= CORE_FETCH;
          end
        end

        CORE_WAIT_FP: begin
          if (!slow_fp_wait_ds_q && sca0_rsp_w.valid && !sca0_rsp_w.is_guest) begin
            if (!sca0_rsp_w.dst_fp && (sca0_rsp_w.rd != 5'd0)) begin
              rf_wb_we_q   <= 1'b1;
              rf_wb_bank_q <= cur_from_guest_q ? cur_sb_q.rd_bank : (cur_is_hook_uop_q ? cur_hook_rd_bank_q : 4'd0);
              rf_wb_addr_q <= sca0_rsp_w.rd;
              rf_wb_data_q <= sca0_rsp_w.data;
            end
            if (cur_from_guest_q) begin
              be_done_q           <= 1'b1;
`ifndef GOWIN_FPGA_FIT
              be_res_q            <= sca0_rsp_w.data;
`endif
              core_retire_q       <= cur_sb_q.guest_commit;
              core_guest_retire_q <= cur_sb_q.guest_commit;
              st_q                <= CORE_GUEST_FE;
            end else begin
              v32_hook_uop_done_q       <= cur_is_hook_uop_q;
              v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
              cur_is_hook_uop_q         <= 1'b0;
              cur_hook_mlast_q          <= 1'b0;
              cur_hook_rd_bank_q        <= 4'd0;
              if (!(cur_is_hook_uop_q && !cur_hook_mlast_q)) begin
                pc_q          <= cur_next_pc_q;
                core_retire_q <= 1'b1;
              end
              st_q <= CORE_FETCH;
            end
          end else if (slow_fp_wait_ds_q && scad_take_c) begin
            if (cur_from_guest_q) begin
              be_done_q           <= 1'b1;
              core_retire_q       <= cur_sb_q.guest_commit;
              core_guest_retire_q <= cur_sb_q.guest_commit;
              st_q                <= CORE_GUEST_FE;
            end else begin
              v32_hook_uop_done_q       <= cur_is_hook_uop_q;
              v32_hook_uop_mlast_done_q <= cur_is_hook_uop_q && cur_hook_mlast_q;
              cur_is_hook_uop_q         <= 1'b0;
              cur_hook_mlast_q          <= 1'b0;
              cur_hook_rd_bank_q        <= 4'd0;
              if (!(cur_is_hook_uop_q && !cur_hook_mlast_q)) begin
                pc_q          <= cur_next_pc_q;
                core_retire_q <= 1'b1;
              end
              st_q <= CORE_FETCH;
            end
          end
        end

        default: st_q <= CORE_FETCH;
      endcase
    end
  end

  always_comb begin : comb_mbist_dout_mux
    if (mbist_sel_q <= 6'd8) begin
      mbist_dout_o = {64'd0, if_mbist_dout_w};
    end else if (mbist_sel_q <= 6'd13) begin
      mbist_dout_o = {64'd0, l1d_mbist_dout_w};
    end else if ((mbist_sel_q[5:3] == 3'b010) && (mbist_sel_q[2:0] <= 3'd5)) begin
      mbist_dout_o = {64'd0, bpu_mbist_dout_w};
    end else if (mbist_sel_q == 6'd23) begin
      mbist_dout_o = vpu_mbist_dout_w;
    end else if (mbist_sel_q[5] && (mbist_sel_q[1:0] == 2'd3)) begin
      mbist_dout_o = lsu_mbist_dout_w;
    end else begin
      mbist_dout_o = 128'd0;
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_top_ok_w = &{1'b0, ASIC_PIPE_OPT, ibuf_refill_busy_w, lsu_busy_w, dec_ctl_q, np_dec_w,
                           dft_test_mode_i, mbist_addr_i[10:9], mb_l1d_idx_c[5:3],
                           cur_sb_q, chim_local_idx_w, nif_consume_w, id_from_guest_w,
                           ex_from_guest_w, ex_next_pc_w, wb_from_guest_w, np_mem_err_from_guest_w,
                           np_mem_err_we_w, lsu_err_we_w, immu_bare_w, dmmu_byp_pa_w,
                           obs_uitlb_valid_w, obs_uitlb_vpn_w, obs_uitlb_ppn_w, obs_uitlb_pbmt_w,
                           obs_tlb_busy_w, obs_tlb_gen_w, l1d_mbist_dout_w,
                           mem_fwd_data_w, cur_fp_dec_w, sca0_rsp_w, sca1_rsp_w, scad_rsp_w,
                           ex_fp_rs1_w, ex_fp_rs2_w, ex_fp_rs3_w,
                           ex_p1_fp_op_w, ex_p1_fp_fmt_w, ex_p1_fp_rm_w,
                           ex_p1_fp_rs1_w, ex_p1_fp_rs2_w, ex_p1_fp_rs3_w,
                           fp_p1_s2_q, fp_p1_new_mem_c, fp_p1_keep_trk_c,
                           fpr_r1a_raw_w, fpr_r1b_raw_w, fpr_r1c_raw_w,
                           v32_fp64_blocked_w, v32_ext_reg_blocked_w, v32_hook_seq_active_w,
                           chim_saved_mode_w
`ifdef GOWIN_FPGA_FIT
                           , lsu_req_d_q, vmem_req_d_q, fe_trap_req_w.cause, fe_trap_req_w.epc, core_trap_req_q.cause
`endif
                           };
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_core_top

`default_nettype wire
`endif // MCU_CORE_TOP_SV_
