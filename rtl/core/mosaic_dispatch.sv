// ============================================================================
// mosaic_dispatch -- the front of the machine (work package I-023).
//
// Up to LANES decoded macros per cycle are allocated -- a rename group, a ROB
// entry each -- and then inserted through the fixed service ports when their
// queues can take them. The two steps are decoupled, because the allocation is
// irrevocable (rename's free list, the ROB occupancy and the descriptor store
// all move) while the insert may have to wait for issue-queue space. The macros
// wait in a small dispatch queue whose depth is argued below.
//
// ------------------------------------------------------- ordered allocation
//
// Ordinary cluster macros form an ordered allocation prefix of up to LANES.
// A branch, memory, system, vector or illegal macro ends a younger-lane prefix;
// a special head uses its existing single service. Admission accounts for ROB,
// dispatch queue, shared physical-tag and rename-journal capacity before rename
// is offered anything. Only accepted macros leave decode; an unallocated tail
// remains owned by the decode queue.
//
// Allocation width is independent of service width: the two cluster insert
// ports still take at most one macro each, and memory/system remain serialized.
//
// What is deliberately one-wide, and why:
//
//   * a **memory** macro (load/store/AMO/LR/SC) leaves through the single memory
//     insert port into the load or store queue. It captures its operands into
//     the queue at insert, so it needs a value the issue-queue path does not; a
//     second one in the same cycle would need a second operand-capture path and
//     a second queue port, neither of which exists.
//   * a **system or vector** macro is resolved at the architectural boundary and
//     is single-issue by construction (the vector engine is held to one macro in
//     flight for real, I-059).
//   * a **control transfer** allocates alone. The barrier that holds younger
//     work is one bit with one recovery point; two transfers in one group would
//     need two, and a machine that half-widened there would be worse than a
//     narrow one.
//
// A macro the machine has no path for is *not* refused: it allocates alone,
// carrying an allocation-time exception, and the machine takes a precise
// illegal-instruction trap at the ROB head (fault PC, original encoding as
// tval). Nothing halts.
//
// The fixed cluster affinity walks the built queues one walk slot per
// *cluster-routed* allocation: every allocated macro that leaves through a
// cluster insert port and is not pinned to the shared route takes the next
// slot. MUL/DIV and FP macros use cluster 0's shared-unit path and the
// memory/system/vector ports are not cluster queues at all; neither consumes a
// nominal cluster slot, so a bundle of {FMA, ADD} repeated still visits every
// built queue instead of skipping the ones the raw lane number would name.
// Colliding queued macros insert on
// separate cycles in program order, independent of allocation width.
//
// ------------------------------------------------------- unsupported macros
//
// What this package still refuses is an invalid decode and, until a trap vector
// is installed, ECALL/EBREAK -- the two system instructions whose whole
// architectural effect is to trap. Dispatching a macro the machine cannot
// complete would leave it in the ROB for ever, so the refusal happens **before
// the group is presented to rename**: nothing is allocated, nothing is leaked,
// and the machine stops cleanly at that instruction instead of executing
// something wrong. That ordering is the whole reason the check sits here rather
// than at the issue queue: rename has already allocated by the time the issue
// queue could have refused.
//
// Loads and stores used to be on that list. They are not any more: the memory
// path (I-033..I-038) is integrated, and a memory macro leaves through the
// dedicated insert port below instead of through a cluster. It cannot hang,
// because the LSU always completes a load and a store is complete the moment its
// operands are -- see mosaic_core.sv.
//
// CSR and system macros were on that list too, and are not any more: I-019's CSR
// file and I-020's interrupt decision are integrated, and a system macro leaves
// through its own insert port, to be resolved by the core's system unit when it
// reaches the ROB head. See the system insert port's note for why that boundary
// and not an execution unit.
//
// FENCE and FENCE.I were the last entry on that list and are not any more
// (I-037). They leave through the same system insert port: the ordering a fence
// enforces is a property of the memory path and the fetch front end, neither of
// which a cluster can see, so the core's system unit resolves them at the ROB
// head exactly as it resolves a CSR access.
//
// ---------------------------------------------------------------- operands
//
// The issue queue has exactly two operand slots per uop, and the ISA's second
// ALU operand is not always a register. The fold is done here, at the one place
// that knows both the decode and the immediate, and it follows
// mosaic_bringup_core.sv -- the ISA reference whose case passes:
//
//   * `alu_b = uses_rs2 ? rs2_val : imm`, so an instruction that does not use
//     rs2 gets its immediate in the second slot as a ready constant;
//   * `alu_a = is_auipc ? pc : (uses_rs1 ? rs1_val : 0)`, so AUIPC's first
//     operand is the macro's own PC, also folded here as a ready constant;
//   * a source the instruction does not use is addressed as x0, which rename
//     reports ready with value zero;
//   * a source that resolves to the **architectural initial mapping** -- a
//     register the program has not written since reset -- is folded to a ready
//     constant zero by the same mechanism. Waiting for its writeback is the
//     deadlock CASE=core.unwritten_reg_read reproduces: the initial mapping's
//     producer does not exist, so the wakeup the issue queue would wait for is
//     never broadcast. The recognition is `!rsN_is_x0 && !gen_valid[rsN_tag]`,
//     exact and not a guess: rename's `gen_valid[tag]` is set by an allocation
//     and cleared only by the undo of that same allocation, so a tag with it
//     clear is a tag no allocation has ever taken -- which is what an initial
//     mapping is. A `(tag, generation)` test would *not* do: the first
//     allocation of a tag also carries generation 0, and a register a real
//     producer wrote must take the ordinary ready/wakeup path rather than be
//     shadowed by the constant. (Two negative controls break one half each:
//     `MOSAIC_DISPATCH_MUTANT_NO_INIT_CONST` removes the fold, and
//     `MOSAIC_DISPATCH_MUTANT_ALL_INIT_CONST` applies it to every source.)
//
// A source whose producer has already written (`rsN_ready`) has its final value
// in the PRF, and the value is read there **at insert time**, not at allocation:
//
//   * the readiness of a captured (tag, generation) is re-decided every cycle
//     through the writeback arbiter's ready table, so a source that becomes
//     durable while the macro waits for issue-queue space is inserted ready;
//   * a source that becomes durable in exactly the insert cycle is covered by
//     the issue queue's *same-cycle* wakeup, which it applies to the entry it
//     is taking in that cycle (verified in mosaic_iq.sv: `grant_a = wu_hit1 ?
//     wu_val : ins_src1_val`, and the insert path matches the broadcast), so
//     the entry never arrives not-ready for a wakeup that already happened;
//   * a source that becomes durable later is covered by the broadcast.
//
// Latching readiness at allocation instead (`MOSAIC_DISPATCH_MUTANT_LATCH_READY`)
// loses the middle case: the macro is inserted not-ready after the broadcast it
// needed has already gone, and it waits forever.
//
// ------------------------------------------------------------- back-pressure
//
// If the target issue queue cannot take the macro, it stays in the queue and
// the same head is re-offered next cycle. The ROB entry and the rename
// allocation are not rolled back, so a macro waiting to insert can delay the
// retirement of *itself and everything younger* -- never of anything older.
// Depth 8 cannot deadlock: insertion is strictly in allocation order, so a
// consumer is never in an issue queue before its producer. Every source of a
// not-ready entry therefore names a producer that is either already inserted or
// already written, and the induction bottoms out at the oldest queued macro,
// whose sources are by construction already durable. A full dispatch queue
// stalls allocation; it cannot stall the drain of work that is already in the
// machine.
//
// -------------------------------------------------------------- the barrier
//
// `barrier` (driven by the core) stops allocation while a branch is unresolved.
// It is the conservative recovery this package ships; see mosaic_core.sv.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"

localparam int unsigned DSP_XLEN   = mosaic_cfg_pkg::MOSAIC_XLEN;
localparam int unsigned DSP_TAG_W  = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG;
localparam int unsigned DSP_PGEN_W = mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN;
localparam int unsigned DSP_IGEN_W = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned DSP_IDX_W  = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned DSP_RGEN_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
localparam int unsigned DSP_UOP_W  = 3;
localparam int unsigned DSP_UOP_ID_W = DSP_IDX_W + DSP_RGEN_W + DSP_UOP_W;
localparam int unsigned DSP_ROB_N    = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
localparam int unsigned DSP_OCC_W    = $clog2(DSP_ROB_N + 1);
localparam int unsigned DSP_BANKS  = mosaic_cfg_pkg::MOSAIC_PRF_BANKS;
localparam int unsigned DSP_BANK_W = mosaic_cfg_pkg::MOSAIC_PRF_BANK_W;
// The width of a bank *index* (a PRF read-port selector), which is not the
// same as the encoded bank-field width above: two banks need one index bit.
localparam int unsigned DSP_BANK_IDX_W = (DSP_BANKS <= 1) ? 1 : $clog2(DSP_BANKS);
localparam int unsigned DSP_ENTRIES = mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES;
// The elaborated cluster topology, at file scope so the port list can size the
// per-cluster buses. DSP_CLUSTERS is the generated constant and nothing else:
// this module has no separate cluster-count parameter, because a port width
// derived from one and an instance count derived from the other could disagree.
localparam int unsigned DSP_CLUSTERS = mosaic_cfg_pkg::MOSAIC_CLUSTERS;
localparam int unsigned DSP_CLS_W  = (DSP_CLUSTERS <= 1) ? 1 : $clog2(DSP_CLUSTERS);
localparam int unsigned DSP_TGT_W  = DSP_CLS_W;
localparam int unsigned DSP_N_UNITS = DSP_CLUSTERS + 2;
localparam int unsigned DSP_ST_W    = (DSP_N_UNITS <= 1) ? 1 : $clog2(DSP_N_UNITS);
// The two non-cluster routable targets. The shared MUL/DIV/FP unit is reached
// through cluster 0's queue (dispatch pins those macros there), and the LSU is
// reached through the memory insert port.
localparam int unsigned DSP_SHARED_UNIT = DSP_CLUSTERS;
localparam int unsigned DSP_LSU_UNIT    = DSP_CLUSTERS + 1;
// The fixed service queue absorbs allocation bursts while its cluster
// ports and serialized memory/system ports drain in order. Full means admission
// stops, never that a decoded tail is dropped; the no-deadlock argument is above.
localparam int unsigned DSP_CFG_LANES = (mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH <
                                          mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH)
                                         ? mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH
                                         : mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH;
localparam int unsigned DSP_DEPTH  = (DSP_CFG_LANES > 4) ? (2 * DSP_CFG_LANES) : 8;
localparam int unsigned DSP_CNT_W  = $clog2(DSP_DEPTH + 1);
// Allocation width and the fixed service topology are separate contracts.
/* verilator lint_off UNUSEDSIGNAL */
module mosaic_dispatch #(
    // The core selects min(rename width, dispatch width); neither generated
    // width is required to equal the other. The cluster count is not a
    // parameter: the module is sized by the generated MOSAIC_CLUSTERS (see the
    // file-scope DSP_CLUSTERS block), the same constant the core's fabric
    // generates from.
    parameter int unsigned LANES = (mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH <
                                   mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH)
                                  ? mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH
                                  : mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH,
    parameter int unsigned EXTRA_WU    = 0,
    parameter int unsigned EXTRA_RQ    = 0,
    parameter bit          DUAL_PRF_RD = 1'b0,
    localparam int unsigned DSP_EWU_N  = (EXTRA_WU > 0) ? EXTRA_WU : 1,
    localparam int unsigned DSP_ERQ_N  = (EXTRA_RQ > 0) ? EXTRA_RQ : 1
) (
    input  logic                        clk,
    input  logic                        rst,

    // ------------------------------------------------- the fabric strategy
    // I-029 integration. Low is the fixed baseline: the walking affinity
    // cursor distributes allocated macros over the built clusters, and
    // MUL/DIV and FP macros go to cluster 0 because that queue's grant is the
    // one routed to the shared units. High replaces that fixed cursor
    // with the I-029 locality/least-loaded/age policy (`mosaic_steering`),
    // which sees the same routable targets (the DSP_CLUSTERS clusters and the two
    // shared routes) and the same capacity matrix the core states below.
    //
    // The two strategies are the *same machine with one decision changed*,
    // which is what makes their comparison an experiment rather than two
    // designs. The strategy is a runtime input and not a parameter so a case
    // can run the same program, with the same seed, through both.
    input  logic                        fab_dyn,
    input  logic [1:0]                  fab_sched_mode,
    input  logic                        lt_steer_en_i      = 1'b0,
    input  logic [DSP_CLS_W-1:0]        lt_steer_cluster_i = {DSP_CLS_W{1'b0}},
    input  logic                        rc_rd_hit_i        = 1'b0,
    input  logic [DSP_XLEN-1:0]         rc_rd_data_i       = {DSP_XLEN{1'b0}},
    input  logic                        fast_disp_en_i     = 1'b0,
    input  logic                        fast_bpu_en_i      = 1'b0,
    input  logic                        wu0_valid_i        = 1'b0,
    input  logic [DSP_TAG_W-1:0]        wu0_tag_i          = {DSP_TAG_W{1'b0}},
    input  logic [DSP_IGEN_W-1:0]       wu0_gen_i          = {DSP_IGEN_W{1'b0}},
    input  logic [DSP_XLEN-1:0]         wu0_val_i          = {DSP_XLEN{1'b0}},
    input  logic                        wu1_valid_i        = 1'b0,
    input  logic [DSP_TAG_W-1:0]        wu1_tag_i          = {DSP_TAG_W{1'b0}},
    input  logic [DSP_IGEN_W-1:0]       wu1_gen_i          = {DSP_IGEN_W{1'b0}},
    input  logic [DSP_XLEN-1:0]         wu1_val_i          = {DSP_XLEN{1'b0}},
    input  logic                        wu2_valid_i        = 1'b0,
    input  logic [DSP_TAG_W-1:0]        wu2_tag_i          = {DSP_TAG_W{1'b0}},
    input  logic [DSP_IGEN_W-1:0]       wu2_gen_i          = {DSP_IGEN_W{1'b0}},
    input  logic [DSP_XLEN-1:0]         wu2_val_i          = {DSP_XLEN{1'b0}},
    input  logic                        wu3_valid_i        = 1'b0,
    input  logic [DSP_TAG_W-1:0]        wu3_tag_i          = {DSP_TAG_W{1'b0}},
    input  logic [DSP_IGEN_W-1:0]       wu3_gen_i          = {DSP_IGEN_W{1'b0}},
    input  logic [DSP_XLEN-1:0]         wu3_val_i          = {DSP_XLEN{1'b0}},
    input  logic                        wu4_valid_i        = 1'b0,
    input  logic [DSP_TAG_W-1:0]        wu4_tag_i          = {DSP_TAG_W{1'b0}},
    input  logic [DSP_IGEN_W-1:0]       wu4_gen_i          = {DSP_IGEN_W{1'b0}},
    input  logic [DSP_XLEN-1:0]         wu4_val_i          = {DSP_XLEN{1'b0}},
    input  logic [DSP_EWU_N-1:0]            wux_valid_i    = '0,
    input  logic [DSP_EWU_N*DSP_TAG_W-1:0]  wux_tag_i      = '0,
    input  logic [DSP_EWU_N*DSP_IGEN_W-1:0] wux_gen_i      = '0,
    input  logic [DSP_EWU_N*DSP_XLEN-1:0]   wux_val_i      = '0,

    // ------------------------------------------------------ decoded macros in
    // Oldest-first decode lanes; every instruction keeps its own identity.
    input  logic                        dec_valid [0:LANES-1],
    input  mosaic_pkg::decode_ctl_t      dec_ctl [0:LANES-1],
    input  logic [DSP_XLEN-1:0]          dec_pc [0:LANES-1],
    input  logic [2:0]                   dec_len [0:LANES-1],
    input  logic [31:0]                  dec_bits [0:LANES-1],

    // Rename shares its physical free pool across the integer/FP namespaces.
    input  logic [DSP_TAG_W:0]           rename_free_count,
    input  logic [$clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES+1)-1:0]
                                        rename_journal_free_count,
    output logic                        alloc_req [0:LANES-1],
    output logic [4:0]                  alloc_rd [0:LANES-1],
    output logic                        alloc_is_fp [0:LANES-1],
    input  logic                        alloc_accepted [0:LANES-1],
    input  logic                        alloc_exhausted [0:LANES-1],
    input  logic                        alloc_squashed [0:LANES-1],
    input  logic                        alloc_is_x0 [0:LANES-1],
    input  logic                        alloc_new_valid [0:LANES-1],
    input  logic [DSP_TAG_W-1:0]         alloc_new_tag [0:LANES-1],
    input  logic [DSP_IGEN_W-1:0]        alloc_new_gen [0:LANES-1],
    input  logic [DSP_TAG_W-1:0]         alloc_dst2_tag_i [0:LANES-1] = '{default: '0},
    input  logic [DSP_IGEN_W-1:0]        alloc_dst2_gen_i [0:LANES-1] = '{default: '0},

    // Sources 3*k..3*k+2 belong to decode lane k.
    output logic [4:0]                  rs_addr [0:3*LANES-1],
    output logic                        rs_is_fp [0:3*LANES-1],
    input  logic                        rs_is_x0 [0:3*LANES-1],
    input  logic                        rs_bypass [0:3*LANES-1],
    input  logic [DSP_TAG_W-1:0]         rs_tag [0:3*LANES-1],
    input  logic [DSP_IGEN_W-1:0]        rs_gen [0:3*LANES-1],
    input  logic [DSP_ENTRIES-1:0]       gen_valid,

    // Capacity is checked before irreversible rename allocation.
    input  logic [$clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES+1)-1:0]
                                        rob_free_count,
    output logic                        rob_alloc_valid [0:LANES-1],
    output logic [DSP_TAG_W-1:0]         rob_alloc_tag [0:LANES-1],
    output logic [DSP_XLEN-1:0]          rob_alloc_pc [0:LANES-1],
    output logic [3:0]                  rob_alloc_num_uops [0:LANES-1],
    output logic                        rob_alloc_exc [0:LANES-1],
    output logic                        rob_alloc_open [0:LANES-1],
    input  logic                        rob_alloc_ok [0:LANES-1],
    input  logic                        rob_alloc_refused [0:LANES-1],
    input  logic [DSP_IDX_W-1:0]         rob_alloc_index [0:LANES-1],
    input  logic [DSP_RGEN_W-1:0]        rob_alloc_gen [0:LANES-1],

    output logic                        desc_wr_valid [0:LANES-1],
    output logic [DSP_IDX_W-1:0]         desc_wr_index [0:LANES-1],
    output logic [DSP_TAG_W-1:0]         desc_wr_tag [0:LANES-1],
    output logic [DSP_PGEN_W-1:0]        desc_wr_gen [0:LANES-1],
    output logic [4:0]                  desc_wr_rd [0:LANES-1],
    output logic                        desc_wr_reg_we [0:LANES-1],
    output logic                        desc_wr_is_store [0:LANES-1],
    output logic [2:0]                  desc_wr_len [0:LANES-1],
    output logic [31:0]                 desc_wr_insn [0:LANES-1],

    // ------------------------------------------- ready table query (arbiter)
    output logic [2:0]                  rq_valid,
    output logic [2:0][DSP_TAG_W-1:0]   rq_tag,
    output logic [2:0][DSP_IGEN_W-1:0]  rq_gen,
    input  logic [2:0]                  rq_written,
    output logic [DSP_ERQ_N-1:0]             rqx_valid_o,
    output logic [DSP_ERQ_N*DSP_TAG_W-1:0]   rqx_tag_o,
    output logic [DSP_ERQ_N*DSP_IGEN_W-1:0]  rqx_gen_o,
    input  logic [DSP_ERQ_N-1:0]             rqx_written_i = '1,

    // ------------------------------------------------- PRF operand read ports
    output logic [DSP_BANKS-1:0]             prf_rd_valid,
    output logic [DSP_BANKS*DSP_TAG_W-1:0]   prf_rd_tag,
    output logic [DSP_BANKS*DSP_PGEN_W-1:0]  prf_rd_gen,
    input  logic [DSP_BANKS-1:0]             prf_rsp_valid,
    input  logic [DSP_BANKS-1:0]             prf_rsp_gen_mismatch,
    input  logic [DSP_BANKS-1:0]             prf_rsp_never_written,
    input  logic [DSP_BANKS*DSP_XLEN-1:0]    prf_rsp_data,
    output logic [DSP_BANKS-1:0]             prf_rd2_valid,
    output logic [DSP_BANKS*DSP_TAG_W-1:0]   prf_rd2_tag,
    output logic [DSP_BANKS*DSP_PGEN_W-1:0]  prf_rd2_gen,
    input  logic [DSP_BANKS-1:0]             prf_rsp2_valid         = '0,
    input  logic [DSP_BANKS-1:0]             prf_rsp2_gen_mismatch  = '0,
    input  logic [DSP_BANKS-1:0]             prf_rsp2_never_written = '0,
    input  logic [DSP_BANKS*DSP_XLEN-1:0]    prf_rsp2_data          = '0,

    // ---------------------------------------------- memory insert (LQ / SQ)
    // A load or store macro leaves dispatch here instead of entering a cluster:
    // its address operands are already in this module's own operand pipeline
    // (base in slot 1, the store payload in slot 2, the offset in the decoded
    // immediate), the address adder lives in the LSU, and neither queue has an
    // execution unit to issue into. So the macro is *allocated* into its queue
    // in the same cycle its operands become readable, exactly as an ALU macro is
    // inserted into a cluster, and the memory path's completion is what makes it
    // ready to retire.
    //
    // The handshake is the same transport rule the cluster insert uses: `valid`
    // with the payload held stable until `ready`. `mem_ins_ready_i` is the
    // core's composition of the target queue's room and, for a store, the
    // writeback path's willingness to take its completion in this very cycle --
    // a store owns a cluster-style completion at allocation, and it must be
    // taken there, because the store has no other completion to offer later.
    output logic                        mem_ins_valid,
    input  logic                        mem_ins_ready,
    output logic                        mem_ins_is_store,
    // F/D (I-050): this memory macro's register operand is an f-register (an FP
    // load), so the core NaN-boxes a 32-bit result on the way back.
    output logic                        mem_ins_is_fp,
    output logic [DSP_UOP_ID_W-1:0]     mem_ins_id,
    output logic [DSP_XLEN-1:0]         mem_ins_base,
    output logic [DSP_XLEN-1:0]         mem_ins_imm,
    output logic [2:0]                  mem_ins_size,
    output logic                        mem_ins_signed,
    // A extension (I-039): the macro is an atomic read-modify-write. The fields
    // travel with the memory insert bus exactly as the rest of the memory
    // metadata does, so the integration does not re-decode the instruction.
    output logic                        mem_ins_is_amo,
    output mosaic_pkg::amo_op_e         mem_ins_amo_op,
    output logic                        mem_ins_amo_aq,
    output logic                        mem_ins_amo_rl,
    // LR/SC (I-040). The class travels with the memory insert bus for the same
    // reason the AMO's does: the integration recognises the macro from what
    // dispatch says, not by re-decoding the instruction.
    output logic                        mem_ins_is_lr,
    output logic                        mem_ins_is_sc,
    output logic [DSP_XLEN-1:0]         mem_ins_data,
    output logic [DSP_TAG_W-1:0]        mem_ins_dst_tag,
    output logic [DSP_IGEN_W-1:0]       mem_ins_dst_gen,
    output logic                        mem_ins_dst_x0,
    output logic                        mem_ins_data_valid_o,
    output logic [DSP_TAG_W-1:0]        mem_ins_data_tag_o,
    output logic [DSP_IGEN_W-1:0]       mem_ins_data_gen_o,
    output logic [DSP_XLEN-1:0]         mem_ins_st_wb_val_o,
    output logic                        mem_ins_br_valid_o,
    output logic                        mem_ins_br_taken_o,
    output logic                        mem_ins_aux_wb_valid_o,
    output logic [DSP_TAG_W-1:0]        mem_ins_aux_wb_tag_o,
    output logic [DSP_IGEN_W-1:0]       mem_ins_aux_wb_gen_o,
    output logic [DSP_XLEN-1:0]         mem_ins_aux_wb_val_o,

    // Optional 2nd parallel memory insert port (Load+Load / Load+Store / Store+Load, default-off)
    output logic                        mem_ins2_valid,
    input  logic                        mem_ins2_ready = 1'b0,
    output logic                        mem_ins2_is_store,
    output logic                        mem_ins2_is_fp,
    output logic [DSP_UOP_ID_W-1:0]     mem_ins2_id,
    output logic [DSP_XLEN-1:0]         mem_ins2_base,
    output logic [DSP_XLEN-1:0]         mem_ins2_imm,
    output logic [2:0]                  mem_ins2_size,
    output logic                        mem_ins2_signed,
    output logic [DSP_XLEN-1:0]         mem_ins2_data,
    output logic [DSP_TAG_W-1:0]        mem_ins2_dst_tag,
    output logic [DSP_IGEN_W-1:0]       mem_ins2_dst_gen,
    output logic                        mem_ins2_dst_x0,
    output logic                        mem_ins2_data_valid_o,
    output logic [DSP_TAG_W-1:0]        mem_ins2_data_tag_o,
    output logic [DSP_IGEN_W-1:0]       mem_ins2_data_gen_o,
    output logic [DSP_XLEN-1:0]         mem_ins2_st_wb_val_o,
    output logic                        mem_ins2_br_valid_o,
    output logic                        mem_ins2_br_taken_o,

    // ------------------------------------------------- system insert (I-019)
    // A CSR write/read, ECALL, EBREAK, MRET, WFI or FENCE/FENCE.I leaves
    // dispatch here instead of entering a cluster or a memory queue. It has no
    // execution unit: it is *resolved at the architectural boundary*, because a
    // CSR read must see the CSR state left by every older instruction and a CSR
    // write must not be visible until its own instruction retires, and a fence
    // must not complete until every older memory access has. So the macro is
    // allocated into the ROB like any other and its payload is staged for the
    // core's system unit (mosaic_core.sv section 10a), which acts when the macro
    // reaches the ROB head.
    //
    // A fence is on this port rather than on a cluster because the ordering it
    // enforces is a property of the whole memory path (the queues and the
    // endpoint) and of the fetch front end for FENCE.I, none of which a cluster
    // can see. The core's system unit applies the drain-and-block rule and, for
    // FENCE.I, the front-end invalidation (I-037).
    //
    // The transport rule is the cluster's: `valid` with the payload held stable
    // until `ready`. The operand is the CSR instruction's write operand -- the
    // rs1 register value for the register forms and the zero-extended 5-bit
    // `zimm` for the immediate forms -- and it is captured here for the same
    // reason a store's operands are: there is no issue queue behind this macro
    // to deliver a later wakeup, so a source that is not yet written has no
    // value to capture and the insert waits.
    output logic                        sys_ins_valid,
    input  logic                        sys_ins_ready,
    output logic [DSP_UOP_ID_W-1:0]     sys_ins_id,
    output logic [11:0]                 sys_ins_csr_addr,
    output logic [1:0]                  sys_ins_csr_op,
    output logic                        sys_ins_csr_reads,
    output logic                        sys_ins_csr_writes,
    output logic                        sys_ins_is_ecall,
    output logic                        sys_ins_is_ebreak,
    output logic                        sys_ins_is_mret,
    output logic                        sys_ins_is_sret,
    output logic                        sys_ins_is_wfi,
    output logic                        sys_ins_is_fetch_fault,
    output logic [4:0]                  sys_ins_fetch_cause,
    // FENCE and FENCE.I are the other two macros the system unit resolves; they
    // carry no operand the core uses (the ISA defines fence's fields as
    // ordering hints this profile does not interpret) so the two class bits are
    // the whole payload beyond the identity.
    output logic                        sys_ins_is_fence,
    output logic                        sys_ins_is_fence_i,
    // SFENCE.VMA (I-046): a system macro with two source operands -- rs1 is the
    // address, rs2 the ASID -- and the two `has` bits say which operand names a
    // dimension rather than "all". The system unit resolves it at the ROB head.
    output logic                        sys_ins_is_sfence_vma,
    output logic                        sys_ins_sfence_has_va,
    output logic                        sys_ins_sfence_has_asid,
    output logic                        sys_ins_is_sinval_vma,
    output logic                        sys_ins_is_sfence_w_inval,
    output logic                        sys_ins_is_sfence_inval_ir,
    output logic                        sys_ins_is_hfence_vvma,
    output logic                        sys_ins_is_hfence_gvma,
    // V (I-059): a vector macro leaves through this same port, because it is
    // resolved at the same boundary -- the ROB head -- for the same reason a CSR
    // instruction is: its configuration (vtype/vl) must be the one left by every
    // older instruction, and its element progress must not be visible until it
    // retires. `sys_ins_is_vec` distinguishes it from the scalar system macros;
    // `sys_ins_vec` is the reduced decode the core's vector engine consumes.
    output logic                        sys_ins_is_vec,
    output mosaic_pkg::vec_payload_t    sys_ins_vec,
    output logic [DSP_XLEN-1:0]         sys_ins_src1_val,
    output logic [DSP_XLEN-1:0]         sys_ins_src2_val,
    output logic [DSP_TAG_W-1:0]        sys_ins_dst_tag,
    output logic [DSP_IGEN_W-1:0]       sys_ins_dst_gen,
    output logic                        sys_ins_dst_x0,

    // ------------------------------------------------ cluster insert (one per
    // ---------------------------------------------------------- cluster)
    // One bus per physical cluster, indexed 0..DSP_CLUSTERS-1 -- the elaborated
    // topology, not a fixed pair. Index 0 is also the shared MUL/DIV/FP route:
    // dispatch pins those macros to cluster 0's queue, whose grant the core
    // routes to the shared units.
    output logic                        c_ins_valid [0:DSP_CLUSTERS-1],
    input  logic                        c_ins_ready [0:DSP_CLUSTERS-1],
    output logic [DSP_UOP_ID_W-1:0]     c_ins_uop [0:DSP_CLUSTERS-1],
    output mosaic_uop_pkg::uop_meta_t   c_ins_meta [0:DSP_CLUSTERS-1],
    output logic [DSP_XLEN-1:0]         c_ins_imm [0:DSP_CLUSTERS-1],
    output logic [DSP_TAG_W-1:0]         c_ins_src1_tag [0:DSP_CLUSTERS-1],
    output logic [DSP_IGEN_W-1:0]        c_ins_src1_gen [0:DSP_CLUSTERS-1],
    output logic                        c_ins_src1_ready [0:DSP_CLUSTERS-1],
    output logic [DSP_XLEN-1:0]         c_ins_src1_val [0:DSP_CLUSTERS-1],
    output logic [DSP_TAG_W-1:0]         c_ins_src2_tag [0:DSP_CLUSTERS-1],
    output logic [DSP_IGEN_W-1:0]        c_ins_src2_gen [0:DSP_CLUSTERS-1],
    output logic                        c_ins_src2_ready [0:DSP_CLUSTERS-1],
    output logic [DSP_XLEN-1:0]         c_ins_src2_val [0:DSP_CLUSTERS-1],
    output logic [DSP_TAG_W-1:0]         c_ins_src3_tag [0:DSP_CLUSTERS-1],
    output logic [DSP_IGEN_W-1:0]        c_ins_src3_gen [0:DSP_CLUSTERS-1],
    output logic                        c_ins_src3_ready [0:DSP_CLUSTERS-1],
    output logic [DSP_XLEN-1:0]         c_ins_src3_val [0:DSP_CLUSTERS-1],
    output logic [DSP_TAG_W-1:0]         c_ins_dst_tag [0:DSP_CLUSTERS-1],
    output logic [DSP_IGEN_W-1:0]        c_ins_dst_gen [0:DSP_CLUSTERS-1],

    // Optional 2nd parallel cluster insert port per cluster (default-off)
    output logic                        c_ins1_valid [0:DSP_CLUSTERS-1],
    input  logic                        c_ins1_ready [0:DSP_CLUSTERS-1] = '{default:1'b0},
    output logic [DSP_UOP_ID_W-1:0]     c_ins1_uop [0:DSP_CLUSTERS-1],
    output mosaic_uop_pkg::uop_meta_t   c_ins1_meta [0:DSP_CLUSTERS-1],
    output logic [DSP_XLEN-1:0]         c_ins1_imm [0:DSP_CLUSTERS-1],
    output logic [DSP_TAG_W-1:0]        c_ins1_src1_tag [0:DSP_CLUSTERS-1],
    output logic [DSP_IGEN_W-1:0]       c_ins1_src1_gen [0:DSP_CLUSTERS-1],
    output logic                        c_ins1_src1_ready [0:DSP_CLUSTERS-1],
    output logic [DSP_XLEN-1:0]         c_ins1_src1_val [0:DSP_CLUSTERS-1],
    output logic [DSP_TAG_W-1:0]        c_ins1_src2_tag [0:DSP_CLUSTERS-1],
    output logic [DSP_IGEN_W-1:0]       c_ins1_src2_gen [0:DSP_CLUSTERS-1],
    output logic                        c_ins1_src2_ready [0:DSP_CLUSTERS-1],
    output logic [DSP_XLEN-1:0]         c_ins1_src2_val [0:DSP_CLUSTERS-1],
    output logic [DSP_TAG_W-1:0]        c_ins1_src3_tag [0:DSP_CLUSTERS-1],
    output logic [DSP_IGEN_W-1:0]       c_ins1_src3_gen [0:DSP_CLUSTERS-1],
    output logic                        c_ins1_src3_ready [0:DSP_CLUSTERS-1],
    output logic [DSP_XLEN-1:0]         c_ins1_src3_val [0:DSP_CLUSTERS-1],
    output logic [DSP_TAG_W-1:0]        c_ins1_dst_tag [0:DSP_CLUSTERS-1],
    output logic [DSP_IGEN_W-1:0]       c_ins1_dst_gen [0:DSP_CLUSTERS-1],

    // ------------------------------------------------ the fabric's own state
    // I-029: the clusters' issue-queue occupancy, which the dynamic policy
    // reads as the least-loaded key. They come straight from the clusters'
    // `o_count` ports; dispatch does not compute a second occupancy of its
    // own, because a policy that guesses the machine's load is not measuring
    // anything.
    input  logic [31:0]                 c_count_i [0:DSP_CLUSTERS-1],
    // The allocation-time affinity, one entry per allocation lane, exposed so
    // the core can drive rename's I-032 bank preference from the same decision
    // (producer locality: the destination is biased to the producing cluster's
    // home bank). `o_alloc_bias_bank` is that home bank,
    // cluster % MOSAIC_PRF_BANKS, computed here from the affinity below and
    // from nothing else: never from rename's returned physical tags, which
    // would close a combinational cycle through the allocator. The
    // insert-time dynamic choice is the steering's and is not visible here.
    output logic [DSP_TGT_W-1:0]        o_alloc_target_cluster [0:LANES-1],
    output logic [DSP_BANK_W-1:0]       o_alloc_bias_bank [0:LANES-1],

    // ------------------------------------------------------------ control
    input  logic                        recovering,
    input  logic                        pflush_valid_i = 1'b0,
    input  logic [DSP_IDX_W-1:0]        pflush_head_i  = '0,
    input  logic [DSP_OCC_W-1:0]        pflush_keep_i  = '0,
    input  logic                        barrier,
    // V (I-059): a vector macro is in flight (allocated but not yet retired).
    // Dispatch allocates nothing younger while this is high, so the macro
    // reaches the ROB head with the machine behind it empty. That is what makes
    // the vector engine's ownership of the data port safe (no younger load or
    // store can be outstanding) and makes a precise trap on the macro precise
    // with respect to everything younger, not merely everything older.
    input  logic                        vec_block_i,
    // An unresolved control transfer is in flight. Everything younger than it
    // may still be squashed by its redirect, so a macro this stage cannot
    // decode is *held* rather than refused while this is high; see the refusal
    // rule below. (This is narrower than `barrier`, which also covers a WFI
    // halt: a halt is not a transfer and its fall-through is architectural.)
    input  logic                        branch_in_flight,
    // "Software has installed a trap vector" (mtvec is no longer at its reset
    // value). Until it has, an instruction whose whole architectural effect is
    // "take a trap" is refused rather than taken: the p0 reset value of mtvec is
    // 0, and a machine that took an ECALL before any handler was installed would
    // vector into unprogrammed memory instead of stopping where the operator can
    // see it. Once a vector is installed -- which every real program does before
    // it can trap -- ECALL and EBREAK are dispatched and trapped normally. See
    // the refusal rule below.
    // "Nothing older is still in flight": the ROB is empty, so the macro at the
    // decode input is the architectural next instruction and every architectural
    // state it is judged against -- mtvec, in particular -- is committed. This
    // is what makes the unarmed-trap refusal below a statement about the
    // architectural stream and not about how far the front end happens to have
    // run ahead. A deeper queue or a wider allocator must not be able to change
    // whether an instruction traps.
    // Only the accepted allocation prefix is consumed. A special (including an
    // undecoded word) holds younger lanes out of the same prefix.
    output logic [$clog2(LANES+1)-1:0]  o_pop_count,

    // Counts are actual allocation/service events, not declared geometry.
    output logic [31:0]                 o_alloc_ctr,
    output logic [31:0]                 o_alloc_lane_ctr [0:LANES-1],
    output logic [31:0]                 o_group_ctr [0:LANES],
    output logic [31:0]                 o_insert_group_ctr,
    output logic [31:0]                 o_occ_sum,
    output logic [31:0]                 o_group_offer_ctr,
    output logic [31:0]                 o_prefix_eligible_ctr,
    output logic [31:0]                 o_ins_ctr,
    output logic [31:0]                 o_illegal_ctr,
    output logic [31:0]                 o_exhausted_ctr,
    output logic [31:0]                 o_squashed_ctr,
    output logic [31:0]                 o_stall_ctr,
    output logic [31:0]                 o_src_read_ctr,
    output logic [31:0]                 o_src_conflict_ctr,
    output logic [31:0]                 o_src_bad_ctr,
    output logic [31:0]                 o_rob_full_ctr,
    output logic [31:0]                 o_queue_stall_ctr,
    output logic [DSP_CNT_W-1:0]        o_queue_cnt,
    output logic                        o_queue_full,

    // --------------------------------------------------- fabric observation
    // I-029: what the steering decided, so the case reports the decisions
    // rather than inferring them. `o_fab_unit_issues` is one 32-bit counter per
    // routable target (0/1 the two clusters, 2 the shared MUL/DIV+FP route, 3
    // the LSU), `o_fab_reason_ctr` is one per `grant_reason` value (0 none,
    // 1 fixed affinity, 2 capability alone, 3 locality, 4 load, 5 age), and the
    // three counters are the offers granted, stalled and rejected. They are
    // zero and static while `fab_dyn` is low.
    output logic [(DSP_CLUSTERS+2)*32-1:0] o_fab_unit_issues,
    output logic [6*32-1:0]             o_fab_reason_ctr,
    output logic [31:0]                 o_fab_grant_ctr,
    output logic [31:0]                 o_fab_stall_ctr,
    output logic [31:0]                 o_fab_reject_ctr,
    output logic [31:0]                 o_fab_units,
    output logic [31:0]                 o_fab_classes,
    output logic [31:0]                 o_fab_age_w,
    output logic [31:0]                 o_fab_occ_w,
    output logic [31:0]                 o_fab_unit_w,
    output logic [31:0]                 o_fab_reconfig_ctr,

    // --------------------------------------------------- Unconventional B1
    output logic                        o_head_valid,
    output logic [DSP_XLEN-1:0]         o_head_pc,
    output mosaic_uop_pkg::uop_class_e  o_head_class,
    output logic [15:0]                 o_head_age,
    output logic                        o_head_s1_v,
    output logic [DSP_TAG_W-1:0]        o_head_s1_tag,
    output logic [DSP_IGEN_W-1:0]       o_head_s1_gen,
    output logic                        o_head_s2_v,
    output logic [DSP_TAG_W-1:0]        o_head_s2_tag,
    output logic [DSP_IGEN_W-1:0]       o_head_s2_gen,
    output logic                        o_head_fire,
    output logic                        o_rc_q_valid,
    output logic [DSP_TAG_W-1:0]        o_rc_q_tag,
    output logic [DSP_IGEN_W-1:0]       o_rc_q_gen,
    output logic [1:0]                  o_rc_q_slot,

    // --------------------------------------------------- Wave 10D-4 QMAP hooks
    input  logic                        qmap_ld_ret_v_i   = 1'b0,
    input  logic [DSP_TAG_W-1:0]        qmap_ld_ret_tag_i = {DSP_TAG_W{1'b0}},
    input  logic [DSP_IGEN_W-1:0]       qmap_ld_ret_gen_i = {DSP_IGEN_W{1'b0}},
    input  logic [DSP_XLEN-1:0]         qmap_ld_ret_val_i = {DSP_XLEN{1'b0}},
    output logic                        o_qmap_ptr_valid,
    output logic [DSP_XLEN-1:0]         o_qmap_ptr_pc,
    output logic [DSP_XLEN-1:0]         o_qmap_ptr_va,
    output logic [1:0]                  o_qmap_ptr_size,
    output logic                        o_qmap_rdy_valid,
    output logic [DSP_XLEN-1:0]         o_qmap_rdy_pc,
    output logic [DSP_XLEN-1:0]         o_qmap_rdy_va,
    output logic [1:0]                  o_qmap_rdy_size
);
/* verilator lint_on UNUSEDSIGNAL */

  // The decoded-lane count of this instance, the module parameter's name inside
  // the body. See the lane-count check at the end of the module for the widths it
  // admits.
  localparam int unsigned DSP_LANES = LANES;

  // The cluster topology constants (DSP_CLUSTERS, DSP_CLS_W, DSP_TGT_W,
  // DSP_N_UNITS, DSP_ST_W, DSP_SHARED_UNIT, DSP_LSU_UNIT) are file scope, so
  // the port list and the body cannot disagree about the fabric's shape.

  // --------------------------------------------------------------------------
  // Declarations. Every internal signal is declared here, before any block that
  // reads it: SystemVerilog requires declaration before use in compilation
  // order, and which of the two project linters rejects the reverse order is
  // not something to rely on.
  // --------------------------------------------------------------------------
  typedef struct packed {
    logic [DSP_UOP_ID_W-1:0] id;
    // The macro's program-order age, taken from the allocation counter when the
    // entry is created. It is the only age the dynamic steering's tie-break
    // compares (I-029), and it is meaningful only while the stream between two
    // live ages is below half its modulus (2^16), which every program this
    // machine runs is. A ring index would not do: it is not monotonic.
    logic [15:0]             age;
    mosaic_uop_pkg::uop_meta_t meta;
    logic [DSP_XLEN-1:0]     imm;
    // The allocation-time cluster affinity: a cluster index, not a flag, so a
    // one-, three- or four-cluster fabric names every queue it builds.
    logic [DSP_CLS_W-1:0]    cluster;
    logic [DSP_TAG_W-1:0]    dst_tag;
    logic [DSP_IGEN_W-1:0]   dst_gen;
    logic                    dst_x0;
    logic                    mv_cap_ok;
    logic [DSP_TAG_W-1:0]    s1_tag;
    logic [DSP_IGEN_W-1:0]   s1_gen;
    logic                    s1_x0;
    logic                    s1_const;   // value supplied by dispatch (AUIPC's PC)
    logic [DSP_XLEN-1:0]     s1_cval;
    logic [DSP_TAG_W-1:0]    s2_tag;
    logic [DSP_IGEN_W-1:0]   s2_gen;
    logic                    s2_x0;
    logic                    s2_const;   // value supplied by dispatch (the immediate)
    logic [DSP_XLEN-1:0]     s2_cval;
    logic [DSP_TAG_W-1:0]     s3_tag;
    logic [DSP_IGEN_W-1:0]   s3_gen;
    logic                    s3_x0, s3_const;
    // The system payload, carried exactly as the decode produced it, because the
    // system unit resolves the macro from this packet and not by re-decoding.
    logic                    sys;
    logic [11:0]             sys_csr_addr;
    mosaic_pkg::csr_op_e     sys_csr_op;
    logic                    sys_csr_reads;
    logic                    sys_csr_writes;
    logic                    sys_ecall;
    logic                    sys_ebreak;
    logic                    sys_mret;
    logic                    sys_sret;
    logic                    sys_wfi;
    // A fetch the PMP unit refused (I-044): a system instruction whose whole
    // effect is an instruction access fault at its own PC.
    logic                    sys_fetch_fault;
    // The cause that fault takes, carried from the decode word so the system
    // unit raises the cause the faulting fetch was found with (1 for a PMP or
    // implicit-PTE access fault, 12 for an instruction page fault).
    logic [4:0]              sys_fetch_cause;
    // FENCE / FENCE.I are resolved by the system unit too (I-037); the class
    // bits are all the payload the core reads, because this profile treats the
    // fm/pred/succ fields conservatively and ignores them.
    logic                    sys_fence;
    logic                    sys_fence_i;
    logic                    sys_sfence_vma;
    logic                    sys_sfence_has_va;
    logic                    sys_sfence_has_asid;
    // Svinval (I-092 M44): the three instructions. SINVAL.VMA carries the same
    // rs1/rs2 operands as SFENCE.VMA and shares `sys_sfence_has_va`/
    // `sys_sfence_has_asid`; the two ordering instructions are no-ops whose
    // only payload is their identity (their legality differs from SFENCE.VMA's
    // under mstatus.TVM).
    logic                    sys_sinval_vma;
    logic                    sys_sfence_w_inval;
    logic                    sys_sfence_inval_ir;
    logic                    sys_hfence_vvma, sys_hfence_gvma;
    // V (I-059): the macro is a vector macro, and the reduced decode the core's
    // vector engine consumes.
    logic                    vec;
    mosaic_pkg::vec_payload_t vec_pay;
  } disp_ent_t;

  disp_ent_t            q_mem [0:DSP_DEPTH-1];
  logic [DSP_CNT_W-1:0] q_cnt;
  disp_ent_t            head;
  logic                 head_valid;
  logic [DSP_CNT_W-1:0] q_cnt_next;
    logic                 queue_has_room;
    logic                 head_fire;
    logic                 alloc_now;
    logic                 alloc_ok [0:LANES-1];
    logic [DSP_CNT_W-1:0] queue_room_after_pop;
    logic                 lane_special [0:LANES-1];
    logic [DSP_CLS_W-1:0] target_cluster [0:LANES-1];
    // The affinity-walk classification of each allocation lane. The hint path
    // (`lane_walk`, `walk_rank`, exported targets/banks) reads only the decode
    // and the OFFERED prefix -- never `alloc_ok` or any rename/ROB output, so
    // the pre-allocation hint cannot close a loop through rename's bias mask.
    // `lane_shared_route` pins the macro to cluster 0's shared MUL/DIV+FP
    // route, `lane_off_route` leaves through the memory / system / vector
    // ports (no cluster queue at all), and every other offered macro consumes
    // one walk slot; `walk_rank[k]` is the number of walk slots the lanes
    // younger-numbered than k consumed. `walk_accept_count` is the accepted
    // walk-slot count the cursor's register advances by.
    logic                 lane_shared_route [0:LANES-1];
    logic                 lane_off_route [0:LANES-1];
    logic                 lane_walk [0:LANES-1];
    int unsigned          walk_rank [0:LANES-1];
    int unsigned          walk_offer_count;
    int unsigned          walk_accept_count;
    logic                 init_fold [0:3*LANES-1];
    mosaic_uop_pkg::uop_meta_t new_meta [0:LANES-1];
    disp_ent_t            e_new [0:LANES-1];
    int unsigned          eligible_count, offer_count, accepted_count;
    logic [DSP_CNT_W-1:0] pop_n;
  logic                 head1_valid;
  // The second service view is not an allocation lane: it may be a special
  // macro queued by an earlier cycle, and must wait to become service head.
  /* verilator lint_off UNUSEDSIGNAL */
  disp_ent_t            head1;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                 head1_is_mem, head1_is_sys;
  logic                 head1_is_store, head1_is_atomic, head1_is_cbo;
  logic                 h1_mem_offer_c, h1_mem2_offer_c, h1_uses_ins1, head_early_st_ok_c, h1_early_st_ok_c;
`ifdef MOSAIC_DISPATCH_MUTANT_H1_NO_CTRL
  logic                 head1_is_ctrl;
`endif
  logic                 head1_fire;
  logic                 h1_need_s1, h1_need_s2, h1_need_s3;
  logic                 s1_wu0_hit_c, s1_wu1_hit_c, s1_wu2_hit_c, s1_wu3_hit_c, s1_wu4_hit_c, s1_wux_hit_c, s1_wu_hit_c;
  logic                 s2_wu0_hit_c, s2_wu1_hit_c, s2_wu2_hit_c, s2_wu3_hit_c, s2_wu4_hit_c, s2_wux_hit_c, s2_wu_hit_c;
  logic                 s3_wu0_hit_c, s3_wu1_hit_c, s3_wu2_hit_c, s3_wu3_hit_c, s3_wu4_hit_c, s3_wux_hit_c, s3_wu_hit_c;
  logic [DSP_XLEN-1:0]  s1_wux_val_c, s2_wux_val_c, s3_wux_val_c;
  logic [DSP_XLEN-1:0]  s1_wu_val_c, s2_wu_val_c, s3_wu_val_c;
  logic                 h1_s1_wu0_hit_c, h1_s1_wu1_hit_c, h1_s1_wu2_hit_c, h1_s1_wu3_hit_c, h1_s1_wu4_hit_c, h1_s1_wux_hit_c, h1_s1_wu_hit_c;
  logic                 h1_s2_wu0_hit_c, h1_s2_wu1_hit_c, h1_s2_wu2_hit_c, h1_s2_wu3_hit_c, h1_s2_wu4_hit_c, h1_s2_wux_hit_c, h1_s2_wu_hit_c;
  logic                 h1_s3_wu0_hit_c, h1_s3_wu1_hit_c, h1_s3_wu2_hit_c, h1_s3_wu3_hit_c, h1_s3_wu4_hit_c, h1_s3_wux_hit_c, h1_s3_wu_hit_c;
  logic [DSP_XLEN-1:0]  h1_s1_wux_val_c, h1_s2_wux_val_c, h1_s3_wux_val_c;
  logic [DSP_XLEN-1:0]  h1_s1_wu_val_c, h1_s2_wu_val_c, h1_s3_wu_val_c;

  // Parametric N-wide issue-insert slots beyond slot 0 and slot 1.
  localparam bit          DSP_DUAL_CLU_INS = (mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER >= 2) && (LANES >= 2);
  localparam bit          DSP_DUAL_MEM     = (LANES > 2);
  localparam bit          DSP_DUAL_FPMD    = (LANES >= 4) && (DSP_CLUSTERS >= 2) &&
                                             (mosaic_cfg_pkg::MOSAIC_MULDIV_UNITS >= 2) &&
                                             (mosaic_cfg_pkg::MOSAIC_FP_UNITS >= 2);
  localparam logic [DSP_CLS_W-1:0] DSP_CLS1_SAFE = (DSP_CLUSTERS >= 2) ? DSP_CLS_W'(1) : {DSP_CLS_W{1'b0}};
  localparam int unsigned DSP_MAX_ISSUE    = DSP_DUAL_CLU_INS ? LANES
                                           : (((DSP_CLUSTERS + 1) < LANES) ? (DSP_CLUSTERS + 1) : LANES);
  localparam int unsigned DSP_EXTRA_ISS = (DSP_MAX_ISSUE > 2) ? (DSP_MAX_ISSUE - 2) : 0;
  localparam int unsigned DSP_EX_SLOT_N = (DSP_EXTRA_ISS > 0) ? DSP_EXTRA_ISS : 1;
  localparam int unsigned DSP_EX_IDX_W  = (DSP_EX_SLOT_N <= 1) ? 1 : $clog2(DSP_EX_SLOT_N);
  logic [DSP_EX_SLOT_N-1:0]      hx_rd1, hx_rd2, hx_rd3;
  logic [DSP_EX_SLOT_N-1:0]      hx_rd1_p1, hx_rd2_p1, hx_rd3_p1;
  logic [DSP_BANK_IDX_W-1:0]     hx_bank1 [0:DSP_EX_SLOT_N-1];
  logic [DSP_BANK_IDX_W-1:0]     hx_bank2 [0:DSP_EX_SLOT_N-1];
  logic [DSP_BANK_IDX_W-1:0]     hx_bank3 [0:DSP_EX_SLOT_N-1];
  disp_ent_t                     hx_ent   [0:DSP_EX_SLOT_N-1];
  logic [DSP_EX_SLOT_N-1:0]      hx_s1_rdy, hx_s2_rdy, hx_s3_rdy;
  logic [DSP_XLEN-1:0]           hx_s1_val [0:DSP_EX_SLOT_N-1];
  logic [DSP_XLEN-1:0]           hx_s2_val [0:DSP_EX_SLOT_N-1];
  logic [DSP_XLEN-1:0]           hx_s3_val [0:DSP_EX_SLOT_N-1];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [DSP_EX_SLOT_N-1:0]      hx_clu_fire, hx_clu_slot1, hx_mem_offer, hx_mem2_offer, hx_fire;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DSP_CLS_W-1:0]          hx_cluster_eff [0:DSP_EX_SLOT_N-1];
  logic [DSP_EX_SLOT_N-1:0]      hx_is_mem, hx_is_store;
  logic [DSP_CNT_W-1:0]          hx_pop_n;
  logic                 h1_s1_share_c, h1_s2_share_c, h1_s3_share_c;
  logic [1:0]           h1_s1_share_src_c, h1_s2_share_src_c, h1_s3_share_src_c;
  logic                 h1_s1_share_rdy_c, h1_s2_share_rdy_c, h1_s3_share_rdy_c;
  logic [DSP_XLEN-1:0]  h1_s1_share_val_c, h1_s2_share_val_c, h1_s3_share_val_c;
  logic                 h1_s2_same_s1_c, h1_s3_same_s1_c, h1_s3_same_s2_c;
    // Service views are fixed by the physical cluster insert ports: one per
    // elaborated cluster, plus the serialized memory/system ports.
  // The fixed-affinity cursor. It walks the cluster indices so consecutive
  // allocations distribute across every built queue; for a one-cluster fabric
  // it is a constant zero.
  logic [DSP_CLS_W-1:0] aff_toggle;
  logic [DSP_BANK_W-1:0] bank_walk_q;
  logic                 fpmd_rr_q;
  logic                 s1_needs_read, s2_needs_read, s3_needs_read;
  logic [2:0]           operand_held_q;
  logic [DSP_XLEN-1:0] operand_value_q [3];
  logic                 head_is_sys;
  logic                 sys_ins_offer;
  logic [DSP_XLEN-1:0]  sys_src1_val;
  logic [DSP_XLEN-1:0]  sys_src2_val;
  logic [2:0][DSP_BANK_IDX_W-1:0] bank_of_src;
  logic [2:0][DSP_BANK_IDX_W-1:0] bank_of_src1;
  logic                 h1_rd1, h1_rd2, h1_rd3;
  logic                 h1_rd1_p1, h1_rd2_p1, h1_rd3_p1;
  logic                 h1_s1_not_wr_c, h1_s2_not_wr_c, h1_s3_not_wr_c;
  logic                 h1_s1_ok, h1_s2_ok, h1_s3_ok, h1_s1_rdy, h1_s2_rdy, h1_s3_rdy;
  logic [DSP_XLEN-1:0] h1_s1_val, h1_s2_val, h1_s3_val;
  logic                 ins_ready1, h1_ins_ok;
  logic                 s1_present, s2_present, s3_present;
  logic                 s2_present2, s3_present2;
  logic                 s1_value_ok, s2_value_ok, s3_value_ok;
  logic                 s1_conflict, s2_conflict, s3_conflict;
  logic                 s1_bad, s2_bad, s3_bad;
  // Wave 12D-1C: 0-cycle constant propagation (c.li / addi x0 / lui / auipc).
  logic [DSP_ENTRIES-1:0]  tag_const_v_q;
  logic [DSP_IGEN_W-1:0]   tag_const_gen_q [0:DSP_ENTRIES-1];
  logic [DSP_XLEN-1:0]     tag_const_val_q [0:DSP_ENTRIES-1];
  logic                    const_prod_v [0:LANES-1];
  logic [DSP_XLEN-1:0]     const_prod_val [0:LANES-1];
  logic                 head_is_shared_c;
  logic                 rc_q_valid_c;
  logic [DSP_TAG_W-1:0] rc_q_tag_c;
  logic [DSP_IGEN_W-1:0] rc_q_gen_c;
  logic [1:0]           rc_q_slot_c;
  logic                 s2_rc_hit, s3_rc_hit;
  logic                 ins_ready_sel;
  logic                 ins_ok_cluster;
  logic                 s1_val_ready, s2_val_ready, s3_val_ready;
  logic                 head_is_mem;
  logic                 head_is_store;
  logic                 head_is_ord_mem;
  logic                 mem_ins_offer_raw;
  logic                 mem_ins_offer;
  // Wave 12D-1D: Decoupled AGU / memory-base reservation queue (agu_q).
  localparam bit          DSP_AGU_EN    = (LANES >= 2);
  localparam int unsigned DSP_AGU_N     = 8;
  localparam int unsigned DSP_AGU_CNT_W = $clog2(DSP_AGU_N + 1);
  logic                       agu_en_c;
  logic [DSP_AGU_CNT_W-1:0]   agu_cnt_q;
  logic [DSP_AGU_N-1:0]       agu_s1_rdy_q, agu_s2_rdy_q, agu_s3_rdy_q;
  disp_ent_t                  agu_ent_q    [0:DSP_AGU_N-1];
  logic [DSP_XLEN-1:0]        agu_s1_val_q [0:DSP_AGU_N-1];
  logic [DSP_XLEN-1:0]        agu_s2_val_q [0:DSP_AGU_N-1];
  logic [DSP_XLEN-1:0]        agu_s3_val_q [0:DSP_AGU_N-1];
  logic [DSP_AGU_N-1:0]       agu_s1_rdy_eff, agu_s2_rdy_eff, agu_s3_rdy_eff;
  logic [DSP_XLEN-1:0]        agu_s1_val_eff [0:DSP_AGU_N-1];
  logic [DSP_XLEN-1:0]        agu_s2_val_eff [0:DSP_AGU_N-1];
  logic [DSP_XLEN-1:0]        agu_s3_val_eff [0:DSP_AGU_N-1];
  logic                       agu0_is_store, agu1_is_store;
  logic                       agu0_early_st_ok, agu0_early_st_s3_ok;
  logic                       agu1_early_st_ok, agu1_early_st_s3_ok;
  logic                       agu0_mem_offer, agu1_mem2_offer;
  logic                       agu0_fire, agu1_fire;
  logic [DSP_AGU_CNT_W-1:0]   agu_pop_n;
  logic                       head_agu_enq_c, h1_agu_enq_c;
  logic [DSP_EX_SLOT_N-1:0]   hx_agu_enq;
  logic [DSP_XLEN-1:0]  s1_val_sel, s2_val_sel, s3_val_sel;
  logic [DSP_UOP_ID_W-1:0] ins_uop_v;
  mosaic_uop_pkg::uop_meta_t ins_meta_v;
  logic [DSP_XLEN-1:0]  ins_imm_v;
  logic [DSP_TAG_W-1:0] ins_dst_tag_v;
  logic [DSP_IGEN_W-1:0] ins_dst_gen_v;

  logic [31:0] alloc_ctr, insert_group_ctr, group_offer_ctr, prefix_eligible_ctr;
  logic [31:0] alloc_lane_ctr [0:LANES-1];
  logic [31:0] group_ctr [0:LANES];
  logic [31:0] ins_ctr, occ_sum, illegal_ctr, exhausted_ctr, squashed_ctr;
  logic [31:0] stall_ctr, src_read_ctr, src_conflict_ctr, src_bad_ctr;
  logic [31:0] rob_full_ctr, queue_stall_ctr;

  // --------------------------------------------------------------------------
  // The fabric: the integrated dynamic steering policy (I-029)
  // --------------------------------------------------------------------------
  // The router is one macro wide, exactly like the dispatch queue it sits in:
  // the head is the macro about to leave for a cluster or the memory path, and
  // the offer is made only in a cycle the macro could actually go (its operands
  // are resolved), so a grant is one macro routed and not one cycle the head
  // waited. The DSP_CLUSTERS+2 units and the capability matrix are the machine's
  // own: every elaborated cluster executes the integer ALU and branch classes,
  // the shared MUL/DIV and FP unit is reached through cluster 0's queue (so its
  // "room" is that queue's), and the LSU is reached through the memory insert
  // port.
  logic             fab_steer_grant;
  /* verilator lint_off UNUSEDSIGNAL */
  // The module's per-cycle stall/reject flags. Their *counts* are the evidence
  // (`o_fab_stall_ctr`/`o_fab_reject_ctr` below); these two are the same facts
  // one cycle wide and nothing in the router needs them again, but the port
  // must be driven.
  logic             fab_steer_stall;
  logic             fab_steer_reject;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DSP_ST_W-1:0] fab_steer_unit;
  logic [2:0]       fab_steer_reason;
  logic [(DSP_N_UNITS)*32-1:0] fab_unit_issues_steer;
  logic [31:0]      fab_steer_grant_ctr;
  logic [31:0]      fab_steer_stall_ctr;
  logic [31:0]      fab_steer_reject_ctr;
  logic [31:0]      fab_units, fab_classes, fab_age_w, fab_occ_w, fab_unit_w;

  logic [DSP_N_UNITS-1:0]      fab_unit_room;
  logic [DSP_N_UNITS-1:0][3:0] fab_unit_occ;
  logic [DSP_N_UNITS-1:0][6:0] fab_unit_cap;      // one 7-bit class mask per unit
  logic [DSP_N_UNITS-1:0]      fab_unit_locality;
  logic [DSP_N_UNITS-1:0]      fab_unit_shared;
  logic [6:0][DSP_ST_W-1:0]    fab_fixed_unit;    // one unit per class

  logic             head_steerable;
  logic [15:0]      head_age;
  logic [DSP_CLS_W-1:0] fab_cluster_eff; // the cluster the head goes to this cycle
  logic             fab_route_lsu;     // the router granted the LSU this cycle
  logic             fab_route_clu;     // the router granted a cluster this cycle
  logic             head_goes_lsu;     // the head takes the memory insert path
  logic             head_goes_clu;     // the head takes a cluster insert path
  logic [5:0][31:0] fab_reason_hist;

  // Producer cluster provenance per physical tag and scalar cluster ownership
  // reconfiguration broker (V-028 schedule modes: 0=fixed, 1=local, 2=remote,
  // 3=reconfigured). When fab_sched_mode == 2'd0, all signals reduce to the
  // baseline I-029 behavior bit-for-bit.
  localparam int unsigned DSP_OWN_GEN_W = $clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES) + 1;
  localparam int unsigned DSP_OWN_CNT_W = $clog2(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES
                                                 * mosaic_cfg_pkg::MOSAIC_MAX_UOPS_PER_MACRO + 1);
  logic [DSP_CLS_W-1:0]       tag_cluster_q [0:DSP_ENTRIES-1];
  logic [DSP_ENTRIES-1:0]     tag_cluster_valid_q;
  logic                       s1_has_cls, s2_has_cls, head_has_locality;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [DSP_CLS_W-1:0]       head_prod_cluster;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                       last_steered_cls_q;
`ifndef MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER
  logic                       prev_dst_valid_q;
  logic [DSP_TAG_W-1:0]       prev_dst_tag_q;
  logic [DSP_IGEN_W-1:0]      prev_dst_gen_q;
  logic [DSP_CLS_W-1:0]       prev_dst_cluster_q;
  logic                       co_steer_match_c;
  logic                       loc_steer_match_c;
`endif
  logic                       steer_req_locality;
  logic                       steer_req_locality_en;
  logic                       clu_own_ctrl_valid;
  logic [7:0]                 clu_own_ctrl_seq_q;
  logic                       clu_own_ctrl_ready;
  logic                       clu_own_ctrl_ok;
  logic                       clu_own_ack_valid;
  logic                       clu_own_ack_req;
  logic                       clu_own_uop_new;
  logic                       clu_own_uop_done;
  logic                       clu_own_stop_admit;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                       clu_own_busy;
  logic                       clu_own_publish;
  logic [DSP_OWN_GEN_W-1:0]   clu_own_gen;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DSP_OWN_CNT_W-1:0]   clu_own_cnt_uop;
  logic [31:0]                clu_own_publish_ctr;
  logic [2:0]                 clu_lease_ins_q;
  logic                       clu_lease_pending_q;
  logic                       clu1_active;
  logic                       clu1_blocked;


  // --------------------------------------------------------------------------
  // Classification
  // --------------------------------------------------------------------------
  // "This macro traps." An undecoded word no longer refuses allocation: the
  // full standard core takes a precise illegal-instruction trap for it, so it
  // allocates -- alone (it is a special), carrying the allocation-time
  // exception bit -- and the trap is taken when it reaches the ROB head, with
  // the fault PC and the original instruction encoding as tval. While a
  // control transfer is still in flight its redirect may squash everything
  // younger than it -- and it does: the decode buffer is purged with the front
  // end -- so a macro behind that transfer is held here (neither taken, nor
  // allocated) until the transfer has been accounted for: trapping an
  // undecodable instruction a redirect was about to discard would take a trap
  // for an instruction that never executes architecturally -- exactly what
  // speculatively fetched padding behind an unconditional jump is
  // (CASE=core.mem_program, and the fetch.redirect_late_response contract).
  // ECALL and EBREAK are ordinary system macros: they resolve at the ROB head
  // with their privilege-specific cause whether or not a trap vector has been
  // installed -- with mtvec at its reset value the trap lands at the base and
  // there is no artificial stop.
  assign queue_room_after_pop = q_cnt - pop_n;
  assign queue_has_room = (queue_room_after_pop < DSP_CNT_W'(DSP_DEPTH));
`ifdef MOSAIC_CORE_MUTANT_MEM_BEHIND_BRANCH
  assign alloc_now = dec_valid[0] && !recovering && !pflush_valid_i &&
                     (!barrier || (dec_ctl[0].mem_kind != mosaic_pkg::MEM_NONE)) &&
                     queue_has_room && (rob_free_count != 0);
`else
  assign alloc_now = dec_valid[0] && !recovering && !pflush_valid_i &&
                     !barrier && !vec_block_i && queue_has_room && (rob_free_count != 0);
`endif

  // Capacity-bounded prefix independent of rename's combinational answer.
  // Integer x0 needs no tag/journal record; FP f0 is a real destination.
  always_comb begin : admit_prefix
    int unsigned tag_need;
    logic prefix_open;
    logic needs_tag;
    tag_need = 0;
    eligible_count = 0;
    offer_count = 0;
    prefix_open = 1'b1;
    needs_tag = 1'b0;
    for (int unsigned k = 0; k < LANES; k++) begin
      logic ord_mem_k, ctrl_k;
      ord_mem_k = fast_disp_en_i &&
                  ((dec_ctl[k].mem_kind == mosaic_pkg::MEM_LOAD) ||
                   (dec_ctl[k].mem_kind == mosaic_pkg::MEM_STORE)) &&
                  !dec_ctl[k].h_guest && !dec_ctl[k].mem_size[2];
      ctrl_k    = fast_bpu_en_i &&
                  (dec_ctl[k].is_branch || dec_ctl[k].is_jal || dec_ctl[k].is_jalr);
      lane_special[k] = !dec_ctl[k].valid ||
                        ((dec_ctl[k].mem_kind != mosaic_pkg::MEM_NONE) && !ord_mem_k) ||
                        dec_ctl[k].is_system || dec_ctl[k].is_miscmem ||
                        dec_ctl[k].is_vec ||
                        ((dec_ctl[k].is_branch || dec_ctl[k].is_jal || dec_ctl[k].is_jalr) &&
                         !ctrl_k);
      if (prefix_open && dec_valid[k] && ((k == 0) || !lane_special[k]))
        eligible_count = eligible_count + 1;
      else prefix_open = 1'b0;
      if ((k == 0) && lane_special[k]) prefix_open = 1'b0;
    end
    prefix_open = alloc_now;
    for (int unsigned k = 0; k < LANES; k++) begin
      int unsigned needs_tag_n;
      needs_tag = (dec_ctl[k].rd != 0) ||
                  (dec_ctl[k].fp_dst_fp && dec_ctl[k].reg_write);
      needs_tag_n = int'(needs_tag) +
                    int'(dec_ctl[k].is_fused && dec_ctl[k].fus_dst2_v && (dec_ctl[k].fus_rd2 != 5'd0));
      if (prefix_open && (k < eligible_count) &&
          (k < int'(rob_free_count)) &&
          (int'(queue_room_after_pop) + k < DSP_DEPTH) &&
          (tag_need + needs_tag_n <= int'(rename_free_count)) &&
          (tag_need + needs_tag_n <= int'(rename_journal_free_count))) begin
        offer_count = offer_count + 1;
        tag_need = tag_need + needs_tag_n;
      end else prefix_open = 1'b0;
`ifdef MOSAIC_DISPATCH_MUTANT_NO_PAIR
      prefix_open = 1'b0;
`elsif MOSAIC_DISPATCH_MUTANT_GROUP2_ONLY
      if (k == 1) prefix_open = 1'b0;
`endif
      alloc_req[k] = (k < offer_count);
    end
  end

  always_comb begin
    accepted_count = 0;
    for (int unsigned k = 0; k < LANES; k++) begin
      alloc_ok[k] = alloc_req[k] && alloc_accepted[k] && rob_alloc_ok[k] &&
                    (accepted_count == k);
      if (alloc_ok[k]) accepted_count = accepted_count + 1;
    end
  end

  // --------------------------------------------------------------------------
  // The affinity walk (allocation-time)
  // --------------------------------------------------------------------------
  // Which lane takes which walk slot. A MUL/DIV or FP macro is pinned to
  // cluster 0, whose queue's grant the core routes to the shared units; it
  // takes no walk slot, because it does not take a queue the walk distributes
  // over -- it shares cluster 0's queue with whatever the walk sends there.
  // A memory, system or vector macro leaves through its own port and takes no
  // walk slot either. Every other OFFERED macro takes the next slot: cluster
  // (cursor + walk_rank[k]) % DSP_CLUSTERS.
  //
  // The exported hints read only the decode classification, the offered
  // prefix (`alloc_req`, which rename's answer cannot influence -- admission
  // is decided from capacity and the decode before rename is asked anything)
  // and the registered cursor. They must not read `alloc_ok` or any other
  // post-rename output: the hint is a *pre*-allocation decision, and a hint
  // that depends on rename's acceptance closes a combinational loop right
  // back through rename's bias mask (the UNOPTFLAT the first cut of this
  // walk produced). Whether an offered walk macro was actually accepted
  // matters only for how many slots the cursor consumes; that count is read
  // by the cursor's register (`walk_accept_count`, below), where the rename
  // outputs have settled into edge-triggered use and no loop exists.
  always_comb begin
    for (int unsigned k = 0; k < LANES; k++) begin
      lane_shared_route[k] = dec_ctl[k].is_muldiv || dec_ctl[k].is_fp;
      // An undecoded word rides the system (off) route: its whole effect is
      // the head trap its allocation-time exception bit carries, and it must
      // never reach a cluster queue.
      lane_off_route[k] = !dec_ctl[k].valid ||
                          (dec_ctl[k].mem_kind != mosaic_pkg::MEM_NONE) ||
                          dec_ctl[k].is_system || dec_ctl[k].is_miscmem ||
                          dec_ctl[k].is_vec;
    end
    walk_offer_count = 0;
    for (int unsigned k = 0; k < LANES; k++) begin
      lane_walk[k] = alloc_req[k] && !lane_shared_route[k] && !lane_off_route[k];
      walk_rank[k] = walk_offer_count;
      if (lane_walk[k]) walk_offer_count = walk_offer_count + 1;
    end
  end

  always_comb begin
    walk_accept_count = 0;
    for (int unsigned k = 0; k < LANES; k++) begin
      if (alloc_ok[k] && !lane_shared_route[k] && !lane_off_route[k]) begin
        walk_accept_count = walk_accept_count + 1;
      end
    end
  end
`ifdef MOSAIC_DISPATCH_MUTANT_DROP_PAIR_TAIL
  // Consume an eligible but unallocated tail: architecture must detect the loss.
  assign o_pop_count = $clog2(LANES+1)'(
      (alloc_now && (eligible_count > accepted_count))
      ? eligible_count : accepted_count);
`else
  assign o_pop_count = $clog2(LANES+1)'(accepted_count);
`endif

  for (genvar k = 0; k < LANES; k++) begin : g_alloc_lane
    assign alloc_rd[k] = dec_ctl[k].rd;
    assign alloc_is_fp[k] = dec_ctl[k].fp_dst_fp && dec_ctl[k].reg_write;
    assign rs_addr[3*k] = (dec_ctl[k].is_system && dec_ctl[k].csr_imm_form)
                         ? 5'd0 : (dec_ctl[k].uses_rs1 ? dec_ctl[k].rs1 : 5'd0);
    assign rs_addr[3*k+1] = dec_ctl[k].uses_rs2 ? dec_ctl[k].rs2 : 5'd0;
    assign rs_addr[3*k+2] = dec_ctl[k].uses_rs3 ? dec_ctl[k].rs3 : 5'd0;
    assign rs_is_fp[3*k] = dec_ctl[k].uses_rs1 && dec_ctl[k].fp_src1_fp;
    assign rs_is_fp[3*k+1] = dec_ctl[k].uses_rs2 && dec_ctl[k].fp_src2_fp;
    assign rs_is_fp[3*k+2] = dec_ctl[k].uses_rs3 && dec_ctl[k].is_fp;
    assign rob_alloc_valid[k] = alloc_req[k] && alloc_accepted[k];
    assign rob_alloc_tag[k] = alloc_is_x0[k] ? '0 : alloc_new_tag[k];
    assign rob_alloc_pc[k] = dec_pc[k];
    assign rob_alloc_num_uops[k] = (dec_ctl[k].is_fused && dec_ctl[k].fus_dst2_v) ? 4'd2 : 4'd1;
    // An undecoded word carries its exception from allocation: the ROB marks
    // the slot excepting, so the head trap fires the moment the macro is the
    // oldest instruction -- with the fault PC and the original encoding as
    // tval -- and the entry never needs a completion.
    assign rob_alloc_exc[k] = alloc_ok[k] && !dec_ctl[k].valid;
    assign rob_alloc_open[k] = 1'b0;
    assign desc_wr_valid[k] = alloc_ok[k];
    assign desc_wr_index[k] = rob_alloc_index[k];
    assign desc_wr_tag[k] = alloc_is_x0[k] ? '0 : alloc_new_tag[k];
    assign desc_wr_gen[k] = {{(DSP_PGEN_W-DSP_IGEN_W){1'b0}}, alloc_new_gen[k]};
    assign desc_wr_rd[k] = dec_ctl[k].rd;
    assign desc_wr_reg_we[k] = alloc_ok[k] && alloc_new_valid[k] &&
                               dec_ctl[k].reg_write && !alloc_is_x0[k];
    assign desc_wr_is_store[k] = (dec_ctl[k].mem_kind == mosaic_pkg::MEM_STORE);
    assign desc_wr_len[k] = dec_len[k];
    assign desc_wr_insn[k] = dec_bits[k];
    // Fixed affinity: MUL/DIV and FP macros are pinned to cluster 0, whose
    // queue's grant the core routes to the shared units; the memory, system
    // and vector routes are not cluster queues, so their nominal target is
    // never used for a cluster insert. Everything else takes the walking
    // cursor advanced by the walk slots the bundle's own younger-numbered
    // lanes consumed (for two clusters this is the historical toggle
    // `aff_toggle ^ k` for all-ALU bundles; for any cluster count it visits
    // every queue in allocation order even when the bundle mixes shared and
    // ALU macros).
`ifdef MOSAIC_DISPATCH_MUTANT_WALK_BY_BUNDLE
    // NEGATIVE CONTROL: the pre-fix walk, which indexed each lane by its raw
    // lane number and advanced the cursor by the raw accepted bundle width. A
    // shared MUL/DIV/FP macro then consumed a nominal cluster slot without
    // entering a walked queue, so a repeated {MUL, ADD} bundle sent every ADD
    // to only every second cluster and starved the queues in between (four
    // clusters: ADDs reached 1 and 3 only; cluster 2 saw no work at all).
    // CASE=dispatch.cluster_affinity must fail under it -- see
    // tools/run_alloc_hint_controls.py.
    assign target_cluster[k] = lane_shared_route[k]
                               ? '0
                               : DSP_CLS_W'((32'(aff_toggle) + 32'(k)) %
                                            32'(DSP_CLUSTERS));
`else
    assign target_cluster[k] = lane_shared_route[k]
                               ? '0
                               : DSP_CLS_W'((32'(aff_toggle) + 32'(walk_rank[k])) %
                                            32'(DSP_CLUSTERS));
`endif
    assign o_alloc_target_cluster[k] = target_cluster[k];
    assign o_alloc_bias_bank[k] = (fast_disp_en_i && (fab_sched_mode == 2'd0))
        ? DSP_BANK_W'((32'(bank_walk_q) + 32'(k)) % 32'(DSP_BANKS))
        : ((fab_sched_mode == 2'd2)
           ? DSP_BANK_W'((32'(target_cluster[k]) + 32'd1) % 32'(DSP_BANKS))
           : DSP_BANK_W'(32'(target_cluster[k]) % 32'(DSP_BANKS)));
    for (genvar s = 0; s < 3; s++) begin : g_source
`ifdef MOSAIC_DISPATCH_MUTANT_NO_INIT_CONST
      assign init_fold[3*k+s] = (k == 0) ? 1'b0 :
          (!rs_is_x0[3*k+s] && !rs_bypass[3*k+s] && !gen_valid[rs_tag[3*k+s]]);
`elsif MOSAIC_DISPATCH_MUTANT_ALL_INIT_CONST
      assign init_fold[3*k+s] = (k == 0) ? !rs_is_x0[3*k+s] :
          (!rs_is_x0[3*k+s] && !rs_bypass[3*k+s] && !gen_valid[rs_tag[3*k+s]]);
`else
      assign init_fold[3*k+s] = !rs_is_x0[3*k+s] && !rs_bypass[3*k+s] &&
                               !gen_valid[rs_tag[3*k+s]];
`endif
    end
    always_comb begin
      new_meta[k].class_ = mosaic_uop_pkg::UOP_ALU;
      new_meta[k].uses_rs3 = dec_ctl[k].uses_rs3;
      if (dec_ctl[k].is_fp) new_meta[k].class_ = mosaic_uop_pkg::UOP_FP;
      else if (dec_ctl[k].is_muldiv) new_meta[k].class_ = mosaic_uop_pkg::UOP_MULDIV;
      else if (dec_ctl[k].mem_kind != mosaic_pkg::MEM_NONE)
        new_meta[k].class_ = (dec_ctl[k].mem_kind == mosaic_pkg::MEM_STORE)
                             ? mosaic_uop_pkg::UOP_STORE : mosaic_uop_pkg::UOP_LOAD;
      else if (dec_ctl[k].is_branch || dec_ctl[k].is_jal || dec_ctl[k].is_jalr)
        new_meta[k].class_ = mosaic_uop_pkg::UOP_BRANCH;
      else if (dec_ctl[k].is_system || dec_ctl[k].is_miscmem || dec_ctl[k].is_vec ||
               !dec_ctl[k].valid)
        new_meta[k].class_ = mosaic_uop_pkg::UOP_SYSTEM;
`ifdef MOSAIC_FUS2_MUTANT_CMPBR_PC0
      new_meta[k].pc = dec_pc[k];
`else
      new_meta[k].pc = (dec_ctl[k].is_fused &&
                        ((dec_ctl[k].fus_kind == 5'd5) || (dec_ctl[k].fus_kind == 5'd9) ||
                         (dec_ctl[k].fus_kind == 5'd10) || (dec_ctl[k].fus_kind == 5'd11) ||
                         (dec_ctl[k].fus_kind == 5'd12) || (dec_ctl[k].fus_kind == 5'd15)))
                     ? (dec_pc[k] + DSP_XLEN'(dec_ctl[k].fus_len0))
                     : dec_pc[k];
`endif
      new_meta[k].insn_len = dec_len[k];
      new_meta[k].alu_op = dec_ctl[k].alu_op;
      new_meta[k].md_op = dec_ctl[k].md_op;
      new_meta[k].md_w = dec_ctl[k].md_w;
      new_meta[k].br_funct = dec_ctl[k].branch_funct;
      new_meta[k].is_jal = dec_ctl[k].is_jal;
      new_meta[k].is_jalr = dec_ctl[k].is_jalr;
      new_meta[k].writes_link = dec_ctl[k].writes_link;
      new_meta[k].mem_size = dec_ctl[k].mem_size;
      new_meta[k].mem_signed = dec_ctl[k].mem_signed;
      new_meta[k].is_amo = (dec_ctl[k].mem_kind == mosaic_pkg::MEM_AMO);
      new_meta[k].amo_op = dec_ctl[k].amo_op;
      new_meta[k].amo_aq = dec_ctl[k].amo_aq;
      new_meta[k].amo_rl = dec_ctl[k].amo_rl;
      new_meta[k].is_lr = (dec_ctl[k].mem_kind == mosaic_pkg::MEM_LR);
      new_meta[k].is_sc = (dec_ctl[k].mem_kind == mosaic_pkg::MEM_SC);
      new_meta[k].is_fence = dec_ctl[k].is_miscmem && !dec_ctl[k].is_fence_i;
      new_meta[k].is_fence_i = dec_ctl[k].is_fence_i;
      new_meta[k].fp_op = dec_ctl[k].fp_op;
      new_meta[k].fp_fmt = dec_ctl[k].fp_fmt;
      new_meta[k].fp_rm = dec_ctl[k].fp_rm;
      new_meta[k].fp_dst_fp = dec_ctl[k].fp_dst_fp;
      new_meta[k].fp_src1_fp = dec_ctl[k].fp_src1_fp;
      new_meta[k].fp_src2_fp = dec_ctl[k].fp_src2_fp;
      new_meta[k].fp_iw = dec_ctl[k].fp_iw;
      new_meta[k].fp_is = dec_ctl[k].fp_is;
      new_meta[k].is_fused = dec_ctl[k].is_fused;
      new_meta[k].fus_cmpbr = dec_ctl[k].is_fused &&
                              ((dec_ctl[k].fus_kind == 5'd5) || (dec_ctl[k].fus_kind == 5'd9) ||
                               (dec_ctl[k].fus_kind == 5'd11));
      new_meta[k].fus_cmp_swap = dec_ctl[k].fus_cmp_swap;
      new_meta[k].fus_indep_br = dec_ctl[k].is_fused && (dec_ctl[k].fus_kind == 5'd9);
      new_meta[k].fus_alu_j = dec_ctl[k].is_fused && (dec_ctl[k].fus_kind == 5'd11);
      new_meta[k].fus_shamt = dec_ctl[k].fus_shamt;
      new_meta[k].fus_sh_uw = dec_ctl[k].fus_sh_uw;
      new_meta[k].fus_cmp_free = dec_ctl[k].fus_cmp_free;
      new_meta[k].fus_st_uses_s3 = dec_ctl[k].is_fused && (dec_ctl[k].fus_kind == 5'd7);
      new_meta[k].fus_st_wb = dec_ctl[k].is_fused &&
                              ((dec_ctl[k].fus_kind == 5'd7) ||
                               ((dec_ctl[k].fus_kind == 5'd8) &&
                                (dec_ctl[k].mem_kind == mosaic_pkg::MEM_STORE)) ||
                               (dec_ctl[k].fus_kind == 5'd13) ||
                               (dec_ctl[k].fus_kind == 5'd14));
      new_meta[k].fus_addi_st = dec_ctl[k].is_fused &&
                                (((dec_ctl[k].fus_kind == 5'd8) &&
                                  (dec_ctl[k].mem_kind == mosaic_pkg::MEM_STORE)) ||
                                 ((dec_ctl[k].fus_kind == 5'd16) && (dec_ctl[k].fus_shamt == 2'd0)));
      new_meta[k].fus_ld_br = dec_ctl[k].is_fused && (dec_ctl[k].fus_kind == 5'd12);
      new_meta[k].fus_st_alu_data = dec_ctl[k].is_fused && (dec_ctl[k].fus_kind == 5'd13);
      new_meta[k].fus_st_post_alu = dec_ctl[k].is_fused && (dec_ctl[k].fus_kind == 5'd14);
      new_meta[k].fus_st_br = dec_ctl[k].is_fused && (dec_ctl[k].fus_kind == 5'd15);
      new_meta[k].fus_br_s1_sel = dec_ctl[k].fus_aux_imm[19:18];
      new_meta[k].fus_br_s2_sel = dec_ctl[k].fus_aux_imm[17:16];
      new_meta[k].fus_imm0 = dec_ctl[k].fus_aux_imm[11:0];
      new_meta[k].fus_aux_imm12 = dec_ctl[k].fus_aux_imm[11:0];
      new_meta[k].fus_dst2_v = dec_ctl[k].is_fused && dec_ctl[k].fus_dst2_v;
      new_meta[k].fus_dst2_tag = (dec_ctl[k].is_fused && dec_ctl[k].fus_dst2_v) ? alloc_dst2_tag_i[k] : '0;
      new_meta[k].fus_dst2_gen = (dec_ctl[k].is_fused && dec_ctl[k].fus_dst2_v)
                                 ? mosaic_uop_pkg::GEN_W'(alloc_dst2_gen_i[k]) : '0;
      new_meta[k].fus_ld_aux_wb = dec_ctl[k].is_fused &&
                                  ((dec_ctl[k].fus_kind == 5'd16) || (dec_ctl[k].fus_kind == 5'd17));
      new_meta[k].fus_ld_post_alu = dec_ctl[k].is_fused && (dec_ctl[k].fus_kind == 5'd17);
      new_meta[k].fus_mac = dec_ctl[k].is_fused && (dec_ctl[k].fus_kind == 5'd18);
      new_meta[k].fus_mac_addw = dec_ctl[k].is_fused && (dec_ctl[k].fus_kind == 5'd18) &&
                                 (dec_ctl[k].fus_alu2_op == mosaic_pkg::ALU_ADDW);
      new_meta[k].fus_alu2 = dec_ctl[k].is_fused && (dec_ctl[k].fus_kind == 5'd19);
      new_meta[k].fus_alu1_use_imm = dec_ctl[k].is_fused && dec_ctl[k].fus_alu1_use_imm;
      new_meta[k].fus_alu2_op = dec_ctl[k].fus_alu2_op;
      new_meta[k].fus_alu2_s1_sel = dec_ctl[k].fus_alu2_s1_sel;
      new_meta[k].fus_alu2_s2_sel = dec_ctl[k].fus_alu2_s2_sel;
      new_meta[k].fus_alu2_dep_s1 = dec_ctl[k].fus_alu2_dep_s1;
      new_meta[k].fus_alu2_dep_s2 = dec_ctl[k].fus_alu2_dep_s2;
      new_meta[k].fus_alu2_imm12 = dec_ctl[k].fus_alu2_imm12;
    end
  end

  // --------------------------------------------------------------------------
  // The dynamic route (I-029 integration)
  // --------------------------------------------------------------------------
  // The steering answers "which of the machine's routable targets takes this
  // macro". Its eligibility, capability and capacity inputs are the core's real
  // ones, and its answer is used only while `fab_dyn` is high: with it low the
  // policy is idle (`req_valid` is low) and the fixed affinity above is what
  // routes, so the baseline remains bit-for-bit the fixed machine.
  // A memory macro is not offered to the router. The router replaces the
  // *cluster* affinity, and the LSU is not a cluster a macro can be routed to:
  // it is the single path every load and store takes. Offering it would also
  // close a combinational loop, because the core's memory-insert readiness
  // (`disp_mem_ready`) is a function of the offer it gates -- a store that
  // faults is ready by a different arm. The unit is still in the capability
  // matrix below, so the router's model of the machine is complete; it is just
  // never asked.
  assign head_steerable = head_valid && !head.sys && !head_is_mem;
  assign head_age       = head.age;
  assign clu1_blocked   = (fab_sched_mode == 2'd3) && (clu_own_stop_admit || clu_own_gen[0]);

  always_comb begin
    s1_has_cls        = !head.s1_x0 && !head.s1_const && tag_cluster_valid_q[head.s1_tag];
    s2_has_cls        = !head.s2_x0 && !head.s2_const && tag_cluster_valid_q[head.s2_tag];
    head_has_locality = s1_has_cls || s2_has_cls;
    head_prod_cluster = s1_has_cls ? tag_cluster_q[head.s1_tag] : tag_cluster_q[head.s2_tag];
    case (fab_sched_mode)
      2'd1: begin
        steer_req_locality_en = 1'b1;
        steer_req_locality    = head_has_locality ? head_prod_cluster[0] : 1'b0;
      end
      2'd2: begin
        steer_req_locality_en = 1'b1;
        steer_req_locality    = head_has_locality ? ~head_prod_cluster[0] : ~last_steered_cls_q;
      end
      2'd3: begin
        steer_req_locality_en = head_has_locality;
        steer_req_locality    = head_prod_cluster[0];
      end
      default: begin
        steer_req_locality_en = 1'b0;
        steer_req_locality    = 1'b0;
      end
    endcase
  end

  always_comb begin
    // Room: "this unit can take one more macro this cycle". On W4+ dual-FP/MD,
    // shared ops may enter either cluster 0 or cluster 1.
    for (int unsigned c = 0; c < DSP_CLUSTERS; c++)
      fab_unit_room[c] = c_ins_ready[c] && !((c == 1) && clu1_blocked);
    fab_unit_room[DSP_SHARED_UNIT] = (DSP_DUAL_FPMD && fast_disp_en_i && (fab_sched_mode == 2'd0))
                                     ? (c_ins_ready[0] || (c_ins_ready[DSP_CLS1_SAFE] && !clu1_blocked))
                                     : c_ins_ready[0];
    // Constant: the LSU is never a candidate (see `head_steerable`), and a
    // constant here is what keeps the memory path out of the router's
    // combinational cone.
    fab_unit_room[DSP_LSU_UNIT] = 1'b1;
  end

  always_comb begin
    logic [31:0] sh_occ_v;
    sh_occ_v = 32'd0;
    // Occupancy: the least-loaded key.
    for (int unsigned c = 0; c < DSP_CLUSTERS; c++)
      fab_unit_occ[c] = (c_count_i[c] > 32'd15) ? 4'd15 : c_count_i[c][3:0];
    if (DSP_DUAL_FPMD && fast_disp_en_i && (fab_sched_mode == 2'd0)) begin
      sh_occ_v = (c_count_i[0] <= c_count_i[DSP_CLS1_SAFE]) ? c_count_i[0] : c_count_i[DSP_CLS1_SAFE];
      fab_unit_occ[DSP_SHARED_UNIT] = (sh_occ_v > 32'd15) ? 4'd15 : sh_occ_v[3:0];
    end else begin
      fab_unit_occ[DSP_SHARED_UNIT] = (c_count_i[0] > 32'd15) ? 4'd15 : c_count_i[0][3:0];
    end
    fab_unit_occ[DSP_LSU_UNIT]    = 4'd0;
  end

  always_comb begin
    // The capability matrix, stated once: bit c is set iff the unit may execute
    // class c. Class order is mosaic_uop_pkg::uop_class_e (ALU 0, BRANCH 1,
    // MULDIV 2, LOAD 3, STORE 4, SYSTEM 5, FP 6). No unit implements SYSTEM --
    // it is resolved at the architectural boundary, not in a functional unit --
    // and dispatch never offers one to the steering, so the reject path is
    // unreachable from this integration by construction.
    for (int unsigned c = 0; c < DSP_CLUSTERS; c++)
      fab_unit_cap[c] = 7'b0000011;   // cluster c: ALU, BRANCH
    fab_unit_cap[DSP_SHARED_UNIT] = 7'b1000100;   // shared: MULDIV, FP
    fab_unit_cap[DSP_LSU_UNIT]    = 7'b0011000;   // LSU: LOAD, STORE
    for (int unsigned c = 0; c < DSP_CLUSTERS; c++)
      fab_unit_locality[c] = (fab_sched_mode == 2'd0) ? 1'b1 : c[0];
    fab_unit_locality[DSP_SHARED_UNIT] = 1'b0;
    fab_unit_locality[DSP_LSU_UNIT]    = 1'b0;
    fab_unit_shared                    = '0;
    fab_unit_shared[DSP_SHARED_UNIT]   = 1'b1;    // both serve both localities
    fab_unit_shared[DSP_LSU_UNIT]      = 1'b1;
    // The fixed table is the module's own baseline; it is not used by this
    // integration (the fixed baseline here is the affinity cursor above), but
    // the port must be driven, and pinning each class to the unit that
    // implements it is the only meaningful table.
    fab_fixed_unit[0] = DSP_ST_W'(0);             // ALU
    fab_fixed_unit[1] = DSP_ST_W'(0);             // BRANCH
    fab_fixed_unit[2] = DSP_ST_W'(DSP_SHARED_UNIT); // MULDIV
    fab_fixed_unit[3] = DSP_ST_W'(DSP_LSU_UNIT);  // LOAD
    fab_fixed_unit[4] = DSP_ST_W'(DSP_LSU_UNIT);  // STORE
    fab_fixed_unit[5] = DSP_ST_W'(0);             // SYSTEM (never offered)
    fab_fixed_unit[6] = DSP_ST_W'(DSP_SHARED_UNIT); // FP
  end

  mosaic_steering #(
      .ST_N_UNITS   (DSP_N_UNITS),
      // The class space is uop_class_e's full width (7); the module's default
      // of 6 predates the FP class (I-050) and would alias FP onto SYSTEM.
      .ST_N_CLASSES (7),
      .ST_AGE_W     (16),
      .ST_OCC_W     (4)
  ) u_steer (
      .clk            (clk),
      .rst            (rst),
      // The strategy is the module's: it is only consulted when this core's
      // strategy is dynamic, and then it is dynamic.
      .mode_dyn       (fab_dyn),
      .req_valid      (fab_dyn && head_steerable && !recovering),
      .req_class      (head.meta.class_),
      .req_locality   (steer_req_locality),
      .req_locality_en(steer_req_locality_en),
      .req_age        (head_age),
      .unit_room      (fab_unit_room),
      .unit_occ       (fab_unit_occ),
      .unit_cap       (fab_unit_cap),
      .unit_locality  (fab_unit_locality),
      .unit_shared    (fab_unit_shared),
      .fixed_unit     (fab_fixed_unit),
      .grant_valid    (fab_steer_grant),
      .grant_unit     (fab_steer_unit),
      .grant_reason   (fab_steer_reason),
      .stall          (fab_steer_stall),
      .reject         (fab_steer_reject),
      .o_unit_issues  (fab_unit_issues_steer),
      .o_grant_ctr    (fab_steer_grant_ctr),
      .o_stall_ctr    (fab_steer_stall_ctr),
      .o_reject_ctr   (fab_steer_reject_ctr),
      .o_units        (fab_units),
      .o_classes      (fab_classes),
      .o_age_w        (fab_age_w),
      .o_unit_w       (fab_unit_w),
      .o_occ_w        (fab_occ_w)
  );

  // Scalar cluster ownership reconfiguration broker (I-031 / V-028 mode 3).
  generate
    if (DSP_CLUSTERS > 1) begin : g_clu1_active
      assign clu1_active = (c_count_i[1] != 32'd0) || (c_ins_valid[1] && c_ins_ready[1]);
    end else begin : g_clu1_inactive
      assign clu1_active = 1'b0;
    end
  endgenerate
  assign clu_own_uop_new    = (fab_sched_mode == 2'd3) && !clu_own_stop_admit &&
                              clu1_active && (clu_own_cnt_uop == {DSP_OWN_CNT_W{1'b0}});
  assign clu_own_uop_done   = !clu1_active && (clu_own_cnt_uop != {DSP_OWN_CNT_W{1'b0}});
  assign clu_own_ctrl_valid = (fab_sched_mode == 2'd3) && clu_lease_pending_q && clu_own_ctrl_ready;
  assign clu_own_ack_valid  = clu_own_ack_req && !clu1_active;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_owner_fsm u_clu_owner (
      .clk                      (clk),
      .rst                      (rst),
      .ctrl_valid               (clu_own_ctrl_valid),
      .ctrl_seq                 (clu_own_ctrl_seq_q),
      .ctrl_ready               (clu_own_ctrl_ready),
      .ctrl_ok                  (clu_own_ctrl_ok),
      .ctrl_dup                 (),
      .ctrl_reject              (),
      .ack_valid                (clu_own_ack_valid),
      .ack_req                  (clu_own_ack_req),
      .ack_ok                   (),
      .ack_unexpected           (),
      .uop_new                  (clu_own_uop_new),
      .uop_done                 (clu_own_uop_done),
      .res_new                  (1'b0),
      .res_done                 (1'b0),
      .crd_new                  (1'b0),
      .crd_done                 (1'b0),
      .o_state                  (),
      .o_stop_admit             (clu_own_stop_admit),
      .o_busy                   (clu_own_busy),
      .o_publish                (clu_own_publish),
      .o_owner_gen              (clu_own_gen),
      .o_old_gen                (),
      .o_new_gen                (),
      .o_cnt_uop                (clu_own_cnt_uop),
      .o_cnt_res                (),
      .o_cnt_crd                (),
      .o_drain_cycles           (),
      .o_drain_stall            (),
      .o_ctrl_ok_count          (),
      .o_ctrl_dup_count         (),
      .o_ctrl_reject_count      (),
      .o_ack_ok_count           (),
      .o_ack_unexpected_count   (),
      .o_admit_after_stop_count (),
      .o_settle_unmatched_count (),
      .o_publish_count          (clu_own_publish_ctr),
      .o_abort_count            (),
      .o_gen_w                  (),
      .o_cnt_w                  (),
      .o_seq_w                  (),
      .o_drain_limit            (),
      .o_states                 ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  always_ff @(posedge clk) begin
    if (rst) begin
      tag_cluster_valid_q <= '0;
      for (int unsigned i = 0; i < DSP_ENTRIES; i++) begin
        tag_cluster_q[i] <= '0;
      end
      last_steered_cls_q  <= 1'b0;
      clu_own_ctrl_seq_q  <= 8'd1;
      clu_lease_ins_q     <= 3'd0;
      clu_lease_pending_q <= 1'b0;
    end else begin
      for (int unsigned c = 0; c < DSP_CLUSTERS; c++) begin
        if (c_ins_valid[c] && c_ins_ready[c] && (c_ins_dst_tag[c] != '0)) begin
          if ((c_ins_meta[c].class_ == mosaic_uop_pkg::UOP_MULDIV) ||
              (c_ins_meta[c].class_ == mosaic_uop_pkg::UOP_FP)) begin
            tag_cluster_valid_q[c_ins_dst_tag[c]] <= 1'b0;
          end else begin
            tag_cluster_valid_q[c_ins_dst_tag[c]] <= 1'b1;
            tag_cluster_q[c_ins_dst_tag[c]]       <= DSP_CLS_W'(c);
          end
        end
        if (DSP_DUAL_CLU_INS && c_ins1_valid[c] && c_ins1_ready[c] && (c_ins1_dst_tag[c] != '0)) begin
          if ((c_ins1_meta[c].class_ == mosaic_uop_pkg::UOP_MULDIV) ||
              (c_ins1_meta[c].class_ == mosaic_uop_pkg::UOP_FP)) begin
            tag_cluster_valid_q[c_ins1_dst_tag[c]] <= 1'b0;
          end else begin
            tag_cluster_valid_q[c_ins1_dst_tag[c]] <= 1'b1;
            tag_cluster_q[c_ins1_dst_tag[c]]       <= DSP_CLS_W'(c);
          end
        end
      end
      if (mem_ins_valid && mem_ins_ready && !mem_ins_dst_x0 && (mem_ins_dst_tag != '0)) begin
        tag_cluster_valid_q[mem_ins_dst_tag] <= 1'b0;
      end
      if (DSP_DUAL_MEM && mem_ins2_valid && mem_ins2_ready && !mem_ins2_dst_x0 && (mem_ins2_dst_tag != '0)) begin
        tag_cluster_valid_q[mem_ins2_dst_tag] <= 1'b0;
      end
      if (sys_ins_valid && sys_ins_ready && !sys_ins_dst_x0 && (sys_ins_dst_tag != '0)) begin
        tag_cluster_valid_q[sys_ins_dst_tag] <= 1'b0;
      end
      if (ins_ok_cluster) begin
        last_steered_cls_q <= fab_cluster_eff[0];
      end
      if (fab_sched_mode == 2'd3) begin
        if (clu_own_ctrl_ok) begin
          clu_lease_pending_q <= 1'b0;
          clu_own_ctrl_seq_q  <= clu_own_ctrl_seq_q + 8'd1;
        end else if (ins_ok_cluster) begin
          clu_lease_ins_q <= clu_lease_ins_q + 3'd1;
          if (clu_lease_ins_q == 3'd7) begin
            clu_lease_pending_q <= 1'b1;
          end
        end
      end else begin
        clu_lease_ins_q     <= 3'd0;
        clu_lease_pending_q <= 1'b0;
      end
    end
  end

  assign o_fab_unit_issues  = fab_unit_issues_steer;
  assign o_fab_reason_ctr   = fab_reason_hist;
  assign o_fab_grant_ctr    = fab_steer_grant_ctr;
  assign o_fab_stall_ctr    = fab_steer_stall_ctr;
  assign o_fab_reject_ctr   = fab_steer_reject_ctr;
  assign o_fab_units        = fab_units;
  assign o_fab_classes      = fab_classes;
  assign o_fab_age_w        = fab_age_w;
  assign o_fab_occ_w        = fab_occ_w;
  assign o_fab_unit_w       = fab_unit_w;
  assign o_fab_reconfig_ctr = clu_own_publish_ctr;

  // The insert decision. The router's answer, when it is consulted, *is* the
  // path decision: a grant to a cluster unit is a cluster insert, and a grant to
  // the LSU is the memory insert. With the capability matrix correct these agree
  // with the macro's class by construction -- dispatch never offers a memory
  // macro to the router, and the matrix never lets a cluster class reach the
  // LSU -- so the shipping machine is unchanged. With the matrix broken (the
  // `MOSAIC_STEER_MUTANT_IGNORE_CAPABILITY` control) an ALU macro is granted the
  // LSU and goes there, which is exactly "an incompatible unit receives work".
  // The alternative -- re-checking the class in dispatch -- would mask the
  // router's matrix, and a masked policy is not the one being measured.
  // A grant to the shared route is an insert into cluster 0's queue, because
  // that queue's grant is the port the core routes to the shared units.
  assign head_is_shared_c = (head.meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                            (head.meta.class_ == mosaic_uop_pkg::UOP_FP);
`ifndef MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER
  assign co_steer_match_c = (DSP_CLUSTERS >= 2) && fast_disp_en_i &&
                            (fab_sched_mode == 2'd0) && !fab_dyn && !lt_steer_en_i &&
                            !head_is_shared_c && !head.sys && !head.vec &&
                            ((head.meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
                             (head.meta.class_ == mosaic_uop_pkg::UOP_BRANCH)) &&
                            prev_dst_valid_q &&
                            !((prev_dst_cluster_q == DSP_CLS_W'(1)) && clu1_blocked) &&
                            ((!head.s1_x0 && !head.s1_const &&
                              (head.s1_tag == prev_dst_tag_q) && (head.s1_gen == prev_dst_gen_q)) ||
                             (!head.s2_x0 && !head.s2_const &&
                              (head.s2_tag == prev_dst_tag_q) && (head.s2_gen == prev_dst_gen_q)));

  assign loc_steer_match_c = (DSP_CLUSTERS >= 3) && fast_disp_en_i &&
                             (fab_sched_mode == 2'd0) && !fab_dyn && !lt_steer_en_i &&
                             !head_is_shared_c && !head.sys && !head.vec &&
                             ((head.meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
                              (head.meta.class_ == mosaic_uop_pkg::UOP_BRANCH)) &&
                             !co_steer_match_c && head_has_locality &&
                             c_ins_ready[head_prod_cluster] &&
                             (c_count_i[head_prod_cluster] <= (c_count_i[head.cluster] + 32'd2));

  always_comb begin
    logic [DSP_CLS_W-1:0] sh0_pref_v, sh0_alt_v, sh0_cls_v;
    sh0_pref_v = fpmd_rr_q ? DSP_CLS1_SAFE : {DSP_CLS_W{1'b0}};
    sh0_alt_v  = fpmd_rr_q ? {DSP_CLS_W{1'b0}} : DSP_CLS1_SAFE;
    sh0_cls_v  = {DSP_CLS_W{1'b0}};
    if (DSP_DUAL_FPMD && fast_disp_en_i && (fab_sched_mode == 2'd0) && head_is_shared_c) begin
      if (c_ins_ready[sh0_pref_v] && !((sh0_pref_v == DSP_CLS1_SAFE) && clu1_blocked)) begin
        sh0_cls_v = sh0_pref_v;
      end else if (c_ins_ready[sh0_alt_v] && !((sh0_alt_v == DSP_CLS1_SAFE) && clu1_blocked)) begin
        sh0_cls_v = sh0_alt_v;
      end
    end
    fab_cluster_eff = fab_dyn ? ((fab_steer_unit < DSP_ST_W'(DSP_CLUSTERS))
                                 ? DSP_CLS_W'(fab_steer_unit)
                                 : ((DSP_DUAL_FPMD && fast_disp_en_i && (fab_sched_mode == 2'd0) &&
                                     head_is_shared_c)
                                    ? sh0_cls_v
                                    : DSP_CLS_W'(0)))
                             : ((lt_steer_en_i && !head_is_shared_c)
                                ? lt_steer_cluster_i
                                : (head_is_shared_c
                                   ? sh0_cls_v
                                   : (co_steer_match_c ? prev_dst_cluster_q
                                                       : (loc_steer_match_c ? head_prod_cluster : head.cluster))));
    fab_route_lsu   = fab_dyn && fab_steer_grant &&
                      (fab_steer_unit == DSP_ST_W'(DSP_LSU_UNIT));
    fab_route_clu   = fab_dyn && fab_steer_grant && !fab_route_lsu;
  end
`else
  always_comb begin
    fab_cluster_eff = fab_dyn ? ((fab_steer_unit < DSP_ST_W'(DSP_CLUSTERS))
                                 ? DSP_CLS_W'(fab_steer_unit)
                                 : DSP_CLS_W'(0))
                             : ((lt_steer_en_i && !head_is_shared_c)
                                ? lt_steer_cluster_i
                                : head.cluster);
    fab_route_lsu   = fab_dyn && fab_steer_grant &&
                      (fab_steer_unit == DSP_ST_W'(DSP_LSU_UNIT));
    fab_route_clu   = fab_dyn && fab_steer_grant && !fab_route_lsu;
  end
`endif

  assign head_goes_lsu = head_is_mem || fab_route_lsu;
  assign head_goes_clu = !head_is_mem && !head_is_sys &&
                         (!fab_dyn || fab_route_clu);

  // The reason histogram, so the case reports which key decided rather than
  // only where the macro went. Observational only.
  always_ff @(posedge clk) begin
    if (rst) begin
      fab_reason_hist <= {6{32'd0}};
    end else if (fab_dyn && fab_steer_grant && !head_is_mem && !head_is_sys) begin
      fab_reason_hist[fab_steer_reason[2:0]] <=
          fab_reason_hist[fab_steer_reason[2:0]] + 32'd1;
    end
  end

  // --------------------------------------------------------------------------
  // Queue next state
  // --------------------------------------------------------------------------
  // Fixed service pops and wide allocation pushes are independent quanta.
  assign pop_n = DSP_CNT_W'(head_fire) + DSP_CNT_W'(head1_fire) + hx_pop_n;
  assign q_cnt_next = q_cnt - pop_n + DSP_CNT_W'(accepted_count);

  // Wave 12D-1C: Zero-cycle constant producer detection & tag constant table.
  // Bulk gen/val payload stays in a clock-only always_ff (no reset) while the
  // valid bitvector resets cleanly (slang-tidy [RegisterHasNoReset] compliant).
  for (genvar k = 0; k < LANES; k++) begin : g_const_prod
    always_comb begin
      logic base_alu_c, is_lui_c, is_auipc_c, is_imm0_c, is_cchain_c;
      logic [DSP_XLEN-1:0] cc_sum_v;
      base_alu_c = fast_disp_en_i && dec_valid[k] && dec_ctl[k].valid &&
                   !dec_ctl[k].is_fused && dec_ctl[k].uses_alu && dec_ctl[k].uses_imm &&
                   !dec_ctl[k].uses_rs2 && dec_ctl[k].reg_write &&
                   !dec_ctl[k].fp_dst_fp && !dec_ctl[k].fp_src1_fp &&
                   !dec_ctl[k].is_branch && !dec_ctl[k].is_jal && !dec_ctl[k].is_jalr &&
                   (dec_ctl[k].mem_kind == mosaic_pkg::MEM_NONE) &&
                   !dec_ctl[k].is_system && !dec_ctl[k].is_miscmem &&
                   !dec_ctl[k].is_vec && !dec_ctl[k].is_muldiv && !dec_ctl[k].is_fp &&
                   (dec_ctl[k].rd != 5'd0);
      is_lui_c   = base_alu_c && !dec_ctl[k].is_auipc &&
                   (dec_ctl[k].alu_op == mosaic_pkg::ALU_PASSB);
      is_auipc_c = base_alu_c && dec_ctl[k].is_auipc &&
                   (dec_ctl[k].alu_op == mosaic_pkg::ALU_ADD);
      is_imm0_c  = base_alu_c && !dec_ctl[k].is_auipc &&
                   dec_ctl[k].uses_rs1 && (dec_ctl[k].rs1 == 5'd0) &&
                   ((dec_ctl[k].alu_op == mosaic_pkg::ALU_ADD)  ||
                    (dec_ctl[k].alu_op == mosaic_pkg::ALU_ADDW) ||
                    (dec_ctl[k].alu_op == mosaic_pkg::ALU_OR)   ||
                    (dec_ctl[k].alu_op == mosaic_pkg::ALU_XOR));
      // Wave 12E-2C: Constant-chain propagation through c.mv / addi / addiw whose rs1 already hits tag_const_v_q
      is_cchain_c = base_alu_c && !dec_ctl[k].is_auipc &&
                    dec_ctl[k].uses_rs1 && (dec_ctl[k].rs1 != 5'd0) &&
                    !rs_bypass[3*k] && !rs_is_x0[3*k] && !rs_is_fp[3*k] &&
                    tag_const_v_q[rs_tag[3*k]] &&
                    (tag_const_gen_q[rs_tag[3*k]] == rs_gen[3*k]) &&
                    ((dec_ctl[k].alu_op == mosaic_pkg::ALU_ADD) ||
                     (dec_ctl[k].alu_op == mosaic_pkg::ALU_ADDW));
      cc_sum_v          = tag_const_val_q[rs_tag[3*k]] + dec_ctl[k].imm;
      const_prod_v[k]   = is_lui_c || is_auipc_c || is_imm0_c || is_cchain_c;
      const_prod_val[k] = is_auipc_c  ? (dec_pc[k] + dec_ctl[k].imm)
                        : is_cchain_c ? ((dec_ctl[k].alu_op == mosaic_pkg::ALU_ADDW)
                                         ? {{32{cc_sum_v[31]}}, cc_sum_v[31:0]} : cc_sum_v)
                        : dec_ctl[k].imm;
    end
  end

  // Wave 12E-2C: Capture ready c.mv / addi / addiw values at dispatch (head & head1) into tag_const_v_q
  // so subsequent allocations read the result in 0 cycles without waiting for ALU WB or burning PRF reads.
  logic                 h0_mv_cap_c, h1_mv_cap_c;
  logic [DSP_XLEN-1:0]  h0_mv_val_c, h1_mv_val_c;
  always_comb begin
    logic [DSP_XLEN-1:0] s0_v, s1_v, sum0_v, sum1_v;
    h0_mv_cap_c = fast_disp_en_i && ins_ok_cluster && head.mv_cap_ok &&
                  !head.dst_x0 && (head.dst_tag != {DSP_TAG_W{1'b0}}) &&
                  (head.s1_const || head.s1_x0 || s1_val_ready);
    s0_v        = head.s1_const ? head.s1_cval : (head.s1_x0 ? {DSP_XLEN{1'b0}} : s1_val_sel);
    sum0_v      = s0_v + head.imm;
    h0_mv_val_c = (head.meta.alu_op == mosaic_pkg::ALU_ADDW) ? {{32{sum0_v[31]}}, sum0_v[31:0]} : sum0_v;

    h1_mv_cap_c = fast_disp_en_i && head1_fire && head1.mv_cap_ok &&
                  !head1.dst_x0 && (head1.dst_tag != {DSP_TAG_W{1'b0}}) &&
                  (head1.s1_const || head1.s1_x0 || h1_s1_rdy);
    s1_v        = head1.s1_const ? head1.s1_cval : (head1.s1_x0 ? {DSP_XLEN{1'b0}} : h1_s1_val);
    sum1_v      = s1_v + head1.imm;
    h1_mv_val_c = (head1.meta.alu_op == mosaic_pkg::ALU_ADDW) ? {{32{sum1_v[31]}}, sum1_v[31:0]} : sum1_v;
  end

  always_ff @(posedge clk) begin
    if (rst || recovering || pflush_valid_i) begin
      tag_const_v_q <= '0;
    end else begin
      if (h0_mv_cap_c) tag_const_v_q[head.dst_tag]  <= 1'b1;
      if (h1_mv_cap_c) tag_const_v_q[head1.dst_tag] <= 1'b1;
      for (int unsigned k = 0; k < LANES; k++) begin
        if (alloc_ok[k]) begin
          if (!alloc_is_x0[k] && (alloc_new_tag[k] != {DSP_TAG_W{1'b0}})) begin
            tag_const_v_q[alloc_new_tag[k]] <= const_prod_v[k];
          end
          if (dec_ctl[k].is_fused && dec_ctl[k].fus_dst2_v &&
              (alloc_dst2_tag_i[k] != {DSP_TAG_W{1'b0}})) begin
            tag_const_v_q[alloc_dst2_tag_i[k]] <= 1'b0;
          end
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!recovering && !pflush_valid_i) begin
      if (h0_mv_cap_c) begin
        tag_const_gen_q[head.dst_tag] <= head.dst_gen;
        tag_const_val_q[head.dst_tag] <= h0_mv_val_c;
      end
      if (h1_mv_cap_c) begin
        tag_const_gen_q[head1.dst_tag] <= head1.dst_gen;
        tag_const_val_q[head1.dst_tag] <= h1_mv_val_c;
      end
      for (int unsigned k = 0; k < LANES; k++) begin
        if (alloc_ok[k] && const_prod_v[k] && !alloc_is_x0[k] &&
            (alloc_new_tag[k] != {DSP_TAG_W{1'b0}})) begin
          tag_const_gen_q[alloc_new_tag[k]] <= alloc_new_gen[k];
          tag_const_val_q[alloc_new_tag[k]] <= const_prod_val[k];
        end
      end
    end
  end

  for (genvar k = 0; k < LANES; k++) begin : g_entry
    always_comb begin
      logic                c1_hit_v, c2_hit_v, fold_ok_v;
      logic [DSP_XLEN-1:0] c1_val_v, c2_val_v;
      fold_ok_v = fast_disp_en_i && dec_ctl[k].valid &&
                  !dec_ctl[k].is_system && !dec_ctl[k].is_miscmem && !dec_ctl[k].is_vec;
      c1_hit_v  = 1'b0;
      c1_val_v  = '0;
      c2_hit_v  = 1'b0;
      c2_val_v  = '0;
      if (fold_ok_v && dec_ctl[k].uses_rs1 && !dec_ctl[k].is_auipc &&
          !init_fold[3*k] && !rs_is_x0[3*k] && !rs_is_fp[3*k]) begin
        if (rs_bypass[3*k]) begin
          for (int j = 0; j < int'(k); j++) begin
            if (const_prod_v[j] && !alloc_is_x0[j] &&
                (rs_tag[3*k] == alloc_new_tag[j]) && (rs_gen[3*k] == alloc_new_gen[j])) begin
              c1_hit_v = 1'b1;
              c1_val_v = const_prod_val[j];
            end
          end
        end else if (tag_const_v_q[rs_tag[3*k]] &&
                     (tag_const_gen_q[rs_tag[3*k]] == rs_gen[3*k])) begin
          c1_hit_v = 1'b1;
          c1_val_v = tag_const_val_q[rs_tag[3*k]];
        end
      end
      if (fold_ok_v && dec_ctl[k].uses_rs2 &&
          !init_fold[3*k+1] && !rs_is_x0[3*k+1] && !rs_is_fp[3*k+1]) begin
        if (rs_bypass[3*k+1]) begin
          for (int j = 0; j < int'(k); j++) begin
            if (const_prod_v[j] && !alloc_is_x0[j] &&
                (rs_tag[3*k+1] == alloc_new_tag[j]) && (rs_gen[3*k+1] == alloc_new_gen[j])) begin
              c2_hit_v = 1'b1;
              c2_val_v = const_prod_val[j];
            end
          end
        end else if (tag_const_v_q[rs_tag[3*k+1]] &&
                     (tag_const_gen_q[rs_tag[3*k+1]] == rs_gen[3*k+1])) begin
          c2_hit_v = 1'b1;
          c2_val_v = tag_const_val_q[rs_tag[3*k+1]];
        end
      end

      e_new[k].id = {rob_alloc_index[k], rob_alloc_gen[k], {DSP_UOP_W{1'b0}}};
      e_new[k].age = alloc_ctr[15:0] + 16'(k);
      e_new[k].meta = new_meta[k];
      e_new[k].imm = dec_ctl[k].imm;
      e_new[k].cluster = target_cluster[k];
      e_new[k].dst_tag = alloc_is_x0[k] ? '0 : alloc_new_tag[k];
      e_new[k].dst_gen = alloc_new_gen[k];
      e_new[k].dst_x0 = alloc_is_x0[k];
      e_new[k].mv_cap_ok = fast_disp_en_i && dec_ctl[k].valid &&
                           !dec_ctl[k].is_fused && dec_ctl[k].uses_alu &&
                           !dec_ctl[k].is_auipc && dec_ctl[k].uses_rs1 && dec_ctl[k].uses_imm &&
                           !dec_ctl[k].uses_rs2 && dec_ctl[k].reg_write &&
                           !dec_ctl[k].fp_dst_fp && !dec_ctl[k].fp_src1_fp &&
                           !dec_ctl[k].is_branch && !dec_ctl[k].is_jal && !dec_ctl[k].is_jalr &&
                           (dec_ctl[k].mem_kind == mosaic_pkg::MEM_NONE) &&
                           !dec_ctl[k].is_system && !dec_ctl[k].is_miscmem &&
                           !dec_ctl[k].is_vec && !dec_ctl[k].is_muldiv && !dec_ctl[k].is_fp &&
                           (dec_ctl[k].rd != 5'd0) &&
                           ((dec_ctl[k].alu_op == mosaic_pkg::ALU_ADD) ||
                            (dec_ctl[k].alu_op == mosaic_pkg::ALU_ADDW));
      e_new[k].s1_tag = rs_is_x0[3*k] ? '0 : rs_tag[3*k];
      e_new[k].s1_gen = rs_is_x0[3*k] ? '0 : rs_gen[3*k];
      e_new[k].s1_x0 = rs_is_x0[3*k];
      e_new[k].s1_const = dec_ctl[k].is_auipc || init_fold[3*k] || c1_hit_v ||
                         (dec_ctl[k].is_system && dec_ctl[k].csr_imm_form);
      e_new[k].s1_cval = (dec_ctl[k].is_system && dec_ctl[k].csr_imm_form)
                         ? {{(DSP_XLEN-5){1'b0}}, dec_ctl[k].rs1}
                         : (init_fold[3*k] ? '0
                            : (c1_hit_v ? c1_val_v
                               : ((dec_ctl[k].is_auipc && (dec_ctl[k].mem_kind == mosaic_pkg::MEM_LOAD))
                                  ? (dec_pc[k] + {{(DSP_XLEN-32){dec_ctl[k].fus_aux_imm[19]}}, dec_ctl[k].fus_aux_imm, 12'd0})
                                  : dec_pc[k])));
      e_new[k].s2_tag = rs_is_x0[3*k+1] ? '0 : rs_tag[3*k+1];
      e_new[k].s2_gen = rs_is_x0[3*k+1] ? '0 : rs_gen[3*k+1];
      e_new[k].s2_x0 = rs_is_x0[3*k+1];
      e_new[k].s2_const = !dec_ctl[k].uses_rs2 || init_fold[3*k+1] || c2_hit_v;
      e_new[k].s2_cval = c2_hit_v ? c2_val_v
                         : ((init_fold[3*k+1] ||
                             (dec_ctl[k].is_fused &&
                              ((dec_ctl[k].fus_kind == 5'd9)  || (dec_ctl[k].fus_kind == 5'd12) ||
                               (dec_ctl[k].fus_kind == 5'd13) || (dec_ctl[k].fus_kind == 5'd17) ||
                               (dec_ctl[k].fus_kind == 5'd19)))) ? '0
                            : ((dec_ctl[k].is_fused && ((dec_ctl[k].fus_kind == 5'd5) || (dec_ctl[k].fus_kind == 5'd11)))
                               ? {{(DSP_XLEN-12){dec_ctl[k].fus_aux_imm[11]}}, dec_ctl[k].fus_aux_imm[11:0]}
                               : dec_ctl[k].imm));
      e_new[k].s3_tag = rs_is_x0[3*k+2] ? '0 : rs_tag[3*k+2];
      e_new[k].s3_gen = rs_is_x0[3*k+2] ? '0 : rs_gen[3*k+2];
      e_new[k].s3_x0 = rs_is_x0[3*k+2];
      e_new[k].s3_const = !dec_ctl[k].uses_rs3 || init_fold[3*k+2];
      // An undecoded word is staged as a system macro whose whole effect is a
      // trap: the head trap from its allocation exception fires before the
      // system unit can resolve it (sys_exec excludes an excepting head), and
      // the fetch-fault class is set so even a lost exception bit would
      // resolve as a trap rather than as a fabricated CSR access.
      e_new[k].sys = dec_ctl[k].is_system || dec_ctl[k].is_miscmem ||
                     !dec_ctl[k].valid;
      e_new[k].sys_csr_addr = dec_ctl[k].csr_addr;
      e_new[k].sys_csr_op = dec_ctl[k].csr_op;
      e_new[k].sys_csr_reads = dec_ctl[k].csr_reads;
      e_new[k].sys_csr_writes = dec_ctl[k].csr_writes;
      e_new[k].sys_ecall = dec_ctl[k].is_ecall;
      e_new[k].sys_ebreak = dec_ctl[k].is_ebreak;
      e_new[k].sys_mret = dec_ctl[k].is_mret;
      e_new[k].sys_sret = dec_ctl[k].is_sret;
      e_new[k].sys_wfi = dec_ctl[k].is_wfi;
      e_new[k].sys_fetch_fault = dec_ctl[k].is_fetch_fault || !dec_ctl[k].valid;
      e_new[k].sys_fetch_cause = dec_ctl[k].fetch_fault_cause;
      e_new[k].sys_fence = dec_ctl[k].is_miscmem && !dec_ctl[k].is_fence_i;
      e_new[k].sys_fence_i = dec_ctl[k].is_fence_i;
      e_new[k].sys_sfence_vma = dec_ctl[k].is_sfence_vma;
      e_new[k].sys_sfence_has_va = dec_ctl[k].sfence_has_va;
      e_new[k].sys_sfence_has_asid = dec_ctl[k].sfence_has_asid;
      e_new[k].sys_sinval_vma = dec_ctl[k].is_sinval_vma;
      e_new[k].sys_sfence_w_inval = dec_ctl[k].is_sfence_w_inval;
      e_new[k].sys_sfence_inval_ir = dec_ctl[k].is_sfence_inval_ir;
      e_new[k].sys_hfence_vvma = dec_ctl[k].is_hfence_vvma;
      e_new[k].sys_hfence_gvma = dec_ctl[k].is_hfence_gvma;
      e_new[k].vec = dec_ctl[k].is_vec;
      e_new[k].vec_pay.op_class = dec_ctl[k].vec_class;
      e_new[k].vec_pay.kind = dec_ctl[k].vec_kind;
      e_new[k].vec_pay.vset_kind = dec_ctl[k].vec_vset_kind;
      e_new[k].vec_pay.vset_uimm = dec_ctl[k].vec_vset_uimm;
      e_new[k].vec_pay.vtypei = dec_ctl[k].vec_vtypei;
      e_new[k].vec_pay.vd = dec_ctl[k].vec_vd;
      e_new[k].vec_pay.vs1 = dec_ctl[k].vec_vs1;
      e_new[k].vec_pay.vs2 = dec_ctl[k].vec_vs2;
      e_new[k].vec_pay.data = dec_ctl[k].vec_vd;
      e_new[k].vec_pay.index = dec_ctl[k].vec_vs2;
      e_new[k].vec_pay.family = dec_ctl[k].vec_family;
      e_new[k].vec_pay.op = dec_ctl[k].vec_op;
      e_new[k].vec_pay.form = dec_ctl[k].vec_form;
      e_new[k].vec_pay.lsu_mode = dec_ctl[k].vec_lsu_mode;
      e_new[k].vec_pay.idx_sew = dec_ctl[k].vec_idx_sew;
      e_new[k].vec_pay.eew_sew = dec_ctl[k].vec_eew_sew;
      e_new[k].vec_pay.nf = dec_ctl[k].vec_nf;
      e_new[k].vec_pay.mask_en = dec_ctl[k].vec_mask_en;
      e_new[k].vec_pay.lsu_we = dec_ctl[k].vec_lsu_we;
      e_new[k].vec_pay.lsu_ordered = dec_ctl[k].vec_lsu_ordered;
      e_new[k].vec_pay.lsu_fof = dec_ctl[k].vec_lsu_fof;
      e_new[k].vec_pay.scalar_from_imm =
          (dec_ctl[k].vec_form == 2'd2) || (dec_ctl[k].vec_kind == 3'd0);
      e_new[k].vec_pay.imm = dec_ctl[k].vec_imm;
    end
  end

  logic [DSP_CNT_W-1:0] pflush_keep_q_cnt_c;
  always_comb begin
    logic pflush_stop_v;
    pflush_keep_q_cnt_c = {DSP_CNT_W{1'b0}};
    pflush_stop_v       = 1'b0;
    for (int unsigned i = 0; i < DSP_DEPTH; i++) begin
      logic [DSP_IDX_W-1:0] q_ridx_v;
      logic [DSP_OCC_W-1:0] q_dist_v;
      q_ridx_v = q_mem[i].id[DSP_UOP_W + DSP_RGEN_W +: DSP_IDX_W];
      q_dist_v = (q_ridx_v >= pflush_head_i)
                 ? (DSP_OCC_W'(q_ridx_v) - DSP_OCC_W'(pflush_head_i))
                 : ((DSP_OCC_W'(DSP_ROB_N) - DSP_OCC_W'(pflush_head_i)) + DSP_OCC_W'(q_ridx_v));
      if (!pflush_stop_v && (DSP_CNT_W'(i) < q_cnt) && (q_dist_v < pflush_keep_i)) begin
        pflush_keep_q_cnt_c = pflush_keep_q_cnt_c + DSP_CNT_W'(1);
      end else begin
        pflush_stop_v = 1'b1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      q_cnt <= {DSP_CNT_W{1'b0}};
      for (int unsigned i = 0; i < DSP_DEPTH; i++) begin
        q_mem[i].dst_x0  <= 1'b0;
        q_mem[i].s1_x0   <= 1'b0;
        q_mem[i].s1_const<= 1'b0;
        q_mem[i].s2_x0   <= 1'b0;
        q_mem[i].s2_const<= 1'b0;
        q_mem[i].sys     <= 1'b0;
        q_mem[i].vec     <= 1'b0;
        q_mem[i].sys_fence   <= 1'b0;
        q_mem[i].sys_fence_i <= 1'b0;
      end
    end else if (recovering) begin
      // A redirect drops every macro from the ROB at and above the head, and
      // this queue holds only *allocated* macros -- all of them at or above the
      // head, because allocation is in program order and the head is the oldest
      // unretired entry. So a redirect empties this queue as well: a stale entry
      // left here would be offered to a completion path for a macro that no
      // longer exists, and for the system path -- which stages a macro until it
      // retires -- that entry could never leave. The queue is refilled by the
      // fetch of the redirect target, and dispatch allocates nothing while
      // `recovering` is high, so this can only ever discard stale entries.
      q_cnt <= {DSP_CNT_W{1'b0}};
    end else if (pflush_valid_i) begin
      q_cnt <= pflush_keep_q_cnt_c;
    end else begin
      q_cnt <= q_cnt_next;
      // Shift down on a pop, then place the new entries at the tail.
      if (pop_n != 0) begin
        for (int unsigned i = 0; i < DSP_DEPTH; i++) begin
          if (i + int'(pop_n) < DSP_DEPTH) q_mem[i] <= q_mem[i+int'(pop_n)];
        end
      end
      for (int unsigned k = 0; k < LANES; k++) begin
        if (alloc_ok[k]) q_mem[int'(queue_room_after_pop)+k] <= e_new[k];
      end
    end
  end

  assign head_valid = (q_cnt != {DSP_CNT_W{1'b0}});
  assign head       = q_mem[0];
  assign head1_valid = (q_cnt > DSP_CNT_W'(1));
  assign head1      = q_mem[1];

  // --------------------------------------------------------------------------
  // Writeback wakeup bypass into dispatch operands (strictly registered WU src)
  // --------------------------------------------------------------------------
  generate
    if (EXTRA_WU > 0) begin : g_head_wux
      always_comb begin
        logic wv;
        logic [DSP_TAG_W-1:0]  wt;
        logic [DSP_IGEN_W-1:0] wg;
        logic [DSP_XLEN-1:0]   wd;
        logic h1_v, h2_v, h3_v;
        wv   = 1'b0; wt = '0; wg = '0; wd = '0;
        h1_v = 1'b0; h2_v = 1'b0; h3_v = 1'b0;
        s1_wux_hit_c = 1'b0; s1_wux_val_c = '0;
        s2_wux_hit_c = 1'b0; s2_wux_val_c = '0;
        s3_wux_hit_c = 1'b0; s3_wux_val_c = '0;
        if (fast_disp_en_i && head_valid && !recovering) begin
          for (int unsigned w = 0; w < EXTRA_WU; w++) begin
            wv = wux_valid_i[w];
            wt = wux_tag_i[w*DSP_TAG_W +: DSP_TAG_W];
            wg = wux_gen_i[w*DSP_IGEN_W +: DSP_IGEN_W];
            wd = wux_val_i[w*DSP_XLEN +: DSP_XLEN];
            if (!h1_v && !head.s1_x0 && !head.s1_const && !operand_held_q[0] &&
                wv && (head.s1_tag == wt) && (head.s1_gen == wg)) begin
              h1_v = 1'b1; s1_wux_hit_c = 1'b1; s1_wux_val_c = wd;
            end
            if (!h2_v && !head.s2_x0 && !head.s2_const && !operand_held_q[1] &&
                wv && (head.s2_tag == wt) && (head.s2_gen == wg)) begin
              h2_v = 1'b1; s2_wux_hit_c = 1'b1; s2_wux_val_c = wd;
            end
            if (!h3_v && head.meta.uses_rs3 && !head.s3_x0 && !head.s3_const && !operand_held_q[2] &&
                wv && (head.s3_tag == wt) && (head.s3_gen == wg)) begin
              h3_v = 1'b1; s3_wux_hit_c = 1'b1; s3_wux_val_c = wd;
            end
          end
        end
      end
    end else begin : g_no_head_wux
      assign s1_wux_hit_c = 1'b0; assign s1_wux_val_c = '0;
      assign s2_wux_hit_c = 1'b0; assign s2_wux_val_c = '0;
      assign s3_wux_hit_c = 1'b0; assign s3_wux_val_c = '0;
    end
  endgenerate

  assign s1_wu0_hit_c = fast_disp_en_i && head_valid && !recovering &&
                        !head.s1_x0 && !head.s1_const && !operand_held_q[0] &&
                        wu0_valid_i && (head.s1_tag == wu0_tag_i) && (head.s1_gen == wu0_gen_i);
  assign s1_wu1_hit_c = fast_disp_en_i && head_valid && !recovering &&
                        !head.s1_x0 && !head.s1_const && !operand_held_q[0] &&
                        wu1_valid_i && (head.s1_tag == wu1_tag_i) && (head.s1_gen == wu1_gen_i);
  assign s1_wu2_hit_c = fast_disp_en_i && head_valid && !recovering &&
                        !head.s1_x0 && !head.s1_const && !operand_held_q[0] &&
                        wu2_valid_i && (head.s1_tag == wu2_tag_i) && (head.s1_gen == wu2_gen_i);
  assign s1_wu3_hit_c = fast_disp_en_i && head_valid && !recovering &&
                        !head.s1_x0 && !head.s1_const && !operand_held_q[0] &&
                        wu3_valid_i && (head.s1_tag == wu3_tag_i) && (head.s1_gen == wu3_gen_i);
  assign s1_wu4_hit_c = fast_disp_en_i && head_valid && !recovering &&
                        !head.s1_x0 && !head.s1_const && !operand_held_q[0] &&
                        wu4_valid_i && (head.s1_tag == wu4_tag_i) && (head.s1_gen == wu4_gen_i);
  assign s1_wu_hit_c  = s1_wu0_hit_c || s1_wu1_hit_c || s1_wu2_hit_c || s1_wu3_hit_c || s1_wu4_hit_c || s1_wux_hit_c;
  assign s1_wu_val_c  = s1_wu0_hit_c ? wu0_val_i
                      : (s1_wu1_hit_c ? wu1_val_i
                      : (s1_wu2_hit_c ? wu2_val_i
                      : (s1_wu3_hit_c ? wu3_val_i
                      : (s1_wu4_hit_c ? wu4_val_i : s1_wux_val_c))));

  assign s2_wu0_hit_c = fast_disp_en_i && head_valid && !recovering &&
                        !head.s2_x0 && !head.s2_const && !operand_held_q[1] &&
                        wu0_valid_i && (head.s2_tag == wu0_tag_i) && (head.s2_gen == wu0_gen_i);
  assign s2_wu1_hit_c = fast_disp_en_i && head_valid && !recovering &&
                        !head.s2_x0 && !head.s2_const && !operand_held_q[1] &&
                        wu1_valid_i && (head.s2_tag == wu1_tag_i) && (head.s2_gen == wu1_gen_i);
  assign s2_wu2_hit_c = fast_disp_en_i && head_valid && !recovering &&
                        !head.s2_x0 && !head.s2_const && !operand_held_q[1] &&
                        wu2_valid_i && (head.s2_tag == wu2_tag_i) && (head.s2_gen == wu2_gen_i);
  assign s2_wu3_hit_c = fast_disp_en_i && head_valid && !recovering &&
                        !head.s2_x0 && !head.s2_const && !operand_held_q[1] &&
                        wu3_valid_i && (head.s2_tag == wu3_tag_i) && (head.s2_gen == wu3_gen_i);
  assign s2_wu4_hit_c = fast_disp_en_i && head_valid && !recovering &&
                        !head.s2_x0 && !head.s2_const && !operand_held_q[1] &&
                        wu4_valid_i && (head.s2_tag == wu4_tag_i) && (head.s2_gen == wu4_gen_i);
  assign s2_wu_hit_c  = s2_wu0_hit_c || s2_wu1_hit_c || s2_wu2_hit_c || s2_wu3_hit_c || s2_wu4_hit_c || s2_wux_hit_c;
  assign s2_wu_val_c  = s2_wu0_hit_c ? wu0_val_i
                      : (s2_wu1_hit_c ? wu1_val_i
                      : (s2_wu2_hit_c ? wu2_val_i
                      : (s2_wu3_hit_c ? wu3_val_i
                      : (s2_wu4_hit_c ? wu4_val_i : s2_wux_val_c))));

  assign s3_wu0_hit_c = fast_disp_en_i && head_valid && !recovering && head.meta.uses_rs3 &&
                        !head.s3_x0 && !head.s3_const && !operand_held_q[2] &&
                        wu0_valid_i && (head.s3_tag == wu0_tag_i) && (head.s3_gen == wu0_gen_i);
  assign s3_wu1_hit_c = fast_disp_en_i && head_valid && !recovering && head.meta.uses_rs3 &&
                        !head.s3_x0 && !head.s3_const && !operand_held_q[2] &&
                        wu1_valid_i && (head.s3_tag == wu1_tag_i) && (head.s3_gen == wu1_gen_i);
  assign s3_wu2_hit_c = fast_disp_en_i && head_valid && !recovering && head.meta.uses_rs3 &&
                        !head.s3_x0 && !head.s3_const && !operand_held_q[2] &&
                        wu2_valid_i && (head.s3_tag == wu2_tag_i) && (head.s3_gen == wu2_gen_i);
  assign s3_wu3_hit_c = fast_disp_en_i && head_valid && !recovering && head.meta.uses_rs3 &&
                        !head.s3_x0 && !head.s3_const && !operand_held_q[2] &&
                        wu3_valid_i && (head.s3_tag == wu3_tag_i) && (head.s3_gen == wu3_gen_i);
  assign s3_wu4_hit_c = fast_disp_en_i && head_valid && !recovering && head.meta.uses_rs3 &&
                        !head.s3_x0 && !head.s3_const && !operand_held_q[2] &&
                        wu4_valid_i && (head.s3_tag == wu4_tag_i) && (head.s3_gen == wu4_gen_i);
  assign s3_wu_hit_c  = s3_wu0_hit_c || s3_wu1_hit_c || s3_wu2_hit_c || s3_wu3_hit_c || s3_wu4_hit_c || s3_wux_hit_c;
  assign s3_wu_val_c  = s3_wu0_hit_c ? wu0_val_i
                      : (s3_wu1_hit_c ? wu1_val_i
                      : (s3_wu2_hit_c ? wu2_val_i
                      : (s3_wu3_hit_c ? wu3_val_i
                      : (s3_wu4_hit_c ? wu4_val_i : s3_wux_val_c))));

  // --------------------------------------------------------------------------
  // Insert-time readiness
  // --------------------------------------------------------------------------
  assign s1_needs_read = head_valid && !recovering && !pflush_valid_i && !head.s1_x0 && !head.s1_const &&
                         rq_written[0] && !operand_held_q[0] && !s1_wu_hit_c;
  assign s2_needs_read = head_valid && !recovering && !pflush_valid_i && !head.s2_x0 && !head.s2_const &&
                         rq_written[1] && !operand_held_q[1] && !s2_wu_hit_c;
  assign s3_needs_read = head_valid && !recovering && !pflush_valid_i && head.meta.uses_rs3 &&
                         !head.s3_x0 && !head.s3_const &&
                         rq_written[2] && !operand_held_q[2] && !s3_wu_hit_c;

  // One read per bank per port per cycle. When DUAL_PRF_RD && fast_disp_en_i,
  // a second read port per bank resolves same-bank collisions in 0 extra cycles.
  always_comb begin
    s1_present  = s1_needs_read;
    s2_present  = s2_needs_read &&
                  !(s1_present && bank_of_src[0] == bank_of_src[1]);
    s2_present2 = DUAL_PRF_RD && fast_disp_en_i && s2_needs_read && !s2_present;
    s3_present  = s3_needs_read &&
                  !(s1_present && bank_of_src[0] == bank_of_src[2]) &&
                  !(s2_present && bank_of_src[1] == bank_of_src[2]);
    s3_present2 = DUAL_PRF_RD && fast_disp_en_i && s3_needs_read && !s3_present &&
                  !(s2_present2 && bank_of_src[1] == bank_of_src[2]);
  end

  always_comb begin
    rc_q_valid_c = 1'b0;
    rc_q_tag_c   = {DSP_TAG_W{1'b0}};
    rc_q_gen_c   = {DSP_IGEN_W{1'b0}};
    rc_q_slot_c  = 2'd0;
    if (s2_needs_read && !s2_present && !s2_present2) begin
      rc_q_valid_c = 1'b1;
      rc_q_tag_c   = head.s2_tag;
      rc_q_gen_c   = head.s2_gen;
      rc_q_slot_c  = 2'd2;
    end else if (s3_needs_read && !s3_present && !s3_present2) begin
      rc_q_valid_c = 1'b1;
      rc_q_tag_c   = head.s3_tag;
      rc_q_gen_c   = head.s3_gen;
      rc_q_slot_c  = 2'd3;
    end else if (s1_needs_read) begin
      rc_q_valid_c = 1'b1;
      rc_q_tag_c   = head.s1_tag;
      rc_q_gen_c   = head.s1_gen;
      rc_q_slot_c  = 2'd1;
    end
  end
  assign s2_rc_hit = s2_needs_read && !s2_present && !s2_present2 && (rc_q_slot_c == 2'd2) && rc_rd_hit_i;
  assign s3_rc_hit = s3_needs_read && !s3_present && !s3_present2 && (rc_q_slot_c == 2'd3) && rc_rd_hit_i;

  assign o_head_valid  = head_valid;
  assign o_head_pc     = head.meta.pc;
  assign o_head_class  = head.meta.class_;
  assign o_head_age    = head.age;
  assign o_head_s1_v   = head_valid && !head.s1_x0 && !head.s1_const;
  assign o_head_s1_tag = head.s1_tag;
  assign o_head_s1_gen = head.s1_gen;
  assign o_head_s2_v   = head_valid && !head.s2_x0 && !head.s2_const;
  assign o_head_s2_tag = head.s2_tag;
  assign o_head_s2_gen = head.s2_gen;
  assign o_head_fire   = head_fire;
  assign o_rc_q_valid  = rc_q_valid_c;
  assign o_rc_q_tag    = rc_q_tag_c;
  assign o_rc_q_gen    = rc_q_gen_c;
  assign o_rc_q_slot   = rc_q_slot_c;

  always_ff @(posedge clk) begin
    if (rst || recovering || pflush_valid_i || head_fire) begin
      operand_held_q <= '0;
    end else begin
      if (s1_wu_hit_c) begin
        operand_held_q[0]  <= 1'b1;
        operand_value_q[0] <= s1_wu_val_c;
      end else if (s1_present && !s1_bad) begin
        operand_held_q[0] <= 1'b1;
        operand_value_q[0] <= prf_rsp_data[bank_of_src[0]*DSP_XLEN +: DSP_XLEN];
      end
      if (s2_wu_hit_c) begin
        operand_held_q[1]  <= 1'b1;
        operand_value_q[1] <= s2_wu_val_c;
      end else if ((s2_present || s2_present2) && !s2_bad) begin
        operand_held_q[1]  <= 1'b1;
        operand_value_q[1] <= s2_present2
                            ? prf_rsp2_data[bank_of_src[1]*DSP_XLEN +: DSP_XLEN]
                            : prf_rsp_data[bank_of_src[1]*DSP_XLEN +: DSP_XLEN];
      end else if (s2_rc_hit) begin
        operand_held_q[1] <= 1'b1;
        operand_value_q[1] <= rc_rd_data_i;
      end
      if (s3_wu_hit_c) begin
        operand_held_q[2]  <= 1'b1;
        operand_value_q[2] <= s3_wu_val_c;
      end else if ((s3_present || s3_present2) && !s3_bad) begin
        operand_held_q[2]  <= 1'b1;
        operand_value_q[2] <= s3_present2
                            ? prf_rsp2_data[bank_of_src[2]*DSP_XLEN +: DSP_XLEN]
                            : prf_rsp_data[bank_of_src[2]*DSP_XLEN +: DSP_XLEN];
      end else if (s3_rc_hit) begin
        operand_held_q[2] <= 1'b1;
        operand_value_q[2] <= rc_rd_data_i;
      end
    end
  end

  assign rq_valid[0] = head_valid && !head.s1_x0 && !head.s1_const;
  assign rq_tag[0]   = head.s1_tag;
  assign rq_gen[0]   = head.s1_gen;
  assign rq_valid[1] = head_valid && !head.s2_x0 && !head.s2_const;
  assign rq_tag[1]   = head.s2_tag;
  assign rq_gen[1]   = head.s2_gen;
  assign rq_valid[2] = head_valid && head.meta.uses_rs3 && !head.s3_x0 && !head.s3_const;
  assign rq_tag[2]   = head.s3_tag;
  assign rq_gen[2]   = head.s3_gen;

  logic [2:0] rqx_h1_wr_c;
  generate
    if (EXTRA_RQ >= 3) begin : g_rqx_h1_wr
      assign rqx_h1_wr_c = rqx_written_i[2:0];
    end else begin : g_no_rqx_h1_wr
      assign rqx_h1_wr_c = 3'b111;
    end
    if (EXTRA_RQ > 0) begin : g_rqx_out
      always_comb begin
        rqx_valid_o = '0;
        rqx_tag_o   = '0;
        rqx_gen_o   = '0;
        if (EXTRA_RQ >= 3) begin
          rqx_valid_o[0]                        = head1_valid && !head1.s1_x0 && !head1.s1_const;
          rqx_tag_o[0*DSP_TAG_W +: DSP_TAG_W]   = head1.s1_tag;
          rqx_gen_o[0*DSP_IGEN_W +: DSP_IGEN_W] = head1.s1_gen;
          rqx_valid_o[1]                        = head1_valid && !head1.s2_x0 && !head1.s2_const;
          rqx_tag_o[1*DSP_TAG_W +: DSP_TAG_W]   = head1.s2_tag;
          rqx_gen_o[1*DSP_IGEN_W +: DSP_IGEN_W] = head1.s2_gen;
          rqx_valid_o[2]                        = head1_valid && head1.meta.uses_rs3 &&
                                                  !head1.s3_x0 && !head1.s3_const;
          rqx_tag_o[2*DSP_TAG_W +: DSP_TAG_W]   = head1.s3_tag;
          rqx_gen_o[2*DSP_IGEN_W +: DSP_IGEN_W] = head1.s3_gen;
        end
        if (DSP_EXTRA_ISS > 0) begin
          for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
            if ((3 * (e + 1) + 2) < int'(EXTRA_RQ)) begin
              logic ev_rq_v;
              ev_rq_v = (int'(q_cnt) > (e + 2));
              rqx_valid_o[3*(e+1)+0]                        = ev_rq_v && !q_mem[e+2].s1_x0 && !q_mem[e+2].s1_const;
              rqx_tag_o[(3*(e+1)+0)*DSP_TAG_W +: DSP_TAG_W] = q_mem[e+2].s1_tag;
              rqx_gen_o[(3*(e+1)+0)*DSP_IGEN_W +: DSP_IGEN_W] = q_mem[e+2].s1_gen;
              rqx_valid_o[3*(e+1)+1]                        = ev_rq_v && !q_mem[e+2].s2_x0 && !q_mem[e+2].s2_const;
              rqx_tag_o[(3*(e+1)+1)*DSP_TAG_W +: DSP_TAG_W] = q_mem[e+2].s2_tag;
              rqx_gen_o[(3*(e+1)+1)*DSP_IGEN_W +: DSP_IGEN_W] = q_mem[e+2].s2_gen;
              rqx_valid_o[3*(e+1)+2]                        = ev_rq_v && q_mem[e+2].meta.uses_rs3 &&
                                                              !q_mem[e+2].s3_x0 && !q_mem[e+2].s3_const;
              rqx_tag_o[(3*(e+1)+2)*DSP_TAG_W +: DSP_TAG_W] = q_mem[e+2].s3_tag;
              rqx_gen_o[(3*(e+1)+2)*DSP_IGEN_W +: DSP_IGEN_W] = q_mem[e+2].s3_gen;
            end
          end
        end
      end
    end else begin : g_no_rqx_out
      assign rqx_valid_o = '0;
      assign rqx_tag_o   = '0;
      assign rqx_gen_o   = '0;
    end
  endgenerate

  always_comb begin
    bank_of_src[0] = DSP_BANK_IDX_W'(32'(head.s1_tag) % 32'(DSP_BANKS));
    bank_of_src[1] = DSP_BANK_IDX_W'(32'(head.s2_tag) % 32'(DSP_BANKS));
    bank_of_src[2] = DSP_BANK_IDX_W'(32'(head.s3_tag) % 32'(DSP_BANKS));
  end

  always_comb begin
    prf_rd_valid  = {DSP_BANKS{1'b0}};
    prf_rd_tag    = {(DSP_BANKS*DSP_TAG_W){1'b0}};
    prf_rd_gen    = {(DSP_BANKS*DSP_PGEN_W){1'b0}};
    prf_rd2_valid = {DSP_BANKS{1'b0}};
    prf_rd2_tag   = {(DSP_BANKS*DSP_TAG_W){1'b0}};
    prf_rd2_gen   = {(DSP_BANKS*DSP_PGEN_W){1'b0}};
    if (s1_present) begin
      prf_rd_valid[bank_of_src[0]] = 1'b1;
      prf_rd_tag[bank_of_src[0]*DSP_TAG_W +: DSP_TAG_W] = head.s1_tag;
      prf_rd_gen[bank_of_src[0]*DSP_PGEN_W +: DSP_PGEN_W] =
          {{(DSP_PGEN_W - DSP_IGEN_W){1'b0}}, head.s1_gen};
    end
    if (s2_present) begin
      prf_rd_valid[bank_of_src[1]] = 1'b1;
      prf_rd_tag[bank_of_src[1]*DSP_TAG_W +: DSP_TAG_W] = head.s2_tag;
      prf_rd_gen[bank_of_src[1]*DSP_PGEN_W +: DSP_PGEN_W] =
          {{(DSP_PGEN_W - DSP_IGEN_W){1'b0}}, head.s2_gen};
    end else if (s2_present2) begin
      prf_rd2_valid[bank_of_src[1]] = 1'b1;
      prf_rd2_tag[bank_of_src[1]*DSP_TAG_W +: DSP_TAG_W] = head.s2_tag;
      prf_rd2_gen[bank_of_src[1]*DSP_PGEN_W +: DSP_PGEN_W] =
          {{(DSP_PGEN_W - DSP_IGEN_W){1'b0}}, head.s2_gen};
    end
    if (s3_present) begin
      prf_rd_valid[bank_of_src[2]] = 1'b1;
      prf_rd_tag[bank_of_src[2]*DSP_TAG_W +: DSP_TAG_W] = head.s3_tag;
      prf_rd_gen[bank_of_src[2]*DSP_PGEN_W +: DSP_PGEN_W] =
          {{(DSP_PGEN_W-DSP_IGEN_W){1'b0}}, head.s3_gen};
    end else if (s3_present2) begin
      prf_rd2_valid[bank_of_src[2]] = 1'b1;
      prf_rd2_tag[bank_of_src[2]*DSP_TAG_W +: DSP_TAG_W] = head.s3_tag;
      prf_rd2_gen[bank_of_src[2]*DSP_PGEN_W +: DSP_PGEN_W] =
          {{(DSP_PGEN_W-DSP_IGEN_W){1'b0}}, head.s3_gen};
    end
    // Lane 1's reads, on the bank ports the head left free.
    if (h1_rd1) begin
      if (h1_rd1_p1) begin
        prf_rd2_valid[bank_of_src1[0]] = 1'b1;
        prf_rd2_tag[bank_of_src1[0]*DSP_TAG_W +: DSP_TAG_W] = head1.s1_tag;
        prf_rd2_gen[bank_of_src1[0]*DSP_PGEN_W +: DSP_PGEN_W] =
            {{(DSP_PGEN_W - DSP_IGEN_W){1'b0}}, head1.s1_gen};
      end else begin
        prf_rd_valid[bank_of_src1[0]] = 1'b1;
        prf_rd_tag[bank_of_src1[0]*DSP_TAG_W +: DSP_TAG_W] = head1.s1_tag;
        prf_rd_gen[bank_of_src1[0]*DSP_PGEN_W +: DSP_PGEN_W] =
            {{(DSP_PGEN_W - DSP_IGEN_W){1'b0}}, head1.s1_gen};
      end
    end
    if (h1_rd2) begin
      if (h1_rd2_p1) begin
        prf_rd2_valid[bank_of_src1[1]] = 1'b1;
        prf_rd2_tag[bank_of_src1[1]*DSP_TAG_W +: DSP_TAG_W] = head1.s2_tag;
        prf_rd2_gen[bank_of_src1[1]*DSP_PGEN_W +: DSP_PGEN_W] =
            {{(DSP_PGEN_W - DSP_IGEN_W){1'b0}}, head1.s2_gen};
      end else begin
        prf_rd_valid[bank_of_src1[1]] = 1'b1;
        prf_rd_tag[bank_of_src1[1]*DSP_TAG_W +: DSP_TAG_W] = head1.s2_tag;
        prf_rd_gen[bank_of_src1[1]*DSP_PGEN_W +: DSP_PGEN_W] =
            {{(DSP_PGEN_W - DSP_IGEN_W){1'b0}}, head1.s2_gen};
      end
    end
    if (h1_rd3) begin
      if (h1_rd3_p1) begin
        prf_rd2_valid[bank_of_src1[2]] = 1'b1;
        prf_rd2_tag[bank_of_src1[2]*DSP_TAG_W +: DSP_TAG_W] = head1.s3_tag;
        prf_rd2_gen[bank_of_src1[2]*DSP_PGEN_W +: DSP_PGEN_W] =
            {{(DSP_PGEN_W-DSP_IGEN_W){1'b0}}, head1.s3_gen};
      end else begin
        prf_rd_valid[bank_of_src1[2]] = 1'b1;
        prf_rd_tag[bank_of_src1[2]*DSP_TAG_W +: DSP_TAG_W] = head1.s3_tag;
        prf_rd_gen[bank_of_src1[2]*DSP_PGEN_W +: DSP_PGEN_W] =
            {{(DSP_PGEN_W-DSP_IGEN_W){1'b0}}, head1.s3_gen};
      end
    end
    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_rd1[e]) begin
          if (hx_rd1_p1[e]) begin
            prf_rd2_valid[hx_bank1[e]] = 1'b1;
            prf_rd2_tag[hx_bank1[e]*DSP_TAG_W +: DSP_TAG_W] = hx_ent[e].s1_tag;
            prf_rd2_gen[hx_bank1[e]*DSP_PGEN_W +: DSP_PGEN_W] =
                {{(DSP_PGEN_W-DSP_IGEN_W){1'b0}}, hx_ent[e].s1_gen};
          end else begin
            prf_rd_valid[hx_bank1[e]] = 1'b1;
            prf_rd_tag[hx_bank1[e]*DSP_TAG_W +: DSP_TAG_W] = hx_ent[e].s1_tag;
            prf_rd_gen[hx_bank1[e]*DSP_PGEN_W +: DSP_PGEN_W] =
                {{(DSP_PGEN_W-DSP_IGEN_W){1'b0}}, hx_ent[e].s1_gen};
          end
        end
        if (hx_rd2[e]) begin
          if (hx_rd2_p1[e]) begin
            prf_rd2_valid[hx_bank2[e]] = 1'b1;
            prf_rd2_tag[hx_bank2[e]*DSP_TAG_W +: DSP_TAG_W] = hx_ent[e].s2_tag;
            prf_rd2_gen[hx_bank2[e]*DSP_PGEN_W +: DSP_PGEN_W] =
                {{(DSP_PGEN_W-DSP_IGEN_W){1'b0}}, hx_ent[e].s2_gen};
          end else begin
            prf_rd_valid[hx_bank2[e]] = 1'b1;
            prf_rd_tag[hx_bank2[e]*DSP_TAG_W +: DSP_TAG_W] = hx_ent[e].s2_tag;
            prf_rd_gen[hx_bank2[e]*DSP_PGEN_W +: DSP_PGEN_W] =
                {{(DSP_PGEN_W-DSP_IGEN_W){1'b0}}, hx_ent[e].s2_gen};
          end
        end
        if (hx_rd3[e]) begin
          if (hx_rd3_p1[e]) begin
            prf_rd2_valid[hx_bank3[e]] = 1'b1;
            prf_rd2_tag[hx_bank3[e]*DSP_TAG_W +: DSP_TAG_W] = hx_ent[e].s3_tag;
            prf_rd2_gen[hx_bank3[e]*DSP_PGEN_W +: DSP_PGEN_W] =
                {{(DSP_PGEN_W-DSP_IGEN_W){1'b0}}, hx_ent[e].s3_gen};
          end else begin
            prf_rd_valid[hx_bank3[e]] = 1'b1;
            prf_rd_tag[hx_bank3[e]*DSP_TAG_W +: DSP_TAG_W] = hx_ent[e].s3_tag;
            prf_rd_gen[hx_bank3[e]*DSP_PGEN_W +: DSP_PGEN_W] =
                {{(DSP_PGEN_W-DSP_IGEN_W){1'b0}}, hx_ent[e].s3_gen};
          end
        end
      end
    end
  end

  always_comb begin
    // A source that did not get the bank this cycle has no response of its own
    // to check: its value is either the held one (slot 0 in the second cycle of
    // a conflicting pair) or it is not available yet and the insert waits.
`ifdef MOSAIC_DISPATCH_MUTANT_BANK_CONFLICT_VALUE
    // NEGATIVE CONTROL: the value-ok test ignores whether the source actually
    // owns the bank this cycle, so the second operand silently becomes the
    // first. CASE=core.corpus_branch must fail on it.
    s1_value_ok = head.s1_x0 || head.s1_const || !rq_written[0] ||
                  (prf_rsp_valid[bank_of_src[0]] &&
                   !prf_rsp_gen_mismatch[bank_of_src[0]] &&
                   !prf_rsp_never_written[bank_of_src[0]]);
    s2_value_ok = head.s2_x0 || head.s2_const || !rq_written[1] ||
                  (prf_rsp_valid[bank_of_src[1]] &&
                   !prf_rsp_gen_mismatch[bank_of_src[1]] &&
                   !prf_rsp_never_written[bank_of_src[1]]);
`else
    s1_value_ok = head.s1_x0 || head.s1_const || !rq_written[0] ||
                  operand_held_q[0] || s1_wu_hit_c ||
                  (s1_present && prf_rsp_valid[bank_of_src[0]] &&
                   !prf_rsp_gen_mismatch[bank_of_src[0]] &&
                   !prf_rsp_never_written[bank_of_src[0]]);
    s2_value_ok = head.s2_x0 || head.s2_const || !rq_written[1] ||
                  operand_held_q[1] || s2_rc_hit || s2_wu_hit_c ||
                  (s2_present && prf_rsp_valid[bank_of_src[1]] &&
                   !prf_rsp_gen_mismatch[bank_of_src[1]] &&
                   !prf_rsp_never_written[bank_of_src[1]]) ||
                  (s2_present2 && prf_rsp2_valid[bank_of_src[1]] &&
                   !prf_rsp2_gen_mismatch[bank_of_src[1]] &&
                   !prf_rsp2_never_written[bank_of_src[1]]);
`endif
    s3_value_ok = !head.meta.uses_rs3 || head.s3_x0 || head.s3_const ||
                  !rq_written[2] || operand_held_q[2] || s3_rc_hit || s3_wu_hit_c ||
                  (s3_present && prf_rsp_valid[bank_of_src[2]] &&
                   !prf_rsp_gen_mismatch[bank_of_src[2]] &&
                   !prf_rsp_never_written[bank_of_src[2]]) ||
                  (s3_present2 && prf_rsp2_valid[bank_of_src[2]] &&
                   !prf_rsp2_gen_mismatch[bank_of_src[2]] &&
                   !prf_rsp2_never_written[bank_of_src[2]]);
    // A source the table calls written but whose PRF response is refused or
    // wrong is an internal inconsistency: the write that set the table also
    // wrote the register file, so it cannot happen. It is counted and the
    // insert stalls rather than being papered over with a wrong value.
    s1_conflict = s1_needs_read && !s1_present;
    s2_conflict = s2_needs_read && !s2_present && !s2_present2 && !s2_rc_hit;
    s3_conflict = s3_needs_read && !s3_present && !s3_present2 && !s3_rc_hit;
    s1_bad      = s1_needs_read && s1_present &&
                  (!prf_rsp_valid[bank_of_src[0]] ||
                   prf_rsp_gen_mismatch[bank_of_src[0]] ||
                   prf_rsp_never_written[bank_of_src[0]]);
    s2_bad      = (s2_needs_read && s2_present &&
                   (!prf_rsp_valid[bank_of_src[1]] ||
                    prf_rsp_gen_mismatch[bank_of_src[1]] ||
                    prf_rsp_never_written[bank_of_src[1]])) ||
                  (s2_needs_read && s2_present2 &&
                   (!prf_rsp2_valid[bank_of_src[1]] ||
                    prf_rsp2_gen_mismatch[bank_of_src[1]] ||
                    prf_rsp2_never_written[bank_of_src[1]]));
    s3_bad      = (s3_needs_read && s3_present &&
                   (!prf_rsp_valid[bank_of_src[2]] ||
                    prf_rsp_gen_mismatch[bank_of_src[2]] ||
                    prf_rsp_never_written[bank_of_src[2]])) ||
                  (s3_needs_read && s3_present2 &&
                   (!prf_rsp2_valid[bank_of_src[2]] ||
                    prf_rsp2_gen_mismatch[bank_of_src[2]] ||
                    prf_rsp2_never_written[bank_of_src[2]]));
  end

  // -------------------------------------------------- lane 1 operand fetch
  // Lane 1's sources are read best-effort on the banks lane 0 left free. What
  // matters is not that the value is *read* but that its writer's state is
  // *known*: a read that returns the written value gives it, and a read that
  // returns "not written" is the certainty that the producer has not written
  // yet -- in which case the issue queue is told not-ready and its own wakeup
  // fills the value when the producer retires. A source that was not read at
  // all is neither, so lane 1 does not fire that cycle and becomes lane 0 next
  // cycle, where the full read machinery (the ready-table query and the
  // bank-conflict serialisation) applies. Firing not-ready on a source whose
  // wakeup has already gone is the deadlock this rule exists to prevent.
  always_comb begin
    bank_of_src1[0] = DSP_BANK_IDX_W'(32'(head1.s1_tag) % 32'(DSP_BANKS));
    bank_of_src1[1] = DSP_BANK_IDX_W'(32'(head1.s2_tag) % 32'(DSP_BANKS));
    bank_of_src1[2] = DSP_BANK_IDX_W'(32'(head1.s3_tag) % 32'(DSP_BANKS));
  end

  generate
    if (EXTRA_WU > 0) begin : g_h1_wux
      always_comb begin
        logic wv;
        logic [DSP_TAG_W-1:0]  wt;
        logic [DSP_IGEN_W-1:0] wg;
        logic [DSP_XLEN-1:0]   wd;
        logic h1_v, h2_v, h3_v;
        wv   = 1'b0; wt = '0; wg = '0; wd = '0;
        h1_v = 1'b0; h2_v = 1'b0; h3_v = 1'b0;
        h1_s1_wux_hit_c = 1'b0; h1_s1_wux_val_c = '0;
        h1_s2_wux_hit_c = 1'b0; h1_s2_wux_val_c = '0;
        h1_s3_wux_hit_c = 1'b0; h1_s3_wux_val_c = '0;
        if (fast_disp_en_i && head1_valid && !recovering) begin
          for (int unsigned w = 0; w < EXTRA_WU; w++) begin
            wv = wux_valid_i[w];
            wt = wux_tag_i[w*DSP_TAG_W +: DSP_TAG_W];
            wg = wux_gen_i[w*DSP_IGEN_W +: DSP_IGEN_W];
            wd = wux_val_i[w*DSP_XLEN +: DSP_XLEN];
            if (!h1_v && !head1.s1_x0 && !head1.s1_const &&
                wv && (head1.s1_tag == wt) && (head1.s1_gen == wg)) begin
              h1_v = 1'b1; h1_s1_wux_hit_c = 1'b1; h1_s1_wux_val_c = wd;
            end
            if (!h2_v && !head1.s2_x0 && !head1.s2_const &&
                wv && (head1.s2_tag == wt) && (head1.s2_gen == wg)) begin
              h2_v = 1'b1; h1_s2_wux_hit_c = 1'b1; h1_s2_wux_val_c = wd;
            end
            if (!h3_v && head1.meta.uses_rs3 && !head1.s3_x0 && !head1.s3_const &&
                wv && (head1.s3_tag == wt) && (head1.s3_gen == wg)) begin
              h3_v = 1'b1; h1_s3_wux_hit_c = 1'b1; h1_s3_wux_val_c = wd;
            end
          end
        end
      end
    end else begin : g_no_h1_wux
      assign h1_s1_wux_hit_c = 1'b0; assign h1_s1_wux_val_c = '0;
      assign h1_s2_wux_hit_c = 1'b0; assign h1_s2_wux_val_c = '0;
      assign h1_s3_wux_hit_c = 1'b0; assign h1_s3_wux_val_c = '0;
    end
  endgenerate

  always_comb begin
    logic h0_s1_avail_v, h0_s2_avail_v, h0_s3_avail_v;

    h1_need_s1 = head1_valid && !head1.s1_x0 && !head1.s1_const;
    h1_need_s2 = head1_valid && !head1.s2_x0 && !head1.s2_const;
    h1_need_s3 = head1_valid && head1.meta.uses_rs3 && !head1.s3_x0 && !head1.s3_const;

    h1_s1_wu0_hit_c = fast_disp_en_i && h1_need_s1 && wu0_valid_i &&
                      (head1.s1_tag == wu0_tag_i) && (head1.s1_gen == wu0_gen_i);
    h1_s1_wu1_hit_c = fast_disp_en_i && h1_need_s1 && wu1_valid_i &&
                      (head1.s1_tag == wu1_tag_i) && (head1.s1_gen == wu1_gen_i);
    h1_s1_wu2_hit_c = fast_disp_en_i && h1_need_s1 && wu2_valid_i &&
                      (head1.s1_tag == wu2_tag_i) && (head1.s1_gen == wu2_gen_i);
    h1_s1_wu3_hit_c = fast_disp_en_i && h1_need_s1 && wu3_valid_i &&
                      (head1.s1_tag == wu3_tag_i) && (head1.s1_gen == wu3_gen_i);
    h1_s1_wu4_hit_c = fast_disp_en_i && h1_need_s1 && wu4_valid_i &&
                      (head1.s1_tag == wu4_tag_i) && (head1.s1_gen == wu4_gen_i);
    h1_s1_wu_hit_c  = h1_s1_wu0_hit_c || h1_s1_wu1_hit_c || h1_s1_wu2_hit_c ||
                      h1_s1_wu3_hit_c || h1_s1_wu4_hit_c || h1_s1_wux_hit_c;
    h1_s1_wu_val_c  = h1_s1_wu0_hit_c ? wu0_val_i
                    : (h1_s1_wu1_hit_c ? wu1_val_i
                    : (h1_s1_wu2_hit_c ? wu2_val_i
                    : (h1_s1_wu3_hit_c ? wu3_val_i
                    : (h1_s1_wu4_hit_c ? wu4_val_i : h1_s1_wux_val_c))));

    h1_s2_wu0_hit_c = fast_disp_en_i && h1_need_s2 && wu0_valid_i &&
                      (head1.s2_tag == wu0_tag_i) && (head1.s2_gen == wu0_gen_i);
    h1_s2_wu1_hit_c = fast_disp_en_i && h1_need_s2 && wu1_valid_i &&
                      (head1.s2_tag == wu1_tag_i) && (head1.s2_gen == wu1_gen_i);
    h1_s2_wu2_hit_c = fast_disp_en_i && h1_need_s2 && wu2_valid_i &&
                      (head1.s2_tag == wu2_tag_i) && (head1.s2_gen == wu2_gen_i);
    h1_s2_wu3_hit_c = fast_disp_en_i && h1_need_s2 && wu3_valid_i &&
                      (head1.s2_tag == wu3_tag_i) && (head1.s2_gen == wu3_gen_i);
    h1_s2_wu4_hit_c = fast_disp_en_i && h1_need_s2 && wu4_valid_i &&
                      (head1.s2_tag == wu4_tag_i) && (head1.s2_gen == wu4_gen_i);
    h1_s2_wu_hit_c  = h1_s2_wu0_hit_c || h1_s2_wu1_hit_c || h1_s2_wu2_hit_c ||
                      h1_s2_wu3_hit_c || h1_s2_wu4_hit_c || h1_s2_wux_hit_c;
    h1_s2_wu_val_c  = h1_s2_wu0_hit_c ? wu0_val_i
                    : (h1_s2_wu1_hit_c ? wu1_val_i
                    : (h1_s2_wu2_hit_c ? wu2_val_i
                    : (h1_s2_wu3_hit_c ? wu3_val_i
                    : (h1_s2_wu4_hit_c ? wu4_val_i : h1_s2_wux_val_c))));

    h1_s3_wu0_hit_c = fast_disp_en_i && h1_need_s3 && wu0_valid_i &&
                      (head1.s3_tag == wu0_tag_i) && (head1.s3_gen == wu0_gen_i);
    h1_s3_wu1_hit_c = fast_disp_en_i && h1_need_s3 && wu1_valid_i &&
                      (head1.s3_tag == wu1_tag_i) && (head1.s3_gen == wu1_gen_i);
    h1_s3_wu2_hit_c = fast_disp_en_i && h1_need_s3 && wu2_valid_i &&
                      (head1.s3_tag == wu2_tag_i) && (head1.s3_gen == wu2_gen_i);
    h1_s3_wu3_hit_c = fast_disp_en_i && h1_need_s3 && wu3_valid_i &&
                      (head1.s3_tag == wu3_tag_i) && (head1.s3_gen == wu3_gen_i);
    h1_s3_wu4_hit_c = fast_disp_en_i && h1_need_s3 && wu4_valid_i &&
                      (head1.s3_tag == wu4_tag_i) && (head1.s3_gen == wu4_gen_i);
    h1_s3_wu_hit_c  = h1_s3_wu0_hit_c || h1_s3_wu1_hit_c || h1_s3_wu2_hit_c ||
                      h1_s3_wu3_hit_c || h1_s3_wu4_hit_c || h1_s3_wux_hit_c;
    h1_s3_wu_val_c  = h1_s3_wu0_hit_c ? wu0_val_i
                    : (h1_s3_wu1_hit_c ? wu1_val_i
                    : (h1_s3_wu2_hit_c ? wu2_val_i
                    : (h1_s3_wu3_hit_c ? wu3_val_i
                    : (h1_s3_wu4_hit_c ? wu4_val_i : h1_s3_wux_val_c))));

    // Acyclic share predicate uses only registered / pre-PRF-response state
    // (operand_held_q, s*_present, s*_present2, s*_rc_hit); PRF response check
    // lives in a separate always_comb block below.
    h0_s1_avail_v = fast_disp_en_i && head_valid && !head.s1_x0 && !head.s1_const &&
                    (operand_held_q[0] || s1_present);
    h0_s2_avail_v = fast_disp_en_i && head_valid && !head.s2_x0 && !head.s2_const &&
                    (operand_held_q[1] || s2_rc_hit || s2_present || s2_present2);
    h0_s3_avail_v = fast_disp_en_i && head_valid && head.meta.uses_rs3 &&
                    !head.s3_x0 && !head.s3_const &&
                    (operand_held_q[2] || s3_rc_hit || s3_present || s3_present2);

    h1_s1_not_wr_c = (EXTRA_RQ >= 3) && fast_disp_en_i && h1_need_s1 &&
                     !h1_s1_wu_hit_c && !rqx_h1_wr_c[0];
    h1_s2_not_wr_c = (EXTRA_RQ >= 3) && fast_disp_en_i && h1_need_s2 &&
                     !h1_s2_wu_hit_c && !rqx_h1_wr_c[1];
    h1_s3_not_wr_c = (EXTRA_RQ >= 3) && fast_disp_en_i && h1_need_s3 &&
                     !h1_s3_wu_hit_c && !rqx_h1_wr_c[2];

    h1_s1_share_c     = 1'b0;
    h1_s1_share_src_c = 2'd0;
    if (h1_need_s1 && !h1_s1_wu_hit_c && !h1_s1_not_wr_c) begin
      if (h0_s1_avail_v && (head1.s1_tag == head.s1_tag) && (head1.s1_gen == head.s1_gen)) begin
        h1_s1_share_c     = 1'b1;
        h1_s1_share_src_c = 2'd0;
      end else if (h0_s2_avail_v && (head1.s1_tag == head.s2_tag) && (head1.s1_gen == head.s2_gen)) begin
        h1_s1_share_c     = 1'b1;
        h1_s1_share_src_c = 2'd1;
      end else if (h0_s3_avail_v && (head1.s1_tag == head.s3_tag) && (head1.s1_gen == head.s3_gen)) begin
        h1_s1_share_c     = 1'b1;
        h1_s1_share_src_c = 2'd2;
      end
    end

    h1_s2_share_c     = 1'b0;
    h1_s2_share_src_c = 2'd0;
    if (h1_need_s2 && !h1_s2_wu_hit_c && !h1_s2_not_wr_c) begin
      if (h0_s1_avail_v && (head1.s2_tag == head.s1_tag) && (head1.s2_gen == head.s1_gen)) begin
        h1_s2_share_c     = 1'b1;
        h1_s2_share_src_c = 2'd0;
      end else if (h0_s2_avail_v && (head1.s2_tag == head.s2_tag) && (head1.s2_gen == head.s2_gen)) begin
        h1_s2_share_c     = 1'b1;
        h1_s2_share_src_c = 2'd1;
      end else if (h0_s3_avail_v && (head1.s2_tag == head.s3_tag) && (head1.s2_gen == head.s3_gen)) begin
        h1_s2_share_c     = 1'b1;
        h1_s2_share_src_c = 2'd2;
      end
    end

    h1_s3_share_c     = 1'b0;
    h1_s3_share_src_c = 2'd0;
    if (h1_need_s3 && !h1_s3_wu_hit_c && !h1_s3_not_wr_c) begin
      if (h0_s1_avail_v && (head1.s3_tag == head.s1_tag) && (head1.s3_gen == head.s1_gen)) begin
        h1_s3_share_c     = 1'b1;
        h1_s3_share_src_c = 2'd0;
      end else if (h0_s2_avail_v && (head1.s3_tag == head.s2_tag) && (head1.s3_gen == head.s2_gen)) begin
        h1_s3_share_c     = 1'b1;
        h1_s3_share_src_c = 2'd1;
      end else if (h0_s3_avail_v && (head1.s3_tag == head.s3_tag) && (head1.s3_gen == head.s3_gen)) begin
        h1_s3_share_c     = 1'b1;
        h1_s3_share_src_c = 2'd2;
      end
    end

    begin
      logic [DSP_BANKS-1:0] h1_b0_v, h1_b1_v;
      h1_b0_v = '0;
      h1_b1_v = '0;
      if (s1_present)  h1_b0_v[bank_of_src[0]] = 1'b1;
      if (s2_present)  h1_b0_v[bank_of_src[1]] = 1'b1;
      if (s3_present)  h1_b0_v[bank_of_src[2]] = 1'b1;
      if (s2_present2) h1_b1_v[bank_of_src[1]] = 1'b1;
      if (s3_present2) h1_b1_v[bank_of_src[2]] = 1'b1;

      h1_rd1    = 1'b0;
      h1_rd1_p1 = 1'b0;
      if (h1_need_s1 && !h1_s1_wu_hit_c && !h1_s1_not_wr_c && !h1_s1_share_c) begin
        if (!h1_b0_v[bank_of_src1[0]]) begin
          h1_rd1                   = 1'b1;
          h1_rd1_p1                = 1'b0;
          h1_b0_v[bank_of_src1[0]] = 1'b1;
        end else if (DUAL_PRF_RD && fast_disp_en_i && !h1_b1_v[bank_of_src1[0]]) begin
          h1_rd1                   = 1'b1;
          h1_rd1_p1                = 1'b1;
          h1_b1_v[bank_of_src1[0]] = 1'b1;
        end
      end

      h1_s2_same_s1_c = fast_disp_en_i && h1_need_s2 && !h1_s2_wu_hit_c && !h1_s2_not_wr_c &&
                        !h1_s2_share_c && h1_rd1 &&
                        (head1.s2_tag == head1.s1_tag) && (head1.s2_gen == head1.s1_gen);
      h1_rd2    = 1'b0;
      h1_rd2_p1 = 1'b0;
      if (h1_need_s2 && !h1_s2_wu_hit_c && !h1_s2_not_wr_c && !h1_s2_share_c && !h1_s2_same_s1_c) begin
        if (!h1_b0_v[bank_of_src1[1]]) begin
          h1_rd2                   = 1'b1;
          h1_rd2_p1                = 1'b0;
          h1_b0_v[bank_of_src1[1]] = 1'b1;
        end else if (DUAL_PRF_RD && fast_disp_en_i && !h1_b1_v[bank_of_src1[1]]) begin
          h1_rd2                   = 1'b1;
          h1_rd2_p1                = 1'b1;
          h1_b1_v[bank_of_src1[1]] = 1'b1;
        end
      end

      h1_s3_same_s1_c = fast_disp_en_i && h1_need_s3 && !h1_s3_wu_hit_c && !h1_s3_not_wr_c &&
                        !h1_s3_share_c && h1_rd1 &&
                        (head1.s3_tag == head1.s1_tag) && (head1.s3_gen == head1.s1_gen);
      h1_s3_same_s2_c = fast_disp_en_i && h1_need_s3 && !h1_s3_wu_hit_c && !h1_s3_not_wr_c &&
                        !h1_s3_share_c && !h1_s3_same_s1_c && h1_rd2 &&
                        (head1.s3_tag == head1.s2_tag) && (head1.s3_gen == head1.s2_gen);
      h1_rd3    = 1'b0;
      h1_rd3_p1 = 1'b0;
      if (h1_need_s3 && !h1_s3_wu_hit_c && !h1_s3_not_wr_c && !h1_s3_share_c &&
          !h1_s3_same_s1_c && !h1_s3_same_s2_c) begin
        if (!h1_b0_v[bank_of_src1[2]]) begin
          h1_rd3                   = 1'b1;
          h1_rd3_p1                = 1'b0;
          h1_b0_v[bank_of_src1[2]] = 1'b1;
        end else if (DUAL_PRF_RD && fast_disp_en_i && !h1_b1_v[bank_of_src1[2]]) begin
          h1_rd3                   = 1'b1;
          h1_rd3_p1                = 1'b1;
          h1_b1_v[bank_of_src1[2]] = 1'b1;
        end
      end
    end
`ifdef MOSAIC_DISPATCH_MUTANT_H1_ALWAYS_NOTREADY
    // DIAGNOSTIC: lane 1 is always inserted not-ready with no value, so the
    // issue queue must fill both operands from its own wakeup. If the failure
    // disappears, the best-effort value/ready read is the defect; if it stays,
    // the defect is structural.
    h1_s1_ok = head1_valid;
    h1_s2_ok = head1_valid;
    h1_s3_ok = head1_valid;
`else
    h1_s1_ok = head1.s1_x0 || head1.s1_const || h1_s1_wu_hit_c || h1_s1_not_wr_c ||
               h1_s1_share_c || h1_rd1;
    h1_s2_ok = head1.s2_x0 || head1.s2_const || h1_s2_wu_hit_c || h1_s2_not_wr_c ||
               h1_s2_share_c || h1_s2_same_s1_c || h1_rd2;
    h1_s3_ok = !head1.meta.uses_rs3 || head1.s3_x0 || head1.s3_const ||
               h1_s3_wu_hit_c || h1_s3_not_wr_c || h1_s3_share_c ||
               h1_s3_same_s1_c || h1_s3_same_s2_c || h1_rd3;
`endif
  end

  always_comb begin
    logic h0_s1_ok_v, h0_s2_ok_v, h0_s3_ok_v;
    logic h1_s2_use_p1_v, h1_s3_use_p1_v;

    h0_s1_ok_v = operand_held_q[0] || (s1_present && !s1_bad);
    h0_s2_ok_v = operand_held_q[1] || s2_rc_hit || ((s2_present || s2_present2) && !s2_bad);
    h0_s3_ok_v = operand_held_q[2] || s3_rc_hit || ((s3_present || s3_present2) && !s3_bad);

    h1_s1_share_rdy_c = (h1_s1_share_src_c == 2'd0) ? h0_s1_ok_v
                        : ((h1_s1_share_src_c == 2'd1) ? h0_s2_ok_v : h0_s3_ok_v);
    h1_s1_share_val_c = (h1_s1_share_src_c == 2'd0) ? s1_val_sel
                        : ((h1_s1_share_src_c == 2'd1) ? s2_val_sel : s3_val_sel);

    h1_s2_share_rdy_c = (h1_s2_share_src_c == 2'd0) ? h0_s1_ok_v
                        : ((h1_s2_share_src_c == 2'd1) ? h0_s2_ok_v : h0_s3_ok_v);
    h1_s2_share_val_c = (h1_s2_share_src_c == 2'd0) ? s1_val_sel
                        : ((h1_s2_share_src_c == 2'd1) ? s2_val_sel : s3_val_sel);

    h1_s3_share_rdy_c = (h1_s3_share_src_c == 2'd0) ? h0_s1_ok_v
                        : ((h1_s3_share_src_c == 2'd1) ? h0_s2_ok_v : h0_s3_ok_v);
    h1_s3_share_val_c = (h1_s3_share_src_c == 2'd0) ? s1_val_sel
                        : ((h1_s3_share_src_c == 2'd1) ? s2_val_sel : s3_val_sel);

    h1_s2_use_p1_v = h1_s2_same_s1_c ? h1_rd1_p1 : h1_rd2_p1;
    h1_s3_use_p1_v = h1_s3_same_s1_c ? h1_rd1_p1
                   : (h1_s3_same_s2_c ? h1_rd2_p1 : h1_rd3_p1);

`ifdef MOSAIC_DISPATCH_MUTANT_H1_ALWAYS_NOTREADY
    h1_s1_rdy = 1'b0;
    h1_s2_rdy = 1'b0;
    h1_s1_val = {DSP_XLEN{1'b0}};
    h1_s2_val = {DSP_XLEN{1'b0}};
    h1_s3_rdy = 1'b0;
    h1_s3_val = '0;
`else
    h1_s1_rdy = head1.s1_x0 || head1.s1_const || h1_s1_wu_hit_c ||
                (h1_s1_share_c && h1_s1_share_rdy_c) ||
                (h1_rd1 && (h1_rd1_p1
                            ? (prf_rsp2_valid[bank_of_src1[0]] &&
                               !prf_rsp2_gen_mismatch[bank_of_src1[0]] &&
                               !prf_rsp2_never_written[bank_of_src1[0]])
                            : (prf_rsp_valid[bank_of_src1[0]] &&
                               !prf_rsp_gen_mismatch[bank_of_src1[0]] &&
                               !prf_rsp_never_written[bank_of_src1[0]])));
    h1_s2_rdy = head1.s2_x0 || head1.s2_const || h1_s2_wu_hit_c ||
                (h1_s2_share_c && h1_s2_share_rdy_c) ||
                ((h1_rd2 || h1_s2_same_s1_c) &&
                 (h1_s2_use_p1_v
                  ? (prf_rsp2_valid[bank_of_src1[1]] &&
                     !prf_rsp2_gen_mismatch[bank_of_src1[1]] &&
                     !prf_rsp2_never_written[bank_of_src1[1]])
                  : (prf_rsp_valid[bank_of_src1[1]] &&
                     !prf_rsp_gen_mismatch[bank_of_src1[1]] &&
                     !prf_rsp_never_written[bank_of_src1[1]])));
    h1_s1_val = head1.s1_const ? head1.s1_cval
                : (head1.s1_x0 ? {DSP_XLEN{1'b0}}
                : (h1_s1_wu_hit_c ? h1_s1_wu_val_c
                : (h1_s1_share_c ? h1_s1_share_val_c
                : (h1_rd1_p1 ? prf_rsp2_data[bank_of_src1[0]*DSP_XLEN +: DSP_XLEN]
                             : prf_rsp_data[bank_of_src1[0]*DSP_XLEN +: DSP_XLEN]))));
    h1_s2_val = head1.s2_const ? head1.s2_cval
                : (head1.s2_x0 ? {DSP_XLEN{1'b0}}
                : (h1_s2_wu_hit_c ? h1_s2_wu_val_c
                : (h1_s2_share_c ? h1_s2_share_val_c
                : (h1_s2_use_p1_v ? prf_rsp2_data[bank_of_src1[1]*DSP_XLEN +: DSP_XLEN]
                                  : prf_rsp_data[bank_of_src1[1]*DSP_XLEN +: DSP_XLEN]))));
    h1_s3_rdy = !head1.meta.uses_rs3 || head1.s3_x0 || head1.s3_const ||
                h1_s3_wu_hit_c || (h1_s3_share_c && h1_s3_share_rdy_c) ||
                ((h1_rd3 || h1_s3_same_s1_c || h1_s3_same_s2_c) &&
                 (h1_s3_use_p1_v
                  ? (prf_rsp2_valid[bank_of_src1[2]] &&
                     !prf_rsp2_gen_mismatch[bank_of_src1[2]] &&
                     !prf_rsp2_never_written[bank_of_src1[2]])
                  : (prf_rsp_valid[bank_of_src1[2]] &&
                     !prf_rsp_gen_mismatch[bank_of_src1[2]] &&
                     !prf_rsp_never_written[bank_of_src1[2]])));
    h1_s3_val = (!head1.meta.uses_rs3 || head1.s3_x0 || head1.s3_const) ? '0
                : (h1_s3_wu_hit_c ? h1_s3_wu_val_c
                : (h1_s3_share_c ? h1_s3_share_val_c
                : (h1_s3_use_p1_v ? prf_rsp2_data[bank_of_src1[2]*DSP_XLEN +: DSP_XLEN]
                                  : prf_rsp_data[bank_of_src1[2]*DSP_XLEN +: DSP_XLEN])));
`endif
  end

  assign head1_is_mem = (head1.meta.class_ == mosaic_uop_pkg::UOP_LOAD) ||
                        (head1.meta.class_ == mosaic_uop_pkg::UOP_STORE);
  assign head1_is_sys = head1.sys || head1.vec;
`ifdef MOSAIC_DISPATCH_MUTANT_H1_NO_CTRL
  assign head1_is_ctrl = (head1.meta.class_ == mosaic_uop_pkg::UOP_BRANCH);
`endif
  logic mut_no_pair_c;
`ifdef MOSAIC_DISPATCH_MUTANT_NO_INSERT
  // CONTROL: remove the second physical insert; wide allocation stays.
  assign mut_no_pair_c = 1'b1;
`elsif MOSAIC_DISPATCH_MUTANT_NO_PAIR
  // CONTROL: collapse all allocation groups to one and disable second insert.
  assign mut_no_pair_c = 1'b1;
`else
  assign mut_no_pair_c = 1'b0;
`endif

  logic [DSP_CLS_W-1:0] h1_cluster_eff;
  always_comb begin
    logic                 picked_v;
    logic                 h1_s1_loc_v, h1_s2_loc_v, h1_prod_v;
    logic [DSP_CLS_W-1:0] h1_prod_c, h1_pref_c, cand_c, sh1_pref_v, sh1_alt_v;
    picked_v       = 1'b0;
    cand_c         = '0;
    sh1_pref_v     = '0;
    sh1_alt_v      = '0;
    h1_cluster_eff = head1.cluster;
    h1_uses_ins1   = 1'b0;
`ifndef MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER
    h1_s1_loc_v    = !head1.s1_x0 && !head1.s1_const && tag_cluster_valid_q[head1.s1_tag];
    h1_s2_loc_v    = !head1.s2_x0 && !head1.s2_const && tag_cluster_valid_q[head1.s2_tag];
    h1_prod_v      = h1_s1_loc_v || h1_s2_loc_v;
    h1_prod_c      = h1_s1_loc_v ? tag_cluster_q[head1.s1_tag] : tag_cluster_q[head1.s2_tag];
    h1_pref_c      = ((DSP_CLUSTERS >= 3) && h1_prod_v &&
                      (c_count_i[h1_prod_c] <= (c_count_i[head1.cluster] + 32'd2)))
                   ? h1_prod_c : head1.cluster;
    if (fast_disp_en_i && (DSP_CLUSTERS >= 2) &&
        ((head1.meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
         (head1.meta.class_ == mosaic_uop_pkg::UOP_BRANCH))) begin
      if ((DSP_EXTRA_ISS > 0) && (DSP_CLUSTERS >= 3) && !mut_no_pair_c) begin
        if ((!head_goes_clu || (h1_pref_c != fab_cluster_eff)) && c_ins_ready[h1_pref_c]) begin
          h1_cluster_eff = h1_pref_c;
        end else if (DSP_DUAL_CLU_INS && head_goes_clu && (h1_pref_c == fab_cluster_eff) &&
                     (c_count_i[h1_pref_c] <= 32'd2) && c_ins1_ready[h1_pref_c]) begin
          h1_cluster_eff = h1_pref_c;
          h1_uses_ins1   = 1'b1;
        end else if ((head_goes_clu && (head1.cluster == fab_cluster_eff)) || !c_ins_ready[head1.cluster]) begin
          picked_v = 1'b0;
          for (int unsigned off = 1; off < DSP_CLUSTERS; off++) begin
            cand_c = DSP_CLS_W'((32'(head1.cluster) + off) % 32'(DSP_CLUSTERS));
            if (!picked_v && (!head_goes_clu || (cand_c != fab_cluster_eff)) && c_ins_ready[cand_c]) begin
              h1_cluster_eff = cand_c;
              picked_v = 1'b1;
            end
          end
          if (!picked_v && DSP_DUAL_CLU_INS) begin
            for (int unsigned off = 0; off < DSP_CLUSTERS; off++) begin
              cand_c = DSP_CLS_W'((32'(head1.cluster) + off) % 32'(DSP_CLUSTERS));
              if (!picked_v && (!head_goes_clu || (cand_c == fab_cluster_eff)) && c_ins1_ready[cand_c]) begin
                h1_cluster_eff = cand_c;
                h1_uses_ins1   = 1'b1;
                picked_v       = 1'b1;
              end
            end
          end
        end
      end else if (head_goes_clu && (head1.cluster == fab_cluster_eff)) begin
        cand_c = (fab_cluster_eff == {DSP_CLS_W{1'b0}})
               ? DSP_CLS_W'(1) : {DSP_CLS_W{1'b0}};
        if (!DSP_DUAL_CLU_INS || !fast_disp_en_i || mut_no_pair_c || c_ins_ready[cand_c]) begin
          h1_cluster_eff = cand_c;
        end else if (c_ins1_ready[head1.cluster]) begin
          h1_cluster_eff = head1.cluster;
          h1_uses_ins1   = 1'b1;
        end else begin
          h1_cluster_eff = cand_c;
        end
      end else if (DSP_DUAL_CLU_INS && fast_disp_en_i && !mut_no_pair_c &&
                   !c_ins_ready[head1.cluster] && head_goes_clu && c_ins1_ready[fab_cluster_eff]) begin
        h1_cluster_eff = fab_cluster_eff;
        h1_uses_ins1   = 1'b1;
      end
    end else if (DSP_DUAL_FPMD && fast_disp_en_i && (fab_sched_mode == 2'd0) && !mut_no_pair_c &&
                 ((head1.meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                  (head1.meta.class_ == mosaic_uop_pkg::UOP_FP))) begin
      sh1_pref_v = (head_goes_clu && (fab_cluster_eff == {DSP_CLS_W{1'b0}})) ? DSP_CLS1_SAFE
                 : ((head_goes_clu && (fab_cluster_eff == DSP_CLS1_SAFE)) ? {DSP_CLS_W{1'b0}}
                 : (fpmd_rr_q ? DSP_CLS1_SAFE : {DSP_CLS_W{1'b0}}));
      sh1_alt_v  = (sh1_pref_v == {DSP_CLS_W{1'b0}}) ? DSP_CLS1_SAFE : {DSP_CLS_W{1'b0}};
      if ((!head_goes_clu || (fab_cluster_eff != sh1_pref_v)) &&
          c_ins_ready[sh1_pref_v] && !((sh1_pref_v == DSP_CLS1_SAFE) && clu1_blocked)) begin
        h1_cluster_eff = sh1_pref_v;
        h1_uses_ins1   = 1'b0;
      end else if ((!head_goes_clu || (fab_cluster_eff != sh1_alt_v)) &&
                   c_ins_ready[sh1_alt_v] && !((sh1_alt_v == DSP_CLS1_SAFE) && clu1_blocked)) begin
        h1_cluster_eff = sh1_alt_v;
        h1_uses_ins1   = 1'b0;
      end else if (DSP_DUAL_CLU_INS && head_goes_clu && (fab_cluster_eff == sh1_pref_v) &&
                   c_ins1_ready[sh1_pref_v] && !((sh1_pref_v == DSP_CLS1_SAFE) && clu1_blocked)) begin
        h1_cluster_eff = sh1_pref_v;
        h1_uses_ins1   = 1'b1;
      end else if (DSP_DUAL_CLU_INS && head_goes_clu && (fab_cluster_eff == sh1_alt_v) &&
                   c_ins1_ready[sh1_alt_v] && !((sh1_alt_v == DSP_CLS1_SAFE) && clu1_blocked)) begin
        h1_cluster_eff = sh1_alt_v;
        h1_uses_ins1   = 1'b1;
      end
    end else if (DSP_DUAL_CLU_INS && fast_disp_en_i && !mut_no_pair_c &&
                 ((head1.meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                  (head1.meta.class_ == mosaic_uop_pkg::UOP_FP)) &&
                 head_goes_clu && (fab_cluster_eff == {DSP_CLS_W{1'b0}}) && c_ins1_ready[0]) begin
      h1_cluster_eff = {DSP_CLS_W{1'b0}};
      h1_uses_ins1   = 1'b1;
    end else if (DSP_DUAL_CLU_INS && (DSP_CLUSTERS == 1) && fast_disp_en_i && !mut_no_pair_c &&
                 head_goes_clu && c_ins1_ready[0]) begin
      h1_cluster_eff = {DSP_CLS_W{1'b0}};
      h1_uses_ins1   = 1'b1;
    end
`endif
  end
  assign ins_ready1   = (h1_uses_ins1 ? c_ins1_ready[h1_cluster_eff] : c_ins_ready[h1_cluster_eff]) &&
                        !((h1_cluster_eff == DSP_CLS1_SAFE) && clu1_blocked);
  // Lane 1 fires only when lane 0 fires in the same cycle (the queue pops in
  // order), it is a cluster macro, its two sources are known, its own cluster's
  // insert port is ready, and -- if lane 0 is taking a cluster port -- either a
  // different cluster is taken or dual-insert on slot 1 (`h1_uses_ins1`) is used.
`ifdef MOSAIC_DISPATCH_MUTANT_H1_NO_CTRL
  // DIAGNOSTIC: lane 1 must not be a control transfer.
  assign h1_ins_ok    = (fab_sched_mode == 2'd0) &&
                        head1_valid && !recovering && !pflush_valid_i && !head1_is_mem &&
                        !head1_is_sys && !head1_is_ctrl && h1_s1_ok && h1_s2_ok && h1_s3_ok &&
                        ins_ready1 &&
                        (!head_goes_clu || (fab_cluster_eff != h1_cluster_eff) || h1_uses_ins1);
`else
  assign h1_ins_ok    = (fab_sched_mode == 2'd0) &&
                        head1_valid && !recovering && !pflush_valid_i && !head1_is_mem &&
                        !head1_is_sys &&
                        (fast_disp_en_i || (head1.meta.class_ != mosaic_uop_pkg::UOP_BRANCH)) &&
                        h1_s1_ok && h1_s2_ok && h1_s3_ok && ins_ready1 &&
                        (!head_goes_clu || (fab_cluster_eff != h1_cluster_eff) || h1_uses_ins1);
`endif

  assign head1_is_store  = (head1.meta.class_ == mosaic_uop_pkg::UOP_STORE);
  assign head1_is_atomic = head1.meta.is_amo || head1.meta.is_lr || head1.meta.is_sc;
  assign head1_is_cbo    = head1.meta.mem_size[2];
  logic h1_early_st_s3_ok_c;
  assign h1_early_st_ok_c = DSP_DUAL_MEM && fast_disp_en_i && head1_is_store &&
                            !head1_is_atomic && !head1_is_cbo &&
                            !head1.meta.fus_st_uses_s3 &&
                            !head1.meta.fus_st_alu_data &&
                            !(head1.meta.fus_st_br && ((head1.meta.fus_br_s1_sel == 2'd2) || (head1.meta.fus_br_s2_sel == 2'd2))) &&
                            h1_s1_ok && h1_s1_rdy &&
                            h1_s2_ok && !h1_s2_rdy &&
                            !head1.s2_x0 && !head1.s2_const;
  assign h1_early_st_s3_ok_c = DSP_DUAL_MEM && fast_disp_en_i && head1_is_store &&
                               !head1_is_atomic && !head1_is_cbo &&
                               head1.meta.fus_st_uses_s3 &&
                               h1_s1_ok && h1_s1_rdy &&
                               h1_s2_ok && h1_s2_rdy &&
                               h1_s3_ok && !h1_s3_rdy &&
                               !head1.s3_x0 && !head1.s3_const;
  assign h1_mem_offer_c  = !mut_no_pair_c && fast_disp_en_i && (fab_sched_mode == 2'd0) &&
                           (agu_cnt_q == {DSP_AGU_CNT_W{1'b0}}) && !head_agu_enq_c &&
                           ins_ok_cluster && head1_valid && !recovering && !pflush_valid_i &&
                           head1_is_mem && !head1_is_sys &&
                           !head1_is_atomic && !head1_is_cbo &&
                           h1_s1_ok && h1_s1_rdy &&
                           ((!head1_is_store && (head1.meta.fus_shamt == 2'd0) && !head1.meta.fus_ld_br && !head1.meta.fus_ld_post_alu) ||
                            (h1_s2_ok && (h1_s2_rdy || h1_early_st_ok_c))) &&
                           (!(head1.meta.fus_st_uses_s3 || head1.meta.fus_st_post_alu || head1.meta.fus_st_br) ||
                            (h1_s3_ok && (h1_s3_rdy || h1_early_st_s3_ok_c)));
  assign h1_mem2_offer_c = DSP_DUAL_MEM && !mut_no_pair_c && fast_disp_en_i &&
                           (fab_sched_mode == 2'd0) &&
                           (agu_cnt_q == {DSP_AGU_CNT_W{1'b0}}) && !head_agu_enq_c &&
                           mem_ins_offer &&
                           !(head.meta.is_amo || head.meta.is_lr || head.meta.is_sc || head.meta.mem_size[2]) &&
                           head1_valid && !recovering && !pflush_valid_i &&
                           head1_is_mem && !head1_is_sys &&
                           !head1_is_atomic && !head1_is_cbo &&
                           !head1.meta.fus_ld_aux_wb &&
                           h1_s1_ok && h1_s1_rdy &&
                           ((!head1_is_store && (head1.meta.fus_shamt == 2'd0) && !head1.meta.fus_ld_br && !head1.meta.fus_ld_post_alu) ||
                            (h1_s2_ok && (h1_s2_rdy || h1_early_st_ok_c))) &&
                           (!(head1.meta.fus_st_uses_s3 || head1.meta.fus_st_post_alu || head1.meta.fus_st_br) ||
                            (h1_s3_ok && (h1_s3_rdy || h1_early_st_s3_ok_c)));
  assign h1_agu_enq_c    = agu_en_c && head1_valid && !recovering && !pflush_valid_i &&
                           head1_is_mem && !head1_is_sys && !head1_is_atomic && !head1_is_cbo &&
                           h1_s1_ok && h1_s2_ok && h1_s3_ok &&
                           !(h1_mem_offer_c || h1_mem2_offer_c) &&
                           ((int'(agu_cnt_q) + int'(head_agu_enq_c)) < int'(DSP_AGU_N));
  assign head1_fire      = mut_no_pair_c ? 1'b0 :
                           (head_fire && (h1_ins_ok || (h1_mem_offer_c && mem_ins_ready) ||
                                          (h1_mem2_offer_c && mem_ins2_ready) || h1_agu_enq_c));

  // --------------------------------------------------------------------------
  // Extra N-wide issue-insert slots (slots 2 .. DSP_MAX_ISSUE-1)
  // --------------------------------------------------------------------------
  generate
    if (DSP_EXTRA_ISS > 0) begin : g_extra_iss
      logic [DSP_EX_SLOT_N-1:0]  hx_valid;
      logic [DSP_EX_SLOT_N-1:0]  hx_wu_hit1, hx_wu_hit2, hx_wu_hit3;
      logic [DSP_XLEN-1:0]       hx_wu_val1 [0:DSP_EX_SLOT_N-1];
      logic [DSP_XLEN-1:0]       hx_wu_val2 [0:DSP_EX_SLOT_N-1];
      logic [DSP_XLEN-1:0]       hx_wu_val3 [0:DSP_EX_SLOT_N-1];
      logic [DSP_EX_SLOT_N-1:0]  hx_sh1, hx_sh2, hx_sh3;
      logic [3:0]                hx_sh1_slot [0:DSP_EX_SLOT_N-1];
      logic [1:0]                hx_sh1_src  [0:DSP_EX_SLOT_N-1];
      logic [3:0]                hx_sh2_slot [0:DSP_EX_SLOT_N-1];
      logic [1:0]                hx_sh2_src  [0:DSP_EX_SLOT_N-1];
      logic [3:0]                hx_sh3_slot [0:DSP_EX_SLOT_N-1];
      logic [1:0]                hx_sh3_src  [0:DSP_EX_SLOT_N-1];
      logic [DSP_EX_SLOT_N-1:0]  hx_s1_ok, hx_s2_ok, hx_s3_ok;

      // Phase A: pre-PRF-response operand & bank reservation (acyclic from prf_rsp_*).
      always_comb begin
        logic [DSP_BANKS-1:0]      bank_used0_v, bank_used1_v;
        logic                      s0_av [0:2];
        disp_ent_t                 ent_v;
        logic                      ev_v;
        logic                      need_v, w_hit_v, wu_v, sh_v, nwr_v;
        logic [DSP_TAG_W-1:0]      t_v;
        logic [DSP_IGEN_W-1:0]     g_v;
        logic [DSP_XLEN-1:0]       d_v;
        logic [3:0]                sh_sl_v;
        logic [1:0]                sh_sr_v;
        logic [DSP_BANK_IDX_W-1:0] b_v;
        disp_ent_t                 ent_arr_v [0:DSP_EX_SLOT_N-1];
        logic [DSP_EX_SLOT_N-1:0]  rd1_v, rd2_v, rd3_v;
        logic [DSP_EX_SLOT_N-1:0]  nwr1_v, nwr2_v, nwr3_v;
        logic [DSP_EX_SLOT_N-1:0]  n1_v, n2_v, n3_v;
        logic [DSP_EX_SLOT_N-1:0]  wh1_v, wh2_v, wh3_v;
        logic [DSP_EX_SLOT_N-1:0]  sh1_v, sh2_v, sh3_v;
        logic [DSP_BANK_IDX_W-1:0] b1_v [0:DSP_EX_SLOT_N-1];
        logic [DSP_BANK_IDX_W-1:0] b2_v [0:DSP_EX_SLOT_N-1];
        logic [DSP_BANK_IDX_W-1:0] b3_v [0:DSP_EX_SLOT_N-1];

        ent_v   = '0; ev_v    = 1'b0; need_v  = 1'b0; w_hit_v = 1'b0;
        wu_v    = 1'b0; sh_v  = 1'b0; nwr_v   = 1'b0; t_v     = '0;   g_v = '0;
        d_v     = '0; sh_sl_v = 4'd0; sh_sr_v = 2'd0; b_v     = '0;
        rd1_v   = '0; rd2_v   = '0;   rd3_v   = '0;
        nwr1_v  = '0; nwr2_v  = '0;   nwr3_v  = '0;
        n1_v    = '0; n2_v    = '0;   n3_v    = '0;
        wh1_v   = '0; wh2_v   = '0;   wh3_v   = '0;
        sh1_v   = '0; sh2_v   = '0;   sh3_v   = '0;
        for (int unsigned i = 0; i < DSP_EX_SLOT_N; i++) begin
          ent_arr_v[i] = '0; b1_v[i] = '0; b2_v[i] = '0; b3_v[i] = '0;
        end

        bank_used0_v = '0;
        bank_used1_v = '0;
        if (s1_present)  bank_used0_v[bank_of_src[0]]  = 1'b1;
        if (s2_present)  bank_used0_v[bank_of_src[1]]  = 1'b1;
        if (s3_present)  bank_used0_v[bank_of_src[2]]  = 1'b1;
        if (s2_present2) bank_used1_v[bank_of_src[1]]  = 1'b1;
        if (s3_present2) bank_used1_v[bank_of_src[2]]  = 1'b1;
        if (h1_rd1) begin
          if (h1_rd1_p1) bank_used1_v[bank_of_src1[0]] = 1'b1;
          else           bank_used0_v[bank_of_src1[0]] = 1'b1;
        end
        if (h1_rd2) begin
          if (h1_rd2_p1) bank_used1_v[bank_of_src1[1]] = 1'b1;
          else           bank_used0_v[bank_of_src1[1]] = 1'b1;
        end
        if (h1_rd3) begin
          if (h1_rd3_p1) bank_used1_v[bank_of_src1[2]] = 1'b1;
          else           bank_used0_v[bank_of_src1[2]] = 1'b1;
        end

        s0_av[0] = head_valid && !head.s1_x0 && !head.s1_const && (operand_held_q[0] || s1_present);
        s0_av[1] = head_valid && !head.s2_x0 && !head.s2_const && (operand_held_q[1] || s2_rc_hit || s2_present || s2_present2);
        s0_av[2] = head_valid && head.meta.uses_rs3 && !head.s3_x0 && !head.s3_const &&
                   (operand_held_q[2] || s3_rc_hit || s3_present || s3_present2);

        for (int unsigned e = 0; e < DSP_EXTRA_ISS; e++) begin
          ent_v         = q_mem[e + 2];
          ent_arr_v[e]  = ent_v;
          hx_ent[e]     = ent_v;
          ev_v          = (int'(q_cnt) > int'(e + 2)) && fast_disp_en_i &&
                          (fab_sched_mode == 2'd0) && !recovering && !pflush_valid_i && !mut_no_pair_c;
          hx_valid[e]   = ev_v;
          hx_is_mem[e]  = (ent_v.meta.class_ == mosaic_uop_pkg::UOP_LOAD) ||
                          (ent_v.meta.class_ == mosaic_uop_pkg::UOP_STORE);
          hx_is_store[e]= (ent_v.meta.class_ == mosaic_uop_pkg::UOP_STORE);

          n1_v[e] = ev_v && !ent_v.s1_x0 && !ent_v.s1_const;
          n2_v[e] = ev_v && !ent_v.s2_x0 && !ent_v.s2_const;
          n3_v[e] = ev_v && ent_v.meta.uses_rs3 && !ent_v.s3_x0 && !ent_v.s3_const;

          b1_v[e] = DSP_BANK_IDX_W'(32'(ent_v.s1_tag) % 32'(DSP_BANKS));
          b2_v[e] = DSP_BANK_IDX_W'(32'(ent_v.s2_tag) % 32'(DSP_BANKS));
          b3_v[e] = DSP_BANK_IDX_W'(32'(ent_v.s3_tag) % 32'(DSP_BANKS));
          hx_bank1[e] = b1_v[e];
          hx_bank2[e] = b2_v[e];
          hx_bank3[e] = b3_v[e];

          // Wakeup matching (wu0..wu4 + wux) for sources 1, 2, 3.
          wh1_v[e] = 1'b0; hx_wu_hit1[e] = 1'b0; hx_wu_val1[e] = '0;
          wh2_v[e] = 1'b0; hx_wu_hit2[e] = 1'b0; hx_wu_val2[e] = '0;
          wh3_v[e] = 1'b0; hx_wu_hit3[e] = 1'b0; hx_wu_val3[e] = '0;
          if (ev_v) begin
            for (int unsigned sc = 0; sc < 3; sc++) begin
              need_v  = (sc == 0) ? n1_v[e] : ((sc == 1) ? n2_v[e] : n3_v[e]);
              t_v     = (sc == 0) ? ent_v.s1_tag : ((sc == 1) ? ent_v.s2_tag : ent_v.s3_tag);
              g_v     = (sc == 0) ? ent_v.s1_gen : ((sc == 1) ? ent_v.s2_gen : ent_v.s3_gen);
              w_hit_v = 1'b0;
              d_v     = '0;
              if (need_v) begin
                if (wu0_valid_i && (t_v == wu0_tag_i) && (g_v == wu0_gen_i)) begin
                  w_hit_v = 1'b1; d_v = wu0_val_i;
                end else if (wu1_valid_i && (t_v == wu1_tag_i) && (g_v == wu1_gen_i)) begin
                  w_hit_v = 1'b1; d_v = wu1_val_i;
                end else if (wu2_valid_i && (t_v == wu2_tag_i) && (g_v == wu2_gen_i)) begin
                  w_hit_v = 1'b1; d_v = wu2_val_i;
                end else if (wu3_valid_i && (t_v == wu3_tag_i) && (g_v == wu3_gen_i)) begin
                  w_hit_v = 1'b1; d_v = wu3_val_i;
                end else if (wu4_valid_i && (t_v == wu4_tag_i) && (g_v == wu4_gen_i)) begin
                  w_hit_v = 1'b1; d_v = wu4_val_i;
                end else if (EXTRA_WU > 0) begin
                  for (int unsigned w = 0; w < EXTRA_WU; w++) begin
                    if (!w_hit_v && wux_valid_i[w] &&
                        (t_v == wux_tag_i[w*DSP_TAG_W +: DSP_TAG_W]) &&
                        (g_v == wux_gen_i[w*DSP_IGEN_W +: DSP_IGEN_W])) begin
                      w_hit_v = 1'b1; d_v = wux_val_i[w*DSP_XLEN +: DSP_XLEN];
                    end
                  end
                end
              end
              if (sc == 0) begin wh1_v[e] = w_hit_v; hx_wu_hit1[e] = w_hit_v; hx_wu_val1[e] = d_v; end
              else if (sc == 1) begin wh2_v[e] = w_hit_v; hx_wu_hit2[e] = w_hit_v; hx_wu_val2[e] = d_v; end
              else begin wh3_v[e] = w_hit_v; hx_wu_hit3[e] = w_hit_v; hx_wu_val3[e] = d_v; end
            end
          end

          // Operand sharing & greedy 1R/2R bank claim for sources 1, 2, 3.
          rd1_v[e] = 1'b0; rd2_v[e] = 1'b0; rd3_v[e] = 1'b0;
          nwr1_v[e]= 1'b0; nwr2_v[e]= 1'b0; nwr3_v[e]= 1'b0;
          sh1_v[e] = 1'b0; sh2_v[e] = 1'b0; sh3_v[e] = 1'b0;
          hx_rd1[e]    = 1'b0; hx_rd2[e]    = 1'b0; hx_rd3[e]    = 1'b0;
          hx_rd1_p1[e] = 1'b0; hx_rd2_p1[e] = 1'b0; hx_rd3_p1[e] = 1'b0;
          hx_sh1[e] = 1'b0; hx_sh1_slot[e] = 4'd0; hx_sh1_src[e] = 2'd0;
          hx_sh2[e] = 1'b0; hx_sh2_slot[e] = 4'd0; hx_sh2_src[e] = 2'd0;
          hx_sh3[e] = 1'b0; hx_sh3_slot[e] = 4'd0; hx_sh3_src[e] = 2'd0;

          for (int unsigned sc = 0; sc < 3; sc++) begin
            need_v  = (sc == 0) ? n1_v[e]  : ((sc == 1) ? n2_v[e]  : n3_v[e]);
            wu_v    = (sc == 0) ? wh1_v[e] : ((sc == 1) ? wh2_v[e] : wh3_v[e]);
            t_v     = (sc == 0) ? ent_v.s1_tag : ((sc == 1) ? ent_v.s2_tag : ent_v.s3_tag);
            g_v     = (sc == 0) ? ent_v.s1_gen : ((sc == 1) ? ent_v.s2_gen : ent_v.s3_gen);
            b_v     = (sc == 0) ? b1_v[e]  : ((sc == 1) ? b2_v[e]  : b3_v[e]);
            sh_v    = 1'b0;
            sh_sl_v = 4'd0;
            sh_sr_v = 2'd0;
            nwr_v   = ((3 * (e + 1) + sc) < EXTRA_RQ) && fast_disp_en_i &&
                      !rqx_written_i[3*(e+1)+sc];

            if (need_v && !wu_v) begin
              if (nwr_v) begin
                if (sc == 0)      nwr1_v[e] = 1'b1;
                else if (sc == 1) nwr2_v[e] = 1'b1;
                else              nwr3_v[e] = 1'b1;
              end else begin
                if (s0_av[0] && (t_v == head.s1_tag) && (g_v == head.s1_gen)) begin
                  sh_v = 1'b1; sh_sl_v = 4'd0; sh_sr_v = 2'd0;
                end else if (s0_av[1] && (t_v == head.s2_tag) && (g_v == head.s2_gen)) begin
                  sh_v = 1'b1; sh_sl_v = 4'd0; sh_sr_v = 2'd1;
                end else if (s0_av[2] && (t_v == head.s3_tag) && (g_v == head.s3_gen)) begin
                  sh_v = 1'b1; sh_sl_v = 4'd0; sh_sr_v = 2'd2;
                end else if (h1_rd1 && (t_v == head1.s1_tag) && (g_v == head1.s1_gen)) begin
                  sh_v = 1'b1; sh_sl_v = 4'd1; sh_sr_v = 2'd0;
                end else if (h1_rd2 && (t_v == head1.s2_tag) && (g_v == head1.s2_gen)) begin
                  sh_v = 1'b1; sh_sl_v = 4'd1; sh_sr_v = 2'd1;
                end else if (h1_rd3 && (t_v == head1.s3_tag) && (g_v == head1.s3_gen)) begin
                  sh_v = 1'b1; sh_sl_v = 4'd1; sh_sr_v = 2'd2;
                end else begin
                  for (int unsigned p = 0; p < e; p++) begin
                    if (!sh_v && rd1_v[p] && (t_v == ent_arr_v[p].s1_tag) && (g_v == ent_arr_v[p].s1_gen)) begin
                      sh_v = 1'b1; sh_sl_v = 4'(p + 2); sh_sr_v = 2'd0;
                    end else if (!sh_v && rd2_v[p] && (t_v == ent_arr_v[p].s2_tag) && (g_v == ent_arr_v[p].s2_gen)) begin
                      sh_v = 1'b1; sh_sl_v = 4'(p + 2); sh_sr_v = 2'd1;
                    end else if (!sh_v && rd3_v[p] && (t_v == ent_arr_v[p].s3_tag) && (g_v == ent_arr_v[p].s3_gen)) begin
                      sh_v = 1'b1; sh_sl_v = 4'(p + 2); sh_sr_v = 2'd2;
                    end
                  end
                  if (!sh_v && (sc > 0) && rd1_v[e] && (t_v == ent_v.s1_tag) && (g_v == ent_v.s1_gen)) begin
                    sh_v = 1'b1; sh_sl_v = 4'(e + 2); sh_sr_v = 2'd0;
                  end else if (!sh_v && (sc > 1) && rd2_v[e] && (t_v == ent_v.s2_tag) && (g_v == ent_v.s2_gen)) begin
                    sh_v = 1'b1; sh_sl_v = 4'(e + 2); sh_sr_v = 2'd1;
                  end
                end

                if (sh_v) begin
                  if (sc == 0) begin sh1_v[e] = 1'b1; hx_sh1[e] = 1'b1; hx_sh1_slot[e] = sh_sl_v; hx_sh1_src[e] = sh_sr_v; end
                  else if (sc == 1) begin sh2_v[e] = 1'b1; hx_sh2[e] = 1'b1; hx_sh2_slot[e] = sh_sl_v; hx_sh2_src[e] = sh_sr_v; end
                  else begin sh3_v[e] = 1'b1; hx_sh3[e] = 1'b1; hx_sh3_slot[e] = sh_sl_v; hx_sh3_src[e] = sh_sr_v; end
                end else if (!bank_used0_v[b_v]) begin
                  bank_used0_v[b_v] = 1'b1;
                  if (sc == 0) begin rd1_v[e] = 1'b1; hx_rd1[e] = 1'b1; hx_rd1_p1[e] = 1'b0; end
                  else if (sc == 1) begin rd2_v[e] = 1'b1; hx_rd2[e] = 1'b1; hx_rd2_p1[e] = 1'b0; end
                  else begin rd3_v[e] = 1'b1; hx_rd3[e] = 1'b1; hx_rd3_p1[e] = 1'b0; end
                end else if (DUAL_PRF_RD && fast_disp_en_i && !bank_used1_v[b_v]) begin
                  bank_used1_v[b_v] = 1'b1;
                  if (sc == 0) begin rd1_v[e] = 1'b1; hx_rd1[e] = 1'b1; hx_rd1_p1[e] = 1'b1; end
                  else if (sc == 1) begin rd2_v[e] = 1'b1; hx_rd2[e] = 1'b1; hx_rd2_p1[e] = 1'b1; end
                  else begin rd3_v[e] = 1'b1; hx_rd3[e] = 1'b1; hx_rd3_p1[e] = 1'b1; end
                end
              end
            end
          end

          hx_s1_ok[e] = ent_v.s1_x0 || ent_v.s1_const || wh1_v[e] || nwr1_v[e] || sh1_v[e] || rd1_v[e];
          hx_s2_ok[e] = ent_v.s2_x0 || ent_v.s2_const || wh2_v[e] || nwr2_v[e] || sh2_v[e] || rd2_v[e];
          hx_s3_ok[e] = !ent_v.meta.uses_rs3 || ent_v.s3_x0 || ent_v.s3_const ||
                        wh3_v[e] || nwr3_v[e] || sh3_v[e] || rd3_v[e];
        end
      end

      // Phase B1: post-PRF-response operand readiness/values & pre-ready LSU offer.
      // Intentionally independent of mem_ins_ready / mem_ins2_ready / head_fire / head1_fire so
      // disp_mem_is_store -> disp_mem_ready stays strictly acyclic.
      always_comb begin
        logic [1:0]                clu_cnt_nomem_v [0:DSP_CLUSTERS-1];
        logic [1:0]                mem_cnt_v;
        logic                      mem0_serial_v;
        logic                      prefix_no_mem_v;
        logic                      agu_active_v;
        logic [DSP_AGU_CNT_W-1:0]  agu_occ_v;
        /* verilator lint_off UNUSEDSIGNAL */
        disp_ent_t                 ent_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic                      is_sys_v, is_atomic_v, is_cbo_v, is_shared_v;
        logic                      is_x0_v, is_co_v, use_v, wu_v, sh_v, rd_v, rd_p1_v, owner_p1_v;
        logic [3:0]                sh_sl_v;
        logic [1:0]                sh_sr_v;
        logic [DSP_XLEN-1:0]       cval_v, wval_v, res_val_v;
        logic [DSP_BANK_IDX_W-1:0] b_v, owner_b_v;
        logic [DSP_EX_IDX_W-1:0]   sh_idx_v;
        logic                      res_rdy_v;
        logic                      clu_found_v;
        logic [DSP_CLS_W-1:0]      clu_sel_v, cand_c, sh_pref_c, sh_alt_c;
        logic                      rdy1_v, rdy2_v, rdy3_v, e_early_st_v, e_early_st_s3_v;
        logic                      e_s1_loc_v, e_s2_loc_v, e_prod_v;
        logic [DSP_CLS_W-1:0]      e_prod_c, e_pref_c;

        ent_v = '0; is_sys_v = 1'b0; is_atomic_v = 1'b0; is_cbo_v = 1'b0; is_shared_v = 1'b0;
        is_x0_v = 1'b0; is_co_v = 1'b0; use_v = 1'b0; wu_v = 1'b0; sh_v = 1'b0; rd_v = 1'b0;
        rd_p1_v = 1'b0; owner_p1_v = 1'b0;
        sh_sl_v = 4'd0; sh_sr_v = 2'd0; cval_v = '0; wval_v = '0; res_val_v = '0;
        b_v = '0; owner_b_v = '0; sh_idx_v = '0; res_rdy_v = 1'b0;
        clu_found_v = 1'b0; clu_sel_v = '0; cand_c = '0; sh_pref_c = '0; sh_alt_c = '0;
        rdy1_v = 1'b0; rdy2_v = 1'b0; rdy3_v = 1'b0; e_early_st_v = 1'b0; e_early_st_s3_v = 1'b0;
        e_s1_loc_v = 1'b0; e_s2_loc_v = 1'b0; e_prod_v = 1'b0;
        e_prod_c = '0; e_pref_c = '0;

        for (int unsigned c = 0; c < DSP_CLUSTERS; c++) clu_cnt_nomem_v[c] = 2'd0;
        if (ins_ok_cluster) clu_cnt_nomem_v[fab_cluster_eff] = 2'd1;
        if ((ins_ok_cluster || mem_ins_offer || head_agu_enq_c) && h1_ins_ok && !mut_no_pair_c) begin
          clu_cnt_nomem_v[h1_cluster_eff] = clu_cnt_nomem_v[h1_cluster_eff] + 2'd1;
        end

        mem_cnt_v     = 2'd0;
        mem0_serial_v = 1'b0;
        if (mem_ins_offer) begin
          mem_cnt_v     = h1_mem2_offer_c ? 2'd2 : 2'd1;
          mem0_serial_v = head.meta.is_amo || head.meta.is_lr || head.meta.is_sc || head.meta.mem_size[2];
        end else if (h1_mem_offer_c) begin
          mem_cnt_v     = 2'd1;
          mem0_serial_v = 1'b0;
        end
        agu_active_v = (agu_cnt_q != {DSP_AGU_CNT_W{1'b0}}) || head_agu_enq_c || h1_agu_enq_c;
        agu_occ_v    = agu_cnt_q + DSP_AGU_CNT_W'(head_agu_enq_c) + DSP_AGU_CNT_W'(h1_agu_enq_c);
        prefix_no_mem_v = !mut_no_pair_c &&
                          (((ins_ok_cluster || head_agu_enq_c) && (h1_ins_ok || h1_mem_offer_c || h1_agu_enq_c)) ||
                           (mem_ins_offer && (h1_ins_ok || h1_mem2_offer_c || h1_agu_enq_c)));

        for (int unsigned e = 0; e < DSP_EXTRA_ISS; e++) begin
          ent_v       = hx_ent[e];
          is_sys_v    = ent_v.sys || ent_v.vec;
          is_atomic_v = ent_v.meta.is_amo || ent_v.meta.is_lr || ent_v.meta.is_sc;
          is_cbo_v    = ent_v.meta.mem_size[2];
          is_shared_v = (ent_v.meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                        (ent_v.meta.class_ == mosaic_uop_pkg::UOP_FP);
          rdy1_v = 1'b0;
          rdy2_v = 1'b0;
          rdy3_v = 1'b0;

          for (int unsigned sc = 0; sc < 3; sc++) begin
            if (sc == 0) begin
              use_v = 1'b1; is_x0_v = ent_v.s1_x0; is_co_v = ent_v.s1_const;
              cval_v = ent_v.s1_cval; wu_v = hx_wu_hit1[e]; wval_v = hx_wu_val1[e];
              sh_v = hx_sh1[e]; sh_sl_v = hx_sh1_slot[e]; sh_sr_v = hx_sh1_src[e];
              rd_v = hx_rd1[e]; rd_p1_v = hx_rd1_p1[e]; b_v = hx_bank1[e];
            end else if (sc == 1) begin
              use_v = 1'b1; is_x0_v = ent_v.s2_x0; is_co_v = ent_v.s2_const;
              cval_v = ent_v.s2_cval; wu_v = hx_wu_hit2[e]; wval_v = hx_wu_val2[e];
              sh_v = hx_sh2[e]; sh_sl_v = hx_sh2_slot[e]; sh_sr_v = hx_sh2_src[e];
              rd_v = hx_rd2[e]; rd_p1_v = hx_rd2_p1[e]; b_v = hx_bank2[e];
            end else begin
              use_v = ent_v.meta.uses_rs3; is_x0_v = ent_v.s3_x0; is_co_v = ent_v.s3_const;
              cval_v = '0; wu_v = hx_wu_hit3[e]; wval_v = hx_wu_val3[e];
              sh_v = hx_sh3[e]; sh_sl_v = hx_sh3_slot[e]; sh_sr_v = hx_sh3_src[e];
              rd_v = hx_rd3[e]; rd_p1_v = hx_rd3_p1[e]; b_v = hx_bank3[e];
            end

            if (!use_v || is_co_v || is_x0_v) begin
              res_rdy_v = 1'b1;
              res_val_v = !use_v ? {DSP_XLEN{1'b0}} : (is_co_v ? cval_v : {DSP_XLEN{1'b0}});
            end else if (wu_v) begin
              res_rdy_v = 1'b1;
              res_val_v = wval_v;
            end else if (sh_v) begin
              if (sh_sl_v == 4'd0) begin
                res_rdy_v = (sh_sr_v == 2'd0) ? (operand_held_q[0] || (s1_present && !s1_bad))
                          : ((sh_sr_v == 2'd1) ? (operand_held_q[1] || s2_rc_hit || ((s2_present || s2_present2) && !s2_bad))
                                               : (operand_held_q[2] || s3_rc_hit || ((s3_present || s3_present2) && !s3_bad)));
                res_val_v = (sh_sr_v == 2'd0) ? s1_val_sel : ((sh_sr_v == 2'd1) ? s2_val_sel : s3_val_sel);
              end else begin
                if (sh_sl_v == 4'd1) begin
                  owner_b_v  = (sh_sr_v == 2'd0) ? bank_of_src1[0]
                             : ((sh_sr_v == 2'd1) ? bank_of_src1[1] : bank_of_src1[2]);
                  owner_p1_v = (sh_sr_v == 2'd0) ? h1_rd1_p1
                             : ((sh_sr_v == 2'd1) ? h1_rd2_p1 : h1_rd3_p1);
                end else begin
                  sh_idx_v   = DSP_EX_IDX_W'(sh_sl_v - 4'd2);
                  owner_b_v  = (sh_sr_v == 2'd0) ? hx_bank1[sh_idx_v]
                             : ((sh_sr_v == 2'd1) ? hx_bank2[sh_idx_v] : hx_bank3[sh_idx_v]);
                  owner_p1_v = (sh_sr_v == 2'd0) ? hx_rd1_p1[sh_idx_v]
                             : ((sh_sr_v == 2'd1) ? hx_rd2_p1[sh_idx_v] : hx_rd3_p1[sh_idx_v]);
                end
                res_rdy_v = owner_p1_v
                          ? (prf_rsp2_valid[owner_b_v] &&
                             !prf_rsp2_gen_mismatch[owner_b_v] &&
                             !prf_rsp2_never_written[owner_b_v])
                          : (prf_rsp_valid[owner_b_v] &&
                             !prf_rsp_gen_mismatch[owner_b_v] &&
                             !prf_rsp_never_written[owner_b_v]);
                res_val_v = owner_p1_v
                          ? prf_rsp2_data[owner_b_v*DSP_XLEN +: DSP_XLEN]
                          : prf_rsp_data[owner_b_v*DSP_XLEN +: DSP_XLEN];
              end
            end else begin
              res_rdy_v = rd_v && (rd_p1_v
                                   ? (prf_rsp2_valid[b_v] &&
                                      !prf_rsp2_gen_mismatch[b_v] &&
                                      !prf_rsp2_never_written[b_v])
                                   : (prf_rsp_valid[b_v] &&
                                      !prf_rsp_gen_mismatch[b_v] &&
                                      !prf_rsp_never_written[b_v]));
              res_val_v = rd_p1_v
                        ? prf_rsp2_data[b_v*DSP_XLEN +: DSP_XLEN]
                        : prf_rsp_data[b_v*DSP_XLEN +: DSP_XLEN];
            end

            if (sc == 0) begin rdy1_v = res_rdy_v; hx_s1_rdy[e] = res_rdy_v; hx_s1_val[e] = res_val_v; end
            else if (sc == 1) begin rdy2_v = res_rdy_v; hx_s2_rdy[e] = res_rdy_v; hx_s2_val[e] = res_val_v; end
            else begin rdy3_v = res_rdy_v; hx_s3_rdy[e] = res_rdy_v; hx_s3_val[e] = res_val_v; end
          end

          hx_mem_offer[e]  = 1'b0;
          hx_mem2_offer[e] = 1'b0;
          hx_agu_enq[e]    = 1'b0;
          if (hx_valid[e] && !is_sys_v) begin
            if (!hx_is_mem[e]) begin
              clu_found_v = 1'b0;
              clu_sel_v   = ent_v.cluster;
              if (is_shared_v) begin
                if (DSP_DUAL_FPMD) begin
                  sh_pref_c = (fpmd_rr_q ^ ((e & 1) != 0)) ? DSP_CLS1_SAFE : {DSP_CLS_W{1'b0}};
                  sh_alt_c  = (fpmd_rr_q ^ ((e & 1) != 0)) ? {DSP_CLS_W{1'b0}} : DSP_CLS1_SAFE;
                  if ((clu_cnt_nomem_v[sh_pref_c] == 2'd0) && c_ins_ready[sh_pref_c] &&
                      !((sh_pref_c == DSP_CLS1_SAFE) && clu1_blocked)) begin
                    clu_found_v = 1'b1;
                    clu_sel_v   = sh_pref_c;
                  end else if ((clu_cnt_nomem_v[sh_alt_c] == 2'd0) && c_ins_ready[sh_alt_c] &&
                               !((sh_alt_c == DSP_CLS1_SAFE) && clu1_blocked)) begin
                    clu_found_v = 1'b1;
                    clu_sel_v   = sh_alt_c;
                  end else if (DSP_DUAL_CLU_INS && (clu_cnt_nomem_v[sh_pref_c] == 2'd1) &&
                               c_ins1_ready[sh_pref_c] && !((sh_pref_c == DSP_CLS1_SAFE) && clu1_blocked)) begin
                    clu_found_v = 1'b1;
                    clu_sel_v   = sh_pref_c;
                  end else if (DSP_DUAL_CLU_INS && (clu_cnt_nomem_v[sh_alt_c] == 2'd1) &&
                               c_ins1_ready[sh_alt_c] && !((sh_alt_c == DSP_CLS1_SAFE) && clu1_blocked)) begin
                    clu_found_v = 1'b1;
                    clu_sel_v   = sh_alt_c;
                  end
                end else begin
                  if ((clu_cnt_nomem_v[0] == 2'd0) && c_ins_ready[0]) begin
                    clu_found_v = 1'b1;
                    clu_sel_v   = {DSP_CLS_W{1'b0}};
                  end else if (DSP_DUAL_CLU_INS && (clu_cnt_nomem_v[0] == 2'd1) && c_ins1_ready[0]) begin
                    clu_found_v = 1'b1;
                    clu_sel_v   = {DSP_CLS_W{1'b0}};
                  end
                end
              end else if ((ent_v.meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
                           (ent_v.meta.class_ == mosaic_uop_pkg::UOP_BRANCH)) begin
                e_s1_loc_v = !ent_v.s1_x0 && !ent_v.s1_const && tag_cluster_valid_q[ent_v.s1_tag];
                e_s2_loc_v = !ent_v.s2_x0 && !ent_v.s2_const && tag_cluster_valid_q[ent_v.s2_tag];
                e_prod_v   = e_s1_loc_v || e_s2_loc_v;
                e_prod_c   = e_s1_loc_v ? tag_cluster_q[ent_v.s1_tag] : tag_cluster_q[ent_v.s2_tag];
                e_pref_c   = ((DSP_CLUSTERS >= 3) && e_prod_v &&
                              (c_count_i[e_prod_c] <= (c_count_i[ent_v.cluster] + 32'd2)))
                           ? e_prod_c : ent_v.cluster;
                if ((clu_cnt_nomem_v[e_pref_c] == 2'd0) && c_ins_ready[e_pref_c]) begin
                  clu_found_v = 1'b1;
                  clu_sel_v   = e_pref_c;
                end else if ((clu_cnt_nomem_v[ent_v.cluster] == 2'd0) && c_ins_ready[ent_v.cluster]) begin
                  clu_found_v = 1'b1;
                  clu_sel_v   = ent_v.cluster;
                end else begin
                  for (int unsigned off = 1; off < DSP_CLUSTERS; off++) begin
                    cand_c = DSP_CLS_W'((32'(ent_v.cluster) + off) % 32'(DSP_CLUSTERS));
                    if (!clu_found_v && (clu_cnt_nomem_v[cand_c] == 2'd0) && c_ins_ready[cand_c]) begin
                      clu_found_v = 1'b1;
                      clu_sel_v   = cand_c;
                    end
                  end
                end
                if (!clu_found_v && DSP_DUAL_CLU_INS) begin
                  if ((clu_cnt_nomem_v[e_pref_c] == 2'd1) && c_ins1_ready[e_pref_c]) begin
                    clu_found_v = 1'b1;
                    clu_sel_v   = e_pref_c;
                  end else if ((clu_cnt_nomem_v[ent_v.cluster] == 2'd1) && c_ins1_ready[ent_v.cluster]) begin
                    clu_found_v = 1'b1;
                    clu_sel_v   = ent_v.cluster;
                  end else begin
                    for (int unsigned off = 1; off < DSP_CLUSTERS; off++) begin
                      cand_c = DSP_CLS_W'((32'(ent_v.cluster) + off) % 32'(DSP_CLUSTERS));
                      if (!clu_found_v && (clu_cnt_nomem_v[cand_c] == 2'd1) && c_ins1_ready[cand_c]) begin
                        clu_found_v = 1'b1;
                        clu_sel_v   = cand_c;
                      end
                    end
                  end
                end
              end
              if (prefix_no_mem_v && hx_s1_ok[e] && hx_s2_ok[e] && hx_s3_ok[e] && clu_found_v) begin
                clu_cnt_nomem_v[clu_sel_v] = clu_cnt_nomem_v[clu_sel_v] + 2'd1;
              end else begin
                prefix_no_mem_v = 1'b0;
              end
            end else begin
              e_early_st_v = DSP_DUAL_MEM && fast_disp_en_i && hx_is_store[e] &&
                             !is_atomic_v && !is_cbo_v &&
                             !ent_v.meta.fus_st_uses_s3 &&
                             !ent_v.meta.fus_st_alu_data &&
                             !(ent_v.meta.fus_st_br && ((ent_v.meta.fus_br_s1_sel == 2'd2) || (ent_v.meta.fus_br_s2_sel == 2'd2))) &&
                             hx_s1_ok[e] && rdy1_v &&
                             hx_s2_ok[e] && !rdy2_v &&
                             !ent_v.s2_x0 && !ent_v.s2_const;
              e_early_st_s3_v = DSP_DUAL_MEM && fast_disp_en_i && hx_is_store[e] &&
                                !is_atomic_v && !is_cbo_v &&
                                ent_v.meta.fus_st_uses_s3 &&
                                hx_s1_ok[e] && rdy1_v &&
                                hx_s2_ok[e] && rdy2_v &&
                                hx_s3_ok[e] && !rdy3_v &&
                                !ent_v.s3_x0 && !ent_v.s3_const;
              if (prefix_no_mem_v && !agu_active_v && !is_atomic_v && !is_cbo_v &&
                  hx_s1_ok[e] && rdy1_v &&
                  ((!hx_is_store[e] && (ent_v.meta.fus_shamt == 2'd0) && !ent_v.meta.fus_ld_br && !ent_v.meta.fus_ld_post_alu) ||
                   (hx_s2_ok[e] && (rdy2_v || e_early_st_v))) &&
                  (!(ent_v.meta.fus_st_uses_s3 || ent_v.meta.fus_st_post_alu || ent_v.meta.fus_st_br) ||
                   (hx_s3_ok[e] && (rdy3_v || e_early_st_s3_v))) &&
                  ((mem_cnt_v == 2'd0) ||
                   (DSP_DUAL_MEM && (mem_cnt_v == 2'd1) && !mem0_serial_v && !ent_v.meta.fus_ld_aux_wb))) begin
                if (mem_cnt_v == 2'd0) begin
                  hx_mem_offer[e] = 1'b1;
                  mem_cnt_v       = 2'd1;
                end else begin
                  hx_mem2_offer[e] = 1'b1;
                  mem_cnt_v        = 2'd2;
                end
              end else if (agu_en_c && prefix_no_mem_v && !is_atomic_v && !is_cbo_v &&
                           hx_s1_ok[e] && hx_s2_ok[e] && hx_s3_ok[e] &&
                           (int'(agu_occ_v) < int'(DSP_AGU_N))) begin
                hx_agu_enq[e] = 1'b1;
                agu_active_v  = 1'b1;
                agu_occ_v     = agu_occ_v + DSP_AGU_CNT_W'(1);
              end else begin
                prefix_no_mem_v = 1'b0;
              end
            end
          end else begin
            prefix_no_mem_v = 1'b0;
          end
        end
      end

      // Phase B2: cluster routing & prefix fire acknowledgment (reads head1_fire / mem_ins_ready / mem_ins2_ready).
      always_comb begin
        logic [1:0]                clu_cnt_v [0:DSP_CLUSTERS-1];
        logic                      prefix_fire_v;
        /* verilator lint_off UNUSEDSIGNAL */
        disp_ent_t                 ent_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic                      is_sys_v, is_shared_v;
        logic                      clu_found_v, clu_slot1_v;
        logic [DSP_CLS_W-1:0]      clu_sel_v, cand_c, sh_pref_c, sh_alt_c;
        logic                      efire_v;
        logic [DSP_CNT_W-1:0]      pop_v;
        logic                      e_s1_loc_v, e_s2_loc_v, e_prod_v;
        logic [DSP_CLS_W-1:0]      e_prod_c, e_pref_c;

        ent_v = '0; is_sys_v = 1'b0; is_shared_v = 1'b0;
        clu_found_v = 1'b0; clu_slot1_v = 1'b0; clu_sel_v = '0; cand_c = '0;
        sh_pref_c = '0; sh_alt_c = '0;
        efire_v = 1'b0; pop_v = '0;
        e_s1_loc_v = 1'b0; e_s2_loc_v = 1'b0; e_prod_v = 1'b0;
        e_prod_c = '0; e_pref_c = '0;

        for (int unsigned c = 0; c < DSP_CLUSTERS; c++) clu_cnt_v[c] = 2'd0;
        if (ins_ok_cluster) clu_cnt_v[fab_cluster_eff] = 2'd1;
        if (head1_fire && !head1_is_mem) begin
          clu_cnt_v[h1_cluster_eff] = clu_cnt_v[h1_cluster_eff] + 2'd1;
        end
        prefix_fire_v = head1_fire;

        for (int unsigned e = 0; e < DSP_EXTRA_ISS; e++) begin
          ent_v             = hx_ent[e];
          is_sys_v          = ent_v.sys || ent_v.vec;
          is_shared_v       = (ent_v.meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                              (ent_v.meta.class_ == mosaic_uop_pkg::UOP_FP);
          hx_clu_fire[e]    = 1'b0;
          hx_clu_slot1[e]   = 1'b0;
          hx_cluster_eff[e] = ent_v.cluster;
          efire_v           = 1'b0;

          if (hx_valid[e] && !is_sys_v) begin
            if (!hx_is_mem[e]) begin
              clu_found_v = 1'b0;
              clu_slot1_v = 1'b0;
              clu_sel_v   = ent_v.cluster;
              if (is_shared_v) begin
                if (DSP_DUAL_FPMD) begin
                  sh_pref_c = (fpmd_rr_q ^ ((e & 1) != 0)) ? DSP_CLS1_SAFE : {DSP_CLS_W{1'b0}};
                  sh_alt_c  = (fpmd_rr_q ^ ((e & 1) != 0)) ? {DSP_CLS_W{1'b0}} : DSP_CLS1_SAFE;
                  if ((clu_cnt_v[sh_pref_c] == 2'd0) && c_ins_ready[sh_pref_c] &&
                      !((sh_pref_c == DSP_CLS1_SAFE) && clu1_blocked)) begin
                    clu_found_v = 1'b1;
                    clu_sel_v   = sh_pref_c;
                  end else if ((clu_cnt_v[sh_alt_c] == 2'd0) && c_ins_ready[sh_alt_c] &&
                               !((sh_alt_c == DSP_CLS1_SAFE) && clu1_blocked)) begin
                    clu_found_v = 1'b1;
                    clu_sel_v   = sh_alt_c;
                  end else if (DSP_DUAL_CLU_INS && (clu_cnt_v[sh_pref_c] == 2'd1) &&
                               c_ins1_ready[sh_pref_c] && !((sh_pref_c == DSP_CLS1_SAFE) && clu1_blocked)) begin
                    clu_found_v = 1'b1;
                    clu_slot1_v = 1'b1;
                    clu_sel_v   = sh_pref_c;
                  end else if (DSP_DUAL_CLU_INS && (clu_cnt_v[sh_alt_c] == 2'd1) &&
                               c_ins1_ready[sh_alt_c] && !((sh_alt_c == DSP_CLS1_SAFE) && clu1_blocked)) begin
                    clu_found_v = 1'b1;
                    clu_slot1_v = 1'b1;
                    clu_sel_v   = sh_alt_c;
                  end
                end else begin
                  if ((clu_cnt_v[0] == 2'd0) && c_ins_ready[0]) begin
                    clu_found_v = 1'b1;
                    clu_sel_v   = {DSP_CLS_W{1'b0}};
                  end else if (DSP_DUAL_CLU_INS && (clu_cnt_v[0] == 2'd1) && c_ins1_ready[0]) begin
                    clu_found_v = 1'b1;
                    clu_slot1_v = 1'b1;
                    clu_sel_v   = {DSP_CLS_W{1'b0}};
                  end
                end
              end else if ((ent_v.meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
                           (ent_v.meta.class_ == mosaic_uop_pkg::UOP_BRANCH)) begin
                e_s1_loc_v = !ent_v.s1_x0 && !ent_v.s1_const && tag_cluster_valid_q[ent_v.s1_tag];
                e_s2_loc_v = !ent_v.s2_x0 && !ent_v.s2_const && tag_cluster_valid_q[ent_v.s2_tag];
                e_prod_v   = e_s1_loc_v || e_s2_loc_v;
                e_prod_c   = e_s1_loc_v ? tag_cluster_q[ent_v.s1_tag] : tag_cluster_q[ent_v.s2_tag];
                e_pref_c   = ((DSP_CLUSTERS >= 3) && e_prod_v &&
                              (c_count_i[e_prod_c] <= (c_count_i[ent_v.cluster] + 32'd2)))
                           ? e_prod_c : ent_v.cluster;
                if ((clu_cnt_v[e_pref_c] == 2'd0) && c_ins_ready[e_pref_c]) begin
                  clu_found_v = 1'b1;
                  clu_sel_v   = e_pref_c;
                end else if ((clu_cnt_v[ent_v.cluster] == 2'd0) && c_ins_ready[ent_v.cluster]) begin
                  clu_found_v = 1'b1;
                  clu_sel_v   = ent_v.cluster;
                end else begin
                  for (int unsigned off = 1; off < DSP_CLUSTERS; off++) begin
                    cand_c = DSP_CLS_W'((32'(ent_v.cluster) + off) % 32'(DSP_CLUSTERS));
                    if (!clu_found_v && (clu_cnt_v[cand_c] == 2'd0) && c_ins_ready[cand_c]) begin
                      clu_found_v = 1'b1;
                      clu_sel_v   = cand_c;
                    end
                  end
                end
                if (!clu_found_v && DSP_DUAL_CLU_INS) begin
                  if ((clu_cnt_v[e_pref_c] == 2'd1) && c_ins1_ready[e_pref_c]) begin
                    clu_found_v = 1'b1;
                    clu_slot1_v = 1'b1;
                    clu_sel_v   = e_pref_c;
                  end else if ((clu_cnt_v[ent_v.cluster] == 2'd1) && c_ins1_ready[ent_v.cluster]) begin
                    clu_found_v = 1'b1;
                    clu_slot1_v = 1'b1;
                    clu_sel_v   = ent_v.cluster;
                  end else begin
                    for (int unsigned off = 1; off < DSP_CLUSTERS; off++) begin
                      cand_c = DSP_CLS_W'((32'(ent_v.cluster) + off) % 32'(DSP_CLUSTERS));
                      if (!clu_found_v && (clu_cnt_v[cand_c] == 2'd1) && c_ins1_ready[cand_c]) begin
                        clu_found_v = 1'b1;
                        clu_slot1_v = 1'b1;
                        clu_sel_v   = cand_c;
                      end
                    end
                  end
                end
              end
              if (prefix_fire_v && hx_s1_ok[e] && hx_s2_ok[e] && hx_s3_ok[e] && clu_found_v) begin
                hx_clu_fire[e]        = 1'b1;
                hx_clu_slot1[e]       = clu_slot1_v;
                hx_cluster_eff[e]     = clu_sel_v;
                efire_v               = 1'b1;
                clu_cnt_v[clu_sel_v]  = clu_cnt_v[clu_sel_v] + 2'd1;
              end
            end else begin
              efire_v = prefix_fire_v &&
                        ((hx_mem_offer[e] && mem_ins_ready) ||
                         (hx_mem2_offer[e] && mem_ins2_ready) ||
                         hx_agu_enq[e]);
            end
          end

          hx_fire[e]    = efire_v;
          prefix_fire_v = efire_v;
          pop_v         = pop_v + DSP_CNT_W'(efire_v);
        end
        hx_pop_n = pop_v;
      end
    end else begin : g_no_extra_iss
      assign hx_rd1          = '0;
      assign hx_rd2          = '0;
      assign hx_rd3          = '0;
      assign hx_rd1_p1       = '0;
      assign hx_rd2_p1       = '0;
      assign hx_rd3_p1       = '0;
      assign hx_bank1[0]     = '0;
      assign hx_bank2[0]     = '0;
      assign hx_bank3[0]     = '0;
      assign hx_ent[0]       = '0;
      assign hx_s1_rdy       = '0;
      assign hx_s2_rdy       = '0;
      assign hx_s3_rdy       = '0;
      assign hx_s1_val[0]    = '0;
      assign hx_s2_val[0]    = '0;
      assign hx_s3_val[0]    = '0;
      assign hx_clu_fire     = '0;
      assign hx_clu_slot1    = '0;
      assign hx_mem_offer    = '0;
      assign hx_mem2_offer   = '0;
      assign hx_agu_enq      = '0;
      assign hx_fire         = '0;
      assign hx_cluster_eff[0]= '0;
      assign hx_is_mem       = '0;
      assign hx_is_store     = '0;
      assign hx_pop_n        = '0;
    end
  endgenerate

  always_comb begin
    ins_ready_sel = c_ins_ready[fab_cluster_eff] &&
                    !((fab_cluster_eff == DSP_CLS_W'(1)) && clu1_blocked);
  end

  assign head_is_mem = (head.meta.class_ == mosaic_uop_pkg::UOP_LOAD) ||
                       (head.meta.class_ == mosaic_uop_pkg::UOP_STORE);
  assign head_is_store = (head.meta.class_ == mosaic_uop_pkg::UOP_STORE);
  assign head_is_sys = head.sys || head.vec;
  assign head_is_ord_mem = head_is_mem && !head_is_sys &&
                           !head.meta.is_amo && !head.meta.is_lr &&
                           !head.meta.is_sc && !head.meta.mem_size[2];
  assign agu_en_c = DSP_AGU_EN && fast_disp_en_i && (fab_sched_mode == 2'd0) && !mut_no_pair_c;

  // Wave 12D-1D: AGU reservation queue wakeup snoop, dequeue offers & sequential storage.
  always_comb begin : agu_q_snoop_comb
    logic [DSP_TAG_W-1:0]  at_v;
    logic [DSP_IGEN_W-1:0] ag_v;
    logic                  ah_v;
    logic [DSP_XLEN-1:0]   ad_v;
    at_v = '0; ag_v = '0; ah_v = 1'b0; ad_v = '0;
    for (int unsigned a = 0; a < DSP_AGU_N; a++) begin
      agu_s1_rdy_eff[a] = agu_s1_rdy_q[a];
      agu_s2_rdy_eff[a] = agu_s2_rdy_q[a];
      agu_s3_rdy_eff[a] = agu_s3_rdy_q[a];
      agu_s1_val_eff[a] = agu_s1_val_q[a];
      agu_s2_val_eff[a] = agu_s2_val_q[a];
      agu_s3_val_eff[a] = agu_s3_val_q[a];
      if (agu_en_c && (int'(a) < int'(agu_cnt_q))) begin
        for (int unsigned sc = 0; sc < 3; sc++) begin
          if (((sc == 0) && !agu_s1_rdy_q[a]) ||
              ((sc == 1) && !agu_s2_rdy_q[a]) ||
              ((sc == 2) && !agu_s3_rdy_q[a])) begin
            at_v = (sc == 0) ? agu_ent_q[a].s1_tag
                 : ((sc == 1) ? agu_ent_q[a].s2_tag : agu_ent_q[a].s3_tag);
            ag_v = (sc == 0) ? agu_ent_q[a].s1_gen
                 : ((sc == 1) ? agu_ent_q[a].s2_gen : agu_ent_q[a].s3_gen);
            ah_v = 1'b0;
            ad_v = '0;
            if (wu0_valid_i && (at_v == wu0_tag_i) && (ag_v == wu0_gen_i)) begin
              ah_v = 1'b1; ad_v = wu0_val_i;
            end else if (wu1_valid_i && (at_v == wu1_tag_i) && (ag_v == wu1_gen_i)) begin
              ah_v = 1'b1; ad_v = wu1_val_i;
            end else if (wu2_valid_i && (at_v == wu2_tag_i) && (ag_v == wu2_gen_i)) begin
              ah_v = 1'b1; ad_v = wu2_val_i;
            end else if (wu3_valid_i && (at_v == wu3_tag_i) && (ag_v == wu3_gen_i)) begin
              ah_v = 1'b1; ad_v = wu3_val_i;
            end else if (wu4_valid_i && (at_v == wu4_tag_i) && (ag_v == wu4_gen_i)) begin
              ah_v = 1'b1; ad_v = wu4_val_i;
            end else if (EXTRA_WU > 0) begin
              for (int unsigned w = 0; w < DSP_EWU_N; w++) begin
                if (!ah_v && wux_valid_i[w] &&
                    (at_v == wux_tag_i[w*DSP_TAG_W +: DSP_TAG_W]) &&
                    (ag_v == wux_gen_i[w*DSP_IGEN_W +: DSP_IGEN_W])) begin
                  ah_v = 1'b1; ad_v = wux_val_i[w*DSP_XLEN +: DSP_XLEN];
                end
              end
            end
            if (ah_v) begin
              if (sc == 0) begin
                agu_s1_rdy_eff[a] = 1'b1;
                agu_s1_val_eff[a] = ad_v;
              end else if (sc == 1) begin
                agu_s2_rdy_eff[a] = 1'b1;
                agu_s2_val_eff[a] = ad_v;
              end else begin
                agu_s3_rdy_eff[a] = 1'b1;
                agu_s3_val_eff[a] = ad_v;
              end
            end
          end
        end
      end
    end
  end

  assign agu0_is_store = (agu_ent_q[0].meta.class_ == mosaic_uop_pkg::UOP_STORE);
  assign agu1_is_store = (agu_ent_q[1].meta.class_ == mosaic_uop_pkg::UOP_STORE);
  assign agu0_early_st_ok = agu0_is_store &&
                            !agu_ent_q[0].meta.fus_st_uses_s3 &&
                            !agu_ent_q[0].meta.fus_st_alu_data &&
                            !(agu_ent_q[0].meta.fus_st_br &&
                              ((agu_ent_q[0].meta.fus_br_s1_sel == 2'd2) ||
                               (agu_ent_q[0].meta.fus_br_s2_sel == 2'd2))) &&
                            agu_s1_rdy_eff[0] && !agu_s2_rdy_eff[0] &&
                            !agu_ent_q[0].s2_x0 && !agu_ent_q[0].s2_const;
  assign agu0_early_st_s3_ok = agu0_is_store &&
                               agu_ent_q[0].meta.fus_st_uses_s3 &&
                               agu_s1_rdy_eff[0] && agu_s2_rdy_eff[0] && !agu_s3_rdy_eff[0] &&
                               !agu_ent_q[0].s3_x0 && !agu_ent_q[0].s3_const;
  assign agu0_mem_offer = agu_en_c && (agu_cnt_q != {DSP_AGU_CNT_W{1'b0}}) &&
                          !recovering && !pflush_valid_i &&
                          agu_s1_rdy_eff[0] &&
                          ((!agu0_is_store && (agu_ent_q[0].meta.fus_shamt == 2'd0) &&
                            !agu_ent_q[0].meta.fus_ld_br && !agu_ent_q[0].meta.fus_ld_post_alu) ||
                           agu_s2_rdy_eff[0] || agu0_early_st_ok) &&
                          (!(agu_ent_q[0].meta.fus_st_uses_s3 ||
                             agu_ent_q[0].meta.fus_st_post_alu ||
                             agu_ent_q[0].meta.fus_st_br) ||
                           agu_s3_rdy_eff[0] || agu0_early_st_s3_ok);
  assign agu1_early_st_ok = DSP_DUAL_MEM && agu1_is_store &&
                            !agu_ent_q[1].meta.fus_st_uses_s3 &&
                            !agu_ent_q[1].meta.fus_st_alu_data &&
                            !(agu_ent_q[1].meta.fus_st_br &&
                              ((agu_ent_q[1].meta.fus_br_s1_sel == 2'd2) ||
                               (agu_ent_q[1].meta.fus_br_s2_sel == 2'd2))) &&
                            agu_s1_rdy_eff[1] && !agu_s2_rdy_eff[1] &&
                            !agu_ent_q[1].s2_x0 && !agu_ent_q[1].s2_const;
  assign agu1_early_st_s3_ok = DSP_DUAL_MEM && agu1_is_store &&
                               agu_ent_q[1].meta.fus_st_uses_s3 &&
                               agu_s1_rdy_eff[1] && agu_s2_rdy_eff[1] && !agu_s3_rdy_eff[1] &&
                               !agu_ent_q[1].s3_x0 && !agu_ent_q[1].s3_const;
  assign agu1_mem2_offer = DSP_DUAL_MEM && agu0_mem_offer &&
                           (agu_cnt_q >= DSP_AGU_CNT_W'(2)) &&
                           !agu_ent_q[1].meta.fus_ld_aux_wb &&
                           agu_s1_rdy_eff[1] &&
                           ((!agu1_is_store && (agu_ent_q[1].meta.fus_shamt == 2'd0) &&
                             !agu_ent_q[1].meta.fus_ld_br && !agu_ent_q[1].meta.fus_ld_post_alu) ||
                            agu_s2_rdy_eff[1] || agu1_early_st_ok) &&
                           (!(agu_ent_q[1].meta.fus_st_uses_s3 ||
                              agu_ent_q[1].meta.fus_st_post_alu ||
                              agu_ent_q[1].meta.fus_st_br) ||
                            agu_s3_rdy_eff[1] || agu1_early_st_s3_ok);
  assign agu0_fire = agu0_mem_offer && mem_ins_ready;
  assign agu1_fire = agu0_fire && agu1_mem2_offer && mem_ins2_ready;
  assign agu_pop_n = DSP_AGU_CNT_W'(agu0_fire) + DSP_AGU_CNT_W'(agu1_fire);

  logic [DSP_AGU_CNT_W-1:0] pflush_keep_agu_cnt_c;
  always_comb begin
    logic pflush_agu_stop_v;
    pflush_keep_agu_cnt_c = {DSP_AGU_CNT_W{1'b0}};
    pflush_agu_stop_v     = 1'b0;
    for (int unsigned a = 0; a < DSP_AGU_N; a++) begin
      logic [DSP_IDX_W-1:0] a_ridx_v;
      logic [DSP_OCC_W-1:0] a_dist_v;
      a_ridx_v = agu_ent_q[a].id[DSP_UOP_W + DSP_RGEN_W +: DSP_IDX_W];
      a_dist_v = (a_ridx_v >= pflush_head_i)
                 ? (DSP_OCC_W'(a_ridx_v) - DSP_OCC_W'(pflush_head_i))
                 : ((DSP_OCC_W'(DSP_ROB_N) - DSP_OCC_W'(pflush_head_i)) + DSP_OCC_W'(a_ridx_v));
      if (!pflush_agu_stop_v && (DSP_AGU_CNT_W'(a) < agu_cnt_q) && (a_dist_v < pflush_keep_i)) begin
        pflush_keep_agu_cnt_c = pflush_keep_agu_cnt_c + DSP_AGU_CNT_W'(1);
      end else begin
        pflush_agu_stop_v = 1'b1;
      end
    end
  end

  localparam int unsigned DSP_AGU_IDX_W = $clog2(DSP_AGU_N);
  logic [DSP_AGU_CNT_W-1:0] agu_enq_n_c;
  disp_ent_t                agu_enq_ent_c [0:DSP_AGU_N-1];
  logic [DSP_AGU_N-1:0]     agu_enq_s1r_c, agu_enq_s2r_c, agu_enq_s3r_c;
  logic [DSP_XLEN-1:0]      agu_enq_s1v_c [0:DSP_AGU_N-1];
  logic [DSP_XLEN-1:0]      agu_enq_s2v_c [0:DSP_AGU_N-1];
  logic [DSP_XLEN-1:0]      agu_enq_s3v_c [0:DSP_AGU_N-1];
  always_comb begin : agu_q_enq_pack_comb
    logic [DSP_AGU_CNT_W-1:0] idx_v;
    idx_v         = '0;
    agu_enq_n_c   = '0;
    agu_enq_s1r_c = '0; agu_enq_s2r_c = '0; agu_enq_s3r_c = '0;
    for (int unsigned l = 0; l < DSP_AGU_N; l++) begin
      agu_enq_ent_c[l] = '0;
      agu_enq_s1v_c[l] = '0;
      agu_enq_s2v_c[l] = '0;
      agu_enq_s3v_c[l] = '0;
    end
    if (head_agu_enq_c) begin
      agu_enq_ent_c[idx_v[DSP_AGU_IDX_W-1:0]] = head;
      agu_enq_s1r_c[idx_v[DSP_AGU_IDX_W-1:0]] = s1_val_ready;
      agu_enq_s2r_c[idx_v[DSP_AGU_IDX_W-1:0]] = s2_val_ready;
      agu_enq_s3r_c[idx_v[DSP_AGU_IDX_W-1:0]] = s3_val_ready;
      agu_enq_s1v_c[idx_v[DSP_AGU_IDX_W-1:0]] = head.s1_const ? head.s1_cval
                           : (head.s1_x0 ? {DSP_XLEN{1'b0}} : s1_val_sel);
      agu_enq_s2v_c[idx_v[DSP_AGU_IDX_W-1:0]] = head.s2_const ? head.s2_cval
                           : (head.s2_x0 ? {DSP_XLEN{1'b0}} : s2_val_sel);
      agu_enq_s3v_c[idx_v[DSP_AGU_IDX_W-1:0]] = (head.s3_const || head.s3_x0) ? {DSP_XLEN{1'b0}} : s3_val_sel;
      idx_v = idx_v + DSP_AGU_CNT_W'(1);
    end
    if (head1_fire && h1_agu_enq_c && (int'(idx_v) < int'(DSP_AGU_N))) begin
      agu_enq_ent_c[idx_v[DSP_AGU_IDX_W-1:0]] = head1;
      agu_enq_s1r_c[idx_v[DSP_AGU_IDX_W-1:0]] = h1_s1_rdy;
      agu_enq_s2r_c[idx_v[DSP_AGU_IDX_W-1:0]] = h1_s2_rdy;
      agu_enq_s3r_c[idx_v[DSP_AGU_IDX_W-1:0]] = h1_s3_rdy;
      agu_enq_s1v_c[idx_v[DSP_AGU_IDX_W-1:0]] = head1.s1_const ? head1.s1_cval
                           : (head1.s1_x0 ? {DSP_XLEN{1'b0}} : h1_s1_val);
      agu_enq_s2v_c[idx_v[DSP_AGU_IDX_W-1:0]] = head1.s2_const ? head1.s2_cval
                           : (head1.s2_x0 ? {DSP_XLEN{1'b0}} : h1_s2_val);
      agu_enq_s3v_c[idx_v[DSP_AGU_IDX_W-1:0]] = (head1.s3_const || head1.s3_x0) ? {DSP_XLEN{1'b0}} : h1_s3_val;
      idx_v = idx_v + DSP_AGU_CNT_W'(1);
    end
    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_fire[e] && hx_agu_enq[e] && (int'(idx_v) < int'(DSP_AGU_N))) begin
          agu_enq_ent_c[idx_v[DSP_AGU_IDX_W-1:0]] = hx_ent[e];
          agu_enq_s1r_c[idx_v[DSP_AGU_IDX_W-1:0]] = hx_s1_rdy[e];
          agu_enq_s2r_c[idx_v[DSP_AGU_IDX_W-1:0]] = hx_s2_rdy[e];
          agu_enq_s3r_c[idx_v[DSP_AGU_IDX_W-1:0]] = hx_s3_rdy[e];
          agu_enq_s1v_c[idx_v[DSP_AGU_IDX_W-1:0]] = hx_ent[e].s1_const ? hx_ent[e].s1_cval
                               : (hx_ent[e].s1_x0 ? {DSP_XLEN{1'b0}} : hx_s1_val[e]);
          agu_enq_s2v_c[idx_v[DSP_AGU_IDX_W-1:0]] = hx_ent[e].s2_const ? hx_ent[e].s2_cval
                               : (hx_ent[e].s2_x0 ? {DSP_XLEN{1'b0}} : hx_s2_val[e]);
          agu_enq_s3v_c[idx_v[DSP_AGU_IDX_W-1:0]] = (hx_ent[e].s3_const || hx_ent[e].s3_x0)
                               ? {DSP_XLEN{1'b0}} : hx_s3_val[e];
          idx_v = idx_v + DSP_AGU_CNT_W'(1);
        end
      end
    end
    agu_enq_n_c = idx_v;
  end

  always_ff @(posedge clk) begin : agu_q_ctl_ff
    if (rst || recovering || !agu_en_c) begin
      agu_cnt_q    <= {DSP_AGU_CNT_W{1'b0}};
      agu_s1_rdy_q <= '0;
      agu_s2_rdy_q <= '0;
      agu_s3_rdy_q <= '0;
    end else if (pflush_valid_i) begin
      agu_cnt_q    <= pflush_keep_agu_cnt_c;
      for (int unsigned a = 0; a < DSP_AGU_N; a++) begin
        agu_s1_rdy_q[a] <= agu_s1_rdy_eff[a];
        agu_s2_rdy_q[a] <= agu_s2_rdy_eff[a];
        agu_s3_rdy_q[a] <= agu_s3_rdy_eff[a];
      end
    end else begin
      logic [DSP_AGU_CNT_W-1:0] rem_v;
      rem_v = agu_cnt_q - agu_pop_n;
      agu_cnt_q <= rem_v + agu_enq_n_c;
      for (int unsigned a = 0; a < DSP_AGU_N; a++) begin
        if (int'(a) < int'(rem_v)) begin
          agu_s1_rdy_q[a] <= agu_s1_rdy_eff[a + int'(agu_pop_n)];
          agu_s2_rdy_q[a] <= agu_s2_rdy_eff[a + int'(agu_pop_n)];
          agu_s3_rdy_q[a] <= agu_s3_rdy_eff[a + int'(agu_pop_n)];
        end
      end
      for (int unsigned l = 0; l < DSP_AGU_N; l++) begin
        if ((int'(l) < int'(agu_enq_n_c)) && ((int'(rem_v) + int'(l)) < int'(DSP_AGU_N))) begin
          agu_s1_rdy_q[int'(rem_v) + int'(l)] <= agu_enq_s1r_c[l];
          agu_s2_rdy_q[int'(rem_v) + int'(l)] <= agu_enq_s2r_c[l];
          agu_s3_rdy_q[int'(rem_v) + int'(l)] <= agu_enq_s3r_c[l];
        end
      end
    end
  end

  always_ff @(posedge clk) begin : agu_q_pay_ff
    if (agu_en_c && !recovering) begin
      if (pflush_valid_i) begin
        for (int unsigned a = 0; a < DSP_AGU_N; a++) begin
          agu_s1_val_q[a] <= agu_s1_val_eff[a];
          agu_s2_val_q[a] <= agu_s2_val_eff[a];
          agu_s3_val_q[a] <= agu_s3_val_eff[a];
        end
      end else begin
        logic [DSP_AGU_CNT_W-1:0] rem_v;
        rem_v = agu_cnt_q - agu_pop_n;
        for (int unsigned a = 0; a < DSP_AGU_N; a++) begin
          if (int'(a) < int'(rem_v)) begin
            agu_ent_q[a]    <= agu_ent_q[a + int'(agu_pop_n)];
            agu_s1_val_q[a] <= agu_s1_val_eff[a + int'(agu_pop_n)];
            agu_s2_val_q[a] <= agu_s2_val_eff[a + int'(agu_pop_n)];
            agu_s3_val_q[a] <= agu_s3_val_eff[a + int'(agu_pop_n)];
          end
        end
        for (int unsigned l = 0; l < DSP_AGU_N; l++) begin
          if ((int'(l) < int'(agu_enq_n_c)) && ((int'(rem_v) + int'(l)) < int'(DSP_AGU_N))) begin
            agu_ent_q[int'(rem_v) + int'(l)]    <= agu_enq_ent_c[l];
            agu_s1_val_q[int'(rem_v) + int'(l)] <= agu_enq_s1v_c[l];
            agu_s2_val_q[int'(rem_v) + int'(l)] <= agu_enq_s2v_c[l];
            agu_s3_val_q[int'(rem_v) + int'(l)] <= agu_enq_s3v_c[l];
          end
        end
      end
    end
  end

  assign s1_val_ready = head.s1_x0 || head.s1_const || operand_held_q[0] || s1_wu_hit_c ||
                        (rq_written[0] && s1_value_ok);
  assign s2_val_ready = head.s2_x0 || head.s2_const || operand_held_q[1] || s2_wu_hit_c ||
                        (rq_written[1] && s2_value_ok);
  assign s3_val_ready = !head.meta.uses_rs3 || head.s3_x0 || head.s3_const ||
                        operand_held_q[2] || s3_wu_hit_c ||
                        (rq_written[2] && s3_value_ok);

  logic head_early_st_s3_ok_c;
  assign head_early_st_ok_c = fast_disp_en_i && head_is_store &&
                              !head.meta.is_amo && !head.meta.is_lr &&
                              !head.meta.is_sc && !head.meta.mem_size[2] &&
                              !head.meta.fus_st_uses_s3 &&
                              !head.meta.fus_st_alu_data &&
                              !(head.meta.fus_st_br && ((head.meta.fus_br_s1_sel == 2'd2) || (head.meta.fus_br_s2_sel == 2'd2))) &&
                              s1_val_ready && !s2_val_ready &&
                              !rq_written[1] && !operand_held_q[1] && !s2_wu_hit_c &&
                              !head.s2_x0 && !head.s2_const;
  assign head_early_st_s3_ok_c = fast_disp_en_i && head_is_store &&
                                 !head.meta.is_amo && !head.meta.is_lr &&
                                 !head.meta.is_sc && !head.meta.mem_size[2] &&
                                 head.meta.fus_st_uses_s3 &&
                                 s1_val_ready && s2_val_ready && !s3_val_ready &&
                                 !rq_written[2] && !operand_held_q[2] && !s3_wu_hit_c &&
                                 !head.s3_x0 && !head.s3_const;

  assign ins_ok_cluster    = head_valid && !recovering && !pflush_valid_i && head_goes_clu &&
                             s1_value_ok && s2_value_ok && s3_value_ok && ins_ready_sel;
  assign mem_ins_offer_raw = head_valid && !recovering && !pflush_valid_i && head_goes_lsu &&
                             s1_val_ready && (s2_val_ready || head_early_st_ok_c) &&
                             (!(head.meta.fus_st_uses_s3 || head.meta.fus_st_post_alu || head.meta.fus_st_br) ||
                              s3_val_ready || head_early_st_s3_ok_c);
  assign mem_ins_offer     = (agu_cnt_q == {DSP_AGU_CNT_W{1'b0}}) && mem_ins_offer_raw;
  assign head_agu_enq_c    = agu_en_c && head_valid && !recovering && !pflush_valid_i &&
                             head_is_ord_mem &&
                             s1_value_ok && s2_value_ok && s3_value_ok &&
                             ((agu_cnt_q != {DSP_AGU_CNT_W{1'b0}}) || !mem_ins_offer_raw) &&
                             (int'(agu_cnt_q) < int'(DSP_AGU_N));
  assign mem_ins_valid     = agu0_mem_offer || mem_ins_offer || h1_mem_offer_c || (|hx_mem_offer);
  assign mem_ins2_valid    = DSP_DUAL_MEM && (agu1_mem2_offer || h1_mem2_offer_c || (|hx_mem2_offer));
  always_comb begin
    mem_ins2_is_fp = 1'b0;
    if (agu1_mem2_offer) begin
      mem_ins2_is_fp = !agu1_is_store && agu_ent_q[1].meta.fp_dst_fp;
    end else if (h1_mem2_offer_c) begin
      mem_ins2_is_fp = head1_is_mem && !head1_is_store && head1.meta.fp_dst_fp;
    end else if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_mem2_offer[e]) mem_ins2_is_fp = hx_is_mem[e] && !hx_is_store[e] && hx_ent[e].meta.fp_dst_fp;
      end
    end
  end
  // F/D (I-050): an FP load is a memory macro whose destination is an
  // f-register; `head.meta.fp_dst_fp` is set only for those (an FP arithmetic
  // macro is never presented on the memory insert bus). A store's register
  // operand is a source, so `mem_ins_is_fp` is about loads.
  always_comb begin
    mem_ins_is_fp = head_is_mem && !head_is_store && head.meta.fp_dst_fp;
    if (agu0_mem_offer) begin
      mem_ins_is_fp = !agu0_is_store && agu_ent_q[0].meta.fp_dst_fp;
    end else if (h1_mem_offer_c) begin
      mem_ins_is_fp = head1_is_mem && !head1_is_store && head1.meta.fp_dst_fp;
    end else if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_mem_offer[e]) mem_ins_is_fp = hx_is_mem[e] && !hx_is_store[e] && hx_ent[e].meta.fp_dst_fp;
      end
    end
  end
  // The system macro captures its one operand for the same reason: it has no
  // issue queue behind it, and its CSR read happens at the architectural
  // boundary, where a source that is still in flight would already be too late.
  // The folded constant comes first, exactly as the cluster insert orders it:
  // for the CSR *immediate* forms the value is the zimm in the constant slot
  // while the address is x0, so testing `s1_x0` first would substitute zero for
  // every `csrrwi`/`csrrsi`/`csrrci` operand.
  assign sys_src1_val   = head.s1_const ? head.s1_cval
                          : (head.s1_x0 ? {DSP_XLEN{1'b0}} : s1_val_sel);
  // SFENCE.VMA's second operand (the ASID). Read through the same path the
  // first is, so both operands are the architectural values at the head.
  assign sys_src2_val   = head.s2_const ? head.s2_cval
                          : (head.s2_x0 ? {DSP_XLEN{1'b0}} : s2_val_sel);
  assign sys_ins_offer  = (agu_cnt_q == {DSP_AGU_CNT_W{1'b0}}) &&
                          head_valid && !recovering && !pflush_valid_i && head_is_sys &&
                          s1_val_ready && (s2_val_ready ||
                                           !(head.sys_sfence_vma || head.sys_sinval_vma));
  assign sys_ins_valid  = sys_ins_offer;
  assign head_fire      = ins_ok_cluster || (mem_ins_offer && mem_ins_ready) ||
                          head_agu_enq_c || (sys_ins_offer && sys_ins_ready);

  // --------------------------------------------------------------------------
  // Insert bus
  // --------------------------------------------------------------------------
  always_comb begin
    s1_val_sel = operand_held_q[0] ? operand_value_q[0]
                                   : (s1_wu_hit_c ? s1_wu_val_c
                                                  : prf_rsp_data[bank_of_src[0]*DSP_XLEN +: DSP_XLEN]);
    s2_val_sel = operand_held_q[1] ? operand_value_q[1]
                                   : (s2_wu_hit_c ? s2_wu_val_c
                                   : (s2_rc_hit ? rc_rd_data_i
                                   : (s2_present2 ? prf_rsp2_data[bank_of_src[1]*DSP_XLEN +: DSP_XLEN]
                                                  : prf_rsp_data[bank_of_src[1]*DSP_XLEN +: DSP_XLEN])));
    s3_val_sel = operand_held_q[2] ? operand_value_q[2]
                                   : (s3_wu_hit_c ? s3_wu_val_c
                                   : (s3_rc_hit ? rc_rd_data_i
                                   : (s3_present2 ? prf_rsp2_data[bank_of_src[2]*DSP_XLEN +: DSP_XLEN]
                                                  : prf_rsp_data[bank_of_src[2]*DSP_XLEN +: DSP_XLEN])));
  end

  // The operand values the *cluster* insert presents (I-029). They are the
  // source reads above, except under `MOSAIC_FAB_MUTANT_DYN_SWAP_SRC`, which
  // crosses the two lanes while the fabric is on: the negative control for "a
  // dynamic route must never change what the program computes", since a two
  // register-operand ALU op then computes a different result in the dynamic
  // configuration only.
  logic [DSP_XLEN-1:0]  ins_s1_sel, ins_s2_sel;
`ifdef MOSAIC_FAB_MUTANT_DYN_SWAP_SRC
  assign ins_s1_sel = fab_dyn ? s2_val_sel : s1_val_sel;
  assign ins_s2_sel = fab_dyn ? s1_val_sel : s2_val_sel;
`else
  assign ins_s1_sel = s1_val_sel;
  assign ins_s2_sel = s2_val_sel;
`endif

  always_comb begin
    ins_uop_v     = head.id;
    ins_meta_v    = head.meta;
    ins_imm_v     = head.imm;
    // The issue queue's destination tag 0 means "no physical register" -- tag 0
    // is x0's committed mapping and rename never allocates it -- which is the
    // same convention the cluster uses to flag the completion x0.
    ins_dst_tag_v = head.dst_x0 ? {DSP_TAG_W{1'b0}} : head.dst_tag;
    ins_dst_gen_v = head.dst_x0 ? {DSP_IGEN_W{1'b0}} : head.dst_gen;
  end

  // Which cluster each lane's insert bus carries this cycle. Lane 1 can only
  // take a cluster that lane 0 is not taking this cycle (its own cluster is
  // free, or lane 0 is a memory/system macro using its own port), and the two
  // lanes are therefore never both driven into the same cluster's queue: the
  // rule the two-cluster machine expressed as "not the same bit" is "not the
  // same index" here, and `h1_ins_ok` already enforces it.
  logic c_from_h1 [0:DSP_CLUSTERS-1];
  logic c1_from_h1 [0:DSP_CLUSTERS-1];
  for (genvar c = 0; c < DSP_CLUSTERS; c++) begin : g_ins_bus
    assign c_from_h1[c]  = head1_fire && !head1_is_mem && !h1_uses_ins1 && (h1_cluster_eff == DSP_CLS_W'(c));
    assign c1_from_h1[c] = DSP_DUAL_CLU_INS && head1_fire && !head1_is_mem && h1_uses_ins1 && (h1_cluster_eff == DSP_CLS_W'(c));
    always_comb begin
      logic        from_hx_v, from_hx1_v;
      /* verilator lint_off UNUSEDSIGNAL */
      disp_ent_t   hx_sel_ent_v, hx1_sel_ent_v;
      /* verilator lint_on UNUSEDSIGNAL */
      logic        hx_sel_s1_rdy_v, hx_sel_s2_rdy_v, hx_sel_s3_rdy_v;
      logic [DSP_XLEN-1:0] hx_sel_s1_val_v, hx_sel_s2_val_v, hx_sel_s3_val_v;
      logic        hx1_sel_s1_rdy_v, hx1_sel_s2_rdy_v, hx1_sel_s3_rdy_v;
      logic [DSP_XLEN-1:0] hx1_sel_s1_val_v, hx1_sel_s2_val_v, hx1_sel_s3_val_v;
      from_hx_v        = 1'b0;
      from_hx1_v       = 1'b0;
      hx_sel_ent_v     = '0;
      hx1_sel_ent_v    = '0;
      hx_sel_s1_rdy_v  = 1'b0; hx_sel_s2_rdy_v  = 1'b0; hx_sel_s3_rdy_v  = 1'b0;
      hx_sel_s1_val_v  = '0;   hx_sel_s2_val_v  = '0;   hx_sel_s3_val_v  = '0;
      hx1_sel_s1_rdy_v = 1'b0; hx1_sel_s2_rdy_v = 1'b0; hx1_sel_s3_rdy_v = 1'b0;
      hx1_sel_s1_val_v = '0;   hx1_sel_s2_val_v = '0;   hx1_sel_s3_val_v = '0;
      if (DSP_EXTRA_ISS > 0) begin
        for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
          if (hx_clu_fire[e] && (hx_cluster_eff[e] == DSP_CLS_W'(c))) begin
            if (!hx_clu_slot1[e]) begin
              from_hx_v       = 1'b1;
              hx_sel_ent_v    = hx_ent[e];
              hx_sel_s1_rdy_v = hx_s1_rdy[e];
              hx_sel_s2_rdy_v = hx_s2_rdy[e];
              hx_sel_s3_rdy_v = hx_s3_rdy[e];
              hx_sel_s1_val_v = hx_s1_val[e];
              hx_sel_s2_val_v = hx_s2_val[e];
              hx_sel_s3_val_v = hx_s3_val[e];
            end else begin
              from_hx1_v       = 1'b1;
              hx1_sel_ent_v    = hx_ent[e];
              hx1_sel_s1_rdy_v = hx_s1_rdy[e];
              hx1_sel_s2_rdy_v = hx_s2_rdy[e];
              hx1_sel_s3_rdy_v = hx_s3_rdy[e];
              hx1_sel_s1_val_v = hx_s1_val[e];
              hx1_sel_s2_val_v = hx_s2_val[e];
              hx1_sel_s3_val_v = hx_s3_val[e];
            end
          end
        end
      end

      c_ins_valid[c]     = c_from_h1[c] || from_hx_v ||
                           (ins_ok_cluster && (fab_cluster_eff == DSP_CLS_W'(c)));
      c_ins_uop[c]       = from_hx_v ? hx_sel_ent_v.id   : (c_from_h1[c] ? head1.id   : ins_uop_v);
      c_ins_meta[c]      = from_hx_v ? hx_sel_ent_v.meta : (c_from_h1[c] ? head1.meta : ins_meta_v);
      c_ins_imm[c]       = from_hx_v ? hx_sel_ent_v.imm  : (c_from_h1[c] ? head1.imm  : ins_imm_v);
      c_ins_src1_tag[c]  = from_hx_v ? hx_sel_ent_v.s1_tag : (c_from_h1[c] ? head1.s1_tag : head.s1_tag);
      c_ins_src1_gen[c]  = from_hx_v ? hx_sel_ent_v.s1_gen : (c_from_h1[c] ? head1.s1_gen : head.s1_gen);
      c_ins_src1_ready[c] = from_hx_v ? hx_sel_s1_rdy_v : (c_from_h1[c] ? h1_s1_rdy
                                   : (head.s1_x0 || head.s1_const || operand_held_q[0] || s1_wu_hit_c || rq_written[0]));
      c_ins_src1_val[c]  = from_hx_v ? hx_sel_s1_val_v : (c_from_h1[c] ? h1_s1_val
                                  : (head.s1_const ? head.s1_cval
                                     : (head.s1_x0 ? {DSP_XLEN{1'b0}} : ins_s1_sel)));
      c_ins_src2_tag[c]  = from_hx_v ? hx_sel_ent_v.s2_tag : (c_from_h1[c] ? head1.s2_tag : head.s2_tag);
      c_ins_src2_gen[c]  = from_hx_v ? hx_sel_ent_v.s2_gen : (c_from_h1[c] ? head1.s2_gen : head.s2_gen);
      c_ins_src2_ready[c] = from_hx_v ? hx_sel_s2_rdy_v : (c_from_h1[c] ? h1_s2_rdy
                                   : (head.s2_x0 || head.s2_const || operand_held_q[1] || s2_wu_hit_c || rq_written[1]));
      c_ins_src2_val[c]  = from_hx_v ? hx_sel_s2_val_v : (c_from_h1[c] ? h1_s2_val
                                  : (head.s2_const ? head.s2_cval
                                     : (head.s2_x0 ? {DSP_XLEN{1'b0}} : ins_s2_sel)));
      c_ins_src3_tag[c] = from_hx_v ? hx_sel_ent_v.s3_tag : (c_from_h1[c] ? head1.s3_tag : head.s3_tag);
      c_ins_src3_gen[c] = from_hx_v ? hx_sel_ent_v.s3_gen : (c_from_h1[c] ? head1.s3_gen : head.s3_gen);
      c_ins_src3_ready[c] = from_hx_v ? hx_sel_s3_rdy_v : (c_from_h1[c] ? h1_s3_rdy :
                        (!head.meta.uses_rs3 || head.s3_x0 || head.s3_const || operand_held_q[2] || s3_wu_hit_c || rq_written[2]));
      c_ins_src3_val[c] = from_hx_v ? hx_sel_s3_val_v : (c_from_h1[c] ? h1_s3_val :
                      ((!head.meta.uses_rs3 || head.s3_x0 || head.s3_const) ? '0 : s3_val_sel));
      c_ins_dst_tag[c]   = from_hx_v
                           ? (hx_sel_ent_v.dst_x0 ? {DSP_TAG_W{1'b0}} : hx_sel_ent_v.dst_tag)
                           : (c_from_h1[c]
                              ? (head1.dst_x0 ? {DSP_TAG_W{1'b0}} : head1.dst_tag)
                              : ins_dst_tag_v);
      c_ins_dst_gen[c]   = from_hx_v
                           ? (hx_sel_ent_v.dst_x0 ? {DSP_IGEN_W{1'b0}} : hx_sel_ent_v.dst_gen)
                           : (c_from_h1[c]
                              ? (head1.dst_x0 ? {DSP_IGEN_W{1'b0}} : head1.dst_gen)
                              : ins_dst_gen_v);

      c_ins1_valid[c]      = DSP_DUAL_CLU_INS && (c1_from_h1[c] || from_hx1_v);
      c_ins1_uop[c]        = from_hx1_v ? hx1_sel_ent_v.id   : head1.id;
      c_ins1_meta[c]       = from_hx1_v ? hx1_sel_ent_v.meta : head1.meta;
      c_ins1_imm[c]        = from_hx1_v ? hx1_sel_ent_v.imm  : head1.imm;
      c_ins1_src1_tag[c]   = from_hx1_v ? hx1_sel_ent_v.s1_tag : head1.s1_tag;
      c_ins1_src1_gen[c]   = from_hx1_v ? hx1_sel_ent_v.s1_gen : head1.s1_gen;
      c_ins1_src1_ready[c] = from_hx1_v ? hx1_sel_s1_rdy_v : h1_s1_rdy;
      c_ins1_src1_val[c]   = from_hx1_v ? hx1_sel_s1_val_v : h1_s1_val;
      c_ins1_src2_tag[c]   = from_hx1_v ? hx1_sel_ent_v.s2_tag : head1.s2_tag;
      c_ins1_src2_gen[c]   = from_hx1_v ? hx1_sel_ent_v.s2_gen : head1.s2_gen;
      c_ins1_src2_ready[c] = from_hx1_v ? hx1_sel_s2_rdy_v : h1_s2_rdy;
      c_ins1_src2_val[c]   = from_hx1_v ? hx1_sel_s2_val_v : h1_s2_val;
      c_ins1_src3_tag[c]   = from_hx1_v ? hx1_sel_ent_v.s3_tag : head1.s3_tag;
      c_ins1_src3_gen[c]   = from_hx1_v ? hx1_sel_ent_v.s3_gen : head1.s3_gen;
      c_ins1_src3_ready[c] = from_hx1_v ? hx1_sel_s3_rdy_v : h1_s3_rdy;
      c_ins1_src3_val[c]   = from_hx1_v ? hx1_sel_s3_val_v : h1_s3_val;
      c_ins1_dst_tag[c]    = from_hx1_v
                             ? (hx1_sel_ent_v.dst_x0 ? {DSP_TAG_W{1'b0}} : hx1_sel_ent_v.dst_tag)
                             : (head1.dst_x0 ? {DSP_TAG_W{1'b0}} : head1.dst_tag);
      c_ins1_dst_gen[c]    = from_hx1_v
                             ? (hx1_sel_ent_v.dst_x0 ? {DSP_IGEN_W{1'b0}} : hx1_sel_ent_v.dst_gen)
                             : (head1.dst_x0 ? {DSP_IGEN_W{1'b0}} : head1.dst_gen);
    end
  end

`ifndef MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER
  always_ff @(posedge clk) begin
    if (rst || recovering || pflush_valid_i) begin
      prev_dst_valid_q   <= 1'b0;
      prev_dst_tag_q     <= {DSP_TAG_W{1'b0}};
      prev_dst_gen_q     <= {DSP_IGEN_W{1'b0}};
      prev_dst_cluster_q <= {DSP_CLS_W{1'b0}};
    end else begin
      if (ins_ok_cluster && !head_is_shared_c && !head.sys && !head.vec &&
          !head.dst_x0 && (head.dst_tag != {DSP_TAG_W{1'b0}}) &&
          ((head.meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
           (head.meta.class_ == mosaic_uop_pkg::UOP_BRANCH))) begin
        prev_dst_valid_q   <= 1'b1;
        prev_dst_tag_q     <= head.dst_tag;
        prev_dst_gen_q     <= head.dst_gen;
        prev_dst_cluster_q <= fab_cluster_eff;
      end
      if (head1_fire && !head1_is_mem && !head1.sys && !head1.vec &&
          !head1.dst_x0 && (head1.dst_tag != {DSP_TAG_W{1'b0}}) &&
          ((head1.meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
           (head1.meta.class_ == mosaic_uop_pkg::UOP_BRANCH))) begin
        prev_dst_valid_q   <= 1'b1;
        prev_dst_tag_q     <= head1.dst_tag;
        prev_dst_gen_q     <= head1.dst_gen;
        prev_dst_cluster_q <= h1_cluster_eff;
      end
      if (DSP_DUAL_CLU_INS) begin
        for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
          if (hx_clu_fire[e] && !hx_ent[e].dst_x0 && (hx_ent[e].dst_tag != {DSP_TAG_W{1'b0}}) &&
              ((hx_ent[e].meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
               (hx_ent[e].meta.class_ == mosaic_uop_pkg::UOP_BRANCH))) begin
            prev_dst_valid_q   <= 1'b1;
            prev_dst_tag_q     <= hx_ent[e].dst_tag;
            prev_dst_gen_q     <= hx_ent[e].dst_gen;
            prev_dst_cluster_q <= hx_cluster_eff[e];
          end
        end
      end else if (DSP_EXTRA_ISS > 0) begin
        for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
          if (hx_clu_fire[e] && !hx_ent[e].dst_x0 && (hx_ent[e].dst_tag != {DSP_TAG_W{1'b0}}) &&
              ((hx_ent[e].meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
               (hx_ent[e].meta.class_ == mosaic_uop_pkg::UOP_BRANCH))) begin
            prev_dst_valid_q   <= 1'b1;
            prev_dst_tag_q     <= hx_ent[e].dst_tag;
            prev_dst_gen_q     <= hx_ent[e].dst_gen;
            prev_dst_cluster_q <= hx_cluster_eff[e];
          end
        end
      end
    end
  end
`endif

  // --------------------------------------------------------------------------
  // Memory insert bus
  // --------------------------------------------------------------------------
  // The address is presented as base and offset, not as a sum: the LSU owns the
  // one adder, so the address the strobes come from, the address the misalign
  // check tests and the address the fault reports cannot disagree. `head.imm` is
  // the decoded immediate for both classes; a load's slot 2 is the ready
  // constant it was folded into, a store's slot 2 is the payload.
  function automatic logic [DSP_XLEN-1:0] fus_eff_base(
      input logic [DSP_XLEN-1:0] s1v,
      input logic [DSP_XLEN-1:0] s2v,
      input logic [1:0]          shamt,
      input logic                sh_uw,
      input logic                addi_st,
      input logic [11:0]         imm0
  );
    logic [DSP_XLEN-1:0] idx_v;
    idx_v = sh_uw ? {{(DSP_XLEN-32){1'b0}}, s1v[31:0]} : s1v;
    if (addi_st) begin
      fus_eff_base = s1v + {{(DSP_XLEN-12){imm0[11]}}, imm0};
    end else begin
      case (shamt)
        2'd1:    fus_eff_base = (idx_v << 1) + s2v;
        2'd2:    fus_eff_base = (idx_v << 2) + s2v;
        2'd3:    fus_eff_base = (idx_v << 3) + s2v;
        default: fus_eff_base = s1v;
      endcase
    end
  endfunction

  function automatic logic [DSP_XLEN-1:0] fus_st_alu_fn(
      input logic [DSP_XLEN-1:0] a,
      input logic [11:0]         imm12,
      input mosaic_pkg::alu_op_e op
  );
    logic [DSP_XLEN-1:0] b;
    logic [31:0]         w_res;
    b = {{(DSP_XLEN-12){imm12[11]}}, imm12};
    case (op)
      mosaic_pkg::ALU_ADD:    fus_st_alu_fn = a + b;
      mosaic_pkg::ALU_ADDW:   begin w_res = a[31:0] + b[31:0]; fus_st_alu_fn = {{32{w_res[31]}}, w_res}; end
      mosaic_pkg::ALU_AND:    fus_st_alu_fn = a & b;
      mosaic_pkg::ALU_OR:     fus_st_alu_fn = a | b;
      mosaic_pkg::ALU_XOR:    fus_st_alu_fn = a ^ b;
      mosaic_pkg::ALU_SLL:    fus_st_alu_fn = a << b[5:0];
      mosaic_pkg::ALU_SRL:    fus_st_alu_fn = a >> b[5:0];
      mosaic_pkg::ALU_SRA:    fus_st_alu_fn = $unsigned($signed(a) >>> b[5:0]);
      mosaic_pkg::ALU_SLLW:   begin w_res = a[31:0] << b[4:0]; fus_st_alu_fn = {{32{w_res[31]}}, w_res}; end
      mosaic_pkg::ALU_SRLW:   begin w_res = a[31:0] >> b[4:0]; fus_st_alu_fn = {{32{w_res[31]}}, w_res}; end
      mosaic_pkg::ALU_SRAW:   begin w_res = $unsigned($signed(a[31:0]) >>> b[4:0]); fus_st_alu_fn = {{32{w_res[31]}}, w_res}; end
      mosaic_pkg::ALU_SLT:    fus_st_alu_fn = ($signed(a) < $signed(b)) ? 64'd1 : 64'd0;
      mosaic_pkg::ALU_SLTU:   fus_st_alu_fn = (a < b) ? 64'd1 : 64'd0;
      mosaic_pkg::ALU_SEXT_B: fus_st_alu_fn = {{56{a[7]}}, a[7:0]};
      mosaic_pkg::ALU_SEXT_H: fus_st_alu_fn = {{48{a[15]}}, a[15:0]};
      mosaic_pkg::ALU_ZEXT_H: fus_st_alu_fn = {48'd0, a[15:0]};
      default:                fus_st_alu_fn = a + b;
    endcase
  endfunction

  function automatic logic fus_st_br_cmp_fn(
      input logic [DSP_XLEN-1:0] s1v,
      input logic [DSP_XLEN-1:0] s2v,
      input logic [DSP_XLEN-1:0] s3v,
      input logic [1:0]          s1_sel,
      input logic [1:0]          s2_sel,
      input logic [2:0]          funct
  );
    logic [DSP_XLEN-1:0] lhs, rhs;
    lhs = (s1_sel == 2'd1) ? s1v : ((s1_sel == 2'd2) ? s2v : ((s1_sel == 2'd3) ? s3v : {DSP_XLEN{1'b0}}));
    rhs = (s2_sel == 2'd1) ? s1v : ((s2_sel == 2'd2) ? s2v : ((s2_sel == 2'd3) ? s3v : {DSP_XLEN{1'b0}}));
    case (funct)
      3'b000:  fus_st_br_cmp_fn = (lhs == rhs);
      3'b001:  fus_st_br_cmp_fn = (lhs != rhs);
      3'b100:  fus_st_br_cmp_fn = ($signed(lhs) < $signed(rhs));
      3'b101:  fus_st_br_cmp_fn = ($signed(lhs) >= $signed(rhs));
      3'b110:  fus_st_br_cmp_fn = (lhs < rhs);
      3'b111:  fus_st_br_cmp_fn = (lhs >= rhs);
      default: fus_st_br_cmp_fn = 1'b0;
    endcase
  endfunction

  always_comb begin
    logic        hx_mem_hit_v;
    /* verilator lint_off UNUSEDSIGNAL */
    disp_ent_t   hx_mem_ent_v;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        hx_mem_st_v, hx_mem_s2_rdy_v, hx_mem_s3_rdy_v;
    logic [DSP_XLEN-1:0] hx_mem_s1_v, hx_mem_s2_v, hx_mem_s3_v;
    logic [DSP_XLEN-1:0] raw_s1_v, raw_s2_v, raw_s3_v, st_alu_v;
    hx_mem_hit_v    = 1'b0;
    hx_mem_ent_v    = '0;
    hx_mem_st_v     = 1'b0;
    hx_mem_s2_rdy_v = 1'b0;
    hx_mem_s3_rdy_v = 1'b0;
    hx_mem_s1_v     = '0;
    hx_mem_s2_v     = '0;
    hx_mem_s3_v     = '0;
    raw_s1_v        = '0;
    raw_s2_v        = '0;
    raw_s3_v        = '0;
    st_alu_v        = '0;
    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_mem_offer[e]) begin
          hx_mem_hit_v    = 1'b1;
          hx_mem_ent_v    = hx_ent[e];
          hx_mem_st_v     = hx_is_store[e];
          hx_mem_s2_rdy_v = hx_s2_rdy[e];
          hx_mem_s3_rdy_v = hx_s3_rdy[e];
          hx_mem_s1_v     = hx_s1_val[e];
          hx_mem_s2_v     = hx_s2_val[e];
          hx_mem_s3_v     = hx_s3_val[e];
        end
      end
    end
    if (agu0_mem_offer) begin
      raw_s1_v             = agu_s1_val_eff[0];
      raw_s2_v             = agu_s2_val_eff[0];
      raw_s3_v             = agu_s3_val_eff[0];
      st_alu_v             = fus_st_alu_fn(agu_ent_q[0].meta.fus_st_post_alu ? raw_s3_v : raw_s2_v,
                                           agu_ent_q[0].meta.fus_aux_imm12, agu_ent_q[0].meta.alu_op);
      mem_ins_is_store     = agu0_is_store;
      mem_ins_id           = agu_ent_q[0].id;
      mem_ins_base         = fus_eff_base(raw_s1_v, raw_s2_v, agu_ent_q[0].meta.fus_shamt,
                                          agu_ent_q[0].meta.fus_sh_uw,
                                          agu_ent_q[0].meta.fus_addi_st, agu_ent_q[0].meta.fus_imm0);
      mem_ins_imm          = agu_ent_q[0].imm;
      mem_ins_size         = agu_ent_q[0].meta.mem_size;
      mem_ins_signed       = agu_ent_q[0].meta.mem_signed;
      mem_ins_is_amo       = agu_ent_q[0].meta.is_amo;
      mem_ins_amo_op       = agu_ent_q[0].meta.amo_op;
      mem_ins_amo_aq       = agu_ent_q[0].meta.amo_aq;
      mem_ins_amo_rl       = agu_ent_q[0].meta.amo_rl;
      mem_ins_is_lr        = agu_ent_q[0].meta.is_lr;
      mem_ins_is_sc        = agu_ent_q[0].meta.is_sc;
      mem_ins_data         = agu_ent_q[0].meta.fus_st_alu_data ? st_alu_v
                             : (agu_ent_q[0].meta.fus_st_uses_s3 ? raw_s3_v : raw_s2_v);
      mem_ins_st_wb_val_o  = (agu_ent_q[0].meta.fus_st_alu_data || agu_ent_q[0].meta.fus_st_post_alu)
                             ? st_alu_v : mem_ins_base;
      mem_ins_br_valid_o   = agu0_is_store && agu_ent_q[0].meta.fus_st_br;
      mem_ins_br_taken_o   = fus_st_br_cmp_fn(raw_s1_v, raw_s2_v, raw_s3_v,
                                              agu_ent_q[0].meta.fus_br_s1_sel,
                                              agu_ent_q[0].meta.fus_br_s2_sel,
                                              agu_ent_q[0].meta.br_funct);
      mem_ins_dst_x0       = (agu0_is_store && !agu_ent_q[0].meta.fus_st_wb) || agu_ent_q[0].dst_x0;
      mem_ins_dst_tag      = (agu0_is_store && !agu_ent_q[0].meta.fus_st_wb) ? {DSP_TAG_W{1'b0}} : agu_ent_q[0].dst_tag;
      mem_ins_dst_gen      = (agu0_is_store && !agu_ent_q[0].meta.fus_st_wb) ? {DSP_IGEN_W{1'b0}} : agu_ent_q[0].dst_gen;
      mem_ins_data_valid_o = !agu0_is_store || agu_ent_q[0].meta.fus_st_alu_data ||
                             (agu_ent_q[0].meta.fus_st_uses_s3 ? agu_s3_rdy_eff[0] : agu_s2_rdy_eff[0]);
      mem_ins_data_tag_o   = agu_ent_q[0].meta.fus_st_uses_s3 ? agu_ent_q[0].s3_tag : agu_ent_q[0].s2_tag;
      mem_ins_data_gen_o   = agu_ent_q[0].meta.fus_st_uses_s3 ? agu_ent_q[0].s3_gen : agu_ent_q[0].s2_gen;
      mem_ins_aux_wb_valid_o = !agu0_is_store && agu_ent_q[0].meta.fus_ld_aux_wb && (agu_ent_q[0].meta.fus_dst2_tag != '0);
      mem_ins_aux_wb_tag_o   = agu_ent_q[0].meta.fus_dst2_tag;
      mem_ins_aux_wb_gen_o   = agu_ent_q[0].meta.fus_dst2_gen[DSP_IGEN_W-1:0];
      mem_ins_aux_wb_val_o   = agu_ent_q[0].meta.fus_ld_post_alu ? st_alu_v : mem_ins_base;
    end else if (hx_mem_hit_v) begin
      raw_s1_v             = hx_mem_ent_v.s1_const ? hx_mem_ent_v.s1_cval
                             : (hx_mem_ent_v.s1_x0 ? {DSP_XLEN{1'b0}} : hx_mem_s1_v);
      raw_s2_v             = hx_mem_ent_v.s2_const ? hx_mem_ent_v.s2_cval
                             : (hx_mem_ent_v.s2_x0 ? {DSP_XLEN{1'b0}} : hx_mem_s2_v);
      raw_s3_v             = (hx_mem_ent_v.s3_const || hx_mem_ent_v.s3_x0)
                             ? {DSP_XLEN{1'b0}} : hx_mem_s3_v;
      st_alu_v             = fus_st_alu_fn(hx_mem_ent_v.meta.fus_st_post_alu ? raw_s3_v : raw_s2_v,
                                           hx_mem_ent_v.meta.fus_aux_imm12, hx_mem_ent_v.meta.alu_op);
      mem_ins_is_store     = hx_mem_st_v;
      mem_ins_id           = hx_mem_ent_v.id;
      mem_ins_base         = fus_eff_base(raw_s1_v, raw_s2_v, hx_mem_ent_v.meta.fus_shamt,
                                          hx_mem_ent_v.meta.fus_sh_uw,
                                          hx_mem_ent_v.meta.fus_addi_st, hx_mem_ent_v.meta.fus_imm0);
      mem_ins_imm          = hx_mem_ent_v.imm;
      mem_ins_size         = hx_mem_ent_v.meta.mem_size;
      mem_ins_signed       = hx_mem_ent_v.meta.mem_signed;
      mem_ins_is_amo       = hx_mem_ent_v.meta.is_amo;
      mem_ins_amo_op       = hx_mem_ent_v.meta.amo_op;
      mem_ins_amo_aq       = hx_mem_ent_v.meta.amo_aq;
      mem_ins_amo_rl       = hx_mem_ent_v.meta.amo_rl;
      mem_ins_is_lr        = hx_mem_ent_v.meta.is_lr;
      mem_ins_is_sc        = hx_mem_ent_v.meta.is_sc;
      mem_ins_data         = hx_mem_ent_v.meta.fus_st_alu_data ? st_alu_v
                             : (hx_mem_ent_v.meta.fus_st_uses_s3 ? raw_s3_v : raw_s2_v);
      mem_ins_st_wb_val_o  = (hx_mem_ent_v.meta.fus_st_alu_data || hx_mem_ent_v.meta.fus_st_post_alu)
                             ? st_alu_v : mem_ins_base;
      mem_ins_br_valid_o   = hx_mem_st_v && hx_mem_ent_v.meta.fus_st_br;
      mem_ins_br_taken_o   = fus_st_br_cmp_fn(raw_s1_v, raw_s2_v, raw_s3_v,
                                              hx_mem_ent_v.meta.fus_br_s1_sel,
                                              hx_mem_ent_v.meta.fus_br_s2_sel,
                                              hx_mem_ent_v.meta.br_funct);
      mem_ins_dst_x0       = (hx_mem_st_v && !hx_mem_ent_v.meta.fus_st_wb) || hx_mem_ent_v.dst_x0;
      mem_ins_dst_tag      = (hx_mem_st_v && !hx_mem_ent_v.meta.fus_st_wb) ? {DSP_TAG_W{1'b0}} : hx_mem_ent_v.dst_tag;
      mem_ins_dst_gen      = (hx_mem_st_v && !hx_mem_ent_v.meta.fus_st_wb) ? {DSP_IGEN_W{1'b0}} : hx_mem_ent_v.dst_gen;
      mem_ins_data_valid_o = !hx_mem_st_v || hx_mem_ent_v.meta.fus_st_alu_data ||
                             (hx_mem_ent_v.meta.fus_st_uses_s3 ? hx_mem_s3_rdy_v : hx_mem_s2_rdy_v);
      mem_ins_data_tag_o   = hx_mem_ent_v.meta.fus_st_uses_s3 ? hx_mem_ent_v.s3_tag : hx_mem_ent_v.s2_tag;
      mem_ins_data_gen_o   = hx_mem_ent_v.meta.fus_st_uses_s3 ? hx_mem_ent_v.s3_gen : hx_mem_ent_v.s2_gen;
      mem_ins_aux_wb_valid_o = !hx_mem_st_v && hx_mem_ent_v.meta.fus_ld_aux_wb && (hx_mem_ent_v.meta.fus_dst2_tag != '0);
      mem_ins_aux_wb_tag_o   = hx_mem_ent_v.meta.fus_dst2_tag;
      mem_ins_aux_wb_gen_o   = hx_mem_ent_v.meta.fus_dst2_gen[DSP_IGEN_W-1:0];
      mem_ins_aux_wb_val_o   = hx_mem_ent_v.meta.fus_ld_post_alu ? st_alu_v : mem_ins_base;
    end else if (h1_mem_offer_c) begin
      raw_s1_v             = head1.s1_const ? head1.s1_cval
                             : (head1.s1_x0 ? {DSP_XLEN{1'b0}} : h1_s1_val);
      raw_s2_v             = head1.s2_const ? head1.s2_cval
                             : (head1.s2_x0 ? {DSP_XLEN{1'b0}} : h1_s2_val);
      raw_s3_v             = (head1.s3_const || head1.s3_x0)
                             ? {DSP_XLEN{1'b0}} : h1_s3_val;
      st_alu_v             = fus_st_alu_fn(head1.meta.fus_st_post_alu ? raw_s3_v : raw_s2_v,
                                           head1.meta.fus_aux_imm12, head1.meta.alu_op);
      mem_ins_is_store     = head1_is_store;
      mem_ins_id           = head1.id;
      mem_ins_base         = fus_eff_base(raw_s1_v, raw_s2_v, head1.meta.fus_shamt,
                                          head1.meta.fus_sh_uw,
                                          head1.meta.fus_addi_st, head1.meta.fus_imm0);
      mem_ins_imm          = head1.imm;
      mem_ins_size         = head1.meta.mem_size;
      mem_ins_signed       = head1.meta.mem_signed;
      mem_ins_is_amo       = head1.meta.is_amo;
      mem_ins_amo_op       = head1.meta.amo_op;
      mem_ins_amo_aq       = head1.meta.amo_aq;
      mem_ins_amo_rl       = head1.meta.amo_rl;
      mem_ins_is_lr        = head1.meta.is_lr;
      mem_ins_is_sc        = head1.meta.is_sc;
      mem_ins_data         = head1.meta.fus_st_alu_data ? st_alu_v
                             : (head1.meta.fus_st_uses_s3 ? raw_s3_v : raw_s2_v);
      mem_ins_st_wb_val_o  = (head1.meta.fus_st_alu_data || head1.meta.fus_st_post_alu)
                             ? st_alu_v : mem_ins_base;
      mem_ins_br_valid_o   = head1_is_store && head1.meta.fus_st_br;
      mem_ins_br_taken_o   = fus_st_br_cmp_fn(raw_s1_v, raw_s2_v, raw_s3_v,
                                              head1.meta.fus_br_s1_sel,
                                              head1.meta.fus_br_s2_sel,
                                              head1.meta.br_funct);
      mem_ins_dst_x0       = (head1_is_store && !head1.meta.fus_st_wb) || head1.dst_x0;
      mem_ins_dst_tag      = (head1_is_store && !head1.meta.fus_st_wb) ? {DSP_TAG_W{1'b0}} : head1.dst_tag;
      mem_ins_dst_gen      = (head1_is_store && !head1.meta.fus_st_wb) ? {DSP_IGEN_W{1'b0}} : head1.dst_gen;
      mem_ins_data_valid_o = !head1_is_store || head1.meta.fus_st_alu_data ||
                             (head1.meta.fus_st_uses_s3 ? h1_s3_rdy : h1_s2_rdy);
      mem_ins_data_tag_o   = head1.meta.fus_st_uses_s3 ? head1.s3_tag : head1.s2_tag;
      mem_ins_data_gen_o   = head1.meta.fus_st_uses_s3 ? head1.s3_gen : head1.s2_gen;
      mem_ins_aux_wb_valid_o = !head1_is_store && head1.meta.fus_ld_aux_wb && (head1.meta.fus_dst2_tag != '0);
      mem_ins_aux_wb_tag_o   = head1.meta.fus_dst2_tag;
      mem_ins_aux_wb_gen_o   = head1.meta.fus_dst2_gen[DSP_IGEN_W-1:0];
      mem_ins_aux_wb_val_o   = head1.meta.fus_ld_post_alu ? st_alu_v : mem_ins_base;
    end else begin
      raw_s1_v             = head.s1_const ? head.s1_cval
                             : (head.s1_x0 ? {DSP_XLEN{1'b0}} : s1_val_sel);
      raw_s2_v             = head.s2_const ? head.s2_cval
                             : (head.s2_x0 ? {DSP_XLEN{1'b0}} : s2_val_sel);
      raw_s3_v             = (head.s3_const || head.s3_x0)
                             ? {DSP_XLEN{1'b0}} : s3_val_sel;
      st_alu_v             = fus_st_alu_fn(head.meta.fus_st_post_alu ? raw_s3_v : raw_s2_v,
                                           head.meta.fus_aux_imm12, head.meta.alu_op);
      mem_ins_is_store     = head_is_store;
      mem_ins_id           = head.id;
      mem_ins_base         = fus_eff_base(raw_s1_v, raw_s2_v, head.meta.fus_shamt,
                                          head.meta.fus_sh_uw,
                                          head.meta.fus_addi_st, head.meta.fus_imm0);
      mem_ins_imm          = head.imm;
      mem_ins_size         = head.meta.mem_size;
      mem_ins_signed       = head.meta.mem_signed;
      mem_ins_is_amo       = head.meta.is_amo;
      mem_ins_amo_op       = head.meta.amo_op;
      mem_ins_amo_aq       = head.meta.amo_aq;
      mem_ins_amo_rl       = head.meta.amo_rl;
      mem_ins_is_lr        = head.meta.is_lr;
      mem_ins_is_sc        = head.meta.is_sc;
      mem_ins_data         = head.meta.fus_st_alu_data ? st_alu_v
                             : (head.meta.fus_st_uses_s3 ? raw_s3_v : raw_s2_v);
      mem_ins_st_wb_val_o  = (head.meta.fus_st_alu_data || head.meta.fus_st_post_alu)
                             ? st_alu_v : mem_ins_base;
      mem_ins_br_valid_o   = head_is_store && head.meta.fus_st_br;
      mem_ins_br_taken_o   = fus_st_br_cmp_fn(raw_s1_v, raw_s2_v, raw_s3_v,
                                              head.meta.fus_br_s1_sel,
                                              head.meta.fus_br_s2_sel,
                                              head.meta.br_funct);
      // A plain store writes no register; fused store patterns preserve rd0.
      mem_ins_dst_x0       = (head_is_store && !head.meta.fus_st_wb) || head.dst_x0;
      mem_ins_dst_tag      = (head_is_store && !head.meta.fus_st_wb) ? {DSP_TAG_W{1'b0}} : head.dst_tag;
      mem_ins_dst_gen      = (head_is_store && !head.meta.fus_st_wb) ? {DSP_IGEN_W{1'b0}} : head.dst_gen;
      mem_ins_data_valid_o = !head_is_store || head.meta.fus_st_alu_data ||
                             (head.meta.fus_st_uses_s3 ? s3_val_ready : s2_val_ready);
      mem_ins_data_tag_o   = head.meta.fus_st_uses_s3 ? head.s3_tag : head.s2_tag;
      mem_ins_data_gen_o   = head.meta.fus_st_uses_s3 ? head.s3_gen : head.s2_gen;
      mem_ins_aux_wb_valid_o = !head_is_store && head.meta.fus_ld_aux_wb && (head.meta.fus_dst2_tag != '0);
      mem_ins_aux_wb_tag_o   = head.meta.fus_dst2_tag;
      mem_ins_aux_wb_gen_o   = head.meta.fus_dst2_gen[DSP_IGEN_W-1:0];
      mem_ins_aux_wb_val_o   = head.meta.fus_ld_post_alu ? st_alu_v : mem_ins_base;
    end
  end

  always_comb begin
    logic        hx_mem2_hit_v;
    /* verilator lint_off UNUSEDSIGNAL */
    disp_ent_t   hx_mem2_ent_v;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        hx_mem2_st_v, hx_mem2_s2_rdy_v, hx_mem2_s3_rdy_v;
    logic [DSP_XLEN-1:0] hx_mem2_s1_v, hx_mem2_s2_v, hx_mem2_s3_v;
    logic [DSP_XLEN-1:0] raw2_s1_v, raw2_s2_v, raw2_s3_v, st2_alu_v;
    hx_mem2_hit_v    = 1'b0;
    hx_mem2_ent_v    = '0;
    hx_mem2_st_v     = 1'b0;
    hx_mem2_s2_rdy_v = 1'b0;
    hx_mem2_s3_rdy_v = 1'b0;
    hx_mem2_s1_v     = '0;
    hx_mem2_s2_v     = '0;
    hx_mem2_s3_v     = '0;
    raw2_s1_v        = '0;
    raw2_s2_v        = '0;
    raw2_s3_v        = '0;
    st2_alu_v        = '0;
    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_mem2_offer[e]) begin
          hx_mem2_hit_v    = 1'b1;
          hx_mem2_ent_v    = hx_ent[e];
          hx_mem2_st_v     = hx_is_store[e];
          hx_mem2_s2_rdy_v = hx_s2_rdy[e];
          hx_mem2_s3_rdy_v = hx_s3_rdy[e];
          hx_mem2_s1_v     = hx_s1_val[e];
          hx_mem2_s2_v     = hx_s2_val[e];
          hx_mem2_s3_v     = hx_s3_val[e];
        end
      end
    end
    if (agu1_mem2_offer) begin
      raw2_s1_v             = agu_s1_val_eff[1];
      raw2_s2_v             = agu_s2_val_eff[1];
      raw2_s3_v             = agu_s3_val_eff[1];
      st2_alu_v             = fus_st_alu_fn(agu_ent_q[1].meta.fus_st_post_alu ? raw2_s3_v : raw2_s2_v,
                                            agu_ent_q[1].meta.fus_aux_imm12, agu_ent_q[1].meta.alu_op);
      mem_ins2_is_store     = agu1_is_store;
      mem_ins2_id           = agu_ent_q[1].id;
      mem_ins2_base         = fus_eff_base(raw2_s1_v, raw2_s2_v, agu_ent_q[1].meta.fus_shamt,
                                           agu_ent_q[1].meta.fus_sh_uw,
                                           agu_ent_q[1].meta.fus_addi_st, agu_ent_q[1].meta.fus_imm0);
      mem_ins2_imm          = agu_ent_q[1].imm;
      mem_ins2_size         = agu_ent_q[1].meta.mem_size;
      mem_ins2_signed       = agu_ent_q[1].meta.mem_signed;
      mem_ins2_data         = agu_ent_q[1].meta.fus_st_alu_data ? st2_alu_v
                              : (agu_ent_q[1].meta.fus_st_uses_s3 ? raw2_s3_v : raw2_s2_v);
      mem_ins2_st_wb_val_o  = (agu_ent_q[1].meta.fus_st_alu_data || agu_ent_q[1].meta.fus_st_post_alu)
                              ? st2_alu_v : mem_ins2_base;
      mem_ins2_br_valid_o   = agu1_is_store && agu_ent_q[1].meta.fus_st_br;
      mem_ins2_br_taken_o   = fus_st_br_cmp_fn(raw2_s1_v, raw2_s2_v, raw2_s3_v,
                                               agu_ent_q[1].meta.fus_br_s1_sel,
                                               agu_ent_q[1].meta.fus_br_s2_sel,
                                               agu_ent_q[1].meta.br_funct);
      mem_ins2_dst_x0       = (agu1_is_store && !agu_ent_q[1].meta.fus_st_wb) || agu_ent_q[1].dst_x0;
      mem_ins2_dst_tag      = (agu1_is_store && !agu_ent_q[1].meta.fus_st_wb) ? {DSP_TAG_W{1'b0}} : agu_ent_q[1].dst_tag;
      mem_ins2_dst_gen      = (agu1_is_store && !agu_ent_q[1].meta.fus_st_wb) ? {DSP_IGEN_W{1'b0}} : agu_ent_q[1].dst_gen;
      mem_ins2_data_valid_o = !agu1_is_store || agu_ent_q[1].meta.fus_st_alu_data ||
                              (agu_ent_q[1].meta.fus_st_uses_s3 ? agu_s3_rdy_eff[1] : agu_s2_rdy_eff[1]);
      mem_ins2_data_tag_o   = agu_ent_q[1].meta.fus_st_uses_s3 ? agu_ent_q[1].s3_tag : agu_ent_q[1].s2_tag;
      mem_ins2_data_gen_o   = agu_ent_q[1].meta.fus_st_uses_s3 ? agu_ent_q[1].s3_gen : agu_ent_q[1].s2_gen;
    end else if (hx_mem2_hit_v) begin
      raw2_s1_v             = hx_mem2_ent_v.s1_const ? hx_mem2_ent_v.s1_cval
                              : (hx_mem2_ent_v.s1_x0 ? {DSP_XLEN{1'b0}} : hx_mem2_s1_v);
      raw2_s2_v             = hx_mem2_ent_v.s2_const ? hx_mem2_ent_v.s2_cval
                              : (hx_mem2_ent_v.s2_x0 ? {DSP_XLEN{1'b0}} : hx_mem2_s2_v);
      raw2_s3_v             = (hx_mem2_ent_v.s3_const || hx_mem2_ent_v.s3_x0)
                              ? {DSP_XLEN{1'b0}} : hx_mem2_s3_v;
      st2_alu_v             = fus_st_alu_fn(hx_mem2_ent_v.meta.fus_st_post_alu ? raw2_s3_v : raw2_s2_v,
                                            hx_mem2_ent_v.meta.fus_aux_imm12, hx_mem2_ent_v.meta.alu_op);
      mem_ins2_is_store     = hx_mem2_st_v;
      mem_ins2_id           = hx_mem2_ent_v.id;
      mem_ins2_base         = fus_eff_base(raw2_s1_v, raw2_s2_v, hx_mem2_ent_v.meta.fus_shamt,
                                           hx_mem2_ent_v.meta.fus_sh_uw,
                                           hx_mem2_ent_v.meta.fus_addi_st, hx_mem2_ent_v.meta.fus_imm0);
      mem_ins2_imm          = hx_mem2_ent_v.imm;
      mem_ins2_size         = hx_mem2_ent_v.meta.mem_size;
      mem_ins2_signed       = hx_mem2_ent_v.meta.mem_signed;
      mem_ins2_data         = hx_mem2_ent_v.meta.fus_st_alu_data ? st2_alu_v
                              : (hx_mem2_ent_v.meta.fus_st_uses_s3 ? raw2_s3_v : raw2_s2_v);
      mem_ins2_st_wb_val_o  = (hx_mem2_ent_v.meta.fus_st_alu_data || hx_mem2_ent_v.meta.fus_st_post_alu)
                              ? st2_alu_v : mem_ins2_base;
      mem_ins2_br_valid_o   = hx_mem2_st_v && hx_mem2_ent_v.meta.fus_st_br;
      mem_ins2_br_taken_o   = fus_st_br_cmp_fn(raw2_s1_v, raw2_s2_v, raw2_s3_v,
                                               hx_mem2_ent_v.meta.fus_br_s1_sel,
                                               hx_mem2_ent_v.meta.fus_br_s2_sel,
                                               hx_mem2_ent_v.meta.br_funct);
      mem_ins2_dst_x0       = (hx_mem2_st_v && !hx_mem2_ent_v.meta.fus_st_wb) || hx_mem2_ent_v.dst_x0;
      mem_ins2_dst_tag      = (hx_mem2_st_v && !hx_mem2_ent_v.meta.fus_st_wb) ? {DSP_TAG_W{1'b0}} : hx_mem2_ent_v.dst_tag;
      mem_ins2_dst_gen      = (hx_mem2_st_v && !hx_mem2_ent_v.meta.fus_st_wb) ? {DSP_IGEN_W{1'b0}} : hx_mem2_ent_v.dst_gen;
      mem_ins2_data_valid_o = !hx_mem2_st_v || hx_mem2_ent_v.meta.fus_st_alu_data ||
                              (hx_mem2_ent_v.meta.fus_st_uses_s3 ? hx_mem2_s3_rdy_v : hx_mem2_s2_rdy_v);
      mem_ins2_data_tag_o   = hx_mem2_ent_v.meta.fus_st_uses_s3 ? hx_mem2_ent_v.s3_tag : hx_mem2_ent_v.s2_tag;
      mem_ins2_data_gen_o   = hx_mem2_ent_v.meta.fus_st_uses_s3 ? hx_mem2_ent_v.s3_gen : hx_mem2_ent_v.s2_gen;
    end else begin
      raw2_s1_v             = head1.s1_const ? head1.s1_cval
                              : (head1.s1_x0 ? {DSP_XLEN{1'b0}} : h1_s1_val);
      raw2_s2_v             = head1.s2_const ? head1.s2_cval
                              : (head1.s2_x0 ? {DSP_XLEN{1'b0}} : h1_s2_val);
      raw2_s3_v             = (head1.s3_const || head1.s3_x0)
                              ? {DSP_XLEN{1'b0}} : h1_s3_val;
      st2_alu_v             = fus_st_alu_fn(head1.meta.fus_st_post_alu ? raw2_s3_v : raw2_s2_v,
                                            head1.meta.fus_aux_imm12, head1.meta.alu_op);
      mem_ins2_is_store     = head1_is_store;
      mem_ins2_id           = head1.id;
      mem_ins2_base         = fus_eff_base(raw2_s1_v, raw2_s2_v, head1.meta.fus_shamt,
                                           head1.meta.fus_sh_uw,
                                           head1.meta.fus_addi_st, head1.meta.fus_imm0);
      mem_ins2_imm          = head1.imm;
      mem_ins2_size         = head1.meta.mem_size;
      mem_ins2_signed       = head1.meta.mem_signed;
      mem_ins2_data         = head1.meta.fus_st_alu_data ? st2_alu_v
                              : (head1.meta.fus_st_uses_s3 ? raw2_s3_v : raw2_s2_v);
      mem_ins2_st_wb_val_o  = (head1.meta.fus_st_alu_data || head1.meta.fus_st_post_alu)
                              ? st2_alu_v : mem_ins2_base;
      mem_ins2_br_valid_o   = head1_is_store && head1.meta.fus_st_br;
      mem_ins2_br_taken_o   = fus_st_br_cmp_fn(raw2_s1_v, raw2_s2_v, raw2_s3_v,
                                               head1.meta.fus_br_s1_sel,
                                               head1.meta.fus_br_s2_sel,
                                               head1.meta.br_funct);
      mem_ins2_dst_x0       = (head1_is_store && !head1.meta.fus_st_wb) || head1.dst_x0;
      mem_ins2_dst_tag      = (head1_is_store && !head1.meta.fus_st_wb) ? {DSP_TAG_W{1'b0}} : head1.dst_tag;
      mem_ins2_dst_gen      = (head1_is_store && !head1.meta.fus_st_wb) ? {DSP_IGEN_W{1'b0}} : head1.dst_gen;
      mem_ins2_data_valid_o = !head1_is_store || head1.meta.fus_st_alu_data ||
                              (head1.meta.fus_st_uses_s3 ? h1_s3_rdy : h1_s2_rdy);
      mem_ins2_data_tag_o   = head1.meta.fus_st_uses_s3 ? head1.s3_tag : head1.s2_tag;
      mem_ins2_data_gen_o   = head1.meta.fus_st_uses_s3 ? head1.s3_gen : head1.s2_gen;
    end
  end

  // --------------------------------------------------------------------------
  // System insert bus
  // --------------------------------------------------------------------------
  // Everything the system unit needs to resolve this macro at the ROB head,
  // taken from the entry rather than re-decoded: the CSR address and operation,
  // the architectural-intent flags (does it read, does it write -- which are
  // not derivable from the opcode alone, because csrrw with rd == x0 reads
  // nothing and csrrs with rs1 == x0 writes nothing), the system instruction's
  // identity, the captured write operand and the destination identity.
  always_comb begin
    sys_ins_id         = head.id;
    sys_ins_csr_addr   = head.sys_csr_addr;
    sys_ins_csr_op     = head.sys_csr_op;
    sys_ins_csr_reads  = head.sys_csr_reads;
    sys_ins_csr_writes = head.sys_csr_writes;
    sys_ins_is_ecall   = head.sys_ecall;
    sys_ins_is_ebreak  = head.sys_ebreak;
    sys_ins_is_mret    = head.sys_mret;
    sys_ins_is_sret    = head.sys_sret;
    sys_ins_is_wfi     = head.sys_wfi;
    sys_ins_is_fetch_fault = head.sys_fetch_fault;
    sys_ins_fetch_cause = head.sys_fetch_cause;
    sys_ins_is_fence   = head.sys_fence;
    sys_ins_is_fence_i = head.sys_fence_i;
    sys_ins_is_sfence_vma    = head.sys_sfence_vma;
    sys_ins_sfence_has_va    = head.sys_sfence_has_va;
    sys_ins_sfence_has_asid  = head.sys_sfence_has_asid;
    sys_ins_is_sinval_vma    = head.sys_sinval_vma;
    sys_ins_is_sfence_w_inval = head.sys_sfence_w_inval;
    sys_ins_is_sfence_inval_ir = head.sys_sfence_inval_ir;
    sys_ins_is_hfence_vvma = head.sys_hfence_vvma;
    sys_ins_is_hfence_gvma = head.sys_hfence_gvma;
    sys_ins_src1_val   = sys_src1_val;
    sys_ins_src2_val   = sys_src2_val;
    sys_ins_is_vec     = head.vec;
    sys_ins_vec        = head.vec_pay;
    sys_ins_dst_x0     = head.dst_x0;
    sys_ins_dst_tag    = head.dst_x0 ? {DSP_TAG_W{1'b0}} : head.dst_tag;
    sys_ins_dst_gen    = head.dst_x0 ? {DSP_IGEN_W{1'b0}} : head.dst_gen;
  end

  // --------------------------------------------------------------------------
  // Affinity cursor and counters
  // --------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (rst) begin
      aff_toggle <= {DSP_CLS_W{1'b0}};
    end else if (walk_accept_count != 0) begin
`ifdef MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER
      // NEGATIVE CONTROL: the affinity never advances, so every walk slot
      // names cluster 0 and every other cluster is never used. The fabric
      // controls -- every built cluster executed at least
      // one ALU uop, and the clusters executed disjoint uops covering the
      // program -- must fail under it. It is what proves those controls
      // measure the *second and later clusters* and not merely that the
      // machine executes instructions at all. Built with
      // -DMOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER and recorded in
      // results/reports/I-023-core.md.
      aff_toggle <= {DSP_CLS_W{1'b0}};
`elsif MOSAIC_DISPATCH_MUTANT_WALK_BY_BUNDLE
      // NEGATIVE CONTROL, second half: the pre-fix advance by the raw
      // accepted bundle width, paired with the raw lane index above. Together
      // they are exactly the walk the per-lane affinity replaced.
      aff_toggle <= DSP_CLS_W'((32'(aff_toggle) + 32'(accepted_count)) %
                               32'(DSP_CLUSTERS));
`else
      // The cursor advances by the walk slots the ACCEPTED bundle consumed --
      // the cluster-routed macros -- not by the accepted bundle width:
      // shared MUL/DIV/FP macros and the memory/system/vector ports consume
      // no nominal cluster slot, so a repeated {FMA, ADD} bundle still walks
      // every built queue. For an all-ALU stream this is the historical
      // advance by the bundle width. The count reads `alloc_ok` (rename's
      // answer included), which is safe only here: it lands in this register,
      // so the rename-dependent cone ends at an edge and the exported hints
      // stay purely pre-allocation.
      aff_toggle <= DSP_CLS_W'((32'(aff_toggle) + 32'(walk_accept_count)) % 32'(DSP_CLUSTERS));
`endif
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      bank_walk_q <= {DSP_BANK_W{1'b0}};
    end else if (fast_disp_en_i && (fab_sched_mode == 2'd0) && (accepted_count != 0)) begin
      bank_walk_q <= DSP_BANK_W'((32'(bank_walk_q) + 32'(accepted_count)) % 32'(DSP_BANKS));
    end
  end

  always_ff @(posedge clk) begin
    if (rst || recovering || pflush_valid_i) begin
      fpmd_rr_q <= 1'b0;
    end else if (DSP_DUAL_FPMD && fast_disp_en_i) begin
      logic fpmd_tog_v;
      fpmd_tog_v = 1'b0;
      if (ins_ok_cluster && head_is_shared_c) fpmd_tog_v = !fpmd_tog_v;
      if (head1_fire && !head1_is_mem &&
          ((head1.meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
           (head1.meta.class_ == mosaic_uop_pkg::UOP_FP))) begin
        fpmd_tog_v = !fpmd_tog_v;
      end
      if (DSP_EXTRA_ISS > 0) begin
        for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
          if (hx_clu_fire[e] &&
              ((hx_ent[e].meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
               (hx_ent[e].meta.class_ == mosaic_uop_pkg::UOP_FP))) begin
            fpmd_tog_v = !fpmd_tog_v;
          end
        end
      end
      if (fpmd_tog_v) fpmd_rr_q <= !fpmd_rr_q;
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      alloc_ctr        <= 32'd0;
      for (int unsigned k = 0; k < LANES; k++) alloc_lane_ctr[k] <= 32'd0;
      for (int unsigned k = 0; k <= LANES; k++) group_ctr[k] <= 32'd0;
      insert_group_ctr <= 32'd0;
      occ_sum          <= 32'd0;
      group_offer_ctr  <= 32'd0;
      prefix_eligible_ctr <= 32'd0;
      ins_ctr          <= 32'd0;
      illegal_ctr      <= 32'd0;
      exhausted_ctr    <= 32'd0;
      squashed_ctr     <= 32'd0;
      stall_ctr        <= 32'd0;
      src_read_ctr     <= 32'd0;
      src_conflict_ctr <= 32'd0;
      src_bad_ctr      <= 32'd0;
      rob_full_ctr     <= 32'd0;
      queue_stall_ctr  <= 32'd0;
    end else begin
      alloc_ctr <= alloc_ctr + 32'(accepted_count);
      ins_ctr <= ins_ctr + 32'(pop_n);
      for (int unsigned k = 0; k < LANES; k++) begin
        if (alloc_ok[k]) alloc_lane_ctr[k] <= alloc_lane_ctr[k] + 32'd1;
      end
      if (accepted_count != 0) group_ctr[accepted_count] <= group_ctr[accepted_count] + 32'd1;
      if (offer_count > 1) group_offer_ctr <= group_offer_ctr + 32'd1;
      if (eligible_count > 1) prefix_eligible_ctr <= prefix_eligible_ctr + 32'd1;
      occ_sum <= occ_sum + {{(32-DSP_CNT_W){1'b0}}, q_cnt};
      if (head1_fire) insert_group_ctr <= insert_group_ctr + 32'd1;
      if (alloc_now && alloc_exhausted[0]) exhausted_ctr <= exhausted_ctr + 32'd1;
      if (alloc_now && alloc_squashed[0]) squashed_ctr <= squashed_ctr + 32'd1;
      if (alloc_now && alloc_accepted[0] && rob_alloc_refused[0])
        exhausted_ctr <= exhausted_ctr + 32'd1;
      if (dec_valid[0] && !recovering && !barrier &&
          (rob_free_count == 0)) rob_full_ctr <= rob_full_ctr + 32'd1;
      if (head_valid && !recovering && !head_fire) stall_ctr <= stall_ctr + 32'd1;
      if (s1_needs_read || s2_needs_read || s3_needs_read) src_read_ctr <= src_read_ctr + 32'd1;
      if (s1_conflict || s2_conflict || s3_conflict) src_conflict_ctr <= src_conflict_ctr + 32'd1;
      if (s1_bad || s2_bad || s3_bad) src_bad_ctr <= src_bad_ctr + 32'd1;
      if (!queue_has_room && dec_valid[0] && !barrier)
        queue_stall_ctr <= queue_stall_ctr + 32'd1;
    end
  end

  assign o_alloc_ctr       = alloc_ctr;
  assign o_alloc_lane_ctr  = alloc_lane_ctr;
  assign o_group_ctr       = group_ctr;
  assign o_insert_group_ctr = insert_group_ctr;
  assign o_occ_sum         = occ_sum;
  assign o_group_offer_ctr = group_offer_ctr;
  assign o_prefix_eligible_ctr = prefix_eligible_ctr;
  assign o_ins_ctr         = ins_ctr;
  assign o_illegal_ctr     = illegal_ctr;
  assign o_exhausted_ctr   = exhausted_ctr;
  assign o_squashed_ctr    = squashed_ctr;
  assign o_stall_ctr       = stall_ctr;
  assign o_src_read_ctr    = src_read_ctr;
  assign o_src_conflict_ctr= src_conflict_ctr;
  assign o_src_bad_ctr     = src_bad_ctr;
  assign o_rob_full_ctr    = rob_full_ctr;
  assign o_queue_stall_ctr = queue_stall_ctr;
  assign o_queue_cnt       = q_cnt;
  assign o_queue_full      = !queue_has_room;

  // --------------------------------------------------- Wave 10D-4 QMAP taps
  // Read-only observation of queued scalar loads in q_mem:
  //   1. o_qmap_ptr_*: pointer-chase CAM against registered 1-cycle load return.
  //   2. o_qmap_rdy_*: oldest waiting load whose base is const/wu-ready.
  always_comb begin : qmap_obs_comb
    logic        ptr_found_v;
    logic        rdy_found_v;
    logic        ld_ok_v;
    logic        wu_hit_v;
    logic [DSP_XLEN-1:0] base_v;
    ptr_found_v      = 1'b0;
    rdy_found_v      = 1'b0;
    ld_ok_v          = 1'b0;
    wu_hit_v         = 1'b0;
    base_v           = {DSP_XLEN{1'b0}};
    o_qmap_ptr_valid = 1'b0;
    o_qmap_ptr_pc    = {DSP_XLEN{1'b0}};
    o_qmap_ptr_va    = {DSP_XLEN{1'b0}};
    o_qmap_ptr_size  = 2'd0;
    o_qmap_rdy_valid = 1'b0;
    o_qmap_rdy_pc    = {DSP_XLEN{1'b0}};
    o_qmap_rdy_va    = {DSP_XLEN{1'b0}};
    o_qmap_rdy_size  = 2'd0;
    if (!recovering && !pflush_valid_i) begin
      for (int unsigned i = 0; i < DSP_DEPTH; i++) begin
        if (DSP_CNT_W'(i) < q_cnt) begin
          ld_ok_v = !q_mem[i].sys && !q_mem[i].vec &&
                    (q_mem[i].meta.class_ == mosaic_uop_pkg::UOP_LOAD) &&
                    !q_mem[i].meta.is_amo && !q_mem[i].meta.is_lr &&
                    !q_mem[i].meta.is_sc && !q_mem[i].meta.mem_size[2] &&
                    (q_mem[i].meta.fus_shamt == 2'd0);
          if (ld_ok_v) begin
            if (!ptr_found_v && qmap_ld_ret_v_i && !q_mem[i].s1_x0 && !q_mem[i].s1_const &&
                (q_mem[i].s1_tag == qmap_ld_ret_tag_i) &&
                (q_mem[i].s1_gen == qmap_ld_ret_gen_i)) begin
              ptr_found_v      = 1'b1;
              o_qmap_ptr_valid = 1'b1;
              o_qmap_ptr_pc    = q_mem[i].meta.pc;
              o_qmap_ptr_va    = qmap_ld_ret_val_i + q_mem[i].imm;
              o_qmap_ptr_size  = q_mem[i].meta.mem_size[1:0];
            end
            if (!rdy_found_v && (i >= 1)) begin
              wu_hit_v = 1'b0;
              base_v   = {DSP_XLEN{1'b0}};
              if (q_mem[i].s1_const) begin
                wu_hit_v = 1'b1;
                base_v   = q_mem[i].s1_cval;
              end else if (!q_mem[i].s1_x0) begin
                if (wu0_valid_i && (q_mem[i].s1_tag == wu0_tag_i) && (q_mem[i].s1_gen == wu0_gen_i)) begin
                  wu_hit_v = 1'b1; base_v = wu0_val_i;
                end else if (wu1_valid_i && (q_mem[i].s1_tag == wu1_tag_i) && (q_mem[i].s1_gen == wu1_gen_i)) begin
                  wu_hit_v = 1'b1; base_v = wu1_val_i;
                end else if (wu2_valid_i && (q_mem[i].s1_tag == wu2_tag_i) && (q_mem[i].s1_gen == wu2_gen_i)) begin
                  wu_hit_v = 1'b1; base_v = wu2_val_i;
                end else if (wu3_valid_i && (q_mem[i].s1_tag == wu3_tag_i) && (q_mem[i].s1_gen == wu3_gen_i)) begin
                  wu_hit_v = 1'b1; base_v = wu3_val_i;
                end else if (wu4_valid_i && (q_mem[i].s1_tag == wu4_tag_i) && (q_mem[i].s1_gen == wu4_gen_i)) begin
                  wu_hit_v = 1'b1; base_v = wu4_val_i;
                end
              end
              if (wu_hit_v) begin
                rdy_found_v      = 1'b1;
                o_qmap_rdy_valid = 1'b1;
                o_qmap_rdy_pc    = q_mem[i].meta.pc;
                o_qmap_rdy_va    = base_v + q_mem[i].imm;
                o_qmap_rdy_size  = q_mem[i].meta.mem_size[1:0];
              end
            end
          end
        end
      end
    end
  end

  // ------------------------------------------------------------ lane count
  // Initial scalar cutover supports N=1..4, including non-power-of-two N=3.
  generate
    if (DSP_LANES < 1) begin : g_bad_lanes_low
      mosaic_dispatch_contract_violation u_lanes_low();
    end
    if (DSP_LANES > 10) begin : g_bad_lanes_high
      mosaic_dispatch_contract_violation u_lanes_high();
    end
    if (DSP_CLUSTERS < 1) begin : g_bad_clusters_low
      mosaic_dispatch_contract_violation u_clusters_low();
    end
    if (DSP_CLUSTERS > 6) begin : g_bad_clusters_high
      mosaic_dispatch_contract_violation u_clusters_high();
    end
  endgenerate

endmodule : mosaic_dispatch

`default_nettype wire
