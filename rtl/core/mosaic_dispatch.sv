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

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*mosaic_dispatch_tb.sv*"
lint_off -rule PINMISSING -file "*" -match "*mem_ins*_addr_valid_o*"
lint_off -rule PINMISSING -file "*" -match "*agu_ld_fill*"
lint_off -rule PINMISSING -file "*" -match "*agu_st_fill*"
`verilog
`endif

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
    parameter bit          LEAN_DISP   = 1'b0,
    parameter bit          ENABLE_QMAP_OBS = (mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH >= 4) &&
                                             (mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES > 128),
    localparam bit          DSP_WIDE_OOO = (LANES >= 4) && !LEAN_DISP,
    localparam int unsigned DSP_DEPTH    = DSP_WIDE_OOO
`ifdef MOSAIC_W26_EXP_DEPTH8
                                         ? ((LANES > 4) ? (2 * LANES) : 8)
`else
                                         ? ((LANES > 4) ? (2 * LANES) : 16)
`endif
                                         : ((DSP_CFG_LANES > 4) ? (2 * DSP_CFG_LANES) : 8),
    localparam int unsigned DSP_CNT_W    = $clog2(DSP_DEPTH + 1),
    localparam int unsigned DSP_LQ_PIDX_W = (mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES <= 1)
                                          ? 1 : $clog2(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES),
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

    // Wave 15A-3: Optional 3rd asymmetric memory insert port (2 Load + 1 Store on W4+)
    output logic                        mem_ins3_valid,
    input  logic                        mem_ins3_ready = 1'b0,
    output logic                        mem_ins3_is_store,
    output logic                        mem_ins3_is_fp,
    output logic [DSP_UOP_ID_W-1:0]     mem_ins3_id,
    output logic [DSP_XLEN-1:0]         mem_ins3_base,
    output logic [DSP_XLEN-1:0]         mem_ins3_imm,
    output logic [2:0]                  mem_ins3_size,
    output logic                        mem_ins3_signed,
    output logic [DSP_XLEN-1:0]         mem_ins3_data,
    output logic [DSP_TAG_W-1:0]        mem_ins3_dst_tag,
    output logic [DSP_IGEN_W-1:0]       mem_ins3_dst_gen,
    output logic                        mem_ins3_dst_x0,
    output logic                        mem_ins3_data_valid_o,
    output logic [DSP_TAG_W-1:0]        mem_ins3_data_tag_o,
    output logic [DSP_IGEN_W-1:0]       mem_ins3_data_gen_o,
    output logic [DSP_XLEN-1:0]         mem_ins3_st_wb_val_o,
    output logic                        mem_ins3_br_valid_o,
    output logic                        mem_ins3_br_taken_o,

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
    // Wave 15A-3: When 2-stage pipelined rename feeds a pre-allocated Stage-R2
    // bundle into dispatch, require atomic all-or-nothing bundle acceptance so
    // no pre-allocated tail lane is ever split from its Stage-1 rename group.
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                        atomic_bundle_i = 1'b0,
    /* verilator lint_on UNUSEDSIGNAL */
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
    output logic [1:0]                  o_qmap_rdy_size,

    // ----------------------------------------- Wave 26 Track C (W26-1) OoO AGU
    input  logic                        early_lsq_en_i         = 1'b0,
    output logic                        mem_ins_addr_valid_o,
    output logic                        mem_ins2_addr_valid_o,
    output logic                        mem_ins3_addr_valid_o,
    input  logic [DSP_LQ_PIDX_W-1:0]    mem_ins_pidx_i         = '0,
    input  logic [DSP_LQ_PIDX_W-1:0]    mem_ins2_pidx_i        = '0,
    input  logic [DSP_LQ_PIDX_W-1:0]    mem_ins3_pidx_i        = '0,
    output logic                        agu_ld_fill0_valid_o,
    output logic [DSP_LQ_PIDX_W-1:0]    agu_ld_fill0_pidx_o,
    output logic [DSP_UOP_ID_W-1:0]     agu_ld_fill0_id_o,
    output logic [DSP_XLEN-1:0]         agu_ld_fill0_base_o,
    output logic [DSP_XLEN-1:0]         agu_ld_fill0_imm_o,
    output logic                        agu_ld_fill1_valid_o,
    output logic [DSP_LQ_PIDX_W-1:0]    agu_ld_fill1_pidx_o,
    output logic [DSP_UOP_ID_W-1:0]     agu_ld_fill1_id_o,
    output logic [DSP_XLEN-1:0]         agu_ld_fill1_base_o,
    output logic [DSP_XLEN-1:0]         agu_ld_fill1_imm_o,
    output logic                        agu_st_fill_valid_o,
    input  logic                        agu_st_fill_ready_i    = 1'b0,
    output logic [DSP_UOP_ID_W-1:0]     agu_st_fill_id_o,
    output logic [DSP_XLEN-1:0]         agu_st_fill_base_o,
    output logic [DSP_XLEN-1:0]         agu_st_fill_imm_o,
    output logic [2:0]                  agu_st_fill_size_o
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
  // Zero-$mod / zero-$div geometry helpers (Wave 13B-3).
  // Power-of-2 cluster/bank counts compile to zero-gate bit slices; non-pow2
  // counts (3, 5, 6) use bounded conditional subtraction with zero $mod/$div.
  // --------------------------------------------------------------------------
  localparam int unsigned DSP_LANE_CNT_W = $clog2(LANES + 1);
  localparam int unsigned DSP_CONST_N    = 8;
  localparam int unsigned DSP_CONST_W    = $clog2(DSP_CONST_N);
  localparam int unsigned DSP_CONST_WR_N = (LANES < 4) ? LANES : 4;
  localparam int unsigned DSP_ID_HI_W    = DSP_IDX_W + DSP_RGEN_W;
`ifdef MOSAIC_W26_EXP_AGU8
  localparam int unsigned DSP_AGU_N      = 8;
`else
  localparam int unsigned DSP_AGU_N      = DSP_WIDE_OOO ? 16 : 8;
`endif
  localparam int unsigned DSP_AGU_IDX_W  = $clog2(DSP_AGU_N);

  localparam logic [1:0] C1SRC_ZERO    = 2'd0;
  localparam logic [1:0] C1SRC_PC      = 2'd1;
  localparam logic [1:0] C1SRC_TAB     = 2'd2;
  localparam logic [1:0] C1SRC_SPECIAL = 2'd3; // CSR zimm (if sys) or AUIPC+LD

  localparam logic [1:0] C2SRC_ZERO    = 2'd0;
  localparam logic [1:0] C2SRC_IMM     = 2'd1;
  localparam logic [1:0] C2SRC_AUX12   = 2'd2;
  localparam logic [1:0] C2SRC_TAB     = 2'd3;

  function automatic logic [DSP_CLS_W-1:0] mod_cls_sum(
      input logic [5:0] sum
  );
    logic [5:0] r;
    r = sum;
    if (DSP_CLUSTERS <= 1) begin
      mod_cls_sum = {DSP_CLS_W{1'b0}};
    end else if ((DSP_CLUSTERS & (DSP_CLUSTERS - 1)) == 0) begin
      mod_cls_sum = r[DSP_CLS_W-1:0];
    end else begin
      // sum <= (DSP_CLUSTERS - 1) + LANES <= 15 < 8 * DSP_CLUSTERS (for N >= 3).
      if (r >= 6'(4 * DSP_CLUSTERS)) r = r - 6'(4 * DSP_CLUSTERS);
      if (r >= 6'(2 * DSP_CLUSTERS)) r = r - 6'(2 * DSP_CLUSTERS);
      if (r >= 6'(DSP_CLUSTERS))     r = r - 6'(DSP_CLUSTERS);
      mod_cls_sum = r[DSP_CLS_W-1:0];
    end
  endfunction

  function automatic logic [DSP_CLS_W-1:0] add_mod_cls_once(
      input logic [DSP_CLS_W-1:0] a,
      input logic [DSP_CLS_W-1:0] b
  );
    logic [DSP_CLS_W:0] sum;
    sum = {1'b0, a} + {1'b0, b};
    if (DSP_CLUSTERS <= 1) begin
      add_mod_cls_once = {DSP_CLS_W{1'b0}};
    end else if ((DSP_CLUSTERS & (DSP_CLUSTERS - 1)) == 0) begin
      add_mod_cls_once = sum[DSP_CLS_W-1:0];
    end else begin
      add_mod_cls_once = (sum >= (DSP_CLS_W+1)'(DSP_CLUSTERS))
                         ? DSP_CLS_W'(sum - (DSP_CLS_W+1)'(DSP_CLUSTERS))
                         : sum[DSP_CLS_W-1:0];
    end
  endfunction

  function automatic logic [DSP_BANK_IDX_W-1:0] tag_to_bank(
      input logic [DSP_TAG_W-1:0] tag
  );
    if (DSP_BANKS <= 1) begin
      tag_to_bank = {DSP_BANK_IDX_W{1'b0}};
    end else if ((DSP_BANKS & (DSP_BANKS - 1)) == 0) begin
      tag_to_bank = tag[DSP_BANK_IDX_W-1:0];
    end else begin
      logic [DSP_BANK_IDX_W:0] rem;
      rem = '0;
      for (int i = int'(DSP_TAG_W) - 1; i >= 0; i--) begin
        rem = {rem[DSP_BANK_IDX_W-1:0], tag[i]};
        if (rem >= (DSP_BANK_IDX_W+1)'(DSP_BANKS)) begin
          rem = rem - (DSP_BANK_IDX_W+1)'(DSP_BANKS);
        end
      end
      tag_to_bank = rem[DSP_BANK_IDX_W-1:0];
    end
  endfunction

  function automatic logic [DSP_BANK_W-1:0] mod_banks_small(
      input logic [5:0] val
  );
    if (DSP_BANKS <= 1) begin
      mod_banks_small = {DSP_BANK_W{1'b0}};
    end else if ((DSP_BANKS & (DSP_BANKS - 1)) == 0) begin
      mod_banks_small = DSP_BANK_W'(val[DSP_BANK_IDX_W-1:0]);
    end else begin
      logic [DSP_BANK_IDX_W:0] rem;
      rem = '0;
      for (int i = 5; i >= 0; i--) begin
        rem = {rem[DSP_BANK_IDX_W-1:0], val[i]};
        if (rem >= (DSP_BANK_IDX_W+1)'(DSP_BANKS)) begin
          rem = rem - (DSP_BANK_IDX_W+1)'(DSP_BANKS);
        end
      end
      mod_banks_small = DSP_BANK_W'(rem[DSP_BANK_IDX_W-1:0]);
    end
  endfunction

  // Fast 4x16-bit carry-select 64-bit adder (prevents Yosys techmap 64-stage ripple chain).
  function automatic logic [63:0] dsp_add64_fast(
      input logic [63:0] a,
      input logic [63:0] b
  );
    logic [16:0] s0, s1_0, s1_1, s2_0, s2_1;
    logic [15:0] s3_0, s3_1, r1, r2, r3;
    logic        c1, c2, c3;
    s0   = {1'b0, a[15:0]}  + {1'b0, b[15:0]};
    s1_0 = {1'b0, a[31:16]} + {1'b0, b[31:16]};
    s1_1 = {1'b0, a[31:16]} + {1'b0, b[31:16]} + 17'd1;
    s2_0 = {1'b0, a[47:32]} + {1'b0, b[47:32]};
    s2_1 = {1'b0, a[47:32]} + {1'b0, b[47:32]} + 17'd1;
    s3_0 = a[63:48] + b[63:48];
    s3_1 = a[63:48] + b[63:48] + 16'd1;
    c1   = s0[16];
    r1   = c1 ? s1_1[15:0] : s1_0[15:0];
    c2   = c1 ? s1_1[16]   : s1_0[16];
    r2   = c2 ? s2_1[15:0] : s2_0[15:0];
    c3   = c2 ? s2_1[16]   : s2_0[16];
    r3   = c3 ? s3_1       : s3_0;
    dsp_add64_fast = {r3, r2, r1, s0[15:0]};
  endfunction

  // Balanced O(log N) wakeup priority matcher across wu0..wu4 + wux[0..EXTRA_WU-1].
  // Wave 20B: Reduces narrow 4b/5b port indices across the binary priority tree and
  // performs ONE ungated 64b array select at the root (eliminating 36 * 16 * 64b
  // enable-AND gates + 36 * 15 * 64b cascaded priority muxes!).
  localparam int unsigned DSP_WU_TOT  = 5 + EXTRA_WU;
  localparam int unsigned DSP_WU_POW2 = (DSP_WU_TOT <= 8) ? 8
                                      : ((DSP_WU_TOT <= 16) ? 16 : 32);
  localparam int unsigned DSP_WU_LVLS = $clog2(DSP_WU_POW2);

  function automatic logic [DSP_XLEN:0] wu_match_fn(
      input logic                             en,
      input logic [DSP_TAG_W-1:0]             q_tag,
      input logic [DSP_IGEN_W-1:0]            q_gen,
      input logic [4:0]                       wu_v,
      input logic [4:0][DSP_TAG_W-1:0]        wu_t,
      input logic [4:0][DSP_IGEN_W-1:0]       wu_g,
      input logic [4:0][DSP_XLEN-1:0]         wu_d,
      input logic [DSP_EWU_N-1:0]             ex_v,
      input logic [DSP_EWU_N*DSP_TAG_W-1:0]   ex_t,
      input logic [DSP_EWU_N*DSP_IGEN_W-1:0]  ex_g,
      input logic [DSP_EWU_N*DSP_XLEN-1:0]    ex_d
  );
    logic [DSP_WU_POW2-1:0] hv;
    logic [DSP_WU_LVLS-1:0] iv [0:DSP_WU_POW2-1];
    logic [DSP_XLEN-1:0]    all_d [0:DSP_WU_POW2-1];
    hv = '0;
    for (int unsigned i = 0; i < DSP_WU_POW2; i++) begin
      iv[i]    = DSP_WU_LVLS'(i);
      all_d[i] = '0;
    end
    for (int unsigned i = 0; i < 5; i++) begin
      all_d[i] = wu_d[i];
      if (en) hv[i] = wu_v[i] && (q_tag == wu_t[i]) && (q_gen == wu_g[i]);
    end
    if (EXTRA_WU > 0) begin
      for (int w = 0; w < int'(EXTRA_WU); w++) begin
        if ((5 + w) < int'(DSP_WU_POW2)) begin
          all_d[5 + w] = ex_d[w*int'(DSP_XLEN) +: DSP_XLEN];
          if (en) begin
            hv[5 + w] = ex_v[w] &&
                        (q_tag == ex_t[w*int'(DSP_TAG_W) +: DSP_TAG_W]) &&
                        (q_gen == ex_g[w*int'(DSP_IGEN_W) +: DSP_IGEN_W]);
          end
        end
      end
    end
    // Narrow 4b/5b index binary priority reduction tree (lowest-index wins).
    for (int unsigned lvl = 0; lvl < DSP_WU_LVLS; lvl++) begin
      for (int unsigned j = 0; j < (DSP_WU_POW2 >> (lvl + 1)); j++) begin
        logic l_h, r_h;
        logic [DSP_WU_LVLS-1:0] l_i, r_i;
        l_h = hv[2*j];
        r_h = hv[2*j + 1];
        l_i = iv[2*j];
        r_i = iv[2*j + 1];
        hv[j] = l_h | r_h;
        iv[j] = l_h ? l_i : r_i;
      end
    end
    wu_match_fn = {hv[0], hv[0] ? all_d[iv[0]] : {DSP_XLEN{1'b0}}};
  endfunction

  // --------------------------------------------------------------------------
  // Declarations. Every internal signal is declared here, before any block that
  // reads it: SystemVerilog requires declaration before use in compilation
  // order, and which of the two project linters rejects the reverse order is
  // not something to rely on.
  // --------------------------------------------------------------------------
  // Wave 13B-3: Slimmed scalar, system, and vector payloads overlaid inside
  // disp_ent_t.pay so scalar entries never pay for 183b of dead sys/vec bits
  // and duplicated 64b s1_cval/s2_cval constants are replaced by 2b source
  // selectors + 3b indices into the shared 8-entry constant table.
  typedef struct packed {
    logic [DSP_XLEN-1:0]         imm;
    logic                        uses_rs3;
    mosaic_uop_pkg::uop_class_e  class_;
    logic [2:0]                  insn_len;
    mosaic_pkg::alu_op_e         alu_op;
    logic [2:0]                  br_funct;
    logic                        is_jal;
    logic                        is_jalr;
    logic                        writes_link;
    logic                        fp_dst_fp;
    // Mutually-exclusive class payload (14b):
    //   UOP_MULDIV:      {10'd0, md_op[2:0], md_w}
    //   UOP_FP:          {fp_op[5:0], fp_fmt, fp_rm[2:0], fp_src1_fp, fp_src2_fp, fp_iw, fp_is}
    //   UOP_LOAD/STORE:  {1'b0, mem_size[2:0], mem_signed, is_amo, amo_op[3:0], amo_aq, amo_rl, is_lr, is_sc}
    logic [13:0]                 class_aux;
    logic                        is_fused;
    logic                        fus_cmpbr;
    logic                        fus_cmp_swap;
    logic                        fus_cmp_free;
    logic                        fus_indep_br;
    logic                        fus_alu_j;
    logic [1:0]                  fus_shamt;
    logic                        fus_sh_uw;
    logic                        fus_st_uses_s3;
    logic                        fus_st_wb;
    logic                        fus_addi_st;
    logic                        fus_ld_br;
    logic                        fus_st_alu_data;
    logic                        fus_st_post_alu;
    logic                        fus_st_br;
    logic [1:0]                  fus_br_s1_sel;
    logic [1:0]                  fus_br_s2_sel;
    // Single 12b field (fus_imm0 == fus_aux_imm12 in decode).
    logic [11:0]                 fus_aux_imm12;
    logic                        fus_dst2_v;
    logic [DSP_TAG_W-1:0]        fus_dst2_tag;
    logic [DSP_IGEN_W-1:0]       fus_dst2_gen;
    logic                        fus_ld_aux_wb;
    logic                        fus_ld_post_alu;
    logic                        fus_mac;
    logic                        fus_mac_addw;
    logic                        fus_alu2;
    logic                        fus_alu1_use_imm;
    // Overlaid 24b: when s1_const && (s1_csrc == C1SRC_SPECIAL), holds
    // {4'd0, auipc_hi20[19:0]} for fused AUIPC+LOAD; otherwise holds
    // {fus_alu2_op[5:0], s1_sel[1:0], s2_sel[1:0], dep_s1, dep_s2, imm12[11:0]}.
    logic [23:0]                 fus_alu2_or_auipc;
  } disp_scalar_pay_t;

  typedef struct packed {
    logic [11:0]             csr_addr;
    mosaic_pkg::csr_op_e     csr_op;
    logic                    csr_reads;
    logic                    csr_writes;
    logic                    ecall;
    logic                    ebreak;
    logic                    mret;
    logic                    sret;
    logic                    wfi;
    logic                    fetch_fault;
    logic [4:0]              fetch_cause;
    logic                    fence;
    logic                    fence_i;
    logic                    sfence_vma;
    logic                    sfence_has_va;
    logic                    sfence_has_asid;
    logic                    sinval_vma;
    logic                    sfence_w_inval;
    logic                    sfence_inval_ir;
    logic                    hfence_vvma;
    logic                    hfence_gvma;
    logic [4:0]              zimm;
  } disp_sys_pay_t;

  typedef struct packed {
    logic [4:0]  op_class;
    logic [2:0]  kind;
    logic [1:0]  vset_kind;
    logic [4:0]  vset_uimm;
    logic [10:0] vtypei;
    logic [4:0]  vd;
    logic [4:0]  vs1;
    logic [4:0]  vs2;
    logic [4:0]  family;
    logic [3:0]  op;
    logic [1:0]  form;
    logic [3:0]  lsu_mode;
    logic [2:0]  idx_sew;
    logic [2:0]  eew_sew;
    logic [3:0]  nf;
    logic        mask_en;
    logic        lsu_we;
    logic        lsu_ordered;
    logic        lsu_fof;
    logic [6:0]  imm7; // 5b signed / 5b unsigned / 6b unsigned (vror.vi)
  } disp_vec_pay_t;

  localparam int unsigned DSP_SCALAR_PAY_W = $bits(disp_scalar_pay_t);
  localparam int unsigned DSP_SYS_PAY_W    = $bits(disp_sys_pay_t);
  localparam int unsigned DSP_VEC_PAY_W    = $bits(disp_vec_pay_t);
  localparam int unsigned DSP_PAY_W        = DSP_SCALAR_PAY_W;

  typedef struct packed {
    logic [DSP_ID_HI_W-1:0]  id_hi;
    logic [15:0]             age;
    logic [DSP_XLEN-1:0]     pc;
    logic [DSP_CLS_W-1:0]    cluster;
    logic                    sys;
    logic                    vec;
    logic                    mv_cap_ok;
    logic [DSP_TAG_W-1:0]    dst_tag;
    logic [DSP_IGEN_W-1:0]   dst_gen;
    logic                    dst_x0;
    logic [DSP_TAG_W-1:0]    s1_tag;
    logic [DSP_IGEN_W-1:0]   s1_gen;
    logic                    s1_x0;
    logic                    s1_const;
    logic [1:0]              s1_csrc;
    logic [DSP_CONST_W-1:0]  s1_cidx;
    logic [DSP_TAG_W-1:0]    s2_tag;
    logic [DSP_IGEN_W-1:0]   s2_gen;
    logic                    s2_x0;
    logic                    s2_const;
    logic [1:0]              s2_csrc;
    logic [DSP_CONST_W-1:0]  s2_cidx;
    logic [DSP_TAG_W-1:0]    s3_tag;
    logic [DSP_IGEN_W-1:0]   s3_gen;
    logic                    s3_x0;
    logic                    s3_const;
    logic [DSP_PAY_W-1:0]    pay;
  } disp_ent_t;

  // Dedicated slim entry for agu_ent_q (ordinary loads/stores only: ~141b vs 680b!).
  typedef struct packed {
    logic [DSP_ID_HI_W-1:0]  id_hi;
    logic                    is_store;
    logic                    fp_dst_fp;
    logic [1:0]              mem_size;
    logic                    mem_signed;
    logic [15:0]             imm16;
    logic [DSP_TAG_W-1:0]    dst_tag;
    logic [DSP_IGEN_W-1:0]   dst_gen;
    logic                    dst_x0;
    logic [DSP_TAG_W-1:0]    s1_tag;
    logic [DSP_IGEN_W-1:0]   s1_gen;
    logic [DSP_TAG_W-1:0]    s2_tag;
    logic [DSP_IGEN_W-1:0]   s2_gen;
    logic                    s2_noreg;
    logic [DSP_TAG_W-1:0]    s3_tag;
    logic [DSP_IGEN_W-1:0]   s3_gen;
    logic                    s3_noreg;
    mosaic_pkg::alu_op_e     alu_op;
    logic [2:0]              br_funct;
    logic [1:0]              fus_shamt;
    logic                    fus_sh_uw;
    logic                    fus_addi_st;
    logic                    fus_st_uses_s3;
    logic                    fus_st_wb;
    logic                    fus_ld_br;
    logic                    fus_st_alu_data;
    logic                    fus_st_post_alu;
    logic                    fus_st_br;
    logic [1:0]              fus_br_s1_sel;
    logic [1:0]              fus_br_s2_sel;
    logic [11:0]             fus_aux_imm12;
    logic                    fus_ld_aux_wb;
    logic                    fus_ld_post_alu;
    logic [DSP_TAG_W-1:0]    fus_dst2_tag;
    logic [DSP_IGEN_W-1:0]   fus_dst2_gen;
  } agu_ent_t;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [DSP_UOP_ID_W-1:0] ent_id(input disp_ent_t e);
    ent_id = {e.id_hi, {DSP_UOP_W{1'b0}}};
  endfunction

  function automatic logic [DSP_XLEN-1:0] ent_imm(input disp_ent_t e);
    disp_scalar_pay_t sc;
    sc = disp_scalar_pay_t'(e.pay);
    ent_imm = (e.sys || e.vec) ? {DSP_XLEN{1'b0}} : sc.imm;
  endfunction

  function automatic logic ent_uses_rs3(input disp_ent_t e);
    disp_scalar_pay_t sc;
    sc = disp_scalar_pay_t'(e.pay);
    ent_uses_rs3 = !(e.sys || e.vec) && sc.uses_rs3;
  endfunction

  function automatic mosaic_uop_pkg::uop_meta_t ent_meta(input disp_ent_t e);
    mosaic_uop_pkg::uop_meta_t m;
    disp_scalar_pay_t sc;
    logic is_md, is_fp_c, is_mem_c, is_auipc_ld;
    m  = '0;
    sc = disp_scalar_pay_t'(e.pay);
    if (e.sys || e.vec) begin
      m.class_ = mosaic_uop_pkg::UOP_SYSTEM;
      m.pc     = e.pc;
    end else begin
      is_md       = (sc.class_ == mosaic_uop_pkg::UOP_MULDIV);
      is_fp_c     = (sc.class_ == mosaic_uop_pkg::UOP_FP);
      is_mem_c    = (sc.class_ == mosaic_uop_pkg::UOP_LOAD) ||
                    (sc.class_ == mosaic_uop_pkg::UOP_STORE);
      is_auipc_ld = e.s1_const && (e.s1_csrc == C1SRC_SPECIAL);
      m.uses_rs3        = sc.uses_rs3;
      m.class_          = sc.class_;
      m.pc              = e.pc;
      m.insn_len        = sc.insn_len;
      m.alu_op          = sc.alu_op;
      m.md_op           = is_md ? mosaic_pkg::md_op_e'(sc.class_aux[3:1]) : mosaic_pkg::md_op_e'(0);
      m.md_w            = is_md && sc.class_aux[0];
      m.br_funct        = sc.br_funct;
      m.is_jal          = sc.is_jal;
      m.is_jalr         = sc.is_jalr;
      m.writes_link     = sc.writes_link;
      m.mem_size        = is_mem_c ? sc.class_aux[12:10] : 3'd0;
      m.mem_signed      = is_mem_c && sc.class_aux[9];
      m.is_amo          = is_mem_c && sc.class_aux[8];
      m.amo_op          = is_mem_c ? mosaic_pkg::amo_op_e'(sc.class_aux[7:4]) : mosaic_pkg::amo_op_e'(0);
      m.amo_aq          = is_mem_c && sc.class_aux[3];
      m.amo_rl          = is_mem_c && sc.class_aux[2];
      m.is_lr           = is_mem_c && sc.class_aux[1];
      m.is_sc           = is_mem_c && sc.class_aux[0];
      m.is_fence        = 1'b0;
      m.is_fence_i      = 1'b0;
      m.fp_op           = is_fp_c ? mosaic_pkg::fp_op_e'(sc.class_aux[13:8]) : mosaic_pkg::fp_op_e'(0);
      m.fp_fmt          = is_fp_c && sc.class_aux[7];
      m.fp_rm           = is_fp_c ? sc.class_aux[6:4] : 3'd0;
      m.fp_dst_fp       = sc.fp_dst_fp;
      m.fp_src1_fp      = is_fp_c && sc.class_aux[3];
      m.fp_src2_fp      = is_fp_c && sc.class_aux[2];
      m.fp_iw           = is_fp_c && sc.class_aux[1];
      m.fp_is           = is_fp_c && sc.class_aux[0];
      m.is_fused        = sc.is_fused;
      m.fus_cmpbr       = sc.fus_cmpbr;
      m.fus_cmp_swap    = sc.fus_cmp_swap;
      m.fus_cmp_free    = sc.fus_cmp_free;
      m.fus_indep_br    = sc.fus_indep_br;
      m.fus_alu_j       = sc.fus_alu_j;
      m.fus_shamt       = sc.fus_shamt;
      m.fus_sh_uw       = sc.fus_sh_uw;
      m.fus_st_uses_s3  = sc.fus_st_uses_s3;
      m.fus_st_wb       = sc.fus_st_wb;
      m.fus_addi_st     = sc.fus_addi_st;
      m.fus_ld_br       = sc.fus_ld_br;
      m.fus_st_alu_data = sc.fus_st_alu_data;
      m.fus_st_post_alu = sc.fus_st_post_alu;
      m.fus_st_br       = sc.fus_st_br;
      m.fus_br_s1_sel   = sc.fus_br_s1_sel;
      m.fus_br_s2_sel   = sc.fus_br_s2_sel;
      m.fus_imm0        = sc.fus_aux_imm12;
      m.fus_aux_imm12   = sc.fus_aux_imm12;
      m.fus_dst2_v      = sc.fus_dst2_v;
      m.fus_dst2_tag    = sc.fus_dst2_tag;
      m.fus_dst2_gen    = mosaic_uop_pkg::GEN_W'(sc.fus_dst2_gen);
      m.fus_ld_aux_wb   = sc.fus_ld_aux_wb;
      m.fus_ld_post_alu = sc.fus_ld_post_alu;
      m.fus_mac         = sc.fus_mac;
      m.fus_mac_addw    = sc.fus_mac_addw;
      m.fus_alu2        = sc.fus_alu2;
      m.fus_alu1_use_imm= sc.fus_alu1_use_imm;
      m.fus_alu2_op     = is_auipc_ld ? 6'd0  : sc.fus_alu2_or_auipc[23:18];
      m.fus_alu2_s1_sel = is_auipc_ld ? 2'd0  : sc.fus_alu2_or_auipc[17:16];
      m.fus_alu2_s2_sel = is_auipc_ld ? 2'd0  : sc.fus_alu2_or_auipc[15:14];
      m.fus_alu2_dep_s1 = !is_auipc_ld && sc.fus_alu2_or_auipc[13];
      m.fus_alu2_dep_s2 = !is_auipc_ld && sc.fus_alu2_or_auipc[12];
      m.fus_alu2_imm12  = is_auipc_ld ? 12'd0 : sc.fus_alu2_or_auipc[11:0];
    end
    ent_meta = m;
  endfunction

  function automatic disp_sys_pay_t ent_sys(input disp_ent_t e);
    ent_sys = e.sys ? disp_sys_pay_t'(e.pay[DSP_SYS_PAY_W-1:0]) : '0;
  endfunction

  function automatic mosaic_pkg::vec_payload_t ent_vec(input disp_ent_t e);
    mosaic_pkg::vec_payload_t v;
    disp_vec_pay_t vp;
    v  = '0;
    vp = disp_vec_pay_t'(e.pay[DSP_VEC_PAY_W-1:0]);
    if (e.vec) begin
      v.op_class        = vp.op_class;
      v.kind            = vp.kind;
      v.vset_kind       = vp.vset_kind;
      v.vset_uimm       = vp.vset_uimm;
      v.vtypei          = vp.vtypei;
      v.vd              = vp.vd;
      v.vs1             = vp.vs1;
      v.vs2             = vp.vs2;
      v.data            = vp.vd;
      v.index           = vp.vs2;
      v.family          = vp.family;
      v.op              = vp.op;
      v.form            = vp.form;
      v.lsu_mode        = vp.lsu_mode;
      v.idx_sew         = vp.idx_sew;
      v.eew_sew         = vp.eew_sew;
      v.nf              = vp.nf;
      v.mask_en         = vp.mask_en;
      v.lsu_we          = vp.lsu_we;
      v.lsu_ordered     = vp.lsu_ordered;
      v.lsu_fof         = vp.lsu_fof;
      v.scalar_from_imm = (vp.form == 2'd2) || (vp.kind == 3'd0);
      v.imm             = {{(DSP_XLEN-7){vp.imm7[6]}}, vp.imm7};
    end
    ent_vec = v;
  endfunction

  function automatic logic [DSP_XLEN-1:0] ent_s1_cval(
      input disp_ent_t           e,
      input logic [DSP_XLEN-1:0] tab_val
  );
    disp_scalar_pay_t sc;
    disp_sys_pay_t    sp;
    sc = disp_scalar_pay_t'(e.pay);
    sp = disp_sys_pay_t'(e.pay[DSP_SYS_PAY_W-1:0]);
    case (e.s1_csrc)
      C1SRC_PC:      ent_s1_cval = e.pc;
      C1SRC_TAB:     ent_s1_cval = tab_val;
      C1SRC_SPECIAL: ent_s1_cval = e.sys
                                   ? {{(DSP_XLEN-5){1'b0}}, sp.zimm}
                                   : (e.pc + {{(DSP_XLEN-32){sc.fus_alu2_or_auipc[19]}},
                                              sc.fus_alu2_or_auipc[19:0], 12'd0});
      default:       ent_s1_cval = {DSP_XLEN{1'b0}};
    endcase
  endfunction

  function automatic logic [DSP_XLEN-1:0] ent_s2_cval(
      input disp_ent_t           e,
      input logic [DSP_XLEN-1:0] tab_val
  );
    disp_scalar_pay_t sc;
    sc = disp_scalar_pay_t'(e.pay);
    case (e.s2_csrc)
      C2SRC_IMM:   ent_s2_cval = (e.sys || e.vec) ? {DSP_XLEN{1'b0}} : sc.imm;
      C2SRC_AUX12: ent_s2_cval = {{(DSP_XLEN-12){sc.fus_aux_imm12[11]}}, sc.fus_aux_imm12};
      C2SRC_TAB:   ent_s2_cval = tab_val;
      default:     ent_s2_cval = {DSP_XLEN{1'b0}};
    endcase
  endfunction

  function automatic agu_ent_t ent_to_agu(input disp_ent_t e);
    agu_ent_t a;
    disp_scalar_pay_t sc;
    sc = disp_scalar_pay_t'(e.pay);
    a.id_hi           = e.id_hi;
    a.is_store        = (sc.class_ == mosaic_uop_pkg::UOP_STORE);
    a.fp_dst_fp       = sc.fp_dst_fp;
    a.mem_size        = sc.class_aux[11:10];
    a.mem_signed      = sc.class_aux[9];
    a.imm16           = sc.imm[15:0];
    a.dst_tag         = e.dst_tag;
    a.dst_gen         = e.dst_gen;
    a.dst_x0          = e.dst_x0;
    a.s1_tag          = e.s1_tag;
    a.s1_gen          = e.s1_gen;
    a.s2_tag          = e.s2_tag;
    a.s2_gen          = e.s2_gen;
    a.s2_noreg        = e.s2_x0 || e.s2_const;
    a.s3_tag          = e.s3_tag;
    a.s3_gen          = e.s3_gen;
    a.s3_noreg        = e.s3_x0 || e.s3_const;
    a.alu_op          = sc.alu_op;
    a.br_funct        = sc.br_funct;
    a.fus_shamt       = sc.fus_shamt;
    a.fus_sh_uw       = sc.fus_sh_uw;
    a.fus_addi_st     = sc.fus_addi_st;
    a.fus_st_uses_s3  = sc.fus_st_uses_s3;
    a.fus_st_wb       = sc.fus_st_wb;
    a.fus_ld_br       = sc.fus_ld_br;
    a.fus_st_alu_data = sc.fus_st_alu_data;
    a.fus_st_post_alu = sc.fus_st_post_alu;
    a.fus_st_br       = sc.fus_st_br;
    a.fus_br_s1_sel   = sc.fus_br_s1_sel;
    a.fus_br_s2_sel   = sc.fus_br_s2_sel;
    a.fus_aux_imm12   = sc.fus_aux_imm12;
    a.fus_ld_aux_wb   = sc.fus_ld_aux_wb;
    a.fus_ld_post_alu = sc.fus_ld_post_alu;
    a.fus_dst2_tag    = sc.fus_dst2_tag;
    a.fus_dst2_gen    = sc.fus_dst2_gen;
    ent_to_agu = a;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  localparam int unsigned DSP_RING_W     = (DSP_DEPTH <= 1) ? 1 : $clog2(DSP_DEPTH);
  localparam int unsigned DSP_LANE_IDX_W = (LANES <= 1) ? 1 : $clog2(LANES);

  // Wave 21: True 2-stage registered D0 -> FF -> D1 dispatch pipeline.
  //   Stage D0: allocation into q_mem + PRF read/wakeup/const operand gather
  //             from q_mem -> registered d1_buf_q ring (decoupled from D1!).
  //   Stage D1: wakeup-snooping d1_buf_q -> steering / cluster / LSU / AGU /
  //             system commit + provenance update.
  // Depth DSP_D1_N >= 2 * DSP_MAX_ISSUE guarantees zero-bubble full-width
  // streaming without any D1->D0 combinational backpressure loop.
  disp_ent_t                 q_mem [0:DSP_DEPTH-1];
  logic [DSP_CNT_W-1:0]      q_cnt;
  logic [DSP_RING_W-1:0]     q_head_q, q_tail_q;
  logic [DSP_DEPTH-1:0]      q_slot_v_q;
  // Stage D0 head/head1 reads from q_mem
  /* verilator lint_off UNUSEDSIGNAL */
  disp_ent_t                 d0_head, d0_head1;
  mosaic_uop_pkg::uop_meta_t d0_head_meta, d0_head1_meta;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DSP_XLEN-1:0]       d0_head_s1_cval, d0_head_s2_cval;
  logic [DSP_XLEN-1:0]       d0_head1_s1_cval, d0_head1_s2_cval;
  logic                      d0_head_valid, d0_head1_valid;
  logic                      d0_s1_val_ready, d0_s2_val_ready, d0_s3_val_ready;
  logic [DSP_XLEN-1:0]       d0_s1_val_sel, d0_s2_val_sel, d0_s3_val_sel;
  logic                      d0_h0_ok_c, d0_h1_ok_c;
  // Stage D1 head/head1 reads from registered d1_buf_q
  disp_ent_t                 head;
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_uop_pkg::uop_meta_t head_meta;
  disp_sys_pay_t             head_sys_pay;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DSP_XLEN-1:0]       head_imm;
  logic                      head_valid;
  logic [DSP_CNT_W-1:0]      q_cnt_next;
  logic                      queue_has_room;
  logic                      head_fire;
  logic                      alloc_now;
  logic                      alloc_ok [0:LANES-1];
  logic                      lane_special [0:LANES-1];
  logic [DSP_CLS_W-1:0]      target_cluster [0:LANES-1];
  logic                      lane_shared_route [0:LANES-1];
  logic                      lane_off_route [0:LANES-1];
  logic                      lane_walk [0:LANES-1];
  logic [DSP_LANE_CNT_W-1:0] walk_rank [0:LANES-1];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [DSP_LANE_CNT_W-1:0] walk_offer_count;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DSP_LANE_CNT_W-1:0] walk_accept_count;
  logic                      init_fold [0:3*LANES-1];
  mosaic_uop_pkg::uop_meta_t new_meta [0:LANES-1];
  disp_ent_t                 e_new [0:LANES-1];
  logic [DSP_LANE_CNT_W-1:0] eligible_count, offer_count, accepted_count;
  logic [DSP_CNT_W-1:0]      pop_n;
  logic [DSP_CNT_W-1:0]      d0_pop_n;
  logic                      head1_valid;
  /* verilator lint_off UNUSEDSIGNAL */
  disp_ent_t                 head1;
  mosaic_uop_pkg::uop_meta_t head1_meta;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DSP_XLEN-1:0]       head1_imm;
  logic                      head1_is_mem, head1_is_sys;
  logic                      head1_is_store, head1_is_atomic, head1_is_cbo;
  logic                      h1_mem_offer_c, h1_mem2_offer_c, h1_uses_ins1, head_early_st_ok_c, h1_early_st_ok_c;
`ifdef MOSAIC_DISPATCH_MUTANT_H1_NO_CTRL
  logic                      head1_is_ctrl;
`endif
  logic                      head1_fire;
  logic                      mut_no_pair_c;
  logic                      h1_need_s1, h1_need_s2, h1_need_s3;
  logic [4:0]                wu_v_bus;
  logic [4:0][DSP_TAG_W-1:0] wu_t_bus;
  logic [4:0][DSP_IGEN_W-1:0] wu_g_bus;
  logic [4:0][DSP_XLEN-1:0]  wu_d_bus;
  logic                      s1_wu_hit_c, s2_wu_hit_c, s3_wu_hit_c;
  logic [DSP_XLEN-1:0]       s1_wu_val_c, s2_wu_val_c, s3_wu_val_c;
  logic                      h1_s1_wu_hit_c, h1_s2_wu_hit_c, h1_s3_wu_hit_c;
  logic [DSP_XLEN-1:0]       h1_s1_wu_val_c, h1_s2_wu_val_c, h1_s3_wu_val_c;
  logic [DSP_XLEN-1:0]       prf_rsp_data_a  [0:DSP_BANKS-1];
  logic [DSP_XLEN-1:0]       prf_rsp2_data_a [0:DSP_BANKS-1];

  // Parametric N-wide issue-insert slots beyond slot 0 and slot 1.
  //
  // Pedagogical Design Notes (Wave 15A-3 — UW-Madison ECE 551 + ECE 552):
  //   Asymmetric 3-LSU (`DSP_LSU_2L1S = (LANES >= 4)`, i.e. 2 Load + 1 Store):
  //   1. Workload Bottleneck (ECE 552): General integer/memory code (CoreMark,
  //      Dhrystone) exhibits a ~2:1 Load:Store instruction ratio. Symmetric
  //      2-LSU (`DSP_DUAL_MEM`) stalls a 3rd memory op whenever two loads and
  //      a store co-issue in the same cycle, while a symmetric 3-LSU would
  //      require 3 load-read ports on Tile-L0 and 3-port LQ/SQ allocators.
  //   2. Structural & SRAM Port Economics (ECE 551): Restricting the 3rd memory
  //      insert port (`mem_ins3_*`) strictly to `{L+L+S, L+S+L, S+L+L}` triples
  //      (at most 2 loads and 1 store per cycle across `agu_q` and `hx` direct
  //      dispatch) keeps the 4-bank 1RW Tile-L0 strictly at `<= 2R + 1W` and
  //      maps directly onto existing 2-port `mosaic_load_queue` + 2-port
  //      `mosaic_store_queue` allocators with ZERO 3-read-port SRAM bloat.
  //   3. Ordering, Atomicity & Lockstep Rename Contract:
  //      Strict program age order (`mem_ins -> mem_ins2 -> mem_ins3`), Store-Set
  //      MDP dependency barriers, and serialized `Zacas`/`Zabha`/`Zalasr`/
  //      128-bit `amocas.q` atomics are preserved; `atomic_bundle_i` aligns
  //      allocation admission with 2-stage `PIPE_RENAME=1` lockstep dispatch.
  //      Net effect: recovers the `-0.80%` 2-stage Rename + Deep FPU IPC cost
  //      for positive Geomean IPC across W4-Chimera-MPU (`+0.34%`, `9.16-9.17`
  //      CM/MHz), W8 (`+1.01%`, `3.65` DM/MHz), and W10 (`+0.57%`, `9.83` CM/MHz).
  localparam bit          DSP_DUAL_CLU_INS = (mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER >= 2) && (LANES >= 2);
  localparam bit          DSP_DUAL_MEM     = (LANES > 2);
  localparam bit          DSP_LSU_2L1S     = (LANES >= 4);
  localparam bit          DSP_DUAL_FPMD    = (LANES >= 4) && (DSP_CLUSTERS >= 2) &&
                                             (mosaic_cfg_pkg::MOSAIC_MULDIV_UNITS >= 2) &&
                                             (mosaic_cfg_pkg::MOSAIC_FP_UNITS >= 2);
  localparam logic [DSP_CLS_W-1:0] DSP_CLS1_SAFE = (DSP_CLUSTERS >= 2) ? DSP_CLS_W'(1) : {DSP_CLS_W{1'b0}};
  localparam int unsigned DSP_MAX_ISSUE    = DSP_DUAL_CLU_INS ? LANES
                                           : (((DSP_CLUSTERS + 1) < LANES) ? (DSP_CLUSTERS + 1) : LANES);
  localparam int unsigned DSP_EXTRA_ISS = (DSP_MAX_ISSUE > 2) ? (DSP_MAX_ISSUE - 2) : 0;
  localparam int unsigned DSP_EX_SLOT_N = (DSP_EXTRA_ISS > 0) ? DSP_EXTRA_ISS : 1;
  localparam int unsigned DSP_EX_IDX_W  = (DSP_EX_SLOT_N <= 1) ? 1 : $clog2(DSP_EX_SLOT_N);
`ifdef MOSAIC_W26_EXP_D1_8
  localparam int unsigned DSP_D1_N      = DSP_WIDE_OOO ? 8
`else
  localparam int unsigned DSP_D1_N      = DSP_WIDE_OOO ? 16
`endif
                                        : ((DSP_MAX_ISSUE <= 2) ? 4
                                           : ((DSP_MAX_ISSUE <= 4) ? 8 : 16));
  localparam int unsigned DSP_D1_IDX_W  = $clog2(DSP_D1_N);
  localparam int unsigned DSP_D1_CNT_W  = $clog2(DSP_D1_N + 1);
  localparam int unsigned DSP_D1_LVLS   = $clog2(DSP_D1_N);

  // Registered D0 -> D1 staging ring (stationary circular buffer, wakeup-snooping)
  logic [DSP_D1_CNT_W-1:0]       d1_cnt_q;
  logic [DSP_D1_IDX_W-1:0]       d1_head_q, d1_tail_q;
  logic [DSP_D1_IDX_W-1:0]       d1_head_h0_q, d1_head_h1_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [DSP_D1_IDX_W-1:0]       d1_head_hx_q [0:DSP_EX_SLOT_N-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DSP_D1_N-1:0]           d1_slot_v_q;
  logic [DSP_D1_N-1:0]           d1_s1_rdy_q, d1_s2_rdy_q, d1_s3_rdy_q;
  disp_ent_t                     d1_ent_q    [0:DSP_D1_N-1];
  logic [DSP_XLEN-1:0]           d1_s1_val_q [0:DSP_D1_N-1];
  logic [DSP_XLEN-1:0]           d1_s2_val_q [0:DSP_D1_N-1];
  logic [DSP_XLEN-1:0]           d1_s3_val_q [0:DSP_D1_N-1];
  logic [DSP_D1_N-1:0]           d1_s1_rdy_eff, d1_s2_rdy_eff, d1_s3_rdy_eff;
  logic [DSP_D1_N-1:0]           d1_wu_hit1, d1_wu_hit2, d1_wu_hit3;
  logic [DSP_XLEN-1:0]           d1_s1_val_eff [0:DSP_D1_N-1];
  logic [DSP_XLEN-1:0]           d1_s2_val_eff [0:DSP_D1_N-1];
  logic [DSP_XLEN-1:0]           d1_s3_val_eff [0:DSP_D1_N-1];
  logic [DSP_D1_CNT_W-1:0]       d0_push_n_c;
  logic [DSP_D1_CNT_W-1:0]       d1_pop_n_c;
  disp_ent_t                     d0_enq_ent_c [0:DSP_D1_N-1];
  logic [DSP_D1_N-1:0]           d0_enq_s1r_c, d0_enq_s2r_c, d0_enq_s3r_c;
  logic [DSP_XLEN-1:0]           d0_enq_s1v_c [0:DSP_D1_N-1];
  logic [DSP_XLEN-1:0]           d0_enq_s2v_c [0:DSP_D1_N-1];
  logic [DSP_XLEN-1:0]           d0_enq_s3v_c [0:DSP_D1_N-1];

  /* verilator lint_off UNUSEDSIGNAL */
  logic [DSP_EX_SLOT_N-1:0]      hx_rd1, hx_rd2, hx_rd3;
  logic [DSP_EX_SLOT_N-1:0]      hx_rd1_p1, hx_rd2_p1, hx_rd3_p1;
  disp_ent_t                     d0_hx_ent   [0:DSP_EX_SLOT_N-1];
  mosaic_uop_pkg::uop_meta_t     d0_hx_meta  [0:DSP_EX_SLOT_N-1];
  logic [DSP_EX_SLOT_N-1:0]      d0_hx_ok_c;
  logic [DSP_EX_SLOT_N-1:0]      d0_hx_s1_rdy, d0_hx_s2_rdy, d0_hx_s3_rdy;
  logic [DSP_XLEN-1:0]           d0_hx_s1_val [0:DSP_EX_SLOT_N-1];
  logic [DSP_XLEN-1:0]           d0_hx_s2_val [0:DSP_EX_SLOT_N-1];
  logic [DSP_XLEN-1:0]           d0_hx_s3_val [0:DSP_EX_SLOT_N-1];
  logic [DSP_XLEN-1:0]           d0_hx_s1_cval [0:DSP_EX_SLOT_N-1];
  logic [DSP_XLEN-1:0]           d0_hx_s2_cval [0:DSP_EX_SLOT_N-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DSP_BANK_IDX_W-1:0]     hx_bank1 [0:DSP_EX_SLOT_N-1];
  logic [DSP_BANK_IDX_W-1:0]     hx_bank2 [0:DSP_EX_SLOT_N-1];
  logic [DSP_BANK_IDX_W-1:0]     hx_bank3 [0:DSP_EX_SLOT_N-1];
  /* verilator lint_off UNUSEDSIGNAL */
  disp_ent_t                     hx_ent   [0:DSP_EX_SLOT_N-1];
  mosaic_uop_pkg::uop_meta_t     hx_meta  [0:DSP_EX_SLOT_N-1];
  logic [DSP_CLS_W-1:0]          hx_pref_c  [0:DSP_EX_SLOT_N-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DSP_XLEN-1:0]           hx_imm     [0:DSP_EX_SLOT_N-1];
  logic [DSP_EX_SLOT_N-1:0]      hx_s1_rdy, hx_s2_rdy, hx_s3_rdy;
  logic [DSP_XLEN-1:0]           hx_s1_val [0:DSP_EX_SLOT_N-1];
  logic [DSP_XLEN-1:0]           hx_s2_val [0:DSP_EX_SLOT_N-1];
  logic [DSP_XLEN-1:0]           hx_s3_val [0:DSP_EX_SLOT_N-1];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [DSP_EX_SLOT_N-1:0]      hx_clu_fire, hx_clu_slot1, hx_mem_offer, hx_mem2_offer, hx_mem3_offer, hx_fire;
  logic [DSP_RING_W-1:0]         q_head_h0_q, q_head_h1_q;
  logic [DSP_RING_W-1:0]         q_head_hx_q [0:DSP_EX_SLOT_N-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DSP_CLS_W-1:0]          h1_cluster_eff;
  logic [DSP_CLS_W-1:0]          hx_cluster_eff [0:DSP_EX_SLOT_N-1];
  logic [DSP_EX_SLOT_N-1:0]      hx_is_mem, hx_is_store;
  logic [DSP_EX_SLOT_N-1:0]      hx_raw_need1, hx_raw_need2, hx_raw_need3;
  logic [DSP_CNT_W-1:0]          hx_pop_n;
  logic                 h1_s1_share_c, h1_s2_share_c, h1_s3_share_c;
  logic [1:0]           h1_s1_share_src_c, h1_s2_share_src_c, h1_s3_share_src_c;
  logic                 h1_s1_share_rdy_c, h1_s2_share_rdy_c, h1_s3_share_rdy_c;
  logic [DSP_XLEN-1:0]  h1_s1_share_val_c, h1_s2_share_val_c, h1_s3_share_val_c;
  logic                 h1_s2_same_s1_c, h1_s3_same_s1_c, h1_s3_same_s2_c;
  logic [DSP_CLS_W-1:0] aff_toggle;
  logic [DSP_BANK_W-1:0] bank_walk_q;
  logic                 fpmd_rr_q;
  logic                 s1_needs_read, s2_needs_read, s3_needs_read;
  logic [2:0]           operand_held_q;
  logic [DSP_XLEN-1:0]  operand_value_q [3];
  logic                 head_is_sys;
  logic                 sys_ins_offer;
  logic [DSP_XLEN-1:0]  sys_src1_val;
  logic [DSP_XLEN-1:0]  sys_src2_val;
  logic [2:0][DSP_BANK_IDX_W-1:0] bank_of_src;
  logic [2:0][DSP_BANK_IDX_W-1:0] bank_of_src1;
  logic                 h1_rd1, h1_rd2, h1_rd3;
  logic                 h1_rd1_p1, h1_rd2_p1, h1_rd3_p1;
  logic                 h1_s1_not_wr_c, h1_s2_not_wr_c, h1_s3_not_wr_c;
  logic                 d0_h1_s1_ok, d0_h1_s2_ok, d0_h1_s3_ok;
  logic                 d0_h1_s1_rdy, d0_h1_s2_rdy, d0_h1_s3_rdy;
  logic [DSP_XLEN-1:0]  d0_h1_s1_val, d0_h1_s2_val, d0_h1_s3_val;
  logic                 h1_s1_rdy, h1_s2_rdy, h1_s3_rdy;
  logic [DSP_XLEN-1:0]  h1_s1_val, h1_s2_val, h1_s3_val;
  logic                 ins_ready1, h1_ins_ok;
  logic                 s1_present, s2_present, s3_present;
  logic                 s2_present2, s3_present2;
  logic                 s1_value_ok, s2_value_ok, s3_value_ok;
  logic                 s1_conflict, s2_conflict, s3_conflict;
  logic                 s1_bad, s2_bad, s3_bad;
  // Wave 13B-3: Compact 8-entry shared constant table (replaces PRF_N x 64b array).
  logic [DSP_CONST_N-1:0]  const_v_q;
  logic [DSP_CONST_W-1:0]  const_ptr_q;
  logic [DSP_TAG_W-1:0]    const_tag_q [0:DSP_CONST_N-1];
  logic [DSP_IGEN_W-1:0]   const_gen_q [0:DSP_CONST_N-1];
  logic [DSP_XLEN-1:0]     const_val_q [0:DSP_CONST_N-1];
  logic                    rs1_tab_hit_c [0:LANES-1];
  logic [DSP_CONST_W-1:0]  rs1_tab_idx_c [0:LANES-1];
  logic                    rs2_tab_hit_c [0:LANES-1];
  logic [DSP_CONST_W-1:0]  rs2_tab_idx_c [0:LANES-1];
  logic                    const_prod_v [0:LANES-1];
  logic [DSP_XLEN-1:0]     const_prod_val [0:LANES-1];
  logic [DSP_CONST_N-1:0]  const_slot_we_c;
  logic [DSP_CONST_N-1:0]  const_inv_c;
  logic [DSP_TAG_W-1:0]    const_slot_tag_c [0:DSP_CONST_N-1];
  logic [DSP_IGEN_W-1:0]   const_slot_gen_c [0:DSP_CONST_N-1];
  logic [DSP_XLEN-1:0]     const_slot_val_c [0:DSP_CONST_N-1];
  logic [DSP_CONST_W:0]    const_wr_cnt_c;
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
  // Wave 12D-1D / 13B-3 / 26-1: Decoupled OoO AGU reservation queue with slim agu_ent_t.
  localparam bit          DSP_AGU_EN    = (LANES >= 2);
  localparam int unsigned DSP_AGU_CNT_W = $clog2(DSP_AGU_N + 1);
  logic                       agu_en_c;
  logic                       agu_lsq_empty_c;
  logic [DSP_AGU_CNT_W-1:0]   agu_cnt_q, agu_unalloc_cnt_q;
  logic [DSP_AGU_IDX_W-1:0]   agu_head_q, agu_aptr_q, agu_tail_q;
  logic [DSP_AGU_N-1:0]       agu_slot_v_q, agu_alloc_q, agu_done_q, agu_ge_head_q;
  logic [DSP_LQ_PIDX_W-1:0]   agu_pidx_q   [0:DSP_AGU_N-1];
  logic [DSP_AGU_N-1:0]       agu_s1_rdy_q, agu_s2_rdy_q, agu_s3_rdy_q;
  agu_ent_t                   agu_ent_q    [0:DSP_AGU_N-1];
  logic [DSP_XLEN-1:0]        agu_s1_val_q [0:DSP_AGU_N-1];
  logic [DSP_XLEN-1:0]        agu_s2_val_q [0:DSP_AGU_N-1];
  logic [DSP_XLEN-1:0]        agu_s3_val_q [0:DSP_AGU_N-1];
  logic [DSP_AGU_N-1:0]       agu_s1_rdy_eff, agu_s2_rdy_eff, agu_s3_rdy_eff;
  logic [DSP_AGU_N-1:0]       agu_wu_hit1, agu_wu_hit2, agu_wu_hit3;
  logic [DSP_XLEN-1:0]        agu_s1_val_eff [0:DSP_AGU_N-1];
  logic [DSP_XLEN-1:0]        agu_s2_val_eff [0:DSP_AGU_N-1];
  logic [DSP_XLEN-1:0]        agu_s3_val_eff [0:DSP_AGU_N-1];
  /* verilator lint_off UNUSEDSIGNAL */
  agu_ent_t                   agu0_ent_c, agu1_ent_c, agu2_ent_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [2:0]                 agu_h_s1_rdy_c, agu_h_s2_rdy_c, agu_h_s3_rdy_c;
  logic [DSP_XLEN-1:0]        agu_h_s1_val_c [0:2];
  logic [DSP_XLEN-1:0]        agu_h_s2_val_c [0:2];
  logic [DSP_XLEN-1:0]        agu_h_s3_val_c [0:2];
  logic                       agu0_is_store, agu1_is_store, agu2_is_store;
  logic                       agu0_early_st_ok, agu0_early_st_s3_ok;
  logic                       agu1_early_st_ok, agu1_early_st_s3_ok;
  logic                       agu2_early_st_ok, agu2_early_st_s3_ok, agu2_2l1s_ok;
  logic                       agu0_full_rdy_c, agu1_full_rdy_c, agu2_full_rdy_c;
  logic                       agu0_early_lsq_ok_c, agu1_early_lsq_ok_c, agu2_early_lsq_ok_c;
  logic                       agu0_addr_valid_c, agu1_addr_valid_c, agu2_addr_valid_c;
  logic                       agu0_mem_offer, agu1_mem2_offer, agu2_mem3_offer;
  logic                       agu0_fire, agu1_fire, agu2_fire;
  logic [DSP_AGU_CNT_W-1:0]   agu_alloc_n_c, agu_pop_n;
  logic                       head_agu_enq_c, h1_agu_enq_c;
  logic                       head_agu_fall_c, head_agu_do_c;
  logic                       h1_agu_room_c, h1_agu_fall_c, h1_agu_do_c;
  logic [DSP_EX_SLOT_N-1:0]   hx_agu_do;
  logic [DSP_XLEN-1:0]  s1_val_sel, s2_val_sel, s3_val_sel;
  logic [DSP_UOP_ID_W-1:0] ins_uop_v;
  mosaic_uop_pkg::uop_meta_t ins_meta_v;
  logic [DSP_XLEN-1:0]  ins_imm_v;
  logic [DSP_TAG_W-1:0] ins_dst_tag_v;
  logic [DSP_IGEN_W-1:0] ins_dst_gen_v;

  assign wu_v_bus = {wu4_valid_i, wu3_valid_i, wu2_valid_i, wu1_valid_i, wu0_valid_i};
  assign wu_t_bus = {wu4_tag_i,   wu3_tag_i,   wu2_tag_i,   wu1_tag_i,   wu0_tag_i};
  assign wu_g_bus = {wu4_gen_i,   wu3_gen_i,   wu2_gen_i,   wu1_gen_i,   wu0_gen_i};
  assign wu_d_bus = {wu4_val_i,   wu3_val_i,   wu2_val_i,   wu1_val_i,   wu0_val_i};

  for (genvar b_u = 0; b_u < DSP_BANKS; b_u++) begin : g_prf_rsp_unpack
    assign prf_rsp_data_a[b_u]  = prf_rsp_data[b_u*DSP_XLEN +: DSP_XLEN];
    assign prf_rsp2_data_a[b_u] = prf_rsp2_data[b_u*DSP_XLEN +: DSP_XLEN];
  end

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
  logic [DSP_OWN_GEN_W-1:0]   clu_own_gen;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                       clu_own_publish;
  logic [DSP_OWN_CNT_W-1:0]   clu_own_cnt_uop;
  logic [2:0]                 clu_lease_ins_q;
  logic                       clu_lease_pending_q;
  logic                       clu1_active;
  logic                       clu1_active_q;
  logic                       fab_reconfig_inc_q;
  logic [31:0]                fab_reconfig_ctr_q;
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
  // Wave 20B: Compute admission capacity strictly from registered q_cnt,
  // severing the pop_n -> admit_prefix -> q_mem combinational feedback loop.
  assign queue_has_room = (q_cnt < DSP_CNT_W'(DSP_DEPTH));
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
  // Wave 13B-3: Balanced O(log N) Kogge-Stone prefix-AND / prefix-sum trees
  // replace O(N) serial loops over LANES.
  localparam int unsigned DSP_LANE_POW2 = (LANES <= 1) ? 1 : (1 << $clog2(LANES));
  localparam int unsigned DSP_LANE_LVLS = (DSP_LANE_POW2 <= 1) ? 0 : $clog2(DSP_LANE_POW2);

  always_comb begin : admit_prefix
    logic [DSP_LANE_POW2-1:0] elig_p, cap_p;
    logic [4:0]               tag_sum [0:DSP_LANE_POW2-1];
    logic [DSP_LANE_CNT_W-1:0] elig_pop [0:DSP_LANE_POW2-1];
    logic [DSP_LANE_CNT_W-1:0] off_pop  [0:DSP_LANE_POW2-1];
    logic                      all_fit_v;
    elig_p = '0;
    cap_p  = '0;
    all_fit_v = 1'b1;
    for (int unsigned i = 0; i < DSP_LANE_POW2; i++) begin
      tag_sum[i]  = 5'd0;
      elig_pop[i] = '0;
      off_pop[i]  = '0;
    end
    for (int unsigned k = 0; k < LANES; k++) begin
      logic ord_mem_k, ctrl_k, needs_tag_k;
      ord_mem_k = fast_disp_en_i &&
                  ((dec_ctl[k].mem_kind == mosaic_pkg::MEM_LOAD) ||
                   (dec_ctl[k].mem_kind == mosaic_pkg::MEM_STORE)) &&
                  !dec_ctl[k].h_guest && !dec_ctl[k].mem_size[2] &&
                  !dec_ctl[k].amo_aq && !dec_ctl[k].amo_rl;
      ctrl_k    = fast_bpu_en_i &&
                  (dec_ctl[k].is_branch || dec_ctl[k].is_jal || dec_ctl[k].is_jalr);
      lane_special[k] = !dec_ctl[k].valid ||
                        ((dec_ctl[k].mem_kind != mosaic_pkg::MEM_NONE) && !ord_mem_k) ||
                        dec_ctl[k].is_system || dec_ctl[k].is_miscmem ||
                        dec_ctl[k].is_vec ||
                        ((dec_ctl[k].is_branch || dec_ctl[k].is_jal || dec_ctl[k].is_jalr) &&
                         !ctrl_k);
      needs_tag_k = (dec_ctl[k].rd != 5'd0) ||
                    (dec_ctl[k].fp_dst_fp && dec_ctl[k].reg_write);
      tag_sum[k]  = 5'(needs_tag_k) +
                    5'(dec_ctl[k].is_fused && dec_ctl[k].fus_dst2_v && (dec_ctl[k].fus_rd2 != 5'd0));
    end
    for (int unsigned k = 0; k < LANES; k++) begin
      elig_p[k] = dec_valid[k] && ((k == 0) || (!lane_special[0] && !lane_special[k]));
    end
    // Balanced O(log N) prefix-AND for eligible mask and prefix-sum for tag_need.
    for (int unsigned lvl = 0; lvl < DSP_LANE_LVLS; lvl++) begin
      logic [DSP_LANE_POW2-1:0] elig_next;
      logic [4:0]               tag_next [0:DSP_LANE_POW2-1];
      int unsigned stride;
      stride = 1 << lvl;
      elig_next = elig_p;
      for (int unsigned i = 0; i < DSP_LANE_POW2; i++) tag_next[i] = tag_sum[i];
      for (int unsigned i = 0; i < DSP_LANE_POW2; i++) begin
        if (i >= stride) begin
          elig_next[i] = elig_p[i] & elig_p[i - stride];
          tag_next[i]  = tag_sum[i] + tag_sum[i - stride];
        end
      end
      elig_p = elig_next;
      for (int unsigned i = 0; i < DSP_LANE_POW2; i++) tag_sum[i] = tag_next[i];
    end
    for (int unsigned k = 0; k < LANES; k++) begin
      logic lane_cap_k;
      lane_cap_k = alloc_now && elig_p[k] &&
                   (DSP_OCC_W'(k) < rob_free_count) &&
                   (({1'b0, q_cnt} + (DSP_CNT_W+1)'(k)) < (DSP_CNT_W+1)'(DSP_DEPTH)) &&
                   ((DSP_TAG_W+1)'(tag_sum[k]) <= rename_free_count) &&
                   (DSP_OCC_W'(tag_sum[k]) <= rename_journal_free_count);
`ifdef MOSAIC_DISPATCH_MUTANT_NO_PAIR
      cap_p[k] = lane_cap_k && (k == 0);
`elsif MOSAIC_DISPATCH_MUTANT_GROUP2_ONLY
      cap_p[k] = lane_cap_k && (k <= 1);
`else
      cap_p[k] = lane_cap_k;
`endif
    end
    // Balanced O(log N) prefix-AND for offered mask.
    for (int unsigned lvl = 0; lvl < DSP_LANE_LVLS; lvl++) begin
      logic [DSP_LANE_POW2-1:0] cap_next;
      int unsigned stride;
      stride = 1 << lvl;
      cap_next = cap_p;
      for (int unsigned i = 0; i < DSP_LANE_POW2; i++) begin
        if (i >= stride) cap_next[i] = cap_p[i] & cap_p[i - stride];
      end
      cap_p = cap_next;
    end
    if (atomic_bundle_i) begin
      for (int unsigned k = 0; k < LANES; k++) begin
        if (dec_valid[k] && !cap_p[k]) all_fit_v = 1'b0;
      end
      for (int unsigned k = 0; k < LANES; k++) begin
        cap_p[k] = dec_valid[k] && all_fit_v;
      end
    end
    for (int unsigned k = 0; k < LANES; k++) begin
      alloc_req[k] = cap_p[k];
      elig_pop[k]  = DSP_LANE_CNT_W'(elig_p[k]);
      off_pop[k]   = DSP_LANE_CNT_W'(cap_p[k]);
    end
    // Balanced O(log N) reduction trees for eligible_count and offer_count.
    for (int unsigned lvl = 0; lvl < DSP_LANE_LVLS; lvl++) begin
      for (int unsigned j = 0; j < (DSP_LANE_POW2 >> (lvl + 1)); j++) begin
        elig_pop[j] = elig_pop[2*j] + elig_pop[2*j + 1];
        off_pop[j]  = off_pop[2*j]  + off_pop[2*j + 1];
      end
    end
    eligible_count = elig_pop[0];
    offer_count    = off_pop[0];
  end

  always_comb begin
    logic [DSP_LANE_POW2-1:0]  ok_p;
    logic [DSP_LANE_CNT_W-1:0] ok_pop [0:DSP_LANE_POW2-1];
    ok_p = '0;
    for (int unsigned i = 0; i < DSP_LANE_POW2; i++) ok_pop[i] = '0;
    for (int unsigned k = 0; k < LANES; k++) begin
      ok_p[k] = alloc_req[k] && alloc_accepted[k] && rob_alloc_ok[k];
    end
    for (int unsigned lvl = 0; lvl < DSP_LANE_LVLS; lvl++) begin
      logic [DSP_LANE_POW2-1:0] ok_next;
      int unsigned stride;
      stride = 1 << lvl;
      ok_next = ok_p;
      for (int unsigned i = 0; i < DSP_LANE_POW2; i++) begin
        if (i >= stride) ok_next[i] = ok_p[i] & ok_p[i - stride];
      end
      ok_p = ok_next;
    end
    for (int unsigned k = 0; k < LANES; k++) begin
      alloc_ok[k] = ok_p[k];
      ok_pop[k]   = DSP_LANE_CNT_W'(ok_p[k]);
    end
    for (int unsigned lvl = 0; lvl < DSP_LANE_LVLS; lvl++) begin
      for (int unsigned j = 0; j < (DSP_LANE_POW2 >> (lvl + 1)); j++) begin
        ok_pop[j] = ok_pop[2*j] + ok_pop[2*j + 1];
      end
    end
    accepted_count = ok_pop[0];
  end

  // --------------------------------------------------------------------------
  // The affinity walk (allocation-time)
  // --------------------------------------------------------------------------
  always_comb begin
    logic [DSP_LANE_CNT_W-1:0] walk_inc [0:DSP_LANE_POW2-1];
    for (int unsigned i = 0; i < DSP_LANE_POW2; i++) walk_inc[i] = '0;
    for (int unsigned k = 0; k < LANES; k++) begin
      lane_shared_route[k] = dec_ctl[k].is_muldiv || dec_ctl[k].is_fp;
      lane_off_route[k] = !dec_ctl[k].valid ||
                          (dec_ctl[k].mem_kind != mosaic_pkg::MEM_NONE) ||
                          dec_ctl[k].is_system || dec_ctl[k].is_miscmem ||
                          dec_ctl[k].is_vec;
      lane_walk[k] = alloc_req[k] && !lane_shared_route[k] && !lane_off_route[k];
      walk_inc[k]  = DSP_LANE_CNT_W'(lane_walk[k]);
    end
    // Balanced O(log N) inclusive prefix sum; exclusive rank = inc[k] - lane_walk[k].
    for (int unsigned lvl = 0; lvl < DSP_LANE_LVLS; lvl++) begin
      logic [DSP_LANE_CNT_W-1:0] walk_next [0:DSP_LANE_POW2-1];
      int unsigned stride;
      stride = 1 << lvl;
      for (int unsigned i = 0; i < DSP_LANE_POW2; i++) walk_next[i] = walk_inc[i];
      for (int unsigned i = 0; i < DSP_LANE_POW2; i++) begin
        if (i >= stride) walk_next[i] = walk_inc[i] + walk_inc[i - stride];
      end
      for (int unsigned i = 0; i < DSP_LANE_POW2; i++) walk_inc[i] = walk_next[i];
    end
    for (int unsigned k = 0; k < LANES; k++) begin
      walk_rank[k] = walk_inc[k] - DSP_LANE_CNT_W'(lane_walk[k]);
    end
    walk_offer_count = walk_inc[LANES - 1];
  end

  always_comb begin
    logic [DSP_LANE_CNT_W-1:0] wacc_pop [0:DSP_LANE_POW2-1];
    for (int unsigned i = 0; i < DSP_LANE_POW2; i++) wacc_pop[i] = '0;
    for (int unsigned k = 0; k < LANES; k++) begin
      wacc_pop[k] = DSP_LANE_CNT_W'(alloc_ok[k] && !lane_shared_route[k] && !lane_off_route[k]);
    end
    for (int unsigned lvl = 0; lvl < DSP_LANE_LVLS; lvl++) begin
      for (int unsigned j = 0; j < (DSP_LANE_POW2 >> (lvl + 1)); j++) begin
        wacc_pop[j] = wacc_pop[2*j] + wacc_pop[2*j + 1];
      end
    end
    walk_accept_count = wacc_pop[0];
  end
`ifdef MOSAIC_DISPATCH_MUTANT_DROP_PAIR_TAIL
  // Consume an eligible but unallocated tail: architecture must detect the loss.
  assign o_pop_count = (alloc_now && (eligible_count > accepted_count))
                       ? eligible_count : accepted_count;
`else
  assign o_pop_count = accepted_count;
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
    // Fixed affinity: MUL/DIV and FP macros are pinned to cluster 0; every
    // other walk slot takes (aff_toggle + walk_rank[k]) mod DSP_CLUSTERS via
    // zero-$mod conditional subtraction.
`ifdef MOSAIC_DISPATCH_MUTANT_WALK_BY_BUNDLE
    assign target_cluster[k] = lane_shared_route[k]
                               ? '0
                               : mod_cls_sum(6'(aff_toggle) + 6'(k));
`else
    assign target_cluster[k] = lane_shared_route[k]
                               ? '0
                               : mod_cls_sum(6'(aff_toggle) + 6'(walk_rank[k]));
`endif
    assign o_alloc_target_cluster[k] = target_cluster[k];
    assign o_alloc_bias_bank[k] = (fast_disp_en_i && (fab_sched_mode == 2'd0))
        ? mod_banks_small(6'(bank_walk_q) + 6'(k))
        : ((fab_sched_mode == 2'd2)
           ? mod_banks_small(6'(target_cluster[k]) + 6'd1)
           : mod_banks_small(6'(target_cluster[k])));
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
  assign head_steerable = head_valid && !head.sys && !head.vec && !head_is_mem;
  assign head_age       = head.age;
  assign clu1_blocked   = (fab_sched_mode == 2'd3) && (clu_own_stop_admit || clu_own_gen[0]);
  // Wave 20B.2: Canonicalize steerable class to {UOP_ALU, UOP_MULDIV} because
  // `head_steerable` guarantees class_ in {ALU, BRANCH, MULDIV, FP}, where
  // ALU/BRANCH and MULDIV/FP share identical capability & fixed-unit rows.
  // Allows synthesis to prune dead LSU unit from u_steer's min_occ/min_age
  // serial chain while remaining 100% exact (incl. IGNORE_CAPABILITY mutant).
  mosaic_uop_pkg::uop_class_e steer_req_class_c;
  assign steer_req_class_c = head_is_shared_c ? mosaic_uop_pkg::UOP_MULDIV
                                              : mosaic_uop_pkg::UOP_ALU;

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
      .req_class      (steer_req_class_c),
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
  // Wave 22 STA cut: register clu1_active_q and fab_reconfig_inc_q so the deep
  // steering/router cone feeding c_ins_valid[1] never chains through u_clu_owner
  // into the 32-bit telemetry counter o_fab_reconfig_ctr (zero IPC impact).
  assign clu_own_uop_new    = (fab_sched_mode == 2'd3) && !clu_own_stop_admit &&
                              clu1_active_q && (clu_own_cnt_uop == {DSP_OWN_CNT_W{1'b0}});
  assign clu_own_uop_done   = !clu1_active_q && (clu_own_cnt_uop != {DSP_OWN_CNT_W{1'b0}});
  assign clu_own_ctrl_valid = (fab_sched_mode == 2'd3) && clu_lease_pending_q && clu_own_ctrl_ready;
  assign clu_own_ack_valid  = clu_own_ack_req && !clu1_active_q;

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
      .o_publish_count          (),
      .o_abort_count            (),
      .o_gen_w                  (),
      .o_cnt_w                  (),
      .o_seq_w                  (),
      .o_drain_limit            (),
      .o_states                 ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // Wave 20B.2: Parallel 1-level pre-decoded tag-cluster provenance updates.
  // Decodes 1-hot tag masks directly from stationary queue/AGU slots in
  // parallel with steering & hx routing, eliminating both `g_ins_bus` muxing
  // and the 6-to-8-stage sequential priority write chain on `tag_cluster_valid_q`.
  logic [DSP_ENTRIES-1:0] tc_set_mask_c;
  logic [DSP_ENTRIES-1:0] tc_clr_mask_c;
  logic [DSP_CLS_W-1:0]   tc_pay_wdata_c [0:DSP_ENTRIES-1];

  always_comb begin : tag_cluster_upd_comb
    logic [DSP_ENTRIES-1:0] h0_oh_v, h1_oh_v, agu0_oh_v, agu1_oh_v, agu2_oh_v;
    logic [DSP_ENTRIES-1:0] hx_oh_v [0:DSP_EX_SLOT_N-1];
    logic                   h0_clu_acc_v, h0_set_v, h0_clr_v;
    logic                   h1_is_sh_v, h1_clu_acc_v, h1_set_v, h1_clr_v;
    logic [DSP_EX_SLOT_N-1:0] hx_set_v, hx_clr_v;
    logic                   agu0_clr_v, agu1_clr_v, agu2_clr_v;

    h0_oh_v   = (!head.dst_x0 && (head.dst_tag != {DSP_TAG_W{1'b0}}))
                ? ({{(DSP_ENTRIES-1){1'b0}}, 1'b1} << head.dst_tag) : {DSP_ENTRIES{1'b0}};
    h1_oh_v   = (!head1.dst_x0 && (head1.dst_tag != {DSP_TAG_W{1'b0}}))
                ? ({{(DSP_ENTRIES-1){1'b0}}, 1'b1} << head1.dst_tag) : {DSP_ENTRIES{1'b0}};
    agu0_oh_v = (!agu0_ent_c.dst_x0 && (agu0_ent_c.dst_tag != {DSP_TAG_W{1'b0}}))
                ? ({{(DSP_ENTRIES-1){1'b0}}, 1'b1} << agu0_ent_c.dst_tag) : {DSP_ENTRIES{1'b0}};
    agu1_oh_v = (DSP_DUAL_MEM && !agu1_ent_c.dst_x0 && (agu1_ent_c.dst_tag != {DSP_TAG_W{1'b0}}))
                ? ({{(DSP_ENTRIES-1){1'b0}}, 1'b1} << agu1_ent_c.dst_tag) : {DSP_ENTRIES{1'b0}};
    agu2_oh_v = (DSP_LSU_2L1S && !agu2_ent_c.dst_x0 && (agu2_ent_c.dst_tag != {DSP_TAG_W{1'b0}}))
                ? ({{(DSP_ENTRIES-1){1'b0}}, 1'b1} << agu2_ent_c.dst_tag) : {DSP_ENTRIES{1'b0}};

    h0_clu_acc_v = ins_ok_cluster && c_ins_ready[fab_cluster_eff];
    h0_set_v     = h0_clu_acc_v && !head_is_shared_c;
    h0_clr_v     = (h0_clu_acc_v && head_is_shared_c) ||
                   (mem_ins_offer && mem_ins_ready) ||
                   (sys_ins_offer && sys_ins_ready);

    h1_is_sh_v   = (head1_meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                   (head1_meta.class_ == mosaic_uop_pkg::UOP_FP);
    h1_clu_acc_v = head1_fire && !head1_is_mem &&
                   (h1_uses_ins1 ? (DSP_DUAL_CLU_INS && c_ins1_ready[h1_cluster_eff])
                                 : c_ins_ready[h1_cluster_eff]);
    h1_set_v     = h1_clu_acc_v && !h1_is_sh_v;
    h1_clr_v     = (h1_clu_acc_v && h1_is_sh_v) ||
                   (head1_fire && ((h1_mem_offer_c && mem_ins_ready) ||
                                   (DSP_DUAL_MEM && h1_mem2_offer_c && mem_ins2_ready)));

    agu0_clr_v   = agu0_fire;
    agu1_clr_v   = DSP_DUAL_MEM && agu1_fire;
    agu2_clr_v   = DSP_LSU_2L1S && agu2_fire;

    hx_set_v = '0;
    hx_clr_v = '0;
    for (int unsigned e = 0; e < DSP_EX_SLOT_N; e++) begin
      hx_oh_v[e] = {DSP_ENTRIES{1'b0}};
    end
    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        logic e_is_sh_v, e_clu_acc_v;
        hx_oh_v[e]  = (!hx_ent[e].dst_x0 && (hx_ent[e].dst_tag != {DSP_TAG_W{1'b0}}))
                      ? ({{(DSP_ENTRIES-1){1'b0}}, 1'b1} << hx_ent[e].dst_tag) : {DSP_ENTRIES{1'b0}};
        e_is_sh_v   = (hx_meta[e].class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                      (hx_meta[e].class_ == mosaic_uop_pkg::UOP_FP);
        e_clu_acc_v = hx_clu_fire[e] &&
                      (hx_clu_slot1[e] ? (DSP_DUAL_CLU_INS && c_ins1_ready[hx_cluster_eff[e]])
                                       : c_ins_ready[hx_cluster_eff[e]]);
        hx_set_v[e] = e_clu_acc_v && !e_is_sh_v;
        hx_clr_v[e] = (e_clu_acc_v && e_is_sh_v) ||
                      (hx_fire[e] && ((hx_mem_offer[e] && mem_ins_ready) ||
                                      (DSP_DUAL_MEM && hx_mem2_offer[e] && mem_ins2_ready) ||
                                      (DSP_LSU_2L1S && hx_mem3_offer[e] && mem_ins3_ready)));
      end
    end

    tc_set_mask_c = (h0_set_v ? h0_oh_v : {DSP_ENTRIES{1'b0}}) |
                    (h1_set_v ? h1_oh_v : {DSP_ENTRIES{1'b0}});
    tc_clr_mask_c = (h0_clr_v ? h0_oh_v : {DSP_ENTRIES{1'b0}}) |
                    (h1_clr_v ? h1_oh_v : {DSP_ENTRIES{1'b0}}) |
                    (agu0_clr_v ? agu0_oh_v : {DSP_ENTRIES{1'b0}}) |
                    (agu1_clr_v ? agu1_oh_v : {DSP_ENTRIES{1'b0}}) |
                    (agu2_clr_v ? agu2_oh_v : {DSP_ENTRIES{1'b0}});
    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_set_v[e]) tc_set_mask_c = tc_set_mask_c | hx_oh_v[e];
        if (hx_clr_v[e]) tc_clr_mask_c = tc_clr_mask_c | hx_oh_v[e];
      end
    end

    for (int unsigned t = 0; t < DSP_ENTRIES; t++) begin
      logic [DSP_CLS_W-1:0] wd_v;
      wd_v = ((h0_set_v && h0_oh_v[t]) ? fab_cluster_eff : {DSP_CLS_W{1'b0}}) |
             ((h1_set_v && h1_oh_v[t]) ? h1_cluster_eff  : {DSP_CLS_W{1'b0}});
      if (DSP_EXTRA_ISS > 0) begin
        for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
          if (hx_set_v[e] && hx_oh_v[e][t]) wd_v = wd_v | hx_cluster_eff[e];
        end
      end
      tc_pay_wdata_c[t] = wd_v;
    end
  end

  always_ff @(posedge clk) begin : tag_cluster_ctl_ff
    if (rst) begin
      tag_cluster_valid_q <= '0;
      last_steered_cls_q  <= 1'b0;
      clu_own_ctrl_seq_q  <= 8'd1;
      clu_lease_ins_q     <= 3'd0;
      clu_lease_pending_q <= 1'b0;
      clu1_active_q       <= 1'b0;
      fab_reconfig_inc_q  <= 1'b0;
      fab_reconfig_ctr_q  <= 32'd0;
    end else begin
      tag_cluster_valid_q <= (tag_cluster_valid_q | tc_set_mask_c) & ~tc_clr_mask_c;
      if (ins_ok_cluster) begin
        last_steered_cls_q <= fab_cluster_eff[0];
      end
      clu1_active_q      <= clu1_active;
      fab_reconfig_inc_q <= clu_own_publish;
      if (fab_reconfig_inc_q) begin
        fab_reconfig_ctr_q <= fab_reconfig_ctr_q + 32'd1;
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

  // Clock-only unreset payload array guarded by reset tag_cluster_valid_q
  // (eliminates DSP_ENTRIES reset write ports; slang-tidy compliant).
  always_ff @(posedge clk) begin : tag_cluster_pay_ff
    for (int unsigned t = 0; t < DSP_ENTRIES; t++) begin
      if (tc_set_mask_c[t]) begin
        tag_cluster_q[t] <= tc_pay_wdata_c[t];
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
  assign o_fab_reconfig_ctr = fab_reconfig_ctr_q;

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
  assign head_is_shared_c = (head_meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                            (head_meta.class_ == mosaic_uop_pkg::UOP_FP);
`ifndef MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER
  assign co_steer_match_c = (DSP_CLUSTERS >= 2) && fast_disp_en_i &&
                            (fab_sched_mode == 2'd0) && !fab_dyn && !lt_steer_en_i &&
                            !head_is_shared_c && !head.sys && !head.vec &&
                            ((head_meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
                             (head_meta.class_ == mosaic_uop_pkg::UOP_BRANCH)) &&
                            prev_dst_valid_q &&
                            !((prev_dst_cluster_q == DSP_CLS_W'(1)) && clu1_blocked) &&
                            ((!head.s1_x0 && !head.s1_const &&
                              (head.s1_tag == prev_dst_tag_q) && (head.s1_gen == prev_dst_gen_q)) ||
                             (!head.s2_x0 && !head.s2_const &&
                              (head.s2_tag == prev_dst_tag_q) && (head.s2_gen == prev_dst_gen_q)));

  assign loc_steer_match_c = (DSP_CLUSTERS >= 3) && fast_disp_en_i &&
                             (fab_sched_mode == 2'd0) && !fab_dyn && !lt_steer_en_i &&
                             !head_is_shared_c && !head.sys && !head.vec &&
                             ((head_meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
                              (head_meta.class_ == mosaic_uop_pkg::UOP_BRANCH)) &&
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
  // Wave 21: Stage D0 pops q_mem via d0_pop_n into d1_buf_q (decoupled from D1
  // steering/routing/ready); Stage D1 pops d1_buf_q via pop_n / d1_pop_n_c.
  assign pop_n      = DSP_CNT_W'(head_fire) + DSP_CNT_W'(head1_fire) + hx_pop_n;
  assign d1_pop_n_c = DSP_D1_CNT_W'(head_fire) + DSP_D1_CNT_W'(head1_fire) + DSP_D1_CNT_W'(hx_pop_n);
  assign d0_pop_n   = DSP_CNT_W'(d0_push_n_c);
  assign q_cnt_next = q_cnt - d0_pop_n + DSP_CNT_W'(accepted_count);

  // Wave 13B-3: Compact 8-entry shared constant table (replaces PRF_N x 64b
  // tag_const_val_q/tag_const_gen_q). Shared rs1 CAM serves both g_const_prod
  // (cchain) and g_entry; g_entry stores only 3-bit indices (0 64b reads).
  // Pinned slots referenced by live q_mem entries cannot be overwritten until
  // drained; bulk tag/gen/val arrays live in a clock-only unreset always_ff.
  for (genvar k = 0; k < LANES; k++) begin : g_const_cam
    always_comb begin
      rs1_tab_hit_c[k] = 1'b0;
      rs1_tab_idx_c[k] = {DSP_CONST_W{1'b0}};
      rs2_tab_hit_c[k] = 1'b0;
      rs2_tab_idx_c[k] = {DSP_CONST_W{1'b0}};
      for (int unsigned s = 0; s < DSP_CONST_N; s++) begin
        if (const_v_q[s] && (const_tag_q[s] == rs_tag[3*k]) &&
            (const_gen_q[s] == rs_gen[3*k])) begin
          rs1_tab_hit_c[k] = 1'b1;
          rs1_tab_idx_c[k] = DSP_CONST_W'(s);
        end
        if (const_v_q[s] && (const_tag_q[s] == rs_tag[3*k+1]) &&
            (const_gen_q[s] == rs_gen[3*k+1])) begin
          rs2_tab_hit_c[k] = 1'b1;
          rs2_tab_idx_c[k] = DSP_CONST_W'(s);
        end
      end
    end
  end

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
      // Constant-chain propagation through c.mv / addi / addiw whose rs1 hits const_tab.
      is_cchain_c = base_alu_c && !dec_ctl[k].is_auipc &&
                    dec_ctl[k].uses_rs1 && (dec_ctl[k].rs1 != 5'd0) &&
                    !rs_bypass[3*k] && !rs_is_x0[3*k] && !rs_is_fp[3*k] &&
                    rs1_tab_hit_c[k] &&
                    ((dec_ctl[k].alu_op == mosaic_pkg::ALU_ADD) ||
                     (dec_ctl[k].alu_op == mosaic_pkg::ALU_ADDW));
      cc_sum_v          = dsp_add64_fast(const_val_q[rs1_tab_idx_c[k]], dec_ctl[k].imm);
      const_prod_v[k]   = is_lui_c || is_auipc_c || is_imm0_c || is_cchain_c;
      const_prod_val[k] = is_auipc_c  ? dsp_add64_fast(dec_pc[k], dec_ctl[k].imm)
                        : is_cchain_c ? ((dec_ctl[k].alu_op == mosaic_pkg::ALU_ADDW)
                                         ? {{32{cc_sum_v[31]}}, cc_sum_v[31:0]} : cc_sum_v)
                        : dec_ctl[k].imm;
    end
  end

  // Capture ready c.mv / addi / addiw values at Stage D1 dispatch (head & head1)
  // directly from registered d1_s1_rdy_q/d1_s1_val_q into 1-cycle staging FFs
  // (mv_cap0/1_*_q), completely severing wakeup/PRF/steering from const_tab!
  logic                 h0_mv_cap_c, h1_mv_cap_c;
  logic [DSP_XLEN-1:0]  h0_mv_val_c, h1_mv_val_c;
  logic                 mv_cap0_v_q, mv_cap1_v_q;
  logic [DSP_TAG_W-1:0] mv_cap0_tag_q, mv_cap1_tag_q;
  logic [DSP_IGEN_W-1:0] mv_cap0_gen_q, mv_cap1_gen_q;
  logic [DSP_XLEN-1:0]  mv_cap0_val_q, mv_cap1_val_q;
  always_comb begin
    logic [DSP_XLEN-1:0] s0_v, s1_v, sum0_v, sum1_v;
    h0_mv_cap_c = fast_disp_en_i && ins_ok_cluster && head.mv_cap_ok &&
                  !head.dst_x0 && (head.dst_tag != {DSP_TAG_W{1'b0}}) &&
                  d1_s1_rdy_q[d1_head_h0_q];
    s0_v        = d1_s1_val_q[d1_head_h0_q];
    sum0_v      = dsp_add64_fast(s0_v, head_imm);
    h0_mv_val_c = (head_meta.alu_op == mosaic_pkg::ALU_ADDW) ? {{32{sum0_v[31]}}, sum0_v[31:0]} : sum0_v;

    h1_mv_cap_c = fast_disp_en_i && head1_fire && head1.mv_cap_ok &&
                  !head1.dst_x0 && (head1.dst_tag != {DSP_TAG_W{1'b0}}) &&
                  d1_s1_rdy_q[d1_head_h1_q];
    s1_v        = d1_s1_val_q[d1_head_h1_q];
    sum1_v      = dsp_add64_fast(s1_v, head1_imm);
    h1_mv_val_c = (head1_meta.alu_op == mosaic_pkg::ALU_ADDW) ? {{32{sum1_v[31]}}, sum1_v[31:0]} : sum1_v;
  end

  always_ff @(posedge clk) begin : mv_cap_ctl_ff
    if (rst || recovering || pflush_valid_i) begin
      mv_cap0_v_q <= 1'b0;
      mv_cap1_v_q <= 1'b0;
    end else begin
      mv_cap0_v_q <= h0_mv_cap_c && head_fire;
      mv_cap1_v_q <= h1_mv_cap_c;
    end
  end

  always_ff @(posedge clk) begin : mv_cap_pay_ff
    if (!recovering && !pflush_valid_i) begin
      if (h0_mv_cap_c && head_fire) begin
        mv_cap0_tag_q <= head.dst_tag;
        mv_cap0_gen_q <= head.dst_gen;
        mv_cap0_val_q <= h0_mv_val_c;
      end
      if (h1_mv_cap_c) begin
        mv_cap1_tag_q <= head1.dst_tag;
        mv_cap1_gen_q <= head1.dst_gen;
        mv_cap1_val_q <= h1_mv_val_c;
      end
    end
  end

  // Constant table pin mask, tag invalidation, and parallel O(log N) slot allocator
  // (up to DSP_CONST_WR_N disjoint writes/cycle via Kogge-Stone prefix sums).
  localparam int unsigned DSP_CONST2_N    = 2 * DSP_CONST_N;
  localparam int unsigned DSP_CONST2_LVLS = $clog2(DSP_CONST2_N);
  localparam int unsigned DSP_CONST_WREQ  = LANES + 2;
  localparam int unsigned DSP_WREQ_POW2   = (DSP_CONST_WREQ <= 4) ? 4
                                          : ((DSP_CONST_WREQ <= 8) ? 8 : 16);
  localparam int unsigned DSP_WREQ_LVLS   = $clog2(DSP_WREQ_POW2);

  always_comb begin : const_tab_alloc_comb
    logic [DSP_CONST_N-1:0]     pin_v, free_inv_v, evict_v;
    logic [DSP_CONST2_N-1:0]    cand16_v;
    logic [4:0]                 c_ps   [0:DSP_CONST2_N-1];
    logic [4:0]                 c_nxt  [0:DSP_CONST2_N-1];
    logic [4:0]                 c_rank [0:DSP_CONST2_N-1];
    logic [DSP_CONST_WR_N-1:0]  slot_avail_v, rank_req_v, rank_we_v;
    logic [DSP_CONST_W-1:0]     slot_pick_v [0:DSP_CONST_WR_N-1];
    logic [DSP_TAG_W-1:0]       rank_tag_v  [0:DSP_CONST_WR_N-1];
    logic [DSP_IGEN_W-1:0]      rank_gen_v  [0:DSP_CONST_WR_N-1];
    logic [DSP_XLEN-1:0]        rank_val_v  [0:DSP_CONST_WR_N-1];
    logic [DSP_CONST_WREQ-1:0]  wreq_v;
    logic [4:0]                 w_ps   [0:DSP_WREQ_POW2-1];
    logic [4:0]                 w_nxt  [0:DSP_WREQ_POW2-1];
    logic [4:0]                 w_rank [0:DSP_CONST_WREQ-1];
    logic                       h0_in_tab_v, h1_in_tab_v, h0_reused_v, h1_reused_v;
    logic                       h0_eff_v, h1_eff_v;
    logic [DSP_CONST_W:0]       wr_cnt_v;
    logic [DSP_CONST_W-1:0]     s_rot;

    pin_v           = '0;
    free_inv_v      = '0;
    evict_v         = '0;
    cand16_v        = '0;
    slot_avail_v    = '0;
    rank_req_v      = '0;
    rank_we_v       = '0;
    wreq_v          = '0;
    const_inv_c     = '0;
    const_slot_we_c = '0;
    wr_cnt_v        = '0;
    h0_in_tab_v     = 1'b0;
    h1_in_tab_v     = 1'b0;
    h0_reused_v     = 1'b0;
    h1_reused_v     = 1'b0;
    s_rot           = '0;
    for (int unsigned i = 0; i < DSP_CONST2_N; i++) begin
      c_ps[i]   = 5'd0;
      c_nxt[i]  = 5'd0;
      c_rank[i] = 5'd0;
    end
    for (int unsigned i = 0; i < DSP_WREQ_POW2; i++) begin
      w_ps[i]  = 5'd0;
      w_nxt[i] = 5'd0;
    end
    for (int unsigned w = 0; w < DSP_CONST_WREQ; w++) begin
      w_rank[w] = 5'd0;
    end
    for (int unsigned r = 0; r < DSP_CONST_WR_N; r++) begin
      slot_pick_v[r] = '0;
      rank_tag_v[r]  = '0;
      rank_gen_v[r]  = '0;
      rank_val_v[r]  = '0;
    end
    for (int unsigned s = 0; s < DSP_CONST_N; s++) begin
      const_slot_tag_c[s] = '0;
      const_slot_gen_c[s] = '0;
      const_slot_val_c[s] = '0;
    end

    // 1. Pin every slot currently referenced by live stationary q_mem entries.
    for (int unsigned i = 0; i < DSP_DEPTH; i++) begin
      if (q_slot_v_q[i]) begin
        if (q_mem[i].s1_const && (q_mem[i].s1_csrc == C1SRC_TAB)) begin
          pin_v[q_mem[i].s1_cidx] = 1'b1;
        end
        if (q_mem[i].s2_const && (q_mem[i].s2_csrc == C2SRC_TAB)) begin
          pin_v[q_mem[i].s2_cidx] = 1'b1;
        end
      end
    end
    // Also protect slots hit by this cycle's offered allocation lanes.
    for (int unsigned k = 0; k < LANES; k++) begin
      if (alloc_req[k]) begin
        if (rs1_tab_hit_c[k]) pin_v[rs1_tab_idx_c[k]] = 1'b1;
        if (rs2_tab_hit_c[k]) pin_v[rs2_tab_idx_c[k]] = 1'b1;
      end
    end

    // 2. Deduplicate staged mv_cap_*_q against already-cached (tag, gen) and same-cycle alloc tag reuse.
    for (int unsigned s = 0; s < DSP_CONST_N; s++) begin
      if (const_v_q[s] && (const_tag_q[s] == mv_cap0_tag_q) && (const_gen_q[s] == mv_cap0_gen_q)) begin
        h0_in_tab_v = 1'b1;
      end
      if (const_v_q[s] && (const_tag_q[s] == mv_cap1_tag_q) && (const_gen_q[s] == mv_cap1_gen_q)) begin
        h1_in_tab_v = 1'b1;
      end
    end
    for (int unsigned k = 0; k < LANES; k++) begin
      if (alloc_ok[k]) begin
        if (!alloc_is_x0[k] && (alloc_new_tag[k] == mv_cap0_tag_q))  h0_reused_v = 1'b1;
        if (!alloc_is_x0[k] && (alloc_new_tag[k] == mv_cap1_tag_q))  h1_reused_v = 1'b1;
        if (dec_ctl[k].is_fused && dec_ctl[k].fus_dst2_v) begin
          if (alloc_dst2_tag_i[k] == mv_cap0_tag_q)  h0_reused_v = 1'b1;
          if (alloc_dst2_tag_i[k] == mv_cap1_tag_q)  h1_reused_v = 1'b1;
        end
      end
    end
    h0_eff_v = mv_cap0_v_q && !h0_in_tab_v && !h0_reused_v;
    h1_eff_v = mv_cap1_v_q && !h1_in_tab_v && !h1_reused_v &&
               !(mv_cap0_v_q && (mv_cap1_tag_q == mv_cap0_tag_q));

    // 3. Invalidate any existing slot whose physical tag is re-allocated this cycle.
    //    (mv_cap destinations are still in-flight head/head1 tags whose old gens
    //     were already invalidated at allocation time, breaking head->alloc paths.)
    for (int unsigned s = 0; s < DSP_CONST_N; s++) begin
      if (const_v_q[s]) begin
        for (int unsigned k = 0; k < LANES; k++) begin
          if (alloc_ok[k]) begin
            if (!alloc_is_x0[k] && (alloc_new_tag[k] != {DSP_TAG_W{1'b0}}) &&
                (const_tag_q[s] == alloc_new_tag[k])) begin
              const_inv_c[s] = 1'b1;
            end
            if (dec_ctl[k].is_fused && dec_ctl[k].fus_dst2_v &&
                (alloc_dst2_tag_i[k] != {DSP_TAG_W{1'b0}}) &&
                (const_tag_q[s] == alloc_dst2_tag_i[k])) begin
              const_inv_c[s] = 1'b1;
            end
          end
        end
      end
    end

    // 4. Parallel O(log 2N) candidate slot selection: Tier A (invalid/invalidated
    //    & unpinned) in round-robin order, followed by disjoint Tier B (evictable
    //    & unpinned) in round-robin order.
    free_inv_v = (~const_v_q | const_inv_c) & ~pin_v;
    evict_v    = (const_v_q & ~const_inv_c) & ~pin_v;
    for (int unsigned off = 0; off < DSP_CONST_N; off++) begin
      s_rot                       = const_ptr_q + DSP_CONST_W'(off);
      cand16_v[off]               = free_inv_v[s_rot];
      cand16_v[DSP_CONST_N + off] = evict_v[s_rot];
    end
    for (int unsigned i = 0; i < DSP_CONST2_N; i++) begin
      c_ps[i] = {4'd0, cand16_v[i]};
    end
    for (int unsigned lvl = 0; lvl < DSP_CONST2_LVLS; lvl++) begin
      for (int unsigned i = 0; i < DSP_CONST2_N; i++) begin
        c_nxt[i] = c_ps[i];
        if (i >= (32'd1 << lvl)) begin
          c_nxt[i] = c_ps[i] + c_ps[i - (32'd1 << lvl)];
        end
      end
      for (int unsigned i = 0; i < DSP_CONST2_N; i++) c_ps[i] = c_nxt[i];
    end
    for (int unsigned i = 0; i < DSP_CONST2_N; i++) begin
      c_rank[i] = (i == 0) ? 5'd0 : c_ps[i - 1];
    end
    for (int unsigned r = 0; r < DSP_CONST_WR_N; r++) begin
      for (int unsigned i = 0; i < DSP_CONST2_N; i++) begin
        if (cand16_v[i] && (c_rank[i] == 5'(r))) begin
          slot_avail_v[r] = 1'b1;
          slot_pick_v[r]  = slot_pick_v[r] | (const_ptr_q + DSP_CONST_W'(i & (DSP_CONST_N - 1)));
        end
      end
    end

    // 5. Parallel O(log(LANES+2)) writer ranking (alloc lanes first, then h0/h1 mv_cap).
    for (int unsigned k = 0; k < LANES; k++) begin
      wreq_v[k] = alloc_ok[k] && const_prod_v[k] && !alloc_is_x0[k] &&
                  (alloc_new_tag[k] != {DSP_TAG_W{1'b0}});
    end
    wreq_v[LANES]     = h0_eff_v;
    wreq_v[LANES + 1] = h1_eff_v;
    for (int unsigned w = 0; w < DSP_CONST_WREQ; w++) begin
      w_ps[w] = {4'd0, wreq_v[w]};
    end
    for (int unsigned lvl = 0; lvl < DSP_WREQ_LVLS; lvl++) begin
      for (int unsigned i = 0; i < DSP_WREQ_POW2; i++) begin
        w_nxt[i] = w_ps[i];
        if (i >= (32'd1 << lvl)) begin
          w_nxt[i] = w_ps[i] + w_ps[i - (32'd1 << lvl)];
        end
      end
      for (int unsigned i = 0; i < DSP_WREQ_POW2; i++) w_ps[i] = w_nxt[i];
    end
    for (int unsigned w = 0; w < DSP_CONST_WREQ; w++) begin
      w_rank[w] = (w == 0) ? 5'd0 : w_ps[w - 1];
    end

    // 6. Compress winning writers onto DSP_CONST_WR_N write ports and map to table slots.
    for (int unsigned r = 0; r < DSP_CONST_WR_N; r++) begin
      for (int unsigned k = 0; k < LANES; k++) begin
        if (wreq_v[k] && (w_rank[k] == 5'(r))) begin
          rank_req_v[r] = 1'b1;
          rank_tag_v[r] = rank_tag_v[r] | alloc_new_tag[k];
          rank_gen_v[r] = rank_gen_v[r] | alloc_new_gen[k];
          rank_val_v[r] = rank_val_v[r] | const_prod_val[k];
        end
      end
      if (wreq_v[LANES] && (w_rank[LANES] == 5'(r))) begin
        rank_req_v[r] = 1'b1;
        rank_tag_v[r] = rank_tag_v[r] | mv_cap0_tag_q;
        rank_gen_v[r] = rank_gen_v[r] | mv_cap0_gen_q;
        rank_val_v[r] = rank_val_v[r] | mv_cap0_val_q;
      end
      if (wreq_v[LANES + 1] && (w_rank[LANES + 1] == 5'(r))) begin
        rank_req_v[r] = 1'b1;
        rank_tag_v[r] = rank_tag_v[r] | mv_cap1_tag_q;
        rank_gen_v[r] = rank_gen_v[r] | mv_cap1_gen_q;
        rank_val_v[r] = rank_val_v[r] | mv_cap1_val_q;
      end
      rank_we_v[r] = rank_req_v[r] && slot_avail_v[r];
    end

    for (int unsigned s = 0; s < DSP_CONST_N; s++) begin
      for (int unsigned r = 0; r < DSP_CONST_WR_N; r++) begin
        if (rank_we_v[r] && (slot_pick_v[r] == DSP_CONST_W'(s))) begin
          const_slot_we_c[s]  = 1'b1;
          const_slot_tag_c[s] = const_slot_tag_c[s] | rank_tag_v[r];
          const_slot_gen_c[s] = const_slot_gen_c[s] | rank_gen_v[r];
          const_slot_val_c[s] = const_slot_val_c[s] | rank_val_v[r];
        end
      end
    end
    for (int unsigned r = 0; r < DSP_CONST_WR_N; r++) begin
      wr_cnt_v = wr_cnt_v + (DSP_CONST_W+1)'(rank_we_v[r]);
    end
    const_wr_cnt_c = wr_cnt_v;
  end

  always_ff @(posedge clk) begin : const_tab_ctl_ff
    if (rst || recovering || pflush_valid_i) begin
      const_v_q   <= '0;
      const_ptr_q <= '0;
    end else begin
      for (int unsigned s = 0; s < DSP_CONST_N; s++) begin
        if (const_slot_we_c[s]) begin
          const_v_q[s] <= 1'b1;
        end else if (const_inv_c[s]) begin
          const_v_q[s] <= 1'b0;
        end
      end
      if (const_wr_cnt_c != '0) begin
        const_ptr_q <= const_ptr_q + const_wr_cnt_c[DSP_CONST_W-1:0];
      end
    end
  end

  always_ff @(posedge clk) begin : const_tab_pay_ff
    if (!recovering && !pflush_valid_i) begin
      for (int unsigned s = 0; s < DSP_CONST_N; s++) begin
        if (const_slot_we_c[s]) begin
          const_tag_q[s] <= const_slot_tag_c[s];
          const_gen_q[s] <= const_slot_gen_c[s];
          const_val_q[s] <= const_slot_val_c[s];
        end
      end
    end
  end

  for (genvar k = 0; k < LANES; k++) begin : g_entry
    always_comb begin
      logic                   c1_hit_v, c2_hit_v, fold_ok_v;
      logic [DSP_CONST_W-1:0] c1_idx_v, c2_idx_v;
      logic                   is_sys_v, is_vec_v, is_auipc_ld_v;
      disp_scalar_pay_t       sc_pay_v;
      disp_sys_pay_t          sys_pay_v;
      disp_vec_pay_t          vec_pay_v;

      fold_ok_v = fast_disp_en_i && dec_ctl[k].valid &&
                  !dec_ctl[k].is_system && !dec_ctl[k].is_miscmem && !dec_ctl[k].is_vec;
      c1_hit_v  = 1'b0;
      c1_idx_v  = '0;
      c2_hit_v  = 1'b0;
      c2_idx_v  = '0;
      // Wave 21: Read purely registered const_tab CAM (rs*_tab_hit_c); intra-bundle
      // constant producers still write const_tab at posedge for next cycle, severing
      // the 90-gate const_tab_alloc_comb -> g_entry -> q_mem_pay_ff combinational chain.
      if (fold_ok_v && dec_ctl[k].uses_rs1 && !dec_ctl[k].is_auipc &&
          !init_fold[3*k] && !rs_is_x0[3*k] && !rs_is_fp[3*k] &&
          !rs_bypass[3*k] && rs1_tab_hit_c[k]) begin
        c1_hit_v = 1'b1;
        c1_idx_v = rs1_tab_idx_c[k];
      end
      if (fold_ok_v && dec_ctl[k].uses_rs2 &&
          !init_fold[3*k+1] && !rs_is_x0[3*k+1] && !rs_is_fp[3*k+1] &&
          !rs_bypass[3*k+1] && rs2_tab_hit_c[k]) begin
        c2_hit_v = 1'b1;
        c2_idx_v = rs2_tab_idx_c[k];
      end

      is_sys_v      = dec_ctl[k].is_system || dec_ctl[k].is_miscmem || !dec_ctl[k].valid;
      is_vec_v      = dec_ctl[k].is_vec;
      is_auipc_ld_v = dec_ctl[k].is_auipc && (dec_ctl[k].mem_kind == mosaic_pkg::MEM_LOAD);

      e_new[k] = '0;
      e_new[k].id_hi     = {rob_alloc_index[k], rob_alloc_gen[k]};
      e_new[k].age       = alloc_ctr[15:0] + 16'(k);
      e_new[k].pc        = new_meta[k].pc;
      e_new[k].cluster   = target_cluster[k];
      e_new[k].sys       = is_sys_v;
      e_new[k].vec       = is_vec_v;
      e_new[k].dst_tag   = alloc_is_x0[k] ? '0 : alloc_new_tag[k];
      e_new[k].dst_gen   = alloc_new_gen[k];
      e_new[k].dst_x0    = alloc_is_x0[k];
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
      e_new[k].s1_tag    = rs_is_x0[3*k] ? '0 : rs_tag[3*k];
      e_new[k].s1_gen    = rs_is_x0[3*k] ? '0 : rs_gen[3*k];
      e_new[k].s1_x0     = rs_is_x0[3*k];
      e_new[k].s1_const  = dec_ctl[k].is_auipc || init_fold[3*k] || c1_hit_v ||
                           (dec_ctl[k].is_system && dec_ctl[k].csr_imm_form);
      if (dec_ctl[k].is_system && dec_ctl[k].csr_imm_form) begin
        e_new[k].s1_csrc = C1SRC_SPECIAL;
        e_new[k].s1_cidx = '0;
      end else if (init_fold[3*k]) begin
        e_new[k].s1_csrc = C1SRC_ZERO;
        e_new[k].s1_cidx = '0;
      end else if (c1_hit_v) begin
        e_new[k].s1_csrc = C1SRC_TAB;
        e_new[k].s1_cidx = c1_idx_v;
      end else if (is_auipc_ld_v) begin
        e_new[k].s1_csrc = C1SRC_SPECIAL;
        e_new[k].s1_cidx = '0;
      end else if (dec_ctl[k].is_auipc) begin
        e_new[k].s1_csrc = C1SRC_PC;
        e_new[k].s1_cidx = '0;
      end else begin
        e_new[k].s1_csrc = C1SRC_ZERO;
        e_new[k].s1_cidx = '0;
      end

      e_new[k].s2_tag    = rs_is_x0[3*k+1] ? '0 : rs_tag[3*k+1];
      e_new[k].s2_gen    = rs_is_x0[3*k+1] ? '0 : rs_gen[3*k+1];
      e_new[k].s2_x0     = rs_is_x0[3*k+1];
      e_new[k].s2_const  = !dec_ctl[k].uses_rs2 || init_fold[3*k+1] || c2_hit_v;
      if (c2_hit_v) begin
        e_new[k].s2_csrc = C2SRC_TAB;
        e_new[k].s2_cidx = c2_idx_v;
      end else if (is_sys_v || is_vec_v || init_fold[3*k+1] ||
                   (dec_ctl[k].is_fused &&
                    ((dec_ctl[k].fus_kind == 5'd9)  || (dec_ctl[k].fus_kind == 5'd12) ||
                     (dec_ctl[k].fus_kind == 5'd13) || (dec_ctl[k].fus_kind == 5'd17) ||
                     (dec_ctl[k].fus_kind == 5'd19)))) begin
        e_new[k].s2_csrc = C2SRC_ZERO;
        e_new[k].s2_cidx = '0;
      end else if (dec_ctl[k].is_fused &&
                   ((dec_ctl[k].fus_kind == 5'd5) || (dec_ctl[k].fus_kind == 5'd11))) begin
        e_new[k].s2_csrc = C2SRC_AUX12;
        e_new[k].s2_cidx = '0;
      end else begin
        e_new[k].s2_csrc = C2SRC_IMM;
        e_new[k].s2_cidx = '0;
      end

      e_new[k].s3_tag    = rs_is_x0[3*k+2] ? '0 : rs_tag[3*k+2];
      e_new[k].s3_gen    = rs_is_x0[3*k+2] ? '0 : rs_gen[3*k+2];
      e_new[k].s3_x0     = rs_is_x0[3*k+2];
      e_new[k].s3_const  = !dec_ctl[k].uses_rs3 || init_fold[3*k+2];

      // Pack overlaid payload (vec vs sys vs scalar).
      sc_pay_v  = '0;
      sys_pay_v = '0;
      vec_pay_v = '0;

      sc_pay_v.imm              = dec_ctl[k].imm;
      sc_pay_v.uses_rs3         = new_meta[k].uses_rs3;
      sc_pay_v.class_           = new_meta[k].class_;
      sc_pay_v.insn_len         = new_meta[k].insn_len;
      sc_pay_v.alu_op           = new_meta[k].alu_op;
      sc_pay_v.br_funct         = new_meta[k].br_funct;
      sc_pay_v.is_jal           = new_meta[k].is_jal;
      sc_pay_v.is_jalr          = new_meta[k].is_jalr;
      sc_pay_v.writes_link      = new_meta[k].writes_link;
      sc_pay_v.fp_dst_fp        = new_meta[k].fp_dst_fp;
      if (new_meta[k].class_ == mosaic_uop_pkg::UOP_MULDIV) begin
        sc_pay_v.class_aux = {10'd0, new_meta[k].md_op, new_meta[k].md_w};
      end else if (new_meta[k].class_ == mosaic_uop_pkg::UOP_FP) begin
        sc_pay_v.class_aux = {new_meta[k].fp_op, new_meta[k].fp_fmt, new_meta[k].fp_rm,
                              new_meta[k].fp_src1_fp, new_meta[k].fp_src2_fp,
                              new_meta[k].fp_iw, new_meta[k].fp_is};
      end else if ((new_meta[k].class_ == mosaic_uop_pkg::UOP_LOAD) ||
                   (new_meta[k].class_ == mosaic_uop_pkg::UOP_STORE)) begin
        sc_pay_v.class_aux = {1'b0, new_meta[k].mem_size, new_meta[k].mem_signed,
                              new_meta[k].is_amo, new_meta[k].amo_op,
                              new_meta[k].amo_aq, new_meta[k].amo_rl,
                              new_meta[k].is_lr, new_meta[k].is_sc};
      end
      sc_pay_v.is_fused         = new_meta[k].is_fused;
      sc_pay_v.fus_cmpbr        = new_meta[k].fus_cmpbr;
      sc_pay_v.fus_cmp_swap     = new_meta[k].fus_cmp_swap;
      sc_pay_v.fus_cmp_free     = new_meta[k].fus_cmp_free;
      sc_pay_v.fus_indep_br     = new_meta[k].fus_indep_br;
      sc_pay_v.fus_alu_j        = new_meta[k].fus_alu_j;
      sc_pay_v.fus_shamt        = new_meta[k].fus_shamt;
      sc_pay_v.fus_sh_uw        = new_meta[k].fus_sh_uw;
      sc_pay_v.fus_st_uses_s3   = new_meta[k].fus_st_uses_s3;
      sc_pay_v.fus_st_wb        = new_meta[k].fus_st_wb;
      sc_pay_v.fus_addi_st      = new_meta[k].fus_addi_st;
      sc_pay_v.fus_ld_br        = new_meta[k].fus_ld_br;
      sc_pay_v.fus_st_alu_data  = new_meta[k].fus_st_alu_data;
      sc_pay_v.fus_st_post_alu  = new_meta[k].fus_st_post_alu;
      sc_pay_v.fus_st_br        = new_meta[k].fus_st_br;
      sc_pay_v.fus_br_s1_sel    = new_meta[k].fus_br_s1_sel;
      sc_pay_v.fus_br_s2_sel    = new_meta[k].fus_br_s2_sel;
      sc_pay_v.fus_aux_imm12    = new_meta[k].fus_aux_imm12;
      sc_pay_v.fus_dst2_v       = new_meta[k].fus_dst2_v;
      sc_pay_v.fus_dst2_tag     = new_meta[k].fus_dst2_tag;
      sc_pay_v.fus_dst2_gen     = new_meta[k].fus_dst2_gen[DSP_IGEN_W-1:0];
      sc_pay_v.fus_ld_aux_wb    = new_meta[k].fus_ld_aux_wb;
      sc_pay_v.fus_ld_post_alu  = new_meta[k].fus_ld_post_alu;
      sc_pay_v.fus_mac          = new_meta[k].fus_mac;
      sc_pay_v.fus_mac_addw     = new_meta[k].fus_mac_addw;
      sc_pay_v.fus_alu2         = new_meta[k].fus_alu2;
      sc_pay_v.fus_alu1_use_imm = new_meta[k].fus_alu1_use_imm;
      sc_pay_v.fus_alu2_or_auipc = is_auipc_ld_v
                                   ? {4'd0, dec_ctl[k].fus_aux_imm}
                                   : {new_meta[k].fus_alu2_op, new_meta[k].fus_alu2_s1_sel,
                                      new_meta[k].fus_alu2_s2_sel, new_meta[k].fus_alu2_dep_s1,
                                      new_meta[k].fus_alu2_dep_s2, new_meta[k].fus_alu2_imm12};

      sys_pay_v.csr_addr        = dec_ctl[k].csr_addr;
      sys_pay_v.csr_op          = dec_ctl[k].csr_op;
      sys_pay_v.csr_reads       = dec_ctl[k].csr_reads;
      sys_pay_v.csr_writes      = dec_ctl[k].csr_writes;
      sys_pay_v.ecall           = dec_ctl[k].is_ecall;
      sys_pay_v.ebreak          = dec_ctl[k].is_ebreak;
      sys_pay_v.mret            = dec_ctl[k].is_mret;
      sys_pay_v.sret            = dec_ctl[k].is_sret;
      sys_pay_v.wfi             = dec_ctl[k].is_wfi;
      sys_pay_v.fetch_fault     = dec_ctl[k].is_fetch_fault || !dec_ctl[k].valid;
      sys_pay_v.fetch_cause     = dec_ctl[k].fetch_fault_cause;
      sys_pay_v.fence           = dec_ctl[k].is_miscmem && !dec_ctl[k].is_fence_i;
      sys_pay_v.fence_i         = dec_ctl[k].is_fence_i;
      sys_pay_v.sfence_vma      = dec_ctl[k].is_sfence_vma;
      sys_pay_v.sfence_has_va   = dec_ctl[k].sfence_has_va;
      sys_pay_v.sfence_has_asid = dec_ctl[k].sfence_has_asid;
      sys_pay_v.sinval_vma      = dec_ctl[k].is_sinval_vma;
      sys_pay_v.sfence_w_inval  = dec_ctl[k].is_sfence_w_inval;
      sys_pay_v.sfence_inval_ir = dec_ctl[k].is_sfence_inval_ir;
      sys_pay_v.hfence_vvma     = dec_ctl[k].is_hfence_vvma;
      sys_pay_v.hfence_gvma     = dec_ctl[k].is_hfence_gvma;
      sys_pay_v.zimm            = dec_ctl[k].rs1;

      vec_pay_v.op_class        = dec_ctl[k].vec_class;
      vec_pay_v.kind            = dec_ctl[k].vec_kind;
      vec_pay_v.vset_kind       = dec_ctl[k].vec_vset_kind;
      vec_pay_v.vset_uimm       = dec_ctl[k].vec_vset_uimm;
      vec_pay_v.vtypei          = dec_ctl[k].vec_vtypei;
      vec_pay_v.vd              = dec_ctl[k].vec_vd;
      vec_pay_v.vs1             = dec_ctl[k].vec_vs1;
      vec_pay_v.vs2             = dec_ctl[k].vec_vs2;
      vec_pay_v.family          = dec_ctl[k].vec_family;
      vec_pay_v.op              = dec_ctl[k].vec_op;
      vec_pay_v.form            = dec_ctl[k].vec_form;
      vec_pay_v.lsu_mode        = dec_ctl[k].vec_lsu_mode;
      vec_pay_v.idx_sew         = dec_ctl[k].vec_idx_sew;
      vec_pay_v.eew_sew         = dec_ctl[k].vec_eew_sew;
      vec_pay_v.nf              = dec_ctl[k].vec_nf;
      vec_pay_v.mask_en         = dec_ctl[k].vec_mask_en;
      vec_pay_v.lsu_we          = dec_ctl[k].vec_lsu_we;
      vec_pay_v.lsu_ordered     = dec_ctl[k].vec_lsu_ordered;
      vec_pay_v.lsu_fof         = dec_ctl[k].vec_lsu_fof;
      vec_pay_v.imm7            = dec_ctl[k].vec_imm[6:0];

      if (is_vec_v) begin
        e_new[k].pay = {{(DSP_PAY_W - DSP_VEC_PAY_W){1'b0}}, vec_pay_v};
      end else if (is_sys_v) begin
        e_new[k].pay = {{(DSP_PAY_W - DSP_SYS_PAY_W){1'b0}}, sys_pay_v};
      end else begin
        e_new[k].pay = sc_pay_v;
      end
    end
  end

  localparam int unsigned DSP_DEPTH_POW2 = (DSP_DEPTH <= 1) ? 1 : (1 << $clog2(DSP_DEPTH));
  localparam int unsigned DSP_DEPTH_LVLS = (DSP_DEPTH_POW2 <= 1) ? 0 : $clog2(DSP_DEPTH_POW2);

  logic [DSP_CNT_W-1:0] pflush_keep_q_cnt_c;
  always_comb begin
    logic [DSP_DEPTH_POW2-1:0] kp_p;
    logic [DSP_CNT_W-1:0]      kp_pop [0:DSP_DEPTH_POW2-1];
    kp_p = '0;
    for (int unsigned i = 0; i < DSP_DEPTH_POW2; i++) kp_pop[i] = '0;
    for (int unsigned i = 0; i < DSP_DEPTH; i++) begin
      logic [DSP_RING_W-1:0] q_slot_i;
      logic [DSP_IDX_W-1:0]  q_ridx_v;
      logic [DSP_OCC_W-1:0]  q_dist_v;
      q_slot_i = q_head_q + DSP_RING_W'(i);
      q_ridx_v = q_mem[q_slot_i].id_hi[DSP_RGEN_W +: DSP_IDX_W];
      q_dist_v = (q_ridx_v >= pflush_head_i)
                 ? (DSP_OCC_W'(q_ridx_v) - DSP_OCC_W'(pflush_head_i))
                 : ((DSP_OCC_W'(DSP_ROB_N) - DSP_OCC_W'(pflush_head_i)) + DSP_OCC_W'(q_ridx_v));
      kp_p[i] = (DSP_CNT_W'(i) < q_cnt) && (q_dist_v < pflush_keep_i);
    end
    for (int unsigned lvl = 0; lvl < DSP_DEPTH_LVLS; lvl++) begin
      logic [DSP_DEPTH_POW2-1:0] kp_next;
      int unsigned stride;
      stride = 1 << lvl;
      kp_next = kp_p;
      for (int unsigned i = 0; i < DSP_DEPTH_POW2; i++) begin
        if (i >= stride) kp_next[i] = kp_p[i] & kp_p[i - stride];
      end
      kp_p = kp_next;
    end
    for (int unsigned i = 0; i < DSP_DEPTH; i++) kp_pop[i] = DSP_CNT_W'(kp_p[i]);
    for (int unsigned lvl = 0; lvl < DSP_DEPTH_LVLS; lvl++) begin
      for (int unsigned j = 0; j < (DSP_DEPTH_POW2 >> (lvl + 1)); j++) begin
        kp_pop[j] = kp_pop[2*j] + kp_pop[2*j + 1];
      end
    end
    pflush_keep_q_cnt_c = kp_pop[0];
  end

  // Wave 20B: Zero-shift stationary circular ring (q_head_q / q_tail_q / q_slot_v_q)
  // eliminates the 9-to-1 * 295b collapsing barrel shifter on q_mem[0..DSP_DEPTH-1]!
  // Wave 20B.2: Replicate low-fanout head read pointers (`q_head_h0_q`, `q_head_h1_q`,
  // `q_head_hx_q`) to remove +1/+2/+3 adders and cut head mux fanout by 4x.
  always_ff @(posedge clk) begin : q_cnt_ctl_ff
    if (rst || recovering) begin
      q_cnt       <= {DSP_CNT_W{1'b0}};
      q_head_q    <= {DSP_RING_W{1'b0}};
      q_head_h0_q <= {DSP_RING_W{1'b0}};
      q_head_h1_q <= DSP_RING_W'(1);
      for (int unsigned e = 0; e < DSP_EX_SLOT_N; e++) begin
        q_head_hx_q[e] <= DSP_RING_W'(e + 2);
      end
      q_tail_q    <= {DSP_RING_W{1'b0}};
      q_slot_v_q  <= '0;
    end else if (pflush_valid_i) begin
      q_cnt    <= pflush_keep_q_cnt_c;
      q_tail_q <= q_head_q + DSP_RING_W'(pflush_keep_q_cnt_c);
      for (int unsigned s = 0; s < DSP_DEPTH; s++) begin
        logic [DSP_RING_W-1:0] h_off;
        h_off = DSP_RING_W'(s) - q_head_q;
        q_slot_v_q[s] <= ({1'b0, h_off} < pflush_keep_q_cnt_c);
      end
    end else begin
      logic [DSP_RING_W-1:0] next_head_v;
      next_head_v = q_head_q + DSP_RING_W'(d0_pop_n);
      q_cnt       <= q_cnt_next;
      q_head_q    <= next_head_v;
      q_head_h0_q <= next_head_v;
      q_head_h1_q <= next_head_v + DSP_RING_W'(1);
      for (int unsigned e = 0; e < DSP_EX_SLOT_N; e++) begin
        q_head_hx_q[e] <= next_head_v + DSP_RING_W'(e + 2);
      end
      q_tail_q    <= q_tail_q + DSP_RING_W'(accepted_count);
      for (int unsigned s = 0; s < DSP_DEPTH; s++) begin
        logic [DSP_RING_W-1:0] h_off;
        h_off = DSP_RING_W'(s) - next_head_v;
        q_slot_v_q[s] <= ({1'b0, h_off} < q_cnt_next);
      end
    end
  end

  always_ff @(posedge clk) begin : q_mem_pay_ff
    if (!recovering && !pflush_valid_i) begin
      for (int unsigned s = 0; s < DSP_DEPTH; s++) begin
        logic [DSP_RING_W-1:0] w_off;
        w_off = DSP_RING_W'(s) - q_tail_q;
        if (LANES == 1) begin
          if ((w_off == '0) && alloc_ok[0]) q_mem[s] <= e_new[0];
        end else begin
          if ((int'(w_off) < int'(LANES)) && alloc_ok[w_off[DSP_LANE_IDX_W-1:0]]) begin
            q_mem[s] <= e_new[w_off[DSP_LANE_IDX_W-1:0]];
          end
        end
      end
    end
  end

  // --------------------------------------------------------------------------
  // Stage D0: Operand gather from q_mem -> registered d1_buf_q
  // --------------------------------------------------------------------------
  assign d0_head_valid    = (q_cnt != {DSP_CNT_W{1'b0}});
  assign d0_head          = q_mem[q_head_h0_q];
  assign d0_head_meta     = ent_meta(d0_head);
  assign d0_head_s1_cval  = ent_s1_cval(d0_head, const_val_q[d0_head.s1_cidx]);
  assign d0_head_s2_cval  = ent_s2_cval(d0_head, const_val_q[d0_head.s2_cidx]);
  assign d0_head1_valid   = (q_cnt > DSP_CNT_W'(1));
  assign d0_head1         = q_mem[q_head_h1_q];
  assign d0_head1_meta    = ent_meta(d0_head1);
  assign d0_head1_s1_cval = ent_s1_cval(d0_head1, const_val_q[d0_head1.s1_cidx]);
  assign d0_head1_s2_cval = ent_s2_cval(d0_head1, const_val_q[d0_head1.s2_cidx]);

  // --------------------------------------------------------------------------
  // Writeback wakeup bypass into Stage D0 operands (balanced O(log N) matcher)
  // Unconditionally enabled across fast_disp_en_i=0/1 so no wakeup is missed
  // across the D0 -> d1_buf_q register boundary.
  // --------------------------------------------------------------------------
  always_comb begin : head_wu_match_comb
    logic [DSP_XLEN:0] m1, m2, m3;
    logic en_base;
    en_base = d0_head_valid && !recovering;
    m1 = wu_match_fn(en_base && !d0_head.s1_x0 && !d0_head.s1_const && !operand_held_q[0],
                     d0_head.s1_tag, d0_head.s1_gen,
                     wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                     wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
    m2 = wu_match_fn(en_base && !d0_head.s2_x0 && !d0_head.s2_const && !operand_held_q[1],
                     d0_head.s2_tag, d0_head.s2_gen,
                     wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                     wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
    m3 = wu_match_fn(en_base && d0_head_meta.uses_rs3 && !d0_head.s3_x0 && !d0_head.s3_const && !operand_held_q[2],
                     d0_head.s3_tag, d0_head.s3_gen,
                     wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                     wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
    s1_wu_hit_c = m1[DSP_XLEN];
    s1_wu_val_c = m1[DSP_XLEN-1:0];
    s2_wu_hit_c = m2[DSP_XLEN];
    s2_wu_val_c = m2[DSP_XLEN-1:0];
    s3_wu_hit_c = m3[DSP_XLEN];
    s3_wu_val_c = m3[DSP_XLEN-1:0];
  end

  // --------------------------------------------------------------------------
  // Stage D0 readiness & PRF read arbitration
  // --------------------------------------------------------------------------
  assign s1_needs_read = d0_head_valid && !recovering && !pflush_valid_i && !d0_head.s1_x0 && !d0_head.s1_const &&
                         rq_written[0] && !operand_held_q[0] && !s1_wu_hit_c;
  assign s2_needs_read = d0_head_valid && !recovering && !pflush_valid_i && !d0_head.s2_x0 && !d0_head.s2_const &&
                         rq_written[1] && !operand_held_q[1] && !s2_wu_hit_c;
  assign s3_needs_read = d0_head_valid && !recovering && !pflush_valid_i && d0_head_meta.uses_rs3 &&
                         !d0_head.s3_x0 && !d0_head.s3_const &&
                         rq_written[2] && !operand_held_q[2] && !s3_wu_hit_c;

  // Per-bank 1R/2R PRF read arbitration is computed in parallel across all
  // Stage D0 issue slots (d0_head, d0_head1, d0_hx) in prf_parallel_arb_comb.

  always_comb begin
    rc_q_valid_c = 1'b0;
    rc_q_tag_c   = {DSP_TAG_W{1'b0}};
    rc_q_gen_c   = {DSP_IGEN_W{1'b0}};
    rc_q_slot_c  = 2'd0;
    if (s2_needs_read && !s2_present && !s2_present2) begin
      rc_q_valid_c = 1'b1;
      rc_q_tag_c   = d0_head.s2_tag;
      rc_q_gen_c   = d0_head.s2_gen;
      rc_q_slot_c  = 2'd2;
    end else if (s3_needs_read && !s3_present && !s3_present2) begin
      rc_q_valid_c = 1'b1;
      rc_q_tag_c   = d0_head.s3_tag;
      rc_q_gen_c   = d0_head.s3_gen;
      rc_q_slot_c  = 2'd3;
    end else if (s1_needs_read) begin
      rc_q_valid_c = 1'b1;
      rc_q_tag_c   = d0_head.s1_tag;
      rc_q_gen_c   = d0_head.s1_gen;
      rc_q_slot_c  = 2'd1;
    end
  end
  assign s2_rc_hit = s2_needs_read && !s2_present && !s2_present2 && (rc_q_slot_c == 2'd2) && rc_rd_hit_i;
  assign s3_rc_hit = s3_needs_read && !s3_present && !s3_present2 && (rc_q_slot_c == 2'd3) && rc_rd_hit_i;

  // o_head_* reflects Stage D1 head (aligned with lt_steer_en_i/lt_steer_cluster_i);
  // o_rc_q_* reflects Stage D0 head (aligned with rc_rd_hit_i/rc_rd_data_i).
  assign o_head_valid  = head_valid;
  assign o_head_pc     = head.pc;
  assign o_head_class  = head_meta.class_;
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

  always_ff @(posedge clk) begin : operand_held_ctl_ff
    if (rst || recovering || pflush_valid_i || d0_h0_ok_c) begin
      operand_held_q <= '0;
    end else begin
      if (s1_wu_hit_c || (s1_present && !s1_bad)) begin
        operand_held_q[0] <= 1'b1;
      end
      if (s2_wu_hit_c || ((s2_present || s2_present2) && !s2_bad) || s2_rc_hit) begin
        operand_held_q[1] <= 1'b1;
      end
      if (s3_wu_hit_c || ((s3_present || s3_present2) && !s3_bad) || s3_rc_hit) begin
        operand_held_q[2] <= 1'b1;
      end
    end
  end

  always_ff @(posedge clk) begin : operand_val_pay_ff
    if (!recovering && !pflush_valid_i && !d0_h0_ok_c) begin
      if (s1_wu_hit_c) begin
        operand_value_q[0] <= s1_wu_val_c;
      end else if (s1_present && !s1_bad) begin
        operand_value_q[0] <= prf_rsp_data_a[bank_of_src[0]];
      end
      if (s2_wu_hit_c) begin
        operand_value_q[1] <= s2_wu_val_c;
      end else if ((s2_present || s2_present2) && !s2_bad) begin
        operand_value_q[1] <= s2_present2
                            ? prf_rsp2_data_a[bank_of_src[1]]
                            : prf_rsp_data_a[bank_of_src[1]];
      end else if (s2_rc_hit) begin
        operand_value_q[1] <= rc_rd_data_i;
      end
      if (s3_wu_hit_c) begin
        operand_value_q[2] <= s3_wu_val_c;
      end else if ((s3_present || s3_present2) && !s3_bad) begin
        operand_value_q[2] <= s3_present2
                            ? prf_rsp2_data_a[bank_of_src[2]]
                            : prf_rsp_data_a[bank_of_src[2]];
      end else if (s3_rc_hit) begin
        operand_value_q[2] <= rc_rd_data_i;
      end
    end
  end

  assign rq_valid[0] = d0_head_valid && !d0_head.s1_x0 && !d0_head.s1_const;
  assign rq_tag[0]   = d0_head.s1_tag;
  assign rq_gen[0]   = d0_head.s1_gen;
  assign rq_valid[1] = d0_head_valid && !d0_head.s2_x0 && !d0_head.s2_const;
  assign rq_tag[1]   = d0_head.s2_tag;
  assign rq_gen[1]   = d0_head.s2_gen;
  assign rq_valid[2] = d0_head_valid && d0_head_meta.uses_rs3 && !d0_head.s3_x0 && !d0_head.s3_const;
  assign rq_tag[2]   = d0_head.s3_tag;
  assign rq_gen[2]   = d0_head.s3_gen;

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
          rqx_valid_o[0]                        = d0_head1_valid && !d0_head1.s1_x0 && !d0_head1.s1_const;
          rqx_tag_o[0*DSP_TAG_W +: DSP_TAG_W]   = d0_head1.s1_tag;
          rqx_gen_o[0*DSP_IGEN_W +: DSP_IGEN_W] = d0_head1.s1_gen;
          rqx_valid_o[1]                        = d0_head1_valid && !d0_head1.s2_x0 && !d0_head1.s2_const;
          rqx_tag_o[1*DSP_TAG_W +: DSP_TAG_W]   = d0_head1.s2_tag;
          rqx_gen_o[1*DSP_IGEN_W +: DSP_IGEN_W] = d0_head1.s2_gen;
          rqx_valid_o[2]                        = d0_head1_valid && d0_head1_meta.uses_rs3 &&
                                                  !d0_head1.s3_x0 && !d0_head1.s3_const;
          rqx_tag_o[2*DSP_TAG_W +: DSP_TAG_W]   = d0_head1.s3_tag;
          rqx_gen_o[2*DSP_IGEN_W +: DSP_IGEN_W] = d0_head1.s3_gen;
        end
        if (DSP_EXTRA_ISS > 0) begin
          for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
            if ((3 * (e + 1) + 2) < int'(EXTRA_RQ)) begin
              logic                  ev_rq_v;
              logic [DSP_RING_W-1:0] ev_slot_v;
              ev_rq_v   = (int'(q_cnt) > (e + 2));
              ev_slot_v = q_head_hx_q[e];
              rqx_valid_o[3*(e+1)+0]                          = ev_rq_v && !q_mem[ev_slot_v].s1_x0 && !q_mem[ev_slot_v].s1_const;
              rqx_tag_o[(3*(e+1)+0)*DSP_TAG_W +: DSP_TAG_W]   = q_mem[ev_slot_v].s1_tag;
              rqx_gen_o[(3*(e+1)+0)*DSP_IGEN_W +: DSP_IGEN_W] = q_mem[ev_slot_v].s1_gen;
              rqx_valid_o[3*(e+1)+1]                          = ev_rq_v && !q_mem[ev_slot_v].s2_x0 && !q_mem[ev_slot_v].s2_const;
              rqx_tag_o[(3*(e+1)+1)*DSP_TAG_W +: DSP_TAG_W]   = q_mem[ev_slot_v].s2_tag;
              rqx_gen_o[(3*(e+1)+1)*DSP_IGEN_W +: DSP_IGEN_W] = q_mem[ev_slot_v].s2_gen;
              rqx_valid_o[3*(e+1)+2]                          = ev_rq_v && ent_uses_rs3(q_mem[ev_slot_v]) &&
                                                                !q_mem[ev_slot_v].s3_x0 && !q_mem[ev_slot_v].s3_const;
              rqx_tag_o[(3*(e+1)+2)*DSP_TAG_W +: DSP_TAG_W]   = q_mem[ev_slot_v].s3_tag;
              rqx_gen_o[(3*(e+1)+2)*DSP_IGEN_W +: DSP_IGEN_W] = q_mem[ev_slot_v].s3_gen;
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
    bank_of_src[0]  = tag_to_bank(d0_head.s1_tag);
    bank_of_src[1]  = tag_to_bank(d0_head.s2_tag);
    bank_of_src[2]  = tag_to_bank(d0_head.s3_tag);
    bank_of_src1[0] = tag_to_bank(d0_head1.s1_tag);
    bank_of_src1[1] = tag_to_bank(d0_head1.s2_tag);
    bank_of_src1[2] = tag_to_bank(d0_head1.s3_tag);
  end

  // Lane 1 wakeup & ready-table pre-qualification (independent of head bank grants).
  always_comb begin : h1_prequal_comb
    logic [DSP_XLEN:0] m1, m2, m3;
    h1_need_s1 = d0_head1_valid && !d0_head1.s1_x0 && !d0_head1.s1_const;
    h1_need_s2 = d0_head1_valid && !d0_head1.s2_x0 && !d0_head1.s2_const;
    h1_need_s3 = d0_head1_valid && d0_head1_meta.uses_rs3 && !d0_head1.s3_x0 && !d0_head1.s3_const;

    m1 = wu_match_fn(!recovering && h1_need_s1,
                     d0_head1.s1_tag, d0_head1.s1_gen,
                     wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                     wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
    m2 = wu_match_fn(!recovering && h1_need_s2,
                     d0_head1.s2_tag, d0_head1.s2_gen,
                     wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                     wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
    m3 = wu_match_fn(!recovering && h1_need_s3,
                     d0_head1.s3_tag, d0_head1.s3_gen,
                     wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                     wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
    h1_s1_wu_hit_c = m1[DSP_XLEN];
    h1_s1_wu_val_c = m1[DSP_XLEN-1:0];
    h1_s2_wu_hit_c = m2[DSP_XLEN];
    h1_s2_wu_val_c = m2[DSP_XLEN-1:0];
    h1_s3_wu_hit_c = m3[DSP_XLEN];
    h1_s3_wu_val_c = m3[DSP_XLEN-1:0];

    h1_s1_not_wr_c = (EXTRA_RQ >= 3) && fast_disp_en_i && h1_need_s1 &&
                     !h1_s1_wu_hit_c && !rqx_h1_wr_c[0];
    h1_s2_not_wr_c = (EXTRA_RQ >= 3) && fast_disp_en_i && h1_need_s2 &&
                     !h1_s2_wu_hit_c && !rqx_h1_wr_c[1];
    h1_s3_not_wr_c = (EXTRA_RQ >= 3) && fast_disp_en_i && h1_need_s3 &&
                     !h1_s3_wu_hit_c && !rqx_h1_wr_c[2];
  end

  // Wave 20B: Parallel per-bank 2-of-N PRF read arbitration across all Stage D0
  // issue slots (replaces the 12-stage serial head -> head1 -> hx bank chain).
  localparam int unsigned DSP_PRF_SRC_N = 6 + 3 * DSP_EXTRA_ISS;
  always_comb begin : prf_parallel_arb_comb
    logic [DSP_TAG_W-1:0]      rd_tag_a   [0:DSP_BANKS-1];
    logic [DSP_PGEN_W-1:0]     rd_gen_a   [0:DSP_BANKS-1];
    logic [DSP_TAG_W-1:0]      rd2_tag_a  [0:DSP_BANKS-1];
    logic [DSP_PGEN_W-1:0]     rd2_gen_a  [0:DSP_BANKS-1];
    logic [DSP_PRF_SRC_N-1:0]  src_raw_need, src_cand_av, arb_req, gnt0_p, gnt1_p;
    logic [DSP_TAG_W-1:0]      src_tag    [0:DSP_PRF_SRC_N-1];
    logic [DSP_IGEN_W-1:0]     src_gen    [0:DSP_PRF_SRC_N-1];
    logic [DSP_BANK_IDX_W-1:0] src_bank   [0:DSP_PRF_SRC_N-1];

    src_raw_need[0] = s1_needs_read;
    src_raw_need[1] = s2_needs_read;
    src_raw_need[2] = s3_needs_read;
    src_raw_need[3] = h1_need_s1 && !h1_s1_wu_hit_c && !h1_s1_not_wr_c;
    src_raw_need[4] = h1_need_s2 && !h1_s2_wu_hit_c && !h1_s2_not_wr_c;
    src_raw_need[5] = h1_need_s3 && !h1_s3_wu_hit_c && !h1_s3_not_wr_c;

    src_cand_av[0]  = d0_head_valid && !d0_head.s1_x0 && !d0_head.s1_const && (operand_held_q[0] || s1_needs_read);
    src_cand_av[1]  = d0_head_valid && !d0_head.s2_x0 && !d0_head.s2_const && (operand_held_q[1] || s2_needs_read);
    src_cand_av[2]  = d0_head_valid && d0_head_meta.uses_rs3 && !d0_head.s3_x0 && !d0_head.s3_const &&
                      (operand_held_q[2] || s3_needs_read);
    src_cand_av[3]  = src_raw_need[3];
    src_cand_av[4]  = src_raw_need[4];
    src_cand_av[5]  = src_raw_need[5];

    src_tag[0]  = d0_head.s1_tag;  src_gen[0] = d0_head.s1_gen;  src_bank[0] = bank_of_src[0];
    src_tag[1]  = d0_head.s2_tag;  src_gen[1] = d0_head.s2_gen;  src_bank[1] = bank_of_src[1];
    src_tag[2]  = d0_head.s3_tag;  src_gen[2] = d0_head.s3_gen;  src_bank[2] = bank_of_src[2];
    src_tag[3]  = d0_head1.s1_tag; src_gen[3] = d0_head1.s1_gen; src_bank[3] = bank_of_src1[0];
    src_tag[4]  = d0_head1.s2_tag; src_gen[4] = d0_head1.s2_gen; src_bank[4] = bank_of_src1[1];
    src_tag[5]  = d0_head1.s3_tag; src_gen[5] = d0_head1.s3_gen; src_bank[5] = bank_of_src1[2];

    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        src_raw_need[6 + 3*e + 0] = hx_raw_need1[e];
        src_raw_need[6 + 3*e + 1] = hx_raw_need2[e];
        src_raw_need[6 + 3*e + 2] = hx_raw_need3[e];
        src_cand_av[6 + 3*e + 0]  = hx_raw_need1[e];
        src_cand_av[6 + 3*e + 1]  = hx_raw_need2[e];
        src_cand_av[6 + 3*e + 2]  = hx_raw_need3[e];
        src_tag[6 + 3*e + 0]      = d0_hx_ent[e].s1_tag;
        src_gen[6 + 3*e + 0]      = d0_hx_ent[e].s1_gen;
        src_bank[6 + 3*e + 0]     = hx_bank1[e];
        src_tag[6 + 3*e + 1]      = d0_hx_ent[e].s2_tag;
        src_gen[6 + 3*e + 1]      = d0_hx_ent[e].s2_gen;
        src_bank[6 + 3*e + 1]     = hx_bank2[e];
        src_tag[6 + 3*e + 2]      = d0_hx_ent[e].s3_tag;
        src_gen[6 + 3*e + 2]      = d0_hx_ent[e].s3_gen;
        src_bank[6 + 3*e + 2]     = hx_bank3[e];
      end
    end

    arb_req[2:0] = src_raw_need[2:0];
    for (int unsigned p = 3; p < DSP_PRF_SRC_N; p++) begin
      logic dup_v;
      dup_v = 1'b0;
      for (int unsigned q = 0; q < p; q++) begin
        if (src_cand_av[q] && (src_tag[p] == src_tag[q]) && (src_gen[p] == src_gen[q])) begin
          dup_v = 1'b1;
        end
      end
      arb_req[p] = src_raw_need[p] && !(fast_disp_en_i && dup_v);
    end

    prf_rd_valid  = {DSP_BANKS{1'b0}};
    prf_rd2_valid = {DSP_BANKS{1'b0}};
    gnt0_p        = '0;
    gnt1_p        = '0;
    for (int unsigned b = 0; b < DSP_BANKS; b++) begin
      logic [DSP_PRF_SRC_N-1:0] req_b, gnt0_b, rem_b, gnt1_b;
      for (int unsigned p = 0; p < DSP_PRF_SRC_N; p++) begin
        req_b[p] = arb_req[p] && (src_bank[p] == DSP_BANK_IDX_W'(b));
      end
      gnt0_b = req_b & (~req_b + {{(DSP_PRF_SRC_N-1){1'b0}}, 1'b1});
      rem_b  = req_b & ~gnt0_b;
      gnt1_b = (DUAL_PRF_RD && fast_disp_en_i)
             ? (rem_b & (~rem_b + {{(DSP_PRF_SRC_N-1){1'b0}}, 1'b1}))
             : '0;
      prf_rd_valid[b]  = |gnt0_b;
      prf_rd2_valid[b] = |gnt1_b;
      rd_tag_a[b]  = '0;
      rd_gen_a[b]  = '0;
      rd2_tag_a[b] = '0;
      rd2_gen_a[b] = '0;
      for (int unsigned p = 0; p < DSP_PRF_SRC_N; p++) begin
        if (gnt0_b[p]) begin
          rd_tag_a[b]  |= src_tag[p];
          rd_gen_a[b]  |= {{(DSP_PGEN_W - DSP_IGEN_W){1'b0}}, src_gen[p]};
        end
        if (gnt1_b[p]) begin
          rd2_tag_a[b] |= src_tag[p];
          rd2_gen_a[b] |= {{(DSP_PGEN_W - DSP_IGEN_W){1'b0}}, src_gen[p]};
        end
      end
      gnt0_p |= gnt0_b;
      gnt1_p |= gnt1_b;
      prf_rd_tag[b*DSP_TAG_W +: DSP_TAG_W]    = rd_tag_a[b];
      prf_rd_gen[b*DSP_PGEN_W +: DSP_PGEN_W]  = rd_gen_a[b];
      prf_rd2_tag[b*DSP_TAG_W +: DSP_TAG_W]   = rd2_tag_a[b];
      prf_rd2_gen[b*DSP_PGEN_W +: DSP_PGEN_W] = rd2_gen_a[b];
    end

    s1_present  = gnt0_p[0];
    s2_present  = gnt0_p[1];
    s2_present2 = gnt1_p[1];
    s3_present  = gnt0_p[2];
    s3_present2 = gnt1_p[2];
    h1_rd1      = gnt0_p[3] | gnt1_p[3];
    h1_rd1_p1   = gnt1_p[3];
    h1_rd2      = gnt0_p[4] | gnt1_p[4];
    h1_rd2_p1   = gnt1_p[4];
    h1_rd3      = gnt0_p[5] | gnt1_p[5];
    h1_rd3_p1   = gnt1_p[5];
    hx_rd1      = '0;
    hx_rd1_p1   = '0;
    hx_rd2      = '0;
    hx_rd2_p1   = '0;
    hx_rd3      = '0;
    hx_rd3_p1   = '0;
    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        hx_rd1[e]    = gnt0_p[6 + 3*e + 0] | gnt1_p[6 + 3*e + 0];
        hx_rd1_p1[e] = gnt1_p[6 + 3*e + 0];
        hx_rd2[e]    = gnt0_p[6 + 3*e + 1] | gnt1_p[6 + 3*e + 1];
        hx_rd2_p1[e] = gnt1_p[6 + 3*e + 1];
        hx_rd3[e]    = gnt0_p[6 + 3*e + 2] | gnt1_p[6 + 3*e + 2];
        hx_rd3_p1[e] = gnt1_p[6 + 3*e + 2];
      end
    end
  end

  always_comb begin
    // A source that did not get the bank this cycle has no response of its own
    // to check: its value is either the held one (slot 0 in the second cycle of
    // a conflicting pair) or it is not available yet and Stage D0 waits.
`ifdef MOSAIC_DISPATCH_MUTANT_BANK_CONFLICT_VALUE
    // NEGATIVE CONTROL: the value-ok test ignores whether the source actually
    // owns the bank this cycle, so the second operand silently becomes the
    // first. CASE=core.corpus_branch must fail on it.
    s1_value_ok = d0_head.s1_x0 || d0_head.s1_const || !rq_written[0] ||
                  (prf_rsp_valid[bank_of_src[0]] &&
                   !prf_rsp_gen_mismatch[bank_of_src[0]] &&
                   !prf_rsp_never_written[bank_of_src[0]]);
    s2_value_ok = d0_head.s2_x0 || d0_head.s2_const || !rq_written[1] ||
                  (prf_rsp_valid[bank_of_src[1]] &&
                   !prf_rsp_gen_mismatch[bank_of_src[1]] &&
                   !prf_rsp_never_written[bank_of_src[1]]);
`else
    s1_value_ok = d0_head.s1_x0 || d0_head.s1_const || !rq_written[0] ||
                  operand_held_q[0] || s1_wu_hit_c ||
                  (s1_present && prf_rsp_valid[bank_of_src[0]] &&
                   !prf_rsp_gen_mismatch[bank_of_src[0]] &&
                   !prf_rsp_never_written[bank_of_src[0]]);
    s2_value_ok = d0_head.s2_x0 || d0_head.s2_const || !rq_written[1] ||
                  operand_held_q[1] || s2_rc_hit || s2_wu_hit_c ||
                  (s2_present && prf_rsp_valid[bank_of_src[1]] &&
                   !prf_rsp_gen_mismatch[bank_of_src[1]] &&
                   !prf_rsp_never_written[bank_of_src[1]]) ||
                  (s2_present2 && prf_rsp2_valid[bank_of_src[1]] &&
                   !prf_rsp2_gen_mismatch[bank_of_src[1]] &&
                   !prf_rsp2_never_written[bank_of_src[1]]);
`endif
    s3_value_ok = !d0_head_meta.uses_rs3 || d0_head.s3_x0 || d0_head.s3_const ||
                  !rq_written[2] || operand_held_q[2] || s3_rc_hit || s3_wu_hit_c ||
                  (s3_present && prf_rsp_valid[bank_of_src[2]] &&
                   !prf_rsp_gen_mismatch[bank_of_src[2]] &&
                   !prf_rsp_never_written[bank_of_src[2]]) ||
                  (s3_present2 && prf_rsp2_valid[bank_of_src[2]] &&
                   !prf_rsp2_gen_mismatch[bank_of_src[2]] &&
                   !prf_rsp2_never_written[bank_of_src[2]]);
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

  assign d0_s1_val_ready = d0_head.s1_x0 || d0_head.s1_const || operand_held_q[0] || s1_wu_hit_c ||
                           (rq_written[0] && s1_value_ok);
  assign d0_s2_val_ready = d0_head.s2_x0 || d0_head.s2_const || operand_held_q[1] || s2_wu_hit_c ||
                           (rq_written[1] && s2_value_ok);
  assign d0_s3_val_ready = !d0_head_meta.uses_rs3 || d0_head.s3_x0 || d0_head.s3_const ||
                           operand_held_q[2] || s3_wu_hit_c ||
                           (rq_written[2] && s3_value_ok);

  always_comb begin
    d0_s1_val_sel = operand_held_q[0] ? operand_value_q[0]
                                      : (s1_wu_hit_c ? s1_wu_val_c
                                                     : prf_rsp_data_a[bank_of_src[0]]);
    d0_s2_val_sel = operand_held_q[1] ? operand_value_q[1]
                                      : (s2_wu_hit_c ? s2_wu_val_c
                                      : (s2_rc_hit ? rc_rd_data_i
                                      : (s2_present2 ? prf_rsp2_data_a[bank_of_src[1]]
                                                     : prf_rsp_data_a[bank_of_src[1]])));
    d0_s3_val_sel = operand_held_q[2] ? operand_value_q[2]
                                      : (s3_wu_hit_c ? s3_wu_val_c
                                      : (s3_rc_hit ? rc_rd_data_i
                                      : (s3_present2 ? prf_rsp2_data_a[bank_of_src[2]]
                                                     : prf_rsp_data_a[bank_of_src[2]])));
  end

  // -------------------------------------------------- Stage D0 lane 1 operand fetch
  always_comb begin : h1_operand_comb
    logic h0_s1_avail_v, h0_s2_avail_v, h0_s3_avail_v;

    // Acyclic share predicate uses only registered / pre-PRF-response state
    // (operand_held_q, s*_present, s*_present2, s*_rc_hit); PRF response check
    // lives in a separate always_comb block below.
    h0_s1_avail_v = fast_disp_en_i && d0_head_valid && !d0_head.s1_x0 && !d0_head.s1_const &&
                    (operand_held_q[0] || s1_present);
    h0_s2_avail_v = fast_disp_en_i && d0_head_valid && !d0_head.s2_x0 && !d0_head.s2_const &&
                    (operand_held_q[1] || s2_rc_hit || s2_present || s2_present2);
    h0_s3_avail_v = fast_disp_en_i && d0_head_valid && d0_head_meta.uses_rs3 &&
                    !d0_head.s3_x0 && !d0_head.s3_const &&
                    (operand_held_q[2] || s3_rc_hit || s3_present || s3_present2);

    h1_s1_share_c     = 1'b0;
    h1_s1_share_src_c = 2'd0;
    if (h1_need_s1 && !h1_s1_wu_hit_c && !h1_s1_not_wr_c) begin
      if (h0_s1_avail_v && (d0_head1.s1_tag == d0_head.s1_tag) && (d0_head1.s1_gen == d0_head.s1_gen)) begin
        h1_s1_share_c     = 1'b1;
        h1_s1_share_src_c = 2'd0;
      end else if (h0_s2_avail_v && (d0_head1.s1_tag == d0_head.s2_tag) && (d0_head1.s1_gen == d0_head.s2_gen)) begin
        h1_s1_share_c     = 1'b1;
        h1_s1_share_src_c = 2'd1;
      end else if (h0_s3_avail_v && (d0_head1.s1_tag == d0_head.s3_tag) && (d0_head1.s1_gen == d0_head.s3_gen)) begin
        h1_s1_share_c     = 1'b1;
        h1_s1_share_src_c = 2'd2;
      end
    end

    h1_s2_share_c     = 1'b0;
    h1_s2_share_src_c = 2'd0;
    if (h1_need_s2 && !h1_s2_wu_hit_c && !h1_s2_not_wr_c) begin
      if (h0_s1_avail_v && (d0_head1.s2_tag == d0_head.s1_tag) && (d0_head1.s2_gen == d0_head.s1_gen)) begin
        h1_s2_share_c     = 1'b1;
        h1_s2_share_src_c = 2'd0;
      end else if (h0_s2_avail_v && (d0_head1.s2_tag == d0_head.s2_tag) && (d0_head1.s2_gen == d0_head.s2_gen)) begin
        h1_s2_share_c     = 1'b1;
        h1_s2_share_src_c = 2'd1;
      end else if (h0_s3_avail_v && (d0_head1.s2_tag == d0_head.s3_tag) && (d0_head1.s2_gen == d0_head.s3_gen)) begin
        h1_s2_share_c     = 1'b1;
        h1_s2_share_src_c = 2'd2;
      end
    end

    h1_s3_share_c     = 1'b0;
    h1_s3_share_src_c = 2'd0;
    if (h1_need_s3 && !h1_s3_wu_hit_c && !h1_s3_not_wr_c) begin
      if (h0_s1_avail_v && (d0_head1.s3_tag == d0_head.s1_tag) && (d0_head1.s3_gen == d0_head.s1_gen)) begin
        h1_s3_share_c     = 1'b1;
        h1_s3_share_src_c = 2'd0;
      end else if (h0_s2_avail_v && (d0_head1.s3_tag == d0_head.s2_tag) && (d0_head1.s3_gen == d0_head.s2_gen)) begin
        h1_s3_share_c     = 1'b1;
        h1_s3_share_src_c = 2'd1;
      end else if (h0_s3_avail_v && (d0_head1.s3_tag == d0_head.s3_tag) && (d0_head1.s3_gen == d0_head.s3_gen)) begin
        h1_s3_share_c     = 1'b1;
        h1_s3_share_src_c = 2'd2;
      end
    end

    h1_s2_same_s1_c = fast_disp_en_i && h1_need_s2 && !h1_s2_wu_hit_c && !h1_s2_not_wr_c &&
                      !h1_s2_share_c && h1_rd1 &&
                      (d0_head1.s2_tag == d0_head1.s1_tag) && (d0_head1.s2_gen == d0_head1.s1_gen);
    h1_s3_same_s1_c = fast_disp_en_i && h1_need_s3 && !h1_s3_wu_hit_c && !h1_s3_not_wr_c &&
                      !h1_s3_share_c && h1_rd1 &&
                      (d0_head1.s3_tag == d0_head1.s1_tag) && (d0_head1.s3_gen == d0_head1.s1_gen);
    h1_s3_same_s2_c = fast_disp_en_i && h1_need_s3 && !h1_s3_wu_hit_c && !h1_s3_not_wr_c &&
                      !h1_s3_share_c && !h1_s3_same_s1_c && h1_rd2 &&
                      (d0_head1.s3_tag == d0_head1.s2_tag) && (d0_head1.s3_gen == d0_head1.s2_gen);
`ifdef MOSAIC_DISPATCH_MUTANT_H1_ALWAYS_NOTREADY
    // DIAGNOSTIC: lane 1 is always inserted not-ready with no value, so the
    // issue queue must fill both operands from its own wakeup. If the failure
    // disappears, the best-effort value/ready read is the defect; if it stays,
    // the defect is structural.
    d0_h1_s1_ok = d0_head1_valid;
    d0_h1_s2_ok = d0_head1_valid;
    d0_h1_s3_ok = d0_head1_valid;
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
    h1_s1_share_val_c = (h1_s1_share_src_c == 2'd0) ? d0_s1_val_sel
                        : ((h1_s1_share_src_c == 2'd1) ? d0_s2_val_sel : d0_s3_val_sel);

    h1_s2_share_rdy_c = (h1_s2_share_src_c == 2'd0) ? h0_s1_ok_v
                        : ((h1_s2_share_src_c == 2'd1) ? h0_s2_ok_v : h0_s3_ok_v);
    h1_s2_share_val_c = (h1_s2_share_src_c == 2'd0) ? d0_s1_val_sel
                        : ((h1_s2_share_src_c == 2'd1) ? d0_s2_val_sel : d0_s3_val_sel);

    h1_s3_share_rdy_c = (h1_s3_share_src_c == 2'd0) ? h0_s1_ok_v
                        : ((h1_s3_share_src_c == 2'd1) ? h0_s2_ok_v : h0_s3_ok_v);
    h1_s3_share_val_c = (h1_s3_share_src_c == 2'd0) ? d0_s1_val_sel
                        : ((h1_s3_share_src_c == 2'd1) ? d0_s2_val_sel : d0_s3_val_sel);

    h1_s2_use_p1_v = h1_s2_same_s1_c ? h1_rd1_p1 : h1_rd2_p1;
    h1_s3_use_p1_v = h1_s3_same_s1_c ? h1_rd1_p1
                   : (h1_s3_same_s2_c ? h1_rd2_p1 : h1_rd3_p1);

`ifdef MOSAIC_DISPATCH_MUTANT_H1_ALWAYS_NOTREADY
    d0_h1_s1_rdy = 1'b0;
    d0_h1_s2_rdy = 1'b0;
    d0_h1_s1_val = {DSP_XLEN{1'b0}};
    d0_h1_s2_val = {DSP_XLEN{1'b0}};
    d0_h1_s3_rdy = 1'b0;
    d0_h1_s3_val = '0;
`else
    d0_h1_s1_rdy = d0_head1.s1_x0 || d0_head1.s1_const || h1_s1_wu_hit_c ||
                   (h1_s1_share_c && h1_s1_share_rdy_c) ||
                   (h1_rd1 && (h1_rd1_p1
                               ? (prf_rsp2_valid[bank_of_src1[0]] &&
                                  !prf_rsp2_gen_mismatch[bank_of_src1[0]] &&
                                  !prf_rsp2_never_written[bank_of_src1[0]])
                               : (prf_rsp_valid[bank_of_src1[0]] &&
                                  !prf_rsp_gen_mismatch[bank_of_src1[0]] &&
                                  !prf_rsp_never_written[bank_of_src1[0]])));
    d0_h1_s2_rdy = d0_head1.s2_x0 || d0_head1.s2_const || h1_s2_wu_hit_c ||
                   (h1_s2_share_c && h1_s2_share_rdy_c) ||
                   ((h1_rd2 || h1_s2_same_s1_c) &&
                    (h1_s2_use_p1_v
                     ? (prf_rsp2_valid[bank_of_src1[1]] &&
                        !prf_rsp2_gen_mismatch[bank_of_src1[1]] &&
                        !prf_rsp2_never_written[bank_of_src1[1]])
                     : (prf_rsp_valid[bank_of_src1[1]] &&
                        !prf_rsp_gen_mismatch[bank_of_src1[1]] &&
                        !prf_rsp_never_written[bank_of_src1[1]])));
    d0_h1_s1_val = d0_head1.s1_const ? d0_head1_s1_cval
                   : (d0_head1.s1_x0 ? {DSP_XLEN{1'b0}}
                   : (h1_s1_wu_hit_c ? h1_s1_wu_val_c
                   : (h1_s1_share_c ? h1_s1_share_val_c
                   : (h1_rd1_p1 ? prf_rsp2_data_a[bank_of_src1[0]]
                                : prf_rsp_data_a[bank_of_src1[0]]))));
    d0_h1_s2_val = d0_head1.s2_const ? d0_head1_s2_cval
                   : (d0_head1.s2_x0 ? {DSP_XLEN{1'b0}}
                   : (h1_s2_wu_hit_c ? h1_s2_wu_val_c
                   : (h1_s2_share_c ? h1_s2_share_val_c
                   : (h1_s2_use_p1_v ? prf_rsp2_data_a[bank_of_src1[1]]
                                     : prf_rsp_data_a[bank_of_src1[1]]))));
    d0_h1_s3_rdy = !d0_head1_meta.uses_rs3 || d0_head1.s3_x0 || d0_head1.s3_const ||
                   h1_s3_wu_hit_c || (h1_s3_share_c && h1_s3_share_rdy_c) ||
                   ((h1_rd3 || h1_s3_same_s1_c || h1_s3_same_s2_c) &&
                    (h1_s3_use_p1_v
                     ? (prf_rsp2_valid[bank_of_src1[2]] &&
                        !prf_rsp2_gen_mismatch[bank_of_src1[2]] &&
                        !prf_rsp2_never_written[bank_of_src1[2]])
                     : (prf_rsp_valid[bank_of_src1[2]] &&
                        !prf_rsp_gen_mismatch[bank_of_src1[2]] &&
                        !prf_rsp_never_written[bank_of_src1[2]])));
    d0_h1_s3_val = (!d0_head1_meta.uses_rs3 || d0_head1.s3_x0 || d0_head1.s3_const) ? '0
                   : (h1_s3_wu_hit_c ? h1_s3_wu_val_c
                   : (h1_s3_share_c ? h1_s3_share_val_c
                   : (h1_s3_use_p1_v ? prf_rsp2_data_a[bank_of_src1[2]]
                                     : prf_rsp_data_a[bank_of_src1[2]])));
    // BUG-UVM-2 fix: an already-written operand (`!not_wr`) must never enter D1
    // with rdy=0 if its PRF response was suppressed (e.g. CAS PRF port borrow).
    d0_h1_s1_ok = h1_s1_not_wr_c || d0_h1_s1_rdy;
    d0_h1_s2_ok = h1_s2_not_wr_c || d0_h1_s2_rdy;
    d0_h1_s3_ok = !d0_head1_meta.uses_rs3 || h1_s3_not_wr_c || d0_h1_s3_rdy;
`endif
  end

`ifdef MOSAIC_DISPATCH_MUTANT_NO_INSERT
  // CONTROL: remove the second physical insert; wide allocation stays.
  assign mut_no_pair_c = 1'b1;
`elsif MOSAIC_DISPATCH_MUTANT_NO_PAIR
  // CONTROL: collapse all allocation groups to one and disable second insert.
  assign mut_no_pair_c = 1'b1;
`else
  assign mut_no_pair_c = 1'b0;
`endif

  // --------------------------------------------------------------------------
  // Stage D0 extra-slot operand gather (slots 2 .. DSP_MAX_ISSUE-1)
  // --------------------------------------------------------------------------
  generate
    if (DSP_EXTRA_ISS > 0) begin : g_d0_extra_iss
      logic [DSP_EX_SLOT_N-1:0]  d0_hx_valid;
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
      logic [DSP_EX_SLOT_N-1:0]  hx_nwr1, hx_nwr2, hx_nwr3;

      always_comb begin : d0_hx_prequal_comb
        disp_ent_t                 ent_v;
        /* verilator lint_off UNUSEDSIGNAL */
        mosaic_uop_pkg::uop_meta_t meta_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic                      ev_v, n1_e, n2_e, n3_e, nw1_e, nw2_e, nw3_e;
        logic [DSP_XLEN:0]         wm_v;

        ent_v = '0; meta_v = '0; ev_v = 1'b0; wm_v = '0;
        n1_e = 1'b0; n2_e = 1'b0; n3_e = 1'b0;
        nw1_e = 1'b0; nw2_e = 1'b0; nw3_e = 1'b0;

        for (int unsigned e = 0; e < DSP_EXTRA_ISS; e++) begin
          ent_v            = q_mem[q_head_hx_q[e]];
          meta_v           = ent_meta(ent_v);
          d0_hx_ent[e]     = ent_v;
          d0_hx_meta[e]    = meta_v;
          d0_hx_s1_cval[e] = ent_s1_cval(ent_v, const_val_q[ent_v.s1_cidx]);
          d0_hx_s2_cval[e] = ent_s2_cval(ent_v, const_val_q[ent_v.s2_cidx]);

          ev_v             = (int'(q_cnt) > int'(e + 2)) && fast_disp_en_i &&
                             (fab_sched_mode == 2'd0) && !recovering && !pflush_valid_i && !mut_no_pair_c;
          d0_hx_valid[e]   = ev_v;

          n1_e = ev_v && !ent_v.s1_x0 && !ent_v.s1_const;
          n2_e = ev_v && !ent_v.s2_x0 && !ent_v.s2_const;
          n3_e = ev_v && meta_v.uses_rs3 && !ent_v.s3_x0 && !ent_v.s3_const;

          hx_bank1[e] = tag_to_bank(ent_v.s1_tag);
          hx_bank2[e] = tag_to_bank(ent_v.s2_tag);
          hx_bank3[e] = tag_to_bank(ent_v.s3_tag);

          wm_v = wu_match_fn(n1_e, ent_v.s1_tag, ent_v.s1_gen,
                             wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                             wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
          hx_wu_hit1[e] = wm_v[DSP_XLEN];
          hx_wu_val1[e] = wm_v[DSP_XLEN-1:0];

          wm_v = wu_match_fn(n2_e, ent_v.s2_tag, ent_v.s2_gen,
                             wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                             wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
          hx_wu_hit2[e] = wm_v[DSP_XLEN];
          hx_wu_val2[e] = wm_v[DSP_XLEN-1:0];

          wm_v = wu_match_fn(n3_e, ent_v.s3_tag, ent_v.s3_gen,
                             wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                             wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
          hx_wu_hit3[e] = wm_v[DSP_XLEN];
          hx_wu_val3[e] = wm_v[DSP_XLEN-1:0];

          nw1_e = n1_e && !hx_wu_hit1[e] && (int'(3 * (e + 1) + 0) < int'(EXTRA_RQ)) && fast_disp_en_i &&
                  !rqx_written_i[(int'(3 * (e + 1) + 0) < int'(DSP_ERQ_N)) ? (3 * (e + 1) + 0) : 0];
          nw2_e = n2_e && !hx_wu_hit2[e] && (int'(3 * (e + 1) + 1) < int'(EXTRA_RQ)) && fast_disp_en_i &&
                  !rqx_written_i[(int'(3 * (e + 1) + 1) < int'(DSP_ERQ_N)) ? (3 * (e + 1) + 1) : 0];
          nw3_e = n3_e && !hx_wu_hit3[e] && (int'(3 * (e + 1) + 2) < int'(EXTRA_RQ)) && fast_disp_en_i &&
                  !rqx_written_i[(int'(3 * (e + 1) + 2) < int'(DSP_ERQ_N)) ? (3 * (e + 1) + 2) : 0];

          hx_nwr1[e]      = nw1_e;
          hx_nwr2[e]      = nw2_e;
          hx_nwr3[e]      = nw3_e;
          hx_raw_need1[e] = n1_e && !hx_wu_hit1[e] && !nw1_e;
          hx_raw_need2[e] = n2_e && !hx_wu_hit2[e] && !nw2_e;
          hx_raw_need3[e] = n3_e && !hx_wu_hit3[e] && !nw3_e;
        end
      end

      always_comb begin : d0_hx_share_ok_comb
        logic                  s0_av [0:2];
        logic                  raw_v, sh_v;
        logic [DSP_TAG_W-1:0]  t_v;
        logic [DSP_IGEN_W-1:0] g_v;
        logic [3:0]            sh_sl_v;
        logic [1:0]            sh_sr_v;

        s0_av[0] = d0_head_valid && !d0_head.s1_x0 && !d0_head.s1_const && (operand_held_q[0] || s1_present);
        s0_av[1] = d0_head_valid && !d0_head.s2_x0 && !d0_head.s2_const &&
                   (operand_held_q[1] || s2_rc_hit || s2_present || s2_present2);
        s0_av[2] = d0_head_valid && d0_head_meta.uses_rs3 && !d0_head.s3_x0 && !d0_head.s3_const &&
                   (operand_held_q[2] || s3_rc_hit || s3_present || s3_present2);

        raw_v = 1'b0; sh_v = 1'b0; t_v = '0; g_v = '0; sh_sl_v = 4'd0; sh_sr_v = 2'd0;
        for (int unsigned e = 0; e < DSP_EXTRA_ISS; e++) begin
          hx_sh1[e] = 1'b0; hx_sh1_slot[e] = 4'd0; hx_sh1_src[e] = 2'd0;
          hx_sh2[e] = 1'b0; hx_sh2_slot[e] = 4'd0; hx_sh2_src[e] = 2'd0;
          hx_sh3[e] = 1'b0; hx_sh3_slot[e] = 4'd0; hx_sh3_src[e] = 2'd0;

          for (int unsigned sc = 0; sc < 3; sc++) begin
            raw_v   = (sc == 0) ? hx_raw_need1[e] : ((sc == 1) ? hx_raw_need2[e] : hx_raw_need3[e]);
            t_v     = (sc == 0) ? d0_hx_ent[e].s1_tag : ((sc == 1) ? d0_hx_ent[e].s2_tag : d0_hx_ent[e].s3_tag);
            g_v     = (sc == 0) ? d0_hx_ent[e].s1_gen : ((sc == 1) ? d0_hx_ent[e].s2_gen : d0_hx_ent[e].s3_gen);
            sh_v    = 1'b0;
            sh_sl_v = 4'd0;
            sh_sr_v = 2'd0;

            if (raw_v) begin
              if (s0_av[0] && (t_v == d0_head.s1_tag) && (g_v == d0_head.s1_gen)) begin
                sh_v = 1'b1; sh_sl_v = 4'd0; sh_sr_v = 2'd0;
              end else if (s0_av[1] && (t_v == d0_head.s2_tag) && (g_v == d0_head.s2_gen)) begin
                sh_v = 1'b1; sh_sl_v = 4'd0; sh_sr_v = 2'd1;
              end else if (s0_av[2] && (t_v == d0_head.s3_tag) && (g_v == d0_head.s3_gen)) begin
                sh_v = 1'b1; sh_sl_v = 4'd0; sh_sr_v = 2'd2;
              end else if (h1_rd1 && (t_v == d0_head1.s1_tag) && (g_v == d0_head1.s1_gen)) begin
                sh_v = 1'b1; sh_sl_v = 4'd1; sh_sr_v = 2'd0;
              end else if (h1_rd2 && (t_v == d0_head1.s2_tag) && (g_v == d0_head1.s2_gen)) begin
                sh_v = 1'b1; sh_sl_v = 4'd1; sh_sr_v = 2'd1;
              end else if (h1_rd3 && (t_v == d0_head1.s3_tag) && (g_v == d0_head1.s3_gen)) begin
                sh_v = 1'b1; sh_sl_v = 4'd1; sh_sr_v = 2'd2;
              end else begin
                for (int unsigned p = 0; p < e; p++) begin
                  if (!sh_v && hx_rd1[p] && (t_v == d0_hx_ent[p].s1_tag) && (g_v == d0_hx_ent[p].s1_gen)) begin
                    sh_v = 1'b1; sh_sl_v = 4'(p + 2); sh_sr_v = 2'd0;
                  end else if (!sh_v && hx_rd2[p] && (t_v == d0_hx_ent[p].s2_tag) && (g_v == d0_hx_ent[p].s2_gen)) begin
                    sh_v = 1'b1; sh_sl_v = 4'(p + 2); sh_sr_v = 2'd1;
                  end else if (!sh_v && hx_rd3[p] && (t_v == d0_hx_ent[p].s3_tag) && (g_v == d0_hx_ent[p].s3_gen)) begin
                    sh_v = 1'b1; sh_sl_v = 4'(p + 2); sh_sr_v = 2'd2;
                  end
                end
                if (!sh_v && (sc > 0) && hx_rd1[e] && (t_v == d0_hx_ent[e].s1_tag) && (g_v == d0_hx_ent[e].s1_gen)) begin
                  sh_v = 1'b1; sh_sl_v = 4'(e + 2); sh_sr_v = 2'd0;
                end else if (!sh_v && (sc > 1) && hx_rd2[e] && (t_v == d0_hx_ent[e].s2_tag) && (g_v == d0_hx_ent[e].s2_gen)) begin
                  sh_v = 1'b1; sh_sl_v = 4'(e + 2); sh_sr_v = 2'd1;
                end
              end

              if (sh_v) begin
                if (sc == 0) begin hx_sh1[e] = 1'b1; hx_sh1_slot[e] = sh_sl_v; hx_sh1_src[e] = sh_sr_v; end
                else if (sc == 1) begin hx_sh2[e] = 1'b1; hx_sh2_slot[e] = sh_sl_v; hx_sh2_src[e] = sh_sr_v; end
                else begin hx_sh3[e] = 1'b1; hx_sh3_slot[e] = sh_sl_v; hx_sh3_src[e] = sh_sr_v; end
              end
            end
          end
        end
      end

      always_comb begin : d0_hx_op_val_comb
        /* verilator lint_off UNUSEDSIGNAL */
        disp_ent_t                 ent_v;
        mosaic_uop_pkg::uop_meta_t meta_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic                      is_x0_v, is_co_v, use_v, wu_v, sh_v, rd_v, rd_p1_v, owner_p1_v;
        logic [3:0]                sh_sl_v;
        logic [1:0]                sh_sr_v;
        logic [DSP_XLEN-1:0]       cval_v, wval_v, res_val_v;
        logic [DSP_BANK_IDX_W-1:0] b_v, owner_b_v;
        logic [DSP_EX_IDX_W-1:0]   sh_idx_v;
        logic                      res_rdy_v;
        logic                      pref_ok_v;

        ent_v = '0; meta_v = '0;
        is_x0_v = 1'b0; is_co_v = 1'b0; use_v = 1'b0; wu_v = 1'b0; sh_v = 1'b0; rd_v = 1'b0;
        rd_p1_v = 1'b0; owner_p1_v = 1'b0;
        sh_sl_v = 4'd0; sh_sr_v = 2'd0; cval_v = '0; wval_v = '0; res_val_v = '0;
        b_v = '0; owner_b_v = '0; sh_idx_v = '0; res_rdy_v = 1'b0;
        pref_ok_v = d0_h1_ok_c;

        for (int unsigned e = 0; e < DSP_EXTRA_ISS; e++) begin
          ent_v  = d0_hx_ent[e];
          meta_v = d0_hx_meta[e];
          for (int unsigned sc = 0; sc < 3; sc++) begin
            if (sc == 0) begin
              use_v = 1'b1; is_x0_v = ent_v.s1_x0; is_co_v = ent_v.s1_const;
              cval_v = d0_hx_s1_cval[e]; wu_v = hx_wu_hit1[e]; wval_v = hx_wu_val1[e];
              sh_v = hx_sh1[e]; sh_sl_v = hx_sh1_slot[e]; sh_sr_v = hx_sh1_src[e];
              rd_v = hx_rd1[e]; rd_p1_v = hx_rd1_p1[e]; b_v = hx_bank1[e];
            end else if (sc == 1) begin
              use_v = 1'b1; is_x0_v = ent_v.s2_x0; is_co_v = ent_v.s2_const;
              cval_v = d0_hx_s2_cval[e]; wu_v = hx_wu_hit2[e]; wval_v = hx_wu_val2[e];
              sh_v = hx_sh2[e]; sh_sl_v = hx_sh2_slot[e]; sh_sr_v = hx_sh2_src[e];
              rd_v = hx_rd2[e]; rd_p1_v = hx_rd2_p1[e]; b_v = hx_bank2[e];
            end else begin
              use_v = meta_v.uses_rs3; is_x0_v = ent_v.s3_x0; is_co_v = ent_v.s3_const;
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
                res_val_v = (sh_sr_v == 2'd0) ? d0_s1_val_sel : ((sh_sr_v == 2'd1) ? d0_s2_val_sel : d0_s3_val_sel);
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
                          ? prf_rsp2_data_a[owner_b_v]
                          : prf_rsp_data_a[owner_b_v];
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
                        ? prf_rsp2_data_a[b_v]
                        : prf_rsp_data_a[b_v];
            end

            if (sc == 0) begin d0_hx_s1_rdy[e] = res_rdy_v; d0_hx_s1_val[e] = res_val_v; end
            else if (sc == 1) begin d0_hx_s2_rdy[e] = res_rdy_v; d0_hx_s2_val[e] = res_val_v; end
            else begin d0_hx_s3_rdy[e] = res_rdy_v; d0_hx_s3_val[e] = res_val_v; end
          end

          // BUG-UVM-2 fix: require actual ready (incl. prf_rsp_valid) for any
          // already-written operand (`!hx_nwr`) before admitting into D1.
          hx_s1_ok[e]   = hx_nwr1[e] || d0_hx_s1_rdy[e];
          hx_s2_ok[e]   = hx_nwr2[e] || d0_hx_s2_rdy[e];
          hx_s3_ok[e]   = !meta_v.uses_rs3 || hx_nwr3[e] || d0_hx_s3_rdy[e];
          d0_hx_ok_c[e] = pref_ok_v && d0_hx_valid[e] &&
                          ((int'(d1_cnt_q) + int'(e) + 2) < int'(DSP_D1_N)) &&
                          hx_s1_ok[e] && hx_s2_ok[e] && hx_s3_ok[e];
          pref_ok_v     = d0_hx_ok_c[e];
        end
      end
    end else begin : g_no_d0_extra_iss
      assign hx_raw_need1     = '0;
      assign hx_raw_need2     = '0;
      assign hx_raw_need3     = '0;
      assign hx_bank1[0]      = '0;
      assign hx_bank2[0]      = '0;
      assign hx_bank3[0]      = '0;
      assign d0_hx_ent[0]     = '0;
      assign d0_hx_meta[0]    = '0;
      assign d0_hx_s1_cval[0] = '0;
      assign d0_hx_s2_cval[0] = '0;
      assign d0_hx_ok_c       = '0;
      assign d0_hx_s1_rdy     = '0;
      assign d0_hx_s2_rdy     = '0;
      assign d0_hx_s3_rdy     = '0;
      assign d0_hx_s1_val[0]  = '0;
      assign d0_hx_s2_val[0]  = '0;
      assign d0_hx_s3_val[0]  = '0;
    end
  endgenerate

  // Stage D0 -> d1_buf_q admission (strictly from registered d1_cnt_q: zero D1->D0 loop!)
  assign d0_h0_ok_c = d0_head_valid && !recovering && !pflush_valid_i &&
                      (d1_cnt_q < DSP_D1_CNT_W'(DSP_D1_N)) &&
                      s1_value_ok && s2_value_ok && s3_value_ok;
  assign d0_h1_ok_c = !mut_no_pair_c && d0_h0_ok_c && d0_head1_valid &&
                      ((int'(d1_cnt_q) + 1) < int'(DSP_D1_N)) &&
                      d0_h1_s1_ok && d0_h1_s2_ok && d0_h1_s3_ok;

  always_comb begin : d0_push_pack_comb
    logic [DSP_D1_CNT_W-1:0] cnt_v;
    cnt_v = DSP_D1_CNT_W'(d0_h0_ok_c) + DSP_D1_CNT_W'(d0_h1_ok_c);
    d0_enq_s1r_c = '0;
    d0_enq_s2r_c = '0;
    d0_enq_s3r_c = '0;
    for (int unsigned i = 0; i < DSP_D1_N; i++) begin
      d0_enq_ent_c[i] = '0;
      d0_enq_s1v_c[i] = '0;
      d0_enq_s2v_c[i] = '0;
      d0_enq_s3v_c[i] = '0;
    end
    // Contiguous prefix: slot 0 = d0_head, slot 1 = d0_head1, slots 2+e = d0_hx[e]
    d0_enq_ent_c[0] = d0_head;
    d0_enq_s1r_c[0] = d0_s1_val_ready;
    d0_enq_s2r_c[0] = d0_s2_val_ready;
    d0_enq_s3r_c[0] = d0_s3_val_ready;
    d0_enq_s1v_c[0] = d0_head.s1_const ? d0_head_s1_cval
                    : (d0_head.s1_x0 ? {DSP_XLEN{1'b0}} : d0_s1_val_sel);
    d0_enq_s2v_c[0] = d0_head.s2_const ? d0_head_s2_cval
                    : (d0_head.s2_x0 ? {DSP_XLEN{1'b0}} : d0_s2_val_sel);
    d0_enq_s3v_c[0] = (!d0_head_meta.uses_rs3 || d0_head.s3_const || d0_head.s3_x0)
                    ? {DSP_XLEN{1'b0}} : d0_s3_val_sel;

    d0_enq_ent_c[1] = d0_head1;
    d0_enq_s1r_c[1] = d0_h1_s1_rdy;
    d0_enq_s2r_c[1] = d0_h1_s2_rdy;
    d0_enq_s3r_c[1] = d0_h1_s3_rdy;
    d0_enq_s1v_c[1] = d0_h1_s1_val;
    d0_enq_s2v_c[1] = d0_h1_s2_val;
    d0_enq_s3v_c[1] = d0_h1_s3_val;

    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if ((e + 2) < int'(DSP_D1_N)) begin
          d0_enq_ent_c[e + 2] = d0_hx_ent[e];
          d0_enq_s1r_c[e + 2] = d0_hx_s1_rdy[e];
          d0_enq_s2r_c[e + 2] = d0_hx_s2_rdy[e];
          d0_enq_s3r_c[e + 2] = d0_hx_s3_rdy[e];
          d0_enq_s1v_c[e + 2] = d0_hx_s1_val[e];
          d0_enq_s2v_c[e + 2] = d0_hx_s2_val[e];
          d0_enq_s3v_c[e + 2] = d0_hx_s3_val[e];
        end
        cnt_v = cnt_v + DSP_D1_CNT_W'(d0_hx_ok_c[e]);
      end
    end
    d0_push_n_c = cnt_v;
  end

  // --------------------------------------------------------------------------
  // Registered D0 -> D1 pipeline stage (d1_buf_q):
  // Stationary zero-shift circular ring with exact partial-flush & wakeup snoop
  // --------------------------------------------------------------------------
  logic [DSP_D1_CNT_W-1:0] pflush_keep_d1_cnt_c;
  always_comb begin : d1_pflush_comb
    logic [DSP_D1_N-1:0]     dk_p;
    logic [DSP_D1_CNT_W-1:0] dk_pop [0:DSP_D1_N-1];
    dk_p = '0;
    for (int unsigned i = 0; i < DSP_D1_N; i++) dk_pop[i] = '0;
    for (int unsigned i = 0; i < DSP_D1_N; i++) begin
      logic [DSP_D1_IDX_W-1:0] d_slot_v;
      logic [DSP_IDX_W-1:0]    d_ridx_v;
      logic [DSP_OCC_W-1:0]    d_dist_v;
      d_slot_v = d1_head_q + DSP_D1_IDX_W'(i);
      d_ridx_v = d1_ent_q[d_slot_v].id_hi[DSP_RGEN_W +: DSP_IDX_W];
      d_dist_v = (d_ridx_v >= pflush_head_i)
                 ? (DSP_OCC_W'(d_ridx_v) - DSP_OCC_W'(pflush_head_i))
                 : ((DSP_OCC_W'(DSP_ROB_N) - DSP_OCC_W'(pflush_head_i)) + DSP_OCC_W'(d_ridx_v));
      dk_p[i] = (DSP_D1_CNT_W'(i) < d1_cnt_q) && (d_dist_v < pflush_keep_i);
    end
    for (int unsigned lvl = 0; lvl < DSP_D1_LVLS; lvl++) begin
      logic [DSP_D1_N-1:0] dk_next;
      int unsigned stride;
      stride = 1 << lvl;
      dk_next = dk_p;
      for (int unsigned i = 0; i < DSP_D1_N; i++) begin
        if (i >= stride) dk_next[i] = dk_p[i] & dk_p[i - stride];
      end
      dk_p = dk_next;
    end
    for (int unsigned i = 0; i < DSP_D1_N; i++) dk_pop[i] = DSP_D1_CNT_W'(dk_p[i]);
    for (int unsigned lvl = 0; lvl < DSP_D1_LVLS; lvl++) begin
      for (int unsigned j = 0; j < (DSP_D1_N >> (lvl + 1)); j++) begin
        dk_pop[j] = dk_pop[2*j] + dk_pop[2*j + 1];
      end
    end
    pflush_keep_d1_cnt_c = dk_pop[0];
  end

  always_comb begin : d1_snoop_comb
    logic [DSP_XLEN:0] m1, m2, m3;
    logic              d_en;
    for (int unsigned s = 0; s < DSP_D1_N; s++) begin
      d_en = d1_slot_v_q[s] && !recovering;
      m1 = wu_match_fn(d_en && !d1_s1_rdy_q[s], d1_ent_q[s].s1_tag, d1_ent_q[s].s1_gen,
                       wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                       wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
      m2 = wu_match_fn(d_en && !d1_s2_rdy_q[s], d1_ent_q[s].s2_tag, d1_ent_q[s].s2_gen,
                       wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                       wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
      m3 = wu_match_fn(d_en && !d1_s3_rdy_q[s], d1_ent_q[s].s3_tag, d1_ent_q[s].s3_gen,
                       wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                       wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
      d1_wu_hit1[s]    = m1[DSP_XLEN];
      d1_wu_hit2[s]    = m2[DSP_XLEN];
      d1_wu_hit3[s]    = m3[DSP_XLEN];
      d1_s1_rdy_eff[s] = d1_s1_rdy_q[s] || m1[DSP_XLEN];
      d1_s2_rdy_eff[s] = d1_s2_rdy_q[s] || m2[DSP_XLEN];
      d1_s3_rdy_eff[s] = d1_s3_rdy_q[s] || m3[DSP_XLEN];
      d1_s1_val_eff[s] = (!d1_s1_rdy_q[s] && m1[DSP_XLEN]) ? m1[DSP_XLEN-1:0] : d1_s1_val_q[s];
      d1_s2_val_eff[s] = (!d1_s2_rdy_q[s] && m2[DSP_XLEN]) ? m2[DSP_XLEN-1:0] : d1_s2_val_q[s];
      d1_s3_val_eff[s] = (!d1_s3_rdy_q[s] && m3[DSP_XLEN]) ? m3[DSP_XLEN-1:0] : d1_s3_val_q[s];
    end
  end

  always_ff @(posedge clk) begin : d1_ctl_ff
    if (rst || recovering) begin
      d1_cnt_q     <= {DSP_D1_CNT_W{1'b0}};
      d1_head_q    <= {DSP_D1_IDX_W{1'b0}};
      d1_head_h0_q <= {DSP_D1_IDX_W{1'b0}};
      d1_head_h1_q <= DSP_D1_IDX_W'(1);
      for (int unsigned e = 0; e < DSP_EX_SLOT_N; e++) begin
        d1_head_hx_q[e] <= DSP_D1_IDX_W'(e + 2);
      end
      d1_tail_q    <= {DSP_D1_IDX_W{1'b0}};
      d1_slot_v_q  <= '0;
      d1_s1_rdy_q  <= '0;
      d1_s2_rdy_q  <= '0;
      d1_s3_rdy_q  <= '0;
    end else if (pflush_valid_i) begin
      d1_cnt_q  <= pflush_keep_d1_cnt_c;
      d1_tail_q <= d1_head_q + pflush_keep_d1_cnt_c[DSP_D1_IDX_W-1:0];
      for (int unsigned s = 0; s < DSP_D1_N; s++) begin
        logic [DSP_D1_IDX_W-1:0] h_off;
        h_off = DSP_D1_IDX_W'(s) - d1_head_q;
        if ({1'b0, h_off} < pflush_keep_d1_cnt_c) begin
          d1_slot_v_q[s] <= 1'b1;
          d1_s1_rdy_q[s] <= d1_s1_rdy_eff[s];
          d1_s2_rdy_q[s] <= d1_s2_rdy_eff[s];
          d1_s3_rdy_q[s] <= d1_s3_rdy_eff[s];
        end else begin
          d1_slot_v_q[s] <= 1'b0;
          d1_s1_rdy_q[s] <= 1'b0;
          d1_s2_rdy_q[s] <= 1'b0;
          d1_s3_rdy_q[s] <= 1'b0;
        end
      end
    end else begin
      logic [DSP_D1_IDX_W-1:0] next_d1_head_v;
      next_d1_head_v = d1_head_q + d1_pop_n_c[DSP_D1_IDX_W-1:0];
      d1_cnt_q       <= (d1_cnt_q - d1_pop_n_c) + d0_push_n_c;
      d1_head_q      <= next_d1_head_v;
      d1_head_h0_q   <= next_d1_head_v;
      d1_head_h1_q   <= next_d1_head_v + DSP_D1_IDX_W'(1);
      for (int unsigned e = 0; e < DSP_EX_SLOT_N; e++) begin
        d1_head_hx_q[e] <= next_d1_head_v + DSP_D1_IDX_W'(e + 2);
      end
      d1_tail_q <= d1_tail_q + d0_push_n_c[DSP_D1_IDX_W-1:0];
      for (int unsigned s = 0; s < DSP_D1_N; s++) begin
        logic [DSP_D1_IDX_W-1:0] h_off, w_off;
        h_off = DSP_D1_IDX_W'(s) - d1_head_q;
        w_off = DSP_D1_IDX_W'(s) - d1_tail_q;
        if ({1'b0, w_off} < d0_push_n_c) begin
          d1_slot_v_q[s] <= 1'b1;
          d1_s1_rdy_q[s] <= d0_enq_s1r_c[w_off];
          d1_s2_rdy_q[s] <= d0_enq_s2r_c[w_off];
          d1_s3_rdy_q[s] <= d0_enq_s3r_c[w_off];
        end else if (d1_slot_v_q[s] && ({1'b0, h_off} >= d1_pop_n_c)) begin
          d1_slot_v_q[s] <= 1'b1;
          d1_s1_rdy_q[s] <= d1_s1_rdy_eff[s];
          d1_s2_rdy_q[s] <= d1_s2_rdy_eff[s];
          d1_s3_rdy_q[s] <= d1_s3_rdy_eff[s];
        end else begin
          d1_slot_v_q[s] <= 1'b0;
          d1_s1_rdy_q[s] <= 1'b0;
          d1_s2_rdy_q[s] <= 1'b0;
          d1_s3_rdy_q[s] <= 1'b0;
        end
      end
    end
  end

  // Clock-only unreset payload storage for d1_buf_q (guarded by reset d1_slot_v_q)
  always_ff @(posedge clk) begin : d1_pay_ff
    if (!recovering) begin
      for (int unsigned s = 0; s < DSP_D1_N; s++) begin
        logic [DSP_D1_IDX_W-1:0] w_off;
        w_off = DSP_D1_IDX_W'(s) - d1_tail_q;
        if (!pflush_valid_i && ({1'b0, w_off} < d0_push_n_c)) begin
          d1_ent_q[s]    <= d0_enq_ent_c[w_off];
          d1_s1_val_q[s] <= d0_enq_s1v_c[w_off];
          d1_s2_val_q[s] <= d0_enq_s2v_c[w_off];
          d1_s3_val_q[s] <= d0_enq_s3v_c[w_off];
        end else begin
          if (d1_slot_v_q[s] && !d1_s1_rdy_q[s] && d1_wu_hit1[s]) begin
            d1_s1_val_q[s] <= d1_s1_val_eff[s];
          end
          if (d1_slot_v_q[s] && !d1_s2_rdy_q[s] && d1_wu_hit2[s]) begin
            d1_s2_val_q[s] <= d1_s2_val_eff[s];
          end
          if (d1_slot_v_q[s] && !d1_s3_rdy_q[s] && d1_wu_hit3[s]) begin
            d1_s3_val_q[s] <= d1_s3_val_eff[s];
          end
        end
      end
    end
  end

  // --------------------------------------------------------------------------
  // Stage D1: Head/Head1 extraction directly from registered d1_buf_q
  // --------------------------------------------------------------------------
  assign head_valid   = (d1_cnt_q != {DSP_D1_CNT_W{1'b0}});
  assign head         = d1_ent_q[d1_head_h0_q];
  assign head_meta    = ent_meta(head);
  assign head_sys_pay = ent_sys(head);
  assign head_imm     = ent_imm(head);
  assign s1_val_ready = d1_s1_rdy_eff[d1_head_h0_q];
  assign s2_val_ready = d1_s2_rdy_eff[d1_head_h0_q];
  assign s3_val_ready = d1_s3_rdy_eff[d1_head_h0_q];
  assign s1_val_sel   = d1_s1_val_eff[d1_head_h0_q];
  assign s2_val_sel   = d1_s2_val_eff[d1_head_h0_q];
  assign s3_val_sel   = d1_s3_val_eff[d1_head_h0_q];

  assign head1_valid  = (d1_cnt_q > DSP_D1_CNT_W'(1));
  assign head1        = d1_ent_q[d1_head_h1_q];
  assign head1_meta   = ent_meta(head1);
  assign head1_imm    = ent_imm(head1);
  assign h1_s1_rdy    = d1_s1_rdy_eff[d1_head_h1_q];
  assign h1_s2_rdy    = d1_s2_rdy_eff[d1_head_h1_q];
  assign h1_s3_rdy    = d1_s3_rdy_eff[d1_head_h1_q];
  assign h1_s1_val    = d1_s1_val_eff[d1_head_h1_q];
  assign h1_s2_val    = d1_s2_val_eff[d1_head_h1_q];
  assign h1_s3_val    = d1_s3_val_eff[d1_head_h1_q];

  assign head1_is_mem = (head1_meta.class_ == mosaic_uop_pkg::UOP_LOAD) ||
                        (head1_meta.class_ == mosaic_uop_pkg::UOP_STORE);
  assign head1_is_sys = head1.sys || head1.vec;
`ifdef MOSAIC_DISPATCH_MUTANT_H1_NO_CTRL
  assign head1_is_ctrl = (head1_meta.class_ == mosaic_uop_pkg::UOP_BRANCH);
`endif

  logic                 h1_mem_offer_base_c;
  logic                 h1_agu_enq_k0_c, h1_agu_enq_k12_c;
  logic [DSP_CLS_W-1:0] h1_cls_sp_c [0:2];
  logic [2:0]           h1_sl1_sp_c;
  logic [2:0]           h1_ok_sp_c;
  logic [1:0]           h0_clu_k_c;

  // Wave 20B.2: Speculative 3-way carry-select on `head`'s cluster outcome
  // (`k=0: !ins_ok_cluster`, `k=1: clu0`, `k=2: clu1`) for DSP_CLUSTERS==2 so
  // h1 + hx cluster/mem routing executes in parallel with `u_steer`!
  assign h0_clu_k_c = !ins_ok_cluster ? 2'd0 : (fab_cluster_eff[0] ? 2'd2 : 2'd1);

  always_comb begin : h1_cluster_sel_comb
    logic                 picked_v;
    logic                 h1_s1_loc_v, h1_s2_loc_v, h1_prod_v;
    logic [DSP_CLS_W-1:0] h1_prod_c, h1_pref_c, cand_c, sh1_pref_v, sh1_alt_v;
    logic                 h1_base_ok_v;

    picked_v       = 1'b0;
    cand_c         = '0;
    sh1_pref_v     = '0;
    sh1_alt_v      = '0;
    h1_cluster_eff = head1.cluster;
    h1_uses_ins1   = 1'b0;
    for (int unsigned k = 0; k < 3; k++) begin
      h1_cls_sp_c[k] = head1.cluster;
      h1_sl1_sp_c[k] = 1'b0;
      h1_ok_sp_c[k]  = 1'b0;
    end
`ifdef MOSAIC_DISPATCH_MUTANT_H1_NO_CTRL
    h1_base_ok_v = (fab_sched_mode == 2'd0) &&
                   head1_valid && !recovering && !pflush_valid_i && !head1_is_mem &&
                   !head1_is_sys && !head1_is_ctrl;
`else
    h1_base_ok_v = (fab_sched_mode == 2'd0) &&
                   head1_valid && !recovering && !pflush_valid_i && !head1_is_mem &&
                   !head1_is_sys &&
                   (fast_disp_en_i || (head1_meta.class_ != mosaic_uop_pkg::UOP_BRANCH));
`endif

`ifndef MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER
    if (DSP_CLUSTERS == 2) begin
      for (int unsigned k = 0; k < 3; k++) begin
        logic                 hk_goes_v;
        logic [DSP_CLS_W-1:0] hk_cls_v, c_v, sp_v, sa_v, alt_v;
        logic                 sl1_v, rdy_v;
        hk_goes_v = (k != 0);
        hk_cls_v  = (k == 2) ? DSP_CLS1_SAFE : {DSP_CLS_W{1'b0}};
        c_v       = head1.cluster;
        sl1_v     = 1'b0;
        sp_v      = '0;
        sa_v      = '0;
        alt_v     = '0;
        if (fast_disp_en_i &&
            ((head1_meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
             (head1_meta.class_ == mosaic_uop_pkg::UOP_BRANCH))) begin
          if (hk_goes_v && (head1.cluster == hk_cls_v)) begin
            alt_v = (hk_cls_v == {DSP_CLS_W{1'b0}}) ? DSP_CLS1_SAFE : {DSP_CLS_W{1'b0}};
            if (!DSP_DUAL_CLU_INS || mut_no_pair_c || c_ins_ready[alt_v]) begin
              c_v = alt_v;
            end else if (c_ins1_ready[head1.cluster]) begin
              c_v   = head1.cluster;
              sl1_v = 1'b1;
            end else begin
              c_v = alt_v;
            end
          end else if (DSP_DUAL_CLU_INS && !mut_no_pair_c &&
                       !c_ins_ready[head1.cluster] && hk_goes_v && c_ins1_ready[hk_cls_v]) begin
            c_v   = hk_cls_v;
            sl1_v = 1'b1;
          end
        end else if (DSP_DUAL_FPMD && fast_disp_en_i && (fab_sched_mode == 2'd0) && !mut_no_pair_c &&
                     ((head1_meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                      (head1_meta.class_ == mosaic_uop_pkg::UOP_FP))) begin
          sp_v = (hk_goes_v && (hk_cls_v == {DSP_CLS_W{1'b0}})) ? DSP_CLS1_SAFE
               : ((hk_goes_v && (hk_cls_v == DSP_CLS1_SAFE)) ? {DSP_CLS_W{1'b0}}
               : (fpmd_rr_q ? DSP_CLS1_SAFE : {DSP_CLS_W{1'b0}}));
          sa_v = (sp_v == {DSP_CLS_W{1'b0}}) ? DSP_CLS1_SAFE : {DSP_CLS_W{1'b0}};
          if ((!hk_goes_v || (hk_cls_v != sp_v)) &&
              c_ins_ready[sp_v] && !((sp_v == DSP_CLS1_SAFE) && clu1_blocked)) begin
            c_v   = sp_v;
            sl1_v = 1'b0;
          end else if ((!hk_goes_v || (hk_cls_v != sa_v)) &&
                       c_ins_ready[sa_v] && !((sa_v == DSP_CLS1_SAFE) && clu1_blocked)) begin
            c_v   = sa_v;
            sl1_v = 1'b0;
          end else if (DSP_DUAL_CLU_INS && hk_goes_v && (hk_cls_v == sp_v) &&
                       c_ins1_ready[sp_v] && !((sp_v == DSP_CLS1_SAFE) && clu1_blocked)) begin
            c_v   = sp_v;
            sl1_v = 1'b1;
          end else if (DSP_DUAL_CLU_INS && hk_goes_v && (hk_cls_v == sa_v) &&
                       c_ins1_ready[sa_v] && !((sa_v == DSP_CLS1_SAFE) && clu1_blocked)) begin
            c_v   = sa_v;
            sl1_v = 1'b1;
          end
        end else if (DSP_DUAL_CLU_INS && fast_disp_en_i && !mut_no_pair_c &&
                     ((head1_meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                      (head1_meta.class_ == mosaic_uop_pkg::UOP_FP)) &&
                     hk_goes_v && (hk_cls_v == {DSP_CLS_W{1'b0}}) && c_ins1_ready[0]) begin
          c_v   = {DSP_CLS_W{1'b0}};
          sl1_v = 1'b1;
        end
        rdy_v = (sl1_v ? c_ins1_ready[c_v] : c_ins_ready[c_v]) &&
                !((c_v == DSP_CLS1_SAFE) && clu1_blocked);
        h1_cls_sp_c[k] = c_v;
        h1_sl1_sp_c[k] = sl1_v;
        h1_ok_sp_c[k]  = h1_base_ok_v && rdy_v &&
                         (!hk_goes_v || (hk_cls_v != c_v) || sl1_v);
      end
      h1_cluster_eff = (h0_clu_k_c == 2'd2) ? h1_cls_sp_c[2]
                     : ((h0_clu_k_c == 2'd1) ? h1_cls_sp_c[1] : h1_cls_sp_c[0]);
      h1_uses_ins1   = (h0_clu_k_c == 2'd2) ? h1_sl1_sp_c[2]
                     : ((h0_clu_k_c == 2'd1) ? h1_sl1_sp_c[1] : h1_sl1_sp_c[0]);
    end else begin
      h1_s1_loc_v    = !head1.s1_x0 && !head1.s1_const && tag_cluster_valid_q[head1.s1_tag];
      h1_s2_loc_v    = !head1.s2_x0 && !head1.s2_const && tag_cluster_valid_q[head1.s2_tag];
      h1_prod_v      = h1_s1_loc_v || h1_s2_loc_v;
      h1_prod_c      = h1_s1_loc_v ? tag_cluster_q[head1.s1_tag] : tag_cluster_q[head1.s2_tag];
      h1_pref_c      = ((DSP_CLUSTERS >= 3) && h1_prod_v &&
                        (c_count_i[h1_prod_c] <= (c_count_i[head1.cluster] + 32'd2)))
                     ? h1_prod_c : head1.cluster;
      if (fast_disp_en_i && (DSP_CLUSTERS >= 2) &&
          ((head1_meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
           (head1_meta.class_ == mosaic_uop_pkg::UOP_BRANCH))) begin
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
              cand_c = add_mod_cls_once(head1.cluster, DSP_CLS_W'(off));
              if (!picked_v && (!head_goes_clu || (cand_c != fab_cluster_eff)) && c_ins_ready[cand_c]) begin
                h1_cluster_eff = cand_c;
                picked_v = 1'b1;
              end
            end
            if (!picked_v && DSP_DUAL_CLU_INS) begin
              for (int unsigned off = 0; off < DSP_CLUSTERS; off++) begin
                cand_c = add_mod_cls_once(head1.cluster, DSP_CLS_W'(off));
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
                   ((head1_meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                    (head1_meta.class_ == mosaic_uop_pkg::UOP_FP))) begin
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
                   ((head1_meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                    (head1_meta.class_ == mosaic_uop_pkg::UOP_FP)) &&
                   head_goes_clu && (fab_cluster_eff == {DSP_CLS_W{1'b0}}) && c_ins1_ready[0]) begin
        h1_cluster_eff = {DSP_CLS_W{1'b0}};
        h1_uses_ins1   = 1'b1;
      end else if (DSP_DUAL_CLU_INS && (DSP_CLUSTERS == 1) && fast_disp_en_i && !mut_no_pair_c &&
                   head_goes_clu && c_ins1_ready[0]) begin
        h1_cluster_eff = {DSP_CLS_W{1'b0}};
        h1_uses_ins1   = 1'b1;
      end
    end
`endif
  end
  assign ins_ready1   = (h1_uses_ins1 ? c_ins1_ready[h1_cluster_eff] : c_ins_ready[h1_cluster_eff]) &&
                        !((h1_cluster_eff == DSP_CLS1_SAFE) && clu1_blocked);
`ifndef MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER
  assign h1_ins_ok    = (DSP_CLUSTERS == 2)
                        ? ((h0_clu_k_c == 2'd2) ? h1_ok_sp_c[2]
                           : ((h0_clu_k_c == 2'd1) ? h1_ok_sp_c[1] : h1_ok_sp_c[0]))
`ifdef MOSAIC_DISPATCH_MUTANT_H1_NO_CTRL
                        : ((fab_sched_mode == 2'd0) &&
                           head1_valid && !recovering && !pflush_valid_i && !head1_is_mem &&
                           !head1_is_sys && !head1_is_ctrl &&
                           ins_ready1 &&
                           (!head_goes_clu || (fab_cluster_eff != h1_cluster_eff) || h1_uses_ins1));
`else
                        : ((fab_sched_mode == 2'd0) &&
                           head1_valid && !recovering && !pflush_valid_i && !head1_is_mem &&
                           !head1_is_sys &&
                           (fast_disp_en_i || (head1_meta.class_ != mosaic_uop_pkg::UOP_BRANCH)) &&
                           ins_ready1 &&
                           (!head_goes_clu || (fab_cluster_eff != h1_cluster_eff) || h1_uses_ins1));
`endif
`else
`ifdef MOSAIC_DISPATCH_MUTANT_H1_NO_CTRL
  assign h1_ins_ok    = (fab_sched_mode == 2'd0) &&
                        head1_valid && !recovering && !pflush_valid_i && !head1_is_mem &&
                        !head1_is_sys && !head1_is_ctrl &&
                        ins_ready1 &&
                        (!head_goes_clu || (fab_cluster_eff != h1_cluster_eff) || h1_uses_ins1);
`else
  assign h1_ins_ok    = (fab_sched_mode == 2'd0) &&
                        head1_valid && !recovering && !pflush_valid_i && !head1_is_mem &&
                        !head1_is_sys &&
                        (fast_disp_en_i || (head1_meta.class_ != mosaic_uop_pkg::UOP_BRANCH)) &&
                        ins_ready1 &&
                        (!head_goes_clu || (fab_cluster_eff != h1_cluster_eff) || h1_uses_ins1);
`endif
`endif

  assign head1_is_store  = (head1_meta.class_ == mosaic_uop_pkg::UOP_STORE);
  assign head1_is_atomic = head1_meta.is_amo || head1_meta.is_lr || head1_meta.is_sc ||
                           head1_meta.amo_aq || head1_meta.amo_rl;
  assign head1_is_cbo    = head1_meta.mem_size[2];
  logic h1_early_st_s3_ok_c;
  assign h1_early_st_ok_c = DSP_DUAL_MEM && fast_disp_en_i && head1_is_store &&
                            !head1_is_atomic && !head1_is_cbo &&
                            !head1_meta.fus_st_uses_s3 &&
                            !head1_meta.fus_st_alu_data &&
                            !(head1_meta.fus_st_br && ((head1_meta.fus_br_s1_sel == 2'd2) || (head1_meta.fus_br_s2_sel == 2'd2))) &&
                            h1_s1_rdy && !h1_s2_rdy &&
                            !head1.s2_x0 && !head1.s2_const;
  assign h1_early_st_s3_ok_c = DSP_DUAL_MEM && fast_disp_en_i && head1_is_store &&
                               !head1_is_atomic && !head1_is_cbo &&
                               head1_meta.fus_st_uses_s3 &&
                               h1_s1_rdy && h1_s2_rdy && !h1_s3_rdy &&
                               !head1.s3_x0 && !head1.s3_const;
  assign h1_mem_offer_base_c = !mut_no_pair_c && fast_disp_en_i && (fab_sched_mode == 2'd0) &&
                               agu_lsq_empty_c && !head_agu_enq_c &&
                               head1_valid && !recovering && !pflush_valid_i &&
                               head1_is_mem && !head1_is_sys &&
                               !head1_is_atomic && !head1_is_cbo &&
                               h1_s1_rdy &&
                               ((!head1_is_store && (head1_meta.fus_shamt == 2'd0) && !head1_meta.fus_ld_br && !head1_meta.fus_ld_post_alu) ||
                                (h1_s2_rdy || h1_early_st_ok_c)) &&
                               (!(head1_meta.fus_st_uses_s3 || head1_meta.fus_st_post_alu || head1_meta.fus_st_br) ||
                                (h1_s3_rdy || h1_early_st_s3_ok_c));
  assign h1_mem_offer_c  = ins_ok_cluster && h1_mem_offer_base_c;
  assign h1_mem2_offer_c = DSP_DUAL_MEM && !mut_no_pair_c && fast_disp_en_i &&
                           (fab_sched_mode == 2'd0) &&
                           agu_lsq_empty_c && !head_agu_enq_c &&
                           mem_ins_offer &&
                           !(head_meta.is_amo || head_meta.is_lr || head_meta.is_sc ||
                             head_meta.amo_aq || head_meta.amo_rl || head_meta.mem_size[2]) &&
                           head1_valid && !recovering && !pflush_valid_i &&
                           head1_is_mem && !head1_is_sys &&
                           !head1_is_atomic && !head1_is_cbo &&
                           !head1_meta.fus_ld_aux_wb &&
                           h1_s1_rdy &&
                           ((!head1_is_store && (head1_meta.fus_shamt == 2'd0) && !head1_meta.fus_ld_br && !head1_meta.fus_ld_post_alu) ||
                            (h1_s2_rdy || h1_early_st_ok_c)) &&
                           (!(head1_meta.fus_st_uses_s3 || head1_meta.fus_st_post_alu || head1_meta.fus_st_br) ||
                            (h1_s3_rdy || h1_early_st_s3_ok_c));
  assign h1_agu_enq_k0_c = agu_en_c && head1_valid && !recovering && !pflush_valid_i &&
                           head1_is_mem && !head1_is_sys && !head1_is_atomic && !head1_is_cbo &&
                           !h1_mem2_offer_c &&
                           ((int'(agu_cnt_q) + int'(head_agu_enq_c)) < int'(DSP_AGU_N));
  assign h1_agu_enq_k12_c = agu_en_c && head1_valid && !recovering && !pflush_valid_i &&
                            head1_is_mem && !head1_is_sys && !head1_is_atomic && !head1_is_cbo &&
                            !h1_mem_offer_base_c &&
                            (int'(agu_cnt_q) < int'(DSP_AGU_N));
  assign h1_agu_enq_c    = ins_ok_cluster ? h1_agu_enq_k12_c : h1_agu_enq_k0_c;
  assign h1_agu_room_c   = (int'(agu_cnt_q) + int'(head_agu_do_c)) < int'(DSP_AGU_N);
  assign h1_agu_fall_c   = DSP_WIDE_OOO && agu_en_c && head1_valid && !recovering && !pflush_valid_i &&
                           head1_is_mem && !head1_is_sys && !head1_is_atomic && !head1_is_cbo &&
                           ((h1_mem_offer_c && !mem_ins_ready) || (h1_mem2_offer_c && !mem_ins2_ready)) &&
                           h1_agu_room_c;
  assign h1_agu_do_c     = (h1_agu_enq_c && h1_agu_room_c) || h1_agu_fall_c;
  assign head1_fire      = mut_no_pair_c ? 1'b0 :
                           (head_fire && (h1_ins_ok || (h1_mem_offer_c && mem_ins_ready) ||
                                          (h1_mem2_offer_c && mem_ins2_ready) || h1_agu_do_c));

  // --------------------------------------------------------------------------
  // Stage D1 extra N-wide issue-insert slots (slots 2 .. DSP_MAX_ISSUE-1)
  // --------------------------------------------------------------------------
  generate
    if (DSP_EXTRA_ISS > 0) begin : g_extra_iss
      localparam int unsigned DSP_EX_POW2 = (DSP_EXTRA_ISS <= 1) ? 1 : (1 << $clog2(DSP_EXTRA_ISS));
      localparam int unsigned DSP_EX_LVLS = (DSP_EX_POW2 <= 1) ? 0 : $clog2(DSP_EX_POW2);

      logic [DSP_EX_SLOT_N-1:0]  hx_valid;

      // Direct extraction from registered d1_buf_q (+ wakeup-snooped values/readiness)
      always_comb begin : d1_hx_extract_comb
        disp_ent_t                 ent_v;
        /* verilator lint_off UNUSEDSIGNAL */
        mosaic_uop_pkg::uop_meta_t meta_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic                      e_s1_loc_v, e_s2_loc_v, e_prod_v;
        logic [DSP_CLS_W-1:0]      e_prod_c;
        logic [DSP_D1_IDX_W-1:0]   slot_v;

        ent_v = '0; meta_v = '0;
        e_s1_loc_v = 1'b0; e_s2_loc_v = 1'b0; e_prod_v = 1'b0; e_prod_c = '0;
        slot_v = '0;

        for (int unsigned e = 0; e < DSP_EXTRA_ISS; e++) begin
          slot_v        = d1_head_hx_q[e];
          ent_v         = d1_ent_q[slot_v];
          meta_v        = ent_meta(ent_v);
          hx_ent[e]     = ent_v;
          hx_meta[e]    = meta_v;
          hx_imm[e]     = ent_imm(ent_v);
          hx_s1_rdy[e]  = d1_s1_rdy_eff[slot_v];
          hx_s2_rdy[e]  = d1_s2_rdy_eff[slot_v];
          hx_s3_rdy[e]  = d1_s3_rdy_eff[slot_v];
          hx_s1_val[e]  = d1_s1_val_eff[slot_v];
          hx_s2_val[e]  = d1_s2_val_eff[slot_v];
          hx_s3_val[e]  = d1_s3_val_eff[slot_v];

          e_s1_loc_v    = !ent_v.s1_x0 && !ent_v.s1_const && tag_cluster_valid_q[ent_v.s1_tag];
          e_s2_loc_v    = !ent_v.s2_x0 && !ent_v.s2_const && tag_cluster_valid_q[ent_v.s2_tag];
          e_prod_v      = e_s1_loc_v || e_s2_loc_v;
          e_prod_c      = e_s1_loc_v ? tag_cluster_q[ent_v.s1_tag] : tag_cluster_q[ent_v.s2_tag];
          hx_pref_c[e]  = ((DSP_CLUSTERS >= 3) && e_prod_v &&
                           (c_count_i[e_prod_c] <= (c_count_i[ent_v.cluster] + 32'd2)))
                        ? e_prod_c : ent_v.cluster;

          hx_valid[e]   = (int'(d1_cnt_q) > int'(e + 2)) && fast_disp_en_i &&
                          (fab_sched_mode == 2'd0) && !recovering && !pflush_valid_i && !mut_no_pair_c;
          hx_is_mem[e]  = (meta_v.class_ == mosaic_uop_pkg::UOP_LOAD) ||
                          (meta_v.class_ == mosaic_uop_pkg::UOP_STORE);
          hx_is_store[e]= (meta_v.class_ == mosaic_uop_pkg::UOP_STORE);
        end
      end

      // Phase B1 (Wave 20B.2 unified single-pass cluster routing & LSU offer):
      // Computes cluster assignment ONCE (removing the duplicate Phase B2
      // cluster search completely!). Under DSP_CLUSTERS==2, speculates all 3
      // head-cluster hypotheses in parallel with `u_steer` and selects via 3:1 mux.
      logic [DSP_EX_SLOT_N-1:0] hx_clu_ok_c, hx_agu_enq;

      always_comb begin : hx_route_mem_comb
        logic [DSP_EX_SLOT_N-1:0] sp_clu_ok   [0:2];
        logic [DSP_EX_SLOT_N-1:0] sp_clu_sl1  [0:2];
        logic [DSP_CLS_W-1:0]     sp_clu_sel  [0:2][0:DSP_EX_SLOT_N-1];
        logic [DSP_EX_SLOT_N-1:0] sp_mem1     [0:2];
        logic [DSP_EX_SLOT_N-1:0] sp_mem2     [0:2];
        logic [DSP_EX_SLOT_N-1:0] sp_mem3     [0:2];
        logic [DSP_EX_SLOT_N-1:0] sp_agu      [0:2];
        /* verilator lint_off UNUSEDSIGNAL */
        disp_ent_t                 ent_v;
        mosaic_uop_pkg::uop_meta_t meta_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [1:0]                clu_cnt_v [0:DSP_CLUSTERS-1];
        logic [1:0]                mem_cnt_v, ld_cnt_v, st_cnt_v;
        logic                      mem0_serial_v, prefix_ok_v, agu_active_v;
        logic [DSP_AGU_CNT_W-1:0]  agu_occ_v;
        logic                      is_sys_v, is_atomic_v, is_cbo_v, is_shared_v;
        logic                      clu_found_v, clu_slot1_v;
        logic [DSP_CLS_W-1:0]      clu_sel_v, cand_c, sh_pref_c, sh_alt_c, e_pref_c;
        logic                      e_early_st_v, e_early_st_s3_v;
        logic                      h0_mem_v, h0_agu_v, h1_ok_v, h1_m1_v, h1_m2_v, h1_agu_v;
        logic [DSP_CLS_W-1:0]      h1_cls_v;
        int unsigned               n_cases;

        ent_v = '0; meta_v = '0;
        mem_cnt_v = 2'd0; ld_cnt_v = 2'd0; st_cnt_v = 2'd0;
        mem0_serial_v = 1'b0; prefix_ok_v = 1'b0; agu_active_v = 1'b0; agu_occ_v = '0;
        is_sys_v = 1'b0; is_atomic_v = 1'b0; is_cbo_v = 1'b0; is_shared_v = 1'b0;
        clu_found_v = 1'b0; clu_slot1_v = 1'b0; clu_sel_v = '0; cand_c = '0;
        sh_pref_c = '0; sh_alt_c = '0; e_pref_c = '0;
        e_early_st_v = 1'b0; e_early_st_s3_v = 1'b0;
        h0_mem_v = 1'b0; h0_agu_v = 1'b0; h1_ok_v = 1'b0; h1_m1_v = 1'b0; h1_m2_v = 1'b0; h1_agu_v = 1'b0;
        h1_cls_v = '0;
        for (int unsigned c = 0; c < DSP_CLUSTERS; c++) clu_cnt_v[c] = 2'd0;
        for (int unsigned k = 0; k < 3; k++) begin
          sp_clu_ok[k]  = '0;
          sp_clu_sl1[k] = '0;
          sp_mem1[k]    = '0;
          sp_mem2[k]    = '0;
          sp_mem3[k]    = '0;
          sp_agu[k]     = '0;
          for (int unsigned e = 0; e < DSP_EX_SLOT_N; e++) sp_clu_sel[k][e] = '0;
        end

`ifndef MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER
        n_cases = (DSP_CLUSTERS == 2) ? 3 : 1;
`else
        n_cases = 1;
`endif
        for (int unsigned k = 0; k < 3; k++) begin
          if (k < n_cases) begin
            for (int unsigned c = 0; c < DSP_CLUSTERS; c++) clu_cnt_v[c] = 2'd0;
            if (n_cases == 3) begin
              if (k == 1) clu_cnt_v[0] = 2'd1;
              else if (k == 2) clu_cnt_v[DSP_CLS1_SAFE] = 2'd1;
              h0_mem_v = (k == 0) ? mem_ins_offer   : 1'b0;
              h0_agu_v = (k == 0) ? head_agu_enq_c  : 1'b0;
              h1_ok_v  = h1_ok_sp_c[k];
              h1_cls_v = h1_cls_sp_c[k];
              h1_m1_v  = (k != 0) ? h1_mem_offer_base_c : 1'b0;
              h1_m2_v  = (k == 0) ? h1_mem2_offer_c     : 1'b0;
              h1_agu_v = (k == 0) ? h1_agu_enq_k0_c     : h1_agu_enq_k12_c;
              if (((k != 0) || h0_mem_v || h0_agu_v) && h1_ok_v && !mut_no_pair_c) begin
                clu_cnt_v[h1_cls_v] = clu_cnt_v[h1_cls_v] + 2'd1;
              end
              prefix_ok_v = !mut_no_pair_c &&
                            ((((k != 0) || h0_agu_v) && (h1_ok_v || h1_m1_v || h1_agu_v)) ||
                             (h0_mem_v && (h1_ok_v || h1_m2_v || h1_agu_v)));
            end else begin
              if (ins_ok_cluster) clu_cnt_v[fab_cluster_eff] = 2'd1;
              h0_mem_v = mem_ins_offer;
              h0_agu_v = head_agu_enq_c;
              h1_ok_v  = h1_ins_ok;
              h1_cls_v = h1_cluster_eff;
              h1_m1_v  = h1_mem_offer_c;
              h1_m2_v  = h1_mem2_offer_c;
              h1_agu_v = h1_agu_enq_c;
              if ((ins_ok_cluster || h0_mem_v || h0_agu_v) && h1_ok_v && !mut_no_pair_c) begin
                clu_cnt_v[h1_cls_v] = clu_cnt_v[h1_cls_v] + 2'd1;
              end
              prefix_ok_v = !mut_no_pair_c &&
                            (((ins_ok_cluster || h0_agu_v) && (h1_ok_v || h1_m1_v || h1_agu_v)) ||
                             (h0_mem_v && (h1_ok_v || h1_m2_v || h1_agu_v)));
            end

            mem_cnt_v     = 2'd0;
            ld_cnt_v      = 2'd0;
            st_cnt_v      = 2'd0;
            mem0_serial_v = 1'b0;
            if (h0_mem_v) begin
              mem_cnt_v     = h1_m2_v ? 2'd2 : 2'd1;
              ld_cnt_v      = 2'(!head_is_store) + (h1_m2_v ? 2'(!head1_is_store) : 2'd0);
              st_cnt_v      = 2'(head_is_store)  + (h1_m2_v ? 2'(head1_is_store)  : 2'd0);
              mem0_serial_v = head_meta.is_amo || head_meta.is_lr || head_meta.is_sc ||
                              head_meta.amo_aq || head_meta.amo_rl || head_meta.mem_size[2];
            end else if (h1_m1_v) begin
              mem_cnt_v     = 2'd1;
              ld_cnt_v      = 2'(!head1_is_store);
              st_cnt_v      = 2'(head1_is_store);
              mem0_serial_v = 1'b0;
            end
            agu_active_v = !agu_lsq_empty_c || h0_agu_v || h1_agu_v;
            agu_occ_v    = agu_cnt_q + DSP_AGU_CNT_W'(h0_agu_v) + DSP_AGU_CNT_W'(h1_agu_v);

            for (int unsigned e = 0; e < DSP_EXTRA_ISS; e++) begin
              ent_v       = hx_ent[e];
              meta_v      = hx_meta[e];
              is_sys_v    = ent_v.sys || ent_v.vec;
              is_atomic_v = meta_v.is_amo || meta_v.is_lr || meta_v.is_sc ||
                            meta_v.amo_aq || meta_v.amo_rl;
              is_cbo_v    = meta_v.mem_size[2];
              is_shared_v = (meta_v.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
                            (meta_v.class_ == mosaic_uop_pkg::UOP_FP);
              sp_clu_ok[k][e]  = 1'b0;
              sp_clu_sl1[k][e] = 1'b0;
              sp_clu_sel[k][e] = ent_v.cluster;
              sp_mem1[k][e]    = 1'b0;
              sp_mem2[k][e]    = 1'b0;
              sp_mem3[k][e]    = 1'b0;
              sp_agu[k][e]     = 1'b0;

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
                  end else if ((meta_v.class_ == mosaic_uop_pkg::UOP_ALU) ||
                               (meta_v.class_ == mosaic_uop_pkg::UOP_BRANCH)) begin
                    e_pref_c = hx_pref_c[e];
                    if ((clu_cnt_v[e_pref_c] == 2'd0) && c_ins_ready[e_pref_c]) begin
                      clu_found_v = 1'b1;
                      clu_sel_v   = e_pref_c;
                    end else if ((clu_cnt_v[ent_v.cluster] == 2'd0) && c_ins_ready[ent_v.cluster]) begin
                      clu_found_v = 1'b1;
                      clu_sel_v   = ent_v.cluster;
                    end else begin
                      for (int unsigned off = 1; off < DSP_CLUSTERS; off++) begin
                        cand_c = add_mod_cls_once(ent_v.cluster, DSP_CLS_W'(off));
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
                          cand_c = add_mod_cls_once(ent_v.cluster, DSP_CLS_W'(off));
                          if (!clu_found_v && (clu_cnt_v[cand_c] == 2'd1) && c_ins1_ready[cand_c]) begin
                            clu_found_v = 1'b1;
                            clu_slot1_v = 1'b1;
                            clu_sel_v   = cand_c;
                          end
                        end
                      end
                    end
                  end
                  if (prefix_ok_v && clu_found_v) begin
                    sp_clu_ok[k][e]      = 1'b1;
                    sp_clu_sl1[k][e]     = clu_slot1_v;
                    sp_clu_sel[k][e]     = clu_sel_v;
                    clu_cnt_v[clu_sel_v] = clu_cnt_v[clu_sel_v] + 2'd1;
                  end else begin
                    prefix_ok_v = 1'b0;
                  end
                end else begin
                  e_early_st_v = DSP_DUAL_MEM && fast_disp_en_i && hx_is_store[e] &&
                                 !is_atomic_v && !is_cbo_v &&
                                 !meta_v.fus_st_uses_s3 &&
                                 !meta_v.fus_st_alu_data &&
                                 !(meta_v.fus_st_br && ((meta_v.fus_br_s1_sel == 2'd2) || (meta_v.fus_br_s2_sel == 2'd2))) &&
                                 hx_s1_rdy[e] && !hx_s2_rdy[e] &&
                                 !ent_v.s2_x0 && !ent_v.s2_const;
                  e_early_st_s3_v = DSP_DUAL_MEM && fast_disp_en_i && hx_is_store[e] &&
                                    !is_atomic_v && !is_cbo_v &&
                                    meta_v.fus_st_uses_s3 &&
                                    hx_s1_rdy[e] && hx_s2_rdy[e] && !hx_s3_rdy[e] &&
                                    !ent_v.s3_x0 && !ent_v.s3_const;
                  if (prefix_ok_v && !agu_active_v && !is_atomic_v && !is_cbo_v &&
                      hx_s1_rdy[e] &&
                      ((!hx_is_store[e] && (meta_v.fus_shamt == 2'd0) && !meta_v.fus_ld_br && !meta_v.fus_ld_post_alu) ||
                       (hx_s2_rdy[e] || e_early_st_v)) &&
                      (!(meta_v.fus_st_uses_s3 || meta_v.fus_st_post_alu || meta_v.fus_st_br) ||
                       (hx_s3_rdy[e] || e_early_st_s3_v)) &&
                      ((mem_cnt_v == 2'd0) ||
                       (DSP_DUAL_MEM && (mem_cnt_v == 2'd1) && !mem0_serial_v && !meta_v.fus_ld_aux_wb) ||
                       (DSP_LSU_2L1S && (mem_cnt_v == 2'd2) && !mem0_serial_v && !meta_v.fus_ld_aux_wb &&
                        ((!hx_is_store[e] && (ld_cnt_v < 2'd2)) ||
                         (hx_is_store[e]  && (st_cnt_v == 2'd0)))))) begin
                    if (mem_cnt_v == 2'd0) begin
                      sp_mem1[k][e] = 1'b1;
                      mem_cnt_v     = 2'd1;
                    end else if (mem_cnt_v == 2'd1) begin
                      sp_mem2[k][e] = 1'b1;
                      mem_cnt_v     = 2'd2;
                    end else begin
                      sp_mem3[k][e] = 1'b1;
                      mem_cnt_v     = 2'd3;
                    end
                    if (hx_is_store[e]) st_cnt_v = st_cnt_v + 2'd1;
                    else                ld_cnt_v = ld_cnt_v + 2'd1;
                  end else if (agu_en_c && prefix_ok_v && !is_atomic_v && !is_cbo_v &&
                               (int'(agu_occ_v) < int'(DSP_AGU_N))) begin
                    sp_agu[k][e] = 1'b1;
                    agu_active_v = 1'b1;
                    agu_occ_v    = agu_occ_v + DSP_AGU_CNT_W'(1);
                  end else begin
                    prefix_ok_v = 1'b0;
                  end
                end
              end else begin
                prefix_ok_v = 1'b0;
              end
            end
          end
        end

        if (n_cases == 3) begin
          hx_clu_ok_c   = (h0_clu_k_c == 2'd2) ? sp_clu_ok[2]  : ((h0_clu_k_c == 2'd1) ? sp_clu_ok[1]  : sp_clu_ok[0]);
          hx_clu_slot1  = (h0_clu_k_c == 2'd2) ? sp_clu_sl1[2] : ((h0_clu_k_c == 2'd1) ? sp_clu_sl1[1] : sp_clu_sl1[0]);
          hx_mem_offer  = (h0_clu_k_c == 2'd2) ? sp_mem1[2]    : ((h0_clu_k_c == 2'd1) ? sp_mem1[1]    : sp_mem1[0]);
          hx_mem2_offer = (h0_clu_k_c == 2'd2) ? sp_mem2[2]    : ((h0_clu_k_c == 2'd1) ? sp_mem2[1]    : sp_mem2[0]);
          hx_mem3_offer = (h0_clu_k_c == 2'd2) ? sp_mem3[2]    : ((h0_clu_k_c == 2'd1) ? sp_mem3[1]    : sp_mem3[0]);
          hx_agu_enq    = (h0_clu_k_c == 2'd2) ? sp_agu[2]     : ((h0_clu_k_c == 2'd1) ? sp_agu[1]     : sp_agu[0]);
          for (int unsigned e = 0; e < DSP_EXTRA_ISS; e++) begin
            hx_cluster_eff[e] = (h0_clu_k_c == 2'd2) ? sp_clu_sel[2][e]
                              : ((h0_clu_k_c == 2'd1) ? sp_clu_sel[1][e] : sp_clu_sel[0][e]);
          end
        end else begin
          hx_clu_ok_c   = sp_clu_ok[0];
          hx_clu_slot1  = sp_clu_sl1[0];
          hx_mem_offer  = sp_mem1[0];
          hx_mem2_offer = sp_mem2[0];
          hx_mem3_offer = sp_mem3[0];
          hx_agu_enq    = sp_agu[0];
          for (int unsigned e = 0; e < DSP_EXTRA_ISS; e++) begin
            hx_cluster_eff[e] = sp_clu_sel[0][e];
          end
        end
      end

      // Phase B2: Flat 2-gate prefix fire acknowledgment (ZERO duplicate cluster search!).
      always_comb begin : hx_fire_comb
        logic                 prefix_fire_v, efire_v;
        logic                 e_ord_mem_v, e_dir_fire_v, e_want_agu_v, e_agu_ok_v;
        int unsigned          agu_used_v;
        logic [DSP_CNT_W-1:0] pop_tree [0:DSP_EX_POW2-1];

        for (int unsigned i = 0; i < DSP_EX_POW2; i++) pop_tree[i] = '0;
        prefix_fire_v = head1_fire;
        efire_v       = 1'b0;
        e_ord_mem_v   = 1'b0;
        e_dir_fire_v  = 1'b0;
        e_want_agu_v  = 1'b0;
        e_agu_ok_v    = 1'b0;
        agu_used_v    = int'(agu_cnt_q) + int'(head_agu_do_c) + int'(head1_fire && h1_agu_do_c);
        hx_clu_fire   = '0;
        hx_agu_do     = '0;
        hx_fire       = '0;

        for (int unsigned e = 0; e < DSP_EXTRA_ISS; e++) begin
          hx_clu_fire[e] = prefix_fire_v && hx_clu_ok_c[e];
          if (!hx_is_mem[e]) begin
            efire_v = hx_clu_fire[e];
          end else begin
            e_ord_mem_v  = !hx_ent[e].sys && !hx_ent[e].vec &&
                           !hx_meta[e].is_amo && !hx_meta[e].is_lr && !hx_meta[e].is_sc &&
                           !hx_meta[e].amo_aq && !hx_meta[e].amo_rl && !hx_meta[e].mem_size[2];
            e_dir_fire_v = (hx_mem_offer[e]  && mem_ins_ready)  ||
                           (hx_mem2_offer[e] && mem_ins2_ready) ||
                           (hx_mem3_offer[e] && mem_ins3_ready);
            e_want_agu_v = hx_agu_enq[e] ||
                           (DSP_WIDE_OOO && agu_en_c && e_ord_mem_v &&
                            (hx_mem_offer[e] || hx_mem2_offer[e] || hx_mem3_offer[e]) && !e_dir_fire_v);
            e_agu_ok_v   = e_want_agu_v && (agu_used_v < int'(DSP_AGU_N));
            efire_v      = prefix_fire_v && (e_dir_fire_v || e_agu_ok_v);
            hx_agu_do[e] = prefix_fire_v && !e_dir_fire_v && e_agu_ok_v;
            if (hx_agu_do[e]) agu_used_v = agu_used_v + 1;
          end
          hx_fire[e]    = efire_v;
          prefix_fire_v = efire_v;
          pop_tree[e]   = DSP_CNT_W'(efire_v);
        end
        // Balanced O(log N) popcount tree for hx_pop_n.
        for (int lvl = 0; lvl < int'(DSP_EX_LVLS); lvl++) begin
          for (int j = 0; j < int'(DSP_EX_POW2 >> (lvl + 1)); j++) begin
            pop_tree[j] = pop_tree[2*j] + pop_tree[2*j + 1];
          end
        end
        hx_pop_n = pop_tree[0];
      end
    end else begin : g_no_extra_iss
      assign hx_ent[0]       = '0;
      assign hx_meta[0]      = '0;
      assign hx_imm[0]       = '0;
      assign hx_pref_c[0]    = '0;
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
      assign hx_mem3_offer   = '0;
      assign hx_agu_do       = '0;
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

  assign head_is_mem = (head_meta.class_ == mosaic_uop_pkg::UOP_LOAD) ||
                       (head_meta.class_ == mosaic_uop_pkg::UOP_STORE);
  assign head_is_store = (head_meta.class_ == mosaic_uop_pkg::UOP_STORE);
  assign head_is_sys = head.sys || head.vec;
  assign head_is_ord_mem = head_is_mem && !head_is_sys &&
                           !head_meta.is_amo && !head_meta.is_lr &&
                           !head_meta.is_sc && !head_meta.amo_aq && !head_meta.amo_rl &&
                           !head_meta.mem_size[2];
  assign agu_en_c        = DSP_AGU_EN && fast_disp_en_i && (fab_sched_mode == 2'd0) && !mut_no_pair_c;
  assign agu_lsq_empty_c = DSP_WIDE_OOO ? (agu_unalloc_cnt_q == {DSP_AGU_CNT_W{1'b0}})
                                        : (agu_cnt_q == {DSP_AGU_CNT_W{1'b0}});

  function automatic void dsp_agu_pick_first(
      input  logic [DSP_AGU_N-1:0]     mask,
      output logic                     found,
      output logic [DSP_AGU_IDX_W-1:0] idx
  );
    logic [DSP_AGU_N-1:0]     lvl_v;
    logic [DSP_AGU_IDX_W-1:0] lvl_i [0:DSP_AGU_N-1];
    begin
      for (int unsigned k = 0; k < DSP_AGU_N; k++) begin
        lvl_v[k] = mask[k];
        lvl_i[k] = DSP_AGU_IDX_W'(k);
      end
      for (int unsigned s = 0; s < DSP_AGU_IDX_W; s++) begin
        int unsigned step;
        step = 1 << s;
        for (int unsigned k = 0; k < DSP_AGU_N; k += (2 * step)) begin
          if (!lvl_v[k] && lvl_v[k + step]) begin
            lvl_v[k] = 1'b1;
            lvl_i[k] = lvl_i[k + step];
          end
        end
      end
      found = lvl_v[0];
      idx   = lvl_i[0];
    end
  endfunction

  function automatic void dsp_agu_pick_first_circ(
      input  logic [DSP_AGU_N-1:0]     phys_m,
      input  logic [DSP_AGU_N-1:0]     ge_head_m,
      output logic                     found,
      output logic [DSP_AGU_IDX_W-1:0] phys_idx
  );
    logic                     hi_f, lo_f;
    logic [DSP_AGU_IDX_W-1:0] hi_i, lo_i;
    begin
      dsp_agu_pick_first(phys_m & ge_head_m,  hi_f, hi_i);
      dsp_agu_pick_first(phys_m & ~ge_head_m, lo_f, lo_i);
      found    = hi_f || lo_f;
      phys_idx = hi_f ? hi_i : lo_i;
    end
  endfunction

  function automatic void dsp_agu_pick_first2_circ(
      input  logic [DSP_AGU_N-1:0]     phys_m,
      input  logic [DSP_AGU_N-1:0]     ge_head_m,
      output logic                     found0,
      output logic [DSP_AGU_IDX_W-1:0] idx0,
      output logic                     found1,
      output logic [DSP_AGU_IDX_W-1:0] idx1
  );
    logic [DSP_AGU_N-1:0] rem_m;
    begin
      dsp_agu_pick_first_circ(phys_m, ge_head_m, found0, idx0);
      rem_m = phys_m;
      if (found0) rem_m[idx0] = 1'b0;
      dsp_agu_pick_first_circ(rem_m, ge_head_m, found1, idx1);
    end
  endfunction

  function automatic logic dsp_agu_early_lsq_elig(
      input logic is_store_v,
      input logic fus_ld_br_v,
      input logic fus_ld_aux_wb_v,
      input logic fus_ld_post_alu_v
  );
    begin
      // Early LSQ reservation applies strictly to pure loads: stores with base
      // ready (s2 data pending) already allocate immediately via agu*_early_st_ok
      // with addr_valid=1, while stores with unknown base stay in the 16-entry
      // agu_q so u_sq never holds addr_valid=0 entries (zero late-alias replay
      // storms and 100% preservation of u_sq's non-faulting store contract).
      dsp_agu_early_lsq_elig = !is_store_v && !fus_ld_br_v &&
                               !fus_ld_aux_wb_v && !fus_ld_post_alu_v;
    end
  endfunction

  // Wave 20B / 26-1: Zero-shift stationary circular ring AGU reservation queue with
  // decoupled in-order LSQ allocation cursor (agu_aptr_q) and OoO wakeup pickers.
  logic [DSP_AGU_IDX_W-1:0] agu_eff_aptr_c;
  logic [DSP_AGU_CNT_W-1:0] agu_eff_acnt_c;
  assign agu_eff_aptr_c = DSP_WIDE_OOO ? agu_aptr_q        : agu_head_q;
  assign agu_eff_acnt_c = DSP_WIDE_OOO ? agu_unalloc_cnt_q : agu_cnt_q;

  always_comb begin : agu_q_snoop_comb
    logic [DSP_XLEN:0]        m1, m2, m3;
    logic                     a_en;
    logic [DSP_AGU_IDX_W-1:0] h_idx;
    for (int unsigned a = 0; a < DSP_AGU_N; a++) begin
      a_en = agu_en_c && agu_slot_v_q[a];
      m1 = wu_match_fn(a_en && !agu_s1_rdy_q[a], agu_ent_q[a].s1_tag, agu_ent_q[a].s1_gen,
                       wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                       wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
      m2 = wu_match_fn(a_en && !agu_s2_rdy_q[a], agu_ent_q[a].s2_tag, agu_ent_q[a].s2_gen,
                       wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                       wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
      m3 = wu_match_fn(a_en && !agu_s3_rdy_q[a], agu_ent_q[a].s3_tag, agu_ent_q[a].s3_gen,
                       wu_v_bus, wu_t_bus, wu_g_bus, wu_d_bus,
                       wux_valid_i, wux_tag_i, wux_gen_i, wux_val_i);
      agu_wu_hit1[a]    = m1[DSP_XLEN];
      agu_wu_hit2[a]    = m2[DSP_XLEN];
      agu_wu_hit3[a]    = m3[DSP_XLEN];
      agu_s1_rdy_eff[a] = agu_s1_rdy_q[a] || m1[DSP_XLEN];
      agu_s2_rdy_eff[a] = agu_s2_rdy_q[a] || m2[DSP_XLEN];
      agu_s3_rdy_eff[a] = agu_s3_rdy_q[a] || m3[DSP_XLEN];
      agu_s1_val_eff[a] = (!agu_s1_rdy_q[a] && m1[DSP_XLEN]) ? m1[DSP_XLEN-1:0] : agu_s1_val_q[a];
      agu_s2_val_eff[a] = (!agu_s2_rdy_q[a] && m2[DSP_XLEN]) ? m2[DSP_XLEN-1:0] : agu_s2_val_q[a];
      agu_s3_val_eff[a] = (!agu_s3_rdy_q[a] && m3[DSP_XLEN]) ? m3[DSP_XLEN-1:0] : agu_s3_val_q[a];
    end
    agu0_ent_c = agu_ent_q[agu_eff_aptr_c];
    agu1_ent_c = agu_ent_q[agu_eff_aptr_c + DSP_AGU_IDX_W'(1)];
    agu2_ent_c = agu_ent_q[agu_eff_aptr_c + DSP_AGU_IDX_W'(2)];
    for (int unsigned h = 0; h < 3; h++) begin
      h_idx               = agu_eff_aptr_c + DSP_AGU_IDX_W'(h);
      agu_h_s1_rdy_c[h]   = agu_s1_rdy_eff[h_idx];
      agu_h_s2_rdy_c[h]   = agu_s2_rdy_eff[h_idx];
      agu_h_s3_rdy_c[h]   = agu_s3_rdy_eff[h_idx];
      agu_h_s1_val_c[h]   = agu_s1_val_eff[h_idx];
      agu_h_s2_val_c[h]   = agu_s2_val_eff[h_idx];
      agu_h_s3_val_c[h]   = agu_s3_val_eff[h_idx];
    end
  end

  assign agu0_is_store = agu0_ent_c.is_store;
  assign agu1_is_store = agu1_ent_c.is_store;
  assign agu2_is_store = agu2_ent_c.is_store;
  assign agu0_early_st_ok = agu0_is_store &&
                            !agu0_ent_c.fus_st_uses_s3 &&
                            !agu0_ent_c.fus_st_alu_data &&
                            !(agu0_ent_c.fus_st_br &&
                              ((agu0_ent_c.fus_br_s1_sel == 2'd2) ||
                               (agu0_ent_c.fus_br_s2_sel == 2'd2))) &&
                            agu_h_s1_rdy_c[0] && !agu_h_s2_rdy_c[0] &&
                            !agu0_ent_c.s2_noreg;
  assign agu0_early_st_s3_ok = agu0_is_store &&
                               agu0_ent_c.fus_st_uses_s3 &&
                               agu_h_s1_rdy_c[0] && agu_h_s2_rdy_c[0] && !agu_h_s3_rdy_c[0] &&
                               !agu0_ent_c.s3_noreg;
  assign agu0_full_rdy_c     = agu_h_s1_rdy_c[0] &&
                               ((!agu0_is_store && (agu0_ent_c.fus_shamt == 2'd0) &&
                                 !agu0_ent_c.fus_ld_br && !agu0_ent_c.fus_ld_post_alu) ||
                                agu_h_s2_rdy_c[0] || agu0_early_st_ok) &&
                               (!(agu0_ent_c.fus_st_uses_s3 ||
                                  agu0_ent_c.fus_st_post_alu ||
                                  agu0_ent_c.fus_st_br) ||
                                agu_h_s3_rdy_c[0] || agu0_early_st_s3_ok);
  assign agu0_early_lsq_ok_c = DSP_WIDE_OOO && early_lsq_en_i &&
                               dsp_agu_early_lsq_elig(agu0_ent_c.is_store,
                                                      agu0_ent_c.fus_ld_br,
                                                      agu0_ent_c.fus_ld_aux_wb,
                                                      agu0_ent_c.fus_ld_post_alu);
  assign agu0_addr_valid_c   = agu0_full_rdy_c;
  assign agu0_mem_offer      = agu_en_c && (agu_eff_acnt_c != {DSP_AGU_CNT_W{1'b0}}) &&
                               !recovering && !pflush_valid_i &&
                               (agu0_full_rdy_c || agu0_early_lsq_ok_c);

  assign agu1_early_st_ok = DSP_DUAL_MEM && agu1_is_store &&
                            !agu1_ent_c.fus_st_uses_s3 &&
                            !agu1_ent_c.fus_st_alu_data &&
                            !(agu1_ent_c.fus_st_br &&
                              ((agu1_ent_c.fus_br_s1_sel == 2'd2) ||
                               (agu1_ent_c.fus_br_s2_sel == 2'd2))) &&
                            agu_h_s1_rdy_c[1] && !agu_h_s2_rdy_c[1] &&
                            !agu1_ent_c.s2_noreg;
  assign agu1_early_st_s3_ok = DSP_DUAL_MEM && agu1_is_store &&
                               agu1_ent_c.fus_st_uses_s3 &&
                               agu_h_s1_rdy_c[1] && agu_h_s2_rdy_c[1] && !agu_h_s3_rdy_c[1] &&
                               !agu1_ent_c.s3_noreg;
  assign agu1_full_rdy_c     = agu_h_s1_rdy_c[1] &&
                               ((!agu1_is_store && (agu1_ent_c.fus_shamt == 2'd0) &&
                                 !agu1_ent_c.fus_ld_br && !agu1_ent_c.fus_ld_post_alu) ||
                                agu_h_s2_rdy_c[1] || agu1_early_st_ok) &&
                               (!(agu1_ent_c.fus_st_uses_s3 ||
                                  agu1_ent_c.fus_st_post_alu ||
                                  agu1_ent_c.fus_st_br) ||
                                agu_h_s3_rdy_c[1] || agu1_early_st_s3_ok);
  assign agu1_early_lsq_ok_c = DSP_WIDE_OOO && early_lsq_en_i &&
                               dsp_agu_early_lsq_elig(agu1_ent_c.is_store,
                                                      agu1_ent_c.fus_ld_br,
                                                      agu1_ent_c.fus_ld_aux_wb,
                                                      agu1_ent_c.fus_ld_post_alu);
  assign agu1_addr_valid_c   = agu1_full_rdy_c;
  assign agu1_mem2_offer     = DSP_DUAL_MEM && agu0_mem_offer &&
                               (agu_eff_acnt_c >= DSP_AGU_CNT_W'(2)) &&
                               !agu1_ent_c.fus_ld_aux_wb &&
                               (agu1_full_rdy_c || agu1_early_lsq_ok_c);

  assign agu2_early_st_ok = DSP_LSU_2L1S && agu2_is_store &&
                            !agu2_ent_c.fus_st_uses_s3 &&
                            !agu2_ent_c.fus_st_alu_data &&
                            !(agu2_ent_c.fus_st_br &&
                              ((agu2_ent_c.fus_br_s1_sel == 2'd2) ||
                               (agu2_ent_c.fus_br_s2_sel == 2'd2))) &&
                            agu_h_s1_rdy_c[2] && !agu_h_s2_rdy_c[2] &&
                            !agu2_ent_c.s2_noreg;
  assign agu2_early_st_s3_ok = DSP_LSU_2L1S && agu2_is_store &&
                               agu2_ent_c.fus_st_uses_s3 &&
                               agu_h_s1_rdy_c[2] && agu_h_s2_rdy_c[2] && !agu_h_s3_rdy_c[2] &&
                               !agu2_ent_c.s3_noreg;
  // Asymmetric 3-LSU (2 Load + 1 Store): allow {L+L+S, L+S+L, S+L+L} strictly.
  assign agu2_2l1s_ok        = ((2'(!agu0_is_store) + 2'(!agu1_is_store) + 2'(!agu2_is_store)) == 2'd2);
  assign agu2_full_rdy_c     = agu_h_s1_rdy_c[2] &&
                               ((!agu2_is_store && (agu2_ent_c.fus_shamt == 2'd0) &&
                                 !agu2_ent_c.fus_ld_br && !agu2_ent_c.fus_ld_post_alu) ||
                                agu_h_s2_rdy_c[2] || agu2_early_st_ok) &&
                               (!(agu2_ent_c.fus_st_uses_s3 ||
                                  agu2_ent_c.fus_st_post_alu ||
                                  agu2_ent_c.fus_st_br) ||
                                agu_h_s3_rdy_c[2] || agu2_early_st_s3_ok);
  assign agu2_early_lsq_ok_c = DSP_WIDE_OOO && early_lsq_en_i &&
                               dsp_agu_early_lsq_elig(agu2_ent_c.is_store,
                                                      agu2_ent_c.fus_ld_br,
                                                      agu2_ent_c.fus_ld_aux_wb,
                                                      agu2_ent_c.fus_ld_post_alu);
  assign agu2_addr_valid_c   = agu2_full_rdy_c;
  assign agu2_mem3_offer     = DSP_LSU_2L1S && agu1_mem2_offer &&
                               (agu_eff_acnt_c >= DSP_AGU_CNT_W'(3)) &&
                               agu2_2l1s_ok &&
                               !agu2_ent_c.fus_ld_aux_wb &&
                               (agu2_full_rdy_c || agu2_early_lsq_ok_c);

  assign agu0_fire     = agu0_mem_offer && mem_ins_ready;
  assign agu1_fire     = agu0_fire && agu1_mem2_offer && mem_ins2_ready;
  assign agu2_fire     = agu1_fire && agu2_mem3_offer && mem_ins3_ready;
  assign agu_alloc_n_c = DSP_AGU_CNT_W'(agu0_fire) + DSP_AGU_CNT_W'(agu1_fire) + DSP_AGU_CNT_W'(agu2_fire);

  // Out-of-order AGU wakeup & fill picker (up to 2 Loads + 1 Store per cycle)
  logic                     agu_ld_f0_v_c, agu_ld_f1_v_c, agu_st_f0_v_c, agu_st_f0_fire_c;
  logic [DSP_AGU_IDX_W-1:0] agu_ld_f0_idx_c, agu_ld_f1_idx_c, agu_st_f0_idx_c;
  logic [DSP_AGU_N-1:0]     agu_alloc_next_c, agu_done_next_c;

  always_comb begin : agu_ooo_fill_comb
    logic [DSP_AGU_N-1:0] ld_rdy_m, st_rdy_m;
    logic                 wait_v, addr_rdy_v;
    ld_rdy_m         = '0;
    st_rdy_m         = '0;
    wait_v           = 1'b0;
    addr_rdy_v       = 1'b0;
    agu_ld_f0_v_c    = 1'b0;
    agu_ld_f1_v_c    = 1'b0;
    agu_st_f0_v_c    = 1'b0;
    agu_ld_f0_idx_c  = '0;
    agu_ld_f1_idx_c  = '0;
    agu_st_f0_idx_c  = '0;
    if (DSP_WIDE_OOO) begin
      for (int unsigned s = 0; s < DSP_AGU_N; s++) begin
        wait_v     = agu_en_c && !recovering && !pflush_valid_i &&
                     agu_slot_v_q[s] && agu_alloc_q[s] && !agu_done_q[s];
        addr_rdy_v = agu_s1_rdy_eff[s] &&
                     ((agu_ent_q[s].fus_shamt == 2'd0) || agu_s2_rdy_eff[s]);
        ld_rdy_m[s] = wait_v && !agu_ent_q[s].is_store && addr_rdy_v;
        st_rdy_m[s] = wait_v &&  agu_ent_q[s].is_store && addr_rdy_v;
      end
      dsp_agu_pick_first2_circ(ld_rdy_m, agu_ge_head_q,
                               agu_ld_f0_v_c, agu_ld_f0_idx_c,
                               agu_ld_f1_v_c, agu_ld_f1_idx_c);
      dsp_agu_pick_first_circ(st_rdy_m, agu_ge_head_q,
                              agu_st_f0_v_c, agu_st_f0_idx_c);
    end
  end

  assign agu_st_f0_fire_c = agu_st_f0_v_c && agu_st_fill_ready_i;

  always_comb begin : agu_next_state_pop_comb
    logic p0_v, p1_v, p2_v, p3_v;
    p0_v = 1'b0; p1_v = 1'b0; p2_v = 1'b0; p3_v = 1'b0;
    agu_alloc_next_c = agu_alloc_q;
    agu_done_next_c  = agu_done_q;
    if (agu0_fire) begin
      agu_alloc_next_c[agu_eff_aptr_c] = 1'b1;
      if (agu0_addr_valid_c) agu_done_next_c[agu_eff_aptr_c] = 1'b1;
    end
    if (agu1_fire) begin
      agu_alloc_next_c[agu_eff_aptr_c + DSP_AGU_IDX_W'(1)] = 1'b1;
      if (agu1_addr_valid_c) agu_done_next_c[agu_eff_aptr_c + DSP_AGU_IDX_W'(1)] = 1'b1;
    end
    if (agu2_fire) begin
      agu_alloc_next_c[agu_eff_aptr_c + DSP_AGU_IDX_W'(2)] = 1'b1;
      if (agu2_addr_valid_c) agu_done_next_c[agu_eff_aptr_c + DSP_AGU_IDX_W'(2)] = 1'b1;
    end
    if (DSP_WIDE_OOO) begin
      if (agu_ld_f0_v_c)    agu_done_next_c[agu_ld_f0_idx_c] = 1'b1;
      if (agu_ld_f1_v_c)    agu_done_next_c[agu_ld_f1_idx_c] = 1'b1;
      if (agu_st_f0_fire_c) agu_done_next_c[agu_st_f0_idx_c] = 1'b1;

      p0_v = (agu_cnt_q >= DSP_AGU_CNT_W'(1)) && agu_done_next_c[agu_head_q];
      p1_v = p0_v && (agu_cnt_q >= DSP_AGU_CNT_W'(2)) && agu_done_next_c[agu_head_q + DSP_AGU_IDX_W'(1)];
      p2_v = p1_v && (agu_cnt_q >= DSP_AGU_CNT_W'(3)) && agu_done_next_c[agu_head_q + DSP_AGU_IDX_W'(2)];
      p3_v = p2_v && (agu_cnt_q >= DSP_AGU_CNT_W'(4)) && agu_done_next_c[agu_head_q + DSP_AGU_IDX_W'(3)];
      agu_pop_n = DSP_AGU_CNT_W'(p0_v) + DSP_AGU_CNT_W'(p1_v) +
                  DSP_AGU_CNT_W'(p2_v) + DSP_AGU_CNT_W'(p3_v);
    end else begin
      agu_pop_n = agu_alloc_n_c;
    end
  end

  logic [DSP_AGU_CNT_W-1:0] pflush_keep_agu_cnt_c;
  always_comb begin
    logic [DSP_AGU_N-1:0]     ak_p;
    logic [DSP_AGU_CNT_W-1:0] ak_pop [0:DSP_AGU_N-1];
    ak_p = '0;
    for (int unsigned a = 0; a < DSP_AGU_N; a++) begin
      logic [DSP_AGU_IDX_W-1:0] a_slot_v;
      logic [DSP_IDX_W-1:0]     a_ridx_v;
      logic [DSP_OCC_W-1:0]     a_dist_v;
      a_slot_v = agu_head_q + DSP_AGU_IDX_W'(a);
      a_ridx_v = agu_ent_q[a_slot_v].id_hi[DSP_RGEN_W +: DSP_IDX_W];
      a_dist_v = (a_ridx_v >= pflush_head_i)
                 ? (DSP_OCC_W'(a_ridx_v) - DSP_OCC_W'(pflush_head_i))
                 : ((DSP_OCC_W'(DSP_ROB_N) - DSP_OCC_W'(pflush_head_i)) + DSP_OCC_W'(a_ridx_v));
      ak_p[a] = (DSP_AGU_CNT_W'(a) < agu_cnt_q) && (a_dist_v < pflush_keep_i);
    end
    // Balanced O(log N) prefix-AND (DSP_AGU_N = 8 -> 3 levels).
    for (int unsigned lvl = 0; lvl < DSP_AGU_IDX_W; lvl++) begin
      logic [DSP_AGU_N-1:0] ak_next;
      int unsigned stride;
      stride = 1 << lvl;
      ak_next = ak_p;
      for (int unsigned a = 0; a < DSP_AGU_N; a++) begin
        if (a >= stride) ak_next[a] = ak_p[a] & ak_p[a - stride];
      end
      ak_p = ak_next;
    end
    for (int unsigned a = 0; a < DSP_AGU_N; a++) ak_pop[a] = DSP_AGU_CNT_W'(ak_p[a]);
    for (int unsigned lvl = 0; lvl < DSP_AGU_IDX_W; lvl++) begin
      for (int unsigned j = 0; j < (DSP_AGU_N >> (lvl + 1)); j++) begin
        ak_pop[j] = ak_pop[2*j] + ak_pop[2*j + 1];
      end
    end
    pflush_keep_agu_cnt_c = ak_pop[0];
  end

  logic [DSP_AGU_CNT_W-1:0] agu_enq_n_c;
  agu_ent_t                 agu_enq_ent_c [0:DSP_AGU_N-1];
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
    if (head_agu_do_c) begin
      agu_enq_ent_c[idx_v[DSP_AGU_IDX_W-1:0]] = ent_to_agu(head);
      agu_enq_s1r_c[idx_v[DSP_AGU_IDX_W-1:0]] = s1_val_ready;
      agu_enq_s2r_c[idx_v[DSP_AGU_IDX_W-1:0]] = s2_val_ready;
      agu_enq_s3r_c[idx_v[DSP_AGU_IDX_W-1:0]] = s3_val_ready;
      agu_enq_s1v_c[idx_v[DSP_AGU_IDX_W-1:0]] = s1_val_sel;
      agu_enq_s2v_c[idx_v[DSP_AGU_IDX_W-1:0]] = s2_val_sel;
      agu_enq_s3v_c[idx_v[DSP_AGU_IDX_W-1:0]] = s3_val_sel;
      idx_v = idx_v + DSP_AGU_CNT_W'(1);
    end
    if (head1_fire && h1_agu_do_c && (int'(idx_v) < int'(DSP_AGU_N))) begin
      agu_enq_ent_c[idx_v[DSP_AGU_IDX_W-1:0]] = ent_to_agu(head1);
      agu_enq_s1r_c[idx_v[DSP_AGU_IDX_W-1:0]] = h1_s1_rdy;
      agu_enq_s2r_c[idx_v[DSP_AGU_IDX_W-1:0]] = h1_s2_rdy;
      agu_enq_s3r_c[idx_v[DSP_AGU_IDX_W-1:0]] = h1_s3_rdy;
      agu_enq_s1v_c[idx_v[DSP_AGU_IDX_W-1:0]] = h1_s1_val;
      agu_enq_s2v_c[idx_v[DSP_AGU_IDX_W-1:0]] = h1_s2_val;
      agu_enq_s3v_c[idx_v[DSP_AGU_IDX_W-1:0]] = h1_s3_val;
      idx_v = idx_v + DSP_AGU_CNT_W'(1);
    end
    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_fire[e] && hx_agu_do[e] && (int'(idx_v) < int'(DSP_AGU_N))) begin
          agu_enq_ent_c[idx_v[DSP_AGU_IDX_W-1:0]] = ent_to_agu(hx_ent[e]);
          agu_enq_s1r_c[idx_v[DSP_AGU_IDX_W-1:0]] = hx_s1_rdy[e];
          agu_enq_s2r_c[idx_v[DSP_AGU_IDX_W-1:0]] = hx_s2_rdy[e];
          agu_enq_s3r_c[idx_v[DSP_AGU_IDX_W-1:0]] = hx_s3_rdy[e];
          agu_enq_s1v_c[idx_v[DSP_AGU_IDX_W-1:0]] = hx_s1_val[e];
          agu_enq_s2v_c[idx_v[DSP_AGU_IDX_W-1:0]] = hx_s2_val[e];
          agu_enq_s3v_c[idx_v[DSP_AGU_IDX_W-1:0]] = hx_s3_val[e];
          idx_v = idx_v + DSP_AGU_CNT_W'(1);
        end
      end
    end
    agu_enq_n_c = idx_v;
  end

  always_ff @(posedge clk) begin : agu_q_ctl_ff
    if (rst || recovering || !agu_en_c) begin
      agu_cnt_q         <= {DSP_AGU_CNT_W{1'b0}};
      agu_unalloc_cnt_q <= {DSP_AGU_CNT_W{1'b0}};
      agu_head_q        <= '0;
      agu_aptr_q        <= '0;
      agu_tail_q        <= '0;
      agu_ge_head_q     <= {DSP_AGU_N{1'b1}};
      agu_slot_v_q      <= '0;
      agu_alloc_q       <= '0;
      agu_done_q        <= '0;
      agu_s1_rdy_q      <= '0;
      agu_s2_rdy_q      <= '0;
      agu_s3_rdy_q      <= '0;
    end else if (pflush_valid_i) begin
      logic [DSP_AGU_CNT_W-1:0] prev_alloc_cnt_v, kept_alloc_cnt_v;
      prev_alloc_cnt_v   = agu_cnt_q - agu_unalloc_cnt_q;
      kept_alloc_cnt_v   = (pflush_keep_agu_cnt_c < prev_alloc_cnt_v)
                           ? pflush_keep_agu_cnt_c : prev_alloc_cnt_v;
      agu_cnt_q          <= pflush_keep_agu_cnt_c;
      agu_tail_q         <= agu_head_q + pflush_keep_agu_cnt_c[DSP_AGU_IDX_W-1:0];
      agu_aptr_q         <= DSP_WIDE_OOO
                            ? (agu_head_q + kept_alloc_cnt_v[DSP_AGU_IDX_W-1:0])
                            : agu_head_q;
      agu_unalloc_cnt_q  <= DSP_WIDE_OOO
                            ? (pflush_keep_agu_cnt_c - kept_alloc_cnt_v)
                            : pflush_keep_agu_cnt_c;
      for (int unsigned s = 0; s < DSP_AGU_N; s++) begin
        logic [DSP_AGU_IDX_W-1:0] h_off;
        h_off = DSP_AGU_IDX_W'(s) - agu_head_q;
        agu_ge_head_q[s] <= (DSP_AGU_IDX_W'(s) >= agu_head_q);
        if ({1'b0, h_off} < pflush_keep_agu_cnt_c) begin
          agu_slot_v_q[s] <= 1'b1;
          agu_s1_rdy_q[s] <= agu_s1_rdy_eff[s];
          agu_s2_rdy_q[s] <= agu_s2_rdy_eff[s];
          agu_s3_rdy_q[s] <= agu_s3_rdy_eff[s];
        end else begin
          agu_slot_v_q[s] <= 1'b0;
          agu_alloc_q[s]  <= 1'b0;
          agu_done_q[s]   <= 1'b0;
          agu_s1_rdy_q[s] <= 1'b0;
          agu_s2_rdy_q[s] <= 1'b0;
          agu_s3_rdy_q[s] <= 1'b0;
        end
      end
    end else begin
      logic [DSP_AGU_IDX_W-1:0] next_agu_head_v;
      next_agu_head_v   = agu_head_q + agu_pop_n[DSP_AGU_IDX_W-1:0];
      agu_cnt_q         <= (agu_cnt_q - agu_pop_n) + agu_enq_n_c;
      agu_head_q        <= next_agu_head_v;
      agu_tail_q        <= agu_tail_q + agu_enq_n_c[DSP_AGU_IDX_W-1:0];
      agu_aptr_q        <= DSP_WIDE_OOO
                           ? (agu_aptr_q + agu_alloc_n_c[DSP_AGU_IDX_W-1:0])
                           : next_agu_head_v;
      agu_unalloc_cnt_q <= DSP_WIDE_OOO
                           ? ((agu_unalloc_cnt_q - agu_alloc_n_c) + agu_enq_n_c)
                           : ((agu_cnt_q - agu_pop_n) + agu_enq_n_c);
      for (int unsigned s = 0; s < DSP_AGU_N; s++) begin
        logic [DSP_AGU_IDX_W-1:0] h_off, w_off;
        h_off = DSP_AGU_IDX_W'(s) - agu_head_q;
        w_off = DSP_AGU_IDX_W'(s) - agu_tail_q;
        agu_ge_head_q[s] <= (DSP_AGU_IDX_W'(s) >= next_agu_head_v);
        if ({1'b0, w_off} < agu_enq_n_c) begin
          agu_slot_v_q[s] <= 1'b1;
          agu_alloc_q[s]  <= 1'b0;
          agu_done_q[s]   <= 1'b0;
          agu_s1_rdy_q[s] <= agu_enq_s1r_c[w_off];
          agu_s2_rdy_q[s] <= agu_enq_s2r_c[w_off];
          agu_s3_rdy_q[s] <= agu_enq_s3r_c[w_off];
        end else if (agu_slot_v_q[s] && ({1'b0, h_off} >= agu_pop_n)) begin
          agu_slot_v_q[s] <= 1'b1;
          agu_alloc_q[s]  <= agu_alloc_next_c[s];
          agu_done_q[s]   <= agu_done_next_c[s];
          agu_s1_rdy_q[s] <= agu_s1_rdy_eff[s];
          agu_s2_rdy_q[s] <= agu_s2_rdy_eff[s];
          agu_s3_rdy_q[s] <= agu_s3_rdy_eff[s];
        end else begin
          agu_slot_v_q[s] <= 1'b0;
          agu_alloc_q[s]  <= 1'b0;
          agu_done_q[s]   <= 1'b0;
          agu_s1_rdy_q[s] <= 1'b0;
          agu_s2_rdy_q[s] <= 1'b0;
          agu_s3_rdy_q[s] <= 1'b0;
        end
      end
    end
  end

  // Stationary zero-shift AGU payload storage: agu_ent_q[s] is written ONLY on
  // enqueue, agu_pidx_q[s] ONLY on early LQ allocation, and agu_s*_val_q[s]
  // ONLY on enqueue or wakeup capture!
  always_ff @(posedge clk) begin : agu_q_pay_ff
    if (agu_en_c && !recovering) begin
      if (DSP_WIDE_OOO && !pflush_valid_i) begin
        if (agu0_fire && !agu0_is_store && !agu0_addr_valid_c) begin
          agu_pidx_q[agu_aptr_q] <= mem_ins_pidx_i;
        end
        if (agu1_fire && !agu1_is_store && !agu1_addr_valid_c) begin
          agu_pidx_q[agu_aptr_q + DSP_AGU_IDX_W'(1)] <= mem_ins2_pidx_i;
        end
        if (agu2_fire && !agu2_is_store && !agu2_addr_valid_c) begin
          agu_pidx_q[agu_aptr_q + DSP_AGU_IDX_W'(2)] <= mem_ins3_pidx_i;
        end
      end
      for (int unsigned s = 0; s < DSP_AGU_N; s++) begin
        logic [DSP_AGU_IDX_W-1:0] w_off;
        w_off = DSP_AGU_IDX_W'(s) - agu_tail_q;
        if (!pflush_valid_i && ({1'b0, w_off} < agu_enq_n_c)) begin
          agu_ent_q[s]    <= agu_enq_ent_c[w_off];
          agu_s1_val_q[s] <= agu_enq_s1v_c[w_off];
          agu_s2_val_q[s] <= agu_enq_s2v_c[w_off];
          agu_s3_val_q[s] <= agu_enq_s3v_c[w_off];
        end else begin
          if (agu_slot_v_q[s] && !agu_s1_rdy_q[s] && agu_wu_hit1[s]) begin
            agu_s1_val_q[s] <= agu_s1_val_eff[s];
          end
          if (agu_slot_v_q[s] && !agu_s2_rdy_q[s] && agu_wu_hit2[s]) begin
            agu_s2_val_q[s] <= agu_s2_val_eff[s];
          end
          if (agu_slot_v_q[s] && !agu_s3_rdy_q[s] && agu_wu_hit3[s]) begin
            agu_s3_val_q[s] <= agu_s3_val_eff[s];
          end
        end
      end
    end
  end

  logic head_early_st_s3_ok_c;
  assign head_early_st_ok_c = fast_disp_en_i && head_is_store &&
                              !head_meta.is_amo && !head_meta.is_lr &&
                              !head_meta.is_sc && !head_meta.amo_aq && !head_meta.amo_rl &&
                              !head_meta.mem_size[2] &&
                              !head_meta.fus_st_uses_s3 &&
                              !head_meta.fus_st_alu_data &&
                              !(head_meta.fus_st_br && ((head_meta.fus_br_s1_sel == 2'd2) || (head_meta.fus_br_s2_sel == 2'd2))) &&
                              s1_val_ready && !s2_val_ready &&
                              !head.s2_x0 && !head.s2_const;
  assign head_early_st_s3_ok_c = fast_disp_en_i && head_is_store &&
                                 !head_meta.is_amo && !head_meta.is_lr &&
                                 !head_meta.is_sc && !head_meta.amo_aq && !head_meta.amo_rl &&
                                 !head_meta.mem_size[2] &&
                                 head_meta.fus_st_uses_s3 &&
                                 s1_val_ready && s2_val_ready && !s3_val_ready &&
                                 !head.s3_x0 && !head.s3_const;

  assign ins_ok_cluster    = head_valid && !recovering && !pflush_valid_i && head_goes_clu &&
                             ins_ready_sel;
  assign mem_ins_offer_raw = head_valid && !recovering && !pflush_valid_i && head_goes_lsu &&
                             (head_is_ord_mem || (agu_cnt_q == {DSP_AGU_CNT_W{1'b0}})) &&
                             s1_val_ready && (s2_val_ready || head_early_st_ok_c) &&
                             (!(head_meta.fus_st_uses_s3 || head_meta.fus_st_post_alu || head_meta.fus_st_br) ||
                              s3_val_ready || head_early_st_s3_ok_c);
  assign mem_ins_offer     = agu_lsq_empty_c && mem_ins_offer_raw;
  assign head_agu_enq_c    = agu_en_c && head_valid && !recovering && !pflush_valid_i &&
                             head_is_ord_mem &&
                             (!agu_lsq_empty_c || !mem_ins_offer_raw) &&
                             (int'(agu_cnt_q) < int'(DSP_AGU_N));
  assign head_agu_fall_c   = DSP_WIDE_OOO && agu_en_c && head_valid && !recovering && !pflush_valid_i &&
                             head_is_ord_mem && mem_ins_offer && !mem_ins_ready &&
                             (int'(agu_cnt_q) < int'(DSP_AGU_N));
  assign head_agu_do_c     = head_agu_enq_c || head_agu_fall_c;
  assign mem_ins_valid         = agu0_mem_offer || mem_ins_offer || h1_mem_offer_c || (|hx_mem_offer);
  assign mem_ins2_valid        = DSP_DUAL_MEM && (agu1_mem2_offer || h1_mem2_offer_c || (|hx_mem2_offer));
  assign mem_ins3_valid        = DSP_LSU_2L1S && (agu2_mem3_offer || (|hx_mem3_offer));
  assign mem_ins_addr_valid_o  = agu0_mem_offer  ? agu0_addr_valid_c : 1'b1;
  assign mem_ins2_addr_valid_o = agu1_mem2_offer ? agu1_addr_valid_c : 1'b1;
  assign mem_ins3_addr_valid_o = agu2_mem3_offer ? agu2_addr_valid_c : 1'b1;
  always_comb begin
    mem_ins3_is_fp = 1'b0;
    if (agu2_mem3_offer) begin
      mem_ins3_is_fp = !agu2_is_store && agu2_ent_c.fp_dst_fp;
    end else if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_mem3_offer[e]) mem_ins3_is_fp = hx_is_mem[e] && !hx_is_store[e] && hx_meta[e].fp_dst_fp;
      end
    end
  end
  always_comb begin
    mem_ins2_is_fp = 1'b0;
    if (agu1_mem2_offer) begin
      mem_ins2_is_fp = !agu1_is_store && agu1_ent_c.fp_dst_fp;
    end else if (h1_mem2_offer_c) begin
      mem_ins2_is_fp = head1_is_mem && !head1_is_store && head1_meta.fp_dst_fp;
    end else if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_mem2_offer[e]) mem_ins2_is_fp = hx_is_mem[e] && !hx_is_store[e] && hx_meta[e].fp_dst_fp;
      end
    end
  end
  always_comb begin
    mem_ins_is_fp = head_is_mem && !head_is_store && head_meta.fp_dst_fp;
    if (agu0_mem_offer) begin
      mem_ins_is_fp = !agu0_is_store && agu0_ent_c.fp_dst_fp;
    end else if (h1_mem_offer_c) begin
      mem_ins_is_fp = head1_is_mem && !head1_is_store && head1_meta.fp_dst_fp;
    end else if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_mem_offer[e]) mem_ins_is_fp = hx_is_mem[e] && !hx_is_store[e] && hx_meta[e].fp_dst_fp;
      end
    end
  end
  assign sys_src1_val   = s1_val_sel;
  assign sys_src2_val   = s2_val_sel;
  assign sys_ins_offer  = (agu_cnt_q == {DSP_AGU_CNT_W{1'b0}}) &&
                          head_valid && !recovering && !pflush_valid_i && head_is_sys &&
                          s1_val_ready && (s2_val_ready ||
                                           !(head_sys_pay.sfence_vma || head_sys_pay.sinval_vma));
  assign sys_ins_valid  = sys_ins_offer;
  assign head_fire      = ins_ok_cluster || (mem_ins_offer && mem_ins_ready) ||
                          head_agu_do_c || (sys_ins_offer && sys_ins_ready);

  // --------------------------------------------------------------------------
  // Insert bus (cluster ports read strictly registered d1_s*_rdy_q/d1_s*_val_q:
  // cuts 14 gates of d1_snoop_comb off c_ins/c_ins1 AND lets mosaic_iq's local
  // cluster bypass (wu2) and same-cycle wakeup fire on exact-cycle matches!)
  // --------------------------------------------------------------------------
  logic [DSP_XLEN-1:0]  c_h0_s1_q_v, c_h0_s2_q_v, c_h0_s3_q_v;
  logic                 c_h0_s1_r_v, c_h0_s2_r_v, c_h0_s3_r_v;
  logic [DSP_XLEN-1:0]  c_h1_s1_q_v, c_h1_s2_q_v, c_h1_s3_q_v;
  logic                 c_h1_s1_r_v, c_h1_s2_r_v, c_h1_s3_r_v;
  assign c_h0_s1_r_v = d1_s1_rdy_q[d1_head_h0_q];
  assign c_h0_s2_r_v = d1_s2_rdy_q[d1_head_h0_q];
  assign c_h0_s3_r_v = d1_s3_rdy_q[d1_head_h0_q];
  assign c_h0_s1_q_v = d1_s1_val_q[d1_head_h0_q];
  assign c_h0_s2_q_v = d1_s2_val_q[d1_head_h0_q];
  assign c_h0_s3_q_v = d1_s3_val_q[d1_head_h0_q];
  assign c_h1_s1_r_v = d1_s1_rdy_q[d1_head_h1_q];
  assign c_h1_s2_r_v = d1_s2_rdy_q[d1_head_h1_q];
  assign c_h1_s3_r_v = d1_s3_rdy_q[d1_head_h1_q];
  assign c_h1_s1_q_v = d1_s1_val_q[d1_head_h1_q];
  assign c_h1_s2_q_v = d1_s2_val_q[d1_head_h1_q];
  assign c_h1_s3_q_v = d1_s3_val_q[d1_head_h1_q];

  logic [DSP_XLEN-1:0]  ins_s1_sel, ins_s2_sel;
`ifdef MOSAIC_FAB_MUTANT_DYN_SWAP_SRC
  assign ins_s1_sel = fab_dyn ? c_h0_s2_q_v : c_h0_s1_q_v;
  assign ins_s2_sel = fab_dyn ? c_h0_s1_q_v : c_h0_s2_q_v;
`else
  assign ins_s1_sel = c_h0_s1_q_v;
  assign ins_s2_sel = c_h0_s2_q_v;
`endif

  always_comb begin
    ins_uop_v     = ent_id(head);
    ins_meta_v    = head_meta;
    ins_imm_v     = head_imm;
    ins_dst_tag_v = head.dst_x0 ? {DSP_TAG_W{1'b0}} : head.dst_tag;
    ins_dst_gen_v = head.dst_x0 ? {DSP_IGEN_W{1'b0}} : head.dst_gen;
  end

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
      mosaic_uop_pkg::uop_meta_t hx_sel_meta_v, hx1_sel_meta_v;
      logic [DSP_XLEN-1:0] hx_sel_imm_v, hx1_sel_imm_v;
      logic        hx_sel_s1_rdy_v, hx_sel_s2_rdy_v, hx_sel_s3_rdy_v;
      logic [DSP_XLEN-1:0] hx_sel_s1_val_v, hx_sel_s2_val_v, hx_sel_s3_val_v;
      logic        hx1_sel_s1_rdy_v, hx1_sel_s2_rdy_v, hx1_sel_s3_rdy_v;
      logic [DSP_XLEN-1:0] hx1_sel_s1_val_v, hx1_sel_s2_val_v, hx1_sel_s3_val_v;
      from_hx_v        = 1'b0;
      from_hx1_v       = 1'b0;
      hx_sel_ent_v     = '0;
      hx1_sel_ent_v    = '0;
      hx_sel_meta_v    = '0;
      hx1_sel_meta_v   = '0;
      hx_sel_imm_v     = '0;
      hx1_sel_imm_v    = '0;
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
              hx_sel_meta_v   = hx_meta[e];
              hx_sel_imm_v    = hx_imm[e];
              hx_sel_s1_rdy_v = d1_s1_rdy_q[d1_head_hx_q[e]];
              hx_sel_s2_rdy_v = d1_s2_rdy_q[d1_head_hx_q[e]];
              hx_sel_s3_rdy_v = d1_s3_rdy_q[d1_head_hx_q[e]];
              hx_sel_s1_val_v = d1_s1_val_q[d1_head_hx_q[e]];
              hx_sel_s2_val_v = d1_s2_val_q[d1_head_hx_q[e]];
              hx_sel_s3_val_v = d1_s3_val_q[d1_head_hx_q[e]];
            end else begin
              from_hx1_v       = 1'b1;
              hx1_sel_ent_v    = hx_ent[e];
              hx1_sel_meta_v   = hx_meta[e];
              hx1_sel_imm_v    = hx_imm[e];
              hx1_sel_s1_rdy_v = d1_s1_rdy_q[d1_head_hx_q[e]];
              hx1_sel_s2_rdy_v = d1_s2_rdy_q[d1_head_hx_q[e]];
              hx1_sel_s3_rdy_v = d1_s3_rdy_q[d1_head_hx_q[e]];
              hx1_sel_s1_val_v = d1_s1_val_q[d1_head_hx_q[e]];
              hx1_sel_s2_val_v = d1_s2_val_q[d1_head_hx_q[e]];
              hx1_sel_s3_val_v = d1_s3_val_q[d1_head_hx_q[e]];
            end
          end
        end
      end

      c_ins_valid[c]     = c_from_h1[c] || from_hx_v ||
                           (ins_ok_cluster && (fab_cluster_eff == DSP_CLS_W'(c)));
      c_ins_uop[c]       = from_hx_v ? ent_id(hx_sel_ent_v) : (c_from_h1[c] ? ent_id(head1) : ins_uop_v);
      c_ins_meta[c]      = from_hx_v ? hx_sel_meta_v : (c_from_h1[c] ? head1_meta : ins_meta_v);
      c_ins_imm[c]       = from_hx_v ? hx_sel_imm_v  : (c_from_h1[c] ? head1_imm  : ins_imm_v);
      c_ins_src1_tag[c]  = from_hx_v ? hx_sel_ent_v.s1_tag : (c_from_h1[c] ? head1.s1_tag : head.s1_tag);
      c_ins_src1_gen[c]  = from_hx_v ? hx_sel_ent_v.s1_gen : (c_from_h1[c] ? head1.s1_gen : head.s1_gen);
      c_ins_src1_ready[c] = from_hx_v ? hx_sel_s1_rdy_v : (c_from_h1[c] ? c_h1_s1_r_v : c_h0_s1_r_v);
      c_ins_src1_val[c]  = from_hx_v ? hx_sel_s1_val_v : (c_from_h1[c] ? c_h1_s1_q_v : ins_s1_sel);
      c_ins_src2_tag[c]  = from_hx_v ? hx_sel_ent_v.s2_tag : (c_from_h1[c] ? head1.s2_tag : head.s2_tag);
      c_ins_src2_gen[c]  = from_hx_v ? hx_sel_ent_v.s2_gen : (c_from_h1[c] ? head1.s2_gen : head.s2_gen);
      c_ins_src2_ready[c] = from_hx_v ? hx_sel_s2_rdy_v : (c_from_h1[c] ? c_h1_s2_r_v : c_h0_s2_r_v);
      c_ins_src2_val[c]  = from_hx_v ? hx_sel_s2_val_v : (c_from_h1[c] ? c_h1_s2_q_v : ins_s2_sel);
      c_ins_src3_tag[c] = from_hx_v ? hx_sel_ent_v.s3_tag : (c_from_h1[c] ? head1.s3_tag : head.s3_tag);
      c_ins_src3_gen[c] = from_hx_v ? hx_sel_ent_v.s3_gen : (c_from_h1[c] ? head1.s3_gen : head.s3_gen);
      c_ins_src3_ready[c] = from_hx_v ? hx_sel_s3_rdy_v : (c_from_h1[c] ? c_h1_s3_r_v : c_h0_s3_r_v);
      c_ins_src3_val[c] = from_hx_v ? hx_sel_s3_val_v : (c_from_h1[c] ? c_h1_s3_q_v : c_h0_s3_q_v);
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
      c_ins1_uop[c]        = from_hx1_v ? ent_id(hx1_sel_ent_v) : ent_id(head1);
      c_ins1_meta[c]       = from_hx1_v ? hx1_sel_meta_v : head1_meta;
      c_ins1_imm[c]        = from_hx1_v ? hx1_sel_imm_v  : head1_imm;
      c_ins1_src1_tag[c]   = from_hx1_v ? hx1_sel_ent_v.s1_tag : head1.s1_tag;
      c_ins1_src1_gen[c]   = from_hx1_v ? hx1_sel_ent_v.s1_gen : head1.s1_gen;
      c_ins1_src1_ready[c] = from_hx1_v ? hx1_sel_s1_rdy_v : c_h1_s1_r_v;
      c_ins1_src1_val[c]   = from_hx1_v ? hx1_sel_s1_val_v : c_h1_s1_q_v;
      c_ins1_src2_tag[c]   = from_hx1_v ? hx1_sel_ent_v.s2_tag : head1.s2_tag;
      c_ins1_src2_gen[c]   = from_hx1_v ? hx1_sel_ent_v.s2_gen : head1.s2_gen;
      c_ins1_src2_ready[c] = from_hx1_v ? hx1_sel_s2_rdy_v : c_h1_s2_r_v;
      c_ins1_src2_val[c]   = from_hx1_v ? hx1_sel_s2_val_v : c_h1_s2_q_v;
      c_ins1_src3_tag[c]   = from_hx1_v ? hx1_sel_ent_v.s3_tag : head1.s3_tag;
      c_ins1_src3_gen[c]   = from_hx1_v ? hx1_sel_ent_v.s3_gen : head1.s3_gen;
      c_ins1_src3_ready[c] = from_hx1_v ? hx1_sel_s3_rdy_v : c_h1_s3_r_v;
      c_ins1_src3_val[c]   = from_hx1_v ? hx1_sel_s3_val_v : c_h1_s3_q_v;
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
          ((head_meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
           (head_meta.class_ == mosaic_uop_pkg::UOP_BRANCH))) begin
        prev_dst_valid_q   <= 1'b1;
        prev_dst_tag_q     <= head.dst_tag;
        prev_dst_gen_q     <= head.dst_gen;
        prev_dst_cluster_q <= fab_cluster_eff;
      end
      if (head1_fire && !head1_is_mem && !head1.sys && !head1.vec &&
          !head1.dst_x0 && (head1.dst_tag != {DSP_TAG_W{1'b0}}) &&
          ((head1_meta.class_ == mosaic_uop_pkg::UOP_ALU) ||
           (head1_meta.class_ == mosaic_uop_pkg::UOP_BRANCH))) begin
        prev_dst_valid_q   <= 1'b1;
        prev_dst_tag_q     <= head1.dst_tag;
        prev_dst_gen_q     <= head1.dst_gen;
        prev_dst_cluster_q <= h1_cluster_eff;
      end
      if (DSP_EXTRA_ISS > 0) begin
        for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
          if (hx_clu_fire[e] && !hx_ent[e].dst_x0 && (hx_ent[e].dst_tag != {DSP_TAG_W{1'b0}}) &&
              ((hx_meta[e].class_ == mosaic_uop_pkg::UOP_ALU) ||
               (hx_meta[e].class_ == mosaic_uop_pkg::UOP_BRANCH))) begin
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
    logic [DSP_XLEN-1:0] idx_v, lhs_v, rhs_v, sum_v;
    idx_v = sh_uw ? {{(DSP_XLEN-32){1'b0}}, s1v[31:0]} : s1v;
    lhs_v = addi_st ? s1v
          : ((shamt == 2'd1) ? (idx_v << 1)
          : ((shamt == 2'd2) ? (idx_v << 2) : (idx_v << 3)));
    rhs_v = addi_st ? {{(DSP_XLEN-12){imm0[11]}}, imm0} : s2v;
    sum_v = (DSP_XLEN == 64) ? dsp_add64_fast(64'(lhs_v), 64'(rhs_v))[DSP_XLEN-1:0] : (lhs_v + rhs_v);
    fus_eff_base = (addi_st || (shamt != 2'd0)) ? sum_v : s1v;
  endfunction

  function automatic logic [DSP_XLEN-1:0] fus_st_alu_fn(
      input logic [DSP_XLEN-1:0] a,
      input logic [11:0]         imm12,
      input mosaic_pkg::alu_op_e op
  );
    logic [DSP_XLEN-1:0] b, add_v;
    logic [31:0]         w_res;
    b     = {{(DSP_XLEN-12){imm12[11]}}, imm12};
    add_v = (DSP_XLEN == 64) ? dsp_add64_fast(64'(a), 64'(b))[DSP_XLEN-1:0] : (a + b);
    case (op)
      mosaic_pkg::ALU_ADD:    fus_st_alu_fn = add_v;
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
      default:                fus_st_alu_fn = add_v;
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

  // Wave 13B-3: Mux operands FIRST and share ONE fus_eff_base + ONE fus_st_alu_fn
  // + ONE fus_st_br_cmp_fn per memory insert port (deletes 5 redundant 64b ALUs).
  always_comb begin : mem_ins_port0_comb
    logic        hx_mem_hit_v;
    /* verilator lint_off UNUSEDSIGNAL */
    disp_ent_t                 hx_mem_ent_v;
    mosaic_uop_pkg::uop_meta_t hx_mem_meta_v;
    agu_ent_t                  sel_m_v;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [DSP_XLEN-1:0]       hx_mem_imm_v;
    logic                      hx_mem_st_v, hx_mem_s2_rdy_v, hx_mem_s3_rdy_v;
    logic [DSP_XLEN-1:0]       hx_mem_s1_v, hx_mem_s2_v, hx_mem_s3_v;
    logic [DSP_XLEN-1:0]       raw_s1_v, raw_s2_v, raw_s3_v, st_alu_v, sel_imm_v;
    logic                      sel_s2_rdy_v, sel_s3_rdy_v;
    logic                      sel_mem_sz2_v, sel_is_amo_v, sel_amo_aq_v, sel_amo_rl_v, sel_is_lr_v, sel_is_sc_v;
    mosaic_pkg::amo_op_e       sel_amo_op_v;

    hx_mem_hit_v    = 1'b0;
    hx_mem_ent_v    = '0;
    hx_mem_meta_v   = '0;
    hx_mem_imm_v    = '0;
    hx_mem_st_v     = 1'b0;
    hx_mem_s2_rdy_v = 1'b0;
    hx_mem_s3_rdy_v = 1'b0;
    hx_mem_s1_v     = '0;
    hx_mem_s2_v     = '0;
    hx_mem_s3_v     = '0;
    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_mem_offer[e]) begin
          hx_mem_hit_v    = 1'b1;
          hx_mem_ent_v    = hx_ent[e];
          hx_mem_meta_v   = hx_meta[e];
          hx_mem_imm_v    = hx_imm[e];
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
      sel_m_v       = agu0_ent_c;
      sel_imm_v     = {{(DSP_XLEN-16){agu0_ent_c.imm16[15]}}, agu0_ent_c.imm16};
      sel_mem_sz2_v = 1'b0;
      sel_is_amo_v  = 1'b0;
      sel_amo_op_v  = mosaic_pkg::amo_op_e'(0);
      sel_amo_aq_v  = 1'b0;
      sel_amo_rl_v  = 1'b0;
      sel_is_lr_v   = 1'b0;
      sel_is_sc_v   = 1'b0;
      raw_s1_v      = agu_h_s1_val_c[0];
      raw_s2_v      = agu_h_s2_val_c[0];
      raw_s3_v      = agu_h_s3_val_c[0];
      sel_s2_rdy_v  = agu_h_s2_rdy_c[0];
      sel_s3_rdy_v  = agu_h_s3_rdy_c[0];
    end else if (hx_mem_hit_v) begin
      sel_m_v       = ent_to_agu(hx_mem_ent_v);
      sel_m_v.is_store = hx_mem_st_v;
      sel_imm_v     = hx_mem_imm_v;
      sel_mem_sz2_v = hx_mem_meta_v.mem_size[2];
      sel_is_amo_v  = hx_mem_meta_v.is_amo;
      sel_amo_op_v  = hx_mem_meta_v.amo_op;
      sel_amo_aq_v  = hx_mem_meta_v.amo_aq;
      sel_amo_rl_v  = hx_mem_meta_v.amo_rl;
      sel_is_lr_v   = hx_mem_meta_v.is_lr;
      sel_is_sc_v   = hx_mem_meta_v.is_sc;
      raw_s1_v      = hx_mem_s1_v;
      raw_s2_v      = hx_mem_s2_v;
      raw_s3_v      = hx_mem_s3_v;
      sel_s2_rdy_v  = hx_mem_s2_rdy_v;
      sel_s3_rdy_v  = hx_mem_s3_rdy_v;
    end else if (h1_mem_offer_c) begin
      sel_m_v       = ent_to_agu(head1);
      sel_m_v.is_store = head1_is_store;
      sel_imm_v     = head1_imm;
      sel_mem_sz2_v = head1_meta.mem_size[2];
      sel_is_amo_v  = head1_meta.is_amo;
      sel_amo_op_v  = head1_meta.amo_op;
      sel_amo_aq_v  = head1_meta.amo_aq;
      sel_amo_rl_v  = head1_meta.amo_rl;
      sel_is_lr_v   = head1_meta.is_lr;
      sel_is_sc_v   = head1_meta.is_sc;
      raw_s1_v      = h1_s1_val;
      raw_s2_v      = h1_s2_val;
      raw_s3_v      = h1_s3_val;
      sel_s2_rdy_v  = h1_s2_rdy;
      sel_s3_rdy_v  = h1_s3_rdy;
    end else begin
      sel_m_v       = ent_to_agu(head);
      sel_m_v.is_store = head_is_store;
      sel_imm_v     = head_imm;
      sel_mem_sz2_v = head_meta.mem_size[2];
      sel_is_amo_v  = head_meta.is_amo;
      sel_amo_op_v  = head_meta.amo_op;
      sel_amo_aq_v  = head_meta.amo_aq;
      sel_amo_rl_v  = head_meta.amo_rl;
      sel_is_lr_v   = head_meta.is_lr;
      sel_is_sc_v   = head_meta.is_sc;
      raw_s1_v      = s1_val_sel;
      raw_s2_v      = s2_val_sel;
      raw_s3_v      = s3_val_sel;
      sel_s2_rdy_v  = s2_val_ready;
      sel_s3_rdy_v  = s3_val_ready;
    end

    st_alu_v               = fus_st_alu_fn(sel_m_v.fus_st_post_alu ? raw_s3_v : raw_s2_v,
                                           sel_m_v.fus_aux_imm12, sel_m_v.alu_op);
    mem_ins_is_store       = sel_m_v.is_store;
    mem_ins_id             = {sel_m_v.id_hi, {DSP_UOP_W{1'b0}}};
    mem_ins_base           = fus_eff_base(raw_s1_v, raw_s2_v, sel_m_v.fus_shamt,
                                          sel_m_v.fus_sh_uw,
                                          sel_m_v.fus_addi_st, sel_m_v.fus_aux_imm12);
    mem_ins_imm            = sel_imm_v;
    mem_ins_size           = {sel_mem_sz2_v, sel_m_v.mem_size};
    mem_ins_signed         = sel_m_v.mem_signed;
    mem_ins_is_amo         = sel_is_amo_v;
    mem_ins_amo_op         = sel_amo_op_v;
    mem_ins_amo_aq         = sel_amo_aq_v;
    mem_ins_amo_rl         = sel_amo_rl_v;
    mem_ins_is_lr          = sel_is_lr_v;
    mem_ins_is_sc          = sel_is_sc_v;
    mem_ins_data           = sel_m_v.fus_st_alu_data ? st_alu_v
                             : (sel_m_v.fus_st_uses_s3 ? raw_s3_v : raw_s2_v);
    mem_ins_st_wb_val_o    = (sel_m_v.fus_st_alu_data || sel_m_v.fus_st_post_alu)
                             ? st_alu_v : mem_ins_base;
    mem_ins_br_valid_o     = sel_m_v.is_store && sel_m_v.fus_st_br;
    mem_ins_br_taken_o     = fus_st_br_cmp_fn(raw_s1_v, raw_s2_v, raw_s3_v,
                                              sel_m_v.fus_br_s1_sel,
                                              sel_m_v.fus_br_s2_sel,
                                              sel_m_v.br_funct);
    mem_ins_dst_x0         = (sel_m_v.is_store && !sel_m_v.fus_st_wb) || sel_m_v.dst_x0;
    mem_ins_dst_tag        = (sel_m_v.is_store && !sel_m_v.fus_st_wb) ? {DSP_TAG_W{1'b0}} : sel_m_v.dst_tag;
    mem_ins_dst_gen        = (sel_m_v.is_store && !sel_m_v.fus_st_wb) ? {DSP_IGEN_W{1'b0}} : sel_m_v.dst_gen;
    mem_ins_data_valid_o   = !sel_m_v.is_store || sel_m_v.fus_st_alu_data ||
                             (sel_m_v.fus_st_uses_s3 ? sel_s3_rdy_v : sel_s2_rdy_v);
    mem_ins_data_tag_o     = sel_m_v.fus_st_uses_s3 ? sel_m_v.s3_tag : sel_m_v.s2_tag;
    mem_ins_data_gen_o     = sel_m_v.fus_st_uses_s3 ? sel_m_v.s3_gen : sel_m_v.s2_gen;
    mem_ins_aux_wb_valid_o = !sel_m_v.is_store && sel_m_v.fus_ld_aux_wb && (sel_m_v.fus_dst2_tag != '0);
    mem_ins_aux_wb_tag_o   = sel_m_v.fus_dst2_tag;
    mem_ins_aux_wb_gen_o   = sel_m_v.fus_dst2_gen;
    mem_ins_aux_wb_val_o   = sel_m_v.fus_ld_post_alu ? st_alu_v : mem_ins_base;
  end

  always_comb begin : mem_ins_port2_comb
    logic        hx_mem2_hit_v;
    /* verilator lint_off UNUSEDSIGNAL */
    disp_ent_t   hx_mem2_ent_v;
    agu_ent_t    sel2_m_v;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [DSP_XLEN-1:0] hx_mem2_imm_v;
    logic        hx_mem2_st_v, hx_mem2_s2_rdy_v, hx_mem2_s3_rdy_v;
    logic [DSP_XLEN-1:0] hx_mem2_s1_v, hx_mem2_s2_v, hx_mem2_s3_v;
    logic [DSP_XLEN-1:0] raw2_s1_v, raw2_s2_v, raw2_s3_v, st2_alu_v, sel2_imm_v;
    logic        sel2_s2_rdy_v, sel2_s3_rdy_v;

    hx_mem2_hit_v    = 1'b0;
    hx_mem2_ent_v    = '0;
    hx_mem2_imm_v    = '0;
    hx_mem2_st_v     = 1'b0;
    hx_mem2_s2_rdy_v = 1'b0;
    hx_mem2_s3_rdy_v = 1'b0;
    hx_mem2_s1_v     = '0;
    hx_mem2_s2_v     = '0;
    hx_mem2_s3_v     = '0;
    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_mem2_offer[e]) begin
          hx_mem2_hit_v    = 1'b1;
          hx_mem2_ent_v    = hx_ent[e];
          hx_mem2_imm_v    = hx_imm[e];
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
      sel2_m_v      = agu1_ent_c;
      sel2_imm_v    = {{(DSP_XLEN-16){agu1_ent_c.imm16[15]}}, agu1_ent_c.imm16};
      raw2_s1_v     = agu_h_s1_val_c[1];
      raw2_s2_v     = agu_h_s2_val_c[1];
      raw2_s3_v     = agu_h_s3_val_c[1];
      sel2_s2_rdy_v = agu_h_s2_rdy_c[1];
      sel2_s3_rdy_v = agu_h_s3_rdy_c[1];
    end else if (hx_mem2_hit_v) begin
      sel2_m_v      = ent_to_agu(hx_mem2_ent_v);
      sel2_m_v.is_store = hx_mem2_st_v;
      sel2_imm_v    = hx_mem2_imm_v;
      raw2_s1_v     = hx_mem2_s1_v;
      raw2_s2_v     = hx_mem2_s2_v;
      raw2_s3_v     = hx_mem2_s3_v;
      sel2_s2_rdy_v = hx_mem2_s2_rdy_v;
      sel2_s3_rdy_v = hx_mem2_s3_rdy_v;
    end else begin
      sel2_m_v      = ent_to_agu(head1);
      sel2_m_v.is_store = head1_is_store;
      sel2_imm_v    = head1_imm;
      raw2_s1_v     = h1_s1_val;
      raw2_s2_v     = h1_s2_val;
      raw2_s3_v     = h1_s3_val;
      sel2_s2_rdy_v = h1_s2_rdy;
      sel2_s3_rdy_v = h1_s3_rdy;
    end

    st2_alu_v             = fus_st_alu_fn(sel2_m_v.fus_st_post_alu ? raw2_s3_v : raw2_s2_v,
                                          sel2_m_v.fus_aux_imm12, sel2_m_v.alu_op);
    mem_ins2_is_store     = sel2_m_v.is_store;
    mem_ins2_id           = {sel2_m_v.id_hi, {DSP_UOP_W{1'b0}}};
    mem_ins2_base         = fus_eff_base(raw2_s1_v, raw2_s2_v, sel2_m_v.fus_shamt,
                                         sel2_m_v.fus_sh_uw,
                                         sel2_m_v.fus_addi_st, sel2_m_v.fus_aux_imm12);
    mem_ins2_imm          = sel2_imm_v;
    mem_ins2_size         = {1'b0, sel2_m_v.mem_size};
    mem_ins2_signed       = sel2_m_v.mem_signed;
    mem_ins2_data         = sel2_m_v.fus_st_alu_data ? st2_alu_v
                            : (sel2_m_v.fus_st_uses_s3 ? raw2_s3_v : raw2_s2_v);
    mem_ins2_st_wb_val_o  = (sel2_m_v.fus_st_alu_data || sel2_m_v.fus_st_post_alu)
                            ? st2_alu_v : mem_ins2_base;
    mem_ins2_br_valid_o   = sel2_m_v.is_store && sel2_m_v.fus_st_br;
    mem_ins2_br_taken_o   = fus_st_br_cmp_fn(raw2_s1_v, raw2_s2_v, raw2_s3_v,
                                             sel2_m_v.fus_br_s1_sel,
                                             sel2_m_v.fus_br_s2_sel,
                                             sel2_m_v.br_funct);
    mem_ins2_dst_x0       = (sel2_m_v.is_store && !sel2_m_v.fus_st_wb) || sel2_m_v.dst_x0;
    mem_ins2_dst_tag      = (sel2_m_v.is_store && !sel2_m_v.fus_st_wb) ? {DSP_TAG_W{1'b0}} : sel2_m_v.dst_tag;
    mem_ins2_dst_gen      = (sel2_m_v.is_store && !sel2_m_v.fus_st_wb) ? {DSP_IGEN_W{1'b0}} : sel2_m_v.dst_gen;
    mem_ins2_data_valid_o = !sel2_m_v.is_store || sel2_m_v.fus_st_alu_data ||
                            (sel2_m_v.fus_st_uses_s3 ? sel2_s3_rdy_v : sel2_s2_rdy_v);
    mem_ins2_data_tag_o   = sel2_m_v.fus_st_uses_s3 ? sel2_m_v.s3_tag : sel2_m_v.s2_tag;
    mem_ins2_data_gen_o   = sel2_m_v.fus_st_uses_s3 ? sel2_m_v.s3_gen : sel2_m_v.s2_gen;
  end

  always_comb begin : mem_ins_port3_comb
    logic        hx_mem3_hit_v;
    /* verilator lint_off UNUSEDSIGNAL */
    disp_ent_t   hx_mem3_ent_v;
    agu_ent_t    sel3_m_v;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [DSP_XLEN-1:0] hx_mem3_imm_v;
    logic        hx_mem3_st_v, hx_mem3_s2_rdy_v, hx_mem3_s3_rdy_v;
    logic [DSP_XLEN-1:0] hx_mem3_s1_v, hx_mem3_s2_v, hx_mem3_s3_v;
    logic [DSP_XLEN-1:0] raw3_s1_v, raw3_s2_v, raw3_s3_v, st3_alu_v, sel3_imm_v;
    logic        sel3_s2_rdy_v, sel3_s3_rdy_v;

    hx_mem3_hit_v    = 1'b0;
    hx_mem3_ent_v    = '0;
    hx_mem3_imm_v    = '0;
    hx_mem3_st_v     = 1'b0;
    hx_mem3_s2_rdy_v = 1'b0;
    hx_mem3_s3_rdy_v = 1'b0;
    hx_mem3_s1_v     = '0;
    hx_mem3_s2_v     = '0;
    hx_mem3_s3_v     = '0;
    if (DSP_EXTRA_ISS > 0) begin
      for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
        if (hx_mem3_offer[e]) begin
          hx_mem3_hit_v    = 1'b1;
          hx_mem3_ent_v    = hx_ent[e];
          hx_mem3_imm_v    = hx_imm[e];
          hx_mem3_st_v     = hx_is_store[e];
          hx_mem3_s2_rdy_v = hx_s2_rdy[e];
          hx_mem3_s3_rdy_v = hx_s3_rdy[e];
          hx_mem3_s1_v     = hx_s1_val[e];
          hx_mem3_s2_v     = hx_s2_val[e];
          hx_mem3_s3_v     = hx_s3_val[e];
        end
      end
    end

    if (agu2_mem3_offer) begin
      sel3_m_v      = agu2_ent_c;
      sel3_imm_v    = {{(DSP_XLEN-16){agu2_ent_c.imm16[15]}}, agu2_ent_c.imm16};
      raw3_s1_v     = agu_h_s1_val_c[2];
      raw3_s2_v     = agu_h_s2_val_c[2];
      raw3_s3_v     = agu_h_s3_val_c[2];
      sel3_s2_rdy_v = agu_h_s2_rdy_c[2];
      sel3_s3_rdy_v = agu_h_s3_rdy_c[2];
    end else if (hx_mem3_hit_v) begin
      sel3_m_v      = ent_to_agu(hx_mem3_ent_v);
      sel3_m_v.is_store = hx_mem3_st_v;
      sel3_imm_v    = hx_mem3_imm_v;
      raw3_s1_v     = hx_mem3_s1_v;
      raw3_s2_v     = hx_mem3_s2_v;
      raw3_s3_v     = hx_mem3_s3_v;
      sel3_s2_rdy_v = hx_mem3_s2_rdy_v;
      sel3_s3_rdy_v = hx_mem3_s3_rdy_v;
    end else begin
      sel3_m_v      = '0;
      sel3_imm_v    = '0;
      raw3_s1_v     = '0;
      raw3_s2_v     = '0;
      raw3_s3_v     = '0;
      sel3_s2_rdy_v = 1'b0;
      sel3_s3_rdy_v = 1'b0;
    end

    st3_alu_v             = fus_st_alu_fn(sel3_m_v.fus_st_post_alu ? raw3_s3_v : raw3_s2_v,
                                          sel3_m_v.fus_aux_imm12, sel3_m_v.alu_op);
    mem_ins3_is_store     = sel3_m_v.is_store;
    mem_ins3_id           = {sel3_m_v.id_hi, {DSP_UOP_W{1'b0}}};
    mem_ins3_base         = fus_eff_base(raw3_s1_v, raw3_s2_v, sel3_m_v.fus_shamt,
                                         sel3_m_v.fus_sh_uw,
                                         sel3_m_v.fus_addi_st, sel3_m_v.fus_aux_imm12);
    mem_ins3_imm          = sel3_imm_v;
    mem_ins3_size         = {1'b0, sel3_m_v.mem_size};
    mem_ins3_signed       = sel3_m_v.mem_signed;
    mem_ins3_data         = sel3_m_v.fus_st_alu_data ? st3_alu_v
                            : (sel3_m_v.fus_st_uses_s3 ? raw3_s3_v : raw3_s2_v);
    mem_ins3_st_wb_val_o  = (sel3_m_v.fus_st_alu_data || sel3_m_v.fus_st_post_alu)
                            ? st3_alu_v : mem_ins3_base;
    mem_ins3_br_valid_o   = sel3_m_v.is_store && sel3_m_v.fus_st_br;
    mem_ins3_br_taken_o   = fus_st_br_cmp_fn(raw3_s1_v, raw3_s2_v, raw3_s3_v,
                                             sel3_m_v.fus_br_s1_sel,
                                             sel3_m_v.fus_br_s2_sel,
                                             sel3_m_v.br_funct);
    mem_ins3_dst_x0       = (sel3_m_v.is_store && !sel3_m_v.fus_st_wb) || sel3_m_v.dst_x0;
    mem_ins3_dst_tag      = (sel3_m_v.is_store && !sel3_m_v.fus_st_wb) ? {DSP_TAG_W{1'b0}} : sel3_m_v.dst_tag;
    mem_ins3_dst_gen      = (sel3_m_v.is_store && !sel3_m_v.fus_st_wb) ? {DSP_IGEN_W{1'b0}} : sel3_m_v.dst_gen;
    mem_ins3_data_valid_o = !sel3_m_v.is_store || sel3_m_v.fus_st_alu_data ||
                            (sel3_m_v.fus_st_uses_s3 ? sel3_s3_rdy_v : sel3_s2_rdy_v);
    mem_ins3_data_tag_o   = sel3_m_v.fus_st_uses_s3 ? sel3_m_v.s3_tag : sel3_m_v.s2_tag;
    mem_ins3_data_gen_o   = sel3_m_v.fus_st_uses_s3 ? sel3_m_v.s3_gen : sel3_m_v.s2_gen;
  end

  // Out-of-order AGU late effective-address fill bus drivers (2L + 1S)
  always_comb begin : agu_ooo_fill_bus_comb
    agu_ld_fill0_valid_o = DSP_WIDE_OOO && agu_ld_f0_v_c;
    agu_ld_fill0_pidx_o  = agu_pidx_q[agu_ld_f0_idx_c];
    agu_ld_fill0_id_o    = {agu_ent_q[agu_ld_f0_idx_c].id_hi, {DSP_UOP_W{1'b0}}};
    agu_ld_fill0_base_o  = fus_eff_base(agu_s1_val_eff[agu_ld_f0_idx_c],
                                        agu_s2_val_eff[agu_ld_f0_idx_c],
                                        agu_ent_q[agu_ld_f0_idx_c].fus_shamt,
                                        agu_ent_q[agu_ld_f0_idx_c].fus_sh_uw,
                                        agu_ent_q[agu_ld_f0_idx_c].fus_addi_st,
                                        agu_ent_q[agu_ld_f0_idx_c].fus_aux_imm12);
    agu_ld_fill0_imm_o   = {{(DSP_XLEN-16){agu_ent_q[agu_ld_f0_idx_c].imm16[15]}},
                            agu_ent_q[agu_ld_f0_idx_c].imm16};

    agu_ld_fill1_valid_o = DSP_WIDE_OOO && agu_ld_f1_v_c;
    agu_ld_fill1_pidx_o  = agu_pidx_q[agu_ld_f1_idx_c];
    agu_ld_fill1_id_o    = {agu_ent_q[agu_ld_f1_idx_c].id_hi, {DSP_UOP_W{1'b0}}};
    agu_ld_fill1_base_o  = fus_eff_base(agu_s1_val_eff[agu_ld_f1_idx_c],
                                        agu_s2_val_eff[agu_ld_f1_idx_c],
                                        agu_ent_q[agu_ld_f1_idx_c].fus_shamt,
                                        agu_ent_q[agu_ld_f1_idx_c].fus_sh_uw,
                                        agu_ent_q[agu_ld_f1_idx_c].fus_addi_st,
                                        agu_ent_q[agu_ld_f1_idx_c].fus_aux_imm12);
    agu_ld_fill1_imm_o   = {{(DSP_XLEN-16){agu_ent_q[agu_ld_f1_idx_c].imm16[15]}},
                            agu_ent_q[agu_ld_f1_idx_c].imm16};

    agu_st_fill_valid_o  = DSP_WIDE_OOO && agu_st_f0_v_c;
    agu_st_fill_id_o     = {agu_ent_q[agu_st_f0_idx_c].id_hi, {DSP_UOP_W{1'b0}}};
    agu_st_fill_base_o   = fus_eff_base(agu_s1_val_eff[agu_st_f0_idx_c],
                                        agu_s2_val_eff[agu_st_f0_idx_c],
                                        agu_ent_q[agu_st_f0_idx_c].fus_shamt,
                                        agu_ent_q[agu_st_f0_idx_c].fus_sh_uw,
                                        agu_ent_q[agu_st_f0_idx_c].fus_addi_st,
                                        agu_ent_q[agu_st_f0_idx_c].fus_aux_imm12);
    agu_st_fill_imm_o    = {{(DSP_XLEN-16){agu_ent_q[agu_st_f0_idx_c].imm16[15]}},
                            agu_ent_q[agu_st_f0_idx_c].imm16};
    agu_st_fill_size_o   = {1'b0, agu_ent_q[agu_st_f0_idx_c].mem_size};
  end

  // --------------------------------------------------------------------------
  // System insert bus
  // --------------------------------------------------------------------------
  always_comb begin
    sys_ins_id                 = ent_id(head);
    sys_ins_csr_addr           = head_sys_pay.csr_addr;
    sys_ins_csr_op             = head_sys_pay.csr_op;
    sys_ins_csr_reads          = head_sys_pay.csr_reads;
    sys_ins_csr_writes         = head_sys_pay.csr_writes;
    sys_ins_is_ecall           = head_sys_pay.ecall;
    sys_ins_is_ebreak          = head_sys_pay.ebreak;
    sys_ins_is_mret            = head_sys_pay.mret;
    sys_ins_is_sret            = head_sys_pay.sret;
    sys_ins_is_wfi             = head_sys_pay.wfi;
    sys_ins_is_fetch_fault     = head_sys_pay.fetch_fault;
    sys_ins_fetch_cause        = head_sys_pay.fetch_cause;
    sys_ins_is_fence           = head_sys_pay.fence;
    sys_ins_is_fence_i         = head_sys_pay.fence_i;
    sys_ins_is_sfence_vma      = head_sys_pay.sfence_vma;
    sys_ins_sfence_has_va      = head_sys_pay.sfence_has_va;
    sys_ins_sfence_has_asid    = head_sys_pay.sfence_has_asid;
    sys_ins_is_sinval_vma      = head_sys_pay.sinval_vma;
    sys_ins_is_sfence_w_inval  = head_sys_pay.sfence_w_inval;
    sys_ins_is_sfence_inval_ir = head_sys_pay.sfence_inval_ir;
    sys_ins_is_hfence_vvma     = head_sys_pay.hfence_vvma;
    sys_ins_is_hfence_gvma     = head_sys_pay.hfence_gvma;
    sys_ins_src1_val           = sys_src1_val;
    sys_ins_src2_val           = sys_src2_val;
    sys_ins_is_vec             = head.vec;
    sys_ins_vec                = ent_vec(head);
    sys_ins_dst_x0             = head.dst_x0;
    sys_ins_dst_tag            = head.dst_x0 ? {DSP_TAG_W{1'b0}} : head.dst_tag;
    sys_ins_dst_gen            = head.dst_x0 ? {DSP_IGEN_W{1'b0}} : head.dst_gen;
  end

  // --------------------------------------------------------------------------
  // Affinity cursor and counters
  // --------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (rst) begin
      aff_toggle <= {DSP_CLS_W{1'b0}};
    end else if (walk_accept_count != '0) begin
`ifdef MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER
      aff_toggle <= {DSP_CLS_W{1'b0}};
`elsif MOSAIC_DISPATCH_MUTANT_WALK_BY_BUNDLE
      aff_toggle <= mod_cls_sum(6'(aff_toggle) + 6'(accepted_count));
`else
      aff_toggle <= mod_cls_sum(6'(aff_toggle) + 6'(walk_accept_count));
`endif
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      bank_walk_q <= {DSP_BANK_W{1'b0}};
    end else if (fast_disp_en_i && (fab_sched_mode == 2'd0) && (accepted_count != '0)) begin
      bank_walk_q <= mod_banks_small(6'(bank_walk_q) + 6'(accepted_count));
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
          ((head1_meta.class_ == mosaic_uop_pkg::UOP_MULDIV) ||
           (head1_meta.class_ == mosaic_uop_pkg::UOP_FP))) begin
        fpmd_tog_v = !fpmd_tog_v;
      end
      if (DSP_EXTRA_ISS > 0) begin
        for (int e = 0; e < int'(DSP_EXTRA_ISS); e++) begin
          if (hx_clu_fire[e] &&
              ((hx_meta[e].class_ == mosaic_uop_pkg::UOP_MULDIV) ||
               (hx_meta[e].class_ == mosaic_uop_pkg::UOP_FP))) begin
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
      if (accepted_count != '0) group_ctr[accepted_count] <= group_ctr[accepted_count] + 32'd1;
      if (offer_count > DSP_LANE_CNT_W'(1)) group_offer_ctr <= group_offer_ctr + 32'd1;
      if (eligible_count > DSP_LANE_CNT_W'(1)) prefix_eligible_ctr <= prefix_eligible_ctr + 32'd1;
      occ_sum <= occ_sum + {{(32-DSP_CNT_W){1'b0}}, q_cnt} + {{(32-DSP_D1_CNT_W){1'b0}}, d1_cnt_q};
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
  logic q_bundle_no_room_c;
  always_comb begin : q_bundle_room_comb
    q_bundle_no_room_c = 1'b0;
    if (DSP_WIDE_OOO && atomic_bundle_i) begin
      for (int unsigned k = 0; k < LANES; k++) begin
        if (dec_valid[k] && (({1'b0, q_cnt} + (DSP_CNT_W+1)'(k)) >= (DSP_CNT_W+1)'(DSP_DEPTH))) begin
          q_bundle_no_room_c = 1'b1;
        end
      end
    end
  end

  assign o_queue_cnt       = q_cnt;
  assign o_queue_full      = !queue_has_room || q_bundle_no_room_c;

  // --------------------------------------------------- Wave 10D-4 QMAP taps
  // Wave 20B: Gated by ENABLE_QMAP_OBS (zero area/timing cone when unused),
  // stationary circular ring indexing, narrow 3-bit wakeup-source tree (ONE 64b
  // mux at root instead of 8x per-slot + 7x tree 64b muxes), and dsp_add64_fast.
  localparam int unsigned DSP_QMAP_IDX_W = (DSP_DEPTH > 1) ? $clog2(DSP_DEPTH) : 1;
  generate
    if (ENABLE_QMAP_OBS) begin : g_qmap_obs
      always_comb begin : qmap_obs_comb
        logic [DSP_DEPTH_POW2-1:0]  ptr_v, rdy_v;
        logic [DSP_QMAP_IDX_W-1:0]  ptr_idx  [0:DSP_DEPTH_POW2-1];
        logic [DSP_QMAP_IDX_W-1:0]  rdy_idx  [0:DSP_DEPTH_POW2-1];
        logic [2:0]                 rdy_wsel [0:DSP_DEPTH_POW2-1];
        logic [DSP_QMAP_IDX_W-1:0]  p_sel, r_sel;
        logic [DSP_RING_W-1:0]      q_slot_i, p_slot, r_slot;
        /* verilator lint_off UNUSEDSIGNAL */
        disp_ent_t                  ent_i, ent_p, ent_r;
        disp_scalar_pay_t           sc_i, sc_p, sc_r;
        /* verilator lint_on UNUSEDSIGNAL */
        logic                       ld_ok_v;
        logic [4:0]                 wu_m_v;
        logic                       lp, rp, lr, rr;
        logic [DSP_QMAP_IDX_W-1:0]  lpi, rpi, lri, rri;
        logic [2:0]                 lrs, rrs;
        logic [DSP_XLEN-1:0]        rdy_base_v, ptr_va_v, rdy_va_v;

        ptr_v      = '0;
        rdy_v      = '0;
        q_slot_i   = '0;
        ent_i      = '0;
        sc_i       = '0;
        ld_ok_v    = 1'b0;
        wu_m_v     = '0;
        lp         = 1'b0;
        rp         = 1'b0;
        lr         = 1'b0;
        rr         = 1'b0;
        lpi        = '0;
        rpi        = '0;
        lri        = '0;
        rri        = '0;
        lrs        = '0;
        rrs        = '0;
        rdy_base_v = '0;
        for (int unsigned i = 0; i < DSP_DEPTH_POW2; i++) begin
          ptr_idx[i]  = '0;
          rdy_idx[i]  = '0;
          rdy_wsel[i] = '0;
        end

        if (!recovering && !pflush_valid_i) begin
          for (int unsigned i = 0; i < DSP_DEPTH; i++) begin
            q_slot_i = q_head_q + DSP_RING_W'(i);
            ent_i    = q_mem[q_slot_i];
            sc_i     = disp_scalar_pay_t'(ent_i.pay);
            ld_ok_v  = (DSP_CNT_W'(i) < q_cnt) && !ent_i.sys && !ent_i.vec &&
                       (sc_i.class_ == mosaic_uop_pkg::UOP_LOAD) &&
                       !sc_i.class_aux[8] && !sc_i.class_aux[3] && !sc_i.class_aux[2] &&
                       !sc_i.class_aux[1] && !sc_i.class_aux[0] &&
                       !sc_i.class_aux[12] && (sc_i.fus_shamt == 2'd0);
            if (ld_ok_v) begin
              if (qmap_ld_ret_v_i && !ent_i.s1_x0 && !ent_i.s1_const &&
                  (ent_i.s1_tag == qmap_ld_ret_tag_i) &&
                  (ent_i.s1_gen == qmap_ld_ret_gen_i)) begin
                ptr_v[i]   = 1'b1;
                ptr_idx[i] = DSP_QMAP_IDX_W'(i);
              end
              if (i >= 1) begin
                if (ent_i.s1_const) begin
                  rdy_v[i]    = 1'b1;
                  rdy_idx[i]  = DSP_QMAP_IDX_W'(i);
                  rdy_wsel[i] = 3'd0;
                end else if (!ent_i.s1_x0) begin
                  wu_m_v[0] = wu0_valid_i && (ent_i.s1_tag == wu0_tag_i) && (ent_i.s1_gen == wu0_gen_i);
                  wu_m_v[1] = wu1_valid_i && (ent_i.s1_tag == wu1_tag_i) && (ent_i.s1_gen == wu1_gen_i);
                  wu_m_v[2] = wu2_valid_i && (ent_i.s1_tag == wu2_tag_i) && (ent_i.s1_gen == wu2_gen_i);
                  wu_m_v[3] = wu3_valid_i && (ent_i.s1_tag == wu3_tag_i) && (ent_i.s1_gen == wu3_gen_i);
                  wu_m_v[4] = wu4_valid_i && (ent_i.s1_tag == wu4_tag_i) && (ent_i.s1_gen == wu4_gen_i);
                  if (|wu_m_v) begin
                    rdy_v[i]    = 1'b1;
                    rdy_idx[i]  = DSP_QMAP_IDX_W'(i);
                    rdy_wsel[i] = wu_m_v[0] ? 3'd1
                                : (wu_m_v[1] ? 3'd2
                                : (wu_m_v[2] ? 3'd3
                                : (wu_m_v[3] ? 3'd4 : 3'd5)));
                  end
                end
              end
            end
          end
        end

        // Balanced O(log N) lowest-index priority reduction trees over narrow indices.
        for (int unsigned lvl = 0; lvl < DSP_DEPTH_LVLS; lvl++) begin
          for (int unsigned j = 0; j < (DSP_DEPTH_POW2 >> 1); j++) begin
            if (j < (DSP_DEPTH_POW2 >> (lvl + 1))) begin
              lp = ptr_v[2*j];     rp = ptr_v[2*j + 1];
              lpi = ptr_idx[2*j];  rpi = ptr_idx[2*j + 1];
              ptr_v[j]   = lp | rp;
              ptr_idx[j] = lp ? lpi : rpi;

              lr = rdy_v[2*j];      rr = rdy_v[2*j + 1];
              lri = rdy_idx[2*j];   rri = rdy_idx[2*j + 1];
              lrs = rdy_wsel[2*j];  rrs = rdy_wsel[2*j + 1];
              rdy_v[j]    = lr | rr;
              rdy_idx[j]  = lr ? lri : rri;
              rdy_wsel[j] = lr ? lrs : rrs;
            end
          end
        end

        p_sel  = (int'(ptr_idx[0]) < int'(DSP_DEPTH)) ? ptr_idx[0] : {DSP_QMAP_IDX_W{1'b0}};
        r_sel  = (int'(rdy_idx[0]) < int'(DSP_DEPTH)) ? rdy_idx[0] : {DSP_QMAP_IDX_W{1'b0}};
        p_slot = q_head_q + DSP_RING_W'(p_sel);
        r_slot = q_head_q + DSP_RING_W'(r_sel);
        ent_p  = q_mem[p_slot];
        ent_r  = q_mem[r_slot];
        sc_p   = disp_scalar_pay_t'(ent_p.pay);
        sc_r   = disp_scalar_pay_t'(ent_r.pay);

        case (rdy_wsel[0])
          3'd0:    rdy_base_v = ent_s1_cval(ent_r, const_val_q[ent_r.s1_cidx]);
          3'd1:    rdy_base_v = wu0_val_i;
          3'd2:    rdy_base_v = wu1_val_i;
          3'd3:    rdy_base_v = wu2_val_i;
          3'd4:    rdy_base_v = wu3_val_i;
          default: rdy_base_v = wu4_val_i;
        endcase

        ptr_va_v = (DSP_XLEN == 64)
                 ? dsp_add64_fast(64'(qmap_ld_ret_val_i), 64'(sc_p.imm))[DSP_XLEN-1:0]
                 : (qmap_ld_ret_val_i + sc_p.imm);
        rdy_va_v = (DSP_XLEN == 64)
                 ? dsp_add64_fast(64'(rdy_base_v), 64'(sc_r.imm))[DSP_XLEN-1:0]
                 : (rdy_base_v + sc_r.imm);

        o_qmap_ptr_valid = ptr_v[0];
        o_qmap_ptr_pc    = ptr_v[0] ? ent_p.pc : {DSP_XLEN{1'b0}};
        o_qmap_ptr_va    = ptr_v[0] ? ptr_va_v : {DSP_XLEN{1'b0}};
        o_qmap_ptr_size  = ptr_v[0] ? sc_p.class_aux[11:10] : 2'd0;

        o_qmap_rdy_valid = rdy_v[0];
        o_qmap_rdy_pc    = rdy_v[0] ? ent_r.pc : {DSP_XLEN{1'b0}};
        o_qmap_rdy_va    = rdy_v[0] ? rdy_va_v : {DSP_XLEN{1'b0}};
        o_qmap_rdy_size  = rdy_v[0] ? sc_r.class_aux[11:10] : 2'd0;
      end
    end else begin : g_no_qmap_obs
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_qmap_in_c;
      assign unused_qmap_in_c = ^{qmap_ld_ret_v_i, qmap_ld_ret_tag_i,
                                  qmap_ld_ret_gen_i, qmap_ld_ret_val_i};
      /* verilator lint_on UNUSEDSIGNAL */
      assign o_qmap_ptr_valid = 1'b0;
      assign o_qmap_ptr_pc    = {DSP_XLEN{1'b0}};
      assign o_qmap_ptr_va    = {DSP_XLEN{1'b0}};
      assign o_qmap_ptr_size  = 2'd0;
      assign o_qmap_rdy_valid = 1'b0;
      assign o_qmap_rdy_pc    = {DSP_XLEN{1'b0}};
      assign o_qmap_rdy_va    = {DSP_XLEN{1'b0}};
      assign o_qmap_rdy_size  = 2'd0;
    end
  endgenerate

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
