// ============================================================================
// mosaic_lsu_endpoint -- work package I-033: the ordered memory endpoint and
// the access-fault boundary.
//
// This is the module that turns "the pipeline wants to load or store" into
// "the memory system performed exactly one access". Everything about the
// misalignment policy, the size/sign handling and the fault reporting point
// lives here and nowhere else.
//
// --------------------------------------------------------------- the policy
//
// config/profiles/p0.json fixes the misalignment policy:
//
//     instruction_fetch: trap   load: trap   store: trap   atomic: trap
//
// so a misaligned access is a trap and **the memory system never sees it**. The
// check is made here, before a request leaves this module, for a reason that is
// not stylistic: the bring-up memory model assembles an unaligned access byte by
// byte and would happily serve it. If this module stopped checking, a misaligned
// load would silently succeed instead of trapping, and the negative control that
// catches exactly that would stop being able to catch it. The hart owns the
// check; the memory model deliberately does not.
//
// The precedence is fixed and tested: misalignment is decided from the address
// alone, so a misaligned access to an unmapped page reports the *misaligned*
// cause, not the access fault. That is the architecturally correct order for an
// implementation that traps on misalignment, and it is a behaviour a test can
// observe -- the same address accessed aligned faults with cause 5/7 and
// unaligned with cause 4/6.
//
// ------------------------------------------------------- one access at a time
//
// The endpoint holds exactly one outstanding memory transaction. That is the
// conservative start the plan asks for ("首先一次一个 normal-memory
// transaction"), and it makes the ordering contract trivially true: the order
// in which this module accepts requests is the order the memory system sees
// them, and there is no response reordering to reason about. I-043's MSHR and
// nonblocking responses come later and must not change the *architectural*
// order, only the concurrency.
//
// The handshake is valid/ready on both sides, with the payload held stable
// while `valid && !ready` -- the project-wide transport rule. A request is
// consumed on `req_valid_i && req_ready_o`; a response is consumed on
// `rsp_valid_o && rsp_ready_i`.
//
// ------------------------------------------------------------- byte lanes
//
// `mem_req_wdata` and `mem_rsp_rdata` carry a doubleword whose byte lanes are
// aligned to the *address*: the byte at `addr` is lane `addr[2:0]`. The strobes
// mark which lanes this access owns. That convention is what makes a byte store
// a byte store: the alternative -- always putting the data at lane 0 and
// letting the memory shift it -- puts the shift in the memory model, where a
// later cache would have to reimplement it.
//
// A load returns the doubleword it read; this module extracts the addressed
// lanes and performs the sign or zero extension, so the consumer sees the
// architectural value and never a lane.
//
// ------------------------------------------------------- the state machine
//
//   IDLE  --accept-->  REQ  --mem ready-->  WAIT  --mem response-->  DONE
//     |                                                               |
//     +--accept, misaligned--> (response built immediately)---> DONE  |
//                                                                     |
//                        IDLE  <--response accepted------------------+
//
// A misaligned access goes from IDLE to DONE without ever entering REQ, which
// is the structural statement of "the memory never sees it". A response is
// *held* in DONE until the consumer accepts it: the payload does not change and
// `rsp_valid_o` stays high, so a consumer that is busy costs cycles and never a
// result.
//
// The response is built in the cycle the memory answers and presented from the
// next one, i.e. the memory response sits on a register boundary. That is one
// deliberate beat of latency: it keeps this endpoint reusable behind a cache
// whose response arrives whenever it arrives, instead of putting the extraction
// shifter combinationally between the memory and the writeback path.
//
// ------------------------------------------------------ LR/SC (I-040)
//
// `lr` and `sc` are two access *classes* the request carries (`is_lr`/`is_sc`),
// not two accesses bolted onto the load/store path:
//
//   * an **LR** is the ordinary read path with one extra act on the memory
//     response: it establishes the hart's reservation on the granule containing
//     the address, and only if the read did not fault. Its response is the old
//     value, exactly as a load's.
//   * an **SC** is decided *before the memory is asked*. The reservation manager
//     answers combinationally, and:
//       - on a **miss** the endpoint never leaves `ST_IDLE` for `ST_REQ`: it
//         builds the response (rd = 1) and moves to `ST_DONE`. The memory system
//         does not see the instruction at all, which is the structural statement
//         of "an SC with no reservation does not write".
//       - on a **hit** it performs exactly one write beat -- `ST_REQ` presenting
//         the store data, `ST_WAIT` taking the acknowledgement -- and returns
//         rd = 0. The `ST_REQ`/`ST_WAIT` states are the *same* states an
//         ordinary store uses, so there is no separate write path to keep in
//         step, and the SC is one beat on the port by construction rather than
//         by a second rule.
//
// Reservation state belongs to the hart, not a physical endpoint. This module
// exports check/set/consume/write events to the central reservation manager.
// Cancellation clears architectural liveness but retains physical ownership
// until the old memory response and the endpoint result have both drained.
// ============================================================================

`ifndef MOSAIC_LSU_ENDPOINT_SV_
`define MOSAIC_LSU_ENDPOINT_SV_

/* verilator lint_off UNUSEDPARAM */
// The generated header declares one localparam per configuration knob for the
// whole project. This module names the subset it needs; the rest belong to other
// modules and are unused *here* by construction, not by omission.
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

module mosaic_lsu_endpoint #(
    localparam int unsigned PIPE_ID_W = mosaic_cfg_pkg::MOSAIC_LSU_UNITS <= 1
        ? 1 : $clog2(mosaic_cfg_pkg::MOSAIC_LSU_UNITS)
) (
    input  logic                          clk,
    input  logic                          rst,

    // ------------------------------------------------------- upstream (uop)
    // A load or store uop's memory request. `base + imm` is computed here, so
    // an ALU op and a memory op have the same shape in the issue queue and
    // neither waits for the other's resource.
    input  logic                          req_valid_i,
    output logic                          req_ready_o,
    input  mosaic_uop_pkg::lsu_req_t      req_i,
    // The PMA device attribute of this request (I-038). It rides beside the
    // packet rather than inside it because `lsu_req_t` is a frozen interface
    // (mosaic_uop_pkg's header) and the attribute is produced by the serializer
    // that owns the classification. It is latched with the transaction and
    // exported so a testbench can require every access presented to the memory
    // system to carry the attribute its address's region demands -- the signal a
    // coalescer keys on when it refuses to merge an MMIO access with RAM.
    input  logic                          req_dev_i,
    // Physical Memory Protection (I-044). The permission decision is made
    // outside this module -- the entries and the privilege state live in
    // mosaic_pmp and mosaic_csr -- but the *refusal* is taken here, in the same
    // place the misalignment refusal is taken: the response is built from the
    // address alone and the transaction never enters ST_REQ, which is the
    // structural statement of "a denied access has no side effect". The address
    // travels back out on `o_req_addr_o` so the check is made on this module's
    // own effective address rather than on a second copy of `base + imm`.
    output logic [63:0]                   o_req_addr_o,
    input  logic                          pmp_deny_i,
    // I-045: the architectural address this access reports when it faults. Once
    // Sv39 translation is in the path the memory port carries the *physical*
    // address while a load/store page fault, misaligned fault or access fault
    // reports the *virtual* one, so the two cannot be the same signal. The
    // caller supplies it and it is latched with the transaction, exactly like
    // `req_dev_i`. A caller with no translation drives it with `base + imm`.
    input  logic [63:0]                   req_tval_i,
    output logic                          rsp_valid_o,
    input  logic                          rsp_ready_o,
    output mosaic_uop_pkg::lsu_rsp_t      rsp_o,

    // ---------------------------------------------------- downstream (memory)
    // The core's port to the memory system. The request side is offered until
    // accepted; the response side completes the transaction.
    output logic                          mem_req_valid_o,
    input  logic                          mem_req_ready_i,
    output mosaic_uop_pkg::mem_req_t      mem_req_o,

    input  logic                          mem_rsp_valid_i,
    output logic                          mem_rsp_ready_o,
    input  mosaic_uop_pkg::mem_rsp_t      mem_rsp_i,

    input  logic [PIPE_ID_W-1:0]           pipe_id_i,
    output logic [PIPE_ID_W-1:0]           o_pipe_id,
    output logic                          o_live,
    input  logic                          res_hit_i,
    output logic                          res_set_valid_o,
    output logic [63:0]                   res_set_addr_o,
    output logic                          res_check_valid_o,
    output logic [63:0]                   res_check_addr_o,
    output logic                          res_consume_o,
    output logic                          res_own_write_valid_o,
    output logic [63:0]                   res_own_write_addr_o,
    output logic [3:0]                    res_own_write_bytes_o,
    input  logic                          flush_i,

    // ------------------------------------------------------------ observability
    output logic                          o_busy,
    output logic [31:0]                   o_load_ctr,
    output logic [31:0]                   o_store_ctr,
    output logic [31:0]                   o_txn_ctr,          // requests offered to memory
    output logic [31:0]                   o_misaligned_ctr,
    output logic [31:0]                   o_access_fault_ctr,
    output logic [31:0]                   o_rsp_ctr,
    // The last fault reported, so a test can compare the cause/tval pair that
    // actually reached the pipeline without inferring it from the request.
    output logic [63:0]                   o_last_fault_cause,
    output logic [63:0]                   o_last_fault_tval,
    // Address of the access being served, after the base+imm addition.
    output logic [63:0]                   o_inflight_addr,
    output logic [2:0]                    o_inflight_size,
    // The identity and the device attribute of the transaction being served, so
    // a testbench can attribute every access the memory system sees to one
    // instruction and require each identity to appear exactly once (I-038's
    // "one side effect per transaction identity"). Valid while a transaction is
    // in flight -- live from the cycle the request is accepted until its
    // response leaves -- and aligned with the memory request port, because both
    // are read from the same latched transaction.
    output mosaic_uop_pkg::uop_id_t       o_txn_id,
    output logic                          o_txn_dev,
    // I-040. The kind of the transaction the port is carrying: 0 ordinary,
    // 1 AMO, 2 LR, 3 SC. It rides beside the transaction like the device
    // attribute, so a case can attribute every data-port beat to the access
    // class the instruction asked for instead of inferring it from the address.
    output logic [1:0]                    o_txn_kind,
    output logic [31:0]                   o_lr_ctr,
    output logic [31:0]                   o_sc_ok_ctr,
    output logic [31:0]                   o_sc_fail_ctr,
    input  logic                          fast_path_en_i = 1'b0,
    // W4 v3.1 Phase 4B (R2-P0-2): Translated Page-2 physical doubleword address
    // (`PA1[63:3]`) for cross-page misaligned Zicclsm split accesses.
    input  logic                          req_pa_hi_valid_i = 1'b0,
    input  logic [60:0]                   req_pa_hi_dw_i = 61'd0
);

  // --------------------------------------------------------------- localparams
  localparam int unsigned XLEN = mosaic_cfg_pkg::MOSAIC_XLEN;

  // The exception codes are mosaic_pkg's, not a second table: a second table is
  // how a load misalignment starts reporting a store misalignment.
  localparam logic [63:0] EXC_LOAD_MISALIGNED  = mosaic_pkg::EXC_LOAD_MISALIGNED;
  localparam logic [63:0] EXC_LOAD_ACCESS      = mosaic_pkg::EXC_LOAD_ACCESS;
  localparam logic [63:0] EXC_STORE_MISALIGNED = mosaic_pkg::EXC_STORE_MISALIGNED;
  localparam logic [63:0] EXC_STORE_ACCESS     = mosaic_pkg::EXC_STORE_ACCESS;

  // The transaction-class label published beside the memory port (I-040). Small
  // and local: it exists so a test can attribute each data-port beat to the
  // access class the instruction asked for.
  localparam logic [1:0] KIND_ORDINARY = 2'd0;
  localparam logic [1:0] KIND_AMO      = 2'd1;
  localparam logic [1:0] KIND_LR       = 2'd2;
  localparam logic [1:0] KIND_SC       = 2'd3;

  // The SC status the instruction writes to `rd`: 0 when the store-conditional
  // performed its write, 1 when it did not.
  localparam logic [63:0] SC_OK   = 64'd0;
  localparam logic [63:0] SC_FAIL = 64'd1;

  //   IDLE --accept--> REQ --mem ready--> WAIT --mem response--> DONE
  //     |                                                         |
  //     |                    (atomic read-modify-write)           |
  //     +-----------------------> AMO_W --mem ready--> AMO_WAIT --+
  //
  // An ordinary load or store is the three-state path the module always had. An
  // **atomic read-modify-write** (I-039) adds the two `AMO_W`/`AMO_WAIT`
  // states: the read beat returns in WAIT, its doubleword is latched, the new
  // field is computed by `mosaic_amo_alu` and presented as the write beat, and
  // the write's acknowledgement completes the transaction. The whole sequence
  // is one indivisible operation: the endpoint is not in ST_IDLE between the
  // two beats, so it accepts no other request and offers the memory port to
  // nothing else -- the shared serialization point the card asks for. Under
  // `MOSAIC_AMO_MUTANT_SPLIT` the endpoint *does* return to IDLE between the
  // beats, which is exactly the "decomposition that loses atomicity" the case
  // must catch.
  typedef enum logic [2:0] {
    ST_IDLE     = 3'd0,
    ST_REQ      = 3'd1,
    ST_WAIT     = 3'd2,
    ST_AMO_W    = 3'd3,   // offering the atomic write beat
    ST_AMO_WAIT = 3'd4,   // waiting for its acknowledgement
    ST_DONE     = 3'd5
  } state_e;

  state_e state_q;
  logic live_q;
  logic [PIPE_ID_W-1:0] pipe_id_q;

  // The transaction being served. Held across the memory round trip, so the
  // response can name the uop it belongs to even if that uop has since been
  // squashed: the identity is what lets that be detected rather than assumed.
  //
  // Only the fields that are read after acceptance are latched. `base` and
  // `imm` are deliberately *not* here: they are consumed by the one address
  // addition at acceptance, and a register that holds them would be 128 dead
  // bits that Verilator correctly reports as unused. What survives is the
  // identity plus what the response needs.
  typedef struct packed {
    mosaic_uop_pkg::uop_id_t id;
    logic                    we;
    logic [2:0]              size;
    logic                    is_signed;
    logic [XLEN-1:0]         store_data;
    logic                    dev;
    // A extension (I-039): an atomic read-modify-write. `store_data` is the
    // operand and `amo_op` names the operation. The read and the write are two
    // *beats of one transaction*: the endpoint owns the operation across both
    // and is not in ST_IDLE between them, so no other request is accepted and no
    // other access can interleave. `amo` travels with both beats so the memory
    // system -- and the case -- can see that they belong to one atomic
    // operation.
    logic                    is_amo;
    mosaic_pkg::amo_op_e     amo_op;
    logic                    aq;
    logic                    rl;
    // LR/SC (I-040). `is_lr` completes as a read whose response is also the
    // moment the reservation is established; `is_sc` is checked against the
    // reservation manager before the memory system is touched at all, and is
    // performed as exactly one write beat when -- and only when -- the check
    // hits.
    logic                    is_lr;
    logic                    is_sc;
  } txn_t;

  txn_t            req_q;
  logic [XLEN-1:0] addr_q;
  // I-045: the architectural address this transaction reports when it faults,
  // latched with the transaction (`addr_q` is the *physical* address once
  // translation is in the path).
  logic [XLEN-1:0] tval_q;

  // The aligned doubleword the atomic read beat returned. Latched between the
  // read and the write so the new field can be computed from it and the *old*
  // value can still be reported to the consumer (a load takes its value from
  // the response the memory has just presented; an AMO's response comes one
  // beat later, so the value has to survive).
  logic [XLEN-1:0] amo_old_q;

  // `MOSAIC_AMO_MUTANT_SPLIT` only: the deferred write beat. The mutation
  // releases the endpoint to ST_IDLE after the read and issues the write from a
  // later, independent cycle, so the memory port is free in between -- the
  // "load+store decomposition" that loses atomicity.
`ifdef MOSAIC_AMO_MUTANT_SPLIT
  logic            amo_pending_q;
`endif

  // `MOSAIC_LRSC_MUTANT_SC_DOUBLE_WRITE` only: a successful SC has already
  // performed its write and this bit sends it back round for one more.
`ifdef MOSAIC_LRSC_MUTANT_SC_DOUBLE_WRITE
  logic            sc_rewrite_q;
`endif

  // The response being held for the consumer.
  mosaic_uop_pkg::lsu_rsp_t rsp_q;
  logic                     rsp_valid_q;

  // ---------------------------------------------------------------- counters
  logic [31:0] load_ctr_q, store_ctr_q, txn_ctr_q;
  logic [31:0] misaligned_ctr_q, access_fault_ctr_q, rsp_ctr_q;
  logic [63:0] last_fault_cause_q, last_fault_tval_q;

  // I-040: what the LR/SC path did, and what the reservation did.
  logic [31:0] lr_ctr_q, sc_ok_ctr_q, sc_fail_ctr_q;

  // --------------------------------------------------------- combinatorial
  logic [XLEN-1:0] addr_c;

  assign addr_c     = req_i.base + req_i.imm;

  // ---------------------------------------------------- cache-block operation
  // Zicbom/Zicboz (I-093). A cache-block operation travels on this port as a
  // store-class request whose `size` field is the operation (4 = cbo.inval,
  // 5 = cbo.clean, 6 = cbo.flush, 7 = cbo.zero), because `lsu_req_t` is a frozen
  // interface and a CBO has no access size of its own. Three things follow from
  // "this is not a load or a store", and they are the only places this module
  // treats it differently:
  //
  //   * it is never misaligned (cmo.adoc, norm:no_addr_misaligned_excep), so
  //     the alignment check above is bypassed -- `size_bytes` would otherwise
  //     demand a 16/32/64/128-byte alignment the encoding does not carry;
  //   * its byte strobes and write data are zero: the operation is named by
  //     `size` alone and a stray full-window strobe must not be readable as
  //     "this writes eight bytes" anywhere downstream;
  //   * it is store-class for every permission question (`we` is 1), which is
  //     what makes the PMP refusal a *store* access fault and what puts the
  //     translation in the store class (accessed/dirty bits included) --
  //     cmo.adoc norm:cbm_unperm_fault / norm:cbz_unperm_fault.
  logic cbo_c;
  assign cbo_c = req_i.size[2];

  // The effective address is published combinationally so the PMP check outside
  // this module is made on *this* adder's result. It depends only on the offered
  // request, and the refusal it feeds only affects registered state below, so the
  // path is not a loop.
  assign o_req_addr_o = addr_c;

  // Misaligned exactly when the access crosses a boundary the size demands.
  // `size_bytes = 8` requires all three low bits zero; a byte requires none.
  // Derived from the same function the strobes come from, so "which bytes does
  // this access own" and "is this access legal" cannot disagree.
  function automatic logic is_misaligned(input logic [2:0] size, input logic [2:0] low);
    logic [3:0] bytes;
    begin
      bytes = 4'(mosaic_uop_pkg::size_bytes(size));
      is_misaligned = ((4'({1'b0, low}) & (bytes - 4'd1)) != 4'd0);
    end
  endfunction

  // ---------------------------------------------------- Zicclsm: the boundary
  // Ratified RVA23 v1.0 (rva23-profile.adoc): "*Zicclsm* Misaligned loads and
  // stores to main memory regions with both the cacheability and coherence
  // PMAs must be supported." Two things follow, and both are here rather than
  // assumed:
  //
  //   * **which accesses** -- a misaligned *load or store*, not an atomic. The
  //     A extension raises the misaligned exception for a misaligned AMO/LR/SC,
  //     and Zicclsm does not cover atomics: misaligned AMO atomicity is the
  //     optional Zama16b, which this profile does not claim. So an atomic keeps
  //     the trap exactly as before.
  //   * **which regions** -- only main memory: both the cacheability *and*
  //     coherence PMAs set. `mosaic_pa_cacheable` is that platform map's
  //     cacheability predicate (generated from each region's own `cacheable`
  //     flag, and the RAM region is the idempotent/normal main memory). A
  //     non-cacheable region -- MMIO, the boot ROM, an address no region covers
  //     -- is not main memory and may still fault, so it does.
  //
  // The decision is made on the *physical* address: with Sv39 in the path the
  // queues present the translated address here (`o_req_addr_o` is the physical
  // one, `req_tval_i` the virtual), so the PMA the map is asked about is the
  // one the access will actually use.
  logic misaligned_raw_c;
`ifdef MOSAIC_LSU_MUTANT_CBO_TRAP_MISALIGN
  // NEGATIVE CONTROL: a cache-block operation is checked for alignment like a
  // load or store, so an address that is not block-aligned traps instead of
  // naming the block that contains it. CASE=core.cbo_program's block-boundary
  // phase names it. cmo.adoc's norm:no_addr_misaligned_excep says CMO
  // instructions do not generate address-misaligned exceptions.
  assign misaligned_raw_c = is_misaligned(req_i.size, addr_c[2:0]);
`else
  assign misaligned_raw_c = !cbo_c && is_misaligned(req_i.size, addr_c[2:0]);
`endif

  logic misalign_atomic_c;
  assign misalign_atomic_c = req_i.is_amo || req_i.is_lr || req_i.is_sc;

  // A supported (supported by Zicclsm) misaligned access is performed; every
  // other misaligned access keeps the trap. `misaligned_c` is that trap.
  logic misalign_perform_c;
  assign misalign_perform_c = misaligned_raw_c && !misalign_atomic_c &&
                              mosaic_cfg_pkg::mosaic_pa_cacheable(addr_c);

  logic misaligned_c;
`ifdef MOSAIC_LSU_MUTANT_TRAP_ALL_MISALIGN
  // NEGATIVE CONTROL: Zicclsm's support is removed and every misaligned access
  // traps, exactly as the blanket policy did. CASE=lsu.misaligned_access's
  // cacheable scenario names it.
  assign misaligned_c = misaligned_raw_c;
`elsif MOSAIC_LSU_MUTANT_NO_MISALIGN_CHECK
  // Mutant: the misalignment check never fires, so even a non-cacheable
  // misaligned access is forwarded to memory and silently served. This is
  // exactly the failure the remaining fault exists to prevent, and the case
  // must catch it.
  assign misaligned_c = 1'b0;
`else
  assign misaligned_c = misaligned_raw_c && !misalign_perform_c;
`endif
  // A supported access that crosses the naturally aligned 8-byte window the
  // memory port carries is split into **two aligned beats** of one transaction:
  // the low window (bytes `addr & ~7` .. +8) and the high one (`+8`). Each beat
  // is 8-byte aligned, so neither can cross the 64 B cache block boundary (64 is
  // a multiple of 8) -- the block-boundary case falls out of the split rather
  // than needing a third rule. A supported access inside one window is issued as
  // the single beat it always was. Splitting (rather than a widened single
  // access) is what fits this memory path: the port's contract is one
  // byte-strobed beat, and it is the one shape the L1 cache's word port and the
  // byte-strobed memory service both already accept.
  localparam logic [2:0] SZ_DOUBLE = 3'd3;

  logic misalign_split_c;
`ifdef MOSAIC_LSU_MUTANT_MISALIGN_NO_SPLIT
  // NEGATIVE CONTROL: a crossing access is issued as one misaligned beat. The
  // bytes beyond the first 8-byte window are lost, so the case's block-boundary
  // scenario reads/writes the wrong bytes.
  assign misalign_split_c = 1'b0;
`else
  assign misalign_split_c = misalign_perform_c &&
      ((4'({1'b0, addr_c[2:0]}) + 4'(mosaic_uop_pkg::size_bytes(req_i.size))) > 4'd8);
`endif

  // -------------------------------------------------------- request accept
  // A request is taken only from IDLE: one transaction at a time, so the
  // acceptance order *is* the memory order.
  logic accept_c;
`ifdef MOSAIC_AMO_MUTANT_SPLIT
  // The endpoint holds the port free but refuses the *next real* request until
  // the deferred write has gone, so the only thing that can use the window is
  // the competing agent the case models.
  assign req_ready_o = (state_q == ST_IDLE) && !amo_pending_q && !flush_i;
`else
  assign req_ready_o = (state_q == ST_IDLE) && !flush_i;
`endif
  assign accept_c    = req_valid_i && req_ready_o;

  logic fast_ord_req_c;
  assign fast_ord_req_c = fast_path_en_i && (state_q == ST_IDLE) && accept_c &&
                          !misaligned_c && !misalign_perform_c && !misalign_split_c &&
                          !pmp_deny_i && !req_i.is_amo && !req_i.is_lr && !req_i.is_sc &&
                          !req_i.size[2] && !req_dev_i && !req_i.aq && !req_i.rl;

  // ---------------------------------------------------- downstream request
  // Offered in ST_REQ and only then. The payload is the latched transaction, so
  // it cannot change while the memory is not ready. The address used for the
  // strobes and the lane shift is the *latched* address, not the incoming
  // `req_i`'s: after acceptance the request port may carry the next uop.
  logic [XLEN-1:0] shifted_store_c;
  logic [XLEN-1:0] fast_shifted_store_c;
`ifndef MOSAIC_LSU_MUTANT_NO_STORE_SHIFT
  assign shifted_store_c      = req_q.store_data << {addr_q[2:0], 3'b000};
  assign fast_shifted_store_c = req_i.store_data << {addr_c[2:0], 3'b000};
`else
  // Mutant: store data is placed at lane 0 instead of at the addressed lane, so
  // a byte store to an odd address writes the wrong byte.
  assign shifted_store_c      = req_q.store_data;
  assign fast_shifted_store_c = req_i.store_data;
`endif

  // ------------------------------------------------- the split beat's payload
  // The registered split state (declared with the transaction state further
  // down): `split_q` marks a crossing access being performed as two beats and
  // `split_hi_q` marks the high one.
  logic        split_q, split_hi_q, misalign_win_q;
  logic [63:0] split_lo_q;
  logic        pa_hi_valid_q;
  logic [60:0] pa_hi_dw_q;

  // The bytes of the access that fall in the high window: `bytes - (8 - low)`.
  // A split access always has low + bytes > 8, so this is at least one.
  logic [3:0] split_hi_bytes_c;
  assign split_hi_bytes_c = 4'(mosaic_uop_pkg::size_bytes(req_q.size)) -
                            (4'd8 - 4'({1'b0, addr_q[2:0]}));

  // The window base of the beat being offered. An 8-byte-aligned window, so the
  // beat never crosses a 64 B cache block. For cross-page misaligned accesses
  // under paging (R2-P0-2), Beat 1 targets the independently translated PA1.
  logic [63:0] split_win_base_c;
  assign split_win_base_c = split_hi_q
      ? (pa_hi_valid_q ? {pa_hi_dw_q, 3'b000} : ({addr_q[63:3], 3'b000} + 64'd8))
      : {addr_q[63:3], 3'b000};

  // The high beat carries operand byte `(8 - low)` at lane 0.
  logic [7:0] split_hi_shift_c;
  assign split_hi_shift_c = {1'b0, (4'd8 - {1'b0, addr_q[2:0]}), 3'b000};

  logic [2:0]  beat_size_c;
  logic [7:0]  beat_wstrb_c;
  logic [63:0] beat_wdata_c;

  always_comb begin
    if (req_q.size[2]) begin
      // A cache-block operation: the operation is the size field, and no byte
      // strobe or write data belongs to it.
      beat_size_c  = req_q.size;
      beat_wstrb_c = 8'd0;
      beat_wdata_c = 64'd0;
    end else if (split_q) begin
      // One full-window beat, byte-strobed to exactly the access's bytes.
      beat_size_c = SZ_DOUBLE;
      if (split_hi_q) begin
        beat_wstrb_c = 8'((8'd1 << split_hi_bytes_c) - 8'd1);
        beat_wdata_c = req_q.store_data >> split_hi_shift_c;
      end else begin
        // `expected_wstrb` truncated to the low window marks exactly the bytes
        // of the access that lie in it.
        beat_wstrb_c = mosaic_uop_pkg::expected_wstrb(req_q.size, addr_q[2:0]);
        beat_wdata_c = shifted_store_c;
      end
    end else begin
      beat_size_c  = req_q.size;
      beat_wstrb_c = mosaic_uop_pkg::expected_wstrb(req_q.size, addr_q[2:0]);
      beat_wdata_c = shifted_store_c;
    end
  end

  // The read-modify-write datapath. It is fed the doubleword the read beat
  // returned and the operand, and produces the doubleword to write back. It is
  // stable in ST_AMO_W (both inputs are registered), so the write beat's payload
  // cannot change while the memory is not ready.
  logic [XLEN-1:0] amo_new_c;

  mosaic_amo_alu u_amo_alu (
      .op_i      (req_q.amo_op),
      .size_i    (req_q.size),
      .lane_i    (addr_q[2:0]),
      .old_win_i (amo_old_q),
      .operand_i (req_q.store_data),
      .new_win_o (amo_new_c)
  );

  // The read beat is offered in ST_REQ, the atomic write beat in ST_AMO_W.
  // With fast_path_en_i, ordinary aligned cacheable requests also launch directly
  // on ST_IDLE acceptance so hits incur zero state-transition bubble.
  assign mem_req_valid_o = fast_ord_req_c ||
                           (((state_q == ST_REQ) || (state_q == ST_AMO_W)) &&
                            (live_q || req_q.we || flush_i));

  // `ST_AMO_W` is always a write; `ST_REQ` is whatever the transaction is.
  logic amo_write_c;
  assign amo_write_c = (state_q == ST_AMO_W);

  always_comb begin
    if (fast_ord_req_c) begin
      mem_req_o.wdata  = fast_shifted_store_c;
      mem_req_o.we     = req_i.we;
      mem_req_o.addr   = addr_c;
      mem_req_o.size   = req_i.size;
      mem_req_o.wstrb  = mosaic_uop_pkg::expected_wstrb(req_i.size, addr_c[2:0]);
      mem_req_o.amo    = 1'b0;
      mem_req_o.amo_op = mosaic_pkg::AMO_ADD;
      mem_req_o.aq     = 1'b0;
      mem_req_o.rl     = 1'b0;
    end else begin
      // The write beat's payload is the doubleword the datapath produced, laid
      // out by lane (the datapath already shifted the field into place). An
      // ordinary store keeps its own payload; only the atomic write uses the
      // datapath's output.
      mem_req_o.wdata = amo_write_c ? amo_new_c : beat_wdata_c;
      // An SC performs its write on the ST_REQ beat, which is a write for it even
      // though the load queue issued the request as a load class.
      mem_req_o.we    = amo_write_c ? 1'b1 : (req_q.we || req_q.is_sc);
      mem_req_o.addr  = split_q ? split_win_base_c
                                : (misalign_win_q ? {addr_q[63:3], 3'b000} : addr_q);
      mem_req_o.size  = beat_size_c;
      mem_req_o.wstrb = beat_wstrb_c;
      // The atomic attribute travels with *both* beats, so the memory system --
      // and the case -- can attribute them to one atomic operation.
`ifdef MOSAIC_AMO_MUTANT_SPLIT
      mem_req_o.amo    = 1'b0;
      mem_req_o.amo_op = mosaic_pkg::AMO_ADD;
      mem_req_o.aq     = 1'b0;
      mem_req_o.rl     = 1'b0;
`elsif MOSAIC_AMO_MUTANT_IGNORE_AQR
      // NEGATIVE CONTROL: the operation is carried but the ordering bits are
      // dropped, so aq/rl are treated as hints. The case requires every atomic
      // transaction to carry the instruction's aq/rl.
      mem_req_o.amo    = req_q.is_amo;
      mem_req_o.amo_op = req_q.amo_op;
      mem_req_o.aq     = 1'b0;
      mem_req_o.rl     = 1'b0;
`else
      mem_req_o.amo    = req_q.is_amo;
      mem_req_o.amo_op = req_q.amo_op;
      mem_req_o.aq     = req_q.aq;
      mem_req_o.rl     = req_q.rl;
`endif
    end
  end

  // The memory response is taken in the read-wait and the write-ack states.
  assign mem_rsp_ready_o = (state_q == ST_WAIT) || (state_q == ST_AMO_WAIT);

  // Architectural LR/SC events are suppressed for cancelled transactions.
  // Acceptance itself establishes liveness: testing live_q while IDLE would
  // incorrectly suppress every SC. A flush prevents acceptance entirely.
  logic res_hit_c;
  assign res_hit_c = res_hit_i && !flush_i;
`ifdef MOSAIC_LSU_MUTANT_KILLED_LR_SET
  assign res_set_valid_o = (state_q == ST_WAIT) && mem_rsp_valid_i &&
                           req_q.is_lr && !mem_rsp_i.fault;
`else
  assign res_set_valid_o = (state_q == ST_WAIT) && mem_rsp_valid_i &&
                           req_q.is_lr && !mem_rsp_i.fault && live_q && !flush_i;
`endif
  assign res_set_addr_o = addr_q;
  assign res_check_valid_o = accept_c && req_i.is_sc && !flush_i;
  assign res_check_addr_o = addr_c;
  assign res_consume_o = res_check_valid_o;
  // Real write beats invalidate even if their architectural owner was killed.
  assign res_own_write_valid_o = mem_req_valid_o && mem_req_o.we;
  assign res_own_write_addr_o = mem_req_o.addr;
  assign res_own_write_bytes_o = fast_ord_req_c
      ? 4'(mosaic_uop_pkg::size_bytes(req_i.size))
      : ((split_q || misalign_win_q)
          ? 4'd8 : (req_q.size[2] ? 4'd8 : 4'(mosaic_uop_pkg::size_bytes(req_q.size))));
  assign o_live = live_q;
  assign o_pipe_id = pipe_id_q;

  // ------------------------------------------------------- value extraction
  // The load's architectural value: the addressed byte lanes, sign- or
  // zero-extended. `mem_rsp_rdata` carries the lane-aligned doubleword. For an
  // AMO the response is the *old* value, and it is built one beat later than the
  // read that fetched it, so it comes from the latched doubleword.
  logic [XLEN-1:0] lane_shifted_c;
  logic [63:0]     extracted_c;

  // The window the value comes from: the latched one in the atomic write-ack
  // state (the read is one beat behind there), the presented one everywhere else
  // -- including the read beat's own cycle, which is where a decomposed AMO
  // builds its response and where the still-latched `amo_old_q` would be a beat
  // stale. For a split access's high beat the two 8-byte windows are
  // concatenated, so the shift by the original low offset reads across the
  // window boundary and the extraction below is unchanged.
  logic [127:0] split_merged_c;
  assign split_merged_c = {mem_rsp_i.rdata, split_lo_q};

  always_comb begin
    if (split_q && split_hi_q)
      lane_shifted_c = 64'(split_merged_c >> {addr_q[2:0], 3'b000});
    else if (state_q == ST_AMO_WAIT)
      lane_shifted_c = amo_old_q >> {addr_q[2:0], 3'b000};
    else
      lane_shifted_c = mem_rsp_i.rdata >> {addr_q[2:0], 3'b000};
  end

`ifndef MOSAIC_LSU_MUTANT_NO_SIGN_EXTEND
  always_comb begin
    case (req_q.size)
      mosaic_pkg::SZ_BYTE: begin
        extracted_c = req_q.is_signed ? {{56{lane_shifted_c[7]}},  lane_shifted_c[7:0]}
                                    : {56'd0, lane_shifted_c[7:0]};
      end
      mosaic_pkg::SZ_HALF: begin
        extracted_c = req_q.is_signed ? {{48{lane_shifted_c[15]}}, lane_shifted_c[15:0]}
                                    : {48'd0, lane_shifted_c[15:0]};
      end
      mosaic_pkg::SZ_WORD: begin
        extracted_c = req_q.is_signed ? {{32{lane_shifted_c[31]}}, lane_shifted_c[31:0]}
                                    : {32'd0, lane_shifted_c[31:0]};
      end
      default: begin
        extracted_c = lane_shifted_c;
      end
    endcase
  end
`else
  // Mutant: a load zero-extends regardless of the instruction, so `lb`/`lh`/`lw`
  // differ from the architectural value exactly when the sign bit is set.
  always_comb begin
    case (req_q.size)
      mosaic_pkg::SZ_BYTE: extracted_c = {56'd0, lane_shifted_c[7:0]};
      mosaic_pkg::SZ_HALF: extracted_c = {48'd0, lane_shifted_c[15:0]};
      mosaic_pkg::SZ_WORD: extracted_c = {32'd0, lane_shifted_c[31:0]};
      default:             extracted_c = lane_shifted_c;
    endcase
  end
`endif

  // ---------------------------------------------------------------- outputs
  logic wait_fault_c;
`ifdef MOSAIC_LSU_MUTANT_DEV_ERR_OK
  // NEGATIVE CONTROL: a device access the device rejected is reported as a
  // successful read of zero, so the error response never traps. CASE=
  // mmio.exactly_once's "the error device traps precisely" check names it:
  // mepc/mcause/mtval never appear.
  assign wait_fault_c = mem_rsp_i.fault && !req_q.dev;
`elsif MOSAIC_LSU_MUTANT_FAULT_AS_ZERO
  // Mutant: a memory access fault is reported as a successful read of zero --
  // the "out-of-range read defaults to zero" blocker.
  assign wait_fault_c = 1'b0;
`else
  assign wait_fault_c = mem_rsp_i.fault;
`endif

  logic fast_wait_bypass_c;
  assign fast_wait_bypass_c = fast_path_en_i && (state_q == ST_WAIT) &&
                              mem_rsp_valid_i && !rsp_valid_q &&
                              !req_q.is_amo && !req_q.is_sc && !split_q;

  assign rsp_valid_o = rsp_valid_q || fast_wait_bypass_c;
  always_comb begin
    if (fast_wait_bypass_c) begin
      rsp_o.id    = req_q.id;
      rsp_o.fault = wait_fault_c;
      rsp_o.tval  = tval_q;
      rsp_o.cause = (req_q.we || req_q.is_amo || req_q.is_sc)
                    ? EXC_STORE_ACCESS : EXC_LOAD_ACCESS;
      rsp_o.data  = req_q.we ? 64'd0 : extracted_c;
    end else begin
      rsp_o = rsp_q;
    end
  end
  assign o_busy          = (state_q != ST_IDLE) || rsp_valid_q;
  assign o_inflight_addr = fast_ord_req_c ? addr_c : addr_q;
  assign o_inflight_size = fast_ord_req_c ? req_i.size : req_q.size;
  assign o_txn_id        = fast_ord_req_c ? req_i.id : req_q.id;
  assign o_txn_dev       = fast_ord_req_c ? req_dev_i : req_q.dev;
  assign o_txn_kind      = fast_ord_req_c ? KIND_ORDINARY
                         : (req_q.is_amo ? KIND_AMO
                            : req_q.is_lr  ? KIND_LR
                            : req_q.is_sc  ? KIND_SC
                            : KIND_ORDINARY);

  // Reservation observations are published by the central hart manager.
  assign o_lr_ctr              = lr_ctr_q;
  assign o_sc_ok_ctr           = sc_ok_ctr_q;
  assign o_sc_fail_ctr         = sc_fail_ctr_q;

  assign o_load_ctr         = load_ctr_q;
  assign o_store_ctr        = store_ctr_q;
  assign o_txn_ctr          = txn_ctr_q;
  assign o_misaligned_ctr   = misaligned_ctr_q;
  assign o_access_fault_ctr = access_fault_ctr_q;
  assign o_rsp_ctr          = rsp_ctr_q;
  assign o_last_fault_cause = last_fault_cause_q;
  assign o_last_fault_tval  = last_fault_tval_q;

  logic commit_rsp_c;
  assign commit_rsp_c = rsp_valid_o && rsp_ready_o;

  always_ff @(posedge clk) begin
    if (rst) begin
      state_q            <= ST_IDLE;
      live_q             <= 1'b0;
      pipe_id_q          <= '0;
      // `req_q` and `rsp_q` are deliberately NOT reset: neither is read
      // before it is written, because the state machine's state is the
      // validity of both. Resetting them would cost 200 bits of reset fanout
      // to hold a value nothing can observe, which is the trade
      // rtl/core/sram/mosaic_ram.sv documents for storage in general.
      addr_q             <= 64'd0;
      tval_q             <= 64'd0;
      rsp_valid_q        <= 1'b0;
      amo_old_q          <= 64'd0;
      split_q            <= 1'b0;
      split_hi_q         <= 1'b0;
      misalign_win_q     <= 1'b0;
      split_lo_q         <= 64'd0;
      pa_hi_valid_q      <= 1'b0;
      pa_hi_dw_q         <= 61'd0;
`ifdef MOSAIC_AMO_MUTANT_SPLIT
      amo_pending_q      <= 1'b0;
`endif
`ifdef MOSAIC_LRSC_MUTANT_SC_DOUBLE_WRITE
      sc_rewrite_q       <= 1'b0;
`endif
      load_ctr_q         <= 32'd0;
      store_ctr_q        <= 32'd0;
      txn_ctr_q          <= 32'd0;
      misaligned_ctr_q   <= 32'd0;
      access_fault_ctr_q <= 32'd0;
      rsp_ctr_q          <= 32'd0;
      last_fault_cause_q <= 64'd0;
      last_fault_tval_q  <= 64'd0;
      lr_ctr_q           <= 32'd0;
      sc_ok_ctr_q        <= 32'd0;
      sc_fail_ctr_q      <= 32'd0;
    end else begin
      if (accept_c) begin
        live_q <= 1'b1;
        pipe_id_q <= pipe_id_i;
      end
      if (flush_i || commit_rsp_c) live_q <= 1'b0;
      // A held response leaves only when the consumer takes it. This is the
      // one transition that is not a function of the memory or of a new
      // request, and it is deliberately outside the case below so a response
      // cannot be overwritten by a new transaction in the same cycle.
      if (commit_rsp_c) begin
        rsp_valid_q <= 1'b0;
      end

      case (state_q)
        ST_IDLE: begin
`ifdef MOSAIC_AMO_MUTANT_SPLIT
          // NEGATIVE CONTROL: the deferred second half of the decomposition.
          // `amo_pending_q` is set after the read beat and the endpoint is back
          // in ST_IDLE, presenting nothing and holding no busy -- one whole
          // cycle in which the memory port is free. The case's competing agent
          // writes in that window, and the write that follows overwrites it with
          // a value computed from the stale read: the read-modify-write is no
          // longer atomic.
          if (amo_pending_q) begin
            state_q <= ST_AMO_W;
          end else if (accept_c) begin
`else
          if (accept_c) begin
`endif
            req_q.id         <= req_i.id;
            req_q.we         <= req_i.we;
            req_q.size       <= req_i.size;
            req_q.is_signed  <= req_i.signed_;
            req_q.store_data <= req_i.store_data;
            req_q.dev        <= req_dev_i;
            req_q.is_amo     <= req_i.is_amo;
            req_q.amo_op     <= req_i.amo_op;
            req_q.aq         <= req_i.aq;
            req_q.rl         <= req_i.rl;
            req_q.is_lr      <= req_i.is_lr;
            req_q.is_sc      <= req_i.is_sc;
            addr_q           <= addr_c;
            tval_q           <= req_tval_i;
            pa_hi_valid_q    <= req_pa_hi_valid_i;
            pa_hi_dw_q       <= req_pa_hi_dw_i;

            if (req_i.we) store_ctr_q <= store_ctr_q + 32'd1;
            else          load_ctr_q  <= load_ctr_q  + 32'd1;

            if (req_i.is_lr) lr_ctr_q <= lr_ctr_q + 32'd1;

            if (misaligned_c) begin
              // The trap path. The response is built from the address alone,
              // so the memory is never asked. Cause and tval are the pair the
              // architectural exception carries.
              misaligned_ctr_q  <= misaligned_ctr_q + 32'd1;
              rsp_q.id          <= req_i.id;
              rsp_q.fault       <= 1'b1;
              // The privileged spec folds AMO -- and, with it, every atomic
              // access whose *effect* is a write -- into the store/AMO pair for
              // causes 6 and 7. An SC is a conditional store and takes cause 6,
              // not cause 4; an LR is a load and takes cause 4.
              rsp_q.cause       <= (req_i.we || req_i.is_amo || req_i.is_sc)
                                   ? EXC_STORE_MISALIGNED : EXC_LOAD_MISALIGNED;
              rsp_q.tval        <= req_tval_i;
              rsp_q.data        <= 64'd0;
              rsp_valid_q       <= 1'b1;
              last_fault_cause_q <= (req_i.we || req_i.is_amo || req_i.is_sc)
                                    ? EXC_STORE_MISALIGNED : EXC_LOAD_MISALIGNED;
              last_fault_tval_q  <= req_tval_i;
              rsp_ctr_q         <= rsp_ctr_q + 32'd1;
              state_q           <= ST_DONE;
            end else if (pmp_deny_i) begin
              // ------------------------------------------------- PMP refusal
              // "Failed accesses generate an instruction, load, or store
              // access-fault exception", and the AMO pair folds into the store
              // class exactly as the misaligned case does above. The access does
              // not enter ST_REQ: `mem_req_valid_o` never rises, so the memory
              // system does not see it, which is what "the fault has no side
              // effect" means structurally rather than by a promise.
              access_fault_ctr_q <= access_fault_ctr_q + 32'd1;
              rsp_q.id          <= req_i.id;
              rsp_q.fault       <= 1'b1;
              rsp_q.cause       <= (req_i.we || req_i.is_amo || req_i.is_sc)
                                   ? EXC_STORE_ACCESS : EXC_LOAD_ACCESS;
              rsp_q.tval        <= req_tval_i;
              rsp_q.data        <= 64'd0;
              rsp_valid_q       <= 1'b1;
              last_fault_cause_q <= (req_i.we || req_i.is_amo || req_i.is_sc)
                                    ? EXC_STORE_ACCESS : EXC_LOAD_ACCESS;
              last_fault_tval_q  <= req_tval_i;
              rsp_ctr_q         <= rsp_ctr_q + 32'd1;
              state_q           <= ST_DONE;
            end else if (req_i.is_sc && !res_hit_c) begin
              // --------------------------------------------------- SC failure
              // The reservation does not cover this address, so the
              // store-conditional performs **no memory access at all**: it does
              // not even enter ST_REQ, which is the structural statement of "an
              // SC with no reservation does not write". `rd` receives 1.
              //
              // MOSAIC_LRSC_MUTANT_SC_WRITES_ON_FAIL removes the refusal and
              // lets the write beat go out anyway -- the case's "an SC that did
              // not succeed performs no write" check names it.
`ifdef MOSAIC_LRSC_MUTANT_SC_WRITES_ON_FAIL
              state_q <= ST_REQ;
`else
              sc_fail_ctr_q <= sc_fail_ctr_q + 32'd1;
              rsp_q.id      <= req_i.id;
              rsp_q.fault   <= 1'b0;
              rsp_q.cause   <= EXC_STORE_ACCESS;
              rsp_q.tval    <= req_tval_i;
              rsp_q.data    <= SC_FAIL;
              rsp_valid_q   <= 1'b1;
              rsp_ctr_q     <= rsp_ctr_q + 32'd1;
              state_q       <= ST_DONE;
`endif
            end else begin
              // A supported misaligned access that crosses the 8-byte window is
              // performed as two aligned beats; every other access is one beat.
              split_q          <= misalign_split_c;
              misalign_win_q   <= misalign_perform_c;
              split_hi_q       <= 1'b0;
              split_lo_q       <= 64'd0;
              if (fast_ord_req_c && mem_req_ready_i) begin
                txn_ctr_q <= txn_ctr_q + 32'd1;
                state_q   <= ST_WAIT;
              end else begin
                state_q   <= ST_REQ;
              end
            end
          end
        end

        ST_REQ: begin
          if (mem_req_ready_i) begin
            txn_ctr_q <= txn_ctr_q + 32'd1;
            state_q   <= ST_WAIT;
          end
        end

        ST_WAIT: begin
          if (mem_rsp_valid_i) begin
            if (req_q.is_amo && live_q && !flush_i) begin
              // The read beat returned. Latch the old doubleword and move to the
              // write beat in the very next cycle -- the endpoint is not idle in
              // between, so nothing else can touch the location.
              amo_old_q <= mem_rsp_i.rdata;
`ifdef MOSAIC_AMO_MUTANT_SPLIT
              // The decomposition: complete the read as an ordinary load,
              // remember the write for later, and give the port back.
              rsp_q.id      <= req_q.id;
              rsp_q.fault   <= mem_rsp_i.fault;
              rsp_q.tval    <= tval_q;
              rsp_q.cause   <= EXC_STORE_ACCESS;
              rsp_q.data    <= extracted_c;
              rsp_valid_q   <= 1'b1;
              amo_pending_q <= 1'b1;
              rsp_ctr_q     <= rsp_ctr_q + 32'd1;
              state_q       <= ST_DONE;
`else
              state_q <= ST_AMO_W;
`endif
            end else if (split_q && !split_hi_q && !mem_rsp_i.fault &&
                         (req_q.we || (live_q && !flush_i))) begin
              // The low beat of a split misaligned access completed without a
              // fault: latch its window and offer the high beat. The endpoint
              // does not return to ST_IDLE in between, so the two beats are one
              // transaction and no other access can interleave. A low beat that
              // *faults* falls through to the completion below and reports the
              // access fault without a second beat.
              split_lo_q       <= mem_rsp_i.rdata;
              split_hi_q       <= 1'b1;
              state_q          <= ST_REQ;
            end else begin
            if (mem_rsp_i.fault) begin
              access_fault_ctr_q <= access_fault_ctr_q + 32'd1;
              last_fault_cause_q <= (req_q.we || req_q.is_amo || req_q.is_sc)
                                    ? EXC_STORE_ACCESS : EXC_LOAD_ACCESS;
              last_fault_tval_q  <= tval_q;
            end

            if (req_q.is_sc) begin
              if (mem_rsp_i.fault) sc_fail_ctr_q <= sc_fail_ctr_q + 32'd1;
              else                 sc_ok_ctr_q   <= sc_ok_ctr_q   + 32'd1;
            end

            rsp_ctr_q <= rsp_ctr_q + 32'd1;
            if (fast_wait_bypass_c && rsp_ready_o) begin
              state_q <= ST_IDLE;
            end else begin
              rsp_q.id    <= req_q.id;
              rsp_q.fault <= wait_fault_c;
              rsp_q.tval  <= tval_q;
              rsp_q.cause <= (req_q.we || req_q.is_amo || req_q.is_sc)
                             ? EXC_STORE_ACCESS : EXC_LOAD_ACCESS;
              // An AMO's response is the *old* value, extracted exactly like a
              // load of the access width (the atomic op itself happened in the
              // memory system, inside the one transaction). An SC reports its
              // status, not a memory value: 0 when it performed its write, 1 when
              // it did not (and then there was no write at all).
              rsp_q.data  <= req_q.is_sc ? SC_OK
                           : (req_q.we ? 64'd0 : extracted_c);
              rsp_valid_q <= 1'b1;
`ifdef MOSAIC_LRSC_MUTANT_SC_DOUBLE_WRITE
              // NEGATIVE CONTROL: a successful SC performs its write a second
              // time -- "an SC that succeeds but writes twice". The final memory
              // value is unchanged (the second write stores the same data), which
              // is exactly why the case counts transactions per SC rather than
              // only comparing the end state.
              if (req_q.is_sc && !mem_rsp_i.fault && !sc_rewrite_q) begin
                sc_rewrite_q <= 1'b1;
                state_q      <= ST_REQ;
              end else begin
                sc_rewrite_q <= 1'b0;
                state_q      <= ST_DONE;
              end
`else
              state_q   <= ST_DONE;
`endif
            end
            end
          end
        end

        // ------------------------------------------------- the atomic write beat
        // The write beat is offered while this state holds. `mem_req_valid_o`
        // is high here, so the read and the write are adjacent on the port with
        // no other request accepted in between: the two beats are one
        // indivisible operation.
        ST_AMO_W: begin
          if (mem_req_ready_i) begin
            txn_ctr_q <= txn_ctr_q + 32'd1;
            state_q   <= ST_AMO_WAIT;
          end
        end

        // -------------------------------------------------- the write's ack
        ST_AMO_WAIT: begin
          if (mem_rsp_valid_i) begin
            // The transaction completes. The value reported is the *old* one,
            // latched from the read beat and shifted out by `extracted_c`
            // (which reads `amo_old_q` in this state); the fault is the write's.
            rsp_q.id    <= req_q.id;
            rsp_q.fault <= mem_rsp_i.fault;
            rsp_q.tval  <= tval_q;
            rsp_q.cause <= EXC_STORE_ACCESS;
            rsp_q.data  <= extracted_c;
            rsp_valid_q <= 1'b1;
            if (mem_rsp_i.fault) begin
              access_fault_ctr_q <= access_fault_ctr_q + 32'd1;
              last_fault_cause_q <= EXC_STORE_ACCESS;
              last_fault_tval_q  <= tval_q;
            end
            rsp_ctr_q <= rsp_ctr_q + 32'd1;
`ifdef MOSAIC_AMO_MUTANT_SPLIT
            amo_pending_q <= 1'b0;
`endif
            state_q   <= ST_DONE;
          end
        end

        ST_DONE: begin
          // The response is held. A new request cannot be accepted until it
          // leaves, which is what makes `req_ready_o` an honest statement about
          // this module's capacity rather than a guess.
          if (commit_rsp_c) begin
            state_q <= ST_IDLE;
          end
        end

        default: state_q <= ST_IDLE;
      endcase
      // An unaccepted speculative beat can be cancelled without a memory
      // response. Accepted beats remain in WAIT and keep their original owner.
      // Committed ordinary stores are irreversible and continue across flush.
      if (!live_q && !req_q.we && (state_q == ST_REQ || state_q == ST_AMO_W) &&
          !mem_req_valid_o) begin
        rsp_q.id <= req_q.id;
        rsp_q.fault <= 1'b0;
        rsp_q.data <= 64'd0;
        rsp_q.cause <= 64'd0;
        rsp_q.tval <= tval_q;
        rsp_valid_q <= 1'b1;
        state_q <= ST_DONE;
      end
`ifdef MOSAIC_LSU_MUTANT_FREE_ON_FLUSH
      if (flush_i) begin
        state_q <= ST_IDLE;
        rsp_valid_q <= 1'b0;
      end
`endif
    end
  end

endmodule

`endif  // MOSAIC_LSU_ENDPOINT_SV_
