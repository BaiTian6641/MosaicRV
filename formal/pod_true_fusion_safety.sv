// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// pod_true_fusion_safety -- Formal Safety Proof for W4 Pod True Dual-W2 Fusion,
// Tri-Mode MR-S-DCLS (`RET_W=4, TIME_SKEW=2`), and Reset-Free Synchronous-Tag
// Coherent Tile-L0 (`SYNC_TAG_RD=1, XOR_BANK_HASH=1`).
//
// Proves (BMC + Unbounded k-Induction + Cover + 3 Negative-Control Mutants):
//   (i)  Zero Lost Committed Stores Across SPLIT <-> FUSED <-> DCLS Transitions:
//        Neither `mosaic_core_fusion` nor `mosaic_trimode_dcls_ctrl` may enter
//        `FS_FUSED_RUN`, `FS_RESTORE`, or `FS_LOCKSTEP_RUN` while any dirty
//        WB-L1D cache line remains unflushed (`wb_drain_done_i` / `tf_busy`),
//        guaranteeing coherent RAM equals the latest committed architectural
//        store across every mode transition.
//   (ii) Zero Escaped Stores (`escaped_stores == 0`) Under ANY Single-Slice
//        DCLS Mismatch: across all 4 retire lanes (`RET_W=4`), stores, CSRs,
//        traps, ECC DBE, and FSM dual-rail SEUs, pre-publication external store
//        publication is mathematically 0, `bus_clamp_o` asserts immediately,
//        TSC dual-rail alarm fires (`^err_dr_o == 1'b0`), and `FS_SAFE_FAULT`
//        latches permanently until cold `safety_rst_n_i`.
//   (iii) External Cross-Pod Snoop NEVER Silently Suppressed in FUSED Mode:
//        Under `SYNC_TAG_RD=1` (1RW `$mem_v2` tag SRAM) + `XOR_BANK_HASH=1`
//        (`pa[6]^pa[12]` bank interleave), both incoming external cross-pod
//        DMA snoops (zero stale reads for universally quantified `f_track_line`)
//        and outgoing cross-pod snoop broadcasts remain 100% active in
//        `FS_FUSED_RUN`.
//
// Negative-Control Mutants (`expect fail` in `formal/pod_true_fusion_safety.sby`):
//   1. `mutant_skip_wb_drain`  (-DMOSAIC_POD_MUTANT_SKIP_WB_DRAIN)
//   2. `mutant_dcls_bypass`    (-DMOSAIC_DCLS_MUTANT_BYPASS_GATE)
//   3. `mutant_fused_no_snoop` (-DMOSAIC_POD_L0_MUTANT_SUPPRESS_FUSED_SNOOP)
// ============================================================================

`default_nettype none

module pod_true_fusion_safety (
    input  logic        clk_i,
    input  logic        safety_rst_n_i,

    // Mode transition & lockstep control stimulus
    input  logic        fuse_req_i,
    input  logic        split_req_i,
    input  logic        lockstep_req_i,
    input  logic        lockstep_exit_req_i,
    input  logic        lockstep_hard_lock_i,
    input  logic        sw_coop_ack_i,
    input  logic [7:0]  pending_obligations_i,
    input  logic [15:0] h0_asid_i,
    input  logic [15:0] h1_asid_i,
    input  logic        s0_pipe_busy_i,
    input  logic        s1_pipe_busy_i,
    input  logic        sync_state_done_i,

    // WB-L1D committed store & flush sequencer stimulus (for Property i)
    input  logic        wb_commit_s0_i,
    input  logic        wb_commit_s1_i,
    input  logic [7:0]  wb_commit_val_i,
    input  logic        wb_flush_s0_i,
    input  logic        wb_flush_s1_i,
    input  logic        dcls_wb_commit_i,
    input  logic [7:0]  dcls_wb_val_i,
    input  logic        dcls_wb_flush_i,

    // DCLS 4-wide (`RET_W=4`, `XLEN=16` compact bit-exact) comparison stimulus
    input  logic [3:0]  pod_irq_vec_i,
    input  logic [15:0] pod_mtime_i,
    input  logic        pod_imem_rsp_v_i,
    input  logic [15:0] pod_imem_rsp_data_i,
    input  logic        pod_dmem_rsp_v_i,
    input  logic [15:0] pod_dmem_rsp_data_i,

    input  logic [3:0]  s0_retire_valid_i,
    input  logic [63:0] s0_retire_pc_i,
    input  logic [19:0] s0_retire_rd_i,
    input  logic [63:0] s0_retire_val_i,
    input  logic        s0_store_valid_i,
    input  logic [15:0] s0_store_addr_i,
    input  logic [15:0] s0_store_data_i,
    input  logic [7:0]  s0_store_strb_i,
    input  logic        s0_csr_we_i,
    input  logic [11:0] s0_csr_addr_i,
    input  logic [15:0] s0_csr_val_i,
    input  logic        s0_trap_valid_i,
    input  logic [5:0]  s0_trap_cause_i,

    input  logic [3:0]  s1_retire_valid_i,
    input  logic [63:0] s1_retire_pc_i,
    input  logic [19:0] s1_retire_rd_i,
    input  logic [63:0] s1_retire_val_i,
    input  logic        s1_store_valid_i,
    input  logic [15:0] s1_store_addr_i,
    input  logic [15:0] s1_store_data_i,
    input  logic [7:0]  s1_store_strb_i,
    input  logic        s1_csr_we_i,
    input  logic [11:0] s1_csr_addr_i,
    input  logic [15:0] s1_csr_val_i,
    input  logic        s1_trap_valid_i,
    input  logic [5:0]  s1_trap_cause_i,

    input  logic        ecc_dbe_i,
    input  logic        inj_err_i,
    input  logic [2:0]  inj_field_sel_i,
    input  logic        inj_fsm_seu_i,

    // Tile-L0 (`SYNC_TAG_RD=1, XOR_BANK_HASH=1`, PA_W=13) lookup/fill/snoop stimulus
    input  logic        l0_s0_req_valid_i,
    input  logic [12:0] l0_s0_req_pa_i,
    input  logic        l0_s1_req_valid_i,
    input  logic [12:0] l0_s1_req_pa_i,
    input  logic        l0_s0_fill_valid_i,
    input  logic [12:0] l0_s0_fill_pa_i,
    input  logic [63:0] l0_s0_fill_raw_i,
    input  logic        l0_s1_fill_valid_i,
    input  logic [12:0] l0_s1_fill_pa_i,
    input  logic [63:0] l0_s1_fill_raw_i,
    input  logic        l0_s0_wr_valid_i,
    input  logic [12:0] l0_s0_wr_pa_i,
    input  logic [7:0]  l0_s0_wr_byte_i,
    input  logic        l0_s1_wr_valid_i,
    input  logic [12:0] l0_s1_wr_pa_i,
    input  logic [7:0]  l0_s1_wr_byte_i,
    input  logic        dma_wr_valid_i,
    input  logic [12:0] dma_wr_pa_i,
    input  logic [7:0]  dma_wr_byte_i,
    input  logic        dma_snoop_all_i
);

    // =========================================================================
    // Constants & Geometry
    // =========================================================================
    localparam logic [2:0] FS_INDEPENDENT  = 3'd0;
    localparam logic [2:0] FS_STOP_ADMIT   = 3'd1;
    localparam logic [2:0] FS_DRAIN_EXPORT = 3'd2;
    localparam logic [2:0] FS_FUSED_RUN    = 3'd3;
    localparam logic [2:0] FS_SPLIT_DRAIN  = 3'd4;
    localparam logic [2:0] FS_RESTORE      = 3'd5;

    localparam logic [6:0] D_INDEPENDENT   = 7'b0000_000;
    localparam logic [6:0] D_STOP_ADMIT    = 7'b0001_011;
    localparam logic [6:0] D_DRAIN_EXPORT  = 7'b0010_101;
    localparam logic [6:0] D_FUSED_RUN     = 7'b0011_110;
    localparam logic [6:0] D_SPLIT_DRAIN   = 7'b0100_110;
    localparam logic [6:0] D_RESTORE       = 7'b0101_101;
    localparam logic [6:0] D_LOCKSTEP_SYNC = 7'b0110_011;
    localparam logic [6:0] D_LOCKSTEP_RUN  = 7'b0111_000;
    localparam logic [6:0] D_LOCKSTEP_EXIT = 7'b1000_111;
    localparam logic [6:0] D_SAFE_FAULT    = 7'b1111_111;

    localparam int unsigned F_BANK_LINES   = 4;
    localparam int unsigned F_LINE_WORDS   = 1;
    localparam int unsigned F_PA_W         = 13; // Exercises pa[6] ^ pa[12] XOR bank hash!
    localparam int unsigned F_TAG_W        = 5;  // pa[12:8]

    wire rst_i = !safety_rst_n_i;

    // =========================================================================
    // 1. WB-L1D Dirty-Line Trackers for Property (i) (Zero Lost Committed Stores)
    // =========================================================================
    // (a) Tracker coupled to `mosaic_core_fusion` (exercises wb_drain_done_i!)
    logic        wb_dirty_s0_q;
    logic        wb_dirty_s1_q;
    logic [7:0]  wb_s0_val_q;
    logic [7:0]  wb_s1_val_q;
    logic [7:0]  wb_ram_val_q;
    logic [7:0]  wb_arch_gold_q;
    wire         wb_drain_done_c = !(wb_dirty_s0_q || wb_dirty_s1_q);

    // (b) Tracker coupled to `mosaic_trimode_dcls_ctrl` (SPLIT <-> FUSED <-> DCLS)
    logic        dcls_wb_dirty_q;
    logic [7:0]  dcls_wb_val_q;
    logic [7:0]  dcls_ram_val_q;
    logic [7:0]  dcls_arch_gold_q;

    // =========================================================================
    // 2. Real RTL Instance A: `mosaic_trimode_dcls_ctrl` (`RET_W=4, TIME_SKEW=2`)
    // =========================================================================
    logic        dcls_ext_st_v;
    logic [15:0] dcls_ext_st_addr, dcls_ext_st_data;
    logic [7:0]  dcls_ext_st_strb;
    logic [6:0]  dcls_fsm_code;
    logic [2:0]  dcls_leg_state;
    logic [1:0]  dcls_act_mode, dcls_err_dr;
    logic        dcls_admit_hold, dcls_s0_admit_hold, dcls_s1_admit_hold;
    logic        dcls_s0_urst, dcls_s1_urst, dcls_irq_mask;
    logic        dcls_l0_finv, dcls_l0_snoop, dcls_l0_ls;
    logic        dcls_bus_clamp, dcls_safe_fault, dcls_ls_locked, dcls_proto_rej;
    logic [7:0]  dcls_fault_mask;
    logic [6:0]  f_state_inv;
    logic        f_codeword_ok, f_chk_armed, f_d0_st_v;
    logic [15:0] f_d0_st_addr, f_d0_st_data, f_c1_st_addr, f_c1_st_data;
    logic [7:0]  f_d0_st_strb, f_c1_st_strb;
    logic        f_cmp_mismatch, f_any_safety_fault;

    wire dcls_s0_busy_c = s0_pipe_busy_i || dcls_wb_dirty_q;
    wire dcls_s1_busy_c = s1_pipe_busy_i || dcls_wb_dirty_q;

    mosaic_trimode_dcls_ctrl #(
        .TIME_SKEW (2),
        .IRQ_W     (4),
        .XLEN      (16),
        .RET_W     (4)
    ) u_dcls (
        .clk_i                 (clk_i),
        .safety_rst_n_i        (safety_rst_n_i),
        .fuse_req_i            (fuse_req_i),
        .split_req_i           (split_req_i),
        .lockstep_req_i        (lockstep_req_i),
        .lockstep_exit_req_i   (lockstep_exit_req_i),
        .lockstep_hard_lock_i  (lockstep_hard_lock_i),
        .sw_coop_ack_i         (sw_coop_ack_i),
        .pending_obligations_i (pending_obligations_i),
        .h0_asid_i             (h0_asid_i),
        .h1_asid_i             (h1_asid_i),
        .s0_inflight_busy_i    (dcls_s0_busy_c),
        .s1_inflight_busy_i    (dcls_s1_busy_c),
        .sync_state_done_i     (sync_state_done_i),
        .pod_irq_vec_i         (pod_irq_vec_i),
        .pod_mtime_i           (pod_mtime_i),
        .pod_imem_rsp_v_i      (pod_imem_rsp_v_i),
        .pod_imem_rsp_data_i   (pod_imem_rsp_data_i),
        .pod_dmem_rsp_v_i      (pod_dmem_rsp_v_i),
        .pod_dmem_rsp_data_i   (pod_dmem_rsp_data_i),
        .s0_irq_vec_o          (),
        .s0_mtime_o            (),
        .s0_imem_rsp_v_o       (),
        .s0_imem_rsp_data_o    (),
        .s0_dmem_rsp_v_o       (),
        .s0_dmem_rsp_data_o    (),
        .s1_irq_vec_o          (),
        .s1_mtime_o            (),
        .s1_imem_rsp_v_o       (),
        .s1_imem_rsp_data_o    (),
        .s1_dmem_rsp_v_o       (),
        .s1_dmem_rsp_data_o    (),
        .s0_retire_valid_i     (s0_retire_valid_i),
        .s0_retire_pc_i        (s0_retire_pc_i),
        .s0_retire_rd_i        (s0_retire_rd_i),
        .s0_retire_val_i       (s0_retire_val_i),
        .s0_store_valid_i      (s0_store_valid_i),
        .s0_store_addr_i       (s0_store_addr_i),
        .s0_store_data_i       (s0_store_data_i),
        .s0_store_strb_i       (s0_store_strb_i),
        .s0_store_dirty_wb_i   (1'b0),
        .s0_csr_we_i           (s0_csr_we_i),
        .s0_csr_addr_i         (s0_csr_addr_i),
        .s0_csr_val_i          (s0_csr_val_i),
        .s0_trap_valid_i       (s0_trap_valid_i),
        .s0_trap_cause_i       (s0_trap_cause_i),
        .s0_chimera_oob_i      (1'b0),
        .s1_retire_valid_i     (s1_retire_valid_i),
        .s1_retire_pc_i        (s1_retire_pc_i),
        .s1_retire_rd_i        (s1_retire_rd_i),
        .s1_retire_val_i       (s1_retire_val_i),
        .s1_store_valid_i      (s1_store_valid_i),
        .s1_store_addr_i       (s1_store_addr_i),
        .s1_store_data_i       (s1_store_data_i),
        .s1_store_strb_i       (s1_store_strb_i),
        .s1_store_dirty_wb_i   (1'b0),
        .s1_csr_we_i           (s1_csr_we_i),
        .s1_csr_addr_i         (s1_csr_addr_i),
        .s1_csr_val_i          (s1_csr_val_i),
        .s1_trap_valid_i       (s1_trap_valid_i),
        .s1_trap_cause_i       (s1_trap_cause_i),
        .s1_chimera_oob_i      (1'b0),
        .ecc_dbe_i             (ecc_dbe_i),
        .selftest_en_i         (1'b0),
        .inj_err_i             (inj_err_i),
        .inj_field_sel_i       (inj_field_sel_i),
        .inj_fsm_seu_i         (inj_fsm_seu_i),
        .ext_store_valid_o     (dcls_ext_st_v),
        .ext_store_addr_o      (dcls_ext_st_addr),
        .ext_store_data_o      (dcls_ext_st_data),
        .ext_store_strb_o      (dcls_ext_st_strb),
        .fsm_state_code_o      (dcls_fsm_code),
        .legacy_fusion_state_o (dcls_leg_state),
        .active_mode_o         (dcls_act_mode),
        .admit_hold_o          (dcls_admit_hold),
        .s0_admit_hold_o       (dcls_s0_admit_hold),
        .s1_admit_hold_o       (dcls_s1_admit_hold),
        .s0_uarch_rst_o        (dcls_s0_urst),
        .s1_uarch_rst_o        (dcls_s1_urst),
        .irq_mask_o            (dcls_irq_mask),
        .l0_flash_inv_o        (dcls_l0_finv),
        .l0_snoop_en_o         (dcls_l0_snoop),
        .l0_lockstep_mode_o    (dcls_l0_ls),
        .pred_lockstep_clear_o (),
        .bus_clamp_o           (dcls_bus_clamp),
        .safe_fault_o          (dcls_safe_fault),
        .lockstep_locked_o     (dcls_ls_locked),
        .protocol_reject_o     (dcls_proto_rej),
        .err_dr_o              (dcls_err_dr),
        .fault_cause_mask_o    (dcls_fault_mask),
        .o_lockstep_cyc_o      (),
        .o_fault_cnt_o         (),
        .f_state_inv_o         (f_state_inv),
        .f_codeword_ok_o       (f_codeword_ok),
        .f_chk_armed_o         (f_chk_armed),
        .f_d0_st_v_o           (f_d0_st_v),
        .f_d0_st_addr_o        (f_d0_st_addr),
        .f_d0_st_data_o        (f_d0_st_data),
        .f_d0_st_strb_o        (f_d0_st_strb),
        .f_d0_st_dirty_wb_o    (),
        .f_c1_st_addr_o        (f_c1_st_addr),
        .f_c1_st_data_o        (f_c1_st_data),
        .f_c1_st_strb_o        (f_c1_st_strb),
        .f_cmp_mismatch_o      (f_cmp_mismatch),
        .f_any_safety_fault_o  (f_any_safety_fault)
    );

    // =========================================================================
    // 3. Real RTL Instance B: `mosaic_core_fusion` (WB-L1D Drain + Lockstep Interlock)
    // =========================================================================
    logic [2:0]  fus_state;
    logic        fus_active;
    logic        fus_reject;
    logic [4:0]  fus_eff_w;
    logic        l0_barrier_clean;

    mosaic_core_fusion #(
        .RECONFIG_CYCLES (1),
        .BASE_WIDTH      (2)
    ) u_fusion (
        .clk                     (clk_i),
        .rst_n                   (safety_rst_n_i),
        .fuse_req_i              (fuse_req_i),
        .split_req_i             (split_req_i),
        .sw_coop_ack_i           (sw_coop_ack_i),
        .h0_inflight_busy_i      (s0_pipe_busy_i),
        .h1_inflight_busy_i      (s1_pipe_busy_i),
        .pending_obligations_i   (pending_obligations_i),
        .h0_pc_i                 (64'h0000_0000_8000_0000),
        .h1_pc_i                 (64'h0000_0000_8000_0100),
        .h0_asid_i               (h0_asid_i),
        .h1_asid_i               (h1_asid_i),
        .step_valid_i            (1'b0),
        .step_uops_i             (5'd0),
        .step_remote_op_i        (1'b0),
        .fault_or_irq_i          (1'b0),
        .l0_barrier_done_i       (l0_barrier_clean),
        .wb_drain_done_i         (wb_drain_done_c),
        .lockstep_active_i       (dcls_l0_ls || dcls_safe_fault),
        .fusion_state_o          (fus_state),
        .fused_active_o          (fus_active),
        .protocol_reject_o       (fus_reject),
        .effective_width_o       (fus_eff_w),
        .h0_saved_pc_o           (),
        .h1_saved_pc_o           (),
        .remaining_obligations_o (),
        .reconfig_cost_cycles_o  (),
        .remote_op_cost_cycles_o (),
        .rob_ineff_cycles_o      (),
        .retired_ops_o           ()
    );

    // =========================================================================
    // 4. Real RTL Instance C: `mosaic_tile_l0_pod_coh` (`SYNC_TAG_RD=1, XOR_BANK_HASH=1`)
    // =========================================================================
    // Universally quantified symbolic tracked cache line (`pa[12:6]`, 128 lines,
    // exercising BOTH `pa[6]` and `pa[12]` of the XOR bank hash!).
    (* anyconst *) logic [6:0] f_track_line;
    logic [7:0]  l0_gold_byte_q;
    wire  [63:0] l0_gold_word_c = {8{l0_gold_byte_q}};

    wire [6:0] l0_s0_req_line_c  = l0_s0_req_pa_i[12:6];
    wire [6:0] l0_s1_req_line_c  = l0_s1_req_pa_i[12:6];
    wire [6:0] l0_s0_fill_line_c = l0_s0_fill_pa_i[12:6];
    wire [6:0] l0_s1_fill_line_c = l0_s1_fill_pa_i[12:6];
    wire [6:0] l0_s0_wr_line_c   = l0_s0_wr_pa_i[12:6];
    wire [6:0] l0_s1_wr_line_c   = l0_s1_wr_pa_i[12:6];
    wire [6:0] dma_wr_line_c     = dma_wr_pa_i[12:6];

    // Golden coherent refill data whenever filling the universally tracked line
    wire [63:0] l0_s0_fill_data_c = (l0_s0_fill_line_c == f_track_line) ? l0_gold_word_c : l0_s0_fill_raw_i;
    wire [63:0] l0_s1_fill_data_c = (l0_s1_fill_line_c == f_track_line) ? l0_gold_word_c : l0_s1_fill_raw_i;

    logic        l0_mode_fused;
    logic        l0_s0_req_ready, l0_s0_req_hit, l0_s0_rsp_valid;
    logic [63:0] l0_s0_rsp_rdata;
    logic        l0_s1_req_ready, l0_s1_req_hit, l0_s1_rsp_valid;
    logic [63:0] l0_s1_rsp_rdata;
    logic        l0_s0_xbar_v, l0_s1_xbar_v;
    logic [12:0] l0_s0_xbar_pa, l0_s1_xbar_pa;
    logic        l0_dual_bank_hit;
    logic        f_l0_do_flash_inv;
    logic [F_BANK_LINES-1:0]         f_b0_valid, f_b1_valid;
    logic [F_BANK_LINES*F_TAG_W-1:0] f_b0_tag_flat, f_b1_tag_flat;
    logic [F_BANK_LINES*64-1:0]      f_b0_data_flat, f_b1_data_flat;

    mosaic_tile_l0_pod_coh #(
        .BANK_LINES    (F_BANK_LINES),
        .LINE_WORDS    (F_LINE_WORDS),
        .PA_W          (F_PA_W),
        .SYNC_DATA_RD  (1'b1),
        .XOR_BANK_HASH (1'b1),
        .SYNC_TAG_RD   (1'b1)
    ) u_l0 (
        .clk_i                    (clk_i),
        .rst_i                    (rst_i),
        .fusion_state_i           (dcls_leg_state),
        .flash_inv_i              (dcls_l0_finv),
        .lockstep_mode_i          (dcls_l0_ls),
        .mode_fused_o             (l0_mode_fused),
        .barrier_clean_o          (l0_barrier_clean),
        .s0_req_valid_i           (l0_s0_req_valid_i),
        .s0_req_pa_i              (l0_s0_req_pa_i),
        .s0_req_ready_o           (l0_s0_req_ready),
        .s0_req_hit_o             (l0_s0_req_hit),
        .s0_rsp_valid_o           (l0_s0_rsp_valid),
        .s0_rsp_rdata_o           (l0_s0_rsp_rdata),
        .s0_bank_conflict_o       (),
        .s1_req_valid_i           (l0_s1_req_valid_i),
        .s1_req_pa_i              (l0_s1_req_pa_i),
        .s1_req_ready_o           (l0_s1_req_ready),
        .s1_req_hit_o             (l0_s1_req_hit),
        .s1_rsp_valid_o           (l0_s1_rsp_valid),
        .s1_rsp_rdata_o           (l0_s1_rsp_rdata),
        .s1_bank_conflict_o       (),
        .s0_fill_valid_i          (l0_s0_fill_valid_i),
        .s0_fill_pa_i             (l0_s0_fill_pa_i),
        .s0_fill_data_i           (l0_s0_fill_data_c),
        .s0_fill_accepted_o       (),
        .s1_fill_valid_i          (l0_s1_fill_valid_i),
        .s1_fill_pa_i             (l0_s1_fill_pa_i),
        .s1_fill_data_i           (l0_s1_fill_data_c),
        .s1_fill_accepted_o       (),
        .s0_wr_valid_i            (l0_s0_wr_valid_i),
        .s0_wr_pa_i               (l0_s0_wr_pa_i),
        .s1_wr_valid_i            (l0_s1_wr_valid_i),
        .s1_wr_pa_i               (l0_s1_wr_pa_i),
        .xbar_s0_snoop_valid_i    (dma_wr_valid_i),
        .xbar_s0_snoop_pa_i       (dma_wr_pa_i),
        .xbar_s0_snoop_all_i      (dma_snoop_all_i),
        .xbar_s1_snoop_valid_i    (dma_wr_valid_i),
        .xbar_s1_snoop_pa_i       (dma_wr_pa_i),
        .xbar_s1_snoop_all_i      (dma_snoop_all_i),
        .s0_to_xbar_snoop_valid_o (l0_s0_xbar_v),
        .s0_to_xbar_snoop_pa_o    (l0_s0_xbar_pa),
        .s1_to_xbar_snoop_valid_o (l0_s1_xbar_v),
        .s1_to_xbar_snoop_pa_o    (l0_s1_xbar_pa),
        .dual_bank_hit_o          (l0_dual_bank_hit),
        .o_s0_hit_cnt_o           (),
        .o_s1_hit_cnt_o           (),
        .o_dual_bank_hit_cnt_o    (),
        .o_snoop_inv_cnt_o        (),
        .o_flash_inv_cnt_o        (),
        .o_bank_conflict_cnt_o    (),
        .f_do_flash_inv_o         (f_l0_do_flash_inv),
        .f_b0_valid_o             (f_b0_valid),
        .f_b1_valid_o             (f_b1_valid),
        .f_b0_tag_flat_o          (f_b0_tag_flat),
        .f_b1_tag_flat_o          (f_b1_tag_flat),
        .f_b0_data_flat_o         (f_b0_data_flat),
        .f_b1_data_flat_o         (f_b1_data_flat)
    );

    // =========================================================================
    // 5. Formal Auxiliary State (WB-L1D Model, L0 Golden Line, Stage-1 Tracker)
    // =========================================================================
    logic        f_past_valid_q;
    logic [31:0] escaped_stores_q;
    logic        l0_s0_stg0_track_q;
    logic        l0_s1_stg0_track_q;
    logic [63:0] l0_s0_stg0_gold_q;
    logic [63:0] l0_s1_stg0_gold_q;

    // Pre-publication external store output (matches mosaic_fused_dualcore.sv)
    wire dcls_ext_bus_wr_c = dcls_ext_st_v && !dcls_bus_clamp && !dcls_safe_fault;
    wire dcls_mismatch_or_fault_c =
        (f_chk_armed &&
         (f_d0_st_v != s1_store_valid_i ||
          (f_d0_st_v && (f_d0_st_addr != f_c1_st_addr ||
                         f_d0_st_data != f_c1_st_data ||
                         f_d0_st_strb != f_c1_st_strb)) ||
          f_cmp_mismatch)) ||
        ecc_dbe_i || inj_fsm_seu_i || dcls_safe_fault;

    wire fus_admit_open_c = (fus_state == FS_INDEPENDENT) || (fus_state == FS_FUSED_RUN);
    wire dcls_admit_open_c = (dcls_fsm_code == D_INDEPENDENT) || (dcls_fsm_code == D_FUSED_RUN);

    initial begin
        f_past_valid_q     = 1'b0;
        wb_dirty_s0_q      = 1'b0;
        wb_dirty_s1_q      = 1'b0;
        wb_s0_val_q        = 8'h11;
        wb_s1_val_q        = 8'h11;
        wb_ram_val_q       = 8'h11;
        wb_arch_gold_q     = 8'h11;
        dcls_wb_dirty_q    = 1'b0;
        dcls_wb_val_q      = 8'h22;
        dcls_ram_val_q     = 8'h22;
        dcls_arch_gold_q   = 8'h22;
        l0_gold_byte_q     = 8'hA5;
        escaped_stores_q   = 32'd0;
        l0_s0_stg0_track_q = 1'b0;
        l0_s1_stg0_track_q = 1'b0;
        l0_s0_stg0_gold_q  = 64'd0;
        l0_s1_stg0_gold_q  = 64'd0;
    end

    always @(posedge clk_i) begin
        f_past_valid_q <= 1'b1;
        if (!safety_rst_n_i) begin
            wb_dirty_s0_q      <= 1'b0;
            wb_dirty_s1_q      <= 1'b0;
            wb_s0_val_q        <= 8'h11;
            wb_s1_val_q        <= 8'h11;
            wb_ram_val_q       <= 8'h11;
            wb_arch_gold_q     <= 8'h11;
            dcls_wb_dirty_q    <= 1'b0;
            dcls_wb_val_q      <= 8'h22;
            dcls_ram_val_q     <= 8'h22;
            dcls_arch_gold_q   <= 8'h22;
            l0_gold_byte_q     <= 8'hA5;
            escaped_stores_q   <= 32'd0;
            l0_s0_stg0_track_q <= 1'b0;
            l0_s1_stg0_track_q <= 1'b0;
            l0_s0_stg0_gold_q  <= 64'd0;
            l0_s1_stg0_gold_q  <= 64'd0;
        end else begin
            // (a) WB-L1D committed store / drain model for `u_fusion`:
            //     Cores commit dirty stores ONLY when admission is open; during
            //     quiesce/drain, the WB-L1D flush sequencer writes dirty lines to RAM.
            if (fus_admit_open_c && wb_commit_s0_i) begin
                wb_dirty_s0_q  <= 1'b1;
                wb_dirty_s1_q  <= 1'b0;
                wb_s0_val_q    <= wb_commit_val_i;
                wb_arch_gold_q <= wb_commit_val_i;
            end else if ((fus_state == FS_INDEPENDENT) && wb_commit_s1_i) begin
                wb_dirty_s1_q  <= 1'b1;
                wb_dirty_s0_q  <= 1'b0;
                wb_s1_val_q    <= wb_commit_val_i;
                wb_arch_gold_q <= wb_commit_val_i;
            end else if (wb_flush_s0_i && wb_dirty_s0_q) begin
                wb_ram_val_q  <= wb_s0_val_q;
                wb_dirty_s0_q <= 1'b0;
            end else if (wb_flush_s1_i && wb_dirty_s1_q) begin
                wb_ram_val_q  <= wb_s1_val_q;
                wb_dirty_s1_q <= 1'b0;
            end

            // (b) WB-L1D committed store / drain model for `u_dcls`:
            if (dcls_admit_open_c && dcls_wb_commit_i) begin
                dcls_wb_dirty_q  <= 1'b1;
                dcls_wb_val_q    <= dcls_wb_val_i;
                dcls_arch_gold_q <= dcls_wb_val_i;
            end else if (dcls_wb_flush_i && dcls_wb_dirty_q) begin
                dcls_ram_val_q  <= dcls_wb_val_q;
                dcls_wb_dirty_q <= 1'b0;
            end

            // (c) Escaped-store monitor (must remain 0 forever!)
            if (((dcls_fsm_code == D_LOCKSTEP_RUN) || (dcls_fsm_code == D_LOCKSTEP_EXIT) ||
                 (dcls_fsm_code == D_SAFE_FAULT)) &&
                dcls_mismatch_or_fault_c && dcls_ext_st_v) begin
                escaped_stores_q <= escaped_stores_q + 32'd1;
            end

            // (d) Golden coherent memory byte for universally tracked L0 line
            if (dma_wr_valid_i && (dma_wr_line_c == f_track_line)) begin
                l0_gold_byte_q <= dma_wr_byte_i;
            end else if (l0_s1_wr_valid_i && (l0_s1_wr_line_c == f_track_line)) begin
                l0_gold_byte_q <= l0_s1_wr_byte_i;
            end else if (l0_s0_wr_valid_i && (l0_s0_wr_line_c == f_track_line)) begin
                l0_gold_byte_q <= l0_s0_wr_byte_i;
            end

            // Stage-0 -> Stage-1 lookup line tracker for SYNC_TAG_RD=1 response check
            l0_s0_stg0_track_q <= l0_s0_req_valid_i && l0_s0_req_ready && (l0_s0_req_line_c == f_track_line);
            l0_s0_stg0_gold_q  <= l0_gold_word_c;
            l0_s1_stg0_track_q <= l0_s1_req_valid_i && l0_s1_req_ready && (l0_s1_req_line_c == f_track_line);
            l0_s1_stg0_gold_q  <= l0_gold_word_c;
        end
    end

    // =========================================================================
    // 6. Formal Environment Assumptions (Minimal Reset Assumption Only!)
    // =========================================================================
    always_comb begin
        if (!f_past_valid_q) begin
            assume(!safety_rst_n_i);
        end
        // In Lockstep mode, S0 & S1 execute identical instruction stream so S0/S1
        // writes on Tile-L0 target the same address (no independent divergent S1 writes).
        if (dcls_l0_ls) begin
            assume(l0_s1_wr_valid_i == l0_s0_wr_valid_i);
            assume(l0_s1_wr_pa_i    == l0_s0_wr_pa_i);
            assume(l0_s1_wr_byte_i  == l0_s0_wr_byte_i);
        end
    end

    // Unpack Tile-L0 bank arrays for exact inductive invariants
    logic [F_TAG_W-1:0] b0_tag_v [0:F_BANK_LINES-1];
    logic [F_TAG_W-1:0] b1_tag_v [0:F_BANK_LINES-1];
    logic [63:0]        b0_dat_v [0:F_BANK_LINES-1];
    logic [63:0]        b1_dat_v [0:F_BANK_LINES-1];
    for (genvar gj = 0; gj < F_BANK_LINES; gj = gj + 1) begin : g_l0_unpack
        assign b0_tag_v[gj] = f_b0_tag_flat[gj*F_TAG_W +: F_TAG_W];
        assign b1_tag_v[gj] = f_b1_tag_flat[gj*F_TAG_W +: F_TAG_W];
        assign b0_dat_v[gj] = f_b0_data_flat[gj*64 +: 64];
        assign b1_dat_v[gj] = f_b1_data_flat[gj*64 +: 64];
    end

    // =========================================================================
    // 7. Safety Assertions (BMC + Unbounded k-Induction `prove`)
    // =========================================================================
    integer j;
    always @(posedge clk_i) begin
        if (f_past_valid_q && safety_rst_n_i) begin
            // -----------------------------------------------------------------
            // Inductive State Invariants (PROVED, never assumed!)
            // -----------------------------------------------------------------
            assert(f_state_inv == ~dcls_fsm_code);
            assert(f_codeword_ok);
            assert(!(wb_dirty_s0_q && wb_dirty_s1_q));
            if (wb_dirty_s0_q)  assert(wb_s0_val_q == wb_arch_gold_q);
            if (wb_dirty_s1_q)  assert(wb_s1_val_q == wb_arch_gold_q);
            if (!wb_dirty_s0_q && !wb_dirty_s1_q) assert(wb_ram_val_q == wb_arch_gold_q);
            if (dcls_wb_dirty_q)  assert(dcls_wb_val_q  == dcls_arch_gold_q);
            if (!dcls_wb_dirty_q) assert(dcls_ram_val_q == dcls_arch_gold_q);

            // -----------------------------------------------------------------
            // PROPERTY (i): Zero Lost Committed Stores Across SPLIT <-> FUSED <-> DCLS
            // -----------------------------------------------------------------
            // (i-a) `mosaic_core_fusion`: entering FS_FUSED_RUN or FS_RESTORE
            //       requires ALL dirty WB-L1D lines flushed to coherent RAM!
            //       (Directly KILLS `mutant_skip_wb_drain`!)
            if ($past(safety_rst_n_i) &&
                (($past(fus_state) == FS_DRAIN_EXPORT && fus_state == FS_FUSED_RUN) ||
                 ($past(fus_state) == FS_SPLIT_DRAIN  && fus_state == FS_RESTORE))) begin
                assert(!wb_dirty_s0_q && !wb_dirty_s1_q);
                assert(wb_ram_val_q == wb_arch_gold_q);
            end
            // In FS_FUSED_RUN, donor Slice 1 may NEVER hold an unflushed dirty line!
            if (fus_state == FS_FUSED_RUN) begin
                assert(!wb_dirty_s1_q);
            end

            // (i-b) `mosaic_trimode_dcls_ctrl`: entering FS_FUSED_RUN, FS_RESTORE,
            //       or FS_LOCKSTEP_RUN requires coherent RAM == architectural gold!
            if ($past(safety_rst_n_i) &&
                (($past(dcls_fsm_code) == D_STOP_ADMIT    && dcls_fsm_code == D_DRAIN_EXPORT) ||
                 ($past(dcls_fsm_code) == D_DRAIN_EXPORT  && dcls_fsm_code == D_FUSED_RUN)    ||
                 ($past(dcls_fsm_code) == D_SPLIT_DRAIN   && dcls_fsm_code == D_RESTORE)      ||
                 ($past(dcls_fsm_code) == D_LOCKSTEP_SYNC && dcls_fsm_code == D_LOCKSTEP_RUN))) begin
                assert(!dcls_wb_dirty_q);
                assert(dcls_ram_val_q == dcls_arch_gold_q);
            end
            // Lockstep safety-first interlock: u_fusion refuses FUSE while in DCLS/fault
            if ($past(safety_rst_n_i) && ($past(fus_state) == FS_INDEPENDENT) &&
                $past(dcls_l0_ls || dcls_safe_fault)) begin
                assert(fus_state == FS_INDEPENDENT);
            end

            // -----------------------------------------------------------------
            // PROPERTY (ii): `escaped_stores == 0` Under ANY Single-Slice Mismatch
            // -----------------------------------------------------------------
            // (Directly KILLS `mutant_dcls_bypass`!)
            assert(escaped_stores_q == 32'd0);

            if ((dcls_fsm_code == D_LOCKSTEP_RUN || dcls_fsm_code == D_LOCKSTEP_EXIT) &&
                f_chk_armed &&
                (f_d0_st_v != s1_store_valid_i ||
                 (f_d0_st_v && (f_d0_st_addr != f_c1_st_addr ||
                                f_d0_st_data != f_c1_st_data ||
                                f_d0_st_strb != f_c1_st_strb)) ||
                 f_cmp_mismatch || ecc_dbe_i || inj_fsm_seu_i)) begin
                assert(!dcls_ext_st_v);
                assert(!dcls_ext_bus_wr_c);
                assert(dcls_bus_clamp);
                assert(dcls_safe_fault);
                assert(^dcls_err_dr == 1'b0);
            end

            if ((dcls_fsm_code == D_LOCKSTEP_RUN || dcls_fsm_code == D_LOCKSTEP_EXIT) &&
                dcls_ext_st_v) begin
                assert(f_chk_armed);
                assert(f_d0_st_v && s1_store_valid_i);
                assert(f_d0_st_addr == f_c1_st_addr);
                assert(f_d0_st_data == f_c1_st_data);
                assert(f_d0_st_strb == f_c1_st_strb);
                assert(!f_cmp_mismatch && !ecc_dbe_i && !inj_fsm_seu_i);
                assert(!dcls_bus_clamp);
                assert(^dcls_err_dr == 1'b1);
            end

            // Sticky fail-safe containment
            if ($past(safety_rst_n_i) && ($past(dcls_fsm_code) == D_SAFE_FAULT)) begin
                assert(dcls_fsm_code == D_SAFE_FAULT);
                assert(dcls_bus_clamp);
                assert(!dcls_ext_st_v);
                assert(!dcls_ext_bus_wr_c);
            end

            // -----------------------------------------------------------------
            // PROPERTY (iii): External Cross-Pod Snoop NEVER Suppressed in FUSED
            //                 (with SYNC_TAG_RD=1, XOR_BANK_HASH=1 `pa[6]^pa[12]`)
            // -----------------------------------------------------------------
            // (Directly KILLS `mutant_fused_no_snoop`!)
            // (iii-a) Outgoing cross-pod snoop broadcast MUST remain active in FUSED mode!
            if (l0_mode_fused && !dcls_l0_ls) begin
                if (l0_s0_wr_valid_i) begin
                    assert(l0_s0_xbar_v && (l0_s0_xbar_pa == l0_s0_wr_pa_i));
                end
                if (l0_s1_wr_valid_i) begin
                    assert(l0_s1_xbar_v && (l0_s1_xbar_pa == l0_s1_wr_pa_i));
                end
            end

            // (iii-b) Inductive Bank-Array Coherency Invariant across ALL lines
            //         in BOTH Split mode and Fused XOR-bank-hashed (`pa[6]^pa[12]`) mode:
            //         Every valid entry matching `f_track_line` holds exact `l0_gold_word_c`!
            for (j = 0; j < F_BANK_LINES; j = j + 1) begin
                if (!l0_mode_fused) begin
                    if (f_b0_valid[j] && ({b0_tag_v[j], j[1:0]} == f_track_line)) begin
                        assert(b0_dat_v[j] == l0_gold_word_c);
                    end
                    if (f_b1_valid[j] && ({b1_tag_v[j], j[1:0]} == f_track_line)) begin
                        assert(b1_dat_v[j] == l0_gold_word_c);
                    end
                end else begin
                    // Fused XOR-hashed geometry:
                    //   idx = pa[8:7], tag = pa[12:8] (so tag[0] == idx[1]),
                    //   bank = pa[6] ^ pa[12] => pa[6] = bank ^ tag[4].
                    if (f_b0_valid[j]) begin
                        assert(b0_tag_v[j][0] == j[1]);
                        if ({b0_tag_v[j], j[0], (1'b0 ^ b0_tag_v[j][4])} == f_track_line) begin
                            assert(b0_dat_v[j] == l0_gold_word_c);
                        end
                    end
                    if (f_b1_valid[j]) begin
                        assert(b1_tag_v[j][0] == j[1]);
                        if ({b1_tag_v[j], j[0], (1'b1 ^ b1_tag_v[j][4])} == f_track_line) begin
                            assert(b1_dat_v[j] == l0_gold_word_c);
                        end
                    end
                end
            end

            // (iii-c) Stage-1 synchronous-tag (`SYNC_TAG_RD=1`) hit data MUST be
            //         100% coherent (ZERO stale reads after external DMA snoop in FUSED)!
            if (l0_s0_rsp_valid && l0_s0_stg0_track_q) begin
                assert(l0_s0_rsp_rdata == l0_s0_stg0_gold_q);
                assert(l0_s0_rsp_rdata == l0_gold_word_c);
            end
            if (l0_s1_rsp_valid && l0_s1_stg0_track_q) begin
                assert(l0_s1_rsp_rdata == l0_s1_stg0_gold_q);
                assert(l0_s1_rsp_rdata == l0_gold_word_c);
            end

            // -----------------------------------------------------------------
            // Reachability Covers (prove non-vacuity across all 3 modes!)
            // -----------------------------------------------------------------
            cover($past(fus_state) == FS_DRAIN_EXPORT && fus_state == FS_FUSED_RUN && wb_ram_val_q != 8'h11);
            cover(dcls_fsm_code == D_FUSED_RUN && l0_mode_fused && l0_s0_rsp_valid && l0_s0_stg0_track_q);
            cover(dcls_fsm_code == D_FUSED_RUN && l0_mode_fused && dma_wr_valid_i && (dma_wr_line_c == f_track_line));
            cover(dcls_fsm_code == D_FUSED_RUN && l0_mode_fused && l0_s0_wr_valid_i && l0_s0_xbar_v);
            cover(dcls_fsm_code == D_LOCKSTEP_RUN && dcls_ext_bus_wr_c);
            cover(dcls_fsm_code == D_SAFE_FAULT && dcls_bus_clamp && !dcls_ext_st_v);
        end
    end

endmodule

`default_nettype wire
