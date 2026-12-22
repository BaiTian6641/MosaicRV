// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_tile_l0_pod_coh -- Split/Merge Tile-L0 Coherency Controller for
// Power-of-2 Pairwise Pods (`W2 Pod`: 2xW1 <-> W2, `W4 Pod`: 2xW2 <-> W4,
// `W8 Pod`: 2xW4 <-> W8).
//
// Operating Modes (synchronized with `mosaic_core_fusion` FSM):
//   1. Split Mode (`FS_INDEPENDENT = 3'd0`):
//        * Slice 0 owns Bank 0 (`4 KiB` default = 64 x 64B lines, idx = pa[11:6]).
//        * Slice 1 owns Bank 1 (`4 KiB` default = 64 x 64B lines, idx = pa[11:6]).
//        * Cross-slice SWMR snoop invalidations: a write from Slice 0
//          immediately invalidates any matching set in Bank 1 AND emits a
//          snoop pulse for `mosaic_dualcore_coh_xbar` (and symmetrically for
//          Slice 1 -> Bank 0). External crossbar/DMA snoops invalidate the
//          targeted bank (or all entries when `*_all_i == 1`).
//   2. Transition Barrier (`FS_STOP_ADMIT=1`, `FS_DRAIN_EXPORT=2`,
//                          `FS_SPLIT_DRAIN=4`, `FS_RESTORE=5`, or `flash_inv_i`):
//        * 1-cycle clean Flash-Invalidate clears ALL valid bits in both banks
//          (`b0_valid_q <= '0`, `b1_valid_q <= '0`) while blocking lookups and
//          fills, preventing any cross-mode stale aliasing (`barrier_clean_o`).
//   3. Fused Mode (`FS_FUSED_RUN = 3'd3`):
//        * Automatically bank-interleaves Bank 0 and Bank 1 by cache-line
//          address bit `pa[6]`:
//            - Even cache lines (`pa[6] == 1'b0`) -> Bank 0 (`idx = pa[12:7]`)
//            - Odd  cache lines (`pa[6] == 1'b1`) -> Bank 1 (`idx = pa[12:7]`)
//        * Forms a unified 2-bank `8 KiB` Tile-L0 feeding BOTH slices' LSUs
//          in parallel (zero duplicate tags across banks; zero 3-port SRAM!).
//        * Supports same-cycle dual-bank parallel hits (`dual_bank_hit_o`),
//          same-line broadcast dual hits when both LSUs read the same 64B line,
//          and clean round-robin bank-conflict arbitration on distinct lines
//          mapping to the same bank.
//
// Pedagogical Design Notes (UW-Madison ECE 551 + ECE 552):
//   1. Why Bank-Interleaving by `pa[6]` Beats Multi-Port SRAM (ECE 551/552):
//        Feeding two LSUs in fused mode by adding a second read port to one
//        monolithic `8 KiB` SRAM (2R1W/3-port SRAM) nearly doubles bitcell
//        area and wordline capacitance while hurting Fmax. Synthesis/P&R
//        cannot invent cache bank interleaving automatically: explicitly
//        partitioning two `1R1W` `4 KiB` banks by `pa[6]` delivers 2-load/cyc
//        peak bandwidth on strided/adjacent cache lines with strictly `1R1W`
//        SRAM macros and zero tag duplication.
//   2. Reset-Free `$mem_v2` Arrays + 1-Cycle Flash-Invalidate (ECE 551):
//        Bulk tag and 512-bit line arrays (`b{0,1}_tag_mem_q`, `b{0,1}_data_mem_q`)
//        plus their synchronous read output registers (`b{0,1}_rline_q`) live
//        in a dedicated clock-only `always_ff @(posedge clk_i)` block with NO
//        reset branch. Only the compact `BANK_LINES`-bit `valid_q` vectors are
//        reset/flash-invalidated, allowing Yosys to infer dense `1R1W` SRAM
//        macros (`0` CAMs, `0` `$mod`/`$div`/`$dlatch`) while achieving 1-cycle
//        mode-switch invalidation and passing `slang-tidy` `[RegisterHasNoReset]`.
//   3. Why Synthesis Cannot Invent Cross-Slice SWMR Coherence (ECE 552):
//        In Split mode the two banks hold private views of shared memory; a
//        store on Slice 0 must invalidate Slice 1's bank (and mask same-cycle
//        hits/fills) before Slice 1 reads that line. Disabling this path under
//        `MOSAIC_POD_L0_MUTANT_NO_SNOOP` causes an immediate stale-read safety
//        violation caught by `formal/pod_tile_l0_coherency.sby`.
//
// Active negative-control mutants (never defined in normal builds):
//   - MOSAIC_POD_L0_MUTANT_NO_SNOOP : omits Split-mode cross-slice SWMR snoop
//     invalidation (killed by `formal/pod_tile_l0_coherency.sby`).
//   - MOSAIC_POD_L0_MUTANT_SUPPRESS_FUSED_SNOOP : silently suppresses external
//     cross-pod snoops in Fused mode (killed by `formal/pod_true_fusion_safety.sby`).
// ============================================================================

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*o_b0_hit_cnt_o*"
lint_off -rule PINMISSING -file "*" -match "*o_b1_hit_cnt_o*"
`verilog
`endif

`default_nettype none

module mosaic_tile_l0_pod_coh #(
    parameter int unsigned BANK_LINES    = 64,   // 64 x 64B = 4 KiB/bank (8 KiB fused)
    parameter int unsigned LINE_WORDS    = 8,    // 8 x 64b = 512b (64B line)
    parameter int unsigned PA_W          = 64,   // Physical address width (>= 8 + $clog2(BANK_LINES))
    parameter bit          SYNC_DATA_RD  = 1'b1, // 1 = 1-cycle sync 1RW SRAM read; 0 = comb read
    parameter bit          XOR_BANK_HASH = 1'b0, // Wave 18B XOR-3: 1 = pa[6]^pa[12] Fused bank hash
    parameter bit          SYNC_TAG_RD   = 1'b0  // Wave 21 P0-POD-0: 1 = true sync 1RW $mem_v2 tag+data SRAMs
) (
    input  logic                        clk_i,
    input  logic                        rst_i,

    // Fusion FSM mode & transition barrier control (from mosaic_core_fusion)
    input  logic [2:0]                  fusion_state_i,
    input  logic                        flash_inv_i,
    input  logic                        lockstep_mode_i = 1'b0,
    output logic                        mode_fused_o,
    output logic                        barrier_clean_o,

    // Slice 0 LSU lookup port
    input  logic                        s0_req_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]             s0_req_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                        s0_req_ready_o,
    output logic                        s0_req_hit_o,
    output logic                        s0_rsp_valid_o,
    output logic [63:0]                 s0_rsp_rdata_o,
    output logic                        s0_bank_conflict_o,

    // Slice 1 LSU lookup port
    input  logic                        s1_req_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]             s1_req_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                        s1_req_ready_o,
    output logic                        s1_req_hit_o,
    output logic                        s1_rsp_valid_o,
    output logic [63:0]                 s1_rsp_rdata_o,
    output logic                        s1_bank_conflict_o,

    // Clean cache-line fill ports (Slice 0 & Slice 1)
    input  logic                        s0_fill_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]             s0_fill_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [LINE_WORDS*64-1:0]    s0_fill_data_i,
    output logic                        s0_fill_accepted_o,

    input  logic                        s1_fill_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]             s1_fill_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [LINE_WORDS*64-1:0]    s1_fill_data_i,
    output logic                        s1_fill_accepted_o,

    // Local slice committed store coherence notifications (SWMR invalidation)
    input  logic                        s0_wr_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]             s0_wr_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                        s1_wr_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]             s1_wr_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // External SWMR crossbar / DMA snoop invalidations
    input  logic                        xbar_s0_snoop_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]             xbar_s0_snoop_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                        xbar_s0_snoop_all_i,

    input  logic                        xbar_s1_snoop_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [PA_W-1:0]             xbar_s1_snoop_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                        xbar_s1_snoop_all_i,

    // Outgoing cross-slice SWMR snoop notifications to mosaic_dualcore_coh_xbar
    output logic                        s0_to_xbar_snoop_valid_o,
    output logic [PA_W-1:0]             s0_to_xbar_snoop_pa_o,
    output logic                        s1_to_xbar_snoop_valid_o,
    output logic [PA_W-1:0]             s1_to_xbar_snoop_pa_o,

    // Telemetry & dual-bank parallel hit observability
    output logic                        dual_bank_hit_o,
    output logic [31:0]                 o_s0_hit_cnt_o,
    output logic [31:0]                 o_s1_hit_cnt_o,
    output logic [31:0]                 o_dual_bank_hit_cnt_o,
    output logic [31:0]                 o_snoop_inv_cnt_o,
    output logic [31:0]                 o_flash_inv_cnt_o,
    output logic [31:0]                 o_bank_conflict_cnt_o,
    output logic [31:0]                 o_b0_hit_cnt_o,
    output logic [31:0]                 o_b1_hit_cnt_o
`ifdef FORMAL
    ,
    // Formal-only zero-overhead state observability (absent in synthesis/STA!)
    output logic                        f_do_flash_inv_o,
    output logic [BANK_LINES-1:0]       f_b0_valid_o,
    output logic [BANK_LINES-1:0]       f_b1_valid_o,
    output logic [BANK_LINES*(PA_W-6-((BANK_LINES<=1)?1:$clog2(BANK_LINES)))-1:0] f_b0_tag_flat_o,
    output logic [BANK_LINES*(PA_W-6-((BANK_LINES<=1)?1:$clog2(BANK_LINES)))-1:0] f_b1_tag_flat_o,
    output logic [BANK_LINES*LINE_WORDS*64-1:0] f_b0_data_flat_o,
    output logic [BANK_LINES*LINE_WORDS*64-1:0] f_b1_data_flat_o
`endif
);

    localparam logic [2:0] FS_INDEPENDENT  = 3'd0;
    localparam logic [2:0] FS_STOP_ADMIT   = 3'd1;
    localparam logic [2:0] FS_DRAIN_EXPORT = 3'd2;
    localparam logic [2:0] FS_FUSED_RUN    = 3'd3;
    localparam logic [2:0] FS_SPLIT_DRAIN  = 3'd4;
    localparam logic [2:0] FS_RESTORE      = 3'd5;

    localparam int unsigned IDX_W   = (BANK_LINES <= 1) ? 1 : $clog2(BANK_LINES);
    localparam int unsigned LINE_W  = LINE_WORDS * 64;
    localparam int unsigned WORD_W  = (LINE_WORDS <= 1) ? 1 : $clog2(LINE_WORDS);
    // Tag covers PA[PA_W-1 : 6+IDX_W]. In Split mode index is PA[6 +: IDX_W];
    // in Fused mode bank is PA[6] and index is PA[7 +: IDX_W], so PA[6+IDX_W]
    // appears in both fused index MSB and tag[0], guaranteeing an exact 1-to-1
    // line match in both modes without shifting tag bits.
    localparam int unsigned TAG_LO  = 6 + IDX_W;
    localparam int unsigned TAG_W   = PA_W - TAG_LO;

    // -------------------------------------------------------------------------
    // Reset-free 1D `$mem_v2` SRAM storage (strictly single-port 1RW per bank)
    // -------------------------------------------------------------------------
    (* ram_style = "distributed" *) logic [TAG_W-1:0]  b0_tag_mem_q  [0:BANK_LINES-1];
    (* ram_style = "distributed" *) logic [TAG_W-1:0]  b1_tag_mem_q  [0:BANK_LINES-1];
    (* ram_style = "block" *)       logic [LINE_W-1:0] b0_data_mem_q [0:BANK_LINES-1];
    (* ram_style = "block" *)       logic [LINE_W-1:0] b1_data_mem_q [0:BANK_LINES-1];
    logic [TAG_W-1:0]  b0_rtag_q;
    logic [TAG_W-1:0]  b1_rtag_q;
    logic [LINE_W-1:0] b0_rline_q;
    logic [LINE_W-1:0] b1_rline_q;

    // -------------------------------------------------------------------------
    // Compact resettable control state & telemetry
    // -------------------------------------------------------------------------
    logic [BANK_LINES-1:0] b0_valid_q;
    logic [BANK_LINES-1:0] b1_valid_q;
    logic                  mode_fused_q;
    logic                  fused_rr_q;

    // 1-cycle synchronous read pipeline metadata (used when SYNC_DATA_RD=1 or SYNC_TAG_RD=1)
    logic                  s0_rsp_valid_q;
    logic                  s0_rsp_bank_q;
    logic [IDX_W-1:0]      s0_rsp_idx_q;
    logic [TAG_W-1:0]      s0_rsp_tag_q;
    logic                  s0_rsp_fused_q;
    logic [WORD_W-1:0]     s0_rsp_word_q;
    logic                  s1_rsp_valid_q;
    logic                  s1_rsp_bank_q;
    logic [IDX_W-1:0]      s1_rsp_idx_q;
    logic [TAG_W-1:0]      s1_rsp_tag_q;
    logic                  s1_rsp_fused_q;
    logic [WORD_W-1:0]     s1_rsp_word_q;

    // Telemetry counters
    logic [31:0]           s0_hit_cnt_q;
    logic [31:0]           s1_hit_cnt_q;
    logic [31:0]           b0_hit_cnt_q;
    logic [31:0]           b1_hit_cnt_q;
    logic [31:0]           dual_bank_hit_cnt_q;
    logic [31:0]           snoop_inv_cnt_q;
    logic [31:0]           flash_inv_cnt_q;
    logic [31:0]           bank_conflict_cnt_q;

    // -------------------------------------------------------------------------
    // Mode & Transition Barrier Decoding
    // -------------------------------------------------------------------------
    wire in_transition_c = (fusion_state_i == FS_STOP_ADMIT)   ||
                           (fusion_state_i == FS_DRAIN_EXPORT) ||
                           (fusion_state_i == FS_SPLIT_DRAIN)  ||
                           (fusion_state_i == FS_RESTORE);
    wire target_fused_c  = (fusion_state_i == FS_FUSED_RUN);
    wire mode_mismatch_c = (fusion_state_i == FS_FUSED_RUN   && !mode_fused_q) ||
                           (fusion_state_i == FS_INDEPENDENT &&  mode_fused_q);
    wire do_flash_inv_c  = flash_inv_i || in_transition_c || mode_mismatch_c;
    wire service_en_c    = !do_flash_inv_c &&
                           ((fusion_state_i == FS_INDEPENDENT) ||
                            (fusion_state_i == FS_FUSED_RUN));
    // P0-POD-1: Keep Split-mode snoop visibility active throughout FS_STOP_ADMIT
    // and FS_DRAIN_EXPORT until drain/export completes and FS_FUSED_RUN begins.
    wire drain_split_active_c = (fusion_state_i == FS_STOP_ADMIT) ||
                                (fusion_state_i == FS_DRAIN_EXPORT);
    wire eff_mode_fused_c     = mode_fused_q && !drain_split_active_c;

    assign mode_fused_o    = eff_mode_fused_c;
    assign barrier_clean_o = (b0_valid_q == {BANK_LINES{1'b0}}) &&
                             (b1_valid_q == {BANK_LINES{1'b0}});

    localparam int unsigned XOR_HASH_BIT = (PA_W > 12) ? 12 : 6;
    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic fused_bank_bit(input logic [PA_W-1:0] pa_i);
        fused_bank_bit = (XOR_BANK_HASH && (PA_W > 12)) ? (pa_i[6] ^ pa_i[XOR_HASH_BIT]) : pa_i[6];
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */

    // Helper address index & tag extraction (Split: pa[6+:IDX_W], Fused: pa[7+:IDX_W])
    wire [IDX_W-1:0] s0_req_idx_c  = eff_mode_fused_c ? s0_req_pa_i[7 +: IDX_W]  : s0_req_pa_i[6 +: IDX_W];
    wire [IDX_W-1:0] s1_req_idx_c  = eff_mode_fused_c ? s1_req_pa_i[7 +: IDX_W]  : s1_req_pa_i[6 +: IDX_W];
    wire [TAG_W-1:0] s0_req_tag_c  = s0_req_pa_i[PA_W-1:TAG_LO];
    wire [TAG_W-1:0] s1_req_tag_c  = s1_req_pa_i[PA_W-1:TAG_LO];

    wire [IDX_W-1:0] s0_fill_idx_c = eff_mode_fused_c ? s0_fill_pa_i[7 +: IDX_W] : s0_fill_pa_i[6 +: IDX_W];
    wire [IDX_W-1:0] s1_fill_idx_c = eff_mode_fused_c ? s1_fill_pa_i[7 +: IDX_W] : s1_fill_pa_i[6 +: IDX_W];
    wire [TAG_W-1:0] s0_fill_tag_c = s0_fill_pa_i[PA_W-1:TAG_LO];
    wire [TAG_W-1:0] s1_fill_tag_c = s1_fill_pa_i[PA_W-1:TAG_LO];

    wire [IDX_W-1:0] s0_wr_idx_c   = eff_mode_fused_c ? s0_wr_pa_i[7 +: IDX_W]   : s0_wr_pa_i[6 +: IDX_W];
    wire [IDX_W-1:0] s1_wr_idx_c   = eff_mode_fused_c ? s1_wr_pa_i[7 +: IDX_W]   : s1_wr_pa_i[6 +: IDX_W];
    wire [IDX_W-1:0] xs0_idx_c     = eff_mode_fused_c ? xbar_s0_snoop_pa_i[7 +: IDX_W]
                                                      : xbar_s0_snoop_pa_i[6 +: IDX_W];
    wire [IDX_W-1:0] xs1_idx_c     = eff_mode_fused_c ? xbar_s1_snoop_pa_i[7 +: IDX_W]
                                                      : xbar_s1_snoop_pa_i[6 +: IDX_W];

    // Word index inside 64B line (balanced O(log N) 8:1 mux select)
    logic [WORD_W-1:0] s0_req_word_c, s1_req_word_c;
    if (LINE_WORDS > 1) begin : g_word_sel
        assign s0_req_word_c = s0_req_pa_i[3 +: WORD_W];
        assign s1_req_word_c = s1_req_pa_i[3 +: WORD_W];
    end else begin : g_word_single
        assign s0_req_word_c = 1'b0;
        assign s1_req_word_c = 1'b0;
    end

    // -------------------------------------------------------------------------
    // Per-Bank SWMR Invalidation Vector Construction (Same-Cycle Precedence)
    // -------------------------------------------------------------------------
    logic [BANK_LINES-1:0] b0_inv_mask_c;
    logic [BANK_LINES-1:0] b1_inv_mask_c;
    logic                  any_snoop_inv_c;

`ifdef MOSAIC_POD_L0_MUTANT_NO_SNOOP
    // NEGATIVE CONTROL: drop cross-slice SWMR snoop broadcasts in Split Mode
    assign s0_to_xbar_snoop_valid_o = 1'b0;
    assign s0_to_xbar_snoop_pa_o    = {PA_W{1'b0}};
    assign s1_to_xbar_snoop_valid_o = 1'b0;
    assign s1_to_xbar_snoop_pa_o    = {PA_W{1'b0}};
`elsif MOSAIC_POD_L0_MUTANT_SUPPRESS_FUSED_SNOOP
    // NEGATIVE CONTROL: silently suppress cross-pod snoop broadcasts in Fused Mode
    assign s0_to_xbar_snoop_valid_o = !lockstep_mode_i && !eff_mode_fused_c && s0_wr_valid_i;
    assign s0_to_xbar_snoop_pa_o    = s0_wr_pa_i;
    assign s1_to_xbar_snoop_valid_o = !lockstep_mode_i && !eff_mode_fused_c && s1_wr_valid_i;
    assign s1_to_xbar_snoop_pa_o    = s1_wr_pa_i;
`else
    // Wave 20B.2 Multi-Pod Coherence + P0-POD-1 + Lockstep:
    // Emit outgoing xbar snoop notifications in BOTH Split and Fused modes so
    // a Fused pod continues broadcasting committed writes to peer pods across
    // multi-pod clusters (2/4/6/8 cores); only redundant lockstep writes are
    // suppressed when both slices execute identically (`lockstep_mode_i`).
    assign s0_to_xbar_snoop_valid_o = !lockstep_mode_i && s0_wr_valid_i;
    assign s0_to_xbar_snoop_pa_o    = s0_wr_pa_i;
    assign s1_to_xbar_snoop_valid_o = !lockstep_mode_i && s1_wr_valid_i;
    assign s1_to_xbar_snoop_pa_o    = s1_wr_pa_i;
`endif

    always_comb begin : pod_l0_inv_comb
        b0_inv_mask_c   = {BANK_LINES{1'b0}};
        b1_inv_mask_c   = {BANK_LINES{1'b0}};
        any_snoop_inv_c = 1'b0;

        if (!eff_mode_fused_c) begin
            // Split Mode: private Bank 0 (Slice 0) & private Bank 1 (Slice 1)
            if (s0_wr_valid_i) begin
                b0_inv_mask_c[s0_wr_idx_c] = 1'b1;
`ifndef MOSAIC_POD_L0_MUTANT_NO_SNOOP
                if (!lockstep_mode_i) begin
                    b1_inv_mask_c[s0_wr_idx_c] = 1'b1;
                    any_snoop_inv_c            = 1'b1;
                end
`endif
            end
            if (s1_wr_valid_i) begin
                b1_inv_mask_c[s1_wr_idx_c] = 1'b1;
`ifndef MOSAIC_POD_L0_MUTANT_NO_SNOOP
                if (!lockstep_mode_i) begin
                    b0_inv_mask_c[s1_wr_idx_c] = 1'b1;
                    any_snoop_inv_c            = 1'b1;
                end
`endif
            end
            if (xbar_s0_snoop_valid_i) begin
                any_snoop_inv_c = 1'b1;
                if (xbar_s0_snoop_all_i) b0_inv_mask_c = {BANK_LINES{1'b1}};
                else                     b0_inv_mask_c[xs0_idx_c] = 1'b1;
            end
            if (xbar_s1_snoop_valid_i) begin
                any_snoop_inv_c = 1'b1;
                if (xbar_s1_snoop_all_i) b1_inv_mask_c = {BANK_LINES{1'b1}};
                else                     b1_inv_mask_c[xs1_idx_c] = 1'b1;
            end
        end else begin
            // Fused Mode: unified 2-bank pa[6] (or pa[6]^pa[12] XOR-hashed) interleaved Tile-L0
            if (s0_wr_valid_i) begin
                if (!fused_bank_bit(s0_wr_pa_i)) b0_inv_mask_c[s0_wr_idx_c] = 1'b1;
                else                             b1_inv_mask_c[s0_wr_idx_c] = 1'b1;
            end
            if (s1_wr_valid_i) begin
                if (!fused_bank_bit(s1_wr_pa_i)) b0_inv_mask_c[s1_wr_idx_c] = 1'b1;
                else                             b1_inv_mask_c[s1_wr_idx_c] = 1'b1;
            end
`ifndef MOSAIC_POD_L0_MUTANT_SUPPRESS_FUSED_SNOOP
            if (xbar_s0_snoop_valid_i) begin
                any_snoop_inv_c = 1'b1;
                if (xbar_s0_snoop_all_i) begin
                    b0_inv_mask_c = {BANK_LINES{1'b1}};
                    b1_inv_mask_c = {BANK_LINES{1'b1}};
                end else if (!fused_bank_bit(xbar_s0_snoop_pa_i)) begin
                    b0_inv_mask_c[xs0_idx_c] = 1'b1;
                end else begin
                    b1_inv_mask_c[xs0_idx_c] = 1'b1;
                end
            end
            if (xbar_s1_snoop_valid_i) begin
                any_snoop_inv_c = 1'b1;
                if (xbar_s1_snoop_all_i) begin
                    b0_inv_mask_c = {BANK_LINES{1'b1}};
                    b1_inv_mask_c = {BANK_LINES{1'b1}};
                end else if (!fused_bank_bit(xbar_s1_snoop_pa_i)) begin
                    b0_inv_mask_c[xs1_idx_c] = 1'b1;
                end else begin
                    b1_inv_mask_c[xs1_idx_c] = 1'b1;
                end
            end
`endif
        end
    end

    // -------------------------------------------------------------------------
    // Fill Port Arbitration (strictly 1 write port per bank!)
    // -------------------------------------------------------------------------
    logic                  b0_fill_we_c, b1_fill_we_c;
    logic [IDX_W-1:0]      b0_fill_idx_c, b1_fill_idx_c;
    logic [TAG_W-1:0]      b0_fill_tag_c, b1_fill_tag_c;
    logic [LINE_W-1:0]     b0_fill_data_c, b1_fill_data_c;
    logic                  s0_fill_acc_c, s1_fill_acc_c;

    always_comb begin : pod_l0_fill_comb
        logic s0_f_bank_v, s1_f_bank_v;
        logic s0_f_blocked_v, s1_f_blocked_v;

        b0_fill_we_c   = 1'b0;
        b1_fill_we_c   = 1'b0;
        b0_fill_idx_c  = {IDX_W{1'b0}};
        b1_fill_idx_c  = {IDX_W{1'b0}};
        b0_fill_tag_c  = {TAG_W{1'b0}};
        b1_fill_tag_c  = {TAG_W{1'b0}};
        b0_fill_data_c = {LINE_W{1'b0}};
        b1_fill_data_c = {LINE_W{1'b0}};
        s0_fill_acc_c  = 1'b0;
        s1_fill_acc_c  = 1'b0;

        s0_f_bank_v    = mode_fused_q ? fused_bank_bit(s0_fill_pa_i) : 1'b0;
        s1_f_bank_v    = mode_fused_q ? fused_bank_bit(s1_fill_pa_i) : 1'b1;
        s0_f_blocked_v = s0_f_bank_v ? b1_inv_mask_c[s0_fill_idx_c] : b0_inv_mask_c[s0_fill_idx_c];
        s1_f_blocked_v = s1_f_bank_v ? b1_inv_mask_c[s1_fill_idx_c] : b0_inv_mask_c[s1_fill_idx_c];

        if (service_en_c) begin
            if (s0_fill_valid_i && !s0_f_blocked_v) begin
                s0_fill_acc_c = 1'b1;
                if (!s0_f_bank_v) begin
                    b0_fill_we_c   = 1'b1;
                    b0_fill_idx_c  = s0_fill_idx_c;
                    b0_fill_tag_c  = s0_fill_tag_c;
                    b0_fill_data_c = s0_fill_data_i;
                end else begin
                    b1_fill_we_c   = 1'b1;
                    b1_fill_idx_c  = s0_fill_idx_c;
                    b1_fill_tag_c  = s0_fill_tag_c;
                    b1_fill_data_c = s0_fill_data_i;
                end
            end

            if (s1_fill_valid_i && !s1_f_blocked_v) begin
                if (!s1_f_bank_v && !b0_fill_we_c) begin
                    s1_fill_acc_c  = 1'b1;
                    b0_fill_we_c   = 1'b1;
                    b0_fill_idx_c  = s1_fill_idx_c;
                    b0_fill_tag_c  = s1_fill_tag_c;
                    b0_fill_data_c = s1_fill_data_i;
                end else if (s1_f_bank_v && !b1_fill_we_c) begin
                    s1_fill_acc_c  = 1'b1;
                    b1_fill_we_c   = 1'b1;
                    b1_fill_idx_c  = s1_fill_idx_c;
                    b1_fill_tag_c  = s1_fill_tag_c;
                    b1_fill_data_c = s1_fill_data_i;
                end
            end
        end
    end

    assign s0_fill_accepted_o = s0_fill_acc_c;
    assign s1_fill_accepted_o = s1_fill_acc_c;

    // -------------------------------------------------------------------------
    // Lookup Bank Steering & Conflict Arbitration (strictly 1R per bank!)
    // -------------------------------------------------------------------------
    wire s0_tgt_bank_c     = mode_fused_q ? fused_bank_bit(s0_req_pa_i) : 1'b0;
    wire s1_tgt_bank_c     = mode_fused_q ? fused_bank_bit(s1_req_pa_i) : 1'b1;
    wire same_line_req_c   = (s0_req_pa_i[PA_W-1:6] == s1_req_pa_i[PA_W-1:6]);
    wire fused_bank_coll_c = mode_fused_q && service_en_c &&
                             s0_req_valid_i && s1_req_valid_i &&
                             (s0_tgt_bank_c == s1_tgt_bank_c) && !same_line_req_c;

    logic             s0_grant_c, s1_grant_c;
    logic             s0_conflict_c, s1_conflict_c;
    logic [IDX_W-1:0] b0_rd_idx_c, b1_rd_idx_c;
    logic [TAG_W-1:0] b0_rd_tag_c, b1_rd_tag_c;
    logic             b0_rd_en_c, b1_rd_en_c;

    always_comb begin : pod_l0_arb_comb
        s0_grant_c    = 1'b0;
        s1_grant_c    = 1'b0;
        s0_conflict_c = 1'b0;
        s1_conflict_c = 1'b0;
        b0_rd_en_c    = 1'b0;
        b1_rd_en_c    = 1'b0;
        b0_rd_idx_c   = {IDX_W{1'b0}};
        b1_rd_idx_c   = {IDX_W{1'b0}};
        b0_rd_tag_c   = {TAG_W{1'b0}};
        b1_rd_tag_c   = {TAG_W{1'b0}};

        if (service_en_c) begin
            if (fused_bank_coll_c) begin
                if (!fused_rr_q) begin
                    s0_grant_c    = 1'b1;
                    s1_conflict_c = 1'b1;
                end else begin
                    s1_grant_c    = 1'b1;
                    s0_conflict_c = 1'b1;
                end
            end else begin
                s0_grant_c = s0_req_valid_i;
                s1_grant_c = s1_req_valid_i;
            end

            if (s0_grant_c) begin
                if (!s0_tgt_bank_c) begin
                    b0_rd_en_c  = 1'b1;
                    b0_rd_idx_c = s0_req_idx_c;
                    b0_rd_tag_c = s0_req_tag_c;
                end else begin
                    b1_rd_en_c  = 1'b1;
                    b1_rd_idx_c = s0_req_idx_c;
                    b1_rd_tag_c = s0_req_tag_c;
                end
            end

            if (s1_grant_c) begin
                if (!s1_tgt_bank_c) begin
                    b0_rd_en_c  = 1'b1;
                    b0_rd_idx_c = s1_req_idx_c;
                    b0_rd_tag_c = s1_req_tag_c;
                end else begin
                    b1_rd_en_c  = 1'b1;
                    b1_rd_idx_c = s1_req_idx_c;
                    b1_rd_tag_c = s1_req_tag_c;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Single-Port 1RW Tag & Data Read Evaluation (SYNC_TAG_RD=1 pure sync 1RW
    // `$mem_v2` with zero async tag reads; SYNC_TAG_RD=0 legacy 0-wait tag)
    // -------------------------------------------------------------------------
    wire [IDX_W-1:0] b0_sram_addr_c = b0_fill_we_c ? b0_fill_idx_c : b0_rd_idx_c;
    wire [IDX_W-1:0] b1_sram_addr_c = b1_fill_we_c ? b1_fill_idx_c : b1_rd_idx_c;

    // Strict 1RW port hazard: a bank servicing a fill write cannot serve a read
    // in the same cycle (single address port per 1RW SRAM bank).
    wire b0_rw_hazard_c = b0_fill_we_c;
    wire b1_rw_hazard_c = b1_fill_we_c;

    logic b0_hit_c, b1_hit_c;
    if (SYNC_TAG_RD) begin : g_sync_tag_issue
        /* verilator lint_off UNUSEDSIGNAL */
        wire _unused_comb_rd_tag_c = (^b0_rd_tag_c) ^ (^b1_rd_tag_c);
        /* verilator lint_on UNUSEDSIGNAL */
        assign b0_hit_c = b0_rd_en_c && b0_valid_q[b0_rd_idx_c] &&
                          !b0_inv_mask_c[b0_rd_idx_c] && !b0_rw_hazard_c;
        assign b1_hit_c = b1_rd_en_c && b1_valid_q[b1_rd_idx_c] &&
                          !b1_inv_mask_c[b1_rd_idx_c] && !b1_rw_hazard_c;
    end else begin : g_comb_tag_issue
        wire [TAG_W-1:0] b0_tag_rd_c = b0_tag_mem_q[b0_rd_idx_c];
        wire [TAG_W-1:0] b1_tag_rd_c = b1_tag_mem_q[b1_rd_idx_c];
        assign b0_hit_c = b0_rd_en_c && b0_valid_q[b0_rd_idx_c] &&
                          !b0_inv_mask_c[b0_rd_idx_c] && !b0_rw_hazard_c &&
                          (b0_tag_rd_c == b0_rd_tag_c);
        assign b1_hit_c = b1_rd_en_c && b1_valid_q[b1_rd_idx_c] &&
                          !b1_inv_mask_c[b1_rd_idx_c] && !b1_rw_hazard_c &&
                          (b1_tag_rd_c == b1_rd_tag_c);
    end

    wire s0_hit_c = s0_grant_c && (s0_tgt_bank_c ? b1_hit_c : b0_hit_c);
    wire s1_hit_c = s1_grant_c && (s1_tgt_bank_c ? b1_hit_c : b0_hit_c);

    // Stage-1 synchronous tag comparison (used when SYNC_TAG_RD == 1)
    wire [TAG_W-1:0] s0_rtag_sel_c = s0_rsp_bank_q ? b1_rtag_q : b0_rtag_q;
    wire [TAG_W-1:0] s1_rtag_sel_c = s1_rsp_bank_q ? b1_rtag_q : b0_rtag_q;
    wire             s0_rsp_inv_c  = s0_rsp_bank_q ? b1_inv_mask_c[s0_rsp_idx_q]
                                                   : b0_inv_mask_c[s0_rsp_idx_q];
    wire             s1_rsp_inv_c  = s1_rsp_bank_q ? b1_inv_mask_c[s1_rsp_idx_q]
                                                   : b0_inv_mask_c[s1_rsp_idx_q];
    wire s0_sync_tag_hit_c = s0_rsp_valid_q && !do_flash_inv_c && !s0_rsp_inv_c &&
                             (s0_rtag_sel_c == s0_rsp_tag_q);
    wire s1_sync_tag_hit_c = s1_rsp_valid_q && !do_flash_inv_c && !s1_rsp_inv_c &&
                             (s1_rtag_sel_c == s1_rsp_tag_q);

    wire s0_hit_eff_c = SYNC_TAG_RD ? s0_sync_tag_hit_c : s0_hit_c;
    wire s1_hit_eff_c = SYNC_TAG_RD ? s1_sync_tag_hit_c : s1_hit_c;

    assign s0_req_ready_o     = service_en_c && !s0_conflict_c &&
                                (!SYNC_TAG_RD || !(s0_tgt_bank_c ? b1_fill_we_c : b0_fill_we_c));
    assign s1_req_ready_o     = service_en_c && !s1_conflict_c &&
                                (!SYNC_TAG_RD || !(s1_tgt_bank_c ? b1_fill_we_c : b0_fill_we_c));
    assign s0_bank_conflict_o = s0_conflict_c;
    assign s1_bank_conflict_o = s1_conflict_c;
    assign s0_req_hit_o       = s0_hit_eff_c;
    assign s1_req_hit_o       = s1_hit_eff_c;
    assign dual_bank_hit_o    = SYNC_TAG_RD
                              ? (s0_rsp_fused_q && s1_rsp_fused_q &&
                                 s0_sync_tag_hit_c && s1_sync_tag_hit_c &&
                                 (s0_rsp_bank_q != s1_rsp_bank_q))
                              : (mode_fused_q && s0_hit_c && s1_hit_c &&
                                 (s0_tgt_bank_c != s1_tgt_bank_c));

    // -------------------------------------------------------------------------
    // Data Word Extraction (SYNC_DATA_RD=1/SYNC_TAG_RD=1 registered 1RW SRAM)
    // -------------------------------------------------------------------------
    logic [LINE_W-1:0] s0_sel_line_c, s1_sel_line_c;
    logic [WORD_W-1:0] s0_sel_word_c, s1_sel_word_c;

    if (SYNC_DATA_RD || SYNC_TAG_RD) begin : g_sync_rd
        // P0-POD-2 / P1-2: Mask registered synchronous response during flash invalidation
        // AND same-cycle line snoop invalidation (`s{0,1}_rsp_inv_c`) symmetrically with
        // SYNC_TAG_RD=1 so invalidated responses never escape when SYNC_TAG_RD=0.
`ifdef MOSAIC_POD_L0_MUTANT_RSP_SNOOP_RACE
        assign s0_rsp_valid_o = SYNC_TAG_RD ? s0_sync_tag_hit_c : (s0_rsp_valid_q && !do_flash_inv_c);
        assign s1_rsp_valid_o = SYNC_TAG_RD ? s1_sync_tag_hit_c : (s1_rsp_valid_q && !do_flash_inv_c);
`else
        assign s0_rsp_valid_o = SYNC_TAG_RD ? s0_sync_tag_hit_c : (s0_rsp_valid_q && !do_flash_inv_c && !s0_rsp_inv_c);
        assign s1_rsp_valid_o = SYNC_TAG_RD ? s1_sync_tag_hit_c : (s1_rsp_valid_q && !do_flash_inv_c && !s1_rsp_inv_c);
`endif
        assign s0_sel_line_c  = s0_rsp_bank_q ? b1_rline_q : b0_rline_q;
        assign s1_sel_line_c  = s1_rsp_bank_q ? b1_rline_q : b0_rline_q;
        assign s0_sel_word_c  = s0_rsp_word_q;
        assign s1_sel_word_c  = s1_rsp_word_q;
    end else begin : g_comb_rd
        assign s0_rsp_valid_o = s0_hit_c;
        assign s1_rsp_valid_o = s1_hit_c;
        assign s0_sel_line_c  = s0_tgt_bank_c ? b1_data_mem_q[b1_rd_idx_c] : b0_data_mem_q[b0_rd_idx_c];
        assign s1_sel_line_c  = s1_tgt_bank_c ? b1_data_mem_q[b1_rd_idx_c] : b0_data_mem_q[b0_rd_idx_c];
        assign s0_sel_word_c  = s0_req_word_c;
        assign s1_sel_word_c  = s1_req_word_c;
    end

    // Explicit balanced O(log2 LINE_WORDS) binary-tree 64b word extraction
    // (ECE 551: avoids O(N) priority cascade and guarantees zero `$mod`/`$div`).
    if (LINE_WORDS == 8) begin : g_mux8
        logic [63:0] s0_l1_0, s0_l1_1, s0_l1_2, s0_l1_3, s0_l2_0, s0_l2_1;
        logic [63:0] s1_l1_0, s1_l1_1, s1_l1_2, s1_l1_3, s1_l2_0, s1_l2_1;
        always_comb begin : pod_l0_mux8_comb
            s0_l1_0 = s0_sel_word_c[0] ? s0_sel_line_c[127:64]  : s0_sel_line_c[63:0];
            s0_l1_1 = s0_sel_word_c[0] ? s0_sel_line_c[255:192] : s0_sel_line_c[191:128];
            s0_l1_2 = s0_sel_word_c[0] ? s0_sel_line_c[383:320] : s0_sel_line_c[319:256];
            s0_l1_3 = s0_sel_word_c[0] ? s0_sel_line_c[511:448] : s0_sel_line_c[447:384];
            s0_l2_0 = s0_sel_word_c[1] ? s0_l1_1 : s0_l1_0;
            s0_l2_1 = s0_sel_word_c[1] ? s0_l1_3 : s0_l1_2;
            s0_rsp_rdata_o = s0_sel_word_c[2] ? s0_l2_1 : s0_l2_0;

            s1_l1_0 = s1_sel_word_c[0] ? s1_sel_line_c[127:64]  : s1_sel_line_c[63:0];
            s1_l1_1 = s1_sel_word_c[0] ? s1_sel_line_c[255:192] : s1_sel_line_c[191:128];
            s1_l1_2 = s1_sel_word_c[0] ? s1_sel_line_c[383:320] : s1_sel_line_c[319:256];
            s1_l1_3 = s1_sel_word_c[0] ? s1_sel_line_c[511:448] : s1_sel_line_c[447:384];
            s1_l2_0 = s1_sel_word_c[1] ? s1_l1_1 : s1_l1_0;
            s1_l2_1 = s1_sel_word_c[1] ? s1_l1_3 : s1_l1_2;
            s1_rsp_rdata_o = s1_sel_word_c[2] ? s1_l2_1 : s1_l2_0;
        end
    end else if (LINE_WORDS == 2) begin : g_mux2
        assign s0_rsp_rdata_o = s0_sel_word_c[0] ? s0_sel_line_c[127:64] : s0_sel_line_c[63:0];
        assign s1_rsp_rdata_o = s1_sel_word_c[0] ? s1_sel_line_c[127:64] : s1_sel_line_c[63:0];
    end else if (LINE_WORDS == 1) begin : g_mux1
        /* verilator lint_off UNUSEDSIGNAL */
        wire unused_word_sel_c = s0_sel_word_c ^ s1_sel_word_c;
        /* verilator lint_on UNUSEDSIGNAL */
        assign s0_rsp_rdata_o = s0_sel_line_c[63:0];
        assign s1_rsp_rdata_o = s1_sel_line_c[63:0];
    end else begin : g_mux_gen
        assign s0_rsp_rdata_o = s0_sel_line_c[s0_sel_word_c * 64 +: 64];
        assign s1_rsp_rdata_o = s1_sel_line_c[s1_sel_word_c * 64 +: 64];
    end

    // -------------------------------------------------------------------------
    // Unreset Clock-Only Single-Port 1RW `$mem_v2` SRAM Block
    // (`[RegisterHasNoReset]` clean; zero combinational tag CAM when SYNC_TAG_RD=1)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : pod_l0_sram_ff
        if (b0_fill_we_c) begin
            b0_tag_mem_q[b0_sram_addr_c]  <= b0_fill_tag_c;
            b0_data_mem_q[b0_sram_addr_c] <= b0_fill_data_c;
        end else if (b0_rd_en_c) begin
            b0_rtag_q  <= b0_tag_mem_q[b0_sram_addr_c];
            b0_rline_q <= b0_data_mem_q[b0_sram_addr_c];
        end
        if (b1_fill_we_c) begin
            b1_tag_mem_q[b1_sram_addr_c]  <= b1_fill_tag_c;
            b1_data_mem_q[b1_sram_addr_c] <= b1_fill_data_c;
        end else if (b1_rd_en_c) begin
            b1_rtag_q  <= b1_tag_mem_q[b1_sram_addr_c];
            b1_rline_q <= b1_data_mem_q[b1_sram_addr_c];
        end
    end

    // -------------------------------------------------------------------------
    // Compact Resettable Control State, Flash-Invalidate & Telemetry
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : pod_l0_ctl_ff
        logic [BANK_LINES-1:0] b0_v_next_v;
        logic [BANK_LINES-1:0] b1_v_next_v;

        if (rst_i) begin
            b0_valid_q          <= {BANK_LINES{1'b0}};
            b1_valid_q          <= {BANK_LINES{1'b0}};
            mode_fused_q        <= 1'b0;
            fused_rr_q          <= 1'b0;
            s0_rsp_valid_q      <= 1'b0;
            s0_rsp_bank_q       <= 1'b0;
            s0_rsp_idx_q        <= {IDX_W{1'b0}};
            s0_rsp_tag_q        <= {TAG_W{1'b0}};
            s0_rsp_fused_q      <= 1'b0;
            s0_rsp_word_q       <= {WORD_W{1'b0}};
            s1_rsp_valid_q      <= 1'b0;
            s1_rsp_bank_q       <= 1'b0;
            s1_rsp_idx_q        <= {IDX_W{1'b0}};
            s1_rsp_tag_q        <= {TAG_W{1'b0}};
            s1_rsp_fused_q      <= 1'b0;
            s1_rsp_word_q       <= {WORD_W{1'b0}};
            s0_hit_cnt_q        <= 32'd0;
            s1_hit_cnt_q        <= 32'd0;
            b0_hit_cnt_q        <= 32'd0;
            b1_hit_cnt_q        <= 32'd0;
            dual_bank_hit_cnt_q <= 32'd0;
            snoop_inv_cnt_q     <= 32'd0;
            flash_inv_cnt_q     <= 32'd0;
            bank_conflict_cnt_q <= 32'd0;
        end else begin
            logic s0_eff_bank_v;
            logic s1_eff_bank_v;
            s0_eff_bank_v = SYNC_TAG_RD ? s0_rsp_bank_q : s0_tgt_bank_c;
            s1_eff_bank_v = SYNC_TAG_RD ? s1_rsp_bank_q : s1_tgt_bank_c;

            // 1-cycle synchronous lookup response metadata
            s0_rsp_valid_q <= s0_hit_c;
            s0_rsp_bank_q  <= s0_tgt_bank_c;
            s0_rsp_idx_q   <= s0_req_idx_c;
            s0_rsp_tag_q   <= s0_req_tag_c;
            s0_rsp_fused_q <= eff_mode_fused_c;
            s0_rsp_word_q  <= s0_req_word_c;
            s1_rsp_valid_q <= s1_hit_c;
            s1_rsp_bank_q  <= s1_tgt_bank_c;
            s1_rsp_idx_q   <= s1_req_idx_c;
            s1_rsp_tag_q   <= s1_req_tag_c;
            s1_rsp_fused_q <= eff_mode_fused_c;
            s1_rsp_word_q  <= s1_req_word_c;

            if (fused_bank_coll_c) begin
                fused_rr_q          <= ~fused_rr_q;
                bank_conflict_cnt_q <= bank_conflict_cnt_q + 32'd1;
            end

            if (s0_hit_eff_c)    s0_hit_cnt_q        <= s0_hit_cnt_q + 32'd1;
            if (s1_hit_eff_c)    s1_hit_cnt_q        <= s1_hit_cnt_q + 32'd1;
            b0_hit_cnt_q <= b0_hit_cnt_q +
                            {31'd0, (s0_hit_eff_c && !s0_eff_bank_v)} +
                            {31'd0, (s1_hit_eff_c && !s1_eff_bank_v)};
            b1_hit_cnt_q <= b1_hit_cnt_q +
                            {31'd0, (s0_hit_eff_c && s0_eff_bank_v)} +
                            {31'd0, (s1_hit_eff_c && s1_eff_bank_v)};
            if (dual_bank_hit_o) dual_bank_hit_cnt_q <= dual_bank_hit_cnt_q + 32'd1;

            if (do_flash_inv_c) begin
                // 1-cycle clean Flash-Invalidate barrier prevents cross-mode aliasing
                b0_valid_q <= {BANK_LINES{1'b0}};
                b1_valid_q <= {BANK_LINES{1'b0}};
                if ((fusion_state_i == FS_DRAIN_EXPORT && !mode_fused_q) ||
                    (fusion_state_i == FS_RESTORE      &&  mode_fused_q) ||
                    mode_mismatch_c || flash_inv_i) begin
                    flash_inv_cnt_q <= flash_inv_cnt_q + 32'd1;
                end
                if (fusion_state_i == FS_DRAIN_EXPORT || fusion_state_i == FS_FUSED_RUN) begin
                    mode_fused_q <= 1'b1;
                end else if (fusion_state_i == FS_RESTORE || fusion_state_i == FS_INDEPENDENT) begin
                    mode_fused_q <= 1'b0;
                end
            end else begin
                mode_fused_q <= target_fused_c;

                b0_v_next_v = b0_valid_q & ~b0_inv_mask_c;
                b1_v_next_v = b1_valid_q & ~b1_inv_mask_c;

                if (b0_fill_we_c) b0_v_next_v[b0_fill_idx_c] = 1'b1;
                if (b1_fill_we_c) b1_v_next_v[b1_fill_idx_c] = 1'b1;

                b0_valid_q <= b0_v_next_v;
                b1_valid_q <= b1_v_next_v;

                if (any_snoop_inv_c) begin
                    snoop_inv_cnt_q <= snoop_inv_cnt_q + 32'd1;
                end
            end
        end
    end

    assign o_s0_hit_cnt_o        = s0_hit_cnt_q;
    assign o_s1_hit_cnt_o        = s1_hit_cnt_q;
    assign o_dual_bank_hit_cnt_o = dual_bank_hit_cnt_q;
    assign o_snoop_inv_cnt_o     = snoop_inv_cnt_q;
    assign o_flash_inv_cnt_o     = flash_inv_cnt_q;
    assign o_bank_conflict_cnt_o = bank_conflict_cnt_q;
    assign o_b0_hit_cnt_o        = b0_hit_cnt_q;
    assign o_b1_hit_cnt_o        = b1_hit_cnt_q;

`ifdef FORMAL
    assign f_do_flash_inv_o = do_flash_inv_c;
    assign f_b0_valid_o     = b0_valid_q;
    assign f_b1_valid_o     = b1_valid_q;
    for (genvar gi = 0; gi < BANK_LINES; gi = gi + 1) begin : g_formal_flat
        assign f_b0_tag_flat_o[gi*TAG_W +: TAG_W]    = b0_tag_mem_q[gi];
        assign f_b1_tag_flat_o[gi*TAG_W +: TAG_W]    = b1_tag_mem_q[gi];
        assign f_b0_data_flat_o[gi*LINE_W +: LINE_W] = b0_data_mem_q[gi];
        assign f_b1_data_flat_o[gi*LINE_W +: LINE_W] = b1_data_mem_q[gi];
    end
`endif

endmodule : mosaic_tile_l0_pod_coh

`default_nettype wire
