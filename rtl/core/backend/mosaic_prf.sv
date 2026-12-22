// ============================================================================
// mosaic_prf -- work package I-015 / Wave 13A-5 physical cleanup.
//
// The integer physical register file: MOSAIC_INT_PRF_ENTRIES entries of
// MOSAIC_XLEN bits, split into MOSAIC_PRF_BANKS banks. Every port geometry --
// entry count, bank count, tag width, generation width, data width -- comes from
// the generated configuration and identity packages. There is no literal and no
// second copy of the geometry in this file, and no bank count that a profile
// change could contradict.
//
// ---------------------------------------------------------------- what this owns
//
// Storage and *admission*. A write port per bank, one or two read demands per
// bank with a zero-latency combinational response, and the rules that make a
// response mean something:
//
//   * a value is admitted only when its producer says its generation is live;
//   * a read of an entry that has never held a value says so, rather than
//     returning whatever the storage powered up with;
//   * a read that names the wrong generation gets the *stored* generation back,
//     so the consumer compares instead of trusting.
//
// What this module does **not** own is the operand collector: retrying a refused
// demand, collecting operands over several cycles and arbitrating between
// consumers belong to I-026/I-027. The PRF answers one offer per bank per cycle
// and forgets it. A demand that was not taken leaves no trace here -- there is no
// queue, no reorder buffer, no state a collector could accidentally rely on --
// because a second, private copy of the collection rules is how the collector
// and the register file would come to disagree.
//
// ------------------------------------------------------------ geometry: 96 / 4
//
// `MOSAIC_INT_PRF_ENTRIES = 96` over `MOSAIC_PRF_BANKS = 4` banks. 96 is
// deliberately not a power of two, so the decode has to be stated rather than
// assumed:
//
//     bank = tag % MOSAIC_PRF_BANKS          the home bank, 0..BANKS-1
//     row  = tag / MOSAIC_PRF_BANKS          the row inside that bank
//     rows = ceil(ENTRIES / BANKS)           storage depth per bank
//
// When MOSAIC_PRF_BANKS is a power of two (all shipping profiles and scaled
// widths), `tag % BANKS` and `tag / BANKS` reduce identically to bit-slices and
// shifts with zero hardware `$mod`/`$div` dividers; non-power-of-two bank counts
// keep the exact constant-divisor fallback.
//
// Rows per bank are `ceil(ENTRIES / BANKS)`, so a profile whose entry count is
// not a multiple of its bank count leaves the last row of the last bank
// unreachable rather than aliasing it onto a real entry. The reachability rule is
// `tag < ENTRIES`; a tag at or above the entry count has no home entry and is
// refused rather than wrapped.
//
// ------------------------------------------------------ bank-sliced architecture
//
// Each bank `b` owns an independent 1D data array (`MPRF_ROWS x MPRF_XLEN`) and
// 1D generation array (`MPRF_ROWS x EFF_GEN_W`) written in a clock-only
// `always_ff @(posedge clk_i)` block with NO bulk reset, plus a compact
// synchronously-reset `bank_valid_q[MPRF_ROWS-1:0]` control vector.
//
// Structuring storage as `MPRF_BANKS` separate 1D arrays with bank-local read
// ports (1R1W when DUAL_RD=0, 2R1W when DUAL_RD=1) and bank-local write-through
// bypass ensures synthesis infers clean per-bank `$mem_v2` memories (SRAM-macro
// compilable when `MPRF_ROWS * MPRF_XLEN >= 2048`) instead of a monolithic
// `(BANKS*ROWS)` multi-read-port crossbar:
//
//   * BANK_LOCAL_RD = 1'b0 (default): full cross-bank contract. Parallel O(1)
//     priority arbitration grants at most one slot per bank per port, muxes only
//     the narrow `MPRF_ROW_W`-bit row address into each bank via a balanced
//     one-hot reduction tree, performs bank-local read + write-through once per
//     bank, and routes bank outputs back to slots via a compact `BANKS:1` mux
//     (eliminating `RD_PORTS x BANKS x ROWS` flat muxes and cross-bank
//     write-bypass crossbars).
//   * BANK_LOCAL_RD = 1'b1: zero-crossbar bank-local read slots. Slot `s` reads
//     strictly from bank `s` (matching `mosaic_dispatch`'s bank-routed demands),
//     eliminating the cross-bank arbiter, row-address mux, and bank-to-slot
//     output crossbar entirely.
//
// -------------------------------------------------------- cycle semantics
//
// Everything combinational, everything describing the cycle it is presented in;
// the only registered state is the storage, the validity bits and the counters.
// A demand offered in cycle N is answered in cycle N, and the write offered in
// cycle N is visible to cycle N+1's read.
//
//   * `rd_ready_o[b]` is the **grant** for demand slot `b` in this cycle: the
//     demand is taken and its response is on `rsp_*` in the same cycle.
//     `rsp_valid_o[b]` equals it.
//   * A bank serves **one** demand per port per cycle. If two (or more) offered
//     demands name the same bank (when BANK_LOCAL_RD=0), the lowest-numbered
//     slot wins and the others are refused with `rd_ready_o = 0`.
//   * **Write-through.** A read of an entry that a write port writes in the same
//     cycle returns the *new* value and the *new* generation, and its generation
//     comparison is against the new generation.
//   * A write is **admitted** when all four of these hold: `wr_en_i[b]`,
//     `wr_gen_valid_i[b]`, the written tag's home bank is `b`, and the tag is in
//     range.
//   * `rsp_never_written_o[b]`: the entry has held no admitted value since reset
//     (or the tag has no home entry at all). The response carries zero data and
//     generation zero and raises no mismatch.
//   * `rsp_gen_mismatch_o[b]`: the entry holds a value and the stored generation
//     is not the requested one. `rsp_gen_o` carries the **stored** generation.
//
// ------------------------------------------------- counters and o_busy
//
// All five counters are 32-bit and wrap:
//   o_wr_ctr       admitted writes
//   o_rd_ctr       granted demands (port 1)
//   o_conflict_ctr refused demands (port 1)
//   o_mismatch_ctr generation-mismatch responses (port 1)
//   o_invalid_ctr  never-written responses (port 1)
// `o_busy` is high whenever any port-1 offered demand was refused.
//
// ------------------------------------------------------------- mutants
//
// -DMOSAIC_PRF_MUTANT_<n> injects one defect for unit-test control verification:
//   NO_BANK_CONFLICT, DROP_BANK0_WRITE, IGNORE_STORED_GEN,
//   NEVER_WRITTEN_VALID, NO_WRITE_THROUGH, SLICE_ROW.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
`ifndef VERILATOR
`ifndef MOSAIC_ICG_SV_
`include "mosaic_icg.sv"
`endif
`endif

// Compilation-unit-scope geometry derived strictly from generated packages.
// The `MPRF_` prefix avoids colliding with `mosaic_uop_pkg::PRF_*` under -Wall.
localparam int unsigned MPRF_ENTRIES = mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES;  // 96
localparam int unsigned MPRF_TAG_W   = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;    // 7
localparam int unsigned MPRF_BANKS   = mosaic_cfg_pkg::MOSAIC_PRF_BANKS;        // 4
localparam int unsigned MPRF_GEN_W   = mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN;      // 8
localparam int unsigned MPRF_XLEN    = mosaic_cfg_pkg::MOSAIC_XLEN;             // 64
localparam int unsigned MPRF_ROWS    = (MPRF_ENTRIES + MPRF_BANKS - 1) / MPRF_BANKS;
localparam int unsigned MPRF_BANK_W  = (MPRF_BANKS > 1) ? $clog2(MPRF_BANKS) : 1;
localparam int unsigned MPRF_ROW_W   = (MPRF_ROWS > 1) ? $clog2(MPRF_ROWS) : 1;

module mosaic_prf #(
    // 1'b0 (default): full cross-bank read slots with slot-priority bank arbiter.
    // 1'b1: bank-local read slots (slot s reads strictly bank s, zero crossbar).
    parameter bit          BANK_LOCAL_RD = 1'b0,
    // 1'b1 (default): 2nd read port per bank enabled (2R1W per bank).
    // 1'b0: 2nd read port disabled/tied off (1R1W per bank).
    parameter bit          DUAL_RD       = 1'b1,
    // Stored generation bits per entry (default: full MPRF_GEN_W).
    parameter int unsigned GEN_STORED_W  = MPRF_GEN_W,
    // Bank-level integrated clock gating (default: enabled).
    parameter bit          ICG_EN        = 1'b1
) (
    input  logic                                             clk_i,
    input  logic                                             rst_i,

    // ------------------------------------------------- one write port per bank
    input  logic [MPRF_BANKS-1:0]                            wr_en_i,
    input  logic [MPRF_BANKS-1:0]                            wr_gen_valid_i,
    input  logic [MPRF_BANKS*MPRF_TAG_W-1:0]                 wr_tag_i,
    input  logic [MPRF_BANKS*MPRF_GEN_W-1:0]                 wr_gen_i,
    input  logic [MPRF_BANKS*MPRF_XLEN-1:0]                  wr_data_i,

    // ------------------------------------------------- one read demand per bank
    input  logic [MPRF_BANKS-1:0]                            rd_valid_i,
    output logic [MPRF_BANKS-1:0]                            rd_ready_o,
    input  logic [MPRF_BANKS*MPRF_TAG_W-1:0]                 rd_tag_i,
    input  logic [MPRF_BANKS*MPRF_GEN_W-1:0]                 rd_gen_i,
    output logic [MPRF_BANKS-1:0]                            rsp_valid_o,
    output logic [MPRF_BANKS*MPRF_TAG_W-1:0]                 rsp_tag_o,
    output logic [MPRF_BANKS*MPRF_GEN_W-1:0]                 rsp_gen_o,
    output logic [MPRF_BANKS*MPRF_XLEN-1:0]                  rsp_data_o,
    output logic [MPRF_BANKS-1:0]                            rsp_gen_mismatch_o,
    output logic [MPRF_BANKS-1:0]                            rsp_never_written_o,

    // ----------------------------------------- optional 2nd read port per bank
    input  logic [MPRF_BANKS-1:0]                            rd2_valid_i = '0,
    output logic [MPRF_BANKS-1:0]                            rd2_ready_o,
    input  logic [MPRF_BANKS*MPRF_TAG_W-1:0]                 rd2_tag_i   = '0,
    input  logic [MPRF_BANKS*MPRF_GEN_W-1:0]                 rd2_gen_i   = '0,
    output logic [MPRF_BANKS-1:0]                            rsp2_valid_o,
    output logic [MPRF_BANKS*MPRF_TAG_W-1:0]                 rsp2_tag_o,
    output logic [MPRF_BANKS*MPRF_GEN_W-1:0]                 rsp2_gen_o,
    output logic [MPRF_BANKS*MPRF_XLEN-1:0]                  rsp2_data_o,
    output logic [MPRF_BANKS-1:0]                            rsp2_gen_mismatch_o,
    output logic [MPRF_BANKS-1:0]                            rsp2_never_written_o,

    // ------------------------------------------------ testbench-visible status
    output logic [31:0]                                      o_wr_ctr,
    output logic [31:0]                                      o_rd_ctr,
    output logic [31:0]                                      o_conflict_ctr,
    output logic [31:0]                                      o_mismatch_ctr,
    output logic [31:0]                                      o_invalid_ctr,
    output logic                                             o_busy
);

  localparam bit MPRF_BANKS_POW2 = (MPRF_BANKS != 0) && ((MPRF_BANKS & (MPRF_BANKS - 1)) == 0);
  localparam int unsigned EFF_GEN_W = (GEN_STORED_W < 1) ? 1 :
                                      ((GEN_STORED_W > MPRF_GEN_W) ? MPRF_GEN_W : GEN_STORED_W);
  localparam int unsigned MPRF_CNT_W = $clog2(MPRF_BANKS + 1);

  // ------------------------------------------------------------- write decode
  logic [MPRF_BANK_W-1:0] wr_home_bank [MPRF_BANKS];
  logic [MPRF_ROW_W-1:0]  wr_row_addr  [MPRF_BANKS];
  logic                   wr_applied   [MPRF_BANKS];

  // -------------------------------------------------------------- read decode
  logic [MPRF_BANK_W-1:0] rd_bank   [MPRF_BANKS];
  logic [MPRF_ROW_W-1:0]  rd_row    [MPRF_BANKS];
  logic                   rd_range  [MPRF_BANKS];

  // -------------------------------------------- per-bank read addresses & data
  logic [MPRF_ROW_W-1:0]  bank_rd_row         [MPRF_BANKS];
  logic                   bank_rd_bypass      [MPRF_BANKS];
  logic                   bank_rd_valid_entry [MPRF_BANKS];
  logic [EFF_GEN_W-1:0]   bank_rd_gen         [MPRF_BANKS];
  logic [MPRF_XLEN-1:0]   bank_rd_data        [MPRF_BANKS];

  logic [MPRF_ROW_W-1:0]  bank_rd2_row         [MPRF_BANKS];
  logic                   bank_rd2_bypass      [MPRF_BANKS];
  logic                   bank_rd2_valid_entry [MPRF_BANKS];
  logic [EFF_GEN_W-1:0]   bank_rd2_gen         [MPRF_BANKS];
  logic [MPRF_XLEN-1:0]   bank_rd2_data        [MPRF_BANKS];

  // --------------------------------------------------------- counter deltas
  logic [MPRF_BANKS-1:0] wr_applied_vec;
  logic [MPRF_CNT_W-1:0] wr_hits;
  logic [MPRF_CNT_W-1:0] rd_grants;
  logic [MPRF_CNT_W-1:0] rd_refusals;
  logic [MPRF_CNT_W-1:0] mismatch_hits;
  logic [MPRF_CNT_W-1:0] invalid_hits;
  logic                  busy_f;

  // ------------------------------------------------------------ the counters
  logic [31:0] wr_ctr_q;
  logic [31:0] rd_ctr_q;
  logic [31:0] conflict_ctr_q;
  logic [31:0] mismatch_ctr_q;
  logic [31:0] invalid_ctr_q;

  // ------------------------------------------------------------------ decode
  // Power-of-two bank counts decode via bit-slices/shifts (zero $mod/$div);
  // non-power-of-two bank counts keep exact modulo/quotient semantics.
  function automatic logic [MPRF_BANK_W-1:0] bank_of(input logic [MPRF_TAG_W-1:0] tag);
    if (MPRF_BANKS == 1) begin
      bank_of = '0;
    end else if (MPRF_BANKS_POW2) begin
      bank_of = tag[MPRF_BANK_W-1:0];
    end else begin
      bank_of = MPRF_BANK_W'(int'(tag) % MPRF_BANKS);
    end
  endfunction

  function automatic logic [MPRF_ROW_W-1:0] row_of(input logic [MPRF_TAG_W-1:0] tag);
`ifdef MOSAIC_PRF_MUTANT_SLICE_ROW
    int unsigned t;
    t      = int'(tag);
    row_of = MPRF_ROW_W'((t & ((1 << MPRF_ROW_W) - 1)) % MPRF_ROWS);
`else
    if (MPRF_BANKS == 1) begin
      row_of = MPRF_ROW_W'(tag);
    end else if (MPRF_BANKS_POW2) begin
      row_of = MPRF_ROW_W'(tag >> MPRF_BANK_W);
    end else begin
      row_of = MPRF_ROW_W'(int'(tag) / MPRF_BANKS);
    end
`endif
  endfunction

  function automatic logic in_range(input logic [MPRF_TAG_W-1:0] tag);
    in_range = ({1'b0, tag} < (MPRF_TAG_W + 1)'(MPRF_ENTRIES));
  endfunction

  // Balanced popcount tree over MPRF_BANKS 1-bit flags (depth O(log2(BANKS))).
  function automatic logic [MPRF_CNT_W-1:0] popcount_banks(input logic [MPRF_BANKS-1:0] bits);
    logic [MPRF_CNT_W-1:0] lvl [MPRF_BANKS];
    for (int i = 0; i < MPRF_BANKS; i++) begin
      lvl[i] = MPRF_CNT_W'(bits[i]);
    end
    for (int step = 0; step < MPRF_BANK_W; step++) begin
      for (int i = 0; i < MPRF_BANKS; i++) begin
        if (((i & ((1 << (step + 1)) - 1)) == 0) && ((i + (1 << step)) < MPRF_BANKS)) begin
          lvl[i] = lvl[i] + lvl[i + (1 << step)];
        end
      end
    end
    return lvl[0];
  endfunction

  // Balanced OR-reduction over MPRF_BANKS one-hot masked row addresses.
  function automatic logic [MPRF_ROW_W-1:0] or_reduce_rows(
      input logic [MPRF_BANKS*MPRF_ROW_W-1:0] rows_flat
  );
    logic [MPRF_ROW_W-1:0] lvl [MPRF_BANKS];
    for (int i = 0; i < MPRF_BANKS; i++) begin
      lvl[i] = rows_flat[i*MPRF_ROW_W +: MPRF_ROW_W];
    end
    for (int step = 0; step < MPRF_BANK_W; step++) begin
      for (int i = 0; i < MPRF_BANKS; i++) begin
        if (((i & ((1 << (step + 1)) - 1)) == 0) && ((i + (1 << step)) < MPRF_BANKS)) begin
          lvl[i] = lvl[i] | lvl[i + (1 << step)];
        end
      end
    end
    return lvl[0];
  endfunction

  // ---------------------------------------------------------- write admission
  always_comb begin : comb_wr_decode
    for (int b = 0; b < MPRF_BANKS; b++) begin
      wr_home_bank[b] = bank_of(wr_tag_i[b*MPRF_TAG_W +: MPRF_TAG_W]);
      wr_row_addr[b]  = row_of(wr_tag_i[b*MPRF_TAG_W +: MPRF_TAG_W]);
      wr_applied[b]   = wr_en_i[b]
                     && wr_gen_valid_i[b]
                     && (wr_home_bank[b] == MPRF_BANK_W'(b))
                     && in_range(wr_tag_i[b*MPRF_TAG_W +: MPRF_TAG_W]);
`ifdef MOSAIC_PRF_MUTANT_DROP_BANK0_WRITE
      if (b == 0) wr_applied[b] = 1'b0;
`endif
    end
  end

  // ----------------------------------------------------------- read decoding
  always_comb begin : comb_rd_decode
    for (int s = 0; s < MPRF_BANKS; s++) begin
      rd_bank[s]  = bank_of(rd_tag_i[s*MPRF_TAG_W +: MPRF_TAG_W]);
      rd_row[s]   = row_of(rd_tag_i[s*MPRF_TAG_W +: MPRF_TAG_W]);
      rd_range[s] = in_range(rd_tag_i[s*MPRF_TAG_W +: MPRF_TAG_W]);
    end
  end

  // ---------------------------------------- per-bank 1D storage & local reads
  // Each bank owns its own 1D data & generation arrays with no bulk reset so
  // Yosys infers clean 1R1W/2R1W $mem_v2 banks instead of a monolithic 2D array.
  for (genvar b = 0; b < MPRF_BANKS; b++) begin : g_bank
    logic [MPRF_ROWS-1:0]  bank_valid_q;
    logic [EFF_GEN_W-1:0]  bank_gen_q  [MPRF_ROWS];
    logic [MPRF_XLEN-1:0]  bank_data_q [MPRF_ROWS];
    logic                  bank_icg_en_c;
    logic                  clk_bank_g;

    assign bank_icg_en_c = rst_i || wr_applied[b];

    if (ICG_EN) begin : g_bank_icg
      mosaic_icg i_icg_bank (
          .clk_i     (clk_i),
          .en_i      (bank_icg_en_c),
          .test_en_i (1'b0),
          .gclk_o    (clk_bank_g)
      );
    end else begin : g_no_bank_icg
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_bank_icg_en;
      assign unused_bank_icg_en = bank_icg_en_c;
      /* verilator lint_on UNUSEDSIGNAL */
      assign clk_bank_g = clk_i;
    end

    always_ff @(posedge clk_bank_g) begin : ff_bank_valid
      if (rst_i) begin
        bank_valid_q <= '0;
      end else if (wr_applied[b]) begin
        bank_valid_q[wr_row_addr[b]] <= 1'b1;
      end
    end

    always_ff @(posedge clk_bank_g) begin : ff_bank_storage
      if (!rst_i && wr_applied[b]) begin
        bank_gen_q[wr_row_addr[b]]  <= wr_gen_i[b*MPRF_GEN_W +: EFF_GEN_W];
        bank_data_q[wr_row_addr[b]] <= wr_data_i[b*MPRF_XLEN +: MPRF_XLEN];
      end
    end

    // Port 1 bank-local read + write-through bypass (performed once per bank).
    always_comb begin : comb_bank_rd1
`ifdef MOSAIC_PRF_MUTANT_NO_WRITE_THROUGH
      bank_rd_bypass[b] = 1'b0;
`else
      bank_rd_bypass[b] = wr_applied[b] && (wr_row_addr[b] == bank_rd_row[b]);
`endif
      bank_rd_valid_entry[b] = bank_rd_bypass[b] || bank_valid_q[bank_rd_row[b]];
      bank_rd_gen[b]         = bank_rd_bypass[b]
                             ? wr_gen_i[b*MPRF_GEN_W +: EFF_GEN_W]
                             : bank_gen_q[bank_rd_row[b]];
      bank_rd_data[b]        = bank_rd_bypass[b]
                             ? wr_data_i[b*MPRF_XLEN +: MPRF_XLEN]
                             : bank_data_q[bank_rd_row[b]];
    end

    // Optional Port 2 bank-local read + write-through bypass.
    if (DUAL_RD) begin : g_rd2
      always_comb begin : comb_bank_rd2
`ifdef MOSAIC_PRF_MUTANT_NO_WRITE_THROUGH
        bank_rd2_bypass[b] = 1'b0;
`else
        bank_rd2_bypass[b] = wr_applied[b] && (wr_row_addr[b] == bank_rd2_row[b]);
`endif
        bank_rd2_valid_entry[b] = bank_rd2_bypass[b] || bank_valid_q[bank_rd2_row[b]];
        bank_rd2_gen[b]         = bank_rd2_bypass[b]
                                ? wr_gen_i[b*MPRF_GEN_W +: EFF_GEN_W]
                                : bank_gen_q[bank_rd2_row[b]];
        bank_rd2_data[b]        = bank_rd2_bypass[b]
                                ? wr_data_i[b*MPRF_XLEN +: MPRF_XLEN]
                                : bank_data_q[bank_rd2_row[b]];
      end
    end else begin : g_no_rd2
      assign bank_rd2_bypass[b]      = 1'b0;
      assign bank_rd2_valid_entry[b] = 1'b0;
      assign bank_rd2_gen[b]         = '0;
      assign bank_rd2_data[b]        = '0;
    end
  end

`ifndef SYNTHESIS
  // Whole-storage hierarchical observation aliases for sim/tb/unit_sv/mosaic_prf_tb.sv
  // (`u_prf.valid_q[gb][gr]`, `u_prf.gen_q[gb][gr]`, `u_prf.data_q[gb][gr]`).
  // Excluded under SYNTHESIS (defined automatically by Yosys read_slang) so
  // synthesis sees only the 1D per-bank arrays above.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [MPRF_ROWS-1:0]  valid_q [MPRF_BANKS];
  logic [MPRF_GEN_W-1:0] gen_q   [MPRF_BANKS][MPRF_ROWS];
  logic [MPRF_XLEN-1:0]  data_q  [MPRF_BANKS][MPRF_ROWS];
  /* verilator lint_on UNUSEDSIGNAL */

  for (genvar db = 0; db < MPRF_BANKS; db++) begin : g_dbg_bank
    assign valid_q[db] = g_bank[db].bank_valid_q;
    for (genvar dr = 0; dr < MPRF_ROWS; dr++) begin : g_dbg_row
      assign gen_q[db][dr]  = MPRF_GEN_W'(g_bank[db].bank_gen_q[dr]);
      assign data_q[db][dr] = g_bank[db].bank_data_q[dr];
    end
  end
`endif

  // Tie off unused upper generation bits cleanly when GEN_STORED_W < MPRF_GEN_W.
  if (EFF_GEN_W < MPRF_GEN_W) begin : g_unused_gen_hi
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_gen_hi;
    /* verilator lint_on UNUSEDSIGNAL */
    assign unused_gen_hi = &{1'b0, wr_gen_i, rd_gen_i, rd2_gen_i};
  end

  // ---------------------------------------------- Port 1 arbitration & muxing
  if (BANK_LOCAL_RD) begin : g_rd1_local
    always_comb begin : comb_rd1_arb_local
      for (int s = 0; s < MPRF_BANKS; s++) begin
        rd_ready_o[s]  = rd_valid_i[s] && (rd_bank[s] == MPRF_BANK_W'(s));
        bank_rd_row[s] = rd_range[s] ? rd_row[s] : '0;
      end
    end

    always_comb begin : comb_rd1_rsp_local
      logic hit;
      for (int s = 0; s < MPRF_BANKS; s++) begin
        hit                                   = rd_ready_o[s] && rd_range[s] && bank_rd_valid_entry[s];
        rsp_valid_o[s]                        = rd_ready_o[s];
        rsp_tag_o[s*MPRF_TAG_W +: MPRF_TAG_W] = rd_tag_i[s*MPRF_TAG_W +: MPRF_TAG_W];
        rsp_data_o[s*MPRF_XLEN +: MPRF_XLEN]  = hit ? bank_rd_data[s] : '0;
`ifdef MOSAIC_PRF_MUTANT_IGNORE_STORED_GEN
        rsp_gen_o[s*MPRF_GEN_W +: MPRF_GEN_W] = hit
                                              ? (bank_rd_bypass[s]
                                                 ? MPRF_GEN_W'(bank_rd_gen[s])
                                                 : rd_gen_i[s*MPRF_GEN_W +: MPRF_GEN_W])
                                              : '0;
        rsp_gen_mismatch_o[s]                 = 1'b0;
`else
        rsp_gen_o[s*MPRF_GEN_W +: MPRF_GEN_W] = hit ? MPRF_GEN_W'(bank_rd_gen[s]) : '0;
        rsp_gen_mismatch_o[s]                 =
            hit && (bank_rd_gen[s] != rd_gen_i[s*MPRF_GEN_W +: EFF_GEN_W]);
`endif
`ifdef MOSAIC_PRF_MUTANT_NEVER_WRITTEN_VALID
        rsp_never_written_o[s]                = 1'b0;
`else
        rsp_never_written_o[s]                = rd_ready_o[s] && !hit;
`endif
      end
    end
  end else begin : g_rd1_xbar
    // Parallel O(1)-depth bank arbitration: checking `rd_valid_i[p]` for p < s
    // is logically identical to checking `rd_ready_o[p]` (the earliest valid
    // demand to a bank always wins), breaking the O(MPRF_BANKS) serial chain.
    always_comb begin : comb_rd1_arb_xbar
      logic [MPRF_BANKS-1:0] earlier_match;
      logic                  slot_conflict;
      for (int s = 0; s < MPRF_BANKS; s++) begin
        earlier_match = '0;
        for (int p = 0; p < s; p++) begin
          earlier_match[p] = rd_valid_i[p] && (rd_bank[p] == rd_bank[s]);
        end
        slot_conflict = |earlier_match;
`ifdef MOSAIC_PRF_MUTANT_NO_BANK_CONFLICT
        slot_conflict = 1'b0;
`endif
        rd_ready_o[s] = rd_valid_i[s] && !slot_conflict;
      end

      for (int b = 0; b < MPRF_BANKS; b++) begin
`ifdef MOSAIC_PRF_MUTANT_NO_BANK_CONFLICT
        bank_rd_row[b] = '0;
        for (int s = MPRF_BANKS - 1; s >= 0; s--) begin
          if (rd_valid_i[s] && rd_range[s] && (rd_bank[s] == MPRF_BANK_W'(b))) begin
            bank_rd_row[b] = rd_row[s];
          end
        end
`else
        logic [MPRF_BANKS*MPRF_ROW_W-1:0] cand_flat;
        cand_flat = '0;
        for (int s = 0; s < MPRF_BANKS; s++) begin
          if (rd_ready_o[s] && rd_range[s] && (rd_bank[s] == MPRF_BANK_W'(b))) begin
            cand_flat[s*MPRF_ROW_W +: MPRF_ROW_W] = rd_row[s];
          end
        end
        bank_rd_row[b] = or_reduce_rows(cand_flat);
`endif
      end
    end

    always_comb begin : comb_rd1_rsp_xbar
      logic [MPRF_BANK_W-1:0] sb;
      logic                   hit;
      for (int s = 0; s < MPRF_BANKS; s++) begin
        sb                                    = rd_bank[s];
        hit                                   = rd_ready_o[s] && rd_range[s] && bank_rd_valid_entry[sb];
        rsp_valid_o[s]                        = rd_ready_o[s];
        rsp_tag_o[s*MPRF_TAG_W +: MPRF_TAG_W] = rd_tag_i[s*MPRF_TAG_W +: MPRF_TAG_W];
        rsp_data_o[s*MPRF_XLEN +: MPRF_XLEN]  = hit ? bank_rd_data[sb] : '0;
`ifdef MOSAIC_PRF_MUTANT_IGNORE_STORED_GEN
        rsp_gen_o[s*MPRF_GEN_W +: MPRF_GEN_W] = hit
                                              ? (bank_rd_bypass[sb]
                                                 ? MPRF_GEN_W'(bank_rd_gen[sb])
                                                 : rd_gen_i[s*MPRF_GEN_W +: MPRF_GEN_W])
                                              : '0;
        rsp_gen_mismatch_o[s]                 = 1'b0;
`else
        rsp_gen_o[s*MPRF_GEN_W +: MPRF_GEN_W] = hit ? MPRF_GEN_W'(bank_rd_gen[sb]) : '0;
        rsp_gen_mismatch_o[s]                 =
            hit && (bank_rd_gen[sb] != rd_gen_i[s*MPRF_GEN_W +: EFF_GEN_W]);
`endif
`ifdef MOSAIC_PRF_MUTANT_NEVER_WRITTEN_VALID
        rsp_never_written_o[s]                = 1'b0;
`else
        rsp_never_written_o[s]                = rd_ready_o[s] && !hit;
`endif
      end
    end
  end

  // ---------------------------------------------- Port 2 arbitration & muxing
  if (!DUAL_RD) begin : g_rd2_disabled
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_rd2;
    /* verilator lint_on UNUSEDSIGNAL */
    always_comb begin : comb_rd2_disabled
      unused_rd2 = &{1'b0, rd2_valid_i, rd2_tag_i, rd2_gen_i};
      for (int b = 0; b < MPRF_BANKS; b++) begin
        bank_rd2_row[b] = '0;
        unused_rd2      = unused_rd2
                        ^ &{1'b0, bank_rd2_row[b], bank_rd2_bypass[b],
                            bank_rd2_valid_entry[b], bank_rd2_gen[b], bank_rd2_data[b]};
      end
      rd2_ready_o          = '0;
      rsp2_valid_o         = '0;
      rsp2_tag_o           = '0;
      rsp2_gen_o           = '0;
      rsp2_data_o          = '0;
      rsp2_gen_mismatch_o  = '0;
      rsp2_never_written_o = '0;
    end
  end else begin : g_rd2_enabled
    logic [MPRF_BANK_W-1:0] rd2_bank  [MPRF_BANKS];
    logic [MPRF_ROW_W-1:0]  rd2_row   [MPRF_BANKS];
    logic                   rd2_range [MPRF_BANKS];

    always_comb begin : comb_rd2_decode
      for (int s = 0; s < MPRF_BANKS; s++) begin
        rd2_bank[s]  = bank_of(rd2_tag_i[s*MPRF_TAG_W +: MPRF_TAG_W]);
        rd2_row[s]   = row_of(rd2_tag_i[s*MPRF_TAG_W +: MPRF_TAG_W]);
        rd2_range[s] = in_range(rd2_tag_i[s*MPRF_TAG_W +: MPRF_TAG_W]);
      end
    end

    if (BANK_LOCAL_RD) begin : g_rd2_local
      always_comb begin : comb_rd2_arb_local
        for (int s = 0; s < MPRF_BANKS; s++) begin
          rd2_ready_o[s]  = rd2_valid_i[s] && (rd2_bank[s] == MPRF_BANK_W'(s));
          bank_rd2_row[s] = rd2_range[s] ? rd2_row[s] : '0;
        end
      end

      always_comb begin : comb_rd2_rsp_local
        logic hit2;
        for (int s = 0; s < MPRF_BANKS; s++) begin
          hit2                                   = rd2_ready_o[s] && rd2_range[s] && bank_rd2_valid_entry[s];
          rsp2_valid_o[s]                        = rd2_ready_o[s];
          rsp2_tag_o[s*MPRF_TAG_W +: MPRF_TAG_W] = rd2_tag_i[s*MPRF_TAG_W +: MPRF_TAG_W];
          rsp2_data_o[s*MPRF_XLEN +: MPRF_XLEN]  = hit2 ? bank_rd2_data[s] : '0;
`ifdef MOSAIC_PRF_MUTANT_IGNORE_STORED_GEN
          rsp2_gen_o[s*MPRF_GEN_W +: MPRF_GEN_W] = hit2
                                                 ? (bank_rd2_bypass[s]
                                                    ? MPRF_GEN_W'(bank_rd2_gen[s])
                                                    : rd2_gen_i[s*MPRF_GEN_W +: MPRF_GEN_W])
                                                 : '0;
          rsp2_gen_mismatch_o[s]                 = 1'b0;
`else
          rsp2_gen_o[s*MPRF_GEN_W +: MPRF_GEN_W] = hit2 ? MPRF_GEN_W'(bank_rd2_gen[s]) : '0;
          rsp2_gen_mismatch_o[s]                 =
              hit2 && (bank_rd2_gen[s] != rd2_gen_i[s*MPRF_GEN_W +: EFF_GEN_W]);
`endif
`ifdef MOSAIC_PRF_MUTANT_NEVER_WRITTEN_VALID
          rsp2_never_written_o[s]                = 1'b0;
`else
          rsp2_never_written_o[s]                = rd2_ready_o[s] && !hit2;
`endif
        end
      end
    end else begin : g_rd2_xbar
      always_comb begin : comb_rd2_arb_xbar
        logic [MPRF_BANKS-1:0] earlier_match2;
        logic                  slot_conflict2;
        for (int s = 0; s < MPRF_BANKS; s++) begin
          earlier_match2 = '0;
          for (int p = 0; p < s; p++) begin
            earlier_match2[p] = rd2_valid_i[p] && (rd2_bank[p] == rd2_bank[s]);
          end
          slot_conflict2 = |earlier_match2;
          rd2_ready_o[s] = rd2_valid_i[s] && !slot_conflict2;
        end

        for (int b = 0; b < MPRF_BANKS; b++) begin
          logic [MPRF_BANKS*MPRF_ROW_W-1:0] cand2_flat;
          cand2_flat = '0;
          for (int s = 0; s < MPRF_BANKS; s++) begin
            if (rd2_ready_o[s] && rd2_range[s] && (rd2_bank[s] == MPRF_BANK_W'(b))) begin
              cand2_flat[s*MPRF_ROW_W +: MPRF_ROW_W] = rd2_row[s];
            end
          end
          bank_rd2_row[b] = or_reduce_rows(cand2_flat);
        end
      end

      always_comb begin : comb_rd2_rsp_xbar
        logic [MPRF_BANK_W-1:0] sb2;
        logic                   hit2;
        for (int s = 0; s < MPRF_BANKS; s++) begin
          sb2                                    = rd2_bank[s];
          hit2                                   = rd2_ready_o[s] && rd2_range[s] && bank_rd2_valid_entry[sb2];
          rsp2_valid_o[s]                        = rd2_ready_o[s];
          rsp2_tag_o[s*MPRF_TAG_W +: MPRF_TAG_W] = rd2_tag_i[s*MPRF_TAG_W +: MPRF_TAG_W];
          rsp2_data_o[s*MPRF_XLEN +: MPRF_XLEN]  = hit2 ? bank_rd2_data[sb2] : '0;
`ifdef MOSAIC_PRF_MUTANT_IGNORE_STORED_GEN
          rsp2_gen_o[s*MPRF_GEN_W +: MPRF_GEN_W] = hit2
                                                 ? (bank_rd2_bypass[sb2]
                                                    ? MPRF_GEN_W'(bank_rd2_gen[sb2])
                                                    : rd2_gen_i[s*MPRF_GEN_W +: MPRF_GEN_W])
                                                 : '0;
          rsp2_gen_mismatch_o[s]                 = 1'b0;
`else
          rsp2_gen_o[s*MPRF_GEN_W +: MPRF_GEN_W] = hit2 ? MPRF_GEN_W'(bank_rd2_gen[sb2]) : '0;
          rsp2_gen_mismatch_o[s]                 =
              hit2 && (bank_rd2_gen[sb2] != rd2_gen_i[s*MPRF_GEN_W +: EFF_GEN_W]);
`endif
`ifdef MOSAIC_PRF_MUTANT_NEVER_WRITTEN_VALID
          rsp2_never_written_o[s]                = 1'b0;
`else
          rsp2_never_written_o[s]                = rd2_ready_o[s] && !hit2;
`endif
        end
      end
    end
  end

  // ------------------------------------------------------------ the counters
  always_comb begin : comb_counters
    for (int b = 0; b < MPRF_BANKS; b++) begin
      wr_applied_vec[b] = wr_applied[b];
    end
    wr_hits       = popcount_banks(wr_applied_vec);
    rd_grants     = popcount_banks(rd_ready_o);
    rd_refusals   = popcount_banks(rd_valid_i & ~rd_ready_o);
    mismatch_hits = popcount_banks(rsp_gen_mismatch_o);
    invalid_hits  = popcount_banks(rsp_never_written_o);
    busy_f        = |(rd_valid_i & ~rd_ready_o);
  end

  always_ff @(posedge clk_i) begin : ff_counters
    if (rst_i) begin
      wr_ctr_q       <= 32'd0;
      rd_ctr_q       <= 32'd0;
      conflict_ctr_q <= 32'd0;
      mismatch_ctr_q <= 32'd0;
      invalid_ctr_q  <= 32'd0;
    end else begin
      wr_ctr_q       <= wr_ctr_q       + 32'(wr_hits);
      rd_ctr_q       <= rd_ctr_q       + 32'(rd_grants);
      conflict_ctr_q <= conflict_ctr_q + 32'(rd_refusals);
      mismatch_ctr_q <= mismatch_ctr_q + 32'(mismatch_hits);
      invalid_ctr_q  <= invalid_ctr_q  + 32'(invalid_hits);
    end
  end

  assign o_wr_ctr       = wr_ctr_q;
  assign o_rd_ctr       = rd_ctr_q;
  assign o_conflict_ctr = conflict_ctr_q;
  assign o_mismatch_ctr = mismatch_ctr_q;
  assign o_invalid_ctr  = invalid_ctr_q;
  assign o_busy         = busy_f;

endmodule : mosaic_prf

`resetall
`default_nettype wire
