// ============================================================================
// mosaic_macro_desc -- the per-macro retire descriptor store (work package I-023).
//
// ------------------------------------------------------------------- why
//
// The retire payload `mosaic_retire` needs is not all in the ROB. The ROB holds
// the *identity* of a macro (its slot generation and its physical destination
// tag), its PC, how many children it has and which have completed -- and
// nothing else. It deliberately does not hold the architectural destination
// `rd`, the `reg_write` bit, or the memory/CSR class flags, because those are
// retire-time facts and the ROB is a delivered, verified package (I-016) whose
// slot has been compared field by field against an independent shadow in
// CASE=rob.out_of_order_children.
//
// Widening the ROB's slot for four retire-only fields would re-open that case:
// every field of the shadow, every sweep of the observation port, and the
// documented width contract would all have to be re-derived, for a functional
// gain of zero -- the ROB would hold the same information, one array further
// from the consumer that needs it. So the retire-only fields live here, keyed by
// the ROB index the allocation already returns, and the ROB is untouched.
//
// The array also carries the physical generation of the destination, because
// the ROB stores only the 7-bit tag and the PRF's identity is (tag, generation):
// without the generation the retire payload could not be read back from the
// durable value stash, which is keyed by ROB index.
//
// --------------------------------------------------------- stale reads
//
// A read of an entry that no live macro owns is impossible to mistake for a
// live one, and it is the ROB that makes it so: all read lanes are indexed by
// the ROB's own head indices, and the top only assembles a
// payload for a lane whose head is valid. Every allocation writes its
// descriptor in the same cycle it allocates the ROB entry, so a live ROB head
// always has a written descriptor. The array itself is deliberately **not
// reset** -- it is DEPTH x WIDTH of storage and the project rule
// (rtl/common/mosaic_ram.sv) puts validity in control bits outside it.
//
// `live` is that validity: set by the allocation write and cleared by the
// retire acknowledgement. It is not a second opinion about ROB occupancy -- this
// store never gates the retire decision (the ROB's own validity does) -- it is
// the pairing counter `o_live_ctr`: allocations and retire-clears must be equal
// and opposite, and a mismatch is the first sign of a retire path losing or
// double-counting an entry.
//
// ------------------------------------------------------------------- ports
//
// Independent allocation-write and retire-read/clear lane counts. The clear
// lanes are separate from the writes so a same-cycle clear and write to one
// index has a single, stated order: the write wins, because the write is the
// new macro and the clear is the old one.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */

localparam int unsigned MD_ENTRIES = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
localparam int unsigned MD_IDX_W   = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned MD_TAG_W   = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG;
localparam int unsigned MD_GEN_W   = mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN;
localparam int unsigned MD_RD_W    = 5;

module mosaic_macro_desc #(
    parameter int unsigned ALLOC_LANES = mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH,
    parameter int unsigned RET_LANES   = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH
) (
    input  logic                              clk,
    input  logic                              rst,

    // ----------------------------------------------------- allocation writes
    input  logic                             wr_valid    [0:ALLOC_LANES-1],
    input  logic [MD_IDX_W-1:0]               wr_index    [0:ALLOC_LANES-1],
    input  logic [MD_TAG_W-1:0]               wr_tag      [0:ALLOC_LANES-1],
    input  logic [MD_GEN_W-1:0]               wr_gen      [0:ALLOC_LANES-1],
    input  logic [MD_RD_W-1:0]                wr_rd       [0:ALLOC_LANES-1],
    input  logic                             wr_reg_we   [0:ALLOC_LANES-1],
    input  logic                             wr_is_store [0:ALLOC_LANES-1],
    // Core classifies branch, memory, system, vector and illegal macros.
    input  logic                             wr_special  [0:ALLOC_LANES-1],
    // The retiring instruction's own length and bits feed the event stream.
    input  logic [2:0]                        wr_len      [0:ALLOC_LANES-1],
    input  logic [31:0]                       wr_insn     [0:ALLOC_LANES-1],

    // ---------------------------------------------------------- retire reads
    input  logic [MD_IDX_W-1:0]               rd_index    [0:RET_LANES-1],
    output logic                             rd_valid    [0:RET_LANES-1],
    output logic [MD_TAG_W-1:0]               rd_tag      [0:RET_LANES-1],
    output logic [MD_GEN_W-1:0]               rd_gen      [0:RET_LANES-1],
    output logic [MD_RD_W-1:0]                rd_rd       [0:RET_LANES-1],
    output logic                             rd_reg_we   [0:RET_LANES-1],
    output logic                             rd_is_store [0:RET_LANES-1],
    output logic                             rd_special  [0:RET_LANES-1],
    output logic [2:0]                        rd_len      [0:RET_LANES-1],
    output logic [31:0]                       rd_insn     [0:RET_LANES-1],

    // --------------------------------------------------------- retire clears
    input  logic                             clr_valid   [0:RET_LANES-1],
    input  logic [MD_IDX_W-1:0]               clr_index   [0:RET_LANES-1],

    // ------------------------------------------------------------- counters
    output logic [31:0]                       o_write_ctr,
    output logic [31:0]                       o_clear_ctr,
    output logic [31:0]                       o_live_ctr
);

  // ------------------------------------------------------------------ storage
  // Descriptor data is not reset; `live` is.
  logic [MD_TAG_W-1:0]   tag_q     [0:MD_ENTRIES-1];
  logic [MD_GEN_W-1:0]   gen_q     [0:MD_ENTRIES-1];
  logic [MD_RD_W-1:0]    rd_q      [0:MD_ENTRIES-1];
  logic                  reg_we_q  [0:MD_ENTRIES-1];
  logic                  store_q   [0:MD_ENTRIES-1];
  logic                  special_q [0:MD_ENTRIES-1];
  logic [2:0]            len_q     [0:MD_ENTRIES-1];
  logic [31:0]           insn_q    [0:MD_ENTRIES-1];
  logic [MD_ENTRIES-1:0] live_q;

  logic [31:0] write_ctr;
  logic [31:0] clear_ctr;
  logic [31:0] live_ctr;

  // ------------------------------------------------------------------- reads
  // Combinational, gated on the macro's own live bit: a slot nobody has written
  // since reset reports a zeroed descriptor rather than whatever the storage
  // powered up with, so the retire payload assembly is total.
  always_comb begin
    for (int unsigned p = 0; p < RET_LANES; p++) begin
      rd_valid[p]    = live_q[rd_index[p]];
      rd_tag[p]      = rd_valid[p] ? tag_q[rd_index[p]]  : '0;
      rd_gen[p]      = rd_valid[p] ? gen_q[rd_index[p]]  : '0;
      rd_rd[p]       = rd_valid[p] ? rd_q[rd_index[p]]   : '0;
      rd_reg_we[p]   = rd_valid[p] && reg_we_q[rd_index[p]];
      rd_is_store[p] = rd_valid[p] && store_q[rd_index[p]];
      rd_special[p]  = rd_valid[p] && special_q[rd_index[p]];
      rd_len[p]      = rd_valid[p] ? len_q[rd_index[p]]  : '0;
      rd_insn[p]     = rd_valid[p] ? insn_q[rd_index[p]] : '0;
    end
  end

  // ------------------------------------------------------------- next state
  // One whole next-state vector, so a same-cycle write and clear to one index
  // has a single answer (the write wins) instead of two non-blocking
  // assignments racing.
  logic [MD_ENTRIES-1:0] live_d;
  logic [31:0] write_count;
  logic [31:0] clear_count;

  always_comb begin
    live_d = live_q;
    clear_count = 32'd0;
    write_count = 32'd0;
    for (int unsigned p = 0; p < RET_LANES; p++) begin
      if (clr_valid[p]) begin
        live_d[clr_index[p]] = 1'b0;
        clear_count = clear_count + 32'd1;
      end
    end
    // Allocation last: it is the newer statement.
    for (int unsigned p = 0; p < ALLOC_LANES; p++) begin
      if (wr_valid[p]) begin
        live_d[wr_index[p]] = 1'b1;
        write_count = write_count + 32'd1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      live_q    <= {MD_ENTRIES{1'b0}};
      write_ctr <= 32'd0;
      clear_ctr <= 32'd0;
      live_ctr  <= 32'd0;
    end else begin
      live_q <= live_d;

      for (int unsigned p = 0; p < ALLOC_LANES; p++) begin
        if (wr_valid[p]) begin
          tag_q[wr_index[p]]    <= wr_tag[p];
          gen_q[wr_index[p]]    <= wr_gen[p];
          rd_q[wr_index[p]]     <= wr_rd[p];
          reg_we_q[wr_index[p]] <= wr_reg_we[p];
          store_q[wr_index[p]]  <= wr_is_store[p];
          special_q[wr_index[p]] <= wr_special[p];
          len_q[wr_index[p]]    <= wr_len[p];
          insn_q[wr_index[p]]   <= wr_insn[p];
        end
      end

      write_ctr <= write_ctr + write_count;
      clear_ctr <= clear_ctr + clear_count;
      live_ctr  <= live_ctr + write_count - clear_count;
    end
  end

  assign o_write_ctr = write_ctr;
  assign o_clear_ctr = clear_ctr;
  assign o_live_ctr  = live_ctr;

endmodule : mosaic_macro_desc

`default_nettype wire
