// ============================================================================
// mosaic_tlb -- work package I-046: the address-translation cache and
// SFENCE.VMA invalidation.
//
// This module is a *cache in front of* the I-045 walker (`mosaic_ptw`, which it
// instantiates): it presents the walker's own request/response interface and
// its own physical PTE port, so the core that used to drive `mosaic_ptw`
// directly now drives this module and needs no second translation path. On a
// hit it answers the translation itself and **no PTE is read**; on a miss it
// forwards the request to the walker, waits for the walk, installs the result
// under a generation tag, and returns it. That "no PTE read on a hit" is the
// only honest proof that a cache is being used, and it is what the case
// `tlb.sfence_vma` observes on the memory port.
//
// ---------------------------------------------------------------- what is cached
//
// A 2-way-set-associative entry holds exactly:
//
//   * `vpn`  = va[38:12], the 4 KiB-aligned virtual page. The cache is 4 KiB
//     granular. A superpage walk produces a per-4 KiB physical address, and
//     that address is what is cached; a second 4 KiB chunk of the same
//     superpage therefore walks once of its own. That is a deliberate choice:
//     it keeps one page size in the tag, and the report states it.
//   * `asid` = satp.ASID[15:0], compared exactly. Plus `g`: a *global* leaf
//     (PTE.G=1) matches any ASID, which is what makes it survive an ASID
//     change and a per-ASID fence.
//   * `ppn`  = pa[55:12], the translated page number.
//   * `perms`= the leaf's {x, w, r, u}. The translation alone is not enough:
//     a hit must still decide *this* access's permission, and it does so with
//     the shared `mosaic_pkg::leaf_perm_ok`, so a cached permission result
//     cannot drift from a walked one.
//   * `a`, `d` = the leaf's A and D bits as the walk left them. Under Svade the
//     walk faults rather than updating, so an *installed* entry always has A=1
//     and, for a store, D=1 -- but a load can install an entry whose D is 0, and
//     a *later store* to that page must not be served from it: Svade requires
//     the store to walk and fault on the clear D. So the check stays: a store
//     whose cached D is clear misses, walks, and faults with cause 15.
//   * `pbmt` = the leaf's Svpbmt field (bits 62:61). It is part of the
//     translation, not of the permission decision: two aliases of one page with
//     different PBMT values must not share an entry, so it is cached and
//     returned with the hit. The memory path consumes it.
//
// ---------------------------------------------------------------- invalidation
//
// Two sources, and neither is "a plain memory fence":
//
//   1. `sfence_valid_i` -- one pulse per executed SFENCE.VMA *or* SINVAL.VMA,
//      with the rs1 address (`sfence_va_i`/`sfence_has_va_i`) and the rs2 ASID
//      (`sfence_asid_i`/`sfence_has_asid_i`). A SINVAL.VMA invalidates exactly
//      what an SFENCE.VMA with the same rs1/rs2 would invalidate (Svinval:
//      "The SINVAL.VMA instruction invalidates any address-translation cache
//      entries that an SFENCE.VMA instruction with the same values of rs1 and
//      rs2 would invalidate"), so it drives the same port; the core is what
//      distinguishes the two for legality and ordering. The four forms and what
//      each invalidates here are the specification's own (priv v1.12 §4.2.1):
//
//        rs1=x0, rs2=x0   all address spaces, all addresses, globals included
//        rs1=x0, rs2!=x0  the address space of rs2, globals *excluded*
//        rs1!=x0, rs2=x0  the VA's page, all address spaces, globals included
//        rs1!=x0, rs2!=x0 the VA's page in rs2's address space, globals excluded
//
//      "globals excluded" is exact, not conservative: the spec says an
//      SFENCE.VMA with rs2!=x0 need not flush global mappings, and this
//      implementation does not. Over-fencing is always legal, so the report
//      states this as *claimed exact* on the ASID dimension.
//
//      A non-canonical `rs1` (rs1!=x0) makes the instruction have no effect,
//      and this implementation takes that literally: nothing is invalidated.
//
//   2. `satp_write_i` -- one pulse per committed `satp` write. Writing `satp`
//      does *not* imply a TLB flush in the ISA (software must SFENCE.VMA), but
//      this implementation flushes conservatively so that no translation can
//      outlive the context that produced it. That is over-invalidation, and
//      therefore permitted.
//
// A privilege or `mstatus` (SUM/MXR) change is deliberately **not** an
// invalidation source: the translation is a property of the page table and the
// ASID, and the privilege-dependent part -- the permission decision -- is
// re-evaluated on every hit against the current privilege, SUM and MXR. The
// spec says those changes take effect immediately *without* an SFENCE.VMA, and
// re-evaluating the decision is what makes that true here.
//
// ------------------------------------------------------- stale in-flight walks
//
// The spec forbids creating a cache entry that a later SFENCE.VMA would have
// invalidated (priv v1.12 §4.2.1: "they must not create address-translation
// cache entries if those entries would have been invalidated by any SFENCE.VMA
// instruction executed by the hart since the speculative execution of the
// algorithm began"). Every invalidation therefore bumps `gen_q`, and a walk is
// tagged with the generation in force when the *walker accepted it*. A walk
// that completes under a different generation is **not installed**; its result
// may still be returned to the requester (the spec permits any translation
// valid since the most recent subsuming fence, and the requester is either
// older than the fence or about to be flushed by it), but no cache entry is
// created. `o_stale_ctr` counts these.
//
// A *cancelled* walk (`xl_cancel_i`) is the same class: the walker aborts, this
// module abandons the request, and nothing is installed.
//
// ---------------------------------------------------------------- hit or miss
//
// A presented request is served from the cache only when all of these hold:
// the tag matches (VPN and, unless the entry is global, ASID); the entry is
// valid with A=1; the shared permission rule passes for *this* kind, privilege,
// SUM and MXR; and, for a store, the cached D is set. Otherwise:
//
//   * tag match but permission fails -> a *page fault* of the access class is
//     returned directly. The PTE's permission bits cannot change without a
//     fence, so the walk would return the same fault; not walking is correct
//     and is not "a PTE error as a cache miss".
//   * tag match but D clear on a store (or A clear) -> a miss: the walk is what
//     performs the A/D update, and its result is what gets installed.
//   * no tag match -> a miss.
//
// Bare mode and M privilege bypass the cache entirely (they are forwarded
// straight to the walker, which answers them as passthroughs): there is no
// translation to cache, and the rest of the machine is unaffected by this
// module's presence.
//
// ---------------------------------------------------------------- geometry
//
// 16 entries, 8 sets x 2 ways, set index va[15:13]. Two ways is what lets two
// address spaces with the same virtual address coexist, which is what makes
// "a per-ASID fence leaves the other ASID's entry alone" observable as a hit.
// Replacement prefers an invalid way, then an in-place match, then a per-set
// round-robin bit.
//
// ------------------------------------------------------- mutant switches
//
//   MOSAIC_TLB_MUTANT_SFENCE_NOOP         an SFENCE.VMA pulse invalidates
//                                         nothing (the card's central failure)
//   MOSAIC_TLB_MUTANT_FENCE_WRONG_ADDR    a fence with an address invalidates
//                                         the *next* page, leaving the named
//                                         one stale
//   MOSAIC_TLB_MUTANT_CANCEL_IGNORED      a cancelled walk still completes and
//                                         installs its entry
//   MOSAIC_TLB_MUTANT_SATP_NO_FLUSH       a satp write does not invalidate
//   MOSAIC_TLB_MUTANT_STORE_IGNORES_DIRTY a store hits an entry whose D is
//                                         clear, so the PTE is never marked
//                                         dirty
//   MOSAIC_TLB_MUTANT_NONCANON_HIT        non-canonical VA bits [63:39] are
//                                         ignored on TLB lookup, allowing a
//                                         non-canonical alias to hit a warmed
//                                         entry matching xl_va_i[38:12]
// ============================================================================

`ifndef MOSAIC_TLB_SV_
`define MOSAIC_TLB_SV_

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

`include "mosaic_pkg.sv"

// `sfence_va_i`'s low 12 bits are the page offset, which an SFENCE.VMA's page
// granularity means nothing to us; the port exists at full width because it is
// an address. The suppression is stated once for the file.
/* verilator lint_off UNUSEDSIGNAL */

module mosaic_tlb #(
    parameter bit          ENABLE_PG16K  = 1'b1,
    parameter bit          PMP_IN_TLB_EN = 1'b0,
    parameter int unsigned TLB_SETS      = 16,
    parameter int unsigned TLB_WAYS      = 4
) (
    input  logic        clk,
    input  logic        rst,

    // ------------------------------------------------------- translation request
    // The walker's request interface, plus the ASID that belongs in the tag.
    input  logic        xl_req_valid_i,
    output logic        xl_req_ready_o,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    // The permission kind when it differs from the cause kind (HLVX: kind LOAD,
    // permission FETCH). It is forwarded to the walker; a V=1 request bypasses
    // this cache entirely, so the cached permission check below never sees it.
    input  logic [1:0]  xl_perm_kind_i = 2'b11,
    input  logic [1:0]  xl_priv_i,
    input  logic [3:0]  xl_satp_mode_i,
    input  logic [43:0] xl_satp_ppn_i,
    input  logic [15:0] xl_satp_asid_i,
    // ------------------------------------------------- two-stage context (H)
    // The virtualization mode and the VS/G-stage roots. Defaults keep every
    // existing instantiation at V=0 with both stages Bare, which is the
    // identity: the module is then a wire in front of the single-stage walker.
    // A translation made with V=1 is never cached -- the entry tag has no
    // virtualization identity -- so it is forwarded to the walker and the
    // result returned uncached.
    input  logic        xl_v_i = 1'b0,
    input  logic [3:0]  xl_vsatp_mode_i = 4'd0,
    input  logic [43:0] xl_vsatp_ppn_i = 44'd0,
    input  logic [3:0]  xl_hgatp_mode_i = 4'd0,
    input  logic [43:0] xl_hgatp_ppn_i = 44'd0,
    input  logic        xl_vs_sum_i = 1'b0,
    input  logic        xl_vs_mxr_i = 1'b0,
    input  logic        xl_sum_i,
    input  logic        xl_mxr_i,
    input  logic        xl_pbmte_i,
    input  logic        xl_vs_pbmte_i,
    input  logic        xl_cancel_i,

    output logic        xl_rsp_valid_o,
    input  logic        xl_rsp_ready_i,
    output logic [63:0] xl_pa_o,
    output logic        xl_fault_o,
    output logic [3:0]  xl_cause_o,
    output logic [63:0] xl_tval_o,
    output logic [3:0]  xl_perms_o,
    output logic [2:0]  xl_attr_o,
    // Svpbmt: the leaf's PBMT value (bits 62:61) of a successful translation,
    // 0 for Bare/M and for a fault. It travels with the translation and is
    // cached with it, because two aliases of one page with different memory
    // types are different translations.
    output logic [1:0]  xl_pbmt_o,
    output logic        xl_bare_o,
    // The fault is a guest-page fault: `xl_cause_o` holds the page-fault class
    // (12/13/15) and the architectural cause is class + 8 (20/21/23), with the
    // faulting guest physical address >> 2 on `xl_htval_o` (zero for a fault
    // with no determined GPA and for every non-guest fault).
    output logic        xl_guest_o,
    output logic [63:0] xl_htval_o,
    // The transformed instruction for htinst/mtinst of a guest-page fault: the
    // pseudoinstruction 0x3000 when the fault came from an implicit VS-stage
    // access with a nonzero htval, zero otherwise (hypervisor.tex Table
    // "Special pseudoinstruction values").
    output logic [63:0] xl_htinst_o,

    // --------------------------------------------------------- SFENCE.VMA
    // One pulse per executed SFENCE.VMA. `has_va`/`has_asid` are "rs1 != x0" /
    // "rs2 != x0", which is what distinguishes the four forms; a zero operand
    // value with its `has` bit clear means "all", not "page/ASID zero".
    input  logic        sfence_valid_i,
    input  logic [63:0] sfence_va_i,
    input  logic        sfence_has_va_i,
    input  logic [15:0] sfence_asid_i,
    input  logic        sfence_has_asid_i,

    // A committed `satp` write. One pulse; flushes the whole cache.
    input  logic        satp_write_i,

    // ------------------------------------------------------------ the PTE port
    // Passed through to the walker unchanged: the cache never issues a PTE
    // access of its own.
    output logic        pte_req_valid_o,
    input  logic        pte_req_ready_i,
    output logic        pte_req_we_o,
    output logic [63:0] pte_req_addr_o,
    output logic [63:0] pte_req_wdata_o,
    output logic [7:0]  pte_req_wstrb_o,
    input  logic        pte_rsp_valid_i,
    output logic        pte_rsp_ready_o,
    input  logic [63:0] pte_rsp_rdata_i,
    input  logic        pte_rsp_fault_i,
    input  logic        pte_rsp_cas_abort_i = 1'b0,

    // ------------------------------------------------------------- observability
    output logic        o_busy,
    output logic        o_hit,          // the presented request is a cache hit
    // The translated physical address the presented request *would* hit at,
    // combinationally, valid in the same cycle `o_hit` is high. It lets a
    // fetch-side stage consult the cache without paying the request handshake's
    // latency on the common (hit) path: the request port is driven with the PC
    // under translation, `o_hit`/`o_hit_pa` are the answer, and only a miss
    // enters the state machine. The data path does not use it and is unchanged.
    output logic [63:0] o_hit_pa,
    // The PBMT of the translation the combinational probe would hit at. Valid
    // in the same cycle `o_hit` is high, for the same reason `o_hit_pa` is.
    output logic [1:0]  o_hit_pbmt,
    output logic [31:0] o_hit_ctr,
    output logic [31:0] o_miss_ctr,
    output logic [31:0] o_perm_fault_ctr,
    output logic [31:0] o_install_ctr,
    output logic [31:0] o_evict_ctr,
    output logic [31:0] o_stale_ctr,    // walk results dropped by a generation
    output logic [31:0] o_sfence_ctr,
    output logic [31:0] o_satp_flush_ctr,
    output logic [31:0] o_cancel_ctr,
    output logic [15:0] o_gen,
    // The walker's own counters, so a case can attribute walks to the cache.
    output logic [31:0] o_walk_ctr,
    output logic [31:0] o_leaf_ctr,
    output logic [31:0] o_fault_ctr,
    output logic [31:0] o_ad_fault_ctr,
    output logic [31:0] o_walk_cancel_ctr,

    // Read-only combinational TLB-hit-only probe port (strictly zero state/PTW/AD updates).
    input  logic        probe_valid_i     = 1'b0,
    input  logic [63:0] probe_va_i        = 64'd0,
    input  logic [1:0]  probe_priv_i      = 2'd0,
    input  logic [3:0]  probe_satp_mode_i = 4'd0,
    input  logic [15:0] probe_satp_asid_i = 16'd0,
    input  logic        probe_sum_i       = 1'b0,
    input  logic        probe_mxr_i       = 1'b0,
    input  logic        probe_pbmte_i     = 1'b0,
    output logic        probe_hit_o,
    output logic [63:0] probe_pa_o,
    output logic        probe_perm_ok_o,
    output logic        probe_a_ok_o,
    output logic [1:0]  probe_pbmt_o,

    // Hardware 16 KiB granule (`PG16K`) runtime enable & PMP-in-TLB interface
    input  logic        pg16k_en_i          = 1'b0,
    input  logic        pmp_active_i        = 1'b0,
    input  logic        pmp_csr_flush_i     = 1'b0,
    input  logic        pmp_fill_valid_i    = 1'b0,
    input  logic        pmp_fill_base_uni_i = 1'b0,
    input  logic        pmp_fill_sup_uni_i  = 1'b0,
    input  logic [2:0]  pmp_fill_rwx_i      = 3'b111,
    input  logic        pmp_fill_locked_i   = 1'b0,
    input  logic        pmp_fill_matched_i  = 1'b0,

    // Wave 22: Two-stage V=1 VMID/VS-ASID identity, SMT TID tag, exact
    // HFENCE.VVMA / HFENCE.GVMA invalidation, independent per-stage PG16K,
    // Svadu, and Svvptc controls (all defaulted for 100% backward compat).
    input  logic [13:0] xl_hgatp_vmid_i       = 14'd0,
    input  logic [15:0] xl_vsatp_asid_i       = 16'd0,
    input  logic        xl_tid_i              = 1'b0,
    input  logic        tid_tag_en_i          = 1'b0,
    input  logic        tid_flush_valid_i     = 1'b0,
    input  logic        tid_flush_id_i        = 1'b0,

    input  logic        hfence_vvma_valid_i    = 1'b0,
    input  logic [63:0] hfence_vvma_va_i       = 64'd0,
    input  logic        hfence_vvma_has_va_i   = 1'b0,
    input  logic [15:0] hfence_vvma_asid_i     = 16'd0,
    input  logic        hfence_vvma_has_asid_i = 1'b0,
    input  logic [13:0] hfence_vvma_vmid_i     = 14'd0,

    input  logic        hfence_gvma_valid_i    = 1'b0,
    input  logic [63:0] hfence_gvma_gpa_i      = 64'd0,
    input  logic        hfence_gvma_has_gpa_i  = 1'b0,
    input  logic [13:0] hfence_gvma_vmid_i     = 14'd0,
    input  logic        hfence_gvma_has_vmid_i = 1'b0,

    input  logic        pg16k_split_en_i       = 1'b0,
    input  logic        hs_pg16k_en_i          = 1'b0,
    input  logic        vs_pg16k_en_i          = 1'b0,
    input  logic        g_pg16k_en_i           = 1'b0,
    input  logic        adue_en_i              = 1'b0,
    input  logic        vs_adue_en_i           = 1'b0,
    input  logic        svvptc_en_i            = 1'b0,
    // Zicfiss: shadow-stack PTE (R=0, W=1, X=0) enables & backward-compatible
    // packed pte_ss reporting on xl_tval_o[0] when !xl_fault_o (0 PINMISSING).
    input  logic        sse_en_i               = 1'b0,
    input  logic        vs_sse_en_i            = 1'b0,
    input  logic        xl_ss_op_i             = 1'b0,
    input  logic        xl_pte_ss_pack_en_i    = 1'b0,

    input  logic        probe_v_i              = 1'b0,
    input  logic [13:0] probe_vmid_i           = 14'd0,
    input  logic        probe_tid_i            = 1'b0,
    // W4 v3.0: Dual-Format Hardware PTW guest page-table format (hptw_guest_fmt 0x6C1)
    // 2'b00 = RV Sv39/Sv48, 2'b01 = ARMv8 4K 4-level, 2'b10 = x86-64 PML4 4-level, 2'b11 = reserved
    input  logic [1:0]  hptw_guest_fmt_i       = 2'b00
`ifdef MOSAIC_FORMAL_OBS
    ,
    input  logic [((TLB_SETS*TLB_WAYS)<=1 ? 1 : $clog2(TLB_SETS*TLB_WAYS))-1:0] f_obs_idx_i,
    output logic        f_obs_valid_o,
    output logic        f_obs_v_o,
    output logic [13:0] f_obs_vmid_o,
    output logic [15:0] f_obs_asid_o,
    output logic        f_obs_g_o,
    output logic        f_obs_pg16k_o,
    output logic        f_obs_sv48_o,
    output logic        f_obs_tid_o,
    output logic        f_hit_way_valid_o,
    output logic        f_hit_way_v_o,
    output logic [13:0] f_hit_way_vmid_o,
    output logic [15:0] f_hit_way_asid_o,
    output logic        f_hit_way_g_o,
    output logic        f_hit_way_vs_paged_o,
    output logic        f_hit_way_pg16k_o,
    output logic        f_hit_way_sv48_o,
    output logic        f_hit_way_tid_o,
    output logic        f_install_ok_o,
    output logic        f_walk_fault_o,
    output logic [((TLB_SETS*TLB_WAYS)<=1 ? 1 : $clog2(TLB_SETS*TLB_WAYS))-1:0] f_inst_idx_o
`endif
);

  // --------------------------------------------------------------- geometry
  localparam int unsigned TLB_ENTRIES = TLB_SETS * TLB_WAYS;   // default 64 (16x4)
  localparam int unsigned SET_W       = (TLB_SETS    <= 1) ? 1 : $clog2(TLB_SETS);
  localparam int unsigned WAY_W       = (TLB_WAYS    <= 1) ? 1 : $clog2(TLB_WAYS);
  localparam int unsigned IDX_W       = (TLB_ENTRIES <= 1) ? 1 : $clog2(TLB_ENTRIES);
  localparam bit          HAS_PMP     = (mosaic_cfg_pkg::MOSAIC_PMP_ENTRIES > 0);

  localparam logic [1:0] KIND_LOAD  = 2'd0;
  localparam logic [1:0] KIND_STORE = 2'd1;
  localparam logic [1:0] KIND_FETCH = 2'd2;

  localparam logic [1:0] PRIV_M = 2'b11;

  localparam logic [3:0] SATP_MODE_BARE = 4'd0;
  localparam logic [3:0] SATP_MODE_SV39 = 4'd8;
  localparam logic [3:0] SATP_MODE_SV48 = 4'd9;

`ifdef MOSAIC_TLB_MUTANT_CANCEL_IGNORED
  // NEGATIVE CONTROL: a cancel is not honoured, so the walk completes and
  // installs its entry -- "an entry installed from a cancelled walk".
  localparam logic CANCEL_IGNORED = 1'b1;
`else
  localparam logic CANCEL_IGNORED = 1'b0;
`endif

`ifdef MOSAIC_TLB_MUTANT_IGNORE_VMID
  localparam bit CHECK_VMID_HIT = 1'b0;
`else
  localparam bit CHECK_VMID_HIT = 1'b1;
`endif

  typedef enum logic [1:0] {
    ST_IDLE = 2'd0,
    ST_REQ  = 2'd1,   // offering the request to the walker
    ST_WAIT = 2'd2,   // taking the walker's result
    ST_DONE = 2'd3    // holding a response for the requester
  } state_e;

  state_e state_q;

  // ------------------------------------------------------------ the entries
  // Parallel arrays rather than an array of structs, so no assignment pattern
  // is needed to reset or install one (clean Yosys 0.69 elaboration).
  // Every entry is tagged with `{V, VMID[13:0], ASID[15:0], PG16K, SV48, TID}`
  // plus both VS-stage and G-stage permissions/attributes and GPA for exact
  // two-stage `V=1` caching and exact `HFENCE.VVMA` / `HFENCE.GVMA` matching.
  logic [TLB_ENTRIES-1:0] ent_valid_q;
  logic [TLB_ENTRIES-1:0] ent_v_q;
  logic [13:0]            ent_vmid_q     [0:TLB_ENTRIES-1];
  logic [15:0]            ent_asid_q     [0:TLB_ENTRIES-1];
  logic [TLB_ENTRIES-1:0] ent_tid_q;
  logic [TLB_ENTRIES-1:0] ent_g_q;
  logic [TLB_ENTRIES-1:0] ent_vs_paged_q;
  logic [TLB_ENTRIES-1:0] ent_g_paged_q;
  logic [TLB_ENTRIES-1:0] ent_sv48_q;
  logic [TLB_ENTRIES-1:0] ent_g_sv48_q;
  logic [TLB_ENTRIES-1:0] ent_vs_pg16k_q;
  logic [TLB_ENTRIES-1:0] ent_g_pg16k_q;
  logic [TLB_ENTRIES-1:0] ent_pg16k_q;
  logic [1:0]             ent_lvl_q      [0:TLB_ENTRIES-1];
  logic [1:0]             ent_g_lvl_q    [0:TLB_ENTRIES-1];
  logic [37:0]            ent_vpn_q      [0:TLB_ENTRIES-1]; // va[49:12]
  logic [37:0]            ent_gpa_q      [0:TLB_ENTRIES-1]; // gpa[49:12]
  logic [43:0]            ent_ppn_q      [0:TLB_ENTRIES-1]; // hpa[55:12]
  logic [3:0]             ent_perms_q    [0:TLB_ENTRIES-1];
  logic [TLB_ENTRIES-1:0] ent_a_q;
  logic [TLB_ENTRIES-1:0] ent_d_q;
  logic [1:0]             ent_pbmt_q     [0:TLB_ENTRIES-1];
  logic [3:0]             ent_g_perms_q  [0:TLB_ENTRIES-1];
  logic [TLB_ENTRIES-1:0] ent_g_a_q;
  logic [TLB_ENTRIES-1:0] ent_g_d_q;
  logic [1:0]             ent_g_pbmt_q   [0:TLB_ENTRIES-1];
  // PMP-in-TLB cached page-uniform protection attributes
  logic [TLB_ENTRIES-1:0] ent_pmp_valid_q;
  logic [2:0]             ent_pmp_rwx_q  [0:TLB_ENTRIES-1];
  logic [TLB_ENTRIES-1:0] ent_pmp_l_q;
  logic [TLB_ENTRIES-1:0] ent_pmp_m_q;

  logic                   last_inst_ok_q;
  logic [IDX_W-1:0]       last_inst_idx_q;
  logic [1:0]             last_inst_lvl_q;

  // Per-set round-robin victim pointer across `0 .. TLB_WAYS-1`.
  logic [WAY_W-1:0]       rr_q [0:TLB_SETS-1];

  // ---------------------------------------------------- the generation counter
  logic [15:0] gen_q;

  // --------------------------------------------------------- the request latch
  logic [63:0] va_q;
  logic [1:0]  kind_q;
  logic [1:0]  perm_kind_q;
  logic [1:0]  priv_q;
  logic [3:0]  mode_q;
  logic [43:0] ppn_q;
  logic [15:0] asid_q;
  logic [13:0] vmid_q;
  logic [15:0] vs_asid_q;
  logic        tid_q;
  logic        sum_q;
  logic        mxr_q;
  logic        pg16k_q;
  logic        pg16k_split_q;
  logic        hs_pg16k_q;
  logic        vs_pg16k_q;
  logic        g_pg16k_q;
  logic        idx_pg16k_q;
  logic        adue_q;
  logic        vs_adue_q;
  logic        svvptc_q;
  logic        sse_en_q;
  logic        vs_sse_en_q;
  logic        xl_ss_op_q;
  logic        vs_paged_q;
  logic        g_paged_q;
  logic        bypass_q;      // Bare / M / unsupported mode: forward, never cache
  logic [15:0] walk_gen_q;
  // The two-stage context, latched with the request.
  logic        v_q;
  logic [3:0]  vs_mode_q, hg_mode_q;
  logic [43:0] vs_ppn_q, hg_ppn_q;
  logic        vs_sum_q, vs_mxr_q;
  logic        pbmte_q, vs_pbmte_q;
  logic [1:0]  hptw_guest_fmt_q;
  logic [1:0]  hptw_guest_fmt_prev_q;

  // ------------------------------------------------------------ the response
  logic        rsp_valid_q;
  logic [63:0] rsp_pa_q;
  logic        rsp_fault_q;
  logic [3:0]  rsp_cause_q;
  logic [63:0] rsp_tval_q;
  logic [3:0]  rsp_perms_q;
  logic [2:0]  rsp_attr_q;
  logic [1:0]  rsp_pbmt_q;
  logic        rsp_bare_q;
  logic        rsp_pte_ss_q;
  logic        rsp_guest_q;
  logic [63:0] rsp_htval_q;
  logic [63:0] rsp_htinst_q;

  // ---------------------------------------------------------------- counters
  logic [31:0] hit_ctr_q, miss_ctr_q, perm_fault_ctr_q, install_ctr_q;
  logic [31:0] evict_ctr_q, stale_ctr_q, sfence_ctr_q, satp_flush_ctr_q;
  logic [31:0] cancel_ctr_q;

  // ------------------------------------------------------- the walker's ports
  logic        ptw_xl_req_valid;
  logic        ptw_xl_req_ready;
  logic        ptw_xl_rsp_valid;
  logic [63:0] ptw_xl_pa;
  logic        ptw_xl_fault;
  logic [4:0]  ptw_xl_cause;
  logic [63:0] ptw_xl_tval;
  logic [3:0]  ptw_xl_perms;
  logic [2:0]  ptw_xl_attr;
  logic [1:0]  ptw_xl_pbmt;
  logic        ptw_xl_bare;
  logic [1:0]  ptw_xl_level;
  logic        ptw_xl_eff_pg16k;
  logic [1:0]  ptw_xl_eff_level;
  logic [1:0]  ptw_xl_g_level;
  logic [63:0] ptw_xl_gpa;
  logic [3:0]  ptw_xl_vs_perms;
  logic [2:0]  ptw_xl_vs_attr;
  logic [1:0]  ptw_xl_vs_pbmt;
  logic [3:0]  ptw_xl_g_perms;
  logic [2:0]  ptw_xl_g_attr;
  logic [1:0]  ptw_xl_g_pbmt;
  logic        ptw_xl_guest;
  logic [63:0] ptw_xl_htval;
  logic [63:0] ptw_xl_htinst;
  logic        ptw_xl_cancel;
  logic [31:0] ptw_walk_ctr, ptw_leaf_ctr, ptw_fault_ctr, ptw_ad_fault_ctr;
  logic [31:0] ptw_cancel_ctr;

  logic hs_pg16k_eff_c, vs_pg16k_eff_c, g_pg16k_eff_c;
  logic hptw_fmt_is_4level_c, hptw_fmt_rsvd_c, hptw_guest_fmt_chg_c;
  assign hptw_fmt_is_4level_c = (hptw_guest_fmt_i == 2'b01) || (hptw_guest_fmt_i == 2'b10);
  assign hptw_fmt_rsvd_c      = (hptw_guest_fmt_i == 2'b11);
  assign hptw_guest_fmt_chg_c = (hptw_guest_fmt_i != hptw_guest_fmt_prev_q);
  assign hs_pg16k_eff_c = ENABLE_PG16K && (hptw_guest_fmt_i == 2'b00) &&
                          (pg16k_split_en_i ? hs_pg16k_en_i : pg16k_en_i);
  assign vs_pg16k_eff_c = ENABLE_PG16K && (hptw_guest_fmt_i == 2'b00) &&
                          (pg16k_split_en_i ? vs_pg16k_en_i : pg16k_en_i);
  assign g_pg16k_eff_c  = ENABLE_PG16K && (pg16k_split_en_i ? g_pg16k_en_i  : pg16k_en_i);

  function automatic logic [IDX_W-1:0] tlb_slot_idx(
      input logic [SET_W-1:0] s,
      input int unsigned      w
  );
    if (TLB_WAYS <= 1) begin
      tlb_slot_idx = IDX_W'(s);
    end else begin
      tlb_slot_idx = (IDX_W'(s) << WAY_W) | IDX_W'(w);
    end
  endfunction

  function automatic logic tlb_vpn_match(
      input logic [37:0] ent_vpn,
      input logic [37:0] req_vpn,
      input logic        pg16k,
      input logic [1:0]  lvl
  );
    if (pg16k) begin
      case (lvl)
        2'd3:    tlb_vpn_match = (ent_vpn[37:35] == req_vpn[37:35]);
        2'd2:    tlb_vpn_match = (ent_vpn[37:24] == req_vpn[37:24]);
        2'd1:    tlb_vpn_match = (ent_vpn[37:13] == req_vpn[37:13]);
        default: tlb_vpn_match = (ent_vpn[37:2]  == req_vpn[37:2]);
      endcase
    end else begin
      case (lvl)
        2'd3:    tlb_vpn_match = (ent_vpn[37:27] == req_vpn[37:27]);
        2'd2:    tlb_vpn_match = (ent_vpn[37:18] == req_vpn[37:18]);
        2'd1:    tlb_vpn_match = (ent_vpn[37:9]  == req_vpn[37:9]);
        default: tlb_vpn_match = (ent_vpn        == req_vpn);
      endcase
    end
  endfunction

  function automatic logic [63:0] tlb_compose_pa(
      input logic [43:0] ent_ppn,
      input logic [63:0] va,
      input logic        pg16k,
      input logic [1:0]  lvl
  );
    if (pg16k) begin
      case (lvl)
        2'd3:    tlb_compose_pa = {8'd0, ent_ppn[43:35], va[46:0]};
        2'd2:    tlb_compose_pa = {8'd0, ent_ppn[43:24], va[35:0]};
        2'd1:    tlb_compose_pa = {8'd0, ent_ppn[43:13], va[24:0]};
        default: tlb_compose_pa = {8'd0, ent_ppn[43:2],  va[13:0]};
      endcase
    end else begin
      case (lvl)
        2'd3:    tlb_compose_pa = {8'd0, ent_ppn[43:27], va[38:0]};
        2'd2:    tlb_compose_pa = {8'd0, ent_ppn[43:18], va[29:0]};
        2'd1:    tlb_compose_pa = {8'd0, ent_ppn[43:9],  va[20:0]};
        default: tlb_compose_pa = {8'd0, ent_ppn,        va[11:0]};
      endcase
    end
  endfunction

  function automatic logic tlb_pmp_allow(
      input logic       matched,
      input logic       locked,
      input logic [2:0] rwx,
      input logic [1:0] kind,
      input logic [1:0] perm_kind,
      input logic [1:0] priv
  );
    logic req_bit;
    if (perm_kind == KIND_FETCH)     req_bit = rwx[2];
    else if (kind == KIND_STORE)     req_bit = rwx[1];
    else                             req_bit = rwx[0];
    if (!HAS_PMP)                    tlb_pmp_allow = 1'b1;
    else if (!matched)               tlb_pmp_allow = (priv == PRIV_M);
    else if (!locked && (priv == PRIV_M)) tlb_pmp_allow = 1'b1;
    else                             tlb_pmp_allow = req_bit;
  endfunction

  // ==========================================================================
  // Invalidation: SFENCE.VMA (V=0), HFENCE.VVMA (V=1 VS), HFENCE.GVMA (V=1 G),
  // TID SMT flush, PMP CSR flush, and satp_write_i.
  // ==========================================================================
  logic                   sfence_is_sv48_c;
  logic                   sfence_canonical_c;
  logic                   sfence_effective_c;
  logic [37:0]            sfence_vpn_c;
  logic                   hf_vvma_is_sv48_c;
  logic                   hf_vvma_canonical_c;
  logic                   hf_vvma_effective_c;
  logic                   hf_gvma_in_range_c;
  logic                   hf_gvma_effective_c;
  logic                   tid_flush_eff_c;
  logic [TLB_ENTRIES-1:0] va_match_c;
  logic [TLB_ENTRIES-1:0] asid_match_c;
  logic [TLB_ENTRIES-1:0] sfence_kill_c;
  logic [TLB_ENTRIES-1:0] hf_vvma_kill_c;
  logic [TLB_ENTRIES-1:0] hf_gvma_kill_c;
  logic [TLB_ENTRIES-1:0] tid_kill_c;
  logic [TLB_ENTRIES-1:0] entry_kill_c;
  logic                   invalidate_any_c;

  assign sfence_is_sv48_c   = (probe_satp_mode_i == SATP_MODE_SV48) ||
                              (xl_satp_mode_i == SATP_MODE_SV48) ||
                              hptw_fmt_is_4level_c ||
                              (|(ent_valid_q & ~ent_v_q & ent_sv48_q));
  assign sfence_canonical_c = sfence_is_sv48_c
                              ? (sfence_va_i[63:48] == {16{sfence_va_i[47]}})
                              : (sfence_va_i[63:39] == {25{sfence_va_i[38]}});
  assign sfence_effective_c = !(sfence_has_va_i && !sfence_canonical_c);

  assign hf_vvma_is_sv48_c   = (xl_vsatp_mode_i == SATP_MODE_SV48) ||
                               hptw_fmt_is_4level_c ||
                               (|(ent_valid_q & ent_v_q & ent_sv48_q));
  assign hf_vvma_canonical_c = hf_vvma_is_sv48_c
                               ? (hfence_vvma_va_i[63:48] == {16{hfence_vvma_va_i[47]}})
                               : (hfence_vvma_va_i[63:39] == {25{hfence_vvma_va_i[38]}});
  assign hf_vvma_effective_c = !(hfence_vvma_has_va_i && !hf_vvma_canonical_c);

  assign hf_gvma_in_range_c  = (hfence_gvma_gpa_i[63:50] == 14'd0);
  assign hf_gvma_effective_c = !(hfence_gvma_has_gpa_i && !hf_gvma_in_range_c);

  assign tid_flush_eff_c     = tid_tag_en_i && tid_flush_valid_i;

`ifdef MOSAIC_TLB_MUTANT_FENCE_WRONG_ADDR
  assign sfence_vpn_c = sfence_va_i[49:12] + (hs_pg16k_eff_c ? 38'd4 : 38'd1);
`else
  assign sfence_vpn_c = sfence_va_i[49:12];
`endif

  always_comb begin : fence_match
    va_match_c   = {TLB_ENTRIES{1'b0}};
    asid_match_c = {TLB_ENTRIES{1'b0}};
    for (int unsigned i = 0; i < TLB_ENTRIES; i++) begin
      va_match_c[i]   = !sfence_has_va_i ||
                        tlb_vpn_match(ent_vpn_q[i], sfence_vpn_c, ent_pg16k_q[i], ent_lvl_q[i]);
      asid_match_c[i] = !sfence_has_asid_i || (ent_asid_q[i] == sfence_asid_i);
    end
  end

  always_comb begin : fence_kill
    logic vv_va_m, vv_asid_m, gv_vmid_m, gv_gpa_m;
    vv_va_m        = 1'b0;
    vv_asid_m      = 1'b0;
    gv_vmid_m      = 1'b0;
    gv_gpa_m       = 1'b0;
    sfence_kill_c  = {TLB_ENTRIES{1'b0}};
    hf_vvma_kill_c = {TLB_ENTRIES{1'b0}};
    hf_gvma_kill_c = {TLB_ENTRIES{1'b0}};
    tid_kill_c     = {TLB_ENTRIES{1'b0}};
`ifndef MOSAIC_TLB_MUTANT_SFENCE_NOOP
    if (sfence_valid_i && sfence_effective_c) begin
      for (int unsigned i = 0; i < TLB_ENTRIES; i++) begin
        if (ent_valid_q[i] && !ent_v_q[i]) begin
          if (sfence_has_asid_i) begin
            // A per-ASID SFENCE.VMA does not invalidate global mappings.
            if (va_match_c[i] && asid_match_c[i] && !ent_g_q[i])
              sfence_kill_c[i] = 1'b1;
          end else begin
            if (va_match_c[i]) sfence_kill_c[i] = 1'b1;
          end
        end
      end
    end
`endif
`ifndef MOSAIC_TLB_MUTANT_HFENCE_NOOP
    if (hfence_vvma_valid_i && hf_vvma_effective_c) begin
      for (int unsigned i = 0; i < TLB_ENTRIES; i++) begin
        if (ent_valid_q[i] && ent_v_q[i] && (ent_vmid_q[i] == hfence_vvma_vmid_i)) begin
          vv_va_m   = !hfence_vvma_has_va_i ||
                      tlb_vpn_match(ent_vpn_q[i], hfence_vvma_va_i[49:12],
                                    ent_pg16k_q[i], ent_lvl_q[i]);
          vv_asid_m = !hfence_vvma_has_asid_i ||
                      (!ent_g_q[i] && (ent_asid_q[i] == hfence_vvma_asid_i));
          if (vv_va_m && vv_asid_m) hf_vvma_kill_c[i] = 1'b1;
        end
      end
    end
    if (hfence_gvma_valid_i && hf_gvma_effective_c) begin
      for (int unsigned i = 0; i < TLB_ENTRIES; i++) begin
        if (ent_valid_q[i] && ent_v_q[i]) begin
          gv_vmid_m = !hfence_gvma_has_vmid_i || (ent_vmid_q[i] == hfence_gvma_vmid_i);
          gv_gpa_m  = !hfence_gvma_has_gpa_i ||
                      (ent_g_paged_q[i] &&
                       tlb_vpn_match(ent_gpa_q[i], hfence_gvma_gpa_i[49:12],
                                     ent_g_pg16k_q[i], ent_g_lvl_q[i]));
          if (gv_vmid_m && gv_gpa_m) hf_gvma_kill_c[i] = 1'b1;
        end
      end
    end
`endif
    if (tid_flush_eff_c) begin
      for (int unsigned i = 0; i < TLB_ENTRIES; i++) begin
        if (ent_valid_q[i] && (ent_tid_q[i] == tid_flush_id_i)) begin
          tid_kill_c[i] = 1'b1;
        end
      end
    end
    entry_kill_c = sfence_kill_c | hf_vvma_kill_c | hf_gvma_kill_c | tid_kill_c;
  end

`ifdef MOSAIC_TLB_MUTANT_SATP_NO_FLUSH
  assign invalidate_any_c = (sfence_valid_i && sfence_effective_c) ||
                            (hfence_vvma_valid_i && hf_vvma_effective_c) ||
                            (hfence_gvma_valid_i && hf_gvma_effective_c) ||
                            tid_flush_eff_c || hptw_guest_fmt_chg_c ||
                            (PMP_IN_TLB_EN && pmp_csr_flush_i);
`else
  assign invalidate_any_c = (sfence_valid_i && sfence_effective_c) ||
                            (hfence_vvma_valid_i && hf_vvma_effective_c) ||
                            (hfence_gvma_valid_i && hf_gvma_effective_c) ||
                            tid_flush_eff_c || satp_write_i || hptw_guest_fmt_chg_c ||
                            (PMP_IN_TLB_EN && pmp_csr_flush_i);
`endif

  // ==========================================================================
  // Hit detection on the presented request (V=0 single-stage & V=1 two-stage)
  // ==========================================================================
  logic             req_is_sv48_c;
  logic             req_mode_paged_c;
  logic             req_vs_sv48_c;
  logic             req_vs_paged_c;
  logic             req_g_sv48_c;
  logic             req_g_paged_c;
  logic             req_v1_supported_c;
  logic             req_idx_pg16k_c;
  logic [1:0]       eff_perm_kind_c;
  logic             bypass_c;
  logic             va_canon_c;
  logic [SET_W-1:0] set_c;
  logic             set_hit_c;
  logic [IDX_W-1:0] set_hit_idx_c;
  logic             sup_hit_c;
  logic [IDX_W-1:0] sup_idx_c;
  logic             any_tag_c;
  logic [IDX_W-1:0] hit_idx_c;
  logic             vs_perm_ok_c, g_perm_ok_c, a_ok_c, d_ok_sel_c, use_sel_c;
  logic             hit_c, perm_bad_c;
  logic             hit_pmp_known_c, hit_pmp_allow_c;
  logic [3:0]       hit_pmp_pack_c;
  logic [63:0]      hit_pa_c;
  logic [3:0]       hit_perms_c;
  logic [1:0]       hit_pbmt_c;
  logic [3:0]       page_cause_req_c;

  assign req_is_sv48_c      = (xl_satp_mode_i == SATP_MODE_SV48);
  assign req_mode_paged_c   = (xl_satp_mode_i == SATP_MODE_SV39) || req_is_sv48_c;
  assign req_vs_sv48_c      = (xl_vsatp_mode_i == SATP_MODE_SV48);
  assign req_vs_paged_c     = (xl_vsatp_mode_i == SATP_MODE_SV39) || req_vs_sv48_c;
  assign req_g_sv48_c       = (xl_hgatp_mode_i == SATP_MODE_SV48);
  assign req_g_paged_c      = (xl_hgatp_mode_i == SATP_MODE_SV39) || req_g_sv48_c;
  assign req_v1_supported_c = (req_vs_paged_c || (xl_vsatp_mode_i == SATP_MODE_BARE)) &&
                              (req_g_paged_c  || (xl_hgatp_mode_i == SATP_MODE_BARE)) &&
                              (req_vs_paged_c || req_g_paged_c);

  assign eff_perm_kind_c = (xl_perm_kind_i == 2'b11) ? xl_kind_i : xl_perm_kind_i;
  assign bypass_c        = (xl_priv_i == PRIV_M) ||
                           (xl_v_i ? !req_v1_supported_c : !req_mode_paged_c);

  always_comb begin : req_va_canon
    if (!xl_v_i) begin
      va_canon_c = (req_is_sv48_c || hptw_fmt_is_4level_c)
                   ? (xl_va_i[63:48] == {16{xl_va_i[47]}})
                   : (xl_va_i[63:39] == {25{xl_va_i[38]}});
    end else if (req_vs_paged_c) begin
      va_canon_c = (req_vs_sv48_c || hptw_fmt_is_4level_c)
                   ? (xl_va_i[63:48] == {16{xl_va_i[47]}})
                   : (xl_va_i[63:39] == {25{xl_va_i[38]}});
    end else begin
      va_canon_c = req_g_sv48_c
                   ? (xl_va_i[63:50] == 14'd0)
                   : (xl_va_i[63:41] == 23'd0);
    end
  end

  assign req_idx_pg16k_c = xl_v_i
      ? ((req_vs_paged_c && req_g_paged_c) ? (vs_pg16k_eff_c && g_pg16k_eff_c)
                                           : (req_vs_paged_c ? vs_pg16k_eff_c : g_pg16k_eff_c))
      : hs_pg16k_eff_c;
  assign set_c = req_idx_pg16k_c ? xl_va_i[14 +: SET_W] : xl_va_i[12 +: SET_W];

`ifdef MOSAIC_TLB_MUTANT_NONCANON_HIT
  localparam bit CHECK_CANON_HIT = 1'b0;
`else
  localparam bit CHECK_CANON_HIT = 1'b1;
`endif

  function automatic logic tlb_tag_match_at(
      input logic [IDX_W-1:0] idx,
      input logic             req_v,
      input logic [13:0]      req_vmid,
      input logic [15:0]      req_asid,
      input logic [15:0]      req_vs_asid,
      input logic             req_tid,
      input logic             req_sv48,
      input logic             req_vs_paged,
      input logic             req_g_paged,
      input logic             req_vs_sv48,
      input logic             req_g_sv48,
      input logic             req_hs_pg16k,
      input logic             req_vs_pg16k,
      input logic             req_g_pg16k,
      input logic [37:0]      req_vpn
  );
    logic ctx_ok;
    if (!ent_valid_q[idx] || (ent_v_q[idx] != req_v) ||
        (tid_tag_en_i && (ent_tid_q[idx] != req_tid))) begin
      ctx_ok = 1'b0;
    end else if (!req_v) begin
      ctx_ok = (ent_sv48_q[idx] == req_sv48) &&
               (ent_vs_pg16k_q[idx] == req_hs_pg16k) &&
               (ent_g_q[idx] || (ent_asid_q[idx] == req_asid));
    end else begin
      ctx_ok = (!CHECK_VMID_HIT || (ent_vmid_q[idx] == req_vmid)) &&
               (ent_vs_paged_q[idx] == req_vs_paged) &&
               (ent_g_paged_q[idx]  == req_g_paged) &&
               (!req_vs_paged || (ent_sv48_q[idx]     == req_vs_sv48)) &&
               (!req_g_paged  || (ent_g_sv48_q[idx]   == req_g_sv48)) &&
               (!req_vs_paged || (ent_vs_pg16k_q[idx] == req_vs_pg16k)) &&
               (!req_g_paged  || (ent_g_pg16k_q[idx]  == req_g_pg16k)) &&
               (!req_vs_paged || ent_g_q[idx] || (ent_asid_q[idx] == req_vs_asid));
    end
    tlb_tag_match_at = ctx_ok &&
                       tlb_vpn_match(ent_vpn_q[idx], req_vpn, ent_pg16k_q[idx], ent_lvl_q[idx]);
  endfunction

  always_comb begin : set_and_superpage_lookup
    set_hit_c     = 1'b0;
    set_hit_idx_c = {IDX_W{1'b0}};
    for (int unsigned w = 0; w < TLB_WAYS; w++) begin
      logic [IDX_W-1:0] widx;
      widx = tlb_slot_idx(set_c, w);
      if (!set_hit_c && (!CHECK_CANON_HIT || va_canon_c) &&
          tlb_tag_match_at(widx, xl_v_i, xl_hgatp_vmid_i, xl_satp_asid_i,
                           xl_vsatp_asid_i, xl_tid_i, req_is_sv48_c,
                           req_vs_paged_c, req_g_paged_c, req_vs_sv48_c, req_g_sv48_c,
                           hs_pg16k_eff_c, vs_pg16k_eff_c, g_pg16k_eff_c,
                           xl_va_i[49:12])) begin
        set_hit_c     = 1'b1;
        set_hit_idx_c = widx;
      end
    end

    sup_hit_c = 1'b0;
    sup_idx_c = {IDX_W{1'b0}};
    for (int unsigned i = 0; i < TLB_ENTRIES; i++) begin
      if (!sup_hit_c && (!CHECK_CANON_HIT || va_canon_c) &&
          ((ent_lvl_q[i] != 2'd0) || (ent_pg16k_q[i] != req_idx_pg16k_c)) &&
          tlb_tag_match_at(IDX_W'(i), xl_v_i, xl_hgatp_vmid_i, xl_satp_asid_i,
                           xl_vsatp_asid_i, xl_tid_i, req_is_sv48_c,
                           req_vs_paged_c, req_g_paged_c, req_vs_sv48_c, req_g_sv48_c,
                           hs_pg16k_eff_c, vs_pg16k_eff_c, g_pg16k_eff_c,
                           xl_va_i[49:12])) begin
        sup_hit_c = 1'b1;
        sup_idx_c = IDX_W'(i);
      end
    end
  end

  assign any_tag_c = set_hit_c || sup_hit_c;
  assign hit_idx_c = set_hit_c ? set_hit_idx_c : sup_idx_c;

  logic             hit_pte_ss_c;
  assign hit_pte_ss_c = (!xl_v_i || req_vs_paged_c) && (ent_perms_q[hit_idx_c][3:1] == 3'b010);

  always_comb begin : hit_perm_eval
    if (!xl_v_i) begin
      vs_perm_ok_c = mosaic_pkg::leaf_perm_ok(ent_perms_q[hit_idx_c], xl_kind_i,
                                              eff_perm_kind_c, xl_priv_i, xl_sum_i, xl_mxr_i) &&
                     (sse_en_i || !hit_pte_ss_c) &&
                     (hptw_fmt_is_4level_c || xl_pbmte_i || (ent_pbmt_q[hit_idx_c] == 2'd0));
      g_perm_ok_c  = 1'b1;
      a_ok_c       = ent_a_q[hit_idx_c];
      d_ok_sel_c   = (xl_kind_i != KIND_STORE) || ent_d_q[hit_idx_c];
      hit_pbmt_c   = ent_pbmt_q[hit_idx_c];
    end else begin
      vs_perm_ok_c = !req_vs_paged_c ||
                     (mosaic_pkg::leaf_perm_ok(ent_perms_q[hit_idx_c], xl_kind_i,
                                               eff_perm_kind_c, xl_priv_i,
                                               xl_vs_sum_i, xl_vs_mxr_i | xl_mxr_i) &&
                      (vs_sse_en_i || !hit_pte_ss_c) &&
                      (hptw_fmt_is_4level_c || xl_vs_pbmte_i || (ent_pbmt_q[hit_idx_c] == 2'd0)));
      g_perm_ok_c  = !req_g_paged_c ||
                     (mosaic_pkg::leaf_perm_ok(ent_g_perms_q[hit_idx_c], xl_kind_i,
                                               eff_perm_kind_c, 2'b00, 1'b0, xl_mxr_i) &&
                      (xl_pbmte_i || (ent_g_pbmt_q[hit_idx_c] == 2'd0)));
      a_ok_c       = (!req_vs_paged_c || ent_a_q[hit_idx_c]) &&
                     (!req_g_paged_c  || ent_g_a_q[hit_idx_c]);
      d_ok_sel_c   = (xl_kind_i != KIND_STORE) ||
                     ((!req_vs_paged_c || ent_d_q[hit_idx_c]) &&
                      (!req_g_paged_c  || ent_g_d_q[hit_idx_c]));
      hit_pbmt_c   = (req_vs_paged_c && (ent_pbmt_q[hit_idx_c] != 2'd0))
                     ? ent_pbmt_q[hit_idx_c]
                     : (req_g_paged_c ? ent_g_pbmt_q[hit_idx_c] : ent_pbmt_q[hit_idx_c]);
    end
  end

`ifdef MOSAIC_TLB_MUTANT_STORE_IGNORES_DIRTY
  assign use_sel_c  = any_tag_c && vs_perm_ok_c && g_perm_ok_c && a_ok_c;
`else
  assign use_sel_c  = any_tag_c && vs_perm_ok_c && g_perm_ok_c && a_ok_c && d_ok_sel_c;
`endif

  assign hit_c      = !bypass_c && !invalidate_any_c && !hptw_fmt_rsvd_c && use_sel_c;
  // On a V=1 G-stage permission mismatch (`vs_perm_ok_c && !g_perm_ok_c`), miss
  // to the walker so `mosaic_ptw2` reports exact guest-page-fault `htval`.
  assign perm_bad_c = !bypass_c && !invalidate_any_c && !hptw_fmt_rsvd_c && !hit_c &&
                      (any_tag_c && !vs_perm_ok_c);

  assign hit_pmp_known_c = !PMP_IN_TLB_EN ? 1'b1 : ent_pmp_valid_q[hit_idx_c];
  assign hit_pmp_allow_c = !PMP_IN_TLB_EN ? 1'b1
                         : tlb_pmp_allow(ent_pmp_m_q[hit_idx_c], ent_pmp_l_q[hit_idx_c],
                                         ent_pmp_rwx_q[hit_idx_c], xl_kind_i,
                                         eff_perm_kind_c, xl_priv_i);
  assign hit_pmp_pack_c  = {hit_pmp_known_c, hit_pmp_allow_c,
                            ent_pmp_m_q[hit_idx_c], ent_pmp_l_q[hit_idx_c]};

  assign hit_pa_c    = tlb_compose_pa(ent_ppn_q[hit_idx_c], xl_va_i,
                                      ent_pg16k_q[hit_idx_c], ent_lvl_q[hit_idx_c]);
  assign hit_perms_c = PMP_IN_TLB_EN ? hit_pmp_pack_c : ent_perms_q[hit_idx_c];

  always_comb begin : page_cause
    case (xl_kind_i)
      KIND_STORE: page_cause_req_c = 4'd15;
      KIND_FETCH: page_cause_req_c = 4'd12;
      default:    page_cause_req_c = 4'd13;
    endcase
  end

  assign o_hit      = hit_c && (!PMP_IN_TLB_EN || (hit_pmp_known_c && hit_pmp_allow_c));
  assign o_hit_pa   = hit_pa_c;
  assign o_hit_pbmt = hit_pbmt_c;

  // --------------------------------------------------------------------------
  // Read-only combinational TLB-hit-only probe port (KIND_LOAD permissions)
  // --------------------------------------------------------------------------
  logic             probe_is_sv48_c;
  logic             probe_mode_paged_c;
  logic             probe_va_canon_c;
  logic [SET_W-1:0] probe_set_c;
  logic             probe_set_hit_c, probe_sup_hit_c, probe_hit_c;
  logic [IDX_W-1:0] probe_set_idx_c, probe_sup_idx_c, probe_hit_idx_c;
  logic             probe_pmp_ok_c;

  logic             probe_idx_pg16k_c;
  logic             probe_vs_pg16k_c;
  assign probe_is_sv48_c    = (probe_satp_mode_i == SATP_MODE_SV48);
  assign probe_mode_paged_c = (probe_satp_mode_i == SATP_MODE_SV39) || probe_is_sv48_c;
  assign probe_va_canon_c   = (probe_is_sv48_c || hptw_fmt_is_4level_c)
                              ? (probe_va_i[63:48] == {16{probe_va_i[47]}})
                              : (probe_va_i[63:39] == {25{probe_va_i[38]}});
  assign probe_vs_pg16k_c   = probe_v_i ? vs_pg16k_eff_c : hs_pg16k_eff_c;
  assign probe_idx_pg16k_c  = probe_v_i ? (vs_pg16k_eff_c && g_pg16k_eff_c) : hs_pg16k_eff_c;
  assign probe_set_c        = probe_idx_pg16k_c ? probe_va_i[14 +: SET_W] : probe_va_i[12 +: SET_W];

  always_comb begin : probe_lookup
    logic probe_en;
    probe_en        = probe_valid_i && !invalidate_any_c &&
                      probe_mode_paged_c && (probe_priv_i != PRIV_M) && probe_va_canon_c;
    probe_set_hit_c = 1'b0;
    probe_set_idx_c = {IDX_W{1'b0}};
    for (int unsigned w = 0; w < TLB_WAYS; w++) begin
      logic [IDX_W-1:0] widx;
      widx = tlb_slot_idx(probe_set_c, w);
      if (probe_en && !probe_set_hit_c &&
          ent_valid_q[widx] && (ent_v_q[widx] == probe_v_i) &&
          (!probe_v_i || !CHECK_VMID_HIT || (ent_vmid_q[widx] == probe_vmid_i)) &&
          (!tid_tag_en_i || (ent_tid_q[widx] == probe_tid_i)) &&
          (ent_sv48_q[widx] == probe_is_sv48_c) &&
          (ent_vs_pg16k_q[widx] == probe_vs_pg16k_c) &&
          tlb_vpn_match(ent_vpn_q[widx], probe_va_i[49:12],
                        ent_pg16k_q[widx], ent_lvl_q[widx]) &&
          (ent_g_q[widx] || (ent_asid_q[widx] == probe_satp_asid_i))) begin
        probe_set_hit_c = 1'b1;
        probe_set_idx_c = widx;
      end
    end

    probe_sup_hit_c = 1'b0;
    probe_sup_idx_c = {IDX_W{1'b0}};
    for (int unsigned i = 0; i < TLB_ENTRIES; i++) begin
      if (probe_en && !probe_sup_hit_c &&
          ent_valid_q[i] && ((ent_lvl_q[i] != 2'd0) || (ent_pg16k_q[i] != probe_idx_pg16k_c)) &&
          (ent_v_q[i] == probe_v_i) &&
          (!probe_v_i || !CHECK_VMID_HIT || (ent_vmid_q[i] == probe_vmid_i)) &&
          (!tid_tag_en_i || (ent_tid_q[i] == probe_tid_i)) &&
          (ent_sv48_q[i] == probe_is_sv48_c) &&
          (ent_vs_pg16k_q[i] == probe_vs_pg16k_c) &&
          tlb_vpn_match(ent_vpn_q[i], probe_va_i[49:12], ent_pg16k_q[i], ent_lvl_q[i]) &&
          (ent_g_q[i] || (ent_asid_q[i] == probe_satp_asid_i))) begin
        probe_sup_hit_c = 1'b1;
        probe_sup_idx_c = IDX_W'(i);
      end
    end
  end

  assign probe_hit_c     = probe_set_hit_c || probe_sup_hit_c;
  assign probe_hit_idx_c = probe_set_hit_c ? probe_set_idx_c : probe_sup_idx_c;
  assign probe_pmp_ok_c  = !PMP_IN_TLB_EN ? 1'b1
                         : (ent_pmp_valid_q[probe_hit_idx_c] &&
                            tlb_pmp_allow(ent_pmp_m_q[probe_hit_idx_c],
                                          ent_pmp_l_q[probe_hit_idx_c],
                                          ent_pmp_rwx_q[probe_hit_idx_c],
                                          KIND_LOAD, KIND_LOAD, probe_priv_i));

  assign probe_hit_o     = probe_hit_c;
  assign probe_pa_o      = probe_hit_c
                         ? tlb_compose_pa(ent_ppn_q[probe_hit_idx_c], probe_va_i,
                                          ent_pg16k_q[probe_hit_idx_c], ent_lvl_q[probe_hit_idx_c])
                         : 64'd0;
  assign probe_perm_ok_o = probe_hit_c && probe_pmp_ok_c &&
                           mosaic_pkg::leaf_perm_ok(ent_perms_q[probe_hit_idx_c],
                                                    KIND_LOAD, KIND_LOAD,
                                                    probe_priv_i, probe_sum_i, probe_mxr_i) &&
                           ((probe_v_i ? vs_sse_en_i : sse_en_i) ||
                            (ent_perms_q[probe_hit_idx_c][3:1] != 3'b010)) &&
                           (hptw_fmt_is_4level_c || probe_pbmte_i || (ent_pbmt_q[probe_hit_idx_c] == 2'd0));
  assign probe_a_ok_o    = probe_hit_c && ent_a_q[probe_hit_idx_c];
  assign probe_pbmt_o    = probe_hit_c ? ent_pbmt_q[probe_hit_idx_c] : 2'd0;

  // ==========================================================================
  // The install decision (parameterized TLB_SETS x TLB_WAYS)
  // ==========================================================================
  logic             walk_rsp_take_c;
  logic             install_ok_c;
  logic [SET_W-1:0] iset_c;
  logic             inst_set_match_c, inst_sup_match_c, inst_free_found_c;
  logic [IDX_W-1:0] inst_set_idx_c, inst_sup_idx_c, inst_free_idx_c, inst_rr_idx_c;
  logic [IDX_W-1:0] inst_idx_c;
  logic             inst_is_evict_c;

  assign walk_rsp_take_c = (state_q == ST_WAIT) && ptw_xl_rsp_valid;
  assign iset_c          = idx_pg16k_q ? va_q[14 +: SET_W] : va_q[12 +: SET_W];
  assign inst_rr_idx_c   = tlb_slot_idx(iset_c, int'(rr_q[iset_c]));

  always_comb begin : install_slot_pick
    inst_set_match_c  = 1'b0;
    inst_set_idx_c    = {IDX_W{1'b0}};
    inst_free_found_c = 1'b0;
    inst_free_idx_c   = {IDX_W{1'b0}};
    for (int unsigned w = 0; w < TLB_WAYS; w++) begin
      logic [IDX_W-1:0] widx;
      widx = tlb_slot_idx(iset_c, w);
      if (!inst_set_match_c &&
          tlb_tag_match_at(widx, v_q, vmid_q, asid_q, vs_asid_q, tid_q,
                           (mode_q == SATP_MODE_SV48), vs_paged_q, g_paged_q,
                           (vs_mode_q == SATP_MODE_SV48), (hg_mode_q == SATP_MODE_SV48),
                           hs_pg16k_q, vs_pg16k_q, g_pg16k_q, va_q[49:12])) begin
        inst_set_match_c = 1'b1;
        inst_set_idx_c   = widx;
      end
      if (!inst_free_found_c && !ent_valid_q[widx]) begin
        inst_free_found_c = 1'b1;
        inst_free_idx_c   = widx;
      end
    end

    inst_sup_match_c = 1'b0;
    inst_sup_idx_c   = {IDX_W{1'b0}};
    for (int unsigned i = 0; i < TLB_ENTRIES; i++) begin
      if (!inst_sup_match_c &&
          ((ent_lvl_q[i] != 2'd0) || (ent_pg16k_q[i] != idx_pg16k_q)) &&
          tlb_tag_match_at(IDX_W'(i), v_q, vmid_q, asid_q, vs_asid_q, tid_q,
                           (mode_q == SATP_MODE_SV48), vs_paged_q, g_paged_q,
                           (vs_mode_q == SATP_MODE_SV48), (hg_mode_q == SATP_MODE_SV48),
                           hs_pg16k_q, vs_pg16k_q, g_pg16k_q, va_q[49:12])) begin
        inst_sup_match_c = 1'b1;
        inst_sup_idx_c   = IDX_W'(i);
      end
    end

    if (inst_set_match_c)       inst_idx_c = inst_set_idx_c;
    else if (inst_sup_match_c)  inst_idx_c = inst_sup_idx_c;
    else if (inst_free_found_c) inst_idx_c = inst_free_idx_c;
    else                        inst_idx_c = inst_rr_idx_c;

    inst_is_evict_c = !inst_set_match_c && !inst_sup_match_c && !inst_free_found_c;
  end

`ifdef MOSAIC_TLB_MUTANT_SVVPTC_NEG_CACHE
  // NEGATIVE CONTROL (Svvptc): caches faulting/invalid PTEs instead of
  // refusing to cache negative translations!
  assign install_ok_c = walk_rsp_take_c && !ptw_xl_bare &&
                        !bypass_q && !invalidate_any_c && (gen_q == walk_gen_q);
`else
  // Svvptc: faulting (including V=0 invalid) translations are NEVER installed.
  assign install_ok_c = walk_rsp_take_c && !ptw_xl_fault && !ptw_xl_bare &&
                        !bypass_q && !invalidate_any_c && (gen_q == walk_gen_q);
`endif

  // ==========================================================================
  // The walker
  // ==========================================================================
  assign ptw_xl_req_valid = (state_q == ST_REQ) && !ptw_xl_cancel;
`ifdef MOSAIC_TLB_MUTANT_CANCEL_IGNORED
  assign ptw_xl_cancel = 1'b0;
`else
  assign ptw_xl_cancel = xl_cancel_i &&
                         ((state_q == ST_REQ) || (state_q == ST_WAIT));
`endif

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_ptw2 #(
      .ENABLE_PG16K    (ENABLE_PG16K)
  ) u_xl (
      .clk             (clk),
      .rst             (rst),
      .xl_req_valid_i  (ptw_xl_req_valid),
      .xl_req_ready_o  (ptw_xl_req_ready),
      .xl_va_i         (va_q),
      .xl_kind_i       (kind_q),
      .xl_perm_kind_i  (perm_kind_q),
      .xl_priv_i       (priv_q),
      .xl_satp_mode_i  (mode_q),
      .xl_satp_ppn_i   (ppn_q),
      .xl_v_i          (v_q),
      .xl_vsatp_mode_i (vs_mode_q),
      .xl_vsatp_ppn_i  (vs_ppn_q),
      .xl_hgatp_mode_i (hg_mode_q),
      .xl_hgatp_ppn_i  (hg_ppn_q),
      .xl_sum_i        (sum_q),
      .xl_mxr_i        (mxr_q),
      .xl_vs_sum_i     (vs_sum_q),
      .xl_vs_mxr_i     (vs_mxr_q),
      .xl_pbmte_i      (pbmte_q),
      .xl_vs_pbmte_i   (vs_pbmte_q),
      .pg16k_en_i      (pg16k_q),
      .pg16k_split_en_i(pg16k_split_q),
      .hs_pg16k_en_i   (hs_pg16k_q),
      .vs_pg16k_en_i   (vs_pg16k_q),
      .g_pg16k_en_i    (g_pg16k_q),
      .adue_en_i       (adue_q),
      .vs_adue_en_i    (vs_adue_q),
      .svvptc_en_i     (svvptc_q),
      .sse_en_i        (sse_en_q),
      .vs_sse_en_i     (vs_sse_en_q),
      .xl_ss_op_i      (xl_ss_op_q),
      .hptw_guest_fmt_i(hptw_guest_fmt_q),
      .xl_cancel_i     (ptw_xl_cancel),
      .xl_rsp_valid_o  (ptw_xl_rsp_valid),
      .xl_rsp_ready_i  (1'b1),
      .xl_pa_o         (ptw_xl_pa),
      .xl_fault_o      (ptw_xl_fault),
      .xl_cause_o      (ptw_xl_cause),
      .xl_tval_o       (ptw_xl_tval),
      .xl_perms_o      (ptw_xl_perms),
      .xl_attr_o       (ptw_xl_attr),
      .xl_pbmt_o       (ptw_xl_pbmt),
      .xl_bare_o       (ptw_xl_bare),
      .xl_level_o      (ptw_xl_level),
      .xl_eff_pg16k_o  (ptw_xl_eff_pg16k),
      .xl_eff_level_o  (ptw_xl_eff_level),
      .xl_g_level_o    (ptw_xl_g_level),
      .xl_gpa_o        (ptw_xl_gpa),
      .xl_vs_perms_o   (ptw_xl_vs_perms),
      .xl_vs_attr_o    (ptw_xl_vs_attr),
      .xl_vs_pbmt_o    (ptw_xl_vs_pbmt),
      .xl_g_perms_o    (ptw_xl_g_perms),
      .xl_g_attr_o     (ptw_xl_g_attr),
      .xl_g_pbmt_o     (ptw_xl_g_pbmt),
      .xl_guest_o      (ptw_xl_guest),
      .xl_htval_o      (ptw_xl_htval),
      .xl_htinst_o     (ptw_xl_htinst),
      .pte_req_valid_o (pte_req_valid_o),
      .pte_req_ready_i (pte_req_ready_i),
      .pte_req_we_o    (pte_req_we_o),
      .pte_req_addr_o  (pte_req_addr_o),
      .pte_req_wdata_o (pte_req_wdata_o),
      .pte_req_wstrb_o (pte_req_wstrb_o),
      .pte_rsp_valid_i (pte_rsp_valid_i),
      .pte_rsp_ready_o (pte_rsp_ready_o),
      .pte_rsp_rdata_i     (pte_rsp_rdata_i),
      .pte_rsp_fault_i     (pte_rsp_fault_i),
      .pte_rsp_cas_abort_i (pte_rsp_cas_abort_i),
      .o_busy          (),
      .o_walk_ctr      (ptw_walk_ctr),
      .o_guest_fault_ctr (),
      .o_leaf_ctr      (ptw_leaf_ctr),
      .o_fault_ctr     (ptw_fault_ctr),
      .o_ad_fault_ctr  (ptw_ad_fault_ctr),
      .o_cancel_ctr    (ptw_cancel_ctr)
`ifdef MOSAIC_FORMAL_OBS
      ,
      .f_v_eff_o       (),
      .f_vs_paged_o    (),
      .f_g_paged_o     (),
      .f_vs_pg16k_o    (),
      .f_g_pg16k_o     (),
      .f_vs_level_o    ()
`endif
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ==========================================================================
  // Outputs
  // ==========================================================================
  assign xl_req_ready_o = (state_q == ST_IDLE) && ptw_xl_req_ready;
  assign xl_rsp_valid_o = rsp_valid_q;
  assign xl_pa_o        = rsp_pa_q;
  assign xl_fault_o     = rsp_fault_q;
  assign xl_cause_o     = rsp_cause_q;
  assign xl_tval_o      = (xl_pte_ss_pack_en_i && !rsp_fault_q) ? {63'd0, rsp_pte_ss_q} : rsp_tval_q;
  assign xl_perms_o     = rsp_perms_q;
  assign xl_attr_o      = PMP_IN_TLB_EN ? {last_inst_ok_q, last_inst_lvl_q} : rsp_attr_q;
  assign xl_pbmt_o      = rsp_pbmt_q;
  assign xl_bare_o      = rsp_bare_q;
  assign xl_guest_o     = rsp_guest_q;
  assign xl_htval_o     = rsp_htval_q;
  assign xl_htinst_o    = rsp_htinst_q;

  assign o_busy           = (state_q != ST_IDLE);
  assign o_hit_ctr        = hit_ctr_q;
  assign o_miss_ctr       = miss_ctr_q;
  assign o_perm_fault_ctr = perm_fault_ctr_q;
  assign o_install_ctr    = install_ctr_q;
  assign o_evict_ctr      = evict_ctr_q;
  assign o_stale_ctr      = stale_ctr_q;
  assign o_sfence_ctr     = sfence_ctr_q;
  assign o_satp_flush_ctr = satp_flush_ctr_q;
  assign o_cancel_ctr     = cancel_ctr_q;
  assign o_gen            = gen_q;
  assign o_walk_ctr       = ptw_walk_ctr;
  assign o_leaf_ctr       = ptw_leaf_ctr;
  assign o_fault_ctr      = ptw_fault_ctr;
  assign o_ad_fault_ctr   = ptw_ad_fault_ctr;
  assign o_walk_cancel_ctr = ptw_cancel_ctr;

`ifdef MOSAIC_FORMAL_OBS
  assign f_obs_valid_o        = ent_valid_q[f_obs_idx_i];
  assign f_obs_v_o            = ent_v_q[f_obs_idx_i];
  assign f_obs_vmid_o         = ent_vmid_q[f_obs_idx_i];
  assign f_obs_asid_o         = ent_asid_q[f_obs_idx_i];
  assign f_obs_g_o            = ent_g_q[f_obs_idx_i];
  assign f_obs_pg16k_o        = ent_vs_pg16k_q[f_obs_idx_i];
  assign f_obs_sv48_o         = ent_sv48_q[f_obs_idx_i];
  assign f_obs_tid_o          = ent_tid_q[f_obs_idx_i];
  assign f_hit_way_valid_o    = ent_valid_q[hit_idx_c];
  assign f_hit_way_v_o        = ent_v_q[hit_idx_c];
  assign f_hit_way_vmid_o     = ent_vmid_q[hit_idx_c];
  assign f_hit_way_asid_o     = ent_asid_q[hit_idx_c];
  assign f_hit_way_g_o        = ent_g_q[hit_idx_c];
  assign f_hit_way_vs_paged_o = ent_vs_paged_q[hit_idx_c];
  assign f_hit_way_pg16k_o    = ent_vs_pg16k_q[hit_idx_c];
  assign f_hit_way_sv48_o     = ent_sv48_q[hit_idx_c];
  assign f_hit_way_tid_o      = ent_tid_q[hit_idx_c];
  assign f_install_ok_o       = install_ok_c;
  assign f_walk_fault_o       = walk_rsp_take_c && ptw_xl_fault;
  assign f_inst_idx_o         = inst_idx_c;
`endif

  // ==========================================================================
  // The state machine and the entries
  // ==========================================================================
  always_ff @(posedge clk) begin
    if (rst) begin
      state_q          <= ST_IDLE;
      ent_valid_q      <= {TLB_ENTRIES{1'b0}};
      ent_v_q          <= {TLB_ENTRIES{1'b0}};
      ent_tid_q        <= {TLB_ENTRIES{1'b0}};
      ent_g_q          <= {TLB_ENTRIES{1'b0}};
      ent_vs_paged_q   <= {TLB_ENTRIES{1'b0}};
      ent_g_paged_q    <= {TLB_ENTRIES{1'b0}};
      ent_sv48_q       <= {TLB_ENTRIES{1'b0}};
      ent_g_sv48_q     <= {TLB_ENTRIES{1'b0}};
      ent_vs_pg16k_q   <= {TLB_ENTRIES{1'b0}};
      ent_g_pg16k_q    <= {TLB_ENTRIES{1'b0}};
      ent_pg16k_q      <= {TLB_ENTRIES{1'b0}};
      ent_a_q          <= {TLB_ENTRIES{1'b0}};
      ent_d_q          <= {TLB_ENTRIES{1'b0}};
      ent_g_a_q        <= {TLB_ENTRIES{1'b0}};
      ent_g_d_q        <= {TLB_ENTRIES{1'b0}};
      ent_pmp_valid_q  <= {TLB_ENTRIES{1'b0}};
      ent_pmp_l_q      <= {TLB_ENTRIES{1'b0}};
      ent_pmp_m_q      <= {TLB_ENTRIES{1'b0}};
      last_inst_ok_q   <= 1'b0;
      last_inst_idx_q  <= {IDX_W{1'b0}};
      last_inst_lvl_q  <= 2'd0;
      for (int unsigned s = 0; s < TLB_SETS; s++) begin
        rr_q[s] <= {WAY_W{1'b0}};
      end
      gen_q            <= 16'd0;
      for (int unsigned i = 0; i < TLB_ENTRIES; i++) begin
        ent_vmid_q[i]    <= 14'd0;
        ent_asid_q[i]    <= 16'd0;
        ent_vpn_q[i]     <= 38'd0;
        ent_gpa_q[i]     <= 38'd0;
        ent_ppn_q[i]     <= 44'd0;
        ent_perms_q[i]   <= 4'd0;
        ent_pbmt_q[i]    <= 2'd0;
        ent_g_perms_q[i] <= 4'hF;
        ent_g_pbmt_q[i]  <= 2'd0;
        ent_lvl_q[i]     <= 2'd0;
        ent_g_lvl_q[i]   <= 2'd0;
        ent_pmp_rwx_q[i] <= 3'd0;
      end
      va_q          <= 64'd0;
      kind_q        <= KIND_LOAD;
      perm_kind_q   <= KIND_LOAD;
      priv_q        <= 2'b01;
      mode_q        <= 4'd0;
      ppn_q         <= 44'd0;
      asid_q        <= 16'd0;
      vmid_q        <= 14'd0;
      vs_asid_q     <= 16'd0;
      tid_q         <= 1'b0;
      sum_q         <= 1'b0;
      mxr_q         <= 1'b0;
      pg16k_q       <= 1'b0;
      pg16k_split_q <= 1'b0;
      hs_pg16k_q    <= 1'b0;
      vs_pg16k_q    <= 1'b0;
      g_pg16k_q     <= 1'b0;
      idx_pg16k_q   <= 1'b0;
      adue_q        <= 1'b0;
      vs_adue_q     <= 1'b0;
      svvptc_q      <= 1'b0;
      sse_en_q      <= 1'b0;
      vs_sse_en_q   <= 1'b0;
      xl_ss_op_q    <= 1'b0;
      vs_paged_q    <= 1'b0;
      g_paged_q     <= 1'b0;
      v_q           <= 1'b0;
      vs_mode_q     <= 4'd0;
      hg_mode_q     <= 4'd0;
      vs_ppn_q      <= 44'd0;
      hg_ppn_q      <= 44'd0;
      vs_sum_q      <= 1'b0;
      vs_mxr_q      <= 1'b0;
      pbmte_q       <= 1'b0;
      vs_pbmte_q    <= 1'b0;
      hptw_guest_fmt_q      <= 2'b00;
      hptw_guest_fmt_prev_q <= 2'b00;
      bypass_q      <= 1'b0;
      walk_gen_q    <= 16'd0;
      rsp_valid_q   <= 1'b0;
      rsp_pa_q      <= 64'd0;
      rsp_fault_q   <= 1'b0;
      rsp_cause_q   <= 4'd0;
      rsp_tval_q    <= 64'd0;
      rsp_perms_q   <= 4'd0;
      rsp_attr_q    <= 3'd0;
      rsp_pbmt_q    <= 2'd0;
      rsp_bare_q    <= 1'b0;
      rsp_pte_ss_q  <= 1'b0;
      rsp_guest_q   <= 1'b0;
      rsp_htval_q   <= 64'd0;
      rsp_htinst_q  <= 64'd0;
      hit_ctr_q        <= 32'd0;
      miss_ctr_q       <= 32'd0;
      perm_fault_ctr_q <= 32'd0;
      install_ctr_q    <= 32'd0;
      evict_ctr_q      <= 32'd0;
      stale_ctr_q      <= 32'd0;
      sfence_ctr_q     <= 32'd0;
      satp_flush_ctr_q <= 32'd0;
      cancel_ctr_q     <= 32'd0;
    end else begin
      // The response leaves when the requester takes it.
      if (rsp_valid_q && xl_rsp_ready_i) rsp_valid_q <= 1'b0;
      hptw_guest_fmt_prev_q <= hptw_guest_fmt_i;

      // ------------------------------------------------------- invalidation
      if (invalidate_any_c) begin
        gen_q          <= gen_q + 16'd1;
        last_inst_ok_q <= 1'b0;
        for (int unsigned i = 0; i < TLB_ENTRIES; i++) begin
          if (entry_kill_c[i]) ent_valid_q[i] <= 1'b0;
        end
        if (PMP_IN_TLB_EN && pmp_csr_flush_i) begin
          ent_valid_q     <= {TLB_ENTRIES{1'b0}};
          ent_pmp_valid_q <= {TLB_ENTRIES{1'b0}};
        end
        if (hptw_guest_fmt_chg_c) begin
          ent_valid_q <= {TLB_ENTRIES{1'b0}};
        end
`ifndef MOSAIC_TLB_MUTANT_SATP_NO_FLUSH
        if (satp_write_i) begin
          ent_valid_q <= {TLB_ENTRIES{1'b0}};
        end
`endif
      end else if (PMP_IN_TLB_EN && pmp_fill_valid_i && last_inst_ok_q) begin
        last_inst_ok_q                   <= 1'b0;
        ent_pmp_rwx_q[last_inst_idx_q]   <= pmp_fill_rwx_i;
        ent_pmp_l_q[last_inst_idx_q]     <= pmp_fill_locked_i;
        ent_pmp_m_q[last_inst_idx_q]     <= pmp_fill_matched_i;
        if (pmp_fill_sup_uni_i) begin
          ent_pmp_valid_q[last_inst_idx_q] <= 1'b1;
        end else if (pmp_fill_base_uni_i) begin
          ent_lvl_q[last_inst_idx_q]       <= 2'd0;
          ent_pmp_valid_q[last_inst_idx_q] <= 1'b1;
        end else begin
          ent_lvl_q[last_inst_idx_q]       <= 2'd0;
          ent_pmp_valid_q[last_inst_idx_q] <= 1'b0;
        end
      end
      if ((sfence_valid_i && sfence_effective_c) ||
          (hfence_vvma_valid_i && hf_vvma_effective_c) ||
          (hfence_gvma_valid_i && hf_gvma_effective_c)) begin
        sfence_ctr_q <= sfence_ctr_q + 32'd1;
      end
      if (satp_write_i) satp_flush_ctr_q <= satp_flush_ctr_q + 32'd1;

      // ------------------------------------------------------------ install
      if (install_ok_c) begin
        if (inst_is_evict_c) begin
          evict_ctr_q <= evict_ctr_q + 32'd1;
          if (TLB_WAYS > 1) begin
            rr_q[iset_c] <= (rr_q[iset_c] == WAY_W'(TLB_WAYS - 1))
                            ? {WAY_W{1'b0}}
                            : (rr_q[iset_c] + WAY_W'(1));
          end
        end
        ent_valid_q[inst_idx_c]    <= 1'b1;
        ent_v_q[inst_idx_c]        <= v_q;
        ent_vmid_q[inst_idx_c]     <= v_q ? vmid_q : 14'd0;
        ent_asid_q[inst_idx_c]     <= v_q ? vs_asid_q : asid_q;
        ent_tid_q[inst_idx_c]      <= tid_q;
        ent_vs_paged_q[inst_idx_c] <= v_q ? vs_paged_q : 1'b1;
        ent_g_paged_q[inst_idx_c]  <= v_q ? g_paged_q  : 1'b0;
        ent_sv48_q[inst_idx_c]     <= v_q ? (vs_mode_q == SATP_MODE_SV48)
                                          : (mode_q    == SATP_MODE_SV48);
        ent_g_sv48_q[inst_idx_c]   <= v_q ? (hg_mode_q == SATP_MODE_SV48) : 1'b0;
        ent_vs_pg16k_q[inst_idx_c] <= v_q ? vs_pg16k_q : hs_pg16k_q;
        ent_g_pg16k_q[inst_idx_c]  <= v_q ? g_pg16k_q  : 1'b0;
        ent_pg16k_q[inst_idx_c]    <= ptw_xl_eff_pg16k;
        ent_lvl_q[inst_idx_c]      <= ptw_xl_eff_level;
        ent_g_lvl_q[inst_idx_c]    <= ptw_xl_g_level;
        ent_vpn_q[inst_idx_c]      <= va_q[49:12];
        ent_gpa_q[inst_idx_c]      <= ptw_xl_gpa[49:12];
        ent_ppn_q[inst_idx_c]      <= ptw_xl_pa[55:12];
`ifdef MOSAIC_TLB_MUTANT_SVVPTC_NEG_CACHE
        ent_g_q[inst_idx_c]        <= ptw_xl_fault ? 1'b0 : (v_q ? (vs_paged_q && ptw_xl_vs_attr[2]) : ptw_xl_attr[2]);
        ent_perms_q[inst_idx_c]    <= ptw_xl_fault ? 4'd0 : (v_q ? ptw_xl_vs_perms : ptw_xl_perms);
        ent_a_q[inst_idx_c]        <= ptw_xl_fault ? 1'b1 : (v_q ? ptw_xl_vs_attr[1] : ptw_xl_attr[1]);
        ent_d_q[inst_idx_c]        <= ptw_xl_fault ? 1'b1 : (v_q ? ptw_xl_vs_attr[0] : ptw_xl_attr[0]);
        ent_pbmt_q[inst_idx_c]     <= ptw_xl_fault ? 2'd0 : (v_q ? ptw_xl_vs_pbmt : ptw_xl_pbmt);
        ent_g_perms_q[inst_idx_c]  <= ptw_xl_fault ? 4'hF : ptw_xl_g_perms;
        ent_g_a_q[inst_idx_c]      <= ptw_xl_fault ? 1'b1 : ptw_xl_g_attr[1];
        ent_g_d_q[inst_idx_c]      <= ptw_xl_fault ? 1'b1 : ptw_xl_g_attr[0];
        ent_g_pbmt_q[inst_idx_c]   <= ptw_xl_fault ? 2'd0 : ptw_xl_g_pbmt;
`else
        ent_g_q[inst_idx_c]        <= v_q ? (vs_paged_q && ptw_xl_vs_attr[2]) : ptw_xl_attr[2];
        ent_perms_q[inst_idx_c]    <= v_q ? ptw_xl_vs_perms   : ptw_xl_perms;
        ent_a_q[inst_idx_c]        <= v_q ? ptw_xl_vs_attr[1] : ptw_xl_attr[1];
        ent_d_q[inst_idx_c]        <= v_q ? ptw_xl_vs_attr[0] : ptw_xl_attr[0];
        ent_pbmt_q[inst_idx_c]     <= v_q ? ptw_xl_vs_pbmt    : ptw_xl_pbmt;
        ent_g_perms_q[inst_idx_c]  <= ptw_xl_g_perms;
        ent_g_a_q[inst_idx_c]      <= ptw_xl_g_attr[1];
        ent_g_d_q[inst_idx_c]      <= ptw_xl_g_attr[0];
        ent_g_pbmt_q[inst_idx_c]   <= ptw_xl_g_pbmt;
`endif
        if (!PMP_IN_TLB_EN || !HAS_PMP) begin
          ent_pmp_valid_q[inst_idx_c] <= 1'b1;
          ent_pmp_rwx_q[inst_idx_c]   <= 3'b111;
          ent_pmp_l_q[inst_idx_c]     <= 1'b0;
          ent_pmp_m_q[inst_idx_c]     <= 1'b0;
          last_inst_ok_q              <= 1'b0;
        end else if (!pmp_active_i) begin
          // All PMP entries are OFF: uniform unmatched across physical space.
          ent_pmp_valid_q[inst_idx_c] <= 1'b1;
          ent_pmp_rwx_q[inst_idx_c]   <= 3'b000;
          ent_pmp_l_q[inst_idx_c]     <= 1'b0;
          ent_pmp_m_q[inst_idx_c]     <= 1'b0;
          last_inst_ok_q              <= 1'b0;
        end else begin
          ent_pmp_valid_q[inst_idx_c] <= 1'b0;
          ent_pmp_rwx_q[inst_idx_c]   <= 3'b000;
          ent_pmp_l_q[inst_idx_c]     <= 1'b0;
          ent_pmp_m_q[inst_idx_c]     <= 1'b0;
          last_inst_ok_q              <= 1'b1;
          last_inst_idx_q             <= inst_idx_c;
          last_inst_lvl_q             <= ptw_xl_eff_level;
        end
        install_ctr_q <= install_ctr_q + 32'd1;
      end else if (walk_rsp_take_c && !ptw_xl_fault && !ptw_xl_bare &&
                   !bypass_q) begin
        // A real translation that was not installed: an invalidation landed
        // during the walk, or the generation moved.
        last_inst_ok_q <= 1'b0;
        stale_ctr_q    <= stale_ctr_q + 32'd1;
      end else if (walk_rsp_take_c) begin
        last_inst_ok_q <= 1'b0;
      end

      // ------------------------------------------------------- the FSM
      case (state_q)
        // ------------------------------------------------------------------
        ST_IDLE: begin
          last_inst_ok_q <= 1'b0;
          if (xl_req_valid_i && ptw_xl_req_ready) begin
            va_q          <= xl_va_i;
            kind_q        <= xl_kind_i;
            perm_kind_q   <= (xl_perm_kind_i == 2'b11) ? xl_kind_i : xl_perm_kind_i;
            priv_q        <= xl_priv_i;
            mode_q        <= xl_satp_mode_i;
            ppn_q         <= xl_satp_ppn_i;
            asid_q        <= xl_satp_asid_i;
            vmid_q        <= xl_hgatp_vmid_i;
            vs_asid_q     <= xl_vsatp_asid_i;
            tid_q         <= xl_tid_i;
            sum_q         <= xl_sum_i;
            mxr_q         <= xl_mxr_i;
            pg16k_q       <= ENABLE_PG16K && pg16k_en_i;
            pg16k_split_q <= pg16k_split_en_i;
            hs_pg16k_q    <= hs_pg16k_eff_c;
            vs_pg16k_q    <= vs_pg16k_eff_c;
            g_pg16k_q     <= g_pg16k_eff_c;
            idx_pg16k_q   <= req_idx_pg16k_c;
            adue_q        <= adue_en_i;
            vs_adue_q     <= vs_adue_en_i;
            svvptc_q      <= svvptc_en_i;
            sse_en_q      <= sse_en_i;
            vs_sse_en_q   <= vs_sse_en_i;
            xl_ss_op_q    <= xl_ss_op_i;
            vs_paged_q    <= req_vs_paged_c;
            g_paged_q     <= req_g_paged_c;
            v_q           <= xl_v_i;
            vs_mode_q     <= xl_vsatp_mode_i;
            hg_mode_q     <= xl_hgatp_mode_i;
            vs_ppn_q      <= xl_vsatp_ppn_i;
            hg_ppn_q      <= xl_hgatp_ppn_i;
            vs_sum_q      <= xl_vs_sum_i;
            vs_mxr_q      <= xl_vs_mxr_i;
            pbmte_q       <= xl_pbmte_i;
            vs_pbmte_q    <= xl_vs_pbmte_i;
            hptw_guest_fmt_q <= hptw_guest_fmt_i;
            bypass_q      <= bypass_c;
            if (!bypass_c && !invalidate_any_c && hit_c) begin
              rsp_pa_q    <= hit_pa_c;
              rsp_fault_q <= 1'b0;
              rsp_cause_q <= 4'd0;
              rsp_tval_q  <= xl_va_i;
              rsp_perms_q <= hit_perms_c;
              rsp_attr_q  <= 3'd0;
              rsp_pbmt_q  <= hit_pbmt_c;
              rsp_bare_q  <= 1'b0;
              rsp_pte_ss_q<= hit_pte_ss_c;
              rsp_guest_q <= 1'b0;
              rsp_htval_q <= 64'd0;
              rsp_htinst_q<= 64'd0;
              rsp_valid_q <= 1'b1;
              hit_ctr_q   <= hit_ctr_q + 32'd1;
              state_q     <= ST_DONE;
            end else if (!bypass_c && !invalidate_any_c && perm_bad_c) begin
              // A tag match whose permission fails: the PTE cannot change
              // without a fence, so the fault is returned without a walk.
              rsp_pa_q    <= 64'd0;
              rsp_fault_q <= 1'b1;
              rsp_cause_q <= page_cause_req_c;
              rsp_tval_q  <= xl_va_i;
              rsp_perms_q <= 4'd0;
              rsp_attr_q  <= 3'd0;
              rsp_pbmt_q  <= 2'd0;
              rsp_bare_q  <= 1'b0;
              rsp_pte_ss_q<= 1'b0;
              rsp_guest_q <= 1'b0;
              rsp_htval_q <= 64'd0;
              rsp_htinst_q<= 64'd0;
              rsp_valid_q <= 1'b1;
              perm_fault_ctr_q <= perm_fault_ctr_q + 32'd1;
              state_q     <= ST_DONE;
            end else begin
              miss_ctr_q <= miss_ctr_q + 32'd1;
              state_q    <= ST_REQ;
            end
          end
        end

        // ------------------------------------------------------------------
        // Offer the request to the walker. The fields are the latched ones, so
        // the walker's transport rule ("hold the payload until ready") holds.
        ST_REQ: begin
          if (xl_cancel_i && !CANCEL_IGNORED) begin
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
            state_q      <= ST_IDLE;
          end else if (ptw_xl_req_ready) begin
            walk_gen_q <= gen_q + (invalidate_any_c ? 16'd1 : 16'd0);
            state_q    <= ST_WAIT;
          end
        end

        // ------------------------------------------------------------------
        ST_WAIT: begin
          if (xl_cancel_i && !CANCEL_IGNORED) begin
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
            state_q      <= ST_IDLE;
          end else if (ptw_xl_rsp_valid) begin
            rsp_pa_q    <= ptw_xl_pa;
            rsp_fault_q <= ptw_xl_fault;
            // A guest-page fault keeps its page-fault class in the 4-bit cause
            // (20 -> 12, 21 -> 13, 23 -> 15) and raises `xl_guest_o`; the
            // architectural cause is class + 8 and `xl_htval_o` is the
            // faulting guest physical address >> 2.
            rsp_cause_q <= (ptw_xl_cause == 5'd20) ? 4'd12 :
                           (ptw_xl_cause == 5'd21) ? 4'd13 :
                           (ptw_xl_cause == 5'd23) ? 4'd15 : ptw_xl_cause[3:0];
            rsp_guest_q <= ptw_xl_guest;
            rsp_htval_q <= ptw_xl_guest ? ptw_xl_htval : 64'd0;
            rsp_htinst_q<= ptw_xl_guest ? ptw_xl_htinst : 64'd0;
            rsp_tval_q  <= ptw_xl_tval;
            rsp_perms_q <= PMP_IN_TLB_EN
                           ? ((!HAS_PMP)    ? 4'b1100
                            : (!pmp_active_i) ? {1'b1, (priv_q == PRIV_M), 2'b00}
                                              : 4'b0000)
                           : ptw_xl_perms;
            rsp_attr_q  <= ptw_xl_attr;
            rsp_pbmt_q  <= ptw_xl_pbmt;
            rsp_bare_q  <= ptw_xl_bare;
            rsp_pte_ss_q<= !ptw_xl_fault && !ptw_xl_bare && (!v_q || vs_paged_q) &&
                           ((v_q ? ptw_xl_vs_perms[3:1] : ptw_xl_perms[3:1]) == 3'b010);
            rsp_valid_q <= 1'b1;
            state_q     <= ST_DONE;
          end
        end

        // ------------------------------------------------------------------
        ST_DONE: begin
          if (xl_cancel_i && !CANCEL_IGNORED) begin
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
            rsp_valid_q  <= 1'b0;
            state_q      <= ST_IDLE;
          end else if (rsp_valid_q && xl_rsp_ready_i) begin
            state_q <= ST_IDLE;
          end
        end

        default: state_q <= ST_IDLE;
      endcase
    end
  end

endmodule

`endif  // MOSAIC_TLB_SV_
