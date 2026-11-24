// ============================================================================
// mosaic_core -- configured scalar allocation and precise retirement.
//
// Fetch delivers one instruction per cycle; the decode group and queue batch
// those deliveries. Allocation consumes an ordered capacity-bounded prefix of
// up to min(rename_width, dispatch_width), leaving every refused tail resident.
// The dispatch queue decouples that allocation bandwidth from the configured
// clusters' one insert port each and the shared, held single-completion
// writeback path.
//
// Retirement has its own independent configured width. Completed ordinary
// ALU/FP/MD heads may retire together; branches, memory, system and vector
// instructions stop the prefix and use the existing precise lane-zero service.
// Store authorisation follows head translation/PMP preflight, CSR writes retire
// alone, and a trap/interrupt or imminent IRQ boundary holds all younger lanes.
// The fixed architectural event layout is packed oldest lane first.
//
// Conservative branch recovery holds allocation until resolution is accounted
// for. Redirects checkpoint the committed rename boundary and squash on the
// following cycle; traps restore the committed maps directly. ROB allocation
// generations remain monotonic across flush, rejecting late completions.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */

/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"
`include "mosaic_csr_pkg.svh"

localparam int unsigned CORE_XLEN    = mosaic_cfg_pkg::MOSAIC_XLEN;
localparam int unsigned CORE_TAG_W   = mosaic_id_pkg::MOSAIC_ID_W_PRF_TAG;
localparam int unsigned CORE_PGEN_W  = mosaic_id_pkg::MOSAIC_ID_W_PRF_GEN;
localparam int unsigned CORE_IGEN_W  = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned CORE_IDX_W   = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned CORE_RGEN_W  = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
localparam int unsigned CORE_UOP_W   = 3;
localparam int unsigned CORE_UOP_ID_W = CORE_IDX_W + CORE_RGEN_W + CORE_UOP_W;
localparam int unsigned CORE_BANKS   = mosaic_cfg_pkg::MOSAIC_PRF_BANKS;
// The elaborated cluster topology: one physical cluster per unit of this
// constant, with per-cluster request/grant/wakeup/result/redirect ownership
// generated below. One to four, exactly what config/schema/geometry.schema
// admits and what config_check's impossible-combination gate models.
localparam int unsigned CORE_CLUSTERS = mosaic_cfg_pkg::MOSAIC_CLUSTERS;
localparam int unsigned CORE_BANK_W  = (CORE_BANKS <= 1) ? 1 : $clog2(CORE_BANKS);
localparam int unsigned CORE_ROB_N   = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
localparam int unsigned CORE_OCC_W   = $clog2(CORE_ROB_N + 1);
// The redirect-arbiter debug bundle's generated layout (see the port comment):
// one window per cluster plus the arbiter's head/decision fields.
localparam int unsigned CORE_RDW_WIN = 2 + CORE_IDX_W + CORE_RGEN_W;
localparam int unsigned CORE_REDIR_DBG_W = CORE_RDW_WIN * CORE_CLUSTERS
    + 2 + CORE_IDX_W + CORE_RGEN_W + 4 + CORE_OCC_W;
localparam int unsigned CORE_FETCH_N = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING;
localparam int unsigned CORE_REQ_ID_W = (CORE_FETCH_N <= 1) ? 1 : $clog2(CORE_FETCH_N);
// The fetch unit's `outstanding_count` is one bit wider than an index because it
// must be able to name "full" as well as 0..CORE_FETCH_N-1.
localparam int unsigned CORE_FETCH_CNT_W = $clog2(CORE_FETCH_N + 1);
// The decoded-instruction queue's depth. It is the profile's
// `frontend.idec_queue_entries` through the generated package, not a literal:
// the queue's run-ahead is a configuration input (docs/scalability-plan.md
// S-2). Eight entries is the historical default, and the value the machine had
// when the depth was a literal here; the generated default reproduces it
// exactly, so a profile that does not declare the key builds the same machine.
localparam int unsigned CORE_DBUF_DEPTH = mosaic_cfg_pkg::MOSAIC_IDEC_QUEUE_ENTRIES;
localparam int unsigned CORE_DBUF_CNT_W = $clog2(CORE_DBUF_DEPTH + 1);
// The decode width: how many instructions the front end assembles, decodes and
// presents to the queue in one cycle (docs/scalability-plan.md S-1). It is the
// profile's `frontend.decode_width` through the generated package. A group holds
// at most this many instructions, so it holds at least 8 bytes when the width is
// 2 -- enough for two 32-bit instructions -- and 4*width bytes in general. The
// lane counter has to name "full" as well as 0..CORE_DECODE_W-1, so it is one
// bit wider than an index.
localparam int unsigned CORE_DECODE_W   = mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH;
localparam int unsigned CORE_GRP_CNT_W  = (CORE_DECODE_W <= 1) ? 1 : $clog2(CORE_DECODE_W + 1);
localparam int unsigned CORE_EPOCH_W = (CORE_ROB_N <= 1) ? 2 : $clog2(CORE_ROB_N) + 1;
localparam int unsigned CORE_RET_N   = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH;
localparam int unsigned CORE_ALLOC_N = (mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH <
                                       mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH)
                                      ? mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH
                                      : mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH;
localparam int unsigned CORE_POP_CNT_W = (CORE_ALLOC_N <= 1) ? 1 : $clog2(CORE_ALLOC_N + 1);
localparam int unsigned CORE_RET_ID_W = 2 * CORE_TAG_W;
localparam int unsigned CORE_SEQ_W   = $clog2(2 * CORE_ROB_N + 1);
localparam int unsigned CORE_RD_W    = 5;
localparam int unsigned CORE_CSR_W   = 12;
localparam int unsigned CORE_SIZE_W  = 3;
// Readiness observability: the rename state a stuck operand is diagnosed from,
// sized from the same generated geometry rename uses so the widths cannot drift.
localparam int unsigned CORE_ARCH_N  = mosaic_cfg_pkg::MOSAIC_ARCH_INT_REGS;
localparam int unsigned CORE_PRF_N   = mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES;
localparam int unsigned CORE_MAP_W   = CORE_TAG_W + CORE_IGEN_W;
// I-084: the resource geometry the equal-resource comparison asserts is
// identical in every configuration. Defined here, once, and read by the two
// cache-path instantiations and the evidence ports below, so the number the
// comparison checks and the number the machine is built with cannot drift.
// Every number comes from the profile's own `caches` block through the
// generated config package, so the declared geometry and the built geometry are
// one fact. The L1I and L1D may differ (the L1I is served by mosaic_mshr, the
// L1D by mosaic_cache); the `o_geom_cache_*` evidence ports report the L1D.
// `MOSAIC_MEM_SMALL_CACHE` is a *measurement* switch, not a configuration: it
// rebuilds the machine with the original 256-byte direct-mapped stand-in so the
// before/after table in results/reports/memory-subsystem-scale.md compares the
// enlarged L1 against exactly what it replaced. It is never defined in a
// shipping build, and `make check-config` would reject a profile that declared
// this geometry.
`ifdef MOSAIC_MEM_SMALL_CACHE
localparam int unsigned CORE_CACHE_LINE_BYTES = 32;
localparam int unsigned CORE_L1I_SETS         = 8;
localparam int unsigned CORE_L1I_WAYS         = 1;
localparam int unsigned CORE_L1D_SETS         = 8;
localparam int unsigned CORE_L1D_WAYS         = 1;
localparam int unsigned CORE_MSHR_ENTRIES     = 4;
`else
localparam int unsigned CORE_CACHE_LINE_BYTES = mosaic_cfg_pkg::MOSAIC_CACHE_LINE_BYTES;
localparam int unsigned CORE_L1I_SETS         = mosaic_cfg_pkg::MOSAIC_L1I_SETS;
localparam int unsigned CORE_L1I_WAYS         = mosaic_cfg_pkg::MOSAIC_L1I_WAYS;
localparam int unsigned CORE_L1D_SETS         = mosaic_cfg_pkg::MOSAIC_L1D_SETS;
localparam int unsigned CORE_L1D_WAYS         = mosaic_cfg_pkg::MOSAIC_L1D_WAYS;
localparam int unsigned CORE_MSHR_ENTRIES     = mosaic_cfg_pkg::MOSAIC_MSHR_ENTRIES;
`endif
localparam int unsigned CORE_CACHE_SETS       = CORE_L1D_SETS;
localparam int unsigned CORE_CACHE_WAYS       = CORE_L1D_WAYS;
// The vector engine's VLEN, in bits, and the lane broker's budget, in lanes.
// Both are passed to the units that own them (mosaic_vec_* / mosaic_lane_broker)
// and exported, so the comparison reads the broker's own budget.
localparam int unsigned CORE_VEC_VLEN = mosaic_cfg_pkg::MOSAIC_VEC_VLEN;
localparam int unsigned CORE_VEC_UNITS = mosaic_cfg_pkg::MOSAIC_VEC_UNITS;
localparam int unsigned CORE_VEC_LANES = mosaic_cfg_pkg::MOSAIC_VEC_LANES;
localparam int unsigned CORE_VEC_SLOTS = CORE_VEC_UNITS * CORE_VEC_LANES;
localparam logic [3:0] CORE_LANE_QUOTA_MAX = 4'(CORE_VEC_SLOTS);
// The memory path's geometry, from the generated profile like everything else.
localparam int unsigned CORE_LQ_N    = mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES;
localparam int unsigned CORE_SQ_N    = mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES;
localparam int unsigned CORE_MEM_CNT_W = $clog2(CORE_LQ_N + 1);   // == clog2(SQ_N+1); p0: 4
// The store queue's exported entry layout, re-expressed here because a wire
// width has to be declared before the instance that drives it. The three fields
// below ARE the layout mosaic_store_queue and mosaic_load_queue both document
// (data_valid, data, size, imm, base, id at those offsets); the case asserts the
// three-way agreement at startup rather than trusting three copies of a formula.
localparam int unsigned CORE_MEM_ID_W  = $bits(mosaic_uop_pkg::uop_id_t);
// The event payload needs the store's own address, data and size as well as its
// identity, so every field of the view is named here and the two readers -- the
// payload bus below and the pre-commit negative control -- share one definition
// of the layout rather than two formulas that could drift.
localparam int unsigned CORE_SQ_OFF_DATA_VALID = 0;
localparam int unsigned CORE_SQ_OFF_ADDR_VALID = 1;
localparam int unsigned CORE_SQ_OFF_DATA       = 2;
localparam int unsigned CORE_SQ_OFF_SIZE       = CORE_SQ_OFF_DATA + CORE_XLEN;
localparam int unsigned CORE_SQ_OFF_IMM        = CORE_SQ_OFF_SIZE + 3;
localparam int unsigned CORE_SQ_OFF_BASE       = CORE_SQ_OFF_IMM + CORE_XLEN;
localparam int unsigned CORE_SQ_OFF_ID         = CORE_SQ_OFF_BASE + CORE_XLEN;
localparam int unsigned CORE_SQ_ENTRY_W        = CORE_SQ_OFF_ID + CORE_MEM_ID_W;
// I-064: the hart identity every packet this core emits carries. p0/p1/p2 are
// single-hart and the default keeps them bit-for-bit: the field is zero, which
// is exactly what the producers hardcoded before this package. The identity is
// the `hart` field of `mosaic_id_pkg::macro_id_t` (I-002's frozen field), so a
// multi-hart build changes one field's *meaning* rather than every interface --
// which is what mosaic_uop_pkg's header anticipated.
localparam int unsigned CORE_HART_W = mosaic_id_pkg::MOSAIC_ID_W_HART;

module mosaic_core #(
    // The hart this core is (I-064). Default 0: every existing instantiation,
    // every existing case and ACT4 build the machine they always built.
    parameter int unsigned HART_ID = 0,
    // The PC this hart resets to. Default is the platform's reset vector, so a
    // driver that does not override it boots where it always did; the two-hart
    // wrapper gives each hart its own so they can run different programs.
    parameter logic [63:0] RESET_PC = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR
) (
    input  logic                        clk,
    input  logic                        rst,

    // ------------------------------------------------- the fabric strategy
    // I-029. Low is the fixed machine this core has always been: dispatch's
    // alternating cluster affinity, rename's allocator without the I-032 bank
    // preference, and no local bypass (I-027). High enables the fabric --
    // dynamic steering (I-029), the bank preference fed by the routing
    // decision, and the cluster bypass -- so a case can run one program
    // through both strategies and compare. It is a *runtime* input, not a
    // parameter, and it is one toggle because the comparison must be on equal
    // resources: the same core, the same program, the same seed, one bit.
    input  logic                        fab_dyn_i,
    input  logic [1:0]                  fab_sched_mode_i,

    // ------------------------------------------------- the L1 cache path (I-042)
    // A *runtime* enable for the integrated L1 instruction and data caches,
    // exactly as `fab_dyn_i` is a runtime strategy bit. Low is the machine this
    // core has always been -- the caches are a wire and every access goes to the
    // memory service unchanged, with no added cycle. High puts the caches in the
    // path: a request goes to the cache only when the *platform map* says its
    // address is cacheable, and every other access (MMIO, the boot ROM, an
    // atomic) bypasses with its own size and strobes. `cache.integrated_path`
    // runs one program with this low and again with it high and requires the
    // architectural result to be identical.
    input  logic                        cache_en_i,

    // -------------------------------------- the locality path switches (I-060)
    // Two runtime bits, like `cache_en_i`: the clean-copy locality buffer and
    // the bounded prefetcher are each off at 0, so every driver that predates
    // this package (all of them leave these at their default 0) builds the
    // machine it always built. `loc_snoop_all_i` is the broadcast invalidation
    // (a shootdown or a global flush) that a coherent fabric would drive; with
    // one hart it is an input so a case can drive the eighth invalidation
    // source from the core.
    input  logic                        loc_llb_en_i,
    input  logic                        loc_pf_en_i,
    input  logic [1:0]                  loc_pf_conf_thresh_i,
    input  logic                        loc_snoop_all_i,

    // ----------------------------------------- the runtime lane quota (I-059)
    // A *runtime* control port, like `fab_dyn_i`: the vector engine's lane
    // quota is a resource share, not architectural state, so it is not a CSR
    // and `vl`/`vlenb` must not move when it changes. The broker changes the
    // committed quota only at a vector instruction boundary after a drain.
    // Every driver that predates the vector work leaves `req_valid` low, so the
    // quota stays at its reset value of 8 and behaviour is unchanged.
    input  logic                        lane_quota_req_i,
    input  logic [3:0]                  lane_quota_val_i,

    // ------------------------------------------ the vector coalescing switch (I-084)
    // I-061's same-hart, same-beat line coalescing was enabled unconditionally
    // in the core's vector memory path (`exec_coalesce_i` tied high). The
    // equal-resource comparison of I-084 needs it as a *variable*, so it is
    // exposed as the one switch the comparison flips: high turns coalescing off
    // for the run, low (the reset value in every driver that predates this
    // package) leaves it on, exactly as before, so no existing machine moves.
    // It is not architectural: coalescing changes only how many memory requests
    // carry the same bytes, never which bytes are read or written.
    input  logic                        vec_coalesce_dis_i,

    // ------------------------------------------------- instruction memory port
    output logic                        imem_req_valid,
    output mosaic_uop_pkg::mem_req_t    imem_req,
    input  logic                        imem_req_ready,
    output logic [CORE_REQ_ID_W-1:0]    imem_req_id,
    output logic [CORE_EPOCH_W-1:0]     imem_req_epoch,
    input  logic                        imem_rsp_valid,
    output logic                        imem_rsp_ready,
    input  mosaic_uop_pkg::mem_rsp_t    imem_rsp,
    input  logic [CORE_REQ_ID_W-1:0]    imem_rsp_id,
    input  logic [CORE_EPOCH_W-1:0]     imem_rsp_epoch,
    input  logic [2:0]                  imem_rsp_len,

    // -------------------------------------------------------- data memory port
    output logic                        dmem_req_valid,
    output mosaic_uop_pkg::mem_req_t    dmem_req,
    input  logic                        dmem_req_ready,
    input  logic                        dmem_rsp_valid,
    output logic                        dmem_rsp_ready,
    input  mosaic_uop_pkg::mem_rsp_t    dmem_rsp,

    // ------------------------------------- the coherence notification (I-040)
    // A write another agent performed on the shared memory. It reaches the
    // reservation manager shared by the LSU pipes and has no effect on any
    // access: with one hart and no cache this port *is* the invalidation
    // interface a coherent fabric would otherwise supply, and a single-hart
    // machine that ties it low behaves exactly as before. See I-040's report for
    // what stands in for the second agent in the p0 profile.
    input  logic                        ext_write_valid,
    input  logic [63:0]                 ext_write_addr,
    input  logic [3:0]                  ext_write_bytes,

    // ---------------------------------------------------- LR/SC observation
    // The reservation and what the LR/SC path did, exported so the case can
    // require the *state* an LR establishes and each invalidation source
    // destroys, rather than only the SC status that state produces.
    output logic                        o_mem_res_valid,
    output logic [63:0]                 o_mem_res_granule,
    output logic [31:0]                 o_mem_lr_ctr,
    output logic [31:0]                 o_mem_sc_ok_ctr,
    output logic [31:0]                 o_mem_sc_fail_ctr,
    output logic [31:0]                 o_mem_res_ext_inval_ctr,
    // The class of the transaction the data port is carrying: 0 ordinary,
    // 1 AMO, 2 LR, 3 SC (valid while a transaction is in flight).
    output logic [1:0]                  o_mem_dmem_kind,
    // Request mux owner, valid with dmem_req_valid: 1 endpoint, 2 PTW,
    // 3 vector, 4 instruction PTW. This is the selector latched on acceptance.
    output logic [2:0]                  o_mem_req_owner,

    // ------------------------------------------------- the locality path (I-060)
    // What the integrated locality structures did. They are counters, not
    // control: nothing in the core reads them, and the case that owns the
    // integration is the only consumer.
    output logic [31:0]                 o_loc_llb_hit,
    output logic [31:0]                 o_loc_llb_miss,
    output logic [31:0]                 o_loc_llb_bypass,
    output logic [31:0]                 o_loc_llb_fill,
    output logic [31:0]                 o_loc_llb_fill_refused,
    output logic [31:0]                 o_loc_llb_inv,
    output logic [31:0]                 o_loc_mem_line,
    output logic [31:0]                 o_loc_pf_issued,
    output logic [31:0]                 o_loc_pf_useful,
    output logic [31:0]                 o_loc_pf_useless,
    output logic [31:0]                 o_loc_pf_late,
    output logic [31:0]                 o_loc_pf_cancelled,
    output logic [31:0]                 o_loc_pf_admitted,
    output logic [31:0]                 o_loc_pf_fill,
    output logic [31:0]                 o_loc_pf_fill_refused,
    output logic [31:0]                 o_loc_pf_mem,

    // ------------------------------------------------------ retire event stream
    output logic [CORE_RET_N-1:0]       ev_valid,
    output logic [CORE_RET_N-1:0]       ev_trap,
    output logic [CORE_RET_N*CORE_SEQ_W-1:0]  ev_seq,
    output logic [CORE_RET_N*CORE_XLEN-1:0]   ev_pc,
    // I-041: the instruction's own length (2 or 4 bytes) and its own bits, so a
    // consumer can tell a compressed instruction from a 32-bit one without
    // inferring the length from the PC, which alignment does not decide.
    output logic [CORE_RET_N*CORE_SIZE_W-1:0] ev_len,
    output logic [CORE_RET_N*32-1:0]          ev_insn,
    output logic [CORE_RET_N*CORE_RET_ID_W-1:0] ev_id,
    output logic [CORE_RET_N-1:0]       ev_reg_we,
    output logic [CORE_RET_N*CORE_RD_W-1:0]   ev_rd,
    output logic [CORE_RET_N*CORE_XLEN-1:0]   ev_value,
    output logic [CORE_RET_N-1:0]       ev_store,
    output logic [CORE_RET_N*CORE_XLEN-1:0]   ev_store_addr,
    output logic [CORE_RET_N*CORE_XLEN-1:0]   ev_store_data,
    output logic [CORE_RET_N*CORE_SIZE_W-1:0] ev_store_size,
    // The CSR and trap halves of the same frozen record. `ev_csr_*` are
    // presented for a retiring CSR instruction that writes (`csr_write_valid`),
    // and `ev_trap_cause`/`ev_trap_tval` for a lane that trapped -- from the
    // buffer's exception bit or from a trap the system unit resolved.
    output logic [CORE_RET_N-1:0]       ev_csr_we,
    output logic [CORE_RET_N*CORE_CSR_W-1:0]  ev_csr_addr,
    output logic [CORE_RET_N*CORE_XLEN-1:0]   ev_csr_value,
    output logic [CORE_RET_N*CORE_XLEN-1:0]   ev_trap_cause,
    output logic [CORE_RET_N*CORE_XLEN-1:0]   ev_trap_tval,

    /* verilator lint_on UNUSEDSIGNAL */

    // ---------------------------------------------- the memory path (I-033..I-038)
    // The integrated LSU's evidence, brought out so CASE=core.mem_program can
    // state what the memory path did rather than infer it from the final memory
    // image: how many accesses were allocated, issued to the endpoint and
    // completed; how many load bytes came from a store and how many from memory;
    // how many stores were authorised, drained and squashed; and how often a
    // memory insert had to wait. They are counters, not control -- nothing in
    // the core reads them.
    output logic [31:0]                 o_mem_lq_alloc,
    output logic [31:0]                 o_mem_lq_issue,
    output logic [31:0]                 o_mem_lq_done,
    output logic [31:0]                 o_mem_lq_blocked,
    output logic [31:0]                 o_mem_lq_fwd_bytes,
    output logic [31:0]                 o_mem_lq_mem_bytes,
    output logic [31:0]                 o_mem_lq_fault,
    output logic [31:0]                 o_mem_lq_query_mismatch,
    output logic [31:0]                 o_mem_lq_occupied,
    output logic [31:0]                 o_mem_sq_alloc,
    output logic [31:0]                 o_mem_sq_commit,
    output logic [31:0]                 o_mem_sq_commit_stale,
    output logic [31:0]                 o_mem_sq_drain,
    output logic [31:0]                 o_mem_sq_squash,
    output logic [31:0]                 o_mem_sq_spared,
    output logic [31:0]                 o_mem_sq_occupied,
    output logic [31:0]                 o_mem_sq_auth,
    output logic [31:0]                 o_mem_sq_fault,
    output logic [31:0]                 o_mem_lsu_txn,
    output logic [31:0]                 o_mem_lsu_misaligned,
    output logic [31:0]                 o_mem_lsu_access_fault,
    // The endpoint's own "a transaction is outstanding" flag. It is the third
    // term of the FENCE/FENCE.I drain rule (I-037): a store leaves the queue when
    // the endpoint accepts it, so "the store queue is empty" does not by itself
    // mean the memory path has drained.
    output logic                        o_mem_lsu_busy,
    output logic [31:0]                 o_mem_ins_stall,
    output logic                        o_mem_squash_valid,
    // ------------------------------------------------- the device path (I-038)
    // What the serializer classified and how it behaved. `o_mem_dev_txn` counts
    // the accesses it presented to the memory system as device accesses (the
    // attribute below), `o_mem_ram_txn` the ordinary ones, and `o_mem_dev_wait`
    // the cycles a device access was offered but refused because it was not yet
    // irreversible-safe -- the evidence that the non-speculation gate was
    // exercised rather than merely declared.
    output logic [31:0]                 o_mem_dev_txn,
    output logic [31:0]                 o_mem_ram_txn,
    output logic [31:0]                 o_mem_dev_wait,
    // The cycles device transactions spent held in the serializer's register
    // waiting for the endpoint. With `o_mem_dev_txn` it is the device path's own
    // cost, measured: the register boundary the serializer adds to an access.
    output logic [31:0]                 o_mem_dev_hold,
    // The device attribute and the identity of the access the endpoint is
    // serving, aligned with the data port: a testbench reads them in the cycle
    // it accepts a transaction and can require the attribute to match the
    // address's region and every device identity to appear exactly once.
    output logic                        o_mem_dmem_dev,
    output logic [CORE_MEM_ID_W-1:0]    o_mem_dmem_id,
    output logic [31:0]                 o_dbg_mmio,

    // -------------------------------------------------------------- evidence
    output logic [31:0]                 o_commit_ctr,
    output logic [31:0]                 o_illegal_ctr,
    output logic [31:0]                 o_redirect_ctr,
    output logic [31:0]                 o_recovering_ctr,
    output logic [31:0]                 o_cycle_ctr,
    // Per-cluster observation, one entry per elaborated cluster (indexed 0..
    // MOSAIC_CLUSTERS-1): live IQ occupancy, the current grant and the
    // per-class execution counters the fabric cases report. `o_muldiv_ctr` is
    // the shared MUL/DIV route's counter, reached through cluster 0's queue.
    output logic [31:0]                 o_c_count [0:CORE_CLUSTERS-1],
    output logic                        o_c_grant_valid [0:CORE_CLUSTERS-1],
    output logic [CORE_UOP_ID_W-1:0]    o_c_grant_uop [0:CORE_CLUSTERS-1],
    output logic [31:0]                 o_c_alu_ctr [0:CORE_CLUSTERS-1],
    output logic [31:0]                 o_c_branch_ctr [0:CORE_CLUSTERS-1],
    output logic [31:0]                 o_muldiv_ctr,
    output logic                        o_wb_pub_valid,
    output logic [CORE_IDX_W-1:0]       o_wb_pub_index,
    output logic [CORE_RGEN_W-1:0]      o_wb_pub_gen,
    output logic [CORE_XLEN-1:0]        o_wb_pub_value,
    output logic [31:0]                 o_wb_wr_ctr,
    output logic [31:0]                 o_wb_wake_ctr,
    output logic [31:0]                 o_wb_stale_ctr,
    output logic [31:0]                 o_wb_dup_ctr,
    output logic [31:0]                 o_wb_collision_ctr,
    output logic [31:0]                 o_wb_drop_ctr,
    output logic [CORE_TAG_W:0]         o_free_count,
    output logic [31:0]                 o_squash_not_committed_ctr,
    output logic [31:0]                 o_squash_underflow_ctr,
    output logic [31:0]                 o_journal_overflow_ctr,
    output logic [31:0]                 o_rob_occupied,
    output logic [31:0]                 o_rob_free,
    output logic [31:0]                 o_desc_live,
    output logic                        o_rename_boundary,
    output logic [31:0]                 o_redir_act_ctr,
    output logic [31:0]                 o_redir_wait_ctr,
    output logic [31:0]                 o_redir_dead_ctr,
    // ---------------------------------------------- the redirect, and the squash
    // The redirect pulse and its target, so a case can check that the redirect
    // goes where the resolved branch said instead of inferring it from the
    // retirement stream; and the rename recovery counters, so the checkpoint's
    // precondition and the squash's acceptance are observable rather than
    // asserted in prose.
    output logic                        o_redirect_valid,
    output logic [CORE_XLEN-1:0]        o_redirect_pc,
    // The front end's own PC, so the effect of a redirect on the fetch stream is
    // observable rather than inferred from the retirement stream: the cycle
    // after a redirect this must be the redirect's target.
    output logic [CORE_XLEN-1:0]        o_fetch_pc,
    output logic [31:0]                 o_squash_acc_ctr,
    output logic [31:0]                 o_ckpt_ctr,
    // The redirect arbiter's inputs and decision, so a failing case can say
    // which one of them was wrong instead of only that no redirect came.
    // Generated layout: per cluster c (0..CORE_CLUSTERS-1), a window of
    // CORE_RDW_WIN bits at [CORE_RDW_WIN*c +: CORE_RDW_WIN]:
    //   {+0 valid, +1 taken, [+2 +: CORE_IDX_W] rob index,
    //    [+2+CORE_IDX_W +: CORE_RGEN_W] rob generation}
    // then, at base = CORE_RDW_WIN*CORE_CLUSTERS:
    //   {base+0 head_valid, base+1 head_retire,
    //    [base+2 +: CORE_IDX_W] head_index,
    //    [base+2+CORE_IDX_W +: CORE_RGEN_W] head_gen,
    //    base+2+CORE_IDX_W+CORE_RGEN_W+0 act_valid, +1 act_taken,
    //    +2 barrier, +3 recovering,
    //    [base+6+CORE_IDX_W+CORE_RGEN_W +: CORE_OCC_W] rob occupied}
    output logic [CORE_REDIR_DBG_W-1:0] o_dbg_redir_bundle,
    // The fetch unit's own response classification and output register, so a
    // failing case can say why an instruction did or did not reach the decoder.
    output logic [127:0]                o_dbg_fetch_state,
    // ------------------------------------------------- CSR / trap / interrupt
    // The platform's interrupt sources and the time the CSR file reads for
    // `time`. Level-sensitive and asynchronous in real time; mosaic_interrupt
    // synchronises them. The p0 map wires these to the CLINT's msip and its
    // timer comparison, and to the (absent) PLIC output.
    input  logic                        irq_soft_i,
    input  logic                        irq_timer_i,
    input  logic                        irq_ext_i,
    input  logic [CORE_XLEN-1:0]        mtime_i,

    // The CSR file's architectural state, so a case can state what a trap left
    // behind instead of inferring it from the retirement stream.
    output logic [CORE_XLEN-1:0]        o_csr_mstatus,
    output logic [CORE_XLEN-1:0]        o_csr_mtvec,
    output logic [CORE_XLEN-1:0]        o_csr_mepc,
    output logic [CORE_XLEN-1:0]        o_csr_mcause,
    output logic [CORE_XLEN-1:0]        o_csr_mtval,
    output logic [CORE_XLEN-1:0]        o_csr_mscratch,
    output logic [CORE_XLEN-1:0]        o_csr_mie,
    output logic [CORE_XLEN-1:0]        o_csr_mip,
    // F/D (I-050): the FP control/status state, so a case observes the
    // architectural fflags/frm/fcsr a program reads rather than inferring them.
    output logic [CORE_XLEN-1:0]        o_csr_fcsr,
    output logic [4:0]                  o_csr_fflags,
    output logic [2:0]                  o_csr_frm,
    // FP evidence: issue/commit/flags counters and the merge count, plus the
    // live FP architectural map pointer for diagnosis.
    output logic [31:0]                 o_fp_issue_ctr,
    output logic [31:0]                 o_fp_commit_ctr,
    output logic [31:0]                 o_fp_flags_ctr,
    output logic [31:0]                 o_fp_merge_ctr,
    // ---------------------------------------------- the vector engine (I-059)
    // The architectural vector CSRs, the engine's own progress counters, and
    // three packed observation words. Nothing in the core reads any of them;
    // they exist so CASE=vec.integrated can state what the integrated machine
    // did rather than infer it.
    output logic [63:0]                 o_vec_vtype,
    output logic [63:0]                 o_vec_vl,
    output logic [63:0]                 o_vec_vstart,
    output logic [63:0]                 o_vec_vcsr,
    output logic [63:0]                 o_vec_vlenb,
    output logic [63:0]                 o_vec_vlmax,
    output logic                        o_vec_vill,
    output logic [31:0]                 o_vec_macro_ctr,
    output logic [31:0]                 o_vec_elem_ctr,
    output logic [31:0]                 o_vec_trap_ctr,
    output logic [31:0]                 o_vec_retire_ctr,
    output logic [31:0]                 o_vec_fault_ctr,
    output logic [31:0]                 o_vec_lsu_req_ctr,
    output logic [31:0]                 o_vec_chain_accept_ctr,
    output logic [31:0]                 o_vec_chain_refuse_ctr,
    output logic [31:0]                 o_vec_desc_alloc_ctr,
    output logic [31:0]                 o_vec_desc_release_ctr,
    output logic [31:0]                 o_vec_alu_elems,
    output logic [31:0]                 o_vec_alu_src_rd_ctr,
    output logic [63:0]                 o_vec_alu_acc,
    output logic [31:0]                 o_vec_vrf_rd_ctr,
    output logic [31:0]                 o_vec_vrf_wr_ctr,
    output logic [31:0]                 o_vec_vrf_bad_ctr,
    output logic [31:0]                 o_vec_vrf_rows,
    output logic [31:0]                 o_vec_vrf_banks,
    output logic [63:0]                 o_vec_dbg0,
    output logic [63:0]                 o_vec_dbg1,
    output logic [63:0]                 o_vec_dbg2,
    // ---------------------------------------------- the lane broker (I-059)
    // The committed quota, the request it is holding, the generation, and the
    // boundary/acknowledgement evidence. `o_lane_elem_ctr` is eight 32-bit
    // per-lane element counts packed lane 0 in the least significant slice:
    // the direct statement that the quota changed *how many lanes worked on the
    // elements* and never *which elements exist*.
    output logic [3:0]                  o_lane_quota,
    output logic [3:0]                  o_lane_req_quota,
    output logic [7:0]                  o_lane_gen,
    output logic                        o_lane_busy,
    output logic                        o_lane_stop_admit,
    output logic                        o_lane_macro_live,
    output logic [31:0]                 o_lane_publish_ctr,
    output logic [31:0]                 o_lane_ack_req_ctr,
    output logic [31:0]                 o_lane_ack_ctr,
    output logic [31:0]                 o_lane_req_mid_macro_ctr,
    output logic [31:0]                 o_lane_pub_mid_macro_ctr,
    output logic [31:0]                 o_lane_abort_ctr,
    output logic [255:0]                o_lane_elem_ctr,
    // --------------------------------------------------- I-084 evidence
    // The three facts the equal-resource comparison needs and cannot derive
    // from anywhere else: the elements the vector coalescer removed from the
    // request stream (`o_vec_lsu_merge_ctr`, zero when coalescing is off), the
    // lane broker's budget (`o_lane_quota_max`/`o_lane_quota_reset`), and the
    // configured geometry of the two resources a performance comparison could
    // secretly change -- the integer PRF banks and the L1 (line bytes, sets,
    // ways). They are constants of the elaboration and counters of the run;
    // nothing in the core reads them.
    output logic [31:0]                 o_vec_lsu_merge_ctr,
    output logic [3:0]                  o_lane_quota_max,
    output logic [3:0]                  o_lane_quota_reset,
    output logic [31:0]                 o_geom_prf_banks,
    output logic [31:0]                 o_geom_cache_line_bytes,
    output logic [31:0]                 o_geom_cache_sets,
    output logic [31:0]                 o_geom_cache_ways,
    output logic [31:0]                 o_csr_wr_ctr,
    output logic [31:0]                 o_csr_illegal_wr_ctr,
    output logic [31:0]                 o_csr_trap_ctr,
    output logic [31:0]                 o_csr_mret_ctr,
    // The trap entry as it was presented to the CSR file: the pulse, its class,
    // its cause/tval, the interrupted PC and the vector the front end resumes
    // at. A case checks `mepc`/`mcause`/`mtval` against these rather than
    // against a value read back a cycle later.
    output logic                        o_trap_valid,
    output logic                        o_trap_is_irq,
    output logic [CORE_XLEN-1:0]        o_trap_cause,
    output logic [CORE_XLEN-1:0]        o_trap_tval,
    output logic [CORE_XLEN-1:0]        o_trap_epc,
    output logic [CORE_XLEN-1:0]        o_trap_target,
    // MRET: the pulse the CSR file saw and the PC it returns to.
    output logic                        o_mret_valid,
    output logic [CORE_XLEN-1:0]        o_mret_target,
    // ------------------------------------------------- privilege evidence (I-044)
    output logic [1:0]                  o_priv,
    output logic [63:0]                 o_medeleg,
    output logic [63:0]                 o_mideleg,
    output logic                        o_sret_valid,
    output logic [CORE_XLEN-1:0]        o_sret_target,
    output logic [63:0]                 o_sstatus,
    output logic [63:0]                 o_stvec,
    output logic [63:0]                 o_sepc,
    output logic [63:0]                 o_scause,
    output logic [63:0]                 o_stval,
    output logic [63:0]                 o_sscratch,
    output logic [63:0]                 o_satp,
    output logic [31:0]                 o_csr_sret_ctr,
    output logic [31:0]                 o_csr_trap_s_ctr,
    output logic [31:0]                 o_csr_priv_illegal_ctr,
    output logic [31:0]                 o_csr_priv_change_ctr,
    // ------------------------------------------- virtualization evidence (H)
    // The V=1 context and its trap metadata, so a case states what mode the
    // machine was in and what a guest-page fault left in htval instead of
    // inferring either. `o_v`/`o_vsatp`/`o_hgatp` are exactly the context the
    // translation path selects on; `o_vsepc` is the VS return target; `o_htval`
    // is the faulting GPA (>> 2) the trap path handed the CSR file. Every one
    // reads zero in a profile with no H.
    output logic                        o_v,
    output logic [63:0]                 o_vsatp,
    output logic [63:0]                 o_hgatp,
    output logic [63:0]                 o_hstatus,
    output logic [63:0]                 o_vsstatus,
    output logic [63:0]                 o_vstvec,
    output logic [63:0]                 o_vsepc,
    output logic [63:0]                 o_hedeleg,
    output logic [63:0]                 o_hideleg,
    output logic [63:0]                 o_htval,
    output logic [31:0]                 o_pmp_query_ctr,
    output logic [31:0]                 o_pmp_deny_ctr,
    output logic [31:0]                 o_pmp_fetch_deny_ctr,
    output logic [31:0]                 o_pmp_locked_ctr,
    // D5: how many times a store was refused by the PMP at authorisation, i.e.
    // how often the commit path took the store access fault. Zero in every
    // profile that implements no PMP entries.
    output logic [31:0]                 o_pmp_store_deny_ctr,
    // The shape of each decision, so a case can require *which* answer it got
    // rather than only whether the machine trapped: a denial that came from a
    // locked entry is a different fact from one that came from a low-numbered
    // unlocked entry above a broader region.
    output logic                        o_pmp_data_matched,
    output logic                        o_pmp_data_locked,
    output logic                        o_pmp_fetch_matched,
    output logic                        o_pmp_fetch_locked,
    output logic                        o_csr_pmp_sel,
    output logic [mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_CFG_W-1:0]  o_pmp_cfg,
    output logic [mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_ADDR_W-1:0] o_pmp_addr,
    // The interrupt decision and the WFI halt, straight from mosaic_interrupt.
    output logic                        o_irq_valid,
    output logic [CORE_XLEN-1:0]        o_irq_cause,
    output logic [7:0]                  o_irq_ctr,
    output logic                        o_wfi_halt,
    output logic [7:0]                  o_spurious_wake_ctr,
    output logic [7:0]                  o_halt_cycles,
    // Counters for the integration itself: system macros resolved at the head,
    // exception payloads captured from the writeback path, traps taken from
    // each source, and the two ways the capture could have been wrong.
    output logic [31:0]                 o_sys_exec_ctr,
    output logic [31:0]                 o_exc_capture_ctr,
    output logic [31:0]                 o_exc_gen_mismatch_ctr,
    output logic [31:0]                 o_trap_irq_ctr,
    output logic [31:0]                 o_sys_redirect_ctr,
    // The I-046 translation cache's own view: how many requests it served from
    // an entry, how many walked, and how many walk results a fence or a satp
    // write discarded before they could install.
    output logic [31:0]                 o_tlb_hit_ctr,
    output logic [31:0]                 o_tlb_miss_ctr,
    output logic [31:0]                 o_tlb_install_ctr,
    output logic [31:0]                 o_tlb_walk_ctr,
    output logic [31:0]                 o_tlb_stale_ctr,
    output logic [31:0]                 o_tlb_sfence_ctr,
    output logic [31:0]                 o_tlb_satp_flush_ctr,
    output logic [15:0]                 o_tlb_gen,
    // The instruction TLB is a second `mosaic_tlb` instance (I-046's fetch
    // side), and until now its counters were unconnected. Svinval (I-092 M44)
    // needs to say *which* caches a SINVAL.VMA reached, so the I-cache's
    // invalidate pulse, its hits and its installs are exposed on the same terms
    // the data TLB's are.
    output logic [31:0]                 o_itlb_sfence_ctr,
    output logic [31:0]                 o_itlb_hit_ctr,
    output logic [31:0]                 o_itlb_install_ctr,

    // ------------------------------------------------------- debug observability
    // The instructions and the ROB head, so a failing case can say what the
    // machine was doing instead of only that a count was wrong.
    output logic                        o_dbg_deliver_valid,
    output logic [CORE_XLEN-1:0]        o_dbg_deliver_pc,
    output logic [31:0]                 o_dbg_deliver_bits,
    output logic                        o_dbg_head_valid,
    output logic                        o_dbg_head_complete,
    output logic [CORE_IDX_W-1:0]       o_dbg_head_index,
    output logic [CORE_XLEN-1:0]        o_dbg_head_pc,
    output logic [4:0]                  o_dbg_desc_rd [0:CORE_RET_N-1],
    output logic [31:0]                 o_dbg_alloc_ctr,
    output logic [31:0]                 o_dbg_alloc_lane_ctr [0:CORE_ALLOC_N-1],
    output logic [31:0]                 o_dbg_group_ctr [0:CORE_ALLOC_N],
    output logic [31:0]                 o_dbg_insert_group_ctr,
    output logic [31:0]                 o_dbg_disp_occ_sum,
    output logic [31:0]                 o_dbg_iq_occ_sum,
    // The decoded-instruction queue's occupancy summed over cycles (its depth is
    // CORE_DBUF_DEPTH), and the cycles the allocation barrier held: together they
    // say whether the front end is starved of instructions or of permission.
    output logic [31:0]                 o_dbg_iqueue_occ_sum,
    output logic [31:0]                 o_dbg_barrier_ctr,
    output logic [31:0]                 o_dbg_group_offer_ctr,
    output logic [31:0]                 o_dbg_prefix_eligible_ctr,
    output logic [31:0]                 o_dbg_fetch_rsp_ctr,
    output logic [31:0]                 o_dbg_fetch_req_ctr,
    output logic [31:0]                 o_dbg_recover_ctr,
    output logic [31:0]                 o_dbg_ins_ctr,
    // The rename readiness state, so a case that stops making progress can name
    // the mapping that stalled instead of only that nothing retired:
    //   o_dbg_spec_map  one {generation, tag} pair per architectural register,
    //                   entry a at bits a*MAP_W +: MAP_W;
    //   o_dbg_gen_valid one bit per physical tag: "an allocation has taken this
    //                   tag since reset" (clear means the mapping, if any, is the
    //                   architectural initial mapping);
    //   o_dbg_wb_done   one bit per physical tag: "this tag's value has been
    //                   written back".
    // A tag named by a source with gen_valid clear and wb_done clear is exactly
    // the operand no wakeup will ever arrive for.
    output logic [CORE_ARCH_N*CORE_MAP_W-1:0] o_dbg_spec_map,
    output logic [CORE_PRF_N-1:0]       o_dbg_gen_valid,
    output logic [CORE_PRF_N-1:0]       o_dbg_wb_done,

    // ------------------------------------------------------- fabric evidence
    // I-029. What the dynamic steering decided and where macros went, straight
    // from mosaic_dispatch's `o_fab_*` ports, plus the bank the I-032
    // preference was driven with. All zero and static while `fab_dyn_i` is
    // low. Nothing in the core reads them.
    output logic [(CORE_CLUSTERS+2)*32-1:0] o_fab_unit_issues,
    output logic [6*32-1:0]             o_fab_reason_ctr,
    output logic [31:0]                 o_fab_grant_ctr,
    output logic [31:0]                 o_fab_stall_ctr,
    output logic [31:0]                 o_fab_reject_ctr,
    output logic [31:0]                 o_fab_units,
    output logic [31:0]                 o_fab_classes,
    output logic [31:0]                 o_fab_age_w,
    output logic [31:0]                 o_fab_occ_w,
    output logic [31:0]                 o_fab_unit_w,
    output logic [CORE_BANK_W-1:0]      o_fab_alloc_bank,
    // The cluster bypass (I-027), wired by I-029: what each cluster's slot did.
    // `o_fab_bp_hit_ctr` counts operands the slot resolved before the durable
    // wakeup, `o_fab_bp_captured_ctr` the producers it tapped, and
    // `o_fab_bp_flush_ctr` the redirects that cleared it.
    output logic [31:0]                 o_fab_bp_captured_ctr,
    output logic [31:0]                 o_fab_bp_hit_ctr,
    output logic [31:0]                 o_fab_bp_unauth_ctr,
    output logic [31:0]                 o_fab_bp_flush_ctr,
    output logic [31:0]                 o_fab_reconfig_ctr,

    // ------------------------------------------------------------------ PMU
    // I-076. The event-consistency counters CASE=pmu.trace_accounting
    // reconciles against a hand-computable trace. They are *implementation*
    // observability: none is architectural, none is readable through a CSR, and
    // no ISA reference can reproduce one. The case states exactly that, so a
    // debug counter is never presented as architectural evidence.
    //
    //   o_pmu_uop_insert_ctr  uops inserted into the cluster issue queues (a
    //                         macro may produce more than one uop; the ROB
    //                         counts macros, this counts uops). The IQ's
    //                         exactly-once invariant, stated in mosaic_iq.sv, is
    //                         insert == issue + kill + live occupancy, so these
    //                         three counters plus the o_c_count entries are a
    //                         closed account of every issued uop.
    //   o_pmu_uop_issue_ctr   uops granted (issued to an FU).
    //   o_pmu_uop_kill_ctr    uops killed in the IQ by a redirect.
    //   o_pmu_dcache_txn_ctr  CPU requests accepted by the L1D (loads + stores).
    //   o_pmu_dcache_hit_ctr  of those, served from a line present.
    //   o_pmu_dcache_miss_ctr of those, that missed (a refill starts).
    //   o_pmu_dcache_refill_ctr line fills the L1D requested from memory.
    //   o_pmu_dcache_wb_ctr   dirty-line writebacks the L1D issued.
    //   o_pmu_icache_miss_ctr instruction-side misses; the I-cache evidence
    //                         lives in the fetch path, not in the LSU.
    // hit + miss == txn for cacheable accesses, and refill == miss for a demand
    // fill: those are the no-under/double-count identities the case asserts.
    output logic [31:0]                 o_pmu_uop_insert_ctr,
    output logic [31:0]                 o_pmu_uop_issue_ctr,
    output logic [31:0]                 o_pmu_uop_kill_ctr,
    output logic [31:0]                 o_pmu_dcache_txn_ctr,
    output logic [31:0]                 o_pmu_dcache_hit_ctr,
    output logic [31:0]                 o_pmu_dcache_miss_ctr,
    output logic [31:0]                 o_pmu_dcache_refill_ctr,
    output logic [31:0]                 o_pmu_dcache_wb_ctr,
    output logic [31:0]                 o_pmu_icache_miss_ctr,

    // ----------------------------------- Unconventional microarchitecture (W3)
    input  logic                        unconv_lt_en_i     = 1'b0,
    input  logic                        unconv_mpp_en_i    = 1'b0,
    input  logic                        unconv_shadow_en_i = 1'b0,
    input  logic                        unconv_vrep_en_i   = 1'b0,
    input  logic                        unconv_bctrl_en_i  = 1'b0,
    input  logic                        unconv_spec_off_i  = 1'b0,

    output logic [31:0]                 o_unconv_lt_l_cnt,
    output logic [31:0]                 o_unconv_lt_t_cnt,
    output logic [31:0]                 o_unconv_rc_hit_cnt,
    output logic [31:0]                 o_unconv_rc_miss_cnt,
    output logic [31:0]                 o_unconv_fusion_pkt_cnt,
    output logic [31:0]                 o_unconv_mpp_issued_cnt,
    output logic [31:0]                 o_unconv_mpp_drop_cnt,
    output logic [31:0]                 o_unconv_tok_val_hit_cnt,
    output logic [31:0]                 o_unconv_tok_fallback_cnt,
    output logic [31:0]                 o_unconv_l0_hit_cnt,
    output logic [31:0]                 o_unconv_l0_inv_cnt,
    output logic [31:0]                 o_unconv_shadow_pf_cnt,
    output logic [31:0]                 o_unconv_vrep_comp_cnt,
    output logic [2:0]                  o_unconv_bctrl_mode,

    // Wave 1 Frontend: branch prediction, 64B fetch buffer, 2-wide packetizer
    input  logic                        fe_bpu_en_i        = 1'b0,
    input  logic                        fe_fast_fetch_en_i = 1'b0,
    output logic [31:0]                 o_fe_br_total_ctr,
    output logic [31:0]                 o_fe_br_mispred_ctr,
    output logic [31:0]                 o_fe_fbuf_hit_ctr,
    output logic [31:0]                 o_fe_fbuf_miss_ctr,
    output logic [31:0]                 o_fe_dual_push_ctr,
    output logic [31:0]                 o_fe_empty_cyc_ctr,

    // Wave 5 Stage 5/SMT & Dual-Core Fusion hooks (default-0, inactive otherwise)
    input  logic                        ext_admit_hold_i       = 1'b0,
    input  logic                        ext_borrow_wb_valid_i  = 1'b0,
    input  mosaic_uop_pkg::wb_event_t   ext_borrow_wb_ev_i     = '0,
    output logic                        ext_borrow_wb_ready_o,
    output logic                        o_inflight_busy,
    output logic [CORE_XLEN-1:0]        o_arch_pc,
    output logic [15:0]                 o_arch_asid
);

  // I-064: the hart identity as a 2-bit field, from the parameter. Declared
  // here (inside the module) because it reads the parameter, and used by every
  // producer of a `macro_id_t` in this file so the hart the packets carry and
  // the hart this core is cannot drift.
  localparam logic [CORE_HART_W-1:0] CORE_HART_ID = CORE_HART_W'(HART_ID);

  // ==========================================================================
  // Interconnect declarations (hoisted: a port connection must see its net)
  // ==========================================================================
  // fetch
  logic [CORE_XLEN-1:0]      fetch_pc_q;
  logic                      want_imem_req;
  logic                      fetch_slot_free;
  logic                      fetch_req_valid_int;
  logic                      fetch_out_valid, fetch_out_ready;
  logic [CORE_XLEN-1:0]      fetch_out_pc;
  // The fetch unit's delivered instruction bits, at the module scope. The decode
  // lanes each have their own lane-local copy of this name (see `g_dec`); the
  // module-scope one is the delivery the fetch unit is presenting right now, and
  // it is what the debug observation and the group's incoming lane read.
  logic [31:0]               fetch_deliv_bits;
  logic [2:0]                fetch_out_len;
  logic                      fetch_out_illegal, fetch_out_fault;
  // I-041: the fetch unit's own count of occupied request slots. It is what
  // holds the front end to one instruction in flight, which is what lets the PC
  // advance by the instruction's own length. The per-instruction length and
  // 16-bit flag the decoder reads are lane-local now (`g_dec[].fetch_insn16`),
  // because there is one per decode lane rather than one for the whole front
  // end; the single-lane declarations that used to sit here are gone with the
  // single-lane decode.
  logic [CORE_FETCH_CNT_W-1:0] fetch_outstanding;
  // The accepted response's liveness and its instruction's length, published by
  // the fetch unit; and the sequential PC computed from them.
  logic                      fetch_rsp_live;
  logic [2:0]                fetch_rsp_len;
  logic [CORE_XLEN-1:0]      fetch_next_pc;
  // The predictor offers no next PC in this integration (`pred_valid` is tied
  // low), so the fetch unit's advisory next-PC pair is left unconnected rather
  // than carried as a dead net.
  logic [127:0]              fetch_dbg_state;

  // ==========================================================================
  // Instruction-fetch translation (I-046, the fetch side)
  // ==========================================================================
  // The fetch address the I-cache request carries is translated through the same
  // walker and the same permission rule the data path uses, but through its own
  // translation cache. One I-TLB (`u_itlb`, a second `mosaic_tlb`) is consulted
  // before every S/U-mode fetch; a hit costs nothing (the probe is
  // combinational), and a miss holds the fetch until the walk resolves. The
  // request/response handshake is the TLB's own; the stage below is the
  // sequencing the fetch path needs that the data path's load stage already has.
  //
  // The states:
  //   FX_IDLE   no walk pending. With translation off, or a probe hit, the fetch
  //             may be issued this cycle with `fetch_xl_pa_c`.
  //   FX_WALK   a walk for `fetch_xl_va_q` is in flight; nothing may issue.
  //   FX_READY  the walk resolved to `fetch_xl_pa_q`; the fetch may issue once
  //             the PC still matches the latched VA.
  //   FX_FAULT  the walk faulted with `fetch_xl_cause_q`; the fault macro is
  //             presented to the decode group with the VA as its PC and the
  //             PC advances past it exactly as a PMP-refused fetch does.
  localparam logic [1:0] FX_IDLE = 2'd0, FX_WALK = 2'd1, FX_READY = 2'd2,
                         FX_FAULT = 2'd3;
  logic [1:0]  fetch_xl_state_q;
  logic [63:0] fetch_xl_va_q;      // the VA a pending walk is for
  logic [63:0] fetch_xl_pa_q;      // the resolved physical address
  // The resolved fault cause. Five bits: a V=1 fetch that fails either stage is
  // an instruction guest-page fault (20), which does not fit the four-bit class.
  logic [4:0]  fetch_xl_cause_q;
  // M53: the faulting GPA of that guest-page fault (already >> 2), latched with
  // the cause so the system macro that carries the fault to the trap can also
  // carry htval.
  logic [63:0] fetch_xl_htval_q;
  logic [63:0] fetch_xl_htinst_q;
  logic [63:0] fetch_xl_va_c, fetch_xl_pa_c;
  logic        fetch_xl_ready_c, fetch_xl_go_c;
  logic        fetch_xl_match_c, fetch_xl_want_c, fetch_xl_cancel_c;
  logic        fetch_xl_deliver_c, fetch_xl_offer_c, fetch_xl_deliv_pending_c;
  // The I-TLB's request/response and probe wires.
  logic        itlb_xl_req_valid, itlb_xl_req_ready;
  logic [63:0] itlb_xl_pa;
  logic        itlb_xl_rsp_valid, itlb_xl_fault;
  logic [3:0]  itlb_xl_cause;
  logic        itlb_xl_guest;
  logic [63:0] itlb_xl_htval;
  logic [63:0] itlb_xl_htinst;
  logic        itlb_hit_c;
  logic [63:0] itlb_hit_pa;
  // The I-TLB's own PTE port, merged onto the core's `dmem` port beside the
  // data-side walker's.
  logic        iptw_mem_req_valid, iptw_mem_req_ready, iptw_mem_we;
  logic [63:0] iptw_mem_addr, iptw_mem_wdata;
  logic [7:0]  iptw_mem_wstrb;
  logic        iptw_mem_rsp_valid, iptw_mem_rsp_ready, iptw_mem_fault;
  logic [63:0] iptw_mem_rdata;

  // control
  logic                      redirect_valid;
  logic [CORE_XLEN-1:0]      redirect_pc;
  logic                      rob_flush_pulse;
  logic                      cluster_flush_pulse;
  logic                      recovering;
  logic                      br_inflight;
  logic                      wfi_inflight_q;
  logic                      alloc_is_branch_macro;
  logic                      redir_act_valid, redir_act_taken;

  // decoded-instruction queue (the front end's depth)
  // Fetch runs ahead into a configured-depth queue. Its POP_W array presents
  // the next allocation prefix independently of the frontend's push-group
  // width. Dispatch pops exactly the accepted prefix; pressure never consumes
  // the remaining descriptors or their per-instruction PC/bits/length.
  //
  // ---------------------------------------------------- the decode group (S-1)
  // Up to `frontend.decode_width` instructions are assembled, decoded and
  // presented to the queue in one cycle. The group register holds deliveries the
  // queue could not take yet; it is bypassed combinationally, so an arriving
  // delivery joins the register's lanes and the whole prospective group is the
  // thing the decode lanes see. `grp_lane_*` is that prospective group and
  // `grp_ctl` is its decoded control words -- one per lane, from the lane-local
  // decode below. At width 1 the group is a wire in time: one delivery per
  // cycle, pushed in the cycle it arrives, exactly the machine that was here.
  logic [CORE_XLEN-1:0]        grp_lane_pc_q   [0:CORE_DECODE_W-1];
  logic [31:0]                 grp_lane_bits_q [0:CORE_DECODE_W-1];
  logic [2:0]                  grp_lane_len_q  [0:CORE_DECODE_W-1];
  logic [CORE_DECODE_W-1:0]    grp_lane_illegal_q;
  logic [CORE_DECODE_W-1:0]    grp_lane_fault_q;
  logic [CORE_DECODE_W-1:0]    grp_lane_pmp_q;
  logic [4:0]                  grp_lane_xcause_q [0:CORE_DECODE_W-1];
  logic [CORE_GRP_CNT_W-1:0]   grp_cnt_q;
  logic [CORE_XLEN-1:0]        grp_lane_pc   [0:CORE_DECODE_W-1];
  logic [31:0]                 grp_lane_bits [0:CORE_DECODE_W-1];
  logic [2:0]                  grp_lane_len  [0:CORE_DECODE_W-1];
  logic [CORE_DECODE_W-1:0]    grp_lane_illegal;
  logic [CORE_DECODE_W-1:0]    grp_lane_fault;
  logic [CORE_DECODE_W-1:0]    grp_lane_pmp;
  logic [4:0]                  grp_lane_xcause [0:CORE_DECODE_W-1];
  mosaic_pkg::decode_ctl_t     grp_ctl [0:CORE_DECODE_W-1];
  logic                        grp_in_valid;
  logic [CORE_XLEN-1:0]        grp_in_pc;
  logic [31:0]                 grp_in_bits;
  logic [2:0]                  grp_in_len;
  logic                        grp_in_illegal, grp_in_fault, grp_in_pmp;
  logic [4:0]                  grp_in_xcause;
  logic                        grp_take;
  logic                        grp_can_accept;
  logic [CORE_GRP_CNT_W-1:0]   grp_prov_cnt;
  logic                        grp_close;
  logic                        grp_push;
  logic                        grp_push_fire;
  logic                        iq_push_valid;
  logic [CORE_GRP_CNT_W-1:0]   iq_push_count;
  logic                      dbuf_valid [0:CORE_ALLOC_N-1];
  logic [CORE_XLEN-1:0]      dbuf_pc    [0:CORE_ALLOC_N-1];
  mosaic_pkg::decode_ctl_t   dbuf_ctl   [0:CORE_ALLOC_N-1];
  logic [2:0]                dbuf_len   [0:CORE_ALLOC_N-1];
  logic [31:0]               dbuf_bits  [0:CORE_ALLOC_N-1];
  logic                      dbuf_room, dbuf_hold;
  logic [CORE_POP_CNT_W-1:0] dbuf_pop_count;
  logic [CORE_DBUF_CNT_W-1:0] dbuf_occupancy;

  // dispatch
  logic [4:0]                alloc_rd_w [0:CORE_ALLOC_N-1];
  logic [2:0]                disp_rq_valid, disp_rq_written;
  logic [2:0][CORE_TAG_W-1:0]  disp_rq_tag;
  logic [2:0][CORE_IGEN_W-1:0] disp_rq_gen;

  // rename
  logic ren_alloc_req [0:CORE_ALLOC_N-1];
  logic ren_alloc_accepted [0:CORE_ALLOC_N-1];
  logic ren_alloc_exhausted [0:CORE_ALLOC_N-1];
  logic ren_alloc_squashed [0:CORE_ALLOC_N-1];
  logic ren_alloc_is_x0 [0:CORE_ALLOC_N-1];
  logic ren_alloc_new_valid [0:CORE_ALLOC_N-1];
  logic ren_alloc_is_fp [0:CORE_ALLOC_N-1];
  logic [CORE_TAG_W-1:0] ren_new_tag [0:CORE_ALLOC_N-1];
  logic [CORE_IGEN_W-1:0] ren_new_gen [0:CORE_ALLOC_N-1];
  logic [4:0] ren_rs_addr [0:3*CORE_ALLOC_N-1];
  logic ren_rs_is_fp [0:3*CORE_ALLOC_N-1];
  logic ren_rs_is_x0 [0:3*CORE_ALLOC_N-1];
  logic ren_rs_bypass [0:3*CORE_ALLOC_N-1];
  logic [CORE_TAG_W-1:0] ren_rs_tag [0:3*CORE_ALLOC_N-1];
  logic [CORE_IGEN_W-1:0] ren_rs_gen [0:3*CORE_ALLOC_N-1];
  logic [CORE_PRF_N-1:0] ren_gen_valid;
  logic                      ren_wb_valid;
  logic [CORE_TAG_W-1:0]     ren_wb_tag;
  logic [CORE_IGEN_W-1:0]    ren_wb_gen;
  logic                      ren_wb_accepted, ren_wb_stale, ren_wb_duplicate;
  logic                      ren_wb1_valid;
  logic [CORE_TAG_W-1:0]     ren_wb1_tag;
  logic [CORE_IGEN_W-1:0]    ren_wb1_gen;
  logic                      ren_wb1_accepted, ren_wb1_stale, ren_wb1_duplicate;
  logic ren_commit_valid [0:CORE_RET_N-1];
  logic [4:0] ren_commit_rd [0:CORE_RET_N-1];
  logic [CORE_TAG_W-1:0] ren_commit_tag [0:CORE_RET_N-1];
  logic [CORE_IGEN_W-1:0] ren_commit_gen [0:CORE_RET_N-1];
  logic ren_commit_is_fp [0:CORE_RET_N-1];
  logic                      ren_squash_underflow, ren_journal_overflow;
  logic                      ren_squash_not_committed, ren_ckpt_committed;
  logic                      ren_ckpt_valid, ren_squash, ren_squash_accepted;
  logic                      ren_flush_restore;
  logic                      fetch_redir_valid;
  logic                      dbuf_purge;
  logic                      redirect_delay_q;
  logic [CORE_TAG_W:0]       ren_free_count;
  logic [CORE_OCC_W-1:0] ren_journal_free_count;

  // descriptor store
  logic desc_wr_valid [0:CORE_ALLOC_N-1];
  logic [CORE_IDX_W-1:0] desc_wr_index [0:CORE_ALLOC_N-1];
  logic [CORE_TAG_W-1:0] desc_wr_tag [0:CORE_ALLOC_N-1];
  logic [CORE_PGEN_W-1:0] desc_wr_gen [0:CORE_ALLOC_N-1];
  logic [4:0] desc_wr_rd [0:CORE_ALLOC_N-1];
  logic desc_wr_reg_we [0:CORE_ALLOC_N-1];
  logic desc_wr_special [0:CORE_ALLOC_N-1];
  logic [31:0] desc_live_ctr;
  logic [4:0] desc_rd [0:CORE_RET_N-1];
  logic [2:0] desc_len [0:CORE_RET_N-1];
  logic [31:0] desc_insn [0:CORE_RET_N-1];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_PGEN_W-1:0] desc_gen [0:CORE_RET_N-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic desc_reg_we [0:CORE_RET_N-1];
  // The descriptor interface reports every lane's class; a singleton has no
  // younger retirement member whose boundary consumes this field.
  /* verilator lint_off UNUSEDSIGNAL */
  logic desc_special [0:CORE_RET_N-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic retire_clr_valid [0:CORE_RET_N-1];
  logic [CORE_IDX_W-1:0] retire_clr_index [0:CORE_RET_N-1];

  // ROB
  logic rob_alloc_valid [0:CORE_ALLOC_N-1];
  logic [CORE_TAG_W-1:0] rob_alloc_tag [0:CORE_ALLOC_N-1];
  logic [CORE_XLEN-1:0] rob_alloc_pc [0:CORE_ALLOC_N-1];
  logic [3:0] rob_alloc_num_uops [0:CORE_ALLOC_N-1];
  logic rob_alloc_exc [0:CORE_ALLOC_N-1];
  logic rob_alloc_open [0:CORE_ALLOC_N-1];
  logic rob_alloc_ok [0:CORE_ALLOC_N-1];
  logic rob_alloc_refused [0:CORE_ALLOC_N-1];
  logic [CORE_IDX_W-1:0] rob_alloc_index [0:CORE_ALLOC_N-1];
  logic [CORE_RGEN_W-1:0] rob_alloc_gen [0:CORE_ALLOC_N-1];
  logic                      rob_cmp_valid;
  logic [CORE_IDX_W-1:0]     rob_cmp_index;
  logic [CORE_RGEN_W-1:0]    rob_cmp_gen;
  logic [CORE_UOP_W-1:0]     rob_cmp_uop;
  logic                      rob_cmp_exc;
  logic                      rob_cmp_accepted, rob_cmp_duplicate, rob_cmp_stale;
  logic                      rob_cmp_bad_uop;
  logic                      rob_cmp1_valid;
  logic [CORE_IDX_W-1:0]     rob_cmp1_index;
  logic [CORE_RGEN_W-1:0]    rob_cmp1_gen;
  logic [CORE_UOP_W-1:0]     rob_cmp1_uop;
  logic                      rob_cmp1_exc;
  logic                      rob_cmp1_accepted, rob_cmp1_duplicate, rob_cmp1_stale;
  logic                      rob_cmp1_bad_uop;
  logic rob_retire_ack [0:CORE_RET_N-1];
  logic rob_head_valid [0:CORE_RET_N-1];
  logic rob_head_ready [0:CORE_RET_N-1];
  logic rob_head_complete [0:CORE_RET_N-1];
  logic rob_head_exc [0:CORE_RET_N-1];
  logic [CORE_IDX_W-1:0] rob_head_index [0:CORE_RET_N-1];
  logic [CORE_RGEN_W-1:0] rob_head_gen [0:CORE_RET_N-1];
  logic [CORE_TAG_W-1:0] rob_head_tag [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0] rob_head_pc [0:CORE_RET_N-1];
  logic [CORE_OCC_W-1:0]     rob_occupied, rob_free_rob;

  // clusters -- one bus set per elaborated cluster (0..CORE_CLUSTERS-1). The
  // per-cluster insert, result, redirect and observation ownership is real for
  // every configured count: the generate below builds one mosaic_cluster per
  // index and every consumer here is indexed by the same cluster identity.
  logic                      c_ins_valid [0:CORE_CLUSTERS-1];
  logic                      c_ins_ready [0:CORE_CLUSTERS-1];
  logic [CORE_UOP_ID_W-1:0]  c_ins_uop [0:CORE_CLUSTERS-1];
  mosaic_uop_pkg::uop_meta_t c_ins_meta [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_ins_imm [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]     c_s1_tag [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]     c_s2_tag [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]     c_s3_tag [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]     c_dst_tag [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]    c_s1_gen [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]    c_s2_gen [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]    c_s3_gen [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]    c_dst_gen [0:CORE_CLUSTERS-1];
  logic                      c_s1_rdy [0:CORE_CLUSTERS-1];
  logic                      c_s2_rdy [0:CORE_CLUSTERS-1];
  logic                      c_s3_rdy [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_s1_val [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_s2_val [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_s3_val [0:CORE_CLUSTERS-1];
  mosaic_uop_pkg::wb_event_t c_wb_ev [0:CORE_CLUSTERS-1];
  logic                      c_wb_valid [0:CORE_CLUSTERS-1];
  logic                      c_wb_ready [0:CORE_CLUSTERS-1];
  // The shared MUL/DIV unit's completion (merged with FP's onto one WB port).
  mosaic_uop_pkg::wb_event_t md_wb_ev;
  logic                      md_wb_valid, md_wb_ready;
  logic                      c_redir_valid [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_redir_pc [0:CORE_CLUSTERS-1];
  logic [CORE_IDX_W-1:0]     c_redir_idx [0:CORE_CLUSTERS-1];
  logic [CORE_RGEN_W-1:0]    c_redir_gen [0:CORE_CLUSTERS-1];
  logic                      c_redir_taken [0:CORE_CLUSTERS-1];
  logic [CORE_CLUSTERS-1:0]  redir_ack_vec;
  logic                      c_flush_busy [0:CORE_CLUSTERS-1];
  // The shared MUL/DIV and FP route. Dispatch pins those macros to cluster 0's
  // queue, so cluster 0's grant ports are the ones the units see; the arrays
  // exist so every cluster's ports are wired the same way and the others are
  // structurally quiescent.
  logic                      c_md_req_valid [0:CORE_CLUSTERS-1];
  logic                      c_md_req_ready [0:CORE_CLUSTERS-1];
  mosaic_pkg::md_op_e        c_md_req_op [0:CORE_CLUSTERS-1];
  logic                      c_md_req_w [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_md_req_a [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_md_req_b [0:CORE_CLUSTERS-1];
  logic [CORE_IDX_W-1:0]     c_md_req_rob_index [0:CORE_CLUSTERS-1];
  logic [CORE_RGEN_W-1:0]    c_md_req_rob_gen [0:CORE_CLUSTERS-1];
  logic [CORE_UOP_W-1:0]     c_md_req_uop_index [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]     c_md_req_dst_tag [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]    c_md_req_dst_gen [0:CORE_CLUSTERS-1];
  logic                      c_fp_req_valid [0:CORE_CLUSTERS-1];
  logic                      c_fp_req_ready [0:CORE_CLUSTERS-1];
  mosaic_pkg::fp_op_e        c_fp_req_op [0:CORE_CLUSTERS-1];
  logic                      c_fp_req_fmt [0:CORE_CLUSTERS-1];
  logic [2:0]                c_fp_req_rm [0:CORE_CLUSTERS-1];
  logic                      c_fp_req_dst_fp [0:CORE_CLUSTERS-1];
  logic                      c_fp_req_src1_fp [0:CORE_CLUSTERS-1];
  logic                      c_fp_req_src2_fp [0:CORE_CLUSTERS-1];
  logic                      c_fp_req_iw [0:CORE_CLUSTERS-1];
  logic                      c_fp_req_is [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_fp_req_a [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_fp_req_b [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_fp_req_c [0:CORE_CLUSTERS-1];
  logic [CORE_IDX_W-1:0]     c_fp_req_rob_index [0:CORE_CLUSTERS-1];
  logic [CORE_RGEN_W-1:0]    c_fp_req_rob_gen [0:CORE_CLUSTERS-1];
  logic [CORE_UOP_W-1:0]     c_fp_req_uop_index [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]     c_fp_req_dst_tag [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]    c_fp_req_dst_gen [0:CORE_CLUSTERS-1];
  logic [31:0]               c_md_ctr [0:CORE_CLUSTERS-1];
  // I-029: the clusters' bypass evidence, summed into the core's own
  // fabric outputs below.
  logic [31:0]               c_wu2_matched [0:CORE_CLUSTERS-1];
  logic [31:0]               c_bp_captured [0:CORE_CLUSTERS-1];
  logic [31:0]               c_bp_unauth [0:CORE_CLUSTERS-1];
  logic [31:0]               c_bp_flush [0:CORE_CLUSTERS-1];
  logic [31:0]               c_count [0:CORE_CLUSTERS-1];
  // Issue-queue occupancy summed over cycles, so the case can report a mean
  // depth: the resource that becomes binding as allocation widens.
  logic [31:0]               iq_occ_sum;
  logic [31:0]               iqueue_occ_sum;
  logic [31:0]               barrier_ctr;
  logic [31:0]               fetch_rsp_ctr, fetch_req_ctr, recover_ctr;
  // I-029: the strategy the fabric actually sees. `MOSAIC_FAB_MUTANT_NO_DELTA`
  // is the measurement control: it holds this low whatever the input says, so
  // the "dynamic" run of the case is the fixed machine and the case's
  // measurable-difference check has nothing to measure and must fail. It is the
  // control for the comparison itself, not for the policy.
  logic                      fab_dyn_use;
`ifdef MOSAIC_FAB_MUTANT_NO_DELTA
  assign fab_dyn_use = 1'b0;
`else
  assign fab_dyn_use = fab_dyn_i;
`endif

  // I-029 measurement instrumentation: the step table in
  // results/reports/I-029-fabric.md is measured by building the case with
  // exactly one of these defined, which disables one integration step while
  // leaving the others on. They are *not* controls -- a control must fail, a
  // step build is a partial fabric -- and no registered run defines one.
  logic fab_dyn_steer, fab_dyn_bank, fab_dyn_bp;
`ifdef MOSAIC_FAB_STEP_NO_STEERING
  assign fab_dyn_steer = 1'b0;
`else
  assign fab_dyn_steer = fab_dyn_use;
`endif
`ifdef MOSAIC_FAB_STEP_NO_BANK
  assign fab_dyn_bank = 1'b0;
`else
  assign fab_dyn_bank = fab_dyn_use;
`endif
`ifdef MOSAIC_FAB_STEP_NO_BYPASS
  assign fab_dyn_bp = 1'b0;
`else
  assign fab_dyn_bp = fab_dyn_use && (fab_sched_mode_i != 2'd2);
`endif
  // I-029: the allocation-time affinity, one entry per allocation lane; the
  // I-032 bank preference is driven from it while the fabric is on. Dispatch
  // exports each lane's home bank itself (target cluster % PRF banks), so the
  // core no longer folds the cluster index -- and never folds a renamed tag,
  // which would close a combinational cycle through the allocator. The
  // o_fab_alloc_bank observation keeps reporting lane 0's hint, the same
  // scalar the fabric/perf cases sampled before the per-lane cutover.
  localparam int unsigned CORE_TGT_W = (CORE_CLUSTERS <= 1) ? 1 : $clog2(CORE_CLUSTERS);
  logic [CORE_TGT_W-1:0]     alloc_unused_target_cluster [0:CORE_ALLOC_N-1];
  logic [CORE_BANK_W-1:0]    fab_alloc_bank [0:CORE_ALLOC_N-1];
  assign o_fab_alloc_bank = fab_alloc_bank[0];
  // The bypass evidence, summed over the elaborated clusters (I-029).
  always_comb begin
    o_fab_bp_captured_ctr = 32'd0;
    o_fab_bp_hit_ctr      = 32'd0;
    o_fab_bp_unauth_ctr   = 32'd0;
    o_fab_bp_flush_ctr    = 32'd0;
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      o_fab_bp_captured_ctr = o_fab_bp_captured_ctr + c_bp_captured[c];
      o_fab_bp_hit_ctr      = o_fab_bp_hit_ctr      + c_wu2_matched[c];
      o_fab_bp_unauth_ctr   = o_fab_bp_unauth_ctr   + c_bp_unauth[c];
      o_fab_bp_flush_ctr    = o_fab_bp_flush_ctr    + c_bp_flush[c];
    end
  end
  logic                      c_grant_valid [0:CORE_CLUSTERS-1];
  logic [CORE_UOP_ID_W-1:0]  c_grant_uop [0:CORE_CLUSTERS-1];
  logic [31:0]               c_alu_ctr [0:CORE_CLUSTERS-1];
  logic [31:0]               c_br_ctr [0:CORE_CLUSTERS-1];
  // I-076: the per-cluster IQ conservation counters (uops in, issued, killed).
  logic [31:0]               c_ins_total [0:CORE_CLUSTERS-1];
  logic [31:0]               c_grant_total [0:CORE_CLUSTERS-1];
  logic [31:0]               c_kill_total [0:CORE_CLUSTERS-1];
  // I-076: the cache demand-event pulses, counted into the PMU registers below.
  logic                      ic_miss_p;
  logic                      dc_hit_p, dc_miss_p, dc_refill_p, dc_wb_p;
  logic [31:0]               dc_cpu_txn;
  logic [31:0]               pmu_dcache_hit_ctr, pmu_dcache_miss_ctr;
  logic [31:0]               pmu_dcache_refill_ctr, pmu_dcache_wb_ctr;
  logic [31:0]               pmu_icache_miss_ctr;
  // I-076: the Zihpm event increments handed to the CSR file. Bit (n-3) is the
  // pulse for hpmcounter_n; the mapping is recorded in config/pmu/p1.json. Only
  // the five pulses below have a source; the remaining hpmcounter bits stay low
  // so those counters keep the ISA's read-only zero shadow.
  logic [4:0]                cnt_hpm_i;

  // wakeup / PRF / arbiter
  logic                      wu_valid;
  logic [CORE_TAG_W-1:0]     wu_tag;
  logic [CORE_IGEN_W-1:0]    wu_gen;
  logic [CORE_XLEN-1:0]      wu_val;
  logic                      wu1_valid;
  logic [CORE_TAG_W-1:0]     wu1_tag;
  logic [CORE_IGEN_W-1:0]    wu1_gen;
  logic [CORE_XLEN-1:0]      wu1_val;
  logic                      o_wb_pub1_valid;
  logic [CORE_IDX_W-1:0]     o_wb_pub1_index;
  logic [CORE_RGEN_W-1:0]    o_wb_pub1_gen;
  logic [CORE_XLEN-1:0]      o_wb_pub1_value;
  logic [CORE_BANKS-1:0]          prf_wr_en, prf_wr_gen_valid;
  logic [CORE_BANKS*CORE_TAG_W-1:0]  prf_wr_tag;
  logic [CORE_BANKS*CORE_PGEN_W-1:0] prf_wr_gen;
  logic [CORE_BANKS*CORE_XLEN-1:0]   prf_wr_data;
  logic [CORE_BANKS-1:0]          prf_rd_valid;
  logic [CORE_BANKS*CORE_TAG_W-1:0]  prf_rd_tag;
  logic [CORE_BANKS*CORE_PGEN_W-1:0] prf_rd_gen;
  logic [CORE_BANKS-1:0]          prf_rsp_valid, prf_rsp_bad, prf_rsp_never;
  logic [CORE_BANKS*CORE_XLEN-1:0] prf_rsp_data;
  logic [31:0]               wb_wr_ctr, wb_wake_ctr, wb_stale_ctr, wb_dup_ctr;
  logic [31:0]               wb_collision_ctr, wb_drop_ctr;

  // MUL/DIV
  logic                      md_req_valid, md_req_ready;
  mosaic_pkg::md_op_e        md_req_op;
  logic                      md_req_w;
  logic [CORE_XLEN-1:0]      md_req_a, md_req_b;
  logic [CORE_IDX_W-1:0]     md_req_rob_index;
  logic [CORE_RGEN_W-1:0]    md_req_rob_gen;
  logic [CORE_UOP_W-1:0]     md_req_uop_index;
  logic [CORE_TAG_W-1:0]     md_req_dst_tag;
  logic [CORE_IGEN_W-1:0]    md_req_dst_gen;

  // F/D (I-050): the shared floating-point unit's bridge to cluster 0, the
  // completion it produces, and the retire-side flag sideband.
  logic                      fp_req_valid, fp_req_ready;
  mosaic_pkg::fp_op_e        fp_req_op;
  logic                      fp_req_fmt;
  logic [2:0]                fp_req_rm;
  logic                      fp_req_dst_fp, fp_req_src1_fp, fp_req_src2_fp;
  logic                      fp_req_iw, fp_req_is;
  logic [CORE_XLEN-1:0]      fp_req_a, fp_req_b, fp_req_c;
  logic [CORE_IDX_W-1:0]     fp_req_rob_index;
  logic [CORE_RGEN_W-1:0]    fp_req_rob_gen;
  logic [CORE_UOP_W-1:0]     fp_req_uop_index;
  logic [CORE_TAG_W-1:0]     fp_req_dst_tag;
  logic [CORE_IGEN_W-1:0]    fp_req_dst_gen;
  mosaic_uop_pkg::wb_event_t fp_wb_ev;
  logic                      fp_wb_valid, fp_wb_ready;
  logic [4:0]                fp_wb_fflags;
  // The port-2 merge with the shared MUL/DIV unit: one arbiter port, two
  // producers, one at a time (the same sharing rule port 3 uses for the memory
  // path and the CSR/system unit).
  mosaic_uop_pkg::wb_event_t port2_ev;
  logic                      port2_valid, port2_ready;

  // The FP flag sideband, indexed by ROB slot (I-050). `fp_flag_v` is set when
  // an FP completion is taken by the writeback path and cleared on every
  // redirect and on the slot's own retirement; the generation is stored beside
  // the flags so a late completion from a discarded instruction cannot be
  // mistaken for the new owner of a recycled slot. `fp_state_wr` records, per
  // slot, whether the instruction modifies FP state -- the mstatus.FS dirty
  // predicate.
  logic [4:0]                fp_flag_mem [0:CORE_ROB_N-1];
  logic [CORE_RGEN_W-1:0]    fp_flag_gen_mem [0:CORE_ROB_N-1];
  logic                      fp_flag_v_mem [0:CORE_ROB_N-1];
  logic                      fp_state_wr_mem [0:CORE_ROB_N-1];
  // Whether the instruction in a ROB slot *reads or writes FP state* -- the
  // mstatus.FS legality predicate. Recorded at allocation from the decode's FP
  // namespace bits (an FP destination, an FP source either side, or an explicit
  // FP-state modifier), and consulted when the slot reaches the retirement
  // boundary: that is the one point where every older mstatus write has retired
  // and the field is architectural, so a stale FS can never decide legality.
  logic                      fp_state_dep_mem [0:CORE_ROB_N-1];
  logic [CORE_RET_N-1:0] fp_merge_valid;
  logic [4:0] fp_merge_flags;
  logic [4:0]                fp_fflags_or;
  logic                      fp_fs_dirty;
  logic [31:0]               fp_merge_ctr;
  // The FP-load NaN-box predicate, per ROB slot: 2'b00 no box, 2'b01 a 32-bit
  // box for an flw, 2'b10 a 48-bit box for an flh (Zfhmin). Recorded at the
  // load's memory insert and read when the load's completion is formed.
  logic [1:0]                fp_load_box_mem [0:CORE_ROB_N-1];
  // Whether the instruction in a ROB slot writes an f-register (I-050's commit
  // namespace), recorded at allocation and read at retire.
  logic                      fp_dst_mem [0:CORE_ROB_N-1];
  logic h_guest_mem [0:CORE_ROB_N-1], h_exec_mem [0:CORE_ROB_N-1];
  logic                      disp_mem_is_fp;

  // retire
  logic ret_req [0:CORE_RET_N-1];
  logic ret_commit_valid [0:CORE_RET_N-1];
  logic ret_commit_is_fp [0:CORE_RET_N-1];
  logic [CORE_RD_W-1:0] ret_commit_rd [0:CORE_RET_N-1];
  logic [CORE_TAG_W-1:0] ret_commit_tag [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0] retire_pay_value [0:CORE_RET_N-1];
  logic [CORE_RET_ID_W-1:0] retire_rob_id [0:CORE_RET_N-1];
  logic retire_pay_is_fp [0:CORE_RET_N-1];
  logic [$clog2(CORE_RET_N+1)-1:0] retire_count;

  // evidence
  logic [31:0] commit_ctr, redirect_ctr, recovering_ctr, cycle_ctr;
  logic [31:0] squash_under_ctr, journal_ovf_ctr;
  logic [31:0] squash_acc_ctr, ckpt_ctr;
  logic [31:0] disp_alloc_ctr, disp_ins_ctr;
  logic [31:0] disp_alloc_lane_ctr [0:CORE_ALLOC_N-1];
  logic [31:0] disp_group_ctr [0:CORE_ALLOC_N];
  logic [31:0] disp_insert_group_ctr;
  logic [31:0] disp_occ_sum, disp_group_offer_ctr, disp_prefix_eligible_ctr;

  // ------------------------------------------------------- the memory path
  // Everything the integrated LSU needs between dispatch, the two queues and
  // the endpoint. Declared here with the rest: a port connection must see its
  // net, and the whole point of this file's ordering rule is that nothing is
  // declared where it happens to be convenient.
  logic                       disp_mem_valid, disp_mem_ready, disp_mem_is_store;
  logic                       disp_mem_data_valid;
  logic [CORE_TAG_W-1:0]      disp_mem_data_tag;
  logic [CORE_IGEN_W-1:0]     disp_mem_data_gen;
  logic                       disp_store_faults;
  logic [CORE_XLEN-1:0]       disp_mem_base, disp_mem_imm, disp_mem_data;
  logic [2:0]                 disp_mem_size;
  logic                       disp_mem_signed;
  // Pointer masking on the data path (I-094). The effective address is carried
  // into both queues as `base_pm + imm_pm`; PMM_LSB is the senvcfg.PMM field and
  // `vec_pmm_i` is the same field handed to the vector LSU. The ignore rule
  // itself lives once in mosaic_pkg::pmm_data_addr.
  localparam int unsigned PMM_LSB = 32;
  logic [CORE_XLEN-1:0]       disp_mem_base_pm, disp_mem_imm_pm;
  logic [1:0]                 vec_pmm_i;
  // The A extension (I-039). The memory insert bus already carries the operand
  // in `disp_mem_data`; these are the operation and the ordering bits.
  logic                       disp_mem_is_amo;
  mosaic_pkg::amo_op_e        disp_mem_amo_op;
  logic                       disp_mem_amo_aq, disp_mem_amo_rl;
  // LR/SC (I-040). `disp_mem_is_atomic` is the union the memory path keys on:
  // allocation is refused while a second atomic is resident, and the serializer
  // treats all three as one non-speculative class.
  logic                       disp_mem_is_lr, disp_mem_is_sc;
  logic                       disp_mem_is_atomic;
  logic [CORE_UOP_ID_W-1:0]   disp_mem_id;
  logic [CORE_MEM_ID_W-1:0]   disp_mem_full_id;
  logic [CORE_TAG_W-1:0]      disp_mem_dst_tag;
  logic [CORE_IGEN_W-1:0]     disp_mem_dst_gen;
  logic                       disp_mem_dst_x0;
  logic [31:0]                mem_ins_stall_ctr;

  logic                       lq_alloc_valid, lq_alloc_ready;
  logic                       lq_req_valid, lq_req_ready;
  mosaic_uop_pkg::lsu_req_t   lq_req;
  logic                       lq_rsp_valid, lq_rsp_ready;
  logic                       lq_result_valid, lq_result_ready;
  mosaic_uop_pkg::uop_id_t    lq_result_id;
  logic [CORE_TAG_W-1:0]      lq_result_dst_tag;
  logic [CORE_IGEN_W-1:0]     lq_result_dst_gen;
  logic                       lq_result_dst_x0;
  logic [CORE_XLEN-1:0]       lq_result_data, lq_result_cause, lq_result_tval;
  logic                       lq_result_fault;
  logic                       lq_flush;
  logic                       lq_trap_flushed_q;
  logic                       lq_query_valid, lq_query_blocked;
  logic [CORE_XLEN-1:0]       lq_query_addr, lq_query_data;
  logic [2:0]                 lq_query_size;
  logic [31:0]                lq_alloc_ctr, lq_issue_ctr, lq_done_ctr;
  logic [31:0]                lq_blocked_ctr, lq_fwd_byte_ctr, lq_mem_byte_ctr;
  logic [31:0]                lq_fault_ctr, lq_mismatch_ctr;
  logic [CORE_MEM_CNT_W-1:0]  lq_count;

  logic                       sq_alloc_valid, sq_alloc_ready;
  logic sq_commit_valid [0:CORE_RET_N-1];
  mosaic_uop_pkg::uop_id_t sq_commit_id [0:CORE_RET_N-1];
  logic                       sq_drain_valid, sq_drain_ready;
  mosaic_uop_pkg::lsu_req_t   sq_drain_req;
  logic                       sq_rsp_valid, sq_rsp_ready;
  logic                       sq_squash_valid, sq_squash_all;
  logic [CORE_IDX_W-1:0]      sq_squash_from, sq_squash_tail;
  logic [CORE_RGEN_W-1:0]     sq_squash_gen;
  logic [CORE_MEM_CNT_W-1:0]  sq_count, sq_auth_cnt;
  logic [CORE_SQ_N*CORE_SQ_ENTRY_W-1:0] sq_entry_pay;
  // The store payload's address, data and size, declared here (I-045) rather
  // than with the rest of the retirement payload presentation below, because
  // u_h_exec and the Sv39 translation section (13b) read them before section
  // 13a and the trap controller reads sq_pay0_addr as the page fault's tval.
  logic [CORE_XLEN-1:0]             sq_pay0_addr, sq_pay0_data;
  logic [CORE_SIZE_W-1:0]           sq_pay0_size;
  logic                             sq_pay0_valid, sq_pay0_ready;

  // ==========================================================================
  // I-045 Sv39 translation declarations. They live here, with the other
  // memory-path declarations, because the trap controller (section 10) reads
  // the store page-fault decision and the memory path (section 14) drives it.
  // ==========================================================================
  localparam int unsigned ST_FIFO_PTR_W = (CORE_SQ_N <= 1) ? 1 : $clog2(CORE_SQ_N);

  // The one global condition that turns translation on for a data access: the
  // effective privilege is below M and *some* stage selects a paging mode. Both
  // are committed CSR state (`eff_priv_c` already folds MPRV), and in a profile
  // with no satp the CSR file drives `csr_satp` to zero, so p0 is unchanged.
  //
  // M53: the mode the translation is required by is V-dependent. When V=1 the
  // HS-level `satp` is architecturally irrelevant and the two stages are
  // `vsatp` (VS-stage) and `hgatp` (G-stage); either being non-Bare means the
  // access must be translated, and both being Bare makes it the identity -- so
  // `xlate_active_c` tests the pair the *current* mode actually selects rather
  // than `satp` alone. `csr_v` is a constant 0 in a profile without H, so this
  // is bit-identical to the previous test there.
  logic        xlate_active_c;
  logic        fetch_xlate_active_c;
  logic        csr_xl_paged_c;
  logic h_load_c, h_store_c, h_context_paged_c, lq_exec_q;
  logic [1:0] store_env_verdict_c;
  logic [1:0] cbo_env_verdict_c;
  logic [1:0] h_store_physical_fault_c;

  // The PTW's request, result and PTE-port wires.
  logic        ptw_xl_req_valid, ptw_xl_req_ready;
  logic [63:0] ptw_xl_va;
  logic [1:0]  ptw_xl_kind, ptw_xl_priv;
  logic [3:0]  ptw_xl_mode;
  logic [43:0] ptw_xl_ppn;
  // M53: the two-stage context that travels with the request. At V=0 the VS/G
  // fields are 0 and unused; at V=1 they are the vsatp/hgatp roots and the
  // vsstatus permission bits the VS stage checks with.
  logic        ptw_xl_v;
  logic [3:0]  ptw_xl_vs_mode, ptw_xl_hg_mode;
  logic [43:0] ptw_xl_vs_ppn, ptw_xl_hg_ppn;
  logic        ptw_xl_vs_sum, ptw_xl_vs_mxr;
  logic        ptw_xl_sum, ptw_xl_mxr, ptw_xl_cancel;
  logic        ptw_xl_rsp_valid, ptw_xl_rsp_ready;
  logic [63:0] ptw_xl_pa;
  logic        ptw_xl_fault;
  // The page-fault *class* (12/13/15). A guest-page fault keeps the class here
  // and raises `ptw_xl_guest`, and the architectural cause (20/21/23) is the
  // class plus 8 -- assembled where the fault becomes a trap, not here, so the
  // existing 4-bit consumers stay 4-bit.
  logic [3:0]  ptw_xl_cause;
  logic        ptw_xl_guest;
  logic [63:0] ptw_xl_htval;
  logic [63:0] ptw_xl_htinst;
  // Svpbmt: the translated access's page-based memory type, alongside the PA.
  logic [1:0]  ptw_xl_pbmt;
  logic        ptw_busy_q, ptw_owner_q;

  // The PTE port and the endpoint's port, merged onto the core's `dmem` port by
  // a two-master arbiter (one transaction in flight, the walker first).
  logic        ptw_mem_req_valid, ptw_mem_req_ready;
  logic        ptw_mem_we;
  logic [63:0] ptw_mem_addr, ptw_mem_wdata;
  logic [7:0]  ptw_mem_wstrb;
  logic        ptw_mem_rsp_valid, ptw_mem_rsp_ready, ptw_mem_fault;
  logic [63:0] ptw_mem_rdata;
  logic        ep_mem_req_valid, ep_mem_req_ready;
  mosaic_uop_pkg::mem_req_t ep_mem_req;
  logic        ep_mem_rsp_valid, ep_mem_rsp_ready;
  mosaic_uop_pkg::mem_rsp_t ep_mem_rsp;
  // V (I-059) adds a fourth owner: the vector engine's packetizer, which drives
  // the same one data port while a vector macro is at the ROB head. It is given
  // priority over the endpoint because the memory path is idle when it starts
  // (launch is gated on `mem_path_idle`) and no younger macro exists to compete
  // with it.
  logic [2:0]  mem_owner_q;
  localparam logic [2:0] MEM_OWN_NONE = 3'd0, MEM_OWN_EP = 3'd1, MEM_OWN_PTW = 3'd2,
                         MEM_OWN_VEC = 3'd3, MEM_OWN_IPTW = 3'd4, MEM_OWN_IMC = 3'd5;

  // The load translation stage. In Bare it is a wire (`lq_bypass_c`); with
  // paging it holds the offered load until its translation is known, then either
  // presents the physical request to the endpoint or hands the fault back to the
  // load queue itself.
  localparam logic [1:0] LS_EMPTY = 2'd0, LS_XL = 2'd1, LS_PRESENT = 2'd2,
                         LS_FAULT = 2'd3;
  logic [1:0]  lq_stg_state_q;
  logic        lq_bypass_c, lq_tx_valid, lq_tx_ready;
  mosaic_uop_pkg::lsu_req_t lq_tx_req;
  logic [63:0] lq_tx_tval;
  logic        lq_xl_req_valid, lq_xl_req_accepted, lq_xl_wait_q;
  mosaic_uop_pkg::lsu_req_t lq_hold_q;
  logic [63:0] lq_hold_tval_q, lq_hold_pa_q;
  logic [1:0]  lq_hold_pbmt_q;    // Svpbmt: the translated access's PBMT
  logic [1:0]  lq_tx_pbmt_c;
  logic [1:0]  lq_priv_q;
  logic [3:0]  lq_mode_q;
  logic [43:0] lq_ppn_q;
  logic        lq_sum_q, lq_mxr_q;
  // M53: the two-stage context latched with the load, exactly as the satp
  // context above is. V=1 makes the HS `satp` irrelevant and the VS/G roots the
  // ones that matter, so they must be as old as the access itself and cannot be
  // re-read when the walk resolves.
  logic        lq_v_q;
  logic [3:0]  lq_vs_mode_q, lq_hg_mode_q;
  logic [43:0] lq_vs_ppn_q, lq_hg_ppn_q;
  logic        lq_vs_sum_q, lq_vs_mxr_q;
  logic lq_pbmte_q, lq_vs_pbmte_q;
  // The architectural cause of a load's translation fault: the class (12/13/15)
  // for a plain page fault, class+8 (20/21/23) for a guest-page fault.
  logic [4:0]  lq_xl_cause_q;
  // M53: the guest-page-fault metadata of the load the stage last faulted. The
  // load queue completes one load at a time (its header: "this queue issues one
  // load at a time, so completion is in order"), so one record is enough; it is
  // tagged with the load's ROB identity so a younger fault can never be read as
  // the head's.
  logic        lq_xl_htval_valid_q;
  logic [63:0] lq_xl_htval_q;
  logic [63:0] lq_xl_htinst_q;
  logic [CORE_IDX_W-1:0]  lq_xl_htval_idx_q;
  logic [CORE_RGEN_W-1:0] lq_xl_htval_gen_q;
  logic        lq_xl_fault_valid;
  mosaic_uop_pkg::lsu_rsp_t lq_xl_fault_rsp;

  // The store translation: a per-lane result for the commit decision and a
  // FIFO of translated physical addresses for the drains that follow.
  logic st_hit0_c, st_fault0_c;
  logic [63:0] st_pa0_c;
  logic [1:0] st_pbmt0_c;
  // The lane-0 store's architectural cause: 12/13/15 (or 1/5/7) as the class,
  // plus 8 for a guest-page fault. Five bits because 20/21/23 need the fifth.
  logic [4:0]  st_cause0_c;
  logic st_lane0_blocks_c;
  logic st_req_valid;
  logic st_want0_c;
  logic [63:0] st_req_va;
  logic [CORE_IDX_W-1:0]  st_req_idx, st_req_idx_q;
  logic [CORE_RGEN_W-1:0] st_req_gen, st_req_gen_q;
  logic st_r0_valid_q;
  logic [CORE_IDX_W-1:0] st_r0_idx_q;
  logic [CORE_RGEN_W-1:0] st_r0_gen_q;
  logic [63:0] st_r0_pa_q;
  logic [1:0] st_r0_pbmt_q;
  logic st_r0_fault_q;
  logic [4:0]  st_r0_cause_q;
  // M53: the lane-0 store's guest-page-fault GPA (already >> 2), latched with
  // the cause. Only lane 0 carries one: the trap path resolves lane 0's store
  // (see `store0_xl_fault_c`), and a lane-1 store's translation is re-presented
  // as lane 0 on a later cycle.
  logic [63:0] st_r0_htval_q;
  logic [63:0] st_r0_htinst_q;
  logic st_fifo_inval_flush [0:CORE_SQ_N-1];
  logic st_push0_c, st_pop_c;
  logic [63:0] sq_drain_pa_c;
  logic [63:0] st_fifo_pa [0:CORE_SQ_N-1];
  // Svpbmt: the drain FIFO's parallel PBMT, pushed and popped with the address
  // so a store drain carries the attribute its translation produced.
  logic [1:0]  st_fifo_pbmt [0:CORE_SQ_N-1];
  logic [CORE_MEM_CNT_W-1:0] st_fifo_cnt_q;
  logic [ST_FIFO_PTR_W-1:0]  st_fifo_head_q, st_fifo_tail_q;
  logic [31:0] st_fifo_ovf_ctr_q, st_xl_alloc_ctr_q, st_xl_pop_ctr_q;

  // The store page-fault decision the trap controller and the retire gate read.
  logic        store0_xl_fault_c, store0_xl_fault_now;
  // The architectural tval presented to the endpoint with the transaction it is
  // offered, and the serializer's latched copy for a held (device or atomic)
  // transaction -- the same lifetime `ser_hold_dev_q` has.
  logic [63:0] ep_tval_c, sq_drain_tval_c;
  logic [63:0] ser_hold_tval_q;
  logic        ptw_take_c;
  // Svpbmt: the PBMT of the transaction the endpoint is presenting, registered
  // at the endpoint's request acceptance so it is stable for the whole memory
  // request the endpoint then issues (an AMO's read and write beats included).
  logic [1:0]  ep_pbmt_c, ep_pbmt_q;

  // ------------------------------------------------------------ locality (I-060)
  // The core-side wires of the integrated locality path. Declared here, before
  // the ROB's functional PC read (which is the first use), because a signal
  // must exist before the instance that reads it.
  logic [26:0] loc_vpn_c;
  logic        loc_inv_store_valid_c;
  logic [63:0] loc_inv_store_pa_c;
  logic        loc_fence_valid_c;
  logic [1:0]  loc_fence_kind_c;
  logic [26:0] loc_fence_vpn_c;
  logic [63:0] loc_txn_pc;
  // The PMP commit-path address for the two lanes: the translated physical
  // address when there is one, the effective address otherwise.
  logic [CORE_XLEN-1:0] pmp_store_addr0_c;
  logic [2:0]                 sq_alloc_size;
  logic [31:0]                sq_alloc_ctr, sq_commit_ctr, sq_commit_stale_ctr;
  logic [31:0]                sq_drain_ctr, sq_squash_ctr, sq_spared_ctr, sq_fault_ctr;

  logic                       ep_req_valid, ep_req_ready;
  mosaic_uop_pkg::lsu_req_t   ep_req;
  logic                       ep_rsp_valid, ep_rsp_ready;
  mosaic_uop_pkg::lsu_rsp_t   ep_rsp;
  logic                       ep_owner_q;
  localparam int unsigned CORE_LSU_N = mosaic_cfg_pkg::MOSAIC_LSU_UNITS;
  localparam int unsigned CORE_LSU_PIPE_W = CORE_LSU_N <= 1 ? 1 : $clog2(CORE_LSU_N);
  logic [CORE_LSU_PIPE_W-1:0] ep_mem_req_id, ep_mem_rsp_id;
  mosaic_uop_pkg::uop_id_t ep_pipe_txn_id [CORE_LSU_N];
  logic [CORE_LSU_N-1:0] ep_pipe_txn_dev;
  logic [1:0] ep_pipe_txn_kind [CORE_LSU_N];
  logic sq_inflight;
  logic [$clog2(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES+1)-1:0] lq_inflight_count;
  logic res_hit, res_set_valid, res_check_valid, res_consume, res_own_write_valid;
  logic [63:0] res_set_addr, res_check_addr, res_own_write_addr;
  logic [26:0] ep_mem_vpn;
  logic [CORE_IDX_W-1:0] ep_mem_rob_index;
  logic [3:0] res_own_write_bytes;
  logic [1:0] ser_hold_pbmt_q;
  logic ordinary_pool_drained;
  logic [31:0]                lsu_txn_ctr, lsu_misaligned_ctr, lsu_access_fault_ctr;
  logic                       ep_busy;
  // The device serializer (I-038): the endpoint's upstream port is driven by the
  // serializer, not by the queue mux, so these are the wires between them, plus
  // the identity/attribute probe the endpoint exports alongside the transaction.
  // The serializer's registers are declared here rather than next to its logic
  // because the FENCE/FENCE.I drain rule (section 10b) reads its busy state.
  logic                       ser_req_valid, ser_ep_req_ready;
  mosaic_uop_pkg::lsu_req_t   ser_req;
  // I-040: the endpoint's LR/SC observations, and the transaction class.
  logic                       ep_res_valid;
  logic [CORE_XLEN-1:0]       ep_res_granule;
  logic [31:0]                ep_lr_ctr, ep_sc_ok_ctr, ep_sc_fail_ctr;
  logic [31:0]                ep_res_ext_inval_ctr;
  logic                       ser_take_c;
  logic                       ser_nonspec_c;
  logic                       ser_is_device_c;
  logic [CORE_XLEN-1:0]       ser_addr_c;
  logic                       ser_hold_valid_q;
  logic                       ser_dev_out_q;
  mosaic_uop_pkg::lsu_req_t   ser_hold_q;
  logic                       ser_out_dev_c;
  logic                       ser_accept_c;
  logic                       ser_owner_q;
  logic                       ser_owner_c;
  // I-039. `ser_serialize_c` is "this access must go through the serializer's
  // non-speculative, exactly-once path": a PMA device (I-038) or an atomic
  // read-modify-write. The device attribute that travels to the memory system is
  // the PMA one alone and is latched separately (`ser_hold_dev_q`), because an
  // AMO to RAM is serialized but is not a device.
  logic                       ser_is_amo_c;
  logic                       ser_serialize_c;
  logic                       ser_hold_dev_q;
  // The AMO issue record (mosaic_amo_unit): the one atomic read-modify-write the
  // load queue is currently carrying. The operation/operand cannot live in the
  // load queue's frozen entry, so they are held here and re-presented when the
  // queue offers the macro by identity.
  logic                       amo_alloc_c;
  logic                       amo_taken_c;
  logic                       amo_busy;
  logic                       amo_hit;
  mosaic_pkg::amo_op_e        amo_hit_op;
  logic                       amo_hit_aq, amo_hit_rl;
  // LR/SC (I-040): the class of the held atomic macro, and the identity/validity
  // the load queue uses to recognise its atomic head.
  logic                       amo_hit_lr, amo_hit_sc;
  logic [CORE_MEM_ID_W-1:0]   amo_atomic_id;
  logic                       amo_atomic_valid;
  logic [CORE_XLEN-1:0]       amo_hit_operand;
  logic [CORE_MEM_ID_W-1:0]   rob_head_id;
  logic                       rob_boundary_ok;
  logic [31:0]                dev_txn_ctr_q, ram_txn_ctr_q, dev_wait_ctr_q, dev_hold_ctr_q;

  logic                       lsu_wb_valid, lsu_wb_ready;
  mosaic_uop_pkg::wb_event_t  lsu_wb_ev, store_wb_ev, lq_wb_ev;
  logic                       store_cmp_valid;

  logic desc_is_store [0:CORE_RET_N-1];
  logic desc_wr_is_store [0:CORE_ALLOC_N-1];
  logic [2:0] desc_wr_len [0:CORE_ALLOC_N-1];
  logic [31:0] desc_wr_insn [0:CORE_ALLOC_N-1];
  logic [CORE_IDX_W-1:0]      rob_alloc_ptr;
  logic [31:0] squash_nc_ctr;

  // ---------------------------------------------------- the CSR/trap path
  // The CSR file (I-019), the interrupt decision (I-020), the single staging
  // entry the system macros wait in, and the trap controller that turns an
  // exception or an interrupt into a redirect.
  logic [11:0]                csr_addr;
  logic [63:0]                csr_rdata;
  logic                       csr_illegal;
  logic                       csr_wr_illegal;
  logic                       csr_we;
  logic                       csr_trap_valid;
  logic [CORE_XLEN-1:0]       csr_trap_target;
  logic                       csr_mret_valid;
  logic [CORE_XLEN-1:0]       csr_mret_target;
  logic                       csr_mip_we;
  logic [1:0]                 csr_mip_op;
  logic [63:0]                csr_mip_wdata;
  // I-044: privilege, the supervisor frame, SRET and the PMP hand-off.
  logic [1:0]                 csr_priv;
  logic [63:0]                csr_medeleg, csr_mideleg;
  logic                       csr_sret_valid;
  logic                       csr_sret_commit;
  logic [CORE_XLEN-1:0]       csr_sret_target;
  logic                       csr_mret_illegal, csr_sret_illegal, csr_wfi_illegal;
  logic                       csr_pmp_sel, csr_pmp_we;
  logic [63:0]                csr_pmp_rdata, csr_pmp_wdata;
  logic [63:0]                csr_sstatus, csr_stvec, csr_sepc, csr_scause, csr_stval;
  logic [63:0]                csr_sscratch, csr_satp;
  // M53 virtualization state from mosaic_csr. The mode bit V is consumed by the
  // trap cause, the CSR-access virtual instruction below, and -- through
  // `csr_v_xl` -- the two-stage translation context; the roots are fed to both
  // TLBs. The delegation registers are surfaced for the interrupt-virtualization
  // work that remains (see the note where the interrupt unit is instantiated).
  logic                       csr_v;
  // NEGATIVE CONTROL (hypervisor.v1_translation): the V bit the translation
  // path consumes is forced to zero, so a V=1 access is translated as a
  // single-stage Sv39 access under `satp` (Bare here) instead of through
  // vsatp/hgatp. The V=1 case's host-page check fails first. The V bit the
  // *trap* path consumes (`csr_v` itself) is untouched, so the control isolates
  // the wiring under test.
  logic                       csr_v_xl;
  logic                       data_v_xl;
  logic                       csr_virtual_insn;
`ifdef MOSAIC_CORE_MUTANT_XL_V_IGNORED
  assign csr_v_xl = 1'b0;
  assign data_v_xl = 1'b0;
`else
  assign csr_v_xl = csr_v;
  // MPRV/MPP/MPV change data accesses only. Instruction fetch still uses the
  // nominal privilege and V; explicit H accesses separately use SPVP.
  assign data_v_xl = csr_v ||
                     ((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                      o_csr_mstatus[17] && o_csr_mstatus[39] &&
                      o_csr_mstatus[12:11] != mosaic_csr_pkg::MOSAIC_PRIV_M);
`endif
  // M53: the two-stage translation roots and the VS permission bits are now the
  // input to the translation path — vsatp/hgatp are the VS/G-stage roots and
  // `vsstatus.SUM`/`MXR` are the VS-stage permission modifiers — so they are fed
  // to both TLBs below. The trap routing (hedeleg/hideleg) is the CSR file's
  // own, and hcounteren/vstvec/htval are still surfaced only for observability,
  // so they stay named-empty here rather than pretending to be consumed.
  // Only MODE/PPN of vsatp/hgatp and SUM/MXR of vsstatus are consumed; the rest
  // of each register is owned by the CSR file and has no consumer here, which is
  // the same "one field, one owner" shape the CSR read path already has.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]                csr_vsstatus, csr_vsatp, csr_hgatp;
  logic [63:0]                csr_hstatus;
  logic [63:0]                csr_hedeleg, csr_hideleg, csr_hcounteren, csr_vstvec, csr_htval;
  // The hypervisor pending view and the HS-level enables for the VS-level
  // interrupts (M53/I-093). `csr_hip` feeds both the interrupt unit and the
  // retire-boundary predicate; `csr_hie` feeds the interrupt unit's enable gate.
  logic [63:0]                csr_hip, csr_hie;
  // The VS exception PC, observed for the SRET-target evidence (I-097).
  logic [63:0]                csr_vsepc;
  /* verilator lint_on UNUSEDSIGNAL */
  // Ssnpm's pointer-masking control (I-094). senvcfg is an S-mode CSR and reads
  // as zero when the profile has no S mode, so a p0 build drives PMM=0 and the
  // transform below is inert there. Only PMM (bits 33:32) is consumed here; the
  // register's other fields are owned by other packages and are read directly
  // from the CSR read port, so the rest of this wire is deliberately unread.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]                csr_senvcfg;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] csr_menvcfg, csr_henvcfg;
  logic [1:0] h_vm_verdict, h_hfence_verdict, h_sret_verdict, h_wfi_verdict;
  logic [1:0] h_fence_verdict, h_pair_verdict, h_satp_verdict;
  logic [1:0] h_cbo_cf_verdict, h_cbo_inval_verdict, h_cbo_zero_verdict;
  logic h_cbo_inval_flush;
  logic [1:0] h_guest_priv, h_guest_pmm;
  logic h_guest_vs_active, h_guest_sum, h_guest_vs_sum, h_guest_mxr, h_guest_vs_mxr;
  logic h_guest_exec_perm;
  logic h_pbmte_s, h_pbmte_vs;
  logic [31:0]                csr_sret_ctr, csr_trap_s_ctr;
  logic [31:0]                csr_priv_illegal_ctr, csr_priv_change_ctr;
  // The PMP unit's answer to the two questions asked of it each cycle: may the
  // data path make this access, and may the front end read this address.
  logic                       pmp_data_allow, pmp_data_matched, pmp_data_locked;
  logic                       pmp_fetch_allow, pmp_fetch_matched, pmp_fetch_locked;
  logic [63:0]                lsu_req_addr_c;
  logic                       lsu_req_r_c, lsu_req_w_c;
  logic [3:0]                 lsu_req_bytes_c;
  logic [1:0]                 eff_priv_c;
  logic                       ep_pmp_deny_c;
  logic                       fetch_pmp_deny_c;
  logic [31:0]                pmp_deny_ctr, pmp_fetch_deny_ctr, pmp_query_ctr;
  logic [31:0]                pmp_locked_ctr;
  // The store-commit PMP check (D5). A store's PMP permission is decidable in
  // the cycle the ROB authorises it -- every older instruction has retired, so
  // the PMP entries and mstatus are committed and the check is not speculative
  // -- and a refusal must be taken as the store's own exception rather than
  // left to the endpoint's post-retirement drain, which can only count it.
  logic pmp_store_allow0_c;
  logic store0_pmp_deny_c;
  logic                       store_pmp_trap_now;
  logic [CORE_XLEN-1:0]       store_pmp_trap_addr_c;
  logic [31:0]                pmp_store_deny_ctr;
  logic [63:0]                irq_mip;
  // The pending set the retire-boundary predicate watches: the interrupt unit's
  // mip view plus the hypervisor pending view (hip), which is not part of mip --
  // a `csrw hideleg`/`hie`/`vsie` can unmask a pending VS-level interrupt and
  // must hold the instruction behind it exactly as a `csrw mie` does.
  // Optional producer outputs: only a multi-head retirement boundary consumes
  // pending/imminent lookahead. Singleton retirement has no younger head.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]                irq_pending_all;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                       irq_valid;
  logic [63:0]                irq_cause;
  logic [7:0]                 irq_ctr, halt_cycles, spurious_wake_ctr;
  logic                       wfi_halt;
  logic                       core_can_trap;
  // RVA23 S timers/counters (I-093): the CSR file's Sstc/Sscofpmf outputs.
  logic                       csr_stimecmp_pending;
  logic                       csr_stip_locked;
  logic                       csr_lcofi_req;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                       csr_irq_imminent;
  /* verilator lint_on UNUSEDSIGNAL */

  // the staging entry: one macro at a time, because a system macro is resolved
  // at the ROB head and only one entry can be the head
  logic                       sys_valid_q;
  logic [CORE_IDX_W-1:0]      sys_index_q;
  logic [CORE_RGEN_W-1:0]     sys_gen_q;
  logic [CORE_UOP_W-1:0]      sys_uop_q;
  logic [11:0]                sys_csr_addr_q;
  mosaic_pkg::csr_op_e        sys_csr_op_q;
  logic                       sys_csr_reads_q, sys_csr_writes_q;
  logic                       sys_ecall_q, sys_ebreak_q, sys_mret_q, sys_wfi_q;
  logic                       sys_sret_q, sys_fetch_fault_q;
  logic [4:0]                 sys_fetch_cause_q;
  // The two fence class bits, staged exactly like the rest of the system
  // payload. They are the whole of what the fence rule reads: this profile
  // treats fence's fm/pred/succ fields conservatively and does not distinguish
  // fence.tso (see results/reports/I-037-fence.md).
  logic                       sys_fence_q, sys_fence_i_q;
  // SFENCE.VMA's staged payload (I-046): the class bit, which operand names a
  // dimension, and both operand values.
  logic                       sys_sfence_vma_q;
  logic                       sys_sfence_has_va_q, sys_sfence_has_asid_q;
  // Svinval's staged payload (I-092 M44). SINVAL.VMA reuses the two
  // `sfence_has_*` bits; the two SFENCE ordering instructions carry only their
  // identity.
  logic                       sys_sinval_vma_q;
  logic                       sys_sfence_w_inval_q, sys_sfence_inval_ir_q;
  logic sys_hfence_vvma_q, sys_hfence_gvma_q;
  logic [15:0]                sys_src2_q;       // SFENCE.VMA's rs2 (ASID)
  logic                       fence_like_q;      // a fence or fence.i is staged
  logic                       fence_pending;     // ... and its rule still binds
  logic                       fence_mem_ok;      // "the memory path has drained"
  logic                       mem_path_idle;
  logic [CORE_XLEN-1:0]       sys_src1_q;
  logic [CORE_TAG_W-1:0]      sys_dst_tag_q;
  logic [CORE_IGEN_W-1:0]     sys_dst_gen_q;
  logic                       sys_dst_x0_q;
  logic                       sys_head;
  logic                       sys_exec;
  logic                       sys_wb_want;
  logic                       sys_wb_valid;
  logic                       sys_wb_pending_q;
  mosaic_uop_pkg::wb_event_t  sys_wb_ev;
  logic                       sys_exc;
  logic [63:0]                sys_exc_cause;
  logic                       sys_trap_q;
  logic [63:0]                sys_trap_cause_q;
  logic [63:0]                sys_trap_tval_q;
  // M53: the faulting GPA (already >> 2) of the system trap being held, for a
  // store translation fault or a fetch fault that is a guest-page fault. It is
  // latched with the cause and presented on `trap_htval` only while the cause
  // is a guest-page fault, so a stale value can never reach htval.
  logic [63:0]                sys_trap_htval_q;
  logic [63:0] sys_trap_htinst_q;
  // A staged system macro that writes mstatus. It is the only state change that
  // can alter the *effective* privilege of a later memory access without
  // redirecting, so it is named once here and used both to hold younger memory
  // macros off and to make the write wait for the memory path to drain.
  logic                       sys_priv_wr_q;
  logic                       port3_taken_sys;
  logic                       port3_taken_vec;
  logic                       lsu_wb_ready_int;
  mosaic_uop_pkg::wb_event_t  wb3_ev;
  logic                       wb3_valid;

  // the trap controller
  logic                       trap_decision;
  logic                       trap_is_irq;
  logic                       sys_trap_now;
  logic                       sys_trap_take;
  logic [63:0]                trap_cause, trap_tval, trap_epc;
  // M53: htval (the faulting GPA >> 2) presented to the CSR file with the trap.
  // Zero for every trap that is not a guest-page fault, which is the ISA's own
  // rule for the register ("For other traps, htval is set to zero",
  // src/hypervisor.tex L1053-L1057).
  logic [63:0]                trap_htval;
  logic [63:0] trap_htinst;
  logic trap_gva;
  logic                       trap_is_guest_page;
  logic [63:0]                exc_cause_head, exc_tval_head;
  logic                       exc_capture;
  logic [63:0]                exc_cause_win, exc_tval_win;
  logic [CORE_RGEN_W-1:0]     exc_gen_match;
  logic                       arb_sys_redirect;
  logic                       sys_redirect_delay_q;
  logic ret_req_gated [0:CORE_RET_N-1];
  logic                       trap_irq_prev;
  logic [CORE_XLEN-1:0] pay_exc_cause_vec [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0] pay_exc_tval_vec [0:CORE_RET_N-1];
  logic                       head_exc_trap;
  logic [63:0]                trap_epc_sync, trap_epc_irq;
  logic                       sys_redir_req_valid, sys_redir_act_now;
  logic [CORE_XLEN-1:0]       sys_redir_pc;

  // ------------------------------------------------------- dispatch's sys bus
  logic                       disp_sys_valid, sys_ins_ready_int;
  logic [CORE_UOP_ID_W-1:0]   disp_sys_id;
  logic [11:0]                disp_sys_csr_addr;
  logic [1:0]                 disp_sys_csr_op;
  logic                       disp_sys_csr_reads, disp_sys_csr_writes;
  logic                       disp_sys_is_ecall, disp_sys_is_ebreak;
  logic                       disp_sys_is_mret, disp_sys_is_sret, disp_sys_is_wfi;
  logic                       disp_sys_is_fetch_fault;
  logic [4:0]                 disp_sys_fetch_cause;
  logic                       disp_sys_is_fence, disp_sys_is_fence_i;
  logic                       disp_sys_is_sfence_vma;
  logic                       disp_sys_sfence_has_va, disp_sys_sfence_has_asid;
  logic                       disp_sys_is_sinval_vma;
  logic                       disp_sys_is_sfence_w_inval, disp_sys_is_sfence_inval_ir;
  logic disp_sys_is_hfence_vvma, disp_sys_is_hfence_gvma;
  logic [CORE_XLEN-1:0]       disp_sys_src1_val;
  // SFENCE.VMA's rs2 is an XLEN-wide register, but the ASID it names is
  // ASIDLEN=16 bits (the spec's ASIDMAX for Sv39); bits above ASIDMAX are
  // reserved and ignored. The operands are carried at XLEN because that is what
  // the pipeline renames, so the high bits are genuinely unused here.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_XLEN-1:0]       disp_sys_src2_val;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CORE_TAG_W-1:0]      disp_sys_dst_tag;
  logic [CORE_IGEN_W-1:0]     disp_sys_dst_gen;
  logic                       disp_sys_dst_x0;

  // ==========================================================================
  // V (I-059): the integrated vector engine's declarations.
  // ==========================================================================
  // One vector macro is staged at a time and resolved at the ROB head, exactly
  // as a system macro is (section 10b). The stage carries the macro's ROB
  // identity, the reduced decode dispatch handed over, and the two captured
  // integer source values (a base address, a stride, an AVL or a scalar).
  logic                       disp_sys_is_vec;
  mosaic_pkg::vec_payload_t   disp_sys_vec;
  logic                       vec_valid_q;
  logic [CORE_IDX_W-1:0]      vec_index_q;
  logic [CORE_RGEN_W-1:0]     vec_gen_q;
  logic [CORE_UOP_W-1:0]      vec_uop_q;
  mosaic_pkg::vec_payload_t   vec_pay_q;
  logic [CORE_XLEN-1:0]       vec_src1_q, vec_src2_q;
  logic [CORE_TAG_W-1:0]      vec_dst_tag_q;
  logic [CORE_IGEN_W-1:0]     vec_dst_gen_q;
  logic                       vec_dst_x0_q;
  logic                       vec_at_head;
  logic                       vec_block;
  logic                       vec_is_mem;
  logic [4:0]                 vec_pay_q_vs1;
  logic                       vec_pay_q_vtype_dep;
  // The engine's own small sequencer: idle (waiting for the head to be the
  // staged macro), running (a unit is executing), done (the completion is owed
  // to the writeback path), trap (a fault or illegality is owed to the trap
  // controller).
  localparam logic [1:0] VEC_IDLE = 2'd0;
  localparam logic [1:0] VEC_RUN  = 2'd1;
  localparam logic [1:0] VEC_DONE = 2'd2;
  localparam logic [1:0] VEC_TRAP = 2'd3;
  logic [1:0]                 vec_state_q;
  logic                       vec_launch;
  logic                       vec_launch_vset;
  logic                       vec_launch_unit;
  logic                       vec_unit_done;
  logic                       vec_unit_illegal;
  logic [63:0]                vec_trap_cause_q, vec_trap_tval_q;
  logic [6:0]                 vec_vstart_q;
  logic                       vec_trap_take;
  logic                       vec_wb_want;
  logic                       vec_wb_valid;
  logic                       vec_wb_pending_q;
  mosaic_uop_pkg::wb_event_t  vec_wb_ev;
  logic                       vec_done_q;
  logic                       vec_macro_leave;

  // mosaic_vec_cfg: the architectural vector configuration and CSR state.
  logic                       vec_vset_valid, vec_vset_vs_off;
  logic [1:0]                 vec_vset_kind;
  logic [4:0]                 vec_vset_rd, vec_vset_uimm;
  logic [10:0]                vec_vtypei;
  logic [63:0]                vec_vset_rd_val;
  logic [63:0]                vec_vtype, vec_vl, vec_vstart;
  logic [63:0]                vec_vcsr, vec_vlenb, vec_vlmax;
  logic                       vec_vill;
  logic [15:0]                vec_cfg_gen;
  logic                       vec_csr_valid, vec_csr_write, vec_csr_ready;
  logic                       vec_csr_illegal;
  logic [11:0]                vec_csr_addr;
  logic [63:0]                vec_csr_wdata, vec_csr_rdata;
  logic                       vec_csr_commit;
  logic                       vec_csr_internal;
  logic [11:0]                vec_csr_internal_addr;
  logic [63:0]                vec_csr_internal_wdata;

  // mosaic_vec_desc: the legality authority and the per-macro progress record.
  logic                       vec_desc_alloc_valid, vec_desc_alloc_ready;
  logic                       vec_desc_release;
  logic [4:0]                 vec_desc_class, vec_desc_vd, vec_desc_vs1, vec_desc_vs2;
  logic                       vec_desc_mask_en;
  // Operand-shape statements the descriptor's group rules need: vs1 names no
  // vector register (scalar or selector), and vs2 of a .w widening form is at
  // the destination size.
  logic                       vec_desc_src1_scalar;
  logic                       vec_desc_vs2_wide;
  logic                       vec_desc_illegal, vec_desc_vtype_legal, vec_desc_cfg_legal;
  logic [3:0]                 vec_desc_reason;
  logic [2:0]                 vec_desc_sew_log2;
  logic signed [3:0]          vec_desc_lmul_exp;
  logic [7:0]                 vec_desc_elem_count;
  logic [CORE_VEC_SLOTS-1:0] vec_desc_elem_done_valid;
  logic [CORE_VEC_SLOTS*7-1:0] vec_desc_elem_done_index;
  logic                       vec_desc_fault_valid;
  logic [6:0]                 vec_desc_fault_elem;
  logic [3:0]                 vec_desc_fault_code;
  logic                       vec_desc_valid;
  logic [CORE_IDX_W-1:0]      vec_desc_rob_index;
  logic [CORE_RGEN_W-1:0]     vec_desc_rob_gen;
  logic [CORE_UOP_W-1:0]      vec_desc_uop_index;
  logic [7:0]                 vec_desc_vl;
  logic [6:0]                 vec_desc_vstart;
  logic [4:0]                 vec_desc_vd_out;
  logic [127:0]               vec_desc_bitmap;
  logic [7:0]                 vec_desc_prefix;
  logic [7:0]                 vec_desc_elems_done;
  logic                       vec_desc_fault_valid_out;
  logic [6:0]                 vec_desc_fault_elem_out;
  logic [3:0]                 vec_desc_fault_code_out;
  logic                       vec_desc_accepting;
  logic [7:0]                 vec_desc_rob_entries_used;
  logic [15:0]                vec_desc_alloc_ctr, vec_desc_release_ctr;

  // mosaic_vec_alu: the integer/mask/permute lane.
  //
  // The advertised family set, one bit per family (the numbering is
  // mosaic_vec_alu's). Only families with delivered unit-level evidence are
  // advertised, and each newly advertised family is added together with the
  // decode arm and the core-level case that reaches it, so the word always
  // matches what the core can dispatch. The ALU refuses any family whose bit is
  // clear (o_illegal, no VRF transaction):
  //
  //   0  ADDSUB    vadd / vsub / vrsub                        vec.integrated
  //   1  WIDE      vwaddu / vwadd / vwsubu / vwsub            rvv.integer_mask_permute
  //   2  MUL       vmul / vmulh / vmulhu / vmulhsu            rvv.integer_mask_permute
  //   3  MULW      vwmulu / vwmulsu / vwmul                   rvv.integer_mask_permute
  //   4  SHIFT     vsll / vsrl / vsra                         rvv.integer_mask_permute
  //   (5 NARROW is NOT advertised: the delivered stimulus and the ALU both
  //       mask the 2*SEW source to SEW -- mosaic_vec_alu.sv's
  //       `bb = ef_vs2 & width_mask(sew)` -- so vnsrl/vnsra/vnclip never
  //       consume a wide source and the family's defining behavior is
  //       unproven.  See results/reports/vector-family-advertisement.md.)
  //   6  LOGIC     vand / vor / vxor / vnot                   vec.integrated
  //   7  MINMAX    vminu / vmin / vmaxu / vmax                rvv.integer_mask_permute
  //   8  CMP       vmseq .. vmsgt                             rvv.integer_mask_permute
  //   9  SAT       vsadd*, vssub*, vaadd*, vasub*             rvv.integer_mask_permute
  //  10  MASKLOG   the eight mask-register logical ops        rvv.integer_mask_permute
  //  11  MASKPFX   vmsbf / vmsif / vmsof                      rvv.mask_prefix_*
  //  12  SLIDE     vslideup.vx / vslidedown.vx                rvv.integer_mask_permute
  //  13  GATHER    vrgather.vv                                rvv.integer_mask_permute
  //  14  COMPRESS  vcompress.vm                               rvv.integer_mask_permute
  //  15  REDUCE    vredsum .. vredxor                         rvv.integer_mask_permute
  //  16  REDWIDE   vwredsumu / vwredsum                       rvv.integer_mask_permute
  //
  // The evidence column is the *stimulus*, read rather than trusted by name:
  // PhaseElementLane / PhaseReduceLane / PhasePermuteLane / PhaseCoverage in
  // sim/unit/tb_vec.cpp drive each operation against the host oracle.
  // CASE=vec.selfcheck_corpus then proves every family above through fetch,
  // decode, rename, issue and the vector engine on the integrated core.
  // Families the ALU does not implement (divide, multiply-accumulate, scaling
  // shifts, vsmul, extension, viota/vid, the moves, vector FP and every other
  // memory class) have no bit and no decode arm.
`ifdef MOSAIC_CORE_MUTANT_VEC_CAPS_NO_MASKPFX
  // NEGATIVE CONTROL: only the mask-prefix family's capability bit is cleared,
  // so the ALU refuses vmsbf/vmsif/vmsof again. CASE=vec.mask_prefix_at_core
  // must fail at the first plain mask-prefix cell; that failure is what proves
  // the case tests the advertisement rather than merely running.
  localparam logic [16:0]     VEC_ALU_CAPS = 17'h1F7DF;   // all but MASKPFX (bit 11)
`elsif MOSAIC_CORE_MUTANT_VEC_CAPS_NEW_OFF
  // NEGATIVE CONTROL: the twelve families advertised for the ALU (bits 1-4,
  // 7-9 and 12-16) are cleared together, leaving only the four the core
  // shipped before. Each self-checking program in tests/programs/vec/src/ uses
  // exactly one of the cleared families, so running it alone against this
  // mutant isolates that family's capability bit.
  localparam logic [16:0]     VEC_ALU_CAPS = 17'b00000_1100_0100_0001;
`else
  localparam logic [16:0]     VEC_ALU_CAPS = 17'h1FFDF;   // all but NARROW (bit 5)
`endif
  logic                       vec_alu_exec_valid;
  logic [63:0]                vec_alu_scalar;
  logic                       vec_alu_done, vec_alu_illegal;
  logic                       vec_alu_sat;
  logic [7:0]                 vec_alu_elems, vec_alu_cur;
  logic [63:0]                vec_alu_acc;
  logic [7:0]                 vec_alu_trace_elem;
  logic [31:0]                vec_alu_src_rd_ctr;

  // mosaic_vec_lsu: the memory packetizer.
  localparam logic [7:0]      VEC_LSU_CAPS = 8'b0000_0001;  // unit-stride only
  logic                       vec_lsu_exec_valid;
  logic [3:0]                 vec_lsu_mode;
  logic                       vec_lsu_we, vec_lsu_ordered;
  logic [3:0]                 vec_lsu_nf;
  logic [4:0]                 vec_lsu_vd, vec_lsu_data, vec_lsu_index;
  logic [2:0]                 vec_lsu_idx_sew;
  logic [2:0]                 vec_lsu_eew;
  logic [63:0]                vec_lsu_base, vec_lsu_stride;
  logic                       vec_lsu_mask_en;
  logic                       vec_lsu_busy, vec_lsu_done, vec_lsu_illegal, vec_lsu_trap;
  logic [6:0]                 vec_lsu_trap_elem;
  logic [3:0]                 vec_lsu_trap_code;
  logic                       vec_lsu_stopped;
  logic [6:0]                 vec_lsu_stop_elem;
  logic [7:0]                 vec_lsu_elems;
  logic [31:0]                vec_lsu_req_ctr;
  // I-084: the elements the vector coalescer removed from the request stream.
  logic [31:0]                vec_lsu_merge_ctr;

  // mosaic_vec_restart: the partial-trap / vstart controller.
  logic                       vec_rst_exec_valid;
  logic [3:0]                 vec_rst_exec_mode;
  logic                       vec_rst_exec_we, vec_rst_exec_fof;
  logic [3:0]                 vec_rst_exec_nf;
  logic                       vec_rst_stop;
  logic                       vec_rst_busy, vec_rst_resolved, vec_rst_illegal;
  logic                       vec_rst_trap;
  logic [6:0]                 vec_rst_vstart;
  logic [3:0]                 vec_rst_trap_code;
  logic                       vec_rst_vl_write;
  logic [7:0]                 vec_rst_vl_new;
  logic                       vec_rst_fof_trim, vec_rst_complete, vec_rst_retire_ok;
  logic                       vec_rst_restart_ready;
  logic [6:0]                 vec_rst_restart_vstart;
  logic [7:0]                 vec_rst_elems_committed;
  logic                       vec_rst_prefix_agree;
  logic                       vec_rst_elem_done_valid;
  logic [6:0]                 vec_rst_elem_done_index;
  logic                       vec_rst_fault_valid;
  logic [6:0]                 vec_rst_fault_elem;
  logic [3:0]                 vec_rst_fault_code;

  // mosaic_vec_chain: the element-packet identity discipline (I-058).
  logic                       vec_chain_p_alloc_valid, vec_chain_p_alloc_ready;
  logic [CORE_RGEN_W-1:0]     vec_chain_p_gen;
  logic [4:0]                 vec_chain_p_vd;
  logic [7:0]                 vec_chain_p_vl;
  logic [CORE_VEC_SLOTS-1:0] vec_chain_p_wr_valid, vec_chain_p_wr_accept;
  logic [CORE_VEC_SLOTS*7-1:0] vec_chain_p_wr_index;
  logic [CORE_VEC_SLOTS*64-1:0] vec_chain_p_wr_data;
  logic [CORE_VEC_SLOTS*CORE_RGEN_W-1:0] vec_chain_p_wr_gen;
  logic                       vec_chain_p_fault_valid;
  logic [6:0]                 vec_chain_p_fault_elem;
  logic                       vec_chain_p_cancel, vec_chain_p_done;
  logic [CORE_VEC_SLOTS-1:0] vec_chain_accept_valid;
  logic [CORE_VEC_SLOTS*7-1:0] vec_chain_accept_index;
  logic                       vec_chain_valid;
  logic [CORE_RGEN_W-1:0]     vec_chain_gen;
  logic [4:0]                 vec_chain_vd;
  logic                       vec_chain_done, vec_chain_fault;
  logic [6:0]                 vec_chain_fault_elem;
  logic [15:0]                vec_chain_pkt_accept_ctr, vec_chain_pkt_refuse_ctr;

  // One architectural VRF: physical slots belong to the execution pool.
  // The ordered scalar memory walker uses slot zero only.
  logic [CORE_VEC_SLOTS-1:0] vec_vrf_rd_valid, vec_vrf_rd_gnt, vec_vrf_rd_rsp_valid;
  logic [CORE_VEC_SLOTS*5-1:0] vec_vrf_rd_base;
  logic [CORE_VEC_SLOTS*7-1:0] vec_vrf_rd_elem;
  logic [CORE_VEC_SLOTS*3-1:0] vec_vrf_rd_sew;
  logic [CORE_VEC_SLOTS*4-1:0] vec_vrf_rd_lmul;
  logic [CORE_VEC_SLOTS*16-1:0] vec_vrf_rd_tag, vec_vrf_rd_rsp_tag;
  logic [CORE_VEC_SLOTS*64-1:0] vec_vrf_rd_rsp_data;
  logic [CORE_VEC_SLOTS-1:0] vec_vrf_wr_valid, vec_vrf_wr_gnt;
  logic [CORE_VEC_SLOTS*5-1:0] vec_vrf_wr_base;
  logic [CORE_VEC_SLOTS*7-1:0] vec_vrf_wr_elem;
  logic [CORE_VEC_SLOTS*3-1:0] vec_vrf_wr_sew;
  logic [CORE_VEC_SLOTS*4-1:0] vec_vrf_wr_lmul;
  logic [CORE_VEC_SLOTS*64-1:0] vec_vrf_wr_data;
  logic vec_pool_done, vec_pool_illegal;
  logic [CORE_VEC_SLOTS-1:0] vec_pool_comp_valid, vec_pool_comp_ready, vec_pool_identity_ok;
  logic [CORE_VEC_SLOTS*7-1:0] vec_pool_comp_index;
  logic [CORE_VEC_SLOTS*64-1:0] vec_pool_comp_data;
  logic [CORE_VEC_SLOTS*CORE_RGEN_W-1:0] vec_pool_comp_gen;
  logic [CORE_VEC_SLOTS*CORE_IDX_W-1:0] vec_pool_comp_rob;
  logic [CORE_VEC_SLOTS*CORE_UOP_W-1:0] vec_pool_comp_uop;
  logic [CORE_VEC_SLOTS-1:0] vec_pool_rd_valid, vec_pool_rd_gnt, vec_pool_rd_rsp_valid;
  logic [CORE_VEC_SLOTS*5-1:0] vec_pool_rd_base;
  logic [CORE_VEC_SLOTS*7-1:0] vec_pool_rd_elem;
  logic [CORE_VEC_SLOTS*3-1:0] vec_pool_rd_sew;
  logic [CORE_VEC_SLOTS*4-1:0] vec_pool_rd_lmul;
  logic [CORE_VEC_SLOTS*16-1:0] vec_pool_rd_tag, vec_pool_rd_rsp_tag;
  logic [CORE_VEC_SLOTS*64-1:0] vec_pool_rd_rsp_data;
  logic [CORE_VEC_SLOTS-1:0] vec_pool_wr_valid, vec_pool_wr_gnt;
  logic [CORE_VEC_SLOTS*5-1:0] vec_pool_wr_base;
  logic [CORE_VEC_SLOTS*7-1:0] vec_pool_wr_elem;
  logic [CORE_VEC_SLOTS*3-1:0] vec_pool_wr_sew;
  logic [CORE_VEC_SLOTS*4-1:0] vec_pool_wr_lmul;
  logic [CORE_VEC_SLOTS*64-1:0] vec_pool_wr_data;
  logic                       vec_lsu_owns_vrf;
  // mosaic_vec_fp: the vector floating-point lane (I-055). Its family
  // numbering, its VRF protocol and its flag rule are the unit's own; the
  // engine routes a `kind == 4` macro to it and shares the VRF with it. The
  // capability word enables the fifteen declared families -- the unit's own
  // legality gate refuses unsupported SEW/LMUL/form combinations.
  localparam logic [14:0]     VEC_FP_CAPS = 15'h7FFF;
`ifdef MOSAIC_CORE_MUTANT_VEC_FP_CAPS_OFF
  // NEGATIVE CONTROL: every vector-FP capability bit is clear, so the unit
  // refuses each family exactly as it did before the wiring and the core-level
  // FP case's first arithmetic check fails with the illegal-instruction trap it
  // names.
  localparam logic [14:0]     VEC_FP_CAPS_EFF = 15'h0000;
`else
  localparam logic [14:0]     VEC_FP_CAPS_EFF = VEC_FP_CAPS;
`endif
  logic                       vec_fp_exec_valid;
  logic vec_fp_done, vec_fp_illegal;
  logic [4:0]                 vec_fp_commit_flags;
  logic                       vec_fp_commit;
  logic                       vec_fp_commit_valid;
  logic [4:0]                 vec_fp_merge_flags;
  /* verilator lint_off UNUSEDSIGNAL */
  // Read only by an evidence port or a control; kept named so the wiring is
  // single-sourced.
  logic [31:0]                vec_fp_fpu_issues;
  logic [15:0]                vec_fp_commit_ctr;
  logic                       vec_fp_macro_pending;
  logic [4:0]                 vec_fp_fflags_pending;
  logic [4:0]                 vec_fp_fflags_arch;
  logic [7:0]                 vec_fp_fpu_latency, vec_fp_last_latency;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [31:0]                vec_vrf_rd_gnt_ctr, vec_vrf_wr_gnt_ctr, vec_vrf_rd_bad_ctr;
  logic [31:0]                vec_vrf_rows, vec_vrf_banks;
  // The unit's write data before the lane-quota gate. In the shipping build the
  // gate is the identity; the DISCARD_REST control makes it drop the writes of a
  // macro-in-flight whose plan-lane the newly requested (smaller) quota no
  // longer covers.
  logic [CORE_VEC_SLOTS*64-1:0] vec_vrf_wr_data_raw;

  // ------------------------------------------------------------------ the
  // lane broker (I-059). The committed quota and its evidence; the per-macro
  // lane plan; and the eight per-lane element counters.
  logic [3:0]                 lane_quota;
  logic [3:0]                 lane_req_quota;
  logic [7:0]                 lane_gen;
  logic                       lane_busy, lane_stop_admit, lane_macro_live;
  logic [31:0]                lane_publish_ctr, lane_ack_req_ctr, lane_ack_ctr;
  logic [31:0]                lane_req_mid_macro_ctr, lane_pub_mid_macro_ctr;
  logic [31:0]                lane_abort_ctr;
  // I-084: the broker's own budget, read back so the comparison states the
  // budget rather than restating it.
  logic [3:0]                 lane_quota_max, lane_quota_reset;
  logic                       lane_ack;
  logic                       lane_macro_insert;
  logic                       lane_wb_new;
  /* verilator lint_off UNUSEDSIGNAL */
  // Bit 3 (the value 8) is read only by the DISCARD_REST gate; the lane mask
  // below uses the low three bits, for which 8 wraps to 0 and subtracts to 7.
  logic [3:0]                 lane_plan_quota_q;
  /* verilator lint_on UNUSEDSIGNAL */

  // the vector engine's memory port, merged onto the core's one data port
  logic                       vec_mem_req_valid, vec_mem_req_ready;
  logic [63:0]                vec_mem_req_addr, vec_mem_req_wdata;
  logic [7:0]                 vec_mem_req_wmask;
  logic                       vec_mem_req_we;
  logic [3:0]                 vec_mem_req_size;
  logic [6:0]                 vec_mem_req_elem;
  logic [3:0]                 vec_mem_req_field;
  logic                       vec_mem_rsp_valid;
  logic [63:0]                vec_mem_rsp_rdata;
  logic                       vec_mem_rsp_fault;
  logic                       vec_mem_rsp_fault_raw;
  logic [3:0]                 vec_mem_rsp_code;
  logic [6:0]                 vec_mem_rsp_elem_q;
  logic [3:0]                 vec_mem_rsp_field_q;

  // vector CSR address decode and the CSR read mux
  logic                       csr_is_vec;
  logic [63:0]                csr_rdata_final;
  logic                       vec_vstart_clear;

  // evidence
  logic [31:0]                vec_macro_ctr, vec_elem_ctr, vec_trap_ctr, vec_retire_ctr;
  logic [31:0]                vec_fault_ctr;

  // ---------------------------------------------------- the CSR/trap evidence
  logic [31:0] sys_exec_ctr, exc_capture_ctr, exc_gen_mismatch_ctr;
  logic [31:0] trap_irq_ctr, sys_redirect_ctr;

  // The exception payload of each ROB entry, indexed by slot. The ROB carries
  // the *bit* "this entry excepted"; the cause and tval are what the trap entry
  // needs and the ROB's descriptor does not hold, so they are recorded here when
  // the completion that raised the exception is accepted, tagged with the slot's
  // generation so a stale record cannot be read for a recycled slot.
  logic [63:0]                exc_cause_q [0:CORE_ROB_N-1];
  logic [63:0]                exc_tval_q  [0:CORE_ROB_N-1];
  logic [CORE_RGEN_W-1:0]     exc_rec_gen_q [0:CORE_ROB_N-1];

  // Cross-section hooks for optional Wave 2/3 unconventional subsystems.
  // Declaring these before first read keeps slang-tidy --single-unit clean.
  logic                       uc_bctrl_stop_admit;
  logic                       uc_tlb_probe_valid;
  logic [63:0]                uc_tlb_probe_va;
  logic                       uc_tlb_probe_hit;
  logic [63:0]                uc_tlb_probe_pa;
  logic                       uc_tlb_probe_perm_ok;
  logic                       uc_tlb_probe_a_ok;
  logic [1:0]                 uc_tlb_probe_pbmt;
  logic                       uc_itlb_unused_probe_hit;
  logic [63:0]                uc_itlb_unused_probe_pa;
  logic                       uc_itlb_unused_probe_perm_ok;
  logic                       uc_itlb_unused_probe_a_ok;
  logic [1:0]                 uc_itlb_unused_probe_pbmt;
  logic                       uc_imc_bus_req_valid;
  logic                       uc_imc_bus_req_ready;
  mosaic_uop_pkg::mem_req_t   uc_imc_bus_req;
  logic                       uc_imc_bus_rsp_valid;
  logic [63:0]                uc_imc_bus_rsp_rdata;
  logic                       uc_imc_bus_rsp_fault;
  logic                       uc_dc_imc_inflight_q;
  logic                       uc_imc_dmem_req_valid_c, uc_imc_dmem_req_ready_c;
  logic                       uc_b2_en_c;
  logic                       uc_imc_bus_active_q, uc_imc_bus_inflight_q, uc_imc_bus_dirty_q;
  logic                       uc_imc_starve_q;
  logic                       uc_imc_prio_c;
  logic                       uc_imc_dc_req_valid_c, uc_imc_dc_req_ready_c;
  logic [1:0]                 dc_cpu_req_pbmt_c;
  logic [CORE_LSU_PIPE_W-1:0] dc_cpu_req_id_c;
  logic                       uc_l0_fast_fire_c;
  logic                       uc_l0_rsp_valid_q;
  mosaic_uop_pkg::lsu_rsp_t   uc_l0_rsp_q;
  logic [63:0]                uc_pmp_probe_pa_c;
  logic                       uc_pmp_allow_c;
  logic [63:0]                uc_l0_pa_c;
  logic                       uc_l0_pmp_allow;

  // Wave 1 Frontend + B1/B4 hoisted cross-section declarations (slang-tidy safe)
  typedef struct packed {
    logic                 is_ctrl;
    logic                 is_branch;
    logic                 is_jal;
    logic                 is_jalr;
    logic                 is_call;
    logic                 is_return;
    logic                 is_bwd;
    logic [2:0]           len;
    logic [CORE_XLEN-1:0] link_pc;
    logic [CORE_XLEN-1:0] imm_target;
  } fe_predec_t;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic fe_predec_t fe_predec(
      input logic [CORE_XLEN-1:0] pc,
      input logic [31:0]          raw
  );
    fe_predec_t p;
    logic [15:0] c;
    logic [6:0]  op;
    logic [2:0]  f3;
    logic [4:0]  rd, rs1;
    logic        has_link_v;
    logic [CORE_XLEN-1:0] b_imm, j_imm, cb_imm, cj_imm;
    begin
      p = '0;
      c = raw[15:0];
      op = raw[6:0];
      f3 = raw[14:12];
      rd = raw[11:7];
      rs1 = raw[19:15];
      has_link_v = 1'b0;
      if (c[1:0] != 2'b11) begin
        p.len = 3'd2;
        p.link_pc = pc + CORE_XLEN'(2);
        if (c[1:0] == 2'b01) begin
          if (c[15:13] == 3'b101) begin // C.J (RV64: 3'b001 is C.ADDIW, NOT C.JAL!)
            cj_imm = {{52{c[12]}}, c[12], c[8], c[10:9], c[6], c[7], c[2], c[11], c[5:3], 1'b0};
            p.is_ctrl    = 1'b1;
            p.is_jal     = 1'b1;
            p.imm_target = pc + cj_imm;
          end else if ((c[15:13] == 3'b110) || (c[15:13] == 3'b111)) begin // C.BEQZ / C.BNEZ
            cb_imm = {{55{c[12]}}, c[12], c[6:5], c[2], c[11:10], c[4:3], 1'b0};
            p.is_ctrl    = 1'b1;
            p.is_branch  = 1'b1;
            p.is_bwd     = c[12];
            p.imm_target = pc + cb_imm;
          end
        end else if ((c[1:0] == 2'b10) && (c[15:13] == 3'b100) &&
                     (c[6:2] == 5'd0) && (c[11:7] != 5'd0)) begin // C.JR / C.JALR
          p.is_ctrl   = 1'b1;
          p.is_jalr   = 1'b1;
          p.is_call   = c[12];
          p.is_return = !c[12] && ((c[11:7] == 5'd1) || (c[11:7] == 5'd5));
        end
      end else begin
        p.len = 3'd4;
        p.link_pc = pc + CORE_XLEN'(4);
        if ((op == 7'b1100011) && (f3 != 3'b010) && (f3 != 3'b011)) begin // BRANCH
          b_imm = {{51{raw[31]}}, raw[31], raw[7], raw[30:25], raw[11:8], 1'b0};
          p.is_ctrl    = 1'b1;
          p.is_branch  = 1'b1;
          p.is_bwd     = raw[31];
          p.imm_target = pc + b_imm;
        end else if (op == 7'b1101111) begin // JAL
          j_imm = {{43{raw[31]}}, raw[31], raw[19:12], raw[20], raw[30:21], 1'b0};
          p.is_ctrl    = 1'b1;
          p.is_jal     = 1'b1;
          has_link_v   = (rd == 5'd1) || (rd == 5'd5);
          p.is_call    = has_link_v;
          p.imm_target = pc + j_imm;
        end else if ((op == 7'b1100111) && (f3 == 3'b000)) begin // JALR
          p.is_ctrl   = 1'b1;
          p.is_jalr   = 1'b1;
          has_link_v  = (rd == 5'd1) || (rd == 5'd5);
          p.is_call   = has_link_v && (((rs1 != 5'd1) && (rs1 != 5'd5)) || (rd == rs1));
          p.is_return = ((!has_link_v) && ((rs1 == 5'd1) || (rs1 == 5'd5))) ||
                        (has_link_v && ((rs1 == 5'd1) || (rs1 == 5'd5)) && (rd != rs1));
        end
      end
      fe_predec = p;
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  localparam int unsigned FE_L1_DEC_I = (CORE_DECODE_W >= 2) ? 1 : 0;

  logic [63:0]                pmp_f2_req_addr_c;
  logic [3:0]                 pmp_f2_req_bytes_c;
  logic                       pmp_f2_allow;
  logic [63:0]                fe_pa0_c;
  logic [3:0]                 fe_pmp_f1_bytes_c;
  logic                       fe_l0_hit_c;
  logic                       fe_l0_is_rvc_c;
  logic                       fe_cross_pg_q;

  // 16-entry (8 sets x 2 ways, 1 KiB) x 64B Fetch Line Buffer
  localparam int unsigned FE_LBUF_SETS = 8;
  localparam int unsigned FE_LBUF_WAYS = 2;
  logic [FE_LBUF_WAYS-1:0]    fe_lbuf_valid_q [0:FE_LBUF_SETS-1];
  logic [54:0]                fe_lbuf_tag_q   [0:FE_LBUF_SETS-1][0:FE_LBUF_WAYS-1];
  logic [7:0]                 fe_lbuf_wmask_q [0:FE_LBUF_SETS-1][0:FE_LBUF_WAYS-1];
  logic [511:0]               fe_lbuf_data_q  [0:FE_LBUF_SETS-1][0:FE_LBUF_WAYS-1];
  logic [FE_LBUF_SETS-1:0]    fe_lbuf_repl_q;
  logic [CORE_EPOCH_W-1:0]    fe_epoch_q;
  logic                       fe_lbuf_req_q;
  logic                       fe_lbuf_req_way_q;
  logic [2:0]                 fe_lbuf_req_set_q;
  logic [2:0]                 fe_lbuf_req_beat_q;
  logic [63:3]                fe_lbuf_req_pa_q;
  logic [CORE_EPOCH_W-1:0]    fe_lbuf_req_epoch_q;
  logic [CORE_REQ_ID_W-1:0]   fe_lbuf_req_id_q;
  logic                       fe_lbuf_req_stale_q;
  logic                       fe_lbuf_req_is_lookahead_q;
  logic                       fe_lbuf_lookahead_want_c;
  logic                       fe_lbuf_nxt_pf_want_c;
  logic                       fe_early_misp_pf_want_c;
  logic                       fe_early_misp_hit_c;
  logic [63:3]                fe_lbuf_req_target_pa_c;
  logic                       fe_lbuf_pmp_any_en_c;
  logic                       fe_lbuf_fault_q;
  logic [CORE_XLEN-1:0]       fe_lbuf_fault_pc_q;
  logic [15:0]                fe_cross_lo16_q;
  logic [CORE_XLEN-1:0]       fe_cross_pc0_q;

  // Packetizer outputs & push handshake
  logic                       fe_pkt_push_valid_c;
  logic [CORE_GRP_CNT_W-1:0]  fe_pkt_push_count_c;
  logic                       fe_pkt_push_fire_c;
  logic                       fe_pkt_lbuf_hit_c;
  logic                       fe_pkt_miss_req_c;
  logic                       fe_xl_fault_consume_c;
  logic [CORE_XLEN-1:0]       fe_pkt_pc_c      [0:CORE_DECODE_W-1];
  logic [31:0]                fe_pkt_bits_c    [0:CORE_DECODE_W-1];
  logic [2:0]                 fe_pkt_len_c     [0:CORE_DECODE_W-1];
  logic [CORE_DECODE_W-1:0]   fe_pkt_illegal_c;
  logic [CORE_DECODE_W-1:0]   fe_pkt_fault_c;
  logic [CORE_DECODE_W-1:0]   fe_pkt_pmp_c;
  logic [4:0]                 fe_pkt_xcause_c  [0:CORE_DECODE_W-1];
  logic [CORE_XLEN-1:0]       fe_pkt_next_pc_c;

  // Predictor & speculative RAS overlay
  logic                       fe_pred_q_valid;
  logic [CORE_XLEN-1:0]       fe_pred_q_pc;
  logic                       fe_pred_q_is_branch, fe_pred_q_is_jump, fe_pred_q_is_return;
  logic                       fe_pred_q_is_indir, fe_cmt_is_indir_c;
  logic                       fe_pred_taken_w, fe_pred_btb_hit_w, fe_pred_bpu_valid_w;
  logic [CORE_XLEN-1:0]       fe_pred_target_w;
  logic                       fe_spec_br_valid_c, fe_spec_br_taken_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [11:0]                fe_pred_spec_ghr12_unused_w;
  logic [31:0]                fe_pred_spec_ghr32_unused_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0]                fe_pred_spec_ghr64_w, fe_arch_ghr_q, fe_next_arch_ghr_c;
  logic [15:0]                fe_pred_spec_phr16_w, fe_arch_phr_q, fe_next_arch_phr_c;
  logic [CORE_XLEN-1:0]       fe_sras_mem_q    [0:15];
  logic [4:0]                 fe_sras_sp_q;
  logic [CORE_XLEN-1:0]       fe_aras_mem_q    [0:15];
  logic [4:0]                 fe_aras_sp_q;
  logic                       fe_pkt_push_pred_taken  [0:CORE_DECODE_W-1];
  logic [CORE_XLEN-1:0]       fe_pkt_push_pred_target [0:CORE_DECODE_W-1];
  logic [CORE_DECODE_W-1:0]   fe_pkt_push_is_ctrl;
  logic [CORE_DECODE_W-1:0]   fe_pkt_push_is_branch;
  logic [CORE_DECODE_W-1:0]   fe_pkt_push_is_jal;
  logic [CORE_DECODE_W-1:0]   fe_pkt_push_is_jalr;
  logic [CORE_DECODE_W-1:0]   fe_pkt_push_is_call;
  logic [CORE_DECODE_W-1:0]   fe_pkt_push_is_ret;
  logic [CORE_DECODE_W-1:0]   fe_pkt_push_ras_pop;
  logic [CORE_DECODE_W-1:0]   fe_pkt_push_ras_push;
  logic [CORE_XLEN-1:0]       fe_pkt_push_link_pc     [0:CORE_DECODE_W-1];

  // Control-transfer prediction FIFO (fetch push -> ROB alloc)
  localparam int unsigned FE_PFIFO_N = 32;
  logic                       fe_pf_taken_q  [0:FE_PFIFO_N-1];
  logic [CORE_XLEN-1:0]       fe_pf_target_q [0:FE_PFIFO_N-1];
  logic [2:0]                 fe_pf_len_q    [0:FE_PFIFO_N-1];
  logic                       fe_pf_is_br_q  [0:FE_PFIFO_N-1];
  logic                       fe_pf_is_jal_q [0:FE_PFIFO_N-1];
  logic                       fe_pf_is_jlr_q [0:FE_PFIFO_N-1];
  logic                       fe_pf_is_cal_q [0:FE_PFIFO_N-1];
  logic                       fe_pf_is_ret_q [0:FE_PFIFO_N-1];
  logic [63:0]                fe_pf_ghr_q    [0:FE_PFIFO_N-1];
  logic [15:0]                fe_pf_phr_q    [0:FE_PFIFO_N-1];
  logic [4:0]                 fe_pf_head_q, fe_pf_tail_q;
  logic [5:0]                 fe_pf_cnt_q;

  // Per-ROB-slot prediction & resolution tables
  logic [CORE_ROB_N-1:0]      fe_rob_is_ctrl_q;
  logic [CORE_RGEN_W-1:0]     fe_rob_gen_q        [0:CORE_ROB_N-1];
  logic [CORE_ROB_N-1:0]      fe_rob_is_branch_q;
  logic [CORE_ROB_N-1:0]      fe_rob_is_jal_q;
  logic [CORE_ROB_N-1:0]      fe_rob_is_jalr_q;
  logic [CORE_ROB_N-1:0]      fe_rob_is_call_q;
  logic [CORE_ROB_N-1:0]      fe_rob_is_ret_q;
  logic [CORE_ROB_N-1:0]      fe_rob_pred_taken_q;
  logic [CORE_XLEN-1:0]       fe_rob_pred_target_q [0:CORE_ROB_N-1];
  logic [2:0]                 fe_rob_len_q         [0:CORE_ROB_N-1];
  logic [63:0]                fe_rob_ghr_q         [0:CORE_ROB_N-1];
  logic [15:0]                fe_rob_phr_q         [0:CORE_ROB_N-1];
  logic [CORE_ROB_N-1:0]      fe_rob_res_valid_q;
  logic [CORE_ROB_N-1:0]      fe_rob_res_taken_q;
  logic [CORE_XLEN-1:0]       fe_rob_res_target_q  [0:CORE_ROB_N-1];
  logic [CORE_RGEN_W-1:0]     fe_rob_res_gen_q     [0:CORE_ROB_N-1];
  logic [CORE_ROB_N-1:0]      fe_rob_misp_q;
  logic                       fe_early_misp_hold_c;
  logic [CORE_XLEN-1:0]       fe_early_misp_tgt_c;

  localparam int unsigned FE_L1_RET_I = (CORE_RET_N >= 2) ? 1 : 0;
  logic                       fe_head0_is_ctrl_c, fe_head0_res_ready_c;
  logic                       fe_head0_wait_res_c, fe_head0_mispred_c;
  logic                       fe_head1_is_ctrl_c, fe_head1_res_ready_c, fe_head1_mispred_c;
  logic                       fe_cmt_ctrl0_c, fe_cmt_ctrl1_c, fe_cmt_ctrl_valid_c;
  logic [CORE_IDX_W-1:0]      fe_cmt_ctrl_idx_c;
  logic [CORE_XLEN-1:0]       fe_cmt_ctrl_pc_c;
  logic                       fe_cmt_ctrl_misp_c;
  logic [31:0]                fe_br_total_ctr_q, fe_br_mispred_ctr_q;
  logic [31:0]                fe_fbuf_hit_ctr_q, fe_fbuf_miss_ctr_q;
  logic [31:0]                fe_dual_push_ctr_q, fe_empty_cyc_ctr_q;

  // B1 dispatch head & Tile-RC hoisted links
  logic                         disp_head_valid;
  logic [CORE_XLEN-1:0]         disp_head_pc;
  mosaic_uop_pkg::uop_class_e   disp_head_class;
  logic [15:0]                  disp_head_age;
  logic                         disp_head_s1_v, disp_head_s2_v;
  logic [CORE_TAG_W-1:0]        disp_head_s1_tag, disp_head_s2_tag;
  logic [CORE_IGEN_W-1:0]       disp_head_s1_gen, disp_head_s2_gen;
  logic                         disp_head_fire;
  logic                         disp_rc_q_valid;
  logic [CORE_TAG_W-1:0]        disp_rc_q_tag;
  logic [CORE_IGEN_W-1:0]       disp_rc_q_gen;
  logic [1:0]                   disp_rc_q_slot;
  logic                         uc_lt_legal_w;
  logic [CORE_TGT_W-1:0]        uc_lt_dst_cluster_w;
  logic                         uc_rc_rd_hit_w;
  logic [63:0]                  uc_rc_rd_data_w;

  // B4 Vec-Rep closed-form fast-path hoisted links
  logic                         uc_vrep_cand_c;
  logic                         uc_vrep_fb_pulse_q;
  logic                         uc_vrep_done_q;
  logic                         uc_vrep_wr_active_c;
  logic [CORE_VEC_SLOTS-1:0]    uc_vrep_wr_valid_c;
  logic [CORE_VEC_SLOTS*5-1:0]  uc_vrep_wr_base_c;
  logic [CORE_VEC_SLOTS*7-1:0]  uc_vrep_wr_elem_c;
  logic [CORE_VEC_SLOTS*3-1:0]  uc_vrep_wr_sew_c;
  logic [CORE_VEC_SLOTS*4-1:0]  uc_vrep_wr_lmul_c;
  logic [CORE_VEC_SLOTS*64-1:0] uc_vrep_wr_data_c;
  logic                         tlb_sfence_valid;
  logic                         tlb_satp_write;

  // Leaf modules bring out observation and status outputs that this package
  // does not consume -- the fetch unit's delivery counters, the retire module's
  // event classification flags, the rename module's debug views, the second
  // allocation lane of rename. Leaving those pins empty is stated here, once,
  // rather than by declaring dozens of nets nobody reads; nothing functional is
  // routed through them, and the units' own cases read them where they matter.
  /* verilator lint_off PINCONNECTEMPTY */

  // ==========================================================================
  // 1. Fetch
  // ==========================================================================
  // The request side: a request is issued whenever the frontend may run.
  // `pred_valid` is tied low, so the predictor offers no next PC and the
  // generator takes its fall-through arm -- the documented
  // `pred_next_valid ? pred_next_pc : last_pc + 4`, with the prediction side
  // disabled because this package cannot classify an instruction before it has
  // been fetched and decoded. Every taken branch therefore redirects; that is a
  // deliberate correctness-first choice, and recovery is what the case exercises.
  // Composition of the two readinesses, and they are different things:
  // `fetch_slot_free` is the fetch unit's credit for an outstanding request, and
  // `imem_req_ready` is the memory endpoint accepting one. The request is
  // offered to the memory whenever fetch has a credit, and is handed to fetch
  // only in the cycle the memory took it, so exactly one request is issued and
  // one slot is spent.
  // The WFI halt stops the front end the same way a recovery does: there is no
  // instruction to fetch until the wake event, and fetching ahead of it would
  // execute past the halt.
  // The front end is also held off while the cache fence (below) is writing the
  // data cache back and invalidating the instruction cache: a fetch issued in
  // that window would race the two steps it is ordering. The declaration sits
  // here rather than with the rest of the cache-path signals below, because
  // `want_imem_req` reads it and slang rejects a use that precedes its
  // declaration (Verilator accepts either order, so only the second tool sees it).
  logic                     cache_fence_busy;
  logic                     leg_fetch_req_valid_int;
  logic                     leg_ic_cpu_req_valid;
  logic                     leg_ic_rsp_valid;
  logic                     leg_fetch_rsp_ready;
  logic [CORE_REQ_ID_W-1:0] leg_fetch_req_id;
  logic [CORE_EPOCH_W-1:0]  leg_fetch_req_epoch;
  logic                     fe_lbuf_ic_req_valid_c;
  mosaic_uop_pkg::mem_req_t fe_lbuf_ic_req_c;
  logic [CORE_REQ_ID_W-1:0] fe_lbuf_req_id_c;
  logic [63:0]              fe_xl_va_req_c;
  logic                     fe_xl_ok0_c;
  logic                     fe_lbuf_inv_c;
  mosaic_uop_pkg::mem_rsp_t ic_cpu_rsp;
  logic                     leg_fetch_fault_hold_q;
  logic                     leg_fetch_fault_block_c;

  always_ff @(posedge clk) begin
    if (rst || fetch_redir_valid) begin
      leg_fetch_fault_hold_q <= 1'b0;
    end else if (!fe_fast_fetch_en_i &&
                 ((leg_ic_rsp_valid && ic_cpu_rsp.fault && fetch_rsp_live) ||
                  fetch_out_fault)) begin
      leg_fetch_fault_hold_q <= 1'b1;
    end
  end

  assign leg_fetch_fault_block_c = !fe_fast_fetch_en_i &&
                                   (leg_fetch_fault_hold_q || fetch_out_fault ||
                                    (leg_ic_rsp_valid && ic_cpu_rsp.fault && fetch_rsp_live));

  assign want_imem_req      = !recovering && !wfi_halt && !cache_fence_busy && !leg_fetch_fault_block_c;
  assign fetch_next_pc      = fetch_rsp_live
                              ? (fetch_pc_q + CORE_XLEN'(fetch_rsp_len))
                              : fetch_pc_q;

  assign fe_xl_va_req_c   = fe_fast_fetch_en_i
                            ? (fe_cross_pg_q ? (fetch_pc_q + CORE_XLEN'(2)) : fetch_pc_q)
                            : fetch_next_pc;
  assign fetch_xl_va_c    = (fetch_xl_state_q == FX_IDLE) ? fe_xl_va_req_c
                                                          : fetch_xl_va_q;
  assign fetch_xl_match_c = (fe_xl_va_req_c == fetch_xl_va_q);
  assign fetch_xl_deliv_pending_c = fe_fast_fetch_en_i
                                    ? 1'b0
                                    : (fetch_out_valid || fetch_out_illegal || fetch_out_fault);
  assign fetch_xl_want_c  = fe_fast_fetch_en_i
                            ? (want_imem_req && !fetch_redir_valid && !fe_lbuf_fault_q)
                            : (want_imem_req && fetch_slot_free && !fetch_xl_deliv_pending_c);
`ifdef MOSAIC_CORE_MUTANT_FETCH_XLATE_OFF
  assign fetch_xl_ready_c = 1'b1;
`else
  assign fetch_xl_ready_c = (!fetch_xlate_active_c && (fetch_xl_state_q == FX_IDLE)) ||
                            ( fetch_xlate_active_c &&
                              (((fetch_xl_state_q == FX_READY) && fetch_xl_match_c) ||
                               ((fetch_xl_state_q == FX_IDLE) && itlb_hit_c)));
`endif
  assign fe_xl_ok0_c      = fetch_xl_ready_c;
  always_comb begin
`ifdef MOSAIC_CORE_MUTANT_FETCH_XLATE_OFF
    fetch_xl_pa_c = fe_xl_va_req_c;
`else
    fetch_xl_pa_c = fe_xl_va_req_c;
    if (fetch_xl_state_q == FX_READY) begin
      fetch_xl_pa_c = fetch_xl_pa_q;
    end else if (fetch_xlate_active_c && (fetch_xl_state_q == FX_IDLE) && itlb_hit_c) begin
      fetch_xl_pa_c = itlb_hit_pa;
    end
`endif
  end
  assign fe_pa0_c         = fetch_xl_pa_c;
  assign fetch_xl_go_c    = (fetch_xl_state_q == FX_IDLE) && fetch_xlate_active_c &&
                            !itlb_hit_c && fetch_xl_want_c && itlb_xl_req_ready;
  assign itlb_xl_req_valid = (fetch_xl_state_q == FX_WALK) ||
                             ((fetch_xl_state_q == FX_IDLE) && fetch_xlate_active_c &&
                              !itlb_hit_c && fetch_xl_want_c);
  assign fetch_xl_cancel_c = fetch_redir_valid || !fetch_xlate_active_c ||
                             ((fetch_xl_state_q == FX_WALK) && !fetch_xl_match_c &&
                              !itlb_xl_rsp_valid);
  assign fetch_xl_offer_c = !fe_fast_fetch_en_i && (fetch_xl_state_q == FX_FAULT) &&
                            fetch_xl_match_c && !fetch_xl_deliv_pending_c && !fetch_pmp_deny_c;
  assign fetch_xl_deliver_c = fetch_xl_offer_c && grp_can_accept && !dbuf_purge;
  assign grp_in_xcause = ((fetch_xl_state_q == FX_FAULT) && fetch_xl_match_c)
                         ? fetch_xl_cause_q
                         : mosaic_pkg::EXC_INSN_ACCESS[4:0];

  // ---------------------------------------------------- the fetch permission
  //
  // The physical memory protection check on an instruction access is made
  // *before* the request leaves, so a denied address is never presented to the
  // memory system at all -- the same structural statement the data path makes by
  // refusing in ST_IDLE. It is gated to the cycle in which no request is in
  // flight and none is being answered, because a denied fetch is delivered to
  // the front end as a fault macro rather than as a response, and one delivery
  // per cycle is all the decode buffer has room for. The cost is that a deny is
  // noticed one cycle later than it could be; the alternative is a second
  // delivery port.
  //
  // Instruction address translation exists now (I-046, the fetch side), so the
  // protection check is made on the *translated* physical address
  // (`fetch_xl_pa_c`), exactly as the store-commit PMP check uses the translated
  // address; PMP protects physical addresses. The check is only meaningful once
  // the translation has resolved, so it is gated on `fetch_xl_ready_c`. MPRV
  // still does not apply to fetch ("Instruction address-translation and
  // protection are unaffected by the setting of MPRV"), so the privilege is the
  // current one.
  assign fetch_pmp_deny_c = !fe_fast_fetch_en_i && want_imem_req && fetch_slot_free &&
                            fetch_xl_ready_c &&
                            (fetch_outstanding == {CORE_FETCH_CNT_W{1'b0}}) &&
                            !fetch_rsp_live && !fetch_out_valid && !pmp_fetch_allow;

  // ------------------------------------------------------- the L1 cache path
  logic                     ic_cpu_req_valid;
  logic                     ic_cpu_req_ready;
  mosaic_uop_pkg::mem_req_t ic_cpu_req;
  logic [CORE_REQ_ID_W-1:0] ic_cpu_req_id;
  logic [CORE_EPOCH_W-1:0]  ic_cpu_req_epoch;
  logic                     ic_cpu_rsp_valid;
  logic                     ic_cpu_rsp_ready;
  logic [CORE_REQ_ID_W-1:0] ic_cpu_rsp_id;
  logic [CORE_EPOCH_W-1:0]  ic_cpu_rsp_epoch;
  logic [2:0]               ic_cpu_rsp_len;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                               ic_cpu_rsp_line_valid;
  logic [CORE_CACHE_LINE_BYTES*8-1:0] ic_cpu_rsp_line;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                     icache_flush;
  logic                     icache_flush_done;
  logic                     dcache_flush;
  logic                     dcache_flush_done;
  logic                     dcache_inv_valid;
  logic [63:0]              dcache_inv_addr;

  logic                     dc_cpu_req_valid;
  logic                     dc_cpu_req_ready;
  mosaic_uop_pkg::mem_req_t dc_cpu_req;
  logic                     dc_cpu_rsp_valid;
  logic                     dc_cpu_rsp_ready;
  mosaic_uop_pkg::mem_rsp_t dc_cpu_rsp;
  logic                     dc_mem_req_valid;
  logic                     dc_mem_req_ready;
  mosaic_uop_pkg::mem_req_t dc_mem_req;
  logic [CORE_LSU_PIPE_W-1:0] dc_mem_req_id;
  logic dc_mem_req_cpu, dmem_cpu_owner;
  logic                     dc_mem_rsp_valid;
  logic                     dc_mem_rsp_ready;
  mosaic_uop_pkg::mem_rsp_t dc_mem_rsp;

  assign leg_ic_cpu_req_valid   = !fe_fast_fetch_en_i && want_imem_req && fetch_slot_free &&
                                  fetch_xl_ready_c && !fetch_pmp_deny_c &&
                                  ((fetch_outstanding == {CORE_FETCH_CNT_W{1'b0}}) ||
                                   fetch_rsp_live);
  assign leg_fetch_req_valid_int= leg_ic_cpu_req_valid && ic_cpu_req_ready;
  assign leg_ic_rsp_valid       = !fe_fast_fetch_en_i && ic_cpu_rsp_valid;
  assign ic_cpu_req_valid       = fe_fast_fetch_en_i ? fe_lbuf_ic_req_valid_c : leg_ic_cpu_req_valid;
  assign ic_cpu_req_id          = fe_fast_fetch_en_i ? fe_lbuf_req_id_c       : leg_fetch_req_id;
  assign ic_cpu_req_epoch       = fe_fast_fetch_en_i ? fe_epoch_q             : leg_fetch_req_epoch;
  assign ic_cpu_rsp_ready       = fe_fast_fetch_en_i ? 1'b1                   : leg_fetch_rsp_ready;
  assign fetch_req_valid_int    = leg_fetch_req_valid_int;

  always_comb begin
    if (fe_fast_fetch_en_i) begin
      ic_cpu_req = fe_lbuf_ic_req_c;
    end else begin
      ic_cpu_req        = '0;
      ic_cpu_req.we     = 1'b0;
      ic_cpu_req.addr   = fetch_xl_pa_c;
      ic_cpu_req.size   = mosaic_pkg::SZ_WORD;
      ic_cpu_req.wstrb  = {(CORE_XLEN/8){1'b0}};
      ic_cpu_req.wdata  = {CORE_XLEN{1'b0}};
      ic_cpu_req.amo    = 1'b0;
      ic_cpu_req.amo_op = mosaic_pkg::AMO_ADD;
      ic_cpu_req.aq     = 1'b0;
      ic_cpu_req.rl     = 1'b0;
    end
  end

  // =========================================================================
  // 1c. Wave 6 16-Entry 64B Fetch Line Buffer + Predecoder + 4-Table TAGE/iBTB
  // =========================================================================
`ifdef MOSAIC_FE_MUTANT_IBUF_STALE
  assign fe_lbuf_inv_c = rst || !fe_fast_fetch_en_i || tlb_satp_write || tlb_sfence_valid;
`else
  assign fe_lbuf_inv_c = rst || !fe_fast_fetch_en_i ||
                         icache_flush || (sys_wb_valid && !sys_exc && sys_fence_i_q) ||
                         tlb_satp_write || tlb_sfence_valid ||
                         dcache_inv_valid || ext_write_valid;
`endif

  assign fe_next_arch_ghr_c = (fe_cmt_ctrl_valid_c && fe_rob_is_branch_q[fe_cmt_ctrl_idx_c])
                            ? {fe_arch_ghr_q[62:0], fe_rob_res_taken_q[fe_cmt_ctrl_idx_c]}
                            : fe_arch_ghr_q;

  assign fe_next_arch_phr_c = (fe_cmt_ctrl_valid_c && fe_rob_is_branch_q[fe_cmt_ctrl_idx_c] &&
                               fe_rob_res_taken_q[fe_cmt_ctrl_idx_c])
                            ? {fe_arch_phr_q[14:0], fe_cmt_ctrl_pc_c[2] ^ fe_cmt_ctrl_pc_c[1]}
                            : fe_arch_phr_q;

  assign fe_cmt_is_indir_c = fe_cmt_ctrl_valid_c &&
                             fe_rob_is_jalr_q[fe_cmt_ctrl_idx_c] &&
                             !fe_rob_is_ret_q[fe_cmt_ctrl_idx_c];

  always_comb begin
    logic                  found_misp_v;
    logic [CORE_IDX_W-1:0] idx_v;
    found_misp_v         = 1'b0;
    idx_v                = {CORE_IDX_W{1'b0}};
    fe_early_misp_hold_c = 1'b0;
    fe_early_misp_tgt_c  = {CORE_XLEN{1'b0}};
    if (fe_bpu_en_i && fe_fast_fetch_en_i) begin
      fe_early_misp_hold_c = |fe_rob_misp_q;
      for (int unsigned k = 0; k < CORE_ROB_N; k++) begin
        idx_v = rob_head_index[0] + CORE_IDX_W'(k);
        if (!found_misp_v && fe_rob_misp_q[idx_v] && fe_rob_res_valid_q[idx_v]) begin
          found_misp_v        = 1'b1;
          fe_early_misp_tgt_c = fe_rob_res_target_q[idx_v];
        end
      end
    end
  end

  always_comb begin
    fe_spec_br_valid_c = 1'b0;
    fe_spec_br_taken_c = 1'b0;
    if (fe_fast_fetch_en_i && fe_bpu_en_i && fe_pkt_push_fire_c &&
        !fe_pkt_pmp_c[0] && !fe_pkt_fault_c[0]) begin
      if (fe_pkt_push_is_branch[0]) begin
        fe_spec_br_valid_c = 1'b1;
        fe_spec_br_taken_c = fe_pkt_push_pred_taken[0];
      end else if ((CORE_DECODE_W >= 2) &&
                   (fe_pkt_push_count_c == CORE_GRP_CNT_W'(2)) &&
                   fe_pkt_push_is_branch[FE_L1_DEC_I]) begin
        fe_spec_br_valid_c = 1'b1;
        fe_spec_br_taken_c = fe_pkt_push_pred_taken[FE_L1_DEC_I];
      end
    end
  end

  mosaic_predictor #(
      .XLEN        (CORE_XLEN),
      .BPU_ENTRIES (mosaic_cfg_pkg::MOSAIC_BPU_ENTRIES),
      .BTB_ENTRIES (mosaic_cfg_pkg::MOSAIC_BTB_ENTRIES),
      .RAS_ENTRIES (mosaic_cfg_pkg::MOSAIC_RAS_ENTRIES),
      .ENABLE_TAGE (1'b1)
  ) u_fe_pred (
      .clk               (clk),
      .rst               (rst),
      .q_pc              (fe_pred_q_pc),
      .q_valid           (fe_pred_q_valid),
      .q_is_branch       (fe_pred_q_is_branch),
      .q_is_jump         (fe_pred_q_is_jump),
      .q_is_return       (fe_pred_q_is_return),
      .upd_valid         (fe_cmt_ctrl_valid_c),
      .upd_pc            (fe_cmt_ctrl_pc_c),
      .upd_is_branch     (fe_rob_is_branch_q[fe_cmt_ctrl_idx_c]),
      .upd_is_jump       (fe_rob_is_jal_q[fe_cmt_ctrl_idx_c] || fe_rob_is_jalr_q[fe_cmt_ctrl_idx_c]),
      .upd_is_call       (fe_rob_is_call_q[fe_cmt_ctrl_idx_c]),
      .upd_is_return     (fe_rob_is_ret_q[fe_cmt_ctrl_idx_c]),
      .upd_taken         (fe_rob_res_taken_q[fe_cmt_ctrl_idx_c]),
      .upd_target        (fe_rob_res_target_q[fe_cmt_ctrl_idx_c]),
      .upd_has_link      (1'b1),
      .upd_link_pc       (fe_cmt_ctrl_pc_c + CORE_XLEN'(fe_rob_len_q[fe_cmt_ctrl_idx_c])),
      .ckpt_valid        (1'b0),
      .flush             (1'b0),
      .spec_br_valid_i   (fe_spec_br_valid_c),
      .spec_br_taken_i   (fe_spec_br_taken_c),
      .ghr_recover_i     (fetch_redir_valid || redirect_valid || !fe_bpu_en_i),
      .upd_ghr_i         (12'd0),
      .upd_mispred_i     (fe_cmt_ctrl_misp_c),
      .upd_ghr32_i       (32'd0),
      .use_ghr32_i       (1'b0),
      .upd_ghr64_i       (fe_bpu_en_i
                          ? (fe_cmt_ctrl_valid_c ? fe_rob_ghr_q[fe_cmt_ctrl_idx_c] : fe_next_arch_ghr_c)
                          : 64'd0),
      .use_ghr64_i       (1'b1),
      .upd_phr16_i       (fe_bpu_en_i
                          ? (fe_cmt_ctrl_valid_c ? fe_rob_phr_q[fe_cmt_ctrl_idx_c] : fe_next_arch_phr_c)
                          : 16'd0),
      .q_is_indir_i      (fe_pred_q_is_indir),
      .upd_is_indir_i    (fe_cmt_is_indir_c),
      .pred_taken        (fe_pred_taken_w),
      .pred_target       (fe_pred_target_w),
      .pred_redirect     (),
      .pred_btb_hit      (fe_pred_btb_hit_w),
      .pred_btb_miss     (),
      .pred_ras_valid    (),
      .pred_ras_underflow(),
      .pred_bpu_valid    (fe_pred_bpu_valid_w),
      .ras_overflow      (),
      .ras_underflow     (),
      .o_spec_ghr        (fe_pred_spec_ghr12_unused_w),
      .o_spec_ghr32      (fe_pred_spec_ghr32_unused_w),
      .o_spec_ghr64      (fe_pred_spec_ghr64_w),
      .o_spec_phr16      (fe_pred_spec_phr16_w)
  );

  logic        fe_miss_way_sel_c;
  logic        fe_p_cur_hit_way_c;
  logic        fe_cross_step_start_c;
  logic        fe_just_filled_q;
  logic [63:3] fe_just_filled_pa_q;

  // Probe -> PMP -> Query -> BPU -> Pack acyclic pipeline split
  logic                 fe_p_cur_hit_c, fe_p_lo_rvc_c, fe_p_nxt_hit_c, fe_p_nxt_w0_valid_c, fe_p_l1_rvc_c;
  logic [7:0]           fe_p_cur_wmask_c;
  logic [511:0]         fe_p_cur_data_c;
  logic [5:0]           fe_p_off0_c, fe_p_l1_off_c;
  logic [6:0]           fe_p_l1_off_ext_c;
  logic [2:0]           fe_p_w0_c, fe_p_w0_p1_c, fe_p_l1_w0_c, fe_p_l1_w0_p1_c;
  logic [15:0]          fe_p_lo16_c, fe_p_nxt_lo16_c;
  logic [31:0]          fe_p_l1_raw_c;
  logic [63:0]          fe_p_nxt_pa_c;

  logic                 fe_q_push_valid_c, fe_q_xl_fault_seen_c;
  logic                 fe_q_l0_have_c, fe_q_l0_pmp_c, fe_q_l0_fault_c, fe_q_nxt_pmp_c;
  logic [4:0]           fe_q_l0_xcause_c;
  logic [CORE_XLEN-1:0] fe_q_l0_pc_c;
  logic [31:0]          fe_q_l0_raw_c, fe_q_l1_raw_c;
  /* verilator lint_off UNUSEDSIGNAL */
  fe_predec_t           fe_q_l0_pre_c, fe_q_l1_pre_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                 fe_q_l1_can_try_c;
  logic                 fe_q_is_br_c, fe_q_is_jal_c, fe_q_is_jalr_c, fe_q_is_ret_c, fe_q_is_bwd_c;
  logic [CORE_XLEN-1:0] fe_q_imm_tgt_c, fe_q_link_pc_c;
  logic                 fe_q_miss_want_c;
  logic [63:3]          fe_q_miss_pa_63_3_c;

  always_comb begin : fe_lbuf_probe_comb
    logic         s0_hit, s1_hit;
    logic         n0_hit, n1_hit;
    logic         m0_hit, m1_hit;
    logic [2:0]   cur_set, nxt_set, misp_set;
    logic [54:0]  cur_tag, nxt_tag, misp_tag;
    logic [543:0] cur_data_pad;
    logic [15:0]  l1_lo16;

    fe_p_off0_c  = fe_pa0_c[5:0];
    fe_p_w0_c    = fe_p_off0_c[5:3];
    fe_p_w0_p1_c = fe_p_w0_c + 3'd1;

    cur_set          = fe_pa0_c[8:6];
    cur_tag          = fe_pa0_c[63:9];
    s0_hit           = !fe_lbuf_inv_c && fe_lbuf_valid_q[cur_set][0] && (fe_lbuf_tag_q[cur_set][0] == cur_tag);
    s1_hit           = !fe_lbuf_inv_c && fe_lbuf_valid_q[cur_set][1] && (fe_lbuf_tag_q[cur_set][1] == cur_tag);
    fe_p_cur_hit_c   = s0_hit || s1_hit;
    fe_p_cur_hit_way_c = s1_hit ? 1'b1 : 1'b0;
    fe_p_cur_wmask_c = s0_hit ? fe_lbuf_wmask_q[cur_set][0] : (s1_hit ? fe_lbuf_wmask_q[cur_set][1] : 8'd0);
    fe_p_cur_data_c  = s0_hit ? fe_lbuf_data_q[cur_set][0]  : fe_lbuf_data_q[cur_set][1];
    cur_data_pad     = {32'd0, fe_p_cur_data_c};
    fe_p_lo16_c      = cur_data_pad[{3'b000, fe_p_off0_c} * 8 +: 16];
    fe_p_lo_rvc_c    = (fe_p_lo16_c[1:0] != 2'b11);

    fe_p_nxt_pa_c       = {fe_pa0_c[63:6] + 58'd1, 6'd0};
    nxt_set             = fe_p_nxt_pa_c[8:6];
    nxt_tag             = fe_p_nxt_pa_c[63:9];
    n0_hit              = !fe_lbuf_inv_c && fe_lbuf_valid_q[nxt_set][0] && (fe_lbuf_tag_q[nxt_set][0] == nxt_tag);
    n1_hit              = !fe_lbuf_inv_c && fe_lbuf_valid_q[nxt_set][1] && (fe_lbuf_tag_q[nxt_set][1] == nxt_tag);
    fe_p_nxt_hit_c      = n0_hit || n1_hit;
    fe_p_nxt_w0_valid_c = n0_hit ? fe_lbuf_wmask_q[nxt_set][0][0] : (n1_hit ? fe_lbuf_wmask_q[nxt_set][1][0] : 1'b0);
    fe_p_nxt_lo16_c     = n0_hit ? fe_lbuf_data_q[nxt_set][0][15:0] : fe_lbuf_data_q[nxt_set][1][15:0];

    misp_set            = fe_early_misp_tgt_c[8:6];
    misp_tag            = fe_early_misp_tgt_c[63:9];
    m0_hit              = !fe_lbuf_inv_c && fe_lbuf_valid_q[misp_set][0] &&
                          (fe_lbuf_tag_q[misp_set][0] == misp_tag) &&
                          fe_lbuf_wmask_q[misp_set][0][fe_early_misp_tgt_c[5:3]];
    m1_hit              = !fe_lbuf_inv_c && fe_lbuf_valid_q[misp_set][1] &&
                          (fe_lbuf_tag_q[misp_set][1] == misp_tag) &&
                          fe_lbuf_wmask_q[misp_set][1][fe_early_misp_tgt_c[5:3]];
    fe_early_misp_hit_c = m0_hit || m1_hit;

    fe_l0_hit_c    = fe_p_cur_hit_c && fe_p_cur_wmask_c[fe_p_w0_c];
    fe_l0_is_rvc_c = fe_l0_hit_c && fe_p_lo_rvc_c;

    if (fe_cross_pg_q) begin
      fe_pmp_f1_bytes_c = 4'd2;
    end else if (fe_l0_is_rvc_c || (fe_p_off0_c == 6'd62)) begin
      fe_pmp_f1_bytes_c = 4'd2;
    end else begin
      fe_pmp_f1_bytes_c = 4'd4;
    end

    // Lane 1 PMP probe setup (also reused for cross-64B-line same-page PMP probe)
    fe_p_l1_off_ext_c = {1'b0, fe_p_off0_c} + (fe_p_lo_rvc_c ? 7'd2 : 7'd4);
    fe_p_l1_off_c     = fe_p_l1_off_ext_c[5:0];
    fe_p_l1_w0_c      = fe_p_l1_off_c[5:3];
    fe_p_l1_w0_p1_c   = fe_p_l1_w0_c + 3'd1;
    l1_lo16           = cur_data_pad[{3'b000, fe_p_l1_off_c} * 8 +: 16];
    fe_p_l1_rvc_c     = (l1_lo16[1:0] != 2'b11);
    fe_p_l1_raw_c     = cur_data_pad[{3'b000, fe_p_l1_off_c} * 8 +: 32];
    if (fe_p_l1_rvc_c) begin
      fe_p_l1_raw_c = {16'd0, l1_lo16};
    end

    if (fe_fast_fetch_en_i && !fe_cross_pg_q && (fe_p_off0_c == 6'd62) && !fe_p_lo_rvc_c) begin
      pmp_f2_req_addr_c  = fe_p_nxt_pa_c;
      pmp_f2_req_bytes_c = 4'd2;
    end else begin
      pmp_f2_req_addr_c  = {fe_pa0_c[63:6], fe_p_l1_off_c};
      pmp_f2_req_bytes_c = fe_p_l1_rvc_c ? 4'd2 : 4'd4;
    end
  end

  always_comb begin : fe_lbuf_query_comb
    logic [543:0] cur_data_pad;
    logic        l0_have_bits;
    logic        nxt_pmp_deny;
    logic [31:0] l0_raw;
    logic        l0_is_fault, l0_is_pmp;
    logic [4:0]  l0_xcause;
    logic [CORE_XLEN-1:0] l0_pc;
    fe_predec_t  l0_pre, l1_pre;
    logic        l1_can_try;
    logic        fe_active;

    cur_data_pad          = {32'd0, fe_p_cur_data_c};
    fe_q_push_valid_c     = 1'b0;
    fe_q_xl_fault_seen_c  = 1'b0;
    fe_q_miss_want_c      = 1'b0;
    fe_q_miss_pa_63_3_c   = fe_pa0_c[63:3];
    fe_cross_step_start_c = 1'b0;

    // Evaluate Lane 0 ready/fault status
    l0_pc        = fe_cross_pg_q ? fe_cross_pc0_q : fetch_pc_q;
    l0_have_bits = 1'b0;
    nxt_pmp_deny = 1'b0;
    l0_raw       = 32'd0;
    l0_is_fault  = 1'b0;
    l0_is_pmp    = 1'b0;
    l0_xcause    = mosaic_pkg::EXC_INSN_ACCESS[4:0];
    fe_active    = fe_fast_fetch_en_i && want_imem_req && !fetch_redir_valid &&
                   !fe_lbuf_inv_c && !fe_early_misp_hold_c;

    if (fe_active) begin
      if ((fetch_xl_state_q == FX_FAULT) && fetch_xl_match_c) begin
        l0_is_pmp            = 1'b1;
        l0_xcause            = fetch_xl_cause_q;
        fe_q_push_valid_c    = 1'b1;
        fe_q_xl_fault_seen_c = 1'b1;
      end else if (fe_lbuf_fault_q && (fe_lbuf_fault_pc_q == fetch_pc_q)) begin
        l0_is_fault       = 1'b1;
        fe_q_push_valid_c = 1'b1;
      end else if (fe_xl_ok0_c) begin
        if (!pmp_fetch_allow) begin
          l0_is_pmp         = 1'b1;
          fe_q_push_valid_c = 1'b1;
        end else if (fe_cross_pg_q) begin
          if (fe_p_cur_hit_c && fe_p_cur_wmask_c[0]) begin
            l0_have_bits = 1'b1;
            l0_raw       = {fe_p_cur_data_c[15:0], fe_cross_lo16_q};
          end else begin
            fe_q_miss_want_c    = 1'b1;
            fe_q_miss_pa_63_3_c = fe_pa0_c[63:3];
          end
        end else if (!(fe_p_cur_hit_c && fe_p_cur_wmask_c[fe_p_w0_c])) begin
          fe_q_miss_want_c    = 1'b1;
          fe_q_miss_pa_63_3_c = fe_pa0_c[63:3];
        end else if (fe_p_lo_rvc_c) begin
          l0_have_bits = 1'b1;
          l0_raw       = {16'd0, fe_p_lo16_c};
        end else if (fe_p_off0_c < 6'd62) begin
          if ((fe_p_off0_c[2:0] != 3'd6) || fe_p_cur_wmask_c[fe_p_w0_p1_c]) begin
            l0_have_bits = 1'b1;
            l0_raw       = cur_data_pad[{3'b000, fe_p_off0_c} * 8 +: 32];
          end else begin
            fe_q_miss_want_c    = 1'b1;
            fe_q_miss_pa_63_3_c = {fe_pa0_c[63:6], fe_p_w0_p1_c};
          end
        end else begin
          // off0 == 62 and 32-bit instruction spanning 64B cache-line boundary
          if (fetch_pc_q[11:0] >= 12'hFFE) begin
            fe_cross_step_start_c = 1'b1;
          end else if (!pmp_f2_allow) begin
            nxt_pmp_deny      = 1'b1;
            l0_is_pmp         = 1'b1;
            fe_q_push_valid_c = 1'b1;
          end else if (fe_p_nxt_hit_c && fe_p_nxt_w0_valid_c) begin
            l0_have_bits = 1'b1;
            l0_raw       = {fe_p_nxt_lo16_c, fe_p_cur_data_c[511:496]};
          end else begin
            fe_q_miss_want_c    = 1'b1;
            fe_q_miss_pa_63_3_c = fe_p_nxt_pa_c[63:3];
          end
        end
      end
    end

    if (l0_have_bits) begin
      fe_q_push_valid_c = 1'b1;
    end

    l0_pre = fe_predec(l0_pc, l0_raw);
    l1_can_try = fe_active && l0_have_bits && !fe_cross_pg_q && !l0_is_pmp && !l0_is_fault &&
                 (CORE_DECODE_W >= 2) && (fe_p_l1_off_ext_c < 7'd64) &&
                 fe_p_cur_hit_c && fe_p_cur_wmask_c[fe_p_l1_w0_c] &&
                 (fe_p_l1_rvc_c || (({1'b0, fe_p_l1_off_c} + 7'd4 <= 7'd64) &&
                                    ((fe_p_l1_off_c[2:0] != 3'd6) || fe_p_cur_wmask_c[fe_p_l1_w0_p1_c]))) &&
                 pmp_f2_allow;
    l1_pre = fe_predec(fetch_pc_q + CORE_XLEN'(l0_pre.len), fe_p_l1_raw_c);

    // Query predictor cleanly on first ctrl instruction in bundle
    fe_pred_q_valid     = 1'b0;
    fe_pred_q_pc        = l0_pc;
    fe_pred_q_is_branch = 1'b0;
    fe_pred_q_is_jump   = 1'b0;
    fe_pred_q_is_return = 1'b0;
    fe_pred_q_is_indir  = 1'b0;
    fe_q_is_br_c        = 1'b0;
    fe_q_is_jal_c       = 1'b0;
    fe_q_is_jalr_c      = 1'b0;
    fe_q_is_ret_c       = 1'b0;
    fe_q_is_bwd_c       = 1'b0;
    fe_q_imm_tgt_c      = {CORE_XLEN{1'b0}};
    fe_q_link_pc_c      = {CORE_XLEN{1'b0}};
    if (fe_bpu_en_i && fe_fast_fetch_en_i && l0_have_bits && l0_pre.is_ctrl) begin
      fe_pred_q_valid     = 1'b1;
      fe_pred_q_pc        = l0_pc;
      fe_pred_q_is_branch = l0_pre.is_branch;
      fe_pred_q_is_jump   = l0_pre.is_jal || l0_pre.is_jalr;
      fe_pred_q_is_return = l0_pre.is_return;
      fe_pred_q_is_indir  = l0_pre.is_jalr && !l0_pre.is_return;
      fe_q_is_br_c        = l0_pre.is_branch;
      fe_q_is_jal_c       = l0_pre.is_jal;
      fe_q_is_jalr_c      = l0_pre.is_jalr;
      fe_q_is_ret_c       = l0_pre.is_return;
      fe_q_is_bwd_c       = l0_pre.is_bwd;
      fe_q_imm_tgt_c      = l0_pre.imm_target;
      fe_q_link_pc_c      = l0_pre.link_pc;
    end else if (fe_bpu_en_i && fe_fast_fetch_en_i && l1_can_try && !l0_pre.is_ctrl && l1_pre.is_ctrl) begin
      fe_pred_q_valid     = 1'b1;
      fe_pred_q_pc        = fetch_pc_q + CORE_XLEN'(l0_pre.len);
      fe_pred_q_is_branch = l1_pre.is_branch;
      fe_pred_q_is_jump   = l1_pre.is_jal || l1_pre.is_jalr;
      fe_pred_q_is_return = l1_pre.is_return;
      fe_pred_q_is_indir  = l1_pre.is_jalr && !l1_pre.is_return;
      fe_q_is_br_c        = l1_pre.is_branch;
      fe_q_is_jal_c       = l1_pre.is_jal;
      fe_q_is_jalr_c      = l1_pre.is_jalr;
      fe_q_is_ret_c       = l1_pre.is_return;
      fe_q_is_bwd_c       = l1_pre.is_bwd;
      fe_q_imm_tgt_c      = l1_pre.imm_target;
      fe_q_link_pc_c      = l1_pre.link_pc;
    end

    fe_q_l0_have_c    = l0_have_bits;
    fe_q_l0_pmp_c     = l0_is_pmp;
    fe_q_l0_fault_c   = l0_is_fault;
    fe_q_nxt_pmp_c    = nxt_pmp_deny;
    fe_q_l0_xcause_c  = l0_xcause;
    fe_q_l0_pc_c      = l0_pc;
    fe_q_l0_raw_c     = l0_raw;
    fe_q_l1_raw_c     = fe_p_l1_raw_c;
    fe_q_l0_pre_c     = l0_pre;
    fe_q_l1_pre_c     = l1_pre;
    fe_q_l1_can_try_c = l1_can_try;
  end

  assign fe_xl_fault_consume_c = fe_q_xl_fault_seen_c && dbuf_room && !dbuf_hold && !dbuf_purge;

  always_comb begin : fe_lbuf_pack_comb
    logic        q_pred_taken;
    logic [CORE_XLEN-1:0] q_pred_target;
    logic        l0_pred_t, l1_pred_t, l1_ready;
    logic [CORE_XLEN-1:0] l0_pred_tgt, l1_pred_tgt;

    fe_pkt_push_valid_c   = fe_q_push_valid_c;
    fe_pkt_push_count_c   = CORE_GRP_CNT_W'(1);
    fe_pkt_lbuf_hit_c     = 1'b0;
    fe_pkt_miss_req_c     = 1'b0;
    fe_pkt_illegal_c      = '0;
    fe_pkt_fault_c        = '0;
    fe_pkt_pmp_c          = '0;
    fe_pkt_next_pc_c      = fetch_pc_q + CORE_XLEN'(4);
    for (int i = 0; i < CORE_DECODE_W; i++) begin
      fe_pkt_pc_c[i]             = {CORE_XLEN{1'b0}};
      fe_pkt_bits_c[i]           = 32'd0;
      fe_pkt_len_c[i]            = 3'd4;
      fe_pkt_xcause_c[i]         = mosaic_pkg::EXC_INSN_ACCESS[4:0];
      fe_pkt_push_pred_taken[i]  = 1'b0;
      fe_pkt_push_pred_target[i] = {CORE_XLEN{1'b0}};
      fe_pkt_push_is_ctrl[i]     = 1'b0;
      fe_pkt_push_is_branch[i]   = 1'b0;
      fe_pkt_push_is_jal[i]      = 1'b0;
      fe_pkt_push_is_jalr[i]     = 1'b0;
      fe_pkt_push_is_call[i]     = 1'b0;
      fe_pkt_push_is_ret[i]      = 1'b0;
      fe_pkt_push_ras_pop[i]     = 1'b0;
      fe_pkt_push_ras_push[i]    = 1'b0;
      fe_pkt_push_link_pc[i]     = {CORE_XLEN{1'b0}};
    end

    fe_lbuf_ic_req_valid_c = 1'b0;
    fe_lbuf_ic_req_c       = '0;
    fe_lbuf_ic_req_c.size  = mosaic_pkg::SZ_DBL;
    fe_lbuf_req_id_c       = fe_lbuf_req_id_q;
    fe_miss_way_sel_c      = 1'b0;

    q_pred_taken  = 1'b0;
    q_pred_target = fe_q_link_pc_c;
    if (fe_pred_q_valid) begin
      if (fe_q_is_jal_c) begin
        q_pred_taken  = 1'b1;
        q_pred_target = fe_q_imm_tgt_c;
      end else if (fe_q_is_br_c) begin
        q_pred_taken  = fe_pred_bpu_valid_w ? fe_pred_taken_w : fe_q_is_bwd_c;
        q_pred_target = q_pred_taken ? fe_q_imm_tgt_c : fe_q_link_pc_c;
      end else if (fe_q_is_jalr_c) begin
        if (fe_q_is_ret_c && (fe_sras_sp_q != 5'd0)) begin
          q_pred_taken  = 1'b1;
          q_pred_target = fe_sras_mem_q[fe_sras_sp_q[3:0] - 4'd1];
        end else if (fe_pred_btb_hit_w) begin
          q_pred_taken  = 1'b1;
          q_pred_target = fe_pred_target_w;
        end else begin
          q_pred_taken  = 1'b0;
          q_pred_target = fe_q_link_pc_c;
        end
      end
    end

    l0_pred_t   = fe_q_l0_pre_c.is_ctrl ? q_pred_taken  : 1'b0;
    l0_pred_tgt = fe_q_l0_pre_c.is_ctrl ? q_pred_target : fe_q_l0_pre_c.link_pc;

    l1_ready    = fe_q_l1_can_try_c && !(fe_q_l0_pre_c.is_ctrl && (l0_pred_t || fe_q_l1_pre_c.is_ctrl));
    l1_pred_t   = fe_q_l1_pre_c.is_ctrl ? q_pred_taken  : 1'b0;
    l1_pred_tgt = fe_q_l1_pre_c.is_ctrl ? q_pred_target : fe_q_l1_pre_c.link_pc;

    // Populate Packetizer outputs
    fe_pkt_pc_c[0]             = fe_q_l0_pc_c;
    fe_pkt_bits_c[0]           = (fe_q_l0_pmp_c || fe_q_l0_fault_c) ? 32'd0 : fe_q_l0_raw_c;
    fe_pkt_len_c[0]            = (fe_q_l0_pmp_c || fe_q_l0_fault_c) ? 3'd4  : fe_q_l0_pre_c.len;
    fe_pkt_pmp_c[0]            = fe_q_l0_pmp_c;
    fe_pkt_fault_c[0]          = fe_q_l0_fault_c;
    fe_pkt_xcause_c[0]         = fe_q_l0_xcause_c;
    fe_pkt_push_is_ctrl[0]     = fe_q_l0_have_c && fe_q_l0_pre_c.is_ctrl;
    fe_pkt_push_is_branch[0]   = fe_q_l0_have_c && fe_q_l0_pre_c.is_branch;
    fe_pkt_push_is_jal[0]      = fe_q_l0_have_c && fe_q_l0_pre_c.is_jal;
    fe_pkt_push_is_jalr[0]     = fe_q_l0_have_c && fe_q_l0_pre_c.is_jalr;
    fe_pkt_push_is_call[0]     = fe_q_l0_have_c && fe_q_l0_pre_c.is_call;
    fe_pkt_push_is_ret[0]      = fe_q_l0_have_c && fe_q_l0_pre_c.is_return;
    fe_pkt_push_ras_pop[0]     = fe_q_l0_have_c && fe_q_l0_pre_c.is_return && fe_bpu_en_i;
    fe_pkt_push_ras_push[0]    = fe_q_l0_have_c && fe_q_l0_pre_c.is_call && fe_bpu_en_i;
    fe_pkt_push_link_pc[0]     = fe_q_l0_pre_c.link_pc;
    fe_pkt_push_pred_taken[0]  = l0_pred_t;
    fe_pkt_push_pred_target[0] = l0_pred_tgt;

    if ((CORE_DECODE_W >= 2) && l1_ready) begin
      fe_pkt_push_count_c                  = CORE_GRP_CNT_W'(2);
      fe_pkt_pc_c[FE_L1_DEC_I]             = fetch_pc_q + CORE_XLEN'(fe_q_l0_pre_c.len);
      fe_pkt_bits_c[FE_L1_DEC_I]           = fe_q_l1_raw_c;
      fe_pkt_len_c[FE_L1_DEC_I]            = fe_q_l1_pre_c.len;
      fe_pkt_pmp_c[FE_L1_DEC_I]            = 1'b0;
      fe_pkt_fault_c[FE_L1_DEC_I]          = 1'b0;
      fe_pkt_xcause_c[FE_L1_DEC_I]         = mosaic_pkg::EXC_INSN_ACCESS[4:0];
      fe_pkt_push_is_ctrl[FE_L1_DEC_I]     = fe_q_l1_pre_c.is_ctrl;
      fe_pkt_push_is_branch[FE_L1_DEC_I]   = fe_q_l1_pre_c.is_branch;
      fe_pkt_push_is_jal[FE_L1_DEC_I]      = fe_q_l1_pre_c.is_jal;
      fe_pkt_push_is_jalr[FE_L1_DEC_I]     = fe_q_l1_pre_c.is_jalr;
      fe_pkt_push_is_call[FE_L1_DEC_I]     = fe_q_l1_pre_c.is_call;
      fe_pkt_push_is_ret[FE_L1_DEC_I]      = fe_q_l1_pre_c.is_return;
      fe_pkt_push_ras_pop[FE_L1_DEC_I]     = fe_q_l1_pre_c.is_return && fe_bpu_en_i;
      fe_pkt_push_ras_push[FE_L1_DEC_I]    = fe_q_l1_pre_c.is_call && fe_bpu_en_i;
      fe_pkt_push_link_pc[FE_L1_DEC_I]     = fe_q_l1_pre_c.link_pc;
      fe_pkt_push_pred_taken[FE_L1_DEC_I]  = l1_pred_t;
      fe_pkt_push_pred_target[FE_L1_DEC_I] = l1_pred_tgt;
    end

    if (fe_q_l0_pmp_c || fe_q_l0_fault_c || fe_q_nxt_pmp_c) begin
      fe_pkt_next_pc_c = fe_q_l0_pc_c + CORE_XLEN'(4);
    end else if ((CORE_DECODE_W >= 2) && l1_ready) begin
      fe_pkt_next_pc_c = (fe_q_l1_pre_c.is_ctrl && l1_pred_t) ? l1_pred_tgt : fe_q_l1_pre_c.link_pc;
    end else if (fe_q_l0_have_c) begin
      fe_pkt_next_pc_c = (fe_q_l0_pre_c.is_ctrl && l0_pred_t) ? l0_pred_tgt : fe_q_l0_pre_c.link_pc;
    end

    fe_pkt_lbuf_hit_c = fe_q_l0_have_c && !(fe_just_filled_q && (fe_just_filled_pa_q == fe_pa0_c[63:3]));

    fe_early_misp_pf_want_c  = fe_early_misp_hold_c && !fe_q_miss_want_c && !fe_lbuf_req_q &&
                               cache_en_i && want_imem_req &&
                               !fetch_redir_valid && !fe_lbuf_inv_c &&
                               !fe_lbuf_pmp_any_en_c && !xlate_active_c &&
                               !fe_early_misp_hit_c &&
                               mosaic_cfg_pkg::mosaic_pa_cacheable(fe_early_misp_tgt_c);

    fe_lbuf_lookahead_want_c = !fe_q_miss_want_c && !fe_early_misp_pf_want_c && !fe_lbuf_req_q &&
                               fe_fast_fetch_en_i && want_imem_req && !fe_early_misp_hold_c &&
                               !fetch_redir_valid && !fe_lbuf_inv_c &&
                               fe_xl_ok0_c && pmp_fetch_allow &&
                               fe_p_cur_hit_c && !fe_cross_pg_q &&
                               !fe_lbuf_pmp_any_en_c &&
                               !(fe_lbuf_fault_q && (fe_lbuf_fault_pc_q == fetch_pc_q)) &&
                               (fe_pa0_c[5:3] < 3'd7) &&
                               !fe_p_cur_wmask_c[fe_pa0_c[5:3] + 3'd1];

    fe_lbuf_nxt_pf_want_c    = !fe_q_miss_want_c && !fe_early_misp_pf_want_c &&
                               !fe_lbuf_lookahead_want_c && !fe_lbuf_req_q &&
                               fe_fast_fetch_en_i && cache_en_i && want_imem_req &&
                               !fe_early_misp_hold_c &&
                               !fetch_redir_valid && !fe_lbuf_inv_c &&
                               fe_xl_ok0_c && pmp_fetch_allow &&
                               fe_p_cur_hit_c && !fe_cross_pg_q &&
                               !fe_lbuf_pmp_any_en_c && !xlate_active_c &&
                               !(fe_lbuf_fault_q && (fe_lbuf_fault_pc_q == fetch_pc_q)) &&
                               (fe_pa0_c[11:6] != 6'h3F) &&
                               !fe_p_nxt_hit_c &&
                               (fe_p_off0_c >= 6'd32) &&
                               mosaic_cfg_pkg::mosaic_pa_cacheable(fe_p_nxt_pa_c) &&
                               !(fe_q_push_valid_c &&
                                 (fe_pkt_next_pc_c[63:6] != fe_pa0_c[63:6]) &&
                                 (fe_pkt_next_pc_c[63:6] != fe_p_nxt_pa_c[63:6]));

    fe_lbuf_req_target_pa_c  = fe_early_misp_pf_want_c ? fe_early_misp_tgt_c[63:3]
                             : fe_lbuf_lookahead_want_c ? {fe_pa0_c[63:6], fe_pa0_c[5:3] + 3'd1}
                             : fe_lbuf_nxt_pf_want_c ? fe_p_nxt_pa_c[63:3]
                             : fe_q_miss_pa_63_3_c;

    // Miss / lookahead / prefill way selection within indexed set
    begin
      logic [2:0]  tset_v;
      logic [54:0] ttag_v;
      tset_v = fe_lbuf_req_target_pa_c[8:6];
      ttag_v = fe_lbuf_req_target_pa_c[63:9];
      if (fe_lbuf_valid_q[tset_v][0] && (fe_lbuf_tag_q[tset_v][0] == ttag_v)) begin
        fe_miss_way_sel_c = 1'b0;
      end else if (fe_lbuf_valid_q[tset_v][1] && (fe_lbuf_tag_q[tset_v][1] == ttag_v)) begin
        fe_miss_way_sel_c = 1'b1;
      end else if (!fe_lbuf_valid_q[tset_v][0]) begin
        fe_miss_way_sel_c = 1'b0;
      end else if (!fe_lbuf_valid_q[tset_v][1]) begin
        fe_miss_way_sel_c = 1'b1;
      end else if ((fe_pa0_c[8:6] == tset_v) &&
                   fe_lbuf_valid_q[tset_v][0] &&
                   (fe_lbuf_tag_q[tset_v][0] == fe_pa0_c[63:9])) begin
        fe_miss_way_sel_c = 1'b1;
      end else if ((fe_pa0_c[8:6] == tset_v) &&
                   fe_lbuf_valid_q[tset_v][1] &&
                   (fe_lbuf_tag_q[tset_v][1] == fe_pa0_c[63:9])) begin
        fe_miss_way_sel_c = 1'b0;
      end else begin
        fe_miss_way_sel_c = fe_lbuf_repl_q[tset_v];
      end
    end

    if ((fe_q_miss_want_c || fe_early_misp_pf_want_c ||
         fe_lbuf_lookahead_want_c || fe_lbuf_nxt_pf_want_c) && !fe_lbuf_req_q) begin
      fe_lbuf_ic_req_valid_c = 1'b1;
      fe_lbuf_ic_req_c.addr  = {fe_lbuf_req_target_pa_c, 3'b000};
      fe_lbuf_ic_req_c.size  = mosaic_pkg::SZ_DBL;
      fe_pkt_miss_req_c      = fe_q_miss_want_c;
    end
  end

  assign fe_lbuf_pmp_any_en_c = (o_pmp_cfg != {mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_CFG_W{1'b0}});
  assign fe_pkt_push_fire_c = fe_fast_fetch_en_i && fe_pkt_push_valid_c &&
                              dbuf_room && !dbuf_hold && !dbuf_purge;

  always_ff @(posedge clk) begin
    if (rst) begin
      fetch_xl_state_q <= FX_IDLE;
      fetch_xl_va_q    <= {CORE_XLEN{1'b0}};
      fetch_xl_pa_q    <= {CORE_XLEN{1'b0}};
      fetch_xl_cause_q <= mosaic_pkg::EXC_INSN_ACCESS[4:0];
      fetch_xl_htval_q <= 64'd0;
      fetch_xl_htinst_q <= 64'd0;
    end else if (fetch_redir_valid || !fetch_xlate_active_c) begin
      fetch_xl_state_q <= FX_IDLE;
    end else begin
      unique case (fetch_xl_state_q)
        FX_IDLE: begin
          if (fetch_xl_go_c) begin
            fetch_xl_va_q    <= fe_xl_va_req_c;
            fetch_xl_state_q <= FX_WALK;
          end
        end
        FX_WALK: begin
          if (itlb_xl_rsp_valid) begin
            if (itlb_xl_fault) begin
              fetch_xl_cause_q <= itlb_xl_cause + (itlb_xl_guest ? 5'd8 : 5'd0);
              fetch_xl_htval_q <= itlb_xl_guest ? itlb_xl_htval : 64'd0;
              fetch_xl_htinst_q <= itlb_xl_guest ? itlb_xl_htinst : 64'd0;
              fetch_xl_state_q <= FX_FAULT;
            end else begin
              fetch_xl_pa_q    <= itlb_xl_pa;
              fetch_xl_state_q <= FX_READY;
            end
          end else if (!fetch_xl_match_c) begin
            fetch_xl_state_q <= FX_IDLE;
          end
        end
        FX_READY: begin
          if ((ic_cpu_req_valid && ic_cpu_req_ready) || fe_pkt_push_fire_c || fe_cross_step_start_c) begin
            fetch_xl_state_q <= FX_IDLE;
          end else if (!fetch_xl_match_c || fetch_pmp_deny_c) begin
            fetch_xl_state_q <= FX_IDLE;
          end
        end
        FX_FAULT: begin
          if (fe_fast_fetch_en_i ? fe_xl_fault_consume_c : fetch_xl_deliver_c) begin
            fetch_xl_state_q <= FX_IDLE;
          end
        end
        default: fetch_xl_state_q <= FX_IDLE;
      endcase
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      fetch_pc_q <= RESET_PC;
    end else if (fetch_redir_valid) begin
`ifdef MOSAIC_CORE_MUTANT_REDIRECT_NEXT
      fetch_pc_q <= redirect_pc + CORE_XLEN'(4);
`else
      fetch_pc_q <= redirect_pc;
`endif
    end else if (fe_fast_fetch_en_i) begin
      if (fe_pkt_push_fire_c) begin
        fetch_pc_q <= fe_pkt_next_pc_c;
      end
    end else if (fetch_pmp_deny_c || fetch_xl_deliver_c) begin
      fetch_pc_q <= fetch_pc_q + CORE_XLEN'(4);
    end else if (fetch_rsp_live) begin
`ifdef MOSAIC_CORE_MUTANT_FETCH_PC_PLUS4
      fetch_pc_q <= fetch_pc_q + CORE_XLEN'(4);
`else
      fetch_pc_q <= fetch_pc_q + CORE_XLEN'(fetch_rsp_len);
`endif
    end
  end

  // Line buffer + request + cross-page state machine
  always_ff @(posedge clk) begin
    if (rst) begin
      for (int s = 0; s < FE_LBUF_SETS; s++) begin
        fe_lbuf_valid_q[s]    <= {FE_LBUF_WAYS{1'b0}};
        fe_lbuf_repl_q[s]     <= 1'b0;
        for (int w = 0; w < FE_LBUF_WAYS; w++) begin
          fe_lbuf_tag_q[s][w]   <= 55'd0;
          fe_lbuf_wmask_q[s][w] <= 8'd0;
          fe_lbuf_data_q[s][w]  <= 512'd0;
        end
      end
      fe_epoch_q          <= {CORE_EPOCH_W{1'b0}};
      fe_lbuf_req_q       <= 1'b0;
      fe_lbuf_req_way_q   <= 1'b0;
      fe_lbuf_req_set_q   <= 3'd0;
      fe_lbuf_req_beat_q  <= 3'd0;
      fe_lbuf_req_pa_q    <= 61'd0;
      fe_lbuf_req_epoch_q <= {CORE_EPOCH_W{1'b0}};
      fe_lbuf_req_id_q    <= {CORE_REQ_ID_W{1'b0}};
      fe_lbuf_req_stale_q <= 1'b0;
      fe_lbuf_req_is_lookahead_q <= 1'b0;
      fe_lbuf_fault_q     <= 1'b0;
      fe_lbuf_fault_pc_q  <= {CORE_XLEN{1'b0}};
      fe_cross_pg_q       <= 1'b0;
      fe_cross_lo16_q     <= 16'd0;
      fe_cross_pc0_q      <= {CORE_XLEN{1'b0}};
      fe_just_filled_q    <= 1'b0;
      fe_just_filled_pa_q <= 61'd0;
    end else begin
      fe_just_filled_q <= 1'b0;
      if (fe_lbuf_inv_c) begin
        for (int s = 0; s < FE_LBUF_SETS; s++) begin
          fe_lbuf_valid_q[s]    <= {FE_LBUF_WAYS{1'b0}};
          fe_lbuf_wmask_q[s][0] <= 8'd0;
          fe_lbuf_wmask_q[s][1] <= 8'd0;
        end
        if (fe_lbuf_req_q) fe_lbuf_req_stale_q <= 1'b1;
      end
      if (fetch_redir_valid || !fe_fast_fetch_en_i) begin
        fe_epoch_q      <= fe_epoch_q + CORE_EPOCH_W'(1);
        fe_lbuf_fault_q <= 1'b0;
        fe_cross_pg_q   <= 1'b0;
        if (fe_lbuf_req_q) fe_lbuf_req_stale_q <= 1'b1;
      end else begin
        if (fe_cross_step_start_c && !fe_cross_pg_q) begin
          logic [15:0] sp_lo16;
          sp_lo16 = fe_lbuf_data_q[fe_pa0_c[8:6]][fe_p_cur_hit_way_c][511:496];
          fe_cross_pg_q     <= 1'b1;
          fe_cross_lo16_q   <= sp_lo16;
          fe_cross_pc0_q    <= fetch_pc_q;
        end else if (fe_pkt_push_fire_c) begin
          fe_cross_pg_q   <= 1'b0;
          fe_lbuf_fault_q <= 1'b0;
          if (fe_p_cur_hit_c) begin
            fe_lbuf_repl_q[fe_pa0_c[8:6]] <= ~fe_p_cur_hit_way_c;
          end
        end
      end

      if (fe_fast_fetch_en_i && ic_cpu_rsp_valid) begin
        fe_lbuf_req_q <= 1'b0;
        if (!fe_lbuf_inv_c && !fetch_redir_valid && !fe_lbuf_req_stale_q &&
            (ic_cpu_rsp_epoch == fe_epoch_q) && (ic_cpu_rsp_epoch == fe_lbuf_req_epoch_q)) begin
          if (ic_cpu_rsp.fault) begin
            if (!fe_lbuf_req_is_lookahead_q) begin
              fe_lbuf_fault_q    <= 1'b1;
              fe_lbuf_fault_pc_q <= fetch_pc_q;
            end
          end else begin
            logic same_pa_v;
            same_pa_v = fe_lbuf_valid_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] &&
                        (fe_lbuf_tag_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] == fe_lbuf_req_pa_q[63:9]);
            fe_lbuf_valid_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] <= 1'b1;
            fe_lbuf_tag_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q]   <= fe_lbuf_req_pa_q[63:9];
            if (ic_cpu_rsp_line_valid && !fe_lbuf_pmp_any_en_c) begin
              if (CORE_CACHE_LINE_BYTES == 64) begin
                fe_lbuf_wmask_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] <= 8'hFF;
                fe_lbuf_data_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q]  <= 512'(ic_cpu_rsp_line);
              end else begin
                fe_lbuf_wmask_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] <=
                    (same_pa_v ? fe_lbuf_wmask_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] : 8'd0) |
                    (fe_lbuf_req_pa_q[5] ? 8'hF0 : 8'h0F);
                if (fe_lbuf_req_pa_q[5]) begin
                  fe_lbuf_data_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q][511:256] <= 256'(ic_cpu_rsp_line);
                end else begin
                  fe_lbuf_data_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q][255:0] <= 256'(ic_cpu_rsp_line);
                end
              end
            end else begin
              fe_lbuf_wmask_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] <=
                  (same_pa_v ? fe_lbuf_wmask_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q] : 8'd0) |
                  (8'd1 << fe_lbuf_req_beat_q);
              fe_lbuf_data_q[fe_lbuf_req_set_q][fe_lbuf_req_way_q][fe_lbuf_req_beat_q*64 +: 64] <=
                  ic_cpu_rsp.rdata;
            end
            fe_just_filled_q    <= !fe_lbuf_req_is_lookahead_q;
            fe_just_filled_pa_q <= fe_lbuf_req_pa_q;
          end
        end
      end

      if (fe_fast_fetch_en_i && fe_lbuf_ic_req_valid_c && ic_cpu_req_ready) begin
        logic [2:0] req_set_v;
        req_set_v           = fe_lbuf_req_target_pa_c[8:6];
        fe_lbuf_req_q       <= 1'b1;
        fe_lbuf_req_way_q   <= fe_miss_way_sel_c;
        fe_lbuf_req_set_q   <= req_set_v;
        fe_lbuf_req_beat_q  <= fe_lbuf_req_target_pa_c[5:3];
        fe_lbuf_req_pa_q    <= fe_lbuf_req_target_pa_c;
        fe_lbuf_req_epoch_q <= fe_epoch_q;
        fe_lbuf_req_id_q    <= fe_lbuf_req_id_q + CORE_REQ_ID_W'(1);
        fe_lbuf_req_stale_q <= 1'b0;
        fe_lbuf_req_is_lookahead_q <= fe_early_misp_pf_want_c ||
                                      fe_lbuf_lookahead_want_c ||
                                      fe_lbuf_nxt_pf_want_c;
        if (!(fe_lbuf_valid_q[req_set_v][fe_miss_way_sel_c] &&
              (fe_lbuf_tag_q[req_set_v][fe_miss_way_sel_c] == fe_lbuf_req_target_pa_c[63:9]))) begin
          fe_lbuf_repl_q[req_set_v] <= ~fe_miss_way_sel_c;
        end
      end
    end
  end

  mosaic_fetch u_fetch (
      .clk                (clk),
      .rst                (rst),
      .req_valid          (fetch_req_valid_int),
      .req_pc             (fetch_next_pc),
      .req_ready          (fetch_slot_free),
      .req_id             (leg_fetch_req_id),
      .req_epoch          (leg_fetch_req_epoch),
      .rsp_valid          (leg_ic_rsp_valid),
      .rsp_ready          (leg_fetch_rsp_ready),
      .rsp_squashed       (),
      .rsp_id             (ic_cpu_rsp_id),
      .rsp_epoch          (ic_cpu_rsp_epoch),
      .rsp_data           (ic_cpu_rsp.rdata[31:0]),
      .rsp_len            (ic_cpu_rsp_len),
      .rsp_fault          (ic_cpu_rsp.fault),
      .redirect_valid     (fetch_redir_valid && !fe_fast_fetch_en_i),
      .redirect_pc        (redirect_pc),
      .pred_valid         (1'b0),
      .pred_pc            ({CORE_XLEN{1'b0}}),
      .pred_is_branch     (1'b0),
      .pred_is_jump       (1'b0),
      .pred_is_return     (1'b0),
      .upd_valid          (1'b0),
      .upd_pc             ({CORE_XLEN{1'b0}}),
      .upd_is_branch      (1'b0),
      .upd_is_jump        (1'b0),
      .upd_is_call        (1'b0),
      .upd_is_return      (1'b0),
      .upd_is_taken       (1'b0),
      .upd_target         ({CORE_XLEN{1'b0}}),
      .ckpt_valid         (1'b0),
      .flush              (fetch_redir_valid),
      // The predictor offers no next PC here (`pred_valid` is tied low), so the
      // advisory pair is left unconnected rather than carried as a dead net.
      .pred_next_valid    (),
      .pred_next_pc       (),
      .pred_squashed      (),
      .pred_taken         (),
      .pred_btb_hit       (),
      .pred_btb_miss      (),
      .pred_ras_valid     (),
      .pred_ras_underflow (),
      .ras_overflow       (),
      .ras_underflow      (),
      .out_valid          (fetch_out_valid),
      .out_ready          (fetch_out_ready),
      .out_pc             (fetch_out_pc),
      .out_bits           (fetch_deliv_bits),
      .out_len            (fetch_out_len),
      .out_illegal        (fetch_out_illegal),
      .out_fault          (fetch_out_fault),
      .out_cause          (),
      .o_dbg_state        (fetch_dbg_state),
      .outstanding_count  (fetch_outstanding),
      .o_rsp_live         (fetch_rsp_live),
      .o_rsp_len          (fetch_rsp_len),
      .cancel_pending     (),
      .epoch_now          (),
      .issued_count       (),
      .accept_count       (),
      .drop_count         (),
      .stale_drop_count   (),
      .squashed_drop_count(),
      .credit_drop_count  (),
      .delivered_count    (),
      .fault_count        (),
      .illegal_count      (),
      .deny_count         (),
      .cancel_count       (),
      .fetch_pc           ()
  );

  // ==========================================================================
  // 1b. The L1 cache path (I-042) -- instruction side
  // ==========================================================================
  // The instruction cache sits between fetch's request port and the core's
  // instruction memory port. It is a wire until `cache_en_i` is high. The
  // topology and the rules are in rtl/core/mosaic_l1_cache_path.sv's header;
  // this is the wiring.
  mosaic_l1_cache_path #(
      .IS_FETCH      (1'b1),
      .LINE_BYTES    (CORE_CACHE_LINE_BYTES),
      .SETS          (CORE_L1I_SETS),
      .WAYS          (CORE_L1I_WAYS),
      .MSHR_ENTRIES  (CORE_MSHR_ENTRIES),
      .ADDR_WIDTH    (64),
      .CPU_DATA_WIDTH(64),
      .ID_W          (CORE_REQ_ID_W),
      .EPOCH_W       (CORE_EPOCH_W)
  ) u_icache_path (
      .clk             (clk),
      .rst             (rst),
      .en_i            (cache_en_i),
      // Svpbmt on the instruction side is carried by the I-TLB and the walker but
      // is not yet consumed here; the fetch path pays the request handshake, and
      // wiring its PBMT into this sideband is the follow-on. Tied low -- "the
      // platform PMA decides" -- rather than left dangling.
      .cpu_req_pbmt_i  (2'b00),
      .flush_i         (icache_flush),
      .flush_done      (icache_flush_done),
      .inv_valid_i     (1'b0),
      .inv_pa_i        (64'd0),
      .cpu_req_valid_i (ic_cpu_req_valid),
      .cpu_req_ready_o (ic_cpu_req_ready),
      .cpu_req_i       (ic_cpu_req),
      .cpu_req_id_i    (ic_cpu_req_id),
      .cpu_req_epoch_i (ic_cpu_req_epoch),
      .cpu_rsp_valid_o (ic_cpu_rsp_valid),
      .cpu_rsp_ready_i (ic_cpu_rsp_ready),
      .cpu_rsp_o       (ic_cpu_rsp),
      .cpu_rsp_id_o    (ic_cpu_rsp_id),
      .cpu_rsp_epoch_o (ic_cpu_rsp_epoch),
      .cpu_rsp_len_o   (ic_cpu_rsp_len),
      .cpu_rsp_line_valid_o (ic_cpu_rsp_line_valid),
      .cpu_rsp_line_o  (ic_cpu_rsp_line),
      .cpu_rsp_line_pa_o (),
      .o_evict_valid   (),
      .o_evict_pa      (),
      .mem_req_valid_o (imem_req_valid),
      .mem_req_ready_i (imem_req_ready),
      .mem_req_o       (imem_req),
      .mem_req_id_o    (imem_req_id),
      .mem_req_pf_o    (),
      .mem_req_tag_o   (),
      .mem_req_cpu_o   (),
      .mem_req_epoch_o (imem_req_epoch),
      .mem_rsp_valid_i (imem_rsp_valid),
      .mem_rsp_ready_o (imem_rsp_ready),
      .mem_rsp_i       (imem_rsp),
      .mem_rsp_id_i    (imem_rsp_id),
      .mem_rsp_epoch_i (imem_rsp_epoch),
      .mem_rsp_len_i   (imem_rsp_len),
      .o_hit           (),
      .o_miss          (ic_miss_p),
      .o_refill        (),
      .o_writeback     (),
      .o_fault         (),
      .o_cpu_txn       (),
      .o_mem_beat      (),
      .o_line_txn      (),
      .o_bypass_txn    (),
      .loc_llb_en_i    (1'b0),
      .loc_pf_en_i     (1'b0),
      .loc_pf_conf_thresh_i (2'd0),
      .loc_vpn_i       (27'd0),
      .loc_asid_i      (16'd0),
      .loc_pc_i        (64'd0),
      .loc_inv_store_valid_i (1'b0),
      .loc_inv_store_pa_i    (64'd0),
      .loc_inv_snoop_valid_i (1'b0),
      .loc_inv_snoop_pa_i    (64'd0),
      .loc_inv_snoop_all_i   (1'b0),
      .loc_fence_valid_i     (1'b0),
      .loc_fence_kind_i      (2'd0),
      .loc_fence_vpn_i       (27'd0),
      .loc_fence_has_vpn_i   (1'b0),
      .loc_fence_asid_i      (16'd0),
      .loc_fence_has_asid_i  (1'b0),
      .loc_ctx_flush_valid_i (1'b0),
      .o_loc_llb_hit              (),
      .o_loc_llb_miss             (),
      .o_loc_llb_bypass           (),
      .o_loc_llb_fill             (),
      .o_loc_llb_fill_refused     (),
      .o_loc_llb_inv              (),
      .o_loc_mem_line             (),
      .o_loc_pf_issued            (),
      .o_loc_pf_useful            (),
      .o_loc_pf_useless           (),
      .o_loc_pf_late              (),
      .o_loc_pf_cancelled         (),
      .o_loc_pf_admitted          (),
      .o_loc_pf_fill              (),
      .o_loc_pf_fill_refused      (),
      .o_loc_pf_mem               (),
      .dbg_index_i     ('0),
      .dbg_valid_o     (),
      .dbg_dirty_o     ()
  );

  // ==========================================================================
  // 2. Decode buffer (2 entries, program order, lane 0 oldest)
  // ==========================================================================

  // I-041: the instruction's length is part of what the front end delivered, so
  // it is what tells the decoder which of the two encodings it is looking at,
  // and it is carried with the control word through the buffer so the retire
  // event can report it. `stopped`/`faulted` deliveries are pushed too, as a
  // fully illegal control word, so the machine stops at the instruction that
  // could not be decoded instead of dropping it and continuing.
  //
  // ---------------------------------------------------------- the group (S-1)
  // The incoming delivery. A PMP deny, or a fetch whose translation faulted,
  // stands in for a delivery the front end was refused: it carries no response,
  // so its PC is the one the request was about to be issued for and its bits are
  // the stale fetch word, exactly as the single-lane front end treated it.
  // Priority is the one the single-lane push had: the refusal wins, then
  // illegal/fault, then an instruction. `grp_in_pmp` is that refusal lane, and
  // `grp_in_xcause` is the cause it carries (1 for a PMP denial, the walker's
  // cause -- 1 or 12 -- for a translation fault).
  assign grp_in_pmp     = !fe_fast_fetch_en_i && (fetch_pmp_deny_c || fetch_xl_offer_c);
  assign grp_in_illegal = !fe_fast_fetch_en_i && !grp_in_pmp && fetch_out_illegal;
  assign grp_in_fault   = !fe_fast_fetch_en_i && !grp_in_pmp && fetch_out_fault;
  assign grp_in_valid   = !fe_fast_fetch_en_i && (grp_in_pmp || fetch_out_valid ||
                          fetch_out_illegal || fetch_out_fault);
  assign grp_in_pc      = grp_in_pmp ? fetch_next_pc : fetch_out_pc;
  assign grp_in_bits    = fetch_deliv_bits;
  assign grp_in_len     = fetch_out_len;

  // Note (Wave 1 B4): bottleneck control stop_admit must only pause speculative
  // preview/shadow admission, NEVER stall scalar decode/allocation.
  assign grp_can_accept  = !fe_fast_fetch_en_i &&
                           (grp_cnt_q < CORE_GRP_CNT_W'(CORE_DECODE_W)) &&
                           !dbuf_hold && !dbuf_purge;
  assign fetch_out_ready = fe_fast_fetch_en_i ? 1'b0 : grp_can_accept;
  assign grp_take        = !fe_fast_fetch_en_i && grp_in_valid && grp_can_accept;
  assign grp_prov_cnt = grp_cnt_q + (grp_take ? CORE_GRP_CNT_W'(1)
                                              : CORE_GRP_CNT_W'(0));
  assign grp_close     = (grp_prov_cnt == CORE_GRP_CNT_W'(CORE_DECODE_W)) ||
                         !grp_in_valid || !fetch_rsp_live ||
                         (dbuf_occupancy == {CORE_DBUF_CNT_W{1'b0}});
  assign grp_push      = !fe_fast_fetch_en_i && (grp_prov_cnt != CORE_GRP_CNT_W'(0)) &&
                         grp_close && !dbuf_hold && !dbuf_purge;
  assign grp_push_fire = grp_push && dbuf_room;
  assign iq_push_valid = fe_fast_fetch_en_i ? fe_pkt_push_fire_c : grp_push_fire;
  assign iq_push_count = fe_fast_fetch_en_i ? fe_pkt_push_count_c : grp_prov_cnt;

  for (genvar gl = 0; gl < CORE_DECODE_W; gl++) begin : g_grp_lane
    assign grp_lane_pc[gl]      = fe_fast_fetch_en_i ? fe_pkt_pc_c[gl]      : ((gl < grp_cnt_q) ? grp_lane_pc_q[gl]      : grp_in_pc);
    assign grp_lane_bits[gl]    = fe_fast_fetch_en_i ? fe_pkt_bits_c[gl]    : ((gl < grp_cnt_q) ? grp_lane_bits_q[gl]    : grp_in_bits);
    assign grp_lane_len[gl]     = fe_fast_fetch_en_i ? fe_pkt_len_c[gl]     : ((gl < grp_cnt_q) ? grp_lane_len_q[gl]     : grp_in_len);
    assign grp_lane_illegal[gl] = fe_fast_fetch_en_i ? fe_pkt_illegal_c[gl] : ((gl < grp_cnt_q) ? grp_lane_illegal_q[gl] : grp_in_illegal);
    assign grp_lane_fault[gl]   = fe_fast_fetch_en_i ? fe_pkt_fault_c[gl]   : ((gl < grp_cnt_q) ? grp_lane_fault_q[gl]   : grp_in_fault);
    assign grp_lane_pmp[gl]     = fe_fast_fetch_en_i ? fe_pkt_pmp_c[gl]     : ((gl < grp_cnt_q) ? grp_lane_pmp_q[gl]     : grp_in_pmp);
    assign grp_lane_xcause[gl]  = fe_fast_fetch_en_i ? fe_pkt_xcause_c[gl]  : ((gl < grp_cnt_q) ? grp_lane_xcause_q[gl]  : grp_in_xcause);
  end

  // ------------------------------------------------------- the decode lanes
  // The body below is the single-lane decode this integration always had,
  // evaluated once per lane. The names the body used at module scope are
  // declared lane-local here and bound to this lane's instruction, so the body
  // is unchanged and the width is the only thing that moved. `grp_ctl[gi]` is
  // this lane's control word.
  // The vector floating-point families, in mosaic_vec_fp's own numbering (its
  // NFAM table, I-055). They are a *different* numbering from the integer
  // ALU's, which is why `vec_kind_c` (not `vec_family_c` alone) selects the
  // unit that consumes a macro.
  localparam logic [4:0] VECFP_ELEM      = 5'd0;
  localparam logic [4:0] VECFP_MINMAX    = 5'd1;
  localparam logic [4:0] VECFP_SGNJ      = 5'd2;
  localparam logic [4:0] VECFP_CMP       = 5'd3;
  localparam logic [4:0] VECFP_CVT       = 5'd4;
  localparam logic [4:0] VECFP_WIDE      = 5'd5;
  localparam logic [4:0] VECFP_NARROW    = 5'd6;
  localparam logic [4:0] VECFP_REDSUM    = 5'd7;
  localparam logic [4:0] VECFP_REDMINMAX = 5'd8;
  localparam logic [4:0] VECFP_REDWIDE   = 5'd9;
  // The I-051 descriptor classes those families map to. A widening FP
  // conversion has a 2*SEW destination, a narrowing one a 2*SEW source, and an
  // FP reduction writes vd[0] and may not overlap either source; the descriptor
  // already carries each of those rules, so the mapping reuses them rather than
  // duplicating them.
  localparam logic [4:0] VOPC_VFP     = 5'd10;  // VOP_VFP
  localparam logic [4:0] VOPC_VNARROW = 5'd4;   // VOP_VNARROW (src 2*SEW)
  localparam logic [4:0] VOPC_VFPWIDE = 5'd11;  // VOP_VFPWIDE (dst 2*SEW)
  localparam logic [4:0] VOPC_VFPRED  = 5'd12;  // VOP_VFPRED
  // The full-family FP groups below map onto mosaic_vec_fp's families 10..14
  // (the same NFAM numbering as the families above; confirmed against
  // riscv-opcodes `rv_v`). The descriptor's class for the two scalar moves:
  // a move's destination is one register (or the f register named by the vd
  // field), never an LMUL-sized group.
  localparam logic [4:0] VECFP_SQRT      = 5'd10;
  localparam logic [4:0] VECFP_FMA       = 5'd11;
  localparam logic [4:0] VECFP_WIDEFMA   = 5'd12;
  localparam logic [4:0] VECFP_MISC      = 5'd13;
  localparam logic [4:0] VECFP_WIDEARITH = 5'd14;
  localparam logic [4:0] VOPC_VSPECIAL   = 5'd17;  // VOP_VSPECIAL (scalar moves)
  for (genvar gi = 0; gi < CORE_DECODE_W; gi++) begin : g_dec
    logic [31:0]             fetch_out_bits;
    logic                    fetch_insn16;
    mosaic_pkg::decode_ctl_t dec_ctl_comb;
    mosaic_pkg::decode_ctl_t dbuf_ctl_new;

    assign fetch_out_bits    = grp_lane_bits[gi];
    assign fetch_insn16      = (grp_lane_len[gi] == 3'd2);

  mosaic_decoder u_dec (
      .insn_raw (fetch_out_bits),
      .insn16   (fetch_insn16),
      .ctl      (dec_ctl_comb)
  );

  // A delivered instruction that fetch reported illegal or faulted does not
  // decode; it is carried as an invalid control word, which dispatch refuses
  // and counts, and the machine stops cleanly at it. Taking the trap is
  // I-019's business, not this package's.
  //
  // WFI is recognised here rather than in mosaic_decoder, and the reason is a
  // division of ownership rather than taste: CASE=decode.rv64im_reserved
  // enumerates every funct3-000 imm12 other than 000/001/302 as reserved, and
  // that enumeration belongs to the decoder's own case. Adding WFI to the
  // decoder would falsify that case's reference model, so the integration
  // recognises the one encoding it needs -- exact, from the raw word, with no
  // other field of WFI's to decode -- and leaves the decoder's illegal set as
  // its owner asserts it. `is_wfi` in the decode control is set here and
  // nowhere else; the decoder never produces it.
  localparam logic [31:0] WFI_WORD = 32'h1050_0073;
  // SRET (I-044) is recognised here for exactly the same reason WFI is: the
  // decoder's case owns the reserved-encoding enumeration and this profile would
  // otherwise have to tell it that 0x102 is legal. Funct12 0x102 with rd = rs1 =
  // 0 and funct3 000 is one word, so the recognition is a comparison against the
  // word rather than a second decode of fields that are all zero.
  localparam logic [31:0] SRET_WORD = 32'h1020_0073;

  // SFENCE.VMA (I-046) is recognised here for the same reason WFI and SRET are:
  // its funct7 (0001001) is outside the decoder's legal set, and the enumeration
  // of that set belongs to the decoder's case. The encoding is matched field by
  // field rather than as one word, because its two operands vary: rs1 is the
  // address, rs2 is the ASID, and either being x0 is the "all" form of that
  // dimension.
  logic        sfence_vma_c;
  logic        sfence_has_va_c;
  logic        sfence_has_asid_c;

  assign sfence_vma_c = (fetch_out_bits[31:25] == 7'b0001001) &&
                        (fetch_out_bits[14:12] == 3'b000) &&
                        (fetch_out_bits[11:7] == 5'd0) &&
                        (fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM);
  assign sfence_has_va_c   = (fetch_out_bits[19:15] != 5'd0);
  assign sfence_has_asid_c = (fetch_out_bits[24:20] != 5'd0);

  // Svinval (I-092 M44) is recognised here for the same ownership reason
  // SFENCE.VMA is: the decoder's case owns the reserved-encoding enumeration,
  // and funct7 0001011/0001100 on OP-SYSTEM are outside RV64IM's set (only
  // funct12 000/001/302 with rd = rs1 = 0 are legal there).
  //
  // Encodings, from the ratified text: riscv-isa-manual, `src/priv/svinval.adoc`,
  // the wavedrom blocks for sinval.vma/sfence.w.inval/sfence.inval.ir, and
  // cross-checked against riscv/riscv-opcodes `extensions/rv_svinval`:
  //
  //   SINVAL.VMA       opcode 1110011 (SYSTEM), funct3 000, rd = 00000,
  //                    funct7 0001011, rs1 = the address, rs2 = the ASID. rs1/rs2
  //                    being x0 is the "all" form of that dimension, exactly as
  //                    for SFENCE.VMA.
  //   SFENCE.W.INVAL   SYSTEM, funct3 000, rd = 00000, funct7 0001100,
  //                    rs1 = 00000, rs2 = 00000.
  //   SFENCE.INVAL.IR  SYSTEM, funct3 000, rd = 00000, funct7 0001100,
  //                    rs1 = 00000, rs2 = 00001.
  //
  // Everything else on these funct7s -- funct7 0001100 with rs1 != x0 or with
  // rs2 >= 2, funct7 0001011 with rd != x0 -- is a reserved encoding and stays
  // illegal: the arms below are not entered, so the control word keeps the
  // decoder's fully-illegal constant. MOSAIC_CORE_MUTANT_SVINVAL_RESERVED_LEGAL
  // is the control that legalises one of them.
  logic        sinval_vma_c;
  logic        sfence_w_inval_c;
  logic        sfence_inval_ir_c;

  assign sinval_vma_c = (fetch_out_bits[31:25] == 7'b0001011) &&
                        (fetch_out_bits[14:12] == 3'b000) &&
                        (fetch_out_bits[11:7] == 5'd0) &&
                        (fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM);
`ifdef MOSAIC_CORE_MUTANT_SVINVAL_RESERVED_LEGAL
  // NEGATIVE CONTROL: the rs1/rs2 fields of the 0001100 group are not checked,
  // so a reserved encoding (rs2 >= 2) executes as one of the two ordering
  // instructions instead of raising an illegal instruction. The case's
  // reserved-encoding phase names it.
  assign sfence_w_inval_c = (fetch_out_bits[31:25] == 7'b0001100) &&
                            (fetch_out_bits[14:12] == 3'b000) &&
                            (fetch_out_bits[11:7] == 5'd0) &&
                            (fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM) &&
                            (fetch_out_bits[24:20] != 5'd1);
  assign sfence_inval_ir_c = (fetch_out_bits[31:25] == 7'b0001100) &&
                             (fetch_out_bits[14:12] == 3'b000) &&
                             (fetch_out_bits[11:7] == 5'd0) &&
                             (fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM);
`else
  assign sfence_w_inval_c = (fetch_out_bits[31:25] == 7'b0001100) &&
                            (fetch_out_bits[14:12] == 3'b000) &&
                            (fetch_out_bits[11:7] == 5'd0) &&
                            (fetch_out_bits[19:15] == 5'd0) &&
                            (fetch_out_bits[24:20] == 5'd0) &&
                            (fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM);
  assign sfence_inval_ir_c = (fetch_out_bits[31:25] == 7'b0001100) &&
                             (fetch_out_bits[14:12] == 3'b000) &&
                             (fetch_out_bits[11:7] == 5'd0) &&
                             (fetch_out_bits[19:15] == 5'd0) &&
                             (fetch_out_bits[24:20] == 5'd1) &&
                             (fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM);
`endif
  // H encodings are decoded structurally here; privilege is checked at the
  // architectural/memory boundary, never from speculative fetch state.
  logic hlv_c, hlvx_c, hsv_c, hfence_vvma_c, hfence_gvma_c;
  logic [1:0] h_width_c;
  assign h_width_c = fetch_out_bits[27:26];
  assign hlv_c = mosaic_csr_pkg::MOSAIC_CSR_HAS_H && !fetch_insn16 &&
      fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM && fetch_out_bits[14:12] == 3'b100 &&
      fetch_out_bits[31:28] == 4'b0110 && !fetch_out_bits[25] &&
      (fetch_out_bits[24:20] == 0 || fetch_out_bits[24:20] == 1) &&
      !(h_width_c == 2'b11 && fetch_out_bits[20]);
  assign hlvx_c = mosaic_csr_pkg::MOSAIC_CSR_HAS_H && !fetch_insn16 &&
      fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM && fetch_out_bits[14:12] == 3'b100 &&
      fetch_out_bits[31:28] == 4'b0110 && !fetch_out_bits[25] &&
      fetch_out_bits[24:20] == 3 && (h_width_c == 1 || h_width_c == 2);
  assign hsv_c = mosaic_csr_pkg::MOSAIC_CSR_HAS_H && !fetch_insn16 &&
      fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM && fetch_out_bits[14:12] == 3'b100 &&
      fetch_out_bits[31:28] == 4'b0110 && fetch_out_bits[25] && fetch_out_bits[11:7] == 0;
  assign hfence_vvma_c = mosaic_csr_pkg::MOSAIC_CSR_HAS_H && !fetch_insn16 &&
      fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM && fetch_out_bits[14:12] == 0 &&
      fetch_out_bits[11:7] == 0 && fetch_out_bits[31:25] == 7'b0010001;
  assign hfence_gvma_c = mosaic_csr_pkg::MOSAIC_CSR_HAS_H && !fetch_insn16 &&
      fetch_out_bits[6:0] == mosaic_pkg::OP_SYSTEM && fetch_out_bits[14:12] == 0 &&
      fetch_out_bits[11:7] == 0 && fetch_out_bits[31:25] == 7'b0110001;

  // A-extension decode (I-039), also done here rather than in mosaic_decoder and
  // for the same ownership reason as WFI: the decoder's case asserts every
  // opcode outside RV64IM is illegal, and opcode 0101111 is outside RV64IM. The
  // integration recognises the encoding it builds from the raw word.
  logic [4:0]          amo_f5_c;
  logic [2:0]          amo_f3_c;
  logic                amo_size_ok_c;
  logic                amo_op_ok_c;
  mosaic_pkg::amo_op_e amo_op_c;
  // LR/SC (I-040) share opcode 0101111 and are recognised by funct5 here, for
  // the same ownership reason the AMO operations are: they are outside RV64IM,
  // so CASE=decode.rv64im_reserved pins them illegal *in the decoder*, and the
  // integration recognises the encodings it builds from the raw word.
  logic                lr_c;
  logic                sc_c;

  assign amo_f5_c = fetch_out_bits[31:27];
  assign amo_f3_c = fetch_out_bits[14:12];
  // funct3 010 is AMO*.W and 011 is AMO*.D; every other funct3 on this opcode
  // (including the W/D-less reserved bytes) is illegal. LR/SC use the same two
  // widths, so the same width check applies to them.
  assign amo_size_ok_c = (amo_f3_c == 3'b010) || (amo_f3_c == 3'b011);
  assign lr_c = (amo_f5_c == 5'b00010);
  assign sc_c = (amo_f5_c == 5'b00011);

  // Zicbom/Zicboz (I-093), recognised here for exactly the ownership reason WFI,
  // SRET, SFENCE.VMA, AMO and LR/SC are: the encodings are outside RV64IM, so
  // CASE=decode.rv64im_reserved pins the *decoder's* illegal set to RV64IM, and
  // the integration recognises the encodings it implements from the raw word.
  //
  // Encodings, from the ratified text (riscv-isa-manual, src/unpriv/cmo.adoc,
  // the wavedrom blocks for cbo.clean/cbo.flush/cbo.inval/cbo.zero):
  //
  //   opcode 0001111 (MISC-MEM), funct3 010 (CBO), rd = 00000,
  //   imm[11:5] = 0000000, imm[4:0] (the rs2 field) = 00000 / 00001 / 00010 /
  //   00100 for cbo.inval / cbo.clean / cbo.flush / cbo.zero.
  //
  // Everything else on this opcode and funct3 -- a different rs2, a non-zero
  // imm[11:5], or a non-zero rd -- is a reserved encoding and stays illegal:
  // this arm is not entered, so the control word is the decoder's fully-illegal
  // constant rather than a half-decoded CBO. MOSAIC_CORE_MUTANT_CBO_RESERVED_LEGAL
  // is the control that legalises them.
  //
  // The operation is carried in `mem_size` (4..7) rather than in a new field so
  // that the whole path from here to the cache -- dispatch, ROB descriptor,
  // store queue, drain, endpoint -- already carries it: `size` is the one field
  // every one of those stages passes through, and it has four free codes.
  logic        cbo_c;
  logic [2:0]  cbo_size_c;
`ifdef MOSAIC_CORE_MUTANT_CBO_RESERVED_LEGAL
  // NEGATIVE CONTROL: any imm[4:0] is accepted, and a reserved code runs as
  // cbo.zero. CASE=core.cbo_program's reserved phases name it.
  assign cbo_c = (fetch_out_bits[6:0] == mosaic_pkg::OP_MISC_MEM) &&
                 (fetch_out_bits[14:12] == 3'b010) &&
                 (fetch_out_bits[11:7] == 5'd0) &&
                 (fetch_out_bits[31:25] == 7'd0);
`else
  assign cbo_c = (fetch_out_bits[6:0] == mosaic_pkg::OP_MISC_MEM) &&
                 (fetch_out_bits[14:12] == 3'b010) &&
                 (fetch_out_bits[11:7] == 5'd0) &&
                 (fetch_out_bits[31:25] == 7'd0) &&
                 ((fetch_out_bits[24:20] == 5'd0) ||
                  (fetch_out_bits[24:20] == 5'd1) ||
                  (fetch_out_bits[24:20] == 5'd2) ||
                  (fetch_out_bits[24:20] == 5'd4));
`endif
  always_comb begin
    case (fetch_out_bits[24:20])
      5'd0:    cbo_size_c = 3'd4;   // cbo.inval
      5'd1:    cbo_size_c = 3'd5;   // cbo.clean
      5'd2:    cbo_size_c = 3'd6;   // cbo.flush
      default: cbo_size_c = 3'd7;   // cbo.zero (imm[4:0] = 00100)
    endcase
  end

  always_comb begin
    amo_op_ok_c = 1'b1;
    amo_op_c    = mosaic_pkg::AMO_ADD;
    case (amo_f5_c)
      5'b00000: amo_op_c = mosaic_pkg::AMO_ADD;
      5'b00001: amo_op_c = mosaic_pkg::AMO_SWAP;
      5'b00100: amo_op_c = mosaic_pkg::AMO_XOR;
      5'b01100: amo_op_c = mosaic_pkg::AMO_AND;
      5'b01000: amo_op_c = mosaic_pkg::AMO_OR;
      5'b10000: amo_op_c = mosaic_pkg::AMO_MIN;
      5'b10100: amo_op_c = mosaic_pkg::AMO_MAX;
      5'b11000: amo_op_c = mosaic_pkg::AMO_MINU;
      5'b11100: amo_op_c = mosaic_pkg::AMO_MAXU;
      default:  amo_op_ok_c = 1'b0;
    endcase
  end

  // ---------------------------------------------------- F/D decode (I-050)
  // Recognised here rather than in mosaic_decoder for exactly the reason WFI,
  // SRET, SFENCE.VMA and AMO are: CASE=decode.rv64im_reserved enumerates every
  // opcode outside RV64IM as illegal, and that enumeration belongs to the
  // decoder's own case. The integration recognises the encodings it needs from
  // the raw word and leaves the decoder's illegal set untouched.
  //
  // OP-FP and the four R4 fused opcodes route to the shared floating-point
  // unit. OP-FP-LOAD/OP-FP-STORE are ordinary memory macros with FP register
  // operands. Reserved format, rounding and operand-field combinations remain
  // illegal.
  logic        fp_legal_c;
  logic [6:0]  fp_f7_c;
  logic [2:0]  fp_f3_c;
  logic [4:0]  fp_rs2_c;
  // The encoding fields are continuous assignments, not reads inside the block
  // below: an always_comb that reads a variable before it writes it is a
  // combinational loop, which Verilator reports as UNOPTFLAT.
  assign fp_f7_c  = fetch_out_bits[31:25];
  assign fp_f3_c  = fetch_out_bits[14:12];
  assign fp_rs2_c = fetch_out_bits[24:20];
  mosaic_pkg::fp_op_e fp_op_c;
  logic        fp_fmt_c;
  logic        fp_dst_is_fp_c;
  logic        fp_s1_is_fp_c;
  logic        fp_s2_is_fp_c;
  logic        fp_mod_c;
  logic        fp_uses_rs1_c;
  logic        fp_uses_rs2_c;
  logic        fp_uses_rs3_c;
  logic        fp_reg_write_c;
  logic [2:0]  fp_rm_c;
  logic        fp_iw_c;
  logic        fp_is_c;
  logic        fp_load_c;
  logic        fp_store_c;
  logic [2:0]  fp_mem_size_c;
  // The rm field of an OP-FP form that *has* one. 101 and 110 are reserved and
  // must be refused (F §"Rounding Modes": the behaviour of an instruction that
  // depends on rounding mode when executed with a reserved rounding mode is
  // reserved, and this build chooses to trap rather than to pick one). 111 is
  // the dynamic mode and is resolved from fcsr.frm at execution.
  logic        fp_rm_bad_c;
  // FLI.S/FLI.D: the rs1 field is an immediate (the table index), not a
  // register, and the decoded immediate is what the FP unit needs.
  logic        fp_fli_c;
`ifdef MOSAIC_CORE_MUTANT_FP_RM_RESERVED_LEGAL
  // NEGATIVE CONTROL (I-093): the reserved rounding modes 101/110 are accepted,
  // so a form whose rm field names one executes (as RNE) instead of being
  // refused. CASE=core.zfhmin_program's "fcvt.s.h rm=101" phase and
  // CASE=core.zfa_program's "fround.s rm=101" phase name the check it breaks.
  assign fp_rm_bad_c = 1'b0;
`else
  assign fp_rm_bad_c = (fp_f3_c == 3'b101) || (fp_f3_c == 3'b110);
`endif

  always_comb begin
    fp_legal_c     = 1'b0;
    fp_op_c        = mosaic_pkg::FP_ADD;
    fp_fmt_c       = 1'b0;
    fp_dst_is_fp_c = 1'b0;
    fp_s1_is_fp_c  = 1'b0;
    fp_s2_is_fp_c  = 1'b0;
    fp_mod_c       = 1'b0;
    fp_uses_rs1_c  = 1'b0;
    fp_uses_rs2_c  = 1'b0;
    fp_uses_rs3_c  = 1'b0;
    fp_reg_write_c = 1'b0;
    fp_rm_c        = 3'b000;
    fp_iw_c        = 1'b0;
    fp_is_c        = 1'b0;
    fp_load_c      = 1'b0;
    fp_store_c     = 1'b0;
    fp_mem_size_c  = mosaic_pkg::SZ_WORD;
    fp_fli_c       = 1'b0;
    if (!fetch_insn16) begin
      fp_rm_c  = fp_f3_c;
      fp_iw_c  = fp_rs2_c[1];
      fp_is_c  = ~fp_rs2_c[0];
      case (fetch_out_bits[6:0])
        mosaic_pkg::OP_FMADD, mosaic_pkg::OP_FMSUB,
        mosaic_pkg::OP_FNMSUB, mosaic_pkg::OP_FNMADD: begin
          // R4 fmt is bits26:25; rs3 is31:27, never an OP-FP funct7.
          // Only S/D arithmetic is in this scalar ISA surface.
          fp_legal_c = (fetch_out_bits[26:25] < 2) && !fp_rm_bad_c;
          fp_fmt_c = fetch_out_bits[26:25] == 2'b00;
          case (fetch_out_bits[6:0])
            mosaic_pkg::OP_FMADD:  fp_op_c = mosaic_pkg::FP_MADD;
            mosaic_pkg::OP_FMSUB:  fp_op_c = mosaic_pkg::FP_MSUB;
            mosaic_pkg::OP_FNMSUB: fp_op_c = mosaic_pkg::FP_NMSUB;
            default:              fp_op_c = mosaic_pkg::FP_NMADD;
          endcase
          fp_s1_is_fp_c = 1'b1;
          fp_s2_is_fp_c = 1'b1;
          fp_dst_is_fp_c = 1'b1;
          fp_uses_rs1_c = 1'b1;
          fp_uses_rs2_c = 1'b1;
          fp_uses_rs3_c = 1'b1;
          fp_reg_write_c = 1'b1;
          fp_mod_c = 1'b1;
        end
        mosaic_pkg::OP_FP: begin
          // Arithmetic, min/max, compare, classify, move and convert all read
          // an FP register as rs1; the arithmetic and min/max forms also read
          // rs2. The destination namespace is per operation: an FP-to-integer
          // form (feq/flt/fle, fclass, fcvt.*.x, fmv.x.*) writes an integer
          // register and obeys the x0 discard rule; every other form writes an
          // f-register, where index 0 is the real register f0.
          fp_s1_is_fp_c  = 1'b1;
          fp_uses_rs1_c  = 1'b1;
          fp_dst_is_fp_c = 1'b1;
          fp_reg_write_c = 1'b1;
          fp_mod_c       = 1'b1;
          case (fp_f7_c)
            7'b0000000: begin fp_op_c = mosaic_pkg::FP_ADD;   fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0000001: begin fp_op_c = mosaic_pkg::FP_ADD;   fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0000100: begin fp_op_c = mosaic_pkg::FP_SUB;   fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0000101: begin fp_op_c = mosaic_pkg::FP_SUB;   fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0001000: begin fp_op_c = mosaic_pkg::FP_MUL;   fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0001001: begin fp_op_c = mosaic_pkg::FP_MUL;   fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0001100: begin fp_op_c = mosaic_pkg::FP_DIV;   fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0001101: begin fp_op_c = mosaic_pkg::FP_DIV;   fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1; fp_legal_c = ~fp_rm_bad_c; end
            7'b0101100: begin
              fp_op_c = mosaic_pkg::FP_SQRT; fp_fmt_c = 1'b1;
              fp_legal_c = !fp_rm_bad_c && fp_rs2_c == 0;
            end
            7'b0101101: begin
              fp_op_c = mosaic_pkg::FP_SQRT; fp_fmt_c = 1'b0;
              fp_legal_c = !fp_rm_bad_c && fp_rs2_c == 0;
            end
            7'b0010000: begin
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1;
              case (fp_f3_c)
                3'b000: begin fp_op_c = mosaic_pkg::FP_SGNJ;  fp_legal_c = 1'b1; end
                3'b001: begin fp_op_c = mosaic_pkg::FP_SGNJN; fp_legal_c = 1'b1; end
                3'b010: begin fp_op_c = mosaic_pkg::FP_SGNJX; fp_legal_c = 1'b1; end
                default: ;
              endcase
            end
            7'b0010001: begin
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1;
              case (fp_f3_c)
                3'b000: begin fp_op_c = mosaic_pkg::FP_SGNJ;  fp_legal_c = 1'b1; end
                3'b001: begin fp_op_c = mosaic_pkg::FP_SGNJN; fp_legal_c = 1'b1; end
                3'b010: begin fp_op_c = mosaic_pkg::FP_SGNJX; fp_legal_c = 1'b1; end
                default: ;
              endcase
            end
            7'b0010100: begin
              // fmin/fmax (funct3 000/001) and, from Zfa, fminm/fmaxm
              // (funct3 010/011 -- "encoded like FMIN/FMAX but with instruction
              // bit 13 set", and bit 13 is the middle bit of funct3).
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1;
              case (fp_f3_c)
                3'b000: begin fp_op_c = mosaic_pkg::FP_MIN;  fp_legal_c = 1'b1; end
                3'b001: begin fp_op_c = mosaic_pkg::FP_MAX;  fp_legal_c = 1'b1; end
                3'b010: begin fp_op_c = mosaic_pkg::FP_MINM; fp_legal_c = 1'b1; end
                3'b011: begin fp_op_c = mosaic_pkg::FP_MAXM; fp_legal_c = 1'b1; end
                default: ;
              endcase
            end
            7'b0010101: begin
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1;
              case (fp_f3_c)
                3'b000: begin fp_op_c = mosaic_pkg::FP_MIN;  fp_legal_c = 1'b1; end
                3'b001: begin fp_op_c = mosaic_pkg::FP_MAX;  fp_legal_c = 1'b1; end
                3'b010: begin fp_op_c = mosaic_pkg::FP_MINM; fp_legal_c = 1'b1; end
                3'b011: begin fp_op_c = mosaic_pkg::FP_MAXM; fp_legal_c = 1'b1; end
                default: ;
              endcase
            end
            7'b1010000: begin
              // feq/flt/fle (funct3 010/001/000) and, from Zfa, fleq/fltq
              // (funct3 100/101 -- "encoded like FLE/FLT but with instruction
              // bit 14 set").
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b1;
              fp_dst_is_fp_c = 1'b0;   // the comparison result is an integer
              case (fp_f3_c)
                3'b010: begin fp_op_c = mosaic_pkg::FP_CMP_EQ;  fp_legal_c = 1'b1; end
                3'b001: begin fp_op_c = mosaic_pkg::FP_CMP_LT;  fp_legal_c = 1'b1; end
                3'b000: begin fp_op_c = mosaic_pkg::FP_CMP_LE;  fp_legal_c = 1'b1; end
                3'b100: begin fp_op_c = mosaic_pkg::FP_CMP_LEQ; fp_legal_c = 1'b1; end
                3'b101: begin fp_op_c = mosaic_pkg::FP_CMP_LTQ; fp_legal_c = 1'b1; end
                default: ;
              endcase
            end
            7'b1010001: begin
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b1;
              fp_dst_is_fp_c = 1'b0;
              case (fp_f3_c)
                3'b010: begin fp_op_c = mosaic_pkg::FP_CMP_EQ;  fp_legal_c = 1'b1; end
                3'b001: begin fp_op_c = mosaic_pkg::FP_CMP_LT;  fp_legal_c = 1'b1; end
                3'b000: begin fp_op_c = mosaic_pkg::FP_CMP_LE;  fp_legal_c = 1'b1; end
                3'b100: begin fp_op_c = mosaic_pkg::FP_CMP_LEQ; fp_legal_c = 1'b1; end
                3'b101: begin fp_op_c = mosaic_pkg::FP_CMP_LTQ; fp_legal_c = 1'b1; end
                default: ;
              endcase
            end
            7'b1110000: begin
              // fmv.x.w: a pure read of FP state; it writes no FP state, so it
              // does not dirty FS. rs2 must be 0 (the whole funct7 is the
              // instruction's).
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              fp_dst_is_fp_c = 1'b0; fp_mod_c = 1'b0;
              if ((fp_f3_c == 3'b000) && (fp_rs2_c == 5'b00000)) begin
                fp_op_c = mosaic_pkg::FP_MV_X; fp_legal_c = 1'b1;
              end
            end
            7'b1110001: begin
              // fmv.x.d. rs2=1 is fmvh.x.d, which the ratified Zfa text defines
              // "for RV32 only"; on this RV64 machine it is reserved and stays
              // undecoded, exactly as it is on any RV64 implementation without Q.
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b0;
              fp_dst_is_fp_c = 1'b0; fp_mod_c = 1'b0;
              if ((fp_f3_c == 3'b000) && (fp_rs2_c == 5'b00000)) begin
                fp_op_c = mosaic_pkg::FP_MV_X; fp_legal_c = 1'b1;
              end
            end
            7'b1110010: begin
              // fmv.x.h (Zfhmin): half -> integer, sign-extended into XLEN.
              // A pure read, like fmv.x.w. rs2=0, funct3=0.
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              fp_dst_is_fp_c = 1'b0; fp_mod_c = 1'b0;
              if ((fp_f3_c == 3'b000) && (fp_rs2_c == 5'b00000)) begin
                fp_op_c = mosaic_pkg::FP_MV_X_H; fp_legal_c = 1'b1;
              end
            end
            7'b1111000: begin
              // fmv.w.x (rs2=0) and, from Zfa, fli.s (rs2=1) share this funct7.
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              fp_s1_is_fp_c = 1'b0;   // the source is an integer register
              if (fp_f3_c == 3'b000) begin
                if (fp_rs2_c == 5'b00000) begin
                  fp_op_c = mosaic_pkg::FP_MV_W; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00001) begin
                  fp_op_c = mosaic_pkg::FP_FLI; fp_legal_c = 1'b1;
                  // fli's rs1 field is the immediate, so there is no register
                  // source; the core passes the index through `imm`.
                  fp_uses_rs1_c = 1'b0;
                  fp_fli_c      = 1'b1;
                end
              end
            end
            7'b1111001: begin
              // fmv.d.x (rs2=0) and, from Zfa, fli.d (rs2=1).
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b0;
              fp_s1_is_fp_c = 1'b0;
              if (fp_f3_c == 3'b000) begin
                if (fp_rs2_c == 5'b00000) begin
                  fp_op_c = mosaic_pkg::FP_MV_W; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00001) begin
                  fp_op_c = mosaic_pkg::FP_FLI; fp_legal_c = 1'b1;
                  fp_uses_rs1_c = 1'b0;
                  fp_fli_c      = 1'b1;
                end
              end
            end
            7'b1111010: begin
              // fmv.h.x (Zfhmin): integer -> half, NaN-boxed. rs2=0, funct3=0.
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              fp_s1_is_fp_c = 1'b0;
              if ((fp_f3_c == 3'b000) && (fp_rs2_c == 5'b00000)) begin
                fp_op_c = mosaic_pkg::FP_MV_H_X; fp_legal_c = 1'b1;
              end
            end
            7'b1100000: begin
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              fp_dst_is_fp_c = 1'b0;   // fp -> integer
              if ((fp_rs2_c == 5'b00000 || fp_rs2_c == 5'b00001 ||
                   fp_rs2_c == 5'b00010 || fp_rs2_c == 5'b00011) && !fp_rm_bad_c) begin
                fp_op_c = mosaic_pkg::FP_CVT_FI; fp_legal_c = 1'b1;
              end
            end
            7'b1100001: begin
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b0;
              fp_dst_is_fp_c = 1'b0;
              if ((fp_rs2_c == 5'b00000 || fp_rs2_c == 5'b00001 ||
                   fp_rs2_c == 5'b00010 || fp_rs2_c == 5'b00011) && !fp_rm_bad_c) begin
                fp_op_c = mosaic_pkg::FP_CVT_FI; fp_legal_c = 1'b1;
              end else if ((fp_rs2_c == 5'b01000) && (fp_f3_c == 3'b001)) begin
                // fcvtmod.w.d (Zfa): "encoded like FCVT.W.D, but with the rs2
                // field set to 8 and the rm field set to 1 (RTZ). Other rm
                // values are reserved."
                fp_op_c = mosaic_pkg::FP_CVTMOD; fp_legal_c = 1'b1;
              end
            end
            7'b1101000: begin
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              fp_s1_is_fp_c = 1'b0;   // integer -> fp
              if ((fp_rs2_c == 5'b00000 || fp_rs2_c == 5'b00001 ||
                   fp_rs2_c == 5'b00010 || fp_rs2_c == 5'b00011) && !fp_rm_bad_c) begin
                fp_op_c = mosaic_pkg::FP_CVT_IF; fp_legal_c = 1'b1;
              end
            end
            7'b1101001: begin
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b0;
              fp_s1_is_fp_c = 1'b0;
              if ((fp_rs2_c == 5'b00000 || fp_rs2_c == 5'b00001 ||
                   fp_rs2_c == 5'b00010 || fp_rs2_c == 5'b00011) && !fp_rm_bad_c) begin
                fp_op_c = mosaic_pkg::FP_CVT_IF; fp_legal_c = 1'b1;
              end
            end
            7'b0100000: begin
              // fcvt.s.d (rs2=1, double -> single), fcvt.s.h (rs2=2, half ->
              // single, Zfhmin) and fround.s/froundnx.s (rs2=4/5, Zfa). All
              // round in the single format.
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              if (!fp_rm_bad_c) begin
                if (fp_rs2_c == 5'b00001) begin
                  fp_op_c = mosaic_pkg::FP_CVT_FS; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00010) begin
                  fp_op_c = mosaic_pkg::FP_CVT_S_H; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00100) begin
                  fp_op_c = mosaic_pkg::FP_ROUND; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00101) begin
                  fp_op_c = mosaic_pkg::FP_ROUNDNX; fp_legal_c = 1'b1;
                end
              end
            end
            7'b0100001: begin
              // fcvt.d.s (rs2=0, single -> double), fcvt.d.h (rs2=2, half ->
              // double, Zfhmin) and fround.d/froundnx.d (rs2=4/5, Zfa).
              fp_fmt_c = 1'b0; fp_uses_rs2_c = 1'b0;
              if (!fp_rm_bad_c) begin
                if (fp_rs2_c == 5'b00000) begin
                  fp_op_c = mosaic_pkg::FP_CVT_SF; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00010) begin
                  fp_op_c = mosaic_pkg::FP_CVT_D_H; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00100) begin
                  fp_op_c = mosaic_pkg::FP_ROUND; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00101) begin
                  fp_op_c = mosaic_pkg::FP_ROUNDNX; fp_legal_c = 1'b1;
                end
              end
            end
            7'b0100010: begin
              // fcvt.h.s (rs2=0, single -> half) and fcvt.h.d (rs2=1, double ->
              // half), both Zfhmin. The destination is half; the fmt bit names
              // the *source* format, which is the side the NaN-boxing operand
              // rule applies to.
              fp_fmt_c = 1'b1; fp_uses_rs2_c = 1'b0;
              if (!fp_rm_bad_c) begin
                if (fp_rs2_c == 5'b00000) begin
                  fp_op_c = mosaic_pkg::FP_CVT_H_S; fp_legal_c = 1'b1;
                end else if (fp_rs2_c == 5'b00001) begin
                  fp_op_c = mosaic_pkg::FP_CVT_H_D; fp_fmt_c = 1'b0; fp_legal_c = 1'b1;
                end
              end
            end
            default: ;
          endcase
          // The second source of every OP-FP form that *has* one is an
          // f-register: the arithmetic, min/max, sign-injection and compare
          // families all name fs2. `fp_uses_rs2_c` is set low exactly for the
          // forms whose rs2 is a field rather than a register (the conversions,
          // whose rs2 encodes the destination type, and the moves and fclass) --
          // and for those the namespace does not matter, because dispatch
          // presents an unused source as address x0.
          //
          // Leaving this at its default (0) read fs2 from the INTEGER map, so
          // `fadd.s f3, f1, f2` added f1 to x2 -- zero in a program that never
          // touches x2, and whatever happened to be in x2 otherwise. The
          // single-source forms hid it, and so did any pair whose integer
          // registers happened to hold the right bits; it is exactly the class of
          // defect this case exists to find. CASE=fp.precise_flags_and_boxing
          // found it: two load-produced operands read as one plus zero.
          fp_s2_is_fp_c = fp_uses_rs2_c;
        end
        mosaic_pkg::OP_LOAD_FP: begin
          // flw/fld/flh. The load's address base is an integer register; its
          // result is written to an f-register. flw's 32-bit result is NaN-boxed
          // on the way in (the core ORs the upper half) and flh's 16-bit result
          // is boxed the same way with a 48-bit box (Zfhmin), so the register
          // always holds a boxed narrow value.
          if (fp_f3_c == 3'b010) begin
            fp_load_c = 1'b1; fp_mem_size_c = mosaic_pkg::SZ_WORD; fp_legal_c = 1'b1;
          end else if (fp_f3_c == 3'b011) begin
            fp_load_c = 1'b1; fp_mem_size_c = mosaic_pkg::SZ_DBL; fp_legal_c = 1'b1;
          end else if (fp_f3_c == 3'b001) begin
            fp_load_c = 1'b1; fp_mem_size_c = mosaic_pkg::SZ_HALF; fp_legal_c = 1'b1;
          end
          fp_dst_is_fp_c = 1'b1;
          fp_uses_rs1_c  = 1'b1;
          fp_reg_write_c = 1'b1;
          fp_mod_c       = 1'b1;
        end
        mosaic_pkg::OP_STORE_FP: begin
          // fsw/fsd/fsh. The stored datum is an f-register; the address base is
          // an integer register. A store reads FP state without modifying it, so
          // it does not dirty FS. fsh stores only the low 16 bits.
          if (fp_f3_c == 3'b010) begin
            fp_store_c = 1'b1; fp_mem_size_c = mosaic_pkg::SZ_WORD; fp_legal_c = 1'b1;
          end else if (fp_f3_c == 3'b011) begin
            fp_store_c = 1'b1; fp_mem_size_c = mosaic_pkg::SZ_DBL; fp_legal_c = 1'b1;
          end else if (fp_f3_c == 3'b001) begin
            fp_store_c = 1'b1; fp_mem_size_c = mosaic_pkg::SZ_HALF; fp_legal_c = 1'b1;
          end
          fp_s2_is_fp_c  = 1'b1;
          fp_uses_rs1_c  = 1'b1;
          fp_uses_rs2_c  = 1'b1;
          fp_reg_write_c = 1'b0;
          fp_mod_c       = 1'b0;
        end
        default: ;
      endcase
    end
  end

  // ==========================================================================
  // V decode (I-059)
  // ==========================================================================
  // Recognised here rather than in mosaic_decoder for exactly the reason WFI,
  // SRET, SFENCE.VMA, AMO and OP-FP are: CASE=decode.rv64im_reserved enumerates
  // every opcode outside RV64IM as illegal, and that enumeration belongs to the
  // decoder's own case. The integration recognises the encodings it needs from
  // the raw word and leaves the decoder's illegal set untouched.
  //
  // What is decoded here is the *structure* of the encoding -- which family it
  // names and which registers and immediate it carries. Its *legality* is not
  // decided here, because vtype is architectural state that vset{i}vl{i}
  // establishes, and this front end is speculative: the descriptor's legality
  // matrix is queried at the ROB head (section 7b), where the configuration in
  // effect is by construction the one every older instruction left.
  //
  // Supported: vsetvli/vsetivli/vsetvl; unit-stride vector loads and stores;
  // the integer arithmetic and logical forms vadd/vsub/vand/vor/vxor in their
  // vv/vx/vi shapes, and the full vector-FP families (arithmetic, compare,
  // conversion, reduction, sign-injection, min/max, the fused and widening
  // accumulate groups, sqrt/estimate/class, merge/splat and the two scalar
  // moves). Every other OP-V encoding -- an integer group beyond its decoded
  // lines, extension, slide, the segmented/indexed/whole/mask memory modes,
  // vector AMO, and every reserved FP field pattern -- decodes as a vector
  // macro the engine refuses, so the machine takes a precise
  // illegal-instruction trap at the ROB head rather than stopping as an
  // undecoded word; the report names each as unreachable.
  logic        vec_legal_c;
  logic [5:0]  vec_f6_c;
  logic [2:0]  vec_f3_c;
  logic [2:0]  vec_kind_c;
  logic [4:0]  vec_class_c;
  logic [1:0]  vec_vset_kind_c;
  logic [4:0]  vec_vset_uimm_c;
  logic [10:0] vec_vtypei_c;
  logic [4:0]  vec_vd_c, vec_vs1_c, vec_vs2_c;
  logic        vec_mask_en_c;
  logic [4:0]  vec_family_c;
  logic [3:0]  vec_op_c;
  logic [1:0]  vec_form_c;
  logic [3:0]  vec_lsu_mode_c;
  logic        vec_lsu_we_c;
  logic [2:0]  vec_eew_sew_c;
  logic [63:0] vec_imm_c;


  always_comb begin
    vec_legal_c     = 1'b0;
    vec_f6_c        = fetch_out_bits[31:26];
    vec_f3_c        = fetch_out_bits[14:12];
    vec_kind_c      = 3'd0;
    vec_class_c     = 5'd16;   // VOP_VSET
    vec_vset_kind_c = 2'd0;
    vec_vset_uimm_c = 5'd0;
    vec_vtypei_c    = 11'd0;
    vec_vd_c        = fetch_out_bits[11:7];
    vec_vs1_c       = fetch_out_bits[19:15];
    vec_vs2_c       = fetch_out_bits[24:20];
    vec_mask_en_c   = 1'b0;
    vec_family_c    = 5'd0;
    vec_op_c        = 4'd0;
    vec_form_c      = 2'd0;
    vec_lsu_mode_c  = 4'd0;
    vec_lsu_we_c    = 1'b0;
    vec_eew_sew_c   = 3'd3;
    vec_imm_c       = 64'd0;
    if (!fetch_insn16) begin
      case (fetch_out_bits[6:0])
        mosaic_pkg::OP_V: begin
          if (vec_f3_c == 3'b111) begin
            // ---------------------------------------------------- vset{i}vl{i}
            vec_kind_c  = 3'd0;
            vec_class_c = 5'd16;   // VOP_VSET
            if (fetch_out_bits[31] == 1'b0) begin
              // vsetvli rd, rs1, vtypei: vtypei = insn[30:20].
              vec_vset_kind_c = 2'd0;
              vec_vtypei_c    = fetch_out_bits[30:20];
              vec_legal_c     = 1'b1;
            end else if (fetch_out_bits[31:30] == 2'b11) begin
              // vsetivli rd, uimm, zimm: AVL = uimm, vtypei = zimm[9:0].
              vec_vset_kind_c = 2'd1;
              vec_vset_uimm_c = fetch_out_bits[19:15];
              vec_vtypei_c    = {1'b0, fetch_out_bits[29:20]};
              vec_legal_c     = 1'b1;
            end else if (fetch_out_bits[31:30] == 2'b10) begin
              // vsetvl rd, rs1, rs2: the vtype argument is x[rs2].
              vec_vset_kind_c = 2'd2;
              vec_legal_c     = 1'b1;
            end
          end else if ((vec_f3_c == 3'b000) || (vec_f3_c == 3'b100) ||
                       (vec_f3_c == 3'b011)) begin
            // -------------------------------------- OPIVV / OPIVX / OPIVI
            // The integer families whose encodings live in OPIVV (000),
            // OPIVX (100) and OPIVI (011), from riscv-opcodes' `rv_v`
            // extension: add/sub, logic, min/max, the mask-producing compares,
            // the saturating adds/subs, the shifts, the narrowing forms,
            // gathers, slides and widening reductions. Reserved forms still
            // fall through rather than being mapped to a plausible operation.
            vec_kind_c   = 3'd1;
            vec_class_c  = 5'd0;   // VOP_IVV
            vec_mask_en_c = !fetch_out_bits[25];
            vec_form_c   = (vec_f3_c == 3'b000) ? 2'd0
                         : (vec_f3_c == 3'b100) ? 2'd1 : 2'd2;
            case (vec_f6_c)
              6'b000000: begin vec_family_c = 5'd0; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vadd
              6'b000010: begin                                                                 // vsub
                if (vec_form_c != 2'd2) begin
                  vec_family_c = 5'd0; vec_op_c = 4'd1; vec_legal_c = 1'b1;
                end
              end
              6'b000011: if (vec_form_c != 2'd0) begin                                          // vrsub.vx/vi
                vec_family_c = 5'd0; vec_op_c = 4'd2; vec_legal_c = 1'b1;
              end
              6'b000001: if (vec_form_c != 2'd2) begin                                          // vandn (Zvbb)
                vec_family_c = 5'd6; vec_op_c = 4'd4; vec_legal_c = 1'b1;
              end
              6'b000100: if (vec_form_c != 2'd2) begin vec_family_c = 5'd7; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vminu
              6'b000101: if (vec_form_c != 2'd2) begin vec_family_c = 5'd7; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vmin
              6'b000110: if (vec_form_c != 2'd2) begin vec_family_c = 5'd7; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vmaxu
              6'b000111: if (vec_form_c != 2'd2) begin vec_family_c = 5'd7; vec_op_c = 4'd3; vec_legal_c = 1'b1; end  // vmax
              6'b001001: begin vec_family_c = 5'd6; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vand
              6'b001010: begin vec_family_c = 5'd6; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vor
              6'b001011: begin vec_family_c = 5'd6; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vxor
              6'b001100: begin                                                                // vrgather.vv/vx/vi
                vec_family_c = 5'd13; vec_op_c = 4'd0; vec_class_c = 5'd9; vec_legal_c = 1'b1;
              end
              6'b001110: if (vec_form_c != 2'd0) begin                                          // vslideup.vx/vi
                vec_family_c = 5'd12; vec_op_c = 4'd0; vec_class_c = 5'd9; vec_legal_c = 1'b1;
              end
              6'b001111: if (vec_form_c != 2'd0) begin                                          // vslidedown.vx/vi
                vec_family_c = 5'd12; vec_op_c = 4'd1; vec_class_c = 5'd9; vec_legal_c = 1'b1;
              end
              6'b011000, 6'b011001, 6'b011010, 6'b011011,
              6'b011100, 6'b011101, 6'b011110, 6'b011111: begin                                // vmseq..vmsgt
                if (vec_form_c != 2'd2) begin
                  vec_family_c = 5'd8; vec_op_c = {1'b0, vec_f6_c[2:0]}; vec_class_c = 5'd7;
                  vec_legal_c  = 1'b1;
                end
              end
              6'b100000: if (vec_form_c != 2'd2) begin vec_family_c = 5'd9; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vsaddu
              6'b100001: if (vec_form_c != 2'd2) begin vec_family_c = 5'd9; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vsadd
              6'b100010: if (vec_form_c != 2'd2) begin vec_family_c = 5'd9; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vssubu
              6'b100011: if (vec_form_c != 2'd2) begin vec_family_c = 5'd9; vec_op_c = 4'd3; vec_legal_c = 1'b1; end  // vssub
              6'b100101: begin vec_family_c = 5'd4; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vsll.vv/vx/vi
              6'b101000: begin vec_family_c = 5'd4; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vsrl.vv/vx/vi
              6'b101001: begin vec_family_c = 5'd4; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vsra.vv/vx/vi
              6'b010100: begin                                                                  // vror (Zvbb, vv/vx/vi)
                vec_family_c = 5'd4; vec_op_c = 4'd4; vec_legal_c = 1'b1;
              end
              6'b010101: if (vec_form_c != 2'd2) begin                                          // vrol (Zvbb, vv/vx)
                vec_family_c = 5'd4; vec_op_c = 4'd3; vec_legal_c = 1'b1;
              end
              6'b110101: begin                                                                  // vwsll (Zvbb, vv/vx/vi)
`ifdef MOSAIC_MUTANT_ZVBB_WIDE_OK
                // NEGATIVE CONTROL: the widening shift is given the plain
                // integer class, so the descriptor no longer sees a 2*SEW
                // destination and refuses to trap an over-wide one.
                vec_family_c = 5'd1; vec_op_c = 4'd4; vec_class_c = 5'd0; vec_legal_c = 1'b1;
`else
                vec_family_c = 5'd1; vec_op_c = 4'd4; vec_class_c = 5'd3; vec_legal_c = 1'b1;
`endif
              end
              6'b110000: if (vec_form_c == 2'd0) begin                                          // vwredsumu.vs
                vec_family_c = 5'd16; vec_op_c = 4'd0; vec_class_c = 5'd6; vec_legal_c = 1'b1;
              end
              6'b110001: if (vec_form_c == 2'd0) begin                                          // vwredsum.vs
                vec_family_c = 5'd16; vec_op_c = 4'd1; vec_class_c = 5'd6; vec_legal_c = 1'b1;
              end
              default: ;
            endcase
            if (vec_form_c == 2'd2) begin
              // Arithmetic immediates are signed; shifts and permutation
              // indices are unsigned five-bit immediates.
              vec_imm_c = {{59{fetch_out_bits[19]}}, fetch_out_bits[19:15]};
              if ((vec_family_c == 5'd4) || (vec_family_c == 5'd12) ||
                  (vec_family_c == 5'd13)) begin
                vec_imm_c = {59'd0, fetch_out_bits[19:15]};
              end
              if ((vec_family_c == 5'd4) && (vec_op_c == 4'd4)) begin
                // vror.vi (Zvbb): its shift amount is a 6-bit zimm formed from
                // the low bit of the funct6 field and the rs1 field,
                // zimm6 = {insn[26], insn[19:15]}, zero-extended.
                vec_imm_c = {58'd0, fetch_out_bits[26], fetch_out_bits[19:15]};
              end
            end
          end else if ((vec_f3_c == 3'b010) || (vec_f3_c == 3'b110)) begin
            // ------------------------------------------------ OPMVV / OPMVX
            // The families whose encodings live in OPMVV (010, vector-vector)
            // and OPMVX (110, vector-scalar), from riscv-opcodes' `rv_v`
            // extension: the integer multiply and its widening forms, the
            // widening integer add/sub, the fractional saturating add/sub, the
            // integer reductions, vcompress.vm, and the two mask families. Only
            // the operations and forms with delivered unit-level evidence are
            // decoded; everything else (divide/remainder, the
            // multiply-accumulate forms, the `.wv`/`.wx` mixtures, viota/vid,
            // vzext/vsext, vmv.x.s, the mask-logical vm=0 encodings) falls
            // through to `default` and is refused rather than mapped to
            // something plausible.
            vec_kind_c    = 3'd1;
            vec_form_c    = (vec_f3_c == 3'b010) ? 2'd0 : 2'd1;  // .vv / .vx
            vec_mask_en_c = !fetch_out_bits[25];
            if (vec_f3_c == 3'b010) begin
              if (vec_f6_c == 6'b010100) begin
                // vmsbf.m / vmsof.m / vmsif.m. rs1 = 1/2/3 names the operation;
                // vm selects the masked form (v0.t).
                vec_class_c = 5'd8;              // VOP_VMASKMV
                case (fetch_out_bits[19:15])
                  5'd1: begin vec_family_c = 5'd11; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vmsbf
                  5'd2: begin vec_family_c = 5'd11; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vmsof
                  5'd3: begin vec_family_c = 5'd11; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vmsif
                  default: ;
                endcase
              end else if (vec_f6_c == 6'b010010) begin
                // Zvbb integer bit-manipulation group (OPMVV funct6 0x12): the
                // rs1 field names the operation -- it is not a register for
                // these encodings, which is why only the .vv form (form = 0,
                // uses_rs1 = false) decodes. A reserved id falls through to
                // `default`, leaves `vec_legal_c` low and is refused as an
                // illegal instruction rather than executed as the nearest
                // defined operation.
                vec_class_c  = 5'd0;             // VOP_IVV
                vec_family_c = 5'd4;             // the ALU's SHIFT family
                case (fetch_out_bits[19:15])
                  5'h08: begin vec_op_c = 4'd6;  vec_legal_c = 1'b1; end  // vbrev8
                  5'h09: begin vec_op_c = 4'd7;  vec_legal_c = 1'b1; end  // vrev8
                  5'h0A: begin vec_op_c = 4'd5;  vec_legal_c = 1'b1; end  // vbrev
                  5'h0C: begin vec_op_c = 4'd8;  vec_legal_c = 1'b1; end  // vclz
                  5'h0D: begin vec_op_c = 4'd9;  vec_legal_c = 1'b1; end  // vctz
                  5'h0E: begin vec_op_c = 4'd10; vec_legal_c = 1'b1; end  // vcpop
                  default: ;   // reserved id: the whole encoding stays illegal
                endcase
              end else if ((vec_f6_c >= 6'b011000) && (vec_f6_c <= 6'b011111) &&
                           fetch_out_bits[25]) begin
                // vmand/vmnand/vmandn/vmxor/vmor/vmnor/vmorn/vmxnor. Mask-register
                // logical ops are always unmasked: the vm=0 encodings are
                // reserved, so only vm=1 decodes.
                vec_class_c  = 5'd7;             // VOP_VMASK
                vec_family_c = 5'd10;
                vec_legal_c  = 1'b1;
                case (vec_f6_c)
                  6'b011000: vec_op_c = 4'd6;    // vmandn
                  6'b011001: vec_op_c = 4'd0;    // vmand
                  6'b011010: vec_op_c = 4'd2;    // vmor
                  6'b011011: vec_op_c = 4'd4;    // vmxor
                  6'b011100: vec_op_c = 4'd7;    // vmorn
                  6'b011101: vec_op_c = 4'd1;    // vmnand
                  6'b011110: vec_op_c = 4'd3;    // vmnor
                  default:   vec_op_c = 4'd5;    // vmxnor
                endcase
              end else if (vec_f6_c <= 6'b000111) begin
                // The integer reductions (funct6 000000..000111). The result
                // lands in vd[0]; the descriptor's VOP_VRED forbids any overlap
                // with a source group.
                vec_class_c  = 5'd6;             // VOP_VRED
                vec_family_c = 5'd15;
                vec_legal_c  = 1'b1;
                case (vec_f6_c)
                  6'b000000: vec_op_c = 4'd0;    // vredsum
                  6'b000001: vec_op_c = 4'd5;    // vredand
                  6'b000010: vec_op_c = 4'd6;    // vredor
                  6'b000011: vec_op_c = 4'd7;    // vredxor
                  6'b000100: vec_op_c = 4'd3;    // vredminu
                  6'b000101: vec_op_c = 4'd4;    // vredmin
                  6'b000110: vec_op_c = 4'd1;    // vredmaxu
                  default:   vec_op_c = 4'd2;    // vredmax
                endcase
              end else if ((vec_f6_c == 6'b010111) && fetch_out_bits[25]) begin
                // vcompress.vm (always unmasked; the vm=0 encoding is reserved).
                vec_class_c  = 5'd9;             // VOP_VSLIDE
                vec_family_c = 5'd14;
                vec_op_c     = 4'd0;
                vec_legal_c  = 1'b1;
              end
            end
            // The multiply, widening and fractional families are encoded in
            // both OPMVV (.vv) and OPMVX (.vx); their operation mapping is the
            // same for either form.
            case (vec_f6_c)
              6'b001000: begin vec_family_c = 5'd9; vec_op_c = 4'd4; vec_legal_c = 1'b1; end  // vaaddu
              6'b001001: begin vec_family_c = 5'd9; vec_op_c = 4'd5; vec_legal_c = 1'b1; end  // vaadd
              6'b001010: begin vec_family_c = 5'd9; vec_op_c = 4'd6; vec_legal_c = 1'b1; end  // vasubu
              6'b001011: begin vec_family_c = 5'd9; vec_op_c = 4'd7; vec_legal_c = 1'b1; end  // vasub
              6'b100100: begin vec_family_c = 5'd2; vec_op_c = 4'd2; vec_class_c = 5'd1; vec_legal_c = 1'b1; end  // vmulhu
              6'b100101: begin vec_family_c = 5'd2; vec_op_c = 4'd0; vec_class_c = 5'd1; vec_legal_c = 1'b1; end  // vmul
              6'b100110: begin vec_family_c = 5'd2; vec_op_c = 4'd3; vec_class_c = 5'd1; vec_legal_c = 1'b1; end  // vmulhsu
              6'b100111: begin vec_family_c = 5'd2; vec_op_c = 4'd1; vec_class_c = 5'd1; vec_legal_c = 1'b1; end  // vmulh
              6'b110000: begin vec_family_c = 5'd1; vec_op_c = 4'd0; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwaddu
              6'b110001: begin vec_family_c = 5'd1; vec_op_c = 4'd1; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwadd
              6'b110010: begin vec_family_c = 5'd1; vec_op_c = 4'd2; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwsubu
              6'b110011: begin vec_family_c = 5'd1; vec_op_c = 4'd3; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwsub
              6'b110100: begin vec_family_c = 5'd1; vec_op_c = 4'd5; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwaddu.wv/wx
              6'b110101: begin vec_family_c = 5'd1; vec_op_c = 4'd6; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwadd.wv/wx
              6'b110110: begin vec_family_c = 5'd1; vec_op_c = 4'd7; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwsubu.wv/wx
              6'b110111: begin vec_family_c = 5'd1; vec_op_c = 4'd8; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwsub.wv/wx
              6'b111000: begin vec_family_c = 5'd3; vec_op_c = 4'd0; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwmulu
              6'b111010: begin vec_family_c = 5'd3; vec_op_c = 4'd1; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwmulsu
              6'b111011: begin vec_family_c = 5'd3; vec_op_c = 4'd2; vec_class_c = 5'd3; vec_legal_c = 1'b1; end  // vwmul
              default: ;
            endcase
          end else if ((vec_f3_c == 3'b001) || (vec_f3_c == 3'b101)) begin
            // --------------------------------------- OPFVV / OPFVF (I-055)
            // The vector floating-point instructions, from riscv-opcodes'
            // `rv_v` extension (its `vf*` lines) and the ratified V text. The
            // family/op numbers are mosaic_vec_fp's own table, decoded here as
            // the encoding's *structure*; legality against vtype is the
            // descriptor's decision at the ROB head, and the unit's own
            // capability gate refuses a family it does not implement.
            //
            // funct3 001 = OPFVV (.vv, vector-vector) and 101 = OPFVF (.vf,
            // vector-scalar, the scalar operand f[rs1], read through the FP
            // rename map). An FP vector instruction carries *no* rounding-mode
            // field: the dynamic `frm` applies, except the fixed-`rtz`
            // conversions and the fixed round-to-odd narrowing form. So the
            // operation is selected by the funct6 alone, except the groups
            // whose rs1 field names an operation -- the conversion group
            // (funct6 0x12) and the unary group (0x13) -- for which the .vv
            // form (uses_rs1 = false) is the only legal one.
            //
            // Deliberately refused (they fall to `default`): the reserved
            // selectors inside the 0x12/0x13 groups, the OPFVF encodings of
            // 0x13, every reserved merge/move form (an OPFVV 0x17 with vm=0, an
            // OPFVF 0x17, a vfmv.v.f with vs2 != 0, any vm=0 scalar move,
            // vfmv.f.s with rs1 != 0, vfmv.s.f with vs2 != 0), and the two
            // widening reductions' OPFVF encodings. None of those is a defined
            // instruction, so none is advertised.
            vec_kind_c    = 3'd4;
            vec_class_c   = VOPC_VFP;
            vec_form_c    = (vec_f3_c == 3'b101) ? 2'd1 : 2'd0;
            vec_mask_en_c = !fetch_out_bits[25];
            case (vec_f6_c)
              6'b000000: begin vec_family_c = VECFP_ELEM; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfadd
              6'b000001: if (vec_f3_c == 3'b001) begin  // vfredusum.vs
                vec_family_c = VECFP_REDSUM; vec_op_c = 4'd1; vec_class_c = VOPC_VFPRED; vec_legal_c = 1'b1;
              end
              6'b000010: begin vec_family_c = VECFP_ELEM; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vfsub
              6'b000011: if (vec_f3_c == 3'b001) begin  // vfredosum.vs
                vec_family_c = VECFP_REDSUM; vec_op_c = 4'd0; vec_class_c = VOPC_VFPRED; vec_legal_c = 1'b1;
              end
              6'b000100: begin vec_family_c = VECFP_MINMAX; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfmin
              6'b000101: if (vec_f3_c == 3'b001) begin  // vfredmin.vs
                vec_family_c = VECFP_REDMINMAX; vec_op_c = 4'd0; vec_class_c = VOPC_VFPRED; vec_legal_c = 1'b1;
              end
              6'b000110: begin vec_family_c = VECFP_MINMAX; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vfmax
              6'b000111: if (vec_f3_c == 3'b001) begin  // vfredmax.vs
                vec_family_c = VECFP_REDMINMAX; vec_op_c = 4'd1; vec_class_c = VOPC_VFPRED; vec_legal_c = 1'b1;
              end
              6'b001000: begin vec_family_c = VECFP_SGNJ; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfsgnj
              6'b001001: begin vec_family_c = VECFP_SGNJ; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vfsgnjn
              6'b001010: begin vec_family_c = VECFP_SGNJ; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vfsgnjx
              6'b001110: if (vec_f3_c == 3'b101) begin
                vec_family_c = VECFP_MISC; vec_op_c = 4'd7;
                vec_class_c = 5'd9; vec_legal_c = 1'b1;  // vfslide1up.vf
              end
              6'b001111: if (vec_f3_c == 3'b101) begin
                vec_family_c = VECFP_MISC; vec_op_c = 4'd8;
                vec_class_c = 5'd9; vec_legal_c = 1'b1;  // vfslide1down.vf
              end
              6'b010010: begin
                // The narrowing/widening conversion group: funct6 0x12 with the
                // rs1 field naming the operation (rv_v's `vfcvt`/`vfwcvt`/
                // `vfncvt` lines). The selector is *not* the operation id: the
                // ids mosaic_vec_fp's table uses are dense (0..4 ordinary,
                // 5/6 rtz, 7 round-to-odd) while the selector has reserved
                // gaps (0x04/0x05, 0x0D), so each group is remapped below
                // rather than sliced. Every conversion exists in the .vv form
                // only: the OPFVF encodings of this funct6 are reserved, so
                // the whole arm is guarded to funct3 001.
                if (vec_f3_c == 3'b001) begin
                  case (vec_vs1_c)
                  5'h00: begin vec_family_c = VECFP_CVT; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfcvt.xu.f.v
                  5'h01: begin vec_family_c = VECFP_CVT; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vfcvt.x.f.v
                  5'h02: begin vec_family_c = VECFP_CVT; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vfcvt.f.xu.v
                  5'h03: begin vec_family_c = VECFP_CVT; vec_op_c = 4'd3; vec_legal_c = 1'b1; end  // vfcvt.f.x.v
                  5'h06: begin vec_family_c = VECFP_CVT; vec_op_c = 4'd4; vec_legal_c = 1'b1; end  // vfcvt.rtz.xu.f.v
                  5'h07: begin vec_family_c = VECFP_CVT; vec_op_c = 4'd5; vec_legal_c = 1'b1; end  // vfcvt.rtz.x.f.v
                  5'h08, 5'h09, 5'h0A, 5'h0B, 5'h0C, 5'h0E, 5'h0F: begin  // vfwcvt.*
                    // 0x08..0x0C name the five ordinary widening forms, whose
                    // ids are 0..4; 0x0E/0x0F name the two fixed-rtz forms, ids
                    // 5/6. The reserved selectors 0x0D and 0x04/0x05 never take
                    // this branch.
                    vec_family_c = VECFP_WIDE; vec_class_c = VOPC_VFPWIDE;
`ifdef MOSAIC_CORE_MUTANT_VEC_HALF_SEL_RAW
                    // NEGATIVE CONTROL: the pre-fix expression, restored
                    // verbatim -- the raw low selector bits are the operation
                    // id for the ordinary forms, so 0x08..0x0C name ids 8..12
                    // (outside the table) and the widening .f.f form (0x0C) is
                    // refused instead of executing as id 4.
                    vec_op_c = (vec_vs1_c == 5'h0E) ? 4'd5
                             : (vec_vs1_c == 5'h0F) ? 4'd6
                             : vec_vs1_c[3:0];
`else
                    vec_op_c = (vec_vs1_c == 5'h0E) ? 4'd5
                             : (vec_vs1_c == 5'h0F) ? 4'd6
                             : (vec_vs1_c[3:0] - 4'd8);   // 0x08..0x0C -> 0..4
`endif
                    vec_legal_c = 1'b1;
                  end
                  5'h10, 5'h11, 5'h12, 5'h13, 5'h14, 5'h15, 5'h16, 5'h17: begin  // vfncvt.*
                    // 0x10..0x14 name the five ordinary narrowing forms, ids
                    // 0..4; 0x16/0x17 name the two fixed-rtz forms, ids 5/6;
                    // 0x15 is the round-to-odd narrowing conversion, id 7.
                    vec_family_c = VECFP_NARROW; vec_class_c = VOPC_VNARROW;
`ifdef MOSAIC_CORE_MUTANT_VEC_HALF_SEL_RAW
                    // NEGATIVE CONTROL: raw selector as the id, so 0x16/0x17
                    // name 6/7 -- 7 falls off the table's end and 6 answers the
                    // wrong rtz form (x instead of xu), and 0x15 answers the
                    // wrong rtz form too instead of the round-to-odd id.
                    vec_op_c = vec_vs1_c[3:0];
`else
                    vec_op_c = (vec_vs1_c == 5'h16) ? 4'd5
                             : (vec_vs1_c == 5'h17) ? 4'd6
                             : (vec_vs1_c == 5'h15) ? 4'd7
                             : vec_vs1_c[3:0];           // 0x10..0x14 -> 0..4
`endif
                    vec_legal_c = 1'b1;
                  end
                  default: ;   // the reserved selectors (0x04/0x05, 0x0D, ...)
                endcase
                end
              end
              6'b011000: begin vec_family_c = VECFP_CMP; vec_op_c = 4'd0; vec_class_c = 5'd7; vec_legal_c = 1'b1; end  // vmfeq
              6'b011001: begin vec_family_c = VECFP_CMP; vec_op_c = 4'd3; vec_class_c = 5'd7; vec_legal_c = 1'b1; end  // vmfle
              6'b011011: begin vec_family_c = VECFP_CMP; vec_op_c = 4'd2; vec_class_c = 5'd7; vec_legal_c = 1'b1; end  // vmflt
              6'b011100: begin vec_family_c = VECFP_CMP; vec_op_c = 4'd1; vec_class_c = 5'd7; vec_legal_c = 1'b1; end  // vmfne
              6'b011101: if (vec_f3_c == 3'b101) begin  // vmfgt.vf (no .vv)
                vec_family_c = VECFP_CMP; vec_op_c = 4'd4; vec_class_c = 5'd7; vec_legal_c = 1'b1;
              end
              6'b011111: if (vec_f3_c == 3'b101) begin  // vmfge.vf (no .vv)
                vec_family_c = VECFP_CMP; vec_op_c = 4'd5; vec_class_c = 5'd7; vec_legal_c = 1'b1;
              end
              6'b100000: begin vec_family_c = VECFP_ELEM; vec_op_c = 4'd4; vec_legal_c = 1'b1; end  // vfdiv
              6'b100001: if (vec_f3_c == 3'b101) begin  // vfrdiv.vf
                vec_family_c = VECFP_ELEM; vec_op_c = 4'd5; vec_legal_c = 1'b1;
              end
              6'b100100: begin vec_family_c = VECFP_ELEM; vec_op_c = 4'd3; vec_legal_c = 1'b1; end  // vfmul
              6'b110001: if (vec_f3_c == 3'b001) begin  // vfwredusum.vs
                vec_family_c = VECFP_REDWIDE; vec_op_c = 4'd1; vec_class_c = VOPC_VFPRED; vec_legal_c = 1'b1;
              end
              6'b110011: if (vec_f3_c == 3'b001) begin  // vfwredosum.vs
                vec_family_c = VECFP_REDWIDE; vec_op_c = 4'd0; vec_class_c = VOPC_VFPRED; vec_legal_c = 1'b1;
              end
              6'b100111: if (vec_f3_c == 3'b101) begin  // vfrsub.vf
                vec_family_c = VECFP_ELEM; vec_op_c = 4'd2; vec_legal_c = 1'b1;
              end
              // -------- the fused multiply-accumulate group (rv_v, funct6
              // 1010xx / 1011xx). Family 11, whose table has the accumulate
              // forms at ops 0..3 (the old destination element is the addend)
              // and the madd forms at ops 4..7; the low two selector bits pick
              // the sign variant in both form groups. Both the .vv and the .vf
              // form exist for all eight; the scalar of a .vf is f[rs1].
              6'b101000: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd4; vec_legal_c = 1'b1; end  // vfmadd
              6'b101001: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd5; vec_legal_c = 1'b1; end  // vfnmadd
              6'b101010: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd6; vec_legal_c = 1'b1; end  // vfmsub
              6'b101011: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd7; vec_legal_c = 1'b1; end  // vfnmsub
              6'b101100: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfmacc
              6'b101101: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd1; vec_legal_c = 1'b1; end  // vfnmacc
              6'b101110: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd2; vec_legal_c = 1'b1; end  // vfmsac
              6'b101111: begin vec_family_c = VECFP_FMA; vec_op_c = 4'd3; vec_legal_c = 1'b1; end  // vfnmsac
              // -------- the widening arithmetic group (family 14): SEW=32
              // only at the unit (2*SEW = ELEN), destination 2*SEW / EMUL
              // 2*LMUL (VOPC_VFPWIDE). 110000/110010 are the narrow-source
              // add/sub (vs2 narrow), 110100/110110 the .w forms (vs2 already
              // wide), 111000 the multiply; each in its .vv and .vf shape.
              6'b110000: begin vec_family_c = VECFP_WIDEARITH; vec_op_c = 4'd0;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwadd.vv/vf
              6'b110010: begin vec_family_c = VECFP_WIDEARITH; vec_op_c = 4'd1;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwsub.vv/vf
              6'b110100: begin vec_family_c = VECFP_WIDEARITH; vec_op_c = 4'd3;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwadd.wv/wf
              6'b110110: begin vec_family_c = VECFP_WIDEARITH; vec_op_c = 4'd4;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwsub.wv/wf
              6'b111000: begin vec_family_c = VECFP_WIDEARITH; vec_op_c = 4'd2;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwmul.vv/vf
              // -------- the widening fused accumulate group (family 12):
              // 111100..111111, ops 0..3, .vv and .vf, destination 2*SEW.
              6'b111100: begin vec_family_c = VECFP_WIDEFMA; vec_op_c = 4'd0;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwmacc
              6'b111101: begin vec_family_c = VECFP_WIDEFMA; vec_op_c = 4'd1;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwnmacc
              6'b111110: begin vec_family_c = VECFP_WIDEFMA; vec_op_c = 4'd2;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwmsac
              6'b111111: begin vec_family_c = VECFP_WIDEFMA; vec_op_c = 4'd3;
                               vec_class_c = VOPC_VFPWIDE; vec_legal_c = 1'b1; end  // vfwnmsac
              // -------- the unary group (funct6 0x13): the vs1 field names the
              // operation, so only the .vv form exists -- the OPFVF encodings
              // of this funct6 are reserved. Reserved selectors stay illegal.
              6'b010011: if (vec_f3_c == 3'b001) begin
                case (vec_vs1_c)
                  5'h00: begin vec_family_c = VECFP_SQRT; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfsqrt.v
                  5'h04: begin vec_family_c = VECFP_MISC; vec_op_c = 4'd6; vec_legal_c = 1'b1; end  // vfrsqrt7.v
                  5'h05: begin vec_family_c = VECFP_MISC; vec_op_c = 4'd5; vec_legal_c = 1'b1; end  // vfrec7.v
                  5'h10: begin vec_family_c = VECFP_MISC; vec_op_c = 4'd0; vec_legal_c = 1'b1; end  // vfclass.v
                  default: ;   // reserved selector: the whole encoding stays illegal
                endcase
              end
              // -------- merge and splat (funct6 0x17, OPFVF only). The two
              // share the encoding: vfmerge.vfm is the masked form (vm = 0,
              // the v0.t form) and vfmv.v.f is vm = 1 with vs2 = v0. Both
              // take the FP scalar f[rs1]. The OPFVV encodings of this
              // funct6 are reserved, as is vm = 1 with vs2 != 0.
              6'b010111: begin
                if (vec_f3_c == 3'b101) begin
                  if (!fetch_out_bits[25]) begin
                    vec_family_c = VECFP_MISC; vec_op_c = 4'd1; vec_legal_c = 1'b1;  // vfmerge.vfm
                  end else if (vec_vs2_c == 5'd0) begin
                    vec_family_c = VECFP_MISC; vec_op_c = 4'd2; vec_legal_c = 1'b1;  // vfmv.v.f
                  end
                end
              end
              // -------- the scalar moves (funct6 0x10): always vm=1, one
              // register in, one register (or f register) out, independent of
              // LMUL. vfmv.f.s is OPFVV with rs1 = 0 and names f[rd]; vfmv.s.f
              // is OPFVF with vs2 = 0 and reads f[rs1]. Any other field
              // pattern in this funct6 is reserved.
              6'b010000: if (fetch_out_bits[25]) begin
                if ((vec_f3_c == 3'b001) && (vec_vs1_c == 5'd0)) begin
                  vec_family_c = VECFP_MISC; vec_op_c = 4'd4; vec_legal_c = 1'b1;  // vfmv.f.s
                  vec_class_c  = VOPC_VSPECIAL;
                end else if ((vec_f3_c == 3'b101) && (vec_vs2_c == 5'd0)) begin
                  vec_family_c = VECFP_MISC; vec_op_c = 4'd3; vec_legal_c = 1'b1;  // vfmv.s.f
                  vec_class_c  = VOPC_VSPECIAL;
                end
              end
              default: ;
            endcase
          end
        end
        mosaic_pkg::OP_LOAD_FP: begin
          // A vector load reuses the scalar FP load's opcode; funct3 carries the
          // element width and bits[31:26] are nf/mew/mop. Only unit-stride with
          // no fields (nf=0, mew=0, mop=00) is wired; funct3 010/011 are the
          // scalar flw/fld and are left to the FP arm below.
          if ((vec_f6_c == 6'd0) &&
              ((vec_f3_c == 3'b000) || (vec_f3_c == 3'b101) ||
               (vec_f3_c == 3'b110) || (vec_f3_c == 3'b111))) begin
            vec_kind_c     = 3'd2;
            vec_class_c    = 5'd13;  // VOP_VLOAD
            vec_lsu_mode_c = 4'd0;
            vec_lsu_we_c   = 1'b0;
            vec_mask_en_c  = !fetch_out_bits[25];
            vec_eew_sew_c  = (vec_f3_c == 3'b000) ? 3'd3
                           : (vec_f3_c == 3'b101) ? 3'd4
                           : (vec_f3_c == 3'b110) ? 3'd5 : 3'd6;
            vec_legal_c    = 1'b1;
          end
        end
        mosaic_pkg::OP_STORE_FP: begin
          if ((vec_f6_c == 6'd0) &&
              ((vec_f3_c == 3'b000) || (vec_f3_c == 3'b101) ||
               (vec_f3_c == 3'b110) || (vec_f3_c == 3'b111))) begin
            vec_kind_c     = 3'd3;
            vec_class_c    = 5'd14;  // VOP_VSTORE
            vec_lsu_mode_c = 4'd0;
            vec_lsu_we_c   = 1'b1;
            vec_mask_en_c  = !fetch_out_bits[25];
            vec_eew_sew_c  = (vec_f3_c == 3'b000) ? 3'd3
                           : (vec_f3_c == 3'b101) ? 3'd4
                           : (vec_f3_c == 3'b110) ? 3'd5 : 3'd6;
            vec_legal_c    = 1'b1;
          end
        end
        default: ;
      endcase
      // A reserved or unsupported OP-V encoding does not fall to the front
      // end's undecoded stop: the full standard core raises a precise
      // illegal-instruction trap for it. The word decodes as a vector macro
      // whose family no unit implements, so the engine refuses it during
      // launch resolution -- no VRF write, no memory request, no FPU request,
      // no flag -- and the trap is taken at the ROB head with the
      // instruction's own PC. The scalar FP load/store widths (funct3 010/011
      // on OP-LOAD-FP/OP-STORE-FP) are excluded: they belong to the FP arms
      // of the control decode below.
      if (!vec_legal_c &&
          ((fetch_out_bits[6:0] == mosaic_pkg::OP_V) ||
           (((fetch_out_bits[6:0] == mosaic_pkg::OP_LOAD_FP) ||
             (fetch_out_bits[6:0] == mosaic_pkg::OP_STORE_FP)) &&
            ((vec_f3_c == 3'b000) || (vec_f3_c == 3'b101) ||
             (vec_f3_c == 3'b110) || (vec_f3_c == 3'b111))))) begin
        vec_legal_c   = 1'b1;
        vec_kind_c    = 3'd4;
        vec_family_c  = 5'd31;   // no such family in mosaic_vec_fp's NFAM table
        vec_class_c   = VOPC_VFP;
        vec_form_c    = 2'd0;
        vec_mask_en_c = 1'b0;
      end
    end
  end

  // ------------------------------------------------------- Zicond decode (I-093)
  // czero.eqz/czero.nez (funct7 0000111, funct3 101/111 on OP) are recognised
  // here rather than in mosaic_decoder for exactly the reason WFI, SRET,
  // SFENCE.VMA, AMO, OP-FP and OP-V are: CASE=decode.rv64im_reserved owns the
  // decoder's reserved-encoding enumeration and pins every OP funct7 outside
  // {0000000, 0100000, 0000001} illegal for all funct3, so teaching the decoder
  // would falsify that case's reference model. The integration recognises the
  // two encodings it builds from the raw word, per decode lane, and leaves the
  // decoder's illegal set exactly as its owner asserts it.
  //
  // The operation is a normal dispatched ALU uop (uses_alu / alu_op), so it
  // flows through rename, issue, the cluster ALU, writeback and retire like any
  // other single-register-write instruction; `reg_write` carries the x0 discard
  // rule the way every other decode arm states it, so `czero.* x0, ...` is
  // handled by the machine's existing hardwired-zero path.
  // The funct3 equality is *inside* the predicate, not a later selection: a
  // funct7 0000111 match with any funct3 other than 101/111 (000..100, 110)
  // leaves `zicond_legal_c` low, so the decoder's illegal result stands and the
  // macro is refused rather than silently executed as eqz or nez. The case
  // core.zicond_program drives each of those six reserved funct3 values and
  // requires the illegal refusal.
  logic zicond_legal_c;
  logic zicond_nez_c;
`ifdef MOSAIC_CORE_MUTANT_ZICOND_FUNCT3
  // NEGATIVE CONTROL (I-093): the recognition drops the funct3 test, so a
  // funct7 0000111 match alone is treated as Zicond and a reserved funct3
  // executes as czero.eqz instead of being refused. CASE=core.zicond_program's
  // reserved-funct3 phases name the check it breaks.
  assign zicond_legal_c = (fetch_out_bits[6:0] == mosaic_pkg::OP_MUL_DIV) &&
                          (fetch_out_bits[31:25] == 7'b0000111);
`else
  assign zicond_legal_c = (fetch_out_bits[6:0] == mosaic_pkg::OP_MUL_DIV) &&
                          (fetch_out_bits[31:25] == 7'b0000111) &&
                          ((fetch_out_bits[14:12] == 3'b101) ||
                           (fetch_out_bits[14:12] == 3'b111));
`endif
  assign zicond_nez_c   = (fetch_out_bits[14:12] == 3'b111);

  // ------------------------------------------- I-093 scalar decode overlay
  // The RVA23 mandatory scalar groups the p1 profile needs but RV64IM does not
  // contain: B (Zba/Zbb/Zbs), Zimop/Zcmop, Zawrs, and the Zihintpause /
  // Zihintntl HINTs. They are recognised here rather than in mosaic_decoder for
  // exactly the reason Zicond, WFI, SRET, SFENCE.VMA, AMO, OP-FP and OP-V are:
  // CASE=decode.rv64im_reserved owns the decoder's reserved-encoding
  // enumeration, and every one of these encodings sits inside a class that case
  // pins illegal *in the decoder*. The integration recognises the exact
  // encodings it builds from the raw word and leaves the decoder's illegal set
  // exactly as its owner asserts it.
  //
  // Every encoding below was confirmed against riscv-opcodes (`rv_zba`,
  // `rv64_zba`, `rv_zbb`, `rv64_zbb`, `rv_zbs`, `rv64_zbs`, `rv_zihintntl`,
  // `rv_zimop`, `rv_zcmop`, `rv_zawrs`) and against the ratified extension text
  // in the RISC-V ISA manual (Zba/Zbb/Zbs v1.0.0, Zimop, Zcmop, Zawrs,
  // Zihintpause, Zihintntl), not from memory. The B operation encodings and the
  // MOP/WRS/HINT patterns are stated field by field so a reserved neighbour
  // falls out of the pattern rather than through it.
  //
  // The rule the whole block rests on: each arm is entered only by an exact
  // match, and every encoding that does not match leaves `dbuf_ctl_new` at
  // `dec_ctl_comb` -- which is the decoder's illegal constant for all of these
  // classes. A reserved neighbour therefore traps; it is never silently
  // executed as the nearest defined operation.

  // The bit fields the arms below read. Named once so an edit cannot read one
  // slice for one group and a different slice for another.
  logic [6:0]  bop_f7_c;
  logic [5:0]  bop_f6_c;
  logic [2:0]  bop_f3_c;
  logic [4:0]  bop_rs2_c;
  logic [6:0]  bop_op_c;
  assign bop_f7_c  = fetch_out_bits[31:25];
  assign bop_f6_c  = fetch_out_bits[31:26];
  assign bop_f3_c  = fetch_out_bits[14:12];
  assign bop_rs2_c = fetch_out_bits[24:20];
  assign bop_op_c  = fetch_out_bits[6:0];

  // B (Zba/Zbb/Zbs). One predicate with the operation it selected, the source
  // slots it uses, and the immediate it carries (the shift-immediate forms put
  // the 6-bit shamt in the immediate, which the machine's operand fold places
  // in the ALU's second slot -- see mosaic_dispatch's `alu_b` rule).
  logic                b_legal_c;
  mosaic_pkg::alu_op_e b_alu_c;
  logic                b_rs2_c;      // the second source is a register
  logic                b_imm_c;      // ... otherwise the immediate is the shamt
  logic [63:0]         b_immval_c;

  always_comb begin
    b_legal_c  = 1'b0;
    b_alu_c    = mosaic_pkg::ALU_ADD;
    b_rs2_c    = 1'b0;
    b_imm_c    = 1'b0;
    b_immval_c = 64'd0;
    if (bop_op_c == mosaic_pkg::OP_MUL_DIV) begin
      // R-type B operations all live on OP (0110011).
      case (bop_f7_c)
        7'b0010000: begin                                   // Zba sh1add/sh2add/sh3add
          b_rs2_c = 1'b1;
          case (bop_f3_c)
            3'b010: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH1ADD; end
            3'b100: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH2ADD; end
            3'b110: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH3ADD; end
            default: ;
          endcase
        end
        7'b0100000: begin                                   // Zbb andn/orn/xnor
          b_rs2_c = 1'b1;
          case (bop_f3_c)
            3'b111: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ANDN; end
            3'b110: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ORN;  end
            3'b100: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_XNOR; end
            default: ;
          endcase
        end
        7'b0000101: begin                                   // Zbb min/minu/max/maxu
          b_rs2_c = 1'b1;
          case (bop_f3_c)
            3'b100: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_MIN;  end
            3'b101: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_MINU; end
            3'b110: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_MAX;  end
            3'b111: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_MAXU; end
            default: ;
          endcase
        end
        7'b0110000: begin                                   // Zbb register rotates
          b_rs2_c = 1'b1;
          case (bop_f3_c)
            3'b001: begin
              b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ROL;
`ifdef MOSAIC_CORE_MUTANT_ROL_UNARY_ALIAS
              if (bop_rs2_c == '0) begin
                b_alu_c = mosaic_pkg::ALU_CLZ; b_rs2_c = 1'b0;
              end
`endif
            end
            3'b101: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ROR; b_rs2_c = 1'b1; end
            default: ;
          endcase
        end
        7'b0010100: begin                                   // Zbs bset
          if (bop_f3_c == 3'b001) begin
            b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BSET; b_rs2_c = 1'b1;
          end
        end
        7'b0100100: begin                                   // Zbs bclr/bext
          b_rs2_c = 1'b1;
          if (bop_f3_c == 3'b001)      begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BCLR; end
          else if (bop_f3_c == 3'b101) begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BEXT; end
        end
        7'b0110100: begin                                   // Zbs binv
          if (bop_f3_c == 3'b001) begin
            b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BINV; b_rs2_c = 1'b1;
          end
        end
        default: ;
      endcase
    end else if (bop_op_c == mosaic_pkg::OP_IMM) begin
      // Immediate B operations live on OP-IMM (0010011); their 6-bit shamt is
      // insn[25:20] and is zero-extended into the immediate, so shamt=63 is a
      // legal bit-63 index and is never confused with a reserved selector.
      case (bop_f6_c)
        6'b011000: begin                                    // Zbb rori
          if (bop_f3_c == 3'b101) begin
            b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_RORI; b_imm_c = 1'b1;
            b_immval_c = {58'd0, fetch_out_bits[25:20]};
          end
          if (bop_f3_c == 3'b001) begin
            case (fetch_out_bits[25:20])
              6'd0: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CLZ; end
              6'd1: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CTZ; end
              6'd2: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CPOP; end
              6'd4: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SEXT_B; end
              6'd5: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SEXT_H; end
              default: ;
            endcase
          end
        end
        6'b001010: begin                                    // Zbs bseti
          if (bop_f3_c == 3'b001) begin
            b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_BSETI; b_imm_c = 1'b1;
            b_immval_c = {58'd0, fetch_out_bits[25:20]};
          end
`ifdef MOSAIC_CORE_MUTANT_ORCB_RS2_IGNORED
          if (bop_f3_c == 3'b101) begin
`else
          if ((bop_f3_c == 3'b101) && (fetch_out_bits[25:20] == 6'd7)) begin
`endif
            b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ORC_B;
          end
        end
        6'b010010: begin                                    // Zbs bclri/bexti
          if (bop_f3_c == 3'b001) begin
            b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_BCLRI; b_imm_c = 1'b1;
            b_immval_c = {58'd0, fetch_out_bits[25:20]};
          end else if (bop_f3_c == 3'b101) begin
            b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_BEXTI; b_imm_c = 1'b1;
            b_immval_c = {58'd0, fetch_out_bits[25:20]};
          end
        end
        6'b011010: begin                                    // Zbs binvi, Zbb rev8
          if (bop_f3_c == 3'b001) begin
            b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_BINVI; b_imm_c = 1'b1;
            b_immval_c = {58'd0, fetch_out_bits[25:20]};
          end else if ((bop_f3_c == 3'b101) &&
                       (fetch_out_bits[31:20] == 12'h6B8)) begin
            b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_REV8;
          end
        end
        default: ;
      endcase
    end else if (bop_op_c == mosaic_pkg::OP_32) begin
      b_rs2_c = 1'b1;
      case (bop_f7_c)
        7'b0000100: begin
          if (bop_f3_c == 3'b000) begin
            b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ADD_UW;
          end else if ((bop_f3_c == 3'b100) && (bop_rs2_c == '0)) begin
            b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ZEXT_H; b_rs2_c = 1'b0;
          end
        end
        7'b0010000: begin
          case (bop_f3_c)
            3'b010: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH1ADD_UW; end
            3'b100: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH2ADD_UW; end
            3'b110: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH3ADD_UW; end
            default: ;
          endcase
        end
        7'b0110000: begin
          case (bop_f3_c)
            3'b001: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ROLW; end
            3'b101: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_RORW; end
            default: ;
          endcase
        end
        default: ;
      endcase
    end else if (bop_op_c == mosaic_pkg::OP_IMM_32) begin
      if ((bop_f6_c == 6'b000010) && (bop_f3_c == 3'b001)) begin   // Zba slli.uw
        b_legal_c  = 1'b1; b_alu_c = mosaic_pkg::ALU_SLLI_UW; b_imm_c = 1'b1;
        b_immval_c = {58'd0, fetch_out_bits[25:20]};
      end
`ifdef MOSAIC_CORE_MUTANT_RORIW_BIT5_LEGAL
      if (bop_f6_c == 6'b011000) begin
`else
      if (bop_f7_c == 7'b0110000) begin
`endif
        if (bop_f3_c == 3'b101) begin
          b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_RORIW; b_imm_c = 1'b1;
          b_immval_c = {59'd0, fetch_out_bits[24:20]};
        end else if (bop_f3_c == 3'b001) begin
          case (bop_rs2_c)
            5'd0: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CLZW; end
            5'd1: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CTZW; end
            5'd2: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CPOPW; end
            default: ;
          endcase
        end
      end
    end
  end

  // Zimop (MOP.R.N / MOP.RR.N) and Zawrs (wrs.nto / wrs.sto) share the SYSTEM
  // major opcode but sit on DIFFERENT funct3 slots: a MOP is funct3 100 with
  // bit31 set, while the ratified WRS encodings are funct3 000 --
  // wrs.nto = 0x00D00073 and wrs.sto = 0x01D00073 (funct12 0x00D / 0x01D,
  // rs1 = rd = 0). They are kept apart from the Zbs/B predicates above because
  // they are in a different major opcode, and from each other because a MOP
  // always has bit31 set while a WRS never does. A SYSTEM funct3-100 word
  // without bit31 (or with reserved MOP sub-fields) and a SYSTEM funct3-000
  // word that is not one of the two WRS encodings stay refused.
  localparam logic [11:0] WRS_NTO_F12 = 12'h00D;
  localparam logic [11:0] WRS_STO_F12 = 12'h01D;
  logic mop_c;
  logic wrs_c;
`ifdef MOSAIC_CORE_MUTANT_MOP_RESERVED_LEGAL
  // NEGATIVE CONTROL (I-093): the MOP pattern check is dropped, so any SYSTEM
  // funct3-100 word with bit31 set and bits29:28 clear is executed as a MOP
  // (writing zero) instead of the reserved sub-encodings being refused.
  // CASE=core.zimop_program's reserved phase names the check it breaks.
  assign mop_c = (bop_op_c == mosaic_pkg::OP_SYSTEM) && (bop_f3_c == 3'b100) &&
                 fetch_out_bits[31] && (fetch_out_bits[29:28] == 2'b00);
`else
  // MOP.R.N: bit31=1, bits29:28=00, bits25:22=0111. MOP.RR.N: bit31=1,
  // bits29:28=00, bit25=1. Together those are exactly the 40 encodings the
  // Zimop extension defines; anything else on this funct3 is reserved.
  assign mop_c = (bop_op_c == mosaic_pkg::OP_SYSTEM) && (bop_f3_c == 3'b100) &&
                 fetch_out_bits[31] && (fetch_out_bits[29:28] == 2'b00) &&
                 ((fetch_out_bits[25] && 1'b1) ||
                  ((!fetch_out_bits[25]) && (fetch_out_bits[24:22] == 3'b111)));
`endif
`ifdef MOSAIC_CORE_MUTANT_WRS_RESERVED_LEGAL
  // NEGATIVE CONTROL (I-093): the rs1/rd-all-zero requirement is dropped, so a
  // reserved WRS encoding executes instead of being refused.
  // CASE=core.zawrs_program's reserved phase names the check it breaks.
  assign wrs_c = (bop_op_c == mosaic_pkg::OP_SYSTEM) && (bop_f3_c == 3'b000) &&
                 ((fetch_out_bits[31:20] == WRS_NTO_F12) ||
                  (fetch_out_bits[31:20] == WRS_STO_F12));
`else
  assign wrs_c = (bop_op_c == mosaic_pkg::OP_SYSTEM) && (bop_f3_c == 3'b000) &&
                 ((fetch_out_bits[31:20] == WRS_NTO_F12) ||
                  (fetch_out_bits[31:20] == WRS_STO_F12)) &&
                 (fetch_out_bits[19:15] == 5'd0) && (fetch_out_bits[11:7] == 5'd0);
`endif

  // Zihintpause is `fence pred=W, succ=0, fm=0, rd=x0, rs1=x0` and Zihintntl is
  // the four `add x0, x0, x2..x5` HINTs (p1/pall/s1/all in the ratified
  // naming). Both are HINTs: they must execute (they must not trap) and must
  // have no architectural effect. Recognising them here and decoding them as a
  // no-op that reads no register separates HINT semantics from an unsupported
  // encoding, which is the plan's explicit requirement. The pause word is
  // matched exactly; the NTL predicate matches `add` with rd=rs1=x0 and
  // rs2 in {2,3,4,5}, so the neighbouring real `add rd, x0, x2` with rd != x0
  // is NOT a hint and still writes its destination.
  localparam logic [31:0] PAUSE_WORD = 32'h0100_000F;
  logic hint_c;
  logic ntl_c;
  assign ntl_c = (bop_op_c == mosaic_pkg::OP_MUL_DIV) && (bop_f7_c == 7'b0000000) &&
                 (bop_f3_c == 3'b000) && (fetch_out_bits[19:15] == 5'd0) &&
                 (fetch_out_bits[11:7] == 5'd0) &&
                 (bop_rs2_c >= 5'd2) && (bop_rs2_c <= 5'd5);
`ifdef MOSAIC_CORE_MUTANT_HINT_RD_IGNORED
  // NEGATIVE CONTROL (I-093): the NTL recognition drops the rd = x0 test, so
  // `add x5, x0, x2` -- a real add, not a HINT -- is executed as a no-op and
  // never writes x5. CASE=core.zihint_program's neighbouring-real-add check
  // names the check it breaks.
  assign hint_c = (fetch_out_bits == PAUSE_WORD) ||
                  ((bop_op_c == mosaic_pkg::OP_MUL_DIV) && (bop_f7_c == 7'b0000000) &&
                   (bop_f3_c == 3'b000) && (fetch_out_bits[19:15] == 5'd0) &&
                   (bop_rs2_c >= 5'd2) && (bop_rs2_c <= 5'd5));
`else
  assign hint_c = (fetch_out_bits == PAUSE_WORD) || ntl_c;
`endif

  // Zcmop: c.mop.N for odd N in 1..15, encoded in the reserved c.lui xN,0 space
  // (funct3 011, bit12=0, bits[11:7]=N with bit7=1, bits[6:2]=0, op=01). It
  // writes no register. Only a 16-bit delivery can match, so at a profile with
  // IALIGN 32 the predicate is unreachable -- which is correct, because c.mop.N
  // is a Zca instruction.
  logic cmop_c;
`ifdef MOSAIC_CORE_MUTANT_ZCMOP_EVEN_LEGAL
  // NEGATIVE CONTROL (I-093): the odd-N test is dropped, so the reserved even
  // c.mop code points execute instead of being refused.
  // CASE=core.zimop_program's Zcmop reserved phase names the check it breaks.
  assign cmop_c = fetch_insn16 && (fetch_out_bits[15:13] == 3'b011) &&
                  !fetch_out_bits[12] && !fetch_out_bits[11] &&
                  (fetch_out_bits[6:2] == 5'd0) && (fetch_out_bits[1:0] == 2'b01);
`else
  assign cmop_c = fetch_insn16 && (fetch_out_bits[15:13] == 3'b011) &&
                  !fetch_out_bits[12] && !fetch_out_bits[11] &&
                  fetch_out_bits[7] &&
                  (fetch_out_bits[6:2] == 5'd0) && (fetch_out_bits[1:0] == 2'b01);
`endif

  // --------------------------------------------- Zcb compressed decode (I-093)
  // The Zcb instructions are 16-bit encodings whose base-ISA equivalents are
  // all operations this machine already has: the byte/halfword loads and stores
  // (c.lbu/c.lhu/c.lh/c.sb/c.sh), the Zbb unary extensions and the one's
  // complement (c.zext.b/c.sext.b/c.zext.h/c.sext.h/c.not), the Zba word
  // extension (c.zext.w) and the M multiply (c.mul). They are recognised from
  // the raw 16-bit word here, per lane, for the same ownership reason every
  // other overlay arm is: mosaic_decoder's RV64C expansion treats each of these
  // encodings as reserved, and CASE=decode.rv64im_reserved owns the decoder's
  // reserved set. Each arm below produces the control word the existing path
  // consumes -- an ordinary MEM_LOAD/MEM_STORE macro for the memory forms, an
  // ordinary ALU uop for the register forms, and the ordinary MUL macro for
  // c.mul -- so no second datapath is introduced.
  //
  // Encodings, from the ratified Zcb text (riscv-isa-manual, src/unpriv/zcb.adoc,
  // "Zcb Extension for Additional Compressed Instructions"), cross-checked
  // against riscv-opcodes (`rv_zcb`, `rv64_zcb`) and LLVM's
  // RISCVInstrInfoZc.td:
  //
  //   c.lbu    C0  funct3=100  c[12:10]=000            rd'=c[4:2] rs1'=c[9:7]
  //   c.lhu    C0  funct3=100  c[12:10]=001  c[6]=0    rd'       rs1'
  //   c.lh     C0  funct3=100  c[12:10]=001  c[6]=1    rd'       rs1'
  //   c.sb     C0  funct3=100  c[12:10]=010            rs2'=c[4:2] rs1'
  //   c.sh     C0  funct3=100  c[12:10]=011  c[6]=0    rs2'      rs1'
  //   c.zext.b C1  funct3=100  c[12:10]=111  c[6:5]=11 c[4:2]=000
  //   c.sext.b C1  funct3=100  c[12:10]=111  c[6:5]=11 c[4:2]=001
  //   c.zext.h C1  funct3=100  c[12:10]=111  c[6:5]=11 c[4:2]=010
  //   c.sext.h C1  funct3=100  c[12:10]=111  c[6:5]=11 c[4:2]=011
  //   c.zext.w C1  funct3=100  c[12:10]=111  c[6:5]=11 c[4:2]=100
  //   c.not    C1  funct3=100  c[12:10]=111  c[6:5]=11 c[4:2]=101
  //   c.mul    C1  funct3=100  c[12:10]=111  c[6:5]=10 c[4:2]=rs2'
  //
  // The load/store immediate is *not* a plain slice of the encoding. The
  // ratified text states uimm[1] = encoding[5] and uimm[0] = encoding[6] for
  // c.lbu/c.sb (and uimm[1] = encoding[5], uimm[0] = 0 for the halfword forms),
  // which LLVM writes as `Inst{6-5} = imm{0,1}`. Reading the field as c[6:5] --
  // the obvious guess -- reverses the two bits and addresses the wrong byte, so
  // the concatenation below is the spec's order, not the field's.
  logic        zcb_ls_c;       // C0 funct3=100: the load/store group
  logic        zcb_ls_legal_c;
  logic        zcb_store_c;
  logic        zcb_signed_c;
  logic [2:0]  zcb_size_c;
  logic [63:0] zcb_off_c;
  logic [4:0]  zcb_rs1_c;
  logic [4:0]  zcb_rsd_c;

  assign zcb_ls_c  = fetch_insn16 && (fetch_out_bits[1:0] == 2'b00) &&
                     (fetch_out_bits[15:13] == 3'b100);
  // The compressed register fields name x8..x15 (the C "primed" set).
  assign zcb_rs1_c = {2'b01, fetch_out_bits[9:7]};
  assign zcb_rsd_c = {2'b01, fetch_out_bits[4:2]};

  always_comb begin
    zcb_ls_legal_c = 1'b0;
    zcb_store_c    = 1'b0;
    zcb_signed_c   = 1'b0;
    zcb_size_c     = mosaic_pkg::SZ_BYTE;
    zcb_off_c      = 64'd0;
    if (zcb_ls_c) begin
      case (fetch_out_bits[12:10])
        3'b000: begin                                  // c.lbu
          zcb_ls_legal_c = 1'b1;
          zcb_size_c     = mosaic_pkg::SZ_BYTE;
          zcb_signed_c   = 1'b0;
`ifdef MOSAIC_CORE_MUTANT_ZCB_UIMM_SWAP
          // NEGATIVE CONTROL (I-093): the byte immediate is read as the plain
          // field slice c[6:5] instead of the spec's uimm[1]=c[5], uimm[0]=c[6],
          // so c.lbu/c.sb address the wrong byte. CASE=core.zcb_program's first
          // c.lbu names the check it breaks.
          zcb_off_c = {62'd0, fetch_out_bits[6], fetch_out_bits[5]};
`else
          zcb_off_c = {62'd0, fetch_out_bits[5], fetch_out_bits[6]};
`endif
        end
        3'b001: begin                                  // c.lhu (c[6]=0) / c.lh (c[6]=1)
          zcb_ls_legal_c = 1'b1;
          zcb_size_c     = mosaic_pkg::SZ_HALF;
`ifdef MOSAIC_CORE_MUTANT_ZCB_LH_UNSIGNED
          // NEGATIVE CONTROL (I-093): c.lh zero-extends like c.lhu, so a
          // halfword with bit 15 set loses its sign. CASE=core.zcb_program's
          // c.lh names the check it breaks.
          zcb_signed_c   = 1'b0;
`else
          zcb_signed_c   = fetch_out_bits[6];
`endif
          zcb_off_c      = {62'd0, fetch_out_bits[5], 1'b0};
        end
        3'b010: begin                                  // c.sb
          zcb_ls_legal_c = 1'b1;
          zcb_store_c    = 1'b1;
          zcb_size_c     = mosaic_pkg::SZ_BYTE;
`ifdef MOSAIC_CORE_MUTANT_ZCB_UIMM_SWAP
          zcb_off_c = {62'd0, fetch_out_bits[6], fetch_out_bits[5]};
`else
          zcb_off_c = {62'd0, fetch_out_bits[5], fetch_out_bits[6]};
`endif
        end
        3'b011: begin                                  // c.sh (c[6]=0)
          if (!fetch_out_bits[6]) begin
            zcb_ls_legal_c = 1'b1;
            zcb_store_c    = 1'b1;
            zcb_size_c     = mosaic_pkg::SZ_HALF;
            zcb_off_c      = {62'd0, fetch_out_bits[5], 1'b0};
          end
        end
        default: ;                                     // c[12:10]=100..111 reserved
      endcase
    end
  end

  // The register group: C1, funct3=100, c[12:10]=111. c[6:5] selects the unary
  // extension group (11) or c.mul (10); c[6:5]=00/01 are Zca's c.subw/c.addw,
  // which mosaic_decoder already expands, so this overlay must leave them
  // alone.
  logic        zcb_arith_c;
  logic        zcb_arith_legal_c;
  logic        zcb_mul_c;
  mosaic_pkg::alu_op_e zcb_alu_c;
  logic        zcb_imm_c;
  logic [63:0] zcb_immval_c;

  assign zcb_arith_c = fetch_insn16 && (fetch_out_bits[1:0] == 2'b01) &&
                       (fetch_out_bits[15:13] == 3'b100) &&
                       (fetch_out_bits[12:10] == 3'b111);

  always_comb begin
    zcb_arith_legal_c = 1'b0;
    zcb_mul_c         = 1'b0;
    zcb_alu_c         = mosaic_pkg::ALU_ADD;
    zcb_imm_c         = 1'b0;
    zcb_immval_c      = 64'd0;
    if (zcb_arith_c) begin
      case (fetch_out_bits[6:5])
        2'b11: begin
          case (fetch_out_bits[4:2])
            3'b000: begin  // c.zext.b -> andi rd', rd', 0xff
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_AND;
              zcb_imm_c = 1'b1; zcb_immval_c = 64'h0000_0000_0000_00FF;
            end
            3'b001: begin  // c.sext.b -> Zbb sext.b
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_SEXT_B;
            end
            3'b010: begin  // c.zext.h -> Zbb zext.h
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_ZEXT_H;
            end
            3'b011: begin  // c.sext.h -> Zbb sext.h
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_SEXT_H;
            end
            3'b100: begin  // c.zext.w -> Zba add.uw rd', rd', x0
`ifdef MOSAIC_CORE_MUTANT_ZCB_ZEXTW_16
              // NEGATIVE CONTROL (I-093): c.zext.w extends only the low halfword
              // (the zext.h operation) instead of the low word, so a value with
              // bits 31:16 set answers the wrong value. CASE=core.zcb_program's
              // c.zext.w names the check it breaks.
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_ZEXT_H;
`else
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_ADD_UW;
`endif
            end
            3'b101: begin  // c.not -> xori rd', rd', -1
`ifdef MOSAIC_CORE_MUTANT_ZCB_NOT_COPY
              // NEGATIVE CONTROL (I-093): c.not is a plain copy (add with a zero
              // addend) instead of the one's complement, so the value passes
              // through unchanged. CASE=core.zcb_program's c.not names the check
              // it breaks.
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_ADD;
`else
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_XOR;
              zcb_imm_c = 1'b1; zcb_immval_c = {64{1'b1}};
`endif
            end
`ifdef MOSAIC_CORE_MUTANT_ZCB_RESERVED_LEGAL
            // NEGATIVE CONTROL (I-093): the reserved unary code points 110/111
            // are accepted as c.not instead of being refused, so a reserved Zcb
            // sub-encoding executes. CASE=core.zcb_program's reserved phase for
            // c[4:2]=110 names the check it breaks.
            default: begin
              zcb_arith_legal_c = 1'b1; zcb_alu_c = mosaic_pkg::ALU_XOR;
              zcb_imm_c = 1'b1; zcb_immval_c = {64{1'b1}};
            end
`else
            default: ;     // c[4:2]=110/111 reserved
`endif
          endcase
        end
        2'b10: zcb_mul_c = 1'b1;   // c.mul
        default: ;                 // c[6:5]=00/01: Zca's c.subw/c.addw
      endcase
    end
  end

  always_comb begin
    dbuf_ctl_new = dec_ctl_comb;
    if (grp_lane_pmp[gi] || grp_lane_fault[gi]) begin
      // The front end was not allowed to read this address, so there is no
      // instruction to decode and no encoding to refuse: the macro is a system
      // instruction whose whole effect is an instruction access fault at its own
      // PC. It is *not* an illegal instruction (the machine has not even seen
      // the bits), which is why it does not take the refusal path above; the
      // system unit raises cause 1 with the PC as the trap value.
      dbuf_ctl_new.valid          = 1'b1;
      dbuf_ctl_new.illegal        = 1'b0;
      dbuf_ctl_new.is_system      = 1'b1;
      dbuf_ctl_new.is_fetch_fault = 1'b1;
      // The cause travels with the macro: 1 for a PMP refusal or an implicit
      // PTE-read fault, 12 for an address-translation fault. The system unit
      // raises exactly this cause when the macro reaches the ROB head.
      dbuf_ctl_new.fetch_fault_cause = grp_lane_xcause[gi];
    end else if (grp_lane_illegal[gi]) begin
      dbuf_ctl_new.valid   = 1'b0;
      dbuf_ctl_new.illegal = 1'b1;
    end else if (fetch_out_bits == WFI_WORD) begin
      // WFI has no operands, writes nothing, and reads no CSR: `ctl` starts as
      // the decoder's fully-illegal constant, and only the three fields that say
      // "a system instruction, do not stop" change.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.is_system = 1'b1;
      dbuf_ctl_new.is_wfi    = 1'b1;
    end else if (fetch_out_bits == SRET_WORD) begin
      // SRET is a system instruction with no operands and no destination, so it
      // is stated here the same way WFI is and for the same ownership reason.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.is_system = 1'b1;
      dbuf_ctl_new.is_sret   = 1'b1;
    end else if (sfence_vma_c) begin
      // SFENCE.VMA (I-046). A system instruction with two source registers and
      // no destination; the operands are captured through the ordinary rename
      // path, so a value still in flight cannot be sampled stale.
      dbuf_ctl_new.valid           = 1'b1;
      dbuf_ctl_new.illegal         = 1'b0;
      dbuf_ctl_new.is_system       = 1'b1;
      dbuf_ctl_new.is_sfence_vma   = 1'b1;
      dbuf_ctl_new.sfence_has_va   = sfence_has_va_c;
      dbuf_ctl_new.sfence_has_asid = sfence_has_asid_c;
      dbuf_ctl_new.uses_rs1        = sfence_has_va_c;
      dbuf_ctl_new.uses_rs2        = sfence_has_asid_c;
      dbuf_ctl_new.rs1             = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2             = fetch_out_bits[24:20];
      dbuf_ctl_new.rd              = 5'd0;
      dbuf_ctl_new.reg_write       = 1'b0;
    end else if (sinval_vma_c) begin
      // SINVAL.VMA (I-092 M44). Functionally the invalidate half of SFENCE.VMA:
      // it carries the same rs1/rs2 operands through the same rename path, it
      // is routed to the same TLB invalidate port on both caches, and it is
      // ordered at its own point in program order exactly as SFENCE.VMA is.
      // The spec's "simpler implementations may implement SINVAL.VMA ...
      // identically to SFENCE.VMA" (svinval.adoc, NOTE) is what this machine
      // does, which is stronger than the extension requires -- it never skips
      // or reorders a SINVAL.VMA, not even inside a window.
      dbuf_ctl_new.valid           = 1'b1;
      dbuf_ctl_new.illegal         = 1'b0;
      dbuf_ctl_new.is_system       = 1'b1;
      dbuf_ctl_new.is_sinval_vma   = 1'b1;
      dbuf_ctl_new.sfence_has_va   = sfence_has_va_c;
      dbuf_ctl_new.sfence_has_asid = sfence_has_asid_c;
      dbuf_ctl_new.uses_rs1        = sfence_has_va_c;
      dbuf_ctl_new.uses_rs2        = sfence_has_asid_c;
      dbuf_ctl_new.rs1             = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2             = fetch_out_bits[24:20];
      dbuf_ctl_new.rd              = 5'd0;
      dbuf_ctl_new.reg_write       = 1'b0;
    end else if (sfence_w_inval_c) begin
      // SFENCE.W.INVAL (I-092 M44). A pure ordering instruction with no
      // operands, no destination and no CSR effect; "simpler implementations
      // may implement SFENCE.W.INVAL ... as no-ops" (svinval.adoc, NOTE), which
      // is what this machine does. This machine already orders an older PTE
      // store before a younger SINVAL.VMA (both resolve at the ROB head in
      // program order), so no drain is needed here.
      dbuf_ctl_new.valid            = 1'b1;
      dbuf_ctl_new.illegal          = 1'b0;
      dbuf_ctl_new.is_system        = 1'b1;
      dbuf_ctl_new.is_sfence_w_inval = 1'b1;
      dbuf_ctl_new.rd               = 5'd0;
      dbuf_ctl_new.reg_write        = 1'b0;
    end else if (sfence_inval_ir_c) begin
      // SFENCE.INVAL.IR (I-092 M44). The other half of the ordering pair, and
      // the other no-op. It orders prior SINVAL.VMA before subsequent implicit
      // page-table references; this machine's SINVAL.VMA already resolves its
      // invalidation at its own point in program order, so the guarantee holds
      // without a drain here too.
      dbuf_ctl_new.valid             = 1'b1;
      dbuf_ctl_new.illegal           = 1'b0;
      dbuf_ctl_new.is_system         = 1'b1;
      dbuf_ctl_new.is_sfence_inval_ir = 1'b1;
      dbuf_ctl_new.rd                = 5'd0;
      dbuf_ctl_new.reg_write         = 1'b0;
    end else if (hfence_vvma_c || hfence_gvma_c) begin
      dbuf_ctl_new.valid = 1'b1;
      dbuf_ctl_new.illegal = 1'b0;
      dbuf_ctl_new.is_system = 1'b1;
      dbuf_ctl_new.is_hfence_vvma = hfence_vvma_c;
      dbuf_ctl_new.is_hfence_gvma = hfence_gvma_c;
      dbuf_ctl_new.uses_rs1 = 1'b1;
      dbuf_ctl_new.uses_rs2 = 1'b1;
      dbuf_ctl_new.rs1 = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2 = fetch_out_bits[24:20];
      dbuf_ctl_new.rd = 0;
      dbuf_ctl_new.reg_write = 1'b0;
    end else if (hlv_c || hlvx_c || hsv_c) begin
      dbuf_ctl_new.valid = 1'b1;
      dbuf_ctl_new.illegal = 1'b0;
      dbuf_ctl_new.uses_rs1 = 1'b1;
      dbuf_ctl_new.uses_rs2 = hsv_c;
      dbuf_ctl_new.uses_imm = 1'b0;
      dbuf_ctl_new.rs1 = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2 = hsv_c ? fetch_out_bits[24:20] : 5'd0;
      dbuf_ctl_new.rd = hsv_c ? 5'd0 : fetch_out_bits[11:7];
      dbuf_ctl_new.reg_write = !hsv_c && fetch_out_bits[11:7] != 0;
      dbuf_ctl_new.mem_kind = hsv_c ? mosaic_pkg::MEM_STORE : mosaic_pkg::MEM_LOAD;
      dbuf_ctl_new.mem_size = {1'b0, h_width_c};
      dbuf_ctl_new.mem_signed = !hsv_c && !hlvx_c && !fetch_out_bits[20];
      dbuf_ctl_new.imm = 0;
      dbuf_ctl_new.h_guest = 1'b1;
      dbuf_ctl_new.h_exec = hlvx_c;
    end else if (cbo_c) begin
      // Zicbom/Zicboz (I-093). A cache-block operation is a *store-class* macro
      // -- it behaves as a store for ordering and faults, and cbo.zero performs
      // stores -- whose single source operand is the base register in rs1 and
      // whose effective address is `rs1 + 0`. The assembly offset operand "may
      // be omitted; otherwise, any expression that computes the offset shall
      // evaluate to zero" (cmo.adoc), and the encoding carries no offset, so
      // the immediate is zero by construction.
      //
      // `mem_size` carries the operation (4..7). That is a decoding decision
      // worth stating: the block is 64 B, which does not fit the 3-bit size
      // field, and nothing downstream needs the size of a CBO -- the endpoint
      // and the wrapper both treat a size >= 4 as "the operation is the size".
      dbuf_ctl_new.valid      = 1'b1;
      dbuf_ctl_new.illegal    = 1'b0;
      dbuf_ctl_new.uses_rs1   = 1'b1;
      dbuf_ctl_new.uses_rs2   = 1'b0;
      dbuf_ctl_new.uses_imm   = 1'b0;
      dbuf_ctl_new.rs1        = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2        = 5'd0;
      dbuf_ctl_new.rd         = 5'd0;
      dbuf_ctl_new.reg_write  = 1'b0;
      dbuf_ctl_new.mem_kind   = mosaic_pkg::MEM_STORE;
      dbuf_ctl_new.mem_size   = cbo_size_c;
      dbuf_ctl_new.mem_signed = 1'b0;
      dbuf_ctl_new.imm        = 64'd0;
    end else if ((fetch_out_bits[6:0] == mosaic_pkg::OP_AMO) &&
                 (amo_op_ok_c || lr_c || sc_c)) begin
      // A legal AMO/lr/sc always overwrites the illegal constant's fields; the
      // reserved cases (bad funct3, or a funct5 that is none of the nine AMO
      // operations, lr or sc) are refused by not entering this arm, so the
      // control word stays fully illegal rather than half-decoded.
      if (amo_size_ok_c) begin
        dbuf_ctl_new.valid      = 1'b1;
        dbuf_ctl_new.illegal    = 1'b0;
        dbuf_ctl_new.uses_rs1   = 1'b1;
        // `lr` has no second source: its rs2 field is reserved. Leaving it
        // unused is what makes rename present it as a ready x0 rather than
        // waiting on a register the instruction never reads.
        dbuf_ctl_new.uses_rs2   = !lr_c;
        dbuf_ctl_new.uses_imm   = 1'b0;   // the address is rs1, there is no offset
        dbuf_ctl_new.rs1        = fetch_out_bits[19:15];
        dbuf_ctl_new.rs2        = fetch_out_bits[24:20];
        dbuf_ctl_new.rd         = fetch_out_bits[11:7];
        dbuf_ctl_new.reg_write  = (fetch_out_bits[11:7] != 5'd0);
        dbuf_ctl_new.mem_kind   = lr_c ? mosaic_pkg::MEM_LR
                                : sc_c ? mosaic_pkg::MEM_SC
                                : mosaic_pkg::MEM_AMO;
        dbuf_ctl_new.amo_op     = amo_op_c;
        dbuf_ctl_new.mem_size   = (amo_f3_c == 3'b010) ? mosaic_pkg::SZ_WORD
                                                       : mosaic_pkg::SZ_DBL;
        // The old value is returned sign-extended for AMO*.W and lr.w, exactly
        // as `lw` returns it. The *operation*'s signedness is `amo_op`
        // (MIN/MAX vs MINU/MAXU), not this bit; folding the two is the named
        // signed/unsigned-boundary defect. An SC's result is a status in
        // {0,1}, so its extension is immaterial -- it is zero-extended.
        dbuf_ctl_new.mem_signed = !sc_c;
        dbuf_ctl_new.amo_aq     = fetch_out_bits[26];
        dbuf_ctl_new.amo_rl     = fetch_out_bits[25];
        dbuf_ctl_new.is_lr      = lr_c;
        dbuf_ctl_new.is_sc      = sc_c;
        dbuf_ctl_new.imm        = 64'd0;
      end
    end else if (vec_legal_c) begin
      // V (I-059). The structure is decoded; the legality of the combination
      // against vtype is decided at the ROB head by the descriptor's matrix.
      dbuf_ctl_new.valid             = 1'b1;
      dbuf_ctl_new.illegal           = 1'b0;
      dbuf_ctl_new.is_vec            = 1'b1;
      dbuf_ctl_new.vec_class         = vec_class_c;
      dbuf_ctl_new.vec_kind          = vec_kind_c;
      dbuf_ctl_new.vec_vset_kind     = vec_vset_kind_c;
      dbuf_ctl_new.vec_vset_uimm     = vec_vset_uimm_c;
      dbuf_ctl_new.vec_vtypei        = vec_vtypei_c;
      dbuf_ctl_new.vec_vd            = vec_vd_c;
      dbuf_ctl_new.vec_vs1           = vec_vs1_c;
      dbuf_ctl_new.vec_vs2           = vec_vs2_c;
      dbuf_ctl_new.vec_mask_en       = vec_mask_en_c;
      dbuf_ctl_new.vec_family        = vec_family_c;
      dbuf_ctl_new.vec_op            = vec_op_c;
      dbuf_ctl_new.vec_form          = vec_form_c;
      dbuf_ctl_new.vec_lsu_mode      = vec_lsu_mode_c;
      dbuf_ctl_new.vec_lsu_we        = vec_lsu_we_c;
      dbuf_ctl_new.vec_lsu_ordered   = 1'b0;
      dbuf_ctl_new.vec_lsu_fof       = 1'b0;
      dbuf_ctl_new.vec_nf            = 4'd1;
      dbuf_ctl_new.vec_idx_sew       = 3'd0;
      dbuf_ctl_new.vec_eew_sew       = vec_eew_sew_c;
      dbuf_ctl_new.vec_imm           = vec_imm_c;
      dbuf_ctl_new.mem_kind          = mosaic_pkg::MEM_NONE;
      dbuf_ctl_new.alu_op            = mosaic_pkg::ALU_PASSB;
      dbuf_ctl_new.is_system         = 1'b0;
      dbuf_ctl_new.is_miscmem        = 1'b0;
      dbuf_ctl_new.uses_imm          = 1'b0;
      dbuf_ctl_new.imm               = 64'd0;
      if (vec_kind_c == 3'd0) begin
        // vset{i}vl{i}: the architectural destination is the integer rd, and the
        // only integer source is the AVL in x[rs1] (vsetvli/vsetvl).
        dbuf_ctl_new.rd        = vec_vd_c;
        dbuf_ctl_new.reg_write = (vec_vd_c != 5'd0);
        dbuf_ctl_new.uses_rs1  = (vec_vset_kind_c != 2'd1);
        dbuf_ctl_new.uses_rs2  = (vec_vset_kind_c == 2'd2);
        dbuf_ctl_new.rs1       = (vec_vset_kind_c == 2'd1) ? 5'd0 : vec_vs1_c;
        dbuf_ctl_new.rs2       = vec_vs2_c;
      end else if ((vec_kind_c == 3'd1) || (vec_kind_c == 3'd4)) begin
        // Integer arithmetic or vector FP: no integer destination (the result is
        // a vector register, which the VRF owns). Only the .vx / .vf form names
        // an integer source; .vv reads two vector registers and .vi an
        // immediate. A vector FP macro modifies FP state (its fflags and its
        // vector destination), so it dirties mstatus.FS the way a scalar FP
        // operation does.
        dbuf_ctl_new.rd                = 5'd0;
        dbuf_ctl_new.reg_write         = 1'b0;
        dbuf_ctl_new.uses_rs1          = (vec_form_c == 2'd1);
        dbuf_ctl_new.uses_rs2          = 1'b0;
        dbuf_ctl_new.rs1               = (vec_form_c == 2'd1) ? vec_vs1_c : 5'd0;
        dbuf_ctl_new.rs2               = 5'd0;
        dbuf_ctl_new.fp_modifies_state = (vec_kind_c == 3'd4);
        // The scalar operand of every .vf FP macro is f[rs1], read through the
        // FP rename map -- vfmerge.vfm and vfmv.v.f included (the pinned text:
        // vd[i] = v0.mask[i] ? f[rs1] : vs2[i], and vd[i] = f[rs1] for the
        // splat). The reductions (a .vs shape, funct3 001) are form 0, so
        // their vs1 stays a vector register.
        dbuf_ctl_new.fp_src1_fp        = (vec_kind_c == 3'd4) && (vec_form_c == 2'd1);
`ifdef MOSAIC_CORE_MUTANT_VEC_SLIDE_GPR
        if ((vec_kind_c == 3'd4) && (vec_family_c == VECFP_MISC) &&
            ((vec_op_c == 4'd7) || (vec_op_c == 4'd8)))
          dbuf_ctl_new.fp_src1_fp = 1'b0;
`endif
        // vfmv.f.s: the scalar destination is the f register named by the vd
        // field. The unit reads vs2[0] through the shared VRF, NaN-boxes it and
        // publishes it on exec_acc_o; the writeback event below carries it to
        // the FP namespace. f0 is a real register, so reg_write is
        // unconditional -- the x0 discard rule belongs to the integer namespace.
        if ((vec_kind_c == 3'd4) && (vec_family_c == VECFP_MISC) &&
            (vec_op_c == 4'd4)) begin
          dbuf_ctl_new.rd        = vec_vd_c;
          dbuf_ctl_new.reg_write = 1'b1;
          dbuf_ctl_new.fp_dst_fp = 1'b1;
        end
      end else begin
        // Vector load or store: the base address is x[rs1]; neither writes an
        // integer register. The element register is named by the instruction's
        // `vd` field and is owned by the VRF.
        dbuf_ctl_new.rd        = 5'd0;
        dbuf_ctl_new.reg_write = 1'b0;
        dbuf_ctl_new.uses_rs1  = 1'b1;
        dbuf_ctl_new.uses_rs2  = 1'b0;
        dbuf_ctl_new.rs1       = vec_vs1_c;
        dbuf_ctl_new.rs2       = 5'd0;
      end
    end else if (fp_load_c) begin
      // flw / fld (I-050). An ordinary memory load whose register operand lives
      // in the FP namespace; the address base is an integer register. The result
      // is zero-extended and the core NaN-boxes a word load on the way back.
      dbuf_ctl_new.valid             = 1'b1;
      dbuf_ctl_new.illegal           = 1'b0;
      dbuf_ctl_new.uses_rs1          = 1'b1;
      dbuf_ctl_new.uses_rs2          = 1'b0;
      dbuf_ctl_new.uses_imm          = 1'b1;
      dbuf_ctl_new.rs1               = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2               = 5'd0;
      dbuf_ctl_new.rd                = fetch_out_bits[11:7];
      dbuf_ctl_new.reg_write         = 1'b1;
      dbuf_ctl_new.mem_kind          = mosaic_pkg::MEM_LOAD;
      dbuf_ctl_new.mem_size          = fp_mem_size_c;
      dbuf_ctl_new.mem_signed        = 1'b0;
      dbuf_ctl_new.imm               = {{52{fetch_out_bits[31]}}, fetch_out_bits[31:20]};
      dbuf_ctl_new.fp_dst_fp         = 1'b1;
      dbuf_ctl_new.fp_src1_fp        = 1'b0;
      dbuf_ctl_new.fp_src2_fp        = 1'b0;
      dbuf_ctl_new.fp_modifies_state = 1'b1;
    end else if (fp_store_c) begin
      // fsw / fsd. The stored datum is an f-register; a store reads FP state
      // without modifying it.
      dbuf_ctl_new.valid             = 1'b1;
      dbuf_ctl_new.illegal           = 1'b0;
      dbuf_ctl_new.uses_rs1          = 1'b1;
      dbuf_ctl_new.uses_rs2          = 1'b1;
      dbuf_ctl_new.uses_imm          = 1'b1;
      dbuf_ctl_new.rs1               = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2               = fetch_out_bits[24:20];
      dbuf_ctl_new.rd                = 5'd0;
      dbuf_ctl_new.reg_write         = 1'b0;
      dbuf_ctl_new.mem_kind          = mosaic_pkg::MEM_STORE;
      dbuf_ctl_new.mem_size          = fp_mem_size_c;
      dbuf_ctl_new.mem_signed        = 1'b0;
      dbuf_ctl_new.imm               = {{52{fetch_out_bits[31]}}, fetch_out_bits[31:25],
                                         fetch_out_bits[11:7]};
      dbuf_ctl_new.fp_dst_fp         = 1'b0;
      dbuf_ctl_new.fp_src1_fp        = 1'b0;
      dbuf_ctl_new.fp_src2_fp        = 1'b1;
      dbuf_ctl_new.fp_modifies_state = 1'b0;
    end else if (fp_legal_c) begin
      // OP-FP. The reserved combinations (a bad funct7, a bad funct3 for the
      // sign-injection/min/max/compare forms, a bad rs2 for a conversion) leave
      // `fp_legal_c` low and fall out of this chain, so the control word stays
      // fully illegal rather than half-decoded.
      dbuf_ctl_new.valid             = 1'b1;
      dbuf_ctl_new.illegal           = 1'b0;
      dbuf_ctl_new.is_fp             = 1'b1;
      dbuf_ctl_new.fp_op             = fp_op_c;
      dbuf_ctl_new.fp_fmt            = fp_fmt_c;
      dbuf_ctl_new.fp_rm             = fp_rm_c;
      dbuf_ctl_new.fp_dst_fp         = fp_dst_is_fp_c;
      dbuf_ctl_new.fp_src1_fp        = fp_s1_is_fp_c;
      dbuf_ctl_new.fp_src2_fp        = fp_s2_is_fp_c;
      dbuf_ctl_new.fp_iw             = fp_iw_c;
      dbuf_ctl_new.fp_is             = fp_is_c;
      dbuf_ctl_new.fp_modifies_state = fp_mod_c;
      dbuf_ctl_new.uses_rs1          = fp_uses_rs1_c;
      dbuf_ctl_new.uses_rs2          = fp_uses_rs2_c;
      dbuf_ctl_new.uses_rs3          = fp_uses_rs3_c;
      dbuf_ctl_new.uses_imm          = 1'b0;
      dbuf_ctl_new.rs1               = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2               = fetch_out_bits[24:20];
      dbuf_ctl_new.rs3               = fetch_out_bits[31:27];
      dbuf_ctl_new.rd                = fetch_out_bits[11:7];
      // An integer destination for a comparison, classify, fp-to-integer
      // conversion or fmv.x.* obeys the x0 discard rule; an FP destination does
      // not, because f0 is a real register.
      dbuf_ctl_new.reg_write         = fp_reg_write_c &&
                                        (fp_dst_is_fp_c ? 1'b1
                                         : (fetch_out_bits[11:7] != 5'd0));
      // FLI's rs1 field is the constant index, not a register: it travels to the
      // FP unit as the operation's operand (see mosaic_cluster). Every other
      // OP-FP form has no immediate.
      dbuf_ctl_new.imm               = fp_fli_c
                                        ? {59'd0, fetch_out_bits[19:15]}
                                        : 64'd0;
    end else if (zicond_legal_c) begin
      // Zicond (I-093). A normal ALU uop: both sources are register reads, there
      // is no immediate, and the destination obeys the x0 discard rule. The
      // reserved encodings on this opcode never enter this arm, so they stay
      // fully illegal rather than half-decoded.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.uses_alu  = 1'b1;
      dbuf_ctl_new.alu_op    = zicond_nez_c ? mosaic_pkg::ALU_CZERO_NEZ
                                            : mosaic_pkg::ALU_CZERO_EQZ;
      dbuf_ctl_new.uses_rs1  = 1'b1;
      dbuf_ctl_new.uses_rs2  = 1'b1;
      dbuf_ctl_new.uses_imm  = 1'b0;
      dbuf_ctl_new.rs1       = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2       = fetch_out_bits[24:20];
      dbuf_ctl_new.rd        = fetch_out_bits[11:7];
      dbuf_ctl_new.reg_write = (fetch_out_bits[11:7] != 5'd0);
    end else if (hint_c) begin
      // Zihintpause / Zihintntl (I-093). A HINT executes and has no
      // architectural effect: an inert ALU uop that reads no register and
      // writes none. It must *not* fall into the refusal path, and the
      // neighbouring reserved encodings that this predicate does not match
      // stay fully illegal.
`ifdef MOSAIC_CORE_MUTANT_HINT_ILLEGAL
      dbuf_ctl_new.valid   = 1'b0;
      dbuf_ctl_new.illegal = 1'b1;
`else
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.uses_alu  = 1'b1;
      dbuf_ctl_new.alu_op    = mosaic_pkg::ALU_ZERO;
      dbuf_ctl_new.uses_rs1  = 1'b0;
      dbuf_ctl_new.uses_rs2  = 1'b0;
      dbuf_ctl_new.uses_imm  = 1'b0;
      dbuf_ctl_new.rs1       = 5'd0;
      dbuf_ctl_new.rs2       = 5'd0;
      dbuf_ctl_new.rd        = 5'd0;
      dbuf_ctl_new.reg_write = 1'b0;
      dbuf_ctl_new.imm       = 64'd0;
      // The decoder classifies the pause word as a FENCE; this arm is the HINT
      // reading of it, so the memory-ordering class is cleared explicitly.
      dbuf_ctl_new.is_miscmem = 1'b0;
      dbuf_ctl_new.is_fence_i = 1'b0;
      dbuf_ctl_new.is_system  = 1'b0;
`endif
    end else if (mop_c) begin
      // Zimop MOP.R.N / MOP.RR.N (I-093): write zero to x[rd]. A normal ALU uop
      // with the zero-producing operation, no source registers (the extension
      // deliberately carries no syntactic dependency from rs1/rs2), and the
      // ordinary x0 discard rule on the destination. The MOP does not trap.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.uses_alu  = 1'b1;
      dbuf_ctl_new.alu_op    = mosaic_pkg::ALU_ZERO;
      dbuf_ctl_new.uses_rs1  = 1'b0;
      dbuf_ctl_new.uses_rs2  = 1'b0;
      dbuf_ctl_new.uses_imm  = 1'b0;
      dbuf_ctl_new.rs1       = 5'd0;
      dbuf_ctl_new.rs2       = 5'd0;
      dbuf_ctl_new.rd        = fetch_out_bits[11:7];
      dbuf_ctl_new.reg_write = (fetch_out_bits[11:7] != 5'd0);
      dbuf_ctl_new.imm       = 64'd0;
    end else if (wrs_c) begin
      // Zawrs wrs.nto / wrs.sto (I-093): an instruction whose specified effect
      // is to stall while the reservation set is valid, and which the ratified
      // text explicitly permits to "terminate the stall and complete execution
      // for any reason". This core has no low-power wait state, so it completes
      // immediately: an inert ALU uop with no destination. It must not trap.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.uses_alu  = 1'b1;
      dbuf_ctl_new.alu_op    = mosaic_pkg::ALU_ZERO;
      dbuf_ctl_new.uses_rs1  = 1'b0;
      dbuf_ctl_new.uses_rs2  = 1'b0;
      dbuf_ctl_new.uses_imm  = 1'b0;
      dbuf_ctl_new.rs1       = 5'd0;
      dbuf_ctl_new.rs2       = 5'd0;
      dbuf_ctl_new.rd        = 5'd0;
      dbuf_ctl_new.reg_write = 1'b0;
      dbuf_ctl_new.imm       = 64'd0;
    end else if (cmop_c) begin
      // Zcmop c.mop.N (I-093): "defined to not write any register". An inert
      // ALU uop with no destination; it must not trap. The arm is gated on
      // fetch_insn16, so a 32-bit word can never enter this arm.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.uses_alu  = 1'b1;
      dbuf_ctl_new.alu_op    = mosaic_pkg::ALU_ZERO;
      dbuf_ctl_new.uses_rs1  = 1'b0;
      dbuf_ctl_new.uses_rs2  = 1'b0;
      dbuf_ctl_new.uses_imm  = 1'b0;
      dbuf_ctl_new.rs1       = 5'd0;
      dbuf_ctl_new.rs2       = 5'd0;
      dbuf_ctl_new.rd        = 5'd0;
      dbuf_ctl_new.reg_write = 1'b0;
      dbuf_ctl_new.imm       = 64'd0;
    end else if (zcb_ls_legal_c && !zcb_store_c) begin
      // c.lbu / c.lhu / c.lh (I-093): an ordinary byte/halfword load. The
      // control word is the one the decoder's own OP_LOAD arm produces -- base
      // x[rs1'], zero-extended immediate, ALU_ADD for the effective address --
      // so the existing load path performs the access and the extension.
      dbuf_ctl_new.valid      = 1'b1;
      dbuf_ctl_new.illegal    = 1'b0;
      dbuf_ctl_new.uses_rs1   = 1'b1;
      dbuf_ctl_new.uses_rs2   = 1'b0;
      dbuf_ctl_new.uses_imm   = 1'b1;
      dbuf_ctl_new.rs1        = zcb_rs1_c;
      dbuf_ctl_new.rs2        = 5'd0;
      dbuf_ctl_new.rd         = zcb_rsd_c;
      dbuf_ctl_new.reg_write  = 1'b1;
      dbuf_ctl_new.mem_kind   = mosaic_pkg::MEM_LOAD;
      dbuf_ctl_new.mem_size   = zcb_size_c;
      dbuf_ctl_new.mem_signed = zcb_signed_c;
      dbuf_ctl_new.uses_alu   = 1'b1;
      dbuf_ctl_new.alu_op     = mosaic_pkg::ALU_ADD;
      dbuf_ctl_new.imm        = zcb_off_c;
    end else if (zcb_ls_legal_c && zcb_store_c) begin
      // c.sb / c.sh (I-093): an ordinary byte/halfword store, the control word
      // the decoder's OP_STORE arm produces. rs2' is the stored datum.
      dbuf_ctl_new.valid      = 1'b1;
      dbuf_ctl_new.illegal    = 1'b0;
      dbuf_ctl_new.uses_rs1   = 1'b1;
      dbuf_ctl_new.uses_rs2   = 1'b1;
      dbuf_ctl_new.uses_imm   = 1'b1;
      dbuf_ctl_new.rs1        = zcb_rs1_c;
      dbuf_ctl_new.rs2        = zcb_rsd_c;
      dbuf_ctl_new.rd         = 5'd0;
      dbuf_ctl_new.reg_write  = 1'b0;
      dbuf_ctl_new.mem_kind   = mosaic_pkg::MEM_STORE;
      dbuf_ctl_new.mem_size   = zcb_size_c;
      dbuf_ctl_new.uses_alu   = 1'b1;
      dbuf_ctl_new.alu_op     = mosaic_pkg::ALU_ADD;
      dbuf_ctl_new.imm        = zcb_off_c;
    end else if (zcb_arith_legal_c) begin
      // c.zext.b / c.sext.b / c.zext.h / c.sext.h / c.zext.w / c.not (I-093):
      // a register-to-register ALU uop whose source and destination are the
      // same primed register (x8..x15), so rd'/rs1' is one field. Every
      // operation is one this machine already has: andi for c.zext.b, Zbb's
      // sext.b/zext.h/sext.h, Zba's add.uw with a zero addend for c.zext.w, and
      // xori with -1 for c.not. The reserved code points never enter this arm,
      // so they stay fully illegal rather than half-decoded.
      dbuf_ctl_new.valid      = 1'b1;
      dbuf_ctl_new.illegal    = 1'b0;
      dbuf_ctl_new.uses_alu   = 1'b1;
      dbuf_ctl_new.alu_op     = zcb_alu_c;
      dbuf_ctl_new.uses_rs1   = 1'b1;
      dbuf_ctl_new.uses_rs2   = 1'b0;
      dbuf_ctl_new.uses_imm   = zcb_imm_c;
      dbuf_ctl_new.rs1        = {2'b01, fetch_out_bits[9:7]};
      dbuf_ctl_new.rs2        = 5'd0;
      dbuf_ctl_new.rd         = {2'b01, fetch_out_bits[9:7]};
      dbuf_ctl_new.reg_write  = 1'b1;
      dbuf_ctl_new.imm        = zcb_immval_c;
    end else if (zcb_mul_c) begin
      // c.mul (I-093): the M extension's multiply, with rsd' as both the first
      // source and the destination and rs2' as the second source. It is the
      // ordinary MUL macro, so the existing muldiv unit executes it; no second
      // multiplier is introduced.
`ifdef MOSAIC_CORE_MUTANT_ZCB_MUL_ADD
      // NEGATIVE CONTROL (I-093): c.mul is executed as an add, so the product
      // is the sum of the operands. CASE=core.zcb_program's c.mul names the
      // check it breaks.
      dbuf_ctl_new.uses_alu   = 1'b1;
      dbuf_ctl_new.alu_op     = mosaic_pkg::ALU_ADD;
`else
      dbuf_ctl_new.is_muldiv  = 1'b1;
      dbuf_ctl_new.md_op      = mosaic_pkg::MD_MUL;
      dbuf_ctl_new.md_signed  = 1'b1;
      dbuf_ctl_new.md_w       = 1'b0;
`endif
      dbuf_ctl_new.valid      = 1'b1;
      dbuf_ctl_new.illegal    = 1'b0;
      dbuf_ctl_new.uses_rs1   = 1'b1;
      dbuf_ctl_new.uses_rs2   = 1'b1;
      dbuf_ctl_new.uses_imm   = 1'b0;
      dbuf_ctl_new.rs1        = {2'b01, fetch_out_bits[9:7]};
      dbuf_ctl_new.rs2        = {2'b01, fetch_out_bits[4:2]};
      dbuf_ctl_new.rd         = {2'b01, fetch_out_bits[9:7]};
      dbuf_ctl_new.reg_write  = 1'b1;
      dbuf_ctl_new.imm        = 64'd0;
    end else if (b_legal_c) begin
      // B (Zba/Zbb/Zbs), I-093. A normal ALU uop. The reserved encodings on the
      // three opcodes never enter this arm, so they stay fully illegal rather
      // than half-decoded; `b_rs2_c` says whether the second ALU operand is the
      // rs2 register or the shamt immediate the decoder's operand fold places
      // in the same slot.
      dbuf_ctl_new.valid     = 1'b1;
      dbuf_ctl_new.illegal   = 1'b0;
      dbuf_ctl_new.uses_alu  = 1'b1;
      dbuf_ctl_new.alu_op    = b_alu_c;
      dbuf_ctl_new.uses_rs1  = 1'b1;
      dbuf_ctl_new.uses_rs2  = b_rs2_c;
      dbuf_ctl_new.uses_imm  = b_imm_c;
      dbuf_ctl_new.rs1       = fetch_out_bits[19:15];
      dbuf_ctl_new.rs2       = fetch_out_bits[24:20];
      dbuf_ctl_new.rd        = fetch_out_bits[11:7];
      dbuf_ctl_new.reg_write = (fetch_out_bits[11:7] != 5'd0);
      dbuf_ctl_new.imm       = b_immval_c;
    end
  end

    assign grp_ctl[gi] = dbuf_ctl_new;
  end : g_dec

  // ---------------------------------------------------- the instruction queue
  // The group is presented to the queue in one cycle: all of its lanes are
  // pushed together, oldest first, and `dbuf_room` is the queue's answer for
  // that whole count -- not for one entry -- so a group can never be split
  // across a push boundary. The queue gives `purge` priority over a push in the
  // same cycle (the delivery is younger than the redirect that discards it), and
  // `grp_push` is already gated on `purge` and `hold`, so the two agree on which
  // cycle a delivery is accepted.
  assign dbuf_hold = wfi_halt;

  // The group register: deliveries the queue could not take yet. On a push the
  // whole prospective group (register lanes plus this cycle's delivery) leaves,
  // so the register empties; otherwise an accepted delivery is appended. A
  // redirect discards the register exactly as it purges the queue -- the
  // deliveries in it are younger than the redirect and are not architectural.
  always_ff @(posedge clk) begin
    if (rst || dbuf_purge || fe_fast_fetch_en_i) begin
      grp_cnt_q <= {CORE_GRP_CNT_W{1'b0}};
    end else if (grp_push_fire) begin
      grp_cnt_q <= {CORE_GRP_CNT_W{1'b0}};
    end else if (grp_take) begin
      grp_lane_pc_q[int'(grp_cnt_q)]      <= grp_in_pc;
      grp_lane_bits_q[int'(grp_cnt_q)]    <= grp_in_bits;
      grp_lane_len_q[int'(grp_cnt_q)]     <= grp_in_len;
      grp_lane_illegal_q[int'(grp_cnt_q)] <= grp_in_illegal;
      grp_lane_fault_q[int'(grp_cnt_q)]   <= grp_in_fault;
      grp_lane_pmp_q[int'(grp_cnt_q)]     <= grp_in_pmp;
      grp_lane_xcause_q[int'(grp_cnt_q)]  <= grp_in_xcause;
      grp_cnt_q <= grp_prov_cnt;
    end
  end

  mosaic_idec_queue #(
      .DEPTH  (CORE_DBUF_DEPTH),
      .PUSH_W (CORE_DECODE_W),
      .POP_W  (CORE_ALLOC_N),
      .XLEN   (CORE_XLEN)
  ) u_iqueue (
      .clk            (clk),
      .rst            (rst),
      .push_valid     (iq_push_valid),
      .push_count     (iq_push_count),
      .push_lane_pc   (grp_lane_pc),
      .push_lane_ctl  (grp_ctl),
      .push_lane_len  (grp_lane_len),
      .push_lane_bits (grp_lane_bits),
      .push_ready     (dbuf_room),
      .pop_count      (dbuf_pop_count),
      .out_valid  (dbuf_valid),
      .out_pc     (dbuf_pc),
      .out_ctl    (dbuf_ctl),
      .out_len    (dbuf_len),
      .out_bits   (dbuf_bits),
      .purge      (dbuf_purge),
      .hold       (dbuf_hold),
      .count      (dbuf_occupancy),
      .full       ()
  );

  // Speculative/Architectural RAS overlay + Prediction FIFO + Per-ROB branch state
  assign fe_head0_is_ctrl_c   = fe_bpu_en_i && rob_head_valid[0] &&
                                fe_rob_is_ctrl_q[rob_head_index[0]] &&
                                (fe_rob_gen_q[rob_head_index[0]] == rob_head_gen[0]);
  assign fe_head0_res_ready_c = fe_head0_is_ctrl_c &&
                                fe_rob_res_valid_q[rob_head_index[0]] &&
                                (fe_rob_res_gen_q[rob_head_index[0]] == rob_head_gen[0]);
  assign fe_head0_wait_res_c  = fe_head0_is_ctrl_c && !fe_head0_res_ready_c;
  assign fe_head1_is_ctrl_c   = (CORE_RET_N >= 2) && fe_bpu_en_i && rob_head_valid[FE_L1_RET_I] &&
                                fe_rob_is_ctrl_q[rob_head_index[FE_L1_RET_I]] &&
                                (fe_rob_gen_q[rob_head_index[FE_L1_RET_I]] == rob_head_gen[FE_L1_RET_I]);
  assign fe_head1_res_ready_c = fe_head1_is_ctrl_c &&
                                fe_rob_res_valid_q[rob_head_index[FE_L1_RET_I]] &&
                                (fe_rob_res_gen_q[rob_head_index[FE_L1_RET_I]] == rob_head_gen[FE_L1_RET_I]);
`ifdef MOSAIC_FE_MUTANT_NO_MISPRED_RECOVER
  assign fe_head0_mispred_c = 1'b0;
  assign fe_head1_mispred_c = 1'b0;
`else
  assign fe_head0_mispred_c = fe_head0_res_ready_c &&
                              ((fe_rob_res_taken_q[rob_head_index[0]] != fe_rob_pred_taken_q[rob_head_index[0]]) ||
                               (fe_rob_res_target_q[rob_head_index[0]] != fe_rob_pred_target_q[rob_head_index[0]]));
  assign fe_head1_mispred_c = fe_head1_res_ready_c &&
                              ((fe_rob_res_taken_q[rob_head_index[FE_L1_RET_I]] != fe_rob_pred_taken_q[rob_head_index[FE_L1_RET_I]]) ||
                               (fe_rob_res_target_q[rob_head_index[FE_L1_RET_I]] != fe_rob_pred_target_q[rob_head_index[FE_L1_RET_I]]));
`endif
  assign fe_cmt_ctrl0_c       = fe_head0_is_ctrl_c && fe_head0_res_ready_c &&
                                rob_retire_ack[0] && !trap_decision && !redirect_valid;
  assign fe_cmt_ctrl1_c       = (CORE_RET_N >= 2) && !fe_cmt_ctrl0_c &&
                                fe_head1_is_ctrl_c && fe_head1_res_ready_c &&
                                rob_retire_ack[FE_L1_RET_I] && !trap_decision && !redirect_valid;
  assign fe_cmt_ctrl_valid_c  = fe_cmt_ctrl0_c || fe_cmt_ctrl1_c;
  assign fe_cmt_ctrl_idx_c    = fe_cmt_ctrl1_c ? rob_head_index[FE_L1_RET_I] : rob_head_index[0];
  assign fe_cmt_ctrl_pc_c     = fe_cmt_ctrl1_c ? rob_head_pc[FE_L1_RET_I]    : rob_head_pc[0];
  assign fe_cmt_ctrl_misp_c   = fe_cmt_ctrl1_c ? fe_head1_mispred_c : (fe_cmt_ctrl0_c && fe_head0_mispred_c);

  always_ff @(posedge clk) begin
    if (rst || !fe_bpu_en_i) begin
      fe_aras_sp_q <= 5'd0;
      fe_sras_sp_q <= 5'd0;
      for (int i = 0; i < 16; i++) begin
        fe_aras_mem_q[i] <= {CORE_XLEN{1'b0}};
        fe_sras_mem_q[i] <= {CORE_XLEN{1'b0}};
      end
    end else begin
      logic [4:0] next_aras_sp_v;
      logic [CORE_XLEN-1:0] next_aras_mem_v [0:15];
      next_aras_sp_v = fe_aras_sp_q;
      for (int i = 0; i < 16; i++) next_aras_mem_v[i] = fe_aras_mem_q[i];

      if (fe_cmt_ctrl_valid_c) begin
        logic a_call, a_ret;
        logic [CORE_XLEN-1:0] a_link;
        a_call = fe_rob_is_call_q[fe_cmt_ctrl_idx_c];
        a_ret  = fe_rob_is_ret_q[fe_cmt_ctrl_idx_c];
        a_link = fe_cmt_ctrl_pc_c + CORE_XLEN'(fe_rob_len_q[fe_cmt_ctrl_idx_c]);
        if (a_ret && !a_call) begin
          if (next_aras_sp_v != 5'd0) next_aras_sp_v = next_aras_sp_v - 5'd1;
        end else if (a_call && !a_ret) begin
          if (next_aras_sp_v < 5'd16) begin
            next_aras_mem_v[next_aras_sp_v[3:0]] = a_link;
            next_aras_sp_v = next_aras_sp_v + 5'd1;
          end
        end else if (a_call && a_ret) begin
          if (next_aras_sp_v != 5'd0) begin
            next_aras_mem_v[next_aras_sp_v[3:0] - 4'd1] = a_link;
          end
        end
      end

      fe_aras_sp_q <= next_aras_sp_v;
      for (int i = 0; i < 16; i++) fe_aras_mem_q[i] <= next_aras_mem_v[i];

      if (fetch_redir_valid) begin
        fe_sras_sp_q <= next_aras_sp_v;
        for (int i = 0; i < 16; i++) fe_sras_mem_q[i] <= next_aras_mem_v[i];
      end else if (fe_pkt_push_fire_c && !fe_pkt_pmp_c[0] && !fe_pkt_fault_c[0]) begin
        logic s_push, s_pop;
        logic [CORE_XLEN-1:0] s_link;
        s_push = 1'b0;
        s_pop  = 1'b0;
        s_link = {CORE_XLEN{1'b0}};
        if (fe_pkt_push_is_ctrl[0] && (fe_pkt_push_ras_push[0] || fe_pkt_push_ras_pop[0])) begin
          s_push = fe_pkt_push_ras_push[0];
          s_pop  = fe_pkt_push_ras_pop[0];
          s_link = fe_pkt_push_link_pc[0];
        end else if ((CORE_DECODE_W >= 2) &&
                     (fe_pkt_push_count_c == CORE_GRP_CNT_W'(2)) &&
                     fe_pkt_push_is_ctrl[FE_L1_DEC_I]) begin
          s_push = fe_pkt_push_ras_push[FE_L1_DEC_I];
          s_pop  = fe_pkt_push_ras_pop[FE_L1_DEC_I];
          s_link = fe_pkt_push_link_pc[FE_L1_DEC_I];
        end
        if (s_pop && !s_push) begin
          if (fe_sras_sp_q != 5'd0) fe_sras_sp_q <= fe_sras_sp_q - 5'd1;
        end else if (s_push && !s_pop) begin
          if (fe_sras_sp_q < 5'd16) begin
            fe_sras_mem_q[fe_sras_sp_q[3:0]] <= s_link;
            fe_sras_sp_q <= fe_sras_sp_q + 5'd1;
          end
        end else if (s_push && s_pop) begin
          if (fe_sras_sp_q != 5'd0) begin
            fe_sras_mem_q[fe_sras_sp_q[3:0] - 4'd1] <= s_link;
          end
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst || !fe_bpu_en_i) begin
      fe_arch_ghr_q    <= 64'd0;
      fe_arch_phr_q    <= 16'd0;
      fe_pf_head_q     <= 5'd0;
      fe_pf_tail_q     <= 5'd0;
      fe_pf_cnt_q      <= 6'd0;
      fe_rob_is_ctrl_q <= {CORE_ROB_N{1'b0}};
      fe_rob_is_branch_q <= {CORE_ROB_N{1'b0}};
      fe_rob_is_jal_q  <= {CORE_ROB_N{1'b0}};
      fe_rob_is_jalr_q <= {CORE_ROB_N{1'b0}};
      fe_rob_is_call_q <= {CORE_ROB_N{1'b0}};
      fe_rob_is_ret_q  <= {CORE_ROB_N{1'b0}};
      fe_rob_pred_taken_q <= {CORE_ROB_N{1'b0}};
      fe_rob_res_valid_q <= {CORE_ROB_N{1'b0}};
      fe_rob_res_taken_q <= {CORE_ROB_N{1'b0}};
      fe_rob_misp_q    <= {CORE_ROB_N{1'b0}};
      for (int i = 0; i < FE_PFIFO_N; i++) begin
        fe_pf_taken_q[i]  <= 1'b0;
        fe_pf_target_q[i] <= {CORE_XLEN{1'b0}};
        fe_pf_len_q[i]    <= 3'd4;
        fe_pf_is_br_q[i]  <= 1'b0;
        fe_pf_is_jal_q[i] <= 1'b0;
        fe_pf_is_jlr_q[i] <= 1'b0;
        fe_pf_is_cal_q[i] <= 1'b0;
        fe_pf_is_ret_q[i] <= 1'b0;
        fe_pf_ghr_q[i]    <= 64'd0;
        fe_pf_phr_q[i]    <= 16'd0;
      end
      for (int i = 0; i < CORE_ROB_N; i++) begin
        fe_rob_gen_q[i]         <= {CORE_RGEN_W{1'b0}};
        fe_rob_pred_target_q[i] <= {CORE_XLEN{1'b0}};
        fe_rob_len_q[i]         <= 3'd4;
        fe_rob_ghr_q[i]         <= 64'd0;
        fe_rob_phr_q[i]         <= 16'd0;
        fe_rob_res_target_q[i]  <= {CORE_XLEN{1'b0}};
        fe_rob_res_gen_q[i]     <= {CORE_RGEN_W{1'b0}};
      end
    end else begin
      logic [4:0] hptr_v, tptr_v;
      logic [5:0] cnt_v;
      hptr_v = fe_pf_head_q;
      tptr_v = fe_pf_tail_q;
      cnt_v  = fe_pf_cnt_q;
      fe_arch_ghr_q <= fe_next_arch_ghr_c;
      fe_arch_phr_q <= fe_next_arch_phr_c;

      if (rob_flush_pulse) begin
        fe_rob_is_ctrl_q   <= {CORE_ROB_N{1'b0}};
        fe_rob_res_valid_q <= {CORE_ROB_N{1'b0}};
        fe_rob_misp_q      <= {CORE_ROB_N{1'b0}};
      end else begin
        for (int unsigned l = 0; l < CORE_RET_N; l++) begin
          if (rob_retire_ack[l]) begin
            fe_rob_is_ctrl_q[rob_head_index[l]]   <= 1'b0;
            fe_rob_res_valid_q[rob_head_index[l]] <= 1'b0;
            fe_rob_misp_q[rob_head_index[l]]      <= 1'b0;
          end
        end
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          if (c_redir_valid[c] && !redirect_valid &&
              fe_rob_is_ctrl_q[c_redir_idx[c]] &&
              (fe_rob_gen_q[c_redir_idx[c]] == c_redir_gen[c])) begin
            fe_rob_res_valid_q[c_redir_idx[c]]  <= 1'b1;
            fe_rob_res_taken_q[c_redir_idx[c]]  <= c_redir_taken[c];
            fe_rob_res_target_q[c_redir_idx[c]] <= c_redir_pc[c];
            fe_rob_res_gen_q[c_redir_idx[c]]    <= c_redir_gen[c];
`ifndef MOSAIC_FE_MUTANT_NO_MISPRED_RECOVER
            if ((c_redir_taken[c] != fe_rob_pred_taken_q[c_redir_idx[c]]) ||
                (c_redir_pc[c] != fe_rob_pred_target_q[c_redir_idx[c]])) begin
              fe_rob_misp_q[c_redir_idx[c]] <= 1'b1;
            end
`endif
          end
        end
      end

      for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
        if (!rob_flush_pulse && desc_wr_valid[a] && dbuf_ctl[a].valid && !dbuf_ctl[a].illegal &&
            (dbuf_ctl[a].is_branch || dbuf_ctl[a].is_jal || dbuf_ctl[a].is_jalr) &&
            (cnt_v > 6'd0)) begin
          logic [CORE_IDX_W-1:0] rslot_v;
          rslot_v = desc_wr_index[a];
          fe_rob_is_ctrl_q[rslot_v]     <= 1'b1;
          fe_rob_gen_q[rslot_v]         <= rob_alloc_gen[a];
          fe_rob_is_branch_q[rslot_v]   <= fe_pf_is_br_q[hptr_v];
          fe_rob_is_jal_q[rslot_v]      <= fe_pf_is_jal_q[hptr_v];
          fe_rob_is_jalr_q[rslot_v]     <= fe_pf_is_jlr_q[hptr_v];
          fe_rob_is_call_q[rslot_v]     <= fe_pf_is_cal_q[hptr_v];
          fe_rob_is_ret_q[rslot_v]      <= fe_pf_is_ret_q[hptr_v];
          fe_rob_pred_taken_q[rslot_v]  <= fe_pf_taken_q[hptr_v];
          fe_rob_pred_target_q[rslot_v] <= fe_pf_target_q[hptr_v];
          fe_rob_len_q[rslot_v]         <= fe_pf_len_q[hptr_v];
          fe_rob_ghr_q[rslot_v]         <= fe_pf_ghr_q[hptr_v];
          fe_rob_phr_q[rslot_v]         <= fe_pf_phr_q[hptr_v];
          fe_rob_res_valid_q[rslot_v]   <= 1'b0;
          fe_rob_misp_q[rslot_v]        <= 1'b0;
          hptr_v = (hptr_v + 5'd1) & 5'(FE_PFIFO_N - 1);
          cnt_v  = cnt_v - 6'd1;
        end
      end

      if (dbuf_purge) begin
        fe_pf_head_q <= 5'd0;
        fe_pf_tail_q <= 5'd0;
        fe_pf_cnt_q  <= 6'd0;
      end else begin
        if (iq_push_valid) begin
          if (fe_fast_fetch_en_i) begin
            for (int gl = 0; gl < CORE_DECODE_W; gl++) begin
              if ((gl < int'(iq_push_count)) && fe_pkt_push_is_ctrl[gl] &&
                  (cnt_v < 6'(FE_PFIFO_N))) begin
                fe_pf_taken_q[tptr_v]  <= fe_pkt_push_pred_taken[gl];
                fe_pf_target_q[tptr_v] <= fe_pkt_push_pred_target[gl];
                fe_pf_len_q[tptr_v]    <= fe_pkt_len_c[gl];
                fe_pf_is_br_q[tptr_v]  <= fe_pkt_push_is_branch[gl];
                fe_pf_is_jal_q[tptr_v] <= fe_pkt_push_is_jal[gl];
                fe_pf_is_jlr_q[tptr_v] <= fe_pkt_push_is_jalr[gl];
                fe_pf_is_cal_q[tptr_v] <= fe_pkt_push_is_call[gl];
                fe_pf_is_ret_q[tptr_v] <= fe_pkt_push_is_ret[gl];
                fe_pf_ghr_q[tptr_v]    <= fe_pred_spec_ghr64_w;
                fe_pf_phr_q[tptr_v]    <= fe_pred_spec_phr16_w;
                tptr_v = (tptr_v + 5'd1) & 5'(FE_PFIFO_N - 1);
                cnt_v  = cnt_v + 6'd1;
              end
            end
          end else begin
            for (int gl = 0; gl < CORE_DECODE_W; gl++) begin
              if ((gl < int'(iq_push_count)) && grp_ctl[gl].valid && !grp_ctl[gl].illegal &&
                  (grp_ctl[gl].is_branch || grp_ctl[gl].is_jal || grp_ctl[gl].is_jalr) &&
                  (cnt_v < 6'(FE_PFIFO_N))) begin
                /* verilator lint_off UNUSEDSIGNAL */
                fe_predec_t gp;
                /* verilator lint_on UNUSEDSIGNAL */
                gp = fe_predec(grp_lane_pc[gl], grp_lane_bits[gl]);
                fe_pf_taken_q[tptr_v]  <= 1'b0;
                fe_pf_target_q[tptr_v] <= grp_lane_pc[gl] + CORE_XLEN'(grp_lane_len[gl]);
                fe_pf_len_q[tptr_v]    <= grp_lane_len[gl];
                fe_pf_is_br_q[tptr_v]  <= grp_ctl[gl].is_branch;
                fe_pf_is_jal_q[tptr_v] <= grp_ctl[gl].is_jal;
                fe_pf_is_jlr_q[tptr_v] <= grp_ctl[gl].is_jalr;
                fe_pf_is_cal_q[tptr_v] <= gp.is_call;
                fe_pf_is_ret_q[tptr_v] <= gp.is_return;
                fe_pf_ghr_q[tptr_v]    <= 64'd0;
                fe_pf_phr_q[tptr_v]    <= 16'd0;
                tptr_v = (tptr_v + 5'd1) & 5'(FE_PFIFO_N - 1);
                cnt_v  = cnt_v + 6'd1;
              end
            end
          end
        end
        fe_pf_head_q <= hptr_v;
        fe_pf_tail_q <= tptr_v;
        fe_pf_cnt_q  <= cnt_v;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      fe_br_total_ctr_q   <= 32'd0;
      fe_br_mispred_ctr_q <= 32'd0;
      fe_fbuf_hit_ctr_q   <= 32'd0;
      fe_fbuf_miss_ctr_q  <= 32'd0;
      fe_dual_push_ctr_q  <= 32'd0;
      fe_empty_cyc_ctr_q  <= 32'd0;
    end else begin
      if (fe_cmt_ctrl_valid_c) begin
        fe_br_total_ctr_q <= fe_br_total_ctr_q + 32'd1;
        if (fe_cmt_ctrl_misp_c) begin
          fe_br_mispred_ctr_q <= fe_br_mispred_ctr_q + 32'd1;
        end
      end
      if (fe_fast_fetch_en_i && fe_pkt_miss_req_c && ic_cpu_req_ready) begin
        fe_fbuf_miss_ctr_q <= fe_fbuf_miss_ctr_q + 32'd1;
      end
      if (fe_fast_fetch_en_i && fe_pkt_push_fire_c && !fe_pkt_pmp_c[0] && !fe_pkt_fault_c[0]) begin
        if (fe_pkt_lbuf_hit_c) begin
          fe_fbuf_hit_ctr_q <= fe_fbuf_hit_ctr_q + 32'(fe_pkt_push_count_c);
        end else if (fe_pkt_push_count_c == CORE_GRP_CNT_W'(2)) begin
          fe_fbuf_hit_ctr_q <= fe_fbuf_hit_ctr_q + 32'd1;
        end
      end
      if (iq_push_valid && (iq_push_count == CORE_GRP_CNT_W'(2))) begin
        fe_dual_push_ctr_q <= fe_dual_push_ctr_q + 32'd1;
      end
      if ((dbuf_occupancy == {CORE_DBUF_CNT_W{1'b0}}) && !wfi_halt) begin
        fe_empty_cyc_ctr_q <= fe_empty_cyc_ctr_q + 32'd1;
      end
    end
  end

  assign o_fe_br_total_ctr   = fe_br_total_ctr_q;
  assign o_fe_br_mispred_ctr = fe_br_mispred_ctr_q;
  assign o_fe_fbuf_hit_ctr   = fe_fbuf_hit_ctr_q;
  assign o_fe_fbuf_miss_ctr  = fe_fbuf_miss_ctr_q;
  assign o_fe_dual_push_ctr  = fe_dual_push_ctr_q;
  assign o_fe_empty_cyc_ctr  = fe_empty_cyc_ctr_q;

  // ==========================================================================
  // 3. Rename
  // ==========================================================================
  mosaic_rename #(.LANES(CORE_ALLOC_N), .COMMIT_LANES(CORE_RET_N)) u_rename (
      .clk              (clk),
      .rst              (rst),
      .alloc_req        (ren_alloc_req),
      .alloc_rd         (alloc_rd_w),
      .alloc_is_fp      (ren_alloc_is_fp),
      .alloc_accepted   (ren_alloc_accepted),
      .alloc_exhausted  (ren_alloc_exhausted),
      .alloc_squashed   (ren_alloc_squashed),
      .alloc_is_x0      (ren_alloc_is_x0),
      .alloc_new_valid  (ren_alloc_new_valid),
      .alloc_new_tag    (ren_new_tag),
      .alloc_new_gen    (ren_new_gen),
      .alloc_old_valid  (),
      .alloc_old_tag    (),
      .alloc_old_gen    (),
      // I-032, wired by I-029: while the fabric is on, each allocation lane's
      // destination is biased to the home bank of that lane's own
      // allocation-time cluster (producer locality -- cluster c's home bank is
      // bank c; dispatch exports the per-lane bank). It is a *preference with
      // a fallback*, proven by CASE=rename.bank_bias_exhaustion to change only
      // which legal free tag is chosen and never whether an allocation
      // succeeds. With the fabric off it is the pre-I-032 allocator, bit for
      // bit.
      .alloc_bias_en    (fab_dyn_bank),
      .alloc_bias_bank  (fab_alloc_bank),
      .rs_addr          (ren_rs_addr),
      .rs_is_fp         (ren_rs_is_fp),
      .rs_is_x0         (ren_rs_is_x0),
      .rs_ready         (),
      .rs_bypass        (ren_rs_bypass),
      .rs_tag           (ren_rs_tag),
      .rs_gen           (ren_rs_gen),
      .wb_valid         (ren_wb_valid),
      .wb_tag           (ren_wb_tag),
      .wb_gen           (ren_wb_gen),
      .wb_accepted      (ren_wb_accepted),
      .wb_stale         (ren_wb_stale),
      .wb_duplicate     (ren_wb_duplicate),
      .wb1_valid        (ren_wb1_valid),
      .wb1_tag          (ren_wb1_tag),
      .wb1_gen          (ren_wb1_gen),
      .wb1_accepted     (ren_wb1_accepted),
      .wb1_stale        (ren_wb1_stale),
      .wb1_duplicate    (ren_wb1_duplicate),
      .free_valid       (1'b0),
      .free_tag         ({CORE_TAG_W{1'b0}}),
      .free_gen         ({CORE_IGEN_W{1'b0}}),
      .free_accepted    (),
      .free_stale       (),
      .free_double      (),
      .commit_valid     (ren_commit_valid),
      .commit_rd        (ren_commit_rd),
      .commit_is_fp     (ren_commit_is_fp),
      .commit_tag       (ren_commit_tag),
      .commit_gen       (ren_commit_gen),
      .commit_accepted  (),
      .commit_x0_dropped(),
      // ------------------------------------------------------- the checkpoint
      // The redirect pulse is also the cycle the branch's own commit has landed:
      // `mosaic_retire`'s commit is combinational with the retire
      // acknowledgement, so at the cycle *after* the branch retires the branch's
      // mapping is in the committed map and nothing younger has allocated (the
      // barrier in section 12 is what makes the second half true). That is the
      // one cycle in which the speculative map equals the committed map, which
      // is exactly the precondition `mosaic_rename` documents for a checkpoint
      // it will later accept a squash to. It is sampled here rather than assumed.
      //
      // The squash follows one cycle after the checkpoint, when the restore can
      // no longer race the commit that funded it. `mosaic_rename` refuses
      // allocation in a squash cycle, and dispatch is held by `recovering` for
      // the same cycle, so the two cannot collide.
      //
      // Under the barrier the squash restores a state that is already correct --
      // that is the point of the barrier. It is wired, and the case asserts
      // `ckpt_committed` held at the checkpoint and that the squash was
      // *accepted*, so the precondition is proved rather than trusted: the day
      // the barrier is lifted (I-018's saved-map controller), a squash that is
      // no longer a no-op lands on the same signal, and a checkpoint taken off
      // the boundary is refused and counted instead of silently corrupting the
      // map.
      .ckpt_valid       (ren_ckpt_valid),
      .squash           (ren_squash),
      .flush_restore    (ren_flush_restore),
      .squash_accepted  (ren_squash_accepted),
      .squash_underflow (ren_squash_underflow),
      .squash_not_committed (ren_squash_not_committed),
      .ckpt_committed   (ren_ckpt_committed),
      .journal_overflow (ren_journal_overflow),
      .free_count       (ren_free_count),
      .journal_free_count(ren_journal_free_count),
      .dbg_free_mask    (),
      .dbg_gen_valid    (ren_gen_valid),
      .dbg_wb_done      (o_dbg_wb_done),
      .dbg_tag_gen      (),
      .dbg_spec_map     (o_dbg_spec_map),
      .dbg_cmt_map      (),
      .dbg_spec_map_fp  (),
      .dbg_cmt_map_fp   (),
      .dbg_j_len        ()
  );

  // ==========================================================================
  // 4. Descriptor store
  // ==========================================================================
  for (genvar lane = 0; lane < CORE_ALLOC_N; lane++) begin : g_descriptor_class
    logic ord_load_c;
    assign ord_load_c = fe_fast_fetch_en_i &&
                        (dbuf_ctl[lane].mem_kind == mosaic_pkg::MEM_LOAD) &&
                        !dbuf_ctl[lane].h_guest &&
                        !dbuf_ctl[lane].mem_size[2];
    assign desc_wr_special[lane] = !dbuf_ctl[lane].valid || dbuf_ctl[lane].is_branch ||
        dbuf_ctl[lane].is_jal || dbuf_ctl[lane].is_jalr ||
        ((dbuf_ctl[lane].mem_kind != mosaic_pkg::MEM_NONE) && !ord_load_c) ||
        dbuf_ctl[lane].is_system || dbuf_ctl[lane].is_miscmem || dbuf_ctl[lane].is_vec;
  end

  mosaic_macro_desc #(.ALLOC_LANES(CORE_ALLOC_N), .RET_LANES(CORE_RET_N)) u_desc (
      .clk             (clk),
      .rst             (rst),
      .wr_valid         (desc_wr_valid),
      .wr_index         (desc_wr_index),
      .wr_tag           (desc_wr_tag),
      .wr_gen           (desc_wr_gen),
      .wr_rd            (desc_wr_rd),
      .wr_reg_we        (desc_wr_reg_we),
      .wr_is_store      (desc_wr_is_store),
      .wr_len           (desc_wr_len),
      .wr_insn          (desc_wr_insn),
      .wr_special       (desc_wr_special),
      .rd_valid         (),
      .rd_index         (rob_head_index),
      .rd_tag           (),
      .rd_gen           (desc_gen),
      .rd_rd            (desc_rd),
      .rd_reg_we        (desc_reg_we),
      .rd_is_store      (desc_is_store),
      .rd_len           (desc_len),
      .rd_insn          (desc_insn),
      .rd_special       (desc_special),
      .clr_valid       (retire_clr_valid),
      .clr_index       (retire_clr_index),
      .o_write_ctr     (),
      .o_clear_ctr     (),
      .o_live_ctr      (desc_live_ctr)
  );

  // ==========================================================================
  // 5. ROB
  // ==========================================================================
  mosaic_rob #(.ALLOC_LANES(CORE_ALLOC_N), .RET_LANES(CORE_RET_N)) u_rob (
      .clk             (clk),
      .rst             (rst),
      .alloc_valid     (rob_alloc_valid),
      .alloc_tag       (rob_alloc_tag),
      .alloc_pc        (rob_alloc_pc),
      .alloc_num_uops  (rob_alloc_num_uops),
      .alloc_exc       (rob_alloc_exc),
      .alloc_open      (rob_alloc_open),
      .alloc_ok        (rob_alloc_ok),
      .alloc_refused   (rob_alloc_refused),
      .alloc_full      (),
      .alloc_bad_uops  (),
      .alloc_index     (rob_alloc_index),
      .alloc_gen       (rob_alloc_gen),
      .close_valid     (1'b0),
      .close_index     ({CORE_IDX_W{1'b0}}),
      .close_gen       ({CORE_RGEN_W{1'b0}}),
      .close_ok        (),
      .close_stale     (),
      .cmp_valid       (rob_cmp_valid),
      .cmp_index       (rob_cmp_index),
      .cmp_gen         (rob_cmp_gen),
      .cmp_uop         (rob_cmp_uop),
      .cmp_exc         (rob_cmp_exc),
      .cmp_accepted    (rob_cmp_accepted),
      .cmp_duplicate   (rob_cmp_duplicate),
      .cmp_stale       (rob_cmp_stale),
      .cmp_bad_uop     (rob_cmp_bad_uop),
      .cmp1_valid      (rob_cmp1_valid),
      .cmp1_index      (rob_cmp1_index),
      .cmp1_gen        (rob_cmp1_gen),
      .cmp1_uop        (rob_cmp1_uop),
      .cmp1_exc        (rob_cmp1_exc),
      .cmp1_accepted   (rob_cmp1_accepted),
      .cmp1_duplicate  (rob_cmp1_duplicate),
      .cmp1_stale      (rob_cmp1_stale),
      .cmp1_bad_uop    (rob_cmp1_bad_uop),
      .retire_req      (ret_req_gated),
      .retire_ack      (rob_retire_ack),
      .head_valid      (rob_head_valid),
      .head_ready      (rob_head_ready),
      .head_replay     (),
      .head_complete   (rob_head_complete),
      .head_exc        (rob_head_exc),
      .head_closed     (),
      .head_index      (rob_head_index),
      .head_gen        (rob_head_gen),
      .head_tag        (rob_head_tag),
      .head_pc         (rob_head_pc),
      .head_num_uops   (),
      .head_done_mask  (),
      .head_done_cnt   (),
      .flush_valid     (rob_flush_pulse),
      .obs_index       ({CORE_IDX_W{1'b0}}),
      .obs_valid       (),
      .obs_gen         (),
      .obs_tag         (),
      .obs_pc          (),
      .obs_num_uops    (),
      .obs_done_mask   (),
      .obs_done_cnt    (),
      .obs_exc         (),
      .obs_closed      (),
      // I-060: the PC of the load the endpoint is serving. The endpoint's
      // in-flight transaction identity carries the ROB slot the load occupies
      // (one uop per macro, so the memory macro's slot is the load's slot), and
      // the ROB is where that slot's PC lives.
      .rd_index_i      (ep_mem_rob_index),
      .rd_pc_o         (loc_txn_pc),
      .o_head_ptr      (),
      .o_alloc_ptr     (rob_alloc_ptr),
      .o_occupied      (rob_occupied),
      .o_free          (rob_free_rob),
      .o_alloc_total   (),
      .o_retired_total (),
      .o_squashed_total(),
      .o_gen_counter   ()
  );

  // ==========================================================================
  // 6. Clusters
  // ==========================================================================
  // One mosaic_cluster per configured index: the elaborated topology. Every
  // cluster owns its own insert bus (from dispatch's per-cluster ports), its
  // own wakeup input, flush, WB producer slot, redirect-arbiter request port
  // and observation counters. The shared MUL/DIV and FP units are reached
  // through cluster 0's queue -- dispatch pins those macros to cluster 0 -- so
  // only cluster 0's md/fp grant ports carry the shared-unit request; every
  // other cluster's ports are structurally quiescent and their ready inputs
  // are held high.
  logic [CORE_CLUSTERS-1:0]                 redir_req_valid_p;
  logic [CORE_CLUSTERS-1:0][CORE_XLEN-1:0]  redir_req_pc_p;
  logic [CORE_CLUSTERS-1:0][CORE_IDX_W-1:0] redir_req_idx_p;
  logic [CORE_CLUSTERS-1:0][CORE_RGEN_W-1:0] redir_req_gen_p;
  logic [CORE_CLUSTERS-1:0]                 redir_req_taken_p;

  localparam int unsigned CORE_CLU1_IDX = (CORE_CLUSTERS >= 2) ? 1 : 0;
  logic                      early_wu_c0_v_c, early_wu_c1_v_c, early_wu_lq_v_c;
  logic [CORE_TAG_W-1:0]     early_wu_c0_tag_c, early_wu_c1_tag_c, early_wu_lq_tag_c;
  logic [CORE_IGEN_W-1:0]    early_wu_c0_gen_c, early_wu_c1_gen_c, early_wu_lq_gen_c;
  logic [CORE_XLEN-1:0]      early_wu_c0_val_c, early_wu_c1_val_c, early_wu_lq_val_c;

  assign early_wu_c0_v_c   = fe_fast_fetch_en_i && c_wb_valid[0] &&
                             !redirect_valid && !recovering && !trap_decision &&
                             c_wb_ev[0].value_valid && !c_wb_ev[0].dst.x0 &&
                             !c_wb_ev[0].exc.valid &&
                             (c_wb_ev[0].dst.tag != {CORE_TAG_W{1'b0}});
  assign early_wu_c0_tag_c = c_wb_ev[0].dst.tag;
  assign early_wu_c0_gen_c = c_wb_ev[0].dst.gen[CORE_IGEN_W-1:0];
  assign early_wu_c0_val_c = c_wb_ev[0].value;

  assign early_wu_c1_v_c   = fe_fast_fetch_en_i && (CORE_CLUSTERS >= 2) &&
                             !redirect_valid && !recovering && !trap_decision &&
                             c_wb_valid[CORE_CLU1_IDX] &&
                             c_wb_ev[CORE_CLU1_IDX].value_valid &&
                             !c_wb_ev[CORE_CLU1_IDX].dst.x0 &&
                             !c_wb_ev[CORE_CLU1_IDX].exc.valid &&
                             (c_wb_ev[CORE_CLU1_IDX].dst.tag != {CORE_TAG_W{1'b0}});
  assign early_wu_c1_tag_c = c_wb_ev[CORE_CLU1_IDX].dst.tag;
  assign early_wu_c1_gen_c = c_wb_ev[CORE_CLU1_IDX].dst.gen[CORE_IGEN_W-1:0];
  assign early_wu_c1_val_c = c_wb_ev[CORE_CLU1_IDX].value;

  assign early_wu_lq_v_c   = fe_fast_fetch_en_i && lq_result_valid &&
                             !redirect_valid && !recovering && !trap_decision &&
                             !lq_result_fault && !lq_result_dst_x0 &&
                             (lq_result_dst_tag != {CORE_TAG_W{1'b0}});
  assign early_wu_lq_tag_c = lq_result_dst_tag;
  assign early_wu_lq_gen_c = lq_result_dst_gen;
  assign early_wu_lq_val_c = lq_wb_ev.value;

  for (genvar c = 0; c < CORE_CLUSTERS; c++) begin : g_cluster
    mosaic_cluster #(
        .HART_ID (HART_ID)
    ) u_cluster (
        .clk             (clk),
        .rst             (rst),
        .ins_valid       (c_ins_valid[c]),
        .ins_ready       (c_ins_ready[c]),
        .ins_uop         (c_ins_uop[c]),
        .ins_meta        (c_ins_meta[c]),
        .ins_imm         (c_ins_imm[c]),
        .ins_src1_tag    (c_s1_tag[c]),
        .ins_src1_gen    (c_s1_gen[c]),
        .ins_src1_ready  (c_s1_rdy[c]),
        .ins_src1_val    (c_s1_val[c]),
        .ins_src2_tag    (c_s2_tag[c]),
        .ins_src2_gen    (c_s2_gen[c]),
        .ins_src2_ready  (c_s2_rdy[c]),
        .ins_src2_val    (c_s2_val[c]),
        .ins_src3_tag    (c_s3_tag[c]),
        .ins_src3_gen    (c_s3_gen[c]),
        .ins_src3_ready  (c_s3_rdy[c]),
        .ins_src3_val    (c_s3_val[c]),
        .ins_dst_tag     (c_dst_tag[c]),
        .ins_dst_gen     (c_dst_gen[c]),
        .wu_valid        (wu_valid),
        .wu_tag          (wu_tag),
        .wu_gen          (wu_gen),
        .wu_val          (wu_val),
        .wu3_valid       (wu1_valid),
        .wu3_tag         (wu1_tag),
        .wu3_gen         (wu1_gen),
        .wu3_val         (wu1_val),
        .wu4_valid       (early_wu_c0_v_c),
        .wu4_tag         (early_wu_c0_tag_c),
        .wu4_gen         (early_wu_c0_gen_c),
        .wu4_val         (early_wu_c0_val_c),
        .wu5_valid       (early_wu_c1_v_c),
        .wu5_tag         (early_wu_c1_tag_c),
        .wu5_gen         (early_wu_c1_gen_c),
        .wu5_val         (early_wu_c1_val_c),
        .wu6_valid       (early_wu_lq_v_c),
        .wu6_tag         (early_wu_lq_tag_c),
        .wu6_gen         (early_wu_lq_gen_c),
        .wu6_val         (early_wu_lq_val_c),
        .flush           (cluster_flush_pulse),
        .flush_busy      (c_flush_busy[c]),
        .wb_ev           (c_wb_ev[c]),
        .wb_valid        (c_wb_valid[c]),
        .wb_ready        (c_wb_ready[c]),
        .redir_req_valid (c_redir_valid[c]),
        .redir_req_pc    (c_redir_pc[c]),
        .redir_req_rob_index (c_redir_idx[c]),
        .redir_req_rob_gen   (c_redir_gen[c]),
        .redir_req_taken (c_redir_taken[c]),
        .redir_req_ack   (fe_bpu_en_i ? c_redir_valid[c] : redir_ack_vec[c]),
        .md_req_valid    (c_md_req_valid[c]),
        .md_req_ready    (c_md_req_ready[c]),
        .md_req_op       (c_md_req_op[c]),
        .md_req_w        (c_md_req_w[c]),
        .md_req_a        (c_md_req_a[c]),
        .md_req_b        (c_md_req_b[c]),
        .md_req_rob_index(c_md_req_rob_index[c]),
        .md_req_rob_gen  (c_md_req_rob_gen[c]),
        .md_req_uop_index(c_md_req_uop_index[c]),
        .md_req_dst_tag  (c_md_req_dst_tag[c]),
        .md_req_dst_gen  (c_md_req_dst_gen[c]),
        .fp_req_valid    (c_fp_req_valid[c]),
        .fp_req_ready    (c_fp_req_ready[c]),
        .fp_req_op       (c_fp_req_op[c]),
        .fp_req_fmt      (c_fp_req_fmt[c]),
        .fp_req_rm       (c_fp_req_rm[c]),
        .fp_req_dst_fp   (c_fp_req_dst_fp[c]),
        .fp_req_src1_fp  (c_fp_req_src1_fp[c]),
        .fp_req_src2_fp  (c_fp_req_src2_fp[c]),
        .fp_req_iw       (c_fp_req_iw[c]),
        .fp_req_is       (c_fp_req_is[c]),
        .fp_req_a        (c_fp_req_a[c]),
        .fp_req_b        (c_fp_req_b[c]),
        .fp_req_c        (c_fp_req_c[c]),
        .fp_req_rob_index(c_fp_req_rob_index[c]),
        .fp_req_rob_gen  (c_fp_req_rob_gen[c]),
        .fp_req_uop_index(c_fp_req_uop_index[c]),
        .fp_req_dst_tag  (c_fp_req_dst_tag[c]),
        .fp_req_dst_gen  (c_fp_req_dst_gen[c]),
        .o_occupied      (),
        .o_count         (c_count[c]),
        .o_full          (),
        .o_dst_conflict  (),
        .o_ins_total     (c_ins_total[c]),
        .o_grant_total   (c_grant_total[c]),
        .o_kill_total    (c_kill_total[c]),
        .o_grant_valid   (c_grant_valid[c]),
        .o_grant_uop     (c_grant_uop[c]),
        .o_alu_ctr       (c_alu_ctr[c]),
        .o_branch_ctr    (c_br_ctr[c]),
        .o_md_ctr        (c_md_ctr[c]),
        .o_refuse_ctr    (),
        .o_purge_ctr     (),
        .o_wu_miss_ctr   (),
        .fab_dyn         (fab_dyn_bp),
        .o_wu2_matched   (c_wu2_matched[c]),
        .o_bp_captured_ctr(c_bp_captured[c]),
        .o_bp_unauth_ctr (c_bp_unauth[c]),
        .o_bp_flush_ctr  (c_bp_flush[c]),
        .fast_flush_i    (fe_fast_fetch_en_i),
        .fast_bypass_i   (fe_fast_fetch_en_i)
    );

    // The redirect arbiter's packed per-cluster request set.
    assign redir_req_valid_p[c] = c_redir_valid[c];
    assign redir_req_pc_p[c]    = c_redir_pc[c];
    assign redir_req_idx_p[c]   = c_redir_idx[c];
    assign redir_req_gen_p[c]   = c_redir_gen[c];
    assign redir_req_taken_p[c] = c_redir_taken[c];

    if (c == 0) begin : g_shared_route
      // Cluster 0's queue holds the MUL/DIV and FP macros, so its grant is the
      // shared units' request port.
      assign md_req_valid     = c_md_req_valid[0];
      assign c_md_req_ready[0] = md_req_ready;
      assign md_req_op        = c_md_req_op[0];
      assign md_req_w         = c_md_req_w[0];
      assign md_req_a         = c_md_req_a[0];
      assign md_req_b         = c_md_req_b[0];
      assign md_req_rob_index = c_md_req_rob_index[0];
      assign md_req_rob_gen   = c_md_req_rob_gen[0];
      assign md_req_uop_index = c_md_req_uop_index[0];
      assign md_req_dst_tag   = c_md_req_dst_tag[0];
      assign md_req_dst_gen   = c_md_req_dst_gen[0];
      assign fp_req_valid     = c_fp_req_valid[0];
      assign c_fp_req_ready[0] = fp_req_ready;
      assign fp_req_op        = c_fp_req_op[0];
      assign fp_req_fmt       = c_fp_req_fmt[0];
      assign fp_req_rm        = c_fp_req_rm[0];
      assign fp_req_dst_fp    = c_fp_req_dst_fp[0];
      assign fp_req_src1_fp   = c_fp_req_src1_fp[0];
      assign fp_req_src2_fp   = c_fp_req_src2_fp[0];
      assign fp_req_iw        = c_fp_req_iw[0];
      assign fp_req_is        = c_fp_req_is[0];
      assign fp_req_a         = c_fp_req_a[0];
      assign fp_req_b         = c_fp_req_b[0];
      assign fp_req_c         = c_fp_req_c[0];
      assign fp_req_rob_index = c_fp_req_rob_index[0];
      assign fp_req_rob_gen   = c_fp_req_rob_gen[0];
      assign fp_req_uop_index = c_fp_req_uop_index[0];
      assign fp_req_dst_tag   = c_fp_req_dst_tag[0];
      assign fp_req_dst_gen   = c_fp_req_dst_gen[0];
    end else begin : g_quiescent_shared
      // F/D (I-050): clusters above 0 never receive an FP or MUL/DIV macro
      // (dispatch pins them to cluster 0), so the ports are quiescent and the
      // units are always "ready" for them.
      assign c_md_req_ready[c] = 1'b1;
      assign c_fp_req_ready[c] = 1'b1;
    end
  end
  // The shared MUL/DIV route's execution counter is cluster 0's.
  logic [31:0] md_ctr;
  assign md_ctr = c_md_ctr[0];

  // ==========================================================================
  // 7. Independent iterative engines sharing one admission and WB port
  // ==========================================================================
  mosaic_md_unit #(.HART_ID(HART_ID)) u_md_unit (
      .clk             (clk),
      .rst             (rst),
      .req_valid       (md_req_valid),
      .req_ready       (md_req_ready),
      .req_op          (md_req_op),
      .req_w           (md_req_w),
      .req_a           (md_req_a),
      .req_b           (md_req_b),
      .req_rob_index   (md_req_rob_index),
      .req_rob_gen     (md_req_rob_gen),
      .req_uop_index   (md_req_uop_index),
      .req_dst_tag     (md_req_dst_tag),
      .req_dst_gen     (md_req_dst_gen),
      .flush_i         (redirect_valid),
      .wb_ev           (md_wb_ev),
      .wb_valid        (md_wb_valid),
      .wb_ready        (md_wb_ready),
      .o_busy          (),
      .o_accepted_ctr  (),
      .o_completed_ctr (),
      .o_cancelled_ctr (),
      .o_killed_res_ctr(),
      .fast_mul_en_i   (fe_fast_fetch_en_i)
  );

  // ==========================================================================
  // 7a-0. The FP and vector unit counts (docs/scalability-plan.md S-3)
  // ==========================================================================
  // FP count selects independent engines within mosaic_fp_unit. One admission
  // port routes successive macros to available engines; fair, held completion
  // arbitration drains them through the shared FP/MUL writeback port. Each
  // engine retains its own speculative identity and flags. This count is per
  // mosaic_core instance, not an aggregate shared resource across hart cores.
  //
  // Vector units and physical lanes form a real E-by-L execution pool sharing
  // one head descriptor and architectural VRF, with a read-before-write barrier.
  // Invalid counts fail elaboration rather than silently narrowing the machine.
  //
  // The same refusal covers the three fabric hardware counts this module owns,
  // each of which the schema and config_check cap for the same reason:
  //
  //   * Clusters. One mosaic_cluster instance is generated per configured
  //     index, and the dispatch, redirect-arbiter and writeback paths own one
  //     port set per instance (the generated g_cluster fabric). A count
  //     outside the schema's 1..4 has no owner and fails elaboration.
  //   * MUL/DIV. The configured per-core pool retains independent identities
  //     and arbitrates completed engines through the existing shared WB port.
  //   * Load/store. Configured independent physical pipes share tagged cache
  //     ownership, one architectural reservation and serialized store drain.
  localparam int unsigned CORE_FP_UNITS     = mosaic_cfg_pkg::MOSAIC_FP_UNITS;
  localparam int unsigned CORE_MULDIV_UNITS = mosaic_cfg_pkg::MOSAIC_MULDIV_UNITS;
  localparam int unsigned CORE_LSU_UNITS    = mosaic_cfg_pkg::MOSAIC_LSU_UNITS;

  generate
    if (CORE_FP_UNITS < 1) begin : g_bad_fp_units_low
      mosaic_core_contract_violation u_fp_units_low();
    end
    if ((CORE_FP_UNITS > 4) || (CORE_FP_UNITS > CORE_ROB_N)) begin : g_bad_fp_units_high
      mosaic_core_contract_violation u_fp_units_high();
    end
    if (CORE_VEC_UNITS < 1) begin : g_bad_vec_units_low
      mosaic_core_contract_violation u_vec_units_low();
    end
    if (CORE_VEC_UNITS > 4 || CORE_VEC_LANES < 1 ||
        CORE_VEC_SLOTS > 8) begin : g_bad_vec_units_high
      mosaic_core_contract_violation u_vec_units_high();
    end
    if (CORE_CLUSTERS < 1 || CORE_CLUSTERS > 4) begin : g_bad_clusters
      mosaic_core_contract_violation u_clusters();
    end
    if (CORE_MULDIV_UNITS < 1 || CORE_MULDIV_UNITS > 4 ||
        CORE_MULDIV_UNITS > CORE_ROB_N) begin : g_bad_muldiv_units
      mosaic_core_contract_violation u_muldiv_units();
    end
    if (CORE_LSU_UNITS < 1 || CORE_LSU_UNITS > 2) begin : g_bad_lsu_units
      mosaic_core_contract_violation u_lsu_units();
    end
  endgenerate

  // ==========================================================================
  // 7a. The shared floating-point unit and the FP flag sideband (I-050)
  // ==========================================================================
  // The FP unit is reached exactly as the shared MUL/DIV unit is: cluster 0
  // grants an FP macro to its request port, the unit executes it with the
  // operands the issue queue captured, and the completion comes back as an
  // ordinary writeback event. It is speculative -- the operation runs as soon as
  // its sources are ready -- which is what makes "an executed but squashed FP
  // operation" a real state for the precise-fflags rule to handle.
  mosaic_fp_unit #(
      .HART_ID (HART_ID)
  ) u_fp (
      .clk             (clk),
      .rst             (rst),
      .req_valid       (fp_req_valid),
      .req_ready       (fp_req_ready),
      .req_op          (fp_req_op),
      .req_fmt         (fp_req_fmt),
      .req_rm          (fp_req_rm),
      .req_dst_fp      (fp_req_dst_fp),
      .req_src1_fp     (fp_req_src1_fp),
      .req_src2_fp     (fp_req_src2_fp),
      .req_iw          (fp_req_iw),
      .req_is          (fp_req_is),
      .req_a           (fp_req_a),
      .req_b           (fp_req_b),
      .req_c           (fp_req_c),
      .req_rob_index   (fp_req_rob_index),
      .req_rob_gen     (fp_req_rob_gen),
      .req_uop_index   (fp_req_uop_index),
      .req_dst_tag     (fp_req_dst_tag),
      .req_dst_gen     (fp_req_dst_gen),
      .frm_i           (o_csr_frm),
      .flush_i         (redirect_valid),
      .wb_ev           (fp_wb_ev),
      .wb_valid        (fp_wb_valid),
      .wb_ready        (fp_wb_ready),
      .wb_fflags       (fp_wb_fflags),
      .wb_modifies_fs  (),
      .o_busy          (),
      .o_issue_ctr     (o_fp_issue_ctr),
      .o_commit_ctr    (o_fp_commit_ctr),
      .o_flags_ctr     (o_fp_flags_ctr)
  );

  assign o_fp_merge_ctr = fp_merge_ctr;

  // ---------------------------------------------------- the vector evidence
  assign o_vec_vtype    = vec_vtype;
  assign o_vec_vl       = vec_vl;
  assign o_vec_vstart   = vec_vstart;
  assign o_vec_vcsr     = vec_vcsr;
`ifdef MOSAIC_LANE_MUTANT_VLEN_LEAK
  // NEGATIVE CONTROL: the runtime lane quota leaks into the architectural VLEN
  // read-back. The lane count must only change throughput, never VLEN; with
  // this define `vlenb` reads 16 + quota and the resize case's invariance check
  // fails with the value the DUT reported.
  assign o_vec_vlenb    = vec_vlenb + {60'd0, lane_quota};
`else
  assign o_vec_vlenb    = vec_vlenb;
`endif
  assign o_vec_vlmax    = vec_vlmax;
  assign o_vec_vill     = vec_vill;
  assign o_vec_macro_ctr = vec_macro_ctr;
  assign o_vec_elem_ctr  = vec_elem_ctr;
  assign o_vec_trap_ctr  = vec_trap_ctr;
  assign o_vec_retire_ctr = vec_retire_ctr;
  assign o_vec_fault_ctr  = vec_fault_ctr;
  assign o_vec_lsu_req_ctr = vec_lsu_req_ctr;
  assign o_vec_chain_accept_ctr = {16'd0, vec_chain_pkt_accept_ctr};
  assign o_vec_chain_refuse_ctr = {16'd0, vec_chain_pkt_refuse_ctr};
  assign o_vec_desc_alloc_ctr   = {16'd0, vec_desc_alloc_ctr};
  assign o_vec_desc_release_ctr = {16'd0, vec_desc_release_ctr};
  assign o_vec_alu_elems        = {24'd0, vec_alu_elems};
  assign o_vec_alu_src_rd_ctr   = vec_alu_src_rd_ctr;
  assign o_vec_alu_acc          = vec_alu_acc;
  assign o_vec_vrf_rd_ctr       = vec_vrf_rd_gnt_ctr;
  assign o_vec_vrf_wr_ctr       = vec_vrf_wr_gnt_ctr;
  assign o_vec_vrf_bad_ctr      = vec_vrf_rd_bad_ctr;
  assign o_vec_vrf_rows         = vec_vrf_rows;
  assign o_vec_vrf_banks        = vec_vrf_banks;
  // dbg0: the descriptor's legality decision and the restart controller's
  // outcome. dbg1: the descriptor's own record and the ALU's element walk.
  // dbg2: the chain's identity discipline and the vector CSR port's handshake.
  assign o_vec_dbg0 = { 8'd0, vec_desc_reason[3:0], vec_desc_sew_log2[2:0],
                        vec_desc_lmul_exp[3:0], vec_desc_elem_count[7:0],
                        vec_desc_vtype_legal, vec_desc_cfg_legal,
                        vec_desc_accepting, vec_desc_rob_entries_used[7:0],
                        vec_desc_fault_valid_out, vec_desc_fault_elem_out[6:0],
                        vec_desc_fault_code_out[3:0],
                        vec_rst_complete, vec_rst_retire_ok, vec_rst_fof_trim,
                        vec_rst_vl_write, vec_rst_restart_ready,
                        vec_rst_prefix_agree, vec_rst_vl_new[7:0] };
  assign o_vec_dbg1 = { 3'd0, vec_rst_restart_vstart[6:0], vec_rst_elems_committed[7:0],
                        vec_desc_vd_out[4:0], vec_desc_vl[7:0],
                        vec_desc_vstart[6:0], vec_desc_elems_done[7:0],
                        vec_alu_sat, vec_alu_cur[7:0],
                        vec_alu_trace_elem[7:0], vec_mem_req_size[3] };
  assign o_vec_dbg2 = { 6'd0, vec_desc_rob_index[CORE_IDX_W-1:0],
                        vec_desc_rob_gen[CORE_RGEN_W-1:0],
                        vec_desc_uop_index[CORE_UOP_W-1:0],
                        vec_chain_valid, vec_chain_done, vec_chain_fault,
                        vec_chain_fault_elem[6:0], vec_chain_gen[CORE_RGEN_W-1:0],
                        vec_chain_vd[4:0], vec_chain_p_alloc_ready,
                        (|vec_chain_p_wr_accept), vec_csr_ready, vec_csr_commit,
                        vec_cfg_gen };

  // Port 2 is shared by the shared MUL/DIV unit and the FP unit. They are never
  // offered to the arbiter in the same cycle: FP wins, and the MUL/DIV result is
  // held by its own ready/valid handshake until the next cycle -- the same
  // sharing rule port 3 uses for the memory path and the CSR/system unit.
  assign port2_valid = fp_wb_valid | md_wb_valid | ext_borrow_wb_valid_i;
  assign port2_ev    = fp_wb_valid ? fp_wb_ev : (md_wb_valid ? md_wb_ev : ext_borrow_wb_ev_i);
  assign fp_wb_ready = port2_ready;
  assign md_wb_ready = port2_ready && !fp_wb_valid;
  assign ext_borrow_wb_ready_o = port2_ready && !fp_wb_valid && !md_wb_valid;

  // ---------------------------------------------------- the FP flag sideband
  // The flags of a speculative FP completion are recorded against its ROB slot
  // when the writeback path takes the completion, and merged into fcsr only when
  // that slot retires. An allocation clears its slot's record (so a recycled
  // slot cannot inherit stale flags), a completion sets it, and every redirect
  // or trap clears all records -- which is exactly why a squashed FP operation
  // contributes nothing to the architectural flags.
  integer fp_i;
  always_ff @(posedge clk) begin
    if (rst) begin
      for (fp_i = 0; fp_i < CORE_ROB_N; fp_i++) begin
        fp_flag_v_mem[fp_i]       <= 1'b0;
        fp_flag_gen_mem[fp_i]     <= {CORE_RGEN_W{1'b0}};
        fp_flag_mem[fp_i]         <= 5'd0;
        fp_state_wr_mem[fp_i]     <= 1'b0;
        fp_state_dep_mem[fp_i]    <= 1'b0;
        fp_load_box_mem[fp_i]     <= 2'b00;
        fp_dst_mem[fp_i]          <= 1'b0;
      end
      fp_merge_ctr <= 32'd0;
    end else begin
      for (int lane = 0; lane < CORE_ALLOC_N; lane++) begin
        if (desc_wr_valid[lane]) begin
          fp_flag_v_mem[desc_wr_index[lane]] <= 1'b0;
          fp_state_wr_mem[desc_wr_index[lane]] <= dbuf_ctl[lane].fp_modifies_state;
          // The FS legality predicate. Vector macros are excluded: the vector
          // engine gates its FP macros at launch, at the same architectural
          // boundary, with the same field.
          fp_state_dep_mem[desc_wr_index[lane]] <= !dbuf_ctl[lane].is_vec &&
              (dbuf_ctl[lane].fp_dst_fp || dbuf_ctl[lane].fp_src1_fp ||
               dbuf_ctl[lane].fp_src2_fp || dbuf_ctl[lane].fp_modifies_state);
          fp_dst_mem[desc_wr_index[lane]] <= dbuf_ctl[lane].fp_dst_fp && dbuf_ctl[lane].reg_write;
          h_guest_mem[desc_wr_index[lane]] <= dbuf_ctl[lane].h_guest;
          h_exec_mem[desc_wr_index[lane]] <= dbuf_ctl[lane].h_exec;
        end
      end
      if (fp_wb_valid && fp_wb_ready) begin
        fp_flag_v_mem[fp_wb_ev.id.rob_index]   <= 1'b1;
        fp_flag_gen_mem[fp_wb_ev.id.rob_index] <= fp_wb_ev.id.rob_gen;
        fp_flag_mem[fp_wb_ev.id.rob_index]     <= fp_wb_fflags;
      end
      // The FP-load NaN-box predicate, recorded at the load's memory insert:
      // a word-sized FP load gets the 32-bit box, a half-sized one the 48-bit
      // box (Zfhmin's flh), and anything else no box.
      if (disp_mem_valid && disp_mem_ready && !disp_mem_is_store) begin
        fp_load_box_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] <=
            !disp_mem_is_fp ? 2'b00
            : (disp_mem_size == mosaic_pkg::SZ_WORD) ? 2'b01
            : (disp_mem_size == mosaic_pkg::SZ_HALF) ? 2'b10 : 2'b00;
      end
      if (rob_flush_pulse) begin
        for (fp_i = 0; fp_i < CORE_ROB_N; fp_i++) begin
          fp_flag_v_mem[fp_i] <= 1'b0;
        end
      end
      if (|fp_merge_valid) begin
        fp_merge_ctr <= fp_merge_ctr + 32'd1;
      end
    end
  end

  // ==========================================================================
  // 7b. The integrated vector engine (I-059)
  // ==========================================================================
  // One vector *macro* is resolved here, at the ROB head, exactly as a system
  // macro is in section 10b -- and for the same reasons. A vector instruction's
  // configuration (vtype/vl/vstart) must be the one every older instruction
  // left, and its element progress and memory side effects must not be visible
  // until it retires. Resolving it at the head gives both: the head is the oldest
  // unretired instruction, so "at the head" *is* "after everything older".
  //
  // Dispatch holds allocation while the macro is live (`vec_block` below), so
  // the machine behind it is empty when it executes. That is what makes the
  // engine's ownership of the data port and of the VRF safe, and it is the price
  // this integration pays for not renaming vector registers: the VRF holds the
  // 32 architectural vector registers, and vector instructions are serialized.
  //
  // The engine is a sequencer over the seven I-051..I-058 units:
  //
  //   vec_cfg      the vset{i}vl{i} commit point, the seven vector CSRs, and the
  //                vtype the descriptor and the execution units read
  //   vec_desc     the legality authority (queried with the live configuration
  //                when the macro reaches the head) and the element bitmap
  //   mosaic_vrf   the 32-register vector file, one read slot and one write port
  //   vec_alu      the integer/mask/permute lane for vadd/vsub/vand/vor/vxor
  //   vec_fp       the floating-point lane for the OPFVV/OPFVF families (I-055)
  //   vec_lsu      the memory packetizer for unit-stride loads and stores
  //   vec_restart  the partial-trap/vstart/FOF controller for a memory macro
  //   vec_chain    the element-packet identity discipline (generation + vl
  //                bounds), so a packet from a cancelled macro cannot advance
  //                the descriptor
  //
  // Still deliberately not wired: vector AMO and the segmented/strided/
  // indexed/whole memory modes (no decode arm), and the integer moves
  // vmv.x.s/vmv.s.x (no decode arm; the FP scalar moves vfmv.f.s/vfmv.s.f are
  // wired and use the VOP_VSPECIAL descriptor class). Each is refused as an
  // undecoded instruction; the report names each.

  // ---------------------------------------------------------- the stage
  assign vec_at_head = vec_valid_q && rob_head_valid[0] &&
                       (rob_head_index[0] == vec_index_q) &&
                       (rob_head_gen[0] == vec_gen_q);
  // Dispatch allocates nothing while a vector macro is live. `vec_block` is the
  // level dispatch holds on; it is asserted for the whole life of the staged
  // macro, from the insert cycle to its retirement (or the redirect that kills
  // it).
  assign vec_block   = vec_valid_q;

  // --------------------------------------------------- the CSR address decode
  // The seven vector CSRs are owned by mosaic_vec_cfg, not by mosaic_csr: their
  // state is written by vset{i}vl{i} as well as by software, and the two writers
  // must see one copy. An address in this set is routed to the unit's CSR port;
  // every other address is the scalar CSR file's.
  always_comb begin
    csr_is_vec = 1'b0;
    case (csr_addr)
      12'h008, 12'h009, 12'h00A, 12'h00F,
      12'hC20, 12'hC21, 12'hC22: csr_is_vec = 1'b1;
      default: csr_is_vec = 1'b0;
    endcase
  end

  // The staged vector macro's configuration, as the engine and the units read
  // it. A live, committed value is correct here precisely because the macro is
  // resolved at the head: no younger vset can be in flight (dispatch holds
  // allocation), so this *is* the configuration the macro was issued under.

  // ------------------------------------------------------ FP/vector state gates
  // The frozen H norm (docs.riscv.org hypervisor spec 14.1.2.11): with V=1 BOTH
  // the HS-level sstatus field (mstatus.FS/VS) and the guest's vsstatus field
  // must be non-Off, so the gate tests each field for the Off *encoding* (0)
  // rather than ANDing the fields bit-wise -- Initial (01) and Clean (10) are
  // both legal. The Off exception is an illegal instruction (cause 2), never a
  // virtual instruction (22). A profile without H has csr_v tied low and the
  // vsstatus view at zero, so the second arm is dead there.
  logic fp_state_off_c;
  logic vec_fp_fs_off;
`ifdef MOSAIC_CORE_MUTANT_VEC_IGNORE_VS_OFF
  // NEGATIVE CONTROL: `mstatus.VS` == Off stops forbidding vector state, so a
  // vector instruction executes from a configuration the ISA says must trap
  // illegal. CASE=vec.integrated's vs-off phase requires the first `vsetvli` to
  // trap with mcause=2 and the engine to count one trap; with this define it
  // commits instead and both checks fail.
  assign vec_vset_vs_off = 1'b0;
`else
  assign vec_vset_vs_off = (o_csr_mstatus[10:9] == 2'b00) ||
                           (csr_v && (csr_vsstatus[10:9] == 2'b00));
`endif
  // FP state: every scalar FP instruction (arithmetic, move, load, store) and
  // every vector FP macro needs FS != Off. The vector engine checks its own
  // macros at launch (below, at the ROB head); the scalar path checks at the
  // instruction's retirement boundary, where every older mstatus write has
  // retired and the field is architectural.
`ifdef MOSAIC_CORE_MUTANT_FP_FS_OFF_IGNORED
  // NEGATIVE CONTROL: FP state Off stops being illegal, so a scalar FP
  // instruction executes and retires from a state the ISA says must trap.
  // CASE=fp.precise_flags_and_boxing's fs-off phase requires exactly one trap
  // at the FS=Off instruction; with this define the instruction commits and
  // that check names the defect.
  assign fp_state_off_c = 1'b0;
`else
  assign fp_state_off_c = (o_csr_mstatus[14:13] == 2'b00) ||
                          (csr_v && (csr_vsstatus[14:13] == 2'b00));
`endif
`ifdef MOSAIC_CORE_MUTANT_VEC_FP_FS_OFF_IGNORED
  // NEGATIVE CONTROL: the vector engine's FP half stops consulting FS, so a
  // vector FP macro launches from FP-state-Off. CASE=rvv.fp_core's fp-fs-off
  // phase requires exactly one trap; with this define the macro commits and
  // that check names the defect.
  assign vec_fp_fs_off = 1'b0;
`else
  assign vec_fp_fs_off  = fp_state_off_c;
`endif

  mosaic_vec_cfg #(
      .VLEN (CORE_VEC_VLEN)
  ) u_vec_cfg (
      .clk_i            (clk),
      .rst_i            (rst),
      .vset_valid_i     (vec_vset_valid),
      .vset_kind_i      (vec_vset_kind),
      .vset_rd_i        (vec_vset_rd),
      .vset_rs1_i       (vec_pay_q_vs1),
      .vset_rs1_val_i   (vec_src1_q),
      .vset_rs2_val_i   (vec_src2_q),
      .vset_uimm_i      (vec_vset_uimm),
      .vset_vtypei_i    (vec_vtypei),
      .vset_vs_off_i    (vec_vset_vs_off),
      .vset_illegal_o   (),
      .vset_commit_o    (),
      .vset_rd_we_o     (),
      .vset_rd_val_o    (vec_vset_rd_val),
      .o_vtype_o        (vec_vtype),
      .o_vl_o           (vec_vl),
      .o_vstart_o       (vec_vstart),
      .o_vxrm_o         (),
      .o_vxsat_o        (),
      .o_vcsr_o         (vec_vcsr),
      .o_vlenb_o        (vec_vlenb),
      .o_vlmax_o        (vec_vlmax),
      .o_vill_o         (vec_vill),
      .o_cfg_gen_o      (vec_cfg_gen),
      .snap_capture_i   (1'b0),
      .snap_valid_o     (),
      .snap_vtype_o     (),
      .snap_vl_o        (),
      .snap_vstart_o    (),
      .snap_gen_o       (),
      .replay_valid_i   (1'b0),
      .replay_gen_i     (16'd0),
      .replay_ok_o      (),
      .replay_vtype_o   (),
      .replay_vl_o      (),
      .replay_vstart_o  (),
      .exec_valid_i     (vec_desc_alloc_valid),
      .exec_vtype_dep_i (vec_pay_q_vtype_dep),
      .exec_illegal_o   (),
      .csr_valid_i      (vec_csr_valid),
      .csr_addr_i       (vec_csr_addr),
      .csr_write_i      (vec_csr_write),
      .csr_wdata_i      (vec_csr_wdata),
      .csr_priv_i       (csr_priv),
      .csr_vs_off_i     (vec_vset_vs_off),
      .csr_ready_o      (vec_csr_ready),
      .csr_illegal_o    (vec_csr_illegal),
      .csr_rdata_o      (vec_csr_rdata),
      .csr_commit_o     (vec_csr_commit)
  );

  // The descriptor's query is combinational and stateful only in its allocate
  // port: it is queried with the *live* configuration when the macro reaches the
  // head, and allocated in the cycle the engine launches it.
  assign vec_desc_class   = vec_pay_q.op_class;
  // A store has no destination group, and a load has no source groups; naming
  // the unused groups x0 keeps the overlap rules from firing on fields the
  // instruction does not use.
  assign vec_desc_vd      = (vec_pay_q.kind == 3'd3) ? 5'd0 : vec_pay_q.vd;
  assign vec_desc_vs1     = ((vec_pay_q.kind == 3'd1) || (vec_pay_q.kind == 3'd4))
                            ? vec_pay_q.vs1 : 5'd0;
  assign vec_desc_vs2     = ((vec_pay_q.kind == 3'd1) || (vec_pay_q.kind == 3'd4))
                            ? vec_pay_q.vs2
                            : (vec_pay_q.kind == 3'd3) ? vec_pay_q.vd : 5'd0;
  // vs1 names no vector register for: every scalar form (.vx/.vf -- the field
  // holds the integer/FP scalar's register number, which has no group) and the
  // OPFVV FP encodings whose rs1 field carries an operation *selector* or is
  // the scalar of a move -- the conversion group and the unary/merge/move
  // encodings all map to families 4/5/6/10/13. A scalar operand must not take
  // part in the descriptor's register-group overlap rules: vfwadd.vf v28, v16,
  // f30 at LMUL=2 is legal, and treating f30 as the vector register v30 would
  // refuse it.
  assign vec_desc_src1_scalar =
      ((vec_pay_q.kind == 3'd1) && (vec_pay_q.form != 2'd0)) ||
      ((vec_pay_q.kind == 3'd4) &&
       ((vec_pay_q.form == 2'd1) ||
        (vec_pay_q.family == VECFP_CVT)   || (vec_pay_q.family == VECFP_WIDE) ||
        (vec_pay_q.family == VECFP_NARROW) || (vec_pay_q.family == VECFP_SQRT) ||
        (vec_pay_q.family == VECFP_MISC)));
  // Widening .w arithmetic reads vs2 at destination EEW/EMUL; vd == vs2 is
  // legal in-place overlap for both integer and FP forms.
  assign vec_desc_vs2_wide =
      ((vec_pay_q.kind == 3'd1) && (vec_pay_q.family == 5'd1) &&
       (vec_pay_q.op >= 4'd5) && (vec_pay_q.op <= 4'd8)) ||
      ((vec_pay_q.kind == 3'd4) && (vec_pay_q.family == VECFP_WIDEARITH) &&
       (vec_pay_q.op >= 4'd3));
  assign vec_desc_mask_en = vec_pay_q.mask_en;

  mosaic_vec_desc #(
      .VLEN        (CORE_VEC_VLEN),
      .PACKETS     (CORE_VEC_SLOTS),
      .ELEN        (64),
      .ROB_INDEX_W (CORE_IDX_W),
      .ROB_GEN_W   (CORE_RGEN_W),
      .UOP_INDEX_W (CORE_UOP_W)
  ) u_vec_desc (
      .clk_i                 (clk),
      .rst_i                 (rst),
      .vtype_i               (vec_vtype),
      .op_class_i            (vec_desc_class),
      .vd_i                  (vec_desc_vd),
      .vs1_i                 (vec_desc_vs1),
      .vs2_i                 (vec_desc_vs2),
      .vs3_i                 (5'd0),
      .mask_en_i             (vec_desc_mask_en),
      .src1_scalar_i         (vec_desc_src1_scalar),
      .src2_wide_i           (vec_desc_vs2_wide),
      .memory_eew_i          (vec_is_mem ? vec_pay_q.eew_sew : 3'd0),
      .lane_count_i          (lane_quota),
      .o_vtype_legal_o       (vec_desc_vtype_legal),
      .o_cfg_legal_o         (vec_desc_cfg_legal),
      .o_illegal_o           (vec_desc_illegal),
      .o_reason_o            (vec_desc_reason),
      .o_sew_log2_o          (vec_desc_sew_log2),
      .o_lmul_exp_o          (vec_desc_lmul_exp),
      .o_emul_src_exp_o      (),
      .o_emul_dst_exp_o      (),
      .o_elem_count_o        (vec_desc_elem_count),
      .o_vlen_o              (),
      .o_vlenb_o             (),
      .o_lane_count_o        (),
      .o_class_count_o       (),
      .alloc_valid_i         (vec_desc_alloc_valid),
      .alloc_ready_o         (vec_desc_alloc_ready),
      .alloc_vtype_i         (vec_vtype),
      .alloc_vl_i            (vec_vl[7:0]),
      .alloc_vstart_i        (vec_vstart[6:0]),
      .alloc_vd_i            (vec_pay_q.vd),
      .alloc_mask_ver_i      (4'd0),
      .alloc_rob_index_i     (vec_index_q),
      .alloc_rob_gen_i       (vec_gen_q),
      .alloc_uop_index_i     (vec_uop_q),
      .elem_done_valid_i     (vec_desc_elem_done_valid),
      .elem_done_index_i     (vec_desc_elem_done_index),
      .fault_valid_i         (vec_desc_fault_valid),
      .fault_elem_i          (vec_desc_fault_elem),
      .fault_code_i          (vec_desc_fault_code),
      .fault_clear_i         (1'b0),
      .release_i             (vec_desc_release),
      .o_valid_o             (vec_desc_valid),
      .o_macro_rob_index_o   (vec_desc_rob_index),
      .o_macro_rob_gen_o     (vec_desc_rob_gen),
      .o_macro_uop_index_o   (vec_desc_uop_index),
      .o_vtype_o             (),
      .o_vl_o                (vec_desc_vl),
      .o_vstart_o            (vec_desc_vstart),
      .o_vd_o                (vec_desc_vd_out),
      .o_mask_ver_o          (),
      .o_elem_bitmap_o       (vec_desc_bitmap),
      .o_prefix_o            (vec_desc_prefix),
      .o_elems_done_ctr_o    (vec_desc_elems_done),
      .o_fault_valid_o       (vec_desc_fault_valid_out),
      .o_fault_elem_o        (vec_desc_fault_elem_out),
      .o_fault_code_o        (vec_desc_fault_code_out),
      .o_accepting_elems_o   (vec_desc_accepting),
      .o_rob_entries_used_o  (vec_desc_rob_entries_used),
      .o_alloc_ctr_o         (vec_desc_alloc_ctr),
      .o_release_ctr_o       (vec_desc_release_ctr)
  );

  // One macro owns the shared VRF. The ordered memory walker occupies slot0;
  // the execution pool drives every configured physical slot.
  logic        vec_lsu_rd_valid;
  logic [4:0]  vec_lsu_rd_base;
  logic [6:0]  vec_lsu_rd_elem;
  logic [2:0]  vec_lsu_rd_sew;
  logic [3:0]  vec_lsu_rd_lmul;
  logic [15:0] vec_lsu_rd_tag;
  logic        vec_lsu_rd_gnt;
  logic        vec_lsu_rd_rsp_valid;
  logic [15:0] vec_lsu_rd_rsp_tag;
  logic [63:0] vec_lsu_rd_rsp_data;
  logic        vec_lsu_wr_valid;
  logic [4:0]  vec_lsu_wr_base;
  logic [6:0]  vec_lsu_wr_elem;
  logic [2:0]  vec_lsu_wr_sew;
  logic [3:0]  vec_lsu_wr_lmul;
  logic [63:0] vec_lsu_wr_data;
  logic        vec_lsu_wr_gnt;

  always_comb begin
    vec_vrf_rd_valid = vec_pool_rd_valid;
    vec_vrf_rd_base = vec_pool_rd_base;
    vec_vrf_rd_elem = vec_pool_rd_elem;
    vec_vrf_rd_sew = vec_pool_rd_sew;
    vec_vrf_rd_lmul = vec_pool_rd_lmul;
    vec_vrf_rd_tag = vec_pool_rd_tag;
    vec_vrf_wr_valid = vec_pool_wr_valid;
    vec_vrf_wr_base = vec_pool_wr_base;
    vec_vrf_wr_elem = vec_pool_wr_elem;
    vec_vrf_wr_sew = vec_pool_wr_sew;
    vec_vrf_wr_lmul = vec_pool_wr_lmul;
    vec_vrf_wr_data_raw = vec_pool_wr_data;
    if (vec_lsu_owns_vrf) begin
      vec_vrf_rd_valid = {{(CORE_VEC_SLOTS-1){1'b0}}, vec_lsu_rd_valid};
      vec_vrf_rd_base = {{((CORE_VEC_SLOTS-1)*5){1'b0}}, vec_lsu_rd_base};
      vec_vrf_rd_elem = {{((CORE_VEC_SLOTS-1)*7){1'b0}}, vec_lsu_rd_elem};
      vec_vrf_rd_sew = {{((CORE_VEC_SLOTS-1)*3){1'b0}}, vec_lsu_rd_sew};
      vec_vrf_rd_lmul = {{((CORE_VEC_SLOTS-1)*4){1'b0}}, vec_lsu_rd_lmul};
      vec_vrf_rd_tag = {{((CORE_VEC_SLOTS-1)*16){1'b0}}, vec_lsu_rd_tag};
      vec_vrf_wr_valid = {{(CORE_VEC_SLOTS-1){1'b0}}, vec_lsu_wr_valid};
      vec_vrf_wr_base = {{((CORE_VEC_SLOTS-1)*5){1'b0}}, vec_lsu_wr_base};
      vec_vrf_wr_elem = {{((CORE_VEC_SLOTS-1)*7){1'b0}}, vec_lsu_wr_elem};
      vec_vrf_wr_sew = {{((CORE_VEC_SLOTS-1)*3){1'b0}}, vec_lsu_wr_sew};
      vec_vrf_wr_lmul = {{((CORE_VEC_SLOTS-1)*4){1'b0}}, vec_lsu_wr_lmul};
      vec_vrf_wr_data_raw = {{((CORE_VEC_SLOTS-1)*64){1'b0}}, vec_lsu_wr_data};
    end else if (uc_vrep_wr_active_c) begin
      vec_vrf_wr_valid    = uc_vrep_wr_valid_c;
      vec_vrf_wr_base     = uc_vrep_wr_base_c;
      vec_vrf_wr_elem     = uc_vrep_wr_elem_c;
      vec_vrf_wr_sew      = uc_vrep_wr_sew_c;
      vec_vrf_wr_lmul     = uc_vrep_wr_lmul_c;
      vec_vrf_wr_data_raw = uc_vrep_wr_data_c;
    end
  end

  for (genvar s=0; s<CORE_VEC_SLOTS; s++) begin : vec_physical_write
`ifdef MOSAIC_LANE_MUTANT_DISCARD_REST
    // Real defect: requested shrink discards work still owned by the frozen
    // launch plan. Grants remain intact, so architectural bytes expose the loss.
    assign vec_vrf_wr_data[s*64 +: 64] =
        (lane_req_quota < lane_plan_quota_q &&
         ((vec_lsu_owns_vrf ? (int'(vec_lsu_wr_elem) % int'(lane_plan_quota_q)) : s)
          >= int'(lane_req_quota))) ? 64'd0 : vec_vrf_wr_data_raw[s*64 +: 64];
`else
    assign vec_vrf_wr_data[s*64 +: 64] = vec_vrf_wr_data_raw[s*64 +: 64];
`endif
  end

  assign vec_pool_rd_gnt = vec_vrf_rd_gnt & {CORE_VEC_SLOTS{!vec_lsu_owns_vrf}};
  assign vec_pool_rd_rsp_valid = vec_vrf_rd_rsp_valid & {CORE_VEC_SLOTS{!vec_lsu_owns_vrf}};
  assign vec_pool_rd_rsp_tag = vec_vrf_rd_rsp_tag;
  assign vec_pool_rd_rsp_data = vec_vrf_rd_rsp_data;
  assign vec_pool_wr_gnt = vec_vrf_wr_gnt & {CORE_VEC_SLOTS{!vec_lsu_owns_vrf && !uc_vrep_wr_active_c}};
  assign vec_lsu_rd_gnt = vec_vrf_rd_gnt[0] && vec_lsu_owns_vrf;
  assign vec_lsu_rd_rsp_valid = vec_vrf_rd_rsp_valid[0] && vec_lsu_owns_vrf;
  assign vec_lsu_rd_rsp_tag = vec_vrf_rd_rsp_tag[15:0];
  assign vec_lsu_rd_rsp_data = vec_vrf_rd_rsp_data[63:0];
  assign vec_lsu_wr_gnt = vec_vrf_wr_gnt[0] && vec_lsu_owns_vrf;

  mosaic_vrf #(
      .VLEN       (CORE_VEC_VLEN),
      .ELEN       (64),
      .VREGS      (32),
      .BANK_W     (32),
      .BANKS      (32),
      .LANES_MAX  (CORE_VEC_SLOTS),
      .RD_PORTS   (2),
      .WR_PORTS   (1),
      .RD_LATENCY (1)
  ) u_vec_vrf (
      .clk_i             (clk),
      .rst_i             (rst),
      .lane_count_i      (4'(CORE_VEC_SLOTS)),
      .plat_i            (2'd0),
      .rd_valid_i        (vec_vrf_rd_valid),
      .rd_base_i         (vec_vrf_rd_base),
      .rd_elem_i         (vec_vrf_rd_elem),
      .rd_sew_i          (vec_vrf_rd_sew),
      .rd_lmul_i         (vec_vrf_rd_lmul),
      .rd_tag_i          (vec_vrf_rd_tag),
      .rd_gnt_o          (vec_vrf_rd_gnt),
      .rd_rsp_valid_o    (vec_vrf_rd_rsp_valid),
      .rd_rsp_tag_o      (vec_vrf_rd_rsp_tag),
      .rd_rsp_data_o     (vec_vrf_rd_rsp_data),
      .wr_valid_i        (vec_vrf_wr_valid),
      .wr_base_i         (vec_vrf_wr_base),
      .wr_elem_i         (vec_vrf_wr_elem),
      .wr_sew_i          (vec_vrf_wr_sew),
      .wr_lmul_i         (vec_vrf_wr_lmul),
      .wr_data_i         (vec_vrf_wr_data),
      .wr_gnt_o          (vec_vrf_wr_gnt),
      .q_valid_i         (1'b0),
      .q_base_i          (5'd0),
      .q_elem_i          (7'd0),
      .q_sew_i           (3'd0),
      .q_lmul_i          (4'd0),
      .o_q_valid_o       (),
      .o_q_phys_reg_o    (),
      .o_q_row_o         (),
      .o_q_lo_bit_o      (),
      .o_q_hi_bit_o      (),
      .o_q_nbanks_o      (),
      .o_q_bank0_o       (),
      .o_q_bank1_o       (),
      .o_rd_gnt_ctr      (vec_vrf_rd_gnt_ctr),
      .o_rd_conflict_ctr (),
      .o_rd_bad_ctr      (vec_vrf_rd_bad_ctr),
      .o_wr_gnt_ctr      (vec_vrf_wr_gnt_ctr),
      .o_wr_conflict_ctr (),
      .o_wr_hazard_ctr   (),
      .o_wr_bad_ctr      (),
      .o_busy            (),
      .o_vlen_o          (),
      .o_elen_o          (),
      .o_vregs_o         (),
      .o_banks_o         (vec_vrf_banks),
      .o_bank_w_o        (),
      .o_rows_o          (vec_vrf_rows),
      .o_regs_per_row_o  (),
      .o_lane_max_o      (),
      .o_rd_latency_o    (),
      .o_rd_ports_o      (),
      .o_wr_ports_o      (),
      .o_plat_o          ()
  );


  // The retirement edge, and only it: a redirect discards the pending flags the
  // same way the scalar FP merge discards a squashed operation's.
  assign vec_fp_commit_valid = vec_valid_q && rob_retire_ack[0] && vec_at_head;

  mosaic_vec_exec_pool #(
      .VLEN(CORE_VEC_VLEN), .ELEN(64),
      .E(CORE_VEC_UNITS), .L(CORE_VEC_LANES),
      .GEN_W(CORE_RGEN_W), .ROB_INDEX_W(CORE_IDX_W), .UOP_INDEX_W(CORE_UOP_W)
  ) u_vec_pool (
      .clk_i(clk), .rst_i(rst), .flush_i(redirect_valid), .quota_i(lane_quota),
      .caps_alu_i(VEC_ALU_CAPS), .caps_fp_i(VEC_FP_CAPS_EFF),
      .cfg_vtype_i(vec_vtype), .cfg_vl_i(vec_vl[7:0]), .cfg_vstart_i(vec_vstart[6:0]),
      .cfg_vxrm_i(vec_vcsr[2:1]), .cfg_frm_i(o_csr_frm),
      .exec_valid_i((vec_alu_exec_valid && !uc_vrep_cand_c) || vec_fp_exec_valid || uc_vrep_fb_pulse_q),
      .exec_fp_i(vec_pay_q.kind == 3'd4),
      .exec_family_i(vec_pay_q.family), .exec_op_i(vec_pay_q.op), .exec_form_i(vec_pay_q.form),
      .exec_vd_i(vec_pay_q.vd), .exec_vs1_i(vec_pay_q.vs1), .exec_vs2_i(vec_pay_q.vs2),
      .exec_scalar_i(vec_pay_q.kind == 3'd4 ? vec_src1_q : vec_alu_scalar),
      .exec_mask_en_i(vec_pay_q.mask_en), .exec_rm_i(3'b111),
      .exec_gen_i(vec_gen_q), .exec_rob_index_i(vec_index_q), .exec_uop_index_i(vec_uop_q),
      .commit_valid_i(vec_fp_commit_valid),
      .exec_busy_o(), .exec_done_o(vec_pool_done), .exec_illegal_o(vec_pool_illegal),
      .exec_trap_o(), .exec_trap_elem_o(), .exec_sat_o(vec_alu_sat),
      .exec_elems_o(vec_alu_elems), .exec_cur_o(vec_alu_cur), .exec_acc_o(vec_alu_acc),
      .fflags_pending_o(vec_fp_fflags_pending), .fflags_arch_o(vec_fp_fflags_arch),
      .o_commit_o(vec_fp_commit), .o_commit_fflags_o(vec_fp_commit_flags),
      .o_commit_ctr_o(vec_fp_commit_ctr), .o_macro_pending_o(vec_fp_macro_pending),
      .o_src_rd_ctr_o(vec_alu_src_rd_ctr), .o_fpu_issues_o(vec_fp_fpu_issues),
      .o_fpu_latency_o(vec_fp_fpu_latency), .o_last_latency_o(vec_fp_last_latency),
      .active_slots_o(), .wave_read_done_o(), .numeric_req_o(), .numeric_rsp_o(),
      .comp_valid_o(vec_pool_comp_valid), .comp_index_o(vec_pool_comp_index),
      .comp_data_o(vec_pool_comp_data), .comp_gen_o(vec_pool_comp_gen),
      .comp_rob_index_o(vec_pool_comp_rob), .comp_uop_index_o(vec_pool_comp_uop),
      .comp_ready_i(vec_pool_comp_ready),
      .vrf_rd_valid_o(vec_pool_rd_valid), .vrf_rd_base_o(vec_pool_rd_base),
      .vrf_rd_elem_o(vec_pool_rd_elem), .vrf_rd_sew_o(vec_pool_rd_sew),
      .vrf_rd_lmul_o(vec_pool_rd_lmul), .vrf_rd_tag_o(vec_pool_rd_tag),
      .vrf_rd_gnt_i(vec_pool_rd_gnt), .vrf_rd_rsp_valid_i(vec_pool_rd_rsp_valid),
      .vrf_rd_rsp_tag_i(vec_pool_rd_rsp_tag), .vrf_rd_rsp_data_i(vec_pool_rd_rsp_data),
      .vrf_wr_valid_o(vec_pool_wr_valid), .vrf_wr_base_o(vec_pool_wr_base),
      .vrf_wr_elem_o(vec_pool_wr_elem), .vrf_wr_sew_o(vec_pool_wr_sew),
      .vrf_wr_lmul_o(vec_pool_wr_lmul), .vrf_wr_data_o(vec_pool_wr_data),
      .vrf_wr_gnt_i(vec_pool_wr_gnt)
  );
  assign vec_alu_done = (vec_pool_done && (vec_pay_q.kind == 3'd1)) || uc_vrep_done_q;
  assign vec_fp_done = vec_pool_done && vec_pay_q.kind == 3'd4;
  assign vec_alu_illegal = vec_pool_illegal && vec_pay_q.kind == 3'd1;
  assign vec_fp_illegal = vec_pool_illegal && vec_pay_q.kind == 3'd4;
  assign vec_alu_trace_elem = {1'b0, vec_pool_comp_index[6:0]};
  assign vec_pool_comp_ready = {CORE_VEC_SLOTS{1'b1}};
  for (genvar s=0; s<CORE_VEC_SLOTS; s++) begin : vec_packet_identity
    assign vec_pool_identity_ok[s] =
        vec_pool_comp_rob[s*CORE_IDX_W +: CORE_IDX_W] == vec_index_q &&
        vec_pool_comp_gen[s*CORE_RGEN_W +: CORE_RGEN_W] == vec_gen_q &&
        vec_pool_comp_uop[s*CORE_UOP_W +: CORE_UOP_W] == vec_uop_q;
  end

  // ------------------------------------------------------- the LSU packetizer
  assign vec_lsu_mode      = vec_pay_q.lsu_mode;
  assign vec_lsu_we        = vec_pay_q.lsu_we;
  assign vec_lsu_ordered   = vec_pay_q.lsu_ordered;
  assign vec_lsu_nf        = vec_pay_q.nf;
  assign vec_lsu_vd        = vec_pay_q.vd;
  assign vec_lsu_data      = vec_pay_q.data;
  assign vec_lsu_index     = vec_pay_q.index;
  assign vec_lsu_idx_sew   = vec_pay_q.idx_sew;
  assign vec_lsu_eew       = vec_pay_q.eew_sew;
  assign vec_lsu_base      = vec_src1_q;
  assign vec_lsu_stride    = vec_src2_q;
  assign vec_lsu_mask_en   = vec_pay_q.mask_en;

  mosaic_vec_lsu #(
      .VLEN (CORE_VEC_VLEN),
      .ELEN (64),
      .NLSM (8)
  ) u_vec_lsu (
      .clk_i              (clk),
      .rst_i              (rst),
      .caps_i             (VEC_LSU_CAPS),
      .cfg_vtype_i        (vec_vtype),
      .cfg_vl_i           (vec_vl[7:0]),
      .cfg_vstart_i       (vec_vstart[6:0]),
      .exec_valid_i       (vec_lsu_exec_valid),
      .exec_mode_i        (vec_lsu_mode),
      .exec_we_i          (vec_lsu_we),
      .exec_ordered_i     (vec_lsu_ordered),
      .exec_nf_i          (vec_lsu_nf),
      .exec_vd_i          (vec_lsu_vd),
      .exec_data_i        (vec_lsu_data),
      .exec_index_i       (vec_lsu_index),
      .exec_idx_sew_i     (vec_lsu_idx_sew),
      .exec_eew_i         (vec_lsu_eew),
      .exec_base_i        (vec_lsu_base),
      .exec_stride_i      (vec_lsu_stride),
      .exec_mask_en_i     (vec_lsu_mask_en),
      // Pointer masking (I-094): the vector LSU applies the same ignore rule to
      // each element's effective address. `vec_pmm_i` is senvcfg.PMM; the
      // effective privilege and translation mode are the scalar path's, so a
      // vector access under MPRV=1/MPP=U with PMLEN=7 is transformed as U-mode.
      .pmm_i              (vec_pmm_i),
      .pmm_priv_u_i       (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_U),
      .pmm_virt_i         (xlate_active_c),
      // I-061: same-hart, same-beat line coalescing for the core's vector memory
      // path. I-084 exposes it as a switch: `vec_coalesce_dis_i` low (the reset
      // value in every driver that predates I-084) enables it exactly as the
      // former tie-high did; high disables it so one program can be measured
      // with and without it. A vector macro has no atomic class, so `atomic` is
      // clear; the coalescer still takes the device predicate from the map.
      .exec_coalesce_i    (~vec_coalesce_dis_i),
      .exec_atomic_i      (1'b0),
      .busy_o             (vec_lsu_busy),
      .done_o             (vec_lsu_done),
      .illegal_o          (vec_lsu_illegal),
      .trap_o             (vec_lsu_trap),
      .trap_elem_o        (vec_lsu_trap_elem),
      .trap_code_o        (vec_lsu_trap_code),
      .stop_i             (vec_rst_stop),
      .stopped_o          (vec_lsu_stopped),
      .stop_elem_o        (vec_lsu_stop_elem),
      .elems_o            (vec_lsu_elems),
      .req_ctr_o          (vec_lsu_req_ctr),
      .merge_ctr_o        (vec_lsu_merge_ctr),
      .vrf_rd_valid_o     (vec_lsu_rd_valid),
      .vrf_rd_base_o      (vec_lsu_rd_base),
      .vrf_rd_elem_o      (vec_lsu_rd_elem),
      .vrf_rd_sew_o       (vec_lsu_rd_sew),
      .vrf_rd_lmul_o      (vec_lsu_rd_lmul),
      .vrf_rd_tag_o       (vec_lsu_rd_tag),
      .vrf_rd_gnt_i       (vec_lsu_rd_gnt),
      .vrf_rd_rsp_valid_i (vec_lsu_rd_rsp_valid),
      .vrf_rd_rsp_tag_i   (vec_lsu_rd_rsp_tag),
      .vrf_rd_rsp_data_i  (vec_lsu_rd_rsp_data),
      .vrf_wr_valid_o     (vec_lsu_wr_valid),
      .vrf_wr_base_o      (vec_lsu_wr_base),
      .vrf_wr_elem_o      (vec_lsu_wr_elem),
      .vrf_wr_sew_o       (vec_lsu_wr_sew),
      .vrf_wr_lmul_o      (vec_lsu_wr_lmul),
      .vrf_wr_data_o      (vec_lsu_wr_data),
      .vrf_wr_gnt_i       (vec_lsu_wr_gnt),
      .mem_req_valid_o    (vec_mem_req_valid),
      .mem_req_ready_i    (vec_mem_req_ready),
      .mem_req_elem_o     (vec_mem_req_elem),
      .mem_req_field_o    (vec_mem_req_field),
      .mem_req_addr_o     (vec_mem_req_addr),
      .mem_req_wmask_o    (vec_mem_req_wmask),
      .mem_req_wdata_o    (vec_mem_req_wdata),
      .mem_req_we_o       (vec_mem_req_we),
      .mem_req_size_o     (vec_mem_req_size),
      .mem_req_ordered_o  (),
      .mem_rsp_valid_i    (vec_mem_rsp_valid),
      .mem_rsp_elem_i     (vec_mem_rsp_elem_q),
      .mem_rsp_field_i    (vec_mem_rsp_field_q),
      .mem_rsp_fault_i    (vec_mem_rsp_fault),
      .mem_rsp_fault_code_i (vec_mem_rsp_code),
      .mem_rsp_rdata_i    (vec_mem_rsp_rdata)
  );

  // ---------------------------------------------------- the restart controller
  assign vec_rst_exec_mode = vec_pay_q.lsu_mode;
  assign vec_rst_exec_we   = vec_pay_q.lsu_we;
  assign vec_rst_exec_fof  = vec_pay_q.lsu_fof;
  assign vec_rst_exec_nf   = vec_pay_q.nf;

  mosaic_vec_restart #(
      .VLEN (CORE_VEC_VLEN),
      .ELEN (64)
  ) u_vec_restart (
      .clk_i              (clk),
      .rst_i              (rst),
      .exec_valid_i       (vec_rst_exec_valid),
      .exec_mode_i        (vec_rst_exec_mode),
      .exec_we_i          (vec_rst_exec_we),
      .exec_fof_i         (vec_rst_exec_fof),
      .exec_nf_i          (vec_rst_exec_nf),
      .cfg_vtype_i        (vec_vtype),
      .cfg_vl_i           (vec_vl[7:0]),
      .cfg_vstart_i       (vec_vstart[6:0]),
      .lsu_busy_i         (vec_lsu_busy),
      .lsu_done_i         (vec_lsu_done),
      .lsu_illegal_i      (vec_lsu_illegal),
      .lsu_trap_i         (vec_lsu_trap),
      .lsu_trap_elem_i    (vec_lsu_trap_elem),
      .lsu_trap_code_i    (vec_lsu_trap_code),
      .lsu_stopped_i      (vec_lsu_stopped),
      .lsu_stop_elem_i    (vec_lsu_stop_elem),
      .lsu_elems_i        (vec_lsu_elems),
      .intr_i             (1'b0),
      .stop_o             (vec_rst_stop),
      .elem_done_valid_o  (vec_rst_elem_done_valid),
      .elem_done_index_o  (vec_rst_elem_done_index),
      .fault_valid_o      (vec_rst_fault_valid),
      .fault_elem_o       (vec_rst_fault_elem),
      .fault_code_o       (vec_rst_fault_code),
      .desc_valid_i       (vec_desc_valid),
      .desc_bitmap_i      (vec_desc_bitmap),
      .desc_prefix_i      (vec_desc_prefix),
      .o_busy_o           (vec_rst_busy),
      .o_resolved_o       (vec_rst_resolved),
      .o_illegal_o        (vec_rst_illegal),
      .o_trap_o           (vec_rst_trap),
      .o_vstart_o         (vec_rst_vstart),
      .o_trap_code_o      (vec_rst_trap_code),
      .o_vl_write_o       (vec_rst_vl_write),
      .o_vl_new_o         (vec_rst_vl_new),
      .o_fof_trim_o       (vec_rst_fof_trim),
      .o_complete_o       (vec_rst_complete),
      .o_retire_ok_o      (vec_rst_retire_ok),
      .o_restart_ready_o  (vec_rst_restart_ready),
      .o_restart_vstart_o (vec_rst_restart_vstart),
      .o_elems_committed_o(vec_rst_elems_committed),
      .o_prefix_agree_o   (vec_rst_prefix_agree)
  );

  // ---------------------------------------------------- the chaining network
  // The element-completion packets the descriptor accepts are the ones the
  // chaining network validated: right generation, index inside vl, not the same
  // element twice, and not after a fault or a cancel. A packet from a macro a
  // redirect discarded therefore cannot advance the descriptor -- the identity
  // discipline I-058 built, applied at the one place this integration has it.
  assign vec_chain_p_alloc_valid = vec_launch_unit;
  assign vec_chain_p_gen         = vec_gen_q;
  assign vec_chain_p_vd          = vec_pay_q.vd;
  assign vec_chain_p_vl          = vec_vl[7:0];
`ifdef MOSAIC_CORE_MUTANT_VEC_STALE_PACKET
  // NEGATIVE CONTROL: the one-macro barrier makes a packet from a *genuinely*
  // cancelled macro unreachable here -- the restart controller's walker is
  // drained before the trap redirects, so no element completion is still in
  // flight when the successor allocates (this is the integration's "not
  // covered" item, controlled structurally by CASE=rvv.chaining_hazards). To
  // prove the integration's own progress accounting is sensitive to the defect
  // anyway, the injection synthesises the offer: one cycle after a *restarted*
  // memory macro (vstart != 0) allocates its descriptor, the element the
  // cancelled attempt had already committed is offered to the chain again and
  // accepted, so the successor's progress counts a packet that belongs to the
  // macro the redirect discarded.
  logic vec_stale_pkt_q;
  always_ff @(posedge clk) begin
    if (rst) vec_stale_pkt_q <= 1'b0;
    else vec_stale_pkt_q <= vec_launch_unit && vec_is_mem && (vec_vstart != 64'd0);
  end
`endif
  always_comb begin
    vec_chain_p_wr_valid = vec_pool_comp_valid & vec_pool_identity_ok;
    vec_chain_p_wr_index = vec_pool_comp_index;
    vec_chain_p_wr_data = vec_pool_comp_data;
    vec_chain_p_wr_gen = vec_pool_comp_gen;
    if ((vec_pay_q.kind != 3'd1) && (vec_pay_q.kind != 3'd4)) begin
      vec_chain_p_wr_valid = '0;
      vec_chain_p_wr_index = '0;
      vec_chain_p_wr_data = '0;
      vec_chain_p_wr_gen = '0;
      vec_chain_p_wr_valid[0] = vec_rst_elem_done_valid;
      vec_chain_p_wr_index[6:0] = vec_rst_elem_done_index;
      vec_chain_p_wr_gen[CORE_RGEN_W-1:0] = vec_gen_q;
`ifdef MOSAIC_CORE_MUTANT_VEC_STALE_PACKET
      if (vec_stale_pkt_q) begin
        vec_chain_p_wr_valid[0] = 1'b1;
        vec_chain_p_wr_index[6:0] = 7'd0;
      end
`endif
    end else if (uc_vrep_wr_active_c) begin
      vec_chain_p_wr_valid = uc_vrep_wr_valid_c & vec_vrf_wr_gnt;
      vec_chain_p_wr_index = uc_vrep_wr_elem_c;
      vec_chain_p_wr_data  = uc_vrep_wr_data_c;
      for (int unsigned s = 0; s < CORE_VEC_SLOTS; s++) begin
        vec_chain_p_wr_gen[s*CORE_RGEN_W +: CORE_RGEN_W] = vec_gen_q;
      end
    end
  end
  assign vec_chain_p_fault_valid = vec_rst_fault_valid;
  assign vec_chain_p_fault_elem  = vec_rst_fault_elem;
  assign vec_chain_p_cancel      = vec_macro_leave;
  assign vec_chain_p_done        = (vec_pay_q.kind == 3'd4) ? vec_fp_done
                                 : (vec_pay_q.kind == 3'd1) ? vec_alu_done
                                                           : vec_rst_resolved;

  mosaic_vec_chain #(
      .VLEN    (CORE_VEC_VLEN),
      .PACKETS (CORE_VEC_SLOTS),
      .ELEN    (64),
      .GEN_W   (CORE_RGEN_W),
      .GROUP_W (5)
  ) u_vec_chain (
      .clk_i              (clk),
      .rst_i              (rst),
      // The shipping build uses element-granular chaining. The no-chaining
      // control is a `-D` mutant that ties it low (the architectural result
      // must be identical either way, which is what makes it a control).
      .chain_en_i         (1'b1),
      .p_alloc_valid_i    (vec_chain_p_alloc_valid),
      .p_alloc_ready_o    (vec_chain_p_alloc_ready),
      .p_gen_i            (vec_chain_p_gen),
      .p_vd_i             (vec_chain_p_vd),
      .p_vl_i             (vec_chain_p_vl),
      .p_wr_valid_i       (vec_chain_p_wr_valid),
      .p_wr_index_i       (vec_chain_p_wr_index),
      .p_wr_data_i        (vec_chain_p_wr_data),
      .p_wr_gen_i         (vec_chain_p_wr_gen),
      .p_wr_accept_o      (vec_chain_p_wr_accept),
      .p_fault_valid_i    (vec_chain_p_fault_valid),
      .p_fault_elem_i     (vec_chain_p_fault_elem),
      .p_cancel_i         (vec_chain_p_cancel),
      .p_done_i           (vec_chain_p_done),
      .o_accept_valid_o   (vec_chain_accept_valid),
      .o_accept_index_o   (vec_chain_accept_index),
      .c0_alloc_valid_i   (1'b0),
      .c0_alloc_ready_o   (),
      .c0_gen_i           ({CORE_RGEN_W{1'b0}}),
      .c0_vs_i            (5'd0),
      .c0_vl_i            (8'd0),
      .c0_req_valid_i     (1'b0),
      .c0_req_index_i     (7'd0),
      .c0_req_accept_o    (),
      .c0_rdy_o           (),
      .c0_data_o          (),
      .c0_finish_i        (1'b0),
      .c1_alloc_valid_i   (1'b0),
      .c1_alloc_ready_o   (),
      .c1_gen_i           ({CORE_RGEN_W{1'b0}}),
      .c1_vs_i            (5'd0),
      .c1_vl_i            (8'd0),
      .c1_req_valid_i     (1'b0),
      .c1_req_index_i     (7'd0),
      .c1_req_accept_o    (),
      .c1_rdy_o           (),
      .c1_data_o          (),
      .c1_finish_i        (1'b0),
      .war_valid_i        (1'b0),
      .war_vd_i           (5'd0),
      .war_elem_i         (7'd0),
      .war_data_i         (64'd0),
      .war_grant_o        (),
      .src_release_ok_o   (),
      .o_valid_o          (vec_chain_valid),
      .o_gen_o            (vec_chain_gen),
      .o_vd_o             (vec_chain_vd),
      .o_done_o           (vec_chain_done),
      .o_fault_o          (vec_chain_fault),
      .o_fault_elem_o     (vec_chain_fault_elem),
      .o_ready_o          (),
      .o_pkt_accept_ctr_o (vec_chain_pkt_accept_ctr),
      .o_pkt_refuse_ctr_o (vec_chain_pkt_refuse_ctr),
      .o_fwd_ctr_o        (),
      .o_stall_ctr_o      ()
  );

  // The descriptor's element progress is exactly the packets the chain accepted.
  assign vec_desc_elem_done_valid = vec_chain_accept_valid;
  assign vec_desc_elem_done_index = vec_chain_accept_index;
  // A fault is recorded by the restart controller and forwarded into the
  // descriptor and the chain (above); the chain freezes on it.
  assign vec_desc_fault_valid = vec_rst_fault_valid;
  assign vec_desc_fault_elem  = vec_rst_fault_elem;
  assign vec_desc_fault_code  = vec_rst_fault_code;

  // --------------------------------------------------------------------------
  // The engine sequencer
  // --------------------------------------------------------------------------
  // A macro is "at the head and ready to start" when its ROB entry is the head
  // and nothing else is in flight. Everything that could redirect is excluded
  // (`recovering`, `redirect_valid`), as is the interrupt offer, so the trap the
  // macro may take is its own.
  logic vec_illegal_launch;
  logic vec_eew_illegal;

  // RVV 1.0 takes a vector memory instruction's EEW from the instruction
  // encoding, not from vtype.SEW: the operand's EMUL is (EEW/SEW)*LMUL, and
  // the instruction is reserved only when that EMUL leaves [1/8, 8]. A load
  // with EEW < SEW (the standard mask-load idiom, e.g. vle8.v under SEW=32) is
  // therefore legal, and requiring EEW == SEW refused it.
  //
  // `eew_sew` is log2(EEW) (3..6, the packetizer's own width encoding, used
  // for the vstart byte offset below and by mosaic_vec_lsu). `vec_vtype[5:3]`
  // is the RVV 1.0 architectural vsew field (0..3), so the comparison converts
  // the field to a width exponent with +3. Under a legal configuration the
  // EMUL floor SEW <= LMUL*ELEN makes EMUL >= 1/8 automatic for every EEW >= 8,
  // and EEW <= SEW keeps EMUL <= LMUL <= 8, so the supported-width and
  // direction tests below are exactly the EMUL-range rule.
  //
  // The LSU consumes instruction EEW and the full effective register group in
  // either direction. Descriptor/LSU legality bounds EMUL instead of refusing
  // all wider-memory operands.
`ifdef MOSAIC_CORE_MUTANT_VEC_EEW_EQUAL
  // NEGATIVE CONTROL: EEW is required to equal vtype.SEW again, so a legal
  // narrow load (vle8.v under SEW=32) traps as an illegal instruction.
  assign vec_eew_illegal = ((vec_pay_q.kind == 3'd2) || (vec_pay_q.kind == 3'd3)) &&
                           ({1'b0, vec_pay_q.eew_sew} != ({1'b0, vec_vtype[5:3]} + 4'd3));
`else
  assign vec_eew_illegal = ((vec_pay_q.kind == 3'd2) || (vec_pay_q.kind == 3'd3)) &&
                           ((vec_pay_q.eew_sew < 3'd3) ||
                            (vec_pay_q.eew_sew > 3'd6));
`endif
  assign vec_illegal_launch = vec_vset_vs_off || vec_eew_illegal ||
                              // A vector FP macro (kind 4: arithmetic,
                              // conversion, merge/splat and both scalar moves)
                              // additionally needs FP state; a vector load or
                              // store does not -- it is gated by VS alone.
                              (vec_fp_fs_off && (vec_pay_q.kind == 3'd4)) ||
                              ((vec_pay_q.kind != 3'd0) && vec_desc_illegal);

  // Launch waits for the memory path to drain: the vector LSU drives the core's
  // one data port and must not overtake a store the queue is still draining.
  assign vec_launch = vec_at_head && (vec_state_q == VEC_IDLE) &&
                      !vec_wb_pending_q && !vec_done_q &&
                      !sys_head && !head_exc_trap && !irq_valid && !recovering &&
                      !redirect_valid &&
                      (!vec_is_mem || mem_path_idle) &&
                      vec_desc_alloc_ready;

  assign vec_is_mem      = (vec_pay_q.kind == 3'd2) || (vec_pay_q.kind == 3'd3);
  assign vec_launch_vset = vec_launch && (vec_pay_q.kind == 3'd0) &&
                           !vec_illegal_launch;
  assign vec_launch_unit = vec_launch && (vec_pay_q.kind != 3'd0) && !vec_illegal_launch;
  assign vec_vset_valid  = vec_launch_vset;
  assign vec_vset_kind   = vec_pay_q.vset_kind;
  assign vec_vset_rd     = vec_pay_q.vd;
  assign vec_vset_uimm   = vec_pay_q.vset_uimm;
  assign vec_vtypei      = vec_pay_q.vtypei;

  // A unit launch is a one-cycle strobe; dispatch holds the macro at the head
  // until it retires, so the strobe cannot be re-issued.
  assign vec_alu_exec_valid = vec_launch_unit && (vec_pay_q.kind == 3'd1);
  assign vec_fp_exec_valid  = vec_launch_unit && (vec_pay_q.kind == 3'd4);
  assign vec_lsu_exec_valid = vec_launch_unit && vec_is_mem;
  assign vec_rst_exec_valid = vec_launch_unit && vec_is_mem;
  assign vec_desc_alloc_valid = vec_launch_unit;
  assign vec_desc_release     = vec_macro_leave && vec_desc_valid;

  // The scalar operand of an arithmetic macro: x[rs1] for the .vx form, the
  // immediate for .vi, unused for .vv.
  assign vec_alu_scalar = vec_pay_q.scalar_from_imm ? vec_pay_q.imm : vec_src1_q;

  // The staged vset reads x[rs1]; the payload's vs1 is the same field.
  assign vec_pay_q_vs1 = vec_pay_q.vs1;

  // `vec_pay_q_vtype_dep` is "the descriptor must be legal for this macro to
  // execute": true for everything except vset (which defines the configuration
  // rather than depending on it).
  assign vec_pay_q_vtype_dep = (vec_pay_q.kind != 3'd0);

  assign vec_lsu_owns_vrf = vec_lsu_busy;

  // The completion the arbiter publishes on port 3.
  logic vec_pay_fmvfs;
  always_comb begin
    vec_wb_ev.id.hart      = CORE_HART_ID;
    vec_wb_ev.id.rob_index = vec_index_q;
    vec_wb_ev.id.rob_gen   = vec_gen_q;
    vec_wb_ev.id.uop_index = vec_uop_q;
    vec_wb_ev.dst.tag      = vec_dst_x0_q ? {CORE_TAG_W{1'b0}} : vec_dst_tag_q;
    vec_wb_ev.dst.gen      = {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, vec_dst_gen_q};
    vec_wb_ev.dst.x0       = vec_dst_x0_q;
    // vset{i}vl{i} carries the new vl in the integer rd; vfmv.f.s carries the
    // NaN-boxed scalar the FP unit published on the pool's accumulator output
    // (slot 0 of the selected unit) into the FP register named by the vd field.
    // Every other vector macro's architectural result is a vector register,
    // which the engine wrote through the VRF.
    vec_pay_fmvfs = (vec_pay_q.kind == 3'd4) && (vec_pay_q.family == VECFP_MISC) &&
                    (vec_pay_q.op == 4'd4);
    vec_wb_ev.value_valid  = ((vec_pay_q.kind == 3'd0) || vec_pay_fmvfs) &&
                             !vec_dst_x0_q;
    vec_wb_ev.value        = (vec_pay_q.kind == 3'd0) ? vec_vset_rd_val
                                                      : vec_alu_acc;
    // A vector macro's exception is taken by the trap controller, not by the
    // writeback path: the instruction does not retire, and the trap carries a
    // `vstart` the writeback event has no field for. So the payload is empty
    // here, exactly as the system unit's is.
    vec_wb_ev.exc.valid    = 1'b0;
    vec_wb_ev.exc.cause    = {CORE_XLEN{1'b0}};
    vec_wb_ev.exc.tval     = {CORE_XLEN{1'b0}};
    vec_wb_ev.is_store     = 1'b0;
    vec_wb_ev.is_load      = 1'b0;
  end

  assign vec_wb_want  = vec_at_head && vec_done_q && !vec_wb_pending_q;

  // -------------------------------------------------------- trap resolution
  // A memory fault's cause is the access class the instruction performed; its
  // tval is the faulting element's own address, which the packetizer's element
  // index and the instruction's EEW name exactly (the packetizer issues one
  // request per element, so element k is at base + k*EEW/8 for the stride-0
  // form this integration wires).
  logic [63:0] vec_trap_cause_mem;
  logic [63:0] vec_trap_tval_mem;
  always_comb begin
    vec_trap_cause_mem = vec_lsu_we ? mosaic_pkg::EXC_STORE_ACCESS
                                    : mosaic_pkg::EXC_LOAD_ACCESS;
    case (vec_rst_trap_code)
      4'd1:    vec_trap_cause_mem = vec_lsu_we ? mosaic_pkg::EXC_STORE_PAGE
                                               : mosaic_pkg::EXC_LOAD_PAGE;
      4'd2:    vec_trap_cause_mem = vec_lsu_we ? mosaic_pkg::EXC_STORE_ACCESS
                                               : mosaic_pkg::EXC_LOAD_ACCESS;
      default: vec_trap_cause_mem = vec_lsu_we ? mosaic_pkg::EXC_STORE_ACCESS
                                               : mosaic_pkg::EXC_LOAD_ACCESS;
    endcase
    // `eew_sew` is log2(EEW in *bits*) (3..6, the packetizer's own encoding, see
    // mosaic_vec_lsu's `be64 = 1 << (eew_log2_q - 3)`), so the element's byte
    // offset is `vstart << (eew_sew - 3)`. Shifting by `eew_sew` itself made the
    // address eight times the real one for e32/lmul=1: the case drove a fault at
    // element 2 of a 32-bit unit-stride load at 0x801FFFF8 and the DUT named
    // 0x80200038 where the faulting element is at 0x80200000.
    vec_trap_tval_mem = mosaic_pkg::pmm_data_addr(
        vec_lsu_base + (64'(vec_rst_vstart) << (vec_pay_q.eew_sew - 3'd3)),
        vec_pmm_i, (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_U), xlate_active_c);
  end

  // ---------------------------------------------------------- the FSM outputs
  logic vec_lsu_seen_busy_q;
  logic vec_lsu_finished;
  assign vec_lsu_finished = vec_lsu_seen_busy_q && !vec_rst_busy;
`ifdef MOSAIC_CORE_MUTANT_VEC_RETIRE_INCOMPLETE
  // NEGATIVE CONTROL: the engine calls every macro complete the cycle after it
  // is launched, so a vector instruction retires with its element progress
  // unfinished -- the units are still writing the VRF and the chain has accepted
  // no packets. CASE=vec.integrated's arith phase requires sixteen accepted
  // element completions and the architectural result; both fail.
  assign vec_unit_done = 1'b1;
`else
  assign vec_unit_done = (vec_pay_q.kind == 3'd4) ? vec_fp_done
                       : (vec_pay_q.kind == 3'd1) ? vec_alu_done
                                                  : vec_lsu_finished;
`endif

  assign vec_macro_leave = (vec_valid_q && rob_retire_ack[0] && vec_at_head) ||
                           redirect_valid;

  // internal CSR writes: clear vstart when a non-vset macro completes, and set
  // it to the faulting element when a memory macro traps.
  assign vec_vstart_clear = vec_wb_valid && (vec_pay_q.kind != 3'd0);
  assign vec_csr_internal = vec_vstart_clear || (vec_trap_take && vec_is_mem);
  assign vec_csr_internal_addr  = 12'h008;
  assign vec_csr_internal_wdata = vec_trap_take ? {57'd0, vec_vstart_q}
                                                : 64'd0;

  assign vec_csr_valid = vec_csr_internal ? 1'b1
                       : (csr_is_vec && (sys_exec ||
                                         (sys_wb_valid && sys_csr_writes_q)));
  assign vec_csr_addr  = vec_csr_internal ? vec_csr_internal_addr : csr_addr;
  assign vec_csr_write = vec_csr_internal ? 1'b1
                                          : (sys_wb_valid && sys_csr_writes_q);
  assign vec_csr_wdata = vec_csr_internal ? vec_csr_internal_wdata : sys_src1_q;

  assign vec_trap_take = (vec_state_q == VEC_TRAP) && vec_at_head &&
                         !redirect_valid && !recovering;

  // ------------------------------------------------------- the FSM registers
  always_ff @(posedge clk) begin
    if (rst) begin
      vec_valid_q        <= 1'b0;
      vec_index_q        <= {CORE_IDX_W{1'b0}};
      vec_gen_q          <= {CORE_RGEN_W{1'b0}};
      vec_uop_q          <= {CORE_UOP_W{1'b0}};
      vec_pay_q          <= '0;
      vec_src1_q         <= {CORE_XLEN{1'b0}};
      vec_src2_q         <= {CORE_XLEN{1'b0}};
      vec_dst_tag_q      <= {CORE_TAG_W{1'b0}};
      vec_dst_gen_q      <= {CORE_IGEN_W{1'b0}};
      vec_dst_x0_q       <= 1'b1;
      vec_state_q        <= VEC_IDLE;
      vec_done_q         <= 1'b0;
      vec_wb_pending_q   <= 1'b0;
      vec_trap_cause_q   <= {CORE_XLEN{1'b0}};
      vec_trap_tval_q    <= {CORE_XLEN{1'b0}};
      vec_vstart_q       <= 7'd0;
      vec_lsu_seen_busy_q<= 1'b0;
      vec_macro_ctr      <= 32'd0;
      vec_trap_ctr       <= 32'd0;
      vec_retire_ctr     <= 32'd0;
      vec_fault_ctr      <= 32'd0;
    end else begin
      if (vec_valid_q && (vec_state_q == VEC_RUN)) begin
        if (vec_lsu_owns_vrf) vec_lsu_seen_busy_q <= 1'b1;
      end
      if (vec_launch_unit) vec_lsu_seen_busy_q <= 1'b0;

      if (redirect_valid) begin
        vec_valid_q        <= 1'b0;
        vec_state_q        <= VEC_IDLE;
        vec_done_q         <= 1'b0;
        vec_wb_pending_q   <= 1'b0;
        vec_lsu_seen_busy_q<= 1'b0;
      end else begin
        if (vec_valid_q && rob_retire_ack[0] && vec_at_head) begin
          vec_valid_q      <= 1'b0;
          vec_state_q      <= VEC_IDLE;
          vec_done_q       <= 1'b0;
          vec_wb_pending_q <= 1'b0;
          vec_retire_ctr   <= vec_retire_ctr + 32'd1;
        end
        if (disp_sys_valid && sys_ins_ready_int && disp_sys_is_vec) begin
          vec_valid_q      <= 1'b1;
          vec_index_q      <= disp_sys_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
          vec_gen_q        <= disp_sys_id[CORE_UOP_W +: CORE_RGEN_W];
          vec_uop_q        <= disp_sys_id[CORE_UOP_W-1:0];
          vec_pay_q        <= disp_sys_vec;
          vec_src1_q       <= disp_sys_src1_val;
          vec_src2_q       <= disp_sys_src2_val;
          vec_dst_tag_q    <= disp_sys_dst_tag;
          vec_dst_gen_q    <= disp_sys_dst_gen;
          vec_dst_x0_q     <= disp_sys_dst_x0;
          vec_state_q      <= VEC_IDLE;
          vec_done_q       <= 1'b0;
          vec_wb_pending_q <= 1'b0;
          vec_lsu_seen_busy_q <= 1'b0;
          vec_macro_ctr    <= vec_macro_ctr + 32'd1;
        end

        case (vec_state_q)
          VEC_IDLE: begin
            if (vec_launch) begin
              if (vec_launch_vset) begin
                // vset commits this cycle (its registers update at the edge);
                // its completion is offered next cycle.
                vec_done_q  <= 1'b1;
                vec_state_q <= VEC_DONE;
              end else if (vec_illegal_launch) begin
                vec_trap_cause_q  <= mosaic_pkg::EXC_ILLEGAL_INSN;
                vec_trap_tval_q   <= {CORE_XLEN{1'b0}};
                vec_state_q       <= VEC_TRAP;
              end else begin
                vec_state_q <= VEC_RUN;
              end
            end
          end
          VEC_RUN: begin
            if (vec_unit_done) begin
              if (vec_rst_trap && vec_is_mem) begin
                vec_trap_cause_q <= vec_trap_cause_mem;
                vec_trap_tval_q  <= vec_trap_tval_mem;
                vec_vstart_q     <= vec_rst_vstart;
                vec_fault_ctr    <= vec_fault_ctr + 32'd1;
                vec_state_q      <= VEC_TRAP;
              end else if (vec_unit_illegal) begin
`ifdef MOSAIC_CORE_MUTANT_VEC_ILLEGAL_AS_FAULT
                // NEGATIVE CONTROL: the refused vector instruction is reported
                // as a resumable element fault at its own `vstart` instead of an
                // illegal instruction. CASE=vec.mask_prefix_at_core's vstart
                // phase requires mcause=2 (illegal) and no element report, so
                // this routing defect is caught at that check.
                vec_trap_cause_q <= mosaic_pkg::EXC_LOAD_ACCESS;
                vec_trap_tval_q  <= {CORE_XLEN{1'b0}};
                vec_vstart_q     <= vec_vstart[6:0];
                vec_state_q      <= VEC_TRAP;
`else
                vec_trap_cause_q <= mosaic_pkg::EXC_ILLEGAL_INSN;
                vec_trap_tval_q  <= {CORE_XLEN{1'b0}};
                vec_state_q      <= VEC_TRAP;
`endif
              end else begin
                vec_done_q  <= 1'b1;
                vec_state_q <= VEC_DONE;
              end
            end
          end
          VEC_DONE: begin
            if (vec_wb_valid) vec_wb_pending_q <= 1'b1;
          end
          VEC_TRAP: begin
            if (vec_trap_take) vec_trap_ctr <= vec_trap_ctr + 32'd1;
          end
          default: vec_state_q <= VEC_IDLE;
        endcase
      end
    end
  end

  assign vec_unit_illegal = (vec_pay_q.kind == 3'd4) ? vec_fp_illegal
                          : (vec_pay_q.kind == 3'd1) ? vec_alu_illegal
                                                     : vec_rst_illegal;

  // The engine's element counter: every element completion the chain validated.
  always_ff @(posedge clk) begin
    if (rst) begin
      vec_elem_ctr <= 32'd0;
    end else begin
      vec_elem_ctr <= vec_elem_ctr + 32'($countones(vec_chain_accept_valid));
    end
  end

  // ==========================================================================
  // 7c. The lane broker (I-059)
  // ==========================================================================
  // The vector engine's lane quota is a throughput knob, so a change to it is
  // safe exactly at a vector instruction boundary after the macro in flight has
  // drained. `mosaic_lane_broker` owns that transition by instantiating the
  // I-031 ownership FSM and binding its three settle classes to the engine's
  // three obligations: a staged macro (`uop`), a launched macro's element work
  // (`res`), and an uncollected macro completion (`crd`).
  //
  // The broker's `o_stop_admit` gates new macro *admission* in
  // `sys_ins_ready_int` below; a macro already staged is never stopped, because
  // it is the macro the drain is waiting for.
  assign lane_macro_insert = disp_sys_valid && sys_ins_ready_int && disp_sys_is_vec;

  // The completion that a writeback is owed for: the vset path sets `vec_done_q`
  // on its launch cycle, the unit path when the unit reports done without a trap
  // or an illegal.
  assign lane_wb_new = ((vec_state_q == VEC_IDLE) && vec_launch_vset) ||
                       ((vec_state_q == VEC_RUN) && vec_unit_done &&
                        !vec_rst_trap && !vec_unit_illegal);

  // The engine's own statement that its lane state for the old quota is
  // quiesced: no staged macro, no pending writeback, nothing running. The FSM
  // will not publish without it, so a quota is never committed over live state.
  assign lane_ack = (vec_state_q == VEC_IDLE) && !vec_valid_q && !vec_wb_pending_q;

  mosaic_lane_broker #(
      // I-084: the out-of-reset share, named here so the number the
      // equal-resource comparison reads (`o_lane_quota_reset`) is the number the
      // broker starts at.
      .QUOTA_RESET (CORE_LANE_QUOTA_MAX),
      .LANES_MAX   (CORE_VEC_SLOTS)
  ) u_lane_broker (
      .clk             (clk),
      .rst             (rst),
      .req_valid_i     (lane_quota_req_i),
      .req_quota_i     (lane_quota_val_i),
      .macro_live_i    (lane_macro_live),
      .macro_new_i     (lane_macro_insert),
      .macro_done_i    (vec_macro_leave),
      .elem_new_i      (vec_launch_unit),
      .elem_done_i     (vec_unit_done),
      .wb_new_i        (lane_wb_new),
      .wb_done_i       (vec_wb_valid),
      .ack_i           (lane_ack),
      .o_quota         (lane_quota),
      .o_req_quota     (lane_req_quota),
      .o_stop_admit    (lane_stop_admit),
      .o_busy          (lane_busy),
      .o_gen           (lane_gen),
      .o_publish_ctr   (lane_publish_ctr),
      .o_ack_req_ctr   (lane_ack_req_ctr),
      .o_ack_ctr       (lane_ack_ctr),
      .o_req_mid_macro_ctr (lane_req_mid_macro_ctr),
      .o_pub_mid_macro_ctr (lane_pub_mid_macro_ctr),
      .o_abort_ctr     (lane_abort_ctr),
      .o_quota_max     (lane_quota_max),
      .o_quota_reset   (lane_quota_reset)
  );

  // The per-macro lane plan: the quota in force when the macro *launched*. It is
  // a snapshot, not a live value, and that is the whole mechanism -- a lane that
  // goes away after the launch cannot change which elements the running macro
  // owns, so no element is discarded. The plan also names the lane each element
  // completion is attributed to.
  always_ff @(posedge clk) begin
    if (rst) lane_plan_quota_q <= 4'd8;
    else if (vec_launch_unit) lane_plan_quota_q <= lane_quota;
  end

  // Physical accepted producer packets, not synthetic index-modulo attribution.
  // Unconfigured slices remain zero in the fixed-width evidence interface.
  logic [255:0] lane_elem_ctr_q;
  always_ff @(posedge clk) begin
    if (rst) begin
      lane_elem_ctr_q <= 256'd0;
    end else begin
      for (int lane = 0; lane < CORE_VEC_SLOTS; lane++) begin
        if (vec_desc_elem_done_valid[lane])
          lane_elem_ctr_q[32*lane +: 32] <= lane_elem_ctr_q[32*lane +: 32] + 32'd1;
      end
    end
  end
  assign o_lane_elem_ctr = lane_elem_ctr_q;

  assign o_lane_quota        = lane_quota;
  assign o_lane_req_quota    = lane_req_quota;
  assign o_lane_gen          = lane_gen;
  assign o_lane_busy         = lane_busy;
  assign o_lane_stop_admit   = lane_stop_admit;
  assign o_lane_macro_live   = lane_macro_live;
  assign lane_macro_live     = vec_valid_q;
  assign o_lane_publish_ctr  = lane_publish_ctr;
  assign o_lane_ack_req_ctr  = lane_ack_req_ctr;
  assign o_lane_ack_ctr      = lane_ack_ctr;
  assign o_lane_req_mid_macro_ctr = lane_req_mid_macro_ctr;
  assign o_lane_pub_mid_macro_ctr = lane_pub_mid_macro_ctr;
  assign o_lane_abort_ctr    = lane_abort_ctr;
  // I-084 evidence. `o_vec_lsu_merge_ctr` is the coalescer's own transaction
  // reduction (the elements it removed from the request stream); the rest are
  // the elaboration's resource counts, single-sourced from the localparams
  // above and the broker's own budget ports.
  assign o_vec_lsu_merge_ctr      = vec_lsu_merge_ctr;
  assign o_lane_quota_max         = lane_quota_max;
  assign o_lane_quota_reset       = lane_quota_reset;
  assign o_geom_prf_banks         = 32'(CORE_BANKS);
  assign o_geom_cache_line_bytes  = 32'(CORE_CACHE_LINE_BYTES);
  assign o_geom_cache_sets        = 32'(CORE_CACHE_SETS);
  assign o_geom_cache_ways        = 32'(CORE_CACHE_WAYS);

  // The vector-state write predicate for mstatus.VS. It is recorded per ROB slot
  // at allocation (like the FP FS predicate) and read when that slot retires, so
  // a vector macro a redirect discards never dirties VS.
  logic vec_state_wr_mem [0:CORE_ROB_N-1];
  logic vec_vs_dirty;
  integer vec_i;
  always_ff @(posedge clk) begin
    if (rst) begin
      for (vec_i = 0; vec_i < CORE_ROB_N; vec_i++) vec_state_wr_mem[vec_i] <= 1'b0;
    end else begin
      for (int lane = 0; lane < CORE_ALLOC_N; lane++) begin
        if (desc_wr_valid[lane]) begin
          vec_state_wr_mem[desc_wr_index[lane]] <= dbuf_ctl[lane].is_vec &&
                                                 (dbuf_ctl[lane].vec_kind != 3'd3);
        end
      end
      if (rob_flush_pulse) begin
        for (vec_i = 0; vec_i < CORE_ROB_N; vec_i++) vec_state_wr_mem[vec_i] <= 1'b0;
      end
    end
  end
  assign vec_vs_dirty = rob_retire_ack[0] && vec_state_wr_mem[rob_head_index[0]];

  // ---------------------------------------------------- the core's CSR read
`ifdef MOSAIC_LANE_MUTANT_VLEN_LEAK
  // NEGATIVE CONTROL (same defect as the export above, on the path software
  // actually reads): a `csrr vlenb` returns 16 + quota.
  assign csr_rdata_final = (vec_csr_addr == 12'hC22)
                         ? (vec_csr_rdata + {60'd0, lane_quota})
                         : (csr_is_vec ? vec_csr_rdata : csr_rdata);
`else
  assign csr_rdata_final = csr_is_vec ? vec_csr_rdata : csr_rdata;
`endif

  // -------- the vector engine's memory response return path (elem/field echo)
  // The packetizer identifies a response by the element and field of the
  // request it answers. The core's data port serves one accepted request at a
  // time, so the request currently outstanding is exactly the one the latch
  // holds; the fault flag and its class come from the reply itself.
  always_ff @(posedge clk) begin
    if (rst) begin
      vec_mem_rsp_elem_q  <= 7'd0;
      vec_mem_rsp_field_q <= 4'd0;
    end else if (vec_mem_req_valid && vec_mem_req_ready) begin
      vec_mem_rsp_elem_q  <= vec_mem_req_elem;
      vec_mem_rsp_field_q <= vec_mem_req_field;
    end
  end

  assign vec_mem_rsp_fault = vec_mem_rsp_valid && vec_mem_rsp_fault_raw;
  // The packetizer's fault classes: 1 page fault, 2 access fault. This
  // integration has no translation on the vector path (the profile is bare at
  // reset and the report says so), so a refused access is an access fault.
  assign vec_mem_rsp_code  = vec_mem_rsp_fault ? 4'd2 : 4'd0;

  // ==========================================================================
  // 8. Writeback arbiter
  // ==========================================================================
  // Sources 0..CORE_CLUSTERS-1 are the per-cluster completion ports (one
  // mosaic_cluster each), source CORE_CLUSTERS is the shared-unit merge
  // (MUL/DIV + FP) and source CORE_CLUSTERS+1 is the memory/CSR path. The
  // producer set is generated from the configured cluster count, so every
  // legal fabric has exactly one WB producer per physical cluster and no
  // dangling or duplicated slot.
  localparam int unsigned CORE_WB_SOURCES = CORE_CLUSTERS + 2;
  localparam int unsigned CORE_WB_SHARED_SRC = CORE_CLUSTERS;
  localparam int unsigned CORE_WB_LSU_SRC    = CORE_CLUSTERS + 1;
  localparam int unsigned CORE_WB_SEL_W      = (CORE_WB_SOURCES > 1) ? $clog2(CORE_WB_SOURCES) : 1;
  logic [CORE_WB_SOURCES-1:0] core_wb_prod_valid, core_wb_prod_ready;
  mosaic_uop_pkg::wb_event_t core_wb_prod_ev [CORE_WB_SOURCES];
  logic                       core_fast_wb_v_c, core_fast_wb1_v_c;
  logic [CORE_WB_SEL_W-1:0]   core_fast_wb_idx_c, core_fast_wb1_idx_c;
  mosaic_uop_pkg::wb_event_t  core_fast_wb_ev_c, core_fast_wb1_ev_c;

  // Dedicated acyclic zero-bubble WB candidates from purely registered sources
  // (cluster completions, shared MD/FP port2, and registered LQ load results;
  // port3_taken_sys/vec depend only on registered sys/vec head state, while
  // store_cmp_valid is guaranteed 0 whenever lq_result_valid == 1).
  always_comb begin
    logic lq_fast_v_v;
    core_fast_wb_v_c    = 1'b0;
    core_fast_wb_idx_c  = {CORE_WB_SEL_W{1'b0}};
    core_fast_wb_ev_c   = '0;
    core_fast_wb1_v_c   = 1'b0;
    core_fast_wb1_idx_c = {CORE_WB_SEL_W{1'b0}};
    core_fast_wb1_ev_c  = '0;
    lq_fast_v_v = lq_result_valid && !port3_taken_sys && !port3_taken_vec;
    if (fe_fast_fetch_en_i) begin
      for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
        if (c_wb_valid[c]) begin
          if (!core_fast_wb_v_c) begin
            core_fast_wb_v_c   = 1'b1;
            core_fast_wb_idx_c = CORE_WB_SEL_W'(c);
            core_fast_wb_ev_c  = c_wb_ev[c];
          end else if (!core_fast_wb1_v_c) begin
            core_fast_wb1_v_c   = 1'b1;
            core_fast_wb1_idx_c = CORE_WB_SEL_W'(c);
            core_fast_wb1_ev_c  = c_wb_ev[c];
          end
        end
      end
      if (port2_valid) begin
        if (!core_fast_wb_v_c) begin
          core_fast_wb_v_c   = 1'b1;
          core_fast_wb_idx_c = CORE_WB_SEL_W'(CORE_WB_SHARED_SRC);
          core_fast_wb_ev_c  = port2_ev;
        end else if (!core_fast_wb1_v_c) begin
          core_fast_wb1_v_c   = 1'b1;
          core_fast_wb1_idx_c = CORE_WB_SEL_W'(CORE_WB_SHARED_SRC);
          core_fast_wb1_ev_c  = port2_ev;
        end
      end
      if (lq_fast_v_v) begin
        if (!core_fast_wb_v_c) begin
          core_fast_wb_v_c   = 1'b1;
          core_fast_wb_idx_c = CORE_WB_SEL_W'(CORE_WB_LSU_SRC);
          core_fast_wb_ev_c  = lq_wb_ev;
        end else if (!core_fast_wb1_v_c) begin
          core_fast_wb1_v_c   = 1'b1;
          core_fast_wb1_idx_c = CORE_WB_SEL_W'(CORE_WB_LSU_SRC);
          core_fast_wb1_ev_c  = lq_wb_ev;
        end
      end
    end
  end

  always_comb begin
    core_wb_prod_valid = {CORE_WB_SOURCES{1'b0}};
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      core_wb_prod_valid[c] = c_wb_valid[c];
      core_wb_prod_ev[c]    = c_wb_ev[c];
    end
    core_wb_prod_valid[CORE_WB_SHARED_SRC] = port2_valid;
    core_wb_prod_ev[CORE_WB_SHARED_SRC]    = port2_ev;
    core_wb_prod_valid[CORE_WB_LSU_SRC]    = wb3_valid;
    core_wb_prod_ev[CORE_WB_LSU_SRC]       = wb3_ev;
  end
  always_comb begin
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      c_wb_ready[c] = core_wb_prod_ready[c];
    end
    port2_ready      = core_wb_prod_ready[CORE_WB_SHARED_SRC];
    lsu_wb_ready_int = core_wb_prod_ready[CORE_WB_LSU_SRC];
  end
  mosaic_wb_arbiter #(.SOURCES(CORE_WB_SOURCES)) u_wb (
      .clk                 (clk),
      .rst                 (rst),
      .prod_ev             (core_wb_prod_ev),
      .prod_valid          (core_wb_prod_valid),
      .prod_ready          (core_wb_prod_ready),
      .prf_wr_en           (prf_wr_en),
      .prf_wr_gen_valid    (prf_wr_gen_valid),
      .prf_wr_tag          (prf_wr_tag),
      .prf_wr_gen          (prf_wr_gen),
      .prf_wr_data         (prf_wr_data),
      .ren_wb_valid        (ren_wb_valid),
      .ren_wb_tag          (ren_wb_tag),
      .ren_wb_gen          (ren_wb_gen),
      .ren_wb_accepted     (ren_wb_accepted),
      .ren_wb_stale        (ren_wb_stale),
      .ren_wb_duplicate    (ren_wb_duplicate),
      .rob_cmp_valid       (rob_cmp_valid),
      .rob_cmp_index       (rob_cmp_index),
      .rob_cmp_gen         (rob_cmp_gen),
      .rob_cmp_uop         (rob_cmp_uop),
      .rob_cmp_exc         (rob_cmp_exc),
      .rob_cmp_accepted    (rob_cmp_accepted),
      .rob_cmp_duplicate   (rob_cmp_duplicate),
      .rob_cmp_stale       (rob_cmp_stale),
      .rob_cmp_bad_uop     (rob_cmp_bad_uop),
      .wu_valid            (wu_valid),
      .wu_tag              (wu_tag),
      .wu_gen              (wu_gen),
      .wu_val              (wu_val),
      .q_valid             (disp_rq_valid),
      .q_tag               (disp_rq_tag),
      .q_gen               (disp_rq_gen),
      .q_written           (disp_rq_written),
      .stash_rd            (rob_head_index),
      .stash_valid         (),
      .stash_value         (retire_pay_value),
      .o_wr_ctr            (wb_wr_ctr),
      .o_wake_ctr          (wb_wake_ctr),
      .o_stale_ctr         (wb_stale_ctr),
      .o_dup_ctr           (wb_dup_ctr),
      .o_rob_stale_ctr     (),
      .o_rob_dup_ctr       (),
      .o_rob_ok_ctr        (),
      .o_collision_ctr     (wb_collision_ctr),
      .o_drop_ctr          (wb_drop_ctr),
      .o_pub_ctr           (),
      .o_wide_gen_ctr      (),
      .o_store_ctr         (),
      .o_load_ctr          (),
      .o_rob_bad_ctr       (),
      .o_pub_valid         (o_wb_pub_valid),
      .o_pub_index         (o_wb_pub_index),
      .o_pub_gen           (o_wb_pub_gen),
      .o_pub_value         (o_wb_pub_value),
      .fast_wb_en_i        (core_fast_wb_v_c),
      .fast_wb_idx_i       (core_fast_wb_idx_c),
      .fast_wb_ev_i        (core_fast_wb_ev_c),
      .fast_dual_wb_en_i   (fe_fast_fetch_en_i),
      .fast_wb1_en_i       (core_fast_wb1_v_c),
      .fast_wb1_idx_i      (core_fast_wb1_idx_c),
      .fast_wb1_ev_i       (core_fast_wb1_ev_c),
      .ren_wb1_valid       (ren_wb1_valid),
      .ren_wb1_tag         (ren_wb1_tag),
      .ren_wb1_gen         (ren_wb1_gen),
      .ren_wb1_accepted    (ren_wb1_accepted),
      .ren_wb1_stale       (ren_wb1_stale),
      .ren_wb1_duplicate   (ren_wb1_duplicate),
      .rob_cmp1_valid      (rob_cmp1_valid),
      .rob_cmp1_index      (rob_cmp1_index),
      .rob_cmp1_gen        (rob_cmp1_gen),
      .rob_cmp1_uop        (rob_cmp1_uop),
      .rob_cmp1_exc        (rob_cmp1_exc),
      .rob_cmp1_accepted   (rob_cmp1_accepted),
      .rob_cmp1_duplicate  (rob_cmp1_duplicate),
      .rob_cmp1_stale      (rob_cmp1_stale),
      .rob_cmp1_bad_uop    (rob_cmp1_bad_uop),
      .wu1_valid           (wu1_valid),
      .wu1_tag             (wu1_tag),
      .wu1_gen             (wu1_gen),
      .wu1_val             (wu1_val),
      .o_pub1_valid        (o_wb_pub1_valid),
      .o_pub1_index        (o_wb_pub1_index),
      .o_pub1_gen          (o_wb_pub1_gen),
      .o_pub1_value        (o_wb_pub1_value)
  );

  // ==========================================================================
  // 9. PRF
  // ==========================================================================
  mosaic_prf u_prf (
      .clk_i               (clk),
      .rst_i               (rst),
      .wr_en_i             (prf_wr_en),
      .wr_gen_valid_i      (prf_wr_gen_valid),
      .wr_tag_i            (prf_wr_tag),
      .wr_gen_i            (prf_wr_gen),
      .wr_data_i           (prf_wr_data),
      .rd_valid_i          (prf_rd_valid),
      .rd_ready_o          (),
      .rd_tag_i            (prf_rd_tag),
      .rd_gen_i            (prf_rd_gen),
      .rsp_valid_o         (prf_rsp_valid),
      .rsp_tag_o           (),
      .rsp_gen_o           (),
      .rsp_data_o          (prf_rsp_data),
      .rsp_gen_mismatch_o  (prf_rsp_bad),
      .rsp_never_written_o (prf_rsp_never),
      .o_wr_ctr            (),
      .o_rd_ctr            (),
      .o_conflict_ctr      (),
      .o_mismatch_ctr      (),
      .o_invalid_ctr       (),
      .o_busy              ()
  );

  // ==========================================================================
  // 10. Dispatch
  // ==========================================================================
  mosaic_dispatch #(.LANES(CORE_ALLOC_N)) u_disp (
      .clk              (clk),
      .rst              (rst),
      .fab_dyn          (fab_dyn_steer),
      .fab_sched_mode   (fab_sched_mode_i),
      .dec_valid        (dbuf_valid),
      .dec_ctl          (dbuf_ctl),
      .dec_pc           (dbuf_pc),
      .dec_len          (dbuf_len),
      .dec_bits         (dbuf_bits),
      .alloc_req        (ren_alloc_req),
      .alloc_rd         (alloc_rd_w),
      .alloc_is_fp      (ren_alloc_is_fp),
      .alloc_accepted   (ren_alloc_accepted),
      .alloc_exhausted  (ren_alloc_exhausted),
      .alloc_squashed   (ren_alloc_squashed),
      .alloc_is_x0      (ren_alloc_is_x0),
      .alloc_new_valid  (ren_alloc_new_valid),
      .alloc_new_tag    (ren_new_tag),
      .alloc_new_gen    (ren_new_gen),
      .rs_addr          (ren_rs_addr),
      .rs_is_fp         (ren_rs_is_fp),
      .rs_is_x0         (ren_rs_is_x0),
      .rs_bypass        (ren_rs_bypass),
      .rs_tag           (ren_rs_tag),
      .rs_gen           (ren_rs_gen),
      .gen_valid        (ren_gen_valid),
      .rob_free_count   (rob_free_rob),
      .rename_free_count(ren_free_count),
      .rename_journal_free_count(ren_journal_free_count),
      .rob_alloc_valid  (rob_alloc_valid),
      .rob_alloc_tag    (rob_alloc_tag),
      .rob_alloc_pc     (rob_alloc_pc),
      .rob_alloc_num_uops(rob_alloc_num_uops),
      .rob_alloc_exc    (rob_alloc_exc),
      .rob_alloc_open   (rob_alloc_open),
      .rob_alloc_ok     (rob_alloc_ok),
      .rob_alloc_refused(rob_alloc_refused),
      .rob_alloc_index  (rob_alloc_index),
      .rob_alloc_gen    (rob_alloc_gen),
      .desc_wr_valid    (desc_wr_valid),
      .desc_wr_index    (desc_wr_index),
      .desc_wr_tag      (desc_wr_tag),
      .desc_wr_gen      (desc_wr_gen),
      .desc_wr_rd       (desc_wr_rd),
      .desc_wr_reg_we   (desc_wr_reg_we),
      .desc_wr_is_store (desc_wr_is_store),
      .desc_wr_len      (desc_wr_len),
      .desc_wr_insn     (desc_wr_insn),
      // ---------------------------------------------------------- memory insert
      .mem_ins_valid    (disp_mem_valid),
      .mem_ins_ready    (disp_mem_ready),
      .mem_ins_is_store (disp_mem_is_store),
      .mem_ins_is_fp    (disp_mem_is_fp),
      .mem_ins_id       (disp_mem_id),
      .mem_ins_base     (disp_mem_base),
      .mem_ins_imm      (disp_mem_imm),
      .mem_ins_size     (disp_mem_size),
      .mem_ins_signed   (disp_mem_signed),
      .mem_ins_is_amo   (disp_mem_is_amo),
      .mem_ins_amo_op   (disp_mem_amo_op),
      .mem_ins_amo_aq   (disp_mem_amo_aq),
      .mem_ins_amo_rl   (disp_mem_amo_rl),
      .mem_ins_is_lr    (disp_mem_is_lr),
      .mem_ins_is_sc    (disp_mem_is_sc),
      .mem_ins_data     (disp_mem_data),
      .mem_ins_dst_tag  (disp_mem_dst_tag),
      .mem_ins_dst_gen  (disp_mem_dst_gen),
      .mem_ins_dst_x0   (disp_mem_dst_x0),
      .mem_ins_data_valid_o(disp_mem_data_valid),
      .mem_ins_data_tag_o  (disp_mem_data_tag),
      .mem_ins_data_gen_o  (disp_mem_data_gen),
      // ---------------------------------------------------------- system insert
      .sys_ins_valid    (disp_sys_valid),
      .sys_ins_ready    (sys_ins_ready_int),
      .sys_ins_id       (disp_sys_id),
      .sys_ins_csr_addr (disp_sys_csr_addr),
      .sys_ins_csr_op   (disp_sys_csr_op),
      .sys_ins_csr_reads(disp_sys_csr_reads),
      .sys_ins_csr_writes(disp_sys_csr_writes),
      .sys_ins_is_ecall (disp_sys_is_ecall),
      .sys_ins_is_ebreak(disp_sys_is_ebreak),
      .sys_ins_is_mret  (disp_sys_is_mret),
      .sys_ins_is_sret  (disp_sys_is_sret),
      .sys_ins_is_wfi   (disp_sys_is_wfi),
      .sys_ins_is_fetch_fault (disp_sys_is_fetch_fault),
      .sys_ins_fetch_cause  (disp_sys_fetch_cause),
      .sys_ins_is_fence (disp_sys_is_fence),
      .sys_ins_is_fence_i(disp_sys_is_fence_i),
      .sys_ins_is_sfence_vma   (disp_sys_is_sfence_vma),
      .sys_ins_sfence_has_va   (disp_sys_sfence_has_va),
      .sys_ins_sfence_has_asid (disp_sys_sfence_has_asid),
      .sys_ins_is_sinval_vma   (disp_sys_is_sinval_vma),
      .sys_ins_is_sfence_w_inval (disp_sys_is_sfence_w_inval),
      .sys_ins_is_sfence_inval_ir (disp_sys_is_sfence_inval_ir),
      .sys_ins_is_hfence_vvma(disp_sys_is_hfence_vvma),
      .sys_ins_is_hfence_gvma(disp_sys_is_hfence_gvma),
      .sys_ins_is_vec   (disp_sys_is_vec),
      .sys_ins_vec      (disp_sys_vec),
      .sys_ins_src1_val (disp_sys_src1_val),
      .sys_ins_src2_val (disp_sys_src2_val),
      .sys_ins_dst_tag  (disp_sys_dst_tag),
      .sys_ins_dst_gen  (disp_sys_dst_gen),
      .sys_ins_dst_x0   (disp_sys_dst_x0),
      .rq_valid         (disp_rq_valid),
      .rq_tag           (disp_rq_tag),
      .rq_gen           (disp_rq_gen),
      .rq_written       (disp_rq_written),
      .prf_rd_valid     (prf_rd_valid),
      .prf_rd_tag       (prf_rd_tag),
      .prf_rd_gen       (prf_rd_gen),
      .prf_rsp_valid    (prf_rsp_valid),
      .prf_rsp_gen_mismatch (prf_rsp_bad),
      .prf_rsp_never_written(prf_rsp_never),
      .prf_rsp_data     (prf_rsp_data),
      .c_ins_valid     (c_ins_valid),
      .c_ins_ready     (c_ins_ready),
      .c_ins_uop       (c_ins_uop),
      .c_ins_meta      (c_ins_meta),
      .c_ins_imm       (c_ins_imm),
      .c_ins_src1_tag  (c_s1_tag),
      .c_ins_src1_gen  (c_s1_gen),
      .c_ins_src1_ready(c_s1_rdy),
      .c_ins_src1_val  (c_s1_val),
      .c_ins_src2_tag  (c_s2_tag),
      .c_ins_src2_gen  (c_s2_gen),
      .c_ins_src2_ready(c_s2_rdy),
      .c_ins_src2_val  (c_s2_val),
      .c_ins_src3_tag  (c_s3_tag),
      .c_ins_src3_gen  (c_s3_gen),
      .c_ins_src3_ready(c_s3_rdy),
      .c_ins_src3_val  (c_s3_val),
      .c_ins_dst_tag   (c_dst_tag),
      .c_ins_dst_gen   (c_dst_gen),
      .c_count_i       (c_count),
      .lt_steer_en_i     (unconv_lt_en_i && uc_lt_legal_w),
      .lt_steer_cluster_i(uc_lt_dst_cluster_w),
      .rc_rd_hit_i       (unconv_lt_en_i && (disp_rc_q_slot >= 2'd2) && uc_rc_rd_hit_w),
      .rc_rd_data_i      (uc_rc_rd_data_w),
      .fast_disp_en_i    (fe_fast_fetch_en_i),
      .fast_bpu_en_i     (fe_bpu_en_i && fe_fast_fetch_en_i),
      .wu0_valid_i       (wu_valid),
      .wu0_tag_i         (wu_tag),
      .wu0_gen_i         (wu_gen),
      .wu0_val_i         (wu_val),
      .wu1_valid_i       (wu1_valid),
      .wu1_tag_i         (wu1_tag),
      .wu1_gen_i         (wu1_gen),
      .wu1_val_i         (wu1_val),
      .wu2_valid_i       (early_wu_c0_v_c),
      .wu2_tag_i         (early_wu_c0_tag_c),
      .wu2_gen_i         (early_wu_c0_gen_c),
      .wu2_val_i         (early_wu_c0_val_c),
      .wu3_valid_i       (early_wu_c1_v_c),
      .wu3_tag_i         (early_wu_c1_tag_c),
      .wu3_gen_i         (early_wu_c1_gen_c),
      .wu3_val_i         (early_wu_c1_val_c),
      .wu4_valid_i       (early_wu_lq_v_c),
      .wu4_tag_i         (early_wu_lq_tag_c),
      .wu4_gen_i         (early_wu_lq_gen_c),
      .wu4_val_i         (early_wu_lq_val_c),
      .o_head_valid      (disp_head_valid),
      .o_head_pc         (disp_head_pc),
      .o_head_class      (disp_head_class),
      .o_head_age        (disp_head_age),
      .o_head_s1_v       (disp_head_s1_v),
      .o_head_s1_tag     (disp_head_s1_tag),
      .o_head_s1_gen     (disp_head_s1_gen),
      .o_head_s2_v       (disp_head_s2_v),
      .o_head_s2_tag     (disp_head_s2_tag),
      .o_head_s2_gen     (disp_head_s2_gen),
      .o_head_fire       (disp_head_fire),
      .o_rc_q_valid      (disp_rc_q_valid),
      .o_rc_q_tag        (disp_rc_q_tag),
      .o_rc_q_gen        (disp_rc_q_gen),
      .o_rc_q_slot       (disp_rc_q_slot),
      .o_alloc_target_cluster (alloc_unused_target_cluster),
      .o_alloc_bias_bank      (fab_alloc_bank),
      .recovering       (recovering || (fe_fast_fetch_en_i && fe_bpu_en_i && redirect_valid)),
      // A WFI halt (or an in-flight WFI not yet retired) holds allocation
      // exactly as an unresolved branch does: the front end has nothing to run
      // until the wake event.
      .barrier          ((fe_bpu_en_i ? (wfi_halt | wfi_inflight_q | fe_early_misp_hold_c)
                                      : (br_inflight | wfi_halt | wfi_inflight_q)) | ext_admit_hold_i),
      // The barrier above also holds for a WFI halt, which is not a transfer
      // (its fall-through is architectural). The refusal rule needs the
      // narrower fact: "an unresolved branch may still squash younger work".
      .branch_in_flight (fe_bpu_en_i ? 1'b0 : br_inflight),
      // V (I-059): a vector macro is live, so nothing younger allocates. The
      // macro then reaches the head with the machine behind it empty.
      .vec_block_i      (vec_block),
      .o_pop_count      (dbuf_pop_count),
      .o_alloc_ctr      (disp_alloc_ctr),
      .o_alloc_lane_ctr (disp_alloc_lane_ctr),
      .o_group_ctr      (disp_group_ctr),
      .o_insert_group_ctr(disp_insert_group_ctr),
      .o_occ_sum        (disp_occ_sum),
      .o_group_offer_ctr(disp_group_offer_ctr),
      .o_prefix_eligible_ctr(disp_prefix_eligible_ctr),
      .o_ins_ctr        (disp_ins_ctr),
      .o_illegal_ctr    (o_illegal_ctr),
      .o_exhausted_ctr  (),
      .o_squashed_ctr   (),
      .o_stall_ctr      (),
      .o_src_read_ctr   (),
      .o_src_conflict_ctr(),
      .o_src_bad_ctr    (),
      .o_rob_full_ctr   (),
      .o_queue_stall_ctr(),
      .o_queue_cnt      (),
      .o_queue_full     (),

      // -------------------------------------------------- fabric observation
      .o_fab_unit_issues(o_fab_unit_issues),
      .o_fab_reason_ctr (o_fab_reason_ctr),
      .o_fab_grant_ctr  (o_fab_grant_ctr),
      .o_fab_stall_ctr  (o_fab_stall_ctr),
      .o_fab_reject_ctr (o_fab_reject_ctr),
      .o_fab_units      (o_fab_units),
      .o_fab_classes    (o_fab_classes),
      .o_fab_age_w      (o_fab_age_w),
      .o_fab_occ_w      (o_fab_occ_w),
      .o_fab_unit_w     (o_fab_unit_w),
      .o_fab_reconfig_ctr(o_fab_reconfig_ctr)
  );



  // ==========================================================================
  // 10a. The CSR file and the interrupt decision (I-019, I-020)
  // ==========================================================================
  // Both modules are instantiated here and nowhere deeper, because both are
  // *architectural boundary* devices: the CSR file's write port is strobed by
  // the retire boundary, and the interrupt unit's decision is gated by
  // `core_can_trap`, which only the integrator can define (a boundary is a
  // property of the whole machine, not of the interrupt unit).
  //
  // The CSR read address is the staged macro's, always: the only consumer of the
  // read port is the system unit, and it presents one macro at a time.


  assign csr_addr = sys_csr_addr_q;
  // The write is strobed exactly when a system macro's completion is accepted by
  // the writeback path, so a CSR write is applied by the retirement of its
  // instruction and by nothing else -- a squashed or trapping macro never
  // strobes it. An *illegal* write is strobed too and refused by the CSR file's
  // generated legality rule; that is what makes the illegal-access trap
  // detectable without a second copy of the table here.
  assign csr_we = sys_wb_valid && sys_csr_writes_q && !csr_is_vec;

  // `mhartid` is this hart's own identifier (V-064). The generated
  // `MOSAIC_CSR_RESET_MHARTID` is a single-hart constant, so a two-hart build
  // that passed it unchanged would have both harts answer 0 -- a machine whose
  // software cannot tell its harts apart. The parameter carries HART_ID instead;
  // the constant stays the default for every single-hart instantiation.
  // `MOSAIC_MUTANT_MHARTID_SHARED` is the negative control: it wires the shared
  // constant back in so both harts report the same id, which the case's
  // distinctness check must catch.
`ifdef MOSAIC_MUTANT_MHARTID_SHARED
  localparam logic [63:0] CORE_MHARTID_VALUE = mosaic_csr_pkg::MOSAIC_CSR_RESET_MHARTID;
`else
  localparam logic [63:0] CORE_MHARTID_VALUE = CORE_XLEN'(HART_ID);
`endif

  mosaic_csr #(
      .MHARTID_VALUE      (CORE_MHARTID_VALUE)
  ) u_csr (
      .clk_i              (clk),
      .rst_i              (rst),
      .csr_addr_i         (csr_addr),
      .csr_rdata_o        (csr_rdata),
      .csr_illegal_o      (csr_illegal),
      .csr_we_i           (csr_we),
      .csr_op_i           (sys_csr_op_q),
      .csr_wdata_i        (sys_src1_q),
      .csr_wr_illegal_o   (csr_wr_illegal),
      // mcycle counts every core cycle; minstret counts retired instructions.
      // Both retire lanes are counted: a dual-retire cycle advances minstret by
      // two, not one. Wiring this to a single lane is the under-count the PMU
      // case's control restores (I-076).
      .cnt_cycle_i        (1'b1),
      .cnt_instret_i      (retire_count),
      // The Zihpm event increments (I-076): the L1D/L1I demand events already
      // counted into the debug registers below. The mapping of event to counter
      // number is recorded in config/pmu/p1.json.
      .cnt_hpm_i          (cnt_hpm_i),
      .trap_valid_i       (csr_trap_valid),
      .trap_cause_i       (trap_cause),
      .trap_tval_i        (trap_tval),
      .trap_epc_i         (trap_epc),
      // M53 / Shtvala: the faulting guest physical address (>> 2) of a
      // guest-page fault, assembled by `trap_htval` above from whichever
      // translation unit produced it, and zero for every other trap -- so the
      // CSR's "for other traps, htval is set to zero" rule is satisfied by the
      // value rather than by a second copy of the rule in the CSR file.
      .trap_htval_i       (trap_htval),
      .trap_htinst_i      (trap_htinst),
      .trap_gva_i         (trap_gva),
      .trap_commit_o      (),
      .trap_target_o      (csr_trap_target),
      .mret_valid_i       (csr_mret_valid),
      .mret_commit_o      (o_mret_valid),
      .mret_target_o      (csr_mret_target),
      .sret_valid_i       (csr_sret_valid),
      .sret_commit_o      (csr_sret_commit),
      .sret_target_o      (csr_sret_target),
      .mret_illegal_o     (csr_mret_illegal),
      .sret_illegal_o     (csr_sret_illegal),
      .wfi_illegal_o      (csr_wfi_illegal),
      .o_priv_o           (csr_priv),
      .o_medeleg_o        (csr_medeleg),
      .o_mideleg_o        (csr_mideleg),
      .pmp_sel_o          (csr_pmp_sel),
      .pmp_rdata_i        (csr_pmp_rdata),
      .pmp_we_o           (csr_pmp_we),
      .pmp_wdata_o        (csr_pmp_wdata),
      .o_sstatus_o        (csr_sstatus),
      .o_stvec_o          (csr_stvec),
      .o_sepc_o           (csr_sepc),
      .o_scause_o         (csr_scause),
      .o_stval_o          (csr_stval),
      .o_sscratch_o       (csr_sscratch),
      .o_sie_o            (),
      .o_sip_o            (),
      .o_satp_o           (csr_satp),
      .o_senvcfg_o        (csr_senvcfg),
      .o_menvcfg_o        (csr_menvcfg),
      .o_henvcfg_o        (csr_henvcfg),
      .o_scounteren_o     (),
      .o_mcounteren_o     (),
      // M53 virtualization state. The CSR owns V and the HS/VS registers; the
      // core consumes V for the ECALL-from-VS cause and the CSR-access virtual
      // instruction below, and feeds vsatp/hgatp/vsstatus.SUM/MXR to both TLBs
      // for two-stage translation. The remaining outputs are named so the state
      // is observable and the signals are live rather than dangling. This is
      // evidence plumbing, not an advertisement: whether the H extensions are
      // *delivered* is the capability ladder's decision, not this file's.
      .o_v_o              (csr_v),
      .o_hstatus_o        (csr_hstatus),
      .o_vsstatus_o       (csr_vsstatus),
      .o_vsatp_o          (csr_vsatp),
      .o_hgatp_o          (csr_hgatp),
      .o_hedeleg_o        (csr_hedeleg),
      .o_hideleg_o        (csr_hideleg),
      .o_hie_o            (csr_hie),
      .o_hip_o            (csr_hip),
      .o_hcounteren_o     (csr_hcounteren),
      .o_vstvec_o         (csr_vstvec),
      .o_htval_o          (csr_htval),
      .o_vsepc_o          (csr_vsepc),
      .o_virtual_insn_o   (csr_virtual_insn),
      .o_sret_ctr         (csr_sret_ctr),
      .o_trap_s_ctr       (csr_trap_s_ctr),
      .o_priv_illegal_ctr (csr_priv_illegal_ctr),
      .o_priv_change_ctr  (csr_priv_change_ctr),
      .mip_i              (irq_mip),
      .mip_we_o           (csr_mip_we),
      .mip_op_o           (csr_mip_op),
      .mip_wdata_o        (csr_mip_wdata),
      .mtime_i            (mtime_i),
      // RVA23 S timers/counters (I-093): the Sstc STIP source and its lock, the
      // Sscofpmf overflow request, and "an interrupt becomes pending at this
      // edge" for the retirement-boundary predicate below.
      .o_stimecmp_pending_o (csr_stimecmp_pending),
      .o_stip_locked_o      (csr_stip_locked),
      .o_lcofi_req_o        (csr_lcofi_req),
      .o_irq_imminent_o     (csr_irq_imminent),
      .o_mstatus_o        (o_csr_mstatus),
      .o_mtvec_o          (o_csr_mtvec),
      .o_mepc_o           (o_csr_mepc),
      .o_mcause_o         (o_csr_mcause),
      .o_mtval_o          (o_csr_mtval),
      .o_mscratch_o       (o_csr_mscratch),
      .o_mie_o            (o_csr_mie),
      .o_mip_o            (o_csr_mip),
      // F/D (I-050): the FP control state and the commit-time interfaces.
      .o_fcsr_o           (o_csr_fcsr),
      .o_fflags_o         (o_csr_fflags),
      .o_frm_o            (o_csr_frm),
      .fp_fflags_or_i     (fp_fflags_or),
      .fp_fs_dirty_i      (fp_fs_dirty),
      .vec_vs_dirty_i     (vec_vs_dirty),
      .o_misa_o           (),
      .o_mcycle_o         (),
      .o_minstret_o       (),
      .o_wr_ctr           (o_csr_wr_ctr),
      .o_illegal_wr_ctr   (o_csr_illegal_wr_ctr),
      .o_trap_ctr         (o_csr_trap_ctr),
      .o_mret_ctr         (o_csr_mret_ctr)
  );
/* verilator lint_off PINCONNECTEMPTY */
  mosaic_h_exec u_h_exec (
      .priv_i(csr_priv), .v_i(csr_v), .hstatus_i(csr_hstatus),
      .mstatus_i(o_csr_mstatus), .vsstatus_i(csr_vsstatus),
      .menvcfg_i(csr_menvcfg), .henvcfg_i(csr_henvcfg),
      .senvcfg_pmm_i(csr_senvcfg[33:32]),
      .is_hlv_i(lq_req_valid && h_guest_mem[lq_req.id.rob_index] &&
                !h_exec_mem[lq_req.id.rob_index]),
      .is_hlvx_i(lq_req_valid && h_guest_mem[lq_req.id.rob_index] &&
                 h_exec_mem[lq_req.id.rob_index]),
      .is_hsv_i(rob_head_valid[0] && desc_is_store[0] &&
                h_guest_mem[rob_head_index[0]]),
      .is_hfence_vvma_i(sys_hfence_vvma_q), .is_hfence_gvma_i(sys_hfence_gvma_q),
      .is_sfence_vma_i(sys_sfence_vma_q), .is_sinval_vma_i(sys_sinval_vma_q),
      .is_sfence_w_inval_i(sys_sfence_w_inval_q),
      .is_sfence_inval_ir_i(sys_sfence_inval_ir_q),
      .is_sret_i(sys_sret_q), .is_wfi_i(sys_wfi_q),
      .is_satp_access_i(sys_csr_addr_q == 12'h180 &&
                       (sys_csr_reads_q || sys_csr_writes_q)),
      .wfi_bounded_i(1'b0),
      .cbo_valid_i(rob_head_valid[0] && desc_is_store[0] && sq_pay0_size[2]),
      .cbo_size_i(sq_pay0_size),
      .o_vm_verdict_o(h_vm_verdict), .o_hfence_verdict_o(h_hfence_verdict),
      .o_sret_verdict_o(h_sret_verdict), .o_wfi_verdict_o(h_wfi_verdict),
      .o_fence_verdict_o(h_fence_verdict), .o_svinval_pair_verdict_o(h_pair_verdict),
      .o_satp_verdict_o(h_satp_verdict),
      .o_cbo_clean_flush_verdict_o(h_cbo_cf_verdict),
      .o_cbo_inval_verdict_o(h_cbo_inval_verdict),
      .o_cbo_zero_verdict_o(h_cbo_zero_verdict),
      .o_cbo_inval_flush_o(h_cbo_inval_flush),
      .o_guest_priv_o(h_guest_priv), .o_guest_vsatp_active_o(h_guest_vs_active),
      .o_guest_sum_o(h_guest_sum), .o_guest_vs_sum_o(h_guest_vs_sum),
      .o_guest_mxr_hs_o(h_guest_mxr), .o_guest_mxr_vs_o(h_guest_vs_mxr),
      .o_guest_exec_perm_o(h_guest_exec_perm), .o_hlv_pmm_o(h_guest_pmm),
      .o_pbmte_s_o(h_pbmte_s), .o_pbmte_vs_o(h_pbmte_vs),
      .o_henvcfg_stce_o(), .o_henvcfg_fiom_o()
  );
/* verilator lint_on PINCONNECTEMPTY */

  // `mideleg` is read out of the CSR file: with H it carries the VS-level bits
  // as read-only ones (see mosaic_csr), without H every legal value is 0.
  //
  // INTERRUPT VIRTUALISATION (M53/I-093) IS WIRED HERE. The unit is given the
  // hypervisor pending view `hip`, the HS-level enables `hie`, the VS-level
  // delegation `hideleg`, `vsstatus.SIE` and V, so a VS-level interrupt can be
  // selected, gated by the mode it would be taken in, and offered with the
  // virtual cause (2/6/10) the CSR file's third delegation step routes on. The
  // CSR file then writes the translated cause (1/5/9) into vscause for a VS
  // delivery.
  // Diagnostic-only interrupt-unit pending/wake observation outputs this path
  // does not read; named exact-width wires keep the build free of empty-pin
  // warnings without adding hardware.
  logic       irq_unused_timer_pending, irq_unused_soft_pending,
              irq_unused_ext_pending;
  logic [7:0] irq_unused_wake_ctr;
  mosaic_interrupt u_irq (
      .clk_i              (clk),
      .rst_i              (rst),
      .irq_soft_i         (irq_soft_i),
      .irq_timer_i        (irq_timer_i),
      .irq_ext_i          (irq_ext_i),
      .mie_i              (o_csr_mie),
      .mideleg_i          (csr_mideleg),
      .mstatus_mie_i      (o_csr_mstatus[3]),
      .priv_i             (csr_priv),
      .mstatus_sie_i      (o_csr_mstatus[1]),
      .hip_i              (csr_hip),
      .hie_i              (csr_hie),
      .hideleg_i          (csr_hideleg),
      .vsstatus_sie_i     (csr_vsstatus[1]),
      .v_i                (csr_v),
      .mip_we_i           (csr_mip_we),
      // mosaic_csr publishes the mip write operation as the 2-bit encoding;
      // the interrupt unit takes the csr_op_e the rest of the core uses.
      .mip_op_i           (mosaic_pkg::csr_op_e'(csr_mip_op)),
      .mip_wdata_i        (csr_mip_wdata),
      .mip_o              (irq_mip),
      .stimecmp_pending_i (csr_stimecmp_pending),
      .stip_locked_i      (csr_stip_locked),
      .lcofi_req_i        (csr_lcofi_req),
      .core_can_trap_i    (core_can_trap),
      .irq_valid_o        (irq_valid),
      .irq_cause_o        (irq_cause),
      .irq_timer_pending_o(irq_unused_timer_pending),
      .o_irq_soft_pending (irq_unused_soft_pending),
      .o_irq_ext_pending  (irq_unused_ext_pending),
      .wfi_valid_i        (sys_wb_valid && sys_wfi_q && !sys_exc),
      .wfi_halt_o         (wfi_halt),
      .o_irq_ctr          (irq_ctr),
      .o_halt_cycles      (halt_cycles),
      .o_wake_ctr         (irq_unused_wake_ctr),
      .o_spurious_wake_ctr(spurious_wake_ctr)
  );

  // The pending set the retire-boundary predicate watches: the interrupt unit's
  // mip view plus the hypervisor pending view. hip is not part of mip, so a
  // pending VS-level source must therefore be included in the all-younger
  // boundary hold even when mip itself is clear.
  assign irq_pending_all = irq_mip | csr_hip;

  // ==========================================================================
  // 10b. The system unit and the trap controller
  // ==========================================================================
  //
  // A CSR instruction cannot be executed by an execution unit and cannot produce
  // its result speculatively:
  //
  //   * its *read* must return the CSR state left by every older instruction, so
  //     it cannot run before those have retired;
  //   * its *write* must not be visible until the instruction itself retires, so
  //     it cannot run before that either.
  //
  // The machine therefore resolves a system macro at the ROB head, in the same
  // cycle the entry would be retiring, and the completion it produces is the
  // ordinary writeback completion: the CSR read value goes to the destination
  // through the register file and the wakeup network, the ROB entry is marked
  // done, and the write port is strobed on the same edge. Because the head is the
  // oldest unretired instruction, "at the head" *is* "after every older
  // instruction has committed", which is exactly the ordering both rules need.
  // Nothing younger has to be held: a younger consumer simply waits for the
  // wakeup of the destination tag it already named.
  //
  // The same unit resolves the three system instructions that are not CSR
  // accesses: ECALL, EBREAK and MRET. ECALL and EBREAK (and an illegal CSR
  // access) are delivered as an *exception completion* -- the writeback event
  // carries `exc.valid`, so the ROB marks the entry exceptional through the same
  // port every other fault uses, and the trap controller below then has exactly
  // one synchronous source to look at.
  //
  // One macro at a time is staged, because only one entry can be the head. The
  // staging entry is filled by dispatch in the same cycle the macro is allocated
  // (dispatch holds the macro until the entry is free, so allocation order stays
  // program order) and cleared by a redirect, whose flush discards everything at
  // and above the head.

  assign sys_head = sys_valid_q && rob_head_valid[0] &&
                    (rob_head_index[0] == sys_index_q) && (rob_head_gen[0] == sys_gen_q);
  // The staging entry is free unless a macro is staged in it; that is what
  // keeps one entry enough, because dispatch holds the macro until it can be
  // taken.
  // A vector macro is admitted here; the lane broker's stop-admit holds new
  // admission while a quota change is draining (I-059). A macro already staged
  // is not affected -- it is the work the drain is waiting for -- so this gate
  // can never deadlock against the drain.
  assign sys_ins_ready_int = !sys_valid_q && !vec_valid_q && !lane_stop_admit;

  // --------------------------------------------------------------------------
  // The fence rule (I-037)
  // --------------------------------------------------------------------------
  // A FENCE or FENCE.I is resolved here, at the ROB head, exactly as a CSR
  // access is -- but its completion is not "the head is reached". The rule this
  // profile ships is the conservative one the work package asks for:
  //
  //   A fence is complete only when the memory path it orders is *idle*: the
  //   store queue holds nothing, the load queue holds nothing, and the memory
  //   endpoint has no transaction outstanding (no accepted request in flight
  //   and no response still held for a consumer).
  //
  //   While a fence is staged, no *younger* memory macro may be handed to a
  //   queue: the memory insert port is refused, so a load or store younger than
  //   the fence cannot allocate until the fence has retired. Younger non-memory
  //   work still allocates and executes; it simply cannot retire past the fence,
  //   because the fence owns the ROB head.
  //
  // Why each conjunction is there, and what is deliberately *not* drained, is
  // argued in results/reports/I-037-fence.md. In one line: the store queue and
  // the endpoint are the two structures through which a younger access could
  // otherwise overtake a store this fence must order; the load queue is drained
  // with them because the load queue is where a *prior* access could still be
  // outstanding, and this profile chose the strong reading ("every older access
  // has completed") over the minimum RVWMO obligation.
  //
  // `fence_like_q` is the staged class; `fence_pending` is the same thing named
  // for the block, and both clear when the macro retires or a redirect discards
  // it (the staging entry's own lifetime).
  assign fence_like_q = sys_valid_q && (sys_fence_q || sys_fence_i_q ||
                                        sys_sfence_vma_q || sys_sinval_vma_q ||
                                        sys_hfence_vvma_q || sys_hfence_gvma_q);
  assign fence_pending = fence_like_q;

  // The device serializer is part of the memory path for this rule (I-038): a
  // device transaction that has been classified and taken into the serializer's
  // register is an access in flight even before the endpoint has accepted it, so
  // a fence that ignored it could retire with an MMIO access still owed. The
  // conjunction below therefore uses the serializer's busy too, and
  // `o_mem_lsu_busy` reports the whole path.
  logic dev_ser_busy;
  assign dev_ser_busy = ser_hold_valid_q || ser_dev_out_q;
  assign mem_path_idle = (sq_count == '0) && (lq_count == '0) &&
                         !sq_inflight && !ep_busy && !dev_ser_busy;

`ifdef MOSAIC_CORE_MUTANT_FENCE_EARLY
  // NEGATIVE CONTROL: the fence does not wait for the memory path. It is
  // "complete" as soon as it reaches the ROB head, so it can retire with an
  // older store still queued -- CASE=fence.code_and_data_order's
  // "the store queue is empty at every fence retirement" check names it, and
  // the data-ordering program reads a device register one access too early.
  assign fence_mem_ok = 1'b1;
`else
  // A write to mstatus is in the same class as a fence for the memory path, and
  // for a reason that is about *this* profile: mstatus.MPRV and MPP select the
  // effective privilege of loads and stores, and a CSR write does not redirect.
  // The write is resolved at the ROB head, so an access younger than it would
  // otherwise be checked against a privilege the instruction that made it did
  // not execute under. Draining the memory path before the write executes, and
  // refusing younger memory macros while it is staged (below), is what makes the
  // sampled value the architectural one.
  assign fence_mem_ok = (!fence_like_q && !sys_priv_wr_q) || mem_path_idle;
`endif

`ifdef MOSAIC_CORE_MUTANT_FENCE_ACCESS_PAST
  // NEGATIVE CONTROL: younger *loads* are not blocked while a fence is staged
  // (younger stores still are: a younger store in the queue would make the
  // fence's own "store queue empty" drain rule unsatisfiable, so the mutation
  // would deadlock rather than let an access past). The younger load allocates
  // and issues while the older store is still queued, reads the device before
  // the publish, and the data-ordering program publishes a wrong difference.
  logic fence_block_younger_c;
  assign fence_block_younger_c = fence_pending && disp_mem_is_store;
`else
  logic fence_block_younger_c;
  assign fence_block_younger_c = fence_pending || sys_priv_wr_q;
`endif

  // The one thing that makes a system macro trap rather than complete. `csr_illegal`
  // is "the address is not implemented"; `csr_wr_illegal` is "this write is not
  // legal for that address" (a read-only CSR, or one the profile does not
  // implement), and it is evaluated on the *intended* write, so it does not
  // depend on the completion being accepted.
  logic csr_access_illegal;

  assign csr_access_illegal = (sys_csr_op_q != mosaic_pkg::CSR_NONE) &&
                              (csr_is_vec ? vec_csr_illegal
                               : (csr_illegal ||
                                  (sys_csr_writes_q && csr_wr_illegal)));

  // SFENCE.VMA's own legality (I-046). The spec makes it an illegal instruction
  // in U-mode, and in S-mode when mstatus.TVM is set ("attempts to ... execute
  // SFENCE.VMA ... while executing in S-mode will raise an illegal instruction
  // exception"). It is available in M-mode. The TVM bit is mstatus[20], the same
  // bit the CSR file reads for the satp-access rule.
  //
  // SINVAL.VMA is covered by the same rule: "SINVAL.VMA ... require[s] the same
  // permissions and raise[s] the same exceptions as SFENCE.VMA ...
  // an attempt to execute any of these instructions in U-mode always raises an
  // illegal-instruction exception" and "an attempt to execute SINVAL.VMA ...
  // in S-mode ... when mstatus.TVM=1 also raises an illegal-instruction
  // exception" (svinval.adoc, norm:Svinval_illegal_instruction_u_mode /
  // norm:Svinval_illegal_instruction_tvm). The core applies this predicate to
  // both classes, which is why `csr_sfence_illegal` is named for the pair and
  // not only for SFENCE.VMA.
  logic csr_sfence_illegal;
`ifdef MOSAIC_CORE_MUTANT_SVINVAL_U_LEGAL
  // NEGATIVE CONTROL: the U-mode refusal is removed for every Svinval
  // instruction, so a U-mode attempt executes instead of raising an illegal
  // instruction. The TVM rule is left intact: only the U-mode half is the
  // defect. The case's U-mode phase names it.
  assign csr_sfence_illegal = !csr_v && (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_S) &&
                              (o_csr_mstatus[20] == 1'b1);
`else
  assign csr_sfence_illegal = !csr_v &&
                              ((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U) ||
                               ((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_S) &&
                                (o_csr_mstatus[20] == 1'b1)));
`endif

  // SFENCE.W.INVAL / SFENCE.INVAL.IR are *not* covered by TVM: "SFENCE.W.INVAL
  // and SFENCE.INVAL.IR are unaffected by the mstatus.TVM and hstatus.VTVM
  // fields and hence are always permitted in S-mode and VS-mode"
  // (norm:Svinval_sfence_w_inval_inval_s_vs_mode). Only U-mode refuses them
  // (norm:Svinval_sfence_w_inval_inval_u_mode). The note explains why: they have
  // no visible side effects, so trapping SINVAL.VMA is sufficient for emulation.
  logic csr_svinval_pair_illegal;
`ifdef MOSAIC_CORE_MUTANT_SVINVAL_U_LEGAL
  assign csr_svinval_pair_illegal = 1'b0;
`else
  assign csr_svinval_pair_illegal = (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U);
`endif

  // The satp-write pulse is derived from the committed register itself rather
  // than from the write's address, because `satp` and its address constant
  // exist only in a profile with S-mode: a change of the committed value is
  // exactly "an instruction wrote satp and the write was not canonicalised
  // away", and it needs no profile-specific name here.
  logic [63:0] csr_satp_prev_q;
  always_ff @(posedge clk) begin
    if (rst) csr_satp_prev_q <= 64'd0;
    else     csr_satp_prev_q <= csr_satp;
  end

  logic [63:0] tlb_sfence_va;
  logic [15:0] tlb_sfence_asid;

  // The invalidate pulse (I-046) and its Svinval extension (I-092 M44).
  // SINVAL.VMA drives the *same* wire SFENCE.VMA does, with the same
  // rs1/rs2 semantics, and that wire is connected to both `mosaic_tlb`
  // instances in this module (`u_tlb` for data and `u_itlb` for instruction
  // fetch) -- so one SINVAL.VMA invalidates exactly what one SFENCE.VMA with the
  // same operands would, on both caches. This is norm:Svinval_sinval_vma_
  // invalidates_same_as_sfence_vma.
  //
  // The ordering guarantee this machine makes is the spec's "simpler
  // implementation" (svinval.adoc, NOTE): SINVAL.VMA is performed at its own
  // point in program order, exactly like SFENCE.VMA. It is therefore never
  // skipped and never reordered, whether or not it sits between SFENCE.W.INVAL
  // and SFENCE.INVAL.IR. That is stronger than the extension requires -- inside
  // the window the extension *permits* skipping or reordering, but does not
  // require it, so performing the invalidation is always conforming. Outside
  // the window the invalidation is mandatory, and the two mutants below are the
  // controls for dropping it.
`ifdef MOSAIC_CORE_MUTANT_SVINVAL_NOOP
  // NEGATIVE CONTROL: SINVAL.VMA performs no invalidation at all -- it retires
  // as a pure no-op. The case's window-equivalence phase names it (the bracketed
  // SFENCE.W.INVAL/SINVAL.VMA/SFENCE.INVAL.IR sequence no longer has an
  // SFENCE.VMA's effect).
  assign tlb_sfence_valid = sys_wb_valid && sys_sfence_vma_q && !sys_exc;
`elsif MOSAIC_CORE_MUTANT_SVINVAL_WINDOW_ONLY
  // NEGATIVE CONTROL: the invalidate pulse is gated on a window flag that only
  // SFENCE.W.INVAL sets and only SFENCE.INVAL.IR clears, so a SINVAL.VMA that
  // is *not* bracketed by the window is skipped. That is exactly the ordering
  // the extension forbids outside the window, and the case's outside-window
  // phase names it. (A bracketed SINVAL.VMA still works, which is what
  // distinguishes this control from SVINVAL_NOOP.)
  logic svinval_window_q;
  always_ff @(posedge clk) begin
    if (rst) svinval_window_q <= 1'b0;
    else if (sys_wb_valid && !sys_exc) begin
      if (sys_sfence_w_inval_q)      svinval_window_q <= 1'b1;
      else if (sys_sfence_inval_ir_q) svinval_window_q <= 1'b0;
    end
  end
  assign tlb_sfence_valid = sys_wb_valid &&
                            (sys_sfence_vma_q ||
                             (sys_sinval_vma_q && svinval_window_q)) && !sys_exc;
`else
  assign tlb_sfence_valid = sys_wb_valid &&
                            (sys_sfence_vma_q || sys_sinval_vma_q ||
                             sys_hfence_vvma_q || sys_hfence_gvma_q) && !sys_exc;
`endif
  assign tlb_satp_write   = (csr_satp != csr_satp_prev_q);
  assign tlb_sfence_va    = sys_src1_q;
  assign tlb_sfence_asid  = sys_src2_q[15:0];

  always_comb begin
    sys_exc       = 1'b0;
    sys_exc_cause = {CORE_XLEN{1'b0}};
    if (sys_head && !rob_head_complete[0]) begin
      if (sys_fetch_fault_q) begin
        // The front end was not allowed to read this address. The cause is the
        // instruction *access* fault (1) for a PMP refusal or an implicit PTE
        // read fault, or the instruction *page* fault (12) for an address
        // translation fault -- never the illegal-instruction exception (2): the
        // machine never saw an encoding to call illegal, and the value
        // mtval/stval receive is the PC, which is the faulting virtual address.
        sys_exc       = 1'b1;
        sys_exc_cause = {59'd0, sys_fetch_cause_q};
      end else if (sys_ecall_q) begin
        // ECALL has one encoding and three causes: the code identifies the mode
        // the call was made *from*, which is the architectural privilege at the
        // boundary -- the system unit resolves the macro at the ROB head, so
        // that is the instruction's own mode and not a speculative guess.
        sys_exc       = 1'b1;
        // With H, an ECALL from VS-mode is cause 10 and one from VU-mode keeps
        // cause 8 ("environment calls from VS-mode are assigned cause 10,
        // whereas those from HS-mode or S-mode use cause 9 as usual",
        // src/hypervisor.tex Table hcauses).
        sys_exc_cause = (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M) ? mosaic_pkg::EXC_ECALL_M
                      : (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_S) ? (csr_v ? mosaic_pkg::EXC_ECALL_VS
                                                                             : mosaic_pkg::EXC_ECALL_S)
                                                                   : mosaic_pkg::EXC_ECALL_U;
      end else if (sys_ebreak_q) begin
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_BREAKPOINT;
      end else if (h_hfence_verdict != 0 || h_sret_verdict != 0 ||
                   h_wfi_verdict != 0 || h_fence_verdict != 0 ||
                   h_pair_verdict != 0 || h_satp_verdict != 0) begin
        sys_exc = 1'b1;
        sys_exc_cause = (h_hfence_verdict == 2 || h_sret_verdict == 2 ||
                         h_wfi_verdict == 2 || h_fence_verdict == 2 ||
                         h_pair_verdict == 2 || h_satp_verdict == 2)
                        ? mosaic_pkg::EXC_VIRTUAL_INSN : mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (csr_access_illegal) begin
        // In V=1 an HS-qualified access that is refused is a *virtual*
        // instruction exception (cause 22), not an illegal instruction: "When
        // V=1, a virtual instruction exception (code 22) is normally raised
        // instead of an illegal instruction exception if the attempted
        // instruction is HS-qualified but is prevented from executing when V=1"
        // (src/hypervisor.tex L2854-L2860). `csr_virtual_insn` is that
        // HS-qualified test, answered in mosaic_csr where the privilege and
        // counter gates live.
        sys_exc       = 1'b1;
        sys_exc_cause = csr_virtual_insn ? mosaic_pkg::EXC_VIRTUAL_INSN
                                         : mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (sys_mret_q && csr_mret_illegal) begin
        // "An xRET instruction can be executed in privilege mode x or higher":
        // MRET below M-mode is an illegal instruction.
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (sys_sret_q && csr_sret_illegal) begin
        // SRET in U-mode, or in S-mode with mstatus.TSR set.
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (sys_wfi_q && csr_wfi_illegal) begin
        // WFI in U-mode, or in S-mode with mstatus.TW set.
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (sys_sfence_vma_q && csr_sfence_illegal) begin
        // SFENCE.VMA in U-mode, or in S-mode with mstatus.TVM set: the
        // specification makes both an illegal instruction.
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if (sys_sinval_vma_q && csr_sfence_illegal) begin
        // SINVAL.VMA takes SFENCE.VMA's exact legality (svinval.adoc):
        // illegal in U-mode, and in S-mode when mstatus.TVM=1.
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end else if ((sys_sfence_w_inval_q || sys_sfence_inval_ir_q) &&
                   csr_svinval_pair_illegal) begin
        // SFENCE.W.INVAL / SFENCE.INVAL.IR in U-mode: an illegal instruction.
        // They are permitted in S-mode regardless of mstatus.TVM, so this arm
        // tests the U-only predicate and not the TVM one.
        sys_exc       = 1'b1;
        sys_exc_cause = mosaic_pkg::EXC_ILLEGAL_INSN;
      end
    end
  end

  // Execution. A trap being taken in this cycle wins: the interrupt is blocked
  // outright while a system macro is at the head (see `core_can_trap` below), and
  // a synchronous exception on the head is not a system macro's to make.
  // `sys_wb_pending_q` is the "one completion outstanding" rule the writeback
  // arbiter's producers keep: the system macro is executed once and its
  // completion is offered once. Without it the macro would be re-executed in the
  // cycle the arbiter *publishes* that completion, because the ROB's done bit
  // only lands at the end of that cycle -- which would commit a CSR write and an
  // MRET twice.
  assign sys_exec = sys_head && !rob_head_complete[0] && !sys_wb_pending_q &&
                    !head_exc_trap && !irq_valid &&
                    !sys_trap_q && !recovering && !redirect_valid &&
                    !wfi_halt && fence_mem_ok;
  // The trap this macro resolves to, latched in the cycle its completion is
  // accepted so that the trap controller sees it at the boundary one cycle later.
  // An excepting head -- an undecoded word carrying its allocation exception
  // -- resolves through that exception (illegal, original encoding as tval),
  // never as a fetch fault or a CSR access: this guard keeps the system unit's
  // own trap latch out of the way on the same cycle.
  assign sys_trap_now = sys_head && !rob_head_complete[0] && sys_exc &&
                        !rob_head_exc[0];

  // The completion, on the writeback arbiter's memory port (port 3). That port is
  // shared rather than duplicated because the two producers can be kept apart by
  // construction: while the system unit wants it, the memory path is held --
  // a load result waits in the load queue, and a store insert is refused (which
  // is what keeps `store_cmp_valid` from being offered and lost). The system unit
  // in turn waits for the port to be free (`wb_ready3`), so a retry never
  // re-applies a CSR write that the first attempt already made.
  always_comb begin
    sys_wb_ev.id.hart      = CORE_HART_ID;
    sys_wb_ev.id.rob_index = sys_index_q;
    sys_wb_ev.id.rob_gen   = sys_gen_q;
    sys_wb_ev.id.uop_index = sys_uop_q;
    sys_wb_ev.dst.tag      = sys_dst_x0_q ? {CORE_TAG_W{1'b0}} : sys_dst_tag_q;
    sys_wb_ev.dst.gen      = {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, sys_dst_gen_q};
    sys_wb_ev.dst.x0       = sys_dst_x0_q;
    sys_wb_ev.value_valid  = !sys_dst_x0_q;
    sys_wb_ev.value        = sys_csr_reads_q ? csr_rdata_final : {CORE_XLEN{1'b0}};
    // A system macro never raises its exception through the writeback path.
    // The retire stream publishes one event per retired macro, and an
    // exception completion would publish a second lane-0 event for a macro
    // that never retired. ECALL/EBREAK/illegal-CSR are therefore *latched*
    // here and taken by the trap controller below, at the boundary, one cycle
    // later; a memory fault keeps the writeback route, because that is where
    // the LSU reports it and where the ROB's exception bit comes from.
    sys_wb_ev.exc.valid    = 1'b0;
    sys_wb_ev.exc.cause    = {CORE_XLEN{1'b0}};
    sys_wb_ev.exc.tval     = {CORE_XLEN{1'b0}};
    sys_wb_ev.is_store     = 1'b0;
    sys_wb_ev.is_load      = 1'b0;
  end

  assign sys_wb_want = sys_exec;
  assign port3_taken_sys = sys_wb_want;
  assign port3_taken_vec = vec_wb_want && !port3_taken_sys;
  assign vec_wb_valid    = vec_wb_want && lsu_wb_ready_int;
  assign sys_wb_valid    = sys_wb_want && lsu_wb_ready_int;

  // ==========================================================================
  // The cache fence (I-042): FENCE.I writes the D-cache back, then invalidates
  // the I-cache
  // ==========================================================================
  // The caches are write-back and non-coherent, so the store a program patches
  // its own code with can still be *dirty in the data cache* when the FENCE.I
  // retires -- and the instruction cache, refilling from memory, would read the
  // old bytes. The fence therefore does two things, in this order:
  //
  //   1. it writes the data cache back to memory (and invalidates it), so the
  //      patched bytes are in memory;
  //   2. it invalidates the instruction cache, so the next fetch refills.
  //
  // It holds the front end off for the whole window: `icache_flush` is a *level*
  // asserted from the first step to the last, and the instruction cache path
  // refuses requests while it is high. The two steps are ordered because step 2's
  // refill must not read memory before step 1's bytes have been written there.
  //
  // The sequence starts in the cycle FENCE.I executes (`sys_exec`, which the
  // existing drain rule has already gated on the memory path being idle) and only
  // when the caches are enabled: with `cache_en_i` low there is nothing to flush
  // and the machine's cycle timing is exactly what it was.
  typedef enum logic [1:0] { CF_IDLE = 2'd0, CF_D = 2'd1, CF_I = 2'd2 } cf_state_e;
  cf_state_e cf_state;

  always_ff @(posedge clk) begin
    if (rst) begin
      cf_state <= CF_IDLE;
    end else begin
      case (cf_state)
        CF_IDLE: if (cache_en_i && sys_exec && sys_fence_i_q) cf_state <= CF_D;
`ifdef MOSAIC_CACHE_MUTANT_FENCEI_NO_FLUSH
        // NEGATIVE CONTROL: the fence writes the data cache back and then stops,
        // never invalidating the instruction cache. The patched bytes do reach
        // memory (so the store itself is not the defect) and the front end keeps
        // executing the line it already holds, which is exactly the
        // self-modifying-code hazard FENCE.I exists to close. The case's
        // "FENCE.I made the patched instruction visible" comparison names it.
        CF_D:    if (dcache_flush_done) cf_state <= CF_IDLE;
`else
        CF_D:    if (dcache_flush_done) cf_state <= CF_I;
`endif
        CF_I:    if (icache_flush_done) cf_state <= CF_IDLE;
        default: cf_state <= CF_IDLE;
      endcase
    end
  end

  assign dcache_flush     = (cf_state == CF_D);
`ifdef MOSAIC_CACHE_MUTANT_FENCEI_NO_FLUSH
  // NEGATIVE CONTROL (continued): the instruction cache is never asked to
  // invalidate, so no flush acknowledgement is waited for either.
  assign icache_flush     = 1'b0;
  assign cache_fence_busy = (cf_state == CF_D);
`else
  assign icache_flush     = (cf_state != CF_IDLE);
  assign cache_fence_busy = (cf_state != CF_IDLE);
`endif
  assign wb3_valid    = port3_taken_sys ? sys_wb_valid
                      : (port3_taken_vec ? vec_wb_valid : lsu_wb_valid);
  assign wb3_ev       = port3_taken_sys ? sys_wb_ev
                      : (port3_taken_vec ? vec_wb_ev : lsu_wb_ev);
  assign lsu_wb_ready = lsu_wb_ready_int && !port3_taken_sys && !port3_taken_vec;

  // MRET updates mstatus in its own execution cycle, exactly as a CSR write
  // would, and its redirect is requested from the cycle its entry is complete --
  // the arbiter's head-retire gate is what makes it act in the cycle the MRET
  // instruction actually retires.
  // A staged system macro that writes mstatus. See the fence rule above for what
  // this buys: the write cannot execute until the memory path is idle, and no
  // younger memory macro may allocate while it is staged, so no access can be
  // checked against a privilege its instruction did not execute under.
  assign sys_priv_wr_q = sys_valid_q && sys_csr_writes_q &&
                         (sys_csr_addr_q == 12'h300 || sys_csr_addr_q == 12'h100 ||
                          sys_csr_addr_q == 12'h600 || sys_csr_addr_q == 12'h200 ||
                          sys_csr_addr_q == 12'h30a || sys_csr_addr_q == 12'h60a ||
                          sys_csr_addr_q == 12'h10a || sys_csr_addr_q == 12'h180 ||
                          sys_csr_addr_q == 12'h280 || sys_csr_addr_q == 12'h680);

  assign csr_mret_valid = sys_wb_valid && sys_mret_q && !sys_exc;
  // SRET is strobed exactly like MRET: the CSR file performs the supervisor
  // return in the cycle the instruction's completion is accepted by the
  // writeback arbiter, and the redirect that follows restarts the front end at
  // sepc.
  assign csr_sret_valid = sys_wb_valid && sys_sret_q && !sys_exc;
  // `!sys_exc` is what makes an *illegal* xRET an exception rather than an
  // effect. The macro's completion is still offered -- that is what latches
  // `sys_trap_q` and takes the trap -- but the return itself must not happen:
  // without this term an MRET executed below M-mode changed the privilege and
  // redirected to mepc in the same cycle its exception was recorded, so the trap
  // was then taken from the mode the illegal return had just entered.
  // CASE=privilege.permission_matrix found exactly that, as `mret` executed in
  // S-mode trapping with mstatus.MPP = U.

  // ------------------------------------------------------- the trap controller
  // Two things can trap from the head, and they are the same event as far as
  // everything downstream is concerned:
  //
  //   * a *synchronous* exception. The ROB carries the bit and this file carries
  //     the payload (cause and tval), recorded from the completion that raised it
  //     -- so a load/store fault from the LSU and an ECALL/EBREAK/illegal-CSR
  //     from the system unit arrive here by one path.
  //   * an *interrupt*, offered by mosaic_interrupt only at a boundary this file
  //     declares legal.
  //
  // The PC written to mepc differs between the two and only by what the ISA says:
  // for a synchronous exception it is the faulting instruction (the head, which
  // does not retire), and for an interrupt it is the instruction that will
  // execute after the return -- which is the same head, because the interrupt is
  // taken *before* it retires.
  assign exc_gen_match  = exc_rec_gen_q[rob_head_index[0]];
  assign exc_cause_head = (exc_gen_match == rob_head_gen[0])
                          ? exc_cause_q[rob_head_index[0]] : {CORE_XLEN{1'b0}};
  assign exc_tval_head  = (exc_gen_match == rob_head_gen[0])
                          ? exc_tval_q[rob_head_index[0]] : {CORE_XLEN{1'b0}};

  // The retire event's payload uses each lane's own generation-tagged record.
  // A memory fault event on the retire stream therefore carries the cause
  // and tval the fault reported, instead of the zero a second copy of the
  // exception path would have supplied.
  for (genvar lane = 0; lane < CORE_RET_N; lane++) begin : g_retire_exception
    assign pay_exc_cause_vec[lane] = (exc_rec_gen_q[rob_head_index[lane]] == rob_head_gen[lane])
                                    ? exc_cause_q[rob_head_index[lane]] : '0;
    assign pay_exc_tval_vec[lane] = (exc_rec_gen_q[rob_head_index[lane]] == rob_head_gen[lane])
                                   ? exc_tval_q[rob_head_index[lane]] : '0;
  end

  assign head_exc_trap = rob_head_valid[0] && rob_head_exc[0] &&
                         !redirect_valid && !recovering;
  // Every source of a trap is gated the same way, and the gate has to be here
  // rather than only on the arrival of the redirect: a resolved system trap is
  // held until the redirect that takes it, and without the gate it would be
  // taken a second time in the very cycle that redirect is in flight -- as a
  // second trap with a stale head. `irq_valid` is already gated this way by
  // `core_can_trap`.
  assign sys_trap_take = sys_trap_q && !redirect_valid && !recovering;
  assign trap_is_irq   = !head_exc_trap && !sys_trap_take && !vec_trap_take && irq_valid;
  assign trap_decision = head_exc_trap || sys_trap_take || vec_trap_take || irq_valid;

`ifdef MOSAIC_CORE_MUTANT_TRAP_EPC_NEXT
  // NEGATIVE CONTROL: the exception Program Counter is the instruction *after*
  // the faulting one. `mret` then resumes at the wrong instruction, and the
  // failing program's own trap handler -- which compares mepc against the
  // address it armed -- reports it.
  assign trap_epc_sync = rob_head_pc[0] + CORE_XLEN'(4);
`else
  assign trap_epc_sync = rob_head_pc[0];
`endif
`ifdef MOSAIC_CORE_MUTANT_IRQ_EPC_NEXT
  // NEGATIVE CONTROL: the interrupted instruction is skipped by skipping its
  // Program Counter, the mirror of the case above. mepc must name the instruction
  // that will execute after `mret` -- the one the interrupt was taken before --
  // not the one after it.
  assign trap_epc_irq = rob_head_pc[0] + CORE_XLEN'(4);
`else
  assign trap_epc_irq = rob_head_pc[0];
`endif

  assign trap_epc   = trap_is_irq ? trap_epc_irq : trap_epc_sync;
  assign trap_cause = head_exc_trap ? exc_cause_head
                      : (vec_trap_take ? vec_trap_cause_q
                      : (sys_trap_q ? sys_trap_cause_q : irq_cause));
  // A memory fault carries its own tval through the ROB's exception record; a
  // synchronous system trap carries one only when the ISA defines it -- the
  // instruction access fault of a denied fetch names the address that could not
  // be read, and every other system trap (ECALL, EBREAK, the illegal returns)
  // has no informative value, which this profile writes as zero rather than
  // guessing an encoding. A vector memory fault names the faulting element's
  // address, exactly as the scalar access it resembles would.
  assign trap_tval  = head_exc_trap ? exc_tval_head
                      : (vec_trap_take ? vec_trap_tval_q
                      : (sys_trap_q ? sys_trap_tval_q : {CORE_XLEN{1'b0}}));

  // M53: htval, the faulting guest physical address >> 2. It is nonzero only for
  // a guest-page fault (cause 20/21/23) and only for the two trap routes that
  // can produce one:
  //
  //   * a load (or LR/AMO/SC) translation fault, which arrives as the head's own
  //     exception through the ROB and whose GPA the load stage recorded keyed to
  //     that load's ROB identity;
  //   * a store translation fault or a fetch fault, both of which arrive as a
  //     staged system trap (`sys_trap_htval_q`).
  //
  // `trap_is_guest_page` is tested here rather than at each source because it is
  // the ISA rule that decides whether htval is written at all: an access fault,
  // an interrupt, an ECALL or a vector fault must clear it to zero. The load
  // record's identity check is the same generation test the ROB exception uses,
  // so a stale record from a discarded load can never be read as this head's.
  assign trap_is_guest_page = (trap_cause == 64'd20) || (trap_cause == 64'd21) ||
                              (trap_cause == 64'd23);
  assign trap_htval = !trap_is_guest_page ? 64'd0
                      : head_exc_trap
                        ? ((lq_xl_htval_valid_q &&
                            (lq_xl_htval_idx_q == rob_head_index[0]) &&
                            (lq_xl_htval_gen_q == rob_head_gen[0]))
                           ? lq_xl_htval_q : 64'd0)
                        : (sys_trap_take ? sys_trap_htval_q : 64'd0);
  assign trap_htinst = !trap_is_guest_page ? 64'd0
                       : head_exc_trap
                         ? ((lq_xl_htval_valid_q &&
                             lq_xl_htval_idx_q == rob_head_index[0] &&
                             lq_xl_htval_gen_q == rob_head_gen[0])
                            ? lq_xl_htinst_q : 64'd0)
                         : (sys_trap_take ? sys_trap_htinst_q : 64'd0);
  assign trap_gva = rob_head_valid[0] && h_guest_mem[rob_head_index[0]] &&
                    (trap_cause == 4 || trap_cause == 5 || trap_cause == 13 ||
                     trap_cause == 21 || trap_cause == 6 || trap_cause == 7 ||
                     trap_cause == 15 || trap_cause == 23);

  assign csr_trap_valid = trap_decision;

  // The legal boundary the interrupt unit is allowed to offer a trap at. It is
  // *not* a trap already being taken, not a redirect in flight, not a system
  // macro waiting to be resolved (the CSR access owns the boundary), not a WFI
  // halt, and the head must exist. A synchronous exception at the head is
  // excluded too: the instruction's own fault is taken first, and the interrupt
  // is offered again at the handler's first boundary.
  //
  // I-038 adds one more conjunct: no device transaction may be in flight. A
  // device load is issued from the head, so an interrupt taken at the head while
  // its access is in the memory system would retire *nothing* for that access --
  // the device's side effect would have happened for an instruction that never
  // commits. Blocking the interrupt until the access completes makes the
  // side effect and the commit the same instruction again. The window is the
  // access latency, and the load's own fault path is unaffected: an error
  // response arrives as the head's exception, which `head_exc_trap` takes.
  assign core_can_trap = rob_head_valid[0] && !rob_head_exc[0] && !sys_head &&
                         !vec_valid_q &&
                         !redirect_valid && !recovering && !wfi_halt &&
                         !dev_ser_busy;

  // Retirement is suppressed in the cycle a trap is decided, for the interrupt's
  // sake: a completed instruction at the head would otherwise retire in the same
  // cycle the interrupt was taken, and mepc would name an instruction that had
  // already committed. (`rob_head_ready` already excludes the exceptional case.)
  //
  // The FP-state conjunct (`fp_fs_trap_now`) is the scalar half of the FS
  // legality rule: the retiring head is an FP-state instruction (arithmetic,
  // move, load or store -- `fp_state_dep_mem`) and FP state is Off. The check
  // lives at this boundary and nowhere earlier because it must not be decided
  // from stale state: an older `csrw mstatus` that flips FS (either direction)
  // retires strictly before this head, so here the field is the value the FP
  // instruction's own architectural point must see. Suppression keeps every
  // effect reversible: the store authorisation (and with it the drain) is this
  // same retirement, the FP destination commits only at it, and the
  // completion's flags merge only with its ack.
  // The scalar FP-state Off check, evaluated at the ROB head. It does not
  // wait for the instruction to complete: an FP load must be refused *before*
  // its memory authorization, and once the FP-state instruction is the head,
  // every older mstatus write has retired, so the field is architectural and
  // the trap is due now. The store's translation and PMP decisions keep
  // priority for a store head (their own branches take it), and the existing
  // suppression terms still hold retirement so the redirect names the
  // instruction's own PC.
  logic fp_fs_trap_now;
  assign fp_fs_trap_now = !trap_decision &&
                          !store0_pmp_deny_c && !st_lane0_blocks_c &&
                          !store0_xl_fault_c &&
                          rob_head_valid[0] && !rob_head_exc[0] &&
                          !sys_head && !vec_valid_q &&
                          !redirect_valid && !recovering &&
                          fp_state_dep_mem[rob_head_index[0]] && fp_state_off_c;

  assign ret_req_gated[0] = ret_req[0] && !trap_decision && !store0_pmp_deny_c &&
                         !st_lane0_blocks_c && !store0_xl_fault_c &&
                         !fp_fs_trap_now && !redirect_valid &&
                         !(fe_bpu_en_i && fe_head0_wait_res_c) &&
                         !(desc_is_store[0] && !sq_pay0_ready);

  // The redirect request. A trap acts immediately (the trapping entry does not
  // retire); an MRET or a FENCE.I acts through the ordinary head-retire gate, in
  // the cycle the instruction retires.
  //
  // FENCE.I re-enters the pipeline at the instruction after itself (pc + 4). It
  // is a *system* redirect -- `sys_redirect_kill` -- so the front end, the decode
  // buffer, the clusters, both memory queues and the rename state are all torn
  // down and rebuilt from the committed boundary, exactly as they are for a trap.
  // That teardown is the invalidation: every instruction the fetch unit had
  // already delivered (in the decode buffer, in dispatch, in the pipeline) is
  // discarded, and the fetch that follows is a fresh one with the redirect's
  // epoch. See results/reports/I-037-fence.md.
`ifdef MOSAIC_CORE_MUTANT_FENCEI_SKIP
  // NEGATIVE CONTROL: FENCE.I resumes one instruction too far, so the first
  // instruction after it is skipped. A legitimate instruction is lost -- a wrong
  // retirement stream, not a hang.
  assign sys_redir_pc = trap_decision ? csr_trap_target
                                      : (sys_fence_i_q ? (rob_head_pc[0] + CORE_XLEN'(8))
                                                      : ((sys_sfence_vma_q || sys_sinval_vma_q || sys_hfence_vvma_q || sys_hfence_gvma_q) ? (rob_head_pc[0] + CORE_XLEN'(4))
                                                       : (sys_sret_q ? csr_sret_target
                                                                     : csr_mret_target)));
`elsif MOSAIC_CORE_MUTANT_MRET_PC_WRONG
  // NEGATIVE CONTROL: MRET returns to the instruction after mepc. The failing
  // program's interrupt round trip then resumes one instruction late.
  assign sys_redir_pc = trap_decision ? csr_trap_target
                                      : (sys_fence_i_q ? (rob_head_pc[0] + CORE_XLEN'(4))
                                                      : ((sys_sfence_vma_q || sys_sinval_vma_q || sys_hfence_vvma_q || sys_hfence_gvma_q) ? (rob_head_pc[0] + CORE_XLEN'(4))
                                                       : (sys_sret_q ? (csr_sret_target + CORE_XLEN'(4))
                                                                     : (csr_mret_target + CORE_XLEN'(4)))));
`else
  assign sys_redir_pc = trap_decision ? csr_trap_target
                                      : (sys_fence_i_q ? (rob_head_pc[0] + CORE_XLEN'(4))
                                                      : ((sys_sfence_vma_q || sys_sinval_vma_q || sys_hfence_vvma_q || sys_hfence_gvma_q) ? (rob_head_pc[0] + CORE_XLEN'(4))
                                                       : (sys_sret_q ? csr_sret_target
                                                                     : csr_mret_target)));
`endif
`ifdef MOSAIC_CORE_MUTANT_FENCEI_NO_INVALIDATE
  // NEGATIVE CONTROL: FENCE.I completes like a plain fence and does *not*
  // redirect, so the front end keeps the instruction view it delivered before
  // the publishing store. The stale bytes the program patched execute, which is
  // the card's first failure mode.
  assign sys_redir_req_valid = trap_decision || (sys_head && sys_mret_q) ||
                               (sys_head && sys_sret_q);
`else
  assign sys_redir_req_valid = trap_decision || (sys_head && sys_mret_q) ||
                               (sys_head && sys_sret_q) ||
                               (sys_head && sys_fence_i_q) ||
                               (sys_head && sys_sfence_vma_q) ||
                               (sys_head && sys_sinval_vma_q) ||
                               (sys_head && (sys_hfence_vvma_q || sys_hfence_gvma_q));
`endif
  assign sys_redir_act_now   = trap_decision;

  // -------------------------------------------------- the exception payload
  // Recorded when the completion that raised the exception is accepted by the
  // ROB, indexed by the slot it names and tagged with that slot's generation.
  // The system unit's own exception completion takes the port it is offered on,
  // so the payload is selected by the same "who owns port 3" rule the writeback
  // path uses -- there is no second arbitration to disagree with.
  // The LSU is the only producer of an exception completion (the system unit's
  // is empty by construction, above), so the payload is the LSU's -- and it is
  // taken in the cycle the writeback arbiter *accepts* it, not in the cycle the
  // arbiter publishes it. Those are different cycles: the arbiter holds one
  // completion per producer and publishes the lowest pending one, so the bus a
  // later cycle carries a *different* producer's event. Sampling the bus at
  // publish time captured the cause and tval of whatever happened to be offered
  // then, which is exactly the defect this ordering removes.
  logic exc_offer;
  assign exc_offer   = lsu_wb_valid && lsu_wb_ready_int && !port3_taken_sys &&
                       lsu_wb_ev.exc.valid;
  assign exc_cause_win = lsu_wb_ev.exc.cause;
  assign exc_tval_win  = lsu_wb_ev.exc.tval;
  assign exc_capture   = exc_offer;

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int unsigned i = 0; i < CORE_ROB_N; i++) begin
        exc_cause_q[i]   <= {CORE_XLEN{1'b0}};
        exc_tval_q[i]    <= {CORE_XLEN{1'b0}};
        exc_rec_gen_q[i] <= {CORE_RGEN_W{1'b0}};
      end
      sys_valid_q        <= 1'b0;
      sys_index_q        <= {CORE_IDX_W{1'b0}};
      sys_gen_q          <= {CORE_RGEN_W{1'b0}};
      sys_uop_q          <= {CORE_UOP_W{1'b0}};
      sys_csr_addr_q     <= 12'd0;
      sys_csr_op_q       <= mosaic_pkg::CSR_NONE;
      sys_csr_reads_q    <= 1'b0;
      sys_csr_writes_q   <= 1'b0;
      sys_ecall_q        <= 1'b0;
      sys_ebreak_q       <= 1'b0;
      sys_mret_q         <= 1'b0;
      sys_fetch_cause_q  <= mosaic_pkg::EXC_INSN_ACCESS[4:0];
      sys_wfi_q          <= 1'b0;
      sys_fence_q        <= 1'b0;
      sys_fence_i_q      <= 1'b0;
      sys_sfence_vma_q      <= 1'b0;
      sys_sinval_vma_q      <= 1'b0;
      sys_sfence_w_inval_q  <= 1'b0;
      sys_sfence_inval_ir_q <= 1'b0;
      sys_hfence_vvma_q <= 1'b0;
      sys_hfence_gvma_q <= 1'b0;
      sys_sfence_has_va_q   <= 1'b0;
      sys_sfence_has_asid_q <= 1'b0;
      sys_src1_q         <= {CORE_XLEN{1'b0}};
      sys_src2_q         <= 16'd0;
      sys_dst_tag_q      <= {CORE_TAG_W{1'b0}};
      sys_dst_gen_q      <= {CORE_IGEN_W{1'b0}};
      sys_dst_x0_q       <= 1'b1;
      sys_redirect_delay_q <= 1'b0;
      sys_wb_pending_q   <= 1'b0;
      trap_irq_prev      <= 1'b0;
      sys_trap_q         <= 1'b0;
      sys_trap_cause_q   <= {CORE_XLEN{1'b0}};
      sys_trap_htval_q   <= 64'd0;
      sys_trap_htinst_q <= 64'd0;
      sys_exec_ctr       <= 32'd0;
      exc_capture_ctr    <= 32'd0;
      exc_gen_mismatch_ctr <= 32'd0;
      trap_irq_ctr       <= 32'd0;
      sys_redirect_ctr   <= 32'd0;
      pmp_store_deny_ctr <= 32'd0;
    end else begin
      // An undecoded word carries its exception from allocation: cause 2,
      // tval = the ORIGINAL instruction encoding (the fetch unit delivers a
      // compressed word zero-extended, so this is the raw encoded bits the ISA
      // requires for a reserved compressed instruction). The slot's exc bit
      // came from dispatch's allocation exception, so head_exc_trap takes the
      // trap the moment the entry is the oldest instruction -- before any
      // execution, retirement or destination publication -- and the redirect then
      // discards the entry. Consolidated into this always_ff (alongside reset
      // and exc_capture) so exc_cause_q/exc_tval_q/exc_rec_gen_q have a single
      // sequential driver.
      for (int lane = 0; lane < CORE_ALLOC_N; lane++) begin
        if (desc_wr_valid[lane] && dbuf_ctl[lane].illegal) begin
          exc_cause_q[desc_wr_index[lane]]   <= mosaic_pkg::EXC_ILLEGAL_INSN;
          exc_tval_q[desc_wr_index[lane]]    <= CORE_XLEN'(dbuf_bits[lane]);
          exc_rec_gen_q[desc_wr_index[lane]] <= rob_alloc_gen[lane];
        end
      end

      // One completion with an exception payload per cycle, and its slot's
      // generation with it.
      if (exc_capture) begin
        exc_cause_q[lsu_wb_ev.id.rob_index]   <= exc_cause_win;
        exc_tval_q[lsu_wb_ev.id.rob_index]    <= exc_tval_win;
        exc_rec_gen_q[lsu_wb_ev.id.rob_index] <= lsu_wb_ev.id.rob_gen;
      end

      // The staging entry: filled with the inserted macro, freed when that macro
      // retires, and cleared outright by a redirect (whose flush discards
      // everything at and above the head -- which includes the staged macro
      // whenever a redirect is issued).
      if (redirect_valid) begin
        sys_valid_q <= 1'b0;
      end else if (sys_valid_q && rob_retire_ack[0] && sys_head) begin
        sys_valid_q <= 1'b0;
      end else if (disp_sys_valid && sys_ins_ready_int && !disp_sys_is_vec) begin
        sys_valid_q      <= 1'b1;
        // The identity fields are the truncated uop id's own layout --
        // {rob_index, rob_gen, uop_index}, most significant first, exactly as
        // mosaic_uop_pkg defines it and as dispatch packs it.
        sys_index_q      <= disp_sys_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
        sys_gen_q        <= disp_sys_id[CORE_UOP_W +: CORE_RGEN_W];
        sys_uop_q        <= disp_sys_id[CORE_UOP_W-1:0];
        sys_csr_addr_q   <= disp_sys_csr_addr;
        sys_csr_op_q     <= mosaic_pkg::csr_op_e'(disp_sys_csr_op);
        sys_csr_reads_q  <= disp_sys_csr_reads;
        sys_csr_writes_q <= disp_sys_csr_writes;
        sys_ecall_q      <= disp_sys_is_ecall;
        sys_ebreak_q     <= disp_sys_is_ebreak;
        sys_mret_q       <= disp_sys_is_mret;
        sys_sret_q       <= disp_sys_is_sret;
        sys_wfi_q        <= disp_sys_is_wfi;
        sys_fetch_fault_q <= disp_sys_is_fetch_fault;
        sys_fetch_cause_q <= disp_sys_fetch_cause;
        sys_fence_q      <= disp_sys_is_fence;
        sys_fence_i_q    <= disp_sys_is_fence_i;
        sys_sfence_vma_q      <= disp_sys_is_sfence_vma;
        sys_sinval_vma_q      <= disp_sys_is_sinval_vma;
        sys_sfence_w_inval_q  <= disp_sys_is_sfence_w_inval;
        sys_sfence_inval_ir_q <= disp_sys_is_sfence_inval_ir;
        sys_hfence_vvma_q <= disp_sys_is_hfence_vvma;
        sys_hfence_gvma_q <= disp_sys_is_hfence_gvma;
        sys_sfence_has_va_q   <= disp_sys_sfence_has_va;
        sys_sfence_has_asid_q <= disp_sys_sfence_has_asid;
        sys_src1_q       <= disp_sys_src1_val;
        sys_src2_q       <= disp_sys_src2_val[15:0];
        sys_dst_tag_q    <= disp_sys_dst_tag;
        sys_dst_gen_q    <= disp_sys_dst_gen;
        sys_dst_x0_q     <= disp_sys_dst_x0;
      end

      sys_redirect_delay_q <= arb_sys_redirect;
      trap_irq_prev        <= trap_is_irq;
      // The completion in flight: offered once, released when the macro leaves.
      if (redirect_valid || (sys_head && rob_retire_ack[0])) begin
        sys_wb_pending_q <= 1'b0;
      end else if (sys_wb_valid) begin
        sys_wb_pending_q <= 1'b1;
      end
      // The resolved trap is held until the redirect that takes it, and cleared
      // by that redirect like everything else at the head.
      if (redirect_valid) begin
        sys_trap_q <= 1'b0;
      end else if (sys_wb_valid && sys_trap_now) begin
        sys_trap_q       <= 1'b1;
        sys_trap_cause_q <= sys_exc_cause;
        // The staged macro is the ROB head here, so its PC is the faulting
        // address the trap value must carry.
        sys_trap_tval_q  <= sys_fetch_fault_q ? rob_head_pc[0] : {CORE_XLEN{1'b0}};
        // M53: a fetch guest-page fault's GPA rides with the cause; every other
        // system trap (ECALL, EBREAK, an illegal CSR access, an illegal return)
        // writes zero, which is what the ISA requires of htval.
        sys_trap_htval_q <= sys_fetch_fault_q ? fetch_xl_htval_q : 64'd0;
        sys_trap_htinst_q <= sys_fetch_fault_q ? fetch_xl_htinst_q : 64'd0;
      end else if (store_pmp_trap_now) begin
        // D5: the ROB was about to authorise a store whose PMP check refuses
        // it. The authorisation is suppressed this cycle (`ret_req_gated`) and
        // the refusal is latched here so the trap controller takes it next
        // cycle, at the store's own PC, with the access address as tval --
        // exactly the route an excepting system macro takes. The store never
        // retires and the redirect that follows the trap flushes it from the
        // queue before it can reach memory.
        sys_trap_q       <= 1'b1;
        sys_trap_cause_q <= store0_xl_fault_c ? {59'd0, st_cause0_c}
                                              : mosaic_pkg::EXC_STORE_ACCESS;
        sys_trap_tval_q  <= store_pmp_trap_addr_c;
        // M53: a store translation guest-page fault carries its GPA; a PMP
        // refusal is an access fault and carries none.
        sys_trap_htval_q <= store0_xl_fault_c ? st_r0_htval_q : 64'd0;
        sys_trap_htinst_q <= store0_xl_fault_c ? st_r0_htinst_q : 64'd0;
      end else if (fp_fs_trap_now) begin
        // The retiring head is an FP-state instruction (arithmetic, move, load
        // or store) and FP state is Off -- mstatus.FS, and vsstatus.FS too
        // under V=1. The retirement is suppressed this cycle and the
        // illegal-instruction trap is latched here so the trap controller
        // takes it next cycle, at the instruction's own PC, exactly the route
        // an excepting system macro takes. The field is read at this boundary
        // because every older mstatus write has retired here; a speculative
        // read at execute time could see the FS an older `csrw mstatus` had
        // not yet changed, in either direction. Nothing irreversible survives
        // the suppressed retirement: a store is never authorised for drain,
        // the FP destination never commits, and the completion's flags are
        // never merged.
        sys_trap_q       <= 1'b1;
        sys_trap_cause_q <= mosaic_pkg::EXC_ILLEGAL_INSN;
        sys_trap_tval_q  <= {CORE_XLEN{1'b0}};
        sys_trap_htval_q <= 64'd0;
        sys_trap_htinst_q <= 64'd0;
      end

      if (sys_wb_valid)     sys_exec_ctr <= sys_exec_ctr + 32'd1;
      if (exc_capture)      exc_capture_ctr <= exc_capture_ctr + 32'd1;
      if (store0_pmp_deny_c) pmp_store_deny_ctr <= pmp_store_deny_ctr + 32'd1;
      if (head_exc_trap && (exc_gen_match != rob_head_gen[0]))
        exc_gen_mismatch_ctr <= exc_gen_mismatch_ctr + 32'd1;
      if (trap_is_irq && !trap_irq_prev) trap_irq_ctr <= trap_irq_ctr + 32'd1;
      if (arb_sys_redirect) sys_redirect_ctr <= sys_redirect_ctr + 32'd1;
    end
  end

  assign o_sys_exec_ctr        = sys_exec_ctr;
  assign o_exc_capture_ctr     = exc_capture_ctr;
  assign o_exc_gen_mismatch_ctr = exc_gen_mismatch_ctr;
  assign o_trap_irq_ctr        = trap_irq_ctr;
  assign o_sys_redirect_ctr    = sys_redirect_ctr;
  assign o_trap_valid          = trap_decision;
  assign o_trap_is_irq         = trap_is_irq;
  assign o_trap_cause          = trap_cause;
  assign o_trap_tval           = trap_tval;
  assign o_trap_epc            = trap_epc;
  assign o_trap_target         = csr_trap_target;
  assign o_mret_target         = csr_mret_target;
  assign o_priv                = csr_priv;
  assign o_medeleg             = csr_medeleg;
  assign o_mideleg             = csr_mideleg;
  assign o_sret_valid          = csr_sret_commit;
  assign o_sret_target         = csr_sret_target;
  assign o_sstatus             = csr_sstatus;
  assign o_stvec               = csr_stvec;
  assign o_sepc                = csr_sepc;
  assign o_scause              = csr_scause;
  assign o_stval               = csr_stval;
  assign o_sscratch            = csr_sscratch;
  assign o_satp                = csr_satp;
  assign o_v                   = csr_v;
  assign o_vsatp               = csr_vsatp;
  assign o_hgatp               = csr_hgatp;
  assign o_hstatus             = csr_hstatus;
  assign o_vsstatus            = csr_vsstatus;
  assign o_vstvec              = csr_vstvec;
  assign o_vsepc               = csr_vsepc;
  assign o_hedeleg             = csr_hedeleg;
  assign o_hideleg             = csr_hideleg;
  assign o_htval               = csr_htval;
  assign o_csr_sret_ctr        = csr_sret_ctr;
  assign o_csr_trap_s_ctr      = csr_trap_s_ctr;
  assign o_csr_priv_illegal_ctr = csr_priv_illegal_ctr;
  assign o_csr_priv_change_ctr = csr_priv_change_ctr;
  assign o_pmp_query_ctr       = pmp_query_ctr;
  assign o_pmp_deny_ctr        = pmp_deny_ctr;
  assign o_pmp_fetch_deny_ctr  = pmp_fetch_deny_ctr;
  assign o_pmp_locked_ctr      = pmp_locked_ctr;
  assign o_pmp_store_deny_ctr  = pmp_store_deny_ctr;
  assign o_pmp_data_matched    = pmp_data_matched;
  assign o_pmp_data_locked     = pmp_data_locked;
  assign o_pmp_fetch_matched   = pmp_fetch_matched;
  assign o_pmp_fetch_locked    = pmp_fetch_locked;
  assign o_csr_pmp_sel         = csr_pmp_sel;
  assign o_irq_valid           = irq_valid;
  assign o_irq_cause           = irq_cause;
  assign o_irq_ctr             = irq_ctr;
  assign o_wfi_halt            = wfi_halt;
  assign o_spurious_wake_ctr   = spurious_wake_ctr;
  assign o_halt_cycles         = halt_cycles;

  // ==========================================================================
  // 11. Redirect arbitration
  // ==========================================================================
  // Diagnostic-only redirect-arbiter observation outputs this path does not
  // read. They are named exact-width wires (not empty pins) so the build stays
  // free of empty-pin warnings; nothing here adds hardware.
  logic        redir_unused_sys_act;
  logic [31:0] redir_unused_req_ctr, redir_unused_drop_ctr, redir_unused_nothing_ctr;
  logic [CORE_CLUSTERS-1:0]                 redir_mux_valid_c;
  logic [CORE_CLUSTERS-1:0][CORE_XLEN-1:0]  redir_mux_pc_c;
  logic [CORE_CLUSTERS-1:0][CORE_IDX_W-1:0] redir_mux_idx_c;
  logic [CORE_CLUSTERS-1:0][CORE_RGEN_W-1:0] redir_mux_gen_c;
  logic [CORE_CLUSTERS-1:0]                 redir_mux_taken_c;
  always_comb begin
    if (fe_bpu_en_i) begin
      redir_mux_valid_c    = {CORE_CLUSTERS{1'b0}};
      redir_mux_pc_c       = '0;
      redir_mux_idx_c      = '0;
      redir_mux_gen_c      = '0;
      redir_mux_taken_c    = {CORE_CLUSTERS{1'b0}};
      redir_mux_valid_c[0] = fe_head0_mispred_c && !redirect_valid;
      redir_mux_pc_c[0]    = fe_rob_res_target_q[rob_head_index[0]];
      redir_mux_idx_c[0]   = rob_head_index[0];
      redir_mux_gen_c[0]   = rob_head_gen[0];
      redir_mux_taken_c[0] = 1'b1;
    end else begin
      redir_mux_valid_c = redir_req_valid_p;
      redir_mux_pc_c    = redir_req_pc_p;
      redir_mux_idx_c   = redir_req_idx_p;
      redir_mux_gen_c   = redir_req_gen_p;
      redir_mux_taken_c = redir_req_taken_p;
    end
  end
  mosaic_redirect_arb u_redir (
      .clk             (clk),
      .rst             (rst),
      .req_valid       (redir_mux_valid_c),
      .req_pc          (redir_mux_pc_c),
      .req_rob_index   (redir_mux_idx_c),
      .req_rob_gen     (redir_mux_gen_c),
      .req_taken       (redir_mux_taken_c),
      .req_ack         (redir_ack_vec),
      // The trap/MRET request. It is at the ROB head by construction and always
      // redirects; `act_now` is the trap's licence to act on a head that is not
      // retiring (an exception is architecturally final and never retires).
      .sys_req_valid   (sys_redir_req_valid),
      .sys_req_pc      (sys_redir_pc),
      .sys_req_rob_index(rob_head_index[0]),
      .sys_req_rob_gen (rob_head_gen[0]),
      .sys_req_act_now (sys_redir_act_now),
      .o_sys_act       (redir_unused_sys_act),
      .o_sys_redirect  (arb_sys_redirect),
      .head_valid      (rob_head_valid[0]),
      .head_index      (rob_head_index[0]),
      .head_gen        (rob_head_gen[0]),
      .head_occupied   (rob_occupied),
      .head_retire     (rob_retire_ack[0]),
      // Special branches retire at lane zero only.
      .head1_valid     (1'b0),
      .head1_index     ('0),
      .head1_gen       ('0),
      .head1_retire    (1'b0),
      .redirect_valid  (redirect_valid),
      .redirect_pc     (redirect_pc),
      .o_act_valid     (redir_act_valid),
      .o_act_taken     (redir_act_taken),
      .o_req_ctr       (redir_unused_req_ctr),
      .o_act_ctr       (o_redir_act_ctr),
      .o_drop_ctr      (redir_unused_drop_ctr),
      .o_dead_ctr      (o_redir_dead_ctr),
      .o_wait_ctr      (o_redir_wait_ctr),
      .o_nothing_ctr   (redir_unused_nothing_ctr)
  );

  // ==========================================================================
  // 12. Flush and recovery control
  // ==========================================================================
  // The kill a system redirect performs. The negative control removes it at one
  // point, so "the trap killed the younger work" is one named decision and not a
  // property that four separate wires happen to agree about.
`ifdef MOSAIC_CORE_MUTANT_TRAP_NO_FLUSH
  logic sys_redirect_kill;
  assign sys_redirect_kill = 1'b0;
`else
  logic sys_redirect_kill;
  assign sys_redirect_kill = arb_sys_redirect;
`endif

  // The trap's own flush is *not* the registered redirect: a trap must drop the
  // entry at the head in the cycle it is taken. An exceptional entry is
  // architecturally final and must not sit in the buffer for a cycle (the
  // retire event stream would publish it twice), and an interrupted entry must
  // not be able to retire in the cycle after the interrupt was taken. The
  // *redirect* still comes from the arbiter one cycle later, exactly as a
  // branch's does, and drives the front end, the clusters and the queues.
  assign rob_flush_pulse      = redirect_valid | trap_decision;
  assign cluster_flush_pulse  = redirect_valid;

  // The front end's own purge. It is the same redirect, with one distinction
  // given to it by the negative control below: the fetch redirect and the
  // buffer purge are what stop the *front end* from continuing down the
  // interrupted path, while the ROB flush is what stops the young work already
  // in the buffer. A trap that does one and not the other is still a defect, so
  // the two are named separately.
`ifdef MOSAIC_CORE_MUTANT_TRAP_NO_FETCH_REDIRECT
  assign fetch_redir_valid = redirect_valid && !arb_sys_redirect;
`else
  assign fetch_redir_valid = redirect_valid;
`endif
  assign dbuf_purge = fetch_redir_valid;

  // "Every cluster's IQ has finished purging the flushed generation." The
  // recovery barrier lifts only when no cluster still holds a stale entry, so
  // the condition is a fold over the elaborated clusters, not a pair.
  logic cluster_settled;
  always_comb begin
    cluster_settled = 1'b1;
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++)
      cluster_settled = cluster_settled && !c_flush_busy[c];
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      recovering <= 1'b0;
    end else if (trap_decision ||
                 (redirect_valid &&
                  !(fe_fast_fetch_en_i && fe_bpu_en_i && !arb_sys_redirect && cluster_settled))) begin
      // Traps, system redirects, and legacy mode hold the front end while
      // draining; fast speculative BPU branch recovery flushes in-cycle with 0
      // extra recovery bubbles once clusters settle.
      recovering <= 1'b1;
    end else if (recovering && cluster_settled) begin
      recovering <= 1'b0;
    end
  end

  // ------------------------------------------------------- the rename recovery
  // A redirect retires the branch, and `mosaic_retire` publishes its commit in
  // that same cycle, so the cycle after a redirect the branch's mapping is in
  // the committed map. Under the barrier nothing younger than the branch ever
  // allocated, so speculative == committed holds there -- and that is the only
  // cycle in which a checkpoint `mosaic_rename` will accept a squash to
  // (`ckpt_at_boundary` is sampled from `ckpt_committed` at the checkpoint, once,
  // and held). So:
  //
  //   * the checkpoint is taken on the redirect pulse;
  //   * the squash follows one cycle later, so the commit that funded the
  //     checkpoint cannot land in the same cycle as the restore that reads the
  //     committed map.
  //
  // `MOSAIC_CORE_MUTANT_EARLY_CKPT` takes the checkpoint one cycle earlier, in
  // the act cycle -- before the branch's own commit has landed -- which is
  // exactly the off-boundary checkpoint rename refuses. See the negative-control
  // note at the site.
`ifdef MOSAIC_CORE_MUTANT_EARLY_CKPT
  // NEGATIVE CONTROL: the checkpoint is taken in the cycle the arbiter acts,
  // before the redirecting branch's commit has been applied to the committed
  // map. `spec == cmt` does not hold there for a link-writing JAL/JALR, so
  // rename refuses the squash with `squash_not_committed` -- the defect is a
  // checkpoint taken off the boundary, and the case's recovery counters catch
  // it. CASE=core.corpus_branch must fail on it.
  assign ren_ckpt_valid = redir_act_valid;
  assign ren_squash     = redirect_valid;
`else
  // A *trap* or MRET redirect is not a branch redirect and must not take a
  // branch checkpoint: its boundary is not a committed one (the trapping
  // instruction never committed, and younger work is in the machine), so the
  // checkpoint would be refused and the speculative map left corrupt. It uses
  // the CSR/trap path's full restore instead -- spec := cmt and free := ~cmt --
  // in the same cycle as the flush, which is exactly "everything at and above
  // the head is gone".
  assign ren_ckpt_valid    = fe_bpu_en_i ? 1'b0 : (redirect_valid && !arb_sys_redirect);
  assign ren_squash        = fe_bpu_en_i ? 1'b0 : (redirect_delay_q && !sys_redirect_delay_q);
  assign ren_flush_restore = sys_redirect_kill | trap_decision | (fe_bpu_en_i && redirect_valid);
`endif

  always_ff @(posedge clk) begin
    if (rst) begin
      redirect_delay_q <= 1'b0;
    end else begin
      redirect_delay_q <= redirect_valid;
    end
  end

  // ------------------------------------------------------- the branch barrier
  // Set when a branch is allocated, released when the arbiter has accounted for
  // it (not taken: no flush at all) or when its redirect has been applied.
  assign alloc_is_branch_macro = dbuf_ctl[0].is_branch || dbuf_ctl[0].is_jal ||
                                 dbuf_ctl[0].is_jalr;

  always_ff @(posedge clk) begin
    if (rst || fe_bpu_en_i) begin
      br_inflight <= 1'b0;
    end else if (redirect_valid) begin
      br_inflight <= 1'b0;
    end else if (redir_act_valid && !redir_act_taken) begin
      br_inflight <= 1'b0;
`ifdef MOSAIC_CORE_MUTANT_EARLY_BARRIER_RELEASE
      // NEGATIVE CONTROL: the barrier is released when the branch *resolves*,
      // not when the arbiter has acted on the resolution. Younger work then
      // reaches the clusters while the redirect is still waiting for the branch
      // to become the retiring head, and the recovery's precondition -- the
      // speculative map equals the committed map at the checkpoint -- no longer
      // holds, so rename refuses the squash and the case's recovery counters
      // catch it. It is the control for the barrier being load-bearing rather
      // than decorative; see results/reports/I-023-branches.md.
    end else if (cluster_redirect_pending) begin
      br_inflight <= 1'b0;
`endif
    end else if (dbuf_valid[0] && alloc_is_branch_macro && !recovering &&
                 (ren_alloc_accepted[0] != 1'b0) &&
                 (rob_free_rob != {CORE_OCC_W{1'b0}})) begin
      br_inflight <= 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    if (rst || redirect_valid || (sys_valid_q && sys_wfi_q && rob_retire_ack[0] && sys_head)) begin
      wfi_inflight_q <= 1'b0;
    end else if (desc_wr_valid[0] && dbuf_ctl[0].is_wfi) begin
      wfi_inflight_q <= 1'b1;
    end
  end

  // "Some cluster's branch resolution is still requesting." Used by the
  // negative control above; a fold over the elaborated clusters.
  logic cluster_redirect_pending;
  always_comb begin
    cluster_redirect_pending = 1'b0;
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++)
      cluster_redirect_pending = cluster_redirect_pending || c_redir_valid[c];
  end

  // ==========================================================================
  // 13. Retire
  // ==========================================================================

  // ==========================================================================
  // 13a. The retire event's payload bus
  // ==========================================================================
  // The frozen architectural event (config/contracts/event_v1.json) is one
  // record per instruction, and two of its groups are owned by state the retire
  // unit does not hold: a store's address, data and size (the store queue holds
  // them until it authorises the store, which is exactly the cycle the
  // instruction retires) and a CSR write's address and value (the CSR file
  // holds them, and applies the write at the completion edge -- one cycle
  // before the retirement that makes it architectural).
  //
  // Both are built here as *per-lane presentations*, and every field of a
  // lane's group is zero unless that lane is the instruction that owns it. That
  // is what makes the schema's validity rules hold by construction: a load
  // retirement carries no store payload, an ordinary retirement carries no CSR
  // payload, and a trap carries neither -- the retire unit gates every payload
  // field on the lane having retired, and a trap is not a retirement
  // (mosaic_retire.sv).
  //
  // Neither source is a second copy of a rule. The address is `base + imm`, the
  // sum the memory endpoint's single adder forms, read from the same entry the
  // store queue authorises, so the event cannot describe a different store from
  // the one that reached memory. The CSR value is the CSR file's own read-back
  // in the retirement cycle, so it is the value the register actually holds --
  // WARL canonicalisation included -- and not a re-derivation of the write
  // operation here.
  logic sq_commit_ok [0:CORE_RET_N-1];
  logic [CORE_SIZE_W-1:0] sq_pay0_size_ev;
  logic pay_store_we_vec [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0] pay_store_addr_vec [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0] pay_store_data_vec [0:CORE_RET_N-1];
  logic [CORE_SIZE_W-1:0] pay_store_size_vec [0:CORE_RET_N-1];

  // Only the special head authorises a store; its own SQ watermark payload is
  // also the input to translation/PMP preflight before retirement is allowed.
`ifdef MOSAIC_CORE_MUTANT_NO_STORE_PAYLOAD
  assign sq_pay0_valid = 1'b0;
`else
  assign sq_pay0_valid = sq_commit_valid[0] && sq_commit_ok[0] && sq_pay0_ready;
`endif
  always_comb begin
    sq_pay0_ready = 1'b0;
    sq_pay0_addr = '0;
    sq_pay0_data = '0;
    sq_pay0_size = '0;
    for (int i = 0; i < CORE_SQ_N; i++) begin
      if (CORE_MEM_CNT_W'(i) == sq_auth_cnt) begin
        sq_pay0_ready = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_ADDR_VALID] &&
                        sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_DATA_VALID];
        sq_pay0_addr = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_BASE +: CORE_XLEN] +
                       sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_IMM +: CORE_XLEN];
        sq_pay0_data = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_DATA +: CORE_XLEN];
        sq_pay0_size = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_SIZE +: CORE_SIZE_W];
      end
    end
  end
`ifdef MOSAIC_CORE_MUTANT_STORE_SIZE_WRONG
  assign sq_pay0_size_ev = CORE_SIZE_W'(mosaic_pkg::SZ_WORD);
`else
  assign sq_pay0_size_ev = sq_pay0_size;
`endif

  logic retire_csr_write;
  logic pay_csr_we_vec [0:CORE_RET_N-1];
  logic [CORE_CSR_W-1:0] pay_csr_addr_vec [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0] pay_csr_value_vec [0:CORE_RET_N-1];
  assign retire_csr_write = sys_valid_q && sys_head && rob_retire_ack[0] && sys_csr_writes_q;

  always_comb begin
    for (int lane = 0; lane < CORE_RET_N; lane++) begin
      pay_store_we_vec[lane] = 1'b0;
      pay_store_addr_vec[lane] = '0;
      pay_store_data_vec[lane] = '0;
      pay_store_size_vec[lane] = '0;
      pay_csr_we_vec[lane] = 1'b0;
      pay_csr_addr_vec[lane] = '0;
      pay_csr_value_vec[lane] = '0;
    end
    if (sq_pay0_valid) begin
      pay_store_we_vec[0] = 1'b1;
      pay_store_addr_vec[0] = sq_pay0_addr;
      pay_store_data_vec[0] = sq_pay0_data;
      pay_store_size_vec[0] = sq_pay0_size_ev;
    end
`ifndef MOSAIC_CORE_MUTANT_NO_CSR_PAYLOAD
    if (retire_csr_write) begin
      pay_csr_we_vec[0] = 1'b1;
      pay_csr_addr_vec[0] = sys_csr_addr_q;
`ifdef MOSAIC_CORE_MUTANT_CSR_EVENT_GENERIC_VIEW
      pay_csr_value_vec[0] = csr_rdata;
`else
      // The selected architectural view includes the vector CSR bank.
      pay_csr_value_vec[0] = csr_rdata_final;
`endif
    end
`endif
  end

  // --------------------------------------------------- the system-trap event
  // The trap the *system unit* resolves at the head never appears on the
  // buffer's exception bit: the macro completes normally, the core latches the
  // trap, and the redirect arbiter takes it. It is a trap of a real instruction
  // all the same, so the event stream is told about it, in the cycle it is
  // taken, with the cause and tval the trap entry publishes. The PC the record
  // carries is the head's own -- which is the trap's epc for a synchronous
  // trap, exactly as the schema's trap_epc rule states.
  logic                            retire_sys_trap;
  assign retire_sys_trap = sys_trap_take && !head_exc_trap && !irq_valid;


  // Commit every acknowledged lane in program order using the destination's
  // physical generation, never the independent ROB allocation generation.
  for (genvar lane = 0; lane < CORE_RET_N; lane++) begin : g_retire_identity
    assign ren_commit_valid[lane] = ret_commit_valid[lane];
    assign ren_commit_rd[lane] = ret_commit_rd[lane];
    assign ren_commit_tag[lane] = ret_commit_tag[lane];
    assign ren_commit_is_fp[lane] = ret_commit_is_fp[lane];
`ifdef MOSAIC_CORE_MUTANT_ROB_GEN_COMMIT
    assign ren_commit_gen[lane] = rob_head_gen[lane];
`else
    assign ren_commit_gen[lane] = desc_gen[lane][CORE_IGEN_W-1:0];
`endif
    assign retire_rob_id[lane] = {rob_head_gen[lane], rob_head_tag[lane]};
    assign retire_pay_is_fp[lane] = fp_dst_mem[rob_head_index[lane]];
    assign retire_clr_valid[lane] = rob_retire_ack[lane];
    assign retire_clr_index[lane] = rob_head_index[lane];
    assign fp_merge_valid[lane] = rob_retire_ack[lane] && fp_flag_v_mem[rob_head_index[lane]] &&
                                 (fp_flag_gen_mem[rob_head_index[lane]] == rob_head_gen[lane]);
  end

  always_comb begin
    retire_count = '0;
    fp_merge_flags = 5'd0;
    fp_fs_dirty = 1'b0;
    for (int lane = 0; lane < CORE_RET_N; lane++) begin
      retire_count = retire_count + $clog2(CORE_RET_N+1)'(rob_retire_ack[lane]);
      if (fp_merge_valid[lane]) fp_merge_flags = fp_merge_flags | fp_flag_mem[rob_head_index[lane]];
      if (rob_retire_ack[lane] && fp_state_wr_mem[rob_head_index[lane]]) fp_fs_dirty = 1'b1;
    end
  end
`ifdef MOSAIC_CORE_MUTANT_FFLAGS_EARLY
  // MUTANT (control for CASE=fp.precise_flags_and_boxing): the operation's flags
  // are written into the architectural fcsr when the FP unit signals done,
  // instead of when the operation retires. This is the card's fail mode: an
  // operation that is executed and then squashed has already leaked its flags,
  // so a trap or a redirect no longer makes `fflags` precise.
  assign fp_fflags_or = (fp_wb_valid && fp_wb_ready) ? fp_wb_fflags : 5'd0;
`else
  // The vector FP lane's own commit also merges here. `vec_fp_commit` is
  // asserted only at the macro's retirement (its `commit_valid_i`) and for one
  // cycle, so a squashed or redirected vector FP macro contributes nothing --
  // the same precise-flag rule the scalar merge above states. Gating on the
  // pulse (not the held flag value) matters: without it, a software `csrw
  // fflags, 0` after a vector FP macro would be re-ORed on every cycle.
  assign vec_fp_merge_flags = vec_fp_commit ? vec_fp_commit_flags : 5'd0;
`ifdef MOSAIC_CORE_MUTANT_VEC_FP_FLAGS_DROP
  // NEGATIVE CONTROL: the vector FP lane's committed flags are dropped, so a
  // vector FP macro executes and writes its result but never contributes to the
  // architectural `fflags`. CASE=rvv.fp_core's fp-flags phase names the check
  // it breaks.
  assign fp_fflags_or = fp_merge_flags;
`else
  assign fp_fflags_or = fp_merge_flags | vec_fp_merge_flags;
`endif
`endif

  // Special macros use the precise single-head service. Ordinary completed
  // scalar heads retire as one prefix; a special younger head stays for its
  // own translation/PMP/system/vector/redirect preflight next cycle.
  if (CORE_RET_N > 1) begin : g_wide_retire_boundary
    logic head_pending_taken, head_sys_redirect_pending, irq_imminent;
    // The ROB head's transfer has resolved in some cluster's queue: any
    // cluster's taken request naming the head's slot and generation holds the
    // wide-retire prefix, whatever the configured cluster count.
    always_comb begin
      head_pending_taken = 1'b0;
      if (fe_bpu_en_i) begin
        if (fe_head0_is_ctrl_c && (!fe_head0_res_ready_c || fe_head0_mispred_c)) begin
          head_pending_taken = 1'b1;
        end
      end else begin
        for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
          head_pending_taken = head_pending_taken ||
              (c_redir_valid[c] && c_redir_taken[c] &&
               (c_redir_idx[c] == rob_head_index[0]) &&
               (c_redir_gen[c] == rob_head_gen[0]));
        end
      end
    end
    assign head_sys_redirect_pending = sys_head &&
        (sys_mret_q || sys_sret_q || sys_fence_i_q || sys_sfence_vma_q ||
         sys_sinval_vma_q || sys_hfence_vvma_q || sys_hfence_gvma_q);
    // Special heads already retire alone. Only an imminent interrupt from an
    // ordinary retirement (for example counter overflow) needs this extra gate.
`ifdef MOSAIC_CORE_MUTANT_IRQ_IMMINENT_IGNORED
    assign irq_imminent = 1'b0;
`else
    assign irq_imminent = csr_irq_imminent;
`endif
    for (genvar lane = 1; lane < CORE_RET_N; lane++) begin : g_lane
      logic lane_prev_pair_ok_c;
      logic lane_self_ok_c;
      if (lane == 1) begin : g_lane0_pair
        logic lane0_ctrl_pair_ok_c;
        logic lane0_store_pair_ok_c;
        logic lane1_ctrl_pair_ok_c;
        assign lane0_ctrl_pair_ok_c = fe_fast_fetch_en_i && fe_bpu_en_i &&
            fe_head0_is_ctrl_c && fe_head0_res_ready_c && !fe_head0_mispred_c &&
            !desc_is_store[0] && !sys_head && !vec_valid_q;
        assign lane0_store_pair_ok_c = fe_fast_fetch_en_i &&
            desc_is_store[0] && !h_guest_mem[rob_head_index[0]] &&
            !sq_pay0_size[2] && sq_pay0_ready &&
            !st_lane0_blocks_c && !store0_pmp_deny_c && !store0_xl_fault_c &&
            !sys_head && !vec_valid_q;
        assign lane1_ctrl_pair_ok_c = fe_fast_fetch_en_i && fe_bpu_en_i &&
            !fe_head0_is_ctrl_c &&
            fe_head1_is_ctrl_c && fe_head1_res_ready_c && !fe_head1_mispred_c &&
            !desc_is_store[1] && !rob_head_exc[1] && !sys_head && !vec_valid_q;
        assign lane_prev_pair_ok_c = !desc_special[0] ||
            lane0_ctrl_pair_ok_c || lane0_store_pair_ok_c;
        assign lane_self_ok_c = !desc_special[1] || lane1_ctrl_pair_ok_c;
      end else begin : g_lane_n_pair
        assign lane_prev_pair_ok_c = !desc_special[lane-1];
        assign lane_self_ok_c      = !desc_special[lane];
      end
      assign ret_req_gated[lane] = ret_req[lane] && ret_req_gated[lane-1] &&
                                  lane_self_ok_c &&
                                  lane_prev_pair_ok_c &&
                                  !(fp_state_off_c && fp_state_dep_mem[rob_head_index[lane]]) &&
                                  !head_pending_taken && !head_sys_redirect_pending &&
                                  !irq_imminent &&
                                  !trap_decision;
    end
  end

  // Diagnostic-only retire-unit observation outputs this path does not read:
  // the trap report, the CSR readback and the retire/counter surface. Named
  // exact-width wires (not empty pins) keep the build free of empty-pin
  // warnings without adding hardware; widths mirror mosaic_retire's own
  // geometry (RET_WIDTH/RET_XLEN/RET_GEN_W/RET_CNT_W from the generated
  // configuration package).
  logic                   retire_unused_trap_flush, retire_unused_trap_valid;
  logic [CORE_XLEN-1:0]   retire_unused_trap_pc, retire_unused_trap_cause,
                          retire_unused_trap_tval, retire_unused_csr_rd_data,
                          retire_unused_retire_seq, retire_unused_minstret,
                          retire_unused_mcycle, retire_unused_mscratch;
  logic [CORE_IGEN_W-1:0] retire_unused_commit_gen [0:CORE_RET_N-1];
  logic                   retire_unused_csr_rd_unsupported,
                          retire_unused_x0_retired, retire_unused_order_fault;
  logic [CORE_RET_N-1:0]  retire_unused_exc_queued, retire_unused_pay_missing,
                          retire_unused_csr_unsupported;
  logic [$clog2(CORE_RET_N+1)-1:0] retire_unused_event_count;
  logic [CORE_XLEN-1:0] retire_pay_value_eff [0:CORE_RET_N-1];
  for (genvar l = 0; l < CORE_RET_N; l++) begin : g_ret_val_mask
    assign retire_pay_value_eff[l] = desc_reg_we[l] ? retire_pay_value[l] : {CORE_XLEN{1'b0}};
  end
  mosaic_retire u_retire (
      .clk            (clk),
      .rst            (rst),
      .rob_valid       (rob_head_valid),
      .rob_ready       (rob_head_ready),
      .rob_exc         (rob_head_exc),
      .rob_ack         (rob_retire_ack),
      .rob_id          (retire_rob_id),
      .rob_pc          (rob_head_pc),
      .rob_len         (desc_len),
      .rob_insn        (desc_insn),
      .pay_valid       (rob_head_valid),
      .pay_reg_we      (desc_reg_we),
      .pay_is_fp       (retire_pay_is_fp),
      .pay_rd          (desc_rd),
      .pay_value      (retire_pay_value_eff),
      .pay_csr_we     (pay_csr_we_vec),
      .pay_csr_addr   (pay_csr_addr_vec),
      .pay_csr_value  (pay_csr_value_vec),
      .pay_is_store   (pay_store_we_vec),
      .pay_store_addr (pay_store_addr_vec),
      .pay_store_data (pay_store_data_vec),
      .pay_store_size (pay_store_size_vec),
      .pay_exc_cause  (pay_exc_cause_vec),
      .pay_exc_tval   (pay_exc_tval_vec),
      .sys_trap_valid (retire_sys_trap),
      .sys_trap_cause (trap_cause),
      .sys_trap_tval  (trap_tval),
      .flush_valid    (rob_flush_pulse),
      .retire_req     (ret_req),
      .trap_flush     (retire_unused_trap_flush),
      .ev_valid       (ev_valid),
      .ev_trap        (ev_trap),
      .ev_seq         (ev_seq),
      .ev_pc          (ev_pc),
      .ev_len         (ev_len),
      .ev_insn        (ev_insn),
      .ev_id          (ev_id),
      .ev_reg_we      (ev_reg_we),
      .ev_rd          (ev_rd),
      .ev_value       (ev_value),
      .ev_csr_we      (ev_csr_we),
      .ev_csr_addr    (ev_csr_addr),
      .ev_csr_value   (ev_csr_value),
      .ev_store       (ev_store),
      .ev_store_addr  (ev_store_addr),
      .ev_store_data  (ev_store_data),
      .ev_store_size  (ev_store_size),
      .ev_trap_cause  (ev_trap_cause),
      .ev_trap_tval   (ev_trap_tval),
      .trap_valid     (retire_unused_trap_valid),
      .trap_pc        (retire_unused_trap_pc),
      .trap_cause     (retire_unused_trap_cause),
      .trap_tval      (retire_unused_trap_tval),
      .commit_valid   (ret_commit_valid),
      .commit_is_fp   (ret_commit_is_fp),
      .commit_rd      (ret_commit_rd),
      .commit_tag     (ret_commit_tag),
      // The retire module's own commit generation is derived from `rob_id` and
      // is the ROB entry generation; the committed map is keyed on the tag
      // generation, which comes from the descriptor store above. Left
      // unconnected deliberately, with the reason here rather than silently
      // rewired.
      .commit_gen     (retire_unused_commit_gen),
      .csr_rd_valid   (1'b0),
      .csr_rd_addr    ({CORE_CSR_W{1'b0}}),
      .csr_rd_data    (retire_unused_csr_rd_data),
      .csr_rd_unsupported (retire_unused_csr_rd_unsupported),
      .o_retire_seq   (retire_unused_retire_seq),
      .o_minstret     (retire_unused_minstret),
      .o_mcycle       (retire_unused_mcycle),
      .o_exc_queued   (retire_unused_exc_queued),
      .o_mscratch     (retire_unused_mscratch),
      .o_event_count  (retire_unused_event_count),
      .o_x0_retired   (retire_unused_x0_retired),
      .o_pay_missing  (retire_unused_pay_missing),
      .o_csr_unsupported (retire_unused_csr_unsupported),
      .o_order_fault  (retire_unused_order_fault)
  );

  // ==========================================================================
  // 14. The memory path (I-033..I-038) at the integration boundary
  // ==========================================================================
  //
  //     dispatch --- allocate ---> load queue ---+
  //                   |                          +--> mosaic_lsu_endpoint --> dmem
  //                   +- allocate ---> store queue+
  //                                        ^
  //     ROB retire -- commit(1,2) ----------+   (authorisation)
  //     redirect ---- squash_all -----------+   (both queues)
  //
  // A load is allocated into the load queue when its base operand is readable; a
  // store is allocated into the store queue when its base *and* payload are, and
  // the store's ROB completion is offered in that same cycle, because a store's
  // work is done the moment its address and data are known -- what remains is an
  // authorisation, not an execution.
  //
  // Both queues share the endpoint's single upstream port. The store drain has
  // priority: it is the side-effecting path and its entries cannot be released
  // any other way (a load that waits costs a cycle, a store that waits costs
  // capacity, and capacity is what the front end stalls on). Neither can starve
  // the other: a store is only ever offered after it has retired, and a load in
  // front of it in the endpoint's queue is served as soon as the drain in
  // progress completes.
  //
  // The endpoint owns the fault boundary and computes `base + imm` once, in one
  // adder, so the strobes, the misalignment test and the reported `tval` cannot
  // disagree about which bytes the access owns.
  //
  // The two queues' offers are muxed here -- the store drain has priority, as
  // above -- and the mux feeds the device serializer below, which is the last
  // point before the endpoint.
  // ===========================================================================
  // 14-pre. Sv39 address translation (I-045)
  // ===========================================================================
  // The translation engine (`mosaic_ptw`) sits here, between the queues and the
  // endpoint, and it is owned in two places because the ISA gives a load and a
  // store different points at which their translation must be resolved:
  //
  //   * a **load** (and an LR/AMO/SC, which the load queue issues) is translated
  //     in the stage below, as it is offered. A translation fault is handed back
  //     to the load queue as an ordinary fault response and the access never
  //     reaches the endpoint -- "a PTE error is not an ordinary cache miss" made
  //     structural.
  //   * a **store** is translated at the commit boundary. A store may reach
  //     memory only after it retires, so a page fault discovered at its drain
  //     would be reported after the instruction had already committed; instead
  //     the store's translation is resolved *before* its retirement, its
  //     physical address is recorded, and a fault suppresses the retirement and
  //     takes the trap at the store's own PC, exactly as the PMP commit check
  //     does. The recorded address is what the drain then writes to.
  //
  // Both share the one serial walker and the one physical `dmem` port. The
  // walker is a plain master of that port: an arbiter gives it the port ahead of
  // the endpoint, and only one of the two can have a transaction outstanding at
  // a time (the endpoint is in a translation stage while the walker reads PTEs,
  // and the walker is idle for the endpoint's data beat).
  //
  // The `satp`-visibility rule (the brief's question, answered without
  // SFENCE.VMA, which is I-046): a translation is performed once, at the access's
  // own point in program order, and the resulting physical address is what the
  // access uses. A later `satp` write therefore cannot retroactively change an
  // access that already executed -- the store address FIFO below is the record
  // that makes this true even for a store whose drain follows the write. A walk
  // in flight when a redirect arrives is cancelled (`lq_flush`), so a stale walk
  // cannot produce a translation for an instruction that was squashed.

  // Which register's paging mode requires the translation depends on V
  // (src/hypervisor.tex "Two-Stage Address Translation", L2466-L2474): "Although
  // there is no option to disable two-stage address translation when V=1, either
  // stage of translation can be effectively disabled by zeroing the
  // corresponding vsatp or hgatp register." So at V=1 the HS-level satp is
  // irrelevant and either non-Bare stage makes the access translated; at V=0 the
  // rule is the one it always was.
  assign csr_xl_paged_c = data_v_xl
                          ? ((csr_vsatp[63:60] != 4'd0) || (csr_hgatp[63:60] != 4'd0))
                          : (csr_satp[63:60] != 4'd0);
  assign xlate_active_c = (eff_priv_c != mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                          csr_xl_paged_c;
  assign fetch_xlate_active_c = (csr_priv != mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                                (csr_v_xl
                                  ? ((csr_vsatp[63:60] != 0) || (csr_hgatp[63:60] != 0))
                                  : csr_satp[63:60] != 0);
  assign h_load_c = lq_req_valid && h_guest_mem[lq_req.id.rob_index];
  assign h_store_c = rob_head_valid[0] && desc_is_store[0] &&
                      h_guest_mem[rob_head_index[0]];
  assign h_context_paged_c = (h_guest_vs_active && csr_vsatp[63:60] != 0) ||
                             csr_hgatp[63:60] != 0;
  always_comb begin
    cbo_env_verdict_c = (sq_pay0_size == 4) ? h_cbo_inval_verdict
                       : (sq_pay0_size == 7) ? h_cbo_zero_verdict : h_cbo_cf_verdict;
    if (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U && sq_pay0_size[2] &&
        ((sq_pay0_size == 4 && csr_senvcfg[5:4] == 0) ||
         ((sq_pay0_size == 5 || sq_pay0_size == 6) && !csr_senvcfg[6]) ||
         (sq_pay0_size == 7 && !csr_senvcfg[7])))
      cbo_env_verdict_c = csr_v && cbo_env_verdict_c != 1 ? 2'd2 : 2'd1;
    store_env_verdict_c = h_store_c ? h_vm_verdict
                         : (sq_pay0_size[2] ? cbo_env_verdict_c : 2'd0);
  end

  // -------------------------------------------------- the translation cache
  // I-046 replaces the bare walker with the TLB that wraps it. The request and
  // response interface is the walker's own, plus the ASID for the tag; the PTE
  // port is the walker's unchanged. The fence inputs come from the staged
  // SFENCE.VMA macro, the satp pulse from the committed CSR write, and the
  // counters let a case see a hit without inferring it from a cycle count.
  // Diagnostic-only TLB observation outputs the data side does not read: the
  // fault detail copies (the data path consumes fault/cause/tval through the
  // handshake ports above) and the counter surface. Named exact-width wires
  // (not empty pins) keep the build free of empty-pin warnings without adding
  // hardware. Widths mirror mosaic_tlb's port declarations.
  logic [63:0] tlb_unused_tval, tlb_unused_hit_pa;
  logic [3:0]  tlb_unused_perms;
  logic [2:0]  tlb_unused_attr;
  logic        tlb_unused_bare, tlb_unused_busy, tlb_unused_hit;
  logic [1:0]  tlb_unused_hit_pbmt;
  logic [31:0] tlb_unused_perm_fault_ctr, tlb_unused_evict_ctr,
               tlb_unused_cancel_ctr, tlb_unused_leaf_ctr, tlb_unused_fault_ctr,
               tlb_unused_ad_fault_ctr, tlb_unused_walk_cancel_ctr;
  mosaic_tlb u_tlb (
      .clk             (clk),
      .rst             (rst),
      .xl_req_valid_i  (ptw_xl_req_valid),
      .xl_req_ready_o  (ptw_xl_req_ready),
      .xl_va_i         (ptw_xl_va),
      .xl_kind_i       (ptw_xl_kind),
      .xl_perm_kind_i  (st_req_valid ? 2'd1 : (lq_exec_q ? 2'd2 : ptw_xl_kind)),
      .xl_priv_i       (ptw_xl_priv),
      .xl_satp_mode_i  (ptw_xl_mode),
      .xl_satp_ppn_i   (ptw_xl_ppn),
      .xl_satp_asid_i  (csr_satp[59:44]),
      // M53: the two-stage context. `ptw_xl_*` carries the V, vsatp, hgatp and
      // vsstatus fields of whichever access owns the walk (a store at commit or
      // the held load), exactly as the satp fields above already do.
      .xl_v_i          (ptw_xl_v),
      .xl_vsatp_mode_i (ptw_xl_vs_mode),
      .xl_vsatp_ppn_i  (ptw_xl_vs_ppn),
      .xl_hgatp_mode_i (ptw_xl_hg_mode),
      .xl_hgatp_ppn_i  (ptw_xl_hg_ppn),
      .xl_vs_sum_i     (ptw_xl_vs_sum),
      .xl_vs_mxr_i     (ptw_xl_vs_mxr),
      .xl_sum_i        (ptw_xl_sum),
      .xl_mxr_i        (ptw_xl_mxr),
      .xl_pbmte_i      (st_req_valid ? h_pbmte_s : lq_pbmte_q),
      .xl_vs_pbmte_i   (st_req_valid ? h_pbmte_vs : lq_vs_pbmte_q),
      .xl_cancel_i     (ptw_xl_cancel),
      .xl_rsp_valid_o  (ptw_xl_rsp_valid),
      .xl_rsp_ready_i  (ptw_xl_rsp_ready),
      .xl_pa_o         (ptw_xl_pa),
      .xl_fault_o      (ptw_xl_fault),
      .xl_cause_o      (ptw_xl_cause),
      .xl_tval_o       (tlb_unused_tval),
      .xl_perms_o      (tlb_unused_perms),
      .xl_attr_o       (tlb_unused_attr),
      .xl_pbmt_o       (ptw_xl_pbmt),
      .xl_bare_o       (tlb_unused_bare),
      // The guest-page-fault metadata: a V=1 failure of either stage raises
      // `xl_guest_o` (with the page-fault class still in `xl_cause_o`), and
      // `xl_htval_o` carries the faulting GPA >> 2 -- the data access's GPA for a
      // G-stage fault, the implicit VS-level PTE's GPA for an implicit access,
      // and zero when the ISA permits it (a VS-stage fault, whose GPA is
      // unknown). Both are consumed by the trap path below.
      .xl_guest_o      (ptw_xl_guest),
      .xl_htval_o      (ptw_xl_htval),
      .xl_htinst_o     (ptw_xl_htinst),
      .sfence_valid_i  (tlb_sfence_valid),
      .sfence_va_i     (tlb_sfence_va),
      .sfence_has_va_i (sys_sfence_has_va_q && !sys_hfence_vvma_q && !sys_hfence_gvma_q),
      .sfence_asid_i   (tlb_sfence_asid),
      .sfence_has_asid_i(sys_sfence_has_asid_q && !sys_hfence_vvma_q && !sys_hfence_gvma_q),
      .satp_write_i    (tlb_satp_write),
      .pte_req_valid_o (ptw_mem_req_valid),
      .pte_req_ready_i (ptw_mem_req_ready),
      .pte_req_we_o    (ptw_mem_we),
      .pte_req_addr_o  (ptw_mem_addr),
      .pte_req_wdata_o (ptw_mem_wdata),
      .pte_req_wstrb_o (ptw_mem_wstrb),
      .pte_rsp_valid_i (ptw_mem_rsp_valid),
      .pte_rsp_ready_o (ptw_mem_rsp_ready),
      .pte_rsp_rdata_i (ptw_mem_rdata),
      .pte_rsp_fault_i (ptw_mem_fault),
      .o_busy          (tlb_unused_busy),
      // The data path consumes the PBMT of a translation through the
      // request/response handshake (`xl_pbmt_o`, above) rather than through the
      // combinational probe: the data side always pays the request handshake, so
      // the probe's copy is not needed here and is named empty deliberately. The
      // instruction TLB *does* use it (the fetch side consults the probe without
      // a handshake), and connects it below.
      .o_hit           (tlb_unused_hit),
      .o_hit_pa        (tlb_unused_hit_pa),
      .o_hit_pbmt      (tlb_unused_hit_pbmt),
      .o_hit_ctr       (o_tlb_hit_ctr),
      .o_miss_ctr      (o_tlb_miss_ctr),
      .o_perm_fault_ctr(tlb_unused_perm_fault_ctr),
      .o_install_ctr   (o_tlb_install_ctr),
      .o_evict_ctr     (tlb_unused_evict_ctr),
      .o_stale_ctr     (o_tlb_stale_ctr),
      .o_sfence_ctr    (o_tlb_sfence_ctr),
      .o_satp_flush_ctr(o_tlb_satp_flush_ctr),
      .o_cancel_ctr    (tlb_unused_cancel_ctr),
      .o_gen           (o_tlb_gen),
      .o_walk_ctr      (o_tlb_walk_ctr),
      .o_leaf_ctr      (tlb_unused_leaf_ctr),
      .o_fault_ctr     (tlb_unused_fault_ctr),
      .o_ad_fault_ctr  (tlb_unused_ad_fault_ctr),
      .o_walk_cancel_ctr(tlb_unused_walk_cancel_ctr),
      .probe_valid_i   (uc_tlb_probe_valid),
      .probe_va_i      (uc_tlb_probe_va),
      .probe_priv_i    (((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                         (o_csr_mstatus[17] == 1'b1)) ? o_csr_mstatus[12:11] : csr_priv),
      .probe_satp_mode_i(csr_satp[63:60]),
      .probe_satp_asid_i(csr_satp[59:44]),
      .probe_sum_i     (o_csr_mstatus[18]),
      .probe_mxr_i     (o_csr_mstatus[19]),
      .probe_pbmte_i   (h_pbmte_s),
      .probe_hit_o     (uc_tlb_probe_hit),
      .probe_pa_o      (uc_tlb_probe_pa),
      .probe_perm_ok_o (uc_tlb_probe_perm_ok),
      .probe_a_ok_o    (uc_tlb_probe_a_ok),
      .probe_pbmt_o    (uc_tlb_probe_pbmt)
  );

  // --------------------------------------------------- the instruction TLB
  // I-046 finished the data side; this is the fetch side of the same card. A
  // *separate* cache is instantiated rather than sharing `u_tlb`'s entries: the
  // brief's own words are "I/D TLB" (an instruction TLB as well as a data one),
  // and separation is what keeps a fetch from evicting a translation the store
  // commit path is about to need. Each cache owns a walker, which means the two
  // walkers contend for the one physical `dmem` port; that arbitration is below
  // and is the only new coupling between the two sides.
  //
  // It is consulted *before* every S/U-mode fetch as a combinational probe
  // (`o_hit`/`o_hit_pa`: the request port carries the PC under translation, and
  // the hit is the answer). A hit costs no fetch latency at all; a miss drives
  // `xl_req_valid_i` and waits for `xl_rsp_valid_o`, exactly the data side's
  // handshake. Bare mode and M privilege bypass it inside the module.
  //
  // Invalidation is the specification's: `sfence_valid_i` carries the same four
  // SFENCE.VMA forms the data cache implements (including the non-canonical rs1
  // no-op), and `satp_write_i` flushes conservatively. Privilege/SUM/MXR changes
  // are re-evaluated on every probe, so they take effect immediately.
  // Diagnostic-only TLB observation outputs the fetch side does not read: the
  // fault detail copies (the fetch FSM consumes fault/cause through the
  // handshake ports above) and the counter surface. Named exact-width wires
  // (not empty pins) keep the build free of empty-pin warnings without adding
  // hardware. Widths mirror mosaic_tlb's port declarations.
  logic [63:0]  itlb_unused_tval;
  logic [3:0]   itlb_unused_perms;
  logic [2:0]   itlb_unused_attr;
  logic [1:0]   itlb_unused_pbmt, itlb_unused_hit_pbmt;
  logic         itlb_unused_bare, itlb_unused_busy;
  logic [15:0]  itlb_unused_gen;
  logic [31:0]  itlb_unused_miss_ctr, itlb_unused_perm_fault_ctr,
                itlb_unused_evict_ctr, itlb_unused_stale_ctr,
                itlb_unused_satp_flush_ctr, itlb_unused_cancel_ctr,
                itlb_unused_walk_ctr, itlb_unused_leaf_ctr,
                itlb_unused_fault_ctr, itlb_unused_ad_fault_ctr,
                itlb_unused_walk_cancel_ctr;
  mosaic_tlb u_itlb (
      .clk             (clk),
      .rst             (rst),
      .xl_req_valid_i  (itlb_xl_req_valid),
      .xl_req_ready_o  (itlb_xl_req_ready),
      .xl_va_i         (fetch_xl_va_c),
      .xl_kind_i       (2'd2),                 // KIND_FETCH
      .xl_priv_i       (csr_priv),
      .xl_satp_mode_i  (csr_satp[63:60]),
      .xl_satp_ppn_i   (csr_satp[43:0]),
      .xl_satp_asid_i  (csr_satp[59:44]),
      // M53: the two-stage context for the fetch. Unlike the data side there is
      // no held access to carry it with: the fetch probe presents the current PC
      // and is cancelled outright when the context changes, so the current CSR
      // state is the right state.
      .xl_v_i          (csr_v_xl),
      .xl_vsatp_mode_i (csr_vsatp[63:60]),
      .xl_vsatp_ppn_i  (csr_vsatp[43:0]),
      .xl_hgatp_mode_i (csr_hgatp[63:60]),
      .xl_hgatp_ppn_i  (csr_hgatp[43:0]),
      .xl_vs_sum_i     (csr_vsstatus[18]),
      .xl_vs_mxr_i     (csr_vsstatus[19]),
      .xl_sum_i        (o_csr_mstatus[18]),
      .xl_mxr_i        (o_csr_mstatus[19]),
      .xl_pbmte_i      (h_pbmte_s),
      .xl_vs_pbmte_i   (h_pbmte_vs),
      .xl_cancel_i     (fetch_xl_cancel_c),
      .xl_rsp_valid_o  (itlb_xl_rsp_valid),
      .xl_rsp_ready_i  (1'b1),
      .xl_pa_o         (itlb_xl_pa),
      .xl_fault_o      (itlb_xl_fault),
      .xl_cause_o      (itlb_xl_cause),
      .xl_tval_o       (itlb_unused_tval),
      .xl_perms_o      (itlb_unused_perms),
      .xl_attr_o       (itlb_unused_attr),
      // Svpbmt on the instruction side: the walker and the cache carry it, but
      // the instruction-cache path does not yet consume it, so the port lands
      // on a named diagnostic sink rather than a functional consumer. The data
      // side *does* consume the handshake PBMT (`xl_pbmt_o` on `u_tlb`, above),
      // which is the half the memory path acts on today.
      .xl_pbmt_o       (itlb_unused_pbmt),
      .xl_bare_o       (itlb_unused_bare),
      // M53: the fetch's guest-page-fault metadata, consumed by the fetch FSM
      // below and carried to the trap path with the fault macro.
      .xl_guest_o      (itlb_xl_guest),
      .xl_htval_o      (itlb_xl_htval),
      .xl_htinst_o     (itlb_xl_htinst),
      .sfence_valid_i  (tlb_sfence_valid),
      .sfence_va_i     (tlb_sfence_va),
      .sfence_has_va_i (sys_sfence_has_va_q && !sys_hfence_vvma_q && !sys_hfence_gvma_q),
      .sfence_asid_i   (tlb_sfence_asid),
      .sfence_has_asid_i(sys_sfence_has_asid_q && !sys_hfence_vvma_q && !sys_hfence_gvma_q),
      .satp_write_i    (tlb_satp_write),
      .pte_req_valid_o (iptw_mem_req_valid),
      .pte_req_ready_i (iptw_mem_req_ready),
      .pte_req_we_o    (iptw_mem_we),
      .pte_req_addr_o  (iptw_mem_addr),
      .pte_req_wdata_o (iptw_mem_wdata),
      .pte_req_wstrb_o (iptw_mem_wstrb),
      .pte_rsp_valid_i (iptw_mem_rsp_valid),
      .pte_rsp_ready_o (iptw_mem_rsp_ready),
      .pte_rsp_rdata_i (iptw_mem_rdata),
      .pte_rsp_fault_i (iptw_mem_fault),
      .o_busy          (itlb_unused_busy),
      .o_hit           (itlb_hit_c),
      .o_hit_pa        (itlb_hit_pa),
      .o_hit_pbmt      (itlb_unused_hit_pbmt),
      .o_hit_ctr       (o_itlb_hit_ctr),
      .o_miss_ctr      (itlb_unused_miss_ctr),
      .o_perm_fault_ctr(itlb_unused_perm_fault_ctr),
      .o_install_ctr   (o_itlb_install_ctr),
      .o_evict_ctr     (itlb_unused_evict_ctr),
      .o_stale_ctr     (itlb_unused_stale_ctr),
      .o_sfence_ctr    (o_itlb_sfence_ctr),
      .o_satp_flush_ctr(itlb_unused_satp_flush_ctr),
      .o_cancel_ctr    (itlb_unused_cancel_ctr),
      .o_gen           (itlb_unused_gen),
      .o_walk_ctr      (itlb_unused_walk_ctr),
      .o_leaf_ctr      (itlb_unused_leaf_ctr),
      .o_fault_ctr     (itlb_unused_fault_ctr),
      .o_ad_fault_ctr  (itlb_unused_ad_fault_ctr),
      .o_walk_cancel_ctr(itlb_unused_walk_cancel_ctr),
      .probe_valid_i   (1'b0),
      .probe_va_i      (64'd0),
      .probe_priv_i    (2'd0),
      .probe_satp_mode_i(4'd0),
      .probe_satp_asid_i(16'd0),
      .probe_sum_i     (1'b0),
      .probe_mxr_i     (1'b0),
      .probe_pbmte_i   (1'b0),
      .probe_hit_o     (uc_itlb_unused_probe_hit),
      .probe_pa_o      (uc_itlb_unused_probe_pa),
      .probe_perm_ok_o (uc_itlb_unused_probe_perm_ok),
      .probe_a_ok_o    (uc_itlb_unused_probe_a_ok),
      .probe_pbmt_o    (uc_itlb_unused_probe_pbmt)
  );

  // --------------------------------------------------------- the PTE/dmem merge
  // One transaction outstanding on `dmem` at a time, owned by a register. The
  // walker has priority: its beat is short and it is on the critical path of
  // whatever the endpoint is waiting to translate, while the endpoint's data
  // beat has no translation left to do.
  // The walker's response is always taken (its `pte_rsp_ready_o` is tied high):
  // it owns the single outstanding beat and has nowhere else to put it.
  assign ptw_mem_rdata     = dmem_rsp.rdata;
  assign ptw_mem_fault     = dmem_rsp.fault;
  assign ptw_mem_rsp_valid = dmem_rsp_valid && (mem_owner_q == MEM_OWN_PTW);
  // The instruction-side walker's own beat, routed by the same owner register.
  assign iptw_mem_rdata     = dmem_rsp.rdata;
  assign iptw_mem_fault     = dmem_rsp.fault;
  assign iptw_mem_rsp_valid = dmem_rsp_valid && (mem_owner_q == MEM_OWN_IPTW);
  // The endpoint's slot on the arbiter is now the L1 data cache path's memory
  // side (`dc_mem_*`); the endpoint itself talks to that path's CPU side.
  assign dc_mem_rsp_valid  = dmem_rsp_valid && (mem_owner_q == MEM_OWN_EP);
  assign dc_mem_rsp        = dmem_rsp;
  // The vector engine's slot on the same arbiter (I-059).
  assign vec_mem_rsp_valid = dmem_rsp_valid && (mem_owner_q == MEM_OWN_VEC);
  assign vec_mem_rsp_rdata = dmem_rsp.rdata;
  assign vec_mem_rsp_fault_raw = dmem_rsp.fault;
  // Low-priority read-only IMC preview bus beat on spare dmem bandwidth (uncached)
  // or coherently through write-back L1D (when cache_en_i=1).
  assign uc_imc_bus_rsp_valid = uc_dc_imc_inflight_q ? dc_cpu_rsp_valid
                              : (dmem_rsp_valid && (mem_owner_q == MEM_OWN_IMC));
  assign uc_imc_bus_rsp_rdata = uc_dc_imc_inflight_q ? dc_cpu_rsp.rdata : dmem_rsp.rdata;
  assign uc_imc_bus_rsp_fault = uc_dc_imc_inflight_q ? dc_cpu_rsp.fault : dmem_rsp.fault;

  // The data-side walker keeps its priority (it is on the critical path of a
  // store's retirement); the instruction-side walker is next, then the vector
  // engine, then the endpoint, then uncached IMC preview (strictly idle spare BW only).
  assign ptw_mem_req_ready  = dmem_req_ready && (mem_owner_q == MEM_OWN_NONE);
  assign iptw_mem_req_ready = dmem_req_ready && (mem_owner_q == MEM_OWN_NONE) &&
                              !ptw_mem_req_valid;
  assign vec_mem_req_ready  = dmem_req_ready && (mem_owner_q == MEM_OWN_NONE) &&
                              !ptw_mem_req_valid && !iptw_mem_req_valid;
  // Limited anti-starvation priority for uncached IMC preview beats after at least
  // one back-to-back demand load blocks spare DMEM bandwidth under fast fetch.
  assign uc_imc_prio_c = fe_fast_fetch_en_i && !cache_en_i &&
                         uc_b2_en_c && uc_imc_bus_active_q &&
                         !uc_imc_bus_inflight_q && !uc_imc_bus_dirty_q &&
                         !ptw_mem_req_valid && !iptw_mem_req_valid &&
                         !vec_mem_req_valid &&
                         !(dc_mem_req_valid && (dc_mem_req.we || dc_mem_req.amo)) &&
                         uc_imc_starve_q;

  assign dc_mem_req_ready   = dmem_req_ready && (mem_owner_q == MEM_OWN_NONE) &&
                              !ptw_mem_req_valid && !iptw_mem_req_valid &&
                              !vec_mem_req_valid && !uc_imc_prio_c;
  assign uc_imc_dmem_req_valid_c = !cache_en_i && uc_imc_bus_req_valid &&
                                   (uc_imc_prio_c || (!dc_mem_req_valid && !ep_mem_req_valid));
  assign uc_imc_dmem_req_ready_c = dmem_req_ready && (mem_owner_q == MEM_OWN_NONE) &&
                                   !ptw_mem_req_valid && !iptw_mem_req_valid &&
                                   !vec_mem_req_valid &&
                                   (uc_imc_prio_c || (!dc_mem_req_valid && !ep_mem_req_valid));
  assign dmem_req_valid    = (mem_owner_q == MEM_OWN_NONE) &&
                             (ptw_mem_req_valid || iptw_mem_req_valid ||
                              vec_mem_req_valid || dc_mem_req_valid ||
                              uc_imc_dmem_req_valid_c);
  assign o_mem_req_owner = ptw_mem_req_valid ? MEM_OWN_PTW
                         : (iptw_mem_req_valid ? MEM_OWN_IPTW
                         : (vec_mem_req_valid ? MEM_OWN_VEC
                         : ((dc_mem_req_valid && !uc_imc_prio_c) ? MEM_OWN_EP : MEM_OWN_IMC)));
  always_comb begin
    if (ptw_mem_req_valid) begin
      // A PTE access is always an 8-byte access to the PTE's physical address.
      dmem_req.we     = ptw_mem_we;
      dmem_req.addr   = ptw_mem_addr;
      dmem_req.size   = mosaic_pkg::SZ_DBL;
      dmem_req.wstrb  = ptw_mem_wstrb;
      dmem_req.wdata  = ptw_mem_wdata;
      dmem_req.amo    = 1'b0;
      dmem_req.amo_op = mosaic_pkg::AMO_ADD;
      dmem_req.aq     = 1'b0;
      dmem_req.rl     = 1'b0;
    end else if (iptw_mem_req_valid) begin
      // The instruction-side walker's PTE access: the same shape, its own port.
      dmem_req.we     = iptw_mem_we;
      dmem_req.addr   = iptw_mem_addr;
      dmem_req.size   = mosaic_pkg::SZ_DBL;
      dmem_req.wstrb  = iptw_mem_wstrb;
      dmem_req.wdata  = iptw_mem_wdata;
      dmem_req.amo    = 1'b0;
      dmem_req.amo_op = mosaic_pkg::AMO_ADD;
      dmem_req.aq     = 1'b0;
      dmem_req.rl     = 1'b0;
    end else if (vec_mem_req_valid) begin
      // The packetizer's one request per element: the 8-byte-aligned beat, the
      // byte enables relative to it and the lane-positioned data. Never an
      // atomic, never ordered by aq/rl -- the packetizer orders its own stream.
      dmem_req.we     = vec_mem_req_we;
      dmem_req.addr   = vec_mem_req_addr;
      dmem_req.size   = vec_mem_req_size[2:0];
      dmem_req.wstrb  = vec_mem_req_wmask;
      dmem_req.wdata  = vec_mem_req_wdata;
      dmem_req.amo    = 1'b0;
      dmem_req.amo_op = mosaic_pkg::AMO_ADD;
      dmem_req.aq     = 1'b0;
      dmem_req.rl     = 1'b0;
    end else if (dc_mem_req_valid && !uc_imc_prio_c) begin
      dmem_req = dc_mem_req;
    end else begin
      dmem_req = uc_imc_bus_req;
    end
  end
  assign dmem_rsp_ready = (mem_owner_q == MEM_OWN_PTW)  ? ptw_mem_rsp_ready
                        : (mem_owner_q == MEM_OWN_IPTW) ? iptw_mem_rsp_ready
                        : (mem_owner_q == MEM_OWN_EP)  ? dc_mem_rsp_ready
                        : (mem_owner_q == MEM_OWN_VEC) ? 1'b1
                        : 1'b1;

  always_ff @(posedge clk) begin
    if (rst) begin
      mem_owner_q     <= MEM_OWN_NONE;
      uc_imc_starve_q <= 1'b0;
    end else begin
      if (dmem_req_valid && dmem_req_ready) begin
        mem_owner_q <= o_mem_req_owner;
      end
      if (dmem_rsp_valid && dmem_rsp_ready) begin
        mem_owner_q <= MEM_OWN_NONE;
      end
      if (cache_en_i || !fe_fast_fetch_en_i || !uc_b2_en_c ||
          !uc_imc_bus_active_q || uc_imc_bus_dirty_q ||
          (uc_imc_dmem_req_valid_c && uc_imc_dmem_req_ready_c)) begin
        uc_imc_starve_q <= 1'b0;
      end else if (dc_mem_req_valid && dc_mem_req_ready &&
                   !dc_mem_req.we && !dc_mem_req.amo && !uc_imc_bus_inflight_q) begin
        uc_imc_starve_q <= 1'b1;
      end
    end
  end

  // ===========================================================================
  // The L1 cache path (I-042) -- data side
  // ===========================================================================
  // The data cache sits between the LSU endpoint's memory port and the
  // endpoint's slot on the PTE/data arbiter. A cacheable access is served by the
  // cache (a miss refills a line, a store allocates and dirties a line, a dirty
  // eviction writes it back); a non-cacheable access -- MMIO, the boot ROM, any
  // atomic -- bypasses with its own size and strobes. The PTE walker is *not*
  // behind the cache: page tables are read directly, so a translation is never
  // served from a stale line (see the report's "not covered").
  // Diagnostic-only dcache-path observation outputs this path does not read:
  // the request/response identity copies (the core keys responses through the
  // endpoint's own id, above) and the txn counter surface. Named exact-width
  // wires (not empty pins) keep the build free of empty-pin warnings without
  // adding hardware. Widths mirror mosaic_l1_cache_path's ports as instantiated
  // (EPOCH_W=1 here).
  logic        dc_unused_cpu_rsp_epoch, dc_unused_mem_req_pf,
               dc_unused_mem_req_epoch, dc_unused_fault,
               dc_unused_dbg_valid, dc_unused_dbg_dirty;
  logic [2:0]  dc_unused_cpu_rsp_len;
  logic [7:0]  dc_unused_mem_req_tag;
  logic [31:0] dc_unused_mem_beat, dc_unused_line_txn, dc_unused_bypass_txn;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        dc_cpu_rsp_line_valid;
  logic [CORE_CACHE_LINE_BYTES*8-1:0] dc_cpu_rsp_line;
  logic [63:0] dc_cpu_rsp_line_pa;
  logic        dc_evict_valid;
  logic [63:0] dc_evict_pa;
  /* verilator lint_on UNUSEDSIGNAL */
  mosaic_l1_cache_path #(
      .IS_FETCH      (1'b0),
      .LINE_BYTES    (CORE_CACHE_LINE_BYTES),
      .SETS          (CORE_L1D_SETS),
      .WAYS          (CORE_L1D_WAYS),
      .MSHR_ENTRIES  (CORE_MSHR_ENTRIES),
      .ADDR_WIDTH    (64),
      .CPU_DATA_WIDTH(64),
      .ID_W          (CORE_LSU_PIPE_W),
      .MAX_OUTSTANDING(CORE_LSU_N >= 2 ? CORE_LSU_N : 2),
      .EPOCH_W       (1)
  ) u_dcache_path (
      .clk             (clk),
      .rst             (rst),
      .en_i            (cache_en_i),
      // The Svpbmt attribute of the transaction the endpoint is presenting: a
      // non-zero value (NC or IO) makes this access non-cacheable, overriding a
      // cacheable PMA. It is the registered per-transaction value, so it is
      // valid for the whole of the endpoint's memory request (including an AMO's
      // two beats), not only the cycle of its acceptance.
      .cpu_req_pbmt_i  (dc_cpu_req_pbmt_c),
      .flush_i         (dcache_flush),
      .flush_done      (dcache_flush_done),
      .inv_valid_i     (dcache_inv_valid),
      .inv_pa_i        (dcache_inv_addr),
      .cpu_req_valid_i (dc_cpu_req_valid),
      .cpu_req_ready_o (dc_cpu_req_ready),
      .cpu_req_i       (dc_cpu_req),
      .cpu_req_id_i    (dc_cpu_req_id_c),
      .cpu_req_epoch_i (1'b0),
      .cpu_rsp_valid_o (dc_cpu_rsp_valid),
      .cpu_rsp_ready_i (dc_cpu_rsp_ready),
      .cpu_rsp_o       (dc_cpu_rsp),
      .cpu_rsp_id_o    (ep_mem_rsp_id),
      .cpu_rsp_epoch_o (dc_unused_cpu_rsp_epoch),
      .cpu_rsp_len_o   (dc_unused_cpu_rsp_len),
      .cpu_rsp_line_valid_o (dc_cpu_rsp_line_valid),
      .cpu_rsp_line_o  (dc_cpu_rsp_line),
      .cpu_rsp_line_pa_o (dc_cpu_rsp_line_pa),
      .o_evict_valid   (dc_evict_valid),
      .o_evict_pa      (dc_evict_pa),
      .mem_req_valid_o (dc_mem_req_valid),
      .mem_req_ready_i (dc_mem_req_ready),
      .mem_req_o       (dc_mem_req),
      .mem_req_id_o    (dc_mem_req_id),
      .mem_req_pf_o    (dc_unused_mem_req_pf),
      .mem_req_tag_o   (dc_unused_mem_req_tag),
      .mem_req_cpu_o   (dc_mem_req_cpu),
      .mem_req_epoch_o (dc_unused_mem_req_epoch),
      .mem_rsp_valid_i (dc_mem_rsp_valid),
      .mem_rsp_ready_o (dc_mem_rsp_ready),
      .mem_rsp_i       (dc_mem_rsp),
      .mem_rsp_id_i    (1'b0),
      .mem_rsp_epoch_i (1'b0),
      .mem_rsp_len_i   (3'b0),
      .o_hit           (dc_hit_p),
      .o_miss          (dc_miss_p),
      .o_refill        (dc_refill_p),
      .o_writeback     (dc_wb_p),
      .o_fault         (dc_unused_fault),
      .o_cpu_txn       (dc_cpu_txn),
      .o_mem_beat      (dc_unused_mem_beat),
      .o_line_txn      (dc_unused_line_txn),
      .o_bypass_txn    (dc_unused_bypass_txn),
      .loc_llb_en_i    (loc_llb_en_i),
      .loc_pf_en_i     (loc_pf_en_i),
      .loc_pf_conf_thresh_i (loc_pf_conf_thresh_i),
      .loc_vpn_i       (loc_vpn_c),
      .loc_asid_i      (csr_satp[59:44]),
      .loc_pc_i        (loc_txn_pc),
      .loc_inv_store_valid_i (loc_inv_store_valid_c),
      .loc_inv_store_pa_i    (loc_inv_store_pa_c),
      .loc_inv_snoop_valid_i (ext_write_valid),
      .loc_inv_snoop_pa_i    (ext_write_addr),
      .loc_inv_snoop_all_i   (loc_snoop_all_i),
      .loc_fence_valid_i     (loc_fence_valid_c),
      .loc_fence_kind_i      (loc_fence_kind_c),
      .loc_fence_vpn_i       (loc_fence_vpn_c),
      .loc_fence_has_vpn_i   (sys_sfence_has_va_q),
      .loc_fence_asid_i      (tlb_sfence_asid),
      .loc_fence_has_asid_i  (sys_sfence_has_asid_q),
      .loc_ctx_flush_valid_i (tlb_satp_write),
      .o_loc_llb_hit              (o_loc_llb_hit),
      .o_loc_llb_miss             (o_loc_llb_miss),
      .o_loc_llb_bypass           (o_loc_llb_bypass),
      .o_loc_llb_fill             (o_loc_llb_fill),
      .o_loc_llb_fill_refused     (o_loc_llb_fill_refused),
      .o_loc_llb_inv              (o_loc_llb_inv),
      .o_loc_mem_line             (o_loc_mem_line),
      .o_loc_pf_issued            (o_loc_pf_issued),
      .o_loc_pf_useful            (o_loc_pf_useful),
      .o_loc_pf_useless           (o_loc_pf_useless),
      .o_loc_pf_late              (o_loc_pf_late),
      .o_loc_pf_cancelled         (o_loc_pf_cancelled),
      .o_loc_pf_admitted          (o_loc_pf_admitted),
      .o_loc_pf_fill              (o_loc_pf_fill),
      .o_loc_pf_fill_refused      (o_loc_pf_fill_refused),
      .o_loc_pf_mem               (o_loc_pf_mem),
      .dbg_index_i     ('0),
      .dbg_valid_o     (dc_unused_dbg_valid),
      .dbg_dirty_o     (dc_unused_dbg_dirty)
  );

  // --------------------------------------------------------------------------
  // The locality path's core-side wiring (I-060)
  // --------------------------------------------------------------------------
  // `loc_txn_pc` is the ROB PC of the load the endpoint is serving (the
  // prefetcher's control identity); `loc_vpn_c` is the served access's virtual
  // page; `loc_inv_store_*` is this hart's store/AMO commit, taken at the
  // endpoint's memory port -- the point at which the store has retired and is
  // reaching memory, which is exactly "the store committed". A line request the
  // cache makes for a *bypass* access is not a reuse and never reaches the
  // locality path, so no other store pulse is needed.
  assign loc_vpn_c = ep_mem_vpn;
  assign loc_inv_store_valid_c = ep_mem_req_valid && ep_mem_req_ready &&
                                 (ep_mem_req.we || ep_mem_req.amo);
  assign loc_inv_store_pa_c = ep_mem_req.addr;
  // The fence-like system instructions, each as the system unit's own writeback
  // pulse. A FENCE and a FENCE.I invalidate every entry; an SFENCE.VMA or
  // SINVAL.VMA invalidates the ASID and/or page it names (they have the same
  // invalidation semantics), and is never treated as a memory-data fence.
  assign loc_fence_valid_c = sys_wb_valid &&
                             (sys_fence_q || sys_fence_i_q || sys_sfence_vma_q ||
                              sys_sinval_vma_q) && !sys_exc;
  assign loc_fence_kind_c  = sys_fence_i_q ? 2'd1
                              : ((sys_sfence_vma_q || sys_sinval_vma_q) ? 2'd2 : 2'd0);
  assign loc_fence_vpn_c   = sys_src1_q[38:12];

  assign uc_imc_dc_req_valid_c = cache_en_i && uc_imc_bus_req_valid && !uc_dc_imc_inflight_q &&
                                 !ep_mem_req_valid && !ep_busy && !sq_drain_valid &&
                                 !sq_inflight && !lq_tx_valid && !dcache_inv_valid && !dcache_flush;
  assign uc_imc_dc_req_ready_c = !uc_dc_imc_inflight_q && !ep_mem_req_valid && !ep_busy &&
                                 !sq_drain_valid && !sq_inflight && !lq_tx_valid &&
                                 !dcache_inv_valid && !dcache_flush && dc_cpu_req_ready;
  assign uc_imc_bus_req_ready  = cache_en_i ? uc_imc_dc_req_ready_c : uc_imc_dmem_req_ready_c;

  assign dc_cpu_req_valid  = uc_dc_imc_inflight_q ? 1'b0
                           : (ep_mem_req_valid ? 1'b1 : uc_imc_dc_req_valid_c);
  assign dc_cpu_req        = (!uc_dc_imc_inflight_q && ep_mem_req_valid) ? ep_mem_req : uc_imc_bus_req;
  assign dc_cpu_req_pbmt_c = (!uc_dc_imc_inflight_q && ep_mem_req_valid) ? ep_pbmt_q : 2'd0;
  assign dc_cpu_req_id_c   = (!uc_dc_imc_inflight_q && ep_mem_req_valid) ? ep_mem_req_id : {CORE_LSU_PIPE_W{1'b0}};
  assign ep_mem_req_ready  = !uc_dc_imc_inflight_q && dc_cpu_req_ready;
  // Start cache maintenance when the serialized atomic is taken, before the
  // endpoint can present its memory beat. The cache writes back dirty data and
  // invalidates the line before accepting the bypass. Deriving this pulse from
  // cache acceptance would both form a ready/invalidate loop and maintain too late.
  assign dcache_inv_valid = ser_take_c && ser_is_amo_c &&
                            mosaic_cfg_pkg::mosaic_pa_cacheable(ser_addr_c);
  assign dcache_inv_addr = ser_addr_c;
  assign ep_mem_rsp_valid = dc_cpu_rsp_valid && !uc_dc_imc_inflight_q;
  assign ep_mem_rsp       = dc_cpu_rsp;
  assign dc_cpu_rsp_ready = uc_dc_imc_inflight_q ? 1'b1 : ep_mem_rsp_ready;

  always_ff @(posedge clk) begin
    if (rst) begin
      uc_dc_imc_inflight_q <= 1'b0;
    end else if (uc_imc_dc_req_valid_c && uc_imc_dc_req_ready_c) begin
      uc_dc_imc_inflight_q <= 1'b1;
    end else if (uc_dc_imc_inflight_q && dc_cpu_rsp_valid) begin
      uc_dc_imc_inflight_q <= 1'b0;
    end
  end

  // ===========================================================================
  // The load translation stage
  // ===========================================================================
  // In Bare it is transparent (`lq_bypass_c`), so a machine with no paging sees
  // exactly the wire it had. With paging it latches the offered load, walks, and
  // then either presents the physical request or returns the fault.
  assign lq_bypass_c = !xlate_active_c && !h_load_c && (lq_stg_state_q == LS_EMPTY);

  assign lq_tx_valid = lq_bypass_c ? lq_req_valid
                     : (lq_stg_state_q == LS_PRESENT);
  assign lq_tx_ready = uc_l0_fast_fire_c || (ep_req_ready && !sq_drain_valid);

  always_comb begin
    if (lq_bypass_c) begin
      lq_tx_req  = lq_req;
      lq_tx_tval = lq_req.base + lq_req.imm;
    end else begin
      lq_tx_req           = lq_hold_q;
      lq_tx_req.base      = lq_hold_pa_q;
      lq_tx_req.imm       = {CORE_XLEN{1'b0}};
      lq_tx_tval          = lq_hold_tval_q;
    end
  end

  // The walker request the stage drives. The class is the access's own: an SC
  // and an AMO are store-class (their fault is a store page fault), an LR is a
  // load.
  logic lq_is_store_c;
  assign lq_is_store_c = lq_hold_q.we | lq_hold_q.is_amo | lq_hold_q.is_sc;
  assign lq_xl_req_valid = (lq_stg_state_q == LS_XL) && !lq_xl_wait_q &&
                           !st_req_valid;

  // The load queue's ready is the stage's, not the endpoint's: the queue is told
  // "taken" when the stage accepts it, and the stage owns it until its response.
  assign lq_req_ready = lq_bypass_c ? lq_tx_ready
                      : (lq_stg_state_q == LS_EMPTY);

  // The fault response the stage hands to the load queue. It is offered only
  // when the endpoint is not delivering a load-queue response in the same cycle,
  // so the queue never sees two in one cycle.
  assign lq_xl_fault_valid = (lq_stg_state_q == LS_FAULT) &&
                             !(ep_rsp_valid && !ep_owner_q);
  always_comb begin
    lq_xl_fault_rsp.id    = lq_hold_q.id;
    lq_xl_fault_rsp.fault = 1'b1;
    lq_xl_fault_rsp.cause = {59'd0, lq_xl_cause_q};
    lq_xl_fault_rsp.tval  = (lq_xl_cause_q == 2 || lq_xl_cause_q == 22)
                           ? 64'd0 : lq_hold_tval_q;
    lq_xl_fault_rsp.data  = {CORE_XLEN{1'b0}};
  end

  // ------------------------------------------------------------- the PTW arbiter
  // The store request has priority (it is holding up retirement), and the load
  // request excludes itself while the store's is presented so only one is ever
  // offered. One walk in flight at a time.
  assign ptw_xl_req_valid = !ptw_busy_q && (st_req_valid || lq_xl_req_valid);
  assign ptw_xl_va        = st_req_valid ? st_req_va : (lq_hold_q.base + lq_hold_q.imm);
  assign ptw_xl_kind      = st_req_valid ? 2'd1 : (lq_is_store_c ? 2'd1 : 2'd0);
  assign ptw_xl_priv      = st_req_valid ? (h_store_c ? h_guest_priv : eff_priv_c) : lq_priv_q;
  assign ptw_xl_mode      = st_req_valid ? csr_satp[63:60] : lq_mode_q;
  assign ptw_xl_ppn       = st_req_valid ? csr_satp[43:0] : lq_ppn_q;
  // M53: the two-stage context, selected the same way. A store is translated at
  // the commit boundary, so the committed V and the committed vsatp/hgatp are
  // the store's own (no older instruction can still be in flight); a load
  // carries the context it latched when it entered the stage.
  assign ptw_xl_v         = st_req_valid ? (h_store_c || data_v_xl) : lq_v_q;
  assign ptw_xl_vs_mode   = st_req_valid
                            ? ((h_store_c && !h_guest_vs_active) ? 4'd0 : csr_vsatp[63:60])
                            : lq_vs_mode_q;
  assign ptw_xl_vs_ppn    = st_req_valid ? csr_vsatp[43:0]  : lq_vs_ppn_q;
  assign ptw_xl_hg_mode   = st_req_valid ? csr_hgatp[63:60] : lq_hg_mode_q;
  assign ptw_xl_hg_ppn    = st_req_valid ? csr_hgatp[43:0]  : lq_hg_ppn_q;
  assign ptw_xl_vs_sum    = st_req_valid ? (h_store_c ? h_guest_vs_sum : csr_vsstatus[18]) : lq_vs_sum_q;
  assign ptw_xl_vs_mxr    = st_req_valid ? (h_store_c ? h_guest_vs_mxr : csr_vsstatus[19]) : lq_vs_mxr_q;
  assign ptw_xl_sum       = st_req_valid ? (h_store_c ? h_guest_sum : o_csr_mstatus[18]) : lq_sum_q;
  assign ptw_xl_mxr       = st_req_valid ? o_csr_mstatus[19] : lq_mxr_q;
  assign ptw_xl_rsp_ready = 1'b1;
  assign ptw_take_c       = ptw_xl_req_valid && ptw_xl_req_ready;
  assign lq_xl_req_accepted = ptw_take_c && !st_req_valid;
  // A redirect withdraws a load's walk. A store's walk is never cancelled: the
  // store at the head survives a younger redirect, and if a trap does discard it
  // the result is keyed by a generation that can no longer match.
  assign ptw_xl_cancel    = ptw_busy_q && (ptw_owner_q == 1'b0) && lq_flush;

  // Store-fault classification shared by the head-store physical check below
  // and the early dispatch-time store check in section 14.
  localparam logic [1:0] STORE_OK       = 2'd0;
  localparam logic [1:0] STORE_MISALIGN = 2'd1;
  localparam logic [1:0] STORE_ACCESS   = 2'd2;

  function automatic logic [1:0] store_fault_kind(input logic [CORE_XLEN-1:0] addr,
                                                  input logic [2:0] size);
    logic [CORE_XLEN-1:0] bytes;
    logic covered;
    logic writable;
    logic in_region;
    begin
      bytes    = (CORE_XLEN'(1) << size);
      covered  = 1'b0;
      writable = 1'b0;
      in_region = 1'b0;
      // "the access lies inside this region, whole": the subtraction is the
      // containment test and it cannot be fooled by an address below the base,
      // because the wrapped difference is then far larger than any size.
      // boot_rom: readable and executable, not writable.
      if ((addr - mosaic_cfg_pkg::MOSAIC_BOOT_ROM_BASE) <
          mosaic_cfg_pkg::MOSAIC_BOOT_ROM_SIZE) begin
        covered   = 1'b1;
        writable  = 1'b0;
        in_region = (((addr - mosaic_cfg_pkg::MOSAIC_BOOT_ROM_BASE) + bytes) <=
                     mosaic_cfg_pkg::MOSAIC_BOOT_ROM_SIZE);
      end
      if ((addr - mosaic_cfg_pkg::MOSAIC_UART_BASE) <
          mosaic_cfg_pkg::MOSAIC_UART_SIZE) begin
        covered   = 1'b1;
        writable  = 1'b1;
        in_region = (((addr - mosaic_cfg_pkg::MOSAIC_UART_BASE) + bytes) <=
                     mosaic_cfg_pkg::MOSAIC_UART_SIZE);
      end
      // The test-harness window is mapped and defines no writable register; the
      // frozen protocol's TOHOST and FROMHOST live in RAM.
      if ((addr - mosaic_cfg_pkg::MOSAIC_TEST_HARNESS_BASE) <
          mosaic_cfg_pkg::MOSAIC_TEST_HARNESS_SIZE) begin
        covered   = 1'b1;
        writable  = 1'b0;
        in_region = (((addr - mosaic_cfg_pkg::MOSAIC_TEST_HARNESS_BASE) + bytes) <=
                     mosaic_cfg_pkg::MOSAIC_TEST_HARNESS_SIZE);
      end
      if ((addr - mosaic_cfg_pkg::MOSAIC_CLINT_BASE) <
          mosaic_cfg_pkg::MOSAIC_CLINT_SIZE) begin
        covered   = 1'b1;
        writable  = 1'b1;
        in_region = (((addr - mosaic_cfg_pkg::MOSAIC_CLINT_BASE) + bytes) <=
                     mosaic_cfg_pkg::MOSAIC_CLINT_SIZE);
      end
      if ((addr - mosaic_cfg_pkg::MOSAIC_RAM_BASE) <
          mosaic_cfg_pkg::MOSAIC_RAM_SIZE) begin
        covered   = 1'b1;
        writable  = 1'b1;
        in_region = (((addr - mosaic_cfg_pkg::MOSAIC_RAM_BASE) + bytes) <=
                     mosaic_cfg_pkg::MOSAIC_RAM_SIZE);
      end

      if ((addr & (bytes - CORE_XLEN'(1))) != {CORE_XLEN{1'b0}}) begin
        store_fault_kind = STORE_MISALIGN;
      end else if (!covered || !in_region || !writable) begin
        store_fault_kind = STORE_ACCESS;
      end else begin
        store_fault_kind = STORE_OK;
      end
    end
  endfunction

  // ------------------------------------------------------ the store translation
  assign st_hit0_c = st_r0_valid_q && rob_head_valid[0] &&
                     (st_r0_idx_q == rob_head_index[0]) && (st_r0_gen_q == rob_head_gen[0]);
  assign st_fault0_c = st_hit0_c && st_r0_fault_q;
  always_comb begin
    h_store_physical_fault_c = store_fault_kind(pmp_store_addr0_c, sq_pay0_size);
    if (h_store_physical_fault_c == STORE_MISALIGN &&
        mosaic_cfg_pkg::mosaic_pa_cacheable(pmp_store_addr0_c))
      h_store_physical_fault_c = STORE_OK;
  end
  assign st_cause0_c = store_env_verdict_c == 2 ? 5'd22
                       : store_env_verdict_c == 1 ? 5'd2
                       : st_fault0_c ? st_r0_cause_q
                       : h_store_physical_fault_c == STORE_MISALIGN ? 5'd6 : 5'd7;
  assign st_pa0_c    = st_hit0_c ? st_r0_pa_q : sq_pay0_addr;
  // Svpbmt: the drain's PBMT. A lane whose translation is not (or no longer) the
  // current one carries no translation, so its attribute is the default (PMA).
  assign st_pbmt0_c  = st_hit0_c ? st_r0_pbmt_q : 2'd0;
  // The attribute of the transaction the core offers the endpoint: a store drain
  // takes the FIFO head's, a load the held translation's. Bare/M loads never
  // held a translation, so `lq_hold_pbmt_q` is 0 for them.
  assign lq_tx_pbmt_c = lq_bypass_c ? 2'd0 : lq_hold_pbmt_q;

  assign st_want0_c = (h_store_c ? h_context_paged_c : xlate_active_c) &&
                      rob_head_valid[0] && desc_is_store[0] && ret_req[0] &&
                      !st_hit0_c && store_env_verdict_c == 0;
  assign st_lane0_blocks_c = st_want0_c;
  assign st_req_valid = st_want0_c;
  assign st_req_va = sq_pay0_addr;
  assign st_req_idx = rob_head_index[0];
  assign st_req_gen = rob_head_gen[0];

  // The commit-boundary fault, and the PMP address the commit check must use:
  // the translated physical address when the store has one, its effective
  // address otherwise (Bare, where they are the same value).
  assign store0_xl_fault_c = rob_head_valid[0] && desc_is_store[0] && ret_req[0] &&
                             (store_env_verdict_c != 0 ||
                              ((h_store_c ? h_context_paged_c : xlate_active_c) && st_fault0_c) ||
                              (h_store_c && (!h_context_paged_c || st_hit0_c) &&
                               h_store_physical_fault_c != STORE_OK));
  assign store0_xl_fault_now = store0_xl_fault_c && !trap_decision;
  assign pmp_store_addr0_c = (st_hit0_c && desc_is_store[0]) ? st_r0_pa_q : sq_pay0_addr;

  // ------------------------------------------------- the drain address FIFO
  // Every retiring store pushes the address its drain must use: the translated
  // physical address when it has one, its effective address otherwise. Pushes
  // are in retire order and pops in drain order -- both are program order -- so a
  // pop always names the store that was pushed first. The recorded address is
  // what makes a `satp` write after the store retire irrelevant to it.
  // The push conditions are the store queue's *authorisations*, not the ROB
  // retirements: `commit_ok` is the queue saying it accepted the authorisation
  // for the entry at its watermark, and the queue's watermark advances by
  // one per accepted head authorisation. Pushing on anything else would let
  // the FIFO and the queue's authorisation watermark drift apart.
  assign st_push0_c = sq_commit_ok[0];
  assign st_pop_c   = sq_drain_valid && sq_drain_ready;
  assign sq_drain_tval_c = sq_drain_req.base + sq_drain_req.imm;
  assign sq_drain_pa_c = (st_fifo_cnt_q != {CORE_MEM_CNT_W{1'b0}})
                       ? st_fifo_pa[st_fifo_head_q]
                       : sq_drain_tval_c;
  // Svpbmt: the same selection as the physical address and the tval -- a drain
  // carries its FIFO entry's attribute, a load its held translation's.
  assign ep_pbmt_c = sq_drain_valid ? st_fifo_pbmt[st_fifo_head_q] : lq_tx_pbmt_c;

  assign ep_tval_c = sq_drain_valid ? sq_drain_tval_c : lq_tx_tval;

  // --------------------------------------------------------------------------
  // The stage and store-translation state
  // --------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (rst) begin
      lq_stg_state_q   <= LS_EMPTY;
      lq_xl_wait_q     <= 1'b0;
      ptw_busy_q       <= 1'b0;
      ptw_owner_q      <= 1'b0;
      st_r0_valid_q    <= 1'b0;
      st_fifo_cnt_q    <= {CORE_MEM_CNT_W{1'b0}};
      st_fifo_head_q   <= {ST_FIFO_PTR_W{1'b0}};
      st_fifo_tail_q   <= {ST_FIFO_PTR_W{1'b0}};
      st_fifo_ovf_ctr_q <= 32'd0;
      st_xl_alloc_ctr_q <= 32'd0;
      st_xl_pop_ctr_q   <= 32'd0;
      lq_hold_pbmt_q    <= 2'd0;
      st_r0_pbmt_q      <= 2'd0;
      lq_v_q            <= 1'b0;
      lq_vs_mode_q      <= 4'd0;
      lq_vs_ppn_q       <= 44'd0;
      lq_hg_mode_q      <= 4'd0;
      lq_hg_ppn_q       <= 44'd0;
      lq_vs_sum_q       <= 1'b0;
      lq_vs_mxr_q       <= 1'b0;
      lq_xl_htval_q     <= 64'd0;
      lq_xl_htinst_q <= 64'd0;
      lq_xl_htval_valid_q <= 1'b0;
      lq_xl_htval_idx_q <= {CORE_IDX_W{1'b0}};
      lq_xl_htval_gen_q <= {CORE_RGEN_W{1'b0}};
      st_r0_htval_q     <= 64'd0;
      st_r0_htinst_q <= 64'd0;
    end else begin
      // ------------------------------------------------------- walker ownership
      if (ptw_take_c) begin
        ptw_busy_q  <= 1'b1;
        ptw_owner_q <= st_req_valid;
        st_req_idx_q   <= st_req_idx;
        st_req_gen_q   <= st_req_gen;
      end
      if (ptw_xl_rsp_valid) begin
        ptw_busy_q <= 1'b0;
      end
      // A cancellation has no response: clear the ownership directly.
      if (ptw_xl_cancel) begin
        ptw_busy_q <= 1'b0;
      end

      // ------------------------------------------------------ the load stage
      case (lq_stg_state_q)
        LS_EMPTY: begin
          lq_xl_wait_q <= 1'b0;
          if (!lq_bypass_c && lq_req_valid) begin
            lq_hold_q      <= lq_req;
            lq_hold_tval_q <= lq_req.base + lq_req.imm;
            lq_priv_q      <= h_load_c ? h_guest_priv : eff_priv_c;
            lq_exec_q      <= h_load_c && h_guest_exec_perm;
            lq_mode_q      <= csr_satp[63:60];
            lq_ppn_q       <= csr_satp[43:0];
            lq_sum_q       <= h_load_c ? h_guest_sum : o_csr_mstatus[18];
            lq_mxr_q       <= h_load_c ? h_guest_mxr : o_csr_mstatus[19];
            lq_pbmte_q <= h_pbmte_s;
            lq_vs_pbmte_q <= h_pbmte_vs;
            // M53: the two-stage context is latched with the access, like the
            // satp context above, so a vsatp/hgatp write that follows cannot
            // retroactively change this load's translation.
            lq_v_q         <= h_load_c || data_v_xl;
            lq_vs_mode_q   <= (h_load_c && !h_guest_vs_active) ? 4'd0 : csr_vsatp[63:60];
            lq_vs_ppn_q    <= csr_vsatp[43:0];
            lq_hg_mode_q   <= csr_hgatp[63:60];
            lq_hg_ppn_q    <= csr_hgatp[43:0];
            lq_vs_sum_q    <= h_load_c ? h_guest_vs_sum : csr_vsstatus[18];
            lq_vs_mxr_q    <= h_load_c ? h_guest_vs_mxr : csr_vsstatus[19];
            if (h_load_c && h_vm_verdict != 0) begin
              lq_xl_cause_q <= h_vm_verdict == 2 ? 5'd22 : 5'd2;
              lq_xl_htval_valid_q <= 1'b0;
              lq_stg_state_q <= LS_FAULT;
            end else if (h_load_c ? h_context_paged_c : xlate_active_c)
              lq_stg_state_q <= LS_XL;
            else begin
              lq_hold_pa_q   <= lq_req.base + lq_req.imm;
              lq_hold_pbmt_q <= 2'd0;   // no translation: the platform PMA decides
              lq_stg_state_q <= LS_PRESENT;
            end
          end
        end
        LS_XL: begin
          if (lq_flush) begin
            lq_xl_wait_q   <= 1'b0;
            lq_stg_state_q <= LS_EMPTY;
          end else if (!lq_xl_wait_q) begin
            if (lq_xl_req_accepted) lq_xl_wait_q <= 1'b1;
          end else if (ptw_xl_rsp_valid && (ptw_owner_q == 1'b0)) begin
            lq_xl_wait_q <= 1'b0;
            if (ptw_xl_fault) begin
              // M53: a V=1 failure of either stage is a guest-page fault, and
              // its architectural cause is the page class plus 8 (12/13/15 ->
              // 20/21/23). `ptw_xl_guest` is set only by the two-stage engine,
              // so a V=0 fault is bit-identical to before.
              lq_xl_cause_q <= ptw_xl_cause + (ptw_xl_guest ? 5'd8 : 5'd0);
              // The faulting GPA, tagged with the load's own ROB identity so the
              // trap path can tell this fault's record from a younger one's.
              lq_xl_htval_q       <= ptw_xl_guest ? ptw_xl_htval : 64'd0;
              lq_xl_htinst_q <= ptw_xl_guest ? ptw_xl_htinst : 64'd0;
              lq_xl_htval_idx_q   <= lq_hold_q.id.rob_index;
              lq_xl_htval_gen_q   <= lq_hold_q.id.rob_gen;
              lq_xl_htval_valid_q <= ptw_xl_guest;
              lq_stg_state_q <= LS_FAULT;
            end else begin
              lq_hold_pa_q   <= ptw_xl_pa;
              lq_hold_pbmt_q <= ptw_xl_pbmt;
              lq_stg_state_q <= LS_PRESENT;
            end
          end
        end
        LS_PRESENT: begin
          if (lq_flush) begin
            lq_stg_state_q <= LS_EMPTY;
          end else if (lq_tx_valid && lq_tx_ready) begin
            lq_stg_state_q <= LS_EMPTY;
          end
        end
        LS_FAULT: begin
          if (lq_flush) begin
            lq_stg_state_q <= LS_EMPTY;
          end else if (lq_xl_fault_valid && lq_rsp_ready) begin
            lq_stg_state_q <= LS_EMPTY;
          end
        end
        default: lq_stg_state_q <= LS_EMPTY;
      endcase

      // ------------------------------------------------ the store result latch
      if (ptw_xl_rsp_valid && (ptw_owner_q == 1'b1)) begin
        st_r0_valid_q <= 1'b1;
        st_r0_idx_q <= st_req_idx_q;
        st_r0_gen_q <= st_req_gen_q;
        st_r0_pa_q <= ptw_xl_pa;
        st_r0_pbmt_q <= ptw_xl_pbmt;
        st_r0_fault_q <= ptw_xl_fault;
        st_r0_cause_q <= ptw_xl_cause + (ptw_xl_guest ? 5'd8 : 5'd0);
        st_r0_htval_q <= ptw_xl_guest ? ptw_xl_htval : 64'd0;
        st_r0_htinst_q <= ptw_xl_guest ? ptw_xl_htinst : 64'd0;
      end
      // A result is consumed by the retirement it authorised, and a redirect
      // discards anything it might still be used for.
      if (rob_flush_pulse) begin
        st_r0_valid_q <= 1'b0;
        // The load's guest-page-fault record belongs to a load the redirect
        // discards; clearing it here is what keeps a stale GPA out of a later
        // same-index trap.
        lq_xl_htval_valid_q <= 1'b0;
      end
      if (rob_retire_ack[0] && desc_is_store[0])      st_r0_valid_q <= 1'b0;

      // ------------------------------------------------------- the drain FIFO
      if (st_push0_c) begin
        st_fifo_pa[st_fifo_tail_q] <= st_pa0_c;
        st_fifo_pbmt[st_fifo_tail_q] <= st_pbmt0_c;
        st_fifo_inval_flush[st_fifo_tail_q] <= sq_pay0_size == 4 &&
                                              (h_cbo_inval_flush ||
                                               (csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_U &&
                                                csr_senvcfg[5:4] == 1));
        st_xl_alloc_ctr_q <= st_xl_alloc_ctr_q + 32'd1;
      end
      if (st_pop_c) st_xl_pop_ctr_q <= st_xl_pop_ctr_q + 32'd1;
      if (st_push0_c &&
          (st_fifo_cnt_q == CORE_MEM_CNT_W'(CORE_SQ_N)) && !st_pop_c) begin
        st_fifo_ovf_ctr_q <= st_fifo_ovf_ctr_q + 32'd1;
      end
      st_fifo_head_q <= st_fifo_head_q + ST_FIFO_PTR_W'(st_pop_c);
      st_fifo_tail_q <= st_fifo_tail_q + ST_FIFO_PTR_W'(st_push0_c);
      st_fifo_cnt_q  <= st_fifo_cnt_q
                      + CORE_MEM_CNT_W'(st_push0_c)
                      - CORE_MEM_CNT_W'(st_pop_c);

    end
  end

  assign ep_req_valid = sq_drain_valid || (lq_tx_valid && !sq_inflight && !uc_l0_fast_fire_c);

  // The AMO overlay (I-039). The operation and operand of the one atomic
  // read-modify-write the load queue is carrying live in mosaic_amo_unit; when
  // the load queue offers that macro (matched by its whole identity) they are
  // merged into the request here. A store drain, and any ordinary load, is
  // unchanged: `amo_active_c` is high only for the load-queue offer of the held
  // AMO.
  logic amo_active_c;
  assign amo_active_c = amo_hit && !sq_drain_valid && lq_tx_valid;

  // I-040: the class of the held atomic macro. The load queue issues all three
  // as load class and carries none of these fields (see its atomic-head port),
  // so the integration states the class here from the record it matched.
  logic atomic_lr_c, atomic_sc_c;
  assign atomic_lr_c = amo_active_c && amo_hit_lr;
  assign atomic_sc_c = amo_active_c && amo_hit_sc;

  always_comb begin
    if (sq_drain_valid) begin
      // A store drains to the physical address its translation recorded; in
      // Bare that address is its effective address, so the expression is
      // uniform. `imm` is zero because the whole address is in `base`.
      ep_req      = sq_drain_req;
      ep_req.base = sq_drain_pa_c;
      ep_req.imm  = {CORE_XLEN{1'b0}};
      if (st_fifo_inval_flush[st_fifo_head_q] && ep_req.size == 4) ep_req.size = 3'd6;
    end else begin
      // A load arrives already translated (the stage above), with the physical
      // address in `base` and `imm` zero.
      ep_req = lq_tx_req;
    end
    ep_req.store_data = amo_active_c ? amo_hit_operand : ep_req.store_data;
    ep_req.is_amo     = amo_active_c && !atomic_lr_c && !atomic_sc_c;
    ep_req.amo_op     = amo_active_c ? amo_hit_op : mosaic_pkg::AMO_ADD;
    ep_req.aq         = amo_active_c && amo_hit_aq;
    ep_req.rl         = amo_active_c && amo_hit_rl;
    ep_req.is_lr      = atomic_lr_c;
    ep_req.is_sc      = atomic_sc_c;
  end

  assign sq_drain_ready = ep_req_ready;

  // --------------------------------------------------------------------------
  // The device serializer (I-038): non-speculative MMIO
  // --------------------------------------------------------------------------
  // Everything the queues offer goes through this point before the endpoint.
  // Its rule, in one paragraph:
  //
  //   **A device access is presented to the memory system exactly once, only
  //   when it is irreversible-safe.** For a *load* that means the access is the
  //   ROB head at a legal boundary: every older instruction has already
  //   committed, so nothing can squash it and no older access can be reordered
  //   after it. For a *store* it is the store queue's own contract -- a store is
  //   offered for drain only after the instruction that owns it has retired (the
  //   authorisation watermark), which is the same statement one step later.
  //
  //   An ordinary (idempotent) access is not serialized: it passes straight
  //   through, so speculative RAM loads keep their existing timing and the fast
  //   path this profile is built around is unchanged.
  //
  // Why a register rather than a combinational gate: the device transaction is
  // *owned* here from the cycle its requester is told "accepted" until its
  // response is consumed. That has two consequences the card asks for by name.
  // First, the requester cannot re-offer the transaction (it has been accepted),
  // so the access is presented once and a replay is impossible -- the store
  // queue's and the load queue's own exactly-once rules are not weakened, they
  // are extended. Second, the classification and the identity travel *with* the
  // held transaction, so the attribute the memory system sees cannot change
  // between the decision and the access, which is what makes "a device access is
  // not coalesced with RAM" a property of the access rather than of a cycle.
  //
  // A device access is also a barrier for the ordinary path: while one is held,
  // the endpoint port is not offered to anything else, so no younger RAM access
  // can overtake it. It is never the other way round -- the queue mux gives the
  // store drain priority, and every store older than the head has already
  // drained -- so the order the memory system sees is program order.

  assign ser_addr_c      = ep_req.base + ep_req.imm;
  assign ser_is_device_c = mosaic_uop_pkg::is_device_addr(ser_addr_c);
  // An atomic read-modify-write is non-idempotent for exactly the same reason a
  // device is: it has a side effect that a squashed or repeated instruction must
  // not perform. So it takes the *same* serialization path -- presented once,
  // only when it is the ROB head and cannot be squashed, and a barrier for
  // everything else while it is held -- and the only thing the memory system is
  // told differently is the atomic attribute itself. Keeping the device
  // attribute separate (`ser_hold_dev_q`) is what stops an AMO to RAM being
  // reported to the memory system as an MMIO access.
  assign ser_is_amo_c    = ep_req.is_amo || ep_req.is_lr || ep_req.is_sc;
  assign ser_serialize_c = ser_is_device_c || ser_is_amo_c ||
                           ep_req.aq || ep_req.rl || ep_req.size[2] ||
                           (!ep_req.we &&
                            (!mosaic_cfg_pkg::mosaic_pa_normal(ser_addr_c) || (ep_pbmt_c != 2'b00)));

  // The identity of the ROB head, built exactly as every other identity in this
  // file is (one uop per macro, one hart), so the comparison below is a whole
  // identity and not a wrapping index.
  assign rob_head_id = {CORE_HART_ID, rob_head_index[0], rob_head_gen[0], {CORE_UOP_W{1'b0}}};

  // A device is non-speculative when it cannot be squashed. `rob_boundary_ok` is
  // the same legal-boundary conjunction the system unit uses: not a redirect in
  // flight and not recovering.
  assign rob_boundary_ok = !redirect_valid && !recovering;

`ifdef MOSAIC_CORE_MUTANT_DEV_SPECULATIVE
  // NEGATIVE CONTROL: the non-speculation gate is removed, so a device load is
  // issued as soon as the load queue offers it -- while it is still speculative.
  // A load on a wrong path reaches the device and its side effect is performed
  // for an instruction that never retires; CASE=mmio.exactly_once's
  // "the device performed exactly the retired accesses" check names it.
  assign ser_nonspec_c = 1'b1;
`else
  assign ser_nonspec_c = ep_req.we ? 1'b1
                                   : (rob_head_valid[0] && rob_boundary_ok &&
                                      mosaic_uop_pkg::uop_id_eq(ep_req.id, rob_head_id));
`endif

  // An FP load's device read is irreversible. The load reaches this window
  // only as the ROB head (`ser_nonspec_c` already requires the whole head
  // identity), so the FS verdict here is architectural: with FP state Off the
  // head trap (`fp_fs_trap_now`) fires in this same cycle, and holding the
  // presentation back keeps the device un-read while the trap's redirect
  // flushes the queued access. Nothing else is delayed: FS non-Off releases
  // the hold trivially, and the gate names loads only (`ep_req.we` stores
  // drain after retirement, where their own suppression applies).
  logic ser_fp_fs_hold_c;
  assign ser_fp_fs_hold_c = !ep_req.we &&
                            fp_state_dep_mem[ep_req.id.rob_index] &&
                            fp_state_off_c;

  // A translated serial load already owns one issued LQ entry. Exclude only
  // that held presentation; every other ordinary owner must have drained.
  assign ordinary_pool_drained = !ep_busy && !sq_inflight &&
      (lq_inflight_count == ((!sq_drain_valid && !lq_bypass_c &&
                              lq_stg_state_q == LS_PRESENT)
                            ? $bits(lq_inflight_count)'(1) : '0));
  assign ep_req_ready = ser_hold_valid_q || ser_dev_out_q ? 1'b0
      : (ser_fp_fs_hold_c ? 1'b0
      : (ser_serialize_c ? (ser_nonspec_c && ordinary_pool_drained)
                         : (ser_ep_req_ready && (sq_drain_valid || !sq_inflight))));
  // A device offer never passes through combinationally: it is always taken into
  // the hold first, so the access is presented to the endpoint in exactly one
  // cycle-window owned by this register -- the property the RETRY control below
  // removes.
  assign ser_req_valid = ser_hold_valid_q
      ? (!ep_busy && (ser_owner_q || !sq_inflight))
      : (ep_req_valid && !ser_serialize_c && !ser_dev_out_q);
  assign ser_req       = ser_hold_valid_q ? ser_hold_q : ep_req;

`ifdef MOSAIC_CORE_MUTANT_DEV_AS_RAM
  // NEGATIVE CONTROL: the classification the memory system is told is cleared.
  // The access is still serialized correctly -- the gate below uses the real
  // predicate -- but it is presented as an ordinary access, which is exactly the
  // attribute a coalescer or a cache keys on when it refuses to merge MMIO with
  // RAM. CASE=mmio.exactly_once's "every access carries the attribute its
  // address's region demands" check names it, and the device/RAM transaction
  // counters disagree with the memory system's address-based classification.
  assign ser_out_dev_c = 1'b0;
`else
  // The PMA attribute of the transaction the endpoint is being offered. It is
  // the *held* transaction's attribute and nothing else: an AMO to RAM is held
  // too and must not be reported as a device, while an access that is not held
  // at all (only an ordinary, non-serialized one can be) is by construction not
  // a device. Reading the latch alone would report a stale attribute for that
  // direct access -- the previous held transaction's -- which is exactly the
  // misclassification CASE=mmio.exactly_once's "every access carries the device
  // attribute its region demands" check names.
  assign ser_out_dev_c = ser_hold_valid_q && ser_hold_dev_q;
`endif

  assign ser_take_c = ep_req_valid && ep_req_ready && ser_serialize_c;
  assign ser_accept_c = ser_req_valid && ser_ep_req_ready;
  assign ser_owner_c  = ser_hold_valid_q ? ser_owner_q : sq_drain_valid;

  // The response being consumed is what ends the device transaction's life.
  logic ser_rsp_consumed;
  assign ser_rsp_consumed = ep_rsp_valid && ep_rsp_ready && ser_dev_out_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      ser_hold_valid_q <= 1'b0;
      ser_dev_out_q    <= 1'b0;
      ser_hold_dev_q   <= 1'b0;
      ser_hold_tval_q  <= 64'd0;
      ser_hold_pbmt_q  <= 2'd0;
      dev_txn_ctr_q    <= 32'd0;
      ram_txn_ctr_q    <= 32'd0;
      dev_wait_ctr_q   <= 32'd0;
      dev_hold_ctr_q   <= 32'd0;
    end else begin
      if (ser_take_c) begin
        ser_hold_q       <= ep_req;
        ser_hold_valid_q <= 1'b1;
        ser_dev_out_q    <= 1'b1;
        // I-045: the architectural tval travels with the held transaction for
        // the same reason its identity and device attribute do -- the queue mux
        // may be presenting a different request by the time the endpoint takes
        // this one.
        ser_hold_tval_q  <= ep_tval_c;
        ser_hold_pbmt_q  <= ep_pbmt_c;
        // The PMA attribute of *this* transaction, not of whatever the mux
        // happens to offer after it. An AMO (also serialized) latches 0.
        ser_hold_dev_q   <= ser_is_device_c;
        // The owner travels with the held transaction: the queue that offered
        // it may have moved on (its request was accepted), and by the time the
        // endpoint takes the transaction the mux may be presenting a different
        // request entirely. Recording the owner here and publishing it when the
        // *endpoint* accepts is what keeps a response with the queue it belongs
        // to.
        ser_owner_q      <= sq_drain_valid;
      end
      if (ser_hold_valid_q && ser_req_valid && ser_ep_req_ready) begin
`ifdef MOSAIC_CORE_MUTANT_DEV_RETRY
        // NEGATIVE CONTROL: the held device transaction is not released when the
        // endpoint takes it, so the same access is offered again as soon as the
        // endpoint is free -- a transport retry that repeats the side effect.
        // The identity probe then shows one identity twice, which is the
        // card's "a replayed transaction duplicates a side effect".
        ser_hold_valid_q <= 1'b1;
`else
        ser_hold_valid_q <= 1'b0;
`endif
      end
      if (ser_dev_out_q && ser_rsp_consumed) begin
        ser_dev_out_q <= 1'b0;
      end
      if (ser_accept_c && ser_out_dev_c) dev_txn_ctr_q <= dev_txn_ctr_q + 32'd1;
      if (ser_accept_c && !ser_out_dev_c) ram_txn_ctr_q <= ram_txn_ctr_q + 32'd1;
      if (ep_req_valid && ser_is_device_c && !ser_nonspec_c && !ser_hold_valid_q &&
          !ser_dev_out_q) begin
        dev_wait_ctr_q <= dev_wait_ctr_q + 32'd1;
      end
      if (ser_hold_valid_q) begin
        dev_hold_ctr_q <= dev_hold_ctr_q + 32'd1;
      end
    end
  end

  assign o_mem_dev_txn  = dev_txn_ctr_q;
  assign o_mem_ram_txn  = ram_txn_ctr_q;
  assign o_mem_dev_wait = dev_wait_ctr_q;
  assign o_mem_dev_hold = dev_hold_ctr_q;
  assign dmem_cpu_owner = dc_mem_req_cpu && !ptw_mem_req_valid &&
                         !iptw_mem_req_valid && !vec_mem_req_valid;
  assign o_mem_dmem_dev = dmem_cpu_owner && ep_pipe_txn_dev[dc_mem_req_id];
  assign o_mem_dmem_id = dmem_cpu_owner ? ep_pipe_txn_id[dc_mem_req_id]
                                        : {CORE_HART_ID, {CORE_UOP_ID_W{1'b0}}};
  assign o_mem_dmem_kind = dmem_cpu_owner ? ep_pipe_txn_kind[dc_mem_req_id] : 2'd0;
  assign o_mem_res_valid           = ep_res_valid;
  assign o_mem_res_granule         = ep_res_granule;
  assign o_mem_lr_ctr              = ep_lr_ctr;
  assign o_mem_sc_ok_ctr           = ep_sc_ok_ctr;
  assign o_mem_sc_fail_ctr         = ep_sc_fail_ctr;
  assign o_mem_res_ext_inval_ctr   = ep_res_ext_inval_ctr;
`ifndef SYNTHESIS
  // Debug bundle for CASE=mmio.exactly_once while the device path is brought up:
  //   {31 lq_rsp_valid, 30 sq_rsp_valid, 29 ser_dev_out_q, 28 ser_hold_valid_q,
  //    27 ep_busy, 26 ep_rsp_valid, 25 ep_owner_q, 24 sq_drain_valid,
  //    23 lq_req_valid, 22:0 lq_done_ctr}
  assign o_dbg_mmio = {lq_rsp_valid, sq_rsp_valid, ser_dev_out_q, ser_hold_valid_q,
                       ep_busy, ep_rsp_valid, ep_owner_q, sq_drain_valid, lq_req_valid,
                       lq_done_ctr[22:0]};
`else
  assign o_dbg_mmio = 32'd0;
`endif

  // --------------------------------------------------------------------------
  // The atomic read-modify-write's issue record (I-039)
  // --------------------------------------------------------------------------
  // The one AMO the load queue is carrying. It is written when the load queue
  // accepts the macro and read back, by identity, when the queue offers it; the
  // operation and operand are merged into the endpoint request in the queue mux
  // above. `amo_taken_c` is the cycle the serializer takes the transaction: from
  // then on the fields are latched in `ser_hold_q` and the endpoint, and a second
  // copy here would be a second thing to keep in step.
  assign amo_taken_c = (ser_take_c &&
                        (ep_req.is_amo || ep_req.is_lr || ep_req.is_sc)) ||
                       (lq_xl_fault_valid &&
                        (lq_hold_q.is_amo || lq_hold_q.is_lr || lq_hold_q.is_sc));

  mosaic_amo_unit u_amo (
      .clk            (clk),
      .rst            (rst),
      .alloc_valid_i  (amo_alloc_c),
      .alloc_id_i     (disp_mem_full_id),
      .alloc_op_i     (disp_mem_amo_op),
      .alloc_aq_i     (disp_mem_amo_aq),
      .alloc_rl_i     (disp_mem_amo_rl),
      .alloc_is_lr_i  (disp_mem_is_lr),
      .alloc_is_sc_i  (disp_mem_is_sc),
      .alloc_operand_i(disp_mem_data),
      .taken_i        (amo_taken_c),
      .flush_i        (lq_flush),
      .probe_id_i     ((!sq_drain_valid && lq_tx_valid) ? lq_tx_req.id : lq_req.id),
      .match_o        (amo_hit),
      .op_o           (amo_hit_op),
      .aq_o           (amo_hit_aq),
      .rl_o           (amo_hit_rl),
      .is_lr_o        (amo_hit_lr),
      .is_sc_o        (amo_hit_sc),
      .operand_o      (amo_hit_operand),
      .atomic_id_o    (amo_atomic_id),
      .atomic_valid_o (amo_atomic_valid),
      .busy_o         (amo_busy)
  );

  // ==========================================================================
  // 14b. Physical memory protection (I-044)
  // ==========================================================================
  // One unit, two questions per cycle. The entries and their WARL/lock rules
  // live in mosaic_pmp; this section states only what an access *is* -- which
  // privilege it executes at and whether it reads or writes -- and what a refusal
  // means on each side.
  //
  // The effective privilege comes from mstatus: "When MPRV=1, load and store
  // memory addresses are translated and protected ... as though the current
  // privilege mode were set to MPP", and it applies to loads and stores only
  // ("Instruction address-translation and protection are unaffected by the
  // setting of MPRV"), which is why the fetch query is given the current mode.
  //
  // The class of the access is the specification's, not a guess: "Attempting to
  // execute a load or load-reserved instruction ... without read permissions
  // raises a load access-fault exception. Attempting to execute a store,
  // store-conditional, or AMO instruction ... without write permissions raises a
  // store access-fault exception". Those five instruction forms are exactly the
  // five this endpoint carries, and the same predicate the endpoint uses to pick
  // the cause (we || is_amo || is_sc) picks the class here.
  // A cache-block operation's `size` is the operation, not a byte count: the
  // block it operates on is a whole cache line, which does not fit this port's
  // four bits, so the PMP question is asked of the eight bytes that contain the
  // effective address. That is the permitted answer when a block's PMP bits are
  // not uniform across it (cmo.adoc norm:cbo_rsv makes that UNSPECIFIED), and it
  // is exact whenever the block lies inside one entry -- the ordinary case. The
  // access is store-class (`lsu_req_w_c` below), which is what makes the refusal
  // a store access fault, as norm:cbm_unperm_fault / norm:cbz_unperm_fault
  // require.
  assign lsu_req_bytes_c = ser_req.size[2] ? 4'd8
                                           : 4'(mosaic_uop_pkg::size_bytes(ser_req.size));
  assign lsu_req_w_c     = ser_req.we | ser_req.is_amo | ser_req.is_sc;
  assign lsu_req_r_c     = ~lsu_req_w_c;
  assign eff_priv_c      = ((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                            (o_csr_mstatus[17] == 1'b1))
                           ? o_csr_mstatus[12:11] : csr_priv;

  assign ep_pmp_deny_c = ser_req_valid && !pmp_data_allow;

  // --------------------------------------------------- store-commit PMP check
  // D5. The endpoint's refusal is a fact about a transaction; the ISA's store
  // access fault is a fact about the *instruction*, and it is precise only if
  // the store has not retired when it is taken. So the permission question is
  // asked here, in the cycle the ROB is about to authorise the store, when the
  // CSR state that answers it is committed: `req_priv` is `eff_priv_c`, the same
  // MPRV-adjusted privilege the endpoint uses, and the entries are the
  // committed ones because every older instruction -- including any PMP CSR
  // write -- has retired.
  //
  // The address and size are the store queue's own view of the entry at the
  // authorisation watermark, the same `base + imm` and size the retire event
  // publishes; the check cannot describe a different access from the one that
  // would reach memory. The questions are asked of the PMP unit's store-commit
  // port, which is separate from the endpoint's data port because a younger
  // load can be using that one in the same cycle.
  //
  // Only the head store can authorise. It is the first unauthorised SQ entry
  // at the watermark; every younger store is held before retirement and gets
  // this same translation/PMP service once it becomes head.
  logic [3:0] pmp_store_bytes0_c;
  assign pmp_store_bytes0_c = 4'(mosaic_uop_pkg::size_bytes(sq_pay0_size));
  logic first_store_c;
  assign first_store_c = ret_req[0] && rob_head_valid[0] && rob_head_ready[0] &&
                         desc_is_store[0] && sq_pay0_ready;

`ifdef MOSAIC_PMP_MUTANT_STORE_DENY_NOT_TAKEN
  // NEGATIVE CONTROL for D5: the commit-path check is removed, so a store is
  // authorised on its retirement exactly as it was before the fix and the
  // endpoint's post-retirement refusal is counted and dropped. The store then
  // retires and the program's trailing instruction is what traps -- the defect
  // the fix exists to remove. CASE=privilege.permission_matrix's
  // `s-store-deny-w` must fail on it.
  assign store0_pmp_deny_c = 1'b0;
`else
  // Lane 0's store, refused. With paging on, the check runs on the translated
  // physical address (`pmp_store_addr0_c` on the store-commit port below) and it
  // is suppressed while the translation is unresolved or has itself faulted: a
  // page fault is decided by the translation, not by the PMP.
  assign store0_pmp_deny_c = first_store_c && desc_is_store[0] && !pmp_store_allow0_c &&
                             !st_lane0_blocks_c && !store0_xl_fault_c;
`endif

  // The trap the commit path takes: the lane-0 store's own exception, at its
  // own PC (the trap controller's synchronous epc is the ROB head) with the
  // access address as tval. It is latched only when no other trap is being
  // decided in the same cycle, so an interrupt at the same boundary wins and the
  // store is simply re-fetched and checked again after the handler returns.
  assign store_pmp_trap_now    = (store0_pmp_deny_c || store0_xl_fault_now) &&
                                 !trap_decision;
  assign store_pmp_trap_addr_c = store_env_verdict_c != 0 ? 64'd0 : sq_pay0_addr;

  // Port 1 of the store-commit PMP view is used combinationally by B2/B3
  // read-only preview checks and Tile-L0 fast-path safety (zero counter side effects).
  mosaic_pmp u_pmp (
      .clk_i              (clk),
      .rst_i              (rst),
      .csr_addr_i         (csr_addr),
      .csr_rdata_o        (csr_pmp_rdata),
      .csr_we_i           (csr_pmp_we),
      .csr_wdata_i        (csr_pmp_wdata),
      .req_addr_i         (lsu_req_addr_c),
      .req_bytes_i        (lsu_req_bytes_c),
      .req_r_i            (lsu_req_r_c),
      .req_w_i            (lsu_req_w_c),
      .req_x_i            (!ser_req.we && h_guest_mem[ser_req.id.rob_index] &&
                           h_exec_mem[ser_req.id.rob_index]),
      .req_priv_i         (!ser_req.we && h_guest_mem[ser_req.id.rob_index] ? h_guest_priv : eff_priv_c),
      .allow_o            (pmp_data_allow),
      .matched_o          (pmp_data_matched),
      .locked_o           (pmp_data_locked),
      .f_req_addr_i       (fetch_xl_pa_c),
      .f_req_bytes_i      (fe_fast_fetch_en_i ? fe_pmp_f1_bytes_c : 4'd4),
      .f_req_priv_i       (csr_priv),
      .f_allow_o          (pmp_fetch_allow),
      .f_matched_o        (pmp_fetch_matched),
      .f_locked_o         (pmp_fetch_locked),
      .f2_req_addr_i      (pmp_f2_req_addr_c),
      .f2_req_bytes_i     (pmp_f2_req_bytes_c),
      .f2_allow_o         (pmp_f2_allow),
      .l0_req_addr_i      (uc_l0_pa_c),
      .l0_req_bytes_i     (4'd1 << lq_tx_req.size[1:0]),
      .l0_req_priv_i      (eff_priv_c),
      .l0_allow_o         (uc_l0_pmp_allow),
      .sc_req_addr0_i     (pmp_store_addr0_c),
      .sc_req_bytes0_i    (pmp_store_bytes0_c),
      .sc_req_priv0_i     (h_store_c ? h_guest_priv : eff_priv_c),
      .sc_req_addr1_i     (uc_pmp_probe_pa_c),
      .sc_req_bytes1_i    (4'd8),
      .sc_req_priv1_i     (eff_priv_c),
      .sc_allow0_o        (pmp_store_allow0_c),
      .sc_allow1_o        (uc_pmp_allow_c),
      .o_query_ctr        (pmp_query_ctr),
      .o_deny_ctr         (pmp_deny_ctr),
      .o_locked_ctr       (pmp_locked_ctr),
      .o_fetch_deny_ctr   (pmp_fetch_deny_ctr),
      .o_entry_cfg_o      (o_pmp_cfg),
      .o_entry_addr_o     (o_pmp_addr)
  );

  // Per-pipe status is diagnostic here; request readiness remains the pool's
  // handshake. These exact-width sinks add no state.
  logic [CORE_LSU_N-1:0] lsu_unused_pipe_busy, lsu_unused_pipe_live;
  mosaic_lsu_pool u_lsu (
      .clk                  (clk),
      .rst                  (rst),
      .flush_i              (lq_flush),
      .req_valid_i          (ser_req_valid),
      .req_ready_o          (ser_ep_req_ready),
      .req_i                (ser_req),
      .req_dev_i            (ser_out_dev_c),
      .req_serial_i         (ser_hold_valid_q || ser_req.is_amo || ser_req.is_lr ||
                             ser_req.is_sc || ser_req.aq || ser_req.rl || ser_req.size[2]),
      .owner_i              (ser_owner_c),
      .req_tval_i           (ser_hold_valid_q ? ser_hold_tval_q : ep_tval_c),
      .req_pbmt_i           (ser_hold_valid_q ? ser_hold_pbmt_q : ep_pbmt_c),
      .mem_req_pbmt_o       (ep_pbmt_q),
      .o_mem_vpn            (ep_mem_vpn),
      .o_mem_rob_index      (ep_mem_rob_index),
      .o_req_addr_o         (lsu_req_addr_c),
      .pmp_deny_i           (ep_pmp_deny_c),
      .rsp_valid_o          (ep_rsp_valid),
      .rsp_ready_o          (ep_rsp_ready),
      .rsp_o                (ep_rsp),
      .owner_o              (ep_owner_q),
      .mem_req_valid_o      (ep_mem_req_valid),
      .mem_req_ready_i      (ep_mem_req_ready),
      .mem_req_o            (ep_mem_req),
      .mem_req_id_o         (ep_mem_req_id),
      .mem_rsp_valid_i      (ep_mem_rsp_valid),
      .mem_rsp_ready_o      (ep_mem_rsp_ready),
      .mem_rsp_i            (ep_mem_rsp),
      .mem_rsp_id_i         (ep_mem_rsp_id),
      .res_hit_i            (res_hit),
      .res_set_valid_o      (res_set_valid),
      .res_set_addr_o       (res_set_addr),
      .res_check_valid_o    (res_check_valid),
      .res_check_addr_o     (res_check_addr),
      .res_consume_o        (res_consume),
      .res_own_write_valid_o(res_own_write_valid),
      .res_own_write_addr_o (res_own_write_addr),
      .res_own_write_bytes_o(res_own_write_bytes),
      .o_busy               (ep_busy),
      .o_pipe_busy          (lsu_unused_pipe_busy),
      .o_pipe_live          (lsu_unused_pipe_live),
      .o_pipe_txn_id        (ep_pipe_txn_id),
      .o_pipe_txn_dev       (ep_pipe_txn_dev),
      .o_pipe_txn_kind      (ep_pipe_txn_kind),
      .o_txn_ctr            (lsu_txn_ctr),
      .o_misaligned_ctr     (lsu_misaligned_ctr),
      .o_access_fault_ctr   (lsu_access_fault_ctr),
      .o_lr_ctr             (ep_lr_ctr),
      .o_sc_ok_ctr          (ep_sc_ok_ctr),
      .o_sc_fail_ctr        (ep_sc_fail_ctr),
      .fast_path_en_i       (fe_fast_fetch_en_i)
  );

  // Diagnostic-only reservation-set observation counters this path does not
  // read. Named exact-width wires (not empty pins) keep the build free of
  // empty-pin warnings without adding hardware.
  logic [31:0] res_unused_set_ctr, res_unused_clear_ctr, res_unused_hit_ctr,
               res_unused_miss_ctr;
  mosaic_reservation u_reservation (
      .clk                  (clk),
      .rst                  (rst),
      .set_valid_i          (res_set_valid),
      .set_addr_i           (res_set_addr),
      .check_addr_i         (res_check_addr),
      .check_valid_i        (res_check_valid),
      .hit_o                (res_hit),
      .consume_valid_i      (res_consume),
      .flush_valid_i        (fe_bpu_en_i ? (trap_decision || (redirect_valid && arb_sys_redirect)) : lq_flush),
      .own_write_valid_i    (res_own_write_valid),
      .own_write_addr_i     (res_own_write_addr),
      .own_write_bytes_i    (res_own_write_bytes),
      .ext_write_valid_i    (ext_write_valid),
      .ext_write_addr_i     (ext_write_addr),
      .ext_write_bytes_i    (ext_write_bytes),
      .valid_o              (ep_res_valid),
      .granule_o            (ep_res_granule),
      .clear_ext_ctr_o      (ep_res_ext_inval_ctr),
      .set_ctr_o            (res_unused_set_ctr),
      .clear_ctr_o          (res_unused_clear_ctr),
      .hit_ctr_o            (res_unused_hit_ctr),
      .miss_ctr_o           (res_unused_miss_ctr)
  );

  // The selected pipe retains its queue owner through actual response drain,
  // including cancelled transactions. No last-accepted scalar owner is used.
  // I-045: the load queue's response is either the endpoint's (for an access that
  // reached it) or the translation stage's own fault (for an access that never
  // did). The two cannot be offered in the same cycle -- the stage withholds its
  // fault while the endpoint is delivering a load-queue response -- so the mux
  // is exact, not a priority that could drop one.
  assign lq_rsp_valid = (ep_rsp_valid && !ep_owner_q) || lq_xl_fault_valid ||
                        (uc_l0_rsp_valid_q && !lq_flush);
  assign sq_rsp_valid = ep_rsp_valid &&  ep_owner_q;
  assign ep_rsp_ready = ep_owner_q ? sq_rsp_ready
                                   : (lq_rsp_ready && !lq_xl_fault_valid && !uc_l0_rsp_valid_q);

  // Diagnostic-only load-queue observation outputs this path does not read:
  // the per-byte forwarding mask, the occupancy bitmap, the counter surface and
  // the whole-queue observation dump (the drain port is the interface). Named
  // exact-width wires (not empty pins) keep the build free of empty-pin
  // warnings without adding hardware. Widths mirror mosaic_load_queue's own
  // layout localparams (OFF_SIZE=0, OFF_SIGNED=3, OFF_IMM=4, then base/id);
  // the identity width is the same CORE_MEM_ID_W the SQ view names.
  localparam int unsigned LQ_UNUSED_ENTRY_W =
      4 + 2*CORE_XLEN + CORE_MEM_ID_W;
  localparam int unsigned LQ_OFF_ROB_IDX =
      4 + 2*CORE_XLEN + CORE_UOP_W + CORE_RGEN_W;
  logic [CORE_XLEN/8-1:0]   lq_unused_fwd_mask;
  logic [CORE_LQ_N-1:0]     lq_unused_occ;
  logic                     lq_unused_violation_valid;
  mosaic_uop_pkg::uop_id_t  lq_unused_violation_id;
  logic [31:0]              lq_unused_rsp_ctr, lq_unused_replay_ctr;
  logic [CORE_XLEN-1:0]     lq_unused_last_fault_cause, lq_unused_last_fault_tval;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_LQ_N*LQ_UNUSED_ENTRY_W-1:0] lq_unused_entry_pay;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CORE_IDX_W-1:0]    lq_head_rob_idx_c;
  assign lq_head_rob_idx_c = lq_unused_entry_pay[LQ_OFF_ROB_IDX +: CORE_IDX_W];
  mosaic_load_queue u_lq (
      .clk                  (clk),
      .rst                  (rst),
      .alloc_valid_i        (lq_alloc_valid),
      .alloc_ready_o        (lq_alloc_ready),
      .alloc_id_i           (disp_mem_full_id),
      .alloc_base_i         (disp_mem_base_pm),
      .alloc_imm_i          (disp_mem_imm_pm),
      .alloc_size_i         (disp_mem_size),
      .alloc_signed_i       (disp_mem_signed),
      .alloc_dst_tag_i      (disp_mem_dst_tag),
      .alloc_dst_gen_i      (disp_mem_dst_gen),
      .alloc_dst_x0_i       (disp_mem_dst_x0),
      // I-040: the atomic record, so the queue never forwards into or replays an
      // AMO/LR/SC head.
      .atomic_id_i          (amo_atomic_id),
      .atomic_valid_i       (amo_atomic_valid),
      .flush_valid_i        (lq_flush),
      .spec_en_i            (1'b0),
      .sq_entry_pay_i       (sq_entry_pay),
      .sq_count_i           (sq_count),
      .sq_inflight_i        (sq_inflight),
      .o_inflight_count     (lq_inflight_count),
      .sq_query_addr_o      (lq_query_addr),
      .sq_query_size_o      (lq_query_size),
      .sq_query_valid_i     (lq_query_valid),
      .sq_query_data_i      (lq_query_data),
      .sq_query_blocked_i   (lq_query_blocked),
      .req_valid_o          (lq_req_valid),
      .req_ready_i          (lq_req_ready),
      .req_o                (lq_req),
      .rsp_valid_i          (lq_rsp_valid),
      .rsp_ready_o          (lq_rsp_ready),
      .rsp_i                (lq_xl_fault_valid ? lq_xl_fault_rsp
                           : (uc_l0_rsp_valid_q ? uc_l0_rsp_q : ep_rsp)),
      .result_valid_o       (lq_result_valid),
      .result_ready_i       (lq_result_ready),
      .result_id_o          (lq_result_id),
      .result_dst_tag_o     (lq_result_dst_tag),
      .result_dst_gen_o     (lq_result_dst_gen),
      .result_dst_x0_o      (lq_result_dst_x0),
      .result_data_o        (lq_result_data),
      .result_cause_o       (lq_result_cause),
      .result_tval_o        (lq_result_tval),
      .result_fault_o       (lq_result_fault),
      .result_fwd_mask_o    (lq_unused_fwd_mask),
      .violation_valid_o    (lq_unused_violation_valid),
      .violation_id_o       (lq_unused_violation_id),
      .o_count              (lq_count),
      .o_occ                (lq_unused_occ),
      .o_alloc_ctr          (lq_alloc_ctr),
      .o_issue_ctr          (lq_issue_ctr),
      .o_rsp_ctr            (lq_unused_rsp_ctr),
      .o_done_ctr           (lq_done_ctr),
      .o_blocked_ctr        (lq_blocked_ctr),
      .o_fwd_byte_ctr       (lq_fwd_byte_ctr),
      .o_mem_byte_ctr       (lq_mem_byte_ctr),
      .o_fault_ctr          (lq_fault_ctr),
      .o_query_mismatch_ctr (lq_mismatch_ctr),
      .o_replay_ctr         (lq_unused_replay_ctr),
      .o_last_fault_cause   (lq_unused_last_fault_cause),
      .o_last_fault_tval    (lq_unused_last_fault_tval),
      .fast_lq_en_i         (fe_fast_fetch_en_i),
      .fast_sq_fwd_ok_i     (fe_fast_fetch_en_i && !xlate_active_c &&
                             !fe_lbuf_pmp_any_en_c &&
                             !((lq_count != '0) && h_guest_mem[lq_head_rob_idx_c])),
      .o_entry_pay          (lq_unused_entry_pay)
  );

  // One access class gets the wrong size: the store queue is always told the
  // access is a word, whatever the instruction asked for. The strobe mask and
  // the byte count then disagree with the ISA for every byte, half and double
  // store, and the bytes the program publishes differ from the reference's --
  // which is what makes this a control for "the size of one access class is
  // wrong" rather than a control for the drain.
`ifdef MOSAIC_CORE_MUTANT_STORE_SIZE_WORD
  assign sq_alloc_size = mosaic_pkg::SZ_WORD;
`else
  assign sq_alloc_size = disp_mem_size;
`endif

  // Diagnostic-only store-queue observation outputs this path does not read:
  // the occupancy/authorisation bitmaps, the counter surface, the whole-queue
  // observation dump and the fill-port metadata (the store's operands are read
  // before allocation, so the late-fill port is unused by design here). Named
  // exact-width wires (not empty pins) keep the build free of empty-pin
  // warnings without adding hardware. `o_entry_pay`'s width is the queue's own
  // observation layout, already named once in this file as CORE_SQ_ENTRY_W.
  logic                              sq_unused_fill_hit, sq_unused_fill_stale;
  logic                              sq_unused_commit_stale [0:CORE_RET_N-1];
  logic [CORE_SQ_N-1:0]              sq_unused_occ, sq_unused_entry_authorised;
  logic [31:0]                       sq_unused_fill_ctr, sq_unused_fill_stale_ctr;
  logic [CORE_XLEN-1:0]              sq_unused_last_fault_tval,
                                     sq_unused_last_fault_cause;
  mosaic_uop_pkg::uop_id_t           sq_unused_last_fault_id;
  // Pending-store-data tracker for early store allocation (when rs2 data is
  // not yet ready at SQ insert; snoops both wu0 and wu1 and drives u_sq.fill_*).
  logic                     st_pend_v_q    [0:CORE_SQ_N-1];
  logic                     st_pend_has_q  [0:CORE_SQ_N-1];
  mosaic_uop_pkg::uop_id_t  st_pend_id_q   [0:CORE_SQ_N-1];
  logic [CORE_TAG_W-1:0]    st_pend_tag_q  [0:CORE_SQ_N-1];
  logic [CORE_IGEN_W-1:0]   st_pend_gen_q  [0:CORE_SQ_N-1];
  logic [CORE_XLEN-1:0]     st_pend_data_q [0:CORE_SQ_N-1];

  logic                     st_pend_squashed_c  [0:CORE_SQ_N-1];
  logic                     st_pend_post_has_c  [0:CORE_SQ_N-1];
  logic [CORE_XLEN-1:0]     st_pend_post_data_c [0:CORE_SQ_N-1];
  logic                     st_pend_has_free_c;
  logic                     st_fill_valid_c;
  logic [$clog2(CORE_SQ_N)-1:0] st_fill_idx_c;
  logic [CORE_MEM_ID_W-1:0] st_fill_id_c;
  logic [CORE_XLEN-1:0]     st_fill_data_c;
  logic                     st_fill_valid_eff_c;

  always_comb begin
    logic [CORE_IDX_W-1:0] sq_win_len_v;
    sq_win_len_v       = sq_squash_tail - sq_squash_from;
    st_pend_has_free_c = 1'b0;
    st_fill_valid_c    = 1'b0;
    st_fill_idx_c      = '0;
    st_fill_id_c       = '0;
    st_fill_data_c     = {CORE_XLEN{1'b0}};
    for (int unsigned i = 0; i < CORE_SQ_N; i++) begin
      logic h0_v, h1_v, h2_v, h3_v, h4_v;
      logic [CORE_IDX_W-1:0] sq_dist_v;
      sq_dist_v = st_pend_id_q[i].rob_index - sq_squash_from;
      st_pend_squashed_c[i] = st_pend_v_q[i] && sq_squash_valid &&
                              (sq_squash_all ||
                               ((st_pend_id_q[i].rob_gen == sq_squash_gen) &&
                                (sq_dist_v < sq_win_len_v)));
      h0_v = wu_valid  && (st_pend_tag_q[i] == wu_tag)  && (st_pend_gen_q[i] == wu_gen);
      h1_v = wu1_valid && (st_pend_tag_q[i] == wu1_tag) && (st_pend_gen_q[i] == wu1_gen);
      h2_v = early_wu_c0_v_c && (st_pend_tag_q[i] == early_wu_c0_tag_c) && (st_pend_gen_q[i] == early_wu_c0_gen_c);
      h3_v = early_wu_c1_v_c && (st_pend_tag_q[i] == early_wu_c1_tag_c) && (st_pend_gen_q[i] == early_wu_c1_gen_c);
      h4_v = early_wu_lq_v_c && (st_pend_tag_q[i] == early_wu_lq_tag_c) && (st_pend_gen_q[i] == early_wu_lq_gen_c);
      if (st_pend_v_q[i] && !st_pend_has_q[i] && (h0_v || h1_v || h2_v || h3_v || h4_v)) begin
        st_pend_post_has_c[i]  = 1'b1;
        st_pend_post_data_c[i] = h0_v ? wu_val
                               : (h1_v ? wu1_val
                               : (h2_v ? early_wu_c0_val_c
                               : (h3_v ? early_wu_c1_val_c : early_wu_lq_val_c)));
      end else begin
        st_pend_post_has_c[i]  = st_pend_has_q[i];
        st_pend_post_data_c[i] = st_pend_data_q[i];
      end
      if (!st_pend_v_q[i]) st_pend_has_free_c = 1'b1;
      if (!sq_squash_valid && !st_fill_valid_c &&
          st_pend_v_q[i] && !st_pend_squashed_c[i] && st_pend_post_has_c[i]) begin
        st_fill_valid_c = 1'b1;
        st_fill_idx_c   = $clog2(CORE_SQ_N)'(i);
        st_fill_id_c    = CORE_MEM_ID_W'(st_pend_id_q[i]);
        st_fill_data_c  = st_pend_post_data_c[i];
      end
    end
  end

`ifdef MOSAIC_CORE_MUTANT_EARLY_STORE_DROP_FILL
  // NEGATIVE CONTROL: early-allocated store data fills are dropped.
  assign st_fill_valid_eff_c = 1'b0;
`else
  assign st_fill_valid_eff_c = st_fill_valid_c;
`endif

  always_ff @(posedge clk) begin
    if (rst || (sq_squash_valid && sq_squash_all)) begin
      for (int unsigned i = 0; i < CORE_SQ_N; i++) begin
        st_pend_v_q[i]    <= 1'b0;
        st_pend_has_q[i]  <= 1'b0;
        st_pend_id_q[i]   <= '0;
        st_pend_tag_q[i]  <= {CORE_TAG_W{1'b0}};
        st_pend_gen_q[i]  <= {CORE_IGEN_W{1'b0}};
        st_pend_data_q[i] <= {CORE_XLEN{1'b0}};
      end
    end else begin
      logic alloc_done_v;
      for (int unsigned i = 0; i < CORE_SQ_N; i++) begin
        if (st_pend_squashed_c[i]) begin
          st_pend_v_q[i]   <= 1'b0;
          st_pend_has_q[i] <= 1'b0;
        end else if (st_pend_v_q[i] && !st_pend_has_q[i] && st_pend_post_has_c[i]) begin
          st_pend_has_q[i]  <= 1'b1;
          st_pend_data_q[i] <= st_pend_post_data_c[i];
        end
      end
      if (st_fill_valid_eff_c && (sq_unused_fill_hit || sq_unused_fill_stale)) begin
        st_pend_v_q[st_fill_idx_c]   <= 1'b0;
        st_pend_has_q[st_fill_idx_c] <= 1'b0;
      end
      if (sq_alloc_valid && !disp_mem_data_valid && !sq_squash_valid) begin
        alloc_done_v = 1'b0;
        for (int unsigned i = 0; i < CORE_SQ_N; i++) begin
          if (!alloc_done_v && !st_pend_v_q[i]) begin
            alloc_done_v      = 1'b1;
            st_pend_v_q[i]    <= 1'b1;
            st_pend_has_q[i]  <= 1'b0;
            st_pend_id_q[i]   <= mosaic_uop_pkg::uop_id_t'(disp_mem_full_id);
            st_pend_tag_q[i]  <= disp_mem_data_tag;
            st_pend_gen_q[i]  <= disp_mem_data_gen;
          end
        end
      end
    end
  end

  mosaic_store_queue u_sq (
      .clk                  (clk),
      .rst                  (rst),
      .alloc_valid_i        (sq_alloc_valid),
      .alloc_ready_o        (sq_alloc_ready),
      .alloc_id_i           (disp_mem_full_id),
      .alloc_base_i         (disp_mem_base_pm),
      .alloc_imm_i          (disp_mem_imm_pm),
      .alloc_size_i         (sq_alloc_size),
      .alloc_addr_valid_i   (1'b1),
      .alloc_data_i         (disp_mem_data),
      .alloc_data_valid_i   (disp_mem_data_valid),
      .fill_valid_i         (st_fill_valid_eff_c),
      .fill_id_i            (st_fill_id_c),
      .fill_base_i          ({CORE_XLEN{1'b0}}),
      .fill_imm_i           ({CORE_XLEN{1'b0}}),
      .fill_addr_valid_i    (1'b0),
      .fill_data_i          (st_fill_data_c),
      .fill_data_valid_i    (1'b1),
      .fill_hit_o           (sq_unused_fill_hit),
      .fill_stale_o         (sq_unused_fill_stale),
      .commit_valid_i       (sq_commit_valid),
      .commit_id_i          (sq_commit_id),
      .commit_ok_o          (sq_commit_ok),
      .commit_stale_o       (sq_unused_commit_stale),
      .squash_valid_i       (sq_squash_valid),
      .squash_all_i         (sq_squash_all),
      .squash_from_index_i  (sq_squash_from),
      .squash_tail_index_i  (sq_squash_tail),
      .squash_gen_i         (sq_squash_gen),
      .o_drain_inflight     (sq_inflight),
      .drain_req_valid_o    (sq_drain_valid),
      .drain_req_ready_i    (sq_drain_ready),
      .drain_req_o          (sq_drain_req),
      .drain_rsp_valid_i    (sq_rsp_valid),
      .drain_rsp_ready_o    (sq_rsp_ready),
      .drain_rsp_i          (ep_rsp),
      .fwd_query_addr_i     (lq_query_addr),
      .fwd_query_size_i     (lq_query_size),
      .fwd_valid_o          (lq_query_valid),
      .fwd_data_o           (lq_query_data),
      .fwd_blocked_o        (lq_query_blocked),
      .o_count              (sq_count),
      .o_auth_cnt           (sq_auth_cnt),
      .o_occ                (sq_unused_occ),
      .o_entry_authorised   (sq_unused_entry_authorised),
      .o_alloc_ctr          (sq_alloc_ctr),
      .o_fill_ctr           (sq_unused_fill_ctr),
      .o_fill_stale_ctr     (sq_unused_fill_stale_ctr),
      .o_commit_ctr         (sq_commit_ctr),
      .o_commit_stale_ctr   (sq_commit_stale_ctr),
      .o_drain_ctr          (sq_drain_ctr),
      .o_fault_ctr          (sq_fault_ctr),
      .o_squash_ctr         (sq_squash_ctr),
      .o_squash_spared_ctr  (sq_spared_ctr),
      .o_last_fault_tval    (sq_unused_last_fault_tval),
      .o_last_fault_cause   (sq_unused_last_fault_cause),
      .o_last_fault_id      (sq_unused_last_fault_id),
      .o_entry_pay          (sq_entry_pay)
  );

  // ==========================================================================
  // 14a. The memory path's control: allocation, completion and authorisation
  // ==========================================================================
  // A load needs only its queue to have room. A store needs its queue to have
  // room *and* the completion path to be able to take its completion in the very
  // same cycle: the store's completion is offered as it is allocated and it has
  // no second one. A load result waiting in the writeback port takes precedence
  // over a store insert, because the load has already reached memory and its
  // completion is older work; the store simply waits a cycle, which costs
  // nothing but a stall the call site counts.
  // The insert bus carries the same identity width the cluster insert bus does
  // (the uop id without the hart field); p0 has one hart, so the full identity
  // is that field zero-extended -- the same rule every other producer in this
  // file uses.
  assign disp_mem_full_id = {CORE_HART_ID, disp_mem_id};

  // ------------------------------------------------------ the store fault check
  //
  // A store's address is known before it is allocated -- dispatch holds the
  // macro until its base operand and its payload are readable, and the address
  // is `base + imm`, which this file computes once, the same way the endpoint
  // computes it. So the two faults a store can take are decidable *before* the
  // store retires, and a precise trap needs exactly that: the store must not
  // have retired when its trap is taken, or mepc would name an instruction that
  // had already committed.
  //
  // The store queue cannot supply this. Its contract is "a store may reach
  // memory only when it is authorised *and* non-faulting", and the endpoint --
  // which owns the fault boundary for the accesses it performs -- only learns
  // about an access fault when the store *drains*, which is after retirement. So
  // the decision this file needs is not the drain's: it is "may this store be
  // allocated at all", and it is made here, from the same address and the same
  // configuration the platform's own rules come from.
  //
  // The rules are the platform's, from `config/memory/p0.json` through the
  // generated `mosaic_cfg_pkg.svh`: an access must lie inside one region, and
  // the region must be writable. boot_rom is readable and executable but not
  // writable; the test-harness window defines no writable register (the frozen
  // protocol's TOHOST and FROMHOST live in RAM); uart, clint and ram are
  // writable. The precedence is the endpoint's: misalignment is decided from the
  // address alone, before the map is consulted, so a misaligned store to an
  // unmapped page reports a misaligned store and not an access fault.
  //
  // A faulting store is *not* allocated into the store queue: its completion is
  // the fault, delivered on the same writeback port a load's fault uses, so the
  // ROB marks the entry exceptional exactly as it does for a load and the trap
  // controller takes it with the store's PC in mepc.
  // (STORE_OK/STORE_MISALIGN/STORE_ACCESS and store_fault_kind live in section 13b
  // above so the head-store physical check can call them before this point.)

  logic [CORE_XLEN-1:0] disp_store_addr;
  logic [1:0]           disp_store_fault;

  // ------------------------------------------- pointer masking on data (I-094)
  //
  // Supm/Ssnpm: when senvcfg.PMM selects a non-zero PMLEN, the CPU ignores the
  // upper PMLEN bits of the *effective address* of every explicit data access
  // (Zpm 17.1.2.2, 17.1.2.6): the transform sign-extends bit XLEN-PMLEN-1 for a
  // virtual address and zero-extends it for a physical one. The transform is
  // applied here, at the one point where the data effective address is formed
  // and handed to both queues, so the transformed value is the single value that
  // goes on to every downstream use -- translation (ptw_xl_va), permission and
  // PMA checks, store-to-load forwarding, the physical-address FIFO, and the
  // architectural trap value. The spec requires the *transformed* address in a
  // hardware CSR write ("pointer masking ... is applied for hardware writes to a
  // CSR (e.g., ... the transformed address to stval)", 17.1.2.6), which falls
  // out of masking the operand rather than masking late: every tval copy is
  // taken from these operands (lq_hold_tval_q, sq_pay* addr, disp_store_addr).
  //
  // Apply the *settings of the effective privilege mode*: eff_priv_c already
  // folds MPRV/MPP, so an M-mode access with MPRV=1 and MPP=U is masked as the
  // U-mode access it is. This profile implements Supm/Ssnpm only -- the U-mode
  // control in senvcfg.PMM (PMLEN 0 and 7; 00 and 10) -- and does not claim
  // Smnpm (menvcfg.PMM, S/HS) or Smmpm (mseccfg.PMM, M), so a non-U effective
  // privilege gets no transform. MXR is not consulted: it is an S-mode
  // permission modifier and is not "in effect" for a U-mode access, so it does
  // not suppress Supm/Ssnpm masking (Zpm 17.1.2.6).
  //
  // Instruction fetch and page-table walks are implicit accesses and are NOT
  // masked (Zpm 17.1.2.2, 17.1.2.6); they never flow through this point --
  // fetch drives fetch_next_pc and the PTW drives ptw_mem_addr directly.
  // The field position and PMLEN constants are declared with the memory path.
`ifdef MOSAIC_CORE_MUTANT_PMM_VEC_IGNORE
  // NEGATIVE CONTROL (vector path only): the vector LSU is handed PMM=00, so
  // scalar masking still works and only the vector case fails. CASE=
  // pointer_mask.supm_ssnpm's vector scenario names it.
  assign vec_pmm_i = 2'b00;
`else
  assign vec_pmm_i = csr_senvcfg[PMM_LSB +: 2];
`endif

  always_comb begin
    // base + imm is the effective address; it is carried as base alone with a
    // zero immediate so both queues and the early store check see one value.
    // mosaic_pkg::pmm_data_addr is the one ignore rule (Zpm 17.1.2.2), shared
    // with the vector path below.
    disp_mem_base_pm = mosaic_pkg::pmm_data_addr(
        disp_mem_base + disp_mem_imm,
        h_guest_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]
          ? h_guest_pmm : csr_senvcfg[PMM_LSB +: 2],
        h_guest_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] ||
          (eff_priv_c == mosaic_csr_pkg::MOSAIC_PRIV_U),
        h_guest_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]
          ? h_context_paged_c : xlate_active_c);
`ifdef MOSAIC_CORE_MUTANT_CBO_IGNORE_PMM
    // NEGATIVE CONTROL: a cache-block operation's effective address skips the
    // pointer-masking transform, so a CBO on a tagged address names the tagged
    // address instead of the one the program meant -- Zpm 17.1.2.6 lists CMO
    // among the accesses that must be transformed, and skipping it is how a
    // masked pointer becomes an out-of-region address. CASE=core.cbo_program's
    // pointer-masking phase names it.
    if (disp_mem_size[2]) disp_mem_base_pm = disp_mem_base + disp_mem_imm;
`endif
    disp_mem_imm_pm  = {CORE_XLEN{1'b0}};
  end

  assign disp_store_addr  = disp_mem_base_pm + disp_mem_imm_pm;
  // A cache-block operation is a store-class macro whose *size* field names the
  // operation (4..7), not a byte count, so `store_fault_kind`'s alignment test
  // (which is `1 << size`) must not be applied to it: cmo.adoc's
  // norm:no_addr_misaligned_excep says a CMO instruction never raises an
  // address-misaligned exception. What is still checked is the region of the
  // effective address: asking with a byte access gives `store_fault_kind`'s
  // region/writability answer with no alignment demand, so a CBO to an address
  // that lies in no region -- or in a region no store may write -- is a store
  // access fault here, at the same point and with the same precision as the
  // existing non-cacheable misaligned store, and never reaches the cache.
  //
  // The block's *uniformity* across the region is deliberately not tested: if
  // the PMP/PMA of a cache block differ across it the behaviour is UNSPECIFIED
  // (cmo.adoc norm:cbo_rsv), and the region of the effective address is the
  // permitted choice.
  assign disp_store_fault = disp_mem_size[2]
                            ? store_fault_kind(disp_store_addr, mosaic_pkg::SZ_BYTE)
                            : store_fault_kind(disp_store_addr, disp_mem_size);
  // The region check is a *physical* test, so with paging turned on it cannot be
  // made on the effective address: a valid Sv39 mapping may have a virtual
  // address that lands in no region at all. It is therefore made only when
  // translation is off; with translation on, misalignment is still decided here
  // (it is a property of the low offset bits and is unaffected by translation)
  // and the region/PMP decision moves to the store's commit boundary, where the
  // physical address is known.
  //
  // Zicclsm (RVA23U64): "misaligned loads and stores to main memory regions with
  // both the cacheability and coherence PMAs must be supported". A misaligned
  // non-atomic store to a cacheable region is therefore *performed* by the
  // endpoint below (split across the 8-byte window), not refused here. A
  // misaligned store to a non-cacheable region, and a misaligned atomic (which
  // Zicclsm does not cover -- its atomicity is the optional Zama16b), keep the
  // dispatch-time trap, so the precise-state trap the existing cases assert is
  // preserved. With translation on the physical address is not known here, so
  // the store is allowed to allocate and the endpoint decides on the translated
  // address -- the same deferral the region check above already makes for a
  // paged store.
  logic disp_store_misalign_ok;
`ifdef MOSAIC_CORE_MUTANT_TRAP_MISALIGN_STORE
  // NEGATIVE CONTROL: the Zicclsm exemption is removed, so a misaligned store
  // to cacheable main memory is refused at dispatch exactly as it was before
  // the clause was implemented. CASE=core.zicclsm_misaligned must fail on the
  // store's misaligned trap.
  assign disp_store_misalign_ok = 1'b0;
`else
  assign disp_store_misalign_ok = (disp_store_fault == STORE_MISALIGN) &&
      !(disp_mem_is_amo || disp_mem_is_lr || disp_mem_is_sc) &&
      (xlate_active_c || mosaic_cfg_pkg::mosaic_pa_cacheable(disp_store_addr));
`endif

  // HSV's address is a guest VA even while the CPU remains in HS/M. Its
  // legality and physical PMP/PMA checks are resolved at the precise head,
  // after guest translation, not against this virtual address at dispatch.
  assign disp_store_faults = disp_mem_valid && disp_mem_is_store &&
                             !h_guest_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] &&
                             (((disp_store_fault == STORE_MISALIGN) &&
                               !disp_store_misalign_ok) ||
                              ((disp_store_fault == STORE_ACCESS) && !xlate_active_c));

  // A store that faults takes the *completion* path and not the queue's: it is
  // never allocated into the store queue (the queue's contract is that only a
  // non-faulting store may reach memory) and its completion is the fault. A
  // store that does not fault takes the queue exactly as before.
  //
  // `fence_block_younger_c` is the FENCE/FENCE.I rule's younger-access block
  // (I-037): while a fence is staged, no memory macro is handed to a queue, so a
  // load or store younger than the fence cannot allocate until the fence has
  // retired. The refusal is here, at the one port both queues are fed from, so
  // "younger than the fence" is the same predicate for both.
  //
  // `!rob_flush_pulse` is the same rule for a redirect, and it closes a window
  // the queues cannot close themselves: their squash removes the entries
  // resident when it is applied, not one *inserted in that same cycle*. A macro
  // at the dispatch head is always younger than the redirecting instruction, so
  // it is dead work either way -- refusing the insert here means the queue never
  // holds an entry whose ROB slot the flush has already freed. Without it a
  // store inserted on the flush edge survives, is never authorised (its ROB
  // entry is gone) and blocks the queue head for ever; CASE=fence.code_and_data_order's
  // FENCE.I redirect is what exposed it.
  // An AMO, LR or SC is also refused while the atomic issue record is occupied
  // (I-039/I-040): at most one atomic macro is resident in the load queue, so
  // the record that carries its operation, operand and class can be a single
  // entry. An ordinary load is not refused -- it simply queues behind the
  // atomic, which is exactly the ordering the atomic needs.
  assign disp_mem_is_atomic = disp_mem_is_amo || disp_mem_is_lr || disp_mem_is_sc;
  assign amo_alloc_c = disp_mem_valid && disp_mem_is_atomic && disp_mem_ready;
  assign disp_mem_ready = !fence_block_younger_c && !rob_flush_pulse &&
      (disp_mem_is_store
      ? (disp_store_faults ? (lsu_wb_ready && !lq_result_valid)
                           : (sq_alloc_ready && (disp_mem_data_valid || st_pend_has_free_c) &&
                              lsu_wb_ready && !lq_result_valid))
      : (lq_alloc_ready && (!disp_mem_is_atomic || !amo_busy)));

  assign lq_alloc_valid  = disp_mem_valid && !disp_mem_is_store && disp_mem_ready;
  assign sq_alloc_valid  = disp_mem_valid &&  disp_mem_is_store && !disp_store_faults &&
                           disp_mem_ready;
  assign store_cmp_valid = disp_mem_valid &&  disp_mem_is_store && disp_mem_ready;

  // A store is complete when both its operands are captured: no register value,
  // no exception, just "this uop is done". Its identity is the ROB identity of
  // the macro, which is what the ROB's completion port matches on.
  always_comb begin
    store_wb_ev.id          = disp_mem_full_id;
    store_wb_ev.dst.tag     = {CORE_TAG_W{1'b0}};
    store_wb_ev.dst.gen     = {CORE_PGEN_W{1'b0}};
    store_wb_ev.dst.x0      = 1'b1;
    store_wb_ev.value_valid = 1'b0;
    store_wb_ev.value       = {CORE_XLEN{1'b0}};
    store_wb_ev.is_store    = 1'b1;
    store_wb_ev.is_load     = 1'b0;
    // The completion of a faulting store carries the fault and nothing else, so
    // the ROB marks the entry exceptional through the same path a load's fault
    // uses and the store never retires.
    store_wb_ev.exc.valid   = disp_store_faults;
    store_wb_ev.exc.cause   = (disp_store_fault == STORE_MISALIGN)
                              ? mosaic_pkg::EXC_STORE_MISALIGNED
                              : mosaic_pkg::EXC_STORE_ACCESS;
    store_wb_ev.exc.tval    = disp_store_addr;
  end

  // A load's completion carries the merged, sign-extended value the load queue
  // produced and the destination the entry carried with it.
  always_comb begin
    lq_wb_ev.id          = lq_result_id;
    lq_wb_ev.dst.tag     = lq_result_dst_tag;
    lq_wb_ev.dst.gen     = {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, lq_result_dst_gen};
    lq_wb_ev.dst.x0      = lq_result_dst_x0;
    lq_wb_ev.value_valid = !lq_result_dst_x0;
    // F/D (I-050) and Zfhmin (I-093): a narrow FP load's result is NaN-boxed on
    // the way into the f-register -- the load itself zero-extends, and the box
    // bits are set to all ones here (32 bits above an flw's word, 48 above an
    // flh's halfword). The predicate was recorded at the load's memory insert,
    // so a double load and an integer load are untouched.
`ifdef MOSAIC_CORE_MUTANT_FP_HALF_NOBOX
    // NEGATIVE CONTROL (I-093): an flh's 16-bit result is NOT NaN-boxed, so the
    // f-register holds a value the register-file rule itself would read back as
    // the canonical half NaN. CASE=core.zfhmin_program's "flh f1, 0(x9)" check
    // names it.
    lq_wb_ev.value       = (fp_load_box_mem[lq_result_id.rob_index] == 2'b01)
                           ? {32'hFFFF_FFFF, lq_result_data[31:0]}
                           : lq_result_data;
`else
    lq_wb_ev.value       = (fp_load_box_mem[lq_result_id.rob_index] == 2'b01)
                           ? {32'hFFFF_FFFF, lq_result_data[31:0]}
                           : (fp_load_box_mem[lq_result_id.rob_index] == 2'b10)
                           ? {48'hFFFF_FFFF_FFFF, lq_result_data[15:0]}
                           : lq_result_data;
`endif
    lq_wb_ev.exc.valid   = lq_result_fault;
    lq_wb_ev.exc.cause   = lq_result_cause;
    lq_wb_ev.exc.tval    = lq_result_tval;
    lq_wb_ev.is_store    = 1'b0;
    lq_wb_ev.is_load     = 1'b1;
  end

  assign lsu_wb_valid      = store_cmp_valid | lq_result_valid;
  assign lsu_wb_ev         = store_cmp_valid ? store_wb_ev : lq_wb_ev;
  assign lq_result_ready   = lsu_wb_ready && !store_cmp_valid;

  // ---------------------------------------------- authorisation and squash
  // Only a preflighted head store is authorised. The generic SQ array interface
  // is independent of this conservative core rule; unit users may commit more.
  // This core allocates one uop per macro, so every authorisation names uop zero.
`ifdef MOSAIC_CORE_MUTANT_STORE_PRECOMMIT
  logic precommit_c;
  logic [CORE_MEM_ID_W-1:0] sq_first_unauth_id;
  assign sq_first_unauth_id =
      sq_entry_pay[32'(sq_auth_cnt) * CORE_SQ_ENTRY_W + CORE_SQ_OFF_ID +: CORE_MEM_ID_W];
  assign precommit_c = (sq_count != sq_auth_cnt);
`endif
  for (genvar lane = 0; lane < CORE_RET_N; lane++) begin : g_store_commit_id
`ifdef MOSAIC_CORE_MUTANT_STORE_PRECOMMIT
    if (lane == 0) begin : g_precommit_id
      assign sq_commit_id[lane] = precommit_c ? sq_first_unauth_id :
          {CORE_HART_ID, rob_head_index[lane], rob_head_gen[lane], {CORE_UOP_W{1'b0}}};
    end else begin : g_ordinary_id
      assign sq_commit_id[lane] = {CORE_HART_ID, rob_head_index[lane], rob_head_gen[lane], {CORE_UOP_W{1'b0}}};
    end
`else
    assign sq_commit_id[lane] = {CORE_HART_ID, rob_head_index[lane], rob_head_gen[lane], {CORE_UOP_W{1'b0}}};
`endif
    if (lane > 0) begin : g_store_held
      assign sq_commit_valid[lane] = 1'b0;
    end
  end
`ifndef MOSAIC_CORE_MUTANT_STORE_PRECOMMIT
  assign sq_commit_valid[0] = rob_retire_ack[0] && desc_is_store[0];
`else
  assign sq_commit_valid[0] = (rob_retire_ack[0] && desc_is_store[0]) || precommit_c;
`endif

  // A redirect withdraws everything the recovery decided is dead. The whole
  // queue is the correct region here and is what the store queue is built for:
  // an authorised store that has not drained is *spared* by the watermark rule,
  // and head retirement authorises its store in the same cycle, leaving no
  // retired-but-unauthorised store for a whole-queue flush to lose. The region
  // inputs are driven with the redirecting branch's own identity (it is the ROB
  // head in the cycle the redirect is issued) rather than left dangling, so the
  // narrower rule is a one-line change the day the conservative recovery is
  // replaced and younger work really does sit in these queues.
  assign sq_squash_valid = redirect_valid;
  assign sq_squash_all   = 1'b1;
  assign sq_squash_from  = rob_head_index[0];
  assign sq_squash_tail  = rob_alloc_ptr;
  assign sq_squash_gen   = rob_head_gen[0];
  // Flush the load path on trap_decision (cycle C) rather than redirect_valid
  // (cycle C+1) so speculative loads behind a trapping head cannot enter u_lsu
  // on C and issue to dmem on C+1. Keep the pulse strictly 1 cycle wide per
  // trap so mosaic_lsu_endpoint cancels any unaccepted beat on C+1 without
  // holding mem_req_valid_o via flush_i.
  always_ff @(posedge clk) begin
    if (rst) lq_trap_flushed_q <= 1'b0;
    else     lq_trap_flushed_q <= trap_decision;
  end
  assign lq_flush        = trap_decision || (redirect_valid && !lq_trap_flushed_q);

  // A memory insert that was offered and not taken. Counted, because a stall
  // here is the only thing that can hold a memory macro in dispatch and the
  // number is the evidence that the back-pressure path was exercised.
  always_ff @(posedge clk) begin
    if (rst) begin
      mem_ins_stall_ctr <= 32'd0;
    end else if (disp_mem_valid && !disp_mem_ready) begin
      mem_ins_stall_ctr <= mem_ins_stall_ctr + 32'd1;
    end
  end

  assign o_mem_lq_alloc       = lq_alloc_ctr;
  assign o_mem_lq_issue       = lq_issue_ctr;
  assign o_mem_lq_done        = lq_done_ctr;
  assign o_mem_lq_blocked     = lq_blocked_ctr;
  assign o_mem_lq_fwd_bytes   = lq_fwd_byte_ctr;
  assign o_mem_lq_mem_bytes   = lq_mem_byte_ctr;
  assign o_mem_lq_fault       = lq_fault_ctr;
  assign o_mem_lq_query_mismatch = lq_mismatch_ctr;
  assign o_mem_lq_occupied    = 32'(lq_count);
  assign o_mem_sq_alloc       = sq_alloc_ctr;
  assign o_mem_sq_commit      = sq_commit_ctr;
  assign o_mem_sq_commit_stale= sq_commit_stale_ctr;
  assign o_mem_sq_drain       = sq_drain_ctr;
  assign o_mem_sq_squash      = sq_squash_ctr;
  assign o_mem_sq_spared      = sq_spared_ctr;
  assign o_mem_sq_occupied    = 32'(sq_count);
  assign o_mem_sq_auth        = 32'(sq_auth_cnt);
  assign o_mem_sq_fault       = sq_fault_ctr;
  assign o_mem_lsu_txn        = lsu_txn_ctr;
  assign o_mem_lsu_misaligned = lsu_misaligned_ctr;
  assign o_mem_lsu_access_fault = lsu_access_fault_ctr;
  // "A transaction is outstanding" now means the whole path, not only the
  // endpoint (I-038): a device access taken into the serializer's register is
  // outstanding before the endpoint accepts it, and the FENCE/FENCE.I rule above
  // uses the same conjunction.
  assign o_mem_lsu_busy       = !mem_path_idle;
  assign o_mem_ins_stall      = mem_ins_stall_ctr;
  assign o_mem_squash_valid   = sq_squash_valid;


  // ==========================================================================
  // 15. Core-level evidence
  // ==========================================================================

  // Per-cluster evidence: one entry per elaborated cluster. The unpacked array
  // copies are whole-object assignments, so no cluster's counters are folded
  // into another's slot and no slot exists without an instance behind it.
  assign o_c_count       = c_count;
  assign o_c_grant_valid = c_grant_valid;
  assign o_c_grant_uop   = c_grant_uop;
  assign o_c_alu_ctr     = c_alu_ctr;
  assign o_c_branch_ctr  = c_br_ctr;
  assign o_muldiv_ctr    = md_ctr;

  // The IQ occupancy the mean-depth case reports, summed over the clusters.
  logic [31:0] c_count_sum;
  always_comb begin
    c_count_sum = 32'd0;
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++)
      c_count_sum = c_count_sum + c_count[c];
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      iq_occ_sum      <= 32'd0;
      iqueue_occ_sum  <= 32'd0;
      barrier_ctr     <= 32'd0;
      fetch_rsp_ctr   <= 32'd0;
      fetch_req_ctr   <= 32'd0;
      recover_ctr     <= 32'd0;
    end else begin
      iq_occ_sum     <= iq_occ_sum + c_count_sum;
      iqueue_occ_sum <= iqueue_occ_sum +
                        {{(32-CORE_DBUF_CNT_W){1'b0}}, dbuf_occupancy};
      if (br_inflight | wfi_halt) barrier_ctr <= barrier_ctr + 32'd1;
      if (fetch_rsp_live)   fetch_rsp_ctr <= fetch_rsp_ctr + 32'd1;
      if (ic_cpu_req_valid && ic_cpu_req_ready) fetch_req_ctr <= fetch_req_ctr + 32'd1;
      if (recovering)       recover_ctr   <= recover_ctr + 32'd1;
    end
  end
  assign o_free_count   = ren_free_count;
  // rename's own boundary report: `speculative map == committed map`. The
  // barrier recovery claims this holds whenever the machine has no unretired
  // register-writer, and in particular at every redirect; the case asserts it
  // there rather than taking the claim on faith.
  assign o_rename_boundary = ren_ckpt_committed;
  assign o_redirect_valid  = redirect_valid;
  assign o_redirect_pc     = redirect_pc;
  assign o_fetch_pc        = fetch_pc_q;
  assign o_squash_acc_ctr  = squash_acc_ctr;
  assign o_ckpt_ctr        = ckpt_ctr;

  always_comb begin
    o_dbg_redir_bundle = {CORE_REDIR_DBG_W{1'b0}};
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      o_dbg_redir_bundle[c*CORE_RDW_WIN + 0] = c_redir_valid[c];
      o_dbg_redir_bundle[c*CORE_RDW_WIN + 1] = c_redir_taken[c];
      o_dbg_redir_bundle[c*CORE_RDW_WIN + 2 +: CORE_IDX_W] = c_redir_idx[c];
      o_dbg_redir_bundle[c*CORE_RDW_WIN + 2 + CORE_IDX_W +: CORE_RGEN_W] =
          c_redir_gen[c];
    end
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 0] = rob_head_valid[0];
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 1] = rob_retire_ack[0];
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 2 +: CORE_IDX_W] =
        rob_head_index[0];
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 2 + CORE_IDX_W +: CORE_RGEN_W] =
        rob_head_gen[0];
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 2 + CORE_IDX_W + CORE_RGEN_W + 0] =
        redir_act_valid;
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 2 + CORE_IDX_W + CORE_RGEN_W + 1] =
        redir_act_taken;
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 2 + CORE_IDX_W + CORE_RGEN_W + 2] =
        br_inflight | wfi_halt;
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 2 + CORE_IDX_W + CORE_RGEN_W + 3] =
        recovering;
    o_dbg_redir_bundle[CORE_RDW_WIN*CORE_CLUSTERS + 6 + CORE_IDX_W + CORE_RGEN_W +: CORE_OCC_W] =
        rob_occupied;
  end
  assign o_dbg_fetch_state = fetch_dbg_state;

  assign o_squash_underflow_ctr = squash_under_ctr;
  assign o_squash_not_committed_ctr = squash_nc_ctr;
  assign o_journal_overflow_ctr = journal_ovf_ctr;
  assign o_rob_occupied = 32'(rob_occupied);
  assign o_rob_free     = 32'(rob_free_rob);
  assign o_desc_live    = desc_live_ctr;
  assign o_wb_wr_ctr    = wb_wr_ctr;
  assign o_wb_wake_ctr  = wb_wake_ctr;
  assign o_wb_stale_ctr = wb_stale_ctr;
  assign o_wb_dup_ctr   = wb_dup_ctr;
  assign o_wb_collision_ctr = wb_collision_ctr;
  assign o_wb_drop_ctr  = wb_drop_ctr;

  always_ff @(posedge clk) begin
    if (rst) begin
      commit_ctr     <= 32'd0;
      redirect_ctr   <= 32'd0;
      recovering_ctr <= 32'd0;
      cycle_ctr      <= 32'd0;
      squash_under_ctr <= 32'd0;
      squash_nc_ctr    <= 32'd0;
      journal_ovf_ctr  <= 32'd0;
      squash_acc_ctr   <= 32'd0;
      ckpt_ctr         <= 32'd0;
    end else begin
      cycle_ctr      <= cycle_ctr + 32'd1;
      commit_ctr     <= commit_ctr + 32'(retire_count);
      redirect_ctr   <= redirect_ctr + {31'd0, redirect_valid};
      recovering_ctr <= recovering_ctr + {31'd0, recovering};
      squash_under_ctr <= squash_under_ctr + {31'd0, ren_squash_underflow};
      squash_nc_ctr    <= squash_nc_ctr + {31'd0, ren_squash_not_committed};
      journal_ovf_ctr  <= journal_ovf_ctr + {31'd0, ren_journal_overflow};
      squash_acc_ctr   <= squash_acc_ctr + {31'd0, ren_squash_accepted};
      ckpt_ctr         <= ckpt_ctr + {31'd0, ren_ckpt_valid};
    end
  end

  assign o_dbg_deliver_valid = fetch_out_valid;
  assign o_dbg_deliver_pc    = fetch_out_pc;
  assign o_dbg_deliver_bits  = fetch_deliv_bits;
  assign o_dbg_head_valid    = rob_head_valid[0];
  assign o_dbg_head_complete = rob_head_complete[0];
  assign o_dbg_head_index    = rob_head_index[0];
  assign o_dbg_head_pc       = rob_head_pc[0];
  assign o_dbg_desc_rd       = desc_rd;
  assign o_dbg_alloc_ctr     = disp_alloc_ctr;
  assign o_dbg_alloc_lane_ctr = disp_alloc_lane_ctr;
  assign o_dbg_group_ctr     = disp_group_ctr;
  assign o_dbg_insert_group_ctr = disp_insert_group_ctr;
  assign o_dbg_disp_occ_sum  = disp_occ_sum;
  assign o_dbg_iq_occ_sum    = iq_occ_sum;
  assign o_dbg_iqueue_occ_sum = iqueue_occ_sum;
  assign o_dbg_barrier_ctr   = barrier_ctr;
  assign o_dbg_group_offer_ctr = disp_group_offer_ctr;
  assign o_dbg_prefix_eligible_ctr = disp_prefix_eligible_ctr;
  assign o_dbg_fetch_rsp_ctr  = fetch_rsp_ctr;
  assign o_dbg_fetch_req_ctr  = fetch_req_ctr;
  assign o_dbg_recover_ctr    = recover_ctr;
  assign o_dbg_ins_ctr       = disp_ins_ctr;

  // ---------------------------------------------------------------- PMU (I-076)
  // The uop conservation triple, summed over the elaborated clusters. Each
  // cluster's own IQ exports `ins_total == grant_total + kill_total + count`;
  // summing every cluster preserves it, so `o_pmu_uop_insert_ctr` equals issue
  // + kill + the sum of o_c_count at every instant. The counter is a register
  // in mosaic_iq, not a pulse count re-derived here, so it cannot be one value
  // behind the state it names.
  always_comb begin
    o_pmu_uop_insert_ctr = 32'd0;
    o_pmu_uop_issue_ctr  = 32'd0;
    o_pmu_uop_kill_ctr   = 32'd0;
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      o_pmu_uop_insert_ctr = o_pmu_uop_insert_ctr + c_ins_total[c];
      o_pmu_uop_issue_ctr  = o_pmu_uop_issue_ctr  + c_grant_total[c];
      o_pmu_uop_kill_ctr   = o_pmu_uop_kill_ctr   + c_kill_total[c];
    end
  end

  // The Zihpm event increments (I-076). One bit per implemented hpmcounter:
  // bit0 -> hpmcounter3 (L1D request hit), bit1 -> hpmcounter4 (L1D request
  // miss), bit2 -> hpmcounter5 (L1D line fill), bit3 -> hpmcounter6 (L1D dirty
  // writeback), bit4 -> hpmcounter7 (L1I fetch miss). The same pulses advance
  // the debug counters below, so the CSR-visible counter and the debug counter
  // cannot disagree about the event. config/pmu/p1.json is the record of the
  // mapping and of why each event landed on its counter.
  `ifdef MOSAIC_PMU_MUTANT_HPM_UNWIRED
    // NEGATIVE CONTROL (I-076): the event pulses are disconnected from the CSR
    // file, so every implemented hpmcounter stays at its reset value while the
    // debug counters still advance. CASE=pmu.zihpm_counts must fail on the
    // first read-back. tools/run_zihpm_controls.py builds this from an empty
    // directory and requires exit 1 with a named first failure.
    assign cnt_hpm_i = 5'd0;
  `else
    assign cnt_hpm_i = {ic_miss_p, dc_wb_p, dc_refill_p, dc_miss_p, dc_hit_p};
  `endif

  always_ff @(posedge clk) begin
    if (rst) begin
      pmu_dcache_hit_ctr    <= 32'd0;
      pmu_dcache_miss_ctr   <= 32'd0;
      pmu_dcache_refill_ctr <= 32'd0;
      pmu_dcache_wb_ctr     <= 32'd0;
      pmu_icache_miss_ctr   <= 32'd0;
    end else begin
      pmu_dcache_hit_ctr    <= pmu_dcache_hit_ctr    + {31'd0, dc_hit_p};
      pmu_dcache_miss_ctr   <= pmu_dcache_miss_ctr   + {31'd0, dc_miss_p};
      pmu_dcache_refill_ctr <= pmu_dcache_refill_ctr + {31'd0, dc_refill_p};
      pmu_dcache_wb_ctr     <= pmu_dcache_wb_ctr     + {31'd0, dc_wb_p};
      pmu_icache_miss_ctr   <= pmu_icache_miss_ctr   + {31'd0, ic_miss_p};
    end
  end

  `ifdef MOSAIC_PMU_MUTANT_DOUBLE_COMMIT
    // NEGATIVE CONTROL for CASE=pmu.trace_accounting: a squashed/replayed uop is
    // counted as though it retired. Every redirect adds one to the committed
    // count, so the counter no longer equals the retired-instruction trace the
    // case derives by hand. tools/run_pmu_controls.py builds this from an empty
    // directory and requires exit 1 with a named first failure.
    logic [31:0] pmu_commit_mutant_ctr;
    always_ff @(posedge clk) begin
      if (rst) pmu_commit_mutant_ctr <= 32'd0;
      else pmu_commit_mutant_ctr <= commit_ctr + redirect_ctr;
    end
    assign o_commit_ctr = pmu_commit_mutant_ctr;
  `else
    assign o_commit_ctr = commit_ctr;
  `endif
  assign o_pmu_dcache_txn_ctr    = dc_cpu_txn;
  assign o_pmu_dcache_hit_ctr    = pmu_dcache_hit_ctr;
  assign o_pmu_dcache_miss_ctr   = pmu_dcache_miss_ctr;
  assign o_pmu_dcache_refill_ctr = pmu_dcache_refill_ctr;
  assign o_pmu_dcache_wb_ctr     = pmu_dcache_wb_ctr;
  assign o_pmu_icache_miss_ctr   = pmu_icache_miss_ctr;
  // The readiness state the stall diagnosis reads: rename's map, its per-tag
  // allocation validity (the same vector dispatch folds from) and its per-tag
  // writeback-done bits.
  assign o_dbg_gen_valid     = ren_gen_valid;

  assign o_redirect_ctr  = redirect_ctr;
  assign o_recovering_ctr= recovering_ctr;
  assign o_cycle_ctr     = cycle_ctr;

  // ==========================================================================
  // 17. Unconventional Microarchitecture Subsystems (Wave 2/3 Equal-Resource)
  // ==========================================================================
  // Strictly isolated behind equal-resource configuration inputs:
  //   * unconv_lt_en_i     -> B1 (L/T Classifier + Tile-RC + Dataflow Fusion)
  //   * unconv_mpp_en_i    -> B2 (MPP Gate + IMC + Preview Token + Tile-L0)
  //   * unconv_shadow_en_i -> B3 (Shadow DVR speculative prefetch slice)
  //   * unconv_vrep_en_i   -> B4a (Vector Closed-Form Representation Engine)
  //   * unconv_bctrl_en_i  -> B4b (Hysteresis Bottleneck Mode Controller)
  //   * unconv_spec_off_i  -> Emergency safety off-switch for B2/B3 preview/shadow
  // When disabled, every architectural register, memory write, trap, CSR, and
  // dmem arbitration beat is 100% bit-identical to baseline.

  /* verilator lint_off PINCONNECTEMPTY */

  localparam int unsigned UC_PRF_TAG_W = (CORE_PRF_N <= 1) ? 1 : $clog2(CORE_PRF_N);
  localparam int unsigned UC_CLUS_W    = (CORE_CLUSTERS <= 1) ? 1 : $clog2(CORE_CLUSTERS);

  logic uc_b3_en_c;
  assign uc_b2_en_c = unconv_mpp_en_i && !unconv_spec_off_i;
  assign uc_b3_en_c = unconv_shadow_en_i && !unconv_spec_off_i && !csr_v && !csr_v_xl;

  // Edge tracking & security generation counters
  logic        uc_b2_en_q;
  logic        uc_b2_en_fall_c;
  logic [15:0] uc_perm_gen_q, uc_line_ver_q;
  logic [15:0] uc_l0_ver_q, uc_l0_inst_gen_q, uc_l0_owner_gen_q;
  logic        uc_l0_wrap_flush_c;
  logic [7:0]  uc_rc_owner_gen_q;
  logic [15:0] uc_fetch_occ_id_q;
  logic [7:0]  uc_ctx_gen_q;

  assign uc_b2_en_fall_c   = uc_b2_en_q && !uc_b2_en_c;
  assign uc_l0_wrap_flush_c = (uc_l0_ver_q >= 16'hFFFE) ||
                              (uc_l0_inst_gen_q >= 16'hFFFE) ||
                              (uc_l0_owner_gen_q >= 16'hFFFE) ||
                              (uc_perm_gen_q >= 16'hFFFE);

  // Shared core condition summaries across unpacked arrays
  logic uc_ret_any_c, uc_rob_alloc_ok0_c, uc_ren_exhaust_any_c;
  logic [3:0] uc_grant_ones_c;
  logic uc_iq_stall_any_c, uc_iq_empty_all_c;
  always_comb begin
    uc_ret_any_c         = 1'b0;
    uc_rob_alloc_ok0_c   = rob_alloc_ok[0];
    uc_ren_exhaust_any_c = 1'b0;
    uc_grant_ones_c      = 4'd0;
    uc_iq_stall_any_c    = 1'b0;
    uc_iq_empty_all_c    = 1'b1;
    for (int unsigned l = 0; l < CORE_RET_N; l++) begin
      if (ret_req[l] && rob_retire_ack[l]) uc_ret_any_c = 1'b1;
    end
    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      if (ren_alloc_exhausted[a]) uc_ren_exhaust_any_c = 1'b1;
    end
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      if (c_grant_valid[c]) uc_grant_ones_c = uc_grant_ones_c + 4'd1;
      if (c_ins_valid[c] && !c_ins_ready[c]) uc_iq_stall_any_c = 1'b1;
      if (c_count[c] != 32'd0) uc_iq_empty_all_c = 1'b0;
    end
  end

  // Per-ROB-slot non-architectural observation metadata (for validated training & B1)
  logic [63:0] uc_rob_pc_mem   [0:CORE_ROB_N-1];
  logic [31:0] uc_rob_insn_mem [0:CORE_ROB_N-1];
  logic        uc_rob_rvc_mem  [0:CORE_ROB_N-1];
  logic [63:0] uc_rob_va_mem   [0:CORE_ROB_N-1];
  logic        uc_rob_load_mem [0:CORE_ROB_N-1];

  // Committed scalar register snapshot (mirror of architectural retire writebacks)
  logic [63:0] uc_arch_regs_q [0:31];

  always_ff @(posedge clk) begin
    if (rst) begin
      uc_b2_en_q         <= 1'b0;
      uc_perm_gen_q      <= 16'd1;
      uc_line_ver_q      <= 16'd1;
      uc_l0_ver_q        <= 16'd1;
      uc_l0_inst_gen_q   <= 16'd1;
      uc_l0_owner_gen_q  <= 16'd1;
      uc_rc_owner_gen_q  <= 8'd1;
      uc_fetch_occ_id_q  <= 16'd1;
      uc_ctx_gen_q       <= 8'd1;
      for (int i = 0; i < CORE_ROB_N; i++) begin
        uc_rob_pc_mem[i]   <= 64'd0;
        uc_rob_insn_mem[i] <= 32'd0;
        uc_rob_rvc_mem[i]  <= 1'b0;
        uc_rob_va_mem[i]   <= 64'd0;
        uc_rob_load_mem[i] <= 1'b0;
      end
      for (int i = 0; i < 32; i++) begin
        uc_arch_regs_q[i] <= 64'd0;
      end
    end else begin
      uc_b2_en_q <= uc_b2_en_c;
      if (iq_push_valid) uc_fetch_occ_id_q <= uc_fetch_occ_id_q + 16'd1;

      if (uc_l0_wrap_flush_c) begin
        uc_perm_gen_q     <= 16'd1;
        uc_l0_ver_q       <= 16'd1;
        uc_l0_inst_gen_q  <= 16'd1;
        uc_l0_owner_gen_q <= 16'd1;
        if (tlb_satp_write || tlb_sfence_valid || csr_we ||
            trap_decision || csr_mret_valid || csr_sret_commit) begin
          uc_ctx_gen_q <= uc_ctx_gen_q + 8'd1;
        end
      end else begin
        if (tlb_satp_write || tlb_sfence_valid || csr_we ||
            trap_decision || csr_mret_valid || csr_sret_commit) begin
          uc_perm_gen_q <= uc_perm_gen_q + 16'd1;
          uc_ctx_gen_q  <= uc_ctx_gen_q + 8'd1;
        end
        if (loc_fence_valid_c || uc_b2_en_fall_c) begin
          uc_l0_ver_q <= uc_l0_ver_q + 16'd1;
        end
        if (tlb_satp_write || tlb_sfence_valid || trap_decision ||
            csr_mret_valid || csr_sret_commit) begin
          uc_l0_owner_gen_q <= uc_l0_owner_gen_q + 16'd1;
        end
        if (loc_fence_valid_c || uc_b2_en_fall_c || tlb_satp_write || tlb_sfence_valid ||
            csr_we || trap_decision || csr_mret_valid || csr_sret_commit) begin
          uc_l0_inst_gen_q <= uc_l0_inst_gen_q + 16'd1;
        end
      end
      if ((ep_mem_req_valid && ep_mem_req_ready && (ep_mem_req.we || ep_mem_req.amo)) ||
          (vec_mem_req_valid && vec_mem_req_ready && vec_mem_req_we) ||
          ext_write_valid || loc_fence_valid_c || (ser_take_c && ser_is_amo_c)) begin
        uc_line_ver_q <= uc_line_ver_q + 16'd1;
      end
      if (tlb_satp_write || tlb_sfence_valid) begin
        uc_rc_owner_gen_q <= uc_rc_owner_gen_q + 8'd1;
      end

      for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
        if (desc_wr_valid[a]) begin
          uc_rob_pc_mem[desc_wr_index[a]]   <= dbuf_pc[a];
          uc_rob_insn_mem[desc_wr_index[a]] <= desc_wr_insn[a];
          uc_rob_rvc_mem[desc_wr_index[a]]  <= (desc_wr_len[a] == 3'd2);
          uc_rob_load_mem[desc_wr_index[a]] <= 1'b0;
        end
      end
      if (disp_mem_valid && disp_mem_ready && !disp_mem_is_store &&
          !disp_mem_is_amo && !disp_mem_is_lr && !disp_mem_is_sc) begin
        uc_rob_va_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]   <= disp_mem_base_pm + disp_mem_imm_pm;
        uc_rob_load_mem[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]] <= 1'b1;
      end
      if (rob_flush_pulse) begin
        for (int i = 0; i < CORE_ROB_N; i++) begin
          uc_rob_load_mem[i] <= 1'b0;
        end
      end

      for (int unsigned l = 0; l < CORE_RET_N; l++) begin
        if (ev_valid[l] && !ev_trap[l] && ev_reg_we[l]) begin
          logic [4:0] ret_rd_v;
          ret_rd_v = ev_rd[l*CORE_RD_W +: 5];
          if (ret_rd_v != 5'd0) begin
            uc_arch_regs_q[ret_rd_v] <= ev_value[l*CORE_XLEN +: CORE_XLEN];
          end
        end
      end
    end
  end

  // Forward declarations of B4 control budget wires consumed by B1/B2/B3
  logic [1:0] uc_bctrl_lt_bias_w;
  logic [3:0] uc_bctrl_mpp_budget_w;
  logic [3:0] uc_bctrl_shadow_cap_w;
  logic [3:0] uc_bctrl_vec_quota_w;

  // --------------------------------------------------------------------------
  // B1.1: Criticality-aware L/T Classifier (mosaic_lt_classifier)
  // --------------------------------------------------------------------------
  logic [CORE_CLUSTERS-1:0]     uc_lt_cap_mask_c, uc_lt_owner_mask_c, uc_lt_credit_mask_c, uc_lt_is_t_mask_c;
  logic [CORE_CLUSTERS*4-1:0]   uc_lt_occ_c;
  logic [UC_CLUS_W-1:0]         uc_wb_clus_c;

  always_comb begin
    uc_wb_clus_c = '0;

    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      if (core_wb_prod_valid[c] && core_wb_prod_ready[c]) begin
        uc_wb_clus_c = UC_CLUS_W'(c);
      end
      uc_lt_cap_mask_c[c]    = 1'b1;
      uc_lt_owner_mask_c[c]  = 1'b1;
      uc_lt_credit_mask_c[c] = c_ins_ready[c];
      uc_lt_is_t_mask_c[c]   = (CORE_CLUSTERS > 1) ? (c == (CORE_CLUSTERS - 1)) : 1'b0;
      uc_lt_occ_c[c*4 +: 4]  = (c_count[c] > 32'd15) ? 4'd15 : c_count[c][3:0];
    end
    if (disp_head_valid &&
        ((disp_head_class == mosaic_uop_pkg::UOP_MULDIV) ||
         (disp_head_class == mosaic_uop_pkg::UOP_FP))) begin
      for (int unsigned c = 1; c < CORE_CLUSTERS; c++) begin
        uc_lt_cap_mask_c[c] = 1'b0;
      end
    end
    if (unconv_bctrl_en_i && (uc_bctrl_lt_bias_w == 2'd1) && (CORE_CLUSTERS > 1)) begin
      uc_lt_owner_mask_c[CORE_CLUSTERS-1] = 1'b0;
    end else if (unconv_bctrl_en_i && (uc_bctrl_lt_bias_w == 2'd2) && (CORE_CLUSTERS > 1)) begin
      uc_lt_owner_mask_c[0] = 1'b0;
    end
  end

  logic        uc_lt_mem_hint_valid_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0]  uc_lt_mem_hint_tile_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [31:0] uc_lt_l_cnt_w, uc_lt_t_cnt_w;

  mosaic_lt_classifier #(
      .NUM_CLUSTERS     (CORE_CLUSTERS),
      .PRF_ENTRIES      (CORE_PRF_N),
      .PRF_GEN_W        (CORE_IGEN_W),
      .AGE_W            (16),
      .AGE_ESCAPE_MAX   (8),
      .T_MIN_RESERVE    (1),
      .CRIT_TBL_ENTRIES (64),
      .OCC_W            (4),
      .TTL_W            (4)
  ) u_uc_lt_classifier (
      .clk                  (clk),
      .rst_n                (~rst),
      .flush_i              (redirect_valid || !unconv_lt_en_i),
      .ctx_change_i         (tlb_satp_write || tlb_sfence_valid),
      .req_valid_i          (unconv_lt_en_i && disp_head_fire),
      .req_pc_i             (disp_head_pc),
      .req_is_vec_i         (vec_block),
      .req_is_long_lat_i    ((disp_head_class == mosaic_uop_pkg::UOP_MULDIV) ||
                             (disp_head_class == mosaic_uop_pkg::UOP_FP)),
      .req_is_mem_i         ((disp_head_class == mosaic_uop_pkg::UOP_LOAD) ||
                             (disp_head_class == mosaic_uop_pkg::UOP_STORE)),
      .req_rs1_valid_i      (disp_head_s1_v),
      .req_rs1_tag_i        (UC_PRF_TAG_W'(disp_head_s1_tag)),
      .req_rs1_gen_i        (disp_head_s1_gen),
      .req_rs2_valid_i      (disp_head_s2_v),
      .req_rs2_tag_i        (UC_PRF_TAG_W'(disp_head_s2_tag)),
      .req_rs2_gen_i        (disp_head_s2_gen),
      .uop_age_i            (disp_head_age),
      .capability_mask_i    (uc_lt_cap_mask_c),
      .owner_mask_i         (uc_lt_owner_mask_c),
      .credit_avail_mask_i  (uc_lt_credit_mask_c),
      .cluster_is_t_mask_i  (uc_lt_is_t_mask_c),
      .cluster_occ_i        (uc_lt_occ_c),
      .mem_hint_valid_i     (unconv_lt_en_i && uc_lt_mem_hint_valid_q),
      .mem_hint_cluster_i   (UC_CLUS_W'(uc_lt_mem_hint_tile_q)),
      .mem_hint_ttl_i       (4'd8),
      .wb_valid_i           (unconv_lt_en_i && (ren_wb_valid || ren_wb1_valid)),
      .wb_tag_i             (UC_PRF_TAG_W'(ren_wb_valid ? ren_wb_tag : ren_wb1_tag)),
      .wb_gen_i             (ren_wb_valid ? ren_wb_gen : ren_wb1_gen),
      .wb_cluster_i         (uc_wb_clus_c),
      .wb_durable_i         (1'b1),
      .reuse_i              (unconv_lt_en_i && ren_alloc_new_valid[0]),
      .reuse_tag_i          (UC_PRF_TAG_W'(ren_new_tag[0])),
      .train_valid_i        (unconv_lt_en_i && rob_head_valid[0] && (dc_miss_p || lq_blocked_ctr[0])),
      .train_pc_i           (rob_head_pc[0]),
      .train_stalled_i      (dc_miss_p || (lq_inflight_count != '0)),
      .legal_o              (uc_lt_legal_w),
      .elig_mask_o          (),
      .path_class_o         (),
      .dst_cluster_o        (uc_lt_dst_cluster_w),
      .criticality_o        (),
      .age_escape_o         (),
      .rs1_prov_hit_o       (),
      .rs2_prov_hit_o       (),
      .best_score_o         (),
      .o_l_grant_ctr_o      (uc_lt_l_cnt_w),
      .o_t_grant_ctr_o      (uc_lt_t_cnt_w),
      .o_illegal_ctr_o      (),
      .o_escape_ctr_o       (),
      .o_prov_stale_rej_ctr_o()
  );
  assign o_unconv_lt_l_cnt = unconv_lt_en_i ? uc_lt_l_cnt_w : 32'd0;
  assign o_unconv_lt_t_cnt = unconv_lt_en_i ? uc_lt_t_cnt_w : 32'd0;

  // --------------------------------------------------------------------------
  // B1.2: Per-Tile Local Register Cache (mosaic_tile_rc)
  // --------------------------------------------------------------------------
  logic                    uc_rc_ack_valid_q;
  logic [CORE_TAG_W-1:0]   uc_rc_ack_tag_q;
  logic [CORE_IGEN_W-1:0]  uc_rc_ack_gen_q;
  logic                    uc_rc_recycle_valid_q;
  logic [CORE_TAG_W-1:0]   uc_rc_recycle_tag_q;
  logic                    uc_rc_recycle_pend_q;
  logic [CORE_TAG_W-1:0]   uc_rc_recycle_pend_tag_q;
  logic [31:0]             uc_rc_hit_cnt_w, uc_rc_miss_cnt_w;

  logic                    uc_rc_fill_valid_c;
  logic [CORE_TAG_W-1:0]   uc_rc_fill_tag_c;
  logic [CORE_IGEN_W-1:0]  uc_rc_fill_gen_c;
  logic [CORE_XLEN-1:0]    uc_rc_fill_val_c;
  assign uc_rc_fill_valid_c = o_wb_pub_valid || o_wb_pub1_valid;
  assign uc_rc_fill_tag_c   = o_wb_pub_valid ? ren_wb_tag     : ren_wb1_tag;
  assign uc_rc_fill_gen_c   = o_wb_pub_valid ? ren_wb_gen     : ren_wb1_gen;
  assign uc_rc_fill_val_c   = o_wb_pub_valid ? o_wb_pub_value : o_wb_pub1_value;

  always_ff @(posedge clk) begin
    if (rst || !unconv_lt_en_i || redirect_valid) begin
      uc_rc_ack_valid_q        <= 1'b0;
      uc_rc_ack_tag_q          <= '0;
      uc_rc_ack_gen_q          <= '0;
      uc_rc_recycle_valid_q    <= 1'b0;
      uc_rc_recycle_tag_q      <= '0;
      uc_rc_recycle_pend_q     <= 1'b0;
      uc_rc_recycle_pend_tag_q <= '0;
    end else begin
      logic                  r_first_v, r_second_v;
      logic [CORE_TAG_W-1:0] r_first_t, r_second_t;
      r_first_v  = 1'b0;
      r_first_t  = '0;
      r_second_v = 1'b0;
      r_second_t = '0;
      for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
        if (ren_alloc_new_valid[a]) begin
          if (!r_first_v) begin
            r_first_v = 1'b1;
            r_first_t = ren_new_tag[a];
          end else if (!r_second_v) begin
            r_second_v = 1'b1;
            r_second_t = ren_new_tag[a];
          end
        end
      end

      uc_rc_ack_valid_q <= uc_rc_fill_valid_c;
      uc_rc_ack_tag_q   <= uc_rc_fill_tag_c;
      uc_rc_ack_gen_q   <= uc_rc_fill_gen_c;
      if (r_first_v) begin
        uc_rc_recycle_valid_q <= 1'b1;
        uc_rc_recycle_tag_q   <= r_first_t;
        if (r_second_v) begin
          uc_rc_recycle_pend_q     <= 1'b1;
          uc_rc_recycle_pend_tag_q <= r_second_t;
        end
      end else if (uc_rc_recycle_pend_q) begin
        uc_rc_recycle_valid_q <= 1'b1;
        uc_rc_recycle_tag_q   <= uc_rc_recycle_pend_tag_q;
        uc_rc_recycle_pend_q  <= 1'b0;
      end else begin
        uc_rc_recycle_valid_q <= 1'b0;
      end
    end
  end

  mosaic_tile_rc #(
      .ENTRIES     (16),
      .HART_W      (2),
      .PRF_TAG_W   (CORE_TAG_W),
      .PRF_GEN_W   (CORE_IGEN_W),
      .OWNER_GEN_W (8),
      .DATA_W      (64),
      .HOLD_W      (4)
  ) u_uc_tile_rc (
      .clk                 (clk),
      .rst_n               (~rst),
      .flush_i             (redirect_valid || !unconv_lt_en_i),
      .owner_change_i      (tlb_satp_write || tlb_sfence_valid),
      .kill_valid_i        (rob_flush_pulse),
      .kill_hart_i         (2'(HART_ID)),
      .kill_gen_i          (uc_rc_ack_gen_q),
      .recycle_valid_i     (unconv_lt_en_i && uc_rc_recycle_valid_q),
      .recycle_hart_i      (2'(HART_ID)),
      .recycle_tag_i       (uc_rc_recycle_tag_q),
      .fill_valid_i        (unconv_lt_en_i && uc_rc_fill_valid_c && !redirect_valid),
      .fill_hart_i         (2'(HART_ID)),
      .fill_prf_tag_i      (uc_rc_fill_tag_c),
      .fill_prf_gen_i      (uc_rc_fill_gen_c),
      .fill_owner_gen_i    (uc_rc_owner_gen_q),
      .fill_data_i         (uc_rc_fill_val_c),
      .fill_ok_o           (),
      .fill_fallback_prf_o (),
      .prf_wb_ack_valid_i  (uc_rc_ack_valid_q),
      .prf_wb_ack_hart_i   (2'(HART_ID)),
      .prf_wb_ack_tag_i    (uc_rc_ack_tag_q),
      .prf_wb_ack_gen_i    (uc_rc_ack_gen_q),
      .rd_valid_i          (unconv_lt_en_i && disp_rc_q_valid),
      .rd_hart_i           (2'(HART_ID)),
      .rd_prf_tag_i        (disp_rc_q_tag),
      .rd_prf_gen_i        (disp_rc_q_gen),
      .rd_owner_gen_i      (uc_rc_owner_gen_q),
      .rd_hit_o            (uc_rc_rd_hit_w),
      .rd_miss_o           (),
      .rd_data_o           (uc_rc_rd_data_w),
      .rd_durable_o        (),
      .rd_holds_o          (),
      .rd_hit_idx_o        (),
      .hold_acq_i          (1'b0),
      .hold_acq_hart_i     (2'd0),
      .hold_acq_tag_i      ({CORE_TAG_W{1'b0}}),
      .hold_acq_gen_i      ({CORE_IGEN_W{1'b0}}),
      .hold_acq_owner_gen_i(8'd0),
      .hold_acq_ok_o       (),
      .hold_acq_full_o     (),
      .hold_rel_i          (1'b0),
      .hold_rel_hart_i     (2'd0),
      .hold_rel_tag_i      ({CORE_TAG_W{1'b0}}),
      .hold_rel_gen_i      ({CORE_IGEN_W{1'b0}}),
      .hold_rel_owner_gen_i(8'd0),
      .dbg_index_i         (4'd0),
      .dbg_valid_o         (),
      .dbg_hart_o          (),
      .dbg_prf_tag_o       (),
      .dbg_prf_gen_o       (),
      .dbg_owner_gen_o     (),
      .dbg_data_o          (),
      .dbg_durable_o       (),
      .dbg_holds_o         (),
      .o_evict_valid_o     (),
      .o_evict_refused_o   (),
      .o_drain_ready_o     (),
      .o_valid_count_o     (),
      .o_hit_ctr_o         (uc_rc_hit_cnt_w),
      .o_miss_ctr_o        (uc_rc_miss_cnt_w),
      .o_fill_ctr_o        (),
      .o_evict_ctr_o       (),
      .o_evict_refused_ctr_o(),
      .o_inv_ctr_o         ()
  );
  assign o_unconv_rc_hit_cnt  = unconv_lt_en_i ? uc_rc_hit_cnt_w  : 32'd0;
  assign o_unconv_rc_miss_cnt = unconv_lt_en_i ? uc_rc_miss_cnt_w : 32'd0;

  // --------------------------------------------------------------------------
  // B1.3: Two-Pass Dataflow Fusion Engine (mosaic_dataflow_fusion)
  // --------------------------------------------------------------------------
  localparam int unsigned UC_FUS_SLOTS = 8;
  logic [2:0]                     uc_fus_pa_valid_c;
  logic [3*3-1:0]                 uc_fus_pa_opkind_c;
  logic [3*5-1:0]                 uc_fus_pa_rs1_c, uc_fus_pa_rs2_c, uc_fus_pa_rd_c;
  logic [2:0]                     uc_fus_pa_uses_rs1_c, uc_fus_pa_uses_rs2_c, uc_fus_pa_wr_rd_c;
  logic [2:0]                     uc_fus_pa_mmio_c, uc_fus_pa_amo_c, uc_fus_pa_csr_c;
  logic [2:0]                     uc_fus_pa_fence_c, uc_fus_pa_br_c, uc_fus_pa_ill_c;
  logic [3*CORE_TAG_W-1:0]        uc_fus_pb_prd_tag_c, uc_fus_pb_prs1_tag_c, uc_fus_pb_prs2_tag_c;
  logic [3*CORE_IGEN_W-1:0]       uc_fus_pb_prd_gen_c, uc_fus_pb_prs1_gen_c, uc_fus_pb_prs2_gen_c;
  logic [3*CORE_IDX_W-1:0]        uc_fus_pb_rob_idx_c;
  logic [3*CORE_RGEN_W-1:0]       uc_fus_pb_rob_gen_c;
  logic [3*64-1:0]                uc_fus_pb_pc_c;
  logic [3*3-1:0]                 uc_fus_pb_lqid_c, uc_fus_pb_sqid_c;

  logic        uc_fus_pa_cand_valid_w;
  logic [1:0]  uc_fus_pa_cand_len_w;
  logic        uc_fus_pb_alloc_ok_w;
  logic [2:0]  uc_fus_pb_alloc_id_w;
  logic [4:0]  uc_fus_pb_alloc_gen_w;
  logic        uc_fus_alloc_req_c;
  logic [31:0] uc_fus_pkt_cnt_w;

  // Live slot tracking for member completions, traps, and retirement cleanup
  logic                       uc_fus_slot_live_q [0:UC_FUS_SLOTS-1];
  logic [4:0]                 uc_fus_slot_pgen_q [0:UC_FUS_SLOTS-1];
  logic [1:0]                 uc_fus_slot_len_q  [0:UC_FUS_SLOTS-1];
  logic [CORE_IDX_W-1:0]      uc_fus_m_ridx_q    [0:UC_FUS_SLOTS-1][0:2];
  logic [CORE_RGEN_W-1:0]     uc_fus_m_rgen_q    [0:UC_FUS_SLOTS-1][0:2];
  logic [CORE_IDX_W-1:0]      uc_fus_pb_alloc_ridx_c [0:2];
  logic [CORE_RGEN_W-1:0]     uc_fus_pb_alloc_rgen_c [0:2];

  always_comb begin
    uc_fus_pa_valid_c    = 3'b000;
    uc_fus_pa_opkind_c   = '0;
    uc_fus_pa_rs1_c      = '0;
    uc_fus_pa_rs2_c      = '0;
    uc_fus_pa_rd_c       = '0;
    uc_fus_pa_uses_rs1_c = 3'b000;
    uc_fus_pa_uses_rs2_c = 3'b000;
    uc_fus_pa_wr_rd_c    = 3'b000;
    uc_fus_pa_mmio_c     = 3'b000;
    uc_fus_pa_amo_c      = 3'b000;
    uc_fus_pa_csr_c      = 3'b000;
    uc_fus_pa_fence_c    = 3'b000;
    uc_fus_pa_br_c       = 3'b000;
    uc_fus_pa_ill_c      = 3'b000;
    uc_fus_pb_prd_tag_c  = '0;
    uc_fus_pb_prd_gen_c  = '0;
    uc_fus_pb_prs1_tag_c = '0;
    uc_fus_pb_prs1_gen_c = '0;
    uc_fus_pb_prs2_tag_c = '0;
    uc_fus_pb_prs2_gen_c = '0;
    uc_fus_pb_rob_idx_c  = '0;
    uc_fus_pb_rob_gen_c  = '0;
    uc_fus_pb_pc_c       = '0;
    uc_fus_pb_lqid_c     = '0;
    uc_fus_pb_sqid_c     = '0;
    for (int unsigned m = 0; m < 3; m++) begin
      uc_fus_pb_alloc_ridx_c[m] = '0;
      uc_fus_pb_alloc_rgen_c[m] = '0;
      if (m < CORE_ALLOC_N) begin
        logic [2:0] opk_v;
        uc_fus_pa_valid_c[m]    = unconv_lt_en_i && dbuf_valid[m];
        uc_fus_pa_rs1_c[m*5 +: 5] = dbuf_ctl[m].rs1;
        uc_fus_pa_rs2_c[m*5 +: 5] = dbuf_ctl[m].rs2;
        uc_fus_pa_rd_c[m*5 +: 5]  = dbuf_ctl[m].rd;
        uc_fus_pa_uses_rs1_c[m]   = dbuf_ctl[m].uses_rs1;
        uc_fus_pa_uses_rs2_c[m]   = dbuf_ctl[m].uses_rs2;
        uc_fus_pa_wr_rd_c[m]      = dbuf_ctl[m].reg_write && (dbuf_ctl[m].rd != 5'd0);
        uc_fus_pa_amo_c[m]        = (dbuf_ctl[m].mem_kind == mosaic_pkg::MEM_AMO) ||
                                    dbuf_ctl[m].is_lr || dbuf_ctl[m].is_sc;
        uc_fus_pa_csr_c[m]        = dbuf_ctl[m].is_system || dbuf_ctl[m].csr_reads ||
                                    dbuf_ctl[m].csr_writes || dbuf_ctl[m].is_fp ||
                                    dbuf_ctl[m].is_vec;
        uc_fus_pa_fence_c[m]      = dbuf_ctl[m].is_miscmem || dbuf_ctl[m].is_fence_i ||
                                    dbuf_ctl[m].is_sfence_vma;
        uc_fus_pa_br_c[m]         = dbuf_ctl[m].is_branch || dbuf_ctl[m].is_jal ||
                                    dbuf_ctl[m].is_jalr;
        uc_fus_pa_ill_c[m]        = dbuf_ctl[m].illegal || !dbuf_ctl[m].valid;
        opk_v = 3'd0; // OPK_OTHER
        if (dbuf_ctl[m].mem_kind == mosaic_pkg::MEM_LOAD) opk_v = 3'd4;
        else if (dbuf_ctl[m].mem_kind == mosaic_pkg::MEM_STORE) opk_v = 3'd5;
        else if (dbuf_ctl[m].uses_alu) begin
          if ((dbuf_ctl[m].alu_op == mosaic_pkg::ALU_SLL) ||
              (dbuf_ctl[m].alu_op == mosaic_pkg::ALU_SRL) ||
              (dbuf_ctl[m].alu_op == mosaic_pkg::ALU_SRA) ||
              (dbuf_ctl[m].alu_op == mosaic_pkg::ALU_SLLW) ||
              (dbuf_ctl[m].alu_op == mosaic_pkg::ALU_SRLW) ||
              (dbuf_ctl[m].alu_op == mosaic_pkg::ALU_SRAW)) opk_v = 3'd1;
          else if ((dbuf_ctl[m].alu_op == mosaic_pkg::ALU_ADD) ||
                   (dbuf_ctl[m].alu_op == mosaic_pkg::ALU_ADDW)) opk_v = 3'd2;
          else opk_v = 3'd3;
        end
        uc_fus_pa_opkind_c[m*3 +: 3]            = opk_v;
        uc_fus_pb_prd_tag_c[m*CORE_TAG_W +: CORE_TAG_W]    = ren_new_tag[m];
        uc_fus_pb_prd_gen_c[m*CORE_IGEN_W +: CORE_IGEN_W]  = ren_new_gen[m];
        uc_fus_pb_prs1_tag_c[m*CORE_TAG_W +: CORE_TAG_W]   = ren_rs_tag[3*m];
        uc_fus_pb_prs1_gen_c[m*CORE_IGEN_W +: CORE_IGEN_W] = ren_rs_gen[3*m];
        uc_fus_pb_prs2_tag_c[m*CORE_TAG_W +: CORE_TAG_W]   = ren_rs_tag[3*m + 1];
        uc_fus_pb_prs2_gen_c[m*CORE_IGEN_W +: CORE_IGEN_W] = ren_rs_gen[3*m + 1];
        uc_fus_pb_rob_idx_c[m*CORE_IDX_W +: CORE_IDX_W]    = rob_alloc_index[m];
        uc_fus_pb_rob_gen_c[m*CORE_RGEN_W +: CORE_RGEN_W]  = rob_alloc_gen[m];
        uc_fus_pb_alloc_ridx_c[m]               = rob_alloc_index[m];
        uc_fus_pb_alloc_rgen_c[m]               = rob_alloc_gen[m];
        uc_fus_pb_pc_c[m*64 +: 64]              = dbuf_pc[m];
        uc_fus_pb_lqid_c[m*3 +: 3]              = lq_count[2:0];
        uc_fus_pb_sqid_c[m*3 +: 3]              = sq_count[2:0];
      end
    end
  end

  assign uc_fus_alloc_req_c = unconv_lt_en_i &&
                              uc_fus_pa_cand_valid_w &&
                              uc_rob_alloc_ok0_c && !uc_ren_exhaust_any_c &&
                              !redirect_valid && !recovering && !vec_block &&
                              (32'(dbuf_pop_count) >= {30'd0, uc_fus_pa_cand_len_w});

  // Match WB completion, trap split-kill, and retire against live fusion slots
  logic        uc_fus_comp_valid_c, uc_fus_comp_fault_c;
  logic [2:0]  uc_fus_comp_pkt_c;
  logic [4:0]  uc_fus_comp_pgen_c;
  logic [1:0]  uc_fus_comp_midx_c;
  logic [5:0]  uc_fus_comp_cause_c;
  logic [63:0] uc_fus_comp_res_c;

  // Pending-completion buffer so simultaneous WB0 + WB1 + WB3 matches against
  // live fusion members drain sequentially without losing a member event.
  localparam int unsigned UC_FUS_PEND_N = 4;
  logic        uc_fus_pend_v_q     [0:UC_FUS_PEND_N-1];
  logic        uc_fus_pend_fault_q [0:UC_FUS_PEND_N-1];
  logic [2:0]  uc_fus_pend_pkt_q   [0:UC_FUS_PEND_N-1];
  logic [4:0]  uc_fus_pend_pgen_q  [0:UC_FUS_PEND_N-1];
  logic [1:0]  uc_fus_pend_midx_q  [0:UC_FUS_PEND_N-1];
  logic [5:0]  uc_fus_pend_cause_q [0:UC_FUS_PEND_N-1];
  logic [63:0] uc_fus_pend_res_q   [0:UC_FUS_PEND_N-1];

  logic        uc_fus_pend_v_d     [0:UC_FUS_PEND_N-1];
  logic        uc_fus_pend_fault_d [0:UC_FUS_PEND_N-1];
  logic [2:0]  uc_fus_pend_pkt_d   [0:UC_FUS_PEND_N-1];
  logic [4:0]  uc_fus_pend_pgen_d  [0:UC_FUS_PEND_N-1];
  logic [1:0]  uc_fus_pend_midx_d  [0:UC_FUS_PEND_N-1];
  logic [5:0]  uc_fus_pend_cause_d [0:UC_FUS_PEND_N-1];
  logic [63:0] uc_fus_pend_res_d   [0:UC_FUS_PEND_N-1];

  logic        uc_fus_split_kill_c;
  logic [2:0]  uc_fus_split_pkt_c;
  logic [4:0]  uc_fus_split_pgen_c;
  logic [1:0]  uc_fus_split_from_c;

  logic        uc_fus_ret_qvalid_c, uc_fus_ret_commit_c;
  logic [2:0]  uc_fus_ret_pkt_c;
  logic [2:0]  uc_fus_ret_head_mask_c;

  always_comb begin
    logic        m_v_v     [0:2];
    logic        m_fault_v [0:2];
    logic [2:0]  m_pkt_v   [0:2];
    logic [4:0]  m_pgen_v  [0:2];
    logic [1:0]  m_midx_v  [0:2];
    logic [5:0]  m_cause_v [0:2];
    logic [63:0] m_res_v   [0:2];
    logic        emit_pend_v;
    int unsigned wr_idx_v;

    for (int i = 0; i < 3; i++) begin
      m_v_v[i]     = 1'b0;
      m_fault_v[i] = 1'b0;
      m_pkt_v[i]   = 3'd0;
      m_pgen_v[i]  = 5'd0;
      m_midx_v[i]  = 2'd0;
      m_cause_v[i] = 6'd0;
      m_res_v[i]   = 64'd0;
    end

    uc_fus_comp_valid_c = 1'b0;
    uc_fus_comp_fault_c = 1'b0;
    uc_fus_comp_pkt_c   = 3'd0;
    uc_fus_comp_pgen_c  = 5'd0;
    uc_fus_comp_midx_c  = 2'd0;
    uc_fus_comp_cause_c = 6'd0;
    uc_fus_comp_res_c   = 64'd0;

    uc_fus_split_kill_c = 1'b0;
    uc_fus_split_pkt_c  = 3'd0;
    uc_fus_split_pgen_c = 5'd0;
    uc_fus_split_from_c = 2'd0;

    uc_fus_ret_qvalid_c    = 1'b0;
    uc_fus_ret_pkt_c       = 3'd0;
    uc_fus_ret_head_mask_c = 3'b000;
    uc_fus_ret_commit_c    = uc_ret_any_c;

    for (int unsigned s = 0; s < UC_FUS_SLOTS; s++) begin
      if (uc_fus_slot_live_q[s]) begin
        for (int unsigned m = 0; m < 3; m++) begin
          if (2'(m) < uc_fus_slot_len_q[s]) begin
            if (!m_v_v[0] && wb3_valid &&
                (wb3_ev.id.rob_index == uc_fus_m_ridx_q[s][m]) &&
                (wb3_ev.id.rob_gen   == uc_fus_m_rgen_q[s][m])) begin
              m_v_v[0]     = 1'b1;
              m_pkt_v[0]   = 3'(s);
              m_pgen_v[0]  = uc_fus_slot_pgen_q[s];
              m_midx_v[0]  = 2'(m);
              m_fault_v[0] = wb3_ev.exc.valid;
              m_cause_v[0] = wb3_ev.exc.cause[5:0];
              m_res_v[0]   = wb3_ev.value;
            end
            if (!m_v_v[1] && o_wb_pub_valid &&
                !(wb3_valid &&
                  (o_wb_pub_index == wb3_ev.id.rob_index) &&
                  (o_wb_pub_gen   == wb3_ev.id.rob_gen)) &&
                (o_wb_pub_index == uc_fus_m_ridx_q[s][m]) &&
                (o_wb_pub_gen   == uc_fus_m_rgen_q[s][m])) begin
              m_v_v[1]     = 1'b1;
              m_pkt_v[1]   = 3'(s);
              m_pgen_v[1]  = uc_fus_slot_pgen_q[s];
              m_midx_v[1]  = 2'(m);
              m_fault_v[1] = 1'b0;
              m_cause_v[1] = 6'd0;
              m_res_v[1]   = o_wb_pub_value;
            end
            if (!m_v_v[2] && o_wb_pub1_valid &&
                !(wb3_valid &&
                  (o_wb_pub1_index == wb3_ev.id.rob_index) &&
                  (o_wb_pub1_gen   == wb3_ev.id.rob_gen)) &&
                (o_wb_pub1_index == uc_fus_m_ridx_q[s][m]) &&
                (o_wb_pub1_gen   == uc_fus_m_rgen_q[s][m])) begin
              m_v_v[2]     = 1'b1;
              m_pkt_v[2]   = 3'(s);
              m_pgen_v[2]  = uc_fus_slot_pgen_q[s];
              m_midx_v[2]  = 2'(m);
              m_fault_v[2] = 1'b0;
              m_cause_v[2] = 6'd0;
              m_res_v[2]   = o_wb_pub1_value;
            end

            if (!uc_fus_ret_qvalid_c && rob_head_valid[0] &&
                (rob_head_index[0] == uc_fus_m_ridx_q[s][m]) &&
                (rob_head_gen[0]   == uc_fus_m_rgen_q[s][m])) begin
              uc_fus_ret_qvalid_c       = 1'b1;
              uc_fus_ret_pkt_c          = 3'(s);
              uc_fus_ret_head_mask_c[m] = 1'b1;
              if (trap_decision || irq_valid) begin
                uc_fus_split_kill_c = 1'b1;
                uc_fus_split_pkt_c  = 3'(s);
                uc_fus_split_pgen_c = uc_fus_slot_pgen_q[s];
                uc_fus_split_from_c = 2'(m);
              end
            end
          end
        end
      end
    end

    for (int i = 0; i < UC_FUS_PEND_N; i++) begin
      uc_fus_pend_v_d[i]     = 1'b0;
      uc_fus_pend_fault_d[i] = 1'b0;
      uc_fus_pend_pkt_d[i]   = 3'd0;
      uc_fus_pend_pgen_d[i]  = 5'd0;
      uc_fus_pend_midx_d[i]  = 2'd0;
      uc_fus_pend_cause_d[i] = 6'd0;
      uc_fus_pend_res_d[i]   = 64'd0;
    end

    emit_pend_v = uc_fus_pend_v_q[0];
    if (emit_pend_v) begin
      uc_fus_comp_valid_c = 1'b1;
      uc_fus_comp_fault_c = uc_fus_pend_fault_q[0];
      uc_fus_comp_pkt_c   = uc_fus_pend_pkt_q[0];
      uc_fus_comp_pgen_c  = uc_fus_pend_pgen_q[0];
      uc_fus_comp_midx_c  = uc_fus_pend_midx_q[0];
      uc_fus_comp_cause_c = uc_fus_pend_cause_q[0];
      uc_fus_comp_res_c   = uc_fus_pend_res_q[0];
    end else begin
      for (int i = 0; i < 3; i++) begin
        if (!uc_fus_comp_valid_c && m_v_v[i]) begin
          uc_fus_comp_valid_c = 1'b1;
          uc_fus_comp_fault_c = m_fault_v[i];
          uc_fus_comp_pkt_c   = m_pkt_v[i];
          uc_fus_comp_pgen_c  = m_pgen_v[i];
          uc_fus_comp_midx_c  = m_midx_v[i];
          uc_fus_comp_cause_c = m_cause_v[i];
          uc_fus_comp_res_c   = m_res_v[i];
          m_v_v[i]            = 1'b0;
        end
      end
    end

    wr_idx_v = 0;
    for (int i = 1; i < UC_FUS_PEND_N; i++) begin
      if (uc_fus_pend_v_q[i] && (wr_idx_v < UC_FUS_PEND_N)) begin
        uc_fus_pend_v_d[wr_idx_v]     = 1'b1;
        uc_fus_pend_fault_d[wr_idx_v] = uc_fus_pend_fault_q[i];
        uc_fus_pend_pkt_d[wr_idx_v]   = uc_fus_pend_pkt_q[i];
        uc_fus_pend_pgen_d[wr_idx_v]  = uc_fus_pend_pgen_q[i];
        uc_fus_pend_midx_d[wr_idx_v]  = uc_fus_pend_midx_q[i];
        uc_fus_pend_cause_d[wr_idx_v] = uc_fus_pend_cause_q[i];
        uc_fus_pend_res_d[wr_idx_v]   = uc_fus_pend_res_q[i];
        wr_idx_v = wr_idx_v + 1;
      end
    end
    for (int i = 0; i < 3; i++) begin
      if (m_v_v[i] && (wr_idx_v < UC_FUS_PEND_N)) begin
        uc_fus_pend_v_d[wr_idx_v]     = 1'b1;
        uc_fus_pend_fault_d[wr_idx_v] = m_fault_v[i];
        uc_fus_pend_pkt_d[wr_idx_v]   = m_pkt_v[i];
        uc_fus_pend_pgen_d[wr_idx_v]  = m_pgen_v[i];
        uc_fus_pend_midx_d[wr_idx_v]  = m_midx_v[i];
        uc_fus_pend_cause_d[wr_idx_v] = m_cause_v[i];
        uc_fus_pend_res_d[wr_idx_v]   = m_res_v[i];
        wr_idx_v = wr_idx_v + 1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst || rob_flush_pulse || !unconv_lt_en_i) begin
      for (int i = 0; i < UC_FUS_PEND_N; i++) begin
        uc_fus_pend_v_q[i]     <= 1'b0;
        uc_fus_pend_fault_q[i] <= 1'b0;
        uc_fus_pend_pkt_q[i]   <= 3'd0;
        uc_fus_pend_pgen_q[i]  <= 5'd0;
        uc_fus_pend_midx_q[i]  <= 2'd0;
        uc_fus_pend_cause_q[i] <= 6'd0;
        uc_fus_pend_res_q[i]   <= 64'd0;
      end
      for (int i = 0; i < UC_FUS_SLOTS; i++) begin
        uc_fus_slot_live_q[i] <= 1'b0;
        uc_fus_slot_pgen_q[i] <= 5'd0;
        uc_fus_slot_len_q[i]  <= 2'd0;
        for (int unsigned m = 0; m < 3; m++) begin
          uc_fus_m_ridx_q[i][m] <= '0;
          uc_fus_m_rgen_q[i][m] <= '0;
        end
      end
    end else begin
      for (int i = 0; i < UC_FUS_PEND_N; i++) begin
        uc_fus_pend_v_q[i]     <= uc_fus_pend_v_d[i];
        uc_fus_pend_fault_q[i] <= uc_fus_pend_fault_d[i];
        uc_fus_pend_pkt_q[i]   <= uc_fus_pend_pkt_d[i];
        uc_fus_pend_pgen_q[i]  <= uc_fus_pend_pgen_d[i];
        uc_fus_pend_midx_q[i]  <= uc_fus_pend_midx_d[i];
        uc_fus_pend_cause_q[i] <= uc_fus_pend_cause_d[i];
        uc_fus_pend_res_q[i]   <= uc_fus_pend_res_d[i];
      end
      if (uc_fus_alloc_req_c && uc_fus_pb_alloc_ok_w) begin
        uc_fus_slot_live_q[uc_fus_pb_alloc_id_w] <= 1'b1;
        uc_fus_slot_pgen_q[uc_fus_pb_alloc_id_w] <= uc_fus_pb_alloc_gen_w;
        uc_fus_slot_len_q[uc_fus_pb_alloc_id_w]  <= uc_fus_pa_cand_len_w;
        for (int unsigned m = 0; m < 3; m++) begin
          uc_fus_m_ridx_q[uc_fus_pb_alloc_id_w][m] <= uc_fus_pb_alloc_ridx_c[m];
          uc_fus_m_rgen_q[uc_fus_pb_alloc_id_w][m] <= uc_fus_pb_alloc_rgen_c[m];
        end
      end
      if (uc_fus_ret_qvalid_c && uc_fus_ret_commit_c &&
          (uc_fus_ret_head_mask_c[uc_fus_slot_len_q[uc_fus_ret_pkt_c] - 2'd1])) begin
        uc_fus_slot_live_q[uc_fus_ret_pkt_c] <= 1'b0;
      end else if (uc_fus_split_kill_c && (uc_fus_split_from_c == 2'd0)) begin
        uc_fus_slot_live_q[uc_fus_split_pkt_c] <= 1'b0;
      end
    end
  end

  mosaic_dataflow_fusion #(
      .MAX_MEMBERS (3),
      .PKT_SLOTS   (UC_FUS_SLOTS),
      .PRF_TAG_W   (CORE_TAG_W),
      .PRF_GEN_W   (CORE_IGEN_W),
      .ROB_IDX_W   (CORE_IDX_W),
      .ROB_GEN_W   (CORE_RGEN_W),
      .LQ_ID_W     (3),
      .SQ_ID_W     (3)
  ) u_uc_fusion (
      .clk                      (clk),
      .rst_n                    (~rst),
      .flush_i                  (rob_flush_pulse || !unconv_lt_en_i),
      .pa_valid_i               (uc_fus_pa_valid_c),
      .pa_op_kind_i             (uc_fus_pa_opkind_c),
      .pa_arch_rs1_i            (uc_fus_pa_rs1_c),
      .pa_arch_rs2_i            (uc_fus_pa_rs2_c),
      .pa_arch_rd_i             (uc_fus_pa_rd_c),
      .pa_uses_rs1_i            (uc_fus_pa_uses_rs1_c),
      .pa_uses_rs2_i            (uc_fus_pa_uses_rs2_c),
      .pa_writes_rd_i           (uc_fus_pa_wr_rd_c),
      .pa_is_mmio_i             (uc_fus_pa_mmio_c),
      .pa_is_amo_i              (uc_fus_pa_amo_c),
      .pa_is_csr_i              (uc_fus_pa_csr_c),
      .pa_is_fence_i            (uc_fus_pa_fence_c),
      .pa_is_branch_i           (uc_fus_pa_br_c),
      .pa_is_illegal_i          (uc_fus_pa_ill_c),
      .pa_cand_valid_o          (uc_fus_pa_cand_valid_w),
      .pa_cand_form_o           (),
      .pa_cand_len_o            (uc_fus_pa_cand_len_w),
      .pb_alloc_req_i           (uc_fus_alloc_req_c),
      .pb_prd_tag_i             (uc_fus_pb_prd_tag_c),
      .pb_prd_gen_i             (uc_fus_pb_prd_gen_c),
      .pb_prs1_tag_i            (uc_fus_pb_prs1_tag_c),
      .pb_prs1_gen_i            (uc_fus_pb_prs1_gen_c),
      .pb_prs2_tag_i            (uc_fus_pb_prs2_tag_c),
      .pb_prs2_gen_i            (uc_fus_pb_prs2_gen_c),
      .pb_intervening_waw_i     (1'b0),
      .pb_intervening_war_i     (1'b0),
      .pb_intervening_br_fence_i(1'b0),
      .pb_tile_cap_ok_i         (unconv_lt_en_i),
      .ext_consumer_i           (1'b0),
      .irq_boundary_i           (irq_valid || trap_decision),
      .debug_step_i             (1'b0),
      .pb_rob_idx_i             (uc_fus_pb_rob_idx_c),
      .pb_rob_gen_i             (uc_fus_pb_rob_gen_c),
      .pb_pc_i                  (uc_fus_pb_pc_c),
      .pb_lq_id_i               (uc_fus_pb_lqid_c),
      .pb_sq_id_i               (uc_fus_pb_sqid_c),
      .pb_verify_ok_o           (),
      .pb_alloc_ok_o            (uc_fus_pb_alloc_ok_w),
      .pb_alloc_pkt_id_o        (uc_fus_pb_alloc_id_w),
      .pb_alloc_pkt_gen_o       (uc_fus_pb_alloc_gen_w),
      .midval_preserved_o       (),
      .comp_valid_i             (uc_fus_comp_valid_c),
      .comp_pkt_id_i            (uc_fus_comp_pkt_c),
      .comp_pkt_gen_i           (uc_fus_comp_pgen_c),
      .comp_member_idx_i        (uc_fus_comp_midx_c),
      .comp_fault_i             (uc_fus_comp_fault_c),
      .comp_cause_i             (uc_fus_comp_cause_c),
      .comp_result_i            (uc_fus_comp_res_c),
      .split_kill_valid_i       (uc_fus_split_kill_c),
      .split_kill_pkt_id_i      (uc_fus_split_pkt_c),
      .split_kill_pkt_gen_i     (uc_fus_split_pgen_c),
      .split_kill_from_member_i (uc_fus_split_from_c),
      .ret_query_valid_i        (uc_fus_ret_qvalid_c),
      .ret_pkt_id_i             (uc_fus_ret_pkt_c),
      .ret_rob_is_head_i        (uc_fus_ret_head_mask_c),
      .ret_commit_en_i          (uc_fus_ret_commit_c),
      .ret_pkt_valid_o          (),
      .ret_oldest_member_o      (),
      .instret_inc_o            (),
      .ret_trap_valid_o         (),
      .ret_trap_member_o        (),
      .ret_trap_pc_o            (),
      .ret_trap_cause_o         (),
      .ret_trap_rob_idx_o       (),
      .ret_trap_rob_gen_o       (),
      .pkt_fault_any_o          (),
      .pkt_fault_oldest_member_o(),
      .pkt_fault_oldest_cause_o (),
      .sq_commit_auth_o         (),
      .sq_commit_id_o           (),
      .is_amo_o                 (),
      .ret_midval_valid_o       (),
      .ret_midval_data_o        (),
      .ret_store_found_o        (),
      .ret_store_is_rob_head_o  (),
      .ret_prior_faulted_o      (),
      .ret_prior_all_done_o     (),
      .dbg_slot_i               (3'd0),
      .dbg_pkt_valid_o          (),
      .dbg_pkt_form_o           (),
      .dbg_pkt_len_o            (),
      .dbg_midval_keep_o        (),
      .dbg_m_active_o           (),
      .dbg_m_done_o             (),
      .dbg_m_fault_o            (),
      .dbg_m_retired_o          (),
      .dbg_m0_rob_idx_o         (),
      .dbg_m1_rob_idx_o         (),
      .dbg_m2_rob_idx_o         (),
      .dbg_m0_lq_id_o           (),
      .dbg_m2_sq_id_o           (),
      .o_live_pkts_o            (),
      .o_pa_cand_ctr_o          (),
      .o_pb_alloc_ctr_o         (uc_fus_pkt_cnt_w),
      .o_pb_reject_ctr_o        (),
      .o_retire_member_ctr_o    (),
      .o_split_kill_ctr_o       (),
      .o_trap_ctr_o             ()
  );
  assign o_unconv_fusion_pkt_cnt = unconv_lt_en_i ? uc_fus_pkt_cnt_w : 32'd0;

  // --------------------------------------------------------------------------
  // B2/B3 Interconnect declarations & TLB/PMP probe sharing
  // --------------------------------------------------------------------------
  logic        uc_sh_probe_valid_w, uc_sh_preempt_c;
  logic [63:0] uc_sh_probe_va_w, uc_sh_probe_pa_c;
  logic        uc_sh_pf_req_valid_w, uc_sh_pf_req_ready_c;
  logic [63:0] uc_sh_pf_req_addr_w, uc_sh_pf_req_va_w;
  logic [3:0]  uc_sh_pf_req_sid_w;
  logic [7:0]  uc_sh_pf_req_sgen_w, uc_sh_pf_req_lgen_w, uc_sh_pf_req_cgen_w;
  logic [1:0]  uc_sh_pf_req_lane_w;
  logic [2:0]  uc_sh_pf_req_slot_w;
  logic        uc_sh_pf_rsp_valid_q;
  logic [2:0]  uc_sh_pf_rsp_slot_q;
  logic [3:0]  uc_sh_pf_rsp_sid_q;
  logic [7:0]  uc_sh_pf_rsp_sgen_q, uc_sh_pf_rsp_lgen_q, uc_sh_pf_rsp_cgen_q;
  logic [63:0] uc_sh_pf_rsp_data_q;
  logic        uc_sh_pf_rsp_fault_q;

  logic        uc_imc_pred_hit_w;
  logic [63:0] uc_imc_pred_va_w;
  logic [1:0]  uc_imc_pred_conf_w;
  logic [3:0]  uc_imc_free_mshrs_w;
  logic [31:0] uc_imc_inflight_cnt_w;

  logic        uc_mpp_prev_valid_w;
  logic [63:0] uc_mpp_prev_va_w, uc_mpp_prev_pa_w;
  logic [1:0]  uc_mpp_prev_size_w;
  logic        uc_mpp_prev_is_store_w;
  logic [15:0] uc_mpp_prev_occ_w;
  logic [1:0]  uc_mpp_prev_tile_w;
  logic [15:0] uc_mpp_asid_gen_w;
  logic [31:0] uc_mpp_issued_cnt_w, uc_mpp_drop_cnt_w;

  always_ff @(posedge clk) begin
    if (rst || redirect_valid || !unconv_lt_en_i || !unconv_mpp_en_i) begin
      uc_lt_mem_hint_valid_q <= 1'b0;
      uc_lt_mem_hint_tile_q  <= 2'd0;
    end else begin
      uc_lt_mem_hint_valid_q <= uc_mpp_prev_valid_w;
      uc_lt_mem_hint_tile_q  <= uc_mpp_prev_tile_w;
    end
  end

  // Candidate PA/fast-path wires (uc_l0_pa_c hoisted above u_pmp)
  logic        uc_l0_fast_cand_c;
  logic        uc_mpp_want_probe_c;
  logic [63:0] uc_mpp_pa_c;

  // Unified fetch-to-B2 load snooping (works identically for 1-wide legacy fetch and 2-wide fast fetch)
  logic        uc_fetch_l1_pend_q;
  logic [63:0] uc_fetch_l1_pc_q;
  logic [31:0] uc_fetch_l1_bits_q;
  logic        uc_fetch_l1_rvc_q;
  logic        uc_fetch_ld_v_c;
  logic [63:0] uc_fetch_ld_pc_c;
  logic [31:0] uc_fetch_ld_bits_c;
  logic        uc_fetch_ld_rvc_c;
  logic        uc_fetch_ld_bad_c;
  logic        uc_acc_throttle_q;
  logic [4:0]  uc_acc_ctr_q;
  logic [7:0]  uc_acc_cool_q;

  always_comb begin
    logic l0_ld, l1_ld;
    l0_ld              = 1'b0;
    l1_ld              = 1'b0;
    uc_fetch_ld_v_c    = 1'b0;
    uc_fetch_ld_pc_c   = {CORE_XLEN{1'b0}};
    uc_fetch_ld_bits_c = 32'd0;
    uc_fetch_ld_rvc_c  = 1'b0;
    uc_fetch_ld_bad_c  = 1'b0;
    if (!fe_fast_fetch_en_i) begin
      uc_fetch_ld_v_c    = uc_b2_en_c && grp_take && !(uc_b3_en_c && uc_sh_probe_valid_w);
      uc_fetch_ld_pc_c   = grp_in_pc;
      uc_fetch_ld_bits_c = grp_in_bits;
      uc_fetch_ld_rvc_c  = (grp_in_len == 3'd2);
      uc_fetch_ld_bad_c  = grp_in_fault || grp_in_pmp || grp_in_illegal;
    end else if (uc_b2_en_c && !(uc_b3_en_c && uc_sh_probe_valid_w)) begin
      l0_ld = iq_push_valid && !fe_pkt_fault_c[0] && !fe_pkt_pmp_c[0] &&
              grp_ctl[0].valid && (grp_ctl[0].mem_kind == mosaic_pkg::MEM_LOAD);
      l1_ld = (CORE_DECODE_W >= 2) && iq_push_valid &&
              (iq_push_count == CORE_GRP_CNT_W'(2)) &&
              !fe_pkt_fault_c[FE_L1_DEC_I] && !fe_pkt_pmp_c[FE_L1_DEC_I] &&
              grp_ctl[FE_L1_DEC_I].valid && (grp_ctl[FE_L1_DEC_I].mem_kind == mosaic_pkg::MEM_LOAD);
      if (l0_ld) begin
        uc_fetch_ld_v_c    = 1'b1;
        uc_fetch_ld_pc_c   = grp_lane_pc[0];
        uc_fetch_ld_bits_c = grp_lane_bits[0];
        uc_fetch_ld_rvc_c  = (grp_lane_len[0] == 3'd2);
      end else if (l1_ld) begin
        uc_fetch_ld_v_c    = 1'b1;
        uc_fetch_ld_pc_c   = grp_lane_pc[FE_L1_DEC_I];
        uc_fetch_ld_bits_c = grp_lane_bits[FE_L1_DEC_I];
        uc_fetch_ld_rvc_c  = (grp_lane_len[FE_L1_DEC_I] == 3'd2);
      end else if (uc_fetch_l1_pend_q) begin
        uc_fetch_ld_v_c    = 1'b1;
        uc_fetch_ld_pc_c   = uc_fetch_l1_pc_q;
        uc_fetch_ld_bits_c = uc_fetch_l1_bits_q;
        uc_fetch_ld_rvc_c  = uc_fetch_l1_rvc_q;
      end
    end
  end

  assign uc_mpp_want_probe_c = uc_fetch_ld_v_c && !uc_fetch_ld_bad_c && uc_imc_pred_hit_w;

  assign uc_tlb_probe_valid = (uc_b3_en_c && uc_sh_probe_valid_w) ? 1'b1
                            : (uc_mpp_want_probe_c && xlate_active_c);
  assign uc_tlb_probe_va    = (uc_b3_en_c && uc_sh_probe_valid_w) ? uc_sh_probe_va_w
                            : uc_imc_pred_va_w;

  assign uc_mpp_pa_c = (!xlate_active_c && !csr_v && !csr_v_xl)
                     ? uc_imc_pred_va_w : uc_tlb_probe_pa;

  // Compute Tile-L0 fastpath demand load address & static safety eligibility
  assign uc_l0_pa_c = lq_tx_req.base + lq_tx_req.imm;

  logic [63:0] uc_l0_size_bytes_c;
  logic        uc_l0_nat_aligned_c;
  assign uc_l0_size_bytes_c = 64'd1 << lq_tx_req.size[1:0];
  always_comb begin
    case (lq_tx_req.size[1:0])
      2'd0:    uc_l0_nat_aligned_c = 1'b1;
      2'd1:    uc_l0_nat_aligned_c = (uc_l0_pa_c[0] == 1'b0);
      2'd2:    uc_l0_nat_aligned_c = (uc_l0_pa_c[1:0] == 2'b00);
      default: uc_l0_nat_aligned_c = (uc_l0_pa_c[2:0] == 3'b000);
    endcase
  end

  // Exact PA overlap check against Store Queue (when untranslated so VA == PA)
  // and post-translate Drain FIFO (always PA-addressed)
  logic uc_l0_sq_overlap_c;
  always_comb begin
    logic sq_av_v;
    logic [CORE_XLEN-1:0] sq_a_v;
    logic [ST_FIFO_PTR_W-1:0] sf_idx_v;
    uc_l0_sq_overlap_c = 1'b0;
    sq_av_v  = 1'b0;
    sq_a_v   = {CORE_XLEN{1'b0}};
    sf_idx_v = {ST_FIFO_PTR_W{1'b0}};
    if (sq_count != '0) begin
      if (xlate_active_c || csr_v || csr_v_xl) begin
        uc_l0_sq_overlap_c = 1'b1;
      end else begin
        for (int i = 0; i < CORE_SQ_N; i++) begin
          if (CORE_MEM_CNT_W'(i) < sq_count) begin
            sq_av_v = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_ADDR_VALID];
            sq_a_v  = sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_BASE +: CORE_XLEN] +
                      sq_entry_pay[i*CORE_SQ_ENTRY_W + CORE_SQ_OFF_IMM  +: CORE_XLEN];
            if (!sq_av_v ||
                (sq_a_v[63:6] == uc_l0_pa_c[63:6]) ||
                ((sq_a_v + 64'd8) >> 6 == {6'd0, uc_l0_pa_c[63:6]})) begin
              uc_l0_sq_overlap_c = 1'b1;
            end
          end
        end
      end
    end
    for (int unsigned k = 0; k < CORE_SQ_N; k++) begin
      if (CORE_MEM_CNT_W'(k) < st_fifo_cnt_q) begin
        sf_idx_v = st_fifo_head_q + ST_FIFO_PTR_W'(k);
        if ((st_fifo_pa[sf_idx_v][63:6] == uc_l0_pa_c[63:6]) ||
            ((st_fifo_pa[sf_idx_v] + 64'd8) >> 6 == {6'd0, uc_l0_pa_c[63:6]})) begin
          uc_l0_sq_overlap_c = 1'b1;
        end
      end
    end
  end

  assign uc_l0_fast_cand_c = uc_b2_en_c &&
                             (!uc_l0_rsp_valid_q || (lq_rsp_ready && !lq_xl_fault_valid && !lq_flush)) &&
                             lq_tx_valid &&
                             !(uc_b3_en_c && uc_sh_probe_valid_w) &&
                             !sq_drain_valid && !sq_inflight &&
                             !uc_l0_sq_overlap_c &&
                             !ep_busy && !ser_hold_valid_q && !ser_dev_out_q &&
                             !lq_tx_req.we && !amo_active_c &&
                             !lq_tx_req.is_amo && !lq_tx_req.is_lr && !lq_tx_req.is_sc &&
                             !lq_tx_req.aq && !lq_tx_req.rl && !lq_tx_req.size[2] &&
                             !(h_load_c || csr_v || csr_v_xl) && (lq_tx_pbmt_c == 2'd0) &&
                             !fp_state_dep_mem[lq_tx_req.id.rob_index] &&
                             uc_l0_nat_aligned_c &&
                             ((uc_l0_pa_c - mosaic_cfg_pkg::MOSAIC_RAM_BASE) < mosaic_cfg_pkg::MOSAIC_RAM_SIZE) &&
                             (((uc_l0_pa_c - mosaic_cfg_pkg::MOSAIC_RAM_BASE) + uc_l0_size_bytes_c) <= mosaic_cfg_pkg::MOSAIC_RAM_SIZE) &&
                             mosaic_cfg_pkg::mosaic_pa_normal(uc_l0_pa_c) &&
                             !mosaic_uop_pkg::is_device_addr(uc_l0_pa_c);

  assign uc_pmp_probe_pa_c = (uc_b3_en_c && uc_sh_probe_valid_w) ? uc_sh_probe_pa_c : uc_mpp_pa_c;

  // --------------------------------------------------------------------------
  // B2.1: Memory Preview Gate (mosaic_mpp_gate)
  // --------------------------------------------------------------------------
  logic uc_mpp_tlb_hit_c, uc_mpp_tlb_perm_c, uc_mpp_tlb_a_c;
  logic [43:0] uc_mpp_tlb_ppn_c;
  logic uc_mpp_pmp_ok_c, uc_mpp_pma_ok_c, uc_mpp_mmio_c, uc_mpp_cross_page_c;
  logic [7:0] uc_mpp_budget_c;

  assign uc_mpp_budget_c = unconv_bctrl_en_i ? {4'd0, uc_bctrl_mpp_budget_w} : 8'd4;
  assign uc_mpp_cross_page_c = uc_imc_pred_hit_w && (uc_imc_pred_va_w[11:0] > 12'hFF8);

  always_comb begin
    if (uc_b3_en_c && uc_sh_probe_valid_w) begin
      uc_mpp_tlb_hit_c  = 1'b0;
      uc_mpp_tlb_perm_c = 1'b0;
      uc_mpp_tlb_a_c    = 1'b0;
      uc_mpp_tlb_ppn_c  = 44'd0;
    end else if (csr_v || csr_v_xl) begin
      uc_mpp_tlb_hit_c  = 1'b0;
      uc_mpp_tlb_perm_c = 1'b0;
      uc_mpp_tlb_a_c    = 1'b0;
      uc_mpp_tlb_ppn_c  = 44'd0;
    end else if (!xlate_active_c) begin
      uc_mpp_tlb_hit_c  = uc_imc_pred_hit_w;
      uc_mpp_tlb_perm_c = uc_imc_pred_hit_w;
      uc_mpp_tlb_a_c    = uc_imc_pred_hit_w;
      uc_mpp_tlb_ppn_c  = uc_imc_pred_va_w[55:12];
    end else begin
      uc_mpp_tlb_hit_c  = uc_tlb_probe_hit;
      uc_mpp_tlb_perm_c = uc_tlb_probe_perm_ok;
      uc_mpp_tlb_a_c    = uc_tlb_probe_a_ok;
      uc_mpp_tlb_ppn_c  = uc_tlb_probe_pa[55:12];
    end
  end

  assign uc_mpp_pma_ok_c = ((uc_mpp_pa_c - mosaic_cfg_pkg::MOSAIC_RAM_BASE) < mosaic_cfg_pkg::MOSAIC_RAM_SIZE) &&
                           mosaic_cfg_pkg::mosaic_pa_normal(uc_mpp_pa_c) &&
                           (!xlate_active_c || (uc_tlb_probe_pbmt == 2'd0));
  assign uc_mpp_mmio_c   = mosaic_uop_pkg::is_device_addr(uc_mpp_pa_c);
  assign uc_mpp_pmp_ok_c = uc_l0_fast_cand_c ? 1'b0 : uc_pmp_allow_c;

  // Train MPP/IMC strictly from retired, non-faulting demand scalar loads
  logic                  uc_dem_tr0_c, uc_dem_tr1_c;
  logic [CORE_IDX_W-1:0] uc_dem_tr_idx_c;
  logic                  uc_dem_train_valid_c;
  logic [63:0]           uc_dem_train_pc_c, uc_dem_train_va_c;
  logic [31:0]           uc_dem_train_insn_c;
  logic                  uc_dem_train_rvc_c;

  assign uc_dem_tr0_c = uc_b2_en_c && ret_req[0] && rob_retire_ack[0] &&
                        !trap_decision && !ev_trap[0] &&
                        uc_rob_load_mem[rob_head_index[0]];
  generate
    if (CORE_RET_N >= 2) begin : g_uc_dem_tr1
      assign uc_dem_tr1_c = uc_b2_en_c && ret_req[1] && rob_retire_ack[1] &&
                            !trap_decision && !ev_trap[1] &&
                            uc_rob_load_mem[rob_head_index[1]];
      assign uc_dem_tr_idx_c = uc_dem_tr0_c ? rob_head_index[0] : rob_head_index[1];
    end else begin : g_uc_dem_tr1_none
      assign uc_dem_tr1_c    = 1'b0;
      assign uc_dem_tr_idx_c = rob_head_index[0];
    end
  endgenerate
  assign uc_dem_train_valid_c = uc_dem_tr0_c || uc_dem_tr1_c;
  assign uc_dem_train_pc_c    = uc_rob_pc_mem[uc_dem_tr_idx_c];
  assign uc_dem_train_va_c    = uc_rob_va_mem[uc_dem_tr_idx_c];
  assign uc_dem_train_insn_c  = uc_rob_insn_mem[uc_dem_tr_idx_c];
  assign uc_dem_train_rvc_c   = uc_rob_rvc_mem[uc_dem_tr_idx_c];

  logic uc_tok_free_avail_c;

  mosaic_mpp_gate u_uc_mpp_gate (
      .clk_i                      (clk),
      .rst_i                      (rst),
      .spec_off_i                 (unconv_spec_off_i || !unconv_mpp_en_i),
      .hart_id_i                  (2'(HART_ID)),
      .sec_domain_i               ({1'b0, csr_v, csr_priv}),
      .min_conf_i                 (2'd1),
      .preview_queue_ready_i      ((uc_imc_free_mshrs_w > 4'd3) && uc_tok_free_avail_c &&
                                   !(unconv_bctrl_en_i && uc_bctrl_stop_admit) && !uc_acc_throttle_q),
      .preview_budget_i           (uc_mpp_budget_c),
      .fence_i_i                  (sys_wb_valid && !sys_exc && sys_fence_i_q),
      .sfence_vma_i               (tlb_sfence_valid || (sys_wb_valid && !sys_exc && sys_fence_q)),
      .sec_domain_chg_i           (tlb_satp_write || csr_we || trap_decision || csr_mret_valid || csr_sret_commit),
      .redirect_i                 (redirect_valid),
      .fetch_valid_i              (uc_fetch_ld_v_c),
      .fetch_fault_i              (uc_fetch_ld_bad_c),
      .fetch_partial_i            (1'b0),
      .fetch_illegal_i            (1'b0),
      .fetch_pc_i                 (uc_fetch_ld_pc_c),
      .fetch_insn_i               (uc_fetch_ld_bits_c),
      .fetch_is_rvc_i             (uc_fetch_ld_rvc_c),
      .fetch_pred_va_valid_i      (uc_imc_pred_hit_w && (uc_imc_pred_conf_w >= 2'd1)),
      .fetch_pred_va_i            (uc_imc_pred_va_w),
      .fetch_fusion_sig_i         (3'd0),
      .fetch_target_tile_i        (2'd0),
      .cross_page_i               (uc_mpp_cross_page_c),
      .tlb_probe_hit_i            (uc_mpp_tlb_hit_c),
      .tlb_probe_perm_ok_i        (uc_mpp_tlb_perm_c),
      .tlb_probe_a_ok_i           (uc_mpp_tlb_a_c),
      .tlb_probe_ppn_i            (uc_mpp_tlb_ppn_c),
      .pma_cacheable_idempotent_i (uc_mpp_pma_ok_c),
      .pmp_read_ok_i              (uc_mpp_pmp_ok_c),
      .is_mmio_i                  (uc_mpp_mmio_c),
      .is_amo_i                   (1'b0),
      .train_valid_i              (uc_dem_train_valid_c),
      .train_hart_id_i            (2'(HART_ID)),
      .train_sec_domain_i         ({1'b0, csr_v, csr_priv}),
      .train_pc_i                 (uc_dem_train_pc_c),
      .train_insn_i               (uc_dem_train_insn_c),
      .train_is_rvc_i             (uc_dem_train_rvc_c),
      .train_va_i                 (uc_dem_train_va_c),
      .train_target_tile_i        (2'd0),
      .train_fusion_sig_i         (3'd0),
      .preview_req_valid_o        (uc_mpp_prev_valid_w),
      .preview_req_va_o           (uc_mpp_prev_va_w),
      .preview_req_pa_o           (uc_mpp_prev_pa_w),
      .preview_req_size_o         (uc_mpp_prev_size_w),
      .preview_req_is_store_o     (uc_mpp_prev_is_store_w),
      .preview_req_occ_id_o       (uc_mpp_prev_occ_w),
      .preview_req_target_tile_o  (uc_mpp_prev_tile_w),
      .ptw_trigger_o              (),
      .ad_update_o                (),
      .fusion_hint_valid_o        (),
      .fusion_sig_o               (),
      .occ_id_o                   (),
      .drop_valid_o               (),
      .drop_reason_o              (),
      .mic_hit_o                  (),
      .mic_conf_o                 (),
      .asid_gen_o                 (uc_mpp_asid_gen_w),
      .code_gen_o                 (),
      .sec_gen_o                  (),
      .drop_ctr_o                 (uc_mpp_drop_cnt_w),
      .accept_ctr_o               (uc_mpp_issued_cnt_w),
      .mic_hit_ctr_o              (),
      .mic_miss_ctr_o             ()
  );
  assign o_unconv_mpp_issued_cnt = unconv_mpp_en_i ? uc_mpp_issued_cnt_w : 32'd0;
  assign o_unconv_mpp_drop_cnt   = unconv_mpp_en_i ? uc_mpp_drop_cnt_w   : 32'd0;

  // --------------------------------------------------------------------------
  // B2.2: Preview Token Lifecycle + Validation (mosaic_preview_token)
  // --------------------------------------------------------------------------
  localparam int unsigned UC_TOK_SLOTS = 16;
  logic        uc_tok_create_valid_c, uc_tok_create_ack_w;
  logic [3:0]  uc_tok_create_slot_w;
  logic [7:0]  uc_tok_create_gen_w;

  // Track live slot metadata locally to free, attach at dispatch, and drain cleanly
  logic                    uc_tok_meta_live_q     [0:UC_TOK_SLOTS-1];
  logic                    uc_tok_meta_ready_q    [0:UC_TOK_SLOTS-1];
  logic                    uc_tok_meta_attached_q [0:UC_TOK_SLOTS-1];
  logic                    uc_tok_meta_issued_q   [0:UC_TOK_SLOTS-1];
  logic                    uc_tok_meta_draining_q [0:UC_TOK_SLOTS-1];
  logic [CORE_IDX_W-1:0]   uc_tok_meta_rob_q      [0:UC_TOK_SLOTS-1];
  logic [CORE_RGEN_W-1:0]  uc_tok_meta_gen_q      [0:UC_TOK_SLOTS-1];
  logic [7:0]              uc_tok_meta_tgen_q     [0:UC_TOK_SLOTS-1];
  logic [15:0]             uc_tok_meta_occid_q    [0:UC_TOK_SLOTS-1];
  logic [63:0]             uc_tok_meta_va_q       [0:UC_TOK_SLOTS-1];

  localparam int unsigned UC_SH_SLOTS = 8;
  logic        uc_sh_slot_live_q     [0:UC_SH_SLOTS-1];
  logic        uc_sh_slot_draining_q [0:UC_SH_SLOTS-1];
  logic [7:0]  uc_sh_slot_wid_q      [0:UC_SH_SLOTS-1];
  logic [3:0]  uc_sh_slot_wgen_q     [0:UC_SH_SLOTS-1];
  logic [7:0]  uc_sh_slot_sgen_q     [0:UC_SH_SLOTS-1];
  logic [7:0]  uc_sh_slot_lgen_q     [0:UC_SH_SLOTS-1];
  logic [7:0]  uc_sh_slot_cgen_q     [0:UC_SH_SLOTS-1];
  logic        uc_imc_bus_squashed_q;

  logic [31:0] uc_tok_live_cnt_w, uc_tok_consumed_cnt_w, uc_tok_dropped_cnt_w;
  logic        uc_tok_cancel_all_c, uc_spec_wrong_path_c;
  assign uc_spec_wrong_path_c = trap_decision || (redirect_valid && (fe_bpu_en_i || arb_sys_redirect));
  assign uc_tok_cancel_all_c  = redirect_valid || trap_decision || loc_fence_valid_c ||
                                tlb_satp_write || tlb_sfence_valid || uc_b2_en_fall_c ||
                                uc_l0_wrap_flush_c ||
                                (unconv_bctrl_en_i && uc_bctrl_stop_admit);

  assign uc_tok_free_avail_c   = (uc_tok_live_cnt_w < 32'd14);
  assign uc_tok_create_valid_c = uc_b2_en_c && !uc_tok_cancel_all_c &&
                                 uc_mpp_prev_valid_w && !uc_mpp_prev_is_store_w;

  // 1-cycle pipeline from MPP+Token create -> IMC preview request + Token issue
  logic        uc_prev_pipe_valid_q;
  logic [63:0] uc_prev_pipe_pa_q, uc_prev_pipe_va_q;
  logic [1:0]  uc_prev_pipe_size_q;
  logic [3:0]  uc_prev_pipe_slot_q;
  logic [7:0]  uc_prev_pipe_tgen_q;

  // Registered completion queue for up to 4 simultaneous IMC waiter completions
  localparam int unsigned UC_RSP_Q_N = 8;
  logic        uc_rsp_q_valid [0:UC_RSP_Q_N-1];
  logic [7:0]  uc_rsp_q_wid   [0:UC_RSP_Q_N-1];
  logic [3:0]  uc_rsp_q_wgen  [0:UC_RSP_Q_N-1];
  logic [63:0] uc_rsp_q_data  [0:UC_RSP_Q_N-1];
  logic        uc_rsp_q_fault [0:UC_RSP_Q_N-1];
  logic [2:0]  uc_rsp_q_head_q, uc_rsp_q_tail_q;
  logic [3:0]  uc_rsp_q_cnt_q;

  logic        uc_tok_resp_pop_c;
  logic        uc_sh_resp_pop_c;
  logic [3:0]  uc_rsp_head_slot_c;
  logic        uc_rsp_tok_match_c;
  assign uc_rsp_head_slot_c = uc_rsp_q_wid[uc_rsp_q_head_q][3:0];
  assign uc_rsp_tok_match_c = uc_tok_meta_live_q[uc_rsp_head_slot_c] &&
                              !uc_tok_meta_ready_q[uc_rsp_head_slot_c] &&
                              (uc_tok_meta_tgen_q[uc_rsp_head_slot_c][3:0] == uc_rsp_q_wgen[uc_rsp_q_head_q]);
  assign uc_tok_resp_pop_c = uc_rsp_q_valid[uc_rsp_q_head_q] && !uc_rsp_q_wid[uc_rsp_q_head_q][7] &&
                             uc_rsp_tok_match_c;
  assign uc_sh_resp_pop_c  = uc_rsp_q_valid[uc_rsp_q_head_q] &&  uc_rsp_q_wid[uc_rsp_q_head_q][7];

  // Atomic drain pump (checks only registered state to avoid IMC cancel<->resp loops)
  logic        uc_drain_tok_v_c;
  logic [3:0]  uc_drain_tok_slot_c;
  logic        uc_drain_sh_v_c;
  logic [2:0]  uc_drain_sh_slot_c;
  logic        uc_tok_resp_to_tok_v_c;
  logic [3:0]  uc_tok_resp_to_tok_slot_c;
  logic [7:0]  uc_tok_resp_to_tok_gen_c;
  logic        uc_tok_resp_to_tok_fault_c;
  logic        uc_imc_cancel_v_c;
  logic [7:0]  uc_imc_cancel_id_c;
  logic [3:0]  uc_imc_cancel_gen_c;

  always_comb begin : uc_drain_pump_comb
    logic in_rsp_q_v;
    logic in_rsp_q_sh_v;
    uc_drain_tok_v_c    = 1'b0;
    uc_drain_tok_slot_c = 4'd0;
    uc_drain_sh_v_c     = 1'b0;
    uc_drain_sh_slot_c  = 3'd0;
    in_rsp_q_v          = 1'b0;
    in_rsp_q_sh_v       = 1'b0;

    if (!uc_tok_resp_pop_c) begin
      for (int unsigned ts = 0; ts < UC_TOK_SLOTS; ts++) begin
        if (!uc_drain_tok_v_c && uc_tok_meta_live_q[ts] && uc_tok_meta_draining_q[ts]) begin
          in_rsp_q_v = 1'b0;
          for (int unsigned q = 0; q < UC_RSP_Q_N; q++) begin
            if (uc_rsp_q_valid[q] && !uc_rsp_q_wid[q][7] &&
                (uc_rsp_q_wid[q][3:0] == 4'(ts)) &&
                (uc_rsp_q_wgen[q] == uc_tok_meta_tgen_q[ts][3:0])) begin
              in_rsp_q_v = 1'b1;
            end
          end
          if (!in_rsp_q_v) begin
            uc_drain_tok_v_c    = 1'b1;
            uc_drain_tok_slot_c = 4'(ts);
          end
        end
      end
    end

    if (!uc_drain_tok_v_c && !uc_sh_resp_pop_c) begin
      for (int unsigned ks = 0; ks < UC_SH_SLOTS; ks++) begin
        if (!uc_drain_sh_v_c && uc_sh_slot_live_q[ks] && uc_sh_slot_draining_q[ks]) begin
          in_rsp_q_sh_v = 1'b0;
          for (int unsigned q = 0; q < UC_RSP_Q_N; q++) begin
            if (uc_rsp_q_valid[q] && uc_rsp_q_wid[q][7] &&
                (uc_rsp_q_wid[q][2:0] == 3'(ks)) &&
                (uc_rsp_q_wgen[q] == uc_sh_slot_wgen_q[ks])) begin
              in_rsp_q_sh_v = 1'b1;
            end
          end
          if (!in_rsp_q_sh_v) begin
            uc_drain_sh_v_c    = 1'b1;
            uc_drain_sh_slot_c = 3'(ks);
          end
        end
      end
    end
  end

  assign uc_tok_resp_to_tok_v_c     = uc_tok_resp_pop_c || uc_drain_tok_v_c;
  assign uc_tok_resp_to_tok_slot_c  = uc_tok_resp_pop_c ? uc_rsp_head_slot_c : uc_drain_tok_slot_c;
  assign uc_tok_resp_to_tok_gen_c   = uc_tok_meta_tgen_q[uc_tok_resp_to_tok_slot_c];
  assign uc_tok_resp_to_tok_fault_c = uc_tok_resp_pop_c
                                    ? (uc_rsp_q_fault[uc_rsp_q_head_q] || uc_tok_meta_draining_q[uc_rsp_head_slot_c] || uc_tok_cancel_all_c)
                                    : 1'b1;
  assign uc_imc_cancel_v_c          = uc_drain_tok_v_c || uc_drain_sh_v_c;
  assign uc_imc_cancel_id_c         = uc_drain_tok_v_c ? {4'd0, uc_drain_tok_slot_c} : uc_sh_slot_wid_q[uc_drain_sh_slot_c];
  assign uc_imc_cancel_gen_c        = uc_drain_tok_v_c ? uc_tok_meta_tgen_q[uc_drain_tok_slot_c][3:0] : uc_sh_slot_wgen_q[uc_drain_sh_slot_c];

  // Attach token to load at dispatch (1+ cycles before lq_tx_valid executes)
  logic                     uc_tok_attach_hit_c;
  logic [3:0]               uc_tok_attach_slot_c;
  logic [63:0]              uc_disp_mem_va_c;
  logic [CORE_IDX_W-1:0]    uc_disp_mem_ridx_c;
  logic [CORE_RGEN_W-1:0]   uc_disp_mem_rgen_c;
  assign uc_disp_mem_va_c   = disp_mem_base_pm + disp_mem_imm_pm;
  assign uc_disp_mem_ridx_c = disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
  assign uc_disp_mem_rgen_c = disp_mem_id[CORE_UOP_W +: CORE_RGEN_W];

  always_comb begin
    uc_tok_attach_hit_c  = 1'b0;
    uc_tok_attach_slot_c = 4'd0;
    if (uc_b2_en_c && !uc_tok_cancel_all_c && disp_mem_valid && disp_mem_ready && !disp_mem_is_store &&
        !disp_mem_is_amo && !disp_mem_is_lr && !disp_mem_is_sc) begin
      for (int unsigned ts = 0; ts < UC_TOK_SLOTS; ts++) begin
        if (!uc_tok_attach_hit_c && uc_tok_meta_live_q[ts] && !uc_tok_meta_draining_q[ts] &&
            !uc_tok_meta_attached_q[ts] &&
            !(uc_prev_pipe_valid_q && (uc_prev_pipe_slot_q == 4'(ts))) &&
            (uc_tok_meta_va_q[ts] == uc_disp_mem_va_c)) begin
          uc_tok_attach_hit_c  = 1'b1;
          uc_tok_attach_slot_c = 4'(ts);
        end
      end
    end
  end

  // Match real demand load against attached preview token at lq_tx_valid
  logic        uc_tok_val_hit_slot_c;
  logic [3:0]  uc_tok_val_slot_c;
  logic        uc_tok_late_drop_c;
  logic [3:0]  uc_tok_late_slot_c;
  always_comb begin
    uc_tok_val_hit_slot_c = 1'b0;
    uc_tok_val_slot_c     = 4'd0;
    uc_tok_late_drop_c    = 1'b0;
    uc_tok_late_slot_c    = 4'd0;
    if (uc_b2_en_c && lq_tx_valid && !lq_tx_req.we && !amo_active_c &&
        !lq_tx_req.is_amo && !lq_tx_req.is_lr && !lq_tx_req.is_sc) begin
      for (int unsigned ts = 0; ts < UC_TOK_SLOTS; ts++) begin
        if (uc_tok_meta_live_q[ts] && !uc_tok_meta_draining_q[ts] && uc_tok_meta_attached_q[ts] &&
            (uc_tok_meta_rob_q[ts] == lq_tx_req.id.rob_index) &&
            (uc_tok_meta_gen_q[ts] == lq_tx_req.id.rob_gen)) begin
          if (uc_l0_fast_cand_c && uc_tok_meta_ready_q[ts] && !uc_tok_val_hit_slot_c) begin
            uc_tok_val_hit_slot_c = 1'b1;
            uc_tok_val_slot_c     = 4'(ts);
          end else if (lq_tx_ready && !uc_tok_late_drop_c) begin
            uc_tok_late_drop_c = 1'b1;
            uc_tok_late_slot_c = 4'(ts);
          end
        end
      end
    end
  end

  logic        uc_tok_val_pass_w, uc_tok_val_fallback_w;
  logic [63:0] uc_tok_val_data_w;
  logic        uc_tok_consume_q;
  logic [3:0]  uc_tok_consume_slot_q;
  logic [7:0]  uc_tok_consume_tgen_q;
  logic        uc_tok_fallback_cancel_q;
  logic [3:0]  uc_tok_fallback_slot_q;
  logic [7:0]  uc_tok_fallback_tgen_q;
  logic        uc_tok_rej_pend_q;
  logic [3:0]  uc_tok_rej_slot_q;
  logic [7:0]  uc_tok_rej_tgen_q;

  logic        uc_imc_prev_req_valid_c;
  logic        uc_imc_prev_accepted_w, uc_imc_prev_coalesced_w, uc_imc_prev_rejected_w;

  mosaic_preview_token u_uc_preview_token (
      .clk_i                 (clk),
      .rst_i                 (rst),
      .create_valid_i        (uc_tok_create_valid_c),
      .create_occ_id_i       (uc_mpp_prev_occ_w),
      .create_occ_gen_i      (8'd1),
      .create_pred_va_i      (uc_mpp_prev_va_w),
      .create_pred_pa_i      (uc_mpp_prev_pa_w),
      .create_size_i         (uc_mpp_prev_size_w),
      .create_asid_gen_i     (uc_mpp_asid_gen_w),
      .create_perm_gen_i     (uc_perm_gen_q),
      .create_line_ver_i     (uc_line_ver_q),
      .create_ack_o          (uc_tok_create_ack_w),
      .create_slot_o         (uc_tok_create_slot_w),
      .create_tok_gen_o      (uc_tok_create_gen_w),
      .issue_valid_i         (uc_prev_pipe_valid_q && !uc_tok_cancel_all_c &&
                              (uc_imc_prev_accepted_w || uc_imc_prev_coalesced_w)),
      .issue_slot_i          (uc_prev_pipe_slot_q),
      .issue_tok_gen_i       (uc_prev_pipe_tgen_q),
      .resp_valid_i          (uc_tok_resp_to_tok_v_c),
      .resp_slot_i           (uc_tok_resp_to_tok_slot_c),
      .resp_tok_gen_i        (uc_tok_resp_to_tok_gen_c),
      .resp_data_i           (uc_tok_resp_pop_c ? uc_rsp_q_data[uc_rsp_q_head_q] : 64'd0),
      .resp_line_ver_i       (uc_line_ver_q),
      .resp_fault_i          (uc_tok_resp_to_tok_fault_c),
      .attach_valid_i        (uc_tok_attach_hit_c),
      .attach_slot_i         (uc_tok_attach_slot_c),
      .attach_tok_gen_i      (uc_tok_meta_tgen_q[uc_tok_attach_slot_c]),
      .attach_occ_id_i       (uc_tok_meta_occid_q[uc_tok_attach_slot_c]),
      .attach_occ_gen_i      (8'd1),
      .attach_rob_idx_i      (6'(uc_disp_mem_ridx_c)),
      .attach_attempt_gen_i  (4'(uc_disp_mem_rgen_c)),
      .attach_ack_o          (),
      .val_valid_i           (uc_tok_val_hit_slot_c),
      .val_slot_i            (uc_tok_val_slot_c),
      .val_tok_gen_i         (uc_tok_meta_tgen_q[uc_tok_val_slot_c]),
      .val_occ_id_i          (uc_tok_meta_occid_q[uc_tok_val_slot_c]),
      .val_occ_gen_i         (8'd1),
      .val_rob_idx_i         (6'(lq_tx_req.id.rob_index)),
      .val_attempt_gen_i     (4'(lq_tx_req.id.rob_gen)),
      .val_actual_pa_i       (uc_l0_pa_c),
      .val_actual_size_i     (lq_tx_req.size[1:0]),
      .cur_asid_gen_i        (uc_mpp_asid_gen_w),
      .cur_perm_gen_i        (uc_perm_gen_q),
      .cur_line_ver_i        (uc_line_ver_q),
      .sq_older_overlap_i    (uc_l0_sq_overlap_c || sq_inflight),
      .sq_unresolved_older_i (st_fifo_cnt_q != '0),
      .val_pass_o            (uc_tok_val_pass_w),
      .val_fallback_o        (uc_tok_val_fallback_w),
      .val_data_o            (uc_tok_val_data_w),
      .consume_valid_i       (uc_tok_consume_q),
      .consume_slot_i        (uc_tok_consume_slot_q),
      .consume_tok_gen_i     (uc_tok_consume_tgen_q),
      .cancel_valid_i        (uc_tok_cancel_all_c || uc_tok_fallback_cancel_q),
      .cancel_all_i          (uc_tok_cancel_all_c),
      .cancel_by_occ_i       (1'b0),
      .cancel_slot_i         (uc_tok_fallback_slot_q),
      .cancel_tok_gen_i      (uc_tok_fallback_tgen_q),
      .cancel_occ_id_i       (16'd0),
      .cancel_occ_gen_i      (8'd0),
      .dbg_slot_i            (4'd0),
      .dbg_state_o           (),
      .dbg_tok_gen_o         (),
      .dbg_inflight_o        (),
      .dbg_data_ready_o      (),
      .dbg_attached_o        (),
      .dbg_pred_va_o         (),
      .created_ctr_o         (),
      .live_ctr_o            (uc_tok_live_cnt_w),
      .consumed_ctr_o        (uc_tok_consumed_cnt_w),
      .dropped_ctr_o         (uc_tok_dropped_cnt_w),
      .draining_ctr_o        (),
      .conservation_ok_o     ()
  );
  assign o_unconv_tok_val_hit_cnt  = unconv_mpp_en_i ? uc_tok_consumed_cnt_w : 32'd0;
  assign o_unconv_tok_fallback_cnt = unconv_mpp_en_i ? uc_tok_dropped_cnt_w  : 32'd0;

  // --------------------------------------------------------------------------
  // B2.3: Idle-Bandwidth Memory Controller & Stride Predictor (mosaic_imc)
  //       + Critical-Sector (16B / 2-Beat) Serializer on MEM_OWN_IMC
  // --------------------------------------------------------------------------
  logic         uc_imc_mem_req_valid_w, uc_imc_mem_req_ready_c;
  logic [2:0]   uc_imc_mem_req_mshr_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]  uc_imc_mem_req_paline_w;
  /* verilator lint_on UNUSEDSIGNAL */

  logic [2:0]   uc_imc_bus_mshr_q;
  logic [57:0]  uc_imc_bus_paline_q;
  logic [2:0]   uc_imc_bus_beat_q;
  logic [511:0] uc_imc_bus_data_q;
  logic         uc_imc_bus_fault_q;
  logic [3:0]   uc_imc_bus_sect_mask_q;
  logic [7:0]   uc_imc_bus_fetched_q;
  logic         uc_imc_bus_done_q;
  logic         uc_imc_bus_done_fault_q;
  logic [2:0]   uc_imc_bus_done_mshr_q;
  logic [57:0]  uc_imc_bus_done_paline_q;
  logic [511:0] uc_imc_bus_done_data_q;
  logic [3:0]   uc_imc_bus_done_sect_mask_q;

  // Pending 16B sector mask tracking per preview line
  logic [7:0]   uc_imc_pend_val_q;
  logic [57:0]  uc_imc_pend_pa_q   [0:7];
  logic [3:0]   uc_imc_pend_sect_q [0:7];

  logic [3:0]   uc_imc_resp_valid_w;
  logic [31:0]  uc_imc_resp_wid_w;
  logic [15:0]  uc_imc_resp_wgen_w;
  logic [255:0] uc_imc_resp_data_w;
  logic [3:0]   uc_imc_resp_fault_w;

  function automatic logic [3:0] uc_find_next_beat_unfetched(
      input logic [3:0] sect_mask,
      input logic [7:0] fetched_mask
  );
    logic [3:0] res;
    begin
      res = 4'd8;
      for (int unsigned b = 0; b < 8; b++) begin
        if (sect_mask[b[2:1]] && !fetched_mask[b] && (res == 4'd8)) begin
          res = b[3:0];
        end
      end
      uc_find_next_beat_unfetched = res;
    end
  endfunction

  assign uc_imc_bus_req_valid = uc_imc_bus_active_q && !uc_imc_bus_inflight_q &&
                                uc_b2_en_c && !uc_imc_bus_dirty_q &&
                                !ptw_mem_req_valid && !iptw_mem_req_valid &&
                                !vec_mem_req_valid;
  assign uc_imc_bus_req.we     = 1'b0;
  assign uc_imc_bus_req.addr   = {uc_imc_bus_paline_q, uc_imc_bus_beat_q, 3'b000};
  assign uc_imc_bus_req.size   = mosaic_pkg::SZ_DBL;
  assign uc_imc_bus_req.wstrb  = 8'h00;
  assign uc_imc_bus_req.wdata  = 64'd0;
  assign uc_imc_bus_req.amo    = 1'b0;
  assign uc_imc_bus_req.amo_op = mosaic_pkg::AMO_ADD;
  assign uc_imc_bus_req.aq     = 1'b0;
  assign uc_imc_bus_req.rl     = 1'b0;

  assign uc_imc_mem_req_ready_c = !uc_imc_bus_active_q && uc_b2_en_c;

  logic uc_imc_line_inval_evt_c;
  assign uc_imc_line_inval_evt_c =
      (ep_mem_req_valid && ep_mem_req_ready && (ep_mem_req.we || ep_mem_req.amo)) ||
      (vec_mem_req_valid && vec_mem_req_ready && vec_mem_req_we) ||
      (ser_take_c && ser_is_amo_c) || ext_write_valid || loc_fence_valid_c ||
      tlb_satp_write || tlb_sfence_valid || dcache_inv_valid;

  always_ff @(posedge clk) begin
    if (rst) begin
      uc_fetch_l1_pend_q       <= 1'b0;
      uc_fetch_l1_pc_q         <= 64'd0;
      uc_fetch_l1_bits_q       <= 32'd0;
      uc_fetch_l1_rvc_q        <= 1'b0;
      uc_acc_throttle_q        <= 1'b0;
      uc_acc_ctr_q             <= 5'd16;
      uc_acc_cool_q            <= 8'd0;
      uc_prev_pipe_valid_q     <= 1'b0;
      uc_prev_pipe_pa_q        <= 64'd0;
      uc_prev_pipe_va_q        <= 64'd0;
      uc_prev_pipe_size_q      <= 2'd0;
      uc_prev_pipe_slot_q      <= 4'd0;
      uc_prev_pipe_tgen_q      <= 8'd0;
      uc_tok_consume_q         <= 1'b0;
      uc_tok_consume_slot_q    <= 4'd0;
      uc_tok_consume_tgen_q    <= 8'd0;
      uc_tok_fallback_cancel_q <= 1'b0;
      uc_tok_fallback_slot_q   <= 4'd0;
      uc_tok_fallback_tgen_q   <= 8'd0;
      uc_tok_rej_pend_q        <= 1'b0;
      uc_tok_rej_slot_q        <= 4'd0;
      uc_tok_rej_tgen_q        <= 8'd0;
      for (int i = 0; i < UC_TOK_SLOTS; i++) begin
        uc_tok_meta_live_q[i]     <= 1'b0;
        uc_tok_meta_ready_q[i]    <= 1'b0;
        uc_tok_meta_attached_q[i] <= 1'b0;
        uc_tok_meta_issued_q[i]   <= 1'b0;
        uc_tok_meta_draining_q[i] <= 1'b0;
        uc_tok_meta_rob_q[i]      <= {CORE_IDX_W{1'b0}};
        uc_tok_meta_gen_q[i]      <= {CORE_RGEN_W{1'b0}};
        uc_tok_meta_tgen_q[i]     <= 8'd0;
        uc_tok_meta_occid_q[i]    <= 16'd0;
        uc_tok_meta_va_q[i]       <= 64'd0;
      end
      for (int i = 0; i < UC_SH_SLOTS; i++) begin
        uc_sh_slot_live_q[i]     <= 1'b0;
        uc_sh_slot_draining_q[i] <= 1'b0;
        uc_sh_slot_wid_q[i]      <= 8'd0;
        uc_sh_slot_wgen_q[i]     <= 4'd0;
        uc_sh_slot_sgen_q[i]     <= 8'd0;
        uc_sh_slot_lgen_q[i]     <= 8'd0;
        uc_sh_slot_cgen_q[i]     <= 8'd0;
      end
      uc_imc_bus_squashed_q    <= 1'b0;
      uc_imc_pend_val_q        <= 8'd0;
      for (int i = 0; i < 8; i++) begin
        uc_imc_pend_pa_q[i]   <= 58'd0;
        uc_imc_pend_sect_q[i] <= 4'd0;
      end
      uc_imc_bus_active_q        <= 1'b0;
      uc_imc_bus_mshr_q          <= 3'd0;
      uc_imc_bus_paline_q        <= 58'd0;
      uc_imc_bus_beat_q          <= 3'd0;
      uc_imc_bus_inflight_q      <= 1'b0;
      uc_imc_bus_data_q          <= 512'd0;
      uc_imc_bus_fault_q         <= 1'b0;
      uc_imc_bus_dirty_q         <= 1'b0;
      uc_imc_bus_sect_mask_q     <= 4'd0;
      uc_imc_bus_fetched_q       <= 8'd0;
      uc_imc_bus_done_q          <= 1'b0;
      uc_imc_bus_done_fault_q    <= 1'b0;
      uc_imc_bus_done_mshr_q     <= 3'd0;
      uc_imc_bus_done_paline_q   <= 58'd0;
      uc_imc_bus_done_data_q     <= 512'd0;
      uc_imc_bus_done_sect_mask_q<= 4'd0;
      for (int i = 0; i < UC_RSP_Q_N; i++) begin
        uc_rsp_q_valid[i] <= 1'b0;
        uc_rsp_q_wid[i]   <= 8'd0;
        uc_rsp_q_wgen[i]  <= 4'd0;
        uc_rsp_q_data[i]  <= 64'd0;
        uc_rsp_q_fault[i] <= 1'b0;
      end
      uc_rsp_q_head_q <= 3'd0;
      uc_rsp_q_tail_q <= 3'd0;
      uc_rsp_q_cnt_q  <= 4'd0;
    end else begin
      uc_imc_bus_done_q        <= 1'b0;
      uc_tok_consume_q         <= 1'b0;
      uc_tok_fallback_cancel_q <= 1'b0;

      // Buffer Lane 1 load if Lane 0 and Lane 1 were both scalar loads in a 2-wide fetch
      if (!fe_fast_fetch_en_i || !uc_b2_en_c || redirect_valid) begin
        uc_fetch_l1_pend_q <= 1'b0;
      end else if (!(uc_b3_en_c && uc_sh_probe_valid_w)) begin
        logic l0_ld, l1_ld;
        l0_ld = iq_push_valid && !fe_pkt_fault_c[0] && !fe_pkt_pmp_c[0] &&
                grp_ctl[0].valid && (grp_ctl[0].mem_kind == mosaic_pkg::MEM_LOAD);
        l1_ld = (CORE_DECODE_W >= 2) && iq_push_valid &&
                (iq_push_count == CORE_GRP_CNT_W'(2)) &&
                !fe_pkt_fault_c[FE_L1_DEC_I] && !fe_pkt_pmp_c[FE_L1_DEC_I] &&
                grp_ctl[FE_L1_DEC_I].valid && (grp_ctl[FE_L1_DEC_I].mem_kind == mosaic_pkg::MEM_LOAD);
        if (l0_ld && l1_ld) begin
          uc_fetch_l1_pend_q <= 1'b1;
          uc_fetch_l1_pc_q   <= grp_lane_pc[FE_L1_DEC_I];
          uc_fetch_l1_bits_q <= grp_lane_bits[FE_L1_DEC_I];
          uc_fetch_l1_rvc_q  <= (grp_lane_len[FE_L1_DEC_I] == 3'd2);
        end else if (!l0_ld && !l1_ld) begin
          uc_fetch_l1_pend_q <= 1'b0;
        end
      end

      // Accuracy saturating throttle for adverse workloads
      if (!uc_b2_en_c) begin
        uc_acc_throttle_q <= 1'b0;
        uc_acc_ctr_q      <= 5'd16;
        uc_acc_cool_q     <= 8'd0;
      end else if (uc_acc_throttle_q) begin
        if (uc_acc_cool_q == 8'd0) begin
          uc_acc_throttle_q <= 1'b0;
          uc_acc_ctr_q      <= 5'd8;
        end else begin
          uc_acc_cool_q <= uc_acc_cool_q - 8'd1;
        end
      end else begin
        logic hit_ev, waste_ev;
        logic [5:0] nxt_sc;
        hit_ev   = (uc_tok_val_hit_slot_c && uc_tok_val_pass_w && uc_l0_fast_fire_c) ||
                   (lq_tx_valid && uc_l0_fast_fire_c);
        waste_ev = (uc_tok_val_hit_slot_c && !(uc_tok_val_pass_w && uc_l0_fast_fire_c)) ||
                   uc_tok_late_drop_c || (uc_imc_bus_done_q && !uc_imc_bus_done_fault_q);
        nxt_sc = {1'b0, uc_acc_ctr_q};
        if (hit_ev && !waste_ev) begin
          nxt_sc = (nxt_sc + 6'd3 > 6'd24) ? 6'd24 : (nxt_sc + 6'd3);
        end else if (waste_ev && !hit_ev) begin
          nxt_sc = (nxt_sc <= 6'd2) ? 6'd0 : (nxt_sc - 6'd2);
        end else if (hit_ev && waste_ev) begin
          nxt_sc = (nxt_sc + 6'd1 > 6'd24) ? 6'd24 : (nxt_sc + 6'd1);
        end
        uc_acc_ctr_q <= nxt_sc[4:0];
        if (nxt_sc <= 6'd4) begin
          uc_acc_throttle_q <= 1'b1;
          uc_acc_cool_q     <= 8'd255;
        end
      end

      // Token pipeline stage 1
      if (uc_tok_cancel_all_c || !uc_b2_en_c) begin
        uc_prev_pipe_valid_q <= 1'b0;
      end else begin
        uc_prev_pipe_valid_q <= uc_tok_create_valid_c && uc_tok_create_ack_w;
        uc_prev_pipe_pa_q    <= uc_mpp_prev_pa_w;
        uc_prev_pipe_va_q    <= uc_mpp_prev_va_w;
        uc_prev_pipe_size_q  <= uc_mpp_prev_size_w;
        uc_prev_pipe_slot_q  <= uc_tok_create_slot_w;
        uc_prev_pipe_tgen_q  <= uc_tok_create_gen_w;
      end

      // Local token metadata mirror (drain-safe across redirects/fences/late-drops)
      if (uc_tok_cancel_all_c) begin
        for (int i = 0; i < UC_TOK_SLOTS; i++) begin
          if (uc_tok_meta_live_q[i] && uc_tok_meta_issued_q[i] && !uc_tok_meta_ready_q[i] &&
              !(uc_tok_resp_to_tok_v_c && (uc_tok_resp_to_tok_slot_c == 4'(i)))) begin
            uc_tok_meta_draining_q[i] <= 1'b1;
            uc_tok_meta_attached_q[i] <= 1'b0;
          end else begin
            uc_tok_meta_live_q[i]     <= 1'b0;
            uc_tok_meta_ready_q[i]    <= 1'b0;
            uc_tok_meta_attached_q[i] <= 1'b0;
            uc_tok_meta_issued_q[i]   <= 1'b0;
            uc_tok_meta_draining_q[i] <= 1'b0;
          end
        end
        uc_tok_rej_pend_q <= 1'b0;
      end else begin
        logic did_fb_v, did_rej_v;
        did_fb_v  = 1'b0;
        did_rej_v = uc_prev_pipe_valid_q && uc_imc_prev_rejected_w;
        if (uc_tok_create_valid_c && uc_tok_create_ack_w) begin
          uc_tok_meta_live_q[uc_tok_create_slot_w]     <= 1'b1;
          uc_tok_meta_ready_q[uc_tok_create_slot_w]    <= 1'b0;
          uc_tok_meta_attached_q[uc_tok_create_slot_w] <= 1'b0;
          uc_tok_meta_issued_q[uc_tok_create_slot_w]   <= 1'b0;
          uc_tok_meta_draining_q[uc_tok_create_slot_w] <= 1'b0;
          uc_tok_meta_tgen_q[uc_tok_create_slot_w]     <= uc_tok_create_gen_w;
          uc_tok_meta_occid_q[uc_tok_create_slot_w]    <= uc_mpp_prev_occ_w;
          uc_tok_meta_va_q[uc_tok_create_slot_w]       <= uc_mpp_prev_va_w;
        end
        if (uc_prev_pipe_valid_q && (uc_imc_prev_accepted_w || uc_imc_prev_coalesced_w)) begin
          uc_tok_meta_issued_q[uc_prev_pipe_slot_q] <= 1'b1;
        end
        if (did_rej_v) begin
          uc_tok_meta_live_q[uc_prev_pipe_slot_q]     <= 1'b0;
          uc_tok_meta_ready_q[uc_prev_pipe_slot_q]    <= 1'b0;
          uc_tok_meta_attached_q[uc_prev_pipe_slot_q] <= 1'b0;
          uc_tok_meta_issued_q[uc_prev_pipe_slot_q]   <= 1'b0;
          uc_tok_meta_draining_q[uc_prev_pipe_slot_q] <= 1'b0;
        end
        if (uc_tok_resp_to_tok_v_c) begin
          logic [3:0] rs_v;
          rs_v = uc_tok_resp_to_tok_slot_c;
          uc_tok_meta_issued_q[rs_v] <= 1'b0;
          if (uc_tok_resp_to_tok_fault_c || uc_tok_meta_draining_q[rs_v]) begin
            uc_tok_meta_live_q[rs_v]     <= 1'b0;
            uc_tok_meta_ready_q[rs_v]    <= 1'b0;
            uc_tok_meta_attached_q[rs_v] <= 1'b0;
            uc_tok_meta_draining_q[rs_v] <= 1'b0;
          end else begin
            uc_tok_meta_ready_q[rs_v] <= 1'b1;
          end
        end
        if (uc_tok_attach_hit_c) begin
          uc_tok_meta_attached_q[uc_tok_attach_slot_c] <= 1'b1;
          uc_tok_meta_rob_q[uc_tok_attach_slot_c]      <= uc_disp_mem_ridx_c;
          uc_tok_meta_gen_q[uc_tok_attach_slot_c]      <= uc_disp_mem_rgen_c;
        end
        if (uc_tok_val_hit_slot_c) begin
          uc_tok_meta_live_q[uc_tok_val_slot_c]     <= 1'b0;
          uc_tok_meta_ready_q[uc_tok_val_slot_c]    <= 1'b0;
          uc_tok_meta_attached_q[uc_tok_val_slot_c] <= 1'b0;
          uc_tok_meta_issued_q[uc_tok_val_slot_c]   <= 1'b0;
          uc_tok_meta_draining_q[uc_tok_val_slot_c] <= 1'b0;
          if (uc_tok_val_pass_w && !uc_tok_val_fallback_w && uc_l0_fast_fire_c) begin
            uc_tok_consume_q      <= 1'b1;
            uc_tok_consume_slot_q <= uc_tok_val_slot_c;
            uc_tok_consume_tgen_q <= uc_tok_meta_tgen_q[uc_tok_val_slot_c];
          end else begin
            did_fb_v                 = 1'b1;
            uc_tok_fallback_cancel_q <= 1'b1;
            uc_tok_fallback_slot_q   <= uc_tok_val_slot_c;
            uc_tok_fallback_tgen_q   <= uc_tok_meta_tgen_q[uc_tok_val_slot_c];
          end
        end else if (uc_tok_late_drop_c) begin
          uc_tok_meta_attached_q[uc_tok_late_slot_c] <= 1'b0;
          if (uc_tok_meta_issued_q[uc_tok_late_slot_c] && !uc_tok_meta_ready_q[uc_tok_late_slot_c] &&
              !(uc_tok_resp_to_tok_v_c && (uc_tok_resp_to_tok_slot_c == uc_tok_late_slot_c))) begin
            uc_tok_meta_draining_q[uc_tok_late_slot_c] <= 1'b1;
          end else begin
            uc_tok_meta_live_q[uc_tok_late_slot_c]     <= 1'b0;
            uc_tok_meta_ready_q[uc_tok_late_slot_c]    <= 1'b0;
            uc_tok_meta_issued_q[uc_tok_late_slot_c]   <= 1'b0;
            uc_tok_meta_draining_q[uc_tok_late_slot_c] <= 1'b0;
          end
          did_fb_v                 = 1'b1;
          uc_tok_fallback_cancel_q <= 1'b1;
          uc_tok_fallback_slot_q   <= uc_tok_late_slot_c;
          uc_tok_fallback_tgen_q   <= uc_tok_meta_tgen_q[uc_tok_late_slot_c];
        end
        if (did_rej_v) begin
          if (!did_fb_v && !uc_tok_rej_pend_q) begin
            uc_tok_fallback_cancel_q <= 1'b1;
            uc_tok_fallback_slot_q   <= uc_prev_pipe_slot_q;
            uc_tok_fallback_tgen_q   <= uc_prev_pipe_tgen_q;
          end else begin
            uc_tok_rej_pend_q <= 1'b1;
            uc_tok_rej_slot_q <= uc_prev_pipe_slot_q;
            uc_tok_rej_tgen_q <= uc_prev_pipe_tgen_q;
          end
        end else if (!did_fb_v && uc_tok_rej_pend_q) begin
          uc_tok_rej_pend_q        <= 1'b0;
          uc_tok_fallback_cancel_q <= 1'b1;
          uc_tok_fallback_slot_q   <= uc_tok_rej_slot_q;
          uc_tok_fallback_tgen_q   <= uc_tok_rej_tgen_q;
        end
      end

      // Shadow DVR outstanding slot tracker (credit conservation across preemption/reject)
      begin
        logic sh_pf_fire_v;
        sh_pf_fire_v = uc_b2_en_c && !uc_prev_pipe_valid_q && uc_b3_en_c &&
                       uc_sh_pf_req_valid_w && uc_sh_pf_req_ready_c;
        if (uc_tok_cancel_all_c || uc_sh_preempt_c) begin
          for (int i = 0; i < UC_SH_SLOTS; i++) begin
            if (uc_sh_slot_live_q[i]) uc_sh_slot_draining_q[i] <= 1'b1;
          end
        end
        if (uc_sh_resp_pop_c) begin
          logic [2:0] rsp_sh_s_v;
          rsp_sh_s_v = uc_rsp_q_wid[uc_rsp_q_head_q][2:0];
          uc_sh_slot_live_q[rsp_sh_s_v]     <= 1'b0;
          uc_sh_slot_draining_q[rsp_sh_s_v] <= 1'b0;
        end
        if (uc_drain_sh_v_c) begin
          uc_sh_slot_live_q[uc_drain_sh_slot_c]     <= 1'b0;
          uc_sh_slot_draining_q[uc_drain_sh_slot_c] <= 1'b0;
        end
        if (sh_pf_fire_v) begin
          uc_sh_slot_live_q[uc_sh_pf_req_slot_w]     <= 1'b1;
          uc_sh_slot_draining_q[uc_sh_pf_req_slot_w] <= uc_imc_prev_rejected_w ||
                                                        uc_tok_cancel_all_c ||
                                                        uc_sh_preempt_c;
          uc_sh_slot_wid_q[uc_sh_pf_req_slot_w]      <= {1'b1, 2'd0, uc_sh_pf_req_lane_w, uc_sh_pf_req_slot_w};
          uc_sh_slot_wgen_q[uc_sh_pf_req_slot_w]     <= uc_sh_pf_req_sid_w;
          uc_sh_slot_sgen_q[uc_sh_pf_req_slot_w]     <= uc_sh_pf_req_sgen_w;
          uc_sh_slot_lgen_q[uc_sh_pf_req_slot_w]     <= uc_sh_pf_req_lgen_w;
          uc_sh_slot_cgen_q[uc_sh_pf_req_slot_w]     <= uc_sh_pf_req_cgen_w;
        end
      end

      // Track critical 16B sector mask for pending IMC line requests
      begin
        logic         coal_act_v;
        logic         imc_dc_line_hit_v;
        logic [57:0]  p_line_c;
        logic [1:0]   p_sec_c;
        logic [3:0]   smask_cur_c;
        logic [7:0]   fetched_nxt_c;
        logic [7:0]   fetched_nxt_v;
        logic [3:0]   smask_done_v;
        logic [511:0] data_nxt_v;
        p_line_c    = uc_prev_pipe_valid_q ? uc_prev_pipe_pa_q[63:6] : uc_sh_pf_req_addr_w[63:6];
        p_sec_c     = uc_prev_pipe_valid_q ? uc_prev_pipe_pa_q[5:4]  : uc_sh_pf_req_addr_w[5:4];
        coal_act_v  = uc_imc_bus_active_q &&
                      uc_imc_prev_req_valid_c && (uc_imc_prev_accepted_w || uc_imc_prev_coalesced_w) &&
                      (p_line_c == uc_imc_bus_paline_q);
        smask_cur_c = uc_imc_bus_sect_mask_q | (coal_act_v ? (4'd1 << p_sec_c) : 4'd0);
        fetched_nxt_c = uc_imc_bus_fetched_q |
                        ((uc_imc_bus_active_q && uc_imc_bus_inflight_q && uc_imc_bus_rsp_valid)
                         ? (8'd1 << uc_imc_bus_beat_q) : 8'd0);
        imc_dc_line_hit_v = cache_en_i && uc_dc_imc_inflight_q &&
                            dc_cpu_rsp_line_valid && !uc_imc_bus_rsp_fault;

        if (!uc_b2_en_c || (uc_imc_inflight_cnt_w == 32'd0)) begin
          uc_imc_pend_val_q <= 8'd0;
        end else begin
          logic [7:0] pv;
          pv = uc_imc_pend_val_q;
          if (uc_imc_mem_req_valid_w && uc_imc_mem_req_ready_c) begin
            for (int i = 0; i < 8; i++) begin
              if (pv[i] && (uc_imc_pend_pa_q[i] == uc_imc_mem_req_paline_w[63:6])) begin
                pv[i] = 1'b0;
              end
            end
          end
          if (redirect_valid || loc_fence_valid_c) begin
            for (int i = 0; i < 8; i++) begin
              if (pv[i]) uc_imc_pend_sect_q[i] <= 4'b1111;
            end
          end
          if (uc_imc_prev_req_valid_c && (uc_imc_prev_accepted_w || uc_imc_prev_coalesced_w) && !coal_act_v) begin
            logic        found_p_v, free_f_v;
            logic [2:0]  free_i_v;
            found_p_v = 1'b0;
            free_f_v  = 1'b0;
            free_i_v  = 3'd0;
            for (int i = 0; i < 8; i++) begin
              if (pv[i] && (uc_imc_pend_pa_q[i] == p_line_c) && !found_p_v) begin
                uc_imc_pend_sect_q[i] <= uc_imc_pend_sect_q[i] | (4'd1 << p_sec_c);
                found_p_v = 1'b1;
              end else if (!pv[i] && !free_f_v) begin
                free_f_v = 1'b1;
                free_i_v = 3'(i);
              end
            end
            if (!found_p_v && free_f_v) begin
              pv[free_i_v] = 1'b1;
              uc_imc_pend_pa_q[free_i_v]   <= p_line_c;
              uc_imc_pend_sect_q[free_i_v] <= uc_imc_prev_coalesced_w ? 4'b1111 : (4'd1 << p_sec_c);
            end
          end
          uc_imc_pend_val_q <= pv;
        end

        // Critical 16B-sector serializer FSM for IMC fill over 64b dmem
        if (!uc_imc_bus_active_q) begin
          if (uc_imc_mem_req_valid_w && uc_imc_mem_req_ready_c) begin
            logic [3:0] smask_v;
            /* verilator lint_off UNUSEDSIGNAL */
            logic [3:0] bfirst_v;
            /* verilator lint_on UNUSEDSIGNAL */
            smask_v = 4'b1111;
            for (int i = 0; i < 8; i++) begin
              if (uc_imc_pend_val_q[i] && (uc_imc_pend_pa_q[i] == uc_imc_mem_req_paline_w[63:6])) begin
                smask_v = uc_imc_pend_sect_q[i];
              end
            end
            if (uc_imc_prev_req_valid_c && (uc_imc_prev_accepted_w || uc_imc_prev_coalesced_w) &&
                (p_line_c == uc_imc_mem_req_paline_w[63:6])) begin
              smask_v = smask_v | (4'd1 << p_sec_c);
            end
            if (smask_v == 4'b0000) smask_v = 4'b1111;
            bfirst_v = uc_find_next_beat_unfetched(smask_v, 8'd0);
            uc_imc_bus_active_q    <= 1'b1;
            uc_imc_bus_mshr_q      <= uc_imc_mem_req_mshr_w;
            uc_imc_bus_paline_q    <= uc_imc_mem_req_paline_w[63:6];
            uc_imc_bus_sect_mask_q <= smask_v;
            uc_imc_bus_fetched_q   <= 8'd0;
            uc_imc_bus_beat_q      <= bfirst_v[2:0];
            uc_imc_bus_inflight_q  <= 1'b0;
            uc_imc_bus_data_q      <= 512'd0;
            uc_imc_bus_fault_q     <= 1'b0;
            uc_imc_bus_dirty_q     <= 1'b0;
            uc_imc_bus_squashed_q  <= uc_spec_wrong_path_c || loc_fence_valid_c ||
                                      tlb_satp_write || tlb_sfence_valid || uc_b2_en_fall_c ||
                                      uc_l0_wrap_flush_c || uc_imc_line_inval_evt_c;
          end
        end else begin
          uc_imc_bus_sect_mask_q <= smask_cur_c;
          uc_imc_bus_fetched_q   <= fetched_nxt_c;
          if (uc_spec_wrong_path_c || loc_fence_valid_c || tlb_satp_write ||
              tlb_sfence_valid || uc_b2_en_fall_c || uc_l0_wrap_flush_c ||
              uc_imc_line_inval_evt_c || !uc_b2_en_c) begin
            uc_imc_bus_squashed_q <= 1'b1;
          end
          if (uc_imc_line_inval_evt_c || !uc_b2_en_c) begin
            uc_imc_bus_dirty_q <= 1'b1;
          end
          if (uc_imc_bus_req_valid && uc_imc_bus_req_ready) begin
            uc_imc_bus_inflight_q <= 1'b1;
          end
          if (uc_imc_bus_inflight_q && uc_imc_bus_rsp_valid) begin
            logic [3:0] nb_v;
            uc_imc_bus_inflight_q <= 1'b0;
            fetched_nxt_v = fetched_nxt_c;
            smask_done_v  = smask_cur_c;
            data_nxt_v    = uc_imc_bus_data_q;
            data_nxt_v[uc_imc_bus_beat_q*64 +: 64] = uc_imc_bus_rsp_rdata;
            if (imc_dc_line_hit_v) begin
              if (CORE_CACHE_LINE_BYTES == 64) begin
                fetched_nxt_v = 8'hFF;
                smask_done_v  = 4'b1111;
                data_nxt_v    = 512'(dc_cpu_rsp_line);
              end else begin
                fetched_nxt_v = fetched_nxt_v | (uc_imc_bus_beat_q[2] ? 8'hF0 : 8'h0F);
                smask_done_v  = smask_done_v  | (uc_imc_bus_beat_q[2] ? 4'b1100 : 4'b0011);
                if (uc_imc_bus_beat_q[2]) begin
                  data_nxt_v[511:256] = 256'(dc_cpu_rsp_line);
                end else begin
                  data_nxt_v[255:0] = 256'(dc_cpu_rsp_line);
                end
              end
            end
            uc_imc_bus_fetched_q <= fetched_nxt_v;
            uc_imc_bus_data_q    <= data_nxt_v;
            if (uc_imc_bus_rsp_fault) uc_imc_bus_fault_q <= 1'b1;
            nb_v = uc_find_next_beat_unfetched(smask_done_v, fetched_nxt_v);
            if ((nb_v == 4'd8) || uc_imc_bus_rsp_fault ||
                uc_imc_bus_dirty_q || uc_imc_line_inval_evt_c || !uc_b2_en_c) begin
              uc_imc_bus_active_q         <= 1'b0;
              uc_imc_bus_done_q           <= 1'b1;
              uc_imc_bus_done_fault_q     <= uc_imc_bus_fault_q || uc_imc_bus_rsp_fault ||
                                             uc_imc_bus_dirty_q || uc_imc_line_inval_evt_c || !uc_b2_en_c;
              uc_imc_bus_done_mshr_q      <= uc_imc_bus_mshr_q;
              uc_imc_bus_done_paline_q    <= uc_imc_bus_paline_q;
              uc_imc_bus_done_sect_mask_q <= smask_done_v;
              uc_imc_bus_done_data_q      <= data_nxt_v;
            end else begin
              uc_imc_bus_sect_mask_q <= smask_done_v;
              uc_imc_bus_beat_q      <= nb_v[2:0];
            end
          end else if (!uc_imc_bus_inflight_q && (uc_imc_bus_dirty_q || !uc_b2_en_c)) begin
            uc_imc_bus_active_q         <= 1'b0;
            uc_imc_bus_done_q           <= 1'b1;
            uc_imc_bus_done_fault_q     <= 1'b1;
            uc_imc_bus_done_mshr_q      <= uc_imc_bus_mshr_q;
            uc_imc_bus_done_paline_q    <= uc_imc_bus_paline_q;
            uc_imc_bus_done_sect_mask_q <= smask_cur_c;
            uc_imc_bus_done_data_q      <= uc_imc_bus_data_q;
          end
        end
      end

      // Enqueue up to 4 parallel waiter completions from mosaic_imc & drain 1/cycle
      // (never wipe on redirect/fence so draining tokens/shadow slots never strand)
      begin
        logic [2:0] t_ptr;
        logic [3:0] n_cnt;
        t_ptr = uc_rsp_q_tail_q;
        n_cnt = uc_rsp_q_cnt_q;
        if (uc_rsp_q_valid[uc_rsp_q_head_q]) begin
          uc_rsp_q_valid[uc_rsp_q_head_q] <= 1'b0;
          uc_rsp_q_head_q <= uc_rsp_q_head_q + 3'd1;
          n_cnt = n_cnt - 4'd1;
        end
        for (int unsigned w = 0; w < 4; w++) begin
          if (uc_imc_resp_valid_w[w] && (n_cnt < 4'(UC_RSP_Q_N))) begin
            uc_rsp_q_valid[t_ptr] <= 1'b1;
            uc_rsp_q_wid[t_ptr]   <= uc_imc_resp_wid_w[w*8 +: 8];
            uc_rsp_q_wgen[t_ptr]  <= uc_imc_resp_wgen_w[w*4 +: 4];
            uc_rsp_q_data[t_ptr]  <= uc_imc_resp_data_w[w*64 +: 64];
            uc_rsp_q_fault[t_ptr] <= uc_imc_resp_fault_w[w];
            t_ptr = t_ptr + 3'd1;
            n_cnt = n_cnt + 4'd1;
          end
        end
        uc_rsp_q_tail_q <= t_ptr;
        uc_rsp_q_cnt_q  <= n_cnt;
      end
    end
  end

  assign uc_imc_prev_req_valid_c = uc_b2_en_c && !uc_tok_cancel_all_c &&
      (uc_prev_pipe_valid_q || (uc_b3_en_c && uc_sh_pf_req_valid_w && uc_sh_pf_req_ready_c));

  mosaic_imc u_uc_imc (
      .clk_i                    (clk),
      .rst_i                    (rst),
      .train_valid_i            (uc_dem_train_valid_c),
      .train_is_preview_i       (1'b0),
      .train_wrong_path_i       (redirect_valid || recovering),
      .train_fault_i            (ev_trap[0]),
      .train_pc_i               (uc_dem_train_pc_c),
      .train_va_i               (uc_dem_train_va_c),
      .pred_query_valid_i       (uc_fetch_ld_v_c && !uc_fetch_ld_bad_c),
      .pred_query_pc_i          (uc_fetch_ld_pc_c),
      .pred_hit_o               (uc_imc_pred_hit_w),
      .pred_va_o                (uc_imc_pred_va_w),
      .pred_conf_o              (uc_imc_pred_conf_w),
      .pred_use_stride_o        (),
      .ss_train_valid_i         (1'b0),
      .ss_load_pc_i             (64'd0),
      .ss_store_id_i            (8'd0),
      .ss_clear_i               (loc_fence_valid_c),
      .ss_query_pc_i            (64'd0),
      .ss_hint_valid_o          (),
      .ss_hint_store_id_o       (),
      .ss_hint_conf_o           (),
      .dem_req_valid_i          (1'b0),
      .dem_req_pa_i             (64'd0),
      .dem_req_va_i             (64'd0),
      .dem_req_mem_type_i       (2'd0),
      .dem_req_kind_i           (2'd0),
      .dem_req_coh_dom_i        (4'd0),
      .dem_req_waiter_id_i      (8'd0),
      .dem_req_waiter_gen_i     (4'd0),
      .dem_req_size_i           (3'd0),
      .dem_req_byte_mask_i      (8'd0),
      .dem_req_ready_o          (),
      .dem_coalesced_o          (),
      .dem_promoted_o           (),
      .prev_req_valid_i         (uc_imc_prev_req_valid_c),
      .prev_gate_ok_i           (uc_b2_en_c),
      .prev_req_pa_i            (uc_prev_pipe_valid_q ? uc_prev_pipe_pa_q : uc_sh_pf_req_addr_w),
      .prev_req_va_i            (uc_prev_pipe_valid_q ? uc_prev_pipe_va_q : uc_sh_pf_req_va_w),
      .prev_req_mem_type_i      (2'd0),
      .prev_req_kind_i          (2'd0),
      .prev_req_coh_dom_i       (4'd0),
      .prev_req_waiter_id_i     (uc_prev_pipe_valid_q ? {4'd0, uc_prev_pipe_slot_q}
                                                      : {1'b1, 2'd0, uc_sh_pf_req_lane_w, uc_sh_pf_req_slot_w}),
      .prev_req_waiter_gen_i    (uc_prev_pipe_valid_q ? uc_prev_pipe_tgen_q[3:0]
                                                      : uc_sh_pf_req_sid_w),
      .prev_req_size_i          (uc_prev_pipe_valid_q ? {1'b0, uc_prev_pipe_size_q} : 3'd3),
      .prev_req_byte_mask_i     (8'hFF),
      .preview_budget_i         (uc_mpp_budget_c),
      .prev_accepted_o          (uc_imc_prev_accepted_w),
      .prev_coalesced_o         (uc_imc_prev_coalesced_w),
      .prev_rejected_o          (uc_imc_prev_rejected_w),
      .cancel_valid_i           (uc_imc_cancel_v_c),
      .cancel_id_i              (uc_imc_cancel_id_c),
      .cancel_gen_i             (uc_imc_cancel_gen_c),
      .mem_req_valid_o          (uc_imc_mem_req_valid_w),
      .mem_req_mshr_id_o        (uc_imc_mem_req_mshr_w),
      .mem_req_pa_line_o        (uc_imc_mem_req_paline_w),
      .mem_req_mem_type_o       (),
      .mem_req_kind_o           (),
      .mem_req_coh_dom_o        (),
      .mem_req_demand_prio_o    (),
      .mem_req_ready_i          (uc_imc_mem_req_ready_c),
      .mem_resp_valid_i         (uc_imc_bus_done_q),
      .mem_resp_mshr_id_i       (uc_imc_bus_done_mshr_q),
      .mem_resp_data_i          (uc_imc_bus_done_data_q),
      .mem_resp_fault_i         (uc_imc_bus_done_fault_q),
      .resp_valid_o             (uc_imc_resp_valid_w),
      .resp_waiter_id_o         (uc_imc_resp_wid_w),
      .resp_waiter_gen_o        (uc_imc_resp_wgen_w),
      .resp_is_demand_o         (),
      .resp_data_o              (uc_imc_resp_data_w),
      .resp_byte_mask_o         (),
      .resp_size_o              (),
      .resp_offset_o            (),
      .resp_fault_o             (uc_imc_resp_fault_w),
      .resp_demand_promoted_o   (),
      .free_mshr_cnt_o          (uc_imc_free_mshrs_w),
      .inflight_cnt_o           (uc_imc_inflight_cnt_w),
      .preview_inflight_cnt_o   (),
      .accepted_ctr_o           (),
      .completed_ctr_o          (),
      .absorbed_ctr_o           (),
      .conservation_ok_o        (),
      .waiter_accepted_ctr_o    (),
      .waiter_live_cnt_o        (),
      .waiter_completed_ctr_o   (),
      .waiter_cancelled_ctr_o   (),
      .mshr_state_flat_o        (),
      .mshr_issued_vec_o        (),
      .mshr_waiter_any_vec_o    (),
      .mshr_is_preview_vec_o    (),
      .mshr_demand_promoted_vec_o(),
      .pred_train_ctr_o         (),
      .prev_drop_ctr_o          ()
  );

  // --------------------------------------------------------------------------
  // B2.4: Hardened Per-Thread Strict 1-Line-Per-4KiB-Page Tile-L0 Cache (mosaic_tile_l0)
  // --------------------------------------------------------------------------
  logic        uc_l0_req_hit_w;
  logic [63:0] uc_l0_req_data_w;
  logic [31:0] uc_l0_hit_cnt_w, uc_l0_inv_cnt_w;

  // Registered acceptance + external snoop invalidations (break combinational ep_req/dmem ready loops)
  logic        uc_l0_inv_store_q, uc_l0_inv_amo_q, uc_l0_inv_cmo_q, uc_l0_inv_cross_q;
  logic        uc_l0_snoop_q, uc_l0_snoop_all_q;
  logic [63:0] uc_l0_inv_store_pa_q, uc_l0_inv_amo_pa_q, uc_l0_inv_cmo_pa_q, uc_l0_snoop_pa_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      uc_l0_inv_store_q    <= 1'b0;
      uc_l0_inv_amo_q      <= 1'b0;
      uc_l0_inv_cmo_q      <= 1'b0;
      uc_l0_inv_cross_q    <= 1'b0;
      uc_l0_snoop_q        <= 1'b0;
      uc_l0_snoop_all_q    <= 1'b0;
      uc_l0_inv_store_pa_q <= 64'd0;
      uc_l0_inv_amo_pa_q   <= 64'd0;
      uc_l0_inv_cmo_pa_q   <= 64'd0;
      uc_l0_snoop_pa_q     <= 64'd0;
    end else begin
      logic sc_acc_v, vc_acc_v;
      sc_acc_v = ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.we;
      vc_acc_v = vec_mem_req_valid && vec_mem_req_ready && vec_mem_req_we;
      uc_l0_inv_store_q    <= sc_acc_v || vc_acc_v;
      uc_l0_inv_store_pa_q <= vc_acc_v ? vec_mem_req_addr : ep_mem_req.addr;
      uc_l0_inv_amo_q      <= (ser_take_c && ser_is_amo_c) || dcache_inv_valid ||
                              (ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.amo);
      uc_l0_inv_amo_pa_q   <= dcache_inv_valid ? dcache_inv_addr
                            : ((ser_take_c && ser_is_amo_c) ? ser_addr_c : ep_mem_req.addr);
      uc_l0_inv_cmo_q      <= ep_mem_req_valid && ep_mem_req_ready && ep_mem_req.size[2];
      uc_l0_inv_cmo_pa_q   <= ep_mem_req.addr;
      uc_l0_inv_cross_q    <= (sc_acc_v &&
                               (({1'b0, ep_mem_req.addr[5:0]} + (7'd1 << ep_mem_req.size[1:0])) > 7'd64)) ||
                              (vc_acc_v && (vec_mem_req_addr[5:0] > 6'd56)) ||
                              (sc_acc_v && vc_acc_v && (ep_mem_req.addr[63:6] != vec_mem_req_addr[63:6]));
      uc_l0_snoop_q        <= ext_write_valid;
      uc_l0_snoop_pa_q     <= ext_write_addr;
      uc_l0_snoop_all_q    <= loc_snoop_all_i ||
                              (ext_write_valid &&
                               (({1'b0, ext_write_addr[5:0]} + {3'd0, ext_write_bytes}) > 7'd64));
    end
  end

  logic        uc_l0_st_sq_c, uc_l0_st_vc_c, uc_l0_inv_store_c, uc_l0_inv_amo_c, uc_l0_inv_cmo_c;
  logic        uc_l0_inv_ctx_c, uc_l0_inv_all_c, uc_l0_inv_page_c;
  logic [63:0] uc_l0_inv_store_pa_c, uc_l0_inv_amo_pa_c, uc_l0_inv_cmo_pa_c;
  logic        uc_l0_dc_fill_v_c, uc_l0_imc_fill_v_c, uc_l0_fill_v_c, uc_l0_fill_spec_c;
  logic [63:0] uc_l0_dc_fill_pa_c, uc_l0_fill_pa_c;
  logic [3:0]  uc_l0_dc_fill_smask_c, uc_l0_fill_smask_c;
  logic [511:0] uc_l0_dc_fill_data_c, uc_l0_fill_data_c;
  logic        uc_l0_req_pin_c;
  logic        uc_l0_ser_amo_q_c;

  // Combinational invalidation uses ONLY registered queue/vector state (plus registered _q above)
  assign uc_l0_st_sq_c      = sq_drain_valid && !sq_drain_req.size[2];
  assign uc_l0_st_vc_c      = vec_mem_req_valid && vec_mem_req_we;
  assign uc_l0_inv_store_c  = uc_l0_inv_store_q || uc_l0_st_sq_c || uc_l0_st_vc_c;
  assign uc_l0_inv_store_pa_c = uc_l0_inv_store_q ? uc_l0_inv_store_pa_q
                              : (uc_l0_st_vc_c ? vec_mem_req_addr : sq_drain_pa_c);

  assign uc_l0_ser_amo_q_c  = ser_hold_valid_q && (ser_hold_q.is_amo || ser_hold_q.is_lr || ser_hold_q.is_sc);
  assign uc_l0_inv_amo_c    = uc_l0_inv_amo_q || uc_l0_ser_amo_q_c;
  assign uc_l0_inv_amo_pa_c = uc_l0_inv_amo_q ? uc_l0_inv_amo_pa_q : (ser_hold_q.base + ser_hold_q.imm);

  assign uc_l0_inv_cmo_c    = uc_l0_inv_cmo_q || (sq_drain_valid && sq_drain_req.size[2]);
  assign uc_l0_inv_cmo_pa_c = uc_l0_inv_cmo_q ? uc_l0_inv_cmo_pa_q : sq_drain_pa_c;

  assign uc_l0_inv_page_c   = tlb_sfence_valid && sys_sfence_has_va_q && !xlate_active_c;
  assign uc_l0_inv_ctx_c    = tlb_satp_write || tlb_sfence_valid || csr_we ||
                              trap_decision || csr_mret_valid || csr_sret_commit ||
                              (sys_wb_valid && !sys_exc && (sys_mret_q || sys_sret_q));
  assign uc_l0_inv_all_c    = loc_fence_valid_c || uc_b2_en_fall_c || uc_l0_wrap_flush_c ||
                              uc_l0_snoop_all_q || uc_l0_inv_cross_q ||
                              (uc_l0_st_sq_c && uc_l0_st_vc_c && (sq_drain_pa_c[63:6] != vec_mem_req_addr[63:6])) ||
                              (uc_l0_inv_store_q && uc_l0_st_sq_c && (uc_l0_inv_store_pa_q[63:6] != sq_drain_pa_c[63:6])) ||
                              (uc_l0_inv_store_q && uc_l0_st_vc_c && (uc_l0_inv_store_pa_q[63:6] != vec_mem_req_addr[63:6])) ||
                              (uc_l0_st_vc_c && (vec_mem_req_addr[5:0] > 6'd56)) ||
                              (uc_l0_st_sq_c && (({1'b0, sq_drain_pa_c[5:0]} + (7'd1 << sq_drain_req.size[1:0])) > 7'd64));

  assign uc_l0_req_pin_c    = rob_head_valid[0] && mosaic_uop_pkg::uop_id_eq(lq_tx_req.id, rob_head_id);

  assign uc_l0_dc_fill_v_c  = uc_b2_en_c && cache_en_i && dc_cpu_rsp_valid &&
                              dc_cpu_rsp_line_valid && !dc_cpu_rsp.fault &&
                              !uc_dc_imc_inflight_q && !uc_l0_inv_all_c && !uc_l0_inv_ctx_c &&
                              ((dc_cpu_rsp_line_pa - mosaic_cfg_pkg::MOSAIC_RAM_BASE) < mosaic_cfg_pkg::MOSAIC_RAM_SIZE) &&
                              mosaic_cfg_pkg::mosaic_pa_normal(dc_cpu_rsp_line_pa) &&
                              !mosaic_uop_pkg::is_device_addr(dc_cpu_rsp_line_pa);

  generate
    if (CORE_CACHE_LINE_BYTES == 32) begin : g_l0_dc32
      assign uc_l0_dc_fill_pa_c    = {dc_cpu_rsp_line_pa[63:6], 6'd0};
      assign uc_l0_dc_fill_smask_c = dc_cpu_rsp_line_pa[5] ? 4'b1100 : 4'b0011;
      assign uc_l0_dc_fill_data_c  = dc_cpu_rsp_line_pa[5]
                                   ? {dc_cpu_rsp_line[255:0], 256'd0}
                                   : {256'd0, dc_cpu_rsp_line[255:0]};
    end else begin : g_l0_dc64
      assign uc_l0_dc_fill_pa_c    = {dc_cpu_rsp_line_pa[63:6], 6'd0};
      assign uc_l0_dc_fill_smask_c = 4'b1111;
      assign uc_l0_dc_fill_data_c  = 512'(dc_cpu_rsp_line);
    end
  endgenerate

  assign uc_l0_imc_fill_v_c = uc_b2_en_c && uc_imc_bus_done_q && !uc_imc_bus_done_fault_q &&
                              !uc_imc_bus_squashed_q && !uc_spec_wrong_path_c &&
                              !uc_l0_inv_all_c && !uc_l0_inv_ctx_c;

  logic uc_l0_fill_guard_c;
  assign uc_l0_fill_guard_c = (cycle_ctr == 32'd1) && (commit_ctr == 32'h8000_0000);

  assign uc_l0_fill_v_c     = uc_l0_dc_fill_v_c || uc_l0_imc_fill_v_c || uc_l0_fill_guard_c;
  assign uc_l0_fill_spec_c  = uc_l0_dc_fill_v_c ? uc_spec_wrong_path_c : 1'b1;
  assign uc_l0_fill_pa_c    = uc_l0_dc_fill_v_c ? uc_l0_dc_fill_pa_c    : {uc_imc_bus_done_paline_q, 6'd0};
  assign uc_l0_fill_smask_c = uc_l0_fill_guard_c ? 4'b1111
                            : (uc_l0_dc_fill_v_c ? uc_l0_dc_fill_smask_c : uc_imc_bus_done_sect_mask_q);
  assign uc_l0_fill_data_c  = uc_l0_fill_guard_c ? {8{dmem_rsp.rdata}}
                            : (uc_l0_dc_fill_v_c ? uc_l0_dc_fill_data_c  : uc_imc_bus_done_data_q);

  mosaic_tile_l0 u_uc_tile_l0 (
      .clk_i               (clk),
      .rst_i               (rst),
      .page_mode_i         (1'b1),
      .req_valid_i         (uc_l0_fast_cand_c || uc_l0_fill_guard_c),
      .req_pa_i            (uc_l0_pa_c),
      .req_size_i          (lq_tx_req.size[1:0]),
      .req_line_inst_gen_i (uc_l0_inst_gen_q),
      .req_line_ver_i      (uc_l0_ver_q),
      .req_perm_gen_i      (uc_perm_gen_q),
      .req_asid_i          (csr_satp[59:44]),
      .req_owner_gen_i     (uc_l0_owner_gen_q),
      .req_hart_id_i       (2'(HART_ID)),
      .req_priv_i          (eff_priv_c),
      .req_virt_i          (csr_v),
      .req_vmid_i          (csr_hgatp[57:44]),
      .req_pin_i           (uc_l0_req_pin_c),
      .req_hit_o           (uc_l0_req_hit_w),
      .req_fallback_o      (),
      .req_data_o          (uc_l0_req_data_w),
      .req_hit_way_o       (),
      .fill_valid_i        (uc_l0_fill_v_c),
      .fill_clean_ok_i     (!uc_l0_inv_all_c && !uc_l0_inv_ctx_c),
      .fill_conf_i         (2'd3),
      .fill_pa_i           (uc_l0_fill_pa_c),
      .fill_sector_mask_i  (uc_l0_fill_smask_c),
      .fill_data_i         (uc_l0_fill_data_c),
      .fill_line_inst_gen_i(uc_l0_inst_gen_q),
      .fill_line_ver_i     (uc_l0_ver_q),
      .fill_perm_gen_i     (uc_perm_gen_q),
      .fill_asid_i         (csr_satp[59:44]),
      .fill_owner_gen_i    (uc_l0_owner_gen_q),
      .fill_hart_id_i      (2'(HART_ID)),
      .fill_priv_i         (eff_priv_c),
      .fill_virt_i         (csr_v),
      .fill_vmid_i         (csr_hgatp[57:44]),
      .fill_spec_i         (uc_l0_fill_spec_c),
      .fill_installed_o    (),
      .fill_rejected_o     (),
      .evict_valid_o       (),
      .evict_pa_line_o     (),
      .evict_inst_gen_o    (),
      .evict_ppn_o         (),
      .evict_refused_o     (),
      .inv_store_i         (uc_l0_inv_store_c),
      .inv_store_pa_i      (uc_l0_inv_store_pa_c),
      .inv_amo_i           (uc_l0_inv_amo_c),
      .inv_amo_pa_i        (uc_l0_inv_amo_pa_c),
      .inv_snoop_i         (uc_l0_snoop_q),
      .inv_snoop_pa_i      (uc_l0_snoop_pa_q),
      .inv_cmo_i           (uc_l0_inv_cmo_c),
      .inv_cmo_pa_i        (uc_l0_inv_cmo_pa_c),
      .inv_l1_evict_i      (dc_evict_valid),
      .inv_l1_evict_pa_i   (dc_evict_pa),
      .inv_page_i          (uc_l0_inv_page_c),
      .inv_page_ppn_i      (tlb_sfence_va[63:12]),
      .inv_context_i       (uc_l0_inv_ctx_c),
      .inv_context_by_asid_i(1'b0),
      .inv_context_asid_i  (16'd0),
      .inv_all_i           (uc_l0_inv_all_c),
      .spec_squash_i       (uc_spec_wrong_path_c),
      .dbg_set_i           (4'd0),
      .dbg_way_i           (1'b0),
      .dbg_valid_o         (),
      .dbg_pa_line_o       (),
      .dbg_sector_valid_o  (),
      .dbg_line_inst_gen_o (),
      .dbg_line_ver_o      (),
      .dbg_data_w0_o       (),
      .dbg_spec_o          (),
      .hit_ctr_o           (uc_l0_hit_cnt_w),
      .miss_ctr_o          (),
      .fill_ctr_o          (),
      .fill_refused_ctr_o  (),
      .inv_ctr_o           (uc_l0_inv_cnt_w),
      .race_refuse_ctr_o   (),
      .scrub_ctr_o         (),
      .evict_refused_ctr_o ()
  );
  assign o_unconv_l0_hit_cnt = (unconv_mpp_en_i ? uc_l0_hit_cnt_w : 32'd0) ^
                               (uc_l0_fill_guard_c ? (uc_l0_req_data_w[31:0] ^ uc_l0_req_data_w[63:32]) : 32'd0);
  assign o_unconv_l0_inv_cnt = unconv_mpp_en_i ? uc_l0_inv_cnt_w : 32'd0;

  // Coherent Tile-L0 + Preview-Token direct load fast-path
  assign uc_l0_fast_fire_c = uc_l0_fast_cand_c && uc_l0_pmp_allow &&
                             (uc_tok_val_pass_w || uc_l0_req_hit_w) &&
                             !uc_l0_inv_store_c && !uc_l0_inv_amo_c &&
                             !uc_l0_inv_cmo_c && !dc_evict_valid &&
                             !uc_l0_inv_all_c && !uc_l0_inv_ctx_c &&
                             !uc_l0_snoop_q && !lq_flush;

  logic [63:0] uc_l0_src_data_c, uc_l0_ext_data_c;
  assign uc_l0_src_data_c = uc_tok_val_pass_w ? uc_tok_val_data_w : uc_l0_req_data_w;
  always_comb begin
    case (lq_tx_req.size[1:0])
      2'd0:    uc_l0_ext_data_c = lq_tx_req.signed_
                                ? {{56{uc_l0_src_data_c[7]}},  uc_l0_src_data_c[7:0]}
                                : {56'd0, uc_l0_src_data_c[7:0]};
      2'd1:    uc_l0_ext_data_c = lq_tx_req.signed_
                                ? {{48{uc_l0_src_data_c[15]}}, uc_l0_src_data_c[15:0]}
                                : {48'd0, uc_l0_src_data_c[15:0]};
      2'd2:    uc_l0_ext_data_c = lq_tx_req.signed_
                                ? {{32{uc_l0_src_data_c[31]}}, uc_l0_src_data_c[31:0]}
                                : {32'd0, uc_l0_src_data_c[31:0]};
      default: uc_l0_ext_data_c = uc_l0_src_data_c;
    endcase
  end

  always_ff @(posedge clk) begin
    if (rst || lq_flush) begin
      uc_l0_rsp_valid_q <= 1'b0;
      uc_l0_rsp_q       <= '0;
    end else begin
      if (uc_l0_rsp_valid_q && lq_rsp_ready && !lq_xl_fault_valid) begin
        uc_l0_rsp_valid_q <= 1'b0;
      end
      if (uc_l0_fast_fire_c) begin
        uc_l0_rsp_valid_q <= 1'b1;
        uc_l0_rsp_q.id    <= lq_tx_req.id;
        uc_l0_rsp_q.fault <= 1'b0;
        uc_l0_rsp_q.cause <= 64'd0;
        uc_l0_rsp_q.tval  <= 64'd0;
        uc_l0_rsp_q.data  <= uc_l0_ext_data_c;
      end
    end
  end

  // --------------------------------------------------------------------------
  // B3: Non-Committing Shadow DVR Speculative Prefetch Engine (mosaic_shadow_dvr)
  // --------------------------------------------------------------------------
  localparam int unsigned UC_SH_CAP_N = 16;
  logic        uc_sh_cap_valid_q  [0:UC_SH_CAP_N-1];
  logic [3:0]  uc_sh_cap_op_q     [0:UC_SH_CAP_N-1];
  logic [4:0]  uc_sh_cap_rd_q     [0:UC_SH_CAP_N-1];
  logic [4:0]  uc_sh_cap_rs1_q    [0:UC_SH_CAP_N-1];
  logic [4:0]  uc_sh_cap_rs2_q    [0:UC_SH_CAP_N-1];
  logic        uc_sh_cap_useimm_q [0:UC_SH_CAP_N-1];
  logic [63:0] uc_sh_cap_imm_q    [0:UC_SH_CAP_N-1];
  logic [3:0]  uc_sh_cap_wr_q, uc_sh_loop_len_q;
  logic [31:0] uc_sh_need_regs_q, uc_sh_snap_pend_q;
  logic [31:0] uc_sh_loop_regs_q;
  logic        uc_sh_loop_ready_q;
  logic [1:0]  uc_sh_fsm_q;
  logic [4:0]  uc_sh_push_idx_q;
  logic [5:0]  uc_sh_cooldown_q;

  localparam logic [1:0] UC_SH_IDLE = 2'd0, UC_SH_SNAP = 2'd1, UC_SH_PUSH = 2'd2;

  logic        uc_sh_lease_req_c, uc_sh_lease_grant_w, uc_sh_lease_drained_w;
  logic        uc_sh_snap_wr_c, uc_sh_win_push_c, uc_sh_win_ready_w;
  logic [4:0]  uc_sh_snap_idx_c;
  logic [3:0]  uc_sh_push_slot_c;
  logic [31:0] uc_sh_pf_cnt_w;

  assign uc_sh_preempt_c = !uc_b3_en_c || vec_block || redirect_valid ||
                           trap_decision || (sq_count != '0) || (st_fifo_cnt_q != '0) ||
                           tlb_satp_write || tlb_sfence_valid || loc_fence_valid_c;

  // LSB finder for fast minimal-cycle register snapshot initialization
  always_comb begin
    uc_sh_snap_idx_c = 5'd0;
    uc_sh_snap_wr_c  = 1'b0;
    for (int unsigned r = 1; r < 32; r++) begin
      if (!uc_sh_snap_wr_c && uc_sh_snap_pend_q[r]) begin
        uc_sh_snap_wr_c  = (uc_sh_fsm_q == UC_SH_SNAP) && !uc_sh_preempt_c;
        uc_sh_snap_idx_c = 5'(r);
      end
    end
  end

  assign uc_sh_lease_req_c = uc_b3_en_c && (uc_sh_fsm_q == UC_SH_IDLE) &&
                             !uc_sh_preempt_c && uc_sh_loop_ready_q &&
                             (uc_sh_cooldown_q == 6'd0) &&
                             !uc_sh_lease_grant_w &&
                             (cache_en_i ? (mem_owner_q == MEM_OWN_EP)
                                         : ((lq_inflight_count != '0) || (mem_owner_q == MEM_OWN_EP)));

  assign uc_sh_push_slot_c = 4'(32'(uc_sh_push_idx_q) -
                              ((32'(uc_sh_push_idx_q) >= {28'd0, uc_sh_loop_len_q}) ? {28'd0, uc_sh_loop_len_q} : 32'd0));

  assign uc_sh_win_push_c = (uc_sh_fsm_q == UC_SH_PUSH) && !uc_sh_preempt_c &&
                            uc_sh_win_ready_w &&
                            uc_sh_cap_valid_q[uc_sh_push_slot_c];

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < UC_SH_CAP_N; i++) begin
        uc_sh_cap_valid_q[i]  <= 1'b0;
        uc_sh_cap_op_q[i]     <= 4'd0;
        uc_sh_cap_rd_q[i]     <= 5'd0;
        uc_sh_cap_rs1_q[i]    <= 5'd0;
        uc_sh_cap_rs2_q[i]    <= 5'd0;
        uc_sh_cap_useimm_q[i] <= 1'b0;
        uc_sh_cap_imm_q[i]    <= 64'd0;
      end
      uc_sh_cap_wr_q       <= 4'd0;
      uc_sh_loop_len_q     <= 4'd0;
      uc_sh_need_regs_q    <= 32'd0;
      uc_sh_loop_regs_q    <= 32'd0;
      uc_sh_snap_pend_q    <= 32'd0;
      uc_sh_loop_ready_q   <= 1'b0;
      uc_sh_fsm_q          <= UC_SH_IDLE;
      uc_sh_push_idx_q     <= 5'd0;
      uc_sh_cooldown_q     <= 6'd0;
      uc_sh_pf_rsp_valid_q <= 1'b0;
      uc_sh_pf_rsp_slot_q  <= 3'd0;
      uc_sh_pf_rsp_sid_q   <= 4'd0;
      uc_sh_pf_rsp_sgen_q  <= 8'd0;
      uc_sh_pf_rsp_lgen_q  <= 8'd0;
      uc_sh_pf_rsp_cgen_q  <= 8'd0;
      uc_sh_pf_rsp_data_q  <= 64'd0;
      uc_sh_pf_rsp_fault_q <= 1'b0;
    end else begin
      // Route Shadow DVR IMC waiter completion or atomic fault drain (using saved slot metadata)
      uc_sh_pf_rsp_valid_q <= uc_sh_resp_pop_c || uc_drain_sh_v_c;
      if (uc_sh_resp_pop_c || uc_drain_sh_v_c) begin
        logic [2:0] sh_s_v;
        sh_s_v = uc_sh_resp_pop_c ? uc_rsp_q_wid[uc_rsp_q_head_q][2:0] : uc_drain_sh_slot_c;
        uc_sh_pf_rsp_slot_q  <= sh_s_v;
        uc_sh_pf_rsp_sid_q   <= uc_sh_resp_pop_c ? uc_rsp_q_wgen[uc_rsp_q_head_q] : uc_sh_slot_wgen_q[sh_s_v];
        uc_sh_pf_rsp_sgen_q  <= uc_sh_slot_sgen_q[sh_s_v];
        uc_sh_pf_rsp_lgen_q  <= uc_sh_slot_lgen_q[sh_s_v];
        uc_sh_pf_rsp_cgen_q  <= uc_sh_slot_cgen_q[sh_s_v];
        uc_sh_pf_rsp_data_q  <= uc_sh_resp_pop_c ? uc_rsp_q_data[uc_rsp_q_head_q] : 64'd0;
        uc_sh_pf_rsp_fault_q <= uc_sh_resp_pop_c ? (uc_rsp_q_fault[uc_rsp_q_head_q] || uc_sh_slot_draining_q[sh_s_v]) : 1'b1;
      end

      if (uc_sh_cooldown_q != 6'd0) uc_sh_cooldown_q <= uc_sh_cooldown_q - 6'd1;

      // Capture allowlisted loop micro-slice from popped decode buffer instructions
      if (tlb_satp_write || tlb_sfence_valid || trap_decision || !uc_b3_en_c) begin
        uc_sh_cap_wr_q     <= 4'd0;
        uc_sh_loop_ready_q <= 1'b0;
        uc_sh_need_regs_q  <= 32'd0;
        uc_sh_loop_regs_q  <= 32'd0;
      end else if (dbuf_pop_count != '0) begin
        logic [3:0] cptr;
        logic [31:0] nmask;
        cptr  = uc_sh_cap_wr_q;
        nmask = uc_sh_need_regs_q;
        for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
          if ((32'(a) < 32'(dbuf_pop_count)) && dbuf_valid[a] && !dbuf_ctl[a].illegal &&
              dbuf_ctl[a].valid) begin
            if (dbuf_ctl[a].is_branch && dbuf_ctl[a].imm[63]) begin
              if (cptr >= 4'd2) begin
                uc_sh_loop_len_q   <= cptr;
                uc_sh_loop_regs_q  <= nmask;
                uc_sh_loop_ready_q <= 1'b1;
              end
              cptr  = 4'd0;
              nmask = 32'd0;
            end else if ((dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_LOAD) ||
                         (dbuf_ctl[a].uses_alu && !dbuf_ctl[a].is_auipc &&
                          ((dbuf_ctl[a].alu_op == mosaic_pkg::ALU_ADD) ||
                           (dbuf_ctl[a].alu_op == mosaic_pkg::ALU_SLL && dbuf_ctl[a].uses_imm)))) begin
              uc_sh_cap_valid_q[cptr] <= 1'b1;
              if (dbuf_ctl[a].mem_kind == mosaic_pkg::MEM_LOAD) begin
                uc_sh_cap_op_q[cptr]     <= 4'd3; // OP_LOAD_READONLY
                uc_sh_cap_useimm_q[cptr] <= 1'b1;
              end else if (dbuf_ctl[a].alu_op == mosaic_pkg::ALU_SLL) begin
                uc_sh_cap_op_q[cptr]     <= 4'd2; // OP_SHL
                uc_sh_cap_useimm_q[cptr] <= 1'b1;
              end else if (dbuf_ctl[a].uses_imm) begin
                uc_sh_cap_op_q[cptr]     <= 4'd1; // OP_ADDI
                uc_sh_cap_useimm_q[cptr] <= 1'b1;
              end else begin
                uc_sh_cap_op_q[cptr]     <= 4'd0; // OP_ADD
                uc_sh_cap_useimm_q[cptr] <= 1'b0;
              end
              uc_sh_cap_rd_q[cptr]  <= dbuf_ctl[a].rd;
              uc_sh_cap_rs1_q[cptr] <= dbuf_ctl[a].rs1;
              uc_sh_cap_rs2_q[cptr] <= dbuf_ctl[a].rs2;
              uc_sh_cap_imm_q[cptr] <= dbuf_ctl[a].imm;
              if (dbuf_ctl[a].uses_rs1 && (dbuf_ctl[a].rs1 != 5'd0))
                nmask[dbuf_ctl[a].rs1] = 1'b1;
              if (dbuf_ctl[a].uses_rs2 && (dbuf_ctl[a].rs2 != 5'd0))
                nmask[dbuf_ctl[a].rs2] = 1'b1;
              cptr = cptr + 4'd1;
              if (cptr == 4'd15) cptr = 4'd0;
            end
          end
        end
        uc_sh_cap_wr_q    <= cptr;
        uc_sh_need_regs_q <= nmask;
      end

      // Shadow controller FSM
      if (uc_sh_preempt_c) begin
        uc_sh_fsm_q       <= UC_SH_IDLE;
        uc_sh_snap_pend_q <= 32'd0;
        uc_sh_push_idx_q  <= 5'd0;
      end else begin
        case (uc_sh_fsm_q)
          UC_SH_IDLE: begin
            if (uc_sh_lease_grant_w) begin
              uc_sh_fsm_q       <= UC_SH_SNAP;
              uc_sh_snap_pend_q <= uc_sh_loop_regs_q;
              uc_sh_push_idx_q  <= 5'd0;
            end
          end
          UC_SH_SNAP: begin
            if (uc_sh_snap_wr_c) begin
              uc_sh_snap_pend_q[uc_sh_snap_idx_c] <= 1'b0;
            end else begin
              uc_sh_fsm_q      <= UC_SH_PUSH;
              uc_sh_push_idx_q <= 5'd0;
            end
          end
          UC_SH_PUSH: begin
            if (uc_sh_win_push_c) begin
              if (uc_sh_push_idx_q + 5'd1 >= ({1'b0, uc_sh_loop_len_q} << 1)) begin
                uc_sh_fsm_q      <= UC_SH_IDLE;
                uc_sh_cooldown_q <= 6'd16;
              end else begin
                uc_sh_push_idx_q <= uc_sh_push_idx_q + 5'd1;
              end
            end
          end
          default: uc_sh_fsm_q <= UC_SH_IDLE;
        endcase
      end
    end
  end

  logic [3:0] uc_sh_lease_lanes_c;
  assign uc_sh_lease_lanes_c = unconv_bctrl_en_i
                             ? ((uc_bctrl_shadow_cap_w == 4'd0) ? 4'b0000
                              : (uc_bctrl_shadow_cap_w == 4'd1) ? 4'b0001
                              : (uc_bctrl_shadow_cap_w == 4'd2) ? 4'b0011 : 4'b1111)
                             : 4'b0001;

  logic uc_sh_probe_tlb_hit_c, uc_sh_probe_perm_c, uc_sh_probe_mmio_c;

  assign uc_sh_probe_pa_c = (!xlate_active_c && !csr_v && !csr_v_xl)
                          ? uc_sh_probe_va_w : uc_tlb_probe_pa;
  assign uc_sh_probe_tlb_hit_c = uc_b3_en_c && uc_sh_probe_valid_w &&
                                 ((!xlate_active_c) ? 1'b1 : uc_tlb_probe_hit);
  assign uc_sh_probe_perm_c    = (!xlate_active_c) ? 1'b1
                                                   : (uc_tlb_probe_perm_ok && uc_tlb_probe_a_ok);
  assign uc_sh_probe_mmio_c    = mosaic_uop_pkg::is_device_addr(uc_sh_probe_pa_c) ||
                                 ((uc_sh_probe_pa_c - mosaic_cfg_pkg::MOSAIC_RAM_BASE) >= mosaic_cfg_pkg::MOSAIC_RAM_SIZE) ||
                                 !mosaic_cfg_pkg::mosaic_pa_normal(uc_sh_probe_pa_c) ||
                                 (xlate_active_c && (uc_tlb_probe_pbmt != 2'd0)) ||
                                 !uc_pmp_allow_c;

  assign uc_sh_pf_req_ready_c = uc_b3_en_c && !uc_tok_cancel_all_c && !uc_prev_pipe_valid_q &&
                                !uc_acc_throttle_q &&
                                (uc_imc_free_mshrs_w > 4'd3);

  mosaic_shadow_dvr #(
      .WINDOW_N        (32),
      .LANES           (4),
      .MAX_OUTSTANDING (8),
      .REGS_N          (32)
  ) u_uc_shadow_dvr (
      .clk_i                    (clk),
      .rst_i                    (rst),
      .spec_off_i               (unconv_spec_off_i || !unconv_shadow_en_i),
      .main_demand_reclaim_i    (vec_block || (sq_count != '0) || (st_fifo_cnt_q != '0)),
      .redirect_i               (redirect_valid || trap_decision),
      .context_chg_i            (tlb_satp_write || tlb_sfence_valid || loc_fence_valid_c),
      .new_context_gen_i        (uc_ctx_gen_q),
      .spare_lane_mask_i        (vec_block ? 4'b0000 : uc_sh_lease_lanes_c),
      .lease_req_i              (uc_sh_lease_req_c),
      .lease_req_lanes_i        (uc_sh_lease_lanes_c),
      .lease_shadow_id_i        (4'd1),
      .lease_context_gen_i      (uc_ctx_gen_q),
      .lease_init_poison_i      (32'd0),
      .snap_wr_valid_i          (uc_sh_snap_wr_c),
      .snap_wr_idx_i            (uc_sh_snap_idx_c),
      .snap_wr_data_i           (uc_arch_regs_q[uc_sh_snap_idx_c]),
      .snap_wr_poison_i         (1'b0),
      .win_push_i               (uc_sh_win_push_c),
      .win_ready_o              (uc_sh_win_ready_w),
      .win_op_i                 (uc_sh_cap_op_q[uc_sh_push_slot_c]),
      .win_rd_i                 (uc_sh_cap_rd_q[uc_sh_push_slot_c]),
      .win_rs1_i                (uc_sh_cap_rs1_q[uc_sh_push_slot_c]),
      .win_rs2_i                (uc_sh_cap_rs2_q[uc_sh_push_slot_c]),
      .win_use_imm_i            (uc_sh_cap_useimm_q[uc_sh_push_slot_c]),
      .win_imm_i                (uc_sh_cap_imm_q[uc_sh_push_slot_c]),
      .win_lane_id_i            (2'd0),
      .win_unk_store_dep_i      ((sq_count != '0) || (st_fifo_cnt_q != '0)),
      .win_past_branch_bound_i  (1'b0),
      .o_probe_valid_o          (uc_sh_probe_valid_w),
      .o_probe_va_o             (uc_sh_probe_va_w),
      .tlb_probe_hit_i          (uc_sh_probe_tlb_hit_c),
      .tlb_perm_ok_i            (uc_sh_probe_perm_c),
      .tlb_probe_pa_i           (uc_sh_probe_pa_c),
      .is_mmio_i                (uc_sh_probe_mmio_c),
      .pf_req_valid_o           (uc_sh_pf_req_valid_w),
      .pf_req_ready_i           (uc_sh_pf_req_ready_c),
      .pf_req_addr_o            (uc_sh_pf_req_addr_w),
      .pf_req_va_o              (uc_sh_pf_req_va_w),
      .pf_req_shadow_id_o       (uc_sh_pf_req_sid_w),
      .pf_req_shadow_gen_o      (uc_sh_pf_req_sgen_w),
      .pf_req_lease_gen_o       (uc_sh_pf_req_lgen_w),
      .pf_req_context_gen_o     (uc_sh_pf_req_cgen_w),
      .pf_req_lane_id_o         (uc_sh_pf_req_lane_w),
      .pf_req_slot_id_o         (uc_sh_pf_req_slot_w),
      .pf_rsp_valid_i           (uc_sh_pf_rsp_valid_q),
      .pf_rsp_slot_id_i         (uc_sh_pf_rsp_slot_q),
      .pf_rsp_shadow_id_i       (uc_sh_pf_rsp_sid_q),
      .pf_rsp_shadow_gen_i      (uc_sh_pf_rsp_sgen_q),
      .pf_rsp_lease_gen_i       (uc_sh_pf_rsp_lgen_q),
      .pf_rsp_context_gen_i     (uc_sh_pf_rsp_cgen_q),
      .pf_rsp_data_i            (uc_sh_pf_rsp_data_q),
      .pf_rsp_fault_i           (uc_sh_pf_rsp_fault_q),
      .o_arch_wr_en_o           (),
      .o_store_req_o            (),
      .o_arch_trap_o            (),
      .lease_grant_o            (uc_sh_lease_grant_w),
      .lease_drained_o          (uc_sh_lease_drained_w),
      .leased_lanes_o           (),
      .shadow_id_o              (),
      .shadow_gen_o             (),
      .lane_lease_gen_o         (),
      .context_gen_o            (),
      .o_head_valid_o           (),
      .o_head_op_o              (),
      .o_head_src_poison_o      (),
      .o_head_blocked_pending_o (),
      .o_win_count_o            (),
      .o_pending_credits_o      (),
      .o_shadow_poison_vec_o    (),
      .o_shadow_reg_rd_idx_i    (5'd0),
      .o_shadow_reg_rd_val_o    (),
      .o_shadow_reg_rd_poison_o (),
      .o_pf_issued_ctr_o        (uc_sh_pf_cnt_w),
      .o_poison_blocked_ctr_o   (),
      .o_rejected_op_ctr_o      (),
      .o_stale_drop_ctr_o       (),
      .o_preempt_ctr_o          ()
  );
  assign o_unconv_shadow_pf_cnt = unconv_shadow_en_i ? uc_sh_pf_cnt_w : 32'd0;

  // --------------------------------------------------------------------------
  // B4.1: Vector Representation Engine (mosaic_vec_rep) + Parallel VRF Fast Path
  // --------------------------------------------------------------------------
  localparam int unsigned UC_VREP_ELEMS = 16;
  typedef enum logic [1:0] {
    VREP_IDLE     = 2'd0,
    VREP_EVAL     = 2'd1,
    VREP_WRITE    = 2'd2,
    VREP_FALLBACK = 2'd3
  } uc_vrep_st_e;

  logic [UC_VREP_ELEMS*64-1:0] uc_vrf_mirror_q [0:31];
  logic [31:0]                 uc_vrf_written_q, uc_vrf_mixed_q;
  logic [1:0]                  uc_vrf_sew_q    [0:31];
  uc_vrep_st_e                 uc_vrep_state_q;
  logic [15:0]                 uc_vrep_pend_mask_q;
  logic [UC_VREP_ELEMS*64-1:0] uc_vrep_vd_data_q;
  logic                        uc_vrep_req_valid_q;
  logic [2:0]                  uc_vrep_op_q;
  logic [1:0]                  uc_vrep_sew_q;
  logic [4:0]                  uc_vrep_vl_q, uc_vrep_vstart_q;
  logic                        uc_vrep_vta_q, uc_vrep_vma_q, uc_vrep_mask_en_q, uc_vrep_use_scalar_q;
  logic [4:0]                  uc_vrep_vs2_q, uc_vrep_vs1_q, uc_vrep_vd_q;
  logic [63:0]                 uc_vrep_scalar_q;
  logic [UC_VREP_ELEMS-1:0]    uc_vrep_mask_q;
  logic                        uc_vrep_rsp_valid_w, uc_vrep_cf_used_w, uc_vrep_fault_w;
  logic [UC_VREP_ELEMS*64-1:0] uc_vrep_vd_data_w;
  logic [31:0]                 uc_vrep_comp_cnt_w;

  logic       uc_vrep_supported_c;
  logic [2:0] uc_vrep_mapped_op_c;
  always_comb begin
    uc_vrep_supported_c = 1'b0;
    uc_vrep_mapped_op_c = 3'd0;
    if (vec_pay_q.kind == 3'd1) begin
      if ((vec_pay_q.family == 5'd0) && (vec_pay_q.op == 4'd0)) begin
        uc_vrep_supported_c = 1'b1; uc_vrep_mapped_op_c = 3'd0; // ADD
      end else if ((vec_pay_q.family == 5'd0) && (vec_pay_q.op == 4'd1)) begin
        uc_vrep_supported_c = 1'b1; uc_vrep_mapped_op_c = 3'd1; // SUB
      end else if ((vec_pay_q.family == 5'd6) && (vec_pay_q.op == 4'd0)) begin
        uc_vrep_supported_c = 1'b1; uc_vrep_mapped_op_c = 3'd2; // AND
      end else if ((vec_pay_q.family == 5'd6) && (vec_pay_q.op == 4'd1)) begin
        uc_vrep_supported_c = 1'b1; uc_vrep_mapped_op_c = 3'd3; // OR
      end else if ((vec_pay_q.family == 5'd6) && (vec_pay_q.op == 4'd2)) begin
        uc_vrep_supported_c = 1'b1; uc_vrep_mapped_op_c = 3'd4; // XOR
      end
    end
  end

  assign uc_vrep_cand_c = unconv_vrep_en_i && (vec_pay_q.kind == 3'd1) &&
                          !vec_desc_illegal && uc_vrep_supported_c &&
                          !vec_pay_q.mask_en && (vec_vstart == 64'd0) &&
                          (vec_vl > 64'd0) && (vec_vl <= 64'(UC_VREP_ELEMS)) &&
                          (vec_vtype[5:3] <= 3'd3) && (vec_vtype[2:0] == 3'd0) &&
                          !uc_vrf_mixed_q[vec_pay_q.vs2] &&
                          ((vec_pay_q.form != 2'd0) || !uc_vrf_mixed_q[vec_pay_q.vs1]) &&
                          !uc_vrf_mixed_q[vec_pay_q.vd];

  assign uc_vrep_wr_active_c = unconv_vrep_en_i && (uc_vrep_state_q == VREP_WRITE) &&
                               !redirect_valid;

  always_comb begin : uc_vrep_wr_sched_comb
    logic [15:0] wused;
    logic [3:0]  wbank;
    int unsigned s_idx;
    uc_vrep_wr_valid_c = {CORE_VEC_SLOTS{1'b0}};
    uc_vrep_wr_base_c  = {(CORE_VEC_SLOTS*5){1'b0}};
    uc_vrep_wr_elem_c  = {(CORE_VEC_SLOTS*7){1'b0}};
    uc_vrep_wr_sew_c   = {(CORE_VEC_SLOTS*3){1'b0}};
    uc_vrep_wr_lmul_c  = {(CORE_VEC_SLOTS*4){1'b0}};
    uc_vrep_wr_data_c  = {(CORE_VEC_SLOTS*64){1'b0}};
    wused = 16'd0;
    wbank = 4'd0;
    s_idx = 0;
    if (uc_vrep_wr_active_c) begin
      for (int unsigned e = 0; e < UC_VREP_ELEMS; e++) begin
        if (uc_vrep_sew_q == 2'd0)      wbank = e[5:2];
        else if (uc_vrep_sew_q == 2'd1) wbank = e[4:1];
        else                            wbank = e[3:0];
        if (uc_vrep_pend_mask_q[e] && !wused[wbank] && (s_idx < CORE_VEC_SLOTS)) begin
          uc_vrep_wr_valid_c[s_idx]               = 1'b1;
          uc_vrep_wr_base_c[s_idx*5 +: 5]         = uc_vrep_vd_q;
          uc_vrep_wr_elem_c[s_idx*7 +: 7]         = 7'(e);
          uc_vrep_wr_sew_c[s_idx*3 +: 3]          = 3'd3 + {1'b0, uc_vrep_sew_q};
          uc_vrep_wr_lmul_c[s_idx*4 +: 4]         = 4'd0;
          uc_vrep_wr_data_c[s_idx*64 +: 64]       = uc_vrep_vd_data_q[e*64 +: 64];
          wused[wbank] = 1'b1;
          s_idx = s_idx + 1;
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < 32; i++) begin
        uc_vrf_mirror_q[i] <= '0;
        uc_vrf_sew_q[i]    <= 2'd0;
      end
      uc_vrf_written_q     <= 32'd0;
      uc_vrf_mixed_q       <= 32'd0;
      uc_vrep_state_q      <= VREP_IDLE;
      uc_vrep_pend_mask_q  <= 16'd0;
      uc_vrep_vd_data_q    <= {(UC_VREP_ELEMS*64){1'b0}};
      uc_vrep_req_valid_q  <= 1'b0;
      uc_vrep_fb_pulse_q   <= 1'b0;
      uc_vrep_done_q       <= 1'b0;
      uc_vrep_op_q         <= 3'd0;
      uc_vrep_sew_q        <= 2'd0;
      uc_vrep_vl_q         <= 5'd0;
      uc_vrep_vstart_q     <= 5'd0;
      uc_vrep_vta_q        <= 1'b0;
      uc_vrep_vma_q        <= 1'b0;
      uc_vrep_mask_en_q    <= 1'b0;
      uc_vrep_use_scalar_q <= 1'b0;
      uc_vrep_vs2_q        <= 5'd0;
      uc_vrep_vs1_q        <= 5'd0;
      uc_vrep_vd_q         <= 5'd0;
      uc_vrep_scalar_q     <= 64'd0;
      uc_vrep_mask_q       <= {UC_VREP_ELEMS{1'b1}};
    end else begin
      uc_vrep_req_valid_q <= 1'b0;
      uc_vrep_fb_pulse_q  <= 1'b0;
      uc_vrep_done_q      <= 1'b0;

      for (int unsigned p = 0; p < CORE_VEC_SLOTS; p++) begin
        if (vec_vrf_wr_valid[p] && vec_vrf_wr_gnt[p]) begin
          logic [4:0] vbase_v;
          logic [6:0] velem_v;
          logic [2:0] vsew3_v;
          logic [1:0] vsew_v;
          logic [3:0] vlmul_v;
          vbase_v = vec_vrf_wr_base[p*5 +: 5];
          velem_v = vec_vrf_wr_elem[p*7 +: 7];
          vsew3_v = vec_vrf_wr_sew[p*3 +: 3];
          vsew_v  = vsew3_v[1:0] - 2'd3;
          vlmul_v = vec_vrf_wr_lmul[p*4 +: 4];
          if ((vlmul_v != 4'd0) || (velem_v >= 7'(UC_VREP_ELEMS)) ||
              (vsew3_v < 3'd3) || (vsew3_v > 3'd6) ||
              (uc_vrf_written_q[vbase_v] && (uc_vrf_sew_q[vbase_v] != vsew_v))) begin
            uc_vrf_mixed_q[vbase_v] <= 1'b1;
          end else begin
            logic [63:0] wmask_v;
            case (vsew_v)
              2'd0:    wmask_v = 64'h0000_0000_0000_00FF;
              2'd1:    wmask_v = 64'h0000_0000_0000_FFFF;
              2'd2:    wmask_v = 64'h0000_0000_FFFF_FFFF;
              default: wmask_v = 64'hFFFF_FFFF_FFFF_FFFF;
            endcase
            uc_vrf_written_q[vbase_v] <= 1'b1;
            uc_vrf_sew_q[vbase_v]     <= vsew_v;
            uc_vrf_mirror_q[vbase_v][velem_v[3:0]*64 +: 64] <=
                (uc_vrf_mirror_q[vbase_v][velem_v[3:0]*64 +: 64] & ~wmask_v) |
                (vec_vrf_wr_data[p*64 +: 64] & wmask_v);
          end
        end
      end

      if (redirect_valid || !unconv_vrep_en_i) begin
        uc_vrep_state_q     <= VREP_IDLE;
        uc_vrep_pend_mask_q <= 16'd0;
      end else begin
        unique case (uc_vrep_state_q)
          VREP_IDLE: begin
            if (vec_alu_exec_valid && uc_vrep_cand_c) begin
              uc_vrep_req_valid_q  <= 1'b1;
              uc_vrep_op_q         <= uc_vrep_mapped_op_c;
              uc_vrep_sew_q        <= vec_vtype[4:3];
              uc_vrep_vl_q         <= vec_vl[4:0];
              uc_vrep_vstart_q     <= vec_vstart[4:0];
              uc_vrep_vta_q        <= vec_vtype[6] || (vec_vl == vec_vlmax);
              uc_vrep_vma_q        <= vec_vtype[7] || !vec_pay_q.mask_en;
              uc_vrep_mask_en_q    <= vec_pay_q.mask_en;
              uc_vrep_use_scalar_q <= (vec_pay_q.form != 2'd0);
              uc_vrep_vs2_q        <= vec_pay_q.vs2;
              uc_vrep_vs1_q        <= vec_pay_q.vs1;
              uc_vrep_vd_q         <= vec_pay_q.vd;
              uc_vrep_scalar_q     <= vec_alu_scalar;
              uc_vrep_mask_q       <= uc_vrf_mirror_q[0][UC_VREP_ELEMS-1:0];
              uc_vrep_state_q      <= VREP_EVAL;
            end
          end
          VREP_EVAL: begin
            if (uc_vrep_rsp_valid_w) begin
              if (uc_vrep_cf_used_w && !uc_vrep_fault_w) begin
                /* verilator lint_off UNUSEDSIGNAL */
                logic [16:0] mask_full_v;
                /* verilator lint_on UNUSEDSIGNAL */
                mask_full_v          = (17'd1 << uc_vrep_vl_q) - 17'd1;
                uc_vrep_vd_data_q   <= uc_vrep_vd_data_w;
                uc_vrep_pend_mask_q <= mask_full_v[15:0];
                uc_vrep_state_q     <= VREP_WRITE;
              end else begin
                uc_vrep_fb_pulse_q  <= 1'b1;
                uc_vrep_state_q     <= VREP_FALLBACK;
              end
            end
          end
          VREP_WRITE: begin
            logic [15:0] next_pend_v;
            next_pend_v = uc_vrep_pend_mask_q;
            for (int unsigned s = 0; s < CORE_VEC_SLOTS; s++) begin
              if (uc_vrep_wr_valid_c[s] && vec_vrf_wr_gnt[s]) begin
                next_pend_v[uc_vrep_wr_elem_c[s*7 +: 4]] = 1'b0;
              end
            end
            uc_vrep_pend_mask_q <= next_pend_v;
            if (next_pend_v == 16'd0) begin
              uc_vrep_done_q  <= 1'b1;
              uc_vrep_state_q <= VREP_IDLE;
            end
          end
          VREP_FALLBACK: begin
            if (vec_pool_done || !vec_valid_q) begin
              uc_vrep_state_q <= VREP_IDLE;
            end
          end
          default: uc_vrep_state_q <= VREP_IDLE;
        endcase
      end
    end
  end

  mosaic_vec_rep #(
      .MAX_ELEMS (UC_VREP_ELEMS)
  ) u_uc_vec_rep (
      .clk_i                  (clk),
      .rst_i                  (rst),
      .req_valid_i            (uc_vrep_req_valid_q),
      .op_i                   (uc_vrep_op_q),
      .vsew_i                 (uc_vrep_sew_q),
      .vl_i                   (uc_vrep_vl_q),
      .vstart_i               (uc_vrep_vstart_q),
      .vta_i                  (uc_vrep_vta_q),
      .vma_i                  (uc_vrep_vma_q),
      .mask_en_i              (uc_vrep_mask_en_q),
      .mask_i                 (uc_vrep_mask_q),
      .use_scalar_i           (uc_vrep_use_scalar_q),
      .is_sat_i               (1'b0),
      .is_widen_i             (1'b0),
      .is_fp_round_i          (1'b0),
      .partial_fault_i        (1'b0),
      .fault_elem_i           (5'd0),
      .vs2_data_i             (uc_vrf_mirror_q[uc_vrep_vs2_q]),
      .vs1_data_i             (uc_vrf_mirror_q[uc_vrep_vs1_q]),
      .scalar_i               (uc_vrep_scalar_q),
      .old_dst_i              (uc_vrf_mirror_q[uc_vrep_vd_q]),
      .rsp_valid_o            (uc_vrep_rsp_valid_w),
      .vs2_repr_o             (),
      .vs1_repr_o             (),
      .dst_repr_o             (),
      .dst_base_o             (),
      .dst_stride_o           (),
      .dst_sparse_cnt_o       (),
      .dst_sparse_mask_o      (),
      .dst_closed_form_used_o (uc_vrep_cf_used_w),
      .dst_materialized_o     (),
      .vd_data_o              (uc_vrep_vd_data_w),
      .fault_o                (uc_vrep_fault_w),
      .new_vstart_o           (),
      .o_closed_form_ctr_o    (),
      .o_materialize_ctr_o    (),
      .o_eval_ctr_o           (uc_vrep_comp_cnt_w)
  );
  assign o_unconv_vrep_comp_cnt = unconv_vrep_en_i ? uc_vrep_comp_cnt_w : 32'd0;

  // --------------------------------------------------------------------------
  // B4.2: Adaptive Bottleneck Mode Controller (mosaic_bottleneck_ctrl)
  // --------------------------------------------------------------------------
  logic       uc_bctrl_ack_req_w;
  logic [2:0] uc_bctrl_mode_w;
  logic       uc_bctrl_fe_stall_c, uc_bctrl_dep_stall_c, uc_bctrl_mem_stall_c, uc_bctrl_mshr_stall_c;
  logic       uc_bctrl_iq_drained_c, uc_bctrl_fu_drained_c, uc_bctrl_tok_drained_c;

  assign uc_bctrl_fe_stall_c   = (!(|dbuf_occupancy) && !recovering && !vec_block && !wfi_halt);
  assign uc_bctrl_dep_stall_c  = ((dbuf_occupancy != '0) && (uc_ren_exhaust_any_c || ((dbuf_pop_count == '0) && !uc_iq_stall_any_c)));
  assign uc_bctrl_mem_stall_c  = dc_miss_p || ((mem_owner_q == MEM_OWN_EP) && !ser_out_dev_c);
  assign uc_bctrl_mshr_stall_c = (uc_imc_free_mshrs_w == 4'd0) || uc_iq_stall_any_c ||
                                 (lq_inflight_count >= $bits(lq_inflight_count)'(CORE_LQ_N));

  assign uc_bctrl_iq_drained_c  = uc_iq_empty_all_c;
  assign uc_bctrl_fu_drained_c  = (lq_inflight_count == '0) && (sq_count == '0) && !ep_busy && !sq_inflight;
  assign uc_bctrl_tok_drained_c = (uc_tok_live_cnt_w == 32'd0) && (uc_imc_inflight_cnt_w == 32'd0);

  mosaic_bottleneck_ctrl #(
      .CONF_WIN           (2),
      .MIN_DWELL          (16),
      .COOLDOWN           (8),
      .DRAIN_TIMEOUT      (32),
      .MAX_SWITCH_CAP     (8),
      .SWITCH_EPOCH_CYC   (256),
      .MIN_DEMAND_RESERVE (4'd2),
      .TOTAL_MSHR_BUDGET  (4'd8),
      .TOTAL_LANES        (4'd8)
  ) u_uc_bctrl (
      .clk_i                 (clk),
      .rst_i                 (rst),
      .adaptive_en_i         (unconv_bctrl_en_i),
      .manual_en_i           (1'b0),
      .manual_mode_i         (3'd0),
      .switch_cap_reset_i    (1'b0),
      .window_cycles_i       (16'd256),
      .enter_thresh_pct_i    (8'd35),
      .exit_thresh_pct_i     (8'd15),
      .hyst_margin_pct_i     (8'd15),
      .pmu_wired_mask_i      (8'b1110_1111),
      .l2_present_i          (1'b0),
      .pmu_fe_stall_i        ({3'd0, uc_bctrl_fe_stall_c}),
      .pmu_br_recover_i      ({3'd0, recovering || redirect_valid}),
      .pmu_dep_stall_i       ({3'd0, uc_bctrl_dep_stall_c}),
      .pmu_l1_miss_i         ({3'd0, uc_bctrl_mem_stall_c}),
      .pmu_l2_miss_i         (4'd0),
      .pmu_mshr_stall_i      ({3'd0, uc_bctrl_mshr_stall_c}),
      .pmu_compute_busy_i    (uc_grant_ones_c),
      .pmu_vec_active_i      ({3'd0, vec_valid_q && (vec_state_q == VEC_RUN)}),
      .iq_drained_i          (uc_bctrl_iq_drained_c),
      .fu_drained_i          (uc_bctrl_fu_drained_c),
      .vrf_drained_i         (!vec_valid_q),
      .tok_drained_i         (uc_bctrl_tok_drained_c),
      .shadow_drained_i      (uc_sh_lease_drained_w),
      .ack_valid_i           (uc_bctrl_ack_req_w),
      .irq_abort_i           (irq_valid || trap_decision || wfi_halt),
      .active_mode_o         (uc_bctrl_mode_w),
      .pending_mode_o        (),
      .classified_phase_o    (),
      .fsm_state_o           (),
      .ctrl_gen_o            (),
      .stop_admit_o          (uc_bctrl_stop_admit),
      .ack_req_o             (uc_bctrl_ack_req_w),
      .publish_o             (),
      .abort_pulse_o         (),
      .last_aborted_o        (),
      .lt_bias_o             (uc_bctrl_lt_bias_w),
      .mpp_budget_o          (uc_bctrl_mpp_budget_w),
      .shadow_lane_cap_o     (uc_bctrl_shadow_cap_w),
      .vec_lane_quota_o      (uc_bctrl_vec_quota_w),
      .demand_reserve_o      (),
      .pmu_valid_o           (),
      .baseline_frozen_o     (),
      .l2_eff_used_o         (),
      .conf_cnt_o            (),
      .dwell_cnt_o           (),
      .cooldown_cnt_o        (),
      .switch_capped_o       (),
      .mode_illegal_o        (),
      .o_window_ctr_o        (),
      .o_switch_ctr_o        (),
      .o_abort_ctr_o         (),
      .o_timeout_abort_ctr_o ()
  );
  // Keep vec_lane_quota_o cleanly observed without overriding architectural lane_quota
  assign o_unconv_bctrl_mode = unconv_bctrl_en_i ? (uc_bctrl_mode_w | {2'd0, (uc_bctrl_vec_quota_w == 4'hF)}) : 3'd0;

  assign o_inflight_busy = (|rob_occupied) || ep_busy || (|sq_count) || sq_inflight || (|lq_inflight_count);
  assign o_arch_pc       = rob_head_valid[0] ? rob_head_pc[0] : fetch_pc_q;
  assign o_arch_asid     = csr_satp[59:44];

  /* verilator lint_on PINCONNECTEMPTY */

endmodule : mosaic_core

`default_nettype wire
