// ============================================================================
// mosaic_ptw2 -- the two-stage (VS-stage -> G-stage) translation engine.
//
// This is the hypervisor extension's translation: whenever the virtualization
// mode V is 1, a virtual address is converted by VS-stage translation
// (vsatp) into a *guest physical address* and that guest physical address is
// converted by G-stage translation (hgatp) into a supervisor physical address
// (hypervisor.tex sec:two-stage-translation). Either stage may be disabled by
// zeroing its register (Bare), so there are four combinations, and all four are
// handled here:
//
//   vsatp Bare, hgatp Bare   VA is the supervisor physical address (identity)
//   vsatp Bare, hgatp paged  G-stage walks the VA as a guest physical address
//   vsatp paged, hgatp Bare  VS-stage walks the VA, the GPA is the address
//   vsatp paged, hgatp paged VS-stage walks the VA, then G-stage walks the GPA
//
// ------------------------------------------------- implicit VS-stage accesses
//
// The hard part is that a VS-stage walk reads VS-level page-table entries at
// *guest physical* addresses, and "when V=1, memory accesses that would
// normally bypass address translation are subject to G-stage address
// translation alone. This includes memory accesses made in support of VS-stage
// address translation, such as reads and writes of VS-level page tables"
// (hypervisor.tex L2479-L2482). So when hgatp is not Bare, every PTE read the
// VS walker issues is itself G-stage translated before the physical read. That
// is why this module owns the physical PTE port and intercepts the VS walker's
// port: `u_vs` asks for a guest physical address, this controller runs `u_g`
// on it to get a supervisor physical address, performs the physical read, and
// returns the entry to `u_vs`.
//
// For those implicit accesses the permission check is a *load* and no D bit is
// required, but "any exception is always reported for the original access type
// (instruction, load, or store/AMO)" (hypervisor.tex L2688-L2696). The two
// walkers model that distinction with `xl_perm_kind_i`: `u_g` is told the
// outer access type for its cause and `load` for its permission and A/D checks.
//
// ------------------------------------------------------------------- faults
//
// VS-stage faults retain ordinary page-fault causes 12/13/15. Only a G-stage
// translation failure is a guest-page fault (20/21/23), including G translation
// of an implicit VS PTE access. Physical access faults retain the original
// access type. On a guest-page fault `htval` carries the faulting GPA
// address shifted right by 2 bits (hypervisor.tex L1032-L1057):
//
//   * a G-stage fault reports the GPA that walk was given -- the final GPA for
//     the data access, or the VS PTE's GPA for an implicit access;
//   * a VS-stage fault reports ordinary page-fault metadata, with htval zero.
//
// Explicit accesses may report htinst zero. A G-stage fault on an implicit
// RV64 VS PTE read with nonzero htval instead carries pseudoinstruction 0x3000.
//
// --------------------------------------------------------- transparency at V=0
//
// When V=0 this module is a wire in front of `u_vs`: the request, result and
// physical PTE port pass through combinationally, so a machine that never
// enters V=1 is bit-identical to one without this module.
// ============================================================================

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*xl_pg_sz_o*"
lint_off -rule PINMISSING -file "*" -match "*xl_g_pg_sz_o*"
lint_off -rule PINMISSING -file "*" -match "*xl_pg_sz_clamped_o*"
lint_off -rule PINMISSING -file "*" -match "*xl_va_width_o*"
`verilog
`endif

module mosaic_ptw2 #(
    parameter bit ENABLE_PG16K = 1'b1
) (
    input  logic        clk,
    input  logic        rst,

    // ------------------------------------------------------- translation request
    input  logic        xl_req_valid_i,
    output logic        xl_req_ready_o,
    input  logic [63:0] xl_va_i,
    input  logic [1:0]  xl_kind_i,
    input  logic [1:0]  xl_priv_i,
    input  logic [3:0]  xl_satp_mode_i,
    input  logic [43:0] xl_satp_ppn_i,
    // The virtualization mode and the VS/G-stage roots. `xl_v_i` is ignored
    // when `xl_priv_i` is M (M-mode is never virtualized).
    input  logic        xl_v_i,
    input  logic [3:0]  xl_vsatp_mode_i,
    input  logic [43:0] xl_vsatp_ppn_i,
    input  logic [3:0]  xl_hgatp_mode_i,
    input  logic [43:0] xl_hgatp_ppn_i,
    // HS-level SUM/MXR (V=0 and the HS-level MXR override) and the VS-level
    // SUM/MXR. The VS-stage permission check uses vsstatus's SUM and
    // `vsstatus.MXR | mstatus.MXR` -- "setting MXR at HS-level ... overrides
    // both VS-stage and G-stage execute-only permissions" (hypervisor.tex
    // L2476-L2481); G-stage uses only the HS-level MXR.
    input  logic        xl_sum_i,
    input  logic        xl_mxr_i,
    input  logic        xl_vs_sum_i,
    input  logic        xl_vs_mxr_i,
    input  logic        xl_pbmte_i,
    input  logic        xl_vs_pbmte_i,
    input  logic        xl_cancel_i,
    // The permission kind when it differs from the fault-cause kind. HLVX is a
    // *load* (its faults are load faults and its guest fault reports cause 21)
    // whose translation requires *execute* permission in both stages
    // (hypervisor.tex L1885-L1890), so the core drives kind=LOAD and
    // perm_kind=FETCH. 2'b11 means "the same as xl_kind_i", which keeps every
    // existing instantiation bit-identical.
    input  logic [1:0]  xl_perm_kind_i   = 2'b11,
    input  logic        pg16k_en_i       = 1'b0,
    // Independent per-stage 16 KiB granule controls (when `pg16k_split_en_i=0`,
    // all stages default to `pg16k_en_i` for 100% backward compatibility).
    input  logic        pg16k_split_en_i = 1'b0,
    input  logic        hs_pg16k_en_i    = 1'b0,
    input  logic        vs_pg16k_en_i    = 1'b0,
    input  logic        g_pg16k_en_i     = 1'b0,
    // Svadu (hardware A/D update) and Svvptc (no negative PTE caching).
    input  logic        adue_en_i        = 1'b0,
    input  logic        vs_adue_en_i     = 1'b0,
    input  logic        svvptc_en_i      = 1'b0,
    // Zicfiss: shadow-stack PTE (R=0, W=1, X=0) enable for S/VS stages.
    input  logic        sse_en_i         = 1'b0,
    input  logic        vs_sse_en_i      = 1'b0,
    input  logic        xl_ss_op_i       = 1'b0,
    // W4 v3.0/v3.1 Descriptor-Driven Multi-Radix guest PTW selector (VS/HS; G-stage stays RV).
    input  logic [1:0]  hptw_guest_fmt_i  = 2'b00,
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

    // -------------------------------------------------------- translation result
    output logic        xl_rsp_valid_o,
    input  logic        xl_rsp_ready_i,
    output logic [63:0] xl_pa_o,
    output logic        xl_fault_o,
    // 1/5/7 access fault, 12/13/15 page fault, 20/21/23 guest-page fault. The
    // low four bits are the legacy encoding; 20/21/23 need the fifth bit.
    output logic [4:0]  xl_cause_o,
    output logic [63:0] xl_tval_o,      // the original virtual address
    output logic [3:0]  xl_perms_o,
    output logic [2:0]  xl_attr_o,
    output logic [1:0]  xl_pbmt_o,
    output logic        xl_bare_o,
    output logic [2:0]  xl_pg_sz_o,
    output logic [2:0]  xl_g_pg_sz_o,
    output logic        xl_pg_sz_clamped_o,
    output logic [1:0]  xl_va_width_o,
    output logic [1:0]  xl_level_o,
    // Exact combined two-stage metadata exported to `mosaic_tlb` for V=1 caching.
    output logic        xl_eff_pg16k_o,
    output logic [1:0]  xl_eff_level_o,
    output logic [1:0]  xl_g_level_o,
    output logic [63:0] xl_gpa_o,
    output logic [3:0]  xl_vs_perms_o,
    output logic [2:0]  xl_vs_attr_o,
    output logic [1:0]  xl_vs_pbmt_o,
    output logic [3:0]  xl_g_perms_o,
    output logic [2:0]  xl_g_attr_o,
    output logic [1:0]  xl_g_pbmt_o,
    // The fault is a guest-page fault (cause 20/21/23), and the faulting GPA.
    output logic        xl_guest_o,
    output logic [63:0] xl_htval_o,
    // The transformed instruction for htinst/mtinst. Zero except for the one
    // case the ISA requires a nonzero value: a guest-page fault on an *implicit*
    // VS-stage memory access with a nonzero htval must write the
    // pseudoinstruction 0x3000 (64-bit read for VS-stage translation;
    // hypervisor.tex Table "Special pseudoinstruction values").
    output logic [63:0] xl_htinst_o,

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
    output logic [31:0] o_walk_ctr,        // requests accepted
    output logic [31:0] o_guest_fault_ctr,  // guest-page faults raised
    // The two walkers' counters, summed. At V=0 the G-stage walker never runs,
    // so these are the single-stage walker's own counts and an existing caller
    // sees exactly what it saw before this module existed.
    output logic [31:0] o_leaf_ctr,
    output logic [31:0] o_fault_ctr,
    output logic [31:0] o_ad_fault_ctr,
    output logic [31:0] o_cancel_ctr
`ifdef MOSAIC_FORMAL_OBS
    ,
    output logic        f_v_eff_o,
    output logic        f_vs_paged_o,
    output logic        f_g_paged_o,
    output logic        f_vs_pg16k_o,
    output logic        f_g_pg16k_o,
    output logic [1:0]  f_vs_level_o
`endif
);

  localparam logic [1:0] KIND_LOAD  = 2'd0;
  localparam logic [1:0] KIND_STORE = 2'd1;
  localparam logic [1:0] KIND_FETCH = 2'd2;
  localparam logic [1:0] PRIV_M     = 2'b11;

  localparam logic [3:0] MODE_BARE = 4'd0;

  // ------------------------------------------------------- mutant switches
  //   MOSAIC_PTW2_MUTANT_NO_IMPLICIT_G    the VS-level PTE reads are not
  //                                       G-stage translated (the implicit
  //                                       access is served from its raw GPA)
  //   MOSAIC_PTW2_MUTANT_NO_G_DATA        the data access's G-stage walk is
  //                                       skipped (the GPA is returned as the
  //                                       host physical address)
  //   MOSAIC_PTW2_MUTANT_GUEST_CAUSE_OFF  a two-stage page fault keeps the
  //                                       page-fault class and is not reported
  //                                       as a guest-page fault
  //   MOSAIC_PTW2_MUTANT_HTVAL_ZERO       htval is never written with the
  //                                       faulting guest physical address
`ifdef MOSAIC_PTW2_MUTANT_NO_IMPLICIT_G
  localparam logic IMPLICIT_G_ON = 1'b0;
`else
  localparam logic IMPLICIT_G_ON = 1'b1;
`endif
`ifdef MOSAIC_PTW2_MUTANT_NO_G_DATA
  localparam logic G_DATA_ON = 1'b0;
`else
  localparam logic G_DATA_ON = 1'b1;
`endif
`ifdef MOSAIC_PTW2_MUTANT_GUEST_CAUSE_OFF
  localparam logic GUEST_ON = 1'b0;
`else
  localparam logic GUEST_ON = 1'b1;
`endif
`ifdef MOSAIC_PTW2_MUTANT_HTVAL_ZERO
  localparam logic HTPRESENT_ON = 1'b0;
`else
  localparam logic HTPRESENT_ON = 1'b1;
`endif

  // The architectural cause class of the access (used when a walk's 4-bit
  // page/access class has to become an architectural cause).
  function automatic logic [4:0] page_cause(input logic [1:0] k);
    case (k)
      KIND_STORE: page_cause = 5'd15;
      KIND_FETCH: page_cause = 5'd12;
      default:    page_cause = 5'd13;
    endcase
  endfunction
  function automatic logic [4:0] access_cause(input logic [1:0] k);
    case (k)
      KIND_STORE: access_cause = 5'd7;
      KIND_FETCH: access_cause = 5'd1;
      default:    access_cause = 5'd5;
    endcase
  endfunction
  function automatic logic [4:0] guest_cause(input logic [1:0] k);
    case (k)
      KIND_STORE: guest_cause = 5'd23;
      KIND_FETCH: guest_cause = 5'd20;
      default:    guest_cause = 5'd21;
    endcase
  endfunction
  // A guest physical address shifted right by 2 for htval; zero when the walk
  // was given an address outside the 41b Sv39x4 / 50b Sv48x4 / 59b Sv57x4 GPA space.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [63:0] htval_of(input logic [63:0] gpa, input logic [3:0] hg_mode);
    logic in_range;
    if (hg_mode == 4'd10)      in_range = (gpa[63:59] == 5'd0);
    else if (hg_mode == 4'd9)  in_range = (gpa[63:50] == 14'd0);
    else                       in_range = (gpa[63:41] == 23'd0);
    htval_of = in_range ? {2'b0, gpa[63:2]} : 64'd0;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // The cause and htval a two-stage page fault is reported with. The switches
  // above let the control script remove each in turn.
  function automatic logic [4:0] gcause(input logic [1:0] k);
    gcause = GUEST_ON ? guest_cause(k) : page_cause(k);
  endfunction
  function automatic logic [63:0] htval_g(input logic [63:0] gpa, input logic [3:0] hg_mode);
    htval_g = HTPRESENT_ON ? htval_of(gpa, hg_mode) : 64'd0;
  endfunction

  // Canonical pg_sz_enc[2:0] -> exact page size bit-width (note: 512M=29b < 1G=30b!)
  function automatic logic [5:0] pg_sz_bits(input logic [2:0] enc);
    case (enc)
      3'd0:    pg_sz_bits = 6'd12; // 4K
      3'd1:    pg_sz_bits = 6'd14; // 16K
      3'd2:    pg_sz_bits = 6'd16; // 64K
      3'd3:    pg_sz_bits = 6'd21; // 2M
      3'd4:    pg_sz_bits = 6'd25; // 32M
      3'd5:    pg_sz_bits = 6'd30; // 1G
      3'd6:    pg_sz_bits = 6'd29; // 512M
      default: pg_sz_bits = 6'd39; // 512G
    endcase
  endfunction

  function automatic logic [2:0] min_pg_sz(input logic [2:0] a, input logic [2:0] b);
    min_pg_sz = (pg_sz_bits(a) <= pg_sz_bits(b)) ? a : b;
  endfunction

  // Strongest Svpbmt restriction wins for non-RV guest two-stage composition: IO(2) > NC(1) > PMA(0).
  function automatic logic [1:0] max_pbmt(input logic [1:0] a, input logic [1:0] b);
    logic [1:0] sa, sb;
    sa = (a == 2'b11) ? 2'b00 : a;
    sb = (b == 2'b11) ? 2'b00 : b;
    max_pbmt = (sa >= sb) ? sa : sb;
  endfunction

  function automatic logic [5:0] stage_span_bits(input logic pg16k, input logic [1:0] lvl);
    if (pg16k) begin
      case (lvl)
        2'd3:    stage_span_bits = 6'd47;
        2'd2:    stage_span_bits = 6'd36;
        2'd1:    stage_span_bits = 6'd25;
        default: stage_span_bits = 6'd14;
      endcase
    end else begin
      case (lvl)
        2'd3:    stage_span_bits = 6'd39;
        2'd2:    stage_span_bits = 6'd30;
        2'd1:    stage_span_bits = 6'd21;
        default: stage_span_bits = 6'd12;
      endcase
    end
  endfunction

  typedef enum logic [3:0] {
    S_IDLE    = 4'd0,
    S_VS_REQ  = 4'd1,   // presenting the VS-stage request to u_vs
    S_VS_WAIT = 4'd2,   // u_vs walking; intercepting its PTE reads/writes
    S_VPTE_G  = 4'd3,   // G-stage walk of a VS-level PTE's guest physical address
    S_VPTE_GW = 4'd4,
    S_VPTE_RD = 4'd5,   // physical read/write of the VS-level PTE at its host PA
    S_G_DATA  = 4'd6,   // G-stage walk of the data access's guest physical address
    S_G_DATAW = 4'd7,
    S_DONE    = 4'd8,
    S_CANCEL_DRAIN = 4'd9
  } state_e;

  state_e state_q;

  // ------------------------------------------------------------ request latch
  logic [63:0] va_q;
  logic [1:0]  kind_q;
  logic [1:0]  perm_kind_q;  // the permission kind (HLVX: FETCH while kind stays LOAD)
  logic [1:0]  priv_q;
  logic [3:0]  vs_mode_q, hg_mode_q;
  logic [43:0] vs_ppn_q, hg_ppn_q;
  logic        vs_sum_q, vs_mxr_q, hs_mxr_q;
  logic        pbmte_q, vs_pbmte_q;
  logic        vs_pg16k_q, g_pg16k_q;
  logic        adue_q, vs_adue_q, svvptc_q;
  logic        vs_sse_en_q, xl_ss_op_q;
  logic [1:0]  vs_guest_fmt_q;
  logic        vs_paged_q;
  logic        g_active_q;
  logic [1:0]  vs_level_q;
  logic [2:0]  vs_pg_sz_q;
  logic        vs_pg_sz_clamped_q;
  logic [1:0]  vs_va_width_q;
  logic [3:0]  vs_perms_q;
  logic [2:0]  vs_attr_q;
  logic [1:0]  vs_pbmt_q;
  logic [63:0] gpa_q;        // the data access's guest physical address
  logic [63:0] vpte_gpa_q;   // an implicit VS-stage PTE's guest physical address
  logic [63:0] vpte_pa_q;    // ... and its host physical address
  logic        vpte_we_q;
  logic [63:0] vpte_wdata_q;
  logic [7:0]  vpte_wstrb_q;
  logic        vpte_sent_q;
  logic        vpte_req_offered_q;
  logic        cancel_vs_direct_q;
  logic        cancel_vpte_rd_q;

  // ----------------------------------------------------------- result registers
  logic        rsp_valid_q, rsp_fault_q, rsp_bare_q, rsp_guest_q;
  logic [63:0] rsp_pa_q, rsp_tval_q, rsp_htval_q, rsp_htinst_q;
  logic [4:0]  rsp_cause_q;
  logic [3:0]  rsp_perms_q;
  logic [2:0]  rsp_attr_q;
  logic [1:0]  rsp_pbmt_q;
  logic [2:0]  rsp_pg_sz_q;
  logic [2:0]  rsp_g_pg_sz_q;
  logic        rsp_pg_sz_clamped_q;
  logic [1:0]  rsp_va_width_q;
  logic [1:0]  rsp_level_q;
  logic        rsp_eff_pg16k_q;
  logic [1:0]  rsp_eff_level_q;
  logic [1:0]  rsp_g_level_q;
  logic [63:0] rsp_gpa_q;
  logic [3:0]  rsp_vs_perms_q, rsp_g_perms_q;
  logic [2:0]  rsp_vs_attr_q,  rsp_g_attr_q;
  logic [1:0]  rsp_vs_pbmt_q,  rsp_g_pbmt_q;

  logic [31:0] guest_fault_ctr_q;

  // ------------------------------------------------------------- u_vs signals
  logic        vs_req_valid, vs_req_ready;
  logic [63:0] vs_va;
  logic [1:0]  vs_kind, vs_perm_kind, vs_priv;
  logic [3:0]  vs_mode;
  logic [43:0] vs_ppn;
  logic        vs_sum, vs_mxr, vs_cancel;
  logic        vs_rsp_valid, vs_rsp_ready, vs_fault, vs_bare;
  logic [63:0] vs_pa, vs_tval;
  logic [3:0]  vs_cause, vs_perms;
  logic [2:0]  vs_attr;
  logic [1:0]  vs_pbmt;
  logic [2:0]  vs_pg_sz;
  logic        vs_pg_sz_clamped;
  logic [1:0]  vs_va_width;
  logic        vs_pte_req_valid, vs_pte_req_ready, vs_pte_req_we;
  logic [63:0] vs_pte_req_addr, vs_pte_req_wdata;
  logic [7:0]  vs_pte_req_wstrb;
  logic        vs_pte_rsp_valid, vs_pte_rsp_fault, vs_pte_rsp_cas_abort;
  logic [63:0] vs_pte_rsp_rdata;
  logic        vs_busy;
  logic [31:0] vs_walk_ctr, vs_leaf_ctr, vs_fault_ctr, vs_ad_fault_ctr, vs_cancel_ctr;

  // -------------------------------------------------------------- u_g signals
  logic        g_req_valid, g_req_ready;
  logic [63:0] g_va;
  logic [1:0]  g_kind, g_priv, g_perm_kind;
  logic [3:0]  g_mode;
  logic [43:0] g_ppn;
  logic        g_sum, g_mxr, g_cancel, g_gstage;
  logic        g_rsp_valid, g_rsp_ready, g_fault;
  logic [63:0] g_pa;
  logic [3:0]  g_cause, g_perms;
  logic [2:0]  g_attr;
  logic [1:0]  g_pbmt;
  logic [2:0]  g_pg_sz;
  logic        g_pg_sz_clamped;
  logic [1:0]  g_va_width;
  logic        g_pte_req_valid, g_pte_req_ready, g_pte_req_we;
  logic [63:0] g_pte_req_addr, g_pte_req_wdata;
  logic [7:0]  g_pte_req_wstrb;
  logic        g_pte_rsp_valid, g_pte_rsp_fault;
  logic [63:0] g_pte_rsp_rdata;
  logic        g_busy;
  logic [31:0] g_walk_ctr, g_leaf_ctr, g_fault_ctr, g_ad_fault_ctr, g_cancel_ctr;

  // ------------------------------------------------- combinational controller
  logic        v;
  logic        hs_pg16k_eff_c, vs_pg16k_eff_c, g_pg16k_eff_c;
  logic        g_next_c;
  // Whether a VS-level PTE read/write is G-stage translated. The mutant drops the
  // intercept in all three places it appears (the port mux, the ready and the
  // response): a half-disabled intercept would deadlock rather than mis-translate.
  logic        implicit_g_c;
  logic        c_cancel, c_vs_cancel;
  logic        c_vs_req_valid;
  logic        c_pte_req_valid;
  logic        c_pte_we;
  logic [63:0] c_pte_addr;
  logic [63:0] c_pte_wdata;
  logic [7:0]  c_pte_wstrb;
  logic        c_vs_pte_ready;
  logic        c_vs_pte_rsp_valid;
  logic [63:0] c_vs_pte_rsp_rdata;
  logic        c_vs_pte_rsp_fault;
  logic        g_stage_sel;

  assign v              = xl_v_i;
  assign hs_pg16k_eff_c = ENABLE_PG16K && (hptw_guest_fmt_i == 2'b00) && (hptw_fmt_ext_i == 3'd0) &&
                          (pg16k_split_en_i ? hs_pg16k_en_i : pg16k_en_i);
  assign vs_pg16k_eff_c = ENABLE_PG16K && (hptw_guest_fmt_i == 2'b00) && (hptw_fmt_ext_i == 3'd0) &&
                          (pg16k_split_en_i ? vs_pg16k_en_i : pg16k_en_i);
  assign g_pg16k_eff_c  = ENABLE_PG16K && (pg16k_split_en_i ? g_pg16k_en_i  : pg16k_en_i);

  // Whether the G stage is actually used. MOSAIC_PTW2_MUTANT_NO_G_DATA makes
  // this false even when hgatp is paged, which drops both the implicit and the
  // data G-stage walk -- the "a machine that accepts hgatp writes and ignores
  // them" defect the negative control names.
  assign g_next_c = (xl_hgatp_mode_i != MODE_BARE) && G_DATA_ON;
  assign implicit_g_c = g_active_q && IMPLICIT_G_ON;

  // ---------------------------------------------------------------- u_vs drive
  // Cancellation must win before an inner walker accepts a new request:
  // otherwise the controller abandons S_VS_REQ while u_vs owns a PTE beat
  // that only S_VS_WAIT can service, stranding the next guest translation.
  assign c_vs_req_valid = (state_q == S_VS_REQ) && !c_cancel;
  assign vs_req_valid   = v ? c_vs_req_valid : (xl_req_valid_i && !xl_cancel_i);
  assign vs_va          = v ? va_q           : xl_va_i;
  assign vs_kind        = v ? kind_q         : xl_kind_i;
  assign vs_perm_kind   = v ? perm_kind_q    : xl_perm_kind_i;
  assign vs_priv        = v ? priv_q         : xl_priv_i;
  assign vs_mode        = v ? vs_mode_q      : xl_satp_mode_i;
  assign vs_ppn         = v ? vs_ppn_q       : xl_satp_ppn_i;
  assign vs_sum         = v ? vs_sum_q       : xl_sum_i;
  assign vs_mxr         = v ? (vs_mxr_q | hs_mxr_q) : xl_mxr_i;
  assign vs_cancel      = v ? c_vs_cancel    : xl_cancel_i;
  assign vs_rsp_ready   = v ? 1'b1           : xl_rsp_ready_i;

  // ------------------------------------------------------------- u_vs PTE port
  // When V=0 (or V=1 with hgatp Bare) the VS walker owns the physical port;
  // when V=1 with hgatp paged, this controller owns it and answers u_vs.
  assign c_vs_pte_ready =
      ((state_q == S_VS_WAIT) &&
       (implicit_g_c ? vs_pte_req_valid : pte_req_ready_i)) ||
      ((state_q == S_CANCEL_DRAIN) &&
       (cancel_vs_direct_q ? pte_req_ready_i : 1'b1));
  logic vpte_g_abort_c;
  assign vpte_g_abort_c = (state_q == S_VPTE_GW) && g_rsp_valid && g_fault;
  assign c_vs_pte_rsp_valid =
      (pte_rsp_valid_i &&
       (((state_q == S_VPTE_RD) && vpte_sent_q) ||
        ((state_q == S_VS_WAIT) && !implicit_g_c) ||
        ((state_q == S_CANCEL_DRAIN) && cancel_vs_direct_q))) ||
      ((state_q == S_CANCEL_DRAIN) && !cancel_vs_direct_q) ||
      vpte_g_abort_c;
  assign c_vs_pte_rsp_rdata = pte_rsp_rdata_i;
  assign c_vs_pte_rsp_fault = pte_rsp_fault_i;

  assign vs_pte_req_ready     = v ? c_vs_pte_ready      : pte_req_ready_i;
  assign vs_pte_rsp_valid     = v ? c_vs_pte_rsp_valid  : pte_rsp_valid_i;
  assign vs_pte_rsp_rdata     = v ? c_vs_pte_rsp_rdata  : pte_rsp_rdata_i;
  assign vs_pte_rsp_fault     = v ? c_vs_pte_rsp_fault  : pte_rsp_fault_i;
  assign vs_pte_rsp_cas_abort = v
                              ? (pte_rsp_cas_abort_i &&
                                 (((state_q == S_VPTE_RD) && vpte_sent_q) ||
                                  ((state_q == S_VS_WAIT) && !implicit_g_c)))
                              : pte_rsp_cas_abort_i;

  // -------------------------------------------------------------- u_g drive
  // Any implicit VS-stage Svadu CAS beat (`vpte_we_q` or compare-read with
  // `vpte_wstrb_q == 8'hFF`) requires G-stage write permission (`W=1, D=1` on
  // the guest PTE page) BEFORE acquiring a bus lock or modifying the guest PTE;
  // a host-enforced RO guest PTE page raises a clean Guest Store Page Fault
  // (`cause=23`, `htinst=0x3020`).
  logic vpte_ad_upd_c;
  assign vpte_ad_upd_c = vpte_we_q || (vpte_wstrb_q == 8'hFF);
  assign g_stage_sel   = (state_q == S_VPTE_G) || (state_q == S_VPTE_GW);
  assign g_req_valid   = v && !c_cancel &&
                         ((state_q == S_VPTE_G) || (state_q == S_G_DATA));
  assign g_va          = g_stage_sel ? vpte_gpa_q : gpa_q;
  assign g_kind        = (g_stage_sel && vpte_ad_upd_c) ? KIND_STORE : kind_q;
  assign g_perm_kind   = g_stage_sel ? (vpte_ad_upd_c ? KIND_STORE : KIND_LOAD) : perm_kind_q;
  assign g_priv        = 2'b00;             // G-stage is always a U-mode access
  assign g_gstage      = 1'b1;
  assign g_mode        = hg_mode_q;
  assign g_ppn         = hg_ppn_q;
  assign g_sum         = 1'b0;
  assign g_mxr         = hs_mxr_q;
  assign g_cancel      = v && (c_cancel || (state_q == S_CANCEL_DRAIN));
  assign g_rsp_ready   = 1'b1;

  // -------------------------------------------------------------- PTE port mux
  always_comb begin
    c_pte_req_valid = 1'b0;
    c_pte_we        = 1'b0;
    c_pte_addr      = 64'd0;
    c_pte_wdata     = 64'd0;
    c_pte_wstrb     = 8'd0;
    case (state_q)
      S_VS_WAIT: begin
        // hgatp Bare: the VS-stage PTE reads/writes are physical, straight through.
        if (!implicit_g_c) begin
          c_pte_req_valid = vs_pte_req_valid;
          c_pte_we        = vs_pte_req_we;
          c_pte_addr      = vs_pte_req_addr;
          c_pte_wdata     = vs_pte_req_wdata;
          c_pte_wstrb     = vs_pte_req_wstrb;
        end
      end
      S_VPTE_G, S_VPTE_GW, S_G_DATA, S_G_DATAW: begin
        c_pte_req_valid = g_pte_req_valid;
        c_pte_we        = g_pte_req_we;
        c_pte_addr      = g_pte_req_addr;
        c_pte_wdata     = g_pte_req_wdata;
        c_pte_wstrb     = g_pte_req_wstrb;
      end
      S_VPTE_RD: begin
        if (!vpte_sent_q && (!c_cancel || vpte_req_offered_q)) begin
          c_pte_req_valid = 1'b1;
          c_pte_we        = vpte_we_q;
          c_pte_addr      = vpte_pa_q;
          c_pte_wdata     = vpte_wdata_q;
          c_pte_wstrb     = vpte_wstrb_q;
        end
      end
      S_CANCEL_DRAIN: begin
        if (cancel_vpte_rd_q) begin
          if (!vpte_sent_q) begin
            c_pte_req_valid = 1'b1;
            c_pte_we        = vpte_we_q;
            c_pte_addr      = vpte_pa_q;
            c_pte_wdata     = vpte_wdata_q;
            c_pte_wstrb     = vpte_wstrb_q;
          end
        end else begin
          if (cancel_vs_direct_q && vs_busy) begin
            c_pte_req_valid = vs_pte_req_valid;
            c_pte_we        = vs_pte_req_we;
            c_pte_addr      = vs_pte_req_addr;
            c_pte_wdata     = vs_pte_req_wdata;
            c_pte_wstrb     = vs_pte_req_wstrb;
          end else if (!cancel_vs_direct_q && g_busy) begin
            c_pte_req_valid = g_pte_req_valid;
            c_pte_we        = g_pte_req_we;
            c_pte_addr      = g_pte_req_addr;
            c_pte_wdata     = g_pte_req_wdata;
            c_pte_wstrb     = g_pte_req_wstrb;
          end
        end
      end
      default: ;
    endcase
  end

  assign g_pte_req_ready = (((state_q == S_VPTE_G) || (state_q == S_VPTE_GW) ||
                             (state_q == S_G_DATA) || (state_q == S_G_DATAW)) ||
                            ((state_q == S_CANCEL_DRAIN) && !cancel_vpte_rd_q &&
                             !cancel_vs_direct_q && g_busy))
                           ? pte_req_ready_i : 1'b0;
  assign g_pte_rsp_valid = (((state_q == S_VPTE_G) || (state_q == S_VPTE_GW) ||
                             (state_q == S_G_DATA) || (state_q == S_G_DATAW)) ||
                            ((state_q == S_CANCEL_DRAIN) && !cancel_vpte_rd_q &&
                             !cancel_vs_direct_q && g_busy))
                           ? pte_rsp_valid_i : 1'b0;
  logic g_pte_rsp_cas_abort;
  assign g_pte_rsp_rdata     = pte_rsp_rdata_i;
  assign g_pte_rsp_fault     = pte_rsp_fault_i;
  assign g_pte_rsp_cas_abort = ((state_q == S_VPTE_G) || (state_q == S_VPTE_GW) ||
                                (state_q == S_G_DATA) || (state_q == S_G_DATAW))
                               ? pte_rsp_cas_abort_i : 1'b0;

  assign pte_req_valid_o = v ? c_pte_req_valid : vs_pte_req_valid;
  assign pte_req_addr_o  = v ? c_pte_addr      : vs_pte_req_addr;
  assign pte_req_we_o    = v ? c_pte_we        : vs_pte_req_we;
  assign pte_req_wdata_o = v ? c_pte_wdata     : vs_pte_req_wdata;
  assign pte_req_wstrb_o = v ? c_pte_wstrb     : vs_pte_req_wstrb;
  // Both walkers own their single outstanding beat and have nowhere else to put
  // it, so the response is always taken (mosaic_ptw does the same).
  assign pte_rsp_ready_o = 1'b1;

  // ------------------------------------------------------------------ outputs
  assign c_cancel    = v && xl_cancel_i;
  assign c_vs_cancel = (c_cancel && (state_q != S_IDLE) && (state_q != S_DONE)) ||
                       (state_q == S_CANCEL_DRAIN) ||
                       vpte_g_abort_c;

  assign xl_req_ready_o = v ? (state_q == S_IDLE) : vs_req_ready;
  assign xl_rsp_valid_o = v ? rsp_valid_q  : vs_rsp_valid;
  assign xl_pa_o        = v ? rsp_pa_q     : vs_pa;
  assign xl_fault_o     = v ? rsp_fault_q  : vs_fault;
  assign xl_cause_o     = v ? rsp_cause_q  : {1'b0, vs_cause};
  assign xl_tval_o      = v ? rsp_tval_q   : vs_tval;
  assign xl_perms_o     = v ? rsp_perms_q  : vs_perms;
  assign xl_attr_o      = v ? rsp_attr_q   : vs_attr;
  assign xl_pbmt_o      = v ? rsp_pbmt_q     : vs_pbmt;
  assign xl_bare_o      = v ? rsp_bare_q     : vs_bare;
  assign xl_pg_sz_o         = v ? rsp_pg_sz_q         : vs_pg_sz;
  assign xl_g_pg_sz_o       = v ? rsp_g_pg_sz_q       : 3'd0;
  assign xl_pg_sz_clamped_o = v ? rsp_pg_sz_clamped_q : vs_pg_sz_clamped;
  assign xl_va_width_o      = v ? rsp_va_width_q      : vs_va_width;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] vs_last_fault_cause;
  logic [63:0] g_last_fault_cause;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [1:0]  vs_leaf_lvl_c;
  logic [1:0]  g_leaf_lvl_c;
  assign vs_leaf_lvl_c  = vs_last_fault_cause[63:62];
  assign g_leaf_lvl_c   = g_last_fault_cause[63:62];

  assign xl_level_o     = v ? rsp_level_q     : vs_leaf_lvl_c;
  assign xl_eff_pg16k_o = v ? rsp_eff_pg16k_q : hs_pg16k_eff_c;
  assign xl_eff_level_o = v ? rsp_eff_level_q : vs_leaf_lvl_c;
  assign xl_g_level_o   = v ? rsp_g_level_q   : 2'd0;
  assign xl_gpa_o       = v ? rsp_gpa_q       : 64'd0;
  assign xl_vs_perms_o  = v ? rsp_vs_perms_q  : vs_perms;
  assign xl_vs_attr_o   = v ? rsp_vs_attr_q   : vs_attr;
  assign xl_vs_pbmt_o   = v ? rsp_vs_pbmt_q   : vs_pbmt;
  assign xl_g_perms_o   = v ? rsp_g_perms_q   : 4'hF;
  assign xl_g_attr_o    = v ? rsp_g_attr_q    : 3'b011;
  assign xl_g_pbmt_o    = v ? rsp_g_pbmt_q    : 2'd0;
  assign xl_guest_o     = v ? rsp_guest_q  : 1'b0;
  assign xl_htval_o     = v ? rsp_htval_q  : 64'd0;
  assign xl_htinst_o    = v ? rsp_htinst_q : 64'd0;
  assign o_busy         = v ? (state_q != S_IDLE) : vs_busy;
  assign o_walk_ctr     = vs_walk_ctr + g_walk_ctr;
  assign o_guest_fault_ctr = guest_fault_ctr_q;
  assign o_leaf_ctr     = vs_leaf_ctr + g_leaf_ctr;
  assign o_fault_ctr    = vs_fault_ctr + g_fault_ctr;
  assign o_ad_fault_ctr = vs_ad_fault_ctr + g_ad_fault_ctr;
  assign o_cancel_ctr   = vs_cancel_ctr + g_cancel_ctr;
`ifdef MOSAIC_FORMAL_OBS
  assign f_v_eff_o      = v;
  assign f_vs_paged_o   = vs_paged_q;
  assign f_g_paged_o    = g_active_q;
  assign f_vs_pg16k_o   = vs_pg16k_q;
  assign f_g_pg16k_o    = g_pg16k_q;
  assign f_vs_level_o   = vs_level_q;
`endif

  // ==========================================================================
  // The VS-stage walker. It is the shipping `mosaic_ptw` in Sv39/Sv48 mode: for V=1
  // its root is vsatp, and its PTE port is intercepted above. `xl_perm_kind_i`
  // stays at its "same as kind" default, so its permission and A/D checks are
  // the VS-stage ones (vsstatus.SUM and vsstatus.MXR|mstatus.MXR are the
  // sum_q/mxr_q driven above).
  // ==========================================================================
  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_ptw #(
      .ENABLE_PG16K      (ENABLE_PG16K),
      .EXPORT_LEAF_LEVEL (1'b1)
  ) u_vs (
      .clk             (clk),
      .rst             (rst),
      .xl_req_valid_i  (vs_req_valid),
      .xl_req_ready_o  (vs_req_ready),
      .xl_va_i         (vs_va),
      .xl_kind_i       (vs_kind),
      .xl_priv_i       (vs_priv),
      .xl_satp_mode_i  (vs_mode),
      .xl_satp_ppn_i   (vs_ppn),
      .xl_gstage_i     (1'b0),
      .xl_perm_kind_i  (vs_perm_kind),
      .xl_sum_i        (vs_sum),
      .xl_mxr_i        (vs_mxr),
      .xl_pbmte_i      (v ? vs_pbmte_q : xl_pbmte_i),
      .pg16k_en_i      (v ? vs_pg16k_q : hs_pg16k_eff_c),
      .adue_en_i       (v ? vs_adue_q  : adue_en_i),
      .svvptc_en_i     (v ? svvptc_q   : svvptc_en_i),
      .sse_en_i         (v ? vs_sse_en_q    : sse_en_i),
      .xl_ss_op_i       (v ? xl_ss_op_q     : xl_ss_op_i),
      .hptw_guest_fmt_i (v ? vs_guest_fmt_q : hptw_guest_fmt_i),
      .hptw_fmt_ext_i   (hptw_fmt_ext_i),
      .x86_cr0_wp_i     (x86_cr0_wp_i),
      .arm_granule_i    (arm_granule_i),
      .arm_ttbr1_en_i   (arm_ttbr1_en_i),
      .arm_ttbr1_ppn_i  (arm_ttbr1_ppn_i),
      .arm_t0sz_i       (arm_t0sz_i),
      .arm_t1sz_i       (arm_t1sz_i),
      .mem_attr_lut_i   (mem_attr_lut_i),
      .mem_attr_lut_en_i(mem_attr_lut_en_i),
      .la_pwcl_i        (la_pwcl_i),
      .la_pwch_i        (la_pwch_i),
      .xl_cancel_i      (vs_cancel),
      .xl_rsp_valid_o   (vs_rsp_valid),
      .xl_rsp_ready_i   (vs_rsp_ready),
      .xl_pa_o          (vs_pa),
      .xl_fault_o       (vs_fault),
      .xl_cause_o       (vs_cause),
      .xl_tval_o        (vs_tval),
      .xl_perms_o       (vs_perms),
      .xl_attr_o        (vs_attr),
      .xl_pbmt_o        (vs_pbmt),
      .xl_bare_o        (vs_bare),
      .xl_pg_sz_o         (vs_pg_sz),
      .xl_pg_sz_clamped_o (vs_pg_sz_clamped),
      .xl_va_width_o      (vs_va_width),
      .pte_req_valid_o (vs_pte_req_valid),
      .pte_req_ready_i (vs_pte_req_ready),
      .pte_req_we_o    (vs_pte_req_we),
      .pte_req_addr_o  (vs_pte_req_addr),
      .pte_req_wdata_o (vs_pte_req_wdata),
      .pte_req_wstrb_o (vs_pte_req_wstrb),
      .pte_rsp_valid_i (vs_pte_rsp_valid),
      .pte_rsp_ready_o (),
      .pte_rsp_rdata_i     (vs_pte_rsp_rdata),
      .pte_rsp_fault_i     (vs_pte_rsp_fault),
      .pte_rsp_cas_abort_i (vs_pte_rsp_cas_abort),
      .o_busy          (vs_busy),
      .o_walk_ctr      (vs_walk_ctr),
      .o_bare_ctr      (),
      .o_leaf_ctr      (vs_leaf_ctr),
      .o_fault_ctr     (vs_fault_ctr),
      .o_ad_fault_ctr  (vs_ad_fault_ctr),
      .o_cancel_ctr    (vs_cancel_ctr),
      .o_last_fault_cause (vs_last_fault_cause),
      .o_last_fault_tval  ()
`ifdef MOSAIC_FORMAL_OBS
      ,
      .f_state_o          (),
      .f_adue_o           (),
      .f_is_store_o       (),
      .f_pte_a_o          (),
      .f_pte_d_o          ()
`endif
  );

  // ==========================================================================
  // The G-stage walker. `mosaic_ptw` with `xl_gstage_i` set: MODE 8/9 is
  // Sv39x4/Sv48x4 (41/50-bit GPA input, 16 KiB aligned 2048-entry root), and the
  // permission check is a U-mode access with the HS-level MXR. `xl_kind_i`
  // still carries the outer access type so a failure is reported for the
  // original access; `xl_perm_kind_i` (driven above) is a load for an implicit
  // VS-stage PTE access and the outer kind for the data access.
  // ==========================================================================
  mosaic_ptw #(
      .ENABLE_PG16K      (ENABLE_PG16K),
      .EXPORT_LEAF_LEVEL (1'b1)
  ) u_g (
      .clk             (clk),
      .rst             (rst),
      .xl_req_valid_i  (g_req_valid),
      .xl_req_ready_o  (g_req_ready),
      .xl_va_i         (g_va),
      .xl_kind_i       (g_kind),
      .xl_priv_i       (g_priv),
      .xl_satp_mode_i  (g_mode),
      .xl_satp_ppn_i   (g_ppn),
      .xl_gstage_i     (g_gstage),
      .xl_perm_kind_i  (g_perm_kind),
      .xl_sum_i        (g_sum),
      .xl_mxr_i        (g_mxr),
      .xl_pbmte_i      (pbmte_q),
      .pg16k_en_i      (g_pg16k_q),
      .adue_en_i       (adue_q),
      .svvptc_en_i     (svvptc_q),
      .hptw_guest_fmt_i (2'b00),
      .hptw_fmt_ext_i   (3'd0),
      .x86_cr0_wp_i     (1'b1),
      .arm_granule_i    (2'd0),
      .arm_ttbr1_en_i   (1'b0),
      .arm_ttbr1_ppn_i  (44'd0),
      .arm_t0sz_i       (6'd16),
      .arm_t1sz_i       (6'd16),
      .mem_attr_lut_i   (16'd0),
      .mem_attr_lut_en_i(1'b0),
      .la_pwcl_i        (32'd0),
      .la_pwch_i        (32'd0),
      .xl_cancel_i      (g_cancel),
      .xl_rsp_valid_o   (g_rsp_valid),
      .xl_rsp_ready_i   (g_rsp_ready),
      .xl_pa_o          (g_pa),
      .xl_fault_o       (g_fault),
      .xl_cause_o       (g_cause),
      .xl_tval_o        (),
      .xl_perms_o       (g_perms),
      .xl_attr_o        (g_attr),
      .xl_pbmt_o        (g_pbmt),
      .xl_bare_o        (),
      .xl_pg_sz_o         (g_pg_sz),
      .xl_pg_sz_clamped_o (g_pg_sz_clamped),
      .xl_va_width_o      (g_va_width),
      .pte_req_valid_o (g_pte_req_valid),
      .pte_req_ready_i (g_pte_req_ready),
      .pte_req_we_o    (g_pte_req_we),
      .pte_req_addr_o  (g_pte_req_addr),
      .pte_req_wdata_o (g_pte_req_wdata),
      .pte_req_wstrb_o (g_pte_req_wstrb),
      .pte_rsp_valid_i (g_pte_rsp_valid),
      .pte_rsp_ready_o (),
      .pte_rsp_rdata_i     (g_pte_rsp_rdata),
      .pte_rsp_fault_i     (g_pte_rsp_fault),
      .pte_rsp_cas_abort_i (g_pte_rsp_cas_abort),
      .o_busy              (g_busy),
      .o_walk_ctr      (g_walk_ctr),
      .o_bare_ctr      (),
      .o_leaf_ctr      (g_leaf_ctr),
      .o_fault_ctr     (g_fault_ctr),
      .o_ad_fault_ctr  (g_ad_fault_ctr),
      .o_cancel_ctr    (g_cancel_ctr),
      .o_last_fault_cause (g_last_fault_cause),
      .o_last_fault_tval  ()
`ifdef MOSAIC_FORMAL_OBS
      ,
      .f_state_o          (),
      .f_adue_o           (),
      .f_is_store_o       (),
      .f_pte_a_o          (),
      .f_pte_d_o          ()
`endif
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ==========================================================================
  // The controller
  // ==========================================================================
  always_ff @(posedge clk) begin
    if (rst) begin
      state_q         <= S_IDLE;
      va_q            <= 64'd0;
      kind_q          <= KIND_LOAD;
      perm_kind_q     <= KIND_LOAD;
      priv_q          <= 2'b01;
      vs_mode_q       <= MODE_BARE;
      hg_mode_q       <= MODE_BARE;
      vs_ppn_q        <= 44'd0;
      hg_ppn_q        <= 44'd0;
      vs_sum_q        <= 1'b0;
      vs_mxr_q        <= 1'b0;
      hs_mxr_q        <= 1'b0;
      pbmte_q         <= 1'b0;
      vs_pbmte_q      <= 1'b0;
      vs_pg16k_q      <= 1'b0;
      g_pg16k_q       <= 1'b0;
      adue_q          <= 1'b0;
      vs_adue_q       <= 1'b0;
      svvptc_q        <= 1'b0;
      vs_sse_en_q          <= 1'b0;
      xl_ss_op_q           <= 1'b0;
      vs_guest_fmt_q       <= 2'b00;
      vs_paged_q           <= 1'b0;
      g_active_q           <= 1'b0;
      vs_level_q           <= 2'd0;
      vs_pg_sz_q           <= 3'd0;
      vs_pg_sz_clamped_q   <= 1'b0;
      vs_va_width_q        <= 2'd0;
      vs_perms_q           <= 4'hF;
      vs_attr_q       <= 3'b011;
      vs_pbmt_q       <= 2'd0;
      gpa_q           <= 64'd0;
      vpte_gpa_q      <= 64'd0;
      vpte_pa_q       <= 64'd0;
      vpte_we_q       <= 1'b0;
      vpte_wdata_q    <= 64'd0;
      vpte_wstrb_q    <= 8'd0;
      vpte_sent_q        <= 1'b0;
      vpte_req_offered_q <= 1'b0;
      cancel_vs_direct_q <= 1'b0;
      cancel_vpte_rd_q   <= 1'b0;
      rsp_valid_q     <= 1'b0;
      rsp_fault_q     <= 1'b0;
      rsp_bare_q      <= 1'b0;
      rsp_guest_q     <= 1'b0;
      rsp_pa_q        <= 64'd0;
      rsp_tval_q      <= 64'd0;
      rsp_htval_q     <= 64'd0;
      rsp_htinst_q    <= 64'd0;
      rsp_cause_q     <= 5'd0;
      rsp_perms_q     <= 4'd0;
      rsp_attr_q      <= 3'd0;
      rsp_pbmt_q      <= 2'd0;
      rsp_pg_sz_q         <= 3'd0;
      rsp_g_pg_sz_q       <= 3'd0;
      rsp_pg_sz_clamped_q <= 1'b0;
      rsp_va_width_q      <= 2'd0;
      rsp_level_q     <= 2'd0;
      rsp_eff_pg16k_q <= 1'b0;
      rsp_eff_level_q <= 2'd0;
      rsp_g_level_q   <= 2'd0;
      rsp_gpa_q       <= 64'd0;
      rsp_vs_perms_q  <= 4'hF;
      rsp_g_perms_q   <= 4'hF;
      rsp_vs_attr_q   <= 3'b011;
      rsp_g_attr_q    <= 3'b011;
      rsp_vs_pbmt_q   <= 2'd0;
      rsp_g_pbmt_q    <= 2'd0;
      guest_fault_ctr_q <= 32'd0;
    end else begin
      if (rsp_valid_q && xl_rsp_ready_i) rsp_valid_q <= 1'b0;

      case (state_q)
        // ------------------------------------------------------------------
        S_IDLE: begin
          if (v && xl_req_valid_i && !xl_cancel_i) begin
            va_q       <= xl_va_i;
            kind_q     <= xl_kind_i;
            perm_kind_q<= (xl_perm_kind_i == 2'b11) ? xl_kind_i : xl_perm_kind_i;
            priv_q     <= xl_priv_i;
            vs_mode_q  <= xl_vsatp_mode_i;
            hg_mode_q  <= xl_hgatp_mode_i;
            vs_ppn_q   <= xl_vsatp_ppn_i;
            hg_ppn_q   <= xl_hgatp_ppn_i;
            vs_sum_q   <= xl_vs_sum_i;
            vs_mxr_q   <= xl_vs_mxr_i;
            hs_mxr_q   <= xl_mxr_i;
            pbmte_q    <= xl_pbmte_i;
            vs_pbmte_q <= xl_vs_pbmte_i;
            vs_pg16k_q <= vs_pg16k_eff_c;
            g_pg16k_q  <= g_pg16k_eff_c;
            adue_q     <= adue_en_i;
            vs_adue_q  <= vs_adue_en_i;
            svvptc_q   <= svvptc_en_i;
            vs_sse_en_q          <= vs_sse_en_i;
            xl_ss_op_q           <= xl_ss_op_i;
            vs_guest_fmt_q       <= hptw_guest_fmt_i;
            vs_paged_q           <= (xl_vsatp_mode_i != MODE_BARE);
            vs_level_q           <= 2'd3;
            vs_pg_sz_q           <= 3'd7;
            vs_pg_sz_clamped_q   <= 1'b0;
            vs_va_width_q        <= 2'd0;
            vs_perms_q           <= 4'hF;
            vs_attr_q            <= 3'b011;
            vs_pbmt_q            <= 2'd0;
            vpte_we_q            <= 1'b0;
            vpte_wstrb_q         <= 8'd0;
            rsp_tval_q           <= xl_va_i;
            rsp_perms_q          <= 4'd0;
            rsp_attr_q           <= 3'd0;
            rsp_pbmt_q           <= 2'd0;
            rsp_pg_sz_q          <= 3'd0;
            rsp_g_pg_sz_q        <= 3'd0;
            rsp_pg_sz_clamped_q  <= 1'b0;
            rsp_va_width_q       <= 2'd0;
            rsp_level_q          <= 2'd0;
            rsp_eff_pg16k_q <= 1'b0;
            rsp_eff_level_q <= 2'd0;
            rsp_g_level_q   <= 2'd0;
            rsp_gpa_q       <= 64'd0;
            rsp_vs_perms_q  <= 4'hF;
            rsp_g_perms_q   <= 4'hF;
            rsp_vs_attr_q   <= 3'b011;
            rsp_g_attr_q    <= 3'b011;
            rsp_vs_pbmt_q   <= 2'd0;
            rsp_g_pbmt_q    <= 2'd0;
            rsp_guest_q<= 1'b0;
            rsp_htval_q<= 64'd0;
            rsp_htinst_q<= 64'd0;
            g_active_q  <= g_next_c;
            if (xl_priv_i == PRIV_M) begin
              // M-mode is never virtualized: this is a passthrough.
              rsp_pa_q    <= xl_va_i;
              rsp_fault_q <= 1'b0;
              rsp_cause_q <= 5'd0;
              rsp_perms_q <= 4'hF;
              rsp_bare_q  <= 1'b1;
              rsp_valid_q <= 1'b1;
              state_q     <= S_DONE;
            end else if (!g_next_c && (xl_vsatp_mode_i == MODE_BARE)) begin
              // Both stages disabled: the VA is the supervisor physical address
              // and no protection applies.
              rsp_pa_q    <= xl_va_i;
              rsp_fault_q <= 1'b0;
              rsp_cause_q <= 5'd0;
              rsp_perms_q <= 4'hF;
              rsp_bare_q  <= 1'b1;
              rsp_valid_q <= 1'b1;
              state_q     <= S_DONE;
            end else if (xl_vsatp_mode_i == MODE_BARE) begin
              // VS-stage disabled: the VA *is* the guest physical address, and
              // only the G stage translates.
              gpa_q   <= xl_va_i;
              state_q <= S_G_DATA;
            end else begin
              state_q <= S_VS_REQ;
            end
          end
        end

        // ------------------------------------------------------------------
        S_VS_REQ: begin
          if (c_cancel) begin
            state_q <= S_IDLE;
          end else if (vs_req_ready) begin
            state_q <= S_VS_WAIT;
          end
        end

        // ------------------------------------------------------------------
        S_VS_WAIT: begin
          if (c_cancel) begin
            if (vs_busy) begin
              cancel_vs_direct_q <= !implicit_g_c;
              cancel_vpte_rd_q   <= 1'b0;
              state_q            <= S_CANCEL_DRAIN;
            end else begin
              state_q <= S_IDLE;
            end
          end else if (vs_rsp_valid) begin
            // The VS stage finished. Its result is a GPA (or a fault).
            if (vs_fault) begin
              rsp_fault_q <= 1'b1;
              rsp_bare_q  <= 1'b0;
              // The first-stage fault is not a guest-page fault. Report the
              // original access kind even when HLVX checks execute permission.
`ifdef MOSAIC_PTW2_MUTANT_VS_AS_GUEST
              rsp_cause_q <= gcause(kind_q);
              rsp_guest_q <= GUEST_ON;
              guest_fault_ctr_q <= guest_fault_ctr_q + 32'd1;
`else
              rsp_cause_q <= ((vs_cause == 4'd12) || (vs_cause == 4'd13) ||
                              (vs_cause == 4'd15)) ? page_cause(kind_q)
                                                 : access_cause(kind_q);
              rsp_guest_q <= 1'b0;
`endif
              rsp_htval_q <= 64'd0;
              rsp_pa_q    <= 64'd0;
              rsp_perms_q <= 4'd0;
              rsp_attr_q  <= 3'd0;
              rsp_pbmt_q  <= 2'd0;
              rsp_valid_q <= 1'b1;
              state_q     <= S_DONE;
            end else begin
              gpa_q              <= vs_pa;
              vs_level_q         <= vs_leaf_lvl_c;
              vs_pg_sz_q         <= vs_pg_sz;
              vs_pg_sz_clamped_q <= vs_pg_sz_clamped;
              vs_va_width_q      <= vs_va_width;
              vs_perms_q         <= vs_perms;
              vs_attr_q          <= vs_attr;
              vs_pbmt_q          <= vs_pbmt;
              if (g_active_q) begin
                state_q <= S_G_DATA;
              end else begin
                // G stage Bare: the GPA is the supervisor physical address.
                rsp_pa_q            <= vs_pa;
                rsp_fault_q         <= 1'b0;
                rsp_cause_q         <= 5'd0;
                rsp_perms_q         <= vs_perms;
                rsp_attr_q          <= vs_attr;
                rsp_pbmt_q          <= vs_pbmt;
                rsp_pg_sz_q         <= vs_pg_sz;
                rsp_g_pg_sz_q       <= 3'd7;
                rsp_pg_sz_clamped_q <= vs_pg_sz_clamped;
                rsp_va_width_q      <= vs_va_width;
                rsp_level_q     <= vs_leaf_lvl_c;
                rsp_eff_pg16k_q <= vs_pg16k_q;
                rsp_eff_level_q <= vs_leaf_lvl_c;
                rsp_g_level_q   <= 2'd3;
                rsp_gpa_q       <= vs_pa;
                rsp_vs_perms_q  <= vs_perms;
                rsp_vs_attr_q   <= vs_attr;
                rsp_vs_pbmt_q   <= vs_pbmt;
                rsp_g_perms_q   <= 4'hF;
                rsp_g_attr_q    <= 3'b011;
                rsp_g_pbmt_q    <= 2'd0;
                rsp_bare_q      <= 1'b0;
                rsp_guest_q     <= 1'b0;
                rsp_htval_q     <= 64'd0;
                rsp_valid_q     <= 1'b1;
                state_q         <= S_DONE;
              end
            end
          end else if (vs_pte_req_valid && implicit_g_c) begin
            // An implicit VS-level PTE read/write at a guest physical address:
            // run a G-stage walk on it before the physical memory access.
            vpte_gpa_q   <= vs_pte_req_addr;
            vpte_we_q    <= vs_pte_req_we;
            vpte_wdata_q <= vs_pte_req_wdata;
            vpte_wstrb_q <= vs_pte_req_wstrb;
            state_q      <= S_VPTE_G;
          end
        end

        // ------------------------------------------------------------------
        S_VPTE_G: begin
          if (c_cancel) begin
            if (vs_busy || g_busy) begin
              cancel_vs_direct_q <= 1'b0;
              cancel_vpte_rd_q   <= 1'b0;
              state_q            <= S_CANCEL_DRAIN;
            end else begin
              state_q <= S_IDLE;
            end
          end else if (g_req_ready) begin
            state_q <= S_VPTE_GW;
          end
        end

        S_VPTE_GW: begin
          if (c_cancel) begin
            if (vs_busy || g_busy) begin
              cancel_vs_direct_q <= 1'b0;
              cancel_vpte_rd_q   <= 1'b0;
              state_q            <= S_CANCEL_DRAIN;
            end else begin
              state_q <= S_IDLE;
            end
          end else if (g_rsp_valid) begin
            if (g_fault) begin
              // The implicit access's G-stage translation failed: a guest-page
              // fault (page class) or an access fault (refused G-stage PTE
              // read), with htval the implicit access's guest physical address.
              if ((g_cause == 4'd12) || (g_cause == 4'd13) || (g_cause == 4'd15)) begin
                rsp_cause_q <= gcause(vpte_ad_upd_c ? KIND_STORE : kind_q);
                rsp_guest_q <= GUEST_ON;
                rsp_htval_q <= htval_g(vpte_gpa_q, hg_mode_q);
                // An implicit VS-stage access that guest-page-faults with a
                // nonzero htval reports pseudoinstruction 0x3000 (64-bit read)
                // or 0x3020 (64-bit Svadu PTE write).
                rsp_htinst_q <= (htval_g(vpte_gpa_q, hg_mode_q) != 64'd0)
                                ? (vpte_ad_upd_c ? 64'h0000_0000_0000_3020
                                                 : 64'h0000_0000_0000_3000)
                                : 64'd0;
                guest_fault_ctr_q <= guest_fault_ctr_q + 32'd1;
              end else begin
                rsp_cause_q <= {1'b0, g_cause};
                rsp_guest_q <= 1'b0;
                rsp_htval_q <= 64'd0;
                rsp_htinst_q <= 64'd0;
              end
              rsp_fault_q <= 1'b1;
              rsp_pa_q    <= 64'd0;
              rsp_perms_q <= 4'd0;
              rsp_attr_q  <= 3'd0;
              rsp_pbmt_q  <= 2'd0;
              rsp_bare_q  <= 1'b0;
              rsp_valid_q <= 1'b1;
              state_q     <= S_DONE;
            end else begin
              vpte_pa_q          <= g_pa;
              vpte_sent_q        <= 1'b0;
              vpte_req_offered_q <= 1'b0;
              state_q            <= S_VPTE_RD;
            end
          end
        end

        // ------------------------------------------------------------------
        // The physical read/write of the VS-level PTE at its host physical address.
        // Its response is fed back to `u_vs` combinationally above.
        S_VPTE_RD: begin
          if (c_cancel) begin
            if (vpte_sent_q && !pte_rsp_valid_i) begin
              vpte_req_offered_q <= 1'b0;
              cancel_vs_direct_q <= 1'b0;
              cancel_vpte_rd_q   <= 1'b1;
              state_q            <= S_CANCEL_DRAIN;
            end else if (!vpte_sent_q && c_pte_req_valid && pte_req_ready_i) begin
              vpte_sent_q        <= 1'b1;
              vpte_req_offered_q <= 1'b0;
              cancel_vs_direct_q <= 1'b0;
              cancel_vpte_rd_q   <= 1'b1;
              state_q            <= S_CANCEL_DRAIN;
            end else if (!vpte_sent_q && vpte_req_offered_q && !pte_req_ready_i) begin
              vpte_sent_q        <= 1'b0;
              vpte_req_offered_q <= 1'b1;
              cancel_vs_direct_q <= 1'b0;
              cancel_vpte_rd_q   <= 1'b1;
              state_q            <= S_CANCEL_DRAIN;
            end else if (vs_busy) begin
              vpte_sent_q        <= 1'b0;
              vpte_req_offered_q <= 1'b0;
              cancel_vs_direct_q <= 1'b0;
              cancel_vpte_rd_q   <= 1'b0;
              state_q            <= S_CANCEL_DRAIN;
            end else begin
              vpte_sent_q        <= 1'b0;
              vpte_req_offered_q <= 1'b0;
              state_q            <= S_IDLE;
            end
          end else if (!vpte_sent_q) begin
            if (pte_req_ready_i) begin
              vpte_sent_q        <= 1'b1;
              vpte_req_offered_q <= 1'b0;
            end else if (c_pte_req_valid) begin
              vpte_req_offered_q <= 1'b1;
            end
          end else if (pte_rsp_valid_i) begin
            vpte_sent_q        <= 1'b0;
            vpte_req_offered_q <= 1'b0;
            state_q            <= S_VS_WAIT;
          end
        end

        // ------------------------------------------------------------------
        S_G_DATA: begin
          if (c_cancel) begin
            state_q <= S_IDLE;
          end else if (g_req_ready) begin
            state_q <= S_G_DATAW;
          end
        end

        S_G_DATAW: begin
          if (c_cancel) begin
            if (g_busy) begin
              cancel_vs_direct_q <= 1'b0;
              cancel_vpte_rd_q   <= 1'b0;
              state_q            <= S_CANCEL_DRAIN;
            end else begin
              state_q <= S_IDLE;
            end
          end else if (g_rsp_valid) begin
            if (g_fault) begin
              if ((g_cause == 4'd12) || (g_cause == 4'd13) || (g_cause == 4'd15)) begin
                rsp_cause_q <= gcause(kind_q);
                rsp_guest_q <= GUEST_ON;
                rsp_htval_q <= htval_g(gpa_q, hg_mode_q);
                guest_fault_ctr_q <= guest_fault_ctr_q + 32'd1;
              end else begin
                rsp_cause_q <= {1'b0, g_cause};
                rsp_guest_q <= 1'b0;
                rsp_htval_q <= 64'd0;
              end
              rsp_fault_q <= 1'b1;
              rsp_pa_q    <= 64'd0;
              rsp_perms_q <= 4'd0;
              rsp_attr_q  <= 3'd0;
              rsp_pbmt_q  <= 2'd0;
              rsp_pg_sz_q <= 3'd0;
              rsp_va_width_q <= 2'd0;
              rsp_bare_q  <= 1'b0;
              rsp_valid_q <= 1'b1;
              state_q     <= S_DONE;
            end else begin
              logic [1:0] comb_lvl_v;
              logic [5:0] vs_span_v, g_span_v;
              vs_span_v = 6'd0;
              g_span_v  = 6'd0;
              if (!vs_paged_q) begin
                comb_lvl_v          = g_leaf_lvl_c;
                rsp_eff_pg16k_q     <= g_pg16k_q;
                rsp_eff_level_q     <= g_leaf_lvl_c;
                rsp_pg_sz_q         <= g_pg_sz;
                rsp_pg_sz_clamped_q <= g_pg_sz_clamped;
                rsp_va_width_q      <= g_va_width;
              end else begin
`ifdef MOSAIC_PTW2_MUTANT_MAX_LEVEL
                // NEGATIVE CONTROL: uses max(vs_level, g_level) instead of min!
                comb_lvl_v      = (vs_level_q > g_leaf_lvl_c) ? vs_level_q : g_leaf_lvl_c;
                rsp_eff_pg16k_q <= (vs_level_q > g_leaf_lvl_c) ? vs_pg16k_q : g_pg16k_q;
                rsp_eff_level_q <= comb_lvl_v;
`else
                comb_lvl_v = (vs_level_q < g_leaf_lvl_c) ? vs_level_q : g_leaf_lvl_c;
                vs_span_v  = stage_span_bits(vs_pg16k_q, vs_level_q);
                g_span_v   = stage_span_bits(g_pg16k_q,  g_leaf_lvl_c);
                if (vs_span_v <= g_span_v) begin
                  rsp_eff_pg16k_q <= vs_pg16k_q;
                  rsp_eff_level_q <= vs_level_q;
                end else begin
                  rsp_eff_pg16k_q <= g_pg16k_q;
                  rsp_eff_level_q <= g_leaf_lvl_c;
                end
`endif
`ifdef MOSAIC_PTW_MUTANT_V1_PGSZ_MAX
                // NEGATIVE CONTROL (W4 v3.1 V=1): picks MAX page size instead of MIN!
                rsp_pg_sz_q     <= (pg_sz_bits(vs_pg_sz_q) >= pg_sz_bits(g_pg_sz)) ? vs_pg_sz_q : g_pg_sz;
`else
                rsp_pg_sz_q     <= min_pg_sz(vs_pg_sz_q, g_pg_sz);
`endif
                rsp_pg_sz_clamped_q <= vs_pg_sz_clamped_q || g_pg_sz_clamped;
                rsp_va_width_q      <= vs_va_width_q;
              end
              rsp_pa_q       <= g_pa;
              rsp_fault_q    <= 1'b0;
              rsp_cause_q    <= 5'd0;
              rsp_perms_q    <= g_perms;
              rsp_attr_q     <= g_attr;
              if (!vs_paged_q) begin
                rsp_pbmt_q <= g_pbmt;
              end else if ((vs_guest_fmt_q == 2'b00) && (hptw_fmt_ext_i == 3'd0)) begin
                // Preserve exact legacy RISC-V Svpbmt two-stage behavior.
                rsp_pbmt_q <= (vs_pbmt_q != 2'd0) ? vs_pbmt_q : g_pbmt;
              end else begin
                // Non-RV guest two-stage composition: strongest restriction wins (IO > NC > PMA).
                rsp_pbmt_q <= max_pbmt(vs_pbmt_q, g_pbmt);
              end
              rsp_level_q    <= comb_lvl_v;
              rsp_g_level_q  <= g_leaf_lvl_c;
              rsp_g_pg_sz_q  <= g_pg_sz;
              rsp_gpa_q      <= gpa_q;
              rsp_vs_perms_q <= vs_perms_q;
              rsp_vs_attr_q  <= vs_attr_q;
              rsp_vs_pbmt_q  <= vs_pbmt_q;
              rsp_g_perms_q  <= g_perms;
              rsp_g_attr_q   <= g_attr;
              rsp_g_pbmt_q   <= g_pbmt;
              rsp_bare_q     <= 1'b0;
              rsp_guest_q    <= 1'b0;
              rsp_htval_q    <= 64'd0;
              rsp_valid_q    <= 1'b1;
              state_q        <= S_DONE;
            end
          end
        end

        // ------------------------------------------------------------------
        S_DONE: begin
          if (c_cancel) begin
            rsp_valid_q <= 1'b0;
            state_q     <= S_IDLE;
          end else if (rsp_valid_q && xl_rsp_ready_i) begin
            state_q <= S_IDLE;
          end
        end

        S_CANCEL_DRAIN: begin
          if (cancel_vpte_rd_q) begin
            if (!vpte_sent_q) begin
              if (pte_req_ready_i) begin
                vpte_sent_q        <= 1'b1;
                vpte_req_offered_q <= 1'b0;
              end
            end else if (pte_rsp_valid_i) begin
              vpte_sent_q        <= 1'b0;
              vpte_req_offered_q <= 1'b0;
              cancel_vpte_rd_q   <= 1'b0;
              if (!vs_busy && !g_busy) begin
                cancel_vs_direct_q <= 1'b0;
                state_q            <= S_IDLE;
              end
            end
          end else if (!vs_busy && !g_busy) begin
            cancel_vs_direct_q <= 1'b0;
            state_q            <= S_IDLE;
          end
        end

        default: state_q <= S_IDLE;
      endcase
    end
  end

endmodule
