// ============================================================================
// w27_cf_cache_smc_harness -- SymbiYosys formal verification harness for:
//   (A) Wave 27 Phase 1B Fix 1: Exact 16-PPN x 64-CL + 512-bit Folded
//       Physical-Page Bloom Filter (`ppn[8:0] ^ ppn[17:9]`) + 1-cycle
//       `cvm_hi_ppn_pend_q` SMC Coherence Filter (`rtl/core/backend/mosaic_core.sv`).
//       Proves:
//         P1_SMC_INV:   Ghost-witness inductive invariant across ALL fills,
//                       hi-PPN cross-page fills, back-to-back hi-PPN spills,
//                       and >16 page Bloom overflow!
//         P2_SMC_SOUND: ANY store touching ANY cached code cacheline (including
//                       2-CL straddles, CL=63 page-cross, and coh_wr_all) ALWAYS
//                       asserts `cvm_uoc_coh_inv_c` (0 missed SMC invalidations).
//         P3_SMC_PREC:  When <=16 pages are tracked (Bloom empty), unrelated
//                       data stores to non-cached PPNs or non-cached CLs NEVER
//                       false-wipe the UOC!
//         Mutant:       -DMUTANT_SKIP_SMC_BLOOM is KILLED on >16 page overflow.
//
//   (B) Wave 27 Phase 1A/1B: 2-Way Linear-Probe CF-Cache Fail-Closed
//       `FAULT_CF_CACHE_MISS` (`8'd28` -> `scause=22` virtual-instruction trap)
//       matching `archive/rtl_legacy_chimera/mosaic_chimera_v2_fe.sv` + `mosaic_chimera_emitter.sv`
//       + `mosaic_chimera_uop_bridge.sv`.
//       Proves:
//         P4_CF_FAIL_CLOSED: Any lookup missing the 2-way CF-Cache (unmapped key,
//                            out-of-range offset, or post-clear) returns
//                            `cf_kind == 3'd0`, triggering `FAULT_CF_CACHE_MISS`
//                            (`8'd28`) -> `CAUSE_VIRTUAL_INSN` (`5'd22`).
//         P5_CF_HIT_EXACT:   Any valid installed entry is found within <=16 steps
//                            with exact kind & target payload (zero silent drop).
//         P6_CF_BOUNDED:     Lookup probe counter never exceeds 4'd15.
//         Mutant:            -DMUTANT_SKIP_CF_MISS_TRAP is KILLED.
// ============================================================================
`default_nettype none

module w27_cf_cache_smc_harness #(
    parameter int unsigned CF_B_W    = 3,
    localparam int unsigned CF_BUCKETS = (1 << CF_B_W)
) (
    input  wire        clk_i,
    input  wire        rst_i,

    // --- Part A: SMC Filter stimulus ---
    input  wire        tlb_or_all_inv_i,
    input  wire        epoch_change_i,
    input  wire        uoc_fill_fire_i,
    input  wire [43:0] rec_ppn_i,
    input  wire [5:0]  rec_cl_a_i,
    input  wire        rec_has_cl_b_i,
    input  wire        rec_has_hi_i,
    input  wire [43:0] rec_hi_ppn_i,
    input  wire        coh_wr_valid_i,
    input  wire [55:0] coh_wr_addr_i,
    input  wire [3:0]  coh_wr_bytes_i,
    input  wire        coh_wr_all_i,

    // --- Part B: 2-Way CF-Cache stimulus ---
    input  wire        cf_clear_i,
    input  wire        cf_we_i,
    input  wire [14:0] cf_wkey_i,
    input  wire [2:0]  cf_wkind_i,
    input  wire [11:0] cf_waux_i,
    input  wire        cf_start_i,
    input  wire [63:0] cf_pc_off_i,
    input  wire        cf_is_branch_i,
    input  wire        cf_op_flag0_i,
    input  wire [5:0]  cf_native_op_i
);

  reg past_valid_q = 1'b0;
  always @(posedge clk_i) past_valid_q <= 1'b1;

  always @(posedge clk_i) begin
    if (!past_valid_q) assume(rst_i);
    else               assume(!rst_i);
  end

  // ==========================================================================
  // PART A: Exact 16-PPN x 64-CL + 512b Folded Bloom + 1-Cycle Hi-PPN Filter
  // ==========================================================================
  reg [15:0]  ppn_v_q      = 16'd0;
  reg [43:0]  ppn_q        [0:15];
  reg [63:0]  cline_q      [0:15];
  reg [511:0] ppn_bloom_q  = 512'd0;
  reg         hi_pend_q    = 1'b0;
  reg [43:0]  hi_ppn_q     = 44'd0;

  function [8:0] bloom_idx(input [17:0] ppn_lo);
    bloom_idx = ppn_lo[8:0] ^ ppn_lo[17:9];
  endfunction

  wire [63:0] rec_cl_mask_w = (64'd1 << rec_cl_a_i) |
                              (rec_has_cl_b_i ? (64'd1 << (rec_cl_a_i + 6'd1)) : 64'd0);

  // Store cacheline span decode (identical to rtl/core/backend/mosaic_core.sv:34812)
  wire       coh_cl_cross_w   = (({1'b0, coh_wr_addr_i[5:0]} +
                                  {3'd0, (coh_wr_bytes_i != 4'd0) ? (coh_wr_bytes_i - 4'd1) : 4'd7}) >= 7'd64);
  wire [5:0] coh_cl0_w        = coh_wr_addr_i[11:6];
  wire [5:0] coh_cl1_w        = coh_wr_addr_i[11:6] + {5'd0, coh_cl_cross_w};
  wire       coh_page_cross_w = coh_cl_cross_w && (coh_wr_addr_i[11:6] == 6'h3F);

  reg ppn_hit_c;
  integer pi;
  always @* begin
    ppn_hit_c = 1'b0;
    pi = 0;
    if (coh_wr_all_i) begin
      ppn_hit_c = (|ppn_v_q);
    end else begin
      for (pi = 0; pi < 16; pi = pi + 1) begin
        if (ppn_v_q[pi] && (coh_wr_addr_i[55:12] == ppn_q[pi]) &&
            (cline_q[pi][coh_cl0_w] || (!coh_page_cross_w && cline_q[pi][coh_cl1_w]))) begin
          ppn_hit_c = 1'b1;
        end
        if (ppn_v_q[pi] && coh_page_cross_w &&
            ((coh_wr_addr_i[55:12] + 44'd1) == ppn_q[pi]) && cline_q[pi][6'd0]) begin
          ppn_hit_c = 1'b1;
        end
      end
    end
  end

  wire ppn_bloom_hit_w = ppn_bloom_q[bloom_idx(coh_wr_addr_i[29:12])] ||
                         (coh_page_cross_w && ppn_bloom_q[bloom_idx(coh_wr_addr_i[29:12] + 18'd1)]) ||
                         (coh_wr_all_i && (|ppn_bloom_q));
  wire hi_pend_hit_w   = hi_pend_q &&
                         (coh_wr_all_i ||
                          ((coh_wr_addr_i[55:12] == hi_ppn_q) &&
                           ((coh_cl0_w == 6'd0) || (!coh_page_cross_w && (coh_cl1_w == 6'd0)))) ||
                          (coh_page_cross_w && ((coh_wr_addr_i[55:12] + 44'd1) == hi_ppn_q)));
  wire uoc_coh_inv_w   = coh_wr_valid_i && (ppn_bloom_hit_w || ppn_hit_c || hi_pend_hit_w);

  wire smc_clear_w = rst_i || tlb_or_all_inv_i || uoc_coh_inv_w || epoch_change_i;

  integer ui;
  reg seen_v, placed_v;
  always @(posedge clk_i) begin
    if (smc_clear_w) begin
      ppn_v_q     <= 16'd0;
      ppn_bloom_q <= 512'd0;
      hi_pend_q   <= 1'b0;
      hi_ppn_q    <= 44'd0;
    end else if (uoc_fill_fire_i) begin
      seen_v   = 1'b0;
      placed_v = 1'b0;
      for (ui = 0; ui < 16; ui = ui + 1) begin
        if (ppn_v_q[ui] && (ppn_q[ui] == rec_ppn_i)) begin
          seen_v      = 1'b1;
          cline_q[ui] <= cline_q[ui] | rec_cl_mask_w;
        end
      end
      if (!seen_v) begin
        for (ui = 0; ui < 16; ui = ui + 1) begin
          if (!placed_v && !ppn_v_q[ui]) begin
            ppn_v_q[ui] <= 1'b1;
            ppn_q[ui]   <= rec_ppn_i;
            cline_q[ui] <= rec_cl_mask_w;
            placed_v    = 1'b1;
          end
        end
`ifndef MUTANT_SKIP_SMC_BLOOM
        if (!placed_v) begin
          ppn_bloom_q[bloom_idx(rec_ppn_i[17:0])] <= 1'b1;
        end
`endif
      end
      if (rec_has_hi_i) begin
`ifndef MUTANT_SKIP_SMC_BLOOM
        if (hi_pend_q && (hi_ppn_q != rec_hi_ppn_i)) begin
          ppn_bloom_q[bloom_idx(hi_ppn_q[17:0])] <= 1'b1;
        end
`endif
        hi_pend_q <= 1'b1;
        hi_ppn_q  <= rec_hi_ppn_i;
      end
    end else if (hi_pend_q) begin
      seen_v   = 1'b0;
      placed_v = 1'b0;
      for (ui = 0; ui < 16; ui = ui + 1) begin
        if (ppn_v_q[ui] && (ppn_q[ui] == hi_ppn_q)) begin
          seen_v      = 1'b1;
          cline_q[ui] <= cline_q[ui] | 64'd1;
        end
      end
      if (!seen_v) begin
        for (ui = 0; ui < 16; ui = ui + 1) begin
          if (!placed_v && !ppn_v_q[ui]) begin
            ppn_v_q[ui] <= 1'b1;
            ppn_q[ui]   <= hi_ppn_q;
            cline_q[ui] <= 64'd1;
            placed_v    = 1'b1;
          end
        end
`ifndef MUTANT_SKIP_SMC_BLOOM
        if (!placed_v) begin
          ppn_bloom_q[bloom_idx(hi_ppn_q[17:0])] <= 1'b1;
        end
`endif
      end
      hi_pend_q <= 1'b0;
    end
  end

  // Ghost-witness formal specification for ANY arbitrary cached (PPN, CL)
  (* anyconst *) wire [43:0] ghost_ppn_w;
  (* anyconst *) wire [5:0]  ghost_cl_w;
  reg ghost_cached_q = 1'b0;

  wire ghost_filled_lo_w = uoc_fill_fire_i && (rec_ppn_i == ghost_ppn_w) && rec_cl_mask_w[ghost_cl_w];
  wire ghost_filled_hi_w = uoc_fill_fire_i && rec_has_hi_i && (rec_hi_ppn_i == ghost_ppn_w) && (ghost_cl_w == 6'd0);

  always @(posedge clk_i) begin
    if (smc_clear_w) begin
      ghost_cached_q <= 1'b0;
    end else if (ghost_filled_lo_w || ghost_filled_hi_w) begin
      ghost_cached_q <= 1'b1;
    end
  end

  reg ghost_in_exact_c;
  integer gi;
  always @* begin
    ghost_in_exact_c = 1'b0;
    for (gi = 0; gi < 16; gi = gi + 1) begin
      if (ppn_v_q[gi] && (ppn_q[gi] == ghost_ppn_w) && cline_q[gi][ghost_cl_w]) begin
        ghost_in_exact_c = 1'b1;
      end
    end
  end
  wire ghost_in_hi_pend_w = hi_pend_q && (hi_ppn_q == ghost_ppn_w) && (ghost_cl_w == 6'd0);
  wire ghost_in_bloom_w   = ppn_bloom_q[bloom_idx(ghost_ppn_w[17:0])];
  wire ghost_store_hits_w = coh_wr_valid_i &&
                            (coh_wr_all_i ||
                             ((coh_wr_addr_i[55:12] == ghost_ppn_w) &&
                              ((coh_cl0_w == ghost_cl_w) || (!coh_page_cross_w && (coh_cl1_w == ghost_cl_w)))) ||
                             (coh_page_cross_w && ((coh_wr_addr_i[55:12] + 44'd1) == ghost_ppn_w) &&
                              (ghost_cl_w == 6'd0)));

  reg store_touches_any_exact_c;
  integer si;
  always @* begin
    store_touches_any_exact_c = 1'b0;
    for (si = 0; si < 16; si = si + 1) begin
      if (ppn_v_q[si] && (coh_wr_addr_i[55:12] == ppn_q[si]) &&
          (cline_q[si][coh_cl0_w] || (!coh_page_cross_w && cline_q[si][coh_cl1_w]))) begin
        store_touches_any_exact_c = 1'b1;
      end
      if (ppn_v_q[si] && coh_page_cross_w &&
          ((coh_wr_addr_i[55:12] + 44'd1) == ppn_q[si]) && cline_q[si][6'd0]) begin
        store_touches_any_exact_c = 1'b1;
      end
    end
  end

  // ==========================================================================
  // PART B: 2-Way Linear-Probe CF-Cache Fail-Closed (FAULT_CF_CACHE_MISS -> scause=22)
  // ==========================================================================
  localparam [7:0] FAULT_CF_CACHE_MISS = 8'd28;
  localparam [4:0] CAUSE_VIRTUAL_INSN  = 5'd22;

  reg [CF_BUCKETS-1:0] cf_v0_q     = {CF_BUCKETS{1'b0}};
  reg [CF_BUCKETS-1:0] cf_v1_q     = {CF_BUCKETS{1'b0}};
  reg [CF_BUCKETS-1:0] cf_more_q   = {CF_BUCKETS{1'b0}};
  reg [14:0]           cf_k0_q     [0:CF_BUCKETS-1];
  reg [14:0]           cf_k1_q     [0:CF_BUCKETS-1];
  reg [14:0]           cf_d0_q     [0:CF_BUCKETS-1]; // {aux[11:0], kind[2:0]}
  reg [14:0]           cf_d1_q     [0:CF_BUCKETS-1];

  reg                  cf_active_q = 1'b0;
  reg                  cf_in_rng_q = 1'b0;
  reg [14:0]           cf_pkey_q   = 15'd0;
  reg [CF_B_W-1:0]     cf_pb_q     = {CF_B_W{1'b0}};
  reg [3:0]            cf_pstep_q  = 4'd0;
  reg                  cf_pfresh_q = 1'b0;
  reg                  cf_pv0_q    = 1'b0;
  reg                  cf_pv1_q    = 1'b0;
  reg                  cf_pmore_q  = 1'b0;
  reg [14:0]           cf_rk0_q    = 15'd0;
  reg [14:0]           cf_rk1_q    = 15'd0;
  reg [14:0]           cf_rd0_q    = 15'd0;
  reg [14:0]           cf_rd1_q    = 15'd0;

  // Combinational write allocation (exact mirror of comb_cf_write_alloc)
  reg              cf_wfound_c;
  reg [CF_B_W-1:0] cf_wb_sel_c;
  reg              cf_wway_sel_c;
  reg [3:0]        cf_wdist_c;
  integer wd;
  reg [CF_B_W-1:0] wb_v;
  always @* begin
    cf_wfound_c   = 1'b0;
    cf_wb_sel_c   = cf_wkey_i[CF_B_W-1:0];
    cf_wway_sel_c = 1'b0;
    cf_wdist_c    = 4'd0;
    wb_v          = {CF_B_W{1'b0}};
    for (wd = 0; wd < CF_BUCKETS; wd = wd + 1) begin
      wb_v = cf_wkey_i[CF_B_W-1:0] + wd[CF_B_W-1:0];
      if (!cf_wfound_c) begin
        if (!cf_v0_q[wb_v]) begin
          cf_wfound_c   = 1'b1;
          cf_wb_sel_c   = wb_v;
          cf_wway_sel_c = 1'b0;
          cf_wdist_c    = wd[3:0];
        end else if (!cf_v1_q[wb_v]) begin
          cf_wfound_c   = 1'b1;
          cf_wb_sel_c   = wb_v;
          cf_wway_sel_c = 1'b1;
          cf_wdist_c    = wd[3:0];
        end
      end
    end
  end

  wire        cf_hit0_w      = cf_pfresh_q && cf_in_rng_q && cf_pv0_q && (cf_rk0_q == cf_pkey_q);
  wire        cf_hit1_w      = cf_pfresh_q && cf_in_rng_q && cf_pv1_q && (cf_rk1_q == cf_pkey_q);
  wire        cf_hit_any_w   = cf_hit0_w || cf_hit1_w;
  wire [14:0] cf_live_desc_w = cf_hit0_w ? cf_rd0_q : (cf_hit1_w ? cf_rd1_q : 15'd0);
  wire [2:0]  cf_live_kind_w = cf_live_desc_w[2:0];

  wire cf_need_more_w = cf_active_q && cf_in_rng_q && cf_pfresh_q && !cf_hit_any_w &&
                        cf_pmore_q && (cf_pstep_q < (CF_BUCKETS - 1));
  wire cf_probe_done_w = cf_active_q && !cf_need_more_w;

  // Emitter + uop_bridge fail-closed mapping (mosaic_chimera_emitter.sv:1576 + mosaic_core.sv:36564)
`ifdef MUTANT_SKIP_CF_MISS_TRAP
  wire cf_miss_trap_w = 1'b0;
`else
  wire cf_miss_trap_w = cf_probe_done_w && cf_is_branch_i && !cf_op_flag0_i &&
                        (cf_native_op_i != 6'd0) && (cf_live_kind_w == 3'd0);
`endif
  wire [7:0] cf_trap_code_w   = cf_miss_trap_w ? FAULT_CF_CACHE_MISS : 8'd0;
  wire       cf_virt_trap_w   = (cf_trap_code_w == 8'd28) || (cf_trap_code_w == 8'd29);
  wire [4:0] cf_scause_w      = cf_virt_trap_w ? CAUSE_VIRTUAL_INSN : 5'd2;

  wire [CF_B_W-1:0] cf_next_b_w  = cf_pb_q + {{(CF_B_W-1){1'b0}}, 1'b1};
  wire [CF_B_W-1:0] cf_init_b0_w = cf_pc_off_i[CF_B_W-1:0];
  wire              cf_init_ir_w = (cf_pc_off_i[63:15] == 49'd0);

  // Track one symbolic never-inserted key AND one symbolic inserted key
  (* anyconst *) wire [14:0] ghost_miss_key_w;
  (* anyconst *) wire [14:0] ghost_hit_key_w;
  (* anyconst *) wire [14:0] ghost_hit_desc_w;
  reg ghost_hit_present_q = 1'b0;
  reg [CF_B_W-1:0] ghost_hit_b_q = {CF_B_W{1'b0}};
  reg ghost_hit_way_q = 1'b0;

  integer ci;
  always @(posedge clk_i) begin
    // Keep never-inserted key disjoint from writes; keep inserted key kind!=0 and written uniquely
    assume(!(cf_we_i && (cf_wkey_i == ghost_miss_key_w)));
    assume(ghost_hit_desc_w[2:0] != 3'd0);
    assume(!(cf_we_i && (cf_wkey_i == ghost_hit_key_w) && ghost_hit_present_q));
    assume(!(cf_we_i && (cf_wkey_i == ghost_hit_key_w) &&
             ({cf_waux_i, cf_wkind_i} != ghost_hit_desc_w)));
    // Protocol: no simultaneous write during active probe (matches cold_en CF load vs run)
    assume(!(cf_we_i && (cf_active_q || cf_start_i)));

    if (rst_i || cf_clear_i) begin
      cf_v0_q             <= {CF_BUCKETS{1'b0}};
      cf_v1_q             <= {CF_BUCKETS{1'b0}};
      cf_more_q           <= {CF_BUCKETS{1'b0}};
      cf_active_q         <= 1'b0;
      cf_in_rng_q         <= 1'b0;
      cf_pfresh_q         <= 1'b0;
      cf_pstep_q          <= 4'd0;
      ghost_hit_present_q <= 1'b0;
    end else begin
      if (cf_we_i && cf_wfound_c) begin
        if (!cf_wway_sel_c) begin
          cf_v0_q[cf_wb_sel_c] <= 1'b1;
          cf_k0_q[cf_wb_sel_c] <= cf_wkey_i;
          cf_d0_q[cf_wb_sel_c] <= {cf_waux_i, cf_wkind_i};
        end else begin
          cf_v1_q[cf_wb_sel_c] <= 1'b1;
          cf_k1_q[cf_wb_sel_c] <= cf_wkey_i;
          cf_d1_q[cf_wb_sel_c] <= {cf_waux_i, cf_wkind_i};
        end
        for (ci = 0; ci < CF_BUCKETS; ci = ci + 1) begin
          if (ci[3:0] < cf_wdist_c) begin
            cf_more_q[cf_wkey_i[CF_B_W-1:0] + ci[CF_B_W-1:0]] <= 1'b1;
          end
        end
        if (cf_wkey_i == ghost_hit_key_w) begin
          ghost_hit_present_q <= 1'b1;
          ghost_hit_b_q       <= cf_wb_sel_c;
          ghost_hit_way_q     <= cf_wway_sel_c;
        end
      end

      if (cf_need_more_w) begin
        cf_pb_q     <= cf_next_b_w;
        cf_pstep_q  <= cf_pstep_q + 4'd1;
        cf_pv0_q    <= cf_v0_q[cf_next_b_w];
        cf_pv1_q    <= cf_v1_q[cf_next_b_w];
        cf_pmore_q  <= cf_more_q[cf_next_b_w];
        cf_rk0_q    <= cf_k0_q[cf_next_b_w];
        cf_rk1_q    <= cf_k1_q[cf_next_b_w];
        cf_rd0_q    <= cf_d0_q[cf_next_b_w];
        cf_rd1_q    <= cf_d1_q[cf_next_b_w];
        cf_pfresh_q <= 1'b1;
      end else if (cf_start_i) begin
        cf_active_q <= 1'b1;
        cf_in_rng_q <= cf_init_ir_w;
        cf_pkey_q   <= cf_pc_off_i[14:0];
        cf_pb_q     <= cf_init_b0_w;
        cf_pstep_q  <= 4'd0;
        cf_pv0_q    <= cf_v0_q[cf_init_b0_w];
        cf_pv1_q    <= cf_v1_q[cf_init_b0_w];
        cf_pmore_q  <= cf_more_q[cf_init_b0_w];
        cf_rk0_q    <= cf_k0_q[cf_init_b0_w];
        cf_rk1_q    <= cf_k1_q[cf_init_b0_w];
        cf_rd0_q    <= cf_d0_q[cf_init_b0_w];
        cf_rd1_q    <= cf_d1_q[cf_init_b0_w];
        cf_pfresh_q <= cf_init_ir_w;
      end else begin
        cf_active_q <= 1'b0;
        cf_pfresh_q <= 1'b0;
      end
    end
  end

  // ==========================================================================
  // FORMAL ASSERTIONS & INDUCTIVE INVARIANTS
  // ==========================================================================
  integer ai;
  always @(posedge clk_i) begin
    if (past_valid_q) begin
      // --- Part A: SMC Soundness & Precision ---
      // P1_SMC_INV: Every cached ghost line is ALWAYS covered by exact table, hi_pend, or Bloom!
      if (ghost_cached_q) begin
        assert(ghost_in_exact_c || ghost_in_hi_pend_w || ghost_in_bloom_w);
      end

      // P2_SMC_SOUND: ANY store touching ANY cached ghost line MUST trigger UOC coherence invalidation!
      if (ghost_cached_q && ghost_store_hits_w) begin
        assert(uoc_coh_inv_w);
      end

      // P3_SMC_PREC: While <=16 pages tracked (Bloom==0), unrelated non-broadcast data store NEVER false-wipes UOC!
      if ((ppn_bloom_q == 512'd0) && !coh_wr_all_i && !hi_pend_hit_w && !store_touches_any_exact_c) begin
        assert(!uoc_coh_inv_w);
      end

      // --- Part B: CF-Cache Fail-Closed & Exactness ---
      // Inductive invariants on ghost_miss_key_w and ghost_hit_key_w
      for (ai = 0; ai < CF_BUCKETS; ai = ai + 1) begin
        if (cf_v0_q[ai]) assert(cf_k0_q[ai] != ghost_miss_key_w);
        if (cf_v1_q[ai]) assert(cf_k1_q[ai] != ghost_miss_key_w);
      end
      if (cf_active_q && cf_pfresh_q) begin
        if (cf_pv0_q) assert(cf_rk0_q != ghost_miss_key_w);
        if (cf_pv1_q) assert(cf_rk1_q != ghost_miss_key_w);
        if (cf_in_rng_q) begin
          assert(cf_pv0_q == cf_v0_q[cf_pb_q]);
          assert(cf_pv1_q == cf_v1_q[cf_pb_q]);
          assert(cf_pmore_q == cf_more_q[cf_pb_q]);
          if (cf_pv0_q) begin
            assert(cf_rk0_q == cf_k0_q[cf_pb_q]);
            assert(cf_rd0_q == cf_d0_q[cf_pb_q]);
          end
          if (cf_pv1_q) begin
            assert(cf_rk1_q == cf_k1_q[cf_pb_q]);
            assert(cf_rd1_q == cf_d1_q[cf_pb_q]);
          end
        end
      end
      if (ghost_hit_present_q) begin
        if (!ghost_hit_way_q) begin
          assert(cf_v0_q[ghost_hit_b_q]);
          assert(cf_k0_q[ghost_hit_b_q] == ghost_hit_key_w);
          assert(cf_d0_q[ghost_hit_b_q] == ghost_hit_desc_w);
        end else begin
          assert(cf_v1_q[ghost_hit_b_q]);
          assert(cf_k1_q[ghost_hit_b_q] == ghost_hit_key_w);
          assert(cf_d1_q[ghost_hit_b_q] == ghost_hit_desc_w);
        end
        for (ai = 0; ai < CF_BUCKETS; ai = ai + 1) begin
          if (cf_v0_q[ai] && (cf_k0_q[ai] == ghost_hit_key_w)) begin
            assert(!ghost_hit_way_q && (ai[CF_B_W-1:0] == ghost_hit_b_q));
          end
          if (cf_v1_q[ai] && (cf_k1_q[ai] == ghost_hit_key_w)) begin
            assert(ghost_hit_way_q && (ai[CF_B_W-1:0] == ghost_hit_b_q));
          end
          if (ai[CF_B_W-1:0] < (ghost_hit_b_q - ghost_hit_key_w[CF_B_W-1:0])) begin
            assert(cf_more_q[ghost_hit_key_w[CF_B_W-1:0] + ai[CF_B_W-1:0]]);
          end
        end
      end else begin
        for (ai = 0; ai < CF_BUCKETS; ai = ai + 1) begin
          if (cf_v0_q[ai]) assert(cf_k0_q[ai] != ghost_hit_key_w);
          if (cf_v1_q[ai]) assert(cf_k1_q[ai] != ghost_hit_key_w);
        end
      end

      // P4_CF_FAIL_CLOSED: Unmapped key or out-of-range offset MUST fail closed with FAULT_CF_CACHE_MISS -> scause=22!
      if (cf_probe_done_w && (!cf_in_rng_q || (cf_pkey_q == ghost_miss_key_w))) begin
        assert(!cf_hit_any_w);
        assert(cf_live_kind_w == 3'd0);
        if (cf_is_branch_i && !cf_op_flag0_i && (cf_native_op_i != 6'd0)) begin
          assert(cf_miss_trap_w);
          assert(cf_trap_code_w == FAULT_CF_CACHE_MISS);
          assert(cf_virt_trap_w);
          assert(cf_scause_w == CAUSE_VIRTUAL_INSN);
        end
      end

      // P5_CF_HIT_EXACT: When probing an installed entry at its stored bucket, returns exact descriptor!
      if (cf_active_q && cf_in_rng_q && cf_pfresh_q && ghost_hit_present_q &&
          (cf_pkey_q == ghost_hit_key_w) && (cf_pb_q == ghost_hit_b_q)) begin
        assert(cf_hit_any_w);
        assert(cf_live_desc_w == ghost_hit_desc_w);
        assert(!cf_miss_trap_w);
      end

      // P6_CF_BOUNDED: Probe step strictly bounded
      assert(cf_pstep_q < CF_BUCKETS);
    end

`ifdef FORMAL_COVER
    if (past_valid_q) begin
      // C1: SMC exact hit & invalidation
      cover(ghost_cached_q && ghost_in_exact_c && ghost_store_hits_w && uoc_coh_inv_w);
      // C2: SMC hi-PPN cross-page fill + pending hit
      cover(ghost_cached_q && ghost_in_hi_pend_w && ghost_store_hits_w && uoc_coh_inv_w);
      // C3: SMC >16 page Bloom overflow invalidation
      cover(ghost_cached_q && !ghost_in_exact_c && !ghost_in_hi_pend_w && ghost_in_bloom_w && ghost_store_hits_w && uoc_coh_inv_w);
      // C4: SMC precision: data store while 16 pages tracked does NOT false-wipe UOC
      cover((&ppn_v_q) && (ppn_bloom_q == 512'd0) && coh_wr_valid_i && !uoc_coh_inv_w);
      // C5: CF-Cache miss fails closed to FAULT_CF_CACHE_MISS (8'd28 -> scause=22)
      cover(cf_miss_trap_w && (cf_trap_code_w == 8'd28) && (cf_scause_w == 5'd22));
      // C6: CF-Cache multi-step probe hit after bucket collision
      cover(cf_probe_done_w && cf_hit_any_w && (cf_pstep_q >= 4'd1));
    end
`endif
  end

endmodule : w27_cf_cache_smc_harness

`default_nettype wire
