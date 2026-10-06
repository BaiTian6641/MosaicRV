// CASE=h.exec_environment: the hypervisor extension's instruction legality,
// guest-access context and environment-configuration decisions, driven directly
// against `mosaic_h_exec`.
//
// Every check drives the module's architectural inputs and compares a typed
// output against the value the pinned clauses require -- not against a counter
// or a re-derivation of the same expression. The phases run in an order chosen
// so that each negative control (tools/run_h_exec_controls.py) breaks exactly
// one early check, named in the MISMATCH line, before any later check can fail:
//
//   A legality of HLV/HLVX/HSV          hypervisor.tex L1907-L1910
//   B HLV/HLVX/HSV access context       hypervisor.tex L1811-L1894
//   C HFENCE.VVMA/GVMA                  hypervisor.tex L1990-L2031
//   D VTVM/VTW/VTSR/VU supervisor rules hypervisor.tex L248-L250, L2941-L2953
//   E menvcfg/henvcfg hierarchical zero machine.adoc, hypervisor.adoc
//   F guest CBO rules                   hypervisor.adoc henvcfg_cbze/_cbcfe/
//                                       cbo-inval_h_mode_*
#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "Vmosaic_h_exec_tb.h"
#include "sim_common.h"

namespace {

constexpr uint8_t kNone = 0;
constexpr uint8_t kIllegal = 1;
constexpr uint8_t kVirtual = 2;

constexpr uint8_t kU = 0;
constexpr uint8_t kS = 1;
constexpr uint8_t kM = 3;

// hstatus (hypervisor.tex hstatusreg, hypervisor.adoc hstatusreg)
constexpr unsigned kHsVtvm = 20;
constexpr unsigned kHsVtw = 21;
constexpr unsigned kHsVtsr = 22;
constexpr unsigned kHsHu = 9;
constexpr unsigned kHsSpvp = 8;
constexpr unsigned kHsHupmm = 48;

// mstatus / vsstatus (supervisor.tex sstatus layout)
constexpr unsigned kMsSum = 18;
constexpr unsigned kMsMxr = 19;
constexpr unsigned kMsTvm = 20;
constexpr unsigned kMsTw = 21;

// menvcfg / henvcfg / senvcfg low half and PMM
constexpr unsigned kEnvFiom = 0;
constexpr unsigned kEnvCbie = 4;
constexpr unsigned kEnvCbcfe = 6;
constexpr unsigned kEnvCbze = 7;
constexpr unsigned kEnvPmm = 32;
constexpr unsigned kEnvPbmte = 62;
constexpr unsigned kEnvStce = 63;

struct Failure {
  std::string what;
};

struct In {
  uint8_t priv = kS;
  uint8_t v = 0;
  uint64_t hstatus = 0;
  uint64_t mstatus = 0;
  uint64_t vsstatus = 0;
  uint64_t menvcfg = 0;
  uint64_t henvcfg = 0;
  uint8_t senvcfg_pmm = 0;
  uint8_t is_hlv = 0;
  uint8_t is_hlvx = 0;
  uint8_t is_hsv = 0;
  uint8_t is_hfence_vvma = 0;
  uint8_t is_hfence_gvma = 0;
  uint8_t is_sfence_vma = 0;
  uint8_t is_sinval_vma = 0;
  uint8_t is_sfence_w_inval = 0;
  uint8_t is_sfence_inval_ir = 0;
  uint8_t is_sret = 0;
  uint8_t is_wfi = 0;
  uint8_t is_satp_access = 0;
  uint8_t wfi_bounded = 0;
  uint8_t cbo_valid = 0;
  uint8_t cbo_size = 0;
};

struct Obs {
  uint8_t vm = 0, hfence = 0, sret = 0, wfi = 0, fence = 0, svinval_pair = 0, satp = 0;
  uint8_t cbo_cf = 0, cbo_inval = 0, cbo_zero = 0, cbo_inval_flush = 0;
  uint8_t guest_priv = 0, guest_sum = 0, guest_vs_sum = 0;
  uint8_t guest_mxr_hs = 0, guest_mxr_vs = 0, guest_exec_perm = 0, hlv_pmm = 0;
  uint8_t pbmte_s = 0, pbmte_vs = 0, henvcfg_stce = 0, henvcfg_fiom = 0;
};

class Harness {
 public:
  Harness(Vmosaic_h_exec_tb* dut, mosaic::Reporter* reporter)
      : dut_(dut), reporter_(reporter) {}

  // Apply one input vector and read every typed output.
  Obs Drive(const In& in) {
    dut_->priv_i = in.priv;
    dut_->v_i = in.v;
    dut_->hstatus_i = in.hstatus;
    dut_->mstatus_i = in.mstatus;
    dut_->vsstatus_i = in.vsstatus;
    dut_->menvcfg_i = in.menvcfg;
    dut_->henvcfg_i = in.henvcfg;
    dut_->senvcfg_pmm_i = in.senvcfg_pmm;
    dut_->is_hlv_i = in.is_hlv;
    dut_->is_hlvx_i = in.is_hlvx;
    dut_->is_hsv_i = in.is_hsv;
    dut_->is_hfence_vvma_i = in.is_hfence_vvma;
    dut_->is_hfence_gvma_i = in.is_hfence_gvma;
    dut_->is_sfence_vma_i = in.is_sfence_vma;
    dut_->is_sinval_vma_i = in.is_sinval_vma;
    dut_->is_sfence_w_inval_i = in.is_sfence_w_inval;
    dut_->is_sfence_inval_ir_i = in.is_sfence_inval_ir;
    dut_->is_sret_i = in.is_sret;
    dut_->is_wfi_i = in.is_wfi;
    dut_->is_satp_access_i = in.is_satp_access;
    dut_->wfi_bounded_i = in.wfi_bounded;
    dut_->cbo_valid_i = in.cbo_valid;
    dut_->cbo_size_i = in.cbo_size;
    dut_->eval();
    Obs o;
    o.vm = dut_->o_vm_verdict_o;
    o.hfence = dut_->o_hfence_verdict_o;
    o.sret = dut_->o_sret_verdict_o;
    o.wfi = dut_->o_wfi_verdict_o;
    o.fence = dut_->o_fence_verdict_o;
    o.svinval_pair = dut_->o_svinval_pair_verdict_o;
    o.satp = dut_->o_satp_verdict_o;
    o.cbo_cf = dut_->o_cbo_clean_flush_verdict_o;
    o.cbo_inval = dut_->o_cbo_inval_verdict_o;
    o.cbo_zero = dut_->o_cbo_zero_verdict_o;
    o.cbo_inval_flush = dut_->o_cbo_inval_flush_o;
    o.guest_priv = dut_->o_guest_priv_o;
    o.guest_sum = dut_->o_guest_sum_o;
    o.guest_vs_sum = dut_->o_guest_vs_sum_o;
    o.guest_mxr_hs = dut_->o_guest_mxr_hs_o;
    o.guest_mxr_vs = dut_->o_guest_mxr_vs_o;
    o.guest_exec_perm = dut_->o_guest_exec_perm_o;
    o.hlv_pmm = dut_->o_hlv_pmm_o;
    o.pbmte_s = dut_->o_pbmte_s_o;
    o.pbmte_vs = dut_->o_pbmte_vs_o;
    o.henvcfg_stce = dut_->o_henvcfg_stce_o;
    o.henvcfg_fiom = dut_->o_henvcfg_fiom_o;
    return o;
  }

  // One named expectation. On the first failure the process stops, so the
  // MISMATCH line names exactly the clause this build broke.
  void Expect(uint32_t got, uint32_t want, const std::string& name) {
    const bool ok = (got == want);
    reporter_->Check(ok, name);
    if (!ok) {
      reporter_->Mismatch(name, mosaic::Hex(want, 4), mosaic::Hex(got, 4));
      throw Failure{name};
    }
  }

  mosaic::Reporter* reporter() { return reporter_; }

 private:
  Vmosaic_h_exec_tb* dut_;
  mosaic::Reporter* reporter_;
};

// ---------------------------------------------------------------- phase A
void PhaseLegality(Harness* h) {
  In in;
  in.is_hlv = 1;
  h->Expect(h->Drive(in).vm, kNone, "hlv-hs-legal");
  in.priv = kM;
  h->Expect(h->Drive(in).vm, kNone, "hlv-m-legal");
  in.priv = kS;
  in.v = 1;
  h->Expect(h->Drive(in).vm, kVirtual, "hlv-v1-virtual");
  in.v = 0;
  in.priv = kU;
  in.hstatus = 0;
  h->Expect(h->Drive(in).vm, kIllegal, "hlv-u-hu0-illegal");
  in.hstatus = uint64_t{1} << kHsHu;
  h->Expect(h->Drive(in).vm, kNone, "hlv-u-hu1-legal");
  in.hstatus = 0;
  in.is_hlv = 0;
  in.is_hsv = 1;
  in.v = 1;
  in.priv = kS;
  h->Expect(h->Drive(in).vm, kVirtual, "hsv-v1-virtual");
  in.is_hsv = 0;
  in.is_hlvx = 1;
  in.v = 0;
  in.priv = kU;
  h->Expect(h->Drive(in).vm, kIllegal, "hlvx-u-hu0-illegal");
  in.v = 1;
  in.priv = kS;
  h->Expect(h->Drive(in).vm, kVirtual, "hlvx-v1-virtual");
}

// ---------------------------------------------------------------- phase B
void PhaseGuestContext(Harness* h) {
  In in;
  // SPVP selects the effective privilege, independent of the executing mode.
  h->Expect(h->Drive(in).guest_priv, kU, "guest-priv-spvp0");
  in.hstatus = uint64_t{1} << kHsSpvp;
  h->Expect(h->Drive(in).guest_priv, kS, "guest-priv-spvp1");
  // HS-level SUM is ignored; vsstatus.SUM is the VS-stage SUM.
  in.mstatus = uint64_t{1} << kMsSum;
  in.vsstatus = uint64_t{1} << kMsSum;
  Obs o = h->Drive(in);
  h->Expect(o.guest_sum, 0, "guest-sum-ignored");
  h->Expect(o.guest_vs_sum, 1, "guest-vs-sum-follows-vsstatus");
  in.vsstatus = 0;
  // MXR: HS-level for both stages, VS-level for the VS stage.
  in.mstatus = uint64_t{1} << kMsMxr;
  h->Expect(h->Drive(in).guest_mxr_hs, 1, "guest-mxr-hs-from-mstatus");
  in.mstatus = 0;
  h->Expect(h->Drive(in).guest_mxr_hs, 0, "guest-mxr-hs-clear");
  in.vsstatus = uint64_t{1} << kMsMxr;
  h->Expect(h->Drive(in).guest_mxr_vs, 1, "guest-mxr-vs-from-vsstatus");
  in.vsstatus = 0;
  // HLVX takes execute permission; HLV does not.
  in.is_hlvx = 1;
  h->Expect(h->Drive(in).guest_exec_perm, 1, "hlvx-exec-perm");
  in.is_hlvx = 0;
  in.is_hlv = 1;
  h->Expect(h->Drive(in).guest_exec_perm, 0, "hlv-read-perm");
  // Pointer masking: henvcfg.PMM as VS, HUPMM as VU from U-mode, senvcfg.PMM
  // as VU from M/HS.
  in.hstatus = uint64_t{1} << kHsSpvp;
  in.henvcfg = uint64_t{2} << kEnvPmm;
  h->Expect(h->Drive(in).hlv_pmm, 2, "hlv-pmm-vs-henvcfg");
  in.hstatus = uint64_t{3} << kHsHupmm;
  in.priv = kU;
  in.henvcfg = 0;
  h->Expect(h->Drive(in).hlv_pmm, 3, "hlv-pmm-vu-u-mode-hupmm");
  in.hstatus = 0;
  in.priv = kS;
  in.senvcfg_pmm = 2;
  h->Expect(h->Drive(in).hlv_pmm, 2, "hlv-pmm-vu-hs-senvcfg");
}

// ---------------------------------------------------------------- phase C
void PhaseHfence(Harness* h) {
  In in;
  in.is_hfence_vvma = 1;
  in.priv = kM;
  h->Expect(h->Drive(in).hfence, kNone, "hfence-vvma-m-legal");
  in.priv = kS;
  in.mstatus = uint64_t{1} << kMsTvm;
  h->Expect(h->Drive(in).hfence, kNone, "hfence-vvma-hs-tvm-legal");
  in.priv = kU;
  in.mstatus = 0;
  h->Expect(h->Drive(in).hfence, kIllegal, "hfence-vvma-u-illegal");
  in.priv = kS;
  in.v = 1;
  h->Expect(h->Drive(in).hfence, kVirtual, "hfence-vvma-v1-virtual");
  in.is_hfence_vvma = 0;
  in.is_hfence_gvma = 1;
  h->Expect(h->Drive(in).hfence, kVirtual, "hfence-gvma-v1-virtual");
  in.v = 0;
  in.priv = kS;
  in.mstatus = uint64_t{1} << kMsTvm;
  h->Expect(h->Drive(in).hfence, kIllegal, "hfence-gvma-hs-tvm-illegal");
  in.priv = kM;
  h->Expect(h->Drive(in).hfence, kNone, "hfence-gvma-m-tvm-legal");
}

// ---------------------------------------------------------------- phase D
void PhaseSupervisorInterception(Harness* h) {
  In in;
  in.is_sret = 1;
  in.v = 1;
  in.priv = kS;
  in.hstatus = uint64_t{1} << kHsVtsr;
  h->Expect(h->Drive(in).sret, kVirtual, "sret-vs-vtsr-virtual");
  in.hstatus = 0;
  h->Expect(h->Drive(in).sret, kNone, "sret-vs-vtsr0-legal");
  in.priv = kU;
  h->Expect(h->Drive(in).sret, kVirtual, "sret-vu-virtual");
  in.is_sret = 0;
  in.v = 0;
  in.priv = kS;
  in.is_sret = 1;
  h->Expect(h->Drive(in).sret, kNone, "sret-hs-core-owns-tsr");
  in.is_sret = 0;

  // WFI under VTW / the VU rule.
  in.is_wfi = 1;
  in.v = 1;
  in.priv = kS;
  in.hstatus = uint64_t{1} << kHsVtw;
  in.mstatus = 0;
  h->Expect(h->Drive(in).wfi, kVirtual, "wfi-vs-vtw-virtual");
  in.mstatus = uint64_t{1} << kMsTw;
  h->Expect(h->Drive(in).wfi, kNone, "wfi-vs-vtw-tw1-legal");
  in.mstatus = 0;
  in.wfi_bounded = 1;
  h->Expect(h->Drive(in).wfi, kNone, "wfi-vs-vtw-bounded-legal");
  in.wfi_bounded = 0;
  in.priv = kU;
  in.hstatus = 0;
  h->Expect(h->Drive(in).wfi, kVirtual, "wfi-vu-virtual");
  in.mstatus = uint64_t{1} << kMsTw;
  h->Expect(h->Drive(in).wfi, kIllegal, "wfi-vu-tw1-illegal");
  in.mstatus = 0;
  in.is_wfi = 0;

  // VTVM intercepts SFENCE.VMA, SINVAL.VMA and a satp access in VS-mode.
  in.v = 1;
  in.priv = kS;
  in.is_sfence_vma = 1;
  in.hstatus = uint64_t{1} << kHsVtvm;
  h->Expect(h->Drive(in).fence, kVirtual, "fence-vs-vtvm-virtual");
  in.hstatus = 0;
  h->Expect(h->Drive(in).fence, kNone, "fence-vs-vtvm0-legal");
  in.is_sfence_vma = 0;
  in.is_sinval_vma = 1;
  in.hstatus = uint64_t{1} << kHsVtvm;
  h->Expect(h->Drive(in).fence, kVirtual, "sinval-vs-vtvm-virtual");
  in.is_sinval_vma = 0;
  in.priv = kU;
  in.is_sfence_vma = 1;
  h->Expect(h->Drive(in).fence, kVirtual, "fence-vu-virtual");
  // The Svinval ordering pair is unaffected by VTVM and legal in VS.
  in.is_sfence_vma = 0;
  in.is_sfence_w_inval = 1;
  in.priv = kS;
  h->Expect(h->Drive(in).svinval_pair, kNone, "svinval-pair-vs-vtvm-legal");
  in.priv = kU;
  h->Expect(h->Drive(in).svinval_pair, kVirtual, "svinval-pair-vu-virtual");
  in.is_sfence_w_inval = 0;
  // satp CSR access.
  in.priv = kS;
  in.is_satp_access = 1;
  in.hstatus = uint64_t{1} << kHsVtvm;
  h->Expect(h->Drive(in).satp, kVirtual, "satp-vs-vtvm-virtual");
  in.hstatus = 0;
  h->Expect(h->Drive(in).satp, kNone, "satp-vs-vtvm0-legal");
  in.is_satp_access = 0;
}

// ---------------------------------------------------------------- phase E
void PhaseEnvcfg(Harness* h) {
  In in;
  in.menvcfg = uint64_t{1} << kEnvPbmte;
  h->Expect(h->Drive(in).pbmte_s, 1, "pbmte-s-from-menvcfg");
  in.henvcfg = uint64_t{1} << kEnvPbmte;
  h->Expect(h->Drive(in).pbmte_vs, 1, "pbmte-vs-enabled");
  in.menvcfg = 0;
  h->Expect(h->Drive(in).pbmte_vs, 0, "pbmte-vs-gated");
  h->Expect(h->Drive(in).pbmte_s, 0, "pbmte-s-clear");
  // STCE has the same hierarchical zero.
  in.henvcfg = uint64_t{1} << kEnvStce;
  in.menvcfg = 0;
  h->Expect(h->Drive(in).henvcfg_stce, 0, "stce-gated");
  in.menvcfg = uint64_t{1} << kEnvStce;
  h->Expect(h->Drive(in).henvcfg_stce, 1, "stce-enabled");
  // FIOM is independent of the M-level FIOM bit.
  in.henvcfg = uint64_t{1} << kEnvFiom;
  h->Expect(h->Drive(in).henvcfg_fiom, 1, "fiom-not-hierarchically-gated");
}

// ---------------------------------------------------------------- phase F
void PhaseCbo(Harness* h) {
  In in;
  // Outside V=1 the H half decides nothing.
  in.cbo_valid = 1;
  in.cbo_size = 5;  // cbo.clean
  h->Expect(h->Drive(in).cbo_cf, kNone, "cbo-cf-v0-not-intercepted");
  in.v = 1;
  in.menvcfg = 0;
  in.henvcfg = uint64_t{1} << kEnvCbcfe;
  h->Expect(h->Drive(in).cbo_cf, kIllegal, "cbo-cf-vs-illegal-no-mgate");
  in.menvcfg = uint64_t{1} << kEnvCbcfe;
  in.henvcfg = 0;
  h->Expect(h->Drive(in).cbo_cf, kVirtual, "cbo-cf-vs-virtual");
  in.henvcfg = uint64_t{1} << kEnvCbcfe;
  h->Expect(h->Drive(in).cbo_cf, kNone, "cbo-cf-vs-enabled");
  // cbo.inval uses CBIE != 0b00.
  in.cbo_size = 4;
  in.menvcfg = uint64_t{3} << kEnvCbie;
  in.henvcfg = 0;
  h->Expect(h->Drive(in).cbo_inval, kVirtual, "cbo-inval-vs-virtual");
  in.menvcfg = 0;
  h->Expect(h->Drive(in).cbo_inval, kIllegal, "cbo-inval-vs-illegal-m0");
  in.menvcfg = uint64_t{3} << kEnvCbie;
  in.henvcfg = uint64_t{3} << kEnvCbie;
  h->Expect(h->Drive(in).cbo_inval, kNone, "cbo-inval-vs-enabled");
  // CBIE semantics: M-level 0b01 forces a flush even when the guest says 0b11.
  in.menvcfg = uint64_t{1} << kEnvCbie;
  in.henvcfg = uint64_t{3} << kEnvCbie;
  h->Expect(h->Drive(in).cbo_inval_flush, 1, "cbo-inval-flush-m01-h11");
  in.menvcfg = uint64_t{3} << kEnvCbie;
  h->Expect(h->Drive(in).cbo_inval_flush, 0, "cbo-inval-inval-m11-h11");
  // cbo.zero: CBZE is read-only zero because Zicboz is unclaimed.
  in.cbo_size = 7;
  in.menvcfg = 0;
  in.henvcfg = uint64_t{1} << kEnvCbze;
  h->Expect(h->Drive(in).cbo_zero, kIllegal, "cbo-zero-vs-illegal-no-mgate");
  in.menvcfg = uint64_t{1} << kEnvCbze;
  in.henvcfg = 0;
  h->Expect(h->Drive(in).cbo_zero, kVirtual, "cbo-zero-vs-virtual");
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
  mosaic::Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_h_exec_tb dut;
  Harness h(&dut, &reporter);
  bool completed = false;
  std::string detail;
  try {
    PhaseLegality(&h);
    PhaseGuestContext(&h);
    PhaseHfence(&h);
    PhaseSupervisorInterception(&h);
    PhaseEnvcfg(&h);
    PhaseCbo(&h);
    completed = true;
    detail = "H instruction legality, guest context, VTVM/VTW/VTSR, envcfg and CBO";
  } catch (const Failure& failure) {
    // `Harness::Expect` already recorded the first mismatch with its name.
    detail = failure.what;
  }
  dut.final();
  return reporter.Finish(completed && reporter.failures() == 0 ? "PASS" : "FAIL", detail);
}
