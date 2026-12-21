// ============================================================================
// mosaic_csr -- work package I-019: the M-mode CSR file, and the trap / MRET
// boundary at which its side effects become architectural.
//
// ---------------------------------------------------------------- what it is
//
// One register file for exactly the CSR set config/csr/mode_m.json declares for
// this profile, plus the architectural actions a trap entry and an MRET perform
// on it. The module is the *only* place those registers live: no caller keeps a
// shadow copy of mstatus, mepc or the counters, because a second copy is a
// second answer waiting to happen.
//
// ------------------------------------------------------------------ geometry
//
// There is no number in this file: every CSR address, reset value, write mask
// and write-legality flag comes from `build/<profile>/rtl/mosaic_csr_pkg.svh`,
// which tools/gen_manifest.py decodes from the same implementation table
// tools/check_profile.py validates. A profile that changes a reset value or
// makes a field writable changes the generated package and this design together,
// and there is nothing here to edit in step.
//
// The field *positions* this module names (mstatus.MIE = bit 3, mstatus.MPIE =
// bit 7, mstatus.MPP = bits 12:11) are not configuration: they are the RV64
// layout the mstatus clause cites, and which of those bits software may change
// still comes from the generated mask.
//
// ------------------------------------------------------------ WARL decisions
//
// Every WARL field must read back a legal value (Privileged Spec v1.12
// L2857: "No WARL field contains an illegal value"). Three registers need a
// rule beyond "the write mask keeps the field inside its own bits":
//
//   * medeleg / mideleg (0x302 / 0x303). The implementation table declares the
//     whole MXLEN field WARL, but p0 implements no S or U mode, so there is no
//     delegation target and the only legal value of every bit is 0 (medeleg:
//     "p0 is M-only ... every bit is WARL whose only legal value is 0";
//     mideleg: "With no S or U mode there is no delegation target"). A write is
//     therefore *accepted* -- these are not read-only registers and must not
//     raise an illegal-instruction trap -- and the bits canonicalise to 0, which
//     the generated write mask of 0 does by construction. A read returns 0.
//
//   * mtvec (0x305). Table mtvec MODE allocates 0 = Direct, 1 = Vectored and
//     reserves MODE >= 2. A reserved encoding has no defined behaviour, so it is
//     canonicalised to Direct (0): an implementation that does not support a
//     reserved value must not read it back, and 0 is the value the register
//     resets to and the one every caller understands. BASE is aligned by
//     construction, because BASE occupies bits 63:2 and the mode bits 1:0 are
//     written by the same rule rather than folded into the base (L1181-L1183:
//     "The value in the BASE field must always be aligned on a 4-byte boundary").
//
//   * mepc (0x341). The low bits follow the profile's IALIGN: a profile that
//     claims C has IALIGN=16, so only mepc[0] is read-only zero, and one that
//     does not has IALIGN=32 and both low bits are read-only zero (L1935-L1937).
//     The generated write mask encodes that, and the trap path masks the trap PC
//     with the same mask, so a trap cannot install a bit the profile's IALIGN
//     forbids. The mask is derived from the profile's claimed extensions
//     (tools/mosaic/config_check.py `ialign`), not frozen in the CSR table.
//
// ------------------------------------------------------- boundary priority
//
// Three things can ask to change the file in one cycle. They are ordered
// strictly, and a lower-priority request in the same cycle is dropped rather
// than merged:
//
//     1. trap_valid_i   -- trap entry (mstatus, mepc, mcause, mtval)
//     2. mret_valid_i   -- MRET (mstatus only)
//     3. csr_we_i       -- a retiring CSR instruction
//
// A trap and an MRET are mutually exclusive at one architectural boundary; the
// hardware resolves the impossible combination in favour of the trap, and the
// assertion below names the invariant rather than relying on that resolution.
// A trap outranking a retiring CSR instruction is what makes the trap precise:
// the instruction that trapped contributes no retirable CSR write, so mstatus
// and mepc describe the trap and nothing the trapping instruction was about to
// do.
//
// ------------------------------------------------- counters and their writes
//
// mcycle and minstret are free-running: cnt_cycle_i advances mcycle by one on
// every rising edge, by definition ("The mcycle CSR counts the number of clock
// cycles executed by the processor core", L1650-L1655), and cnt_instret_i
// advances minstret by however many instructions retired at that edge -- a
// two-wide machine can retire two in one cycle, and the ISA counter must count
// both, not one (I-076: a minstret wired to a single retire lane under-counts
// every dual-retire cycle). A software write
// (the counters are MRW and the spec says they "can be written with a given
// value", L1657-L1659) therefore supplies the value the counter has *at that
// edge*, and the same edge's tick is added on top:
//
//     next = (write_accepted ? written_value : current) + tick
//
// So a write of V that retires in a cycle where the counter ticks reads back
// V + 1, never V: an instruction cannot delete a cycle from a hardware counter
// that is defined to count every cycle. The alternative (a write suppresses the
// tick) would make the counter's value depend on when the write happened to land
// relative to the clock, which is not a decision software can make. The unit
// test drives both a write and a tick in one cycle and checks V + 1.
//
// cycle, instret and time are read-only shadows (L1805-L1812): cycle and instret
// return the mcycle and minstret registers, time returns mtime_i. A write to any
// of them is an illegal CSR access (`csr_wr_illegal_o`) and changes nothing.
//
// ------------------------------------------------------------------- mip
//
// mip is owned by mosaic_interrupt (I-020): this module holds no mip state. A
// read returns the pending view masked to the implemented bits -- p0 has a CLINT
// driving MSIP and MTIP and no PLIC, so bits 3 and 7 are the implemented ones and
// every other bit, MEIP included, reads zero -- and a software write is forwarded
// on mip_we_o / mip_op_o / mip_wdata_o for the owner to apply.
//
// ------------------------------------------------------- reads and the edge
//
// The read port is combinational over the registers, so a read presented in
// cycle N returns the state at the *start* of cycle N. A write that retires in
// cycle N is visible to a read in cycle N+1 and never combinationally on the
// write port: the write is registered, and csr_rdata_o never depends on
// csr_wdata_i. That is the whole content of "CSR side effects are applied at the
// sequential boundary".
//
// ------------------------------------------------------------------ mutants
//
// -DMOSAIC_CSR_MUTANT_<n> injects exactly one defect to prove the unit test can
// detect it. The shipping build defines none of them; the table with real output
// is in results/reports/I-019-csr.md.
//
//   MIE_KEPT        trap entry sets MPIE but forgets to clear MIE
//   MRET_NO_RESTORE MRET sets MPIE but forgets MIE <- MPIE
//   MPP_CLEARED     trap entry clears MPP instead of writing the current
//                   privilege (which is M=3, the only legal value in p0)
//   READ_AFTER_WRITE csr_rdata_o shows the write operand combinationally
//   RO_WRITE_ACCEPTED a write to a read-only CSR is reported legal
//   CYCLE_WRITABLE  writes to the cycle/instret shadows are accepted and land
//                   in mcycle/minstret
//   NO_FIELD_MASK   the mstatus write is not masked to the generated writable
//                   fields, so bits the profile declares unmodifiable land in
//                   the register (exercised through the core by
//                   CASE=core.trap_csr_program, which reads mstatus back after
//                   writing all ones)
//   PMM_NO_WARL     senvcfg.PMM accepts a value this implementation does not
//                   define -- the reserved 01 and the unimplemented PMLEN=16
//                   encoding 11 -- so a read-back returns an illegal PMM.
//                   CASE=pointer_mask.supm_ssnpm's legality check names it.
// ============================================================================

`default_nettype none
`resetall
`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*o_mchimera_cfg_lock_o*"
lint_off -rule PINMISSING -file "*" -match "*o_hptw_guest_fmt_o*"
lint_off -rule PINMISSING -file "*" -match "*o_sguest_base0_o*"
lint_off -rule PINMISSING -file "*" -match "*o_sguest_base1_o*"
lint_off -rule PINMISSING -file "*" -match "*o_sguest_base1_alt_o*"
lint_off -rule PINMISSING -file "*" -match "*o_ml2uoc_cfg_o*"
lint_off -rule PINMISSING -file "*" -match "*o_ml2uoc_base_o*"
lint_off -rule PINMISSING -file "*" -match "*o_ml2uoc_mask_o*"
lint_off -rule PINMISSING -file "*" -match "*o_uchimera_handler_o*"
lint_off -rule PINMISSING -file "*" -match "*o_uchimera_exit_pc_o*"
lint_off -rule PINMISSING -file "*" -match "*o_uchimera_exit_info_o*"
lint_off -rule PINMISSING -file "*" -match "*o_uchimera_saved_mode_o*"
lint_off -rule PINMISSING -file "*" -match "*o_uchimera_ret_pc_o*"
lint_off -rule PINMISSING -file "*" -match "*o_mstatus_fs_o*"
lint_off -rule PINMISSING -file "*" -match "*o_mstatus_vs_o*"
lint_off -rule PINMISSING -file "*" -match "*o_hptw_cfg_o*"
lint_off -rule PINMISSING -file "*" -match "*o_hptw_ttbr1_o*"
lint_off -rule PINMISSING -file "*" -match "*o_hptw_la_pwc_o*"
lint_off -rule PINMISSING -file "*" -match "*o_mhook_*"
lint_off -rule PINMISSING -file "*" -match "*o_v31_*"
`verilog
`endif

/* verilator lint_off UNUSEDPARAM */
// mosaic_pkg carries the csr_op_e encoding the write port uses. It is included
// rather than assumed to have been compiled first, for the same reason
// mosaic_fetch.sv includes it: this file has to elaborate on its own, and the
// package carries an include guard so a second inclusion is a no-op.
`include "mosaic_pkg.sv"

// The generated implementation table: one address, reset value, write mask and
// write-legality flag per CSR, decoded from the profile's CSR tables, plus the
// profile's PMP geometry (the CSR numbers of the PMP registers are fixed by the
// ISA; whether they exist at all is the profile's `pmp` block).
`include "mosaic_csr_pkg.svh"
/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDPARAM */

/* verilator lint_off UNUSEDSIGNAL */
// `trap_htval_i` is consumed only by the H block's trap routing; a profile
// without H has no guest-page fault. The suppression covers the port list only.
module mosaic_csr #(
    // The hart's own identifier, read back through `mhartid` (V-064). The
    // default is the generated single-hart value, so every existing single-hart
    // instantiation reads exactly what it read before; a multi-hart build passes
    // the core's HART_ID so each hart reads its own number. A hart identifier is
    // per-hart architectural state, not a machine-wide constant: two harts that
    // both read 0 cannot be told apart by software.
    parameter logic [63:0] MHARTID_VALUE = mosaic_csr_pkg::MOSAIC_CSR_RESET_MHARTID,
    // Wave 19B: Optional PMLEN=16 (PMM=2'b11) WARL support for Sv39/Sv48
    // pointer masking (Smnpm/Ssnpm). Default 1'b0 preserves 100% bit-exact
    // legacy p0..p3 / W4_STD WARL readback (PMM=2'b11 -> 2'b00).
    parameter bit          PMM_PMLEN16_EN = 1'b0,
    // Wave 20A: Parameterized hardware 16 KiB page granule enable (`PG16K`).
    // Default 1'b1 exposes runtime M-mode control bit `mcfg_mmu[0]` (0x7C2,
    // reset 0 = standard 4 KiB granule, 100% bit-exact out-of-the-box).
    /* verilator lint_off UNUSEDPARAM */
    parameter bit          ENABLE_PG16K   = 1'b1,
    parameter bit          ENABLE_SV48    = (mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH >= 4),
    parameter bit          ENABLE_SV57    = 1'b0,
    // Wave 22: Optional extended virtualization/security/Chimera CSR suite
    // (`mcfg_mmu` split bits, `hcfg_mmu` 0x6C0, `menvcfg`/`henvcfg` ADUE/LPE/SSE,
    // `hgatp` 14b VMID, `mseccfg` 0x747, `seed` 0x015, `ssp` 0x011, and S-mode
    // Chimera context CSRs 0x5C0..0x5C4). Default 0 preserves standalone legacy
    // CSR unit tests 100% bit-exact; `mosaic_core` enables it cleanly.
    parameter bit          ENABLE_W22_CSRS = 1'b0,
    /* verilator lint_on UNUSEDPARAM */
    localparam int unsigned RETIRE_COUNT_W =
        $clog2(mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH + 1),
    // Truthful MISA privilege-mode advertisement (Astra §4.2):
    // Reflect implemented privilege modes H (bit 7), S (bit 18), U (bit 20)
    // for full-stack H-capable profiles (`p3` / `W4_STD_PROD` where
    // `MOSAIC_CSR_HAS_H=1` and `ENABLE_W22_CSRS=1`) while keeping M-only `p0`
    // (`0x8000000000001100`), `p1`/`p2` manifest lock, and standalone `tb_csr`
    // (`ENABLE_W22_CSRS=0`) 100% bit-exact.
    localparam logic [63:0] MISA_PRIV_MASK =
        (ENABLE_W22_CSRS && mosaic_csr_pkg::MOSAIC_CSR_HAS_H)
        ? ((mosaic_csr_pkg::MOSAIC_CSR_HAS_H ? (64'd1 << 7)  : 64'd0) |
           (mosaic_csr_pkg::MOSAIC_CSR_HAS_S ? (64'd1 << 18) : 64'd0) |
           (mosaic_csr_pkg::MOSAIC_CSR_HAS_U ? (64'd1 << 20) : 64'd0))
        : 64'd0,
    localparam logic [63:0] MISA_EFF = mosaic_csr_pkg::MOSAIC_CSR_RESET_MISA | MISA_PRIV_MASK
) (
    input  logic                   clk_i,
    input  logic                   rst_i,

    // Zicsr read port: combinational, valid for the address presented this cycle
    input  logic [11:0]            csr_addr_i,
    output logic [63:0]            csr_rdata_o,       // 0 when illegal
    output logic                   csr_illegal_o,     // unimplemented address

    // Zicsr write port, applied at the clock edge when csr_we_i
    input  logic                   csr_we_i,
    input  mosaic_pkg::csr_op_e    csr_op_i,
    input  logic [63:0]            csr_wdata_i,
    output logic                   csr_wr_illegal_o,  // read-only or unimplemented

    // counters
    input  logic                   cnt_cycle_i,
    // The full count at this edge, including a completely occupied retire group.
    input  logic [RETIRE_COUNT_W-1:0] cnt_instret_i,
    // Extra architectural instructions retired by 2-to-1 fused macro-ops (Wave 10D-4).
    input  logic [RETIRE_COUNT_W-1:0] cnt_instret_extra_i = '0,
    // The Zihpm event increments (I-076): one pulse per implemented
    // hpmcounter_n, bit (n-3) of this vector. The mapping -- which event lands
    // on which counter -- is recorded in config/pmu/p1.json; only counters with
    // a real event source are implemented, and every other hpmcounter stays the
    // ISA's read-only zero shadow. An unimplemented profile ties it low.
    input  logic [4:0]             cnt_hpm_i,

    // trap entry / return at the architectural boundary
    input  logic                   trap_valid_i,
    input  logic [63:0]            trap_cause_i,
    input  logic [63:0]            trap_tval_i,
    input  logic [63:0]            trap_epc_i,
    // The faulting guest physical address of a guest-page fault, already shifted
    // right by 2 as CSR htval stores it (src/hypervisor.tex L1053-L1057). Zero
    // for every other trap: "For other traps, htval is set to zero". The core
    // sources it from the translation unit's `xl_htval_o`; a profile without the
    // hypervisor extension has no guest-page fault and ties it to zero.
    input  logic [63:0]            trap_htval_i = 64'd0,
    // The transformed trapping instruction (or the pseudoinstruction) for a
    // trap into HS-mode, written to htinst alongside htval
    // (src/hypervisor.tex L1120-L1130). The core sources it from the
    // translation unit's `xl_htinst_o`; zero for every trap that provides no
    // information, which the ISA always permits except for the implicit
    // VS-stage guest-page fault.
    input  logic [63:0]            trap_htinst_i = 64'd0,
    // Set when the faulting explicit access was a virtual-machine load/store
    // (HLV/HLVX/HSV). hstatus.GVA must be 1 for such a fault even though SPV=0,
    // because the access writes a guest virtual address to stval
    // (src/hypervisor.tex L332-L343 and its commentary). A profile without H
    // ties this low.
    input  logic                   trap_gva_i = 1'b0,
    output logic                   trap_commit_o,
    output logic [63:0]            trap_target_o,
    input  logic                   mret_valid_i,
    output logic                   mret_commit_o,
    output logic [63:0]            mret_target_o,
    // SRET, the supervisor return (I-044). Committed exactly like MRET: the
    // system unit resolves it at the ROB head and strobes it in the cycle the
    // instruction retires.
    input  logic                   sret_valid_i,
    output logic                   sret_commit_o,
    output logic [63:0]            sret_target_o,
    // Whether the *requested* return is legal in the current mode. The core
    // turns a false into the illegal-instruction exception the spec names:
    // "SRET should also raise an illegal instruction exception when TSR=1 in
    // mstatus", "an xRET instruction can be executed in privilege mode x or
    // higher", and "executing WFI in U-mode causes an illegal instruction
    // exception" is the same rule applied to the halt below.
    output logic                   mret_illegal_o,
    output logic                   sret_illegal_o,
    // WFI's own legality. "When S-mode is implemented, then executing WFI in
    // U-mode causes an illegal instruction exception, unless it completes within
    // an implementation-specific, bounded time limit" -- this profile's WFI
    // halts until an interrupt, which is unbounded -- and TW intercepts S-mode's
    // WFI the way TSR intercepts its SRET.
    output logic                   wfi_illegal_o,

    // ------------------------------------------------------ privilege (I-044)
    // The CSR file owns the architectural privilege mode: it is the state that
    // the trap entry, MRET and SRET change, and no other module keeps a copy.
    // The memory path reads it here for the fetch permission check and for the
    // ECALL cause, and it is a *combinational* read of the register, so an
    // instruction younger than a return cannot see the return's new mode: the
    // return redirects, and everything younger is flushed.
    output logic [1:0]             o_priv_o,
    output logic [63:0]            o_medeleg_o,
    output logic [63:0]            o_mideleg_o,

    // ------------------------------------------------- virtualization (M53)
    // The virtualization mode V and the HS/VS state the core needs to execute a
    // guest. `o_v_o` is the mode bit itself: V=1 means the hart is in VS- or
    // VU-mode, and the nominal privilege `o_priv_o` then names which. It is the
    // single owner of V -- set by trap entry, MRET and SRET below, read by the
    // translation path to select vsatp/hgatp and by the trap path to turn
    // illegal instructions into virtual instructions.
    //
    // `o_hstatus_o`/`o_vsstatus_o` are the raw registers (the core reads SPV,
    // VTVM, VTSR, VTW and SUM/MXR from them; there is no second copy);
    // `o_vsatp_o`/`o_hgatp_o` are the two translation roots; `o_hedeleg_o`/
    // `o_hideleg_o` are the VS-level delegation registers; `o_hcounteren_o`
    // gates the VS/VU counter accesses; `o_vstvec_o` is the VS trap vector.
    // They exist in every profile (unused ones read zero) so the core's ports do
    // not have to be conditional, and the trap routing below writes them only
    // where the H block exists.
    output logic                   o_v_o,
    output logic [63:0]            o_hstatus_o,
    output logic [63:0]            o_vsstatus_o,
    output logic [63:0]            o_vsatp_o,
    output logic [63:0]            o_hgatp_o,
    output logic [63:0]            o_hedeleg_o,
    output logic [63:0]            o_hideleg_o,
    // The HS-level enables and the hypervisor pending view for the VS-level
    // interrupts: `o_hie_o` is hie and `o_hip_o` the hip pending view
    // (hvip's VSSIP/VSTIP/VSEIP, since hgeip is zero). The interrupt unit needs
    // them to decide whether a VS-level interrupt is enabled and offered, and
    // the retire-boundary predicate needs `o_hip_o` so a CSR write that could
    // unmask one holds the instruction behind it.
    output logic [63:0]            o_hie_o,
    output logic [63:0]            o_hip_o,
    output logic [63:0]            o_hcounteren_o,
    output logic [63:0]            o_vstvec_o,
    output logic [63:0]            o_htval_o,
    // The VS exception PC. Unlike `o_sepc_o`, which is the V-substituted view a
    // program sees at one address, this is the VS register itself, so the core
    // can observe the target of an SRET executed *in* VS mode (V=1) -- the other
    // half of the SRET-target evidence beside `sret_target_o`.
    output logic [63:0]            o_vsepc_o,
    // This CSR access must raise a virtual instruction exception (cause 22)
    // rather than an illegal instruction (cause 2): the access is HS-qualified
    // but refused because V=1 (src/hypervisor.tex L2854-L2872). The core ORs it
    // into its illegal-access decision and substitutes the cause.
    output logic                   o_virtual_insn_o,

    // ------------------------------------------------------- PMP CSR hand-off
    // The PMP entries and their lock/WARL rules live in mosaic_pmp; this file
    // decides only whether an address selects them and whether the access is
    // legal, and forwards the operation's already-applied write operand.
    output logic                   pmp_sel_o,
    input  logic [63:0]            pmp_rdata_i,
    output logic                   pmp_we_o,
    output logic [63:0]            pmp_wdata_o,

    // --------------------------------------------------------- supervisor view
    output logic [63:0]            o_sstatus_o,
    output logic [63:0]            o_stvec_o,
    output logic [63:0]            o_sepc_o,
    output logic [63:0]            o_scause_o,
    output logic [63:0]            o_stval_o,
    output logic [63:0]            o_sscratch_o,
    output logic [63:0]            o_sie_o,
    output logic [63:0]            o_sip_o,
    output logic [63:0]            o_satp_o,
    output logic [63:0]            o_senvcfg_o,
    output logic [63:0]            o_scounteren_o,
    output logic [63:0]            o_mcounteren_o,
    // The environment registers the core's H decision module consumes.
    // `o_menvcfg_o` is the raw machine storage; `o_henvcfg_o` is the read view
    // with the fields menvcfg hierarchically zeroes already applied, so the
    // helper and software cannot see different values.
    output logic [63:0]            o_menvcfg_o,
    output logic [63:0]            o_henvcfg_o,

    // interrupt pending view owned by mosaic_interrupt (I-020)
    input  logic [63:0]            mip_i,
    output logic                   mip_we_o,
    output logic [1:0]             mip_op_o,
    output logic [63:0]            mip_wdata_o,

    // platform time
    input  logic [63:0]            mtime_i,

    // ------------------------------------------- RVA23 S timers/counters (I-093)
    // Sstc: the supervisor timer compare. `o_stimecmp_pending_o` is the STIP
    // source Sstc creates -- high only while menvcfg.STCE=1 and
    // `time >= stimecmp` (src/priv/supervisor.adoc norm:mip_sip_stip_op).
    // `o_stip_locked_o` is menvcfg.STCE itself: while it is 1, mip.STIP is
    // read-only and reflects that comparison, and the platform/software STIP
    // source is disconnected; while it is 0, STIP "reverts to its defined
    // behavior as if this extension is not implemented"
    // (src/priv/machine.adoc norm:menvcfg_stce_zero_op).
    output logic                   o_stimecmp_pending_o,
    output logic                   o_stip_locked_o,
    // Sscofpmf: a count-overflow interrupt request is generated at this edge --
    // an implemented hpmcounter overflowed while its OF bit was zero
    // (src/priv/sscofpmf.adoc norm:count_overflow_interrupt). The interrupt unit
    // latches it into mip/sip.LCOFIP.
    output logic                   o_lcofi_req_o,
    // "An interrupt becomes pending at this edge": an accepted stimecmp write
    // that makes `time >= stimecmp`, an accepted mip/sip write (software may
    // raise a pending bit), or a counter overflow. The integrator's lane-1
    // suppression predicate uses it -- an interrupt that becomes pending at a
    // retirement boundary must not let the instruction behind the boundary
    // retire in the same cycle.
    output logic                   o_irq_imminent_o,

    // --------------------------------------------------------- F/D state (I-050)
    // `o_fcsr_o`/`o_fflags_o`/`o_frm_o` are the FP control state as read by
    // software; `o_frm_o` is what the FP unit resolves a dynamic rounding mode
    // against. `fp_fflags_or_i` is the flags of the FP operations that commit in
    // this cycle (already ordered by the core against a same-cycle fcsr write),
    // and `fp_fs_dirty_i` is "an FP instruction that modifies FP state retires
    // now", which sets mstatus.FS = Dirty.
    output logic [63:0]            o_fcsr_o,
    output logic [4:0]             o_fflags_o,
    output logic [2:0]             o_frm_o,
    input  logic [4:0]             fp_fflags_or_i = 5'd0,
    input  logic                   fp_fs_dirty_i = 1'b0,

    // -------------------------------------------------------- vector state (I-059)
    // `vec_vs_dirty_i` is "a vector instruction that modifies vector state
    // retires now", which sets mstatus.VS = Dirty (11): vset{i}vl{i}, any
    // instruction that writes a vector register, and any vstart/vxrm/vxsat
    // write. Like FS it is a set, never a clear, so a same-cycle software write
    // to mstatus loses to the dirty transition.
    input  logic                   vec_vs_dirty_i = 1'b0,

    // ------------------------------------------------------------ observability
    output logic [63:0]            o_mstatus_o,
    output logic [63:0]            o_mtvec_o,
    output logic [63:0]            o_mepc_o,
    output logic [63:0]            o_mcause_o,
    output logic [63:0]            o_mtval_o,
    output logic [63:0]            o_mscratch_o,
    output logic [63:0]            o_mie_o,
    output logic [63:0]            o_mip_o,
    output logic [63:0]            o_misa_o,
    output logic [63:0]            o_mcycle_o,
    output logic [63:0]            o_minstret_o,
    output logic [31:0]            o_wr_ctr,
    output logic [31:0]            o_illegal_wr_ctr,
    output logic [31:0]            o_trap_ctr,
    output logic [31:0]            o_mret_ctr,
    output logic [31:0]            o_sret_ctr,
    output logic [31:0]            o_trap_s_ctr,
    output logic [31:0]            o_priv_illegal_ctr,
    output logic [31:0]            o_priv_change_ctr,
    // Wave 13B-5: Dynamic per-hart Ztso memory-ordering enable (CSR 0x7C1
    // `mcfg_ztso` bit 0; reset 0 = default RVWMO with 0% overhead).
    output logic                   o_ztso_en_o,

    // Wave 22: Hybrid PG16K, Smepmp, Zkr, Zicfiss, & S-mode Chimera CSR hooks
    // (all inputs defaulted for 100% backward compatibility with legacy callers).
    input  logic                   csr_write_intent_i = 1'b1,
    input  logic                   pmp_any_locked_i   = 1'b0,
    input  logic [15:0]            entropy_seed_i     = 16'd0,
    input  logic [63:0]            cfi_ssp_i          = 64'd0,
    input  logic                   cfi_elp_i          = 1'b0,
    output logic                   cfi_ssp_we_o,
    output logic [63:0]            cfi_ssp_wdata_o,
    input  logic [5:0]             aux6_rdata_i       = 6'd0,
    output logic                   aux6_we_o,
    output logic [5:0]             aux6_wdata_o,
    output logic [4:0]             o_mcfg_mmu_o,
    output logic                   o_hs_pg16k_en_o,
    output logic                   o_vs_pg16k_en_o,
    output logic                   o_g_pg16k_en_o,
    output logic                   o_pg16k_split_en_o,
    output logic [63:0]            o_mseccfg_o,
    output logic                   o_mseccfg_we_o,
    output logic [63:0]            o_scfg_chimera_o,
    output logic [63:0]            o_slinmem_base_o,
    output logic [63:0]            o_slinmem_limit_o,
    output logic [63:0]            o_ssys_intercept_o,
    output logic [1:0]             o_mchimera_cfg_lock_o,
    // W4 v3.0 OS-Ready & Secure L2-UOC CSR hooks (all gated under ENABLE_W22_CSRS)
    input  logic [31:0]            l2uoc_mac_err_ctr_i = 32'd0,
    output logic [1:0]             o_hptw_guest_fmt_o,
    output logic [63:0]            o_sguest_base0_o,
    output logic [63:0]            o_sguest_base1_o,
    output logic [63:0]            o_sguest_base1_alt_o,
    output logic [1:0]             o_ml2uoc_cfg_o,
    output logic [63:0]            o_ml2uoc_base_o,
    output logic [63:0]            o_ml2uoc_mask_o,
    // W4 v4.0 CHIMERA.UEXIT user-mode fast-exit CSRs & FS/VS exports
    // (all inputs defaulted to '0 so legacy callers need zero edits)
    input  logic                   uexit_commit_i        = 1'b0,
    input  logic [63:0]            uexit_pc_i            = 64'd0,
    input  logic [63:0]            uexit_info_i          = 64'd0,
    output logic [63:0]            o_uchimera_handler_o,
    output logic [63:0]            o_uchimera_exit_pc_o,
    output logic [63:0]            o_uchimera_exit_info_o,
    // W4 v3.1 Phase 4B: Same-privilege U -> U CHIMERA.CALL_NATIVE / CHIMERA.RET
    // fast mode-switch CSRs (0x803..0x804, U/S/M R/W, V=1 -> EXC_VIRTUAL_INSN)
    input  logic                   call_native_commit_i  = 1'b0,
    input  logic [63:0]            call_native_ret_pc_i  = 64'd0,
    input  logic                   chimera_ret_commit_i  = 1'b0,
    output logic [7:0]             o_uchimera_saved_mode_o,
    output logic [63:0]            o_uchimera_ret_pc_o,
    output logic [1:0]             o_mstatus_fs_o,
    output logic [1:0]             o_mstatus_vs_o,
    // W4 v3.1 Phase 1D Multi-Radix MMU Descriptor CSRs (0x6C2..0x6C4, HS/M RW, reset 0)
    output logic [63:0]            o_hptw_cfg_o,
    output logic [63:0]            o_hptw_ttbr1_o,
    output logic [63:0]            o_hptw_la_pwc_o,
    // W4 v3.1 Unified Frontend & Slot-0 Hook CAM CSRs (0x7C8..0x7CA M-only,
    // 0x5C8..0x5CA S/M RW, 0xDC0..0xDC1 S/M RO; all inputs defaulted -> 0 break)
    input  logic [63:0]            v31_stat_i          = 64'd0,
    input  logic [63:0]            v31_smt_t1_res_i    = 64'd0,
    output logic [63:0]            o_mhook_mask_match_o,
    output logic [21:0]            o_mhook_ctrl_o,
    output logic                   o_mhook_we_pulse_o,
    output logic [63:0]            o_mhook_target_pc_o,
    output logic [63:0]            o_v31_cfg_o,
    output logic [63:0]            o_v31_data0_o,
    output logic                   o_v31_cmd_valid_o,
    output logic [63:0]            o_v31_cmd_data_o
);

/* verilator lint_on UNUSEDSIGNAL */

  // --------------------------------------------------------------- constants
  //
  // mstatus field positions from the RV64 layout the clause cites (bit-number
  // rows L448-L495, field-name rows L462-L474): MIE = bit 3, MPIE = bit 7,
  // MPP = bits 12:11. Writability is not decided here -- the generated mask is.
  localparam logic [63:0] MSTATUS_MIE  = 64'h0000_0000_0000_0008;
  localparam logic [63:0] MSTATUS_MPIE = 64'h0000_0000_0000_0080;
  localparam logic [63:0] MSTATUS_MPP  = 64'h0000_0000_0000_1800;
  // FS (bits 14:13) is the FP-state field, and 2'b11 is its Dirty encoding
  // (I-050). The field is writable through the generated mask in every profile;
  // this constant is the value an instruction that modifies FP state leaves.
  localparam logic [63:0] MSTATUS_FS   = 64'h0000_0000_0000_6000;

  // VS (bits 10:9) is the vector-state field, and 2'b11 is its Dirty encoding
  // (I-059). The field is writable through the generated mask; this constant is
  // the value an instruction that modifies vector state leaves.
  localparam logic [63:0] MSTATUS_VS   = 64'h0000_0000_0000_0600;

  // The rest of the mstatus fields this profile makes real (I-044). Positions
  // are the RV64 layout the clause cites; writability still comes from the
  // generated mask, so a profile without S or U zeros exactly these bits.
  localparam logic [63:0] MSTATUS_SIE  = 64'h0000_0000_0000_0002;
  localparam logic [63:0] MSTATUS_SPIE = 64'h0000_0000_0000_0020;
  localparam logic [63:0] MSTATUS_SPP  = 64'h0000_0000_0000_0100;
  localparam logic [63:0] MSTATUS_MPRV = 64'h0000_0000_0002_0000;
  // TVM and TSR only have a meaning where S-mode does, so they are named only
  // in the profiles that implement it -- a constant nothing can consult would be
  // a declaration, not a rule.
  `ifdef MOSAIC_CSR_HAS_S
    localparam logic [63:0] MSTATUS_TVM  = 64'h0000_0000_0010_0000;
  `endif
  localparam logic [63:0] MSTATUS_TW   = 64'h0000_0000_0020_0000;
  `ifdef MOSAIC_CSR_HAS_S
    localparam logic [63:0] MSTATUS_TSR  = 64'h0000_0000_0040_0000;
  `endif


  // sstatus is a *view* of mstatus, not a register. The bits it exposes are the
  // fields the supervisor-status figure names: SD (63), UXL (33:32), MXR (19),
  // SUM (18), XS (16:15), FS (14:13), VS (10:9), SPP (8), UBE (6), SPIE (5),
  // SIE (1). This mask is the layout; which of those bits software may change is
  // the generated `MOSAIC_CSR_WMASK_SSTATUS`, and the two are used together:
  //   read  -> mstatus & SSTATUS_FIELDS
  //   write -> mstatus = (mstatus & ~WMASK) | (operand & WMASK)
  // A second register would be a second answer to "what is sstatus.SIE", which
  // is exactly the failure this file's header says it exists to avoid.
  // These view constants have no consumer in a profile with no S-mode, where
  // the whole supervisor block is compiled out; the lint suppression says so
  // rather than hiding a genuine dead name.
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [63:0] SSTATUS_FIELDS = 64'h8000_0003_000d_e722;

  // The supervisor interrupt bits inside mie/mip. The standard set is
  // SEIE/STIE/SSIE (bits 9, 5, 1); when Sscofpmf is implemented it adds bit 13,
  // exactly as the generated write masks MOSAIC_CSR_WMASK_SIE/_SIP already do
  // (tools/gen_manifest.py `derived_writable_bits`, COUNT_OVERFLOW_BIT). The
  // view and the write mask must be the same set: a bit the write mask accepts
  // and the view hides is a bit software can set and never observe, and the
  // Sscofpmf clause names all four registers -- "this count-overflow-interrupt-
  // request signal is treated as a standard local interrupt that corresponds to
  // bit 13 in the mip/mie/sip/sie registers" (src/priv/sscofpmf.adoc).
  // CASE=sscofpmf.count_overflow's supervisor-view check is what caught the
  // version of this mask that stopped at bit 9.
`ifdef MOSAIC_CSR_MUTANT_SIP_NO_LCOFI
  // NEGATIVE CONTROL: the pre-Sscofpmf masks, with bit 13 (LCOFIP/LCOFIE) left
  // out of the supervisor view. CASE=sscofpmf.count_overflow's sip/sie check
  // names it.
  localparam logic [63:0] SIE_VIEW_MASK = 64'h0000_0000_0000_0222;
  localparam logic [63:0] SIP_VIEW_MASK = 64'h0000_0000_0000_0222;
`elsif MOSAIC_CSR_HAS_SSCOFPMF
  localparam logic [63:0] SIE_VIEW_MASK = 64'h0000_0000_0000_2222;  // SEIE, STIE, SSIE, LCOFIE
  localparam logic [63:0] SIP_VIEW_MASK = 64'h0000_0000_0000_2222;  // SEIP, STIP, SSIP, LCOFIP
`else
  localparam logic [63:0] SIE_VIEW_MASK = 64'h0000_0000_0000_0222;
  localparam logic [63:0] SIP_VIEW_MASK = 64'h0000_0000_0000_0222;
`endif
  /* verilator lint_on UNUSEDPARAM */

  // The U-level counter addresses this profile implements, and the mcounteren/
  // scounteren bit each one is gated by ("Interrupt cause number i ... bit i"):
  // cycle = 0xC00 -> CY (bit 0), time = 0xC01 -> TM (bit 1), instret = 0xC02 ->
  // IR (bit 2).
  localparam logic [11:0] CSR_CYCLE     = 12'hC00;
  localparam logic [11:0] CSR_TIME      = 12'hC01;
  localparam logic [11:0] CSR_INSTRET   = 12'hC02;
  // Wave 13B-5: Machine custom RW CSR `mcfg_ztso` (0x7C1, adjacent to 0x7C0
  // `mfe_policy_q`). Bit [0] = `ztso_en_q` (reset 0 = RVWMO); bits [63:1] WARL 0.
  localparam logic [11:0] CSR_MCFG_ZTSO = 12'h7C1;
  // Wave 20A / Wave 22: Machine custom RW CSR `mcfg_mmu` (0x7C2):
  //   [0] hs_pg16k_en (legacy pg16k_en), [1] vs_pg16k_en, [2] g_pg16k_en,
  //   [3] pg16k_split_en (0 => all 3 mirror [0]), [4] hcfg_mmu_deleg.
  // Plus HS-mode `hcfg_mmu` (0x6C0), Smepmp `mseccfg` (0x747), Zkr `seed`
  // (0x015), Zicfiss `ssp` (0x011), and S-mode Chimera context CSRs (0x5C0..0x5C4).
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [11:0] CSR_MCFG_MMU       = 12'h7C2;
  localparam logic [11:0] CSR_MCFG_CHIMERA   = 12'h7C3;
  localparam logic [11:0] CSR_HCFG_MMU       = 12'h6C0;
  localparam logic [11:0] CSR_MSECCFG        = 12'h747;
  localparam logic [11:0] CSR_SEED           = 12'h015;
  localparam logic [11:0] CSR_SSP            = 12'h011;
  localparam logic [11:0] CSR_SCFG_CHIMERA   = 12'h5C0;
  localparam logic [11:0] CSR_SAUX6          = 12'h5C1;
  localparam logic [11:0] CSR_SLINMEM_BASE   = 12'h5C2;
  localparam logic [11:0] CSR_SLINMEM_LIMIT  = 12'h5C3;
  localparam logic [11:0] CSR_SSYS_INTERCEPT = 12'h5C4;
  // W4 v3.0 OS-Ready & Secure L2-UOC custom CSRs (zero collision with 0x5C0..0x5C4,
  // 0x6C0, 0x7C0..0x7C3, or unimplemented probe 0x7FF):
  localparam logic [11:0] CSR_HPTW_GUEST_FMT   = 12'h6C1; // H/M RW [1:0]
  // W4 v3.1 Multi-Radix MMU Descriptor CSRs (HS/M RW; V=1 -> EXC_VIRTUAL_INSN; U -> EXC_ILLEGAL_INSN; reset 0):
  //   0x6C2 hptw_cfg:    [2:0]=hptw_fmt_ext, [3]=x86_cr0_wp_dis (0=>WP=1),
  //                      [5:4]=arm_granule (0=4K,1=16K,2=64K), [6]=arm_ttbr1_en,
  //                      [7]=mem_attr_lut_en, [9:8]=guest_pmm_mode (0=RVA23,1=8b TBI,2=7b,3=16b),
  //                      [10]=tval_preserve_tag, [16:11]=arm_t0sz (0=>16),
  //                      [22:17]=arm_t1sz (0=>16), [39:24]=mem_attr_lut[15:0]
  //   0x6C3 hptw_ttbr1:  [43:0]=arm_ttbr1_ppn
  //   0x6C4 hptw_la_pwc: [31:0]=la_pwcl, [63:32]=la_pwch
  localparam logic [11:0] CSR_HPTW_CFG         = 12'h6C2;
  localparam logic [11:0] CSR_HPTW_TTBR1       = 12'h6C3;
  localparam logic [11:0] CSR_HPTW_LA_PWC      = 12'h6C4;
  localparam logic [11:0] CSR_SGUEST_BASE0     = 12'h5C5; // S/M RW 64b (FS / TPIDR_EL0)
  localparam logic [11:0] CSR_SGUEST_BASE1     = 12'h5C6; // S/M RW 64b (GS / TPIDR_EL1)
  localparam logic [11:0] CSR_SGUEST_BASE1_ALT = 12'h5C7; // S/M RW 64b (KERNEL_GS_BASE)
  localparam logic [11:0] CSR_ML2UOC_CFG       = 12'h7C4; // M-only RW [0]=en [1]=sticky lock
  localparam logic [11:0] CSR_ML2UOC_BASE      = 12'h7C5; // M-only RW 64b (4 KiB aligned)
  localparam logic [11:0] CSR_ML2UOC_MASK      = 12'h7C6; // M-only RW 64b
  localparam logic [11:0] CSR_ML2UOC_MAC_ERR   = 12'hFC0; // M-only RO 32b MAC err counter
  // W4 v4.0 User-mode CHIMERA.UEXIT fast-exit custom CSRs (U/S/M R/W, standard
  // U-mode custom range 0x800..0x8FF; gated under ENABLE_W22_CSRS):
  localparam logic [11:0] CSR_UCHIMERA_HANDLER    = 12'h800; // U/S/M RW 64b fast-exit target PC
  localparam logic [11:0] CSR_UCHIMERA_EXIT_PC    = 12'h801; // U/S/M RW 64b guest PC (preserves bit [0])
  localparam logic [11:0] CSR_UCHIMERA_EXIT_INFO  = 12'h802; // U/S/M RW 64b exit descriptor
  // W4 v3.1 Phase 4B: U -> U UOP_CALL_NATIVE / CHIMERA.RET saved mode & return PC
  localparam logic [11:0] CSR_UCHIMERA_SAVED_MODE = 12'h803; // U/S/M RW [7:0] saved mode_key
  localparam logic [11:0] CSR_UCHIMERA_RET_PC     = 12'h804; // U/S/M RW 64b saved return PC (preserves bit [0])
  // W4 v3.1 Unified Frontend: M-mode write-locked Slot-0 Hook CAM (0x7C8..0x7CA),
  // S/M Pack v3 Loader & Config (0x5C8..0x5CA), and S/M RO Telemetry (0xDC0..0xDC1)
  localparam logic [11:0] CSR_MHOOK_MASK_MATCH    = 12'h7C8; // M-only RW {match[31:0], mask[31:0]}
  localparam logic [11:0] CSR_MHOOK_CTRL          = 12'h7C9; // M-only RW [21:0] (bit 19=we, 20=sticky lock, 21=en)
  localparam logic [11:0] CSR_MHOOK_TARGET_PC     = 12'h7CA; // M-only RW 64b millicode fallback PC
  localparam logic [11:0] CSR_SCHIMERA_V31_CFG    = 12'h5C8; // S/M RW 64b (V=1 -> cause=22)
  localparam logic [11:0] CSR_SCHIMERA_V31_DATA0  = 12'h5C9; // S/M RW 64b (V=1 -> cause=22)
  localparam logic [11:0] CSR_SCHIMERA_V31_CMD    = 12'h5CA; // S/M RW 64b command strobe (V=1 -> cause=22)
  localparam logic [11:0] CSR_SCHIMERA_V31_STAT   = 12'hDC0; // S/M RO 64b telemetry (V=1 -> cause=22)
  localparam logic [11:0] CSR_SCHIMERA_V31_SMT_T1 = 12'hDC1; // S/M RO 64b SMT T1 counters (V=1 -> cause=22)
  // Wave 22 extra writable bits when ENABLE_W22_CSRS=1:
  //   menvcfg/henvcfg: ADUE(61) | SSE(3) | LPE(2)
  //   senvcfg:         SSE(3) | LPE(2)
  //   hgatp:           VMID[57:44]
  //   mstatus/sstatus: Zicfilp MPELP(41) | SPELP(23)
  localparam logic [63:0] MSTATUS_MPELP      = 64'h0000_0200_0000_0000;
  localparam logic [63:0] MSTATUS_SPELP      = 64'h0000_0000_0080_0000;
  localparam logic [63:0] W22_MSTATUS_EXTRA  = ENABLE_W22_CSRS ? (MSTATUS_MPELP | MSTATUS_SPELP) : 64'd0;
  localparam logic [63:0] W22_SSTATUS_EXTRA  = ENABLE_W22_CSRS ? MSTATUS_SPELP : 64'd0;
  localparam logic [63:0] SSTATUS_FIELDS_EFF = SSTATUS_FIELDS | W22_SSTATUS_EXTRA;
  localparam logic [63:0] W22_MENVCFG_EXTRA  = ENABLE_W22_CSRS ? 64'h2000_0000_0000_000C : 64'd0;
  localparam logic [63:0] W22_HENVCFG_EXTRA  = ENABLE_W22_CSRS ? 64'h2000_0000_0000_000C : 64'd0;
  localparam logic [63:0] W22_SENVCFG_EXTRA  = ENABLE_W22_CSRS ? 64'h0000_0000_0000_000C : 64'd0;
  localparam logic [63:0] W22_HGATP_EXTRA    = ENABLE_W22_CSRS ? 64'h03FF_F000_0000_0000 : 64'd0;
  localparam logic [63:0] W22_EDELEG_EXTRA   = ENABLE_W22_CSRS ? 64'h0000_0000_0004_0000 : 64'd0;
  /* verilator lint_on UNUSEDPARAM */

  function automatic logic [1:0] canonical_pmm(input logic [1:0] pmm);
`ifdef MOSAIC_CSR_MUTANT_PMM_NO_WARL
    return pmm;
`else
    if (pmm == 2'b10) begin
      return 2'b10;
    end else if (PMM_PMLEN16_EN && (pmm == 2'b11)) begin
      return 2'b11;
    end else begin
      return 2'b00;
    end
`endif
  endfunction

  function automatic logic [63:0] canonical_envcfg(input logic [63:0] value_);
    logic [63:0] result_;
    result_ = value_;
    result_[33:32] = canonical_pmm(value_[33:32]);
    if (value_[5:4] == 2'b10) result_[5:4] = 2'b00;
    return result_;
  endfunction

  // ------------------------------------------------------------------- state
  //
  // mstatus.MPP is read-only 3 in this profile: bits 12:11 are absent from the
  // generated write mask and the reset value has them set. That is the correct
  // encoding of "the only privilege mode this profile implements is M", and the
  // trap and MRET paths below write M into the field anyway so the rule "MPP
  // becomes the previous/next privilege" is visible in the hardware rather than
  // implied by a constant.
  logic [63:0] mstatus_q;
  logic [63:0] mie_q;
  logic [63:0] mtvec_q;
  logic [63:0] mscratch_q;
  logic [63:0] mepc_q;
  logic [63:0] mcause_q;
  logic [63:0] mtval_q;
  logic [63:0] mcycle_q;
  logic [63:0] minstret_q;
  logic        ztso_en_q;
  logic        ztso_en_d;
  logic        pg16k_en_q;
  logic        pg16k_en_d;
  logic        vs_pg16k_en_q, vs_pg16k_en_d;
  logic        g_pg16k_en_q, g_pg16k_en_d;
  logic        pg16k_split_en_q, pg16k_split_en_d;
  logic        hcfg_mmu_deleg_q, hcfg_mmu_deleg_d;
  // Smepmp `mseccfg` (0x747): {MLPE=bit10, SSEED=bit9, USEED=bit8, RLB=bit2, MMWP=bit1, MML=bit0}
  logic [63:0] mseccfg_q, mseccfg_d;
  // Zkr `seed` (0x015) internal 16-bit Galois LFSR conditioned with entropy_seed_i
  logic [15:0] seed_lfsr_q, seed_lfsr_d;
  // S-mode Chimera context-switch CSRs (0x5C0..0x5C4) + M-mode monotonic Chimera lock (0x7C3)
  // scfg_chimera[15:0]: [13:0] legacy/v4.0 + [14]=v31_partition_en + [15]=v31_d3_fuse_dis
  logic [15:0] scfg_chimera_q, scfg_chimera_d;
  logic [1:0]  mchimera_cfg_lock_q, mchimera_cfg_lock_d;
  logic [63:0] slinmem_base_q, slinmem_base_d;
  logic [63:0] slinmem_limit_q, slinmem_limit_d;
  logic [63:0] ssys_intercept_q, ssys_intercept_d;
  // W4 v3.0 OS-Ready & Secure L2-UOC CSR state
  logic [1:0]  hptw_guest_fmt_q, hptw_guest_fmt_d;
  // W4 v3.1 Multi-Radix MMU Descriptor CSR state (reset 0)
  logic [39:0] hptw_cfg_q, hptw_cfg_d;
  logic [43:0] hptw_ttbr1_q, hptw_ttbr1_d;
  logic [63:0] hptw_la_pwc_q, hptw_la_pwc_d;
  logic [63:0] sguest_base0_q, sguest_base0_d;
  logic [63:0] sguest_base1_q, sguest_base1_d;
  logic [63:0] sguest_base1_alt_q, sguest_base1_alt_d;
  logic [1:0]  ml2uoc_cfg_q, ml2uoc_cfg_d;
  logic [63:0] ml2uoc_base_q, ml2uoc_base_d;
  logic [63:0] ml2uoc_mask_q, ml2uoc_mask_d;
  // W4 v4.0 User-mode CHIMERA.UEXIT & v3.1 Phase 4B CALL_NATIVE/RET CSR state
  logic [63:0] uchimera_handler_q, uchimera_handler_d;
  logic [63:0] uchimera_exit_pc_q, uchimera_exit_pc_d;
  logic [63:0] uchimera_exit_info_q, uchimera_exit_info_d;
  logic [7:0]  uchimera_saved_mode_q, uchimera_saved_mode_d;
  logic [63:0] uchimera_ret_pc_q, uchimera_ret_pc_d;
  // W4 v3.1 Unified Frontend & Slot-0 Hook CAM CSR state
  logic [63:0] mhook_mask_match_q, mhook_mask_match_d;
  logic [21:0] mhook_ctrl_q, mhook_ctrl_d;
  logic        mhook_we_pulse_q;
  logic [63:0] mhook_target_pc_q, mhook_target_pc_d;
  logic [63:0] v31_cfg_q, v31_cfg_d;
  logic [63:0] v31_data0_q, v31_data0_d;
  logic [63:0] v31_cmd_q, v31_cmd_d;

  // The implemented Zihpm counters (I-076). Five events already have a pulse in
  // mosaic_core.sv and a row in the PMU mapping, so hpmcounter3..7 are real
  // counters; hpmcounter8..31 have no event source and stay the ISA's read-only
  // zero shadow (the read mux's `default`). config/pmu/p1.json records the
  // mapping and the reason for each counter's number. A profile with no
  // hpmcounter row declares no MOSAIC_CSR_HAS_HPM and compiles this out.
  `ifdef MOSAIC_CSR_HAS_HPM
  logic [63:0] hpmcounter3_q;
  logic [63:0] hpmcounter4_q;
  logic [63:0] hpmcounter5_q;
  logic [63:0] hpmcounter6_q;
  logic [63:0] hpmcounter7_q;
  `endif
  `ifndef MOSAIC_CSR_HAS_HPM
    // No hpmcounter row in this profile: the port exists so the wrapper and the
    // core can present it unconditionally, and it has no counter to advance.
    // verilator lint_off UNUSED
    logic [4:0] unused_cnt_hpm;
    assign unused_cnt_hpm = cnt_hpm_i;
    // verilator lint_on UNUSED
  `endif
  // F/D (I-050): the FP control state, one register. fcsr = {frm[7:5],
  // fflags[4:0]}; fflags (0x001) and frm (0x002) are views of the same storage,
  // exactly as sstatus is a view of mstatus, so the three addresses cannot
  // disagree. Only the low 8 bits carry state.
  logic [7:0]  fcsr_q;
  logic [7:0]  fcsr_d;

  logic [63:0] mstatus_d;
  logic [63:0] mie_d;
  logic [63:0] mtvec_d;
  logic [63:0] mscratch_d;
  logic [63:0] mepc_d;
  logic [63:0] mcause_d;
  logic [63:0] mtval_d;
  logic [63:0] mcycle_d;
  logic [63:0] minstret_d;

  // --------------------------------------------- the supervisor state (I-044)
  //
  // sstatus, sie and sip are deliberately absent: they are views of mstatus and
  // of mie/mip, and a register of their own would be a second copy of a bit that
  // already has an owner. What does live here is the state the supervisor
  // controller would own if it existed, which is the trap frame and the
  // configuration registers with no M-mode equivalent.
  // The delegation registers exist in every profile: they are M-mode registers
  // whose every bit is WARL, and a profile with no less-privileged mode gives
  // them a write mask of 0 rather than removing them (a write is still accepted
  // and canonicalises to zero, so the register is not a trap).
  logic [63:0] medeleg_q;
  logic [63:0] mideleg_q;
  logic [63:0] mcounteren_q;

  logic [63:0] medeleg_d;
  logic [63:0] mideleg_d;
  logic [63:0] mcounteren_d;

  // -------------------------------------- RVA23 S timers/counters (I-093)
  //
  // Sstc: menvcfg.STCE (bit 63) and the supervisor timer compare. stimecmp is
  // storage, not a latch: STIP is the level `time >= stimecmp` for as long as
  // that holds, and writing stimecmp above `time` clears it
  // (src/priv/supervisor.adoc norm:mip_sip_stip_op).
  logic irq_imminent_c;
  `ifdef MOSAIC_CSR_HAS_STIMECMP
    logic [63:0] menvcfg_q;
    logic [63:0] menvcfg_d;
    logic [63:0] stimecmp_q;
    logic [63:0] stimecmp_d;
    // "when the tm bit in the mcounteren register is clear, attempts to access
    // the stimecmp or vstimecmp register while executing in a mode less
    // privileged than M will cause an illegal-instruction exception"
    // (src/priv/machine.adoc norm:mcounteren_tm_clr), and an S-mode access is
    // illegal while menvcfg.STCE is zero (norm:menvcfg_stce_zero_op).
    logic        stimecmp_pending_c;
  `endif
  // Sscofpmf: the event selectors of the four implemented counters, the sticky
  // overflow status each owns, and the overflow/request detection. The counter
  // storage is the same `hpmcounter3..7_q` the Zihpm shadows read; the writable
  // mhpmcounter3..7 addresses are a second view of it, exactly as cycle is a
  // read-only view of mcycle.
  `ifdef MOSAIC_CSR_HAS_SSCOFPMF
    logic [63:0] mhpmevent3_q;
    logic [63:0] mhpmevent4_q;
    logic [63:0] mhpmevent5_q;
    logic [63:0] mhpmevent6_q;
    logic [63:0] mhpmevent7_q;
    logic [63:0] mhpmevent3_d;
    logic [63:0] mhpmevent4_d;
    logic [63:0] mhpmevent5_d;
    logic [63:0] mhpmevent6_d;
    logic [63:0] mhpmevent7_d;
    logic [4:0]  hpm_inc_c;      // event pulse after the xINH filter
    logic [4:0]  hpm_ovf_c;      // this edge's unsigned overflow, per counter
    logic [31:0] scountovf_c;    // the OF shadows before the mcounteren gate
    logic [31:0] scountovf_view;
    logic        lcofi_req_c;
    `ifdef MOSAIC_CSR_HAS_HPM
      logic [63:0] hpmcounter3_d;
      logic [63:0] hpmcounter4_d;
      logic [63:0] hpmcounter5_d;
      logic [63:0] hpmcounter6_d;
      logic [63:0] hpmcounter7_d;
    `endif
  `endif

  `ifdef MOSAIC_CSR_HAS_S
    logic [63:0] stvec_q;
    logic [63:0] sscratch_q;
    logic [63:0] sepc_q;
    logic [63:0] scause_q;
    logic [63:0] stval_q;
    logic [63:0] satp_q;
    logic [63:0] senvcfg_q;
    logic [63:0] scounteren_q;

    logic [63:0] stvec_d;
    logic [63:0] sscratch_d;
    logic [63:0] sepc_d;
    logic [63:0] scause_d;
    logic [63:0] stval_d;
    logic [63:0] satp_d;
    logic [63:0] senvcfg_d;
    logic [63:0] scounteren_d;
  `endif

  // ------------------------------------------- the hypervisor block (H)
  //
  // The H extension's HS-level and VS-level CSRs, plus the virtualization mode
  // V. V is real state now: a trap into HS/M clears it, a trap into VS keeps it,
  // MRET takes it from mstatus.MPV, and SRET takes it from hstatus.SPV
  // (src/hypervisor.tex L309-L319, L2175-L2180, L3546-L3566). In V=1 the VS CSRs
  // substitute for the corresponding supervisor CSRs, so a read of satp returns
  // vsatp and a write of sstatus lands in vsstatus (L109 and the per-register
  // clauses). The values, the field positions and the software access rules come
  // from config/csr/hypervisor.json through the generated package; written here
  // are the storage, the alias mux, and the three registers whose behaviour is
  // not a mask: hgatp and vsatp (WARL over {Bare, Sv39x4}/{Bare, Sv39}, the mode
  // parity of Shgatpa/Shvsatpa) and the trap-entry hardware writes.
  //
  // There is no second answer to "what is hstatus": no other module stores a
  // hypervisor register. hgeip is read-only zero (GEILEN=0) and hgeie writes
  // canonicalise to zero, so neither needs storage -- their read views are
  // constants. HIP is a view of injected VS interrupts OR the virtual timer,
  // never separate pending storage that could disagree with those sources.
  `ifdef MOSAIC_CSR_HAS_H
    // Field positions, from the RV64 figures the clauses cite: hstatus
    // (src/hypervisor.tex L196-L232) GVA = bit 6, SPV = bit 7, SPVP = bit 8;
    // vsstatus (same layout as sstatus) SIE = bit 1, SPIE = bit 5, SPP = bit 8;
    // mstatus MPV = bit 39, GVA = bit 38 (src/hypervisor.tex L2175-L2188). The
    // read/write *masks* still come from the generated table; these constants
    // are the bits trap entry, MRET and SRET write by hardware, which no
    // software mask can express.
    localparam logic [63:0] HSTATUS_GVA  = 64'h0000_0000_0000_0040;
    localparam logic [63:0] HSTATUS_SPV  = 64'h0000_0000_0000_0080;
    localparam logic [63:0] HSTATUS_SPVP = 64'h0000_0000_0000_0100;
    localparam logic [63:0] VSSTATUS_SIE  = 64'h0000_0000_0000_0002;
    localparam logic [63:0] VSSTATUS_SPIE = 64'h0000_0000_0000_0020;
    localparam logic [63:0] VSSTATUS_SPP  = 64'h0000_0000_0000_0100;
    localparam logic [63:0] MSTATUS_MPV   = 64'h0000_0080_0000_0000;
    localparam logic [63:0] MSTATUS_GVA   = 64'h0000_0040_0000_0000;
    // The hstatus fields VTVM (bit 20), VTW (bit 21) and VTSR (bit 22) are the
    // VS-mode analogues of mstatus's TVM/TW/TSR and select virtual instruction
    // exceptions (src/hypervisor.tex L270-L282). The core reads them from
    // `o_hstatus_o`; the masks are named here for the traps the core raises.

    logic [63:0] hstatus_q,    hstatus_d;
    logic [63:0] hedeleg_q,    hedeleg_d;
    logic [63:0] hideleg_q,    hideleg_d;
    logic [63:0] hie_q,        hie_d;
    logic [63:0] hvip_q,       hvip_d;
    logic [63:0] hcounteren_q, hcounteren_d;
    logic [63:0] htimedelta_q, htimedelta_d;
    `ifdef MOSAIC_CSR_HAS_STIMECMP
      logic [63:0] henvcfg_q, henvcfg_d;
      logic [63:0] vstimecmp_q, vstimecmp_d;
      logic [63:0] henvcfg_view, henvcfg_mgate, vstime_c;
      logic vstimecmp_pending_c;
      // The fields menvcfg hierarchically zeroes: STCE
      // (machine.adoc norm:menvcfg_stce_zero_op), PBMTE
      // (norm:menvcfg_pbmte_henvcfg_pbmte_rdonly0) and ADUE
      // (norm:menvcfg_adue_henvcfg_adue_rdonly0). Every other henvcfg field --
      // the CBO enables, PMM and FIOM -- is not read-zeroed by menvcfg:
      // menvcfg decides HS-qualification for the CBO instructions, and the
      // guest's own bit is the guest's. The read path, the write path, the timer
      // consumer and mosaic_h_exec all consume this one gate.
      assign henvcfg_mgate = {menvcfg_q[63], menvcfg_q[62], menvcfg_q[61],
                              {61{1'b1}}};
      assign henvcfg_view = henvcfg_q & henvcfg_mgate;
      `ifdef MOSAIC_CSR_MUTANT_VSTIMECMP_IGNORE_OFFSET
        assign vstime_c = mtime_i;
      `else
        assign vstime_c = mtime_i + htimedelta_q;
      `endif
      `ifdef MOSAIC_CSR_MUTANT_VSTIMECMP_IGNORE_HGATE
        assign vstimecmp_pending_c = menvcfg_q[63] && (vstime_c >= vstimecmp_q);
      `elsif MOSAIC_CSR_MUTANT_VSTIMECMP_SIGNED_COMPARE
        assign vstimecmp_pending_c = henvcfg_view[63] &&
                                    ($signed(vstime_c) >= $signed(vstimecmp_q));
      `else
        assign vstimecmp_pending_c = henvcfg_view[63] && (vstime_c >= vstimecmp_q);
      `endif
    `endif
    logic [63:0] htval_q,      htval_d;
    logic [63:0] htinst_q,     htinst_d;
    logic [63:0] mtinst_q, mtinst_d, mtval2_q, mtval2_d;
    logic [63:0] hgatp_q,      hgatp_d;
    logic [63:0] vsstatus_q,   vsstatus_d;
    logic [63:0] vstvec_q,     vstvec_d;
    logic [63:0] vsscratch_q,  vsscratch_d;
    logic [63:0] vsepc_q,      vsepc_d;
    logic [63:0] vscause_q,    vscause_d;
    logic [63:0] vstval_q,     vstval_d;
    logic [63:0] vsatp_q,      vsatp_d;

    // HIP combines software injection with the level-sensitive virtual timer.
    // HVIP remains raw software storage, independent of the automatic source.
    logic [63:0] hip_view;
    `ifdef MOSAIC_CSR_HAS_STIMECMP
      `ifdef MOSAIC_CSR_MUTANT_VSTIMECMP_MANUAL_CLOBBER
        assign hip_view = (hvip_q & 64'h0000_0000_0000_0404) |
                          {57'd0, (henvcfg_view[63] ? vstimecmp_pending_c : hvip_q[6]), 6'd0};
      `else
        assign hip_view = (hvip_q & 64'h0000_0000_0000_0444) |
                          {57'd0, vstimecmp_pending_c, 6'd0};
      `endif
    `else
      assign hip_view = hvip_q & 64'h0000_0000_0000_0444;
    `endif

    // The mideleg bits the hypervisor extension makes read-only one. "When the
    // hypervisor extension is implemented, bits 10, 6, and 2 of mideleg
    // (corresponding to the standard VS-level interrupts) are each read-only
    // one ... VS-level interrupts and guest external interrupts are always
    // delegated past M-mode to HS-mode" (src/hypervisor.tex L2263-L2271). They
    // are not a second copy of a configured number: the derivation in
    // tools/gen_manifest.py (`HYPERVISOR_MIDELEG_BITS`, keyed on the profile's
    // own H CSR table) puts the ones in MOSAIC_CSR_RESET_MIDELEG and keeps the
    // bits out of MOSAIC_CSR_WMASK_MIDELEG, so the read view, the reset and the
    // write canonicalisation agree from one build. No RTL constant names them.

    // The VS-level supervisor causes (SEIP/STIP/SSIP = 9/5/1) that alias the
    // hypervisor causes (VSEIP/VSTIP/VSSIP = 10/6/2): "When bit 10 of hideleg is
    // zero, vsip.SEIP and vsie.SEIE are read-only zeros. Else, vsip.SEIP and
    // vsie.SEIE are aliases of hip.VSEIP and hie.VSEIE" (src/hypervisor.tex
    // L1585-L1598), and likewise for 6->5 and 2->1. vsip and vsie are therefore
    // *views*, not storage: a guest's `csrr sie` reads hie through this view, and
    // its `csrw sie` lands in hie, which is what makes a VS-level interrupt
    // enabled by the guest actually delivered. A separate vsip/vsie register
    // could disagree with hip/hie, and did: this block stored them with their
    // own masks (VSIE 0x22, VSIP 0x2) while a delivering machine must alias the
    // three VS bits.
    localparam int unsigned VS_BIT_SEIP = 9;
    localparam int unsigned VS_BIT_STIP = 5;
    localparam int unsigned VS_BIT_SSIP = 1;
    logic [63:0] vsip_view;
    logic [63:0] vsie_view;
`ifdef MOSAIC_CSR_MUTANT_VSIE_NO_ALIAS
    // NEGATIVE CONTROL (CASE=hypervisor.csr_block, phase vs): the alias is
    // dropped -- vsie/vsip expose the supervisor bit positions directly as if
    // they were storage, so the hideleg mapping does not appear. The phase's
    // "vsie aliases hie..." check names it.
    assign vsip_view = hip_view & 64'h0000_0000_0000_0222;
    assign vsie_view = hie_q & 64'h0000_0000_0000_0222;
`else
    always_comb begin
      vsip_view = 64'd0;
      vsip_view[VS_BIT_SEIP] = hideleg_q[10] & hip_view[10];
      vsip_view[VS_BIT_STIP] = hideleg_q[6]  & hip_view[6];
      vsip_view[VS_BIT_SSIP] = hideleg_q[2]  & hip_view[2];
      vsie_view = 64'd0;
      vsie_view[VS_BIT_SEIP] = hideleg_q[10] & hie_q[10];
      vsie_view[VS_BIT_STIP] = hideleg_q[6]  & hie_q[6];
      vsie_view[VS_BIT_SSIP] = hideleg_q[2]  & hie_q[2];
    end
`endif
  `endif

  // ------------------------------------- the state-enable block (Ssstateen)
  //
  // mstateen0..3, sstateen0..3 and hstateen0..3 from config/csr/stateen.json.
  // The registers are storage for the few writable bits that gate state this
  // machine implements: mstateen0.ENVCFG (bit 62) gates senvcfg, and bit 63 of
  // each mstateen (mstateen0's bit 63 is SE0) gates the matching sstateen and
  // hstateen CSRs. Every other standard bit controls state the hart does not
  // implement and is read-only zero, so only these six registers need storage;
  // sstateen0..3 are 32-bit read-only-zero registers whose read view is the
  // read mux's `default` and whose access is still gated.
  //
  // norm:mstateen_lower_priv_roz (smstateen.adoc L141-L143) makes every hstateen
  // bit read-only zero while the matching mstateen bit is zero, so the read view
  // of hstateenN is hstateenN_q & mstateenN_q and its write operand is masked
  // the same way. mstateen resets to zero (norm:mstateen_zero_initialization
  // L153), so hstateen is unreadable and unwritable until machine software sets
  // the matching mstateen bit -- which is the order the usage note (L319-L330)
  // describes.
  `ifdef MOSAIC_CSR_HAS_STATEEN
    logic [63:0] mstateen0_q, mstateen0_d;
    logic [63:0] mstateen1_q, mstateen1_d;
    logic [63:0] mstateen2_q, mstateen2_d;
    logic [63:0] mstateen3_q, mstateen3_d;
    logic [63:0] hstateen0_q, hstateen0_d;
    logic [63:0] hstateen1_q, hstateen1_d;
    logic [63:0] hstateen2_q, hstateen2_d;
    logic [63:0] hstateen3_q, hstateen3_d;

    // The hstateen read views: a bit whose mstateen counterpart is zero reads
    // back zero, per norm:mstateen_lower_priv_roz.
    logic [63:0] hstateen0_view, hstateen1_view, hstateen2_view, hstateen3_view;
    assign hstateen0_view = hstateen0_q & mstateen0_q;
    assign hstateen1_view = hstateen1_q & mstateen1_q;
    assign hstateen2_view = hstateen2_q & mstateen2_q;
    assign hstateen3_view = hstateen3_q & mstateen3_q;
  `endif

  // The architectural privilege mode. Two bits, with the encoding the
  // specification uses in mstatus.MPP/SPP: 0 = U, 1 = S, 3 = M.
  logic [1:0]  priv_q;
  logic [1:0]  priv_d;

  // The virtualization mode V (I-093/M53). It is not a field of any CSR: it is
  // the hart's mode state, alongside `priv_q`, and this file is its only owner.
  // "When V=1, the VS CSRs substitute for the corresponding supervisor CSRs"
  // (src/hypervisor.tex L109; vsstatus L1295, vsip/vsie L1480, vstvec L1605,
  // vsscratch L1635, vsepc L1663, vscause L1694, vstval L1727, vsatp L1759),
  // and V is set by trap entry (cleared on a trap to M/HS, kept on a trap to
  // VS), by MRET (V <- MPV unless MPP=3, L2175-L2180) and by SRET (V <- SPV
  // when V=0, L309-L314; left at 1 for an SRET in VS-mode, L3554-L3566).
  logic        v_q;
  logic        v_d;

  // ------------------------------------------------------------------ decode
  //
  // One decode answers both port questions: is the address implemented at all
  // (read legality) and does its access mode permit a write (write legality).
  // `wr_legal` is the generated access mode, not a list written here, so a CSR
  // the table marks read-only cannot become writable by editing this file.
  logic addr_impl;
  logic wr_legal;
  // Declared here because the address-decode block below reads it before the
  // counter-gate block that drives it; slang rejects a use before the
  // declaration, and moving the driving assign up would separate it from the
  // gate rule it belongs to.
  logic csr_is_hpm;

  // PMP CSR selection: base + span from the generated config package, so a
  // profile with no PMP entries (MOSAIC_PMP_ENTRIES == 0) selects nothing and
  // every PMP number stays an illegal instruction there.
  logic [11:0] pmp_cfg_off_c;
  logic [11:0] pmp_addr_off_c;
  logic        pmp_cfg_sel_c;
  logic        pmp_addr_sel_c;

  always_comb begin
    pmp_cfg_off_c  = csr_addr_i - mosaic_cfg_pkg::MOSAIC_PMPCFG_ADDR_BASE;
    pmp_addr_off_c = csr_addr_i - mosaic_cfg_pkg::MOSAIC_PMPADDR_ADDR_BASE;
    pmp_cfg_sel_c  = (mosaic_cfg_pkg::MOSAIC_PMP_ENTRIES != 0) && (csr_addr_i[0] == 1'b0) &&
                     (csr_addr_i >= mosaic_cfg_pkg::MOSAIC_PMPCFG_ADDR_BASE) &&
                     (pmp_cfg_off_c < 12'(2 * mosaic_cfg_pkg::MOSAIC_PMP_CFG_COUNT));
    pmp_addr_sel_c = (mosaic_cfg_pkg::MOSAIC_PMP_ENTRIES != 0) &&
                     (csr_addr_i >= mosaic_cfg_pkg::MOSAIC_PMPADDR_ADDR_BASE) &&
                     (pmp_addr_off_c < 12'(mosaic_cfg_pkg::MOSAIC_PMP_ENTRIES));
  end

  assign pmp_sel_o = pmp_cfg_sel_c | pmp_addr_sel_c;

  always_comb begin
    addr_impl = 1'b1;
    wr_legal  = 1'b0;
    case (csr_addr_i)
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_FFLAGS:     wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_FFLAGS;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_FRM:        wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_FRM;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_FCSR:       wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_FCSR;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATUS:    wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MSTATUS;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MISA:       wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MISA;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MEDELEG:    wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MEDELEG;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MIDELEG:    wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MIDELEG;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MIE:        wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MIE;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MTVEC:      wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MTVEC;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MCOUNTEREN: wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MCOUNTEREN;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSCRATCH:   wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MSCRATCH;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MEPC:       wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MEPC;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MCAUSE:     wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MCAUSE;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MTVAL:      wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MTVAL;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MIP:        wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MIP;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MVENDORID:  wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MVENDORID;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MARCHID:    wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MARCHID;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MIMPID:     wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MIMPID;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHARTID:    wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MHARTID;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MCYCLE:     wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MCYCLE;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MINSTRET:   wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MINSTRET;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_CYCLE:      wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_CYCLE;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_TIME:       wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_TIME;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_INSTRET:    wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_INSTRET;
      default:                    addr_impl = 1'b0;
    endcase

    // The supervisor registers. They come from a second table that only the
    // profiles with S-mode load, so the addresses exist in every profile that
    // has them and this arm is compiled out of the ones that do not. An address
    // this arm matches is *implemented*, and it has to say so: the first table's
    // `default` above already declared every address it does not name
    // unimplemented, so an arm that raised only the write legality would leave
    // every supervisor CSR looking unimplemented. That is not a hypothetical --
    // CASE=privilege.permission_matrix found it, as a `csrw scounteren` from
    // M-mode raising the illegal-instruction exception at reset.
    `ifdef MOSAIC_CSR_HAS_S
      case (csr_addr_i)
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSTATUS:    begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SSTATUS; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SIE:        begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SIE; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SIP:        begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SIP; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_STVEC:      begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_STVEC; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SCOUNTEREN: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SCOUNTEREN; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SENVCFG:    begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SENVCFG; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSCRATCH:   begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SSCRATCH; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SEPC:       begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SEPC; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SCAUSE:     begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SCAUSE; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_STVAL:      begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_STVAL; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SATP:       begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SATP; end
        default: ;
      endcase
    `endif

    // PMP registers are read/write M-mode registers.
    if (pmp_sel_o) addr_impl = 1'b1;
    if (pmp_sel_o) wr_legal  = 1'b1;

    // The Zihpm counter shadows: implemented, read-only zero. `wr_legal` stays 0
    // because the address itself encodes read-only (csr[11:10] == 2'b11), and the
    // value is the read mux's `default` arm; what has to be said here is only
    // that the address is implemented, i.e. that a read answers 0 instead of
    // raising an illegal instruction.
    if (csr_is_hpm) addr_impl = 1'b1;

    // RVA23 S timers/counters (I-093). These addresses come from the profile's
    // own table, so a profile that does not load it compiles the arms out. The
    // writable mhpmcounter3..7 addresses are the M-mode view of the same
    // storage the read-only hpmcounter shadows expose; their write legality is
    // the table's (rw), and the per-address privilege rule below still applies.
    `ifdef MOSAIC_CSR_HAS_STIMECMP
      case (csr_addr_i)
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MENVCFG:  begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MENVCFG; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_STIMECMP: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_STIMECMP; end
        default: ;
      endcase
    `endif

    // The hypervisor registers (config/csr/hypervisor.json, mode H). They are
    // reached from M-mode and from HS-mode -- the S-mode this machine executes
    // when H is present -- and from nowhere else; the effective privilege
    // mapping below is what lets HS-mode through. hgeip is read-only zero in the
    // address map (csr[11:10] = 11), so its arm sets addr_impl alone and leaves
    // `wr_legal` at 0: the read must answer 0 instead of raising.
    `ifdef MOSAIC_CSR_HAS_H
      case (csr_addr_i)
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MTINST: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MTINST; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MTVAL2: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MTVAL2; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATUS:    begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HSTATUS; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HEDELEG:    begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HEDELEG; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HIDELEG:    begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HIDELEG; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HIE:        begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HIE; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HTIMEDELTA: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HTIMEDELTA; end
        `ifdef MOSAIC_CSR_HAS_STIMECMP
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HENVCFG:   begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HENVCFG; end
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSTIMECMP: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_VSTIMECMP; end
        `endif
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HCOUNTEREN: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HCOUNTEREN; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HGEIE:      begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HGEIE; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HTVAL:      begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HTVAL; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HTINST:     begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HTINST; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HGATP:      begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HGATP; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HVIP:       begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HVIP; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HIP:        begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HIP; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HGEIP:      begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HGEIP; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSSTATUS:   begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_VSSTATUS; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSIE:       begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_VSIE; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSIP:       begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_VSIP; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSTVEC:     begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_VSTVEC; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSSCRATCH:  begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_VSSCRATCH; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSEPC:      begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_VSEPC; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSCAUSE:    begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_VSCAUSE; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSTVAL:     begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_VSTVAL; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSATP:      begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_VSATP; end
        default: ;
      endcase
    `endif

    // The state-enable block (config/csr/stateen.json, Ssstateen). The addresses
    // exist only in a profile that declares them: a profile without the table
    // compiles this arm out and every stateen address stays the first table's
    // `default` -- an illegal instruction, not a silently readable zero.
    `ifdef MOSAIC_CSR_HAS_STATEEN
      case (csr_addr_i)
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATEEN0: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MSTATEEN0; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATEEN1: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MSTATEEN1; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATEEN2: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MSTATEEN2; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATEEN3: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MSTATEEN3; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSTATEEN0: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SSTATEEN0; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSTATEEN1: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SSTATEEN1; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSTATEEN2: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SSTATEEN2; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSTATEEN3: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SSTATEEN3; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN0: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HSTATEEN0; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN1: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HSTATEEN1; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN2: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HSTATEEN2; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN3: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_HSTATEEN3; end
        default: ;
      endcase
    `endif
    `ifdef MOSAIC_CSR_HAS_SSCOFPMF
      case (csr_addr_i)
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_SCOUNTOVF:  begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_SCOUNTOVF; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT3: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MHPMEVENT3; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT4: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MHPMEVENT4; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT5: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MHPMEVENT5; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT6: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MHPMEVENT6; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT7: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MHPMEVENT7; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER3: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MHPMCOUNTER3; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER4: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MHPMCOUNTER4; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER5: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MHPMCOUNTER5; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER6: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MHPMCOUNTER6; end
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER7: begin addr_impl = 1'b1; wr_legal = mosaic_csr_pkg::MOSAIC_CSR_WRITE_LEGAL_MHPMCOUNTER7; end
        default: begin
          // norm:mhpmcounter_mhpmevent_rdonly0: counters 8..31 and their event
          // selectors are WARL read-only-zero registers in M-mode.
          if ((csr_addr_i >= 12'h328 && csr_addr_i <= 12'h33f) ||
              (csr_addr_i >= 12'hb08 && csr_addr_i <= 12'hb1f)) begin
            addr_impl = 1'b1;
            wr_legal  = 1'b1;
          end
        end
      endcase
    `endif

    // Wave 13B-5: per-hart Ztso control CSR (`mcfg_ztso`, 0x7C1, M-mode RW).
    if (csr_addr_i == CSR_MCFG_ZTSO) begin
      addr_impl = 1'b1;
      wr_legal  = 1'b1;
    end
    // Wave 25 R16: M-mode reset-sticky monotonic Chimera config lock (`mcfg_chimera`, 0x7C3).
    if (ENABLE_W22_CSRS && (csr_addr_i == CSR_MCFG_CHIMERA)) begin
      addr_impl = 1'b1;
      wr_legal  = 1'b1;
    end
    // W4 v3.0: M-mode-only Secure L2-UOC configuration (0x7C4..0x7C6 RW) & MAC err counter (0xFC0 RO).
    if (ENABLE_W22_CSRS &&
        ((csr_addr_i == CSR_ML2UOC_CFG) ||
         (csr_addr_i == CSR_ML2UOC_BASE) ||
         (csr_addr_i == CSR_ML2UOC_MASK))) begin
      addr_impl = 1'b1;
      wr_legal  = 1'b1;
    end
    if (ENABLE_W22_CSRS && (csr_addr_i == CSR_ML2UOC_MAC_ERR)) begin
      addr_impl = 1'b1;
      wr_legal  = 1'b0;
    end
    // W4 v3.1: M-mode write-locked Slot-0 Hook CAM CSRs (0x7C8..0x7CA, M-only RW).
    if (ENABLE_W22_CSRS &&
        ((csr_addr_i == CSR_MHOOK_MASK_MATCH) ||
         (csr_addr_i == CSR_MHOOK_CTRL) ||
         (csr_addr_i == CSR_MHOOK_TARGET_PC))) begin
      addr_impl = 1'b1;
      wr_legal  = 1'b1;
    end
    `ifdef MOSAIC_CSR_HAS_S
      // Wave 20A / Wave 22: per-hart MMU granule control CSR (`mcfg_mmu`, 0x7C2,
      // M-mode RW, present only when S-mode/MMU is configured and ENABLE_PG16K=1).
      if (ENABLE_PG16K && (csr_addr_i == CSR_MCFG_MMU)) begin
        addr_impl = 1'b1;
        wr_legal  = 1'b1;
      end
      // Wave 22 + W4 v3.0: S-mode Chimera context-switch & guest TLS/segment CSRs (0x5C0..0x5C7)
      if (ENABLE_W22_CSRS &&
          ((csr_addr_i == CSR_SCFG_CHIMERA) ||
           (csr_addr_i == CSR_SAUX6) ||
           (csr_addr_i == CSR_SLINMEM_BASE) ||
           (csr_addr_i == CSR_SLINMEM_LIMIT) ||
           (csr_addr_i == CSR_SSYS_INTERCEPT) ||
           (csr_addr_i == CSR_SGUEST_BASE0) ||
           (csr_addr_i == CSR_SGUEST_BASE1) ||
           (csr_addr_i == CSR_SGUEST_BASE1_ALT) ||
           (csr_addr_i == CSR_SCHIMERA_V31_CFG) ||
           (csr_addr_i == CSR_SCHIMERA_V31_DATA0) ||
           (csr_addr_i == CSR_SCHIMERA_V31_CMD))) begin
        addr_impl = 1'b1;
        wr_legal  = 1'b1;
      end
      if (ENABLE_W22_CSRS &&
          ((csr_addr_i == CSR_SCHIMERA_V31_STAT) ||
           (csr_addr_i == CSR_SCHIMERA_V31_SMT_T1))) begin
        addr_impl = 1'b1;
        wr_legal  = 1'b0;
      end
    `endif
    `ifdef MOSAIC_CSR_HAS_H
      // Wave 22: HS-mode `hcfg_mmu` (0x6C0) controlling {g_pg16k_en, vs_pg16k_en}
      if (ENABLE_W22_CSRS && ENABLE_PG16K && (csr_addr_i == CSR_HCFG_MMU)) begin
        addr_impl = 1'b1;
        wr_legal  = 1'b1;
      end
      // W4 v3.0/v3.1: H/M-mode multi-radix PTW descriptor CSRs (0x6C1..0x6C4)
      if (ENABLE_W22_CSRS &&
          ((csr_addr_i == CSR_HPTW_GUEST_FMT) ||
           (csr_addr_i == CSR_HPTW_CFG) ||
           (csr_addr_i == CSR_HPTW_TTBR1) ||
           (csr_addr_i == CSR_HPTW_LA_PWC))) begin
        addr_impl = 1'b1;
        wr_legal  = 1'b1;
      end
    `endif
    // Wave 22: Smepmp `mseccfg` (0x747), Zkr `seed` (0x015), Zicfiss `ssp` (0x011)
    if (ENABLE_W22_CSRS &&
        ((csr_addr_i == CSR_MSECCFG) ||
         (csr_addr_i == CSR_SEED) ||
         (csr_addr_i == CSR_SSP))) begin
      addr_impl = 1'b1;
      wr_legal  = 1'b1;
    end
    // W4 v4.0 / v3.1 Phase 4B: User-mode CHIMERA fast-exit & CALL_NATIVE CSRs (0x800..0x804, U/S/M R/W).
    if (ENABLE_W22_CSRS &&
        ((csr_addr_i == CSR_UCHIMERA_HANDLER) ||
         (csr_addr_i == CSR_UCHIMERA_EXIT_PC) ||
         (csr_addr_i == CSR_UCHIMERA_EXIT_INFO) ||
         (csr_addr_i == CSR_UCHIMERA_SAVED_MODE) ||
         (csr_addr_i == CSR_UCHIMERA_RET_PC))) begin
      addr_impl = 1'b1;
      wr_legal  = 1'b1;
    end

    `ifdef MOSAIC_CSR_MUTANT_RO_WRITE_ACCEPTED
      // MUTANT: every implemented CSR is treated as writable, so a write to a
      // read-only register stops raising csr_wr_illegal_o.
      if (addr_impl) wr_legal = 1'b1;
    `endif

    `ifdef MOSAIC_CSR_MUTANT_CYCLE_WRITABLE
      // MUTANT: the read-only cycle/instret shadows are treated as writable
      // aliases of mcycle/minstret.
      if ((csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_CYCLE) || (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_INSTRET)) begin
        wr_legal = 1'b1;
      end
    `endif
  end

  // ------------------------------------------------------ the access check
  //
  // Privileged spec v1.12, "CSR Address Mapping Conventions": "The next two bits
  // (csr[9:8]) encode the lowest privilege level that can access the CSR", and
  // "The top two bits (csr[11:10]) indicate whether the register is read/write
  // (00, 01, or 10) or read-only (11)". So the rule is read straight out of the
  // address rather than from a second table here, and the generated package
  // carries the same decoding as a constant so the testbench model and this file
  // cannot disagree about it.
  //
  // The two gates are separate, and that separation is the whole content of the
  // read-only encoding: `csr[11:10] == 11` says "no write is legal", not "this
  // register needs M-mode to *read*". Folding them into one comparison refused a
  // U-mode read of the `cycle` counter that mcounteren and scounteren both
  // permit -- CASE=privilege.permission_matrix found exactly that, as cause 2
  // where the ISA's rule allows the read.
  logic [1:0] csr_min_priv_r;
  logic [1:0] csr_min_priv_w;
  logic       csr_priv_ok_r;
  logic       csr_priv_ok_w;
  logic       csr_counter_ok;
  logic [5:0] csr_counter_bit;
  logic       csr_is_counter;
  logic [63:0] scounteren_view;
  logic [63:0] hcounteren_view;

  assign csr_min_priv_r = csr_addr_i[9:8];
  assign csr_min_priv_w = (csr_addr_i[11:10] == 2'b11) ? mosaic_csr_pkg::MOSAIC_PRIV_M
                                                       : csr_addr_i[9:8];

  // The effective CSR privilege. When the H extension is present the nominal S
  // mode is HS-mode, which sits at the hypervisor level H between S and M in
  // the CSR privilege ordering (src/priv-csrs.tex L36-L37, the same ordering
  // Table csrrwpriv's bands encode). The H and VS CSRs carry csr[9:8] = 2, so
  // without this elevation an HS-mode access would be refused and the extension
  // would be unreachable from the mode that owns it. Every other CSR keeps its
  // former answer: H is greater than S and less than M, so the comparisons for
  // the U/S/M CSRs are unchanged and this is inert for them. The mapping is
  // built only where H is claimed, so a profile without it is bit-identical.
  //
  // When V=1 the elevation is *withheld*: VS-mode is a guest and must not reach
  // the hypervisor's own CSRs. Its nominal privilege (S for VS, U for VU) is
  // what the access is checked against, so an access to hstatus (csr[9:8] = 2)
  // is refused -- and the core turns that refusal into a virtual instruction
  // exception, which is what the ISA requires for an HS-qualified access
  // prevented by V=1 (src/hypervisor.tex L2918-L2938).
  logic [1:0] csr_priv_eff;
`ifdef MOSAIC_CSR_MUTANT_H_HS_DENIED
  // NEGATIVE CONTROL (CASE=hypervisor.csr_block): the HS elevation is dropped,
  // so the nominal S mode no longer reaches the H and VS CSRs. An access from
  // HS-mode then raises illegal instruction, which the case's "HS can reach the
  // H block" check names.
  assign csr_priv_eff = priv_q;
`elsif MOSAIC_CSR_HAS_H
  assign csr_priv_eff = v_q ? priv_q
                     : ((priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S)
                        ? mosaic_csr_pkg::MOSAIC_PRIV_H : priv_q);
`else
  assign csr_priv_eff = priv_q;
`endif

  // The counter gate. "When the CY, TM, IR, or HPMn bit in the mcounteren
  // register is clear, attempts to read the cycle, time, instret, or hpmcounter_n
  // register while executing in U-mode will cause an illegal instruction
  // exception"; S-mode reads are gated by mcounteren alone ("When the ... bit in
  // mcounteren is clear, attempts to read ... while executing in S-mode will
  // cause an illegal instruction exception"). The bit is the counter's own
  // number: 0, 1 and 2 for cycle/time/instret, and HPMn for the Zihpm
  // hpmcounter_n shadow at 0xC00+n -- which is exactly the low six bits of that
  // address. A profile whose tables declare no hpmcounter row compiles the whole
  // block out, because a reference to a constant the package does not declare is
  // a compile error, not a zero.
  assign csr_is_counter  = (csr_addr_i == CSR_CYCLE) || (csr_addr_i == CSR_TIME) ||
                           (csr_addr_i == CSR_INSTRET) || csr_is_hpm;
  assign csr_counter_bit = (csr_addr_i == CSR_CYCLE)   ? 6'd0 :
                           (csr_addr_i == CSR_TIME)    ? 6'd1 :
                           (csr_addr_i == CSR_INSTRET) ? 6'd2 : csr_addr_i[5:0];

  // The Zihpm counter shadows, from the generated range. With no HPM counter
  // implemented the whole block is read-only zero, which is what the `default`
  // arm of the read mux already answers; what this decode decides is that the
  // addresses are *implemented* (a read must not trap) and that the counter gate
  // applies to them. MOSAIC_CSR_MUTANT_NO_HPM removes the decode, putting the
  // reads back to illegal -- the control CASE=core.act_dut's Zihpm ELF names.
  `ifdef MOSAIC_CSR_HAS_HPM
    `ifdef MOSAIC_CSR_MUTANT_NO_HPM
      assign csr_is_hpm = 1'b0;
    `else
      assign csr_is_hpm = (csr_addr_i >= mosaic_csr_pkg::MOSAIC_CSR_HPM_FIRST) &&
                          (csr_addr_i <= mosaic_csr_pkg::MOSAIC_CSR_HPM_LAST);
    `endif
  `else
    assign csr_is_hpm = 1'b0;
  `endif

  // A profile without S-mode has no scounteren, so the U-mode half of the gate
  // has nothing to consult; it reads zero, which is the same answer a register
  // that is entirely read-only zero would give.
  `ifdef MOSAIC_CSR_HAS_S
    assign scounteren_view = scounteren_q;
  `else
    assign scounteren_view = 64'd0;
  `endif

  // The same rule for hcounteren: a profile without the H block has no register
  // to consult, and its `v_q` is never 1, so a zero view is the correct single
  // answer rather than a conditional use of a name the package omits.
  `ifdef MOSAIC_CSR_HAS_H
    assign hcounteren_view = hcounteren_q;
  `else
    assign hcounteren_view = 64'd0;
  `endif

  always_comb begin
    csr_counter_ok = 1'b1;
    if (csr_is_counter) begin
      if (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_M) begin
        csr_counter_ok = 1'b1;
      end else if (v_q) begin
        // VS/VU. The hypervisor's own enable joins the gate: hcounteren for
        // both, and scounteren too for VU (src/hypervisor.tex L2889-L2905). A
        // denial is a *virtual* instruction exception when mcounteren would
        // have allowed the same access in HS-mode, which is what
        // `csr_hs_qualified_c` below reports; when mcounteren is clear the
        // access is illegal in HS-mode too and stays cause 2.
        if (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S) begin
          csr_counter_ok = mcounteren_q[csr_counter_bit] && hcounteren_view[csr_counter_bit];
        end else begin
          csr_counter_ok = mcounteren_q[csr_counter_bit] &&
                           hcounteren_view[csr_counter_bit] &&
                           scounteren_view[csr_counter_bit];
        end
      end else if (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S) begin
        csr_counter_ok = mcounteren_q[csr_counter_bit];
      end else begin
        csr_counter_ok = mcounteren_q[csr_counter_bit] && scounteren_view[csr_counter_bit];
      end
    end
  end

  // TVM: "When TVM=1, attempts to read or write the satp CSR while executing in
  // S-mode will raise an illegal instruction exception."
  logic satp_tvm_illegal;

  `ifdef MOSAIC_CSR_HAS_S
    assign satp_tvm_illegal = (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_SATP) &&
                              (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S) && ~v_q &&
                              ((mstatus_q & MSTATUS_TVM) != 64'd0);
  `else
    assign satp_tvm_illegal = 1'b0;
  `endif

  // hgatp has its own TVM intercept: "When mstatus.TVM=1, attempts to read or
  // write the hgatp CSR while executing in HS-mode will raise an illegal
  // instruction exception" (src/hypervisor.tex L1145-L1147). TVM deliberately
  // does not cover vsatp -- "Setting TVM=1 prevents HS-mode from accessing
  // hgatp ... but has no effect on accesses to vsatp" (src/hypervisor.tex
  // L2193-L2196) -- so only the hgatp address is named. The signal is declared
  // in every profile because the illegal-access expression below consults it
  // even where the H block has no registers.
  logic hgatp_tvm_illegal;
  `ifdef MOSAIC_CSR_HAS_H
    `ifdef MOSAIC_CSR_MUTANT_NO_HGATP_TVM
      // NEGATIVE CONTROL (CASE=hypervisor.csr_block): the hgatp TVM intercept
      // is removed, so an HS-mode access to hgatp succeeds with TVM=1. The
      // case's TVM check names it.
      assign hgatp_tvm_illegal = 1'b0;
    `else
      assign hgatp_tvm_illegal = (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_HGATP) &&
                                 (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S) && ~v_q &&
                                 ((mstatus_q & MSTATUS_TVM) != 64'd0);
    `endif
  `else
    assign hgatp_tvm_illegal = 1'b0;
  `endif

  // Machine gates apply to both compare addresses below M. Guest-only gates
  // additionally intercept the VS alias; HS qualification excludes only the
  // machine gates so a guest-only refusal becomes cause 22, not cause 2.
  logic stimecmp_priv_illegal;
  `ifdef MOSAIC_CSR_HAS_STIMECMP
    logic timecmp_machine_illegal_c;
    logic timecmp_addr_c;
    logic timecmp_stce_denied_c, timecmp_tm_denied_c;
    `ifdef MOSAIC_CSR_HAS_H
      assign timecmp_addr_c =
          (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_STIMECMP) ||
          (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSTIMECMP);
    `else
      assign timecmp_addr_c = (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_STIMECMP);
    `endif
    `ifdef MOSAIC_CSR_MUTANT_STCE_NO_GATE
      assign timecmp_stce_denied_c = 1'b0;
    `else
      assign timecmp_stce_denied_c = ~menvcfg_q[63];
    `endif
    `ifdef MOSAIC_CSR_MUTANT_STIMECMP_TM_NO_GATE
      assign timecmp_tm_denied_c = 1'b0;
    `else
      assign timecmp_tm_denied_c = ~mcounteren_q[1];
    `endif
    assign timecmp_machine_illegal_c = timecmp_addr_c &&
        (priv_q != mosaic_csr_pkg::MOSAIC_PRIV_M) &&
        (timecmp_stce_denied_c || timecmp_tm_denied_c);
    `ifdef MOSAIC_CSR_HAS_H
      assign stimecmp_priv_illegal = timecmp_machine_illegal_c ||
          (v_q && (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_STIMECMP) &&
           (~hcounteren_q[1] || ~henvcfg_view[63]));
    `else
      assign stimecmp_priv_illegal = timecmp_machine_illegal_c;
    `endif
  `else
    assign stimecmp_priv_illegal = 1'b0;
  `endif

  // Ssstateen (config/csr/stateen.json). A stateen CSR at a level gates access
  // to the state it names for every mode *below* it, and not at its own level
  // (smstateen.adoc norm:stateen_op L86-L87). In this machine that is two
  // observable rules, both from a mode below M:
  //
  //   * mstateen0.ENVCFG (bit 62) gates the senvcfg CSR
  //     (norm:mstateen0_envcfg_op L273-L275, which names senvcfg among the
  //     registers the bit controls), so an HS-mode access to senvcfg raises
  //     illegal instruction until machine software sets the bit;
  //   * bit 63 of mstateenN gates the matching sstateenN and hstateenN CSRs
  //     (norm:mstateen_bit_63_op L162-L165; bit 63 of mstateen0 is SE0, whose
  //     own rule names hstateen0 and sstateen0 at L269-L271).
  //
  // hstateen's own ENVCFG/SE0 gates would apply to VS/VU execution, which this
  // machine does not implement, so no term is written for them: the registers
  // exist and their WARL is checked, and the gate has nothing here to gate.
  // The term is a separate illegal condition rather than a narrowing of the
  // decode so that a stateen address stays *implemented* -- a read that the
  // gate refuses must be an illegal instruction, not an unimplemented address.
  logic stateen_illegal;

  `ifdef MOSAIC_CSR_HAS_STATEEN
    logic stateen_envcfg_gate_c;
    logic stateen_se_gate_c;
    `ifdef MOSAIC_CSR_MUTANT_STATEEN_NO_ENVCFG_GATE
      // NEGATIVE CONTROL (CASE=hypervisor.csr_block, Ssstateen): mstateen0.ENVCFG
      // no longer gates senvcfg, so an HS-mode access succeeds while the bit is
      // clear. The case's "senvcfg is gated" check names it.
      assign stateen_envcfg_gate_c = 1'b0;
    `else
      assign stateen_envcfg_gate_c =
          ((csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_SENVCFG)
           `ifdef MOSAIC_CSR_HAS_H
             `ifdef MOSAIC_CSR_HAS_STIMECMP
               || (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_HENVCFG)
             `endif
           `endif
          ) &&
          (priv_q != mosaic_csr_pkg::MOSAIC_PRIV_M) && ~mstateen0_q[62];
    `endif
    `ifdef MOSAIC_CSR_MUTANT_STATEEN_NO_SE_GATE
      // NEGATIVE CONTROL (CASE=hypervisor.csr_block, Ssstateen): the SE0/bit-63
      // gates on the stateen CSRs themselves are removed, so an HS-mode access
      // to sstateen0/hstateen0 succeeds while mstateen0.SE0 is clear. The case's
      // "a stateen CSR is gated by its mstateen bit" check names it.
      assign stateen_se_gate_c = 1'b0;
    `else
      assign stateen_se_gate_c =
          (((csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSTATEEN0) ||
            (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN0)) &&
           (priv_q != mosaic_csr_pkg::MOSAIC_PRIV_M) && ~mstateen0_q[63]) ||
          (((csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSTATEEN1) ||
            (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN1)) &&
           (priv_q != mosaic_csr_pkg::MOSAIC_PRIV_M) && ~mstateen1_q[63]) ||
          (((csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSTATEEN2) ||
            (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN2)) &&
           (priv_q != mosaic_csr_pkg::MOSAIC_PRIV_M) && ~mstateen2_q[63]) ||
          (((csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSTATEEN3) ||
            (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN3)) &&
           (priv_q != mosaic_csr_pkg::MOSAIC_PRIV_M) && ~mstateen3_q[63]);
    `endif
    assign stateen_illegal = stateen_envcfg_gate_c | stateen_se_gate_c;
  `else
    assign stateen_illegal = 1'b0;
  `endif

  assign csr_priv_ok_r = (csr_priv_eff >= csr_min_priv_r);
  assign csr_priv_ok_w = (csr_priv_eff >= csr_min_priv_w);

  // "HS-qualified": would this access be valid in HS-mode, assuming
  // mstatus.TVM=0? It is the test the virtual-instruction rule needs
  // (src/hypervisor.tex L2854-L2872 and the itemized cases L2889-L2954): in VS/VU
  // an access refused only because V=1 raises cause 22, not cause 2. The
  // privilege compared is H (HS's own level), TVM is ignored as the rule says,
  // and the counter gate is the HS-mode one -- mcounteren alone, since HS is
  // neither M nor U. Address implementation and the state-enable gates are the
  // same in both modes, so the same terms are reused. It is declared after
  // `stateen_illegal` because it names it.
  // FS remains an HS restriction under V=1; the guest adds a second restriction.
  // An Off-state FP CSR access is illegal-instruction, never virtual-instruction.
  logic fp_csr_access_c, fp_context_on_c, fp_state_illegal_c;
  assign fp_csr_access_c = (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_FFLAGS) ||
                           (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_FRM) ||
                           (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_FCSR);
`ifdef MOSAIC_CSR_HAS_S
  assign fp_context_on_c = (mstatus_q[14:13] != 2'b00)
`ifdef MOSAIC_CSR_HAS_H
                           && (!v_q || (vsstatus_q[14:13] != 2'b00))
`endif
                           ;
`else
  assign fp_context_on_c = 1'b1;
`endif
`ifdef MOSAIC_CSR_MUTANT_FP_OFF_ALLOWED
  assign fp_state_illegal_c = 1'b0;
`else
  assign fp_state_illegal_c = fp_csr_access_c && !fp_context_on_c;
`endif

  // Wave 22 extra legality gates:
  //   - `hcfg_mmu` (0x6C0) requires `mcfg_mmu[4]` (`hcfg_mmu_deleg_q`) in HS-mode
  //     (M-mode always allowed; VS/VU/U already refused by csr[9:8] == 2'b10).
  //   - `seed` (0x015, Zkr) requires write intent (`csr_write_intent_i == 1`)
  //     and M-mode OR `mseccfg.sseed` (S/HS) OR `mseccfg.useed` (U).
  //   - `ssp` (0x011, Zicfiss) requires M-mode OR active-privilege `xenvcfg.SSE`.
  logic w22_hcfg_illegal_c, w22_seed_illegal_c, w22_ssp_illegal_c;
  logic w22_uchimera_v_illegal_c, w22_csr_illegal_c;
  logic w22_sse_active_c;
  always_comb begin
    w22_sse_active_c = (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_M);
    `ifdef MOSAIC_CSR_HAS_S
      if (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_U) begin
        w22_sse_active_c = senvcfg_q[3];
      end else if (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S) begin
        `ifdef MOSAIC_CSR_HAS_STIMECMP
          `ifdef MOSAIC_CSR_HAS_H
            w22_sse_active_c = v_q ? henvcfg_view[3] : menvcfg_q[3];
          `else
            w22_sse_active_c = menvcfg_q[3];
          `endif
        `else
          w22_sse_active_c = 1'b0;
        `endif
      end
    `endif
    w22_hcfg_illegal_c = ENABLE_W22_CSRS && ENABLE_PG16K &&
                         (csr_addr_i == CSR_HCFG_MMU) &&
                         (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S) && !v_q &&
                         !hcfg_mmu_deleg_q;
    w22_seed_illegal_c = ENABLE_W22_CSRS && (csr_addr_i == CSR_SEED) &&
                         (!csr_write_intent_i ||
                          ((priv_q != mosaic_csr_pkg::MOSAIC_PRIV_M) &&
                           (v_q ||
                            ((priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S) && !mseccfg_q[9]) ||
                            ((priv_q == mosaic_csr_pkg::MOSAIC_PRIV_U) && !mseccfg_q[8]))));
    w22_ssp_illegal_c        = ENABLE_W22_CSRS && (csr_addr_i == CSR_SSP) && !w22_sse_active_c;
    // W4 v4.0 / v3.1: Unvirtualized host Chimera CSRs (0x800..0x804, 0x5C0..0x5CA,
    // 0xDC0..0xDC1) trap with EXC_VIRTUAL_INSN (cause=22) whenever V=1 (VS/VU),
    // preventing guest disclosure or clobbering of host Chimera state.
    w22_uchimera_v_illegal_c = ENABLE_W22_CSRS && v_q &&
                               ((csr_addr_i == CSR_UCHIMERA_HANDLER) ||
                                (csr_addr_i == CSR_UCHIMERA_EXIT_PC) ||
                                (csr_addr_i == CSR_UCHIMERA_EXIT_INFO) ||
                                (csr_addr_i == CSR_UCHIMERA_SAVED_MODE) ||
                                (csr_addr_i == CSR_UCHIMERA_RET_PC) ||
                                (csr_addr_i[11:3] == 9'h0B8) ||
                                (csr_addr_i == CSR_SCHIMERA_V31_CFG) ||
                                (csr_addr_i == CSR_SCHIMERA_V31_DATA0) ||
                                (csr_addr_i == CSR_SCHIMERA_V31_CMD) ||
                                (csr_addr_i == CSR_SCHIMERA_V31_STAT) ||
                                (csr_addr_i == CSR_SCHIMERA_V31_SMT_T1));
    w22_csr_illegal_c        = w22_hcfg_illegal_c | w22_seed_illegal_c |
                               w22_ssp_illegal_c  | w22_uchimera_v_illegal_c;
  end

  `ifdef MOSAIC_CSR_HAS_H
    logic csr_virtual_insn_c;
    logic csr_hs_qualified_c;
    logic csr_counter_ok_hs_c;
    assign csr_counter_ok_hs_c = !csr_is_counter || mcounteren_q[csr_counter_bit];
    assign csr_hs_qualified_c = addr_impl &&
                                (mosaic_csr_pkg::MOSAIC_PRIV_H >= csr_min_priv_r) &&
                                (~csr_we_i || (mosaic_csr_pkg::MOSAIC_PRIV_H >= csr_min_priv_w)) &&
                                csr_counter_ok_hs_c && !stateen_illegal &&
                                !(ENABLE_W22_CSRS && ENABLE_PG16K &&
                                  (csr_addr_i == CSR_HCFG_MMU) && !hcfg_mmu_deleg_q) &&
                                !(ENABLE_W22_CSRS && (csr_addr_i == CSR_SEED) &&
                                  (!csr_write_intent_i || !mseccfg_q[9]))
                                `ifdef MOSAIC_CSR_HAS_STIMECMP
                                  && !timecmp_machine_illegal_c
                                `endif
                                ;
    // A virtual instruction exception (cause 22) is raised in place of the
    // illegal instruction (cause 2) when V=1 refuses an HS-qualified access.
    // The core turns `o_virtual_insn_o` into cause 22; keeping the decision here
    // means the "HS-qualified" question is answered where the privilege and
    // counter gates live, not re-derived in the core.
    assign csr_virtual_insn_c = v_q && csr_illegal_o && csr_hs_qualified_c &&
                                !fp_state_illegal_c;
  `endif

  assign csr_illegal_o    = ~addr_impl | ~csr_priv_ok_r | ~csr_counter_ok |
                            satp_tvm_illegal | hgatp_tvm_illegal | stimecmp_priv_illegal |
                            stateen_illegal | fp_state_illegal_c | w22_csr_illegal_c;
  // The refusal set, shared by the two ports and by the write-accept gate below.
  // A write must be refused not only when the address is unimplemented or the
  // access mode read-only, but also when the *current mode* may not touch it, a
  // counter enable is clear, TVM intercepts satp/hgatp, or a state-enable bit is
  // clear. The core strobes `csr_we_i` for an illegal write on purpose -- that is
  // what makes the trap detectable -- so the refusal has to be applied here, or
  // the illegal write would both land and trap.
  logic csr_refuse_c;
  assign csr_refuse_c = ~addr_impl | ~csr_priv_ok_r | ~csr_priv_ok_w |
                        ~csr_counter_ok | satp_tvm_illegal | hgatp_tvm_illegal |
                        stimecmp_priv_illegal | stateen_illegal | fp_state_illegal_c |
                        w22_csr_illegal_c;

  assign csr_wr_illegal_o = csr_we_i & (~addr_impl | ~wr_legal | ~csr_priv_ok_r |
                                        ~csr_priv_ok_w | ~csr_counter_ok |
                                        satp_tvm_illegal | hgatp_tvm_illegal |
                                        stimecmp_priv_illegal | stateen_illegal |
                                        fp_state_illegal_c | w22_csr_illegal_c);

  // A write that is accepted by the ports and not pre-empted by the boundary.
  // The trap/mret terms are what make a trap outrank a retiring CSR instruction.
  logic wr_accept;
  assign wr_accept = csr_we_i & addr_impl & wr_legal & ~csr_refuse_c &
                     ~trap_valid_i & ~mret_valid_i & ~sret_valid_i;

  // The two boundary events cannot both be true at one architectural boundary.
  // The hardware resolves a simultaneous request in favour of the trap (below);
  // this assertion makes a caller that presents both visible instead of letting
  // the resolution hide it.
  always_comb begin
    assert (!(trap_valid_i & mret_valid_i));
    assert (!(trap_valid_i & sret_valid_i));
    assert (!(mret_valid_i & sret_valid_i));
  end

  // -------------------------------------------------------------------- read
  logic [63:0] csr_rdata_stored;
  function automatic logic [63:0] status_read_view(input logic [62:0] state);
`ifdef MOSAIC_CSR_MUTANT_SD_ZERO
    status_read_view = {1'b0, state};
`elsif MOSAIC_CSR_HAS_S
    status_read_view = {(state[14:13] == 2'b11) || (state[10:9] == 2'b11) ||
                       (state[16:15] == 2'b11), state};
`else
    status_read_view = {1'b0, state};
`endif
  endfunction
  logic [63:0] mstatus_view_c;
  assign mstatus_view_c = status_read_view(mstatus_q[62:0]);
`ifdef MOSAIC_CSR_HAS_H
  logic [63:0] vsstatus_view_c;
  assign vsstatus_view_c = status_read_view(vsstatus_q[62:0]);
`endif

  // Wave 20B Timing Closure: Partition the ~80-register CSR read MUX into
  // parallel quadrant sub-muxes keyed on `csr_addr_i[11:8]` (eliminates the
  // 9-stage sequential overriding `$pmux` priority cascade feeding `csr_op_result`).
  logic [63:0] rdata_u_c, rdata_s_c, rdata_vs_c, rdata_m0_c, rdata_m1_c;
  logic [63:0] rdata_scfg_c;
  logic [63:0] rdata_h_c, rdata_mcfg_c, rdata_uchimera_c, rdata_mcnt_c, rdata_ucnt_c, rdata_ro_c;
  logic [63:0] rdata_quad_c;
  logic [15:0] seed_out_16_c;
  assign seed_out_16_c = (entropy_seed_i != 16'd0) ? (entropy_seed_i ^ seed_lfsr_q) : seed_lfsr_q;

  always_comb begin
    rdata_u_c        = 64'd0;
    rdata_s_c        = 64'd0;
    rdata_vs_c       = 64'd0;
    rdata_m0_c       = 64'd0;
    rdata_m1_c       = 64'd0;
    rdata_scfg_c     = 64'd0;
    rdata_h_c        = 64'd0;
    rdata_mcfg_c     = 64'd0;
    rdata_uchimera_c = 64'd0;
    rdata_mcnt_c     = 64'd0;
    rdata_ucnt_c     = 64'd0;
    rdata_ro_c       = 64'd0;

    // 0x000..0x0FF: U-mode FP, Zicfiss (`ssp` 0x011), & Zkr (`seed` 0x015) CSRs
    case (csr_addr_i[7:0])
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_FFLAGS[7:0]: rdata_u_c = {59'b0, fcsr_q[4:0]};
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_FRM[7:0]:    rdata_u_c = {61'b0, fcsr_q[7:5]};
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_FCSR[7:0]:   rdata_u_c = {56'b0, fcsr_q};
      CSR_SSP[7:0]:                                rdata_u_c = ENABLE_W22_CSRS ? cfi_ssp_i : 64'd0;
      CSR_SEED[7:0]:                               rdata_u_c = ENABLE_W22_CSRS ? {32'd0, 2'b10, 14'd0, seed_out_16_c} : 64'd0;
      default:                                     rdata_u_c = 64'd0;
    endcase

    // 0x100..0x1FF: S-mode CSRs (with local V=1 VS substitution) + stimecmp
    case (csr_addr_i[7:0])
`ifdef MOSAIC_CSR_HAS_S
  `ifdef MOSAIC_CSR_HAS_H
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSTATUS[7:0]:    rdata_s_c = (v_q ? vsstatus_view_c : mstatus_view_c) & SSTATUS_FIELDS_EFF;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SIE[7:0]:        rdata_s_c = v_q ? vsie_view   : (mie_q & SIE_VIEW_MASK);
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_STVEC[7:0]:      rdata_s_c = v_q ? vstvec_q    : stvec_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SCOUNTEREN[7:0]: rdata_s_c = scounteren_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SENVCFG[7:0]:    rdata_s_c = senvcfg_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSCRATCH[7:0]:   rdata_s_c = v_q ? vsscratch_q : sscratch_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SEPC[7:0]:       rdata_s_c = v_q ? vsepc_q     : sepc_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SCAUSE[7:0]:     rdata_s_c = v_q ? vscause_q   : scause_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_STVAL[7:0]:      rdata_s_c = v_q ? vstval_q    : stval_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SIP[7:0]:        rdata_s_c = v_q ? vsip_view   : (mip_i & SIP_VIEW_MASK);
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SATP[7:0]:       rdata_s_c = v_q ? vsatp_q     : satp_q;
  `else
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSTATUS[7:0]:    rdata_s_c = mstatus_view_c & SSTATUS_FIELDS_EFF;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SIE[7:0]:        rdata_s_c = mie_q & SIE_VIEW_MASK;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_STVEC[7:0]:      rdata_s_c = stvec_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SCOUNTEREN[7:0]: rdata_s_c = scounteren_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SENVCFG[7:0]:    rdata_s_c = senvcfg_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSCRATCH[7:0]:   rdata_s_c = sscratch_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SEPC[7:0]:       rdata_s_c = sepc_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SCAUSE[7:0]:     rdata_s_c = scause_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_STVAL[7:0]:      rdata_s_c = stval_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SIP[7:0]:        rdata_s_c = mip_i & SIP_VIEW_MASK;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SATP[7:0]:       rdata_s_c = satp_q;
  `endif
`endif
`ifdef MOSAIC_CSR_HAS_STIMECMP
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_STIMECMP[7:0]: begin
  `ifdef MOSAIC_CSR_HAS_H
    `ifndef MOSAIC_CSR_MUTANT_VSTIMECMP_ALIAS_TO_HS
        rdata_s_c = v_q ? vstimecmp_q : stimecmp_q;
    `else
        rdata_s_c = stimecmp_q;
    `endif
  `else
        rdata_s_c = stimecmp_q;
  `endif
      end
`endif
      default: rdata_s_c = 64'd0;
    endcase

    // 0x200..0x2FF: VS-mode CSRs
`ifdef MOSAIC_CSR_HAS_H
    case (csr_addr_i[7:0])
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSSTATUS[7:0]:  rdata_vs_c = vsstatus_view_c;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSIE[7:0]:      rdata_vs_c = vsie_view;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSTVEC[7:0]:    rdata_vs_c = vstvec_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSSCRATCH[7:0]: rdata_vs_c = vsscratch_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSEPC[7:0]:     rdata_vs_c = vsepc_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSCAUSE[7:0]:   rdata_vs_c = vscause_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSTVAL[7:0]:    rdata_vs_c = vstval_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSIP[7:0]:      rdata_vs_c = vsip_view;
  `ifdef MOSAIC_CSR_HAS_STIMECMP
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSTIMECMP[7:0]: rdata_vs_c = vstimecmp_q;
  `endif
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSATP[7:0]:     rdata_vs_c = vsatp_q;
      default:                                        rdata_vs_c = 64'd0;
    endcase
`endif

    // 0x300..0x33F: M-mode setup, envcfg, stateen, mhpmevent
    case (csr_addr_i[5:0])
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATUS[5:0]:    rdata_m0_c = mstatus_view_c;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MISA[5:0]:       rdata_m0_c = MISA_EFF;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MEDELEG[5:0]:    rdata_m0_c = medeleg_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MIDELEG[5:0]:    rdata_m0_c = mideleg_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MIE[5:0]:        rdata_m0_c = mie_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MTVEC[5:0]:      rdata_m0_c = mtvec_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MCOUNTEREN[5:0]: rdata_m0_c = mcounteren_q;
`ifdef MOSAIC_CSR_HAS_STIMECMP
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MENVCFG[5:0]:    rdata_m0_c = menvcfg_q;
`endif
`ifdef MOSAIC_CSR_HAS_STATEEN
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATEEN0[5:0]:  rdata_m0_c = mstateen0_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATEEN1[5:0]:  rdata_m0_c = mstateen1_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATEEN2[5:0]:  rdata_m0_c = mstateen2_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATEEN3[5:0]:  rdata_m0_c = mstateen3_q;
`endif
`ifdef MOSAIC_CSR_HAS_SSCOFPMF
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT3[5:0]: rdata_m0_c = mhpmevent3_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT4[5:0]: rdata_m0_c = mhpmevent4_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT5[5:0]: rdata_m0_c = mhpmevent5_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT6[5:0]: rdata_m0_c = mhpmevent6_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT7[5:0]: rdata_m0_c = mhpmevent7_q;
`endif
      default:                                         rdata_m0_c = 64'd0;
    endcase

    // 0x340..0x37F: M-mode trap handling
    case (csr_addr_i[5:0])
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSCRATCH[5:0]: rdata_m1_c = mscratch_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MEPC[5:0]:     rdata_m1_c = mepc_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MCAUSE[5:0]:   rdata_m1_c = mcause_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MTVAL[5:0]:    rdata_m1_c = mtval_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MIP[5:0]:      rdata_m1_c = mip_i & mosaic_csr_pkg::MOSAIC_CSR_RMASK_MIP;
`ifdef MOSAIC_CSR_HAS_H
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MTINST[5:0]:   rdata_m1_c = mtinst_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MTVAL2[5:0]:   rdata_m1_c = mtval2_q;
`endif
      default:                                       rdata_m1_c = 64'd0;
    endcase

    // 0x500..0x5FF: S-mode custom Chimera context-switch CSRs
`ifdef MOSAIC_CSR_HAS_S
    case (csr_addr_i[7:0])
      CSR_SCFG_CHIMERA[7:0]:       rdata_scfg_c = ENABLE_W22_CSRS ? {48'd0, scfg_chimera_q} : 64'd0;
      CSR_SAUX6[7:0]:              rdata_scfg_c = ENABLE_W22_CSRS ? {58'd0, aux6_rdata_i}   : 64'd0;
      CSR_SLINMEM_BASE[7:0]:       rdata_scfg_c = ENABLE_W22_CSRS ? slinmem_base_q          : 64'd0;
      CSR_SLINMEM_LIMIT[7:0]:      rdata_scfg_c = ENABLE_W22_CSRS ? slinmem_limit_q         : 64'd0;
      CSR_SSYS_INTERCEPT[7:0]:     rdata_scfg_c = ENABLE_W22_CSRS ? ssys_intercept_q        : 64'd0;
      CSR_SGUEST_BASE0[7:0]:       rdata_scfg_c = ENABLE_W22_CSRS ? sguest_base0_q          : 64'd0;
      CSR_SGUEST_BASE1[7:0]:       rdata_scfg_c = ENABLE_W22_CSRS ? sguest_base1_q          : 64'd0;
      CSR_SGUEST_BASE1_ALT[7:0]:   rdata_scfg_c = ENABLE_W22_CSRS ? sguest_base1_alt_q      : 64'd0;
      CSR_SCHIMERA_V31_CFG[7:0]:   rdata_scfg_c = ENABLE_W22_CSRS ? v31_cfg_q               : 64'd0;
      CSR_SCHIMERA_V31_DATA0[7:0]: rdata_scfg_c = ENABLE_W22_CSRS ? v31_data0_q             : 64'd0;
      CSR_SCHIMERA_V31_CMD[7:0]:   rdata_scfg_c = ENABLE_W22_CSRS ? v31_cmd_q               : 64'd0;
      default:                     rdata_scfg_c = 64'd0;
    endcase
`endif

    // 0x600..0x6FF: Hypervisor & HSTATEEN CSRs
    case (csr_addr_i[7:0])
`ifdef MOSAIC_CSR_HAS_H
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATUS[7:0]:    rdata_h_c = hstatus_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HEDELEG[7:0]:    rdata_h_c = hedeleg_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HIDELEG[7:0]:    rdata_h_c = hideleg_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HIE[7:0]:        rdata_h_c = hie_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HTIMEDELTA[7:0]: rdata_h_c = htimedelta_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HCOUNTEREN[7:0]: rdata_h_c = hcounteren_q;
  `ifdef MOSAIC_CSR_HAS_STIMECMP
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HENVCFG[7:0]:    rdata_h_c = henvcfg_view;
  `endif
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HTVAL[7:0]:      rdata_h_c = htval_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HIP[7:0]:        rdata_h_c = hip_view;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HVIP[7:0]:       rdata_h_c = hvip_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HTINST[7:0]:     rdata_h_c = htinst_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HGATP[7:0]:      rdata_h_c = hgatp_q;
      CSR_HCFG_MMU[7:0]:                               rdata_h_c = (ENABLE_W22_CSRS && ENABLE_PG16K) ? {62'd0, g_pg16k_en_q, vs_pg16k_en_q} : 64'd0;
      CSR_HPTW_GUEST_FMT[7:0]:                         rdata_h_c = ENABLE_W22_CSRS ? {62'd0, hptw_guest_fmt_q} : 64'd0;
      CSR_HPTW_CFG[7:0]:                               rdata_h_c = ENABLE_W22_CSRS ? {24'd0, hptw_cfg_q}       : 64'd0;
      CSR_HPTW_TTBR1[7:0]:                             rdata_h_c = ENABLE_W22_CSRS ? {20'd0, hptw_ttbr1_q}     : 64'd0;
      CSR_HPTW_LA_PWC[7:0]:                            rdata_h_c = ENABLE_W22_CSRS ? hptw_la_pwc_q             : 64'd0;
`endif
`ifdef MOSAIC_CSR_HAS_STATEEN
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN0[7:0]:  rdata_h_c = hstateen0_view;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN1[7:0]:  rdata_h_c = hstateen1_view;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN2[7:0]:  rdata_h_c = hstateen2_view;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN3[7:0]:  rdata_h_c = hstateen3_view;
`endif
      default:                                         rdata_h_c = 64'd0;
    endcase

    // 0x700..0x7FF: Machine security (`mseccfg` 0x747) & custom config CSRs
    case (csr_addr_i[7:0])
      CSR_MSECCFG[7:0]:      rdata_mcfg_c = ENABLE_W22_CSRS ? mseccfg_q : 64'd0;
      CSR_MCFG_ZTSO[7:0]:    rdata_mcfg_c = {63'b0, ztso_en_q};
      CSR_MCFG_CHIMERA[7:0]: rdata_mcfg_c = ENABLE_W22_CSRS ? {62'd0, mchimera_cfg_lock_q} : 64'd0;
      CSR_ML2UOC_CFG[7:0]:   rdata_mcfg_c = ENABLE_W22_CSRS ? {62'd0, ml2uoc_cfg_q}        : 64'd0;
      CSR_ML2UOC_BASE[7:0]:       rdata_mcfg_c = ENABLE_W22_CSRS ? ml2uoc_base_q                : 64'd0;
      CSR_ML2UOC_MASK[7:0]:       rdata_mcfg_c = ENABLE_W22_CSRS ? ml2uoc_mask_q                : 64'd0;
      CSR_MHOOK_MASK_MATCH[7:0]:  rdata_mcfg_c = ENABLE_W22_CSRS ? mhook_mask_match_q           : 64'd0;
      CSR_MHOOK_CTRL[7:0]:        rdata_mcfg_c = ENABLE_W22_CSRS ? {42'd0, mhook_ctrl_q[21:20], 1'b0, mhook_ctrl_q[18:0]} : 64'd0;
      CSR_MHOOK_TARGET_PC[7:0]:   rdata_mcfg_c = ENABLE_W22_CSRS ? mhook_target_pc_q            : 64'd0;
`ifdef MOSAIC_CSR_HAS_S
      CSR_MCFG_MMU[7:0]:  rdata_mcfg_c = ENABLE_PG16K
                                       ? (ENABLE_W22_CSRS
                                          ? {59'd0, hcfg_mmu_deleg_q, pg16k_split_en_q, g_pg16k_en_q, vs_pg16k_en_q, pg16k_en_q}
                                          : {63'b0, pg16k_en_q})
                                       : 64'b0;
`endif
      default:            rdata_mcfg_c = 64'd0;
    endcase

    // 0x800..0x8FF: U-mode custom CHIMERA.UEXIT & CALL_NATIVE/RET CSRs
    case (csr_addr_i[7:0])
      CSR_UCHIMERA_HANDLER[7:0]:    rdata_uchimera_c = ENABLE_W22_CSRS ? uchimera_handler_q          : 64'd0;
      CSR_UCHIMERA_EXIT_PC[7:0]:    rdata_uchimera_c = ENABLE_W22_CSRS ? uchimera_exit_pc_q          : 64'd0;
      CSR_UCHIMERA_EXIT_INFO[7:0]:  rdata_uchimera_c = ENABLE_W22_CSRS ? uchimera_exit_info_q        : 64'd0;
      CSR_UCHIMERA_SAVED_MODE[7:0]: rdata_uchimera_c = ENABLE_W22_CSRS ? {56'd0, uchimera_saved_mode_q} : 64'd0;
      CSR_UCHIMERA_RET_PC[7:0]:     rdata_uchimera_c = ENABLE_W22_CSRS ? uchimera_ret_pc_q           : 64'd0;
      default:                      rdata_uchimera_c = 64'd0;
    endcase

    // 0xB00..0xBFF: M-mode writable counters
    case (csr_addr_i[7:0])
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MCYCLE[7:0]:   rdata_mcnt_c = mcycle_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MINSTRET[7:0]: rdata_mcnt_c = minstret_q;
`ifdef MOSAIC_CSR_HAS_SSCOFPMF
  `ifdef MOSAIC_CSR_HAS_HPM
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER3[7:0]: rdata_mcnt_c = hpmcounter3_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER4[7:0]: rdata_mcnt_c = hpmcounter4_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER5[7:0]: rdata_mcnt_c = hpmcounter5_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER6[7:0]: rdata_mcnt_c = hpmcounter6_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER7[7:0]: rdata_mcnt_c = hpmcounter7_q;
  `endif
`endif
      default:                                       rdata_mcnt_c = 64'd0;
    endcase

    // 0xC00..0xCFF: U-mode read-only counter shadows
    case (csr_addr_i[7:0])
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_CYCLE[7:0]:   rdata_ucnt_c = mcycle_q;
`ifdef MOSAIC_CSR_HAS_H
  `ifdef MOSAIC_CSR_MUTANT_TIME_OFFSET_IGNORED
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_TIME[7:0]:    rdata_ucnt_c = mtime_i;
  `elsif MOSAIC_CSR_MUTANT_TIME_OFFSET_IN_HOST
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_TIME[7:0]:    rdata_ucnt_c = mtime_i + htimedelta_q;
  `else
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_TIME[7:0]:    rdata_ucnt_c = v_q ? (mtime_i + htimedelta_q) : mtime_i;
  `endif
`else
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_TIME[7:0]:    rdata_ucnt_c = mtime_i;
`endif
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_INSTRET[7:0]: rdata_ucnt_c = minstret_q;
`ifdef MOSAIC_CSR_HAS_HPM
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HPMCOUNTER3[7:0]: rdata_ucnt_c = hpmcounter3_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HPMCOUNTER4[7:0]: rdata_ucnt_c = hpmcounter4_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HPMCOUNTER5[7:0]: rdata_ucnt_c = hpmcounter5_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HPMCOUNTER6[7:0]: rdata_ucnt_c = hpmcounter6_q;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_HPMCOUNTER7[7:0]: rdata_ucnt_c = hpmcounter7_q;
`endif
      default:                                      rdata_ucnt_c = 64'd0;
    endcase

    // 0xD00..0xFFF: S-mode / M-mode read-only CSRs (scountovf, mvendorid..mhartid)
    case (csr_addr_i)
`ifdef MOSAIC_CSR_HAS_SSCOFPMF
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_SCOUNTOVF: rdata_ro_c = {32'b0, scountovf_view};
`endif
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MVENDORID: rdata_ro_c = mosaic_csr_pkg::MOSAIC_CSR_RESET_MVENDORID;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MARCHID:   rdata_ro_c = mosaic_csr_pkg::MOSAIC_CSR_RESET_MARCHID;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MIMPID:    rdata_ro_c = mosaic_csr_pkg::MOSAIC_CSR_RESET_MIMPID;
      mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHARTID:   rdata_ro_c = MHARTID_VALUE;
      CSR_ML2UOC_MAC_ERR:                        rdata_ro_c = ENABLE_W22_CSRS ? {32'd0, l2uoc_mac_err_ctr_i} : 64'd0;
      CSR_SCHIMERA_V31_STAT:                     rdata_ro_c = ENABLE_W22_CSRS ? v31_stat_i       : 64'd0;
      CSR_SCHIMERA_V31_SMT_T1:                   rdata_ro_c = ENABLE_W22_CSRS ? v31_smt_t1_res_i : 64'd0;
      default:                                   rdata_ro_c = 64'd0;
    endcase

    case (csr_addr_i[11:8])
      4'h0:    rdata_quad_c = rdata_u_c;
      4'h1:    rdata_quad_c = rdata_s_c;
      4'h2:    rdata_quad_c = rdata_vs_c;
      4'h3:    rdata_quad_c = csr_addr_i[7] ? 64'd0 : (csr_addr_i[6] ? rdata_m1_c : rdata_m0_c);
      4'h5:    rdata_quad_c = rdata_scfg_c;
      4'h6:    rdata_quad_c = rdata_h_c;
      4'h7:    rdata_quad_c = rdata_mcfg_c;
      4'h8:    rdata_quad_c = rdata_uchimera_c;
      4'hb:    rdata_quad_c = rdata_mcnt_c;
      4'hc:    rdata_quad_c = rdata_ucnt_c;
      4'hd,
      4'hf:    rdata_quad_c = rdata_ro_c;
      default: rdata_quad_c = 64'd0;
    endcase

    csr_rdata_stored = pmp_sel_o ? pmp_rdata_i : rdata_quad_c;
  end

  `ifdef MOSAIC_CSR_MUTANT_READ_AFTER_WRITE
    // MUTANT: the write operand appears on the read port combinationally, so a
    // write retires in the same cycle it is presented.
    assign csr_rdata_o = csr_we_i ? csr_wdata_i : csr_rdata_stored;
  `else
    // The shipping rule: the read port is a function of the registers only, so a
    // write retiring this cycle is first readable next cycle.
    assign csr_rdata_o = csr_rdata_stored;
  `endif

  // --------------------------------------------------- the write operand view
  //
  // CSR_RW replaces, CSR_RS sets, CSR_RC clears -- the operand has already been
  // selected by the caller, and CSR_NONE never reaches an accepted write.
  logic [63:0] csr_op_result;

  always_comb begin
    case (csr_op_i)
      mosaic_pkg::CSR_RW: csr_op_result = csr_wdata_i;
      mosaic_pkg::CSR_RS: csr_op_result = csr_rdata_stored | csr_wdata_i;
      mosaic_pkg::CSR_RC: csr_op_result = csr_rdata_stored & ~csr_wdata_i;
      default:            csr_op_result = csr_wdata_i;
    endcase
  end

  // The VS-level write mapping (M53/I-093). A write to vsie or vsip -- or the
  // V=1 substitution of sie/sip, which is the same register seen through the
  // supervisor address -- lands in the aliased hip/hie bit, and only while the
  // matching hideleg bit selects the alias. `src/hypervisor.tex` L1585-L1598:
  // "When bit 10 of hideleg is zero, vsip.SEIP and vsie.SEIE are read-only
  // zeros. Else, vsip.SEIP and vsie.SEIE are aliases of hip.VSEIP and
  // hie.VSEIE", and for VSTIP/VSTIE (bit 6 -> 5) and VSSIP/VSSIE (bit 2 -> 1).
  // vsip.SSIP aliases hip.VSSIP, which is itself the writable alias of
  // hvip.VSSIP, so a write to vsip.SSIP writes hvip.VSSIP; hip.VSEIP/VSTIP are
  // read-only in hip, so the matching vsip writes are ignored.
  //
  // The clear side of the merge carries the alias mask, not the destination
  // register's own write mask. A write through a view may change exactly the
  // bits the view exposes as writable aliases -- and only while hideleg selects
  // them -- so merging `hie_q & ~WMASK_HIE` or `hvip_q & ~WMASK_HVIP` would
  // clear the read-only VS pending/enable bits the view cannot name: a
  // vsip.SSIP write would drop hvip.VSEIP, and a vsie write with hideleg clear
  // would drop hie's VS enables. The alias mask is the hideleg-selected set.
  `ifdef MOSAIC_CSR_HAS_H
    logic [63:0] vsie_write_bits;
    logic [63:0] vsip_write_bits;
    logic [63:0] vsie_alias_mask;
    logic [63:0] vsip_alias_mask;
    always_comb begin
      vsie_write_bits = 64'd0;
      vsie_write_bits[10] = hideleg_q[10] ? csr_op_result[VS_BIT_SEIP] : 1'b0;
      vsie_write_bits[6]  = hideleg_q[6]  ? csr_op_result[VS_BIT_STIP] : 1'b0;
      vsie_write_bits[2]  = hideleg_q[2]  ? csr_op_result[VS_BIT_SSIP] : 1'b0;
      vsip_write_bits = 64'd0;
      vsip_write_bits[2]  = hideleg_q[2]  ? csr_op_result[VS_BIT_SSIP] : 1'b0;
      vsie_alias_mask = 64'd0;
      vsie_alias_mask[10] = hideleg_q[10];
      vsie_alias_mask[6]  = hideleg_q[6];
      vsie_alias_mask[2]  = hideleg_q[2];
      vsip_alias_mask = 64'd0;
      vsip_alias_mask[2]  = hideleg_q[2];
    end
  `endif

  // ------------------------------------------------------- mtvec canonical form
  function automatic logic [1:0] mtvec_mode_canon(input logic [1:0] mode);
    // Table mtvec MODE: 0 Direct, 1 Vectored, >= 2 Reserved. A reserved encoding
    // has no defined behaviour and must not be read back, so it becomes Direct.
    mtvec_mode_canon = (mode <= 2'b01) ? mode : 2'b00;
  endfunction

  // The trap classes that write a (guest) virtual address to stval/mtval and so
  // set hstatus.GVA / mstatus.GVA (src/hypervisor.tex L330-L338, L2182-L2188):
  // "breakpoint, address misaligned, access fault, page fault, or guest-page
  // fault". Illegal instruction, the environment calls, and the virtual
  // instruction are not in the set. Only the H block consults it, so it is
  // compiled out of a profile without H rather than left as an unused name.
`ifdef MOSAIC_CSR_HAS_H
  function automatic logic trap_writes_va(input logic [5:0] cause);
    case (cause)
      6'd0,  6'd1,  6'd3,  6'd4,  6'd5,  6'd6,  6'd7,
      6'd12, 6'd13, 6'd15, 6'd20, 6'd21, 6'd23: trap_writes_va = 1'b1;
      default:                                trap_writes_va = 1'b0;
    endcase
  endfunction
`endif

  // --------------------------------------------- hgatp / vsatp WARL (M53/M60)
  //
  // Both registers are WARL, and unlike satp a write with an unsupported MODE is
  // *not* ignored: "A write to hgatp with an unsupported MODE value is not
  // ignored as it is for satp. Instead, the fields of hgatp are WARL in the
  // normal way" (src/hypervisor.tex L1250-L1252), and the same for vsatp
  // (L1821-L1823). This machine supports Bare and Sv39, so Shvsatpa gives vsatp
  // MODE {Bare=0, Sv39=8} and Shgatpa gives hgatp MODE {Bare=0, Sv39x4=8}. An
  // unsupported value canonicalises to Bare (MODE=0), a legal WARL read-back
  // that cannot be mistaken for a mode the machine cannot execute; the other
  // fields take their written value through the generated mask (which already
  // makes hgatp PPN[1:0] read-only zero for the 16 KiB root and keeps VMID=0).
  // The canonicalisation is written here rather than as a second mask because a
  // mask cannot say "this value is not in the legal set".
`ifdef MOSAIC_CSR_HAS_H
  function automatic logic [63:0] vsatp_warled(input logic [63:0] w, input logic [63:0] q,
                                               input logic [63:0] mask);
    logic [63:0] merged;
    begin
      merged = (q & ~mask) | (w & mask);
      vsatp_warled = ((merged[63:60] == 4'd8) ||
                      (ENABLE_SV48 && (merged[63:60] == 4'd9)) ||
                      (ENABLE_SV57 && (merged[63:60] == 4'd10)))
                     ? merged : {4'd0, merged[59:0]};
    end
  endfunction

  function automatic logic [63:0] hgatp_warled(input logic [63:0] w, input logic [63:0] q);
    logic [63:0] merged;
    logic [63:0] eff_mask;
    begin
      eff_mask = mosaic_csr_pkg::MOSAIC_CSR_WMASK_HGATP | W22_HGATP_EXTRA;
      merged = (q & ~eff_mask) | (w & eff_mask);
      hgatp_warled = ((merged[63:60] == 4'd8) ||
                      (ENABLE_SV48 && (merged[63:60] == 4'd9)) ||
                      (ENABLE_SV57 && (merged[63:60] == 4'd10)))
                     ? merged : {4'd0, merged[59:0]};
    end
  endfunction
`endif

  // ------------------------------------------------------- trap / mret targets
  assign trap_commit_o = trap_valid_i;
  assign mret_commit_o = mret_valid_i & ~trap_valid_i & ~sret_valid_i;
  assign sret_commit_o = sret_valid_i & ~trap_valid_i & ~mret_valid_i;

  // MRET targets mepc exactly; the low bits are already zero by construction.
  assign mret_target_o = mepc_q;
  // SRET resumes at sepc exactly, the same rule as MRET and mepc. A profile
  // with no S-mode has no sepc; there is also no SRET it could execute, and the
  // target reads zero rather than a register that does not exist.
  `ifdef MOSAIC_CSR_HAS_S
    `ifdef MOSAIC_CSR_HAS_H
      // In V=1 SRET returns to vsepc (src/hypervisor.tex L3566); at V=0 it is
      // the HS-level sepc as before.
      //
      // The target is *latched on the return's own commit*, not derived
      // combinationally from the live `v_q`. That distinction is the whole
      // reason this register exists: the SRET's architectural effect -- the
      // privilege and V it writes -- lands in the cycle its completion is
      // accepted by this file, so `v_q` has already flipped by the time the
      // redirect that restarts the front end acts. That redirect is requested
      // from the returning instruction's retirement and the redirect arbiter
      // latches its PC a further cycle on, two cycles after this strobe. A
      // combinational `v_q ? vsepc_q : sepc_q` therefore reads the *VS* CSR
      // file for an HS->VS return -- vsepc_q, which an HS-mode return never
      // wrote -- and resumes at zero. This is SRET from HS into VS, the one
      // transition no other case in the tree exercises; MRET is unaffected
      // because mepc has no V dependence.
      //
      // Between returns `sret_target_q` holds the last target, which is exactly
      // what the arbiter is still reading during those two cycles. A profile
      // without H has no V and keeps the direct read.
`ifdef MOSAIC_CSR_MUTANT_SRET_TARGET_LIVE_V
      // NEGATIVE CONTROL (hypervisor.sret_target): the pre-fix shape. The
      // target is re-derived combinationally from the live `v_q`, so the HS->VS
      // return reads vsepc (zero) once V has flipped and the case's SRET phase
      // redirects to PC 0 instead of sepc.
      assign sret_target_o = v_q ? vsepc_q : sepc_q;
`else
      logic [63:0] sret_target_q;
      always_ff @(posedge clk_i) begin
        if (rst_i) sret_target_q <= 64'd0;
        else if (sret_commit_o) sret_target_q <= v_q ? vsepc_q : sepc_q;
      end
      assign sret_target_o = sret_target_q;
`endif
    `else
      assign sret_target_o = sepc_q;
    `endif
  `else
    assign sret_target_o = 64'd0;
  `endif

  // ---------------------------------------------------------------------------
  // Delegation. The cause's low bits index the delegation register and bit 63
  // says which of the two it is; the delegated bit only applies from S or U.
  // ---------------------------------------------------------------------------
  logic trap_deleg_o;
  logic [5:0] trap_code_c;

  assign trap_code_c  = trap_cause_i[5:0];
`ifdef MOSAIC_CSR_MUTANT_NO_DELEGATION
  // NEGATIVE CONTROL (boot.p1_contract): delegation is dropped, so every trap
  // the profile delegated to S-mode is taken in M-mode instead. The case sees
  // the trap target become mtvec and the supervisor handler never run.
  assign trap_deleg_o = 1'b0;
`else
  assign trap_deleg_o = (trap_cause_i[63] ? mideleg_q[trap_code_c] : medeleg_q[trap_code_c]) &&
                        (priv_q != mosaic_csr_pkg::MOSAIC_PRIV_M);
`endif

  // The third step of the route, only reachable from V=1 (src/hypervisor.tex
  // L3040-L3044): when the trap has been delegated to HS, hedeleg/hideleg may
  // delegate it on to VS. The registers only carry exception bits 0-15 and the
  // VS interrupt bits 2/6/10, so a guest-page fault (20/21/23) can never reach
  // VS -- which matches "Guest-page-fault traps may be delegated from M-mode to
  // HS-mode under medeleg, but cannot be delegated to other privilege modes"
  // (L2703-L2705).
`ifdef MOSAIC_CSR_HAS_H
  logic trap_deleg_vs_o;
  assign trap_deleg_vs_o = trap_deleg_o && v_q &&
                           (trap_cause_i[63] ? hideleg_q[trap_code_c]
                                             : hedeleg_q[trap_code_c]);

  // The VS-level cause translation (src/hypervisor.tex L456-L465): "When a
  // virtual supervisor external interrupt (code 10) is delegated to VS-mode, it
  // is automatically translated by the machine into a supervisor external
  // interrupt (code 9) for VS-mode, including the value written to vscause on an
  // interrupt trap. Likewise, a virtual supervisor timer interrupt (6) is
  // translated into a supervisor timer interrupt (5) for VS-mode, and a virtual
  // supervisor software interrupt (2) is translated into a supervisor software
  // interrupt (1)". Only interrupt causes (bit 63 set) are translated: exception
  // codes 2/6/10 are unrelated traps and are written unchanged.
  logic [63:0] trap_cause_vs_c;
  always_comb begin
    trap_cause_vs_c = trap_cause_i;
`ifdef MOSAIC_CSR_MUTANT_VSCAUSE_NO_TRANSLATE
    // NEGATIVE CONTROL (CASE=hypervisor.csr_block, phase v-trap-vs-irq): the
    // VS-level cause translation is dropped, so vscause keeps the virtual cause
    // 6/10/2 instead of the translated 5/9/1. The phase's vscause check names
    // it.
`else
    if (trap_cause_i[63]) begin
      case (trap_code_c)
        6'd2:    trap_cause_vs_c[5:0] = 6'd1;
        6'd6:    trap_cause_vs_c[5:0] = 6'd5;
        6'd10:   trap_cause_vs_c[5:0] = 6'd9;
        default: ;
      endcase
    end
`endif
  end
`endif

`ifdef MOSAIC_CSR_HAS_H
  logic trap_writes_va_c;
  assign trap_writes_va_c = trap_writes_va(trap_cause_i[5:0]);
`endif

  // ---------------------------------------------------------------------------
  // The legality of the two returns, evaluated in the mode the hart is in.
  // "An xRET instruction can be executed in privilege mode x or higher":
  // MRET in M-mode always, SRET in S-mode or higher; and "SRET should also raise
  // an illegal instruction exception when TSR=1 in mstatus" applies to S-mode
  // only ("When TSR=1, attempts to execute SRET while executing in S-mode will
  // raise an illegal instruction exception").
  // ---------------------------------------------------------------------------
  assign mret_illegal_o = (priv_q != mosaic_csr_pkg::MOSAIC_PRIV_M);
  // In V=1 the supervisor-level rules are the *VS* rules: mstatus.TW/TSR do not
  // apply ("TSR and TVM affect execution only in HS-mode, not in VS-mode"), and
  // WFI/SRET are legal in VS. A VU-mode supervisor instruction and a VS-mode
  // VTW/VTSR interception are *virtual* instruction exceptions, which the core
  // derives from hstatus and `o_v_o`; here the base legality says "the
  // instruction is permitted in the current nominal mode".
  assign wfi_illegal_o  = !v_q &&
                          ((priv_q == mosaic_csr_pkg::MOSAIC_PRIV_U) ||
                           ((priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S) &&
                            ((mstatus_q & MSTATUS_TW) != 64'd0)));
  // TSR is a field of a profile that has S-mode; a profile that does not has the
  // bit read-only zero, so the "TSR is set" test is a constant there rather than
  // a reference to a constant the package does not declare.
  `ifdef MOSAIC_CSR_HAS_S
    logic tsr_set_c;
    assign tsr_set_c = ((mstatus_q & MSTATUS_TSR) != 64'd0);
  `else
    logic tsr_set_c;
    assign tsr_set_c = 1'b0;
  `endif

  // V=1 makes SRET the VS/M-mode return, so the V=0 U/TSR refusals do not
  // apply; a VU-mode SRET is turned into a virtual instruction by the core.
  assign sret_illegal_o = !v_q &&
                          ((priv_q == mosaic_csr_pkg::MOSAIC_PRIV_U) ||
                           ((priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S) && tsr_set_c));

  // An interrupt (mcause[63] set) taken in Vectored mode enters at
  // base + 4 * cause code; every other trap enters at the base (Table mtvec MODE
  // and the table's direct/vectored description). A trap delegated to S-mode
  // enters through the supervisor vector by the same rule.
  logic [63:0] trap_vec_c;

  always_comb begin
    trap_vec_c = mtvec_q;
    `ifdef MOSAIC_CSR_HAS_S
      if (trap_deleg_o) trap_vec_c = stvec_q;
    `endif
    // A trap delegated on to VS enters through vstvec; this overrides the HS
    // vector because a VS trap is not taken in HS-mode at all.
    `ifdef MOSAIC_CSR_HAS_H
      if (trap_deleg_vs_o) trap_vec_c = vstvec_q;
    `endif
  end

  always_comb begin
    if ((trap_vec_c[1:0] == 2'b01) && trap_cause_i[63]) begin
`ifdef MOSAIC_CSR_HAS_H
      // A VS-delivered interrupt vectors on the translated cause (10->9, 6->5,
      // 2->1), so its entry matches the value in vscause.
      trap_target_o = {trap_vec_c[63:2], 2'b00} +
                      {(trap_deleg_vs_o ? trap_cause_vs_c[61:0]
                                        : trap_cause_i[61:0]), 2'b00};
`else
      trap_target_o = {trap_vec_c[63:2], 2'b00} + {trap_cause_i[61:0], 2'b00};
`endif
    end else begin
      trap_target_o = {trap_vec_c[63:2], 2'b00};
    end
  end

  // -------------------------------------------------------------- mip forward
  // mip and sip are the same pending state seen through two addresses, so a
  // write to either reaches the interrupt unit, masked to the bits that
  // register may change. sie is the same relationship with mie and needs no
  // forwarding at all: it is applied to mie below.
  // The interrupt unit is the owner of the mask a mip write is filtered by, and
  // it applies the *mip* one to everything offered on this port. That is right
  // for mip and wrong for sip, whose writable set is a smaller subset, so the
  // difference is taken here: sip's operand is narrowed by sip's own mask before
  // it is forwarded, and mip's is passed exactly as the retired instruction
  // presented it.
  logic mip_alias_c;

  always_comb begin
    mip_alias_c = (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MIP);
    `ifdef MOSAIC_CSR_HAS_S
      if (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_SIP) mip_alias_c = 1'b1;
    `endif
  end

  // A write to sip while V=1 lands in vsip, which is its own storage, so the
  // forwarding to the interrupt unit is withheld; a write to sip while V=0 is
  // the supervisor view of mip and is forwarded as before.
  assign mip_we_o    = wr_accept & mip_alias_c & ~v_q;
  assign mip_op_o    = csr_op_i;
  `ifdef MOSAIC_CSR_HAS_S
    assign mip_wdata_o = (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_SIP)
                         ? (csr_wdata_i & mosaic_csr_pkg::MOSAIC_CSR_WMASK_SIP)
                         : csr_wdata_i;
  `else
    assign mip_wdata_o = csr_wdata_i;
  `endif

  // ------------------------------------ Sstc pending, Sscofpmf overflow (I-093)
  //
  // Sstc. STIP is the *level* `time >= stimecmp` and exists only while
  // menvcfg.STCE is set: with STCE=0 the signal is zero and the interrupt unit
  // falls back to its pre-Sstc source, which is exactly "reverts to its defined
  // behavior as if this extension is not implemented" (machine.adoc
  // norm:menvcfg_stce_zero_op).
  `ifdef MOSAIC_CSR_HAS_STIMECMP
    `ifdef MOSAIC_CSR_MUTANT_STIMECMP_NEVER_PENDING
      // NEGATIVE CONTROL (CASE=sstc.supervisor_timer): the comparison never
      // becomes pending, so STIP is never set. The case's every-cycle level
      // check names it.
      assign stimecmp_pending_c = 1'b0;
    `elsif MOSAIC_CSR_MUTANT_STIMECMP_STUCK_PENDING
      // NEGATIVE CONTROL (CASE=sstc.supervisor_timer): pending whenever STCE is
      // set, and never un-pended, so writing stimecmp above `time` no longer
      // clears STIP. The same level check names it, on the clear direction.
      assign stimecmp_pending_c = menvcfg_q[63];
    `else
      assign stimecmp_pending_c = menvcfg_q[63] && (mtime_i >= stimecmp_q);
    `endif
    assign o_stimecmp_pending_o = stimecmp_pending_c;
    assign o_stip_locked_o      = menvcfg_q[63];
  `else
    assign o_stimecmp_pending_o = 1'b0;
    assign o_stip_locked_o      = 1'b0;
  `endif

  // Sscofpmf. Each counter's event pulse is filtered by its xINH bits against
  // the mode the hart is in, and "overflow is defined as unsigned overflow of
  // the implemented counter bits" -- 64 bits here, so a counter at all-ones
  // overflows on its next event. A request is generated when a counter
  // overflows while its OF bit is zero; the OF bit itself is sticky and is
  // cleared only by software (sscofpmf.adoc norm:count_overflow_interrupt /
  // norm:mhpmevent_of_op). The Sscofpmf table always accompanies the Zihpm
  // hpmcounter rows (gen_manifest rejects the other combination), so the
  // counters this block reads exist.
  `ifdef MOSAIC_CSR_HAS_SSCOFPMF
    always_comb begin
      hpm_inc_c[0] = cnt_hpm_i[0] & ~((priv_q == mosaic_csr_pkg::MOSAIC_PRIV_M && mhpmevent3_q[62]) ||
                                      (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S && mhpmevent3_q[61]) ||
                                      (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_U && mhpmevent3_q[60]));
      hpm_inc_c[1] = cnt_hpm_i[1] & ~((priv_q == mosaic_csr_pkg::MOSAIC_PRIV_M && mhpmevent4_q[62]) ||
                                      (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S && mhpmevent4_q[61]) ||
                                      (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_U && mhpmevent4_q[60]));
      hpm_inc_c[2] = cnt_hpm_i[2] & ~((priv_q == mosaic_csr_pkg::MOSAIC_PRIV_M && mhpmevent5_q[62]) ||
                                      (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S && mhpmevent5_q[61]) ||
                                      (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_U && mhpmevent5_q[60]));
      hpm_inc_c[3] = cnt_hpm_i[3] & ~((priv_q == mosaic_csr_pkg::MOSAIC_PRIV_M && mhpmevent6_q[62]) ||
                                      (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S && mhpmevent6_q[61]) ||
                                      (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_U && mhpmevent6_q[60]));
      hpm_inc_c[4] = cnt_hpm_i[4] & ~((priv_q == mosaic_csr_pkg::MOSAIC_PRIV_M && mhpmevent7_q[62]) ||
                                      (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_S && mhpmevent7_q[61]) ||
                                      (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_U && mhpmevent7_q[60]));
      hpm_ovf_c[0] = hpm_inc_c[0] && (hpmcounter3_q == 64'hffff_ffff_ffff_ffff);
      hpm_ovf_c[1] = hpm_inc_c[1] && (hpmcounter4_q == 64'hffff_ffff_ffff_ffff);
      hpm_ovf_c[2] = hpm_inc_c[2] && (hpmcounter5_q == 64'hffff_ffff_ffff_ffff);
      hpm_ovf_c[3] = hpm_inc_c[3] && (hpmcounter6_q == 64'hffff_ffff_ffff_ffff);
      hpm_ovf_c[4] = hpm_inc_c[4] && (hpmcounter7_q == 64'hffff_ffff_ffff_ffff);
      // scountovf: "a 32-bit read-only register that contains shadow copies of
      // the OF bits in the 29 mhpmevent CSRs ... where scountovf bit X
      // corresponds to mhpmevent X". Only the implemented selectors have an OF
      // bit; the rest read zero.
      scountovf_c    = 32'd0;
      scountovf_c[3] = mhpmevent3_q[63];
      scountovf_c[4] = mhpmevent4_q[63];
      scountovf_c[5] = mhpmevent5_q[63];
      scountovf_c[6] = mhpmevent6_q[63];
      scountovf_c[7] = mhpmevent7_q[63];
    end
    // "In M-mode, scountovf bit X is always readable. In S/HS-mode, scountovf
    // bit X is readable when mcounteren bit X is set, and otherwise reads as
    // zero" (sscofpmf.adoc norm:scountovf_*). The gate is on the read value,
    // not on the access: an S-mode read of scountovf never traps.
    `ifdef MOSAIC_CSR_MUTANT_SCOUNTOVF_NO_GATE
      // NEGATIVE CONTROL (CASE=sscofpmf.count_overflow): the supervisor gate on
      // the scountovf read value is dropped, so S-mode sees the OF bits with
      // mcounteren clear. The case's S-mode gate check names it.
      assign scountovf_view = scountovf_c;
    `else
      assign scountovf_view = (priv_q == mosaic_csr_pkg::MOSAIC_PRIV_M)
                              ? scountovf_c
                              : (scountovf_c & mcounteren_q[31:0]);
    `endif
    // A count-overflow interrupt request: an overflow while OF is zero.
    `ifdef MOSAIC_CSR_MUTANT_LCOFI_WHEN_OF_SET
      // NEGATIVE CONTROL (CASE=sscofpmf.count_overflow): the request ignores
      // whether OF was already set, so a second overflow re-requests. The
      // case's "only when OF was previously zero" check names it.
      assign lcofi_req_c = (|hpm_ovf_c);
    `elsif MOSAIC_CSR_MUTANT_LCOFI_ON_WRITE
      // NEGATIVE CONTROL (CASE=sscofpmf.count_overflow): a software write to an
      // event selector or a counter raises the request, which the specification
      // forbids -- only an overflow requests. The case's "a write raises no
      // request" checks name it.
      assign lcofi_req_c = (hpm_ovf_c[0] && !mhpmevent3_q[63]) ||
                           (hpm_ovf_c[1] && !mhpmevent4_q[63]) ||
                           (hpm_ovf_c[2] && !mhpmevent5_q[63]) ||
                           (hpm_ovf_c[3] && !mhpmevent6_q[63]) ||
                           (hpm_ovf_c[4] && !mhpmevent7_q[63]) ||
                           (wr_accept &&
                            ((csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT3) ||
                             (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER3)));
    `else
      assign lcofi_req_c = (hpm_ovf_c[0] && !mhpmevent3_q[63]) ||
                           (hpm_ovf_c[1] && !mhpmevent4_q[63]) ||
                           (hpm_ovf_c[2] && !mhpmevent5_q[63]) ||
                           (hpm_ovf_c[3] && !mhpmevent6_q[63]) ||
                           (hpm_ovf_c[4] && !mhpmevent7_q[63]);
    `endif
    assign o_lcofi_req_o = lcofi_req_c;
  `else
    assign o_lcofi_req_o = 1'b0;
  `endif

  `ifdef MOSAIC_CSR_HAS_STIMECMP
    // Predict only timer effects from this accepted operand. Do not consume
    // the monolithic CSR next-state block: its trap inputs depend on IRQs.
    logic timer_write_pending_c;
    logic timer_mstce_after_c;
    assign timer_mstce_after_c =
        (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MENVCFG)
        ? csr_op_result[63] : menvcfg_q[63];
    always_comb begin
      timer_write_pending_c = 1'b0;
      if (wr_accept) begin
        if (!v_q && (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_STIMECMP))
          timer_write_pending_c = menvcfg_q[63] && (csr_op_result <= mtime_i);
        if (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MENVCFG)
          timer_write_pending_c = timer_mstce_after_c && (mtime_i >= stimecmp_q);
      end
    end
    `ifdef MOSAIC_CSR_HAS_H
      logic vtimer_write_pending_c;
      logic vtimer_hstce_after_c;
      logic [63:0] vtimer_compare_after_c, vtimer_time_after_c;
      always_comb begin
        vtimer_hstce_after_c = henvcfg_q[63];
        vtimer_compare_after_c = vstimecmp_q;
        vtimer_time_after_c = vstime_c;
        vtimer_write_pending_c = 1'b0;
        if (wr_accept) begin
          case (csr_addr_i)
            mosaic_csr_pkg::MOSAIC_CSR_ADDR_HENVCFG:
              vtimer_hstce_after_c = menvcfg_q[63] && csr_op_result[63];
            mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSTIMECMP:
              vtimer_compare_after_c = csr_op_result;
            mosaic_csr_pkg::MOSAIC_CSR_ADDR_STIMECMP:
              if (v_q) vtimer_compare_after_c = csr_op_result;
            mosaic_csr_pkg::MOSAIC_CSR_ADDR_HTIMEDELTA:
              vtimer_time_after_c = mtime_i + csr_op_result;
            default: ;
          endcase
          vtimer_write_pending_c =
              ((csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_HENVCFG) ||
               (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MENVCFG) ||
               (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSTIMECMP) ||
               (v_q && (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_STIMECMP)) ||
               (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_HTIMEDELTA)) &&
              timer_mstce_after_c && vtimer_hstce_after_c &&
              (vtimer_time_after_c >= vtimer_compare_after_c);
        end
      end
    `endif
  `endif

  // "An interrupt becomes pending at this edge." The ways, all of which the
  // integrator's lane-1 predicate must see: an accepted mip/sip write (software
  // may raise a pending bit), an accepted stimecmp write whose value makes
  // `time >= stimecmp`, a counter overflow that generates a request, and -- with
  // the hypervisor extension -- an accepted hvip/hip/vsip write, or a V=1 sip
  // write, all of which set a VS-level pending bit.
  always_comb begin
    irq_imminent_c = mip_we_o;
    `ifdef MOSAIC_CSR_HAS_STIMECMP
      irq_imminent_c = irq_imminent_c || timer_write_pending_c;
      `ifdef MOSAIC_CSR_HAS_H
        irq_imminent_c = irq_imminent_c || vtimer_write_pending_c;
      `endif
    `endif
    `ifdef MOSAIC_CSR_HAS_SSCOFPMF
      irq_imminent_c = irq_imminent_c || lcofi_req_c;
    `endif
    `ifdef MOSAIC_CSR_HAS_H
      irq_imminent_c = irq_imminent_c ||
                       (wr_accept &&
                        ((csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_HVIP) ||
                         (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_HIP) ||
                         (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSIP)));
      // A V=1 write to sip lands in vsip (mip_alias_c && v_q), which is the
      // same pending state seen through the supervisor address.
      irq_imminent_c = irq_imminent_c || (v_q && wr_accept && mip_alias_c);
    `endif
  end
  assign o_irq_imminent_o = irq_imminent_c;

  // W4 v3.0 Round-3 Odd-VA Preemption Fix:
  // When a byte-aligned Chimera guest ISA is active (`scfg_chimera_q[10:3] != 8'd0`),
  // preserve bit [0] of `mepc`, `sepc`, and `vsepc` on both trap entry and software
  // CSR writes. In native RV64 mode (`scfg_chimera_q[10:3] == 8'd0`), preserve exact
  // IALIGN masking (`bit [0] == 0`) with zero behavior change.
  logic        chimera_byte_pc_en_c;
  logic [63:0] mepc_wmask_eff_c;
  assign chimera_byte_pc_en_c = ENABLE_W22_CSRS && (scfg_chimera_q[10:3] != 8'd0);
  assign mepc_wmask_eff_c     = mosaic_csr_pkg::MOSAIC_CSR_WMASK_MEPC |
                                (chimera_byte_pc_en_c ? 64'h1 : 64'h0);
  `ifdef MOSAIC_CSR_HAS_S
    logic [63:0] sepc_wmask_eff_c;
    assign sepc_wmask_eff_c   = mosaic_csr_pkg::MOSAIC_CSR_WMASK_SEPC |
                                (chimera_byte_pc_en_c ? 64'h1 : 64'h0);
  `endif
  `ifdef MOSAIC_CSR_HAS_H
    logic [63:0] vsepc_wmask_eff_c;
    assign vsepc_wmask_eff_c  = mosaic_csr_pkg::MOSAIC_CSR_WMASK_VSEPC |
                                (chimera_byte_pc_en_c ? 64'h1 : 64'h0);
  `endif

  // ----------------------------------------------------------- next-state view
  //
  // Strict priority: trap, then MRET, then the retiring CSR write. The counters
  // are part of the same chain so a trap cannot be accompanied by a counter write
  // from the instruction it is pre-empting.
  always_comb begin
    mstatus_d  = mstatus_q;
    mie_d      = mie_q;
    mtvec_d    = mtvec_q;
    mscratch_d = mscratch_q;
    mepc_d     = mepc_q;
    mcause_d   = mcause_q;
    mtval_d    = mtval_q;
    mcycle_d   = mcycle_q;
    minstret_d = minstret_q;
    ztso_en_d        = ztso_en_q;
    pg16k_en_d       = pg16k_en_q;
    vs_pg16k_en_d    = vs_pg16k_en_q;
    g_pg16k_en_d     = g_pg16k_en_q;
    pg16k_split_en_d = pg16k_split_en_q;
    hcfg_mmu_deleg_d = hcfg_mmu_deleg_q;
    mseccfg_d           = mseccfg_q;
    seed_lfsr_d         = seed_lfsr_q;
    scfg_chimera_d      = scfg_chimera_q;
    mchimera_cfg_lock_d = mchimera_cfg_lock_q;
    slinmem_base_d   = slinmem_base_q;
    slinmem_limit_d  = slinmem_limit_q;
    ssys_intercept_d = ssys_intercept_q;
    hptw_guest_fmt_d   = hptw_guest_fmt_q;
    hptw_cfg_d         = hptw_cfg_q;
    hptw_ttbr1_d       = hptw_ttbr1_q;
    hptw_la_pwc_d      = hptw_la_pwc_q;
    sguest_base0_d     = sguest_base0_q;
    sguest_base1_d     = sguest_base1_q;
    sguest_base1_alt_d = sguest_base1_alt_q;
    ml2uoc_cfg_d       = ml2uoc_cfg_q;
    ml2uoc_base_d      = ml2uoc_base_q;
    ml2uoc_mask_d      = ml2uoc_mask_q;
    uchimera_handler_d    = uchimera_handler_q;
    uchimera_exit_pc_d    = uchimera_exit_pc_q;
    uchimera_exit_info_d  = uchimera_exit_info_q;
    uchimera_saved_mode_d = uchimera_saved_mode_q;
    uchimera_ret_pc_d     = uchimera_ret_pc_q;
    mhook_mask_match_d    = mhook_mask_match_q;
    mhook_ctrl_d          = {mhook_ctrl_q[21:20], 1'b0, mhook_ctrl_q[18:0]};
    mhook_target_pc_d     = mhook_target_pc_q;
    v31_cfg_d             = v31_cfg_q;
    v31_data0_d           = v31_data0_q;
    v31_cmd_d             = v31_cmd_q;
    medeleg_d  = medeleg_q;
    mideleg_d  = mideleg_q;
    mcounteren_d = mcounteren_q;
    fcsr_d     = fcsr_q;
    `ifdef MOSAIC_CSR_HAS_STIMECMP
      menvcfg_d  = menvcfg_q;
      stimecmp_d = stimecmp_q;
    `endif
    `ifdef MOSAIC_CSR_HAS_SSCOFPMF
      mhpmevent3_d = mhpmevent3_q;
      mhpmevent4_d = mhpmevent4_q;
      mhpmevent5_d = mhpmevent5_q;
      mhpmevent6_d = mhpmevent6_q;
      mhpmevent7_d = mhpmevent7_q;
      `ifdef MOSAIC_CSR_HAS_HPM
        hpmcounter3_d = hpmcounter3_q;
        hpmcounter4_d = hpmcounter4_q;
        hpmcounter5_d = hpmcounter5_q;
        hpmcounter6_d = hpmcounter6_q;
        hpmcounter7_d = hpmcounter7_q;
      `endif
    `endif
    `ifdef MOSAIC_CSR_HAS_S
      stvec_d    = stvec_q;
      sscratch_d = sscratch_q;
      sepc_d     = sepc_q;
      scause_d   = scause_q;
      stval_d    = stval_q;
      satp_d     = satp_q;
      senvcfg_d  = senvcfg_q;
      scounteren_d = scounteren_q;
    `endif
    `ifdef MOSAIC_CSR_HAS_H
      hstatus_d    = hstatus_q;
      hedeleg_d    = hedeleg_q;
      hideleg_d    = hideleg_q;
      hie_d        = hie_q;
      hvip_d       = hvip_q;
      hcounteren_d = hcounteren_q;
      htimedelta_d  = htimedelta_q;
      `ifdef MOSAIC_CSR_HAS_STIMECMP
        henvcfg_d = henvcfg_q;
        vstimecmp_d = vstimecmp_q;
      `endif
      htval_d      = htval_q;
      htinst_d     = htinst_q;
      mtinst_d     = mtinst_q;
      mtval2_d     = mtval2_q;
      hgatp_d      = hgatp_q;
      vsstatus_d   = vsstatus_q;
      vstvec_d     = vstvec_q;
      vsscratch_d  = vsscratch_q;
      vsepc_d      = vsepc_q;
      vscause_d    = vscause_q;
      vstval_d     = vstval_q;
      vsatp_d      = vsatp_q;
    `endif
    `ifdef MOSAIC_CSR_HAS_STATEEN
      mstateen0_d = mstateen0_q;
      mstateen1_d = mstateen1_q;
      mstateen2_d = mstateen2_q;
      mstateen3_d = mstateen3_q;
      hstateen0_d = hstateen0_q;
      hstateen1_d = hstateen1_q;
      hstateen2_d = hstateen2_q;
      hstateen3_d = hstateen3_q;
    `endif
    priv_d     = priv_q;
    v_d        = v_q;

    if (trap_valid_i) begin
      // ---------------------------------------------------------- trap entry
      //
      // Where the trap goes is decided here, because the delegation registers
      // live here: "setting a bit in medeleg or mideleg will delegate the
      // corresponding trap, when occurring in S-mode or U-mode, to the S-mode
      // trap handler", and "Traps never transition from a more-privileged mode
      // to a less-privileged mode. For example, if M-mode has delegated
      // illegal-instruction exceptions to S-mode, and M-mode software later
      // executes an illegal instruction, the trap is taken in M-mode". So the
      // delegation bit only applies when the trap is taken from S or U.
      //
      // With V=1 the route has one more step (src/hypervisor.tex L3040-L3044):
      // "When a trap occurs in VS-mode or VU-mode, it goes to M-mode, unless
      // delegated by medeleg or mideleg, in which case it goes to HS-mode,
      // unless further delegated by hedeleg or hideleg, in which case it goes
      // to VS-mode." `trap_deleg_vs_o` is that third step and is only ever true
      // when V=1; a trap from V=0 keeps the old two-way decision.
      `ifdef MOSAIC_CSR_HAS_H
      if (trap_deleg_vs_o) begin
        // Trap into VS-mode (L3093-L3099): "When a trap is taken into VS-mode,
        // vsstatus.SPP is set according to Table h-vspp. Register hstatus and
        // the HS-level sstatus are not modified, and the virtualization mode V
        // remains 1. A trap into VS-mode also writes fields SPIE and SIE in
        // vsstatus and writes CSRs vsepc, vscause, and vstval."
        vsstatus_d = (vsstatus_q & ~(VSSTATUS_SIE | VSSTATUS_SPIE | VSSTATUS_SPP | W22_SSTATUS_EXTRA))
                   | (vsstatus_q[1] ? VSSTATUS_SPIE : 64'd0)
                   | (priv_q[0] ? VSSTATUS_SPP : 64'd0)
                   | ((ENABLE_W22_CSRS && cfi_elp_i) ? MSTATUS_SPELP : 64'd0);
        vsepc_d    = trap_epc_i & vsepc_wmask_eff_c;
        vscause_d  = trap_cause_vs_c;
        vstval_d   = trap_tval_i;
`ifdef MOSAIC_CSR_MUTANT_VU_TRAP_STAYS_U
        priv_d     = priv_q;
`else
        priv_d     = mosaic_csr_pkg::MOSAIC_PRIV_S;
`endif
        v_d        = 1'b1;
      end else
      `endif
      `ifdef MOSAIC_CSR_HAS_S
      if (trap_deleg_o) begin
        // Trap into S-mode: SPP <- the mode the trap was taken from (one bit),
        // SPIE <- SIE, SIE <- 0, and the trap frame is the supervisor's.
        mstatus_d = (mstatus_q & ~(MSTATUS_SIE | MSTATUS_SPIE | MSTATUS_SPP | W22_SSTATUS_EXTRA))
                  | (mstatus_q[1] ? MSTATUS_SPIE : 64'd0)
                  | (priv_q[0] ? MSTATUS_SPP : 64'd0)
                  | ((ENABLE_W22_CSRS && cfi_elp_i) ? MSTATUS_SPELP : 64'd0);
        sepc_d    = trap_epc_i & sepc_wmask_eff_c;
        scause_d  = trap_cause_i;
        stval_d   = trap_tval_i;
`ifdef MOSAIC_CSR_HAS_H
`ifndef MOSAIC_CSR_MUTANT_HTVAL_NO_TRAP_WRITE
        // A trap into HS-mode writes htval alongside stval: src/hypervisor.tex
        // L1032-L1034 "When a trap is taken into HS-mode, htval is written with
        // additional exception-specific information, alongside stval" and
        // L1053-L1057 "When a guest-page-fault trap is taken into HS-mode, htval
        // is written with either zero or the guest physical address that
        // faulted, shifted right by 2 bits. For other traps, htval is set to
        // zero." The core supplies the faulting GPA>>2 on `trap_htval_i` (zero
        // for every other trap), so an HS-mode guest-page fault carries the
        // address the Shgatpa/Shtvala clauses require, and every other trap
        // clears the stale software value.
        htval_d   = trap_htval_i;
        // htinst is written alongside htval on a trap into HS-mode with the
        // transformed instruction, or the pseudoinstruction the ISA requires for
        // an implicit VS-stage access that guest-page-faulted with a nonzero
        // htval (src/hypervisor.tex L3448-L3471).
        htinst_d  = trap_htinst_i;
`endif
        // hstatus on a trap into HS (L3071-L3091): "virtualization mode V is set
        // to 0, and hstatus.SPV and sstatus.SPP are set according to Table
        // h-spp. If V was 1 before the trap, field SPVP in hstatus is set the
        // same as sstatus.SPP; otherwise, SPVP is left unchanged." GVA is set
        // for the trap classes that write a guest virtual address to stval
        // (L330-L338) and cleared for the rest.
        hstatus_d = (hstatus_q & ~(HSTATUS_SPV | HSTATUS_SPVP | HSTATUS_GVA))
                  | (v_q ? HSTATUS_SPV : 64'd0)
                  | ((v_q && priv_q[0]) ? HSTATUS_SPVP
                                        : (v_q ? 64'd0 : (hstatus_q & HSTATUS_SPVP)))
                  | (((v_q || trap_gva_i) && trap_writes_va_c) ? HSTATUS_GVA : 64'd0);
        v_d       = 1'b0;
`endif
        priv_d    = mosaic_csr_pkg::MOSAIC_PRIV_S;
      end else
      `endif
      begin
        // Trap into M-mode: MPIE <- MIE, MIE <- 0, MPP <- the mode the trap was
        // taken from; mepc <- the interrupted PC with its read-only low bits
        // forced zero; mcause <- the cause; mtval <- the trap value.
        //
        // With the hypervisor extension this also writes MPV and GVA
        // (src/hypervisor.tex L3046-L3060): "the MPV bit ... is set to the value
        // of the virtualization mode V at the time of the trap" and GVA is set
        // for a trap that writes a guest virtual address to mtval. V is cleared.
        mstatus_d = (mstatus_q & ~(MSTATUS_MIE | MSTATUS_MPIE | MSTATUS_MPP | (ENABLE_W22_CSRS ? MSTATUS_MPELP : 64'd0)))
                  | (mstatus_q[3] ? MSTATUS_MPIE : 64'd0)
                  | ({{62{1'b0}}, priv_q} << 11)
                  | ((ENABLE_W22_CSRS && cfi_elp_i) ? MSTATUS_MPELP : 64'd0);
`ifdef MOSAIC_CSR_HAS_H
        // Field GVA is set "for any trap (breakpoint, address misaligned,
        // access fault, page fault, or guest-page fault) that writes a guest
        // virtual address to mtval" (src/hypervisor.tex L2182-L2188). A trap
        // from V=1 writes the guest virtual address to mtval, and so does an
        // explicit HLV/HLVX/HSV access's fault even though it executes with
        // V=0: that case is what `trap_gva_i` carries. A plain M/HS access
        // fault writes a *host* address to mtval and leaves GVA 0.
        mstatus_d = (mstatus_d & ~(MSTATUS_MPV | MSTATUS_GVA))
                  | (v_q ? MSTATUS_MPV : 64'd0)
                  | (((v_q || trap_gva_i) && trap_writes_va_c) ? MSTATUS_GVA : 64'd0);
        // The implicit VS-PTE fault pseudoinstruction is required for M and
        // HS delivery alike when the shifted GPA is nonzero.
`ifndef MOSAIC_CSR_MUTANT_MTINST_NO_TRAP_WRITE
        mtinst_d = trap_htinst_i;
        mtval2_d = trap_htval_i;
`endif
        v_d       = 1'b0;
`endif
`ifdef MOSAIC_CSR_MUTANT_MEPC_IALIGN32
        // NEGATIVE CONTROL (EX-034): the trap epc is masked with the IALIGN=32
        // rule even for a profile that claims C, so bit 1 of a trap taken on a
        // 2-mod-4 PC is lost and mepc no longer names the faulting instruction.
        // The shipping build uses the generated mask, which follows the profile.
        mepc_d    = trap_epc_i & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MEPC & ~64'h2;
`else
        mepc_d    = trap_epc_i & mepc_wmask_eff_c;
`endif
        mcause_d  = trap_cause_i;
        mtval_d   = trap_tval_i;
        priv_d    = mosaic_csr_pkg::MOSAIC_PRIV_M;
      end
    end else if (mret_valid_i) begin
      // ------------------------------------------------------------- MRET
      //
      // "When executing an xRET instruction, supposing xPP holds the value y,
      // xIE is set to xPIE; the privilege mode is changed to y; xPIE is set to
      // 1; and xPP is set to the least-privileged supported mode (U if U-mode is
      // implemented, else M). If y != M, xRET also sets MPRV=0."
      mstatus_d = (mstatus_q & ~(MSTATUS_MIE | MSTATUS_MPIE | MSTATUS_MPP | MSTATUS_MPRV | (ENABLE_W22_CSRS ? MSTATUS_MPELP : 64'd0)))
                | (mstatus_q[7] ? MSTATUS_MIE : 64'd0)
                | MSTATUS_MPIE
                | ({{62{1'b0}}, mosaic_csr_pkg::MOSAIC_PRIV_LEAST} << 11)
                | ((mstatus_q[12:11] != mosaic_csr_pkg::MOSAIC_PRIV_M) ? 64'd0 : (mstatus_q & MSTATUS_MPRV));
      priv_d    = mstatus_q[12:11];
`ifdef MOSAIC_CSR_HAS_H
      // "When an MRET instruction is executed, the virtualization mode V is set
      // to MPV, unless MPP=3, in which case V remains 0" (src/hypervisor.tex
      // L2175-L2180), and "MRET then in mstatus sets MPV=0, MPP=0, MIE=MPIE, and
      // MPIE=1" (L3546-L3551). The MPV term is cleared here; the MPP=3 test uses
      // the *pre-MRET* MPP, the mode MRET returns to.
      mstatus_d = mstatus_d & ~MSTATUS_MPV;
      v_d       = (mstatus_q[12:11] == mosaic_csr_pkg::MOSAIC_PRIV_M) ? 1'b0
                                                                     : mstatus_q[39];
`else
      // A profile without H has no MPV and V is always 0; `v_d` is left at its
      // default (v_q) above, which is a constant 0 there.
`endif
    end else if (sret_valid_i) begin
      // ------------------------------------------------------------- SRET
      //
      // Same field rule with the supervisor stack: SIE <- SPIE, SPIE <- 1,
      // SPP <- the least-privileged supported mode, and MPRV is cleared because
      // SRET always returns to a mode less privileged than M.
`ifdef MOSAIC_CSR_MUTANT_SRET_NO_RESTORE
      // NEGATIVE CONTROL (boot.p1_contract): SRET returns but restores nothing:
      // SIE is not reloaded from SPIE, SPIE/SPP are not updated and the
      // privilege does not move. The case observes sstatus.SIE == 0 after the
      // first `sret` and fails with that named check.
      mstatus_d = mstatus_q;
      priv_d    = priv_q;
`else
`ifdef MOSAIC_CSR_HAS_H
      if (v_q) begin
        // SRET in VS-mode (src/hypervisor.tex L3564-L3566): "When executed in
        // VS-mode (i.e., V=1), SRET sets the privilege mode according to Table
        // h-vspp, in vsstatus sets SPP=0, SIE=SPIE, and SPIE=1, and lastly sets
        // pc=vsepc." V stays 1 and hstatus/sstatus are untouched.
        vsstatus_d = (vsstatus_q & ~(VSSTATUS_SIE | VSSTATUS_SPIE | VSSTATUS_SPP | W22_SSTATUS_EXTRA))
                   | (vsstatus_q[5] ? VSSTATUS_SIE : 64'd0)
                   | VSSTATUS_SPIE;
        priv_d     = {1'b0, vsstatus_q[8]};   // SPP is one bit: 0 = U, 1 = S
        v_d        = 1'b1;
      end else
`endif
      begin
        // SRET when V=0: "SRET first determines what the new privilege mode
        // will be according to the values in hstatus.SPV and sstatus.SPP ...
        // SRET then sets hstatus.SPV=0, and in sstatus sets SPP=0, SIE=SPIE,
        // and SPIE=1" (src/hypervisor.tex L3557-L3563). Without H there is no
        // SPV and V stays 0, so the `ifdef` term is absent and the base rule is
        // bit-identical to before.
        mstatus_d = (mstatus_q & ~(MSTATUS_SIE | MSTATUS_SPIE | MSTATUS_SPP | MSTATUS_MPRV | W22_SSTATUS_EXTRA))
                  | (mstatus_q[5] ? MSTATUS_SIE : 64'd0)
                  | MSTATUS_SPIE
                  | (mosaic_csr_pkg::MOSAIC_PRIV_LEAST[0] ? MSTATUS_SPP : 64'd0);
`ifdef MOSAIC_CSR_HAS_H
        // New privilege = (SPV, SPP) encoded per Table h-spp: (0,0)=U, (0,1)=HS,
        // (1,0)=VU, (1,1)=VS. The nominal privilege is SPP alone and V is
        // restored from SPV, which is then cleared.
        priv_d    = {1'b0, mstatus_q[8]};
        v_d       = (hstatus_q & HSTATUS_SPV) != 64'd0;
        hstatus_d = hstatus_q & ~HSTATUS_SPV;
`else
        priv_d    = {1'b0, mstatus_q[8]};   // SPP is one bit: 0 = U, 1 = S
`endif
      end
`endif
    end else if (wr_accept) begin
      case (csr_addr_i)
`ifdef MOSAIC_CSR_MUTANT_NO_FIELD_MASK
        // MUTANT: the mstatus write does not apply the generated field mask, so
        // a value whose bits the profile declares unmodifiable lands in the
        // register. The mask is not written here -- it is generated from
        // config/csr/mode_m.json -- which is why this control is about the
        // *use* of the mask and not about a table that could drift.
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATUS:
          mstatus_d = csr_op_result;
`else
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATUS:
          mstatus_d = (mstatus_q & ~(mosaic_csr_pkg::MOSAIC_CSR_WMASK_MSTATUS | W22_MSTATUS_EXTRA))
                    | (csr_op_result & (mosaic_csr_pkg::MOSAIC_CSR_WMASK_MSTATUS | W22_MSTATUS_EXTRA));
`endif
        // F/D (I-050): fflags, frm and fcsr are three addresses over one 8-bit
        // register. A write to one leaves the other field's bits alone, and the
        // field masks come from the generated table rather than from literals.
        // The fflags bits are ORed with the flags of the FP operations that
        // commit in the same cycle (the core orders them against this write)
        // after the case, so a write here and a retiring FP operation cannot
        // lose either one.
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_FCSR:
          fcsr_d = (fcsr_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_FCSR[7:0])
                 | (csr_op_result[7:0] & mosaic_csr_pkg::MOSAIC_CSR_WMASK_FCSR[7:0]);
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_FFLAGS:
          fcsr_d = (fcsr_q & ~{3'b000, mosaic_csr_pkg::MOSAIC_CSR_WMASK_FFLAGS[4:0]})
                 | (csr_op_result[7:0]
                    & {3'b000, mosaic_csr_pkg::MOSAIC_CSR_WMASK_FFLAGS[4:0]});
        // The frm address is a *read/write register of its own*: its three bits
        // are bits 2:0 of the write operand, and they become fcsr[7:5] because
        // that is where frm lives inside the one 8-bit register. Taking the
        // operand's bits 7:5 here -- which is where frm sits inside *fcsr*, but
        // not inside the 0x002 write -- masked every write to zero and made
        // `csrw frm` silently do nothing.
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_FRM:
          fcsr_d = (fcsr_q & ~{mosaic_csr_pkg::MOSAIC_CSR_WMASK_FRM[2:0], 5'b00000})
                 | {(csr_op_result[2:0] & mosaic_csr_pkg::MOSAIC_CSR_WMASK_FRM[2:0]),
                    5'b00000};
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MIE:
          mie_d = (mie_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MIE)
                | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MIE);
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MTVEC:
          mtvec_d = {csr_op_result[63:2], mtvec_mode_canon(csr_op_result[1:0])};
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSCRATCH: mscratch_d = csr_op_result;
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MEPC:
          mepc_d = csr_op_result & mepc_wmask_eff_c;
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MCAUSE:  mcause_d = csr_op_result;
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MTVAL:   mtval_d = csr_op_result;
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MCYCLE:  mcycle_d = csr_op_result;
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MINSTRET: minstret_d = csr_op_result;
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MEDELEG:
          medeleg_d = (medeleg_q & ~(mosaic_csr_pkg::MOSAIC_CSR_WMASK_MEDELEG |
                                     ((mosaic_csr_pkg::MOSAIC_CSR_WMASK_MEDELEG != 64'd0) ? W22_EDELEG_EXTRA : 64'd0)))
                    | (csr_op_result & (mosaic_csr_pkg::MOSAIC_CSR_WMASK_MEDELEG |
                                        ((mosaic_csr_pkg::MOSAIC_CSR_WMASK_MEDELEG != 64'd0) ? W22_EDELEG_EXTRA : 64'd0)));
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MIDELEG:
`ifdef MOSAIC_CSR_HAS_H
          // The three VS-level interrupt bits are read-only one with H
          // (src/hypervisor.tex L2263-L2271). The generated reset value carries
          // the ones and the generated write mask omits the bits, so a write
          // cannot clear them and the read view, the reset and the write
          // canonicalisation all come from the same build. No RTL constant is
          // needed: the derivation in tools/gen_manifest.py
          // (`HYPERVISOR_MIDELEG_BITS`) keys it on the profile's own H CSR
          // table.
`ifdef MOSAIC_CSR_MUTANT_MIDELEG_NOT_RO_ONE
          // NEGATIVE CONTROL (CASE=hypervisor.csr_block, phase deleg): the
          // read-only-one bits are put back into the write mask, so a write can
          // clear the VS-level interrupt delegation bits the generated reset
          // value sets. The phase's mideleg check names it.
          mideleg_d = (mideleg_q
                       & ~(mosaic_csr_pkg::MOSAIC_CSR_WMASK_MIDELEG
                           | mosaic_csr_pkg::MOSAIC_CSR_RESET_MIDELEG))
                    | (csr_op_result
                       & (mosaic_csr_pkg::MOSAIC_CSR_WMASK_MIDELEG
                          | mosaic_csr_pkg::MOSAIC_CSR_RESET_MIDELEG));
`else
          mideleg_d = (mideleg_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MIDELEG)
                    | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MIDELEG);
`endif
`else
          mideleg_d = (mideleg_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MIDELEG)
                    | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MIDELEG);
`endif
        mosaic_csr_pkg::MOSAIC_CSR_ADDR_MCOUNTEREN:
`ifdef MOSAIC_CSR_MUTANT_MCOUNTEREN_RO
          // NEGATIVE CONTROL: the counter-enable write mask is dropped, so every
          // mcounteren bit stays read-only zero. An S-mode read of an HPM counter
          // shadow is then gated off and traps, which is the defect the Zihpm ACT4
          // ELF names once the HPM counters exist. Reverts the configuration fix
          // (mcounteren_writable_bits = 0xFFFF_FFFF) at the RTL instead.
          mcounteren_d = mcounteren_q;
`else
          mcounteren_d = (mcounteren_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MCOUNTEREN)
                       | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MCOUNTEREN);
`endif
        `ifdef MOSAIC_CSR_HAS_S
          // sstatus and sie are views of mstatus and mie: the write lands in the
          // register that owns the bit, masked by the view's own writable set.
          // The V=1 substitution on the write side (src/hypervisor.tex
          // L109-L113): a write to sstatus, sie, sip, stvec, sscratch, sepc,
          // scause, stval or satp while V=1 lands in the matching VS register.
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSTATUS:
`ifdef MOSAIC_CSR_HAS_H
            if (v_q)
              vsstatus_d = (vsstatus_q & ~(mosaic_csr_pkg::MOSAIC_CSR_WMASK_SSTATUS | W22_SSTATUS_EXTRA))
                         | (csr_op_result & (mosaic_csr_pkg::MOSAIC_CSR_WMASK_SSTATUS | W22_SSTATUS_EXTRA));
            else
`endif
              mstatus_d = (mstatus_q & ~(mosaic_csr_pkg::MOSAIC_CSR_WMASK_SSTATUS | W22_SSTATUS_EXTRA))
                        | (csr_op_result & (mosaic_csr_pkg::MOSAIC_CSR_WMASK_SSTATUS | W22_SSTATUS_EXTRA));
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_SIE:
`ifdef MOSAIC_CSR_HAS_H
            if (v_q)
              hie_d = (hie_q & ~vsie_alias_mask) | vsie_write_bits;
            else
`endif
              mie_d = (mie_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_SIE)
                    | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_SIE);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_STVEC:
`ifdef MOSAIC_CSR_HAS_H
            if (v_q)
              vstvec_d = {csr_op_result[63:2], mtvec_mode_canon(csr_op_result[1:0])};
            else
`endif
              stvec_d = {csr_op_result[63:2], mtvec_mode_canon(csr_op_result[1:0])};
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_SCOUNTEREN:
            scounteren_d = (scounteren_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_SCOUNTEREN)
                         | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_SCOUNTEREN);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_SENVCFG: begin
            senvcfg_d = (senvcfg_q & ~(mosaic_csr_pkg::MOSAIC_CSR_WMASK_SENVCFG | W22_SENVCFG_EXTRA))
                      | (csr_op_result & (mosaic_csr_pkg::MOSAIC_CSR_WMASK_SENVCFG | W22_SENVCFG_EXTRA));
            // PMM (bits 33:32) is the pointer-masking enable Ssnpm installs in
            // senvcfg (Zpm 17.1.2.7; Priv "Supervisor Environment
            // Configuration (senvcfg) Register" Table 4). The field is WARL
            // with legal values 00 (PMLEN=0), 10 (PMLEN=7 on RV64) and 11
            // (PMLEN=16 on RV64), and 01 reserved. This profile implements the
            // mandatory Supm/Ssnpm set -- PMLEN=0 and 7 -- and does not claim
            // Sspm, so 11 is not a value this machine can execute either. Both
            // 01 and 11 must therefore not read back: they canonicalise to
            // disabled (00), which is the conservative legal value. The
            // generated write mask alone would let an undefined PMLEN land,
            // which is the defect CASE=pointer_mask.supm_ssnpm's legality check
            // rejects.
            senvcfg_d = canonical_envcfg(senvcfg_d);
          end
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_SSCRATCH:
`ifdef MOSAIC_CSR_HAS_H
            if (v_q) vsscratch_d = csr_op_result; else
`endif
              sscratch_d = csr_op_result;
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_SEPC:
`ifdef MOSAIC_CSR_HAS_H
            if (v_q) vsepc_d = csr_op_result & vsepc_wmask_eff_c;
            else
`endif
              sepc_d  = csr_op_result & sepc_wmask_eff_c;
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_SCAUSE:
`ifdef MOSAIC_CSR_HAS_H
            if (v_q) vscause_d = csr_op_result; else
`endif
              scause_d = csr_op_result;
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_STVAL:
`ifdef MOSAIC_CSR_HAS_H
            if (v_q) vstval_d = csr_op_result; else
`endif
              stval_d = csr_op_result;
          // satp is WARL (I-045). The honest value set is {0b0000 Bare,
          // 0b1000 Sv39}: this profile implements Sv39 and claims no other
          // paging mode, so a MODE the machine cannot execute must not read
          // back as if it could. The rule is the specification's own for a
          // WARL field with a restricted set -- "a write of any other MODE
          // leaves the entire register unmodified" -- so an unsupported MODE
          // writes nothing rather than silently selecting Sv39 or Bare.
          //
          // ASID is declared unmodifiable (config/csr/mode_su.json,
          // `unmodifiable_bits 59:44`), so the write zeroes it; the PPN is
          // storage and takes the written value. Selecting MODE=Bare is
          // required by software to zero the remaining fields, and the hardware
          // keeps whatever was written, which is one of the behaviours the
          // specification permits.
          // ASID: I-046 implements ASIDLEN = 16 (the spec's ASIDMAX for Sv39),
          // so the field is storage and takes the written value; the TLB
          // compares it exactly. PPN is storage too. The write ignores nothing
          // but an unsupported MODE.
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_SATP: begin
            // When V=1 this write lands in vsatp, which has the same WARL value
            // set as satp (Bare and Sv39 -- Shvsatpa mode parity). The
            // `v_q` test and the vsatp call exist only where the H block does;
            // a profile with S but no H has no vsatp and `v_q` is a constant 0.
`ifdef MOSAIC_CSR_HAS_H
            if (v_q) begin
              vsatp_d = vsatp_warled(csr_op_result, vsatp_q,
                                     mosaic_csr_pkg::MOSAIC_CSR_WMASK_VSATP);
            end else
`endif
            if ((csr_op_result[63:60] == 4'd0) ||
                (csr_op_result[63:60] == 4'd8) ||
                (ENABLE_SV48 && (csr_op_result[63:60] == 4'd9)) ||
                (ENABLE_SV57 && (csr_op_result[63:60] == 4'd10))) begin
              satp_d = csr_op_result;
            end else begin
              satp_d = satp_q;
            end
          end
        `endif
        // The hypervisor block (config/csr/hypervisor.json). Every register with
        // writable bits is the ordinary masked merge; the three registers whose
        // rule is not a mask are handled explicitly:
        //   * hgatp and vsatp accept only Bare (this machine has no G-stage and
        //     no VS-stage walker), so their MODE field is read-only 0 and the
        //     write canonicalises to that register's sole legal value. hgatp's
        //     generated mask is 0, so the masked merge already yields zero;
        //     vsatp's mask covers ASID/PPN only, so MODE stays at its reset 0.
        //   * vstvec's MODE field is WARL with the same reserved-encoding rule
        //     as stvec.
        //   * hip is the writable alias of hvip's VSSIP: a hip write updates
        //     hvip, never a separate hip storage.
        `ifdef MOSAIC_CSR_HAS_H
          // sip is the one substituted CSR whose V=0 write is *not* storage
          // here (it is forwarded to the interrupt unit as a view of mip), so
          // its V=1 arm has to be explicit. vsip is storage.
          `ifdef MOSAIC_CSR_HAS_S
            mosaic_csr_pkg::MOSAIC_CSR_ADDR_SIP:
              if (v_q)
`ifdef MOSAIC_CSR_MUTANT_VSIP_HVIP_CLOBBER
                // NEGATIVE CONTROL (CASE=hypervisor.csr_block, phase vs): the
                // same widened-mask merge as the vsip arm, reached through the
                // V=1 substitution of sip, so a V=1 sip.SSIP write drops
                // hvip.VSEIP. The phase's V=1 preservation check names it.
                hvip_d = (hvip_q
                          & ~(vsip_alias_mask | mosaic_csr_pkg::MOSAIC_CSR_WMASK_HVIP))
                       | (vsip_write_bits & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HVIP);
`else
                hvip_d = (hvip_q & ~vsip_alias_mask) | vsip_write_bits;
`endif
          `endif
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_MTINST: mtinst_d = csr_op_result;
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_MTVAL2: mtval2_d = csr_op_result;
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATUS: begin
            // Generated masks preserve the fixed status fields.
`ifdef MOSAIC_CSR_MUTANT_HSTATUS_NO_MASK
            // NEGATIVE CONTROL (CASE=hypervisor.csr_block): the hstatus write
            // drops the generated field mask, so a value whose bits the table
            // declares read-only (VSXL, VGEIN, VSBE) lands in the register. The
            // case's hstatus WARL check names the read-back.
            hstatus_d = csr_op_result;
`else
            hstatus_d = (hstatus_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HSTATUS)
                      | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HSTATUS);
`endif
            hstatus_d[49:48] = canonical_pmm(hstatus_d[49:48]);
          end
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HEDELEG:
`ifdef MOSAIC_CSR_MUTANT_HEDELEG_MASK
            // NEGATIVE CONTROL (CASE=hypervisor.csr_block): the hedeleg write
            // mask is dropped, so the bits the specification requires to be
            // writable (1..8,12,13,15) stay read-only zero. The case's hedeleg
            // writability check names it.
            hedeleg_d = hedeleg_q;
`else
            hedeleg_d = (hedeleg_q & ~(mosaic_csr_pkg::MOSAIC_CSR_WMASK_HEDELEG |
                                       ((mosaic_csr_pkg::MOSAIC_CSR_WMASK_HEDELEG != 64'd0) ? W22_EDELEG_EXTRA : 64'd0)))
                      | (csr_op_result & (mosaic_csr_pkg::MOSAIC_CSR_WMASK_HEDELEG |
                                          ((mosaic_csr_pkg::MOSAIC_CSR_WMASK_HEDELEG != 64'd0) ? W22_EDELEG_EXTRA : 64'd0)));
`endif
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HIDELEG:
            hideleg_d = (hideleg_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HIDELEG)
                      | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HIDELEG);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HIE:
            hie_d = (hie_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HIE)
                  | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HIE);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HCOUNTEREN:
`ifdef MOSAIC_CSR_MUTANT_HCOUNTEREN_NO_HPM_BITS
            // NEGATIVE CONTROL (CASE=hypervisor.csr_block, Shcounterenw): the
            // HPMn bits are dropped from the write mask, so the bits that must
            // be writable for the implemented hpmcounter3..7 are read-only zero.
            // The case's hcounteren Shcounterenw check names it.
            hcounteren_d = (hcounteren_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HCOUNTEREN)
                         | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HCOUNTEREN
                            & ~64'h0000_0000_0000_00f8);
`else
            hcounteren_d = (hcounteren_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HCOUNTEREN)
                         | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HCOUNTEREN);
`endif
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HTVAL:
            htval_d = (htval_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HTVAL)
                    | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HTVAL);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HTINST:
            htinst_d = (htinst_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HTINST)
                     | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HTINST);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HGATP:
`ifdef MOSAIC_CSR_MUTANT_HGATP_MODES
            // NEGATIVE CONTROL (CASE=hypervisor.csr_block): hgatp is made a
            // plain writable register, so an unsupported MODE reads back as a
            // translation mode the machine cannot execute -- the "accepts hgatp
            // writes and ignores them" defect the case rejects.
            hgatp_d = csr_op_result;
`else
            hgatp_d = hgatp_warled(csr_op_result, hgatp_q);
`endif
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HTIMEDELTA:
            htimedelta_d = (htimedelta_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HTIMEDELTA)
                        | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HTIMEDELTA);
          `ifdef MOSAIC_CSR_HAS_STIMECMP
            mosaic_csr_pkg::MOSAIC_CSR_ADDR_HENVCFG: begin
              // The fields menvcfg hierarchically zeroes are not writable while
              // their M-level counterpart is zero (a read-only-zero field cannot
              // be armed by a write that lands before the enable, and must not
              // become armed retroactively when the enable is later set). Every
              // other henvcfg field is written normally.
              henvcfg_d = (henvcfg_q & ~(mosaic_csr_pkg::MOSAIC_CSR_WMASK_HENVCFG | W22_HENVCFG_EXTRA))
                        | (csr_op_result & (mosaic_csr_pkg::MOSAIC_CSR_WMASK_HENVCFG | W22_HENVCFG_EXTRA)
                           & henvcfg_mgate);
              henvcfg_d = canonical_envcfg(henvcfg_d);
            end
            mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSTIMECMP:
              vstimecmp_d = csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_VSTIMECMP;
          `endif
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HVIP:
            hvip_d = (hvip_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HVIP)
                   | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HVIP);
`ifdef MOSAIC_CSR_MUTANT_HIP_NO_ALIAS
          // NEGATIVE CONTROL (CASE=hypervisor.csr_block): hip.VSSIP stops being
          // the alias of hvip.VSSIP -- the write is dropped, so a `csrw hvip`
          // that sets VSSIP is not visible in hip and the case's alias check
          // names it.
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HIP: ;
`else
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HIP:
            hvip_d = (hvip_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HIP)
                   | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HIP);
`endif
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSSTATUS:
            vsstatus_d = (vsstatus_q & ~(mosaic_csr_pkg::MOSAIC_CSR_WMASK_VSSTATUS | W22_SSTATUS_EXTRA))
                       | (csr_op_result & (mosaic_csr_pkg::MOSAIC_CSR_WMASK_VSSTATUS | W22_SSTATUS_EXTRA));
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSIE:
            hie_d = (hie_q & ~vsie_alias_mask) | vsie_write_bits;
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSIP:
`ifdef MOSAIC_CSR_MUTANT_VSIP_HVIP_CLOBBER
            // NEGATIVE CONTROL (CASE=hypervisor.csr_block, phase vs): the alias
            // write widens the clear mask to hvip's whole VS write mask instead
            // of the hideleg-selected alias set, so the read-only pending bits
            // the view cannot name are cleared -- a vsip.SSIP write drops
            // hvip.VSEIP. The phase's preservation checks name it. (The union
            // with vsip_alias_mask is the register mask itself, since the alias
            // set is a subset of it.)
            hvip_d = (hvip_q
                      & ~(vsip_alias_mask | mosaic_csr_pkg::MOSAIC_CSR_WMASK_HVIP))
                   | (vsip_write_bits & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HVIP);
`else
            hvip_d = (hvip_q & ~vsip_alias_mask) | vsip_write_bits;
`endif
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSTVEC:
`ifdef MOSAIC_CSR_MUTANT_VSTVEC_NO_DIRECT
            // NEGATIVE CONTROL (CASE=hypervisor.csr_block, Shvstvecd): MODE=0
            // (Direct) is forced to Vectored while every other encoding keeps its
            // own canonical form, so the reserved-encoding check still passes and
            // only the "MODE can hold Direct" check fails. This is the defect
            // Shvstvecd forbids: vstvec.MODE not capable of holding 0.
            vstvec_d = {csr_op_result[63:2],
                        (csr_op_result[1:0] == 2'b00) ? 2'b01 : mtvec_mode_canon(csr_op_result[1:0])};
`else
            vstvec_d = {csr_op_result[63:2], mtvec_mode_canon(csr_op_result[1:0])};
`endif
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSSCRATCH: vsscratch_d = csr_op_result;
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSEPC:
            vsepc_d = csr_op_result & vsepc_wmask_eff_c;
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSCAUSE:   vscause_d = csr_op_result;
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSTVAL:    vstval_d  = csr_op_result;
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_VSATP:
            vsatp_d = vsatp_warled(csr_op_result, vsatp_q,
                                   mosaic_csr_pkg::MOSAIC_CSR_WMASK_VSATP);
        `endif
        // The state-enable block (config/csr/stateen.json, Ssstateen). mstateenN
        // is the ordinary masked merge over the generated mask (mstateen0: bits
        // 62 ENVCFG and 63 SE0; mstateen1..3: bit 63). hstateenN's operand is
        // masked by the matching mstateen register as well as by its own mask,
        // because norm:mstateen_lower_priv_roz makes an hstateen bit read-only
        // zero while the mstateen bit is zero, so a write to such a bit must not
        // be stored and later become visible. sstateen0..3 have a zero mask
        // (every bit is read-only zero), so the write case has no arm for them
        // and an accepted write leaves them at zero -- which is their whole
        // legal value set.
        `ifdef MOSAIC_CSR_HAS_STATEEN
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATEEN0:
`ifdef MOSAIC_CSR_MUTANT_MSTATEEN_NO_WARL
            // NEGATIVE CONTROL (CASE=hypervisor.csr_block, Ssstateen): mstateen0
            // becomes a plain writable register, so a write of the read-only
            // low bits sticks and the register reports state-enable bits that
            // gate nothing. The case's mstateen0 WARL check names it.
            mstateen0_d = csr_op_result;
`else
            mstateen0_d = (mstateen0_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MSTATEEN0)
                        | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MSTATEEN0);
`endif
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATEEN1:
            mstateen1_d = (mstateen1_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MSTATEEN1)
                        | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MSTATEEN1);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATEEN2:
            mstateen2_d = (mstateen2_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MSTATEEN2)
                        | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MSTATEEN2);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_MSTATEEN3:
            mstateen3_d = (mstateen3_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MSTATEEN3)
                        | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MSTATEEN3);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN0:
            hstateen0_d = (hstateen0_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HSTATEEN0)
                        | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HSTATEEN0 & mstateen0_q);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN1:
            hstateen1_d = (hstateen1_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HSTATEEN1)
                        | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HSTATEEN1 & mstateen1_q);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN2:
            hstateen2_d = (hstateen2_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HSTATEEN2)
                        | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HSTATEEN2 & mstateen2_q);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_HSTATEEN3:
            hstateen3_d = (hstateen3_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_HSTATEEN3)
                        | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_HSTATEEN3 & mstateen3_q);
        `endif
        `ifdef MOSAIC_CSR_MUTANT_CYCLE_WRITABLE
          // MUTANT: the read-only shadows write through to the counters.
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_CYCLE:    mcycle_d = csr_op_result;
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_INSTRET:  minstret_d = csr_op_result;
        `endif
        // RVA23 environment and timer storage; field WARL canonicalization
        // preserves supported CBO/PMM enables and their hierarchy.
        // mhpmevent is WARL over OF/MINH/SINH/UINH; mhpmcounter is the
        // writable backing of the hpmcounter shadow, and its write follows the
        // mcycle rule -- the written value is what the counter has at this edge
        // and the edge's own event tick is added on top (see the header).
        `ifdef MOSAIC_CSR_HAS_STIMECMP
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_MENVCFG: begin
            menvcfg_d = (menvcfg_q & ~(mosaic_csr_pkg::MOSAIC_CSR_WMASK_MENVCFG | W22_MENVCFG_EXTRA))
                      | (csr_op_result & (mosaic_csr_pkg::MOSAIC_CSR_WMASK_MENVCFG | W22_MENVCFG_EXTRA));
            menvcfg_d = canonical_envcfg(menvcfg_d);
          end
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_STIMECMP: begin
            `ifdef MOSAIC_CSR_HAS_H
              `ifdef MOSAIC_CSR_MUTANT_VSTIMECMP_ALIAS_TO_HS
                stimecmp_d = csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_STIMECMP;
              `else
                if (v_q)
                  vstimecmp_d = csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_VSTIMECMP;
                else
                  stimecmp_d = csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_STIMECMP;
              `endif
            `else
              stimecmp_d = csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_STIMECMP;
            `endif
          end
        `endif
        `ifdef MOSAIC_CSR_HAS_SSCOFPMF
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT3:
            mhpmevent3_d = (mhpmevent3_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MHPMEVENT3)
                         | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MHPMEVENT3);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT4:
            mhpmevent4_d = (mhpmevent4_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MHPMEVENT4)
                         | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MHPMEVENT4);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT5:
            mhpmevent5_d = (mhpmevent5_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MHPMEVENT5)
                         | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MHPMEVENT5);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT6:
            mhpmevent6_d = (mhpmevent6_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MHPMEVENT6)
                         | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MHPMEVENT6);
          mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMEVENT7:
            mhpmevent7_d = (mhpmevent7_q & ~mosaic_csr_pkg::MOSAIC_CSR_WMASK_MHPMEVENT7)
                         | (csr_op_result & mosaic_csr_pkg::MOSAIC_CSR_WMASK_MHPMEVENT7);
          `ifdef MOSAIC_CSR_HAS_HPM
            mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER3: hpmcounter3_d = csr_op_result;
            mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER4: hpmcounter4_d = csr_op_result;
            mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER5: hpmcounter5_d = csr_op_result;
            mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER6: hpmcounter6_d = csr_op_result;
            mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER7: hpmcounter7_d = csr_op_result;
          `endif
        `endif
        // Wave 13B-5: per-hart dynamic Ztso enable (`mcfg_ztso` bit 0, WARL).
        CSR_MCFG_ZTSO: ztso_en_d  = csr_op_result[0];
        // Wave 25 R16: reset-sticky monotonic Chimera config lock (`mcfg_chimera`, 0x7C3:
        //   00 = unlocked, 01 = switch-only A/B, 11 = full-lock; 10 canonicalizes to 11).
        CSR_MCFG_CHIMERA: if (ENABLE_W22_CSRS) begin
          mchimera_cfg_lock_d = (mchimera_cfg_lock_q[1] || csr_op_result[1])
                                ? 2'b11
                                : (mchimera_cfg_lock_q | csr_op_result[1:0]);
        end
        // W4 v3.0: M-mode-only Secure L2-UOC config (`lock` bit [1] is write-once sticky
        // until reset; once locked, all writes to cfg/base/mask are ignored).
        CSR_ML2UOC_CFG: if (ENABLE_W22_CSRS && !ml2uoc_cfg_q[1]) begin
          ml2uoc_cfg_d = csr_op_result[1:0];
        end
        CSR_ML2UOC_BASE: if (ENABLE_W22_CSRS && !ml2uoc_cfg_q[1]) begin
          ml2uoc_base_d = {csr_op_result[63:12], 12'd0};
        end
        CSR_ML2UOC_MASK: if (ENABLE_W22_CSRS && !ml2uoc_cfg_q[1]) begin
          ml2uoc_mask_d = csr_op_result;
        end
        // W4 v3.1: M-mode write-locked Slot-0 Hook CAM CSRs (bit 20 = sticky lock until reset).
        CSR_MHOOK_MASK_MATCH: if (ENABLE_W22_CSRS && !mhook_ctrl_q[20]) begin
          mhook_mask_match_d = csr_op_result;
        end
        CSR_MHOOK_CTRL: if (ENABLE_W22_CSRS && !mhook_ctrl_q[20]) begin
          mhook_ctrl_d = {csr_op_result[21:20], 1'b0, csr_op_result[18:0]};
        end
        CSR_MHOOK_TARGET_PC: if (ENABLE_W22_CSRS && !mhook_ctrl_q[20]) begin
          mhook_target_pc_d = {csr_op_result[63:1], 1'b0};
        end
        `ifdef MOSAIC_CSR_HAS_S
        // Wave 20A / Wave 22: per-hart hybrid 4KB/16KB MMU granule control (`mcfg_mmu` 0x7C2).
        CSR_MCFG_MMU: if (ENABLE_PG16K) begin
          pg16k_en_d = csr_op_result[0];
          if (ENABLE_W22_CSRS) begin
            vs_pg16k_en_d    = csr_op_result[1];
            g_pg16k_en_d     = csr_op_result[2];
            pg16k_split_en_d = csr_op_result[3];
            hcfg_mmu_deleg_d = csr_op_result[4];
          end
        end
        // Wave 22 + Wave 25 + W4 v3.0/v3.1: S-mode Chimera context, TLS/segment & Pack v3 loader CSRs (0x5C0..0x5CA).
        CSR_SCFG_CHIMERA:       if (ENABLE_W22_CSRS) scfg_chimera_d     = csr_op_result[15:0];
        CSR_SLINMEM_BASE:       if (ENABLE_W22_CSRS) slinmem_base_d     = csr_op_result;
        CSR_SLINMEM_LIMIT:      if (ENABLE_W22_CSRS) slinmem_limit_d    = csr_op_result;
        CSR_SSYS_INTERCEPT:     if (ENABLE_W22_CSRS) ssys_intercept_d   = csr_op_result;
        CSR_SGUEST_BASE0:       if (ENABLE_W22_CSRS) sguest_base0_d     = csr_op_result;
        CSR_SGUEST_BASE1:       if (ENABLE_W22_CSRS) sguest_base1_d     = csr_op_result;
        CSR_SGUEST_BASE1_ALT:   if (ENABLE_W22_CSRS) sguest_base1_alt_d = csr_op_result;
        CSR_SCHIMERA_V31_CFG:   if (ENABLE_W22_CSRS && (mchimera_cfg_lock_q != 2'b11)) v31_cfg_d   = csr_op_result;
        CSR_SCHIMERA_V31_DATA0: if (ENABLE_W22_CSRS && (mchimera_cfg_lock_q == 2'b00)) v31_data0_d = csr_op_result;
        CSR_SCHIMERA_V31_CMD:   if (ENABLE_W22_CSRS && (mchimera_cfg_lock_q != 2'b11)) v31_cmd_d   = csr_op_result;
        `endif
        `ifdef MOSAIC_CSR_HAS_H
        // Wave 22: HS-mode delegated `hcfg_mmu` (0x6C0) controlling {g_pg16k_en, vs_pg16k_en}.
        CSR_HCFG_MMU: if (ENABLE_W22_CSRS && ENABLE_PG16K) begin
          vs_pg16k_en_d = csr_op_result[0];
          g_pg16k_en_d  = csr_op_result[1];
        end
        // W4 v3.0: H/M-mode dual-format PTW selector (`hptw_guest_fmt`, 0x6C1).
        CSR_HPTW_GUEST_FMT: if (ENABLE_W22_CSRS) begin
          hptw_guest_fmt_d = csr_op_result[1:0];
        end
        // W4 v3.1: H/M-mode multi-radix MMU descriptor CSRs (0x6C2..0x6C4).
        CSR_HPTW_CFG: if (ENABLE_W22_CSRS) begin
          hptw_cfg_d        = {csr_op_result[39:24], 1'b0, csr_op_result[22:0]};
          // WARL arm_granule[5:4]: 2'd3 canonicalizes to 2'd0 (4 KiB).
          if (csr_op_result[5:4] == 2'd3) begin
            hptw_cfg_d[5:4] = 2'd0;
          end
        end
        CSR_HPTW_TTBR1: if (ENABLE_W22_CSRS) begin
          hptw_ttbr1_d = csr_op_result[43:0];
        end
        CSR_HPTW_LA_PWC: if (ENABLE_W22_CSRS) begin
          hptw_la_pwc_d = csr_op_result;
        end
        `endif
        // Wave 22 + W4 v3.1: Smepmp + Smmpm `mseccfg` (0x747): MML/MMWP sticky once set;
        // RLB sticky-0 whenever any locked PMP entry exists and RLB is currently 0;
        // PMM[33:32] WARL via canonical_pmm (00=Off, 10=7b, 11=16b when PMM_PMLEN16_EN).
        CSR_MSECCFG: if (ENABLE_W22_CSRS) begin
          mseccfg_d        = 64'd0;
          mseccfg_d[0]     = mseccfg_q[0] | csr_op_result[0];
          mseccfg_d[1]     = mseccfg_q[1] | csr_op_result[1];
          mseccfg_d[2]     = (pmp_any_locked_i && !mseccfg_q[2]) ? 1'b0 : csr_op_result[2];
          mseccfg_d[8]     = csr_op_result[8];
          mseccfg_d[9]     = csr_op_result[9];
          mseccfg_d[10]    = csr_op_result[10];
          mseccfg_d[33:32] = canonical_pmm(csr_op_result[33:32]);
        end
        // Wave 22: Zkr `seed` (0x015) — advance conditioned 16-bit Galois LFSR on access.
        CSR_SEED: if (ENABLE_W22_CSRS) begin
          seed_lfsr_d = (({seed_lfsr_q[14:0],
                           seed_lfsr_q[15] ^ seed_lfsr_q[13] ^ seed_lfsr_q[12] ^ seed_lfsr_q[10]}
                         ^ mcycle_q[15:0] ^ entropy_seed_i ^ csr_op_result[15:0]) == 16'd0)
                        ? 16'hBEEF
                        : ({seed_lfsr_q[14:0],
                            seed_lfsr_q[15] ^ seed_lfsr_q[13] ^ seed_lfsr_q[12] ^ seed_lfsr_q[10]}
                          ^ mcycle_q[15:0] ^ entropy_seed_i ^ csr_op_result[15:0]);
        end
        // W4 v4.0: User-mode CHIMERA.UEXIT fast-exit CSRs (0x800..0x802, 64b U/S/M R/W;
        // uchimera_handler is WARL 2-byte aligned per C-extension PC alignment, while
        // uchimera_exit_pc preserves bit [0] for byte-aligned guest ISAs).
        CSR_UCHIMERA_HANDLER:    if (ENABLE_W22_CSRS) uchimera_handler_d    = {csr_op_result[63:1], 1'b0};
        CSR_UCHIMERA_EXIT_PC:    if (ENABLE_W22_CSRS) uchimera_exit_pc_d    = csr_op_result;
        CSR_UCHIMERA_EXIT_INFO:  if (ENABLE_W22_CSRS) uchimera_exit_info_d  = csr_op_result;
        CSR_UCHIMERA_SAVED_MODE: if (ENABLE_W22_CSRS) uchimera_saved_mode_d = csr_op_result[7:0];
        CSR_UCHIMERA_RET_PC:     if (ENABLE_W22_CSRS) uchimera_ret_pc_d     = csr_op_result;
        // medeleg and mideleg need no arm here: the generator gives them a write
        // mask of 0, because p0 has no S or U mode for a delegation target to be,
        // so an accepted write canonicalises to zero by construction. mip has no
        // state in this module either -- its write is forwarded on mip_we_o.
        default: ;
      endcase
    end

    // W4 v4.0: Atomic hardware CHIMERA.UEXIT commit (zero kernel trap):
    // latches exact guest PC (preserving bit [0]) and exit descriptor, and clears
    // scfg_chimera_q[10:3] (mode_key -> 0) to resume Native RV64 in 1 cycle.
    if (ENABLE_W22_CSRS && uexit_commit_i &&
        !trap_valid_i && !mret_valid_i && !sret_valid_i) begin
      uchimera_exit_pc_d   = uexit_pc_i;
      uchimera_exit_info_d = uexit_info_i;
      scfg_chimera_d[10:3] = 8'd0;
    end
    // W4 v3.1 Phase 4B: Atomic same-privilege U -> U CALL_NATIVE / CHIMERA.RET commit:
    // CALL_NATIVE saves active mode_key + return PC and switches mode_key -> 0 (Native RV64);
    // CHIMERA.RET restores mode_key <- uchimera_saved_mode_q in 1 cycle with zero kernel trap!
    if (ENABLE_W22_CSRS && call_native_commit_i &&
        !trap_valid_i && !mret_valid_i && !sret_valid_i && !uexit_commit_i) begin
      uchimera_saved_mode_d = scfg_chimera_q[10:3];
      uchimera_ret_pc_d     = call_native_ret_pc_i;
      scfg_chimera_d[10:3]  = 8'd0;
    end else if (ENABLE_W22_CSRS && chimera_ret_commit_i &&
        !trap_valid_i && !mret_valid_i && !sret_valid_i && !uexit_commit_i) begin
      scfg_chimera_d[10:3]  = uchimera_saved_mode_q;
      uchimera_saved_mode_d = 8'd0;
    end

    `ifdef MOSAIC_CSR_MUTANT_MIE_KEPT
      if (trap_valid_i) begin
        // MUTANT: MPIE is updated but MIE is left set.
        mstatus_d = (mstatus_q & ~MSTATUS_MPIE)
                  | (mstatus_q[3] ? MSTATUS_MPIE : 64'd0)
                  | MSTATUS_MPP;
      end
    `endif

    `ifdef MOSAIC_CSR_MUTANT_MRET_NO_RESTORE
      if (mret_valid_i) begin
        // MUTANT: MPIE <- 1 but MIE is not restored from MPIE.
        mstatus_d = (mstatus_q & ~MSTATUS_MPIE) | MSTATUS_MPIE | MSTATUS_MPP;
      end
    `endif

    `ifdef MOSAIC_CSR_MUTANT_MPP_CLEARED
      if (trap_valid_i) begin
        // MUTANT: MPP is cleared instead of becoming the current privilege.
        mstatus_d = mstatus_d & ~MSTATUS_MPP;
      end
    `endif

    `ifdef MOSAIC_CSR_MUTANT_CYCLE_WRITE_LANDS
      // MUTANT: a write to a read-only cycle/instret shadow is still refused at
      // the port (csr_wr_illegal_o rises, so that report stays correct) but the
      // value lands in the counter anyway. This is the state half of "the
      // counters are writable when they should be a read-only shadow", separated
      // from the report half so the test has to catch the state change itself.
      if (csr_we_i && !trap_valid_i && !mret_valid_i) begin
        if (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_CYCLE) begin
          mcycle_d = csr_op_result;
        end
        if (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_INSTRET) begin
          minstret_d = csr_op_result;
        end
      end
    `endif

    // F/D (I-050): the flags of the FP operations that commit in this cycle are
    // ORed into fflags after any software write, so a `csrw fcsr` and a retiring
    // `fadd` in the same cycle keep both contributions. The core orders the OR
    // against a same-cycle fcsr write by suppressing the flags of operations
    // older than it, so the OR is always the younger contribution.
    fcsr_d[4:0] = fcsr_d[4:0] | fp_fflags_or_i;

    // F/D (I-050): an instruction that modifies FP state sets mstatus.FS =
    // Dirty (11) when it commits. It is a set, never a clear, so a same-cycle
    // software write to mstatus loses to the dirty transition -- the
    // conservative direction. The trap and MRET paths above rewrite only
    // MIE/MPIE/MPP (and SIE/SPIE/SPP), so FS has exactly this one writer besides
    // software.
    if (fp_fs_dirty_i || (wr_accept && fp_csr_access_c) || (|fp_fflags_or_i)) begin
`ifdef MOSAIC_CSR_MUTANT_FS_NO_DIRTY
      // MUTANT (control for CASE=fp.precise_flags_and_boxing): an instruction
      // that modifies FP state does NOT set mstatus.FS to Dirty, so the machine
      // claims its FP state is clean after an FP write.
`else
      mstatus_d = mstatus_d | MSTATUS_FS;
`ifdef MOSAIC_CSR_HAS_H
`ifndef MOSAIC_CSR_MUTANT_GUEST_FS_DIRTY_MISSING
      if (v_q) vsstatus_d = vsstatus_d | MSTATUS_FS;
`endif
`endif
`endif
    end

    // V (I-059): an instruction that modifies vector state sets mstatus.VS =
    // Dirty when it commits. Same set-never-clear rule as FS.
    if (vec_vs_dirty_i) begin
      mstatus_d = mstatus_d | MSTATUS_VS;
`ifdef MOSAIC_CSR_HAS_H
`ifndef MOSAIC_CSR_MUTANT_GUEST_VS_DIRTY_MISSING
      if (v_q) vsstatus_d = vsstatus_d | MSTATUS_VS;
`endif
`endif
    end

    // Sscofpmf (I-093): a hardware overflow sets the counter's OF bit. Like FS
    // and VS it is a set, never a clear, so a same-cycle software write that
    // tried to clear OF loses to the overflow -- the conservative direction,
    // and the one that keeps the sticky bit from being lost by a race.
    `ifdef MOSAIC_CSR_HAS_SSCOFPMF
      `ifdef MOSAIC_CSR_MUTANT_OF_NOT_STICKY
        // NEGATIVE CONTROL (CASE=sscofpmf.count_overflow): OF follows the
        // overflow pulse instead of latching, so it clears itself on the next
        // cycle and is not sticky. The case's OF check names it.
        mhpmevent3_d[63] = hpm_ovf_c[0];
        mhpmevent4_d[63] = hpm_ovf_c[1];
        mhpmevent5_d[63] = hpm_ovf_c[2];
        mhpmevent6_d[63] = hpm_ovf_c[3];
        mhpmevent7_d[63] = hpm_ovf_c[4];
      `else
        if (hpm_ovf_c[0]) mhpmevent3_d[63] = 1'b1;
        if (hpm_ovf_c[1]) mhpmevent4_d[63] = 1'b1;
        if (hpm_ovf_c[2]) mhpmevent5_d[63] = 1'b1;
        if (hpm_ovf_c[3]) mhpmevent6_d[63] = 1'b1;
        if (hpm_ovf_c[4]) mhpmevent7_d[63] = 1'b1;
      `endif
    `endif
  end

  // ------------------------------------------------------------------ state
  // Wave 20A/20B Timing Closure: Split all 7× 64-bit counters (`mcycle`, `minstret`,
  // `hpmcounter3..7`) into short carry-select slices (`lo16 + inc` and parallel
  // pre-computed `slice16 + 1` carry-select; halves/quarters the 64-bit ripple
  // carry chain in Yosys `techmap` from ~10.9 ns SS down to ~2.6 ns SS!) while
  // keeping CSR writes selected by a post-adder 2:1 MUX right at the FF D-pins.
  function automatic logic [63:0] cnt_csr_op_val(
      input logic [63:0]         q_val,
      input mosaic_pkg::csr_op_e op,
      input logic [63:0]         wdata
  );
    begin
      case (op)
        mosaic_pkg::CSR_RW: cnt_csr_op_val = wdata;
        mosaic_pkg::CSR_RS: cnt_csr_op_val = q_val | wdata;
        mosaic_pkg::CSR_RC: cnt_csr_op_val = q_val & ~wdata;
        default:            cnt_csr_op_val = wdata;
      endcase
    end
  endfunction

  function automatic logic [63:0] cnt_add64_split(
      input logic [63:0] base,
      input logic [15:0] inc
  );
    logic [16:0] lo_sum;
    logic [15:0] s1_p1, s2_p1, s3_p1;
    logic        c0, c1, c2;
    begin
      lo_sum = {1'b0, base[15:0]} + {1'b0, inc};
      s1_p1  = base[31:16] + 16'd1;
      s2_p1  = base[47:32] + 16'd1;
      s3_p1  = base[63:48] + 16'd1;
      c0     = lo_sum[16];
      c1     = c0 & (&base[31:16]);
      c2     = c1 & (&base[47:32]);
      cnt_add64_split = {
        c2 ? s3_p1 : base[63:48],
        c1 ? s2_p1 : base[47:32],
        c0 ? s1_p1 : base[31:16],
        lo_sum[15:0]
      };
    end
  endfunction

  logic [63:0]         mcycle_inc_q_c;
  logic [63:0]         mcycle_inc_wr_c;
  logic                mcycle_wr_hit_c;
  logic [RETIRE_COUNT_W:0] minstret_delta_c;
  logic [63:0]         minstret_inc_q_c;
  logic [63:0]         minstret_wr_val_c;
  logic                minstret_wr_hit_c;
  assign mcycle_inc_q_c    = cnt_add64_split(mcycle_q, {15'd0, cnt_cycle_i});
  assign mcycle_inc_wr_c   = cnt_add64_split(cnt_csr_op_val(mcycle_q, csr_op_i, csr_wdata_i), {15'd0, cnt_cycle_i});
  assign mcycle_wr_hit_c   = wr_accept && (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MCYCLE);
  assign minstret_delta_c  = {1'b0, cnt_instret_i} + {1'b0, cnt_instret_extra_i};
  assign minstret_inc_q_c  = cnt_add64_split(minstret_q, 16'(minstret_delta_c));
  assign minstret_wr_val_c = cnt_csr_op_val(minstret_q, csr_op_i, csr_wdata_i);
  assign minstret_wr_hit_c = wr_accept && (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MINSTRET);

`ifdef MOSAIC_CSR_HAS_HPM
  `ifdef MOSAIC_CSR_HAS_SSCOFPMF
  logic [63:0] hpm_inc_q_c  [0:4];
  logic [63:0] hpm_inc_wr_c [0:4];
  logic [4:0]  hpm_wr_hit_c;
  assign hpm_inc_q_c[0]  = cnt_add64_split(hpmcounter3_q, {15'd0, hpm_inc_c[0]});
  assign hpm_inc_q_c[1]  = cnt_add64_split(hpmcounter4_q, {15'd0, hpm_inc_c[1]});
  assign hpm_inc_q_c[2]  = cnt_add64_split(hpmcounter5_q, {15'd0, hpm_inc_c[2]});
  assign hpm_inc_q_c[3]  = cnt_add64_split(hpmcounter6_q, {15'd0, hpm_inc_c[3]});
  assign hpm_inc_q_c[4]  = cnt_add64_split(hpmcounter7_q, {15'd0, hpm_inc_c[4]});
  assign hpm_inc_wr_c[0] = cnt_add64_split(cnt_csr_op_val(hpmcounter3_q, csr_op_i, csr_wdata_i), {15'd0, hpm_inc_c[0]});
  assign hpm_inc_wr_c[1] = cnt_add64_split(cnt_csr_op_val(hpmcounter4_q, csr_op_i, csr_wdata_i), {15'd0, hpm_inc_c[1]});
  assign hpm_inc_wr_c[2] = cnt_add64_split(cnt_csr_op_val(hpmcounter5_q, csr_op_i, csr_wdata_i), {15'd0, hpm_inc_c[2]});
  assign hpm_inc_wr_c[3] = cnt_add64_split(cnt_csr_op_val(hpmcounter6_q, csr_op_i, csr_wdata_i), {15'd0, hpm_inc_c[3]});
  assign hpm_inc_wr_c[4] = cnt_add64_split(cnt_csr_op_val(hpmcounter7_q, csr_op_i, csr_wdata_i), {15'd0, hpm_inc_c[4]});
  assign hpm_wr_hit_c[0] = wr_accept && (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER3);
  assign hpm_wr_hit_c[1] = wr_accept && (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER4);
  assign hpm_wr_hit_c[2] = wr_accept && (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER5);
  assign hpm_wr_hit_c[3] = wr_accept && (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER6);
  assign hpm_wr_hit_c[4] = wr_accept && (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MHPMCOUNTER7);
  `endif
`endif

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_cnt_d_sink_c;
  assign unused_cnt_d_sink_c = (^mcycle_d) ^ (^minstret_d)
`ifdef MOSAIC_CSR_HAS_HPM
  `ifdef MOSAIC_CSR_HAS_SSCOFPMF
      ^ (^hpmcounter3_d) ^ (^hpmcounter4_d) ^ (^hpmcounter5_d)
      ^ (^hpmcounter6_d) ^ (^hpmcounter7_d)
  `endif
`endif
      ;
  /* verilator lint_on UNUSEDSIGNAL */

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      `ifdef MOSAIC_CSR_HAS_S
        mstatus_q  <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MSTATUS
                    | mosaic_csr_pkg::MOSAIC_CSR_RESET_SSTATUS;
      `else
        mstatus_q  <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MSTATUS;
      `endif
      mie_q      <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MIE;
      mtvec_q    <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MTVEC;
      mscratch_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MSCRATCH;
      mepc_q     <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MEPC;
      mcause_q   <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MCAUSE;
      mtval_q    <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MTVAL;
      mcycle_q   <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MCYCLE;
      minstret_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MINSTRET;
      ztso_en_q        <= 1'b0;
      pg16k_en_q       <= 1'b0;
      vs_pg16k_en_q    <= 1'b0;
      g_pg16k_en_q     <= 1'b0;
      pg16k_split_en_q <= 1'b0;
      hcfg_mmu_deleg_q <= 1'b0;
      mseccfg_q           <= 64'd0;
      seed_lfsr_q         <= 16'hACE1;
      scfg_chimera_q      <= 16'd0;
      mchimera_cfg_lock_q <= 2'b00;
      slinmem_base_q   <= 64'd0;
      slinmem_limit_q  <= 64'd0;
      ssys_intercept_q <= 64'd0;
      hptw_guest_fmt_q   <= 2'b00;
      hptw_cfg_q         <= 40'd0;
      hptw_ttbr1_q       <= 44'd0;
      hptw_la_pwc_q      <= 64'd0;
      sguest_base0_q     <= 64'd0;
      sguest_base1_q     <= 64'd0;
      sguest_base1_alt_q <= 64'd0;
      ml2uoc_cfg_q       <= 2'b00;
      ml2uoc_base_q      <= 64'd0;
      ml2uoc_mask_q      <= 64'd0;
      uchimera_handler_q    <= 64'd0;
      uchimera_exit_pc_q    <= 64'd0;
      uchimera_exit_info_q  <= 64'd0;
      uchimera_saved_mode_q <= 8'd0;
      uchimera_ret_pc_q     <= 64'd0;
      mhook_mask_match_q    <= 64'd0;
      mhook_ctrl_q          <= 22'd0;
      mhook_we_pulse_q      <= 1'b0;
      mhook_target_pc_q     <= 64'd0;
      v31_cfg_q             <= 64'd0;
      v31_data0_q           <= 64'd0;
      v31_cmd_q             <= 64'd0;
      `ifdef MOSAIC_CSR_HAS_HPM
        // The Zihpm counters reset to the generated zero (I-076). A counter with
        // no event source is never assigned here or below, so it holds the read
        // mux's `default` zero for its whole life.
        hpmcounter3_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HPMCOUNTER3;
        hpmcounter4_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HPMCOUNTER4;
        hpmcounter5_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HPMCOUNTER5;
        hpmcounter6_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HPMCOUNTER6;
        hpmcounter7_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HPMCOUNTER7;
      `endif
      medeleg_q  <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MEDELEG;
      // The read-only-one VS-level bits arrive set in the generated reset value
      // (MOSAIC_CSR_RESET_MIDELEG) for the profile whose table carries H, and
      // are absent from MOSAIC_CSR_WMASK_MIDELEG, so the write path leaves them
      // at their reset value. The profiles without H keep the shared row's
      // read-only-zero value, so no profile-dependent branch is needed here.
      mideleg_q  <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MIDELEG;
      mcounteren_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MCOUNTEREN;
      fcsr_q     <= mosaic_csr_pkg::MOSAIC_CSR_RESET_FCSR[7:0];
      `ifdef MOSAIC_CSR_HAS_STIMECMP
        menvcfg_q  <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MENVCFG;
        stimecmp_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_STIMECMP;
      `endif
      `ifdef MOSAIC_CSR_HAS_SSCOFPMF
        mhpmevent3_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MHPMEVENT3;
        mhpmevent4_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MHPMEVENT4;
        mhpmevent5_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MHPMEVENT5;
        mhpmevent6_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MHPMEVENT6;
        mhpmevent7_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MHPMEVENT7;
      `endif
      // The hart starts in M-mode: reset is M-mode by definition ("M-mode is
      // used for low-level access to a hardware platform and is the first mode
      // entered at reset").
      priv_q     <= mosaic_csr_pkg::MOSAIC_PRIV_M;
      // Reset is M-mode with V=0 ("a hart ... begins execution in M-mode with
      // V=0"; src/hypervisor.tex L2175-L2180 makes V a mode bit, and reset clears
      // it). The V=0 projection is what every pre-H case sees.
      v_q        <= 1'b0;
      o_wr_ctr         <= 32'd0;
      o_illegal_wr_ctr <= 32'd0;
      o_trap_ctr       <= 32'd0;
      o_mret_ctr       <= 32'd0;
      o_sret_ctr       <= 32'd0;
      o_trap_s_ctr     <= 32'd0;
      o_priv_illegal_ctr <= 32'd0;
      o_priv_change_ctr  <= 32'd0;
      `ifdef MOSAIC_CSR_HAS_S
        stvec_q      <= mosaic_csr_pkg::MOSAIC_CSR_RESET_STVEC;
        sscratch_q   <= mosaic_csr_pkg::MOSAIC_CSR_RESET_SSCRATCH;
        sepc_q       <= mosaic_csr_pkg::MOSAIC_CSR_RESET_SEPC;
        scause_q     <= mosaic_csr_pkg::MOSAIC_CSR_RESET_SCAUSE;
        stval_q      <= mosaic_csr_pkg::MOSAIC_CSR_RESET_STVAL;
        satp_q       <= mosaic_csr_pkg::MOSAIC_CSR_RESET_SATP;
        senvcfg_q    <= mosaic_csr_pkg::MOSAIC_CSR_RESET_SENVCFG;
        scounteren_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_SCOUNTEREN;
      `endif
      `ifdef MOSAIC_CSR_HAS_H
        // The hypervisor block resets from its own generated values (I-093 H
        // foundation). hgatp and vsatp reset to zero, which is Bare with no
        // VMID/ASID/PPN: the only state they can hold, because this machine
        // implements no translation stage for a guest.
        hstatus_q    <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HSTATUS;
        hedeleg_q    <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HEDELEG;
        hideleg_q    <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HIDELEG;
        hie_q        <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HIE;
        hvip_q       <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HVIP;
        hcounteren_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HCOUNTEREN;
        htimedelta_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HTIMEDELTA;
        `ifdef MOSAIC_CSR_HAS_STIMECMP
          henvcfg_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HENVCFG;
          vstimecmp_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_VSTIMECMP;
        `endif
        htval_q      <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HTVAL;
        htinst_q     <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HTINST;
        mtinst_q     <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MTINST;
        mtval2_q     <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MTVAL2;
        hgatp_q      <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HGATP;
        vsstatus_q   <= mosaic_csr_pkg::MOSAIC_CSR_RESET_VSSTATUS;
        vstvec_q     <= mosaic_csr_pkg::MOSAIC_CSR_RESET_VSTVEC;
        vsscratch_q  <= mosaic_csr_pkg::MOSAIC_CSR_RESET_VSSCRATCH;
        vsepc_q      <= mosaic_csr_pkg::MOSAIC_CSR_RESET_VSEPC;
        vscause_q    <= mosaic_csr_pkg::MOSAIC_CSR_RESET_VSCAUSE;
        vstval_q     <= mosaic_csr_pkg::MOSAIC_CSR_RESET_VSTVAL;
        vsatp_q      <= mosaic_csr_pkg::MOSAIC_CSR_RESET_VSATP;
      `endif
      `ifdef MOSAIC_CSR_HAS_STATEEN
        // Ssstateen resets to zero: norm:mstateen_zero_initialization L153 "On
        // reset, all writable mstateen bits are initialized by the hardware to
        // zeros", and the hstateen/sstateen writable bits are zero too.
        mstateen0_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MSTATEEN0;
        mstateen1_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MSTATEEN1;
        mstateen2_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MSTATEEN2;
        mstateen3_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_MSTATEEN3;
        hstateen0_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HSTATEEN0;
        hstateen1_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HSTATEEN1;
        hstateen2_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HSTATEEN2;
        hstateen3_q <= mosaic_csr_pkg::MOSAIC_CSR_RESET_HSTATEEN3;
      `endif
    end else begin
      mstatus_q  <= mstatus_d;
      mie_q      <= mie_d;
      mtvec_q    <= mtvec_d;
      mscratch_q <= mscratch_d;
      mepc_q     <= mepc_d;
      mcause_q   <= mcause_d;
      mtval_q    <= mtval_d;
      medeleg_q  <= medeleg_d;
      mideleg_q  <= mideleg_d;
      mcounteren_q <= mcounteren_d;
      fcsr_q     <= fcsr_d;
      ztso_en_q        <= ztso_en_d;
      pg16k_en_q       <= pg16k_en_d;
      vs_pg16k_en_q    <= vs_pg16k_en_d;
      g_pg16k_en_q     <= g_pg16k_en_d;
      pg16k_split_en_q <= pg16k_split_en_d;
      hcfg_mmu_deleg_q <= hcfg_mmu_deleg_d;
      mseccfg_q           <= mseccfg_d;
      seed_lfsr_q         <= seed_lfsr_d;
      scfg_chimera_q      <= scfg_chimera_d;
      mchimera_cfg_lock_q <= mchimera_cfg_lock_d;
      slinmem_base_q   <= slinmem_base_d;
      slinmem_limit_q  <= slinmem_limit_d;
      ssys_intercept_q <= ssys_intercept_d;
      hptw_guest_fmt_q   <= hptw_guest_fmt_d;
      hptw_cfg_q         <= hptw_cfg_d;
      hptw_ttbr1_q       <= hptw_ttbr1_d;
      hptw_la_pwc_q      <= hptw_la_pwc_d;
      sguest_base0_q     <= sguest_base0_d;
      sguest_base1_q     <= sguest_base1_d;
      sguest_base1_alt_q <= sguest_base1_alt_d;
      ml2uoc_cfg_q       <= ml2uoc_cfg_d;
      ml2uoc_base_q      <= ml2uoc_base_d;
      ml2uoc_mask_q      <= ml2uoc_mask_d;
      uchimera_handler_q    <= uchimera_handler_d;
      uchimera_exit_pc_q    <= uchimera_exit_pc_d;
      uchimera_exit_info_q  <= uchimera_exit_info_d;
      uchimera_saved_mode_q <= uchimera_saved_mode_d;
      uchimera_ret_pc_q     <= uchimera_ret_pc_d;
      mhook_mask_match_q    <= mhook_mask_match_d;
      mhook_ctrl_q          <= mhook_ctrl_d;
      mhook_we_pulse_q      <= ENABLE_W22_CSRS && wr_accept && !mhook_ctrl_q[20] &&
                               (csr_addr_i == CSR_MHOOK_CTRL) && csr_op_result[19];
      mhook_target_pc_q     <= mhook_target_pc_d;
      v31_cfg_q             <= v31_cfg_d;
      v31_data0_q           <= v31_data0_d;
      v31_cmd_q             <= v31_cmd_d;
      priv_q     <= priv_d;
      // V follows the same boundary as the privilege: it is the mode state the
      // trap, MRET and SRET transitions above produce.
      v_q        <= v_d;
      `ifdef MOSAIC_CSR_HAS_STIMECMP
        menvcfg_q  <= menvcfg_d;
        stimecmp_q <= stimecmp_d;
      `endif
      `ifdef MOSAIC_CSR_HAS_SSCOFPMF
        mhpmevent3_q <= mhpmevent3_d;
        mhpmevent4_q <= mhpmevent4_d;
        mhpmevent5_q <= mhpmevent5_d;
        mhpmevent6_q <= mhpmevent6_d;
        mhpmevent7_q <= mhpmevent7_d;
      `endif
      `ifdef MOSAIC_CSR_HAS_S
        stvec_q      <= stvec_d;
        sscratch_q   <= sscratch_d;
        sepc_q       <= sepc_d;
        scause_q     <= scause_d;
        stval_q      <= stval_d;
        satp_q       <= satp_d;
        senvcfg_q    <= senvcfg_d;
        scounteren_q <= scounteren_d;
      `endif
      `ifdef MOSAIC_CSR_HAS_H
        hstatus_q    <= hstatus_d;
        hedeleg_q    <= hedeleg_d;
        hideleg_q    <= hideleg_d;
        hie_q        <= hie_d;
        hvip_q       <= hvip_d;
        hcounteren_q <= hcounteren_d;
        htimedelta_q <= htimedelta_d;
        `ifdef MOSAIC_CSR_HAS_STIMECMP
          henvcfg_q <= henvcfg_d;
          vstimecmp_q <= vstimecmp_d;
        `endif
        htval_q      <= htval_d;
        htinst_q     <= htinst_d;
        mtinst_q     <= mtinst_d;
        mtval2_q     <= mtval2_d;
        hgatp_q      <= hgatp_d;
        vsstatus_q   <= vsstatus_d;
        vstvec_q     <= vstvec_d;
        vsscratch_q  <= vsscratch_d;
        vsepc_q      <= vsepc_d;
        vscause_q    <= vscause_d;
        vstval_q     <= vstval_d;
        vsatp_q      <= vsatp_d;
      `endif
      `ifdef MOSAIC_CSR_HAS_STATEEN
        mstateen0_q <= mstateen0_d;
        mstateen1_q <= mstateen1_d;
        mstateen2_q <= mstateen2_d;
        mstateen3_q <= mstateen3_d;
        hstateen0_q <= hstateen0_d;
        hstateen1_q <= hstateen1_d;
        hstateen2_q <= hstateen2_d;
        hstateen3_q <= hstateen3_d;
      `endif
      // Clock ticks are independent; an explicit instret write overrides the
      // writing instruction's implicit retirement update (Zicsr ordering).
`ifdef MOSAIC_CSR_MUTANT_CYCLE_WRITABLE
      mcycle_q   <= mcycle_d + {63'b0, cnt_cycle_i};
`elsif MOSAIC_CSR_MUTANT_CYCLE_WRITE_LANDS
      mcycle_q   <= mcycle_d + {63'b0, cnt_cycle_i};
`else
      mcycle_q   <= mcycle_wr_hit_c ? mcycle_inc_wr_c : mcycle_inc_q_c;
`endif
`ifdef MOSAIC_CSR_MUTANT_INSTRET_WRITE_COUNTS
      minstret_q <= minstret_d + 64'(cnt_instret_i);
`elsif MOSAIC_CSR_MUTANT_CYCLE_WRITABLE
      if (wr_accept && (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MINSTRET)) begin
        minstret_q <= minstret_d;
      end else begin
        minstret_q <= minstret_d + 64'(cnt_instret_i) + 64'(cnt_instret_extra_i);
      end
`elsif MOSAIC_CSR_MUTANT_CYCLE_WRITE_LANDS
      if (wr_accept && (csr_addr_i == mosaic_csr_pkg::MOSAIC_CSR_ADDR_MINSTRET)) begin
        minstret_q <= minstret_d;
      end else begin
        minstret_q <= minstret_d + 64'(cnt_instret_i) + 64'(cnt_instret_extra_i);
      end
`else
      if (minstret_wr_hit_c) begin
        minstret_q <= minstret_wr_val_c;
      end else begin
`ifdef MOSAIC_CSR_MUTANT_INSTRET_GROUP_BOOL
        minstret_q <= minstret_q + 64'(cnt_instret_i != '0);
`elsif MOSAIC_FUS2_MUTANT_INSTRET_ONE
        minstret_q <= minstret_q + 64'(cnt_instret_i);
`else
        minstret_q <= minstret_inc_q_c;
`endif
      end
`endif
      `ifdef MOSAIC_CSR_HAS_HPM
        `ifdef MOSAIC_CSR_MUTANT_HPM_NO_COUNT
          // NEGATIVE CONTROL (I-076): the event increments are dropped, so every
          // implemented hpmcounter keeps its reset value and CASE=pmu.zihpm_counts
          // must fail on the first read-back. This is the defect the counter
          // wiring removes, re-injected.
          hpmcounter3_q <= hpmcounter3_q;
          hpmcounter4_q <= hpmcounter4_q;
          hpmcounter5_q <= hpmcounter5_q;
          hpmcounter6_q <= hpmcounter6_q;
          hpmcounter7_q <= hpmcounter7_q;
        `elsif MOSAIC_CSR_HAS_SSCOFPMF
          // Sscofpmf (I-093) + Wave 20A parallel bypass: increment and write+tick
          // are computed in parallel from `_q`, then selected by 2:1 MUX.
          hpmcounter3_q <= hpm_wr_hit_c[0] ? hpm_inc_wr_c[0] : hpm_inc_q_c[0];
          hpmcounter4_q <= hpm_wr_hit_c[1] ? hpm_inc_wr_c[1] : hpm_inc_q_c[1];
          hpmcounter5_q <= hpm_wr_hit_c[2] ? hpm_inc_wr_c[2] : hpm_inc_q_c[2];
          hpmcounter6_q <= hpm_wr_hit_c[3] ? hpm_inc_wr_c[3] : hpm_inc_q_c[3];
          hpmcounter7_q <= hpm_wr_hit_c[4] ? hpm_inc_wr_c[4] : hpm_inc_q_c[4];
        `else
          // One increment per event pulse. These counters are read-only by
          // address (csr[11:10] == 2'b11), so no `wr_accept` term appears here:
          // a CSR write never reaches them, and the counter gate that decides
          // whether a read is legal is untouched.
          hpmcounter3_q <= cnt_add64_split(hpmcounter3_q, {15'd0, cnt_hpm_i[0]});
          hpmcounter4_q <= cnt_add64_split(hpmcounter4_q, {15'd0, cnt_hpm_i[1]});
          hpmcounter5_q <= cnt_add64_split(hpmcounter5_q, {15'd0, cnt_hpm_i[2]});
          hpmcounter6_q <= cnt_add64_split(hpmcounter6_q, {15'd0, cnt_hpm_i[3]});
          hpmcounter7_q <= cnt_add64_split(hpmcounter7_q, {15'd0, cnt_hpm_i[4]});
        `endif
      `endif

      if (wr_accept)        o_wr_ctr         <= o_wr_ctr + 32'd1;
      if (csr_wr_illegal_o) o_illegal_wr_ctr <= o_illegal_wr_ctr + 32'd1;
      if (trap_valid_i)     o_trap_ctr       <= o_trap_ctr + 32'd1;
      if (mret_commit_o)    o_mret_ctr       <= o_mret_ctr + 32'd1;
      if (sret_commit_o)    o_sret_ctr       <= o_sret_ctr + 32'd1;
      if (trap_valid_i && trap_deleg_o) o_trap_s_ctr <= o_trap_s_ctr + 32'd1;
      // A CSR access refused because the mode is too low is counted apart from
      // one refused because the address is unimplemented: the two are different
      // findings, and a test that could not tell them apart would not be evidence
      // of a privilege check at all. The port has no "this is a CSR instruction"
      // qualifier, so the count is of *writes*; a read refused for privilege is
      // visible in the trap it raises and in `o_illegal_wr_ctr` is not counted
      // here.
      if (csr_we_i && addr_impl && (!csr_priv_ok_r || !csr_priv_ok_w))
        o_priv_illegal_ctr <= o_priv_illegal_ctr + 32'd1;
      if (priv_d != priv_q) o_priv_change_ctr <= o_priv_change_ctr + 32'd1;
    end
  end

  assign pmp_we_o     = wr_accept & pmp_sel_o;
  assign pmp_wdata_o  = csr_op_result;

  // ------------------------------------------------------------ observability
  assign o_priv_o     = priv_q;
  assign o_medeleg_o  = medeleg_q;
  assign o_mideleg_o  = mideleg_q;
  assign o_mcounteren_o = mcounteren_q;
  `ifdef MOSAIC_CSR_HAS_S
    `ifdef MOSAIC_CSR_HAS_H
      // In V=1 the supervisor observability is the substituted VS register: the
      // core reads `o_satp_o` as the first-stage root and the trap view for its
      // own checks, and both must follow src/hypervisor.tex L109-L113.
      assign o_sstatus_o  = v_q ? (vsstatus_view_c & SSTATUS_FIELDS_EFF) : (mstatus_view_c & SSTATUS_FIELDS_EFF);
      assign o_sie_o      = v_q ? vsie_view : (mie_q & SIE_VIEW_MASK);
      assign o_sip_o      = v_q ? vsip_view : (mip_i & SIP_VIEW_MASK);
      assign o_stvec_o    = v_q ? vstvec_q : stvec_q;
      assign o_sepc_o     = v_q ? vsepc_q : sepc_q;
      assign o_scause_o   = v_q ? vscause_q : scause_q;
      assign o_stval_o    = v_q ? vstval_q : stval_q;
      assign o_sscratch_o = v_q ? vsscratch_q : sscratch_q;
      assign o_satp_o     = v_q ? vsatp_q : satp_q;
    `else
      assign o_sstatus_o  = mstatus_view_c & SSTATUS_FIELDS_EFF;
      assign o_sie_o      = mie_q & SIE_VIEW_MASK;
      assign o_sip_o      = mip_i & SIP_VIEW_MASK;
      assign o_stvec_o    = stvec_q;
      assign o_sepc_o     = sepc_q;
      assign o_scause_o   = scause_q;
      assign o_stval_o    = stval_q;
      assign o_sscratch_o = sscratch_q;
      assign o_satp_o     = satp_q;
    `endif
    assign o_senvcfg_o  = senvcfg_q;
    assign o_scounteren_o = scounteren_q;
  `else
    // A profile with no S-mode has no supervisor trap frame and no satp. The
    // outputs exist because the port list does, and they read as zero rather
    // than as a stale value from a register that does not exist.
    assign o_sstatus_o  = 64'd0;
    assign o_sie_o      = 64'd0;
    assign o_sip_o      = 64'd0;
    assign o_stvec_o    = 64'd0;
    assign o_sepc_o     = 64'd0;
    assign o_scause_o   = 64'd0;
    assign o_stval_o    = 64'd0;
    assign o_sscratch_o = 64'd0;
    assign o_satp_o     = 64'd0;
    assign o_senvcfg_o  = 64'd0;
    assign o_scounteren_o = 64'd0;
  `endif
  // The virtualization observability (M53). A profile without H has no V and no
  // HS/VS state; every output reads zero so the core's ports are unconditional.
  `ifdef MOSAIC_CSR_HAS_H
    assign o_v_o            = v_q;
    assign o_hstatus_o      = hstatus_q;
    assign o_vsstatus_o     = vsstatus_view_c;
    assign o_vsatp_o        = vsatp_q;
    assign o_hgatp_o        = hgatp_q;
    assign o_hedeleg_o      = hedeleg_q;
    assign o_hideleg_o      = hideleg_q;
    assign o_hie_o          = hie_q;
    assign o_hip_o          = hip_view;
    assign o_hcounteren_o   = hcounteren_q;
    assign o_vstvec_o       = vstvec_q;
    assign o_htval_o        = htval_q;
    assign o_vsepc_o        = vsepc_q;
    assign o_virtual_insn_o = csr_virtual_insn_c;
  `else
    assign o_v_o            = 1'b0;
    assign o_hstatus_o      = 64'd0;
    assign o_vsstatus_o     = 64'd0;
    assign o_vsatp_o        = 64'd0;
    assign o_hgatp_o        = 64'd0;
    assign o_hedeleg_o      = 64'd0;
    assign o_hideleg_o      = 64'd0;
    assign o_hie_o          = 64'd0;
    assign o_hip_o          = 64'd0;
    assign o_hcounteren_o   = 64'd0;
    assign o_vstvec_o       = 64'd0;
    assign o_htval_o        = 64'd0;
    assign o_vsepc_o        = 64'd0;
    assign o_virtual_insn_o = 1'b0;
  `endif
  // The environment views for the core's H decision module. A profile without
  // the Sstc storage has no menvcfg/henvcfg at all; a profile with Sstc but no
  // H has menvcfg and no henvcfg. The core instantiates the H helper only where
  // H exists, so the zeros are unreachable there and are the honest answer for
  // the profiles that do not compile it.
  `ifdef MOSAIC_CSR_HAS_STIMECMP
    assign o_menvcfg_o = menvcfg_q;
    `ifdef MOSAIC_CSR_HAS_H
      assign o_henvcfg_o = henvcfg_view;
    `else
      assign o_henvcfg_o = 64'd0;
    `endif
  `else
    assign o_menvcfg_o = 64'd0;
    assign o_henvcfg_o = 64'd0;
  `endif
  assign o_mstatus_o  = mstatus_view_c;
  assign o_mtvec_o    = mtvec_q;
  assign o_mepc_o     = mepc_q;
  assign o_mcause_o   = mcause_q;
  assign o_mtval_o    = mtval_q;
  assign o_mscratch_o = mscratch_q;
  assign o_mie_o      = mie_q;
  assign o_mip_o      = mip_i & mosaic_csr_pkg::MOSAIC_CSR_RMASK_MIP;
  assign o_misa_o     = MISA_EFF;
  assign o_mcycle_o   = mcycle_q;
  assign o_minstret_o = minstret_q;
  assign o_fcsr_o     = {56'b0, fcsr_q};
  assign o_fflags_o   = fcsr_q[4:0];
  assign o_frm_o      = fcsr_q[7:5];
  assign o_ztso_en_o        = ztso_en_q;
  assign o_mcfg_mmu_o       = ENABLE_PG16K
                              ? (ENABLE_W22_CSRS
                                 ? {hcfg_mmu_deleg_q, pg16k_split_en_q, g_pg16k_en_q, vs_pg16k_en_q, pg16k_en_q}
                                 : {4'd0, pg16k_en_q})
                              : 5'd0;
  assign o_pg16k_split_en_o = ENABLE_PG16K && ENABLE_W22_CSRS && pg16k_split_en_q;
  assign o_hs_pg16k_en_o    = ENABLE_PG16K && pg16k_en_q;
  assign o_vs_pg16k_en_o    = ENABLE_PG16K && (o_pg16k_split_en_o ? vs_pg16k_en_q : pg16k_en_q);
  assign o_g_pg16k_en_o     = ENABLE_PG16K && (o_pg16k_split_en_o ? g_pg16k_en_q  : pg16k_en_q);
  assign o_mseccfg_o        = ENABLE_W22_CSRS ? mseccfg_q : 64'd0;
  assign o_mseccfg_we_o     = ENABLE_W22_CSRS && wr_accept && (csr_addr_i == CSR_MSECCFG);
  assign cfi_ssp_we_o       = ENABLE_W22_CSRS && wr_accept && (csr_addr_i == CSR_SSP);
  assign cfi_ssp_wdata_o    = {csr_op_result[63:3], 3'b000};
  assign aux6_we_o             = ENABLE_W22_CSRS && wr_accept && (csr_addr_i == CSR_SAUX6);
  assign aux6_wdata_o          = csr_op_result[5:0];
  assign o_scfg_chimera_o      = ENABLE_W22_CSRS ? {48'd0, scfg_chimera_q} : 64'd0;
  assign o_slinmem_base_o      = ENABLE_W22_CSRS ? slinmem_base_q          : 64'd0;
  assign o_slinmem_limit_o     = ENABLE_W22_CSRS ? slinmem_limit_q         : 64'd0;
  assign o_ssys_intercept_o    = ENABLE_W22_CSRS ? ssys_intercept_q        : 64'd0;
  assign o_mchimera_cfg_lock_o = ENABLE_W22_CSRS ? mchimera_cfg_lock_q     : 2'b00;
  assign o_hptw_guest_fmt_o    = ENABLE_W22_CSRS ? hptw_guest_fmt_q        : 2'b00;
  assign o_sguest_base0_o      = ENABLE_W22_CSRS ? sguest_base0_q          : 64'd0;
  assign o_sguest_base1_o      = ENABLE_W22_CSRS ? sguest_base1_q          : 64'd0;
  assign o_sguest_base1_alt_o  = ENABLE_W22_CSRS ? sguest_base1_alt_q      : 64'd0;
  assign o_ml2uoc_cfg_o        = ENABLE_W22_CSRS ? ml2uoc_cfg_q            : 2'b00;
  assign o_ml2uoc_base_o       = ENABLE_W22_CSRS ? ml2uoc_base_q           : 64'd0;
  assign o_ml2uoc_mask_o       = ENABLE_W22_CSRS ? ml2uoc_mask_q           : 64'd0;
  assign o_uchimera_handler_o    = ENABLE_W22_CSRS ? uchimera_handler_q    : 64'd0;
  assign o_uchimera_exit_pc_o    = ENABLE_W22_CSRS ? uchimera_exit_pc_q    : 64'd0;
  assign o_uchimera_exit_info_o  = ENABLE_W22_CSRS ? uchimera_exit_info_q  : 64'd0;
  assign o_uchimera_saved_mode_o = ENABLE_W22_CSRS ? uchimera_saved_mode_q : 8'd0;
  assign o_uchimera_ret_pc_o     = ENABLE_W22_CSRS ? uchimera_ret_pc_q     : 64'd0;
  assign o_mstatus_fs_o         = mstatus_q[14:13];
  assign o_mstatus_vs_o         = mstatus_q[10:9];
  assign o_hptw_cfg_o           = ENABLE_W22_CSRS ? {24'd0, hptw_cfg_q}   : 64'd0;
  assign o_hptw_ttbr1_o         = ENABLE_W22_CSRS ? {20'd0, hptw_ttbr1_q} : 64'd0;
  assign o_hptw_la_pwc_o        = ENABLE_W22_CSRS ? hptw_la_pwc_q         : 64'd0;
  assign o_mhook_mask_match_o   = ENABLE_W22_CSRS ? mhook_mask_match_q    : 64'd0;
  assign o_mhook_ctrl_o         = ENABLE_W22_CSRS ? mhook_ctrl_q          : 22'd0;
  assign o_mhook_we_pulse_o     = ENABLE_W22_CSRS ? mhook_we_pulse_q      : 1'b0;
  assign o_mhook_target_pc_o    = ENABLE_W22_CSRS ? mhook_target_pc_q     : 64'd0;
  assign o_v31_cfg_o            = ENABLE_W22_CSRS ? v31_cfg_q             : 64'd0;
  assign o_v31_data0_o          = ENABLE_W22_CSRS ? v31_data0_q           : 64'd0;
  assign o_v31_cmd_valid_o      = ENABLE_W22_CSRS && wr_accept &&
                                  (csr_addr_i == CSR_SCHIMERA_V31_CMD) &&
                                  (mchimera_cfg_lock_q != 2'b11) &&
                                  ((mchimera_cfg_lock_q == 2'b00) ||
                                   (csr_op_result[3:0] == 4'd8) ||
                                   (csr_op_result[3:0] == 4'd10) ||
                                   (csr_op_result[3:0] == 4'd11));
  assign o_v31_cmd_data_o       = csr_op_result;

endmodule : mosaic_csr

`resetall
`default_nettype wire
