// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 22B — Formal Verification Harness for Chimera v2.5 Virtual-
// Memory Fetch, Speculative `aux6` Rename, Atomic Guest Macro Boundary, and
// UOC Context Isolation (`formal/chimera_v25_aux6_guest_pc.sv`)
// ============================================================================
// Proves (BMC + Unbounded k-Induction + Cover + 5 Active Mutants KILLED):
//   Part A (`mosaic_aux6_rename`, PHYS_AUX_N=6, BR_CKPTS=2, NUM_THREADS=2):
//     A1: Pairwise-disjoint physical tag conservation (arch ⊔ spec[0..1] ⊔ free == ALL)
//         -> ZERO tag leaks! (Kills MOSAIC_AUX6_MUTANT_LEAK_FREE_TAG)
//     A2: 1-cycle exact branch-mispredict rollback (`spec_tag` + younger reclaim)
//         -> (Kills MOSAIC_AUX6_MUTANT_NO_CKPT_RESTORE)
//     A3: 2-thread SMT isolation on restore & per-thread flush
//     A4: Full flush architectural recovery & S-mode CSR `saux6` read/write
//     A5: Architectural physical tag ready & value coherence
//
//   Part V (`mosaic_chimera_vm_fetch`, BEAT_BYTES=8, QUEUE_BYTES=32):
//     V1: mode_key==0 -> 0-cycle transparent native RVA23 bypass
//     V2: Strict PTE.X enforcement in both native & Chimera modes
//         -> (Kills MOSAIC_VM_FETCH_MUTANT_SKIP_PTE_X)
//     V3: Cross-4KiB/16KiB-page 1..15B split & exact 2nd-page fault vaddr/cause
//         -> (Kills MOSAIC_VM_FETCH_MUTANT_BAD_XPAGE_VADDR)
//     V4: Clean flush / redirect / BPU / FENCE.I / SMC / mode_key switch reset
//     V5: 32B queue & 16B sliding window occupancy bounds
//
//   Part U (`mosaic_chimera_uop_cache`, ENTRIES=2, WAYS=1):
//     U1: VMID / mode_key / decode_epoch / ASID / pack_hash / va_hi isolation
//         -> (Kills MOSAIC_UOC_MUTANT_SKIP_MODE_KEY)
//     U2: I05 AtomicMacro Store Gate (`!macro_last -> !store_auth`)
//
//   Part B (`mosaic_chimera_uop_bridge`, REG_OUT_EN=0):
//     B1: Native bypass (`chimera_active_i==0`) stays strictly idle
//     B2: I05 mid-macro store/AMO trap + younger-lane squash
//     B3: Exact 1..15B `guest_len`, `guest_pc`, `macro_first/last`, `wr/rd_aux6`
//     B4: Precise `sys_intercept` trap (`cause=22`) squashing younger lanes
//     B5: 66-bit `LinMem` OOB trap precise single-slot emission
// ============================================================================

`default_nettype none

`ifndef FORMAL_AUX6
`ifndef FORMAL_VMF
`ifndef FORMAL_UOC_BRIDGE
`define FORMAL_AUX6
`define FORMAL_VMF
`define FORMAL_UOC_BRIDGE
`endif
`endif
`endif

module chimera_v25_aux6_guest_pc (
    input  logic        clk_i,
    input  logic        rst_n_i

`ifdef FORMAL_AUX6
    ,
    // --- Part A: mosaic_aux6_rename inputs ---
    input  logic [1:0]  aux_alloc_valid_i,
    input  logic [1:0]  aux_alloc_wr_i,
    input  logic [1:0]  aux_alloc_rd_i,
    input  logic        aux_alloc_tid_i,
    input  logic        aux_wb_valid_i,
    input  logic [2:0]  aux_wb_tag_i,
    input  logic [5:0]  aux_wb_val_i,
    input  logic [2:0]  aux_exec_rd0_tag_i,
    input  logic [2:0]  aux_exec_rd1_tag_i,
    input  logic        aux_ckpt_save_i,
    input  logic        aux_ckpt_save_id_i,
    input  logic        aux_ckpt_save_tid_i,
    input  logic        aux_ckpt_save_at_lane_en_i,
    input  logic        aux_ckpt_save_lane_i,
    input  logic        aux_ckpt_restore_i,
    input  logic        aux_ckpt_restore_id_i,
    input  logic [1:0]  aux_ckpt_release_mask_i,
    input  logic        aux_flush_i,
    input  logic        aux_flush_tid_i,
    input  logic        aux_flush_all_i,
    input  logic [1:0]  aux_ret_valid_i,
    input  logic [1:0]  aux_ret_wr_i,
    input  logic [5:0]  aux_ret_tag_i,
    input  logic [1:0]  aux_ret_tid_i,
    input  logic        aux_csr_tid_i,
    input  logic        aux_csr_we_i,
    input  logic [5:0]  aux_csr_wdata_i
`endif

`ifdef FORMAL_VMF
    ,
    // --- Part V: mosaic_chimera_vm_fetch inputs ---
    input  logic [7:0]  vmf_mode_key_i,
    input  logic        vmf_fetch_en_i,
    input  logic        vmf_pg16k_en_i,
    input  logic        vmf_flush_i,
    input  logic        vmf_redirect_valid_i,
    input  logic [63:0] vmf_redirect_pc_i,
    input  logic        vmf_bpu_pred_taken_i,
    input  logic [63:0] vmf_bpu_pred_target_i,
    input  logic        vmf_fence_i_i,
    input  logic        vmf_smc_inv_valid_i,
    input  logic [63:0] vmf_smc_inv_addr_i,
    input  logic        vmf_nat_req_valid_i,
    input  logic [63:0] vmf_nat_req_va_i,
    input  logic        vmf_nat_rsp_ready_i,
    input  logic        vmf_l1i_req_ready_i,
    input  logic        vmf_rsp_valid_i,
    input  logic [63:0] vmf_rsp_data_i,
    input  logic [43:0] vmf_rsp_phys_page_i,
    input  logic        vmf_page_fault_i,
    input  logic        vmf_pte_x_ok_i,
    input  logic [4:0]  vmf_fault_cause_i,
    input  logic [63:0] vmf_fault_vaddr_i,
    input  logic        vmf_consume_valid_i,
    input  logic [3:0]  vmf_consume_len_i,
    input  logic        vmf_need_more_bytes_i
`endif

`ifdef FORMAL_UOC_BRIDGE
    ,
    // --- Part U: mosaic_chimera_uop_cache inputs ---
    input  logic        uoc_en_i,
    input  logic        uoc_exec_perm_ok_i,
    input  logic [7:0]  uoc_mode_key_i,
    input  logic [7:0]  uoc_vmid_i,
    input  logic [15:0] uoc_asid_i,
    input  logic [31:0] uoc_pack_hash_i,
    input  logic [7:0]  uoc_decode_epoch_i,
    input  logic [15:0] uoc_code_gen_i,
    input  logic        uoc_inv_all_i,
    input  logic        uoc_coh_inv_valid_i,
    input  logic        uoc_lk_valid_i,
    input  logic [63:0] uoc_lk_pc_i,
    input  logic        uoc_rf_valid_i,
    input  logic [63:0] uoc_rf_pc_i,
    input  logic [3:0]  uoc_rf_uop_valid_i,
    input  logic [3:0]  uoc_rf_uop_store_auth_i,
    input  logic [3:0]  uoc_rf_uop_macro_cont_prev_i,
    input  logic [3:0]  uoc_rf_uop_macro_cont_next_i,

    // --- Part B: mosaic_chimera_uop_bridge inputs ---
    input  logic        br_chimera_active_i,
    input  logic [3:0]  br_emit_valid_i,
    input  logic [11:0] br_emit_class_i,
    input  logic [23:0] br_emit_rd_i,
    input  logic [23:0] br_emit_rs1_i,
    input  logic [23:0] br_emit_rs2_i,
    input  logic [23:0] br_emit_op_i,
    input  logic [11:0] br_emit_msz_i,
    input  logic [3:0]  br_emit_is_amo_i,
    input  logic [255:0] br_emit_pc_i,
    input  logic        br_trap_valid_i,
    input  logic        br_oob_trap_i,
    input  logic [63:0] br_trap_pc_i,
    input  logic [3:0]  br_emit_sys_intercept_i,
    input  logic [15:0] br_emit_guest_len_i,
    input  logic [3:0]  br_emit_macro_first_i,
    input  logic [3:0]  br_emit_macro_last_i,
    input  logic [3:0]  br_emit_wr_aux6_i,
    input  logic [3:0]  br_emit_rd_aux6_i,
    input  logic        br_guest_meta_pack_en_i
`endif
);

    reg f_past_valid;
    reg f_prev_rst_n;
    initial begin
        f_past_valid = 1'b0;
        f_prev_rst_n = 1'b0;
    end
    always @(posedge clk_i) begin
        f_past_valid <= 1'b1;
        if (!f_past_valid) assume (!rst_n_i);
        f_prev_rst_n <= rst_n_i;
    end

    // =========================================================================
    // 1. DUT A: Speculatively Renamed `aux6` Condition-Flag Register File
    // =========================================================================
`ifdef FORMAL_AUX6
    localparam int unsigned AUX_N  = 6;
    localparam int unsigned AUX_CK = 2;
    localparam int unsigned AUX_NT = 2;

    wire        aux_alloc_ready_o;
    wire [1:0]  aux_alloc_wr_valid_o;
    wire [5:0]  aux_alloc_wr_tag_o;
    wire [5:0]  aux_alloc_wr_old_tag_o;
    wire [5:0]  aux_alloc_rd_tag_o;
    wire [1:0]  aux_alloc_rd_ready_o;
    wire [11:0] aux_alloc_rd_val_o;
    wire [5:0]  aux_exec_rd0_val_o;
    wire        aux_exec_rd0_ready_o;
    wire [5:0]  aux_exec_rd1_val_o;
    wire        aux_exec_rd1_ready_o;
    wire [5:0]  aux_csr_rdata_o;
    wire [11:0] aux_arch_aux6_o;
    wire [5:0]  aux_arch_tag_o;
    wire [5:0]  aux_spec_tag_o;
    wire [5:0]  aux_free_mask_o;
    wire [2:0]  aux_free_count_o;
    wire [1:0]  aux_ckpt_valid_o;
    wire [11:0] aux_thread_spec_mask_o;

    wire [5:0]  af_prf_ready;
    wire [35:0] af_prf_val;
    wire [1:0]  af_ckpt_tid;
    wire [5:0]  af_ckpt_spec_tag;
    wire [11:0] af_ckpt_ymask;
    wire [3:0]  af_ckpt_yckpts;
    wire        af_do_restore;
    wire        af_restore_tid;
    wire [5:0]  af_restore_ytags;
    wire [1:0]  af_restore_yckpts;
    wire [1:0]  af_flush_t_mask;
    wire [11:0] af_ret_prom;
    wire        af_alloc_fire;
    wire [2:0]  af_alloc_post_spec;
    wire [5:0]  af_lane_post_spec;

    mosaic_aux6_rename #(
        .PHYS_AUX_N  (AUX_N),
        .BR_CKPTS    (AUX_CK),
        .NUM_THREADS (AUX_NT),
        .ALLOC_W     (2),
        .RET_W       (2),
        .WB_PORTS    (1)
    ) u_aux6 (
        .clk_i                  (clk_i),
        .rst_n_i                (rst_n_i),
        .alloc_valid_i          (aux_alloc_valid_i),
        .alloc_wr_aux6_i        (aux_alloc_wr_i),
        .alloc_rd_aux6_i        (aux_alloc_rd_i),
        .alloc_tid_i            (aux_alloc_tid_i),
        .alloc_ready_o          (aux_alloc_ready_o),
        .alloc_wr_valid_o       (aux_alloc_wr_valid_o),
        .alloc_wr_tag_o         (aux_alloc_wr_tag_o),
        .alloc_wr_old_tag_o     (aux_alloc_wr_old_tag_o),
        .alloc_rd_tag_o         (aux_alloc_rd_tag_o),
        .alloc_rd_ready_o       (aux_alloc_rd_ready_o),
        .alloc_rd_val_o         (aux_alloc_rd_val_o),
        .wb_valid_i             (aux_wb_valid_i),
        .wb_tag_i               (aux_wb_tag_i),
        .wb_aux6_i              (aux_wb_val_i),
        .exec_rd0_tag_i         (aux_exec_rd0_tag_i),
        .exec_rd0_val_o         (aux_exec_rd0_val_o),
        .exec_rd0_ready_o       (aux_exec_rd0_ready_o),
        .exec_rd1_tag_i         (aux_exec_rd1_tag_i),
        .exec_rd1_val_o         (aux_exec_rd1_val_o),
        .exec_rd1_ready_o       (aux_exec_rd1_ready_o),
        .ckpt_save_i            (aux_ckpt_save_i),
        .ckpt_save_id_i         (aux_ckpt_save_id_i),
        .ckpt_save_tid_i        (aux_ckpt_save_tid_i),
        .ckpt_save_at_lane_en_i (aux_ckpt_save_at_lane_en_i),
        .ckpt_save_lane_i       (aux_ckpt_save_lane_i),
        .ckpt_restore_i         (aux_ckpt_restore_i),
        .ckpt_restore_id_i      (aux_ckpt_restore_id_i),
        .ckpt_release_mask_i    (aux_ckpt_release_mask_i),
        .flush_i                (aux_flush_i),
        .flush_tid_i            (aux_flush_tid_i),
        .flush_all_i            (aux_flush_all_i),
        .ret_valid_i            (aux_ret_valid_i),
        .ret_wr_aux6_i          (aux_ret_wr_i),
        .ret_tag_i              (aux_ret_tag_i),
        .ret_tid_i              (aux_ret_tid_i),
        .csr_saux6_tid_i        (aux_csr_tid_i),
        .csr_saux6_rdata_o      (aux_csr_rdata_o),
        .csr_saux6_we_i         (aux_csr_we_i),
        .csr_saux6_wdata_i      (aux_csr_wdata_i),
        .arch_aux6_o            (aux_arch_aux6_o),
        .arch_tag_o             (aux_arch_tag_o),
        .spec_tag_o             (aux_spec_tag_o),
        .free_mask_o            (aux_free_mask_o),
        .free_count_o           (aux_free_count_o),
        .ckpt_valid_o           (aux_ckpt_valid_o),
        .thread_spec_mask_o     (aux_thread_spec_mask_o),
        .f_prf_ready_o          (af_prf_ready),
        .f_prf_val_o            (af_prf_val),
        .f_ckpt_tid_o           (af_ckpt_tid),
        .f_ckpt_spec_tag_o      (af_ckpt_spec_tag),
        .f_ckpt_younger_mask_o  (af_ckpt_ymask),
        .f_ckpt_younger_ckpts_o (af_ckpt_yckpts),
        .f_do_restore_o         (af_do_restore),
        .f_restore_tid_o        (af_restore_tid),
        .f_restore_ytags_o      (af_restore_ytags),
        .f_restore_yckpts_o     (af_restore_yckpts),
        .f_flush_t_mask_o       (af_flush_t_mask),
        .f_ret_promoted_mask_o  (af_ret_prom),
        .f_alloc_fire_o         (af_alloc_fire),
        .f_alloc_post_spec_o    (af_alloc_post_spec),
        .f_lane_post_spec_o     (af_lane_post_spec)
    );

    reg [1:0]  f_sh_ckpt_v;
    reg [2:0]  f_sh_ckpt_tag0, f_sh_ckpt_tag1;
    reg        f_sh_ckpt_tid0, f_sh_ckpt_tid1;
    reg        f_prev_aux_restore;
    reg        f_prev_aux_restore_tid;
    reg [2:0]  f_prev_aux_restore_tag;
    reg [5:0]  f_prev_aux_restore_ytags;
    reg [2:0]  f_prev_aux_other_spec;
    reg [2:0]  f_prev_aux_other_arch;
    reg [5:0]  f_prev_aux_other_val;
    reg [5:0]  f_prev_aux_other_smask;
    reg        f_prev_aux_other_no_upd;
    reg        f_prev_aux_flush;
    reg        f_prev_aux_flush_all;
    reg        f_prev_aux_flush_tid;
    reg        f_prev_aux_csr_we;
    reg        f_prev_aux_csr_tid;
    reg [5:0]  f_prev_aux_csr_wdata;

    initial begin
        f_sh_ckpt_v              = 2'b00;
        f_sh_ckpt_tag0           = 3'd0;
        f_sh_ckpt_tag1           = 3'd0;
        f_sh_ckpt_tid0           = 1'b0;
        f_sh_ckpt_tid1           = 1'b0;
        f_prev_aux_restore       = 1'b0;
        f_prev_aux_restore_tid   = 1'b0;
        f_prev_aux_restore_tag   = 3'd0;
        f_prev_aux_restore_ytags = 6'd0;
        f_prev_aux_other_spec    = 3'd0;
        f_prev_aux_other_arch    = 3'd0;
        f_prev_aux_other_val     = 6'd0;
        f_prev_aux_other_smask   = 6'd0;
        f_prev_aux_other_no_upd  = 1'b0;
        f_prev_aux_flush         = 1'b0;
        f_prev_aux_flush_all     = 1'b0;
        f_prev_aux_flush_tid     = 1'b0;
        f_prev_aux_csr_we        = 1'b0;
        f_prev_aux_csr_tid       = 1'b0;
        f_prev_aux_csr_wdata     = 6'd0;
    end

    wire [2:0] aux_arch0 = aux_arch_tag_o[2:0];
    wire [2:0] aux_arch1 = aux_arch_tag_o[5:3];
    wire [2:0] aux_spec0 = aux_spec_tag_o[2:0];
    wire [2:0] aux_spec1 = aux_spec_tag_o[5:3];
    wire [5:0] aux_val0  = aux_arch_aux6_o[5:0];
    wire [5:0] aux_val1  = aux_arch_aux6_o[11:6];
    wire [5:0] aux_sm0   = aux_thread_spec_mask_o[5:0];
    wire [5:0] aux_sm1   = aux_thread_spec_mask_o[11:6];
    wire [5:0] aux_am0   = (aux_arch0 < 3'd6) ? (6'd1 << aux_arch0) : 6'd0;
    wire [5:0] aux_am1   = (aux_arch1 < 3'd6) ? (6'd1 << aux_arch1) : 6'd0;

    wire [2:0] af_ck_tag0   = af_ckpt_spec_tag[2:0];
    wire [2:0] af_ck_tag1   = af_ckpt_spec_tag[5:3];
    wire [5:0] af_ck_ymask0 = af_ckpt_ymask[5:0];
    wire [5:0] af_ck_ymask1 = af_ckpt_ymask[11:6];
    wire [1:0] af_ck_yck0   = af_ckpt_yckpts[1:0];
    wire [1:0] af_ck_yck1   = af_ckpt_yckpts[3:2];
    wire [5:0] af_ret_prom0 = af_ret_prom[5:0];
    wire [5:0] af_ret_prom1 = af_ret_prom[11:6];
    wire [2:0] af_lpost0    = af_lane_post_spec[2:0];
    wire [2:0] af_lpost1    = af_lane_post_spec[5:3];

    wire [5:0] af_prf_v0 = af_prf_val[5:0];
    wire [5:0] af_prf_v1 = af_prf_val[11:6];
    wire [5:0] af_prf_v2 = af_prf_val[17:12];
    wire [5:0] af_prf_v3 = af_prf_val[23:18];
    wire [5:0] af_prf_v4 = af_prf_val[29:24];
    wire [5:0] af_prf_v5 = af_prf_val[35:30];

    function automatic logic [5:0] get_prf_val(input logic [2:0] idx);
        case (idx)
            3'd0:    get_prf_val = af_prf_v0;
            3'd1:    get_prf_val = af_prf_v1;
            3'd2:    get_prf_val = af_prf_v2;
            3'd3:    get_prf_val = af_prf_v3;
            3'd4:    get_prf_val = af_prf_v4;
            default: get_prf_val = af_prf_v5;
        endcase
    endfunction

    wire [2:0] rtag0  = aux_ret_tag_i[2:0];
    wire [2:0] rtag1  = aux_ret_tag_i[5:3];
    wire       rtid0  = aux_ret_tid_i[0];
    wire       rtid1  = aux_ret_tid_i[1];
    wire       rfire0 = aux_ret_valid_i[0] && aux_ret_wr_i[0];
    wire       rfire1 = aux_ret_valid_i[1] && aux_ret_wr_i[1];

    always @(posedge clk_i) begin
        if (aux_wb_valid_i) begin
            assume (aux_wb_tag_i < 3'd6);
            assume (!aux_free_mask_o[aux_wb_tag_i]);
            assume (aux_wb_tag_i != aux_arch0);
            assume (aux_wb_tag_i != aux_arch1);
        end
        if (aux_ckpt_save_i) begin
            assume (!aux_ckpt_valid_o[aux_ckpt_save_id_i]);
            assume (aux_ckpt_save_tid_i == aux_alloc_tid_i);
        end
        if (aux_ckpt_restore_i) begin
            assume (aux_ckpt_valid_o[aux_ckpt_restore_id_i]);
        end
        if (rfire0) begin
            assume (rtag0 < 3'd6);
            assume (rtid0 ? aux_sm1[rtag0] : aux_sm0[rtag0]);
            assume (af_prf_ready[rtag0] || (aux_wb_valid_i && (aux_wb_tag_i == rtag0)));
            if (rtag0 == (rtid0 ? aux_spec1 : aux_spec0)) begin
                assume ((rtid0 ? aux_sm1 : aux_sm0) == (6'd1 << rtag0));
                assume (!(rfire1 && (rtid1 == rtid0)));
            end
            if (aux_ckpt_valid_o[0] && (af_ckpt_tid[0] == rtid0)) begin
                assume (!af_ck_ymask0[rtag0]);
                assume ((rtid0 ? aux_arch1 : aux_arch0) != af_ck_tag0);
                if (rtag0 == af_ck_tag0) begin
                    assume (((rtid0 ? aux_sm1 : aux_sm0) & ~af_ck_ymask0) == (6'd1 << rtag0));
                end
            end
            if (aux_ckpt_valid_o[1] && (af_ckpt_tid[1] == rtid0)) begin
                assume (!af_ck_ymask1[rtag0]);
                assume ((rtid0 ? aux_arch1 : aux_arch0) != af_ck_tag1);
                if (rtag0 == af_ck_tag1) begin
                    assume (((rtid0 ? aux_sm1 : aux_sm0) & ~af_ck_ymask1) == (6'd1 << rtag0));
                end
            end
        end
        if (rfire1) begin
            assume (rtag1 < 3'd6);
            assume (rtid1 ? aux_sm1[rtag1] : aux_sm0[rtag1]);
            assume (af_prf_ready[rtag1] || (aux_wb_valid_i && (aux_wb_tag_i == rtag1)));
            if (rfire0) assume (rtag1 != rtag0);
            if (rtag1 == (rtid1 ? aux_spec1 : aux_spec0)) begin
                if (rfire0 && (rtid0 == rtid1)) begin
                    assume ((rtid1 ? aux_sm1 : aux_sm0) == ((6'd1 << rtag0) | (6'd1 << rtag1)));
                end else begin
                    assume ((rtid1 ? aux_sm1 : aux_sm0) == (6'd1 << rtag1));
                end
            end
            if (aux_ckpt_valid_o[0] && (af_ckpt_tid[0] == rtid1)) begin
                assume (!af_ck_ymask0[rtag1]);
                assume ((rtid1 ? aux_arch1 : aux_arch0) != af_ck_tag0);
                if (rfire0 && (rtid0 == rtid1)) assume (rtag0 != af_ck_tag0);
                if (rtag1 == af_ck_tag0) begin
                    if (rfire0 && (rtid0 == rtid1)) begin
                        assume (((rtid1 ? aux_sm1 : aux_sm0) & ~af_ck_ymask0) == ((6'd1 << rtag0) | (6'd1 << rtag1)));
                    end else begin
                        assume (((rtid1 ? aux_sm1 : aux_sm0) & ~af_ck_ymask0) == (6'd1 << rtag1));
                    end
                end
            end
            if (aux_ckpt_valid_o[1] && (af_ckpt_tid[1] == rtid1)) begin
                assume (!af_ck_ymask1[rtag1]);
                assume ((rtid1 ? aux_arch1 : aux_arch0) != af_ck_tag1);
                if (rfire0 && (rtid0 == rtid1)) assume (rtag0 != af_ck_tag1);
                if (rtag1 == af_ck_tag1) begin
                    if (rfire0 && (rtid0 == rtid1)) begin
                        assume (((rtid1 ? aux_sm1 : aux_sm0) & ~af_ck_ymask1) == ((6'd1 << rtag0) | (6'd1 << rtag1)));
                    end else begin
                        assume (((rtid1 ? aux_sm1 : aux_sm0) & ~af_ck_ymask1) == (6'd1 << rtag1));
                    end
                end
            end
        end

        if (!rst_n_i) begin
            f_sh_ckpt_v        <= 2'b00;
            f_prev_aux_restore <= 1'b0;
            f_prev_aux_flush   <= 1'b0;
            f_prev_aux_csr_we  <= 1'b0;
        end else begin
            f_prev_aux_flush     <= aux_flush_i;
            f_prev_aux_flush_all <= aux_flush_all_i;
            f_prev_aux_flush_tid <= aux_flush_tid_i;
            f_prev_aux_csr_we    <= aux_csr_we_i;
            f_prev_aux_csr_tid   <= aux_csr_tid_i;
            f_prev_aux_csr_wdata <= aux_csr_wdata_i;

            if (af_do_restore && !af_flush_t_mask[af_restore_tid]) begin
                f_prev_aux_restore       <= 1'b1;
                f_prev_aux_restore_tid   <= af_restore_tid;
                f_prev_aux_restore_tag   <= aux_ckpt_restore_id_i ? f_sh_ckpt_tag1 : f_sh_ckpt_tag0;
                f_prev_aux_restore_ytags <= af_restore_ytags &
                                            ~(af_restore_tid ? af_ret_prom1 : af_ret_prom0);
                f_prev_aux_other_spec    <= af_restore_tid ? aux_spec0 : aux_spec1;
                f_prev_aux_other_arch    <= af_restore_tid ? aux_arch0 : aux_arch1;
                f_prev_aux_other_val     <= af_restore_tid ? aux_val0  : aux_val1;
                f_prev_aux_other_smask   <= af_restore_tid ? aux_sm0   : aux_sm1;
                f_prev_aux_other_no_upd  <= !(af_alloc_fire && (aux_alloc_tid_i == ~af_restore_tid)) &&
                                            !(rfire0 && (rtid0 == ~af_restore_tid)) &&
                                            !(rfire1 && (rtid1 == ~af_restore_tid)) &&
                                            !(aux_csr_we_i && (aux_csr_tid_i == ~af_restore_tid)) &&
                                            !af_flush_t_mask[~af_restore_tid];
            end else begin
                f_prev_aux_restore       <= 1'b0;
                f_prev_aux_other_no_upd  <= 1'b0;
            end

            begin : blk_sh_ckpt
                logic       do_sv;
                logic [2:0] sv_tag;
                do_sv = aux_ckpt_save_i && !af_flush_t_mask[aux_ckpt_save_tid_i] &&
                        !(af_do_restore && (af_restore_tid == aux_ckpt_save_tid_i));
                sv_tag = aux_ckpt_save_tid_i ? aux_spec1 : aux_spec0;
                if (af_alloc_fire && (aux_alloc_tid_i == aux_ckpt_save_tid_i)) begin
                    sv_tag = aux_ckpt_save_at_lane_en_i
                           ? (aux_ckpt_save_lane_i ? af_lpost1 : af_lpost0)
                           : af_alloc_post_spec;
                end

                if (do_sv && (aux_ckpt_save_id_i == 1'b0)) begin
                    f_sh_ckpt_v[0] <= 1'b1;
                    f_sh_ckpt_tid0 <= aux_ckpt_save_tid_i;
                    f_sh_ckpt_tag0 <= sv_tag;
                end else if (f_sh_ckpt_v[0]) begin
                    if (af_flush_t_mask[f_sh_ckpt_tid0] ||
                        aux_ckpt_release_mask_i[0] ||
                        (af_do_restore && ((aux_ckpt_restore_id_i == 1'b0) || af_restore_yckpts[0]))) begin
                        f_sh_ckpt_v[0] <= 1'b0;
                    end
                end

                if (do_sv && (aux_ckpt_save_id_i == 1'b1)) begin
                    f_sh_ckpt_v[1] <= 1'b1;
                    f_sh_ckpt_tid1 <= aux_ckpt_save_tid_i;
                    f_sh_ckpt_tag1 <= sv_tag;
                end else if (f_sh_ckpt_v[1]) begin
                    if (af_flush_t_mask[f_sh_ckpt_tid1] ||
                        aux_ckpt_release_mask_i[1] ||
                        (af_do_restore && ((aux_ckpt_restore_id_i == 1'b1) || af_restore_yckpts[1]))) begin
                        f_sh_ckpt_v[1] <= 1'b0;
                    end
                end
            end
        end

        if (f_past_valid && rst_n_i) begin
            // A1: Physical tag conservation & pairwise disjointness (0 tag leaks!)
            assert (aux_arch0 < 3'd6);
            assert (aux_arch1 < 3'd6);
            assert (aux_arch0 != aux_arch1);
            assert ((aux_am0 & aux_sm0) == 6'd0);
            assert ((aux_am0 & aux_sm1) == 6'd0);
            assert ((aux_am1 & aux_sm0) == 6'd0);
            assert ((aux_am1 & aux_sm1) == 6'd0);
            assert ((aux_sm0 & aux_sm1) == 6'd0);
            assert (((aux_am0 | aux_am1 | aux_sm0 | aux_sm1) & aux_free_mask_o) == 6'd0);
            assert ((aux_am0 | aux_am1 | aux_sm0 | aux_sm1 | aux_free_mask_o) == 6'b11_1111);

            assert (aux_spec0 < 3'd6);
            assert (aux_spec1 < 3'd6);
            assert (((6'd1 << aux_spec0) & (aux_am0 | aux_sm0)) != 6'd0);
            assert (((6'd1 << aux_spec1) & (aux_am1 | aux_sm1)) != 6'd0);
            if (aux_spec0 == aux_arch0) assert (aux_sm0 == 6'd0);
            if (aux_spec1 == aux_arch1) assert (aux_sm1 == 6'd0);

            // A5: Architectural tag ready & value coherence
            assert (af_prf_ready[aux_arch0] == 1'b1);
            assert (af_prf_ready[aux_arch1] == 1'b1);
            assert (get_prf_val(aux_arch0) == aux_val0);
            assert (get_prf_val(aux_arch1) == aux_val1);
            assert (aux_csr_rdata_o == (aux_csr_tid_i ? aux_val1 : aux_val0));

            // Inductive checkpoint structure invariants
            assert (f_sh_ckpt_v == aux_ckpt_valid_o);
            if (!aux_ckpt_valid_o[0]) begin
                assert (af_ck_ymask0 == 6'd0);
                assert (af_ck_yck0 == 2'd0);
            end else begin
                assert (af_ckpt_tid[0] == f_sh_ckpt_tid0);
                assert (af_ck_tag0 == f_sh_ckpt_tag0);
                assert (af_ck_tag0 < 3'd6);
                assert (!af_ck_yck0[0]);
                assert ((af_ck_ymask0 & ~(f_sh_ckpt_tid0 ? aux_sm1 : aux_sm0)) == 6'd0);
                assert (!af_ck_ymask0[af_ck_tag0]);
                assert (((6'd1 << af_ck_tag0) &
                         (f_sh_ckpt_tid0 ? (aux_am1 | aux_sm1) : (aux_am0 | aux_sm0))) != 6'd0);
                assert (((f_sh_ckpt_tid0 ? aux_spec1 : aux_spec0) == af_ck_tag0) ||
                        af_ck_ymask0[f_sh_ckpt_tid0 ? aux_spec1 : aux_spec0]);
                if (af_ck_tag0 == (f_sh_ckpt_tid0 ? aux_arch1 : aux_arch0)) begin
                    assert (((f_sh_ckpt_tid0 ? aux_sm1 : aux_sm0) & ~af_ck_ymask0) == 6'd0);
                end
                if (af_ck_tag0 == (f_sh_ckpt_tid0 ? aux_spec1 : aux_spec0)) begin
                    assert (af_ck_ymask0 == 6'd0);
                end
                if (af_ck_yck0[1]) begin
                    assert (aux_ckpt_valid_o[1]);
                    assert (f_sh_ckpt_tid1 == f_sh_ckpt_tid0);
                    assert (!af_ck_yck1[0]);
                    assert ((af_ck_ymask1 & ~af_ck_ymask0) == 6'd0);
                    assert ((af_ck_tag1 == af_ck_tag0) || af_ck_ymask0[af_ck_tag1]);
                    if (af_ck_tag1 == af_ck_tag0) assert (af_ck_ymask1 == af_ck_ymask0);
                end
            end
            if (!aux_ckpt_valid_o[1]) begin
                assert (af_ck_ymask1 == 6'd0);
                assert (af_ck_yck1 == 2'd0);
            end else begin
                assert (af_ckpt_tid[1] == f_sh_ckpt_tid1);
                assert (af_ck_tag1 == f_sh_ckpt_tag1);
                assert (af_ck_tag1 < 3'd6);
                assert (!af_ck_yck1[1]);
                assert ((af_ck_ymask1 & ~(f_sh_ckpt_tid1 ? aux_sm1 : aux_sm0)) == 6'd0);
                assert (!af_ck_ymask1[af_ck_tag1]);
                assert (((6'd1 << af_ck_tag1) &
                         (f_sh_ckpt_tid1 ? (aux_am1 | aux_sm1) : (aux_am0 | aux_sm0))) != 6'd0);
                assert (((f_sh_ckpt_tid1 ? aux_spec1 : aux_spec0) == af_ck_tag1) ||
                        af_ck_ymask1[f_sh_ckpt_tid1 ? aux_spec1 : aux_spec0]);
                if (af_ck_tag1 == (f_sh_ckpt_tid1 ? aux_arch1 : aux_arch0)) begin
                    assert (((f_sh_ckpt_tid1 ? aux_sm1 : aux_sm0) & ~af_ck_ymask1) == 6'd0);
                end
                if (af_ck_tag1 == (f_sh_ckpt_tid1 ? aux_spec1 : aux_spec0)) begin
                    assert (af_ck_ymask1 == 6'd0);
                end
                if (af_ck_yck1[0]) begin
                    assert (aux_ckpt_valid_o[0]);
                    assert (f_sh_ckpt_tid0 == f_sh_ckpt_tid1);
                    assert (!af_ck_yck0[1]);
                    assert ((af_ck_ymask0 & ~af_ck_ymask1) == 6'd0);
                    assert ((af_ck_tag0 == af_ck_tag1) || af_ck_ymask1[af_ck_tag0]);
                    if (af_ck_tag0 == af_ck_tag1) assert (af_ck_ymask0 == af_ck_ymask1);
                end
            end
            if (aux_ckpt_valid_o[0] && aux_ckpt_valid_o[1] && (af_ckpt_tid[0] == af_ckpt_tid[1])) begin
                assert (af_ck_yck0[1] ^ af_ck_yck1[0]);
            end

            // A2 & A3: 1-cycle branch-mispredict exact rollback + SMT isolation
            if (f_prev_rst_n && f_prev_aux_restore) begin
                assert ((f_prev_aux_restore_tid ? aux_spec1 : aux_spec0) == f_prev_aux_restore_tag);
                assert ((f_prev_aux_restore_ytags & ~aux_free_mask_o) == 6'd0);
                if (f_prev_aux_other_no_upd) begin
                    assert ((f_prev_aux_restore_tid ? aux_spec0 : aux_spec1) == f_prev_aux_other_spec);
                    assert ((f_prev_aux_restore_tid ? aux_arch0 : aux_arch1) == f_prev_aux_other_arch);
                    assert ((f_prev_aux_restore_tid ? aux_val0  : aux_val1)  == f_prev_aux_other_val);
                    assert ((f_prev_aux_restore_tid ? aux_sm0   : aux_sm1)   == f_prev_aux_other_smask);
                end
            end

            // A4: Full flush architectural recovery & S-mode CSR write
            if (f_prev_rst_n && f_prev_aux_flush) begin
                if (f_prev_aux_flush_all || !f_prev_aux_flush_tid) begin
                    assert (aux_spec0 == aux_arch0);
                    assert (aux_sm0 == 6'd0);
                end
                if (f_prev_aux_flush_all || f_prev_aux_flush_tid) begin
                    assert (aux_spec1 == aux_arch1);
                    assert (aux_sm1 == 6'd0);
                end
            end
            if (f_prev_rst_n && f_prev_aux_csr_we) begin
                assert ((f_prev_aux_csr_tid ? aux_val1 : aux_val0) == f_prev_aux_csr_wdata);
            end

`ifdef FORMAL_COVER
            cover (f_prev_rst_n && f_prev_aux_restore && (f_prev_aux_restore_ytags != 6'd0));
            cover (f_prev_rst_n && f_prev_aux_csr_we && (f_prev_aux_csr_wdata == 6'h2A));
`endif
        end
    end
`endif // FORMAL_AUX6

    // =========================================================================
    // 2. DUT V: Virtual-Memory L1I + I-TLB 16B Sliding Byte-Window Bridge
    // =========================================================================
`ifdef FORMAL_VMF
    wire        vmf_nat_req_ready_o;
    wire        vmf_nat_rsp_valid_o;
    wire [63:0] vmf_nat_rsp_data_o;
    wire        vmf_nat_rsp_fault_o;
    wire [4:0]  vmf_nat_rsp_fault_cause_o;
    wire [63:0] vmf_nat_rsp_fault_vaddr_o;
    wire        vmf_l1i_req_valid_o;
    wire [63:0] vmf_l1i_req_va_o;
    wire        vmf_rsp_ready_o;
    wire        vmf_native_bypass_o;
    wire        vmf_win_valid_o;
    wire [127:0] vmf_win_bytes_o;
    wire [4:0]  vmf_win_valid_bytes_o;
    wire [63:0] vmf_win_pc_o;
    wire        vmf_win_cross_page_o;
    wire [43:0] vmf_win_phys_page_o;
    wire [43:0] vmf_win_phys_page_hi_o;
    wire        vmf_win_phys_page_hi_valid_o;
    wire        vmf_win_exec_perm_ok_o;
    wire        vmf_win_tail_fault_o;
    wire        vmf_win_fault_o;
    wire [4:0]  vmf_win_fault_cause_o;
    wire [63:0] vmf_win_fault_vaddr_o;
    wire [5:0]  vmf_q_count_o;
    wire [1:0]  vmf_inflight_cnt_o;
    wire [31:0] vmf_beat_ctr_o;
    wire [31:0] vmf_flush_ctr_o;
    wire [31:0] vmf_fault_ctr_o;

    wire [7:0]  vf_mode_key_q;
    wire [63:0] vf_win_pc_q;
    wire [63:0] vf_fetch_va_q;
    wire        vf_q_fault_valid_q;
    wire [4:0]  vf_q_fault_cause_q;
    wire [63:0] vf_q_fault_vaddr_q;
    wire [1:0]  vf_slot_valid_q;
    wire [1:0]  vf_slot_live_q;
    wire [63:0] vf_slot_va0_q;
    wire [63:0] vf_slot_va1_q;
    wire [4:0]  vf_slot_add0_q;
    wire [4:0]  vf_slot_add1_q;
    wire        vf_slot_head_q;
    wire        vf_slot_tail_q;
    wire        vf_rsp_is_live_c;
    wire [63:0] vf_rsp_slot_va_c;
    wire [5:0]  vf_post_cons_cnt_c;
    wire        vf_flush_any_c;
    wire        vf_do_redirect_c;

    mosaic_chimera_vm_fetch #(
        .BEAT_BYTES  (8),
        .QUEUE_BYTES (32)
    ) u_vmf (
        .clk_i                   (clk_i),
        .rst_n_i                 (rst_n_i),
        .mode_key_i              (vmf_mode_key_i),
        .fetch_en_i              (vmf_fetch_en_i),
        .pg16k_en_i              (vmf_pg16k_en_i),
        .flush_i                 (vmf_flush_i),
        .redirect_valid_i        (vmf_redirect_valid_i),
        .redirect_pc_i           (vmf_redirect_pc_i),
        .bpu_pred_taken_i        (vmf_bpu_pred_taken_i),
        .bpu_pred_target_i       (vmf_bpu_pred_target_i),
        .fence_i_i               (vmf_fence_i_i),
        .smc_inv_valid_i         (vmf_smc_inv_valid_i),
        .smc_inv_addr_i          (vmf_smc_inv_addr_i),
        .nat_req_valid_i         (vmf_nat_req_valid_i),
        .nat_req_va_i            (vmf_nat_req_va_i),
        .nat_req_ready_o         (vmf_nat_req_ready_o),
        .nat_rsp_valid_o         (vmf_nat_rsp_valid_o),
        .nat_rsp_ready_i         (vmf_nat_rsp_ready_i),
        .nat_rsp_data_o          (vmf_nat_rsp_data_o),
        .nat_rsp_fault_o         (vmf_nat_rsp_fault_o),
        .nat_rsp_fault_cause_o   (vmf_nat_rsp_fault_cause_o),
        .nat_rsp_fault_vaddr_o   (vmf_nat_rsp_fault_vaddr_o),
        .l1i_req_valid_o         (vmf_l1i_req_valid_o),
        .l1i_req_ready_i         (vmf_l1i_req_ready_i),
        .l1i_req_va_o            (vmf_l1i_req_va_o),
        .rsp_valid_i             (vmf_rsp_valid_i),
        .rsp_ready_o             (vmf_rsp_ready_o),
        .rsp_data_i              (vmf_rsp_data_i),
        .rsp_phys_page_i         (vmf_rsp_phys_page_i),
        .page_fault_i            (vmf_page_fault_i),
        .pte_x_ok_i              (vmf_pte_x_ok_i),
        .fault_cause_i           (vmf_fault_cause_i),
        .fault_vaddr_i           (vmf_fault_vaddr_i),
        .native_bypass_o         (vmf_native_bypass_o),
        .win_valid_o             (vmf_win_valid_o),
        .win_bytes_o             (vmf_win_bytes_o),
        .win_valid_bytes_o       (vmf_win_valid_bytes_o),
        .win_pc_o                (vmf_win_pc_o),
        .win_cross_page_o        (vmf_win_cross_page_o),
        .win_phys_page_o         (vmf_win_phys_page_o),
        .win_phys_page_hi_o      (vmf_win_phys_page_hi_o),
        .win_phys_page_hi_valid_o(vmf_win_phys_page_hi_valid_o),
        .win_exec_perm_ok_o      (vmf_win_exec_perm_ok_o),
        .win_tail_fault_o        (vmf_win_tail_fault_o),
        .win_fault_o             (vmf_win_fault_o),
        .win_fault_cause_o       (vmf_win_fault_cause_o),
        .win_fault_vaddr_o       (vmf_win_fault_vaddr_o),
        .consume_valid_i         (vmf_consume_valid_i),
        .consume_len_i           (vmf_consume_len_i),
        .need_more_bytes_i       (vmf_need_more_bytes_i),
        .q_count_o               (vmf_q_count_o),
        .inflight_cnt_o          (vmf_inflight_cnt_o),
        .o_beat_accept_ctr_o     (vmf_beat_ctr_o),
        .o_flush_ctr_o           (vmf_flush_ctr_o),
        .o_fault_ctr_o           (vmf_fault_ctr_o),
        .f_mode_key_q_o          (vf_mode_key_q),
        .f_win_pc_q_o            (vf_win_pc_q),
        .f_fetch_va_q_o          (vf_fetch_va_q),
        .f_q_fault_valid_q_o     (vf_q_fault_valid_q),
        .f_q_fault_cause_q_o     (vf_q_fault_cause_q),
        .f_q_fault_vaddr_q_o     (vf_q_fault_vaddr_q),
        .f_slot_valid_q_o        (vf_slot_valid_q),
        .f_slot_live_q_o         (vf_slot_live_q),
        .f_slot_va0_q_o          (vf_slot_va0_q),
        .f_slot_va1_q_o          (vf_slot_va1_q),
        .f_slot_add0_q_o         (vf_slot_add0_q),
        .f_slot_add1_q_o         (vf_slot_add1_q),
        .f_slot_head_q_o         (vf_slot_head_q),
        .f_slot_tail_q_o         (vf_slot_tail_q),
        .f_rsp_is_live_c_o       (vf_rsp_is_live_c),
        .f_rsp_slot_va_c_o       (vf_rsp_slot_va_c),
        .f_post_cons_cnt_c_o     (vf_post_cons_cnt_c),
        .f_flush_any_c_o         (vf_flush_any_c),
        .f_do_redirect_c_o       (vf_do_redirect_c)
    );

    reg        f_prev_vmf_ptex_fault;
    reg [5:0]  f_prev_vmf_post_cons_cnt;
    reg        f_prev_vmf_flush;
    reg        f_prev_vmf_redir;
    reg [63:0] f_prev_vmf_redir_pc;

    initial begin
        f_prev_vmf_ptex_fault    = 1'b0;
        f_prev_vmf_post_cons_cnt = 6'd0;
        f_prev_vmf_flush         = 1'b0;
        f_prev_vmf_redir         = 1'b0;
        f_prev_vmf_redir_pc      = 64'd0;
    end

    wire        vmf_h     = vf_slot_head_q;
    wire        vmf_t     = ~vf_slot_head_q;
    wire        vmf_lh    = vf_slot_live_q[vmf_h];
    wire        vmf_lt    = vf_slot_live_q[vmf_t];
    wire [63:0] vmf_va_h  = vmf_h ? vf_slot_va1_q  : vf_slot_va0_q;
    wire [63:0] vmf_va_t  = vmf_t ? vf_slot_va1_q  : vf_slot_va0_q;
    wire [4:0]  vmf_add_h = vmf_h ? vf_slot_add1_q : vf_slot_add0_q;
    wire [4:0]  vmf_add_t = vmf_t ? vf_slot_add1_q : vf_slot_add0_q;
    wire [5:0]  vmf_live_bytes = (vf_slot_live_q[0] ? {1'b0, vf_slot_add0_q} : 6'd0) +
                                 (vf_slot_live_q[1] ? {1'b0, vf_slot_add1_q} : 6'd0);

    always @(posedge clk_i) begin
        assume ((vmf_fault_cause_i == 5'd0) || (vmf_fault_cause_i == 5'd12) || (vmf_fault_cause_i == 5'd20));
        if ((vmf_mode_key_i != 8'd0) && vmf_rsp_valid_i && (vmf_inflight_cnt_o != 2'd0)) begin
            assume ((vmf_fault_vaddr_i == 64'd0) || (vmf_fault_vaddr_i == vf_rsp_slot_va_c));
        end

        if (!rst_n_i) begin
            f_prev_vmf_ptex_fault <= 1'b0;
            f_prev_vmf_flush      <= 1'b0;
            f_prev_vmf_redir      <= 1'b0;
        end else begin
            f_prev_vmf_ptex_fault    <= (vmf_mode_key_i != 8'd0) && vf_rsp_is_live_c && !vmf_pte_x_ok_i;
            f_prev_vmf_post_cons_cnt <= vf_post_cons_cnt_c;
            f_prev_vmf_flush         <= (vmf_mode_key_i != 8'd0) && vf_flush_any_c;
            f_prev_vmf_redir         <= (vmf_mode_key_i != 8'd0) && vf_do_redirect_c;
            f_prev_vmf_redir_pc      <= vmf_redirect_pc_i;
        end

        if (f_past_valid && rst_n_i) begin
            // V1: mode_key == 0 -> 0-cycle transparent native RVA23 bypass
            if (vmf_mode_key_i == 8'd0) begin
                assert (vmf_native_bypass_o == 1'b1);
                assert (vmf_l1i_req_valid_o == vmf_nat_req_valid_i);
                assert (vmf_l1i_req_va_o    == vmf_nat_req_va_i);
                assert (vmf_nat_req_ready_o == vmf_l1i_req_ready_i);
                assert (vmf_rsp_ready_o     == vmf_nat_rsp_ready_i);
                assert (vmf_nat_rsp_valid_o == vmf_rsp_valid_i);
                assert (vmf_nat_rsp_data_o  == vmf_rsp_data_i);
                assert (vmf_win_valid_o     == 1'b0);
                assert (vmf_win_valid_bytes_o == 5'd0);
                assert (vmf_win_fault_o     == 1'b0);
                assert (vmf_win_exec_perm_ok_o == 1'b0);
                if (!vmf_pte_x_ok_i) begin
                    assert (vmf_nat_rsp_fault_o == 1'b1);
                end
            end else begin
                assert (vmf_native_bypass_o == 1'b0);
                assert (vmf_nat_req_ready_o == 1'b0);
                assert (vmf_nat_rsp_valid_o == 1'b0);
            end

            // V5 & Inductive queue/slot invariants
            assert (vmf_q_count_o <= 6'd32);
            assert (vmf_win_valid_bytes_o <= 5'd16);
            assert (vmf_inflight_cnt_o <= 2'd2);
            assert ((vf_slot_live_q & ~vf_slot_valid_q) == 2'b00);
            if (vmf_inflight_cnt_o == 2'd0) begin
                assert (vf_slot_valid_q == 2'b00);
                assert (vf_slot_head_q == vf_slot_tail_q);
            end else if (vmf_inflight_cnt_o == 2'd1) begin
                assert (vf_slot_valid_q[vmf_h] && !vf_slot_valid_q[vmf_t]);
                assert (vf_slot_head_q != vf_slot_tail_q);
            end else begin
                assert (vf_slot_valid_q == 2'b11);
                assert (vf_slot_head_q == vf_slot_tail_q);
                assert (!(vmf_lh && !vmf_lt));
            end
            if (vf_slot_live_q[0]) begin
                assert (vf_slot_add0_q == (5'd8 - {2'b00, vf_slot_va0_q[2:0]}));
            end
            if (vf_slot_live_q[1]) begin
                assert (vf_slot_add1_q == (5'd8 - {2'b00, vf_slot_va1_q[2:0]}));
            end
            assert (({1'b0, vmf_q_count_o} + {1'b0, vmf_live_bytes}) <= 7'd32);

            if (vf_mode_key_q == 8'd0) begin
                assert (vmf_q_count_o == 6'd0);
                assert (vmf_inflight_cnt_o == 2'd0);
                assert (vf_q_fault_valid_q == 1'b0);
            end else begin
                if (vf_q_fault_valid_q) begin
                    assert (vf_slot_live_q == 2'b00);
                    assert ((vf_q_fault_cause_q == 5'd12) || (vf_q_fault_cause_q == 5'd20));
                    assert (vf_q_fault_vaddr_q == (vf_win_pc_q + {58'd0, vmf_q_count_o}));
                end else begin
                    if (!vmf_lh && !vmf_lt) begin
                        assert (vf_fetch_va_q == (vf_win_pc_q + {58'd0, vmf_q_count_o}));
                    end else if (vmf_lh && !vmf_lt) begin
                        assert (vmf_va_h == (vf_win_pc_q + {58'd0, vmf_q_count_o}));
                        assert (vf_fetch_va_q == (vmf_va_h + {59'd0, vmf_add_h}));
                    end else if (!vmf_lh && vmf_lt) begin
                        assert (vmf_va_t == (vf_win_pc_q + {58'd0, vmf_q_count_o}));
                        assert (vf_fetch_va_q == (vmf_va_t + {59'd0, vmf_add_t}));
                    end else begin
                        assert (vmf_va_h == (vf_win_pc_q + {58'd0, vmf_q_count_o}));
                        assert (vmf_va_t == (vmf_va_h + {59'd0, vmf_add_h}));
                        assert (vf_fetch_va_q == (vmf_va_t + {59'd0, vmf_add_t}));
                    end
                end
            end

            // V2: Strict PTE.X rejection (never installs non-exec beat!)
            if (f_prev_rst_n && f_prev_vmf_ptex_fault && (vmf_mode_key_i != 8'd0)) begin
                assert (vmf_win_tail_fault_o == 1'b1);
                assert (vmf_q_count_o == f_prev_vmf_post_cons_cnt);
            end

            // V3: Cross-page 1..15B split reports exact 2nd-page fault VA (never win_pc!)
            if ((vmf_mode_key_i != 8'd0) && vmf_win_tail_fault_o && (vmf_q_count_o != 6'd0)) begin
                assert (vmf_win_fault_vaddr_o == (vmf_win_pc_o + {58'd0, vmf_q_count_o}));
                assert (vmf_win_fault_vaddr_o != vmf_win_pc_o);
                if (vmf_need_more_bytes_i) begin
                    assert (vmf_win_fault_o == 1'b1);
                    assert (vmf_win_exec_perm_ok_o == 1'b0);
                end else begin
                    assert (vmf_win_fault_o == 1'b0);
                    assert (vmf_win_exec_perm_ok_o == 1'b1);
                end
            end

            // V4: Clean flush / redirect / SMC / FENCE.I / mode_key switch reset
            if (f_prev_rst_n && f_prev_vmf_flush && (vmf_mode_key_i != 8'd0)) begin
                assert (vmf_q_count_o == 6'd0);
                assert (vmf_win_valid_o == 1'b0);
                assert (vmf_win_tail_fault_o == 1'b0);
                assert (vf_slot_live_q == 2'b00);
                if (f_prev_vmf_redir) begin
                    assert (vmf_win_pc_o == f_prev_vmf_redir_pc);
                end
            end

`ifdef FORMAL_COVER
            cover ((vmf_mode_key_i != 8'd0) && !vmf_pg16k_en_i && vmf_win_fault_o &&
                   (vmf_q_count_o >= 6'd4) && (vmf_q_count_o <= 6'd14) &&
                   (vmf_win_fault_vaddr_o[11:0] == 12'd0) &&
                   (vmf_win_fault_vaddr_o[63:12] != vmf_win_pc_o[63:12]));
            cover ((vmf_mode_key_i != 8'd0) && vmf_pg16k_en_i && vmf_win_cross_page_o &&
                   (vmf_win_valid_bytes_o == 5'd16) && vmf_win_phys_page_hi_valid_o);
`endif
        end
    end
`endif // FORMAL_VMF

    // =========================================================================
    // 3 & 4. DUT U (UOC Isolation) + DUT B (Atomic Guest Macro Boundary Bridge)
    // =========================================================================
`ifdef FORMAL_UOC_BRIDGE
    wire        uoc_lk_hit_o;
    wire [3:0]  uoc_lk_uop_valid_o;
    wire [3:0]  uoc_lk_uop_macro_first_o;
    wire [3:0]  uoc_lk_uop_macro_last_o;
    wire [3:0]  uoc_lk_uop_store_auth_o;
    wire        uoc_f_do_rf_we_o;
    wire        uoc_f_ctx_match_rf_o;
    wire        uoc_f_ctx_valid_o;
    wire [7:0]  uoc_f_ctx_mode_key_o;
    wire [7:0]  uoc_f_ctx_vmid_o;
    wire [15:0] uoc_f_ctx_asid_o;
    wire [31:0] uoc_f_ctx_pack_hash_o;
    wire [7:0]  uoc_f_ctx_decode_epoch_o;
    wire [15:0] uoc_f_ctx_code_gen_o;
    wire [31:0] uoc_f_ctx_va_hi_o;
    wire        uoc_f_valid_any_o;

    mosaic_chimera_uop_cache #(
        .ENTRIES    (2),
        .WAYS       (1),
        .EMIT_W     (4),
        .CALL_DEPTH (2),
        .FRAME_WIN  (1)
    ) u_uoc (
        .clk_i                    (clk_i),
        .rst_n_i                  (rst_n_i),
        .en_i                     (uoc_en_i),
        .stack_rat_en_i           (1'b0),
        .exec_perm_ok_i           (uoc_exec_perm_ok_i),
        .linmem_guard_en_i        (1'b0),
        .mode_key_i               (uoc_mode_key_i),
        .vmid_i                   (uoc_vmid_i),
        .asid_i                   (uoc_asid_i),
        .pack_hash_i              (uoc_pack_hash_i),
        .decode_epoch_i           (uoc_decode_epoch_i),
        .code_gen_i               (uoc_code_gen_i),
        .ztso_en_i                (1'b0),
        .linmem_en_i              (1'b0),
        .linmem_base_i            (64'd0),
        .linmem_limit_i           (64'd0),
        .inv_all_i                (uoc_inv_all_i),
        .coh_inv_valid_i          (uoc_coh_inv_valid_i),
        .coh_inv_pc_i             (64'd0),
        .lk_valid_i               (uoc_lk_valid_i),
        .lk_pc_i                  (uoc_lk_pc_i),
        .lk_sp_i                  (5'd0),
        .lk_canon_rat_ok_i        (1'b1),
        .lk_hit_o                 (uoc_lk_hit_o),
        .lk_uop_valid_o           (uoc_lk_uop_valid_o),
        .lk_uop_cls_o             (),
        .lk_uop_dom_o             (),
        .lk_uop_rd_o              (),
        .lk_uop_rs1_o             (),
        .lk_uop_rs2_o             (),
        .lk_uop_rs3_o             (),
        .lk_uop_op_o              (),
        .lk_uop_msz_o             (),
        .lk_uop_aux_o             (),
        .lk_uop_use_imm_o         (),
        .lk_uop_is_amo_o          (),
        .lk_uop_amo_aq_o          (),
        .lk_uop_amo_rl_o          (),
        .lk_uop_is_linmem_o       (),
        .lk_uop_bounds_ok_o       (),
        .lk_uop_oob_o             (),
        .lk_uop_flag0_o           (),
        .lk_uop_flag1_o           (),
        .lk_uop_ztso_o            (),
        .lk_uop_wr_aux6_o         (),
        .lk_uop_rd_aux6_o         (),
        .lk_uop_ext_alu_o         (),
        .lk_uop_macro_first_o     (uoc_lk_uop_macro_first_o),
        .lk_uop_macro_last_o      (uoc_lk_uop_macro_last_o),
        .lk_uop_store_auth_o      (uoc_lk_uop_store_auth_o),
        .lk_uop_imm_o             (),
        .lk_guest_bytes_o         (),
        .lk_guest_ops_o           (),
        .lk_sp_exit_o             (),
        .lk_tail_kind_o           (),
        .lk_fallthrough_pc_o      (),
        .lk_branch_tgt_pc_o       (),
        .lk_canon_rat_o           (),
        .lk_trace_has_br0_o       (),
        .lk_trace_br0_slot_o      (),
        .lk_trace_br0_pred_taken_o(),
        .lk_trace_br0_alt_pc_o    (),
        .lk_trace_br0_alt_sp_o    (),
        .lk_any_oob_o             (),
        .lk_oob_off_o             (),
        .rf_valid_i               (uoc_rf_valid_i),
        .rf_pc_i                  (uoc_rf_pc_i),
        .rf_sp_entry_i            (5'd0),
        .rf_sp_exit_i             (5'd0),
        .rf_guest_bytes_i         (7'd4),
        .rf_guest_ops_i           (4'd1),
        .rf_tail_kind_i           (3'd0),
        .rf_branch_tgt_pc_i       (64'd0),
        .rf_canon_rat_i           (1'b1),
        .rf_trace_has_br0_i       (1'b0),
        .rf_trace_br0_slot_i      (2'd0),
        .rf_trace_br0_pred_taken_i(1'b0),
        .rf_trace_br0_alt_pc_i    (64'd0),
        .rf_trace_br0_alt_sp_i    (5'd0),
        .rf_uop_valid_i           (uoc_rf_uop_valid_i),
        .rf_uop_cls_i             (12'd0),
        .rf_uop_dom_i             (8'd0),
        .rf_uop_rd_i              (24'd0),
        .rf_uop_rs1_i             (24'd0),
        .rf_uop_rs2_i             (24'd0),
        .rf_uop_rs3_i             (24'd0),
        .rf_uop_op_i              (24'd0),
        .rf_uop_msz_i             (12'd0),
        .rf_uop_aux_i             (12'd0),
        .rf_uop_use_imm_i         (4'd0),
        .rf_uop_is_amo_i          (4'd0),
        .rf_uop_amo_aq_i          (4'd0),
        .rf_uop_amo_rl_i          (4'd0),
        .rf_uop_is_linmem_i       (4'd0),
        .rf_uop_flag0_i           (4'd0),
        .rf_uop_flag1_i           (4'd0),
        .rf_uop_ztso_i            (4'd0),
        .rf_uop_wr_aux6_i         (4'd0),
        .rf_uop_rd_aux6_i         (4'd0),
        .rf_uop_ext_alu_i         (4'd0),
        .rf_uop_store_auth_i      (uoc_rf_uop_store_auth_i),
        .rf_uop_macro_cont_prev_i (uoc_rf_uop_macro_cont_prev_i),
        .rf_uop_macro_cont_next_i (uoc_rf_uop_macro_cont_next_i),
        .rf_uop_imm_i             (256'd0),
        .call_push_i              (1'b0),
        .call_pop_i               (1'b0),
        .call_ret_pc_i            (64'd0),
        .call_caller_sp_i         (5'd0),
        .call_ret_pc_o            (),
        .call_caller_sp_o         (),
        .call_win_id_o            (),
        .call_depth_o             (),
        .frame_spill_req_o        (),
        .frame_fill_req_o         (),
        .o_uc_hit_ctr_o           (),
        .o_uc_miss_ctr_o          (),
        .o_uc_fill_ctr_o          (),
        .o_uc_inv_ctr_o           (),
        .f_do_rf_we_o             (uoc_f_do_rf_we_o),
        .f_ctx_match_rf_o         (uoc_f_ctx_match_rf_o),
        .f_ctx_valid_o            (uoc_f_ctx_valid_o),
        .f_ctx_mode_key_o         (uoc_f_ctx_mode_key_o),
        .f_ctx_vmid_o             (uoc_f_ctx_vmid_o),
        .f_ctx_asid_o             (uoc_f_ctx_asid_o),
        .f_ctx_pack_hash_o        (uoc_f_ctx_pack_hash_o),
        .f_ctx_decode_epoch_o     (uoc_f_ctx_decode_epoch_o),
        .f_ctx_code_gen_o         (uoc_f_ctx_code_gen_o),
        .f_ctx_va_hi_o            (uoc_f_ctx_va_hi_o),
        .f_valid_any_o            (uoc_f_valid_any_o),
        .f_raw_uop_v_o            (),
        .f_hit_imm32_o            ()
    );

    wire        br_inj_en_o;
    wire        br_inj_valid_o;
    wire [2:0]  br_inj_count_o;
    wire [255:0] br_inj_pc_o;
    wire [1539:0] br_inj_ctl_o;
    wire [11:0] br_inj_len_o;
    wire [127:0] br_inj_bits_o;
    wire [3:0]  br_inj_sys_intercept_o;
    wire [3:0]  br_inj_cfi_trap_o;
    wire [7:0]  br_inj_cfi_kind_o;
    wire [3:0]  br_inj_tag_valid_o;
    wire [7:0]  br_inj_tag_pmm_o;
    wire [31:0] br_inj_tag_meta_o;
    wire        br_emit_ready_o;
    wire [15:0] br_inj_guest_len_o;
    wire [3:0]  br_inj_macro_first_o;
    wire [3:0]  br_inj_macro_last_o;
    wire [3:0]  br_inj_wr_aux6_o;
    wire [3:0]  br_inj_rd_aux6_o;

    mosaic_chimera_uop_bridge #(
        .EMIT_W     (4),
        .XLEN       (64),
        .REG_OUT_EN (1'b0)
    ) u_bridge (
        .chimera_active_i     (br_chimera_active_i),
        .emit_valid_i         (br_emit_valid_i),
        .emit_class_i         (br_emit_class_i),
        .emit_domain_i        (8'd0),
        .emit_rd_i            (br_emit_rd_i),
        .emit_rs1_i           (br_emit_rs1_i),
        .emit_rs2_i           (br_emit_rs2_i),
        .emit_rs3_i           (24'd0),
        .emit_imm_i           (256'd0),
        .emit_pc_i            (br_emit_pc_i),
        .emit_op_i            (br_emit_op_i),
        .emit_mem_size_i      (br_emit_msz_i),
        .emit_aux_ctrl_i      (12'd0),
        .emit_use_imm_i       (4'd0),
        .emit_is_amo_i        (br_emit_is_amo_i),
        .emit_amo_aq_i        (4'd0),
        .emit_amo_rl_i        (4'd0),
        .emit_is_ext_alu_i    (4'd0),
        .emit_op_flag0_i      (4'd0),
        .emit_op_flag1_i      (4'd0),
        .trap_valid_i         (br_trap_valid_i),
        .oob_trap_i           (br_oob_trap_i),
        .trap_pc_i            (br_trap_pc_i),
        .sys_intercept_mask_i (32'd0),
        .emit_sys_intercept_i (br_emit_sys_intercept_i),
        .cfi_trap_en_i        (1'b0),
        .cfi_trap_valid_i     (1'b0),
        .cfi_trap_kind_i      (2'd0),
        .emit_cfi_fail_i      (4'd0),
        .ptr_mask_en_i        (1'b0),
        .ptr_pmm_i            (2'd0),
        .emit_tag_meta_i      (32'd0),
        .emit_guest_len_i     (br_emit_guest_len_i),
        .emit_macro_first_i   (br_emit_macro_first_i),
        .emit_macro_last_i    (br_emit_macro_last_i),
        .emit_wr_aux6_i       (br_emit_wr_aux6_i),
        .emit_rd_aux6_i       (br_emit_rd_aux6_i),
        .guest_meta_pack_en_i (br_guest_meta_pack_en_i),
        .clk_i                (clk_i),
        .rst_n_i              (rst_n_i),
        .flush_i              (1'b0),
        .inj_ready_i          (1'b1),
        .inj_en_o             (br_inj_en_o),
        .inj_valid_o          (br_inj_valid_o),
        .inj_count_o          (br_inj_count_o),
        .inj_pc_o             (br_inj_pc_o),
        .inj_ctl_o            (br_inj_ctl_o),
        .inj_len_o            (br_inj_len_o),
        .inj_bits_o           (br_inj_bits_o),
        .inj_sys_intercept_o  (br_inj_sys_intercept_o),
        .inj_cfi_trap_o       (br_inj_cfi_trap_o),
        .inj_cfi_kind_o       (br_inj_cfi_kind_o),
        .inj_tag_valid_o      (br_inj_tag_valid_o),
        .inj_tag_pmm_o        (br_inj_tag_pmm_o),
        .inj_tag_meta_o       (br_inj_tag_meta_o),
        .emit_ready_o         (br_emit_ready_o),
        .inj_guest_len_o      (br_inj_guest_len_o),
        .inj_macro_first_o    (br_inj_macro_first_o),
        .inj_macro_last_o     (br_inj_macro_last_o),
        .inj_wr_aux6_o        (br_inj_wr_aux6_o),
        .inj_rd_aux6_o        (br_inj_rd_aux6_o)
    );

    reg        f_uoc_sh_valid;
    reg [7:0]  f_uoc_sh_mode_key;
    reg [7:0]  f_uoc_sh_vmid;
    reg [15:0] f_uoc_sh_asid;
    reg [31:0] f_uoc_sh_pack_hash;
    reg [7:0]  f_uoc_sh_epoch;
    reg [15:0] f_uoc_sh_code_gen;
    reg [31:0] f_uoc_sh_va_hi;

    initial begin
        f_uoc_sh_valid     = 1'b0;
        f_uoc_sh_mode_key  = 8'd0;
        f_uoc_sh_vmid      = 8'd0;
        f_uoc_sh_asid      = 16'd0;
        f_uoc_sh_pack_hash = 32'd0;
        f_uoc_sh_epoch     = 8'd0;
        f_uoc_sh_code_gen  = 16'd0;
        f_uoc_sh_va_hi     = 32'd0;
    end

    always @(posedge clk_i) begin
        assume ((uoc_rf_uop_store_auth_i & uoc_rf_uop_macro_cont_next_i) == 4'b0000);

        if (!rst_n_i) begin
            f_uoc_sh_valid <= 1'b0;
        end else if (!(uoc_inv_all_i || uoc_coh_inv_valid_i) && uoc_f_do_rf_we_o && !uoc_f_ctx_match_rf_o) begin
            f_uoc_sh_valid     <= 1'b1;
            f_uoc_sh_mode_key  <= uoc_mode_key_i;
            f_uoc_sh_vmid      <= uoc_vmid_i;
            f_uoc_sh_asid      <= uoc_asid_i;
            f_uoc_sh_pack_hash <= uoc_pack_hash_i;
            f_uoc_sh_epoch     <= uoc_decode_epoch_i;
            f_uoc_sh_code_gen  <= uoc_code_gen_i;
            f_uoc_sh_va_hi     <= uoc_rf_pc_i[63:32];
        end

        if (f_past_valid && rst_n_i) begin
            // U1: UOC context isolation
            assert (f_uoc_sh_valid == uoc_f_ctx_valid_o);
            if (uoc_f_ctx_valid_o) begin
                assert (f_uoc_sh_mode_key  == uoc_f_ctx_mode_key_o);
                assert (f_uoc_sh_vmid      == uoc_f_ctx_vmid_o);
                assert (f_uoc_sh_asid      == uoc_f_ctx_asid_o);
                assert (f_uoc_sh_pack_hash == uoc_f_ctx_pack_hash_o);
                assert (f_uoc_sh_epoch     == uoc_f_ctx_decode_epoch_o);
                assert (f_uoc_sh_code_gen  == uoc_f_ctx_code_gen_o);
                assert (f_uoc_sh_va_hi     == uoc_f_ctx_va_hi_o);
            end
            if (!uoc_f_ctx_valid_o) begin
                assert (!uoc_f_valid_any_o);
            end
            if (uoc_lk_hit_o) begin
                assert (uoc_en_i && uoc_exec_perm_ok_i && !uoc_inv_all_i && !uoc_coh_inv_valid_i);
                assert (uoc_f_ctx_valid_o);
                assert (uoc_mode_key_i     == f_uoc_sh_mode_key);
                assert (uoc_vmid_i         == f_uoc_sh_vmid);
                assert (uoc_asid_i         == f_uoc_sh_asid);
                assert (uoc_pack_hash_i    == f_uoc_sh_pack_hash);
                assert (uoc_decode_epoch_i == f_uoc_sh_epoch);
                assert (uoc_code_gen_i     == f_uoc_sh_code_gen);
                assert (uoc_lk_pc_i[63:32] == f_uoc_sh_va_hi);
                for (int unsigned k = 0; k < 4; k = k + 1) begin
                    if (uoc_lk_uop_valid_o[k] && !uoc_lk_uop_macro_last_o[k]) begin
                        assert (!uoc_lk_uop_store_auth_o[k]);
                    end
                end
            end

            // B1..B5: Bridge atomic macro boundary & exact guest_len + cause=22
            if (!br_chimera_active_i) begin
                assert (!br_inj_en_o);
                assert (!br_inj_valid_o);
                assert (br_inj_count_o == 3'd0);
            end else begin
                if (br_trap_valid_i && br_oob_trap_i) begin
                    assert (br_inj_valid_o);
                    assert (br_inj_count_o == 3'd1);
                    assert (br_inj_pc_o[63:0] == br_trap_pc_i);
                    assert (br_inj_bits_o[31:0] == 32'h0000_0073);
                end else if (!br_trap_valid_i) begin
                    if (br_emit_valid_i[0] &&
                        !((br_emit_class_i[2:0] == 3'd5) && br_emit_sys_intercept_i[0]) &&
                        !br_emit_macro_last_i[0] &&
                        ((br_emit_class_i[2:0] == 3'd4) ||
                         ((br_emit_class_i[2:0] == 3'd3) && br_emit_is_amo_i[0]))) begin
                        assert (br_inj_valid_o);
                        assert (br_inj_count_o == 3'd1);
                        assert (br_inj_bits_o[31:0] == 32'h0000_0073);
                        assert (br_inj_macro_first_o[0] == 1'b1);
                        assert (br_inj_macro_last_o[0] == 1'b1);
                    end

                    if (br_emit_valid_i[0] && (br_emit_class_i[2:0] == 3'd5) &&
                        br_emit_sys_intercept_i[0]) begin
                        assert (br_inj_valid_o);
                        assert (br_inj_count_o == 3'd1);
                        assert (br_inj_sys_intercept_o[0] == 1'b1);
                        assert (br_inj_pc_o[63:0] == br_emit_pc_i[63:0]);
                        if (br_guest_meta_pack_en_i) begin
                            assert (br_inj_bits_o[31:16] == 16'h4348);
                            assert (br_inj_bits_o[12] == 1'b1);
                        end else begin
                            assert (br_inj_bits_o[31:0] == 32'h0000_0073);
                        end
                        assert (br_inj_macro_first_o[0] == 1'b1);
                        assert (br_inj_macro_last_o[0] == 1'b1);
                    end

                    if (br_emit_valid_i[0] &&
                        (br_emit_class_i[2:0] == 3'd0) && (br_emit_op_i[5:0] == 6'd0)) begin
                        assert (br_inj_valid_o);
                        assert (br_inj_pc_o[63:0] == br_emit_pc_i[63:0]);
                        assert (br_inj_guest_len_o[3:0] ==
                                ((br_emit_guest_len_i[3:0] == 4'd0) ? 4'd4 : br_emit_guest_len_i[3:0]));
                        assert (br_inj_guest_len_o[3:0] != 4'd0);
                        assert (br_inj_macro_first_o[0] == br_emit_macro_first_i[0]);
                        assert (br_inj_macro_last_o[0]  == br_emit_macro_last_i[0]);
                        assert (br_inj_wr_aux6_o[0]     == br_emit_wr_aux6_i[0]);
                        assert (br_inj_rd_aux6_o[0]     == br_emit_rd_aux6_i[0]);
                        if (br_guest_meta_pack_en_i) begin
                            assert (br_inj_bits_o[31:16] == 16'h4348);
                            assert (br_inj_bits_o[3:0]   == br_inj_guest_len_o[3:0]);
                        end
                    end
                end
            end

`ifdef FORMAL_COVER
            cover (uoc_lk_hit_o);
            cover (br_chimera_active_i && br_inj_valid_o && (br_inj_guest_len_o[3:0] == 4'd15) &&
                   br_inj_wr_aux6_o[0] && br_inj_macro_first_o[0] && !br_inj_macro_last_o[0]);
            cover (br_chimera_active_i && br_inj_valid_o && br_inj_sys_intercept_o[0]);
`endif
        end
    end
`endif // FORMAL_UOC_BRIDGE

endmodule

`default_nettype wire
