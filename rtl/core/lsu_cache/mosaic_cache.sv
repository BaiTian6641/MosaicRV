// ============================================================================
// mosaic_cache -- the non-blocking, set-associative, config-driven L1
//
// This started life as I-042's small *blocking* direct-mapped cache ("accepts
// exactly one CPU request and completes it before it can accept the next one")
// and is now the machine the plan's memory step asks for: the geometry is the
// profile's (`line_bytes`, `sets`, `ways` -- see `caches` in
// config/geometry/<profile>.json, emitted into mosaic_cfg_pkg), and the read
// path is non-blocking, so a request that hits completes while a miss is in
// flight and a second request to a line already outstanding *coalesces* onto
// the entry that is already fetching it instead of issuing a second read.
//
// The same module is both the L1I and the L1D. `READ_ONLY` selects which:
//
//   * READ_ONLY = 0  (L1D)  stores are legal and the write policy below applies;
//   * READ_ONLY = 1  (L1I)  there is no store path through an instruction cache
//                           in the p0 core, and a write request is answered with
//                           a fault and changes nothing.
//
// ------------------------------------------------- what "non-blocking" means
//
// There is one memory-side port and it carries one transaction at a time (that
// is the interface the cache is given; the width adapter and the core's port
// are single-outstanding too). "Non-blocking" therefore does *not* mean several
// refills racing on the wire. It means the CPU side is decoupled from the
// memory side by an outstanding-miss table:
//
//   * a CPU request that HITS is answered from the array in the next cycle and
//     never waits for any miss, even while the table is full;
//   * a CPU request that MISSES a line the table already holds JOINS that
//     entry -- no second memory read, one response per waiter;
//   * a CPU request that misses and finds the table full is not accepted
//     (`cpu_req_ready` low): back-pressure, never a dropped miss.
//
// The rules the table keeps are the ones I-043's `mosaic_mshr` states and its
// case proves, restated for a write-back cache: every waiter is answered
// exactly once, a faulted refill is never installed, and an entry is freed
// exactly when its last waiter has been answered. The conservation identity
// `accepted misses == responses + live waiters` therefore holds by construction.
//
// Every accepted request carries parameterized id/epoch context. A hit saves
// it with the hit response; each coalesced miss waiter saves its own pair,
// including faults. Consumers must use cpu_resp_id_o/cpu_resp_epoch_o, never
// acceptance-order FIFO guesses: a younger hit can answer before an older miss.
// The response is a one-cycle pulse without backpressure; the owning cache
// path reserves one response buffer per accepted request.
//
// The L1I side of the core is served by `mosaic_mshr` directly (the same rules,
// id-tagged, clean read-only storage); this module is the L1D because a data
// cache needs the store/writeback policy below, which a clean read-only table
// cannot carry.
//
// ------------------------------------------------------------- write policy
//
// *** WRITE-BACK, WRITE-ALLOCATE. *** This is a rule, not an emergent
// behaviour, and every clause of it is exercised by CASE=cache.refill_evict_fault:
//
//   1. A store that hits its line merges the byte lanes selected by `wmask`
//      into the line and marks the line dirty. It does NOT go to memory.
//   2. A store that misses allocates an entry (or joins one already fetching
//      the line), is refilled from memory first (write-allocate), then the store
//      bytes are merged and the line is marked dirty before its response.
//   3. A dirty line is written back exactly when it is evicted by a refill that
//      needs its way, or by an explicit flush. A clean line is simply dropped.
//   4. A read-only cache never marks a line dirty; its flush only drops tags.
//
// ------------------------------------------------- cache-block operations
//
// Zicbom/Zicboz (I-093). `cbo_valid`/`cbo_op`/`cbo_addr` offer one cache-block
// operation -- cbo.inval (2'd0), cbo.clean (2'd1), cbo.flush (2'd2),
// cbo.zero (2'd3) -- and `cbo_done` pulses once when it has been performed.
// `cbo_ready` requires the cache to be quiescent, so an operation never races a
// refill. The block is the one that *contains* the address: the offset bits are
// not compared, so an unaligned address names the same block its aligned
// neighbour would, and a block (64 B) never crosses a 4 KiB page, so a
// page-boundary address names the block inside its own page. The semantics and
// the mutants are documented at the port.
//
// ------------------------------------------------- valid bits vs. data RAM
//
// `rst` clears exactly `valid`, `dirty`, the victim pointers, the miss table and
// the trace pulses. It does NOT touch `data_mem` or `tag_mem`. Validity is
// tracked outside the arrays, so a `SETS x WAYS x (LINE_BYTES*8)` reset -- which
// would turn an inferrable block RAM into reset flops -- is neither needed nor
// present. After a reset every line reads back invalid, and the contents of
// `data_mem` are never observed until a refill has installed the line.
//
// -------------------------------------------------------- refill error handling
//
// The memory port can fail a refill (`mem_resp_fault`). On a failed refill the
// entry is marked faulted, the line is NOT installed, and every waiter on that
// entry is answered with `cpu_resp_fault` (no data). A subsequent request to
// the line therefore misses again and tries the refill afresh.
//
// -------------------------------------------------------------- traceability
//
//   ev_hit        a CPU request completed out of the cache;
//   ev_miss       a CPU request did not find its line (coalesced or not);
//   ev_coalesce   a miss joined an entry already fetching the same line;
//   ev_refill     a line was successfully fetched and installed;
//   ev_writeback  a dirty line was written back on eviction/flush;
//   ev_fault      a refill faulted.
//
// A line is only ever installed (`ev_refill`) after a *successful* refill, and
// `ev_writeback` only ever carries the line the cache held.
//
// ------------------------------------------------------------- memory port
//
// One request/response channel for whole lines:
//
//   * request: `mem_req_valid` / `mem_req_we` / `mem_req_addr` (line aligned) /
//     `mem_req_wdata`; accepted on an edge where `mem_req_valid && mem_req_ready`.
//     A writeback is complete when accepted. A read's data arrives later as
//     `mem_resp_valid` with `mem_resp_rdata` / `mem_resp_fault`. Reads are
//     issued one at a time: a new refill is not offered while a response is
//     still outstanding, which is what the single-outstanding port requires.
//   * `mem_req_ready` may be low for an unbounded number of cycles; the entry
//     holds its request until it is accepted.
//
// ------------------------------------------------------------------ mutants
//
// -DMOSAIC_CACHE_MUTANT_* selects a deliberately broken variant used to prove
// the tests detect the corresponding bug. The shipping build defines none of
// them. See results/reports/memory-subsystem-scale.md for the control table.
// ============================================================================

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*o_st_wr_all*"
`verilog
`endif

`default_nettype none
`resetall

module mosaic_cache #(
  parameter int  CPU_DATA_WIDTH = 64,     // bits per CPU access (a word)
  parameter int  LINE_BYTES     = 32,     // bytes per cache line, power of two
  parameter int  SETS           = 8,      // number of sets
  parameter int  WAYS           = 1,      // associativity (1 = direct-mapped)
  parameter int  ADDR_WIDTH     = 32,     // physical address width
  parameter bit  READ_ONLY      = 1'b0,   // 1 = instruction cache
  parameter int  MSHR_ENTRIES   = 4,      // outstanding-miss (MSHR) entries
  parameter int  ID_WIDTH      = 1,
  parameter int  EPOCH_WIDTH   = 1,
  // Wave 10D-3: default-off 2-bank (pa[OFFSET_BITS]) non-blocking L1D
  parameter bit  NB_MSHR_EN    = 1'b0,
  parameter bit  DUAL_BANK_EN  = 1'b0,
  // Track B1: default-off ICsprout55 55nm hard-SRAM macro binding
  parameter bit  USE_ICS55_HARD_SRAM = 1'b0,
  parameter bit  USE_ICS55_TAG_SRAM  = USE_ICS55_HARD_SRAM,
  // Derived, and therefore not overridable.
  localparam int CPU_BYTES     = CPU_DATA_WIDTH / 8,
  localparam int LINE_BITS     = LINE_BYTES * 8,
  localparam int OFFSET_BITS   = $clog2(LINE_BYTES),
  localparam int INDEX_BITS    = $clog2(SETS),
  localparam int WAY_BITS      = (WAYS > 1) ? $clog2(WAYS) : 1,
  localparam int TAG_WIDTH     = ADDR_WIDTH - OFFSET_BITS - INDEX_BITS,
  localparam int WORD_BITS     = $clog2(CPU_BYTES),
  localparam int WORD_IDX_BITS = OFFSET_BITS - WORD_BITS,
  localparam int WORDS_PER_LINE = LINE_BYTES / CPU_BYTES,
  localparam int ENT_IDX_BITS  = (MSHR_ENTRIES > 1) ? $clog2(MSHR_ENTRIES) : 1,
  localparam int ENT_CNT_BITS  = $clog2(MSHR_ENTRIES + 1),
  // Waiter slots per entry, rounded up to a power of two so the small FIFO's
  // head/tail arithmetic is a mask rather than a divider. At least two, so a
  // line can always be asked for by more than one request.
  localparam int W             = 1 << $clog2(MSHR_ENTRIES + 1),
  localparam int WIDX_BITS     = (W > 1) ? $clog2(W) : 1,
  localparam int WCNT_BITS     = $clog2(W + 1)
) (
  input  logic                        clk,
  input  logic                        rst,

  // ------------------------------------------------------------ CPU request
  // `cpu_req_addr` is a byte address, but this port is word-granular: the byte
  // lane is carried by `cpu_req_wmask`, and the cache stores whole words. The
  // low log2(CPU_BYTES) address bits are therefore deliberately not decoded --
  // an aligned access has them zero, and a misaligned one is the LSU's fault,
  // not the cache's.
  input  logic                        cpu_req_valid,
  input  logic                        cpu_req_we,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [ADDR_WIDTH-1:0]       cpu_req_addr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [CPU_DATA_WIDTH-1:0]   cpu_req_wdata,
  input  logic [CPU_BYTES-1:0]        cpu_req_wmask,
  input  logic [ID_WIDTH-1:0]         cpu_req_id_i,
  input  logic [EPOCH_WIDTH-1:0]      cpu_req_epoch_i,
  output logic                        cpu_req_ready,
  output logic                        cpu_resp_valid,
  output logic [CPU_DATA_WIDTH-1:0]   cpu_resp_rdata,
  output logic                        cpu_resp_fault,
  output logic [ID_WIDTH-1:0]         cpu_resp_id_o,
  output logic [EPOCH_WIDTH-1:0]      cpu_resp_epoch_o,

  // ----------------------------------------------------------- memory port
  output logic                        mem_req_valid,
  output logic                        mem_req_we,     // 0 = refill read, 1 = writeback
  output logic [ADDR_WIDTH-1:0]       mem_req_addr,   // line aligned
  output logic [LINE_BITS-1:0]        mem_req_wdata,
  input  logic                        mem_req_ready,
  input  logic                        mem_resp_valid,
  input  logic [LINE_BITS-1:0]        mem_resp_rdata,
  input  logic                        mem_resp_fault,

  // ------------------------------------------------------------- invalidate
  // A bypassed write to a *cacheable* address -- an atomic read-modify-write,
  // which the L1 does not carry -- changes memory without the cache seeing it.
  // A clean copy the cache still holds would then answer a later load with the
  // value from before the atomic. This port is the coherence act for that one
  // case: pulse `inv_valid` with the line address and the line is dropped
  // (written back first if it was dirty). A store through the cache never needs
  // it -- the cache itself is the writer -- so the pulse is only ever the
  // bypassed atomic. It is level-held here until it is serviced, because the
  // cache may be finishing a refill in the cycle the atomic retires.
  input  logic                        inv_valid,
  input  logic [ADDR_WIDTH-1:0]       inv_addr,

  // ------------------------------------------------------ cache-block operation
  // Zicbom/Zicboz (I-093). A CBO gets its own port rather than riding the CPU
  // port because it is not a load and not a store: it operates on the *block
  // that contains the effective address*, whatever that address's offset is,
  // and its result is "the operation was performed", not a value. `cbo_ready`
  // is high only while the cache is quiescent -- no live MSHR entry, no read in
  // flight, no held hit response -- so an operation can never race a refill it
  // would have to reason about (an invalidate accepted while a refill of the
  // same line is in flight would be undone by the install that follows it).
  //
  // The four operations are the ratified semantics, not a convenience
  // (riscv-isa-manual, src/unpriv/cmo.adoc):
  //   cbo.inval  an *invalidate*: deallocate the copy. No write transfer is
  //              performed, so modified data in the copy is dropped. The
  //              load-value axiom permits that (norm:invalidate_load_val_*),
  //              it is the security hole the spec's note warns software about,
  //              and it is what distinguishes an invalidate from a clean.
  //   cbo.clean  a *clean*: write the block back if the copy is modified, and
  //              keep the copy (it is clean afterwards).
  //   cbo.flush  a *flush*: atomically the clean followed by the invalidate.
  //   cbo.zero   stores of zeros to the full set of bytes of the block. When
  //              the block is resident the line is zeroed in place and dirtied
  //              (the bytes are not written to memory now -- the write-back
  //              happens when the line is evicted or flushed, exactly as for a
  //              store). When it is *not* resident there is no copy to zero, so
  //              the whole block of zeros is written to memory as one line
  //              write: the architectural effect (the bytes are zero) must not
  //              depend on whether a copy happened to be cached.
  //
  // cbo.clean is *permitted* to be implemented as a flush and cbo.inval as a
  // flush (cmo.adoc's two notes say so). This implementation chooses the
  // precise operation for each, which is what lets CASE=core.cbo_program and
  // its controls tell them apart; that choice is within the permitted set.
  input  logic                        cbo_valid,
  output logic                        cbo_ready,
  input  logic [1:0]                  cbo_op,
  input  logic [ADDR_WIDTH-1:0]       cbo_addr,
  output logic                        cbo_done,

  // ----------------------------------------------------------------- flush
  // Drain every dirty line, then invalidate the whole cache. `flush_ready` is
  // high only while the cache is idle, so a flush is a valid/ready transfer.
  input  logic                        flush_valid,
  output logic                        flush_ready,
  output logic                        flush_done,
  output logic                        flush_busy,

  // -------------------------------------------------------- state inspection
  // Combinational view of one (set, way), so a testbench can assert e.g. "this
  // line is NOT valid after a failed refill" without inferring it from a later
  // access. `dbg_way` selects the way; a direct-mapped build ignores it.
  input  logic [INDEX_BITS-1:0]       dbg_index,
  input  logic [WAY_BITS-1:0]         dbg_way,
  output logic                        dbg_valid,
  output logic                        dbg_dirty,
  output logic [TAG_WIDTH-1:0]        dbg_tag,
  output logic [LINE_BITS-1:0]        dbg_data,

  // ------------------------------------------------------------ trace events
  output logic                        ev_hit,
  output logic                        ev_miss,
  output logic                        ev_coalesce,
  output logic                        ev_refill,
  output logic                        ev_writeback,
  output logic                        ev_fault,

  // --------------------------------------------------- line response & evict
  output logic                        cpu_resp_line_valid_o,
  output logic [LINE_BITS-1:0]        cpu_resp_line_o,
  output logic [ADDR_WIDTH-1:0]       cpu_resp_line_pa_o,
  output logic                        ev_evict_o,
  output logic [ADDR_WIDTH-1:0]       ev_evict_pa_o,

  // ---------------------------------------------------------- observability
  output logic [ENT_CNT_BITS-1:0]     o_outstanding,

  // ----------------------------------------- Wave 10D-3 optional Port-1 & snoop
  input  logic                        nb_pipe_en_i = 1'b0,
  input  logic                        cpu_req2_valid = 1'b0,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [ADDR_WIDTH-1:0]       cpu_req2_addr = {ADDR_WIDTH{1'b0}},
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [ID_WIDTH-1:0]         cpu_req2_id_i = {ID_WIDTH{1'b0}},
  input  logic [EPOCH_WIDTH-1:0]      cpu_req2_epoch_i = {EPOCH_WIDTH{1'b0}},
  input  logic                        cpu_req2_hit_only_i = 1'b0,
  output logic                        cpu_req2_ready,
  output logic                        cpu_resp2_valid,
  output logic [CPU_DATA_WIDTH-1:0]   cpu_resp2_rdata,
  output logic                        cpu_resp2_fault,
  output logic [ID_WIDTH-1:0]         cpu_resp2_id_o,
  output logic [EPOCH_WIDTH-1:0]      cpu_resp2_epoch_o,
  output logic                        cpu_resp2_line_valid_o,
  output logic [LINE_BITS-1:0]        cpu_resp2_line_o,
  output logic [ADDR_WIDTH-1:0]       cpu_resp2_line_pa_o,
  input  logic                        snoop_valid_i = 1'b0,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [ADDR_WIDTH-1:0]       snoop_addr_i = {ADDR_WIDTH{1'b0}},
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                        snoop_all_i = 1'b0,
  output logic                        o_st_wr_valid,
  output logic [ADDR_WIDTH-1:0]       o_st_wr_pa,
  output logic                        o_st_wr_all
`ifdef TOP0_L1D_CACHE_FORMAL_OBS
  ,
  output logic [1:0]                  f_b_st_wr_valid_o,
  output logic [ADDR_WIDTH-1:0]       f_b0_st_wr_pa_o,
  output logic [ADDR_WIDTH-1:0]       f_b1_st_wr_pa_o,
  output logic                        f_skid_valid_o,
  output logic [ADDR_WIDTH-1:0]       f_skid_pa_o,
  output logic [3:0]                  f_leg_state_o,
  output logic                        f_leg_inv_pend_o,
  output logic                        f_leg_snoop_all_pend_o,
  output logic                        f_leg_any_valid_o
`endif
);

  generate
    if (DUAL_BANK_EN && !READ_ONLY) begin : g_dual_bank
      localparam int BANK_SETS     = SETS / 2;
      localparam int BANK_MSHRS    = (MSHR_ENTRIES >= 2) ? (MSHR_ENTRIES / 2) : 1;
      localparam int B_CNT_BITS    = $clog2(BANK_MSHRS + 1);
      localparam int RD_FIFO_N     = (MSHR_ENTRIES >= 2) ? MSHR_ENTRIES : 2;
      localparam int RD_PTR_W      = $clog2(RD_FIFO_N);
      localparam int RD_CNT_W      = $clog2(RD_FIFO_N + 1);

      if ((SETS < 4) || ((SETS % 2) != 0) || (MSHR_ENTRIES < 2)) begin : g_bad_bank_cfg
        mosaic_cache_contract_violation u_bank_cfg ();
      end

      // Bank steering by pa[OFFSET_BITS] (pa[6] for 64B lines)
      logic p0_bank_c, p1_bank_c;
      assign p0_bank_c = cpu_req_addr[OFFSET_BITS];
      assign p1_bank_c = cpu_req2_addr[OFFSET_BITS];

      logic bank_conflict_c;
`ifdef MOSAIC_CACHE_NB_MUTANT_NO_BANK_CONFLICT
      // NEGATIVE CONTROL: disable same-bank conflict check between Port 0 and Port 1.
      assign bank_conflict_c = 1'b0;
`else
      assign bank_conflict_c = cpu_req_valid && cpu_req2_valid && (p0_bank_c == p1_bank_c);
`endif

      logic [1:0]                  b_req_valid, b_req_we, b_req_hit_only, b_req_ready;
      logic [ADDR_WIDTH-1:0]       b_req_addr    [2];
      logic [CPU_DATA_WIDTH-1:0]   b_req_wdata   [2];
      logic [CPU_BYTES-1:0]        b_req_wmask   [2];
      logic [ID_WIDTH-1:0]         b_req_id      [2];
      logic [EPOCH_WIDTH-1:0]      b_req_epoch   [2];

      logic [1:0]                  b_resp_valid, b_resp_fault, b_resp_line_valid;
      logic [CPU_DATA_WIDTH-1:0]   b_resp_rdata  [2];
      logic [ID_WIDTH-1:0]         b_resp_id     [2];
      logic [EPOCH_WIDTH-1:0]      b_resp_epoch  [2];
      logic [LINE_BITS-1:0]        b_resp_line   [2];
      logic [ADDR_WIDTH-1:0]       b_resp_line_pa[2];

      logic [1:0]                  b_inst_req, b_inst_grant;
      logic [1:0]                  b_mem_valid, b_mem_we, b_mem_urgent, b_mem_ready;
      logic [ADDR_WIDTH-1:0]       b_mem_addr    [2];
      logic [LINE_BITS-1:0]        b_mem_wdata   [2];
      logic [1:0]                  b_mem_rsp_valid;

      logic [1:0]                  b_cbo_valid, b_cbo_ready, b_cbo_done;
      logic [1:0]                  b_inv_valid;
      logic [1:0]                  b_flush_ready, b_flush_done, b_flush_busy;
      logic [1:0]                  b_dbg_valid, b_dbg_dirty;
      logic [1:0]                  b_ev_hit, b_ev_miss, b_ev_coalesce, b_ev_refill;
      logic [1:0]                  b_ev_writeback, b_ev_fault, b_ev_evict;
      logic [ADDR_WIDTH-1:0]       b_ev_evict_pa [2];
      logic [1:0]                  b_st_wr_valid;
      logic [ADDR_WIDTH-1:0]       b_st_wr_pa    [2];
      logic [B_CNT_BITS-1:0]       b_outstanding [2];

      // 2x2 CPU steering crossbar (Port 0 has priority on bank conflict)
      always_comb begin
        for (int b = 0; b < 2; b++) begin
          logic p0_to_b_v, p1_to_b_v;
          p0_to_b_v = cpu_req_valid  && (p0_bank_c == b[0]);
          p1_to_b_v = cpu_req2_valid && (p1_bank_c == b[0]) && !bank_conflict_c;
          b_req_valid[b] = p0_to_b_v || p1_to_b_v;
          if (p0_to_b_v) begin
            b_req_we[b]       = cpu_req_we;
            b_req_hit_only[b] = 1'b0;
            b_req_addr[b]     = cpu_req_addr;
            b_req_wdata[b]    = cpu_req_wdata;
            b_req_wmask[b]    = cpu_req_wmask;
            b_req_id[b]       = cpu_req_id_i;
            b_req_epoch[b]    = cpu_req_epoch_i;
          end else begin
            b_req_we[b]       = 1'b0;
            b_req_hit_only[b] = cpu_req2_hit_only_i;
            b_req_addr[b]     = cpu_req2_addr;
            b_req_wdata[b]    = {CPU_DATA_WIDTH{1'b0}};
            b_req_wmask[b]    = {CPU_BYTES{1'b0}};
            b_req_id[b]       = cpu_req2_id_i;
            b_req_epoch[b]    = cpu_req2_epoch_i;
          end
        end
      end

      assign cpu_req_ready  = p0_bank_c ? b_req_ready[1] : b_req_ready[0];
`ifdef MOSAIC_CACHE_NB_MUTANT_NO_BANK_CONFLICT
      assign cpu_req2_ready = p1_bank_c ? b_req_ready[1] : b_req_ready[0];
`else
      assign cpu_req2_ready = !bank_conflict_c && (p1_bank_c ? b_req_ready[1] : b_req_ready[0]);
`endif

      // 1-per-cycle install grant & RR state (guarantees single ev_evict_o pulse/cycle)
      logic inst_rr_q, mem_rr_q, line_rr_q;
      logic [RD_FIFO_N-1:0] bank_rd_fifo_q;
      logic [RD_PTR_W-1:0]  bank_rd_head_q, bank_rd_tail_q;
      logic [RD_CNT_W-1:0]  bank_rd_cnt_q;
      logic [1:0]           flush_done_seen_q;
      logic                 flushing_q;
      // Wave 24 P0-5: 1-entry skid buffer for simultaneous Bank 0 + Bank 1 dirty-write broadcasts
      logic                 st_wr_skid_valid_q;
      logic [ADDR_WIDTH-1:0] st_wr_skid_pa_q;

      always_comb begin
        b_inst_grant = 2'b00;
        if (b_inst_req == 2'b11) begin
          b_inst_grant[inst_rr_q] = 1'b1;
        end else begin
          b_inst_grant = b_inst_req;
        end
      end

      // 2-to-1 memory request arbiter (WBB/flush urgent priority, then RR)
      logic mem_sel_bank_c;
      always_comb begin
        if (b_mem_valid == 2'b11) begin
          if (b_mem_urgent[0] && !b_mem_urgent[1])      mem_sel_bank_c = 1'b0;
          else if (b_mem_urgent[1] && !b_mem_urgent[0]) mem_sel_bank_c = 1'b1;
          else                                          mem_sel_bank_c = mem_rr_q;
        end else if (b_mem_valid[1]) begin
          mem_sel_bank_c = 1'b1;
        end else begin
          mem_sel_bank_c = 1'b0;
        end
      end

      logic mem_rd_fifo_full_c;
      assign mem_rd_fifo_full_c = (bank_rd_cnt_q == RD_CNT_W'(RD_FIFO_N));
      logic sel_is_read_c;
      assign sel_is_read_c = b_mem_valid[mem_sel_bank_c] && !b_mem_we[mem_sel_bank_c];

      assign mem_req_valid   = (|b_mem_valid) && !(sel_is_read_c && mem_rd_fifo_full_c);
      assign mem_req_we      = b_mem_we[mem_sel_bank_c];
      assign mem_req_addr    = b_mem_addr[mem_sel_bank_c];
      assign mem_req_wdata   = b_mem_wdata[mem_sel_bank_c];
      assign b_mem_ready[0]  = mem_req_valid && mem_req_ready && !mem_sel_bank_c;
      assign b_mem_ready[1]  = mem_req_valid && mem_req_ready &&  mem_sel_bank_c;

      // In-order read response router back to issuing bank
      assign b_mem_rsp_valid[0] = mem_resp_valid && (bank_rd_cnt_q != {RD_CNT_W{1'b0}}) &&
                                  !bank_rd_fifo_q[bank_rd_head_q];
      assign b_mem_rsp_valid[1] = mem_resp_valid && (bank_rd_cnt_q != {RD_CNT_W{1'b0}}) &&
                                   bank_rd_fifo_q[bank_rd_head_q];

      // Invalidate & CBO routing by pa[OFFSET_BITS]
      assign b_inv_valid[0] = inv_valid && !inv_addr[OFFSET_BITS];
      assign b_inv_valid[1] = inv_valid &&  inv_addr[OFFSET_BITS];
      assign b_cbo_valid[0] = cbo_valid && !cbo_addr[OFFSET_BITS];
      assign b_cbo_valid[1] = cbo_valid &&  cbo_addr[OFFSET_BITS];
      assign cbo_ready      = &b_cbo_ready;
      assign cbo_done       = |b_cbo_done;

      // Flush coordination across both banks in parallel
      assign flush_ready = &b_flush_ready && !flushing_q;
      assign flush_busy  = flushing_q || (|b_flush_busy);
      logic both_flush_done_c;
      assign both_flush_done_c = ((flush_done_seen_q | b_flush_done) == 2'b11);
      assign flush_done        = flushing_q && both_flush_done_c;

      for (genvar b = 0; b < 2; b++) begin : g_bank
        mosaic_cache_bank #(
          .CPU_DATA_WIDTH (CPU_DATA_WIDTH),
          .LINE_BYTES     (LINE_BYTES),
          .BANK_SETS      (BANK_SETS),
          .WAYS           (WAYS),
          .ADDR_WIDTH     (ADDR_WIDTH),
          .BANK_MSHRS     (BANK_MSHRS),
          .ID_WIDTH            (ID_WIDTH),
          .EPOCH_WIDTH         (EPOCH_WIDTH),
          .BANK_ID             (b[0]),
          .USE_ICS55_HARD_SRAM (USE_ICS55_HARD_SRAM),
          .USE_ICS55_TAG_SRAM  (USE_ICS55_TAG_SRAM)
        ) u_bank (
          .clk              (clk),
          .rst              (rst),
          .nb_pipe_en_i     (NB_MSHR_EN && nb_pipe_en_i),
          .req_valid_i      (b_req_valid[b]),
          .req_we_i         (b_req_we[b]),
          .req_addr_i       (b_req_addr[b]),
          .req_wdata_i      (b_req_wdata[b]),
          .req_wmask_i      (b_req_wmask[b]),
          .req_id_i         (b_req_id[b]),
          .req_epoch_i      (b_req_epoch[b]),
          .req_hit_only_i   (b_req_hit_only[b]),
          .req_ready_o      (b_req_ready[b]),
          .resp_valid_o     (b_resp_valid[b]),
          .resp_rdata_o     (b_resp_rdata[b]),
          .resp_fault_o     (b_resp_fault[b]),
          .resp_id_o        (b_resp_id[b]),
          .resp_epoch_o     (b_resp_epoch[b]),
          .resp_line_valid_o(b_resp_line_valid[b]),
          .resp_line_o      (b_resp_line[b]),
          .resp_line_pa_o   (b_resp_line_pa[b]),
          .inst_req_o       (b_inst_req[b]),
          .inst_grant_i     (b_inst_grant[b]),
          .mem_req_valid_o  (b_mem_valid[b]),
          .mem_req_we_o     (b_mem_we[b]),
          .mem_req_urgent_o (b_mem_urgent[b]),
          .mem_req_addr_o   (b_mem_addr[b]),
          .mem_req_wdata_o  (b_mem_wdata[b]),
          .mem_req_ready_i  (b_mem_ready[b]),
          .mem_resp_valid_i (b_mem_rsp_valid[b]),
          .mem_resp_rdata_i (mem_resp_rdata),
          .mem_resp_fault_i (mem_resp_fault),
          .snoop_valid_i    (snoop_valid_i && (snoop_addr_i[OFFSET_BITS] == b[0])),
          .snoop_addr_i     (snoop_addr_i),
          .snoop_all_i      (snoop_all_i),
          .inv_valid_i      (b_inv_valid[b]),
          .inv_addr_i       (inv_addr),
          .cbo_valid_i      (b_cbo_valid[b]),
          .cbo_ready_o      (b_cbo_ready[b]),
          .cbo_op_i         (cbo_op),
          .cbo_addr_i       (cbo_addr),
          .cbo_done_o       (b_cbo_done[b]),
          .flush_valid_i    (flush_valid && !flush_done_seen_q[b]),
          .flush_ready_o    (b_flush_ready[b]),
          .flush_done_o     (b_flush_done[b]),
          .flush_busy_o     (b_flush_busy[b]),
          .dbg_index_i      (dbg_index[INDEX_BITS-1:1]),
          .dbg_way_i        (dbg_way),
          .dbg_valid_o      (b_dbg_valid[b]),
          .dbg_dirty_o      (b_dbg_dirty[b]),
          .ev_hit_o         (b_ev_hit[b]),
          .ev_miss_o        (b_ev_miss[b]),
          .ev_coalesce_o    (b_ev_coalesce[b]),
          .ev_refill_o      (b_ev_refill[b]),
          .ev_writeback_o   (b_ev_writeback[b]),
          .ev_fault_o       (b_ev_fault[b]),
          .ev_evict_o       (b_ev_evict[b]),
          .ev_evict_pa_o    (b_ev_evict_pa[b]),
          .o_st_wr_valid    (b_st_wr_valid[b]),
          .o_st_wr_pa       (b_st_wr_pa[b]),
          .o_outstanding    (b_outstanding[b])
        );
      end

      // Dual response outputs (Bank 0 -> resp, Bank 1 -> resp2; RR line-valid
      // gating when both banks return clean lines simultaneously for 1-port L0).
      logic line_allow_b0_c, line_allow_b1_c;
      assign line_allow_b0_c = b_resp_line_valid[0] && (!b_resp_line_valid[1] || !line_rr_q);
      assign line_allow_b1_c = b_resp_line_valid[1] && (!b_resp_line_valid[0] ||  line_rr_q);

      assign cpu_resp_valid         = b_resp_valid[0];
      assign cpu_resp_rdata         = b_resp_rdata[0];
      assign cpu_resp_fault         = b_resp_fault[0];
      assign cpu_resp_id_o          = b_resp_id[0];
      assign cpu_resp_epoch_o       = b_resp_epoch[0];
      assign cpu_resp_line_valid_o  = line_allow_b0_c;
      assign cpu_resp_line_o        = b_resp_line[0];
      assign cpu_resp_line_pa_o     = b_resp_line_pa[0];

      assign cpu_resp2_valid        = b_resp_valid[1];
      assign cpu_resp2_rdata        = b_resp_rdata[1];
      assign cpu_resp2_fault        = b_resp_fault[1];
      assign cpu_resp2_id_o         = b_resp_id[1];
      assign cpu_resp2_epoch_o      = b_resp_epoch[1];
      assign cpu_resp2_line_valid_o = line_allow_b1_c;
      assign cpu_resp2_line_o       = b_resp_line[1];
      assign cpu_resp2_line_pa_o    = b_resp_line_pa[1];

      // Single-source eviction & store-snoop hook (Wave 24 P0-5: 1-entry skid buffer
      // preserves BOTH Bank 0 and Bank 1 dirty-write PAs on simultaneous collision;
      // asserts o_st_wr_all on back-to-back 3-way overflow).
      assign ev_evict_o    = |b_ev_evict;
      assign ev_evict_pa_o = b_ev_evict[0] ? b_ev_evict_pa[0] : b_ev_evict_pa[1];
`ifdef MOSAIC_CACHE_MUTANT_P0_5_DROP_ST_WR
      // NEGATIVE CONTROL (P0-5): drop Bank 1 dirty-write PA on simultaneous collision.
      assign o_st_wr_valid = |b_st_wr_valid;
      assign o_st_wr_pa    = b_st_wr_valid[0] ? b_st_wr_pa[0] : b_st_wr_pa[1];
      assign o_st_wr_all   = 1'b0;
`else
      assign o_st_wr_valid = st_wr_skid_valid_q || (|b_st_wr_valid);
      assign o_st_wr_pa    = st_wr_skid_valid_q ? st_wr_skid_pa_q
                           : (b_st_wr_valid[0] ? b_st_wr_pa[0] : b_st_wr_pa[1]);
      assign o_st_wr_all   = st_wr_skid_valid_q && (&b_st_wr_valid);
`endif

      assign ev_hit        = |b_ev_hit;
      assign ev_miss       = |b_ev_miss;
      assign ev_coalesce   = |b_ev_coalesce;
      assign ev_refill     = |b_ev_refill;
      assign ev_writeback  = |b_ev_writeback;
      assign ev_fault      = |b_ev_fault;

      assign dbg_valid     = dbg_index[0] ? b_dbg_valid[1] : b_dbg_valid[0];
      assign dbg_dirty     = dbg_index[0] ? b_dbg_dirty[1] : b_dbg_dirty[0];
      assign dbg_tag       = {TAG_WIDTH{1'b0}};
      assign dbg_data      = {LINE_BITS{1'b0}};

      assign o_outstanding = ENT_CNT_BITS'(b_outstanding[0]) +
                             ENT_CNT_BITS'(b_outstanding[1]);

`ifdef TOP0_L1D_CACHE_FORMAL_OBS
      assign f_b_st_wr_valid_o      = b_st_wr_valid;
      assign f_b0_st_wr_pa_o        = b_st_wr_pa[0];
      assign f_b1_st_wr_pa_o        = b_st_wr_pa[1];
      assign f_skid_valid_o         = st_wr_skid_valid_q;
      assign f_skid_pa_o            = st_wr_skid_pa_q;
      assign f_leg_state_o          = 4'd0;
      assign f_leg_inv_pend_o       = 1'b0;
      assign f_leg_snoop_all_pend_o = 1'b0;
      assign f_leg_any_valid_o      = 1'b0;
`endif

      always_ff @(posedge clk) begin
        if (rst) begin
          inst_rr_q         <= 1'b0;
          mem_rr_q          <= 1'b0;
          line_rr_q         <= 1'b0;
          bank_rd_fifo_q    <= '0;
          bank_rd_head_q    <= '0;
          bank_rd_tail_q    <= '0;
          bank_rd_cnt_q     <= '0;
          flushing_q        <= 1'b0;
          flush_done_seen_q <= 2'b00;
          st_wr_skid_valid_q <= 1'b0;
          st_wr_skid_pa_q    <= {ADDR_WIDTH{1'b0}};
        end else begin
          logic rd_push_v, rd_pop_v;
          rd_push_v = mem_req_valid && mem_req_ready && !mem_req_we;
          rd_pop_v  = mem_resp_valid && (bank_rd_cnt_q != {RD_CNT_W{1'b0}});

          if (b_inst_req == 2'b11) inst_rr_q <= ~inst_rr_q;
          if (mem_req_valid && mem_req_ready) mem_rr_q <= ~mem_sel_bank_c;
          if (b_resp_line_valid == 2'b11) line_rr_q <= ~line_rr_q;

`ifdef MOSAIC_CACHE_MUTANT_P0_5_DROP_ST_WR
          st_wr_skid_valid_q <= 1'b0;
          st_wr_skid_pa_q    <= {ADDR_WIDTH{1'b0}};
`else
          if (!st_wr_skid_valid_q) begin
            if (&b_st_wr_valid) begin
              // Simultaneous Bank 0 + Bank 1: emit Bank 0 now, skid Bank 1
              st_wr_skid_valid_q <= 1'b1;
              st_wr_skid_pa_q    <= b_st_wr_pa[1];
            end
          end else begin
            // Skid entry emits this cycle; rotate single new write in or clear on idle/overflow
            if (b_st_wr_valid == 2'b01) begin
              st_wr_skid_valid_q <= 1'b1;
              st_wr_skid_pa_q    <= b_st_wr_pa[0];
            end else if (b_st_wr_valid == 2'b10) begin
              st_wr_skid_valid_q <= 1'b1;
              st_wr_skid_pa_q    <= b_st_wr_pa[1];
            end else begin
              st_wr_skid_valid_q <= 1'b0;
            end
          end
`endif

          if (rd_push_v) begin
            bank_rd_fifo_q[bank_rd_tail_q] <= mem_sel_bank_c;
            bank_rd_tail_q <= (bank_rd_tail_q == RD_PTR_W'(RD_FIFO_N - 1))
                              ? '0 : (bank_rd_tail_q + RD_PTR_W'(1));
          end
          if (rd_pop_v) begin
            bank_rd_head_q <= (bank_rd_head_q == RD_PTR_W'(RD_FIFO_N - 1))
                              ? '0 : (bank_rd_head_q + RD_PTR_W'(1));
          end
          bank_rd_cnt_q <= bank_rd_cnt_q + RD_CNT_W'(rd_push_v) - RD_CNT_W'(rd_pop_v);

          if (!flushing_q) begin
            if (flush_valid && flush_ready) begin
              flushing_q        <= 1'b1;
              flush_done_seen_q <= 2'b00;
            end
          end else begin
            if (both_flush_done_c) begin
              flushing_q        <= 1'b0;
              flush_done_seen_q <= 2'b00;
            end else begin
              flush_done_seen_q <= flush_done_seen_q | b_flush_done;
            end
          end
        end
      end
    end else begin : g_legacy
      // Unused Wave 10D-3 Port-1 & snoop signals cleanly tied off on legacy path
      assign cpu_req2_ready         = 1'b0;
      assign cpu_resp2_valid        = 1'b0;
      assign cpu_resp2_rdata        = {CPU_DATA_WIDTH{1'b0}};
      assign cpu_resp2_fault        = 1'b0;
      assign cpu_resp2_id_o         = {ID_WIDTH{1'b0}};
      assign cpu_resp2_epoch_o      = {EPOCH_WIDTH{1'b0}};
      assign cpu_resp2_line_valid_o = 1'b0;
      assign cpu_resp2_line_o       = {LINE_BITS{1'b0}};
      assign cpu_resp2_line_pa_o    = {ADDR_WIDTH{1'b0}};
      assign o_st_wr_valid          = 1'b0;
      assign o_st_wr_pa             = {ADDR_WIDTH{1'b0}};
      assign o_st_wr_all            = 1'b0;
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_nb_ports;
      assign unused_nb_ports = nb_pipe_en_i ^ cpu_req2_valid ^ (^cpu_req2_addr) ^
                               cpu_req2_hit_only_i ^
                               (^cpu_req2_id_i) ^ (^cpu_req2_epoch_i) ^ NB_MSHR_EN ^
                               (READ_ONLY ? (snoop_valid_i ^ (^snoop_addr_i) ^ snoop_all_i) : 1'b0);
      /* verilator lint_on UNUSEDSIGNAL */

  //  ------------------------------------------------------------------ storage
  // Per-way 1D SRAM read-out wires (storage instantiated in `g_way[w]` below
  // with dedicated clock-only unreset `always_ff @(posedge clk)` blocks for
  // clean per-way 1RW/1R1W SRAM inference). `valid`/`dirty` and `rr` are the
  // only per-line control state and ARE cleared by `rst`.
  logic [WAYS-1:0][LINE_BITS-1:0] sram_rdata_w;
  logic [WAYS-1:0][TAG_WIDTH-1:0] sram_rtag_w;
  logic [SETS-1:0][WAYS-1:0] valid;
  logic [SETS-1:0][WAYS-1:0] dirty;
  logic [SETS-1:0][WAY_BITS-1:0] rr;      // round-robin victim pointer per set

  // ------------------------------------------------------------------ MSHR
  // One entry per outstanding line. Entries are issued to memory in allocation
  // order and completed in that order, which is what the single-outstanding
  // port gives and what the waiters' response order relies on.
  logic                    e_valid   [MSHR_ENTRIES];
  logic [ADDR_WIDTH-1:0]   e_line    [MSHR_ENTRIES];
  logic                    e_issued  [MSHR_ENTRIES];
  logic                    e_ready   [MSHR_ENTRIES];
  logic                    e_fault   [MSHR_ENTRIES];
  logic                    e_installed [MSHR_ENTRIES];
  logic                    e_snooped [MSHR_ENTRIES];
  logic [LINE_BITS-1:0]    e_data    [MSHR_ENTRIES];
  // Per-entry waiter FIFO: the requests that asked for this line, in the order
  // they were accepted. `whead` is the oldest unanswered waiter.
  logic [WIDX_BITS-1:0]       whead  [MSHR_ENTRIES];
  logic [WCNT_BITS-1:0]       wcnt   [MSHR_ENTRIES];
  logic [WORD_IDX_BITS-1:0]   wword  [MSHR_ENTRIES][W];
  logic                       wwe    [MSHR_ENTRIES][W];
  logic [CPU_BYTES-1:0]       wmask  [MSHR_ENTRIES][W];
  logic [CPU_DATA_WIDTH-1:0]  wdata  [MSHR_ENTRIES][W];
  logic [ID_WIDTH-1:0]       wid    [MSHR_ENTRIES][W];
  logic [EPOCH_WIDTH-1:0]    wepoch [MSHR_ENTRIES][W];

  // One-deep hit response metadata (line data comes directly from the
  // synchronous 1RW per-way data SRAM read register `sram_rdata_w`).
  logic                      hit_resp_valid_r;
  logic                      hit_resp_fault_r;
  logic                      hit_resp_is_store_r;
  logic [WAY_BITS-1:0]       hit_resp_way_r;
  logic [WORD_IDX_BITS-1:0]  hit_resp_word_r;
  logic [ID_WIDTH-1:0]       hit_resp_id_r;
  logic [EPOCH_WIDTH-1:0]    hit_resp_epoch_r;
  logic                      hit_resp_line_valid_r;
  logic [ADDR_WIDTH-1:0]     hit_resp_line_pa_r;

  // Elaboration guards: a geometry this module cannot represent is an
  // elaboration error, not a silent misbuild.
    if ((1 << OFFSET_BITS) != LINE_BYTES) begin : g_bad_line_bytes
      mosaic_cache_contract_violation u_line_bytes ();
    end
    if ((1 << INDEX_BITS) != SETS) begin : g_bad_sets
      mosaic_cache_contract_violation u_sets ();
    end
    if ((TAG_WIDTH < 1) || ((1 << WORD_BITS) != CPU_BYTES)) begin : g_bad_tag
      mosaic_cache_contract_violation u_tag ();
    end
    if ((LINE_BYTES % CPU_BYTES) != 0) begin : g_bad_words
      mosaic_cache_contract_violation u_words ();
    end
    if ((WAYS < 1) || ((WAYS > 1) && ((1 << WAY_BITS) != WAYS))) begin : g_bad_ways
      mosaic_cache_contract_violation u_ways ();
    end
    if ((MSHR_ENTRIES < 1) || (W < 2)) begin : g_bad_entries
      mosaic_cache_contract_violation u_entries ();
    end

  // ---------------------------------------------------------------- FSM state
  typedef enum logic [3:0] {
    ST_RUN        = 4'd0,   // normal: accepting requests, issuing refills
    ST_WB         = 4'd1,   // evicting a dirty victim before an install
    ST_INSTALL    = 4'd2,   // writing the fetched line into the array
    ST_FLUSH_SCAN = 4'd3,   // walking every (set, way) during a flush
    ST_FLUSH_WB   = 4'd4,   // writing back one dirty line during a flush
    ST_FLUSH_DONE = 4'd5,   // one-cycle flush completion pulse
    ST_INV_WB     = 4'd6,   // writing back a dirty line before invalidating it
    ST_INV_DROP   = 4'd7,   // dropping the invalidated line
    ST_CBO_WB_CLEAN = 4'd8, // a clean's write-back; the line stays valid
    ST_CBO_WB_FLUSH = 4'd9, // a flush's write-back; the line is dropped after
    ST_CBO_DROP   = 4'd10,  // dropping the invalidated line (no write-back)
    ST_CBO_ZERO_MEM = 4'd11 // cbo.zero on an absent block: zero the line in memory
  } state_e;

  // The cache-block operation codes, as the wrapper's CPU port encodes them in
  // `size` (4..7). Declared here so the FSM below reads a name, not a literal.
  localparam logic [1:0] CBO_INVAL = 2'd0;
  localparam logic [1:0] CBO_CLEAN = 2'd1;
  localparam logic [1:0] CBO_FLUSH = 2'd2;
  localparam logic [1:0] CBO_ZERO  = 2'd3;

  // ------------------------------------------------------------------ mutants
  // -DMOSAIC_CACHE_MUTANT_CBO_* selects a deliberately broken CBO behaviour so
  // CASE=core.cbo_program can be shown to detect it. The shipping build defines
  // neither.
`ifdef MOSAIC_CACHE_MUTANT_CBO_INVAL_AS_CLEAN
  // NEGATIVE CONTROL: an invalidate is performed as a clean -- the line is
  // written back and KEPT valid -- so the "the invalidate drops the line" and
  // "an invalidate performs no write transfer" checks both fail.
  localparam bit CboInvalAsClean = 1'b1;
`else
  localparam bit CboInvalAsClean = 1'b0;
`endif
`ifdef MOSAIC_CACHE_MUTANT_CBO_ZERO_NOP
  // NEGATIVE CONTROL: cbo.zero is a no-op, so the block keeps the bytes it had.
  // CASE=core.cbo_program's "cbo.zero leaves zeros in the block" check names it.
  localparam bit CboZeroNop = 1'b1;
`else
  localparam bit CboZeroNop = 1'b0;
`endif

  state_e state;

  // The install in progress (registered at the ST_RUN -> ST_WB/ST_INSTALL edge).
  logic [ENT_IDX_BITS-1:0] inst_idx;
  logic [WAY_BITS-1:0]     inst_way;
  // The read in flight.
  logic                    rd_pending;
  logic [ENT_IDX_BITS-1:0] rd_idx;
  // The flush walk.
  logic [INDEX_BITS:0]     flush_set;
  logic [WAY_BITS:0]       flush_way;
  // The pending invalidate (a bypassed atomic's line) and Wave 24 P0-6 sticky
  // full-cache snoop-flush promotion (on colliding snoop_valid_i or snoop_all_i).
  logic                    inv_pending_q;
  logic                    snoop_all_pend_q;
  logic                    flush_from_snoop_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [ADDR_WIDTH-1:0]   inv_addr_q;   // only the set/tag bits are decoded
  logic [ADDR_WIDTH-1:0]   cbo_addr_q;   // only the set/tag bits are decoded
  /* verilator lint_on UNUSEDSIGNAL */
  logic [INDEX_BITS-1:0]   inv_idx;
  logic [WAY_BITS-1:0]     inv_way;
  // The pending cache-block operation, latched on the port's handshake. `cbo_done`
  // is a one-cycle pulse in the cycle the operation has been performed (or has
  // been found to be a no-op), so the caller's level request is answered
  // exactly once.
  logic                    cbo_pending_q;
  logic [1:0]              cbo_op_q;

  // --------------------------------------------------------- request decode
  logic [INDEX_BITS-1:0]    req_index;
  logic [TAG_WIDTH-1:0]     req_tag;
  logic [WORD_IDX_BITS-1:0] req_word;
  logic [ADDR_WIDTH-1:0]    req_line;
  assign req_index = cpu_req_addr[OFFSET_BITS + INDEX_BITS - 1 : OFFSET_BITS];
  assign req_tag   = cpu_req_addr[ADDR_WIDTH - 1 : OFFSET_BITS + INDEX_BITS];
  assign req_word  = cpu_req_addr[OFFSET_BITS - 1 : WORD_BITS];
  assign req_line  = {cpu_req_addr[ADDR_WIDTH - 1 : OFFSET_BITS], {OFFSET_BITS{1'b0}}};

  logic [INDEX_BITS-1:0] inv_index;
  logic [TAG_WIDTH-1:0]  inv_tag;
  assign inv_index = inv_addr_q[OFFSET_BITS + INDEX_BITS - 1 : OFFSET_BITS];
  assign inv_tag   = inv_addr_q[ADDR_WIDTH - 1 : OFFSET_BITS + INDEX_BITS];
  assign inv_idx   = inv_index;

  logic [INDEX_BITS-1:0] cbo_index;
  logic [TAG_WIDTH-1:0]  cbo_tag;
  logic [ADDR_WIDTH-1:0] cbo_line_addr;
  assign cbo_index     = cbo_addr_q[OFFSET_BITS + INDEX_BITS - 1 : OFFSET_BITS];
  assign cbo_tag       = cbo_addr_q[ADDR_WIDTH - 1 : OFFSET_BITS + INDEX_BITS];
  assign cbo_line_addr = {cbo_addr_q[ADDR_WIDTH - 1 : OFFSET_BITS], {OFFSET_BITS{1'b0}}};

  // ------------------------------------------------------ install selection
  logic                    have_oldest;
  logic [ENT_IDX_BITS-1:0] oldest_idx;
  always_comb begin
    have_oldest = 1'b0;
    oldest_idx  = '0;
    for (int i = MSHR_ENTRIES - 1; i >= 0; i--) begin
      if (e_valid[i]) begin
        have_oldest = 1'b1;
        oldest_idx  = i[ENT_IDX_BITS-1:0];
      end
    end
  end

  logic [ADDR_WIDTH-1:0] snoop_line_c;
  assign snoop_line_c = {snoop_addr_i[ADDR_WIDTH - 1 : OFFSET_BITS], {OFFSET_BITS{1'b0}}};

  logic inst_snoop_hit_c;
  assign inst_snoop_hit_c = !READ_ONLY && (snoop_valid_i || snoop_all_i) &&
                            (snoop_all_i || (e_line[oldest_idx] == snoop_line_c));

  logic inst_avail;
  assign inst_avail = (state == ST_RUN) && have_oldest && e_ready[oldest_idx] &&
                      !e_installed[oldest_idx] && !e_snooped[oldest_idx] &&
                      !inst_snoop_hit_c && !snoop_all_pend_q && !rd_pending;

  logic legacy_inst_abort_c;
  assign legacy_inst_abort_c = (state == ST_INSTALL) && !READ_ONLY &&
                               (!e_ready[inst_idx] || e_snooped[inst_idx] ||
                                ((snoop_valid_i || snoop_all_i) &&
                                 (snoop_all_i || (e_line[inst_idx] == snoop_line_c))));

  logic [INDEX_BITS-1:0] oldest_set;
  assign oldest_set = e_line[oldest_idx][OFFSET_BITS + INDEX_BITS - 1 : OFFSET_BITS];

  logic [INDEX_BITS-1:0] inst_set;
  assign inst_set = e_line[inst_idx][OFFSET_BITS + INDEX_BITS - 1 : OFFSET_BITS];

  logic inst_need_wb_c;
  assign inst_need_wb_c = inst_avail && valid[oldest_set][rr[oldest_set]] &&
                          dirty[oldest_set][rr[oldest_set]] && !READ_ONLY;

  // ------------------------------------------------- shared single-port tag index
  // Every FSM state reads at most ONE set from the per-way tag arrays, and
  // ST_INSTALL writes the exact same set (`inst_set`), giving clean 1R1W
  // shared-index per-way `$mem_v2` tag arrays instead of 6-port async fans.
  logic [INDEX_BITS-1:0] tag_sram_set_c;
  always_comb begin
    unique case (state)
      ST_WB, ST_INSTALL:                             tag_sram_set_c = inst_set;
      ST_FLUSH_SCAN, ST_FLUSH_WB:                    tag_sram_set_c = flush_set[INDEX_BITS-1:0];
      ST_INV_WB, ST_INV_DROP:                        tag_sram_set_c = inv_idx;
      ST_CBO_WB_CLEAN, ST_CBO_WB_FLUSH, ST_CBO_DROP: tag_sram_set_c = cbo_index;
      default: begin
        if (inv_pending_q)      tag_sram_set_c = inv_index;
        else if (cbo_pending_q) tag_sram_set_c = cbo_index;
        else                    tag_sram_set_c = req_index;
      end
    endcase
  end

  // Way that holds the requested line, and whether any does.
  logic [WAYS-1:0]     way_hit;
  logic                hit_c;
  logic [WAY_BITS-1:0] hit_way;
  always_comb begin
    way_hit = '0;
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (valid[req_index][w] && (sram_rtag_w[w] == req_tag)) way_hit[w] = 1'b1;
    end
    hit_c   = |way_hit;
    hit_way = '0;
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (way_hit[w]) hit_way = w[WAY_BITS-1:0];
    end
  end

  // ---------------------------------------------------------- MSHR lookups
  logic                    dup_found;
  logic [ENT_IDX_BITS-1:0] dup_idx;
  logic                    free_found;
  logic [ENT_IDX_BITS-1:0] free_idx;
  always_comb begin
    dup_found  = 1'b0;
    dup_idx    = '0;
    free_found = 1'b0;
    free_idx   = '0;
    // Ascending, so the lowest free entry is taken: allocation order is index
    // order and therefore the response order a single-issue consumer expects.
    for (int i = 0; i < MSHR_ENTRIES; i++) begin
      // A faulted entry is not coalesced onto: its line is not being fetched
      // any more, so a new request must allocate afresh and retry the refill.
`ifdef MOSAIC_CACHE_MUTANT_COALESCE_LOW_BITS
      // MUTANT (V-062 control): two requests coalesce when their low address
      // bits (set + offset) match, so two *different* lines that happen to
      // share a set and an offset join one entry and the second consumer is
      // answered from the first line -- "matching on low address bits alone".
      if (!dup_found && e_valid[i] && !e_installed[i] && !e_fault[i] &&
          (e_line[i][OFFSET_BITS+INDEX_BITS-1:0] ==
           req_line[OFFSET_BITS+INDEX_BITS-1:0])) begin
`else
      if (!dup_found && e_valid[i] && !e_installed[i] && !e_fault[i] &&
          (e_line[i] == req_line)) begin
`endif
        dup_found = 1'b1;
        dup_idx   = i[ENT_IDX_BITS-1:0];
      end
      if (!free_found && !e_valid[i]) begin
        free_found = 1'b1;
        free_idx   = i[ENT_IDX_BITS-1:0];
      end
    end
  end

  // Room for one more waiter on a found entry.
  logic dup_room;
  assign dup_room = dup_found && (wcnt[dup_idx] != WCNT_BITS'(W));

  // The FIFO slot a new waiter goes into. W is a power of two, so the
  // WIDX_BITS-wide sum wraps modulo W on its own.
  logic [WIDX_BITS-1:0] ap_slot;
  assign ap_slot = whead[dup_idx] + wcnt[dup_idx][WIDX_BITS-1:0];

  logic is_icache_store;
  assign is_icache_store = READ_ONLY && cpu_req_we;

  // A miss (no hit) is accepted when it can coalesce onto a live entry or gets
  // a free entry. A hit is always accepted. A store to a read-only cache is
  // accepted and answered with a fault, as I-042 specified.
  logic miss_accept_c;
  assign miss_accept_c = !hit_c && (dup_room || free_found);
// Either define selects the stalled-hit arm: the mutant for the control, the
// blocking define for the before/after measurement.
`ifdef MOSAIC_CACHE_BLOCKING
`define MOSAIC_CACHE_STALL_HITS
`endif
`ifdef MOSAIC_CACHE_MUTANT_HIT_BLOCKS_MISS
`define MOSAIC_CACHE_STALL_HITS
`endif
`ifdef MOSAIC_CACHE_STALL_HITS
  // NEGATIVE CONTROL / MEASUREMENT ARM: a hit is stalled behind an unrelated
  // miss -- the exact regression the non-blocking read path exists to remove.
  // `cpu_req_ready` drops for the whole window in which a miss is outstanding,
  // so a demand that hits an existing line waits for a line it never asked for.
  // `MOSAIC_CACHE_BLOCKING` selects the same behaviour for the before/after
  // measurement in results/reports/memory-subsystem-scale.md; the mutant define
  // selects it for the control.
  logic miss_inflight;
  always_comb begin
    miss_inflight = 1'b0;
    for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
      if (e_valid[i] && !e_ready[i] && !e_fault[i]) miss_inflight = 1'b1;
    end
  end
  assign cpu_req_ready = (state == ST_RUN) && !flush_valid && !inv_pending_q &&
                         !snoop_all_pend_q &&
                         !cbo_pending_q && !inst_avail && !miss_inflight &&
                         !(!READ_ONLY && (snoop_valid_i || snoop_all_i)) &&
                         (is_icache_store || hit_c || miss_accept_c);
`else
  assign cpu_req_ready = (state == ST_RUN) && !flush_valid && !inv_pending_q &&
                         !snoop_all_pend_q &&
                         !cbo_pending_q && !inst_avail &&
                         !(!READ_ONLY && (snoop_valid_i || snoop_all_i)) &&
                         (is_icache_store || hit_c || miss_accept_c);
`endif
`undef MOSAIC_CACHE_STALL_HITS

  logic cpu_accept_c;
  assign cpu_accept_c = cpu_req_valid && cpu_req_ready;

  // --------------------------------------------------------- memory requests
  // A refill read for the oldest entry that has waiters and has not been issued.
  logic                    rd_issue_valid;
  logic [ADDR_WIDTH-1:0]   rd_issue_addr;
  logic [ENT_IDX_BITS-1:0] rd_issue_idx;
  always_comb begin
    rd_issue_valid = 1'b0;
    rd_issue_addr  = '0;
    rd_issue_idx   = '0;
    for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
      if (!rd_issue_valid && e_valid[i] && !e_issued[i] && !e_ready[i] && !e_fault[i] &&
          (wcnt[i] != {WCNT_BITS{1'b0}})) begin
        rd_issue_valid = 1'b1;
        rd_issue_addr  = e_line[i];
        rd_issue_idx   = i[ENT_IDX_BITS-1:0];
      end
    end
  end

`ifdef MOSAIC_CACHE_MUTANT_WRONG_REFILL
  // MUTANT: the refill reads the line *after* the one that missed, so every
  // line is filled with its neighbour's bytes.
  logic [ADDR_WIDTH-1:0] rd_addr_eff;
  assign rd_addr_eff = rd_issue_addr ^ ADDR_WIDTH'(LINE_BYTES);
`else
  logic [ADDR_WIDTH-1:0] rd_addr_eff;
  assign rd_addr_eff = rd_issue_addr;
`endif

  // ------------------------------------------------- invalidate lookup
  logic [WAYS-1:0]       inv_way_hit;
  logic                  inv_hit;
  always_comb begin
    inv_way_hit = '0;
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (valid[inv_index][w] && (sram_rtag_w[w] == inv_tag)) inv_way_hit[w] = 1'b1;
    end
    inv_hit = |inv_way_hit;
    inv_way = '0;
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (inv_way_hit[w]) inv_way = w[WAY_BITS-1:0];
    end
  end

  // -------------------------------------------------------- CBO line lookup
  // The block is the one that *contains* the effective address: the offset bits
  // are simply not compared, so a CBO at an address that is not block-aligned
  // (and a CBO whose address is the last byte of a page, whose block is still
  // wholly inside that page) both name the same block the aligned address
  // would. Nothing here raises a misaligned exception -- cmo.adoc's
  // norm:no_addr_misaligned_excep.
  logic [WAYS-1:0]          cbo_way_hit;
  logic                     cbo_hit;
  logic [WAY_BITS-1:0]      cbo_way;
  logic [ADDR_WIDTH-1:0]    cbo_wb_addr;
  assign cbo_wb_addr   = {sram_rtag_w[cbo_way], cbo_index, {OFFSET_BITS{1'b0}}};
  always_comb begin
    cbo_way_hit = '0;
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (valid[cbo_index][w] && (sram_rtag_w[w] == cbo_tag)) cbo_way_hit[w] = 1'b1;
    end
    cbo_hit = |cbo_way_hit;
    cbo_way = '0;
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (cbo_way_hit[w]) cbo_way = w[WAY_BITS-1:0];
    end
  end

  assign cbo_ready = (state == ST_RUN) && !cbo_pending_q && !inv_pending_q &&
                     !snoop_all_pend_q &&
                     !flush_valid && !have_oldest && !rd_pending && !hit_resp_valid_r;

  // The line the install in progress will write: the refill bytes with every
  // store waiter's bytes merged in. A slot is live when it lies in the FIFO
  // window [head, head+cnt); the WIDX_BITS-wide difference wraps modulo W.
  logic [LINE_BITS-1:0] inst_line_data;
  logic                 inst_dirty;
  logic [W-1:0]         inst_waiter_st_c;
  always_comb begin
    inst_waiter_st_c = '0;
    inst_dirty       = 1'b0;
    for (int unsigned k = 0; k < W; k++) begin
      if (((k[WIDX_BITS-1:0] - whead[inst_idx]) < wcnt[inst_idx][WIDX_BITS-1:0]) &&
          wwe[inst_idx][k] && !READ_ONLY) begin
        inst_waiter_st_c[k] = 1'b1;
        inst_dirty          = 1'b1;
      end
    end
    for (int unsigned wd = 0; wd < WORDS_PER_LINE; wd++) begin
      logic [CPU_DATA_WIDTH-1:0] wd_v;
      wd_v = e_data[inst_idx][wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH];
      for (int unsigned k = 0; k < W; k++) begin
        if (inst_waiter_st_c[k] && (wword[inst_idx][k] == WORD_IDX_BITS'(wd))) begin
          for (int unsigned b = 0; b < CPU_BYTES; b++) begin
`ifdef MOSAIC_CACHE_MUTANT_STORE_MASK_DROP
            // MUTANT (V-062 control): every byte lane of a store waiter is
            // written whatever `wmask` says, so a partial store clobbers the
            // bytes it did not select -- "losing byte enables".
            wd_v[8*b +: 8] = wdata[inst_idx][k][8*b +: 8];
`else
            if (wmask[inst_idx][k][b]) begin
              wd_v[8*b +: 8] = wdata[inst_idx][k][8*b +: 8];
            end
`endif
          end
        end
      end
      inst_line_data[wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH] = wd_v;
    end
  end

  // ------------------------------------------------ single 1RW data SRAM control
  // Every data array read/write across ST_RUN (load hit, store hit, cbo.zero,
  // writeback entry), ST_INSTALL, and ST_FLUSH_SCAN is mutually exclusive and
  // shares a single 1RW port per way (`RD_ADDR == WR_ADDR == data_sram_set_c`).
  logic                   data_sram_we_c;
  logic                   data_sram_re_c;
  logic [INDEX_BITS-1:0]  data_sram_set_c;
  logic [WAY_BITS-1:0]    data_sram_way_c;
  logic [LINE_BITS-1:0]   data_sram_wdata_c;
  logic [LINE_BYTES-1:0]  data_sram_wbe_c;
  logic                   data_cbo_zero_c;

  assign data_cbo_zero_c   = (state == ST_RUN) && !inv_pending_q && cbo_pending_q &&
                             (cbo_op_q == CBO_ZERO) && !CboZeroNop && cbo_hit;
  assign data_sram_wdata_c = (state == ST_INSTALL) ? inst_line_data
                           : data_cbo_zero_c       ? {LINE_BITS{1'b0}}
                           :                         {WORDS_PER_LINE{cpu_req_wdata}};

  always_comb begin
    data_sram_we_c    = 1'b0;
    data_sram_re_c    = 1'b0;
    data_sram_set_c   = req_index;
    data_sram_way_c   = '0;
    data_sram_wbe_c   = {LINE_BYTES{1'b0}};

    if ((state == ST_INSTALL) && !legacy_inst_abort_c) begin
      data_sram_we_c  = 1'b1;
      data_sram_set_c = inst_set;
      data_sram_way_c = inst_way;
      data_sram_wbe_c = {LINE_BYTES{1'b1}};
    end else if (state == ST_FLUSH_SCAN) begin
      if ((flush_set != (INDEX_BITS + 1)'(SETS)) &&
          valid[flush_set[INDEX_BITS-1:0]][flush_way[WAY_BITS-1:0]] &&
          dirty[flush_set[INDEX_BITS-1:0]][flush_way[WAY_BITS-1:0]]) begin
        data_sram_re_c  = 1'b1;
        data_sram_set_c = flush_set[INDEX_BITS-1:0];
      end
    end else if (state == ST_RUN) begin
      if (inv_pending_q) begin
        if (inv_hit && dirty[inv_idx][inv_way] && !READ_ONLY) begin
          data_sram_re_c  = 1'b1;
          data_sram_set_c = inv_idx;
        end
      end else if (cbo_pending_q) begin
        if ((cbo_op_q == CBO_ZERO) && !CboZeroNop && cbo_hit) begin
          data_sram_we_c  = 1'b1;
          data_sram_set_c = cbo_index;
          data_sram_way_c = cbo_way;
          data_sram_wbe_c = {LINE_BYTES{1'b1}};
        end else if (cbo_hit && dirty[cbo_index][cbo_way] && !READ_ONLY &&
                     ((cbo_op_q == CBO_CLEAN) || (cbo_op_q == CBO_FLUSH) ||
                      ((cbo_op_q == CBO_INVAL) && CboInvalAsClean))) begin
          data_sram_re_c  = 1'b1;
          data_sram_set_c = cbo_index;
        end
      end else if (inst_need_wb_c) begin
        data_sram_re_c  = 1'b1;
        data_sram_set_c = oldest_set;
      end else if (cpu_accept_c && hit_c && !is_icache_store) begin
        if (!READ_ONLY && cpu_req_we) begin
          data_sram_we_c  = 1'b1;
          data_sram_set_c = req_index;
          data_sram_way_c = hit_way;
          for (int unsigned wd = 0; wd < WORDS_PER_LINE; wd++) begin
            if (req_word == WORD_IDX_BITS'(wd)) begin
              data_sram_wbe_c[wd * CPU_BYTES +: CPU_BYTES] = cpu_req_wmask;
            end
          end
        end else if (!cpu_req_we) begin
          data_sram_re_c  = 1'b1;
          data_sram_set_c = req_index;
        end
      end
    end
  end

  // Single decoded write port for valid/dirty/rr metadata arrays
  logic                  meta_val_we_c, meta_val_d_c;
  logic                  meta_dir_we_c, meta_dir_d_c;
  logic                  meta_rr_we_c;
  logic [WAY_BITS-1:0]   meta_rr_d_c;
  logic [INDEX_BITS-1:0] meta_set_c;
  logic [WAY_BITS-1:0]   meta_way_c;
  always_comb begin
    meta_val_we_c = 1'b0;
    meta_val_d_c  = 1'b0;
    meta_dir_we_c = 1'b0;
    meta_dir_d_c  = 1'b0;
    meta_rr_we_c  = 1'b0;
    meta_rr_d_c   = '0;
    meta_set_c    = req_index;
    meta_way_c    = hit_way;

    case (state)
      ST_RUN: begin
        if (cpu_accept_c && hit_c && !READ_ONLY && cpu_req_we) begin
          meta_dir_we_c = 1'b1;
          meta_dir_d_c  = 1'b1;
          meta_set_c    = req_index;
          meta_way_c    = hit_way;
        end else if (data_cbo_zero_c) begin
          meta_dir_we_c = 1'b1;
          meta_dir_d_c  = 1'b1;
          meta_set_c    = cbo_index;
          meta_way_c    = cbo_way;
        end
      end
      ST_WB: begin
        if (mem_req_ready) begin
          meta_dir_we_c = 1'b1;
          meta_dir_d_c  = 1'b0;
          meta_set_c    = inst_set;
          meta_way_c    = inst_way;
        end
      end
      ST_INSTALL: begin
        if (!legacy_inst_abort_c) begin
          meta_val_we_c = 1'b1;
          meta_val_d_c  = 1'b1;
          meta_dir_we_c = 1'b1;
          meta_dir_d_c  = inst_dirty && !READ_ONLY;
          meta_rr_we_c  = 1'b1;
          meta_rr_d_c   = (inst_way == WAY_BITS'(WAYS - 1)) ? '0 : (inst_way + WAY_BITS'(1));
          meta_set_c    = inst_set;
          meta_way_c    = inst_way;
        end
      end
      ST_FLUSH_SCAN: begin
        if ((flush_set != (INDEX_BITS + 1)'(SETS)) &&
            !(valid[flush_set[INDEX_BITS-1:0]][flush_way[WAY_BITS-1:0]] &&
              dirty[flush_set[INDEX_BITS-1:0]][flush_way[WAY_BITS-1:0]])) begin
          meta_val_we_c = 1'b1;
          meta_val_d_c  = 1'b0;
          meta_dir_we_c = 1'b1;
          meta_dir_d_c  = 1'b0;
          meta_set_c    = flush_set[INDEX_BITS-1:0];
          meta_way_c    = flush_way[WAY_BITS-1:0];
        end
      end
      ST_FLUSH_WB: begin
        if (mem_req_ready) begin
          meta_val_we_c = 1'b1;
          meta_val_d_c  = 1'b0;
          meta_dir_we_c = 1'b1;
          meta_dir_d_c  = 1'b0;
          meta_set_c    = flush_set[INDEX_BITS-1:0];
          meta_way_c    = flush_way[WAY_BITS-1:0];
        end
      end
      ST_INV_WB: begin
        if (mem_req_ready) begin
          meta_dir_we_c = 1'b1;
          meta_dir_d_c  = 1'b0;
          meta_set_c    = inv_idx;
          meta_way_c    = inv_way;
        end
      end
      ST_INV_DROP: begin
        meta_val_we_c = 1'b1;
        meta_val_d_c  = 1'b0;
        meta_dir_we_c = 1'b1;
        meta_dir_d_c  = 1'b0;
        meta_set_c    = inv_idx;
        meta_way_c    = inv_way;
      end
      ST_CBO_WB_CLEAN, ST_CBO_WB_FLUSH: begin
        if (mem_req_ready) begin
          meta_dir_we_c = 1'b1;
          meta_dir_d_c  = 1'b0;
          meta_set_c    = cbo_index;
          meta_way_c    = cbo_way;
        end
      end
      ST_CBO_DROP: begin
        meta_val_we_c = 1'b1;
        meta_val_d_c  = 1'b0;
        meta_dir_we_c = 1'b1;
        meta_dir_d_c  = 1'b0;
        meta_set_c    = cbo_index;
        meta_way_c    = cbo_way;
      end
      default: ;
    endcase
  end

  logic [TAG_WIDTH-1:0] inst_new_tag_c;
  assign inst_new_tag_c = e_line[inst_idx][ADDR_WIDTH-1:OFFSET_BITS+INDEX_BITS];

  // ------------------------------------------------ 1D per-way SRAM instances
  // Clock-only UNRESET 1D per-way storage arrays: 1RW synchronous data SRAM
  // and 1R1W shared-index tag SRAM per way (`[RegisterHasNoReset]` clean).
  // Under `USE_ICS55_HARD_SRAM=1` (SETS=256, LINE_BITS=512), data maps to
  // 4x `ics55_ecos_sram_256x128_m4` per way (16x for 4-way = 64 KiB).
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_ics55_tag_param;
  assign unused_ics55_tag_param = USE_ICS55_TAG_SRAM;
  /* verilator lint_on UNUSEDSIGNAL */
  for (genvar w = 0; w < WAYS; w++) begin : g_way
    (* ram_style = "block" *) logic [TAG_WIDTH-1:0] way_tag_q  [SETS];
    logic                 way_data_we_c;
    logic                 way_tag_we_c;

    assign way_data_we_c = data_sram_we_c && (data_sram_way_c == WAY_BITS'(w));
    assign way_tag_we_c  = (state == ST_INSTALL) && !legacy_inst_abort_c && (inst_way == WAY_BITS'(w));

    if (USE_ICS55_HARD_SRAM && (SETS == 256) && (LINE_BITS == 512)) begin : g_ics55_data
      for (genvar sl = 0; sl < 4; sl++) begin : g_slice
        w4_sram_1rw_ics55 #(
          .DEPTH         (256),
          .DATA_W        (128),
          .USE_HARD_SRAM (1'b1)
        ) u_data_256x128 (
          .clk_i   (clk),
          .ce_i    (way_data_we_c || data_sram_re_c),
          .we_i    (way_data_we_c),
          .wmask_i (data_sram_wbe_c[sl * 16 +: 16]),
          .addr_i  (data_sram_set_c),
          .wdata_i (data_sram_wdata_c[sl * 128 +: 128]),
          .rdata_o (sram_rdata_w[w][sl * 128 +: 128])
        );
      end
    end else begin : g_behav_data
      (* ram_style = "block" *) logic [LINE_BITS-1:0] way_data_q [SETS];
      logic [LINE_BITS-1:0] rdata_q;

      always_ff @(posedge clk) begin : g_data_sram
        for (int unsigned b = 0; b < LINE_BYTES; b++) begin
          if (way_data_we_c && data_sram_wbe_c[b]) begin
            way_data_q[data_sram_set_c][b*8 +: 8] <= data_sram_wdata_c[b*8 +: 8];
          end
        end
        if (!way_data_we_c && data_sram_re_c) begin
          rdata_q <= way_data_q[data_sram_set_c];
        end
      end

      assign sram_rdata_w[w] = rdata_q;
    end

    always_ff @(posedge clk) begin : g_tag_sram
      if (way_tag_we_c) begin
        way_tag_q[tag_sram_set_c] <= inst_new_tag_c;
      end
    end

    assign sram_rtag_w[w]  = way_tag_q[tag_sram_set_c];
  end

  // Dedicated UNRESET always_ff for bulk MSHR data/store buffers (Slang clean)
  always_ff @(posedge clk) begin : g_unreset_mshr_bufs
    if (cpu_accept_c && !hit_c && !is_icache_store) begin
      if (dup_room) begin
        wdata[dup_idx][ap_slot] <= cpu_req_wdata;
      end else if (free_found) begin
        wdata[free_idx][0] <= cpu_req_wdata;
      end
    end
    if (mem_resp_valid && rd_pending) begin
`ifdef MOSAIC_CACHE_MUTANT_FAULT_VALID
      e_data[rd_idx] <= mem_resp_rdata;
`else
      if (!mem_resp_fault) begin
        e_data[rd_idx] <= mem_resp_rdata;
      end
`endif
    end
    if ((state == ST_INSTALL) && !legacy_inst_abort_c) begin
      e_data[inst_idx] <= inst_line_data;
    end
  end

  // ------------------------------------------------------------------------
  // The victim of the install in progress, and its address/data.
  logic [ADDR_WIDTH-1:0] inst_victim_addr;
  logic [LINE_BITS-1:0]  inst_victim_data;
  logic [ADDR_WIDTH-1:0] flush_addr;
  logic [WAY_BITS-1:0]   wb_way_c;
  // A CBO's write transfer: the clean's or flush's write-back of the block it
  // names, or the whole-line write of zeros cbo.zero issues for a block that is
  // not resident.
  logic                  cbo_wb_active;
  logic                  cbo_zero_mem;
  assign cbo_wb_active    = (state == ST_CBO_WB_CLEAN) || (state == ST_CBO_WB_FLUSH);
  assign cbo_zero_mem     = (state == ST_CBO_ZERO_MEM);
  assign flush_addr       = {sram_rtag_w[flush_way[WAY_BITS-1:0]],
                             flush_set[INDEX_BITS-1:0], {OFFSET_BITS{1'b0}}};
  assign wb_way_c         = (state == ST_FLUSH_WB) ? flush_way[WAY_BITS-1:0]
                          : (state == ST_INV_WB)   ? inv_way
                          : cbo_wb_active          ? cbo_way
                          :                          inst_way;
  assign inst_victim_addr = {sram_rtag_w[wb_way_c], tag_sram_set_c, {OFFSET_BITS{1'b0}}};
  assign inst_victim_data = sram_rdata_w[wb_way_c];

  // The memory port: a refill read, or a write transfer.
  logic wb_active;
  assign wb_active = (state == ST_WB) || (state == ST_FLUSH_WB) || (state == ST_INV_WB) ||
                     cbo_wb_active || cbo_zero_mem;

  assign mem_req_valid = wb_active ||
                         (rd_issue_valid && !rd_pending && !inst_avail &&
                          !snoop_all_pend_q && (state == ST_RUN));
  assign mem_req_we    = wb_active;
  assign mem_req_addr  = cbo_zero_mem ? cbo_line_addr
                       : wb_active      ? inst_victim_addr
                       :                  rd_addr_eff;
`ifdef MOSAIC_CACHE_MUTANT_DIRTY_DROP
  // MUTANT: the eviction is issued, but with zeroed data, so the dirty bytes
  // never reach memory.
  assign mem_req_wdata = {LINE_BITS{1'b0}};
`else
  assign mem_req_wdata = cbo_zero_mem ? {LINE_BITS{1'b0}} : inst_victim_data;
`endif

  // -------------------------------------------------------------- responses
  // One response per cycle: the hit register wins, a drained waiter waits.
  logic [LINE_BITS-1:0]      hit_resp_line_c;
  logic [CPU_DATA_WIDTH-1:0] hit_resp_data_c;
  always_comb begin
    hit_resp_line_c = sram_rdata_w[hit_resp_way_r];
    hit_resp_data_c = {CPU_DATA_WIDTH{1'b0}};
    if (!hit_resp_fault_r && !hit_resp_is_store_r) begin
      for (int unsigned wd = 0; wd < WORDS_PER_LINE; wd++) begin
        if (hit_resp_word_r == WORD_IDX_BITS'(wd)) begin
          hit_resp_data_c = hit_resp_line_c[wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH];
        end
      end
    end
  end

  logic                      drain_valid;
  logic [CPU_DATA_WIDTH-1:0] drain_rdata;
  logic                      drain_fault;
  logic [WIDX_BITS-1:0]      drain_slot;
  always_comb begin
    drain_valid = 1'b0;
    drain_rdata = '0;
    drain_fault = 1'b0;
    drain_slot  = '0;
    if (have_oldest && (wcnt[oldest_idx] != {WCNT_BITS{1'b0}}) &&
        (e_fault[oldest_idx] || e_installed[oldest_idx]) && !hit_resp_valid_r) begin
      drain_valid = 1'b1;
      drain_fault = e_fault[oldest_idx];
`ifdef MOSAIC_CACHE_MUTANT_WRONG_WAITER
      // MUTANT: every waiter on a coalesced line is answered from the FIFO's
      // first slot, so a request that joined an in-flight miss gets another
      // requester's word -- "a coalesced response delivered to the wrong
      // requester".
      drain_slot  = '0;
`else
      drain_slot  = whead[oldest_idx];
`endif
      if (!drain_fault) begin
        for (int unsigned wd = 0; wd < WORDS_PER_LINE; wd++) begin
          if (wword[oldest_idx][drain_slot] == WORD_IDX_BITS'(wd)) begin
            drain_rdata = e_data[oldest_idx][wd * CPU_DATA_WIDTH +: CPU_DATA_WIDTH];
          end
        end
      end
    end
  end

  assign cpu_resp_valid = hit_resp_valid_r || drain_valid;
  assign cpu_resp_fault = hit_resp_valid_r ? hit_resp_fault_r : drain_fault;
  assign cpu_resp_rdata = hit_resp_valid_r ? hit_resp_data_c  : drain_rdata;
`ifdef MOSAIC_CACHE_MUTANT_RESPONSE_ID
  assign cpu_resp_id_o =
    ((hit_resp_valid_r ? hit_resp_id_r : wid[oldest_idx][drain_slot]) == ID_WIDTH'(1))
      ? '0 : (hit_resp_valid_r ? hit_resp_id_r : wid[oldest_idx][drain_slot]);
`else
  assign cpu_resp_id_o = hit_resp_valid_r ? hit_resp_id_r : wid[oldest_idx][drain_slot];
`endif
  assign cpu_resp_epoch_o = hit_resp_valid_r ? hit_resp_epoch_r : wepoch[oldest_idx][drain_slot];

  logic drain_line_valid_c;
  assign drain_line_valid_c = drain_valid && !drain_fault && !wwe[oldest_idx][drain_slot];
  assign cpu_resp_line_valid_o = hit_resp_valid_r ? (hit_resp_line_valid_r && !hit_resp_fault_r)
                                                  : drain_line_valid_c;
  assign cpu_resp_line_o       = hit_resp_valid_r ? hit_resp_line_c    : e_data[oldest_idx];
  assign cpu_resp_line_pa_o    = hit_resp_valid_r ? hit_resp_line_pa_r : e_line[oldest_idx];

  // The oldest entry, once installed or faulted, frees as soon as its last
  // waiter has been answered. `drain_free_c` is that last cycle.
  logic drain_free_c;
  assign drain_free_c = drain_valid && (wcnt[oldest_idx] == WCNT_BITS'(1));

  // ------------------------------------------------------------------ flush
  assign flush_ready = (state == ST_RUN) && !have_oldest && !rd_pending &&
                       !hit_resp_valid_r && !inv_pending_q && !cbo_pending_q &&
                       !snoop_all_pend_q;
  assign flush_busy  = (state == ST_FLUSH_SCAN) || (state == ST_FLUSH_WB);

  // ------------------------------------------------------------- debug view
  assign dbg_valid = valid[dbg_index][dbg_way];
  assign dbg_dirty = dirty[dbg_index][dbg_way];
  assign dbg_tag   = {TAG_WIDTH{1'b0}};
  assign dbg_data  = {LINE_BITS{1'b0}};

  // ------------------------------------------------------------ outstanding
  logic [ENT_CNT_BITS:0] outstanding_sum;
  always_comb begin
    outstanding_sum = '0;
    for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
      if (e_valid[i]) outstanding_sum = outstanding_sum + {{ENT_CNT_BITS{1'b0}}, 1'b1};
    end
  end
  assign o_outstanding = outstanding_sum[ENT_CNT_BITS-1:0];

`ifdef TOP0_L1D_CACHE_FORMAL_OBS
  assign f_b_st_wr_valid_o      = 2'b00;
  assign f_b0_st_wr_pa_o        = {ADDR_WIDTH{1'b0}};
  assign f_b1_st_wr_pa_o        = {ADDR_WIDTH{1'b0}};
  assign f_skid_valid_o         = 1'b0;
  assign f_skid_pa_o            = {ADDR_WIDTH{1'b0}};
  assign f_leg_state_o          = state;
  assign f_leg_inv_pend_o       = inv_pending_q;
  assign f_leg_snoop_all_pend_o = snoop_all_pend_q;
  always_comb begin
    f_leg_any_valid_o = 1'b0;
    for (int unsigned s = 0; s < SETS; s++) begin
      if (|valid[s]) f_leg_any_valid_o = 1'b1;
    end
  end
`endif

  // ---------------------------------------------------------------- FSM
  always_ff @(posedge clk) begin
    ev_hit       <= 1'b0;
    ev_miss      <= 1'b0;
    ev_coalesce  <= 1'b0;
    ev_refill    <= 1'b0;
    ev_writeback <= 1'b0;
    ev_fault     <= 1'b0;
    ev_evict_o   <= 1'b0;
    flush_done   <= 1'b0;
    cbo_done     <= 1'b0;

    if (rst) begin
      state            <= ST_RUN;
      valid            <= '0;
      dirty            <= '0;
      rr               <= '0;
      rd_pending       <= 1'b0;
      rd_idx           <= '0;
      inst_idx         <= '0;
      inst_way         <= '0;
      flush_set        <= '0;
      flush_way        <= '0;
      inv_pending_q      <= 1'b0;
      inv_addr_q         <= '0;
      snoop_all_pend_q   <= 1'b0;
      flush_from_snoop_q <= 1'b0;
      cbo_pending_q    <= 1'b0;
      cbo_op_q         <= '0;
      cbo_addr_q       <= '0;
      hit_resp_valid_r      <= 1'b0;
      hit_resp_fault_r      <= 1'b0;
      hit_resp_is_store_r   <= 1'b0;
      hit_resp_way_r        <= '0;
      hit_resp_word_r       <= '0;
      hit_resp_id_r         <= '0;
      hit_resp_epoch_r      <= '0;
      hit_resp_line_valid_r <= 1'b0;
      hit_resp_line_pa_r    <= '0;
      ev_evict_o            <= 1'b0;
      ev_evict_pa_o         <= '0;
      for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
        e_valid[i]     <= 1'b0;
        e_line[i]      <= '0;
        e_issued[i]    <= 1'b0;
        e_ready[i]     <= 1'b0;
        e_fault[i]     <= 1'b0;
        e_installed[i] <= 1'b0;
        e_snooped[i]   <= 1'b0;
        whead[i]       <= '0;
        wcnt[i]        <= '0;
        for (int unsigned k = 0; k < W; k++) begin
          wword[i][k]  <= '0;
          wwe[i][k]    <= 1'b0;
          wmask[i][k]  <= '0;
          wid[i][k]    <= '0;
          wepoch[i][k] <= '0;
        end
      end
      // way_data_q, way_tag_q, e_data and wdata live in unreset always_ff blocks.
    end else begin
      // ---------------------------------------------------- hit response
      if (cpu_accept_c && (is_icache_store || hit_c)) begin
        hit_resp_id_r    <= cpu_req_id_i;
        hit_resp_epoch_r <= cpu_req_epoch_i;
      end
      if (cpu_accept_c && is_icache_store) begin
        hit_resp_valid_r      <= 1'b1;
        hit_resp_fault_r      <= 1'b1;
        hit_resp_is_store_r   <= 1'b1;
        hit_resp_line_valid_r <= 1'b0;
      end else if (cpu_accept_c && hit_c) begin
        hit_resp_valid_r      <= 1'b1;
        hit_resp_fault_r      <= 1'b0;
        hit_resp_is_store_r   <= cpu_req_we;
        hit_resp_way_r        <= hit_way;
        hit_resp_word_r       <= req_word;
        hit_resp_line_valid_r <= !cpu_req_we && !(!READ_ONLY && (snoop_valid_i || snoop_all_i));
        hit_resp_line_pa_r    <= req_line;
      end else if (hit_resp_valid_r) begin
        hit_resp_valid_r      <= 1'b0;
        hit_resp_line_valid_r <= 1'b0;
      end

      // ---------------------------------------------------- metadata single-port write
      if (meta_val_we_c) valid[meta_set_c][meta_way_c] <= meta_val_d_c;
      if (meta_dir_we_c) dirty[meta_set_c][meta_way_c] <= meta_dir_d_c;
      if (meta_rr_we_c)  rr[meta_set_c]                <= meta_rr_d_c;

      // ---------------------------------------------------- miss allocation
      if (cpu_accept_c && !hit_c && !is_icache_store) begin
        if (dup_room) begin
          wword[dup_idx][ap_slot]   <= req_word;
          wwe[dup_idx][ap_slot]     <= cpu_req_we;
          wmask[dup_idx][ap_slot]   <= cpu_req_wmask;
          wid[dup_idx][ap_slot]     <= cpu_req_id_i;
          wepoch[dup_idx][ap_slot]  <= cpu_req_epoch_i;
          wcnt[dup_idx]             <= wcnt[dup_idx] + {{(WCNT_BITS-1){1'b0}}, 1'b1};
        end else if (free_found) begin
          e_valid[free_idx]     <= 1'b1;
          e_line[free_idx]      <= req_line;
          e_issued[free_idx]    <= 1'b0;
          e_ready[free_idx]     <= 1'b0;
          e_fault[free_idx]     <= 1'b0;
          e_installed[free_idx] <= 1'b0;
          e_snooped[free_idx]   <= 1'b0;
          whead[free_idx]       <= '0;
          wcnt[free_idx]        <= {{(WCNT_BITS-1){1'b0}}, 1'b1};
          wword[free_idx][0]    <= req_word;
          wwe[free_idx][0]      <= cpu_req_we;
          wmask[free_idx][0]    <= cpu_req_wmask;
          wid[free_idx][0]      <= cpu_req_id_i;
          wepoch[free_idx][0]   <= cpu_req_epoch_i;
        end
      end

      // ------------------------------------------------ waiter drain / free
      if (drain_valid) begin
        whead[oldest_idx] <= whead[oldest_idx] + 1'b1;
        wcnt[oldest_idx]  <= wcnt[oldest_idx] - {{(WCNT_BITS-1){1'b0}}, 1'b1};
        if (drain_free_c) e_valid[oldest_idx] <= 1'b0;
      end

      // ------------------------------------------------ snoop & invalidate
      // Coherent snoop invalidation on legacy blocking L1D (DUAL_BANK_EN==0):
      // discard & re-fetch any matching in-flight MSHR and trigger line invalidation.
      if (!READ_ONLY && (snoop_valid_i || snoop_all_i)) begin
        for (int unsigned i = 0; i < MSHR_ENTRIES; i++) begin
          if (e_valid[i] && !e_installed[i] && !e_fault[i] &&
              (snoop_all_i || (e_line[i] == snoop_line_c))) begin
            if (e_ready[i]) begin
              e_ready[i]   <= 1'b0;
              e_issued[i]  <= 1'b0;
              e_snooped[i] <= 1'b0;
            end else if (e_issued[i]) begin
              e_snooped[i] <= 1'b1;
            end
          end
        end
      end
`ifdef MOSAIC_CACHE_MUTANT_P0_6_DROP_LEGACY_SNOOP
      // NEGATIVE CONTROL (P0-6): drop colliding snoop_valid_i and skip snoop_all_i resident scan.
      if ((inv_valid || (!READ_ONLY && snoop_valid_i)) && !inv_pending_q) begin
        inv_pending_q <= 1'b1;
        inv_addr_q    <= inv_valid ? inv_addr : snoop_addr_i;
      end
`else
      // Wave 24 P0-6: Promote any snoop_all_i OR colliding snoop_valid_i (arriving while
      // inv_pending_q==1 or simultaneously with local AMO inv_valid) to sticky
      // snoop_all_pend_q so ST_FLUSH_SCAN reliably flushes/invalidates all resident lines.
      if (!READ_ONLY && (snoop_all_i || (snoop_valid_i && (inv_pending_q || inv_valid)))) begin
        snoop_all_pend_q <= 1'b1;
      end
      if ((inv_valid || (!READ_ONLY && snoop_valid_i && !snoop_all_i)) && !inv_pending_q) begin
        inv_pending_q <= 1'b1;
        inv_addr_q    <= inv_valid ? inv_addr : snoop_addr_i;
      end
`endif

      // ------------------------------------------------ cache-block operation
      // Latched only when the cache is quiescent (`cbo_ready`), so the operation
      // cannot interleave with a refill of the same line.
      if (cbo_valid && cbo_ready) begin
        cbo_pending_q <= 1'b1;
        cbo_op_q      <= cbo_op;
        cbo_addr_q    <= cbo_addr;
      end

      // ------------------------------------------------------------- memory
      if (mem_req_valid && mem_req_ready && !wb_active) begin
        rd_pending             <= 1'b1;
        rd_idx                 <= rd_issue_idx;
        e_issued[rd_issue_idx] <= 1'b1;
        if (!READ_ONLY && (snoop_valid_i || snoop_all_i) &&
            (snoop_all_i || (e_line[rd_issue_idx] == snoop_line_c))) begin
          e_snooped[rd_issue_idx] <= 1'b1;
        end
      end
      if (mem_resp_valid && rd_pending) begin
        logic snoop_hit_rd_v;
        snoop_hit_rd_v = e_snooped[rd_idx] ||
                         (!READ_ONLY && (snoop_valid_i || snoop_all_i) &&
                          (snoop_all_i || (e_line[rd_idx] == snoop_line_c)));
        rd_pending <= 1'b0;
        if (snoop_hit_rd_v) begin
          e_issued[rd_idx]  <= 1'b0;
          e_snooped[rd_idx] <= 1'b0;
        end else if (mem_resp_fault) begin
`ifdef MOSAIC_CACHE_MUTANT_FAULT_VALID
          // MUTANT: a faulted refill is still installed as if it had succeeded.
          e_ready[rd_idx] <= 1'b1;
          e_fault[rd_idx] <= 1'b0;
`else
          e_fault[rd_idx] <= 1'b1;
          ev_fault        <= 1'b1;
`endif
        end else begin
          e_ready[rd_idx] <= 1'b1;
        end
      end

      // ------------------------------------------------------- trace pulses
      if (cpu_accept_c && hit_c && !is_icache_store) ev_hit <= 1'b1;
      if (cpu_accept_c && !hit_c && !is_icache_store) begin
        ev_miss <= 1'b1;
        if (dup_room) ev_coalesce <= 1'b1;
      end

      // -------------------------------------------------------------- FSM
      case (state)
        ST_RUN: begin
          if (inv_pending_q) begin
            if (inv_hit) begin
              // A dirty copy must reach memory before its tag is dropped, or
              // the atomic's own write would be the only survivor and the
              // cache's unflushed bytes would be lost.
              if (dirty[inv_idx][inv_way] && !READ_ONLY) begin
                state <= ST_INV_WB;
              end else begin
                state <= ST_INV_DROP;
              end
            end else begin
              inv_pending_q <= 1'b0;   // nothing cached for this line
            end
          end else if (cbo_pending_q) begin
            // ------------------------------------------------- cache-block op
            // Each arm performs the ratified operation and then pulses
            // `cbo_done` for exactly one cycle (directly for a no-op, or from
            // the state that completes the operation).
            case (cbo_op_q)
              CBO_INVAL: begin
                if (CboInvalAsClean) begin
                  // NEGATIVE CONTROL: an invalidate performed as a clean.
                  if (cbo_hit && dirty[cbo_index][cbo_way] && !READ_ONLY) begin
                    state <= ST_CBO_WB_CLEAN;
                  end else begin
                    cbo_pending_q <= 1'b0;
                    cbo_done      <= 1'b1;
                  end
                end else if (cbo_hit) begin
                  state <= ST_CBO_DROP;      // no write transfer, by definition
                end else begin
                  cbo_pending_q <= 1'b0;
                  cbo_done      <= 1'b1;
                end
              end
              CBO_CLEAN: begin
                if (cbo_hit && dirty[cbo_index][cbo_way] && !READ_ONLY) begin
                  state <= ST_CBO_WB_CLEAN;  // write it back, keep the copy
                end else begin
                  cbo_pending_q <= 1'b0;
                  cbo_done      <= 1'b1;
                end
              end
              CBO_FLUSH: begin
                if (cbo_hit && dirty[cbo_index][cbo_way] && !READ_ONLY) begin
                  state <= ST_CBO_WB_FLUSH;  // clean, then drop
                end else if (cbo_hit) begin
                  state <= ST_CBO_DROP;
                end else begin
                  cbo_pending_q <= 1'b0;
                  cbo_done      <= 1'b1;
                end
              end
              CBO_ZERO: begin
                if (CboZeroNop) begin
                  // NEGATIVE CONTROL: zeros are never stored.
                  cbo_pending_q <= 1'b0;
                  cbo_done      <= 1'b1;
                end else if (cbo_hit) begin
                  // The block is resident: zero it in place (via the 1RW SRAM
                  // write block) and dirty it, so the zeros reach memory on the
                  // line's own write-back exactly as a store's bytes would.
                  ev_evict_o                   <= 1'b1;
                  ev_evict_pa_o                <= cbo_line_addr;
                  cbo_pending_q <= 1'b0;
                  cbo_done      <= 1'b1;
                end else begin
                  // No copy to zero: write the whole block of zeros to memory.
                  state <= ST_CBO_ZERO_MEM;
                end
              end
            endcase
          end else if (!READ_ONLY && snoop_all_pend_q && !rd_pending && !hit_resp_valid_r) begin
            flush_set          <= '0;
            flush_way          <= '0;
            flush_from_snoop_q <= 1'b1;
            snoop_all_pend_q   <= 1'b0;
            state              <= ST_FLUSH_SCAN;
          end else if (inst_avail) begin
            inst_idx <= oldest_idx;
            inst_way <= rr[oldest_set];
            // A dirty victim must reach memory before the install reuses its way.
            if (valid[oldest_set][rr[oldest_set]] && dirty[oldest_set][rr[oldest_set]] &&
                !READ_ONLY) begin
              state <= ST_WB;
            end else begin
              state <= ST_INSTALL;
            end
          end else if (flush_valid && !have_oldest && !rd_pending && !hit_resp_valid_r) begin
            flush_set          <= '0;
            flush_way          <= '0;
            flush_from_snoop_q <= 1'b0;
            state              <= ST_FLUSH_SCAN;
          end
        end

        ST_WB: begin
          if (mem_req_ready) begin
            ev_writeback <= 1'b1;
            state        <= ST_INSTALL;
          end
        end

        ST_INSTALL: begin
          if (!legacy_inst_abort_c) begin
            if (valid[inst_set][inst_way]) begin
              ev_evict_o    <= 1'b1;
              ev_evict_pa_o <= {sram_rtag_w[inst_way], inst_set, {OFFSET_BITS{1'b0}}};
            end
            e_installed[inst_idx] <= 1'b1;
            ev_refill             <= 1'b1;
          end
          state <= ST_RUN;
        end

        ST_FLUSH_SCAN: begin
          if (flush_set == (INDEX_BITS + 1)'(SETS)) begin
            state <= ST_FLUSH_DONE;
          end else if (valid[flush_set[INDEX_BITS-1:0]][flush_way[WAY_BITS-1:0]] &&
                       dirty[flush_set[INDEX_BITS-1:0]][flush_way[WAY_BITS-1:0]]) begin
            state <= ST_FLUSH_WB;
          end else begin
            if (valid[flush_set[INDEX_BITS-1:0]][flush_way[WAY_BITS-1:0]]) begin
              ev_evict_o    <= 1'b1;
              ev_evict_pa_o <= flush_addr;
            end
            if (flush_way == (WAY_BITS+1)'(WAYS-1)) begin
              flush_way <= '0;
              flush_set <= flush_set + 1'b1;
            end else begin
              flush_way <= flush_way + 1'b1;
            end
          end
        end

        ST_FLUSH_WB: begin
          if (mem_req_ready) begin
            ev_writeback  <= 1'b1;
            ev_evict_o    <= 1'b1;
            ev_evict_pa_o <= flush_addr;
            if (flush_way == (WAY_BITS+1)'(WAYS-1)) begin
              flush_way <= '0;
              flush_set <= flush_set + 1'b1;
            end else begin
              flush_way <= flush_way + 1'b1;
            end
            state <= ST_FLUSH_SCAN;
          end
        end

        ST_INV_WB: begin
          if (mem_req_ready) begin
            ev_writeback <= 1'b1;
            state        <= ST_INV_DROP;
          end
        end

        ST_INV_DROP: begin
          ev_evict_o    <= 1'b1;
          ev_evict_pa_o <= {sram_rtag_w[inv_way], inv_idx, {OFFSET_BITS{1'b0}}};
          inv_pending_q <= 1'b0;
          state         <= ST_RUN;
        end

        // ------------------------------------------------ cache-block ops
        // A clean's write-back: the line stays valid and becomes clean, which is
        // the whole difference between a clean and a flush.
        ST_CBO_WB_CLEAN: begin
          if (mem_req_ready) begin
            ev_writeback  <= 1'b1;
            cbo_pending_q <= 1'b0;
            cbo_done      <= 1'b1;
            state         <= ST_RUN;
          end
        end

        // A flush's write-back: the data reaches memory and the line is dropped.
        ST_CBO_WB_FLUSH: begin
          if (mem_req_ready) begin
            ev_writeback <= 1'b1;
            state        <= ST_CBO_DROP;
          end
        end

        // An invalidate's drop, and a flush's second half: the tag goes, and no
        // write transfer is performed.
        ST_CBO_DROP: begin
          ev_evict_o    <= 1'b1;
          ev_evict_pa_o <= cbo_wb_addr;
          cbo_pending_q <= 1'b0;
          cbo_done      <= 1'b1;
          state         <= ST_RUN;
        end

        // cbo.zero for a block that is not resident: one whole-line write of
        // zeros to memory. Nothing is allocated, so a subsequent access still
        // sees the line as absent and refills it -- which is correct, because
        // the bytes it reads back are the zeros just written.
        ST_CBO_ZERO_MEM: begin
          if (mem_req_ready) begin
            if (!CboZeroNop) begin
              ev_evict_o    <= 1'b1;
              ev_evict_pa_o <= cbo_line_addr;
            end
            cbo_pending_q <= 1'b0;
            cbo_done      <= 1'b1;
            state         <= ST_RUN;
          end
        end

        ST_FLUSH_DONE: begin
          if (!flush_from_snoop_q) begin
            flush_done <= 1'b1;
          end
          flush_from_snoop_q <= 1'b0;
          state              <= ST_RUN;
        end

        default: state <= ST_RUN;
      endcase
    end
  end
    end
  endgenerate

endmodule

`resetall
