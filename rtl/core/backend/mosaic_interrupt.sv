// ============================================================================
// mosaic_interrupt -- work package I-020: the M-mode interrupt decision and the
// WFI halt/resume policy, both evaluated only at an architectural boundary.
//
// This module answers two questions and nothing else:
//
//   1. Given the platform's interrupt requests, the mie/mideleg/mstatus.MIE
//      CSR view and the software writes to mip, is there an interrupt that must
//      be taken *now*, and which one?
//   2. Given that a WFI instruction reached the architectural boundary, is the
//      core halted, and has a legal wake event ended the halt?
//
// It does not fetch, decode, retire, or write any CSR. `mip_o` is the pending
// *value*; the CSR file owns the architectural mip state and forwards software
// writes to it here, exactly as the card's interface says.
//
// ------------------------------------------------------------- the boundary
//
// An interrupt is not an instruction: it has no PC and no decode, and taking one
// in the middle of a macro (one instruction that expands into several
// micro-operations) means writing mepc with a half-finished instruction's
// address and losing the rest of it. The decision therefore has to be made at a
// point the core chooses, not at a point the platform chooses -- and the
// platform is asynchronous: a timer fires when it fires.
//
// Two separate mechanisms follow, and both are explicit here.
//
//   * The three sources are synchronised before anything reads them. The card
//     asks for the metastability model to be stated rather than implied, so:
//     this is a discrete-time model, not an analog one. The synchroniser samples
//     each source at every rising clock edge; a source pulse that does not span
//     a sampling edge is never observed, and one that spans exactly one edge is
//     observed as a one-cycle pulse two edges later (first flop, then second).
//     A discrete simulation has no metastability to resolve, so the property the
//     test exercises is the sampling property: a sub-cycle glitch produces no
//     pending bit at all, and the latency of a real level is exactly two edges.
//     Removing the synchroniser is a mutant, and it is caught by cycle, not by a
//     statistical argument.
//
//   * `irq_valid_o` is gated by `core_can_trap_i`, an input this module adds to
//     the interface the card froze. The card names the decision outputs and says
//     the boundary state is the implementer's decision ("the cleanest is an
//     input `core_can_trap_i`"); this is that input. The integrator raises it
//     when the retire boundary is at a legal instruction boundary -- not
//     mid-macro, not while a trap is already being taken -- and the module is
//     then allowed to offer a trap. `irq_valid_o` is *never* high while it is
//     low, which the testbench enforces as a standing invariant, not a comment:
//
//         irq_valid_o ==> core_can_trap_i & mstatus.MIE & (mip & mie & ~mideleg)
//
// -------------------------------------------------- mip and the software latch
//
// mip is not a pure read of the platform wires. config/csr/mode_m.json declares
// mip bits 7 and 3 writable (MTIP and MSIP), and a software-writable pending bit
// has to behave like a real one: the privileged spec says a pending interrupt i
// can be cleared by writing 0 to this bit. The software latch below is therefore
// a first-class pending source, ORed with the synchronised platform request
// rather than replacing it, so that
//
//     * software raising MTIP with the platform timer idle is a pending timer
//       interrupt the core will take, and
//     * a platform request cannot be cleared by writing 0 to mip,
//
// which are the two behaviours a "write mip" path exists for. Bit 11 (MEIP) is
// read-only: only the platform can assert it, so a write to it is ignored.
//
// The writable mask `MIP_WRITABLE_MASK` -- bits 7 and 3 -- is a localparam
// rather than a generated-package constant because the manifest generator emits
// geometry, not CSR field legality; config/csr/mode_m.json is the authority and
// is named where the mask is declared. If a profile ever made another mip bit
// writable, this mask and the CSR file's field table would have to move
// together, and that coupling is the one thing here worth reviewing.
//
// ------------------------------------------------------- priority, delegation
//
// Privileged spec v1.12 (machine.tex, "Machine Interrupt Registers"): when
// several interrupts are pending and enabled, the one with the highest priority
// is taken, and the standard order is
//
//     MEI (code 11)  >  MSI (code 3)  >  MTI (code 7)
//
// which is exactly why the cause codes are not in priority order. This module
// implements that order, highest first, and `irq_cause_o` reports the winner
// with bit 63 set (the interrupt bit of mcause) and the exception code in bits
// 62:0.
//
// mideleg clears the *taken* condition for its bits. p0 is M-only and
// config_check pins mideleg to zero, but the gate is implemented rather than
// assumed: a delegated bit is not this module's trap to take, so it is excluded
// from the decision. It is deliberately *not* excluded from `mip_o`, because
// delegation changes who handles a pending interrupt, not whether one is
// pending.
//
// -------------------------------------------------- interrupt virtualisation
//
// The hypervisor extension adds three VS-level interrupt sources, and they are
// not bits of `mip`: they live in `hvip`/`hip`, are enabled by `hie`, and are
// delegated from HS to VS by `hideleg`. The ratified rules this module implements
// are, with pinned references:
//
//   * what is pending. `hvip` is "an HSXLEN-bit read/write register that a
//     hypervisor can write to indicate virtual interrupts intended for VS-mode";
//     "Bits VSEIP, VSTIP, and VSSIP of hvip are writable. Setting VSEIP=1 in
//     hvip asserts a VS-level external interrupt; setting VSTIP asserts a
//     VS-level timer interrupt; and setting VSSIP asserts a VS-level software
//     interrupt" (src/hypervisor.tex L471-L497). `hip` shows the same bits:
//     "Bits hip.VSEIP and hie.VSEIE are the interrupt-pending and
//     interrupt-enable bits for VS-level external interrupts ... VSEIP is
//     read-only in hip, and is the logical-OR of ... bit VSEIP of hvip [and
//     other sources]" (L683-L701), and "VSSIP in hip is an alias (writable) of
//     the same bit in hvip" (L704-L705). This machine implements no guest
//     external interrupt controller (GEILEN=0, so hgeip=0) and has no
//     platform-directed VS-level source, so `hip_i` is exactly `hvip` masked to
//     VSSIP/VSTIP/VSEIP -- the mask is applied by the CSR file, which owns the
//     register, and the unit consumes the already-masked view.
//
//   * how it is delegated. "An interrupt that has been delegated to HS-mode
//     (using mideleg) is further delegated to VS-mode if the corresponding
//     hideleg bit is set" (L449-L452), and "When the hypervisor extension is
//     implemented, bits 10, 6, and 2 of mideleg (corresponding to the standard
//     VS-level interrupts) are each read-only one ... VS-level interrupts ...
//     are always delegated past M-mode to HS-mode" (L2263-L2271). The CSR file
//     therefore reports mideleg bits 2/6/10 as one; the unit does not need to
//     re-derive that, it simply never offers a VS-level interrupt in M-mode.
//
//   * how it is gated and where it is taken. "An interrupt i will trap to
//     HS-mode whenever ... (a) either the current operating mode is HS-mode and
//     the SIE bit in the sstatus register is set, or the current operating mode
//     has less privilege than HS-mode; (b) bit i is set in both sip and sie, or
//     in both hip and hie; and (c) bit i is not set in hideleg" (L580-L588).
//     When `hideleg[i]` *is* set the interrupt is taken in VS-mode instead, and
//     "When a virtual supervisor external interrupt (code 10) is delegated to
//     VS-mode, it is automatically translated by the machine into a supervisor
//     external interrupt (code 9) for VS-mode, including the value written to
//     vscause on an interrupt trap. Likewise ... timer ... (6) into (5) ... and
//     ... software ... (2) into (1)" (L456-L465). The unit reports the *virtual*
//     cause (2/6/10) because that is what selects the route -- the CSR file's
//     third delegation step reads `hideleg[cause]` -- and the CSR file performs
//     the 2->1 / 6->5 / 10->9 translation when it writes the VS trap frame.
//
//   * the global enable of the VS-destined interrupt is `vsstatus.SIE` in
//     VS-mode and unconditional in VU-mode, and "VS-mode interrupts are
//     globally disabled when executing in U-mode" (L87), i.e. they are never
//     taken while V=0.
//
// Priority. The specification's HS-level order is "SEI, SSI, STI, SGEI, VSEI,
// VSSI, VSTI" (L706-L707); SGEI does not exist here (GEILEN=0), and the M-level
// interrupts keep the M-mode order MEI > MSI > MTI above all of them because
// interrupts for a higher-privilege mode are taken first. Note that VSEI(10) >
// VSSI(2) > VSTI(6) -- the VS-level order is *not* numeric, and the chain below
// names them in the specification's position. LCOFI stays last, as the lowest-
// priority standard interrupt.
//
// --------------------------------------------------------------------- WFI
//
// Privileged spec v1.12 (machine.tex, "Wait for Interrupt"): if an enabled
// interrupt is present, or later becomes present while the hart is stalled, the
// interrupt trap is taken -- and this is true even if mstatus.MIE=0. Three
// consequences, all implemented literally:
//
//   * the wake condition is `(mie_i & mip) != 0` -- an enabled pending
//     interrupt, with no mstatus.MIE term, because WFI completes whatever the
//     global enable says and the trap that follows is then subject to MIE like
//     any other;
//   * if such an interrupt is *already* pending when the WFI reaches the
//     boundary, the core does not halt at all: `wfi_valid_i` with an enabled
//     pending interrupt leaves `wfi_halt_o` low;
//   * a pending but *disabled* interrupt must not wake the core. That is the
//     classic WFI bug (test "some pending bit" instead of "pending and
//     enabled"), and `o_spurious_wake_ctr` exists to make it countable rather
//     than invisible: leaving the halt without the architectural wake rule is
//     counted as a spurious wake and must never happen.
//
// Delegation is deliberately not part of the wake condition: a delegated
// interrupt is still an enabled interrupt and still ends the wait; delegation
// only decides which mode takes the resulting trap. In p0 the distinction is
// unobservable because mideleg is zero.
//
// ------------------------------------------------------------------ counters
//
// Four saturating 8-bit counters, because a wrapping byte counter turns a large
// count into a plausible small one. They saturate at 255 and the testbench keeps
// every directed phase's counts below that ceiling, so "saturated" and "wrapped"
// can never be confused with each other.
//
//   o_irq_ctr            cycles in which irq_valid_o was high (a trap offered)
//   o_halt_cycles        completed cycles spent with the halt asserted
//   o_wake_ctr           legal wakes: a halt ended by an enabled pending irq
//   o_spurious_wake_ctr  halts ended by anything else -- must stay 0
//
// The spurious-wake monitor re-derives the architectural wake rule rather than
// reading the halt-clear path's own condition, so a change to the clear path
// that is not the architectural rule is *counted* instead of being silently
// consistent with itself. A wake reported while the halt was never entered is
// impossible in the first place -- the wake counter is gated by the halt being
// asserted -- which is the property that keeps `o_wake_ctr` meaningful.
//
// ------------------------------------------------------------------- mutants
//
// -DMOSAIC_INTERRUPT_MUTANT_<n> injects one defect, used to prove this case can
// fail. The shipping build defines none of them; the table with real output is
// in results/reports/I-020-interrupt.md.
// ============================================================================

`default_nettype none
`resetall

// `mosaic_pkg` is pulled in here rather than assumed to be on the command line,
// because two tools build this file and they disagree about the source list:
// tools/run_unit.py compiles exactly the files CASE=interrupt.boundary_replay
// lists in tests/unit/registry.json (only this one), while `make lint-slang`
// compiles every rtl/*/*.sv in a single unit sorted by name, which puts this
// file *before* mosaic_pkg.sv. mosaic_pkg.sv carries its own include guard, so
// when the linter also passes it as a separate source the second inclusion is a
// no-op rather than a duplicate package definition.
`include "mosaic_pkg.sv"

// The generated CSR table, for the one number this module shares with the CSR
// file: which mip bits software may write. Including it is what removes the
// hand-kept copy the old comment here warned about.
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_csr_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

module mosaic_interrupt (
    input  logic                 clk_i,
    input  logic                 rst_i,

    // ------------------------------------------------ platform interrupt sources
    // Level-sensitive and asynchronous in real time; sampled and synchronised
    // inside. In the p0 memory map these are CLINT msip (software), the CLINT
    // timer comparison mtime >= mtimecmp (timer) and the platform interrupt
    // controller output (external).
    input  logic                 irq_soft_i,
    input  logic                 irq_timer_i,
    input  logic                 irq_ext_i,
    input  logic                 irq_seip_i = 1'b0,

    // ---------------------------------------------------------------- CSR view
    input  logic [63:0]          mie_i,
    input  logic [63:0]          mideleg_i,
    input  logic                 mstatus_mie_i,
    // The privilege the trap would be taken *from*, and the supervisor global
    // enable. Both are needed to decide whether an interrupt may be taken at all
    // once delegation can send one to a mode other than M (I-044).
    input  logic [1:0]           priv_i,
    input  logic                 mstatus_sie_i,

    // ---------------------------------------------- interrupt virtualisation
    // The VS-level sources (M53/I-093). `hip_i` is the hypervisor pending view
    // the CSR file owns -- hvip's VSSIP/VSTIP/VSEIP, since hgeip is zero and
    // there is no platform VS-level source -- `hie_i` the HS-level enables for
    // those bits, `hideleg_i` the further delegation from HS to VS, and
    // `vsstatus_sie_i` the VS global enable. `v_i` is the virtualization mode;
    // with `priv_i` it selects the mode each VS-level interrupt is taken into.
    input  logic [63:0]          hip_i,
    input  logic [63:0]          hie_i,
    input  logic [63:0]          hideleg_i,
    input  logic                 vsstatus_sie_i,
    input  logic                 v_i,

    // Software writes to mip[7]/mip[3], forwarded from mosaic_csr. They take
    // effect on the same clock edge the CSR file's own write does, which is the
    // edge at which the CSR would latch its value.
    input  logic                 mip_we_i,
    input  mosaic_pkg::csr_op_e  mip_op_i,
    input  logic [63:0]          mip_wdata_i,
    output logic [63:0]          mip_o,

    // ------------------------------------------- RVA23 S timers/counters (I-093)
    // Sstc: `stimecmp_pending_i` is the STIP level the supervisor timer compare
    // produces (menvcfg.STCE=1 and `time >= stimecmp`), and `stip_locked_i` is
    // menvcfg.STCE. While it is set, STIP is read-only and reflects that level;
    // while it is clear, STIP is the pre-Sstc source (platform timer plus the
    // software latch), which is the spec's "reverts to its defined behavior as
    // if this extension is not implemented" (src/priv/machine.adoc
    // norm:menvcfg_stce_zero_op).
    input  logic                 stimecmp_pending_i,
    input  logic                 stip_locked_i,
    // Sscofpmf: a count-overflow interrupt request is generated at this edge.
    // It sets mip.LCOFIP, which is read-write in mip: software clears it.
    input  logic                 lcofi_req_i,

    // ------------------------------------------------------- decision boundary
    // `core_can_trap_i` is the architectural boundary: the integrator holds it
    // low in the middle of a macro and while a trap is already being taken, and
    // the module may only offer a trap when it is high. See the header.
    input  logic                 core_can_trap_i,
    output logic                 irq_valid_o,
    output logic [63:0]          irq_cause_o,

    // Pending flags, mirroring the mip bits they are named for. Not gated: a
    // pending interrupt is pending whether or not it is enabled or delegated.
    output logic                 irq_timer_pending_o,
    output logic                 o_irq_soft_pending,
    output logic                 o_irq_ext_pending,

    // -------------------------------------------------------------------- WFI
    input  logic                 wfi_valid_i,
    output logic                 wfi_halt_o,

    // ---------------------------------------------------------------- counters
    output logic [7:0]           o_irq_ctr,
    output logic [7:0]           o_halt_cycles,
    output logic [7:0]           o_wake_ctr,
    output logic [7:0]           o_spurious_wake_ctr
);

  // Interrupt cause codes. These are ISA constants from the privileged spec's
  // mcause table, not geometry, so they are not in the generated package. Bit 63
  // is mcause's Interrupt bit; the code sits in bits 62:0.
  localparam logic [5:0]  IRQ_CODE_SSI = 6'd1;   // supervisor software interrupt
  localparam logic [5:0]  IRQ_CODE_MSI = 6'd3;   // machine software interrupt
  localparam logic [5:0]  IRQ_CODE_STI = 6'd5;   // supervisor timer interrupt
  localparam logic [5:0]  IRQ_CODE_MTI = 6'd7;   // machine timer interrupt
  localparam logic [5:0]  IRQ_CODE_SEI = 6'd9;   // supervisor external interrupt
  localparam logic [5:0]  IRQ_CODE_MEI = 6'd11;  // machine external interrupt
  // Sscofpmf assigns the local count-overflow interrupt to bit 13 of
  // mip/mie/sip/sie (src/priv/sscofpmf.adoc: "this count-overflow-interrupt-
  // request signal is treated as a standard local interrupt that corresponds to
  // bit 13 in the mip/mie/sip/sie registers").
  localparam logic [5:0]  IRQ_CODE_LCOFI = 6'd13; // local count-overflow interrupt
  // The hypervisor extension's VS-level interrupts, which live in hip/hvip and
  // hie rather than in mip/mie: VSSI (2), VSTI (6) and VSEI (10)
  // (src/hypervisor.tex Table hcauses, L2800-L2810, and the hvip/hip figures).
  // When one is taken in VS-mode the machine reports the translated supervisor
  // cause 1/5/9; the CSR file owns that translation, because it owns the
  // register the translated value is written to.
  localparam logic [5:0]  IRQ_CODE_VSSI = 6'd2;   // virtual supervisor software
  localparam logic [5:0]  IRQ_CODE_VSTI = 6'd6;   // virtual supervisor timer
  localparam logic [5:0]  IRQ_CODE_VSEI = 6'd10;  // virtual supervisor external

  // Built by concatenation from the codes above, so the code is written down
  // once: bit 63 set, bits 62:6 zero, the code in bits 5:0.
  localparam logic [63:0] CAUSE_SSI = {1'b1, 57'd0, IRQ_CODE_SSI};
  localparam logic [63:0] CAUSE_MSI = {1'b1, 57'd0, IRQ_CODE_MSI};
  localparam logic [63:0] CAUSE_STI = {1'b1, 57'd0, IRQ_CODE_STI};
  localparam logic [63:0] CAUSE_MTI = {1'b1, 57'd0, IRQ_CODE_MTI};
  localparam logic [63:0] CAUSE_SEI = {1'b1, 57'd0, IRQ_CODE_SEI};
  localparam logic [63:0] CAUSE_MEI = {1'b1, 57'd0, IRQ_CODE_MEI};
  localparam logic [63:0] CAUSE_LCOFI = {1'b1, 57'd0, IRQ_CODE_LCOFI};
  localparam logic [63:0] CAUSE_VSSI = {1'b1, 57'd0, IRQ_CODE_VSSI};
  localparam logic [63:0] CAUSE_VSTI = {1'b1, 57'd0, IRQ_CODE_VSTI};
  localparam logic [63:0] CAUSE_VSEI = {1'b1, 57'd0, IRQ_CODE_VSEI};

  // mip/mie bit positions, from the mcause table (cause number i is bit i in
  // both registers).
  localparam int unsigned BIT_SSIP = 1;
  localparam int unsigned BIT_MSIP = 3;
  localparam int unsigned BIT_STIP = 5;
  localparam int unsigned BIT_MTIP = 7;
  localparam int unsigned BIT_SEIP = 9;
  localparam int unsigned BIT_MEIP = 11;
  localparam int unsigned BIT_LCOFIP = 13;
  // The same bit positions inside hip/hvip/hie/hideleg. The mask that selects
  // them is applied by the CSR file, which owns hip; this unit consumes the
  // masked view and only names the three bit numbers the priority chain needs.
`ifdef MOSAIC_CSR_HAS_H
  localparam int unsigned BIT_VSSIP = 2;
  localparam int unsigned BIT_VSTIP = 6;
  localparam int unsigned BIT_VSEIP = 10;
`endif

  // The software-writable mip bits. This used to be a literal with a comment
  // saying that a profile which made another bit writable would have to move
  // both it and the CSR table together; I-044 is that profile, so the literal is
  // gone and the mask is the generated one -- the same number the CSR file masks
  // its own reads with, so the two cannot disagree.
  localparam logic [63:0] MIP_WRITABLE_MASK = mosaic_csr_pkg::MOSAIC_CSR_WMASK_MIP;

  // Index of each source inside the synchroniser vector, named so the packing
  // below and the unpacking further down cannot drift apart.
  localparam int unsigned SYNC_SOFT  = 0;
  localparam int unsigned SYNC_TIMER = 1;
  localparam int unsigned SYNC_EXT   = 2;
  localparam int unsigned SYNC_SEXT  = 3;

  localparam logic [7:0] CNT_MAX = 8'hff;

  // --------------------------------------------------------------------------
  // Source synchronisation. Two flops per source, with no logic between them: a
  // single flop samples an asynchronous input into the clock domain but leaves
  // the sampling decision to a metastable race, which is what the second flop
  // exists to settle. The value the rest of the module reads is always the
  // second flop's output, so the decision logic sees one value per clock and
  // never a value that could still change.
  // --------------------------------------------------------------------------
  logic [3:0] irq_src_raw;
  logic [3:0] irq_sync_meta;
  logic [3:0] irq_sync_q;

  assign irq_src_raw = {irq_seip_i, irq_ext_i, irq_timer_i, irq_soft_i};

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      irq_sync_meta <= 4'd0;
      irq_sync_q    <= 4'd0;
    end else begin
`ifdef MOSAIC_INTERRUPT_MUTANT_NO_SYNC
      // Mutant: the second flop is gone. The raw asynchronous source drives the
      // decision logic directly, so a pending bit appears a cycle early and a
      // sub-cycle glitch is observed as if it had been sampled.
      irq_sync_meta <= irq_src_raw;
      irq_sync_q    <= irq_src_raw;
`else
      irq_sync_meta <= irq_src_raw;
      irq_sync_q    <= irq_sync_meta;
`endif
    end
  end

  logic platform_msip;
  logic platform_mtip;
  logic platform_meip;
  logic platform_seip;

  assign platform_msip = irq_sync_q[SYNC_SOFT];
  assign platform_mtip = irq_sync_q[SYNC_TIMER];
  assign platform_meip = irq_sync_q[SYNC_EXT];
  assign platform_seip = irq_sync_q[SYNC_SEXT];

  // --------------------------------------------------------------------------
  // The software latch. CSR_RW replaces the bit, CSR_RS sets it, CSR_RC clears
  // it -- the standard CSR write semantics, applied only to the writable bits.
  // It is a plain set/reset latch, not a one-cycle pulse: software that raises
  // MTIP and never clears it keeps seeing a pending timer interrupt, which is
  // what makes it a testable path rather than a nudge.
  // --------------------------------------------------------------------------
  logic sw_ssip_q;
  logic sw_msip_q;
  logic sw_stip_q;
  logic sw_mtip_q;
  logic sw_seip_q;
  logic sw_lcofip_q;
  logic sw_ssip_d;
  logic sw_msip_d;
  logic sw_stip_d;
  logic sw_mtip_d;
  logic sw_seip_d;
  logic sw_lcofip_d;
  logic [63:0] mip_write_data;

  // A profile with no S-mode has no STIP bit for the Sstc comparison to drive,
  // so the input is consumed here rather than left dangling (the module is
  // linted as its own top, and an unread input port is a warning there).
  `ifndef MOSAIC_CSR_HAS_S
    // verilator lint_off UNUSED
    logic unused_stimecmp_pending_c;
    assign unused_stimecmp_pending_c = stimecmp_pending_i ^ platform_seip ^ sw_seip_q;
    // verilator lint_on UNUSED
  `endif

  // A write to a read-only bit is not a write: the mask is the one place the
  // writable set is written down, and the latch bits below are its members.
  // MEIP, for example, cannot be moved by software.
  assign mip_write_data = mip_wdata_i & MIP_WRITABLE_MASK;

  always_comb begin
    sw_ssip_d = sw_ssip_q;
    sw_msip_d = sw_msip_q;
    sw_stip_d = sw_stip_q;
    sw_mtip_d = sw_mtip_q;
    sw_seip_d = sw_seip_q;
    sw_lcofip_d = sw_lcofip_q;
    if (mip_we_i) begin
      `ifdef MOSAIC_INTERRUPT_MUTANT_STIP_WRITABLE
      // NEGATIVE CONTROL (CASE=sstc.supervisor_timer): the Sstc lock on mip.STIP
      // is ignored, so software can write the bit while menvcfg.STCE is set --
      // which the specification forbids ("mip.STIP is read-only and reflects the
      // supervisor-level timer interrupt signal resulting from stimecmp"). The
      // case's read-only check names it.
      case (mip_op_i)
        mosaic_pkg::CSR_RW: begin
          sw_ssip_d = mip_write_data[BIT_SSIP];
          sw_msip_d = mip_write_data[BIT_MSIP];
          sw_stip_d = mip_write_data[BIT_STIP];
          sw_mtip_d = mip_write_data[BIT_MTIP];
          sw_seip_d = mip_write_data[BIT_SEIP];
          sw_lcofip_d = mip_write_data[BIT_LCOFIP];
        end
        mosaic_pkg::CSR_RS: begin
          sw_ssip_d = sw_ssip_q | mip_write_data[BIT_SSIP];
          sw_msip_d = sw_msip_q | mip_write_data[BIT_MSIP];
          sw_stip_d = sw_stip_q | mip_write_data[BIT_STIP];
          sw_mtip_d = sw_mtip_q | mip_write_data[BIT_MTIP];
          sw_seip_d = sw_seip_q | mip_write_data[BIT_SEIP];
          sw_lcofip_d = sw_lcofip_q | mip_write_data[BIT_LCOFIP];
        end
        mosaic_pkg::CSR_RC: begin
          sw_ssip_d = sw_ssip_q & ~mip_write_data[BIT_SSIP];
          sw_msip_d = sw_msip_q & ~mip_write_data[BIT_MSIP];
          sw_stip_d = sw_stip_q & ~mip_write_data[BIT_STIP];
          sw_mtip_d = sw_mtip_q & ~mip_write_data[BIT_MTIP];
          sw_seip_d = sw_seip_q & ~mip_write_data[BIT_SEIP];
          sw_lcofip_d = sw_lcofip_q & ~mip_write_data[BIT_LCOFIP];
        end
        default: begin
        end
      endcase
      `else
      case (mip_op_i)
        mosaic_pkg::CSR_RW: begin
          sw_ssip_d = mip_write_data[BIT_SSIP];
          sw_msip_d = mip_write_data[BIT_MSIP];
          // Sstc: while menvcfg.STCE is set, mip.STIP is read-only and reflects
          // stimecmp, so a software write to it is ignored. With STCE clear the
          // pre-Sstc behaviour returns and the bit is writable again.
          sw_stip_d = stip_locked_i ? sw_stip_q : mip_write_data[BIT_STIP];
          sw_mtip_d = mip_write_data[BIT_MTIP];
          sw_seip_d = mip_write_data[BIT_SEIP];
          sw_lcofip_d = mip_write_data[BIT_LCOFIP];
        end
        mosaic_pkg::CSR_RS: begin
          sw_ssip_d = sw_ssip_q | mip_write_data[BIT_SSIP];
          sw_msip_d = sw_msip_q | mip_write_data[BIT_MSIP];
          sw_stip_d = stip_locked_i ? sw_stip_q
                                    : (sw_stip_q | mip_write_data[BIT_STIP]);
          sw_mtip_d = sw_mtip_q | mip_write_data[BIT_MTIP];
          sw_seip_d = sw_seip_q | mip_write_data[BIT_SEIP];
          sw_lcofip_d = sw_lcofip_q | mip_write_data[BIT_LCOFIP];
        end
        mosaic_pkg::CSR_RC: begin
          sw_ssip_d = sw_ssip_q & ~mip_write_data[BIT_SSIP];
          sw_msip_d = sw_msip_q & ~mip_write_data[BIT_MSIP];
          sw_stip_d = stip_locked_i ? sw_stip_q
                                    : (sw_stip_q & ~mip_write_data[BIT_STIP]);
          sw_mtip_d = sw_mtip_q & ~mip_write_data[BIT_MTIP];
          sw_seip_d = sw_seip_q & ~mip_write_data[BIT_SEIP];
          sw_lcofip_d = sw_lcofip_q & ~mip_write_data[BIT_LCOFIP];
        end
        default: begin
          // CSR_NONE is not a write; the latch holds.
        end
      endcase
      `endif
    end
    // Sscofpmf: the hardware request sets LCOFIP. It is a set on top of the
    // software write, so a same-cycle `csrw mip` that clears it loses to the
    // overflow -- the pending request cannot be dropped by a racing clear.
    sw_lcofip_d = sw_lcofip_d | lcofi_req_i;
  end

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      sw_ssip_q <= 1'b0;
      sw_msip_q <= 1'b0;
      sw_stip_q <= 1'b0;
      sw_mtip_q <= 1'b0;
      sw_seip_q <= 1'b0;
      sw_lcofip_q <= 1'b0;
    end else begin
`ifdef MOSAIC_INTERRUPT_MUTANT_IGNORE_SW_WRITE
      // Mutant: the write is decoded and then dropped, so software can no
      // longer raise a pending interrupt.
      sw_ssip_q <= sw_ssip_q;
      sw_msip_q <= sw_msip_q;
      sw_stip_q <= sw_stip_q;
      sw_mtip_q <= sw_mtip_q;
      sw_seip_q <= sw_seip_q;
      sw_lcofip_q <= sw_lcofip_q;
`else
      sw_ssip_q <= sw_ssip_d;
      sw_msip_q <= sw_msip_d;
      sw_stip_q <= sw_stip_d;
      sw_mtip_q <= sw_mtip_d;
      sw_seip_q <= sw_seip_d;
      sw_lcofip_q <= sw_lcofip_d;
`endif
    end
  end

  // --------------------------------------------------------------------------
  // mip: platform pending OR software latch, on exactly the bits the platform
  // and the config declare to exist. Everything else reads zero -- bits 15:8
  // other than 11 and bits 6:4, 2:0 are WPRI in config/csr/mode_m.json and are
  // therefore read-only zero here, which is also what an implementation that has
  // no such interrupt must return.
  //
  // STIP (bit 5) is a supervisor-level pending bit, so it exists only in a
  // profile with S-mode. The platform timer raises it (the same source that
  // raises MTIP: one timer, and the delegation registers decide which mode
  // handles it, exactly as the specification's priority order assumes), and
  // software may clear it by writing mip[5]=0 -- the software latch below -- so
  // an M-mode firmware can also inject STIP on the S-mode's behalf after
  // handling MTI itself, which is the standard non-Sstc supervisor timer path.
  // --------------------------------------------------------------------------
  logic [63:0] mip_comb;

  always_comb begin
    mip_comb = 64'd0;
    mip_comb[BIT_SSIP] = sw_ssip_q;
    mip_comb[BIT_MSIP] = platform_msip | sw_msip_q;
    mip_comb[BIT_MTIP] = platform_mtip | sw_mtip_q;
    mip_comb[BIT_MEIP] = platform_meip;
`ifdef MOSAIC_CSR_HAS_S
    // Sstc: while menvcfg.STCE is set, STIP *is* the stimecmp comparison and
    // nothing else; the platform timer and the software latch are disconnected,
    // which is what "STIP is read-only in mip and reflects the supervisor-level
    // timer interrupt signal resulting from stimecmp" means
    // (src/priv/machine.adoc norm:mip_stip_stimecmp_acc).
    mip_comb[BIT_STIP] = stip_locked_i ? stimecmp_pending_i
                                       : (platform_mtip | sw_stip_q);
    // RISC-V Priv Spec: mip.SEIP (and sip.SEIP) is the logical OR of the
    // external supervisor interrupt pin (PLIC/IMSIC) and M-mode's software
    // latch in mip[9].
    mip_comb[BIT_SEIP] = platform_seip | sw_seip_q;
`endif
    // Sscofpmf: LCOFIP is the software latch the overflow request sets. Its bit
    // is read-only zero in a profile without the extension, because the
    // generated mip write mask has no bit 13 there and `lcofi_req_i` is tied
    // low, so the latch can never be set.
    mip_comb[BIT_LCOFIP] = sw_lcofip_q;
  end

  assign mip_o = mip_comb;

  assign irq_timer_pending_o = mip_comb[BIT_MTIP];
  assign o_irq_soft_pending  = mip_comb[BIT_MSIP];
  assign o_irq_ext_pending   = mip_comb[BIT_MEIP];

  // --------------------------------------------------------------------------
  // The decision. Delegation does not remove an interrupt from the set that must
  // be taken; it changes *where* it is taken. So the candidate set is every
  // enabled pending bit -- `mideleg` no longer subtracts from it -- and whether a
  // candidate may be taken now depends on the delegation target and on the mode
  // the trap would be taken from:
  //
  //   * a non-delegated interrupt is taken in M-mode: it requires mstatus.MIE
  //     when the hart is in M-mode and nothing when the hart is in a less
  //     privileged mode ("interrupts for a more privileged mode are always
  //     enabled when executing in a less privileged mode");
  //   * a delegated interrupt is taken in S-mode: it requires mstatus.SIE when
  //     the hart is in S-mode, nothing in U-mode, and it is *not taken at all*
  //     in M-mode ("Delegated interrupts result in the interrupt being masked at
  //     the delegator privilege level. For example, if the supervisor timer
  //     interrupt (STI) is delegated to S-mode by setting mideleg[5], STIs will
  //     not be taken when executing in M-mode").
  //
  // With p0's M-only profile `priv_i` is always M and `mideleg_i` is always
  // zero, so the expression below reduces to `mstatus_mie_i & any_take` -- the
  // rule this module shipped with. The reduction is a consequence of the
  // profile, not a special case in the code.
  // --------------------------------------------------------------------------
  logic [63:0] enabled_pending;
  // `cand_pending` is the set of interrupts that have a mode to be taken into at
  // all -- everything enabled, except a delegated interrupt while the hart is in
  // M-mode, which "will not be taken when executing in M-mode". `take_pending`
  // adds the *global enable* of that mode. The two are separate because the
  // reported cause is a property of the candidate set: it stays stable across a
  // window in which the global enable is clear, which is what lets a core that
  // latches the cause when its boundary opens latch a value that is still true.
  logic [63:0] cand_pending;
  logic [63:0] take_pending;
  logic        cand_mei;
  logic        cand_msi;
  logic        cand_mti;
  logic        cand_sei;
  logic        cand_ssi;
  logic        cand_sti;
  logic        cand_lcofi;
  logic        any_take;
  logic        taken_in_m;
  logic        taken_in_s;
  logic        m_priv;
  logic        s_priv;
  logic        u_priv;

  // Interrupt virtualisation (M53). `vs_enabled_pending` is hip & hie -- the
  // VS-level interrupts enabled at the HS level. `hv_cand_pending` is the
  // subset with a mode to be taken into (never M-mode: the VS-level causes are
  // read-only one in mideleg), and `hv_take_pending` adds the global enable of
  // the destination mode `hideleg` selects.
  logic [63:0] vs_enabled_pending;
  logic        hv_cand_vsei;
  logic        hv_cand_vssi;
  logic        hv_cand_vsti;
  logic        hv_gate_vsei;
  logic        hv_gate_vssi;
  logic        hv_gate_vsti;
  logic        hv_take_vsei;
  logic        hv_take_vssi;
  logic        hv_take_vsti;
  logic        any_hv_take;
`ifdef MOSAIC_CSR_HAS_H
  logic        taken_in_vs;
`endif

  assign enabled_pending = mip_comb & mie_i;

  // The two gates, named per candidate below so that the priority chain reads
  // like the specification's list rather than like a boolean expression.
  // A profile with no less-privileged mode has no "trap taken from below" case
  // to consider: the hart is always in M, so the enable is mstatus.MIE and
  // nothing else. Naming that here rather than relying on the profile to drive
  // `priv_i` keeps the M-only build's decision exactly what it was before this
  // port existed -- the same reason the module no longer carries a hand-kept mip
  // mask.
  `ifdef MOSAIC_CSR_HAS_U
    assign m_priv = (priv_i == mosaic_csr_pkg::MOSAIC_PRIV_M);
    assign s_priv = (priv_i == mosaic_csr_pkg::MOSAIC_PRIV_S);
    assign u_priv = (priv_i == mosaic_csr_pkg::MOSAIC_PRIV_U);
    assign taken_in_m = m_priv ? mstatus_mie_i : (s_priv | u_priv);
  `ifdef MOSAIC_CSR_HAS_H
    // With V, an interrupt destined for HS is taken while executing in VS- or
    // VU-mode regardless of sstatus.SIE: those modes are less privileged than
    // HS, and "interrupts for higher-privilege modes ... are always globally
    // enabled regardless of the setting of the global yIE bit"
    // (src/priv/machine.tex L573-L575). In HS-mode itself sstatus.SIE is the
    // gate, exactly as it was before V existed.
    assign taken_in_s = v_i ? 1'b1 : (s_priv ? mstatus_sie_i : u_priv);
    // A VS-destined interrupt (hideleg bit set) is taken only in VS- or
    // VU-mode: gated by vsstatus.SIE in VS-mode, unconditional in VU-mode, and
    // "VS-mode interrupts are globally disabled when executing in U-mode"
    // (src/hypervisor.tex L87), so never while V=0.
`ifdef MOSAIC_INTERRUPT_MUTANT_HV_NO_VS_SIE
    // NEGATIVE CONTROL (CASE=hypervisor.interrupt_virtualisation): the
    // vsstatus.SIE gate is dropped, so a VS-destined interrupt is offered in
    // VS-mode even with vsstatus.SIE clear. The case's "not offered while
    // vsstatus.SIE is clear" check names it.
    assign taken_in_vs = v_i;
`else
    assign taken_in_vs = v_i & (s_priv ? vsstatus_sie_i : 1'b1);
`endif
  `else
    assign taken_in_s = s_priv ? mstatus_sie_i : u_priv;
  `endif
  `else
    // An M-only profile has nothing to consult: the mode is always M, and the
    // supervisor enable has no trap to gate. Saying so here -- rather than
    // letting an undriven `priv_i` supply the answer -- is what keeps this
    // build's decision exactly the one it made before the port existed: a
    // delegated bit is not a candidate, and the enable is mstatus.MIE.
    logic unused_priv_c;
    /* verilator lint_off UNUSEDSIGNAL */
    assign unused_priv_c  = ^{priv_i, mstatus_sie_i, s_priv, u_priv};
    /* verilator lint_on UNUSEDSIGNAL */
    assign m_priv = 1'b1;
    assign s_priv = 1'b0;
    assign u_priv = 1'b0;
    assign taken_in_m = mstatus_mie_i;
    assign taken_in_s = 1'b0;
  `endif

  // The VS-level sources. The three bits are the only ones `hip_i` can carry
  // (the CSR file masks it to hvip's VSSIP/VSTIP/VSEIP). A profile without the
  // hypervisor block has no such source and no V; the ports are consumed here
  // so the module still lints as its own top.
  `ifdef MOSAIC_CSR_HAS_H
`ifdef MOSAIC_INTERRUPT_MUTANT_HV_NO_HIE
    // NEGATIVE CONTROL (CASE=hypervisor.interrupt_virtualisation): the hie
    // enable is dropped, so a VS-level interrupt is offered while its HS-level
    // enable is clear. The case's "an hie-masked VS-level timer interrupt is not
    // offered" check names it.
    assign vs_enabled_pending = hip_i;
`else
    assign vs_enabled_pending = hip_i & hie_i;
`endif
    // Never M-mode: mideleg bits 2/6/10 are read-only one, so these are always
    // delegated past M ("VS-level interrupts ... are always delegated past
    // M-mode to HS-mode", src/hypervisor.tex L2269-L2271).
    assign hv_cand_vsei = vs_enabled_pending[BIT_VSEIP] & ~m_priv;
    assign hv_cand_vssi = vs_enabled_pending[BIT_VSSIP] & ~m_priv;
    assign hv_cand_vsti = vs_enabled_pending[BIT_VSTIP] & ~m_priv;
`ifdef MOSAIC_INTERRUPT_MUTANT_HV_NO_HIDELEG
    // NEGATIVE CONTROL (CASE=hypervisor.interrupt_virtualisation): the hideleg
    // destination is dropped, so every VS-level interrupt is treated as
    // HS-destined and a VS-delegated one can be offered in HS-mode (where it
    // must be masked at its delegator) or with vsstatus.SIE clear. The case's
    // "not offered while vsstatus.SIE is clear" and "not offered while V=0 in
    // U-mode" checks name it.
    assign hv_gate_vsei = taken_in_s;
    assign hv_gate_vssi = taken_in_s;
    assign hv_gate_vsti = taken_in_s;
`else
    assign hv_gate_vsei = hideleg_i[BIT_VSEIP] ? taken_in_vs : taken_in_s;
    assign hv_gate_vssi = hideleg_i[BIT_VSSIP] ? taken_in_vs : taken_in_s;
    assign hv_gate_vsti = hideleg_i[BIT_VSTIP] ? taken_in_vs : taken_in_s;
`endif
    assign hv_take_vsei = hv_cand_vsei & hv_gate_vsei;
    assign hv_take_vssi = hv_cand_vssi & hv_gate_vssi;
    assign hv_take_vsti = hv_cand_vsti & hv_gate_vsti;
  `else
    logic unused_hv_c;
    /* verilator lint_off UNUSEDSIGNAL */
    assign unused_hv_c = ^{hip_i, hie_i, hideleg_i, vsstatus_sie_i, v_i};
    /* verilator lint_on UNUSEDSIGNAL */
    assign vs_enabled_pending = 64'd0;
    assign hv_cand_vsei = 1'b0;
    assign hv_cand_vssi = 1'b0;
    assign hv_cand_vsti = 1'b0;
    assign hv_gate_vsei = 1'b0;
    assign hv_gate_vssi = 1'b0;
    assign hv_gate_vsti = 1'b0;
    // Written as the same expression the H branch uses so that a profile
    // without H does not leave the source/gate names read nowhere (an unused
    // signal is a lint failure in this project); every operand is a constant
    // zero, so the result is exactly zero.
    assign hv_take_vsei = hv_cand_vsei & hv_gate_vsei;
    assign hv_take_vssi = hv_cand_vssi & hv_gate_vssi;
    assign hv_take_vsti = hv_cand_vsti & hv_gate_vsti;
  `endif
  assign any_hv_take = hv_take_vsei | hv_take_vssi | hv_take_vsti;

  always_comb begin
    cand_pending = 64'd0;
    take_pending = 64'd0;
    // One bit at a time: `mideleg` picks both the mode gate and whether the bit
    // can be a candidate in M-mode at all.
    for (int unsigned b = 0; b < 64; b++) begin
      cand_pending[b] = enabled_pending[b] & (mideleg_i[b] ? ~m_priv : 1'b1);
      take_pending[b] = cand_pending[b] & (mideleg_i[b] ? taken_in_s : taken_in_m);
    end
  end

  assign cand_mei = cand_pending[BIT_MEIP];
  assign cand_msi = cand_pending[BIT_MSIP];
  assign cand_mti = cand_pending[BIT_MTIP];
  assign cand_sei = cand_pending[BIT_SEIP];
  assign cand_ssi = cand_pending[BIT_SSIP];
  assign cand_sti = cand_pending[BIT_STIP];
  assign cand_lcofi = cand_pending[BIT_LCOFIP];
  assign any_take = take_pending[BIT_MEIP] | take_pending[BIT_MSIP] |
                    take_pending[BIT_MTIP] | take_pending[BIT_SEIP] |
                    take_pending[BIT_SSIP] | take_pending[BIT_STIP] |
                    take_pending[BIT_LCOFIP];

  // MEI > MSI > MTI > SEI > SSI > STI > VSEI > VSSI > VSTI > LCOFI, the
  // privileged spec's standard priority order (src/priv/machine.adoc
  // norm:intr_m_mode_pri; the supervisor order, norm:sip_sie_priority_bit_order,
  // is the same list without the M-mode interrupts). The VS-level interrupts sit
  // after the HS-level SEI/SSI/STI in the specification's own HS order -- "SEI,
  // SSI, STI, SGEI, VSEI, VSSI, VSTI" (src/hypervisor.tex L706-L707), with SGEI
  // absent because GEILEN=0 -- and note that the VS order is VSEI(10) > VSSI(2)
  // > VSTI(6), not numeric. SEI itself has no source in this platform (there is
  // no PLIC), so in practice the live set is MEI/MSI/MTI/SSI/STI/VSEI/VSSI/VSTI/
  // LCOFI; the chain still names SEI in its specification position rather than
  // dropping it, because the position is what the ordering is. LCOFI is last:
  // it is the lowest-priority standard interrupt. The cause is the winning
  // *candidate*: for the M/S bits it deliberately does not depend on
  // mstatus.MIE or sstatus.SIE -- those gate whether a trap may be taken now
  // (`irq_valid_o`), while the cause stays stable across a blocked window. The
  // VS-level bits are different, and the difference is not cosmetic: their
  // destination mode, and therefore *which* global enable applies, is chosen
  // per bit by `hideleg`. One VS bit can be delegated to VS (gated by
  // vsstatus.SIE) while another is still HS-destined (gated by sstatus.SIE), so
  // two bits of the same class have different enables; the winner must
  // therefore be the highest-priority *takeable* bit, or the machine would
  // report a cause it is not taking. `hv_take_*` is that set.
  always_comb begin
    irq_cause_o = 64'd0;
`ifdef MOSAIC_INTERRUPT_MUTANT_PRIORITY_REVERSED
    // Mutant: the order is inverted.
    if (cand_lcofi) begin
      irq_cause_o = CAUSE_LCOFI;
    end else if (hv_take_vsti) begin
      irq_cause_o = CAUSE_VSTI;
    end else if (hv_take_vssi) begin
      irq_cause_o = CAUSE_VSSI;
    end else if (hv_take_vsei) begin
      irq_cause_o = CAUSE_VSEI;
    end else if (cand_sti) begin
      irq_cause_o = CAUSE_STI;
    end else if (cand_ssi) begin
      irq_cause_o = CAUSE_SSI;
    end else if (cand_sei) begin
      irq_cause_o = CAUSE_SEI;
    end else if (cand_mti) begin
      irq_cause_o = CAUSE_MTI;
    end else if (cand_msi) begin
      irq_cause_o = CAUSE_MSI;
    end else if (cand_mei) begin
      irq_cause_o = CAUSE_MEI;
    end
`else
    if (cand_mei) begin
      irq_cause_o = CAUSE_MEI;
    end else if (cand_msi) begin
      irq_cause_o = CAUSE_MSI;
    end else if (cand_mti) begin
      irq_cause_o = CAUSE_MTI;
    end else if (cand_sei) begin
      irq_cause_o = CAUSE_SEI;
    end else if (cand_ssi) begin
      irq_cause_o = CAUSE_SSI;
    end else if (cand_sti) begin
      irq_cause_o = CAUSE_STI;
    end else if (hv_take_vsei) begin
      irq_cause_o = CAUSE_VSEI;
    end else if (hv_take_vssi) begin
      irq_cause_o = CAUSE_VSSI;
    end else if (hv_take_vsti) begin
      irq_cause_o = CAUSE_VSTI;
    end else if (cand_lcofi) begin
      irq_cause_o = CAUSE_LCOFI;
    end
`endif
  end

`ifdef MOSAIC_INTERRUPT_MUTANT_IGNORE_MIDELEG
  // Mutant: the delegation gate is dropped, so a delegated interrupt is taken
  // in the delegator's own mode -- an interrupt taken into M-mode that software
  // asked to be handled in S-mode.
  logic [63:0] take_pending_gated;
  always_comb begin
    take_pending_gated = 64'd0;
    for (int unsigned b = 0; b < 64; b++) begin
      take_pending_gated[b] = enabled_pending[b] & taken_in_m;
    end
  end
  logic any_take_gated;
  assign any_take_gated = take_pending_gated[BIT_MEIP]
                        | take_pending_gated[BIT_MSIP]
                        | take_pending_gated[BIT_MTIP]
                        | take_pending_gated[BIT_SSIP];
`endif

`ifdef MOSAIC_INTERRUPT_MUTANT_HV_IN_M
  // NEGATIVE CONTROL (CASE=hypervisor.interrupt_virtualisation): the "VS-level
  // interrupts are always delegated past M-mode" rule is dropped, so they can
  // be offered while executing in M-mode. Every other gate is preserved, so the
  // case's M-mode check is the one that names it.
  logic any_hv_take_mut;
  assign any_hv_take_mut = any_hv_take | (|vs_enabled_pending & m_priv);
`else
  logic any_hv_take_mut;
  assign any_hv_take_mut = any_hv_take;
`endif

`ifdef MOSAIC_INTERRUPT_MUTANT_MIE_IGNORED
  // Mutant: the global enable is dropped, so a masked interrupt is offered.
  assign irq_valid_o = core_can_trap_i & (any_take | any_hv_take_mut);
`elsif MOSAIC_INTERRUPT_MUTANT_IGNORE_MIDELEG
  assign irq_valid_o = core_can_trap_i & any_take_gated;
`elsif MOSAIC_INTERRUPT_MUTANT_IRQ_OUTSIDE_BOUNDARY
  // Mutant: the architectural boundary is ignored and a trap is offered as
  // soon as an enabled interrupt is pending.
  assign irq_valid_o = any_take | any_hv_take_mut;
`else
  assign irq_valid_o = core_can_trap_i & (any_take | any_hv_take_mut);
`endif

  // --------------------------------------------------------------------------
  // WFI. `wake_legal` is the architectural wake rule. The halt-clear path is a
  // separate signal, `halt_clear_now`, rather than an alias used in both places:
  // `spurious_wake` below is computed from `wake_legal`, never from
  // `halt_clear_now`, so a halt that ends for a reason other than the
  // architectural rule is *counted* instead of being consistent with itself by
  // construction. A "wake" reported while the halt was never entered is
  // impossible for the same reason it is a bug: the wake counter is gated by
  // `halted_q`.
  // --------------------------------------------------------------------------
  logic wake_legal;
  logic halt_clear_now;
  logic halted_q;
  logic halted_d;

  assign wake_legal = |enabled_pending | (|vs_enabled_pending);

`ifdef MOSAIC_INTERRUPT_MUTANT_WFI_WAKE_DISABLED
  // Mutant: any pending bit ends the halt, enabled or not -- the classic WFI
  // bug. The monitor below still uses the architectural rule, so it counts.
  assign halt_clear_now = |mip_comb;
`else
  assign halt_clear_now = wake_legal;
`endif

  // An enabled pending interrupt present when the WFI reaches the boundary
  // leaves the core running: the first branch is not taken (halt_clear_now is
  // high) and the second keeps the halt low.
  always_comb begin
    if (wfi_valid_i && !halt_clear_now) begin
      halted_d = 1'b1;
    end else if (halt_clear_now) begin
      halted_d = 1'b0;
    end else begin
      halted_d = halted_q;
    end
  end

  assign wfi_halt_o = halted_q;

  logic halt_leave;
  logic legal_wake;
  logic spurious_wake;

  assign halt_leave    = halted_q & ~halted_d;
  assign legal_wake    = halt_leave &  wake_legal;
  assign spurious_wake = halt_leave & ~wake_legal;

  // Saturating counters. See the header for why saturation rather than wrap.
  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      halted_q            <= 1'b0;
      o_irq_ctr           <= 8'd0;
      o_halt_cycles       <= 8'd0;
      o_wake_ctr          <= 8'd0;
      o_spurious_wake_ctr <= 8'd0;
    end else begin
      halted_q <= halted_d;

      if (irq_valid_o) begin
        o_irq_ctr <= (o_irq_ctr == CNT_MAX) ? CNT_MAX : (o_irq_ctr + 8'd1);
      end

      // Counts *completed* cycles: the halt was already asserted when this
      // cycle began. The cycle in which WFI sets the halt did not run halted.
      if (halted_q) begin
        o_halt_cycles <= (o_halt_cycles == CNT_MAX) ? CNT_MAX
                                                    : (o_halt_cycles + 8'd1);
      end

      if (legal_wake) begin
        o_wake_ctr <= (o_wake_ctr == CNT_MAX) ? CNT_MAX : (o_wake_ctr + 8'd1);
      end

      if (spurious_wake) begin
        o_spurious_wake_ctr <= (o_spurious_wake_ctr == CNT_MAX) ? CNT_MAX
                                                                : (o_spurious_wake_ctr + 8'd1);
      end
    end
  end

endmodule : mosaic_interrupt

`resetall
`default_nettype wire
