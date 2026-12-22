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

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*dmem_req_pbmt_o*"
lint_off -rule PINMISSING -file "*" -match "*o_coh_cmo_*"
lint_off -rule PINMISSING -file "*" -match "*pod_donor_*"
lint_off -rule PINMISSING -file "*" -match "*tma_pmu_*"
lint_off -rule PINMISSING -file "*" -match "*tma_diag_pmu_*"
lint_off -rule PINMISSING -file "*" -match "*chimera_cfg_*"
lint_off -rule PINMISSING -file "*" -match "*chimera_xcmd_*"
lint_off -rule PINMISSING -file "*" -match "*chimera_pack_*"
lint_off -rule PINMISSING -file "*" -match "*l2uoc_mem_*"
`verilog
`endif

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
`include "mosaic_pod_exec.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */

/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"
`include "mosaic_csr_pkg.svh"
`include "mosaic_core_internal_pkg.sv"
`ifndef VERILATOR
`ifndef MOSAIC_ICG_SV_
`include "mosaic_icg.sv"
`endif
`ifndef MOSAIC_WCB_SV_
`include "mosaic_wcb.sv"
`default_nettype none
`endif
`endif


module mosaic_core
  import mosaic_core_internal_pkg::*;
#(
    // The hart this core is (I-064). Default 0: every existing instantiation,
    // every existing case and ACT4 build the machine they always built.
    parameter int unsigned HART_ID = 0,
    // The PC this hart resets to. Default is the platform's reset vector, so a
    // driver that does not override it boots where it always did; the two-hart
    // wrapper gives each hart its own so they can run different programs.
    parameter logic [63:0] RESET_PC = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    // Testbench-only override (default 0): enables Wave 10D-2/10D-4 on p0..p3
    // (CORE_ALLOC_N == 2) solely for targeted unit verification while keeping
    // shipping p0..p3 and W2 100% bit-exact by default.
    parameter bit          FORCE_WAVE10D4 = 1'b0,
    // Compile-time RVV vector subsystem enable (Wave 13A-1, Defect #1):
    // Default 1 on all shipping p0..p3 profiles; override to 0 via
    // -DMOSAIC_VEC_ENABLE=0 or -GVEC_ENABLE=0 on scalar MCU tiers
    // (W1/W1.5/W4-Chimera-MCU) to prune the RVV execution pool, VRF, LSU,
    // restart, chain, descriptor, cfg, lane broker, and vrep mirror cleanly
    // while trapping RVV opcodes and vector CSR accesses as illegal.
    parameter bit          VEC_ENABLE     = CORE_VEC_ENABLE,
    // Wave 19B parameterized core pruning hooks (defaults preserve 100%
    // bit-exact W4_STD and p0..p3 behavior unless explicitly overridden):
    //   BR_CKPTS            : branch checkpoint count (4, 8, or 16)
    //   VEC_COMPACT_PIPE128 : 1 = compact 1x/2x128b mosaic_vpu_pipe128 pool
    //   GENERATE_UNCONV     : 0 = compile-time prune all 9 u_uc_* subsystems
    parameter int unsigned BR_CKPTS            = 16,
    parameter bit          VEC_COMPACT_PIPE128 = 1'b0,
    parameter bit          GENERATE_UNCONV     = 1'b1,
    parameter bit          PMM_PMLEN16_EN      = 1'b0,
    parameter bit          ENABLE_PG16K        = 1'b1,
    parameter bit          ZTSO_OBS_EXPORT     = 1'b0,
    parameter bit          CORE_ZTSO_SNOOP_EN  = 1'b0,
    // Wave 20B Track 3: Parameterized inline frontend buffer depths (0 = auto SKU default:
    // full geometry when GENERATE_UNCONV==1 preserving 100% bit-exact W4_STD & W2/p0..p3;
    // compact 130nm geometry when GENERATE_UNCONV==0 shedding >140k inline FFs).
    parameter int unsigned CORE_FE_LBUF_LINES  = 0,
    parameter int unsigned CORE_LB_DEPTH       = 0,
    parameter int unsigned CORE_BPU_UPD_N      = 0,
    parameter int unsigned CORE_FE_PF_N        = 0,
    // Wave 20B Track 4: Multi-node L1 SRAM registered-DOUT option (default 0 = 1-cycle hit)
    // and hierarchical/coarse Integrated Clock Gating (ICG) master switch (default 1).
    parameter bit          L1_REG_DOUT_EN      = 1'b0,
    parameter bit          ICG_EN              = 1'b1,
    // Wave 21 Track 21-A: Compile-time clean-copy locality buffer (LLB) enable
    // (defaults to GENERATE_UNCONV: 1'b1 on p0..p3 & W4_STD bit-exact; 1'b0 on
    // W4_130NM & W4_STD_PROD where Tile-L0 + shared L2 supersede per-core LLB).
    parameter bit          ENABLE_LLB              = GENERATE_UNCONV,
    // Wave 22 Phase 2: Full-stack virtualization, security, Zvkng/Zicfi/Zkr,
    // Chimera v2.5 virtual-memory fetch, speculatively renamed aux6, and
    // shared-core 2-way SMT plumbing (all defaults 100% backward-compatible).
    parameter bit          ENABLE_W22_CSRS         = 1'b1,
    parameter bit          ENABLE_AUX6_RENAME      = (CORE_ALLOC_N >= 4),
    parameter bit          ENABLE_CHIMERA_VM_FETCH = 1'b0,
    parameter int unsigned CORE_NUM_THREADS        = 1,
    // Phase 2 FPGA/55nm SRAM Cut: optional 1-cycle synchronous 1RW predictor SRAM
    // path (default 0 preserves 100% bit-exact p0..p3 & W4_STD combinational BPU;
    // W4_STD_PROD sets 1 with zero-bubble F0 pre-query & RMW-safe update gating).
    parameter bit          SYNC_PRED_SRAM          = 1'b0,
    // Track R3: standalone 16 KiB 4-bank Tile-L0 enable (default = GENERATE_UNCONV
    // preserves 100% bit-exact p0..p3/W4_STD/W4_130NM; W4_STD_PROD sets 1) and
    // optional ICsprout55 v2 (55nm) hard-SRAM macro binding across L1I/L1D/Tile-L0.
    parameter bit          ENABLE_TILE_L0          = GENERATE_UNCONV,
    parameter bit          USE_ICS55_HARD_SRAM     = 1'b0,
    parameter bit          OMNI_EN                 = 1'b0,
    parameter bit          CHIMERA_NANO_EN         = 1'b0,
    parameter bit          WARM_ONLY_EN            = 1'b0,
    parameter bit          COLD_SHADOW_BANK_EN     = !CHIMERA_NANO_EN,
    // Wave 25 Track B/C: True Dual-Backend Pod physical cluster pruning & lean F2 TLB geometry
    parameter bit          POD_DONOR_CAPABLE       = 1'b0,
    parameter int unsigned CORE_TLB_SETS           = 16,
    parameter int unsigned CORE_TLB_WAYS           = 4,
    // Wave 25.5 Track 1: Zero-critical-path Top-Down TMA hardware PMU (0 = 0 synthesis gates)
    parameter bit          ENABLE_TMA_PMU          = 1'b0,
    // Wave 25.5 Fix 3: FUSED donor steering (0 = Wave 25 legacy least-occupied,
    // 1 = Branch-Local + Locality-First + Producer-Affinity + Saturation-Overflow)
    parameter int unsigned POD_STEER_MODE          = 1,
    parameter int unsigned POD_STEER_BIAS          = 2,
    // Wave 27 Phase 27.2 Track 27.2B: Independently toggled A/B store-drain
    // arbitration (Candidate A) and mosaic_wcb core integration (Candidate B).
`ifdef W27_CONFLICT_ST_ARB_EN_OVERRIDE
    parameter bit          W27_CONFLICT_ST_ARB_EN  = (`W27_CONFLICT_ST_ARB_EN_OVERRIDE != 0),
`else
    parameter bit          W27_CONFLICT_ST_ARB_EN  = 1'b0,
`endif
`ifdef W27_CORE_WCB_EN_OVERRIDE
    parameter bit          W27_CORE_WCB_EN         = (`W27_CORE_WCB_EN_OVERRIDE != 0),
`else
    parameter bit          W27_CORE_WCB_EN         = 1'b0,
`endif
    // Wave 27 Phase 27.3 Track 27.3A: Controlled minimal remote-ALU steer A/B
    // (default 1'b0 = 100% bit-exact preservation of Phase 27.1 & 27.2B).
`ifdef W27_POD_REMOTE_ALU_EN_OVERRIDE
    parameter bit          W27_POD_REMOTE_ALU_EN   = (`W27_POD_REMOTE_ALU_EN_OVERRIDE != 0),
`else
    parameter bit          W27_POD_REMOTE_ALU_EN   = 1'b0,
`endif
    // W4 Chimera-Omni v3.1 Phase 1D: Unified Hierarchical MMU (32I + 32D 2-port +
    // 512-entry 4-way SRAM L2-STLB + 16-entry Superpage Bypass CAM + Multi-Radix PTW2
    // + per-channel Pointer Masking). Opt-in via CORE_W4_CHIMERA so p0..p3 & W1.5
    // keep legacy mosaic_tlb 100% untouched.
    parameter bit          HIER_MMU_V31_EN         = CORE_W4_CHIMERA,
    // W4 Chimera-Omni v3.1 Unified Core Integration parameters:
    //   - UVRF_W: 128 default on W4_STD_PROD (2x 64x128_m4), 256 optional (4x 64x128_m4).
    //   - CHIMERA_V31_FE_EN=1 / LEGACY_PVM_FE_EN=0 default on W4 v3.1 production
    //     (zero ParseVM dark silicon, saving 10 ICS55 SRAM macros: 162 -> 152).
    //     Pass -GLEGACY_PVM_FE_EN=1 -GCHIMERA_V31_FE_EN=0 for legacy Pack v2 regression tests.
    //   - L2_UOC_EN=0 default (shared 1024x4 L1-UOC + II=1 D0..D3 cold decode).
    parameter int unsigned UVRF_W                  = mosaic_cfg_pkg::MOSAIC_VEC_VLEN,
    parameter bit          CHIMERA_V31_FE_EN       = CORE_W4_CHIMERA,
    parameter bit          LEGACY_PVM_FE_EN        = !CORE_W4_CHIMERA,
    parameter bit          L2_UOC_EN               = 1'b0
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
    input  logic [4:0]                  lane_quota_val_i,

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
    output logic                        dmem_req_dirty_wb,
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
    input  logic                        irq_seip_i = 1'b0,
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
    output logic [4:0]                  o_lane_quota,
    output logic [4:0]                  o_lane_req_quota,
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
    output logic [4:0]                  o_lane_quota_max,
    output logic [4:0]                  o_lane_quota_reset,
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
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                        unconv_vrep_en_i   = 1'b0,
    /* verilator lint_on UNUSEDSIGNAL */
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
    output logic [15:0]                 o_arch_asid,

    // Wave 10E: Registered cross-core/cross-hart WB-L1D/store/AMO/CBO/vector snoop broadcast
    output logic                        o_coh_wr_valid,
    output logic [63:0]                 o_coh_wr_addr,
    output logic [3:0]                  o_coh_wr_bytes,
    output logic                        o_coh_wr_all,
    output logic                        o_coh_snoop_busy,

    // Wave 11C: Programmable Frontend Policy & Expanded Fusion / Multi-Branch LBUF Telemetry
    input  logic                        fe_policy_ovr_en_i     = 1'b0,
    input  logic [31:0]                 fe_policy_i            = 32'h0001_FFFF,
    output logic [31:0]                 o_fe_policy_eff_o,
    output logic [31:0]                 o_fe_fus_ext_ctr,
    output logic [31:0]                 o_fe_lb_multibr_hit_ctr,

    // Wave 18B O6: Direct Inline Chimera v2.5 -> u_iqueue µop Injection Port
    // (default chimera_inj_en_i=0 -> literal 0-cycle Native RVA23 bypass, 0% overhead!)
    input  logic                        chimera_inj_en_i       = 1'b0,
    input  logic                        chimera_inj_valid_i    = 1'b0,
    input  logic [CORE_GRP_CNT_W-1:0]   chimera_inj_count_i    = '0,
    input  logic [CORE_DECODE_W*CORE_XLEN-1:0] chimera_inj_pc_i = '0,
    input  logic [CORE_DECODE_W*$bits(mosaic_pkg::decode_ctl_t)-1:0] chimera_inj_ctl_i = '0,
    input  logic [CORE_DECODE_W*3-1:0]  chimera_inj_len_i      = '0,
    input  logic [CORE_DECODE_W*32-1:0] chimera_inj_bits_i     = '0,
    output logic                        chimera_inj_ready_o,
    // Wave 19B: Dynamic guest-profile Ztso ordering request (default 0 = RVWMO)
    input  logic                        chimera_ztso_en_i      = 1'b0,
    // Wave 20A: Hardware 16 KiB granule (`PG16K`), 64B line LR/SC snoop, and closed-loop Ztso replay
    input  logic                        pg16k_en_i             = 1'b0,
    input  logic                        ext_write_line_i       = 1'b0,
    input  logic                        ztso_replay_valid_i    = 1'b0,
    input  logic [CORE_IDX_W-1:0]       ztso_replay_rob_idx_i  = '0,
    input  logic                        ztso_track_full_i      = 1'b0,
    // Wave 22 Phase 2: Optional hardware entropy seed (`Zkr`), Chimera v2.5 pack
    // configuration port (when `ENABLE_CHIMERA_VM_FETCH=1`), & telemetry outputs.
    input  logic [15:0]                 entropy_seed_i         = 16'd0,
    input  logic                        chimera_cfg_valid_i    = 1'b0,
    input  logic [2:0]                  chimera_cfg_op_i       = 3'd0,
    input  logic [9:0]                  chimera_cfg_idx_i      = 10'd0,
    input  logic [2:0]                  chimera_cfg_subword_i  = 3'd0,
    input  logic [63:0]                 chimera_cfg_data_i     = 64'd0,
    output logic                        chimera_cfg_ready_o,
    output logic                        chimera_cfg_reject_o,
    input  logic                        chimera_xcmd_valid_i   = 1'b0,
    input  logic [2:0]                  chimera_xcmd_op_i      = 3'd0,
    input  logic [63:0]                 chimera_xcmd_arg_i     = 64'd0,
    output logic                        chimera_xcmd_ready_o,
    output logic                        chimera_xcmd_ok_o,
    output logic                        chimera_xcmd_reject_o,
    output logic [7:0]                  chimera_xcmd_fault_code_o,
    output logic [2:0]                  chimera_pack_state_o,
    output logic [31:0]                 chimera_pack_hash_o,
    // Wave 24 P0-17 & P0-18: External coherent Zicbom CMO propagation & Svpbmt dmem attribute
    output logic [1:0]                  dmem_req_pbmt_o,
    output logic                        o_coh_cmo_valid,
    output logic [1:0]                  o_coh_cmo_op,
    output logic [63:0]                 o_coh_cmo_pa,
    input  logic                        coh_cmo_ready_i        = 1'b1,
    // Wave 25 Track B/C: True Dual-Backend Pod 1-Cycle Registered Donor Ring Ports
    input  logic                                          pod_donor_master_en_i        = 1'b0,
    input  logic                                          pod_donor_worker_en_i        = 1'b0,
    input  logic                                          pod_donor_exit_flush_i       = 1'b0,
    output logic                                          pod_donor_worker_busy_o,
    output logic [MC_POD_HALF_CLU-1:0]                    pod_donor_m_ins0_valid_o,
    output logic [MC_POD_HALF_CLU*MC_POD_INS_PAY_W-1:0]   pod_donor_m_ins0_pay_o,
    input  logic [MC_POD_HALF_CLU-1:0]                    pod_donor_m_room0_i          = '0,
    output logic [MC_POD_HALF_CLU-1:0]                    pod_donor_m_ins1_valid_o,
    output logic [MC_POD_HALF_CLU*MC_POD_INS_PAY_W-1:0]   pod_donor_m_ins1_pay_o,
    input  logic [MC_POD_HALF_CLU-1:0]                    pod_donor_m_room1_i          = '0,
    input  logic [MC_POD_HALF_CLU*8-1:0]                  pod_donor_m_iq_cnt_i         = '0,
    output logic                                          pod_donor_m_md_valid_o,
    output logic [MC_POD_MD_PAY_W-1:0]                    pod_donor_m_md_pay_o,
    input  logic                                          pod_donor_m_md_ready_i       = 1'b0,
    output logic [MC_POD_WU_SLOTS-1:0]                    pod_donor_m_wu_valid_o,
    output logic [MC_POD_WU_SLOTS*MC_POD_WU_PAY_W-1:0]    pod_donor_m_wu_pay_o,
    output logic                                          pod_donor_m_flush_o,
    output logic                                          pod_donor_m_pflush_v_o,
    output logic [CORE_IDX_W-1:0]                         pod_donor_m_pflush_head_o,
    output logic [CORE_OCC_W-1:0]                         pod_donor_m_pflush_keep_o,
    input  logic [MC_POD_WB_CHS-1:0]                      pod_donor_m_wb_valid_i       = '0,
    input  logic [MC_POD_WB_CHS*CORE_WB_EV_W-1:0]         pod_donor_m_wb_ev_i          = '0,
    output logic [MC_POD_WB_CHS-1:0]                      pod_donor_m_wb_ready_o,
    input  logic [MC_POD_HALF_CLU-1:0]                    pod_donor_m_redir_valid_i    = '0,
    input  logic [MC_POD_HALF_CLU*MC_POD_REDIR_PAY_W-1:0] pod_donor_m_redir_pay_i      = '0,
    output logic [MC_POD_HALF_CLU-1:0]                    pod_donor_m_redir_ack_o,
    input  logic [MC_POD_HALF_CLU-1:0]                    pod_donor_w_ins0_valid_i     = '0,
    input  logic [MC_POD_HALF_CLU*MC_POD_INS_PAY_W-1:0]   pod_donor_w_ins0_pay_i       = '0,
    input  logic [MC_POD_HALF_CLU-1:0]                    pod_donor_w_ins1_valid_i     = '0,
    input  logic [MC_POD_HALF_CLU*MC_POD_INS_PAY_W-1:0]   pod_donor_w_ins1_pay_i       = '0,
    output logic [MC_POD_HALF_CLU*8-1:0]                  pod_donor_w_iq_cnt_o,
    output logic [MC_POD_HALF_CLU-1:0]                    pod_donor_w_flush_busy_o,
    input  logic                                          pod_donor_w_md_valid_i       = 1'b0,
    input  logic [MC_POD_MD_PAY_W-1:0]                    pod_donor_w_md_pay_i         = '0,
    output logic                                          pod_donor_w_md_ready_o,
    input  logic [MC_POD_WU_SLOTS-1:0]                    pod_donor_w_wu_valid_i       = '0,
    input  logic [MC_POD_WU_SLOTS*MC_POD_WU_PAY_W-1:0]    pod_donor_w_wu_pay_i         = '0,
    input  logic                                          pod_donor_w_flush_i          = 1'b0,
    input  logic                                          pod_donor_w_pflush_v_i       = 1'b0,
    input  logic [CORE_IDX_W-1:0]                         pod_donor_w_pflush_head_i    = '0,
    input  logic [CORE_OCC_W-1:0]                         pod_donor_w_pflush_keep_i    = '0,
    output logic [MC_POD_WB_CHS-1:0]                      pod_donor_w_wb_valid_o,
    output logic [MC_POD_WB_CHS*CORE_WB_EV_W-1:0]         pod_donor_w_wb_ev_o,
    input  logic [MC_POD_WB_CHS-1:0]                      pod_donor_w_wb_ready_i       = '0,
    output logic [MC_POD_HALF_CLU-1:0]                    pod_donor_w_redir_valid_o,
    output logic [MC_POD_HALF_CLU*MC_POD_REDIR_PAY_W-1:0] pod_donor_w_redir_pay_o,
    input  logic [MC_POD_HALF_CLU-1:0]                    pod_donor_w_redir_ready_i    = '0,
    output logic                                          pod_donor_w_md_wb_valid_o,
    output mosaic_uop_pkg::wb_event_t                     pod_donor_w_md_wb_ev_o,
    input  logic                                          pod_donor_w_md_wb_ready_i    = 1'b0,
    output logic [3:0]                                    pod_donor_local_issue_inc_o,
    output logic [3:0]                                    pod_donor_local_exec_inc_o,
    output logic [3:0]                                    pod_donor_local_wb_inc_o,
    output logic [3:0]                                    pod_donor_worker_exec_inc_o,
    output logic [28*32-1:0]                              tma_pmu_flat_o,
    output logic [24*32-1:0]                              tma_diag_pmu_flat_o,
    // W4 v3.0: Hardware-Secured L2-UOC 512-bit 2-Beat DRAM Master Port (safe defaults)
    output logic                                          l2uoc_mem_req_valid_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                                          l2uoc_mem_req_ready_i        = 1'b1,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                                          l2uoc_mem_req_we_o,
    output logic [63:0]                                   l2uoc_mem_req_addr_o,
    output logic [511:0]                                  l2uoc_mem_req_wdata_o,
    output logic [3:0]                                    l2uoc_mem_req_src_id_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                                          l2uoc_mem_rsp_valid_i        = 1'b0,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                                          l2uoc_mem_rsp_ready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [511:0]                                  l2uoc_mem_rsp_rdata_i        = 512'd0,
    input  logic                                          l2uoc_mem_rsp_err_i          = 1'b0
    /* verilator lint_on UNUSEDSIGNAL */
);


  // I-064: the hart identity as a 2-bit field, from the parameter. Declared
  // here (inside the module) because it reads the parameter, and used by every
  // producer of a `macro_id_t` in this file so the hart the packets carry and
  // the hart this core is cannot drift.
  localparam logic [CORE_HART_W-1:0] CORE_HART_ID = CORE_HART_W'(HART_ID);

  // Wave 10D-2 / 10D-4 / 12B feature gates (enabled across W1 MCU through W10 Server;
  // FORCE_WAVE10D4 kept as compatibility parameter for unit testbench wrappers).
  localparam bit          POD_F2_LEAN          = POD_DONOR_CAPABLE && !GENERATE_UNCONV && (CORE_ROB_N <= 32);
  localparam bit          CORE_BR_EXEC_RECOVER = FORCE_WAVE10D4 || 1'b1;
  localparam bit          CORE_FTQ_LBUF        = FORCE_WAVE10D4 || 1'b1;
  localparam bit          CORE_QMAP_EN         = FORCE_WAVE10D4 || 1'b1;
  localparam bit          CORE_FUSION_2TO1     = !POD_F2_LEAN && (FORCE_WAVE10D4 || 1'b1);
  localparam bit          CORE_FE_PROG_EN      = FORCE_WAVE10D4 || 1'b1;
  localparam int unsigned FE_PREFUS_W          = (POD_DONOR_CAPABLE && !ENABLE_CHIMERA_VM_FETCH) ? CORE_DECODE_W
                                               : (CORE_FUSION_2TO1 && CORE_MCU_OPT) ? 2
                                               : ((CORE_FUSION_2TO1 && CORE_W4_CHIMERA) ? 8
                                               : ((CORE_FUSION_2TO1 && (CORE_DECODE_W >= 4)) ? (CORE_DECODE_W + 2)
                                                                                              : CORE_DECODE_W));
  localparam int unsigned FE_PREFUS_CNT_W      = (FE_PREFUS_W <= 1) ? 1 : $clog2(FE_PREFUS_W + 1);
  localparam int unsigned FE_PREFUS_IDX_W      = (FE_PREFUS_W <= 1) ? 1 : $clog2(FE_PREFUS_W);
  localparam int unsigned CORE_QMAP_OBS_W      = (CORE_QMAP_EN && GENERATE_UNCONV) ? 8 : 0;
  localparam int unsigned CORE_QMAP_OBS_N      = (CORE_QMAP_OBS_W > 0) ? CORE_QMAP_OBS_W : 1;
  localparam int unsigned CORE_BR_CKPTS        = CORE_BR_EXEC_RECOVER
                                               ? ((BR_CKPTS < CORE_BR_CKPTS_CAP) ? BR_CKPTS : CORE_BR_CKPTS_CAP)
                                               : 0;
  localparam int unsigned CORE_BR_CKPT_W       = (CORE_BR_CKPTS <= 1)
                                               ? 1 : $clog2(CORE_BR_CKPTS);
  localparam int unsigned CORE_BR_CKPT_N       = (CORE_BR_CKPTS > 0) ? CORE_BR_CKPTS : 1;
  // W4 Chimera-Omni v4.0 Wave 1B-1: 48-RAT (`x0..x31 + e0..e15`) & Unified Vector/FP RF (`UVRF`, 96 x VLEN)
  localparam bit          CORE_UVRF_EN         = CORE_W4_CHIMERA && VEC_ENABLE &&
                                                 ((CORE_PRF_N + CORE_UVRF_ENTRIES) <= (1 << CORE_TAG_W));

  // ==========================================================================
  // ==========================================================================
  // Top-level inter-submodule interconnect declarations
  // ==========================================================================
  logic [CORE_XLEN-1:0] fetch_pc_q;
  logic want_imem_req, fetch_slot_free, fetch_req_valid_int, fetch_out_valid;
  logic fetch_out_ready;
  logic [CORE_XLEN-1:0] fetch_out_pc;
  logic [31:0] fetch_deliv_bits;
  logic [2:0] fetch_out_len;
  logic fetch_out_illegal, fetch_out_fault;
  logic [CORE_FETCH_CNT_W-1:0] fetch_outstanding;
  logic fetch_rsp_live;
  logic [2:0] fetch_rsp_len;
  logic [CORE_XLEN-1:0] fetch_next_pc;
  logic [127:0] fetch_dbg_state;
  logic [1:0] fetch_xl_state_q;
  logic [63:0] fetch_xl_htval_q, fetch_xl_htinst_q, fetch_xl_tval_q;
  logic [63:0] fetch_xl_tval_pc_q;
  logic fetch_xl_tval_valid_q;
  logic [63:0] fetch_xl_va_c, fetch_xl_pa_c;
  logic fetch_xl_match_c, fetch_xl_want_c, fetch_xl_cancel_c, fetch_xl_offer_c;
  logic itlb_xl_req_valid, itlb_xl_req_ready;
  logic [63:0] itlb_xl_pa;
  logic itlb_xl_rsp_valid, itlb_xl_fault;
  logic [3:0] itlb_xl_cause;
  logic itlb_xl_guest;
  logic [63:0] itlb_xl_htval, itlb_xl_htinst, itlb_unused_tval;
  logic itlb_hit_c;
  logic [63:0] itlb_hit_pa;
  logic [1:0] itlb_xl_pbmt, itlb_hit_pbmt, fetch_xl_pbmt_c;
  logic itlb_xl_rsp_ready;
  logic [3:0] fetch_xl_pmp_q, itlb_eff_pmp_c, dtlb_eff_pmp_c;
  logic fetch_pmp_wait_c, fetch_pmp_page_uni_c, pmp_f2_lane_allow_c;
  logic [CORE_XLEN-1:0] retire_pay_value_eff [0:CORE_RET_N-1];
  logic ptw_sel_st_c, ptw_sel_lq_c, pg16k_eff_c, hs_pg16k_eff_c;
  logic vs_pg16k_eff_c, g_pg16k_eff_c, pg16k_split_en_c, pg16k_pmp_eff_c;
  logic [3:0] pg16k_cfg_c, pg16k_cfg_prev_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [4:0]  csr_mcfg_mmu;
  logic [1:0]  csr_mchimera_cfg_lock;
  logic [63:0] csr_mseccfg, csr_scfg_chimera;
  logic [63:0] csr_uchimera_handler, csr_uchimera_exit_pc, csr_uchimera_exit_info;
  logic [63:0] csr_sguest_base0, csr_sguest_base1;
  logic [7:0]  csr_uchimera_saved_mode;
  logic [63:0] csr_uchimera_ret_pc;
  logic [1:0]  csr_mstatus_fs, csr_mstatus_vs;
  logic [31:0] cvm_active_omni_cfg_w;
  logic        cvm_overlay_fp_vec_c, cvm_ext_rat_en_c;
  logic                          uexit_hw_en_c;
  logic                          uexit_commit_fire_c;
  logic [63:0] uexit_pc_c, uexit_info_c;
  logic [CORE_ALLOC_N-1:0] cvm_iq_out_is_call_native_w;
  logic [CORE_ALLOC_N-1:0] cvm_dbuf_is_call_native_w;
  logic [CORE_ALLOC_N-1:0] cvm_dbuf_ztso_w;
  logic [CORE_ALLOC_N-1:0]       dbuf_is_swap_c;
  logic [CORE_ALLOC_N-1:0] dbuf_is_call_native_c, dbuf_is_chimera_ret_c;
  logic [CORE_REN_ALLOC_N-1:0] ren2_swap_x2_e6_c;
  logic [CORE_REN_RET_N-1:0]   ren2_commit_swap_x2_e6_c;
  logic [CORE_ROB_N-1:0]   rob_is_call_native_q;
  logic [CORE_ROB_N-1:0]   rob_is_chimera_ret_q;
  logic [CORE_ROB_N-1:0]   rob_call_ret_use_rs1_q;
  logic [CORE_XLEN-1:0]    rob_call_tgt_q [0:CORE_ROB_N-1];
  logic [CORE_ROB_N-1:0]   rob_uop_ztso_q;
  logic [CORE_ROB_N-1:0]   rob_agu_linmem_q;
  logic [1:0]              rob_agu_seg_sel_q [0:CORE_ROB_N-1];
  logic [CORE_ROB_N-1:0]   rob_agu_addr32_q;
  logic [2:0]              rob_sec_pc_delta_q [0:CORE_ROB_N-1];
  logic [CORE_ROB_N-1:0]   rob_sec_op_fault_q;
  logic                    call_native_commit_fire_c, chimera_ret_commit_fire_c;
  logic [63:0]                   call_native_ret_pc_c;
  logic [CORE_ROB_N-1:0]   rob_cvm_is_load_q;
  logic [CORE_ROB_N-1:0]   rob_cvm_pair_head_q;
  logic                          pair_st_head0_c;
  logic [3:0]              pair_ld_allow_lane_c;
  logic [2:0]              pair_st_nst_c;
  logic                          pair_st_wait_alloc_c;
  logic [2:0]              pair_st_chk_cnt_q;
  logic [2:0]              pair_st_commit_rem_q;
  logic [1:0]              pair_st_commit_pos_q;
  logic [CORE_IDX_W-1:0]   pair_st_ridx_q   [0:PAIR_ST_MAX-1];
  logic [CORE_RGEN_W-1:0]  pair_st_rgen_q   [0:PAIR_ST_MAX-1];
  logic                    pair_st_drain_hit_c;
  logic                          pair_st_all_ready_c;
  logic [1:0]              st_chk_lane_c;
  logic                    st_chk_en_c, st_chk_xl_en_c, st_chk_cross_c;
  logic [63:0]             st_chk_va0_c, st_chk_va1_c;
  logic [2:0]              st_chk_size_c;
  logic [3:0]              st_chk_bytes_c, st_chk_lo_bytes_c, st_chk_hi_bytes_c;
  logic                    st_xpg_p0_ok_q;
  logic [CORE_IDX_W-1:0]   st_xpg_ridx_q;
  logic [CORE_RGEN_W-1:0]  st_xpg_rgen_q;
  logic                          st_xpg_match_c;
  logic                    st_r0_match_lo_c, st_r0_match_hi_c, st_hit_cur_c;
  logic [63:0]             st_pa_cur_c;
  logic [3:0]              st_pmp_bytes_cur_c;
  logic                          st_want_cur_c, st_xl_fault_cur_c;
  logic                    st_chk_pmp_need_c, st_chk_pmp_deny_c;
  logic                          st_cur_pass_c;
  logic [CORE_IDX_W-1:0]   rh_idx_v   [0:PAIR_ST_MAX-1];
  logic [CORE_RGEN_W-1:0]  rh_gen_v   [0:PAIR_ST_MAX-1];
  logic                    ztso_any_active_c;
  logic                    lq_req_ztso_w, lq_req2_ztso_w;
  logic                    ztso_ep_ld0_blk_c;
  logic [3:0]  cvm_iq_out_reg_ext_w    [0:CORE_ALLOC_N-1];
  logic [3:0]  cvm_dbuf_reg_ext_w      [0:CORE_ALLOC_N-1];
  logic [1:0]  cvm_iq_out_uv_up_w      [0:CORE_ALLOC_N-1];
  logic [1:0]  cvm_dbuf_uv_up_w        [0:CORE_ALLOC_N-1];
  logic [7:0]  cvm_iq_out_fp80_meta_w  [0:CORE_ALLOC_N-1];
  logic [7:0]  cvm_dbuf_fp80_meta_w    [0:CORE_ALLOC_N-1];
  logic [CORE_ALLOC_N-1:0] cvm_dbuf_is_uexit_w;
  logic [7:0]  cvm_dbuf_uexit_reason_w [0:CORE_ALLOC_N-1];
  logic [31:0] cvm_dbuf_uexit_raw_w    [0:CORE_ALLOC_N-1];
  logic        cvm_inj_has_uexit_w;
  logic [CORE_ROB_N-1:0] rob_rd_ext_q;
  logic [CORE_ROB_N-1:0] rob_ext_persist_wr_q;
  logic [CORE_ROB_N-1:0] rob_ext_persist_dep_q;
  logic [CORE_ROB_N-1:0] rob_cvm_is_uexit_q;
  logic [7:0]            rob_cvm_uexit_reason_q [0:CORE_ROB_N-1];
  logic [31:0]           rob_cvm_uexit_raw_q    [0:CORE_ROB_N-1];
  logic [3:0]            rob_cvm_uexit_glen_q   [0:CORE_ROB_N-1];
  logic [CORE_ROB_N-1:0] rob_omni_guard_uexit_q;
  logic [15:0]           rob_omni_guard_tval_q  [0:CORE_ROB_N-1];
  logic [CORE_REN_ALLOC_N-1:0]                 ren2_alloc_rd_ext;
  logic [3*CORE_REN_ALLOC_N-1:0]               ren2_rs_addr_ext;
  logic [CORE_REN_RET_N-1:0]                   ren2_commit_rd_ext;
  logic [CORE_REN_RET_N-1:0]                   ren_cmt_ext_p_v;
  logic [CORE_REN_RET_N-1:0][2:0]              ren_cmt_ext_p_idx;
  logic [CORE_REN_RET_N-1:0][CORE_TAG_W-1:0]   ren_cmt_ext_p_tag;
  logic [CORE_EXT_DBG_N*CORE_MAP_W-1:0]        ren_dbg_spec_map_ext;
  logic [CORE_EXT_DBG_N*CORE_MAP_W-1:0]        ren_dbg_cmt_map_ext;
  logic                                        ren_alloc_is_x0_eff     [0:CORE_ALLOC_N-1];
  logic                                        ren_alloc_new_valid_eff [0:CORE_ALLOC_N-1];
  logic [CORE_TAG_W-1:0]                       ren_new_tag_disp_eff    [0:CORE_ALLOC_N-1];
  logic [CORE_IGEN_W-1:0]                      ren_new_gen_eff         [0:CORE_ALLOC_N-1];
  logic                                        ren_rs_is_x0_eff        [0:3*CORE_ALLOC_N-1];
  logic                                        ren_rs_bypass_eff       [0:3*CORE_ALLOC_N-1];
  logic [CORE_TAG_W-1:0]                       ren_rs_tag_eff          [0:3*CORE_ALLOC_N-1];
  logic [CORE_IGEN_W-1:0]                      ren_rs_gen_eff          [0:3*CORE_ALLOC_N-1];
  logic [CORE_PRF_N-1:0]                       ren_gen_valid_eff;
  logic [2:0]                                  disp_rq_written_eff;
  logic [CORE_DSP_ERQ_N-1:0]                   disp_rqx_written_eff;
  logic [CORE_BANKS-1:0]                       disp_prf_rsp_valid_eff, disp_prf_rsp_bad_eff, disp_prf_rsp_never_eff;
  logic [CORE_BANKS*CORE_XLEN-1:0]             disp_prf_rsp_data_eff;
  logic [CORE_BANKS-1:0]                       disp_prf_rsp2_valid_eff, disp_prf_rsp2_bad_eff, disp_prf_rsp2_never_eff;
  logic [CORE_BANKS*CORE_XLEN-1:0]             disp_prf_rsp2_data_eff;
  logic [CORE_BANKS-1:0]                       prf_wr_en_eff, prf_wr_gen_valid_eff;
  logic [CORE_BANKS*CORE_TAG_W-1:0]            prf_wr_tag_eff;
  logic [CORE_BANKS*CORE_PGEN_W-1:0]           prf_wr_gen_eff;
  logic [CORE_BANKS*CORE_XLEN-1:0]             prf_wr_data_eff;
  logic                                        ren_wb_valid_to_ren, ren_wb1_valid_to_ren;
  logic                                        ren_wb_acc_from_ren, ren_wb_stale_from_ren, ren_wb_dup_from_ren;
  logic                                        ren_wb1_acc_from_ren, ren_wb1_stale_from_ren, ren_wb1_dup_from_ren;
  logic [CORE_EWB_N-1:0]                       ren_wbx_valid_to_ren;
  logic [CORE_EWB_N-1:0]                       ren_wbx_acc_from_ren, ren_wbx_stale_from_ren, ren_wbx_dup_from_ren;
  logic [CORE_UVRF_ENTRIES-1:0]  uv_free_mask_w;
  logic [CORE_UVRF_FCNT_W-1:0]   uv_free_count_w;
  logic [63:0][CORE_UVRF_TAG_W-1:0] uv_cmt_rat_w;
  logic                          uv_fs_dirty_w;
  logic                          uv_v31_part_en_c;
  logic                                        uv_v31_wbq_hold_c;
  logic [7:0]                                  rob_fp80_meta_q        [0:CORE_ROB_N-1];
  logic [CORE_ROB_N-1:0]         rob_uv_any_fp80_bank_q, rob_uv_any_vs_bank_q;
  logic [CORE_UVRF_TAG_W-1:0]                  rob_fp_src1_ptag_q     [0:CORE_ROB_N-1];
  logic [CORE_UVRF_TAG_W-1:0]                  rob_fp_src2_ptag_q     [0:CORE_ROB_N-1];
  logic [CORE_UVRF_TAG_W-1:0]                  rob_fp_src3_ptag_q     [0:CORE_ROB_N-1];
  logic                                        uv_f89_stall_c;
  logic [15:0]                                 uv_rd0_hi16_w;
  logic [15:0]                                 uv_tag_hi16_q          [0:CORE_UVRF_ENTRIES-1];
  logic                                        uv_rd0_pend_q;
  logic [CORE_UVRF_TAG_W-1:0]                  uv_rd0_ptag_q;
  logic                          uv_rd0_rsp_valid_w;
  logic                                        uv_rd1_valid_c, uv_rd1_ready_w, uv_rd1_rsp_valid_w;
  logic [CORE_UVRF_TAG_W-1:0]                  uv_rd1_tag_c;
  logic [UVRF_W-1:0]                           uv_rd1_rsp_data_w;
  logic                                        uv_wb1_valid_c, uv_wb1_ready_w;
  logic [CORE_UVRF_TAG_W-1:0]                  uv_wb1_tag_c;
  logic [UVRF_W-1:0]                           uv_wb1_data_c;
  logic [CORE_IGEN_W-1:0]                      uv_tag_gen_q        [0:CORE_UVRF_ENTRIES-1];
  logic [1:0]                                  uv_tag_upper_mode_q [0:CORE_UVRF_ENTRIES-1];
  logic [CORE_UVRF_ENTRIES-1:0]  uv_tag_zero32_q;
  logic                                        uv_wbq_nonempty_c, uv_wbq_full_c;
  logic                                        uv_vbuf_dirty_c, uv_keep32_stall_c;
  logic                          fp_state_off_c, fp_load_state_off_c;
  logic                                        uv_mir_wr_nonempty_c, uv_mir_wr_full_c;
  logic                                        uv_mir_drain_stall_c;
  logic                                        mir_save_rd_en_c;
  logic [CORE_XLEN-1:0]                        mir_save_val_c;
  logic                                        mir_rest_active_c;
  logic                                        mir_rest_prf_wr_en_c;
  logic [CORE_TAG_W-1:0]                       mir_rest_prf_wr_tag_c;
  logic [CORE_IGEN_W-1:0]                      mir_rest_prf_wr_gen_c;
  logic [CORE_XLEN-1:0]                        mir_rest_prf_wr_data_c;
  logic                                        uv_rmw_live_c;
  logic [15:0]                                 fp_wb_hi16_w;
  logic                                        fp_wb_is_fp80_w, fp_wb_is_int_borrow_w;
  logic [15:0]                                 fp1_wb_hi16_w;
  logic                                        fp1_wb_is_fp80_w, fp1_wb_is_int_borrow_w;
  logic [31:0]                                 fp_int_borrow_ctr_q;
  logic                                        lq_wb_uv_blk_c, lq2_wb_uv_blk_c;
  logic [63:0] csr_slinmem_base, csr_slinmem_limit;
  logic [1:0]                    csr_hptw_guest_fmt;
  logic [63:0]                   csr_hptw_cfg;
  logic [63:0]                   csr_hptw_ttbr1;
  logic [63:0]                   csr_hptw_la_pwc;
  logic        mmu_v31_inv_busy;
  logic [63:0] mmu_d0_rsp_tval_c;
  logic [63:0] st_r0_tval_q;
  logic [1:0]  csr_ml2uoc_cfg;
  logic [63:0] csr_ml2uoc_base, csr_ml2uoc_mask;
  logic [31:0] cvm_l2uoc_mac_err_ctr_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] csr_ssys_intercept;
  logic csr_hs_pg16k_en, csr_vs_pg16k_en, csr_g_pg16k_en, csr_pg16k_split_en;
  logic csr_mseccfg_we, csr_pmp_or_sec_we_c, pmp_smepmp_active_c, pmp_any_locked_c;
  logic tlb_hfence_vvma_valid, tlb_hfence_gvma_valid, csr_cfi_ssp_we, csr_aux6_we;
  logic [63:0] csr_cfi_ssp_wdata;
  logic [5:0] csr_aux6_wdata, aux6_csr_rdata_c;
  logic cfi_elp_state_w, cfi_lpe_en_eff_c;
  logic [63:0] cfi_ssp_w;
  logic cfi_ss_bus_active_c, cfi_dmem_req_valid_c, cfi_dmem_req_ready_c, cfi_dmem_req_we_c;
  logic [63:0] cfi_dmem_req_addr_c, cfi_dmem_req_wdata_c;
  logic cfi_xl_req_valid_c, cfi_xl_req_kind_w_c;
  logic [63:0] cfi_xl_req_va_c;
  logic ptw_xl_pte_ss, ptw_xl_ss_op_c, cfi_pmp_need_c, pmp_gnt_cfi_c;
  logic cfi_pmp_allow_c, cfi_mem_access_valid_c, cfi_mem_access_is_ss_op_c, cfi_mem_access_is_store_c;
  logic cfi_ord_store_ss_fault_c, ptw_dc_flushing_q, dcache_flush_complete_c, ptw_raw_dmem_want_c;
  logic ptw_st_draining_c, w22_dmem_wr_inv_c;
  logic [63:0] w22_dmem_wr_pa_c;
  logic cvm_active_c, eff_chimera_inj_en_c, eff_chimera_inj_valid_c, cvm_inflight_busy_c;
  logic cvm_drain_for_hold_c, cvm_feed_starve_pulse_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_L1I_WAY_W-1:0]      ic_cpu_rsp_line_way_w;
  logic                           ic_refill_beat_valid_w;
  logic [1:0]                     ic_refill_beat_idx_w;
  logic [CORE_L1I_LINE_IDX_W-1:0] ic_refill_line_idx_w;
  logic [127:0]                   ic_refill_beat_data_w;
  logic                           ic_inv_hit_valid_w;
  logic [CORE_L1I_LINE_IDX_W-1:0] ic_inv_hit_line_idx_w;
  logic [63:0]                    v31_csr_stat_w;
  logic [63:0]                    v31_csr_smt_t1_res_w;
  logic [63:0]                    csr_mhook_mask_match;
  logic [21:0]                    csr_mhook_ctrl;
  logic                           csr_mhook_we_pulse;
  logic [63:0]                    csr_mhook_target_pc;
  logic [63:0]                    csr_v31_cfg;
  logic [63:0]                    csr_v31_data0;
  logic                           csr_v31_cmd_valid;
  logic [63:0]                    csr_v31_cmd_data;
  logic                           v31_s0_hook_en_w;
  logic                           v31_s0_hk_trim_valid_c;
  logic [FE_PREFUS_CNT_W-1:0]     v31_s0_hk_trim_cnt_c;
  logic                           v31_s0_hk_hold_native_c;
  logic                           v31_s0_hk_pc_set_c;
  logic [CORE_XLEN-1:0]           v31_s0_hk_next_pc_c;
  logic                           v31_ft_fault_tval_v_w;
  logic [63:0]                    v31_ft_fault_pc_w;
  logic [63:0]                    v31_ft_fault_tval_w;
  logic [63:0]                    v31_ft_fault_htval_w;
  logic [63:0]                    v31_ft_fault_htinst_w;
  logic                           v31_smt_itlb_owner_w;
  logic                           v31_smt_head0_is_tb_w;
  logic                           v31_smt_tb_fault_contain_c;
  logic                           v31_br_rec_is_tb_w;
  logic [CORE_XLEN-1:0]           v31_br_rec_ta_pc_w;
  logic                           v31_unckpt_redir_tb_w;
  logic [CORE_XLEN-1:0]           v31_ta_arch_pc_w;
  logic [CORE_XLEN-1:0]           fe_ta_redir_pc_c;
  logic                           v31_smt_ic_req_valid_c;
  logic [63:0]                    v31_smt_ic_req_addr_c;
  logic                           v31_smt_ic_pend_c;
  logic                           v31_smt_hold_native_c;
  logic                           v31_smt_coissue_valid_c;
  logic [CORE_GRP_CNT_W-1:0]      v31_smt_coissue_cnt_c;
  logic [CORE_XLEN-1:0]           v31_smt_coissue_pc_c   [0:CORE_DECODE_W-1];
  mosaic_pkg::decode_ctl_t        v31_smt_coissue_ctl_c  [0:CORE_DECODE_W-1];
  logic [2:0]                     v31_smt_coissue_len_c  [0:CORE_DECODE_W-1];
  logic [31:0]                    v31_smt_coissue_bits_c [0:CORE_DECODE_W-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic nb_ld0_want_p0_w, nb_ld0_want_p1_w, nb_ld1_want_p1_w;
  logic [CORE_GRP_CNT_W-1:0] eff_chimera_inj_count_c;
  logic [CORE_DECODE_W*CORE_XLEN-1:0] eff_chimera_inj_pc_c;
  logic [CORE_DECODE_W*$bits(mosaic_pkg::decode_ctl_t)-1:0] eff_chimera_inj_ctl_c;
  localparam bit CORE_OMNI_EXEC_EN = OMNI_EN || ENABLE_CHIMERA_VM_FETCH;
  logic omni_md0_cand_c, omni_md0_hit_c, omni_md0_rdy_c, omni_wb_valid_c;
  logic omni_wb_ready_c;
  mosaic_uop_pkg::wb_event_t omni_wb_ev_c;
  logic omni_exc_offer_c, omni_vec_vta_ovr_c, omni_vec_vta_val_c, omni_vec_vta_zero_c;
  logic omni_vec_vfix128_c, omni_vec_vfix256_c;
  logic [CORE_DECODE_W*3-1:0] eff_chimera_inj_len_c;
  logic [CORE_DECODE_W*32-1:0] eff_chimera_inj_bits_c;
  logic cvm_ic_req_valid_c, cvm_itlb_req_valid_c, cvm_itlb_cancel_c;
  logic [63:0] cvm_ic_req_addr_c, cvm_itlb_req_va_c;
  logic [1:0] cvm_ic_req_pbmt_c;
  logic dc_inv_busy_w, ic_inv_busy_w, ic_mem_req_valid_w, ic_mem_req_cpu_w;
  mosaic_uop_pkg::mem_req_t ic_mem_req_w;
  logic cvm_dc_inv_valid_w, cvm_dc_flush_req_w;
  logic [63:0] cvm_dc_inv_addr_w;
  logic cvm_ic_inv_valid_w, cvm_ic_flush_req_w;
  logic [63:0] cvm_ic_inv_addr_w;
  logic cvm_im_dclean_hold_w, cvm_smc_busy_w, cvm_smc_drain_wcb_w, cvm_smc_replay_pend_w;
  logic cvm_smc_replay_redir_w, cvm_smc_pre_ret_hold_w, cvm_st0_smc_hit_w, cvm_pmp_need_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic pmp_gnt_cvm_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] cvm_pmp_addr_c;
  logic [3:0] cvm_pmp_bytes_c;
  logic aux6_alloc_stall_c;
  logic [63:0] csr_vsatp_prev_q, csr_hgatp_prev_q;
  logic csr_v_prev_q, ztso_replay_pend_q, ztso_track_full_eff_c, ztso_track_almost_full_eff_c;
  logic rob_head_replay_c, fp0_unit_busy, fp1_unit_busy, md0_unit_busy;
  logic md1_unit_busy;
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */
  logic st0_pmp_wait_c, ep_pmp_wait_c, cas_hi_pmp_wait_c, vec_lsu_mreq_valid;
  logic vec_lsu_mreq_ready;
  logic [63:0] vec_lsu_mreq_va;
  logic [1:0] vec_xl_pbmt_c;
  logic vec_xl_req_valid_c, vec_xl_req_accepted_c, vec_xl_busy_c;
  logic [63:0] vec_xl_va_c;
  logic [1:0] vec_xl_kind_c;
  logic vec_fault_va_valid_q;
  logic [63:0] vec_fault_va_q;
  logic vec_xl_fault_rsp_q;
  logic [3:0] vec_xl_fault_code_q;
  logic [6:0] vec_xl_fault_elem_q;
  logic [3:0] vec_xl_fault_field_q;
  logic ptw_pmp_fault_rsp_q, iptw_pmp_fault_rsp_q;
  logic [3:0] lq_hold_pmp_q, st_r0_pmp_q, ser_hold_pmp_q;
  logic iptw_mem_req_valid, iptw_mem_req_ready, iptw_mem_we;
  logic [63:0] iptw_mem_addr, iptw_mem_wdata;
  logic [7:0] iptw_mem_wstrb;
  logic iptw_mem_rsp_valid, iptw_mem_rsp_ready, iptw_mem_fault;
  logic [63:0] iptw_mem_rdata;
  logic redirect_valid;
  logic [CORE_XLEN-1:0] redirect_pc;
  logic rob_flush_pulse, cluster_flush_pulse, recovering, br_inflight;
  logic wfi_inflight_q, redir_act_valid, redir_act_taken;
  logic [CORE_XLEN-1:0]        grp_lane_pc_q   [0:CORE_DECODE_W-1];
  logic [31:0]                 grp_lane_bits_q [0:CORE_DECODE_W-1];
  logic [2:0]                  grp_lane_len_q  [0:CORE_DECODE_W-1];
  logic [CORE_DECODE_W-1:0] grp_lane_illegal_q, grp_lane_fault_q, grp_lane_pmp_q;
  logic [4:0]                  grp_lane_xcause_q [0:CORE_DECODE_W-1];
  logic [CORE_GRP_CNT_W-1:0] grp_cnt_q;
  logic [CORE_XLEN-1:0]        grp_lane_pc     [0:FE_PREFUS_W-1];
  logic [31:0]                 grp_lane_bits   [0:FE_PREFUS_W-1];
  logic [2:0]                  grp_lane_len    [0:FE_PREFUS_W-1];
  logic [FE_PREFUS_W-1:0] grp_lane_illegal, grp_lane_fault, grp_lane_pmp;
  mosaic_pkg::decode_ctl_t     grp_ctl         [0:FE_PREFUS_W-1];
  logic [CORE_GRP_CNT_W-1:0] fus_iq_push_count;
  logic [FE_PREFUS_CNT_W-1:0] fe_consumed_raw_cnt_c;
  logic [CORE_XLEN-1:0] fe_eff_next_pc_c;
  logic [1:0] fus_inhibit_cnt_q;
  logic fus_defuse_redir_c, fus_defuse_st_arm_c, fus_defuse_store_q;
  logic [CORE_ROB_N-1:0] rob_fus_flag_q;
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */
  logic [2:0]                  rob_fus_len0_q  [0:CORE_ROB_N-1];
  logic [$clog2(CORE_RET_N+1)-1:0] retire_count_extra;
  logic [CORE_XLEN-1:0]        rob_br_pc_c     [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0] grp_in_pc;
  logic [31:0] grp_in_bits;
  logic [2:0] grp_in_len;
  logic grp_in_illegal, grp_in_fault, grp_in_pmp;
  logic [4:0] grp_in_xcause;
  logic grp_take, grp_can_accept;
  logic [CORE_GRP_CNT_W-1:0] grp_prov_cnt;
  logic grp_push_fire, iq_push_valid;
  logic [CORE_GRP_CNT_W-1:0] iq_push_count;
  localparam bit CORE_PIPE_RENAME = (CORE_ALLOC_N >= 4) && !POD_F2_LEAN;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_POP_CNT_W-1:0] iq_pop_count;
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDSIGNAL */
  logic                      r1_valid_q      [0:CORE_ALLOC_N-1];
  logic [CORE_POP_CNT_W-1:0]     r1_cnt_q;
  logic                          r1_fire_c, r2_ready_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                      dbuf_valid [0:CORE_ALLOC_N-1];
  logic [CORE_XLEN-1:0]      dbuf_pc    [0:CORE_ALLOC_N-1];
  mosaic_pkg::decode_ctl_t   dbuf_ctl   [0:CORE_ALLOC_N-1];
  logic [2:0]                dbuf_len   [0:CORE_ALLOC_N-1];
  logic [31:0]               dbuf_bits  [0:CORE_ALLOC_N-1];
  logic dbuf_room, dbuf_hold;
  /* verilator lint_off UNUSEDSIGNAL */
  logic iq_push_ready_raw;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CORE_POP_CNT_W-1:0] dbuf_pop_count;
  logic [CORE_DBUF_CNT_W-1:0] dbuf_occupancy;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                      qmap_iq_obs_valid [0:CORE_QMAP_OBS_N-1];
  logic [CORE_XLEN-1:0]      qmap_iq_obs_pc    [0:CORE_QMAP_OBS_N-1];
  mosaic_pkg::decode_ctl_t   qmap_iq_obs_ctl   [0:CORE_QMAP_OBS_N-1];
  logic [2:0]                qmap_iq_obs_len   [0:CORE_QMAP_OBS_N-1];
  logic [31:0]               qmap_iq_obs_bits  [0:CORE_QMAP_OBS_N-1];
  logic                      qmap_ld_ret_v_q;
  logic [CORE_TAG_W-1:0]     qmap_ld_ret_tag_q;
  logic [CORE_IGEN_W-1:0]    qmap_ld_ret_gen_q;
  logic [CORE_XLEN-1:0]      qmap_ld_ret_val_q;
  logic                      disp_qmap_ptr_valid;
  logic [CORE_XLEN-1:0]      disp_qmap_ptr_pc, disp_qmap_ptr_va;
  logic [1:0]                disp_qmap_ptr_size;
  logic                      disp_qmap_rdy_valid;
  logic [CORE_XLEN-1:0]      disp_qmap_rdy_pc, disp_qmap_rdy_va;
  logic [1:0]                disp_qmap_rdy_size;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [4:0]                alloc_rd_w [0:CORE_ALLOC_N-1];
  logic [2:0] disp_rq_valid, disp_rq_written;
  logic [2:0][CORE_TAG_W-1:0] disp_rq_tag;
  logic [2:0][CORE_IGEN_W-1:0] disp_rq_gen;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_DSP_ERQ_N-1:0]              disp_rqx_valid, disp_rqx_written;
  logic [CORE_DSP_ERQ_N*CORE_TAG_W-1:0]   disp_rqx_tag;
  logic [CORE_DSP_ERQ_N*CORE_IGEN_W-1:0]  disp_rqx_gen;
  /* verilator lint_on UNUSEDSIGNAL */
  logic ren_alloc_req [0:CORE_ALLOC_N-1];
  logic ren_alloc_accepted [0:CORE_ALLOC_N-1];
  logic ren_alloc_exhausted [0:CORE_ALLOC_N-1];
  logic ren_alloc_squashed [0:CORE_ALLOC_N-1];
  logic ren_alloc_is_x0 [0:CORE_ALLOC_N-1];
  logic ren_alloc_new_valid [0:CORE_ALLOC_N-1];
  logic ren_alloc_is_fp [0:CORE_ALLOC_N-1];
  logic [CORE_IGEN_W-1:0] ren_new_gen [0:CORE_ALLOC_N-1];
  logic [4:0] ren_rs_addr [0:3*CORE_ALLOC_N-1];
  logic ren_rs_is_fp [0:3*CORE_ALLOC_N-1];
  logic ren_rs_is_x0 [0:3*CORE_ALLOC_N-1];
  logic ren_rs_bypass [0:3*CORE_ALLOC_N-1];
  logic [CORE_TAG_W-1:0] ren_rs_tag [0:3*CORE_ALLOC_N-1];
  logic [CORE_IGEN_W-1:0] ren_rs_gen [0:3*CORE_ALLOC_N-1];
  logic [CORE_PRF_N-1:0] ren_gen_valid;
  logic ren_wb_valid;
  logic [CORE_TAG_W-1:0] ren_wb_tag;
  logic [CORE_IGEN_W-1:0] ren_wb_gen;
  logic ren_wb_accepted, ren_wb_stale, ren_wb_duplicate, ren_wb1_valid;
  logic [CORE_TAG_W-1:0] ren_wb1_tag;
  logic [CORE_IGEN_W-1:0] ren_wb1_gen;
  logic ren_wb1_accepted, ren_wb1_stale, ren_wb1_duplicate;
  logic [CORE_EWB_N-1:0] ren_wbx_valid;
  logic [CORE_EWB_N*CORE_TAG_W-1:0] ren_wbx_tag;
  logic [CORE_EWB_N*CORE_IGEN_W-1:0] ren_wbx_gen;
  logic [CORE_EWB_N-1:0] ren_wbx_accepted, ren_wbx_stale, ren_wbx_duplicate;
  logic ren_commit_valid [0:CORE_RET_N-1];
  logic [4:0] ren_commit_rd [0:CORE_RET_N-1];
  logic [CORE_TAG_W-1:0] ren_commit_tag [0:CORE_RET_N-1];
  logic [CORE_IGEN_W-1:0] ren_commit_gen [0:CORE_RET_N-1];
  logic ren_commit_is_fp [0:CORE_RET_N-1];
  logic ren_squash_underflow, ren_journal_overflow, ren_squash_not_committed, ren_ckpt_committed;
  logic ren_ckpt_valid, ren_squash, ren_squash_accepted, ren_flush_restore;
  logic fetch_redir_valid, dbuf_purge;
  logic [CORE_TAG_W:0] ren_free_count;
  logic [CORE_OCC_W-1:0] ren_journal_free_count;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_TAG_W-1:0]  ren_dst2_tag [0:CORE_ALLOC_N-1];
  logic [CORE_IGEN_W-1:0] ren_dst2_gen [0:CORE_ALLOC_N-1];
  logic [CORE_ROB_N-1:0]  rob_dst2_v_q;
  logic [4:0]             rob_dst2_rd_q  [0:CORE_ROB_N-1];
  logic [CORE_TAG_W-1:0]  rob_dst2_tag_q [0:CORE_ROB_N-1];
  logic [CORE_IGEN_W-1:0] rob_dst2_gen_q [0:CORE_ROB_N-1];
  /* verilator lint_on UNUSEDSIGNAL */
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
  logic desc_reg_we [0:CORE_RET_N-1];
  logic retire_clr_valid [0:CORE_RET_N-1];
  logic [CORE_IDX_W-1:0] retire_clr_index [0:CORE_RET_N-1];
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
  logic rob_cmp_valid;
  logic [CORE_IDX_W-1:0] rob_cmp_index;
  logic [CORE_RGEN_W-1:0] rob_cmp_gen;
  logic [CORE_UOP_W-1:0] rob_cmp_uop;
  logic rob_cmp_exc, rob_cmp_accepted, rob_cmp_duplicate, rob_cmp_stale;
  logic rob_cmp_bad_uop, rob_cmp1_valid;
  logic [CORE_IDX_W-1:0] rob_cmp1_index;
  logic [CORE_RGEN_W-1:0] rob_cmp1_gen;
  logic [CORE_UOP_W-1:0] rob_cmp1_uop;
  logic rob_cmp1_exc, rob_cmp1_accepted, rob_cmp1_duplicate, rob_cmp1_stale;
  logic rob_cmp1_bad_uop;
  logic [CORE_EWB_N-1:0] rob_cmpx_valid;
  logic [CORE_EWB_N*CORE_IDX_W-1:0] rob_cmpx_index;
  logic [CORE_EWB_N*CORE_RGEN_W-1:0] rob_cmpx_gen;
  logic [CORE_EWB_N*CORE_UOP_W-1:0] rob_cmpx_uop;
  logic [CORE_EWB_N-1:0] rob_cmpx_exc, rob_cmpx_accepted, rob_cmpx_duplicate;
  logic [CORE_EWB_N-1:0] rob_cmpx_stale, rob_cmpx_bad_uop;
  logic [CORE_ROB_EXTRA_CMP-1:0] rob_cmpx_all_valid, rob_cmpx_all_exc;
  logic [CORE_ROB_EXTRA_CMP*CORE_IDX_W-1:0] rob_cmpx_all_index;
  logic [CORE_ROB_EXTRA_CMP*CORE_RGEN_W-1:0] rob_cmpx_all_gen;
  logic [CORE_ROB_EXTRA_CMP*CORE_UOP_W-1:0] rob_cmpx_all_uop;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_ROB_EXTRA_CMP-1:0]             rob_cmpx_all_accepted, rob_cmpx_all_duplicate;
  logic [CORE_ROB_EXTRA_CMP-1:0]             rob_cmpx_all_stale, rob_cmpx_all_bad_uop;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CORE_ALLOC_N-1:0] dbuf_zero_elim_c, dbuf_mv_elim_c;
  mosaic_pkg::decode_ctl_t           dbuf_ctl_disp [0:CORE_ALLOC_N-1];
  logic [CORE_TAG_W-1:0]             ren_new_tag_disp [0:CORE_ALLOC_N-1];
  logic [CORE_TAG_W-1:0]             rob_alloc_tag_eff [0:CORE_ALLOC_N-1];
  logic [CORE_TAG_W-1:0]             desc_wr_tag_eff [0:CORE_ALLOC_N-1];
  logic [CORE_PGEN_W-1:0]            desc_wr_gen_eff [0:CORE_ALLOC_N-1];
  logic                              desc_wr_reg_we_eff [0:CORE_ALLOC_N-1];
  logic [CORE_ROB_N-1:0] rob_zero_elim_q, rob_mv_elim_q;
  logic [CORE_CLUSTERS-1:0] c_ins_is_elim_c, c_ins1_is_elim_c;
  logic [CORE_ELIM_CMP-1:0] elim_cmp_v_q;
  logic [CORE_IDX_W-1:0]             elim_cmp_idx_q [0:CORE_ELIM_CMP-1];
  logic [CORE_RGEN_W-1:0]            elim_cmp_gen_q [0:CORE_ELIM_CMP-1];
  logic [CORE_UOP_W-1:0]             elim_cmp_uop_q [0:CORE_ELIM_CMP-1];
  logic [CORE_REN_ALLOC_N-1:0] ren2_alloc_zero_idiom, ren2_alloc_mv_en;
  logic [CORE_REN_ALLOC_N*5-1:0] ren2_alloc_mv_src;
  logic rob_retire_ack [0:CORE_RET_N-1];
  logic rob_head_valid [0:CORE_RET_N-1];
  logic rob_head_ready [0:CORE_RET_N-1];
  logic rob_head_complete [0:CORE_RET_N-1];
  logic rob_head_exc [0:CORE_RET_N-1];
  logic [CORE_IDX_W-1:0] rob_head_index [0:CORE_RET_N-1];
  logic [CORE_RGEN_W-1:0] rob_head_gen [0:CORE_RET_N-1];
  logic [CORE_TAG_W-1:0] rob_head_tag [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0] rob_head_pc [0:CORE_RET_N-1];
  logic [CORE_OCC_W-1:0] rob_occupied, rob_free_rob;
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
  /* verilator lint_off UNUSEDSIGNAL */
  logic                      c_ins1_valid [0:CORE_CLUSTERS-1];
  logic                      c_ins1_ready [0:CORE_CLUSTERS-1];
  logic [CORE_UOP_ID_W-1:0]  c_ins1_uop [0:CORE_CLUSTERS-1];
  mosaic_uop_pkg::uop_meta_t c_ins1_meta [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_ins1_imm [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]     c_ins1_s1_tag [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]     c_ins1_s2_tag [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]     c_ins1_s3_tag [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]     c_ins1_dst_tag [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]    c_ins1_s1_gen [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]    c_ins1_s2_gen [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]    c_ins1_s3_gen [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]    c_ins1_dst_gen [0:CORE_CLUSTERS-1];
  logic                      c_ins1_s1_rdy [0:CORE_CLUSTERS-1];
  logic                      c_ins1_s2_rdy [0:CORE_CLUSTERS-1];
  logic                      c_ins1_s3_rdy [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_ins1_s1_val [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_ins1_s2_val [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_ins1_s3_val [0:CORE_CLUSTERS-1];
  /* verilator lint_on UNUSEDSIGNAL */
  mosaic_uop_pkg::wb_event_t c_wb_ev [0:CORE_CLUSTERS-1];
  logic                      c_wb_valid [0:CORE_CLUSTERS-1];
  logic                      c_wb_ready [0:CORE_CLUSTERS-1];
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_uop_pkg::wb_event_t c_wb1_ev [0:CORE_CLUSTERS-1];
  logic                      c_wb1_valid [0:CORE_CLUSTERS-1];
  mosaic_uop_pkg::wb_event_t c_fus_wb_ev [0:CORE_CLUSTERS-1];
  logic                      c_fus_wb_valid [0:CORE_CLUSTERS-1];
  logic                      c_fus_wb_ready [0:CORE_CLUSTERS-1];
  mosaic_uop_pkg::wb_event_t c_fus_wb1_ev [0:CORE_CLUSTERS-1];
  logic                      c_fus_wb1_valid [0:CORE_CLUSTERS-1];
  logic                      c_fus_wb1_ready [0:CORE_CLUSTERS-1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic                      c_wb1_ready [0:CORE_CLUSTERS-1];
  logic [CORE_ALU_PER_CLU-1:0]            c_aux6_wb_valid    [0:CORE_CLUSTERS-1];
  logic [CORE_ALU_PER_CLU*CORE_IDX_W-1:0] c_aux6_wb_rob_idx  [0:CORE_CLUSTERS-1];
  logic [CORE_ALU_PER_CLU*6-1:0]          c_aux6_wb_flags    [0:CORE_CLUSTERS-1];
  logic [CORE_ALU_PER_CLU-1:0]            c_aux6_grant_valid [0:CORE_CLUSTERS-1];
  logic [CORE_ALU_PER_CLU-1:0]            c_aux6_rd_en       [0:CORE_CLUSTERS-1];
  logic [CORE_ALU_PER_CLU-1:0]            c_aux6_rd_ready    [0:CORE_CLUSTERS-1];
  logic [CORE_ALU_PER_CLU*6-1:0]          c_aux6_rd_val      [0:CORE_CLUSTERS-1];
  logic                                   c_ins_aux6_use     [0:CORE_CLUSTERS-1];
  logic [5:0]                             c_ins_aux6_tag     [0:CORE_CLUSTERS-1];
  logic                                   c_ins1_aux6_use    [0:CORE_CLUSTERS-1];
  logic [5:0]                             c_ins1_aux6_tag    [0:CORE_CLUSTERS-1];
  logic [63:0] aux6_iq_rdy_mask_c;
  localparam bit CORE_DUAL_FLAGS_EN = CORE_W4_CHIMERA && ENABLE_AUX6_RENAME &&
                                      (CORE_ALLOC_N <= 4) && (CORE_NUM_THREADS == 1) &&
                                      ((CORE_CLUSTERS * CORE_ALU_PER_CLU) <= 4);
  /* verilator lint_off UNUSEDSIGNAL */
  logic                                   c_ins_cf_use       [0:CORE_CLUSTERS-1];
  logic [5:0]                             c_ins_cf_tag       [0:CORE_CLUSTERS-1];
  logic                                   c_ins_cf_rdy       [0:CORE_CLUSTERS-1];
  logic                                   c_ins_cf_val       [0:CORE_CLUSTERS-1];
  logic                                   c_ins_spazo_use    [0:CORE_CLUSTERS-1];
  logic [5:0]                             c_ins_spazo_tag    [0:CORE_CLUSTERS-1];
  logic                                   c_ins_spazo_rdy    [0:CORE_CLUSTERS-1];
  logic [4:0]                             c_ins_spazo_val    [0:CORE_CLUSTERS-1];
  logic                                   c_ins1_cf_use      [0:CORE_CLUSTERS-1];
  logic [5:0]                             c_ins1_cf_tag      [0:CORE_CLUSTERS-1];
  logic                                   c_ins1_cf_rdy      [0:CORE_CLUSTERS-1];
  logic                                   c_ins1_cf_val      [0:CORE_CLUSTERS-1];
  logic                                   c_ins1_spazo_use   [0:CORE_CLUSTERS-1];
  logic [5:0]                             c_ins1_spazo_tag   [0:CORE_CLUSTERS-1];
  logic                                   c_ins1_spazo_rdy   [0:CORE_CLUSTERS-1];
  logic [4:0]                             c_ins1_spazo_val   [0:CORE_CLUSTERS-1];
  logic [3:0]                             df_wb_cf_valid_c;
  logic [23:0]                            df_wb_cf_tag_c;
  logic [3:0]                             df_wb_cf_val_c;
  logic [3:0]                             df_wb_spazo_valid_c;
  logic [23:0]                            df_wb_spazo_tag_c;
  logic [19:0]                            df_wb_spazo_val_c;
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_uop_pkg::wb_event_t md_wb2_ev, md1_wb2_ev, md_wb2_mux_ev;
  logic                      md_wb2_valid, md_wb2_ready;
  logic                      md1_wb2_valid, md1_wb2_ready;
  logic                      md_wb2_mux_valid;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                      c_redir_valid [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_redir_pc [0:CORE_CLUSTERS-1];
  logic [CORE_IDX_W-1:0]     c_redir_idx [0:CORE_CLUSTERS-1];
  logic [CORE_RGEN_W-1:0]    c_redir_gen [0:CORE_CLUSTERS-1];
  logic                      c_redir_taken [0:CORE_CLUSTERS-1];
  logic [CORE_CLUSTERS-1:0] redir_ack_vec;
  logic                      c_flush_busy [0:CORE_CLUSTERS-1];
  logic                      c_md_req_valid [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_md_req_a [0:CORE_CLUSTERS-1];
  logic [CORE_XLEN-1:0]      c_md_req_b [0:CORE_CLUSTERS-1];
  logic [CORE_IDX_W-1:0]     c_md_req_rob_index [0:CORE_CLUSTERS-1];
  logic [CORE_RGEN_W-1:0]    c_md_req_rob_gen [0:CORE_CLUSTERS-1];
  logic [CORE_UOP_W-1:0]     c_md_req_uop_index [0:CORE_CLUSTERS-1];
  logic [CORE_TAG_W-1:0]     c_md_req_dst_tag [0:CORE_CLUSTERS-1];
  logic [CORE_IGEN_W-1:0]    c_md_req_dst_gen [0:CORE_CLUSTERS-1];
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */
  logic [31:0]               c_wu2_matched [0:CORE_CLUSTERS-1];
  logic [31:0]               c_bp_captured [0:CORE_CLUSTERS-1];
  logic [31:0]               c_bp_unauth [0:CORE_CLUSTERS-1];
  logic [31:0]               c_bp_flush [0:CORE_CLUSTERS-1];
  logic [31:0]               c_count [0:CORE_CLUSTERS-1];
  logic [31:0]               c_count_disp [0:CORE_CLUSTERS-1];
  logic fab_dyn_use;
`ifdef MOSAIC_FAB_MUTANT_NO_DELTA
  assign fab_dyn_use = 1'b0;
`else
  assign fab_dyn_use = fab_dyn_i;
`endif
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
  logic [CORE_TGT_W-1:0]     alloc_unused_target_cluster [0:CORE_ALLOC_N-1];
  logic [CORE_BANK_W-1:0]    fab_alloc_bank [0:CORE_ALLOC_N-1];
  assign o_fab_alloc_bank = fab_alloc_bank[0];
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
  logic [31:0]               c_ins_total [0:CORE_CLUSTERS-1];
  logic [31:0]               c_grant_total [0:CORE_CLUSTERS-1];
  logic [31:0]               c_kill_total [0:CORE_CLUSTERS-1];
  logic ic_miss_p, dc_hit_p, dc_miss_p, dc_refill_p;
  logic dc_wb_p;
  logic [31:0] dc_cpu_txn;
  logic [4:0] cnt_hpm_i;
  logic wu_valid;
  logic [CORE_TAG_W-1:0] wu_tag;
  logic [CORE_IGEN_W-1:0] wu_gen;
  logic [CORE_XLEN-1:0] wu_val;
  logic wu1_valid;
  logic [CORE_TAG_W-1:0] wu1_tag;
  logic [CORE_IGEN_W-1:0] wu1_gen;
  logic [CORE_XLEN-1:0] wu1_val;
  logic o_wb_pub1_valid;
  logic [CORE_IDX_W-1:0] o_wb_pub1_index;
  logic [CORE_RGEN_W-1:0] o_wb_pub1_gen;
  logic [CORE_XLEN-1:0] o_wb_pub1_value;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_EWB_N-1:0]             wux_valid;
  logic [CORE_EWB_N*CORE_TAG_W-1:0]  wux_tag;
  logic [CORE_EWB_N*CORE_IGEN_W-1:0] wux_gen;
  logic [CORE_EWB_N*CORE_XLEN-1:0]   wux_val;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CORE_EWB_N-1:0] o_wb_pubx_valid;
  logic [CORE_EWB_N*CORE_IDX_W-1:0] o_wb_pubx_index;
  logic [CORE_EWB_N*CORE_RGEN_W-1:0] o_wb_pubx_gen;
  logic [CORE_EWB_N*CORE_XLEN-1:0] o_wb_pubx_value;
  logic [CORE_EWU_N-1:0] core_wux_valid;
  logic [CORE_EWU_N*CORE_TAG_W-1:0] core_wux_tag;
  logic [CORE_EWU_N*CORE_IGEN_W-1:0] core_wux_gen;
  logic [CORE_EWU_N*CORE_XLEN-1:0] core_wux_val;
  logic [CORE_BANKS-1:0] prf_wr_en, prf_wr_gen_valid;
  logic [CORE_BANKS*CORE_TAG_W-1:0] prf_wr_tag;
  logic [CORE_BANKS*CORE_PGEN_W-1:0] prf_wr_gen;
  logic [CORE_BANKS*CORE_XLEN-1:0] prf_wr_data;
  logic [CORE_BANKS-1:0] prf_rd_valid;
  logic [CORE_BANKS*CORE_TAG_W-1:0] prf_rd_tag;
  logic [CORE_BANKS*CORE_PGEN_W-1:0] prf_rd_gen;
  logic [CORE_BANKS-1:0] prf_rsp_valid, prf_rsp_bad, prf_rsp_never;
  logic [CORE_BANKS*CORE_XLEN-1:0] prf_rsp_data;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_BANKS-1:0]          prf_rd2_valid;
  logic [CORE_BANKS*CORE_TAG_W-1:0]  prf_rd2_tag;
  logic [CORE_BANKS*CORE_PGEN_W-1:0] prf_rd2_gen;
  logic [CORE_BANKS-1:0]          prf_rsp2_valid, prf_rsp2_bad, prf_rsp2_never;
  logic [CORE_BANKS*CORE_XLEN-1:0] prf_rsp2_data;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [31:0] wb_wr_ctr, wb_wake_ctr, wb_stale_ctr;
  logic [31:0] wb_dup_ctr, wb_collision_ctr, wb_drop_ctr;
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */
  mosaic_uop_pkg::wb_event_t fp_wb_ev;
  logic fp_wb_valid, fp_wb_ready;
  logic [4:0] fp_wb_fflags;
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_uop_pkg::wb_event_t port2_ev, port2b_ev;
  logic                      port2_valid, port2_ready;
  logic                      port2b_valid, port2b_ready;
  mosaic_uop_pkg::wb_event_t fp1_wb_ev;
  logic                      fp1_wb_valid, fp1_wb_ready;
  logic [4:0]                fp1_wb_fflags;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [4:0]                fp_flag_mem [0:CORE_ROB_N-1];
  logic [CORE_RGEN_W-1:0]    rob_slot_gen_q [0:CORE_ROB_N-1];
  logic [CORE_ROB_N-1:0] fp_flag_v_mem;
  logic                      fp_state_wr_mem [0:CORE_ROB_N-1];
  logic                      fp_state_dep_mem [0:CORE_ROB_N-1];
  logic                      rob_cfi_ind_jalr_mem [0:CORE_ROB_N-1];
  logic                      rob_cfi_is_lpad_mem  [0:CORE_ROB_N-1];
  logic [19:0]               rob_cfi_lpad_imm_mem [0:CORE_ROB_N-1];
  logic                      rob_is_fetch_fault_mem [0:CORE_ROB_N-1];
  logic [CORE_RET_N-1:0] fp_merge_valid;
  logic [4:0] fp_fflags_or;
  logic fp_fs_dirty, fp_ret_wr_any_c;
  logic [1:0]                fp_load_box_mem [0:CORE_ROB_N-1];
  logic                      fp_dst_mem [0:CORE_ROB_N-1];
  logic h_guest_mem [0:CORE_ROB_N-1], h_exec_mem [0:CORE_ROB_N-1];
  logic disp_mem_is_fp, disp_mem2_is_fp, disp_mem3_is_fp;
  logic ret_req [0:CORE_RET_N-1];
  logic ret_commit_valid [0:CORE_RET_N-1];
  logic ret_commit_is_fp [0:CORE_RET_N-1];
  logic [CORE_RD_W-1:0] ret_commit_rd [0:CORE_RET_N-1];
  logic [CORE_TAG_W-1:0] ret_commit_tag [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0] retire_pay_value [0:CORE_RET_N-1];
  logic [CORE_RET_ID_W-1:0] retire_rob_id [0:CORE_RET_N-1];
  logic retire_pay_is_fp [0:CORE_RET_N-1];
  logic [$clog2(CORE_RET_N+1)-1:0] retire_count;
  logic [31:0] disp_alloc_ctr, disp_ins_ctr;
  logic [31:0] disp_alloc_lane_ctr [0:CORE_ALLOC_N-1];
  logic [31:0] disp_group_ctr [0:CORE_ALLOC_N];
  logic [31:0] disp_insert_group_ctr, disp_occ_sum, disp_group_offer_ctr;
  logic [31:0] disp_prefix_eligible_ctr;
  logic disp_mem_valid, disp_mem_ready, disp_mem_is_store, disp_mem_data_valid;
  logic [CORE_TAG_W-1:0] disp_mem_data_tag;
  logic [CORE_IGEN_W-1:0] disp_mem_data_gen;
  logic disp_store_faults;
  logic [CORE_XLEN-1:0] disp_mem_imm, disp_mem_imm_raw, disp_mem_data;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_XLEN-1:0]       disp_mem_agu_rs1, disp_mem_agu_rs2;
  logic [1:0]                 disp_mem_agu_scale;
  logic [CORE_XLEN-1:0]       disp_mem2_agu_rs1, disp_mem2_agu_rs2;
  logic [1:0]                 disp_mem2_agu_scale;
  logic [CORE_XLEN-1:0]       disp_mem3_agu_rs1, disp_mem3_agu_rs2;
  logic [1:0]                 disp_mem3_agu_scale;
  logic                       disp_mem_agu_oob_c, disp_mem2_agu_oob_c, disp_mem3_agu_oob_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [2:0] disp_mem_size;
  logic disp_mem_signed;
  logic [CORE_XLEN-1:0] disp_mem_base_pm, disp_mem_imm_pm;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0]                 vec_pmm_i;
  logic                       vec_pmm_priv_c;
  logic                          pmm_virt_c;
  logic [1:0]                 eff_pmm_sel_c;
  logic                       eff_pmm_priv_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic disp_mem_is_amo;
  mosaic_pkg::amo_op_e disp_mem_amo_op;
  logic disp_mem_amo_aq, disp_mem_amo_rl, disp_mem_is_lr, disp_mem_is_sc;
  logic [CORE_UOP_ID_W-1:0] disp_mem_id;
  logic [CORE_MEM_ID_W-1:0] disp_mem_full_id;
  logic [CORE_TAG_W-1:0] disp_mem_dst_tag;
  logic [CORE_IGEN_W-1:0] disp_mem_dst_gen;
  logic disp_mem_dst_x0;
  logic [CORE_XLEN-1:0] disp_mem_st_wb_val;
  logic disp_mem_br_valid, disp_mem_br_taken;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                       disp_mem_aux_wb_valid;
  logic [CORE_TAG_W-1:0]      disp_mem_aux_wb_tag;
  logic [CORE_IGEN_W-1:0]     disp_mem_aux_wb_gen;
  logic [CORE_XLEN-1:0]       disp_mem_aux_wb_val;
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDSIGNAL */
  logic                       disp_mem2_valid, disp_mem2_ready, disp_mem2_is_store;
  logic                       disp_mem2_data_valid;
  logic [CORE_TAG_W-1:0]      disp_mem2_data_tag;
  logic [CORE_IGEN_W-1:0]     disp_mem2_data_gen;
  logic                       disp_store2_faults;
  logic [CORE_XLEN-1:0]       disp_mem2_base, disp_mem2_imm, disp_mem2_imm_raw, disp_mem2_data;
  logic [2:0]                 disp_mem2_size;
  logic                       disp_mem2_signed;
  logic [CORE_XLEN-1:0]       disp_mem2_base_pm, disp_mem2_imm_pm;
  logic [CORE_UOP_ID_W-1:0]   disp_mem2_id;
  logic [CORE_MEM_ID_W-1:0]   disp_mem2_full_id;
  logic [CORE_TAG_W-1:0]      disp_mem2_dst_tag;
  logic [CORE_IGEN_W-1:0]     disp_mem2_dst_gen;
  logic                       disp_mem2_dst_x0;
  logic [CORE_XLEN-1:0]       disp_mem2_st_wb_val;
  logic                       disp_mem2_br_valid, disp_mem2_br_taken;
  logic                       disp_mem3_valid, disp_mem3_ready, disp_mem3_is_store;
  logic                       disp_mem3_data_valid;
  logic [CORE_TAG_W-1:0]      disp_mem3_data_tag;
  logic [CORE_IGEN_W-1:0]     disp_mem3_data_gen;
  logic                       disp_store3_faults;
  logic [CORE_XLEN-1:0]       disp_mem3_base, disp_mem3_imm, disp_mem3_imm_raw, disp_mem3_data;
  logic [2:0]                 disp_mem3_size;
  logic                       disp_mem3_signed;
  logic [CORE_XLEN-1:0]       disp_mem3_base_pm, disp_mem3_imm_pm;
  logic [CORE_UOP_ID_W-1:0]   disp_mem3_id;
  logic [CORE_MEM_ID_W-1:0]   disp_mem3_full_id;
  logic [CORE_TAG_W-1:0]      disp_mem3_dst_tag;
  logic [CORE_IGEN_W-1:0]     disp_mem3_dst_gen;
  logic                       disp_mem3_dst_x0;
  logic [CORE_XLEN-1:0]       disp_mem3_st_wb_val;
  logic                       disp_mem3_br_valid, disp_mem3_br_taken;
  logic                       lq_alloc2_valid, lq_alloc2_ready;
  logic                       lq_req2_valid, lq_req2_ready;
  mosaic_uop_pkg::lsu_req_t   lq_req2;
  logic                       lq_rsp2_valid, lq_rsp2_ready;
  logic                       lq_result2_valid, lq_result2_ready;
  mosaic_uop_pkg::uop_id_t    lq_result2_id;
  logic [CORE_TAG_W-1:0]      lq_result2_dst_tag;
  logic [CORE_IGEN_W-1:0]     lq_result2_dst_gen;
  logic                       lq_result2_dst_x0;
  logic [CORE_XLEN-1:0]       lq_result2_data, lq_result2_cause, lq_result2_tval;
  logic                       lq_result2_fault;
  /* verilator lint_on UNUSEDSIGNAL */
  logic lq_alloc_valid, lq_alloc_ready, lq_req_valid, lq_req_ready;
  mosaic_uop_pkg::lsu_req_t lq_req;
  logic lq_rsp_valid, lq_rsp_ready, lq_result_valid, lq_result_ready;
  mosaic_uop_pkg::uop_id_t lq_result_id;
  logic [CORE_TAG_W-1:0] lq_result_dst_tag;
  logic [CORE_IGEN_W-1:0] lq_result_dst_gen;
  logic lq_result_dst_x0;
  logic [CORE_XLEN-1:0] lq_result_data, lq_result_cause, lq_result_tval;
  logic lq_result_fault, lq_flush, lq_query_valid, lq_query_blocked;
  logic [CORE_XLEN-1:0] lq_query_addr, lq_query_data;
  logic [2:0] lq_query_size;
  logic [31:0] lq_alloc_ctr, lq_issue_ctr, lq_done_ctr;
  logic [31:0] lq_blocked_ctr, lq_fwd_byte_ctr, lq_mem_byte_ctr;
  logic [31:0] lq_fault_ctr, lq_mismatch_ctr;
  logic [CORE_LQ_CNT_W-1:0] lq_count;
  logic sq_alloc_valid, sq_alloc_ready, sq_alloc2_valid, sq_alloc2_ready;
  logic sq_commit_valid [0:CORE_RET_N-1];
  mosaic_uop_pkg::uop_id_t sq_commit_id [0:CORE_RET_N-1];
  logic sq_drain_valid, sq_drain_ready;
  mosaic_uop_pkg::lsu_req_t sq_drain_req;
  logic sq_rsp_valid, sq_rsp_ready, sq_squash_valid, sq_squash_all;
  logic [CORE_IDX_W-1:0] sq_squash_from, sq_squash_tail;
  logic [CORE_RGEN_W-1:0] sq_squash_gen;
  logic [CORE_SQ_CNT_W-1:0] sq_count, sq_auth_cnt;
  logic [CORE_SQ_N*CORE_SQ_ENTRY_W-1:0] sq_entry_pay;
  logic [CORE_XLEN-1:0] sq_pay0_addr, sq_pay1_addr;
  logic [CORE_SIZE_W-1:0] sq_pay0_size, sq_pay1_size;
  logic sq_pay0_ready, xlate_active_c, fetch_xlate_active_c, h_load_c;
  logic h_store_c, h_context_paged_c, lq_exec_q;
  logic [1:0] store_env_verdict_c;
  logic ptw_xl_req_valid, ptw_xl_req_ready;
  logic [63:0] ptw_xl_va;
  logic [1:0] ptw_xl_kind, ptw_xl_priv;
  logic [3:0] ptw_xl_mode;
  logic [43:0] ptw_xl_ppn;
  logic ptw_xl_v;
  logic [3:0] ptw_xl_vs_mode, ptw_xl_hg_mode;
  logic [43:0] ptw_xl_vs_ppn, ptw_xl_hg_ppn;
  logic ptw_xl_vs_sum, ptw_xl_vs_mxr, ptw_xl_sum, ptw_xl_mxr;
  logic ptw_xl_cancel, ptw_xl_rsp_valid, ptw_xl_rsp_ready;
  logic [63:0] ptw_xl_pa;
  logic ptw_xl_fault;
  logic [3:0] ptw_xl_cause;
  logic ptw_xl_guest;
  logic [63:0] ptw_xl_htval, ptw_xl_htinst;
  logic [1:0] ptw_xl_pbmt;
  logic ptw_busy_q;
  logic [1:0] ptw_owner_q;
  logic ptw_mem_req_valid, ptw_mem_req_ready, ptw_mem_we;
  logic [63:0] ptw_mem_addr, ptw_mem_wdata;
  logic [7:0] ptw_mem_wstrb;
  logic ptw_mem_rsp_valid, ptw_mem_rsp_ready, ptw_mem_fault;
  logic [63:0] ptw_mem_rdata;
  logic ptw_is_cas_c, iptw_is_cas_c;
  logic [1:0]  ptw_cas_lock_q;      // 2'd0=NONE, 2'd1=PTW, 2'd2=IPTW
  logic ptw_cas_abort_rsp_q, iptw_cas_abort_rsp_q, ep_mem_req_valid, ep_mem_req_ready;
  mosaic_uop_pkg::mem_req_t ep_mem_req;
  mosaic_uop_pkg::mem_rsp_t ep_mem_rsp;
  logic [2:0] mem_owner_q, lq_stg_state_q;
  mosaic_uop_pkg::lsu_req_t lq_tx_req, lq_hold_q;
  logic [63:0] lq_hold_tval_q, lq_hold_pa_hi_q;
  logic pmp_gnt_lq_hi_c, ser_out_pa_hi_v_c;
  logic [60:0] ser_out_pa_hi_dw_c;
  logic [1:0] lq_tx_pbmt_c, lq_priv_q;
  logic lq_v_q;
  logic [3:0] lq_vs_mode_q;
  logic lq_xl_htval_valid_q;
  logic [63:0] lq_xl_htval_q, lq_xl_htinst_q;
  logic [CORE_IDX_W-1:0] lq_xl_htval_idx_q;
  logic [CORE_RGEN_W-1:0] lq_xl_htval_gen_q;
  logic [4:0] st_cause0_c;
  logic st_lane0_blocks_c, sv_fast_fwd0_ok_c, sv_fast_fwd1_ok_c;
  logic [43:0] udtlb_ld1_ppn_c;
  logic [3:0] udtlb_ld0_pmp_c, udtlb_st0_pmp_c;
  logic lq_udtlb_hit_c, lq_udtlb_ld1_ok_c, st_udtlb_hit_c;
  logic [63:0] lq_req2_va_c;
  logic st_r0_fault_q;
  logic [4:0] st_r0_cause_q;
  logic [63:0] st_r0_htval_q, st_r0_htinst_q;
  logic [CORE_ROB_N-1:0] rob_st_aq_q, rob_st_rl_q;
  logic lq_st_aq_block_c, lq2_st_aq_block_c;
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] sq_drain_pa_c, sq_inflight_pa_q;
  logic sq_inflight_cmo_q, sq_inflight_cross_q;
  logic [2:0] sq_inflight_size_q;
  logic [63:0] st_fifo_pa [0:CORE_SQ_N-1];
  logic [CORE_SQ_N-1:0] st_fifo_pa_hi_v_q;
  logic sq_drain_pa_hi_v_c;
  logic [2:0]  st_fifo_size [0:CORE_SQ_N-1];
  logic [1:0]  st_fifo_pbmt [0:CORE_SQ_N-1];
  logic [CORE_SQ_CNT_W-1:0] st_fifo_cnt_q;
  logic [ST_FIFO_PTR_W-1:0] st_fifo_head_q;
  logic sq_drain_sel_c, store0_xl_fault_c, store0_xl_fault_now;
  logic [63:0] ep_tval_c, ser_hold_tval_q;
  logic ptw_take_c;
  logic [1:0] ep_pbmt_c;
  logic [26:0] loc_vpn_c;
  logic loc_inv_store_valid_c;
  logic [63:0] loc_inv_store_pa_c;
  logic loc_fence_valid_c;
  logic [1:0] loc_fence_kind_c;
  logic [26:0] loc_fence_vpn_c;
  logic [63:0] loc_txn_pc;
  logic [2:0] sq_alloc_size;
  logic [31:0] sq_alloc_ctr, sq_commit_ctr, sq_commit_stale_ctr;
  logic [31:0] sq_drain_ctr, sq_squash_ctr, sq_spared_ctr;
  logic [31:0] sq_fault_ctr;
  mosaic_uop_pkg::lsu_rsp_t ep_rsp;
  localparam bit          CORE_WCB_ACT_EN     = W27_CORE_WCB_EN && CORE_L1D_NB_EN &&
                                                (CORE_CACHE_LINE_BYTES == 64);
  /* verilator lint_off UNUSEDSIGNAL */
  logic                          wcb_empty_c;
  logic [CORE_WCB_N-1:0]      wcb_line_valid_c;
  logic [CORE_WCB_N*CORE_WCB_TAG_W-1:0] wcb_line_tag_flat_c;
  logic                       wcb_ack_valid_q;
  mosaic_uop_pkg::lsu_rsp_t   wcb_ack_rsp_c;
  logic [63:0]                   wcb_drain_beat_pa_c;
  logic                          wcb_dc_beat_fire_c;
  logic                       dc_cpu_rsp_is_wcb_c, dc_cpu_rsp2_is_wcb_c;
  logic                       wcb_dc_inflight_q;
  logic [63:0]                wcb_dc_inflight_pa_q;
  logic                       wcb_ld0_block_c, wcb_ld1_block_c;
  logic                          wcb_fwd1_fire_c;
  logic                       wcb_fwd0_valid_q, wcb_fwd1_valid_q;
  logic                          wcb_ext_snoop_hit_c;
  logic                       wcb_st_strict_wait_c, wcb_busy_c;
  logic                       dc_snoop_busy_w, dc_snoop_valid_eff_c, dc_snoop_all_eff_c;
  logic [63:0]                dc_snoop_pa_eff_c;
  logic                       sq_inflight_eff_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [6:0] dmem_ep_inflight_q;
  logic nb_ld_any_valid_c, nb_ld0_accept_c, nb_ld1_accept_c;
  logic [CORE_DC_ID_W-1:0] dc_cpu_rsp_id;
  logic dc_cpu_req2_valid;
  mosaic_uop_pkg::mem_req_t dc_cpu_req2;
  logic [CORE_DC_ID_W-1:0] dc_cpu_req2_id_c;
  logic dc_cpu_req2_hit_only_c, dc_cpu_rsp2_valid, dc_cpu_rsp2_ready;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                       l8_prev_req_valid_w, l8_prev_req_ready_c, l8_prev_req_spec_w;
  logic [63:0]                l8_prev_req_pa_w;
  logic                       l8_dc_rsp_valid_c, l8_dc_rsp_line_valid_c;
  logic                       l8_inflight_busy_w, l8_inflight_fill_ok_w, l8_inflight_spec_w;
  logic [CORE_ALLOC_N-1:0]    cvm_dbuf_is_linmem_w;
  logic [CORE_ALLOC_N-1:0]    cvm_dbuf_from_bridge_w;
  logic                       cvm_active_lm_guard_w;
  localparam bit CORE_LINMEM_IMM_PREFOLDED = ENABLE_CHIMERA_VM_FETCH && LEGACY_PVM_FE_EN && !CHIMERA_V31_FE_EN;
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_DC_ID_W-1:0]    dc_cpu_rsp2_id;
  logic                       dc_cpu_req2_ready;
  mosaic_uop_pkg::mem_rsp_t   dc_cpu_rsp2;
  logic                       dc_cpu_rsp2_line_valid;
  logic [CORE_CACHE_LINE_BYTES*8-1:0] dc_cpu_rsp2_line;
  logic [63:0]                dc_cpu_rsp2_line_pa;
  logic                       dc_st_wr_valid;
  logic [63:0]                dc_st_wr_pa;
  logic                       dc_st_wr_all;
  /* verilator lint_on UNUSEDSIGNAL */
  logic dc_cpu_rsp_is_imc_c, dc_cpu_rsp2_is_imc_c, dc_cpu_rsp_is_vec_c, dc_cpu_rsp2_is_vec_c;
  logic dc_cpu_rsp_is_pf_c, dc_cpu_rsp2_is_pf_c, dc_cpu_rsp_nb_killed_c, dc_cpu_rsp2_nb_killed_c;
  logic dc_cpu_rsp_l0_stale_c, dc_cpu_rsp2_l0_stale_c, vec_dc_inflight_q, l1d_pf_inflight_c;
  logic uc_l0_rsp_consumed_c, uc_l0_rsp2_consumed_c;
  logic [63:0] uc_l0_size_bytes_c, uc_l0_size2_bytes_c;
  logic uc_l0_nat_aligned_c, uc_l0_nat_aligned2_c;
  mosaic_uop_pkg::uop_id_t ep_pipe_txn_id [CORE_LSU_N];
  logic [CORE_LSU_N-1:0] ep_pipe_txn_dev;
  logic [1:0] ep_pipe_txn_kind [CORE_LSU_N];
  logic sq_inflight;
  logic [$clog2(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES+1)-1:0] lq_inflight_count;
  logic res_hit, res_set_valid, res_check_valid, res_consume;
  logic res_own_write_valid;
  logic [63:0] res_set_addr, res_check_addr, res_own_write_addr;
  logic [26:0] ep_mem_vpn;
  logic [CORE_IDX_W-1:0] ep_mem_rob_index;
  logic [3:0] res_own_write_bytes;
  logic [1:0] ser_hold_pbmt_q;
  logic [31:0] lsu_txn_ctr, lsu_misaligned_ctr, lsu_access_fault_ctr;
  logic ep_busy, ser_req_valid;
  mosaic_uop_pkg::lsu_req_t ser_req;
  logic ep_res_valid;
  logic [CORE_XLEN-1:0] ep_res_granule;
  logic [31:0] ep_lr_ctr, ep_sc_ok_ctr, ep_sc_fail_ctr;
  logic [31:0] ep_res_ext_inval_ctr;
  logic ser_take_c;
  logic [CORE_XLEN-1:0] ser_addr_c;
  logic ser_hold_valid_q, ser_dev_out_q;
  mosaic_uop_pkg::lsu_req_t ser_hold_q;
  logic ser_out_dev_c, ser_owner_c, ser_is_amo_c, amo_busy;
  logic [CORE_MEM_ID_W-1:0] amo_atomic_id;
  logic amo_atomic_valid;
  logic [CORE_ARCH_N*CORE_MAP_W-1:0] ren_cmt_map;
  logic [CORE_BANKS-1:0] prf_rd_valid_eff, disp_prf_rsp_valid;
  logic [CORE_BANKS*CORE_TAG_W-1:0] prf_rd_tag_eff;
  logic [CORE_BANKS*CORE_PGEN_W-1:0] prf_rd_gen_eff;
  logic [4:0] ser_hold_cas_rd_q, ser_hold_cas_rs2_q;
  logic [1:0] cas_q_prep_q;
  logic cas_take_c, cas_prf_rd_en_c;
  logic [4:0] cas_rd_c;
  logic [CORE_TAG_W-1:0] cas_cmt_tag_c;
  logic [CORE_IGEN_W-1:0] cas_cmt_gen_c;
  logic [CORE_XLEN-1:0] cas_exp_val_c;
  logic cas_rsp_valid, cas_rsp_ready;
  mosaic_uop_pkg::lsu_rsp_t cas_rsp;
  logic [CORE_XLEN-1:0] cas_rsp_data_hi;
  logic cas_rsp_is_q;
  logic                              dbuf_valid_disp [0:CORE_ALLOC_N-1];
  logic [3:0]                        rob_alloc_num_uops_eff [0:CORE_ALLOC_N-1];
  logic cas_q_any_live_q;
  logic [CORE_IDX_W-1:0] cas_q_hi_rob_idx_q;
  logic [CORE_RGEN_W-1:0] cas_q_hi_rob_gen_q;
  logic [4:0] cas_q_rs2_q;
  logic cas_q_hi_wb_pend_q;
  mosaic_uop_pkg::wb_event_t cas_q_hi_wb_ev;
  logic cas_mem_req_valid, cas_exec_busy, lsu_pool_req_valid_c, lsu_pool_req_ready;
  logic lsu_pool_rsp_valid, lsu_pool_rsp_ready;
  mosaic_uop_pkg::lsu_rsp_t lsu_pool_rsp;
  logic lsu_pool_owner, lsu_pool_busy, lsu_pool_load_busy, lsu_pool_mem_req_valid;
  logic lsu_pool_mem_req_ready;
  mosaic_uop_pkg::mem_req_t lsu_pool_mem_req;
  logic [CORE_LSU_PIPE_W-1:0] lsu_pool_mem_req_id;
  logic lsu_pool_mem_rsp_valid, lsu_pool_mem_rsp_ready;
  logic [1:0] lsu_pool_pbmt_q;
  logic lsu_pool_res_own_wr_valid;
  logic [63:0] lsu_pool_res_own_wr_addr;
  logic [3:0] lsu_pool_res_own_wr_bytes;
  logic csr_ztso_en, ztso_en_c, ztso_ep_ld_blk_c, ztso_mid_macro_ld0_c;
  logic ztso_mid_macro_ld1_c;
  logic [CORE_MEM_ID_W-1:0] rob_head_id;
  logic lsu_wb_valid, lsu_wb_ready;
  mosaic_uop_pkg::wb_event_t lsu_wb_ev, store_wb_ev, store2_wb_ev;
  mosaic_uop_pkg::wb_event_t lq_wb_ev, lq2_wb_ev;
  logic store_cmp_valid, store2_cmp_valid;
  logic desc_is_store [0:CORE_RET_N-1];
  logic desc_wr_is_store [0:CORE_ALLOC_N-1];
  logic [2:0] desc_wr_len [0:CORE_ALLOC_N-1];
  logic [31:0] desc_wr_insn [0:CORE_ALLOC_N-1];
  logic [CORE_IDX_W-1:0] rob_alloc_ptr;
  logic [11:0] csr_addr;
  logic [63:0] csr_rdata;
  logic csr_illegal, csr_wr_illegal, csr_we, csr_trap_valid;
  logic [CORE_XLEN-1:0] csr_trap_target;
  logic csr_mret_valid;
  logic [CORE_XLEN-1:0] csr_mret_target;
  logic csr_mip_we;
  logic [1:0] csr_mip_op;
  logic [63:0] csr_mip_wdata;
  logic [1:0] csr_priv;
  logic [63:0] csr_medeleg, csr_mideleg;
  logic csr_sret_valid, csr_sret_commit;
  logic [CORE_XLEN-1:0] csr_sret_target;
  logic csr_mret_illegal, csr_sret_illegal, csr_wfi_illegal, csr_pmp_sel;
  logic csr_pmp_we;
  logic [63:0] csr_pmp_rdata, csr_pmp_wdata, csr_sstatus;
  logic [63:0] csr_stvec, csr_sepc, csr_scause;
  logic [63:0] csr_stval, csr_sscratch, csr_satp;
  logic csr_v, csr_v_xl, data_v_xl, csr_virtual_insn;
`ifdef MOSAIC_CORE_MUTANT_XL_V_IGNORED
  assign csr_v_xl = 1'b0;
  assign data_v_xl = 1'b0;
`else
  assign csr_v_xl = csr_v;
  assign data_v_xl = csr_v ||
                     ((csr_priv == mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                      o_csr_mstatus[17] && o_csr_mstatus[39] &&
                      o_csr_mstatus[12:11] != mosaic_csr_pkg::MOSAIC_PRIV_M);
`endif
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0]                csr_vsstatus, csr_vsatp, csr_hgatp;
  logic [63:0]                csr_hstatus;
  logic [63:0]                csr_hedeleg, csr_hideleg, csr_hcounteren, csr_vstvec, csr_htval;
  logic [63:0]                csr_hip, csr_hie;
  logic [63:0]                csr_vsepc;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] csr_menvcfg, csr_henvcfg;
  logic [1:0] h_vm_verdict, h_hfence_verdict, h_sret_verdict;
  logic [1:0] h_wfi_verdict, h_fence_verdict, h_pair_verdict;
  logic [1:0] h_satp_verdict, h_cbo_cf_verdict, h_cbo_inval_verdict;
  logic [1:0] h_cbo_zero_verdict;
  logic h_cbo_inval_flush;
  logic [1:0] h_guest_priv, h_guest_pmm;
  logic h_guest_vs_active, h_guest_sum, h_guest_vs_sum, h_guest_mxr;
  logic h_guest_vs_mxr, h_guest_exec_perm, h_pbmte_s, h_pbmte_vs;
  logic [31:0] csr_sret_ctr, csr_trap_s_ctr, csr_priv_illegal_ctr;
  logic [31:0] csr_priv_change_ctr;
  logic pmp_data_matched, pmp_data_locked, pmp_fetch_allow, pmp_fetch_matched;
  logic pmp_fetch_locked;
  logic [63:0] lsu_req_addr_c;
  logic [1:0] eff_priv_c;
  logic ep_pmp_deny_c, fetch_pmp_deny_c;
  logic [31:0] pmp_deny_ctr, pmp_fetch_deny_ctr, pmp_query_ctr;
  logic [31:0] pmp_locked_ctr;
  logic store0_pmp_deny_c, store_pmp_trap_now;
  logic [CORE_XLEN-1:0] store_pmp_trap_addr_c;
  logic [63:0] irq_mip;
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDSIGNAL */
  logic irq_valid;
  logic [63:0] irq_cause;
  logic [7:0] irq_ctr, halt_cycles, spurious_wake_ctr;
  logic wfi_halt, core_can_trap, csr_stimecmp_pending, csr_stip_locked;
  logic csr_lcofi_req;
  logic [11:0] sys_csr_addr_q;
  mosaic_pkg::csr_op_e sys_csr_op_q;
  logic sys_csr_reads_q, sys_csr_writes_q, sys_mret_q, sys_wfi_q;
  logic sys_sret_q, sys_fence_q, sys_fence_i_q, sys_sfence_vma_q;
  logic sys_sfence_has_va_q, sys_sfence_has_asid_q, sys_sinval_vma_q, sys_sfence_w_inval_q;
  logic sys_sfence_inval_ir_q, sys_hfence_vvma_q, sys_hfence_gvma_q;
  logic [CORE_XLEN-1:0]       sys_src2_q;       // SFENCE.VMA ASID / HFENCE VMID / Zicfiss rs2
  logic                       fence_like_q;      // a fence or fence.i is staged
  logic                       fence_pending;     // ... and its rule still binds
  logic mem_path_idle;
  logic [CORE_XLEN-1:0] sys_src1_q;
  logic sys_head, sys_exec, sys_wb_valid, sys_exc;
  logic sys_priv_wr_q, port3_taken_sys, port3_taken_vec, lsu_wb_ready_int;
  logic store_wb_ready_int, store2_wb_ready_int;
  mosaic_uop_pkg::wb_event_t wb3_ev;
  logic wb3_valid, trap_decision;
  logic [63:0] trap_cause, trap_tval, trap_epc;
  logic [63:0] trap_htval, trap_htinst;
  logic trap_gva, arb_sys_redirect;
  logic ret_req_gated [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0] pay_exc_cause_vec [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0] pay_exc_tval_vec [0:CORE_RET_N-1];
  logic head_exc_trap, sys_redir_req_valid, sys_redir_act_now;
  logic [CORE_XLEN-1:0] sys_redir_pc;
  logic disp_sys_valid, sys_ins_ready_int;
  logic [CORE_UOP_ID_W-1:0] disp_sys_id;
  logic [11:0] disp_sys_csr_addr;
  logic [1:0] disp_sys_csr_op;
  logic disp_sys_csr_reads, disp_sys_csr_writes, disp_sys_is_ecall, disp_sys_is_ebreak;
  logic disp_sys_is_mret, disp_sys_is_sret, disp_sys_is_wfi, disp_sys_is_fetch_fault;
  logic [4:0] disp_sys_fetch_cause;
  logic disp_sys_is_fence, disp_sys_is_fence_i, disp_sys_is_sfence_vma, disp_sys_sfence_has_va;
  logic disp_sys_sfence_has_asid, disp_sys_is_sinval_vma, disp_sys_is_sfence_w_inval, disp_sys_is_sfence_inval_ir;
  logic disp_sys_is_hfence_vvma, disp_sys_is_hfence_gvma;
  logic [CORE_XLEN-1:0] disp_sys_src1_val;
  logic [CORE_TAG_W-1:0] disp_sys_dst_tag;
  logic [CORE_IGEN_W-1:0] disp_sys_dst_gen;
  logic disp_sys_dst_x0;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                       disp_sys_is_vec;
  mosaic_pkg::vec_payload_t   disp_sys_vec;
  logic                       vec_valid_q;
  logic [CORE_IDX_W-1:0]      vec_index_q;
  mosaic_pkg::vec_payload_t   vec_pay_q;
  logic                       vec_at_head;
  logic                       vec_block;
  logic [1:0]                 vec_state_q;
  logic                       vec_launch_unit;
  logic [63:0]                vec_trap_cause_q, vec_trap_tval_q;
  logic                       vec_trap_take;
  logic                       vec_wb_want;
  logic                       vec_wb_valid;
  mosaic_uop_pkg::wb_event_t  vec_wb_ev;
  logic                       vec_q_has_mem_c;
  logic [VEC_Q_CNT_W-1:0]     vec_q_cnt_r;
  logic [VEC_Q_DEPTH-1:0]     vec_viq_live_c;
  logic [CORE_IDX_W-1:0]      vec_viq_rob_idx_c [0:VEC_Q_DEPTH-1];
  logic [63:0]                vec_vtype, vec_vl, vec_vstart;
  logic [63:0]                vec_vcsr, vec_vlenb, vec_vlmax;
  logic                       vec_vill;
  logic [15:0]                vec_cfg_gen;
  logic                          vec_csr_ready;
  logic                       vec_csr_illegal;
  logic                       vec_csr_commit;
  logic                       vec_desc_illegal, vec_desc_vtype_legal, vec_desc_cfg_legal;
  logic [3:0]                 vec_desc_reason;
  logic [2:0]                 vec_desc_sew_log2;
  logic signed [3:0]          vec_desc_lmul_exp;
  logic [7:0]                 vec_desc_elem_count;
  logic [CORE_VEC_SLOTS*7-1:0] vec_desc_elem_done_index;
  logic [6:0]                 vec_desc_fault_elem;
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
`ifdef MOSAIC_CORE_MUTANT_VEC_CAPS_NO_MASKPFX
  localparam logic [16:0]     VEC_ALU_CAPS = 17'h1F7DF;   // all but MASKPFX (bit 11)
`elsif MOSAIC_CORE_MUTANT_VEC_CAPS_NEW_OFF
  localparam logic [16:0]     VEC_ALU_CAPS = 17'b00000_1100_0100_0001;
`else
`endif
  logic                       vec_alu_exec_valid;
  logic [63:0]                vec_alu_scalar;
  logic                       vec_alu_sat;
  logic [7:0]                    vec_alu_cur;
  logic [63:0]                vec_alu_acc;
  logic [7:0]                 vec_alu_trace_elem;
  logic [31:0]                vec_alu_src_rd_ctr;
  logic                          vec_lsu_busy;
  logic [6:0]                 vec_lsu_trap_elem;
  logic [6:0]                 vec_lsu_stop_elem;
  logic [7:0]                 vec_lsu_elems;
  logic [31:0]                vec_lsu_req_ctr;
  logic                       vec_rst_stop;
  logic                          vec_rst_busy;
  logic [6:0]                 vec_rst_vstart;
  logic                       vec_rst_vl_write;
  logic [7:0]                 vec_rst_vl_new;
  logic                       vec_rst_fof_trim, vec_rst_complete, vec_rst_retire_ok;
  logic                       vec_rst_restart_ready;
  logic [6:0]                 vec_rst_restart_vstart;
  logic [7:0]                 vec_rst_elems_committed;
  logic                       vec_rst_prefix_agree;
  logic [6:0]                 vec_rst_elem_done_index;
  logic [6:0]                 vec_rst_fault_elem;
  logic                          vec_chain_p_alloc_ready;
  logic [7:0]                 vec_chain_p_vl;
  logic [CORE_VEC_SLOTS-1:0]     vec_chain_p_wr_accept;
  logic [CORE_VEC_SLOTS*7-1:0] vec_chain_p_wr_index;
  logic [6:0]                 vec_chain_p_fault_elem;
  logic [CORE_VEC_SLOTS*7-1:0] vec_chain_accept_index;
  logic                       vec_chain_valid;
  logic [CORE_RGEN_W-1:0]     vec_chain_gen;
  logic [4:0]                 vec_chain_vd;
  logic                       vec_chain_done, vec_chain_fault;
  logic [6:0]                 vec_chain_fault_elem;
  logic [15:0]                vec_chain_pkt_accept_ctr, vec_chain_pkt_refuse_ctr;
  logic [CORE_VEC_SLOTS*7-1:0] vec_vrf_rd_elem;
  logic [CORE_VEC_SLOTS-1:0] vec_vrf_wr_valid, vec_vrf_wr_gnt;
  logic [CORE_VEC_SLOTS*5-1:0] vec_vrf_wr_base;
  logic [CORE_VEC_SLOTS*7-1:0] vec_vrf_wr_elem;
  logic [CORE_VEC_SLOTS*3-1:0] vec_vrf_wr_sew;
  logic [CORE_VEC_SLOTS*4-1:0] vec_vrf_wr_lmul;
  logic [CORE_VEC_SLOTS*64-1:0] vec_vrf_wr_data;
  logic                          vec_pool_done;
  logic [CORE_VEC_SLOTS*7-1:0] vec_pool_comp_index;
  logic [CORE_VEC_SLOTS*7-1:0] vec_pool_rd_elem;
  logic [CORE_VEC_SLOTS*7-1:0] vec_pool_wr_elem;
`ifdef MOSAIC_CORE_MUTANT_VEC_FP_CAPS_OFF
  localparam logic [14:0]     VEC_FP_CAPS_EFF = 15'h0000;
`else
`endif
  logic [4:0]                 vec_fp_commit_flags;
  logic                       vec_fp_commit;
  logic [31:0]                vec_vrf_rd_gnt_ctr, vec_vrf_wr_gnt_ctr, vec_vrf_rd_bad_ctr;
  logic [31:0]                vec_vrf_rows, vec_vrf_banks;
  logic [4:0]                 lane_quota;
  logic                          lane_stop_admit;
  logic                       vec_mem_req_valid, vec_mem_req_ready;
  logic [63:0]                vec_mem_req_addr, vec_mem_req_wdata;
  logic [7:0]                 vec_mem_req_wmask;
  logic                       vec_mem_req_we;
  logic [3:0]                 vec_mem_req_size;
  logic [6:0]                 vec_mem_req_elem;
  logic [3:0]                 vec_mem_req_field;
  logic                       vec_mem_rsp_valid;
  logic [63:0]                vec_mem_rsp_rdata;
  logic                       vec_mem_rsp_fault_raw;
  logic [6:0]                 vec_mem_rsp_elem_q;
  logic                       csr_is_vec;
  logic [63:0]                csr_rdata_final;
  logic [31:0]                vec_macro_ctr, vec_elem_ctr, vec_trap_ctr, vec_retire_ctr;
  logic [31:0]                vec_fault_ctr;
  /* verilator lint_on UNUSEDSIGNAL */
  logic uc_tlb_probe_valid;
  logic [63:0] uc_tlb_probe_va;
  logic uc_tlb_probe_hit;
  logic [63:0] uc_tlb_probe_pa;
  logic uc_tlb_probe_perm_ok, uc_tlb_probe_a_ok;
  logic [1:0] uc_tlb_probe_pbmt;
  logic uc_imc_bus_req_valid, uc_imc_bus_req_ready;
  mosaic_uop_pkg::mem_req_t uc_imc_bus_req;
  logic uc_imc_bus_rsp_valid;
  logic [63:0] uc_imc_bus_rsp_rdata;
  logic uc_imc_bus_rsp_fault, uc_dc_imc_inflight_q, uc_b2_en_c, uc_imc_bus_active_q;
  logic uc_imc_bus_inflight_q, uc_imc_bus_dirty_q;
  logic [1:0] dc_cpu_req_pbmt_c, dc_cpu_req2_pbmt_c;
  logic [CORE_DC_ID_W-1:0] dc_cpu_req_id_c;
  logic uc_l0_fast_fire_c, uc_l0_fast2_fire_c, uc_l0_tok_direct0_c, uc_l0_tok_direct1_c;
  logic [63:0] uc_l0_req2_data_w, uc_tok_val_data_w, uc_l0_src_data_c;
  logic uc_l0_rsp_valid_q, uc_l0_rsp2_valid_q;
  mosaic_uop_pkg::lsu_rsp_t uc_l0_rsp_eff_c, uc_l0_rsp2_eff_c;
  logic [63:0] uc_pmp_probe_pa_c;
  logic uc_pmp_allow_c;
  logic [63:0] uc_l0_pa_c, uc_l0_pa2_c;
  logic uc_l0_pmp_allow;
  logic [63:0] pmp_f2_req_addr_c;
  logic [3:0] pmp_f2_req_bytes_c;
  logic pmp_f2_allow;
  logic [3:0] fe_pmp_f1_bytes_c;
  logic fe_cross_pg_q;
  localparam int unsigned FE_LBUF_LINES_DEF = !GENERATE_UNCONV ? 4 : ((CORE_DECODE_W <= 2) ? 64 : 128);
  localparam int unsigned FE_LBUF_LINES_EFF = (CORE_FE_LBUF_LINES >= 4) ? CORE_FE_LBUF_LINES : FE_LBUF_LINES_DEF;
  localparam int unsigned FE_LBUF_SETS      = FE_LBUF_LINES_EFF / FE_LBUF_WAYS;
  localparam int unsigned FE_LBUF_SET_W     = (FE_LBUF_SETS <= 1) ? 1 : $clog2(FE_LBUF_SETS);
  localparam int unsigned FE_LBUF_TAG_W     = 58 - FE_LBUF_SET_W;
  logic fe_lbuf_req_q, fe_lbuf_pmp_any_en_c;
  logic [FE_PREFUS_CNT_W-1:0] fe_pkt_push_count_c;
  logic fe_pkt_push_fire_c, fe_pkt_lbuf_hit_c, fe_pkt_miss_req_c;
  logic [CORE_XLEN-1:0]       fe_pkt_pc_c      [0:FE_PREFUS_W-1];
  logic [31:0]                fe_pkt_bits_c    [0:FE_PREFUS_W-1];
  logic [2:0]                 fe_pkt_len_c     [0:FE_PREFUS_W-1];
  logic [FE_PREFUS_W-1:0] fe_pkt_illegal_c, fe_pkt_fault_c, fe_pkt_pmp_c;
  logic [4:0]                 fe_pkt_xcause_c  [0:FE_PREFUS_W-1];
  logic [CORE_XLEN-1:0] fe_pkt_next_pc_c;
  localparam int unsigned FTQ_N         = POD_F2_LEAN ? 4 : (CORE_MCU_OPT ? 8 : 16);
  localparam int unsigned FTQ_PTR_W     = $clog2(FTQ_N);
  localparam int unsigned FTQ_CNT_W     = FTQ_PTR_W + 1;
  localparam int unsigned FTQ_NFTC_N    = POD_F2_LEAN ? 4 : (!GENERATE_UNCONV ? 16 : 32);
  localparam int unsigned FTQ_NFTC_W    = $clog2(FTQ_NFTC_N);
  localparam int unsigned LB_ROWS       = (CORE_LB_DEPTH >= 2) ? CORE_LB_DEPTH : LB_ROWS_DEF;
  localparam int unsigned LB_ROW_W      = $clog2(LB_ROWS);
  logic [31:0] mfe_policy_q, fe_policy_eff_c;
  logic csr_is_fe_pol, fe_pol_csr_illegal, fe_pol_csr_we_c, fe_lb_multibr_hit_c;
  logic fe_lb_replay_active_c, fe_pred_taken_w, fe_pred_btb_hit_w, fe_pred_bpu_valid_w;
  logic fe_pred_btb_miss_w, fe_pred_ras_ovf_w, fe_sras_ovf_q;
  logic [CORE_XLEN-1:0] fe_pred_target_w;
  logic fe_pred_q2_taken_w, fe_pred_q2_valid_w, fe_pred_in_valid_c;
  logic [CORE_XLEN-1:0] fe_pred_in_pc_c;
  logic fe_pred_in_is_br_c, fe_pred_in_is_jmp_c, fe_pred_in_is_ret_c, fe_pred_in_is_ind_c;
  logic fe_pred_in_q2_valid_c, fe_pred_in_q2_b1t_c;
  logic [CORE_XLEN-1:0] fe_pred_in_q2_pc_c;
  logic fe_pred_upd_block_misp_c, fe_spec_br_valid_c, fe_spec_br_taken_c, fe_spec_br2_valid_c;
  logic fe_spec_br2_taken_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [11:0]                fe_pred_spec_ghr12_unused_w;
  logic [31:0]                fe_pred_spec_ghr32_unused_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] fe_pred_spec_ghr64_w, fe_arch_ghr_q, fe_next_arch_ghr_c;
  logic [63:0] fe_pred_spec_ghr_hi_w, fe_arch_ghr_hi_q, fe_next_arch_ghr_hi_c;
  logic [15:0] fe_pred_spec_phr16_w, fe_arch_phr_q, fe_next_arch_phr_c;
  logic [CORE_XLEN-1:0]       fe_sras_mem_q    [0:15];
  logic [4:0] fe_sras_sp_q;
  logic                       fe_pkt_push_pred_taken  [0:FE_PREFUS_W-1];
  logic [CORE_XLEN-1:0]       fe_pkt_push_pred_target [0:FE_PREFUS_W-1];
  logic [FE_PREFUS_W-1:0] fe_pkt_push_is_ctrl, fe_pkt_push_is_branch, fe_pkt_push_is_jal;
  logic [FE_PREFUS_W-1:0] fe_pkt_push_is_jalr, fe_pkt_push_is_call, fe_pkt_push_is_ret;
  logic [FE_PREFUS_W-1:0] fe_pkt_push_ras_pop, fe_pkt_push_ras_push;
  logic [CORE_XLEN-1:0]       fe_pkt_push_link_pc     [0:FE_PREFUS_W-1];
  localparam int unsigned FE_PFIFO_DEF   = !GENERATE_UNCONV ? 16 : ((CORE_DBUF_DEPTH > 32) ? 64 : 32);
  localparam int unsigned FE_PFIFO_N     = (CORE_FE_PF_N >= 4) ? CORE_FE_PF_N : FE_PFIFO_DEF;
  localparam int unsigned FE_PFIFO_PTR_W = $clog2(FE_PFIFO_N);
  localparam int unsigned FE_PFIFO_CNT_W = FE_PFIFO_PTR_W + 1;
  logic [FE_PFIFO_CNT_W-1:0] fe_pf_cnt_q;
  localparam int unsigned CORE_BOT_N     = POD_F2_LEAN ? 8 : ((CORE_ROB_N <= 64) ? 32 : 64);
  localparam int unsigned CORE_BOT_W     = $clog2(CORE_BOT_N);
  localparam int unsigned CORE_BOT_CNT_W = CORE_BOT_W + 1;
  localparam int unsigned CORE_MBR_N     = POD_F2_LEAN ? 4 : (!GENERATE_UNCONV ? 8 : 16);
  localparam int unsigned CORE_MBR_W     = $clog2(CORE_MBR_N);
  localparam int unsigned CORE_MBR_CNT_W = $clog2(CORE_MBR_N + 1);
  /* verilator lint_off UNUSEDSIGNAL */
  logic [CORE_ROB_N-1:0] fe_rob_is_ctrl_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CORE_BOT_W-1:0]      fe_rob_bot_idx_q   [0:CORE_ROB_N-1];
  logic [CORE_BOT_CNT_W-1:0] bot_cnt_q;
  logic [CORE_BOT_N-1:0] bot_is_branch_q, bot_is_jal_q, bot_is_jalr_q;
  logic [CORE_BOT_N-1:0] bot_is_call_q, bot_is_ret_q;
  logic [CORE_XLEN-1:0]       bot_target_q       [0:CORE_BOT_N-1];
  logic [2:0]                 bot_len_q          [0:CORE_BOT_N-1];
  logic [63:0]                bot_ghr_q          [0:CORE_BOT_N-1];
  logic [63:0]                bot_ghr_hi_q       [0:CORE_BOT_N-1];
  logic [15:0]                bot_phr_q          [0:CORE_BOT_N-1];
  logic [CORE_BOT_N-1:0] bot_res_taken_q, bot_misp_q, bot_recovered_q;
  logic [CORE_BOT_N-1:0] bot_bpu_trained_q;
  logic fe_early_misp_hold_c, uc_fus_any_live_c, br_rec_fire_c;
  logic [CORE_IDX_W-1:0] br_rec_idx_c;
  logic [CORE_BR_CKPT_W-1:0] br_rec_id_c;
  logic [CORE_XLEN-1:0] br_rec_tgt_c;
  logic [CORE_OCC_W-1:0] br_rec_keep_cnt_c;
  logic [CORE_ROB_N-1:0] br_rec_younger_mask_c;
  always_comb begin : p_br_rec_younger_mask
    for (int unsigned ri = 0; ri < CORE_ROB_N; ri++) begin
      br_rec_younger_mask_c[ri] =
          CoreRobIsYounger(CORE_IDX_W'(ri), rob_head_index[0], br_rec_keep_cnt_c);
    end
  end
  logic fe_unckpt_misp_valid_q;
  logic [CORE_IDX_W-1:0] fe_unckpt_misp_idx_q;
  logic br_ckpt_misp_found_c;
  logic [CORE_IDX_W-1:0] br_ckpt_misp_idx_c, br_ckpt_misp_dist_c;
  logic [CORE_ALLOC_N-1:0] br_ckpt_take_c;
  logic [CORE_ALLOC_N*CORE_BR_CKPT_W-1:0] br_ckpt_id_flat_c;
  logic [CORE_BR_CKPT_N-1:0] br_ckpt_valid_q, br_ckpt_pc_bit_q;
  logic lq_hold_pflush_c;
  logic [CORE_RET_N-1:0] fe_head_is_ctrl_c, fe_head_res_ready_c, fe_head_mispred_c;
  logic [CORE_RET_N-1:0] fe_head_unrec_misp_c;
  logic fe_head0_is_ctrl_c, fe_head0_res_ready_c, fe_head0_wait_res_c, fe_cmt_ctrl_valid_c;
  logic [CORE_IDX_W-1:0] fe_cmt_ctrl_idx_c;
  logic [CORE_XLEN-1:0] fe_cmt_ctrl_pc_c;
  logic fe_cmt_ctrl_misp_c;
  localparam int unsigned BPU_UPDQ_DEF   = !GENERATE_UNCONV ? 16 : 32;
  localparam int unsigned BPU_UPDQ_N     = (CORE_BPU_UPD_N >= 4) ? CORE_BPU_UPD_N : BPU_UPDQ_DEF;
  localparam int unsigned BPU_UPDQ_PTR_W = $clog2(BPU_UPDQ_N);
  localparam int unsigned BPU_UPDQ_CNT_W = BPU_UPDQ_PTR_W + 1;
  logic [BPU_UPDQ_PTR_W-1:0] bpu_upd_head_q;
  logic [BPU_UPDQ_CNT_W-1:0] bpu_upd_cnt_q;
  logic [CORE_XLEN-1:0]       bpu_upd_pc_q     [0:BPU_UPDQ_N-1];
  logic [CORE_XLEN-1:0]       bpu_upd_tgt_q    [0:BPU_UPDQ_N-1];
  logic [2:0]                 bpu_upd_len_q    [0:BPU_UPDQ_N-1];
  logic [63:0]                bpu_upd_ghr64_q  [0:BPU_UPDQ_N-1];
  logic [63:0]                bpu_upd_ghr_hi_q [0:BPU_UPDQ_N-1];
  logic [15:0]                bpu_upd_phr16_q  [0:BPU_UPDQ_N-1];
  logic [BPU_UPDQ_N-1:0] bpu_upd_is_br_q, bpu_upd_is_jmp_q, bpu_upd_is_cal_q;
  logic [BPU_UPDQ_N-1:0] bpu_upd_is_ret_q, bpu_upd_is_ind_q, bpu_upd_taken_q;
  logic [BPU_UPDQ_N-1:0] bpu_upd_misp_q, bpu_upd_lp_only_q;
  logic bpu_misp_upd_v_q;
  logic [CORE_XLEN-1:0] bpu_misp_upd_pc_q, bpu_misp_upd_tgt_q;
  logic [2:0] bpu_misp_upd_len_q;
  logic [63:0] bpu_misp_upd_ghr64_q, bpu_misp_upd_ghr_hi_q;
  logic [15:0] bpu_misp_upd_phr16_q;
  logic bpu_misp_upd_is_br_q, bpu_misp_upd_is_jmp_q, bpu_misp_upd_is_cal_q, bpu_misp_upd_is_ret_q;
  logic bpu_misp_upd_is_ind_q, bpu_misp_upd_taken_q, bpu_upd_pop_c, fe_pred_upd_valid_c;
  logic [CORE_XLEN-1:0] fe_pred_upd_pc_c, fe_pred_upd_tgt_c, fe_pred_upd_link_c;
  logic [63:0] fe_pred_upd_ghr64_c, fe_pred_upd_ghr_hi_c;
  logic [15:0] fe_pred_upd_phr16_c;
  logic fe_pred_upd_is_br_c, fe_pred_upd_is_jmp_c, fe_pred_upd_is_cal_c, fe_pred_upd_is_ret_c;
  logic fe_pred_upd_is_ind_c, fe_pred_upd_taken_c, fe_pred_upd_misp_c, fe_pred_upd_skip_lp_c;
  logic fe_pred_upd_lp_only_c, disp_head_valid;
  logic [CORE_XLEN-1:0] disp_head_pc;
  mosaic_uop_pkg::uop_class_e disp_head_class;
  logic [15:0] disp_head_age;
  logic disp_head_s1_v, disp_head_s2_v;
  logic [CORE_TAG_W-1:0] disp_head_s1_tag, disp_head_s2_tag;
  logic [CORE_IGEN_W-1:0] disp_head_s1_gen, disp_head_s2_gen;
  logic disp_head_fire, disp_rc_q_valid;
  logic [CORE_TAG_W-1:0] disp_rc_q_tag;
  logic [CORE_IGEN_W-1:0] disp_rc_q_gen;
  logic [1:0] disp_rc_q_slot;
  logic uc_lt_legal_w;
  logic [CORE_TGT_W-1:0] uc_lt_dst_cluster_w;
  logic uc_rc_rd_hit_w;
  logic [63:0] uc_rc_rd_data_w;
  /* verilator lint_off UNUSEDSIGNAL */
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
  /* verilator lint_on UNUSEDSIGNAL */
  logic tlb_sfence_valid, tlb_satp_write;
  logic [CORE_IDX_W-1:0] bpu_bypass_idx_c;
  logic cache_fence_busy;
  logic [CORE_XLEN-1:0]              cvm_bot_bpu_pc_w [0:CORE_BOT_N-1];
  logic [CORE_BOT_N-1:0] cvm_bot_is_cvm_w;
  logic cvm_enter_pulse_w, cvm_exit_pulse_w, cvm_fus_no_mem_w;
  logic [1:0] cvm_inj_bpu_pc21_w;
  logic [CORE_DECODE_W-1:0] cvm_inj_is_call_w, cvm_inj_is_ret_w;
  logic cvm_pred_q_is_jmp_w;
  logic [CORE_XLEN-1:0] cvm_pred_q_pc_w, cvm_pred_q_s2_pc_w;
  logic cvm_pred_q_s2_valid_w, cvm_pred_q_valid_w, cvm_spec_br_taken_w, cvm_spec_br_valid_w;
  logic [CORE_XLEN-1:0] cvm_sras_link_w;
  logic cvm_sras_pop_w, cvm_sras_push_w;
  mosaic_uop_pkg::mem_req_t dc_cpu_req;
  logic dc_cpu_req_ready, dc_cpu_req_valid;
  mosaic_uop_pkg::mem_rsp_t dc_cpu_rsp;
  logic dc_cpu_rsp_ready, dc_cpu_rsp_valid;
  mosaic_uop_pkg::mem_req_t dc_mem_req;
  logic dc_mem_req_cpu;
  logic [CORE_DC_ID_W-1:0] dc_mem_req_id;
  logic [1:0] dc_mem_req_pbmt;
  logic dc_mem_req_ready, dc_mem_req_valid;
  mosaic_uop_pkg::mem_rsp_t dc_mem_rsp;
  logic dc_mem_rsp_ready, dc_mem_rsp_valid, dcache_flush, dcache_flush_done;
  logic [63:0] dcache_inv_addr;
  logic dcache_inv_valid, dmem_cpu_owner, fe_p_cur_hit_c;
  logic [7:0] fe_p_cur_wmask_c;
  logic fe_p_lo_rvc_c;
  logic [5:0] fe_p_off0_c;
  logic [2:0] fe_p_w0_c;
  logic fe_q_xl_fault_seen_c;
  mosaic_uop_pkg::mem_req_t ic_cpu_req;
  logic [CORE_EPOCH_W-1:0] ic_cpu_req_epoch;
  logic [CORE_REQ_ID_W-1:0] ic_cpu_req_id;
  logic ic_cpu_req_ready, ic_cpu_req_valid;
  mosaic_uop_pkg::mem_rsp_t ic_cpu_rsp;
  logic [CORE_EPOCH_W-1:0] ic_cpu_rsp_epoch;
  logic [CORE_REQ_ID_W-1:0] ic_cpu_rsp_id;
  logic [2:0] ic_cpu_rsp_len;
  logic [CORE_CACHE_LINE_BYTES*8-1:0] ic_cpu_rsp_line;
  logic ic_cpu_rsp_line_valid, ic_cpu_rsp_ready, ic_cpu_rsp_valid, icache_flush;
  logic icache_flush_done;
  logic [CORE_EPOCH_W-1:0] leg_fetch_req_epoch;
  logic [CORE_REQ_ID_W-1:0] leg_fetch_req_id;
  logic leg_fetch_rsp_ready, leg_ic_rsp_valid;
  logic [CORE_ROB_N-1:0] rob_cvm_gfirst_w, rob_cvm_glast_w, rob_cvm_mid_macro_w;
  logic rob_head0_cvm_no_irq_w;
  logic [7:0] rob_head0_cvm_pc_adj_w;
  logic [CORE_XLEN-1:0] rob_head0_true_pc_c;
  logic [CORE_DECODE_W-1:0] cvm_inj_pred_taken_w;
  logic [CORE_DECODE_W*CORE_XLEN-1:0] cvm_inj_pred_target_w;
  logic                              ren2_alloc_accepted [0:CORE_REN_ALLOC_N-1];
  logic                              ren2_alloc_exhausted [0:CORE_REN_ALLOC_N-1];
  logic                              ren2_alloc_is_fp [0:CORE_REN_ALLOC_N-1];
  logic                              ren2_alloc_is_x0 [0:CORE_REN_ALLOC_N-1];
  logic                              ren2_alloc_new_valid [0:CORE_REN_ALLOC_N-1];
  logic [4:0]                        ren2_alloc_rd [0:CORE_REN_ALLOC_N-1];
  logic                              ren2_alloc_req [0:CORE_REN_ALLOC_N-1];
  logic                              ren2_alloc_squashed [0:CORE_REN_ALLOC_N-1];
  logic [CORE_BANK_W-1:0]            ren2_bias_bank [0:CORE_REN_ALLOC_N-1];
  logic [CORE_REN_ALLOC_N*CORE_BR_CKPT_W-1:0] ren2_br_ckpt_id;
  logic [CORE_REN_ALLOC_N-1:0] ren2_br_ckpt_take;
  logic [CORE_IGEN_W-1:0]            ren2_commit_gen [0:CORE_REN_RET_N-1];
  logic                              ren2_commit_is_fp [0:CORE_REN_RET_N-1];
  logic [4:0]                        ren2_commit_rd [0:CORE_REN_RET_N-1];
  logic [CORE_TAG_W-1:0]             ren2_commit_tag [0:CORE_REN_RET_N-1];
  logic                              ren2_commit_valid [0:CORE_REN_RET_N-1];
  logic [CORE_IGEN_W-1:0]            ren2_new_gen [0:CORE_REN_ALLOC_N-1];
  logic [CORE_TAG_W-1:0]             ren2_new_tag [0:CORE_REN_ALLOC_N-1];
  logic [4:0]                        ren2_rs_addr [0:3*CORE_REN_ALLOC_N-1];
  logic                              ren2_rs_bypass [0:3*CORE_REN_ALLOC_N-1];
  logic [CORE_IGEN_W-1:0]            ren2_rs_gen [0:3*CORE_REN_ALLOC_N-1];
  logic                              ren2_rs_is_fp [0:3*CORE_REN_ALLOC_N-1];
  logic                              ren2_rs_is_x0 [0:3*CORE_REN_ALLOC_N-1];
  logic [CORE_TAG_W-1:0]             ren2_rs_tag [0:3*CORE_REN_ALLOC_N-1];
  logic [CORE_IGEN_W-1:0] early_wu_c0_gen_c;
  logic [CORE_TAG_W-1:0] early_wu_c0_tag_c;
  logic early_wu_c0_v_c;
  logic [CORE_XLEN-1:0] early_wu_c0_val_c;
  logic [CORE_IGEN_W-1:0] early_wu_c1_gen_c;
  logic [CORE_TAG_W-1:0] early_wu_c1_tag_c;
  logic early_wu_c1_v_c;
  logic [CORE_XLEN-1:0] early_wu_c1_val_c;
  logic [CORE_IGEN_W-1:0] early_wu_lq_gen_c;
  logic [CORE_TAG_W-1:0] early_wu_lq_tag_c;
  logic early_wu_lq_v_c;
  logic [CORE_XLEN-1:0] early_wu_lq_val_c;
  logic [31:0] md_ctr;
  logic [CORE_CLUSTERS-1:0][CORE_RGEN_W-1:0] redir_req_gen_p;
  logic [CORE_CLUSTERS-1:0][CORE_IDX_W-1:0] redir_req_idx_p;
  logic [CORE_CLUSTERS-1:0][CORE_XLEN-1:0] redir_req_pc_p;
  logic [CORE_CLUSTERS-1:0] redir_req_taken_p, redir_req_valid_p;
  logic [CORE_VEC_VL_W-1:0] vec_w_alu_elems;
  logic [5:0] cfi_exc_cause_w;
  logic cfi_exc_valid_w;
  logic [1:0] cfi_mem_op_q;
  logic [63:0] cfi_mem_pa_q;
  logic [1:0] cfi_mem_pbmt_q;
  logic dev_ser_busy, fence_block_younger_c;
  logic [CORE_CSR_W-1:0]             pay_csr_addr_vec [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0]              pay_csr_value_vec [0:CORE_RET_N-1];
  logic                              pay_csr_we_vec [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0]              pay_store_addr_vec [0:CORE_RET_N-1];
  logic [CORE_XLEN-1:0]              pay_store_data_vec [0:CORE_RET_N-1];
  logic [CORE_SIZE_W-1:0]            pay_store_size_vec [0:CORE_RET_N-1];
  logic                              pay_store_we_vec [0:CORE_RET_N-1];
  logic [CORE_CLUSTERS-1:0][CORE_RGEN_W-1:0] redir_mux_gen_c;
  logic [CORE_CLUSTERS-1:0][CORE_IDX_W-1:0] redir_mux_idx_c;
  logic [CORE_CLUSTERS-1:0][CORE_XLEN-1:0] redir_mux_pc_c;
  logic [CORE_CLUSTERS-1:0] redir_mux_taken_c, redir_mux_valid_c;
  logic [31:0] redir_unused_drop_ctr, redir_unused_nothing_ctr, redir_unused_req_ctr;
  logic redir_unused_sys_act, retire_sys_trap;
  logic                              sq_commit_ok [0:CORE_RET_N-1];
  logic [15:0] tlb_sfence_asid;
  logic [63:0] tlb_sfence_va;
  logic dtlb_busy, itlb_busy;
  logic [2:0] itlb_unused_attr;
  logic mmu_v31_d1_comb_pmp_allow, mmu_v31_d1_comb_pmp_known, pmp_shared_allow_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic pmp_shared_base_uni_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic ptw_xl_pbmte_c;
  logic [1:0] ptw_xl_perm_kind_c;
  logic ptw_xl_vs_pbmte_c;
  logic [2:0] tlb_unused_attr;
  logic tlb_unused_bare, uc_pmp_read_allow_c, amo_active_c, dc_unused_cpu_rsp2_epoch;
  logic dc_unused_cpu_rsp_epoch;
  logic [2:0] dc_unused_cpu_rsp_len;
  logic dc_unused_dbg_dirty, dc_unused_dbg_valid, dc_unused_fault, dc_unused_mem_req_epoch;
  logic dc_unused_mem_req_pf;
  logic [7:0] dc_unused_mem_req_tag;
  logic [3:0] l0_eff_tlb_pmp_c;
  logic lq_alloc2_from3_c, lq_alloc_from2_c;
  logic [CORE_IDX_W-1:0] lq_head_rob_idx_c;
  logic [CORE_XLEN-1:0] lq_issue0_pa_c;
  logic lq_issue0_pa_valid_c;
  logic [CORE_XLEN-1:0] lq_issue1_pa_c;
  logic lq_issue1_pa_valid_c;
  mosaic_uop_pkg::uop_id_t lq_replay_id;
  logic lq_replay_valid;
  mosaic_uop_pkg::lsu_rsp_t lq_rsp0_mux_c, lq_rsp1_mux_c;
  logic [CORE_LQ_N*LQ_UNUSED_ENTRY_W-1:0] lq_unused_entry_pay;
  logic [CORE_XLEN/8-1:0] lq_unused_fwd_mask, lq_unused_fwd_mask2;
  logic [CORE_XLEN-1:0] lq_unused_last_fault_cause, lq_unused_last_fault_tval;
  logic [CORE_LQ_N-1:0] lq_unused_occ;
  logic [31:0] lq_unused_replay_ctr, lq_unused_rsp_ctr;
  logic [CORE_ROB_N-1:0] mdp_rob_wait_c;
  logic mdp_spec_en_c, pmp_table_active_c, sq_alloc2_from3_c, sq_alloc_from2_c;
  logic sq_alloc_from3_c;
  logic [CORE_XLEN-1:0] sq_disp_mem2_data_eff_c, sq_disp_mem3_data_eff_c, sq_disp_mem_data_eff_c;
  logic                              sq_unused_commit_stale [0:CORE_RET_N-1];
  logic [CORE_SQ_N-1:0] sq_unused_entry_authorised;
  logic sq_unused_fill2_hit, sq_unused_fill2_stale;
  logic [31:0] sq_unused_fill_ctr;
  logic sq_unused_fill_hit, sq_unused_fill_stale;
  logic [31:0] sq_unused_fill_stale_ctr;
  logic [CORE_XLEN-1:0] sq_unused_last_fault_cause;
  mosaic_uop_pkg::uop_id_t sq_unused_last_fault_id;
  logic [CORE_XLEN-1:0] sq_unused_last_fault_tval;
  logic [CORE_SQ_N-1:0] sq_unused_occ;
  logic [CORE_XLEN-1:0] st_fill2_data_c;
  logic [CORE_MEM_ID_W-1:0] st_fill2_id_c;
  logic st_fill2_valid_eff_c;
  logic [CORE_XLEN-1:0] st_fill_data_c;
  logic [CORE_MEM_ID_W-1:0] st_fill_id_c;
  logic st_fill_valid_eff_c, st_lane0_active_c, w22_dmem_wr_fire_c;
  logic [63:0] w22_dmem_wr_pa_next_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        dc_cpu_rsp_line_valid;
  logic [CORE_CACHE_LINE_BYTES*8-1:0] dc_cpu_rsp_line;
  logic [63:0] dc_cpu_rsp_line_pa;
  logic        dc_evict_valid;
  logic [63:0] dc_evict_pa;
  /* verilator lint_on UNUSEDSIGNAL */
  // Inter-submodule nets active only in specific compile-time generate arms
  /* verilator lint_off UNUSEDSIGNAL */
  logic fetch_xl_go_c;
  logic        sq_want1_c, sq_want2_c, sq_want3_c;
  logic                      omni_md1_cand_c, omni_md1_hit_c, omni_md1_rdy_c;
  logic        dcache_inv_amo_c;
  logic [31:0] o_cvm_beat_ctr_o /* verilator public_flat_rd */;
  logic [1:0]  cvm_scfg_ext_ovl_prev_q, cvm_omni_ext_ovl_prev_q;
  logic                      iq_out_valid [0:CORE_ALLOC_N-1];
  logic [CORE_TAG_W-1:0] ren_new_tag [0:CORE_ALLOC_N-1];
  logic [CORE_PGEN_W-1:0] desc_gen [0:CORE_RET_N-1];
  logic desc_special [0:CORE_RET_N-1];
  logic                          md_req_ready;
  logic                          fp_req_ready;
  logic [31:0]                   commit_ctr, cycle_ctr;
  logic [CORE_XLEN-1:0]       disp_mem_base;
  logic                       disp_mem_is_atomic;
  logic [CORE_MEM_ID_W-1:0]         sq_pay0_id, sq_pay1_id;
  logic        ep_mem_rsp_valid, ep_mem_rsp_ready;
  logic        lq_bypass_c, lq_tx_valid, lq_tx_ready;
  logic st_push0_c, st_push1_c, st_pop_c;
  logic [CORE_XLEN-1:0] pmp_store_addr0_c;
  logic [CORE_LSU_PIPE_W-1:0] ep_mem_req_id, ep_mem_rsp_id;
  logic                       nb_ld0_elig_c;
  logic                       st_fifo_ld_overlap_c;
  logic [63:0]                csr_senvcfg;
  logic                       csr_irq_imminent;
  logic trap_is_irq;
  logic [CORE_XLEN-1:0]       disp_sys_src2_val;
  logic                       fe_sram_hold_miss_c;
  logic fe_pkt_push_valid_c;
  logic [FTQ_CNT_W-1:0]       ftq_cnt_q;
  logic [31:0]                fe_sec_dom_tag_c;
  logic                       fe_pred_q_valid;
  logic                          fe_pred_out_btb_hit_c;
  logic [FE_PFIFO_PTR_W-1:0]  fe_pf_head_q, fe_pf_tail_q;
  logic [CORE_BOT_W-1:0]      bot_head_q, bot_tail_q;
  logic [CORE_BOT_N-1:0]      bot_pred_taken_q;
  logic [CORE_BOT_N-1:0]      bot_res_valid_q;
  logic fe_any_redir_c;
  logic                          fe_head0_unrec_misp_c;
  logic [CORE_ALLOC_N-1:0] bot_alloc_take_c;
  logic fe_lbuf_ic_req_valid_c;
  logic                              fe_q_is_jalr_c;
  logic                              fe_q_is_ret_c;
  logic [BOT_ENQ_CNT_W-1:0]          bot_alloc_n_c;
  logic [FE_PF_ENQ_CNT_W-1:0]        fe_pf_enq_n_c;
  logic [CORE_ALLOC_N-1:0] fe_pf_rd_taken_c;
  logic [CORE_XLEN-1:0]              fe_pf_rd_target_c [0:CORE_ALLOC_N-1];
  mosaic_pkg::decode_ctl_t           iq_in_ctl [0:CORE_DECODE_W-1];
  logic [2:0]                        iq_in_len [0:CORE_DECODE_W-1];
  logic [CORE_XLEN-1:0]              iq_in_pc [0:CORE_DECODE_W-1];
  logic                              fence_block_younger2_c;
  logic                              fence_block_younger3_c;
  /* verilator lint_on UNUSEDSIGNAL */

  /* verilator lint_off PINCONNECTEMPTY */

  mosaic_core_fe_fetch_ftq #(
      .HART_ID(HART_ID), .RESET_PC(RESET_PC), .SYNC_PRED_SRAM(SYNC_PRED_SRAM), .HIER_MMU_V31_EN(HIER_MMU_V31_EN), .POD_F2_LEAN(POD_F2_LEAN),
      .CORE_BR_EXEC_RECOVER(CORE_BR_EXEC_RECOVER), .CORE_FTQ_LBUF(CORE_FTQ_LBUF), .CORE_FUSION_2TO1(CORE_FUSION_2TO1), .FE_PREFUS_W(FE_PREFUS_W), .FE_PREFUS_CNT_W(FE_PREFUS_CNT_W),
      .FE_PREFUS_IDX_W(FE_PREFUS_IDX_W), .CORE_BR_CKPT_W(CORE_BR_CKPT_W), .CORE_BR_CKPT_N(CORE_BR_CKPT_N), .FE_LBUF_LINES_EFF(FE_LBUF_LINES_EFF), .FE_LBUF_SETS(FE_LBUF_SETS),
      .FE_LBUF_SET_W(FE_LBUF_SET_W), .FE_LBUF_TAG_W(FE_LBUF_TAG_W), .FTQ_N(FTQ_N), .FTQ_PTR_W(FTQ_PTR_W), .FTQ_CNT_W(FTQ_CNT_W),
      .FTQ_NFTC_N(FTQ_NFTC_N), .FTQ_NFTC_W(FTQ_NFTC_W), .LB_ROWS(LB_ROWS), .LB_ROW_W(LB_ROW_W), .FE_PFIFO_N(FE_PFIFO_N),
      .FE_PFIFO_CNT_W(FE_PFIFO_CNT_W), .CORE_BOT_N(CORE_BOT_N), .CORE_BOT_W(CORE_BOT_W), .BPU_UPDQ_N(BPU_UPDQ_N), .BPU_UPDQ_PTR_W(BPU_UPDQ_PTR_W),
      .BPU_UPDQ_CNT_W(BPU_UPDQ_CNT_W)
  ) u_fe_fetch_ftq (
      .arb_sys_redirect(arb_sys_redirect), .bot_bpu_trained_q(bot_bpu_trained_q), .bot_ghr_hi_q(bot_ghr_hi_q), .bot_ghr_q(bot_ghr_q), .bot_is_branch_q(bot_is_branch_q),
      .bot_is_call_q(bot_is_call_q), .bot_is_jal_q(bot_is_jal_q), .bot_is_jalr_q(bot_is_jalr_q), .bot_is_ret_q(bot_is_ret_q), .bot_len_q(bot_len_q),
      .bot_misp_q(bot_misp_q), .bot_phr_q(bot_phr_q), .bot_recovered_q(bot_recovered_q), .bot_res_taken_q(bot_res_taken_q), .bot_target_q(bot_target_q),
      .bpu_misp_upd_ghr64_q(bpu_misp_upd_ghr64_q), .bpu_misp_upd_ghr_hi_q(bpu_misp_upd_ghr_hi_q), .bpu_misp_upd_is_br_q(bpu_misp_upd_is_br_q), .bpu_misp_upd_is_cal_q(bpu_misp_upd_is_cal_q), .bpu_misp_upd_is_ind_q(bpu_misp_upd_is_ind_q),
      .bpu_misp_upd_is_jmp_q(bpu_misp_upd_is_jmp_q), .bpu_misp_upd_is_ret_q(bpu_misp_upd_is_ret_q), .bpu_misp_upd_len_q(bpu_misp_upd_len_q), .bpu_misp_upd_pc_q(bpu_misp_upd_pc_q), .bpu_misp_upd_phr16_q(bpu_misp_upd_phr16_q),
      .bpu_misp_upd_taken_q(bpu_misp_upd_taken_q), .bpu_misp_upd_tgt_q(bpu_misp_upd_tgt_q), .bpu_misp_upd_v_q(bpu_misp_upd_v_q), .bpu_upd_cnt_q(bpu_upd_cnt_q), .bpu_upd_ghr64_q(bpu_upd_ghr64_q),
      .bpu_upd_ghr_hi_q(bpu_upd_ghr_hi_q), .bpu_upd_head_q(bpu_upd_head_q), .bpu_upd_is_br_q(bpu_upd_is_br_q), .bpu_upd_is_cal_q(bpu_upd_is_cal_q), .bpu_upd_is_ind_q(bpu_upd_is_ind_q),
      .bpu_upd_is_jmp_q(bpu_upd_is_jmp_q), .bpu_upd_is_ret_q(bpu_upd_is_ret_q), .bpu_upd_len_q(bpu_upd_len_q), .bpu_upd_lp_only_q(bpu_upd_lp_only_q), .bpu_upd_misp_q(bpu_upd_misp_q),
      .bpu_upd_pc_q(bpu_upd_pc_q), .bpu_upd_phr16_q(bpu_upd_phr16_q), .bpu_upd_taken_q(bpu_upd_taken_q), .bpu_upd_tgt_q(bpu_upd_tgt_q), .br_ckpt_misp_dist_c(br_ckpt_misp_dist_c),
      .br_ckpt_misp_found_c(br_ckpt_misp_found_c), .br_ckpt_misp_idx_c(br_ckpt_misp_idx_c), .br_ckpt_pc_bit_q(br_ckpt_pc_bit_q), .br_rec_fire_c(br_rec_fire_c), .br_rec_id_c(br_rec_id_c),
      .br_rec_idx_c(br_rec_idx_c), .br_rec_tgt_c(br_rec_tgt_c), .cache_en_i(cache_en_i), .cache_fence_busy(cache_fence_busy), .chimera_inj_en_i(chimera_inj_en_i),
      .clk(clk), .csr_hgatp(csr_hgatp), .csr_hgatp_prev_q(csr_hgatp_prev_q), .csr_mret_valid(csr_mret_valid), .csr_mseccfg(csr_mseccfg),
      .csr_mseccfg_we(csr_mseccfg_we), .csr_pmp_we(csr_pmp_we), .csr_priv(csr_priv), .csr_satp(csr_satp), .csr_sret_commit(csr_sret_commit),
      .csr_v(csr_v), .csr_v_prev_q(csr_v_prev_q), .csr_vsatp(csr_vsatp), .csr_vsatp_prev_q(csr_vsatp_prev_q), .cvm_active_c(cvm_active_c),
      .cvm_bot_bpu_pc_w(cvm_bot_bpu_pc_w), .cvm_bot_is_cvm_w(cvm_bot_is_cvm_w), .cvm_enter_pulse_w(cvm_enter_pulse_w), .cvm_exit_pulse_w(cvm_exit_pulse_w), .cvm_fus_no_mem_w(cvm_fus_no_mem_w),
      .cvm_ic_req_addr_c(cvm_ic_req_addr_c), .cvm_ic_req_valid_c(cvm_ic_req_valid_c), .cvm_inj_bpu_pc21_w(cvm_inj_bpu_pc21_w), .cvm_inj_is_call_w(cvm_inj_is_call_w), .cvm_inj_is_ret_w(cvm_inj_is_ret_w),
      .cvm_pred_q_is_jmp_w(cvm_pred_q_is_jmp_w), .cvm_pred_q_pc_w(cvm_pred_q_pc_w), .cvm_pred_q_s2_pc_w(cvm_pred_q_s2_pc_w), .cvm_pred_q_s2_valid_w(cvm_pred_q_s2_valid_w), .cvm_pred_q_valid_w(cvm_pred_q_valid_w),
      .cvm_spec_br_taken_w(cvm_spec_br_taken_w), .cvm_spec_br_valid_w(cvm_spec_br_valid_w), .cvm_sras_link_w(cvm_sras_link_w), .cvm_sras_pop_w(cvm_sras_pop_w), .cvm_sras_push_w(cvm_sras_push_w),
      .dbuf_hold(dbuf_hold), .dbuf_purge(dbuf_purge), .dbuf_room(dbuf_room), .dc_cpu_req(dc_cpu_req), .dc_cpu_req_ready(dc_cpu_req_ready),
      .dc_cpu_req_valid(dc_cpu_req_valid), .dc_cpu_rsp(dc_cpu_rsp), .dc_cpu_rsp_ready(dc_cpu_rsp_ready), .dc_cpu_rsp_valid(dc_cpu_rsp_valid), .dc_mem_req(dc_mem_req),
      .dc_mem_req_cpu(dc_mem_req_cpu), .dc_mem_req_id(dc_mem_req_id), .dc_mem_req_pbmt(dc_mem_req_pbmt), .dc_mem_req_ready(dc_mem_req_ready), .dc_mem_req_valid(dc_mem_req_valid),
      .dc_mem_rsp(dc_mem_rsp), .dc_mem_rsp_ready(dc_mem_rsp_ready), .dc_mem_rsp_valid(dc_mem_rsp_valid), .dcache_flush(dcache_flush), .dcache_flush_done(dcache_flush_done),
      .dcache_inv_addr(dcache_inv_addr), .dcache_inv_valid(dcache_inv_valid), .dmem_cpu_owner(dmem_cpu_owner), .eff_priv_c(eff_priv_c), .ext_admit_hold_i(ext_admit_hold_i),
      .ext_write_valid(ext_write_valid), .fe_arch_ghr_hi_q(fe_arch_ghr_hi_q), .fe_arch_ghr_q(fe_arch_ghr_q), .fe_arch_phr_q(fe_arch_phr_q), .fe_bpu_en_i(fe_bpu_en_i),
      .fe_cmt_ctrl_idx_c(fe_cmt_ctrl_idx_c), .fe_cmt_ctrl_misp_c(fe_cmt_ctrl_misp_c), .fe_cmt_ctrl_pc_c(fe_cmt_ctrl_pc_c), .fe_cmt_ctrl_valid_c(fe_cmt_ctrl_valid_c), .fe_consumed_raw_cnt_c(fe_consumed_raw_cnt_c),
      .fe_eff_next_pc_c(fe_eff_next_pc_c), .fe_fast_fetch_en_i(fe_fast_fetch_en_i), .fe_head_is_ctrl_c(fe_head_is_ctrl_c), .fe_head_mispred_c(fe_head_mispred_c), .fe_head_res_ready_c(fe_head_res_ready_c),
      .fe_pf_cnt_q(fe_pf_cnt_q), .fe_pol_csr_we_c(fe_pol_csr_we_c), .fe_policy_eff_c(fe_policy_eff_c), .fe_pred_bpu_valid_w(fe_pred_bpu_valid_w), .fe_pred_btb_hit_w(fe_pred_btb_hit_w),
      .fe_pred_q2_taken_w(fe_pred_q2_taken_w), .fe_pred_q2_valid_w(fe_pred_q2_valid_w), .fe_pred_taken_w(fe_pred_taken_w), .fe_pred_target_w(fe_pred_target_w), .fe_rob_bot_idx_q(fe_rob_bot_idx_q),
      .fe_sras_mem_q(fe_sras_mem_q), .fe_sras_sp_q(fe_sras_sp_q), .fe_unckpt_misp_idx_q(fe_unckpt_misp_idx_q), .fe_unckpt_misp_valid_q(fe_unckpt_misp_valid_q), .fetch_out_fault(fetch_out_fault),
      .fetch_out_illegal(fetch_out_illegal), .fetch_out_valid(fetch_out_valid), .fetch_outstanding(fetch_outstanding), .fetch_pmp_page_uni_c(fetch_pmp_page_uni_c), .fetch_pmp_wait_c(fetch_pmp_wait_c),
      .fetch_redir_valid(fetch_redir_valid), .fetch_rsp_len(fetch_rsp_len), .fetch_rsp_live(fetch_rsp_live), .fetch_slot_free(fetch_slot_free), .fetch_xlate_active_c(fetch_xlate_active_c),
      .fus_inhibit_cnt_q(fus_inhibit_cnt_q), .grp_can_accept(grp_can_accept), .ic_cpu_req_ready(ic_cpu_req_ready), .ic_cpu_rsp(ic_cpu_rsp), .ic_cpu_rsp_epoch(ic_cpu_rsp_epoch),
      .ic_cpu_rsp_id(ic_cpu_rsp_id), .ic_cpu_rsp_len(ic_cpu_rsp_len), .ic_cpu_rsp_line(ic_cpu_rsp_line), .ic_cpu_rsp_line_valid(ic_cpu_rsp_line_valid), .ic_cpu_rsp_valid(ic_cpu_rsp_valid),
      .icache_flush(icache_flush), .icache_flush_done(icache_flush_done), .itlb_eff_pmp_c(itlb_eff_pmp_c), .itlb_hit_c(itlb_hit_c), .itlb_hit_pa(itlb_hit_pa),
      .itlb_hit_pbmt(itlb_hit_pbmt), .itlb_unused_tval(itlb_unused_tval), .itlb_xl_cause(itlb_xl_cause), .itlb_xl_fault(itlb_xl_fault), .itlb_xl_guest(itlb_xl_guest),
      .itlb_xl_htinst(itlb_xl_htinst), .itlb_xl_htval(itlb_xl_htval), .itlb_xl_pa(itlb_xl_pa), .itlb_xl_pbmt(itlb_xl_pbmt), .itlb_xl_req_ready(itlb_xl_req_ready),
      .itlb_xl_rsp_ready(itlb_xl_rsp_ready), .itlb_xl_rsp_valid(itlb_xl_rsp_valid), .leg_fetch_req_epoch(leg_fetch_req_epoch), .leg_fetch_req_id(leg_fetch_req_id), .leg_fetch_rsp_ready(leg_fetch_rsp_ready),
      .loc_snoop_all_i(loc_snoop_all_i), .o_pmp_cfg(o_pmp_cfg), .pmp_f2_allow(pmp_f2_allow), .pmp_f2_lane_allow_c(pmp_f2_lane_allow_c), .pmp_fetch_allow(pmp_fetch_allow),
      .recovering(recovering), .redirect_pc(redirect_pc), .redirect_valid(redirect_valid), .rob_cvm_gfirst_w(rob_cvm_gfirst_w), .rob_cvm_glast_w(rob_cvm_glast_w),
      .rob_cvm_mid_macro_w(rob_cvm_mid_macro_w), .rob_fus_flag_q(rob_fus_flag_q), .rob_fus_len0_q(rob_fus_len0_q), .rob_head0_cvm_no_irq_w(rob_head0_cvm_no_irq_w), .rob_head0_cvm_pc_adj_w(rob_head0_cvm_pc_adj_w),
      .rob_head0_true_pc_c(rob_head0_true_pc_c), .rob_head_index(rob_head_index), .rob_head_pc(rob_head_pc), .rob_retire_ack(rob_retire_ack), .rst(rst),
      .sys_exc(sys_exc), .sys_fence_i_q(sys_fence_i_q), .sys_hfence_gvma_q(sys_hfence_gvma_q), .sys_hfence_vvma_q(sys_hfence_vvma_q), .sys_sfence_vma_q(sys_sfence_vma_q),
      .sys_sinval_vma_q(sys_sinval_vma_q), .sys_wb_valid(sys_wb_valid), .tlb_hfence_gvma_valid(tlb_hfence_gvma_valid), .tlb_hfence_vvma_valid(tlb_hfence_vvma_valid), .tlb_satp_write(tlb_satp_write),
      .tlb_sfence_valid(tlb_sfence_valid), .trap_decision(trap_decision), .v31_br_rec_is_tb_w(v31_br_rec_is_tb_w), .v31_br_rec_ta_pc_w(v31_br_rec_ta_pc_w), .v31_s0_hk_hold_native_c(v31_s0_hk_hold_native_c),
      .v31_s0_hk_next_pc_c(v31_s0_hk_next_pc_c), .v31_s0_hk_pc_set_c(v31_s0_hk_pc_set_c), .v31_smt_hold_native_c(v31_smt_hold_native_c), .v31_smt_ic_pend_c(v31_smt_ic_pend_c), .v31_smt_ic_req_addr_c(v31_smt_ic_req_addr_c),
      .v31_smt_ic_req_valid_c(v31_smt_ic_req_valid_c), .v31_smt_itlb_owner_w(v31_smt_itlb_owner_w), .v31_ta_arch_pc_w(v31_ta_arch_pc_w), .v31_unckpt_redir_tb_w(v31_unckpt_redir_tb_w), .wfi_halt(wfi_halt),
      .xlate_active_c(xlate_active_c), .bpu_bypass_idx_c(bpu_bypass_idx_c), .bpu_upd_pop_c(bpu_upd_pop_c), .csr_pmp_or_sec_we_c(csr_pmp_or_sec_we_c), .fe_any_redir_c(fe_any_redir_c),
      .fe_cross_pg_q(fe_cross_pg_q), .fe_early_misp_hold_c(fe_early_misp_hold_c), .fe_lb_multibr_hit_c(fe_lb_multibr_hit_c), .fe_lb_replay_active_c(fe_lb_replay_active_c), .fe_lbuf_ic_req_valid_c(fe_lbuf_ic_req_valid_c),
      .fe_lbuf_pmp_any_en_c(fe_lbuf_pmp_any_en_c), .fe_lbuf_req_q(fe_lbuf_req_q), .fe_next_arch_ghr_c(fe_next_arch_ghr_c), .fe_next_arch_ghr_hi_c(fe_next_arch_ghr_hi_c), .fe_next_arch_phr_c(fe_next_arch_phr_c),
      .fe_p_cur_hit_c(fe_p_cur_hit_c), .fe_p_cur_wmask_c(fe_p_cur_wmask_c), .fe_p_lo_rvc_c(fe_p_lo_rvc_c), .fe_p_off0_c(fe_p_off0_c), .fe_p_w0_c(fe_p_w0_c),
      .fe_pkt_bits_c(fe_pkt_bits_c), .fe_pkt_fault_c(fe_pkt_fault_c), .fe_pkt_illegal_c(fe_pkt_illegal_c), .fe_pkt_lbuf_hit_c(fe_pkt_lbuf_hit_c), .fe_pkt_len_c(fe_pkt_len_c),
      .fe_pkt_miss_req_c(fe_pkt_miss_req_c), .fe_pkt_next_pc_c(fe_pkt_next_pc_c), .fe_pkt_pc_c(fe_pkt_pc_c), .fe_pkt_pmp_c(fe_pkt_pmp_c), .fe_pkt_push_count_c(fe_pkt_push_count_c),
      .fe_pkt_push_fire_c(fe_pkt_push_fire_c), .fe_pkt_push_is_branch(fe_pkt_push_is_branch), .fe_pkt_push_is_call(fe_pkt_push_is_call), .fe_pkt_push_is_ctrl(fe_pkt_push_is_ctrl), .fe_pkt_push_is_jal(fe_pkt_push_is_jal),
      .fe_pkt_push_is_jalr(fe_pkt_push_is_jalr), .fe_pkt_push_is_ret(fe_pkt_push_is_ret), .fe_pkt_push_link_pc(fe_pkt_push_link_pc), .fe_pkt_push_pred_taken(fe_pkt_push_pred_taken), .fe_pkt_push_pred_target(fe_pkt_push_pred_target),
      .fe_pkt_push_ras_pop(fe_pkt_push_ras_pop), .fe_pkt_push_ras_push(fe_pkt_push_ras_push), .fe_pkt_push_valid_c(fe_pkt_push_valid_c), .fe_pkt_xcause_c(fe_pkt_xcause_c), .fe_pmp_f1_bytes_c(fe_pmp_f1_bytes_c),
      .fe_pred_in_is_br_c(fe_pred_in_is_br_c), .fe_pred_in_is_ind_c(fe_pred_in_is_ind_c), .fe_pred_in_is_jmp_c(fe_pred_in_is_jmp_c), .fe_pred_in_is_ret_c(fe_pred_in_is_ret_c), .fe_pred_in_pc_c(fe_pred_in_pc_c),
      .fe_pred_in_q2_b1t_c(fe_pred_in_q2_b1t_c), .fe_pred_in_q2_pc_c(fe_pred_in_q2_pc_c), .fe_pred_in_q2_valid_c(fe_pred_in_q2_valid_c), .fe_pred_in_valid_c(fe_pred_in_valid_c), .fe_pred_out_btb_hit_c(fe_pred_out_btb_hit_c),
      .fe_pred_q_valid(fe_pred_q_valid), .fe_pred_upd_block_misp_c(fe_pred_upd_block_misp_c), .fe_pred_upd_ghr64_c(fe_pred_upd_ghr64_c), .fe_pred_upd_ghr_hi_c(fe_pred_upd_ghr_hi_c), .fe_pred_upd_is_br_c(fe_pred_upd_is_br_c),
      .fe_pred_upd_is_cal_c(fe_pred_upd_is_cal_c), .fe_pred_upd_is_ind_c(fe_pred_upd_is_ind_c), .fe_pred_upd_is_jmp_c(fe_pred_upd_is_jmp_c), .fe_pred_upd_is_ret_c(fe_pred_upd_is_ret_c), .fe_pred_upd_link_c(fe_pred_upd_link_c),
      .fe_pred_upd_lp_only_c(fe_pred_upd_lp_only_c), .fe_pred_upd_misp_c(fe_pred_upd_misp_c), .fe_pred_upd_pc_c(fe_pred_upd_pc_c), .fe_pred_upd_phr16_c(fe_pred_upd_phr16_c), .fe_pred_upd_skip_lp_c(fe_pred_upd_skip_lp_c),
      .fe_pred_upd_taken_c(fe_pred_upd_taken_c), .fe_pred_upd_tgt_c(fe_pred_upd_tgt_c), .fe_pred_upd_valid_c(fe_pred_upd_valid_c), .fe_q_is_jalr_c(fe_q_is_jalr_c), .fe_q_is_ret_c(fe_q_is_ret_c),
      .fe_q_xl_fault_seen_c(fe_q_xl_fault_seen_c), .fe_sec_dom_tag_c(fe_sec_dom_tag_c), .fe_spec_br2_taken_c(fe_spec_br2_taken_c), .fe_spec_br2_valid_c(fe_spec_br2_valid_c), .fe_spec_br_taken_c(fe_spec_br_taken_c),
      .fe_spec_br_valid_c(fe_spec_br_valid_c), .fe_sram_hold_miss_c(fe_sram_hold_miss_c), .fe_ta_redir_pc_c(fe_ta_redir_pc_c), .fetch_next_pc(fetch_next_pc), .fetch_pc_q(fetch_pc_q),
      .fetch_pmp_deny_c(fetch_pmp_deny_c), .fetch_req_valid_int(fetch_req_valid_int), .fetch_xl_cancel_c(fetch_xl_cancel_c), .fetch_xl_go_c(fetch_xl_go_c), .fetch_xl_htinst_q(fetch_xl_htinst_q),
      .fetch_xl_htval_q(fetch_xl_htval_q), .fetch_xl_match_c(fetch_xl_match_c), .fetch_xl_offer_c(fetch_xl_offer_c), .fetch_xl_pa_c(fetch_xl_pa_c), .fetch_xl_pbmt_c(fetch_xl_pbmt_c),
      .fetch_xl_pmp_q(fetch_xl_pmp_q), .fetch_xl_state_q(fetch_xl_state_q), .fetch_xl_tval_pc_q(fetch_xl_tval_pc_q), .fetch_xl_tval_q(fetch_xl_tval_q), .fetch_xl_tval_valid_q(fetch_xl_tval_valid_q),
      .fetch_xl_va_c(fetch_xl_va_c), .fetch_xl_want_c(fetch_xl_want_c), .ftq_cnt_q(ftq_cnt_q), .grp_in_xcause(grp_in_xcause), .ic_cpu_req(ic_cpu_req),
      .ic_cpu_req_epoch(ic_cpu_req_epoch), .ic_cpu_req_id(ic_cpu_req_id), .ic_cpu_req_valid(ic_cpu_req_valid), .ic_cpu_rsp_ready(ic_cpu_rsp_ready), .itlb_xl_req_valid(itlb_xl_req_valid),
      .leg_ic_rsp_valid(leg_ic_rsp_valid), .pmp_any_locked_c(pmp_any_locked_c), .pmp_f2_req_addr_c(pmp_f2_req_addr_c), .pmp_f2_req_bytes_c(pmp_f2_req_bytes_c), .pmp_smepmp_active_c(pmp_smepmp_active_c),
      .rob_br_pc_c(rob_br_pc_c), .want_imem_req(want_imem_req)
  );
  mosaic_predictor #(
      .XLEN           (CORE_XLEN),
      .BPU_ENTRIES    (mosaic_cfg_pkg::MOSAIC_BPU_ENTRIES),
      .BTB_ENTRIES    (mosaic_cfg_pkg::MOSAIC_BTB_ENTRIES),
      .RAS_ENTRIES    (mosaic_cfg_pkg::MOSAIC_RAS_ENTRIES),
      .ENABLE_TAGE    (1'b1),
      .WIDE_PRED      (CORE_DECODE_W >= 4),
      .MCU_PRED       (CORE_DECODE_W <= 2),
      .SYNC_PRED_SRAM (SYNC_PRED_SRAM)
  ) u_fe_pred (
      .clk               (clk),
      .rst               (rst),
      .q_pc              (fe_pred_in_pc_c),
      .q_valid           (fe_pred_in_valid_c),
      .q_is_branch       (fe_pred_in_is_br_c),
      .q_is_jump         (fe_pred_in_is_jmp_c),
      .q_is_return       (fe_pred_in_is_ret_c),
      .upd_valid         (fe_pred_upd_valid_c),
      .upd_pc            (fe_pred_upd_pc_c),
      .upd_is_branch     (fe_pred_upd_is_br_c),
      .upd_is_jump       (fe_pred_upd_is_jmp_c),
      .upd_is_call       (fe_pred_upd_is_cal_c),
      .upd_is_return     (fe_pred_upd_is_ret_c),
      .upd_taken         (fe_pred_upd_taken_c),
      .upd_target        (fe_pred_upd_tgt_c),
      .upd_has_link      (1'b1),
      .upd_link_pc       (fe_pred_upd_link_c),
      .ckpt_valid        (1'b0),
      .flush             (1'b0),
      .spec_br_valid_i   (fe_spec_br_valid_c),
      .spec_br_taken_i   (fe_spec_br_taken_c),
      .q2_valid_i        (fe_pred_in_q2_valid_c),
      .q2_pc_i           (fe_pred_in_q2_pc_c),
      .q2_br1_taken_i    (fe_pred_in_q2_b1t_c),
      .spec_br2_valid_i  (fe_spec_br2_valid_c),
      .spec_br2_taken_i  (fe_spec_br2_taken_c),
      .upd_ghr_hi_i      (fe_pred_upd_ghr_hi_c),
      .upd_skip_lp_i     (fe_pred_upd_skip_lp_c),
      .upd_lp_only_i     (fe_pred_upd_lp_only_c),
      .q2_pred_taken_o   (fe_pred_q2_taken_w),
      .q2_pred_valid_o   (fe_pred_q2_valid_w),
      .ghr_recover_i     (fetch_redir_valid || redirect_valid || !fe_bpu_en_i || br_rec_fire_c),
      .upd_ghr_i         (12'd0),
      .upd_mispred_i     (fe_pred_upd_misp_c),
      .upd_ghr32_i       (32'd0),
      .use_ghr32_i       (1'b0),
      .upd_ghr64_i       (fe_pred_upd_ghr64_c),
      .use_ghr64_i       (1'b1),
      .upd_phr16_i       (fe_pred_upd_phr16_c),
      .q_is_indir_i      (fe_pred_in_is_ind_c),
      .upd_is_indir_i    (fe_pred_upd_is_ind_c),
      .pred_taken        (fe_pred_taken_w),
      .pred_target       (fe_pred_target_w),
      .pred_redirect     (),
      .pred_btb_hit      (fe_pred_btb_hit_w),
      .pred_btb_miss     (fe_pred_btb_miss_w),
      .pred_ras_valid    (),
      .pred_ras_underflow(),
      .pred_bpu_valid    (fe_pred_bpu_valid_w),
      .ras_overflow      (fe_pred_ras_ovf_w),
      .ras_underflow     (),
      .o_spec_ghr        (fe_pred_spec_ghr12_unused_w),
      .o_spec_ghr32      (fe_pred_spec_ghr32_unused_w),
      .o_spec_ghr64      (fe_pred_spec_ghr64_w),
      .o_spec_ghr_hi     (fe_pred_spec_ghr_hi_w),
      .o_spec_phr16      (fe_pred_spec_phr16_w)
  );
  mosaic_fetch #(
      .ENABLE_PRED(1'b0)
  ) u_fetch (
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
  // topology and the rules are in rtl/core/lsu_cache/mosaic_l1_cache_path.sv's header;
  // this is the wiring.
  mosaic_l1_cache_path #(
      .IS_FETCH      (1'b1),
      .LINE_BYTES    (CORE_CACHE_LINE_BYTES),
      .SETS          (CORE_L1I_SETS),
      .WAYS          (CORE_L1I_WAYS),
      .MSHR_ENTRIES  (CORE_MSHR_ENTRIES),
      .ADDR_WIDTH    (64),
      .CPU_DATA_WIDTH(64),
      .ID_W               (CORE_REQ_ID_W),
      .EPOCH_W            (CORE_EPOCH_W),
      .L1_REG_DOUT_EN     (L1_REG_DOUT_EN),
      .USE_ICS55_HARD_SRAM(USE_ICS55_HARD_SRAM)
  ) u_icache_path (
      .clk             (clk),
      .rst             (rst),
      .en_i            (cache_en_i),
      .cpu_req_pbmt_i  (cvm_active_c ? cvm_ic_req_pbmt_c : fetch_xl_pbmt_c),
      .flush_i         (icache_flush || cvm_ic_flush_req_w),
      .flush_done      (icache_flush_done),
      .inv_valid_i     (cvm_ic_inv_valid_w),
      .inv_pa_i        (cvm_ic_inv_addr_w),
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
      .mem_req_valid_o (ic_mem_req_valid_w),
      .mem_req_ready_i (imem_req_ready && !cvm_im_dclean_hold_w),
      .mem_req_o       (ic_mem_req_w),
      .mem_req_id_o    (imem_req_id),
      .mem_req_pf_o    (),
      .mem_req_tag_o   (),
      .mem_req_cpu_o   (ic_mem_req_cpu_w),
      .mem_req_epoch_o (imem_req_epoch),
      .mem_req_pbmt_o  (),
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
      .dbg_dirty_o     (),
      .cpu_req2_valid_i(1'b0),
      .cpu_req2_ready_o(),
      .cpu_req2_i      ('0),
      .cpu_req2_id_i   ({CORE_REQ_ID_W{1'b0}}),
      .cpu_req2_epoch_i({CORE_EPOCH_W{1'b0}}),
      .cpu_req2_pbmt_i (2'd0),
      .cpu_rsp2_valid_o(),
      .cpu_rsp2_ready_i(1'b1),
      .cpu_rsp2_o      (),
      .cpu_rsp2_id_o   (),
      .cpu_rsp2_epoch_o(),
      .cpu_rsp2_line_valid_o(),
      .cpu_rsp2_line_o (),
      .cpu_rsp2_line_pa_o(),
      .o_st_wr_valid   (),
      .o_st_wr_pa      (),
      .o_st_wr_all     (),
      .o_snoop_busy_o  (),
      .o_coh_cmo_valid (),
      .o_coh_cmo_op    (),
      .o_coh_cmo_pa    (),
      .coh_cmo_ready_i (1'b1),
      .o_inv_busy_o    (ic_inv_busy_w),
      .cpu_rsp_line_way_o     (ic_cpu_rsp_line_way_w),
      .o_ic_refill_beat_valid (ic_refill_beat_valid_w),
      .o_ic_refill_beat_idx   (ic_refill_beat_idx_w),
      .o_ic_refill_line_idx   (ic_refill_line_idx_w),
      .o_ic_refill_beat_data  (ic_refill_beat_data_w),
      .o_ic_inv_hit_valid     (ic_inv_hit_valid_w),
      .o_ic_inv_hit_line_idx  (ic_inv_hit_line_idx_w)
  );
  assign imem_req_valid = ic_mem_req_valid_w && !cvm_im_dclean_hold_w;
  assign imem_req       = ic_mem_req_w;

  logic                              cvm_fus_en_c;
  mosaic_core_decode_group #(
      .VEC_ENABLE(VEC_ENABLE), .ENABLE_W22_CSRS(ENABLE_W22_CSRS), .CORE_FUSION_2TO1(CORE_FUSION_2TO1), .FE_PREFUS_W(FE_PREFUS_W), .CORE_UVRF_EN(CORE_UVRF_EN)
  ) u_decode_group (
      .chimera_inj_en_i(chimera_inj_en_i), .csr_priv(csr_priv), .csr_scfg_chimera(csr_scfg_chimera), .csr_uchimera_handler(csr_uchimera_handler), .csr_v(csr_v),
      .cvm_active_c(cvm_active_c), .cvm_active_omni_cfg_w(cvm_active_omni_cfg_w), .cvm_drain_for_hold_c(cvm_drain_for_hold_c), .cvm_inj_has_uexit_w(cvm_inj_has_uexit_w), .dbuf_hold(dbuf_hold),
      .dbuf_occupancy(dbuf_occupancy), .dbuf_purge(dbuf_purge), .dbuf_room(dbuf_room), .eff_chimera_inj_count_c(eff_chimera_inj_count_c), .eff_chimera_inj_en_c(eff_chimera_inj_en_c),
      .eff_chimera_inj_valid_c(eff_chimera_inj_valid_c), .ext_admit_hold_i(ext_admit_hold_i), .fe_fast_fetch_en_i(fe_fast_fetch_en_i), .fe_pkt_bits_c(fe_pkt_bits_c), .fe_pkt_fault_c(fe_pkt_fault_c),
      .fe_pkt_illegal_c(fe_pkt_illegal_c), .fe_pkt_len_c(fe_pkt_len_c), .fe_pkt_pc_c(fe_pkt_pc_c), .fe_pkt_pmp_c(fe_pkt_pmp_c), .fe_pkt_push_fire_c(fe_pkt_push_fire_c),
      .fe_pkt_xcause_c(fe_pkt_xcause_c), .fetch_deliv_bits(fetch_deliv_bits), .fetch_next_pc(fetch_next_pc), .fetch_out_fault(fetch_out_fault), .fetch_out_illegal(fetch_out_illegal),
      .fetch_out_len(fetch_out_len), .fetch_out_pc(fetch_out_pc), .fetch_out_valid(fetch_out_valid), .fetch_pmp_deny_c(fetch_pmp_deny_c), .fetch_rsp_live(fetch_rsp_live),
      .fetch_xl_offer_c(fetch_xl_offer_c), .fus_iq_push_count(fus_iq_push_count), .grp_cnt_q(grp_cnt_q), .grp_in_xcause(grp_in_xcause), .grp_lane_bits_q(grp_lane_bits_q),
      .grp_lane_fault_q(grp_lane_fault_q), .grp_lane_illegal_q(grp_lane_illegal_q), .grp_lane_len_q(grp_lane_len_q), .grp_lane_pc_q(grp_lane_pc_q), .grp_lane_pmp_q(grp_lane_pmp_q),
      .grp_lane_xcause_q(grp_lane_xcause_q), .v31_smt_coissue_cnt_c(v31_smt_coissue_cnt_c), .v31_smt_coissue_valid_c(v31_smt_coissue_valid_c), .chimera_inj_ready_o(chimera_inj_ready_o), .cvm_ext_rat_en_c(cvm_ext_rat_en_c),
      .cvm_fus_en_c(cvm_fus_en_c), .cvm_overlay_fp_vec_c(cvm_overlay_fp_vec_c), .fetch_out_ready(fetch_out_ready), .grp_can_accept(grp_can_accept), .grp_ctl(grp_ctl),
      .grp_in_bits(grp_in_bits), .grp_in_fault(grp_in_fault), .grp_in_illegal(grp_in_illegal), .grp_in_len(grp_in_len), .grp_in_pc(grp_in_pc),
      .grp_in_pmp(grp_in_pmp), .grp_lane_bits(grp_lane_bits), .grp_lane_fault(grp_lane_fault), .grp_lane_illegal(grp_lane_illegal), .grp_lane_len(grp_lane_len),
      .grp_lane_pc(grp_lane_pc), .grp_lane_pmp(grp_lane_pmp), .grp_prov_cnt(grp_prov_cnt), .grp_push_fire(grp_push_fire), .grp_take(grp_take),
      .iq_push_count(iq_push_count), .iq_push_valid(iq_push_valid), .uexit_hw_en_c(uexit_hw_en_c)
  );
  mosaic_core_fe_fusion_iq #(
      .ICG_EN(ICG_EN), .ENABLE_AUX6_RENAME(ENABLE_AUX6_RENAME), .POD_DONOR_CAPABLE(POD_DONOR_CAPABLE), .CORE_HART_ID(CORE_HART_ID), .CORE_BR_EXEC_RECOVER(CORE_BR_EXEC_RECOVER),
      .CORE_FUSION_2TO1(CORE_FUSION_2TO1), .FE_PREFUS_W(FE_PREFUS_W), .FE_PREFUS_CNT_W(FE_PREFUS_CNT_W), .FE_PREFUS_IDX_W(FE_PREFUS_IDX_W), .CORE_QMAP_OBS_W(CORE_QMAP_OBS_W),
      .CORE_QMAP_OBS_N(CORE_QMAP_OBS_N), .CORE_BR_CKPTS(CORE_BR_CKPTS), .CORE_BR_CKPT_W(CORE_BR_CKPT_W), .CORE_BR_CKPT_N(CORE_BR_CKPT_N), .CORE_UVRF_EN(CORE_UVRF_EN),
      .CORE_PIPE_RENAME(CORE_PIPE_RENAME), .FE_PFIFO_N(FE_PFIFO_N), .FE_PFIFO_PTR_W(FE_PFIFO_PTR_W), .FE_PFIFO_CNT_W(FE_PFIFO_CNT_W), .CORE_BOT_N(CORE_BOT_N),
      .CORE_BOT_W(CORE_BOT_W), .CORE_BOT_CNT_W(CORE_BOT_CNT_W), .CORE_MBR_N(CORE_MBR_N), .CORE_MBR_W(CORE_MBR_W), .CORE_MBR_CNT_W(CORE_MBR_CNT_W),
      .BPU_UPDQ_N(BPU_UPDQ_N), .BPU_UPDQ_PTR_W(BPU_UPDQ_PTR_W), .BPU_UPDQ_CNT_W(BPU_UPDQ_CNT_W)
  ) u_fe_fusion_iq (
      .alloc_rd_w(alloc_rd_w), .amo_busy(amo_busy), .aux6_alloc_stall_c(aux6_alloc_stall_c), .bpu_bypass_idx_c(bpu_bypass_idx_c), .bpu_upd_pop_c(bpu_upd_pop_c),
      .br_inflight(br_inflight), .br_rec_younger_mask_c(br_rec_younger_mask_c), .c_redir_gen(c_redir_gen), .c_redir_idx(c_redir_idx), .c_redir_pc(c_redir_pc),
      .c_redir_taken(c_redir_taken), .c_redir_valid(c_redir_valid), .call_native_commit_fire_c(call_native_commit_fire_c), .cas_rsp(cas_rsp), .cas_rsp_data_hi(cas_rsp_data_hi),
      .cas_rsp_is_q(cas_rsp_is_q), .cas_rsp_ready(cas_rsp_ready), .cas_rsp_valid(cas_rsp_valid), .cfi_lpe_en_eff_c(cfi_lpe_en_eff_c), .chimera_inj_en_i(chimera_inj_en_i),
      .chimera_ret_commit_fire_c(chimera_ret_commit_fire_c), .clk(clk), .csr_scfg_chimera(csr_scfg_chimera), .cvm_active_c(cvm_active_c), .cvm_bot_bpu_pc_w(cvm_bot_bpu_pc_w),
      .cvm_bot_is_cvm_w(cvm_bot_is_cvm_w), .cvm_dbuf_from_bridge_w(cvm_dbuf_from_bridge_w), .cvm_dbuf_is_call_native_w(cvm_dbuf_is_call_native_w), .cvm_dbuf_reg_ext_w(cvm_dbuf_reg_ext_w), .cvm_dbuf_uv_up_w(cvm_dbuf_uv_up_w),
      .cvm_enter_pulse_w(cvm_enter_pulse_w), .cvm_exit_pulse_w(cvm_exit_pulse_w), .cvm_fus_en_c(cvm_fus_en_c), .cvm_fus_no_mem_w(cvm_fus_no_mem_w), .cvm_inj_bpu_pc21_w(cvm_inj_bpu_pc21_w),
      .cvm_inj_is_call_w(cvm_inj_is_call_w), .cvm_inj_is_ret_w(cvm_inj_is_ret_w), .cvm_inj_pred_taken_w(cvm_inj_pred_taken_w), .cvm_inj_pred_target_w(cvm_inj_pred_target_w), .cvm_iq_out_is_call_native_w(cvm_iq_out_is_call_native_w),
      .cvm_iq_out_reg_ext_w(cvm_iq_out_reg_ext_w), .cvm_iq_out_uv_up_w(cvm_iq_out_uv_up_w), .cvm_smc_replay_pend_w(cvm_smc_replay_pend_w), .cvm_sras_link_w(cvm_sras_link_w), .cvm_sras_pop_w(cvm_sras_pop_w),
      .cvm_sras_push_w(cvm_sras_push_w), .dbuf_pop_count(dbuf_pop_count), .dbuf_purge(dbuf_purge), .desc_wr_gen(desc_wr_gen), .desc_wr_index(desc_wr_index),
      .desc_wr_reg_we(desc_wr_reg_we), .desc_wr_tag(desc_wr_tag), .desc_wr_valid(desc_wr_valid), .disp_mem2_br_taken(disp_mem2_br_taken), .disp_mem2_br_valid(disp_mem2_br_valid),
      .disp_mem2_data(disp_mem2_data), .disp_mem2_id(disp_mem2_id), .disp_mem2_is_store(disp_mem2_is_store), .disp_mem2_ready(disp_mem2_ready), .disp_mem2_valid(disp_mem2_valid),
      .disp_mem3_br_taken(disp_mem3_br_taken), .disp_mem3_br_valid(disp_mem3_br_valid), .disp_mem3_data(disp_mem3_data), .disp_mem3_id(disp_mem3_id), .disp_mem3_is_store(disp_mem3_is_store),
      .disp_mem3_ready(disp_mem3_ready), .disp_mem3_valid(disp_mem3_valid), .disp_mem_br_taken(disp_mem_br_taken), .disp_mem_br_valid(disp_mem_br_valid), .disp_mem_data(disp_mem_data),
      .disp_mem_id(disp_mem_id), .disp_mem_is_store(disp_mem_is_store), .disp_mem_ready(disp_mem_ready), .disp_mem_valid(disp_mem_valid), .disp_store2_faults(disp_store2_faults),
      .disp_store3_faults(disp_store3_faults), .disp_store_faults(disp_store_faults), .eff_chimera_inj_bits_c(eff_chimera_inj_bits_c), .eff_chimera_inj_count_c(eff_chimera_inj_count_c), .eff_chimera_inj_ctl_c(eff_chimera_inj_ctl_c),
      .eff_chimera_inj_en_c(eff_chimera_inj_en_c), .eff_chimera_inj_len_c(eff_chimera_inj_len_c), .eff_chimera_inj_pc_c(eff_chimera_inj_pc_c), .fab_alloc_bank(fab_alloc_bank), .fe_bpu_en_i(fe_bpu_en_i),
      .fe_fast_fetch_en_i(fe_fast_fetch_en_i), .fe_lb_multibr_hit_c(fe_lb_multibr_hit_c), .fe_lb_replay_active_c(fe_lb_replay_active_c), .fe_next_arch_ghr_c(fe_next_arch_ghr_c), .fe_next_arch_ghr_hi_c(fe_next_arch_ghr_hi_c),
      .fe_next_arch_phr_c(fe_next_arch_phr_c), .fe_pkt_fault_c(fe_pkt_fault_c), .fe_pkt_lbuf_hit_c(fe_pkt_lbuf_hit_c), .fe_pkt_len_c(fe_pkt_len_c), .fe_pkt_miss_req_c(fe_pkt_miss_req_c),
      .fe_pkt_next_pc_c(fe_pkt_next_pc_c), .fe_pkt_pc_c(fe_pkt_pc_c), .fe_pkt_pmp_c(fe_pkt_pmp_c), .fe_pkt_push_count_c(fe_pkt_push_count_c), .fe_pkt_push_fire_c(fe_pkt_push_fire_c),
      .fe_pkt_push_is_branch(fe_pkt_push_is_branch), .fe_pkt_push_is_call(fe_pkt_push_is_call), .fe_pkt_push_is_ctrl(fe_pkt_push_is_ctrl), .fe_pkt_push_is_jal(fe_pkt_push_is_jal), .fe_pkt_push_is_jalr(fe_pkt_push_is_jalr),
      .fe_pkt_push_is_ret(fe_pkt_push_is_ret), .fe_pkt_push_link_pc(fe_pkt_push_link_pc), .fe_pkt_push_pred_taken(fe_pkt_push_pred_taken), .fe_pkt_push_pred_target(fe_pkt_push_pred_target), .fe_pkt_push_ras_pop(fe_pkt_push_ras_pop),
      .fe_pkt_push_ras_push(fe_pkt_push_ras_push), .fe_policy_eff_c(fe_policy_eff_c), .fe_pred_spec_ghr64_w(fe_pred_spec_ghr64_w), .fe_pred_spec_ghr_hi_w(fe_pred_spec_ghr_hi_w), .fe_pred_spec_phr16_w(fe_pred_spec_phr16_w),
      .fe_pred_upd_block_misp_c(fe_pred_upd_block_misp_c), .fe_pred_upd_valid_c(fe_pred_upd_valid_c), .fetch_redir_valid(fetch_redir_valid), .fus_defuse_redir_c(fus_defuse_redir_c), .grp_ctl(grp_ctl),
      .grp_in_bits(grp_in_bits), .grp_in_fault(grp_in_fault), .grp_in_illegal(grp_in_illegal), .grp_in_len(grp_in_len), .grp_in_pc(grp_in_pc),
      .grp_in_pmp(grp_in_pmp), .grp_in_xcause(grp_in_xcause), .grp_lane_bits(grp_lane_bits), .grp_lane_fault(grp_lane_fault), .grp_lane_illegal(grp_lane_illegal),
      .grp_lane_len(grp_lane_len), .grp_lane_pc(grp_lane_pc), .grp_lane_pmp(grp_lane_pmp), .grp_prov_cnt(grp_prov_cnt), .grp_push_fire(grp_push_fire),
      .grp_take(grp_take), .ic_cpu_req_ready(ic_cpu_req_ready), .iq_push_count(iq_push_count), .iq_push_valid(iq_push_valid), .lq_result2_data(lq_result2_data),
      .lq_result2_fault(lq_result2_fault), .lq_result2_id(lq_result2_id), .lq_result2_valid(lq_result2_valid), .lq_result_data(lq_result_data), .lq_result_fault(lq_result_fault),
      .lq_result_id(lq_result_id), .lq_result_valid(lq_result_valid), .lsu_wb_ready(lsu_wb_ready), .mir_rest_active_c(mir_rest_active_c), .o_dbg_spec_map(o_dbg_spec_map),
      .pod_donor_master_en_i(pod_donor_master_en_i), .recovering(recovering), .redirect_valid(redirect_valid), .ren2_alloc_accepted(ren2_alloc_accepted), .ren2_alloc_exhausted(ren2_alloc_exhausted),
      .ren2_alloc_is_x0(ren2_alloc_is_x0), .ren2_alloc_new_valid(ren2_alloc_new_valid), .ren2_alloc_squashed(ren2_alloc_squashed), .ren2_new_gen(ren2_new_gen), .ren2_new_tag(ren2_new_tag),
      .ren2_rs_bypass(ren2_rs_bypass), .ren2_rs_gen(ren2_rs_gen), .ren2_rs_is_x0(ren2_rs_is_x0), .ren2_rs_tag(ren2_rs_tag), .ren_alloc_is_fp(ren_alloc_is_fp),
      .ren_alloc_req(ren_alloc_req), .ren_commit_gen(ren_commit_gen), .ren_commit_is_fp(ren_commit_is_fp), .ren_commit_rd(ren_commit_rd), .ren_commit_tag(ren_commit_tag),
      .ren_commit_valid(ren_commit_valid), .ren_flush_restore(ren_flush_restore), .ren_free_count(ren_free_count), .ren_gen_valid(ren_gen_valid), .ren_journal_free_count(ren_journal_free_count),
      .ren_rs_addr(ren_rs_addr), .ren_rs_is_fp(ren_rs_is_fp), .ren_squash(ren_squash), .ren_wb1_acc_from_ren(ren_wb1_acc_from_ren), .ren_wb1_dup_from_ren(ren_wb1_dup_from_ren),
      .ren_wb1_gen(ren_wb1_gen), .ren_wb1_stale_from_ren(ren_wb1_stale_from_ren), .ren_wb1_tag(ren_wb1_tag), .ren_wb1_valid(ren_wb1_valid), .ren_wb_acc_from_ren(ren_wb_acc_from_ren),
      .ren_wb_dup_from_ren(ren_wb_dup_from_ren), .ren_wb_gen(ren_wb_gen), .ren_wb_stale_from_ren(ren_wb_stale_from_ren), .ren_wb_tag(ren_wb_tag), .ren_wb_valid(ren_wb_valid),
      .ren_wbx_acc_from_ren(ren_wbx_acc_from_ren), .ren_wbx_dup_from_ren(ren_wbx_dup_from_ren), .ren_wbx_gen(ren_wbx_gen), .ren_wbx_stale_from_ren(ren_wbx_stale_from_ren), .ren_wbx_tag(ren_wbx_tag),
      .ren_wbx_valid(ren_wbx_valid), .rob_alloc_gen(rob_alloc_gen), .rob_alloc_num_uops(rob_alloc_num_uops), .rob_alloc_tag(rob_alloc_tag), .rob_alloc_valid(rob_alloc_valid),
      .rob_br_pc_c(rob_br_pc_c), .rob_dst2_gen_q(rob_dst2_gen_q), .rob_dst2_rd_q(rob_dst2_rd_q), .rob_dst2_tag_q(rob_dst2_tag_q), .rob_dst2_v_q(rob_dst2_v_q),
      .rob_flush_pulse(rob_flush_pulse), .rob_head_gen(rob_head_gen), .rob_head_index(rob_head_index), .rob_head_replay_c(rob_head_replay_c), .rob_head_valid(rob_head_valid),
      .rob_rd_ext_q(rob_rd_ext_q), .rob_retire_ack(rob_retire_ack), .rob_slot_gen_q(rob_slot_gen_q), .rst(rst), .trap_decision(trap_decision),
      .uc_fus_any_live_c(uc_fus_any_live_c), .unconv_lt_en_i(unconv_lt_en_i), .uv_f89_stall_c(uv_f89_stall_c), .uv_free_count_w(uv_free_count_w), .uv_free_mask_w(uv_free_mask_w),
      .uv_keep32_stall_c(uv_keep32_stall_c), .uv_mir_drain_stall_c(uv_mir_drain_stall_c), .uv_tag_gen_q(uv_tag_gen_q), .v31_br_rec_is_tb_w(v31_br_rec_is_tb_w), .v31_s0_hk_trim_cnt_c(v31_s0_hk_trim_cnt_c),
      .v31_s0_hk_trim_valid_c(v31_s0_hk_trim_valid_c), .v31_s0_hook_en_w(v31_s0_hook_en_w), .v31_smt_coissue_bits_c(v31_smt_coissue_bits_c), .v31_smt_coissue_ctl_c(v31_smt_coissue_ctl_c), .v31_smt_coissue_len_c(v31_smt_coissue_len_c),
      .v31_smt_coissue_pc_c(v31_smt_coissue_pc_c), .v31_smt_coissue_valid_c(v31_smt_coissue_valid_c), .vec_block(vec_block), .vec_index_q(vec_index_q), .vec_valid_q(vec_valid_q),
      .vec_viq_live_c(vec_viq_live_c), .vec_viq_rob_idx_c(vec_viq_rob_idx_c), .wfi_halt(wfi_halt), .wfi_inflight_q(wfi_inflight_q), .bot_alloc_n_c(bot_alloc_n_c),
      .bot_alloc_take_c(bot_alloc_take_c), .bot_bpu_trained_q(bot_bpu_trained_q), .bot_cnt_q(bot_cnt_q), .bot_ghr_hi_q(bot_ghr_hi_q), .bot_ghr_q(bot_ghr_q),
      .bot_head_q(bot_head_q), .bot_is_branch_q(bot_is_branch_q), .bot_is_call_q(bot_is_call_q), .bot_is_jal_q(bot_is_jal_q), .bot_is_jalr_q(bot_is_jalr_q),
      .bot_is_ret_q(bot_is_ret_q), .bot_len_q(bot_len_q), .bot_misp_q(bot_misp_q), .bot_phr_q(bot_phr_q), .bot_pred_taken_q(bot_pred_taken_q),
      .bot_recovered_q(bot_recovered_q), .bot_res_taken_q(bot_res_taken_q), .bot_res_valid_q(bot_res_valid_q), .bot_tail_q(bot_tail_q), .bot_target_q(bot_target_q),
      .bpu_misp_upd_ghr64_q(bpu_misp_upd_ghr64_q), .bpu_misp_upd_ghr_hi_q(bpu_misp_upd_ghr_hi_q), .bpu_misp_upd_is_br_q(bpu_misp_upd_is_br_q), .bpu_misp_upd_is_cal_q(bpu_misp_upd_is_cal_q), .bpu_misp_upd_is_ind_q(bpu_misp_upd_is_ind_q),
      .bpu_misp_upd_is_jmp_q(bpu_misp_upd_is_jmp_q), .bpu_misp_upd_is_ret_q(bpu_misp_upd_is_ret_q), .bpu_misp_upd_len_q(bpu_misp_upd_len_q), .bpu_misp_upd_pc_q(bpu_misp_upd_pc_q), .bpu_misp_upd_phr16_q(bpu_misp_upd_phr16_q),
      .bpu_misp_upd_taken_q(bpu_misp_upd_taken_q), .bpu_misp_upd_tgt_q(bpu_misp_upd_tgt_q), .bpu_misp_upd_v_q(bpu_misp_upd_v_q), .bpu_upd_cnt_q(bpu_upd_cnt_q), .bpu_upd_ghr64_q(bpu_upd_ghr64_q),
      .bpu_upd_ghr_hi_q(bpu_upd_ghr_hi_q), .bpu_upd_head_q(bpu_upd_head_q), .bpu_upd_is_br_q(bpu_upd_is_br_q), .bpu_upd_is_cal_q(bpu_upd_is_cal_q), .bpu_upd_is_ind_q(bpu_upd_is_ind_q),
      .bpu_upd_is_jmp_q(bpu_upd_is_jmp_q), .bpu_upd_is_ret_q(bpu_upd_is_ret_q), .bpu_upd_len_q(bpu_upd_len_q), .bpu_upd_lp_only_q(bpu_upd_lp_only_q), .bpu_upd_misp_q(bpu_upd_misp_q),
      .bpu_upd_pc_q(bpu_upd_pc_q), .bpu_upd_phr16_q(bpu_upd_phr16_q), .bpu_upd_taken_q(bpu_upd_taken_q), .bpu_upd_tgt_q(bpu_upd_tgt_q), .br_ckpt_id_flat_c(br_ckpt_id_flat_c),
      .br_ckpt_misp_dist_c(br_ckpt_misp_dist_c), .br_ckpt_misp_found_c(br_ckpt_misp_found_c), .br_ckpt_misp_idx_c(br_ckpt_misp_idx_c), .br_ckpt_pc_bit_q(br_ckpt_pc_bit_q), .br_ckpt_take_c(br_ckpt_take_c),
      .br_ckpt_valid_q(br_ckpt_valid_q), .br_rec_fire_c(br_rec_fire_c), .br_rec_id_c(br_rec_id_c), .br_rec_idx_c(br_rec_idx_c), .br_rec_keep_cnt_c(br_rec_keep_cnt_c),
      .br_rec_tgt_c(br_rec_tgt_c), .cas_q_any_live_q(cas_q_any_live_q), .cas_q_hi_rob_gen_q(cas_q_hi_rob_gen_q), .cas_q_hi_rob_idx_q(cas_q_hi_rob_idx_q), .cas_q_hi_wb_ev(cas_q_hi_wb_ev),
      .cas_q_hi_wb_pend_q(cas_q_hi_wb_pend_q), .cas_q_rs2_q(cas_q_rs2_q), .dbuf_bits(dbuf_bits), .dbuf_ctl(dbuf_ctl), .dbuf_ctl_disp(dbuf_ctl_disp),
      .dbuf_hold(dbuf_hold), .dbuf_is_call_native_c(dbuf_is_call_native_c), .dbuf_is_chimera_ret_c(dbuf_is_chimera_ret_c), .dbuf_is_swap_c(dbuf_is_swap_c), .dbuf_len(dbuf_len),
      .dbuf_mv_elim_c(dbuf_mv_elim_c), .dbuf_occupancy(dbuf_occupancy), .dbuf_pc(dbuf_pc), .dbuf_room(dbuf_room), .dbuf_valid(dbuf_valid),
      .dbuf_valid_disp(dbuf_valid_disp), .dbuf_zero_elim_c(dbuf_zero_elim_c), .desc_wr_gen_eff(desc_wr_gen_eff), .desc_wr_reg_we_eff(desc_wr_reg_we_eff), .desc_wr_tag_eff(desc_wr_tag_eff),
      .fe_arch_ghr_hi_q(fe_arch_ghr_hi_q), .fe_arch_ghr_q(fe_arch_ghr_q), .fe_arch_phr_q(fe_arch_phr_q), .fe_cmt_ctrl_idx_c(fe_cmt_ctrl_idx_c), .fe_cmt_ctrl_misp_c(fe_cmt_ctrl_misp_c),
      .fe_cmt_ctrl_pc_c(fe_cmt_ctrl_pc_c), .fe_cmt_ctrl_valid_c(fe_cmt_ctrl_valid_c), .fe_consumed_raw_cnt_c(fe_consumed_raw_cnt_c), .fe_eff_next_pc_c(fe_eff_next_pc_c), .fe_head0_is_ctrl_c(fe_head0_is_ctrl_c),
      .fe_head0_res_ready_c(fe_head0_res_ready_c), .fe_head0_unrec_misp_c(fe_head0_unrec_misp_c), .fe_head0_wait_res_c(fe_head0_wait_res_c), .fe_head_is_ctrl_c(fe_head_is_ctrl_c), .fe_head_mispred_c(fe_head_mispred_c),
      .fe_head_res_ready_c(fe_head_res_ready_c), .fe_head_unrec_misp_c(fe_head_unrec_misp_c), .fe_pf_cnt_q(fe_pf_cnt_q), .fe_pf_enq_n_c(fe_pf_enq_n_c), .fe_pf_head_q(fe_pf_head_q),
      .fe_pf_rd_taken_c(fe_pf_rd_taken_c), .fe_pf_rd_target_c(fe_pf_rd_target_c), .fe_pf_tail_q(fe_pf_tail_q), .fe_rob_bot_idx_q(fe_rob_bot_idx_q), .fe_rob_is_ctrl_q(fe_rob_is_ctrl_q),
      .fe_sras_mem_q(fe_sras_mem_q), .fe_sras_ovf_q(fe_sras_ovf_q), .fe_sras_sp_q(fe_sras_sp_q), .fe_unckpt_misp_idx_q(fe_unckpt_misp_idx_q), .fe_unckpt_misp_valid_q(fe_unckpt_misp_valid_q),
      .fus_inhibit_cnt_q(fus_inhibit_cnt_q), .fus_iq_push_count(fus_iq_push_count), .grp_cnt_q(grp_cnt_q), .grp_lane_bits_q(grp_lane_bits_q), .grp_lane_fault_q(grp_lane_fault_q),
      .grp_lane_illegal_q(grp_lane_illegal_q), .grp_lane_len_q(grp_lane_len_q), .grp_lane_pc_q(grp_lane_pc_q), .grp_lane_pmp_q(grp_lane_pmp_q), .grp_lane_xcause_q(grp_lane_xcause_q),
      .iq_in_ctl(iq_in_ctl), .iq_in_len(iq_in_len), .iq_in_pc(iq_in_pc), .iq_out_valid(iq_out_valid), .iq_pop_count(iq_pop_count),
      .iq_push_ready_raw(iq_push_ready_raw), .o_fe_br_mispred_ctr(o_fe_br_mispred_ctr), .o_fe_br_total_ctr(o_fe_br_total_ctr), .o_fe_dual_push_ctr(o_fe_dual_push_ctr), .o_fe_empty_cyc_ctr(o_fe_empty_cyc_ctr),
      .o_fe_fbuf_hit_ctr(o_fe_fbuf_hit_ctr), .o_fe_fbuf_miss_ctr(o_fe_fbuf_miss_ctr), .o_fe_fus_ext_ctr(o_fe_fus_ext_ctr), .o_fe_lb_multibr_hit_ctr(o_fe_lb_multibr_hit_ctr), .qmap_iq_obs_bits(qmap_iq_obs_bits),
      .qmap_iq_obs_ctl(qmap_iq_obs_ctl), .qmap_iq_obs_len(qmap_iq_obs_len), .qmap_iq_obs_pc(qmap_iq_obs_pc), .qmap_iq_obs_valid(qmap_iq_obs_valid), .r1_cnt_q(r1_cnt_q),
      .r1_fire_c(r1_fire_c), .r1_valid_q(r1_valid_q), .r2_ready_c(r2_ready_c), .ren2_alloc_is_fp(ren2_alloc_is_fp), .ren2_alloc_mv_en(ren2_alloc_mv_en),
      .ren2_alloc_mv_src(ren2_alloc_mv_src), .ren2_alloc_rd(ren2_alloc_rd), .ren2_alloc_rd_ext(ren2_alloc_rd_ext), .ren2_alloc_req(ren2_alloc_req), .ren2_alloc_zero_idiom(ren2_alloc_zero_idiom),
      .ren2_bias_bank(ren2_bias_bank), .ren2_br_ckpt_id(ren2_br_ckpt_id), .ren2_br_ckpt_take(ren2_br_ckpt_take), .ren2_commit_gen(ren2_commit_gen), .ren2_commit_is_fp(ren2_commit_is_fp),
      .ren2_commit_rd(ren2_commit_rd), .ren2_commit_rd_ext(ren2_commit_rd_ext), .ren2_commit_swap_x2_e6_c(ren2_commit_swap_x2_e6_c), .ren2_commit_tag(ren2_commit_tag), .ren2_commit_valid(ren2_commit_valid),
      .ren2_rs_addr(ren2_rs_addr), .ren2_rs_addr_ext(ren2_rs_addr_ext), .ren2_rs_is_fp(ren2_rs_is_fp), .ren2_swap_x2_e6_c(ren2_swap_x2_e6_c), .ren_alloc_accepted(ren_alloc_accepted),
      .ren_alloc_exhausted(ren_alloc_exhausted), .ren_alloc_is_x0(ren_alloc_is_x0), .ren_alloc_new_valid(ren_alloc_new_valid), .ren_alloc_squashed(ren_alloc_squashed), .ren_dst2_gen(ren_dst2_gen),
      .ren_dst2_tag(ren_dst2_tag), .ren_new_gen(ren_new_gen), .ren_new_tag(ren_new_tag), .ren_new_tag_disp(ren_new_tag_disp), .ren_rs_bypass(ren_rs_bypass),
      .ren_rs_gen(ren_rs_gen), .ren_rs_is_x0(ren_rs_is_x0), .ren_rs_tag(ren_rs_tag), .ren_wb1_accepted(ren_wb1_accepted), .ren_wb1_duplicate(ren_wb1_duplicate),
      .ren_wb1_stale(ren_wb1_stale), .ren_wb1_valid_to_ren(ren_wb1_valid_to_ren), .ren_wb_accepted(ren_wb_accepted), .ren_wb_duplicate(ren_wb_duplicate), .ren_wb_stale(ren_wb_stale),
      .ren_wb_valid_to_ren(ren_wb_valid_to_ren), .ren_wbx_accepted(ren_wbx_accepted), .ren_wbx_duplicate(ren_wbx_duplicate), .ren_wbx_stale(ren_wbx_stale), .ren_wbx_valid_to_ren(ren_wbx_valid_to_ren),
      .rob_alloc_num_uops_eff(rob_alloc_num_uops_eff), .rob_alloc_tag_eff(rob_alloc_tag_eff), .rob_mv_elim_q(rob_mv_elim_q), .rob_zero_elim_q(rob_zero_elim_q)
  );
  mosaic_rename #(
      .LANES(CORE_REN_ALLOC_N),
      .COMMIT_LANES(CORE_REN_RET_N),
      .EXTRA_WB(CORE_EXTRA_WB),
      .NUM_BR_CKPT(CORE_BR_CKPTS),
      .PIPE_RENAME(CORE_PIPE_RENAME),
      .NUM_THREADS(CORE_NUM_THREADS),
      .EXT_ARCH_REGS(CORE_EXT_ARCH_REGS)
  ) u_rename (
      .clk              (clk),
      .rst              (rst),
      .s1_fire_i        (CORE_PIPE_RENAME ? r1_fire_c  : 1'b1),
      .s2_ready_i       (CORE_PIPE_RENAME ? r2_ready_c : 1'b1),
      .alloc_req        (ren2_alloc_req),
      .alloc_rd         (ren2_alloc_rd),
      .alloc_is_fp      (ren2_alloc_is_fp),
      .alloc_accepted   (ren2_alloc_accepted),
      .alloc_exhausted  (ren2_alloc_exhausted),
      .alloc_squashed   (ren2_alloc_squashed),
      .alloc_is_x0      (ren2_alloc_is_x0),
      .alloc_new_valid  (ren2_alloc_new_valid),
      .alloc_new_tag    (ren2_new_tag),
      .alloc_new_gen    (ren2_new_gen),
      .alloc_old_valid  (),
      .alloc_old_tag    (),
      .alloc_old_gen    (),
      .alloc_bias_en       (fab_dyn_bank),
      .alloc_bias_bank     (ren2_bias_bank),
      .alloc_bias_mod_en_i (fe_fast_fetch_en_i),
      .alloc_zero_idiom_i  (ren2_alloc_zero_idiom),
      .alloc_mv_en_i       (ren2_alloc_mv_en),
      .alloc_mv_src_i      (ren2_alloc_mv_src),
      .rs_addr          (ren2_rs_addr),
      .rs_is_fp         (ren2_rs_is_fp),
      .rs_is_x0         (ren2_rs_is_x0),
      .rs_ready         (),
      .rs_bypass        (ren2_rs_bypass),
      .rs_tag           (ren2_rs_tag),
      .rs_gen           (ren2_rs_gen),
      .wb_valid         (ren_wb_valid_to_ren),
      .wb_tag           (ren_wb_tag),
      .wb_gen           (ren_wb_gen),
      .wb_accepted      (ren_wb_acc_from_ren),
      .wb_stale         (ren_wb_stale_from_ren),
      .wb_duplicate     (ren_wb_dup_from_ren),
      .wb1_valid        (ren_wb1_valid_to_ren),
      .wb1_tag          (ren_wb1_tag),
      .wb1_gen          (ren_wb1_gen),
      .wb1_accepted     (ren_wb1_acc_from_ren),
      .wb1_stale        (ren_wb1_stale_from_ren),
      .wb1_duplicate    (ren_wb1_dup_from_ren),
      .wbx_valid        (ren_wbx_valid_to_ren),
      .wbx_tag          (ren_wbx_tag),
      .wbx_gen          (ren_wbx_gen),
      .wbx_accepted     (ren_wbx_acc_from_ren),
      .wbx_stale        (ren_wbx_stale_from_ren),
      .wbx_duplicate    (ren_wbx_dup_from_ren),
      .free_valid       (1'b0),
      .free_tag         ({CORE_TAG_W{1'b0}}),
      .free_gen         ({CORE_IGEN_W{1'b0}}),
      .free_accepted    (),
      .free_stale       (),
      .free_double      (),
      .commit_valid     (ren2_commit_valid),
      .commit_rd        (ren2_commit_rd),
      .commit_is_fp     (ren2_commit_is_fp),
      .commit_tag       (ren2_commit_tag),
      .commit_gen       (ren2_commit_gen),
      .commit_accepted  (),
      .commit_x0_dropped(),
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
      .dbg_cmt_map      (ren_cmt_map),
      .dbg_spec_map_fp  (),
      .dbg_cmt_map_fp   (),
      .dbg_j_len        (),
      .br_ckpt_take_i   (ren2_br_ckpt_take),
      .br_ckpt_id_i     (ren2_br_ckpt_id),
      .br_rec_valid_i   (br_rec_fire_c),
      .br_rec_id_i      (br_rec_id_c),
      .alloc_rd_ext_i           (ren2_alloc_rd_ext),
      .alloc_mv_src_ext_i       ('0),
      .rs_addr_ext_i            (ren2_rs_addr_ext),
      .commit_rd_ext_i          (ren2_commit_rd_ext),
      .commit_ext_persist_v_o   (ren_cmt_ext_p_v),
      .commit_ext_persist_idx_o (ren_cmt_ext_p_idx),
      .commit_ext_persist_tag_o (ren_cmt_ext_p_tag),
      .dbg_spec_map_ext         (ren_dbg_spec_map_ext),
      .dbg_cmt_map_ext          (ren_dbg_cmt_map_ext),
      .swap_x2_e6_i             (ren2_swap_x2_e6_c),
      .commit_swap_x2_e6_i      (ren2_commit_swap_x2_e6_c)
  );

  mosaic_core_uvrf_aux_omni #(
      .VEC_ENABLE(VEC_ENABLE), .ENABLE_AUX6_RENAME(ENABLE_AUX6_RENAME), .CORE_NUM_THREADS(CORE_NUM_THREADS), .USE_ICS55_HARD_SRAM(USE_ICS55_HARD_SRAM), .UVRF_W(UVRF_W),
      .CORE_HART_ID(CORE_HART_ID), .CORE_BR_CKPT_W(CORE_BR_CKPT_W), .CORE_BR_CKPT_N(CORE_BR_CKPT_N), .CORE_UVRF_EN(CORE_UVRF_EN), .CORE_OMNI_EXEC_EN(CORE_OMNI_EXEC_EN),
      .CORE_DUAL_FLAGS_EN(CORE_DUAL_FLAGS_EN)
  ) u_uvrf_aux_omni (
      .br_ckpt_id_flat_c(br_ckpt_id_flat_c), .br_ckpt_take_c(br_ckpt_take_c), .br_ckpt_valid_q(br_ckpt_valid_q), .br_rec_fire_c(br_rec_fire_c), .br_rec_id_c(br_rec_id_c),
      .br_rec_younger_mask_c(br_rec_younger_mask_c), .c_aux6_grant_valid(c_aux6_grant_valid), .c_aux6_wb_flags(c_aux6_wb_flags), .c_aux6_wb_rob_idx(c_aux6_wb_rob_idx), .c_aux6_wb_valid(c_aux6_wb_valid),
      .c_ins1_uop(c_ins1_uop), .c_ins_uop(c_ins_uop), .c_md_req_a(c_md_req_a), .c_md_req_b(c_md_req_b), .c_md_req_dst_gen(c_md_req_dst_gen),
      .c_md_req_dst_tag(c_md_req_dst_tag), .c_md_req_rob_gen(c_md_req_rob_gen), .c_md_req_rob_index(c_md_req_rob_index), .c_md_req_uop_index(c_md_req_uop_index), .c_md_req_valid(c_md_req_valid),
      .c_wb1_ev(c_wb1_ev), .c_wb1_ready(c_wb1_ready), .c_wb1_valid(c_wb1_valid), .c_wb_ev(c_wb_ev), .c_wb_ready(c_wb_ready),
      .c_wb_valid(c_wb_valid), .call_native_commit_fire_c(call_native_commit_fire_c), .chimera_inj_en_i(chimera_inj_en_i), .chimera_ret_commit_fire_c(chimera_ret_commit_fire_c), .clk(clk),
      .csr_aux6_wdata(csr_aux6_wdata), .csr_aux6_we(csr_aux6_we), .csr_scfg_chimera(csr_scfg_chimera), .csr_uchimera_saved_mode(csr_uchimera_saved_mode), .csr_v(csr_v),
      .cvm_active_c(cvm_active_c), .cvm_active_omni_cfg_w(cvm_active_omni_cfg_w), .cvm_dbuf_fp80_meta_w(cvm_dbuf_fp80_meta_w), .cvm_dbuf_is_linmem_w(cvm_dbuf_is_linmem_w), .cvm_dbuf_is_uexit_w(cvm_dbuf_is_uexit_w),
      .cvm_dbuf_reg_ext_w(cvm_dbuf_reg_ext_w), .cvm_dbuf_uexit_raw_w(cvm_dbuf_uexit_raw_w), .cvm_dbuf_uexit_reason_w(cvm_dbuf_uexit_reason_w), .cvm_dbuf_uv_up_w(cvm_dbuf_uv_up_w), .cvm_dbuf_ztso_w(cvm_dbuf_ztso_w),
      .cvm_overlay_fp_vec_c(cvm_overlay_fp_vec_c), .dbuf_bits(dbuf_bits), .dbuf_ctl(dbuf_ctl), .dbuf_is_call_native_c(dbuf_is_call_native_c), .dbuf_is_chimera_ret_c(dbuf_is_chimera_ret_c),
      .dbuf_is_swap_c(dbuf_is_swap_c), .dbuf_valid(dbuf_valid), .desc_wr_index(desc_wr_index), .desc_wr_valid(desc_wr_valid), .disp_prf_rsp_valid(disp_prf_rsp_valid),
      .disp_rq_gen(disp_rq_gen), .disp_rq_tag(disp_rq_tag), .disp_rq_written(disp_rq_written), .disp_rqx_gen(disp_rqx_gen), .disp_rqx_tag(disp_rqx_tag),
      .disp_rqx_written(disp_rqx_written), .fp1_wb_ev(fp1_wb_ev), .fp1_wb_hi16_w(fp1_wb_hi16_w), .fp1_wb_is_fp80_w(fp1_wb_is_fp80_w), .fp1_wb_is_int_borrow_w(fp1_wb_is_int_borrow_w),
      .fp1_wb_ready(fp1_wb_ready), .fp1_wb_valid(fp1_wb_valid), .fp_ret_wr_any_c(fp_ret_wr_any_c), .fp_state_off_c(fp_state_off_c), .fp_wb_ev(fp_wb_ev),
      .fp_wb_hi16_w(fp_wb_hi16_w), .fp_wb_is_fp80_w(fp_wb_is_fp80_w), .fp_wb_is_int_borrow_w(fp_wb_is_int_borrow_w), .fp_wb_ready(fp_wb_ready), .fp_wb_valid(fp_wb_valid),
      .mir_save_val_c(mir_save_val_c), .omni_wb_ready_c(omni_wb_ready_c), .prf_rd2_tag(prf_rd2_tag), .prf_rd2_valid(prf_rd2_valid), .prf_rd_tag(prf_rd_tag),
      .prf_rd_valid(prf_rd_valid), .prf_rsp2_bad(prf_rsp2_bad), .prf_rsp2_data(prf_rsp2_data), .prf_rsp2_never(prf_rsp2_never), .prf_rsp2_valid(prf_rsp2_valid),
      .prf_rsp_bad(prf_rsp_bad), .prf_rsp_data(prf_rsp_data), .prf_rsp_never(prf_rsp_never), .prf_wr_en(prf_wr_en), .redirect_valid(redirect_valid),
      .ren_alloc_is_x0(ren_alloc_is_x0), .ren_alloc_new_valid(ren_alloc_new_valid), .ren_cmt_ext_p_idx(ren_cmt_ext_p_idx), .ren_cmt_ext_p_v(ren_cmt_ext_p_v), .ren_commit_is_fp(ren_commit_is_fp),
      .ren_commit_rd(ren_commit_rd), .ren_commit_tag(ren_commit_tag), .ren_commit_valid(ren_commit_valid), .ren_dbg_cmt_map_ext(ren_dbg_cmt_map_ext), .ren_dst2_tag(ren_dst2_tag),
      .ren_flush_restore(ren_flush_restore), .ren_gen_valid(ren_gen_valid), .ren_new_gen(ren_new_gen), .ren_new_tag_disp(ren_new_tag_disp), .ren_rs_bypass(ren_rs_bypass),
      .ren_rs_gen(ren_rs_gen), .ren_rs_is_x0(ren_rs_is_x0), .ren_rs_tag(ren_rs_tag), .ren_squash(ren_squash), .retire_clr_index(retire_clr_index),
      .retire_clr_valid(retire_clr_valid), .rob_flush_pulse(rob_flush_pulse), .rob_head_index(rob_head_index), .rob_retire_ack(rob_retire_ack), .rst(rst),
      .sys_head(sys_head), .sys_mret_q(sys_mret_q), .sys_sret_q(sys_sret_q), .trap_decision(trap_decision), .uexit_hw_en_c(uexit_hw_en_c),
      .uv_rd1_tag_c(uv_rd1_tag_c), .uv_rd1_valid_c(uv_rd1_valid_c), .uv_vbuf_dirty_c(uv_vbuf_dirty_c), .uv_wb1_data_c(uv_wb1_data_c), .uv_wb1_tag_c(uv_wb1_tag_c),
      .uv_wb1_valid_c(uv_wb1_valid_c), .vec_index_q(vec_index_q), .vec_valid_q(vec_valid_q), .wu1_gen(wu1_gen), .wu1_tag(wu1_tag),
      .wu1_val(wu1_val), .wu1_valid(wu1_valid), .wu_gen(wu_gen), .wu_tag(wu_tag), .wu_val(wu_val),
      .wu_valid(wu_valid), .wux_gen(wux_gen), .wux_tag(wux_tag), .wux_val(wux_val), .wux_valid(wux_valid),
      .ztso_en_c(ztso_en_c), .aux6_alloc_stall_c(aux6_alloc_stall_c), .aux6_csr_rdata_c(aux6_csr_rdata_c), .aux6_iq_rdy_mask_c(aux6_iq_rdy_mask_c), .c_aux6_rd_en(c_aux6_rd_en),
      .c_aux6_rd_ready(c_aux6_rd_ready), .c_aux6_rd_val(c_aux6_rd_val), .c_ins1_aux6_tag(c_ins1_aux6_tag), .c_ins1_aux6_use(c_ins1_aux6_use), .c_ins1_cf_rdy(c_ins1_cf_rdy),
      .c_ins1_cf_tag(c_ins1_cf_tag), .c_ins1_cf_use(c_ins1_cf_use), .c_ins1_cf_val(c_ins1_cf_val), .c_ins1_spazo_rdy(c_ins1_spazo_rdy), .c_ins1_spazo_tag(c_ins1_spazo_tag),
      .c_ins1_spazo_use(c_ins1_spazo_use), .c_ins1_spazo_val(c_ins1_spazo_val), .c_ins_aux6_tag(c_ins_aux6_tag), .c_ins_aux6_use(c_ins_aux6_use), .c_ins_cf_rdy(c_ins_cf_rdy),
      .c_ins_cf_tag(c_ins_cf_tag), .c_ins_cf_use(c_ins_cf_use), .c_ins_cf_val(c_ins_cf_val), .c_ins_spazo_rdy(c_ins_spazo_rdy), .c_ins_spazo_tag(c_ins_spazo_tag),
      .c_ins_spazo_use(c_ins_spazo_use), .c_ins_spazo_val(c_ins_spazo_val), .df_wb_cf_tag_c(df_wb_cf_tag_c), .df_wb_cf_val_c(df_wb_cf_val_c), .df_wb_cf_valid_c(df_wb_cf_valid_c),
      .df_wb_spazo_tag_c(df_wb_spazo_tag_c), .df_wb_spazo_val_c(df_wb_spazo_val_c), .df_wb_spazo_valid_c(df_wb_spazo_valid_c), .disp_prf_rsp2_bad_eff(disp_prf_rsp2_bad_eff), .disp_prf_rsp2_data_eff(disp_prf_rsp2_data_eff),
      .disp_prf_rsp2_never_eff(disp_prf_rsp2_never_eff), .disp_prf_rsp2_valid_eff(disp_prf_rsp2_valid_eff), .disp_prf_rsp_bad_eff(disp_prf_rsp_bad_eff), .disp_prf_rsp_data_eff(disp_prf_rsp_data_eff), .disp_prf_rsp_never_eff(disp_prf_rsp_never_eff),
      .disp_prf_rsp_valid_eff(disp_prf_rsp_valid_eff), .disp_rq_written_eff(disp_rq_written_eff), .disp_rqx_written_eff(disp_rqx_written_eff), .mir_rest_active_c(mir_rest_active_c), .mir_rest_prf_wr_data_c(mir_rest_prf_wr_data_c),
      .mir_rest_prf_wr_en_c(mir_rest_prf_wr_en_c), .mir_rest_prf_wr_gen_c(mir_rest_prf_wr_gen_c), .mir_rest_prf_wr_tag_c(mir_rest_prf_wr_tag_c), .omni_exc_offer_c(omni_exc_offer_c), .omni_md0_cand_c(omni_md0_cand_c),
      .omni_md0_hit_c(omni_md0_hit_c), .omni_md0_rdy_c(omni_md0_rdy_c), .omni_md1_cand_c(omni_md1_cand_c), .omni_md1_hit_c(omni_md1_hit_c), .omni_md1_rdy_c(omni_md1_rdy_c),
      .omni_vec_vfix128_c(omni_vec_vfix128_c), .omni_vec_vfix256_c(omni_vec_vfix256_c), .omni_vec_vta_ovr_c(omni_vec_vta_ovr_c), .omni_vec_vta_val_c(omni_vec_vta_val_c), .omni_vec_vta_zero_c(omni_vec_vta_zero_c),
      .omni_wb_ev_c(omni_wb_ev_c), .omni_wb_valid_c(omni_wb_valid_c), .ren_alloc_is_x0_eff(ren_alloc_is_x0_eff), .ren_alloc_new_valid_eff(ren_alloc_new_valid_eff), .ren_gen_valid_eff(ren_gen_valid_eff),
      .ren_new_gen_eff(ren_new_gen_eff), .ren_new_tag_disp_eff(ren_new_tag_disp_eff), .ren_rs_bypass_eff(ren_rs_bypass_eff), .ren_rs_gen_eff(ren_rs_gen_eff), .ren_rs_is_x0_eff(ren_rs_is_x0_eff),
      .ren_rs_tag_eff(ren_rs_tag_eff), .rob_agu_addr32_q(rob_agu_addr32_q), .rob_agu_linmem_q(rob_agu_linmem_q), .rob_agu_seg_sel_q(rob_agu_seg_sel_q), .rob_call_ret_use_rs1_q(rob_call_ret_use_rs1_q),
      .rob_call_tgt_q(rob_call_tgt_q), .rob_cvm_is_load_q(rob_cvm_is_load_q), .rob_cvm_is_uexit_q(rob_cvm_is_uexit_q), .rob_cvm_pair_head_q(rob_cvm_pair_head_q), .rob_cvm_uexit_glen_q(rob_cvm_uexit_glen_q),
      .rob_cvm_uexit_raw_q(rob_cvm_uexit_raw_q), .rob_cvm_uexit_reason_q(rob_cvm_uexit_reason_q), .rob_ext_persist_dep_q(rob_ext_persist_dep_q), .rob_ext_persist_wr_q(rob_ext_persist_wr_q), .rob_fp80_meta_q(rob_fp80_meta_q),
      .rob_fp_src1_ptag_q(rob_fp_src1_ptag_q), .rob_fp_src2_ptag_q(rob_fp_src2_ptag_q), .rob_fp_src3_ptag_q(rob_fp_src3_ptag_q), .rob_is_call_native_q(rob_is_call_native_q), .rob_is_chimera_ret_q(rob_is_chimera_ret_q),
      .rob_omni_guard_tval_q(rob_omni_guard_tval_q), .rob_omni_guard_uexit_q(rob_omni_guard_uexit_q), .rob_rd_ext_q(rob_rd_ext_q), .rob_sec_op_fault_q(rob_sec_op_fault_q), .rob_sec_pc_delta_q(rob_sec_pc_delta_q),
      .rob_uop_ztso_q(rob_uop_ztso_q), .rob_uv_any_fp80_bank_q(rob_uv_any_fp80_bank_q), .rob_uv_any_vs_bank_q(rob_uv_any_vs_bank_q), .uv_cmt_rat_w(uv_cmt_rat_w), .uv_f89_stall_c(uv_f89_stall_c),
      .uv_free_count_w(uv_free_count_w), .uv_free_mask_w(uv_free_mask_w), .uv_fs_dirty_w(uv_fs_dirty_w), .uv_keep32_stall_c(uv_keep32_stall_c), .uv_mir_drain_stall_c(uv_mir_drain_stall_c),
      .uv_mir_wr_full_c(uv_mir_wr_full_c), .uv_mir_wr_nonempty_c(uv_mir_wr_nonempty_c), .uv_rd0_hi16_w(uv_rd0_hi16_w), .uv_rd0_pend_q(uv_rd0_pend_q), .uv_rd0_ptag_q(uv_rd0_ptag_q),
      .uv_rd0_rsp_valid_w(uv_rd0_rsp_valid_w), .uv_rd1_ready_w(uv_rd1_ready_w), .uv_rd1_rsp_data_w(uv_rd1_rsp_data_w), .uv_rd1_rsp_valid_w(uv_rd1_rsp_valid_w), .uv_rmw_live_c(uv_rmw_live_c),
      .uv_tag_gen_q(uv_tag_gen_q), .uv_tag_hi16_q(uv_tag_hi16_q), .uv_tag_upper_mode_q(uv_tag_upper_mode_q), .uv_tag_zero32_q(uv_tag_zero32_q), .uv_v31_part_en_c(uv_v31_part_en_c),
      .uv_v31_wbq_hold_c(uv_v31_wbq_hold_c), .uv_wb1_ready_w(uv_wb1_ready_w), .uv_wbq_full_c(uv_wbq_full_c), .uv_wbq_nonempty_c(uv_wbq_nonempty_c)
  );
  // ==========================================================================
  // 4. Descriptor store
  // ==========================================================================
  for (genvar lane = 0; lane < CORE_ALLOC_N; lane++) begin : g_descriptor_class
    logic ord_load_c;
    assign ord_load_c = fe_fast_fetch_en_i &&
                        (dbuf_ctl[lane].mem_kind == mosaic_pkg::MEM_LOAD) &&
                        !dbuf_ctl[lane].h_guest &&
                        !dbuf_ctl[lane].mem_size[2] &&
                        !dbuf_ctl[lane].amo_aq && !dbuf_ctl[lane].amo_rl;
    assign desc_wr_special[lane] = !dbuf_ctl[lane].valid || dbuf_ctl[lane].is_branch ||
        dbuf_ctl[lane].is_jal || dbuf_ctl[lane].is_jalr ||
        ((dbuf_ctl[lane].mem_kind != mosaic_pkg::MEM_NONE) && !ord_load_c) ||
        dbuf_ctl[lane].is_system || dbuf_ctl[lane].is_miscmem || dbuf_ctl[lane].is_vec;
  end

  mosaic_macro_desc #(
      .ALLOC_LANES    (CORE_ALLOC_N),
      .RET_LANES      (CORE_RET_N),
      .KEEP_INSN_TRACE(GENERATE_UNCONV)
  ) u_desc (
      .clk             (clk),
      .rst             (rst),
      .wr_valid         (desc_wr_valid),
      .wr_index         (desc_wr_index),
      .wr_tag           (desc_wr_tag_eff),
      .wr_gen           (desc_wr_gen_eff),
      .wr_rd            (desc_wr_rd),
      .wr_reg_we        (desc_wr_reg_we_eff),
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
  always_comb begin : p_elim_ins_detect
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      logic [CORE_IDX_W-1:0] ins0_ridx_v, ins1_ridx_v;
      ins0_ridx_v = c_ins_uop[c][CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
      ins1_ridx_v = c_ins1_uop[c][CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
      c_ins_is_elim_c[c]  = c_ins_valid[c] &&
                            (rob_zero_elim_q[ins0_ridx_v] || rob_mv_elim_q[ins0_ridx_v]);
      c_ins1_is_elim_c[c] = CORE_CLU_DUAL_INS && c_ins1_valid[c] &&
                            (rob_zero_elim_q[ins1_ridx_v] || rob_mv_elim_q[ins1_ridx_v]);
    end
  end

  // 1-cycle registered completion pipe from eliminated cluster-insert intercepts
  // into u_rob.cmpx_* (zero combinational loop, zero IQ/ALU/WB usage).
  always_ff @(posedge clk) begin : elim_cmp_pipe_ff
    if (rst || rob_flush_pulse) begin
      elim_cmp_v_q <= {CORE_ELIM_CMP{1'b0}};
      for (int unsigned k = 0; k < CORE_ELIM_CMP; k++) begin
        elim_cmp_idx_q[k] <= {CORE_IDX_W{1'b0}};
        elim_cmp_gen_q[k] <= {CORE_RGEN_W{1'b0}};
        elim_cmp_uop_q[k] <= {CORE_UOP_W{1'b0}};
      end
    end else begin
      for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
        elim_cmp_v_q[c]   <= c_ins_is_elim_c[c] && c_ins_ready[c] && !br_rec_fire_c;
        elim_cmp_idx_q[c] <= c_ins_uop[c][CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
        elim_cmp_gen_q[c] <= c_ins_uop[c][CORE_UOP_W +: CORE_RGEN_W];
        elim_cmp_uop_q[c] <= c_ins_uop[c][0 +: CORE_UOP_W];
        if (CORE_CLU_DUAL_INS) begin
          elim_cmp_v_q[CORE_CLUSTERS + c]   <= c_ins1_is_elim_c[c] && c_ins1_ready[c] && !br_rec_fire_c;
          elim_cmp_idx_q[CORE_CLUSTERS + c] <= c_ins1_uop[c][CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W];
          elim_cmp_gen_q[CORE_CLUSTERS + c] <= c_ins1_uop[c][CORE_UOP_W +: CORE_RGEN_W];
          elim_cmp_uop_q[CORE_CLUSTERS + c] <= c_ins1_uop[c][0 +: CORE_UOP_W];
        end
      end
    end
  end

  generate
    if (CORE_EXTRA_WB > 0) begin : g_rob_cmpx_wb
      assign rob_cmpx_all_valid[CORE_EXTRA_WB-1:0]            = rob_cmpx_valid;
      assign rob_cmpx_all_index[CORE_EXTRA_WB*CORE_IDX_W-1:0] = rob_cmpx_index;
      assign rob_cmpx_all_gen[CORE_EXTRA_WB*CORE_RGEN_W-1:0]  = rob_cmpx_gen;
      assign rob_cmpx_all_uop[CORE_EXTRA_WB*CORE_UOP_W-1:0]   = rob_cmpx_uop;
      assign rob_cmpx_all_exc[CORE_EXTRA_WB-1:0]              = rob_cmpx_exc;
      assign rob_cmpx_accepted  = rob_cmpx_all_accepted[CORE_EXTRA_WB-1:0];
      assign rob_cmpx_duplicate = rob_cmpx_all_duplicate[CORE_EXTRA_WB-1:0];
      assign rob_cmpx_stale     = rob_cmpx_all_stale[CORE_EXTRA_WB-1:0];
      assign rob_cmpx_bad_uop   = rob_cmpx_all_bad_uop[CORE_EXTRA_WB-1:0];
    end else begin : g_rob_cmpx_no_wb
      logic _unused_rob_cmpx;
      assign _unused_rob_cmpx = &{1'b0, rob_cmpx_valid, rob_cmpx_index, rob_cmpx_gen, rob_cmpx_uop, rob_cmpx_exc};
      assign rob_cmpx_accepted  = '0;
      assign rob_cmpx_duplicate = '0;
      assign rob_cmpx_stale     = '0;
      assign rob_cmpx_bad_uop   = '0;
    end
    for (genvar gk = 0; gk < CORE_ELIM_CMP; gk++) begin : g_rob_cmpx_elim
      assign rob_cmpx_all_valid[CORE_EXTRA_WB + gk] =
          elim_cmp_v_q[gk] && !rob_flush_pulse &&
          !(br_rec_fire_c && br_rec_younger_mask_c[elim_cmp_idx_q[gk]]);
      assign rob_cmpx_all_index[(CORE_EXTRA_WB + gk)*CORE_IDX_W +: CORE_IDX_W] = elim_cmp_idx_q[gk];
      assign rob_cmpx_all_gen[(CORE_EXTRA_WB + gk)*CORE_RGEN_W +: CORE_RGEN_W] = elim_cmp_gen_q[gk];
      assign rob_cmpx_all_uop[(CORE_EXTRA_WB + gk)*CORE_UOP_W +: CORE_UOP_W]   = elim_cmp_uop_q[gk];
      assign rob_cmpx_all_exc[CORE_EXTRA_WB + gk] = 1'b0;
    end
  endgenerate

  mosaic_rob #(
      .ALLOC_LANES(CORE_ALLOC_N),
      .RET_LANES(CORE_RET_N),
      .EXTRA_CMP(CORE_ROB_EXTRA_CMP),
      .NUM_THREADS(CORE_NUM_THREADS)
  ) u_rob (
      .clk             (clk),
      .rst             (rst),
      .alloc_valid     (rob_alloc_valid),
      .alloc_tag       (rob_alloc_tag_eff),
      .alloc_pc        (rob_alloc_pc),
      .alloc_num_uops  (rob_alloc_num_uops_eff),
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
      .cmpx_valid      (rob_cmpx_all_valid),
      .cmpx_index      (rob_cmpx_all_index),
      .cmpx_gen        (rob_cmpx_all_gen),
      .cmpx_uop        (rob_cmpx_all_uop),
      .cmpx_exc        (rob_cmpx_all_exc),
      .cmpx_accepted   (rob_cmpx_all_accepted),
      .cmpx_duplicate  (rob_cmpx_all_duplicate),
      .cmpx_stale      (rob_cmpx_all_stale),
      .cmpx_bad_uop    (rob_cmpx_all_bad_uop),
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
      .partial_flush_valid    (br_rec_fire_c),
      .partial_flush_keep_idx (br_rec_idx_c),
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
  mosaic_core_exec_clusters #(
      .HART_ID(HART_ID), .VEC_ENABLE(VEC_ENABLE), .ICG_EN(ICG_EN), .ENABLE_W22_CSRS(ENABLE_W22_CSRS), .CORE_NUM_THREADS(CORE_NUM_THREADS),
      .POD_DONOR_CAPABLE(POD_DONOR_CAPABLE), .ENABLE_TMA_PMU(ENABLE_TMA_PMU), .POD_STEER_MODE(POD_STEER_MODE), .POD_STEER_BIAS(POD_STEER_BIAS), .W27_POD_REMOTE_ALU_EN(W27_POD_REMOTE_ALU_EN),
      .POD_F2_LEAN(POD_F2_LEAN), .CORE_UVRF_EN(CORE_UVRF_EN), .CORE_DUAL_FLAGS_EN(CORE_DUAL_FLAGS_EN)
  ) u_exec_clusters (
      .aux6_iq_rdy_mask_c(aux6_iq_rdy_mask_c), .br_rec_fire_c(br_rec_fire_c), .br_rec_keep_cnt_c(br_rec_keep_cnt_c), .br_rec_younger_mask_c(br_rec_younger_mask_c), .c_aux6_rd_en(c_aux6_rd_en),
      .c_aux6_rd_ready(c_aux6_rd_ready), .c_aux6_rd_val(c_aux6_rd_val), .c_dst_gen(c_dst_gen), .c_dst_tag(c_dst_tag), .c_fus_wb1_ready(c_fus_wb1_ready),
      .c_fus_wb_ready(c_fus_wb_ready), .c_ins1_aux6_tag(c_ins1_aux6_tag), .c_ins1_aux6_use(c_ins1_aux6_use), .c_ins1_cf_rdy(c_ins1_cf_rdy), .c_ins1_cf_tag(c_ins1_cf_tag),
      .c_ins1_cf_use(c_ins1_cf_use), .c_ins1_cf_val(c_ins1_cf_val), .c_ins1_dst_gen(c_ins1_dst_gen), .c_ins1_dst_tag(c_ins1_dst_tag), .c_ins1_imm(c_ins1_imm),
      .c_ins1_is_elim_c(c_ins1_is_elim_c), .c_ins1_meta(c_ins1_meta), .c_ins1_s1_gen(c_ins1_s1_gen), .c_ins1_s1_rdy(c_ins1_s1_rdy), .c_ins1_s1_tag(c_ins1_s1_tag),
      .c_ins1_s1_val(c_ins1_s1_val), .c_ins1_s2_gen(c_ins1_s2_gen), .c_ins1_s2_rdy(c_ins1_s2_rdy), .c_ins1_s2_tag(c_ins1_s2_tag), .c_ins1_s2_val(c_ins1_s2_val),
      .c_ins1_s3_gen(c_ins1_s3_gen), .c_ins1_s3_rdy(c_ins1_s3_rdy), .c_ins1_s3_tag(c_ins1_s3_tag), .c_ins1_s3_val(c_ins1_s3_val), .c_ins1_spazo_rdy(c_ins1_spazo_rdy),
      .c_ins1_spazo_tag(c_ins1_spazo_tag), .c_ins1_spazo_use(c_ins1_spazo_use), .c_ins1_spazo_val(c_ins1_spazo_val), .c_ins1_uop(c_ins1_uop), .c_ins1_valid(c_ins1_valid),
      .c_ins_aux6_tag(c_ins_aux6_tag), .c_ins_aux6_use(c_ins_aux6_use), .c_ins_cf_rdy(c_ins_cf_rdy), .c_ins_cf_tag(c_ins_cf_tag), .c_ins_cf_use(c_ins_cf_use),
      .c_ins_cf_val(c_ins_cf_val), .c_ins_imm(c_ins_imm), .c_ins_is_elim_c(c_ins_is_elim_c), .c_ins_meta(c_ins_meta), .c_ins_spazo_rdy(c_ins_spazo_rdy),
      .c_ins_spazo_tag(c_ins_spazo_tag), .c_ins_spazo_use(c_ins_spazo_use), .c_ins_spazo_val(c_ins_spazo_val), .c_ins_uop(c_ins_uop), .c_ins_valid(c_ins_valid),
      .c_s1_gen(c_s1_gen), .c_s1_rdy(c_s1_rdy), .c_s1_tag(c_s1_tag), .c_s1_val(c_s1_val), .c_s2_gen(c_s2_gen),
      .c_s2_rdy(c_s2_rdy), .c_s2_tag(c_s2_tag), .c_s2_val(c_s2_val), .c_s3_gen(c_s3_gen), .c_s3_rdy(c_s3_rdy),
      .c_s3_tag(c_s3_tag), .c_s3_val(c_s3_val), .c_wb1_ready(c_wb1_ready), .c_wb_ready(c_wb_ready), .cas_q_hi_wb_pend_q(cas_q_hi_wb_pend_q),
      .clk(clk), .cluster_flush_pulse(cluster_flush_pulse), .cvm_active_c(cvm_active_c), .cvm_overlay_fp_vec_c(cvm_overlay_fp_vec_c), .dbuf_ctl(dbuf_ctl),
      .dbuf_ctl_disp(dbuf_ctl_disp), .dc_miss_p(dc_miss_p), .desc_wr_index(desc_wr_index), .desc_wr_valid(desc_wr_valid), .df_wb_cf_tag_c(df_wb_cf_tag_c),
      .df_wb_cf_val_c(df_wb_cf_val_c), .df_wb_cf_valid_c(df_wb_cf_valid_c), .df_wb_spazo_tag_c(df_wb_spazo_tag_c), .df_wb_spazo_val_c(df_wb_spazo_val_c), .df_wb_spazo_valid_c(df_wb_spazo_valid_c),
      .disp_mem2_data_gen(disp_mem2_data_gen), .disp_mem2_data_tag(disp_mem2_data_tag), .disp_mem2_data_valid(disp_mem2_data_valid), .disp_mem2_dst_tag(disp_mem2_dst_tag), .disp_mem2_id(disp_mem2_id),
      .disp_mem2_is_fp(disp_mem2_is_fp), .disp_mem2_is_store(disp_mem2_is_store), .disp_mem2_ready(disp_mem2_ready), .disp_mem2_size(disp_mem2_size), .disp_mem2_valid(disp_mem2_valid),
      .disp_mem3_data_gen(disp_mem3_data_gen), .disp_mem3_data_tag(disp_mem3_data_tag), .disp_mem3_data_valid(disp_mem3_data_valid), .disp_mem3_dst_tag(disp_mem3_dst_tag), .disp_mem3_id(disp_mem3_id),
      .disp_mem3_is_fp(disp_mem3_is_fp), .disp_mem3_is_store(disp_mem3_is_store), .disp_mem3_ready(disp_mem3_ready), .disp_mem3_size(disp_mem3_size), .disp_mem3_valid(disp_mem3_valid),
      .disp_mem_data_gen(disp_mem_data_gen), .disp_mem_data_tag(disp_mem_data_tag), .disp_mem_data_valid(disp_mem_data_valid), .disp_mem_dst_tag(disp_mem_dst_tag), .disp_mem_id(disp_mem_id),
      .disp_mem_is_fp(disp_mem_is_fp), .disp_mem_is_store(disp_mem_is_store), .disp_mem_ready(disp_mem_ready), .disp_mem_size(disp_mem_size), .disp_mem_valid(disp_mem_valid),
      .eff_chimera_inj_en_c(eff_chimera_inj_en_c), .ext_borrow_wb_ev_i(ext_borrow_wb_ev_i), .ext_borrow_wb_valid_i(ext_borrow_wb_valid_i), .fab_dyn_bp(fab_dyn_bp), .fe_bpu_en_i(fe_bpu_en_i),
      .fe_fast_fetch_en_i(fe_fast_fetch_en_i), .fp_merge_valid(fp_merge_valid), .lane_quota(lane_quota), .lq2_wb_ev(lq2_wb_ev), .lq2_wb_uv_blk_c(lq2_wb_uv_blk_c),
      .lq_result2_dst_gen(lq_result2_dst_gen), .lq_result2_dst_tag(lq_result2_dst_tag), .lq_result2_dst_x0(lq_result2_dst_x0), .lq_result2_fault(lq_result2_fault), .lq_result2_valid(lq_result2_valid),
      .lq_result_dst_gen(lq_result_dst_gen), .lq_result_dst_tag(lq_result_dst_tag), .lq_result_dst_x0(lq_result_dst_x0), .lq_result_fault(lq_result_fault), .lq_result_valid(lq_result_valid),
      .lq_wb_ev(lq_wb_ev), .lq_wb_uv_blk_c(lq_wb_uv_blk_c), .md1_wb2_ready(md1_wb2_ready), .md_wb2_mux_ev(md_wb2_mux_ev), .md_wb2_mux_valid(md_wb2_mux_valid),
      .md_wb2_ready(md_wb2_ready), .o_csr_frm(o_csr_frm), .omni_md0_cand_c(omni_md0_cand_c), .omni_md0_hit_c(omni_md0_hit_c), .omni_md0_rdy_c(omni_md0_rdy_c),
      .omni_md1_cand_c(omni_md1_cand_c), .omni_md1_hit_c(omni_md1_hit_c), .omni_md1_rdy_c(omni_md1_rdy_c), .omni_wb_ev_c(omni_wb_ev_c), .omni_wb_valid_c(omni_wb_valid_c),
      .pod_donor_exit_flush_i(pod_donor_exit_flush_i), .pod_donor_m_iq_cnt_i(pod_donor_m_iq_cnt_i), .pod_donor_m_md_ready_i(pod_donor_m_md_ready_i), .pod_donor_m_redir_pay_i(pod_donor_m_redir_pay_i), .pod_donor_m_redir_valid_i(pod_donor_m_redir_valid_i),
      .pod_donor_m_room0_i(pod_donor_m_room0_i), .pod_donor_m_room1_i(pod_donor_m_room1_i), .pod_donor_m_wb_ev_i(pod_donor_m_wb_ev_i), .pod_donor_m_wb_valid_i(pod_donor_m_wb_valid_i), .pod_donor_master_en_i(pod_donor_master_en_i),
      .pod_donor_w_flush_i(pod_donor_w_flush_i), .pod_donor_w_ins0_pay_i(pod_donor_w_ins0_pay_i), .pod_donor_w_ins0_valid_i(pod_donor_w_ins0_valid_i), .pod_donor_w_ins1_pay_i(pod_donor_w_ins1_pay_i), .pod_donor_w_ins1_valid_i(pod_donor_w_ins1_valid_i),
      .pod_donor_w_md_pay_i(pod_donor_w_md_pay_i), .pod_donor_w_md_valid_i(pod_donor_w_md_valid_i), .pod_donor_w_md_wb_ready_i(pod_donor_w_md_wb_ready_i), .pod_donor_w_pflush_head_i(pod_donor_w_pflush_head_i), .pod_donor_w_pflush_keep_i(pod_donor_w_pflush_keep_i),
      .pod_donor_w_pflush_v_i(pod_donor_w_pflush_v_i), .pod_donor_w_redir_ready_i(pod_donor_w_redir_ready_i), .pod_donor_w_wb_ready_i(pod_donor_w_wb_ready_i), .pod_donor_w_wu_pay_i(pod_donor_w_wu_pay_i), .pod_donor_w_wu_valid_i(pod_donor_w_wu_valid_i),
      .pod_donor_worker_en_i(pod_donor_worker_en_i), .port2_ready(port2_ready), .port2b_ready(port2b_ready), .recovering(recovering), .redir_ack_vec(redir_ack_vec),
      .redirect_valid(redirect_valid), .ren_alloc_is_fp(ren_alloc_is_fp), .ren_alloc_is_x0(ren_alloc_is_x0), .ren_alloc_new_valid(ren_alloc_new_valid), .ren_new_tag_disp(ren_new_tag_disp),
      .ren_rs_is_fp(ren_rs_is_fp), .ren_rs_is_x0(ren_rs_is_x0), .ren_rs_tag(ren_rs_tag), .rob_alloc_gen(rob_alloc_gen), .rob_alloc_ok(rob_alloc_ok),
      .rob_alloc_valid(rob_alloc_valid), .rob_flush_pulse(rob_flush_pulse), .rob_fp80_meta_q(rob_fp80_meta_q), .rob_fp_src1_ptag_q(rob_fp_src1_ptag_q), .rob_fp_src2_ptag_q(rob_fp_src2_ptag_q),
      .rob_fp_src3_ptag_q(rob_fp_src3_ptag_q), .rob_head_index(rob_head_index), .rob_occupied(rob_occupied), .rob_retire_ack(rob_retire_ack), .rst(rst),
      .trap_decision(trap_decision), .uv_rd0_hi16_w(uv_rd0_hi16_w), .uv_rd0_pend_q(uv_rd0_pend_q), .uv_rd0_ptag_q(uv_rd0_ptag_q), .uv_rd0_rsp_valid_w(uv_rd0_rsp_valid_w),
      .uv_tag_hi16_q(uv_tag_hi16_q), .uv_tag_upper_mode_q(uv_tag_upper_mode_q), .uv_tag_zero32_q(uv_tag_zero32_q), .uv_v31_part_en_c(uv_v31_part_en_c), .uv_wbq_full_c(uv_wbq_full_c),
      .vec_alu_acc(vec_alu_acc), .vec_alu_cur(vec_alu_cur), .vec_alu_sat(vec_alu_sat), .vec_alu_src_rd_ctr(vec_alu_src_rd_ctr), .vec_alu_trace_elem(vec_alu_trace_elem),
      .vec_cfg_gen(vec_cfg_gen), .vec_chain_done(vec_chain_done), .vec_chain_fault(vec_chain_fault), .vec_chain_fault_elem(vec_chain_fault_elem), .vec_chain_gen(vec_chain_gen),
      .vec_chain_p_alloc_ready(vec_chain_p_alloc_ready), .vec_chain_p_wr_accept(vec_chain_p_wr_accept), .vec_chain_pkt_accept_ctr(vec_chain_pkt_accept_ctr), .vec_chain_pkt_refuse_ctr(vec_chain_pkt_refuse_ctr), .vec_chain_valid(vec_chain_valid),
      .vec_chain_vd(vec_chain_vd), .vec_csr_commit(vec_csr_commit), .vec_csr_ready(vec_csr_ready), .vec_desc_accepting(vec_desc_accepting), .vec_desc_alloc_ctr(vec_desc_alloc_ctr),
      .vec_desc_cfg_legal(vec_desc_cfg_legal), .vec_desc_elem_count(vec_desc_elem_count), .vec_desc_elems_done(vec_desc_elems_done), .vec_desc_fault_code_out(vec_desc_fault_code_out), .vec_desc_fault_elem_out(vec_desc_fault_elem_out),
      .vec_desc_fault_valid_out(vec_desc_fault_valid_out), .vec_desc_lmul_exp(vec_desc_lmul_exp), .vec_desc_reason(vec_desc_reason), .vec_desc_release_ctr(vec_desc_release_ctr), .vec_desc_rob_entries_used(vec_desc_rob_entries_used),
      .vec_desc_rob_gen(vec_desc_rob_gen), .vec_desc_rob_index(vec_desc_rob_index), .vec_desc_sew_log2(vec_desc_sew_log2), .vec_desc_uop_index(vec_desc_uop_index), .vec_desc_vd_out(vec_desc_vd_out),
      .vec_desc_vl(vec_desc_vl), .vec_desc_vstart(vec_desc_vstart), .vec_desc_vtype_legal(vec_desc_vtype_legal), .vec_elem_ctr(vec_elem_ctr), .vec_fault_ctr(vec_fault_ctr),
      .vec_lsu_req_ctr(vec_lsu_req_ctr), .vec_macro_ctr(vec_macro_ctr), .vec_mem_req_size(vec_mem_req_size), .vec_retire_ctr(vec_retire_ctr), .vec_rst_complete(vec_rst_complete),
      .vec_rst_elems_committed(vec_rst_elems_committed), .vec_rst_fof_trim(vec_rst_fof_trim), .vec_rst_prefix_agree(vec_rst_prefix_agree), .vec_rst_restart_ready(vec_rst_restart_ready), .vec_rst_restart_vstart(vec_rst_restart_vstart),
      .vec_rst_retire_ok(vec_rst_retire_ok), .vec_rst_vl_new(vec_rst_vl_new), .vec_rst_vl_write(vec_rst_vl_write), .vec_trap_ctr(vec_trap_ctr), .vec_vcsr(vec_vcsr),
      .vec_vill(vec_vill), .vec_vl(vec_vl), .vec_vlenb(vec_vlenb), .vec_vlmax(vec_vlmax), .vec_vrf_banks(vec_vrf_banks),
      .vec_vrf_rd_bad_ctr(vec_vrf_rd_bad_ctr), .vec_vrf_rd_gnt_ctr(vec_vrf_rd_gnt_ctr), .vec_vrf_rows(vec_vrf_rows), .vec_vrf_wr_gnt_ctr(vec_vrf_wr_gnt_ctr), .vec_vstart(vec_vstart),
      .vec_vtype(vec_vtype), .vec_w_alu_elems(vec_w_alu_elems), .wu1_gen(wu1_gen), .wu1_tag(wu1_tag), .wu1_val(wu1_val),
      .wu1_valid(wu1_valid), .wu_gen(wu_gen), .wu_tag(wu_tag), .wu_val(wu_val), .wu_valid(wu_valid),
      .wux_gen(wux_gen), .wux_tag(wux_tag), .wux_val(wux_val), .wux_valid(wux_valid), .c_alu_ctr(c_alu_ctr),
      .c_aux6_grant_valid(c_aux6_grant_valid), .c_aux6_wb_flags(c_aux6_wb_flags), .c_aux6_wb_rob_idx(c_aux6_wb_rob_idx), .c_aux6_wb_valid(c_aux6_wb_valid), .c_bp_captured(c_bp_captured),
      .c_bp_flush(c_bp_flush), .c_bp_unauth(c_bp_unauth), .c_br_ctr(c_br_ctr), .c_count(c_count), .c_count_disp(c_count_disp),
      .c_flush_busy(c_flush_busy), .c_fus_wb1_ev(c_fus_wb1_ev), .c_fus_wb1_valid(c_fus_wb1_valid), .c_fus_wb_ev(c_fus_wb_ev), .c_fus_wb_valid(c_fus_wb_valid),
      .c_grant_total(c_grant_total), .c_grant_uop(c_grant_uop), .c_grant_valid(c_grant_valid), .c_ins1_ready(c_ins1_ready), .c_ins_ready(c_ins_ready),
      .c_ins_total(c_ins_total), .c_kill_total(c_kill_total), .c_md_req_a(c_md_req_a), .c_md_req_b(c_md_req_b), .c_md_req_dst_gen(c_md_req_dst_gen),
      .c_md_req_dst_tag(c_md_req_dst_tag), .c_md_req_rob_gen(c_md_req_rob_gen), .c_md_req_rob_index(c_md_req_rob_index), .c_md_req_uop_index(c_md_req_uop_index), .c_md_req_valid(c_md_req_valid),
      .c_redir_gen(c_redir_gen), .c_redir_idx(c_redir_idx), .c_redir_pc(c_redir_pc), .c_redir_taken(c_redir_taken), .c_redir_valid(c_redir_valid),
      .c_wb1_ev(c_wb1_ev), .c_wb1_valid(c_wb1_valid), .c_wb_ev(c_wb_ev), .c_wb_valid(c_wb_valid), .c_wu2_matched(c_wu2_matched),
      .core_wux_gen(core_wux_gen), .core_wux_tag(core_wux_tag), .core_wux_val(core_wux_val), .core_wux_valid(core_wux_valid), .early_wu_c0_gen_c(early_wu_c0_gen_c),
      .early_wu_c0_tag_c(early_wu_c0_tag_c), .early_wu_c0_v_c(early_wu_c0_v_c), .early_wu_c0_val_c(early_wu_c0_val_c), .early_wu_c1_gen_c(early_wu_c1_gen_c), .early_wu_c1_tag_c(early_wu_c1_tag_c),
      .early_wu_c1_v_c(early_wu_c1_v_c), .early_wu_c1_val_c(early_wu_c1_val_c), .early_wu_lq_gen_c(early_wu_lq_gen_c), .early_wu_lq_tag_c(early_wu_lq_tag_c), .early_wu_lq_v_c(early_wu_lq_v_c),
      .early_wu_lq_val_c(early_wu_lq_val_c), .ext_borrow_wb_ready_o(ext_borrow_wb_ready_o), .fp0_unit_busy(fp0_unit_busy), .fp1_unit_busy(fp1_unit_busy), .fp1_wb_ev(fp1_wb_ev),
      .fp1_wb_fflags(fp1_wb_fflags), .fp1_wb_hi16_w(fp1_wb_hi16_w), .fp1_wb_is_fp80_w(fp1_wb_is_fp80_w), .fp1_wb_is_int_borrow_w(fp1_wb_is_int_borrow_w), .fp1_wb_ready(fp1_wb_ready),
      .fp1_wb_valid(fp1_wb_valid), .fp_dst_mem(fp_dst_mem), .fp_flag_mem(fp_flag_mem), .fp_flag_v_mem(fp_flag_v_mem), .fp_int_borrow_ctr_q(fp_int_borrow_ctr_q),
      .fp_load_box_mem(fp_load_box_mem), .fp_req_ready(fp_req_ready), .fp_state_dep_mem(fp_state_dep_mem), .fp_state_wr_mem(fp_state_wr_mem), .fp_wb_ev(fp_wb_ev),
      .fp_wb_fflags(fp_wb_fflags), .fp_wb_hi16_w(fp_wb_hi16_w), .fp_wb_is_fp80_w(fp_wb_is_fp80_w), .fp_wb_is_int_borrow_w(fp_wb_is_int_borrow_w), .fp_wb_ready(fp_wb_ready),
      .fp_wb_valid(fp_wb_valid), .h_exec_mem(h_exec_mem), .h_guest_mem(h_guest_mem), .md0_unit_busy(md0_unit_busy), .md1_unit_busy(md1_unit_busy),
      .md1_wb2_ev(md1_wb2_ev), .md1_wb2_valid(md1_wb2_valid), .md_ctr(md_ctr), .md_req_ready(md_req_ready), .md_wb2_ev(md_wb2_ev),
      .md_wb2_valid(md_wb2_valid), .o_fp_commit_ctr(o_fp_commit_ctr), .o_fp_flags_ctr(o_fp_flags_ctr), .o_fp_issue_ctr(o_fp_issue_ctr), .o_fp_merge_ctr(o_fp_merge_ctr),
      .o_vec_alu_acc(o_vec_alu_acc), .o_vec_alu_elems(o_vec_alu_elems), .o_vec_alu_src_rd_ctr(o_vec_alu_src_rd_ctr), .o_vec_chain_accept_ctr(o_vec_chain_accept_ctr), .o_vec_chain_refuse_ctr(o_vec_chain_refuse_ctr),
      .o_vec_dbg0(o_vec_dbg0), .o_vec_dbg1(o_vec_dbg1), .o_vec_dbg2(o_vec_dbg2), .o_vec_desc_alloc_ctr(o_vec_desc_alloc_ctr), .o_vec_desc_release_ctr(o_vec_desc_release_ctr),
      .o_vec_elem_ctr(o_vec_elem_ctr), .o_vec_fault_ctr(o_vec_fault_ctr), .o_vec_lsu_req_ctr(o_vec_lsu_req_ctr), .o_vec_macro_ctr(o_vec_macro_ctr), .o_vec_retire_ctr(o_vec_retire_ctr),
      .o_vec_trap_ctr(o_vec_trap_ctr), .o_vec_vcsr(o_vec_vcsr), .o_vec_vill(o_vec_vill), .o_vec_vl(o_vec_vl), .o_vec_vlenb(o_vec_vlenb),
      .o_vec_vlmax(o_vec_vlmax), .o_vec_vrf_bad_ctr(o_vec_vrf_bad_ctr), .o_vec_vrf_banks(o_vec_vrf_banks), .o_vec_vrf_rd_ctr(o_vec_vrf_rd_ctr), .o_vec_vrf_rows(o_vec_vrf_rows),
      .o_vec_vrf_wr_ctr(o_vec_vrf_wr_ctr), .o_vec_vstart(o_vec_vstart), .o_vec_vtype(o_vec_vtype), .omni_wb_ready_c(omni_wb_ready_c), .pod_donor_local_exec_inc_o(pod_donor_local_exec_inc_o),
      .pod_donor_local_issue_inc_o(pod_donor_local_issue_inc_o), .pod_donor_local_wb_inc_o(pod_donor_local_wb_inc_o), .pod_donor_m_flush_o(pod_donor_m_flush_o), .pod_donor_m_ins0_pay_o(pod_donor_m_ins0_pay_o), .pod_donor_m_ins0_valid_o(pod_donor_m_ins0_valid_o),
      .pod_donor_m_ins1_pay_o(pod_donor_m_ins1_pay_o), .pod_donor_m_ins1_valid_o(pod_donor_m_ins1_valid_o), .pod_donor_m_md_pay_o(pod_donor_m_md_pay_o), .pod_donor_m_md_valid_o(pod_donor_m_md_valid_o), .pod_donor_m_pflush_head_o(pod_donor_m_pflush_head_o),
      .pod_donor_m_pflush_keep_o(pod_donor_m_pflush_keep_o), .pod_donor_m_pflush_v_o(pod_donor_m_pflush_v_o), .pod_donor_m_redir_ack_o(pod_donor_m_redir_ack_o), .pod_donor_m_wb_ready_o(pod_donor_m_wb_ready_o), .pod_donor_m_wu_pay_o(pod_donor_m_wu_pay_o),
      .pod_donor_m_wu_valid_o(pod_donor_m_wu_valid_o), .pod_donor_w_flush_busy_o(pod_donor_w_flush_busy_o), .pod_donor_w_iq_cnt_o(pod_donor_w_iq_cnt_o), .pod_donor_w_md_ready_o(pod_donor_w_md_ready_o), .pod_donor_w_md_wb_ev_o(pod_donor_w_md_wb_ev_o),
      .pod_donor_w_md_wb_valid_o(pod_donor_w_md_wb_valid_o), .pod_donor_w_redir_pay_o(pod_donor_w_redir_pay_o), .pod_donor_w_redir_valid_o(pod_donor_w_redir_valid_o), .pod_donor_w_wb_ev_o(pod_donor_w_wb_ev_o), .pod_donor_w_wb_valid_o(pod_donor_w_wb_valid_o),
      .pod_donor_worker_busy_o(pod_donor_worker_busy_o), .pod_donor_worker_exec_inc_o(pod_donor_worker_exec_inc_o), .port2_ev(port2_ev), .port2_valid(port2_valid), .port2b_ev(port2b_ev),
      .port2b_valid(port2b_valid), .redir_req_gen_p(redir_req_gen_p), .redir_req_idx_p(redir_req_idx_p), .redir_req_pc_p(redir_req_pc_p), .redir_req_taken_p(redir_req_taken_p),
      .redir_req_valid_p(redir_req_valid_p), .rob_cfi_ind_jalr_mem(rob_cfi_ind_jalr_mem), .rob_cfi_is_lpad_mem(rob_cfi_is_lpad_mem), .rob_cfi_lpad_imm_mem(rob_cfi_lpad_imm_mem), .rob_is_fetch_fault_mem(rob_is_fetch_fault_mem),
      .rob_slot_gen_q(rob_slot_gen_q)
  );
  logic                              vec_vs_dirty;
  mosaic_core_vec_subsys #(
      .VEC_ENABLE(VEC_ENABLE), .VEC_COMPACT_PIPE128(VEC_COMPACT_PIPE128), .ICG_EN(ICG_EN), .UVRF_W(UVRF_W), .CORE_HART_ID(CORE_HART_ID),
      .CORE_UVRF_EN(CORE_UVRF_EN)
  ) u_vec_subsys (
      .br_rec_fire_c(br_rec_fire_c), .clk(clk), .csr_addr(csr_addr), .csr_is_fe_pol(csr_is_fe_pol), .csr_priv(csr_priv),
      .csr_rdata(csr_rdata), .csr_v(csr_v), .csr_v_xl(csr_v_xl), .csr_vsstatus(csr_vsstatus), .cvm_overlay_fp_vec_c(cvm_overlay_fp_vec_c),
      .cvm_smc_replay_pend_w(cvm_smc_replay_pend_w), .dbuf_ctl(dbuf_ctl), .desc_wr_index(desc_wr_index), .desc_wr_valid(desc_wr_valid), .disp_sys_dst_gen(disp_sys_dst_gen),
      .disp_sys_dst_tag(disp_sys_dst_tag), .disp_sys_dst_x0(disp_sys_dst_x0), .disp_sys_id(disp_sys_id), .disp_sys_is_vec(disp_sys_is_vec), .disp_sys_src1_val(disp_sys_src1_val),
      .disp_sys_src2_val(disp_sys_src2_val), .disp_sys_valid(disp_sys_valid), .disp_sys_vec(disp_sys_vec), .fe_lbuf_pmp_any_en_c(fe_lbuf_pmp_any_en_c), .fe_policy_eff_c(fe_policy_eff_c),
      .fp_ret_wr_any_c(fp_ret_wr_any_c), .head_exc_trap(head_exc_trap), .irq_valid(irq_valid), .lane_quota_req_i(lane_quota_req_i), .lane_quota_val_i(lane_quota_val_i),
      .mem_path_idle(mem_path_idle), .o_csr_frm(o_csr_frm), .o_csr_mstatus(o_csr_mstatus), .omni_vec_vfix128_c(omni_vec_vfix128_c), .omni_vec_vfix256_c(omni_vec_vfix256_c),
      .omni_vec_vta_ovr_c(omni_vec_vta_ovr_c), .omni_vec_vta_val_c(omni_vec_vta_val_c), .omni_vec_vta_zero_c(omni_vec_vta_zero_c), .pmm_virt_c(pmm_virt_c), .recovering(recovering),
      .redirect_valid(redirect_valid), .rob_head_gen(rob_head_gen), .rob_head_index(rob_head_index), .rob_head_valid(rob_head_valid), .rob_retire_ack(rob_retire_ack),
      .rst(rst), .sys_csr_writes_q(sys_csr_writes_q), .sys_exec(sys_exec), .sys_head(sys_head), .sys_ins_ready_int(sys_ins_ready_int),
      .sys_src1_q(sys_src1_q), .sys_wb_valid(sys_wb_valid), .uc_vrep_cand_c(uc_vrep_cand_c), .uc_vrep_done_q(uc_vrep_done_q), .uc_vrep_fb_pulse_q(uc_vrep_fb_pulse_q),
      .uc_vrep_wr_active_c(uc_vrep_wr_active_c), .uc_vrep_wr_base_c(uc_vrep_wr_base_c), .uc_vrep_wr_data_c(uc_vrep_wr_data_c), .uc_vrep_wr_elem_c(uc_vrep_wr_elem_c), .uc_vrep_wr_lmul_c(uc_vrep_wr_lmul_c),
      .uc_vrep_wr_sew_c(uc_vrep_wr_sew_c), .uc_vrep_wr_valid_c(uc_vrep_wr_valid_c), .uv_cmt_rat_w(uv_cmt_rat_w), .uv_rd1_ready_w(uv_rd1_ready_w), .uv_rd1_rsp_data_w(uv_rd1_rsp_data_w),
      .uv_rd1_rsp_valid_w(uv_rd1_rsp_valid_w), .uv_rmw_live_c(uv_rmw_live_c), .uv_wb1_ready_w(uv_wb1_ready_w), .uv_wbq_nonempty_c(uv_wbq_nonempty_c), .vec_coalesce_dis_i(vec_coalesce_dis_i),
      .vec_fault_va_q(vec_fault_va_q), .vec_fault_va_valid_q(vec_fault_va_valid_q), .vec_lsu_mreq_ready(vec_lsu_mreq_ready), .vec_mem_req_ready(vec_mem_req_ready), .vec_mem_req_valid(vec_mem_req_valid),
      .vec_mem_rsp_fault_raw(vec_mem_rsp_fault_raw), .vec_mem_rsp_rdata(vec_mem_rsp_rdata), .vec_mem_rsp_valid(vec_mem_rsp_valid), .vec_pmm_i(vec_pmm_i), .vec_pmm_priv_c(vec_pmm_priv_c),
      .vec_wb_valid(vec_wb_valid), .vec_xl_busy_c(vec_xl_busy_c), .vec_xl_fault_code_q(vec_xl_fault_code_q), .vec_xl_fault_elem_q(vec_xl_fault_elem_q), .vec_xl_fault_field_q(vec_xl_fault_field_q),
      .vec_xl_fault_rsp_q(vec_xl_fault_rsp_q), .xlate_active_c(xlate_active_c), .csr_is_vec(csr_is_vec), .csr_rdata_final(csr_rdata_final), .fp_state_off_c(fp_state_off_c),
      .lane_quota(lane_quota), .lane_stop_admit(lane_stop_admit), .o_geom_cache_line_bytes(o_geom_cache_line_bytes), .o_geom_cache_sets(o_geom_cache_sets), .o_geom_cache_ways(o_geom_cache_ways),
      .o_geom_prf_banks(o_geom_prf_banks), .o_lane_abort_ctr(o_lane_abort_ctr), .o_lane_ack_ctr(o_lane_ack_ctr), .o_lane_ack_req_ctr(o_lane_ack_req_ctr), .o_lane_busy(o_lane_busy),
      .o_lane_elem_ctr(o_lane_elem_ctr), .o_lane_gen(o_lane_gen), .o_lane_macro_live(o_lane_macro_live), .o_lane_pub_mid_macro_ctr(o_lane_pub_mid_macro_ctr), .o_lane_publish_ctr(o_lane_publish_ctr),
      .o_lane_quota(o_lane_quota), .o_lane_quota_max(o_lane_quota_max), .o_lane_quota_reset(o_lane_quota_reset), .o_lane_req_mid_macro_ctr(o_lane_req_mid_macro_ctr), .o_lane_req_quota(o_lane_req_quota),
      .o_lane_stop_admit(o_lane_stop_admit), .o_vec_lsu_merge_ctr(o_vec_lsu_merge_ctr), .uv_rd1_tag_c(uv_rd1_tag_c), .uv_rd1_valid_c(uv_rd1_valid_c), .uv_vbuf_dirty_c(uv_vbuf_dirty_c),
      .uv_wb1_data_c(uv_wb1_data_c), .uv_wb1_tag_c(uv_wb1_tag_c), .uv_wb1_valid_c(uv_wb1_valid_c), .vec_alu_acc(vec_alu_acc), .vec_alu_cur(vec_alu_cur),
      .vec_alu_exec_valid(vec_alu_exec_valid), .vec_alu_sat(vec_alu_sat), .vec_alu_scalar(vec_alu_scalar), .vec_alu_src_rd_ctr(vec_alu_src_rd_ctr), .vec_alu_trace_elem(vec_alu_trace_elem),
      .vec_at_head(vec_at_head), .vec_block(vec_block), .vec_cfg_gen(vec_cfg_gen), .vec_chain_done(vec_chain_done), .vec_chain_fault(vec_chain_fault),
      .vec_chain_fault_elem(vec_chain_fault_elem), .vec_chain_gen(vec_chain_gen), .vec_chain_p_alloc_ready(vec_chain_p_alloc_ready), .vec_chain_p_wr_accept(vec_chain_p_wr_accept), .vec_chain_pkt_accept_ctr(vec_chain_pkt_accept_ctr),
      .vec_chain_pkt_refuse_ctr(vec_chain_pkt_refuse_ctr), .vec_chain_valid(vec_chain_valid), .vec_chain_vd(vec_chain_vd), .vec_csr_commit(vec_csr_commit), .vec_csr_illegal(vec_csr_illegal),
      .vec_csr_ready(vec_csr_ready), .vec_desc_accepting(vec_desc_accepting), .vec_desc_alloc_ctr(vec_desc_alloc_ctr), .vec_desc_cfg_legal(vec_desc_cfg_legal), .vec_desc_elem_count(vec_desc_elem_count),
      .vec_desc_elems_done(vec_desc_elems_done), .vec_desc_fault_code_out(vec_desc_fault_code_out), .vec_desc_fault_elem_out(vec_desc_fault_elem_out), .vec_desc_fault_valid_out(vec_desc_fault_valid_out), .vec_desc_illegal(vec_desc_illegal),
      .vec_desc_lmul_exp(vec_desc_lmul_exp), .vec_desc_reason(vec_desc_reason), .vec_desc_release_ctr(vec_desc_release_ctr), .vec_desc_rob_entries_used(vec_desc_rob_entries_used), .vec_desc_rob_gen(vec_desc_rob_gen),
      .vec_desc_rob_index(vec_desc_rob_index), .vec_desc_sew_log2(vec_desc_sew_log2), .vec_desc_uop_index(vec_desc_uop_index), .vec_desc_vd_out(vec_desc_vd_out), .vec_desc_vl(vec_desc_vl),
      .vec_desc_vstart(vec_desc_vstart), .vec_desc_vtype_legal(vec_desc_vtype_legal), .vec_elem_ctr(vec_elem_ctr), .vec_fault_ctr(vec_fault_ctr), .vec_fp_commit(vec_fp_commit),
      .vec_fp_commit_flags(vec_fp_commit_flags), .vec_index_q(vec_index_q), .vec_launch_unit(vec_launch_unit), .vec_lsu_busy(vec_lsu_busy), .vec_lsu_mreq_va(vec_lsu_mreq_va),
      .vec_lsu_mreq_valid(vec_lsu_mreq_valid), .vec_lsu_req_ctr(vec_lsu_req_ctr), .vec_macro_ctr(vec_macro_ctr), .vec_mem_req_elem(vec_mem_req_elem), .vec_mem_req_field(vec_mem_req_field),
      .vec_mem_req_size(vec_mem_req_size), .vec_mem_req_wdata(vec_mem_req_wdata), .vec_mem_req_we(vec_mem_req_we), .vec_mem_req_wmask(vec_mem_req_wmask), .vec_pay_q(vec_pay_q),
      .vec_pool_done(vec_pool_done), .vec_q_cnt_r(vec_q_cnt_r), .vec_q_has_mem_c(vec_q_has_mem_c), .vec_retire_ctr(vec_retire_ctr), .vec_rst_busy(vec_rst_busy),
      .vec_rst_complete(vec_rst_complete), .vec_rst_elems_committed(vec_rst_elems_committed), .vec_rst_fof_trim(vec_rst_fof_trim), .vec_rst_prefix_agree(vec_rst_prefix_agree), .vec_rst_restart_ready(vec_rst_restart_ready),
      .vec_rst_restart_vstart(vec_rst_restart_vstart), .vec_rst_retire_ok(vec_rst_retire_ok), .vec_rst_stop(vec_rst_stop), .vec_rst_vl_new(vec_rst_vl_new), .vec_rst_vl_write(vec_rst_vl_write),
      .vec_state_q(vec_state_q), .vec_trap_cause_q(vec_trap_cause_q), .vec_trap_ctr(vec_trap_ctr), .vec_trap_take(vec_trap_take), .vec_trap_tval_q(vec_trap_tval_q),
      .vec_valid_q(vec_valid_q), .vec_vcsr(vec_vcsr), .vec_vill(vec_vill), .vec_viq_live_c(vec_viq_live_c), .vec_viq_rob_idx_c(vec_viq_rob_idx_c),
      .vec_vl(vec_vl), .vec_vlenb(vec_vlenb), .vec_vlmax(vec_vlmax), .vec_vrf_banks(vec_vrf_banks), .vec_vrf_rd_bad_ctr(vec_vrf_rd_bad_ctr),
      .vec_vrf_rd_gnt_ctr(vec_vrf_rd_gnt_ctr), .vec_vrf_rows(vec_vrf_rows), .vec_vrf_wr_base(vec_vrf_wr_base), .vec_vrf_wr_data(vec_vrf_wr_data), .vec_vrf_wr_elem(vec_vrf_wr_elem),
      .vec_vrf_wr_gnt(vec_vrf_wr_gnt), .vec_vrf_wr_gnt_ctr(vec_vrf_wr_gnt_ctr), .vec_vrf_wr_lmul(vec_vrf_wr_lmul), .vec_vrf_wr_sew(vec_vrf_wr_sew), .vec_vrf_wr_valid(vec_vrf_wr_valid),
      .vec_vs_dirty(vec_vs_dirty), .vec_vstart(vec_vstart), .vec_vtype(vec_vtype), .vec_w_alu_elems(vec_w_alu_elems), .vec_wb_ev(vec_wb_ev),
      .vec_wb_want(vec_wb_want)
  );
  // ==========================================================================
  // 8. Writeback arbiter
  // ==========================================================================
  // Sources 0..CORE_CLUSTERS-1 are the per-cluster completion ports (one
  // mosaic_cluster each), source CORE_CLUSTERS is the shared-unit merge
  // (MUL/DIV + FP) and source CORE_CLUSTERS+1 is the memory/CSR path. The
  // producer set is generated from the configured cluster count, so every
  // legal fabric has exactly one WB producer per physical cluster and no
  // dangling or duplicated slot.
  logic [CORE_WB_SOURCES-1:0] core_wb_prod_valid, core_wb_prod_ready;
  mosaic_uop_pkg::wb_event_t core_wb_prod_ev [CORE_WB_SOURCES];
  logic                       core_fast_wb_v_c, core_fast_wb1_v_c;
  logic [CORE_WB_SEL_W-1:0]   core_fast_wb_idx_c, core_fast_wb1_idx_c;
  mosaic_uop_pkg::wb_event_t  core_fast_wb_ev_c, core_fast_wb1_ev_c;
  logic [CORE_EWB_N-1:0]                core_fast_wbx_en_c;
  logic [CORE_EWB_N*CORE_WB_SEL_W-1:0]  core_fast_wbx_idx_c;
  logic [CORE_EWB_N*CORE_WB_EV_W-1:0]   core_fast_wbx_ev_c;

  // Wave 20B Track 3: Parallel zero-`$mul` WB fast-bypass candidate mapper.
  // Replaces the 12-stage serial `ex_i` priority encoder (and `ex_i * CORE_WB_EV_W`
  // dynamic multiplier) with flat parallel LSB/2nd-LSB one-hot selection on 2-slot
  // configs (`W2` / `p0..p3`) and independent per-PRF-bank parallel one-hot selection
  // on multi-bank configs (`W4`).
  logic [CORE_FWB_CANDS-1:0]  core_fwb_cand_v_c;
  logic [CORE_WB_SEL_W-1:0]   core_fwb_cand_idx_c [0:CORE_FWB_CANDS-1];
  mosaic_uop_pkg::wb_event_t  core_fwb_cand_ev_c  [0:CORE_FWB_CANDS-1];

  always_comb begin : p_core_fwb_cands
    logic lq_fast_v_v, lq2_fast_v_v;
    int unsigned k;
    core_fwb_cand_v_c = '0;
    for (int unsigned i = 0; i < CORE_FWB_CANDS; i++) begin
      core_fwb_cand_idx_c[i] = {CORE_WB_SEL_W{1'b0}};
      core_fwb_cand_ev_c[i]  = '0;
    end
    lq_fast_v_v  = lq_result_valid && !lq_wb_uv_blk_c && !port3_taken_sys && !port3_taken_vec && !cas_q_hi_wb_pend_q;
    lq2_fast_v_v = CORE_DUAL_MEM && lq_result2_valid && !lq2_wb_uv_blk_c;
    k = 0;
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      core_fwb_cand_v_c[k]   = fe_fast_fetch_en_i && c_wb_valid[c];
      core_fwb_cand_idx_c[k] = CORE_WB_SEL_W'(c);
      core_fwb_cand_ev_c[k]  = c_wb_ev[c];
      k = k + 1;
    end
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      core_fwb_cand_v_c[k]   = CORE_CLU_DUAL_WB && fe_fast_fetch_en_i && c_wb1_valid[c];
      core_fwb_cand_idx_c[k] = CORE_WB_SEL_W'(CORE_CLUSTERS + c);
      core_fwb_cand_ev_c[k]  = c_wb1_ev[c];
      k = k + 1;
    end
    core_fwb_cand_v_c[k]   = fe_fast_fetch_en_i && port2_valid;
    core_fwb_cand_idx_c[k] = CORE_WB_SEL_W'(CORE_WB_SHARED_SRC);
    core_fwb_cand_ev_c[k]  = port2_ev;
    k = k + 1;
    core_fwb_cand_v_c[k]   = CORE_DUAL_FPMD && fe_fast_fetch_en_i && port2b_valid;
    core_fwb_cand_idx_c[k] = CORE_WB_SEL_W'(CORE_WB_SHARED2_SRC);
    core_fwb_cand_ev_c[k]  = port2b_ev;
    k = k + 1;
    core_fwb_cand_v_c[k]   = fe_fast_fetch_en_i && lq_fast_v_v;
    core_fwb_cand_idx_c[k] = CORE_WB_SEL_W'(CORE_WB_LSU_SRC);
    core_fwb_cand_ev_c[k]  = lq_wb_ev;
    k = k + 1;
    core_fwb_cand_v_c[k]   = fe_fast_fetch_en_i && lq2_fast_v_v;
    core_fwb_cand_idx_c[k] = CORE_WB_SEL_W'(CORE_WB_LSU2_SRC);
    core_fwb_cand_ev_c[k]  = lq2_wb_ev;
    k = k + 1;
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      core_fwb_cand_v_c[k]   = CORE_DUAL_DST && fe_fast_fetch_en_i && c_fus_wb_valid[c];
      core_fwb_cand_idx_c[k] = CORE_WB_SEL_W'(CORE_WB_FUS_BASE + c);
      core_fwb_cand_ev_c[k]  = c_fus_wb_ev[c];
      k = k + 1;
    end
    for (int unsigned c = 0; c < CORE_CLUSTERS; c++) begin
      core_fwb_cand_v_c[k]   = CORE_DUAL_DST && CORE_CLU_DUAL_FUS && fe_fast_fetch_en_i && c_fus_wb1_valid[c];
      core_fwb_cand_idx_c[k] = CORE_WB_SEL_W'(CORE_WB_FUS_BASE + CORE_CLUSTERS + c);
      core_fwb_cand_ev_c[k]  = c_fus_wb1_ev[c];
      k = k + 1;
    end
    core_fwb_cand_v_c[k]   = CORE_DUAL_DST && fe_fast_fetch_en_i && md_wb2_mux_valid;
    core_fwb_cand_idx_c[k] = CORE_WB_SEL_W'(CORE_WB_MD2_SRC);
    core_fwb_cand_ev_c[k]  = md_wb2_mux_ev;
  end

  generate
    if (CORE_EXTRA_WB == 0) begin : g_fwb_2slot
      assign core_fast_wbx_en_c  = '0;
      assign core_fast_wbx_idx_c = '0;
      assign core_fast_wbx_ev_c  = '0;
      always_comb begin : p_fwb_2slot_sel
        logic [CORE_FWB_CANDS-1:0] oh0_v, rem_v, oh1_v;
        logic [CORE_WB_SEL_W-1:0]  idx0_v, idx1_v;
        logic [CORE_WB_EV_W-1:0]   ev0_v, ev1_v;
        oh0_v  = core_fwb_cand_v_c & (~core_fwb_cand_v_c + {{(CORE_FWB_CANDS-1){1'b0}}, 1'b1});
        rem_v  = core_fwb_cand_v_c & ~oh0_v;
        oh1_v  = rem_v & (~rem_v + {{(CORE_FWB_CANDS-1){1'b0}}, 1'b1});
        idx0_v = '0;
        idx1_v = '0;
        ev0_v  = '0;
        ev1_v  = '0;
        for (int unsigned i = 0; i < CORE_FWB_CANDS; i++) begin
          if (oh0_v[i]) begin
            idx0_v = idx0_v | core_fwb_cand_idx_c[i];
            ev0_v  = ev0_v  | CORE_WB_EV_W'(core_fwb_cand_ev_c[i]);
          end
          if (oh1_v[i]) begin
            idx1_v = idx1_v | core_fwb_cand_idx_c[i];
            ev1_v  = ev1_v  | CORE_WB_EV_W'(core_fwb_cand_ev_c[i]);
          end
        end
        core_fast_wb_v_c    = |oh0_v;
        core_fast_wb_idx_c  = idx0_v;
        core_fast_wb_ev_c   = mosaic_uop_pkg::wb_event_t'(ev0_v);
        core_fast_wb1_v_c   = |oh1_v;
        core_fast_wb1_idx_c = idx1_v;
        core_fast_wb1_ev_c  = mosaic_uop_pkg::wb_event_t'(ev1_v);
      end
    end else begin : g_fwb_par
      // Parallel bidirectional 4-picker + flat per-slot OR-muxes (zero `$mul`,
      // 2x shallower than a serial priority chain, 100% lossless up to 4 active
      // completions of any destination/no-destination mix; `mosaic_wb_arbiter`
      // performs bank & idle-slot routing directly on `fp_en_c[0..SLOTS-1]`).
      localparam int unsigned CORE_FWB_SLOTS = 2 + CORE_EXTRA_WB;
      logic [CORE_FWB_SLOTS-1:0] fwb_slot_en_c;
      logic [CORE_WB_SEL_W-1:0]  fwb_slot_idx_c [0:CORE_FWB_SLOTS-1];
      logic [CORE_WB_EV_W-1:0]   fwb_slot_ev_c  [0:CORE_FWB_SLOTS-1];
      logic [CORE_FWB_CANDS-1:0] fwb_oh_c       [0:CORE_FWB_SLOTS-1];

      function automatic logic [CORE_FWB_CANDS-1:0] fwb_lsb_oh(
          input logic [CORE_FWB_CANDS-1:0] x
      );
        fwb_lsb_oh = x & (~x + {{(CORE_FWB_CANDS-1){1'b0}}, 1'b1});
      endfunction

      function automatic logic [CORE_FWB_CANDS-1:0] fwb_msb_oh(
          input logic [CORE_FWB_CANDS-1:0] x
      );
        logic [CORE_FWB_CANDS-1:0] rev_v, rev_oh_v, out_v;
        begin
          for (int unsigned b = 0; b < CORE_FWB_CANDS; b++) begin
            rev_v[b] = x[CORE_FWB_CANDS - 1 - b];
          end
          rev_oh_v = rev_v & (~rev_v + {{(CORE_FWB_CANDS-1){1'b0}}, 1'b1});
          for (int unsigned b = 0; b < CORE_FWB_CANDS; b++) begin
            out_v[b] = rev_oh_v[CORE_FWB_CANDS - 1 - b];
          end
          fwb_msb_oh = out_v;
        end
      endfunction

      always_comb begin : p_fwb_par_oh
        logic [CORE_FWB_CANDS-1:0] lsb0_v, msb0_v, lsb1_v, msb1_v, rem_v;
        lsb0_v = fwb_lsb_oh(core_fwb_cand_v_c);
        msb0_v = fwb_msb_oh(core_fwb_cand_v_c);
        lsb1_v = fwb_lsb_oh(core_fwb_cand_v_c & ~lsb0_v);
        msb1_v = fwb_msb_oh(core_fwb_cand_v_c & ~msb0_v);
        fwb_oh_c[0] = lsb0_v;
        fwb_oh_c[1] = msb0_v & ~lsb0_v;
        fwb_oh_c[2] = lsb1_v & ~msb0_v;
        if (CORE_FWB_SLOTS > 3) begin
          fwb_oh_c[3] = msb1_v & ~lsb0_v & ~lsb1_v;
        end
        rem_v = core_fwb_cand_v_c & ~lsb0_v & ~msb0_v & ~lsb1_v & ~msb1_v;
        for (int unsigned s = 4; s < CORE_FWB_SLOTS; s++) begin
          fwb_oh_c[s] = fwb_lsb_oh(rem_v);
          rem_v       = rem_v & ~fwb_oh_c[s];
        end
      end

      for (genvar gs = 0; gs < CORE_FWB_SLOTS; gs++) begin : g_fwb_slot
        always_comb begin : p_fwb_slot_mux
          logic [CORE_WB_SEL_W-1:0] s_idx_v;
          logic [CORE_WB_EV_W-1:0]  s_ev_v;
          s_idx_v = '0;
          s_ev_v  = '0;
          for (int unsigned i = 0; i < CORE_FWB_CANDS; i++) begin
            if (fwb_oh_c[gs][i]) begin
              s_idx_v = s_idx_v | core_fwb_cand_idx_c[i];
              s_ev_v  = s_ev_v  | CORE_WB_EV_W'(core_fwb_cand_ev_c[i]);
            end
          end
          fwb_slot_en_c[gs]  = |fwb_oh_c[gs];
          fwb_slot_idx_c[gs] = s_idx_v;
          fwb_slot_ev_c[gs]  = s_ev_v;
        end
      end

      assign core_fast_wb_v_c    = fwb_slot_en_c[0];
      assign core_fast_wb_idx_c  = fwb_slot_idx_c[0];
      assign core_fast_wb_ev_c   = mosaic_uop_pkg::wb_event_t'(fwb_slot_ev_c[0]);
      assign core_fast_wb1_v_c   = fwb_slot_en_c[1];
      assign core_fast_wb1_idx_c = fwb_slot_idx_c[1];
      assign core_fast_wb1_ev_c  = mosaic_uop_pkg::wb_event_t'(fwb_slot_ev_c[1]);
      for (genvar gx = 0; gx < CORE_EXTRA_WB; gx++) begin : g_fwb_wbx_wire
        assign core_fast_wbx_en_c[gx] = fwb_slot_en_c[2 + gx];
        assign core_fast_wbx_idx_c[gx*CORE_WB_SEL_W +: CORE_WB_SEL_W] = fwb_slot_idx_c[2 + gx];
        assign core_fast_wbx_ev_c[gx*CORE_WB_EV_W +: CORE_WB_EV_W]   = fwb_slot_ev_c[2 + gx];
      end
    end
  endgenerate

  for (genvar c = 0; c < CORE_CLUSTERS; c++) begin : g_wb_clu_prod
    assign core_wb_prod_valid[c] = c_wb_valid[c];
    assign core_wb_prod_ev[c]    = c_wb_ev[c];
    assign c_wb_ready[c]         = core_wb_prod_ready[c];
    if (CORE_CLU_DUAL_WB) begin : g_wb1_prod
      assign core_wb_prod_valid[CORE_CLUSTERS + c] = c_wb1_valid[c];
      assign core_wb_prod_ev[CORE_CLUSTERS + c]    = c_wb1_ev[c];
      assign c_wb1_ready[c]                        = core_wb_prod_ready[CORE_CLUSTERS + c];
    end else begin : g_no_wb1_prod
      assign c_wb1_ready[c] = 1'b0;
    end
    if (CORE_DUAL_DST) begin : g_fus_wb_prod
      assign core_wb_prod_valid[CORE_WB_FUS_BASE + c] = c_fus_wb_valid[c];
      assign core_wb_prod_ev[CORE_WB_FUS_BASE + c]    = c_fus_wb_ev[c];
      assign c_fus_wb_ready[c]                        = core_wb_prod_ready[CORE_WB_FUS_BASE + c];
      if (CORE_CLU_DUAL_FUS) begin : g_fus_wb1_prod
        assign core_wb_prod_valid[CORE_WB_FUS_BASE + CORE_CLUSTERS + c] = c_fus_wb1_valid[c];
        assign core_wb_prod_ev[CORE_WB_FUS_BASE + CORE_CLUSTERS + c]    = c_fus_wb1_ev[c];
        assign c_fus_wb1_ready[c]                                       = core_wb_prod_ready[CORE_WB_FUS_BASE + CORE_CLUSTERS + c];
      end else begin : g_no_fus_wb1_prod
        assign c_fus_wb1_ready[c] = 1'b1;
      end
    end else begin : g_no_fus_wb_prod
      assign c_fus_wb_ready[c]  = 1'b1;
      assign c_fus_wb1_ready[c] = 1'b1;
    end
  end
  assign md_wb2_mux_valid = md_wb2_valid || (CORE_DUAL_FPMD && md1_wb2_valid);
  assign md_wb2_mux_ev    = md_wb2_valid ? md_wb2_ev : md1_wb2_ev;
  always_comb begin
    core_wb_prod_valid[CORE_WB_SHARED_SRC] = port2_valid;
    core_wb_prod_ev[CORE_WB_SHARED_SRC]    = port2_ev;
    core_wb_prod_valid[CORE_WB_LSU_SRC]    = wb3_valid;
    core_wb_prod_ev[CORE_WB_LSU_SRC]       = wb3_ev;
    if (CORE_WB_HAS_ST_PORT) begin
      core_wb_prod_valid[CORE_WB_STORE_SRC] = store_cmp_valid;
      core_wb_prod_ev[CORE_WB_STORE_SRC]    = store_wb_ev;
    end
    if (CORE_DUAL_MEM) begin
      core_wb_prod_valid[CORE_WB_LSU2_SRC] = lq_result2_valid && !lq2_wb_uv_blk_c;
      core_wb_prod_ev[CORE_WB_LSU2_SRC]    = lq2_wb_ev;
    end
    if (CORE_DUAL_FPMD) begin
      core_wb_prod_valid[CORE_WB_SHARED2_SRC] = port2b_valid;
      core_wb_prod_ev[CORE_WB_SHARED2_SRC]    = port2b_ev;
    end
    if (CORE_WB_HAS_ST_PORT && CORE_DUAL_MEM) begin
      core_wb_prod_valid[CORE_WB_STORE2_SRC] = store2_cmp_valid;
      core_wb_prod_ev[CORE_WB_STORE2_SRC]    = store2_wb_ev;
    end
    if (CORE_DUAL_DST) begin
      core_wb_prod_valid[CORE_WB_MD2_SRC] = md_wb2_mux_valid;
      core_wb_prod_ev[CORE_WB_MD2_SRC]    = md_wb2_mux_ev;
    end
    port2_ready         = core_wb_prod_ready[CORE_WB_SHARED_SRC];
    port2b_ready        = CORE_DUAL_FPMD ? core_wb_prod_ready[CORE_WB_SHARED2_SRC] : 1'b0;
    lsu_wb_ready_int    = core_wb_prod_ready[CORE_WB_LSU_SRC];
    store_wb_ready_int  = CORE_WB_HAS_ST_PORT ? core_wb_prod_ready[CORE_WB_STORE_SRC] : lsu_wb_ready_int;
    store2_wb_ready_int = (CORE_WB_HAS_ST_PORT && CORE_DUAL_MEM)
                          ? core_wb_prod_ready[CORE_WB_STORE2_SRC] : 1'b0;
    lq_result2_ready    = CORE_DUAL_MEM ? (core_wb_prod_ready[CORE_WB_LSU2_SRC] && !lq2_wb_uv_blk_c) : 1'b0;
    md_wb2_ready        = CORE_DUAL_DST ? core_wb_prod_ready[CORE_WB_MD2_SRC] : 1'b1;
    md1_wb2_ready       = (CORE_DUAL_DST && CORE_DUAL_FPMD)
                        ? (core_wb_prod_ready[CORE_WB_MD2_SRC] && !md_wb2_valid) : 1'b1;
  end
  mosaic_wb_arbiter #(
      .SOURCES (CORE_WB_SOURCES),
      .EXTRA_WB(CORE_EXTRA_WB),
      .EXTRA_RQ(CORE_DSP_EXTRA_RQ)
  ) u_wb (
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
      .o_pub1_value        (o_wb_pub1_value),
      .fast_wbx_en_i       (core_fast_wbx_en_c),
      .fast_wbx_idx_i      (core_fast_wbx_idx_c),
      .fast_wbx_ev_i       (core_fast_wbx_ev_c),
      .ren_wbx_valid       (ren_wbx_valid),
      .ren_wbx_tag         (ren_wbx_tag),
      .ren_wbx_gen         (ren_wbx_gen),
      .ren_wbx_accepted    (ren_wbx_accepted),
      .ren_wbx_stale       (ren_wbx_stale),
      .ren_wbx_duplicate   (ren_wbx_duplicate),
      .rob_cmpx_valid      (rob_cmpx_valid),
      .rob_cmpx_index      (rob_cmpx_index),
      .rob_cmpx_gen        (rob_cmpx_gen),
      .rob_cmpx_uop        (rob_cmpx_uop),
      .rob_cmpx_exc        (rob_cmpx_exc),
      .rob_cmpx_accepted   (rob_cmpx_accepted),
      .rob_cmpx_duplicate  (rob_cmpx_duplicate),
      .rob_cmpx_stale      (rob_cmpx_stale),
      .rob_cmpx_bad_uop    (rob_cmpx_bad_uop),
      .wux_valid           (wux_valid),
      .wux_tag             (wux_tag),
      .wux_gen             (wux_gen),
      .wux_val             (wux_val),
      .o_pubx_valid        (o_wb_pubx_valid),
      .o_pubx_index        (o_wb_pubx_index),
      .o_pubx_gen          (o_wb_pubx_gen),
      .o_pubx_value        (o_wb_pubx_value),
      .qx_valid_i          (disp_rqx_valid),
      .qx_tag_i            (disp_rqx_tag),
      .qx_gen_i            (disp_rqx_gen),
      .qx_written_o        (disp_rqx_written)
  );

  // ==========================================================================
  // 9. PRF
  // ==========================================================================
  // Wave 13B-5 / 14C-2 (Zacas): 1-cycle committed PRF read for scalar `amocas`
  // expected value `x[rd]` at `cas_take_c`, plus 2 follow-on cycles (`cas_q_prep_q`)
  // for RV64 `amocas.q` to fetch `x[rd+1]` and `x[rs2+1]` from the committed PRF.
  // Zero overhead when not executing `amocas`.
  logic [CORE_PRF_BANK_W-1:0] cas_prf_bank_c;
  assign cas_rd_c      = (cas_q_prep_q == 2'd1)
                         ? ((ser_hold_cas_rd_q != 5'd0) ? (ser_hold_cas_rd_q + 5'd1) : 5'd0)
                         : ((cas_q_prep_q == 2'd2)
                            ? ((ser_hold_cas_rs2_q != 5'd0) ? (ser_hold_cas_rs2_q + 5'd1) : 5'd0)
                            : desc_rd[0]);
  assign cas_cmt_tag_c = ren_cmt_map[cas_rd_c * CORE_MAP_W +: CORE_TAG_W];
  assign cas_cmt_gen_c = ren_cmt_map[cas_rd_c * CORE_MAP_W + CORE_TAG_W +: CORE_IGEN_W];
  if (CORE_BANKS <= 1) begin : g_cas_bank_1
    assign cas_prf_bank_c = {CORE_PRF_BANK_W{1'b0}};
  end else if (CORE_PRF_BANKS_POW2) begin : g_cas_bank_pow2
    assign cas_prf_bank_c = cas_cmt_tag_c[CORE_PRF_BANK_W-1:0];
  end else begin : g_cas_bank_nonpow2
    // Iterative conditional subtraction (zero hardware $mod divider even for non-pow2 banks)
    always_comb begin : p_cas_bank_nonpow2
      logic [CORE_TAG_W-1:0] rem_v;
      rem_v = cas_cmt_tag_c;
      for (int unsigned k = 0; k < 16; k++) begin
        if (rem_v >= CORE_TAG_W'(CORE_BANKS)) begin
          rem_v = rem_v - CORE_TAG_W'(CORE_BANKS);
        end
      end
      cas_prf_bank_c = rem_v[CORE_PRF_BANK_W-1:0];
    end
  end
  assign cas_prf_rd_en_c = (cas_take_c || (cas_q_prep_q != 2'd0)) &&
                           (cas_rd_c != 5'd0) &&
                           (cas_cmt_tag_c != {CORE_TAG_W{1'b0}});

  // W4 v4.0: Commit-time e0..e7 -> f0..f7 save-mirror read from u_prf
  logic [CORE_PRF_BANK_W-1:0] mir_save_bank_c;
  if (CORE_BANKS <= 1) begin : g_mir_bank_1
    assign mir_save_bank_c = {CORE_PRF_BANK_W{1'b0}};
  end else if (CORE_PRF_BANKS_POW2) begin : g_mir_bank_pow2
    assign mir_save_bank_c = rob_head_tag[0][CORE_PRF_BANK_W-1:0];
  end else begin : g_mir_bank_nonpow2
    always_comb begin : p_mir_bank_nonpow2
      logic [CORE_TAG_W-1:0] rem_v;
      rem_v = rob_head_tag[0];
      for (int unsigned k = 0; k < 16; k++) begin
        if (rem_v >= CORE_TAG_W'(CORE_BANKS)) rem_v = rem_v - CORE_TAG_W'(CORE_BANKS);
      end
      mir_save_bank_c = rem_v[CORE_PRF_BANK_W-1:0];
    end
  end
  assign mir_save_rd_en_c = CORE_UVRF_EN && cvm_overlay_fp_vec_c &&
                            !cas_prf_rd_en_c && !uv_mir_wr_full_c &&
                            rob_head_valid[0] && rob_head_ready[0] && !rob_head_exc[0] &&
                            rob_ext_persist_wr_q[rob_head_index[0]] &&
                            (rob_head_tag[0] != {CORE_TAG_W{1'b0}}) &&
                            (32'(rob_head_tag[0]) < 32'(CORE_PRF_N));

  logic [CORE_BANKS-1:0] prf_rd2_valid_eff;
  always_comb begin
    prf_rd_valid_eff  = prf_rd_valid;
    prf_rd_tag_eff    = prf_rd_tag;
    prf_rd_gen_eff    = prf_rd_gen;
    prf_rd2_valid_eff = CORE_DUAL_PRF_RD ? prf_rd2_valid : {CORE_BANKS{1'b0}};
    // Mask UVRF tags (>= CORE_UVRF_TAG_BASE) away from integer u_prf
    if (CORE_UVRF_EN) begin
      for (int unsigned b = 0; b < CORE_BANKS; b++) begin
        if (32'(prf_rd_tag[b*CORE_TAG_W +: CORE_TAG_W]) >= 32'(CORE_UVRF_TAG_BASE)) begin
          prf_rd_valid_eff[b] = 1'b0;
        end
        if (CORE_DUAL_PRF_RD &&
            (32'(prf_rd2_tag[b*CORE_TAG_W +: CORE_TAG_W]) >= 32'(CORE_UVRF_TAG_BASE))) begin
          prf_rd2_valid_eff[b] = 1'b0;
        end
      end
    end
    if (cas_prf_rd_en_c) begin
      prf_rd_valid_eff[cas_prf_bank_c] = 1'b1;
      prf_rd_tag_eff[cas_prf_bank_c * CORE_TAG_W +: CORE_TAG_W] = cas_cmt_tag_c;
      prf_rd_gen_eff[cas_prf_bank_c * CORE_PGEN_W +: CORE_PGEN_W] =
          {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, cas_cmt_gen_c};
    end else if (mir_save_rd_en_c) begin
      prf_rd_valid_eff[mir_save_bank_c] = 1'b1;
      prf_rd_tag_eff[mir_save_bank_c * CORE_TAG_W +: CORE_TAG_W] = rob_head_tag[0];
      prf_rd_gen_eff[mir_save_bank_c * CORE_PGEN_W +: CORE_PGEN_W] =
          {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, desc_gen[0][CORE_IGEN_W-1:0]};
    end
  end
  assign disp_prf_rsp_valid = cas_prf_rd_en_c
      ? (prf_rsp_valid & ~({{(CORE_BANKS-1){1'b0}}, 1'b1} << cas_prf_bank_c))
      : (mir_save_rd_en_c
         ? (prf_rsp_valid & ~({{(CORE_BANKS-1){1'b0}}, 1'b1} << mir_save_bank_c))
         : prf_rsp_valid);
  assign cas_exp_val_c      = cas_prf_rd_en_c
                            ? (prf_rsp_never[cas_prf_bank_c]
                               ? {CORE_XLEN{1'b0}}
                               : prf_rsp_data[cas_prf_bank_c * CORE_XLEN +: CORE_XLEN])
                            : {CORE_XLEN{1'b0}};
  assign mir_save_val_c     = mir_save_rd_en_c
                            ? (prf_rsp_never[mir_save_bank_c]
                               ? {CORE_XLEN{1'b0}}
                               : prf_rsp_data[mir_save_bank_c * CORE_XLEN +: CORE_XLEN])
                            : {CORE_XLEN{1'b0}};

  // Merge f0..f7 -> e0..e7 mirror-restore writes into u_prf write ports
  always_comb begin : comb_prf_wr_eff
    logic [CORE_PRF_BANK_W-1:0] mb_v;
    mb_v                 = {CORE_PRF_BANK_W{1'b0}};
    prf_wr_en_eff        = prf_wr_en;
    prf_wr_gen_valid_eff = prf_wr_gen_valid;
    prf_wr_tag_eff       = prf_wr_tag;
    prf_wr_gen_eff       = prf_wr_gen;
    prf_wr_data_eff      = prf_wr_data;
    if (CORE_UVRF_EN && mir_rest_prf_wr_en_c) begin
      mb_v = (CORE_BANKS <= 1) ? {CORE_PRF_BANK_W{1'b0}} : mir_rest_prf_wr_tag_c[CORE_PRF_BANK_W-1:0];
      prf_wr_en_eff[mb_v]                               = 1'b1;
      prf_wr_gen_valid_eff[mb_v]                        = 1'b1;
      prf_wr_tag_eff[mb_v*CORE_TAG_W   +: CORE_TAG_W]   = mir_rest_prf_wr_tag_c;
      prf_wr_gen_eff[mb_v*CORE_PGEN_W  +: CORE_PGEN_W]  = {{(CORE_PGEN_W - CORE_IGEN_W){1'b0}}, mir_rest_prf_wr_gen_c};
      prf_wr_data_eff[mb_v*CORE_XLEN   +: CORE_XLEN]    = mir_rest_prf_wr_data_c;
    end
  end

  // Wave 13C-3: `u_disp` routes every `prf_rd*`/`prf_rd2*` slot strictly to
  // `tag_to_bank(tag)` and `cas_prf_rd_en_c` routes strictly to `cas_prf_bank_c`,
  // so `BANK_LOCAL_RD=1'b1` is provably bit-exact with zero cross-bank crossbar;
  // `DUAL_RD=CORE_DUAL_PRF_RD` also prunes the unused 2nd read port on 1-wide tiers.
  mosaic_prf #(
      .BANK_LOCAL_RD (1'b1),
      .DUAL_RD       (CORE_DUAL_PRF_RD),
      .ICG_EN        (ICG_EN)
  ) u_prf (
      .clk_i               (clk),
      .rst_i               (rst),
      .wr_en_i             (prf_wr_en_eff),
      .wr_gen_valid_i      (prf_wr_gen_valid_eff),
      .wr_tag_i            (prf_wr_tag_eff),
      .wr_gen_i            (prf_wr_gen_eff),
      .wr_data_i           (prf_wr_data_eff),
      .rd_valid_i          (prf_rd_valid_eff),
      .rd_ready_o          (),
      .rd_tag_i            (prf_rd_tag_eff),
      .rd_gen_i            (prf_rd_gen_eff),
      .rsp_valid_o         (prf_rsp_valid),
      .rsp_tag_o           (),
      .rsp_gen_o           (),
      .rsp_data_o          (prf_rsp_data),
      .rsp_gen_mismatch_o  (prf_rsp_bad),
      .rsp_never_written_o (prf_rsp_never),
      .rd2_valid_i         (prf_rd2_valid_eff),
      .rd2_ready_o         (),
      .rd2_tag_i           (prf_rd2_tag),
      .rd2_gen_i           (prf_rd2_gen),
      .rsp2_valid_o        (prf_rsp2_valid),
      .rsp2_tag_o          (),
      .rsp2_gen_o          (),
      .rsp2_data_o         (prf_rsp2_data),
      .rsp2_gen_mismatch_o (prf_rsp2_bad),
      .rsp2_never_written_o(prf_rsp2_never),
      .o_wr_ctr            (),
      .o_rd_ctr            (),
      .o_conflict_ctr      (),
      .o_mismatch_ctr      (),
      .o_invalid_ctr       (),
      .o_busy              ()
  );

`ifndef SYNTHESIS
  // Simulation-only PRF shadow for 100% bit-exact `ev_value` trace on
  // move-eliminated instructions (0 synthesis gates).
  logic [CORE_XLEN-1:0] sim_prf_val_q [0:CORE_PRF_N-1];
  always_ff @(posedge clk) begin : sim_prf_shadow_ff
    if (rst) begin
      for (int unsigned t = 0; t < CORE_PRF_N; t++) begin
        sim_prf_val_q[t] <= {CORE_XLEN{1'b0}};
      end
    end else begin
      for (int unsigned b = 0; b < CORE_BANKS; b++) begin
        if (prf_wr_en_eff[b] &&
            (prf_wr_tag_eff[b*CORE_TAG_W +: CORE_TAG_W] != {CORE_TAG_W{1'b0}}) &&
            (32'(prf_wr_tag_eff[b*CORE_TAG_W +: CORE_TAG_W]) < 32'(CORE_PRF_N))) begin
          sim_prf_val_q[prf_wr_tag_eff[b*CORE_TAG_W +: CORE_TAG_W]] <=
              prf_wr_data_eff[b*CORE_XLEN +: CORE_XLEN];
        end
      end
    end
  end
`endif

  // ==========================================================================
  // 10. Dispatch
  // ==========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] disp_exhausted_ctr, disp_squashed_ctr, disp_stall_ctr;
  logic [31:0] disp_rob_full_ctr,  disp_queue_stall_ctr;
  logic        disp_queue_full;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_dispatch #(
      .LANES           (CORE_ALLOC_N),
      .EXTRA_WU        (CORE_EXTRA_WU),
      .EXTRA_RQ        (CORE_DSP_EXTRA_RQ),
      .DUAL_PRF_RD     (CORE_DUAL_PRF_RD),
      .ENABLE_QMAP_OBS (GENERATE_UNCONV)
  ) u_disp (
      .clk              (clk),
      .rst              (rst),
      .fab_dyn          (fab_dyn_steer),
      .fab_sched_mode   (fab_sched_mode_i),
      .dec_valid        (dbuf_valid_disp),
      .dec_ctl          (dbuf_ctl_disp),
      .dec_pc           (dbuf_pc),
      .dec_len          (dbuf_len),
      .dec_bits         (dbuf_bits),
      .alloc_req        (ren_alloc_req),
      .alloc_rd         (alloc_rd_w),
      .alloc_is_fp      (ren_alloc_is_fp),
      .alloc_accepted   (ren_alloc_accepted),
      .alloc_exhausted  (ren_alloc_exhausted),
      .alloc_squashed   (ren_alloc_squashed),
      .alloc_is_x0      (ren_alloc_is_x0_eff),
      .alloc_new_valid  (ren_alloc_new_valid_eff),
      .alloc_new_tag    (ren_new_tag_disp_eff),
      .alloc_new_gen    (ren_new_gen_eff),
      .alloc_dst2_tag_i (ren_dst2_tag),
      .alloc_dst2_gen_i (ren_dst2_gen),
      .rs_addr          (ren_rs_addr),
      .rs_is_fp         (ren_rs_is_fp),
      .rs_is_x0         (ren_rs_is_x0_eff),
      .rs_bypass        (ren_rs_bypass_eff),
      .rs_tag           (ren_rs_tag_eff),
      .rs_gen           (ren_rs_gen_eff),
      .gen_valid        (ren_gen_valid_eff),
      .rob_free_count   ((POD_DONOR_CAPABLE && !pod_donor_master_en_i)
                         ? ((rob_occupied >= CORE_OCC_W'(CORE_ROB_N / 2))
                            ? {CORE_OCC_W{1'b0}}
                            : (CORE_OCC_W'(CORE_ROB_N / 2) - rob_occupied))
                         : rob_free_rob),
      .rename_free_count(CORE_PIPE_RENAME ? (CORE_TAG_W+1)'(CORE_PRF_N) : ren_free_count),
      .rename_journal_free_count(CORE_PIPE_RENAME ? $bits(ren_journal_free_count)'(CORE_ROB_N) : ren_journal_free_count),
      .atomic_bundle_i  (CORE_PIPE_RENAME),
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
      .mem_ins_imm      (disp_mem_imm_raw),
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
      .mem_ins_st_wb_val_o (disp_mem_st_wb_val),
      .mem_ins_br_valid_o  (disp_mem_br_valid),
      .mem_ins_br_taken_o  (disp_mem_br_taken),
      .mem_ins_aux_wb_valid_o(disp_mem_aux_wb_valid),
      .mem_ins_aux_wb_tag_o  (disp_mem_aux_wb_tag),
      .mem_ins_aux_wb_gen_o  (disp_mem_aux_wb_gen),
      .mem_ins_aux_wb_val_o  (disp_mem_aux_wb_val),
      .mem_ins_agu_rs1_o     (disp_mem_agu_rs1),
      .mem_ins_agu_rs2_o     (disp_mem_agu_rs2),
      .mem_ins_agu_scale_o   (disp_mem_agu_scale),
      // -------------------------------------------- 2nd parallel memory insert
      .mem_ins2_valid      (disp_mem2_valid),
      .mem_ins2_ready      (disp_mem2_ready),
      .mem_ins2_is_store   (disp_mem2_is_store),
      .mem_ins2_is_fp      (disp_mem2_is_fp),
      .mem_ins2_id         (disp_mem2_id),
      .mem_ins2_base       (disp_mem2_base),
      .mem_ins2_imm        (disp_mem2_imm_raw),
      .mem_ins2_size       (disp_mem2_size),
      .mem_ins2_signed     (disp_mem2_signed),
      .mem_ins2_data       (disp_mem2_data),
      .mem_ins2_dst_tag    (disp_mem2_dst_tag),
      .mem_ins2_dst_gen    (disp_mem2_dst_gen),
      .mem_ins2_dst_x0     (disp_mem2_dst_x0),
      .mem_ins2_data_valid_o(disp_mem2_data_valid),
      .mem_ins2_data_tag_o (disp_mem2_data_tag),
      .mem_ins2_data_gen_o (disp_mem2_data_gen),
      .mem_ins2_st_wb_val_o(disp_mem2_st_wb_val),
      .mem_ins2_br_valid_o (disp_mem2_br_valid),
      .mem_ins2_br_taken_o (disp_mem2_br_taken),
      .mem_ins2_agu_rs1_o  (disp_mem2_agu_rs1),
      .mem_ins2_agu_rs2_o  (disp_mem2_agu_rs2),
      .mem_ins2_agu_scale_o(disp_mem2_agu_scale),
      // ----------------------------------- 3rd asymmetric memory insert (2L+1S)
      .mem_ins3_valid      (disp_mem3_valid),
      .mem_ins3_ready      (disp_mem3_ready),
      .mem_ins3_is_store   (disp_mem3_is_store),
      .mem_ins3_is_fp      (disp_mem3_is_fp),
      .mem_ins3_id         (disp_mem3_id),
      .mem_ins3_base       (disp_mem3_base),
      .mem_ins3_imm        (disp_mem3_imm_raw),
      .mem_ins3_size       (disp_mem3_size),
      .mem_ins3_signed     (disp_mem3_signed),
      .mem_ins3_data       (disp_mem3_data),
      .mem_ins3_dst_tag    (disp_mem3_dst_tag),
      .mem_ins3_dst_gen    (disp_mem3_dst_gen),
      .mem_ins3_dst_x0     (disp_mem3_dst_x0),
      .mem_ins3_data_valid_o(disp_mem3_data_valid),
      .mem_ins3_data_tag_o (disp_mem3_data_tag),
      .mem_ins3_data_gen_o (disp_mem3_data_gen),
      .mem_ins3_st_wb_val_o(disp_mem3_st_wb_val),
      .mem_ins3_br_valid_o (disp_mem3_br_valid),
      .mem_ins3_br_taken_o (disp_mem3_br_taken),
      .mem_ins3_agu_rs1_o  (disp_mem3_agu_rs1),
      .mem_ins3_agu_rs2_o  (disp_mem3_agu_rs2),
      .mem_ins3_agu_scale_o(disp_mem3_agu_scale),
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
      .rq_written       (disp_rq_written_eff),
      .rqx_valid_o      (disp_rqx_valid),
      .rqx_tag_o        (disp_rqx_tag),
      .rqx_gen_o        (disp_rqx_gen),
      .rqx_written_i    (disp_rqx_written_eff),
      .prf_rd_valid     (prf_rd_valid),
      .prf_rd_tag       (prf_rd_tag),
      .prf_rd_gen       (prf_rd_gen),
      .prf_rsp_valid    (disp_prf_rsp_valid_eff),
      .prf_rsp_gen_mismatch (disp_prf_rsp_bad_eff),
      .prf_rsp_never_written(disp_prf_rsp_never_eff),
      .prf_rsp_data     (disp_prf_rsp_data_eff),
      .prf_rd2_valid    (prf_rd2_valid),
      .prf_rd2_tag      (prf_rd2_tag),
      .prf_rd2_gen      (prf_rd2_gen),
      .prf_rsp2_valid   (disp_prf_rsp2_valid_eff),
      .prf_rsp2_gen_mismatch (disp_prf_rsp2_bad_eff),
      .prf_rsp2_never_written(disp_prf_rsp2_never_eff),
      .prf_rsp2_data    (disp_prf_rsp2_data_eff),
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
      .c_ins1_valid    (c_ins1_valid),
      .c_ins1_ready    (c_ins1_ready),
      .c_ins1_uop      (c_ins1_uop),
      .c_ins1_meta     (c_ins1_meta),
      .c_ins1_imm      (c_ins1_imm),
      .c_ins1_src1_tag (c_ins1_s1_tag),
      .c_ins1_src1_gen (c_ins1_s1_gen),
      .c_ins1_src1_ready(c_ins1_s1_rdy),
      .c_ins1_src1_val (c_ins1_s1_val),
      .c_ins1_src2_tag (c_ins1_s2_tag),
      .c_ins1_src2_gen (c_ins1_s2_gen),
      .c_ins1_src2_ready(c_ins1_s2_rdy),
      .c_ins1_src2_val (c_ins1_s2_val),
      .c_ins1_src3_tag (c_ins1_s3_tag),
      .c_ins1_src3_gen (c_ins1_s3_gen),
      .c_ins1_src3_ready(c_ins1_s3_rdy),
      .c_ins1_src3_val (c_ins1_s3_val),
      .c_ins1_dst_tag  (c_ins1_dst_tag),
      .c_ins1_dst_gen  (c_ins1_dst_gen),
      .c_count_i       (c_count_disp),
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
      .wux_valid_i       (core_wux_valid),
      .wux_tag_i         (core_wux_tag),
      .wux_gen_i         (core_wux_gen),
      .wux_val_i         (core_wux_val),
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
                                      : (br_inflight | wfi_halt | wfi_inflight_q))),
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
      .o_exhausted_ctr  (disp_exhausted_ctr),
      .o_squashed_ctr   (disp_squashed_ctr),
      .o_stall_ctr      (disp_stall_ctr),
      .o_src_read_ctr   (),
      .o_src_conflict_ctr(),
      .o_src_bad_ctr    (),
      .o_rob_full_ctr   (disp_rob_full_ctr),
      .o_queue_stall_ctr(disp_queue_stall_ctr),
      .o_queue_cnt      (),
      .o_queue_full     (disp_queue_full),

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
      .o_fab_reconfig_ctr(o_fab_reconfig_ctr),
      .pflush_valid_i   (br_rec_fire_c),
      .pflush_head_i    (rob_head_index[0]),
      .pflush_keep_i    (br_rec_keep_cnt_c),
      .qmap_ld_ret_v_i  (CORE_QMAP_EN && qmap_ld_ret_v_q),
      .qmap_ld_ret_tag_i(qmap_ld_ret_tag_q),
      .qmap_ld_ret_gen_i(qmap_ld_ret_gen_q),
      .qmap_ld_ret_val_i(qmap_ld_ret_val_q),
      .o_qmap_ptr_valid (disp_qmap_ptr_valid),
      .o_qmap_ptr_pc    (disp_qmap_ptr_pc),
      .o_qmap_ptr_va    (disp_qmap_ptr_va),
      .o_qmap_ptr_size  (disp_qmap_ptr_size),
      .o_qmap_rdy_valid (disp_qmap_rdy_valid),
      .o_qmap_rdy_pc    (disp_qmap_rdy_pc),
      .o_qmap_rdy_va    (disp_qmap_rdy_va),
      .o_qmap_rdy_size  (disp_qmap_rdy_size)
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
  // Wave 11C: M-mode custom RW CSR 0x7C0 (mfe_policy_q) for programmable frontend policy.
  // Active only when CORE_FE_PROG_EN=1 (W1/W4..W10 or FORCE_WAVE10D4); illegal CSR on W2/p0..p3.
  assign csr_is_fe_pol      = CORE_FE_PROG_EN && (sys_csr_addr_q == 12'h7C0);
  assign fe_pol_csr_illegal = csr_v || (csr_priv != mosaic_csr_pkg::MOSAIC_PRIV_M);
  assign fe_pol_csr_we_c    = sys_wb_valid && sys_csr_writes_q && csr_is_fe_pol && !fe_pol_csr_illegal;

  always_ff @(posedge clk) begin : fe_policy_csr_ff
    if (rst) begin
      mfe_policy_q <= CORE_FE_PROG_EN ? FE_POLICY_WARL_MASK : 32'd0;
    end else if (CORE_FE_PROG_EN && fe_pol_csr_we_c) begin
      case (sys_csr_op_q)
        mosaic_pkg::CSR_RW: mfe_policy_q <= sys_src1_q[31:0] & FE_POLICY_WARL_MASK;
        mosaic_pkg::CSR_RS: mfe_policy_q <= (mfe_policy_q | sys_src1_q[31:0]) & FE_POLICY_WARL_MASK;
        mosaic_pkg::CSR_RC: mfe_policy_q <= (mfe_policy_q & ~sys_src1_q[31:0]) & FE_POLICY_WARL_MASK;
        default:            ;
      endcase
    end
  end

`ifdef MOSAIC_FE_MUTANT_POLICY_IGNORE
  // NEGATIVE CONTROL: ignore runtime CSR/MMIO frontend policy disable bits
  assign fe_policy_eff_c = CORE_FE_PROG_EN
                         ? (FE_POLICY_WARL_MASK |
                            {31'd0, (1'b0 && fe_policy_ovr_en_i && (|fe_policy_i) && (|mfe_policy_q))})
                         : 32'd0;
`else
  assign fe_policy_eff_c = CORE_FE_PROG_EN
                         ? ((fe_policy_ovr_en_i ? fe_policy_i : mfe_policy_q) & FE_POLICY_WARL_MASK)
                         : 32'd0;
`endif
  assign o_fe_policy_eff_o = fe_policy_eff_c;

  assign csr_we = sys_wb_valid && sys_csr_writes_q && !csr_is_vec && !csr_is_fe_pol;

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
      .MHARTID_VALUE      (CORE_MHARTID_VALUE),
      .PMM_PMLEN16_EN     (PMM_PMLEN16_EN),
      .ENABLE_PG16K       (ENABLE_PG16K),
      .ENABLE_SV57        (HIER_MMU_V31_EN),
      .ENABLE_W22_CSRS    (ENABLE_W22_CSRS)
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
      .cnt_instret_extra_i(retire_count_extra),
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
      .o_mret_ctr         (o_csr_mret_ctr),
      .o_ztso_en_o        (csr_ztso_en),
      // Wave 22 CSR ports (hybrid PG16K, Smepmp, Zkr, Zicfiss ssp, Chimera S-mode CSRs)
      .csr_write_intent_i (sys_csr_writes_q),
      .pmp_any_locked_i   (pmp_any_locked_c),
      .entropy_seed_i     (entropy_seed_i),
      .cfi_elp_i          (cfi_elp_state_w),
      .cfi_ssp_i          (cfi_ssp_w),
      .cfi_ssp_we_o       (csr_cfi_ssp_we),
      .cfi_ssp_wdata_o    (csr_cfi_ssp_wdata),
      .aux6_rdata_i       (aux6_csr_rdata_c),
      .aux6_we_o          (csr_aux6_we),
      .aux6_wdata_o       (csr_aux6_wdata),
      .o_mcfg_mmu_o       (csr_mcfg_mmu),
      .o_hs_pg16k_en_o    (csr_hs_pg16k_en),
      .o_vs_pg16k_en_o    (csr_vs_pg16k_en),
      .o_g_pg16k_en_o     (csr_g_pg16k_en),
      .o_pg16k_split_en_o (csr_pg16k_split_en),
      .o_mseccfg_o        (csr_mseccfg),
      .o_mseccfg_we_o     (csr_mseccfg_we),
      .o_scfg_chimera_o      (csr_scfg_chimera),
      .o_slinmem_base_o      (csr_slinmem_base),
      .o_slinmem_limit_o     (csr_slinmem_limit),
      .o_ssys_intercept_o    (csr_ssys_intercept),
      .o_mchimera_cfg_lock_o (csr_mchimera_cfg_lock),
      .l2uoc_mac_err_ctr_i   (cvm_l2uoc_mac_err_ctr_w),
      .o_hptw_guest_fmt_o    (csr_hptw_guest_fmt),
      .o_sguest_base0_o      (csr_sguest_base0),
      .o_sguest_base1_o      (csr_sguest_base1),
      .o_sguest_base1_alt_o  (),
      .o_ml2uoc_cfg_o        (csr_ml2uoc_cfg),
      .o_ml2uoc_base_o       (csr_ml2uoc_base),
      .o_ml2uoc_mask_o       (csr_ml2uoc_mask),
      .uexit_commit_i        (uexit_commit_fire_c),
      .uexit_pc_i            (uexit_pc_c),
      .uexit_info_i          (uexit_info_c),
      .o_uchimera_handler_o  (csr_uchimera_handler),
      .o_uchimera_exit_pc_o  (csr_uchimera_exit_pc),
      .o_uchimera_exit_info_o(csr_uchimera_exit_info),
      .call_native_commit_i  (call_native_commit_fire_c),
      .call_native_ret_pc_i  (call_native_ret_pc_c),
      .chimera_ret_commit_i  (chimera_ret_commit_fire_c),
      .o_uchimera_saved_mode_o(csr_uchimera_saved_mode),
      .o_uchimera_ret_pc_o   (csr_uchimera_ret_pc),
      .o_mstatus_fs_o        (csr_mstatus_fs),
      .o_mstatus_vs_o        (csr_mstatus_vs),
      .o_hptw_cfg_o          (csr_hptw_cfg),
      .o_hptw_ttbr1_o        (csr_hptw_ttbr1),
      .o_hptw_la_pwc_o       (csr_hptw_la_pwc),
      .v31_stat_i            (v31_csr_stat_w),
      .v31_smt_t1_res_i      (v31_csr_smt_t1_res_w),
      .o_mhook_mask_match_o  (csr_mhook_mask_match),
      .o_mhook_ctrl_o        (csr_mhook_ctrl),
      .o_mhook_we_pulse_o    (csr_mhook_we_pulse),
      .o_mhook_target_pc_o   (csr_mhook_target_pc),
      .o_v31_cfg_o           (csr_v31_cfg),
      .o_v31_data0_o         (csr_v31_data0),
      .o_v31_cmd_valid_o     (csr_v31_cmd_valid),
      .o_v31_cmd_data_o      (csr_v31_cmd_data)
  );
  // Wave 13B-5 / Wave 19B / Wave 22: Dynamic per-hart Ztso enable hook (0 on reset = default RVWMO
  // with 0% overhead; OR-ed with Chimera guest-profile chimera_ztso_en_i & scfg_chimera.ztso_en).
  assign ztso_en_c        = csr_ztso_en || chimera_ztso_en_i || csr_scfg_chimera[2];
  // W4 v3.1 Phase 4B: Per-uop fine-grained lockless uop.ztso tracking.
  // Only uop.ztso==1 loads track in u_core_ztso_snoop; co-resident RVWMO loads run lockless!
  assign ztso_ep_ld_blk_c     = ztso_any_active_c && lsu_pool_load_busy;
  assign ztso_ep_ld0_blk_c    = lq_req_ztso_w && ztso_ep_ld_blk_c;
  assign ztso_mid_macro_ld0_c = lq_req_ztso_w && rob_cvm_mid_macro_w[lq_tx_req.id.rob_index] &&
                                !((pair_ld_allow_lane_c[1] && (lq_tx_req.id.rob_index == rh_idx_v[1])) ||
                                  (pair_ld_allow_lane_c[2] && (lq_tx_req.id.rob_index == rh_idx_v[2])) ||
                                  (pair_ld_allow_lane_c[3] && (lq_tx_req.id.rob_index == rh_idx_v[3])));
  assign ztso_mid_macro_ld1_c = lq_req2_ztso_w && rob_cvm_mid_macro_w[lq_req2.id.rob_index] &&
                                !((pair_ld_allow_lane_c[1] && (lq_req2.id.rob_index == rh_idx_v[1])) ||
                                  (pair_ld_allow_lane_c[2] && (lq_req2.id.rob_index == rh_idx_v[2])) ||
                                  (pair_ld_allow_lane_c[3] && (lq_req2.id.rob_index == rh_idx_v[3])));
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
      .irq_seip_i         (irq_seip_i),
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
  mosaic_core_sys_commit_pmu #(
      .ENABLE_PG16K(ENABLE_PG16K), .ZTSO_OBS_EXPORT(ZTSO_OBS_EXPORT), .CORE_ZTSO_SNOOP_EN(CORE_ZTSO_SNOOP_EN), .ENABLE_W22_CSRS(ENABLE_W22_CSRS), .POD_DONOR_CAPABLE(POD_DONOR_CAPABLE),
      .HIER_MMU_V31_EN(HIER_MMU_V31_EN), .CORE_HART_ID(CORE_HART_ID), .CORE_FUSION_2TO1(CORE_FUSION_2TO1), .CORE_UVRF_EN(CORE_UVRF_EN), .CORE_WCB_ACT_EN(CORE_WCB_ACT_EN),
      .CORE_BOT_N(CORE_BOT_N), .CORE_BOT_W(CORE_BOT_W)
  ) u_sys_commit_pmu (
      .arb_sys_redirect(arb_sys_redirect), .bot_target_q(bot_target_q), .br_rec_fire_c(br_rec_fire_c), .br_rec_keep_cnt_c(br_rec_keep_cnt_c), .br_rec_younger_mask_c(br_rec_younger_mask_c),
      .c_alu_ctr(c_alu_ctr), .c_br_ctr(c_br_ctr), .c_count(c_count), .c_flush_busy(c_flush_busy), .c_grant_total(c_grant_total),
      .c_grant_uop(c_grant_uop), .c_grant_valid(c_grant_valid), .c_ins_total(c_ins_total), .c_kill_total(c_kill_total), .c_redir_gen(c_redir_gen),
      .c_redir_idx(c_redir_idx), .c_redir_taken(c_redir_taken), .c_redir_valid(c_redir_valid), .cache_en_i(cache_en_i), .cas_prf_rd_en_c(cas_prf_rd_en_c),
      .cfi_dmem_req_ready_c(cfi_dmem_req_ready_c), .cfi_mem_access_is_ss_op_c(cfi_mem_access_is_ss_op_c), .cfi_mem_access_is_store_c(cfi_mem_access_is_store_c), .cfi_mem_access_valid_c(cfi_mem_access_valid_c), .cfi_pmp_allow_c(cfi_pmp_allow_c),
      .chimera_inj_en_i(chimera_inj_en_i), .clk(clk), .csr_cfi_ssp_wdata(csr_cfi_ssp_wdata), .csr_cfi_ssp_we(csr_cfi_ssp_we), .csr_g_pg16k_en(csr_g_pg16k_en),
      .csr_hedeleg(csr_hedeleg), .csr_henvcfg(csr_henvcfg), .csr_hgatp(csr_hgatp), .csr_hideleg(csr_hideleg), .csr_hip(csr_hip),
      .csr_hptw_cfg(csr_hptw_cfg), .csr_hptw_guest_fmt(csr_hptw_guest_fmt), .csr_hptw_la_pwc(csr_hptw_la_pwc), .csr_hptw_ttbr1(csr_hptw_ttbr1), .csr_hs_pg16k_en(csr_hs_pg16k_en),
      .csr_hstatus(csr_hstatus), .csr_htval(csr_htval), .csr_illegal(csr_illegal), .csr_irq_imminent(csr_irq_imminent), .csr_is_fe_pol(csr_is_fe_pol),
      .csr_is_vec(csr_is_vec), .csr_mcfg_mmu(csr_mcfg_mmu), .csr_medeleg(csr_medeleg), .csr_menvcfg(csr_menvcfg), .csr_mideleg(csr_mideleg),
      .csr_mret_illegal(csr_mret_illegal), .csr_mret_target(csr_mret_target), .csr_mseccfg(csr_mseccfg), .csr_mstatus_vs(csr_mstatus_vs), .csr_pg16k_split_en(csr_pg16k_split_en),
      .csr_pmp_sel(csr_pmp_sel), .csr_priv(csr_priv), .csr_priv_change_ctr(csr_priv_change_ctr), .csr_priv_illegal_ctr(csr_priv_illegal_ctr), .csr_rdata(csr_rdata),
      .csr_rdata_final(csr_rdata_final), .csr_satp(csr_satp), .csr_scause(csr_scause), .csr_scfg_chimera(csr_scfg_chimera), .csr_senvcfg(csr_senvcfg),
      .csr_sepc(csr_sepc), .csr_slinmem_base(csr_slinmem_base), .csr_slinmem_limit(csr_slinmem_limit), .csr_sret_commit(csr_sret_commit), .csr_sret_ctr(csr_sret_ctr),
      .csr_sret_illegal(csr_sret_illegal), .csr_sret_target(csr_sret_target), .csr_sscratch(csr_sscratch), .csr_sstatus(csr_sstatus), .csr_ssys_intercept(csr_ssys_intercept),
      .csr_stval(csr_stval), .csr_stvec(csr_stvec), .csr_trap_s_ctr(csr_trap_s_ctr), .csr_trap_target(csr_trap_target), .csr_uchimera_handler(csr_uchimera_handler),
      .csr_uchimera_ret_pc(csr_uchimera_ret_pc), .csr_uchimera_saved_mode(csr_uchimera_saved_mode), .csr_v(csr_v), .csr_virtual_insn(csr_virtual_insn), .csr_vs_pg16k_en(csr_vs_pg16k_en),
      .csr_vsatp(csr_vsatp), .csr_vsepc(csr_vsepc), .csr_vsstatus(csr_vsstatus), .csr_vstvec(csr_vstvec), .csr_wfi_illegal(csr_wfi_illegal),
      .csr_wr_illegal(csr_wr_illegal), .cvm_active_c(cvm_active_c), .cvm_active_omni_cfg_w(cvm_active_omni_cfg_w), .cvm_dbuf_from_bridge_w(cvm_dbuf_from_bridge_w), .cvm_dc_flush_req_w(cvm_dc_flush_req_w),
      .cvm_overlay_fp_vec_c(cvm_overlay_fp_vec_c), .cvm_smc_busy_w(cvm_smc_busy_w), .cvm_smc_pre_ret_hold_w(cvm_smc_pre_ret_hold_w), .cvm_smc_replay_pend_w(cvm_smc_replay_pend_w), .cvm_smc_replay_redir_w(cvm_smc_replay_redir_w),
      .cvm_st0_smc_hit_w(cvm_st0_smc_hit_w), .dbuf_bits(dbuf_bits), .dbuf_ctl(dbuf_ctl), .dbuf_occupancy(dbuf_occupancy), .dbuf_valid(dbuf_valid),
      .dc_cpu_txn(dc_cpu_txn), .dc_evict_pa(dc_evict_pa), .dc_evict_valid(dc_evict_valid), .dc_hit_p(dc_hit_p), .dc_miss_p(dc_miss_p),
      .dc_refill_p(dc_refill_p), .dc_wb_p(dc_wb_p), .dcache_flush_done(dcache_flush_done), .desc_gen(desc_gen), .desc_is_store(desc_is_store),
      .desc_len(desc_len), .desc_live_ctr(desc_live_ctr), .desc_rd(desc_rd), .desc_reg_we(desc_reg_we), .desc_special(desc_special),
      .desc_wr_index(desc_wr_index), .desc_wr_valid(desc_wr_valid), .disp_alloc_ctr(disp_alloc_ctr), .disp_alloc_lane_ctr(disp_alloc_lane_ctr), .disp_group_ctr(disp_group_ctr),
      .disp_group_offer_ctr(disp_group_offer_ctr), .disp_ins_ctr(disp_ins_ctr), .disp_insert_group_ctr(disp_insert_group_ctr), .disp_mem_is_store(disp_mem_is_store), .disp_occ_sum(disp_occ_sum),
      .disp_prefix_eligible_ctr(disp_prefix_eligible_ctr), .disp_sys_csr_addr(disp_sys_csr_addr), .disp_sys_csr_op(disp_sys_csr_op), .disp_sys_csr_reads(disp_sys_csr_reads), .disp_sys_csr_writes(disp_sys_csr_writes),
      .disp_sys_dst_gen(disp_sys_dst_gen), .disp_sys_dst_tag(disp_sys_dst_tag), .disp_sys_dst_x0(disp_sys_dst_x0), .disp_sys_fetch_cause(disp_sys_fetch_cause), .disp_sys_id(disp_sys_id),
      .disp_sys_is_ebreak(disp_sys_is_ebreak), .disp_sys_is_ecall(disp_sys_is_ecall), .disp_sys_is_fence(disp_sys_is_fence), .disp_sys_is_fence_i(disp_sys_is_fence_i), .disp_sys_is_fetch_fault(disp_sys_is_fetch_fault),
      .disp_sys_is_hfence_gvma(disp_sys_is_hfence_gvma), .disp_sys_is_hfence_vvma(disp_sys_is_hfence_vvma), .disp_sys_is_mret(disp_sys_is_mret), .disp_sys_is_sfence_inval_ir(disp_sys_is_sfence_inval_ir), .disp_sys_is_sfence_vma(disp_sys_is_sfence_vma),
      .disp_sys_is_sfence_w_inval(disp_sys_is_sfence_w_inval), .disp_sys_is_sinval_vma(disp_sys_is_sinval_vma), .disp_sys_is_sret(disp_sys_is_sret), .disp_sys_is_vec(disp_sys_is_vec), .disp_sys_is_wfi(disp_sys_is_wfi),
      .disp_sys_sfence_has_asid(disp_sys_sfence_has_asid), .disp_sys_sfence_has_va(disp_sys_sfence_has_va), .disp_sys_src1_val(disp_sys_src1_val), .disp_sys_src2_val(disp_sys_src2_val), .disp_sys_valid(disp_sys_valid),
      .dmem_ep_inflight_q(dmem_ep_inflight_q), .dmem_rsp(dmem_rsp), .dmem_rsp_valid(dmem_rsp_valid), .eff_pmm_priv_c(eff_pmm_priv_c), .eff_pmm_sel_c(eff_pmm_sel_c),
      .eff_priv_c(eff_priv_c), .ep_busy(ep_busy), .ep_mem_rob_index(ep_mem_rob_index), .ext_write_addr(ext_write_addr), .ext_write_valid(ext_write_valid),
      .fe_bpu_en_i(fe_bpu_en_i), .fe_fast_fetch_en_i(fe_fast_fetch_en_i), .fe_head0_is_ctrl_c(fe_head0_is_ctrl_c), .fe_head0_res_ready_c(fe_head0_res_ready_c), .fe_head0_unrec_misp_c(fe_head0_unrec_misp_c),
      .fe_head0_wait_res_c(fe_head0_wait_res_c), .fe_head_is_ctrl_c(fe_head_is_ctrl_c), .fe_head_res_ready_c(fe_head_res_ready_c), .fe_head_unrec_misp_c(fe_head_unrec_misp_c), .fe_lbuf_pmp_any_en_c(fe_lbuf_pmp_any_en_c),
      .fe_pol_csr_illegal(fe_pol_csr_illegal), .fe_rob_bot_idx_q(fe_rob_bot_idx_q), .fetch_dbg_state(fetch_dbg_state), .fetch_deliv_bits(fetch_deliv_bits), .fetch_out_pc(fetch_out_pc),
      .fetch_out_valid(fetch_out_valid), .fetch_pc_q(fetch_pc_q), .fetch_rsp_live(fetch_rsp_live), .fetch_xl_htinst_q(fetch_xl_htinst_q), .fetch_xl_htval_q(fetch_xl_htval_q),
      .fetch_xl_tval_pc_q(fetch_xl_tval_pc_q), .fetch_xl_tval_q(fetch_xl_tval_q), .fetch_xl_tval_valid_q(fetch_xl_tval_valid_q), .fp1_wb_fflags(fp1_wb_fflags), .fp1_wb_ready(fp1_wb_ready),
      .fp1_wb_valid(fp1_wb_valid), .fp_dst_mem(fp_dst_mem), .fp_flag_mem(fp_flag_mem), .fp_flag_v_mem(fp_flag_v_mem), .fp_state_dep_mem(fp_state_dep_mem),
      .fp_state_off_c(fp_state_off_c), .fp_state_wr_mem(fp_state_wr_mem), .fp_wb_fflags(fp_wb_fflags), .fp_wb_ready(fp_wb_ready), .fp_wb_valid(fp_wb_valid),
      .h_context_paged_c(h_context_paged_c), .h_fence_verdict(h_fence_verdict), .h_guest_mem(h_guest_mem), .h_hfence_verdict(h_hfence_verdict), .h_pair_verdict(h_pair_verdict),
      .h_satp_verdict(h_satp_verdict), .h_sret_verdict(h_sret_verdict), .h_store_c(h_store_c), .h_wfi_verdict(h_wfi_verdict), .halt_cycles(halt_cycles),
      .ic_cpu_req_ready(ic_cpu_req_ready), .ic_cpu_req_valid(ic_cpu_req_valid), .ic_miss_p(ic_miss_p), .icache_flush_done(icache_flush_done), .irq_cause(irq_cause),
      .irq_ctr(irq_ctr), .irq_mip(irq_mip), .irq_valid(irq_valid), .l1d_pf_inflight_c(l1d_pf_inflight_c), .l8_inflight_busy_w(l8_inflight_busy_w),
      .lane_stop_admit(lane_stop_admit), .loc_snoop_all_i(loc_snoop_all_i), .lq2_wb_ev(lq2_wb_ev), .lq_count(lq_count), .lq_flush(lq_flush),
      .lq_req2(lq_req2), .lq_req2_ztso_w(lq_req2_ztso_w), .lq_req_ztso_w(lq_req_ztso_w), .lq_result2_ready(lq_result2_ready), .lq_result2_valid(lq_result2_valid),
      .lq_tx_req(lq_tx_req), .lq_xl_htinst_q(lq_xl_htinst_q), .lq_xl_htval_gen_q(lq_xl_htval_gen_q), .lq_xl_htval_idx_q(lq_xl_htval_idx_q), .lq_xl_htval_q(lq_xl_htval_q),
      .lq_xl_htval_valid_q(lq_xl_htval_valid_q), .lsu_pool_mem_req(lsu_pool_mem_req), .lsu_pool_mem_req_ready(lsu_pool_mem_req_ready), .lsu_pool_mem_req_valid(lsu_pool_mem_req_valid), .lsu_wb_ev(lsu_wb_ev),
      .lsu_wb_ready_int(lsu_wb_ready_int), .lsu_wb_valid(lsu_wb_valid), .md_ctr(md_ctr), .mem_owner_q(mem_owner_q), .mmu_d0_rsp_tval_c(mmu_d0_rsp_tval_c),
      .mmu_v31_inv_busy(mmu_v31_inv_busy), .nb_ld0_accept_c(nb_ld0_accept_c), .nb_ld1_accept_c(nb_ld1_accept_c), .nb_ld_any_valid_c(nb_ld_any_valid_c), .o_csr_mstatus(o_csr_mstatus),
      .omni_exc_offer_c(omni_exc_offer_c), .omni_wb_ev_c(omni_wb_ev_c), .pair_st_chk_cnt_q(pair_st_chk_cnt_q), .pair_st_commit_pos_q(pair_st_commit_pos_q), .pair_st_commit_rem_q(pair_st_commit_rem_q),
      .pair_st_rgen_q(pair_st_rgen_q), .pair_st_ridx_q(pair_st_ridx_q), .pg16k_en_i(pg16k_en_i), .pmm_virt_c(pmm_virt_c), .pmp_data_locked(pmp_data_locked),
      .pmp_data_matched(pmp_data_matched), .pmp_deny_ctr(pmp_deny_ctr), .pmp_fetch_deny_ctr(pmp_fetch_deny_ctr), .pmp_fetch_locked(pmp_fetch_locked), .pmp_fetch_matched(pmp_fetch_matched),
      .pmp_gnt_cfi_c(pmp_gnt_cfi_c), .pmp_locked_ctr(pmp_locked_ctr), .pmp_query_ctr(pmp_query_ctr), .pod_donor_master_en_i(pod_donor_master_en_i), .ptw_dc_flushing_q(ptw_dc_flushing_q),
      .ptw_owner_q(ptw_owner_q), .ptw_sel_lq_c(ptw_sel_lq_c), .ptw_sel_st_c(ptw_sel_st_c), .ptw_take_c(ptw_take_c), .ptw_xl_cause(ptw_xl_cause),
      .ptw_xl_fault(ptw_xl_fault), .ptw_xl_pa(ptw_xl_pa), .ptw_xl_pbmt(ptw_xl_pbmt), .ptw_xl_pte_ss(ptw_xl_pte_ss), .ptw_xl_rsp_ready(ptw_xl_rsp_ready),
      .ptw_xl_rsp_valid(ptw_xl_rsp_valid), .redir_act_taken(redir_act_taken), .redir_act_valid(redir_act_valid), .redir_req_gen_p(redir_req_gen_p), .redir_req_idx_p(redir_req_idx_p),
      .redir_req_pc_p(redir_req_pc_p), .redir_req_taken_p(redir_req_taken_p), .redir_req_valid_p(redir_req_valid_p), .redir_unused_drop_ctr(redir_unused_drop_ctr), .redir_unused_nothing_ctr(redir_unused_nothing_ctr),
      .redir_unused_req_ctr(redir_unused_req_ctr), .redir_unused_sys_act(redir_unused_sys_act), .redirect_pc(redirect_pc), .redirect_valid(redirect_valid), .ren_alloc_accepted(ren_alloc_accepted),
      .ren_ckpt_committed(ren_ckpt_committed), .ren_cmt_ext_p_v(ren_cmt_ext_p_v), .ren_dst2_gen(ren_dst2_gen), .ren_dst2_tag(ren_dst2_tag), .ren_free_count(ren_free_count),
      .ren_gen_valid(ren_gen_valid), .ren_journal_overflow(ren_journal_overflow), .ren_squash_accepted(ren_squash_accepted), .ren_squash_not_committed(ren_squash_not_committed), .ren_squash_underflow(ren_squash_underflow),
      .ret_commit_is_fp(ret_commit_is_fp), .ret_commit_rd(ret_commit_rd), .ret_commit_tag(ret_commit_tag), .ret_commit_valid(ret_commit_valid), .ret_req(ret_req),
      .retire_pay_value_eff(retire_pay_value_eff), .rob_alloc_gen(rob_alloc_gen), .rob_call_ret_use_rs1_q(rob_call_ret_use_rs1_q), .rob_call_tgt_q(rob_call_tgt_q), .rob_cfi_ind_jalr_mem(rob_cfi_ind_jalr_mem),
      .rob_cfi_is_lpad_mem(rob_cfi_is_lpad_mem), .rob_cfi_lpad_imm_mem(rob_cfi_lpad_imm_mem), .rob_cvm_gfirst_w(rob_cvm_gfirst_w), .rob_cvm_glast_w(rob_cvm_glast_w), .rob_cvm_is_load_q(rob_cvm_is_load_q),
      .rob_cvm_is_uexit_q(rob_cvm_is_uexit_q), .rob_cvm_pair_head_q(rob_cvm_pair_head_q), .rob_cvm_uexit_glen_q(rob_cvm_uexit_glen_q), .rob_cvm_uexit_raw_q(rob_cvm_uexit_raw_q), .rob_cvm_uexit_reason_q(rob_cvm_uexit_reason_q),
      .rob_ext_persist_dep_q(rob_ext_persist_dep_q), .rob_ext_persist_wr_q(rob_ext_persist_wr_q), .rob_free_rob(rob_free_rob), .rob_head0_cvm_no_irq_w(rob_head0_cvm_no_irq_w), .rob_head0_cvm_pc_adj_w(rob_head0_cvm_pc_adj_w),
      .rob_head_complete(rob_head_complete), .rob_head_exc(rob_head_exc), .rob_head_gen(rob_head_gen), .rob_head_index(rob_head_index), .rob_head_pc(rob_head_pc),
      .rob_head_ready(rob_head_ready), .rob_head_tag(rob_head_tag), .rob_head_valid(rob_head_valid), .rob_is_call_native_q(rob_is_call_native_q), .rob_is_chimera_ret_q(rob_is_chimera_ret_q),
      .rob_is_fetch_fault_mem(rob_is_fetch_fault_mem), .rob_occupied(rob_occupied), .rob_omni_guard_tval_q(rob_omni_guard_tval_q), .rob_omni_guard_uexit_q(rob_omni_guard_uexit_q), .rob_retire_ack(rob_retire_ack),
      .rob_sec_op_fault_q(rob_sec_op_fault_q), .rob_sec_pc_delta_q(rob_sec_pc_delta_q), .rob_slot_gen_q(rob_slot_gen_q), .rob_st_aq_q(rob_st_aq_q), .rob_st_rl_q(rob_st_rl_q),
      .rob_uop_ztso_q(rob_uop_ztso_q), .rob_uv_any_fp80_bank_q(rob_uv_any_fp80_bank_q), .rob_uv_any_vs_bank_q(rob_uv_any_vs_bank_q), .rst(rst), .ser_dev_out_q(ser_dev_out_q),
      .ser_hold_valid_q(ser_hold_valid_q), .spurious_wake_ctr(spurious_wake_ctr), .sq_auth_cnt(sq_auth_cnt), .sq_commit_id(sq_commit_id), .sq_commit_ok(sq_commit_ok),
      .sq_commit_valid(sq_commit_valid), .sq_count(sq_count), .sq_entry_pay(sq_entry_pay), .sq_inflight(sq_inflight), .st_cause0_c(st_cause0_c),
      .st_chk_pmp_deny_c(st_chk_pmp_deny_c), .st_chk_pmp_need_c(st_chk_pmp_need_c), .st_lane0_blocks_c(st_lane0_blocks_c), .st_r0_cause_q(st_r0_cause_q), .st_r0_fault_q(st_r0_fault_q),
      .st_r0_htinst_q(st_r0_htinst_q), .st_r0_htval_q(st_r0_htval_q), .st_r0_tval_q(st_r0_tval_q), .st_want_cur_c(st_want_cur_c), .st_xl_fault_cur_c(st_xl_fault_cur_c),
      .st_xpg_p0_ok_q(st_xpg_p0_ok_q), .st_xpg_rgen_q(st_xpg_rgen_q), .st_xpg_ridx_q(st_xpg_ridx_q), .store0_pmp_deny_c(store0_pmp_deny_c), .store0_xl_fault_c(store0_xl_fault_c),
      .store0_xl_fault_now(store0_xl_fault_now), .store2_cmp_valid(store2_cmp_valid), .store2_wb_ev(store2_wb_ev), .store2_wb_ready_int(store2_wb_ready_int), .store_cmp_valid(store_cmp_valid),
      .store_pmp_trap_addr_c(store_pmp_trap_addr_c), .store_pmp_trap_now(store_pmp_trap_now), .store_wb_ev(store_wb_ev), .store_wb_ready_int(store_wb_ready_int), .uc_dc_imc_inflight_q(uc_dc_imc_inflight_q),
      .uc_l0_fast2_fire_c(uc_l0_fast2_fire_c), .uc_l0_fast_fire_c(uc_l0_fast_fire_c), .uc_l0_pa2_c(uc_l0_pa2_c), .uc_l0_pa_c(uc_l0_pa_c), .uexit_hw_en_c(uexit_hw_en_c),
      .uv_fs_dirty_w(uv_fs_dirty_w), .uv_mir_wr_full_c(uv_mir_wr_full_c), .uv_mir_wr_nonempty_c(uv_mir_wr_nonempty_c), .uv_rmw_live_c(uv_rmw_live_c), .uv_v31_wbq_hold_c(uv_v31_wbq_hold_c),
      .uv_wbq_nonempty_c(uv_wbq_nonempty_c), .v31_ft_fault_htinst_w(v31_ft_fault_htinst_w), .v31_ft_fault_htval_w(v31_ft_fault_htval_w), .v31_ft_fault_pc_w(v31_ft_fault_pc_w), .v31_ft_fault_tval_v_w(v31_ft_fault_tval_v_w),
      .v31_ft_fault_tval_w(v31_ft_fault_tval_w), .v31_smt_head0_is_tb_w(v31_smt_head0_is_tb_w), .v31_ta_arch_pc_w(v31_ta_arch_pc_w), .vec_at_head(vec_at_head), .vec_csr_illegal(vec_csr_illegal),
      .vec_dc_inflight_q(vec_dc_inflight_q), .vec_fp_commit(vec_fp_commit), .vec_fp_commit_flags(vec_fp_commit_flags), .vec_q_cnt_r(vec_q_cnt_r), .vec_trap_cause_q(vec_trap_cause_q),
      .vec_trap_take(vec_trap_take), .vec_trap_tval_q(vec_trap_tval_q), .vec_valid_q(vec_valid_q), .vec_wb_ev(vec_wb_ev), .vec_wb_want(vec_wb_want),
      .vec_xl_req_valid_c(vec_xl_req_valid_c), .wb_collision_ctr(wb_collision_ctr), .wb_drop_ctr(wb_drop_ctr), .wb_dup_ctr(wb_dup_ctr), .wb_stale_ctr(wb_stale_ctr),
      .wb_wake_ctr(wb_wake_ctr), .wb_wr_ctr(wb_wr_ctr), .wcb_busy_c(wcb_busy_c), .wcb_fwd0_valid_q(wcb_fwd0_valid_q), .wcb_fwd1_valid_q(wcb_fwd1_valid_q),
      .wfi_halt(wfi_halt), .xlate_active_c(xlate_active_c), .ztso_en_c(ztso_en_c), .ztso_replay_rob_idx_i(ztso_replay_rob_idx_i), .ztso_replay_valid_i(ztso_replay_valid_i),
      .ztso_track_full_i(ztso_track_full_i), .br_inflight(br_inflight), .cache_fence_busy(cache_fence_busy), .call_native_commit_fire_c(call_native_commit_fire_c), .call_native_ret_pc_c(call_native_ret_pc_c),
      .cfi_dmem_req_addr_c(cfi_dmem_req_addr_c), .cfi_dmem_req_valid_c(cfi_dmem_req_valid_c), .cfi_dmem_req_wdata_c(cfi_dmem_req_wdata_c), .cfi_dmem_req_we_c(cfi_dmem_req_we_c), .cfi_elp_state_w(cfi_elp_state_w),
      .cfi_exc_cause_w(cfi_exc_cause_w), .cfi_exc_valid_w(cfi_exc_valid_w), .cfi_lpe_en_eff_c(cfi_lpe_en_eff_c), .cfi_mem_op_q(cfi_mem_op_q), .cfi_mem_pa_q(cfi_mem_pa_q),
      .cfi_mem_pbmt_q(cfi_mem_pbmt_q), .cfi_pmp_need_c(cfi_pmp_need_c), .cfi_ss_bus_active_c(cfi_ss_bus_active_c), .cfi_ssp_w(cfi_ssp_w), .cfi_xl_req_kind_w_c(cfi_xl_req_kind_w_c),
      .cfi_xl_req_va_c(cfi_xl_req_va_c), .cfi_xl_req_valid_c(cfi_xl_req_valid_c), .chimera_ret_commit_fire_c(chimera_ret_commit_fire_c), .cluster_flush_pulse(cluster_flush_pulse), .cnt_hpm_i(cnt_hpm_i),
      .commit_ctr(commit_ctr), .core_can_trap(core_can_trap), .csr_hgatp_prev_q(csr_hgatp_prev_q), .csr_mret_valid(csr_mret_valid), .csr_sret_valid(csr_sret_valid),
      .csr_trap_valid(csr_trap_valid), .csr_v_prev_q(csr_v_prev_q), .csr_vsatp_prev_q(csr_vsatp_prev_q), .cvm_omni_ext_ovl_prev_q(cvm_omni_ext_ovl_prev_q), .cvm_scfg_ext_ovl_prev_q(cvm_scfg_ext_ovl_prev_q),
      .cycle_ctr(cycle_ctr), .dbuf_purge(dbuf_purge), .dcache_flush(dcache_flush), .dcache_flush_complete_c(dcache_flush_complete_c), .dev_ser_busy(dev_ser_busy),
      .fence_block_younger_c(fence_block_younger_c), .fence_like_q(fence_like_q), .fence_pending(fence_pending), .fetch_redir_valid(fetch_redir_valid), .fp_fflags_or(fp_fflags_or),
      .fp_fs_dirty(fp_fs_dirty), .fp_load_state_off_c(fp_load_state_off_c), .fp_merge_valid(fp_merge_valid), .fp_ret_wr_any_c(fp_ret_wr_any_c), .fus_defuse_redir_c(fus_defuse_redir_c),
      .fus_defuse_st_arm_c(fus_defuse_st_arm_c), .fus_defuse_store_q(fus_defuse_store_q), .g_pg16k_eff_c(g_pg16k_eff_c), .head_exc_trap(head_exc_trap), .hs_pg16k_eff_c(hs_pg16k_eff_c),
      .icache_flush(icache_flush), .lsu_wb_ready(lsu_wb_ready), .mem_path_idle(mem_path_idle), .o_c_alu_ctr(o_c_alu_ctr), .o_c_branch_ctr(o_c_branch_ctr),
      .o_c_count(o_c_count), .o_c_grant_uop(o_c_grant_uop), .o_c_grant_valid(o_c_grant_valid), .o_ckpt_ctr(o_ckpt_ctr), .o_commit_ctr(o_commit_ctr),
      .o_csr_pmp_sel(o_csr_pmp_sel), .o_csr_priv_change_ctr(o_csr_priv_change_ctr), .o_csr_priv_illegal_ctr(o_csr_priv_illegal_ctr), .o_csr_sret_ctr(o_csr_sret_ctr), .o_csr_trap_s_ctr(o_csr_trap_s_ctr),
      .o_cycle_ctr(o_cycle_ctr), .o_dbg_alloc_ctr(o_dbg_alloc_ctr), .o_dbg_alloc_lane_ctr(o_dbg_alloc_lane_ctr), .o_dbg_barrier_ctr(o_dbg_barrier_ctr), .o_dbg_deliver_bits(o_dbg_deliver_bits),
      .o_dbg_deliver_pc(o_dbg_deliver_pc), .o_dbg_deliver_valid(o_dbg_deliver_valid), .o_dbg_desc_rd(o_dbg_desc_rd), .o_dbg_disp_occ_sum(o_dbg_disp_occ_sum), .o_dbg_fetch_req_ctr(o_dbg_fetch_req_ctr),
      .o_dbg_fetch_rsp_ctr(o_dbg_fetch_rsp_ctr), .o_dbg_fetch_state(o_dbg_fetch_state), .o_dbg_gen_valid(o_dbg_gen_valid), .o_dbg_group_ctr(o_dbg_group_ctr), .o_dbg_group_offer_ctr(o_dbg_group_offer_ctr),
      .o_dbg_head_complete(o_dbg_head_complete), .o_dbg_head_index(o_dbg_head_index), .o_dbg_head_pc(o_dbg_head_pc), .o_dbg_head_valid(o_dbg_head_valid), .o_dbg_ins_ctr(o_dbg_ins_ctr),
      .o_dbg_insert_group_ctr(o_dbg_insert_group_ctr), .o_dbg_iq_occ_sum(o_dbg_iq_occ_sum), .o_dbg_iqueue_occ_sum(o_dbg_iqueue_occ_sum), .o_dbg_prefix_eligible_ctr(o_dbg_prefix_eligible_ctr), .o_dbg_recover_ctr(o_dbg_recover_ctr),
      .o_dbg_redir_bundle(o_dbg_redir_bundle), .o_desc_live(o_desc_live), .o_exc_capture_ctr(o_exc_capture_ctr), .o_exc_gen_mismatch_ctr(o_exc_gen_mismatch_ctr), .o_fetch_pc(o_fetch_pc),
      .o_free_count(o_free_count), .o_halt_cycles(o_halt_cycles), .o_hedeleg(o_hedeleg), .o_hgatp(o_hgatp), .o_hideleg(o_hideleg),
      .o_hstatus(o_hstatus), .o_htval(o_htval), .o_irq_cause(o_irq_cause), .o_irq_ctr(o_irq_ctr), .o_irq_valid(o_irq_valid),
      .o_journal_overflow_ctr(o_journal_overflow_ctr), .o_medeleg(o_medeleg), .o_mideleg(o_mideleg), .o_mret_target(o_mret_target), .o_muldiv_ctr(o_muldiv_ctr),
      .o_pmp_data_locked(o_pmp_data_locked), .o_pmp_data_matched(o_pmp_data_matched), .o_pmp_deny_ctr(o_pmp_deny_ctr), .o_pmp_fetch_deny_ctr(o_pmp_fetch_deny_ctr), .o_pmp_fetch_locked(o_pmp_fetch_locked),
      .o_pmp_fetch_matched(o_pmp_fetch_matched), .o_pmp_locked_ctr(o_pmp_locked_ctr), .o_pmp_query_ctr(o_pmp_query_ctr), .o_pmp_store_deny_ctr(o_pmp_store_deny_ctr), .o_pmu_dcache_hit_ctr(o_pmu_dcache_hit_ctr),
      .o_pmu_dcache_miss_ctr(o_pmu_dcache_miss_ctr), .o_pmu_dcache_refill_ctr(o_pmu_dcache_refill_ctr), .o_pmu_dcache_txn_ctr(o_pmu_dcache_txn_ctr), .o_pmu_dcache_wb_ctr(o_pmu_dcache_wb_ctr), .o_pmu_icache_miss_ctr(o_pmu_icache_miss_ctr),
      .o_pmu_uop_insert_ctr(o_pmu_uop_insert_ctr), .o_pmu_uop_issue_ctr(o_pmu_uop_issue_ctr), .o_pmu_uop_kill_ctr(o_pmu_uop_kill_ctr), .o_priv(o_priv), .o_recovering_ctr(o_recovering_ctr),
      .o_redirect_ctr(o_redirect_ctr), .o_redirect_pc(o_redirect_pc), .o_redirect_valid(o_redirect_valid), .o_rename_boundary(o_rename_boundary), .o_rob_free(o_rob_free),
      .o_rob_occupied(o_rob_occupied), .o_satp(o_satp), .o_scause(o_scause), .o_sepc(o_sepc), .o_spurious_wake_ctr(o_spurious_wake_ctr),
      .o_squash_acc_ctr(o_squash_acc_ctr), .o_squash_not_committed_ctr(o_squash_not_committed_ctr), .o_squash_underflow_ctr(o_squash_underflow_ctr), .o_sret_target(o_sret_target), .o_sret_valid(o_sret_valid),
      .o_sscratch(o_sscratch), .o_sstatus(o_sstatus), .o_stval(o_stval), .o_stvec(o_stvec), .o_sys_exec_ctr(o_sys_exec_ctr),
      .o_sys_redirect_ctr(o_sys_redirect_ctr), .o_trap_cause(o_trap_cause), .o_trap_epc(o_trap_epc), .o_trap_irq_ctr(o_trap_irq_ctr), .o_trap_is_irq(o_trap_is_irq),
      .o_trap_target(o_trap_target), .o_trap_tval(o_trap_tval), .o_trap_valid(o_trap_valid), .o_v(o_v), .o_vsatp(o_vsatp),
      .o_vsepc(o_vsepc), .o_vsstatus(o_vsstatus), .o_vstvec(o_vstvec), .o_wb_collision_ctr(o_wb_collision_ctr), .o_wb_drop_ctr(o_wb_drop_ctr),
      .o_wb_dup_ctr(o_wb_dup_ctr), .o_wb_stale_ctr(o_wb_stale_ctr), .o_wb_wake_ctr(o_wb_wake_ctr), .o_wb_wr_ctr(o_wb_wr_ctr), .o_wfi_halt(o_wfi_halt),
      .pair_ld_allow_lane_c(pair_ld_allow_lane_c), .pair_st_all_ready_c(pair_st_all_ready_c), .pair_st_drain_hit_c(pair_st_drain_hit_c), .pair_st_head0_c(pair_st_head0_c), .pair_st_nst_c(pair_st_nst_c),
      .pair_st_wait_alloc_c(pair_st_wait_alloc_c), .pay_csr_addr_vec(pay_csr_addr_vec), .pay_csr_value_vec(pay_csr_value_vec), .pay_csr_we_vec(pay_csr_we_vec), .pay_exc_cause_vec(pay_exc_cause_vec),
      .pay_exc_tval_vec(pay_exc_tval_vec), .pay_store_addr_vec(pay_store_addr_vec), .pay_store_data_vec(pay_store_data_vec), .pay_store_size_vec(pay_store_size_vec), .pay_store_we_vec(pay_store_we_vec),
      .pg16k_cfg_c(pg16k_cfg_c), .pg16k_cfg_prev_q(pg16k_cfg_prev_q), .pg16k_eff_c(pg16k_eff_c), .pg16k_pmp_eff_c(pg16k_pmp_eff_c), .pg16k_split_en_c(pg16k_split_en_c),
      .port3_taken_sys(port3_taken_sys), .port3_taken_vec(port3_taken_vec), .recovering(recovering), .redir_mux_gen_c(redir_mux_gen_c), .redir_mux_idx_c(redir_mux_idx_c),
      .redir_mux_pc_c(redir_mux_pc_c), .redir_mux_taken_c(redir_mux_taken_c), .redir_mux_valid_c(redir_mux_valid_c), .ren_ckpt_valid(ren_ckpt_valid), .ren_commit_gen(ren_commit_gen),
      .ren_commit_is_fp(ren_commit_is_fp), .ren_commit_rd(ren_commit_rd), .ren_commit_tag(ren_commit_tag), .ren_commit_valid(ren_commit_valid), .ren_flush_restore(ren_flush_restore),
      .ren_squash(ren_squash), .ret_req_gated(ret_req_gated), .retire_clr_index(retire_clr_index), .retire_clr_valid(retire_clr_valid), .retire_count(retire_count),
      .retire_count_extra(retire_count_extra), .retire_pay_is_fp(retire_pay_is_fp), .retire_rob_id(retire_rob_id), .retire_sys_trap(retire_sys_trap), .rh_gen_v(rh_gen_v),
      .rh_idx_v(rh_idx_v), .rob_dst2_gen_q(rob_dst2_gen_q), .rob_dst2_rd_q(rob_dst2_rd_q), .rob_dst2_tag_q(rob_dst2_tag_q), .rob_dst2_v_q(rob_dst2_v_q),
      .rob_flush_pulse(rob_flush_pulse), .rob_fus_flag_q(rob_fus_flag_q), .rob_fus_len0_q(rob_fus_len0_q), .rob_head0_true_pc_c(rob_head0_true_pc_c), .rob_head_replay_c(rob_head_replay_c),
      .sq_pay0_addr(sq_pay0_addr), .sq_pay0_id(sq_pay0_id), .sq_pay0_ready(sq_pay0_ready), .sq_pay0_size(sq_pay0_size), .sq_pay1_addr(sq_pay1_addr),
      .sq_pay1_id(sq_pay1_id), .sq_pay1_size(sq_pay1_size), .st_chk_bytes_c(st_chk_bytes_c), .st_chk_cross_c(st_chk_cross_c), .st_chk_en_c(st_chk_en_c),
      .st_chk_hi_bytes_c(st_chk_hi_bytes_c), .st_chk_lane_c(st_chk_lane_c), .st_chk_lo_bytes_c(st_chk_lo_bytes_c), .st_chk_size_c(st_chk_size_c), .st_chk_va0_c(st_chk_va0_c),
      .st_chk_va1_c(st_chk_va1_c), .st_chk_xl_en_c(st_chk_xl_en_c), .st_cur_pass_c(st_cur_pass_c), .st_xpg_match_c(st_xpg_match_c), .sys_csr_addr_q(sys_csr_addr_q),
      .sys_csr_op_q(sys_csr_op_q), .sys_csr_reads_q(sys_csr_reads_q), .sys_csr_writes_q(sys_csr_writes_q), .sys_exc(sys_exc), .sys_exec(sys_exec),
      .sys_fence_i_q(sys_fence_i_q), .sys_fence_q(sys_fence_q), .sys_head(sys_head), .sys_hfence_gvma_q(sys_hfence_gvma_q), .sys_hfence_vvma_q(sys_hfence_vvma_q),
      .sys_ins_ready_int(sys_ins_ready_int), .sys_mret_q(sys_mret_q), .sys_priv_wr_q(sys_priv_wr_q), .sys_redir_act_now(sys_redir_act_now), .sys_redir_pc(sys_redir_pc),
      .sys_redir_req_valid(sys_redir_req_valid), .sys_sfence_has_asid_q(sys_sfence_has_asid_q), .sys_sfence_has_va_q(sys_sfence_has_va_q), .sys_sfence_inval_ir_q(sys_sfence_inval_ir_q), .sys_sfence_vma_q(sys_sfence_vma_q),
      .sys_sfence_w_inval_q(sys_sfence_w_inval_q), .sys_sinval_vma_q(sys_sinval_vma_q), .sys_src1_q(sys_src1_q), .sys_src2_q(sys_src2_q), .sys_sret_q(sys_sret_q),
      .sys_wb_valid(sys_wb_valid), .sys_wfi_q(sys_wfi_q), .tlb_hfence_gvma_valid(tlb_hfence_gvma_valid), .tlb_hfence_vvma_valid(tlb_hfence_vvma_valid), .tlb_satp_write(tlb_satp_write),
      .tlb_sfence_asid(tlb_sfence_asid), .tlb_sfence_va(tlb_sfence_va), .tlb_sfence_valid(tlb_sfence_valid), .trap_cause(trap_cause), .trap_decision(trap_decision),
      .trap_epc(trap_epc), .trap_gva(trap_gva), .trap_htinst(trap_htinst), .trap_htval(trap_htval), .trap_is_irq(trap_is_irq),
      .trap_tval(trap_tval), .uexit_commit_fire_c(uexit_commit_fire_c), .uexit_info_c(uexit_info_c), .uexit_pc_c(uexit_pc_c), .v31_smt_tb_fault_contain_c(v31_smt_tb_fault_contain_c),
      .vec_wb_valid(vec_wb_valid), .vs_pg16k_eff_c(vs_pg16k_eff_c), .wb3_ev(wb3_ev), .wb3_valid(wb3_valid), .wfi_inflight_q(wfi_inflight_q),
      .ztso_any_active_c(ztso_any_active_c), .ztso_replay_pend_q(ztso_replay_pend_q), .ztso_track_almost_full_eff_c(ztso_track_almost_full_eff_c), .ztso_track_full_eff_c(ztso_track_full_eff_c)
  );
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
  for (genvar l = 0; l < CORE_RET_N; l++) begin : g_ret_val_mask
`ifndef SYNTHESIS
    assign retire_pay_value_eff[l] = !desc_reg_we[l] ? {CORE_XLEN{1'b0}}
        : (rob_zero_elim_q[rob_head_index[l]] ? {CORE_XLEN{1'b0}}
        : (rob_mv_elim_q[rob_head_index[l]]   ? sim_prf_val_q[rob_head_tag[l]]
                                              : retire_pay_value[l]));
`else
    assign retire_pay_value_eff[l] = desc_reg_we[l] ? retire_pay_value[l] : {CORE_XLEN{1'b0}};
`endif
  end
  logic rob_head_exc_ret_c [0:CORE_RET_N-1];
  for (genvar l = 0; l < CORE_RET_N; l++) begin : g_ret_exc_mask
    assign rob_head_exc_ret_c[l] = (l == 0)
        ? (rob_head_exc[0] && !rob_head_replay_c && !redirect_valid && !recovering)
        : rob_head_exc[l];
  end
  mosaic_retire u_retire (
      .clk            (clk),
      .rst            (rst),
      .rob_valid       (rob_head_valid),
      .rob_ready       (rob_head_ready),
      .rob_exc         (rob_head_exc_ret_c),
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
      .redirect_valid (redirect_valid || recovering),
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
  mosaic_core_mmu_pmp_subsys #(
      .VEC_ENABLE(VEC_ENABLE), .ENABLE_PG16K(ENABLE_PG16K), .ENABLE_W22_CSRS(ENABLE_W22_CSRS), .CORE_NUM_THREADS(CORE_NUM_THREADS), .USE_ICS55_HARD_SRAM(USE_ICS55_HARD_SRAM),
      .CORE_TLB_SETS(CORE_TLB_SETS), .CORE_TLB_WAYS(CORE_TLB_WAYS), .HIER_MMU_V31_EN(HIER_MMU_V31_EN), .FE_PREFUS_W(FE_PREFUS_W), .CORE_WCB_ACT_EN(CORE_WCB_ACT_EN)
  ) u_mmu_pmp_subsys (
      .cache_en_i(cache_en_i), .cas_q_prep_q(cas_q_prep_q), .cfi_mem_op_q(cfi_mem_op_q), .cfi_mem_pa_q(cfi_mem_pa_q), .cfi_ord_store_ss_fault_c(cfi_ord_store_ss_fault_c),
      .cfi_pmp_need_c(cfi_pmp_need_c), .clk(clk), .csr_addr(csr_addr), .csr_henvcfg(csr_henvcfg), .csr_hgatp(csr_hgatp),
      .csr_hgatp_prev_q(csr_hgatp_prev_q), .csr_hptw_cfg(csr_hptw_cfg), .csr_hptw_guest_fmt(csr_hptw_guest_fmt), .csr_hptw_la_pwc(csr_hptw_la_pwc), .csr_hptw_ttbr1(csr_hptw_ttbr1),
      .csr_menvcfg(csr_menvcfg), .csr_mseccfg(csr_mseccfg), .csr_pmp_or_sec_we_c(csr_pmp_or_sec_we_c), .csr_pmp_wdata(csr_pmp_wdata), .csr_pmp_we(csr_pmp_we),
      .csr_priv(csr_priv), .csr_satp(csr_satp), .csr_senvcfg(csr_senvcfg), .csr_v(csr_v), .csr_v_xl(csr_v_xl),
      .csr_vsatp(csr_vsatp), .csr_vsatp_prev_q(csr_vsatp_prev_q), .csr_vsstatus(csr_vsstatus), .cvm_active_c(cvm_active_c), .cvm_itlb_cancel_c(cvm_itlb_cancel_c),
      .cvm_itlb_req_va_c(cvm_itlb_req_va_c), .cvm_itlb_req_valid_c(cvm_itlb_req_valid_c), .cvm_pmp_addr_c(cvm_pmp_addr_c), .cvm_pmp_bytes_c(cvm_pmp_bytes_c), .cvm_pmp_need_c(cvm_pmp_need_c),
      .cvm_smc_replay_pend_w(cvm_smc_replay_pend_w), .data_v_xl(data_v_xl), .dc_cpu_req(dc_cpu_req), .dc_cpu_req_ready(dc_cpu_req_ready), .dc_cpu_req_valid(dc_cpu_req_valid),
      .dcache_flush(dcache_flush), .dcache_flush_complete_c(dcache_flush_complete_c), .desc_is_store(desc_is_store), .fe_cross_pg_q(fe_cross_pg_q), .fe_fast_fetch_en_i(fe_fast_fetch_en_i),
      .fe_lbuf_pmp_any_en_c(fe_lbuf_pmp_any_en_c), .fe_p_cur_hit_c(fe_p_cur_hit_c), .fe_p_cur_wmask_c(fe_p_cur_wmask_c), .fe_p_lo_rvc_c(fe_p_lo_rvc_c), .fe_p_off0_c(fe_p_off0_c),
      .fe_p_w0_c(fe_p_w0_c), .fe_pkt_pmp_c(fe_pkt_pmp_c), .fe_pkt_push_fire_c(fe_pkt_push_fire_c), .fe_pmp_f1_bytes_c(fe_pmp_f1_bytes_c), .fe_q_xl_fault_seen_c(fe_q_xl_fault_seen_c),
      .fetch_pc_q(fetch_pc_q), .fetch_pmp_deny_c(fetch_pmp_deny_c), .fetch_xl_cancel_c(fetch_xl_cancel_c), .fetch_xl_match_c(fetch_xl_match_c), .fetch_xl_pa_c(fetch_xl_pa_c),
      .fetch_xl_pmp_q(fetch_xl_pmp_q), .fetch_xl_state_q(fetch_xl_state_q), .fetch_xl_va_c(fetch_xl_va_c), .fetch_xl_want_c(fetch_xl_want_c), .fus_defuse_st_arm_c(fus_defuse_st_arm_c),
      .fus_defuse_store_q(fus_defuse_store_q), .g_pg16k_eff_c(g_pg16k_eff_c), .h_cbo_cf_verdict(h_cbo_cf_verdict), .h_cbo_inval_verdict(h_cbo_inval_verdict), .h_cbo_zero_verdict(h_cbo_zero_verdict),
      .h_exec_mem(h_exec_mem), .h_guest_mem(h_guest_mem), .h_guest_pmm(h_guest_pmm), .h_guest_priv(h_guest_priv), .h_guest_vs_active(h_guest_vs_active),
      .h_pbmte_s(h_pbmte_s), .h_pbmte_vs(h_pbmte_vs), .h_vm_verdict(h_vm_verdict), .hs_pg16k_eff_c(hs_pg16k_eff_c), .iptw_cas_abort_rsp_q(iptw_cas_abort_rsp_q),
      .iptw_is_cas_c(iptw_is_cas_c), .iptw_mem_fault(iptw_mem_fault), .iptw_mem_rdata(iptw_mem_rdata), .iptw_mem_req_ready(iptw_mem_req_ready), .iptw_mem_rsp_valid(iptw_mem_rsp_valid),
      .itlb_xl_req_valid(itlb_xl_req_valid), .itlb_xl_rsp_ready(itlb_xl_rsp_ready), .lq_bypass_c(lq_bypass_c), .lq_exec_q(lq_exec_q), .lq_hold_pa_hi_q(lq_hold_pa_hi_q),
      .lq_hold_pmp_q(lq_hold_pmp_q), .lq_hold_q(lq_hold_q), .lq_hold_tval_q(lq_hold_tval_q), .lq_priv_q(lq_priv_q), .lq_req(lq_req),
      .lq_req_valid(lq_req_valid), .lq_stg_state_q(lq_stg_state_q), .lq_tx_req(lq_tx_req), .lq_udtlb_hit_c(lq_udtlb_hit_c), .lq_v_q(lq_v_q),
      .lq_vs_mode_q(lq_vs_mode_q), .lsu_req_addr_c(lsu_req_addr_c), .mem_owner_q(mem_owner_q), .o_csr_mstatus(o_csr_mstatus), .pg16k_cfg_c(pg16k_cfg_c),
      .pg16k_cfg_prev_q(pg16k_cfg_prev_q), .pg16k_eff_c(pg16k_eff_c), .pg16k_pmp_eff_c(pg16k_pmp_eff_c), .pg16k_split_en_c(pg16k_split_en_c), .pmp_f2_req_addr_c(pmp_f2_req_addr_c),
      .pmp_f2_req_bytes_c(pmp_f2_req_bytes_c), .pmp_smepmp_active_c(pmp_smepmp_active_c), .ptw_busy_q(ptw_busy_q), .ptw_cas_abort_rsp_q(ptw_cas_abort_rsp_q), .ptw_cas_lock_q(ptw_cas_lock_q),
      .ptw_is_cas_c(ptw_is_cas_c), .ptw_mem_fault(ptw_mem_fault), .ptw_mem_rdata(ptw_mem_rdata), .ptw_mem_req_ready(ptw_mem_req_ready), .ptw_mem_rsp_valid(ptw_mem_rsp_valid),
      .ptw_owner_q(ptw_owner_q), .ptw_sel_lq_c(ptw_sel_lq_c), .ptw_sel_st_c(ptw_sel_st_c), .ptw_xl_cancel(ptw_xl_cancel), .ptw_xl_hg_mode(ptw_xl_hg_mode),
      .ptw_xl_hg_ppn(ptw_xl_hg_ppn), .ptw_xl_kind(ptw_xl_kind), .ptw_xl_mode(ptw_xl_mode), .ptw_xl_mxr(ptw_xl_mxr), .ptw_xl_pbmte_c(ptw_xl_pbmte_c),
      .ptw_xl_perm_kind_c(ptw_xl_perm_kind_c), .ptw_xl_ppn(ptw_xl_ppn), .ptw_xl_priv(ptw_xl_priv), .ptw_xl_req_valid(ptw_xl_req_valid), .ptw_xl_rsp_ready(ptw_xl_rsp_ready),
      .ptw_xl_ss_op_c(ptw_xl_ss_op_c), .ptw_xl_sum(ptw_xl_sum), .ptw_xl_v(ptw_xl_v), .ptw_xl_va(ptw_xl_va), .ptw_xl_vs_mode(ptw_xl_vs_mode),
      .ptw_xl_vs_mxr(ptw_xl_vs_mxr), .ptw_xl_vs_pbmte_c(ptw_xl_vs_pbmte_c), .ptw_xl_vs_ppn(ptw_xl_vs_ppn), .ptw_xl_vs_sum(ptw_xl_vs_sum), .redirect_valid(redirect_valid),
      .ret_req(ret_req), .rob_head_index(rob_head_index), .rob_head_ready(rob_head_ready), .rob_head_valid(rob_head_valid), .rst(rst),
      .ser_hold_pmp_q(ser_hold_pmp_q), .ser_hold_q(ser_hold_q), .ser_hold_valid_q(ser_hold_valid_q), .ser_out_pa_hi_v_c(ser_out_pa_hi_v_c), .ser_req(ser_req),
      .ser_req_valid(ser_req_valid), .sq_drain_sel_c(sq_drain_sel_c), .sq_drain_valid(sq_drain_valid), .sq_inflight(sq_inflight), .sq_pay0_addr(sq_pay0_addr),
      .sq_pay0_ready(sq_pay0_ready), .sq_pay0_size(sq_pay0_size), .st_chk_en_c(st_chk_en_c), .st_chk_lane_c(st_chk_lane_c), .st_chk_va1_c(st_chk_va1_c),
      .st_fifo_cnt_q(st_fifo_cnt_q), .st_hit_cur_c(st_hit_cur_c), .st_lane0_active_c(st_lane0_active_c), .st_lane0_blocks_c(st_lane0_blocks_c), .st_pa_cur_c(st_pa_cur_c),
      .st_pmp_bytes_cur_c(st_pmp_bytes_cur_c), .st_r0_fault_q(st_r0_fault_q), .st_r0_match_hi_c(st_r0_match_hi_c), .st_r0_match_lo_c(st_r0_match_lo_c), .st_r0_pmp_q(st_r0_pmp_q),
      .st_udtlb_hit_c(st_udtlb_hit_c), .st_want_cur_c(st_want_cur_c), .st_xl_fault_cur_c(st_xl_fault_cur_c), .st_xpg_match_c(st_xpg_match_c), .store0_xl_fault_c(store0_xl_fault_c),
      .store0_xl_fault_now(store0_xl_fault_now), .sys_sfence_has_asid_q(sys_sfence_has_asid_q), .sys_sfence_has_va_q(sys_sfence_has_va_q), .sys_src2_q(sys_src2_q), .tlb_hfence_gvma_valid(tlb_hfence_gvma_valid),
      .tlb_hfence_vvma_valid(tlb_hfence_vvma_valid), .tlb_satp_write(tlb_satp_write), .tlb_sfence_asid(tlb_sfence_asid), .tlb_sfence_va(tlb_sfence_va), .tlb_sfence_valid(tlb_sfence_valid),
      .trap_decision(trap_decision), .uc_l0_pa_c(uc_l0_pa_c), .uc_pmp_probe_pa_c(uc_pmp_probe_pa_c), .uc_tlb_probe_va(uc_tlb_probe_va), .uc_tlb_probe_valid(uc_tlb_probe_valid),
      .udtlb_ld0_pmp_c(udtlb_ld0_pmp_c), .udtlb_st0_pmp_c(udtlb_st0_pmp_c), .v31_smt_itlb_owner_w(v31_smt_itlb_owner_w), .vec_dc_inflight_q(vec_dc_inflight_q), .vec_launch_unit(vec_launch_unit),
      .vec_lsu_busy(vec_lsu_busy), .vec_lsu_mreq_va(vec_lsu_mreq_va), .vec_lsu_mreq_valid(vec_lsu_mreq_valid), .vec_mem_req_elem(vec_mem_req_elem), .vec_mem_req_field(vec_mem_req_field),
      .vec_mem_req_ready(vec_mem_req_ready), .vec_mem_req_we(vec_mem_req_we), .vec_mem_req_wmask(vec_mem_req_wmask), .vec_rst_stop(vec_rst_stop), .vec_xl_req_accepted_c(vec_xl_req_accepted_c),
      .vs_pg16k_eff_c(vs_pg16k_eff_c), .want_imem_req(want_imem_req), .wcb_busy_c(wcb_busy_c), .cas_hi_pmp_wait_c(cas_hi_pmp_wait_c), .cfi_pmp_allow_c(cfi_pmp_allow_c),
      .csr_pmp_rdata(csr_pmp_rdata), .dtlb_busy(dtlb_busy), .dtlb_eff_pmp_c(dtlb_eff_pmp_c), .eff_priv_c(eff_priv_c), .ep_pmp_deny_c(ep_pmp_deny_c),
      .ep_pmp_wait_c(ep_pmp_wait_c), .fetch_pmp_page_uni_c(fetch_pmp_page_uni_c), .fetch_pmp_wait_c(fetch_pmp_wait_c), .fetch_xlate_active_c(fetch_xlate_active_c), .h_context_paged_c(h_context_paged_c),
      .h_load_c(h_load_c), .h_store_c(h_store_c), .iptw_mem_addr(iptw_mem_addr), .iptw_mem_req_valid(iptw_mem_req_valid), .iptw_mem_rsp_ready(iptw_mem_rsp_ready),
      .iptw_mem_wdata(iptw_mem_wdata), .iptw_mem_we(iptw_mem_we), .iptw_mem_wstrb(iptw_mem_wstrb), .iptw_pmp_fault_rsp_q(iptw_pmp_fault_rsp_q), .itlb_busy(itlb_busy),
      .itlb_eff_pmp_c(itlb_eff_pmp_c), .itlb_hit_c(itlb_hit_c), .itlb_hit_pa(itlb_hit_pa), .itlb_hit_pbmt(itlb_hit_pbmt), .itlb_unused_attr(itlb_unused_attr),
      .itlb_unused_tval(itlb_unused_tval), .itlb_xl_cause(itlb_xl_cause), .itlb_xl_fault(itlb_xl_fault), .itlb_xl_guest(itlb_xl_guest), .itlb_xl_htinst(itlb_xl_htinst),
      .itlb_xl_htval(itlb_xl_htval), .itlb_xl_pa(itlb_xl_pa), .itlb_xl_pbmt(itlb_xl_pbmt), .itlb_xl_req_ready(itlb_xl_req_ready), .itlb_xl_rsp_valid(itlb_xl_rsp_valid),
      .l0_eff_tlb_pmp_c(l0_eff_tlb_pmp_c), .mmu_d0_rsp_tval_c(mmu_d0_rsp_tval_c), .mmu_v31_d1_comb_pmp_allow(mmu_v31_d1_comb_pmp_allow), .mmu_v31_d1_comb_pmp_known(mmu_v31_d1_comb_pmp_known), .mmu_v31_inv_busy(mmu_v31_inv_busy),
      .o_itlb_hit_ctr(o_itlb_hit_ctr), .o_itlb_install_ctr(o_itlb_install_ctr), .o_itlb_sfence_ctr(o_itlb_sfence_ctr), .o_pmp_addr(o_pmp_addr), .o_pmp_cfg(o_pmp_cfg),
      .o_tlb_gen(o_tlb_gen), .o_tlb_hit_ctr(o_tlb_hit_ctr), .o_tlb_install_ctr(o_tlb_install_ctr), .o_tlb_miss_ctr(o_tlb_miss_ctr), .o_tlb_satp_flush_ctr(o_tlb_satp_flush_ctr),
      .o_tlb_sfence_ctr(o_tlb_sfence_ctr), .o_tlb_stale_ctr(o_tlb_stale_ctr), .o_tlb_walk_ctr(o_tlb_walk_ctr), .pmp_data_locked(pmp_data_locked), .pmp_data_matched(pmp_data_matched),
      .pmp_deny_ctr(pmp_deny_ctr), .pmp_f2_allow(pmp_f2_allow), .pmp_f2_lane_allow_c(pmp_f2_lane_allow_c), .pmp_fetch_allow(pmp_fetch_allow), .pmp_fetch_deny_ctr(pmp_fetch_deny_ctr),
      .pmp_fetch_locked(pmp_fetch_locked), .pmp_fetch_matched(pmp_fetch_matched), .pmp_gnt_cfi_c(pmp_gnt_cfi_c), .pmp_gnt_cvm_c(pmp_gnt_cvm_c), .pmp_gnt_lq_hi_c(pmp_gnt_lq_hi_c),
      .pmp_locked_ctr(pmp_locked_ctr), .pmp_query_ctr(pmp_query_ctr), .pmp_shared_allow_w(pmp_shared_allow_w), .pmp_shared_base_uni_w(pmp_shared_base_uni_w), .pmp_table_active_c(pmp_table_active_c),
      .ptw_dc_flushing_q(ptw_dc_flushing_q), .ptw_mem_addr(ptw_mem_addr), .ptw_mem_req_valid(ptw_mem_req_valid), .ptw_mem_rsp_ready(ptw_mem_rsp_ready), .ptw_mem_wdata(ptw_mem_wdata),
      .ptw_mem_we(ptw_mem_we), .ptw_mem_wstrb(ptw_mem_wstrb), .ptw_pmp_fault_rsp_q(ptw_pmp_fault_rsp_q), .ptw_raw_dmem_want_c(ptw_raw_dmem_want_c), .ptw_st_draining_c(ptw_st_draining_c),
      .ptw_xl_cause(ptw_xl_cause), .ptw_xl_fault(ptw_xl_fault), .ptw_xl_guest(ptw_xl_guest), .ptw_xl_htinst(ptw_xl_htinst), .ptw_xl_htval(ptw_xl_htval),
      .ptw_xl_pa(ptw_xl_pa), .ptw_xl_pbmt(ptw_xl_pbmt), .ptw_xl_pte_ss(ptw_xl_pte_ss), .ptw_xl_req_ready(ptw_xl_req_ready), .ptw_xl_rsp_valid(ptw_xl_rsp_valid),
      .st0_pmp_wait_c(st0_pmp_wait_c), .st_chk_pmp_deny_c(st_chk_pmp_deny_c), .st_chk_pmp_need_c(st_chk_pmp_need_c), .store0_pmp_deny_c(store0_pmp_deny_c), .store_env_verdict_c(store_env_verdict_c),
      .store_pmp_trap_addr_c(store_pmp_trap_addr_c), .store_pmp_trap_now(store_pmp_trap_now), .tlb_unused_attr(tlb_unused_attr), .tlb_unused_bare(tlb_unused_bare), .uc_l0_pmp_allow(uc_l0_pmp_allow),
      .uc_pmp_allow_c(uc_pmp_allow_c), .uc_pmp_read_allow_c(uc_pmp_read_allow_c), .uc_tlb_probe_a_ok(uc_tlb_probe_a_ok), .uc_tlb_probe_hit(uc_tlb_probe_hit), .uc_tlb_probe_pa(uc_tlb_probe_pa),
      .uc_tlb_probe_pbmt(uc_tlb_probe_pbmt), .uc_tlb_probe_perm_ok(uc_tlb_probe_perm_ok), .vec_fault_va_q(vec_fault_va_q), .vec_fault_va_valid_q(vec_fault_va_valid_q), .vec_lsu_mreq_ready(vec_lsu_mreq_ready),
      .vec_mem_req_addr(vec_mem_req_addr), .vec_mem_req_valid(vec_mem_req_valid), .vec_xl_busy_c(vec_xl_busy_c), .vec_xl_fault_code_q(vec_xl_fault_code_q), .vec_xl_fault_elem_q(vec_xl_fault_elem_q),
      .vec_xl_fault_field_q(vec_xl_fault_field_q), .vec_xl_fault_rsp_q(vec_xl_fault_rsp_q), .vec_xl_kind_c(vec_xl_kind_c), .vec_xl_pbmt_c(vec_xl_pbmt_c), .vec_xl_req_valid_c(vec_xl_req_valid_c),
      .vec_xl_va_c(vec_xl_va_c), .xlate_active_c(xlate_active_c)
  );
  mosaic_core_l1d_lsu_ctrl #(
      .CORE_ZTSO_SNOOP_EN(CORE_ZTSO_SNOOP_EN), .ENABLE_W22_CSRS(ENABLE_W22_CSRS), .W27_CONFLICT_ST_ARB_EN(W27_CONFLICT_ST_ARB_EN), .HIER_MMU_V31_EN(HIER_MMU_V31_EN), .CORE_HART_ID(CORE_HART_ID),
      .POD_F2_LEAN(POD_F2_LEAN), .CORE_UVRF_EN(CORE_UVRF_EN), .CORE_WCB_ACT_EN(CORE_WCB_ACT_EN), .CORE_LINMEM_IMM_PREFOLDED(CORE_LINMEM_IMM_PREFOLDED)
  ) u_l1d_lsu_ctrl (
      .br_rec_fire_c(br_rec_fire_c), .br_rec_keep_cnt_c(br_rec_keep_cnt_c), .br_rec_younger_mask_c(br_rec_younger_mask_c), .cache_en_i(cache_en_i), .cas_exp_val_c(cas_exp_val_c),
      .cas_hi_pmp_wait_c(cas_hi_pmp_wait_c), .cas_q_any_live_q(cas_q_any_live_q), .cas_q_hi_rob_gen_q(cas_q_hi_rob_gen_q), .cas_q_hi_rob_idx_q(cas_q_hi_rob_idx_q), .cas_q_hi_wb_ev(cas_q_hi_wb_ev),
      .cas_q_hi_wb_pend_q(cas_q_hi_wb_pend_q), .cas_q_rs2_q(cas_q_rs2_q), .cfi_dmem_req_addr_c(cfi_dmem_req_addr_c), .cfi_dmem_req_valid_c(cfi_dmem_req_valid_c), .cfi_dmem_req_wdata_c(cfi_dmem_req_wdata_c),
      .cfi_dmem_req_we_c(cfi_dmem_req_we_c), .cfi_exc_cause_w(cfi_exc_cause_w), .cfi_exc_valid_w(cfi_exc_valid_w), .cfi_mem_pbmt_q(cfi_mem_pbmt_q), .cfi_xl_req_kind_w_c(cfi_xl_req_kind_w_c),
      .cfi_xl_req_va_c(cfi_xl_req_va_c), .cfi_xl_req_valid_c(cfi_xl_req_valid_c), .chimera_inj_en_i(chimera_inj_en_i), .clk(clk), .core_wux_gen(core_wux_gen),
      .core_wux_tag(core_wux_tag), .core_wux_val(core_wux_val), .core_wux_valid(core_wux_valid), .csr_henvcfg(csr_henvcfg), .csr_hgatp(csr_hgatp),
      .csr_hptw_cfg(csr_hptw_cfg), .csr_hptw_guest_fmt(csr_hptw_guest_fmt), .csr_menvcfg(csr_menvcfg), .csr_mseccfg(csr_mseccfg), .csr_pmp_or_sec_we_c(csr_pmp_or_sec_we_c),
      .csr_priv(csr_priv), .csr_satp(csr_satp), .csr_scfg_chimera(csr_scfg_chimera), .csr_senvcfg(csr_senvcfg), .csr_sguest_base0(csr_sguest_base0),
      .csr_sguest_base1(csr_sguest_base1), .csr_slinmem_base(csr_slinmem_base), .csr_slinmem_limit(csr_slinmem_limit), .csr_v(csr_v), .csr_v_xl(csr_v_xl),
      .csr_vsatp(csr_vsatp), .csr_vsstatus(csr_vsstatus), .cvm_active_c(cvm_active_c), .cvm_active_lm_guard_w(cvm_active_lm_guard_w), .cvm_dc_inv_addr_w(cvm_dc_inv_addr_w),
      .cvm_dc_inv_valid_w(cvm_dc_inv_valid_w), .cvm_itlb_cancel_c(cvm_itlb_cancel_c), .cvm_smc_drain_wcb_w(cvm_smc_drain_wcb_w), .cvm_smc_replay_pend_w(cvm_smc_replay_pend_w), .data_v_xl(data_v_xl),
      .dbuf_ctl(dbuf_ctl), .dbuf_pc(dbuf_pc), .dc_cpu_req2_ready(dc_cpu_req2_ready), .dc_cpu_req_ready(dc_cpu_req_ready), .dc_cpu_rsp(dc_cpu_rsp),
      .dc_cpu_rsp2(dc_cpu_rsp2), .dc_cpu_rsp2_id(dc_cpu_rsp2_id), .dc_cpu_rsp2_line_pa(dc_cpu_rsp2_line_pa), .dc_cpu_rsp2_line_valid(dc_cpu_rsp2_line_valid), .dc_cpu_rsp2_valid(dc_cpu_rsp2_valid),
      .dc_cpu_rsp_id(dc_cpu_rsp_id), .dc_cpu_rsp_line_pa(dc_cpu_rsp_line_pa), .dc_cpu_rsp_line_valid(dc_cpu_rsp_line_valid), .dc_cpu_rsp_valid(dc_cpu_rsp_valid), .dc_mem_req(dc_mem_req),
      .dc_mem_req_cpu(dc_mem_req_cpu), .dc_mem_req_id(dc_mem_req_id), .dc_mem_req_pbmt(dc_mem_req_pbmt), .dc_mem_req_valid(dc_mem_req_valid), .dc_mem_rsp_ready(dc_mem_rsp_ready),
      .dc_snoop_busy_w(dc_snoop_busy_w), .dc_unused_cpu_rsp2_epoch(dc_unused_cpu_rsp2_epoch), .dc_unused_cpu_rsp_epoch(dc_unused_cpu_rsp_epoch), .dc_unused_cpu_rsp_len(dc_unused_cpu_rsp_len), .dc_unused_dbg_dirty(dc_unused_dbg_dirty),
      .dc_unused_dbg_valid(dc_unused_dbg_valid), .dc_unused_fault(dc_unused_fault), .dc_unused_mem_req_epoch(dc_unused_mem_req_epoch), .dc_unused_mem_req_pf(dc_unused_mem_req_pf), .dc_unused_mem_req_tag(dc_unused_mem_req_tag),
      .dcache_flush(dcache_flush), .desc_insn(desc_insn), .desc_is_store(desc_is_store), .desc_rd(desc_rd), .desc_wr_index(desc_wr_index),
      .desc_wr_valid(desc_wr_valid), .disp_mem2_agu_rs1(disp_mem2_agu_rs1), .disp_mem2_agu_rs2(disp_mem2_agu_rs2), .disp_mem2_agu_scale(disp_mem2_agu_scale), .disp_mem2_base(disp_mem2_base),
      .disp_mem2_data(disp_mem2_data), .disp_mem2_data_gen(disp_mem2_data_gen), .disp_mem2_data_tag(disp_mem2_data_tag), .disp_mem2_data_valid(disp_mem2_data_valid), .disp_mem2_dst_gen(disp_mem2_dst_gen),
      .disp_mem2_dst_tag(disp_mem2_dst_tag), .disp_mem2_dst_x0(disp_mem2_dst_x0), .disp_mem2_id(disp_mem2_id), .disp_mem2_imm(disp_mem2_imm), .disp_mem2_is_store(disp_mem2_is_store),
      .disp_mem2_size(disp_mem2_size), .disp_mem2_st_wb_val(disp_mem2_st_wb_val), .disp_mem2_valid(disp_mem2_valid), .disp_mem3_agu_rs1(disp_mem3_agu_rs1), .disp_mem3_agu_rs2(disp_mem3_agu_rs2),
      .disp_mem3_agu_scale(disp_mem3_agu_scale), .disp_mem3_base(disp_mem3_base), .disp_mem3_data(disp_mem3_data), .disp_mem3_data_gen(disp_mem3_data_gen), .disp_mem3_data_tag(disp_mem3_data_tag),
      .disp_mem3_data_valid(disp_mem3_data_valid), .disp_mem3_dst_gen(disp_mem3_dst_gen), .disp_mem3_dst_tag(disp_mem3_dst_tag), .disp_mem3_dst_x0(disp_mem3_dst_x0), .disp_mem3_id(disp_mem3_id),
      .disp_mem3_imm(disp_mem3_imm), .disp_mem3_is_store(disp_mem3_is_store), .disp_mem3_size(disp_mem3_size), .disp_mem3_st_wb_val(disp_mem3_st_wb_val), .disp_mem3_valid(disp_mem3_valid),
      .disp_mem_agu_rs1(disp_mem_agu_rs1), .disp_mem_agu_rs2(disp_mem_agu_rs2), .disp_mem_agu_scale(disp_mem_agu_scale), .disp_mem_amo_aq(disp_mem_amo_aq), .disp_mem_amo_op(disp_mem_amo_op),
      .disp_mem_amo_rl(disp_mem_amo_rl), .disp_mem_aux_wb_gen(disp_mem_aux_wb_gen), .disp_mem_aux_wb_tag(disp_mem_aux_wb_tag), .disp_mem_aux_wb_val(disp_mem_aux_wb_val), .disp_mem_aux_wb_valid(disp_mem_aux_wb_valid),
      .disp_mem_base(disp_mem_base), .disp_mem_data(disp_mem_data), .disp_mem_data_gen(disp_mem_data_gen), .disp_mem_data_tag(disp_mem_data_tag), .disp_mem_data_valid(disp_mem_data_valid),
      .disp_mem_dst_gen(disp_mem_dst_gen), .disp_mem_dst_tag(disp_mem_dst_tag), .disp_mem_dst_x0(disp_mem_dst_x0), .disp_mem_id(disp_mem_id), .disp_mem_imm(disp_mem_imm),
      .disp_mem_is_amo(disp_mem_is_amo), .disp_mem_is_lr(disp_mem_is_lr), .disp_mem_is_sc(disp_mem_is_sc), .disp_mem_is_store(disp_mem_is_store), .disp_mem_size(disp_mem_size),
      .disp_mem_st_wb_val(disp_mem_st_wb_val), .disp_mem_valid(disp_mem_valid), .dmem_req_ready(dmem_req_ready), .dmem_rsp(dmem_rsp), .dmem_rsp_valid(dmem_rsp_valid),
      .dtlb_busy(dtlb_busy), .dtlb_eff_pmp_c(dtlb_eff_pmp_c), .early_wu_c0_gen_c(early_wu_c0_gen_c), .early_wu_c0_tag_c(early_wu_c0_tag_c), .early_wu_c0_v_c(early_wu_c0_v_c),
      .early_wu_c0_val_c(early_wu_c0_val_c), .early_wu_c1_gen_c(early_wu_c1_gen_c), .early_wu_c1_tag_c(early_wu_c1_tag_c), .early_wu_c1_v_c(early_wu_c1_v_c), .early_wu_c1_val_c(early_wu_c1_val_c),
      .early_wu_lq_gen_c(early_wu_lq_gen_c), .early_wu_lq_tag_c(early_wu_lq_tag_c), .early_wu_lq_v_c(early_wu_lq_v_c), .early_wu_lq_val_c(early_wu_lq_val_c), .eff_priv_c(eff_priv_c),
      .ep_lr_ctr(ep_lr_ctr), .ep_mem_vpn(ep_mem_vpn), .ep_pipe_txn_dev(ep_pipe_txn_dev), .ep_pipe_txn_id(ep_pipe_txn_id), .ep_pipe_txn_kind(ep_pipe_txn_kind),
      .ep_pmp_deny_c(ep_pmp_deny_c), .ep_pmp_wait_c(ep_pmp_wait_c), .ep_res_ext_inval_ctr(ep_res_ext_inval_ctr), .ep_res_granule(ep_res_granule), .ep_res_valid(ep_res_valid),
      .ep_sc_fail_ctr(ep_sc_fail_ctr), .ep_sc_ok_ctr(ep_sc_ok_ctr), .ext_admit_hold_i(ext_admit_hold_i), .ext_write_addr(ext_write_addr), .ext_write_valid(ext_write_valid),
      .fe_fast_fetch_en_i(fe_fast_fetch_en_i), .fe_lbuf_pmp_any_en_c(fe_lbuf_pmp_any_en_c), .fence_block_younger_c(fence_block_younger_c), .fence_like_q(fence_like_q), .fence_pending(fence_pending),
      .fetch_xl_cancel_c(fetch_xl_cancel_c), .fp1_wb_ev(fp1_wb_ev), .fp1_wb_hi16_w(fp1_wb_hi16_w), .fp1_wb_is_fp80_w(fp1_wb_is_fp80_w), .fp1_wb_is_int_borrow_w(fp1_wb_is_int_borrow_w),
      .fp1_wb_ready(fp1_wb_ready), .fp1_wb_valid(fp1_wb_valid), .fp_load_box_mem(fp_load_box_mem), .fp_load_state_off_c(fp_load_state_off_c), .fp_state_dep_mem(fp_state_dep_mem),
      .fp_wb_ev(fp_wb_ev), .fp_wb_hi16_w(fp_wb_hi16_w), .fp_wb_is_fp80_w(fp_wb_is_fp80_w), .fp_wb_is_int_borrow_w(fp_wb_is_int_borrow_w), .fp_wb_ready(fp_wb_ready),
      .fp_wb_valid(fp_wb_valid), .h_cbo_inval_flush(h_cbo_inval_flush), .h_context_paged_c(h_context_paged_c), .h_guest_exec_perm(h_guest_exec_perm), .h_guest_mem(h_guest_mem),
      .h_guest_mxr(h_guest_mxr), .h_guest_pmm(h_guest_pmm), .h_guest_priv(h_guest_priv), .h_guest_sum(h_guest_sum), .h_guest_vs_active(h_guest_vs_active),
      .h_guest_vs_mxr(h_guest_vs_mxr), .h_guest_vs_sum(h_guest_vs_sum), .h_load_c(h_load_c), .h_pbmte_s(h_pbmte_s), .h_pbmte_vs(h_pbmte_vs),
      .h_store_c(h_store_c), .h_vm_verdict(h_vm_verdict), .iptw_mem_addr(iptw_mem_addr), .iptw_mem_req_valid(iptw_mem_req_valid), .iptw_mem_rsp_ready(iptw_mem_rsp_ready),
      .iptw_mem_wdata(iptw_mem_wdata), .iptw_mem_we(iptw_mem_we), .iptw_mem_wstrb(iptw_mem_wstrb), .iptw_pmp_fault_rsp_q(iptw_pmp_fault_rsp_q), .itlb_busy(itlb_busy),
      .itlb_unused_attr(itlb_unused_attr), .itlb_xl_rsp_valid(itlb_xl_rsp_valid), .l0_eff_tlb_pmp_c(l0_eff_tlb_pmp_c), .l8_inflight_busy_w(l8_inflight_busy_w), .l8_prev_req_pa_w(l8_prev_req_pa_w),
      .l8_prev_req_valid_w(l8_prev_req_valid_w), .loc_snoop_all_i(loc_snoop_all_i), .lq_alloc2_ready(lq_alloc2_ready), .lq_alloc_ctr(lq_alloc_ctr), .lq_alloc_ready(lq_alloc_ready),
      .lq_blocked_ctr(lq_blocked_ctr), .lq_count(lq_count), .lq_done_ctr(lq_done_ctr), .lq_fault_ctr(lq_fault_ctr), .lq_fwd_byte_ctr(lq_fwd_byte_ctr),
      .lq_inflight_count(lq_inflight_count), .lq_issue_ctr(lq_issue_ctr), .lq_mem_byte_ctr(lq_mem_byte_ctr), .lq_mismatch_ctr(lq_mismatch_ctr), .lq_replay_id(lq_replay_id),
      .lq_replay_valid(lq_replay_valid), .lq_req(lq_req), .lq_req2(lq_req2), .lq_req2_ready(lq_req2_ready), .lq_req2_valid(lq_req2_valid),
      .lq_req2_ztso_w(lq_req2_ztso_w), .lq_req_valid(lq_req_valid), .lq_req_ztso_w(lq_req_ztso_w), .lq_result2_cause(lq_result2_cause), .lq_result2_data(lq_result2_data),
      .lq_result2_dst_gen(lq_result2_dst_gen), .lq_result2_dst_tag(lq_result2_dst_tag), .lq_result2_dst_x0(lq_result2_dst_x0), .lq_result2_fault(lq_result2_fault), .lq_result2_id(lq_result2_id),
      .lq_result2_ready(lq_result2_ready), .lq_result2_tval(lq_result2_tval), .lq_result2_valid(lq_result2_valid), .lq_result_cause(lq_result_cause), .lq_result_data(lq_result_data),
      .lq_result_dst_gen(lq_result_dst_gen), .lq_result_dst_tag(lq_result_dst_tag), .lq_result_dst_x0(lq_result_dst_x0), .lq_result_fault(lq_result_fault), .lq_result_id(lq_result_id),
      .lq_result_tval(lq_result_tval), .lq_result_valid(lq_result_valid), .lq_rsp2_ready(lq_rsp2_ready), .lq_rsp_ready(lq_rsp_ready), .lq_unused_entry_pay(lq_unused_entry_pay),
      .lq_unused_fwd_mask(lq_unused_fwd_mask), .lq_unused_fwd_mask2(lq_unused_fwd_mask2), .lq_unused_last_fault_cause(lq_unused_last_fault_cause), .lq_unused_last_fault_tval(lq_unused_last_fault_tval), .lq_unused_occ(lq_unused_occ),
      .lq_unused_replay_ctr(lq_unused_replay_ctr), .lq_unused_rsp_ctr(lq_unused_rsp_ctr), .lsu_access_fault_ctr(lsu_access_fault_ctr), .lsu_misaligned_ctr(lsu_misaligned_ctr), .lsu_pool_busy(lsu_pool_busy),
      .lsu_pool_mem_req(lsu_pool_mem_req), .lsu_pool_mem_req_id(lsu_pool_mem_req_id), .lsu_pool_mem_req_valid(lsu_pool_mem_req_valid), .lsu_pool_mem_rsp_ready(lsu_pool_mem_rsp_ready), .lsu_pool_owner(lsu_pool_owner),
      .lsu_pool_pbmt_q(lsu_pool_pbmt_q), .lsu_pool_req_ready(lsu_pool_req_ready), .lsu_pool_res_own_wr_addr(lsu_pool_res_own_wr_addr), .lsu_pool_res_own_wr_bytes(lsu_pool_res_own_wr_bytes), .lsu_pool_res_own_wr_valid(lsu_pool_res_own_wr_valid),
      .lsu_pool_rsp(lsu_pool_rsp), .lsu_pool_rsp_valid(lsu_pool_rsp_valid), .lsu_txn_ctr(lsu_txn_ctr), .lsu_wb_ready(lsu_wb_ready), .mem_path_idle(mem_path_idle),
      .mmu_d0_rsp_tval_c(mmu_d0_rsp_tval_c), .o_csr_mstatus(o_csr_mstatus), .pair_ld_allow_lane_c(pair_ld_allow_lane_c), .pair_st_all_ready_c(pair_st_all_ready_c), .pair_st_drain_hit_c(pair_st_drain_hit_c),
      .pair_st_head0_c(pair_st_head0_c), .pair_st_nst_c(pair_st_nst_c), .pair_st_wait_alloc_c(pair_st_wait_alloc_c), .pg16k_eff_c(pg16k_eff_c), .pg16k_pmp_eff_c(pg16k_pmp_eff_c),
      .pmp_gnt_lq_hi_c(pmp_gnt_lq_hi_c), .pmp_shared_allow_w(pmp_shared_allow_w), .pmp_smepmp_active_c(pmp_smepmp_active_c), .pmp_table_active_c(pmp_table_active_c), .ptw_mem_addr(ptw_mem_addr),
      .ptw_mem_req_valid(ptw_mem_req_valid), .ptw_mem_rsp_ready(ptw_mem_rsp_ready), .ptw_mem_wdata(ptw_mem_wdata), .ptw_mem_we(ptw_mem_we), .ptw_mem_wstrb(ptw_mem_wstrb),
      .ptw_pmp_fault_rsp_q(ptw_pmp_fault_rsp_q), .ptw_raw_dmem_want_c(ptw_raw_dmem_want_c), .ptw_st_draining_c(ptw_st_draining_c), .ptw_xl_cause(ptw_xl_cause), .ptw_xl_fault(ptw_xl_fault),
      .ptw_xl_guest(ptw_xl_guest), .ptw_xl_htinst(ptw_xl_htinst), .ptw_xl_htval(ptw_xl_htval), .ptw_xl_pa(ptw_xl_pa), .ptw_xl_pbmt(ptw_xl_pbmt),
      .ptw_xl_req_ready(ptw_xl_req_ready), .ptw_xl_rsp_valid(ptw_xl_rsp_valid), .recovering(recovering), .redirect_valid(redirect_valid), .ret_req(ret_req),
      .rh_gen_v(rh_gen_v), .rh_idx_v(rh_idx_v), .rob_agu_addr32_q(rob_agu_addr32_q), .rob_agu_linmem_q(rob_agu_linmem_q), .rob_agu_seg_sel_q(rob_agu_seg_sel_q),
      .rob_alloc_ptr(rob_alloc_ptr), .rob_flush_pulse(rob_flush_pulse), .rob_fp80_meta_q(rob_fp80_meta_q), .rob_fp_src2_ptag_q(rob_fp_src2_ptag_q), .rob_head_gen(rob_head_gen),
      .rob_head_index(rob_head_index), .rob_head_replay_c(rob_head_replay_c), .rob_head_valid(rob_head_valid), .rob_occupied(rob_occupied), .rob_retire_ack(rob_retire_ack),
      .rob_uop_ztso_q(rob_uop_ztso_q), .rst(rst), .sq_alloc2_ready(sq_alloc2_ready), .sq_alloc_ctr(sq_alloc_ctr), .sq_alloc_ready(sq_alloc_ready),
      .sq_auth_cnt(sq_auth_cnt), .sq_commit_ctr(sq_commit_ctr), .sq_commit_ok(sq_commit_ok), .sq_commit_stale_ctr(sq_commit_stale_ctr), .sq_count(sq_count),
      .sq_drain_ctr(sq_drain_ctr), .sq_drain_req(sq_drain_req), .sq_drain_valid(sq_drain_valid), .sq_entry_pay(sq_entry_pay), .sq_fault_ctr(sq_fault_ctr),
      .sq_inflight(sq_inflight), .sq_pay0_addr(sq_pay0_addr), .sq_pay0_id(sq_pay0_id), .sq_pay0_size(sq_pay0_size), .sq_pay1_addr(sq_pay1_addr),
      .sq_pay1_id(sq_pay1_id), .sq_pay1_size(sq_pay1_size), .sq_rsp_ready(sq_rsp_ready), .sq_spared_ctr(sq_spared_ctr), .sq_squash_ctr(sq_squash_ctr),
      .sq_unused_commit_stale(sq_unused_commit_stale), .sq_unused_entry_authorised(sq_unused_entry_authorised), .sq_unused_fill2_hit(sq_unused_fill2_hit), .sq_unused_fill2_stale(sq_unused_fill2_stale), .sq_unused_fill_ctr(sq_unused_fill_ctr),
      .sq_unused_fill_hit(sq_unused_fill_hit), .sq_unused_fill_stale(sq_unused_fill_stale), .sq_unused_fill_stale_ctr(sq_unused_fill_stale_ctr), .sq_unused_last_fault_cause(sq_unused_last_fault_cause), .sq_unused_last_fault_id(sq_unused_last_fault_id),
      .sq_unused_last_fault_tval(sq_unused_last_fault_tval), .sq_unused_occ(sq_unused_occ), .st0_pmp_wait_c(st0_pmp_wait_c), .st_chk_bytes_c(st_chk_bytes_c), .st_chk_cross_c(st_chk_cross_c),
      .st_chk_en_c(st_chk_en_c), .st_chk_hi_bytes_c(st_chk_hi_bytes_c), .st_chk_lane_c(st_chk_lane_c), .st_chk_lo_bytes_c(st_chk_lo_bytes_c), .st_chk_size_c(st_chk_size_c),
      .st_chk_va0_c(st_chk_va0_c), .st_chk_va1_c(st_chk_va1_c), .st_chk_xl_en_c(st_chk_xl_en_c), .st_cur_pass_c(st_cur_pass_c), .st_xpg_match_c(st_xpg_match_c),
      .store2_wb_ready_int(store2_wb_ready_int), .store_env_verdict_c(store_env_verdict_c), .store_wb_ready_int(store_wb_ready_int), .sys_exc(sys_exc), .sys_fence_i_q(sys_fence_i_q),
      .sys_fence_q(sys_fence_q), .sys_head(sys_head), .sys_priv_wr_q(sys_priv_wr_q), .sys_sfence_vma_q(sys_sfence_vma_q), .sys_sinval_vma_q(sys_sinval_vma_q),
      .sys_src1_q(sys_src1_q), .sys_wb_valid(sys_wb_valid), .tlb_satp_write(tlb_satp_write), .tlb_sfence_valid(tlb_sfence_valid), .tlb_unused_attr(tlb_unused_attr),
      .tlb_unused_bare(tlb_unused_bare), .trap_decision(trap_decision), .uc_b2_en_c(uc_b2_en_c), .uc_imc_bus_active_q(uc_imc_bus_active_q), .uc_imc_bus_dirty_q(uc_imc_bus_dirty_q),
      .uc_imc_bus_inflight_q(uc_imc_bus_inflight_q), .uc_imc_bus_req(uc_imc_bus_req), .uc_imc_bus_req_valid(uc_imc_bus_req_valid), .uc_l0_fast2_fire_c(uc_l0_fast2_fire_c), .uc_l0_fast_fire_c(uc_l0_fast_fire_c),
      .uc_l0_nat_aligned2_c(uc_l0_nat_aligned2_c), .uc_l0_nat_aligned_c(uc_l0_nat_aligned_c), .uc_l0_pa2_c(uc_l0_pa2_c), .uc_l0_pa_c(uc_l0_pa_c), .uc_l0_pmp_allow(uc_l0_pmp_allow),
      .uc_l0_rsp2_eff_c(uc_l0_rsp2_eff_c), .uc_l0_rsp2_valid_q(uc_l0_rsp2_valid_q), .uc_l0_rsp_eff_c(uc_l0_rsp_eff_c), .uc_l0_rsp_valid_q(uc_l0_rsp_valid_q), .uc_l0_size2_bytes_c(uc_l0_size2_bytes_c),
      .uc_l0_size_bytes_c(uc_l0_size_bytes_c), .uc_pmp_allow_c(uc_pmp_allow_c), .uv_rd0_hi16_w(uv_rd0_hi16_w), .uv_rd0_pend_q(uv_rd0_pend_q), .uv_rd0_ptag_q(uv_rd0_ptag_q),
      .uv_rd0_rsp_valid_w(uv_rd0_rsp_valid_w), .uv_tag_hi16_q(uv_tag_hi16_q), .uv_v31_part_en_c(uv_v31_part_en_c), .uv_wbq_full_c(uv_wbq_full_c), .vec_mem_req_addr(vec_mem_req_addr),
      .vec_mem_req_size(vec_mem_req_size), .vec_mem_req_valid(vec_mem_req_valid), .vec_mem_req_wdata(vec_mem_req_wdata), .vec_mem_req_we(vec_mem_req_we), .vec_mem_req_wmask(vec_mem_req_wmask),
      .vec_q_has_mem_c(vec_q_has_mem_c), .vec_xl_kind_c(vec_xl_kind_c), .vec_xl_pbmt_c(vec_xl_pbmt_c), .vec_xl_req_valid_c(vec_xl_req_valid_c), .vec_xl_va_c(vec_xl_va_c),
      .wu1_gen(wu1_gen), .wu1_tag(wu1_tag), .wu1_val(wu1_val), .wu1_valid(wu1_valid), .wu_gen(wu_gen),
      .wu_tag(wu_tag), .wu_val(wu_val), .wu_valid(wu_valid), .xlate_active_c(xlate_active_c), .ztso_en_c(ztso_en_c),
      .ztso_ep_ld0_blk_c(ztso_ep_ld0_blk_c), .ztso_mid_macro_ld0_c(ztso_mid_macro_ld0_c), .ztso_mid_macro_ld1_c(ztso_mid_macro_ld1_c), .ztso_track_almost_full_eff_c(ztso_track_almost_full_eff_c), .ztso_track_full_eff_c(ztso_track_full_eff_c),
      .amo_active_c(amo_active_c), .amo_atomic_id(amo_atomic_id), .amo_atomic_valid(amo_atomic_valid), .amo_busy(amo_busy), .cas_exec_busy(cas_exec_busy),
      .cas_mem_req_valid(cas_mem_req_valid), .cas_q_prep_q(cas_q_prep_q), .cas_rsp(cas_rsp), .cas_rsp_data_hi(cas_rsp_data_hi), .cas_rsp_is_q(cas_rsp_is_q),
      .cas_rsp_ready(cas_rsp_ready), .cas_rsp_valid(cas_rsp_valid), .cas_take_c(cas_take_c), .cfi_dmem_req_ready_c(cfi_dmem_req_ready_c), .cfi_mem_access_is_ss_op_c(cfi_mem_access_is_ss_op_c),
      .cfi_mem_access_is_store_c(cfi_mem_access_is_store_c), .cfi_mem_access_valid_c(cfi_mem_access_valid_c), .cfi_ord_store_ss_fault_c(cfi_ord_store_ss_fault_c), .dc_cpu_req(dc_cpu_req), .dc_cpu_req2(dc_cpu_req2),
      .dc_cpu_req2_hit_only_c(dc_cpu_req2_hit_only_c), .dc_cpu_req2_id_c(dc_cpu_req2_id_c), .dc_cpu_req2_pbmt_c(dc_cpu_req2_pbmt_c), .dc_cpu_req2_valid(dc_cpu_req2_valid), .dc_cpu_req_id_c(dc_cpu_req_id_c),
      .dc_cpu_req_pbmt_c(dc_cpu_req_pbmt_c), .dc_cpu_req_valid(dc_cpu_req_valid), .dc_cpu_rsp2_is_imc_c(dc_cpu_rsp2_is_imc_c), .dc_cpu_rsp2_is_pf_c(dc_cpu_rsp2_is_pf_c), .dc_cpu_rsp2_is_vec_c(dc_cpu_rsp2_is_vec_c),
      .dc_cpu_rsp2_is_wcb_c(dc_cpu_rsp2_is_wcb_c), .dc_cpu_rsp2_l0_stale_c(dc_cpu_rsp2_l0_stale_c), .dc_cpu_rsp2_nb_killed_c(dc_cpu_rsp2_nb_killed_c), .dc_cpu_rsp2_ready(dc_cpu_rsp2_ready), .dc_cpu_rsp_is_imc_c(dc_cpu_rsp_is_imc_c),
      .dc_cpu_rsp_is_pf_c(dc_cpu_rsp_is_pf_c), .dc_cpu_rsp_is_vec_c(dc_cpu_rsp_is_vec_c), .dc_cpu_rsp_is_wcb_c(dc_cpu_rsp_is_wcb_c), .dc_cpu_rsp_l0_stale_c(dc_cpu_rsp_l0_stale_c), .dc_cpu_rsp_nb_killed_c(dc_cpu_rsp_nb_killed_c),
      .dc_cpu_rsp_ready(dc_cpu_rsp_ready), .dc_mem_req_ready(dc_mem_req_ready), .dc_mem_rsp(dc_mem_rsp), .dc_mem_rsp_valid(dc_mem_rsp_valid), .dc_snoop_all_eff_c(dc_snoop_all_eff_c),
      .dc_snoop_pa_eff_c(dc_snoop_pa_eff_c), .dc_snoop_valid_eff_c(dc_snoop_valid_eff_c), .dcache_inv_addr(dcache_inv_addr), .dcache_inv_amo_c(dcache_inv_amo_c), .dcache_inv_valid(dcache_inv_valid),
      .disp_mem2_agu_oob_c(disp_mem2_agu_oob_c), .disp_mem2_base_pm(disp_mem2_base_pm), .disp_mem2_full_id(disp_mem2_full_id), .disp_mem2_imm_pm(disp_mem2_imm_pm), .disp_mem2_ready(disp_mem2_ready),
      .disp_mem3_agu_oob_c(disp_mem3_agu_oob_c), .disp_mem3_base_pm(disp_mem3_base_pm), .disp_mem3_full_id(disp_mem3_full_id), .disp_mem3_imm_pm(disp_mem3_imm_pm), .disp_mem3_ready(disp_mem3_ready),
      .disp_mem_agu_oob_c(disp_mem_agu_oob_c), .disp_mem_base_pm(disp_mem_base_pm), .disp_mem_full_id(disp_mem_full_id), .disp_mem_imm_pm(disp_mem_imm_pm), .disp_mem_is_atomic(disp_mem_is_atomic),
      .disp_mem_ready(disp_mem_ready), .disp_store2_faults(disp_store2_faults), .disp_store3_faults(disp_store3_faults), .disp_store_faults(disp_store_faults), .dmem_cpu_owner(dmem_cpu_owner),
      .dmem_ep_inflight_q(dmem_ep_inflight_q), .dmem_req(dmem_req), .dmem_req_dirty_wb(dmem_req_dirty_wb), .dmem_req_pbmt_o(dmem_req_pbmt_o), .dmem_req_valid(dmem_req_valid),
      .dmem_rsp_ready(dmem_rsp_ready), .eff_pmm_priv_c(eff_pmm_priv_c), .eff_pmm_sel_c(eff_pmm_sel_c), .ep_busy(ep_busy), .ep_mem_req(ep_mem_req),
      .ep_mem_req_id(ep_mem_req_id), .ep_mem_req_ready(ep_mem_req_ready), .ep_mem_req_valid(ep_mem_req_valid), .ep_mem_rsp(ep_mem_rsp), .ep_mem_rsp_id(ep_mem_rsp_id),
      .ep_mem_rsp_ready(ep_mem_rsp_ready), .ep_mem_rsp_valid(ep_mem_rsp_valid), .ep_pbmt_c(ep_pbmt_c), .ep_rsp(ep_rsp), .ep_tval_c(ep_tval_c),
      .fence_block_younger2_c(fence_block_younger2_c), .fence_block_younger3_c(fence_block_younger3_c), .iptw_cas_abort_rsp_q(iptw_cas_abort_rsp_q), .iptw_is_cas_c(iptw_is_cas_c), .iptw_mem_fault(iptw_mem_fault),
      .iptw_mem_rdata(iptw_mem_rdata), .iptw_mem_req_ready(iptw_mem_req_ready), .iptw_mem_rsp_valid(iptw_mem_rsp_valid), .itlb_xl_rsp_ready(itlb_xl_rsp_ready), .l1d_pf_inflight_c(l1d_pf_inflight_c),
      .l8_dc_rsp_line_valid_c(l8_dc_rsp_line_valid_c), .l8_dc_rsp_valid_c(l8_dc_rsp_valid_c), .l8_prev_req_ready_c(l8_prev_req_ready_c), .loc_fence_kind_c(loc_fence_kind_c), .loc_fence_valid_c(loc_fence_valid_c),
      .loc_fence_vpn_c(loc_fence_vpn_c), .loc_inv_store_pa_c(loc_inv_store_pa_c), .loc_inv_store_valid_c(loc_inv_store_valid_c), .loc_vpn_c(loc_vpn_c), .lq2_st_aq_block_c(lq2_st_aq_block_c),
      .lq2_wb_ev(lq2_wb_ev), .lq2_wb_uv_blk_c(lq2_wb_uv_blk_c), .lq_alloc2_from3_c(lq_alloc2_from3_c), .lq_alloc2_valid(lq_alloc2_valid), .lq_alloc_from2_c(lq_alloc_from2_c),
      .lq_alloc_valid(lq_alloc_valid), .lq_bypass_c(lq_bypass_c), .lq_exec_q(lq_exec_q), .lq_flush(lq_flush), .lq_head_rob_idx_c(lq_head_rob_idx_c),
      .lq_hold_pa_hi_q(lq_hold_pa_hi_q), .lq_hold_pflush_c(lq_hold_pflush_c), .lq_hold_pmp_q(lq_hold_pmp_q), .lq_hold_q(lq_hold_q), .lq_hold_tval_q(lq_hold_tval_q),
      .lq_issue0_pa_c(lq_issue0_pa_c), .lq_issue0_pa_valid_c(lq_issue0_pa_valid_c), .lq_issue1_pa_c(lq_issue1_pa_c), .lq_issue1_pa_valid_c(lq_issue1_pa_valid_c), .lq_priv_q(lq_priv_q),
      .lq_req2_va_c(lq_req2_va_c), .lq_req_ready(lq_req_ready), .lq_result_ready(lq_result_ready), .lq_rsp0_mux_c(lq_rsp0_mux_c), .lq_rsp1_mux_c(lq_rsp1_mux_c),
      .lq_rsp2_valid(lq_rsp2_valid), .lq_rsp_valid(lq_rsp_valid), .lq_st_aq_block_c(lq_st_aq_block_c), .lq_stg_state_q(lq_stg_state_q), .lq_tx_pbmt_c(lq_tx_pbmt_c),
      .lq_tx_ready(lq_tx_ready), .lq_tx_req(lq_tx_req), .lq_tx_valid(lq_tx_valid), .lq_udtlb_hit_c(lq_udtlb_hit_c), .lq_udtlb_ld1_ok_c(lq_udtlb_ld1_ok_c),
      .lq_v_q(lq_v_q), .lq_vs_mode_q(lq_vs_mode_q), .lq_wb_ev(lq_wb_ev), .lq_wb_uv_blk_c(lq_wb_uv_blk_c), .lq_xl_htinst_q(lq_xl_htinst_q),
      .lq_xl_htval_gen_q(lq_xl_htval_gen_q), .lq_xl_htval_idx_q(lq_xl_htval_idx_q), .lq_xl_htval_q(lq_xl_htval_q), .lq_xl_htval_valid_q(lq_xl_htval_valid_q), .lsu_pool_mem_req_ready(lsu_pool_mem_req_ready),
      .lsu_pool_mem_rsp_valid(lsu_pool_mem_rsp_valid), .lsu_pool_req_valid_c(lsu_pool_req_valid_c), .lsu_pool_rsp_ready(lsu_pool_rsp_ready), .lsu_wb_ev(lsu_wb_ev), .lsu_wb_valid(lsu_wb_valid),
      .mdp_rob_wait_c(mdp_rob_wait_c), .mdp_spec_en_c(mdp_spec_en_c), .mem_owner_q(mem_owner_q), .nb_ld0_accept_c(nb_ld0_accept_c), .nb_ld0_elig_c(nb_ld0_elig_c),
      .nb_ld0_want_p0_w(nb_ld0_want_p0_w), .nb_ld0_want_p1_w(nb_ld0_want_p1_w), .nb_ld1_accept_c(nb_ld1_accept_c), .nb_ld1_want_p1_w(nb_ld1_want_p1_w), .nb_ld_any_valid_c(nb_ld_any_valid_c),
      .o_coh_snoop_busy(o_coh_snoop_busy), .o_dbg_mmio(o_dbg_mmio), .o_mem_dev_hold(o_mem_dev_hold), .o_mem_dev_txn(o_mem_dev_txn), .o_mem_dev_wait(o_mem_dev_wait),
      .o_mem_dmem_dev(o_mem_dmem_dev), .o_mem_dmem_id(o_mem_dmem_id), .o_mem_dmem_kind(o_mem_dmem_kind), .o_mem_ins_stall(o_mem_ins_stall), .o_mem_lq_alloc(o_mem_lq_alloc),
      .o_mem_lq_blocked(o_mem_lq_blocked), .o_mem_lq_done(o_mem_lq_done), .o_mem_lq_fault(o_mem_lq_fault), .o_mem_lq_fwd_bytes(o_mem_lq_fwd_bytes), .o_mem_lq_issue(o_mem_lq_issue),
      .o_mem_lq_mem_bytes(o_mem_lq_mem_bytes), .o_mem_lq_occupied(o_mem_lq_occupied), .o_mem_lq_query_mismatch(o_mem_lq_query_mismatch), .o_mem_lr_ctr(o_mem_lr_ctr), .o_mem_lsu_access_fault(o_mem_lsu_access_fault),
      .o_mem_lsu_busy(o_mem_lsu_busy), .o_mem_lsu_misaligned(o_mem_lsu_misaligned), .o_mem_lsu_txn(o_mem_lsu_txn), .o_mem_ram_txn(o_mem_ram_txn), .o_mem_req_owner(o_mem_req_owner),
      .o_mem_res_ext_inval_ctr(o_mem_res_ext_inval_ctr), .o_mem_res_granule(o_mem_res_granule), .o_mem_res_valid(o_mem_res_valid), .o_mem_sc_fail_ctr(o_mem_sc_fail_ctr), .o_mem_sc_ok_ctr(o_mem_sc_ok_ctr),
      .o_mem_sq_alloc(o_mem_sq_alloc), .o_mem_sq_auth(o_mem_sq_auth), .o_mem_sq_commit(o_mem_sq_commit), .o_mem_sq_commit_stale(o_mem_sq_commit_stale), .o_mem_sq_drain(o_mem_sq_drain),
      .o_mem_sq_fault(o_mem_sq_fault), .o_mem_sq_occupied(o_mem_sq_occupied), .o_mem_sq_spared(o_mem_sq_spared), .o_mem_sq_squash(o_mem_sq_squash), .o_mem_squash_valid(o_mem_squash_valid),
      .pair_st_chk_cnt_q(pair_st_chk_cnt_q), .pair_st_commit_pos_q(pair_st_commit_pos_q), .pair_st_commit_rem_q(pair_st_commit_rem_q), .pair_st_rgen_q(pair_st_rgen_q), .pair_st_ridx_q(pair_st_ridx_q),
      .pmm_virt_c(pmm_virt_c), .pmp_store_addr0_c(pmp_store_addr0_c), .ptw_busy_q(ptw_busy_q), .ptw_cas_abort_rsp_q(ptw_cas_abort_rsp_q), .ptw_cas_lock_q(ptw_cas_lock_q),
      .ptw_is_cas_c(ptw_is_cas_c), .ptw_mem_fault(ptw_mem_fault), .ptw_mem_rdata(ptw_mem_rdata), .ptw_mem_req_ready(ptw_mem_req_ready), .ptw_mem_rsp_valid(ptw_mem_rsp_valid),
      .ptw_owner_q(ptw_owner_q), .ptw_sel_lq_c(ptw_sel_lq_c), .ptw_sel_st_c(ptw_sel_st_c), .ptw_take_c(ptw_take_c), .ptw_xl_cancel(ptw_xl_cancel),
      .ptw_xl_hg_mode(ptw_xl_hg_mode), .ptw_xl_hg_ppn(ptw_xl_hg_ppn), .ptw_xl_kind(ptw_xl_kind), .ptw_xl_mode(ptw_xl_mode), .ptw_xl_mxr(ptw_xl_mxr),
      .ptw_xl_pbmte_c(ptw_xl_pbmte_c), .ptw_xl_perm_kind_c(ptw_xl_perm_kind_c), .ptw_xl_ppn(ptw_xl_ppn), .ptw_xl_priv(ptw_xl_priv), .ptw_xl_req_valid(ptw_xl_req_valid),
      .ptw_xl_rsp_ready(ptw_xl_rsp_ready), .ptw_xl_ss_op_c(ptw_xl_ss_op_c), .ptw_xl_sum(ptw_xl_sum), .ptw_xl_v(ptw_xl_v), .ptw_xl_va(ptw_xl_va),
      .ptw_xl_vs_mode(ptw_xl_vs_mode), .ptw_xl_vs_mxr(ptw_xl_vs_mxr), .ptw_xl_vs_pbmte_c(ptw_xl_vs_pbmte_c), .ptw_xl_vs_ppn(ptw_xl_vs_ppn), .ptw_xl_vs_sum(ptw_xl_vs_sum),
      .res_own_write_addr(res_own_write_addr), .res_own_write_bytes(res_own_write_bytes), .res_own_write_valid(res_own_write_valid), .rob_head_id(rob_head_id), .rob_st_aq_q(rob_st_aq_q),
      .rob_st_rl_q(rob_st_rl_q), .ser_addr_c(ser_addr_c), .ser_dev_out_q(ser_dev_out_q), .ser_hold_cas_rd_q(ser_hold_cas_rd_q), .ser_hold_cas_rs2_q(ser_hold_cas_rs2_q),
      .ser_hold_pbmt_q(ser_hold_pbmt_q), .ser_hold_pmp_q(ser_hold_pmp_q), .ser_hold_q(ser_hold_q), .ser_hold_tval_q(ser_hold_tval_q), .ser_hold_valid_q(ser_hold_valid_q),
      .ser_is_amo_c(ser_is_amo_c), .ser_out_dev_c(ser_out_dev_c), .ser_out_pa_hi_dw_c(ser_out_pa_hi_dw_c), .ser_out_pa_hi_v_c(ser_out_pa_hi_v_c), .ser_owner_c(ser_owner_c),
      .ser_req(ser_req), .ser_req_valid(ser_req_valid), .ser_take_c(ser_take_c), .sq_alloc2_from3_c(sq_alloc2_from3_c), .sq_alloc2_valid(sq_alloc2_valid),
      .sq_alloc_from2_c(sq_alloc_from2_c), .sq_alloc_from3_c(sq_alloc_from3_c), .sq_alloc_size(sq_alloc_size), .sq_alloc_valid(sq_alloc_valid), .sq_commit_id(sq_commit_id),
      .sq_commit_valid(sq_commit_valid), .sq_disp_mem2_data_eff_c(sq_disp_mem2_data_eff_c), .sq_disp_mem3_data_eff_c(sq_disp_mem3_data_eff_c), .sq_disp_mem_data_eff_c(sq_disp_mem_data_eff_c), .sq_drain_pa_c(sq_drain_pa_c),
      .sq_drain_pa_hi_v_c(sq_drain_pa_hi_v_c), .sq_drain_ready(sq_drain_ready), .sq_drain_sel_c(sq_drain_sel_c), .sq_inflight_cmo_q(sq_inflight_cmo_q), .sq_inflight_cross_q(sq_inflight_cross_q),
      .sq_inflight_eff_c(sq_inflight_eff_c), .sq_inflight_pa_q(sq_inflight_pa_q), .sq_inflight_size_q(sq_inflight_size_q), .sq_rsp_valid(sq_rsp_valid), .sq_squash_all(sq_squash_all),
      .sq_squash_from(sq_squash_from), .sq_squash_gen(sq_squash_gen), .sq_squash_tail(sq_squash_tail), .sq_squash_valid(sq_squash_valid), .sq_want1_c(sq_want1_c),
      .sq_want2_c(sq_want2_c), .sq_want3_c(sq_want3_c), .st_cause0_c(st_cause0_c), .st_fifo_cnt_q(st_fifo_cnt_q), .st_fifo_head_q(st_fifo_head_q),
      .st_fifo_ld_overlap_c(st_fifo_ld_overlap_c), .st_fifo_pa(st_fifo_pa), .st_fifo_pa_hi_v_q(st_fifo_pa_hi_v_q), .st_fifo_pbmt(st_fifo_pbmt), .st_fifo_size(st_fifo_size),
      .st_fill2_data_c(st_fill2_data_c), .st_fill2_id_c(st_fill2_id_c), .st_fill2_valid_eff_c(st_fill2_valid_eff_c), .st_fill_data_c(st_fill_data_c), .st_fill_id_c(st_fill_id_c),
      .st_fill_valid_eff_c(st_fill_valid_eff_c), .st_hit_cur_c(st_hit_cur_c), .st_lane0_active_c(st_lane0_active_c), .st_lane0_blocks_c(st_lane0_blocks_c), .st_pa_cur_c(st_pa_cur_c),
      .st_pmp_bytes_cur_c(st_pmp_bytes_cur_c), .st_pop_c(st_pop_c), .st_push0_c(st_push0_c), .st_push1_c(st_push1_c), .st_r0_cause_q(st_r0_cause_q),
      .st_r0_fault_q(st_r0_fault_q), .st_r0_htinst_q(st_r0_htinst_q), .st_r0_htval_q(st_r0_htval_q), .st_r0_match_hi_c(st_r0_match_hi_c), .st_r0_match_lo_c(st_r0_match_lo_c),
      .st_r0_pmp_q(st_r0_pmp_q), .st_r0_tval_q(st_r0_tval_q), .st_udtlb_hit_c(st_udtlb_hit_c), .st_want_cur_c(st_want_cur_c), .st_xl_fault_cur_c(st_xl_fault_cur_c),
      .st_xpg_p0_ok_q(st_xpg_p0_ok_q), .st_xpg_rgen_q(st_xpg_rgen_q), .st_xpg_ridx_q(st_xpg_ridx_q), .store0_xl_fault_c(store0_xl_fault_c), .store0_xl_fault_now(store0_xl_fault_now),
      .store2_cmp_valid(store2_cmp_valid), .store2_wb_ev(store2_wb_ev), .store_cmp_valid(store_cmp_valid), .store_wb_ev(store_wb_ev), .sv_fast_fwd0_ok_c(sv_fast_fwd0_ok_c),
      .sv_fast_fwd1_ok_c(sv_fast_fwd1_ok_c), .uc_dc_imc_inflight_q(uc_dc_imc_inflight_q), .uc_imc_bus_req_ready(uc_imc_bus_req_ready), .uc_imc_bus_rsp_fault(uc_imc_bus_rsp_fault), .uc_imc_bus_rsp_rdata(uc_imc_bus_rsp_rdata),
      .uc_imc_bus_rsp_valid(uc_imc_bus_rsp_valid), .uc_l0_rsp2_consumed_c(uc_l0_rsp2_consumed_c), .uc_l0_rsp_consumed_c(uc_l0_rsp_consumed_c), .udtlb_ld0_pmp_c(udtlb_ld0_pmp_c), .udtlb_ld1_ppn_c(udtlb_ld1_ppn_c),
      .udtlb_st0_pmp_c(udtlb_st0_pmp_c), .vec_dc_inflight_q(vec_dc_inflight_q), .vec_mem_req_ready(vec_mem_req_ready), .vec_mem_rsp_fault_raw(vec_mem_rsp_fault_raw), .vec_mem_rsp_rdata(vec_mem_rsp_rdata),
      .vec_mem_rsp_valid(vec_mem_rsp_valid), .vec_pmm_i(vec_pmm_i), .vec_pmm_priv_c(vec_pmm_priv_c), .vec_xl_req_accepted_c(vec_xl_req_accepted_c), .w22_dmem_wr_fire_c(w22_dmem_wr_fire_c),
      .w22_dmem_wr_inv_c(w22_dmem_wr_inv_c), .w22_dmem_wr_pa_c(w22_dmem_wr_pa_c), .w22_dmem_wr_pa_next_c(w22_dmem_wr_pa_next_c), .wcb_ack_rsp_c(wcb_ack_rsp_c), .wcb_ack_valid_q(wcb_ack_valid_q),
      .wcb_busy_c(wcb_busy_c), .wcb_dc_beat_fire_c(wcb_dc_beat_fire_c), .wcb_dc_inflight_pa_q(wcb_dc_inflight_pa_q), .wcb_dc_inflight_q(wcb_dc_inflight_q), .wcb_drain_beat_pa_c(wcb_drain_beat_pa_c),
      .wcb_empty_c(wcb_empty_c), .wcb_ext_snoop_hit_c(wcb_ext_snoop_hit_c), .wcb_fwd0_valid_q(wcb_fwd0_valid_q), .wcb_fwd1_fire_c(wcb_fwd1_fire_c), .wcb_fwd1_valid_q(wcb_fwd1_valid_q),
      .wcb_ld0_block_c(wcb_ld0_block_c), .wcb_ld1_block_c(wcb_ld1_block_c), .wcb_line_tag_flat_c(wcb_line_tag_flat_c), .wcb_line_valid_c(wcb_line_valid_c), .wcb_st_strict_wait_c(wcb_st_strict_wait_c)
  );
  logic [31:0] dc_unused_mem_beat, dc_unused_line_txn, dc_unused_bypass_txn;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] dc_loc_llb_hit, dc_loc_llb_miss, dc_loc_llb_bypass,
               dc_loc_llb_fill, dc_loc_llb_fill_refused, dc_loc_llb_inv;
  /* verilator lint_on UNUSEDSIGNAL */
  assign o_loc_llb_hit          = ENABLE_LLB ? dc_loc_llb_hit          : 32'd0;
  assign o_loc_llb_miss         = ENABLE_LLB ? dc_loc_llb_miss         : 32'd0;
  assign o_loc_llb_bypass       = ENABLE_LLB ? dc_loc_llb_bypass       : 32'd0;
  assign o_loc_llb_fill         = ENABLE_LLB ? dc_loc_llb_fill         : 32'd0;
  assign o_loc_llb_fill_refused = ENABLE_LLB ? dc_loc_llb_fill_refused : 32'd0;
  assign o_loc_llb_inv          = ENABLE_LLB ? dc_loc_llb_inv          : 32'd0;
  mosaic_l1_cache_path #(
      .IS_FETCH      (1'b0),
      .LINE_BYTES    (CORE_CACHE_LINE_BYTES),
      .SETS          (CORE_L1D_SETS),
      .WAYS          (CORE_L1D_WAYS),
      .MSHR_ENTRIES  (CORE_MSHR_ENTRIES),
      .ADDR_WIDTH    (64),
      .CPU_DATA_WIDTH(64),
      .ID_W          (CORE_DC_ID_W),
      .MAX_OUTSTANDING(CORE_DC_MAX_OUT),
      .EPOCH_W       (1),
      .NB_L1D_EN     (CORE_L1D_NB_EN),
      .DUAL_BANK_EN       (CORE_L1D_DUAL_BANK),
      .PIPE_BRIDGE_EN     (CORE_L1D_NB_EN),
      .L1_REG_DOUT_EN     (L1_REG_DOUT_EN),
      .USE_ICS55_HARD_SRAM(USE_ICS55_HARD_SRAM)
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
      .cpu_rsp_id_o    (dc_cpu_rsp_id),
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
      .mem_req_pbmt_o  (dc_mem_req_pbmt),
      .mem_rsp_valid_i (dc_mem_rsp_valid),
      .mem_rsp_ready_o (dc_mem_rsp_ready),
      .mem_rsp_i       (dc_mem_rsp),
      .mem_rsp_id_i    ({CORE_DC_ID_W{1'b0}}),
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
      .loc_llb_en_i    (ENABLE_LLB && loc_llb_en_i),
      .loc_pf_en_i     (loc_pf_en_i),
      .loc_pf_conf_thresh_i (loc_pf_conf_thresh_i),
      .loc_vpn_i       (loc_vpn_c),
      .loc_asid_i      (csr_satp[59:44]),
      .loc_pc_i        (loc_txn_pc),
      .loc_inv_store_valid_i (loc_inv_store_valid_c),
      .loc_inv_store_pa_i    (loc_inv_store_pa_c),
      .loc_inv_snoop_valid_i (dc_snoop_valid_eff_c),
      .loc_inv_snoop_pa_i    (dc_snoop_pa_eff_c),
      .loc_inv_snoop_all_i   (dc_snoop_all_eff_c),
      .loc_fence_valid_i     (loc_fence_valid_c),
      .loc_fence_kind_i      (loc_fence_kind_c),
      .loc_fence_vpn_i       (loc_fence_vpn_c),
      .loc_fence_has_vpn_i   (sys_sfence_has_va_q),
      .loc_fence_asid_i      (tlb_sfence_asid),
      .loc_fence_has_asid_i  (sys_sfence_has_asid_q),
      .loc_ctx_flush_valid_i (tlb_satp_write),
      .o_loc_llb_hit              (dc_loc_llb_hit),
      .o_loc_llb_miss             (dc_loc_llb_miss),
      .o_loc_llb_bypass           (dc_loc_llb_bypass),
      .o_loc_llb_fill             (dc_loc_llb_fill),
      .o_loc_llb_fill_refused     (dc_loc_llb_fill_refused),
      .o_loc_llb_inv              (dc_loc_llb_inv),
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
      .dbg_dirty_o     (dc_unused_dbg_dirty),
      .cpu_req2_valid_i(dc_cpu_req2_valid),
      .cpu_req2_ready_o(dc_cpu_req2_ready),
      .cpu_req2_i      (dc_cpu_req2),
      .cpu_req2_id_i   (dc_cpu_req2_id_c),
      .cpu_req2_epoch_i(1'b0),
      .cpu_req2_pbmt_i (dc_cpu_req2_pbmt_c),
      .cpu_req2_hit_only_i(dc_cpu_req2_hit_only_c),
      .cpu_rsp2_valid_o(dc_cpu_rsp2_valid),
      .cpu_rsp2_ready_i(dc_cpu_rsp2_ready),
      .cpu_rsp2_o      (dc_cpu_rsp2),
      .cpu_rsp2_id_o   (dc_cpu_rsp2_id),
      .cpu_rsp2_epoch_o(dc_unused_cpu_rsp2_epoch),
      .cpu_rsp2_line_valid_o(dc_cpu_rsp2_line_valid),
      .cpu_rsp2_line_o (dc_cpu_rsp2_line),
      .cpu_rsp2_line_pa_o(dc_cpu_rsp2_line_pa),
      .o_st_wr_valid   (dc_st_wr_valid),
      .o_st_wr_pa      (dc_st_wr_pa),
      .o_st_wr_all     (dc_st_wr_all),
      .o_snoop_busy_o  (dc_snoop_busy_w),
      .o_coh_cmo_valid (o_coh_cmo_valid),
      .o_coh_cmo_op    (o_coh_cmo_op),
      .o_coh_cmo_pa    (o_coh_cmo_pa),
      .coh_cmo_ready_i (coh_cmo_ready_i),
      .o_inv_busy_o    (dc_inv_busy_w),
      /* verilator lint_off PINCONNECTEMPTY */
      .cpu_rsp_line_way_o     (),
      .o_ic_refill_beat_valid (),
      .o_ic_refill_beat_idx   (),
      .o_ic_refill_line_idx   (),
      .o_ic_refill_beat_data  (),
      .o_ic_inv_hit_valid     (),
      .o_ic_inv_hit_line_idx  ()
      /* verilator lint_on PINCONNECTEMPTY */
  );
  // Per-pipe status is diagnostic here; request readiness remains the pool's
  // handshake. These exact-width sinks add no state.
  logic [CORE_LSU_N-1:0] lsu_unused_pipe_busy, lsu_unused_pipe_live;
  mosaic_lsu_pool u_lsu (
      .clk                  (clk),
      .rst                  (rst),
      .flush_i              (lq_flush),
      .req_valid_i          (lsu_pool_req_valid_c),
      .req_ready_o          (lsu_pool_req_ready),
      .req_i                (ser_req),
      .req_dev_i            (ser_out_dev_c),
      .req_serial_i         (ser_hold_valid_q || ser_req.is_amo || ser_req.is_lr ||
                             ser_req.is_sc || ser_req.aq || ser_req.rl || ser_req.size[2]),
      .owner_i              (ser_owner_c),
      .req_tval_i           (ser_hold_valid_q ? ser_hold_tval_q : ep_tval_c),
      .req_pbmt_i           (ser_hold_valid_q ? ser_hold_pbmt_q : ep_pbmt_c),
      .mem_req_pbmt_o       (lsu_pool_pbmt_q),
      .o_mem_vpn            (ep_mem_vpn),
      .o_mem_rob_index      (ep_mem_rob_index),
      .o_req_addr_o         (lsu_req_addr_c),
      .pmp_deny_i           (ep_pmp_deny_c),
      .rsp_valid_o          (lsu_pool_rsp_valid),
      .rsp_ready_o          (lsu_pool_rsp_ready),
      .rsp_o                (lsu_pool_rsp),
      .owner_o              (lsu_pool_owner),
      .mem_req_valid_o      (lsu_pool_mem_req_valid),
      .mem_req_ready_i      (lsu_pool_mem_req_ready),
      .mem_req_o            (lsu_pool_mem_req),
      .mem_req_id_o         (lsu_pool_mem_req_id),
      .mem_rsp_valid_i      (lsu_pool_mem_rsp_valid),
      .mem_rsp_ready_o      (lsu_pool_mem_rsp_ready),
      .mem_rsp_i            (ep_mem_rsp),
      .mem_rsp_id_i         (ep_mem_rsp_id),
      .res_hit_i            (res_hit),
      .res_set_valid_o      (res_set_valid),
      .res_set_addr_o       (res_set_addr),
      .res_check_valid_o    (res_check_valid),
      .res_check_addr_o     (res_check_addr),
      .res_consume_o        (res_consume),
      .res_own_write_valid_o(lsu_pool_res_own_wr_valid),
      .res_own_write_addr_o (lsu_pool_res_own_wr_addr),
      .res_own_write_bytes_o(lsu_pool_res_own_wr_bytes),
      .o_busy               (lsu_pool_busy),
      .o_load_busy          (lsu_pool_load_busy),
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
      .fast_path_en_i       (fe_fast_fetch_en_i),
      .req_pa_hi_valid_i    (ser_out_pa_hi_v_c),
      .req_pa_hi_dw_i       (ser_out_pa_hi_dw_c)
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
      .flush_valid_i        ((fe_bpu_en_i ? (trap_decision || rob_head_replay_c || (redirect_valid && arb_sys_redirect)) : lq_flush) || loc_snoop_all_i),
      .own_write_valid_i    (res_own_write_valid),
      .own_write_addr_i     (res_own_write_addr),
      .own_write_bytes_i    (res_own_write_bytes),
      .ext_write_valid_i    (ext_write_valid),
      .ext_write_addr_i     (ext_write_addr),
      .ext_write_bytes_i    (ext_write_bytes),
      .ext_write_line_i     (ext_write_line_i),
      .valid_o              (ep_res_valid),
      .granule_o            (ep_res_granule),
      .clear_ext_ctr_o      (ep_res_ext_inval_ctr),
      .set_ctr_o            (res_unused_set_ctr),
      .clear_ctr_o          (res_unused_clear_ctr),
      .hit_ctr_o            (res_unused_hit_ctr),
      .miss_ctr_o           (res_unused_miss_ctr)
  );
  /* verilator lint_off UNUSEDSIGNAL */
  logic                       lq_unused_ztso_viol_v;
  mosaic_uop_pkg::uop_id_t    lq_unused_ztso_viol_id;
  /* verilator lint_on UNUSEDSIGNAL */
  mosaic_load_queue u_lq (
      .clk                  (clk),
      .rst                  (rst),
      .alloc_valid_i        (lq_alloc_valid),
      .alloc_ready_o        (lq_alloc_ready),
      .alloc_id_i           (lq_alloc_from2_c ? disp_mem2_full_id : disp_mem_full_id),
      .alloc_base_i         (lq_alloc_from2_c ? disp_mem2_base_pm : disp_mem_base_pm),
      .alloc_imm_i          (lq_alloc_from2_c ? disp_mem2_imm_pm  : disp_mem_imm_pm),
      .alloc_size_i         (lq_alloc_from2_c ? disp_mem2_size    : disp_mem_size),
      .alloc_signed_i       (lq_alloc_from2_c ? disp_mem2_signed  : disp_mem_signed),
      .alloc_dst_tag_i      (lq_alloc_from2_c ? disp_mem2_dst_tag : disp_mem_dst_tag),
      .alloc_dst_gen_i      (lq_alloc_from2_c ? disp_mem2_dst_gen : disp_mem_dst_gen),
      .alloc_dst_x0_i       (lq_alloc_from2_c ? disp_mem2_dst_x0  : disp_mem_dst_x0),
      // I-040: the atomic record, so the queue never forwards into or replays an
      // AMO/LR/SC head.
      .atomic_id_i          (amo_atomic_id),
      .atomic_valid_i       (amo_atomic_valid),
      .flush_valid_i        (lq_flush),
      .spec_en_i            (mdp_spec_en_c),
      .sq_entry_pay_i       (sq_entry_pay),
      .sq_count_i           (sq_count),
      .sq_inflight_i        (sq_inflight_eff_c),
      .sq_inflight_pa_i     (sq_inflight_pa_q),
      .sq_inflight_size_i   (sq_inflight_size_q),
      .sq_inflight_exact_en_i(CORE_L0_EXACT_SQ),
      .sq_inflight_blk_all_i(!fe_fast_fetch_en_i || !(uc_b2_en_c || CORE_L1D_NB_EN) || sq_inflight_cmo_q || sq_inflight_cross_q || dcache_flush),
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
      .rsp_i                (lq_rsp0_mux_c),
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
      .violation_valid_o    (lq_replay_valid),
      .violation_id_o       (lq_replay_id),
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
      .o_entry_pay          (lq_unused_entry_pay),
      .dual_lq_en_i         (CORE_DUAL_MEM),
      .alloc2_valid_i       (lq_alloc2_valid),
      .alloc2_ready_o       (lq_alloc2_ready),
      .alloc2_id_i          (lq_alloc2_from3_c ? disp_mem3_full_id : disp_mem2_full_id),
      .alloc2_base_i        (lq_alloc2_from3_c ? disp_mem3_base_pm : disp_mem2_base_pm),
      .alloc2_imm_i         (lq_alloc2_from3_c ? disp_mem3_imm_pm  : disp_mem2_imm_pm),
      .alloc2_size_i        (lq_alloc2_from3_c ? disp_mem3_size    : disp_mem2_size),
      .alloc2_signed_i      (lq_alloc2_from3_c ? disp_mem3_signed  : disp_mem2_signed),
      .alloc2_dst_tag_i     (lq_alloc2_from3_c ? disp_mem3_dst_tag : disp_mem2_dst_tag),
      .alloc2_dst_gen_i     (lq_alloc2_from3_c ? disp_mem3_dst_gen : disp_mem2_dst_gen),
      .alloc2_dst_x0_i      (lq_alloc2_from3_c ? disp_mem3_dst_x0  : disp_mem2_dst_x0),
      .req2_valid_o         (lq_req2_valid),
      .req2_ready_i         (lq_req2_ready),
      .req2_o               (lq_req2),
      .rsp2_valid_i         (lq_rsp2_valid),
      .rsp2_ready_o         (lq_rsp2_ready),
      .rsp2_i               (lq_rsp1_mux_c),
      .result2_valid_o      (lq_result2_valid),
      .result2_ready_i      (lq_result2_ready),
      .result2_id_o         (lq_result2_id),
      .result2_dst_tag_o    (lq_result2_dst_tag),
      .result2_dst_gen_o    (lq_result2_dst_gen),
      .result2_dst_x0_o     (lq_result2_dst_x0),
      .result2_data_o       (lq_result2_data),
      .result2_cause_o      (lq_result2_cause),
      .result2_tval_o       (lq_result2_tval),
      .result2_fault_o      (lq_result2_fault),
      .result2_fwd_mask_o   (lq_unused_fwd_mask2),
      .pflush_valid_i       (br_rec_fire_c),
      .pflush_head_i        (rob_head_index[0]),
      .pflush_keep_i        (br_rec_keep_cnt_c),
      .use_rob_age_i        (CORE_BR_EXEC_RECOVER),
      .sq_auth_cnt_i        (sq_auth_cnt),
      .ooo_wb_en_i          (CORE_L1D_NB_EN),
      .l0_hit0_i            (uc_l0_tok_direct0_c),
      .l0_data0_i           ((!CORE_L0_WAVE11B) ? uc_l0_src_data_c : uc_tok_val_data_w),
      .l0_hit1_i            (uc_l0_tok_direct1_c),
      .l0_data1_i           (uc_l0_req2_data_w),
      .rsp_bypass_en_i      (CORE_L1D_NB_EN && fe_fast_fetch_en_i),
      .sv_fast_fwd0_ok_i    (sv_fast_fwd0_ok_c),
      .sv_fast_fwd1_ok_i    (sv_fast_fwd1_ok_c),
      .mdp_rob_wait_i       (mdp_rob_wait_c),
      .issue0_pa_valid_i    (lq_issue0_pa_valid_c),
      .issue0_pa_i          (lq_issue0_pa_c),
      .issue1_pa_valid_i    (lq_issue1_pa_valid_c),
      .issue1_pa_i          (lq_issue1_pa_c),
      .alloc_ztso_i         (lq_alloc_from2_c
                             ? rob_uop_ztso_q[disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]
                             : rob_uop_ztso_q[disp_mem_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]),
      .alloc2_ztso_i        (lq_alloc2_from3_c
                             ? rob_uop_ztso_q[disp_mem3_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]
                             : rob_uop_ztso_q[disp_mem2_id[CORE_UOP_W + CORE_RGEN_W +: CORE_IDX_W]]),
      .alloc_oob_fault_i    (lq_alloc_from2_c ? disp_mem2_agu_oob_c : disp_mem_agu_oob_c),
      .alloc_oob_is_store_i (!lq_alloc_from2_c && (disp_mem_is_amo || disp_mem_is_sc)),
      .alloc2_oob_fault_i   (lq_alloc2_from3_c ? disp_mem3_agu_oob_c : disp_mem2_agu_oob_c),
      .req_ztso_o           (lq_req_ztso_w),
      .req2_ztso_o          (lq_req2_ztso_w),
      .ztso_snoop_viol_valid_o(lq_unused_ztso_viol_v),
      .ztso_snoop_viol_id_o (lq_unused_ztso_viol_id)
  );
  mosaic_store_queue #(
      .NUM_THREADS(CORE_NUM_THREADS)
  ) u_sq (
      .clk                  (clk),
      .rst                  (rst),
      .alloc_valid_i        (sq_alloc_valid),
      .alloc_ready_o        (sq_alloc_ready),
      .alloc_id_i           (sq_alloc_from3_c ? disp_mem3_full_id    : (sq_alloc_from2_c ? disp_mem2_full_id    : disp_mem_full_id)),
      .alloc_base_i         (sq_alloc_from3_c ? disp_mem3_base_pm    : (sq_alloc_from2_c ? disp_mem2_base_pm    : disp_mem_base_pm)),
      .alloc_imm_i          (sq_alloc_from3_c ? disp_mem3_imm_pm     : (sq_alloc_from2_c ? disp_mem2_imm_pm     : disp_mem_imm_pm)),
      .alloc_size_i         (sq_alloc_size),
      .alloc_addr_valid_i   (1'b1),
      .alloc_data_i         (sq_alloc_from3_c ? sq_disp_mem3_data_eff_c : (sq_alloc_from2_c ? sq_disp_mem2_data_eff_c : sq_disp_mem_data_eff_c)),
      .alloc_data_valid_i   (sq_alloc_from3_c ? disp_mem3_data_valid : (sq_alloc_from2_c ? disp_mem2_data_valid : disp_mem_data_valid)),
      .alloc2_valid_i       (sq_alloc2_valid),
      .alloc2_ready_o       (sq_alloc2_ready),
      .alloc2_id_i          (sq_alloc2_from3_c ? disp_mem3_full_id    : disp_mem2_full_id),
      .alloc2_base_i        (sq_alloc2_from3_c ? disp_mem3_base_pm    : disp_mem2_base_pm),
      .alloc2_imm_i         (sq_alloc2_from3_c ? disp_mem3_imm_pm     : disp_mem2_imm_pm),
      .alloc2_size_i        (sq_alloc2_from3_c ? disp_mem3_size       : disp_mem2_size),
      .alloc2_addr_valid_i  (1'b1),
      .alloc2_data_i        (sq_alloc2_from3_c ? sq_disp_mem3_data_eff_c : sq_disp_mem2_data_eff_c),
      .alloc2_data_valid_i  (sq_alloc2_from3_c ? disp_mem3_data_valid : disp_mem2_data_valid),
      .fill_valid_i         (st_fill_valid_eff_c),
      .fill_id_i            (st_fill_id_c),
      .fill_base_i          ({CORE_XLEN{1'b0}}),
      .fill_imm_i           ({CORE_XLEN{1'b0}}),
      .fill_addr_valid_i    (1'b0),
      .fill_data_i          (st_fill_data_c),
      .fill_data_valid_i    (1'b1),
      .fill_hit_o           (sq_unused_fill_hit),
      .fill_stale_o         (sq_unused_fill_stale),
      .fill2_valid_i        (st_fill2_valid_eff_c),
      .fill2_id_i           (st_fill2_id_c),
      .fill2_base_i         ({CORE_XLEN{1'b0}}),
      .fill2_imm_i          ({CORE_XLEN{1'b0}}),
      .fill2_addr_valid_i   (1'b0),
      .fill2_data_i         (st_fill2_data_c),
      .fill2_data_valid_i   (1'b1),
      .fill2_hit_o          (sq_unused_fill2_hit),
      .fill2_stale_o        (sq_unused_fill2_stale),
      .commit_valid_i       (sq_commit_valid),
      .commit_id_i          (sq_commit_id),
      .commit_ok_o          (sq_commit_ok),
      .commit_stale_o       (sq_unused_commit_stale),
      .squash_valid_i       (sq_squash_valid),
      .squash_all_i         (sq_squash_all),
      .squash_from_index_i  (sq_squash_from),
      .squash_tail_index_i  (sq_squash_tail),
      .squash_gen_i         (sq_squash_gen),
      .pflush_valid_i       (br_rec_fire_c),
      .pflush_head_i        (rob_head_index[0]),
      .pflush_keep_i        (br_rec_keep_cnt_c),
      .o_drain_inflight     (sq_inflight),
      .drain_req_valid_o    (sq_drain_valid),
      .drain_req_ready_i    (sq_drain_ready),
      .drain_req_o          (sq_drain_req),
      .drain_rsp_valid_i    (sq_rsp_valid),
      .drain_rsp_ready_o    (sq_rsp_ready),
      .drain_rsp_i          ((CORE_WCB_ACT_EN && wcb_ack_valid_q) ? wcb_ack_rsp_c : ep_rsp),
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
  // Wave 25.5 Track 1: Cycle-Accurate Top-Down TMA L1 & L2 Performance Profiler
  //   - Strictly gated by `ENABLE_TMA_PMU` (`0` default = `0` synthesis gates).
  //   - Enforces exact per-cycle slot conservation (`WIDTH * active_cycles`):
  //       ALLOC_SLOTS + L1_FLUSH_SLOTS + L1_FE_BOUND_SLOTS + L1_BE_BOUND_SLOTS
  //       == TOTAL_SLOTS (`EFF_WIDTH * ACTIVE_CYC`).
  // ==========================================================================
  if (ENABLE_TMA_PMU) begin : g_tma_pmu
    mosaic_core_tma_pmu #(
        .POD_DONOR_CAPABLE(POD_DONOR_CAPABLE), .CORE_FTQ_LBUF(CORE_FTQ_LBUF), .CORE_PIPE_RENAME(CORE_PIPE_RENAME), .FTQ_CNT_W(FTQ_CNT_W), .CORE_BOT_N(CORE_BOT_N),
        .CORE_BOT_W(CORE_BOT_W)
    ) u_tma_pmu (
        .amo_busy(amo_busy), .bot_is_branch_q(bot_is_branch_q), .bot_is_jal_q(bot_is_jal_q), .bot_is_jalr_q(bot_is_jalr_q), .bot_is_ret_q(bot_is_ret_q),
        .bot_res_valid_q(bot_res_valid_q), .br_ckpt_misp_idx_c(br_ckpt_misp_idx_c), .br_rec_fire_c(br_rec_fire_c), .br_rec_keep_cnt_c(br_rec_keep_cnt_c), .c_ins1_ready(c_ins1_ready),
        .c_ins_ready(c_ins_ready), .c_redir_gen(c_redir_gen), .c_redir_idx(c_redir_idx), .c_redir_valid(c_redir_valid), .cache_en_i(cache_en_i),
        .clk(clk), .cvm_feed_starve_pulse_c(cvm_feed_starve_pulse_c), .dbuf_occupancy(dbuf_occupancy), .dbuf_valid_disp(dbuf_valid_disp), .dc_cpu_req(dc_cpu_req),
        .dc_cpu_req2(dc_cpu_req2), .dc_cpu_req2_ready(dc_cpu_req2_ready), .dc_cpu_req_ready(dc_cpu_req_ready), .dc_mem_req(dc_mem_req), .dc_mem_req_cpu(dc_mem_req_cpu),
        .dc_mem_req_ready(dc_mem_req_ready), .dc_mem_req_valid(dc_mem_req_valid), .dc_miss_p(dc_miss_p), .dc_refill_p(dc_refill_p), .dc_unused_fault(dc_unused_fault),
        .dcache_flush(dcache_flush), .dcache_flush_done(dcache_flush_done), .desc_is_store(desc_is_store), .disp_exhausted_ctr(disp_exhausted_ctr), .disp_mem2_is_store(disp_mem2_is_store),
        .disp_mem2_ready(disp_mem2_ready), .disp_mem2_valid(disp_mem2_valid), .disp_mem3_is_store(disp_mem3_is_store), .disp_mem3_valid(disp_mem3_valid), .disp_mem_is_atomic(disp_mem_is_atomic),
        .disp_mem_is_store(disp_mem_is_store), .disp_mem_ready(disp_mem_ready), .disp_mem_valid(disp_mem_valid), .disp_queue_full(disp_queue_full), .disp_queue_stall_ctr(disp_queue_stall_ctr),
        .disp_rob_full_ctr(disp_rob_full_ctr), .disp_squashed_ctr(disp_squashed_ctr), .disp_stall_ctr(disp_stall_ctr), .dmem_ep_inflight_q(dmem_ep_inflight_q), .fe_bpu_en_i(fe_bpu_en_i),
        .fe_fast_fetch_en_i(fe_fast_fetch_en_i), .fe_lb_replay_active_c(fe_lb_replay_active_c), .fe_pkt_push_fire_c(fe_pkt_push_fire_c), .fe_pred_btb_miss_w(fe_pred_btb_miss_w), .fe_pred_in_valid_c(fe_pred_in_valid_c),
        .fe_pred_out_btb_hit_c(fe_pred_out_btb_hit_c), .fe_pred_q_valid(fe_pred_q_valid), .fe_pred_ras_ovf_w(fe_pred_ras_ovf_w), .fe_q_is_jalr_c(fe_q_is_jalr_c), .fe_q_is_ret_c(fe_q_is_ret_c),
        .fe_rob_bot_idx_q(fe_rob_bot_idx_q), .fe_rob_is_ctrl_q(fe_rob_is_ctrl_q), .fe_sras_ovf_q(fe_sras_ovf_q), .fe_sras_sp_q(fe_sras_sp_q), .fence_block_younger2_c(fence_block_younger2_c),
        .fence_block_younger3_c(fence_block_younger3_c), .fence_block_younger_c(fence_block_younger_c), .fence_pending(fence_pending), .fp_req_ready(fp_req_ready), .ftq_cnt_q(ftq_cnt_q),
        .ic_miss_p(ic_miss_p), .imem_req_ready(imem_req_ready), .imem_req_valid(imem_req_valid), .imem_rsp_ready(imem_rsp_ready), .imem_rsp_valid(imem_rsp_valid),
        .iq_out_valid(iq_out_valid), .lq_alloc2_ready(lq_alloc2_ready), .lq_alloc_ready(lq_alloc_ready), .lq_count(lq_count), .lq_head_rob_idx_c(lq_head_rob_idx_c),
        .lq_inflight_count(lq_inflight_count), .lq_query_blocked(lq_query_blocked), .md0_unit_busy(md0_unit_busy), .md_req_ready(md_req_ready), .nb_ld0_elig_c(nb_ld0_elig_c),
        .nb_ld0_want_p0_w(nb_ld0_want_p0_w), .nb_ld0_want_p1_w(nb_ld0_want_p1_w), .nb_ld1_want_p1_w(nb_ld1_want_p1_w), .nb_ld_any_valid_c(nb_ld_any_valid_c), .pod_donor_m_wb_valid_i(pod_donor_m_wb_valid_i),
        .pod_donor_master_en_i(pod_donor_master_en_i), .pod_donor_worker_en_i(pod_donor_worker_en_i), .r1_cnt_q(r1_cnt_q), .recovering(recovering), .redirect_valid(redirect_valid),
        .rob_alloc_ok(rob_alloc_ok), .rob_alloc_valid(rob_alloc_valid), .rob_flush_pulse(rob_flush_pulse), .rob_free_rob(rob_free_rob), .rob_head_index(rob_head_index),
        .rob_head_ready(rob_head_ready), .rob_head_valid(rob_head_valid), .rob_occupied(rob_occupied), .rob_retire_ack(rob_retire_ack), .rob_slot_gen_q(rob_slot_gen_q),
        .rst(rst), .sq_alloc2_ready(sq_alloc2_ready), .sq_alloc_ready(sq_alloc_ready), .sq_count(sq_count), .sq_inflight(sq_inflight),
        .sq_want1_c(sq_want1_c), .sq_want2_c(sq_want2_c), .sq_want3_c(sq_want3_c), .st_fifo_cnt_q(st_fifo_cnt_q), .st_fifo_ld_overlap_c(st_fifo_ld_overlap_c),
        .vec_q_has_mem_c(vec_q_has_mem_c), .wfi_halt(wfi_halt), .tma_diag_pmu_flat_o(tma_diag_pmu_flat_o), .tma_pmu_flat_o(tma_pmu_flat_o)
    );
  end else begin : g_no_tma_pmu
    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_no_tma_disp_c = &{1'b0, disp_exhausted_ctr, disp_squashed_ctr,
                                   disp_stall_ctr, disp_rob_full_ctr,
                                   disp_queue_stall_ctr, disp_queue_full,
                                   fe_pred_btb_miss_w, fe_pred_ras_ovf_w, fe_sras_ovf_q,
                                   nb_ld0_want_p0_w, nb_ld0_want_p1_w, nb_ld1_want_p1_w,
                                   cvm_feed_starve_pulse_c};
    /* verilator lint_on UNUSEDSIGNAL */
    assign tma_pmu_flat_o      = '0;
    assign tma_diag_pmu_flat_o = '0;
  end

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

  // Non-blocking L1D load address/alignment/ready helpers shared with g_nb_ld_trk
  // and u_pmp (always active even when GENERATE_UNCONV == 0).
  assign uc_l0_pa_c          = lq_tx_req.base + lq_tx_req.imm;
  assign uc_l0_pa2_c         = lq_udtlb_ld1_ok_c ? {8'd0, udtlb_ld1_ppn_c, lq_req2_va_c[11:0]} : lq_req2_va_c;
  assign uc_l0_size_bytes_c  = 64'd1 << lq_tx_req.size[1:0];
  assign uc_l0_size2_bytes_c = 64'd1 << lq_req2.size[1:0];
  always_comb begin
    case (lq_tx_req.size[1:0])
      2'd0:    uc_l0_nat_aligned_c = 1'b1;
      2'd1:    uc_l0_nat_aligned_c = (uc_l0_pa_c[0] == 1'b0);
      2'd2:    uc_l0_nat_aligned_c = (uc_l0_pa_c[1:0] == 2'b00);
      default: uc_l0_nat_aligned_c = (uc_l0_pa_c[2:0] == 3'b000);
    endcase
    case (lq_req2.size[1:0])
      2'd0:    uc_l0_nat_aligned2_c = 1'b1;
      2'd1:    uc_l0_nat_aligned2_c = (uc_l0_pa2_c[0] == 1'b0);
      2'd2:    uc_l0_nat_aligned2_c = (uc_l0_pa2_c[1:0] == 2'b00);
      default: uc_l0_nat_aligned2_c = (uc_l0_pa2_c[2:0] == 3'b000);
    endcase
  end
  assign lq_req2_ready = uc_l0_fast2_fire_c || wcb_fwd1_fire_c || nb_ld1_accept_c;

  // Architectural coherent write broadcast registers (always active even when
  // GENERATE_UNCONV == 0 so multi-core/Pod coherence snoops stay live).
  logic        coh_wr_valid_q;
  logic [63:0] coh_wr_addr_q;
  logic [3:0]  coh_wr_bytes_q;
  logic        coh_wr_all_q;
  logic        coh_wr_pre_retire_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      coh_wr_valid_q      <= 1'b0;
      coh_wr_addr_q       <= 64'd0;
      coh_wr_bytes_q      <= 4'd0;
      coh_wr_all_q        <= 1'b0;
      coh_wr_pre_retire_q <= 1'b0;
    end else begin
      // Wave 24 P2-4: Include w22_dmem_wr_fire_c (Svadu PTE A/D & Zicfiss shadow-stack
      // direct dmem writes) in architectural coherent write broadcast so peer cores
      // and cluster dirty trackers observe them without stale L1D/L0 lines.
      logic sc_coh_v, vc_coh_v, w22_coh_v, cfi_coh_v, wcb_coh_v, sc_pre_ret_v;
      sc_coh_v     = ep_mem_req_valid && ep_mem_req_ready &&
                     (ep_mem_req.we || ep_mem_req.amo || ep_mem_req.size[2]);
      vc_coh_v     = vec_mem_req_valid && vec_mem_req_ready && vec_mem_req_we;
      w22_coh_v    = w22_dmem_wr_fire_c;
      cfi_coh_v    = cfi_dmem_req_valid_c && cfi_dmem_req_ready_c && cfi_dmem_req_we_c;
      wcb_coh_v    = wcb_dc_beat_fire_c;
      // RTL-P0-4: Identify ROB-head writers that fire memory writes BEFORE rob_retire_ack[0]
      // (vector stores, AMOs, Zacas CAS, SC, and Zicfiss shadow-stack writes).
      sc_pre_ret_v = sc_coh_v && (cas_mem_req_valid || ep_mem_req.amo ||
                                  (!sq_inflight && !sq_drain_sel_c));
      coh_wr_valid_q      <= sc_coh_v || vc_coh_v || w22_coh_v || wcb_coh_v;
      coh_wr_pre_retire_q <= sc_pre_ret_v || vc_coh_v || cfi_coh_v;
      coh_wr_addr_q  <= sc_coh_v  ? ep_mem_req.addr
                      : (vc_coh_v ? vec_mem_req_addr
                      : (wcb_coh_v ? wcb_drain_beat_pa_c : w22_dmem_wr_pa_next_c));
      coh_wr_bytes_q <= sc_coh_v
                      ? (ep_mem_req.size[2] ? 4'd8 : 4'(1 << ep_mem_req.size[1:0]))
                      : 4'd8;
      coh_wr_all_q   <= (sc_coh_v && vc_coh_v && (ep_mem_req.addr[63:6] != vec_mem_req_addr[63:6])) ||
                        (sc_coh_v && w22_coh_v && (ep_mem_req.addr[63:6] != w22_dmem_wr_pa_next_c[63:6])) ||
                        (vc_coh_v && w22_coh_v && (vec_mem_req_addr[63:6] != w22_dmem_wr_pa_next_c[63:6])) ||
                        (wcb_coh_v && w22_coh_v && (wcb_drain_beat_pa_c[63:6] != w22_dmem_wr_pa_next_c[63:6])) ||
                        (sc_coh_v && !ep_mem_req.size[2] &&
                         (({1'b0, ep_mem_req.addr[5:0]} + (7'd1 << ep_mem_req.size[1:0])) > 7'd64)) ||
                        (vc_coh_v && (vec_mem_req_addr[5:0] > 6'd56)) ||
                        (w22_coh_v && (w22_dmem_wr_pa_next_c[5:0] > 6'd56));
    end
  end

  generate
    if (GENERATE_UNCONV) begin : g_unconv
      mosaic_core_unconv_legacy #(
          .HART_ID(HART_ID), .VEC_ENABLE(VEC_ENABLE), .CORE_ZTSO_SNOOP_EN(CORE_ZTSO_SNOOP_EN), .USE_ICS55_HARD_SRAM(USE_ICS55_HARD_SRAM), .CORE_BR_EXEC_RECOVER(CORE_BR_EXEC_RECOVER),
          .CORE_QMAP_EN(CORE_QMAP_EN), .CORE_FUSION_2TO1(CORE_FUSION_2TO1), .FE_PREFUS_W(FE_PREFUS_W), .FE_PREFUS_CNT_W(FE_PREFUS_CNT_W), .FE_PREFUS_IDX_W(FE_PREFUS_IDX_W),
          .CORE_QMAP_OBS_N(CORE_QMAP_OBS_N), .CORE_PIPE_RENAME(CORE_PIPE_RENAME), .CORE_WCB_ACT_EN(CORE_WCB_ACT_EN)
      ) u_unconv_legacy (
          .amo_active_c(amo_active_c), .arb_sys_redirect(arb_sys_redirect), .br_rec_fire_c(br_rec_fire_c), .br_rec_keep_cnt_c(br_rec_keep_cnt_c), .br_rec_younger_mask_c(br_rec_younger_mask_c),
          .c_count(c_count), .c_grant_valid(c_grant_valid), .c_ins_ready(c_ins_ready), .c_ins_valid(c_ins_valid), .cache_en_i(cache_en_i),
          .clk(clk), .commit_ctr(commit_ctr), .core_wb_prod_ready(core_wb_prod_ready), .core_wb_prod_valid(core_wb_prod_valid), .csr_hgatp(csr_hgatp),
          .csr_mret_valid(csr_mret_valid), .csr_priv(csr_priv), .csr_satp(csr_satp), .csr_sret_commit(csr_sret_commit), .csr_v(csr_v),
          .csr_v_xl(csr_v_xl), .csr_we(csr_we), .cycle_ctr(cycle_ctr), .dbuf_ctl(dbuf_ctl), .dbuf_occupancy(dbuf_occupancy),
          .dbuf_pc(dbuf_pc), .dbuf_pop_count(dbuf_pop_count), .dbuf_valid(dbuf_valid), .dc_cpu_rsp(dc_cpu_rsp), .dc_cpu_rsp2(dc_cpu_rsp2),
          .dc_cpu_rsp2_is_imc_c(dc_cpu_rsp2_is_imc_c), .dc_cpu_rsp2_is_pf_c(dc_cpu_rsp2_is_pf_c), .dc_cpu_rsp2_is_vec_c(dc_cpu_rsp2_is_vec_c), .dc_cpu_rsp2_is_wcb_c(dc_cpu_rsp2_is_wcb_c), .dc_cpu_rsp2_l0_stale_c(dc_cpu_rsp2_l0_stale_c),
          .dc_cpu_rsp2_line(dc_cpu_rsp2_line), .dc_cpu_rsp2_line_pa(dc_cpu_rsp2_line_pa), .dc_cpu_rsp2_line_valid(dc_cpu_rsp2_line_valid), .dc_cpu_rsp2_nb_killed_c(dc_cpu_rsp2_nb_killed_c), .dc_cpu_rsp2_valid(dc_cpu_rsp2_valid),
          .dc_cpu_rsp_is_imc_c(dc_cpu_rsp_is_imc_c), .dc_cpu_rsp_is_pf_c(dc_cpu_rsp_is_pf_c), .dc_cpu_rsp_is_vec_c(dc_cpu_rsp_is_vec_c), .dc_cpu_rsp_is_wcb_c(dc_cpu_rsp_is_wcb_c), .dc_cpu_rsp_l0_stale_c(dc_cpu_rsp_l0_stale_c),
          .dc_cpu_rsp_line(dc_cpu_rsp_line), .dc_cpu_rsp_line_pa(dc_cpu_rsp_line_pa), .dc_cpu_rsp_line_valid(dc_cpu_rsp_line_valid), .dc_cpu_rsp_nb_killed_c(dc_cpu_rsp_nb_killed_c), .dc_cpu_rsp_valid(dc_cpu_rsp_valid),
          .dc_evict_pa(dc_evict_pa), .dc_evict_valid(dc_evict_valid), .dc_miss_p(dc_miss_p), .dcache_inv_addr(dcache_inv_addr), .dcache_inv_valid(dcache_inv_valid),
          .desc_wr_index(desc_wr_index), .desc_wr_insn(desc_wr_insn), .desc_wr_len(desc_wr_len), .desc_wr_valid(desc_wr_valid), .disp_head_age(disp_head_age),
          .disp_head_class(disp_head_class), .disp_head_fire(disp_head_fire), .disp_head_pc(disp_head_pc), .disp_head_s1_gen(disp_head_s1_gen), .disp_head_s1_tag(disp_head_s1_tag),
          .disp_head_s1_v(disp_head_s1_v), .disp_head_s2_gen(disp_head_s2_gen), .disp_head_s2_tag(disp_head_s2_tag), .disp_head_s2_v(disp_head_s2_v), .disp_head_valid(disp_head_valid),
          .disp_mem2_base_pm(disp_mem2_base_pm), .disp_mem2_id(disp_mem2_id), .disp_mem2_imm_pm(disp_mem2_imm_pm), .disp_mem2_is_store(disp_mem2_is_store), .disp_mem2_ready(disp_mem2_ready),
          .disp_mem2_valid(disp_mem2_valid), .disp_mem3_base_pm(disp_mem3_base_pm), .disp_mem3_id(disp_mem3_id), .disp_mem3_imm_pm(disp_mem3_imm_pm), .disp_mem3_is_store(disp_mem3_is_store),
          .disp_mem3_ready(disp_mem3_ready), .disp_mem3_valid(disp_mem3_valid), .disp_mem_base_pm(disp_mem_base_pm), .disp_mem_id(disp_mem_id), .disp_mem_imm_pm(disp_mem_imm_pm),
          .disp_mem_is_amo(disp_mem_is_amo), .disp_mem_is_lr(disp_mem_is_lr), .disp_mem_is_sc(disp_mem_is_sc), .disp_mem_is_store(disp_mem_is_store), .disp_mem_ready(disp_mem_ready),
          .disp_mem_valid(disp_mem_valid), .disp_qmap_ptr_pc(disp_qmap_ptr_pc), .disp_qmap_ptr_size(disp_qmap_ptr_size), .disp_qmap_ptr_va(disp_qmap_ptr_va), .disp_qmap_ptr_valid(disp_qmap_ptr_valid),
          .disp_qmap_rdy_pc(disp_qmap_rdy_pc), .disp_qmap_rdy_size(disp_qmap_rdy_size), .disp_qmap_rdy_va(disp_qmap_rdy_va), .disp_qmap_rdy_valid(disp_qmap_rdy_valid), .disp_rc_q_gen(disp_rc_q_gen),
          .disp_rc_q_tag(disp_rc_q_tag), .disp_rc_q_valid(disp_rc_q_valid), .dmem_rsp(dmem_rsp), .eff_priv_c(eff_priv_c), .ep_busy(ep_busy),
          .ep_mem_req(ep_mem_req), .ep_mem_req_ready(ep_mem_req_ready), .ep_mem_req_valid(ep_mem_req_valid), .ev_rd(ev_rd), .ev_reg_we(ev_reg_we),
          .ev_trap(ev_trap), .ev_valid(ev_valid), .ev_value(ev_value), .ext_write_addr(ext_write_addr), .ext_write_bytes(ext_write_bytes),
          .ext_write_valid(ext_write_valid), .fe_bpu_en_i(fe_bpu_en_i), .fe_consumed_raw_cnt_c(fe_consumed_raw_cnt_c), .fe_fast_fetch_en_i(fe_fast_fetch_en_i), .fe_lbuf_pmp_any_en_c(fe_lbuf_pmp_any_en_c),
          .fe_pkt_fault_c(fe_pkt_fault_c), .fe_pkt_pmp_c(fe_pkt_pmp_c), .fe_pol_csr_we_c(fe_pol_csr_we_c), .fe_policy_eff_c(fe_policy_eff_c), .fe_sec_dom_tag_c(fe_sec_dom_tag_c),
          .fp_state_dep_mem(fp_state_dep_mem), .grp_ctl(grp_ctl), .grp_in_bits(grp_in_bits), .grp_in_fault(grp_in_fault), .grp_in_illegal(grp_in_illegal),
          .grp_in_len(grp_in_len), .grp_in_pc(grp_in_pc), .grp_in_pmp(grp_in_pmp), .grp_lane_bits(grp_lane_bits), .grp_lane_len(grp_lane_len),
          .grp_lane_pc(grp_lane_pc), .grp_take(grp_take), .h_guest_mem(h_guest_mem), .h_load_c(h_load_c), .iptw_mem_req_valid(iptw_mem_req_valid),
          .iq_push_valid(iq_push_valid), .irq_valid(irq_valid), .loc_fence_valid_c(loc_fence_valid_c), .loc_inv_store_pa_c(loc_inv_store_pa_c), .loc_inv_store_valid_c(loc_inv_store_valid_c),
          .loc_snoop_all_i(loc_snoop_all_i), .lq2_st_aq_block_c(lq2_st_aq_block_c), .lq_blocked_ctr(lq_blocked_ctr), .lq_bypass_c(lq_bypass_c), .lq_count(lq_count),
          .lq_flush(lq_flush), .lq_hold_pflush_c(lq_hold_pflush_c), .lq_inflight_count(lq_inflight_count), .lq_req2(lq_req2), .lq_req2_valid(lq_req2_valid),
          .lq_req2_ztso_w(lq_req2_ztso_w), .lq_req_ztso_w(lq_req_ztso_w), .lq_result2_data(lq_result2_data), .lq_result2_dst_gen(lq_result2_dst_gen), .lq_result2_dst_tag(lq_result2_dst_tag),
          .lq_result2_dst_x0(lq_result2_dst_x0), .lq_result2_fault(lq_result2_fault), .lq_result2_valid(lq_result2_valid), .lq_result_data(lq_result_data), .lq_result_dst_gen(lq_result_dst_gen),
          .lq_result_dst_tag(lq_result_dst_tag), .lq_result_dst_x0(lq_result_dst_x0), .lq_result_fault(lq_result_fault), .lq_result_valid(lq_result_valid), .lq_st_aq_block_c(lq_st_aq_block_c),
          .lq_tx_pbmt_c(lq_tx_pbmt_c), .lq_tx_ready(lq_tx_ready), .lq_tx_req(lq_tx_req), .lq_tx_valid(lq_tx_valid), .lq_udtlb_ld1_ok_c(lq_udtlb_ld1_ok_c),
          .mem_owner_q(mem_owner_q), .o_wb_pub1_gen(o_wb_pub1_gen), .o_wb_pub1_index(o_wb_pub1_index), .o_wb_pub1_valid(o_wb_pub1_valid), .o_wb_pub1_value(o_wb_pub1_value),
          .o_wb_pub_gen(o_wb_pub_gen), .o_wb_pub_index(o_wb_pub_index), .o_wb_pub_valid(o_wb_pub_valid), .o_wb_pub_value(o_wb_pub_value), .o_wb_pubx_gen(o_wb_pubx_gen),
          .o_wb_pubx_index(o_wb_pubx_index), .o_wb_pubx_valid(o_wb_pubx_valid), .o_wb_pubx_value(o_wb_pubx_value), .omni_vec_vta_ovr_c(omni_vec_vta_ovr_c), .ptw_mem_req_valid(ptw_mem_req_valid),
          .qmap_iq_obs_bits(qmap_iq_obs_bits), .qmap_iq_obs_ctl(qmap_iq_obs_ctl), .qmap_iq_obs_len(qmap_iq_obs_len), .qmap_iq_obs_pc(qmap_iq_obs_pc), .qmap_iq_obs_valid(qmap_iq_obs_valid),
          .r1_valid_q(r1_valid_q), .recovering(recovering), .redirect_valid(redirect_valid), .ren_alloc_exhausted(ren_alloc_exhausted), .ren_alloc_new_valid(ren_alloc_new_valid),
          .ren_new_gen(ren_new_gen), .ren_new_tag(ren_new_tag), .ren_rs_gen(ren_rs_gen), .ren_rs_tag(ren_rs_tag), .ren_wb1_gen(ren_wb1_gen),
          .ren_wb1_tag(ren_wb1_tag), .ren_wb1_valid_to_ren(ren_wb1_valid_to_ren), .ren_wb_gen(ren_wb_gen), .ren_wb_tag(ren_wb_tag), .ren_wb_valid_to_ren(ren_wb_valid_to_ren),
          .ren_wbx_gen(ren_wbx_gen), .ren_wbx_tag(ren_wbx_tag), .ren_wbx_valid_to_ren(ren_wbx_valid_to_ren), .ret_req(ret_req), .rob_alloc_gen(rob_alloc_gen),
          .rob_alloc_index(rob_alloc_index), .rob_alloc_ok(rob_alloc_ok), .rob_flush_pulse(rob_flush_pulse), .rob_head_gen(rob_head_gen), .rob_head_id(rob_head_id),
          .rob_head_index(rob_head_index), .rob_head_pc(rob_head_pc), .rob_head_valid(rob_head_valid), .rob_retire_ack(rob_retire_ack), .rst(rst),
          .ser_addr_c(ser_addr_c), .ser_dev_out_q(ser_dev_out_q), .ser_hold_q(ser_hold_q), .ser_hold_valid_q(ser_hold_valid_q), .ser_is_amo_c(ser_is_amo_c),
          .ser_out_dev_c(ser_out_dev_c), .ser_take_c(ser_take_c), .sq_count(sq_count), .sq_drain_pa_c(sq_drain_pa_c), .sq_drain_pa_hi_v_c(sq_drain_pa_hi_v_c),
          .sq_drain_req(sq_drain_req), .sq_drain_valid(sq_drain_valid), .sq_entry_pay(sq_entry_pay), .sq_inflight(sq_inflight), .sq_inflight_cmo_q(sq_inflight_cmo_q),
          .sq_inflight_cross_q(sq_inflight_cross_q), .sq_inflight_eff_c(sq_inflight_eff_c), .sq_inflight_pa_q(sq_inflight_pa_q), .sq_inflight_size_q(sq_inflight_size_q), .st_fifo_cnt_q(st_fifo_cnt_q),
          .st_fifo_head_q(st_fifo_head_q), .st_fifo_pa(st_fifo_pa), .st_fifo_pa_hi_v_q(st_fifo_pa_hi_v_q), .st_fifo_pbmt(st_fifo_pbmt), .st_fifo_size(st_fifo_size),
          .st_pop_c(st_pop_c), .sys_exc(sys_exc), .sys_fence_i_q(sys_fence_i_q), .sys_fence_q(sys_fence_q), .sys_mret_q(sys_mret_q),
          .sys_sfence_has_va_q(sys_sfence_has_va_q), .sys_sret_q(sys_sret_q), .sys_wb_valid(sys_wb_valid), .tlb_hfence_gvma_valid(tlb_hfence_gvma_valid), .tlb_hfence_vvma_valid(tlb_hfence_vvma_valid),
          .tlb_satp_write(tlb_satp_write), .tlb_sfence_va(tlb_sfence_va), .tlb_sfence_valid(tlb_sfence_valid), .trap_decision(trap_decision), .uc_dc_imc_inflight_q(uc_dc_imc_inflight_q),
          .uc_imc_bus_req_ready(uc_imc_bus_req_ready), .uc_imc_bus_rsp_fault(uc_imc_bus_rsp_fault), .uc_imc_bus_rsp_rdata(uc_imc_bus_rsp_rdata), .uc_imc_bus_rsp_valid(uc_imc_bus_rsp_valid), .uc_l0_nat_aligned2_c(uc_l0_nat_aligned2_c),
          .uc_l0_nat_aligned_c(uc_l0_nat_aligned_c), .uc_l0_pa2_c(uc_l0_pa2_c), .uc_l0_pa_c(uc_l0_pa_c), .uc_l0_pmp_allow(uc_l0_pmp_allow), .uc_l0_rsp2_consumed_c(uc_l0_rsp2_consumed_c),
          .uc_l0_rsp_consumed_c(uc_l0_rsp_consumed_c), .uc_l0_size2_bytes_c(uc_l0_size2_bytes_c), .uc_l0_size_bytes_c(uc_l0_size_bytes_c), .uc_pmp_allow_c(uc_pmp_allow_c), .uc_tlb_probe_a_ok(uc_tlb_probe_a_ok),
          .uc_tlb_probe_hit(uc_tlb_probe_hit), .uc_tlb_probe_pa(uc_tlb_probe_pa), .uc_tlb_probe_pbmt(uc_tlb_probe_pbmt), .uc_tlb_probe_perm_ok(uc_tlb_probe_perm_ok), .unconv_bctrl_en_i(unconv_bctrl_en_i),
          .unconv_lt_en_i(unconv_lt_en_i), .unconv_mpp_en_i(unconv_mpp_en_i), .unconv_shadow_en_i(unconv_shadow_en_i), .unconv_spec_off_i(unconv_spec_off_i), .unconv_vrep_en_i(unconv_vrep_en_i),
          .vec_alu_exec_valid(vec_alu_exec_valid), .vec_alu_scalar(vec_alu_scalar), .vec_block(vec_block), .vec_desc_illegal(vec_desc_illegal), .vec_mem_req_addr(vec_mem_req_addr),
          .vec_mem_req_ready(vec_mem_req_ready), .vec_mem_req_valid(vec_mem_req_valid), .vec_mem_req_we(vec_mem_req_we), .vec_pay_q(vec_pay_q), .vec_pool_done(vec_pool_done),
          .vec_state_q(vec_state_q), .vec_valid_q(vec_valid_q), .vec_vl(vec_vl), .vec_vlmax(vec_vlmax), .vec_vrf_wr_base(vec_vrf_wr_base),
          .vec_vrf_wr_data(vec_vrf_wr_data), .vec_vrf_wr_elem(vec_vrf_wr_elem), .vec_vrf_wr_gnt(vec_vrf_wr_gnt), .vec_vrf_wr_lmul(vec_vrf_wr_lmul), .vec_vrf_wr_sew(vec_vrf_wr_sew),
          .vec_vrf_wr_valid(vec_vrf_wr_valid), .vec_vstart(vec_vstart), .vec_vtype(vec_vtype), .w22_dmem_wr_inv_c(w22_dmem_wr_inv_c), .w22_dmem_wr_pa_c(w22_dmem_wr_pa_c),
          .wb3_ev(wb3_ev), .wb3_valid(wb3_valid), .wcb_dc_inflight_pa_q(wcb_dc_inflight_pa_q), .wcb_dc_inflight_q(wcb_dc_inflight_q), .wcb_empty_c(wcb_empty_c),
          .wcb_ld0_block_c(wcb_ld0_block_c), .wcb_ld1_block_c(wcb_ld1_block_c), .wcb_line_tag_flat_c(wcb_line_tag_flat_c), .wcb_line_valid_c(wcb_line_valid_c), .wcb_st_strict_wait_c(wcb_st_strict_wait_c),
          .wfi_halt(wfi_halt), .xlate_active_c(xlate_active_c), .ztso_ep_ld0_blk_c(ztso_ep_ld0_blk_c), .ztso_mid_macro_ld0_c(ztso_mid_macro_ld0_c), .ztso_mid_macro_ld1_c(ztso_mid_macro_ld1_c),
          .ztso_track_almost_full_eff_c(ztso_track_almost_full_eff_c), .ztso_track_full_eff_c(ztso_track_full_eff_c), .l8_inflight_busy_w(l8_inflight_busy_w), .l8_inflight_fill_ok_w(l8_inflight_fill_ok_w), .l8_inflight_spec_w(l8_inflight_spec_w),
          .l8_prev_req_pa_w(l8_prev_req_pa_w), .l8_prev_req_spec_w(l8_prev_req_spec_w), .l8_prev_req_valid_w(l8_prev_req_valid_w), .o_unconv_bctrl_mode(o_unconv_bctrl_mode), .o_unconv_fusion_pkt_cnt(o_unconv_fusion_pkt_cnt),
          .o_unconv_l0_hit_cnt(o_unconv_l0_hit_cnt), .o_unconv_l0_inv_cnt(o_unconv_l0_inv_cnt), .o_unconv_lt_l_cnt(o_unconv_lt_l_cnt), .o_unconv_lt_t_cnt(o_unconv_lt_t_cnt), .o_unconv_mpp_drop_cnt(o_unconv_mpp_drop_cnt),
          .o_unconv_mpp_issued_cnt(o_unconv_mpp_issued_cnt), .o_unconv_rc_hit_cnt(o_unconv_rc_hit_cnt), .o_unconv_rc_miss_cnt(o_unconv_rc_miss_cnt), .o_unconv_shadow_pf_cnt(o_unconv_shadow_pf_cnt), .o_unconv_tok_fallback_cnt(o_unconv_tok_fallback_cnt),
          .o_unconv_tok_val_hit_cnt(o_unconv_tok_val_hit_cnt), .o_unconv_vrep_comp_cnt(o_unconv_vrep_comp_cnt), .qmap_ld_ret_gen_q(qmap_ld_ret_gen_q), .qmap_ld_ret_tag_q(qmap_ld_ret_tag_q), .qmap_ld_ret_v_q(qmap_ld_ret_v_q),
          .qmap_ld_ret_val_q(qmap_ld_ret_val_q), .uc_b2_en_c(uc_b2_en_c), .uc_fus_any_live_c(uc_fus_any_live_c), .uc_imc_bus_active_q(uc_imc_bus_active_q), .uc_imc_bus_dirty_q(uc_imc_bus_dirty_q),
          .uc_imc_bus_inflight_q(uc_imc_bus_inflight_q), .uc_imc_bus_req(uc_imc_bus_req), .uc_imc_bus_req_valid(uc_imc_bus_req_valid), .uc_l0_fast2_fire_c(uc_l0_fast2_fire_c), .uc_l0_fast_fire_c(uc_l0_fast_fire_c),
          .uc_l0_req2_data_w(uc_l0_req2_data_w), .uc_l0_rsp2_eff_c(uc_l0_rsp2_eff_c), .uc_l0_rsp2_valid_q(uc_l0_rsp2_valid_q), .uc_l0_rsp_eff_c(uc_l0_rsp_eff_c), .uc_l0_rsp_valid_q(uc_l0_rsp_valid_q),
          .uc_l0_src_data_c(uc_l0_src_data_c), .uc_l0_tok_direct0_c(uc_l0_tok_direct0_c), .uc_l0_tok_direct1_c(uc_l0_tok_direct1_c), .uc_lt_dst_cluster_w(uc_lt_dst_cluster_w), .uc_lt_legal_w(uc_lt_legal_w),
          .uc_pmp_probe_pa_c(uc_pmp_probe_pa_c), .uc_rc_rd_data_w(uc_rc_rd_data_w), .uc_rc_rd_hit_w(uc_rc_rd_hit_w), .uc_tlb_probe_va(uc_tlb_probe_va), .uc_tlb_probe_valid(uc_tlb_probe_valid),
          .uc_tok_val_data_w(uc_tok_val_data_w), .uc_vrep_cand_c(uc_vrep_cand_c), .uc_vrep_done_q(uc_vrep_done_q), .uc_vrep_fb_pulse_q(uc_vrep_fb_pulse_q), .uc_vrep_wr_active_c(uc_vrep_wr_active_c),
          .uc_vrep_wr_base_c(uc_vrep_wr_base_c), .uc_vrep_wr_data_c(uc_vrep_wr_data_c), .uc_vrep_wr_elem_c(uc_vrep_wr_elem_c), .uc_vrep_wr_lmul_c(uc_vrep_wr_lmul_c), .uc_vrep_wr_sew_c(uc_vrep_wr_sew_c),
          .uc_vrep_wr_valid_c(uc_vrep_wr_valid_c)
      );
    end else begin : g_no_unconv
      mosaic_core_prod_tile_l0 #(
          .HART_ID(HART_ID), .GENERATE_UNCONV(GENERATE_UNCONV), .CORE_ZTSO_SNOOP_EN(CORE_ZTSO_SNOOP_EN), .ENABLE_TILE_L0(ENABLE_TILE_L0), .USE_ICS55_HARD_SRAM(USE_ICS55_HARD_SRAM),
          .HIER_MMU_V31_EN(HIER_MMU_V31_EN), .POD_F2_LEAN(POD_F2_LEAN), .CORE_BR_EXEC_RECOVER(CORE_BR_EXEC_RECOVER), .CORE_QMAP_OBS_N(CORE_QMAP_OBS_N), .CORE_WCB_ACT_EN(CORE_WCB_ACT_EN),
          .CORE_LINMEM_IMM_PREFOLDED(CORE_LINMEM_IMM_PREFOLDED), .CORE_BOT_CNT_W(CORE_BOT_CNT_W)
      ) u_prod_tile_l0 (
          .amo_active_c(amo_active_c), .amo_atomic_id(amo_atomic_id), .amo_atomic_valid(amo_atomic_valid), .arb_sys_redirect(arb_sys_redirect), .bot_cnt_q(bot_cnt_q),
          .br_inflight(br_inflight), .br_rec_fire_c(br_rec_fire_c), .br_rec_keep_cnt_c(br_rec_keep_cnt_c), .cache_en_i(cache_en_i), .clk(clk),
          .csr_hgatp(csr_hgatp), .csr_hptw_cfg(csr_hptw_cfg), .csr_hptw_guest_fmt(csr_hptw_guest_fmt), .csr_mret_valid(csr_mret_valid), .csr_satp(csr_satp),
          .csr_scfg_chimera(csr_scfg_chimera), .csr_slinmem_base(csr_slinmem_base), .csr_slinmem_limit(csr_slinmem_limit), .csr_sret_commit(csr_sret_commit), .csr_v(csr_v),
          .csr_v_xl(csr_v_xl), .csr_we(csr_we), .cvm_dbuf_from_bridge_w(cvm_dbuf_from_bridge_w), .cvm_dbuf_is_linmem_w(cvm_dbuf_is_linmem_w), .data_v_xl(data_v_xl),
          .dbuf_ctl(dbuf_ctl), .dbuf_mv_elim_c(dbuf_mv_elim_c), .dbuf_zero_elim_c(dbuf_zero_elim_c), .dc_cpu_rsp(dc_cpu_rsp), .dc_cpu_rsp2(dc_cpu_rsp2),
          .dc_cpu_rsp2_is_imc_c(dc_cpu_rsp2_is_imc_c), .dc_cpu_rsp2_is_pf_c(dc_cpu_rsp2_is_pf_c), .dc_cpu_rsp2_is_vec_c(dc_cpu_rsp2_is_vec_c), .dc_cpu_rsp2_is_wcb_c(dc_cpu_rsp2_is_wcb_c), .dc_cpu_rsp2_l0_stale_c(dc_cpu_rsp2_l0_stale_c),
          .dc_cpu_rsp2_line(dc_cpu_rsp2_line), .dc_cpu_rsp2_line_pa(dc_cpu_rsp2_line_pa), .dc_cpu_rsp2_line_valid(dc_cpu_rsp2_line_valid), .dc_cpu_rsp2_nb_killed_c(dc_cpu_rsp2_nb_killed_c), .dc_cpu_rsp2_valid(dc_cpu_rsp2_valid),
          .dc_cpu_rsp_is_imc_c(dc_cpu_rsp_is_imc_c), .dc_cpu_rsp_is_pf_c(dc_cpu_rsp_is_pf_c), .dc_cpu_rsp_is_vec_c(dc_cpu_rsp_is_vec_c), .dc_cpu_rsp_is_wcb_c(dc_cpu_rsp_is_wcb_c), .dc_cpu_rsp_l0_stale_c(dc_cpu_rsp_l0_stale_c),
          .dc_cpu_rsp_line(dc_cpu_rsp_line), .dc_cpu_rsp_line_pa(dc_cpu_rsp_line_pa), .dc_cpu_rsp_line_valid(dc_cpu_rsp_line_valid), .dc_cpu_rsp_nb_killed_c(dc_cpu_rsp_nb_killed_c), .dc_cpu_rsp_valid(dc_cpu_rsp_valid),
          .dc_evict_pa(dc_evict_pa), .dc_evict_valid(dc_evict_valid), .dcache_flush(dcache_flush), .dcache_inv_addr(dcache_inv_addr), .dcache_inv_valid(dcache_inv_valid),
          .desc_wr_index(desc_wr_index), .desc_wr_tag(desc_wr_tag), .desc_wr_valid(desc_wr_valid), .disp_head_age(disp_head_age), .disp_head_class(disp_head_class),
          .disp_head_fire(disp_head_fire), .disp_head_pc(disp_head_pc), .disp_head_s1_gen(disp_head_s1_gen), .disp_head_s1_tag(disp_head_s1_tag), .disp_head_s1_v(disp_head_s1_v),
          .disp_head_s2_gen(disp_head_s2_gen), .disp_head_s2_tag(disp_head_s2_tag), .disp_head_s2_v(disp_head_s2_v), .disp_head_valid(disp_head_valid), .disp_mem2_base(disp_mem2_base),
          .disp_mem2_base_pm(disp_mem2_base_pm), .disp_mem2_id(disp_mem2_id), .disp_mem3_base(disp_mem3_base), .disp_mem3_base_pm(disp_mem3_base_pm), .disp_mem3_id(disp_mem3_id),
          .disp_mem_base(disp_mem_base), .disp_mem_base_pm(disp_mem_base_pm), .disp_mem_id(disp_mem_id), .disp_qmap_ptr_pc(disp_qmap_ptr_pc), .disp_qmap_ptr_size(disp_qmap_ptr_size),
          .disp_qmap_ptr_va(disp_qmap_ptr_va), .disp_qmap_ptr_valid(disp_qmap_ptr_valid), .disp_qmap_rdy_pc(disp_qmap_rdy_pc), .disp_qmap_rdy_size(disp_qmap_rdy_size), .disp_qmap_rdy_va(disp_qmap_rdy_va),
          .disp_qmap_rdy_valid(disp_qmap_rdy_valid), .disp_rc_q_gen(disp_rc_q_gen), .disp_rc_q_slot(disp_rc_q_slot), .disp_rc_q_tag(disp_rc_q_tag), .disp_rc_q_valid(disp_rc_q_valid),
          .eff_priv_c(eff_priv_c), .ep_mem_req(ep_mem_req), .ep_mem_req_ready(ep_mem_req_ready), .ep_mem_req_valid(ep_mem_req_valid), .ext_write_addr(ext_write_addr),
          .ext_write_bytes(ext_write_bytes), .ext_write_valid(ext_write_valid), .fe_bpu_en_i(fe_bpu_en_i), .fe_fast_fetch_en_i(fe_fast_fetch_en_i), .fe_lbuf_pmp_any_en_c(fe_lbuf_pmp_any_en_c),
          .fp_state_dep_mem(fp_state_dep_mem), .h_guest_mem(h_guest_mem), .h_load_c(h_load_c), .l8_dc_rsp_line_valid_c(l8_dc_rsp_line_valid_c), .l8_dc_rsp_valid_c(l8_dc_rsp_valid_c),
          .l8_prev_req_ready_c(l8_prev_req_ready_c), .loc_fence_valid_c(loc_fence_valid_c), .loc_snoop_all_i(loc_snoop_all_i), .lq2_st_aq_block_c(lq2_st_aq_block_c), .lq_alloc2_from3_c(lq_alloc2_from3_c),
          .lq_alloc2_ready(lq_alloc2_ready), .lq_alloc2_valid(lq_alloc2_valid), .lq_alloc_from2_c(lq_alloc_from2_c), .lq_alloc_ready(lq_alloc_ready), .lq_alloc_valid(lq_alloc_valid),
          .lq_bypass_c(lq_bypass_c), .lq_flush(lq_flush), .lq_hold_pflush_c(lq_hold_pflush_c), .lq_req2(lq_req2), .lq_req2_valid(lq_req2_valid),
          .lq_req2_ztso_w(lq_req2_ztso_w), .lq_req_ztso_w(lq_req_ztso_w), .lq_st_aq_block_c(lq_st_aq_block_c), .lq_tx_pbmt_c(lq_tx_pbmt_c), .lq_tx_req(lq_tx_req),
          .lq_tx_valid(lq_tx_valid), .lq_udtlb_ld1_ok_c(lq_udtlb_ld1_ok_c), .mmu_v31_d1_comb_pmp_allow(mmu_v31_d1_comb_pmp_allow), .mmu_v31_d1_comb_pmp_known(mmu_v31_d1_comb_pmp_known), .o_wb_pub1_gen(o_wb_pub1_gen),
          .o_wb_pub1_index(o_wb_pub1_index), .o_wb_pub1_valid(o_wb_pub1_valid), .o_wb_pub1_value(o_wb_pub1_value), .o_wb_pubx_gen(o_wb_pubx_gen), .o_wb_pubx_index(o_wb_pubx_index),
          .o_wb_pubx_valid(o_wb_pubx_valid), .o_wb_pubx_value(o_wb_pubx_value), .pg16k_eff_c(pg16k_eff_c), .pmp_smepmp_active_c(pmp_smepmp_active_c), .pmp_table_active_c(pmp_table_active_c),
          .prf_wr_data(prf_wr_data), .prf_wr_en(prf_wr_en), .prf_wr_tag(prf_wr_tag), .qmap_iq_obs_bits(qmap_iq_obs_bits), .qmap_iq_obs_ctl(qmap_iq_obs_ctl),
          .qmap_iq_obs_len(qmap_iq_obs_len), .qmap_iq_obs_pc(qmap_iq_obs_pc), .qmap_iq_obs_valid(qmap_iq_obs_valid), .redirect_valid(redirect_valid), .rob_agu_linmem_q(rob_agu_linmem_q),
          .rob_flush_pulse(rob_flush_pulse), .rob_head_id(rob_head_id), .rob_head_index(rob_head_index), .rob_head_valid(rob_head_valid), .rst(rst),
          .ser_addr_c(ser_addr_c), .ser_dev_out_q(ser_dev_out_q), .ser_hold_q(ser_hold_q), .ser_hold_valid_q(ser_hold_valid_q), .ser_is_amo_c(ser_is_amo_c),
          .ser_take_c(ser_take_c), .sq_count(sq_count), .sq_drain_pa_c(sq_drain_pa_c), .sq_drain_pa_hi_v_c(sq_drain_pa_hi_v_c), .sq_drain_req(sq_drain_req),
          .sq_drain_valid(sq_drain_valid), .sq_entry_pay(sq_entry_pay), .sq_inflight(sq_inflight), .sq_inflight_cmo_q(sq_inflight_cmo_q), .sq_inflight_cross_q(sq_inflight_cross_q),
          .sq_inflight_eff_c(sq_inflight_eff_c), .sq_inflight_pa_q(sq_inflight_pa_q), .sq_inflight_size_q(sq_inflight_size_q), .st_fifo_cnt_q(st_fifo_cnt_q), .st_fifo_head_q(st_fifo_head_q),
          .st_fifo_pa(st_fifo_pa), .st_fifo_pa_hi_v_q(st_fifo_pa_hi_v_q), .st_fifo_pbmt(st_fifo_pbmt), .st_fifo_size(st_fifo_size), .st_pop_c(st_pop_c),
          .sys_exc(sys_exc), .sys_mret_q(sys_mret_q), .sys_sfence_has_va_q(sys_sfence_has_va_q), .sys_sret_q(sys_sret_q), .sys_wb_valid(sys_wb_valid),
          .tlb_hfence_gvma_valid(tlb_hfence_gvma_valid), .tlb_hfence_vvma_valid(tlb_hfence_vvma_valid), .tlb_satp_write(tlb_satp_write), .tlb_sfence_va(tlb_sfence_va), .tlb_sfence_valid(tlb_sfence_valid),
          .trap_decision(trap_decision), .uc_imc_bus_req_ready(uc_imc_bus_req_ready), .uc_imc_bus_rsp_fault(uc_imc_bus_rsp_fault), .uc_imc_bus_rsp_rdata(uc_imc_bus_rsp_rdata), .uc_imc_bus_rsp_valid(uc_imc_bus_rsp_valid),
          .uc_l0_nat_aligned2_c(uc_l0_nat_aligned2_c), .uc_l0_nat_aligned_c(uc_l0_nat_aligned_c), .uc_l0_pa2_c(uc_l0_pa2_c), .uc_l0_pa_c(uc_l0_pa_c), .uc_l0_pmp_allow(uc_l0_pmp_allow),
          .uc_l0_rsp2_consumed_c(uc_l0_rsp2_consumed_c), .uc_l0_rsp_consumed_c(uc_l0_rsp_consumed_c), .uc_l0_size2_bytes_c(uc_l0_size2_bytes_c), .uc_l0_size_bytes_c(uc_l0_size_bytes_c), .uc_pmp_allow_c(uc_pmp_allow_c),
          .uc_pmp_read_allow_c(uc_pmp_read_allow_c), .uc_tlb_probe_a_ok(uc_tlb_probe_a_ok), .uc_tlb_probe_hit(uc_tlb_probe_hit), .uc_tlb_probe_pa(uc_tlb_probe_pa), .uc_tlb_probe_pbmt(uc_tlb_probe_pbmt),
          .uc_tlb_probe_perm_ok(uc_tlb_probe_perm_ok), .unconv_bctrl_en_i(unconv_bctrl_en_i), .unconv_lt_en_i(unconv_lt_en_i), .unconv_mpp_en_i(unconv_mpp_en_i), .unconv_shadow_en_i(unconv_shadow_en_i),
          .unconv_spec_off_i(unconv_spec_off_i), .unconv_vrep_en_i(unconv_vrep_en_i), .vec_mem_req_addr(vec_mem_req_addr), .vec_mem_req_ready(vec_mem_req_ready), .vec_mem_req_valid(vec_mem_req_valid),
          .vec_mem_req_we(vec_mem_req_we), .w22_dmem_wr_inv_c(w22_dmem_wr_inv_c), .w22_dmem_wr_pa_c(w22_dmem_wr_pa_c), .wcb_dc_inflight_pa_q(wcb_dc_inflight_pa_q), .wcb_dc_inflight_q(wcb_dc_inflight_q),
          .wcb_empty_c(wcb_empty_c), .wcb_ld0_block_c(wcb_ld0_block_c), .wcb_ld1_block_c(wcb_ld1_block_c), .wcb_line_tag_flat_c(wcb_line_tag_flat_c), .wcb_line_valid_c(wcb_line_valid_c),
          .wcb_st_strict_wait_c(wcb_st_strict_wait_c), .xlate_active_c(xlate_active_c), .ztso_ep_ld0_blk_c(ztso_ep_ld0_blk_c), .ztso_mid_macro_ld0_c(ztso_mid_macro_ld0_c), .ztso_mid_macro_ld1_c(ztso_mid_macro_ld1_c),
          .ztso_track_almost_full_eff_c(ztso_track_almost_full_eff_c), .ztso_track_full_eff_c(ztso_track_full_eff_c), .l8_inflight_busy_w(l8_inflight_busy_w), .l8_inflight_fill_ok_w(l8_inflight_fill_ok_w), .l8_inflight_spec_w(l8_inflight_spec_w),
          .l8_prev_req_pa_w(l8_prev_req_pa_w), .l8_prev_req_spec_w(l8_prev_req_spec_w), .l8_prev_req_valid_w(l8_prev_req_valid_w), .o_unconv_bctrl_mode(o_unconv_bctrl_mode), .o_unconv_fusion_pkt_cnt(o_unconv_fusion_pkt_cnt),
          .o_unconv_l0_hit_cnt(o_unconv_l0_hit_cnt), .o_unconv_l0_inv_cnt(o_unconv_l0_inv_cnt), .o_unconv_lt_l_cnt(o_unconv_lt_l_cnt), .o_unconv_lt_t_cnt(o_unconv_lt_t_cnt), .o_unconv_mpp_drop_cnt(o_unconv_mpp_drop_cnt),
          .o_unconv_mpp_issued_cnt(o_unconv_mpp_issued_cnt), .o_unconv_rc_hit_cnt(o_unconv_rc_hit_cnt), .o_unconv_rc_miss_cnt(o_unconv_rc_miss_cnt), .o_unconv_shadow_pf_cnt(o_unconv_shadow_pf_cnt), .o_unconv_tok_fallback_cnt(o_unconv_tok_fallback_cnt),
          .o_unconv_tok_val_hit_cnt(o_unconv_tok_val_hit_cnt), .o_unconv_vrep_comp_cnt(o_unconv_vrep_comp_cnt), .qmap_ld_ret_gen_q(qmap_ld_ret_gen_q), .qmap_ld_ret_tag_q(qmap_ld_ret_tag_q), .qmap_ld_ret_v_q(qmap_ld_ret_v_q),
          .qmap_ld_ret_val_q(qmap_ld_ret_val_q), .uc_b2_en_c(uc_b2_en_c), .uc_fus_any_live_c(uc_fus_any_live_c), .uc_imc_bus_active_q(uc_imc_bus_active_q), .uc_imc_bus_dirty_q(uc_imc_bus_dirty_q),
          .uc_imc_bus_inflight_q(uc_imc_bus_inflight_q), .uc_imc_bus_req(uc_imc_bus_req), .uc_imc_bus_req_valid(uc_imc_bus_req_valid), .uc_l0_fast2_fire_c(uc_l0_fast2_fire_c), .uc_l0_fast_fire_c(uc_l0_fast_fire_c),
          .uc_l0_req2_data_w(uc_l0_req2_data_w), .uc_l0_rsp2_eff_c(uc_l0_rsp2_eff_c), .uc_l0_rsp2_valid_q(uc_l0_rsp2_valid_q), .uc_l0_rsp_eff_c(uc_l0_rsp_eff_c), .uc_l0_rsp_valid_q(uc_l0_rsp_valid_q),
          .uc_l0_src_data_c(uc_l0_src_data_c), .uc_l0_tok_direct0_c(uc_l0_tok_direct0_c), .uc_l0_tok_direct1_c(uc_l0_tok_direct1_c), .uc_lt_dst_cluster_w(uc_lt_dst_cluster_w), .uc_lt_legal_w(uc_lt_legal_w),
          .uc_pmp_probe_pa_c(uc_pmp_probe_pa_c), .uc_rc_rd_data_w(uc_rc_rd_data_w), .uc_rc_rd_hit_w(uc_rc_rd_hit_w), .uc_tlb_probe_va(uc_tlb_probe_va), .uc_tlb_probe_valid(uc_tlb_probe_valid),
          .uc_tok_val_data_w(uc_tok_val_data_w), .uc_vrep_cand_c(uc_vrep_cand_c), .uc_vrep_done_q(uc_vrep_done_q), .uc_vrep_fb_pulse_q(uc_vrep_fb_pulse_q), .uc_vrep_wr_active_c(uc_vrep_wr_active_c),
          .uc_vrep_wr_base_c(uc_vrep_wr_base_c), .uc_vrep_wr_data_c(uc_vrep_wr_data_c), .uc_vrep_wr_elem_c(uc_vrep_wr_elem_c), .uc_vrep_wr_lmul_c(uc_vrep_wr_lmul_c), .uc_vrep_wr_sew_c(uc_vrep_wr_sew_c),
          .uc_vrep_wr_valid_c(uc_vrep_wr_valid_c)
      );
    end
  endgenerate

  // Wave 19B / 20A (P0-POD-3 / ARCH-P1-05): Complete live in-flight drain
  // indicator covering ROB, decode queue + legacy group buffer (`grp_cnt_q`),
  // all Stage-R1 rename lanes (`r1_any_valid_c`), I-Cache CPU/IMEM MSHRs &
  // refills, LSU/SQ/LQ/committed-store FIFO, AMO/CAS, L1D CPU/writeback/snoop/flush,
  // WB arbiter pending completions + FP/MulDiv units, D-PTW/I-PTW, Ztso replay,
  // and vector LSU/MMU/engine so Tri-Mode drain never exits early.
  logic       r1_any_valid_c;
  logic [3:0] ic_cpu_out_cnt_q, imem_beat_out_cnt_q;
  logic [4:0] dc_cpu_out_cnt_q;
  logic       ic_busy_c, dc_busy_c, wb_pend_busy_c;

  always_comb begin
    r1_any_valid_c = 1'b0;
    for (int unsigned a = 0; a < CORE_ALLOC_N; a++) begin
      if (r1_valid_q[a]) r1_any_valid_c = 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      ic_cpu_out_cnt_q    <= 4'd0;
      imem_beat_out_cnt_q <= 4'd0;
      dc_cpu_out_cnt_q    <= 5'd0;
    end else begin
      ic_cpu_out_cnt_q    <= ic_cpu_out_cnt_q
                           + 4'(ic_cpu_req_valid && ic_cpu_req_ready)
                           - 4'(ic_cpu_rsp_valid && ic_cpu_rsp_ready);
      imem_beat_out_cnt_q <= imem_beat_out_cnt_q
                           + 4'(imem_req_valid && imem_req_ready)
                           - 4'(imem_rsp_valid && imem_rsp_ready);
      dc_cpu_out_cnt_q    <= dc_cpu_out_cnt_q
                           + 5'(dc_cpu_req_valid && dc_cpu_req_ready)
                           + 5'(dc_cpu_req2_valid && dc_cpu_req2_ready)
                           - 5'(dc_cpu_rsp_valid && dc_cpu_rsp_ready)
                           - 5'(dc_cpu_rsp2_valid && dc_cpu_rsp2_ready);
    end
  end

  assign ic_busy_c      = imem_req_valid || (ic_cpu_out_cnt_q != 4'd0) ||
                          (imem_beat_out_cnt_q != 4'd0) ||
                          (icache_flush && !icache_flush_done);
  assign dc_busy_c      = dc_cpu_req_valid || dc_cpu_rsp_valid ||
                          dc_cpu_req2_valid || dc_cpu_rsp2_valid ||
                          dc_mem_req_valid || dc_evict_valid ||
                          (dc_cpu_out_cnt_q != 5'd0) ||
                          (dcache_flush && !dcache_flush_done) ||
                          dcache_inv_valid;
  assign wb_pend_busy_c = (|core_wb_prod_valid);

  assign o_inflight_busy = (|rob_occupied) ||
                           (|dbuf_occupancy) ||
                           (|grp_cnt_q) ||
                           (CORE_PIPE_RENAME && r1_any_valid_c) ||
                           fe_lbuf_req_q ||
                           (|fetch_outstanding) ||
                           ic_busy_c ||
                           recovering ||
                           ztso_replay_pend_q ||
                           ep_busy ||
                           dev_ser_busy ||
                           (|sq_count) ||
                           sq_inflight ||
                           (|st_fifo_cnt_q) ||
                           (|lq_inflight_count) ||
                           (|lq_count) ||
                           amo_busy ||
                           cas_exec_busy ||
                           (mem_owner_q != MEM_OWN_NONE) ||
                           dc_busy_c ||
                           o_coh_snoop_busy ||
                           cache_fence_busy ||
                           wb_pend_busy_c ||
                           fp0_unit_busy ||
                           fp1_unit_busy ||
                           md0_unit_busy ||
                           md1_unit_busy ||
                           (CORE_WCB_ACT_EN &&
                            (wcb_busy_c || wcb_fwd0_valid_q || wcb_fwd1_valid_q)) ||
                           (CORE_L1D_NB_EN &&
                            (nb_ld_any_valid_c || vec_dc_inflight_q || l1d_pf_inflight_c ||
                             (dmem_ep_inflight_q != 7'd0) || uc_dc_imc_inflight_q)) ||
                           ptw_busy_q ||
                           dtlb_busy ||
                           itlb_busy ||
                           (fetch_xl_state_q == FX_WALK) ||
                           cfi_ss_bus_active_c ||
                           cvm_inflight_busy_c ||
                           (VEC_ENABLE && (vec_lsu_busy || vec_rst_busy || vec_valid_q || vec_xl_busy_c));
  assign o_arch_pc       = rob_head_valid[0] ? rob_head_pc[0] : fetch_pc_q;
  assign o_arch_asid     = csr_satp[59:44];
  assign o_coh_wr_valid  = coh_wr_valid_q;
  assign o_coh_wr_addr   = coh_wr_addr_q;
  assign o_coh_wr_bytes  = coh_wr_bytes_q;
  assign o_coh_wr_all    = coh_wr_all_q;

  // =========================================================================
  // Wave 22 Phase 2: Speculatively Renamed `aux6`, Chimera v2.5 Virtual-Memory
  // Fetch Pipeline, and Shared-Core 2-Way SMT Controller
  // =========================================================================

  generate
    if (ENABLE_CHIMERA_VM_FETCH && LEGACY_PVM_FE_EN && !CHIMERA_V31_FE_EN) begin : g_chimera_vm_fetch
      mosaic_core_chimera_legacy_fe #(
          .USE_ICS55_HARD_SRAM(USE_ICS55_HARD_SRAM), .OMNI_EN(OMNI_EN), .CHIMERA_NANO_EN(CHIMERA_NANO_EN), .WARM_ONLY_EN(WARM_ONLY_EN), .COLD_SHADOW_BANK_EN(COLD_SHADOW_BANK_EN),
          .L2_UOC_EN(L2_UOC_EN), .FE_PREFUS_CNT_W(FE_PREFUS_CNT_W), .CORE_PIPE_RENAME(CORE_PIPE_RENAME), .CORE_WCB_ACT_EN(CORE_WCB_ACT_EN), .FE_PFIFO_N(FE_PFIFO_N),
          .FE_PFIFO_PTR_W(FE_PFIFO_PTR_W), .FE_PFIFO_CNT_W(FE_PFIFO_CNT_W), .CORE_BOT_N(CORE_BOT_N), .CORE_BOT_W(CORE_BOT_W), .CORE_BOT_CNT_W(CORE_BOT_CNT_W)
      ) u_chimera_legacy_fe (
          .arb_sys_redirect(arb_sys_redirect), .bot_alloc_n_c(bot_alloc_n_c), .bot_cnt_q(bot_cnt_q), .bot_head_q(bot_head_q), .bot_is_branch_q(bot_is_branch_q),
          .bot_misp_q(bot_misp_q), .bot_pred_taken_q(bot_pred_taken_q), .bot_recovered_q(bot_recovered_q), .bot_res_valid_q(bot_res_valid_q), .bot_tail_q(bot_tail_q),
          .br_rec_fire_c(br_rec_fire_c), .br_rec_idx_c(br_rec_idx_c), .br_rec_keep_cnt_c(br_rec_keep_cnt_c), .br_rec_tgt_c(br_rec_tgt_c), .br_rec_younger_mask_c(br_rec_younger_mask_c),
          .c_redir_gen(c_redir_gen), .c_redir_idx(c_redir_idx), .c_redir_taken(c_redir_taken), .c_redir_valid(c_redir_valid), .cache_en_i(cache_en_i),
          .cache_fence_busy(cache_fence_busy), .chimera_cfg_data_i(chimera_cfg_data_i), .chimera_cfg_idx_i(chimera_cfg_idx_i), .chimera_cfg_op_i(chimera_cfg_op_i), .chimera_cfg_subword_i(chimera_cfg_subword_i),
          .chimera_cfg_valid_i(chimera_cfg_valid_i), .chimera_inj_bits_i(chimera_inj_bits_i), .chimera_inj_count_i(chimera_inj_count_i), .chimera_inj_ctl_i(chimera_inj_ctl_i), .chimera_inj_en_i(chimera_inj_en_i),
          .chimera_inj_len_i(chimera_inj_len_i), .chimera_inj_pc_i(chimera_inj_pc_i), .chimera_inj_valid_i(chimera_inj_valid_i), .chimera_xcmd_arg_i(chimera_xcmd_arg_i), .chimera_xcmd_op_i(chimera_xcmd_op_i),
          .chimera_xcmd_valid_i(chimera_xcmd_valid_i), .clk(clk), .coh_wr_addr_q(coh_wr_addr_q), .coh_wr_all_q(coh_wr_all_q), .coh_wr_bytes_q(coh_wr_bytes_q),
          .coh_wr_pre_retire_q(coh_wr_pre_retire_q), .coh_wr_valid_q(coh_wr_valid_q), .csr_hgatp(csr_hgatp), .csr_hgatp_prev_q(csr_hgatp_prev_q), .csr_mchimera_cfg_lock(csr_mchimera_cfg_lock),
          .csr_mhook_ctrl(csr_mhook_ctrl), .csr_mhook_mask_match(csr_mhook_mask_match), .csr_mhook_target_pc(csr_mhook_target_pc), .csr_mhook_we_pulse(csr_mhook_we_pulse), .csr_ml2uoc_base(csr_ml2uoc_base),
          .csr_ml2uoc_cfg(csr_ml2uoc_cfg), .csr_ml2uoc_mask(csr_ml2uoc_mask), .csr_pmp_or_sec_we_c(csr_pmp_or_sec_we_c), .csr_priv(csr_priv), .csr_satp(csr_satp),
          .csr_scfg_chimera(csr_scfg_chimera), .csr_slinmem_base(csr_slinmem_base), .csr_slinmem_limit(csr_slinmem_limit), .csr_ssys_intercept(csr_ssys_intercept), .csr_v(csr_v),
          .csr_v31_cfg(csr_v31_cfg), .csr_v31_cmd_data(csr_v31_cmd_data), .csr_v31_cmd_valid(csr_v31_cmd_valid), .csr_v31_data0(csr_v31_data0), .csr_v_prev_q(csr_v_prev_q),
          .csr_v_xl(csr_v_xl), .csr_vsatp(csr_vsatp), .csr_vsatp_prev_q(csr_vsatp_prev_q), .csr_we(csr_we), .cvm_ext_rat_en_c(cvm_ext_rat_en_c),
          .cvm_omni_ext_ovl_prev_q(cvm_omni_ext_ovl_prev_q), .cvm_scfg_ext_ovl_prev_q(cvm_scfg_ext_ovl_prev_q), .dbuf_bits(dbuf_bits), .dbuf_ctl(dbuf_ctl), .dbuf_hold(dbuf_hold),
          .dbuf_occupancy(dbuf_occupancy), .dbuf_purge(dbuf_purge), .dbuf_room(dbuf_room), .dc_cpu_req(dc_cpu_req), .dc_cpu_req_ready(dc_cpu_req_ready),
          .dc_cpu_req_valid(dc_cpu_req_valid), .dc_inv_busy_w(dc_inv_busy_w), .dcache_flush(dcache_flush), .dcache_flush_complete_c(dcache_flush_complete_c), .dcache_flush_done(dcache_flush_done),
          .dcache_inv_amo_c(dcache_inv_amo_c), .desc_is_store(desc_is_store), .desc_wr_index(desc_wr_index), .desc_wr_valid(desc_wr_valid), .disp_mem2_id(disp_mem2_id),
          .disp_mem2_imm_raw(disp_mem2_imm_raw), .disp_mem2_ready(disp_mem2_ready), .disp_mem2_valid(disp_mem2_valid), .disp_mem3_id(disp_mem3_id), .disp_mem3_imm_raw(disp_mem3_imm_raw),
          .disp_mem3_ready(disp_mem3_ready), .disp_mem3_valid(disp_mem3_valid), .disp_mem_id(disp_mem_id), .disp_mem_imm_raw(disp_mem_imm_raw), .disp_mem_ready(disp_mem_ready),
          .disp_mem_valid(disp_mem_valid), .dmem_ep_inflight_q(dmem_ep_inflight_q), .entropy_seed_i(entropy_seed_i), .ep_busy(ep_busy), .ext_admit_hold_i(ext_admit_hold_i),
          .ext_write_addr(ext_write_addr), .ext_write_valid(ext_write_valid), .fe_bpu_en_i(fe_bpu_en_i), .fe_pf_cnt_q(fe_pf_cnt_q), .fe_pf_enq_n_c(fe_pf_enq_n_c),
          .fe_pf_head_q(fe_pf_head_q), .fe_pf_tail_q(fe_pf_tail_q), .fe_pred_bpu_valid_w(fe_pred_bpu_valid_w), .fe_pred_btb_hit_w(fe_pred_btb_hit_w), .fe_pred_taken_w(fe_pred_taken_w),
          .fe_pred_target_w(fe_pred_target_w), .fe_rob_bot_idx_q(fe_rob_bot_idx_q), .fe_rob_is_ctrl_q(fe_rob_is_ctrl_q), .fe_sras_mem_q(fe_sras_mem_q), .fe_sras_sp_q(fe_sras_sp_q),
          .fetch_pc_q(fetch_pc_q), .fetch_redir_valid(fetch_redir_valid), .fetch_xlate_active_c(fetch_xlate_active_c), .fp_int_borrow_ctr_q(fp_int_borrow_ctr_q), .ic_cpu_req_ready(ic_cpu_req_ready),
          .ic_cpu_rsp(ic_cpu_rsp), .ic_cpu_rsp_valid(ic_cpu_rsp_valid), .ic_inv_busy_w(ic_inv_busy_w), .ic_mem_req_cpu_w(ic_mem_req_cpu_w), .ic_mem_req_valid_w(ic_mem_req_valid_w),
          .ic_mem_req_w(ic_mem_req_w), .icache_flush(icache_flush), .icache_flush_done(icache_flush_done), .imem_req_ready(imem_req_ready), .iq_in_ctl(iq_in_ctl),
          .iq_in_len(iq_in_len), .iq_in_pc(iq_in_pc), .iq_pop_count(iq_pop_count), .iq_push_count(iq_push_count), .iq_push_ready_raw(iq_push_ready_raw),
          .iq_push_valid(iq_push_valid), .itlb_xl_cause(itlb_xl_cause), .itlb_xl_fault(itlb_xl_fault), .itlb_xl_guest(itlb_xl_guest), .itlb_xl_pa(itlb_xl_pa),
          .itlb_xl_pbmt(itlb_xl_pbmt), .itlb_xl_req_ready(itlb_xl_req_ready), .itlb_xl_rsp_ready(itlb_xl_rsp_ready), .itlb_xl_rsp_valid(itlb_xl_rsp_valid), .l2uoc_mem_req_ready_i(l2uoc_mem_req_ready_i),
          .l2uoc_mem_rsp_err_i(l2uoc_mem_rsp_err_i), .l2uoc_mem_rsp_rdata_i(l2uoc_mem_rsp_rdata_i), .l2uoc_mem_rsp_valid_i(l2uoc_mem_rsp_valid_i), .loc_snoop_all_i(loc_snoop_all_i), .pg16k_pmp_eff_c(pg16k_pmp_eff_c),
          .pmp_gnt_cvm_c(pmp_gnt_cvm_c), .pmp_shared_allow_w(pmp_shared_allow_w), .pmp_shared_base_uni_w(pmp_shared_base_uni_w), .pmp_smepmp_active_c(pmp_smepmp_active_c), .pmp_store_addr0_c(pmp_store_addr0_c),
          .pmp_table_active_c(pmp_table_active_c), .ptw_st_draining_c(ptw_st_draining_c), .r1_fire_c(r1_fire_c), .r1_valid_q(r1_valid_q), .recovering(recovering),
          .redirect_pc(redirect_pc), .redirect_valid(redirect_valid), .rob_flush_pulse(rob_flush_pulse), .rob_head_index(rob_head_index), .rob_head_replay_c(rob_head_replay_c),
          .rob_head_valid(rob_head_valid), .rob_retire_ack(rob_retire_ack), .rob_slot_gen_q(rob_slot_gen_q), .rst(rst), .sq_drain_valid(sq_drain_valid),
          .sq_inflight(sq_inflight), .sq_pay0_ready(sq_pay0_ready), .sq_pay0_size(sq_pay0_size), .sq_pay1_addr(sq_pay1_addr), .st_fifo_cnt_q(st_fifo_cnt_q),
          .st_lane0_blocks_c(st_lane0_blocks_c), .st_push0_c(st_push0_c), .st_push1_c(st_push1_c), .store0_pmp_deny_c(store0_pmp_deny_c), .store0_xl_fault_c(store0_xl_fault_c),
          .sys_exc(sys_exc), .sys_fence_i_q(sys_fence_i_q), .sys_wb_valid(sys_wb_valid), .tlb_hfence_gvma_valid(tlb_hfence_gvma_valid), .tlb_hfence_vvma_valid(tlb_hfence_vvma_valid),
          .tlb_satp_write(tlb_satp_write), .tlb_sfence_valid(tlb_sfence_valid), .trap_decision(trap_decision), .uexit_hw_en_c(uexit_hw_en_c), .wcb_busy_c(wcb_busy_c),
          .wfi_halt(wfi_halt), .xlate_active_c(xlate_active_c), .ztso_en_c(ztso_en_c), .chimera_cfg_ready_o(chimera_cfg_ready_o), .chimera_cfg_reject_o(chimera_cfg_reject_o),
          .chimera_pack_hash_o(chimera_pack_hash_o), .chimera_pack_state_o(chimera_pack_state_o), .chimera_xcmd_fault_code_o(chimera_xcmd_fault_code_o), .chimera_xcmd_ok_o(chimera_xcmd_ok_o), .chimera_xcmd_ready_o(chimera_xcmd_ready_o),
          .chimera_xcmd_reject_o(chimera_xcmd_reject_o), .cvm_active_c(cvm_active_c), .cvm_active_lm_guard_w(cvm_active_lm_guard_w), .cvm_active_omni_cfg_w(cvm_active_omni_cfg_w), .cvm_bot_bpu_pc_w(cvm_bot_bpu_pc_w),
          .cvm_bot_is_cvm_w(cvm_bot_is_cvm_w), .cvm_dbuf_fp80_meta_w(cvm_dbuf_fp80_meta_w), .cvm_dbuf_from_bridge_w(cvm_dbuf_from_bridge_w), .cvm_dbuf_is_call_native_w(cvm_dbuf_is_call_native_w), .cvm_dbuf_is_linmem_w(cvm_dbuf_is_linmem_w),
          .cvm_dbuf_is_uexit_w(cvm_dbuf_is_uexit_w), .cvm_dbuf_reg_ext_w(cvm_dbuf_reg_ext_w), .cvm_dbuf_uexit_raw_w(cvm_dbuf_uexit_raw_w), .cvm_dbuf_uexit_reason_w(cvm_dbuf_uexit_reason_w), .cvm_dbuf_uv_up_w(cvm_dbuf_uv_up_w),
          .cvm_dbuf_ztso_w(cvm_dbuf_ztso_w), .cvm_dc_flush_req_w(cvm_dc_flush_req_w), .cvm_dc_inv_addr_w(cvm_dc_inv_addr_w), .cvm_dc_inv_valid_w(cvm_dc_inv_valid_w), .cvm_drain_for_hold_c(cvm_drain_for_hold_c),
          .cvm_enter_pulse_w(cvm_enter_pulse_w), .cvm_exit_pulse_w(cvm_exit_pulse_w), .cvm_feed_starve_pulse_c(cvm_feed_starve_pulse_c), .cvm_fus_no_mem_w(cvm_fus_no_mem_w), .cvm_ic_flush_req_w(cvm_ic_flush_req_w),
          .cvm_ic_inv_addr_w(cvm_ic_inv_addr_w), .cvm_ic_inv_valid_w(cvm_ic_inv_valid_w), .cvm_ic_req_addr_c(cvm_ic_req_addr_c), .cvm_ic_req_pbmt_c(cvm_ic_req_pbmt_c), .cvm_ic_req_valid_c(cvm_ic_req_valid_c),
          .cvm_im_dclean_hold_w(cvm_im_dclean_hold_w), .cvm_inflight_busy_c(cvm_inflight_busy_c), .cvm_inj_bpu_pc21_w(cvm_inj_bpu_pc21_w), .cvm_inj_has_uexit_w(cvm_inj_has_uexit_w), .cvm_inj_is_call_w(cvm_inj_is_call_w),
          .cvm_inj_is_ret_w(cvm_inj_is_ret_w), .cvm_inj_pred_taken_w(cvm_inj_pred_taken_w), .cvm_inj_pred_target_w(cvm_inj_pred_target_w), .cvm_iq_out_fp80_meta_w(cvm_iq_out_fp80_meta_w), .cvm_iq_out_is_call_native_w(cvm_iq_out_is_call_native_w),
          .cvm_iq_out_reg_ext_w(cvm_iq_out_reg_ext_w), .cvm_iq_out_uv_up_w(cvm_iq_out_uv_up_w), .cvm_itlb_cancel_c(cvm_itlb_cancel_c), .cvm_itlb_req_va_c(cvm_itlb_req_va_c), .cvm_itlb_req_valid_c(cvm_itlb_req_valid_c),
          .cvm_l2uoc_mac_err_ctr_w(cvm_l2uoc_mac_err_ctr_w), .cvm_pmp_addr_c(cvm_pmp_addr_c), .cvm_pmp_bytes_c(cvm_pmp_bytes_c), .cvm_pmp_need_c(cvm_pmp_need_c), .cvm_pred_q_is_jmp_w(cvm_pred_q_is_jmp_w),
          .cvm_pred_q_pc_w(cvm_pred_q_pc_w), .cvm_pred_q_s2_pc_w(cvm_pred_q_s2_pc_w), .cvm_pred_q_s2_valid_w(cvm_pred_q_s2_valid_w), .cvm_pred_q_valid_w(cvm_pred_q_valid_w), .cvm_smc_busy_w(cvm_smc_busy_w),
          .cvm_smc_drain_wcb_w(cvm_smc_drain_wcb_w), .cvm_smc_pre_ret_hold_w(cvm_smc_pre_ret_hold_w), .cvm_smc_replay_pend_w(cvm_smc_replay_pend_w), .cvm_smc_replay_redir_w(cvm_smc_replay_redir_w), .cvm_spec_br_taken_w(cvm_spec_br_taken_w),
          .cvm_spec_br_valid_w(cvm_spec_br_valid_w), .cvm_sras_link_w(cvm_sras_link_w), .cvm_sras_pop_w(cvm_sras_pop_w), .cvm_sras_push_w(cvm_sras_push_w), .cvm_st0_smc_hit_w(cvm_st0_smc_hit_w),
          .disp_mem2_imm(disp_mem2_imm), .disp_mem3_imm(disp_mem3_imm), .disp_mem_imm(disp_mem_imm), .eff_chimera_inj_bits_c(eff_chimera_inj_bits_c), .eff_chimera_inj_count_c(eff_chimera_inj_count_c),
          .eff_chimera_inj_ctl_c(eff_chimera_inj_ctl_c), .eff_chimera_inj_en_c(eff_chimera_inj_en_c), .eff_chimera_inj_len_c(eff_chimera_inj_len_c), .eff_chimera_inj_pc_c(eff_chimera_inj_pc_c), .eff_chimera_inj_valid_c(eff_chimera_inj_valid_c),
          .l2uoc_mem_req_addr_o(l2uoc_mem_req_addr_o), .l2uoc_mem_req_src_id_o(l2uoc_mem_req_src_id_o), .l2uoc_mem_req_valid_o(l2uoc_mem_req_valid_o), .l2uoc_mem_req_wdata_o(l2uoc_mem_req_wdata_o), .l2uoc_mem_req_we_o(l2uoc_mem_req_we_o),
          .l2uoc_mem_rsp_ready_o(l2uoc_mem_rsp_ready_o), .o_cvm_beat_ctr_o(o_cvm_beat_ctr_o), .rob_cvm_gfirst_w(rob_cvm_gfirst_w), .rob_cvm_glast_w(rob_cvm_glast_w), .rob_cvm_mid_macro_w(rob_cvm_mid_macro_w),
          .rob_head0_cvm_no_irq_w(rob_head0_cvm_no_irq_w), .rob_head0_cvm_pc_adj_w(rob_head0_cvm_pc_adj_w), .v31_br_rec_is_tb_w(v31_br_rec_is_tb_w), .v31_br_rec_ta_pc_w(v31_br_rec_ta_pc_w), .v31_csr_smt_t1_res_w(v31_csr_smt_t1_res_w),
          .v31_csr_stat_w(v31_csr_stat_w), .v31_ft_fault_htinst_w(v31_ft_fault_htinst_w), .v31_ft_fault_htval_w(v31_ft_fault_htval_w), .v31_ft_fault_pc_w(v31_ft_fault_pc_w), .v31_ft_fault_tval_v_w(v31_ft_fault_tval_v_w),
          .v31_ft_fault_tval_w(v31_ft_fault_tval_w), .v31_s0_hk_hold_native_c(v31_s0_hk_hold_native_c), .v31_s0_hk_next_pc_c(v31_s0_hk_next_pc_c), .v31_s0_hk_pc_set_c(v31_s0_hk_pc_set_c), .v31_s0_hk_trim_cnt_c(v31_s0_hk_trim_cnt_c),
          .v31_s0_hk_trim_valid_c(v31_s0_hk_trim_valid_c), .v31_s0_hook_en_w(v31_s0_hook_en_w), .v31_smt_coissue_bits_c(v31_smt_coissue_bits_c), .v31_smt_coissue_cnt_c(v31_smt_coissue_cnt_c), .v31_smt_coissue_ctl_c(v31_smt_coissue_ctl_c),
          .v31_smt_coissue_len_c(v31_smt_coissue_len_c), .v31_smt_coissue_pc_c(v31_smt_coissue_pc_c), .v31_smt_coissue_valid_c(v31_smt_coissue_valid_c), .v31_smt_head0_is_tb_w(v31_smt_head0_is_tb_w), .v31_smt_hold_native_c(v31_smt_hold_native_c),
          .v31_smt_ic_pend_c(v31_smt_ic_pend_c), .v31_smt_ic_req_addr_c(v31_smt_ic_req_addr_c), .v31_smt_ic_req_valid_c(v31_smt_ic_req_valid_c), .v31_smt_itlb_owner_w(v31_smt_itlb_owner_w), .v31_ta_arch_pc_w(v31_ta_arch_pc_w),
          .v31_unckpt_redir_tb_w(v31_unckpt_redir_tb_w)
      );
    end else if (ENABLE_CHIMERA_VM_FETCH && CHIMERA_V31_FE_EN) begin : g_chimera_v31_fe
      mosaic_core_chimera_v31_fe #(
          .RESET_PC(RESET_PC), .USE_ICS55_HARD_SRAM(USE_ICS55_HARD_SRAM), .COLD_SHADOW_BANK_EN(COLD_SHADOW_BANK_EN), .HIER_MMU_V31_EN(HIER_MMU_V31_EN), .LEGACY_PVM_FE_EN(LEGACY_PVM_FE_EN),
          .L2_UOC_EN(L2_UOC_EN), .CORE_BR_EXEC_RECOVER(CORE_BR_EXEC_RECOVER), .CORE_FUSION_2TO1(CORE_FUSION_2TO1), .FE_PREFUS_W(FE_PREFUS_W), .FE_PREFUS_CNT_W(FE_PREFUS_CNT_W),
          .CORE_BR_CKPT_W(CORE_BR_CKPT_W), .CORE_BR_CKPT_N(CORE_BR_CKPT_N), .CORE_PIPE_RENAME(CORE_PIPE_RENAME), .FE_PFIFO_N(FE_PFIFO_N), .FE_PFIFO_CNT_W(FE_PFIFO_CNT_W),
          .CORE_BOT_N(CORE_BOT_N), .CORE_BOT_W(CORE_BOT_W)
      ) u_chimera_v31_fe (
          .arb_sys_redirect(arb_sys_redirect), .bot_alloc_take_c(bot_alloc_take_c), .bot_res_taken_q(bot_res_taken_q), .bot_target_q(bot_target_q), .br_ckpt_id_flat_c(br_ckpt_id_flat_c),
          .br_ckpt_take_c(br_ckpt_take_c), .br_rec_fire_c(br_rec_fire_c), .br_rec_id_c(br_rec_id_c), .br_rec_idx_c(br_rec_idx_c), .br_rec_tgt_c(br_rec_tgt_c),
          .br_rec_younger_mask_c(br_rec_younger_mask_c), .chimera_cfg_data_i(chimera_cfg_data_i), .chimera_cfg_idx_i(chimera_cfg_idx_i), .chimera_cfg_op_i(chimera_cfg_op_i), .chimera_cfg_subword_i(chimera_cfg_subword_i),
          .chimera_cfg_valid_i(chimera_cfg_valid_i), .chimera_inj_bits_i(chimera_inj_bits_i), .chimera_inj_count_i(chimera_inj_count_i), .chimera_inj_ctl_i(chimera_inj_ctl_i), .chimera_inj_en_i(chimera_inj_en_i),
          .chimera_inj_len_i(chimera_inj_len_i), .chimera_inj_pc_i(chimera_inj_pc_i), .chimera_inj_valid_i(chimera_inj_valid_i), .chimera_xcmd_arg_i(chimera_xcmd_arg_i), .chimera_xcmd_op_i(chimera_xcmd_op_i),
          .chimera_xcmd_valid_i(chimera_xcmd_valid_i), .clk(clk), .coh_wr_pre_retire_q(coh_wr_pre_retire_q), .csr_hgatp(csr_hgatp), .csr_hgatp_prev_q(csr_hgatp_prev_q),
          .csr_mhook_ctrl(csr_mhook_ctrl), .csr_mhook_mask_match(csr_mhook_mask_match), .csr_mhook_target_pc(csr_mhook_target_pc), .csr_mhook_we_pulse(csr_mhook_we_pulse), .csr_pmp_or_sec_we_c(csr_pmp_or_sec_we_c),
          .csr_priv(csr_priv), .csr_satp(csr_satp), .csr_scfg_chimera(csr_scfg_chimera), .csr_slinmem_limit(csr_slinmem_limit), .csr_ssys_intercept(csr_ssys_intercept),
          .csr_v(csr_v), .csr_v31_cfg(csr_v31_cfg), .csr_v31_cmd_data(csr_v31_cmd_data), .csr_v31_cmd_valid(csr_v31_cmd_valid), .csr_v31_data0(csr_v31_data0),
          .csr_v_prev_q(csr_v_prev_q), .csr_v_xl(csr_v_xl), .csr_vsatp(csr_vsatp), .csr_vsatp_prev_q(csr_vsatp_prev_q), .cvm_ext_rat_en_c(cvm_ext_rat_en_c),
          .dbuf_bits(dbuf_bits), .dbuf_ctl(dbuf_ctl), .dbuf_hold(dbuf_hold), .dbuf_len(dbuf_len), .dbuf_occupancy(dbuf_occupancy),
          .dbuf_pc(dbuf_pc), .dbuf_purge(dbuf_purge), .dc_inv_busy_w(dc_inv_busy_w), .desc_wr_index(desc_wr_index), .desc_wr_valid(desc_wr_valid),
          .disp_mem2_imm_raw(disp_mem2_imm_raw), .disp_mem3_imm_raw(disp_mem3_imm_raw), .disp_mem_imm_raw(disp_mem_imm_raw), .ext_admit_hold_i(ext_admit_hold_i), .ext_write_addr(ext_write_addr),
          .ext_write_valid(ext_write_valid), .fe_any_redir_c(fe_any_redir_c), .fe_bpu_en_i(fe_bpu_en_i), .fe_fast_fetch_en_i(fe_fast_fetch_en_i), .fe_head_unrec_misp_c(fe_head_unrec_misp_c),
          .fe_lbuf_ic_req_valid_c(fe_lbuf_ic_req_valid_c), .fe_lbuf_req_q(fe_lbuf_req_q), .fe_pf_cnt_q(fe_pf_cnt_q), .fe_pf_rd_taken_c(fe_pf_rd_taken_c), .fe_pf_rd_target_c(fe_pf_rd_target_c),
          .fe_pkt_bits_c(fe_pkt_bits_c), .fe_pkt_fault_c(fe_pkt_fault_c), .fe_pkt_len_c(fe_pkt_len_c), .fe_pkt_pc_c(fe_pkt_pc_c), .fe_pkt_pmp_c(fe_pkt_pmp_c),
          .fe_pkt_push_count_c(fe_pkt_push_count_c), .fe_pkt_push_fire_c(fe_pkt_push_fire_c), .fe_pkt_push_valid_c(fe_pkt_push_valid_c), .fe_rob_bot_idx_q(fe_rob_bot_idx_q), .fe_rob_is_ctrl_q(fe_rob_is_ctrl_q),
          .fe_ta_redir_pc_c(fe_ta_redir_pc_c), .fetch_pc_q(fetch_pc_q), .fetch_redir_valid(fetch_redir_valid), .fetch_xl_go_c(fetch_xl_go_c), .fetch_xl_state_q(fetch_xl_state_q),
          .fetch_xlate_active_c(fetch_xlate_active_c), .fp_int_borrow_ctr_q(fp_int_borrow_ctr_q), .fus_iq_push_count(fus_iq_push_count), .ic_cpu_req_ready(ic_cpu_req_ready), .ic_cpu_rsp(ic_cpu_rsp),
          .ic_cpu_rsp_line(ic_cpu_rsp_line), .ic_cpu_rsp_line_way_w(ic_cpu_rsp_line_way_w), .ic_cpu_rsp_valid(ic_cpu_rsp_valid), .ic_inv_busy_w(ic_inv_busy_w), .ic_inv_hit_line_idx_w(ic_inv_hit_line_idx_w),
          .ic_inv_hit_valid_w(ic_inv_hit_valid_w), .ic_mem_req_cpu_w(ic_mem_req_cpu_w), .ic_mem_req_valid_w(ic_mem_req_valid_w), .ic_mem_req_w(ic_mem_req_w), .ic_refill_beat_data_w(ic_refill_beat_data_w),
          .ic_refill_beat_idx_w(ic_refill_beat_idx_w), .ic_refill_beat_valid_w(ic_refill_beat_valid_w), .ic_refill_line_idx_w(ic_refill_line_idx_w), .icache_flush(icache_flush), .iq_pop_count(iq_pop_count),
          .iq_push_count(iq_push_count), .iq_push_ready_raw(iq_push_ready_raw), .iq_push_valid(iq_push_valid), .itlb_unused_tval(itlb_unused_tval), .itlb_xl_cause(itlb_xl_cause),
          .itlb_xl_fault(itlb_xl_fault), .itlb_xl_guest(itlb_xl_guest), .itlb_xl_htinst(itlb_xl_htinst), .itlb_xl_htval(itlb_xl_htval), .itlb_xl_pa(itlb_xl_pa),
          .itlb_xl_pbmt(itlb_xl_pbmt), .itlb_xl_req_ready(itlb_xl_req_ready), .itlb_xl_rsp_ready(itlb_xl_rsp_ready), .itlb_xl_rsp_valid(itlb_xl_rsp_valid), .loc_snoop_all_i(loc_snoop_all_i),
          .pmp_gnt_cvm_c(pmp_gnt_cvm_c), .pmp_shared_allow_w(pmp_shared_allow_w), .pmp_shared_base_uni_w(pmp_shared_base_uni_w), .pmp_smepmp_active_c(pmp_smepmp_active_c), .pmp_table_active_c(pmp_table_active_c),
          .r1_fire_c(r1_fire_c), .redirect_pc(redirect_pc), .redirect_valid(redirect_valid), .rob_br_pc_c(rob_br_pc_c), .rob_flush_pulse(rob_flush_pulse),
          .rob_head_index(rob_head_index), .rob_head_pc(rob_head_pc), .rob_head_replay_c(rob_head_replay_c), .rob_head_valid(rob_head_valid), .rob_retire_ack(rob_retire_ack),
          .rst(rst), .sys_exc(sys_exc), .sys_fence_i_q(sys_fence_i_q), .sys_redir_req_valid(sys_redir_req_valid), .sys_wb_valid(sys_wb_valid),
          .tlb_hfence_gvma_valid(tlb_hfence_gvma_valid), .tlb_hfence_vvma_valid(tlb_hfence_vvma_valid), .tlb_satp_write(tlb_satp_write), .tlb_sfence_valid(tlb_sfence_valid), .trap_decision(trap_decision),
          .trap_is_irq(trap_is_irq), .uexit_hw_en_c(uexit_hw_en_c), .v31_smt_tb_fault_contain_c(v31_smt_tb_fault_contain_c), .w22_dmem_wr_inv_c(w22_dmem_wr_inv_c), .w22_dmem_wr_pa_c(w22_dmem_wr_pa_c),
          .ztso_en_c(ztso_en_c), .chimera_cfg_ready_o(chimera_cfg_ready_o), .chimera_cfg_reject_o(chimera_cfg_reject_o), .chimera_pack_hash_o(chimera_pack_hash_o), .chimera_pack_state_o(chimera_pack_state_o),
          .chimera_xcmd_fault_code_o(chimera_xcmd_fault_code_o), .chimera_xcmd_ok_o(chimera_xcmd_ok_o), .chimera_xcmd_ready_o(chimera_xcmd_ready_o), .chimera_xcmd_reject_o(chimera_xcmd_reject_o), .cvm_active_c(cvm_active_c),
          .cvm_active_lm_guard_w(cvm_active_lm_guard_w), .cvm_active_omni_cfg_w(cvm_active_omni_cfg_w), .cvm_bot_bpu_pc_w(cvm_bot_bpu_pc_w), .cvm_bot_is_cvm_w(cvm_bot_is_cvm_w), .cvm_dbuf_fp80_meta_w(cvm_dbuf_fp80_meta_w),
          .cvm_dbuf_from_bridge_w(cvm_dbuf_from_bridge_w), .cvm_dbuf_is_call_native_w(cvm_dbuf_is_call_native_w), .cvm_dbuf_is_linmem_w(cvm_dbuf_is_linmem_w), .cvm_dbuf_is_uexit_w(cvm_dbuf_is_uexit_w), .cvm_dbuf_reg_ext_w(cvm_dbuf_reg_ext_w),
          .cvm_dbuf_uexit_raw_w(cvm_dbuf_uexit_raw_w), .cvm_dbuf_uexit_reason_w(cvm_dbuf_uexit_reason_w), .cvm_dbuf_uv_up_w(cvm_dbuf_uv_up_w), .cvm_dbuf_ztso_w(cvm_dbuf_ztso_w), .cvm_dc_flush_req_w(cvm_dc_flush_req_w),
          .cvm_dc_inv_addr_w(cvm_dc_inv_addr_w), .cvm_dc_inv_valid_w(cvm_dc_inv_valid_w), .cvm_drain_for_hold_c(cvm_drain_for_hold_c), .cvm_enter_pulse_w(cvm_enter_pulse_w), .cvm_exit_pulse_w(cvm_exit_pulse_w),
          .cvm_feed_starve_pulse_c(cvm_feed_starve_pulse_c), .cvm_fus_no_mem_w(cvm_fus_no_mem_w), .cvm_ic_flush_req_w(cvm_ic_flush_req_w), .cvm_ic_inv_addr_w(cvm_ic_inv_addr_w), .cvm_ic_inv_valid_w(cvm_ic_inv_valid_w),
          .cvm_ic_req_addr_c(cvm_ic_req_addr_c), .cvm_ic_req_pbmt_c(cvm_ic_req_pbmt_c), .cvm_ic_req_valid_c(cvm_ic_req_valid_c), .cvm_im_dclean_hold_w(cvm_im_dclean_hold_w), .cvm_inflight_busy_c(cvm_inflight_busy_c),
          .cvm_inj_bpu_pc21_w(cvm_inj_bpu_pc21_w), .cvm_inj_has_uexit_w(cvm_inj_has_uexit_w), .cvm_inj_is_call_w(cvm_inj_is_call_w), .cvm_inj_is_ret_w(cvm_inj_is_ret_w), .cvm_inj_pred_taken_w(cvm_inj_pred_taken_w),
          .cvm_inj_pred_target_w(cvm_inj_pred_target_w), .cvm_iq_out_fp80_meta_w(cvm_iq_out_fp80_meta_w), .cvm_iq_out_is_call_native_w(cvm_iq_out_is_call_native_w), .cvm_iq_out_reg_ext_w(cvm_iq_out_reg_ext_w), .cvm_iq_out_uv_up_w(cvm_iq_out_uv_up_w),
          .cvm_itlb_cancel_c(cvm_itlb_cancel_c), .cvm_itlb_req_va_c(cvm_itlb_req_va_c), .cvm_itlb_req_valid_c(cvm_itlb_req_valid_c), .cvm_l2uoc_mac_err_ctr_w(cvm_l2uoc_mac_err_ctr_w), .cvm_pmp_addr_c(cvm_pmp_addr_c),
          .cvm_pmp_bytes_c(cvm_pmp_bytes_c), .cvm_pmp_need_c(cvm_pmp_need_c), .cvm_pred_q_is_jmp_w(cvm_pred_q_is_jmp_w), .cvm_pred_q_pc_w(cvm_pred_q_pc_w), .cvm_pred_q_s2_pc_w(cvm_pred_q_s2_pc_w),
          .cvm_pred_q_s2_valid_w(cvm_pred_q_s2_valid_w), .cvm_pred_q_valid_w(cvm_pred_q_valid_w), .cvm_smc_busy_w(cvm_smc_busy_w), .cvm_smc_drain_wcb_w(cvm_smc_drain_wcb_w), .cvm_smc_pre_ret_hold_w(cvm_smc_pre_ret_hold_w),
          .cvm_smc_replay_pend_w(cvm_smc_replay_pend_w), .cvm_smc_replay_redir_w(cvm_smc_replay_redir_w), .cvm_spec_br_taken_w(cvm_spec_br_taken_w), .cvm_spec_br_valid_w(cvm_spec_br_valid_w), .cvm_sras_link_w(cvm_sras_link_w),
          .cvm_sras_pop_w(cvm_sras_pop_w), .cvm_sras_push_w(cvm_sras_push_w), .cvm_st0_smc_hit_w(cvm_st0_smc_hit_w), .disp_mem2_imm(disp_mem2_imm), .disp_mem3_imm(disp_mem3_imm),
          .disp_mem_imm(disp_mem_imm), .eff_chimera_inj_bits_c(eff_chimera_inj_bits_c), .eff_chimera_inj_count_c(eff_chimera_inj_count_c), .eff_chimera_inj_ctl_c(eff_chimera_inj_ctl_c), .eff_chimera_inj_en_c(eff_chimera_inj_en_c),
          .eff_chimera_inj_len_c(eff_chimera_inj_len_c), .eff_chimera_inj_pc_c(eff_chimera_inj_pc_c), .eff_chimera_inj_valid_c(eff_chimera_inj_valid_c), .l2uoc_mem_req_addr_o(l2uoc_mem_req_addr_o), .l2uoc_mem_req_src_id_o(l2uoc_mem_req_src_id_o),
          .l2uoc_mem_req_valid_o(l2uoc_mem_req_valid_o), .l2uoc_mem_req_wdata_o(l2uoc_mem_req_wdata_o), .l2uoc_mem_req_we_o(l2uoc_mem_req_we_o), .l2uoc_mem_rsp_ready_o(l2uoc_mem_rsp_ready_o), .o_cvm_beat_ctr_o(o_cvm_beat_ctr_o),
          .rob_cvm_gfirst_w(rob_cvm_gfirst_w), .rob_cvm_glast_w(rob_cvm_glast_w), .rob_cvm_mid_macro_w(rob_cvm_mid_macro_w), .rob_head0_cvm_no_irq_w(rob_head0_cvm_no_irq_w), .rob_head0_cvm_pc_adj_w(rob_head0_cvm_pc_adj_w),
          .v31_br_rec_is_tb_w(v31_br_rec_is_tb_w), .v31_br_rec_ta_pc_w(v31_br_rec_ta_pc_w), .v31_csr_smt_t1_res_w(v31_csr_smt_t1_res_w), .v31_csr_stat_w(v31_csr_stat_w), .v31_ft_fault_htinst_w(v31_ft_fault_htinst_w),
          .v31_ft_fault_htval_w(v31_ft_fault_htval_w), .v31_ft_fault_pc_w(v31_ft_fault_pc_w), .v31_ft_fault_tval_v_w(v31_ft_fault_tval_v_w), .v31_ft_fault_tval_w(v31_ft_fault_tval_w), .v31_s0_hk_hold_native_c(v31_s0_hk_hold_native_c),
          .v31_s0_hk_next_pc_c(v31_s0_hk_next_pc_c), .v31_s0_hk_pc_set_c(v31_s0_hk_pc_set_c), .v31_s0_hk_trim_cnt_c(v31_s0_hk_trim_cnt_c), .v31_s0_hk_trim_valid_c(v31_s0_hk_trim_valid_c), .v31_s0_hook_en_w(v31_s0_hook_en_w),
          .v31_smt_coissue_bits_c(v31_smt_coissue_bits_c), .v31_smt_coissue_cnt_c(v31_smt_coissue_cnt_c), .v31_smt_coissue_ctl_c(v31_smt_coissue_ctl_c), .v31_smt_coissue_len_c(v31_smt_coissue_len_c), .v31_smt_coissue_pc_c(v31_smt_coissue_pc_c),
          .v31_smt_coissue_valid_c(v31_smt_coissue_valid_c), .v31_smt_head0_is_tb_w(v31_smt_head0_is_tb_w), .v31_smt_hold_native_c(v31_smt_hold_native_c), .v31_smt_ic_pend_c(v31_smt_ic_pend_c), .v31_smt_ic_req_addr_c(v31_smt_ic_req_addr_c),
          .v31_smt_ic_req_valid_c(v31_smt_ic_req_valid_c), .v31_smt_itlb_owner_w(v31_smt_itlb_owner_w), .v31_ta_arch_pc_w(v31_ta_arch_pc_w), .v31_unckpt_redir_tb_w(v31_unckpt_redir_tb_w)
      );
    end else begin : g_no_chimera_vm_fetch
      assign disp_mem_imm              = disp_mem_imm_raw;
      assign disp_mem2_imm             = disp_mem2_imm_raw;
      assign disp_mem3_imm             = disp_mem3_imm_raw;
      assign cvm_active_c              = 1'b0;
      assign cvm_inflight_busy_c       = 1'b0;
      assign cvm_drain_for_hold_c      = 1'b0;
      assign cvm_feed_starve_pulse_c   = 1'b0;
      assign chimera_cfg_ready_o       = 1'b0;
      assign chimera_cfg_reject_o      = 1'b0;
      assign chimera_xcmd_ready_o      = 1'b0;
      assign chimera_xcmd_ok_o         = 1'b0;
      assign chimera_xcmd_reject_o     = 1'b0;
      assign chimera_xcmd_fault_code_o = 8'd0;
      assign chimera_pack_state_o      = 3'd0;
      assign chimera_pack_hash_o       = 32'd0;
      assign cvm_inj_pred_taken_w      = {CORE_DECODE_W{1'b0}};
      assign cvm_inj_pred_target_w     = {(CORE_DECODE_W*CORE_XLEN){1'b0}};
      assign cvm_enter_pulse_w         = 1'b0;
      assign cvm_exit_pulse_w          = 1'b0;
      assign cvm_fus_no_mem_w          = 1'b0;
      assign rob_head0_cvm_no_irq_w    = 1'b0;
      assign rob_head0_cvm_pc_adj_w    = 8'd0;
      assign rob_cvm_mid_macro_w       = {CORE_ROB_N{1'b0}};
      assign rob_cvm_gfirst_w          = {CORE_ROB_N{1'b1}};
      assign rob_cvm_glast_w           = {CORE_ROB_N{1'b1}};
      assign cvm_dbuf_is_linmem_w      = {CORE_ALLOC_N{1'b0}};
      assign cvm_dbuf_from_bridge_w    = {CORE_ALLOC_N{chimera_inj_en_i}};
      assign cvm_active_lm_guard_w     = 1'b0;
      assign cvm_dbuf_ztso_w           = {CORE_ALLOC_N{1'b0}};
      assign cvm_iq_out_is_call_native_w = {CORE_ALLOC_N{1'b0}};
      assign cvm_dbuf_is_call_native_w = {CORE_ALLOC_N{1'b0}};
      assign cvm_active_omni_cfg_w     = 32'd0;
      assign cvm_inj_has_uexit_w       = 1'b0;
      assign cvm_dbuf_is_uexit_w       = {CORE_ALLOC_N{1'b0}};
      for (genvar a = 0; a < CORE_ALLOC_N; a++) begin : g_no_cvm_v40_side
        assign cvm_iq_out_reg_ext_w[a]    = 4'd0;
        assign cvm_dbuf_reg_ext_w[a]      = 4'd0;
        assign cvm_iq_out_uv_up_w[a]      = 2'd0;
        assign cvm_dbuf_uv_up_w[a]        = 2'd0;
        assign cvm_iq_out_fp80_meta_w[a]  = 8'd0;
        assign cvm_dbuf_fp80_meta_w[a]    = 8'd0;
        assign cvm_dbuf_uexit_reason_w[a] = 8'd0;
        assign cvm_dbuf_uexit_raw_w[a]    = 32'd0;
      end
      assign cvm_pred_q_valid_w        = 1'b0;
      assign cvm_pred_q_pc_w           = {CORE_XLEN{1'b0}};
      assign cvm_pred_q_is_jmp_w       = 1'b0;
      assign cvm_pred_q_s2_valid_w     = 1'b0;
      assign cvm_pred_q_s2_pc_w        = {CORE_XLEN{1'b0}};
      assign cvm_spec_br_valid_w       = 1'b0;
      assign cvm_spec_br_taken_w       = 1'b0;
      assign cvm_sras_push_w           = 1'b0;
      assign cvm_sras_pop_w            = 1'b0;
      assign cvm_sras_link_w           = {CORE_XLEN{1'b0}};
      assign cvm_inj_is_call_w         = {CORE_DECODE_W{1'b0}};
      assign cvm_inj_is_ret_w          = {CORE_DECODE_W{1'b0}};
      assign cvm_inj_bpu_pc21_w        = 2'd0;
      assign cvm_bot_is_cvm_w          = {CORE_BOT_N{1'b0}};
      for (genvar cbi = 0; cbi < CORE_BOT_N; cbi++) begin : g_no_cvm_bot_bpu_pc_out
        assign cvm_bot_bpu_pc_w[cbi] = {CORE_XLEN{1'b0}};
      end
      assign eff_chimera_inj_en_c      = chimera_inj_en_i;
      assign eff_chimera_inj_valid_c   = chimera_inj_valid_i;
      assign eff_chimera_inj_count_c   = chimera_inj_count_i;
      assign eff_chimera_inj_pc_c      = chimera_inj_pc_i;
      assign eff_chimera_inj_ctl_c     = chimera_inj_ctl_i;
      assign eff_chimera_inj_len_c     = chimera_inj_len_i;
      assign eff_chimera_inj_bits_c    = chimera_inj_bits_i;
      assign cvm_ic_req_valid_c        = 1'b0;
      assign cvm_ic_req_addr_c         = 64'd0;
      assign cvm_ic_req_pbmt_c         = 2'd0;
      assign cvm_pmp_need_c            = 1'b0;
      assign cvm_pmp_addr_c            = 64'd0;
      assign cvm_pmp_bytes_c           = 4'd8;
      assign cvm_itlb_req_valid_c      = 1'b0;
      assign cvm_itlb_req_va_c         = 64'd0;
      assign cvm_itlb_cancel_c         = 1'b0;
      assign cvm_dc_inv_valid_w        = 1'b0;
      assign cvm_dc_inv_addr_w         = 64'd0;
      assign cvm_dc_flush_req_w        = 1'b0;
      assign cvm_ic_inv_valid_w        = 1'b0;
      assign cvm_ic_inv_addr_w         = 64'd0;
      assign cvm_ic_flush_req_w        = 1'b0;
      assign cvm_im_dclean_hold_w      = 1'b0;
      assign cvm_smc_busy_w            = 1'b0;
      assign cvm_smc_drain_wcb_w       = 1'b0;
      assign cvm_smc_replay_pend_w     = 1'b0;
      assign cvm_l2uoc_mac_err_ctr_w   = 32'd0;
      assign l2uoc_mem_req_valid_o     = 1'b0;
      assign l2uoc_mem_req_we_o        = 1'b0;
      assign l2uoc_mem_req_addr_o      = 64'd0;
      assign l2uoc_mem_req_wdata_o     = 512'd0;
      assign l2uoc_mem_req_src_id_o    = 4'd0;
      assign l2uoc_mem_rsp_ready_o     = 1'b1;
      assign cvm_smc_replay_redir_w    = 1'b0;
      assign cvm_smc_pre_ret_hold_w    = 1'b0;
      assign cvm_st0_smc_hit_w         = 1'b0;
      assign o_cvm_beat_ctr_o          = 32'd0;
      assign v31_csr_stat_w            = 64'd0;
      assign v31_csr_smt_t1_res_w      = {32'd0, fp_int_borrow_ctr_q};
      assign v31_s0_hook_en_w          = 1'b0;
      assign v31_s0_hk_trim_valid_c    = 1'b0;
      assign v31_s0_hk_trim_cnt_c      = {FE_PREFUS_CNT_W{1'b0}};
      assign v31_s0_hk_hold_native_c   = 1'b0;
      assign v31_s0_hk_pc_set_c        = 1'b0;
      assign v31_s0_hk_next_pc_c       = {CORE_XLEN{1'b0}};
      assign v31_ft_fault_tval_v_w     = 1'b0;
      assign v31_ft_fault_pc_w         = 64'd0;
      assign v31_ft_fault_tval_w       = 64'd0;
      assign v31_ft_fault_htval_w      = 64'd0;
      assign v31_ft_fault_htinst_w     = 64'd0;
      assign v31_smt_itlb_owner_w      = 1'b0;
      assign v31_smt_head0_is_tb_w     = 1'b0;
      assign v31_br_rec_is_tb_w        = 1'b0;
      assign v31_br_rec_ta_pc_w        = {CORE_XLEN{1'b0}};
      assign v31_unckpt_redir_tb_w     = 1'b0;
      assign v31_ta_arch_pc_w          = {CORE_XLEN{1'b0}};
      assign v31_smt_ic_req_valid_c    = 1'b0;
      assign v31_smt_ic_req_addr_c     = 64'd0;
      assign v31_smt_ic_pend_c         = 1'b0;
      assign v31_smt_hold_native_c     = 1'b0;
      assign v31_smt_coissue_valid_c   = 1'b0;
      assign v31_smt_coissue_cnt_c     = {CORE_GRP_CNT_W{1'b0}};
      for (genvar sj = 0; sj < CORE_DECODE_W; sj++) begin : g_nocvm_no_smt_co
        assign v31_smt_coissue_pc_c[sj]   = {CORE_XLEN{1'b0}};
        assign v31_smt_coissue_ctl_c[sj]  = '0;
        assign v31_smt_coissue_len_c[sj]  = 3'd4;
        assign v31_smt_coissue_bits_c[sj] = 32'd0;
      end
      /* verilator lint_off UNUSEDPARAM */
      /* verilator lint_off UNUSEDSIGNAL */
      logic _unused_cvm_cfg;
      assign _unused_cvm_cfg = &{1'b0, COLD_SHADOW_BANK_EN, CHIMERA_V31_FE_EN, LEGACY_PVM_FE_EN, L2_UOC_EN,
                                 dc_inv_busy_w, ic_inv_busy_w, coh_wr_pre_retire_q,
                                 ic_mem_req_valid_w, ic_mem_req_cpu_w, ic_mem_req_w,
                                 chimera_cfg_valid_i, chimera_cfg_op_i, chimera_cfg_idx_i,
                                 chimera_cfg_subword_i, chimera_cfg_data_i,
                                 chimera_xcmd_valid_i, chimera_xcmd_op_i, chimera_xcmd_arg_i};
      /* verilator lint_on UNUSEDSIGNAL */
      /* verilator lint_on UNUSEDPARAM */
    end
  endgenerate

  generate
    if (CORE_NUM_THREADS > 1) begin : g_smt_ctrl
      localparam int unsigned CORE_SMT_IQ_D  = mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES;
      localparam int unsigned CORE_SMT_IQ_CW = $clog2(CORE_SMT_IQ_D + 1);
      mosaic_smt_shared_ctrl #(
          .NUM_THREADS (CORE_NUM_THREADS),
          .OCC_W       (CORE_OCC_W),
          .STARVE_MAX  (4),
          .BPU_IDX_W   (10),
          .ROB_INDEX_W (CORE_IDX_W),
          .CKPT_ID_W   (CORE_BR_CKPT_W),
          .IQ_CNT_W    (CORE_SMT_IQ_CW),
          .IQ_DEPTH    (CORE_SMT_IQ_D)
      ) u_smt_ctrl (
          .clk_i             (clk),
          .rst_n_i           (!rst),
          .t0_req_i          (want_imem_req),
          .t1_req_i          (1'b0),
          .t0_rob_occ_i      (rob_occupied),
          .t1_rob_occ_i      ({CORE_OCC_W{1'b0}}),
          .t0_iq_occ_i       (c_count[0][CORE_OCC_W-1:0]),
          .t1_iq_occ_i       ({CORE_OCC_W{1'b0}}),
          .fetch_advance_i   (1'b1),
          .bpu_pc_idx_i      (fetch_pc_q[11:2]),
          .global_flush_i    (rob_flush_pulse),
          .t0_trap_flush_i   (trap_decision),
          .t1_trap_flush_i   (1'b0),
          .t0_br_misp_i      (br_rec_fire_c),
          .t1_br_misp_i      (1'b0),
          .t0_misp_rob_idx_i (br_rec_idx_c),
          .t1_misp_rob_idx_i ({CORE_IDX_W{1'b0}}),
          .t0_misp_ckpt_id_i (br_rec_id_c),
          .t1_misp_ckpt_id_i ({CORE_BR_CKPT_W{1'b0}}),
          .t0_rob_head_i     (rob_head_index[0]),
          .t1_rob_head_i     ({CORE_IDX_W{1'b0}}),
          .fetch_valid_o     (),
          .fetch_tid_o       (),
          .fe_prio_en_o      (),
          .fe_prio_tid_o     (),
          .fe_rt_override_o  (),
          .rt_borrow_active_o(),
          .starve_override_o (),
          .t0_icount_o       (),
          .t1_icount_o       (),
          .t0_starve_cnt_o   (),
          .t1_starve_cnt_o   (),
          .bpu_idx_xor_o     (),
          .bpu_t0_idx_xor_o  (),
          .bpu_t1_idx_xor_o  (),
          .fe_flush_tid_vec_o(),
          .pend_squash_valid_o(),
          .ren_flush_restore_o(),
          .ren_br_rec_valid_o(),
          .ren_br_rec_id_o   (),
          .ren_recover_tid_o (),
          .ren_recover_all_o (),
          .ren_pflush_tid_o  (),
          .rob_flush_o       (),
          .rob_flush_tid_o   (),
          .rob_flush_all_o   (),
          .rob_pflush_valid_o(),
          .rob_pflush_tid_o  (),
          .rob_pflush_rob_idx_o(),
          .iq_flush_o        (),
          .iq_flush_tid_en_o (),
          .iq_flush_tid_o    (),
          .iq_pflush_valid_o (),
          .iq_pflush_tid_en_o(),
          .iq_pflush_tid_o   (),
          .iq_pflush_rob_idx_o(),
          .iq_pflush_rob_head_o(),
          .iq_prio_en_o      (),
          .iq_prio_tid_o     (),
          .iq_max_occ_o      (),
          .sq_flush_o        (),
          .sq_flush_tid_en_o (),
          .sq_flush_tid_o    (),
          .sq_pflush_valid_o (),
          .sq_pflush_tid_en_o(),
          .sq_pflush_tid_o   (),
          .sq_pflush_rob_idx_o(),
          .sq_pflush_rob_head_o()
      );
    end
  endgenerate

  /* verilator lint_on PINCONNECTEMPTY */

endmodule : mosaic_core

`default_nettype wire
