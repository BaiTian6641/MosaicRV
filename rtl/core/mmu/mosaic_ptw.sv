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
//   MOSAIC_PTW_MUTANT_PAE32_HIGHBITS_OK   NEGATIVE CONTROL (W4 v3.1 PAE32):
//                                         accepts VA[63:32]!=0 without faulting.
//   MOSAIC_PTW_MUTANT_SV57_NONCANON_OK    NEGATIVE CONTROL (W4 v3.1 Sv57/PML5):
//                                         accepts non-canonical 57-bit VA.
//   MOSAIC_PTW_MUTANT_X86_WP_IGNORED      NEGATIVE CONTROL (W4 v3.1 x86 WP):
//                                         ignores CR0.WP=1, letting S-mode write
//                                         read-only pages.
//   MOSAIC_PTW_MUTANT_ARM_TTBR1_MIX       NEGATIVE CONTROL (W4 v3.1 ARM TTBR1):
//                                         ignores VA[63] under arm_ttbr1_en_i=1
//                                         and walks TTBR0 instead of TTBR1.
//   MOSAIC_PTW_MUTANT_PAT_IGNORED         NEGATIVE CONTROL (W4 v3.1 x86 PAT):
//                                         ignores PAT bit (bit 7 on 4K leaf,
//                                         bit 12 on 2M/1G PS leaf) in LUT index.
// ============================================================================

`ifndef MOSAIC_PTW_SV_
`define MOSAIC_PTW_SV_

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*xl_pg_sz_o*"
lint_off -rule PINMISSING -file "*" -match "*xl_pg_sz_clamped_o*"
lint_off -rule PINMISSING -file "*" -match "*xl_va_width_o*"
`verilog
`endif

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
    // xl_gstage_i=1 since G-stage hgatp is always RISC-V Sv39x4/Sv48x4/Sv57x4):
    //   2'b00 = FMT_RV           (native RISC-V Sv39/Sv48/Sv57/PG16K)
    //   2'b01 = FMT_ARMV8_VMSA4K (ARMv8 VMSAv8-64; granule via arm_granule_i)
    //   2'b10 = FMT_X86_64_PML4  (x86-64 PML4 4-level walker)
    //   2'b11 = FMT_RESERVED     (clean page fault before any PTE read)
    input  logic [1:0]  hptw_guest_fmt_i = 2'b00,
    // W4 v3.1 Descriptor-Driven Multi-Radix PTW extensions (100% backward-compatible
    // defaults; ignored when xl_gstage_i=1):
    //   hptw_fmt_ext_i == 3'd0: legacy hptw_guest_fmt_i[1:0] selects format
    //   hptw_fmt_ext_i == 3'd1: ARMv8-A VMSA (4K/16K/64K via arm_granule_i)
    //   hptw_fmt_ext_i == 3'd2: x86-64 PML4 (4-level, 48-bit)
    //   hptw_fmt_ext_i == 3'd3: x86-64 PML5 (5-level, 57-bit)
    //   hptw_fmt_ext_i == 3'd4: x86-32 PAE32 (3-level 2+9+9, 32-bit unsigned)
    //   hptw_fmt_ext_i == 3'd5: LoongArch64 variable-radix (PWCL / PWCH)
    //   hptw_fmt_ext_i == 3'd6..7: reserved (clean page fault, 0 PTE reads)
    input  logic [2:0]  hptw_fmt_ext_i    = 3'd0,
    input  logic        x86_cr0_wp_i      = 1'b1,
    input  logic [1:0]  arm_granule_i     = 2'd0,
    input  logic        arm_ttbr1_en_i    = 1'b0,
    input  logic [43:0] arm_ttbr1_ppn_i   = 44'd0,
    input  logic [5:0]  arm_t0sz_i        = 6'd16,
    input  logic [5:0]  arm_t1sz_i        = 6'd16,
    input  logic [15:0] mem_attr_lut_i    = 16'd0,
    input  logic        mem_attr_lut_en_i = 1'b0,
    input  logic [31:0] la_pwcl_i         = 32'd0,
    input  logic [31:0] la_pwch_i         = 32'd0,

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
    // Canonical W4 v3.1 Phase 1A/1B page-size & VA-width encodings:
    //   xl_pg_sz_o:    0=4K, 1=16K, 2=64K, 3=2M, 4=32M, 5=1G, 6=512M, 7=512G
    //   xl_va_width_o: 0=39b, 1=48b, 2=57b, 3=32b unsigned (PAE32)
    output logic [2:0]  xl_pg_sz_o,
    output logic        xl_pg_sz_clamped_o,
    output logic [1:0]  xl_va_width_o,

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
  localparam logic [3:0] SATP_MODE_SV57 = 4'd10;

  localparam logic [1:0] FMT_RV           = 2'b00;
  localparam logic [1:0] FMT_ARMV8_VMSA4K = 2'b01;
  localparam logic [1:0] FMT_X86_64_PML4  = 2'b10;
  localparam logic [1:0] FMT_RESERVED     = 2'b11;

  // Unified internal format code (all 4 architecture families in one FSM).
  localparam logic [2:0] UFMT_RV        = 3'd0;
  localparam logic [2:0] UFMT_ARMV8     = 3'd1;
  localparam logic [2:0] UFMT_X64_PML4  = 3'd2;
  localparam logic [2:0] UFMT_X64_PML5  = 3'd3;
  localparam logic [2:0] UFMT_X86_PAE32 = 3'd4;
  localparam logic [2:0] UFMT_LA64      = 3'd5;
  localparam logic [2:0] UFMT_RESERVED  = 3'd7;

  // Canonical page-size and VA-width encodings (W4 v3.1 Phase 1A/1B).
  localparam logic [2:0] PGSZ_4K   = 3'd0;
  localparam logic [2:0] PGSZ_16K  = 3'd1;
  localparam logic [2:0] PGSZ_64K  = 3'd2;
  localparam logic [2:0] PGSZ_2M   = 3'd3;
  localparam logic [2:0] PGSZ_32M  = 3'd4;
  localparam logic [2:0] PGSZ_1G   = 3'd5;
  localparam logic [2:0] PGSZ_512M = 3'd6;
  localparam logic [2:0] PGSZ_512G = 3'd7;

  localparam logic [1:0] VAW_39B   = 2'd0;
  localparam logic [1:0] VAW_48B   = 2'd1;
  localparam logic [1:0] VAW_57B   = 2'd2;
  localparam logic [1:0] VAW_32B_U = 2'd3;

  function automatic logic [2:0] decode_ufmt(input logic       gstage,
                                             input logic [1:0] gfmt,
                                             input logic [2:0] fext);
    if (gstage) begin
      decode_ufmt = UFMT_RV;
    end else if (fext != 3'd0) begin
      case (fext)
        3'd1:    decode_ufmt = UFMT_ARMV8;
        3'd2:    decode_ufmt = UFMT_X64_PML4;
        3'd3:    decode_ufmt = UFMT_X64_PML5;
        3'd4:    decode_ufmt = UFMT_X86_PAE32;
        3'd5:    decode_ufmt = UFMT_LA64;
        default: decode_ufmt = UFMT_RESERVED;
      endcase
    end else begin
      case (gfmt)
        FMT_RV:           decode_ufmt = UFMT_RV;
        FMT_ARMV8_VMSA4K: decode_ufmt = UFMT_ARMV8;
        FMT_X86_64_PML4:  decode_ufmt = UFMT_X64_PML4;
        FMT_RESERVED:     decode_ufmt = UFMT_RESERVED;
        default:          decode_ufmt = UFMT_RESERVED;
      endcase
    end
  endfunction

  function automatic logic [1:0] decode_attr_lut(input logic [15:0] lut,
                                                 input logic [2:0]  idx);
    logic [1:0] raw;
    case (idx)
      3'd0:    raw = lut[1:0];
      3'd1:    raw = lut[3:2];
      3'd2:    raw = lut[5:4];
      3'd3:    raw = lut[7:6];
      3'd4:    raw = lut[9:8];
      3'd5:    raw = lut[11:10];
      3'd6:    raw = lut[13:12];
      default: raw = lut[15:14];
    endcase
    decode_attr_lut = (raw == 2'b11) ? 2'b00 : raw;
  endfunction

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

  // The walk position: the current level (level_q=3..0, level4_q=1 for level 4),
  // the initial root level (for Svadu CAS-mismatch re-walk), the current table's
  // PPN, the latched root table PPN, and the PTE being examined.
  logic [1:0]  level_q;
  logic        level4_q;
  logic [1:0]  init_level_q;
  logic        init_level4_q;
  logic [43:0] table_ppn_q;
  logic [43:0] root_ppn_q;

  // Which walk this is, and which access class its permission/A-D checks use.
  // Both are latched with the request so one walk sees one answer.
  logic        gstage_q;
  logic        sv48_q;
  logic        sv57_q;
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
  logic [1:0]  req_va_width_q;
  // Hierarchical table permission accumulators for ARMv8 and x86.
  logic [1:0]  arm_aptable_q;
  logic        arm_uxntable_q;
  logic        arm_pxntable_q;
  logic        x64_rw_acc_q;
  logic        x64_us_acc_q;
  logic        x64_nx_acc_q;
  // Deferred x86 non-leaf Accessed (A = pte[5]) CAS tracker (used only when
  // x86 format is active && adue_q == 1'b1). Non-leaf A updates are deferred
  // until AFTER the leaf passes all validity, permission, and alignment checks
  // so a faulting walk NEVER issues any PTE write.
  //   x64_nl_need3_q -> level 4 (PML5E, table PPN = root_ppn_q)
  //   bit [2]        -> level 3 (PML4E, table PPN = x64_nl_ppn2_q / root_ppn_q)
  //   bit [1]        -> level 2 (PDPTE, table PPN = x64_nl_ppn1_q; unused on PAE32)
  //   bit [0]        -> level 1 (PDE,   table PPN = x64_nl_ppn0_q)
  logic        x64_nl_need3_q;
  logic [2:0]  x64_nl_need_q;
  logic        x64_nl_upd_q;
  logic [43:0] x64_nl_ppn2_q;
  logic [43:0] x64_nl_ppn1_q;
  logic [43:0] x64_nl_ppn0_q;
  logic [63:0] x64_nl_pte3_q;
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
  logic [2:0]  pg_sz_q;
  logic        pg_sz_clamped_q;
  logic [1:0]  va_width_q;

  // ---------------------------------------------------------------- counters
  logic [31:0] walk_ctr_q, bare_ctr_q, leaf_ctr_q, fault_ctr_q;
  logic [31:0] ad_fault_ctr_q, cancel_ctr_q;
  logic [63:0] last_fault_cause_q, last_fault_tval_q;

  // ==========================================================================
  // Combinatorial helpers on the current PTE and walk position
  // ==========================================================================
  // Architectural CSR configuration inputs are held stable by the requester
  // across an active walk (and ignored on G-stage walks). Reading them directly
  // avoids duplicating ~160b of CSR shadow FFs and lets synthesis/formal prune
  // unused format logic cleanly when tied to defaults.
  logic [2:0]  cfg_fmt_ext_c;
  logic        cfg_x86_cr0_wp_c;
  logic [1:0]  cfg_arm_granule_c;
  logic        cfg_arm_ttbr1_en_c;
  logic [5:0]  cfg_arm_txsz_c;
  logic [5:0]  cfg_arm_ia_bits_c;
  logic [15:0] cfg_mem_attr_lut_c;
  logic        cfg_mem_attr_lut_en_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] cfg_la_pwcl_c;
  logic [31:0] cfg_la_pwch_c;
  /* verilator lint_on UNUSEDSIGNAL */

  assign cfg_fmt_ext_c         = gstage_q ? 3'd0  : hptw_fmt_ext_i;
  assign cfg_x86_cr0_wp_c      = gstage_q ? 1'b1  : x86_cr0_wp_i;
  assign cfg_arm_granule_c     = gstage_q ? 2'd0  : arm_granule_i;
  assign cfg_arm_ttbr1_en_c    = gstage_q ? 1'b0  : arm_ttbr1_en_i;
  assign cfg_arm_txsz_c        = va_q[63] ? arm_t1sz_i : arm_t0sz_i;
  assign cfg_arm_ia_bits_c     = 6'd0 - cfg_arm_txsz_c;
  assign cfg_mem_attr_lut_c    = gstage_q ? 16'd0 : mem_attr_lut_i;
  assign cfg_mem_attr_lut_en_c = gstage_q ? 1'b0  : mem_attr_lut_en_i;
  assign cfg_la_pwcl_c         = gstage_q ? 32'd0 : la_pwcl_i;
  assign cfg_la_pwch_c         = gstage_q ? 32'd0 : la_pwch_i;

  logic [2:0]  ufmt_c;
  logic        rv_is_any_c;
  logic        arm_is_any_c;
  logic        x86_is_pml4_c;
  logic        x86_is_pml5_c;
  logic        x86_is_pae32_c;
  logic        x86_is_any_c;
  logic        la_is_any_c;
  logic        is_5lvl_capable_c;
  logic        eff_level4_c;
  logic        eff_lut_en_c;

  assign ufmt_c            = decode_ufmt(gstage_q, guest_fmt_q, cfg_fmt_ext_c);
  assign rv_is_any_c       = (ufmt_c == UFMT_RV);
  assign arm_is_any_c      = (ufmt_c == UFMT_ARMV8);
  assign x86_is_pml4_c     = (ufmt_c == UFMT_X64_PML4);
  assign x86_is_pml5_c     = (ufmt_c == UFMT_X64_PML5);
  assign x86_is_pae32_c    = (ufmt_c == UFMT_X86_PAE32);
  assign x86_is_any_c      = x86_is_pml4_c || x86_is_pml5_c || x86_is_pae32_c;
  assign la_is_any_c       = (ufmt_c == UFMT_LA64);
  assign is_5lvl_capable_c = (rv_is_any_c && sv57_q && !pg16k_q) ||
                             x86_is_pml5_c || la_is_any_c;
  assign eff_level4_c      = level4_q && is_5lvl_capable_c;
  assign eff_lut_en_c      = cfg_mem_attr_lut_en_c;

  // LoongArch64 PWCL / PWCH active level base & width extraction
  logic [5:0]  la_w0_c, la_w1_c, la_w2_c, la_w3_c, la_w4_c;
  logic [5:0]  la_b0_c, la_b1_c, la_b2_c, la_b3_c, la_b4_c;
  logic [5:0]  la_cur_base_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [5:0]  la_cur_width_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [1:0]  la_next_level_c;
  assign la_b0_c = {1'b0, cfg_la_pwcl_c[4:0]};
  assign la_w0_c = {1'b0, cfg_la_pwcl_c[9:5]};
  assign la_b1_c = {1'b0, cfg_la_pwcl_c[14:10]};
  assign la_w1_c = {1'b0, cfg_la_pwcl_c[19:15]};
  assign la_b2_c = {1'b0, cfg_la_pwcl_c[24:20]};
  assign la_w2_c = {1'b0, cfg_la_pwcl_c[29:25]};
  assign la_b3_c = cfg_la_pwch_c[5:0];
  assign la_w3_c = cfg_la_pwch_c[11:6];
  assign la_b4_c = cfg_la_pwch_c[17:12];
  assign la_w4_c = cfg_la_pwch_c[23:18];

  always_comb begin
    if (eff_level4_c) begin
      la_cur_base_c  = la_b4_c;
      la_cur_width_c = la_w4_c;
      if (la_w3_c != 6'd0)      la_next_level_c = 2'd3;
      else if (la_w2_c != 6'd0) la_next_level_c = 2'd2;
      else if (la_w1_c != 6'd0) la_next_level_c = 2'd1;
      else                      la_next_level_c = 2'd0;
    end else begin
      case (level_q)
        2'd3: begin
          la_cur_base_c  = la_b3_c;
          la_cur_width_c = la_w3_c;
          if (la_w2_c != 6'd0)      la_next_level_c = 2'd2;
          else if (la_w1_c != 6'd0) la_next_level_c = 2'd1;
          else                      la_next_level_c = 2'd0;
        end
        2'd2: begin
          la_cur_base_c  = la_b2_c;
          la_cur_width_c = la_w2_c;
          if (la_w1_c != 6'd0)      la_next_level_c = 2'd1;
          else                      la_next_level_c = 2'd0;
        end
        2'd1: begin
          la_cur_base_c   = la_b1_c;
          la_cur_width_c  = la_w1_c;
          la_next_level_c = 2'd0;
        end
        default: begin
          la_cur_base_c   = la_b0_c;
          la_cur_width_c  = la_w0_c;
          la_next_level_c = 2'd0;
        end
      endcase
    end
  end

  logic [12:0] vpn_13b_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] va_arm_idx_c;
  logic [63:0] la_va_sh_c;
  logic [13:0] la_vpn_mask14_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [43:0] ppn_eff_c;
  logic        align_bad_c;
  logic        perm_fail_c;
  logic        leaf_c;
  logic        pte_valid_c;
  logic        reserved_c;
  logic [1:0]  pbmt_c;
  logic        napot_c;
  logic        napot_valid_c;
  logic [43:0] napot_ppn_c;
  logic [63:0] pte_addr_c;
  logic [3:0]  page_cause_c;
  logic [3:0]  access_cause_c;
  logic [2:0]  eff_pg_sz_c;
  logic        eff_pg_sz_clamped_c;

  always_comb begin
    case (kind_q)
      KIND_STORE: begin page_cause_c = 4'd15; access_cause_c = 4'd7; end
      KIND_FETCH: begin page_cause_c = 4'd12; access_cause_c = 4'd1; end
      default:    begin page_cause_c = 4'd13; access_cause_c = 4'd5; end
    endcase
  end

  // ARMv8 TTBR0/TTBR1 index mask strips upper sign bits above ia_bits.
  assign va_arm_idx_c    = cfg_arm_ttbr1_en_c
                           ? (va_q & ((64'd1 << cfg_arm_ia_bits_c) - 64'd1))
                           : va_q;
  assign la_va_sh_c      = la_is_any_c ? (va_q >> la_cur_base_c) : 64'd0;
  assign la_vpn_mask14_c = la_is_any_c ? ((14'd1 << la_cur_width_c[3:0]) - 14'd1) : 14'd0;

  always_comb begin
    vpn_13b_c = 13'd0;
    if (la_is_any_c) begin
      vpn_13b_c = la_va_sh_c[12:0] & la_vpn_mask14_c[12:0];
    end else if (arm_is_any_c) begin
      if (cfg_arm_granule_c == 2'd2) begin
        // ARMv8 64 KiB granule: L1=[47:42], L2=[41:29], L3=[28:16]
        case (level_q)
          2'd2:    vpn_13b_c = {7'd0, va_arm_idx_c[47:42]};
          2'd1:    vpn_13b_c = va_arm_idx_c[41:29];
          default: vpn_13b_c = va_arm_idx_c[28:16];
        endcase
      end else if (cfg_arm_granule_c == 2'd1) begin
        // ARMv8 16 KiB granule: L0=[47], L1=[46:36], L2=[35:25], L3=[24:14]
        case (level_q)
          2'd3:    vpn_13b_c = {12'd0, va_arm_idx_c[47]};
          2'd2:    vpn_13b_c = {2'd0,  va_arm_idx_c[46:36]};
          2'd1:    vpn_13b_c = {2'd0,  va_arm_idx_c[35:25]};
          default: vpn_13b_c = {2'd0,  va_arm_idx_c[24:14]};
        endcase
      end else begin
        // ARMv8 4 KiB granule: 9b/level
        case (level_q)
          2'd3:    vpn_13b_c = {4'd0, va_arm_idx_c[47:39]};
          2'd2:    vpn_13b_c = {4'd0, va_arm_idx_c[38:30]};
          2'd1:    vpn_13b_c = {4'd0, va_arm_idx_c[29:21]};
          default: vpn_13b_c = {4'd0, va_arm_idx_c[20:12]};
        endcase
      end
    end else if (x86_is_any_c) begin
      if (eff_level4_c) begin
        vpn_13b_c = {4'd0, va_q[56:48]};
      end else begin
        case (level_q)
          2'd3:    vpn_13b_c = {4'd0, va_q[47:39]};
          2'd2:    vpn_13b_c = x86_is_pae32_c ? {11'd0, va_q[31:30]}
                                              : {4'd0,  va_q[38:30]};
          2'd1:    vpn_13b_c = {4'd0, va_q[29:21]};
          default: vpn_13b_c = {4'd0, va_q[20:12]};
        endcase
      end
    end else if (pg16k_q) begin
      // Hardware 16 KiB page granule (`PG16K`): 14-bit page offset, 11-bit
      // VPN index per level (2048 x 8B PTE per 16 KiB page table).
      case (level_q)
        2'd3:    vpn_13b_c = gstage_q ? (sv57_q ? {1'd0, va_q[58:47]} : {10'd0, va_q[49:47]})
                                      : (sv57_q ? {3'd0, va_q[56:47]} : {12'd0, va_q[47]});
        2'd2:    vpn_13b_c = (sv48_q || sv57_q)
                             ? {2'd0, va_q[46:36]}
                             : (gstage_q ? {8'd0, va_q[40:36]} : {10'd0, va_q[38:36]});
        2'd1:    vpn_13b_c = {2'd0, va_q[35:25]};
        default: vpn_13b_c = {2'd0, va_q[24:14]};
      endcase
    end else begin
      if (eff_level4_c) begin
        // Sv57 / Sv57x4 level 4 (11-bit root for Sv57x4 G-stage, 9-bit for S/VS)
        vpn_13b_c = gstage_q ? {2'd0, va_q[58:48]} : {4'd0, va_q[56:48]};
      end else begin
        case (level_q)
          // Standard 4 KiB page granule (Sv39 / Sv48 / Sv57 / x4 G-stage):
          2'd3:    vpn_13b_c = (gstage_q && !sv57_q) ? {2'd0, va_q[49:39]} : {4'd0, va_q[47:39]};
          2'd2:    vpn_13b_c = (gstage_q && !sv48_q && !sv57_q) ? {2'd0, va_q[40:30]}
                                                                : {4'd0, va_q[38:30]};
          2'd1:    vpn_13b_c = {4'd0, va_q[29:21]};
          default: vpn_13b_c = {4'd0, va_q[20:12]};
        endcase
      end
    end
  end

  always_comb begin
    if (la_is_any_c || (arm_is_any_c && (cfg_arm_granule_c != 2'd0))) begin
      pte_addr_c = {8'd0, table_ppn_q, 12'd0} + {48'd0, vpn_13b_c, 3'd0};
    end else if (pg16k_q) begin
      if (gstage_q && sv57_q && (level_q == 2'd3)) begin
        // Sv57x4 + PG16K uses a 32 KiB (4096-entry, 12-bit index) root table to cover full 59-bit GPA.
        pte_addr_c = {8'd0, table_ppn_q[43:3], 15'd0} | {48'd0, vpn_13b_c, 3'd0};
      end else begin
        pte_addr_c = {8'd0, table_ppn_q[43:2], 14'd0} | {48'd0, vpn_13b_c, 3'd0};
      end
    end else begin
      pte_addr_c = {8'd0, table_ppn_q,       12'd0} | {48'd0, vpn_13b_c, 3'd0};
    end
  end

  // Step 8's composition, and step 6's alignment test in the same units:
  // `ppn_eff_c` always represents `pa[55:12]` so `{8'd0, ppn_eff_c, va_q[11:0]}`
  // composes the exact 56-bit physical address across all formats & granules.
  logic [5:0]  la_ppn_sh_c;
  logic [43:0] la_lo_mask_c;
  assign la_ppn_sh_c  = (la_is_any_c && (la_cur_base_c >= 6'd12)) ? (la_cur_base_c - 6'd12) : 6'd0;
  assign la_lo_mask_c = la_is_any_c ? ((44'd1 << la_ppn_sh_c) - 44'd1) : 44'd0;

  always_comb begin
    ppn_eff_c   = pte_ppn_q;
    align_bad_c = 1'b0;
    if (la_is_any_c) begin
      ppn_eff_c = (pte_ppn_q & ~la_lo_mask_c) | (va_q[55:12] & la_lo_mask_c);
      if (eff_level4_c || (level_q != 2'd0)) begin
        // On LA64 Huge leaf (H=1), bit 12 (pte_ppn_q[0]) is Global G; bits [base-1:13] must be 0.
        align_bad_c = ((pte_ppn_q & la_lo_mask_c & ~44'd1) != 44'd0);
      end else begin
        align_bad_c = ((pte_ppn_q & la_lo_mask_c) != 44'd0);
      end
    end else if (arm_is_any_c && (cfg_arm_granule_c == 2'd2)) begin
      // ARMv8 64 KiB granule: L2 512 MiB block (level 1), L3 64 KiB page (level 0)
      if (level_q == 2'd1) begin
        ppn_eff_c   = {pte_ppn_q[43:17], va_q[28:12]};
        align_bad_c = (pte_ppn_q[16:0] != 17'd0);
      end else begin
        ppn_eff_c   = {pte_ppn_q[43:4], va_q[15:12]};
        align_bad_c = (pte_ppn_q[3:0] != 4'd0);
      end
    end else if (arm_is_any_c && (cfg_arm_granule_c == 2'd1)) begin
      // ARMv8 16 KiB granule: L2 32 MiB block (level 1), L3 16 KiB page (level 0)
      if (level_q == 2'd1) begin
        ppn_eff_c   = {pte_ppn_q[43:13], va_q[24:12]};
        align_bad_c = (pte_ppn_q[12:0] != 13'd0);
      end else begin
        ppn_eff_c   = {pte_ppn_q[43:2], va_q[13:12]};
        align_bad_c = (pte_ppn_q[1:0] != 2'd0);
      end
    end else if (pg16k_q) begin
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
    end else if (eff_level4_c) begin
      // Sv57 256 TiB terapage leaf at level 4
      ppn_eff_c   = {pte_ppn_q[43:36], va_q[47:12]};
      align_bad_c = (pte_ppn_q[35:0] != 36'd0);
    end else begin
      case (level_q)
        2'd3: begin
          ppn_eff_c   = {pte_ppn_q[43:27], va_q[38:12]};
          align_bad_c = (pte_ppn_q[26:0] != 27'd0);
        end
        2'd2: begin
          ppn_eff_c   = {pte_ppn_q[43:18], va_q[29:12]};
          align_bad_c = x86_is_any_c
                        ? (pte_ppn_q[17:1] != 17'd0)
                        : (pte_ppn_q[17:0] != 18'd0);
        end
        2'd1: begin
          ppn_eff_c   = {pte_ppn_q[43:9], va_q[20:12]};
          align_bad_c = x86_is_any_c
                        ? (pte_ppn_q[8:1] != 8'd0)
                        : (pte_ppn_q[8:0] != 9'd0);
        end
        default: begin
          ppn_eff_c   = napot_c ? napot_ppn_c : pte_ppn_q;
          align_bad_c = 1'b0;
        end
      endcase
    end
  end

  // Canonical page-size encoding and clamping indicator for the current leaf.
  // `eff_pg_sz_clamped_c` is asserted whenever the architectural leaf covers a
  // span strictly larger than `eff_pg_sz_c` (e.g., PG16K 64G/128T, Sv57 256T,
  // or non-native/oversized LA64 Huge spans), so TLBs never cache sub-granule
  // slices that could miss base-VA SFENCE.VMA / HFENCE.GVMA invalidation.
  always_comb begin
    eff_pg_sz_c         = PGSZ_4K;
    eff_pg_sz_clamped_c = 1'b0;
    if (la_is_any_c) begin
      if (la_cur_base_c >= 6'd39) begin
        eff_pg_sz_c         = PGSZ_512G;
        eff_pg_sz_clamped_c = (la_cur_base_c != 6'd39);
      end else if (la_cur_base_c >= 6'd30) begin
        eff_pg_sz_c         = PGSZ_1G;
        eff_pg_sz_clamped_c = (la_cur_base_c != 6'd30);
      end else if (la_cur_base_c >= 6'd29) begin
        eff_pg_sz_c         = PGSZ_512M;
        eff_pg_sz_clamped_c = (la_cur_base_c != 6'd29);
      end else if (la_cur_base_c >= 6'd25) begin
        eff_pg_sz_c         = PGSZ_32M;
        eff_pg_sz_clamped_c = (la_cur_base_c != 6'd25);
      end else if (la_cur_base_c >= 6'd21) begin
        eff_pg_sz_c         = PGSZ_2M;
        eff_pg_sz_clamped_c = (la_cur_base_c != 6'd21);
      end else if (la_cur_base_c >= 6'd16) begin
        eff_pg_sz_c         = PGSZ_64K;
        eff_pg_sz_clamped_c = (la_cur_base_c != 6'd16);
      end else if (la_cur_base_c >= 6'd14) begin
        eff_pg_sz_c         = PGSZ_16K;
        eff_pg_sz_clamped_c = (la_cur_base_c != 6'd14);
      end else begin
        eff_pg_sz_c         = PGSZ_4K;
        eff_pg_sz_clamped_c = (la_cur_base_c != 6'd12);
      end
    end else if (arm_is_any_c && (cfg_arm_granule_c == 2'd2)) begin
      eff_pg_sz_c = (level_q == 2'd1) ? PGSZ_512M : PGSZ_64K;
    end else if (arm_is_any_c && (cfg_arm_granule_c == 2'd1)) begin
      eff_pg_sz_c = (level_q == 2'd1) ? PGSZ_32M : PGSZ_16K;
    end else if (rv_is_any_c && pg16k_q) begin
      case (level_q)
        2'd3: begin
          eff_pg_sz_c         = PGSZ_512G;
          eff_pg_sz_clamped_c = 1'b1; // 128 TiB > 512 GiB
        end
        2'd2: begin
          eff_pg_sz_c         = PGSZ_1G;
          eff_pg_sz_clamped_c = 1'b1; // 64 GiB > 1 GiB
        end
        2'd1:    eff_pg_sz_c = PGSZ_32M;
        default: eff_pg_sz_c = napot_c ? PGSZ_64K : PGSZ_16K;
      endcase
    end else if (eff_level4_c) begin
      eff_pg_sz_c         = PGSZ_512G;
      eff_pg_sz_clamped_c = 1'b1; // 256 TiB > 512 GiB
    end else begin
      case (level_q)
        2'd3:    eff_pg_sz_c = PGSZ_512G;
        2'd2:    eff_pg_sz_c = PGSZ_1G;
        2'd1:    eff_pg_sz_c = PGSZ_2M;
        default: eff_pg_sz_c = napot_c ? PGSZ_64K : PGSZ_4K;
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
  logic        x64_wp_bypass_c;
  logic        x86_pat_bit_c;
  logic [2:0]  x86_pat_idx_c;
  logic [3:0]  x64_perms_c;
  logic [3:0]  x64_chk_perms_c;
  logic [2:0]  x64_attr_c;
  logic [1:0]  x64_pbmt_c;
  logic        x64_ad_fault_c;
  logic        la_leaf_c;
  logic        la_valid_c;
  logic        la_r_c, la_w_c, la_x_c, la_u_c, la_g_c;
  logic [1:0]  la_cur_plv_c;
  logic        la_plv_ok_c;
  logic        la_op_ok_c;
  logic        la_perm_fail_c;
  logic [3:0]  la_perms_c;
  logic [2:0]  la_attr_c;
  logic [1:0]  la_pbmt_c;
  logic        la_ad_fault_c;
  logic [3:0]  eff_perms_c;
  logic [2:0]  eff_attr_c;
  logic [1:0]  eff_pbmt_c;
  logic [43:0] pte_rsp_ppn_c;

  always_comb begin
    case (ufmt_c)
      UFMT_ARMV8:     pte_rsp_ppn_c = {8'd0, pte_rsp_rdata_i[47:12]};
      UFMT_X64_PML4,
      UFMT_X64_PML5,
      UFMT_X86_PAE32: pte_rsp_ppn_c = {4'd0, pte_rsp_rdata_i[51:12]};
      UFMT_LA64:      pte_rsp_ppn_c = {8'd0, pte_rsp_rdata_i[47:12]};
      default:        pte_rsp_ppn_c = pte_rsp_rdata_i[53:10];
    endcase
  end

  assign pte_is_ss_c = rv_is_any_c && sse_en_q && !gstage_q &&
                       !pte_q[3] && pte_q[2] && !pte_q[1];
  assign rv_leaf_c   = pte_q[1] | pte_q[3] | pte_is_ss_c;
  assign pbmt_c      = pte_q[62:61];
  assign napot_c     = rv_is_any_c && pte_q[63];

  // Svnapot: N=1 is the NAPOT marker. It is valid only at the last level
  // (`!eff_level4_c && level_q == 0`) with `pte.ppn[3:0] == 4'b1000`.
  assign napot_valid_c = !eff_level4_c && (level_q == 2'd0) && (pte_ppn_q[3:0] == 4'b1000);
  assign napot_ppn_c   = {pte_ppn_q[43:4], va_q[15:12]};

  // The reserved-encoding test.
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

  // ARMv8-A VMSA descriptor decode (4K / 16K / 64K granules):
  //   - Page  (level == 0, pte[1:0] == 2'b11): 4K / 16K / 64K leaf
  //   - Block (level == 1, pte[1:0] == 2'b01): 2M / 32M / 512M leaf
  //   - Block (level == 2, 4K only, pte[1:0] == 2'b01): 1G leaf
  //   - Table (level > 0,  pte[1:0] == 2'b11): descend + accumulate APTable/UXNTable/PXNTable
  //   - Reserved: pte[1:0] == 2'b01 at level 0, level 3, or level 2 on 16K/64K
  assign arm_leaf_c     = ((level_q == 2'd0) && (pte_q[1:0] == 2'b11)) ||
                          ((level_q == 2'd1) && (pte_q[1:0] == 2'b01)) ||
                          ((level_q == 2'd2) && (cfg_arm_granule_c == 2'd0) && (pte_q[1:0] == 2'b01));
  assign arm_reserved_c = ((level_q == 2'd3) && (pte_q[1:0] == 2'b01)) ||
                          ((level_q == 2'd2) && (cfg_arm_granule_c != 2'd0) && (pte_q[1:0] == 2'b01)) ||
                          ((level_q == 2'd0) && (pte_q[1:0] == 2'b01));
  assign arm_r_c        = 1'b1;
`ifdef MOSAIC_PTW_MUTANT_ARM_DBM_ON_RO
  // NEGATIVE CONTROL (W4 v4.0 ARMv8 DBM): ignores APTable[1] (hierarchical RO)
  // when DBM (pte[51]) == 1 and adue_q == 1, illegally promoting a hierarchically
  // read-only page to writable.
  assign arm_w_c        = (!pte_q[7] && !arm_aptable_q[1]) || (adue_q && pte_q[51]);
`else
  // ARMv8.1-TTHM Hardware Dirty Bit Modifier (DBM = pte[51]):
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
    if (eff_lut_en_c) begin
      arm_pbmt_c = decode_attr_lut(cfg_mem_attr_lut_c, pte_q[4:2]);
    end else begin
      case (pte_q[4:2])
        3'd0:    arm_pbmt_c = 2'b00; // PMA
        3'd1:    arm_pbmt_c = 2'b01; // NC
        3'd2:    arm_pbmt_c = 2'b10; // IO
        default: arm_pbmt_c = 2'b00; // PMA
      endcase
    end
  end
  assign arm_ad_fault_c = (pte_q[10] == 1'b0) ||
                          ((perm_kind_q == KIND_STORE) && !arm_dirty_c);

  // x86-64 PML4 / PML5 and x86-32 PAE32 descriptor decode:
  //   - Present: pte[0] == 1 (0 -> page fault at any level)
  //   - Leaf: (!eff_level4_c && level == 0), OR (level == 1 && PS),
  //           OR (!x86_is_pae32_c && !eff_level4_c && level == 2 && PS)
  //   - Reserved: (eff_level4_c && PS), OR (level == 3 && PS),
  //               OR (x86_is_pae32_c && level == 2 && PS)
  //   - Permissions: R=1, W=acc_rw & pte[1], U=acc_us & pte[2], X=!(acc_nx | pte[63])
  //   - CR0.WP: when x86_cr0_wp_q==0 and priv_q==S, supervisor write to RO page allowed!
  //   - PAT: bit 7 on 4K leaf (level 0), bit 12 on 2M/1G PS leaf (level 1/2)
  assign x64_leaf_c     = (!eff_level4_c && (level_q == 2'd0)) ||
                          (!eff_level4_c && (level_q == 2'd1) && pte_q[7]) ||
                          (!eff_level4_c && !x86_is_pae32_c && (level_q == 2'd2) && pte_q[7]);
  assign x64_reserved_c = (eff_level4_c && pte_q[7]) ||
                          (!eff_level4_c && (level_q == 2'd3) && pte_q[7]) ||
                          (!eff_level4_c && x86_is_pae32_c && (level_q == 2'd2) &&
                           (pte_q[7] || (pte_q[63:52] != 12'd0) ||
                            (pte_q[8:5] != 4'd0) || (pte_q[2:1] != 2'd0)));
  assign x64_r_c        = 1'b1;
  assign x64_w_c        = x64_rw_acc_q & pte_q[1];
  assign x64_u_c        = x64_us_acc_q & pte_q[2];
`ifdef MOSAIC_PTW_MUTANT_X86_WP_IGNORED
  // NEGATIVE CONTROL (W4 v3.1 x86 CR0.WP): ignores CR0.WP=1, always letting S-mode write RO pages.
  assign x64_wp_bypass_c = (priv_q == 2'b01);
`else
  assign x64_wp_bypass_c = (priv_q == 2'b01) && !cfg_x86_cr0_wp_c;
`endif
`ifdef MOSAIC_PTW_MUTANT_X64_IGNORE_NX
  // NEGATIVE CONTROL (W4 v3.0 x86-64): NX is ignored.
  assign x64_x_c        = 1'b1 | x64_nx_acc_q;
`else
  assign x64_x_c        = !(x64_nx_acc_q | pte_q[63]);
`endif
  assign x64_perms_c     = {x64_x_c, x64_w_c, x64_r_c, x64_u_c};
  assign x64_chk_perms_c = {x64_x_c, (x64_w_c || x64_wp_bypass_c), x64_r_c, x64_u_c};
  assign x64_attr_c      = {pte_q[8], pte_q[5], pte_q[6]};
`ifdef MOSAIC_PTW_MUTANT_PAT_IGNORED
  // NEGATIVE CONTROL (W4 v3.1 x86 PAT): ignores PAT bit (bit 7 on 4K leaf, bit 12 on 2M/1G leaf).
  assign x86_pat_bit_c  = 1'b0;
`else
  assign x86_pat_bit_c  = (!eff_level4_c && (level_q == 2'd0)) ? pte_q[7] : pte_q[12];
`endif
  assign x86_pat_idx_c  = {x86_pat_bit_c, pte_q[4], pte_q[3]};
  assign x64_pbmt_c     = eff_lut_en_c ? decode_attr_lut(cfg_mem_attr_lut_c, x86_pat_idx_c)
                                       : (pte_q[4] ? 2'b01 : 2'b00);
  assign x64_ad_fault_c = (pte_q[5] == 1'b0) |
                          ((perm_kind_q == KIND_STORE) & (pte_q[6] == 1'b0));

  // LoongArch64 variable-radix descriptor decode:
  //   - Leaf: (!eff_level4_c && level == 0) OR Huge bit H (pte[6] == 1)
  //   - Validity: leaf requires V(0) & P(7); non-leaf directory pointer requires PA != 0
  //   - Permissions: PLV[3:2] + RPLV(63), NR(61), NX(62), W(8), D(1)
  //   - MAT[5:4]: LUT when enabled, else 0=IO(SUC), 1=PMA(CC), 2=NC(WUC)
  assign la_leaf_c      = (!eff_level4_c && (level_q == 2'd0)) || pte_q[6];
  assign la_valid_c     = la_leaf_c ? (pte_q[0] && pte_q[7]) : (pte_ppn_q != 44'd0);
  assign la_r_c         = !pte_q[61];
  assign la_w_c         =  pte_q[8];
  assign la_x_c         = !pte_q[62];
  assign la_u_c         = (pte_q[3:2] == 2'd3);
  assign la_g_c         = (!eff_level4_c && (level_q == 2'd0)) ? pte_q[6] : pte_q[12];
  assign la_cur_plv_c   = (priv_q == 2'b00) ? 2'd3 : 2'd0;
  assign la_plv_ok_c    = pte_q[63] ? (la_cur_plv_c == pte_q[3:2])
                                    : (la_cur_plv_c <= pte_q[3:2]);
  always_comb begin
    case (perm_kind_q)
      KIND_STORE: la_op_ok_c = la_w_c;
      KIND_FETCH: la_op_ok_c = la_x_c;
      default:    la_op_ok_c = la_r_c | (mxr_q & la_x_c);
    endcase
  end
  assign la_perm_fail_c = !(la_plv_ok_c && la_op_ok_c);
  assign la_perms_c     = {la_x_c, la_w_c, la_r_c, la_u_c};
  assign la_attr_c      = {la_g_c, 1'b1, pte_q[1]};
  always_comb begin
    if (eff_lut_en_c) begin
      la_pbmt_c = decode_attr_lut(cfg_mem_attr_lut_c, {1'b0, pte_q[5:4]});
    end else begin
      case (pte_q[5:4])
        2'd0:    la_pbmt_c = 2'b10; // SUC -> IO
        2'd1:    la_pbmt_c = 2'b00; // CC  -> PMA
        2'd2:    la_pbmt_c = 2'b01; // WUC -> NC
        default: la_pbmt_c = 2'b00;
      endcase
    end
  end
  assign la_ad_fault_c  = (perm_kind_q == KIND_STORE) && !pte_q[1];

  always_comb begin
    case (ufmt_c)
      UFMT_ARMV8: begin
        leaf_c      = arm_leaf_c;
        pte_valid_c = pte_q[0];
        reserved_c  = arm_reserved_c;
        eff_perms_c = arm_perms_c;
        eff_attr_c  = arm_attr_c;
        eff_pbmt_c  = arm_pbmt_c;
      end
      UFMT_X64_PML4,
      UFMT_X64_PML5,
      UFMT_X86_PAE32: begin
        leaf_c      = x64_leaf_c;
        pte_valid_c = pte_q[0];
        reserved_c  = x64_reserved_c;
        eff_perms_c = x64_perms_c;
        eff_attr_c  = x64_attr_c;
        eff_pbmt_c  = x64_pbmt_c;
      end
      UFMT_LA64: begin
        leaf_c      = la_leaf_c;
        pte_valid_c = la_valid_c;
        reserved_c  = 1'b0;
        eff_perms_c = la_perms_c;
        eff_attr_c  = la_attr_c;
        eff_pbmt_c  = la_pbmt_c;
      end
      default: begin
        leaf_c      = rv_leaf_c;
        pte_valid_c = pte_q[0];
        reserved_c  = rv_reserved_c;
        eff_perms_c = {pte_q[3], pte_q[2], pte_q[1], pte_q[4]};
        eff_attr_c  = {pte_q[5], pte_q[6], pte_q[7]};
        eff_pbmt_c  = pbmt_c;
      end
    endcase
  end

  // Step 5: permission check.
  always_comb begin
    if (la_is_any_c) begin
      perm_fail_c = la_perm_fail_c;
    end else if (x86_is_any_c) begin
      perm_fail_c = !mosaic_pkg::leaf_perm_ok(x64_chk_perms_c,
                                              kind_q, perm_kind_q, priv_q, sum_q, mxr_q);
    end else begin
      perm_fail_c = !mosaic_pkg::leaf_perm_ok(eff_perms_c,
                                              kind_q, perm_kind_q, priv_q, sum_q, mxr_q);
    end
  end

  // Step 9: A/D check across all 4 families.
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
    case (ufmt_c)
      UFMT_ARMV8:     ad_fault_c = arm_ad_fault_c;
      UFMT_X64_PML4,
      UFMT_X64_PML5,
      UFMT_X86_PAE32: ad_fault_c = x64_ad_fault_c;
      UFMT_LA64:      ad_fault_c = la_ad_fault_c;
      default:        ad_fault_c = rv_ad_fault_c;
    endcase
  end

  // Request-time decisions in ST_IDLE before latching the request.
  logic [1:0]  req_guest_fmt_c;
  logic [2:0]  req_ufmt_c;
  logic        req_is_rv_c;
  logic        req_is_sv48_c;
  logic        req_is_sv57_c;
  logic        req_is_4level_c;
  logic        req_pg16k_c;
  logic        req_mode_ok_c;
  logic        req_cfg_bad_c;
  logic        canonical_req_c;
  logic [3:0]  page_cause_req_c;
  logic        req_init_level4_c;
  logic [1:0]  req_init_level_c;
  logic [43:0] req_root_ppn_c;
  logic [1:0]  req_va_width_c;
  logic [5:0]  req_arm_txsz_c;
  logic [6:0]  req_arm_ia_bits_c;
  logic [63:0] req_arm_upper_xor_c;
  logic        req_arm_range_ok_c;
  // LoongArch64 request-time PWCL/PWCH decode & validation
  logic [5:0]  req_la_b0_c, req_la_w0_c, req_la_b1_c, req_la_w1_c;
  logic [5:0]  req_la_b2_c, req_la_w2_c, req_la_b3_c, req_la_w3_c;
  logic [5:0]  req_la_b4_c, req_la_w4_c;
  logic [6:0]  req_la_top_bit_c;
  logic        req_la_cfg_ok_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] req_la_sbit_tmp_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0] req_la_upper_chk_c;
  logic        req_la_canon_ok_c;

  assign req_guest_fmt_c = xl_gstage_i ? FMT_RV : hptw_guest_fmt_i;
  assign req_ufmt_c      = decode_ufmt(xl_gstage_i, hptw_guest_fmt_i, hptw_fmt_ext_i);
  assign req_is_rv_c     = (req_ufmt_c == UFMT_RV);
  assign req_is_sv48_c   = (xl_satp_mode_i == SATP_MODE_SV48);
  assign req_is_sv57_c   = (xl_satp_mode_i == SATP_MODE_SV57);
  assign req_mode_ok_c   = (xl_satp_mode_i == SATP_MODE_SV39) ||
                           (xl_satp_mode_i == SATP_MODE_SV48) ||
                           (xl_satp_mode_i == SATP_MODE_SV57);
  assign req_is_4level_c = req_is_sv48_c ||
                           (req_ufmt_c == UFMT_ARMV8) ||
                           (req_ufmt_c == UFMT_X64_PML4);
  assign req_pg16k_c     = ENABLE_PG16K && pg16k_en_i && req_is_rv_c;

  // ARMv8 TTBR0/TTBR1 range & IA-width calculation (gated when arm_ttbr1_en_i==0)
  assign req_arm_txsz_c      = xl_va_i[63] ? arm_t1sz_i : arm_t0sz_i;
  assign req_arm_ia_bits_c   = 7'd64 - {1'b0, req_arm_txsz_c};
  assign req_arm_upper_xor_c = arm_ttbr1_en_i
                               ? ((xl_va_i ^ {64{xl_va_i[63]}}) >> req_arm_ia_bits_c)
                               : 64'd0;
  assign req_arm_range_ok_c  = (req_arm_txsz_c >= 6'd16) && (req_arm_txsz_c <= 6'd39) &&
                               (req_arm_upper_xor_c == 64'd0);

  // LoongArch64 PWCL / PWCH request-time validation & canonicality
  assign req_la_b0_c = {1'b0, la_pwcl_i[4:0]};
  assign req_la_w0_c = {1'b0, la_pwcl_i[9:5]};
  assign req_la_b1_c = {1'b0, la_pwcl_i[14:10]};
  assign req_la_w1_c = {1'b0, la_pwcl_i[19:15]};
  assign req_la_b2_c = {1'b0, la_pwcl_i[24:20]};
  assign req_la_w2_c = {1'b0, la_pwcl_i[29:25]};
  assign req_la_b3_c = la_pwch_i[5:0];
  assign req_la_w3_c = la_pwch_i[11:6];
  assign req_la_b4_c = la_pwch_i[17:12];
  assign req_la_w4_c = la_pwch_i[23:18];

  always_comb begin
    logic [6:0] la_prev_top_v;
    logic       la_mono_ok_v;
    la_mono_ok_v  = (req_la_w0_c != 6'd0) && (req_la_w0_c <= 6'd13) &&
                    (req_la_b0_c >= 6'd12) &&
                    (({1'b0, req_la_b0_c} + {1'b0, req_la_w0_c}) <= 7'd57);
    la_prev_top_v = {1'b0, req_la_b0_c} + {1'b0, req_la_w0_c};
    if (req_la_w1_c != 6'd0) begin
      la_mono_ok_v  = la_mono_ok_v && (req_la_w1_c <= 6'd13) &&
                      ({1'b0, req_la_b1_c} == la_prev_top_v) &&
                      (({1'b0, req_la_b1_c} + {1'b0, req_la_w1_c}) <= 7'd57);
      la_prev_top_v = {1'b0, req_la_b1_c} + {1'b0, req_la_w1_c};
    end
    if (req_la_w2_c != 6'd0) begin
      la_mono_ok_v  = la_mono_ok_v && (req_la_w2_c <= 6'd13) &&
                      ({1'b0, req_la_b2_c} == la_prev_top_v) &&
                      (({1'b0, req_la_b2_c} + {1'b0, req_la_w2_c}) <= 7'd57);
      la_prev_top_v = {1'b0, req_la_b2_c} + {1'b0, req_la_w2_c};
    end
    if (req_la_w3_c != 6'd0) begin
      la_mono_ok_v  = la_mono_ok_v && (req_la_w3_c <= 6'd13) &&
                      ({1'b0, req_la_b3_c} == la_prev_top_v) &&
                      (({1'b0, req_la_b3_c} + {1'b0, req_la_w3_c}) <= 7'd57);
      la_prev_top_v = {1'b0, req_la_b3_c} + {1'b0, req_la_w3_c};
    end
    if (req_la_w4_c != 6'd0) begin
      la_mono_ok_v  = la_mono_ok_v && (req_la_w4_c <= 6'd13) &&
                      ({1'b0, req_la_b4_c} == la_prev_top_v) &&
                      (({1'b0, req_la_b4_c} + {1'b0, req_la_w4_c}) <= 7'd57);
      la_prev_top_v = {1'b0, req_la_b4_c} + {1'b0, req_la_w4_c};
    end
    req_la_top_bit_c = la_prev_top_v;
    req_la_cfg_ok_c  = (la_pwcl_i[31:30] == 2'd0) &&
                       la_mono_ok_v &&
                       (req_la_top_bit_c >= 7'd21) && (req_la_top_bit_c <= 7'd57);

    req_la_sbit_tmp_c  = ((req_ufmt_c == UFMT_LA64) && (req_la_top_bit_c != 7'd0))
                         ? (xl_va_i >> (req_la_top_bit_c - 7'd1)) : 64'd0;
    req_la_upper_chk_c = (req_ufmt_c == UFMT_LA64)
                         ? ((xl_va_i ^ {64{req_la_sbit_tmp_c[0]}}) >> req_la_top_bit_c) : 64'd0;
    req_la_canon_ok_c  = req_la_cfg_ok_c && (req_la_upper_chk_c == 64'd0);
  end

  assign req_cfg_bad_c = (req_ufmt_c == UFMT_RESERVED) ||
                         ((req_ufmt_c == UFMT_ARMV8) && (arm_granule_i == 2'd3)) ||
                         ((req_ufmt_c == UFMT_LA64)  && !req_la_cfg_ok_c);

  // Request-time canonicality, starting level, root PPN, and VA width encoding.
  always_comb begin
    canonical_req_c   = 1'b0;
    req_init_level4_c = 1'b0;
    req_init_level_c  = 2'd2;
    req_root_ppn_c    = xl_satp_ppn_i;
    req_va_width_c    = VAW_39B;

    if (xl_gstage_i) begin
      // G-stage is always RISC-V Sv39x4 (41b) / Sv48x4 (50b) / Sv57x4 (59b)
`ifdef MOSAIC_PTW_MUTANT_G_CANONICAL_OFF
      canonical_req_c = 1'b1;
`else
      if (req_is_sv57_c)      canonical_req_c = (xl_va_i[63:59] == 5'd0);
      else if (req_is_sv48_c) canonical_req_c = (xl_va_i[63:50] == 14'd0);
      else                    canonical_req_c = (xl_va_i[63:41] == 23'd0);
`endif
      if (req_is_sv57_c) begin
        req_init_level4_c = !req_pg16k_c;
        req_init_level_c  = req_pg16k_c ? 2'd3 : 2'd0;
        req_va_width_c    = VAW_57B;
      end else if (req_is_sv48_c) begin
        req_init_level4_c = 1'b0;
        req_init_level_c  = 2'd3;
        req_va_width_c    = VAW_48B;
      end else begin
        req_init_level4_c = 1'b0;
        req_init_level_c  = 2'd2;
        req_va_width_c    = VAW_39B;
      end
`ifdef MOSAIC_PTW_MUTANT_G_ROOT_UNALIGNED
      req_root_ppn_c = xl_satp_ppn_i;
`else
      req_root_ppn_c = (req_pg16k_c && req_is_sv57_c)
                       ? {xl_satp_ppn_i[43:3], 3'b000}
                       : {xl_satp_ppn_i[43:2], 2'b00};
`endif
    end else begin
      case (req_ufmt_c)
        UFMT_RV: begin
          if (req_is_sv57_c) begin
`ifdef MOSAIC_PTW_MUTANT_SV57_NONCANON_OK
            canonical_req_c = 1'b1;
`else
            canonical_req_c = (xl_va_i[63:57] == {7{xl_va_i[56]}});
`endif
            req_init_level4_c = !req_pg16k_c;
            req_init_level_c  = req_pg16k_c ? 2'd3 : 2'd0;
            req_va_width_c    = VAW_57B;
          end else if (req_is_sv48_c) begin
            canonical_req_c   = (xl_va_i[63:48] == {16{xl_va_i[47]}});
            req_init_level4_c = 1'b0;
            req_init_level_c  = 2'd3;
            req_va_width_c    = VAW_48B;
          end else begin
            canonical_req_c   = (xl_va_i[63:39] == {25{xl_va_i[38]}});
            req_init_level4_c = 1'b0;
            req_init_level_c  = 2'd2;
            req_va_width_c    = VAW_39B;
          end
          req_root_ppn_c = req_pg16k_c ? {xl_satp_ppn_i[43:2], 2'b00} : xl_satp_ppn_i;
        end

        UFMT_X64_PML4: begin
          canonical_req_c   = (xl_va_i[63:48] == {16{xl_va_i[47]}});
          req_init_level4_c = 1'b0;
          req_init_level_c  = 2'd3;
          req_root_ppn_c    = xl_satp_ppn_i;
          req_va_width_c    = VAW_48B;
        end

        UFMT_X64_PML5: begin
`ifdef MOSAIC_PTW_MUTANT_SV57_NONCANON_OK
          canonical_req_c   = 1'b1;
`else
          canonical_req_c   = (xl_va_i[63:57] == {7{xl_va_i[56]}});
`endif
          req_init_level4_c = 1'b1;
          req_init_level_c  = 2'd0;
          req_root_ppn_c    = xl_satp_ppn_i;
          req_va_width_c    = VAW_57B;
        end

        UFMT_X86_PAE32: begin
`ifdef MOSAIC_PTW_MUTANT_PAE32_HIGHBITS_OK
          canonical_req_c   = 1'b1;
`else
          canonical_req_c   = (xl_va_i[63:32] == 32'd0);
`endif
          req_init_level4_c = 1'b0;
          req_init_level_c  = 2'd2;
          req_root_ppn_c    = xl_satp_ppn_i;
          req_va_width_c    = VAW_32B_U;
        end

        UFMT_ARMV8: begin
          if (arm_ttbr1_en_i) begin
            canonical_req_c = req_arm_range_ok_c;
`ifdef MOSAIC_PTW_MUTANT_ARM_TTBR1_MIX
            req_root_ppn_c  = xl_satp_ppn_i;
`else
            req_root_ppn_c  = xl_va_i[63] ? arm_ttbr1_ppn_i : xl_satp_ppn_i;
`endif
            req_va_width_c  = (req_arm_ia_bits_c <= 7'd39) ? VAW_39B : VAW_48B;
            if (arm_granule_i == 2'd2) begin
              // ARMv8 64K starting level by ia_bits
              if (req_arm_ia_bits_c > 7'd42)      req_init_level_c = 2'd2;
              else if (req_arm_ia_bits_c > 7'd29) req_init_level_c = 2'd1;
              else                                req_init_level_c = 2'd0;
            end else if (arm_granule_i == 2'd1) begin
              // ARMv8 16K starting level by ia_bits
              if (req_arm_ia_bits_c > 7'd47)      req_init_level_c = 2'd3;
              else if (req_arm_ia_bits_c > 7'd36) req_init_level_c = 2'd2;
              else if (req_arm_ia_bits_c > 7'd25) req_init_level_c = 2'd1;
              else                                req_init_level_c = 2'd0;
            end else begin
              // ARMv8 4K starting level by ia_bits
              if (req_arm_ia_bits_c > 7'd39)      req_init_level_c = 2'd3;
              else if (req_arm_ia_bits_c > 7'd30) req_init_level_c = 2'd2;
              else                                req_init_level_c = 2'd1;
            end
          end else begin
            canonical_req_c  = (xl_va_i[63:48] == {16{xl_va_i[47]}});
            req_root_ppn_c   = xl_satp_ppn_i;
            req_va_width_c   = VAW_48B;
            req_init_level_c = (arm_granule_i == 2'd2) ? 2'd2 : 2'd3;
          end
          req_init_level4_c = 1'b0;
        end

        UFMT_LA64: begin
          canonical_req_c = req_la_canon_ok_c;
          req_root_ppn_c  = xl_satp_ppn_i;
          if (req_la_w4_c != 6'd0) begin
            req_init_level4_c = 1'b1;
            req_init_level_c  = 2'd0;
          end else if (req_la_w3_c != 6'd0) begin
            req_init_level4_c = 1'b0;
            req_init_level_c  = 2'd3;
          end else if (req_la_w2_c != 6'd0) begin
            req_init_level4_c = 1'b0;
            req_init_level_c  = 2'd2;
          end else if (req_la_w1_c != 6'd0) begin
            req_init_level4_c = 1'b0;
            req_init_level_c  = 2'd1;
          end else begin
            req_init_level4_c = 1'b0;
            req_init_level_c  = 2'd0;
          end
          if (req_la_top_bit_c <= 7'd39)      req_va_width_c = VAW_39B;
          else if (req_la_top_bit_c <= 7'd48) req_va_width_c = VAW_48B;
          else                                req_va_width_c = VAW_57B;
        end

        default: begin
          canonical_req_c   = 1'b0;
          req_init_level4_c = 1'b0;
          req_init_level_c  = 2'd2;
          req_root_ppn_c    = xl_satp_ppn_i;
          req_va_width_c    = VAW_39B;
        end
      endcase
    end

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
  assign xl_pg_sz_o         = pg_sz_q;
  assign xl_pg_sz_clamped_o = pg_sz_clamped_q;
  assign xl_va_width_o      = va_width_q;

  // Reads are offered while `ST_READ` still needs its beat; under Svadu
  // (`adue_en_i=1`), `ST_AD_CMP` issues an atomic compare-read (`we=0`,
  // `wstrb=8'hFF`, `wdata=expected_pte`) and on exact match `ST_AD_UPD` issues
  // the lock-held atomic 8-byte PTE A/D (or ARMv8 AF/DBM or LA64 D) writeback.
  // For x86-64 PML4/PML5 (and PAE32 PDE), pending non-leaf A=0 entries are
  // atomically updated strictly after leaf validation passes (never PDPT in PAE32).
  logic        x64_nl_rem3_c;
  logic [2:0]  x64_nl_rem_c;
  logic [10:0] x64_nl_vpn_c;
  logic [43:0] x64_nl_ppn_c;
  logic [63:0] x64_nl_pte_c;
  logic [63:0] x64_nl_addr_c;
  logic        x64_nl_any_c;
  always_comb begin
    x64_nl_rem3_c = x64_nl_need3_q;
    if (x64_nl_need3_q) begin
      x64_nl_rem3_c = 1'b0;
      x64_nl_rem_c  = x64_nl_need_q;
      x64_nl_vpn_c  = {2'b0, va_q[56:48]};
      x64_nl_ppn_c  = root_ppn_q;
      x64_nl_pte_c  = x64_nl_pte3_q;
    end else if (x64_nl_need_q[2]) begin
      x64_nl_rem_c  = x64_nl_need_q & 3'b011;
      x64_nl_vpn_c  = {2'b0, va_q[47:39]};
      x64_nl_ppn_c  = x86_is_pml5_c ? x64_nl_ppn2_q : root_ppn_q;
      x64_nl_pte_c  = x64_nl_pte2_q;
    end else if (x64_nl_need_q[1]) begin
      x64_nl_rem_c  = x64_nl_need_q & 3'b101;
      x64_nl_vpn_c  = {2'b0, va_q[38:30]};
      x64_nl_ppn_c  = x64_nl_ppn1_q;
      x64_nl_pte_c  = x64_nl_pte1_q;
    end else begin
      x64_nl_rem_c  = x64_nl_need_q & 3'b110;
      x64_nl_vpn_c  = {2'b0, va_q[29:21]};
      x64_nl_ppn_c  = x64_nl_ppn0_q;
      x64_nl_pte_c  = x64_nl_pte0_q;
    end
  end
  assign x64_nl_addr_c = {8'd0, x64_nl_ppn_c, 12'd0} | {50'd0, x64_nl_vpn_c, 3'd0};
  assign x64_nl_any_c  = x86_is_any_c && adue_q && (x64_nl_need3_q || (|x64_nl_need_q));

  logic        x64_nl_upd_eff_c;
  logic        pte_is_ad_cmp_c;
  logic        pte_is_ad_wr_c;
  logic [63:0] pte_ad_leaf_wdata_c;
  logic [63:0] pte_ad_wdata_c;
  logic [63:0] pte_ad_cmp_exp_c;
  assign x64_nl_upd_eff_c = x86_is_any_c && adue_q && x64_nl_upd_q;
  assign pte_is_ad_cmp_c  = (state_q == ST_AD_CMP);
  assign pte_is_ad_wr_c   = (state_q == ST_AD_UPD);
  always_comb begin
    case (ufmt_c)
      UFMT_ARMV8: begin
        // ARMv8.1-TTHM: set AF (bit 10); on store clear AP[2] (bit 7) for DBM dirty state.
        pte_ad_leaf_wdata_c = (pte_q | 64'h0000_0000_0000_0400) &
                              ((perm_kind_q == KIND_STORE) ? ~64'h0000_0000_0000_0080
                                                           :  64'hFFFF_FFFF_FFFF_FFFF);
      end
      UFMT_X64_PML4,
      UFMT_X64_PML5,
      UFMT_X86_PAE32: begin
        // x86-64 / PAE32: set A (bit 5), and on store set D (bit 6).
        pte_ad_leaf_wdata_c = pte_q | 64'h0000_0000_0000_0020 |
                              ((perm_kind_q == KIND_STORE) ? 64'h0000_0000_0000_0040 : 64'd0);
      end
      UFMT_LA64: begin
        // LoongArch64: set D (bit 1) on store when W=1.
        pte_ad_leaf_wdata_c = pte_q | 64'h0000_0000_0000_0002;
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
      pg_sz_q          <= PGSZ_4K;
      pg_sz_clamped_q  <= 1'b0;
      va_width_q       <= VAW_39B;
      level_q          <= 2'd2;
      level4_q         <= 1'b0;
      init_level_q     <= 2'd2;
      init_level4_q    <= 1'b0;
      table_ppn_q      <= 44'd0;
      root_ppn_q       <= 44'd0;
      va_q             <= 64'd0;
      kind_q           <= KIND_LOAD;
      gstage_q         <= 1'b0;
      sv48_q           <= 1'b0;
      sv57_q           <= 1'b0;
      pg16k_q          <= 1'b0;
      adue_q           <= 1'b0;
      sse_en_q         <= 1'b0;
      xl_ss_op_q       <= 1'b0;
      svvptc_q         <= 1'b0;
      leaf_level_q     <= 2'd0;
      perm_kind_q      <= KIND_LOAD;
      pbmte_q          <= 1'b0;
      guest_fmt_q      <= FMT_RV;
      req_va_width_q   <= VAW_39B;
      arm_aptable_q    <= 2'b00;
      arm_uxntable_q   <= 1'b0;
      arm_pxntable_q   <= 1'b0;
      x64_rw_acc_q     <= 1'b1;
      x64_us_acc_q     <= 1'b1;
      x64_nx_acc_q     <= 1'b0;
      x64_nl_need3_q   <= 1'b0;
      x64_nl_need_q    <= 3'd0;
      x64_nl_upd_q     <= 1'b0;
      x64_nl_ppn2_q    <= 44'd0;
      x64_nl_ppn1_q    <= 44'd0;
      x64_nl_ppn0_q    <= 44'd0;
      x64_nl_pte3_q    <= 64'd0;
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
            va_q              <= xl_va_i;
            kind_q            <= xl_kind_i;
            gstage_q          <= xl_gstage_i;
            sv48_q            <= req_is_4level_c;
            sv57_q            <= req_is_sv57_c;
            pg16k_q           <= req_pg16k_c;
            adue_q            <= (!req_cfg_bad_c) ? adue_en_i : 1'b0;
            sse_en_q          <= req_is_rv_c ? sse_en_i  : 1'b0;
            xl_ss_op_q        <= xl_ss_op_i;
            svvptc_q          <= svvptc_en_i;
            leaf_level_q      <= 2'd0;
            perm_kind_q       <= (xl_perm_kind_i == 2'b11) ? xl_kind_i : xl_perm_kind_i;
            pbmte_q           <= xl_pbmte_i;
            guest_fmt_q       <= req_guest_fmt_c;
            req_va_width_q    <= req_va_width_c;
            arm_aptable_q     <= 2'b00;
            arm_uxntable_q    <= 1'b0;
            arm_pxntable_q    <= 1'b0;
            x64_rw_acc_q      <= 1'b1;
            x64_us_acc_q      <= 1'b1;
            x64_nx_acc_q      <= 1'b0;
            x64_nl_need3_q    <= 1'b0;
            x64_nl_need_q     <= 3'd0;
            x64_nl_upd_q      <= 1'b0;
            priv_q            <= xl_priv_i;
            sum_q             <= xl_sum_i;
            mxr_q             <= xl_mxr_i;
            tval_q            <= xl_va_i;
            perms_q           <= 4'd0;
            attr_q            <= 3'd0;
            pbmt_q            <= 2'd0;
            pg_sz_q           <= PGSZ_4K;
            pg_sz_clamped_q   <= 1'b0;
            va_width_q        <= VAW_39B;
            walk_ctr_q        <= walk_ctr_q + 32'd1;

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
            end else if (!req_mode_ok_c || req_cfg_bad_c) begin
              // Unsupported satp.MODE, reserved format, reserved granule, or
              // invalid PWCL/PWCH config: clean page fault with 0 PTE reads.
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
                // Step 1's canonicality / range test, before any physical access.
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
                level_q       <= req_init_level_c;
                level4_q      <= req_init_level4_c;
                init_level_q  <= req_init_level_c;
                init_level4_q <= req_init_level4_c;
                table_ppn_q   <= req_root_ppn_c;
                root_ppn_q    <= req_root_ppn_c;
                beat_sent_q   <= 1'b0;
                state_q       <= ST_READ;
              end
`else
              // NEGATIVE CONTROL: the canonicality test is dropped, so a
              // non-canonical address enters the walk and reaches the page
              // table. The case's non-canonical checks name it.
              level_q       <= req_init_level_c;
              level4_q      <= req_init_level4_c;
              init_level_q  <= req_init_level_c;
              init_level4_q <= req_init_level4_c;
              table_ppn_q   <= req_root_ppn_c;
              root_ppn_q    <= req_root_ppn_c;
              beat_sent_q   <= 1'b0;
              state_q       <= ST_READ;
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
          end else if (!pte_valid_c | reserved_c) begin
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
            if (x86_is_any_c && adue_q && ad_fault_c && perm_fail_c) begin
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
          end else if (!eff_level4_c && (level_q == 2'd0)) begin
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
            // Descend to next table level in the single unified FSM.
            if (la_is_any_c) begin
              level4_q <= 1'b0;
              level_q  <= la_next_level_c;
            end else if (eff_level4_c) begin
              level4_q <= 1'b0;
              level_q  <= 2'd3;
            end else begin
              level_q  <= level_q - 2'd1;
            end
            if (arm_is_any_c && (cfg_arm_granule_c == 2'd2)) begin
              table_ppn_q <= {pte_ppn_q[43:4], 4'b0000};
            end else if (arm_is_any_c && (cfg_arm_granule_c == 2'd1)) begin
              table_ppn_q <= {pte_ppn_q[43:2], 2'b00};
            end else begin
              table_ppn_q <= pte_ppn_q;
            end
            if (arm_is_any_c) begin
              arm_aptable_q  <= arm_aptable_q  | pte_q[62:61];
              arm_uxntable_q <= arm_uxntable_q | pte_q[60];
              arm_pxntable_q <= arm_pxntable_q | pte_q[59];
            end else if (x86_is_any_c && !(x86_is_pae32_c && !eff_level4_c && (level_q == 2'd2))) begin
              // PAE32 PDPT (level 2) has no R/W, U/S, NX, or A bits; all other
              // x86 non-leaf levels (PML5E/PML4E/64b-PDPTE/PDE) accumulate and track A.
              x64_rw_acc_q <= x64_rw_acc_q & pte_q[1];
              x64_us_acc_q <= x64_us_acc_q & pte_q[2];
              x64_nx_acc_q <= x64_nx_acc_q | pte_q[63];
              if (adue_q && !pte_q[5]) begin
                if (eff_level4_c) begin
                  x64_nl_need3_q <= 1'b1;
                  x64_nl_pte3_q  <= pte_q;
                end else begin
                  case (level_q)
                    2'd3: begin
                      x64_nl_need_q[2] <= 1'b1;
                      x64_nl_ppn2_q    <= table_ppn_q;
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
            end
            state_q     <= ST_READ;
          end
        end

        // ------------------------------------------------------------------
        // Step 7a (Svadu): atomic compare-read (CAS Phase 1) on the target PTE.
        ST_AD_CMP: begin
          if (beat_sent_q && pte_rsp_valid_i) begin
            beat_sent_q <= 1'b0;
            if (cancel_pending_q || xl_cancel_i) begin
              cancel_pending_q <= 1'b0;
              x64_nl_need3_q   <= 1'b0;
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
              x64_nl_need3_q     <= 1'b0;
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
              level_q        <= init_level_q;
              level4_q       <= init_level4_q;
              table_ppn_q    <= root_ppn_q;
              arm_aptable_q  <= 2'b00;
              arm_uxntable_q <= 1'b0;
              arm_pxntable_q <= 1'b0;
              x64_rw_acc_q   <= 1'b1;
              x64_us_acc_q   <= 1'b1;
              x64_nx_acc_q   <= 1'b0;
              x64_nl_need3_q <= 1'b0;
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
              x64_nl_need3_q   <= 1'b0;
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
              x64_nl_need3_q     <= 1'b0;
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
              level_q        <= init_level_q;
              level4_q       <= init_level4_q;
              table_ppn_q    <= root_ppn_q;
              arm_aptable_q  <= 2'b00;
              arm_uxntable_q <= 1'b0;
              arm_pxntable_q <= 1'b0;
              x64_rw_acc_q   <= 1'b1;
              x64_us_acc_q   <= 1'b1;
              x64_nx_acc_q   <= 1'b0;
              x64_nl_need3_q <= 1'b0;
              x64_nl_need_q  <= 3'd0;
              x64_nl_upd_q   <= 1'b0;
              state_q        <= ST_READ;
            end else if (x64_nl_upd_eff_c) begin
              x64_nl_need3_q <= x64_nl_rem3_c;
              x64_nl_need_q  <= x64_nl_rem_c;
              if (x64_nl_rem3_c || (x64_nl_rem_c != 3'd0)) begin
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
            bare_q          <= 1'b0;
            pg_sz_q         <= eff_pg_sz_c;
            pg_sz_clamped_q <= eff_pg_sz_clamped_c;
            va_width_q      <= req_va_width_q;
            leaf_level_q <= napot_c ? 2'd0 : (eff_level4_c ? 2'd3 : level_q);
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
