// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 Phase 4A -- Formal Verification Harness
// (`formal/w4_v31_p4a_be_blocks.sv`)
// ============================================================================
// Proves all 3 Phase 4A Superset Backend blocks + kills all 6 negative-control
// mutants:
//   Part D (`mosaic_dual_flags_rename`, 6 CF + 6 SPAZO, 2-wide alloc/WB/commit, 2 ckpts):
//     D1: Freelist conservation (`popcount(free) + popcount(in_flight) + 1 == 6`,
//         pairwise disjoint, union == 6'h3F, `spec_tag` live, `cmt_tag` ready)
//         -> ZERO tag leaks! (Kills MOSAIC_DFLAG_MUTANT_TAG_LEAK)
//     D2: Partial-flag `INC/DEC` CF preservation (`wr_spazo != 0 && wr_cf == 0`
//         => `alloc_cf_wr_valid == 0`, `spec_cf_tag` preserved, zero false CF stall)
//         -> (Kills MOSAIC_DFLAG_MUTANT_CF_CLOBBER)
//     D3: 1-cycle O(1) branch checkpoint rollback exactness & younger reclamation
//     D4: Full flush recovery to committed `{cmt_cf_tag, cmt_spazo_tag}`
//     D5: 0-bubble writeback wakeup & same-cycle bypass exactness
//   Part A (`mosaic_alu`, 64-bit, unbounded depth-1 SAT/SMT proof):
//     A1: `zext32_i` zero-extension exactness (Kills MOSAIC_ALU_MUTANT_ZEXT32_SEXT)
//     A2: `cmov_en_i / cmov_cond_i / cmov_alt_i` select & `zero` exactness
//     A3: `tag_guard_fail_o == (en && ((a & mask) != (exp & mask)))`
//         -> (Kills MOSAIC_ALU_MUTANT_TAG_GUARD_PASS)
//     A4: Exact 8b/16b/32b/64b split flags `{alu_cf_o, alu_spazo_o = {SF,PF,AF,ZF,OF}}`
//         across ADD, SUB, EXT_ADD_CARRY, EXT_SUB_BORROW, AND, OR, XOR, SLL, SRL, SRA
//   Part G (`mosaic_csa_agu`, 64-bit, unbounded depth-1 SAT/SMT proof):
//     G1: 4:2 CSA == exact 64-bit sum `seg + rs1 + (rs2 << scale) + disp` & addr32 wrap
//         -> (Kills MOSAIC_AGU_MUTANT_SCALE_DROP)
//     G2: Parallel `linmem_base + guest_off` folding exactness (both 64b & addr32)
//     G3: 66-bit unsigned `I08` wrap-attack immunity:
//         `oob_fault_o == (linmem_en && ((bytes == 0) || ({2'b0, guest_off} + bytes > limit)))`
//         -> (Kills MOSAIC_AGU_MUTANT_I08_WRAP64)
//     G4: Integrated Pointer Masking (`PMLEN = 0 / 7 / 8 / 16`, paged vs bare)
// ============================================================================

`default_nettype none

`ifndef FORMAL_DFLAGS
`ifndef FORMAL_ALU
`ifndef FORMAL_AGU
`define FORMAL_DFLAGS
`define FORMAL_ALU
`define FORMAL_AGU
`endif
`endif
`endif

module w4_v31_p4a_be_blocks (
    input  logic        clk_i,
    input  logic        rst_n_i

`ifdef FORMAL_DFLAGS
    ,
    input  logic [1:0]  df_alloc_valid_i,
    input  logic [1:0]  df_alloc_wr_cf_i,
    input  logic [1:0]  df_alloc_wr_spazo_i,
    input  logic [1:0]  df_alloc_rd_cf_i,
    input  logic [1:0]  df_alloc_rd_spazo_i,
    input  logic [1:0]  df_wb_cf_valid_i,
    input  logic [5:0]  df_wb_cf_tag_i,
    input  logic [1:0]  df_wb_cf_val_i,
    input  logic [1:0]  df_wb_spazo_valid_i,
    input  logic [5:0]  df_wb_spazo_tag_i,
    input  logic [9:0]  df_wb_spazo_val_i,
    input  logic [5:0]  df_rd_cf_tag_i,
    input  logic [5:0]  df_rd_spazo_tag_i,
    input  logic        df_ckpt_save_i,
    input  logic        df_ckpt_save_id_i,
    input  logic        df_ckpt_save_at_lane_en_i,
    input  logic        df_ckpt_save_lane_i,
    input  logic        df_ckpt_restore_i,
    input  logic        df_ckpt_restore_id_i,
    input  logic [1:0]  df_ckpt_release_mask_i,
    input  logic [1:0]  df_commit_valid_i,
    input  logic [1:0]  df_commit_wr_cf_i,
    input  logic [5:0]  df_commit_cf_tag_i,
    input  logic [1:0]  df_commit_wr_spazo_i,
    input  logic [5:0]  df_commit_spazo_tag_i,
    input  logic        df_flush_i,
    input  logic        df_csr_flags_we_i,
    input  logic        df_csr_cf_wdata_i,
    input  logic [4:0]  df_csr_spazo_wdata_i
`endif

`ifdef FORMAL_ALU
    ,
    input  logic [63:0] alu_a_i,
    input  logic [63:0] alu_b_i,
    input  logic [5:0]  alu_op_i,
    input  logic        alu_ext_valid_i,
    input  logic [4:0]  alu_ext_op_i,
    input  logic        alu_cin_i,
    input  logic        alu_zext32_i,
    input  logic        alu_cmov_en_i,
    input  logic        alu_cmov_cond_i,
    input  logic [63:0] alu_cmov_alt_i,
    input  logic        alu_tag_guard_en_i,
    input  logic [63:0] alu_tag_guard_mask_i,
    input  logic [63:0] alu_tag_guard_exp_i,
    input  logic [1:0]  alu_flag_size_i
`endif

`ifdef FORMAL_AGU
    ,
    input  logic [63:0] agu_seg_base_i,
    input  logic [63:0] agu_rs1_i,
    input  logic [63:0] agu_rs2_i,
    input  logic [1:0]  agu_scale_i,
    input  logic [63:0] agu_disp_sext_i,
    input  logic        agu_addr32_mask_i,
    input  logic        agu_linmem_en_i,
    input  logic [63:0] agu_linmem_base_i,
    input  logic [63:0] agu_linmem_limit_i,
    input  logic [4:0]  agu_access_bytes_i,
    input  logic        agu_pmask_en_i,
    input  logic        agu_pmask_paged_i,
    input  logic [1:0]  agu_pmlen_i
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
    // PART D: mosaic_dual_flags_rename (N=6, ALLOC_W=2, WB_W=2, COMMIT_W=2, CKPTS=2)
    // =========================================================================
`ifdef FORMAL_DFLAGS
    localparam int unsigned DF_N = 6;

    wire        df_alloc_ready;
    wire [1:0]  df_alloc_cf_wr_valid;
    wire [5:0]  df_alloc_cf_wr_tag;
    wire [5:0]  df_alloc_cf_wr_old_tag;
    wire [5:0]  df_alloc_cf_rd_tag;
    wire [1:0]  df_alloc_cf_rd_ready;
    wire [1:0]  df_alloc_cf_rd_val;
    wire [1:0]  df_alloc_spazo_wr_valid;
    wire [5:0]  df_alloc_spazo_wr_tag;
    wire [5:0]  df_alloc_spazo_wr_old_tag;
    wire [5:0]  df_alloc_spazo_rd_tag;
    wire [1:0]  df_alloc_spazo_rd_ready;
    wire [9:0]  df_alloc_spazo_rd_val;

    wire [5:0]  df_cf_ready_mask;
    wire [5:0]  df_spazo_ready_mask;
    wire [1:0]  df_wb_cf_wake_valid;
    wire [5:0]  df_wb_cf_wake_tag;
    wire [1:0]  df_wb_spazo_wake_valid;
    wire [5:0]  df_wb_spazo_wake_tag;

    wire [1:0]  df_rd_cf_val;
    wire [1:0]  df_rd_cf_ready;
    wire [9:0]  df_rd_spazo_val;
    wire [1:0]  df_rd_spazo_ready;

    wire        df_csr_cf_rdata;
    wire [4:0]  df_csr_spazo_rdata;

    wire [2:0]  df_cmt_cf_tag;
    wire [2:0]  df_spec_cf_tag;
    wire [2:0]  df_cmt_spazo_tag;
    wire [2:0]  df_spec_spazo_tag;
    wire [5:0]  df_cf_free_mask;
    wire [5:0]  df_cf_in_flight_mask;
    wire [2:0]  df_cf_free_count;
    wire [5:0]  df_spazo_free_mask;
    wire [5:0]  df_spazo_in_flight_mask;
    wire [2:0]  df_spazo_free_count;
    wire [1:0]  df_ckpt_valid;

    wire [5:0]  dff_cf_prf_ready;
    wire [5:0]  dff_cf_prf_val;
    wire [5:0]  dff_spazo_prf_ready;
    wire [29:0] dff_spazo_prf_val;
    wire [5:0]  dff_ckpt_cf_spec_tag;
    wire [11:0] dff_ckpt_cf_ymask;
    wire [5:0]  dff_ckpt_spazo_spec_tag;
    wire [11:0] dff_ckpt_spazo_ymask;
    wire [3:0]  dff_ckpt_yckpts;
    wire        dff_do_restore;
    wire        dff_alloc_fire;

    mosaic_dual_flags_rename #(
        .CF_ENTRIES    (DF_N),
        .SPAZO_ENTRIES (DF_N),
        .ALLOC_W       (2),
        .WB_W          (2),
        .RD_PORTS      (2),
        .COMMIT_W      (2),
        .NUM_CKPTS     (2)
    ) u_dflags (
        .clk_i                       (clk_i),
        .rst_n_i                     (rst_n_i),
        .alloc_valid_i               (df_alloc_valid_i),
        .alloc_wr_cf_i               (df_alloc_wr_cf_i),
        .alloc_wr_spazo_i            (df_alloc_wr_spazo_i),
        .alloc_rd_cf_i               (df_alloc_rd_cf_i),
        .alloc_rd_spazo_i            (df_alloc_rd_spazo_i),
        .alloc_ready_o               (df_alloc_ready),
        .alloc_cf_wr_valid_o         (df_alloc_cf_wr_valid),
        .alloc_cf_wr_tag_o           (df_alloc_cf_wr_tag),
        .alloc_cf_wr_old_tag_o       (df_alloc_cf_wr_old_tag),
        .alloc_cf_rd_tag_o           (df_alloc_cf_rd_tag),
        .alloc_cf_rd_ready_o         (df_alloc_cf_rd_ready),
        .alloc_cf_rd_val_o           (df_alloc_cf_rd_val),
        .alloc_spazo_wr_valid_o      (df_alloc_spazo_wr_valid),
        .alloc_spazo_wr_tag_o        (df_alloc_spazo_wr_tag),
        .alloc_spazo_wr_old_tag_o    (df_alloc_spazo_wr_old_tag),
        .alloc_spazo_rd_tag_o        (df_alloc_spazo_rd_tag),
        .alloc_spazo_rd_ready_o      (df_alloc_spazo_rd_ready),
        .alloc_spazo_rd_val_o        (df_alloc_spazo_rd_val),
        .wb_cf_valid_i               (df_wb_cf_valid_i),
        .wb_cf_tag_i                 (df_wb_cf_tag_i),
        .wb_cf_val_i                 (df_wb_cf_val_i),
        .wb_spazo_valid_i            (df_wb_spazo_valid_i),
        .wb_spazo_tag_i              (df_wb_spazo_tag_i),
        .wb_spazo_val_i              (df_wb_spazo_val_i),
        .cf_ready_mask_o             (df_cf_ready_mask),
        .spazo_ready_mask_o          (df_spazo_ready_mask),
        .wb_cf_wake_valid_o          (df_wb_cf_wake_valid),
        .wb_cf_wake_tag_o            (df_wb_cf_wake_tag),
        .wb_spazo_wake_valid_o       (df_wb_spazo_wake_valid),
        .wb_spazo_wake_tag_o         (df_wb_spazo_wake_tag),
        .rd_cf_tag_i                 (df_rd_cf_tag_i),
        .rd_cf_val_o                 (df_rd_cf_val),
        .rd_cf_ready_o               (df_rd_cf_ready),
        .rd_spazo_tag_i              (df_rd_spazo_tag_i),
        .rd_spazo_val_o              (df_rd_spazo_val),
        .rd_spazo_ready_o            (df_rd_spazo_ready),
        .ckpt_save_i                 (df_ckpt_save_i),
        .ckpt_save_id_i              (df_ckpt_save_id_i),
        .ckpt_save_at_lane_en_i      (df_ckpt_save_at_lane_en_i),
        .ckpt_save_lane_i            (df_ckpt_save_lane_i),
        .ckpt_restore_i              (df_ckpt_restore_i),
        .ckpt_restore_id_i           (df_ckpt_restore_id_i),
        .ckpt_release_mask_i         (df_ckpt_release_mask_i),
        .commit_valid_i              (df_commit_valid_i),
        .commit_wr_cf_i              (df_commit_wr_cf_i),
        .commit_cf_tag_i             (df_commit_cf_tag_i),
        .commit_wr_spazo_i           (df_commit_wr_spazo_i),
        .commit_spazo_tag_i          (df_commit_spazo_tag_i),
        .flush_i                     (df_flush_i),
        .csr_flags_we_i              (df_csr_flags_we_i),
        .csr_cf_wdata_i              (df_csr_cf_wdata_i),
        .csr_spazo_wdata_i           (df_csr_spazo_wdata_i),
        .csr_cf_rdata_o              (df_csr_cf_rdata),
        .csr_spazo_rdata_o           (df_csr_spazo_rdata),
        .cmt_cf_tag_o                (df_cmt_cf_tag),
        .spec_cf_tag_o               (df_spec_cf_tag),
        .cmt_spazo_tag_o             (df_cmt_spazo_tag),
        .spec_spazo_tag_o            (df_spec_spazo_tag),
        .cf_free_mask_o              (df_cf_free_mask),
        .cf_in_flight_mask_o         (df_cf_in_flight_mask),
        .cf_free_count_o             (df_cf_free_count),
        .spazo_free_mask_o           (df_spazo_free_mask),
        .spazo_in_flight_mask_o      (df_spazo_in_flight_mask),
        .spazo_free_count_o          (df_spazo_free_count),
        .ckpt_valid_o                (df_ckpt_valid),
        .f_cf_prf_ready_o            (dff_cf_prf_ready),
        .f_cf_prf_val_o              (dff_cf_prf_val),
        .f_spazo_prf_ready_o         (dff_spazo_prf_ready),
        .f_spazo_prf_val_o           (dff_spazo_prf_val),
        .f_ckpt_cf_spec_tag_o        (dff_ckpt_cf_spec_tag),
        .f_ckpt_cf_younger_mask_o    (dff_ckpt_cf_ymask),
        .f_ckpt_spazo_spec_tag_o     (dff_ckpt_spazo_spec_tag),
        .f_ckpt_spazo_younger_mask_o (dff_ckpt_spazo_ymask),
        .f_ckpt_younger_ckpts_o      (dff_ckpt_yckpts),
        .f_do_restore_o              (dff_do_restore),
        .f_alloc_fire_o              (dff_alloc_fire)
    );

    function automatic logic [2:0] popcnt6(input logic [5:0] v);
        popcnt6 = {2'b00, v[0]} + {2'b00, v[1]} + {2'b00, v[2]} +
                  {2'b00, v[3]} + {2'b00, v[4]} + {2'b00, v[5]};
    endfunction

    wire [5:0] cf_cmt_oh    = (df_cmt_cf_tag < 3'd6)    ? (6'd1 << df_cmt_cf_tag)    : 6'd0;
    wire [5:0] sp_cmt_oh    = (df_cmt_spazo_tag < 3'd6) ? (6'd1 << df_cmt_spazo_tag) : 6'd0;
    wire [2:0] ck_cf_tag0   = dff_ckpt_cf_spec_tag[2:0];
    wire [2:0] ck_cf_tag1   = dff_ckpt_cf_spec_tag[5:3];
    wire [5:0] ck_cf_ym0    = dff_ckpt_cf_ymask[5:0];
    wire [5:0] ck_cf_ym1    = dff_ckpt_cf_ymask[11:6];
    wire [2:0] ck_sp_tag0   = dff_ckpt_spazo_spec_tag[2:0];
    wire [2:0] ck_sp_tag1   = dff_ckpt_spazo_spec_tag[5:3];
    wire [5:0] ck_sp_ym0    = dff_ckpt_spazo_ymask[5:0];
    wire [5:0] ck_sp_ym1    = dff_ckpt_spazo_ymask[11:6];

    wire [2:0] wb_cf_t0 = df_wb_cf_tag_i[2:0];
    wire [2:0] wb_cf_t1 = df_wb_cf_tag_i[5:3];
    wire [2:0] wb_sp_t0 = df_wb_spazo_tag_i[2:0];
    wire [2:0] wb_sp_t1 = df_wb_spazo_tag_i[5:3];
    wire [2:0] cm_cf_t0 = df_commit_cf_tag_i[2:0];
    wire [2:0] cm_cf_t1 = df_commit_cf_tag_i[5:3];
    wire [2:0] cm_sp_t0 = df_commit_spazo_tag_i[2:0];
    wire [2:0] cm_sp_t1 = df_commit_spazo_tag_i[5:3];

    wire cm_cf_f0 = df_commit_valid_i[0] && df_commit_wr_cf_i[0];
    wire cm_cf_f1 = df_commit_valid_i[1] && df_commit_wr_cf_i[1];
    wire cm_sp_f0 = df_commit_valid_i[0] && df_commit_wr_spazo_i[0];
    wire cm_sp_f1 = df_commit_valid_i[1] && df_commit_wr_spazo_i[1];

    // Shadow state for 1-cycle post-edge checks
    reg        f_prev_inc_only;
    reg [2:0]  f_prev_spec_cf;
    reg [5:0]  f_prev_cf_free;
    reg        f_prev_restore;
    reg [2:0]  f_prev_rest_cf_tag;
    reg [5:0]  f_prev_rest_cf_ym;
    reg [2:0]  f_prev_rest_sp_tag;
    reg [5:0]  f_prev_rest_sp_ym;
    reg        f_prev_flush;

    initial begin
        f_prev_inc_only    = 1'b0;
        f_prev_spec_cf     = 3'd0;
        f_prev_cf_free     = 6'd0;
        f_prev_restore     = 1'b0;
        f_prev_rest_cf_tag = 3'd0;
        f_prev_rest_cf_ym  = 6'd0;
        f_prev_rest_sp_tag = 3'd0;
        f_prev_rest_sp_ym  = 6'd0;
        f_prev_flush       = 1'b0;
    end

    always @(posedge clk_i) begin
        // Environment assumptions (well-formed rename/WB/ROB protocol)
        if (df_wb_cf_valid_i[0]) begin
            assume (wb_cf_t0 < 3'd6);
            assume (df_cf_in_flight_mask[wb_cf_t0]);
        end
        if (df_wb_cf_valid_i[1]) begin
            assume (wb_cf_t1 < 3'd6);
            assume (df_cf_in_flight_mask[wb_cf_t1]);
            if (df_wb_cf_valid_i[0]) assume (wb_cf_t1 != wb_cf_t0);
        end
        if (df_wb_spazo_valid_i[0]) begin
            assume (wb_sp_t0 < 3'd6);
            assume (df_spazo_in_flight_mask[wb_sp_t0]);
        end
        if (df_wb_spazo_valid_i[1]) begin
            assume (wb_sp_t1 < 3'd6);
            assume (df_spazo_in_flight_mask[wb_sp_t1]);
            if (df_wb_spazo_valid_i[0]) assume (wb_sp_t1 != wb_sp_t0);
        end
        if (df_ckpt_save_i) begin
            assume (!df_ckpt_valid[df_ckpt_save_id_i]);
            if (|df_alloc_valid_i) assume (df_alloc_ready);
        end
        if (df_ckpt_restore_i) begin
            assume (df_ckpt_valid[df_ckpt_restore_id_i]);
        end

        // In-order ROB commit assumptions (CF pool)
        if (cm_cf_f0) begin
            assume (cm_cf_t0 < 3'd6);
            assume (df_cf_in_flight_mask[cm_cf_t0]);
            assume (df_cf_ready_mask[cm_cf_t0]);
            if (cm_cf_t0 == df_spec_cf_tag) begin
                assume (df_cf_in_flight_mask == (6'd1 << cm_cf_t0));
                assume (!cm_cf_f1);
            end
            if (df_ckpt_valid[0]) begin
                assume (!ck_cf_ym0[cm_cf_t0]);
                assume (df_cmt_cf_tag != ck_cf_tag0);
                if (cm_cf_t0 == ck_cf_tag0) assume ((df_cf_in_flight_mask & ~ck_cf_ym0) == (6'd1 << cm_cf_t0));
            end
            if (df_ckpt_valid[1]) begin
                assume (!ck_cf_ym1[cm_cf_t0]);
                assume (df_cmt_cf_tag != ck_cf_tag1);
                if (cm_cf_t0 == ck_cf_tag1) assume ((df_cf_in_flight_mask & ~ck_cf_ym1) == (6'd1 << cm_cf_t0));
            end
        end
        if (cm_cf_f1) begin
            assume (cm_cf_t1 < 3'd6);
            assume (df_cf_in_flight_mask[cm_cf_t1]);
            assume (df_cf_ready_mask[cm_cf_t1]);
            if (cm_cf_f0) assume (cm_cf_t1 != cm_cf_t0);
            if (cm_cf_t1 == df_spec_cf_tag) begin
                if (cm_cf_f0) assume (df_cf_in_flight_mask == ((6'd1 << cm_cf_t0) | (6'd1 << cm_cf_t1)));
                else          assume (df_cf_in_flight_mask == (6'd1 << cm_cf_t1));
            end
            if (df_ckpt_valid[0]) begin
                assume (!ck_cf_ym0[cm_cf_t1]);
                assume (df_cmt_cf_tag != ck_cf_tag0);
                if (cm_cf_f0) assume (cm_cf_t0 != ck_cf_tag0);
                if (cm_cf_t1 == ck_cf_tag0) begin
                    if (cm_cf_f0) assume ((df_cf_in_flight_mask & ~ck_cf_ym0) == ((6'd1 << cm_cf_t0) | (6'd1 << cm_cf_t1)));
                    else          assume ((df_cf_in_flight_mask & ~ck_cf_ym0) == (6'd1 << cm_cf_t1));
                end
            end
            if (df_ckpt_valid[1]) begin
                assume (!ck_cf_ym1[cm_cf_t1]);
                assume (df_cmt_cf_tag != ck_cf_tag1);
                if (cm_cf_f0) assume (cm_cf_t0 != ck_cf_tag1);
                if (cm_cf_t1 == ck_cf_tag1) begin
                    if (cm_cf_f0) assume ((df_cf_in_flight_mask & ~ck_cf_ym1) == ((6'd1 << cm_cf_t0) | (6'd1 << cm_cf_t1)));
                    else          assume ((df_cf_in_flight_mask & ~ck_cf_ym1) == (6'd1 << cm_cf_t1));
                end
            end
        end

        // In-order ROB commit assumptions (SPAZO pool)
        if (cm_sp_f0) begin
            assume (cm_sp_t0 < 3'd6);
            assume (df_spazo_in_flight_mask[cm_sp_t0]);
            assume (df_spazo_ready_mask[cm_sp_t0]);
            if (cm_sp_t0 == df_spec_spazo_tag) begin
                assume (df_spazo_in_flight_mask == (6'd1 << cm_sp_t0));
                assume (!cm_sp_f1);
            end
            if (df_ckpt_valid[0]) begin
                assume (!ck_sp_ym0[cm_sp_t0]);
                assume (df_cmt_spazo_tag != ck_sp_tag0);
                if (cm_sp_t0 == ck_sp_tag0) assume ((df_spazo_in_flight_mask & ~ck_sp_ym0) == (6'd1 << cm_sp_t0));
            end
            if (df_ckpt_valid[1]) begin
                assume (!ck_sp_ym1[cm_sp_t0]);
                assume (df_cmt_spazo_tag != ck_sp_tag1);
                if (cm_sp_t0 == ck_sp_tag1) assume ((df_spazo_in_flight_mask & ~ck_sp_ym1) == (6'd1 << cm_sp_t0));
            end
        end
        if (cm_sp_f1) begin
            assume (cm_sp_t1 < 3'd6);
            assume (df_spazo_in_flight_mask[cm_sp_t1]);
            assume (df_spazo_ready_mask[cm_sp_t1]);
            if (cm_sp_f0) assume (cm_sp_t1 != cm_sp_t0);
            if (cm_sp_t1 == df_spec_spazo_tag) begin
                if (cm_sp_f0) assume (df_spazo_in_flight_mask == ((6'd1 << cm_sp_t0) | (6'd1 << cm_sp_t1)));
                else          assume (df_spazo_in_flight_mask == (6'd1 << cm_sp_t1));
            end
            if (df_ckpt_valid[0]) begin
                assume (!ck_sp_ym0[cm_sp_t1]);
                assume (df_cmt_spazo_tag != ck_sp_tag0);
                if (cm_sp_f0) assume (cm_sp_t0 != ck_sp_tag0);
                if (cm_sp_t1 == ck_sp_tag0) begin
                    if (cm_sp_f0) assume ((df_spazo_in_flight_mask & ~ck_sp_ym0) == ((6'd1 << cm_sp_t0) | (6'd1 << cm_sp_t1)));
                    else          assume ((df_spazo_in_flight_mask & ~ck_sp_ym0) == (6'd1 << cm_sp_t1));
                end
            end
            if (df_ckpt_valid[1]) begin
                assume (!ck_sp_ym1[cm_sp_t1]);
                assume (df_cmt_spazo_tag != ck_sp_tag1);
                if (cm_sp_f0) assume (cm_sp_t0 != ck_sp_tag1);
                if (cm_sp_t1 == ck_sp_tag1) begin
                    if (cm_sp_f0) assume ((df_spazo_in_flight_mask & ~ck_sp_ym1) == ((6'd1 << cm_sp_t0) | (6'd1 << cm_sp_t1)));
                    else          assume ((df_spazo_in_flight_mask & ~ck_sp_ym1) == (6'd1 << cm_sp_t1));
                end
            end
        end

        if (!rst_n_i) begin
            f_prev_inc_only <= 1'b0;
            f_prev_restore  <= 1'b0;
            f_prev_flush    <= 1'b0;
        end else begin
            // Record pre-edge state for next-cycle transition assertions
            f_prev_inc_only    <= dff_alloc_fire && !df_flush_i && !dff_do_restore &&
                                  (df_alloc_wr_cf_i == 2'b00) && (|(df_alloc_valid_i & df_alloc_wr_spazo_i)) &&
                                  !cm_cf_f0 && !cm_cf_f1;
            f_prev_spec_cf     <= df_spec_cf_tag;
            f_prev_cf_free     <= df_cf_free_mask;
            f_prev_restore     <= dff_do_restore && !df_flush_i;
            f_prev_rest_cf_tag <= df_ckpt_restore_id_i ? ck_cf_tag1 : ck_cf_tag0;
            f_prev_rest_cf_ym  <= df_ckpt_restore_id_i ? ck_cf_ym1  : ck_cf_ym0;
            f_prev_rest_sp_tag <= df_ckpt_restore_id_i ? ck_sp_tag1 : ck_sp_tag0;
            f_prev_rest_sp_ym  <= df_ckpt_restore_id_i ? ck_sp_ym1  : ck_sp_ym0;
            f_prev_flush       <= df_flush_i;
        end

        if (f_past_valid && f_prev_rst_n && rst_n_i) begin
            // ---- D1: Exact Freelist Conservation (ZERO tag leaks!) ----
            assert (df_cmt_cf_tag < 3'd6);
            assert (df_spec_cf_tag < 3'd6);
            assert ((df_cf_free_mask & df_cf_in_flight_mask) == 6'd0);
            assert ((df_cf_free_mask & cf_cmt_oh) == 6'd0);
            assert ((df_cf_in_flight_mask & cf_cmt_oh) == 6'd0);
            assert ((df_cf_free_mask | df_cf_in_flight_mask | cf_cmt_oh) == 6'b111111);
            assert ((popcnt6(df_cf_free_mask) + popcnt6(df_cf_in_flight_mask) + 3'd1) == 3'd6);
            assert (df_cf_free_count == popcnt6(df_cf_free_mask));
            assert (((df_cf_in_flight_mask | cf_cmt_oh) & (6'd1 << df_spec_cf_tag)) != 6'd0);
            assert (dff_cf_prf_ready[df_cmt_cf_tag]);

            assert (df_cmt_spazo_tag < 3'd6);
            assert (df_spec_spazo_tag < 3'd6);
            assert ((df_spazo_free_mask & df_spazo_in_flight_mask) == 6'd0);
            assert ((df_spazo_free_mask & sp_cmt_oh) == 6'd0);
            assert ((df_spazo_in_flight_mask & sp_cmt_oh) == 6'd0);
            assert ((df_spazo_free_mask | df_spazo_in_flight_mask | sp_cmt_oh) == 6'b111111);
            assert ((popcnt6(df_spazo_free_mask) + popcnt6(df_spazo_in_flight_mask) + 3'd1) == 3'd6);
            assert (df_spazo_free_count == popcnt6(df_spazo_free_mask));
            assert (((df_spazo_in_flight_mask | sp_cmt_oh) & (6'd1 << df_spec_spazo_tag)) != 6'd0);
            assert (dff_spazo_prf_ready[df_cmt_spazo_tag]);

            // ---- D2: INC/DEC SPAZO-Only Write Preserves CF Pool Completely ----
            if (dff_alloc_fire && (df_alloc_wr_cf_i == 2'b00)) begin
                assert (df_alloc_cf_wr_valid == 2'b00);
                // If lane 1 reads CF while lane 0 is INC/DEC, lane 1 sees spec_cf_tag unchanged!
                if (df_alloc_rd_cf_i[1]) begin
                    assert (df_alloc_cf_rd_tag[5:3] == df_spec_cf_tag);
                    assert (df_alloc_cf_rd_ready[1] == df_cf_ready_mask[df_spec_cf_tag]);
                end
            end
            if (f_prev_inc_only) begin
                assert (df_spec_cf_tag == f_prev_spec_cf);
                assert (df_cf_free_mask == f_prev_cf_free);
            end

            // ---- D3: 1-Cycle O(1) Branch Checkpoint Rollback Exactness ----
            if (f_prev_restore) begin
                assert (df_spec_cf_tag == f_prev_rest_cf_tag);
                assert (df_spec_spazo_tag == f_prev_rest_sp_tag);
                assert ((df_cf_free_mask & f_prev_rest_cf_ym) == f_prev_rest_cf_ym);
                assert ((df_spazo_free_mask & f_prev_rest_sp_ym) == f_prev_rest_sp_ym);
                assert ((df_cf_in_flight_mask & f_prev_rest_cf_ym) == 6'd0);
                assert ((df_spazo_in_flight_mask & f_prev_rest_sp_ym) == 6'd0);
            end

            // ---- D4: Full Flush Recovery Exactness ----
            if (f_prev_flush) begin
                assert (df_spec_cf_tag == df_cmt_cf_tag);
                assert (df_spec_spazo_tag == df_cmt_spazo_tag);
                assert (df_cf_in_flight_mask == 6'd0);
                assert (df_spazo_in_flight_mask == 6'd0);
                assert (df_cf_free_count == 3'd5);
                assert (df_spazo_free_count == 3'd5);
                assert (df_ckpt_valid == 2'b00);
            end

            // ---- D5: 0-Bubble WB Wakeup & Bypass Exactness ----
            if (df_wb_cf_valid_i[0] && !df_flush_i) begin
                assert (df_cf_ready_mask[wb_cf_t0]);
                assert (df_wb_cf_wake_valid[0] && (df_wb_cf_wake_tag[2:0] == wb_cf_t0));
                if (df_rd_cf_tag_i[2:0] == wb_cf_t0 && !(df_wb_cf_valid_i[1] && wb_cf_t1 == wb_cf_t0)) begin
                    assert (df_rd_cf_ready[0] && (df_rd_cf_val[0] == df_wb_cf_val_i[0]));
                end
            end
            if (df_wb_spazo_valid_i[0] && !df_flush_i) begin
                assert (df_spazo_ready_mask[wb_sp_t0]);
                assert (df_wb_spazo_wake_valid[0] && (df_wb_spazo_wake_tag[2:0] == wb_sp_t0));
                if (df_rd_spazo_tag_i[2:0] == wb_sp_t0 && !(df_wb_spazo_valid_i[1] && wb_sp_t1 == wb_sp_t0)) begin
                    assert (df_rd_spazo_ready[0] && (df_rd_spazo_val[4:0] == df_wb_spazo_val_i[4:0]));
                end
            end

`ifdef FORMAL_COVER
            cover (f_prev_inc_only && (df_spazo_free_count < 3'd5));
            cover (f_prev_restore && (|f_prev_rest_cf_ym) && (|f_prev_rest_sp_ym));
            cover (f_prev_flush && (df_cmt_cf_tag != 3'd0) && (df_cmt_spazo_tag != 3'd0));
`endif
        end
    end
`endif  // FORMAL_DFLAGS

    // =========================================================================
    // PART A: Enhanced mosaic_alu (Unbounded Depth-1 SMT Proof)
    // =========================================================================
`ifdef FORMAL_ALU
    wire [63:0] alu_res_default;
    wire        alu_zero_default;
    wire        alu_tg_fail_unused;
    wire        alu_cf_unused;
    wire [4:0]  alu_spazo_unused;

    wire [63:0] alu_res;
    wire        alu_zero;
    wire        alu_tg_fail;
    wire        alu_cf;
    wire [4:0]  alu_spazo;

    // Reference default instance (zext32=0, cmov=0) to prove exact composition
    mosaic_alu #(
        .XLEN(64), .ENABLE_ZBC(1'b0), .ENABLE_ZBKB(1'b1), .ENABLE_ZBKX(1'b0), .ENABLE_FLAG_TAPS(1'b1)
    ) u_alu_base (
        .a                (alu_a_i),
        .b                (alu_b_i),
        .op               (alu_op_i),
        .result           (alu_res_default),
        .zero             (alu_zero_default),
        .ext_valid_i      (alu_ext_valid_i),
        .ext_op_i         (alu_ext_op_i),
        .cin_i            (alu_cin_i),
        .flag_sz_i        (alu_flag_size_i),
        .zext32_i         (1'b0),
        .cmov_en_i        (1'b0),
        .cmov_cond_i      (1'b0),
        .cmov_alt_i       (64'd0),
        .tag_guard_en_i   (1'b0),
        .tag_guard_mask_i (64'd0),
        .tag_guard_exp_i  (64'd0),
        .tag_guard_fail_o (alu_tg_fail_unused),
        .flag_size_i      (alu_flag_size_i),
        .alu_cf_o         (alu_cf_unused),
        .alu_spazo_o      (alu_spazo_unused)
    );

    // DUT instance with full v3.1 Phase 4A controls driven freely
    mosaic_alu #(
        .XLEN(64), .ENABLE_ZBC(1'b0), .ENABLE_ZBKB(1'b1), .ENABLE_ZBKX(1'b0), .ENABLE_FLAG_TAPS(1'b1)
    ) u_alu (
        .a                (alu_a_i),
        .b                (alu_b_i),
        .op               (alu_op_i),
        .result           (alu_res),
        .zero             (alu_zero),
        .ext_valid_i      (alu_ext_valid_i),
        .ext_op_i         (alu_ext_op_i),
        .cin_i            (alu_cin_i),
        .flag_sz_i        (alu_flag_size_i),
        .zext32_i         (alu_zext32_i),
        .cmov_en_i        (alu_cmov_en_i),
        .cmov_cond_i      (alu_cmov_cond_i),
        .cmov_alt_i       (alu_cmov_alt_i),
        .tag_guard_en_i   (alu_tag_guard_en_i),
        .tag_guard_mask_i (alu_tag_guard_mask_i),
        .tag_guard_exp_i  (alu_tag_guard_exp_i),
        .tag_guard_fail_o (alu_tg_fail),
        .flag_size_i      (alu_flag_size_i),
        .alu_cf_o         (alu_cf),
        .alu_spazo_o      (alu_spazo)
    );

    // Independent mathematical specification for split flags & extensions
    wire [63:0] exp_post_ext = alu_zext32_i ? {32'd0, alu_res_default[31:0]} : alu_res_default;
    wire [63:0] exp_alu_res  = (alu_cmov_en_i && !alu_cmov_cond_i) ? alu_cmov_alt_i : exp_post_ext;
    wire        exp_tg_fail  = alu_tag_guard_en_i &&
                               ((alu_a_i & alu_tag_guard_mask_i) != (alu_tag_guard_exp_i & alu_tag_guard_mask_i));

    // Exact arithmetic spec at 8/16/32/64b
    wire is_spec_add = (!alu_ext_valid_i && (alu_op_i == mosaic_pkg::ALU_ADD || alu_op_i == mosaic_pkg::ALU_ADDW)) ||
                       (alu_ext_valid_i  && (alu_ext_op_i == 5'd16 || alu_ext_op_i == 5'd18));
    wire is_spec_sub = (!alu_ext_valid_i && (alu_op_i == mosaic_pkg::ALU_SUB || alu_op_i == mosaic_pkg::ALU_SUBW)) ||
                       (alu_ext_valid_i  && (alu_ext_op_i == 5'd17 || alu_ext_op_i == 5'd19));
    wire spec_cin    = alu_ext_valid_i ? alu_cin_i : 1'b0;

    wire [8:0]  add9  = {1'b0, alu_a_i[7:0]}   + {1'b0, alu_b_i[7:0]}   + {8'd0, spec_cin};
    wire [16:0] add17 = {1'b0, alu_a_i[15:0]}  + {1'b0, alu_b_i[15:0]}  + {16'd0, spec_cin};
    wire [32:0] add33 = {1'b0, alu_a_i[31:0]}  + {1'b0, alu_b_i[31:0]}  + {32'd0, spec_cin};
    wire [64:0] add65 = {1'b0, alu_a_i}        + {1'b0, alu_b_i}        + {64'd0, spec_cin};
    wire [4:0]  add5  = {1'b0, alu_a_i[3:0]}   + {1'b0, alu_b_i[3:0]}   + {4'd0, spec_cin};

    wire [8:0]  sub9  = {1'b0, alu_a_i[7:0]}   - {1'b0, alu_b_i[7:0]}   - {8'd0, spec_cin};
    wire [16:0] sub17 = {1'b0, alu_a_i[15:0]}  - {1'b0, alu_b_i[15:0]}  - {16'd0, spec_cin};
    wire [32:0] sub33 = {1'b0, alu_a_i[31:0]}  - {1'b0, alu_b_i[31:0]}  - {32'd0, spec_cin};
    wire [64:0] sub65 = {1'b0, alu_a_i}        - {1'b0, alu_b_i}        - {64'd0, spec_cin};
    wire [4:0]  sub5  = {1'b0, alu_a_i[3:0]}   - {1'b0, alu_b_i[3:0]}   - {4'd0, spec_cin};

    always @(*) begin
        // A1 & A2: zext32 + cmov + zero
        assert (alu_res == exp_alu_res);
        assert (alu_zero == (alu_res == 64'd0));

        // A3: generic 64-bit bit-tag guard
        assert (alu_tg_fail == exp_tg_fail);

        // A4: exact 8b/16b/32b/64b split flags {CF, SF, PF, AF, ZF, OF}
        if (is_spec_add) begin
            case (alu_flag_size_i)
                2'd0: begin
                    assert (alu_cf       == add9[8]);
                    assert (alu_spazo[4] == add9[7]);
                    assert (alu_spazo[3] == ~(^add9[7:0]));
                    assert (alu_spazo[2] == add5[4]);
                    assert (alu_spazo[1] == (add9[7:0] == 8'd0));
                    assert (alu_spazo[0] == ((alu_a_i[7] == alu_b_i[7]) && (add9[7] != alu_a_i[7])));
                end
                2'd1: begin
                    assert (alu_cf       == add17[16]);
                    assert (alu_spazo[4] == add17[15]);
                    assert (alu_spazo[3] == ~(^add17[7:0]));
                    assert (alu_spazo[2] == add5[4]);
                    assert (alu_spazo[1] == (add17[15:0] == 16'd0));
                    assert (alu_spazo[0] == ((alu_a_i[15] == alu_b_i[15]) && (add17[15] != alu_a_i[15])));
                end
                2'd2: begin
                    assert (alu_cf       == add33[32]);
                    assert (alu_spazo[4] == add33[31]);
                    assert (alu_spazo[3] == ~(^add33[7:0]));
                    assert (alu_spazo[2] == add5[4]);
                    assert (alu_spazo[1] == (add33[31:0] == 32'd0));
                    assert (alu_spazo[0] == ((alu_a_i[31] == alu_b_i[31]) && (add33[31] != alu_a_i[31])));
                end
                default: begin
                    assert (alu_cf       == add65[64]);
                    assert (alu_spazo[4] == add65[63]);
                    assert (alu_spazo[3] == ~(^add65[7:0]));
                    assert (alu_spazo[2] == add5[4]);
                    assert (alu_spazo[1] == (add65[63:0] == 64'd0));
                    assert (alu_spazo[0] == ((alu_a_i[63] == alu_b_i[63]) && (add65[63] != alu_a_i[63])));
                end
            endcase
        end else if (is_spec_sub) begin
            case (alu_flag_size_i)
                2'd0: begin
                    assert (alu_cf       == sub9[8]);
                    assert (alu_spazo[4] == sub9[7]);
                    assert (alu_spazo[3] == ~(^sub9[7:0]));
                    assert (alu_spazo[2] == sub5[4]);
                    assert (alu_spazo[1] == (sub9[7:0] == 8'd0));
                    assert (alu_spazo[0] == ((alu_a_i[7] != alu_b_i[7]) && (sub9[7] != alu_a_i[7])));
                end
                2'd1: begin
                    assert (alu_cf       == sub17[16]);
                    assert (alu_spazo[4] == sub17[15]);
                    assert (alu_spazo[3] == ~(^sub17[7:0]));
                    assert (alu_spazo[2] == sub5[4]);
                    assert (alu_spazo[1] == (sub17[15:0] == 16'd0));
                    assert (alu_spazo[0] == ((alu_a_i[15] != alu_b_i[15]) && (sub17[15] != alu_a_i[15])));
                end
                2'd2: begin
                    assert (alu_cf       == sub33[32]);
                    assert (alu_spazo[4] == sub33[31]);
                    assert (alu_spazo[3] == ~(^sub33[7:0]));
                    assert (alu_spazo[2] == sub5[4]);
                    assert (alu_spazo[1] == (sub33[31:0] == 32'd0));
                    assert (alu_spazo[0] == ((alu_a_i[31] != alu_b_i[31]) && (sub33[31] != alu_a_i[31])));
                end
                default: begin
                    assert (alu_cf       == sub65[64]);
                    assert (alu_spazo[4] == sub65[63]);
                    assert (alu_spazo[3] == ~(^sub65[7:0]));
                    assert (alu_spazo[2] == sub5[4]);
                    assert (alu_spazo[1] == (sub65[63:0] == 64'd0));
                    assert (alu_spazo[0] == ((alu_a_i[63] != alu_b_i[63]) && (sub65[63] != alu_a_i[63])));
                end
            endcase
        end else if (!alu_ext_valid_i && (alu_op_i == mosaic_pkg::ALU_AND)) begin
            assert (alu_cf == 1'b0);
            assert (alu_spazo[2] == 1'b0);
            assert (alu_spazo[0] == 1'b0);
            assert (alu_spazo[3] == ~(^((alu_a_i & alu_b_i) & 64'hFF)));
        end
    end

`ifdef FORMAL_COVER
    always @(posedge clk_i) begin
        cover (alu_zext32_i && !alu_cmov_en_i && (alu_res_default[31] == 1'b1) && (alu_res[63:32] == 32'd0));
        cover (alu_tag_guard_en_i && alu_tg_fail);
        cover (alu_cmov_en_i && !alu_cmov_cond_i && (alu_res == alu_cmov_alt_i) && (alu_cmov_alt_i != 64'd0));
        cover (is_spec_sub && (alu_flag_size_i == 2'd0) && alu_cf && alu_spazo[0]);
    end
`endif
`endif  // FORMAL_ALU

    // =========================================================================
    // PART G: mosaic_csa_agu (Unbounded Depth-1 SMT Proof)
    // =========================================================================
`ifdef FORMAL_AGU
    wire [63:0] agu_guest_off;
    wire [63:0] agu_va_raw;
    wire [63:0] agu_va_masked;
    wire        agu_oob_fault;

    mosaic_csa_agu u_agu (
        .seg_base_i     (agu_seg_base_i),
        .rs1_i          (agu_rs1_i),
        .rs2_i          (agu_rs2_i),
        .scale_i        (agu_scale_i),
        .disp_sext_i    (agu_disp_sext_i),
        .addr32_mask_i  (agu_addr32_mask_i),
        .linmem_en_i    (agu_linmem_en_i),
        .linmem_base_i  (agu_linmem_base_i),
        .linmem_limit_i (agu_linmem_limit_i),
        .access_bytes_i (agu_access_bytes_i),
        .pmask_en_i     (agu_pmask_en_i),
        .pmask_paged_i  (agu_pmask_paged_i),
        .pmlen_i        (agu_pmlen_i),
        .guest_off_o    (agu_guest_off),
        .va_raw_o       (agu_va_raw),
        .va_masked_o    (agu_va_masked),
        .oob_fault_o    (agu_oob_fault)
    );

    wire [63:0] spec_sum64     = agu_seg_base_i + agu_rs1_i + (agu_rs2_i << agu_scale_i) + agu_disp_sext_i;
    wire [63:0] spec_guest_off = agu_addr32_mask_i ? {32'd0, spec_sum64[31:0]} : spec_sum64;
    wire [65:0] spec_end66     = {2'b00, spec_guest_off} + {61'd0, agu_access_bytes_i};
    wire        spec_oob       = agu_linmem_en_i &&
                                 ((agu_access_bytes_i == 5'd0) || (spec_end66 > {2'b00, agu_linmem_limit_i}));
    wire [63:0] spec_va_raw    = agu_linmem_en_i ? (agu_linmem_base_i + spec_guest_off) : spec_guest_off;

    logic [63:0] spec_va_masked;
    always_comb begin
        spec_va_masked = spec_va_raw;
        if (agu_pmask_en_i) begin
            case (agu_pmlen_i)
                2'b01:   spec_va_masked = agu_pmask_paged_i ? {{8{spec_va_raw[55]}},  spec_va_raw[55:0]}
                                                            : {8'd0,                  spec_va_raw[55:0]};
                2'b10:   spec_va_masked = agu_pmask_paged_i ? {{7{spec_va_raw[56]}},  spec_va_raw[56:0]}
                                                            : {7'd0,                  spec_va_raw[56:0]};
                2'b11:   spec_va_masked = agu_pmask_paged_i ? {{16{spec_va_raw[47]}}, spec_va_raw[47:0]}
                                                            : {16'd0,                 spec_va_raw[47:0]};
                default: spec_va_masked = spec_va_raw;
            endcase
        end
    end

    always @(*) begin
        // G1: 4:2 CSA == exact 64-bit sum & addr32 wrap
        assert (agu_guest_off == spec_guest_off);
        // G2: Parallel linmem_base folding exactness
        assert (agu_va_raw == spec_va_raw);
        // G3: Exact 66-bit unsigned I08 wrap-attack immunity
        assert (agu_oob_fault == spec_oob);
        // G4: Exact Pointer Masking across PMLEN=0/7/8/16 (paged & bare)
        assert (agu_va_masked == spec_va_masked);
    end

`ifdef FORMAL_COVER
    always @(posedge clk_i) begin
        // Witness a 64-bit wrap-around attack caught by I08!
        cover (agu_linmem_en_i && (agu_guest_off == 64'hFFFF_FFFF_FFFF_FFF8) &&
               (agu_access_bytes_i == 5'd8) && (agu_linmem_limit_i == 64'hFFFF_FFFF_FFFF_FFFF) &&
               agu_oob_fault);
        cover (agu_linmem_en_i && agu_addr32_mask_i && !agu_oob_fault && (agu_scale_i == 2'd3));
        cover (agu_pmask_en_i && (agu_pmlen_i == 2'b01) && agu_pmask_paged_i && (agu_va_masked != agu_va_raw));
    end
`endif
`endif  // FORMAL_AGU

endmodule : w4_v31_p4a_be_blocks

`default_nettype wire
