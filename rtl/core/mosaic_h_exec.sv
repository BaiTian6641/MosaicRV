// ============================================================================
// mosaic_h_exec -- the hypervisor extension's instruction-legality, guest-access
// context and environment-configuration control, in one place.
//
// WHY THIS MODULE EXISTS
//
// The H extension's decisions are not spread across the machine by accident:
// they are all functions of (nominal privilege, V, hstatus, mstatus, vsstatus,
// menvcfg, henvcfg) and the decoded instruction class, and every one of them has
// to agree with every other. `hstatus.VTVM` gates both an instruction and a CSR
// access; `hstatus.SPVP` selects the privilege of three instructions' memory
// access *and* whether `vsatp` participates; `henvcfg`'s CBO/PBMT bits gate
// guest execution and guest translation with the same menvcfg hierarchical
// zero. Deriving those in the core next to each use site is what lets two of
// them drift apart, and it is what the earlier H CSR work deliberately refused
// to do ("a machine that accepts hgatp writes and ignores them is worse than one
// that traps them"). So the whole decision table is one combinational module,
// unit-tested on its own, and the core consumes its *typed* outputs.
//
// THE NORMATIVE SOURCES (pinned, named per rule)
//
//   H  : riscv-isa-manual tag Priv-v1.12 commit
//        98964261c931d51884f733664b22efe43de93033, src/hypervisor.tex.
//        The clause numbers below are that file's lines. Where the v1.12 text
//        predates an extension (CBO/PBMT/PMM), the rules come from the same
//        manual's main-branch commit
//        1e0debba4a909dba7cce7a0e6879fd79b3b6e2b9, src/priv/hypervisor.adoc
//        (henvcfg fields) and src/priv/machine.adoc (menvcfg fields), which is
//        the commit the H CSR table already pins for Sstc.
//   Sha: src/priv/{sha,shcounterenw,shgatpa,shtvala,shvsatpa,shvstvala,
//        shvstvecd}.adoc -- the sub-extensions this module's controls serve.
//
// WHAT IT IS NOT
//
//   * Not storage. Every register stays in mosaic_csr; this module only reads
//     them. SPVP is *written* by trap entry in mosaic_csr, not here.
//   * Not the translation engine. mosaic_ptw2 performs the two stages; this
//     module answers "with what context" (SPVP, whether vsatp is active, SUM,
//     MXR, PBMTE, PMM).
//   * Not the TLB. HFENCE's invalidation is a serialization + invalidate-pulse
//     contract the core drives; this module only says whether the instruction
//     is legal.
//
// ---------------------------------------------------------------- integration
//
// The core instantiates one `mosaic_h_exec` and consumes these outputs:
//
//   o_vm_verdict_o         HLV/HLVX/HSV: 2 = virtual (V=1, hypervisor.tex
//                          L1907-L1908), 1 = illegal (U-mode, HU=0, L1909-L1910).
//   o_hfence_verdict_o     HFENCE.VVMA/GVMA: 2 = virtual (V=1, L2028-L2030),
//                          1 = illegal (U-mode, or GVMA in HS with TVM=1,
//                          L2029-L2031).
//   o_sret_verdict_o       SRET: 2 = virtual (VS with VTSR=1, L2948-L2949; or
//                          VU, L2925-L2927), else 0. V=0 TSR/U-mode refusals are
//                          the core's own and are *not* repeated here.
//   o_wfi_verdict_o        WFI: 2 = virtual (VS with VTW=1 and TW=0, L2943-L2946,
//                          or VU with TW=0, L2941-L2942), 1 = illegal (VU with
//                          TW=1, the U-mode rule made non-HS-qualified).
//   o_fence_verdict_o      SFENCE.VMA/SINVAL.VMA: 2 = virtual (VS with VTVM=1,
//                          L2951-L2953; or VU, L2925-L2927), else 0. The V=0
//                          TVM/U-mode refusals stay in the core.
//   o_svinval_pair_verdict_o  SFENCE.W.INVAL/SFENCE.INVAL.IR: 2 = virtual (VU,
//                          HS-qualified), else 0. Their V=0 U-mode illegal is
//                          the core's, and they are never TVM-intercepted.
//   o_satp_verdict_o       A CSR access to `satp` while V=1: 2 = virtual (VS
//                          with VTVM=1, L2952-L2953; or VU, L2930-L2934). 0 in
//                          V=0, where mosaic_csr's own TVM term applies.
//   o_guest_priv_o         SPVP: the effective privilege of an HLV/HLVX/HSV
//                          access (0 = VU, 1 = VS), hypervisor.tex L316-L328.
//   o_guest_vsatp_active_o HLV/HLVX/HSV access as VS or VU, never as U.
//                          The U/HU=0 inactivity rule does not apply to VU.
//   o_guest_sum_o          always 0: "the HS-level sstatus.SUM is ignored"
//                          (L1877-L1878) for these instructions.
//   o_guest_mxr_hs_o       mstatus.MXR: readable for *both* stages (L1878-L1880).
//   o_guest_mxr_vs_o       vsstatus.MXR: readable at the VS stage only
//                          (L2476-L2481).
//   o_guest_exec_perm_o    1 for HLVX: execute takes the place of read in both
//                          stages (L1885-L1890); the supervisor physical
//                          attributes must still grant both (L1890-L1894).
//   o_hlv_pmm_o            the pointer-masking mode for the access: henvcfg.PMM
//                          when the access is as VS, hstatus.HUPMM when U-mode
//                          and as VU, senvcfg.PMM when HS/M and as VU
//                          (hypervisor.adoc hstatus_hu_op / HUPMM).
//   o_pbmte_s_o            menvcfg.PBMTE: Svpbmt for S-mode and G-stage.
//   o_pbmte_vs_o           henvcfg.PBMTE: Svpbmt for VS-stage (hierarchically
//                          zero while menvcfg.PBMTE is zero).
//   o_cbo_*_verdict_o      CBO.CLEAN/FLUSH (CBCFE), CBO.INVAL (CBIE) and
//                          CBO.ZERO (CBZE) in VS/VU: illegal when not
//                          HS-qualified, virtual when HS-qualified but the
//                          henvcfg enable is 0 (hypervisor.adoc henvcfg_cbcfe /
//                          cbze / cbo-inval_h_mode_veq1_op).
//   o_cbo_inval_flush_o    1 = the enabled CBO.INVAL performs a flush, 0 = an
//                          invalidate, from the HS-level menvcfg.CBIE and the
//                          guest henvcfg.CBIE (cbo-inval_h_mode_flush_enc /
//                          _inval_enc).
//
// THE CORE'S OWN REMAINDER (documented here because it is the same contract)
//
//   * TVM and VTVM are *conditioned on V*: mstatus.TVM must not refuse
//     SFENCE.VMA/hgatp in VS-mode (hypervisor.tex L2193-L2196), which is why
//     o_fence_verdict_o returns 0 for V=0 and the core must join its existing
//     TVM term with `!v`.
//   * HFENCE.VVMA/GVMA invalidate the guest translations; the ISA's "simpler
//     implementation" permits a global fence (L1983-L1986, L2017-L2020), which
//     is what this machine does: both classes pulse the same invalidate port
//     SFENCE.VMA drives, with rs1=x0/rs2=x0. HFENCE.GVMA in M-mode is legal
//     irrespective of TVM (L1993-L1995).
//   * htinst: a guest-page fault on an *implicit* VS-stage access with a nonzero
//     htval must write the pseudoinstruction 0x3000 (rv64 read)/0x3020 (write)
//     (hypervisor.tex Table "Special pseudoinstruction values"); that value is
//     produced by mosaic_ptw2, not here.
//
// ------------------------------------------------------------ mutant switches
//
// Every one of these must make the direct case exit 1 naming the check it
// breaks (tools/run_h_exec_controls.py). They are the negative controls for
// this module's decision table.
//
//   MOSAIC_H_EXEC_MUTANT_VM_V_LEGAL       HLV/HLVX/HSV execute when V=1
//   MOSAIC_H_EXEC_MUTANT_VM_HU_IGNORED    U-mode HLV with HU=0 executes
//   MOSAIC_H_EXEC_MUTANT_HFENCE_V_LEGAL   HFENCE executes when V=1
//   MOSAIC_H_EXEC_MUTANT_HFENCE_TVM_OFF   TVM does not refuse HFENCE.GVMA in HS
//   MOSAIC_H_EXEC_MUTANT_VTVM_IGNORED     VS satp/SFENCE not intercepted
//   MOSAIC_H_EXEC_MUTANT_VTW_IGNORED      VS WFI with VTW=1 executes
//   MOSAIC_H_EXEC_MUTANT_VTSR_IGNORED     VS SRET with VTSR=1 executes
//   MOSAIC_H_EXEC_MUTANT_VU_SUPER_LEGAL   VU SRET/WFI/SFENCE execute
//   MOSAIC_H_EXEC_MUTANT_SPVP_ALWAYS_VS   HLV always uses VS privilege
//   MOSAIC_H_EXEC_MUTANT_VU_VSATP_BYPASS VU guest accesses bypass their VS root
//   MOSAIC_H_EXEC_MUTANT_HLVX_READ        HLVX checks read, not execute
//   MOSAIC_H_EXEC_MUTANT_ENVCFG_NO_MGATE  henvcfg fields ignore menvcfg
//   MOSAIC_H_EXEC_MUTANT_CBO_NO_HGATE     CBO is not intercepted in VS/VU
//   MOSAIC_H_EXEC_MUTANT_HLV_PMM_IGNORED  HLV/HSV use PMM 0
// ============================================================================

`ifndef MOSAIC_H_EXEC_SV_
`define MOSAIC_H_EXEC_SV_

module mosaic_h_exec (
    // ---------------------------------------------------------- privilege state
    // Nominal privilege in the mstatus.MPP encoding: 0 = U, 1 = S, 3 = M. The
    // hypervisor level H is the *CSR* elevation mosaic_csr applies; it is not a
    // nominal mode a program executes in, so it never appears here.
    input  logic [1:0]  priv_i,
    input  logic        v_i,

    // ------------------------------------------------------------- register views
    input  logic [63:0] hstatus_i,
    input  logic [63:0] mstatus_i,
    input  logic [63:0] vsstatus_i,
    input  logic [63:0] menvcfg_i,
    input  logic [63:0] henvcfg_i,
    // Only the senvcfg field HLV/HSV consume crosses the boundary: the
    // pointer-masking mode. Every other bit of senvcfg belongs to S/U-mode
    // consumers the core already owns, and a full-width port here would be an
    // unused signal.
    input  logic [1:0]  senvcfg_pmm_i,

    // ----------------------------------------------------- decoded instruction
    // One-hot instruction-class pulses from the core's front end. They are not
    // derived from a decode_ctl field the decoder owns, because the H encodings
    // are outside the decoder's RV64IM legal set and are recognised from the raw
    // word by the core exactly as WFI/SFENCE.VMA/AMO are.
    input  logic        is_hlv_i,
    input  logic        is_hlvx_i,
    input  logic        is_hsv_i,
    input  logic        is_hfence_vvma_i,
    input  logic        is_hfence_gvma_i,
    input  logic        is_sfence_vma_i,
    input  logic        is_sinval_vma_i,
    input  logic        is_sfence_w_inval_i,
    input  logic        is_sfence_inval_ir_i,
    input  logic        is_sret_i,
    input  logic        is_wfi_i,
    input  logic        is_satp_access_i,
    // WFI's implementation-defined escape: 1 when the WFI completes within a
    // bounded time and therefore does not trap under VTW=1. This machine's WFI
    // halts until an interrupt (unbounded), so the core ties this low.
    input  logic        wfi_bounded_i,
    // Cache-block operating class, carried on `mem_size` 4..7 the way the core
    // already carries the operation: 4 inval, 5 clean, 6 flush, 7 zero.
    input  logic        cbo_valid_i,
    input  logic [2:0]  cbo_size_i,

    // ------------------------------------------------------------------ verdicts
    output logic [1:0]  o_vm_verdict_o,
    output logic [1:0]  o_hfence_verdict_o,
    output logic [1:0]  o_sret_verdict_o,
    output logic [1:0]  o_wfi_verdict_o,
    output logic [1:0]  o_fence_verdict_o,
    output logic [1:0]  o_svinval_pair_verdict_o,
    output logic [1:0]  o_satp_verdict_o,
    output logic [1:0]  o_cbo_clean_flush_verdict_o,
    output logic [1:0]  o_cbo_inval_verdict_o,
    output logic [1:0]  o_cbo_zero_verdict_o,
    output logic        o_cbo_inval_flush_o,

    // ---------------------------------------------------- HLV/HLVX/HSV context
    output logic [1:0]  o_guest_priv_o,
    output logic        o_guest_vsatp_active_o,
    output logic        o_guest_sum_o,
    output logic        o_guest_vs_sum_o,
    output logic        o_guest_mxr_hs_o,
    output logic        o_guest_mxr_vs_o,
    output logic        o_guest_exec_perm_o,
    output logic [1:0]  o_hlv_pmm_o,

    // ------------------------------------------------------ environment views
    output logic        o_pbmte_s_o,
    output logic        o_pbmte_vs_o,
    output logic        o_henvcfg_stce_o,
    output logic        o_henvcfg_fiom_o
);

  // ---------------------------------------------------------------------------
  // Field positions, from the pinned figures.
  // ---------------------------------------------------------------------------
  // hstatus (hypervisor.tex hstatusreg / hypervisor.adoc): SPVP = bit 8 (one
  // bit), SPV = 7, GVA = 6, HU = 9, VTVM = 20, VTW = 21, VTSR = 22, and (with
  // Ssnpm) HUPMM = bits 49:48.
  localparam int unsigned HS_VTVM   = 20;
  localparam int unsigned HS_VTW    = 21;
  localparam int unsigned HS_VTSR   = 22;
  localparam int unsigned HS_HU     = 9;
  localparam int unsigned HS_SPVP   = 8;
  localparam int unsigned HS_HUPMM_LO = 48;

  // mstatus: MXR = 19, TVM = 20, TW = 21, TSR = 22.
  localparam int unsigned MS_TVM = 20;
  localparam int unsigned MS_TW  = 21;
  localparam int unsigned MS_MXR = 19;

  // vsstatus: SUM = 18, MXR = 19 (same layout as sstatus).
  localparam int unsigned VSS_SUM = 18;
  localparam int unsigned VSS_MXR = 19;

  // menvcfg / henvcfg / senvcfg low half (machine.adoc figure, hypervisor.adoc
  // henvcfg figure): FIOM = 0, CBIE = [5:4], CBCFE = 6, CBZE = 7, PMM = [33:32],
  // PBMTE = 62, STCE = 63.
  localparam int unsigned ENV_FIOM  = 0;
  localparam int unsigned ENV_CBIE_LO = 4;
  localparam int unsigned ENV_CBCFE = 6;
  localparam int unsigned ENV_CBZE  = 7;
  localparam int unsigned ENV_PMM_LO = 32;
  localparam int unsigned ENV_PBMTE = 62;
  localparam int unsigned ENV_STCE  = 63;

  // The verdict encoding the core consumes.
  localparam logic [1:0] V_NONE    = 2'd0;
  localparam logic [1:0] V_ILLEGAL = 2'd1;   // cause 2
  localparam logic [1:0] V_VIRTUAL = 2'd2;   // cause 22

  // Nominal privilege.
  localparam logic [1:0] P_U = 2'b00;
  localparam logic [1:0] P_S = 2'b01;

  logic is_vu, is_vs, is_hs;
  assign is_vs = v_i && (priv_i == P_S);
  assign is_vu = v_i && (priv_i == P_U);
  assign is_hs = !v_i && (priv_i == P_S);

  // ---------------------------------------------------------------------------
  // HLV / HLVX / HSV.
  //
  // "Attempts to execute a virtual-machine load/store instruction ... when V=1
  // cause a virtual instruction trap. Attempts to execute one of these same
  // instructions from U-mode when hstatus.HU=0 cause an illegal instruction
  // trap." (hypervisor.tex L1907-L1910.) Valid in M-mode or HS-mode always, and
  // in U-mode when HU=1.
  // ---------------------------------------------------------------------------
  logic vm_instr;
  assign vm_instr = is_hlv_i | is_hlvx_i | is_hsv_i;

  logic [1:0] vm_verdict_c;
  always_comb begin
    vm_verdict_c = V_NONE;
`ifdef MOSAIC_H_EXEC_MUTANT_VM_V_LEGAL
    // NEGATIVE CONTROL: the V=1 refusal is dropped, so a guest executes a
    // hypervisor access instead of trapping.
    if (!v_i && (priv_i == P_U) && !hstatus_i[HS_HU]) vm_verdict_c = V_ILLEGAL;
`elsif MOSAIC_H_EXEC_MUTANT_VM_HU_IGNORED
    // NEGATIVE CONTROL: the U-mode HU=0 refusal is dropped.
    if (v_i) vm_verdict_c = V_VIRTUAL;
`else
    if (v_i) vm_verdict_c = V_VIRTUAL;
    else if ((priv_i == P_U) && !hstatus_i[HS_HU]) vm_verdict_c = V_ILLEGAL;
`endif
  end
  assign o_vm_verdict_o = vm_instr ? vm_verdict_c : V_NONE;

  // ---------------------------------------------------------------------------
  // HFENCE.VVMA / HFENCE.GVMA.
  //
  // "Attempts to execute HFENCE.VVMA or HFENCE.GVMA when V=1 cause a virtual
  // instruction trap, while attempts to do the same in U-mode cause an illegal
  // instruction trap. Attempting to execute HFENCE.GVMA in HS-mode when
  // mstatus.TVM=1 also causes an illegal instruction trap." (L2028-L2031.)
  // "Neither mstatus.TVM nor hstatus.VTVM causes HFENCE.VVMA to trap."
  // (L1990-L1991.)
  // ---------------------------------------------------------------------------
  logic hfence_instr;
  assign hfence_instr = is_hfence_vvma_i | is_hfence_gvma_i;

  logic [1:0] hfence_verdict_c;
  always_comb begin
    hfence_verdict_c = V_NONE;
`ifdef MOSAIC_H_EXEC_MUTANT_HFENCE_V_LEGAL
    if (!v_i && (priv_i == P_U)) hfence_verdict_c = V_ILLEGAL;
    else if (!v_i && is_hfence_gvma_i && is_hs && mstatus_i[MS_TVM]) hfence_verdict_c = V_ILLEGAL;
`elsif MOSAIC_H_EXEC_MUTANT_HFENCE_TVM_OFF
    if (v_i) hfence_verdict_c = V_VIRTUAL;
    else if (!v_i && (priv_i == P_U)) hfence_verdict_c = V_ILLEGAL;
`else
    if (v_i) hfence_verdict_c = V_VIRTUAL;
    else if (priv_i == P_U) hfence_verdict_c = V_ILLEGAL;
    else if (is_hfence_gvma_i && is_hs && mstatus_i[MS_TVM]) hfence_verdict_c = V_ILLEGAL;
`endif
  end
  assign o_hfence_verdict_o = hfence_instr ? hfence_verdict_c : V_NONE;

  // ---------------------------------------------------------------------------
  // SRET under H.
  //
  // VTSR=1, VS-mode -> virtual (L2948-L2949). VU-mode -> virtual (L2925-L2927:
  // "in VU-mode, attempts to ... execute a supervisor instruction (SRET or
  // SFENCE)"). The V=0 U-mode/TSR refusals belong to the core's own SRET
  // legality and are not repeated.
  // ---------------------------------------------------------------------------
  logic [1:0] sret_verdict_c;
  always_comb begin
    sret_verdict_c = V_NONE;
`ifdef MOSAIC_H_EXEC_MUTANT_VTSR_IGNORED
    if (is_vu) sret_verdict_c = V_VIRTUAL;
`elsif MOSAIC_H_EXEC_MUTANT_VU_SUPER_LEGAL
    if (is_vs && hstatus_i[HS_VTSR]) sret_verdict_c = V_VIRTUAL;
`else
    if (is_vu) sret_verdict_c = V_VIRTUAL;
    else if (is_vs && hstatus_i[HS_VTSR]) sret_verdict_c = V_VIRTUAL;
`endif
  end
  assign o_sret_verdict_o = is_sret_i ? sret_verdict_c : V_NONE;

  // ---------------------------------------------------------------------------
  // WFI under H.
  //
  // VTW=1 (and mstatus.TW=0), VS-mode -> virtual when the WFI does not complete
  // within a bounded time (L2943-L2946; the implementation may always trap,
  // L245-L247, and this machine's WFI is unbounded so it does). VU-mode with
  // mstatus.TW=0 -> virtual (L2941-L2942); with TW=1 the access is not
  // HS-qualified (WFI in U-mode is illegal) and stays illegal.
  // ---------------------------------------------------------------------------
  logic [1:0] wfi_verdict_c;
  always_comb begin
    wfi_verdict_c = V_NONE;
`ifdef MOSAIC_H_EXEC_MUTANT_VTW_IGNORED
    if (is_vu) wfi_verdict_c = mstatus_i[MS_TW] ? V_ILLEGAL : V_VIRTUAL;
`elsif MOSAIC_H_EXEC_MUTANT_VU_SUPER_LEGAL
    if (is_vs && hstatus_i[HS_VTW] && !mstatus_i[MS_TW] && !wfi_bounded_i) wfi_verdict_c = V_VIRTUAL;
`else
    if (is_vs && hstatus_i[HS_VTW] && !mstatus_i[MS_TW] && !wfi_bounded_i) wfi_verdict_c = V_VIRTUAL;
    else if (is_vu) wfi_verdict_c = mstatus_i[MS_TW] ? V_ILLEGAL : V_VIRTUAL;
`endif
  end
  assign o_wfi_verdict_o = is_wfi_i ? wfi_verdict_c : V_NONE;

  // ---------------------------------------------------------------------------
  // SFENCE.VMA / SINVAL.VMA under H.
  //
  // "When VTVM=1, an attempt in VS-mode to execute SFENCE.VMA or SINVAL.VMA or
  // to access CSR satp raises a virtual instruction exception." (L248-L250.)
  // VU-mode -> virtual as a refused supervisor instruction (L2925-L2927). In
  // V=0 the core's own TVM/U-mode rule applies; returning NONE here keeps one
  // answer to that question.
  // ---------------------------------------------------------------------------
  logic fence_instr;
  assign fence_instr = is_sfence_vma_i | is_sinval_vma_i;

  logic [1:0] fence_verdict_c;
  always_comb begin
    fence_verdict_c = V_NONE;
`ifdef MOSAIC_H_EXEC_MUTANT_VTVM_IGNORED
    if (is_vu) fence_verdict_c = V_VIRTUAL;
`elsif MOSAIC_H_EXEC_MUTANT_VU_SUPER_LEGAL
    if (is_vs && hstatus_i[HS_VTVM]) fence_verdict_c = V_VIRTUAL;
`else
    if (is_vu) fence_verdict_c = V_VIRTUAL;
    else if (is_vs && hstatus_i[HS_VTVM]) fence_verdict_c = V_VIRTUAL;
`endif
  end
  assign o_fence_verdict_o = fence_instr ? fence_verdict_c : V_NONE;

  // ---------------------------------------------------------------------------
  // SFENCE.W.INVAL / SFENCE.INVAL.IR under H.
  //
  // They are unaffected by TVM and VTVM (svinval norm:Svinval_sfence_w_inval_
  // inval_s_vs_mode), and legal in S/HS. In VU-mode they are refused supervisor
  // instructions, hence virtual.
  // ---------------------------------------------------------------------------
  logic svinval_pair;
  assign svinval_pair = is_sfence_w_inval_i | is_sfence_inval_ir_i;
  logic [1:0] svinval_pair_verdict_c;
  always_comb begin
    svinval_pair_verdict_c = V_NONE;
`ifdef MOSAIC_H_EXEC_MUTANT_VU_SUPER_LEGAL
`else
    if (is_vu) svinval_pair_verdict_c = V_VIRTUAL;
`endif
  end
  assign o_svinval_pair_verdict_o = svinval_pair ? svinval_pair_verdict_c : V_NONE;

  // ---------------------------------------------------------------------------
  // A CSR access to `satp` while V=1: the VTVM rule above. In V=1 the address
  // substitutes vsatp, and an access from VU is refused as a supervisor CSR.
  // ---------------------------------------------------------------------------
  logic [1:0] satp_verdict_c;
  always_comb begin
    satp_verdict_c = V_NONE;
`ifdef MOSAIC_H_EXEC_MUTANT_VTVM_IGNORED
    if (is_vu) satp_verdict_c = V_VIRTUAL;
`else
    if (is_vu) satp_verdict_c = V_VIRTUAL;
    else if (is_vs && hstatus_i[HS_VTVM]) satp_verdict_c = V_VIRTUAL;
`endif
  end
  assign o_satp_verdict_o = is_satp_access_i ? satp_verdict_c : V_NONE;

  // ---------------------------------------------------------------------------
  // Environment-configuration views.
  //
  // `henvcfg` is hierarchically zeroed by `menvcfg` for the bits whose
  // features the machine implements:
  //   PBMTE : "for implementations with the hypervisor extension, henvcfg.PBMTE
  //           is read-only zero if menvcfg.PBMTE is zero"
  //           (machine.adoc norm:menvcfg_pbmte_henvcfg_pbmte_rdonly0).
  //   STCE  : "STCE in henvcfg is read-only zero" while menvcfg.STCE is zero
  //           (norm:menvcfg_stce_zero_op).
  //   ADUE  : the same hierarchical zero (norm:menvcfg_adue_henvcfg_adue_rdonly0).
  //   CBZE/CBCFE/CBIE: *not* hierarchically read-zeroed. Their M-level bits
  //           control HS-mode (and S/U) execution; the guest H bits control the
  //           VS/VU execution, with the M bit deciding HS-qualification. The CBO
  //           section below is the consumer.
  //
  // FIOM is likewise *not* hierarchically zeroed: menvcfg.FIOM governs modes
  // less privileged than M, henvcfg.FIOM governs execution when V=1, and machine
  // software emulating the H bit uses the M bit (machine.adoc commentary). They
  // are independent.
  // ---------------------------------------------------------------------------
  logic mgate_pbmte, mgate_stce, mgate_cbze, mgate_cbcfe;
  logic [1:0] mgate_cbie;

`ifdef MOSAIC_H_EXEC_MUTANT_ENVCFG_NO_MGATE
  // NEGATIVE CONTROL: the henvcfg fields are exposed ungated, so a guest sees
  // Svpbmt/CBO enables M-mode never granted.
  assign mgate_pbmte  = 1'b1;
  assign mgate_stce   = 1'b1;
  assign mgate_cbze   = 1'b1;
  assign mgate_cbcfe  = 1'b1;
  assign mgate_cbie   = 2'b11;
`else
  assign mgate_pbmte  = menvcfg_i[ENV_PBMTE];
  assign mgate_stce   = menvcfg_i[ENV_STCE];
  assign mgate_cbze   = menvcfg_i[ENV_CBZE];
  assign mgate_cbcfe  = menvcfg_i[ENV_CBCFE];
  assign mgate_cbie   = menvcfg_i[ENV_CBIE_LO +: 2];
`endif

  // The effective enable of the H environment field that *is* hierarchically
  // zeroed. STCE/CBZE/CBCFE/CBIE are not view-masked here: for those the M bit
  // answers HS-qualification and the guest bit answers the guest's own enable,
  // which the CBO section below computes directly.
  logic henvcfg_pbmte_eff;
  assign henvcfg_pbmte_eff = henvcfg_i[ENV_PBMTE] & mgate_pbmte;

  assign o_pbmte_s_o  = mgate_pbmte;             // S-mode and G-stage
  assign o_pbmte_vs_o = henvcfg_pbmte_eff;       // VS-stage
  // STCE is gated by menvcfg.STCE exactly as PBMTE is by menvcfg.PBMTE; the
  // virtual-timer consumer itself lives in mosaic_csr, which already derives it.
  assign o_henvcfg_stce_o = henvcfg_i[ENV_STCE] & mgate_stce;
  // henvcfg.FIOM is not hierarchically zeroed: it governs FENCE/AMO ordering
  // when V=1 and is the bit machine software emulates from menvcfg.FIOM.
  assign o_henvcfg_fiom_o = henvcfg_i[ENV_FIOM];

  // ---------------------------------------------------------------------------
  // Cache-block operations under H.
  //
  // Zicbom and Zicboz are RVA23-mandatory and cbo.clean/flush/inval/zero are
  // implemented, so every CBO enable field exists on both levels. Each rule is a
  // two-step: HS-qualification (would the instruction be legal in HS-mode? --
  // the corresponding *menvcfg* field) decides illegal when it is not, and the
  // *henvcfg* field then decides enabled versus virtual. Unlike PBMTE/STCE/ADUE
  // these henvcfg fields are not hierarchically read-zeroed; menvcfg decides
  // HS-qualification only, so the guest's own bit stays readable.
  //
  //   CBO.CLEAN/FLUSH (henvcfg.CBCFE): "When V=1, if the ... instructions are
  //     not HS-qualified, they raise an illegal-instruction exception. If the
  //     instructions are HS-qualified and the CBCFE field is set to 1, the
  //     instructions are enabled for execution; otherwise ... they raise a
  //     virtual-instruction exception." (hypervisor.adoc henvcfg_cbcfe.)
  //   CBO.INVAL (henvcfg.CBIE): the same with CBIE != 0b00
  //     (norm:cbo-inval_h_mode_veq1_op).
  //   CBO.ZERO (henvcfg.CBZE): the same with CBZE=1
  //     (hypervisor.adoc henvcfg_cbze).
  // ---------------------------------------------------------------------------
  logic cbo_inval, cbo_clean, cbo_flush, cbo_zero;
  assign cbo_inval = cbo_valid_i && (cbo_size_i == 3'd4);
  assign cbo_clean = cbo_valid_i && (cbo_size_i == 3'd5);
  assign cbo_flush = cbo_valid_i && (cbo_size_i == 3'd6);
  assign cbo_zero  = cbo_valid_i && (cbo_size_i == 3'd7);

  logic [1:0] cbo_cf_verdict_c, cbo_inval_verdict_c, cbo_zero_verdict_c;
  always_comb begin
    cbo_cf_verdict_c    = V_NONE;
    cbo_inval_verdict_c = V_NONE;
    cbo_zero_verdict_c  = V_NONE;
    if (v_i) begin
`ifdef MOSAIC_H_EXEC_MUTANT_CBO_NO_HGATE
      // NEGATIVE CONTROL: the CBO instructions are never intercepted in VS/VU,
      // so a guest executes them regardless of the henvcfg enables.
`else
      // CBO.CLEAN/FLUSH.
      if (cbo_clean || cbo_flush) begin
        if (!mgate_cbcfe)                     cbo_cf_verdict_c = V_ILLEGAL;
        else if (!henvcfg_i[ENV_CBCFE])       cbo_cf_verdict_c = V_VIRTUAL;
      end
      // CBO.INVAL: encoding 0b10 is reserved; 0b00 is not HS-qualified.
      if (cbo_inval) begin
        if ((mgate_cbie == 2'b00) || (mgate_cbie == 2'b10))           cbo_inval_verdict_c = V_ILLEGAL;
        else if ((henvcfg_i[ENV_CBIE_LO +: 2] == 2'b00) ||
                 (henvcfg_i[ENV_CBIE_LO +: 2] == 2'b10))              cbo_inval_verdict_c = V_VIRTUAL;
      end
      // CBO.ZERO: CBZE on both levels.
      if (cbo_zero) begin
        if (!mgate_cbze)                      cbo_zero_verdict_c = V_ILLEGAL;
        else if (!henvcfg_i[ENV_CBZE])        cbo_zero_verdict_c = V_VIRTUAL;
      end
`endif
    end
  end
  assign o_cbo_clean_flush_verdict_o = cbo_cf_verdict_c;
  assign o_cbo_inval_verdict_o       = cbo_inval_verdict_c;
  assign o_cbo_zero_verdict_o        = cbo_zero_verdict_c;

  // CBO.INVAL's executed semantics when enabled: "If CBO.INVAL is enabled in
  // HS-mode to perform a flush operation, then when the instruction is enabled
  // in VS- or VU-mode it performs a flush operation, even if CBIE is set to
  // 0b11." (norm:cbo-inval_h_mode_enabled_op.) CBIE=0b01 always flushes; 0b11
  // invalidates unless the HS level is configured to flush.
  assign o_cbo_inval_flush_o =
      (henvcfg_i[ENV_CBIE_LO +: 2] == 2'b01) ||
      ((henvcfg_i[ENV_CBIE_LO +: 2] == 2'b11) && (mgate_cbie == 2'b01));

  // ---------------------------------------------------------------------------
  // HLV / HLVX / HSV access context.
  //
  // "Field SPVP of hstatus controls the privilege level of the access. The
  // explicit memory access is done as though in VU-mode when SPVP=0, and as
  // though in VS-mode when SPVP=1. As usual when V=1, two-stage address
  // translation is applied, and the HS-level sstatus.SUM is ignored. HS-level
  // sstatus.MXR makes execute-only pages readable for both stages of address
  // translation, whereas vsstatus.MXR affects only the first translation stage
  // (VS-stage)." (L1868-L1880.)
  //
  // HLV/HLVX/HSV explicitly access as VS/VU (V=1). The vsatp inactivity
  // exception for effective U with HU=0 is not an exception for effective
  // VU: HU qualifies execution in nominal U, not the guest VU translation.
  //
  // HLVX: "execute permission takes the place of read permission during address
  // translation" (L1885-L1887), and the supervisor physical attributes must
  // grant both execute and read (L1890-L1894).
  // ---------------------------------------------------------------------------
`ifdef MOSAIC_H_EXEC_MUTANT_SPVP_ALWAYS_VS
  // NEGATIVE CONTROL: the SPVP selection is dropped; every HLV/HSV access is
  // treated as VS, so a VU guest's U-permission rules never apply.
  assign o_guest_priv_o = P_S;
`else
  assign o_guest_priv_o = hstatus_i[HS_SPVP] ? P_S : P_U;
`endif

`ifdef MOSAIC_H_EXEC_MUTANT_VU_VSATP_BYPASS
  assign o_guest_vsatp_active_o = hstatus_i[HS_SPVP];
`else
  assign o_guest_vsatp_active_o = 1'b1;
`endif

  assign o_guest_sum_o    = 1'b0;                    // sstatus.SUM is ignored
  assign o_guest_vs_sum_o = vsstatus_i[VSS_SUM];     // vsstatus.SUM (VS-stage)
  assign o_guest_mxr_hs_o = mstatus_i[MS_MXR];       // both stages
  assign o_guest_mxr_vs_o = vsstatus_i[VSS_MXR];     // VS-stage only
`ifdef MOSAIC_H_EXEC_MUTANT_HLVX_READ
  // NEGATIVE CONTROL: HLVX asks for read permission instead of execute, so a
  // non-executable page satisfies it.
  assign o_guest_exec_perm_o = 1'b0;
`else
  assign o_guest_exec_perm_o = is_hlvx_i;
`endif

  // Pointer masking for HLV/HLVX/HSV (Ssnpm): henvcfg.PMM when the access is as
  // VS; hstatus.HUPMM when it is as VU and executed from U-mode; senvcfg.PMM
  // when it is as VU and executed from M/HS (using the guest's sworn copy of
  // senvcfg.PMM in HUPMM is the usage note's advice, not the rule).
  logic [1:0] hlv_pmm_c;
  always_comb begin
`ifdef MOSAIC_H_EXEC_MUTANT_HLV_PMM_IGNORED
    hlv_pmm_c = 2'b00;
`else
    if (o_guest_priv_o == P_S)      hlv_pmm_c = henvcfg_i[ENV_PMM_LO +: 2];
    else if (priv_i == P_U)         hlv_pmm_c = hstatus_i[HS_HUPMM_LO +: 2];
    else                            hlv_pmm_c = senvcfg_pmm_i;
`endif
  end
  assign o_hlv_pmm_o = hlv_pmm_c;

endmodule

`endif
