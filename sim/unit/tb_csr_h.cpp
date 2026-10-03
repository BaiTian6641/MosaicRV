// CASE=hypervisor.csr_block -- the H extension's HS/VS CSR block, driven
// directly and checked against the ratified text.
//
// ------------------------------------------------------------------ what it is
//
// A directed test of mosaic_csr with the p3 CSR table (the only profile that
// loads config/csr/hypervisor.json). It does not compare against a second
// implementation of the CSR file; it asserts the values and the access rules
// the ratified Privileged Spec v1.12 and the Hypervisor chapter state, so the
// expectations are independent of the table the RTL reads.
//
// The block under test is the V=0 projection of the hypervisor extension: the
// HS-level and VS-level CSRs exist and obey their access and WARL rules, but
// this machine implements no virtualization mode, so the VS CSRs are inert
// state. That is exactly the rule "when V=0, the VS CSRs do not ordinarily
// affect the behavior of the machine other than being readable and writable by
// CSR instructions" (src/hypervisor.tex L119-L121). The test proves the two
// halves of that statement: the registers round-trip from M and HS, and no
// access from U-mode or to an address this profile declares absent is accepted.
//
// --------------------------------------------------------------- what it does
//
//   reset      each H/VS CSR resets to its table value (VSXL/UXL = 2)
//   m-mode     every H/VS CSR is readable and (where writable) writable from M
//   warl       hedeleg/hideleg/hstatus/hvip/hie/hcounteren/vs* round-trip their
//              legal set; the read-only fields do not move
//   hgatp      a write of any MODE reads back Bare (no G-stage exists), and
//              vsatp reads back MODE=Bare with ASID/PPN preserved
//   alias      hip.VSSIP is the writable alias of hvip.VSSIP; VSTIP/VSEIP are
//              read-only views; SGEIP is read-only zero
//   absent     the H CSRs this block does not implement (hcontext, vstimecmp,
//              henvcfg, the custom bands) raise illegal instruction
//   hs         entering HS (MRET with MPP=S) lets HS reach the H/VS CSRs and
//              denies it the M-mode CSRs; TVM denies hgatp but not vsatp
//   u-mode     U-mode reaches neither the H/VS CSRs nor the supervisor CSRs
//   deleg      hedeleg does not divert a V=0 trap: with medeleg clear a trap
//              still goes to M-mode
//
// Every check names itself in the reported first mismatch, so a mutant that
// removes one rule fails with that rule's name rather than a generic failure.
//
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_csr_tb.h"

namespace {

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

void Require(bool condition, const std::string& where, const std::string& detail) {
  if (!condition) Fail(where, detail);
}

std::string Hex(uint64_t value) {
  char buffer[32];
  std::snprintf(buffer, sizeof(buffer), "0x%llx", static_cast<unsigned long long>(value));
  return buffer;
}
std::string Dec(uint64_t value) { return std::to_string(value); }

// CSR numbers from the Tables csrrwpriv / hcsrnames of Priv v1.12. They are
// written here, not read from the generated table, so this test is an
// independent statement of the addresses.
enum : uint16_t {
  kVsstatus = 0x200,
  kVsie     = 0x204,
  kVstvec   = 0x205,
  kVsscratch = 0x240,
  kVsepc    = 0x241,
  kVscause  = 0x242,
  kVstval   = 0x243,
  kVsip     = 0x244,
  kVsatp    = 0x280,
  kSenvcfg  = 0x10A,
  kSstateen0 = 0x10C,
  kSstateen1 = 0x10D,
  kSstateen2 = 0x10E,
  kSstateen3 = 0x10F,
  kMstateen0 = 0x30C,
  kMstateen1 = 0x30D,
  kMstateen2 = 0x30E,
  kMstateen3 = 0x30F,
  kHstateen0 = 0x60C,
  kHstateen1 = 0x60D,
  kHstateen2 = 0x60E,
  kHstateen3 = 0x60F,
  kSstatus  = 0x100,
  kSie      = 0x104,
  kStval    = 0x143,
  kSatp     = 0x180,
  kMstatus  = 0x300,
  kMedeleg  = 0x302,
  kMtvec    = 0x305,
  kMcounteren = 0x306,
  kHstatus  = 0x600,
  kHedeleg  = 0x602,
  kHideleg  = 0x603,
  kHie      = 0x604,
  kHcounteren = 0x606,
  kHgeie    = 0x607,
  kHtval    = 0x643,
  kHip      = 0x644,
  kHvip     = 0x645,
  kHtinst   = 0x64A,
  kHgatp    = 0x680,
  kHgeip    = 0xE12,
  // Addresses this block deliberately leaves unimplemented.
  kAbsentHenvcfg = 0x60A,
  kAbsentHcontext = 0x6A8,
  kAbsentVstimecmp = 0x24D,
  kAbsentCustomH = 0x6C0,
  kAbsentUnallocH = 0x601,
  // Stateen addresses this RV64 hart does not declare: the RV32-only upper
  // halves (config/csr/stateen.json declares them absent) and the possible
  // future doubling. They must stay illegal instructions, not readable zeros.
  kAbsentMstateen0h = 0x31C,
  kAbsentHstateen0h = 0x61C,
  kAbsentSstateen4 = 0x18C,
};

// Privilege encodings: mstatus.MPP/SPP use 0 = U, 1 = S, 3 = M. HS-mode is the
// nominal S mode with the H extension present.
enum : uint8_t { kPrivU = 0, kPrivS = 1, kPrivM = 3 };

// The field positions this test names, from the RV64 figures the clauses cite.
constexpr uint64_t kMstatusMPP = 0x0000'0000'0000'1800ull;  // bits 12:11
constexpr uint64_t kMstatusTVM = 0x0000'0000'0010'0000ull;  // bit 20
constexpr uint64_t kMstatusMPIE = 0x0000'0000'0000'0080ull; // bit 7
constexpr uint64_t kMstatusSIE = 0x0000'0000'0000'0002ull;  // bit 1

// Ssstateen field positions (smstateen.adoc State Enable 0 figures): bit 62 is
// ENVCFG, which mstateen0 uses to gate senvcfg, and bit 63 is SE0, which gates
// the matching sstateen/hstateen CSRs (and is the general "bit 63" of mstateen0).
constexpr uint64_t kStateenEnvcfg = 0x4000'0000'0000'0000ull;  // bit 62
constexpr uint64_t kStateenBit63  = 0x8000'0000'0000'0000ull;  // bit 63 (SE0 in stateen0)

struct Stim {
  uint16_t addr = 0;
  bool we = false;
  uint8_t op = 1;   // mosaic_pkg::CSR_RW
  uint64_t wdata = 0;
  uint64_t mip = 0;
  uint64_t mtime = 0;
  uint64_t pmp = 0;
  bool trap = false;
  uint64_t cause = 0;
  uint64_t tval = 0;
  uint64_t epc = 0;
  bool mret = false;
  bool sret = false;
};

struct Obs {
  uint64_t rdata = 0;
  bool illegal = false;
  bool wr_illegal = false;
  uint8_t priv = kPrivM;
  uint64_t mstatus = 0;
  bool mret_commit = false;
  bool sret_commit = false;
};

class Harness {
 public:
  Harness(Vmosaic_csr_tb* dut, mosaic::ClockDriver* clk, mosaic::Reporter* reporter,
          uint64_t max_cycles)
      : dut_(dut), clk_(clk), reporter_(reporter), max_cycles_(max_cycles) {}

  void Reset() {
    for (int i = 0; i < 4; ++i) Cycle(Stim{}, /*rst=*/true);
  }

  void Phase(const std::string& phase) { phase_ = phase; }

  Obs Cycle(const Stim& s, bool rst = false) {
    if (cycles_ >= max_cycles_) {
      Fail(phase_, "max-cycles (" + Dec(max_cycles_) + ") exhausted");
    }
    dut_->clk = 0;
    Drive(s);
    dut_->rst = rst ? 1 : 0;
    dut_->eval();

    Obs o;
    if (!rst) {
      o.rdata = dut_->csr_rdata_o;
      o.illegal = dut_->csr_illegal_o != 0;
      o.wr_illegal = dut_->csr_wr_illegal_o != 0;
      o.priv = static_cast<uint8_t>(dut_->o_priv_o);
      o.mstatus = dut_->o_mstatus_o;
    }

    dut_->clk = 1;
    dut_->eval();
    clk_->Tick();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;

    if (!rst) {
      o.mret_commit = dut_->mret_commit_o != 0;
      o.sret_commit = dut_->sret_commit_o != 0;
    }
    return o;
  }

  // A read: the port is combinational over the stored registers, so the value
  // seen this cycle is the state at the start of it.
  Obs Read(uint16_t addr) {
    Stim s;
    s.addr = addr;
    return Cycle(s);
  }

  // A write, returning the observation of the cycle the write retired in.
  Obs Write(uint16_t addr, uint64_t value) {
    Stim s;
    s.addr = addr;
    s.we = true;
    s.op = 1;  // CSR_RW
    s.wdata = value;
    return Cycle(s);
  }

  // Read a CSR that must be accessible in the current mode, and return it.
  uint64_t ReadOk(uint16_t addr, const std::string& where) {
    const Obs o = Read(addr);
    Require(!o.illegal, where,
            "CSR " + Hex(addr) + " raised illegal instruction in mode " + Dec(o.priv));
    return o.rdata;
  }

  // Read a CSR that must not be accessible, and return the observation.
  Obs ReadIllegal(uint16_t addr, const std::string& where) {
    const Obs o = Read(addr);
    Require(o.illegal, where,
            "CSR " + Hex(addr) + " was accepted in mode " + Dec(o.priv) +
                " but must raise illegal instruction");
    return o;
  }

  void ExpectValue(uint16_t addr, uint64_t expected, const std::string& where,
                   const std::string& what) {
    const uint64_t got = ReadOk(addr, where);
    Require(got == expected, where,
            what + ": CSR " + Hex(addr) + " read " + Hex(got) + ", expected " +
                Hex(expected));
  }

  // Check a masked merge: write `value`, then require the read-back to equal the
  // value with every non-writable bit (the reset-only bits and every WPRI bit)
  // taken from `reset`. This is the observable content of a WARL write mask.
  void ExpectWrite(uint16_t addr, uint64_t value, uint64_t mask, uint64_t reset,
                   const std::string& where, const std::string& what) {
    const Obs w = Write(addr, value);
    Require(!w.wr_illegal, where, what + ": the write to " + Hex(addr) + " was refused");
    const uint64_t expected = (reset & ~mask) | (value & mask);
    ExpectValue(addr, expected, where, what);
  }

  void Mret(const std::string& where) {
    Stim s;
    s.mret = true;
    const Obs o = Cycle(s);
    Require(o.mret_commit, where, "mret_commit_o was not raised for an MRET");
  }

  void Sret(const std::string& where) {
    Stim s;
    s.sret = true;
    const Obs o = Cycle(s);
    Require(o.sret_commit, where, "sret_commit_o was not raised for an SRET");
  }

  // Trap into M-mode (the delegation registers are left clear), which is how
  // this test returns from HS or U to M. The privilege is read one cycle later,
  // because the trap commits on the rising edge.
  void TrapToM(const std::string& where) {
    Stim s;
    s.trap = true;
    s.cause = 2;  // illegal instruction
    s.epc = 0x1000;
    Cycle(s);
    const Obs o = Read(kMstatus);
    Require(o.priv == kPrivM, where,
            "a trap with medeleg clear did not enter M-mode (priv=" + Dec(o.priv) + ")");
  }

  // MRET after writing MPP, so the next cycle runs in the requested mode.
  void EnterMode(uint64_t mpp, uint64_t extra_mstatus, const std::string& where) {
    Write(kMstatus, (mpp << 11) | extra_mstatus);
    Mret(where);
  }

  uint64_t cycles() const { return cycles_; }

 private:
  void Drive(const Stim& s) {
    dut_->csr_addr_i = s.addr;
    dut_->csr_we_i = s.we ? 1 : 0;
    dut_->csr_op_i = static_cast<uint8_t>(s.op & 0x3);
    dut_->csr_wdata_i = s.wdata;
    dut_->cnt_cycle_i = 0;
    dut_->cnt_instret_i = 0;
    dut_->cnt_hpm_i = 0;
    dut_->trap_valid_i = s.trap ? 1 : 0;
    dut_->trap_cause_i = s.cause;
    dut_->trap_tval_i = s.tval;
    dut_->trap_epc_i = s.epc;
    dut_->mret_valid_i = s.mret ? 1 : 0;
    dut_->sret_valid_i = s.sret ? 1 : 0;
    dut_->mip_i = s.mip;
    dut_->mtime_i = s.mtime;
    dut_->pmp_rdata_i = s.pmp;
  }

  Vmosaic_csr_tb* dut_;
  mosaic::ClockDriver* clk_;
  mosaic::Reporter* reporter_;
  uint64_t max_cycles_;
  uint64_t cycles_ = 0;
  std::string phase_ = "init";
};

// ------------------------------------------------------------------ phases

void PhaseReset(Harness* h) {
  const std::string where = "reset";
  Require(h->Read(kMstatus).priv == kPrivM, where,
          "the hart did not reset in M-mode");
  // hstatus: VSXL is read-only 2 (VSXLEN = HSXLEN = 64) at bits 33:32, every
  // other field zero.
  h->ExpectValue(kHstatus, 0x0000'0002'0000'0000ull, where, "hstatus reset (VSXL=2)");
  // vsstatus: UXL is read-only 2 at bits 33:32.
  h->ExpectValue(kVsstatus, 0x0000'0002'0000'0000ull, where, "vsstatus reset (UXL=2)");
  h->ExpectValue(kHedeleg, 0, where, "hedeleg resets to 0");
  h->ExpectValue(kHideleg, 0, where, "hideleg resets to 0");
  h->ExpectValue(kHie, 0, where, "hie resets to 0");
  h->ExpectValue(kHvip, 0, where, "hvip resets to 0");
  h->ExpectValue(kHip, 0, where, "hip resets to 0");
  h->ExpectValue(kHcounteren, 0, where, "hcounteren resets to 0");
  h->ExpectValue(kHgeip, 0, where, "hgeip is read-only zero (GEILEN=0)");
  h->ExpectValue(kHgeie, 0, where, "hgeie is zero (GEILEN=0)");
  h->ExpectValue(kHtval, 0, where, "htval resets to 0");
  h->ExpectValue(kHtinst, 0, where, "htinst resets to 0");
  h->ExpectValue(kHgatp, 0, where, "hgatp resets to Bare (0)");
  h->ExpectValue(kVsatp, 0, where, "vsatp resets to Bare (0)");
}

void PhaseMmodeAccess(Harness* h) {
  const std::string where = "m-mode";
  // Every implemented H/VS CSR is readable from M-mode without trapping.
  const uint16_t readable[] = {
      kHstatus, kHedeleg, kHideleg, kHie, kHcounteren, kHgeie,
      kHtval, kHip, kHvip, kHtinst, kHgeip, kHgatp,
      kVsstatus, kVsie, kVsip, kVstvec, kVsscratch, kVsepc, kVscause, kVstval, kVsatp,
  };
  for (uint16_t addr : readable) {
    h->ReadOk(addr, where);
  }
  // ... and the addresses this block leaves out raise illegal instruction, even
  // from M-mode: they are not implemented at all.
  const uint16_t absent[] = {
      kAbsentUnallocH, kAbsentHenvcfg, kAbsentHcontext, kAbsentVstimecmp, kAbsentCustomH,
      kAbsentMstateen0h, kAbsentHstateen0h, kAbsentSstateen4,
  };
  for (uint16_t addr : absent) {
    h->ReadIllegal(addr, where);
  }
}

void PhaseHstatus(Harness* h) {
  const std::string where = "hstatus";
  const uint64_t reset = 0x0000'0002'0000'0000ull;
  const uint64_t mask = 0x0000'0000'0070'03c0ull;  // VTSR/VTW/VTVM/HU/SPVP/SPV/GVA
  // A write of all ones sets exactly the writable fields and leaves VSXL(33:32),
  // VGEIN(17:12) and VSBE(5) where they were.
  h->ExpectWrite(kHstatus, ~UINT64_C(0), mask, reset, where,
                 "hstatus accepts exactly its writable fields");
  // The negative direction: writing the read-only fields changes nothing.
  const uint64_t ro_bits = (UINT64_C(3) << 32) | (UINT64_C(0x3f) << 12) | (UINT64_C(1) << 5);
  h->ExpectWrite(kHstatus, ro_bits, mask, reset, where,
                 "hstatus VSXL/VGEIN/VSBE stay read-only");
  const uint64_t got = h->ReadOk(kHstatus, where);
  Require((got >> 32 & 0x3) == 2, where, "hstatus.VSXL is not 2 after writing it");
  Require((got >> 12 & 0x3f) == 0, where, "hstatus.VGEIN is not read-only zero");
  Require((got >> 5 & 0x1) == 0, where, "hstatus.VSBE is not read-only zero");
}

void PhaseDelegation(Harness* h) {
  const std::string where = "deleg";
  // hedeleg: bits 1..8, 12, 13, 15 writable; 0, 9..11, 14, 16:63 read-only zero.
  h->ExpectWrite(kHedeleg, ~UINT64_C(0), 0xb1feull, 0, where,
                 "hedeleg writable set");
  // The read-only direction: a write of the bits the table marks read-only 0
  // leaves the register at 0.
  h->ExpectWrite(kHedeleg, UINT64_C(0x1) | (UINT64_C(0x7) << 9) | (UINT64_C(1) << 14) |
                                  (UINT64_C(1) << 23),
                 0xb1feull, 0, where, "hedeleg read-only bits are zero");
  // hideleg: only the three standard VS-level interrupts are writable.
  h->ExpectWrite(kHideleg, ~UINT64_C(0), 0x444ull, 0, where,
                 "hideleg writable set (VSSIP/VSTIP/VSEIP)");
  h->ExpectWrite(kHideleg, UINT64_C(0x2) | (UINT64_C(0x1) << 5) | (UINT64_C(0x1) << 9) |
                                  (UINT64_C(0x1) << 12) | (UINT64_C(1) << 11),
                 0x444ull, 0, where, "hideleg S-level bits are read-only zero");
  // hie: the VS-level enables are writable, SGEIE is read-only zero.
  h->ExpectWrite(kHie, ~UINT64_C(0), 0x444ull, 0, where, "hie writable set");
  h->ExpectWrite(kHie, UINT64_C(1) << 12, 0x444ull, 0, where, "hie.SGEIE is read-only zero");
  // Shcounterenw (RVA23S64, src/priv/shcounterenw.adoc L4-L6): "for any
  // hpmcounter that is not read-only zero, the corresponding bit in hcounteren
  // must be writable". This machine implements hpmcounter3..7 (I-076), so HPM3
  // through HPM7 must be writable; CY/TM/IR (bits 0..2) gate the implemented
  // cycle/time/instret and are writable too. The base hypervisor chapter permits
  // "any of the bits may be read-only zero", so the bits of the read-only-zero
  // hpmcounter8..31 are read-only zero here and the WARL set agrees with the
  // counters that exist.
  h->ExpectWrite(kHcounteren, ~UINT64_C(0), 0xffull, 0, where,
                 "hcounteren Shcounterenw: the implemented counters' enables are writable");
  const uint64_t hc = h->ReadOk(kHcounteren, where);
  Require((hc & 0xf8ull) == 0xf8ull, where,
          "hcounteren HPM3..HPM7 are not all writable (read " + Hex(hc) + ")");
  // The negative direction: a bit whose hpmcounter is read-only zero cannot be
  // set, and the write leaves the register otherwise unchanged.
  h->ExpectWrite(kHcounteren, UINT64_C(0x100), 0xffull, 0, where,
                 "hcounteren HPM8 is read-only zero (hpmcounter8 is unimplemented)");
}

void PhaseHgatpVsatp(Harness* h) {
  const std::string where = "hgatp";
  // hgatp supports only Bare, so any MODE writes the register back to 0.
  h->Write(kHgatp, UINT64_C(0x8abc'1234'5678'9abc));
#ifdef MOSAIC_HCSR_MUTANT_HGATP_EXPECT_RW
  // NEGATIVE CONTROL: the checker expects a writable hgatp -- the value it
  // would have if the RTL accepted a G-stage mode and pretended to translate.
  // On the correct DUT (which reads back Bare) this case fails with the hgatp
  // check's name, proving that check is what rejects a non-Bare hgatp.
  h->ExpectValue(kHgatp, UINT64_C(0x8abc'1234'5678'9abc), where,
                 "hgatp reads back the written value");
  return;
#endif
  h->ExpectValue(kHgatp, 0, where, "a write of Sv39x4 (MODE=8) must read back Bare");
  h->Write(kHgatp, ~UINT64_C(0));
  h->ExpectValue(kHgatp, 0, where, "hgatp is Bare-only, so any write canonicalises to 0");

  // vsatp supports only Bare too, but ASID and PPN are writable storage: the
  // MODE field cannot move and the rest round-trips.
  h->Write(kVsatp, UINT64_C(0x8abc'1234'5678'9abc));
  h->ExpectValue(kVsatp, UINT64_C(0x0abc'1234'5678'9abc), where,
                 "vsatp MODE is read-only Bare while ASID/PPN round-trip");
  // The negative direction: writing a mode must not make it readable.
  const uint64_t got = h->ReadOk(kVsatp, where);
  Require((got >> 60) == 0, where, "vsatp.MODE read back non-Bare (" + Hex(got >> 60) + ")");
}

void PhaseHipAlias(Harness* h) {
  const std::string where = "alias";
  // hvip sets the three VS-level pending bits.
  h->Write(kHvip, UINT64_C(0x444));
  h->ExpectValue(kHvip, UINT64_C(0x444), where, "hvip VS bits are writable");
  h->ExpectValue(kHip, UINT64_C(0x444), where,
                 "hip reflects hvip.VSSIP/VSTIP/VSEIP");
  // hip.VSSIP is the writable alias of hvip.VSSIP: clearing hvip then setting
  // hip bit 2 must set hvip bit 2 and nothing else.
  h->Write(kHvip, 0);
  h->ExpectValue(kHip, 0, where, "hip is zero after hvip is cleared");
  h->Write(kHip, UINT64_C(0x4));
  h->ExpectValue(kHvip, UINT64_C(0x4), where, "a write to hip.VSSIP is a write to hvip.VSSIP");
  h->ExpectValue(kHip, UINT64_C(0x4), where, "hip.VSSIP reads back the aliased bit");
  // The negative direction: hip.VSTIP is read-only, so a write that sets bit 6
  // must not reach hvip. Writing hip with bits 2 and 6 leaves hvip at bit 2
  // only (bit 2 is the writable alias, bit 6 is not).
  h->Write(kHip, UINT64_C(0x44));
  h->ExpectValue(kHvip, UINT64_C(0x4), where,
                 "a write to hip.VSTIP reached hvip.VSTIP, which is read-only in hip");
  h->ExpectValue(kHip, UINT64_C(0x4), where, "hip.VSTIP stays a read-only view of hvip");
}

void PhaseRoRegisters(Harness* h) {
  const std::string where = "ro";
  // hgeip is read-only; a write is refused and changes nothing.
  const Obs w = h->Write(kHgeip, ~UINT64_C(0));
  Require(w.wr_illegal, where, "a write to the read-only hgeip was accepted");
  h->ExpectValue(kHgeip, 0, where, "hgeip stayed zero after a write");
  // hgeie is read/write in the address map but every bit is read-only zero
  // (GEILEN=0): the write is accepted and canonicalises to zero.
  const Obs g = h->Write(kHgeie, ~UINT64_C(0));
  Require(!g.wr_illegal, where, "a write to hgeie was refused, but it is not read-only");
  h->ExpectValue(kHgeie, 0, where, "hgeie canonicalises to zero (GEILEN=0)");
}

void PhaseVsState(Harness* h) {
  const std::string where = "vs";
  // The VS CSRs are writable storage because V=0 makes them inert. vsstatus
  // keeps its read-only UXL, vsie/vsip expose their writable bits.
  h->ExpectWrite(kVsstatus, ~UINT64_C(0), 0x0c6722ull, 0x0000'0002'0000'0000ull, where,
                 "vsstatus WARL set keeps UXL read-only");
  const uint64_t vs = h->ReadOk(kVsstatus, where);
  Require((vs >> 32 & 0x3) == 2, where, "vsstatus.UXL is not read-only 2");
  h->ExpectWrite(kVsie, ~UINT64_C(0), 0x22ull, 0, where, "vsie writable set (SSIE/STIE)");
  h->ExpectWrite(kVsip, ~UINT64_C(0), 0x2ull, 0, where, "vsip writable set (SSIP only)");
  h->ExpectWrite(kVsscratch, ~UINT64_C(0), ~UINT64_C(0), 0, where, "vsscratch is full storage");
  h->ExpectWrite(kVscause, ~UINT64_C(0), ~UINT64_C(0), 0, where, "vscause is full storage");
  h->ExpectWrite(kVstval, ~UINT64_C(0), ~UINT64_C(0), 0, where, "vstval is full storage");
  // vsepc: bit 0 is read-only zero and bit 1 follows the profile's IALIGN. p3
  // claims C, so IALIGN=16 and bit 1 is writable.
  h->ExpectWrite(kVsepc, ~UINT64_C(0), UINT64_C(0xffff'ffff'ffff'fffe), 0, where,
                 "vsepc low bits follow IALIGN=16");
  // vstvec: a reserved MODE encoding canonicalises to Direct, exactly as stvec.
  h->Write(kVstvec, UINT64_C(0x8000'0000'0000'0003));
  h->ExpectValue(kVstvec, UINT64_C(0x8000'0000'0000'0000), where,
                 "vstvec reserved MODE=3 must canonicalise to Direct (0)");
  h->ExpectWrite(kVstvec, UINT64_C(0x1234) | UINT64_C(1), ~UINT64_C(0), 0, where,
                 "vstvec accepts the Vectored MODE");
  // Shvstvecd (RVA23S64, src/priv/shvstvecd.adoc L4-L10): "vstvec.MODE must be
  // capable of holding the value 0 (Direct). Furthermore, when vstvec.MODE=Direct,
  // vstvec.BASE must be capable of holding any valid four-byte-aligned address."
  // Direct mode holds: a write with MODE=0 reads back with MODE=0 and its BASE.
  h->ExpectWrite(kVstvec, UINT64_C(0xdead'beef'0000'1230), ~UINT64_C(0), 0, where,
                 "vstvec Shvstvecd: MODE=0 (Direct) must be holdable");
  const uint64_t vdir = h->ReadOk(kVstvec, where);
  Require((vdir & 0x3ull) == 0x0ull, where,
          "vstvec Shvstvecd: MODE read back " + Hex(vdir & 0x3ull) +
              " after a Direct-mode write");
  // BASE holds any four-byte-aligned address: every bit of BASE (63:2) is
  // writable, so MODE=0 with an all-ones BASE reads back all ones in BASE.
  h->ExpectWrite(kVstvec, ~UINT64_C(0), ~UINT64_C(3), 0, where,
                 "vstvec Shvstvecd: BASE must hold any four-byte-aligned address");
  const uint64_t vbase = h->ReadOk(kVstvec, where);
  Require((vbase >> 2) == (UINT64_C(0xffff'ffff'ffff'ffff) >> 2), where,
          "vstvec Shvstvecd: BASE did not hold the all-ones four-byte-aligned address");
  // htval/htinst are writable WARL storage.
  h->ExpectWrite(kHtval, UINT64_C(0xdead'beef'cafe'babe), ~UINT64_C(0), 0, where,
                 "htval is writable WARL storage");
  h->ExpectWrite(kHtinst, UINT64_C(0x0011'2233'4455'6677), ~UINT64_C(0), 0, where,
                 "htinst is writable WARL storage");
}

void PhaseStateen(Harness* h) {
  const std::string where = "stateen";
  // Ssstateen provides the supervisor-mode and hypervisor-mode state-enable
  // registers (RVA23S64 profile L310-L312: the sstateen0-3 and hstateen0-3
  // "must be provided"); Smstateen's machine-level mstateen0-3 back the rules.
  // At reset every writable bit is zero
  // (smstateen.adoc norm:mstateen_zero_initialization).
  const uint16_t all_stateen[] = {
      kMstateen0, kMstateen1, kMstateen2, kMstateen3,
      kSstateen0, kSstateen1, kSstateen2, kSstateen3,
      kHstateen0, kHstateen1, kHstateen2, kHstateen3};
  for (uint16_t addr : all_stateen) {
    h->ExpectValue(addr, 0, where, "a stateen CSR resets to zero");
  }
  // mstateen0: only ENVCFG (bit 62) and SE0 (bit 63) are writable. Every other
  // standard bit controls state this hart does not implement and is read-only
  // zero (norm:stateen_unimplemented_state_roz / norm:stateen_reserved_roz).
  h->ExpectWrite(kMstateen0, ~UINT64_C(0), kStateenEnvcfg | kStateenBit63, 0, where,
                 "mstateen0 WARL: only ENVCFG and SE0 are writable");
  h->ExpectWrite(kMstateen0, UINT64_C(0x3), kStateenEnvcfg | kStateenBit63, 0, where,
                 "mstateen0 low bits are read-only zero");
  // mstateen1..3: bit 63 alone, which gates the matching sstateen/hstateen.
  for (uint16_t addr : {kMstateen1, kMstateen2, kMstateen3}) {
    h->ExpectWrite(addr, ~UINT64_C(0), kStateenBit63, 0, where,
                   "mstateen1..3 WARL: bit 63 only");
  }
  // sstateen0..3 are 32-bit registers and every bit is read-only zero: the write
  // is accepted (the address is read/write) and canonicalises to zero.
  for (uint16_t addr : {kSstateen0, kSstateen1, kSstateen2, kSstateen3}) {
    h->ExpectWrite(addr, ~UINT64_C(0), 0, 0, where,
                   "sstateen0..3 are read-only zero");
  }
  // M-mode reaches all of them, and reaches senvcfg whatever ENVCFG says: a
  // stateen register gates only the levels below its own (norm:stateen_op).
  h->ReadOk(kSenvcfg, where);

  // The gate. mstateen has just been exercised, so clear every mstateen bit
  // first: from HS-mode senvcfg is then gated by ENVCFG=0 and
  // sstateen0/hstateen0/sstateen1 by SE0=0 / bit 63=0, and each access must
  // raise illegal instruction (norm:mstateen0_envcfg_op, norm:mstateen0_se0_op).
  h->Write(kMstateen0, 0);
  h->Write(kMstateen1, 0);
  h->Write(kMstateen2, 0);
  h->Write(kMstateen3, 0);
  h->EnterMode(kPrivS, 0, where);
  Require(h->Read(kMstatus).priv == kPrivS, where, "MRET to HS failed in the stateen phase");
  const Obs senv = h->Read(kSenvcfg);
  Require(senv.illegal, where,
          "Ssstateen: senvcfg is gated by mstateen0.ENVCFG and must trap while it is clear");
  const Obs ss0 = h->Read(kSstateen0);
  Require(ss0.illegal, where,
          "Ssstateen: sstateen0 is gated by mstateen0.SE0 and must trap while it is clear");
  const Obs hs0 = h->Read(kHstateen0);
  Require(hs0.illegal, where,
          "Ssstateen: hstateen0 is gated by mstateen0.SE0 and must trap while it is clear");
  const Obs ss1 = h->Read(kSstateen1);
  Require(ss1.illegal, where,
          "Ssstateen: sstateen1 is gated by mstateen1 bit 63 and must trap while it is clear");
  // A refused write must change nothing.
  const Obs wsenv = h->Write(kSenvcfg, ~UINT64_C(0));
  Require(wsenv.wr_illegal, where, "Ssstateen: a gated senvcfg write was accepted");

  // Set SE0 and ENVCFG from M and confirm the same accesses now succeed.
  h->TrapToM(where);
  h->Write(kMstateen0, kStateenBit63 | kStateenEnvcfg);
  h->ExpectValue(kMstateen0, kStateenBit63 | kStateenEnvcfg, where,
                 "mstateen0 accepts SE0 and ENVCFG");
  h->Write(kMstateen1, kStateenBit63);
  h->EnterMode(kPrivS, 0, where);
  h->ExpectValue(kSenvcfg, 0, where,
                 "Ssstateen: senvcfg is reachable once ENVCFG is set");
  h->ExpectValue(kSstateen0, 0, where,
                 "Ssstateen: sstateen0 is reachable once SE0 is set");
  h->ExpectValue(kHstateen0, 0, where,
                 "Ssstateen: hstateen0 is reachable once SE0 is set");
  h->ExpectValue(kSstateen1, 0, where,
                 "Ssstateen: sstateen1 is reachable once mstateen1 bit 63 is set");
  // hstateen0 mirrors mstateen0's writable bits: with ENVCFG and SE0 set, both
  // are writable from HS (norm:hstateen_encoding, norm:hstateen_bit_63_writable).
  h->ExpectWrite(kHstateen0, ~UINT64_C(0), kStateenEnvcfg | kStateenBit63, 0, where,
                 "hstateen0 WARL: ENVCFG and SE0 are writable while mstateen0 allows them");
  h->ExpectValue(kHstateen0, kStateenEnvcfg | kStateenBit63, where,
                 "hstateen0 holds its two writable bits");

  // The dynamic mask (norm:mstateen_lower_priv_roz): clear mstateen0.ENVCFG and
  // hstateen0 bit 62 must read zero, and a write to it must not stick.
  h->TrapToM(where);
  h->Write(kMstateen0, kStateenBit63);
  h->ExpectValue(kHstateen0, kStateenBit63, where,
                 "hstateen0 bit 62 is read-only zero while mstateen0.ENVCFG is clear");
  h->ExpectWrite(kHstateen0, ~UINT64_C(0), kStateenBit63, 0, where,
                 "a write to hstateen0 bit 62 does not stick while mstateen0.ENVCFG is clear");
}

void PhaseTrapValues(Harness* h) {
  const std::string where = "trapvals";
  // A trap taken into HS-mode writes htval alongside stval (src/hypervisor.tex
  // L1032-L1034), and "for other traps, htval is set to zero" (L1053-L1057). No
  // guest-page fault can be taken here, so every HS-mode trap writes zero; the
  // content of the check is that the write happens and a stale software value
  // does not survive it. This is the write rule RVA23S64's Shtvala depends on.
  h->Write(kMedeleg, UINT64_C(0x4));   // delegate cause 2 (illegal instruction) to S
  h->EnterMode(kPrivS, 0, where);
  h->ExpectWrite(kHtval, UINT64_C(0xdead'beef'cafe'babe), ~UINT64_C(0), 0, where,
                 "htval holds the value software wrote");
  Stim s;
  s.trap = true;
  s.cause = 2;
  s.tval = 0x1234;
  s.epc = 0x2000;
  h->Cycle(s);
  const Obs after = h->Read(kHtval);
  Require(!after.illegal, where, "htval became inaccessible after the HS-mode trap");
  Require(after.rdata == 0, where,
          "htval Shtvala: a trap into HS-mode must write htval (read " +
              Hex(after.rdata) + ", expected 0 without a guest-page fault)");
  // stval is written with the trap value on the same trap. Shvstvala extends
  // exactly this rule to vstval when V=1; vstval stays inert while V=0, which is
  // the one Shvstvala case this block cannot take.
  h->ExpectValue(kStval, UINT64_C(0x1234), where, "stval is written on an HS-mode trap");
}

void PhaseHsMode(Harness* h) {
  const std::string where = "hs";
  // Enter HS-mode: MRET with mstatus.MPP = S.
  h->EnterMode(kPrivS, 0, where);
  Require(h->Read(kMstatus).priv == kPrivS, where, "MRET with MPP=S did not enter HS-mode");
  // HS-mode reaches the H and VS CSRs ...
  h->ReadOk(kHstatus, where);
  h->ReadOk(kHedeleg, where);
  h->ReadOk(kVsstatus, where);
  h->ReadOk(kHcounteren, where);
  h->Write(kHcounteren, UINT64_C(0x7));
  h->ExpectValue(kHcounteren, UINT64_C(0x7), where, "HS-mode can write hcounteren");
  // ... and the supervisor CSRs it owns ...
  h->ReadOk(kSstatus, where);
  h->ReadOk(kSatp, where);
  // ... but not the M-mode CSRs.
  h->ReadIllegal(kMstatus, where);
  h->ReadIllegal(kMtvec, where);
  h->ReadIllegal(kMedeleg, where);
  h->TrapToM(where);
}

void PhaseTvm(Harness* h) {
  const std::string where = "tvm";
  // Enter HS-mode with mstatus.TVM set.
  h->EnterMode(kPrivS, kMstatusTVM, where);
  Require(h->Read(kMstatus).priv == kPrivS, where, "MRET to HS with TVM set failed");
  // hgatp is intercepted by TVM in HS-mode; vsatp is not (src/hypervisor.tex
  // L1145-L1147 and L2193-L2196).
  h->ReadIllegal(kHgatp, where);
  const Obs w = h->Write(kHgatp, 0);
  Require(w.wr_illegal, where, "a write to hgatp with TVM=1 was accepted in HS-mode");
  h->ReadOk(kVsatp, where);
  const Obs vw = h->Write(kVsatp, UINT64_C(0x1234));
  Require(!vw.wr_illegal, where, "TVM wrongly intercepted an HS-mode vsatp write");
  // Clear TVM by trapping to M, then confirm hgatp is reachable again.
  h->TrapToM(where);
  h->EnterMode(kPrivS, 0, where);
  h->ReadOk(kHgatp, where);
  h->TrapToM(where);
}

void PhaseUmode(Harness* h) {
  const std::string where = "u-mode";
  // Enter U-mode: MRET with mstatus.MPP = U.
  h->EnterMode(kPrivU, 0, where);
  Require(h->Read(kMstatus).priv == kPrivU, where, "MRET with MPP=U did not enter U-mode");
  // U-mode reaches neither the H/VS CSRs nor the supervisor or machine CSRs.
  h->ReadIllegal(kHstatus, where);
  h->ReadIllegal(kHedeleg, where);
  h->ReadIllegal(kHvip, where);
  h->ReadIllegal(kHgatp, where);
  h->ReadIllegal(kVsstatus, where);
  h->ReadIllegal(kVsatp, where);
  h->ReadIllegal(kSstatus, where);
  h->ReadIllegal(kMstatus, where);
  // The negative direction for the read/write split: a write to a read-only
  // H CSR from U-mode is illegal for two reasons, and the read direction is
  // still refused.
  const Obs w = h->Write(kHstatus, 0);
  Require(w.wr_illegal, where, "a U-mode write to hstatus was accepted");
  h->TrapToM(where);
}

void PhaseDelegationInert(Harness* h) {
  const std::string where = "deleg-inert";
  // hedeleg exists but has no effect while V=0: a synchronous trap with
  // medeleg clear must still enter M-mode even with the corresponding hedeleg
  // bit set. This is the property the M-only projection of H has to hold, and
  // the one a mutant that applied hedeleg unconditionally would break.
  h->Write(kHedeleg, UINT64_C(0x4));  // bit 2 = illegal instruction
  Stim s;
  s.trap = true;
  s.cause = 2;
  s.epc = 0x2000;
  h->Cycle(s);
  const Obs o = h->Read(kMstatus);
  Require(o.priv == kPrivM, where,
          "a V=0 trap with hedeleg[2] set entered mode " + Dec(o.priv) +
              " instead of M-mode: hedeleg affected a non-guest trap");
  h->Write(kHedeleg, 0);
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
  mosaic::ClockDriver clk;
  Vmosaic_csr_tb dut;
  Harness harness(&dut, &clk, &reporter, options.max_cycles);

  std::string detail;
  bool passed = true;
  try {
    harness.Reset();
    harness.Phase("reset");
    PhaseReset(&harness);

    harness.Reset();
    harness.Phase("m-mode");
    PhaseMmodeAccess(&harness);

    harness.Reset();
    harness.Phase("hstatus");
    PhaseHstatus(&harness);

    harness.Reset();
    harness.Phase("deleg");
    PhaseDelegation(&harness);

    harness.Reset();
    harness.Phase("hgatp");
    PhaseHgatpVsatp(&harness);

    harness.Reset();
    harness.Phase("alias");
    PhaseHipAlias(&harness);

    harness.Reset();
    harness.Phase("ro");
    PhaseRoRegisters(&harness);

    harness.Reset();
    harness.Phase("vs");
    PhaseVsState(&harness);

    harness.Reset();
    harness.Phase("hs");
    PhaseHsMode(&harness);

    harness.Reset();
    harness.Phase("tvm");
    PhaseTvm(&harness);

    harness.Reset();
    harness.Phase("u-mode");
    PhaseUmode(&harness);

    harness.Reset();
    harness.Phase("deleg-inert");
    PhaseDelegationInert(&harness);

    // The stateen and trap-value phases run last: they exercise CSRs reached
    // from HS-mode, and a mutant that removes the HS elevation must fail in the
    // `hs` phase first, not here.
    harness.Reset();
    harness.Phase("stateen");
    PhaseStateen(&harness);

    harness.Reset();
    harness.Phase("trapvals");
    PhaseTrapValues(&harness);

    detail = "H CSR block holds: 21 H/VS CSRs, Ssstateen (mstateen0-3, sstateen0-3, "
             "hstateen0-3 with their WARL and gates), Shcounterenw on hcounteren, "
             "Shvstvecd on vstvec and the Shtvala htval trap write, " +
             Dec(harness.cycles()) + " cycles, every access and WARL rule checked";
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "contract holds", "contract violated");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation in any phase");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
