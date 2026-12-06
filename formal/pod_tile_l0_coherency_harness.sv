// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// pod_tile_l0_coherency_harness -- SymbiYosys formal verification harness for
// `mosaic_tile_l0_pod_coh` (Split/Merge Tile-L0 Coherency Controller).
//
// Proves (bmc + unbounded k-induction prove + cover + mutant_no_snoop KILLED):
//   1. Strict SWMR Data Coherency in Split Mode (`FS_INDEPENDENT`) AND
//      Fused Mode (`FS_FUSED_RUN`) for EVERY cache line (`anyconst f_track_line`):
//      every Tile-L0 hit returns the exact golden coherent memory value (ZERO
//      stale reads after peer write or external DMA snoop).
//   2. Same-Cycle Invalidation Precedence: a peer write or xbar snoop in the
//      same cycle as a lookup or fill blocks both hit and stale fill install.
//   3. 1-Cycle Flash-Invalidate Mode-Switch Barrier: every transition through
//      `FS_STOP_ADMIT`/`FS_DRAIN_EXPORT`/`FS_SPLIT_DRAIN`/`FS_RESTORE` (or
//      direct `flash_inv_i`) clears all valid bits in 1 cycle (`barrier_clean_o`),
//      making cross-mode aliasing mathematically impossible.
//   4. Zero Duplicate Tags & Single-Port Bank Discipline in Fused Mode:
//      even cache lines (`pa[6]==0`) live exclusively in Bank 0 and odd cache
//      lines (`pa[6]==1`) exclusively in Bank 1; same-bank different-line
//      collisions grant at most 1 slice (`!(s0_req_ready_o && s1_req_ready_o)`).
//   5. Liveness Covers (`FORMAL_COVER`): full `SPLIT -> SWMR Snoop -> FUSE ->
//      Dual-Bank Hit -> SPLIT -> Refill Hit` round-trip, concurrent dual-bank
//      hits in BOTH directions (`S0->B0/S1->B1` and `S0->B1/S1->B0`), same-line
//      dual-hit broadcast, and clean bank-conflict arbitration.
//   6. Negative-Control Mutant (`MOSAIC_POD_L0_MUTANT_NO_SNOOP`): disabling
//      Split-mode cross-slice SWMR snoop invalidations breaks coherency and is
//      KILLED (`expect fail` in `formal/pod_tile_l0_coherency.sby`).
//
// Pedagogical Design Note (UW-Madison ECE 551 + ECE 552):
//   Universally quantifying a symbolic tracked cache line (`(* anyconst *)`)
//   with an abstract golden byte proves strict SWMR safety across ALL cache
//   lines and ALL unbounded interleaved mode transitions (`k-induction`) in
//   seconds — something directed simulation alone can never exhaustively cover,
//   while `mutant_no_snoop` proves the proof harness is non-vacuous.
// ============================================================================

`default_nettype none

module pod_tile_l0_coherency_harness (
    input  logic        clk_i,
    input  logic        rst_i,

    // Fusion FSM state stimulus (legal mosaic_core_fusion transitions)
    input  logic [2:0]  fusion_state_i,
    input  logic        flash_inv_i,

    // Slice 0 & Slice 1 lookup requests
    input  logic        s0_req_valid_i,
    input  logic [10:0] s0_req_pa_i,
    input  logic        s1_req_valid_i,
    input  logic [10:0] s1_req_pa_i,

    // Slice 0 & Slice 1 clean refills
    input  logic        s0_fill_valid_i,
    input  logic [10:0] s0_fill_pa_i,
    input  logic [63:0] s0_fill_data_raw_i,
    input  logic        s1_fill_valid_i,
    input  logic [10:0] s1_fill_pa_i,
    input  logic [63:0] s1_fill_data_raw_i,

    // Slice 0 & Slice 1 committed stores (update golden memory + trigger SWMR snoop)
    input  logic        s0_wr_valid_i,
    input  logic [10:0] s0_wr_pa_i,
    input  logic [7:0]  s0_wr_byte_i,
    input  logic        s1_wr_valid_i,
    input  logic [10:0] s1_wr_pa_i,
    input  logic [7:0]  s1_wr_byte_i,

    // External coherent DMA write via mosaic_dualcore_coh_xbar snoop
    input  logic        dma_wr_valid_i,
    input  logic [10:0] dma_wr_pa_i,
    input  logic [7:0]  dma_wr_byte_i,
    input  logic        dma_snoop_all_i
);

    localparam logic [2:0] FS_INDEPENDENT  = 3'd0;
    localparam logic [2:0] FS_STOP_ADMIT   = 3'd1;
    localparam logic [2:0] FS_DRAIN_EXPORT = 3'd2;
    localparam logic [2:0] FS_FUSED_RUN    = 3'd3;
    localparam logic [2:0] FS_SPLIT_DRAIN  = 3'd4;
    localparam logic [2:0] FS_RESTORE      = 3'd5;

    // Compact formal geometry:
    //   BANK_LINES = 4 (IDX_W = 2), LINE_WORDS = 1 (64b word/line), PA_W = 11
    //   Line address = pa[10:6] (5 bits = 32 distinct cache lines).
    //   Split mode: idx = pa[7:6], tag = pa[10:8] (3 bits).
    //   Fused mode: bank = pa[6], idx = pa[8:7], tag = pa[10:8] (tag[0] == idx[1]).
    localparam int unsigned F_BANK_LINES = 4;
    localparam int unsigned F_LINE_WORDS = 1;
    localparam int unsigned F_PA_W       = 11;
    localparam int unsigned F_TAG_W      = 3;

    // Universally quantified symbolic target cache line (`forall line in 0..31`)
    (* anyconst *) logic [4:0] f_track_line;
    logic [7:0] gold_byte_q;

    wire [4:0] s0_req_line_c  = s0_req_pa_i[10:6];
    wire [4:0] s1_req_line_c  = s1_req_pa_i[10:6];
    wire [4:0] s0_fill_line_c = s0_fill_pa_i[10:6];
    wire [4:0] s1_fill_line_c = s1_fill_pa_i[10:6];
    wire [4:0] s0_wr_line_c   = s0_wr_pa_i[10:6];
    wire [4:0] s1_wr_line_c   = s1_wr_pa_i[10:6];
    wire [4:0] dma_wr_line_c  = dma_wr_pa_i[10:6];

    wire [63:0] gold_word_c    = {8{gold_byte_q}};
    wire [63:0] s0_fill_data_c = (s0_fill_line_c == f_track_line) ? gold_word_c : s0_fill_data_raw_i;
    wire [63:0] s1_fill_data_c = (s1_fill_line_c == f_track_line) ? gold_word_c : s1_fill_data_raw_i;

    // DUT outputs
    logic        mode_fused_o;
    logic        barrier_clean_o;
    logic        s0_req_ready_o;
    logic        s0_req_hit_o;
    logic        s0_rsp_valid_o;
    logic [63:0] s0_rsp_rdata_o;
    logic        s0_bank_conflict_o;
    logic        s1_req_ready_o;
    logic        s1_req_hit_o;
    logic        s1_rsp_valid_o;
    logic [63:0] s1_rsp_rdata_o;
    logic        s1_bank_conflict_o;
    logic        s0_fill_accepted_o;
    logic        s1_fill_accepted_o;
    logic        s0_to_xbar_snoop_valid_o;
    logic [10:0] s0_to_xbar_snoop_pa_o;
    logic        s1_to_xbar_snoop_valid_o;
    logic [10:0] s1_to_xbar_snoop_pa_o;
    logic        dual_bank_hit_o;
    logic [31:0] o_s0_hit_cnt_o;
    logic [31:0] o_s1_hit_cnt_o;
    logic [31:0] o_dual_bank_hit_cnt_o;
    logic [31:0] o_snoop_inv_cnt_o;
    logic [31:0] o_flash_inv_cnt_o;
    logic [31:0] o_bank_conflict_cnt_o;

    // Formal observability ports
    logic                            f_do_flash_inv_o;
    logic [F_BANK_LINES-1:0]         f_b0_valid_o;
    logic [F_BANK_LINES-1:0]         f_b1_valid_o;
    logic [F_BANK_LINES*F_TAG_W-1:0] f_b0_tag_flat_o;
    logic [F_BANK_LINES*F_TAG_W-1:0] f_b1_tag_flat_o;
    logic [F_BANK_LINES*64-1:0]      f_b0_data_flat_o;
    logic [F_BANK_LINES*64-1:0]      f_b1_data_flat_o;

    mosaic_tile_l0_pod_coh #(
        .BANK_LINES   (F_BANK_LINES),
        .LINE_WORDS   (F_LINE_WORDS),
        .PA_W         (F_PA_W),
        .SYNC_DATA_RD (1'b1)
    ) u_dut (
        .clk_i                    (clk_i),
        .rst_i                    (rst_i),
        .fusion_state_i           (fusion_state_i),
        .flash_inv_i              (flash_inv_i),
        .mode_fused_o             (mode_fused_o),
        .barrier_clean_o          (barrier_clean_o),
        .s0_req_valid_i           (s0_req_valid_i),
        .s0_req_pa_i              (s0_req_pa_i),
        .s0_req_ready_o           (s0_req_ready_o),
        .s0_req_hit_o             (s0_req_hit_o),
        .s0_rsp_valid_o           (s0_rsp_valid_o),
        .s0_rsp_rdata_o           (s0_rsp_rdata_o),
        .s0_bank_conflict_o       (s0_bank_conflict_o),
        .s1_req_valid_i           (s1_req_valid_i),
        .s1_req_pa_i              (s1_req_pa_i),
        .s1_req_ready_o           (s1_req_ready_o),
        .s1_req_hit_o             (s1_req_hit_o),
        .s1_rsp_valid_o           (s1_rsp_valid_o),
        .s1_rsp_rdata_o           (s1_rsp_rdata_o),
        .s1_bank_conflict_o       (s1_bank_conflict_o),
        .s0_fill_valid_i          (s0_fill_valid_i),
        .s0_fill_pa_i             (s0_fill_pa_i),
        .s0_fill_data_i           (s0_fill_data_c),
        .s0_fill_accepted_o       (s0_fill_accepted_o),
        .s1_fill_valid_i          (s1_fill_valid_i),
        .s1_fill_pa_i             (s1_fill_pa_i),
        .s1_fill_data_i           (s1_fill_data_c),
        .s1_fill_accepted_o       (s1_fill_accepted_o),
        .s0_wr_valid_i            (s0_wr_valid_i),
        .s0_wr_pa_i               (s0_wr_pa_i),
        .s1_wr_valid_i            (s1_wr_valid_i),
        .s1_wr_pa_i               (s1_wr_pa_i),
        .xbar_s0_snoop_valid_i    (dma_wr_valid_i),
        .xbar_s0_snoop_pa_i       (dma_wr_pa_i),
        .xbar_s0_snoop_all_i      (dma_snoop_all_i),
        .xbar_s1_snoop_valid_i    (dma_wr_valid_i),
        .xbar_s1_snoop_pa_i       (dma_wr_pa_i),
        .xbar_s1_snoop_all_i      (dma_snoop_all_i),
        .s0_to_xbar_snoop_valid_o (s0_to_xbar_snoop_valid_o),
        .s0_to_xbar_snoop_pa_o    (s0_to_xbar_snoop_pa_o),
        .s1_to_xbar_snoop_valid_o (s1_to_xbar_snoop_valid_o),
        .s1_to_xbar_snoop_pa_o    (s1_to_xbar_snoop_pa_o),
        .dual_bank_hit_o          (dual_bank_hit_o),
        .o_s0_hit_cnt_o           (o_s0_hit_cnt_o),
        .o_s1_hit_cnt_o           (o_s1_hit_cnt_o),
        .o_dual_bank_hit_cnt_o    (o_dual_bank_hit_cnt_o),
        .o_snoop_inv_cnt_o        (o_snoop_inv_cnt_o),
        .o_flash_inv_cnt_o        (o_flash_inv_cnt_o),
        .o_bank_conflict_cnt_o    (o_bank_conflict_cnt_o),
        .f_do_flash_inv_o         (f_do_flash_inv_o),
        .f_b0_valid_o             (f_b0_valid_o),
        .f_b1_valid_o             (f_b1_valid_o),
        .f_b0_tag_flat_o          (f_b0_tag_flat_o),
        .f_b1_tag_flat_o          (f_b1_tag_flat_o),
        .f_b0_data_flat_o         (f_b0_data_flat_o),
        .f_b1_data_flat_o         (f_b1_data_flat_o)
    );

    // Companion lockstep-mode instance (`lockstep_mode_i = 1'b1`) proving
    // redundant cross-slice snoop suppression while preserving local-bank
    // write invalidation, external DMA snoops, and flash-invalidate masking.
    logic ls_mode_fused_o;
    logic ls_s0_req_hit_o, ls_s1_req_hit_o;
    logic ls_s0_rsp_valid_o, ls_s1_rsp_valid_o;
    logic ls_s0_to_xbar_snoop_valid_o, ls_s1_to_xbar_snoop_valid_o;
    logic ls_f_do_flash_inv_o;

    mosaic_tile_l0_pod_coh #(
        .BANK_LINES   (F_BANK_LINES),
        .LINE_WORDS   (F_LINE_WORDS),
        .PA_W         (F_PA_W),
        .SYNC_DATA_RD (1'b1)
    ) u_dut_lockstep (
        .clk_i                    (clk_i),
        .rst_i                    (rst_i),
        .fusion_state_i           (fusion_state_i),
        .flash_inv_i              (flash_inv_i),
        .lockstep_mode_i          (1'b1),
        .mode_fused_o             (ls_mode_fused_o),
        .barrier_clean_o          (),
        .s0_req_valid_i           (s0_req_valid_i),
        .s0_req_pa_i              (s0_req_pa_i),
        .s0_req_ready_o           (),
        .s0_req_hit_o             (ls_s0_req_hit_o),
        .s0_rsp_valid_o           (ls_s0_rsp_valid_o),
        .s0_rsp_rdata_o           (),
        .s0_bank_conflict_o       (),
        .s1_req_valid_i           (s1_req_valid_i),
        .s1_req_pa_i              (s1_req_pa_i),
        .s1_req_ready_o           (),
        .s1_req_hit_o             (ls_s1_req_hit_o),
        .s1_rsp_valid_o           (ls_s1_rsp_valid_o),
        .s1_rsp_rdata_o           (),
        .s1_bank_conflict_o       (),
        .s0_fill_valid_i          (s0_fill_valid_i),
        .s0_fill_pa_i             (s0_fill_pa_i),
        .s0_fill_data_i           (s0_fill_data_c),
        .s0_fill_accepted_o       (),
        .s1_fill_valid_i          (s1_fill_valid_i),
        .s1_fill_pa_i             (s1_fill_pa_i),
        .s1_fill_data_i           (s1_fill_data_c),
        .s1_fill_accepted_o       (),
        .s0_wr_valid_i            (s0_wr_valid_i),
        .s0_wr_pa_i               (s0_wr_pa_i),
        .s1_wr_valid_i            (s1_wr_valid_i),
        .s1_wr_pa_i               (s1_wr_pa_i),
        .xbar_s0_snoop_valid_i    (dma_wr_valid_i),
        .xbar_s0_snoop_pa_i       (dma_wr_pa_i),
        .xbar_s0_snoop_all_i      (dma_snoop_all_i),
        .xbar_s1_snoop_valid_i    (dma_wr_valid_i),
        .xbar_s1_snoop_pa_i       (dma_wr_pa_i),
        .xbar_s1_snoop_all_i      (dma_snoop_all_i),
        .s0_to_xbar_snoop_valid_o (ls_s0_to_xbar_snoop_valid_o),
        .s0_to_xbar_snoop_pa_o    (),
        .s1_to_xbar_snoop_valid_o (ls_s1_to_xbar_snoop_valid_o),
        .s1_to_xbar_snoop_pa_o    (),
        .dual_bank_hit_o          (),
        .o_s0_hit_cnt_o           (),
        .o_s1_hit_cnt_o           (),
        .o_dual_bank_hit_cnt_o    (),
        .o_snoop_inv_cnt_o        (),
        .o_flash_inv_cnt_o        (),
        .o_bank_conflict_cnt_o    (),
        .f_do_flash_inv_o         (ls_f_do_flash_inv_o),
        .f_b0_valid_o             (),
        .f_b1_valid_o             (),
        .f_b0_tag_flat_o          (),
        .f_b1_tag_flat_o          (),
        .f_b0_data_flat_o         (),
        .f_b1_data_flat_o         ()
    );

    // Track expected 1-cycle synchronous hit data & transition history
    logic        f_past_valid_q;
    logic [2:0]  prev_fstate_q;
    logic        prev_flash_inv_q;
    logic        s0_exp_valid_q;
    logic        s0_exp_track_q;
    logic        s0_exp_bank_q;
    logic [1:0]  s0_exp_idx_q;
    logic [63:0] s0_exp_rdata_q;
    logic        s1_exp_valid_q;
    logic        s1_exp_track_q;
    logic        s1_exp_bank_q;
    logic [1:0]  s1_exp_idx_q;
    logic [63:0] s1_exp_rdata_q;

    // Cover trajectory tracker: Split hit -> SWMR Snoop -> Fuse dual-bank hit -> Split refill hit
    logic [2:0]  cov_phase_q;

    initial begin
        f_past_valid_q   = 1'b0;
        prev_fstate_q    = FS_INDEPENDENT;
        prev_flash_inv_q = 1'b0;
        gold_byte_q      = 8'hA5;
        s0_exp_valid_q   = 1'b0;
        s0_exp_track_q   = 1'b0;
        s0_exp_bank_q    = 1'b0;
        s0_exp_idx_q     = 2'd0;
        s0_exp_rdata_q   = 64'd0;
        s1_exp_valid_q   = 1'b0;
        s1_exp_track_q   = 1'b0;
        s1_exp_bank_q    = 1'b1;
        s1_exp_idx_q     = 2'd0;
        s1_exp_rdata_q   = 64'd0;
        cov_phase_q      = 3'd0;
    end

    always_ff @(posedge clk_i) begin
        f_past_valid_q <= 1'b1;
        if (rst_i) begin
            prev_fstate_q    <= FS_INDEPENDENT;
            prev_flash_inv_q <= 1'b0;
            s0_exp_valid_q   <= 1'b0;
            s0_exp_track_q   <= 1'b0;
            s0_exp_bank_q    <= 1'b0;
            s0_exp_idx_q     <= 2'd0;
            s0_exp_rdata_q   <= 64'd0;
            s1_exp_valid_q   <= 1'b0;
            s1_exp_track_q   <= 1'b0;
            s1_exp_bank_q    <= 1'b1;
            s1_exp_idx_q     <= 2'd0;
            s1_exp_rdata_q   <= 64'd0;
            cov_phase_q      <= 3'd0;
        end else begin
            prev_fstate_q    <= fusion_state_i;
            prev_flash_inv_q <= f_do_flash_inv_o;

            // Update golden coherent byte for the universally tracked line
            if (dma_wr_valid_i && (dma_wr_line_c == f_track_line)) begin
                gold_byte_q <= dma_wr_byte_i;
            end else if (s1_wr_valid_i && (s1_wr_line_c == f_track_line)) begin
                gold_byte_q <= s1_wr_byte_i;
            end else if (s0_wr_valid_i && (s0_wr_line_c == f_track_line)) begin
                gold_byte_q <= s0_wr_byte_i;
            end

            // Capture expected coherent word at the lookup linearization point
            s0_exp_valid_q <= s0_req_hit_o;
            s0_exp_track_q <= s0_req_hit_o && (s0_req_line_c == f_track_line);
            s0_exp_bank_q  <= mode_fused_o ? s0_req_pa_i[6]   : 1'b0;
            s0_exp_idx_q   <= mode_fused_o ? s0_req_pa_i[8:7] : s0_req_pa_i[7:6];
            s0_exp_rdata_q <= gold_word_c;
            s1_exp_valid_q <= s1_req_hit_o;
            s1_exp_track_q <= s1_req_hit_o && (s1_req_line_c == f_track_line);
            s1_exp_bank_q  <= mode_fused_o ? s1_req_pa_i[6]   : 1'b1;
            s1_exp_idx_q   <= mode_fused_o ? s1_req_pa_i[8:7] : s1_req_pa_i[7:6];
            s1_exp_rdata_q <= gold_word_c;

            // Cover milestone progression (Split -> SWMR Snoop -> Fuse -> Split)
            if (cov_phase_q == 3'd0 && !mode_fused_o && s1_req_hit_o) begin
                cov_phase_q <= 3'd1;
            end else if (cov_phase_q == 3'd1 && !mode_fused_o && s0_wr_valid_i && (o_snoop_inv_cnt_o != 32'd0)) begin
                cov_phase_q <= 3'd2;
            end else if (cov_phase_q == 3'd2 && fusion_state_i == FS_STOP_ADMIT) begin
                cov_phase_q <= 3'd3;
            end else if (cov_phase_q == 3'd3 && dual_bank_hit_o) begin
                cov_phase_q <= 3'd4;
            end else if (cov_phase_q == 3'd4 && fusion_state_i == FS_SPLIT_DRAIN) begin
                cov_phase_q <= 3'd5;
            end else if (cov_phase_q == 3'd5 && !mode_fused_o && fusion_state_i == FS_INDEPENDENT && s0_req_hit_o) begin
                cov_phase_q <= 3'd6;
            end
        end
    end

    // =========================================================================
    // Formal Environment Assumptions
    // =========================================================================
    always_comb begin
        if (!f_past_valid_q) begin
            assume(rst_i == 1'b1);
        end else begin
            assume(rst_i == 1'b0);
        end

        assume(fusion_state_i <= FS_RESTORE);

        if (f_past_valid_q && !rst_i) begin
            case (prev_fstate_q)
                FS_INDEPENDENT:  assume(fusion_state_i == FS_INDEPENDENT  || fusion_state_i == FS_STOP_ADMIT);
                FS_STOP_ADMIT:   assume(fusion_state_i == FS_DRAIN_EXPORT);
                FS_DRAIN_EXPORT: assume(fusion_state_i == FS_DRAIN_EXPORT || fusion_state_i == FS_FUSED_RUN);
                FS_FUSED_RUN:    assume(fusion_state_i == FS_FUSED_RUN    || fusion_state_i == FS_SPLIT_DRAIN);
                FS_SPLIT_DRAIN:  assume(fusion_state_i == FS_SPLIT_DRAIN  || fusion_state_i == FS_RESTORE);
                FS_RESTORE:      assume(fusion_state_i == FS_INDEPENDENT);
                default:         assume(fusion_state_i == FS_INDEPENDENT);
            endcase
        end
    end

    // Unpack bank arrays cleanly for inductive assertions
    logic [F_TAG_W-1:0] b0_tag_v [0:F_BANK_LINES-1];
    logic [F_TAG_W-1:0] b1_tag_v [0:F_BANK_LINES-1];
    logic [63:0]        b0_dat_v [0:F_BANK_LINES-1];
    logic [63:0]        b1_dat_v [0:F_BANK_LINES-1];
    for (genvar gj = 0; gj < F_BANK_LINES; gj = gj + 1) begin : g_unpack
        assign b0_tag_v[gj] = f_b0_tag_flat_o[gj*F_TAG_W +: F_TAG_W];
        assign b1_tag_v[gj] = f_b1_tag_flat_o[gj*F_TAG_W +: F_TAG_W];
        assign b0_dat_v[gj] = f_b0_data_flat_o[gj*64 +: 64];
        assign b1_dat_v[gj] = f_b1_data_flat_o[gj*64 +: 64];
    end

    // P1-2: Expected same-cycle bank/index invalidation mask for registered sync responses
    logic [F_BANK_LINES-1:0] exp_b0_inv_c, exp_b1_inv_c;
    always_comb begin
        exp_b0_inv_c = {F_BANK_LINES{1'b0}};
        exp_b1_inv_c = {F_BANK_LINES{1'b0}};
        if (!mode_fused_o) begin
            if (s0_wr_valid_i) begin
                exp_b0_inv_c[s0_wr_pa_i[7:6]] = 1'b1;
                exp_b1_inv_c[s0_wr_pa_i[7:6]] = 1'b1;
            end
            if (s1_wr_valid_i) begin
                exp_b1_inv_c[s1_wr_pa_i[7:6]] = 1'b1;
                exp_b0_inv_c[s1_wr_pa_i[7:6]] = 1'b1;
            end
            if (dma_wr_valid_i) begin
                if (dma_snoop_all_i) begin
                    exp_b0_inv_c = {F_BANK_LINES{1'b1}};
                    exp_b1_inv_c = {F_BANK_LINES{1'b1}};
                end else begin
                    exp_b0_inv_c[dma_wr_pa_i[7:6]] = 1'b1;
                    exp_b1_inv_c[dma_wr_pa_i[7:6]] = 1'b1;
                end
            end
        end else begin
            if (s0_wr_valid_i) begin
                if (!s0_wr_pa_i[6]) exp_b0_inv_c[s0_wr_pa_i[8:7]] = 1'b1;
                else                exp_b1_inv_c[s0_wr_pa_i[8:7]] = 1'b1;
            end
            if (s1_wr_valid_i) begin
                if (!s1_wr_pa_i[6]) exp_b0_inv_c[s1_wr_pa_i[8:7]] = 1'b1;
                else                exp_b1_inv_c[s1_wr_pa_i[8:7]] = 1'b1;
            end
            if (dma_wr_valid_i) begin
                if (dma_snoop_all_i) begin
                    exp_b0_inv_c = {F_BANK_LINES{1'b1}};
                    exp_b1_inv_c = {F_BANK_LINES{1'b1}};
                end else if (!dma_wr_pa_i[6]) begin
                    exp_b0_inv_c[dma_wr_pa_i[8:7]] = 1'b1;
                end else begin
                    exp_b1_inv_c[dma_wr_pa_i[8:7]] = 1'b1;
                end
            end
        end
    end
    wire s0_exp_inv_c = s0_exp_bank_q ? exp_b1_inv_c[s0_exp_idx_q] : exp_b0_inv_c[s0_exp_idx_q];
    wire s1_exp_inv_c = s1_exp_bank_q ? exp_b1_inv_c[s1_exp_idx_q] : exp_b0_inv_c[s1_exp_idx_q];

    // =========================================================================
    // Safety & Coherency Assertions (Proved by BMC & Unbounded k-Induction!)
    // =========================================================================
    integer i;
    always @(posedge clk_i) begin
        if (f_past_valid_q && !rst_i) begin
            // 1. Registered synchronous lookup response MUST be 100% coherent
            //    and masked cleanly during flash invalidation (P0-POD-2) AND
            //    same-cycle bank/index snoop invalidation (P1-2)
            assert(s0_rsp_valid_o == (s0_exp_valid_q && !f_do_flash_inv_o && !s0_exp_inv_c));
            assert(s1_rsp_valid_o == (s1_exp_valid_q && !f_do_flash_inv_o && !s1_exp_inv_c));
            if (s0_exp_track_q && !f_do_flash_inv_o && !s0_exp_inv_c) assert(s0_rsp_rdata_o == s0_exp_rdata_q);
            if (s1_exp_track_q && !f_do_flash_inv_o && !s1_exp_inv_c) assert(s1_rsp_rdata_o == s1_exp_rdata_q);

            // 2. Same-cycle hit on tracked line MUST match golden coherent data
            if (s0_req_hit_o && (s0_req_line_c == f_track_line)) begin
                assert(s0_req_valid_i && s0_req_ready_o);
                if (!mode_fused_o) begin
                    assert(b0_dat_v[s0_req_pa_i[7:6]] == gold_word_c);
                end else if (!s0_req_pa_i[6]) begin
                    assert(b0_dat_v[s0_req_pa_i[8:7]] == gold_word_c);
                end else begin
                    assert(b1_dat_v[s0_req_pa_i[8:7]] == gold_word_c);
                end
            end
            if (s1_req_hit_o && (s1_req_line_c == f_track_line)) begin
                assert(s1_req_valid_i && s1_req_ready_o);
                if (!mode_fused_o) begin
                    assert(b1_dat_v[s1_req_pa_i[7:6]] == gold_word_c);
                end else if (!s1_req_pa_i[6]) begin
                    assert(b0_dat_v[s1_req_pa_i[8:7]] == gold_word_c);
                end else begin
                    assert(b1_dat_v[s1_req_pa_i[8:7]] == gold_word_c);
                end
            end

            // 3. Same-cycle SWMR write/snoop invalidation precedence (no stale hit)
            if (!mode_fused_o && s0_wr_valid_i && s1_req_valid_i && (s0_wr_line_c == s1_req_line_c)) begin
                assert(!s1_req_hit_o);
            end
            if (!mode_fused_o && s1_wr_valid_i && s0_req_valid_i && (s1_wr_line_c == s0_req_line_c)) begin
                assert(!s0_req_hit_o);
            end
            if (dma_wr_valid_i && s0_req_valid_i && (dma_snoop_all_i || (dma_wr_line_c == s0_req_line_c))) begin
                assert(!s0_req_hit_o);
            end
            if (dma_wr_valid_i && s1_req_valid_i && (dma_snoop_all_i || (dma_wr_line_c == s1_req_line_c))) begin
                assert(!s1_req_hit_o);
            end

            // 4. 1-cycle Flash-Invalidate barrier completeness (zero cross-mode aliasing)
            if (prev_flash_inv_q) begin
                assert(barrier_clean_o);
                assert(f_b0_valid_o == 4'b0000);
                assert(f_b1_valid_o == 4'b0000);
            end
            if (f_do_flash_inv_o) begin
                assert(!s0_req_hit_o && !s1_req_hit_o);
                assert(!s0_rsp_valid_o && !s1_rsp_valid_o);
                assert(!s0_fill_accepted_o && !s1_fill_accepted_o);
            end

            // 4b. P0-POD-1: Cross-slice snoops remain active through FS_STOP_ADMIT
            //     and multi-cycle FS_DRAIN_EXPORT until drain/export completes
            if (fusion_state_i == FS_STOP_ADMIT || fusion_state_i == FS_DRAIN_EXPORT) begin
                assert(!mode_fused_o);
`ifndef MOSAIC_POD_L0_MUTANT_NO_SNOOP
                if (s0_wr_valid_i) assert(s0_to_xbar_snoop_valid_o);
                if (s1_wr_valid_i) assert(s1_to_xbar_snoop_valid_o);
`endif
            end

            // 4c. Lockstep Mode (`lockstep_mode_i == 1'b1`): suppress redundant
            //     cross-slice xbar snoop broadcasts while preserving local-bank
            //     write invalidation, external DMA snoops, and flash-inv masking
            assert(!ls_s0_to_xbar_snoop_valid_o);
            assert(!ls_s1_to_xbar_snoop_valid_o);
            if (ls_f_do_flash_inv_o) begin
                assert(!ls_s0_rsp_valid_o && !ls_s1_rsp_valid_o);
            end
            if (!ls_mode_fused_o && s0_wr_valid_i && s0_req_valid_i && (s0_wr_line_c == s0_req_line_c)) begin
                assert(!ls_s0_req_hit_o);
            end
            if (!ls_mode_fused_o && s1_wr_valid_i && s1_req_valid_i && (s1_wr_line_c == s1_req_line_c)) begin
                assert(!ls_s1_req_hit_o);
            end
            if (dma_wr_valid_i && s0_req_valid_i && (dma_snoop_all_i || (dma_wr_line_c == s0_req_line_c))) begin
                assert(!ls_s0_req_hit_o);
            end
            if (dma_wr_valid_i && s1_req_valid_i && (dma_snoop_all_i || (dma_wr_line_c == s1_req_line_c))) begin
                assert(!ls_s1_req_hit_o);
            end

            // 5. Fused-mode single-port bank arbitration (ZERO 3-port SRAM violations!)
            if (mode_fused_o && s0_req_valid_i && s1_req_valid_i &&
                (s0_req_pa_i[6] == s1_req_pa_i[6]) && (s0_req_line_c != s1_req_line_c) &&
                !f_do_flash_inv_o) begin
                assert(!(s0_req_ready_o && s1_req_ready_o));
                assert(s0_bank_conflict_o ^ s1_bank_conflict_o);
            end

            // 6. Universal Inductive Coherency & Tag-Structure Invariants
            for (i = 0; i < F_BANK_LINES; i = i + 1) begin
                if (f_b0_valid_o[i]) begin
                    if (!mode_fused_o) begin
                        if ({b0_tag_v[i], i[1:0]} == f_track_line) begin
                            assert(b0_dat_v[i] == gold_word_c);
                        end
                    end else begin
                        // Fused Bank 0 strictly owns even lines (pa[6] == 0) & tag[0] == idx[1]
                        assert(b0_tag_v[i][0] == i[1]);
                        if ({b0_tag_v[i][2:1], i[1:0], 1'b0} == f_track_line) begin
                            assert(b0_dat_v[i] == gold_word_c);
                        end
                    end
                end
                if (f_b1_valid_o[i]) begin
                    if (!mode_fused_o) begin
                        if ({b1_tag_v[i], i[1:0]} == f_track_line) begin
                            assert(b1_dat_v[i] == gold_word_c);
                        end
                    end else begin
                        // Fused Bank 1 strictly owns odd lines (pa[6] == 1) & tag[0] == idx[1]
                        assert(b1_tag_v[i][0] == i[1]);
                        if ({b1_tag_v[i][2:1], i[1:0], 1'b1} == f_track_line) begin
                            assert(b1_dat_v[i] == gold_word_c);
                        end
                    end
                end
            end

            // 7. Zero Duplicate Tags in Fused Mode (even lines != odd lines by construction)
            if (mode_fused_o) begin
                for (i = 0; i < F_BANK_LINES; i = i + 1) begin
                    if (f_b0_valid_o[i] && f_b1_valid_o[i]) begin
                        assert({b0_tag_v[i][2:1], i[1:0], 1'b0} !=
                               {b1_tag_v[i][2:1], i[1:0], 1'b1});
                    end
                end
            end

`ifdef FORMAL_COVER
            // Liveness cover targets
            cover(cov_phase_q == 3'd6);
            cover(dual_bank_hit_o && !s0_req_pa_i[6] && s1_req_pa_i[6]);
            cover(dual_bank_hit_o && s0_req_pa_i[6] && !s1_req_pa_i[6]);
            cover(mode_fused_o && s0_req_hit_o && s1_req_hit_o && (s0_req_line_c == s1_req_line_c));
            cover(mode_fused_o && (s0_bank_conflict_o || s1_bank_conflict_o));
            // P0-POD-1 multi-cycle FS_DRAIN_EXPORT active snoop + P0-POD-2 flash-inv mask + lockstep hit
            cover(fusion_state_i == FS_DRAIN_EXPORT && prev_fstate_q == FS_DRAIN_EXPORT && s0_to_xbar_snoop_valid_o);
            cover(f_do_flash_inv_o && s0_exp_valid_q && !s0_rsp_valid_o);
            cover(!ls_mode_fused_o && s0_wr_valid_i && ls_s1_req_hit_o && (s0_wr_line_c == s1_req_line_c));
`endif
        end
    end

endmodule : pod_tile_l0_coherency_harness

`default_nettype wire
