// ============================================================================
// mosaic_ptw -- work package I-045: the serial Sv39 page-table walker.
//
// This module is the *translation engine*: given a virtual address and the
// access it belongs to, it either produces the physical address and the leaf
// PTE's permission metadata, or it produces the `cause`/`tval` pair of the
// exception the ISA names. It owns no architectural state beyond the walk in
// flight; `satp`, `mstatus.SUM` and `mstatus.MXR` are inputs, because they are
// committed CSR state and the walker must not keep a second copy of them.
//
// ------------------------------------------------------------- one at a time
//
// The card asks for a **serial PTW first**: exactly one walk is in flight, and
// no translation is speculated. That is a structural property here rather than
// a policy: `xl_req_ready_o` is high only in `ST_IDLE`, so the requester holds
// its virtual address stable until the walk it asked for is finished, and the
// walker holds the single physical PTE port for the whole of it.
//
// The request handshake is the project-wide one, with one consequence the
// requester must honour: `xl_req_valid_i` may be asserted only until
// `xl_req_ready_o` is seen, because the *result* of the walk is a separate
// response (`xl_rsp_valid_o`) that the requester waits for. A requester that
// left its request asserted while waiting for the result would ask for a second
// walk the moment the walker returned to `ST_IDLE`.
//
// ------------------------------------------------------------- the algorithm
//
// The walk is the privileged specification's own step order (Priv v1.12
// "Virtual Address Translation Process"), and the order is load-bearing because
// it is the fault *priority*:
//
//   2. read the PTE at `pt + 8*vpn[i]`. A PMA/PMP refusal of that *implicit*
//      access is an **access fault** corresponding to the original access type
//      -- not a page fault. (`pt` is the physical address of the current table.)
//   3. V=0, or the reserved encoding W=1&R=0, or a bit reserved for future
//      standard use ([63:54] on Sv39) -> **page fault**.
//   4. R=1 or X=1 -> leaf (step 5). Otherwise the PTE is a pointer: descend to
//      `i-1`; if `i` was already 0 the PTE is a non-leaf at the last level and
//      the walk faults.
//   5. permission check against R/W/X, U, SUM and MXR -> page fault.
//   6. `i>0` and the low `i*9` bits of the leaf PPN nonzero -> misaligned
//      superpage -> page fault.
//   7. A=0, or a store with D=0 -> update the PTE (see below).
//   8. compose the physical address: the page offset is untranslated, a
//      superpage takes its low VPN bits from the virtual address, and the rest
//      of the PPN comes from the leaf.
//
// So a non-canonical virtual address (bits [63:39] not equal to bit 38) faults
// in a step *before* step 2: it is rejected in `ST_IDLE` and **no PTE is ever
// read**, which is the card's first failure mode ("a non-canonical address
// still reaching physical RAM") made unreachable rather than argued away.
//
// ------------------------------------------------------------- the A/D policy
//
// The ISA defines two schemes and forbids leaving the choice undefined; RVA23S64
// makes **Svade mandatory** and Svadu optional. This implementation takes Svade:
//
//   * a leaf with A=0 is **not** updated -- the walk raises a page fault of the
//     original access type before composing a physical address;
//   * a leaf written by a store/AMO with D=0 is likewise a page fault;
//   * consequently the walker never issues a PTE **write**. Its PTE port is
//     read-only in this implementation, and the A/D bits are the software
//     page-table handler's to set (which is the whole point of Svade: the fault
//     is what lets the supervisor build the accessed/dirty accounting it wants).
//
// Source: Privileged Architecture "Page-Table Entries" (norm:Svade_access_ad_bit_clear):
// "The Svade extension: when a virtual page is accessed and the A bit is clear,
// or is written and the D bit is clear, a page-fault exception is raised"; and
// the translation algorithm step 9: "If the Svade extension is implemented, stop
// and raise a page-fault exception corresponding to the original access type."
// Step 9's hardware-update arm (the compare-and-set PTE write) is the Svadu
// scheme and is *not* implemented; Svadu is NOT_CLAIMED here.
//
// This is a deliberate behaviour change on every profile with S-mode (p1-p3):
// the earlier I-045 walker implemented the hardware-update scheme. The profile
// notes record the change.
//
// ------------------------------------------------------------- MXR and SUM
//
// MXR (make executable readable) lets a load use X, and a fetch use R. SUM
// (permit supervisor user memory) lets an S-mode load/store touch a U page; it
// does not apply to fetch -- "the supervisor may not execute code on pages with
// U=1" irrespective of SUM -- so an S-mode fetch of a U page always faults.
// Privilege M bypasses translation entirely (the caller is expected not to ask,
// but a passthrough is the correct answer if it does), and Bare mode does too.
//
// ------------------------------------------------------- Svpbmt (bits 62:61)
//
// RVA23S64 mandates Svpbmt. Source: Privileged Architecture ext:svpbmt[],
// "bits 62-61 of a leaf page table entry indicate the use of page-based memory
// types that override the PMA(s) for the associated memory pages":
//
//   0 = PMA   the platform's own attributes (Svpbmt changes nothing)
//   1 = NC    non-cacheable, idempotent, weakly ordered (RVWMO), main memory
//   2 = IO    non-cacheable, non-idempotent, strongly ordered, I/O
//   3 =       reserved for future standard use -> page fault on a leaf
//
// and, for the non-leaf and reserved cases (norm:Svpbmt_leaf_pte_pbmt_reserved_3_fault,
// norm:Svpbmt_nonleaf_pte_pbmt_must_be_zero): "For non-leaf PTEs, bits 62-61 are
// reserved ... they must be cleared by software ... or else a page-fault
// exception is raised", and value 3 on a leaf "raises a page-fault exception".
// The decoded value is carried out on `xl_pbmt_o` so the memory path can act on
// it; a walk that faults reports 0.
//
// ------------------------------------------------------- Svnapot (bit 63)
//
// RVA23S64 mandates Svnapot. Source: Privileged Architecture ext:svnapot[],
// "when a PTE has N=1, the PTE represents a translation that is part of a range
// of contiguous virtual-to-physical translations ... of a NAPOT granularity
// larger than the base page size". Only one size is standardized, 64 KiB, whose
// PTE encoding is `pte.ppn[3:0] = 4'b1000` (norm:Svnapot_enc_tbl). "Implicit
// reads of a NAPOT PTE return a copy of pte in which pte.ppn[i][napot_bits-1:0]
// is replaced by vpn[i][napot_bits-1:0]"; "If the encoding in pte is reserved
// according to the table, then a page-fault exception must be raised"
// (norm:Svnapot_reserved_encoding_fault). So:
//
//   * N=1 must be on a **leaf** PTE; on a non-leaf it is reserved (fault);
//   * the leaf must be at the last level (i = 0), because a 64 KiB region is
//     composed from vpn[0][3:0];
//   * `pte.ppn[3:0]` must be `1000`, i.e. the number of trailing zeros of the
//     PPN plus one is exactly 4; any other value (including 0) is a reserved
//     encoding and faults;
//   * the composed physical address takes `ppn[43:4]` from the PTE and
//     `ppn[3:0]` from `va[15:12]`.
//
// A NAPOT PTE that faults for a reserved encoding is indistinguishable, in the
// cause it reports, from any other reserved PTE -- which is what the case's
// "reserved NAPOT encoding" control observes.
//
// ------------------------------------------------------------- the PTE port
//
// The port is a plain 8-byte read beat (`pte_req_*`/`pte_rsp_*`). Reads are
// issued for every level; under Svade the walker issues **no writes at all**,
// so `pte_req_we_o` is tied low and a PTE write can never be confused with an
// ordinary data access. Both sides use the project-wide valid/ready rule.
//
// ------------------------------------------------------- cancellation
//
// `xl_cancel_i` aborts the walk in flight. It is level-sensitive and is sampled
// in every state: the walker returns to `ST_IDLE`, drops any held response, and
// issues no further PTE beat. If a beat is already on the memory port it is
// allowed to complete (the memory system owns it) and its result is discarded.
//
// ------------------------------------------------------- mutant switches
//
//   MOSAIC_PTW_MUTANT_ALLOW_NONCANONICAL  a non-canonical address is translated
//                                         anyway (cause 12/13/15 never raised)
//   MOSAIC_PTW_MUTANT_PTE_ERROR_OK        an invalid/reserved PTE is treated as
//                                         a successful mapping to physical 0
//   MOSAIC_PTW_MUTANT_SUPERPAGE_UNALIGNED the low superpage VPN bits are taken
//                                         from the PTE instead of faulting
//   MOSAIC_PTW_MUTANT_SUM_IGNORED         S-mode is allowed to read a U page
//                                         with SUM=0
//   MOSAIC_PTW_MUTANT_AD_HW_UPDATE        NEGATIVE CONTROL for Svade: the A/D
//                                         check performs the *hardware update*
//                                         (the Svadu scheme) instead of raising
//                                         the page fault the extension requires,
//                                         so an A=0 leaf is served.
//   MOSAIC_PTW_MUTANT_PBMT_RESERVED_OK    NEGATIVE CONTROL for Svpbmt: a PBMT
//                                         value of 3 (reserved) is accepted
//                                         instead of faulting.
//   MOSAIC_PTW_MUTANT_NAPOT_ANY_PPN       NEGATIVE CONTROL for Svnapot: any
//                                         N=1 leaf is accepted, so a reserved
//                                         NAPOT encoding is translated.
//   MOSAIC_PTW_MUTANT_CANCEL_DROP         NEGATIVE CONTROL: xl_cancel_i in
//                                         ST_READ jumps directly to ST_IDLE
//                                         without draining an offered or
//                                         in-flight PTE beat.
//   MOSAIC_PTW_MUTANT_X64_AD_ON_FAULT     NEGATIVE CONTROL (W4 v4.0 x86-64):
//                                         issues atomic x86-64 A/D PTE writeback
//                                         on a permission-faulting leaf walk.
//   MOSAIC_PTW_MUTANT_ARM_DBM_ON_RO       NEGATIVE CONTROL (W4 v4.0 ARMv8):
//                                         ignores APTable[1] hierarchical RO
//                                         when DBM=1 & adue_q=1, promoting an
//                                         RO page to writable.
// ============================================================================

`ifndef MOSAIC_PTW_SV_
`define MOSAIC_PTW_SV_

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */

`include "mosaic_pkg.sv"

module mosaic_ptw #(
    parameter bit ENABLE_PG16K      = 1'b1,
    parameter bit EXPORT_LEAF_LEVEL = 1'b0
) (
    input  logic        clk,
    input  logic        rst,

    // ------------------------------------------------------- translation request
    // `xl_req_ready_o` is high only when the walker is idle, so an accepted
    // request is the only one in flight and its fields are stable for the whole
    // walk (the requester holds them by the transport rule).
    input  logic        xl_req_valid_i,
    output logic        xl_req_ready_o,
    input  logic [63:0] xl_va_i,
    // 0 load, 1 store (and AMO/SC), 2 fetch. It selects which permission bit the
    // leaf must carry and which page-fault/access-fault cause the original access
    // maps to.
    input  logic [1:0]  xl_kind_i,
    // 0 U, 1 S, 3 M. M short-circuits to a passthrough.
    input  logic [1:0]  xl_priv_i,
    // satp.MODE: 0 Bare, 8 Sv39 (the only value this profile's CSR can hold).
    input  logic [3:0]  xl_satp_mode_i,
    input  logic [43:0] xl_satp_ppn_i,
    // G-stage identity (hypervisor.tex sec:guest-addr-translation). With
    // `xl_gstage_i` set this is a G-stage walk for `hgatp`: the incoming address
    // is a guest physical address whose bits 63:41 must be zero, MODE 8 means
    // Sv39x4 -- the *root* index is 11 bits (2048 entries, a 16 KiB page table)
    // instead of 9, and the root PPN is 16 KiB aligned -- and a page-fault
    // failure is a guest-page fault (class 20/21/23) rather than 12/13/15,
    // which this module reports in the same page-fault encoding for its caller
    // to map (`mosaic_ptw2`). The superpage alignment rules are unchanged: the
    // two extra bits are part of the root *index*, not of a leaf's offset, so
    // the lower-level VPN widths that decide a leaf's alignment are still 9.
    input  logic        xl_gstage_i = 1'b0,
    // The access class the *permission and A/D* checks use. For an implicit
    // access in support of VS-stage translation (a VS-level PTE read) the
    // permission check is a load -- and no D bit is required -- even when the
    // instruction that caused the access is a store (hypervisor.tex
    // L2688-L2696). 2'b11 means "the same as xl_kind_i", the non-implicit
    // default, so every existing instantiation is unchanged. The fault
    // *cause* still follows `xl_kind_i` ("any exception is always reported for
    // the original access type").
    input  logic [1:0]  xl_perm_kind_i = 2'b11,
    input  logic        xl_sum_i,
    input  logic        xl_mxr_i,
    input  logic        xl_pbmte_i,
    input  logic        pg16k_en_i = 1'b0,
    // Svadu (hardware A/D update enable; 0 preserves exact Svade fault semantics)
    // and Svvptc (never cache negative/invalid PTEs).
    input  logic        adue_en_i   = 1'b0,
    input  logic        svvptc_en_i = 1'b0,
    // Zicfiss: when sse_en_i=1 (and !xl_gstage_i), leaf PTE (R=0, W=1, X=0)
    // is a valid shadow-stack page rather than a reserved encoding.
    input  logic        sse_en_i    = 1'b0,
    input  logic        xl_ss_op_i  = 1'b0,
    // W4 v3.0 Dual-Format Hardware Page-Table Walker selector (ignored when
    // xl_gstage_i=1 since G-stage hgatp is always RISC-V Sv39x4/Sv48x4):
    //   2'b00 = FMT_RV           (native RISC-V Sv39/Sv48/PG16K, 0-cycle unchanged)
    //   2'b01 = FMT_ARMV8_VMSA4K (ARMv8 VMSAv8-64 4 KiB 4-level walker)
    //   2'b10 = FMT_X86_64_PML4  (x86-64 PML4 4 KiB 4-level walker)
    //   2'b11 = FMT_RESERVED     (clean page fault before any PTE read)
    input  logic [1:0]  hptw_guest_fmt_i = 2'b00,

    // A redirect or a context change withdraws the request. Level-sensitive.
    input  logic        xl_cancel_i,

    // -------------------------------------------------------- translation result
    // Held until accepted, like the endpoint's response: it names the uop it
    // belongs to only through the requester's identity, which the requester
    // keeps.
    output logic        xl_rsp_valid_o,
    input  logic        xl_rsp_ready_i,
    output logic [63:0] xl_pa_o,
    output logic        xl_fault_o,
    output logic [3:0]  xl_cause_o,     // 1/5/7 access fault, 12/13/15 page fault
    output logic [63:0] xl_tval_o,      // the original virtual address
    output logic [3:0]  xl_perms_o,     // {x, w, r, u} of the leaf (0 when faulting)
    // The leaf's remaining attribute bits, {g, a, d}, after any A/D update this
    // walk performed. I-046's translation cache keys on G and must not treat a
    // store as a hit on an entry whose cached D is still clear, so it needs
    // these three bits and not just the permission nibble. Zero when faulting.
    output logic [2:0]  xl_attr_o,
    // Svpbmt: the leaf PTE's PBMT field (bits 62:61), 0 = PMA, 1 = NC, 2 = IO.
    // Zero for Bare, for an M-mode passthrough and for every fault. The memory
    // path consumes it: a non-zero value makes the access non-cacheable and, for
    // IO, strongly ordered, overriding the platform PMA. See the Svpbmt section.
    output logic [1:0]  xl_pbmt_o,
    output logic        xl_bare_o,      // the translation was a Bare passthrough

    // ------------------------------------------------------------ the PTE port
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
    output logic [31:0] o_walk_ctr,     // walks accepted
    output logic [31:0] o_bare_ctr,     // passthroughs
    output logic [31:0] o_leaf_ctr,     // leaves reached
    output logic [31:0] o_fault_ctr,    // walks that produced a fault
    output logic [31:0] o_ad_fault_ctr, // Svade: faults raised by the A/D check
    output logic [31:0] o_cancel_ctr,   // walks cancelled
    output logic [63:0] o_last_fault_cause,
    output logic [63:0] o_last_fault_tval
`ifdef MOSAIC_FORMAL_OBS
    ,
    output logic [2:0]  f_state_o,
    output logic        f_adue_o,
    output logic        f_is_store_o,
    output logic        f_pte_a_o,
    output logic        f_pte_d_o
`endif
);

  // The access class, as the requester labels it.
  localparam logic [1:0] KIND_LOAD  = 2'd0;
  localparam logic [1:0] KIND_STORE = 2'd1;
  localparam logic [1:0] KIND_FETCH = 2'd2;

  // Privilege.
  localparam logic [1:0] PRIV_M = 2'b11;

  localparam logic [3:0] SATP_MODE_BARE = 4'd0;
  localparam logic [3:0] SATP_MODE_SV39 = 4'd8;
  localparam logic [3:0] SATP_MODE_SV48 = 4'd9;

  localparam logic [1:0] FMT_RV           = 2'b00;
  localparam logic [1:0] FMT_ARMV8_VMSA4K = 2'b01;
  localparam logic [1:0] FMT_X86_64_PML4  = 2'b10;
  localparam logic [1:0] FMT_RESERVED     = 2'b11;

  // Under Svade (`adue_en_i=0`) the walk stops at a page fault on clear A/D.
  // Under Svadu (`adue_en_i=1`) ST_AD_CMP + ST_AD_UPD perform an atomic
  // compare-and-swap PTE A/D update over the PTE request/response handshake
  // (re-walking from root on concurrent modification without clobbering).
  typedef enum logic [2:0] {
    ST_IDLE     = 3'd0,
    ST_READ     = 3'd1,   // offering a PTE read and taking its response
    ST_EVAL     = 3'd2,   // steps 3-6 and step 7 A/D check on the PTE just read
    ST_AD_UPD   = 3'd3,   // Svadu: atomic PTE A/D CAS phase-2 writeback
    ST_AD_CMP   = 3'd4,   // Svadu: atomic PTE A/D CAS phase-1 compare-read
    ST_COMPOSE  = 3'd5,   // step 8
    ST_DONE     = 3'd6    // holding the result for the requester
  } state_e;

  state_e state_q;

  // --------------------------------------------------------- the request latch
  logic [63:0] va_q;
  logic [1:0]  kind_q;
  logic [1:0]  priv_q;
  logic        sum_q;
  logic        mxr_q;

  // The walk position: the current level (2..0 for Sv39), the current table's
  // PPN, the latched root table PPN (for Svadu CAS-mismatch re-walk), and the
  // PTE being examined.
  logic [1:0]  level_q;
  logic [43:0] table_ppn_q;
  logic [43:0] root_ppn_q;

  // Which walk this is, and which access class its permission/A-D checks use.
  // Both are latched with the request so one walk sees one answer.
  logic        gstage_q;
  logic        sv48_q;
  logic        pg16k_q;
  logic        adue_q;
  logic        sse_en_q;
  logic        xl_ss_op_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        svvptc_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [1:0]  leaf_level_q;
  logic [1:0]  perm_kind_q;
  logic        pbmte_q;
  logic [1:0]  guest_fmt_q;
  // Hierarchical table permission accumulators for ARMv8 VMSAv8-4K and x86-64 PML4.
  logic [1:0]  arm_aptable_q;
  logic        arm_uxntable_q;
  logic        arm_pxntable_q;
  logic        x64_rw_acc_q;
  logic        x64_us_acc_q;
  logic        x64_nx_acc_q;
  // Deferred x86-64 non-leaf Accessed (A = pte[5]) CAS tracker (used only when
  // guest_fmt_q == FMT_X86_64_PML4 && adue_q == 1'b1). Non-leaf A updates are
  // deferred until AFTER the leaf passes all validity, permission, and alignment
  // checks so a faulting walk NEVER issues any PTE write.
  //   bit [2] -> level 3 (PML4E, table PPN = root_ppn_q)
  //   bit [1] -> level 2 (PDPTE, table PPN = x64_nl_ppn1_q)
  //   bit [0] -> level 1 (PDE,   table PPN = x64_nl_ppn0_q)
  logic [2:0]  x64_nl_need_q;
  logic        x64_nl_upd_q;
  logic [43:0] x64_nl_ppn1_q;
  logic [43:0] x64_nl_ppn0_q;
  logic [63:0] x64_nl_pte2_q;
  logic [63:0] x64_nl_pte1_q;
  logic [63:0] x64_nl_pte0_q;
  // The walker reads the PTE's flag bits (7:0), the reserved/PBMT/N high bits
  // (63:54) and -- through `pte_ppn_q`, which is latched from the same read --
  // the PPN. The PPN is a separate latch because the pointer descent and the
  // composition both index it by level; bits 9:8 are the RSW field, which the
  // specification requires the implementation to ignore. Bits 53:8 of `pte_q`
  // are therefore deliberately not read again, and the suppression names that
  // rather than hiding an accident.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] pte_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [43:0] pte_ppn_q;

  // One PTE beat at a time: `beat_sent_q` is set when the memory accepted the
  // request and clears when the response has been consumed.
  logic        beat_sent_q;

  // A cancel that arrived while a beat was on the port. The beat completes (the
  // memory owns it), its result is discarded, and the walk ends.
  logic        cancel_pending_q;

  // ------------------------------------------------------------ the result
  logic        rsp_valid_q;
  logic [63:0] pa_q;
  logic        fault_q;
  logic [3:0]  cause_q;
  logic [63:0] tval_q;
  logic [3:0]  perms_q;
  logic [2:0]  attr_q;
  logic [1:0]  pbmt_q;
  logic        bare_q;

  // ---------------------------------------------------------------- counters
  logic [31:0] walk_ctr_q, bare_ctr_q, leaf_ctr_q, fault_ctr_q;
  logic [31:0] ad_fault_ctr_q, cancel_ctr_q;
  logic [63:0] last_fault_cause_q, last_fault_tval_q;

  // ==========================================================================
  // Combinatorial helpers on the current PTE and walk position
  // ==========================================================================
  logic [10:0] vpn_c;
  logic [43:0] ppn_eff_c;
  logic        align_bad_c;
  logic        perm_fail_c;
  logic        leaf_c;
  logic        reserved_c;
  logic [1:0]  pbmt_c;
  logic        napot_c;
  logic        napot_valid_c;
  logic [43:0] napot_ppn_c;
  logic [63:0] pte_addr_c;
  logic [3:0]  page_cause_c;
  logic [3:0]  access_cause_c;

  always_comb begin
    case (kind_q)
      KIND_STORE: begin page_cause_c = 4'd15; access_cause_c = 4'd7; end
      KIND_FETCH: begin page_cause_c = 4'd12; access_cause_c = 4'd1; end
      default:    begin page_cause_c = 4'd13; access_cause_c = 4'd5; end
    endcase
  end

  always_comb begin
    if (pg16k_q) begin
      // Hardware 16 KiB page granule (`PG16K`): 14-bit page offset, 11-bit
      // VPN index per level (2048 x 8B PTE per 16 KiB page table).
      case (level_q)
        2'd3:    vpn_c = gstage_q ? {8'd0, va_q[49:47]} : {10'd0, va_q[47]};
        2'd2:    vpn_c = sv48_q   ? va_q[46:36]
                                  : (gstage_q ? {6'd0, va_q[40:36]} : {8'd0, va_q[38:36]});
        2'd1:    vpn_c = va_q[35:25];
        default: vpn_c = va_q[24:14];
      endcase
    end else begin
      case (level_q)
        // Standard 4 KiB page granule (Sv39 / Sv48 / Sv39x4 / Sv48x4):
        // 11-bit root index for x4 G-stage, 9-bit index otherwise.
        2'd3:    vpn_c = gstage_q ? va_q[49:39] : {2'b0, va_q[47:39]};
        2'd2:    vpn_c = (gstage_q && !sv48_q) ? va_q[40:30] : {2'b0, va_q[38:30]};
        2'd1:    vpn_c = {2'b0, va_q[29:21]};
        default: vpn_c = {2'b0, va_q[20:12]};
      endcase
    end
  end

  assign pte_addr_c = pg16k_q
                      ? ({8'd0, table_ppn_q[43:2], 14'd0} | {50'd0, vpn_c, 3'd0})
                      : ({8'd0, table_ppn_q,       12'd0} | {50'd0, vpn_c, 3'd0});

  // Step 8's composition, and step 6's alignment test in the same units:
  //   * 4 KiB granule:  level 0..3 offsets are 12b / 21b / 30b / 39b;
  //   * 16 KiB granule: level 0..3 offsets are 14b / 25b / 36b / 47b.
  // `ppn_eff_c` always represents `pa[55:12]` so `{8'd0, ppn_eff_c, va_q[11:0]}`
  // composes the exact 56-bit physical address in both granules.
  always_comb begin
    if (pg16k_q) begin
      case (level_q)
        2'd3: begin
          ppn_eff_c   = {pte_ppn_q[43:35], va_q[46:12]};
          align_bad_c = (pte_ppn_q[34:0] != 35'd0);
        end
        2'd2: begin
          ppn_eff_c   = {pte_ppn_q[43:24], va_q[35:12]};
          align_bad_c = (pte_ppn_q[23:0] != 24'd0);
        end
        2'd1: begin
          ppn_eff_c   = {pte_ppn_q[43:13], va_q[24:12]};
          align_bad_c = (pte_ppn_q[12:0] != 13'd0);
        end
        default: begin
          ppn_eff_c   = napot_c ? napot_ppn_c : {pte_ppn_q[43:2], va_q[13:12]};
          align_bad_c = !napot_c && (pte_ppn_q[1:0] != 2'd0);
        end
      endcase
    end else begin
      case (level_q)
        2'd3: begin
          ppn_eff_c   = {pte_ppn_q[43:27], va_q[38:12]};
          align_bad_c = (pte_ppn_q[26:0] != 27'd0);
        end
        2'd2: begin
          ppn_eff_c   = {pte_ppn_q[43:18], va_q[29:12]};
          align_bad_c = (pte_ppn_q[17:0] != 18'd0);
        end
        2'd1: begin
          ppn_eff_c   = {pte_ppn_q[43:9], va_q[20:12]};
          align_bad_c = (pte_ppn_q[8:0] != 9'd0);
        end
        default: begin
          ppn_eff_c   = napot_c ? napot_ppn_c : pte_ppn_q;
          align_bad_c = 1'b0;
        end
      endcase
    end
  end

  // A leaf PTE has R=1 or X=1; under Zicfiss (sse_en_q=1, !gstage_q),
  // R=0, W=1, X=0 is a valid shadow-stack leaf PTE instead of reserved.
  logic        pte_is_ss_c;
  logic        rv_leaf_c;
  logic        rv_reserved_c;
  logic        arm_leaf_c;
  logic        arm_reserved_c;
  logic        arm_r_c, arm_w_c, arm_dirty_c, arm_u_c, arm_uxn_c, arm_pxn_c, arm_x_c;
  logic [3:0]  arm_perms_c;
  logic [2:0]  arm_attr_c;
  logic [1:0]  arm_pbmt_c;
  logic        arm_ad_fault_c;
  logic        x64_leaf_c;
  logic        x64_reserved_c;
  logic        x64_r_c, x64_w_c, x64_u_c, x64_x_c;
  logic [3:0]  x64_perms_c;
  logic [2:0]  x64_attr_c;
  logic [1:0]  x64_pbmt_c;
  logic        x64_ad_fault_c;
  logic [3:0]  eff_perms_c;
  logic [2:0]  eff_attr_c;
  logic [1:0]  eff_pbmt_c;
  logic [43:0] pte_rsp_ppn_c;

  always_comb begin
    case (guest_fmt_q)
      FMT_ARMV8_VMSA4K: pte_rsp_ppn_c = {8'd0, pte_rsp_rdata_i[47:12]};
      FMT_X86_64_PML4:  pte_rsp_ppn_c = {4'd0, pte_rsp_rdata_i[51:12]};
      default:          pte_rsp_ppn_c = pte_rsp_rdata_i[53:10];
    endcase
  end

  assign pte_is_ss_c = (guest_fmt_q == FMT_RV) && sse_en_q && !gstage_q &&
                       !pte_q[3] && pte_q[2] && !pte_q[1];
  assign rv_leaf_c   = pte_q[1] | pte_q[3] | pte_is_ss_c;
  assign pbmt_c      = pte_q[62:61];
  assign napot_c     = (guest_fmt_q == FMT_RV) && pte_q[63];

  // Svnapot: N=1 is the NAPOT marker. It is valid only at the last level
  // (`level_q == 0`) with `pte.ppn[3:0] == 4'b1000` -- the only standardized
  // size, 64 KiB, whose napot_bits is 4. Anything else is a reserved encoding.
  assign napot_valid_c = (level_q == 2'd0) && (pte_ppn_q[3:0] == 4'b1000);
  assign napot_ppn_c   = {pte_ppn_q[43:4], va_q[15:12]};

  // The reserved-encoding test. Which bits are reserved depends on whether the
  // PTE is a leaf, so it is computed per class:
  //   * a *non-leaf* PTE reserves bits 63:54 (N, PBMT and the rest must be 0);
  //   * a *leaf* PTE reserves bits 60:54, reserves the PBMT value 3, and
  //     reserves an N=1 encoding whose PPN is not a valid NAPOT region.
  // W=1 with R=0 is reserved except for a Zicfiss shadow-stack leaf (X=0,
  // sse_en_q=1, !gstage_q).
`ifdef MOSAIC_PTW_MUTANT_PBMT_RESERVED_OK
  // NEGATIVE CONTROL (Svpbmt): PBMT=3 is accepted instead of faulting.
  wire reserved_leaf_c = (pte_q[60:54] != 7'd0) | (napot_c & !napot_valid_c);
`elsif MOSAIC_PTW_MUTANT_NAPOT_ANY_PPN
  // NEGATIVE CONTROL (Svnapot): any N=1 leaf is accepted, so a reserved NAPOT
  // PPN encoding is translated as a 64 KiB region.
  wire reserved_leaf_c = (pte_q[60:54] != 7'd0) | (pbmt_c == 2'b11);
`else
  wire reserved_leaf_c = (pte_q[60:54] != 7'd0) | (pbmt_c == 2'b11) |
                         (napot_c & !napot_valid_c);
`endif
  wire reserved_ptr_c = (pte_q[63:54] != 10'd0);
  assign rv_reserved_c = (rv_leaf_c ? reserved_leaf_c : reserved_ptr_c) |
                         (pte_q[2] & ~pte_q[1] & ~pte_is_ss_c) |
                         (!pbmte_q && pbmt_c != 0);

  // ARMv8 VMSAv8-4K descriptor decode:
  //   - Table (level > 0, pte[1:0] == 2'b11): descend + accumulate APTable/UXNTable/PXNTable
  //   - Block (level in {1, 2}, pte[1:0] == 2'b01): 2 MiB / 1 GiB leaf
  //   - Page  (level == 0, pte[1:0] == 2'b11): 4 KiB leaf
  //   - Invalid: pte[0] == 0, or level == 3 && pte[1:0] == 2'b01, or level == 0 && pte[1:0] == 2'b01
  assign arm_leaf_c     = ((level_q == 2'd0) && (pte_q[1:0] == 2'b11)) ||
                          (((level_q == 2'd1) || (level_q == 2'd2)) && (pte_q[1:0] == 2'b01));
  assign arm_reserved_c = ((level_q == 2'd3) && (pte_q[1:0] == 2'b01)) ||
                          ((level_q == 2'd0) && (pte_q[1:0] == 2'b01));
  assign arm_r_c        = 1'b1;
`ifdef MOSAIC_PTW_MUTANT_ARM_DBM_ON_RO
  // NEGATIVE CONTROL (W4 v4.0 ARMv8 DBM): ignores APTable[1] (hierarchical RO)
  // when DBM (pte[51]) == 1 and adue_q == 1, illegally promoting a hierarchically
  // read-only page to writable.
  assign arm_w_c        = (!pte_q[7] && !arm_aptable_q[1]) || (adue_q && pte_q[51]);
`else
  // ARMv8.1-TTHM Hardware Dirty Bit Modifier (DBM = pte[51]):
  // When adue_q == 1 and APTable[1] == 0, a clean leaf with AP[2]=1 and DBM=1
  // is architecturally writable (promoted to AP[2]=0 atomically on store).
  // When APTable[1] == 1 (hierarchically RO) or DBM == 0, AP[2]=1 stays RO.
  assign arm_w_c        = (!pte_q[7] || (adue_q && pte_q[51])) && !arm_aptable_q[1];
`endif
  assign arm_dirty_c    = !pte_q[7] && !arm_aptable_q[1];
  assign arm_u_c        =  pte_q[6] && !arm_aptable_q[0];
`ifdef MOSAIC_PTW_MUTANT_ARM_IGNORE_UXN
  // NEGATIVE CONTROL (W4 v3.0 ARMv8): UXN and UXNTable are ignored.
  assign arm_uxn_c      = 1'b0 & arm_uxntable_q;
`else
  assign arm_uxn_c      = pte_q[54] | arm_uxntable_q;
`endif
  assign arm_pxn_c      = pte_q[53] | arm_pxntable_q | (arm_u_c & arm_w_c);
  assign arm_x_c        = arm_u_c ? !arm_uxn_c : !arm_pxn_c;
  assign arm_perms_c    = {arm_x_c, arm_w_c, arm_r_c, arm_u_c};
  assign arm_attr_c     = {!pte_q[11], pte_q[10], arm_dirty_c};
  always_comb begin
    case (pte_q[4:2])
      3'd0:    arm_pbmt_c = 2'b00; // PMA
      3'd1:    arm_pbmt_c = 2'b01; // NC
      3'd2:    arm_pbmt_c = 2'b10; // IO
      default: arm_pbmt_c = 2'b00; // PMA
    endcase
  end
  assign arm_ad_fault_c = (pte_q[10] == 1'b0) ||
                          ((perm_kind_q == KIND_STORE) && !arm_dirty_c);

  // x86-64 PML4-4K descriptor decode:
  //   - Present: pte[0] == 1 (0 -> page fault at any level)
  //   - Leaf: level == 0, OR (level in {1, 2} && PS == pte[7])
  //   - Reserved: level == 3 && PS == 1
  //   - Permissions: R=1, W=acc_rw & pte[1], U=acc_us & pte[2], X=!(acc_nx | pte[63])
  assign x64_leaf_c     = (level_q == 2'd0) ||
                          (((level_q == 2'd1) || (level_q == 2'd2)) && pte_q[7]);
  assign x64_reserved_c = (level_q == 2'd3) && pte_q[7];
  assign x64_r_c        = 1'b1;
  assign x64_w_c        = x64_rw_acc_q & pte_q[1];
  assign x64_u_c        = x64_us_acc_q & pte_q[2];
`ifdef MOSAIC_PTW_MUTANT_X64_IGNORE_NX
  // NEGATIVE CONTROL (W4 v3.0 x86-64): NX is ignored.
  assign x64_x_c        = 1'b1 | x64_nx_acc_q;
`else
  assign x64_x_c        = !(x64_nx_acc_q | pte_q[63]);
`endif
  assign x64_perms_c    = {x64_x_c, x64_w_c, x64_r_c, x64_u_c};
  assign x64_attr_c     = {pte_q[8], pte_q[5], pte_q[6]};
  assign x64_pbmt_c     = pte_q[4] ? 2'b01 : 2'b00;
  assign x64_ad_fault_c = (pte_q[5] == 1'b0) |
                          ((perm_kind_q == KIND_STORE) & (pte_q[6] == 1'b0));

  always_comb begin
    case (guest_fmt_q)
      FMT_ARMV8_VMSA4K: begin
        leaf_c      = arm_leaf_c;
        reserved_c  = arm_reserved_c;
        eff_perms_c = arm_perms_c;
        eff_attr_c  = arm_attr_c;
        eff_pbmt_c  = arm_pbmt_c;
      end
      FMT_X86_64_PML4: begin
        leaf_c      = x64_leaf_c;
        reserved_c  = x64_reserved_c;
        eff_perms_c = x64_perms_c;
        eff_attr_c  = x64_attr_c;
        eff_pbmt_c  = x64_pbmt_c;
      end
      default: begin
        leaf_c      = rv_leaf_c;
        reserved_c  = rv_reserved_c;
        eff_perms_c = {pte_q[3], pte_q[2], pte_q[1], pte_q[4]};
        eff_attr_c  = {pte_q[5], pte_q[6], pte_q[7]};
        eff_pbmt_c  = pbmt_c;
      end
    endcase
  end

  // Step 5, with the U-bit rule in front: U-mode needs U=1; S-mode needs SUM=1
  // for a load/store on a U page and can never fetch from one; the class's own
  // permission bit must be set, with MXR substituting X for R on a load and R
  // for X on a fetch. The rule itself is `mosaic_pkg::leaf_perm_ok`, shared with
  // the I-046 translation cache so a cached permission result cannot drift from
  // a walked one.
  always_comb begin
    perm_fail_c = !mosaic_pkg::leaf_perm_ok(eff_perms_c,
                                            kind_q, perm_kind_q, priv_q, sum_q, mxr_q);
  end

  // Step 9 under Svade: the walk *faults* when a leaf needs an A (or, for a
  // store, a D) update; it never writes the PTE. The distinguishing observable
  // of Svade versus the Svadu hardware-update scheme is exactly this fault: a
  // hardware-update implementation serves the access (and sets the bit), while
  // Svade stops with a page fault corresponding to the original access type.
  // The mutant drops the fault, which is the pre-Svade behaviour, and the case's
  // A/D checks name it.
  logic rv_ad_fault_c;
  logic ad_fault_c;
`ifdef MOSAIC_PTW_MUTANT_AD_HW_UPDATE
  // NEGATIVE CONTROL (Svade): the A/D fault is suppressed, so an A=0 leaf is
  // served like a hardware-update walker would serve it.
  assign rv_ad_fault_c = 1'b0;
`else
  assign rv_ad_fault_c = (pte_q[6] == 1'b0) |
                         ((perm_kind_q == KIND_STORE) & (pte_q[7] == 1'b0));
`endif
  always_comb begin
    case (guest_fmt_q)
      FMT_ARMV8_VMSA4K: ad_fault_c = arm_ad_fault_c;
      FMT_X86_64_PML4:  ad_fault_c = x64_ad_fault_c;
      default:          ad_fault_c = rv_ad_fault_c;
    endcase
  end

  // Request-time copies of the two decisions ST_IDLE makes *before* the request
  // is latched: the canonicality test and the fault cause both depend on the
  // request being presented, not on the latched copy of the previous walk.
  logic [1:0]  req_guest_fmt_c;
  logic        req_is_rv_c;
  logic        req_is_sv48_c;
  logic        req_is_4level_c;
  logic        req_pg16k_c;
  logic        canonical_req_c;
  logic [3:0]  page_cause_req_c;
  assign req_guest_fmt_c = xl_gstage_i ? FMT_RV : hptw_guest_fmt_i;
  assign req_is_rv_c     = (req_guest_fmt_c == FMT_RV);
  assign req_is_sv48_c   = (xl_satp_mode_i == SATP_MODE_SV48);
  assign req_is_4level_c = req_is_sv48_c ||
                           (req_guest_fmt_c == FMT_ARMV8_VMSA4K) ||
                           (req_guest_fmt_c == FMT_X86_64_PML4);
  assign req_pg16k_c     = ENABLE_PG16K && pg16k_en_i && req_is_rv_c;
  always_comb begin
    // Sv39/Sv48/ARMv8-4K/x86-64-PML4 require canonical virtual addresses
    // sign-extended from bit 38 (Sv39) or bit 47 (4-level 48-bit VA);
    // Sv39x4 / Sv48x4 guest physical addresses are 41 / 50 bits wide, so upper
    // bits must be zero and a violation is a guest-page fault.
`ifdef MOSAIC_PTW_MUTANT_G_CANONICAL_OFF
    // NEGATIVE CONTROL (Sv39x4): an out-of-range guest physical address is
    // accepted instead of raising the guest-page fault. The two-stage case's
    // out-of-range-GPA check names it.
    canonical_req_c = xl_gstage_i
                      ? 1'b1
                      : (req_is_4level_c ? (xl_va_i[63:48] == {16{xl_va_i[47]}})
                                         : (xl_va_i[63:39] == {25{xl_va_i[38]}}));
`else
    canonical_req_c = xl_gstage_i
                      ? (req_is_sv48_c ? (xl_va_i[63:50] == 14'd0)
                                       : (xl_va_i[63:41] == 23'd0))
                      : (req_is_4level_c ? (xl_va_i[63:48] == {16{xl_va_i[47]}})
                                         : (xl_va_i[63:39] == {25{xl_va_i[38]}}));
`endif
    case (xl_kind_i)
      KIND_STORE: page_cause_req_c = 4'd15;
      KIND_FETCH: page_cause_req_c = 4'd12;
      default:    page_cause_req_c = 4'd13;
    endcase
  end

  // ==========================================================================
  // The output registers and the port
  // ==========================================================================
  assign xl_req_ready_o = (state_q == ST_IDLE);
  assign xl_rsp_valid_o = rsp_valid_q;
  assign xl_pa_o        = pa_q;
  assign xl_fault_o     = fault_q;
  assign xl_cause_o     = cause_q;
  assign xl_tval_o      = tval_q;
  assign xl_perms_o     = perms_q;
  assign xl_attr_o      = attr_q;
  assign xl_pbmt_o      = pbmt_q;
  assign xl_bare_o      = bare_q;

  // Reads are offered while `ST_READ` still needs its beat; under Svadu
  // (`adue_en_i=1`), `ST_AD_CMP` issues an atomic compare-read (`we=0`,
  // `wstrb=8'hFF`, `wdata=expected_pte`) and on exact match `ST_AD_UPD` issues
  // the lock-held atomic 8-byte PTE A/D (or ARMv8 AF/DBM) writeback (`we=1`,
  // `wstrb=8'hFF`). For x86-64 PML4-4K, any pending non-leaf A=0 entries are
  // atomically updated strictly after leaf validation passes.
  logic [2:0]  x64_nl_rem_c;
  logic [10:0] x64_nl_vpn_c;
  logic [43:0] x64_nl_ppn_c;
  logic [63:0] x64_nl_pte_c;
  logic [63:0] x64_nl_addr_c;
  logic        x64_nl_any_c;
  always_comb begin
    if (x64_nl_need_q[2]) begin
      x64_nl_rem_c = x64_nl_need_q & 3'b011;
      x64_nl_vpn_c = {2'b0, va_q[47:39]};
      x64_nl_ppn_c = root_ppn_q;
      x64_nl_pte_c = x64_nl_pte2_q;
    end else if (x64_nl_need_q[1]) begin
      x64_nl_rem_c = x64_nl_need_q & 3'b101;
      x64_nl_vpn_c = {2'b0, va_q[38:30]};
      x64_nl_ppn_c = x64_nl_ppn1_q;
      x64_nl_pte_c = x64_nl_pte1_q;
    end else begin
      x64_nl_rem_c = x64_nl_need_q & 3'b110;
      x64_nl_vpn_c = {2'b0, va_q[29:21]};
      x64_nl_ppn_c = x64_nl_ppn0_q;
      x64_nl_pte_c = x64_nl_pte0_q;
    end
  end
  assign x64_nl_addr_c = {8'd0, x64_nl_ppn_c, 12'd0} | {50'd0, x64_nl_vpn_c, 3'd0};
  assign x64_nl_any_c  = (guest_fmt_q == FMT_X86_64_PML4) && adue_q && (|x64_nl_need_q);

  logic        x64_nl_upd_eff_c;
  logic        pte_is_ad_cmp_c;
  logic        pte_is_ad_wr_c;
  logic [63:0] pte_ad_leaf_wdata_c;
  logic [63:0] pte_ad_wdata_c;
  logic [63:0] pte_ad_cmp_exp_c;
  assign x64_nl_upd_eff_c = (guest_fmt_q == FMT_X86_64_PML4) && adue_q && x64_nl_upd_q;
  assign pte_is_ad_cmp_c  = (state_q == ST_AD_CMP);
  assign pte_is_ad_wr_c   = (state_q == ST_AD_UPD);
  always_comb begin
    case (guest_fmt_q)
      FMT_ARMV8_VMSA4K: begin
        // ARMv8.1-TTHM: set AF (bit 10); on store clear AP[2] (bit 7) for DBM dirty state.
        pte_ad_leaf_wdata_c = (pte_q | 64'h0000_0000_0000_0400) &
                              ((perm_kind_q == KIND_STORE) ? ~64'h0000_0000_0000_0080
                                                           :  64'hFFFF_FFFF_FFFF_FFFF);
      end
      FMT_X86_64_PML4: begin
        // x86-64: set A (bit 5), and on store set D (bit 6).
        pte_ad_leaf_wdata_c = pte_q | 64'h0000_0000_0000_0020 |
                              ((perm_kind_q == KIND_STORE) ? 64'h0000_0000_0000_0040 : 64'd0);
      end
      default: begin
        // Native RISC-V Svadu: set A (bit 6), and on store set D (bit 7).
        pte_ad_leaf_wdata_c = pte_q | 64'h0000_0000_0000_0040 |
                              ((perm_kind_q == KIND_STORE) ? 64'h0000_0000_0000_0080 : 64'd0);
      end
    endcase
  end
  assign pte_ad_wdata_c   = x64_nl_upd_eff_c ? (x64_nl_pte_c | 64'h0000_0000_0000_0020)
                                             : pte_ad_leaf_wdata_c;
  assign pte_ad_cmp_exp_c = x64_nl_upd_eff_c ? x64_nl_pte_c : pte_q;

`ifdef MOSAIC_PTW_MUTANT_CANCEL_DROP
  assign pte_req_valid_o = !cancel_pending_q & !beat_sent_q &
                           ((state_q == ST_READ) || pte_is_ad_cmp_c || pte_is_ad_wr_c);
`else
  assign pte_req_valid_o = !beat_sent_q &&
                           ((state_q == ST_READ) || pte_is_ad_cmp_c || pte_is_ad_wr_c);
`endif
  assign pte_req_we_o    = pte_is_ad_wr_c;
  assign pte_req_addr_o  = ((pte_is_ad_cmp_c || pte_is_ad_wr_c) && x64_nl_upd_eff_c)
                           ? x64_nl_addr_c : pte_addr_c;
  assign pte_req_wdata_o = pte_is_ad_wr_c  ? pte_ad_wdata_c :
                           (pte_is_ad_cmp_c ? pte_ad_cmp_exp_c : 64'd0);
  assign pte_req_wstrb_o = (pte_is_ad_wr_c || pte_is_ad_cmp_c) ? 8'hFF : 8'h00;

  // The response is always taken: the walker owns the single outstanding beat
  // and has nowhere else to put it.
  assign pte_rsp_ready_o = 1'b1;

  assign o_busy             = (state_q != ST_IDLE);
  assign o_walk_ctr         = walk_ctr_q;
  assign o_bare_ctr         = bare_ctr_q;
  assign o_leaf_ctr         = leaf_ctr_q;
  assign o_fault_ctr        = fault_ctr_q;
  assign o_ad_fault_ctr     = ad_fault_ctr_q;
  assign o_cancel_ctr       = cancel_ctr_q;
  assign o_last_fault_cause = EXPORT_LEAF_LEVEL ? {leaf_level_q, last_fault_cause_q[61:0]}
                                                : last_fault_cause_q;
  assign o_last_fault_tval  = last_fault_tval_q;
`ifdef MOSAIC_FORMAL_OBS
  assign f_state_o    = state_q;
  assign f_adue_o     = adue_q;
  assign f_is_store_o = (perm_kind_q == KIND_STORE);
  assign f_pte_a_o    = pte_q[6];
  assign f_pte_d_o    = pte_q[7];
`endif

  // ==========================================================================
  // The state machine
  // ==========================================================================
  always_ff @(posedge clk) begin
    if (rst) begin
      state_q          <= ST_IDLE;
      beat_sent_q      <= 1'b0;
      cancel_pending_q <= 1'b0;
      rsp_valid_q      <= 1'b0;
      fault_q          <= 1'b0;
      cause_q          <= 4'd0;
      tval_q           <= 64'd0;
      pa_q             <= 64'd0;
      perms_q          <= 4'd0;
      attr_q           <= 3'd0;
      pbmt_q           <= 2'd0;
      bare_q           <= 1'b0;
      level_q          <= 2'd2;
      table_ppn_q      <= 44'd0;
      root_ppn_q       <= 44'd0;
      va_q             <= 64'd0;
      kind_q           <= KIND_LOAD;
      gstage_q         <= 1'b0;
      sv48_q           <= 1'b0;
      pg16k_q          <= 1'b0;
      adue_q           <= 1'b0;
      sse_en_q         <= 1'b0;
      xl_ss_op_q       <= 1'b0;
      svvptc_q         <= 1'b0;
      leaf_level_q     <= 2'd0;
      perm_kind_q      <= KIND_LOAD;
      pbmte_q          <= 1'b0;
      guest_fmt_q      <= FMT_RV;
      arm_aptable_q    <= 2'b00;
      arm_uxntable_q   <= 1'b0;
      arm_pxntable_q   <= 1'b0;
      x64_rw_acc_q     <= 1'b1;
      x64_us_acc_q     <= 1'b1;
      x64_nx_acc_q     <= 1'b0;
      x64_nl_need_q    <= 3'd0;
      x64_nl_upd_q     <= 1'b0;
      x64_nl_ppn1_q    <= 44'd0;
      x64_nl_ppn0_q    <= 44'd0;
      x64_nl_pte2_q    <= 64'd0;
      x64_nl_pte1_q    <= 64'd0;
      x64_nl_pte0_q    <= 64'd0;
      priv_q           <= 2'b01;
      sum_q            <= 1'b0;
      mxr_q            <= 1'b0;
      pte_q            <= 64'd0;
      pte_ppn_q        <= 44'd0;
      walk_ctr_q       <= 32'd0;
      bare_ctr_q       <= 32'd0;
      leaf_ctr_q       <= 32'd0;
      fault_ctr_q      <= 32'd0;
      ad_fault_ctr_q   <= 32'd0;
      cancel_ctr_q     <= 32'd0;
      last_fault_cause_q <= 64'd0;
      last_fault_tval_q  <= 64'd0;
    end else begin
      // The response leaves only when the requester takes it. Deliberately
      // outside the state case so a new request cannot overwrite a held result.
      if (rsp_valid_q && xl_rsp_ready_i) begin
        rsp_valid_q <= 1'b0;
      end

      case (state_q)
        // ------------------------------------------------------------------
        ST_IDLE: begin
          cancel_pending_q <= 1'b0;
`ifndef MOSAIC_PTW_MUTANT_CANCEL_DROP
          if (xl_req_valid_i && xl_cancel_i) begin
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
          end else
`endif
          if (xl_req_valid_i) begin
            va_q         <= xl_va_i;
            kind_q       <= xl_kind_i;
            gstage_q     <= xl_gstage_i;
            sv48_q       <= req_is_4level_c;
            pg16k_q      <= req_pg16k_c;
            adue_q       <= (req_guest_fmt_c != FMT_RESERVED) ? adue_en_i : 1'b0;
            sse_en_q     <= req_is_rv_c ? sse_en_i  : 1'b0;
            xl_ss_op_q   <= xl_ss_op_i;
            svvptc_q     <= svvptc_en_i;
            leaf_level_q <= 2'd0;
            perm_kind_q  <= (xl_perm_kind_i == 2'b11) ? xl_kind_i : xl_perm_kind_i;
            pbmte_q      <= xl_pbmte_i;
            guest_fmt_q    <= req_guest_fmt_c;
            arm_aptable_q  <= 2'b00;
            arm_uxntable_q <= 1'b0;
            arm_pxntable_q <= 1'b0;
            x64_rw_acc_q   <= 1'b1;
            x64_us_acc_q   <= 1'b1;
            x64_nx_acc_q   <= 1'b0;
            x64_nl_need_q  <= 3'd0;
            x64_nl_upd_q   <= 1'b0;
            priv_q       <= xl_priv_i;
            sum_q        <= xl_sum_i;
            mxr_q        <= xl_mxr_i;
            tval_q       <= xl_va_i;
            perms_q      <= 4'd0;
            attr_q       <= 3'd0;
            pbmt_q       <= 2'd0;
            walk_ctr_q   <= walk_ctr_q + 32'd1;

            if ((xl_satp_mode_i == SATP_MODE_BARE) || (xl_priv_i == PRIV_M)) begin
              // Bare (or an M-mode access, which is not translated): the virtual
              // address *is* the physical address and every access is permitted.
              // No PTE is read.
              pa_q        <= xl_va_i;
              fault_q     <= 1'b0;
              cause_q     <= 4'd0;
              perms_q     <= 4'hF;
              bare_q      <= 1'b1;
              rsp_valid_q <= 1'b1;
              bare_ctr_q  <= bare_ctr_q + 32'd1;
              state_q     <= ST_DONE;
            end else if (((xl_satp_mode_i != SATP_MODE_SV39) &&
                          (xl_satp_mode_i != SATP_MODE_SV48)) ||
                         (req_guest_fmt_c == FMT_RESERVED)) begin
              // Unsupported satp.MODE or reserved guest page-table format (2'b11):
              // defensive clean page fault rather than a silent Bare.
              pa_q        <= 64'd0;
              fault_q     <= 1'b1;
              cause_q     <= page_cause_req_c;
              bare_q      <= 1'b0;
              rsp_valid_q <= 1'b1;
              fault_ctr_q <= fault_ctr_q + 32'd1;
              last_fault_cause_q <= {60'd0, page_cause_req_c};
              last_fault_tval_q  <= xl_va_i;
              state_q     <= ST_DONE;
            end else begin
`ifndef MOSAIC_PTW_MUTANT_ALLOW_NONCANONICAL
              if (!canonical_req_c) begin
                // Step 1's canonicality test, before any physical access.
                pa_q        <= 64'd0;
                fault_q     <= 1'b1;
                cause_q     <= page_cause_req_c;
                bare_q      <= 1'b0;
                rsp_valid_q <= 1'b1;
                fault_ctr_q <= fault_ctr_q + 32'd1;
                last_fault_cause_q <= {60'd0, page_cause_req_c};
                last_fault_tval_q  <= xl_va_i;
                state_q     <= ST_DONE;
              end else begin
                level_q     <= req_is_4level_c ? 2'd3 : 2'd2;
                // G-stage x4 and 16 KiB granule root page tables are 16 KiB aligned.
`ifdef MOSAIC_PTW_MUTANT_G_ROOT_UNALIGNED
                // NEGATIVE CONTROL (Sv39x4): the root PPN is not masked, so a
                // root page table that is not 16 KiB aligned is walked from the
                // wrong base. The two-stage case's hgatp-root-align check names
                // it.
                table_ppn_q <= xl_satp_ppn_i;
                root_ppn_q  <= xl_satp_ppn_i;
`else
                table_ppn_q <= (xl_gstage_i || req_pg16k_c) ? {xl_satp_ppn_i[43:2], 2'b0}
                                                            : xl_satp_ppn_i;
                root_ppn_q  <= (xl_gstage_i || req_pg16k_c) ? {xl_satp_ppn_i[43:2], 2'b0}
                                                            : xl_satp_ppn_i;
`endif
                beat_sent_q <= 1'b0;
                state_q     <= ST_READ;
              end
`else
              // NEGATIVE CONTROL: the canonicality test is dropped, so a
              // non-canonical address enters the walk and reaches the page
              // table. The case's non-canonical checks name it.
              level_q     <= req_is_4level_c ? 2'd3 : 2'd2;
              table_ppn_q <= (xl_gstage_i || req_pg16k_c) ? {xl_satp_ppn_i[43:2], 2'b0}
                                                          : xl_satp_ppn_i;
              root_ppn_q  <= (xl_gstage_i || req_pg16k_c) ? {xl_satp_ppn_i[43:2], 2'b0}
                                                          : xl_satp_ppn_i;
              beat_sent_q <= 1'b0;
              state_q     <= ST_READ;
`endif
            end
          end
        end

        // ------------------------------------------------------------------
        // Step 2: offer the PTE read and latch its result.
        ST_READ: begin
`ifdef MOSAIC_PTW_MUTANT_CANCEL_DROP
          if (xl_cancel_i) begin
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
            state_q      <= ST_IDLE;
          end else if (!beat_sent_q) begin
            if (pte_req_ready_i) beat_sent_q <= 1'b1;
          end else if (pte_rsp_valid_i) begin
            beat_sent_q <= 1'b0;
            pte_q       <= pte_rsp_rdata_i;
            pte_ppn_q   <= pte_rsp_ppn_c;
            if (pte_rsp_fault_i) begin
              // Step 2's refusal: an access fault, not a page fault.
              pa_q        <= 64'd0;
              fault_q     <= 1'b1;
              cause_q     <= access_cause_c;
              bare_q      <= 1'b0;
              rsp_valid_q <= 1'b1;
              fault_ctr_q <= fault_ctr_q + 32'd1;
              last_fault_cause_q <= {60'd0, access_cause_c};
              last_fault_tval_q  <= va_q;
              state_q     <= ST_DONE;
            end else begin
              state_q <= ST_EVAL;
            end
          end
`else
          if (beat_sent_q && pte_rsp_valid_i) begin
            beat_sent_q <= 1'b0;
            if (cancel_pending_q || xl_cancel_i) begin
              // Absorb the in-flight response for the cancelled walk and
              // return cleanly to IDLE with no translation response.
              cancel_pending_q <= 1'b0;
              rsp_valid_q      <= 1'b0;
              cancel_ctr_q     <= cancel_ctr_q + 32'd1;
              state_q          <= ST_IDLE;
            end else begin
              pte_q     <= pte_rsp_rdata_i;
              pte_ppn_q <= pte_rsp_ppn_c;
              if (pte_rsp_fault_i) begin
                // Step 2's refusal: an access fault, not a page fault.
                pa_q        <= 64'd0;
                fault_q     <= 1'b1;
                cause_q     <= access_cause_c;
                bare_q      <= 1'b0;
                rsp_valid_q <= 1'b1;
                fault_ctr_q <= fault_ctr_q + 32'd1;
                last_fault_cause_q <= {60'd0, access_cause_c};
                last_fault_tval_q  <= va_q;
                state_q     <= ST_DONE;
              end else begin
                state_q <= ST_EVAL;
              end
            end
          end else begin
            // Hold any offered read valid until pte_req_ready_i accepts it, and
            // keep draining in ST_READ until its response arrives.
            if (xl_cancel_i) begin
              cancel_pending_q <= 1'b1;
            end
            if (!beat_sent_q && pte_req_ready_i) begin
              beat_sent_q <= 1'b1;
            end
          end
`endif
        end

        // ------------------------------------------------------------------
        // Steps 3-7 on the PTE just read.
        ST_EVAL: begin
          if (xl_cancel_i) begin
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
            state_q      <= ST_IDLE;
          end else if (!pte_q[0] | reserved_c) begin
`ifdef MOSAIC_PTW_MUTANT_PTE_ERROR_OK
            // NEGATIVE CONTROL: an invalid or reserved PTE is accepted as a
            // mapping to physical zero. The case's V=0 and reserved-encoding
            // checks name it.
            state_q <= ST_COMPOSE;
`else
            // Step 3.
            pa_q        <= 64'd0;
            fault_q     <= 1'b1;
            cause_q     <= page_cause_c;
            bare_q      <= 1'b0;
            rsp_valid_q <= 1'b1;
            fault_ctr_q <= fault_ctr_q + 32'd1;
            last_fault_cause_q <= {60'd0, page_cause_c};
            last_fault_tval_q  <= va_q;
            state_q     <= ST_DONE;
`endif
          end else if (leaf_c) begin
            leaf_ctr_q <= leaf_ctr_q + 32'd1;
`ifdef MOSAIC_PTW_MUTANT_X64_AD_ON_FAULT
            // NEGATIVE CONTROL (W4 v4.0 x86-64 Svadu): issues atomic A/D CAS
            // writeback on a permission-faulting x86-64 leaf walk BEFORE checking
            // permissions!
            if ((guest_fmt_q == FMT_X86_64_PML4) && adue_q && ad_fault_c && perm_fail_c) begin
              x64_nl_upd_q <= 1'b0;
              beat_sent_q  <= 1'b0;
              state_q      <= ST_AD_CMP;
            end else
`endif
            if (perm_fail_c) begin
              // Step 5.
              pa_q        <= 64'd0;
              fault_q     <= 1'b1;
              cause_q     <= page_cause_c;
              bare_q      <= 1'b0;
              rsp_valid_q <= 1'b1;
              fault_ctr_q <= fault_ctr_q + 32'd1;
              last_fault_cause_q <= {60'd0, page_cause_c};
              last_fault_tval_q  <= va_q;
              state_q     <= ST_DONE;
            end else if (align_bad_c) begin
`ifdef MOSAIC_PTW_MUTANT_SUPERPAGE_UNALIGNED
              // NEGATIVE CONTROL: the misaligned-superpage test is dropped, so
              // the low VPN bits are taken from the virtual address and the
              // access is served from the wrong physical page. The case's
              // misaligned-superpage check names it.
              state_q <= ST_COMPOSE;
`else
              // Step 6.
              pa_q        <= 64'd0;
              fault_q     <= 1'b1;
              cause_q     <= page_cause_c;
              bare_q      <= 1'b0;
              rsp_valid_q <= 1'b1;
              fault_ctr_q <= fault_ctr_q + 32'd1;
              last_fault_cause_q <= {60'd0, page_cause_c};
              last_fault_tval_q  <= va_q;
              state_q     <= ST_DONE;
`endif
            end else if (ad_fault_c || x64_nl_any_c) begin
              // Never allow Svadu to set D=1 on a faulting ordinary store to a shadow-stack page.
              if (adue_q && !(pte_is_ss_c && (perm_kind_q == KIND_STORE) && !xl_ss_op_q)) begin
`ifdef MOSAIC_PTW_MUTANT_SVADU_NO_WRITE
                // NEGATIVE CONTROL (Svadu): skips atomic PTE writeback to memory!
                pte_q   <= pte_ad_leaf_wdata_c;
                state_q <= ST_COMPOSE;
`elsif MOSAIC_PTW_MUTANT_SVADU_NONATOMIC
                // NEGATIVE CONTROL (Svadu P1-CORE-03a): skips atomic compare-read
                // and issues a blind non-atomic PTE write that clobbers concurrent
                // peer PTE updates.
                x64_nl_upd_q <= x64_nl_any_c;
                beat_sent_q  <= 1'b0;
                state_q      <= ST_AD_UPD;
`else
                // Svadu step 9: perform coherent atomic CAS (compare-read then
                // lock-held conditional writeback) over the PTE port.
                x64_nl_upd_q <= x64_nl_any_c;
                beat_sent_q  <= 1'b0;
                state_q      <= ST_AD_CMP;
`endif
              end else begin
                // Svade step 9: A=0, or a store with D=0, is a page fault of the
                // original access type. No PTE write is performed.
                pa_q           <= 64'd0;
                fault_q        <= 1'b1;
                cause_q        <= page_cause_c;
                bare_q         <= 1'b0;
                rsp_valid_q    <= 1'b1;
                fault_ctr_q    <= fault_ctr_q + 32'd1;
                ad_fault_ctr_q <= ad_fault_ctr_q + 32'd1;
                last_fault_cause_q <= {60'd0, page_cause_c};
                last_fault_tval_q  <= va_q;
                state_q        <= ST_DONE;
              end
            end else begin
              state_q <= ST_COMPOSE;
            end
          end else if (level_q == 2'd0) begin
            // Step 4's end: a non-leaf at the last level.
            pa_q        <= 64'd0;
            fault_q     <= 1'b1;
            cause_q     <= page_cause_c;
            bare_q      <= 1'b0;
            rsp_valid_q <= 1'b1;
            fault_ctr_q <= fault_ctr_q + 32'd1;
            last_fault_cause_q <= {60'd0, page_cause_c};
            last_fault_tval_q  <= va_q;
            state_q     <= ST_DONE;
          end else begin
            level_q     <= level_q - 2'd1;
            table_ppn_q <= pte_ppn_q;
            if (guest_fmt_q == FMT_ARMV8_VMSA4K) begin
              arm_aptable_q  <= arm_aptable_q  | pte_q[62:61];
              arm_uxntable_q <= arm_uxntable_q | pte_q[60];
              arm_pxntable_q <= arm_pxntable_q | pte_q[59];
            end else if (guest_fmt_q == FMT_X86_64_PML4) begin
              x64_rw_acc_q <= x64_rw_acc_q & pte_q[1];
              x64_us_acc_q <= x64_us_acc_q & pte_q[2];
              x64_nx_acc_q <= x64_nx_acc_q | pte_q[63];
              if (adue_q && !pte_q[5]) begin
                case (level_q)
                  2'd3: begin
                    x64_nl_need_q[2] <= 1'b1;
                    x64_nl_pte2_q    <= pte_q;
                  end
                  2'd2: begin
                    x64_nl_need_q[1] <= 1'b1;
                    x64_nl_ppn1_q    <= table_ppn_q;
                    x64_nl_pte1_q    <= pte_q;
                  end
                  2'd1: begin
                    x64_nl_need_q[0] <= 1'b1;
                    x64_nl_ppn0_q    <= table_ppn_q;
                    x64_nl_pte0_q    <= pte_q;
                  end
                  default: ;
                endcase
              end
            end
            state_q     <= ST_READ;
          end
        end

        // ------------------------------------------------------------------
        // Step 7a (Svadu): atomic compare-read (CAS Phase 1) on the target PTE.
        // If current memory matches `pte_ad_cmp_exp_c`, proceed under held atomic
        // lock to ST_AD_UPD; on mismatch (concurrent peer PTE update), issue ZERO
        // write and restart walk cleanly from Step 2 (root table).
        ST_AD_CMP: begin
          if (beat_sent_q && pte_rsp_valid_i) begin
            beat_sent_q <= 1'b0;
            if (cancel_pending_q || xl_cancel_i) begin
              cancel_pending_q <= 1'b0;
              x64_nl_need_q    <= 3'd0;
              x64_nl_upd_q     <= 1'b0;
              rsp_valid_q      <= 1'b0;
              cancel_ctr_q     <= cancel_ctr_q + 32'd1;
              state_q          <= ST_IDLE;
            end else if (pte_rsp_fault_i) begin
              pa_q               <= 64'd0;
              fault_q            <= 1'b1;
              cause_q            <= access_cause_c;
              bare_q             <= 1'b0;
              x64_nl_need_q      <= 3'd0;
              x64_nl_upd_q       <= 1'b0;
              rsp_valid_q        <= 1'b1;
              fault_ctr_q        <= fault_ctr_q + 32'd1;
              last_fault_cause_q <= {60'd0, access_cause_c};
              last_fault_tval_q  <= va_q;
              state_q            <= ST_DONE;
            end else if (pte_rsp_rdata_i == pte_ad_cmp_exp_c) begin
              state_q <= ST_AD_UPD;
            end else begin
              level_q        <= sv48_q ? 2'd3 : 2'd2;
              table_ppn_q    <= root_ppn_q;
              arm_aptable_q  <= 2'b00;
              arm_uxntable_q <= 1'b0;
              arm_pxntable_q <= 1'b0;
              x64_rw_acc_q   <= 1'b1;
              x64_us_acc_q   <= 1'b1;
              x64_nx_acc_q   <= 1'b0;
              x64_nl_need_q  <= 3'd0;
              x64_nl_upd_q   <= 1'b0;
              state_q        <= ST_READ;
            end
          end else begin
            if (xl_cancel_i) begin
              cancel_pending_q <= 1'b1;
            end
            if (!beat_sent_q && pte_req_ready_i) begin
              beat_sent_q <= 1'b1;
            end
          end
        end

        // ------------------------------------------------------------------
        // Step 7b (Svadu): lock-held atomic PTE A/D writeback (CAS Phase 2).
        ST_AD_UPD: begin
          if (beat_sent_q && pte_rsp_valid_i) begin
            beat_sent_q <= 1'b0;
            if (cancel_pending_q || xl_cancel_i) begin
              cancel_pending_q <= 1'b0;
              x64_nl_need_q    <= 3'd0;
              x64_nl_upd_q     <= 1'b0;
              rsp_valid_q      <= 1'b0;
              cancel_ctr_q     <= cancel_ctr_q + 32'd1;
              state_q          <= ST_IDLE;
            end else if (pte_rsp_fault_i) begin
              pa_q               <= 64'd0;
              fault_q            <= 1'b1;
              cause_q            <= access_cause_c;
              bare_q             <= 1'b0;
              x64_nl_need_q      <= 3'd0;
              x64_nl_upd_q       <= 1'b0;
              rsp_valid_q        <= 1'b1;
              fault_ctr_q        <= fault_ctr_q + 32'd1;
              last_fault_cause_q <= {60'd0, access_cause_c};
              last_fault_tval_q  <= va_q;
              state_q            <= ST_DONE;
            end else if (pte_rsp_cas_abort_i) begin
              // Phase-2 Svadu CAS aborted before hitting memory (snoop/write collision):
              // restart cleanly from root page table without clobbering peer PTE updates.
              level_q        <= sv48_q ? 2'd3 : 2'd2;
              table_ppn_q    <= root_ppn_q;
              arm_aptable_q  <= 2'b00;
              arm_uxntable_q <= 1'b0;
              arm_pxntable_q <= 1'b0;
              x64_rw_acc_q   <= 1'b1;
              x64_us_acc_q   <= 1'b1;
              x64_nx_acc_q   <= 1'b0;
              x64_nl_need_q  <= 3'd0;
              x64_nl_upd_q   <= 1'b0;
              state_q        <= ST_READ;
            end else if (x64_nl_upd_eff_c) begin
              x64_nl_need_q <= x64_nl_rem_c;
              if (x64_nl_rem_c != 3'd0) begin
                x64_nl_upd_q <= 1'b1;
                state_q      <= ST_AD_CMP;
              end else if (ad_fault_c) begin
                x64_nl_upd_q <= 1'b0;
                state_q      <= ST_AD_CMP;
              end else begin
                x64_nl_upd_q <= 1'b0;
                state_q      <= ST_COMPOSE;
              end
            end else begin
              pte_q   <= pte_ad_leaf_wdata_c;
              state_q <= ST_COMPOSE;
            end
          end else begin
            if (xl_cancel_i) begin
              cancel_pending_q <= 1'b1;
            end
            if (!beat_sent_q && pte_req_ready_i) begin
              beat_sent_q <= 1'b1;
            end
          end
        end

        // ------------------------------------------------------------------
        // Step 8: compose the physical address and present the result.
        ST_COMPOSE: begin
`ifndef MOSAIC_PTW_MUTANT_CANCEL_DROP
          if (xl_cancel_i) begin
            cancel_ctr_q <= cancel_ctr_q + 32'd1;
            state_q      <= ST_IDLE;
          end else begin
`endif
            pa_q         <= {8'd0, ppn_eff_c, va_q[11:0]};
            fault_q      <= 1'b0;
            cause_q      <= 4'd0;
            perms_q      <= eff_perms_c;
            attr_q       <= eff_attr_c;
            pbmt_q       <= eff_pbmt_c;
            bare_q       <= 1'b0;
            leaf_level_q <= napot_c ? 2'd0 : level_q;
            rsp_valid_q  <= 1'b1;
            state_q      <= ST_DONE;
`ifndef MOSAIC_PTW_MUTANT_CANCEL_DROP
          end
`endif
        end

        // ------------------------------------------------------------------
        ST_DONE: begin
          // Hold the result. A cancel here drops it: the requester that
          // cancelled is not waiting for an answer.
          if (xl_cancel_i) begin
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


`endif  // MOSAIC_PTW_SV_
