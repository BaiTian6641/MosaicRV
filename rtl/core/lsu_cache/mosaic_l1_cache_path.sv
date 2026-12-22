// ============================================================================
// mosaic_l1_cache_path -- the integration wrapper that puts one L1 cache
// (I-042, rtl/core/lsu_cache/mosaic_cache.sv) *in the access path*, behind the platform
// map's cacheability, with the width adapter (mosaic_cache_line_bridge) between
// its line port and the core's doubleword memory service.
//
// One module serves both sides of the split cache; `IS_FETCH` selects the
// instruction behaviour. It is instantiated twice in mosaic_core: between fetch
// and the instruction port, and between the LSU endpoint and the data port.
//
// -------------------------------------------------------------- the rules
//
// R1  **Cacheability is the platform map's, not a guess.** A request is sent to
//     the cache only when `en_i` is high AND the address is cacheable per
//     `mosaic_cfg_pkg::mosaic_pa_cacheable` (generated from the region's own
//     `cacheable` flag). Every other address -- MMIO, the boot ROM, an unmapped
//     address, and any atomic (whose read-modify-write cannot be split across a
//     cache) -- is *bypassed*: it is presented to the memory service unchanged,
//     with its own size and strobes, and its response is returned unchanged. That
//     is what keeps a device access a device access: it is never read as part of
//     a line and never installed.
//
// R2  **A bypass preserves the transaction, not just the data.** The bypass
//     request is the caller's exactly (`we`, `addr`, `size`, `wstrb`, `wdata`,
//     `amo`), so the memory service sees the same access it would have seen with
//     the cache absent. A device store therefore has exactly one side effect.
//
// R3  **The instruction side shifts, the data side does not.** The cache's CPU
//     port is a word port aligned to the doubleword; a fetch asks for four bytes
//     at a possibly 2-aligned PC. On the fetch side the returned doubleword is
//     shifted down by the byte offset and the instruction length is read from the
//     encoding (11 is four bytes, anything else two) -- the same rule
//     mosaic_fetch states. On the data side the doubleword is lane-aligned to the
//     address already, so it is passed through (the endpoint does the extraction).
//
// R4  **A flush is a level request with a level acknowledgement.** `flush_i` is
//     held high by the core for the whole window in which the instruction side
//     must be invalid, and the wrapper refuses CPU requests for that whole
//     window (`flush_done` is its acknowledgement). The wrapper performs the
//     cache flush once, when it is idle, so a refill already in flight completes
//     (and is then thrown away) instead of being installed after the flush.
//     `flush_done` rises only when the flush *and* the width adapter are idle, so
//     a writeback's bytes have reached the memory service before the core treats
//     the flush as complete -- the ordering the self-modifying-code case needs.
//     "The adapter is idle" is load-bearing and not decoration: a flush of a
//     dirty line is issued as *beats* through the memory service, each of which
//     is acknowledged, so the wrapper must keep accepting memory responses for
//     the whole of S_FLUSH and must not leave S_FLUSH until the adapter has
//     drained. Leaving when the cache's own flush completes -- the cache treats
//     acceptance of a writeback as completion, the adapter does not -- stops
//     accepting the acknowledgements of beats already in flight, and the fence
//     deadlocks with the front end held off forever. That was a real defect here,
//     caught by this case's self-modifying-code phase.
//
// R5  **Mode belongs to the accepted request.** Disabled accesses bypass the
//     cache unchanged; live owners retain their cache/bypass selection, identity
//     and response until consumed. Changing en_i cannot reroute an old response.
//     Only ordinary cache loads overlap; stores and bypasses drain the owners.
// ============================================================================

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*o_st_wr_all*"
lint_off -rule PINMISSING -file "*" -match "*mem_req_pbmt_o*"
lint_off -rule PINMISSING -file "*" -match "*o_coh_cmo_*"
lint_off -rule PINMISSING -file "*" -match "*o_inv_busy_o*"
lint_off -rule PINMISSING -file "*" -match "*cpu_rsp_line_way_o*"
lint_off -rule PINMISSING -file "*" -match "*o_ic_refill_*"
lint_off -rule PINMISSING -file "*" -match "*o_ic_inv_hit_*"
`verilog
`endif

`default_nettype none
`resetall

`ifndef MOSAIC_L1_CACHE_PATH_SV_
`define MOSAIC_L1_CACHE_PATH_SV_

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"

module mosaic_l1_cache_path #(
  parameter bit  IS_FETCH     = 1'b0,
  parameter int  LINE_BYTES   = 32,
  parameter int  SETS         = 8,
  parameter int  WAYS         = 1,
  parameter int  MSHR_ENTRIES = 4,
  parameter int  ADDR_WIDTH   = 64,
  parameter int  CPU_DATA_WIDTH = 64,
  parameter int  ID_W         = 1,
  parameter int  EPOCH_W      = 1,
  parameter int  MAX_OUTSTANDING = 1,
  // Wave 10D-3: default-off non-blocking multi-outstanding / 2-bank / pipelined bridge
  parameter bit  NB_L1D_EN      = 1'b0,
  parameter bit  DUAL_BANK_EN   = 1'b0,
  parameter bit  PIPE_BRIDGE_EN = 1'b0,
  // Wave 20B: optional 2-cycle registered SRAM DOUT mode (default 0 = 1-cycle hit)
`ifdef MOSAIC_L1_REG_DOUT_DEFAULT_1
  parameter bit  L1_REG_DOUT_EN = 1'b1,
`else
  parameter bit  L1_REG_DOUT_EN = 1'b0,
`endif
  // Wave 24 / Track R3: optional ICsprout55 v2 (55nm) hard-SRAM binding
  // (default 0 preserves 100% bit-exact behavioral SRAM arrays on all legacy builds).
  parameter bit  USE_ICS55_HARD_SRAM = 1'b0,
  localparam int OWNER_W        = (MAX_OUTSTANDING > 1) ? $clog2(MAX_OUTSTANDING) : 1,
  localparam int INDEX_BITS   = $clog2(SETS),
  localparam int WAY_BITS     = (WAYS > 1) ? $clog2(WAYS) : 1
) (
  input  logic                          clk,
  input  logic                          rst,

  // ------------------------------------------------------------- controls
  input  logic                          en_i,        // runtime cache enable

  // Svpbmt: the translation's page-based memory type forces the access
  // non-cacheable. It is a sideband and not part of `mem_req_t` because it is a
  // property of the *translation*, which the walker probes are the only owner of;
  // a request that does not carry a translation (Bare, M-mode, a fetch before the
  // fetch path is wired) drives it low, which is exactly "the platform PMA
  // decides" (PBMT=0). A non-zero value is NC or IO, both of which the ISA calls
  // non-cacheable, so both bypass the cache; IO's stronger ordering is the
  // serializer's and is applied where the access is issued.
  input  logic [1:0]                    cpu_req_pbmt_i,
  input  logic                          flush_i,     // level: invalidate and hold off
  output logic                          flush_done,  // level: flush complete
  // A bypassed atomic to a cacheable address: drop the cached line (writing a
  // dirty one back first). Only the data side acts on it; the instruction cache
  // is read-only and is flushed by FENCE.I.
  input  logic                          inv_valid_i,
  input  logic [ADDR_WIDTH-1:0]         inv_pa_i,

  // ----------------------------------------------------------- CPU request
  input  logic                          cpu_req_valid_i,
  output logic                          cpu_req_ready_o,
  input  mosaic_uop_pkg::mem_req_t      cpu_req_i,
  input  logic [ID_W-1:0]               cpu_req_id_i,
  input  logic [EPOCH_W-1:0]            cpu_req_epoch_i,

  // ---------------------------------------------------------- CPU response
  output logic                          cpu_rsp_valid_o,
  input  logic                          cpu_rsp_ready_i,
  output mosaic_uop_pkg::mem_rsp_t      cpu_rsp_o,
  output logic [ID_W-1:0]               cpu_rsp_id_o,
  output logic [EPOCH_W-1:0]            cpu_rsp_epoch_o,
  output logic [2:0]                    cpu_rsp_len_o,
  output logic                          cpu_rsp_line_valid_o,
  output logic [LINE_BYTES*8-1:0]       cpu_rsp_line_o,
  output logic [ADDR_WIDTH-1:0]         cpu_rsp_line_pa_o,
  output logic                          o_evict_valid,
  output logic [ADDR_WIDTH-1:0]         o_evict_pa,

  // -------------------------------------------------------- memory service
  // `mem_req_pf_o` / `mem_req_tag_o` are the request's origin identity, carried
  // from the line path: 1 = this beat belongs to a prefetch line read (the tag
  // is the prefetcher's id), 0 = demand traffic (a cache refill/writeback beat
  // or a bypass store/AMO, tag 0). The memory QoS fabric classifies the beat
  // by it (PREFETCH vs SCALAR) and names it in a cancellation; the core wires
  // it into the fabric's dc origin split. The identity is the request's own,
  // not a scheduling choice.
  output logic                          mem_req_valid_o,
  input  logic                          mem_req_ready_i,
  output mosaic_uop_pkg::mem_req_t      mem_req_o,
  output logic                          mem_req_pf_o,
  output logic [7:0]                    mem_req_tag_o,
  output logic [ID_W-1:0]               mem_req_id_o,
  output logic                          mem_req_cpu_o,
  output logic [EPOCH_W-1:0]            mem_req_epoch_o,
  output logic [1:0]                    mem_req_pbmt_o,
  input  logic                          mem_rsp_valid_i,
  output logic                          mem_rsp_ready_o,
  input  mosaic_uop_pkg::mem_rsp_t      mem_rsp_i,
  input  logic [ID_W-1:0]               mem_rsp_id_i,
  input  logic [EPOCH_W-1:0]            mem_rsp_epoch_i,
  input  logic [2:0]                    mem_rsp_len_i,

  // ------------------------------------------------------------ evidence
  output logic                          o_hit,
  output logic                          o_miss,
  output logic                          o_refill,
  output logic                          o_writeback,
  output logic                          o_fault,
  output logic [31:0]                   o_cpu_txn,
  output logic [31:0]                   o_mem_beat,
  output logic [31:0]                   o_line_txn,
  output logic [31:0]                   o_bypass_txn,

  // --------------------------------------------------- the locality path (I-060)
  // The clean-copy locality buffer and the bounded prefetcher sit on the L1
  // *line* port when this side is the data side. They are runtime-switched and
  // default off, so a caller that leaves these ports at their defaults has the
  // machine it had before. See mosaic_locality_path.sv for the position, the
  // eight invalidation sources and the prefetcher's gate.
  input  logic                          loc_llb_en_i,
  input  logic                          loc_pf_en_i,
  input  logic [1:0]                    loc_pf_conf_thresh_i,
  // The in-flight access's context: the virtual page of the effective address
  // (the LLB's scoped-fence match and the prefetcher's alias label), the ASID
  // the translation ran under, and the access's control identity (PC) — the
  // prefetcher's stride table is keyed by it.
  input  logic [26:0]                   loc_vpn_i,
  input  logic [15:0]                   loc_asid_i,
  input  logic [63:0]                   loc_pc_i,
  // The invalidation sources driven from the core.
  input  logic                          loc_inv_store_valid_i,
  input  logic [63:0]                   loc_inv_store_pa_i,
  input  logic                          loc_inv_snoop_valid_i,
  input  logic [63:0]                   loc_inv_snoop_pa_i,
  input  logic                          loc_inv_snoop_all_i,
  input  logic                          loc_fence_valid_i,
  input  logic [1:0]                    loc_fence_kind_i,
  input  logic [26:0]                   loc_fence_vpn_i,
  input  logic                          loc_fence_has_vpn_i,
  input  logic [15:0]                   loc_fence_asid_i,
  input  logic                          loc_fence_has_asid_i,
  input  logic                          loc_ctx_flush_valid_i,
  // What the locality path did, so a case can require the structures to be
  // *used* rather than assume a switch implies an effect.
  output logic [31:0]                   o_loc_llb_hit,
  output logic [31:0]                   o_loc_llb_miss,
  output logic [31:0]                   o_loc_llb_bypass,
  output logic [31:0]                   o_loc_llb_fill,
  output logic [31:0]                   o_loc_llb_fill_refused,
  output logic [31:0]                   o_loc_llb_inv,
  output logic [31:0]                   o_loc_mem_line,
  output logic [31:0]                   o_loc_pf_issued,
  output logic [31:0]                   o_loc_pf_useful,
  output logic [31:0]                   o_loc_pf_useless,
  output logic [31:0]                   o_loc_pf_late,
  output logic [31:0]                   o_loc_pf_cancelled,
  output logic [31:0]                   o_loc_pf_admitted,
  output logic [31:0]                   o_loc_pf_fill,
  output logic [31:0]                   o_loc_pf_fill_refused,
  output logic [31:0]                   o_loc_pf_mem,

  // --------------------------------------------------------- state probe
  input  logic [INDEX_BITS-1:0]         dbg_index_i,
  output logic                          dbg_valid_o,
  output logic                          dbg_dirty_o,

  // ------------------------------------------ Wave 10D-3 optional Port-1 & snoop
  input  logic                          cpu_req2_valid_i = 1'b0,
  output logic                          cpu_req2_ready_o,
  /* verilator lint_off UNUSEDSIGNAL */
  input  mosaic_uop_pkg::mem_req_t      cpu_req2_i = '0,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [ID_W-1:0]               cpu_req2_id_i = {ID_W{1'b0}},
  input  logic [EPOCH_W-1:0]            cpu_req2_epoch_i = {EPOCH_W{1'b0}},
  input  logic [1:0]                    cpu_req2_pbmt_i = 2'd0,
  input  logic                          cpu_req2_hit_only_i = 1'b0,
  output logic                          cpu_rsp2_valid_o,
  input  logic                          cpu_rsp2_ready_i = 1'b1,
  output mosaic_uop_pkg::mem_rsp_t      cpu_rsp2_o,
  output logic [ID_W-1:0]               cpu_rsp2_id_o,
  output logic [EPOCH_W-1:0]            cpu_rsp2_epoch_o,
  output logic                          cpu_rsp2_line_valid_o,
  output logic [LINE_BYTES*8-1:0]       cpu_rsp2_line_o,
  output logic [ADDR_WIDTH-1:0]         cpu_rsp2_line_pa_o,
  output logic                          o_st_wr_valid,
  output logic [ADDR_WIDTH-1:0]         o_st_wr_pa,
  output logic                          o_st_wr_all,
  output logic                          o_snoop_busy_o,
  // Wave 24 P0-17: External coherent Zicbom propagation (0=none, 1=inval, 2=clean, 3=flush)
  output logic                          o_coh_cmo_valid,
  output logic [1:0]                    o_coh_cmo_op,
  output logic [ADDR_WIDTH-1:0]         o_coh_cmo_pa,
  input  logic                          coh_cmo_ready_i = 1'b1,
  // W4 v2.7.1: Single-line inv_valid_i busy handshake (covers pending + S_INV + writeback drain)
  output logic                          o_inv_busy_o,
  // W4 v3.1 Phase 2: Physical L1I way co-indexing & 128-bit streaming refill/SMC tap
  output logic [WAY_BITS-1:0]           cpu_rsp_line_way_o,
  output logic                          o_ic_refill_beat_valid,
  output logic [1:0]                    o_ic_refill_beat_idx,
  output logic [WAY_BITS+INDEX_BITS-1:0] o_ic_refill_line_idx,
  output logic [127:0]                  o_ic_refill_beat_data,
  output logic                          o_ic_inv_hit_valid,
  output logic [WAY_BITS+INDEX_BITS-1:0] o_ic_inv_hit_line_idx
);

  localparam int LINE_BITS = LINE_BYTES * 8;
  localparam int OFFSET_BITS = $clog2(LINE_BYTES);

  // --------------------------------------------------------------- storage
  typedef enum logic [1:0] {
    S_IDLE, S_FLUSH, S_CBO, S_INV
  } state_e;
  state_e state;
  logic flush_sent;
  logic flush_ack_r;
  logic flush_requested_q;

  // A slot remains allocated through response backpressure. Cancellation marks
  // it killed, never free: the old cache/ID-less-memory response owns the slot
  // until actually absorbed. Duplicate CPU IDs are refused, even across epochs.
  logic owner_valid_q [MAX_OUTSTANDING];
  logic owner_killed_q [MAX_OUTSTANDING];
  logic owner_cached_q [MAX_OUTSTANDING];
  logic owner_enabled_q [MAX_OUTSTANDING];
  logic owner_serial_q [MAX_OUTSTANDING];
  logic owner_rsp_q [MAX_OUTSTANDING];
  logic [ID_W-1:0] owner_id_q [MAX_OUTSTANDING];
  logic [EPOCH_W-1:0] owner_epoch_q [MAX_OUTSTANDING];
  logic [2:0] owner_off_q [MAX_OUTSTANDING];
  logic [ADDR_WIDTH-1:0] owner_addr_q [MAX_OUTSTANDING];
  logic [CPU_DATA_WIDTH-1:0] owner_data_q [MAX_OUTSTANDING];
  logic owner_fault_q [MAX_OUTSTANDING];
  logic [2:0] owner_len_q [MAX_OUTSTANDING];
  logic owner_load_q [MAX_OUTSTANDING];
  logic owner_dbl_q [MAX_OUTSTANDING];
  logic [26:0] owner_vpn_q [MAX_OUTSTANDING];
  logic [15:0] owner_asid_q [MAX_OUTSTANDING];
  logic [3:0] owner_perms_q [MAX_OUTSTANDING];
  logic [63:0] owner_pc_q [MAX_OUTSTANDING];
  logic owner_llb_q [MAX_OUTSTANDING];
  logic owner_pf_q [MAX_OUTSTANDING];
  logic [1:0] owner_pf_thresh_q [MAX_OUTSTANDING];
  /* verilator lint_off UNUSEDSIGNAL */
  logic owner_line_valid_q [MAX_OUTSTANDING];
  logic [LINE_BYTES*8-1:0] owner_line_q [MAX_OUTSTANDING];
  logic [ADDR_WIDTH-1:0] owner_line_pa_q [MAX_OUTSTANDING];
  /* verilator lint_on UNUSEDSIGNAL */
  logic rsp_selected_q, rsp2_selected_q;
  logic [OWNER_W-1:0] rsp_slot_q, rsp2_slot_q;
  logic [OWNER_W-1:0] cbo_owner_q;
  logic inv_pending_q;
  logic [ADDR_WIDTH-1:0] inv_addr_q;
  logic snoop_inv_pending_q;
  logic [ADDR_WIDTH-1:0] snoop_inv_addr_q;
  logic snoop_flush_all_q;
  logic snoop_flush_ack_q;
  logic inv_src_snoop_q;
  logic flush_src_snoop_q;
  logic kill_c;
  logic owners_live_c, serial_live_c, duplicate_id_c, duplicate_id2_c;
  logic owner_free_c, owner_free2_c;
  logic [OWNER_W-1:0] free_slot_c, free_slot2_c, alloc2_slot_c;
  logic rsp_available_c, rsp2_available_c;
  logic [OWNER_W-1:0] rsp_next_c, rsp_next2_c;
  logic cache_owner_found_c, cache_owner2_found_c, bypass_owner_found_c;
  logic [OWNER_W-1:0] cache_owner_c, cache_owner2_c, bypass_owner_c;
  logic admission_c, admission2_c, serialized_c, direct_bypass_c;
  logic cacheable2_c, cache2_offer_c, cpu_accept2_c;

  generate
    if ((MAX_OUTSTANDING < 1) || (MAX_OUTSTANDING > (2 ** ID_W)) ||
        (IS_FETCH && (MAX_OUTSTANDING != 1))) begin : g_bad_owners
      mosaic_l1_cache_path_owner_contract_violation u_owners ();
    end
  endgenerate
  logic [31:0]           cpu_txn_r;
  logic [31:0]           mem_beat_r;
  logic [31:0]           line_txn_r;
  logic [31:0]           bypass_txn_r;

  // The request classification, declared before the cache instance because the
  // cache's port connections read part of it.
  logic cacheable_c;
  logic bypass_offer_c;
  logic cache_offer_c;
  logic req_block_c;
  logic flush_pending_c;

  // ------------------------------------------------- cache-block operations
  // Zicbom/Zicboz (I-093). The endpoint presents a CBO on the CPU port with the
  // operation in the request's `size` field (4..7), because `mem_req_t` is the
  // frozen interface and a CBO has no access size of its own. It is *not* a
  // load and not a store: it never takes the cache's CPU port (which is
  // word-granular and byte-strobed) and it never bypasses to memory as a
  // strobed beat. It goes to the cache's own CBO port, which performs it on the
  // block -- and the cache instance exists whether or not `en_i` is set, so a
  // machine with the L1 switched off still performs cbo.zero (management
  // operations are no-ops there, which is architecturally correct: no copy
  // exists). `cbo_done` is answered with a normal, non-faulting response.
  localparam logic [1:0] CBO_INVAL = 2'd0;
  localparam logic [1:0] CBO_CLEAN = 2'd1;
  localparam logic [1:0] CBO_FLUSH = 2'd2;
  localparam logic [1:0] CBO_ZERO  = 2'd3;

  logic                    cbo_req_c;
  logic [1:0]              cbo_op_c;
  logic                    cbo_offer_c;
  logic                    cbo_sent_q;
  logic                    cbo_ack_q;
  logic                    cbo_ext_pend_q;
  logic [1:0]              cbo_op_q;
  logic [63:0]             cbo_addr_q;
  logic                    cache_cbo_valid;
  logic                    cache_cbo_ready;
  logic [1:0]              cache_cbo_op;
  logic [63:0]             cache_cbo_addr;
  logic                    cache_cbo_done;

  // ------------------------------------------------------- cache and bridge
  logic                    cache_cpu_req_valid;
  logic                    cache_cpu_req_ready;
  logic                    cache_cpu_resp_valid;
  logic [CPU_DATA_WIDTH-1:0] cache_cpu_resp_rdata;
  logic                    cache_cpu_resp_fault;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                    cache_cpu_resp_line_valid;
  logic [LINE_BITS-1:0]    cache_cpu_resp_line;
  logic [ADDR_WIDTH-1:0]   cache_cpu_resp_line_pa;
  logic [WAY_BITS-1:0]     cache_cpu_resp_line_way;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [ID_W-1:0]          cache_cpu_resp_id;
  logic [EPOCH_W-1:0]       cache_cpu_resp_epoch;
  logic                    cache2_cpu_req_valid;
  logic                    cache2_cpu_req_ready;
  logic                    cache2_cpu_resp_valid;
  logic [CPU_DATA_WIDTH-1:0] cache2_cpu_resp_rdata;
  logic                    cache2_cpu_resp_fault;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                    cache2_cpu_resp_line_valid;
  logic [LINE_BITS-1:0]    cache2_cpu_resp_line;
  logic [ADDR_WIDTH-1:0]   cache2_cpu_resp_line_pa;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [ID_W-1:0]          cache2_cpu_resp_id;
  logic [EPOCH_W-1:0]       cache2_cpu_resp_epoch;
  logic                    cache_mem_req_valid;
  logic                    cache_mem_req_we;
  logic [ADDR_WIDTH-1:0]   cache_mem_req_addr;
  logic [LINE_BITS-1:0]    cache_mem_req_wdata;
  logic                    cache_mem_req_ready;
  logic                    cache_mem_resp_valid;
  logic [LINE_BITS-1:0]    cache_mem_resp_rdata;
  logic                    cache_mem_resp_fault;
  logic                    cache_flush_valid;
  logic                    cache_flush_ready;
  logic                    cache_flush_done;
  logic                    bridge_mem_req_valid;
  logic                    bridge_mem_busy;
  mosaic_uop_pkg::mem_req_t bridge_mem_req;
  logic                    bridge_mem_resp_valid;
  logic                    bridge_line_req_ready;
  // The line path's origin identity and cancellation (I-060/QoS): declared
  // here, driven by the locality path, consumed by the bridge; the bridge's
  // beat-side identity (`bridge_mem_pf`/`bridge_mem_tag`) is what leaves on
  // the memory service port.
  logic                    loc_line_req_pf;
  logic [7:0]              loc_line_req_tag;
  logic                    loc_line_cancel_valid;
  logic [7:0]              loc_line_cancel_tag;
  logic                    bridge_mem_pf;
  logic [7:0]              bridge_mem_tag;

  // The cache's line port is the locality path's port; the locality path's
  // memory-side port is the bridge's. `loc_*` names the segment between them.
  logic                    loc_line_req_valid;
  logic                    loc_line_req_ready;
  logic                    loc_line_req_we;
  logic [ADDR_WIDTH-1:0]   loc_line_req_addr;
  logic [LINE_BITS-1:0]    loc_line_req_wdata;
  logic                    loc_line_rsp_valid;
  logic [LINE_BITS-1:0]    loc_line_rsp_rdata;
  logic                    loc_line_rsp_fault;

  // Match each delayed line request to its accepted owner's locality context.
  // Coalesced load waiters share a line; the first live owner supplies the
  // translation/permission class captured for that refill, not the newest CPU
  // request. Writebacks and management operations never masquerade as loads.
  logic cpu_accept_c;
  logic line_owner_found_c;
  logic lat_is_load_c, lat_llb_c, lat_pf_c;
  logic [26:0] lat_vpn_c;
  logic [15:0] lat_asid_c;
  logic [3:0] lat_perms_c;
  logic [63:0] lat_pc_c;
  logic [1:0] lat_pf_thresh_c;

  /* verilator lint_off PINCONNECTEMPTY */
  generate
    if (IS_FETCH) begin : g_icache
      // The L1I is I-043's verified non-blocking read L1 (`mosaic_mshr`) itself.
      // It keeps an outstanding-miss table of MSHR_ENTRIES entries, coalesces a
      // second request to a line already being fetched, and matches a refill to
      // its entry by the line address rather than by arrival order. The line
      // adapter this wrapper hands it is single-outstanding, so the read in
      // flight is the one last issued; its address is latched and replayed as
      // the response identity (which is what the MSHR matches on).
      logic                      mshr_req_ready;
      logic                      mshr_rsp_valid;
      logic [CPU_DATA_WIDTH-1:0] mshr_rsp_rdata;
      logic                      mshr_rsp_fault;
      logic                      mshr_rsp_line_valid;
      logic [LINE_BITS-1:0]      mshr_rsp_line;
      logic [WAY_BITS-1:0]       mshr_rsp_line_way;
      logic                      mshr_mem_req_valid;
      logic [ADDR_WIDTH-1:0]     mshr_mem_req_addr;
      logic [WAY_BITS-1:0]       mshr_mem_req_way;
      logic                      mshr_mem_req_ready;
      logic [ADDR_WIDTH-1:0]     mshr_rd_addr_q;
      logic [WAY_BITS-1:0]       mshr_rd_way_q;
      logic [2:0]                ic_rx_beat_q;
      logic [63:0]               ic_rx_lo64_q;
      logic                      ic_rx_fault_q;
      logic                      mshr_inv_hit_valid;
      logic [INDEX_BITS-1:0]     mshr_inv_hit_set;
      logic [WAY_BITS-1:0]       mshr_inv_hit_way;
      logic                      mshr_flush_ready;
      logic                      mshr_flush_done;
      logic                      mshr_inv_ready;
      logic                      mshr_inv_done;

      assign cache_cpu_req_ready       = mshr_req_ready;
      assign cache_cpu_resp_valid      = mshr_rsp_valid;
      assign cache_cpu_resp_rdata      = mshr_rsp_rdata;
      assign cache_cpu_resp_fault      = mshr_rsp_fault;
      assign cache_cpu_resp_line_valid = mshr_rsp_line_valid;
      assign cache_cpu_resp_line       = mshr_rsp_line;
      assign cache_cpu_resp_line_way   = mshr_rsp_line_way;
      assign cache_cpu_resp_line_pa    = {ADDR_WIDTH{1'b0}};
      assign cache2_cpu_req_ready      = 1'b0;
      assign cache2_cpu_resp_valid     = 1'b0;
      assign cache2_cpu_resp_rdata     = {CPU_DATA_WIDTH{1'b0}};
      assign cache2_cpu_resp_fault     = 1'b0;
      assign cache2_cpu_resp_id        = {ID_W{1'b0}};
      assign cache2_cpu_resp_epoch     = {EPOCH_W{1'b0}};
      assign cache2_cpu_resp_line_valid= 1'b0;
      assign cache2_cpu_resp_line      = {LINE_BITS{1'b0}};
      assign cache2_cpu_resp_line_pa   = {ADDR_WIDTH{1'b0}};
      assign o_st_wr_valid             = 1'b0;
      assign o_st_wr_pa                = {ADDR_WIDTH{1'b0}};
      assign o_st_wr_all               = 1'b0;
      assign o_evict_valid             = 1'b0;
      assign o_evict_pa                = {ADDR_WIDTH{1'b0}};
      always_comb begin : ic_resp_epoch_comb
        logic epoch_found_v;
        epoch_found_v = 1'b0;
        cache_cpu_resp_epoch = owner_epoch_q[0];
        for (int p = 0; p < MAX_OUTSTANDING; p++) begin
          if (!epoch_found_v && owner_valid_q[p] && owner_cached_q[p] &&
              !owner_rsp_q[p] && (owner_id_q[p] == cache_cpu_resp_id)) begin
            epoch_found_v = 1'b1;
            cache_cpu_resp_epoch = owner_epoch_q[p];
          end
        end
      end

      assign cache_mem_req_valid  = mshr_mem_req_valid;
      assign cache_mem_req_we     = 1'b0;
      assign cache_mem_req_addr   = mshr_mem_req_addr;
      assign cache_mem_req_wdata  = {LINE_BITS{1'b0}};
      assign mshr_mem_req_ready   = cache_mem_req_ready;

      always_ff @(posedge clk) begin
        if (rst) begin
          mshr_rd_addr_q <= '0;
          mshr_rd_way_q  <= '0;
          ic_rx_beat_q   <= 3'd0;
          ic_rx_lo64_q   <= 64'd0;
          ic_rx_fault_q  <= 1'b0;
        end else begin
          if (mshr_mem_req_valid && mshr_mem_req_ready) begin
            mshr_rd_addr_q <= mshr_mem_req_addr;
            mshr_rd_way_q  <= mshr_mem_req_way;
            ic_rx_beat_q   <= 3'd0;
            ic_rx_fault_q  <= 1'b0;
          end else if (bridge_mem_resp_valid) begin
            if (!ic_rx_beat_q[0]) begin
              ic_rx_lo64_q <= mem_rsp_i.rdata;
            end
            ic_rx_fault_q <= ic_rx_fault_q | mem_rsp_i.fault;
            ic_rx_beat_q  <= ic_rx_beat_q + 3'd1;
          end
        end
      end

      // Stream 4x 128-bit L2->L1I refill beats (pairing 8x 64-bit beats) into
      // u_bndry_predec; suppress beat 3 on any memory fault so faulting lines never commit.
      assign o_ic_refill_beat_valid = bridge_mem_resp_valid && ic_rx_beat_q[0] &&
                                      !((ic_rx_beat_q[2:1] == 2'd3) && (ic_rx_fault_q || mem_rsp_i.fault));
      assign o_ic_refill_beat_idx   = ic_rx_beat_q[2:1];
      assign o_ic_refill_line_idx   = {mshr_rd_way_q,
                                       mshr_rd_addr_q[OFFSET_BITS + INDEX_BITS - 1 : OFFSET_BITS]};
      assign o_ic_refill_beat_data  = {mem_rsp_i.rdata, ic_rx_lo64_q};
      assign o_ic_inv_hit_valid     = mshr_inv_hit_valid;
      assign o_ic_inv_hit_line_idx  = {mshr_inv_hit_way, mshr_inv_hit_set};

      assign cache_flush_ready    = mshr_flush_ready;
      assign cache_flush_done     = mshr_flush_done;
      // W4 v2.7.1: Single-line L1I invalidation routes through S_INV -> u_mshr.inv_valid_i.
      // Zicbom/Zicboz CBO ops never reach the instruction side (cbo_req_c gated by !IS_FETCH).
      assign cache_cbo_ready      = mshr_inv_ready;
      assign cache_cbo_done       = mshr_inv_done;
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_cbo;
      assign unused_cbo = (^cache_cbo_op) ^ coh_cmo_ready_i;
      /* verilator lint_on UNUSEDSIGNAL */
      // A read-only cache never writes back, and an instruction cache has no
      // store path: nothing drives these here.
      assign o_writeback          = 1'b0;
      assign dbg_dirty_o          = 1'b0;

      mosaic_mshr #(
        .CPU_DATA_WIDTH      (CPU_DATA_WIDTH),
        .LINE_BYTES          (LINE_BYTES),
        .SETS                (SETS),
        .WAYS                (WAYS),
        .ADDR_WIDTH          (ADDR_WIDTH),
        .MSHR_ENTRIES        (MSHR_ENTRIES),
        .ID_WIDTH            (ID_W),
        .SYNC_TAG_EN         (1'b1),
        .L1_REG_DOUT_EN      (L1_REG_DOUT_EN),
        .USE_ICS55_HARD_SRAM (USE_ICS55_HARD_SRAM)
      ) u_mshr (
        .clk            (clk),
        .rst            (rst),
        .req_valid      (cache_cpu_req_valid),
        .req_addr       (cpu_req_i.addr),
        .req_id         (cpu_req_id_i),
        .req_ready      (mshr_req_ready),
        .cancel_valid   (1'b0),
        .cancel_id      ({ID_W{1'b0}}),
        .resp_valid     (mshr_rsp_valid),
        .resp_id        (cache_cpu_resp_id),
        .resp_rdata     (mshr_rsp_rdata),
        .resp_fault     (mshr_rsp_fault),
        .resp_line_valid_o (mshr_rsp_line_valid),
        .resp_line_o    (mshr_rsp_line),
        .resp_line_way_o(mshr_rsp_line_way),
        .mem_req_valid  (mshr_mem_req_valid),
        .mem_req_addr   (mshr_mem_req_addr),
        .mem_req_way_o  (mshr_mem_req_way),
        .mem_req_ready  (mshr_mem_req_ready),
        .mem_resp_valid (cache_mem_resp_valid),
        .mem_resp_addr  (mshr_rd_addr_q),
        .mem_resp_rdata (cache_mem_resp_rdata),
        .mem_resp_fault (cache_mem_resp_fault),
        .flush_valid    (cache_flush_valid),
        .flush_ready    (mshr_flush_ready),
        .flush_done     (mshr_flush_done),
        .flush_busy     (),
        .inv_valid_i    (cache_cbo_valid && (state == S_INV)),
        .inv_addr_i     (cache_cbo_addr),
        .inv_ready_o    (mshr_inv_ready),
        .inv_done_o     (mshr_inv_done),
        .dbg_index      (dbg_index_i),
        .dbg_way        ({WAY_BITS{1'b0}}),
        .dbg_valid      (dbg_valid_o),
        .dbg_tag        (),
        .dbg_data       (),
        .dbg_outstanding(),
        .dbg_waiters    (),
        .ev_hit         (o_hit),
        .ev_miss        (o_miss),
        .ev_coalesce    (),
        .ev_refill      (o_refill),
        .ev_fault       (o_fault),
        .ev_cancel      (),
        .ev_drop        (),
        .install_valid_o(),
        .install_set_o  (),
        .install_way_o  (),
        .inv_hit_valid_o(mshr_inv_hit_valid),
        .inv_hit_set_o  (mshr_inv_hit_set),
        .inv_hit_way_o  (mshr_inv_hit_way)
      );
    end else begin : g_dcache
      assign cache_cpu_resp_line_way = '0;
      assign o_ic_refill_beat_valid  = 1'b0;
      assign o_ic_refill_beat_idx    = 2'd0;
      assign o_ic_refill_line_idx    = '0;
      assign o_ic_refill_beat_data   = 128'd0;
      assign o_ic_inv_hit_valid      = 1'b0;
      assign o_ic_inv_hit_line_idx   = '0;
      mosaic_cache #(
        .CPU_DATA_WIDTH      (CPU_DATA_WIDTH),
        .LINE_BYTES          (LINE_BYTES),
        .SETS                (SETS),
        .WAYS                (WAYS),
        .ADDR_WIDTH          (ADDR_WIDTH),
        .READ_ONLY           (1'b0),
        .MSHR_ENTRIES        (MSHR_ENTRIES),
        .ID_WIDTH            (ID_W),
        .EPOCH_WIDTH         (EPOCH_W),
        .NB_MSHR_EN          (NB_L1D_EN),
        .DUAL_BANK_EN        (DUAL_BANK_EN),
        .USE_ICS55_HARD_SRAM (USE_ICS55_HARD_SRAM)
      ) u_cache (
        .clk            (clk),
        .rst            (rst),
        .cpu_req_valid  (cache_cpu_req_valid),
        .cpu_req_we     (cpu_req_i.we),
        .cpu_req_addr   (cpu_req_i.addr),
        .cpu_req_wdata  (cpu_req_i.wdata),
        .cpu_req_wmask  (cpu_req_i.wstrb),
        .cpu_req_id_i   (cpu_req_id_i),
        .cpu_req_epoch_i(cpu_req_epoch_i),
        .cpu_req_ready  (cache_cpu_req_ready),
        .cpu_resp_valid (cache_cpu_resp_valid),
        .cpu_resp_rdata (cache_cpu_resp_rdata),
        .cpu_resp_fault (cache_cpu_resp_fault),
        .cpu_resp_id_o  (cache_cpu_resp_id),
        .cpu_resp_epoch_o(cache_cpu_resp_epoch),
        .mem_req_valid  (cache_mem_req_valid),
        .mem_req_we     (cache_mem_req_we),
        .mem_req_addr   (cache_mem_req_addr),
        .mem_req_wdata  (cache_mem_req_wdata),
        .mem_req_ready  (cache_mem_req_ready),
        .mem_resp_valid (cache_mem_resp_valid),
        .mem_resp_rdata (cache_mem_resp_rdata),
        .mem_resp_fault (cache_mem_resp_fault),
        .flush_valid    (cache_flush_valid),
        .flush_ready    (cache_flush_ready),
        .flush_done     (cache_flush_done),
        .flush_busy     (),
        .inv_valid      (1'b0),
        .inv_addr       ({ADDR_WIDTH{1'b0}}),
        // Zicbom/Zicboz (I-093): the cache-block operation port. A CBO is
        // offered here whether or not `en_i` is set: the cache instance is what
        // knows the arrays, and with the L1 switched off it simply never holds
        // a line, so a management operation finds nothing to do and cbo.zero
        // writes its block of zeros to memory.
        .cbo_valid      (cache_cbo_valid),
        .cbo_ready      (cache_cbo_ready),
        .cbo_op         (cache_cbo_op),
        .cbo_addr       (cache_cbo_addr),
        .cbo_done       (cache_cbo_done),
        .dbg_index      (dbg_index_i),
        .dbg_way        ({WAY_BITS{1'b0}}),
        .dbg_valid      (dbg_valid_o),
        .dbg_dirty      (dbg_dirty_o),
        .dbg_tag        (),
        .dbg_data       (),
        .ev_hit         (o_hit),
        .ev_miss        (o_miss),
        .ev_coalesce    (),
        .ev_refill      (o_refill),
        .ev_writeback   (o_writeback),
        .ev_fault       (o_fault),
        .cpu_resp_line_valid_o (cache_cpu_resp_line_valid),
        .cpu_resp_line_o       (cache_cpu_resp_line),
        .cpu_resp_line_pa_o    (cache_cpu_resp_line_pa),
        .ev_evict_o            (o_evict_valid),
        .ev_evict_pa_o         (o_evict_pa),
        .o_outstanding  (),
        .nb_pipe_en_i   (NB_L1D_EN && !loc_llb_en_i && !loc_pf_en_i),
        .cpu_req2_valid (cache2_cpu_req_valid),
        .cpu_req2_addr  (cpu_req2_i.addr),
        .cpu_req2_id_i  (cpu_req2_id_i),
        .cpu_req2_epoch_i(cpu_req2_epoch_i),
        .cpu_req2_hit_only_i(cpu_req2_hit_only_i),
        .cpu_req2_ready (cache2_cpu_req_ready),
        .cpu_resp2_valid(cache2_cpu_resp_valid),
        .cpu_resp2_rdata(cache2_cpu_resp_rdata),
        .cpu_resp2_fault(cache2_cpu_resp_fault),
        .cpu_resp2_id_o (cache2_cpu_resp_id),
        .cpu_resp2_epoch_o(cache2_cpu_resp_epoch),
        .cpu_resp2_line_valid_o(cache2_cpu_resp_line_valid),
        .cpu_resp2_line_o      (cache2_cpu_resp_line),
        .cpu_resp2_line_pa_o   (cache2_cpu_resp_line_pa),
        .snoop_valid_i  (loc_inv_snoop_valid_i),
        .snoop_addr_i   (loc_inv_snoop_pa_i),
        .snoop_all_i    (loc_inv_snoop_all_i),
        .o_st_wr_valid  (o_st_wr_valid),
        .o_st_wr_pa     (o_st_wr_pa),
        .o_st_wr_all    (o_st_wr_all)
      );
    end
  endgenerate
  /* verilator lint_on PINCONNECTEMPTY */

  // Wave 25.5 Fix 2: MSHR_ENTRIES > 2 data-side L1D gets an inline N-slot
  // (min(MSHR_ENTRIES, 8)) in-order pipelined line bridge (zero new module ports ->
  // 100% slang-tidy [EnforcePortPrefix] & zero-$div/$mod/$dlatch clean); every
  // other configuration keeps canonical `mosaic_cache_line_bridge` untouched.
  localparam bit L1P_MLP_BRIDGE_EN = PIPE_BRIDGE_EN && !IS_FETCH && (MSHR_ENTRIES > 2);
  localparam int L1P_MLP_SLOTS     = (MSHR_ENTRIES >= 8) ? 8 : MSHR_ENTRIES;
  if (L1P_MLP_BRIDGE_EN) begin : g_mlp_bridge
    localparam int BR_BEATS = LINE_BYTES >> 3;
    localparam int CNT_W    = (BR_BEATS <= 1) ? 1 : $clog2(BR_BEATS);
    localparam int SLOT_W   = (L1P_MLP_SLOTS <= 1) ? 1 : $clog2(L1P_MLP_SLOTS);
    localparam int SCNT_W   = $clog2(L1P_MLP_SLOTS + 1);
    localparam int MAXB     = L1P_MLP_SLOTS * BR_BEATS;
    localparam int BIF_W    = $clog2(MAXB + 1);

    wire mlp_line_req_valid_c = loc_line_req_valid && !bypass_offer_c && !bypass_owner_found_c;
    wire mlp_mem_req_ready_c  = mem_req_ready_i && !bypass_offer_c;
    wire mlp_pipe_en_c        = PIPE_BRIDGE_EN && !IS_FETCH && !loc_llb_en_i && !loc_pf_en_i;

    logic [LINE_BITS-1:0]  slot_wdata_q [L1P_MLP_SLOTS];
    logic [LINE_BITS-1:0]  slot_rdata_q [L1P_MLP_SLOTS];
    logic [LINE_BITS-1:0]  rsp_rdata_q;

    logic                  slot_valid_q   [L1P_MLP_SLOTS];
    logic                  slot_we_q      [L1P_MLP_SLOTS];
    logic [ADDR_WIDTH-1:0] slot_addr_q    [L1P_MLP_SLOTS];
    logic                  slot_pf_q      [L1P_MLP_SLOTS];
    logic [7:0]            slot_tag_q     [L1P_MLP_SLOTS];
    logic                  slot_tx_done_q [L1P_MLP_SLOTS];
    logic                  slot_fault_q   [L1P_MLP_SLOTS];
    logic                  slot_abort_q   [L1P_MLP_SLOTS];
    logic [CNT_W:0]        slot_tx_sent_q [L1P_MLP_SLOTS];

    logic [SLOT_W-1:0]     alloc_ptr_q, tx_ptr_q, rx_ptr_q;
    logic [CNT_W-1:0]      tx_beat_q, rx_beat_q;
    logic [SCNT_W-1:0]     slot_cnt_q;
    logic [BIF_W-1:0]      beats_inflight_q;
    logic                  rsp_valid_q, rsp_fault_q;

    wire [SCNT_W-1:0] max_slots_c = mlp_pipe_en_c ? SCNT_W'(L1P_MLP_SLOTS) : SCNT_W'(1);
    assign bridge_line_req_ready  = (slot_cnt_q < max_slots_c) && !rsp_valid_q;
    assign bridge_mem_busy        = (slot_cnt_q != '0) || (beats_inflight_q != '0) || rsp_valid_q;
    assign loc_line_rsp_valid     = rsp_valid_q;
    assign loc_line_rsp_rdata     = rsp_rdata_q;
    assign loc_line_rsp_fault     = rsp_fault_q;

    wire tx_cancel_now_c = loc_line_cancel_valid && slot_valid_q[tx_ptr_q] &&
                           slot_pf_q[tx_ptr_q] && (slot_tag_q[tx_ptr_q] == loc_line_cancel_tag);
    wire rx_cancel_now_c = loc_line_cancel_valid && slot_valid_q[rx_ptr_q] &&
                           slot_pf_q[rx_ptr_q] && (slot_tag_q[rx_ptr_q] == loc_line_cancel_tag);
    wire tx_can_issue_c  = slot_valid_q[tx_ptr_q] && !slot_tx_done_q[tx_ptr_q] &&
                           !slot_abort_q[tx_ptr_q] && !tx_cancel_now_c &&
                           (mlp_pipe_en_c ? (beats_inflight_q < BIF_W'(MAXB))
                                          : (beats_inflight_q == '0));

    assign bridge_mem_req_valid = tx_can_issue_c;
    assign bridge_mem_pf        = slot_valid_q[tx_ptr_q] ? slot_pf_q[tx_ptr_q] : 1'b0;
    assign bridge_mem_tag       = slot_valid_q[tx_ptr_q] ? slot_tag_q[tx_ptr_q] : 8'd0;

    always_comb begin : comb_mlp_bridge_req
      bridge_mem_req.we     = slot_we_q[tx_ptr_q];
      bridge_mem_req.addr   = slot_addr_q[tx_ptr_q] + {61'd0, tx_beat_q} * ADDR_WIDTH'(8);
      bridge_mem_req.size   = mosaic_pkg::SZ_DBL;
      bridge_mem_req.wstrb  = slot_we_q[tx_ptr_q] ? 8'hff : 8'h00;
      bridge_mem_req.wdata  = slot_we_q[tx_ptr_q] ? slot_wdata_q[tx_ptr_q][tx_beat_q*64 +: 64] : 64'h0;
      bridge_mem_req.amo    = 1'b0;
      bridge_mem_req.amo_op = mosaic_pkg::AMO_ADD;
      bridge_mem_req.aq     = 1'b0;
      bridge_mem_req.rl     = 1'b0;
    end

    wire line_acc_c = mlp_line_req_valid_c && bridge_line_req_ready;
    wire beat_tx_c  = bridge_mem_req_valid && mlp_mem_req_ready_c;
    wire beat_rx_c  = bridge_mem_resp_valid && (beats_inflight_q != '0) && slot_valid_q[rx_ptr_q];

    always_ff @(posedge clk) begin : ff_mlp_bridge_data
      if (line_acc_c) begin
        slot_wdata_q[alloc_ptr_q] <= loc_line_req_wdata;
      end
      if (beat_rx_c && !slot_we_q[rx_ptr_q]) begin
        slot_rdata_q[rx_ptr_q][rx_beat_q*64 +: 64] <= mem_rsp_i.rdata;
        if ((rx_beat_q == CNT_W'(BR_BEATS - 1)) && !(slot_abort_q[rx_ptr_q] || rx_cancel_now_c)) begin
          rsp_rdata_q <= {mem_rsp_i.rdata, slot_rdata_q[rx_ptr_q][LINE_BITS-65:0]};
        end
      end
    end

    always_ff @(posedge clk) begin : ff_mlp_bridge_ctl
      if (rst) begin
        for (int s = 0; s < L1P_MLP_SLOTS; s++) begin
          slot_valid_q[s]   <= 1'b0;
          slot_we_q[s]      <= 1'b0;
          slot_addr_q[s]    <= '0;
          slot_pf_q[s]      <= 1'b0;
          slot_tag_q[s]     <= 8'd0;
          slot_tx_done_q[s] <= 1'b0;
          slot_fault_q[s]   <= 1'b0;
          slot_abort_q[s]   <= 1'b0;
          slot_tx_sent_q[s] <= '0;
        end
        alloc_ptr_q      <= '0;
        tx_ptr_q         <= '0;
        rx_ptr_q         <= '0;
        tx_beat_q        <= '0;
        rx_beat_q        <= '0;
        slot_cnt_q       <= '0;
        beats_inflight_q <= '0;
        rsp_valid_q      <= 1'b0;
        rsp_fault_q      <= 1'b0;
      end else begin
        logic slot_pop_v, slot_drop_no_tx_v;
        slot_pop_v        = 1'b0;
        slot_drop_no_tx_v = 1'b0;
        rsp_valid_q       <= 1'b0;

        if (tx_cancel_now_c && !slot_abort_q[tx_ptr_q]) begin
          if (slot_tx_sent_q[tx_ptr_q] == '0) begin
            slot_valid_q[tx_ptr_q] <= 1'b0;
            tx_ptr_q               <= (tx_ptr_q == SLOT_W'(L1P_MLP_SLOTS - 1)) ? '0 : (tx_ptr_q + SLOT_W'(1));
            tx_beat_q              <= '0;
            if (rx_ptr_q == tx_ptr_q) begin
              rx_ptr_q  <= (rx_ptr_q == SLOT_W'(L1P_MLP_SLOTS - 1)) ? '0 : (rx_ptr_q + SLOT_W'(1));
              rx_beat_q <= '0;
            end
            slot_drop_no_tx_v = 1'b1;
          end else begin
            slot_abort_q[tx_ptr_q]   <= 1'b1;
            slot_tx_done_q[tx_ptr_q] <= 1'b1;
            tx_ptr_q                 <= (tx_ptr_q == SLOT_W'(L1P_MLP_SLOTS - 1)) ? '0 : (tx_ptr_q + SLOT_W'(1));
            tx_beat_q                <= '0;
          end
        end

        if (line_acc_c) begin
          slot_valid_q[alloc_ptr_q]   <= 1'b1;
          slot_we_q[alloc_ptr_q]      <= loc_line_req_we;
          slot_addr_q[alloc_ptr_q]    <= loc_line_req_addr;
          slot_pf_q[alloc_ptr_q]      <= loc_line_req_pf && !loc_line_req_we;
          slot_tag_q[alloc_ptr_q]     <= loc_line_req_we ? 8'd0 : loc_line_req_tag;
          slot_tx_done_q[alloc_ptr_q] <= 1'b0;
          slot_fault_q[alloc_ptr_q]   <= 1'b0;
          slot_abort_q[alloc_ptr_q]   <= 1'b0;
          slot_tx_sent_q[alloc_ptr_q] <= '0;
          alloc_ptr_q                 <= (alloc_ptr_q == SLOT_W'(L1P_MLP_SLOTS - 1)) ? '0 : (alloc_ptr_q + SLOT_W'(1));
        end

        if (beat_tx_c) begin
          slot_tx_sent_q[tx_ptr_q] <= slot_tx_sent_q[tx_ptr_q] + (CNT_W+1)'(1);
          if (tx_beat_q == CNT_W'(BR_BEATS - 1)) begin
            slot_tx_done_q[tx_ptr_q] <= 1'b1;
            tx_beat_q                <= '0;
            tx_ptr_q                 <= (tx_ptr_q == SLOT_W'(L1P_MLP_SLOTS - 1)) ? '0 : (tx_ptr_q + SLOT_W'(1));
          end else begin
            tx_beat_q <= tx_beat_q + CNT_W'(1);
          end
        end

        if (beat_rx_c) begin
          logic aborted_v;
          logic [CNT_W:0] rx_next_cnt_v;
          aborted_v     = slot_abort_q[rx_ptr_q] || rx_cancel_now_c;
          rx_next_cnt_v = {1'b0, rx_beat_q} + (CNT_W+1)'(1);
          if (mem_rsp_i.fault && !slot_we_q[rx_ptr_q]) begin
            slot_fault_q[rx_ptr_q] <= 1'b1;
          end
          if (aborted_v) begin
            slot_abort_q[rx_ptr_q] <= 1'b1;
            if (rx_next_cnt_v >= slot_tx_sent_q[rx_ptr_q]) begin
              slot_valid_q[rx_ptr_q] <= 1'b0;
              rx_beat_q              <= '0;
              rx_ptr_q               <= (rx_ptr_q == SLOT_W'(L1P_MLP_SLOTS - 1)) ? '0 : (rx_ptr_q + SLOT_W'(1));
              slot_pop_v             = 1'b1;
            end else begin
              rx_beat_q <= rx_beat_q + CNT_W'(1);
            end
          end else if (rx_beat_q == CNT_W'(BR_BEATS - 1)) begin
            slot_valid_q[rx_ptr_q] <= 1'b0;
            rx_beat_q              <= '0;
            rx_ptr_q               <= (rx_ptr_q == SLOT_W'(L1P_MLP_SLOTS - 1)) ? '0 : (rx_ptr_q + SLOT_W'(1));
            slot_pop_v             = 1'b1;
            if (!slot_we_q[rx_ptr_q]) begin
              rsp_valid_q <= 1'b1;
              rsp_fault_q <= slot_fault_q[rx_ptr_q] || mem_rsp_i.fault;
            end
          end else begin
            rx_beat_q <= rx_beat_q + CNT_W'(1);
          end
        end

        beats_inflight_q <= beats_inflight_q + BIF_W'(beat_tx_c) - BIF_W'(beat_rx_c);
        slot_cnt_q       <= slot_cnt_q + SCNT_W'(line_acc_c) - SCNT_W'(slot_pop_v)
                                       - SCNT_W'(slot_drop_no_tx_v);
      end
    end
  end else begin : g_std_bridge
    mosaic_cache_line_bridge #(
      .LINE_BYTES     (LINE_BYTES),
      .ADDR_WIDTH     (ADDR_WIDTH),
      .PIPE_BRIDGE_EN (PIPE_BRIDGE_EN && !IS_FETCH)
    ) u_bridge (
    .clk             (clk),
    .rst             (rst),
    .line_req_valid  (loc_line_req_valid && !bypass_offer_c && !bypass_owner_found_c),
    .line_req_ready  (bridge_line_req_ready),
    .line_req_we     (loc_line_req_we),
    .line_req_addr   (loc_line_req_addr),
    .line_req_wdata  (loc_line_req_wdata),
    .line_req_pf_i   (loc_line_req_pf),
    .line_req_tag_i  (loc_line_req_tag),
    .line_cancel_valid_i (loc_line_cancel_valid),
    .line_cancel_tag_i   (loc_line_cancel_tag),
    .line_rsp_valid  (loc_line_rsp_valid),
    .line_rsp_rdata  (loc_line_rsp_rdata),
    .line_rsp_fault  (loc_line_rsp_fault),
    .mem_req_valid   (bridge_mem_req_valid),
    .mem_req_ready   (mem_req_ready_i && !bypass_offer_c),
    .mem_req         (bridge_mem_req),
    .mem_pf_o        (bridge_mem_pf),
    .mem_tag_o       (bridge_mem_tag),
    .mem_rsp_valid   (bridge_mem_resp_valid),
    .mem_rsp         (mem_rsp_i),
    .o_busy          (bridge_mem_busy),
    .pipe_en_i       (PIPE_BRIDGE_EN && !IS_FETCH && !loc_llb_en_i && !loc_pf_en_i)
    );
  end
  assign loc_line_req_ready = bridge_line_req_ready && !bypass_offer_c && !bypass_owner_found_c;

  // ------------------------------------------------------------ the locality
  // The line port runs through mosaic_locality_path on *both* sides. On the
  // instruction side the two switches are tied low through `IS_FETCH`, a
  // constant, so the structures are inert there -- the fetch side is a straight
  // wire in time as well as in function, because with both enables low every
  // expression below reduces to the bridge's own handshake.
  mosaic_locality_path #(
    .LINE_BYTES (LINE_BYTES),
    .ADDR_WIDTH (ADDR_WIDTH)
  ) u_locality (
    .clk                         (clk),
    .rst                         (rst),
    .llb_en_i                    (lat_llb_c && !IS_FETCH),
    .pf_en_i                     (lat_pf_c && !IS_FETCH),
    .pf_conf_thresh_i            (lat_pf_thresh_c),
    .cache_line_req_valid        (cache_mem_req_valid),
    .cache_line_req_ready        (cache_mem_req_ready),
    .cache_line_req_we           (cache_mem_req_we),
    .cache_line_req_addr         (cache_mem_req_addr),
    .cache_line_req_wdata        (cache_mem_req_wdata),
    .cache_line_rsp_valid        (cache_mem_resp_valid),
    .cache_line_rsp_rdata        (cache_mem_resp_rdata),
    .cache_line_rsp_fault        (cache_mem_resp_fault),
    .bridge_line_req_valid       (loc_line_req_valid),
    .bridge_line_req_ready       (loc_line_req_ready),
    .bridge_line_req_we          (loc_line_req_we),
    .bridge_line_req_addr        (loc_line_req_addr),
    .bridge_line_req_wdata       (loc_line_req_wdata),
    .bridge_line_rsp_valid       (loc_line_rsp_valid),
    .bridge_line_rsp_rdata       (loc_line_rsp_rdata),
    .bridge_line_rsp_fault       (loc_line_rsp_fault),
    .bridge_line_req_pf_o        (loc_line_req_pf),
    .bridge_line_req_tag_o       (loc_line_req_tag),
    .bridge_line_cancel_valid_o  (loc_line_cancel_valid),
    .bridge_line_cancel_tag_o    (loc_line_cancel_tag),
    .ctx_is_load_i               (lat_is_load_c),
    .ctx_vpn_i                   (lat_vpn_c),
    .ctx_asid_i                  (lat_asid_c),
    .ctx_perms_i                 (lat_perms_c),
    .ctx_pc_i                    (lat_pc_c),
    .inv_store_valid_i           (loc_inv_store_valid_i),
    .inv_store_pa_i              (loc_inv_store_pa_i),
    .inv_snoop_valid_i           (loc_inv_snoop_valid_i),
    .inv_snoop_pa_i              (loc_inv_snoop_pa_i),
    .inv_snoop_all_i             (loc_inv_snoop_all_i),
    .fence_valid_i               (loc_fence_valid_i),
    .fence_kind_i                (loc_fence_kind_i),
    .fence_vpn_i                 (loc_fence_vpn_i),
    .fence_has_vpn_i             (loc_fence_has_vpn_i),
    .fence_asid_i                (loc_fence_asid_i),
    .fence_has_asid_i            (loc_fence_has_asid_i),
    .ctx_flush_valid_i           (loc_ctx_flush_valid_i),
    .o_llb_hit_o                 (o_loc_llb_hit),
    .o_llb_miss_o                (o_loc_llb_miss),
    .o_llb_bypass_o              (o_loc_llb_bypass),
    .o_llb_fill_o                (o_loc_llb_fill),
    .o_llb_fill_refused_o        (o_loc_llb_fill_refused),
    .o_llb_inv_o                 (o_loc_llb_inv),
    .o_mem_line_o                (o_loc_mem_line),
    .o_pf_issued_o               (o_loc_pf_issued),
    .o_pf_useful_o               (o_loc_pf_useful),
    .o_pf_useless_o              (o_loc_pf_useless),
    .o_pf_late_o                 (o_loc_pf_late),
    .o_pf_cancelled_o            (o_loc_pf_cancelled),
    .o_pf_admitted_o             (o_loc_pf_admitted),
    .o_pf_fill_o                 (o_loc_pf_fill),
    .o_pf_fill_refused_o         (o_loc_pf_fill_refused),
    .o_pf_mem_o                  (o_loc_pf_mem)
  );

  assign cache_flush_valid = (state == S_FLUSH) && !flush_sent;
  assign kill_c = flush_i || loc_ctx_flush_valid_i;
  assign cpu_accept_c = cpu_req_valid_i && cpu_req_ready_o;
  assign cpu_accept2_c = DUAL_BANK_EN && !IS_FETCH && cpu_req2_valid_i && cpu_req2_ready_o;
  assign alloc2_slot_c = cpu_accept_c ? free_slot2_c : free_slot_c;

  always_comb begin
    owners_live_c = 1'b0;
    serial_live_c = 1'b0;
    duplicate_id_c = 1'b0;
    duplicate_id2_c = cpu_req_valid_i && (cpu_req_id_i == cpu_req2_id_i);
    owner_free_c = 1'b0;
    owner_free2_c = 1'b0;
    free_slot_c = '0;
    free_slot2_c = '0;
    rsp_available_c = 1'b0;
    rsp_next_c = '0;
    rsp2_available_c = 1'b0;
    rsp_next2_c = '0;
    cache_owner_found_c = 1'b0;
    cache_owner_c = '0;
    cache_owner2_found_c = 1'b0;
    cache_owner2_c = '0;
    bypass_owner_found_c = 1'b0;
    bypass_owner_c = '0;
    for (int p = 0; p < MAX_OUTSTANDING; p++) begin
      if (owner_valid_q[p]) begin
        owners_live_c = 1'b1;
        serial_live_c |= owner_serial_q[p];
        duplicate_id_c |= (owner_id_q[p] == cpu_req_id_i);
        duplicate_id2_c |= (owner_id_q[p] == cpu_req2_id_i);
        if (owner_rsp_q[p] &&
            !(NB_L1D_EN && !IS_FETCH && rsp2_selected_q && (rsp2_slot_q == OWNER_W'(p))) &&
            (!rsp_available_c ||
             (owner_killed_q[p] && !owner_killed_q[rsp_next_c]))) begin
          rsp_available_c = 1'b1;
          rsp_next_c = OWNER_W'(p);
        end
        if (!cache_owner_found_c && owner_cached_q[p] && !owner_rsp_q[p] &&
            owner_id_q[p] == cache_cpu_resp_id &&
            owner_epoch_q[p] == cache_cpu_resp_epoch) begin
          cache_owner_found_c = 1'b1;
          cache_owner_c = OWNER_W'(p);
        end
        if (NB_L1D_EN && !IS_FETCH && !cache_owner2_found_c && owner_cached_q[p] && !owner_rsp_q[p] &&
            owner_id_q[p] == cache2_cpu_resp_id &&
            owner_epoch_q[p] == cache2_cpu_resp_epoch) begin
          cache_owner2_found_c = 1'b1;
          cache_owner2_c = OWNER_W'(p);
        end
        if (!bypass_owner_found_c && !owner_cached_q[p] && !owner_rsp_q[p] &&
            (state != S_CBO) && !cbo_ext_pend_q) begin
          bypass_owner_found_c = 1'b1;
          bypass_owner_c = OWNER_W'(p);
        end
      end else if (!owner_free_c) begin
        owner_free_c = 1'b1;
        free_slot_c = OWNER_W'(p);
      end else if (!owner_free2_c) begin
        owner_free2_c = 1'b1;
        free_slot2_c = OWNER_W'(p);
      end
    end
    if (NB_L1D_EN && !IS_FETCH) begin
      logic [OWNER_W-1:0] p0_excl_v;
      p0_excl_v = rsp_selected_q ? rsp_slot_q : rsp_next_c;
      for (int p = 0; p < MAX_OUTSTANDING; p++) begin
        if (owner_valid_q[p] && owner_rsp_q[p] &&
            !((rsp_selected_q || rsp_available_c) && (OWNER_W'(p) == p0_excl_v)) &&
            (!rsp2_available_c ||
             (owner_killed_q[p] && !owner_killed_q[rsp_next2_c]))) begin
          rsp2_available_c = 1'b1;
          rsp_next2_c = OWNER_W'(p);
        end
      end
    end
`ifdef MOSAIC_CACHE_PATH_MUTANT_COLLAPSE_OWNER
    // Lose the response owner and write the first live request's consumer slot.
    cache_owner_found_c = 1'b0;
    for (int p = 0; p < MAX_OUTSTANDING; p++) begin
      if (!cache_owner_found_c && owner_valid_q[p] && owner_cached_q[p] && !owner_rsp_q[p]) begin
        cache_owner_found_c = 1'b1;
        cache_owner_c = OWNER_W'(p);
      end
    end
`endif
  end

  always_comb begin
    line_owner_found_c = 1'b0;
    lat_is_load_c = 1'b0;
    lat_vpn_c = '0;
    lat_asid_c = '0;
    lat_perms_c = '0;
    lat_pc_c = '0;
    lat_llb_c = loc_llb_en_i && en_i;
    lat_pf_c = loc_pf_en_i && en_i;
    lat_pf_thresh_c = loc_pf_conf_thresh_i;
    for (int p = 0; p < MAX_OUTSTANDING; p++) begin
      if (!line_owner_found_c && owner_valid_q[p] && owner_cached_q[p] &&
          !owner_rsp_q[p] && !cache_mem_req_we &&
          (owner_addr_q[p][ADDR_WIDTH-1:$clog2(LINE_BYTES)] ==
           cache_mem_req_addr[ADDR_WIDTH-1:$clog2(LINE_BYTES)])) begin
        line_owner_found_c = 1'b1;
        lat_is_load_c = owner_load_q[p];
        lat_vpn_c = owner_vpn_q[p];
        lat_asid_c = owner_asid_q[p];
        lat_perms_c = owner_perms_q[p];
        lat_pc_c = owner_pc_q[p];
        lat_llb_c = owner_llb_q[p];
        lat_pf_c = owner_pf_q[p];
        lat_pf_thresh_c = owner_pf_thresh_q[p];
      end
    end
  end

  // ------------------------------------------------------- classification
`ifdef MOSAIC_CACHE_MUTANT_DEVICE_CACHED
  // NEGATIVE CONTROL: the platform map's cacheability rule is ignored and every
  // non-atomic access is treated as cacheable, so a UART access is read as part
  // of a 32-byte line and a device register is installed in the cache. The case
  // names it twice: the device accesses no longer reach memory once each, and a
  // device address appears on the memory side as a line refill.
  assign cacheable_c = en_i && !cpu_req_i.amo;
`else
  // Legacy non-SZ_DBL fetch at the final 2 bytes of a cache line (offset ==
  // LINE_BYTES-2, e.g. 0x3e in a 64B line) straddles a cache-line boundary.
  // Bypassing that rare 1-in-32 line-crossing narrow fetch to the 2-beat
  // stitching memory bus guarantees bit-exact upper-halfword assembly while
  // keeping all intra-line PC%8==6 fetches hitting at full speed in L1I.
  logic fetch_cross_line_c;
  assign fetch_cross_line_c = IS_FETCH && (cpu_req_i.size != mosaic_pkg::SZ_DBL) &&
                              (cpu_req_i.addr[OFFSET_BITS-1:0] > OFFSET_BITS'(LINE_BYTES - 4));
  assign cacheable_c = en_i && mosaic_cfg_pkg::mosaic_pa_cacheable(cpu_req_i.addr) &&
                       !cpu_req_i.amo && (cpu_req_pbmt_i == 2'b00) && !fetch_cross_line_c;
`endif
  assign req_block_c = kill_c || inv_pending_q || snoop_inv_pending_q || snoop_flush_all_q ||
                       inv_valid_i || cbo_ext_pend_q;
  assign flush_pending_c = flush_requested_q || (flush_i && !flush_ack_r);

  // A cache-block operation is classified before cacheability: it is not a
  // memory access whose region decides where it goes, it is an operation on the
  // block that contains the address, and it must reach the cache's own CBO port
  // whether or not the L1 is enabled.
  assign cbo_req_c   = !IS_FETCH && cpu_req_valid_i && cpu_req_i.size[2];
  assign cbo_op_c    = (cpu_req_i.size[2:0] == 3'd4) ? CBO_INVAL
                     : (cpu_req_i.size[2:0] == 3'd5) ? CBO_CLEAN
                     : (cpu_req_i.size[2:0] == 3'd6) ? CBO_FLUSH
                     :                                  CBO_ZERO;
  assign direct_bypass_c = bypass_owner_found_c && !owner_enabled_q[bypass_owner_c];
  assign serialized_c = (NB_L1D_EN && !IS_FETCH)
                      ? (cbo_req_c || !cacheable_c || cpu_req_i.amo)
                      : (cbo_req_c || !cacheable_c || cpu_req_i.we || cpu_req_i.amo);
`ifdef MOSAIC_CACHE_PATH_MUTANT_STORE_EARLY
  assign admission_c = (state == S_IDLE) && !req_block_c && !flush_pending_c &&
                       owner_free_c && !duplicate_id_c &&
                       (!(serial_live_c && !cacheable_c)) &&
                       (!(serialized_c && !cpu_req_i.we) || (!owners_live_c && !bridge_mem_busy));
`elsif MOSAIC_CACHE_PATH_MUTANT_SERIAL_EARLY
  assign admission_c = (state == S_IDLE) && !req_block_c && !flush_pending_c &&
                       owner_free_c && !duplicate_id_c && !serial_live_c;
`else
  assign admission_c = (state == S_IDLE) && !req_block_c && !flush_pending_c &&
                       owner_free_c && !duplicate_id_c && !serial_live_c &&
                       (!serialized_c || (!owners_live_c && !bridge_mem_busy));
`endif
  assign cacheable2_c = en_i && mosaic_cfg_pkg::mosaic_pa_cacheable(cpu_req2_i.addr) &&
                        !cpu_req2_i.we && !cpu_req2_i.amo && !cpu_req2_i.size[2] &&
                        (cpu_req2_pbmt_i == 2'd0);
  assign admission2_c = DUAL_BANK_EN && !IS_FETCH &&
                        (state == S_IDLE) && !req_block_c && !flush_pending_c &&
                        !serial_live_c && !(cpu_req_valid_i && serialized_c) &&
                        !duplicate_id2_c && cacheable2_c &&
                        (owner_free2_c || (!(cpu_req_valid_i && admission_c) && owner_free_c));
  assign cbo_offer_c = cbo_req_c && admission_c;
  assign bypass_offer_c = cpu_req_valid_i && admission_c && !cacheable_c && !cbo_req_c;
  assign cache_offer_c = cpu_req_valid_i && admission_c && cacheable_c && !cbo_req_c;
  assign cache_cpu_req_valid = cache_offer_c;
  assign cache2_offer_c = cpu_req2_valid_i && admission2_c;
  assign cache2_cpu_req_valid = cache2_offer_c;
  assign cpu_req2_ready_o = admission2_c && cache2_cpu_req_ready;

  // The CBO handshake: the level request is pulsed once, and the cache answers
  // with `cbo_done` when the operation has been performed.
  assign cache_cbo_valid = ((state == S_CBO) || (state == S_INV)) && !cbo_sent_q;
  assign cache_cbo_op = (state == S_INV) ? CBO_FLUSH : cbo_op_q;
  assign cache_cbo_addr = (state == S_INV) ? (inv_src_snoop_q ? snoop_inv_addr_q : inv_addr_q) : cbo_addr_q;

  // --------------------------------------------------------- memory mux
  mosaic_uop_pkg::mem_req_t wrap_mem_req;
  logic wrap_mem_req_valid;

  assign wrap_mem_req_valid = bypass_offer_c ? 1'b1 : bridge_mem_req_valid;
  always_comb begin
    wrap_mem_req = bridge_mem_req;
    if (bypass_offer_c) wrap_mem_req = cpu_req_i;
  end

  // ------------------------------------------------------- capture and hold
  // Extract 32-bit fetch payload from the full L1I cache line when available
  // so 32-bit instructions starting at PC%8==6 within a cache line read their
  // upper 16 bits from the next doubleword instead of zero-truncating.
  logic [LINE_BITS+15:0] cap_line_pad;
  logic [31:0]           cap_shifted;
  assign cap_line_pad = {16'd0, cache_cpu_resp_line};
  assign cap_shifted  = (IS_FETCH && cache_cpu_resp_line_valid)
                      ? cap_line_pad[int'(owner_addr_q[cache_owner_c][OFFSET_BITS-1:0]) * 8 +: 32]
                      : 32'(cache_cpu_resp_rdata >> (8 * owner_off_q[cache_owner_c]));

  // The memory service is intentionally ID-less and single-outstanding. A
  // bypass gets this port only after cache/bridge/held-owner drain; all bridge
  // acknowledgements are consumed regardless of the current runtime mode.
  assign cpu_req_ready_o = admission_c &&
                          (cbo_req_c || (cacheable_c ? cache_cpu_req_ready : mem_req_ready_i));
  assign mem_req_valid_o = wrap_mem_req_valid;
  assign mem_req_o = wrap_mem_req;
  // The origin identity: a bypass is demand by definition; a bridge beat is
  // whatever its line was (prefetch or demand), carried by the line path.
  assign mem_req_pf_o  = bypass_offer_c ? 1'b0 : bridge_mem_pf;
  assign mem_req_tag_o = bypass_offer_c ? 8'd0 : bridge_mem_tag;
  assign mem_req_id_o = bypass_offer_c ? cpu_req_id_i : '0;
  // Cache refill/writeback beats have no architectural CPU request identity.
  assign mem_req_cpu_o = bypass_offer_c;
  assign mem_req_epoch_o = bypass_offer_c ? cpu_req_epoch_i : '0;
  assign mem_req_pbmt_o  = bypass_offer_c ? cpu_req_pbmt_i : 2'd0;

  // Wave 24 P0-17: Export coherent Zicbom (cbo.inval/clean/flush) after local L1D +
  // bridge writebacks complete, holding S_CBO until coh_cmo_ready_i acknowledges.
  logic cmo_ext_req_c;
  assign cmo_ext_req_c   = (!IS_FETCH) &&
                           (cbo_ext_pend_q ||
                            ((state == S_CBO) && cbo_ack_q &&
                             !bridge_mem_busy && (cbo_op_q != CBO_ZERO)));
  assign o_coh_cmo_valid = cmo_ext_req_c;
  assign o_coh_cmo_op    = cmo_ext_req_c ? (cbo_op_q + 2'd1) : 2'd0;
  assign o_coh_cmo_pa    = cmo_ext_req_c
                         ? {cbo_addr_q[ADDR_WIDTH-1:OFFSET_BITS], {OFFSET_BITS{1'b0}}}
                         : {ADDR_WIDTH{1'b0}};
  assign mem_rsp_ready_o = bypass_owner_found_c
    ? (!direct_bypass_c || cpu_rsp_ready_i)
    : bridge_mem_busy;
  assign bridge_mem_resp_valid = mem_rsp_valid_i && mem_rsp_ready_o && !bypass_owner_found_c;

  // Killed responses still drain to their original endpoint identity. The
  // endpoint's live bit suppresses architectural application; withholding this
  // handshake would strand a DRAIN_KILLED endpoint forever. No slot is free
  // until that actual response is consumed, including held cancelled responses.
`ifdef MOSAIC_L1_REG_DOUT_DEFAULT_1
  localparam bit BANK_HAS_REG_DOUT = DUAL_BANK_EN;
`else
  localparam bit BANK_HAS_REG_DOUT = 1'b0;
`endif
  localparam bit PATH_REG_DC_DOUT  = L1_REG_DOUT_EN && !IS_FETCH && !BANK_HAS_REG_DOUT;

  logic fast_rsp_avail_c;
  logic fast_cache_hit_c;
  logic [OWNER_W-1:0] rsp_mux_slot_c;
  logic fast_rsp2_avail_c;
  logic fast_cache_hit2_c;
  logic [OWNER_W-1:0] rsp2_mux_slot_c;
  assign fast_rsp_avail_c = !direct_bypass_c && !rsp_selected_q && rsp_available_c;
  assign fast_cache_hit_c = !PATH_REG_DC_DOUT && !direct_bypass_c && !rsp_selected_q && !rsp_available_c &&
                            cache_cpu_resp_valid && cache_owner_found_c;
  assign rsp_mux_slot_c   = fast_cache_hit_c ? cache_owner_c
                          : fast_rsp_avail_c ? rsp_next_c
                                             : rsp_slot_q;
  assign fast_rsp2_avail_c = NB_L1D_EN && !IS_FETCH && !rsp2_selected_q && rsp2_available_c;
  assign fast_cache_hit2_c = !PATH_REG_DC_DOUT && NB_L1D_EN && !IS_FETCH && !rsp2_selected_q && !rsp2_available_c &&
                             cache2_cpu_resp_valid && cache_owner2_found_c;
  assign rsp2_mux_slot_c   = fast_cache_hit2_c ? cache_owner2_c
                           : fast_rsp2_avail_c ? rsp_next2_c
                                               : rsp2_slot_q;

  assign cpu_rsp_valid_o = direct_bypass_c
    ? mem_rsp_valid_i
    : (fast_cache_hit_c || fast_rsp_avail_c || (rsp_selected_q && owner_valid_q[rsp_slot_q]));
  assign cpu_rsp_id_o = direct_bypass_c ? owner_id_q[bypass_owner_c] : owner_id_q[rsp_mux_slot_c];
  assign cpu_rsp_epoch_o = direct_bypass_c ? owner_epoch_q[bypass_owner_c] : owner_epoch_q[rsp_mux_slot_c];
  assign cpu_rsp_len_o = direct_bypass_c ? mem_rsp_len_i
                       : fast_cache_hit_c ? (owner_dbl_q[cache_owner_c] ? 3'd4 : ((cap_shifted[1:0] == 2'b11) ? 3'd4 : 3'd2))
                       : owner_len_q[rsp_mux_slot_c];
  always_comb begin
    cpu_rsp_o = '0;
    cpu_rsp_o.rdata = direct_bypass_c ? mem_rsp_i.rdata
                    : fast_cache_hit_c ? ((IS_FETCH && !owner_dbl_q[cache_owner_c]) ? {32'b0, cap_shifted} : cache_cpu_resp_rdata)
                    : owner_data_q[rsp_mux_slot_c];
    cpu_rsp_o.fault = direct_bypass_c ? mem_rsp_i.fault
                    : fast_cache_hit_c ? cache_cpu_resp_fault
                    : owner_fault_q[rsp_mux_slot_c];
  end

  assign cpu_rsp2_valid_o = (NB_L1D_EN && !IS_FETCH)
    ? (fast_cache_hit2_c || fast_rsp2_avail_c || (rsp2_selected_q && owner_valid_q[rsp2_slot_q]))
    : 1'b0;
  assign cpu_rsp2_id_o    = (NB_L1D_EN && !IS_FETCH) ? owner_id_q[rsp2_mux_slot_c] : '0;
  assign cpu_rsp2_epoch_o = (NB_L1D_EN && !IS_FETCH) ? owner_epoch_q[rsp2_mux_slot_c] : '0;
  always_comb begin
    cpu_rsp2_o = '0;
    if (NB_L1D_EN && !IS_FETCH) begin
      cpu_rsp2_o.rdata = fast_cache_hit2_c ? cache2_cpu_resp_rdata : owner_data_q[rsp2_mux_slot_c];
      cpu_rsp2_o.fault = fast_cache_hit2_c ? cache2_cpu_resp_fault : owner_fault_q[rsp2_mux_slot_c];
    end
  end

`ifdef MOSAIC_CACHE_NB_MUTANT_FLUSH_EARLY_DONE
  // NEGATIVE CONTROL: report flush completion before the line bridge has
  // drained all dirty writeback beats to memory.
  assign flush_done = flush_ack_r;
`else
  assign flush_done = flush_ack_r && !owners_live_c && !bridge_mem_busy;
`endif

  generate
    if (IS_FETCH) begin : g_ic_line_hold
      logic                 ic_held_line_valid_q;
      logic [LINE_BITS-1:0] ic_held_line_q;
      logic [WAY_BITS-1:0]  ic_held_line_way_q;
      always_ff @(posedge clk) begin
        if (rst) begin
          ic_held_line_valid_q <= 1'b0;
          ic_held_line_q       <= {LINE_BITS{1'b0}};
          ic_held_line_way_q   <= '0;
        end else begin
          if ((rsp_selected_q && cpu_rsp_valid_o && cpu_rsp_ready_i) ||
              (!rsp_selected_q && fast_rsp_avail_c && cpu_rsp_ready_i)) begin
            ic_held_line_valid_q <= 1'b0;
          end
          if (cache_cpu_resp_valid && cache_owner_found_c &&
              !(fast_cache_hit_c && cpu_rsp_ready_i)) begin
            ic_held_line_valid_q <= cache_cpu_resp_line_valid && !cache_cpu_resp_fault;
            ic_held_line_q       <= cache_cpu_resp_line;
            ic_held_line_way_q   <= cache_cpu_resp_line_way;
          end
        end
      end
      assign cpu_rsp_line_valid_o  = direct_bypass_c ? 1'b0
                                   : fast_cache_hit_c ? (cache_cpu_resp_line_valid && !cache_cpu_resp_fault)
                                   : ic_held_line_valid_q;
      assign cpu_rsp_line_o        = fast_cache_hit_c ? cache_cpu_resp_line : ic_held_line_q;
      assign cpu_rsp_line_way_o    = fast_cache_hit_c ? cache_cpu_resp_line_way : ic_held_line_way_q;
      assign cpu_rsp_line_pa_o     = {owner_addr_q[rsp_mux_slot_c][ADDR_WIDTH-1:$clog2(LINE_BYTES)],
                                      {$clog2(LINE_BYTES){1'b0}}};
      assign cpu_rsp2_line_valid_o = 1'b0;
      assign cpu_rsp2_line_o       = '0;
      assign cpu_rsp2_line_pa_o    = '0;
    end else begin : g_dc_line_hold
      assign cpu_rsp_line_way_o = '0;
      logic loc_inv_st_hit_p0_c;
      logic loc_inv_st_hit_p1_c;
      assign loc_inv_st_hit_p0_c = loc_inv_store_valid_i &&
                                   (!NB_L1D_EN ||
                                    (cache_cpu_resp_line_pa[ADDR_WIDTH-1:OFFSET_BITS] ==
                                     loc_inv_store_pa_i[ADDR_WIDTH-1:OFFSET_BITS]));
      assign loc_inv_st_hit_p1_c = loc_inv_store_valid_i &&
                                   (cache2_cpu_resp_line_pa[ADDR_WIDTH-1:OFFSET_BITS] ==
                                    loc_inv_store_pa_i[ADDR_WIDTH-1:OFFSET_BITS]);
      assign cpu_rsp_line_valid_o = direct_bypass_c ? 1'b0
                                  : fast_cache_hit_c ? (cache_cpu_resp_line_valid && !cache_cpu_resp_fault &&
                                                        !owner_killed_q[cache_owner_c] &&
                                                        !(loc_inv_st_hit_p0_c || loc_inv_snoop_valid_i ||
                                                          loc_inv_snoop_all_i || inv_valid_i || kill_c))
                                  : (owner_cached_q[rsp_mux_slot_c] && owner_line_valid_q[rsp_mux_slot_c] &&
                                     !owner_fault_q[rsp_mux_slot_c] && !owner_killed_q[rsp_mux_slot_c]);
      assign cpu_rsp_line_o       = fast_cache_hit_c ? cache_cpu_resp_line    : owner_line_q[rsp_mux_slot_c];
      assign cpu_rsp_line_pa_o    = fast_cache_hit_c ? cache_cpu_resp_line_pa : owner_line_pa_q[rsp_mux_slot_c];
      assign cpu_rsp2_line_valid_o = !NB_L1D_EN ? 1'b0
                                   : fast_cache_hit2_c ? (cache2_cpu_resp_line_valid && !cache2_cpu_resp_fault &&
                                                          !owner_killed_q[cache_owner2_c] &&
                                                          !(loc_inv_st_hit_p1_c || loc_inv_snoop_valid_i ||
                                                            loc_inv_snoop_all_i || inv_valid_i || kill_c))
                                   : (owner_cached_q[rsp2_mux_slot_c] && owner_line_valid_q[rsp2_mux_slot_c] &&
                                      !owner_fault_q[rsp2_mux_slot_c] && !owner_killed_q[rsp2_mux_slot_c]);
      assign cpu_rsp2_line_o       = !NB_L1D_EN ? '0
                                   : fast_cache_hit2_c ? cache2_cpu_resp_line    : owner_line_q[rsp2_mux_slot_c];
      assign cpu_rsp2_line_pa_o    = !NB_L1D_EN ? '0
                                   : fast_cache_hit2_c ? cache2_cpu_resp_line_pa : owner_line_pa_q[rsp2_mux_slot_c];
    end
  endgenerate

  // These legacy service sidebands remain public for fetch/core callers; the
  // bridge protocol correlates its one response by ownership, not these tags.
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_mem_identity;
  assign unused_mem_identity = (^mem_rsp_id_i) ^ (^mem_rsp_epoch_i) ^
                               (^cpu_req2_i.we) ^ (^cpu_req2_i.size) ^
                               (^cpu_req2_i.wstrb) ^ (^cpu_req2_i.wdata) ^
                               (^cpu_req2_i.amo) ^ (^cpu_req2_i.amo_op) ^
                               (^cpu_req2_i.aq) ^ (^cpu_req2_i.rl) ^
                               cpu_req2_hit_only_i ^
                               cpu_rsp2_ready_i ^ cache2_cpu_req_valid;
  /* verilator lint_on UNUSEDSIGNAL */

  assign o_cpu_txn    = cpu_txn_r;
  assign o_mem_beat   = mem_beat_r;
  assign o_line_txn   = line_txn_r;
  assign o_bypass_txn = bypass_txn_r;

  // Bulk owner payload buffers live in a dedicated unreset clock-only block
  // (gated by `owner_valid_q`/`owner_rsp_q`/`owner_line_valid_q`) to satisfy
  // Slang `[RegisterHasNoReset]` cleanly without huge reset fanout.
  always_ff @(posedge clk) begin : g_owner_data_unreset
    if (bypass_owner_found_c && mem_rsp_valid_i && mem_rsp_ready_o && !direct_bypass_c) begin
      owner_data_q[bypass_owner_c] <= mem_rsp_i.rdata;
    end
    if (cache_cpu_resp_valid && cache_owner_found_c &&
        !(fast_cache_hit_c && cpu_rsp_ready_i)) begin
      owner_data_q[cache_owner_c]    <= (IS_FETCH && !owner_dbl_q[cache_owner_c])
                                      ? {32'b0, cap_shifted} : cache_cpu_resp_rdata;
      owner_line_q[cache_owner_c]    <= cache_cpu_resp_line;
      owner_line_pa_q[cache_owner_c] <= cache_cpu_resp_line_pa;
    end
    if (NB_L1D_EN && !IS_FETCH && cache2_cpu_resp_valid && cache_owner2_found_c &&
        !(fast_cache_hit2_c && cpu_rsp2_ready_i)) begin
      owner_data_q[cache_owner2_c]    <= cache2_cpu_resp_rdata;
      owner_line_q[cache_owner2_c]    <= cache2_cpu_resp_line;
      owner_line_pa_q[cache_owner2_c] <= cache2_cpu_resp_line_pa;
    end
    if ((state == S_CBO) && cbo_ack_q && !bridge_mem_busy) begin
      owner_data_q[cbo_owner_q] <= '0;
    end
  end

  // --------------------------------------------------------------- state
  always_ff @(posedge clk) begin
    if (rst) begin
      state <= S_IDLE;
      flush_sent <= 1'b0;
      flush_ack_r <= 1'b0;
      flush_requested_q <= 1'b0;
      rsp_selected_q <= 1'b0;
      rsp_slot_q <= '0;
      rsp2_selected_q <= 1'b0;
      rsp2_slot_q <= '0;
      cbo_owner_q <= '0;
      inv_pending_q <= 1'b0;
      inv_addr_q <= '0;
      snoop_inv_pending_q <= 1'b0;
      snoop_inv_addr_q <= '0;
      snoop_flush_all_q <= 1'b0;
      snoop_flush_ack_q <= 1'b0;
      inv_src_snoop_q <= 1'b0;
      flush_src_snoop_q <= 1'b0;
      cbo_sent_q <= 1'b0;
      cbo_ack_q <= 1'b0;
      cbo_ext_pend_q <= 1'b0;
      cbo_op_q <= '0;
      cbo_addr_q <= '0;
      cpu_txn_r <= '0;
      mem_beat_r <= '0;
      line_txn_r <= '0;
      bypass_txn_r <= '0;
      for (int p = 0; p < MAX_OUTSTANDING; p++) begin
        owner_valid_q[p] <= 1'b0;
        owner_killed_q[p] <= 1'b0;
        owner_cached_q[p] <= 1'b0;
        owner_enabled_q[p] <= 1'b0;
        owner_serial_q[p] <= 1'b0;
        owner_rsp_q[p] <= 1'b0;
        owner_id_q[p] <= '0;
        owner_epoch_q[p] <= '0;
        owner_off_q[p] <= '0;
        owner_addr_q[p] <= '0;
        owner_fault_q[p] <= 1'b0;
        owner_len_q[p] <= '0;
        owner_load_q[p] <= 1'b0;
        owner_dbl_q[p] <= 1'b0;
        owner_vpn_q[p] <= '0;
        owner_asid_q[p] <= '0;
        owner_perms_q[p] <= '0;
        owner_pc_q[p] <= '0;
        owner_llb_q[p] <= 1'b0;
        owner_pf_q[p] <= 1'b0;
        owner_pf_thresh_q[p] <= '0;
        owner_line_valid_q[p] <= 1'b0;
      end
    end else begin
      logic snoop_inv_still_pend_v;
      snoop_inv_still_pend_v = snoop_inv_pending_q &&
                               !((state == S_INV) && cbo_ack_q && !bridge_mem_busy && inv_src_snoop_q);
      if (!flush_i) flush_ack_r <= 1'b0;
      if (flush_i && !flush_ack_r) flush_requested_q <= 1'b1;
      if (inv_valid_i && !inv_pending_q) begin
        inv_pending_q <= 1'b1;
        inv_addr_q <= inv_pa_i;
      end

      if (!IS_FETCH && (loc_inv_snoop_valid_i || loc_inv_snoop_all_i || inv_valid_i ||
                        (!NB_L1D_EN && loc_inv_store_valid_i))) begin
        for (int p = 0; p < MAX_OUTSTANDING; p++) begin
          owner_line_valid_q[p] <= 1'b0;
        end
      end else if (!IS_FETCH && NB_L1D_EN && loc_inv_store_valid_i) begin
        for (int p = 0; p < MAX_OUTSTANDING; p++) begin
          if (owner_line_pa_q[p][ADDR_WIDTH-1:OFFSET_BITS] ==
              loc_inv_store_pa_i[ADDR_WIDTH-1:OFFSET_BITS]) begin
            owner_line_valid_q[p] <= 1'b0;
          end
        end
      end

      if (kill_c) begin
        for (int p = 0; p < MAX_OUTSTANDING; p++) begin
          if (owner_valid_q[p]) begin
            owner_killed_q[p] <= 1'b1;
            owner_line_valid_q[p] <= 1'b0;
`ifdef MOSAIC_CACHE_PATH_MUTANT_FREE_ON_KILL
            owner_valid_q[p] <= 1'b0;
`endif
          end
        end
      end
      if (rsp_selected_q) begin
        if (cpu_rsp_valid_o && cpu_rsp_ready_i) begin
          owner_valid_q[rsp_slot_q] <= 1'b0;
          owner_rsp_q[rsp_slot_q] <= 1'b0;
          owner_line_valid_q[rsp_slot_q] <= 1'b0;
          rsp_selected_q <= 1'b0;
        end
      end else if (fast_rsp_avail_c) begin
        if (cpu_rsp_ready_i) begin
          owner_valid_q[rsp_next_c] <= 1'b0;
          owner_rsp_q[rsp_next_c] <= 1'b0;
          owner_line_valid_q[rsp_next_c] <= 1'b0;
        end else begin
          rsp_selected_q <= 1'b1;
          rsp_slot_q <= rsp_next_c;
        end
      end

      if (NB_L1D_EN && !IS_FETCH) begin
        if (rsp2_selected_q) begin
          if (cpu_rsp2_valid_o && cpu_rsp2_ready_i) begin
            owner_valid_q[rsp2_slot_q] <= 1'b0;
            owner_rsp_q[rsp2_slot_q] <= 1'b0;
            owner_line_valid_q[rsp2_slot_q] <= 1'b0;
            rsp2_selected_q <= 1'b0;
          end
        end else if (fast_rsp2_avail_c) begin
          if (cpu_rsp2_ready_i) begin
            owner_valid_q[rsp_next2_c] <= 1'b0;
            owner_rsp_q[rsp_next2_c] <= 1'b0;
            owner_line_valid_q[rsp_next2_c] <= 1'b0;
          end else begin
            rsp2_selected_q <= 1'b1;
            rsp2_slot_q <= rsp_next2_c;
          end
        end
      end

      if (bypass_owner_found_c && mem_rsp_valid_i && mem_rsp_ready_o) begin
        if (direct_bypass_c) begin
          owner_valid_q[bypass_owner_c] <= 1'b0;
          owner_rsp_q[bypass_owner_c] <= 1'b0;
        end else begin
          owner_rsp_q[bypass_owner_c] <= 1'b1;
          owner_fault_q[bypass_owner_c] <= mem_rsp_i.fault;
          owner_len_q[bypass_owner_c] <= mem_rsp_len_i;
        end
      end

      if (cpu_accept_c) begin
        owner_valid_q[free_slot_c] <= 1'b1;
        owner_killed_q[free_slot_c] <= 1'b0;
        owner_cached_q[free_slot_c] <= cacheable_c && !cbo_req_c;
        owner_enabled_q[free_slot_c] <= en_i;
        owner_serial_q[free_slot_c] <= serialized_c;
        owner_rsp_q[free_slot_c] <= 1'b0;
        owner_id_q[free_slot_c] <= cpu_req_id_i;
        owner_epoch_q[free_slot_c] <= cpu_req_epoch_i;
        owner_off_q[free_slot_c] <= cpu_req_i.addr[2:0];
        owner_addr_q[free_slot_c] <= cpu_req_i.addr;
        owner_load_q[free_slot_c] <= !cpu_req_i.we && !cpu_req_i.amo && !cbo_req_c;
        owner_dbl_q[free_slot_c] <= (cpu_req_i.size == mosaic_pkg::SZ_DBL);
        owner_vpn_q[free_slot_c] <= loc_vpn_i;
        owner_asid_q[free_slot_c] <= loc_asid_i;
        owner_perms_q[free_slot_c] <= {1'b0, (cpu_req_i.we || cpu_req_i.amo), 1'b1, 1'b0};
        owner_pc_q[free_slot_c] <= loc_pc_i;
        owner_llb_q[free_slot_c] <= loc_llb_en_i;
        owner_pf_q[free_slot_c] <= loc_pf_en_i;
        owner_pf_thresh_q[free_slot_c] <= loc_pf_conf_thresh_i;
        owner_line_valid_q[free_slot_c] <= 1'b0;
      end

      if (cpu_accept2_c) begin
        owner_valid_q[alloc2_slot_c] <= 1'b1;
        owner_killed_q[alloc2_slot_c] <= 1'b0;
        owner_cached_q[alloc2_slot_c] <= 1'b1;
        owner_enabled_q[alloc2_slot_c] <= en_i;
        owner_serial_q[alloc2_slot_c] <= 1'b0;
        owner_rsp_q[alloc2_slot_c] <= 1'b0;
        owner_id_q[alloc2_slot_c] <= cpu_req2_id_i;
        owner_epoch_q[alloc2_slot_c] <= cpu_req2_epoch_i;
        owner_off_q[alloc2_slot_c] <= cpu_req2_i.addr[2:0];
        owner_addr_q[alloc2_slot_c] <= cpu_req2_i.addr;
        owner_load_q[alloc2_slot_c] <= 1'b1;
        owner_dbl_q[alloc2_slot_c] <= 1'b1;
        owner_vpn_q[alloc2_slot_c] <= loc_vpn_i;
        owner_asid_q[alloc2_slot_c] <= loc_asid_i;
        owner_perms_q[alloc2_slot_c] <= 4'b0010;
        owner_pc_q[alloc2_slot_c] <= loc_pc_i;
        owner_llb_q[alloc2_slot_c] <= loc_llb_en_i;
        owner_pf_q[alloc2_slot_c] <= loc_pf_en_i;
        owner_pf_thresh_q[alloc2_slot_c] <= loc_pf_conf_thresh_i;
        owner_line_valid_q[alloc2_slot_c] <= 1'b0;
      end

      if (cache_cpu_resp_valid && cache_owner_found_c) begin
        if (fast_cache_hit_c && cpu_rsp_ready_i) begin
          owner_valid_q[cache_owner_c] <= 1'b0;
          owner_rsp_q[cache_owner_c] <= 1'b0;
          owner_line_valid_q[cache_owner_c] <= 1'b0;
        end else begin
          owner_rsp_q[cache_owner_c] <= 1'b1;
          owner_fault_q[cache_owner_c] <= cache_cpu_resp_fault;
          owner_len_q[cache_owner_c] <= owner_dbl_q[cache_owner_c] ? 3'd4 : ((cap_shifted[1:0] == 2'b11) ? 3'd4 : 3'd2);
          owner_line_valid_q[cache_owner_c] <= !IS_FETCH && cache_cpu_resp_line_valid && !cache_cpu_resp_fault &&
                                               !kill_c &&
                                               !((loc_inv_store_valid_i &&
                                                  (!NB_L1D_EN ||
                                                   (cache_cpu_resp_line_pa[ADDR_WIDTH-1:OFFSET_BITS] ==
                                                    loc_inv_store_pa_i[ADDR_WIDTH-1:OFFSET_BITS]))) ||
                                                 loc_inv_snoop_valid_i ||
                                                 loc_inv_snoop_all_i || inv_valid_i);
          if (fast_cache_hit_c) begin
            rsp_selected_q <= 1'b1;
            rsp_slot_q <= cache_owner_c;
          end
        end
      end

      if (NB_L1D_EN && !IS_FETCH && cache2_cpu_resp_valid && cache_owner2_found_c) begin
        if (fast_cache_hit2_c && cpu_rsp2_ready_i) begin
          owner_valid_q[cache_owner2_c] <= 1'b0;
          owner_rsp_q[cache_owner2_c] <= 1'b0;
          owner_line_valid_q[cache_owner2_c] <= 1'b0;
        end else begin
          owner_rsp_q[cache_owner2_c] <= 1'b1;
          owner_fault_q[cache_owner2_c] <= cache2_cpu_resp_fault;
          owner_len_q[cache_owner2_c] <= 3'd4;
          owner_line_valid_q[cache_owner2_c] <= cache2_cpu_resp_line_valid && !cache2_cpu_resp_fault &&
                                                !kill_c &&
                                                !((loc_inv_store_valid_i &&
                                                   (cache2_cpu_resp_line_pa[ADDR_WIDTH-1:OFFSET_BITS] ==
                                                    loc_inv_store_pa_i[ADDR_WIDTH-1:OFFSET_BITS])) ||
                                                  loc_inv_snoop_valid_i ||
                                                  loc_inv_snoop_all_i || inv_valid_i);
          if (fast_cache_hit2_c) begin
            rsp2_selected_q <= 1'b1;
            rsp2_slot_q <= cache_owner2_c;
          end
        end
      end

      if (en_i && ((cpu_accept_c && !cbo_req_c) || cpu_accept2_c)) begin
        cpu_txn_r <= cpu_txn_r + 32'(cpu_accept_c && !cbo_req_c) + 32'(cpu_accept2_c);
      end
      if (mem_req_valid_o && mem_req_ready_i &&
          (!bypass_offer_c || en_i)) mem_beat_r <= mem_beat_r + 32'd1;
      if (cache_mem_req_valid && cache_mem_req_ready) line_txn_r <= line_txn_r + 32'd1;
      if (en_i && bypass_offer_c && mem_req_ready_i) bypass_txn_r <= bypass_txn_r + 32'd1;

      if (cbo_ext_pend_q && coh_cmo_ready_i) begin
        cbo_ext_pend_q             <= 1'b0;
        owner_rsp_q[cbo_owner_q]   <= 1'b1;
        owner_fault_q[cbo_owner_q] <= 1'b0;
        owner_len_q[cbo_owner_q]   <= '0;
      end

      case (state)
        S_IDLE: begin
          if ((flush_pending_c || snoop_flush_all_q) && (!owners_live_c || cbo_ext_pend_q) && !bridge_mem_busy) begin
            state <= S_FLUSH;
            flush_sent <= 1'b0;
            flush_src_snoop_q <= !flush_pending_c;
          end else if ((inv_pending_q || snoop_inv_pending_q) && (!owners_live_c || cbo_ext_pend_q) && !bridge_mem_busy) begin
            state <= S_INV;
            inv_src_snoop_q <= !inv_pending_q;
            cbo_sent_q <= 1'b0;
            cbo_ack_q <= 1'b0;
          end else if (cbo_offer_c) begin
            state <= S_CBO;
            cbo_owner_q <= free_slot_c;
            cbo_op_q <= cbo_op_c;
            cbo_addr_q <= cpu_req_i.addr;
            cbo_sent_q <= 1'b0;
            cbo_ack_q <= 1'b0;
          end
        end
        S_CBO, S_INV: begin
          if (cache_cbo_valid && cache_cbo_ready) cbo_sent_q <= 1'b1;
          if (cbo_sent_q && cache_cbo_done) cbo_ack_q <= 1'b1;
          if (cbo_ack_q && !bridge_mem_busy) begin
            if (state == S_INV) begin
              if (inv_src_snoop_q) begin
                snoop_inv_pending_q <= 1'b0;
                inv_src_snoop_q <= 1'b0;
              end else begin
                inv_pending_q <= 1'b0;
              end
              state <= S_IDLE;
            end else if (!cmo_ext_req_c || coh_cmo_ready_i) begin
              owner_rsp_q[cbo_owner_q] <= 1'b1;
              owner_fault_q[cbo_owner_q] <= 1'b0;
              owner_len_q[cbo_owner_q] <= '0;
              state <= S_IDLE;
            end else begin
              // Local L1D + writeback drain are done, while external coherent CMO
              // handshaking is backpressured (e.g. cluster DR/snoop waiting for
              // this core's snoop completion). Return to S_IDLE with cbo_ext_pend_q
              // asserted so snoops/flushes execute without deadlocking.
              cbo_ext_pend_q <= 1'b1;
              state <= S_IDLE;
            end
          end
        end
        S_FLUSH: begin
          if (cache_flush_valid && cache_flush_ready) flush_sent <= 1'b1;
          if (cache_flush_done) begin
            if (flush_src_snoop_q) snoop_flush_ack_q <= 1'b1;
            else flush_ack_r <= 1'b1;
          end
          if ((flush_src_snoop_q ? snoop_flush_ack_q : flush_ack_r) && !bridge_mem_busy) begin
            if (flush_src_snoop_q) begin
              snoop_flush_all_q <= 1'b0;
              snoop_flush_ack_q <= 1'b0;
              flush_src_snoop_q <= 1'b0;
            end else begin
              flush_requested_q <= 1'b0;
            end
            state <= S_IDLE;
          end
        end
        default: state <= S_IDLE;
      endcase

      if (!IS_FETCH && en_i) begin
        if (loc_inv_snoop_all_i) begin
          snoop_flush_all_q <= 1'b1;
        end else if (loc_inv_snoop_valid_i &&
                     mosaic_cfg_pkg::mosaic_pa_cacheable(loc_inv_snoop_pa_i)) begin
          if (!snoop_inv_still_pend_v) begin
            snoop_inv_pending_q <= 1'b1;
            snoop_inv_addr_q    <= loc_inv_snoop_pa_i;
          end else if (snoop_inv_addr_q[ADDR_WIDTH-1:OFFSET_BITS] !=
                       loc_inv_snoop_pa_i[ADDR_WIDTH-1:OFFSET_BITS]) begin
            snoop_flush_all_q   <= 1'b1;
            snoop_inv_pending_q <= 1'b0;
          end
        end
      end
    end
  end

  assign o_snoop_busy_o = (!IS_FETCH) && (snoop_inv_pending_q || snoop_flush_all_q ||
                          ((state == S_INV) && inv_src_snoop_q) ||
                          ((state == S_FLUSH) && flush_src_snoop_q));
  assign o_inv_busy_o   = inv_pending_q || ((state == S_INV) && !inv_src_snoop_q);

endmodule

`endif  // MOSAIC_L1_CACHE_PATH_SV_
`resetall
