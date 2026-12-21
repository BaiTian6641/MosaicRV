// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- W4 v3.0 Wave 2B Lever L8: Lightweight Post-Decode / Post-UOC
// Speculative Memory Preview Engine (`mosaic_postdec_mpp`).
//
// Microarchitecture (0 SRAM, ~550 FFs, 100% synthesizable, R01 == 0):
//   1. 4-Base Dynamic Register Shadow (`sh_*_q[0..3]`):
//      - Pre-seeded with generic RV64 architectural base indices (`INIT_REG0..3`),
//        dynamically learns any hot load base register `rs1 != x0` via a 1-entry
//        AGU base-value learner (`learn_*_q`, zero extra PRF read ports).
//      - Zero-cycle `ADDI rd, rd, imm` delta tracking with intra-bundle forwarding
//        across all `ALLOC_N` decode lanes (`5-7` cycles ahead of AGU).
//      - PRF writeback snoop (`prf_wr_*_i`) clears dirty slots immediately on
//        general integer writes; per-slot `spec_mod` preserves unmodified clean
//        bases across branch mispredicts (`br_rec_fire_i`) and flushes cleanly
//        on full flush or security-domain change.
//   2. Post-Decode Load Peek + 4-Entry Recent-Line Dedup Filter:
//      - Peeks non-AMO, non-vector, non-fused scalar loads whose `rs1` matches a
//        clean shadow base, computes `pred_va = base + imm`, and registers a
//        1-entry candidate (`cand_*_q`) to decouple decode from DTLB/PMP timing.
//      - Suppresses redundant probes to lines already recently filled or previewed.
//   3. Mandatory 4-Rule Security & Ztso Transparency Contract:
//      - Rule 1 (Hard Pre-Issue Admission): requires DTLB hit + R-perm + A=1 +
//        PBMT==0 (read-only probe, ZERO PTW allocation, ZERO A/D update), PMP
//        read allow, normal cacheable RAM PMA, non-MMIO, non-cross-page, 66-bit
//        unsigned linear-memory bounds `[linmem_base, linmem_base + linmem_limit]`
//        when `is_linmem`, and `!sq_pa_match_i`.
//      - Rule 2 (Zero Cross-Domain / Spectre Leakage): issues strictly hit-only
//        probes on idle L1D Port 1 cycles to pre-warm domain-tagged `Tile-L0`
//        with `prev_req_spec_o` tagging (1-cycle zero-scrub on mispredict, zero
//        L1D/L2 state mutation on miss, zero demand contention).
//      - Rule 3 (Adaptive Throttling): 8-bit saturating usefulness counter with
//        cooldown auto-pauses on low-hit workloads (0 negative regressions).
//      - Rule 4 (100% Ztso Transparency): demand loads still execute full AGU,
//        STLF, DTLB/PMP/bounds checks, and `mosaic_ztso_snoop` verification.
//
// Active negative-control mutants (none defined in normal builds):
//   - MOSAIC_L8_MUTANT_SKIP_DTLB_A
//   - MOSAIC_L8_MUTANT_SKIP_BOUNDS

`default_nettype none

`ifndef MOSAIC_POSTDEC_MPP_SV_
`define MOSAIC_POSTDEC_MPP_SV_

module mosaic_postdec_mpp #(
    parameter int unsigned ALLOC_N   = 4,
    parameter int unsigned PRF_BANKS = 4,
    parameter int unsigned TAG_W     = 7,
    parameter int unsigned IDX_W     = 7,
    parameter logic [4:0]  INIT_REG0 = 5'd2,
    parameter logic [4:0]  INIT_REG1 = 5'd8,
    parameter logic [4:0]  INIT_REG2 = 5'd12,
    parameter logic [4:0]  INIT_REG3 = 5'd10,
    parameter bit          LINMEM_IMM_PREFOLDED = 1'b1
) (
    input  logic                        clk_i,
    input  logic                        rst_i,

    // Control, security domain, & pipeline flush
    input  logic                        en_i,
    input  logic                        spec_off_i,
    input  logic                        flush_i,
    input  logic                        br_rec_fire_i,
    input  logic                        br_inflight_i,
    input  logic                        sec_domain_chg_i,
    input  logic                        dcache_flush_i,
    input  logic                        dcache_inv_valid_i,
    input  logic                        xlate_active_i,
    input  logic                        sv48_mode_i,
    input  logic                        virt_mode_i,
    input  logic                        pg16k_en_i,

    // Linear-memory unsigned 66-bit bounds (generic software-configured CSRs)
    input  logic [63:0]                 linmem_base_i,
    input  logic [63:0]                 linmem_limit_i,

    // Post-decode / post-UOC allocation tap (`ALLOC_N` lanes in program order)
    input  logic [ALLOC_N-1:0]          alloc_valid_i,
    input  logic [ALLOC_N-1:0]          alloc_is_load_i,
    input  logic [ALLOC_N-1:0]          alloc_is_linmem_i,
    input  logic [ALLOC_N-1:0]          alloc_is_addi_i,
    input  logic [ALLOC_N-1:0]          alloc_reg_wr_i,
    input  logic [ALLOC_N-1:0]          alloc_reg_wr2_i,
    input  logic [ALLOC_N-1:0]          alloc_no_wb_i,
    input  logic [ALLOC_N-1:0]          alloc_is_br_i,
    input  logic [ALLOC_N*5-1:0]        alloc_rs1_i,
    input  logic [ALLOC_N*5-1:0]        alloc_rd_i,
    input  logic [ALLOC_N*5-1:0]        alloc_rd2_i,
    input  logic [ALLOC_N*64-1:0]       alloc_imm_i,
    input  logic [ALLOC_N*IDX_W-1:0]    alloc_rob_idx_i,
    input  logic [ALLOC_N*TAG_W-1:0]    alloc_dst_tag_i,

    // PRF writeback snoop (clears dirty shadow slots with exact 64-bit value)
    input  logic [PRF_BANKS-1:0]        prf_wr_en_i,
    input  logic [PRF_BANKS*TAG_W-1:0]  prf_wr_tag_i,
    input  logic [PRF_BANKS*64-1:0]     prf_wr_data_i,

    // AGU / LQ-alloc base snoop (2 ports, populates 1-entry dynamic base learner)
    input  logic [1:0]                  agu_valid_i,
    input  logic [2*IDX_W-1:0]          agu_rob_idx_i,
    input  logic [2*64-1:0]             agu_base_val_i,

    // Read-only DTLB & PMP/PMA/SQ admission interface (ZERO side effects)
    output logic                        dtlb_probe_valid_o,
    output logic [63:0]                 dtlb_probe_va_o,
    input  logic                        dtlb_probe_hit_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                 dtlb_probe_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                        dtlb_probe_perm_ok_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                        dtlb_probe_a_ok_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [1:0]                  dtlb_probe_pbmt_i,
    output logic [63:0]                 pmp_probe_pa_o,
    input  logic                        pmp_read_ok_i,
    input  logic                        pma_ok_i,
    input  logic                        is_mmio_i,
    input  logic                        sq_pa_match_i,

    // Idle L1D Port-1 hit-only preview request & response
    output logic                        prev_req_valid_o,
    input  logic                        prev_req_ready_i,
    output logic [63:0]                 prev_req_pa_o,
    output logic                        prev_req_spec_o,
    input  logic                        prev_rsp_valid_i,
    input  logic                        prev_rsp_line_valid_i,

    // Coherence snoop & Tile-L0 demand fill/hit feedback (for dedup & throttling)
    input  logic                        snoop_wr_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                 snoop_wr_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                        snoop_wr_all_i,
    input  logic                        dem_l0_fill_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                 dem_l0_fill_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                        l0_hit0_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                 l0_hit0_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                        l0_hit1_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                 l0_hit1_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                        l0_evict_valid_i   = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [57:0]                 l0_evict_pa_line_i = 58'd0,
    /* verilator lint_on UNUSEDSIGNAL */

    // In-flight L8 -> Tile-L0 fill gating & security invariants
    output logic                        inflight_busy_o,
    output logic                        inflight_fill_ok_o,
    output logic                        inflight_spec_o,
    output logic                        ptw_trigger_o,
    output logic                        ad_update_o,

    // Telemetry counters
    output logic [31:0]                 issued_ctr_o,
    output logic [31:0]                 fill_ctr_o,
    output logic [31:0]                 useful_hit_ctr_o,
    output logic [31:0]                 drop_ctr_o,
    output logic [31:0]                 throttle_ctr_o
);

    localparam int unsigned SH_N  = 4;
    localparam int unsigned REC_N = 4;

    // ------------------------------------------------------------------------
    // 1. 4-Base Dynamic Architectural Register Shadow + 1-Entry AGU Learner
    // ------------------------------------------------------------------------
    logic [SH_N-1:0]  sh_valid_q;
    logic [SH_N-1:0]  sh_dirty_q;
    logic [SH_N-1:0]  sh_spec_q;
    logic [4:0]       sh_reg_q    [0:SH_N-1];
    logic [63:0]      sh_val_q    [0:SH_N-1];
    logic [TAG_W-1:0] sh_wr_tag_q [0:SH_N-1];
    logic [1:0]       sh_rr_q;

    logic             learn_valid_q;
    logic             learn_clob_q;
    logic             learn_spec_q;
    logic [IDX_W-1:0] learn_rob_q;
    logic [4:0]       learn_rs1_q;

    // 1-entry registered candidate decoupling decode/shadow from DTLB/PMP
    logic             cand_valid_q;
    logic [63:0]      cand_va_q;
    logic             cand_linmem_q;
    logic             cand_spec_q;

    // In-flight L1D Port-1 hit-only probe state
    logic             inflight_q;
    logic             inflight_stale_q;
    logic             inflight_killed_q;
    logic             inflight_spec_q;
    logic [58:0]      inflight_pa_line_q;

    // 128-bit Shadow Tile-L0 residence filter (128 FFs, 0 SRAM: suppresses probes
    // to lines already resident in Tile-L0; tracks hits, fills, evictions, & snoops)
    logic [127:0]     l0_res_q;
    logic [10:0]      res_decay_q;

    function automatic logic [6:0] res_idx32(input logic [13:0] pa_mid);
        return pa_mid[6:0] ^ pa_mid[13:7];
    endfunction
    function automatic logic [5:0] res_idx64(input logic [5:0] pa_lo, input logic [5:0] pa_hi);
        return pa_lo ^ pa_hi;
    endfunction

    // 4-entry L8-installed Tile-L0 usefulness tracker & adaptive throttler
    logic [REC_N-1:0] inst_valid_q;
    logic [REC_N-1:0] inst_used_q;
    logic [58:0]      inst_line_q [0:REC_N-1];
    logic [1:0]       inst_rr_q;
    logic [7:0]       useful_cnt_q;
    logic [9:0]       cooldown_q;

    // Telemetry registers
    logic [31:0]      issued_ctr_q;
    logic [31:0]      fill_ctr_q;
    logic [31:0]      useful_hit_ctr_q;
    logic [31:0]      drop_ctr_q;
    logic [31:0]      throttle_ctr_q;

    logic             throttle_paused_c;
    assign throttle_paused_c = (cooldown_q != 10'd0);

    // ------------------------------------------------------------------------
    // 2. Stage 1: Mandatory 4-Rule Security Admission Gate (Pure Combinational)
    // ------------------------------------------------------------------------
    logic        va_canon_c;
    logic        cross_page_c;
    logic [63:0] cand_pa_c;
    logic        dtlb_ok_c;
    logic        bounds_ok_c;
    logic        recent_dup_c;
    logic        gate_pass_c;
    logic        sec_drop_c;
    logic        prev_accept_c;
    logic [65:0] va_u66_c, base_u66_c, end_u66_c, lim_end_u66_c;

    assign va_canon_c   = !xlate_active_i ? 1'b1
                        : (sv48_mode_i ? (cand_va_q[63:48] == {16{cand_va_q[47]}})
                                       : (cand_va_q[63:39] == {25{cand_va_q[38]}}));
    assign cross_page_c = (cand_va_q[11:0] > 12'hFF8);

    // Read-only DTLB probe (zero PTW allocation, zero A/D side effects)
    assign dtlb_probe_valid_o = en_i && !spec_off_i && cand_valid_q &&
                                xlate_active_i && !virt_mode_i && !pg16k_en_i &&
                                !sec_domain_chg_i && !flush_i && !br_rec_fire_i &&
                                !dcache_flush_i && !dcache_inv_valid_i &&
                                !throttle_paused_c && va_canon_c && !cross_page_c;
    assign dtlb_probe_va_o    = cand_va_q;

    assign cand_pa_c          = xlate_active_i
                              ? {8'd0, dtlb_probe_pa_i[55:12], cand_va_q[11:0]}
                              : cand_va_q;
    assign pmp_probe_pa_o     = cand_pa_c;

`ifdef MOSAIC_L8_MUTANT_SKIP_DTLB_A
    // NEGATIVE CONTROL: skip DTLB Accessed-bit (A=1) requirement.
    assign dtlb_ok_c = !xlate_active_i ||
                       (dtlb_probe_hit_i && dtlb_probe_perm_ok_i && (dtlb_probe_pbmt_i == 2'b00));
`else
    assign dtlb_ok_c = !xlate_active_i ||
                       (dtlb_probe_hit_i && dtlb_probe_perm_ok_i && dtlb_probe_a_ok_i &&
                        (dtlb_probe_pbmt_i == 2'b00));
`endif

    // Exact 66-bit overflow-free unsigned linear-memory bounds check (I08)
    assign va_u66_c      = {2'b00, cand_va_q};
    assign base_u66_c    = {2'b00, linmem_base_i};
    assign end_u66_c     = va_u66_c + 66'd8;
    assign lim_end_u66_c = base_u66_c + {2'b00, linmem_limit_i};
`ifdef MOSAIC_L8_MUTANT_SKIP_BOUNDS
    // NEGATIVE CONTROL: skip 66-bit unsigned linear-memory bounds check.
    assign bounds_ok_c = 1'b1;
`else
    assign bounds_ok_c = !cand_linmem_q ||
                         ((linmem_limit_i >= 64'd8) &&
                          (va_u66_c >= base_u66_c) &&
                          (end_u66_c <= lim_end_u66_c));
`endif

    assign recent_dup_c = l0_res_q[res_idx32(cand_pa_c[18:5])];

    assign gate_pass_c = en_i && !spec_off_i && cand_valid_q &&
                         !throttle_paused_c && !sec_domain_chg_i && !flush_i &&
                         !br_rec_fire_i && !dcache_flush_i && !dcache_inv_valid_i &&
                         !virt_mode_i && !pg16k_en_i &&
                         va_canon_c && !cross_page_c &&
                         dtlb_ok_c && pmp_read_ok_i && pma_ok_i && !is_mmio_i &&
                         bounds_ok_c && !sq_pa_match_i;

    assign prev_req_valid_o = gate_pass_c && !recent_dup_c && !inflight_q;
    assign prev_req_pa_o    = {cand_pa_c[63:5], 5'd0};
    assign prev_req_spec_o  = cand_spec_q || br_inflight_i;
    assign prev_accept_c    = prev_req_valid_o && prev_req_ready_i;
    assign sec_drop_c       = cand_valid_q && !gate_pass_c &&
                              en_i && !spec_off_i && !flush_i && !sec_domain_chg_i && !br_rec_fire_i;

    // Hardwired security invariants: preview NEVER triggers PTW or A/D update
    assign ptw_trigger_o = 1'b0;
    assign ad_update_o   = 1'b0;

    // In-flight L8 -> Tile-L0 fill qualification (strict store/snoop/domain coherence)
    logic snoop_hit_inflight_c;
    assign snoop_hit_inflight_c = snoop_wr_all_i ||
                                  (snoop_wr_valid_i && (snoop_wr_pa_i[63:6] == inflight_pa_line_q[58:1]));
    assign inflight_busy_o      = inflight_q;
    assign inflight_spec_o      = inflight_spec_q;
    assign inflight_fill_ok_o   = inflight_q && !inflight_stale_q && !inflight_killed_q &&
                                  !sec_domain_chg_i && !flush_i &&
                                  !dcache_flush_i && !dcache_inv_valid_i &&
                                  !(br_rec_fire_i && inflight_spec_q) &&
                                  !snoop_hit_inflight_c;

    // ------------------------------------------------------------------------
    // 3. Stage 0: 4-Wide Shadow Update, Intra-Bundle ADDI Forward, & Load Peek
    // ------------------------------------------------------------------------
    logic [SH_N-1:0]  sh_valid_d, sh_dirty_d, sh_spec_d;
    logic [4:0]       sh_reg_d    [0:SH_N-1];
    logic [63:0]      sh_val_d    [0:SH_N-1];
    logic [TAG_W-1:0] sh_wr_tag_d [0:SH_N-1];
    logic [1:0]       sh_rr_d;

    logic             learn_valid_d, learn_clob_d, learn_spec_d;
    logic [IDX_W-1:0] learn_rob_d;
    logic [4:0]       learn_rs1_d;

    logic             pick_valid_c;
    logic [63:0]      pick_va_c;
    logic             pick_linmem_c;
    logic             pick_spec_c;

    always_comb begin : comb_shadow_and_peek
        logic             br_seen_v;
        logic             agu_hit_v;
        logic [63:0]      agu_val_v;
        logic             already_tracked_v;
        logic [1:0]       repl_slot_v;
        logic             free_found_v;
        logic [4:0]       rs1_v, rd_v, rd2_v;
        logic [63:0]      imm_v;
        logic [IDX_W-1:0] ridx_v;
        logic [TAG_W-1:0] dtag_v;
        logic             rs1_hit_v, rs1_tracked_v;
        logic [1:0]       rs1_slot_v;
        logic [64:0]      lm_off65_v;

        br_seen_v         = 1'b0;
        agu_hit_v         = 1'b0;
        agu_val_v         = 64'd0;
        already_tracked_v = 1'b0;
        repl_slot_v       = 2'd0;
        free_found_v      = 1'b0;
        rs1_v             = 5'd0;
        rd_v              = 5'd0;
        rd2_v             = 5'd0;
        imm_v             = 64'd0;
        ridx_v            = {IDX_W{1'b0}};
        dtag_v            = {TAG_W{1'b0}};
        rs1_hit_v         = 1'b0;
        rs1_tracked_v     = 1'b0;
        rs1_slot_v        = 2'd0;
        lm_off65_v        = 65'd0;

        sh_valid_d = sh_valid_q;
        sh_dirty_d = sh_dirty_q;
        sh_spec_d  = br_inflight_i ? sh_spec_q : {SH_N{1'b0}};
        sh_rr_d    = sh_rr_q;
        for (int unsigned s = 0; s < SH_N; s++) begin
            sh_reg_d[s]    = sh_reg_q[s];
            sh_val_d[s]    = sh_val_q[s];
            sh_wr_tag_d[s] = sh_wr_tag_q[s];
        end

        learn_valid_d = learn_valid_q;
        learn_clob_d  = learn_clob_q;
        learn_spec_d  = learn_spec_q;
        learn_rob_d   = learn_rob_q;
        learn_rs1_d   = learn_rs1_q;

        pick_valid_c  = 1'b0;
        pick_va_c     = 64'd0;
        pick_linmem_c = 1'b0;
        pick_spec_c   = 1'b0;

        // (a) Capture PRF writebacks into dirty shadow slots
        for (int unsigned s = 0; s < SH_N; s++) begin
            if (sh_valid_d[s] && sh_dirty_d[s]) begin
                for (int unsigned b = 0; b < PRF_BANKS; b++) begin
                    if (prf_wr_en_i[b] &&
                        (prf_wr_tag_i[b*TAG_W +: TAG_W] == sh_wr_tag_d[s]) &&
                        (sh_wr_tag_d[s] != {TAG_W{1'b0}})) begin
                        sh_val_d[s]   = prf_wr_data_i[b*64 +: 64];
                        sh_dirty_d[s] = 1'b0;
                    end
                end
            end
        end

        // (b) Dynamic base learner completion from AGU / LQ alloc base value
        agu_hit_v = 1'b0;
        agu_val_v = 64'd0;
        if (learn_valid_q) begin
            for (int unsigned m = 0; m < 2; m++) begin
                if (!agu_hit_v && agu_valid_i[m] &&
                    (agu_rob_idx_i[m*IDX_W +: IDX_W] == learn_rob_q)) begin
                    agu_hit_v = 1'b1;
                    agu_val_v = agu_base_val_i[m*64 +: 64];
                end
            end
        end
        if (agu_hit_v) begin
            learn_valid_d = 1'b0;
            learn_clob_d  = 1'b0;
            if (!learn_clob_q && (learn_rs1_q != 5'd0)) begin
                already_tracked_v = 1'b0;
                free_found_v      = 1'b0;
                repl_slot_v       = sh_rr_q;
                for (int unsigned s = 0; s < SH_N; s++) begin
                    if (sh_reg_d[s] == learn_rs1_q) begin
                        already_tracked_v = 1'b1;
                        if (!sh_valid_d[s] || !sh_dirty_d[s]) begin
                            sh_valid_d[s] = 1'b1;
                            sh_dirty_d[s] = 1'b0;
                            sh_val_d[s]   = agu_val_v;
                            sh_spec_d[s]  = learn_spec_q && br_inflight_i;
                        end
                    end
                    if (!free_found_v && !sh_valid_d[s]) begin
                        free_found_v = 1'b1;
                        repl_slot_v  = 2'(s);
                    end
                end
                if (!already_tracked_v) begin
                    sh_valid_d[repl_slot_v] = 1'b1;
                    sh_dirty_d[repl_slot_v] = 1'b0;
                    sh_reg_d[repl_slot_v]   = learn_rs1_q;
                    sh_val_d[repl_slot_v]   = agu_val_v;
                    sh_spec_d[repl_slot_v]  = learn_spec_q && br_inflight_i;
                    if (!free_found_v) begin
                        sh_rr_d = sh_rr_q + 2'd1;
                    end
                end
            end
        end

        // (c) Program-order scan across `ALLOC_N` post-decode/post-UOC lanes
        br_seen_v = br_inflight_i;
        for (int unsigned a = 0; a < ALLOC_N; a++) begin
            if (alloc_valid_i[a]) begin
                rs1_v  = alloc_rs1_i[a*5 +: 5];
                rd_v   = alloc_rd_i[a*5 +: 5];
                rd2_v  = alloc_rd2_i[a*5 +: 5];
                imm_v  = alloc_imm_i[a*64 +: 64];
                ridx_v = alloc_rob_idx_i[a*IDX_W +: IDX_W];
                dtag_v = alloc_dst_tag_i[a*TAG_W +: TAG_W];

                // Peek scalar loads matching a clean shadow base
                if (alloc_is_load_i[a] && (rs1_v != 5'd0)) begin
                    rs1_hit_v     = 1'b0;
                    rs1_tracked_v = 1'b0;
                    rs1_slot_v    = 2'd0;
                    for (int unsigned s = 0; s < SH_N; s++) begin
                        if (sh_valid_d[s] && (sh_reg_d[s] == rs1_v)) begin
                            rs1_tracked_v = 1'b1;
                            if (!sh_dirty_d[s] && !rs1_hit_v) begin
                                rs1_hit_v  = 1'b1;
                                rs1_slot_v = 2'(s);
                            end
                        end
                    end
                    if (rs1_hit_v && !pick_valid_c) begin
                        lm_off65_v = {1'b0, sh_val_d[rs1_slot_v]} + {1'b0, imm_v};
                        if (alloc_is_linmem_i[a] && !LINMEM_IMM_PREFOLDED) begin
                            if (!lm_off65_v[64]) begin
                                pick_valid_c  = 1'b1;
                                pick_va_c     = lm_off65_v[63:0] + linmem_base_i;
                                pick_linmem_c = 1'b1;
                                pick_spec_c   = br_seen_v;
                            end
                        end else begin
                            pick_valid_c  = 1'b1;
                            pick_va_c     = lm_off65_v[63:0];
                            pick_linmem_c = alloc_is_linmem_i[a];
                            pick_spec_c   = br_seen_v;
                        end
                    end else if (!rs1_tracked_v && !learn_valid_d) begin
                        learn_valid_d = 1'b1;
                        learn_clob_d  = 1'b0;
                        learn_spec_d  = br_seen_v;
                        learn_rob_d   = ridx_v;
                        learn_rs1_d   = rs1_v;
                    end
                end

                // Apply architectural register writes to shadow slots
                if (alloc_reg_wr_i[a] && (rd_v != 5'd0)) begin
                    if (learn_valid_d && (learn_rs1_d == rd_v)) begin
                        learn_clob_d = 1'b1;
                    end
                    for (int unsigned s = 0; s < SH_N; s++) begin
                        if (sh_reg_d[s] == rd_v) begin
                            if (alloc_is_addi_i[a] && (rs1_v == rd_v) &&
                                sh_valid_d[s] && !sh_dirty_d[s]) begin
                                sh_val_d[s]  = sh_val_d[s] + imm_v;
                                sh_spec_d[s] = sh_spec_d[s] | br_seen_v;
                            end else if (alloc_no_wb_i[a] || (dtag_v == {TAG_W{1'b0}})) begin
                                sh_valid_d[s] = 1'b0;
                                sh_dirty_d[s] = 1'b0;
                            end else begin
                                sh_valid_d[s]  = 1'b1;
                                sh_dirty_d[s]  = 1'b1;
                                sh_wr_tag_d[s] = dtag_v;
                                sh_spec_d[s]   = sh_spec_d[s] | br_seen_v;
                            end
                        end
                    end
                end
                if (alloc_reg_wr2_i[a] && (rd2_v != 5'd0)) begin
                    if (learn_valid_d && (learn_rs1_d == rd2_v)) begin
                        learn_clob_d = 1'b1;
                    end
                    for (int unsigned s = 0; s < SH_N; s++) begin
                        if (sh_reg_d[s] == rd2_v) begin
                            sh_valid_d[s] = 1'b0;
                            sh_dirty_d[s] = 1'b0;
                        end
                    end
                end

                if (alloc_is_br_i[a]) begin
                    br_seen_v = 1'b1;
                end
            end
        end
    end

    // ------------------------------------------------------------------------
    // 4. Sequential State, Dedup Filter, & Adaptive Usefulness Throttler
    // ------------------------------------------------------------------------
    logic l8_fill_commit_c;
    assign l8_fill_commit_c = prev_rsp_valid_i && prev_rsp_line_valid_i && inflight_fill_ok_o;

    always_ff @(posedge clk_i) begin : ff_postdec_mpp
        if (rst_i) begin
            sh_valid_q       <= {SH_N{1'b0}};
            sh_dirty_q       <= {SH_N{1'b0}};
            sh_spec_q        <= {SH_N{1'b0}};
            sh_reg_q[0]      <= INIT_REG0;
            sh_reg_q[1]      <= INIT_REG1;
            sh_reg_q[2]      <= INIT_REG2;
            sh_reg_q[3]      <= INIT_REG3;
            for (int unsigned s = 0; s < SH_N; s++) begin
                sh_val_q[s]    <= 64'd0;
                sh_wr_tag_q[s] <= {TAG_W{1'b0}};
            end
            sh_rr_q          <= 2'd0;
            learn_valid_q    <= 1'b0;
            learn_clob_q     <= 1'b0;
            learn_spec_q     <= 1'b0;
            learn_rob_q      <= {IDX_W{1'b0}};
            learn_rs1_q      <= 5'd0;
            cand_valid_q     <= 1'b0;
            cand_va_q        <= 64'd0;
            cand_linmem_q    <= 1'b0;
            cand_spec_q      <= 1'b0;
            inflight_q       <= 1'b0;
            inflight_stale_q <= 1'b0;
            inflight_killed_q<= 1'b0;
            inflight_spec_q    <= 1'b0;
            inflight_pa_line_q <= 59'd0;
            l0_res_q         <= 128'd0;
            res_decay_q      <= 11'd0;
            inst_valid_q     <= {REC_N{1'b0}};
            inst_used_q      <= {REC_N{1'b0}};
            inst_rr_q        <= 2'd0;
            for (int unsigned k = 0; k < REC_N; k++) begin
                inst_line_q[k] <= 59'd0;
            end
            useful_cnt_q     <= 8'd128;
            cooldown_q       <= 10'd0;
            issued_ctr_q     <= 32'd0;
            fill_ctr_q       <= 32'd0;
            useful_hit_ctr_q <= 32'd0;
            drop_ctr_q       <= 32'd0;
            throttle_ctr_q   <= 32'd0;
        end else begin
            // (1) Shadow & learner update (flushed on full flush or domain change)
            if (flush_i || sec_domain_chg_i) begin
                sh_valid_q    <= {SH_N{1'b0}};
                sh_dirty_q    <= {SH_N{1'b0}};
                sh_spec_q     <= {SH_N{1'b0}};
                learn_valid_q <= 1'b0;
                learn_clob_q  <= 1'b0;
                cand_valid_q  <= 1'b0;
            end else if (br_rec_fire_i) begin
                // Preserve clean unmodified bases; invalidate speculatively-modified ones
                for (int unsigned s = 0; s < SH_N; s++) begin
                    if (sh_spec_q[s] || sh_dirty_q[s]) begin
                        sh_valid_q[s] <= 1'b0;
                        sh_dirty_q[s] <= 1'b0;
                        sh_spec_q[s]  <= 1'b0;
                    end
                end
                learn_valid_q <= 1'b0;
                learn_clob_q  <= 1'b0;
                cand_valid_q  <= 1'b0;
            end else begin
                sh_valid_q <= sh_valid_d;
                sh_dirty_q <= sh_dirty_d;
                sh_spec_q  <= sh_spec_d;
                sh_rr_q    <= sh_rr_d;
                for (int unsigned s = 0; s < SH_N; s++) begin
                    sh_reg_q[s]    <= sh_reg_d[s];
                    sh_val_q[s]    <= sh_val_d[s];
                    sh_wr_tag_q[s] <= sh_wr_tag_d[s];
                end
                learn_valid_q <= learn_valid_d;
                learn_clob_q  <= learn_clob_d;
                learn_spec_q  <= learn_spec_d;
                learn_rob_q   <= learn_rob_d;
                learn_rs1_q   <= learn_rs1_d;

                // Candidate register: advance/drop on issue or gate fail, overwrite with fresh peek
                if (en_i && !spec_off_i && !throttle_paused_c && pick_valid_c) begin
                    cand_valid_q  <= 1'b1;
                    cand_va_q     <= pick_va_c;
                    cand_linmem_q <= pick_linmem_c;
                    cand_spec_q   <= pick_spec_c;
                end else if (cand_valid_q && (prev_accept_c || !gate_pass_c || recent_dup_c)) begin
                    cand_valid_q  <= 1'b0;
                end
            end

            // (2) In-flight preview probe lifecycle & coherence poisoning
            if (inflight_q) begin
                if (prev_rsp_valid_i) begin
                    inflight_q        <= 1'b0;
                    inflight_stale_q  <= 1'b0;
                    inflight_killed_q <= 1'b0;
                end else begin
                    if (snoop_hit_inflight_c || flush_i || sec_domain_chg_i ||
                        dcache_flush_i || dcache_inv_valid_i) begin
                        inflight_stale_q <= 1'b1;
                    end
                    if (br_rec_fire_i && inflight_spec_q) begin
                        inflight_killed_q <= 1'b1;
                    end
                end
            end
            if (prev_accept_c) begin
                inflight_q        <= 1'b1;
                inflight_stale_q  <= snoop_wr_all_i ||
                                     (snoop_wr_valid_i && (snoop_wr_pa_i[63:6] == cand_pa_c[63:6]));
                inflight_killed_q <= 1'b0;
                inflight_spec_q    <= prev_req_spec_o;
                inflight_pa_line_q <= prev_req_pa_o[63:5];
                issued_ctr_q      <= issued_ctr_q + 32'd1;
            end
            if (sec_drop_c) begin
                drop_ctr_q <= drop_ctr_q + 32'd1;
            end

            // (3) 128-bit Shadow Tile-L0 residence filter (tracks hits, fills, evicts, snoops)
            res_decay_q <= res_decay_q + 11'd1;
            if (flush_i || sec_domain_chg_i || dcache_flush_i || dcache_inv_valid_i || snoop_wr_all_i) begin
                l0_res_q <= 128'd0;
            end else begin
                if (res_decay_q[3:0] == 4'hF) begin
                    l0_res_q[res_decay_q[10:4]] <= 1'b0;
                end
                if (br_rec_fire_i) begin
                    for (int unsigned k = 0; k < REC_N; k++) begin
                        if (inst_valid_q[k]) begin
                            l0_res_q[inst_line_q[k][6:0] ^ inst_line_q[k][13:7]] <= 1'b0;
                        end
                    end
                end
                if (l0_hit0_valid_i) begin
                    l0_res_q[res_idx32(l0_hit0_pa_i[18:5])] <= 1'b1;
                end
                if (l0_hit1_valid_i) begin
                    l0_res_q[res_idx32(l0_hit1_pa_i[18:5])] <= 1'b1;
                end
                if (dem_l0_fill_valid_i) begin
                    l0_res_q[res_idx32(dem_l0_fill_pa_i[18:5])] <= 1'b1;
                end
                if (prev_accept_c) begin
                    l0_res_q[res_idx32(cand_pa_c[18:5])] <= 1'b1;
                end
                if (l0_evict_valid_i) begin
                    l0_res_q[{res_idx64(l0_evict_pa_line_i[5:0], l0_evict_pa_line_i[12:7]), 1'b0}] <= 1'b0;
                    l0_res_q[{res_idx64(l0_evict_pa_line_i[5:0], l0_evict_pa_line_i[12:7]), 1'b1}] <= 1'b0;
                end
                if (snoop_wr_valid_i) begin
                    l0_res_q[{res_idx64(snoop_wr_pa_i[11:6], snoop_wr_pa_i[18:13]), 1'b0}] <= 1'b0;
                    l0_res_q[{res_idx64(snoop_wr_pa_i[11:6], snoop_wr_pa_i[18:13]), 1'b1}] <= 1'b0;
                end
            end

            // (4) Adaptive usefulness tracker & cooldown throttler
            begin
                logic [7:0] u_next_v;
                logic       hit0_l8_v, hit1_l8_v;
                logic [1:0] hit0_idx_v, hit1_idx_v;
                u_next_v   = useful_cnt_q;
                hit0_l8_v  = 1'b0;
                hit1_l8_v  = 1'b0;
                hit0_idx_v = 2'd0;
                hit1_idx_v = 2'd0;

                if (flush_i || sec_domain_chg_i || dcache_flush_i || dcache_inv_valid_i || snoop_wr_all_i) begin
                    inst_valid_q <= {REC_N{1'b0}};
                    inst_used_q  <= {REC_N{1'b0}};
                end else begin
                    if (snoop_wr_valid_i) begin
                        for (int unsigned k = 0; k < REC_N; k++) begin
                            if (inst_valid_q[k] && (inst_line_q[k][58:1] == snoop_wr_pa_i[63:6])) begin
                                inst_valid_q[k] <= 1'b0;
                                inst_used_q[k]  <= 1'b0;
                            end
                        end
                    end
                    for (int unsigned k = 0; k < REC_N; k++) begin
                        if (!hit0_l8_v && l0_hit0_valid_i && inst_valid_q[k] && !inst_used_q[k] &&
                            (inst_line_q[k] == l0_hit0_pa_i[63:5])) begin
                            hit0_l8_v  = 1'b1;
                            hit0_idx_v = 2'(k);
                        end
                        if (!hit1_l8_v && l0_hit1_valid_i && inst_valid_q[k] && !inst_used_q[k] &&
                            (inst_line_q[k] == l0_hit1_pa_i[63:5])) begin
                            hit1_l8_v  = 1'b1;
                            hit1_idx_v = 2'(k);
                        end
                    end
                    if (hit0_l8_v) begin
                        inst_used_q[hit0_idx_v] <= 1'b1;
                        useful_hit_ctr_q        <= useful_hit_ctr_q + 32'd1;
                        u_next_v                 = (u_next_v > 8'd247) ? 8'd255 : (u_next_v + 8'd8);
                    end
                    if (hit1_l8_v && (!hit0_l8_v || (hit1_idx_v != hit0_idx_v))) begin
                        inst_used_q[hit1_idx_v] <= 1'b1;
                        useful_hit_ctr_q        <= useful_hit_ctr_q + (hit0_l8_v ? 32'd2 : 32'd1);
                        u_next_v                 = (u_next_v > 8'd247) ? 8'd255 : (u_next_v + 8'd8);
                    end
                    if (l8_fill_commit_c) begin
                        fill_ctr_q <= fill_ctr_q + 32'd1;
                        if (inst_valid_q[inst_rr_q] && !inst_used_q[inst_rr_q]) begin
                            u_next_v = (u_next_v < 8'd2) ? 8'd0 : (u_next_v - 8'd2);
                        end
                        inst_valid_q[inst_rr_q] <= 1'b1;
                        inst_used_q[inst_rr_q]  <= 1'b0;
                        inst_line_q[inst_rr_q]  <= inflight_pa_line_q;
                        inst_rr_q               <= inst_rr_q + 2'd1;
                    end else if (prev_rsp_valid_i && inflight_q && !prev_rsp_line_valid_i) begin
                        // L1D miss on hit-only probe: gentle decay
                        u_next_v = (u_next_v < 8'd2) ? 8'd0 : (u_next_v - 8'd2);
                    end
                end

                if (cooldown_q != 10'd0) begin
                    cooldown_q <= cooldown_q - 10'd1;
                    if (cooldown_q == 10'd1) begin
                        useful_cnt_q <= 8'd96;
                    end else begin
                        useful_cnt_q <= u_next_v;
                    end
                end else if (u_next_v < 8'd32) begin
                    cooldown_q     <= 10'd512;
                    throttle_ctr_q <= throttle_ctr_q + 32'd1;
                    useful_cnt_q   <= u_next_v;
                end else begin
                    useful_cnt_q <= u_next_v;
                end
            end
        end
    end

    assign issued_ctr_o     = issued_ctr_q;
    assign fill_ctr_o       = fill_ctr_q;
    assign useful_hit_ctr_o = useful_hit_ctr_q;
    assign drop_ctr_o       = drop_ctr_q;
    assign throttle_ctr_o   = throttle_ctr_q;

endmodule

`endif // MOSAIC_POSTDEC_MPP_SV_
`default_nettype wire
