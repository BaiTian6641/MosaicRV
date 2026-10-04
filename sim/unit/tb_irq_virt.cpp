// ============================================================================
// tb_irq_virt.cpp -- CASE=hypervisor.interrupt_virtualisation (M53/I-093).
//
// The DUT is `mosaic_interrupt` alone, driven straight through
// mosaic_interrupt_tb. The case asks one question:
//
//     when a VS-level interrupt (`hvip`, seen through `hip`) becomes pending,
//     is it selected, gated and offered according to the ratified rules -- and
//     is the source that must *not* be offered refused?
//
// The three VS-level sources and their rules, with pinned references
// (src/hypervisor.tex, RISC-V Privileged Spec v1.12):
//
//   * pending: "Setting VSEIP=1 in hvip asserts a VS-level external interrupt;
//     setting VSTIP asserts a VS-level timer interrupt; and setting VSSIP
//     asserts a VS-level software interrupt" (L495-L497). `hip` is the same
//     bits (L683-L705).
//   * enabled: "bit i is set in both sip and sie, or in both hip and hie"
//     (L583-L584) for an HS-level delivery; delegated to VS, the enabling
//     register is vsie, which aliases hie (L1585-L1598).
//   * delegated: "An interrupt that has been delegated to HS-mode (using
//     mideleg) is further delegated to VS-mode if the corresponding hideleg bit
//     is set" (L449-L452), and the VS-level bits of mideleg are read-only one
//     (L2263-L2271), so they are never taken in M-mode.
//   * gated by mode: "either the current operating mode is HS-mode and the SIE
//     bit in the sstatus register is set, or the current operating mode has less
//     privilege than HS-mode" (L580-L582); a VS-destined interrupt is gated by
//     vsstatus.SIE in VS-mode and unconditional in VU-mode, and "VS-mode
//     interrupts are globally disabled when executing in U-mode" (L87).
//   * cause and priority: the reported cause is the virtual code 2/6/10, and
//     the specification's HS order is "SEI, SSI, STI, SGEI, VSEI, VSSI, VSTI"
//     (L706-L707); SGEI does not exist here (GEILEN=0).
//
// The M-level path is *not* re-tested here (interrupt.boundary_replay owns it);
// this case holds `mie`/`mideleg`/platform sources clear so the only live set is
// the hypervisor one, except for two directed cross-priority checks.
//
// ---------------------------------------------------------------- the oracle
//
// The random soak compares the DUT against an independent reference written
// from those rules (`Reference`), not from the RTL, and the directed phases
// assert exact values on the DUT's own outputs. A standing invariant is checked
// every cycle: an offered trap is at a legal boundary and names a cause the
// rules select.
//
// ---------------------------------------------------------------- the mutants
//
// -DMOSAIC_INTERRUPT_MUTANT_HV_* removes one check; the table with real output
// is in results/reports/I-097-interrupt.md and the runner is
// tools/run_irq_virt_controls.py.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <stdexcept>
#include <string>
#include <utility>

#include "Vmosaic_interrupt_tb.h"
#include "sim_common.h"

namespace {

std::string Dec(uint64_t v) { return std::to_string(v); }
std::string Hex(uint64_t v) { return mosaic::Hex(v); }

// Privilege encodings, as mstatus.MPP/SPP use them.
constexpr uint8_t kU = 0, kS = 1, kM = 3;
// hip/hvip/hie/hideleg bit positions (cause number i = bit i).
constexpr int kBitVssip = 2, kBitVstip = 6, kBitVseip = 10;
constexpr int kBitStip = 5;
constexpr uint64_t kCauseBit = UINT64_C(1) << 63;
constexpr uint64_t kCauseSti = kCauseBit | 5;
constexpr uint64_t kCauseVssi = kCauseBit | 2;
constexpr uint64_t kCauseVsti = kCauseBit | 6;
constexpr uint64_t kCauseVsei = kCauseBit | 10;

// ------------------------------------------------------------------ stimulus
struct In {
  uint64_t mie = 0;
  uint64_t mideleg = 0;
  bool mstatus_mie = true;
  bool mstatus_sie = false;
  uint64_t hip = 0;
  uint64_t hie = 0;
  uint64_t hideleg = 0;
  bool vsstatus_sie = false;
  bool v = false;
  uint8_t priv = kM;
  bool mip_we = false;
  uint32_t mip_op = 0;  // mosaic_pkg CSR_NONE
  uint64_t mip_wdata = 0;
  bool core_can_trap = true;
  bool wfi_valid = false;
};

// ------------------------------------------------------------------ outputs
struct Out {
  uint64_t mip = 0;
  bool irq_valid = false;
  uint64_t irq_cause = 0;
  bool halt = false;
  uint8_t wake_ctr = 0;
  uint8_t spurious_wake_ctr = 0;
};

// ------------------------------------------------------------- the oracle
//
// The VS-level decision, from the ratified rules above, written independently of
// the RTL. The M-level set is empty in this case (`mie`/`mideleg`/platform
// sources clear), so this models exactly the set that is live.
struct Reference {
  // The winning VS-level cause, or 0. Priority is the specification's HS order
  // VSEI > VSSI > VSTI (L706-L707).
  static uint64_t Cause(const In& s) {
    const bool in_m = (s.priv == kM);
    if (in_m) return 0;  // read-only-one mideleg bits: never taken in M
    const bool hs_taken = !s.v ? ((s.priv == kS) ? s.mstatus_sie : (s.priv == kU))
                               : true;
    const bool vs_taken = s.v && ((s.priv == kS) ? s.vsstatus_sie : (s.priv == kU));
    struct Cand {
      int bit;
      uint64_t cause;
    };
    const Cand order[3] = {{kBitVseip, kCauseVsei},
                           {kBitVssip, kCauseVssi},
                           {kBitVstip, kCauseVsti}};
    for (const Cand& c : order) {
      if (!((s.hip >> c.bit) & 1) || !((s.hie >> c.bit) & 1)) continue;
      const bool to_vs = ((s.hideleg >> c.bit) & 1) != 0;
      if (to_vs ? vs_taken : hs_taken) return c.cause;
    }
    return 0;
  }
};

// ------------------------------------------------------------------- harness
class Bench {
 public:
  Bench(Vmosaic_interrupt_tb* dut, mosaic::ClockDriver* clk,
        mosaic::Reporter* rep)
      : dut_(dut), clk_(clk), rep_(rep) {}

  void Reset() {
    dut_->rst = 1;
    Set(In{});
    for (int i = 0; i < 4; ++i) {
      dut_->clk = 1;
      dut_->eval();
      clk_->Tick();
      dut_->clk = 0;
      dut_->eval();
    }
    dut_->rst = 0;
    Set(In{});
    dut_->eval();
  }

  // One cycle: drive the inputs, run the rising edge, sample the outputs.
  Out Step(const In& s) {
    Set(s);
    dut_->eval();
    dut_->clk = 1;
    dut_->eval();
    clk_->Tick();
    dut_->clk = 0;
    dut_->eval();
    const Out o = Sample();
    CheckInvariant(s, o);
    return o;
  }

  // Apply the inputs and read the combinational decision without an edge.
  Out Probe(const In& s) {
    Set(s);
    dut_->eval();
    const Out o = Sample();
    CheckInvariant(s, o);
    return o;
  }

  void Expect(bool cond, const std::string& what, const std::string& detail) {
    rep_->Check(cond, what);
    if (!cond && first_.empty()) first_ = what + ": " + detail;
  }

  const std::string& first_failure() const { return first_; }

  std::string Detail(const In& s) const {
    return "priv=" + Dec(s.priv) + " v=" + Dec(s.v) +
           " sie=" + Dec(s.mstatus_sie) + " vsie=" + Dec(s.vsstatus_sie) +
           " hip=" + Hex(s.hip) + " hie=" + Hex(s.hie) +
           " hideleg=" + Hex(s.hideleg) + " cct=" + Dec(s.core_can_trap);
  }

 private:
  void Set(const In& s) {
    dut_->mie = s.mie;
    dut_->mideleg = s.mideleg;
    dut_->mstatus_mie = s.mstatus_mie;
    dut_->mstatus_sie = s.mstatus_sie;
    dut_->hip = s.hip;
    dut_->hie = s.hie;
    dut_->hideleg = s.hideleg;
    dut_->vsstatus_sie = s.vsstatus_sie;
    dut_->v = s.v;
    dut_->priv = s.priv;
    dut_->mip_we = s.mip_we;
    dut_->mip_op = s.mip_op;
    dut_->mip_wdata = s.mip_wdata;
    dut_->core_can_trap = s.core_can_trap;
    dut_->wfi_valid = s.wfi_valid;
    dut_->irq_soft = false;
    dut_->irq_timer = false;
    dut_->irq_ext = false;
  }

  Out Sample() {
    Out o;
    o.mip = dut_->mip;
    o.irq_valid = dut_->irq_valid;
    o.irq_cause = dut_->irq_cause;
    o.halt = dut_->wfi_halt;
    o.wake_ctr = dut_->o_wake_ctr;
    o.spurious_wake_ctr = dut_->o_spurious_wake_ctr;
    return o;
  }

  // The contract's standing invariant, re-derived from the inputs rather than
  // from the DUT: an offered VS-level trap is at a legal boundary and names the
  // cause the rules select, and a selectable VS-level cause is offered whenever
  // the boundary is open. (The M/S-level causes are outside this case's model
  // and are not compared; the cross-set priority phase asserts those directly.)
  void CheckInvariant(const In& s, const Out& o) {
    const uint64_t want = Reference::Cause(s);
    const bool is_vs = (o.irq_cause == kCauseVsei) || (o.irq_cause == kCauseVssi) ||
                       (o.irq_cause == kCauseVsti);
    if (o.irq_valid) {
      Expect(s.core_can_trap, "invariant: irq_valid implies core_can_trap",
             "irq_valid was high while core_can_trap was low; " + Detail(s));
      if (is_vs) {
        Expect(o.irq_cause == want,
               "invariant: an offered VS-level cause is the selected one",
               "offered " + Hex(o.irq_cause) + " but the rules select " +
                   Hex(want) + "; " + Detail(s));
      }
    } else {
      Expect(want == 0 || !s.core_can_trap,
             "invariant: a selectable VS-level cause is offered at an open boundary",
             "rules select " + Hex(want) + " but irq_valid was low; " + Detail(s));
    }
    Expect(o.spurious_wake_ctr == 0, "invariant: no spurious wake",
           "spurious_wake_ctr reached " + Dec(o.spurious_wake_ctr));
  }

  Vmosaic_interrupt_tb* dut_;
  mosaic::ClockDriver* clk_;
  mosaic::Reporter* rep_;
  std::string first_;
};

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options opt;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &opt, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter rep(opt,
                       std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_interrupt_tb dut;
  Bench b(&dut, &clk, &rep);

  try {
    // ---------------------------------------------------------- normal path
    b.Reset();
    {
      In s;
      s.priv = kS;
      s.mstatus_sie = true;
      s.hip = UINT64_C(1) << kBitVstip;
      s.hie = 0;
      Out o = b.Probe(s);
      b.Expect(!o.irq_valid,
               "an hie-masked VS-level timer interrupt is not offered",
               "irq_valid was high with hie clear");
      s.hie = UINT64_C(1) << kBitVstip;
      o = b.Probe(s);
      b.Expect(o.irq_valid && o.irq_cause == kCauseVsti,
               "a pending, enabled, non-delegated VSTI is offered in HS",
               "irq_valid=" + Dec(o.irq_valid) + " cause=" + Hex(o.irq_cause));

      // Delegated to VS and the hart in VS-mode with vsstatus.SIE set: still
      // offered, with the virtual cause the CSR routes on.
      s.hideleg = UINT64_C(1) << kBitVstip;
      s.v = true;
      s.priv = kS;
      s.vsstatus_sie = true;
      s.mstatus_sie = false;
      o = b.Probe(s);
      b.Expect(o.irq_valid && o.irq_cause == kCauseVsti,
               "a VSTI delegated to VS is offered in VS with vsstatus.SIE",
               "irq_valid=" + Dec(o.irq_valid) + " cause=" + Hex(o.irq_cause));

      // VS-mode, vsstatus.SIE clear: not offered.
      s.vsstatus_sie = false;
      o = b.Probe(s);
      b.Expect(!o.irq_valid,
               "a VSTI delegated to VS is not offered while vsstatus.SIE is clear",
               "irq_valid was high with vsstatus.SIE clear");

      // VU-mode: unconditional.
      s.priv = kU;
      o = b.Probe(s);
      b.Expect(o.irq_valid, "a VS-destined VSTI is offered unconditionally in VU-mode",
               "irq_valid was low in VU-mode");

      // V=0 U-mode: globally disabled (L87).
      s.v = false;
      s.priv = kU;
      o = b.Probe(s);
      b.Expect(!o.irq_valid,
               "a VS-destined VSTI is not offered while V=0 in U-mode",
               "irq_valid was high in U-mode with V=0");

      // V=0 U-mode with hideleg clear: HS-destined, offered (less privileged
      // than HS).
      s.hideleg = 0;
      o = b.Probe(s);
      b.Expect(o.irq_valid, "an HS-destined VSTI is offered from U-mode",
               "irq_valid was low in U-mode");

      // M-mode: never (mideleg bits are read-only one).
      s.priv = kM;
      o = b.Probe(s);
      b.Expect(!o.irq_valid, "a VS-level interrupt is never offered in M-mode",
               "irq_valid was high in M-mode");

      // In VS-mode with hideleg clear the HS destination is always enabled,
      // regardless of sstatus.SIE.
      s.v = true;
      s.priv = kS;
      s.mstatus_sie = false;
      s.vsstatus_sie = false;
      s.hideleg = 0;
      o = b.Probe(s);
      b.Expect(o.irq_valid,
               "an HS-destined VS-level interrupt is taken from VS regardless of SIE",
               "irq_valid was low in VS-mode");

      // core_can_trap gates the offer.
      s.core_can_trap = false;
      o = b.Probe(s);
      b.Expect(!o.irq_valid, "no trap is offered while core_can_trap is low",
               "irq_valid was high outside a legal boundary");

      // hip is a separate pending register and must not leak into mip.
      b.Expect(o.mip == 0, "hip does not appear in mip",
               "mip read " + Hex(o.mip) + " while hip was " +
                   Hex(UINT64_C(1) << kBitVstip));
    }

    // -------------------------------------------------- each source, priority
    b.Reset();
    {
      In s;
      s.priv = kS;
      s.mstatus_sie = true;
      s.hie = UINT64_C(1) << kBitVseip | UINT64_C(1) << kBitVstip |
              UINT64_C(1) << kBitVssip;
      s.hip = s.hie;
      Out o = b.Probe(s);
      b.Expect(o.irq_valid && o.irq_cause == kCauseVsei,
               "VSEI has the highest VS-level priority",
               "cause=" + Hex(o.irq_cause));
      s.hip = UINT64_C(1) << kBitVstip | UINT64_C(1) << kBitVssip;
      o = b.Probe(s);
      b.Expect(o.irq_valid && o.irq_cause == kCauseVssi,
               "VSSI outranks VSTI (the VS order is not numeric)",
               "cause=" + Hex(o.irq_cause));
      s.hip = UINT64_C(1) << kBitVstip;
      o = b.Probe(s);
      b.Expect(o.irq_valid && o.irq_cause == kCauseVsti,
               "VSTI is offered when it is the only VS-level source",
               "cause=" + Hex(o.irq_cause));
      // A source that is pending but *not* enabled does not win.
      s.hip = UINT64_C(1) << kBitVseip | UINT64_C(1) << kBitVstip;
      s.hie = UINT64_C(1) << kBitVstip;
      o = b.Probe(s);
      b.Expect(o.irq_valid && o.irq_cause == kCauseVsti,
               "a pending but disabled VSEI does not win the priority chain",
               "cause=" + Hex(o.irq_cause));
    }

    // ------------------------------------------- cross-set priority (STI/VSTI)
    b.Reset();
    {
      // Latch STIP through the mip software write, then offer STI (S-level,
      // cause 5) alongside a VSTI (VS-level, cause 6). STI outranks VSTI.
      In s;
      s.priv = kS;
      s.mstatus_sie = true;
      s.mideleg = UINT64_C(1) << kBitStip;
      s.mie = UINT64_C(1) << kBitStip;
      s.mip_we = true;
      s.mip_op = 1;  // CSR_RW
      s.mip_wdata = UINT64_C(1) << kBitStip;
      b.Step(s);
      s.mip_we = false;
      s.hip = UINT64_C(1) << kBitVstip;
      s.hie = UINT64_C(1) << kBitVstip;
      Out o = b.Probe(s);
      b.Expect(o.irq_valid && o.irq_cause == kCauseSti,
               "an HS-level STI outranks a VS-level VSTI",
               "cause=" + Hex(o.irq_cause));
      b.Expect(o.mip == (UINT64_C(1) << kBitStip), "the STIP latch is visible in mip",
               "mip=" + Hex(o.mip));
      // Clear STIP: the VSTI is then the winner.
      s.mip_we = true;
      s.mip_op = 3;  // CSR_RC
      s.mip_wdata = UINT64_C(1) << kBitStip;
      b.Step(s);
      s.mip_we = false;
      o = b.Probe(s);
      b.Expect(o.irq_valid && o.irq_cause == kCauseVsti,
               "the VSTI wins once STIP is cleared",
               "cause=" + Hex(o.irq_cause));
    }

    // ------------------------------------------------------------- WFI wake
    b.Reset();
    {
      // An enabled VS-level interrupt already pending means WFI does not halt.
      In s;
      s.priv = kS;
      s.mstatus_sie = true;
      s.hip = UINT64_C(1) << kBitVstip;
      s.hie = UINT64_C(1) << kBitVstip;
      s.core_can_trap = false;  // WFI's halt decision is independent of the boundary
      s.wfi_valid = true;
      Out o = b.Step(s);
      b.Expect(!o.halt, "WFI does not halt with an enabled VS-level interrupt pending",
               "wfi_halt was high with hip&hie set");
      // Clear the pending source: now WFI halts (nothing enabled wakes it).
      s.hip = 0;
      o = b.Step(s);
      s.wfi_valid = false;
      o = b.Step(s);
      b.Expect(o.halt, "WFI halts with no enabled interrupt",
               "wfi_halt was low with nothing enabled");
      // Assert the VS-level source: the halt must end, legally.
      s.hip = UINT64_C(1) << kBitVstip;
      o = b.Step(s);
      b.Expect(!o.halt && o.wake_ctr == 1 && o.spurious_wake_ctr == 0,
               "an enabled VS-level interrupt wakes the halted hart legally",
               "halt=" + Dec(o.halt) + " wake=" + Dec(o.wake_ctr) +
                   " spurious=" + Dec(o.spurious_wake_ctr));
    }

    // ------------------------------------------------------------- the soak
    // Random inputs over the VS-level state, the mode, the enables and the
    // boundary, checked against the independent reference every cycle. `mie`,
    // `mideleg` and the platform sources stay clear, so the only live set is the
    // hypervisor one and the reference models exactly that.
    b.Reset();
    {
      mosaic::Rng rng(opt.seed);
      const uint8_t privs[3] = {kU, kS, kM};
      for (int i = 0; i < 20000; ++i) {
        In s;
        s.priv = privs[rng.Below(3)];
        s.v = (s.priv != kM) && rng.Chance(50);
        s.mstatus_sie = rng.Chance(50);
        s.vsstatus_sie = rng.Chance(50);
        s.hip = (rng.Chance(50) ? (UINT64_C(1) << kBitVseip) : 0) |
                (rng.Chance(50) ? (UINT64_C(1) << kBitVstip) : 0) |
                (rng.Chance(50) ? (UINT64_C(1) << kBitVssip) : 0);
        s.hie = (rng.Chance(50) ? (UINT64_C(1) << kBitVseip) : 0) |
                (rng.Chance(50) ? (UINT64_C(1) << kBitVstip) : 0) |
                (rng.Chance(50) ? (UINT64_C(1) << kBitVssip) : 0);
        s.hideleg = (rng.Chance(50) ? (UINT64_C(1) << kBitVseip) : 0) |
                    (rng.Chance(50) ? (UINT64_C(1) << kBitVstip) : 0) |
                    (rng.Chance(50) ? (UINT64_C(1) << kBitVssip) : 0);
        s.core_can_trap = rng.Chance(80);
        const uint64_t want = Reference::Cause(s);
        const Out o = b.Probe(s);
        const bool want_valid = s.core_can_trap && (want != 0);
        if (o.irq_valid != want_valid || (want_valid && o.irq_cause != want)) {
          b.Expect(false, "soak: the decision matches the reference",
                   "cycle " + Dec(i) + " cause=" + Hex(o.irq_cause) +
                       " want=" + Hex(want) + " valid=" + Dec(o.irq_valid) +
                       " want_valid=" + Dec(want_valid) + "; " + b.Detail(s));
          break;
        }
      }
    }

    if (rep.failures() == 0) {
      return rep.Finish("PASS", "VS-level interrupt selection and gating held");
    }
    return rep.Finish("FAIL", b.first_failure());
  } catch (const std::exception& e) {
    std::fprintf(stderr, "exception: %s\n", e.what());
    return mosaic::kExitFail;
  }
}
