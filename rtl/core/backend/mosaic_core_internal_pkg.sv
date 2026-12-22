// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_internal_pkg -- Shared internal core geometry constants,
// packed frontend predecode structs, and pure combinational helpers for
// `mosaic_core` and its modularized Wave C submodules.
//
// Purely structural extraction of `mosaic_core.sv` constants and pure helper
// functions (zero architectural or timing-cycle changes).
// ============================================================================

`ifndef MOSAIC_CORE_INTERNAL_PKG_SV_
`define MOSAIC_CORE_INTERNAL_PKG_SV_

`ifndef MOSAIC_CORE_HAS_POD_DONOR
`define MOSAIC_CORE_HAS_POD_DONOR 1
`endif

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"
`include "mosaic_csr_pkg.svh"

package mosaic_core_internal_pkg;
  /* verilator lint_off UNUSEDPARAM */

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
localparam bit          CORE_MCU_OPT         = (CORE_DECODE_W == 1) && (CORE_ALLOC_N == 1);
localparam bit          CORE_MCU_HP          = (CORE_ALLOC_N == 4) && (CORE_ROB_N <= 64);
localparam bit          CORE_P0_LEGACY       = (CORE_DECODE_W == 1) && (CORE_ALLOC_N == 2);
// Wave 14A-4: Enable Chimera Dual-Dest (rd2) super-fusion and Peek-8 -> Emit-4
// frontend decoding across ALL 4-wide Chimera tiers (both ROB<=64 W4-Chimera-MCU
// and ROB=128 W4-Chimera-MPU), while keeping CORE_L0_WAVE11B (1RW SRAM Tile-L0)
// cleanly enabled for ROB>64 MPU/server tiers.
localparam bit          CORE_W4_CHIMERA      = (CORE_ALLOC_N == 4) && !CORE_P0_LEGACY;
localparam bit          CORE_DUAL_PRF_RD     = !CORE_P0_LEGACY && (CORE_ALLOC_N >= 2);
localparam int unsigned CORE_DSP_EXTRA_RQ    = (CORE_ALLOC_N > 1) ? (3 * (CORE_ALLOC_N - 1)) : 0;
localparam int unsigned CORE_DSP_ERQ_N       = (CORE_DSP_EXTRA_RQ > 0) ? CORE_DSP_EXTRA_RQ : 1;
// Wave 12C-2 / 12D-2 / 14A-4: Chimera Dual-Dest (rd2) super-fusion on W1..W4 Chimera tiers
localparam bit          CORE_DUAL_DST        = ((CORE_ALLOC_N <= 2) || CORE_W4_CHIMERA) && !CORE_P0_LEGACY;
localparam int unsigned CORE_REN_ALLOC_N     = CORE_DUAL_DST ? (2 * CORE_ALLOC_N) : CORE_ALLOC_N;
localparam int unsigned CORE_REN_RET_N       = CORE_DUAL_DST ? (2 * CORE_RET_N)   : CORE_RET_N;
`ifdef MOSAIC_FORCE_SINGLE_LSU
localparam bit          CORE_DUAL_MEM        = 1'b0;
`else
localparam bit          CORE_DUAL_MEM        = (mosaic_cfg_pkg::MOSAIC_LSU_UNITS >= 2) ||
                                               !(CORE_ALLOC_N <= 2 && CORE_CLUSTERS <= 2);
`endif
localparam bit          CORE_LSU_2L1S        = CORE_DUAL_MEM && (CORE_ALLOC_N >= 4);
localparam bit          CORE_WB_HAS_ST_PORT  = 1'b1;
localparam bit          CORE_CLU_DUAL_WB     = (mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER >= 2);
localparam bit          CORE_CLU_DUAL_INS    = CORE_CLU_DUAL_WB;
localparam bit          CORE_DUAL_FPMD       = (CORE_ALLOC_N >= 4) && (CORE_CLUSTERS >= 2) &&
                                               (mosaic_cfg_pkg::MOSAIC_MULDIV_UNITS >= 2) &&
                                               (mosaic_cfg_pkg::MOSAIC_FP_UNITS >= 2);
localparam bit          CORE_VEC_VIQ         = (CORE_ALLOC_N >= 4);
// Wave 10D-1 / Wave 10M / Wave 12B: byte-exact Tile-L0 SQ overlap, demand-load-priority L1D
// drain arbitration, and 128b-GHR BPU update queue enabled across W1..W10 tiers.
localparam bit          CORE_MULTI_ST_RET    = (CORE_ALLOC_N >= 4);
localparam bit          CORE_L0_EXACT_SQ     = 1'b1;
localparam bit          CORE_LQ_PRIO_ARB     = 1'b1;
localparam bit          CORE_BPU_UPD_Q       = 1'b1;
// Wave 10D-3 / Wave 12B: Non-Blocking Hit-Under-Miss L1D + OOO LQ + Radix-16 FDIV/FSQRT across W1..W10
localparam bit          CORE_L1D_NB_EN       = 1'b1;
// Wave 11B: 4-Bank pa[6] Unreset 1R1W SRAM Tile-L0 + Dual Parallel L1D Fills on W4..W10 (ROB > 64)
// (W1, W1.5, W2, and W4-Chimera-MCU keep SYNC_DATA_RD=0 zero-wait DTCM-style combinational L0)
localparam bit          CORE_L0_WAVE11B      = (CORE_ALLOC_N >= 4) && !CORE_MCU_HP;
localparam int unsigned CORE_WB_CLU_SRCS     = CORE_CLU_DUAL_WB ? (2 * CORE_CLUSTERS) : CORE_CLUSTERS;
localparam bit          CORE_CLU_DUAL_FUS    = CORE_DUAL_DST && CORE_CLU_DUAL_WB;
localparam int unsigned CORE_WB_FUS_CLU      = CORE_DUAL_DST ? (CORE_CLU_DUAL_FUS ? (2 * CORE_CLUSTERS) : CORE_CLUSTERS) : 0;
localparam int unsigned CORE_WB_FUS_SRCS     = CORE_DUAL_DST ? (CORE_WB_FUS_CLU + 1) : 0;
localparam int unsigned CORE_WB_EXTRA_FIXED  = 2
                                               + (CORE_WB_HAS_ST_PORT ? 1 : 0)
                                               + (CORE_DUAL_MEM ? 2 : 0)
                                               + ((CORE_WB_HAS_ST_PORT && CORE_DUAL_FPMD) ? 1 : 0)
                                               + CORE_WB_FUS_SRCS;
localparam int unsigned CORE_WB_SOURCES      = CORE_WB_CLU_SRCS + CORE_WB_EXTRA_FIXED;
localparam int unsigned CORE_WB_SHARED_SRC   = CORE_WB_CLU_SRCS;
localparam int unsigned CORE_WB_LSU_SRC      = CORE_WB_CLU_SRCS + 1;
localparam int unsigned CORE_WB_STORE_SRC    = CORE_WB_HAS_ST_PORT ? (CORE_WB_CLU_SRCS + 2) : CORE_WB_LSU_SRC;
localparam int unsigned CORE_WB_LSU2_SRC     = CORE_DUAL_MEM ? (CORE_WB_CLU_SRCS + 3) : CORE_WB_LSU_SRC;
localparam int unsigned CORE_WB_SHARED2_SRC  = (CORE_WB_HAS_ST_PORT && CORE_DUAL_FPMD)
                                               ? (CORE_WB_CLU_SRCS + 4) : CORE_WB_SHARED_SRC;
localparam int unsigned CORE_WB_STORE2_SRC   = (CORE_WB_HAS_ST_PORT && CORE_DUAL_MEM)
                                               ? (CORE_WB_CLU_SRCS + 4 + (CORE_DUAL_FPMD ? 1 : 0))
                                               : CORE_WB_STORE_SRC;
localparam int unsigned CORE_WB_FUS_BASE     = CORE_WB_SOURCES - CORE_WB_FUS_SRCS;
localparam int unsigned CORE_WB_MD2_SRC      = CORE_DUAL_DST ? (CORE_WB_SOURCES - 1) : CORE_WB_SHARED_SRC;
localparam int unsigned CORE_WB_SEL_W        = (CORE_WB_SOURCES > 1) ? $clog2(CORE_WB_SOURCES) : 1;
localparam int unsigned CORE_WB_PORTS_RAW    = ((CORE_ALLOC_N <= 1) || CORE_P0_LEGACY) ? 2
                                             : ((CORE_WB_SOURCES < CORE_BANKS) ? CORE_WB_SOURCES : CORE_BANKS);
localparam int unsigned CORE_EXTRA_WB        = (CORE_WB_PORTS_RAW > 2) ? (CORE_WB_PORTS_RAW - 2) : 0;
localparam int unsigned CORE_EWB_N           = (CORE_EXTRA_WB > 0) ? CORE_EXTRA_WB : 1;
localparam int unsigned CORE_ELIM_CMP_PER_CLU = CORE_CLU_DUAL_INS ? 2 : 1;
localparam int unsigned CORE_ELIM_CMP         = CORE_CLUSTERS * CORE_ELIM_CMP_PER_CLU;
localparam int unsigned CORE_ROB_EXTRA_CMP    = CORE_EXTRA_WB + CORE_ELIM_CMP;
localparam int unsigned CORE_EXTRA_EARLY_CLU = ((CORE_CLUSTERS > 2) ? (CORE_CLUSTERS - 2) : 0) +
                                               (CORE_CLU_DUAL_WB ? CORE_CLUSTERS : 0);
localparam int unsigned CORE_EXTRA_WU        = CORE_EXTRA_WB + CORE_EXTRA_EARLY_CLU + (CORE_DUAL_MEM ? 1 : 0) +
                                               (CORE_L1D_NB_EN ? (CORE_DUAL_FPMD ? 2 : 1) : 0) +
                                               CORE_WB_FUS_SRCS;
localparam int unsigned CORE_EWU_N           = (CORE_EXTRA_WU > 0) ? CORE_EXTRA_WU : 1;
localparam int unsigned CORE_WB_EV_W         = $bits(mosaic_uop_pkg::wb_event_t);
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
localparam logic [4:0] CORE_LANE_QUOTA_MAX = 5'(CORE_VEC_SLOTS);
`ifdef MOSAIC_VEC_ENABLE
localparam bit          CORE_VEC_ENABLE = (`MOSAIC_VEC_ENABLE != 0);
`else
localparam bit          CORE_VEC_ENABLE = 1'b1;
`endif
// The memory path's geometry, from the generated profile like everything else.
localparam int unsigned CORE_LQ_N     = mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES;
localparam int unsigned CORE_SQ_N     = mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES;
localparam int unsigned CORE_LQ_CNT_W = $clog2(CORE_LQ_N + 1);
localparam int unsigned CORE_SQ_CNT_W = $clog2(CORE_SQ_N + 1);
localparam bit          CORE_SQ_POW2  = (CORE_SQ_N != 0) && ((CORE_SQ_N & (CORE_SQ_N - 1)) == 0);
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

// Wave 25 Track B/C: Parameterized True Dual-Backend Pod Donor Ring widths
`ifndef MOSAIC_CORE_HAS_POD_DONOR
`define MOSAIC_CORE_HAS_POD_DONOR 1
`endif
localparam int unsigned MC_POD_HALF_CLU    = (CORE_CLUSTERS >= 2) ? (CORE_CLUSTERS / 2) : 1;
localparam int unsigned MC_POD_HALF_ALLOC  = (CORE_ALLOC_N >= 2)  ? (CORE_ALLOC_N / 2)  : 1;
localparam int unsigned MC_POD_HALF_RET    = (CORE_RET_N >= 2)    ? (CORE_RET_N / 2)    : 1;
localparam int unsigned MC_POD_META_W      = $bits(mosaic_uop_pkg::uop_meta_t);
localparam int unsigned MC_POD_INS_PAY_W   = CORE_UOP_ID_W + MC_POD_META_W + CORE_XLEN +
                                             3 * (CORE_TAG_W + CORE_IGEN_W + 1 + CORE_XLEN) +
                                             CORE_TAG_W + CORE_IGEN_W;
localparam int unsigned MC_POD_MD_PAY_W    = CORE_IDX_W + CORE_RGEN_W + CORE_UOP_W +
                                             $bits(mosaic_pkg::md_op_e) + 1 + 2 * CORE_XLEN +
                                             CORE_TAG_W + CORE_IGEN_W +
                                             3 + CORE_XLEN + CORE_TAG_W + CORE_IGEN_W;
localparam int unsigned MC_POD_WU_PAY_W    = CORE_TAG_W + CORE_IGEN_W + CORE_XLEN;
localparam int unsigned MC_POD_WU_SLOTS    = 5 + 32;
localparam int unsigned MC_POD_REDIR_PAY_W = CORE_IDX_W + CORE_RGEN_W + CORE_XLEN + 1;
localparam int unsigned MC_POD_WB_CHS      = 4 * MC_POD_HALF_CLU;

  // Pod donor aliases
  localparam int unsigned POD_HALF_CLU    = MC_POD_HALF_CLU;
  localparam int unsigned POD_HALF_ALLOC  = MC_POD_HALF_ALLOC;
  localparam int unsigned POD_HALF_RET    = MC_POD_HALF_RET;
  localparam int unsigned POD_INS_PAY_W   = MC_POD_INS_PAY_W;
  localparam int unsigned POD_WU_PAY_W    = MC_POD_WU_PAY_W;
  localparam int unsigned POD_REDIR_PAY_W = MC_POD_REDIR_PAY_W;

  // Static core microarchitecture constants
  localparam logic [31:0] FE_POLICY_WARL_MASK = 32'h0001_FFFF;
  localparam int unsigned CORE_BR_CKPTS_CAP   = (CORE_DECODE_W <= 2) ? 8 : 16;
  localparam int unsigned CORE_EXT_ARCH_REGS  = CORE_W4_CHIMERA ? 16 : 0;
  localparam int unsigned CORE_EXT_DBG_N      = (CORE_EXT_ARCH_REGS > 0) ? CORE_EXT_ARCH_REGS : 1;
  localparam int unsigned CORE_UVRF_ENTRIES   = 96;
  localparam int unsigned CORE_UVRF_TAG_W     = $clog2(CORE_UVRF_ENTRIES);
  localparam int unsigned CORE_UVRF_TAG_BASE  = CORE_PRF_N;
  localparam int unsigned CORE_UVRF_FCNT_W    = $clog2(CORE_UVRF_ENTRIES + 1);
  localparam int unsigned CORE_CTL_BITS       = $bits(mosaic_pkg::decode_ctl_t);

  // Vector FP & special opcode class encodings (shared across decode group & vec_subsys)
  localparam logic [4:0] VECFP_ELEM           = 5'd0;
  localparam logic [4:0] VECFP_MINMAX         = 5'd1;
  localparam logic [4:0] VECFP_SGNJ           = 5'd2;
  localparam logic [4:0] VECFP_CMP            = 5'd3;
  localparam logic [4:0] VECFP_CVT            = 5'd4;
  localparam logic [4:0] VECFP_WIDE           = 5'd5;
  localparam logic [4:0] VECFP_NARROW         = 5'd6;
  localparam logic [4:0] VECFP_REDSUM         = 5'd7;
  localparam logic [4:0] VECFP_REDMINMAX      = 5'd8;
  localparam logic [4:0] VECFP_REDWIDE        = 5'd9;
  localparam logic [4:0] VOPC_VFP             = 5'd10;
  localparam logic [4:0] VOPC_VNARROW         = 5'd4;
  localparam logic [4:0] VOPC_VFPWIDE         = 5'd11;
  localparam logic [4:0] VOPC_VFPRED          = 5'd12;
  localparam logic [4:0] VECFP_SQRT           = 5'd10;
  localparam logic [4:0] VECFP_FMA            = 5'd11;
  localparam logic [4:0] VECFP_WIDEFMA        = 5'd12;
  localparam logic [4:0] VECFP_MISC           = 5'd13;
  localparam logic [4:0] VECFP_WIDEARITH      = 5'd14;
  localparam logic [4:0] VOPC_VSPECIAL        = 5'd17;

  // Cross-section frontend/backend/LSU geometry constants
  localparam int unsigned BPU_ENQ_W           = (CORE_RET_N > 1) ? $clog2(CORE_RET_N) : 1;
  localparam int unsigned BPU_ENQ_CNT_W       = $clog2(CORE_RET_N + 1);
  localparam int unsigned BOT_ENQ_W           = (CORE_ALLOC_N > 1) ? $clog2(CORE_ALLOC_N) : 1;
  localparam int unsigned BOT_ENQ_CNT_W       = $clog2(CORE_ALLOC_N + 1);
  localparam int unsigned FE_PF_WR_MAX        = (CORE_DECODE_W > 2) ? CORE_DECODE_W : 2;
  localparam int unsigned FE_PF_WR_W          = $clog2(FE_PF_WR_MAX);
  localparam int unsigned FE_PF_ENQ_CNT_W     = $clog2(FE_PF_WR_MAX + 1);
  localparam int unsigned CORE_CLU1_IDX       = (CORE_CLUSTERS >= 2) ? 1 : 0;
  localparam int unsigned CORE_CLS1_IDX       = (CORE_CLUSTERS >= 2) ? 1 : 0;
  localparam int unsigned CORE_FP_UNITS       = mosaic_cfg_pkg::MOSAIC_FP_UNITS;
  localparam int unsigned CORE_MULDIV_UNITS   = mosaic_cfg_pkg::MOSAIC_MULDIV_UNITS;
  localparam int unsigned CORE_LSU_UNITS      = mosaic_cfg_pkg::MOSAIC_LSU_UNITS;
  localparam int unsigned CORE_VEC_VL_W       = $clog2(CORE_VEC_VLEN) + 1;
  localparam int unsigned CORE_VEC_IDX_W      = $clog2(CORE_VEC_VLEN);
  localparam int unsigned CORE_FWB_CANDS      = 4 * CORE_CLUSTERS + 5;
  localparam int unsigned CORE_PRF_BANK_W     = (CORE_BANKS <= 1) ? 1 : $clog2(CORE_BANKS);
  localparam bit          CORE_PRF_BANKS_POW2 = (CORE_BANKS > 0) && ((CORE_BANKS & (CORE_BANKS - 1)) == 0);
  localparam logic [1:0]  STORE_OK            = 2'd0;
  localparam logic [1:0]  STORE_MISALIGN      = 2'd1;
  localparam logic [1:0]  STORE_ACCESS        = 2'd2;
  localparam int unsigned LQ_UNUSED_ENTRY_W   = 4 + 2 * CORE_XLEN + CORE_MEM_ID_W;
  localparam int unsigned LQ_OFF_ROB_IDX      = 4 + 2 * CORE_XLEN + CORE_UOP_W + CORE_RGEN_W;

  localparam logic [1:0] FX_IDLE = 2'd0, FX_WALK = 2'd1, FX_READY = 2'd2, FX_FAULT = 2'd3;
  localparam bit          CORE_HAS_PMP        = (mosaic_cfg_pkg::MOSAIC_PMP_ENTRIES > 0);
  localparam bit          CORE_PAIR_MEM_EN    = CORE_W4_CHIMERA && (CORE_RET_N >= 2);
  localparam int unsigned PAIR_ST_MAX         = 4;
  localparam int unsigned CORE_L1I_WAY_W      = (CORE_L1I_WAYS <= 1) ? 1 : $clog2(CORE_L1I_WAYS);
  localparam int unsigned CORE_L1I_SET_W      = (CORE_L1I_SETS <= 1) ? 1 : $clog2(CORE_L1I_SETS);
  localparam int unsigned CORE_L1I_LINE_IDX_W = CORE_L1I_WAY_W + CORE_L1I_SET_W;
  localparam int unsigned CORE_ALU_PER_CLU    = mosaic_cfg_pkg::MOSAIC_ALU_PER_CLUSTER;
  localparam int unsigned CORE_TGT_W          = (CORE_CLUSTERS <= 1) ? 1 : $clog2(CORE_CLUSTERS);
  localparam int unsigned PMM_LSB             = 32;
  localparam int unsigned ST_FIFO_PTR_W       = (CORE_SQ_N <= 1) ? 1 : $clog2(CORE_SQ_N);

  localparam logic [2:0] MEM_OWN_NONE = 3'd0, MEM_OWN_EP = 3'd1, MEM_OWN_PTW = 3'd2,
                         MEM_OWN_VEC = 3'd3, MEM_OWN_IPTW = 3'd4, MEM_OWN_IMC = 3'd5,
                         MEM_OWN_CFI = 3'd6;
  localparam logic [2:0] LS_EMPTY = 3'd0, LS_XL = 3'd1, LS_PRESENT = 3'd2,
                         LS_FAULT = 3'd3, LS_XL_HI = 3'd4, LS_PMP_HI = 3'd5;
  localparam int unsigned ST_AQ_FIFO_N        = 8;
  localparam int unsigned ST_AQ_IDX_W         = 3;
  localparam int unsigned ST_AQ_CNT_W         = 4;

  localparam int unsigned CORE_LSU_N          = mosaic_cfg_pkg::MOSAIC_LSU_UNITS;
  localparam int unsigned CORE_LSU_PIPE_W     = (CORE_LSU_N <= 1) ? 1 : $clog2(CORE_LSU_N);
  localparam bit          CORE_L1D_DUAL_BANK  = CORE_L1D_NB_EN &&
                                                (CORE_ALLOC_N >= 2) &&
                                                (CORE_CACHE_LINE_BYTES == 64) &&
                                                (CORE_L1D_SETS >= 4);
  localparam int unsigned CORE_NB_LD_N        = CORE_L1D_NB_EN
                                              ? ((CORE_MSHR_ENTRIES > 8) ? 16 : ((CORE_MSHR_ENTRIES > 4) ? 8 : 4)) : 1;
  localparam int unsigned CORE_NB_LD_W        = (CORE_NB_LD_N > 1) ? $clog2(CORE_NB_LD_N) : 1;
  localparam int unsigned CORE_DC_ID_W        = CORE_L1D_NB_EN
                                              ? ((CORE_MSHR_ENTRIES > 8) ? 5 : 4) : CORE_LSU_PIPE_W;
  localparam int unsigned CORE_DC_MAX_OUT_RAW = CORE_L1D_NB_EN
                                              ? (CORE_LSU_N + 3 + CORE_NB_LD_N)
                                              : ((CORE_LSU_N >= 2) ? CORE_LSU_N : 2);
  localparam int unsigned CORE_DC_MAX_OUT_CAP = (CORE_MSHR_ENTRIES > 8) ? 24 : 16;
  localparam int unsigned CORE_DC_MAX_OUT     = (CORE_DC_MAX_OUT_RAW <= CORE_DC_MAX_OUT_CAP)
                                              ? CORE_DC_MAX_OUT_RAW : CORE_DC_MAX_OUT_CAP;
  localparam logic [CORE_DC_ID_W-1:0] CORE_DC_ID_IMC = CORE_DC_ID_W'(4);
  localparam logic [CORE_DC_ID_W-1:0] CORE_DC_ID_VEC = CORE_DC_ID_W'(5);
  localparam logic [CORE_DC_ID_W-1:0] CORE_DC_ID_PF  = CORE_DC_ID_W'(6);
  localparam logic [CORE_DC_ID_W-1:0] CORE_DC_ID_WCB = CORE_DC_ID_W'(7);
  localparam int unsigned CORE_WCB_N          = 4;
  localparam int unsigned CORE_WCB_TAG_W      = 58;
  localparam bit          CORE_L1D_PF_EN      = CORE_L1D_NB_EN && CORE_L1D_DUAL_BANK;
  localparam int unsigned CORE_DMEM_PIPE_MAX_BEATS =
      (CORE_MSHR_ENTRIES <= 2) ? 16 : ((CORE_MSHR_ENTRIES >= 8) ? 64 : (8 * CORE_MSHR_ENTRIES));
  localparam int unsigned CORE_DMEM_PF_MAX_BEATS   = CORE_DMEM_PIPE_MAX_BEATS - 4;

  // Vector engine static constants
  localparam logic [1:0]  VEC_IDLE            = 2'd0;
  localparam logic [1:0]  VEC_RUN             = 2'd1;
  localparam logic [1:0]  VEC_DONE            = 2'd2;
  localparam logic [1:0]  VEC_TRAP            = 2'd3;
  localparam int unsigned VEC_Q_DEPTH         = 8;
  localparam int unsigned VEC_Q_PTR_W         = 3;
  localparam int unsigned VEC_Q_CNT_W         = 4;
  localparam logic [16:0] VEC_ALU_CAPS        = 17'h1FFDF;
  localparam logic [7:0]  VEC_LSU_CAPS        = 8'hFF;
  localparam logic [14:0] VEC_FP_CAPS         = 15'h7FFF;
  localparam logic [14:0] VEC_FP_CAPS_EFF     = VEC_FP_CAPS;

  // Frontend line-buffer & loop-buffer static constants
  localparam int unsigned FE_LBUF_WAYS        = 2;
  localparam int unsigned LB_ROWS_DEF         = (CORE_DECODE_W >= 8) ? 8 : ((CORE_DECODE_W >= 4) ? 16 : 32);
  localparam logic [1:0]  LB_IDLE             = 2'd0;
  localparam logic [1:0]  LB_CAPTURE          = 2'd1;
  localparam logic [1:0]  LB_LOCKED           = 2'd2;
  localparam logic [1:0]  LB_REPLAY           = 2'd3;

  // Frontend predecoder packed descriptor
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

  // Pure combinational helper functions shared across core submodules
  function automatic logic [ST_FIFO_PTR_W-1:0] st_fifo_ptr_add(
      input logic [ST_FIFO_PTR_W-1:0] ptr,
      input logic [ST_FIFO_PTR_W-1:0] delta
  );
    logic [ST_FIFO_PTR_W:0] sum_v;
    begin
      if (CORE_SQ_POW2) begin
        st_fifo_ptr_add = ptr + delta;
      end else begin
        sum_v = {1'b0, ptr} + {1'b0, delta};
        if (sum_v >= (ST_FIFO_PTR_W+1)'(CORE_SQ_N))
          st_fifo_ptr_add = ST_FIFO_PTR_W'(sum_v - (ST_FIFO_PTR_W+1)'(CORE_SQ_N));
        else
          st_fifo_ptr_add = sum_v[ST_FIFO_PTR_W-1:0];
      end
    end
  endfunction

  function automatic logic pa_byte_overlap(
      input logic [63:0] a_addr,
      input logic [2:0]  a_size,
      input logic [63:0] b_addr,
      input logic [2:0]  b_size
  );
    logic [64:0] a0, a1, b0, b1;
    begin
      if (a_size[2] || b_size[2]) begin
        pa_byte_overlap = 1'b1;
      end else begin
        a0 = {1'b0, a_addr};
        b0 = {1'b0, b_addr};
        a1 = a0 + (65'd1 << a_size[1:0]);
        b1 = b0 + (65'd1 << b_size[1:0]);
        pa_byte_overlap = (a0 < b1) && (b0 < a1);
      end
    end
  endfunction

  function automatic logic wcb_line_conflicts(
      input logic [57:0]                            pa_line,
      input logic [CORE_WCB_N-1:0]                  v_vec,
      input logic [CORE_WCB_N*CORE_WCB_TAG_W-1:0]   tag_flat,
      input logic                                   dc_inf_v,
      input logic [57:0]                            dc_inf_pa_line
  );
    logic hit_v;
    begin
      hit_v = dc_inf_v && (dc_inf_pa_line == pa_line);
      for (int unsigned e = 0; e < CORE_WCB_N; e++) begin
        if (v_vec[e] && (tag_flat[e * CORE_WCB_TAG_W +: CORE_WCB_TAG_W] == pa_line)) begin
          hit_v = 1'b1;
        end
      end
      wcb_line_conflicts = hit_v;
    end
  endfunction

  function automatic logic core_pma_fetch_exec_ok(
      input logic [63:0] pa,
      input logic [1:0]  pbmt
  );
    core_pma_fetch_exec_ok = !mosaic_cfg_pkg::mosaic_pa_device(pa) &&
                             !mosaic_uop_pkg::is_device_addr(pa) &&
                             (pbmt != 2'd2);
  endfunction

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
          if (c[15:13] == 3'b101) begin
            cj_imm = {{52{c[12]}}, c[12], c[8], c[10:9], c[6], c[7], c[2], c[11], c[5:3], 1'b0};
            p.is_ctrl    = 1'b1;
            p.is_jal     = 1'b1;
            p.imm_target = pc + cj_imm;
          end else if ((c[15:13] == 3'b110) || (c[15:13] == 3'b111)) begin
            cb_imm = {{55{c[12]}}, c[12], c[6:5], c[2], c[11:10], c[4:3], 1'b0};
            p.is_ctrl    = 1'b1;
            p.is_branch  = 1'b1;
            p.is_bwd     = c[12];
            p.imm_target = pc + cb_imm;
          end
        end else if ((c[1:0] == 2'b10) && (c[15:13] == 3'b100) &&
                     (c[6:2] == 5'd0) && (c[11:7] != 5'd0)) begin
          p.is_ctrl   = 1'b1;
          p.is_jalr   = 1'b1;
          p.is_call   = c[12];
          p.is_return = !c[12] && ((c[11:7] == 5'd1) || (c[11:7] == 5'd5));
        end
      end else begin
        p.len = 3'd4;
        p.link_pc = pc + CORE_XLEN'(4);
        if ((op == 7'b1100011) && (f3 != 3'b010) && (f3 != 3'b011)) begin
          b_imm = {{51{raw[31]}}, raw[31], raw[7], raw[30:25], raw[11:8], 1'b0};
          p.is_ctrl    = 1'b1;
          p.is_branch  = 1'b1;
          p.is_bwd     = raw[31];
          p.imm_target = pc + b_imm;
        end else if (op == 7'b1101111) begin
          j_imm = {{43{raw[31]}}, raw[31], raw[19:12], raw[20], raw[30:21], 1'b0};
          p.is_ctrl    = 1'b1;
          p.is_jal     = 1'b1;
          has_link_v   = (rd == 5'd1) || (rd == 5'd5);
          p.is_call    = has_link_v;
          p.imm_target = pc + j_imm;
        end else if ((op == 7'b1100111) && (f3 == 3'b000)) begin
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

  function automatic logic [CORE_IDX_W-1:0] CoreRobDist(
      input logic [CORE_IDX_W-1:0] idx,
      input logic [CORE_IDX_W-1:0] head
  );
    CoreRobDist = idx - head;
  endfunction

  function automatic logic CoreRobIsYounger(
      input logic [CORE_IDX_W-1:0] idx,
      input logic [CORE_IDX_W-1:0] head,
      input logic [CORE_OCC_W-1:0] keep_cnt
  );
    logic [CORE_IDX_W-1:0] dist_v;
    begin
      dist_v = CoreRobDist(idx, head);
      CoreRobIsYounger = ({1'b0, dist_v} >= keep_cnt);
    end
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [43:0] core_pmp_pfn(
      input logic [63:0] addr,
      input logic        pg16k
  );
    core_pmp_pfn = {addr[55:14], pg16k ? 2'b00 : addr[13:12]};
  endfunction

  function automatic logic core_pmp_cross_base_page(
      input logic [63:0] addr,
      input logic [3:0]  bytes,
      input logic        pg16k
  );
    if (pg16k) core_pmp_cross_base_page = ({1'b0, addr[13:0]} + {11'd0, bytes}) > 15'h4000;
    else       core_pmp_cross_base_page = ({1'b0, addr[11:0]} + {9'd0,  bytes}) > 13'h1000;
  endfunction

  function automatic logic [63:0] core_next_base_page(
      input logic [63:0] addr,
      input logic        pg16k
  );
    if (pg16k) core_next_base_page = {addr[63:14] + 50'd1, 14'd0};
    else       core_next_base_page = {addr[63:12] + 52'd1, 12'd0};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  /* verilator lint_on UNUSEDPARAM */
endpackage : mosaic_core_internal_pkg

`endif
