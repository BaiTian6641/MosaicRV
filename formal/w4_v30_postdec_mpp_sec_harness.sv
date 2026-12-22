// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 v3.0 Wave 2B -- Formal Security & Coherence Harness for
// Lever L8 (`rtl/core/lsu_cache/mosaic_postdec_mpp.sv`)
// ============================================================================
// Proves (BMC + Unbounded k-Induction + Cover + 2 Active Mutants KILLED):
//   P1 (Zero PTW / A-D Side Effects):
//       - ptw_trigger_o == 0 and ad_update_o == 0 unconditionally.
//   P2 (Hard Pre-Issue Admission Gate -- Rule 1):
//       - prev_req_valid_o NEVER asserts when disabled, spec_off, flushing,
//         domain-changing, recovering branch, cache-flushing/invalidating,
//         in virtualized/16K mode, non-canonical VA, or cross-page (> 12'hFF8).
//       - Under translation (xlate_active_i), prev_req_valid_o NEVER asserts
//         unless dtlb_probe_hit_i && dtlb_probe_perm_ok_i && dtlb_probe_a_ok_i
//         && (dtlb_probe_pbmt_i == 2'b00).
//         [Kills MOSAIC_L8_MUTANT_SKIP_DTLB_A]
//       - prev_req_valid_o NEVER asserts when !pmp_read_ok_i, !pma_ok_i,
//         is_mmio_i, or sq_pa_match_i.
//       - When linear-memory tagged (cand_linmem_q), prev_req_valid_o NEVER
//         asserts outside exact 66-bit unsigned [linmem_base, base + limit].
//         [Kills MOSAIC_L8_MUTANT_SKIP_BOUNDS]
//   P3 (Domain Flush & Isolation -- Rule 2):
//       - One cycle after flush_i || sec_domain_chg_i, shadow valid bits and
//         candidate valid are cleared (0), suppressing dtlb_probe_valid_o and
//         prev_req_valid_o.
//   P4 (In-Flight Coherence Poisoning & Wrong-Path Suppression):
//       - inflight_fill_ok_o == 0 whenever flush_i, sec_domain_chg_i,
//         dcache_flush_i, dcache_inv_valid_i, snoop_wr_all_i, matching-line
//         snoop_wr_valid_i, or (br_rec_fire_i && inflight_spec_o).
// ============================================================================

`default_nettype none

module w4_v30_postdec_mpp_sec_harness #(
    parameter int unsigned ALLOC_N   = 4,
    parameter int unsigned PRF_BANKS = 4,
    parameter int unsigned TAG_W     = 7,
    parameter int unsigned IDX_W     = 7
) (
    input  logic                        clk_i,
    input  logic                        rst_i,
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

    input  logic [63:0]                 linmem_base_i,
    input  logic [63:0]                 linmem_limit_i,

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

    input  logic [PRF_BANKS-1:0]        prf_wr_en_i,
    input  logic [PRF_BANKS*TAG_W-1:0]  prf_wr_tag_i,
    input  logic [PRF_BANKS*64-1:0]     prf_wr_data_i,

    input  logic [1:0]                  agu_valid_i,
    input  logic [2*IDX_W-1:0]          agu_rob_idx_i,
    input  logic [2*64-1:0]             agu_base_val_i,

    input  logic                        dtlb_probe_hit_i,
    input  logic [63:0]                 dtlb_probe_pa_i,
    input  logic                        dtlb_probe_perm_ok_i,
    input  logic                        dtlb_probe_a_ok_i,
    input  logic [1:0]                  dtlb_probe_pbmt_i,
    input  logic                        pmp_read_ok_i,
    input  logic                        pma_ok_i,
    input  logic                        is_mmio_i,
    input  logic                        sq_pa_match_i,

    input  logic                        prev_req_ready_i,
    input  logic                        prev_rsp_valid_i,
    input  logic                        prev_rsp_line_valid_i,

    input  logic                        snoop_wr_valid_i,
    input  logic [63:0]                 snoop_wr_pa_i,
    input  logic                        snoop_wr_all_i,
    input  logic                        dem_l0_fill_valid_i,
    input  logic [63:0]                 dem_l0_fill_pa_i,
    input  logic                        l0_hit0_valid_i,
    input  logic [63:0]                 l0_hit0_pa_i,
    input  logic                        l0_hit1_valid_i,
    input  logic [63:0]                 l0_hit1_pa_i
);
    wire        dtlb_probe_valid_w;
    wire [63:0] dtlb_probe_va_w;
    wire [63:0] pmp_probe_pa_w;
    wire        prev_req_valid_w;
    wire [63:0] prev_req_pa_w;
    wire        prev_req_spec_w;
    wire        inflight_busy_w;
    wire        inflight_fill_ok_w;
    wire        inflight_spec_w;
    wire        ptw_trigger_w;
    wire        ad_update_w;
    wire [31:0] issued_ctr_w;
    wire [31:0] fill_ctr_w;
    wire [31:0] useful_hit_ctr_w;
    wire [31:0] drop_ctr_w;
    wire [31:0] throttle_ctr_w;

    mosaic_postdec_mpp #(
        .ALLOC_N   (ALLOC_N),
        .PRF_BANKS (PRF_BANKS),
        .TAG_W     (TAG_W),
        .IDX_W     (IDX_W)
    ) u_dut (
        .clk_i                 (clk_i),
        .rst_i                 (rst_i),
        .en_i                  (en_i),
        .spec_off_i            (spec_off_i),
        .flush_i               (flush_i),
        .br_rec_fire_i         (br_rec_fire_i),
        .br_inflight_i         (br_inflight_i),
        .sec_domain_chg_i      (sec_domain_chg_i),
        .dcache_flush_i        (dcache_flush_i),
        .dcache_inv_valid_i    (dcache_inv_valid_i),
        .xlate_active_i        (xlate_active_i),
        .sv48_mode_i           (sv48_mode_i),
        .virt_mode_i           (virt_mode_i),
        .pg16k_en_i            (pg16k_en_i),
        .linmem_base_i         (linmem_base_i),
        .linmem_limit_i        (linmem_limit_i),
        .alloc_valid_i         (alloc_valid_i),
        .alloc_is_load_i       (alloc_is_load_i),
        .alloc_is_linmem_i     (alloc_is_linmem_i),
        .alloc_is_addi_i       (alloc_is_addi_i),
        .alloc_reg_wr_i        (alloc_reg_wr_i),
        .alloc_reg_wr2_i       (alloc_reg_wr2_i),
        .alloc_no_wb_i         (alloc_no_wb_i),
        .alloc_is_br_i         (alloc_is_br_i),
        .alloc_rs1_i           (alloc_rs1_i),
        .alloc_rd_i            (alloc_rd_i),
        .alloc_rd2_i           (alloc_rd2_i),
        .alloc_imm_i           (alloc_imm_i),
        .alloc_rob_idx_i       (alloc_rob_idx_i),
        .alloc_dst_tag_i       (alloc_dst_tag_i),
        .prf_wr_en_i           (prf_wr_en_i),
        .prf_wr_tag_i          (prf_wr_tag_i),
        .prf_wr_data_i         (prf_wr_data_i),
        .agu_valid_i           (agu_valid_i),
        .agu_rob_idx_i         (agu_rob_idx_i),
        .agu_base_val_i        (agu_base_val_i),
        .dtlb_probe_valid_o    (dtlb_probe_valid_w),
        .dtlb_probe_va_o       (dtlb_probe_va_w),
        .dtlb_probe_hit_i      (dtlb_probe_hit_i),
        .dtlb_probe_pa_i       (dtlb_probe_pa_i),
        .dtlb_probe_perm_ok_i  (dtlb_probe_perm_ok_i),
        .dtlb_probe_a_ok_i     (dtlb_probe_a_ok_i),
        .dtlb_probe_pbmt_i     (dtlb_probe_pbmt_i),
        .pmp_probe_pa_o        (pmp_probe_pa_w),
        .pmp_read_ok_i         (pmp_read_ok_i),
        .pma_ok_i              (pma_ok_i),
        .is_mmio_i             (is_mmio_i),
        .sq_pa_match_i         (sq_pa_match_i),
        .prev_req_valid_o      (prev_req_valid_w),
        .prev_req_ready_i      (prev_req_ready_i),
        .prev_req_pa_o         (prev_req_pa_w),
        .prev_req_spec_o       (prev_req_spec_w),
        .prev_rsp_valid_i      (prev_rsp_valid_i),
        .prev_rsp_line_valid_i (prev_rsp_line_valid_i),
        .snoop_wr_valid_i      (snoop_wr_valid_i),
        .snoop_wr_pa_i         (snoop_wr_pa_i),
        .snoop_wr_all_i        (snoop_wr_all_i),
        .dem_l0_fill_valid_i   (dem_l0_fill_valid_i),
        .dem_l0_fill_pa_i      (dem_l0_fill_pa_i),
        .l0_hit0_valid_i       (l0_hit0_valid_i),
        .l0_hit0_pa_i          (l0_hit0_pa_i),
        .l0_hit1_valid_i       (l0_hit1_valid_i),
        .l0_hit1_pa_i          (l0_hit1_pa_i),
        .inflight_busy_o       (inflight_busy_w),
        .inflight_fill_ok_o    (inflight_fill_ok_w),
        .inflight_spec_o       (inflight_spec_w),
        .ptw_trigger_o         (ptw_trigger_w),
        .ad_update_o           (ad_update_w),
        .issued_ctr_o          (issued_ctr_w),
        .fill_ctr_o            (fill_ctr_w),
        .useful_hit_ctr_o      (useful_hit_ctr_w),
        .drop_ctr_o            (drop_ctr_w),
        .throttle_ctr_o        (throttle_ctr_w)
    );

    reg f_past_valid;
    reg f_prev_dom_flush;
    reg f_prev_rst;
    initial begin
        f_past_valid     = 1'b0;
        f_prev_dom_flush = 1'b0;
        f_prev_rst       = 1'b0;
    end

    always @(posedge clk_i) begin
        f_past_valid     <= 1'b1;
        f_prev_rst       <= rst_i;
        f_prev_dom_flush <= !rst_i && (flush_i || sec_domain_chg_i);
    end

    // Reference 66-bit unsigned linear-memory bounds & canonical VA oracle
    wire [65:0] ref_va_u66   = {2'b00, dtlb_probe_va_w};
    wire [65:0] ref_base_u66 = {2'b00, linmem_base_i};
    wire [65:0] ref_end_u66  = ref_va_u66 + 66'd8;
    wire [65:0] ref_lim_u66  = ref_base_u66 + {2'b00, linmem_limit_i};
    wire        ref_bounds_ok = !u_dut.cand_linmem_q ||
                                ((linmem_limit_i >= 64'd8) &&
                                 (ref_va_u66 >= ref_base_u66) &&
                                 (ref_end_u66 <= ref_lim_u66));
    wire        ref_va_canon  = !xlate_active_i ? 1'b1
                              : (sv48_mode_i ? (dtlb_probe_va_w[63:48] == {16{dtlb_probe_va_w[47]}})
                                             : (dtlb_probe_va_w[63:39] == {25{dtlb_probe_va_w[38]}}));
    wire        ref_xpage     = (dtlb_probe_va_w[11:0] > 12'hFF8);
    wire        ref_snoop_hit = snoop_wr_all_i ||
                                (snoop_wr_valid_i &&
                                 (snoop_wr_pa_i[63:6] == u_dut.inflight_pa_line_q[58:1]));

`ifdef FORMAL
    always @(*) begin
        // P1: Zero PTW / A-D update side effects ALWAYS
        assert (!ptw_trigger_w);
        assert (!ad_update_w);

        // P2: Hard Pre-Issue Admission Gate (Rule 1)
        if (!en_i || spec_off_i || flush_i || sec_domain_chg_i || br_rec_fire_i ||
            dcache_flush_i || dcache_inv_valid_i || virt_mode_i || pg16k_en_i) begin
            assert (!prev_req_valid_w);
            assert (!dtlb_probe_valid_w);
        end

        if (prev_req_valid_w) begin
            // Must be 32B-aligned, non-cross-page, canonical VA
            assert (prev_req_pa_w[4:0] == 5'd0);
            assert (ref_va_canon);
            assert (!ref_xpage);
            // Must pass DTLB (hit + R-perm + A=1 + PBMT==0) under translation
            if (xlate_active_i) begin
                assert (dtlb_probe_valid_w);
                assert (dtlb_probe_hit_i);
                assert (dtlb_probe_perm_ok_i);
                assert (dtlb_probe_a_ok_i);
                assert (dtlb_probe_pbmt_i == 2'b00);
            end
            // Must pass PMP read allow, PMA normal RAM, non-MMIO, and non-matching SQ PA
            assert (pmp_read_ok_i);
            assert (pma_ok_i);
            assert (!is_mmio_i);
            assert (!sq_pa_match_i);
            // Must pass exact 66-bit unsigned linear-memory bounds when linmem-tagged
            assert (ref_bounds_ok);
            // Must not overlap an in-flight probe or fire during throttle cooldown
            assert (!inflight_busy_w);
            assert (u_dut.cooldown_q == 10'd0);
            // If a branch is in flight, preview MUST carry speculative tag
            if (br_inflight_i) begin
                assert (prev_req_spec_w);
            end
        end

        // P4: In-flight coherence poisoning & wrong-path fill suppression
        if (!inflight_busy_w || flush_i || sec_domain_chg_i ||
            dcache_flush_i || dcache_inv_valid_i || ref_snoop_hit ||
            (br_rec_fire_i && inflight_spec_w)) begin
            assert (!inflight_fill_ok_w);
        end
    end

    always @(posedge clk_i) begin
        if (!f_past_valid) begin
            assume (rst_i);
        end else if (!rst_i) begin
            // P3: Domain change or pipeline flush clears candidate & shadow within 1 cycle
            if (f_prev_dom_flush) begin
                assert (u_dut.sh_valid_q == 4'b0000);
                assert (!u_dut.cand_valid_q);
                assert (!dtlb_probe_valid_w);
                assert (!prev_req_valid_w);
            end
        end

`ifdef FORMAL_COVER
        // Witness-search focus (FORMAL_COVER only; never active in bmc/prove/mutant tasks):
        // restricting unrelated auxiliary ports is strictly sound for existential cover traces.
        assume (!l0_hit1_valid_i && !dem_l0_fill_valid_i && !br_rec_fire_i &&
                !dcache_flush_i && !dcache_inv_valid_i && !snoop_wr_all_i &&
                !virt_mode_i && !pg16k_en_i && (agu_valid_i == 2'b00) &&
                (alloc_valid_i[3:2] == 2'b00) && (prf_wr_en_i[3:1] == 3'b000));
        if (f_past_valid && !rst_i) begin
            // C1: Clean bare-metal preview request issue
            cover (prev_req_valid_w && !xlate_active_i);
            // C2: Clean Sv39/Sv48 translated preview request issue
            cover (prev_req_valid_w && xlate_active_i && dtlb_probe_hit_i &&
                   dtlb_probe_perm_ok_i && dtlb_probe_a_ok_i && (dtlb_probe_pbmt_i == 2'b00));
            // C3: Clean linear-memory bounds-checked preview issue
            cover (prev_req_valid_w && u_dut.cand_linmem_q && ref_bounds_ok);
            // C4: Intra-bundle ADDI shadow forwarding -> load peek in same cycle
            cover (alloc_valid_i[0] && alloc_is_addi_i[0] && alloc_valid_i[1] &&
                   alloc_is_load_i[1] && u_dut.pick_valid_c);
            // C5: Complete L8 fill commit followed by useful Tile-L0 demand hit match
            cover (fill_ctr_w >= 32'd1 && u_dut.inst_valid_q[0] &&
                   l0_hit0_valid_i && (l0_hit0_pa_i[63:5] == u_dut.inst_line_q[0]));
            // C6: Domain change cleanly flushes active shadow/candidate
            cover (f_prev_dom_flush && !prev_req_valid_w && (u_dut.sh_valid_q == 4'b0000));
            // C7: Snoop write poisons in-flight fill cleanly
            cover (inflight_busy_w && snoop_wr_valid_i && ref_snoop_hit && !inflight_fill_ok_w);
        end
`endif
    end
`endif

endmodule

`default_nettype wire
